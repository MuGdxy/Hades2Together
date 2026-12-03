-- P4 已解咒 (M0 §4.2): P4a plus MorosGrantsSurfacePenaltyCure01 witnessed
-- (NPCData_Moros.lua:371-377) and WorldUpgradeSurfacePenaltyCure purchased
-- (WorldUpgradeData.lua:509-526). Entering N_Opening01 no longer grants SurfacePenalty.
return {
  base = "P4a",
  doc = "surface curse cured: MorosGrantsSurfacePenaltyCure01 said and WorldUpgradeSurfacePenaltyCure bought",
  GameState = {
    TextLinesRecord = { MorosGrantsSurfacePenaltyCure01 = true },
    WorldUpgradesRevealed = { WorldUpgradeSurfacePenaltyCure = true },
    WorldUpgradesViewed = { WorldUpgradeSurfacePenaltyCure = true },
    WorldUpgradesAdded = { WorldUpgradeSurfacePenaltyCure = true },
    WorldUpgrades = { WorldUpgradeSurfacePenaltyCure = true },
  },
}
