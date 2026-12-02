# Test-only live readback of D079 for the room-entry barrier (flaky, docs/testing.md
# appendix): a stalled authority does not release a held room start.
# Run it inside the lock:
#   h2t.ps1 trio run --owner flaky --expect 15m --cmd "& .\tools\trio\live-flaky.ps1 -Out <dir> [-Publish]"
# Pre-state (CLI): guest 1 sends its roomReady only ReadyDelay seconds after it aligned
# (trio ready 1 delay), so the barrier holds; the enter runs in the background.
# Action: trio fault server stall <StallSeconds> while the barrier waits (the server's
# game thread blocked: no server step, no scheduler thread; before D079 a 2 s silence
# released the hold as "server idle").
# Post-state (polled, D053): the hold is still waiting right after the stall, and it is
# released by guest 1's ready (reason=ready, timedOut=false, idle= the config guard).
# The whole run is recorded (D042) and, with -Publish, published under flaky/roomsync-stall.
[CmdletBinding()]
param([Parameter(Mandatory)][string]$Out, [string]$Map = 'F_Combat01', [int]$ReadyDelay = 15, [int]$StallSeconds = 5,
    [string]$Label = 'flaky-roomsync', [switch]$Publish,
    [string]$PublishPy = 'C:\Users\81946\Projects\GenesisSimEngine\agent-server\data\tmp\Es3xLA5-iG7B\site\h2t-videos\publish.py')
$ErrorActionPreference = 'Stop'
$h2t = "$PSScriptRoot\..\h2t.ps1"
$repo = (Get-Item "$PSScriptRoot\..\..").FullName
$null = New-Item -ItemType Directory -Path $Out -Force
$log = "$Out\steps.jsonl"
$utf8 = New-Object Text.UTF8Encoding($false)
$script:LastText = $null
function Step([string]$Name, [string[]]$Arguments) {
    $began = [DateTime]::UtcNow
    $ErrorActionPreference = 'Continue'
    $text = (& powershell.exe -NoProfile -ExecutionPolicy Bypass -File $h2t trio @Arguments 2>&1 | ForEach-Object { "$_" }) -join "`n"
    $code = $LASTEXITCODE
    $row = [ordered]@{ step = $Name; args = ($Arguments -join ' '); code = $code; ms = [int]([DateTime]::UtcNow - $began).TotalMilliseconds; at = $began.ToString('o') }
    [IO.File]::AppendAllText($log, (($row | ConvertTo-Json -Compress) + "`n"))
    [IO.File]::WriteAllText("$Out\$Name.json", $text, $utf8)
    $script:LastText = $text
    Write-Output ("{0,-20} code={1} ms={2}" -f $Name, $code, $row.ms)
    if ($code -ne 0) { throw "$Name failed: $text" }
}
function Json { $t = $script:LastText; $i = $t.IndexOf('{'); return $t.Substring($i) | ConvertFrom-Json }
$checks = [System.Collections.Generic.List[object]]::new()
function Check([string]$Name, [bool]$Ok, [string]$Detail) {
    $checks.Add([ordered]@{ check = $Name; ok = $Ok; detail = $Detail })
    Write-Output ("CHECK {0,-48} {1} {2}" -f $Name, $(if ($Ok) { 'ok' } else { 'FAIL' }), $Detail)
}
function Sync { Step $args[0] @('net', '1'); return (Json).roomSync }

