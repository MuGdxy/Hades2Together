-- P1-pre 首次 Hub (M0 §4.2): the opening night was played to its end. Stock
-- records of that night (M0 §1.2 S0):
--   OpeningEmpty / FIntroFight completed     RoomLogic.lua:1921-1927, EncounterData.lua:435-523
--   Apollo picked up, first pick-up line     InteractLogic.lua:295, NarrativeLogic.lua:356
--   F_Opening01, F_Combat01 entered           RoomLogic.lua:1086, RunLogic.lua:1876
-- RunHistory stays empty: the stock EndRun runs at the next StartOver
-- (DeathLoopLogic.lua:524-609), so the first night is still CurrentRun in the hub.
return {
  base = "P0",
  doc = "first hub: the opening night has ended, RunHistory empty",
  GameState = {
    TextLinesRecord = { ApolloFirstPickUp = true },
    UseRecord = { ApolloUpgrade = 1 },
    EncountersOccurredCache = { OpeningEmpty = 1, FIntroFight = 1 },
    EncountersCompletedCache = { OpeningEmpty = 1, FIntroFight = 1 },
    RoomsEntered = { F_Opening01 = 1, F_Combat01 = 1 },
    RoomCountCache = { F_Opening01 = 1, F_Combat01 = 1 },
  },
}
