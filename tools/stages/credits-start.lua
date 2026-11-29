-- Start immediately before Selene's farewell in a disposable restored House.
local function startCreditsStage(mapName)
  assert(GetConfigOptionValue({ Name = "AllowSaveLoad" }) == false and mapName == "I_DeathAreaRestored")
  local story = assert(EncounterData.Story_DeathAreaRestored)
  local farewell = assert(EnemyData.NPC_Selene_01.InteractTextLineSets.SeleneTrueEnding01)
  assert(farewell.EndVoiceLines[#farewell.EndVoiceLines].PostLineFunctionName == "DeathAreaRestoredToCreditsPresentation")
  assert(not GameState.ReachedTrueEnding and not GameState.TextLinesRecord.TrueEndingFinale01)

  local earlier = {}
  for _, key in ipairs({ "TrueEnding01", "TrueEnding02", "ZagreusTrueEnding01", "CerberusTrueEnding01",
      "PersephoneTrueEnding01", "AchillesTrueEnding01", "HadesTrueEnding01" }) do
    GameState.TextLinesRecord[key], earlier[key] = true, true
  end
  -- Retain the original room setup (including voicebanks and the entrance actors).
  -- Replace the earlier reunion sequence in this starting room with its farewell setup.
  local entry = DeepCopyTable(story)
  entry.Name = "H2TCreditsFarewell"
  entry.UnthreadedEvents = {
    { FunctionName = "ActivatePrePlaced", Args = {
      -- DeathAreaRestorationPresentation activates Selene and Nyx before
      -- checking the farewell. The stock selector requires her partner to exist.
      Types = { "NPC_Selene_01", "NPC_Nyx_Story_01", "NPC_Chronos_02", "NPC_Hades_02",
        "NPC_Persephone_01", "NPC_Zagreus_01" },
    } },
    { FunctionName = "CheckPriorityConversations", Args = { Conversations = { "SeleneTrueEnding01" } } },
  }
  EncounterData[entry.Name] = entry
  local run = StartNewRun(nil, {
    RoomName = mapName, StartingBiome = "I", Encounter = entry, SkipChooseReward = true,
    RunOverrides = { EnteredBiomes = 1, BiomeVisitOrder = { "I" }, TextLinesRecord = earlier },
  })
  run.ForceNextEncounterData = nil
end
