-- Inserted into the private RunLogic.lua for the Guardian preset.
local function startGuardianStage(mapName)
  assert(GetConfigOptionValue({ Name = "AllowSaveLoad" }) == false,
    "Guardian stage requires /AllowSaveLoad=false")
  local name, encounterName = "__H2T_GUARDIAN__", "__H2T_ENCOUNTER__"
  local roomData, encounterData = RoomData[mapName], EncounterData[encounterName]
  assert(encounterData and encounterData.Name == encounterName and encounterData.EncounterType == "Boss",
    "Missing retail Guardian encounter")
  local legal
  for _, candidate in ipairs(roomData and roomData.LegalEncounters or {}) do
    if candidate == encounterName then legal = true end
  end
  assert(legal, "Guardian encounter is absent from the retail room")
  local run = StartNewRun(nil, {
    RoomName = mapName, StartingBiome = mapName:sub(1, 1), Encounter = encounterData,
    StartingRoomOverrides = { H2TGuardianVariant = name },
  })
  run.ForceNextEncounterData = nil
end