$recording = $false; $video = $null; $enter = $null
try {
    Step 'status-before' @('status')
    Step 'record-start' @('record', 'start', $Label); $recording = $true
    # Pre-state: guest 1 holds its roomReady back; the barrier will wait for it.
    Step 'ready-delay' @('ready', '1', 'delay', "$ReadyDelay")
    $enterOut = "$Out\enter.out"
    $enter = Start-Process -FilePath powershell.exe -PassThru -WindowStyle Hidden -RedirectStandardOutput $enterOut -RedirectStandardError "$enterOut.err" `
        -ArgumentList @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', "`"$h2t`"", 'trio', 'enter', $Map, '120')
    $null = $enter.Handle
    Step 'barrier-waiting' @('wait', 'barrier=waiting', '--timeout', '90')
    $held = Sync 'sync-held'
    Check 'pre: barrier waits for seat 1' ("$($held.phase)" -ceq 'waiting' -and "$($held.wait)" -cmatch '(\A|,)1(,|\z)') "phase=$($held.phase) wait=$($held.wait) ready=$($held.ready) idle=$($held.idle)"
    Check 'pre: idle guard from config (30 s default)' ([double]"$($held.idle)" -ge 10) "idle=$($held.idle) timeout=$($held.timeout)"
    # The action: the authority's game thread stalls.
    Step 'stall' @('fault', 'server', 'stall', "$StallSeconds")
    Check 'stall ran on the server' ("$((Json).fault)" -cmatch "\AOK fault stall seconds=\d+") "$((Json).fault)"
    $after = Sync 'sync-after-stall'
    Check 'the hold survived the stall (no server idle)' ("$($after.phase)" -ceq 'waiting' -or "$($after.reason)" -ceq 'ready') "phase=$($after.phase) reason=$($after.reason) wait=$($after.wait) ready=$($after.ready)"
    Step 'barrier-running' @('wait', 'barrier=running', '--timeout', '90')
    $done = Sync 'sync-released'
    Check 'released by the ready of every seat' ("$($done.reason)" -ceq 'ready' -and "$($done.timedOut)" -ceq 'false') "reason=$($done.reason) timedOut=$($done.timedOut) ready=$($done.ready) missing=$($done.missing) startedAt=$($done.startedAt) decidedAt=$($done.decidedAt)"
    $span = [double]"$($done.decidedAt)" - [double]"$($done.startedAt)"
    Check 'held across the stall (decidedAt - startedAt > stall)' ($span -gt $StallSeconds) ("held {0:N1} s, stall {1} s" -f $span, $StallSeconds)
    $null = $enter.WaitForExit(180000)
    Check 'trio enter finished' ($enter.HasExited -and $enter.ExitCode -eq 0) "exit=$(if ($enter.HasExited) { $enter.ExitCode } else { 'running' })"
} finally {
    try { Step 'ready-normal' @('ready', '1', 'normal') } catch { Write-Output "ready normal failed: $_" }
    if ($enter -and !$enter.HasExited) { $null = $enter.WaitForExit(180000) }
    if ($recording) {
        try { Step 'record-stop' @('record', 'stop'); $video = (Json).file } catch { Write-Output "record stop failed: $_" }
    }
    [IO.File]::WriteAllText("$Out\checks.json", ($checks | ConvertTo-Json -Depth 4), $utf8)
}
$failed = @($checks | Where-Object { !$_.ok })
Write-Output "checks: $($checks.Count - $failed.Count)/$($checks.Count) ok"
if ($Publish -and $video -and (Test-Path -LiteralPath $video)) {
    $sha = (& git -C $repo rev-parse --short HEAD)
    $status = if ($failed.Count) { "失败 $($failed.Count)/$($checks.Count) 项" } else { "通过 $($checks.Count) 项" }
    & python $PublishPy --video $video `
        --title "进房屏障：权威卡顿 $StallSeconds 秒不再放开屏障，等席 1 就绪后才放行，$status" `
        --desc "D079 收口（flaky）：前态用 CLI 让席 1 推迟 $ReadyDelay 秒报告就绪（trio ready 1 delay），进入 $Map 后屏障等待；动作是 trio fault server stall $StallSeconds，让服务器游戏线程卡住；读回 roomSync：卡顿后仍在等待，最后原因 ready、未超时，idle 保护取 config。以前服务器 2 秒没有步进就以 server idle 放开（tools/trio/live-flaky.ps1）。" `
        --task flaky --key 'flaky/roomsync-stall' --readbacks "$Out\checks.json" --commit $sha 2>&1 | ForEach-Object { Write-Output "publish: $_" }
}
if ($failed.Count) { exit 1 }
