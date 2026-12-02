-- P1 第二夜起 (M0 §4.2): the first night is in RunHistory (EndRun at the
-- second departure, RunLogic.lua:1847-1854), the first hub line was said and
-- the second night's forced FCastTutorialFight is done (EncounterData.lua:622-636).
-- CompletedRunsCache = 1 follows from the one RunHistory entry (never written).
-- RunHistory[1] holds the records the stock keeps of a past run
-- (SaveLogic.lua:17-66); the hub line belongs to that run because the hub
-- after a death still runs under it (NarrativeLogic.lua:357-359).
return {
  base = "P1-pre",
  doc = "second night onwards: one finished night (died in F) in RunHistory",
  GameState = {
    RunHistory = {
      {
        RunResult = 2, -- RunResultData.UnderworldFail
        EndingRoomName = "F_Combat01",
        BiomesReached = { F = true },
        TextLinesRecord = { ApolloFirstPickUp = true, HecateFirstMeeting = true },
        UseRecord = { ApolloUpgrade = 1 },
        EncountersOccurredCache = { OpeningEmpty = 1, FIntroFight = 1 },
        RoomsEntered = { F_Opening01 = 1, F_Combat01 = 1 },
        RoomCountCache = { F_Opening01 = 1, F_Combat01 = 1 },
      },
    },
    TextLinesRecord = { HecateFirstMeeting = true },
    EncountersOccurredCache = { FCastTutorialFight = 1 },
    EncountersCompletedCache = { FCastTutorialFight = 1 },
  },
}
