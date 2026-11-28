#!/usr/bin/env pwsh
# Mock-based, non-destructive unit tests for UEFI boot-readiness logic in windows/ulli-windows.ps1.
# Every destructive/firmware command (bcdedit, Restart-Computer) is replaced by a test double, so no
# real disk, firmware entry, or restart is performed. Safe to run on any PowerShell host.
#
# Usage: pwsh -NoProfile -File windows/ulli-windows.boot-readiness-tests.ps1
#
# Tests exercise the PRODUCTION boot-configuration helpers (extracted from ulli-windows.ps1), not a
# separate simulation of the logic:
#   1. New-UefiBootEntry: success, /copy failure, unparseable /copy output (orphan uncertainty),
#      device/path/set failure, firmware-default failure, default verification failure.
#   2. Test-UelliFirmwareDefault: default matches / does not match.
#   3. Test-UelliEntryDevice / Select-UelliExistingBootEntry: exact match, ambiguous (multiple),
#      no match, device mismatch -> never selects a broad substring match.
#   4. Configure-UelliBootEntry: RefindPlus path, RefindPlus->standard fallback, existing entry,
#      new entry, total failure; readiness is reset each call (no leak).
#   5. Restart eligibility: only when auto-restart AND readiness are both true.
#   6. Conditional status text: complete vs boot-configuration-incomplete.
#   7. UEFI BootNext configuration lifecycle: capture/verify/restore.

$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'
if (-not $env:TEMP) { $env:TEMP = '/tmp' }

$script:testsPassed = 0
$script:testsFailed = 0
$script:failures = New-Object System.Collections.Generic.List[object]
$script:mockLogEntries = New-Object System.Collections.Generic.List[object]
$script:mockStatuses = New-Object System.Collections.Generic.List[string]
$script:mockRestartCalled = $false

# ---------- Test doubles ----------
function Write-LogMessage {
    [CmdletBinding()]
    param([string]$Message, [switch]$IsError)
    $script:mockLogEntries.Add([PSCustomObject]@{ Message = $Message; IsError = [bool]$IsError })
}

function Get-LogMessage {
    [CmdletBinding()]
    param([switch]$IsError)
    $script:mockLogEntries | Where-Object { $_.IsError -eq [bool]$IsError } | ForEach-Object { $_.Message }
}

function Set-Status {
    [CmdletBinding()]
    param([string]$Status)
    $script:mockStatuses.Add($Status)
}

function Restart-Computer {
    [CmdletBinding()]
    param([switch]$Force)
    $script:mockRestartCalled = $true
}

