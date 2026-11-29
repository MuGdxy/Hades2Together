param(
    [Parameter(Mandatory)][string]$Out,
    [Parameter(Mandatory)][string]$JobDirectory,
    [Parameter(Mandatory)][string]$Preset,
    [string]$Variant
)
$ErrorActionPreference = 'Stop'
try {
    $options = @{
        Out = $Out
        GameRoot = $env:H2T_STAGE_GAME_ROOT
        PlayerLoader = $env:H2T_STAGE_PLAYER_LOADER
        LoaderPlugins = $env:H2T_STAGE_LOADER_PLUGINS
    }
    if ($Preset -eq 'QuestUnlockMoros') { $options.MorosState = $Variant }
    if ($Preset -eq 'Hub_Main' -and $Variant -ceq 'Cauldron') { $options.Cauldron = $true }
    if ($Preset -eq 'F_Combat01') { $options.CombatState = $Variant }
    if ($Preset -eq 'DoraGift') { $options.DoraState = $Variant }
    if ($Preset -eq 'MysteryGarden') { $options.GardenState = $Variant }
    if ($Preset -in 'RoomBoundary', 'NightBoundary') { $options.BoundaryState = $Variant }
    if ($Preset -eq 'Guardian') { $options.Guardian = $Variant }
    $requestPath = Join-Path $JobDirectory 'preset.json'
    if ([IO.File]::Exists($requestPath)) {
        $request = [IO.File]::ReadAllText($requestPath) | ConvertFrom-Json -ErrorAction Stop
        if ($request.prerequisites) { $options.Prerequisite = [string[]]$request.prerequisites }
    }
    & "$PSScriptRoot/prepare-stage.ps1" $Preset @options | Out-Null
} catch {
    [IO.File]::WriteAllText((Join-Path $JobDirectory 'error.txt'), $_.Exception.Message)
    exit 1
}
