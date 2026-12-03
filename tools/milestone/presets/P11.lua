-- P11 (M0 §4.2, S11.8/11.9): MorosAboutEpilogueProgress01 heard;
-- TrueFatesQuestCanBeCompleted (RequirementsData.lua:643) holds. Ready for
-- 11.8 (G-biome 3-room BlockDeathKeepsake -> FatesDiscovered -> FatesEpilogue01)
-- and 11.9 (with FatesEpilogue01 added -> QuestRescueFatesTrue cashout).
return {
  base = "P11c",
  doc = "S11: TrueFatesQuestCanBeCompleted; ready for FatesDiscovered (11.8) & QuestRescueFatesTrue (11.9)",
  GameState = {
    TextLinesRecord = {
      MorosAboutEpilogueProgress01 = true,
    },
  },
}
