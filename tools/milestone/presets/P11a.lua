-- P11a (M0 §4.2, S11.4/11.5): TrueFatesQuestUnlocked holds (MorosPostTrueEnding02
-- after NeoChronosAboutTartarus01 and NeoChronosAboutOlympus01). Ready to buy
-- Taverna / BathHouse / FishingPoint (11.4, with ToolFishingRod unlocked on demand)
-- and sample mainline gift tiers (11.5).
return {
  base = "P10",
  doc = "S11: TrueFatesQuestUnlocked; ready for facility upgrades (11.4) and gift sampling (11.5)",
  GameState = {
    TextLinesRecord = {
      NeoChronosAboutTartarus01 = true,
      NeoChronosAboutOlympus01 = true,
      MorosPostTrueEnding02 = true,
      HecateGift01 = true,
      HecateGift02 = true,
    },
    GiftRecord = { NPC_Hecate_01 = { GiftPoints = 2 } },
    GiftTextLinesOrderRecord = {
      NPC_Hecate_01 = { "HecateGift01", "HecateGift02" },
    },
    LifetimeResourcesSpent = { GiftPoints = 12 },
    WorldUpgradesRevealed = {
      WorldUpgradeTaverna = true,
      WorldUpgradeBathHouse = true,
      WorldUpgradeFishingPoint = true,
    },
    WorldUpgradesViewed = {
      WorldUpgradeTaverna = true,
      WorldUpgradeBathHouse = true,
      WorldUpgradeFishingPoint = true,
    },
  },
}
