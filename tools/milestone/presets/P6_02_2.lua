-- P6_02_2 (M0 §4.2, S6 6.2): after ZagreusPastMeeting02, ready for 02_2.
return {
  base = "P6_02",
  doc = "S6: ZagreusPastMeeting02 heard; ready for ZagreusPastMeeting02_2",
  GameState = {
    RunHistory = {
      [5] = {
        RunResult = 1, -- RunResultData.UnderworldSuccess
        Cleared = true,
        EndingRoomName = "I_PostBoss01",
        BiomesReached = { F = true, G = true, H = true, I = true },
        TextLinesRecord = { ZagreusPastMeeting02 = true },
        EncountersOccurredCache = { BossChronos01 = 1 },
        EnemyKills = { Chronos = 1 },
        RoomsEntered = { I_Boss01 = 1, I_PostBoss01 = 1 },
        RoomCountCache = { I_Boss01 = 1, I_PostBoss01 = 1 },
      },
    },
    TextLinesRecord = { ZagreusPastMeeting02 = true },
    EncountersOccurredCache = { BossChronos01 = 2 },
    EncountersCompletedCache = { BossChronos01 = 2 },
    EnemyKills = { Chronos = 2 },
    RoomsEntered = { I_Boss01 = 2, I_PostBoss01 = 2 },
    RoomCountCache = { I_Boss01 = 2, I_PostBoss01 = 2 },
  },
}
