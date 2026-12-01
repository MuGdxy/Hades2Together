# Test-only live readback of D048 seat parity (docs/trio.md). Run it inside
# the lock:  h2t.ps1 trio run --owner <task> --expect 15m --cmd "& .\tools\trio\live-parity.ps1 -Out <dir>"
# Steps advance on state (trio wait, D053), never on fixed sleeps. Per round:
#   enter F_Combat01 (barrier) -> bots on both seats via their guests until
#   cleared -> parity table (before any reset clears the counters) -> reset safe.
# Then an exit vote started by seat 1 that seat 2 ignores: wait exit=timeout.
# The whole run is recorded (D042).
[CmdletBinding()]
param([Parameter(Mandatory)][string]$Out, [string]$Map = 'F_Combat01', [int]$BotSeconds = 180, [int]$Rounds = 3, [string]$Label = 'trio-parity')
$ErrorActionPreference = 'Stop'
$h2t = "$PSScriptRoot\..\h2t.ps1"
$null = New-Item -ItemType Directory -Path $Out -Force
$log = "$Out\steps.jsonl"
function Step([string]$Name, [string[]]$Arguments) {
    $began = [DateTime]::UtcNow
    $ErrorActionPreference = 'Continue'  # stderr of the child is data here; the exit code decides
    $text = (& powershell.exe -NoProfile -ExecutionPolicy Bypass -File $h2t trio @Arguments 2>&1 | ForEach-Object { "$_" }) -join "`n"
    $code = $LASTEXITCODE
    $row = [ordered]@{ step = $Name; args = ($Arguments -join ' '); code = $code; ms = [int]([DateTime]::UtcNow - $began).TotalMilliseconds; at = $began.ToString('o') }
    [IO.File]::AppendAllText($log, (($row | ConvertTo-Json -Compress) + "`n"))
    [IO.File]::WriteAllText("$Out\$Name.json", $text)
    $script:LastText = $text
    Write-Output ("{0,-16} code={1} ms={2}" -f $Name, $code, $row.ms)
    if ($code -ne 0) { throw "$Name failed: $text" }
}
$recording = $false
try {
    Step 'status-before' @('status')
    Step 'record-start' @('record', 'start', $Label); $recording = $true
    for ($round = 1; $round -le $Rounds; $round++) {
        Step "enter-$round" @('enter', $Map)
        Step "barrier-$round" @('wait', 'barrier=running', '--timeout', '30')
        Step "god-$round" @('god', 'all', 'lock')  # a reset drops god; seat 1 is the stock hero the enemies target
        Step "bots-start-$round" @('bots', 'start', '--seconds', "$BotSeconds", '--aim', 'target')
        Step "cleared-$round" @('wait', 'cleared', '--timeout', "$($BotSeconds + 20)")
        Step "bots-stop-$round" @('bots', 'stop')
        Step "isolation-$round" @('isolation')
        Step "parity-$round" @('parity', "$Out\parity-$round.md")
        Step "status-$round" @('status')
        Step "reset-$round" @('reset', 'safe')
    }
    # Latency probe: the same move script on both seats from rest (client/own_seat.lua latencies).
    Step 'moves' @('moves', 'all', '10')
    Step 'idle-1' @('wait', 'idle', '1', '--timeout', '40')
    Step 'idle-2' @('wait', 'idle', '2', '--timeout', '40')
    Step 'parity-latency' @('parity', "$Out\parity-latency.md")
    # Exit votes with the test duration (exitVoteSeconds = 1). Pre-state by CLI (D035): enter,
    # stock kill-all -> checkpoint trioCleared; each test restores it, seat 1 takes the reward
    # (stock pickup) and the door unlocks, then one tested action and the post-state readback.
    Step 'config' @('config')
    Step 'vote-enter' @('enter', $Map)
    Step 'vote-god' @('god', 'all', 'lock')
    Step 'vote-clear' @('env', 'clear')
    Step 'vote-checkpoint' @('checkpoint', 'save', 'trioCleared')
    foreach ($case in @(@('timeout', '1', $null), @('go', '2', '1'))) {
        $tag = "vote-$($case[0])"
        Step "$tag-restore" @('reset', 'trioCleared')
        Step "$tag-god" @('god', 'all', 'lock')
        Step "$tag-reward" @('wait', 'reward', '--timeout', '30')
        $rewardId = ($script:LastText | ConvertFrom-Json).value
        Step "$tag-take" @('reward', 'take', '1', "$rewardId")
        Step "$tag-menu" @('wait', 'menu', '1', '--timeout', '90')
        Step "$tag-list" @('reward', 'list', '1')
        $option = @(($script:LastText | ConvertFrom-Json).rows | Where-Object { $_ -cmatch '\Aoption name=' } | ForEach-Object { ($_ -split ' ')[1].Substring(5) })[0]
        Step "$tag-choose" @('reward', 'choose', '1', "$option")
        Step "$tag-door" @('wait', 'door=unlocked', '--timeout', '30')
        Step "$tag-nextroom" @('door', $Map)  # the room behind the doors (D039 preparation)
        # Tested action: one seat starts; timeout case: the other never answers; go case: it confirms.
        Step "$tag-start" @('exit', $case[1], 'start')
        $startedAt = [regex]::Match((($script:LastText | ConvertFrom-Json).reply), 'at=([0-9.]+)').Groups[1].Value
        if ($case[2]) { Step "$tag-confirm" @('exit', $case[2], 'confirm') }
        Step "$tag-result" @('wait', "exit=$($case[0])", '--after', $startedAt, '--timeout', '20')
        Step "$tag-status" @('status')
    }
    Step 'status-after' @('status')
} finally {
    if ($recording) { Step 'record-stop' @('record', 'stop') }
}
