-- P4a 莫洛斯入驻 (M0 §4.2): P3 plus the Fated List bought (WorldUpgradeQuestLog),
-- MorosGrantsQuestLog witnessed (QuestLogUnlocked, RequirementsData.lua:93-101),
-- QuestUnlockMoros viewed (QuestData.lua:161-171), Moros unlocked (WorldUpgradeMorosUnlock,
-- WorldUpgradeData.lua:226-242), and MorosSecondAppearance witnessed (NPCData_Moros.lua:332-341).
-- Ready for MorosFirstSurfaceAppearance -> MorosGrantsSurfacePenaltyCure01 (S4 4.6/4.8).
return {
  base = "P3",
  doc = "Moros unlocked in the hub: QuestLog, MorosGrantsQuestLog, QuestUnlockMoros viewed, MorosUnlock, MorosSecondAppearance",
  GameState = {
    WorldUpgradesRevealed = { WorldUpgradeQuestLog = true, WorldUpgradeMorosUnlock = true },
    WorldUpgradesViewed = { WorldUpgradeQuestLog = true, WorldUpgradeMorosUnlock = true },
    WorldUpgradesAdded = { WorldUpgradeQuestLog = true, WorldUpgradeMorosUnlock = true },
    WorldUpgrades = { WorldUpgradeQuestLog = true, WorldUpgradeMorosUnlock = true },
    TextLinesRecord = { MorosGrantsQuestLog = true, MorosSecondAppearance = true },
    QuestsViewed = { QuestUnlockMoros = true },
  },
}
