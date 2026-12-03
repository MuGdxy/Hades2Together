-- P7 (M0 §4.2, S7 7.4-7.7): WorldUpgradeStormStop purchased; TyphonDefeatedWithStormStop
-- still false so 7.4/7.5 triggers CheckTyphonReward -> MixerMythicDrop (7.6/7.7 add
-- TyphonDefeatedWithStormStop=true via --set).
return {
  base = "P7b",
  doc = "S7: WorldUpgradeStormStop purchased; ready for StormStop Typhon kill",
  GameState = {
    WorldUpgrades = { WorldUpgradeStormStop = true },
    WorldUpgradesAdded = { WorldUpgradeStormStop = true },
  },
}
