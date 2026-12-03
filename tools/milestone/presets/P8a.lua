-- P8a (M0 §4.2, S8 8.2/8.3): ChronosBossWonAgainstHim01 heard, Typhon defeated
-- with StormStop, LifetimeResourcesGained.MixerIBoss >= 1, WorldUpgradeTimeStop
-- revealed and viewed. Pair with world inventory MixerMythic=1 and per-seat
-- MixerIBoss>=7 for 8.2 (Hub_PreRun exit locked while affordable) and 8.3 (buy).
return {
  base = "P7",
  doc = "S8: TimeStop revealed and viewed, Typhon defeated with StormStop",
  GameState = {
    TextLinesRecord = { ChronosBossWonAgainstHim01 = true },
    TyphonDefeatedWithStormStop = true,
    LifetimeResourcesGained = { MixerIBoss = 7 },
    WorldUpgradesRevealed = { WorldUpgradeTimeStop = true },
    WorldUpgradesViewed = { WorldUpgradeTimeStop = true },
  },
}
