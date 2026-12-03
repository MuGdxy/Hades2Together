-- P7b (M0 §4.2, S7 7.3): HecateAboutTyphonFight03 and HecateAboutStormStop01
-- heard; WorldUpgradeStormStop revealed and viewed, ready to purchase.
-- Resources are written per-test (world inventory HadesSpearPoints=1; per-seat
-- MixerIBoss>=1, MixerQBoss>=4).
return {
  base = "P7a",
  doc = "S7: StormStop revealed and viewed, ready to buy at the cauldron",
  GameState = {
    TextLinesRecord = {
      HecateAboutTyphonFight03 = true,
      HecateAboutStormStop01 = true,
    },
    WorldUpgradesRevealed = { WorldUpgradeStormStop = true },
    WorldUpgradesViewed = { WorldUpgradeStormStop = true },
  },
}
