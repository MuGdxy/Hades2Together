-- P3 地表已开 (M0 §4.2): P3a plus WorldUpgradeAltRunDoor purchased (WorldUpgradeData.lua:433-451).
-- The surface departure door 555784 in Hub_PreRun is unlocked (DeathLoopData.lua:6945-6961),
-- while WorldUpgradeSurfacePenaltyCure is still unbought so N_Opening01 applies SurfacePenalty.
return {
  base = "P3a",
  doc = "surface route open: WorldUpgradeAltRunDoor bought, surface curse not yet cured",
  GameState = {
    WorldUpgradesAdded = { WorldUpgradeAltRunDoor = true },
    WorldUpgrades = { WorldUpgradeAltRunDoor = true },
  },
}