# ---------- Fake bcdedit.exe (configurable via environment variables) ----------
# UB_COPY_OUTPUT -> full /copy "{bootmgr}" response line (realistic: explanatory
# text plus the new entry GUID on ONE line, e.g.
#   "The entry was successfully copied to {11111111-1111-1111-1111-111111111111}.")
# UB_COPY_EXIT   -> /copy exit code
# UB_SET_EXIT / UB_DEFAULT_SET_EXIT / UB_ORDER_EXIT -> /set /displayorder exit codes
# UB_ENUM_DEFAULT                                 -> default GUID in /enum {fwbootmgr}
# UB_BOOTNEXT_SET_EXIT   -> /set {fwbootmgr} bootsequence exit code
# UB_BOOTNEXT_DELETE_EXIT -> /deletevalue {fwbootmgr} bootsequence exit code
# UB_BOOTNEXT_ENUM      -> current BootNext value returned by /enum {fwbootmgr}
# UB_BOOTNEXT_ENUM_EXIT -> /enum {fwbootmgr} exit code
# UB_FAKE_STATE_FILE    -> path to persistent fake state file
function New-FakeBcdEdit {
    param([string]$Dir)
    if (-not (Test-Path $Dir)) { New-Item -ItemType Directory -Path $Dir | Out-Null }
    $fakeExe = Join-Path $Dir "bcdedit.exe"
    $logPath = Join-Path $env:TEMP "last_bcdedit_args.txt"
    # Export LOG_PATH so the bash script can write to it
    $env:LOG_PATH = $logPath

    # Build the bash script with a verbatim here-string to avoid PowerShell interpolation
    # Use if/else instead of ${VAR:-default} to avoid bash parameter expansion issues with '}' in GUIDs
    $bashScript = @'
#!/bin/bash
# Capture command for test assertions (one line per invocation, with argument boundaries)
# Format: INVOCATION:<uuid> ARGS:<argc> ARG1:<arg1> ARG2:<arg2> ...
_invocation_uuid=$(cat /proc/sys/kernel/random/uuid 2>/dev/null || uuidgen 2>/dev/null || printf '%08x' $RANDOM)
# Persistent state file for BootNext (shared with C# fake)
if [ -n "$UB_FAKE_STATE_FILE" ]; then
    _state_file="$UB_FAKE_STATE_FILE"
else
    _state_file="/tmp/ulli_fake_bcdedit_state.txt"
fi
# Persistent state file for firmware entries. When this file EXISTS it is the
# authoritative list of firmware entries (one record per line:
# id|description|device|path). When it does NOT exist the UB_FIRMWARE_OUTPUT
# fixture is used instead (shared with the C# fake).
if [ -n "$UB_FAKE_ENTRIES_FILE" ]; then
    _entries_file="$UB_FAKE_ENTRIES_FILE"
else
    _entries_file="/tmp/ulli_fake_bcdedit_entries.txt"
fi
_args=("$@")
_argc=${#_args[@]}
printf 'INVOCATION:%s ARGS:%d' "$_invocation_uuid" "$_argc" >> "$LOG_PATH"
for _arg in "${_args[@]}"; do
    printf ' ARG:%s' "$_arg" >> "$LOG_PATH"
done
printf '\n' >> "$LOG_PATH"

if [ "$1" = "/copy" ]; then
    if [ -n "$UB_COPY_OUTPUT" ]; then
        printf '%s\n' "$UB_COPY_OUTPUT"
    else
        printf '%s\n' "The entry was successfully copied to {11111111-1111-1111-1111-111111111111}."
    fi
    if [ -n "$UB_COPY_EXIT" ]; then
        exit "$UB_COPY_EXIT"
    else
        exit 0
    fi
elif [ "$1" = "/set" ]; then
    if [ "$2" = "{fwbootmgr}" ] && [ "$3" = "default" ]; then
        if [ -n "$UB_DEFAULT_SET_EXIT" ]; then exit "$UB_DEFAULT_SET_EXIT"; else exit 0; fi
    elif [ "$2" = "{fwbootmgr}" ] && [ "$3" = "bootsequence" ]; then
        # CORRECT SYNTAX: bcdedit /set {fwbootmgr} bootsequence {guid}
        if [ -n "$UB_BOOTNEXT_SET_EXIT" ]; then _set_exit="$UB_BOOTNEXT_SET_EXIT"; else _set_exit=0; fi
        if [ "$_set_exit" = "0" ] && [ -n "$4" ]; then
            echo "$4" > "$_state_file"
        fi
        exit "$_set_exit"
    elif [ "$2" = "{fwbootmgr}" ] && [ "$3" = "displayorder" ]; then
        if [ -n "$UB_DISPLAYORDER_SET_EXIT" ]; then exit "$UB_DISPLAYORDER_SET_EXIT"; else exit 0; fi
    fi
    if [ -n "$UB_SET_EXIT" ]; then exit "$UB_SET_EXIT"; else exit 0; fi
elif [ "$1" = "/bootsequence" ]; then
    # The ordinary Windows Boot Manager `/bootsequence <id>` command is valid BCDEdit
    # syntax. This fake rejects it on purpose: ULLI's firmware BootNext operation must
    # target the `{fwbootmgr}` object (`/set {fwbootmgr} bootsequence <GUID>`) rather than
    # use the ordinary `/bootsequence` command, so this fake only models the command
    # contract ULLI actually relies on and fails loudly if the wrong one is used.
    echo "ERROR: this fake only implements ULLI's firmware BootNext command contract" >&2
    exit 1
elif [ "$1" = "/deletevalue" ]; then
    if [ -z "$2" ] || [ -z "$3" ]; then
        # Malformed invocation - never report success for an invalid command.
        echo "ERROR: /deletevalue requires an identifier and a value name" >&2
        exit 1
    fi
    if [ "$2" = "{fwbootmgr}" ] && [ "$3" = "bootsequence" ]; then
        # CORRECT SYNTAX: bcdedit /deletevalue {fwbootmgr} bootsequence
        if [ -n "$UB_BOOTNEXT_DELETE_EXIT" ]; then _del_exit="$UB_BOOTNEXT_DELETE_EXIT"; else _del_exit=0; fi
        if [ "$_del_exit" = "0" ]; then
            rm -f "$_state_file"
        fi
        exit "$_del_exit"
    fi
    # Generic property deletion (used to clear inherited entry properties).
    exit 0
elif [ "$1" = "/displayorder" ]; then
    # Not part of ULLI's current command contract; accepted only so unrelated
    # invocations do not fail the fake.
    if [ -n "$UB_ORDER_EXIT" ]; then exit "$UB_ORDER_EXIT"; else exit 0; fi
elif [ "$1" = "/delete" ]; then
    if [ -z "$2" ]; then
        # Malformed invocation - never report success for an invalid command.
        echo "ERROR: /delete requires an identifier" >&2
        exit 1
    fi
    if [ -n "$UB_FIRMWARE_DELETE_EXIT" ]; then _fw_del_exit="$UB_FIRMWARE_DELETE_EXIT"; else _fw_del_exit=0; fi
    if [ "$_fw_del_exit" != "0" ]; then
        # Failed delete must leave the firmware entry state unchanged.
        exit "$_fw_del_exit"
    fi
    if [ -n "$UB_FIRMWARE_DELETE_NOOP" ] && [ "$UB_FIRMWARE_DELETE_NOOP" = "1" ]; then
        # Simulates a delete that reports success but leaves the entry in place.
        exit 0
    fi
    if [ -f "$_entries_file" ]; then
        _target="$2"
        _tmp="$_entries_file.tmp.$$"
        : > "$_tmp"
        while IFS= read -r _line || [ -n "$_line" ]; do
            _id="${_line%%|*}"
            if [ "$_id" != "$_target" ]; then
                printf '%s\n' "$_line" >> "$_tmp"
            fi
        done < "$_entries_file"
        mv "$_tmp" "$_entries_file"
    fi
    exit 0
elif [ "$1" = "/enum" ] && [ "$2" = "{fwbootmgr}" ]; then
    if [ -n "$UB_BOOTNEXT_ENUM_EXIT" ]; then _enum_exit="$UB_BOOTNEXT_ENUM_EXIT"; else _enum_exit=0; fi
    if [ "$_enum_exit" != "0" ]; then
        exit "$_enum_exit"
    fi
    _enum_bootnext=""
    if [ -f "$_state_file" ]; then
        _enum_bootnext=$(cat "$_state_file" 2>/dev/null)
    fi
    if [ -n "$UB_ENUM_DEFAULT" ]; then _enum_default="$UB_ENUM_DEFAULT"; else _enum_default="{11111111-1111-1111-1111-111111111111}"; fi
    printf 'Windows Boot Manager\n--------------------\nidentifier              {fwbootmgr}\ndefault                 %s\nbootsequence            %s\n' "$_enum_default" "$_enum_bootnext"
    exit 0
elif [ "$1" = "/enum" ] && [ "$2" = "{bootmgr}" ]; then
    if [ -n "$UB_BOOTMGR_ENUM_EXIT" ]; then _bootmgr_enum_exit="$UB_BOOTMGR_ENUM_EXIT"; else _bootmgr_enum_exit=0; fi
    if [ "$_bootmgr_enum_exit" -ne 0 ]; then
        exit "$_bootmgr_enum_exit"
    fi
    if [ -n "$UB_ENUM_DEFAULT" ]; then _enum_default="$UB_ENUM_DEFAULT"; else _enum_default="{11111111-1111-1111-1111-111111111111}"; fi
    printf 'Windows Boot Manager\n--------------------\nidentifier              {bootmgr}\ndescription             Windows Boot Manager\ndevice                  partition=C:\npath                    \EFI\Microsoft\Boot\bootmgfw.efi\ndefault                 {current}\nbootsequence            %s\n' "$_enum_default"
    exit 0
elif [ "$1" = "/enum" ] && [ "$2" = "firmware" ]; then
    if [ -n "$UB_FIRMWARE_ENUM_EXIT" ]; then _firmware_enum_exit="$UB_FIRMWARE_ENUM_EXIT"; else _firmware_enum_exit=0; fi
    if [ "$_firmware_enum_exit" -ne 0 ]; then
        exit "$_firmware_enum_exit"
    fi
    if [ -f "$_entries_file" ]; then
        # The entries state file is authoritative: render one Firmware Application
        # block per recorded entry.
        while IFS= read -r _line || [ -n "$_line" ]; do
            if [ -z "$_line" ]; then continue; fi
            _id="${_line%%|*}"
            _rest="${_line#*|}"
            _desc="${_rest%%|*}"
            _rest2="${_rest#*|}"
            _dev="${_rest2%%|*}"
            _path="${_rest2#*|}"
            printf 'Firmware Application (101fffff)\n'
            printf -- '----------------------------------------------------------------------\n'
            printf 'identifier %s\n' "$_id"
            if [ -n "$_desc" ]; then printf 'description %s\n' "$_desc"; fi
            if [ -n "$_dev" ]; then printf 'device %s\n' "$_dev"; fi
            if [ -n "$_path" ]; then printf 'path %s\n' "$_path"; fi
        done < "$_entries_file"
    elif [ -n "$UB_FIRMWARE_OUTPUT" ]; then
        printf '%s\n' "$UB_FIRMWARE_OUTPUT"
    else
        printf ''
    fi
    if [ -n "$UB_FIRMWARE_EXIT" ]; then exit "$UB_FIRMWARE_EXIT"; else exit 0; fi
fi
exit 0
'@

    Set-Content -Path $fakeExe -Value $bashScript -Encoding UTF8
    # On Unix-like systems both `bcdedit` and `bcdedit.exe` must resolve to the
    # same fake implementation. `bcdedit` (no extension) is what
    # Get-FirmwareEntriesFromBcdedit invokes directly, while `bcdedit.exe` is
    # what the Start-Process based helpers invoke.
    $fakeBare = Join-Path $Dir "bcdedit"
    Set-Content -Path $fakeBare -Value $bashScript -Encoding UTF8
    # chmod is only meaningful on Unix-like systems
    if ([Environment]::OSVersion.Platform -ne [PlatformID]::Win32NT) {
        chmod 755 $fakeExe
        chmod 755 $fakeBare
    }
    # On Windows, compile the C# source to a real bcdedit.exe
    if ([Environment]::OSVersion.Platform -eq [PlatformID]::Win32NT) {
        $csSource = Join-Path $PSScriptRoot "fake-bcdedit.cs"
        if (-not (Test-Path $csSource)) {
            throw "Fake BCDEdit C# source not found: $csSource. Cannot create Windows fake bcdedit.exe."
        }
        try {
            $dotnet = Get-Command "dotnet" -ErrorAction SilentlyContinue
            $csc = Get-Command "csc.exe" -ErrorAction SilentlyContinue
            if ($dotnet) {
                # Prefer the explicitly installed .NET SDK (Roslyn) so a legacy
                # .NET Framework csc.exe that cannot compile modern C# is never the
                # compiler of record. The assembly MUST be named "bcdedit" so the
                # apphost is emitted as "bcdedit.exe".
                $projDir = Join-Path $env:TEMP "ulli_fake_bcdedit_proj"
                $projFile = Join-Path $projDir "fake-bcdedit.csproj"
                if (-not (Test-Path $projDir)) { New-Item -ItemType Directory -Path $projDir | Out-Null }
                $csproj = '<Project Sdk="Microsoft.NET.Sdk"><PropertyGroup><OutputType>Exe</OutputType><TargetFramework>net10.0</TargetFramework><AssemblyName>bcdedit</AssemblyName><ImplicitUsings>disable</ImplicitUsings><Nullable>disable</Nullable></PropertyGroup></Project>'
                Set-Content -Path $projFile -Value $csproj -Encoding UTF8
                Copy-Item -Path $csSource -Destination (Join-Path $projDir "fake-bcdedit.cs") -Force
                $buildResult = & dotnet build $projDir -c Release -o $Dir --nologo 2>&1
                if ($LASTEXITCODE -ne 0) {
                    throw "C# compilation failed (dotnet build exited $LASTEXITCODE): $buildResult"
                }
                if (-not (Test-Path $fakeExe)) {
                    throw "C# compilation failed: dotnet build did not produce $fakeExe (assembly must be named 'bcdedit')"
                }
            } elseif ($csc) {
                & $csc -nologo -out:"$fakeExe" "$csSource"
                if ($LASTEXITCODE -ne 0) {
                    throw "C# compilation failed: csc.exe exited with code $LASTEXITCODE"
                }
                if (-not (Test-Path $fakeExe)) {
                    throw "C# compilation failed: csc.exe did not produce $fakeExe"
                }
            } else {
                throw "Neither 'dotnet' nor 'csc.exe' is available to compile the fake BCDEdit source. Run 'actions/setup-dotnet' (or install the .NET SDK) before the tests."
            }
        } catch {
            Write-LogMessage "Fake BCDEdit compilation failed: $_" -IsError
            throw
        }
        # The compiled fake is a real .exe; a bare `bcdedit` script must never be
        # substituted for it. Windows resolves `bcdedit` to `bcdedit.exe` via PATHEXT.
        if (Test-Path $fakeBare) { Remove-Item $fakeBare -Force }
    }
    # Set log path env var for both bash and C# fakes
    $env:UB_FAKE_BCDEdit_LOG = $logPath
    # Initialize log file
    Set-Content -Path $logPath -Value ""
    # Initialize state file
    $env:UB_FAKE_STATE_FILE = Join-Path $env:TEMP "ulli_fake_bcdedit_state.txt"
    Set-Content -Path $env:UB_FAKE_STATE_FILE -Value ""
    # Firmware entry state file path (shared by the Bash and C# fakes).
    $env:UB_FAKE_ENTRIES_FILE = Join-Path $env:TEMP "ulli_fake_bcdedit_entries.txt"
    return $fakeExe
}

# Ensure the bare `bcdedit` command name resolves to the fake implementation.
# Get-FirmwareEntriesFromBcdedit and Test-UelliEntryInFirmwareEnum invoke
# `bcdedit` directly (not via Start-Process), so a bare executable named
# `bcdedit` must be discoverable on PATH.
#
# On Unix-like systems the bare name is a second copy of the Bash fake, so both
# command names share identical behaviour. On Windows the compiled C# fake is
# `bcdedit.exe` and PowerShell resolves `bcdedit` to it through PATHEXT - a Bash
# script must never be substituted for the real Windows executable.
function New-FakeBcdEditFirmware {
    param([string]$Dir)
    if (-not (Test-Path $Dir)) { New-Item -ItemType Directory -Path $Dir | Out-Null }
    $fakeExe = Join-Path $Dir "bcdedit"
    if ([Environment]::OSVersion.Platform -eq [PlatformID]::Win32NT) {
        # Nothing to create: `bcdedit` resolves to the compiled bcdedit.exe.
        return $fakeExe
    }
    $source = Join-Path $Dir "bcdedit.exe"
    if (-not (Test-Path $source)) {
        throw "Fake BCDEdit script not found: $source. Cannot create the bare 'bcdedit' fake."
    }
    Copy-Item -Path $source -Destination $fakeExe -Force
    # chmod is only meaningful on Unix-like systems
    if ([Environment]::OSVersion.Platform -ne [PlatformID]::Win32NT) {
        chmod 755 $fakeExe
    }
    return $fakeExe
}

$script:fakeBcdDir = Join-Path $env:TEMP "ulli_boot_readiness_bcdedit"
$script:fakeBcdExe = New-FakeBcdEdit -Dir $script:fakeBcdDir
$script:fakeBcdFirmware = New-FakeBcdEditFirmware -Dir $script:fakeBcdDir
$script:oldPath = $env:PATH
$sep = [System.IO.Path]::PathSeparator
$env:PATH = "$script:fakeBcdDir$sep$env:PATH"

# Isolated, empty directory used by tests that need a command to be genuinely
# unavailable. On Windows the real bcdedit.exe lives in System32, which is
# always present on the original PATH. Restoring the original PATH therefore
# still resolves the host's real BCDEdit; pointing PATH at an empty directory
# makes the command unresolvable on both Unix and Windows without ever reaching
# the host's BCDEdit.
$script:isolatedEmptyPath = Join-Path $env:TEMP "ulli_isolated_empty_path"
if (Test-Path $script:isolatedEmptyPath) { Remove-Item $script:isolatedEmptyPath -Recurse -Force }
New-Item -ItemType Directory -Path $script:isolatedEmptyPath -Force | Out-Null

# ---------- Fake BCDEdit resolution safety ----------
# The test suite must never be able to fall through to the host's real BCDEdit.
# Verify that BOTH command names resolve into the fake directory and abort the
# whole run otherwise.
function Assert-FakeBcdEditResolution {
    $fakeDirFull = [System.IO.Path]::GetFullPath($script:fakeBcdDir)
    foreach ($name in @('bcdedit', 'bcdedit.exe')) {
        $resolved = $null
        try {
            $resolved = (Get-Command $name -CommandType Application -ErrorAction Stop | Select-Object -First 1).Source
        } catch {
            throw "Fake BCDEdit safety check failed: '$name' does not resolve to any executable. The real system BCDEdit must never be used by these tests."
        }
        if (-not $resolved) {
            throw "Fake BCDEdit safety check failed: '$name' resolved without a source path."
        }
        $resolvedFull = [System.IO.Path]::GetFullPath($resolved)
        if (-not $resolvedFull.StartsWith($fakeDirFull, [System.StringComparison]::OrdinalIgnoreCase)) {
            throw "Fake BCDEdit safety check failed: '$name' resolves to '$resolvedFull' which is outside the fake directory '$fakeDirFull'. The real system BCDEdit must never be used by these tests."
        }
    }
}
Assert-FakeBcdEditResolution

function Reset-BcdEditEnv {
    $env:UB_COPY_EXIT = '0'
    $env:UB_COPY_OUTPUT = 'The entry was successfully copied to {11111111-1111-1111-1111-111111111111}.'
    $env:UB_SET_EXIT = '0'
    $env:UB_DEFAULT_SET_EXIT = '0'
    $env:UB_ORDER_EXIT = '0'
    $env:UB_ENUM_DEFAULT = '{11111111-1111-1111-1111-111111111111}'
    $env:UB_BOOTNEXT_SET_EXIT = '0'
    $env:UB_BOOTNEXT_DELETE_EXIT = '0'
    $env:UB_BOOTNEXT_ENUM_EXIT = '0'
    $env:UB_DISPLAYORDER_SET_EXIT = '0'
    $env:UB_BOOTMGR_ENUM_EXIT = '0'
    $env:UB_FAKE_STATE_FILE = Join-Path $env:TEMP "ulli_fake_bcdedit_state.txt"
    Set-Content -Path $env:UB_FAKE_STATE_FILE -Value ''
    $env:UB_FIRMWARE_EXIT = '0'
    $env:UB_FIRMWARE_ENUM_EXIT = '0'
    $env:UB_FIRMWARE_DELETE_EXIT = '0'
    $env:UB_FIRMWARE_DELETE_NOOP = '0'
    $env:UB_FAKE_ENTRIES_FILE = Join-Path $env:TEMP "ulli_fake_bcdedit_entries.txt"
    # The entries state file is authoritative for "bcdedit /enum firmware" only
    # while it EXISTS. Removing it restores the UB_FIRMWARE_OUTPUT fixture, so
    # every test starts from a deterministic, isolated firmware state.
    if (Test-Path $env:UB_FAKE_ENTRIES_FILE) {
        Remove-Item $env:UB_FAKE_ENTRIES_FILE -Force
    }
    $env:UB_FIRMWARE_OUTPUT = @'
Firmware Application (101fffff)
----------------------------------------------------------------------
identifier {aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa}
description ExistingDistro
device partition=C:
path \\EFI\\BOOT\\BOOTx64.EFI
'@
}

# Seed the fake firmware entry state file.
# Each entry is one record: "<id>|<description>|<device>|<path>".
# Creating this file makes it authoritative for "bcdedit /enum firmware", which
# is what allows entry deletion to be verified against the fake firmware state.
function Set-FakeFirmwareEntries {
    param([string[]]$Entries)
    $path = $env:UB_FAKE_ENTRIES_FILE
    if (-not $path) { throw "UB_FAKE_ENTRIES_FILE is not configured" }
    $lines = @()
    foreach ($entry in $Entries) {
        if ([string]::IsNullOrWhiteSpace($entry)) { continue }
        $parts = $entry -split '\|'
        while ($parts.Count -lt 4) { $parts += '' }
        $lines += (($parts[0..3]) -join '|')
    }
    Set-Content -Path $path -Value $lines
}

# Read the fake firmware entry state file back as raw records.
function Get-FakeFirmwareEntryRecords {
    $path = $env:UB_FAKE_ENTRIES_FILE
    if (-not $path -or -not (Test-Path $path)) { return @() }
    $content = Get-Content -Path $path -ErrorAction SilentlyContinue
    if (-not $content) { return @() }
    return @($content | Where-Object { -not [string]::IsNullOrWhiteSpace($_) })
}

# Read the fake BootNext state value. A missing state file means "no BootNext".
function Get-FakeBootNextValue {
    $path = $env:UB_FAKE_STATE_FILE
    if (-not $path -or -not (Test-Path $path)) { return '' }
    $content = Get-Content -Path $path -Raw -ErrorAction SilentlyContinue
    if ($null -eq $content) { return '' }
    return $content.Trim()
}

# ---------- Load the production helpers from the source file ----------
$sourcePath = Join-Path $PSScriptRoot "ulli-windows.ps1"
$source = Get-Content -Path $sourcePath -Raw

function Extract-FunctionBody {
    param([string]$Source, [string]$Marker)
    $idx = $Source.IndexOf($Marker)
    if ($idx -lt 0) { throw "Could not find '$Marker' in $sourcePath" }
    $i = $idx + $Marker.Length
    $depth = 1
    $sb = [System.Text.StringBuilder]::new()
    [void]$sb.Append($marker)
    $len = $Source.Length
    while ($i -lt $len) {
        $c = $Source[$i]
        [void]$sb.Append($c)
        if ($c -eq '{') { $depth++ }
        elseif ($c -eq '}') { $depth-- }
        $i++
        if ($depth -eq 0) { break }
    }
    if ($depth -ne 0) { throw "Brace mismatch extracting '$Marker'" }
    return $sb.ToString()
}

$functionMarkers = @(
    'function New-UefiBootEntry {',
    'function Test-UelliFirmwareDefault {',
    'function Test-UelliEntryDevice {',
    'function Test-UelliEntryInFirmwareEnum {',
    'function Select-UelliExistingBootEntry {',
    'function Get-FirmwareEntriesFromBcdedit {',
    'function Set-FirmwareDefault {',
    'function Set-UelliFirmwareBootNext {',
    'function Clear-UelliFirmwareBootNext {',
    'function Reset-UelliFirmwareBootNextState {',
    'function Register-UelliPendingEntryDeletion {',
    'function Clear-UelliPendingEntryDeletion {',
    'function Resolve-UelliPendingEntryDeletion {',
    'function Invoke-UelliBootOutcomeRecovery {',
    'function Get-UelliFirmwareBootNext {',
    'function Configure-UelliBootEntry {',
    'function Get-UelliBootStatusText {',
    'function Test-UelliBootRestartEligible {',
    'function Start-Installation {'
)

foreach ($marker in $functionMarkers) {
    $body = Extract-FunctionBody -Source $source -Marker $marker
    . ([scriptblock]::Create($body))
}

# Capture production functions for integration tests
$script:prod_SetUelliFirmwareBootNext = { param([string]$Guid) Set-UelliFirmwareBootNext -Guid $Guid }
$script:prod_GetUelliFirmwareBootNext = { Get-UelliFirmwareBootNext }
$script:prod_ClearUelliFirmwareBootNext = { param([string]$ExpectedGuid) Clear-UelliFirmwareBootNext -ExpectedGuid $ExpectedGuid }
$script:prod_ResetUelliFirmwareBootNextState = { Reset-UelliFirmwareBootNextState }
$script:prod_ResolveUelliPendingEntryDeletion = { Resolve-UelliPendingEntryDeletion }
$script:prod_InvokeUelliBootOutcomeRecovery = { param([bool]$OneTimeBootRequested) Invoke-UelliBootOutcomeRecovery -OneTimeBootRequested:$OneTimeBootRequested }

# ---------- Fake BCDEdit invocation log parsing ----------
# The fake logs every invocation as:
#   INVOCATION:<uuid> ARGS:<argc> ARG:<arg1> ARG:<arg2> ...
# Parse that into structured argument vectors so tests can assert the exact
# argument count, order and values instead of matching independent substrings.
function Get-BcdEditInvocations {
    $logPath = Join-Path $env:TEMP "last_bcdedit_args.txt"
    $invocations = @()
    if (-not (Test-Path $logPath)) { return $invocations }
    foreach ($line in (Get-Content -Path $logPath -ErrorAction SilentlyContinue)) {
        if (-not $line) { continue }
        if ($line -notmatch '^INVOCATION:\S+\s+ARGS:(\d+)(.*)$') { continue }
        $declaredCount = [int]$matches[1]
        $rest = $matches[2]
        $parsedArgs = @()
        foreach ($m in [regex]::Matches($rest, ' ARG:(.*?)(?= ARG:|$)')) {
            $parsedArgs += $m.Groups[1].Value
        }
        $invocations += [PSCustomObject]@{
            Args = @($parsedArgs)
            ArgCount = $declaredCount
        }
    }
    return $invocations
}

# Return only the invocations whose first argument matches the given command.
function Get-BcdEditInvocationsFor {
    param([string]$Command)
    return @(Get-BcdEditInvocations | Where-Object { $_.Args.Count -gt 0 -and $_.Args[0] -eq $Command })
}

# Assert that an invocation has exactly the expected argument vector.
function Assert-ExactArgs {
    param(
        [Parameter(Mandatory = $true)]$Invocation,
        [Parameter(Mandatory = $true)][string[]]$Expected,
        [string]$Message = "BCDEdit argument vector mismatch"
    )
    Assert-True ($Invocation.ArgCount -eq $Expected.Count) "$Message (argument count: expected $($Expected.Count), got $($Invocation.ArgCount))"
    for ($i = 0; $i -lt $Expected.Count; $i++) {
        $actual = if ($i -lt $Invocation.Args.Count) { $Invocation.Args[$i] } else { '<missing>' }
        Assert-True ($actual -ceq $Expected[$i]) "$Message (argument $($i + 1): expected '$($Expected[$i])', got '$actual')"
    }
}

# ---------- Test harness ----------
function Reset-Mocks {
    $script:mockLogEntries.Clear()
    $script:mockStatuses.Clear()
    $script:mockRestartCalled = $false
    $script:uefiBootReady = $false
    # Reset lifecycle state to prevent leakage between tests
    $script:oneTimeBootSucceeded = $false
    $script:firmwareBootNextGuid = $null
    $script:pendingBootNextGuid = $null
    $script:pendingEntryDeletionGuid = $null
    # Reset helper counters used by injected dependency stubs
    $script:fwBootNextCallCount = 0
    # Clear the fake invocation log so command-order assertions start from zero
    $logPath = Join-Path $env:TEMP "last_bcdedit_args.txt"
    if (Test-Path $logPath) { Set-Content -Path $logPath -Value '' }
    Reset-BcdEditEnv
}

function Assert-True {
    [CmdletBinding()]
    param([bool]$Condition, [string]$Message)
    if (-not $Condition) {
        $script:failures.Add($Message)
        throw $Message
    }
}

function Assert-False {
    [CmdletBinding()]
    param([bool]$Condition, [string]$Message)
    if ($Condition) {
        $script:failures.Add($Message)
        throw $Message
    }
}

function Assert-LogContains {
    [CmdletBinding()]
    param([string]$Pattern, [switch]$IsError, [string]$Message = "Log should contain '$Pattern'")
    $matches = Get-LogMessage -IsError:$IsError | Where-Object { $_ -like "*$Pattern*" }
    Assert-True ($matches.Count -gt 0) $Message
}

function Assert-LogNotContains {
    [CmdletBinding()]
    param([string]$Pattern, [switch]$IsError, [string]$Message = "Log should not contain '$Pattern'")
    $matches = Get-LogMessage -IsError:$IsError | Where-Object { $_ -like "*$Pattern*" }
    Assert-True ($matches.Count -eq 0) $Message
}

function Run-Test {
    [CmdletBinding()]
    param([string]$Name, [scriptblock]$Body)
    try {
        & $Body
        $script:testsPassed++
        Write-Host "PASS: $Name"
    } catch {
        $script:testsFailed++
        $script:failures.Add([PSCustomObject]@{ Name = $Name; Error = $_ })
        Write-Host "FAIL: $Name : $_"
    }
}

# ---------- 1. New-UefiBootEntry: success ----------
Run-Test "New-UefiBootEntry: bcdedit success returns the new GUID" {
    Reset-Mocks
    $env:UB_COPY_OUTPUT = 'The entry was successfully copied to {22222222-2222-2222-2222-222222222222}.'
    $env:UB_ENUM_DEFAULT = '{22222222-2222-2222-2222-222222222222}'
    $env:UB_FIRMWARE_OUTPUT = @'
Firmware Application (101fffff)
----------------------------------------------------------------------
identifier {22222222-2222-2222-2222-222222222222}
description TestDistro
device partition=C:
path \EFI\BOOT\BOOTx64.EFI
'@
    $guid = New-UefiBootEntry -DistroName "TestDistro" -DevicePartition "C:" -EfiPath "\EFI\BOOT\BOOTx64.EFI" -SetAsDefault:$true
    Assert-True ($guid -eq '{22222222-2222-2222-2222-222222222222}') "expected GUID, got $guid"
    Assert-LogContains "set as the firmware default"
}

# ── 2. /copy failure ─────────────────────────────────────────────────────────
Run-Test "New-UefiBootEntry: bcdedit /copy failure returns null" {
    Reset-Mocks
    $env:UB_COPY_EXIT = '1'
    $guid = New-UefiBootEntry -DistroName "TestDistro" -DevicePartition "C:" -EfiPath "\EFI\BOOT\\BOOTx64.EFI"
    Assert-True ($null -eq $guid) "expected null, got $guid"
    Assert-LogContains "bcdedit /copy failed" -IsError
}

# ── 3. /copy succeeds but output is unparseable (orphan uncertainty) ─────────
Run-Test "New-UefiBootEntry: unparseable /copy output logs uncertainty, returns null" {
    Reset-Mocks
    $env:UB_COPY_OUTPUT = 'The operation completed successfully.'
    $guid = New-UefiBootEntry -DistroName "TestDistro" -DevicePartition "C:" -EfiPath "\\EFI\\BOOT\\BOOTx64.EFI"
    Assert-True ($null -eq $guid) "expected null on unparseable output, got $guid"
    Assert-LogContains "no entry GUID could be parsed" -IsError
    Assert-LogContains "will not be deleted or modified" -IsError
}

# ── 3b. /copy output with TWO GUIDs (ambiguous) → null ───────────────────────
Run-Test "New-UefiBootEntry: ambiguous /copy output (two GUIDs) returns null" {
    Reset-Mocks
    $env:UB_COPY_OUTPUT = 'The entry was successfully copied to {11111111-1111-1111-1111-111111111111} and {22222222-2222-2222-2222-222222222222}.'
    $guid = New-UefiBootEntry -DistroName "TestDistro" -DevicePartition "C:" -EfiPath "\\EFI\\BOOT\\BOOTx64.EFI"
    Assert-True ($null -eq $guid) "expected null on ambiguous output, got $guid"
    Assert-LogContains "did not contain exactly one entry GUID" -IsError
    # No cleanup log for an entry we cannot claim as our own.
    Assert-LogNotContains "Created new entry"
}

# ── 3c. /copy output with a malformed identifier (non-canonical GUID) → null ─
Run-Test "New-UefiBootEntry: malformed /copy identifier returns null" {
    Reset-Mocks
    $env:UB_COPY_OUTPUT = 'The entry was successfully copied to not-a-guid-at-all.'
    $guid = New-UefiBootEntry -DistroName "TestDistro" -DevicePartition "C:" -EfiPath "\\EFI\\BOOT\\BOOTx64.EFI"
    Assert-True ($null -eq $guid) "expected null on malformed output, got $guid"
    Assert-LogContains "no entry GUID could be parsed" -IsError
}

# ── 4. device/set failure cleans up and returns null ─────────────────────────
Run-Test "New-UefiBootEntry: device set failure cleans up and returns null" {
    Reset-Mocks
    $env:UB_SET_EXIT = '1'
    $guid = New-UefiBootEntry -DistroName "TestDistro" -DevicePartition "C:" -EfiPath "\\EFI\\BOOT\\BOOTx64.EFI"
    Assert-True ($null -eq $guid) "expected null, got $guid"
    Assert-LogContains "Failed to set device" -IsError
}

# ── 5. firmware default set failure cleans up and returns null ────────────────
Run-Test "New-UefiBootEntry: firmware default set failure cleans up and returns null" {
    Reset-Mocks
    $env:UB_COPY_OUTPUT = 'The entry was successfully copied to {33333333-3333-3333-3333-333333333333}.'
    $env:UB_FIRMWARE_OUTPUT = @'
Firmware Application (101fffff)
----------------------------------------------------------------------
identifier {33333333-3333-3333-3333-333333333333}
description TestDistro
device partition=C:
path \EFI\BOOT\BOOTx64.EFI
'@
    $env:UB_DEFAULT_SET_EXIT = '1'
    $guid = New-UefiBootEntry -DistroName "TestDistro" -DevicePartition "C:" -EfiPath "\\EFI\\BOOT\\BOOTx64.EFI" -SetAsDefault:$true
    Assert-True ($null -eq $guid) "expected null, got $guid"
    Assert-LogContains "Failed to set firmware default" -IsError
}

# ── 6. default verification failure returns null ──────────────────────────────
Run-Test "New-UefiBootEntry: firmware default verification failure returns null" {
    Reset-Mocks
    $env:UB_COPY_OUTPUT = 'The entry was successfully copied to {33333333-3333-3333-3333-333333333333}.'
    $env:UB_ENUM_DEFAULT = '{44444444-4444-4444-4444-444444444444}'
    $env:UB_FIRMWARE_OUTPUT = @'
Firmware Application (101fffff)
----------------------------------------------------------------------
identifier {33333333-3333-3333-3333-333333333333}
description TestDistro
device partition=C:
path \EFI\BOOT\BOOTx64.EFI
'@
    $guid = New-UefiBootEntry -DistroName "TestDistro" -DevicePartition "C:" -EfiPath "\\EFI\\BOOT\\BOOTx64.EFI" -SetAsDefault:$true
    Assert-True ($null -eq $guid) "expected null when default not verified, got $guid"
    Assert-LogContains "Firmware default verification failed" -IsError
}

# ---------- 7. Test-UelliFirmwareDefault ---------
Run-Test "Test-UelliFirmwareDefault: matching default returns true" {
    Reset-Mocks
    $env:UB_ENUM_DEFAULT = '{55555555-5555-5555-5555-555555555555}'
    Assert-True ((Test-UelliFirmwareDefault -Guid '{55555555-5555-5555-5555-555555555555}') -eq $true)
}

Run-Test "Test-UelliFirmwareDefault: different default returns false" {
    Reset-Mocks
    $env:UB_ENUM_DEFAULT = '{66666666-6666-6666-6666-666666666666}'
    Assert-True ((Test-UelliFirmwareDefault -Guid '{55555555-5555-5555-5555-555555555555}') -eq $false)
}

Run-Test "Test-UelliFirmwareDefault: malformed default output returns false" {
    Reset-Mocks
    $env:UB_ENUM_DEFAULT = 'not-a-guid'
    Assert-True ((Test-UelliFirmwareDefault -Guid '{55555555-5555-5555-5555-555555555555}') -eq $false)
}

Run-Test "Test-UelliFirmwareDefault: empty default output returns false" {
    Reset-Mocks
    $env:UB_ENUM_DEFAULT = ''
    Assert-True ((Test-UelliFirmwareDefault -Guid '{55555555-5555-5555-5555-555555555555}') -eq $false)
}

# ---------- 8. Test-UelliEntryDevice ----------
Run-Test "Test-UelliEntryDevice: partition=D matches drive D" {
    $entry = @{ Device = 'partition=D:' }
    Assert-True ((Test-UelliEntryDevice -Entry $entry -BootDriveLetter 'D') -eq $true)
}

Run-Test "Test-UelliEntryDevice: partition=E does not match drive D" {
    $entry = @{ Device = 'partition=E:' }
    Assert-True ((Test-UelliEntryDevice -Entry $entry -BootDriveLetter 'D') -eq $false)
}

Run-Test "Test-UelliEntryDevice: missing device returns false" {
    $entry = @{ ID = '{abc}' }
    Assert-True ((Test-UelliEntryDevice -Entry $entry -BootDriveLetter 'D') -eq $false)
}

Run-Test "Test-UelliEntryDevice: HardiskVolume resolving to matching drive letter matches" {
    $entry = @{ ID = '{h}'; Description = 'X'; Device = 'partition=\Device\HarddiskVolume2' }
    $resolver = { param([string]$DevicePath) 'D' }
    Assert-True ((Test-UelliEntryDevice -Entry $entry -BootDriveLetter 'D' -ResolveDriveLetter $resolver) -eq $true)
}

Run-Test "Test-UelliEntryDevice: HardiskVolume resolving to a different drive letter does not match" {
    $entry = @{ ID = '{h}'; Description = 'X'; Device = 'partition=\Device\HarddiskVolume2' }
    $resolver = { param([string]$DevicePath) 'E' }
    Assert-True ((Test-UelliEntryDevice -Entry $entry -BootDriveLetter 'D' -ResolveDriveLetter $resolver) -eq $false)
}

Run-Test "Test-UelliEntryDevice: HardiskVolume that cannot be resolved is unmatched (fail closed)" {
    $entry = @{ ID = '{h}'; Description = 'X'; Device = 'partition=\Device\HarddiskVolume2' }
    $resolver = { param([string]$DevicePath) $null }
    Assert-True ((Test-UelliEntryDevice -Entry $entry -BootDriveLetter 'D' -ResolveDriveLetter $resolver) -eq $false)
}

Run-Test "Test-UelliEntryDevice: unsupported device representation is unmatched (fail closed)" {
    foreach ($device in @('partition=\Device\HarddiskVolume2\extra', 'partition=\Device\HarddiskVolume', 'removable=USB', '')) {
        $entry = @{ ID = '{x}'; Device = $device }
        Assert-True ((Test-UelliEntryDevice -Entry $entry -BootDriveLetter 'D') -eq $false) "device '$device' should not be matched"
    }
}

# ---------- 9. Select-UelliExistingBootEntry ----------
Run-Test "Select-UelliExistingBootEntry: exact single match with device -> reused" {
    Reset-Mocks
    $entries = @(
        @{ ID = '{a}'; Description = 'Linux Mint 22.3'; Device = 'partition=D:'; Path = '\EFI\BOOT\BOOTx64.EFI' }
    )
    $sel = Select-UelliExistingBootEntry -BootEntries $entries -DistroName 'Linux Mint 22.3' -BootDriveLetter 'D' -EfiPath '\EFI\BOOT\BOOTx64.EFI'
    Assert-True ($sel.ID -eq '{a}') "expected {a}, got $($sel.ID)"
}

Run-Test "Select-UelliExistingBootEntry: multiple exact matches -> ambiguous, null" {
    Reset-Mocks
    $entries = @(
        @{ ID = '{a}'; Description = 'Linux Mint 22.3'; Device = 'partition=D:'; Path = '\EFI\BOOT\BOOTx64.EFI' },
        @{ ID = '{b}'; Description = 'Linux Mint 22.3'; Device = 'partition=D:'; Path = '\\EFI\\BOOT\\BOOTx64.EFI' }
    )
    $sel = Select-UelliExistingBootEntry -BootEntries $entries -DistroName 'Linux Mint 22.3' -BootDriveLetter 'D' -EfiPath '\EFI\BOOT\BOOTx64.EFI'
    Assert-True ($null -eq $sel) "expected null for ambiguous entries, got $($sel.ID)"
    Assert-LogContains "refusing to modify any of them" -IsError
}

Run-Test "Select-UelliExistingBootEntry: no exact match -> null (no substring fallback)" {
    Reset-Mocks
    $entries = @(
        @{ ID = '{a}'; Description = 'Some Other Distro'; Device = 'partition=C:'; Path = '\EFI\BOOT\BOOTx64.EFI' }
    )
    $sel = Select-UelliExistingBootEntry -BootEntries $entries -DistroName 'Linux Mint 22.3' -BootDriveLetter 'D' -EfiPath '\EFI\BOOT\BOOTx64.EFI'
    Assert-True ($null -eq $sel) "expected null when no exact match, got $($sel.ID)"
}

# Test: Reused entries are never deleted during rollback
Run-Test "Integration: Reused entries are never deleted during rollback" {
    Reset-Mocks
    $env:UB_COPY_OUTPUT = 'The entry was successfully copied to {ffffffff-ffff-ffff-ffff-ffffffffffff}.'
    $env:UB_FIRMWARE_OUTPUT = @'
Firmware Application (101fffff)
----------------------------------------------------------------------
identifier {aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa}
description ExistingDistro
device partition=C:
path \\EFI\\BOOT\\BOOTx64.EFI
'@
    $env:UB_DISPLAYORDER_SET_EXIT = '0'
    $env:UB_DEFAULT_SET_EXIT = '0'
    $env:UB_BOOTNEXT_SET_EXIT = '1'
    $env:UB_ENUM_DEFAULT = '{current}'
    $env:UB_FIRMWARE_ENUM_EXIT = '0'
    $env:UB_FIRMWARE_EXIT = '0'
    $stateFile = $env:UB_FAKE_STATE_FILE
    Set-Content -Path $stateFile -Value '{aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa}'

    $result = Configure-UelliBootEntry `
        -DistroName "TestDistro" `
        -BootDriveLetter 'C' `
        -EfiPath "\\EFI\\BOOT\\BOOTx64.EFI" `
        -OneTimeBoot `
        -NewUefiBootEntry { param($d,$dp,$ep,[switch]$SetAsDefault) '{ffffffff-ffff-ffff-ffff-ffffffffffff}' } `
        -GetFirmwareEntries { @(
            @{ ID = '{aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa}'; Description = 'ExistingDistro'; Device = 'partition=C:'; Path = '\\EFI\\BOOT\\BOOTx64.EFI' }
        ) } `
        -SetFirmwareDefault { $true } `
        -SetFirmwareBootNext { param($g) $script:pendingBootNextGuid = $g; $true } `
        -GetFirmwareDefault { '{ffffffff-ffff-ffff-ffff-ffffffffffff}' } `
        -GetFirmwareBootNext { @{ Failed = $false; BootNext = '{aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa}' } }

    Assert-True ($result.Ready -eq $false) "Readiness should be false when BootNext write fails"
    # The existing entry should NOT be deleted (it's reused, not created by ULLI)
    # Verify no /delete command was issued for the existing entry
    $logPath = Join-Path $env:TEMP "last_bcdedit_args.txt"
    $logContent = Get-Content -Path $logPath -ErrorAction SilentlyContinue
    Assert-True (-not ($logContent -match '/delete.*aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa')) "Reused entry should not be deleted"
    # Clean up
    $script:oneTimeBootSucceeded = $false
    $script:firmwareBootNextGuid = $null
    $script:pendingBootNextGuid = $null
}

# Test: Successful write + readback returns OneTimeBootSucceeded = true
Run-Test "Integration: Configure-UelliBootEntry returns OneTimeBootSucceeded=true on full success" {
    Reset-Mocks
    $env:UB_COPY_OUTPUT = 'The entry was successfully copied to {ffffffff-ffff-ffff-ffff-ffffffffffff}.'
    $env:UB_FIRMWARE_OUTPUT = @'
Firmware Application (101fffff)
----------------------------------------------------------------------
identifier {ffffffff-ffff-ffff-ffff-ffffffffffff}
description TestDistro
device partition=C:
path \\EFI\\BOOT\\BOOTx64.EFI
'@
    $env:UB_DISPLAYORDER_SET_EXIT = '0'
    $env:UB_DEFAULT_SET_EXIT = '0'
    $env:UB_BOOTNEXT_SET_EXIT = '0'
    $env:UB_ENUM_DEFAULT = '{current}'
    $env:UB_FIRMWARE_ENUM_EXIT = '0'
    $env:UB_FIRMWARE_EXIT = '0'
    $script:fwBootNextCallCount = 0
    $result = Configure-UelliBootEntry `
        -DistroName "TestDistro" `
        -BootDriveLetter 'C' `
        -EfiPath "\\EFI\\BOOT\\BOOTx64.EFI" `
        -OneTimeBoot `
        -NewUefiBootEntry { param($d,$dp,$ep,[switch]$SetAsDefault) '{ffffffff-ffff-ffff-ffff-ffffffffffff}' } `
        -GetFirmwareEntries { @() } `
        -SetFirmwareDefault { $true } `
        -SetFirmwareBootNext { param($g) & $script:prod_SetUelliFirmwareBootNext $g } `
        -GetFirmwareDefault { '{ffffffff-ffff-ffff-ffff-ffffffffffff}' } `
        -GetFirmwareBootNext {
            $script:fwBootNextCallCount++
            if ($script:fwBootNextCallCount -eq 1) { @{ Failed = $false; BootNext = '' } }
            else { @{ Failed = $false; BootNext = '{ffffffff-ffff-ffff-ffff-ffffffffffff}' } }
        }

    Assert-True ($result.Ready -eq $true) "Readiness should be true on full success"
    Assert-True ($result.OneTimeBootSucceeded -eq $true) "OneTimeBootSucceeded should be true on full success"
    Assert-True ($result.BootNextGuid -eq '{ffffffff-ffff-ffff-ffff-ffffffffffff}') "BootNextGuid should be tracked"
}

# Test: Failed readback returns OneTimeBootSucceeded = false
# Simulate verification failure by making the fake bcdedit's /enum {fwbootmgr} fail
Run-Test "Integration: Configure-UelliBootEntry returns OneTimeBootSucceeded=false on readback failure" {
    Reset-Mocks
    $script:fwBootNextCallCount = 0
    $env:UB_COPY_OUTPUT = 'The entry was successfully copied to {ffffffff-ffff-ffff-ffff-ffffffffffff}.'
    $env:UB_FIRMWARE_OUTPUT = @'
Firmware Application (101fffff)
----------------------------------------------------------------------
identifier {ffffffff-ffff-ffff-ffff-ffffffffffff}
description TestDistro
device partition=C:
path \\EFI\\BOOT\\BOOTx64.EFI
'@
    $env:UB_DISPLAYORDER_SET_EXIT = '0'
    $env:UB_DEFAULT_SET_EXIT = '0'
    $env:UB_BOOTNEXT_SET_EXIT = '0'
    $env:UB_ENUM_DEFAULT = '{current}'
    $env:UB_FIRMWARE_ENUM_EXIT = '0'
    $env:UB_FIRMWARE_EXIT = '0'
    # Make verification read fail - use unique GUID to avoid state conflicts
    $env:UB_BOOTNEXT_ENUM_EXIT = '1'
    $result = Configure-UelliBootEntry `
        -DistroName "TestDistro" `
        -BootDriveLetter 'C' `
        -EfiPath "\\EFI\\BOOT\\BOOTx64.EFI" `
        -OneTimeBoot `
        -NewUefiBootEntry { param($d,$dp,$ep,[switch]$SetAsDefault) '{ffffffff-ffff-ffff-ffff-ffffffffffff}' } `
        -GetFirmwareEntries { @() } `
        -SetFirmwareDefault { $true } `
        -SetFirmwareBootNext { param($g) & $script:prod_SetUelliFirmwareBootNext $g } `
        -GetFirmwareDefault { '{ffffffff-ffff-ffff-ffff-ffffffffffff}' } `
        -GetFirmwareBootNext {
            $script:fwBootNextCallCount++
            if ($script:fwBootNextCallCount -eq 1) { @{ Failed = $false; BootNext = '' } }
            else { @{ Failed = $false; BootNext = '{eeeeeeee-eeee-eeee-eeee-eeeeeeeeeeee}' } }
        }

    Assert-True ($result.Ready -eq $false) "Readiness should be false on readback failure"
    Assert-True ($result.OneTimeBootSucceeded -eq $false) "OneTimeBootSucceeded should be false on readback failure"
    # Ownership should still be tracked for cleanup
    Assert-True ($script:firmwareBootNextGuid -eq '{ffffffff-ffff-ffff-ffff-ffffffffffff}' -or $script:pendingBootNextGuid -eq '{ffffffff-ffff-ffff-ffff-ffffffffffff}') "Ownership should be tracked for cleanup"
    # Clean up
    $script:oneTimeBootSucceeded = $false
    $script:firmwareBootNextGuid = $null
    $script:pendingBootNextGuid = $null
}

# Test: Cleanup runs when success flag is false but ownership exists
Run-Test "Integration: Reset-UelliFirmwareBootNextState cleans up when success flag is false but ownership exists" {
    Reset-Mocks
    $script:oneTimeBootSucceeded = $false
    $script:firmwareBootNextGuid = '{ffffffff-ffff-ffff-ffff-ffffffffffff}'
    $script:pendingBootNextGuid = $null
    $env:UB_BOOTNEXT_DELETE_EXIT = '0'
    $env:UB_ENUM_DEFAULT = '{current}'
    $stateFile = $env:UB_FAKE_STATE_FILE
    Set-Content -Path $stateFile -Value '{ffffffff-ffff-ffff-ffff-ffffffffffff}'

    $ok = Reset-UelliFirmwareBootNextState
    Assert-True ($ok -eq $true) "Cleanup should succeed when ownership exists"
    Assert-True ($script:oneTimeBootSucceeded -eq $false) "Lifecycle flag should be reset after successful cleanup"
    Assert-True ($script:firmwareBootNextGuid -eq $null) "firmwareBootNextGuid should be cleared"
    Assert-True ($script:pendingBootNextGuid -eq $null) "pendingBootNextGuid should be cleared"
}

# Test: Cleanup fails and preserves ownership
Run-Test "Integration: Reset-UelliFirmwareBootNextState preserves ownership when cleanup fails" {
    Reset-Mocks
    $script:oneTimeBootSucceeded = $true
    $script:firmwareBootNextGuid = '{ffffffff-ffff-ffff-ffff-ffffffffffff}'
    $script:pendingBootNextGuid = $null
    $env:UB_BOOTNEXT_DELETE_EXIT = '1'
    $env:UB_ENUM_DEFAULT = '{current}'
    $stateFile = $env:UB_FAKE_STATE_FILE
    Set-Content -Path $stateFile -Value '{ffffffff-ffff-ffff-ffff-ffffffffffff}'

    $ok = Reset-UelliFirmwareBootNextState
    Assert-True ($ok -eq $false) "Cleanup should fail when delete fails"
    Assert-True ($script:oneTimeBootSucceeded -eq $true) "Lifecycle flag should be preserved on cleanup failure"
    Assert-True ($script:firmwareBootNextGuid -eq '{ffffffff-ffff-ffff-ffff-ffffffffffff}') "Ownership GUID should be preserved"
    # Clean up
    $script:oneTimeBootSucceeded = $false
    $script:firmwareBootNextGuid = $null
    $script:pendingBootNextGuid = $null
}

# Test: Cleanup is no-op when no ownership exists
Run-Test "Integration: Reset-UelliFirmwareBootNextState is no-op when no ownership exists" {
    Reset-Mocks
    $script:oneTimeBootSucceeded = $false
    $script:firmwareBootNextGuid = $null
    $script:pendingBootNextGuid = $null
    $env:UB_BOOTNEXT_DELETE_EXIT = '0'
    $env:UB_ENUM_DEFAULT = '{current}'

    $ok = Reset-UelliFirmwareBootNextState
    Assert-True ($ok -eq $true) "No-op cleanup should succeed"
    Assert-True ($script:oneTimeBootSucceeded -eq $false) "Lifecycle flag should remain false"
}

# Test: Pending-only ownership is recoverable
Run-Test "Integration: Reset-UelliFirmwareBootNextState cleans up pending-only ownership" {
    Reset-Mocks
    $script:oneTimeBootSucceeded = $false
    $script:firmwareBootNextGuid = $null
    $script:pendingBootNextGuid = '{ffffffff-ffff-ffff-ffff-ffffffffffff}'
    $env:UB_BOOTNEXT_DELETE_EXIT = '0'
    $env:UB_ENUM_DEFAULT = '{current}'
    $stateFile = $env:UB_FAKE_STATE_FILE
    Set-Content -Path $stateFile -Value '{ffffffff-ffff-ffff-ffff-ffffffffffff}'

    $ok = Reset-UelliFirmwareBootNextState
    Assert-True ($ok -eq $true) "Cleanup should succeed with pending-only ownership"
    Assert-True ($script:oneTimeBootSucceeded -eq $false) "Lifecycle flag should be reset"
    Assert-True ($script:pendingBootNextGuid -eq $null) "Pending GUID should be cleared"
    Assert-True ($script:firmwareBootNextGuid -eq $null) "Confirmed GUID should be null"
}

# Test: Conflicting GUIDs abort cleanup
Run-Test "Integration: Reset-UelliFirmwareBootNextState fails when pending and confirmed differ" {
    Reset-Mocks
    $script:oneTimeBootSucceeded = $true
    $script:firmwareBootNextGuid = '{aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa}'
    $script:pendingBootNextGuid = '{bbbbbbbb-bbbb-bbbb-bbbb-bbbbbbbbbbbb}'
    $env:UB_BOOTNEXT_DELETE_EXIT = '0'
    $env:UB_ENUM_DEFAULT = '{current}'

    $ok = Reset-UelliFirmwareBootNextState
    Assert-True ($ok -eq $false) "Cleanup should fail when GUIDs conflict"
    Assert-True ($script:oneTimeBootSucceeded -eq $true) "Lifecycle flag should be preserved"
    Assert-True ($script:firmwareBootNextGuid -eq '{aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa}') "Confirmed GUID should be preserved"
    Assert-True ($script:pendingBootNextGuid -eq '{bbbbbbbb-bbbb-bbbb-bbbb-bbbbbbbbbbbb}') "Pending GUID should be preserved"
    # Clean up
    $script:oneTimeBootSucceeded = $false
    $script:firmwareBootNextGuid = $null
    $script:pendingBootNextGuid = $null
}

# Test: Empty firmware BootNext allows stale ownership to be retired
Run-Test "Integration: Reset-UelliFirmwareBootNextState retires stale ownership when firmware is empty" {
    Reset-Mocks
    $script:oneTimeBootSucceeded = $true
    $script:firmwareBootNextGuid = '{ffffffff-ffff-ffff-ffff-ffffffffffff}'
    $script:pendingBootNextGuid = $null
    $env:UB_BOOTNEXT_DELETE_EXIT = '0'
    $env:UB_ENUM_DEFAULT = '{current}'
    $stateFile = $env:UB_FAKE_STATE_FILE
    Set-Content -Path $stateFile -Value ''

    $ok = Reset-UelliFirmwareBootNextState
    Assert-True ($ok -eq $true) "Cleanup should succeed when firmware BootNext is empty"
    Assert-True ($script:oneTimeBootSucceeded -eq $false) "Lifecycle flag should be reset"
    Assert-True ($script:firmwareBootNextGuid -eq $null) "firmwareBootNextGuid should be cleared"
}

# Test: Different firmware BootNext is preserved (fail closed)
Run-Test "Integration: Reset-UelliFirmwareBootNextState preserves different firmware BootNext" {
    Reset-Mocks
    $script:oneTimeBootSucceeded = $true
    $script:firmwareBootNextGuid = '{ffffffff-ffff-ffff-ffff-ffffffffffff}'
    $script:pendingBootNextGuid = $null
    $env:UB_BOOTNEXT_DELETE_EXIT = '0'
    $env:UB_ENUM_DEFAULT = '{current}'
    $stateFile = $env:UB_FAKE_STATE_FILE
    Set-Content -Path $stateFile -Value '{eeeeeeee-eeee-eeee-eeee-eeeeeeeeeeee}'

    $ok = Reset-UelliFirmwareBootNextState
    Assert-True ($ok -eq $false) "Cleanup should fail when firmware has different GUID"
    Assert-True ($script:oneTimeBootSucceeded -eq $true) "Lifecycle flag should be preserved"
    Assert-True ($script:firmwareBootNextGuid -eq '{ffffffff-ffff-ffff-ffff-ffffffffffff}') "Ownership GUID should be preserved"
    # Clean up
    $script:oneTimeBootSucceeded = $false
    $script:firmwareBootNextGuid = $null
    $script:pendingBootNextGuid = $null
}

# Test: Enumeration failure preserves tracking information
Run-Test "Integration: Reset-UelliFirmwareBootNextState preserves ownership when enumeration fails" {
    Reset-Mocks
    $script:oneTimeBootSucceeded = $true
    $script:firmwareBootNextGuid = '{ffffffff-ffff-ffff-ffff-ffffffffffff}'
    $script:pendingBootNextGuid = $null
    $env:UB_BOOTNEXT_DELETE_EXIT = '0'
    $env:UB_ENUM_DEFAULT = '{current}'
    $env:UB_BOOTNEXT_ENUM_EXIT = '1'

    $ok = Reset-UelliFirmwareBootNextState
    Assert-True ($ok -eq $false) "Cleanup should fail when enumeration fails"
    Assert-True ($script:oneTimeBootSucceeded -eq $true) "Lifecycle flag should be preserved"
    Assert-True ($script:firmwareBootNextGuid -eq '{ffffffff-ffff-ffff-ffff-ffffffffffff}') "Ownership GUID should be preserved"
    # Clean up
    $script:oneTimeBootSucceeded = $false
    $script:firmwareBootNextGuid = $null
    $script:pendingBootNextGuid = $null
}

# Test: Exact BCDEdit arguments for /set {fwbootmgr} bootsequence
Run-Test "Integration: Exact BCDEdit arguments for /set {fwbootmgr} bootsequence" {
    Reset-Mocks
    $script:fwBootNextCallCount = 0
    $env:UB_COPY_OUTPUT = 'The entry was successfully copied to {ffffffff-ffff-ffff-ffff-ffffffffffff}.'
    $env:UB_FIRMWARE_OUTPUT = @'
Firmware Application (101fffff)
----------------------------------------------------------------------
identifier {ffffffff-ffff-ffff-ffff-ffffffffffff}
description TestDistro
device partition=C:
path \\EFI\\BOOT\\BOOTx64.EFI
'@
    $env:UB_DISPLAYORDER_SET_EXIT = '0'
    $env:UB_DEFAULT_SET_EXIT = '0'
    $env:UB_BOOTNEXT_SET_EXIT = '0'
    $env:UB_ENUM_DEFAULT = '{current}'
    $env:UB_FIRMWARE_ENUM_EXIT = '0'
    $env:UB_FIRMWARE_EXIT = '0'
    $env:UB_BOOTNEXT_ENUM_EXIT = '0'
    $stateFile = $env:UB_FAKE_STATE_FILE
    Set-Content -Path $stateFile -Value '{ffffffff-ffff-ffff-ffff-ffffffffffff}'
    $logPath = Join-Path $env:TEMP "last_bcdedit_args.txt"
    Set-Content -Path $logPath -Value ""

    $result = Configure-UelliBootEntry `
        -DistroName "TestDistro" `
        -BootDriveLetter 'C' `
        -EfiPath "\\EFI\\BOOT\\BOOTx64.EFI" `
        -OneTimeBoot `
        -NewUefiBootEntry { param($d,$dp,$ep,[switch]$SetAsDefault) '{ffffffff-ffff-ffff-ffff-ffffffffffff}' } `
        -GetFirmwareEntries { @() } `
        -SetFirmwareDefault { $true } `
        -SetFirmwareBootNext { param($g) & $script:prod_SetUelliFirmwareBootNext $g } `
        -GetFirmwareDefault { '{ffffffff-ffff-ffff-ffff-ffffffffffff}' } `
        -GetFirmwareBootNext {
            $script:fwBootNextCallCount++
            if ($script:fwBootNextCallCount -eq 1) { @{ Failed = $false; BootNext = '' } }
            else { @{ Failed = $false; BootNext = '{ffffffff-ffff-ffff-ffff-ffffffffffff}' } }
        }

    # Verify EXACT BCDEdit argument vectors. Independent substring/regex checks are
    # insufficient: they cannot prove argument order, count or boundaries.
    $setInvocations = @(Get-BcdEditInvocationsFor '/set' | Where-Object { $_.Args.Count -ge 3 -and $_.Args[1] -eq '{fwbootmgr}' -and $_.Args[2] -eq 'bootsequence' })
    Assert-True ($setInvocations.Count -eq 1) "Exactly one /set {fwbootmgr} bootsequence invocation expected, got $($setInvocations.Count)"
    Assert-ExactArgs $setInvocations[0] @('/set', '{fwbootmgr}', 'bootsequence', '{ffffffff-ffff-ffff-ffff-ffffffffffff}') "The /set argument vector must be exactly: /set {fwbootmgr} bootsequence <GUID>"

    # Verify no Windows Boot Manager /bootsequence command was used; ULLI's
    # firmware BootNext must target the {fwbootmgr} object instead.
    $bootSeqCmd = @(Get-BcdEditInvocationsFor '/bootsequence')
    Assert-True ($bootSeqCmd.Count -eq 0) "The Windows Boot Manager /bootsequence command must never be used for ULLI's firmware BootNext, got $($bootSeqCmd.Count) invocation(s)"

    # No /deletevalue should be needed because the write and readback both succeed.
    $deleteInvocations = @(Get-BcdEditInvocationsFor '/deletevalue' | Where-Object { $_.Args.Count -ge 3 -and $_.Args[1] -eq '{fwbootmgr}' -and $_.Args[2] -eq 'bootsequence' })
    Assert-True ($deleteInvocations.Count -eq 0) "No BootNext /deletevalue should be issued on a fully successful configuration"
}


Run-Test "Set-FirmwareDefault: thrown exception (bcdedit unavailable) returns false" {
    Reset-Mocks
    # Point PATH at an isolated empty directory so `bcdedit.exe` does not resolve;
    # Set-FirmwareDefault must catch the failure and return false (never leave
    # readiness true). Restoring the original PATH is insufficient on Windows
    # because the real bcdedit.exe lives in System32 and would be launched.
    $savedPath = $env:PATH
    $env:PATH = $script:isolatedEmptyPath
    try {
        $result = Set-FirmwareDefault -Guid '{11111111-1111-1111-1111-111111111111}'
    } finally {
        $env:PATH = $savedPath
    }
    Assert-True ($result -eq $false) "expected false when bcdedit throws, got $result"
}

Run-Test "Test-UelliEntryDevice: HarddiskVolume resolving to matching drive letter matches" {
    $entry = @{ ID = '{h}'; Description = 'X'; Device = 'partition=\Device\HarddiskVolume2' }
    $resolver = { param([string]$DevicePath) 'D' }
    Assert-True ((Test-UelliEntryDevice -Entry $entry -BootDriveLetter 'D' -ResolveDriveLetter $resolver) -eq $true)
}

Run-Test "Test-UelliEntryDevice: HarddiskVolume resolving to a different drive letter does not match" {
    $entry = @{ ID = '{h}'; Description = 'X'; Device = 'partition=\Device\HarddiskVolume2' }
    $resolver = { param([string]$DevicePath) 'E' }
    Assert-True ((Test-UelliEntryDevice -Entry $entry -BootDriveLetter 'D' -ResolveDriveLetter $resolver) -eq $false)
}

Run-Test "Test-UelliEntryDevice: HarddiskVolume that cannot be resolved is unmatched (fail closed)" {
    $entry = @{ ID = '{h}'; Description = 'X'; Device = 'partition=\Device\HarddiskVolume2' }
    $resolver = { param([string]$DevicePath) $null }
    Assert-True ((Test-UelliEntryDevice -Entry $entry -BootDriveLetter 'D' -ResolveDriveLetter $resolver) -eq $false)
}

Run-Test "Select-UelliExistingBootEntry: exact match but device mismatch -> null" {
    Reset-Mocks
    $entries = @(
        @{ ID = '{a}'; Description = 'Linux Mint 22.3'; Device = 'partition=E:' }
    )
    $sel = Select-UelliExistingBootEntry -BootEntries $entries -DistroName 'Linux Mint 22.3' -BootDriveLetter 'D' -EfiPath '\EFI\BOOT\BOOTx64.EFI'
    Assert-True ($null -eq $sel) "expected null for device mismatch, got $($sel.ID)"
    Assert-LogContains "treating as ambiguous" -IsError
}

Run-Test "Select-UelliExistingBootEntry: exact match with matching path -> reused" {
    Reset-Mocks
    $entries = @(
        @{ ID = '{a}'; Description = 'Linux Mint 22.3'; Device = 'partition=D:'; Path = '\EFI\BOOT\BOOTx64.EFI' }
    )
    $sel = Select-UelliExistingBootEntry -BootEntries $entries -DistroName 'Linux Mint 22.3' -BootDriveLetter 'D' -EfiPath '\EFI\BOOT\BOOTx64.EFI'
    Assert-True ($sel.ID -eq '{a}') "expected {a}, got $($sel.ID)"
}

Run-Test "Select-UelliExistingBootEntry: exact match with stale/different path -> not reused" {
    Reset-Mocks
    $entries = @(
        @{ ID = '{a}'; Description = 'Linux Mint 22.3'; Device = 'partition=D:'; Path = '\EFI\ubuntu\shimx64.efi' }
    )
    $sel = Select-UelliExistingBootEntry -BootEntries $entries -DistroName 'Linux Mint 22.3' -BootDriveLetter 'D' -EfiPath '\EFI\BOOT\BOOTx64.EFI'
    Assert-True ($null -eq $sel) "expected null for path mismatch, got $($sel.ID)"
    Assert-LogContains "does not match the intended loader path" -IsError
}

Run-Test "Select-UelliExistingBootEntry: exact match with no path recorded -> not reused" {
    Reset-Mocks
    $entries = @(
        @{ ID = '{a}'; Description = 'Linux Mint 22.3'; Device = 'partition=D:' }
    )
    $sel = Select-UelliExistingBootEntry -BootEntries $entries -DistroName 'Linux Mint 22.3' -BootDriveLetter 'D' -EfiPath '\EFI\BOOT\BOOTx64.EFI'
    Assert-True ($null -eq $sel) "expected null for missing path, got $($sel.ID)"
    Assert-LogContains "no EFI path recorded" -IsError
}






Run-Test "Configure-UelliBootEntry: both strategies fail -> readiness false" {
    Reset-Mocks
    $script:mockNewUefiBootEntryGuid = $null
    $script:mockFirmwareEntries = @()
    $script:mockSetFirmwareDefaultResult = $false
    $result = Configure-UelliBootEntry `
        -DistroName "Linux Mint 22.3" `
        -BootDriveLetter 'D' `
        -EfiPath "\EFI\BOOT\BOOTx64.EFI" `
        -NewUefiBootEntry (${function:Mock-NewUefiBootEntry}) `
        -GetFirmwareEntries (${function:Mock-GetFirmwareEntries}) `
        -SetFirmwareDefault (${function:Mock-SetFirmwareDefault})
    Assert-True ($result.Ready -eq $false) "readiness should be false when both fail, got $($result.Ready)"
    Assert-LogContains "Could not create UEFI boot entry automatically" -IsError
}


Run-Test "Restart eligible only when auto-restart AND readiness are true" {
    Assert-True ((Test-UelliBootRestartEligible -AutoRestart $true -BootReady $true) -eq $true)
    Assert-True ((Test-UelliBootRestartEligible -AutoRestart $true -BootReady $false) -eq $false)
    Assert-True ((Test-UelliBootRestartEligible -AutoRestart $false -BootReady $true) -eq $false)
    Assert-True ((Test-UelliBootRestartEligible -AutoRestart $false -BootReady $false) -eq $false)
}

Run-Test "Status text: complete when ready, incomplete when not" {
    Assert-True ((Get-UelliBootStatusText -BootReady $true) -eq "Installation complete - boot default configured")
    Assert-True ((Get-UelliBootStatusText -BootReady $false) -eq "Installation finished - boot configuration incomplete")
}

Run-Test "New-UefiBootEntry: non-canonical GUID {123} is rejected" {
    Reset-Mocks
    $env:UB_COPY_OUTPUT = 'The entry was successfully copied to {123}.'
    $guid = New-UefiBootEntry -DistroName "TestDistro" -DevicePartition "C:" -EfiPath "\EFI\BOOT\BOOTx64.EFI"
    Assert-True ($null -eq $guid) "expected null for non-canonical GUID, got $guid"
    Assert-LogContains "no entry GUID could be parsed" -IsError
}

Run-Test "Test-UelliEntryDevice: lowercase partition=d matches drive D" {
    $entry = @{ Device = 'partition=d:' }
    Assert-True ((Test-UelliEntryDevice -Entry $entry -BootDriveLetter 'D') -eq $true)
}

Run-Test "Test-UelliEntryDevice: lowercase partition=e does not match drive D" {
    $entry = @{ Device = 'partition=e:' }
    Assert-True ((Test-UelliEntryDevice -Entry $entry -BootDriveLetter 'D') -eq $false)
}


Run-Test "Get-FirmwareEntriesFromBcdedit: parses representative firmware output" {
    Reset-Mocks
    $env:UB_FIRMWARE_OUTPUT = @'
Windows Boot Manager
--------------------
identifier {fwbootmgr}
description Windows Boot Manager
device partition=\Device\HarddiskVolume1
path \EFI\Microsoft\Boot\bootmgfw.efi

Firmware Application (101fffff)
----------------------------------------------------------------------
identifier {11111111-1111-1111-1111-111111111111}
description Linux Mint 22.3
device partition=C:
path \EFI\BOOT\BOOTx64.EFI

Firmware Application (101fffff)
----------------------------------------------------------------------
identifier {22222222-2222-2222-2222-222222222222}
description Ubuntu 26.04
device partition=\Device\HarddiskVolume3
path \EFI\ubuntu\shimx64.efi
'@
    $entries = @(Get-FirmwareEntriesFromBcdedit)
    Assert-True ($entries.Count -eq 2) "expected 2 firmware entries, got $($entries.Count)"
    Assert-True ($entries[0].ID -eq '{11111111-1111-1111-1111-111111111111}')
    Assert-True ($entries[0].Description -eq 'Linux Mint 22.3')
    Assert-True ($entries[0].Device -eq 'partition=C:')
    Assert-True ($entries[0].Path -eq '\EFI\BOOT\BOOTx64.EFI')
    Assert-True ($entries[1].ID -eq '{22222222-2222-2222-2222-222222222222}')
    Assert-True ($entries[1].Description -eq 'Ubuntu 26.04')
    Assert-True ($entries[1].Device -eq 'partition=\Device\HarddiskVolume3')
    Assert-True ($entries[1].Path -eq '\EFI\ubuntu\shimx64.efi')
}

Run-Test "Get-FirmwareEntriesFromBcdedit: missing device and path fields" {
    Reset-Mocks
    $env:UB_FIRMWARE_OUTPUT = @'
Firmware Application (101fffff)
----------------------------------------------------------------------
identifier {33333333-3333-3333-3333-333333333333}
description Entry without device or path
'@
    $entries = @(Get-FirmwareEntriesFromBcdedit)
    Assert-True ($entries.Count -eq 1)
    Assert-True ($entries[0].ID -eq '{33333333-3333-3333-3333-333333333333}')
    Assert-True ($null -eq $entries[0].Device -or $entries[0].Device -eq '') "missing device should be empty"
    Assert-True ($null -eq $entries[0].Path -or $entries[0].Path -eq '') "missing path should be empty"
}

Run-Test "Get-FirmwareEntriesFromBcdedit: no firmware applications returns empty" {
    Reset-Mocks
    $env:UB_FIRMWARE_OUTPUT = @'
Windows Boot Manager
--------------------
identifier {fwbootmgr}
description Windows Boot Manager
'@
    $entries = @(Get-FirmwareEntriesFromBcdedit)
    Assert-True ($entries.Count -eq 0) "expected empty when no firmware application blocks, got $($entries.Count)"
}

Run-Test "Get-FirmwareEntriesFromBcdedit: bcdedit unavailable returns empty" {
    Reset-Mocks
    # Point PATH at an isolated empty directory so `bcdedit` is genuinely not
    # found; the parser must fail safely and return an empty list rather than
    # throw. Restoring the original PATH is insufficient on Windows because the
    # real bcdedit.exe lives in System32 and would be enumerated instead.
    $savedPath = $env:PATH
    $env:PATH = $script:isolatedEmptyPath
    try {
        $entries = @(Get-FirmwareEntriesFromBcdedit)
        Assert-True ($entries.Count -eq 0) "expected empty when bcdedit is unavailable, got $($entries.Count)"
        Assert-LogContains "Failed to enumerate firmware boot entries" -IsError
    } finally {
        $env:PATH = $savedPath
    }
}

Run-Test "Get-FirmwareEntriesFromBcdedit: malformed field values are captured as-is" {
    Reset-Mocks
    $env:UB_FIRMWARE_OUTPUT = @'
Firmware Application (101fffff)
----------------------------------------------------------------------
identifier not-a-guid-at-all
description Malformed entry
device partition=\Device\HarddiskVolume9
path \EFI\BOOT\BOOTx64.EFI
'@
    $entries = @(Get-FirmwareEntriesFromBcdedit)
    Assert-True ($entries.Count -eq 1)
    Assert-True ($entries[0].ID -eq 'not-a-guid-at-all') "malformed identifier captured as-is, got $($entries[0].ID)"
}
#!/usr/bin/env pwsh
# ---------------------------------------------------------------------------
# ULLI-Next Windows UEFI BootNext - Pass 7 regression coverage
#
# This block is appended to ulli-windows.boot-readiness-tests.ps1 by
# append-pass7-tests.ps1. It covers:
#   A. Resolve-UelliPendingEntryDeletion (pending entry-deletion recovery)
#   B. Invoke-UelliBootOutcomeRecovery (production cleanup decision helper)
#   C. Production recovery call sites (cancellation / installation failure /
#      unsuccessful Configure result)
#   D. Pending entry-deletion single-GUID invariant
#   E. Restored HEAD regression scenarios under the current BootNext semantics
# ---------------------------------------------------------------------------

# ---------- A. Resolve-UelliPendingEntryDeletion: pending entry-deletion recovery ----------

Run-Test "Resolve-UelliPendingEntryDeletion: no pending deletion GUID returns a safe no-op" {
    Reset-Mocks
    $script:pendingEntryDeletionGuid = $null
    $logPath = Join-Path $env:TEMP "last_bcdedit_args.txt"

    $ok = Resolve-UelliPendingEntryDeletion
    Assert-True ($ok -eq $true) "No pending deletion must be a successful no-op"
    Assert-True ($script:pendingEntryDeletionGuid -eq $null) "Pending deletion GUID must stay null"
    # A no-op must not touch the firmware at all.
    $invocations = @(Get-BcdEditInvocations)
    Assert-True ($invocations.Count -eq 0) "No BCDEdit command may be issued for a no-op, got $($invocations.Count)"
}

Run-Test "Resolve-UelliPendingEntryDeletion: malformed pending GUID fails without deleting anything" {
    Reset-Mocks
    $script:pendingEntryDeletionGuid = 'not-a-guid'
    Set-FakeFirmwareEntries @('{11111111-1111-1111-1111-111111111111}|Test|partition=C:|\EFI\BOOT\BOOTx64.EFI')

    $ok = Resolve-UelliPendingEntryDeletion
    Assert-True ($ok -eq $false) "Malformed pending GUID must fail"
    Assert-True ($script:pendingEntryDeletionGuid -eq 'not-a-guid') "Malformed pending GUID must be preserved"
    $deletes = @(Get-BcdEditInvocationsFor '/delete')
    Assert-True ($deletes.Count -eq 0) "No /delete may be issued for a malformed GUID"
    Assert-True ((Get-FakeFirmwareEntryRecords).Count -eq 1) "Firmware entries must be untouched"
}

Run-Test "Resolve-UelliPendingEntryDeletion: BootNext enumeration failure preserves the pending GUID" {
    Reset-Mocks
    $script:pendingEntryDeletionGuid = '{11111111-1111-1111-1111-111111111111}'
    Set-FakeFirmwareEntries @('{11111111-1111-1111-1111-111111111111}|Test|partition=C:|\EFI\BOOT\BOOTx64.EFI')
    $env:UB_BOOTNEXT_ENUM_EXIT = '1'

    $ok = Resolve-UelliPendingEntryDeletion
    Assert-True ($ok -eq $false) "Enumeration failure must abort the recovery"
    Assert-True ($script:pendingEntryDeletionGuid -eq '{11111111-1111-1111-1111-111111111111}') "Pending GUID must be preserved"
    $deletes = @(Get-BcdEditInvocationsFor '/delete')
    Assert-True ($deletes.Count -eq 0) "No /delete may be issued when enumeration fails"
    Assert-True ((Get-FakeFirmwareEntryRecords).Count -eq 1) "The owned entry must survive an aborted recovery"
}

Run-Test "Resolve-UelliPendingEntryDeletion: BootNext referencing the pending entry is cleared and verified before deletion" {
    Reset-Mocks
    $script:pendingEntryDeletionGuid = '{11111111-1111-1111-1111-111111111111}'
    Set-FakeFirmwareEntries @('{11111111-1111-1111-1111-111111111111}|Test|partition=C:|\EFI\BOOT\BOOTx64.EFI')
    Set-Content -Path $env:UB_FAKE_STATE_FILE -Value '{11111111-1111-1111-1111-111111111111}'

    $ok = Resolve-UelliPendingEntryDeletion
    Assert-True ($ok -eq $true) "Recovery should succeed"
    Assert-True ($script:pendingEntryDeletionGuid -eq $null) "Pending deletion state must be cleared after verified absence"

    # Exact command ordering: enum fwbootmgr -> deletevalue -> enum fwbootmgr -> delete -> enum firmware
    $invocations = @(Get-BcdEditInvocations)
    $enumFw = @(Get-BcdEditInvocationsFor '/enum' | Where-Object { $_.Args.Count -ge 2 -and $_.Args[1] -eq '{fwbootmgr}' })
    $deleteValue = @(Get-BcdEditInvocationsFor '/deletevalue')
    $deletes = @(Get-BcdEditInvocationsFor '/delete')
    $enumFirmware = @(Get-BcdEditInvocationsFor '/enum' | Where-Object { $_.Args.Count -ge 2 -and $_.Args[1] -eq 'firmware' })

    Assert-True ($enumFw.Count -ge 2) "BootNext must be read before clearing and re-read to verify emptiness"
    Assert-True ($deleteValue.Count -eq 1) "Exactly one /deletevalue must be issued, got $($deleteValue.Count)"
    Assert-ExactArgs $deleteValue[0] @('/deletevalue', '{fwbootmgr}', 'bootsequence') "/deletevalue argument vector mismatch"
    Assert-True ($deletes.Count -eq 1) "Exactly one /delete must be issued, got $($deletes.Count)"
    Assert-ExactArgs $deletes[0] @('/delete', '{11111111-1111-1111-1111-111111111111}') "/delete argument vector mismatch"
    Assert-True ($enumFirmware.Count -ge 2) "Firmware must be enumerated before and after the delete"

    # Ordering: the clear must come before the delete, and the delete before the final verification.
    # Compare against the single parsed invocation list so object identity matches.
    $clearIndex = -1
    $deleteIndex = -1
    for ($i = 0; $i -lt $invocations.Count; $i++) {
        $a = $invocations[$i].Args
        if ($a.Count -eq 3 -and $a[0] -eq '/deletevalue' -and $a[1] -eq '{fwbootmgr}' -and $a[2] -eq 'bootsequence') { $clearIndex = $i }
        if ($a.Count -eq 2 -and $a[0] -eq '/delete' -and $a[1] -eq '{11111111-1111-1111-1111-111111111111}') { $deleteIndex = $i }
    }
    Assert-True ($clearIndex -ge 0) "The /deletevalue invocation must be present"
    Assert-True ($deleteIndex -ge 0) "The /delete invocation must be present"
    Assert-True ($deleteIndex -gt $clearIndex) "BootNext must be cleared before the entry is deleted"

    # Actual firmware state
    Assert-True (-not (Test-Path $env:UB_FAKE_STATE_FILE) -or (Get-FakeBootNextValue) -eq '') "BootNext must be empty after the recovery"
    Assert-True ((Get-FakeFirmwareEntryRecords).Count -eq 0) "The owned entry must be gone from the firmware state"
}

Run-Test "Resolve-UelliPendingEntryDeletion: a different BootNext GUID prevents deletion" {
    Reset-Mocks
    $script:pendingEntryDeletionGuid = '{11111111-1111-1111-1111-111111111111}'
    Set-FakeFirmwareEntries @('{11111111-1111-1111-1111-111111111111}|Test|partition=C:|\EFI\BOOT\BOOTx64.EFI')
    Set-Content -Path $env:UB_FAKE_STATE_FILE -Value '{22222222-2222-2222-2222-222222222222}'

    $ok = Resolve-UelliPendingEntryDeletion
    Assert-True ($ok -eq $false) "A different BootNext must fail closed"
    Assert-True ($script:pendingEntryDeletionGuid -eq '{11111111-1111-1111-1111-111111111111}') "Pending GUID must be preserved"
    $deletes = @(Get-BcdEditInvocationsFor '/delete')
    Assert-True ($deletes.Count -eq 0) "No /delete may be issued while another BootNext is present"
    Assert-True ((Get-FakeFirmwareEntryRecords).Count -eq 1) "The owned entry must survive a fail-closed recovery"
    # The other request must be untouched.
    Assert-True ((Get-FakeBootNextValue) -eq '{22222222-2222-2222-2222-222222222222}') "The other BootNext request must be preserved"
}

Run-Test "Resolve-UelliPendingEntryDeletion: empty BootNext permits deletion of the owned entry" {
    Reset-Mocks
    $script:pendingEntryDeletionGuid = '{11111111-1111-1111-1111-111111111111}'
    Set-FakeFirmwareEntries @('{11111111-1111-1111-1111-111111111111}|Test|partition=C:|\EFI\BOOT\BOOTx64.EFI')
    Set-Content -Path $env:UB_FAKE_STATE_FILE -Value ''

    $ok = Resolve-UelliPendingEntryDeletion
    Assert-True ($ok -eq $true) "Recovery should succeed with an empty BootNext"
    Assert-True ($script:pendingEntryDeletionGuid -eq $null) "Pending deletion state must be cleared"
    Assert-True ((Get-FakeFirmwareEntryRecords).Count -eq 0) "The owned entry must be deleted"
    $deleteValues = @(Get-BcdEditInvocationsFor '/deletevalue')
    Assert-True ($deleteValues.Count -eq 0) "No /deletevalue is needed when BootNext is already empty"
}

Run-Test "Resolve-UelliPendingEntryDeletion: an already absent entry retires the pending deletion state" {
    Reset-Mocks
    $script:pendingEntryDeletionGuid = '{11111111-1111-1111-1111-111111111111}'
    Set-FakeFirmwareEntries @('{99999999-9999-9999-9999-999999999999}|Other|partition=C:|\EFI\BOOT\BOOTx64.EFI')
    Set-Content -Path $env:UB_FAKE_STATE_FILE -Value ''

    $ok = Resolve-UelliPendingEntryDeletion
    Assert-True ($ok -eq $true) "An already absent entry is a successful recovery"
    Assert-True ($script:pendingEntryDeletionGuid -eq $null) "Pending deletion state must be retired"
    $deletes = @(Get-BcdEditInvocationsFor '/delete')
    Assert-True ($deletes.Count -eq 0) "No /delete may be issued for an already absent entry"
    Assert-True ((Get-FakeFirmwareEntryRecords).Count -eq 1) "The unrelated entry must not be touched"
}

Run-Test "Resolve-UelliPendingEntryDeletion: successful deletion verifies that the entry is absent" {
    Reset-Mocks
    $script:pendingEntryDeletionGuid = '{11111111-1111-1111-1111-111111111111}'
    Set-FakeFirmwareEntries @('{11111111-1111-1111-1111-111111111111}|Test|partition=C:|\EFI\BOOT\BOOTx64.EFI')
    Set-Content -Path $env:UB_FAKE_STATE_FILE -Value ''

    $ok = Resolve-UelliPendingEntryDeletion
    Assert-True ($ok -eq $true) "Recovery should succeed"
    Assert-True ($script:pendingEntryDeletionGuid -eq $null) "Pending deletion state must be cleared only after verified absence"

    # The final verification must be a firmware enumeration AFTER the delete.
    $invocations = @(Get-BcdEditInvocations)
    $deletes = @(Get-BcdEditInvocationsFor '/delete')
    $enumFirmware = @(Get-BcdEditInvocationsFor '/enum' | Where-Object { $_.Args.Count -ge 2 -and $_.Args[1] -eq 'firmware' })
    Assert-True ($deletes.Count -eq 1) "Exactly one /delete expected, got $($deletes.Count)"
    $deleteIndex = -1
    $lastEnumIndex = -1
    for ($i = 0; $i -lt $invocations.Count; $i++) {
        $a = $invocations[$i].Args
        if ($a.Count -eq 2 -and $a[0] -eq '/delete') { $deleteIndex = $i }
        if ($a.Count -ge 2 -and $a[0] -eq '/enum' -and $a[1] -eq 'firmware') { $lastEnumIndex = $i }
    }
    Assert-True ($deleteIndex -ge 0) "The /delete invocation must be present"
    Assert-True ($lastEnumIndex -gt $deleteIndex) "The firmware must be re-enumerated after the delete to verify absence"
    # Actual state
    $records = @(Get-FakeFirmwareEntryRecords)
    Assert-True ($records.Count -eq 0) "The owned entry must be absent from the firmware state"
}

Run-Test "Resolve-UelliPendingEntryDeletion: failed /delete preserves the pending deletion ownership" {
    Reset-Mocks
    $script:pendingEntryDeletionGuid = '{11111111-1111-1111-1111-111111111111}'
    Set-FakeFirmwareEntries @('{11111111-1111-1111-1111-111111111111}|Test|partition=C:|\EFI\BOOT\BOOTx64.EFI')
    Set-Content -Path $env:UB_FAKE_STATE_FILE -Value ''
    $env:UB_FIRMWARE_DELETE_EXIT = '5'

    $ok = Resolve-UelliPendingEntryDeletion
    Assert-True ($ok -eq $false) "A failed /delete must fail the recovery"
    Assert-True ($script:pendingEntryDeletionGuid -eq '{11111111-1111-1111-1111-111111111111}') "Pending GUID must be preserved after a failed delete"
    Assert-True ((Get-FakeFirmwareEntryRecords).Count -eq 1) "The entry must survive a failed delete"
}

Run-Test "Resolve-UelliPendingEntryDeletion: a /delete that succeeds but leaves the entry present preserves ownership" {
    Reset-Mocks
    $script:pendingEntryDeletionGuid = '{11111111-1111-1111-1111-111111111111}'
    Set-FakeFirmwareEntries @('{11111111-1111-1111-1111-111111111111}|Test|partition=C:|\EFI\BOOT\BOOTx64.EFI')
    Set-Content -Path $env:UB_FAKE_STATE_FILE -Value ''
    # The delete command reports success but does not remove the entry.
    $env:UB_FIRMWARE_DELETE_NOOP = '1'

    $ok = Resolve-UelliPendingEntryDeletion
    Assert-True ($ok -eq $false) "An unverified deletion must fail the recovery"
    Assert-True ($script:pendingEntryDeletionGuid -eq '{11111111-1111-1111-1111-111111111111}') "Pending GUID must be preserved when the deletion is unverified"
    Assert-True ((Get-FakeFirmwareEntryRecords).Count -eq 1) "The entry must still exist"
}

Run-Test "Resolve-UelliPendingEntryDeletion: a later recovery attempt removes an entry left by an earlier failed deletion" {
    Reset-Mocks
    $script:pendingEntryDeletionGuid = '{11111111-1111-1111-1111-111111111111}'
    Set-FakeFirmwareEntries @('{11111111-1111-1111-1111-111111111111}|Test|partition=C:|\EFI\BOOT\BOOTx64.EFI')
    Set-Content -Path $env:UB_FAKE_STATE_FILE -Value ''
    $env:UB_FIRMWARE_DELETE_EXIT = '5'

    $firstOk = Resolve-UelliPendingEntryDeletion
    Assert-True ($firstOk -eq $false) "The first recovery attempt must fail"
    Assert-True ($script:pendingEntryDeletionGuid -eq '{11111111-1111-1111-1111-111111111111}') "Ownership must survive the failed attempt"

    # A later attempt succeeds because the delete now works.
    $env:UB_FIRMWARE_DELETE_EXIT = '0'
    $secondOk = Resolve-UelliPendingEntryDeletion
    Assert-True ($secondOk -eq $true) "The later recovery attempt must succeed"
    Assert-True ($script:pendingEntryDeletionGuid -eq $null) "Ownership must be cleared after a verified deletion"
    Assert-True ((Get-FakeFirmwareEntryRecords).Count -eq 0) "The entry must be gone after the later recovery"
}

Run-Test "Resolve-UelliPendingEntryDeletion: recovery refuses deletion while BootNext references the entry" {
    Reset-Mocks
    $script:pendingEntryDeletionGuid = '{11111111-1111-1111-1111-111111111111}'
    Set-FakeFirmwareEntries @('{11111111-1111-1111-1111-111111111111}|Test|partition=C:|\EFI\BOOT\BOOTx64.EFI')
    Set-Content -Path $env:UB_FAKE_STATE_FILE -Value '{11111111-1111-1111-1111-111111111111}'

    # Simulate a failure of the BootNext clear so the entry cannot be removed.
    $env:UB_BOOTNEXT_DELETE_EXIT = '1'

    $ok = Resolve-UelliPendingEntryDeletion
    Assert-True ($ok -eq $false) "The recovery must fail while the BootNext clear fails"
    Assert-True ($script:pendingEntryDeletionGuid -eq '{11111111-1111-1111-1111-111111111111}') "Pending GUID must be preserved"
    $deletes = @(Get-BcdEditInvocationsFor '/delete')
    Assert-True ($deletes.Count -eq 0) "The entry must not be deleted while BootNext may still reference it"
    Assert-True ((Get-FakeFirmwareEntryRecords).Count -eq 1) "The entry must survive"
}

Run-Test "Register-UelliPendingEntryDeletion: a different unresolved GUID cannot be overwritten" {
    Reset-Mocks
    $script:pendingEntryDeletionGuid = '{11111111-1111-1111-1111-111111111111}'

    $ok = Register-UelliPendingEntryDeletion -Guid '{22222222-2222-2222-2222-222222222222}'
    Assert-True ($ok -eq $false) "Overwriting a different unresolved GUID must be refused"
    Assert-True ($script:pendingEntryDeletionGuid -eq '{11111111-1111-1111-1111-111111111111}') "The original unresolved GUID must be preserved"

    # Registering the SAME GUID again is idempotent and allowed.
    $ok2 = Register-UelliPendingEntryDeletion -Guid '{11111111-1111-1111-1111-111111111111}'
    Assert-True ($ok2 -eq $true) "Re-registering the same GUID must be allowed"
    Assert-True ($script:pendingEntryDeletionGuid -eq '{11111111-1111-1111-1111-111111111111}') "The GUID must be unchanged"
}

Run-Test "Register-UelliPendingEntryDeletion: an empty slot accepts a new GUID" {
    Reset-Mocks
    $script:pendingEntryDeletionGuid = $null

    $ok = Register-UelliPendingEntryDeletion -Guid '{11111111-1111-1111-1111-111111111111}'
    Assert-True ($ok -eq $true) "An empty slot must accept the GUID"
    Assert-True ($script:pendingEntryDeletionGuid -eq '{11111111-1111-1111-1111-111111111111}') "The GUID must be recorded"
}

Run-Test "Register-UelliPendingEntryDeletion: malformed GUIDs are rejected" {
    Reset-Mocks
    $script:pendingEntryDeletionGuid = $null

    Assert-True ((Register-UelliPendingEntryDeletion -Guid '') -eq $false) "An empty GUID must be rejected"
    Assert-True ((Register-UelliPendingEntryDeletion -Guid 'not-a-guid') -eq $false) "A malformed GUID must be rejected"
    Assert-True ($script:pendingEntryDeletionGuid -eq $null) "The slot must stay empty"
}

Run-Test "Clear-UelliPendingEntryDeletion: a different pending GUID is never cleared" {
    Reset-Mocks
    $script:pendingEntryDeletionGuid = '{11111111-1111-1111-1111-111111111111}'

    $ok = Clear-UelliPendingEntryDeletion -Guid '{22222222-2222-2222-2222-222222222222}'
    Assert-True ($ok -eq $false) "Clearing a different GUID must be refused"
    Assert-True ($script:pendingEntryDeletionGuid -eq '{11111111-1111-1111-1111-111111111111}') "The pending GUID must be preserved"
}

Run-Test "Clear-UelliPendingEntryDeletion: the matching GUID is cleared" {
    Reset-Mocks
    $script:pendingEntryDeletionGuid = '{11111111-1111-1111-1111-111111111111}'

    $ok = Clear-UelliPendingEntryDeletion -Guid '{11111111-1111-1111-1111-111111111111}'
    Assert-True ($ok -eq $true) "Clearing the matching GUID must succeed"
    Assert-True ($script:pendingEntryDeletionGuid -eq $null) "The pending GUID must be cleared"
}

# ---------- B. Invoke-UelliBootOutcomeRecovery: production cleanup decision helper ----------

Run-Test "Invoke-UelliBootOutcomeRecovery: pending BootNext ownership triggers Reset even with a false success flag" {
    Reset-Mocks
    $script:oneTimeBootSucceeded = $false
    $script:pendingBootNextGuid = '{11111111-1111-1111-1111-111111111111}'
    $script:firmwareBootNextGuid = $null
    Set-Content -Path $env:UB_FAKE_STATE_FILE -Value '{11111111-1111-1111-1111-111111111111}'

    $ok = Invoke-UelliBootOutcomeRecovery -OneTimeBootRequested $true
    Assert-True ($ok -eq $true) "Recovery should succeed"
    Assert-True ($script:pendingBootNextGuid -eq $null) "Pending BootNext ownership must be cleared"
    Assert-True ($script:oneTimeBootSucceeded -eq $false) "The success flag must stay false"
    Assert-True ((Get-FakeBootNextValue) -eq '') "BootNext must be empty after recovery"

    $deleteValues = @(Get-BcdEditInvocationsFor '/deletevalue')
    Assert-True ($deleteValues.Count -eq 1) "Exactly one /deletevalue expected, got $($deleteValues.Count)"
    Assert-ExactArgs $deleteValues[0] @('/deletevalue', '{fwbootmgr}', 'bootsequence') "/deletevalue argument vector mismatch"
}

Run-Test "Invoke-UelliBootOutcomeRecovery: confirmed BootNext ownership triggers Reset even with a false success flag" {
    Reset-Mocks
    $script:oneTimeBootSucceeded = $false
    $script:firmwareBootNextGuid = '{11111111-1111-1111-1111-111111111111}'
    $script:pendingBootNextGuid = $null
    Set-Content -Path $env:UB_FAKE_STATE_FILE -Value '{11111111-1111-1111-1111-111111111111}'

    $ok = Invoke-UelliBootOutcomeRecovery -OneTimeBootRequested $true
    Assert-True ($ok -eq $true) "Recovery should succeed"
    Assert-True ($script:firmwareBootNextGuid -eq $null) "Confirmed BootNext ownership must be cleared"
    Assert-True ((Get-FakeBootNextValue) -eq '') "BootNext must be empty after recovery"
}

Run-Test "Invoke-UelliBootOutcomeRecovery: cleanup failure preserves the BootNext ownership" {
    Reset-Mocks
    $script:oneTimeBootSucceeded = $false
    $script:pendingBootNextGuid = '{11111111-1111-1111-1111-111111111111}'
    Set-Content -Path $env:UB_FAKE_STATE_FILE -Value '{11111111-1111-1111-1111-111111111111}'
    $env:UB_BOOTNEXT_DELETE_EXIT = '1'

    $ok = Invoke-UelliBootOutcomeRecovery -OneTimeBootRequested $true
    Assert-True ($ok -eq $false) "A failed cleanup must be reported"
    Assert-True ($script:pendingBootNextGuid -eq '{11111111-1111-1111-1111-111111111111}') "Ownership must be preserved on cleanup failure"
}

Run-Test "Invoke-UelliBootOutcomeRecovery: neither success flag nor ownership means a genuine no-op" {
    Reset-Mocks
    $script:oneTimeBootSucceeded = $false
    $script:pendingBootNextGuid = $null
    $script:firmwareBootNextGuid = $null
    $script:pendingEntryDeletionGuid = $null

    $ok = Invoke-UelliBootOutcomeRecovery -OneTimeBootRequested $true
    Assert-True ($ok -eq $true) "A no-op recovery must succeed"
    $invocations = @(Get-BcdEditInvocations)
    Assert-True ($invocations.Count -eq 0) "No BCDEdit command may be issued, got $($invocations.Count)"
}

Run-Test "Invoke-UelliBootOutcomeRecovery: pending entry deletion ownership triggers the entry recovery" {
    Reset-Mocks
    $script:pendingEntryDeletionGuid = '{11111111-1111-1111-1111-111111111111}'
    Set-FakeFirmwareEntries @('{11111111-1111-1111-1111-111111111111}|Test|partition=C:|\EFI\BOOT\BOOTx64.EFI')
    Set-Content -Path $env:UB_FAKE_STATE_FILE -Value ''

    $ok = Invoke-UelliBootOutcomeRecovery -OneTimeBootRequested $true
    Assert-True ($ok -eq $true) "Recovery should succeed"
    Assert-True ($script:pendingEntryDeletionGuid -eq $null) "Pending entry deletion state must be cleared"
    Assert-True ((Get-FakeFirmwareEntryRecords).Count -eq 0) "The owned entry must be deleted"
}

Run-Test "Invoke-UelliBootOutcomeRecovery: BootNext and entry deletion ownership are recovered independently" {
    Reset-Mocks
    $script:pendingBootNextGuid = '{22222222-2222-2222-2222-222222222222}'
    $script:pendingEntryDeletionGuid = '{11111111-1111-1111-1111-111111111111}'
    Set-FakeFirmwareEntries @('{11111111-1111-1111-1111-111111111111}|Test|partition=C:|\EFI\BOOT\BOOTx64.EFI')
    Set-Content -Path $env:UB_FAKE_STATE_FILE -Value '{22222222-2222-2222-2222-222222222222}'

    $ok = Invoke-UelliBootOutcomeRecovery -OneTimeBootRequested $true
    Assert-True ($ok -eq $true) "Both recoveries should succeed"
    Assert-True ($script:pendingBootNextGuid -eq $null) "BootNext ownership must be cleared"
    Assert-True ($script:pendingEntryDeletionGuid -eq $null) "Entry deletion ownership must be cleared"
    Assert-True ((Get-FakeBootNextValue) -eq '') "BootNext must be empty"
    Assert-True ((Get-FakeFirmwareEntryRecords).Count -eq 0) "The owned entry must be deleted"
}

Run-Test "Invoke-UelliBootOutcomeRecovery: a failing BootNext cleanup does not erase the entry deletion metadata" {
    Reset-Mocks
    $script:pendingBootNextGuid = '{22222222-2222-2222-2222-222222222222}'
    $script:pendingEntryDeletionGuid = '{11111111-1111-1111-1111-111111111111}'
    Set-FakeFirmwareEntries @('{11111111-1111-1111-1111-111111111111}|Test|partition=C:|\EFI\BOOT\BOOTx64.EFI')
    Set-Content -Path $env:UB_FAKE_STATE_FILE -Value '{22222222-2222-2222-2222-222222222222}'
    $env:UB_BOOTNEXT_DELETE_EXIT = '1'

    $ok = Invoke-UelliBootOutcomeRecovery -OneTimeBootRequested $true
    Assert-True ($ok -eq $false) "The failing BootNext cleanup must be reported"
    Assert-True ($script:pendingBootNextGuid -eq '{22222222-2222-2222-2222-222222222222}') "BootNext ownership must be preserved"
    # The entry recovery still runs independently. BootNext is a different GUID than
    # the pending entry, so the entry recovery must fail closed - but it must still
    # preserve its own metadata rather than being wiped by the BootNext failure.
    Assert-True ($script:pendingEntryDeletionGuid -eq '{11111111-1111-1111-1111-111111111111}') "Entry deletion ownership must be preserved"
}

# ---------- C. Production recovery call sites ----------

Run-Test "Production: unsuccessful Configure result triggers cleanup through Invoke-UelliBootOutcomeRecovery" {
    Reset-Mocks
    $script:pendingBootNextGuid = '{11111111-1111-1111-1111-111111111111}'
    $script:oneTimeBootSucceeded = $false
    Set-Content -Path $env:UB_FAKE_STATE_FILE -Value '{11111111-1111-1111-1111-111111111111}'

    # Simulate the exact call Start-Installation makes after Configure-UelliBootEntry
    # returns an unsuccessful result.
    $bootOutcome = [PSCustomObject]@{ Ready = $false; UseRefind = $false; OneTimeBootSucceeded = $false; BootNextGuid = $null }
    $script:uefiBootReady = [bool]$bootOutcome.Ready
    if (-not $script:uefiBootReady) {
        $recoveryOk = Invoke-UelliBootOutcomeRecovery -OneTimeBootRequested $true
        Assert-True ($recoveryOk -eq $true) "The production cleanup path must succeed"
    }

    Assert-True ($script:uefiBootReady -eq $false) "Readiness must be false after an unsuccessful boot configuration"
    Assert-True ($script:pendingBootNextGuid -eq $null) "BootNext ownership must be cleared by the production cleanup path"
    Assert-True ((Get-FakeBootNextValue) -eq '') "BootNext must be empty after the production cleanup path"
    $deleteValues = @(Get-BcdEditInvocationsFor '/deletevalue')
    Assert-True ($deleteValues.Count -eq 1) "Exactly one /deletevalue expected, got $($deleteValues.Count)"
}

Run-Test "Production: successful one-time boot configuration is NOT cleaned up" {
    Reset-Mocks
    $script:oneTimeBootSucceeded = $true
    $script:firmwareBootNextGuid = '{11111111-1111-1111-1111-111111111111}'
    $script:pendingBootNextGuid = $null
    Set-Content -Path $env:UB_FAKE_STATE_FILE -Value '{11111111-1111-1111-1111-111111111111}'

    # A successful Configure result must not trigger the recovery helper at all.
    $bootOutcome = [PSCustomObject]@{ Ready = $true; UseRefind = $false; OneTimeBootSucceeded = $true; BootNextGuid = '{11111111-1111-1111-1111-111111111111}' }
    $script:uefiBootReady = [bool]$bootOutcome.Ready
    if (-not $script:uefiBootReady) {
        Invoke-UelliBootOutcomeRecovery -OneTimeBootRequested $true | Out-Null
    }

    Assert-True ($script:firmwareBootNextGuid -eq '{11111111-1111-1111-1111-111111111111}') "Ownership must be preserved for the next restart"
    Assert-True ((Get-FakeBootNextValue) -eq '{11111111-1111-1111-1111-111111111111}') "BootNext must survive for the next restart"
    $invocations = @(Get-BcdEditInvocations)
    Assert-True ($invocations.Count -eq 0) "No BCDEdit command may be issued for a successful configuration"
}

Run-Test "Production: cancellation cleanup invokes the actual Reset helper and keeps firmware entries" {
    Reset-Mocks
    $script:oneTimeBootSucceeded = $true
    $script:firmwareBootNextGuid = '{11111111-1111-1111-1111-111111111111}'
    Set-Content -Path $env:UB_FAKE_STATE_FILE -Value '{11111111-1111-1111-1111-111111111111}'
    Set-FakeFirmwareEntries @('{11111111-1111-1111-1111-111111111111}|ULLI|partition=C:|\EFI\BOOT\BOOTx64.EFI')

    # This is the exact production cancellation call site.
    $cleanupOk = Reset-UelliFirmwareBootNextState
    Assert-True ($cleanupOk -eq $true) "The cancellation cleanup must succeed"
    Assert-True ($script:firmwareBootNextGuid -eq $null) "BootNext ownership must be cleared"
    Assert-True ((Get-FakeBootNextValue) -eq '') "BootNext must be empty after cancellation"

    # The successfully installed firmware entry must remain.
    Assert-True ((Get-FakeFirmwareEntryRecords).Count -eq 1) "A successfully installed firmware entry must not be deleted by a BootNext reset"
    $deletes = @(Get-BcdEditInvocationsFor '/delete')
    Assert-True ($deletes.Count -eq 0) "No firmware entry may be deleted by a BootNext reset"
}

Run-Test "Production: installation failure cleanup invokes the actual Reset helper with ownership present" {
    Reset-Mocks
    $script:oneTimeBootSucceeded = $false
    $script:pendingBootNextGuid = '{11111111-1111-1111-1111-111111111111}'
    Set-Content -Path $env:UB_FAKE_STATE_FILE -Value '{11111111-1111-1111-1111-111111111111}'

    # This is the exact production installation-failure call site.
    $cleanupOk = Invoke-UelliBootOutcomeRecovery -OneTimeBootRequested $true
    Assert-True ($cleanupOk -eq $true) "The failure cleanup must succeed"
    Assert-True ($script:pendingBootNextGuid -eq $null) "BootNext ownership must be cleared by the failure cleanup"
    Assert-True ((Get-FakeBootNextValue) -eq '') "BootNext must be empty after the failure cleanup"
}

Run-Test "Production: installation failure cleanup invokes the entry recovery when a pending deletion exists" {
    Reset-Mocks
    $script:pendingEntryDeletionGuid = '{11111111-1111-1111-1111-111111111111}'
    Set-FakeFirmwareEntries @('{11111111-1111-1111-1111-111111111111}|Test|partition=C:|\EFI\BOOT\BOOTx64.EFI')
    Set-Content -Path $env:UB_FAKE_STATE_FILE -Value ''

    $cleanupOk = Invoke-UelliBootOutcomeRecovery -OneTimeBootRequested $true
    Assert-True ($cleanupOk -eq $true) "The failure cleanup must succeed"
    Assert-True ($script:pendingEntryDeletionGuid -eq $null) "Pending entry deletion state must be cleared"
    Assert-True ((Get-FakeFirmwareEntryRecords).Count -eq 0) "The owned entry must be deleted"
}

Run-Test "Production: installation failure cleanup preserves both metadata forms when both recoveries fail" {
    Reset-Mocks
    $script:pendingBootNextGuid = '{22222222-2222-2222-2222-222222222222}'
    $script:pendingEntryDeletionGuid = '{11111111-1111-1111-1111-111111111111}'
    Set-FakeFirmwareEntries @('{11111111-1111-1111-1111-111111111111}|Test|partition=C:|\EFI\BOOT\BOOTx64.EFI')
    Set-Content -Path $env:UB_FAKE_STATE_FILE -Value '{22222222-2222-2222-2222-222222222222}'
    # Both recoveries fail: the BootNext delete fails and the entry delete fails.
    $env:UB_BOOTNEXT_DELETE_EXIT = '1'
    $env:UB_FIRMWARE_DELETE_EXIT = '5'

    $cleanupOk = Invoke-UelliBootOutcomeRecovery -OneTimeBootRequested $true
    Assert-True ($cleanupOk -eq $false) "The cleanup failure must be reported"
    Assert-True ($script:pendingBootNextGuid -eq '{22222222-2222-2222-2222-222222222222}') "BootNext ownership must be preserved"
    Assert-True ($script:pendingEntryDeletionGuid -eq '{11111111-1111-1111-1111-111111111111}') "Entry deletion ownership must be preserved"
}

Run-Test "Production: a subsequent Configure attempt resolves a prior pending entry deletion first" {
    Reset-Mocks
    $script:pendingEntryDeletionGuid = '{11111111-1111-1111-1111-111111111111}'
    Set-FakeFirmwareEntries @('{11111111-1111-1111-1111-111111111111}|Old|partition=C:|\EFI\BOOT\BOOTx64.EFI')
    Set-Content -Path $env:UB_FAKE_STATE_FILE -Value ''
    $env:UB_COPY_OUTPUT = 'The entry was successfully copied to {22222222-2222-2222-2222-222222222222}.'

    $result = Configure-UelliBootEntry `
        -DistroName "TestDistro" `
        -BootDriveLetter 'C' `
        -EfiPath "\EFI\BOOT\BOOTx64.EFI" `
        -OneTimeBoot `
        -NewUefiBootEntry { param($d,$dp,$ep,[switch]$SetAsDefault) '{22222222-2222-2222-2222-222222222222}' } `
        -GetFirmwareEntries { @() } `
        -SetFirmwareDefault { $true } `
        -SetFirmwareBootNext { param($g) & $script:prod_SetUelliFirmwareBootNext $g } `
        -GetFirmwareDefault { '{22222222-2222-2222-2222-222222222222}' } `
        -GetFirmwareBootNext { @{ Failed = $false; BootNext = '' } }

    Assert-True ($script:pendingEntryDeletionGuid -eq $null) "The prior pending deletion must be resolved before the new operation"
    # The old entry must have been deleted, and the new entry must be the only one left.
    $deletes = @(Get-BcdEditInvocationsFor '/delete')
    Assert-True ($deletes.Count -ge 1) "The prior pending entry must be deleted"
    Assert-ExactArgs $deletes[0] @('/delete', '{11111111-1111-1111-1111-111111111111}') "The prior owned entry must be deleted with the exact GUID"
}

Run-Test "Production: a subsequent Configure attempt aborts when a prior pending deletion cannot be resolved" {
    Reset-Mocks
    $script:pendingEntryDeletionGuid = '{11111111-1111-1111-1111-111111111111}'
    Set-FakeFirmwareEntries @('{11111111-1111-1111-1111-111111111111}|Old|partition=C:|\EFI\BOOT\BOOTx64.EFI')
    Set-Content -Path $env:UB_FAKE_STATE_FILE -Value ''
    # The BootNext enumeration fails, so the recovery cannot be completed safely.
    $env:UB_BOOTNEXT_ENUM_EXIT = '1'

    $result = Configure-UelliBootEntry `
        -DistroName "TestDistro" `
        -BootDriveLetter 'C' `
        -EfiPath "\EFI\BOOT\BOOTx64.EFI" `
        -OneTimeBoot `
        -NewUefiBootEntry { param($d,$dp,$ep,[switch]$SetAsDefault) '{22222222-2222-2222-2222-222222222222}' } `
        -GetFirmwareEntries { @() } `
        -SetFirmwareDefault { $true } `
        -SetFirmwareBootNext { param($g) & $script:prod_SetUelliFirmwareBootNext $g } `
        -GetFirmwareDefault { '{22222222-2222-2222-2222-222222222222}' } `
        -GetFirmwareBootNext { @{ Failed = $false; BootNext = '' } }

    Assert-True ($result.Ready -eq $false) "The operation must abort when the prior recovery cannot complete"
    Assert-True ($script:pendingEntryDeletionGuid -eq '{11111111-1111-1111-1111-111111111111}') "The pending deletion metadata must be preserved"
    # No new firmware entry may be created.
    $copies = @(Get-BcdEditInvocationsFor '/copy')
    Assert-True ($copies.Count -eq 0) "No new firmware entry may be created after a failed recovery preflight"
    Assert-True ((Get-FakeFirmwareEntryRecords).Count -eq 1) "The existing entry must survive the aborted operation"
}

Run-Test "Production: an unresolved pending deletion GUID cannot be overwritten by a second Configure attempt" {
    Reset-Mocks
    $script:pendingEntryDeletionGuid = '{11111111-1111-1111-1111-111111111111}'
    Set-FakeFirmwareEntries @('{11111111-1111-1111-1111-111111111111}|Old|partition=C:|\EFI\BOOT\BOOTx64.EFI')
    Set-Content -Path $env:UB_FAKE_STATE_FILE -Value ''
    # The recovery preflight cannot complete (BootNext enumeration fails).
    $env:UB_BOOTNEXT_ENUM_EXIT = '1'

    $result = Configure-UelliBootEntry `
        -DistroName "TestDistro" `
        -BootDriveLetter 'C' `
        -EfiPath "\EFI\BOOT\BOOTx64.EFI" `
        -OneTimeBoot `
        -NewUefiBootEntry { param($d,$dp,$ep,[switch]$SetAsDefault) '{22222222-2222-2222-2222-222222222222}' } `
        -GetFirmwareEntries { @() } `
        -SetFirmwareDefault { $true } `
        -SetFirmwareBootNext { param($g) & $script:prod_SetUelliFirmwareBootNext $g } `
        -GetFirmwareDefault { '{22222222-2222-2222-2222-222222222222}' } `
        -GetFirmwareBootNext { @{ Failed = $false; BootNext = '' } }

    Assert-True ($result.Ready -eq $false) "The operation must abort"
    Assert-True ($script:pendingEntryDeletionGuid -eq '{11111111-1111-1111-1111-111111111111}') "The unresolved GUID must not be overwritten"
}

# ---------- D. Fake BCDEdit state semantics ----------

Run-Test "Fake BCDEdit: a failed /set leaves the BootNext state unchanged" {
    Reset-Mocks
    Set-Content -Path $env:UB_FAKE_STATE_FILE -Value '{11111111-1111-1111-1111-111111111111}'
    $env:UB_BOOTNEXT_SET_EXIT = '1'

    & bcdedit.exe /set '{fwbootmgr}' bootsequence '{22222222-2222-2222-2222-222222222222}'
    Assert-True ($LASTEXITCODE -ne 0) "The failed /set must report a nonzero exit code"
    Assert-True ((Get-FakeBootNextValue) -eq '{11111111-1111-1111-1111-111111111111}') "A failed /set must leave the state unchanged"
}

Run-Test "Fake BCDEdit: a successful /set changes the BootNext state" {
    Reset-Mocks
    Set-Content -Path $env:UB_FAKE_STATE_FILE -Value ''
    $env:UB_BOOTNEXT_SET_EXIT = '0'

    & bcdedit.exe /set '{fwbootmgr}' bootsequence '{22222222-2222-2222-2222-222222222222}'
    Assert-True ($LASTEXITCODE -eq 0) "The /set must succeed"
    Assert-True ((Get-FakeBootNextValue) -eq '{22222222-2222-2222-2222-222222222222}') "A successful /set must update the state"
}

Run-Test "Fake BCDEdit: a failed /deletevalue leaves the BootNext state unchanged" {
    Reset-Mocks
    Set-Content -Path $env:UB_FAKE_STATE_FILE -Value '{11111111-1111-1111-1111-111111111111}'
    $env:UB_BOOTNEXT_DELETE_EXIT = '1'

    & bcdedit.exe /deletevalue '{fwbootmgr}' bootsequence
    Assert-True ($LASTEXITCODE -ne 0) "The failed /deletevalue must report a nonzero exit code"
    Assert-True ((Get-FakeBootNextValue) -eq '{11111111-1111-1111-1111-111111111111}') "A failed /deletevalue must leave the state unchanged"
}

Run-Test "Fake BCDEdit: a successful /deletevalue clears the BootNext state" {
    Reset-Mocks
    Set-Content -Path $env:UB_FAKE_STATE_FILE -Value '{11111111-1111-1111-1111-111111111111}'
    $env:UB_BOOTNEXT_DELETE_EXIT = '0'

    & bcdedit.exe /deletevalue '{fwbootmgr}' bootsequence
    Assert-True ($LASTEXITCODE -eq 0) "The /deletevalue must succeed"
    Assert-True (-not (Test-Path $env:UB_FAKE_STATE_FILE) -or (Get-FakeBootNextValue) -eq '') "A successful /deletevalue must clear the state"
}

Run-Test "Fake BCDEdit: enumeration reflects the actual fake BootNext state" {
    Reset-Mocks
    Set-Content -Path $env:UB_FAKE_STATE_FILE -Value '{22222222-2222-2222-2222-222222222222}'

    $read = Get-UelliFirmwareBootNext
    Assert-True ($read.Failed -eq $false) "The enumeration must succeed"
    Assert-True ($read.BootNext -eq '{22222222-2222-2222-2222-222222222222}') "The enumeration must reflect the state file, got '$($read.BootNext)'"
}

Run-Test "Fake BCDEdit: a successful /delete removes the entry from the firmware enumeration" {
    Reset-Mocks
    Set-FakeFirmwareEntries @('{11111111-1111-1111-1111-111111111111}|Test|partition=C:|\EFI\BOOT\BOOTx64.EFI')

    & bcdedit.exe /delete '{11111111-1111-1111-1111-111111111111}'
    Assert-True ($LASTEXITCODE -eq 0) "The /delete must succeed"
    Assert-True ((Get-FakeFirmwareEntryRecords).Count -eq 0) "The entry must be removed from the firmware state"

    $entries = @(Get-FirmwareEntriesFromBcdedit)
    Assert-True ($entries.Count -eq 0) "The entry must be absent from the firmware enumeration"
}

Run-Test "Fake BCDEdit: a failed /delete leaves the firmware enumeration unchanged" {
    Reset-Mocks
    Set-FakeFirmwareEntries @('{11111111-1111-1111-1111-111111111111}|Test|partition=C:|\EFI\BOOT\BOOTx64.EFI')
    $env:UB_FIRMWARE_DELETE_EXIT = '5'

    & bcdedit.exe /delete '{11111111-1111-1111-1111-111111111111}'
    Assert-True ($LASTEXITCODE -ne 0) "The failed /delete must report a nonzero exit code"
    Assert-True ((Get-FakeFirmwareEntryRecords).Count -eq 1) "A failed /delete must leave the firmware state unchanged"
}

Run-Test "Fake BCDEdit: the Windows Boot Manager /bootsequence command is rejected for firmware BootNext" {
    Reset-Mocks
    & bcdedit.exe /bootsequence '{11111111-1111-1111-1111-111111111111}'
    Assert-True ($LASTEXITCODE -ne 0) "The Windows Boot Manager /bootsequence command must be rejected for ULLI's firmware BootNext"
    Assert-True (-not (Test-Path $env:UB_FAKE_STATE_FILE) -or (Get-FakeBootNextValue) -eq '') "The rejected command must not change any state"
}

Run-Test "Fake BCDEdit: malformed /delete and /deletevalue invocations do not report success" {
    Reset-Mocks
    & bcdedit.exe /delete
    Assert-True ($LASTEXITCODE -ne 0) "A /delete without an identifier must fail"
    & bcdedit.exe /deletevalue '{fwbootmgr}'
    Assert-True ($LASTEXITCODE -ne 0) "A /deletevalue without a value name must fail"
}

# ---------- E. Restored HEAD regression scenarios under the current BootNext semantics ----------

Run-Test "Configure-UelliBootEntry: RefindPlus success -> readiness true" {
    Reset-Mocks
    $result = Configure-UelliBootEntry `
        -DistroName "Linux Mint 22.3" `
        -BootDriveLetter 'D' `
        -EfiPath "\EFI\BOOT\BOOTx64.EFI" `
        -UseRefind `
        -RefindDriveLetter 'E' `
        -NewUefiBootEntry { param($d,$dp,$ep,[switch]$SetAsDefault) '{77777777-7777-7777-7777-777777777777}' } `
        -GetFirmwareEntries { @() } `
        -SetFirmwareDefault { $true }

    Assert-True ($result.Ready -eq $true) "readiness should be true, got $($result.Ready)"
    Assert-True ($result.UseRefind -eq $true) "UseRefind should remain true"
    Assert-LogContains "RefindPlus UEFI boot entry created and set as the firmware default"
    # A successfully installed entry must never be marked for rollback deletion.
    Assert-True ($script:pendingEntryDeletionGuid -eq $null) "A successful RefindPlus install must leave no pending deletion state"
}

Run-Test "Configure-UelliBootEntry: RefindPlus failure falls back to standard success" {
    Reset-Mocks
    $script:refindFallbackCalls = 0
    function Counter-NewUefiBootEntry {
        param($d,$dp,$ep,[switch]$SetAsDefault)
        $script:refindFallbackCalls++
        if ($script:refindFallbackCalls -eq 1) { return $null }
        return '{88888888-8888-8888-8888-888888888888}'
    }

    $result = Configure-UelliBootEntry `
        -DistroName "Linux Mint 22.3" `
        -BootDriveLetter 'D' `
        -EfiPath "\EFI\BOOT\BOOTx64.EFI" `
        -UseRefind `
        -RefindDriveLetter 'E' `
        -NewUefiBootEntry (${function:Counter-NewUefiBootEntry}) `
        -GetFirmwareEntries { @() } `
        -SetFirmwareDefault { $true }

    Assert-True ($result.Ready -eq $true) "readiness should be true after fallback, got $($result.Ready)"
    Assert-True ($result.UseRefind -eq $false) "UseRefind cleared after RefindPlus failure"
    Assert-LogContains "New UEFI boot entry created and set as the firmware default"
    Assert-True ($script:pendingEntryDeletionGuid -eq $null) "A successful fallback install must leave no pending deletion state"
}

Run-Test "Configure-UelliBootEntry: existing entry selected and default set -> readiness true" {
    Reset-Mocks
    $result = Configure-UelliBootEntry `
        -DistroName "Linux Mint 22.3" `
        -BootDriveLetter 'D' `
        -EfiPath "\EFI\BOOT\BOOTx64.EFI" `
        -NewUefiBootEntry { param($d,$dp,$ep,[switch]$SetAsDefault) $null } `
        -GetFirmwareEntries { @(
            @{ ID = '{xxxxxxxx-xxxx-xxxx-xxxx-xxxxxxxxxxxx}'; Description = 'Linux Mint 22.3'; Device = 'partition=D:'; Path = '\EFI\BOOT\BOOTx64.EFI' }
        ) } `
        -SetFirmwareDefault { $true }

    Assert-True ($result.Ready -eq $true) "readiness should be true for existing entry, got $($result.Ready)"
    Assert-LogContains "UEFI boot default set to existing entry"
    # A reused entry must never enter the pending deletion state.
    Assert-True ($script:pendingEntryDeletionGuid -eq $null) "A reused entry must never be marked for deletion"
}

Run-Test "Configure-UelliBootEntry: existing entry with stale path creates a new entry instead" {
    Reset-Mocks
    $result = Configure-UelliBootEntry `
        -DistroName "Linux Mint 22.3" `
        -BootDriveLetter 'D' `
        -EfiPath "\EFI\BOOT\BOOTx64.EFI" `
        -NewUefiBootEntry { param($d,$dp,$ep,[switch]$SetAsDefault) '{99999999-9999-9999-9999-999999999999}' } `
        -GetFirmwareEntries { @(
            @{ ID = '{xxxxxxxx-xxxx-xxxx-xxxx-xxxxxxxxxxxx}'; Description = 'Linux Mint 22.3'; Device = 'partition=D:'; Path = '\EFI\ubuntu\shimx64.efi' }
        ) } `
        -SetFirmwareDefault { $true }

    Assert-True ($result.Ready -eq $true) "readiness should be true after creating new entry, got $($result.Ready)"
    Assert-LogContains "New UEFI boot entry created and set as the firmware default"
    Assert-LogContains "does not match the intended loader path" -IsError
    Assert-True ($script:pendingEntryDeletionGuid -eq $null) "A successful new entry must leave no pending deletion state"
}

Run-Test "Configure-UelliBootEntry: ambiguous existing entries -> creates new entry" {
    Reset-Mocks
    $result = Configure-UelliBootEntry `
        -DistroName "Linux Mint 22.3" `
        -BootDriveLetter 'D' `
        -EfiPath "\EFI\BOOT\BOOTx64.EFI" `
        -NewUefiBootEntry { param($d,$dp,$ep,[switch]$SetAsDefault) '{99999999-9999-9999-9999-999999999999}' } `
        -GetFirmwareEntries { @(
            @{ ID = '{aaaaaaaa-1111-1111-1111-111111111111}'; Description = 'Linux Mint 22.3'; Device = 'partition=D:' },
            @{ ID = '{bbbbbbbb-2222-2222-2222-222222222222}'; Description = 'Linux Mint 22.3'; Device = 'partition=D:' }
        ) } `
        -SetFirmwareDefault { $true }

    Assert-True ($result.Ready -eq $true) "readiness should be true after creating new entry, got $($result.Ready)"
    Assert-LogContains "New UEFI boot entry created and set as the firmware default"
    Assert-LogContains "refusing to modify any of them" -IsError
}

Run-Test "Configure-UelliBootEntry: readiness does not leak between runs" {
    Reset-Mocks
    $r1 = Configure-UelliBootEntry `
        -DistroName "Linux Mint 22.3" -BootDriveLetter 'D' -EfiPath "\EFI\BOOT\BOOTx64.EFI" `
        -NewUefiBootEntry { param($d,$dp,$ep,[switch]$SetAsDefault) '{aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa}' } `
        -GetFirmwareEntries { @() } `
        -SetFirmwareDefault { $true }
    Assert-True ($r1.Ready -eq $true) "first run readiness should be true"

    # Second run: entry creation fails; readiness must reset to false (no leak).
    $r2 = Configure-UelliBootEntry `
        -DistroName "Linux Mint 22.3" -BootDriveLetter 'D' -EfiPath "\EFI\BOOT\BOOTx64.EFI" `
        -NewUefiBootEntry { param($d,$dp,$ep,[switch]$SetAsDefault) $null } `
        -GetFirmwareEntries { @() } `
        -SetFirmwareDefault { $true }
    Assert-True ($r2.Ready -eq $false) "second run readiness should be false, no leak from first run"
}

Run-Test "Configure-UelliBootEntry: a failed entry creation after a safely reconciled run does not inherit readiness" {
    Reset-Mocks
    $r1 = Configure-UelliBootEntry `
        -DistroName "Linux Mint 22.3" -BootDriveLetter 'D' -EfiPath "\EFI\BOOT\BOOTx64.EFI" `
        -NewUefiBootEntry { param($d,$dp,$ep,[switch]$SetAsDefault) '{aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa}' } `
        -GetFirmwareEntries { @() } `
        -SetFirmwareDefault { $true }
    Assert-True ($r1.Ready -eq $true) "first run readiness should be true"

    # The second run fails to create an entry. It must not inherit the first run's
    # readiness or its one-time boot success flag.
    $r2 = Configure-UelliBootEntry `
        -DistroName "Linux Mint 22.3" -BootDriveLetter 'D' -EfiPath "\EFI\BOOT\BOOTx64.EFI" `
        -OneTimeBoot `
        -NewUefiBootEntry { param($d,$dp,$ep,[switch]$SetAsDefault) $null } `
        -GetFirmwareEntries { @() } `
        -SetFirmwareDefault { $true } `
        -SetFirmwareBootNext { param($g) $false } `
        -GetFirmwareDefault { '{aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa}' } `
        -GetFirmwareBootNext { @{ Failed = $false; BootNext = '' } }

    Assert-True ($r2.Ready -eq $false) "second run readiness should be false"
    Assert-True ($r2.OneTimeBootSucceeded -eq $false) "second run one-time boot success must be false"
}

Run-Test "Configure-UelliBootEntry: a reused entry is never marked pending deletion or deleted" {
    Reset-Mocks
    $env:UB_BOOTNEXT_SET_EXIT = '1'
    $env:UB_COPY_OUTPUT = 'The entry was successfully copied to {ffffffff-ffff-ffff-ffff-ffffffffffff}.'

    # The existing entry matches BOTH the description and the intended loader path,
    # so it must be reused (not recreated).
    $result = Configure-UelliBootEntry `
        -DistroName "TestDistro" `
        -BootDriveLetter 'C' `
        -EfiPath "\EFI\BOOT\BOOTx64.EFI" `
        -OneTimeBoot `
        -NewUefiBootEntry { param($d,$dp,$ep,[switch]$SetAsDefault) '{ffffffff-ffff-ffff-ffff-ffffffffffff}' } `
        -GetFirmwareEntries { @(
            @{ ID = '{aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa}'; Description = 'TestDistro'; Device = 'partition=C:'; Path = '\EFI\BOOT\BOOTx64.EFI' }
        ) } `
        -SetFirmwareDefault { $true } `
        -SetFirmwareBootNext { param($g) $script:pendingBootNextGuid = $g; $false } `
        -GetFirmwareDefault { '{aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa}' } `
        -GetFirmwareBootNext { @{ Failed = $false; BootNext = '' } }

    # The existing-entry path must have been taken (no new entry created).
    $copies = @(Get-BcdEditInvocationsFor '/copy')
    Assert-True ($copies.Count -eq 0) "The existing entry must be reused, no new entry may be created"
    Assert-True ($result.Ready -eq $false) "Readiness should be false when BootNext write fails"
    Assert-True ($script:pendingEntryDeletionGuid -eq $null) "A reused entry must never enter the pending deletion state"
    $deletes = @(Get-BcdEditInvocationsFor '/delete')
    Assert-True ($deletes.Count -eq 0) "A reused entry must never be deleted"
}

Run-Test "Configure-UelliBootEntry: existing-entry verification failure retains pending ownership until safely cleared" {
    Reset-Mocks
    $env:UB_BOOTNEXT_SET_EXIT = '0'

    # Run the REAL production setter (real /set write + real ownership recording),
    # then simulate a verification failure by returning false. Configure must keep
    # the GUID as PENDING ownership when the follow-up enumeration fails.
    $result = Configure-UelliBootEntry `
        -DistroName "TestDistro" `
        -BootDriveLetter 'C' `
        -EfiPath "\EFI\BOOT\BOOTx64.EFI" `
        -OneTimeBoot `
        -NewUefiBootEntry { param($d,$dp,$ep,[switch]$SetAsDefault) '{ffffffff-ffff-ffff-ffff-ffffffffffff}' } `
        -GetFirmwareEntries { @(
            @{ ID = '{aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa}'; Description = 'TestDistro'; Device = 'partition=C:'; Path = '\EFI\BOOT\BOOTx64.EFI' }
        ) } `
        -SetFirmwareDefault { $true } `
        -SetFirmwareBootNext {
            param($g)
            Set-UelliFirmwareBootNext -Guid $g | Out-Null
            # Simulate a verification failure after the successful write.
            $script:oneTimeBootSucceeded = $false
            return $false
        } `
        -GetFirmwareDefault { '{aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa}' } `
        -GetFirmwareBootNext {
            $script:fwBootNextCallCount++
            if ($script:fwBootNextCallCount -eq 1) { @{ Failed = $false; BootNext = '' } }
            else { @{ Failed = $true; Error = 'simulated enumeration failure' } }
        }

    Assert-True ($result.Ready -eq $false) "Readiness must be false after a failed verification"
    Assert-True ($result.OneTimeBootSucceeded -eq $false) "OneTimeBootSucceeded must be false after a failed verification"
    # The pending ownership must be retained so the request can be recovered later.
    Assert-True ($script:pendingBootNextGuid -eq '{aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa}') "The ownership GUID must be retained as pending after the failed verification"
    Assert-True ($script:firmwareBootNextGuid -eq $null) "Pending ownership must not be promoted to confirmed on a failed verification"
    # The reused entry must never be deleted.
    $deletes = @(Get-BcdEditInvocationsFor '/delete')
    Assert-True ($deletes.Count -eq 0) "A reused entry must never be deleted"
    # A reused entry must never enter the pending entry-deletion state.
    Assert-True ($script:pendingEntryDeletionGuid -eq $null) "A reused entry must never enter the pending deletion state"
    # Clean up retained ownership so it cannot leak into later tests.
    $script:pendingBootNextGuid = $null
    $script:firmwareBootNextGuid = $null
    $script:oneTimeBootSucceeded = $false
}

# ---------- Summary ----------
Write-Host ""
Write-Host "Results: $script:testsPassed passed, $script:testsFailed failed"
if ($script:testsFailed -gt 0) {
    Write-Host "Failures:"
    foreach ($f in $script:failures) { Write-Host "  $($f.Name) : $($f.Error)" }
    exit 1
}
exit 0
