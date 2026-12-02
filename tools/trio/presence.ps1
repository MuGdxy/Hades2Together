# Test-only: seat presence readback and simulated crashes (D080, docs/trio.md
# "在线状态"). Dot-sourced by trio.ps1.
#
#   trio presence [<seat>]          the server's presence rows (status.txt presence seat=<s>,
#                                   presenceConfig): state, reason, last arrival, gap, maxGap,
#                                   transitions, trail, longGaps; the representative seat (D049)
#   trio crash <1|2> freeze         suspend every thread of that guest's game process: the socket
#                                   stays open and nothing more is sent (a stock script error
#                                   dialog or a hang; remote power or network loss looks the same
#                                   to the authority). Only the heartbeat timeout can see it.
#   trio crash <1|2> resume         resume a frozen guest
#   trio crash <1|2> kill           kill the guest's process without any goodbye; on one machine
#                                   Windows closes its socket, the latency relay closes the
#                                   server side, so the server sees a close at once
# The command only acts; the readback is polled with `trio wait presence <seat> <state>[/<reason>]`.
# After freeze or kill, `trio recover` (after kill, or resume/kill of the frozen one) restores the trio.

if (-not ('H2TTrioSuspend' -as [type])) {
    Add-Type -TypeDefinition @'
using System;
using System.Runtime.InteropServices;
public static class H2TTrioSuspend {
    [DllImport("ntdll.dll")] static extern int NtSuspendProcess(IntPtr process);
    [DllImport("ntdll.dll")] static extern int NtResumeProcess(IntPtr process);
    [DllImport("kernel32.dll", SetLastError = true)] static extern IntPtr OpenProcess(uint access, bool inherit, int pid);
    [DllImport("kernel32.dll", SetLastError = true)] static extern bool CloseHandle(IntPtr handle);
    const uint PROCESS_SUSPEND_RESUME = 0x0800;
    static int Call(int pid, bool suspend) {
        IntPtr handle = OpenProcess(PROCESS_SUSPEND_RESUME, false, pid);
        if (handle == IntPtr.Zero) return -Marshal.GetLastWin32Error();
        try { return suspend ? NtSuspendProcess(handle) : NtResumeProcess(handle); }
        finally { CloseHandle(handle); }
    }
    public static int Suspend(int pid) { return Call(pid, true); }
    public static int Resume(int pid) { return Call(pid, false); }
}
'@
}

function Get-TrioPresenceView($Info, [int]$Seat = 0) {
    $rows = [ordered]@{}
    $config = $null; $representative = $null
    foreach ($line in ((Read-DualText "$(Get-TrioProfile $Info 'server')\status.txt") -split "\r?\n")) {
        if ($line -cmatch '\Apresence seat=(\d+) ') {
            if ($Seat -eq 0 -or [int]$Matches[1] -eq $Seat) { $rows["seat$($Matches[1])"] = Read-DualFields $line }
        } elseif ($line -cmatch '\ApresenceConfig ') { $config = Read-DualFields $line }
        elseif ($line -cmatch '\Abodies .* representative=(\S+)') { $representative = $Matches[1] }
    }
    return [ordered]@{ at = [DateTimeOffset]::UtcNow.ToUnixTimeMilliseconds() / 1000.0; config = $config; representative = $representative; seats = $rows }
}

function Invoke-TrioCrash($Info, [int]$Seat, [string]$Mode) {
    $guest = "guest$Seat"
    $process = Get-DualProcess $Info $guest
    if (!$process) { throw "trio crash: $guest is not running (trio recover starts it)." }
    $before = Get-TrioPresence $Info $Seat
    $at = [DateTimeOffset]::UtcNow.ToUnixTimeMilliseconds() / 1000.0
    $marker = "$($Info.Root)\$guest-frozen.txt"
    switch -CaseSensitive ($Mode) {
        'freeze' {
            $code = [H2TTrioSuspend]::Suspend($process.Id)
            if ($code -ne 0) { throw "trio crash freeze: NtSuspendProcess($($process.Id)) returned $code." }
            [IO.File]::WriteAllText($marker, "$($process.Id) $at`n")
        }
        'resume' {
            $code = [H2TTrioSuspend]::Resume($process.Id)
            if ($code -ne 0) { throw "trio crash resume: NtResumeProcess($($process.Id)) returned $code." }
            if (Test-Path -LiteralPath $marker) { Remove-Item -LiteralPath $marker }
        }
        'kill' {
            $process.Kill()
            if (!$process.WaitForExit(10000)) { throw "trio crash kill: cannot confirm exit of $guest PID $($process.Id)." }
            if (Test-Path -LiteralPath $marker) { Remove-Item -LiteralPath $marker }
        }
        default { throw 'Use trio crash <1|2> freeze|resume|kill.' }
    }
    Write-TrioEvent $Info "crash $guest $Mode pid=$($process.Id)"
    return [ordered]@{ seat = $Seat; guest = $guest; mode = $Mode; pid = $process.Id; at = $at; presenceBefore = $before }
}
