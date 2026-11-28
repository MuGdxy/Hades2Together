-- Inserted into the private RoomLogic.lua by prepare-stage.ps1.
local stageInitialized, initialHubEntry = false, false
local morosState = "__H2T_MOROS_STATE__"
local doraState = "__H2T_DORA_STATE__"

local function initializeStage()
  assert(GetConfigOptionValue({ Name = "AllowSaveLoad" }) == false,
    "H2T stage requires /AllowSaveLoad=false")
  assert(GameState == nil and CurrentRun == nil, "H2T stage requires an empty profile")
  assert(RoomData.Hub_Main == nil and HubRoomData.Hub_Main ~= nil and RoomData.F_Combat01 ~= nil,
    "H2T stage requires the retail hub and run definitions")

  -- StartNewGame constructs the fresh run and hero from a RoomData entry.
  -- The engine is loading Hub_Main. F_Combat01 is only the run's data template.
  StartNewGame("F_Combat01")
  if doraState ~= "none" then
    GameState.TextLinesRecord.DoraFirstMeeting = true
    if doraState ~= "Ineligible" then GameState.UseRecord.NPC_Dora_01 = 1 end
  end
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
    and ordinaryEntry.GameStateRequirements == nil, "Missing retail ordinary Hub_Main entry")
  initialHubEntry = false
  RunEventsGeneric({ ordinaryEntry }, hub, triggerArgs)
end
