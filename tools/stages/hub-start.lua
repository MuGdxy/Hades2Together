-- Inserted into the private RoomLogic.lua by prepare-stage.ps1.
local stageInitialized, initialHubEntry = false, false
local morosState = "__H2T_MOROS_STATE__"
local doraState = "__H2T_DORA_STATE__"
local gardenState = "__H2T_GARDEN_STATE__"
local stageMap = "__H2T_MAP__"
local boundary = "__H2T_BOUNDARY__"

local function initializeGarden()
  local seedName, plotId = "SeedMystery", GardenData.PlotOrder[1]
  local seed = assert(GardenData.Seeds[seedName])
  local weighted = {}
  for _, option in pairs(seed.RandomOutcomes) do
    -- Seeded profiles know the native seed finds that unlock this crop pool.
    if option.BonusSeedName then
      GameState.LifetimeResourcesGained[option.BonusSeedName] = 1
    end
  end
  for key, option in pairs(seed.RandomOutcomes) do
    if not option.GameStateRequirements or IsGameStateEligible(option, option.GameStateRequirements) then
      weighted[key] = option.Weight or 1
    end
  end
  for _, upgrade in ipairs({ "WorldUpgradeGarden", "WorldUpgradeGardenT2", "WorldUpgradeGardenT3",
      "WorldUpgradeGardenMultiPlant", "WorldUpgradeGardenHarvestAll", "WorldUpgradeHarvestUpgrade" }) do
    assert(WorldUpgradeData[upgrade], "Missing retail garden upgrade")
    GameState.WorldUpgrades[upgrade] = true
    GameState.WorldUpgradesAdded[upgrade] = true
  end
  GameState.Resources[seedName] = 2
  GameState.LifetimeResourcesGained[seedName] = 3 -- Two in hand and one already planted.
  GameState.LifetimeResourcesSpent[seedName] = 1
  GameState.GardenLastSeedPlanted = seedName
  local key = GetRandomValueFromWeightedList(weighted)
  local resource = GetFirstKey(seed.RandomOutcomes[key].AddResources)
  local ready = gardenState == "Harvestable"
  local growTime = RandomInt(seed.GrowTimeMin, seed.GrowTimeMax)
  GameState.GardenPlots[plotId] = {
    SeedName = seedName, OutcomeKey = key, TimesUsed = 1, ReadyForHarvest = ready,
    StartingGrowTime = growTime, GrowTimeRemaining = ready and 0 or growTime,
    ResourceIconPath = ResourceData[resource].IconPath,
  }
  GameState.Hades2TogetherGardenFixture = { plot = plotId, serial = 1 }
end

local function initializeStage()
  assert(GetConfigOptionValue({ Name = "AllowSaveLoad" }) == false,
    "H2T stage requires /AllowSaveLoad=false")
  assert(GameState == nil and CurrentRun == nil, "H2T stage requires an empty profile")
  assert(RoomData[stageMap] == nil and HubRoomData[stageMap] ~= nil and RoomData.F_Combat01 ~= nil,
    "H2T stage requires the retail hub and run definitions")

  -- StartNewGame constructs the fresh run and hero from a RoomData entry.
  -- The engine is loading Hub_Main. F_Combat01 is only the run's data template.
  StartNewGame("F_Combat01")
  if __H2T_CAULDRON__ then
    -- The installed cauldron locks on a first arrival with no previous run.
    -- Keep one initialized, uncleared history entry as the stage prerequisite.
    local previous = ShallowCopyTable(CurrentRun)
    previous.CurrentRoom = nil
    previous = DeepCopyTable(previous)
    previous.RunResult = GetRunResult(previous)
    previous.EndingRoomName = "F_Combat01"
    StripRunForSave(previous, 0)
    table.insert(GameState.RunHistory, previous)
    assert(GetCompletedRuns() == 1)
  end
  if boundary == "Returned" then CurrentRun.Hero.IsDead = true end
  if doraState ~= "none" then
    GameState.TextLinesRecord.DoraFirstMeeting = true
    if doraState ~= "Ineligible" then GameState.UseRecord.NPC_Dora_01 = 1 end
  end
  if gardenState ~= "none" then initializeGarden() end
  if morosState ~= "none" then
    GameState.TextLinesRecord.MorosGrantsQuestLog = true
    GameState.WorldUpgrades.WorldUpgradeQuestLog = true
    GameState.WorldUpgradesAdded.WorldUpgradeQuestLog = true
    if morosState == "Ready" then GameState.TextLinesRecord.MorosFirstMeeting = true end
  end
  stageInitialized, initialHubEntry = true, true
end

local function enterStageHub(hub, triggerArgs)
  local events = hub.OnLoadEvents
  local ordinaryEntry = events and events[#events]
  assert(ordinaryEntry and ordinaryEntry.FunctionName == "DeathAreaRoomTransition"
    and ordinaryEntry.GameStateRequirements == nil, "Missing retail ordinary hub entry")
  initialHubEntry = false
  RunEventsGeneric({ ordinaryEntry }, hub, triggerArgs)
end
