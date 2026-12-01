# Test-only live readback of D048 seat parity (docs/trio.md). Run it inside
# the lock:  h2t.ps1 trio run --owner <task> --cmd "& .\tools\trio\live-parity.ps1 -Out <dir>"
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
    Write-Output ("{0,-16} code={1} ms={2}" -f $Name, $code, $row.ms)
    if ($code -ne 0) { throw "$Name failed: $text" }
}
$recording = $false
try {
    Step 'status-before' @('status')
    Step 'record-start' @('record', 'start', $Label); $recording = $true
    Step 'god' @('god', 'all', 'lock')
    for ($round = 1; $round -le $Rounds; $round++) {
        Step "enter-$round" @('enter', $Map)
        Step "barrier-$round" @('wait', 'barrier=running', '--timeout', '30')
        Step "bots-start-$round" @('bots', 'start', '--seconds', "$BotSeconds", '--aim', 'target')
        Step "cleared-$round" @('wait', 'cleared', '--timeout', "$($BotSeconds + 20)")
        Step "bots-stop-$round" @('bots', 'stop')
        Step "isolation-$round" @('isolation')
        Step "parity-$round" @('parity', "$Out\parity-$round.md")
        Step "status-$round" @('status')
        Step "reset-$round" @('reset', 'safe')
    }
    Step 'config' @('config')
    Step 'vote-start' @('exit', '1', 'start')
    Step 'vote-timeout' @('wait', 'exit=timeout', '--timeout', '20')
    Step 'status-after' @('status')
} finally {
    if ($recording) { Step 'record-stop' @('record', 'stop') }
}
