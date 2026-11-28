-- Inserted into the private RunLogic.lua for BoonReady and DoorReady.
local function startEmptyCombatStage(mapName)
  assert(GetConfigOptionValue({ Name = "AllowSaveLoad" }) == false,
    "H2T stage requires /AllowSaveLoad=false")
  assert(EncounterData.Empty and EncounterData.Empty.EncounterType == "NonCombat",
    "Missing retail Empty encounter")
  local run = StartNewRun(nil, {
    RoomName = mapName, StartingBiome = "F", Encounter = EncounterData.Empty,
    SkipChooseReward = true, RoomOverrides = { H2TStageEmptyRoom = true, NoReward = true },
  })
  -- The selection applies only to the initial room.
  run.ForceNextEncounterData = nil
end
