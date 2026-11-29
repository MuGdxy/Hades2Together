local function startSpearStage(mapName)
  assert(mapName == "I_PostBoss01" and GetConfigOptionValue({ Name = "AllowSaveLoad" }) == false)
  assert((GameState.UseRecord.HadesSpear01 or 0) == 0 and (GameState.Resources.HadesSpearPoints or 0) == 0)
  local run = StartNewRun(nil, { RoomName = mapName, StartingBiome = "I", Encounter = EncounterData.Empty,
    SkipChooseReward = true, RunOverrides = { EnteredBiomes = 1, BiomeVisitOrder = { "I" } } })
  run.ForceNextEncounterData = nil
end
