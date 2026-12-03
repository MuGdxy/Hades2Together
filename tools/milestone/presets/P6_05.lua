-- P6_05 (M0 §4.2, S6 6.3/6.3b): after ZagreusPastMeeting04_3, before
-- ZagreusPastMeeting05 and before WorldUpgradeStormStop. HadesSpear01 spawns
-- in I_PostBoss01 (RoomDataI.lua:3616-3625) and blocks NightMirror01 until used.
return {
  base = "P6_04_3",
  doc = "S6: 04_3 heard, 05 not heard, StormStop not bought; spear night in I_PostBoss01",
  GameState = {
    TextLinesRecord = { ZagreusPastMeeting04_3 = true },
  },
}
