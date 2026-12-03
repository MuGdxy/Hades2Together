-- P3a 炼金可用 (M0 §4.2): Hermes met (RoomCountCache.G_Intro >= 2, ZeusUpgrade used,
-- RoomDataF.lua:584-611), HermesFirstPickUp recorded, and HecateAboutHermes01 said
-- in the hub (AlchemyUnlocked, RequirementsData.lua:563-568). Both the shadow recipe
-- and the surface door incantation are revealed and viewed so cauldron buy tests
-- (S3 3.4/3.6) satisfy GhostAdminLogic.lua:550.
return {
  base = "P2",
  doc = "alchemy unlocked: Hermes met, HecateAboutHermes01 said, shadow and surface door revealed/viewed",
  GameState = {
    UseRecord = { ZeusUpgrade = 1, HermesUpgrade = 1 },
    TextLinesRecord = { HermesFirstPickUp = true, HecateAboutHermes01 = true },
    RoomsEntered = { G_Intro = 2 },
    RoomCountCache = { G_Intro = 2 },
    WorldUpgradesRevealed = { WorldUpgradeMixerShadow = true, WorldUpgradeAltRunDoor = true },
    WorldUpgradesViewed = { WorldUpgradeMixerShadow = true, WorldUpgradeAltRunDoor = true },
  },
}
