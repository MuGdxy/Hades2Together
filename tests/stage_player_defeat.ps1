$ErrorActionPreference = 'Stop'
. "$PSScriptRoot/../tools/stage-control.ps1"

function Confirm-StageListener([string]$Snapshot) {
    if ($Snapshot -cne 'isolated test') { throw 'Unexpected listener check' }
}
$view = @{
    snapshot = 'isolated test'
    summary = @{ mapGeneration = '4' }
    playerDefeat = @{ room = @{ ready = 'true'; generation = '4' } }
    players = @(@{}, @{ connected = 'true'; eligible = 'true'; actor = '1000001' })
}
foreach ($preset in 'F_Combat01', 'Campaign', 'Guardian') {
    $view.preset = $preset
    $command = Get-StageEnvLine @('kill-player', '2', '4') $view
    if ($command -cnotmatch '^env kill-player [0-9a-f]{32} 4 2 1000001$') { throw "Unexpected command $command" }
}
foreach ($arguments in 'kill-player 2 3', 'kill-player 1', 'kill-player 5') {
    $accepted = $false
    try { $null = Get-StageEnvLine ($arguments -split ' ') $view; $accepted = $true } catch {}
    if ($accepted) { throw "Unexpectedly accepted $arguments" }
}
Write-Output 'The shared stage dispatcher only quotes a current living actor on the requested seat and generation.'
