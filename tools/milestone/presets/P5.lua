-- P5 地表通关一次 (M0 §4.2): P4 plus one cleared surface run in RunHistory[3]
-- (RunResultData.SurfaceSuccess = 3, RunHistoryData.lua:649) through all four
-- surface guardians (Polyphemus, Eris, Prometheus, TyphonHead) and the Olympus
-- palace return (ZeusPalaceFirstMeeting, PalaceBoonExit01; NPCData.lua:9490,
-- RoomDataQ.lua:3058). Derived caches from RunHistory: CompletedRunsCache = 3,
-- ClearedRunsCache = 2, ClearedUnderworldRunsCache = 1, ClearedSurfaceRunsCache = 1.
return {
  base = "P4",
  doc = "one surface clear: all four surface guardians beaten and Olympus palace return completed",
  GameState = {
    RunHistory = {
      [3] = {
        RunResult = 3, -- RunResultData.SurfaceSuccess
        Cleared = true,
        EndingRoomName = "Q_Story01",
        BiomesReached = { N = true, O = true, P = true, Q = true },
        TextLinesRecord = { ZeusPalaceFirstMeeting = true, PalaceBoonExit01 = true },
        UseRecord = { HeraUpgrade = 1, NPC_Zeus_Story_01 = 1 },
        EncountersOccurredCache = {
          BossPolyphemus01 = 1, BossEris01 = 1, BossPrometheus01 = 1, BossTyphonHead01 = 1,
        },
        EnemyKills = { Polyphemus = 1, Eris = 1, Prometheus = 1, TyphonHead = 1 },
        RoomsEntered = {
          N_Opening01 = 1, N_Hub = 1, N_Boss01 = 1,
          O_Intro = 1, O_Boss01 = 1,
          P_Intro = 1, P_Boss01 = 1,
          Q_Intro = 1, Q_Boss01 = 1, Q_PostBoss01 = 1, Q_Story01 = 1,
        },
        RoomCountCache = {
          N_Opening01 = 1, N_Hub = 1, N_Boss01 = 1,
          O_Intro = 1, O_Boss01 = 1,
          P_Intro = 1, P_Boss01 = 1,
          Q_Intro = 1, Q_Boss01 = 1, Q_PostBoss01 = 1, Q_Story01 = 1,
        },
      },
    },
    TextLinesRecord = { ZeusPalaceFirstMeeting = true, PalaceBoonExit01 = true },
    UseRecord = { HeraUpgrade = 1, NPC_Zeus_Story_01 = 1 },
    EncountersOccurredCache = {
      BossPolyphemus01 = 1, BossEris01 = 1, BossPrometheus01 = 1, BossTyphonHead01 = 1,
    },
    EncountersCompletedCache = {
      BossPolyphemus01 = 1, BossEris01 = 1, BossPrometheus01 = 1, BossTyphonHead01 = 1,
    },
    EnemyKills = { Polyphemus = 1, Eris = 1, Prometheus = 1, TyphonHead = 1 },
    RoomsEntered = {
      N_Opening01 = 1, N_Hub = 1, N_Boss01 = 1,
      O_Intro = 1, O_Boss01 = 1,
      P_Intro = 1, P_Boss01 = 1,
      Q_Intro = 1, Q_Boss01 = 1, Q_PostBoss01 = 1, Q_Story01 = 1,
    },
    RoomCountCache = {
      N_Opening01 = 1, N_Hub = 1, N_Boss01 = 1,
      O_Intro = 1, O_Boss01 = 1,
      P_Intro = 1, P_Boss01 = 1,
      Q_Intro = 1, Q_Boss01 = 1, Q_PostBoss01 = 1, Q_Story01 = 1,
    },
    LastBossHealthBarRecord = { TyphonHead = 0 },
  },
}
