[CmdletBinding()]
param(
    [Parameter(Mandatory, Position = 0)][ValidateSet('Hub_Main', 'QuestUnlockMoros', 'DoraGift', 'MysteryGarden', 'F_Combat01', 'RoomBoundary', 'NightBoundary', 'Campaign', 'Guardian', 'EndingCredits', 'HadesSpear')][string]$Stage,
    [Parameter(Mandatory)][string]$Out,
    [Parameter(Mandatory)][string]$GameRoot,
    [Parameter(Mandatory)][string]$PlayerLoader,
    [Parameter(Mandatory)][string]$LoaderPlugins,
    [ValidateSet('Ready', 'Unmet')][string]$MorosState = 'Ready',
    [ValidateSet('Seeded', 'Harvestable')][string]$GardenState = 'Seeded',
    [ValidateSet('Combat', 'DoorReady', 'BoonReady')][string]$CombatState = 'Combat',
    [ValidateSet('Affordable', 'Unaffordable', 'Ineligible')][string]$DoraState = 'Affordable',
    [ValidateSet('HandoffBefore', 'HandoffAfter', 'HandoffGuestDown', 'HandoffPrimaryDown', 'DepartureReady', 'Departed', 'Returned')][string]$BoundaryState,
    [string]$Guardian,
    [switch]$Cauldron,
    [string[]]$Prerequisite
)
$ErrorActionPreference = 'Stop'
$Stage = switch ($Stage) {
    'Hub_Main' { 'Hub_Main' }
    'QuestUnlockMoros' { 'QuestUnlockMoros' }
    'MysteryGarden' { 'MysteryGarden' }
    'F_Combat01' { 'F_Combat01' }
    'DoraGift' { 'DoraGift' }
    'RoomBoundary' { 'RoomBoundary' }
    'NightBoundary' { 'NightBoundary' }
    'Campaign' { 'Campaign' }
    'Guardian' { 'Guardian' }
    'EndingCredits' { 'EndingCredits' }
    'HadesSpear' { 'HadesSpear' }
}
if ($Stage -eq 'Guardian') {
    $guardianPresets = Import-PowerShellDataFile "$PSScriptRoot/stages/guardian-presets.psd1"
    if (!$Guardian) { $Guardian = 'Hecate' }
    if ($Guardian -cnotin $guardianPresets.Keys) { throw 'Choose a normal Guardian variant.' }
    $guardianPreset = $guardianPresets[$Guardian]
} elseif ($PSBoundParameters.ContainsKey('Guardian')) { throw '-Guardian applies to Guardian.' }
if ($Cauldron -and $Stage -ne 'Hub_Main') { throw '-Cauldron applies to the Hub_Main stage.' }
if ($Stage -ne 'DoraGift' -and $PSBoundParameters.ContainsKey('DoraState')) {
    throw '-DoraState applies to DoraGift.'
}
$selectedDoraState = if ($Stage -ne 'DoraGift') { 'none' } else {
    switch ($DoraState) {
        'Affordable' { 'Affordable' }
        'Unaffordable' { 'Unaffordable' }
        'Ineligible' { 'Ineligible' }
    }
}
if ($Stage -ne 'QuestUnlockMoros' -and $PSBoundParameters.ContainsKey('MorosState')) {
    throw '-MorosState applies to QuestUnlockMoros.'
}
$selectedMorosState = if ($Stage -ne 'QuestUnlockMoros') { 'none' } elseif ($MorosState -eq 'Unmet') { 'Unmet' } else { 'Ready' }
if ($Stage -ne 'MysteryGarden' -and $PSBoundParameters.ContainsKey('GardenState')) {
    throw '-GardenState applies to MysteryGarden.'
}
$selectedGardenState = if ($Stage -ne 'MysteryGarden') { 'none' } elseif ($GardenState -eq 'Harvestable') { 'Harvestable' } else { 'Seeded' }
if ($Stage -ne 'F_Combat01' -and $PSBoundParameters.ContainsKey('CombatState')) {
    throw '-CombatState applies to F_Combat01.'
}
$selectedCombatState = if ($Stage -ne 'F_Combat01') { 'none' } else {
    switch ($CombatState) {
        'Combat' { 'Combat' }
        'DoorReady' { 'DoorReady' }
        'BoonReady' { 'BoonReady' }
    }
}
$boundaryMaps = [ordered]@{
    HandoffBefore = 'F_Combat01'; HandoffAfter = 'F_Combat02'
    HandoffGuestDown = 'F_Combat01'; HandoffPrimaryDown = 'F_Combat01'
    DepartureReady = 'Hub_PreRun'; Departed = 'F_Opening01'; Returned = 'Hub_Main'
}
$boundaryStates = @{
    RoomBoundary = @('HandoffBefore', 'HandoffAfter', 'HandoffGuestDown', 'HandoffPrimaryDown')
    NightBoundary = @('DepartureReady', 'Departed', 'Returned')
}
if ($boundaryStates.ContainsKey($Stage)) {
    if (!$BoundaryState) { $BoundaryState = $boundaryStates[$Stage][0] }
    if ($BoundaryState -notin $boundaryStates[$Stage]) { throw 'Choose a boundary state for this stage preset.' }
    $BoundaryState = $boundaryStates[$Stage] | Where-Object { $_ -eq $BoundaryState }
} elseif ($BoundaryState) { throw '-BoundaryState applies to RoomBoundary or NightBoundary.' }
$map = if ($BoundaryState) { $boundaryMaps[$BoundaryState] }
    elseif ($guardianPreset) { $guardianPreset.Map }
    elseif ($Stage -eq 'EndingCredits') { 'I_DeathAreaRestored' }
    elseif ($Stage -eq 'HadesSpear') { 'I_PostBoss01' }
    elseif ($Stage -eq 'Campaign') { 'F_Opening01' }
    elseif ($Stage -eq 'F_Combat01') { 'F_Combat01' } else { 'Hub_Main' }
