using System;
using System.Collections.Generic;
using System.IO;

namespace UelliFakeBcdEdit
{
    class Program
    {
        // A firmware entry record is one line: id|description|device|path
        // Only the identifier is required; the remaining fields are optional.
        class FirmwareEntry
        {
            public string Id = "";
            public string Description = "";
            public string Device = "";
            public string Path = "";
        }

        static int Main(string[] args)
        {
            string logPath = Environment.GetEnvironmentVariable("UB_FAKE_BCDEDIT_LOG") ?? "";
            string tempLog = Path.Combine(Path.GetTempPath(), "last_bcdedit_args.txt");
            string actualLog = string.IsNullOrEmpty(logPath) ? tempLog : logPath;
            string statePath = Environment.GetEnvironmentVariable("UB_FAKE_STATE_FILE") ??
                Path.Combine(Path.GetTempPath(), "ulli_fake_bcdedit_state.txt");
            // Firmware entry state file. When this file EXISTS it is authoritative for
            // "bcdedit /enum firmware"; otherwise the UB_FIRMWARE_OUTPUT fixture is used.
            string entriesPath = Environment.GetEnvironmentVariable("UB_FAKE_ENTRIES_FILE") ??
                Path.Combine(Path.GetTempPath(), "ulli_fake_bcdedit_entries.txt");

            // Log the invocation
            try
            {
                File.AppendAllText(actualLog, $"INVOCATION:{Guid.NewGuid()} ARGS:{args.Length}");
                foreach (var arg in args)
                {
                    File.AppendAllText(actualLog, $" ARG:{arg}");
                }
                File.AppendAllText(actualLog, Environment.NewLine);
            }
            catch { }

            // Helper to read current BootNext from state file
            string ReadBootNext()
            {
                try
                {
                    if (File.Exists(statePath))
                        return File.ReadAllText(statePath).Trim();
                }
                catch { }
                return "";
            }

            // Helper to write BootNext to state file
            void WriteBootNext(string guid)
            {
                try
                {
                    File.WriteAllText(statePath, guid);
                }
                catch { }
            }

            // Helper to clear BootNext state
            void ClearBootNext()
            {
                try
                {
                    if (File.Exists(statePath))
                        File.Delete(statePath);
                }
                catch { }
            }

            // Read the firmware entry state file. Returns null when the file does not
            // exist, which means "no stateful entries seeded" - the caller then falls
            // back to the UB_FIRMWARE_OUTPUT fixture.
            List<FirmwareEntry> ReadFirmwareEntries()
            {
                try
                {
                    if (!File.Exists(entriesPath))
                        return null;
                    var list = new List<FirmwareEntry>();
                    foreach (var raw in File.ReadAllLines(entriesPath))
                    {
                        if (string.IsNullOrWhiteSpace(raw))
                            continue;
                        var parts = raw.Split('|');
                        var entry = new FirmwareEntry();
                        entry.Id = parts.Length > 0 ? parts[0].Trim() : "";
                        entry.Description = parts.Length > 1 ? parts[1].Trim() : "";
                        entry.Device = parts.Length > 2 ? parts[2].Trim() : "";
                        entry.Path = parts.Length > 3 ? parts[3].Trim() : "";
                        if (entry.Id.Length > 0)
                            list.Add(entry);
                    }
                    return list;
                }
                catch { }
                return null;
            }

            void WriteFirmwareEntries(List<FirmwareEntry> entries)
            {
                try
                {
                    var lines = new List<string>();
                    foreach (var entry in entries)
                    {
                        lines.Add($"{entry.Id}|{entry.Description}|{entry.Device}|{entry.Path}");
                    }
                    File.WriteAllLines(entriesPath, lines);
                }
                catch { }
            }

            // Remove a firmware entry from the state file. Returns true when the entry
            // file exists and was updated; a missing file means there was nothing to
            // remove, which is not an error.
            bool RemoveFirmwareEntry(string guid)
            {
                var entries = ReadFirmwareEntries();
                if (entries == null)
                    return true;
                var remaining = new List<FirmwareEntry>();
                foreach (var entry in entries)
                {
                    if (!string.Equals(entry.Id, guid, StringComparison.OrdinalIgnoreCase))
                        remaining.Add(entry);
                }
                WriteFirmwareEntries(remaining);
                return true;
            }

            // Dispatch commands
            if (args.Length >= 1)
            {
                switch (args[0])
                {
                    case "/copy":
                        Console.WriteLine(Environment.GetEnvironmentVariable("UB_COPY_OUTPUT") ??
                            "The entry was successfully copied to {11111111-1111-1111-1111-111111111111}.");
                        return int.Parse(Environment.GetEnvironmentVariable("UB_COPY_EXIT") ?? "0");

                    case "/set":
                        if (args.Length >= 3 && args[1] == "{fwbootmgr}")
                        {
                            if (args[2] == "default")
                                return int.Parse(Environment.GetEnvironmentVariable("UB_DEFAULT_SET_EXIT") ?? "0");
                            if (args[2] == "bootsequence")
                            {
                                int exitCode = int.Parse(Environment.GetEnvironmentVariable("UB_BOOTNEXT_SET_EXIT") ?? "0");
                                if (exitCode == 0 && args.Length >= 4)
                                    WriteBootNext(args[3]);
                                return exitCode;
                            }
                            if (args[2] == "displayorder")
                                return int.Parse(Environment.GetEnvironmentVariable("UB_DISPLAYORDER_SET_EXIT") ?? "0");
                        }
                        return int.Parse(Environment.GetEnvironmentVariable("UB_SET_EXIT") ?? "0");

                    case "/bootsequence":
                        // The ordinary Windows Boot Manager `/bootsequence <id>` command is
                        // valid BCDEdit syntax. This fake rejects it on purpose: ULLI's
                        // firmware BootNext operation must target the `{fwbootmgr}` object
                        // (`/set {fwbootmgr} bootsequence <GUID>`) rather than use the
                        // ordinary `/bootsequence` command, so this fake only models the
                        // command contract ULLI actually relies on and fails loudly if the
                        // wrong one is used.
                        Console.Error.WriteLine("ERROR: this fake only implements ULLI's firmware BootNext command contract");
                        return 1;

                    case "/deletevalue":
                        if (args.Length < 3)
                        {
                            Console.Error.WriteLine("ERROR: /deletevalue requires an identifier and a value name");
                            return 1;
                        }
                        if (args[1] == "{fwbootmgr}" && args[2] == "bootsequence")
                        {
                            int exitCode = int.Parse(Environment.GetEnvironmentVariable("UB_BOOTNEXT_DELETE_EXIT") ?? "0");
                            if (exitCode == 0)
                                ClearBootNext();
                            return exitCode;
                        }
                        // Generic property deletion (used to clear inherited entry properties).
                        return 0;

                    case "/displayorder":
                        return int.Parse(Environment.GetEnvironmentVariable("UB_ORDER_EXIT") ?? "0");

                    case "/delete":
                        if (args.Length < 2)
                        {
                            Console.Error.WriteLine("ERROR: /delete requires an identifier");
                            return 1;
                        }
                        {
                            int exitCode = int.Parse(Environment.GetEnvironmentVariable("UB_FIRMWARE_DELETE_EXIT") ?? "0");
                            if (exitCode != 0)
                                return exitCode;
                            // UB_FIRMWARE_DELETE_NOOP simulates a delete that reports success
                            // but leaves the entry in place.
                            string noop = Environment.GetEnvironmentVariable("UB_FIRMWARE_DELETE_NOOP") ?? "0";
                            if (noop == "1")
                                return 0;
                            RemoveFirmwareEntry(args[1]);
                            return 0;
                        }

                    case "/enum":
                        if (args.Length >= 2)
                        {
                            if (args[1] == "{fwbootmgr}")
                            {
                                int exitCode = int.Parse(Environment.GetEnvironmentVariable("UB_BOOTNEXT_ENUM_EXIT") ?? "0");
                                if (exitCode != 0)
                                    return exitCode;
                                string bootNext = ReadBootNext();
                                Console.WriteLine("Windows Boot Manager");
                                Console.WriteLine("--------------------");
                                Console.WriteLine("identifier              {fwbootmgr}");
                                Console.WriteLine("default                 " + (Environment.GetEnvironmentVariable("UB_ENUM_DEFAULT") ?? "{11111111-1111-1111-1111-111111111111}"));
                                Console.WriteLine("bootsequence            " + bootNext);
                                return 0;
                            }
                            if (args[1] == "{bootmgr}")
                            {
                                if (int.Parse(Environment.GetEnvironmentVariable("UB_BOOTMGR_ENUM_EXIT") ?? "0") != 0)
                                    return int.Parse(Environment.GetEnvironmentVariable("UB_BOOTMGR_ENUM_EXIT") ?? "0");
                                Console.WriteLine("Windows Boot Manager");
                                Console.WriteLine("--------------------");
                                Console.WriteLine("identifier              {bootmgr}");
                                Console.WriteLine("description             Windows Boot Manager");
                                Console.WriteLine("device                  partition=C:");
                                Console.WriteLine("path                    \\EFI\\Microsoft\\Boot\\bootmgfw.efi");
                                Console.WriteLine("default                 {current}");
                                Console.WriteLine("bootsequence            " + (Environment.GetEnvironmentVariable("UB_BOOTSEQ_ENUM") ?? ""));
                                return 0;
                            }
                            if (args[1] == "firmware")
                            {
                                if (int.Parse(Environment.GetEnvironmentVariable("UB_FIRMWARE_ENUM_EXIT") ?? "0") != 0)
                                    return int.Parse(Environment.GetEnvironmentVariable("UB_FIRMWARE_ENUM_EXIT") ?? "0");
                                var entries = ReadFirmwareEntries();
                                if (entries != null)
                                {
                                    foreach (var entry in entries)
                                    {
                                        Console.WriteLine("Firmware Application (101fffff)");
                                        Console.WriteLine("----------------------------------------------------------------------");
                                        Console.WriteLine("identifier " + entry.Id);
                                        if (entry.Description.Length > 0)
                                            Console.WriteLine("description " + entry.Description);
                                        if (entry.Device.Length > 0)
                                            Console.WriteLine("device " + entry.Device);
                                        if (entry.Path.Length > 0)
                                            Console.WriteLine("path " + entry.Path);
                                    }
                                }
                                else
                                {
                                    Console.Write(Environment.GetEnvironmentVariable("UB_FIRMWARE_OUTPUT") ?? "");
                                }
                                return int.Parse(Environment.GetEnvironmentVariable("UB_FIRMWARE_EXIT") ?? "0");
                            }
                        }
                        return 0;
                }
            }
            return 0;
        }
    }
}
