-- P2a 冥界通关一次，赫卡忒的回营句之前 (M0 §4.2 P2 without
-- HecateAboutChronosBossW01; row 2.14 tests that the exit is locked until it).
-- The cleared night is RunHistory[2] (RunResult UnderworldSuccess, so the
-- stock cleared caches count it, RunLogic.lua:2004-2018). Records of that night:
--   four guardian encounters        EncounterData_Boss.lua, RoomLogic.lua:1926-1927
--   first-win outros                 HecateBossOutro01, CerberusBossOutro01, ChronosBossOutro01
--   I_PostBoss01 meeting             ZagreusPastFirstMeeting (NPCData.lua:7785)
--   kills                            CombatLogic.lua:2908-2909
--   Chronos health bar 0             RunLogic.lua:2022-2024 (ChronosBossWonAgainstHim01 reads it)
return {
  base = "P1",
  doc = "one underworld clear (Chronos beaten once), before HecateAboutChronosBossW01",
  GameState = {
    RunHistory = {
      [2] = {
        RunResult = 1, -- RunResultData.UnderworldSuccess
        Cleared = true,
        EndingRoomName = "I_PostBoss01",
        BiomesReached = { F = true, G = true, H = true, I = true },
        TextLinesRecord = { HecateBossOutro01 = true, CerberusBossOutro01 = true, ChronosBossOutro01 = true,
          ZagreusPastFirstMeeting = true },
        EncountersOccurredCache = { BossHecate01 = 1, BossScylla01 = 1, BossInfestedCerberus01 = 1, BossChronos01 = 1 },
        EnemyKills = { Hecate = 1, Scylla = 1, InfestedCerberus = 1, Chronos = 1 },
        RoomsEntered = { F_Boss01 = 1, G_Boss01 = 1, H_Boss01 = 1, I_Boss01 = 1, I_PostBoss01 = 1 },
        RoomCountCache = { F_Boss01 = 1, G_Boss01 = 1, H_Boss01 = 1, I_Boss01 = 1, I_PostBoss01 = 1 },
      },
    },
    TextLinesRecord = { HecateBossOutro01 = true, CerberusBossOutro01 = true, ChronosBossOutro01 = true,
      ZagreusPastFirstMeeting = true },
    EncountersOccurredCache = { BossHecate01 = 1, BossScylla01 = 1, BossInfestedCerberus01 = 1, BossChronos01 = 1 },
    EncountersCompletedCache = { BossHecate01 = 1, BossScylla01 = 1, BossInfestedCerberus01 = 1, BossChronos01 = 1 },
    EnemyKills = { Hecate = 1, Scylla = 1, InfestedCerberus = 1, Chronos = 1 },
    RoomsEntered = { F_Boss01 = 1, G_Boss01 = 1, H_Boss01 = 1, I_Boss01 = 1, I_PostBoss01 = 1 },
    RoomCountCache = { F_Boss01 = 1, G_Boss01 = 1, H_Boss01 = 1, I_Boss01 = 1, I_PostBoss01 = 1 },
    LastBossHealthBarRecord = { Chronos = 0 },
  },
}
