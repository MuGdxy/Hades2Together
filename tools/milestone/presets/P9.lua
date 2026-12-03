-- P9 (M0 §4.2, S9 9.1-9.8): WorldUpgradeTimeStop purchased, ReachedTrueEnding
-- still false, HecateBossKidnapped01 heard (HecateMissing -> Chronos Phases=3,
-- EnemyData_Chronos.lua:295-303, enabling Phase 3 InfiniteChronosDeathDefiance,
-- PresentationBiomeI.lua:875), and ZagreusPastMeeting04_2/04_3/05 all heard
-- (inherited from P6_05..P8a). Both InfiniteChronosDeathDefiance and
-- ZagreusPastMeeting06 (NPCData.lua:8519) hold.
return {
  base = "P8a",
  doc = "S9: TimeStop purchased, HecateMissing, before True Ending (finale Chronos & ZagreusPastMeeting06)",
  GameState = {
    TextLinesRecord = { HecateBossKidnapped01 = true },
    WorldUpgrades = { WorldUpgradeTimeStop = true },
    WorldUpgradesAdded = { WorldUpgradeTimeStop = true },
  },
}
