# Test-only: the purge-1 live regression on the resident trio (docs/trio.md).
# purge-1 changes src/main.lua and src/reload.lua, which a hot reload cannot
# replace, so this takes the lock with a multi-step hold (trio reload --owner,
# held by this script's process), restarts the three instances once on this
# checkout, then runs the existing regressions and the hot reload check, each
# recorded (D042):
#   p2-live   tools/seatctx/p2-live.ps1    two seats claim different gods, carry, effects
#   p2-down   tools/seatctx/p2-down.ps1    guest seat down in its own context, D026 next room
#   netfix    tools/trio/live-netfix.ps1   reconnect and backlog (audit B #3/#4)
#   hotreload tools/trio/live-hotreload.ps1  edited guest pipeline reloads, no restart
# Every step resets to safe first; the lock is released at the end.
#   powershell -File tools\trio\live-purge.ps1 -Out <dir> [-Only p2-live,netfix]
[CmdletBinding()]
param([Parameter(Mandatory)][string]$Out, [string]$Owner = 'purge1', [string]$Expect = '75m', [int]$Wait = 3600,
    [string[]]$Only, [switch]$NoRestart)
$ErrorActionPreference = 'Stop'
$Repo = (Resolve-Path "$PSScriptRoot\..\..").Path
$h2t = "$Repo\tools\h2t.ps1"
$null = New-Item -ItemType Directory -Path $Out -Force
$log = "$Out\steps.txt"
function Say([string]$Text) { [IO.File]::AppendAllText($log, "$(Get-Date -Format o) $Text`r`n"); Write-Host $Text }
# A child process: the lock taken by trio reload --owner is held by its parent, this script.
function Trio([string[]]$Words) {
    $ErrorActionPreference = 'Continue'
    $text = (& powershell.exe -NoProfile -ExecutionPolicy Bypass -File $h2t trio @Words 2>&1 | ForEach-Object { "$_" }) -join "`n"
    $code = $LASTEXITCODE
    $ErrorActionPreference = 'Stop'
    Say "trio $($Words -join ' ') exit=$code`n$text"
    if ($code) { throw "trio $($Words -join ' ') failed" }
    return $text
}
$steps = [ordered]@{
    # Child processes (clean exit codes); they take no lock themselves.
    'p2-live' = { & powershell.exe -NoProfile -ExecutionPolicy Bypass -File "$Repo\tools\seatctx\p2-live.ps1" -Out "$Out\p2-live" -Label "$Owner-p2-live" | Out-Host }
    'p2-down' = { & powershell.exe -NoProfile -ExecutionPolicy Bypass -File "$Repo\tools\seatctx\p2-down.ps1" -Out "$Out\p2-down" -Label "$Owner-p2-down" | Out-Host }
    'netfix' = { & powershell.exe -NoProfile -ExecutionPolicy Bypass -File "$Repo\tools\trio\live-netfix.ps1" -Out "$Out\netfix" -Label "$Owner-netfix" | Out-Host }
    # In this process: its trio reload --owner must come from the lock holder.
    'hotreload' = { & "$PSScriptRoot\live-hotreload.ps1" -Out "$Out\hotreload" -Owner $Owner -Expect $Expect -Label "$Owner-hotreload" | Out-Host }
}
$results = [ordered]@{}
$null = Trio @('reload', '--owner', $Owner, '--expect', $Expect, '--wait', "$Wait")
try {
    if (!$NoRestart) {
        # The running coordinator (src/reload.lua, src/main.lua) is the previous
        # checkout's: start the instances again so they load this one.
        $null = Trio @('stop')
        $null = Trio @('start')
        $null = Trio @('status')
    }
    foreach ($name in $steps.Keys) {
        if ($Only -and $name -cnotin $Only) { continue }
        Say "=== $name"
        try {
            $null = Trio @('reset', 'safe')
            $global:LASTEXITCODE = 0
            & $steps[$name]
            $results[$name] = if ($LASTEXITCODE) { "exit $LASTEXITCODE" } else { 'ok' }
        } catch { $results[$name] = "error: $($_.Exception.Message)" }
        Say "=== $name -> $($results[$name])"
    }
} finally {
    try { $null = Trio @('reset', 'safe') } catch { Say "final reset failed: $_" }
    try { $null = Trio @('release', '--owner', $Owner) } catch { Say "release failed: $_" }
    [IO.File]::WriteAllText("$Out\results.json", ($results | ConvertTo-Json))
}
$results | ConvertTo-Json
if (@($results.Values | Where-Object { $_ -cne 'ok' }).Count) { exit 1 }