$hubMap = $map -in 'Hub_Main', 'Hub_PreRun'
$emptyCombat = $selectedCombatState -in 'DoorReady', 'BoonReady' -or ($BoundaryState -and !$hubMap)
if ($Prerequisite -and $Stage -eq 'Campaign') {
    throw '-Prerequisite requires an independent stage; Campaign keeps its stock starting profile.'
}
if ($Stage -eq 'EndingCredits' -and ($Prerequisite -cmatch '^dialogue:(SeleneTrueEnding01|TrueEndingFinale01)$')) {
    throw 'The tested farewell and finale must be unplayed in EndingCredits.'
}
if ($Stage -eq 'HadesSpear' -and ($Prerequisite -cmatch '^(uses:(DreamBed01|HadesSpear01)|resource:HadesSpearPoints)=[1-9]')) {
    throw 'The tested bed, spear use and spear reward must start at zero.'
}
$prerequisites = @(foreach ($entry in $Prerequisite) {
    if ($entry -cmatch '\A(resource|uses|enemy-kills|npc-conversations):([A-Za-z][A-Za-z0-9_]{0,95})=(0|[1-9][0-9]{0,9})\z' -and
        [long]$Matches[3] -le 2147483647) {
        @{ Kind = $Matches[1]; Key = $Matches[2]; Value = [int]$Matches[3] }
    } elseif ($entry -cmatch '\A(dialogue|world-upgrade):([A-Za-z][A-Za-z0-9_]{0,95})\z') {
        @{ Kind = $Matches[1]; Key = $Matches[2]; Value = $true }
    } else {
        throw "Invalid -Prerequisite '$entry'. Use resource|uses|enemy-kills|npc-conversations:ID=COUNT or dialogue|world-upgrade:ID."
    }
})
$seenPrerequisites = [Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
foreach ($entry in $prerequisites) {
    if (!$seenPrerequisites.Add("$($entry.Kind):$($entry.Key)")) {
        throw "Duplicate -Prerequisite: $($entry.Kind):$($entry.Key)."
    }
}
$game = (Resolve-Path -LiteralPath $GameRoot).Path.TrimEnd('\')
$loader = (Resolve-Path -LiteralPath $PlayerLoader).Path
$dependencies = (Resolve-Path -LiteralPath $LoaderPlugins).Path
$repo = Split-Path $PSScriptRoot -Parent
$outPath = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($Out)
if (Test-Path -LiteralPath $outPath) { throw 'Use a fresh output directory.' }
# Require an existing physical parent so no ancestor redirect can route output
# into the installation. The installed source paths below are read-only inputs.
$parent = Get-Item -LiteralPath (Split-Path $outPath -Parent)
for ($directory = $parent; $directory; $directory = $directory.Parent) {
    if ($directory.Attributes -band [IO.FileAttributes]::ReparsePoint) {
        throw "Stage output must have a physical parent: $($directory.FullName)"
    }
}
if ($outPath.StartsWith("$game\", [StringComparison]::OrdinalIgnoreCase)) {
    throw 'Place the stage outside the installed game directory.'
}
if ((Get-FileHash -LiteralPath $loader).Hash -ne 'F59A2C62CAD30B1E76BE7E8DE39ED83376C9792942D6CA707DFE60AD895339F5') {
    throw 'Expected the four-seat party loader documented in docs/four-player-run.md.'
}
$requiredMaps = @($map)
if ($Stage -eq 'EndingCredits') { $requiredMaps += 'EndCredits01', 'Hub_Main' }
if ($Stage -eq 'RoomBoundary' -and $map -eq 'F_Combat01') { $requiredMaps += 'F_Combat02' }
$requiredPaths = @("$game/Ship/Hades2.exe")
foreach ($name in $requiredMaps) {
    $requiredPaths += "$game/Content/Maps/$name.map_text", "$game/Content/Maps/bin/$name.thing_bin"
}
foreach ($path in $requiredPaths) {
    if (!(Test-Path -LiteralPath $path -PathType Leaf)) { throw "Missing retail file: $path" }
}
$packages = 'Hell2Modding-GLOBAL', 'LuaENVY-ENVY'
foreach ($name in $packages) {
    if (!(Test-Path -LiteralPath "$dependencies/$name" -PathType Container)) { throw "Missing loader package: $name" }
}

function Replace-Once([string]$Text, [string]$Pattern, [string]$Replacement, [string]$Label) {
    $anchor = [regex]$Pattern
    if ($anchor.Matches($Text).Count -ne 1) { throw "Unsupported source layout: $Label" }
    return $anchor.Replace($Text, $Replacement, 1)
}

if ($prerequisites.Count) {
    $rows = foreach ($entry in $prerequisites) {
        $value = if ($entry.Value -is [bool]) { 'true' } else { $entry.Value.ToString([Globalization.CultureInfo]::InvariantCulture) }
        '    {{ kind = "{0}", key = "{1}", requested = {2} }},' -f $entry.Kind, $entry.Key, $value
    }
    $prerequisiteLua = [IO.File]::ReadAllText("$PSScriptRoot/stages/stage-prerequisites.lua").
        Replace('__H2T_PREREQUISITES__', ($rows -join "`n"))
}
if ($hubMap -or $emptyCombat) {
    $roomLogic = [IO.File]::ReadAllText("$game/Content/Scripts/RoomLogic.lua")
}
if ($hubMap) {
    $hubBootstrap = [IO.File]::ReadAllText("$PSScriptRoot/stages/hub-start.lua").
        Replace('__H2T_MOROS_STATE__', $selectedMorosState).
        Replace('__H2T_DORA_STATE__', $selectedDoraState).
        Replace('__H2T_GARDEN_STATE__', $selectedGardenState).
        Replace('__H2T_CAULDRON__', $Cauldron.IsPresent.ToString().ToLowerInvariant()).
        Replace('__H2T_MAP__', $map).Replace('__H2T_BOUNDARY__', $BoundaryState)
    if ($prerequisites.Count) {
        $hubBootstrap = Replace-Once $hubBootstrap '(?m)^  stageInitialized, initialHubEntry = true, true' (
            "  applyStagePrerequisites()`n" + '$0'
        ) 'hub prerequisite entry'
        $hubBootstrap = $prerequisiteLua + "`n" + $hubBootstrap
    }
    $roomLogic = Replace-Once $roomLogic '(?m)^OnPreThingCreation\b' (
        $hubBootstrap + "`nOnPreThingCreation"
    ) 'RoomLogic pre-creation callback'
    $roomLogic = Replace-Once $roomLogic '(\t\tlocal roomData = RoomData\[mapName\]\r?\n\t\t)if GameState == nil then' (
        ('$1if mapName == "' + $map + '" and not stageInitialized then') +
        "`n`t`t`tinitializeStage()`n`t`t`treturn`n`t`tend`n`t`t" + 'if GameState == nil then'
    ) 'RoomLogic cold initialization'
    $roomLogic = Replace-Once $roomLogic '(\t\tif hubRoomData ~= nil then\r?\n\t\t\t)if hubRoomData.OnLoadEvents ~= nil then' (
        ('$1if initialHubEntry and mapName == "' + $map + '" then') +
        "`n`t`t`t`t" + 'enterStageHub(hubRoomData, triggerArgs)' +
        "`n`t`t`t" + 'elseif hubRoomData.OnLoadEvents ~= nil then'
    ) 'RoomLogic stock hub dispatch'
}
if ($emptyCombat) {
    $runLogic = [IO.File]::ReadAllText("$game/Content/Scripts/RunLogic.lua")
    $runLogic = Replace-Once $runLogic '(?m)^function StartNewGame\b' (
        [IO.File]::ReadAllText("$PSScriptRoot/stages/combat-start.lua") + "`nfunction StartNewGame"
    ) 'RunLogic new game function'
    $runLogic = Replace-Once $runLogic '(?m)^(\t\t)StartNewRun\( nil, \{ RoomName = mapName, StartingBiome = "F" \} \)(?=\r?$)' (
        ('$1if mapName == "' + $map + '" then') +
        "`n`t`t`tstartEmptyCombatStage(mapName)`n`t`telse`n`t`t`t" +
        'StartNewRun( nil, { RoomName = mapName, StartingBiome = "F" } )' + "`n`t`tend"
    ) 'RunLogic initial run creation'
    $roomLogic = Replace-Once $roomLogic '(?m)^\tif currentRoom\.Encounters ~= nil then\r?\n(\t\tfor i, encounter in ipairs\(currentRoom\.Encounters\) do)' (
        "`t" + 'if currentRoom.H2TStageEmptyRoom then' +
        "`n`t`t" + 'CheckInspectPoints( currentRun, roomData )' +
        "`n`t" + 'elseif currentRoom.Encounters ~= nil then' + "`n" + '$1'
    ) 'RoomLogic initial encounter start'
}
if ($guardianPreset -or $Stage -in 'EndingCredits', 'HadesSpear') {
    $runLogic = [IO.File]::ReadAllText("$game/Content/Scripts/RunLogic.lua")
    if ($guardianPreset) {
        $bootstrap = [IO.File]::ReadAllText("$PSScriptRoot/stages/guardian-start.lua").
            Replace('__H2T_GUARDIAN__', $Guardian).Replace('__H2T_ENCOUNTER__', $guardianPreset.Encounter)
        $startFunction = 'startGuardianStage'
    } elseif ($Stage -eq 'HadesSpear') {
        $bootstrap = [IO.File]::ReadAllText("$PSScriptRoot/stages/spear-start.lua")
        $startFunction = 'startSpearStage'
    } else {
        $bootstrap = [IO.File]::ReadAllText("$PSScriptRoot/stages/credits-start.lua")
        $startFunction = 'startCreditsStage'
    }
    $runLogic = Replace-Once $runLogic '(?m)^function StartNewGame\b' (
        $bootstrap + "`nfunction StartNewGame"
    ) "$Stage new game function"
    $runLogic = Replace-Once $runLogic '(?m)^(\t\t)StartNewRun\( nil, \{ RoomName = mapName, StartingBiome = "F" \} \)(?=\r?$)' (
        ('$1if mapName == "' + $map + '" then') +
        "`n`t`t`t${startFunction}(mapName)`n`t`telse`n`t`t`t" +
        'StartNewRun( nil, { RoomName = mapName, StartingBiome = "F" } )' + "`n`t`tend"
    ) "$Stage initial run creation"
}
if ($prerequisites.Count -and !$hubMap) {
    if (!$runLogic) { $runLogic = [IO.File]::ReadAllText("$game/Content/Scripts/RunLogic.lua") }
    $runLogic = Replace-Once $runLogic '(?m)^function StartNewGame\b' (
        $prerequisiteLua + "`n" + '$0'
    ) 'RunLogic prerequisite helper'
    $runLogic = Replace-Once $runLogic '(?m)(^function StartNewGame\( mapName \)[\s\S]*?^\tGameStateInit\(\))' (
        '$1' + "`n`tapplyStagePrerequisites()"
    ) 'RunLogic fresh profile'
}
$menu = [IO.File]::ReadAllText("$repo/src/hack/menu.lua")
$stockActions = $Cauldron -or $Stage -in 'Campaign', 'Guardian', 'EndingCredits', 'HadesSpear'
if ($stockActions) {
    $verb = if ($Cauldron) { 'cauldron' } elseif ($Stage -eq 'Guardian') { 'guardian' } else { 'campaign' }
    $dispatch = if ($Stage -eq 'Campaign') { 'CampaignBoot.submit(Campaign, game, verb, words)' }
        else { 'Campaign.submit(game, verb, words)' }
    $bootWrite = if ($Stage -eq 'Campaign') { "    CampaignBoot.write(report, game)`n" } else { '' }
    $menu = Replace-Once $menu '(?m)^    return game:PrepareScene\(verb, words\)' (
        ('    if verb == "{0}" then return {1} end' -f $verb, $dispatch) + "`n" +
        ('    return nil, "{0}-action-required"' -f $verb)
    ) 'stock action command dispatch'
    $menu = Replace-Once $menu '(?m)^    report:close\(\)' (
        $bootWrite +
        '    Campaign.write(report, game)' + "`n" +
        '    StageReport.write(report, game)' + "`n    report:close()"
    ) 'stock action status publisher'
    $menu = @'
local Campaign = import("hack/campaign_actions.lua")
local StageReport = import("hack/stage_report.lua")
assert(type(Campaign.write) == "function" and type(Campaign.submit) == "function",
  "Campaign adapter must export write and submit")
'@ + "`n" + $menu
    if ($Stage -eq 'Campaign') { $menu = 'local CampaignBoot = import("hack/campaign_boot.lua")' + "`n" + $menu }
    $console = [IO.File]::ReadAllText("$repo/src/dev/console.lua")
    $consoleScope = @'
  if head == "env" and words[2] == "campaign" then
    if not Session.isAuthority(session) or not prepareScene then return "ERR env campaign requires local authority" end
    local request, reason = prepareScene(words[2], words)
    if not request then return "ERR env campaign reason=" .. tostring(reason) end
    return "OK env campaign accepted request=" .. request
  end
  if head ~= "status" and head ~= "players" then return "ERR campaign-action-required" end
$0
'@
    $console = Replace-Once $console '(?m)^  if head == "help" then' ($consoleScope.Replace('campaign', $verb)) 'stock action queue scope'
} else {
    $menu = Replace-Once $menu '(?m)^  -- A retained pre-seat-snapshot script' (
        '  Boundary.reserve(game)' + "`n" + '$0'
    ) 'isolated stage seat reservations'
    $menu = Replace-Once $menu '(?m)^    return game:KillAll\(\)' (
        '    return nil, "map-generation-required"'
    ) 'isolated kill-all fence'
    $menu = Replace-Once $menu '(?m)^    return game:PrepareScene\(verb, words\)' (
        '    if verb == "handoff" or verb == "kill-all" then return Boundary.submit(game, verb, words) end' + "`n" + '$0'
    ) 'isolated boundary command dispatch'
    $menu = Replace-Once $menu '(?m)^  Menu\.publish\(control, game, "polling"\)' (
        '  Boundary.update(game)' + "`n" + '  HubRewardFixtures.update(game)' + "`n" + '$0'
    ) 'isolated hub reward fixture update'
    $menu = Replace-Once $menu '(?m)^    report:close\(\)' (
        '    local doraReady = HubRewardFixtures.write(report, game)' + "`n" +
        '    StageReport.write(report, game, doraReady)' + "`n    report:close()"
    ) 'authority status publisher'
    $menu = 'local StageReport = import("hack/stage_report.lua")' + "`n" + $menu
    $menu = 'local HubRewardFixtures = import("hack/hub_reward_fixtures.lua")' + "`n" + $menu
    $menu = 'local Boundary = import("hack/boundary_fixture.lua")' + "`n" + $menu
}
$killPlayer = $Stage -in 'F_Combat01', 'RoomBoundary', 'NightBoundary', 'Campaign', 'Guardian'
if ($killPlayer) {
    $menu = Replace-Once $menu '(?m)^  end, function\(verb, words\)' (
        '$0' + "`n" + '    if verb == "kill-player" then return PlayerDefeat.submit(game, words) end'
    ) 'player defeat dispatch'
    $menu = Replace-Once $menu '(?m)^    StageReport\.write\(' (
        '    PlayerDefeat.write(report, game)' + "`n" + '$0'
    ) 'player defeat receipt'
    $menu = 'local PlayerDefeat = import("hack/player_defeat.lua")' + "`n" + $menu
    if ($Stage -notin 'Campaign', 'Guardian') {
        $console = [IO.File]::ReadAllText("$repo/src/dev/console.lua")
    }
    $console = Replace-Once $console '(?m)^  local session = console\.session\r?$' @'
$0
  if head == "env" and words[2] == "kill-player" then
    if not Session.isAuthority(session) or not prepareScene then return "ERR env kill-player requires local authority" end
    local request, reason = prepareScene(words[2], words)
    if not request then return "ERR env kill-player request=" .. tostring(words[3]) .. " reason=" .. tostring(reason) end
    return "OK env kill-player accepted request=" .. request
  end
'@ 'player defeat console scope'
}
$report = [IO.File]::ReadAllText("$PSScriptRoot/stages/stage-report.lua").
    Replace('__H2T_STAGE__', $Stage).Replace('__H2T_MOROS_STATE__', $selectedMorosState).
    Replace('__H2T_COMBAT_STATE__', $selectedCombatState).Replace('__H2T_GARDEN_STATE__', $selectedGardenState)

$root = (New-Item -ItemType Directory -Path $outPath).FullName
$ship = (New-Item -ItemType Directory "$root/Ship").FullName
$content = (New-Item -ItemType Directory "$root/Content").FullName
$plugins = (New-Item -ItemType Directory "$ship/ReturnOfModding/plugins" -Force).FullName
Get-ChildItem -LiteralPath "$game/Ship" -File | Copy-Item -Destination $ship
Copy-Item -LiteralPath $loader -Destination "$ship/d3d12.dll" -Force
foreach ($name in $packages) {
    Copy-Item -LiteralPath "$dependencies/$name" -Destination $plugins -Recurse
}
$guiConfig = Join-Path (Split-Path $dependencies -Parent) 'config/Hell2Modding-Hell2Modding-GUI.cfg'
if (Test-Path -LiteralPath $guiConfig -PathType Leaf) {
    $configDir = (New-Item -ItemType Directory "$ship/ReturnOfModding/config").FullName
    Copy-Item -LiteralPath $guiConfig -Destination $configDir
}
foreach ($item in Get-ChildItem -LiteralPath "$game/Content") {
    if ($item.Name -eq 'Scripts') {
        # Copy script files into a physical directory, even if the source uses
        # redirects. The bootstrap writes only files in this new directory.
        $scripts = (New-Item -ItemType Directory "$content/Scripts").FullName
        Get-ChildItem -LiteralPath $item.FullName -File | Copy-Item -Destination $scripts
    } elseif ($item.PSIsContainer) {
        $null = New-Item -ItemType Junction -Path "$content/$($item.Name)" -Target $item.FullName
    } else {
        Copy-Item -LiteralPath $item.FullName -Destination $content
    }
}
if ($hubMap -or $emptyCombat) { [IO.File]::WriteAllText("$content/Scripts/RoomLogic.lua", $roomLogic) }
if ($emptyCombat -or $guardianPreset -or $Stage -in 'EndingCredits', 'HadesSpear' -or ($prerequisites.Count -and !$hubMap)) {
    [IO.File]::WriteAllText("$content/Scripts/RunLogic.lua", $runLogic)
}
$plugin = "$plugins/MuGdxy-Hades2Together"
Copy-Item -LiteralPath "$repo/src" -Destination $plugin -Recurse
[IO.File]::WriteAllText("$plugin/hack/menu.lua", $menu)
[IO.File]::WriteAllText("$plugin/hack/stage_report.lua", $report)
if ($killPlayer) {
    Copy-Item -LiteralPath "$PSScriptRoot/stages/player-defeat.lua" -Destination "$plugin/hack/player_defeat.lua"
}
if ($console) {
    [IO.File]::WriteAllText("$plugin/dev/console.lua", $console)
}
if ($stockActions) {
    if ($Stage -eq 'Campaign') {
        Copy-Item -LiteralPath "$PSScriptRoot/stages/campaign-boot.lua" -Destination "$plugin/hack/campaign_boot.lua"
    }
    # D029: the campaign and Guardian authority is stage-only and never ships in src/.
    Copy-Item -LiteralPath "$PSScriptRoot/stages/campaign-authority.lua" -Destination "$plugin/hack/campaign_authority.lua"
    Copy-Item -LiteralPath "$PSScriptRoot/stages/guardian-scope.lua" -Destination "$plugin/hack/guardian_scope.lua"
    $adapter = "$PSScriptRoot/stages/campaign-actions.lua"
    if (Test-Path -LiteralPath $adapter -PathType Leaf) {
        Copy-Item -LiteralPath $adapter -Destination "$plugin/hack/campaign_actions.lua"
    } else {
        [IO.File]::WriteAllText("$plugin/hack/campaign_actions.lua", @'
return {
  write = function() end,
  submit = function() return nil, "campaign-adapter-unavailable" end,
}
'@)
    }
} else {
    Copy-Item -LiteralPath "$PSScriptRoot/stages/hub-reward-fixtures.lua" -Destination "$plugin/hack/hub_reward_fixtures.lua"
    Copy-Item -LiteralPath "$PSScriptRoot/stages/boundary-fixture.lua" -Destination "$plugin/hack/boundary_fixture.lua"
}
$defaults = [IO.File]::ReadAllText("$repo/src/config.lua")
$config = "local config = (function()`n$defaults`nend)()`nconfig.playerPort = 27780`nconfig.maxPlayers = 4"
$authorityConfig = @"
$config
config.role = "serve"
config.bindAddress = "127.0.0.1"
config.observerSnapshots = false
config.cliSnapshots = false
config.stageName = "$Stage"
config.stageMap = "$map"
config.stageCombatState = "$selectedCombatState"
config.stageDoraState = "$selectedDoraState"
config.stageGardenState = "$selectedGardenState"
config.stagePlayerSeats = { PlayerA = 1, PlayerB = 2, PlayerC = 3, PlayerD = 4 }
$(if ($BoundaryState) { "config.stageBoundary = `"$BoundaryState`"" })
$(if ($Stage -eq 'Campaign') { "config.stageWorldId = `"$([Guid]::NewGuid().ToString('N'))`"" })
$(if ($guardianPreset) { "config.stageGuardian = { name = `"$Guardian`", encounter = `"$($guardianPreset.Encounter)`" }" })
$(if ($Cauldron) { 'config.stageCauldron = true' })
$(if ($killPlayer) { 'config.stageKillPlayer = true' })
$(if ($stockActions) { 'config.stageCampaignAuthority = true' })
return config
"@
[IO.File]::WriteAllText("$plugin/config.lua", $authorityConfig)
foreach ($letter in 'A', 'B', 'C', 'D') {
    $player = (New-Item -ItemType Directory "$root/players/$letter" -Force).FullName
    $client = "$player/MuGdxy-Hades2Together"
    Copy-Item -LiteralPath "$repo/src" -Destination $client -Recurse
    # Use the ordinary party CLI and its normal TCP play configuration.
    Copy-Item -LiteralPath "$PSScriptRoot/party/player.ps1", "$PSScriptRoot/party/player.lua" -Destination $player
    [IO.File]::WriteAllText("$client/config.lua",
        "$config`nconfig.role = `"play`"`nconfig.playerName = `"Player$letter`"`nconfig.serverAddress = `"127.0.0.1`"`nreturn config`n")
}
$null = New-Item -ItemType Directory "$root/profile/Hades2Together" -Force
Copy-Item -LiteralPath "$PSScriptRoot/stages/stage.ps1" -Destination $root
[IO.File]::WriteAllText("$root/moros-state.txt", $selectedMorosState)
[IO.File]::WriteAllText("$root/combat-state.txt", $selectedCombatState)
if ($Stage -eq 'DoraGift') { [IO.File]::WriteAllText("$root/dora-state.txt", $selectedDoraState) }
[IO.File]::WriteAllText("$root/garden-state.txt", $selectedGardenState)
if ($Cauldron) { [IO.File]::WriteAllText("$root/hub-state.txt", 'Cauldron') }
if ($BoundaryState) {
    [IO.File]::WriteAllText("$root/boundary-state.txt", $BoundaryState)
}
if ($guardianPreset) {
    [IO.File]::WriteAllText("$root/guardian-state.txt", $Guardian)
}
if ($BoundaryState -or $guardianPreset) {
    [IO.File]::WriteAllText("$root/stage-map.txt", $map)
}
[IO.File]::WriteAllText("$root/stage-name.txt", $Stage)
$prepared = [ordered]@{
    Stage = $Stage
    MorosState = $selectedMorosState
    CombatState = $selectedCombatState
    DoraState = $selectedDoraState
    GardenState = $selectedGardenState
    BoundaryState = $BoundaryState
    State = 'staged'
    Scene = 'native-authority-package'
    Root = $root
    Endpoint = '127.0.0.1:27780'
    StageCommand = "$root/stage.ps1"
}
if ($guardianPreset) { $prepared.Guardian = $Guardian }
if ($prerequisites.Count) { $prepared.Prerequisites = $prerequisites }
[pscustomobject]$prepared
