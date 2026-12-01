# Test-only live readback of D048 seat parity (docs/trio.md). Run it inside
# the lock:  h2t.ps1 trio run --owner <task> --cmd "& .\tools\trio\live-parity.ps1 -Out <dir>"
# Steps advance on state (trio wait, D053), never on fixed sleeps:
#   record -> god lock -> enter F_Combat01 (barrier) -> bots both seats via
#   their guests until cleared -> parity table -> reset safe -> exit vote by
#   seat 1 that seat 2 ignores, wait exit=timeout -> stop recording.
[CmdletBinding()]
param([Parameter(Mandatory)][string]$Out, [string]$Map = 'F_Combat01', [int]$BotSeconds = 180, [string]$Label = 'trio-parity')
$ErrorActionPreference = 'Stop'
$h2t = "$PSScriptRoot\..\h2t.ps1"
$null = New-Item -ItemType Directory -Path $Out -Force
$log = "$Out\steps.jsonl"
function Step([string]$Name, [string[]]$Arguments) {
    $began = [DateTime]::UtcNow
    $text = (& powershell.exe -NoProfile -ExecutionPolicy Bypass -File $h2t trio @Arguments 2>&1 | ForEach-Object { "$_" }) -join "`n"
    $code = $LASTEXITCODE
    $row = [ordered]@{ step = $Name; args = ($Arguments -join ' '); code = $code; ms = [int]([DateTime]::UtcNow - $began).TotalMilliseconds; at = $began.ToString('o') }
    [IO.File]::AppendAllText($log, (($row | ConvertTo-Json -Compress) + "`n"))
    [IO.File]::WriteAllText("$Out\$Name.json", $text)
    Write-Output ("{0,-14} code={1} ms={2}" -f $Name, $code, $row.ms)
    if ($code -ne 0) { throw "$Name failed: $text" }
    return $text
}
$recording = $false
try {
    $null = Step 'status-before' @('status')
    $null = Step 'record-start' @('record', 'start', $Label); $recording = $true
    $null = Step 'god' @('god', 'all', 'lock')
    $null = Step 'enter' @('enter', $Map)
    $null = Step 'barrier' @('wait', 'barrier=running', '--timeout', '30')
    $null = Step 'bots-start' @('bots', 'start', '--seconds', "$BotSeconds", '--aim', 'target')
    $null = Step 'cleared' @('wait', 'cleared', '--timeout', "$($BotSeconds + 20)")
    $null = Step 'bots-stop' @('bots', 'stop')
    $null = Step 'isolation' @('isolation')
    $null = Step 'parity' @('parity', "$Out\parity.md")
    $null = Step 'status-combat' @('status')
    $null = Step 'reset-safe' @('reset', 'safe')
    $null = Step 'config' @('config')
    $null = Step 'vote-start' @('exit', '1', 'start')
    $null = Step 'vote-timeout' @('wait', 'exit=timeout', '--timeout', '20')
    $null = Step 'status-after' @('status')
} finally {
    if ($recording) { $null = Step 'record-stop' @('record', 'stop') }
}
