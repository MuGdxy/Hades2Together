param([Parameter(Mandatory)][string]$Scratch)

$ErrorActionPreference = 'Stop'
. "$PSScriptRoot/../tools/stage-control.ps1"

# Publish the on-disk outcome between Get-StageView's initial file reads
# and its observation that the worker has exited.
function Get-OwnedStageProcess($Record, [string]$Exe) {
    switch ($Record.scenario) {
        'published' {
            [IO.File]::WriteAllText("$store/published/stage-name.txt", 'Guardian')
        }
        'failed' {
            [IO.File]::WriteAllText("$store/.prepare/failed/error.txt", 'Worker reported a packaging error.')
        }
        'queued' { return @{ HasExited = $false } }
    }
}

$store = Join-Path $Scratch ('stage-preparation-' + [Guid]::NewGuid().ToString('N'))
$outcomes = @{
    published = @{ state = 'staged' }
    failed = @{ state = 'error'; error = 'Worker reported a packaging error.' }
    exited = @{ state = 'error'; error = 'The preparation worker exited before publishing the package.' }
    queued = @{ state = 'queued' }
}
foreach ($scenario in 'published', 'failed', 'exited', 'queued') {
    $job = [IO.Directory]::CreateDirectory("$store/.prepare/$scenario").FullName
    [IO.File]::WriteAllText("$job/preset.json", '{"preset":"Guardian","variant":"Cerberus"}')
    [IO.File]::WriteAllText("$job/process.json", (@{ scenario = $scenario } | ConvertTo-Json -Compress))
}
$package = [IO.Directory]::CreateDirectory("$store/published/profile/Hades2Together").Parent.Parent.FullName
Copy-Item -LiteralPath "$PSScriptRoot/../tools/stages/stage.ps1" -Destination $package
[IO.File]::WriteAllText("$package/moros-state.txt", 'none')
[IO.File]::WriteAllText("$package/combat-state.txt", 'none')
[IO.File]::WriteAllText("$package/guardian-state.txt", 'Cerberus')
[IO.File]::WriteAllText("$package/stage-map.txt", 'H_Boss01')

foreach ($scenario in 'published', 'failed', 'exited', 'queued') {
    $view = Get-StageView $store $scenario
    $expected = $outcomes[$scenario]
    if ($view.state -cne $expected.state -or $view.error -cne $expected.error -or $view.variant -cne 'Cerberus') {
        throw "$scenario returned $($view.state) [$($view.error)], expected $($expected.state) [$($expected.error)]"
    }
    Write-Output "$scenario returned $($view.state) [$($view.error)]"
}
