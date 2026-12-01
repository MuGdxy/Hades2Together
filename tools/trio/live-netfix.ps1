# Test-only live readback of the network fixes (audit B #3/#4, docs/trio.md).
# Run it inside the lock:
#   h2t.ps1 trio run --owner netfix --expect 15m --cmd "& .\tools\trio\live-netfix.ps1 -Out <dir>"
# Steps advance on state (trio wait / trio net polling, D053), never on fixed sleeps.
#   pre-state: enter F_Combat01, barrier running, god lock, env clear (no enemies),
#              seat 2 moves once (prediction baseline);
#   reconnect: trio net 2 drop -> seat 2 rejoins, the server ack is the new connection's,
#              seat 2 moves again -> own-seat errors since the drop; same room;
#   backlog:   trio net 2 pause <s> -> not closed, newest snapshot after resume, barrier
#              running; seat 2 moves again.
# The whole run is recorded (D042).
[CmdletBinding()]
param([Parameter(Mandatory)][string]$Out, [string]$Map = 'F_Combat01', [int]$PauseSeconds = 10, [string]$Label = 'netfix')
$ErrorActionPreference = 'Stop'
$h2t = "$PSScriptRoot\..\h2t.ps1"
$null = New-Item -ItemType Directory -Path $Out -Force
$log = "$Out\steps.jsonl"
function Step([string]$Name, [string[]]$Arguments) {
    $began = [DateTime]::UtcNow
    $ErrorActionPreference = 'Continue'
    $text = (& powershell.exe -NoProfile -ExecutionPolicy Bypass -File $h2t trio @Arguments 2>&1 | ForEach-Object { "$_" }) -join "`n"
    $code = $LASTEXITCODE
    $row = [ordered]@{ step = $Name; args = ($Arguments -join ' '); code = $code; ms = [int]([DateTime]::UtcNow - $began).TotalMilliseconds; at = $began.ToString('o') }
    [IO.File]::AppendAllText($log, (($row | ConvertTo-Json -Compress) + "`n"))
    [IO.File]::WriteAllText("$Out\$Name.json", $text)
    Write-Output ("{0,-20} code={1} ms={2}" -f $Name, $code, $row.ms)
    if ($code -ne 0) { throw "$Name failed: $text" }
}
$recording = $false
try {
    Step 'status-before' @('status')
    Step 'record-start' @('record', 'start', $Label); $recording = $true
    Step 'enter' @('enter', $Map)
    Step 'barrier' @('wait', 'barrier=running', '--timeout', '30')
    Step 'god' @('god', 'all', 'lock')
    Step 'clear' @('env', 'clear')
    Step 'move-pre' @('input', '2', '1', '0', '1.5')
    Step 'idle-pre' @('wait', 'idle', '2', '--timeout', '30')
    Step 'net-pre' @('net', '2')
    Step 'net-drop' @('net', '2', 'drop')
    Step 'move-reconnect' @('input', '2', '-1', '0', '1.5')
    Step 'idle-reconnect' @('wait', 'idle', '2', '--timeout', '30')
    Step 'net-reconnect' @('net', '2')
    Step 'net-pause' @('net', '2', 'pause', "$PauseSeconds")
    Step 'move-pause' @('input', '2', '1', '0', '1.5')
    Step 'idle-pause' @('wait', 'idle', '2', '--timeout', '30')
    Step 'net-after' @('net', '2')
    Step 'net-seat1' @('net', '1')
    Step 'status-after' @('status')
} finally {
    if ($recording) { Step 'record-stop' @('record', 'stop') }
}
