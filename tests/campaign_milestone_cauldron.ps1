param(
    [Parameter(Mandatory)][ValidateSet('surface_open','surface_cured','storm_stop','time_stop', IgnoreCase = $false)]
    [string]$Milestone,
    [Parameter(Mandatory)][ValidateScript({ $_ -cmatch '\A[a-z0-9][a-z0-9_-]{0,47}\z' })][string]$Id,
    [switch]$Prepare
)
$ErrorActionPreference = 'Stop'
$repo = Split-Path $PSScriptRoot
if (!$env:H2T_STAGE_ROOT -or !$env:H2T_STAGE_GAME_ROOT) {
    throw 'Set H2T_STAGE_ROOT and H2T_STAGE_GAME_ROOT for the isolated stage.'
}
$scripts = Join-Path $env:H2T_STAGE_GAME_ROOT 'Content/Scripts'
$test = Join-Path $PSScriptRoot 'campaign_milestone_cauldron.lua'
if ($Prepare) {
    $prerequisites = @(& texlua $test $scripts $Milestone --prerequisites)
    if ($LASTEXITCODE) { throw 'Cannot read the installed recipe prerequisites.' }
    & "$repo/tools/h2t.ps1" stage prepare $Id Hub_Main -Prerequisite $prerequisites | Out-Null
    if ($LASTEXITCODE) { throw 'Stage prepare rejected the request.' }
    $deadline = (Get-Date).AddSeconds(30)
    do {
        $status = (& "$repo/tools/h2t.ps1" stage status $Id) | ConvertFrom-Json
        if ($LASTEXITCODE -or $status.state -ceq 'error') { throw "Stage prepare failed. $($status.error)" }
        if ($status.state -ceq 'staged') { break }
        Start-Sleep -Milliseconds 250
    } while ((Get-Date) -lt $deadline)
    if ($status.state -cne 'staged') { throw "Stage $Id did not become staged." }
}
& texlua $test $scripts $Milestone (Join-Path $env:H2T_STAGE_ROOT $Id)
exit $LASTEXITCODE
