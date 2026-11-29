$ErrorActionPreference = 'Stop'
. "$PSScriptRoot/../tools/stage-control.ps1"

function Confirm-StageListener([string]$Snapshot) {
    if ($Snapshot -cnotin @('isolated test', 'pid=420 endpoint=127.0.0.1:27780')) { throw 'Unexpected listener check' }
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

$view.preset = 'Campaign'
$view.snapshot = 'pid=420 endpoint=127.0.0.1:27780'
$view.driverOwned = $true
$view.canAct = $true
$view.authorityStart = '639314587587024555'
$view.campaign = @{
    boot = @{ campaignBoot = 'campaign-proof' }
    world = @{ map = 'F_Combat03'; generation = '4'; instance = '4'; night = '2'; phase = 'active' }
}
$view.players = @(foreach ($seat in 1..4) {
    @{ requestedSeat = $seat; managed = 'joined'; connection = "$seat"; connected = 'true';
        eligible = 'true'; actor = [string](999999 + $seat) }
})
$request = '00000000000000000000000000000007'
$owner = '00000000000000000000000000000006'
$defeat = @{
    room = @{ map = 'F_Combat03'; generation = '4'; instance = '4'; night = '2' }
    identity = @('420', $view.authorityStart, 'campaign-proof')
    members = @('1','2','3','4'); seat = '2'; actor = '1000001'
    request = $request; runId = $owner; state = 'submitting'
}
$stageRoot = Join-Path ([IO.Path]::GetTempPath()) ('h2t-managed-defeat-' + [Guid]::NewGuid().ToString('N'))
$campaignRoot = Join-Path $stageRoot '.campaign/proof'
$previousDriver = $env:H2T_CAMPAIGN_DRIVER
$script:commands = @()
function Get-StageStore { $stageRoot }
function Get-StageView { $view }
function Get-ReadOnlyMode { $false }
function Get-ControlStatus {}
function Get-StageQueue { 'simulated' }
function Add-ControlCommand($Line, $Path) {
    if ($Path -cne 'simulated') { throw "Unexpected queue path $Path" }
    $script:commands += $Line
}
try {
    $null = [IO.Directory]::CreateDirectory($campaignRoot)
    @{ runId = $owner } | ConvertTo-Json | Set-Content -LiteralPath "$campaignRoot/owner.json"
    $defeat | ConvertTo-Json -Depth 4 | Set-Content -LiteralPath "$campaignRoot/player-defeat.json"
    $env:H2T_CAMPAIGN_DRIVER = ''
    $managed = @('env', 'proof', 'kill-player', $request)
    $accepted = $false
    try { $null = Invoke-StageAction $managed; $accepted = $true } catch {}
    if ($accepted -or $commands) { throw 'Unowned caller bypassed the managed driver' }
    $env:H2T_CAMPAIGN_DRIVER = $owner
    $response = Invoke-StageAction $managed
    $expected = "env kill-player $request 4 2 1000001"
    if ($response.message -cne "queued $expected" -or $commands.Count -ne 1 -or $commands[0] -cne $expected) {
        throw 'The managed request did not reuse the exact ordinary native command'
    }
    $view.players[1].actor = '1000011'
    $response = Invoke-StageAction $managed
    if ($response.cause -cne 'stale-player-defeat' -or $commands.Count -ne 1) {
        throw 'Changed original actor was not rejected before queue append'
    }
    $view.players[1].actor = '1000001'
    $view.campaign.world.generation = '5'
    $response = Invoke-StageAction $managed
    if ($response.cause -cne 'stale-player-defeat' -or $commands.Count -ne 1) {
        throw 'Changed original room was not rejected before queue append'
    }
} finally {
    $env:H2T_CAMPAIGN_DRIVER = $previousDriver
    [IO.File]::Delete("$campaignRoot/player-defeat.json")
    [IO.File]::Delete("$campaignRoot/owner.json")
    [IO.Directory]::Delete($campaignRoot)
    [IO.Directory]::Delete((Join-Path $stageRoot '.campaign'))
    [IO.Directory]::Delete($stageRoot)
}
Write-Output 'Managed dispatch keeps the original owner, command ID, generation and actor under the existing queue fence.'
