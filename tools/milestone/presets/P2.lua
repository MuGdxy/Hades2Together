-- P2 冥界通关一次 (M0 §4.2): P2a and Hecate's line after the first Chronos
-- win (NPCData_Hecate.lua:2576-2622), said in the hub of the cleared night, so
-- it is part of that run's records too; it unblocks the Hub_PreRun exit
-- (NarrativeData.lua:8286-8293).
return {
  base = "P2a",
  doc = "one underworld clear, HecateAboutChronosBossW01 said",
  GameState = {
    RunHistory = {
      [2] = { TextLinesRecord = { HecateAboutChronosBossW01 = true } },
    },
    TextLinesRecord = { HecateAboutChronosBossW01 = true },
  },
}
