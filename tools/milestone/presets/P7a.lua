-- P7a (M0 §4.2, S7 7.1/7.2): ZagreusPastMeeting05 and ZeusPalaceMeeting02 heard,
-- second Typhon clear in RunHistory (EnemyKills.TyphonHead = 2), StormStop not yet
-- revealed or bought. Pair with `--night Q_Boss01 --cleared` and MixerQBoss >= 1
-- for 7.1 HecateAboutTyphonFight03 and 7.2 HecateAboutStormStop01.
return {
  base = "P6_05",
  doc = "S7: before HecateAboutTyphonFight03 / HecateAboutStormStop01 (Typhon beaten twice)",
  GameState = {
    RunHistory = {
      [6] = {
        RunResult = 3, -- RunResultData.SurfaceSuccess
        Cleared = true,
        EndingRoomName = "Q_Story01",
        BiomesReached = { N = true, O = true, P = true, Q = true },
        TextLinesRecord = { ZeusPalaceMeeting02 = true, PalaceBoonExit01 = true },
        EncountersOccurredCache = { BossTyphonHead01 = 1 },
        EnemyKills = { TyphonHead = 1 },
        RoomsEntered = { Q_Boss01 = 1, Q_PostBoss01 = 1, Q_Story01 = 1 },
        RoomCountCache = { Q_Boss01 = 1, Q_PostBoss01 = 1, Q_Story01 = 1 },
      },
    },
    TextLinesRecord = {
      ZagreusPastMeeting05 = true,
      ZeusPalaceMeeting02 = true,
    },
    EncountersOccurredCache = { BossTyphonHead01 = 2 },
    EncountersCompletedCache = { BossTyphonHead01 = 2 },
    EnemyKills = { TyphonHead = 2 },
    RoomsEntered = { Q_Boss01 = 2, Q_PostBoss01 = 2, Q_Story01 = 2 },
    RoomCountCache = { Q_Boss01 = 2, Q_PostBoss01 = 2, Q_Story01 = 2 },
  },
}
