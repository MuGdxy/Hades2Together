# Test-only helper: find and close the single-instance mutex of a running
# Hades II. Hades2.exe calls CreateMutexA(NULL, FALSE, "Local\sg_Hades II") at
# the start of InitWindow and exits when GetLastError() is ERROR_ALREADY_EXISTS.
# It never stores or closes that handle, so the first process holds the named
# object until it exits. Closing the handle in the owner (DuplicateHandle with
# DUPLICATE_CLOSE_SOURCE) deletes the name, and the next Hades2.exe starts.
# Same-user processes only; no administrator rights are needed.
if (-not ('H2TDualMutex' -as [type])) {
    Add-Type -TypeDefinition @'
using System;
using System.Collections.Generic;
using System.Runtime.InteropServices;
public static class H2TDualMutex {
    public const string LocalName = "Local\\sg_Hades II";
    const string NameSuffix = "\\BaseNamedObjects\\sg_Hades II";
    [StructLayout(LayoutKind.Sequential)]
    struct Entry {
        public IntPtr Object; public UIntPtr Pid; public UIntPtr Handle; public uint Access;
        public ushort Trace; public ushort TypeIndex; public uint Attributes; public uint Reserved;
    }
    [DllImport("ntdll.dll")] static extern int NtQuerySystemInformation(int cls, IntPtr buffer, int length, out int needed);
    [DllImport("ntdll.dll")] static extern int NtQueryObject(IntPtr handle, int cls, IntPtr buffer, int length, out int needed);
    [DllImport("kernel32.dll", SetLastError = true)] static extern IntPtr OpenProcess(uint access, bool inherit, int pid);
    [DllImport("kernel32.dll", SetLastError = true)] static extern bool CloseHandle(IntPtr handle);
    [DllImport("kernel32.dll")] static extern IntPtr GetCurrentProcess();
    [DllImport("kernel32.dll", SetLastError = true)] static extern bool DuplicateHandle(IntPtr sourceProcess, IntPtr source,
        IntPtr targetProcess, out IntPtr target, uint access, bool inherit, uint options);
    [DllImport("kernel32.dll", SetLastError = true, CharSet = CharSet.Unicode)] static extern IntPtr OpenMutexW(uint access, bool inherit, string name);
    const uint PROCESS_DUP_HANDLE = 0x40, SYNCHRONIZE = 0x100000, DUPLICATE_CLOSE_SOURCE = 1, DUPLICATE_SAME_ACCESS = 2;

    static string Query(IntPtr handle, int cls) {
        int length = 0x1000;
        for (int attempt = 0; attempt < 4; attempt++) {
            IntPtr buffer = Marshal.AllocHGlobal(length);
            try {
                int needed;
                int status = NtQueryObject(handle, cls, buffer, length, out needed);
                if (status == 0) {
                    // UNICODE_STRING at the start of both OBJECT_NAME_INFORMATION and OBJECT_TYPE_INFORMATION.
                    int bytes = Marshal.ReadInt16(buffer) & 0xFFFF;
                    IntPtr text = Marshal.ReadIntPtr(buffer, IntPtr.Size);
                    return bytes == 0 || text == IntPtr.Zero ? "" : Marshal.PtrToStringUni(text, bytes / 2);
                }
                length = Math.Max(length * 2, needed + 16);
            } finally { Marshal.FreeHGlobal(buffer); }
        }
        return null;
    }

    static List<Entry> Handles(int pid) {
        int length = 1 << 22;
        while (true) {
            IntPtr buffer = Marshal.AllocHGlobal(length);
            try {
                int needed;
                int status = NtQuerySystemInformation(64, buffer, length, out needed); // SystemExtendedHandleInformation
                if (status == unchecked((int)0xC0000004)) { length = Math.Max(length * 2, needed + 0x10000); continue; }
                if (status != 0) throw new InvalidOperationException("NtQuerySystemInformation status 0x" + status.ToString("X8"));
                long count = (long)(ulong)Marshal.ReadIntPtr(buffer);
                int size = Marshal.SizeOf(typeof(Entry));
                var rows = new List<Entry>();
                for (long i = 0; i < count; i++) {
                    var row = (Entry)Marshal.PtrToStructure(new IntPtr(buffer.ToInt64() + 2 * IntPtr.Size + i * size), typeof(Entry));
                    if ((long)(ulong)row.Pid == pid) rows.Add(row);
                }
                return rows;
            } finally { Marshal.FreeHGlobal(buffer); }
        }
    }

    // Returns "0x<handle> <object name>" for each Hades II instance mutex held by pid.
    // When close is true each one is closed in the owner process.
    public static string[] Find(int pid, bool close) {
        IntPtr process = OpenProcess(PROCESS_DUP_HANDLE, false, pid);
        if (process == IntPtr.Zero) throw new InvalidOperationException("OpenProcess(" + pid + ") failed: " + Marshal.GetLastWin32Error());
        var found = new List<string>();
        try {
            var me = GetCurrentProcess();
            foreach (var row in Handles(pid)) {
                IntPtr copy;
                if (!DuplicateHandle(process, new IntPtr((long)(ulong)row.Handle), me, out copy, 0, false, DUPLICATE_SAME_ACCESS)) continue;
                string name = null;
                try {
                    // Query names of mutants only: name queries on some pipe handles can block.
                    if (Query(copy, 2) == "Mutant") name = Query(copy, 1);
                } finally { CloseHandle(copy); }
                if (name == null || !name.EndsWith(NameSuffix, StringComparison.Ordinal)) continue;
                string line = "0x" + ((ulong)row.Handle).ToString("X") + " " + name;
                if (close) {
                    IntPtr ignored;
                    if (!DuplicateHandle(process, new IntPtr((long)(ulong)row.Handle), IntPtr.Zero, out ignored, 0, false, DUPLICATE_CLOSE_SOURCE))
                        throw new InvalidOperationException("DUPLICATE_CLOSE_SOURCE failed: " + Marshal.GetLastWin32Error());
                    line += " closed";
                }
                found.Add(line);
            }
        } finally { CloseHandle(process); }
        return found.ToArray();
    }

    // True when any process in this session still holds the named mutex.
    public static bool NameExists() {
        IntPtr handle = OpenMutexW(SYNCHRONIZE, false, LocalName);
        if (handle == IntPtr.Zero) return false;
        CloseHandle(handle);
        return true;
    }
}
'@
}

function Get-DualMutex([int]$ProcessId) { [H2TDualMutex]::Find($ProcessId, $false) }
function Close-DualMutex([int]$ProcessId) { [H2TDualMutex]::Find($ProcessId, $true) }
function Test-DualMutexName { [H2TDualMutex]::NameExists() }
