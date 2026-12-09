-- Stage an isolated, digest-verified Hub_Main `h2tsave.cur` with the Fated List
-- of Minor Prophecies (`WorldUpgradeQuestLog`) unlocked, ready + incomplete
-- prophecies populated, and Crossroads NPC conversations eligible across seats.
--
-- Strictly offline pre-launch staging (zero runtime cheats; refuses any path
-- inside `Saved Games` per D040).
--
-- Usage:
--   texlua tools/dual/stage_hub_quests.lua <Content/Scripts> <saveDir> [seat1Name] [seat2Name]

local scripts = assert(arg[1], "usage: stage_hub_quests.lua <Content/Scripts> <saveDir> [seat1Name] [seat2Name]")
local saveDir = assert(arg[2], "missing saveDir")
local playerName = arg[3] or "星光"
local partnerName = arg[4] or "墨渊"

local normSave = tostring(saveDir):gsub("/", "\\"):lower()
assert(not normSave:find("saved games", 1, true), "REFUSED (D040): saveDir must never point inside Saved Games: " .. tostring(saveDir))

local g = dofile("tests/lib/stock_world.lua")(scripts)
local function noop() end
for _, name in ipairs({
  "ResourceGainPresentation", "ResourceSpendPresentation", "PlayVoiceLines",
  "CheckQuestStatus", "InvalidateCheckpoint", "SetConfigOption", "RecordRunStats",
  "RecordRunCleared", "UpdateRunHistoryCache", "AddTimerBlock",
}) do
  if type(g[name]) ~= "function" then g[name] = noop end
end
g.PlayVoiceLines = noop
g.CheckQuestStatus = noop
g.ResourceGainPresentation = noop
g.ResourceSpendPresentation = noop

local Hub = assert(loadfile("tools/milestone/hub.lua"))()
local Night = assert(loadfile("tools/dual/night.lua"))()

local cfg = { h2tSaveDir = saveDir, h2tSaveEnabled = true, h2tSaveRestore = true }
local env = setmetatable({
  config = cfg,
  rom = { game = g, log = { warning = noop, info = noop } },
}, { __index = _G })
local modules = {}
function env.import(path)
  if not modules[path] then
    modules[path] = assert(loadfile("src/" .. path, "t", env))()
  end
  return modules[path]
end

local Ctx = env.import("hack/seat_context.lua")
local Hooks = env.import("hack/hooks.lua")
local Save = env.import("hack/h2t_save.lua")
local Session = env.import("protocol/session.lua")

local configValue = g.GetConfigOptionValue
g.GetConfigOptionValue = function(args)
  if type(args) == "table" and args.Name == "X" then return 1920
  elseif type(args) == "table" and args.Name == "Y" then return 1080 end
  return type(configValue) == "function" and configValue(args) or nil
end
g.GetIdsByType = function() return { 40001 } end
g.GetIds = function() return {} end
g.StartNewGame("F_Opening01")
local hero = g.CurrentRun.Hero
hero.ObjectId = 40001

local s = Ctx.new()
local reg = Hooks.new()
assert(Ctx.setMode(s, g, "on", reg))
Ctx.scoped(s, g.CurrentRun, hero, g.UpdateHeroTraitDictionary)

local game = setmetatable({ session = Session.new("serve") }, { __index = Save.methods })
function game:SeatContext() return s end
function game:Hooks() return reg end

local function applyProgress()
  -- Unlock Fated List of Minor Prophecies (WorldUpgradeQuestLog + MorosGrantsQuestLog)
  g.GameState.WorldUpgradesViewed.WorldUpgradeQuestLog = true
  g.GameState.WorldUpgradesRevealed.WorldUpgradeQuestLog = true
  g.GameState.WorldUpgradesAdded.WorldUpgradeQuestLog = true
  g.GameState.WorldUpgrades.WorldUpgradeQuestLog = true

  -- Lifetime dialogue/progress records so:
  -- 1) QuestUnlockMoros & QuestUnlockDagger are listed & READY TO CASH OUT
  -- 2) QuestFirstUnderworldClear, QuestBeatHecate, QuestMeetOlympians,
  --    QuestApolloUpgrades, QuestZeusUpgrades are listed & INCOMPLETE
  -- 3) Crossroads NPCs (Dora, Odysseus, Hecate, Nemesis, Schelemeus) have eligible Hub_Main conversations
  g.GameState.TextLinesRecord.MorosGrantsQuestLog = true
  g.GameState.TextLinesRecord.MorosFirstMeeting = true
  g.GameState.TextLinesRecord.HecateFirstMeeting = true
  g.GameState.TextLinesRecord.HecateFirstMeeting_B = true
  g.GameState.TextLinesRecord.HecateBossFirstAppearance = true
  g.GameState.TextLinesRecord.OdysseusFirstMeeting = true
  g.GameState.TextLinesRecord.DoraFirstMeeting = true
  g.GameState.TextLinesRecord.SkellyFirstMeeting = true
  g.GameState.TextLinesRecord.NemesisFirstMeeting = true
  g.GameState.TextLinesRecord.PoseidonFirstPickUp = true
  g.GameState.TextLinesRecord.ArtemisFirstMeeting = true
  g.GameState.TextLinesRecord.ApolloGift02 = true
  g.GameState.TextLinesRecord.ZeusGift02 = true

  g.GameState.ScreensViewed = g.GameState.ScreensViewed or {}
  g.GameState.ScreensViewed.WeaponShop = true

  g.GameState.TraitsTaken = g.GameState.TraitsTaken or {}
  g.GameState.TraitsTaken.ApolloWeaponBoon = true
  g.GameState.TraitsTaken.ApolloSpecialBoon = true
  g.GameState.TraitsTaken.ApolloCastBoon = true
  g.GameState.TraitsTaken.ZeusWeaponBoon = true
  g.GameState.TraitsTaken.ZeusSprintBoon = true

  g.GameState.RoomsEntered.F_Opening01 = 4
  g.GameState.RoomsEntered.F_Combat01 = 3
  g.GameState.RoomsEntered.F_Boss01 = 1
  g.GameState.RoomsEntered.Hub_Main = 3
  g.GameState.RoomsEntered.Hub_PreRun = 3
  g.GameState.RoomCountCache.F_Opening01 = 4
  g.GameState.RoomCountCache.F_Combat01 = 3
  g.GameState.RoomCountCache.F_Boss01 = 1

  g.GameState.UseRecord.ApolloUpgrade = 2
  g.GameState.UseRecord.ZeusUpgrade = 2
  g.GameState.UseRecord.PoseidonUpgrade = 1
  g.GameState.UseRecord.DemeterUpgrade = 1
  g.GameState.UseRecord.AphroditeUpgrade = 1
  g.GameState.UseRecord.NPC_Dora_01 = 1
  g.GameState.UseRecord.NPC_Odysseus_01 = 1
  g.GameState.UseRecord.NPC_Hecate_01 = 1

  g.GameState.WeaponsUnlocked.WeaponStaffSwing = true
  g.GameState.WeaponsUnlocked.WeaponDagger = true
  g.GameState.EnemyKills.Guard = 15
  g.GameState.EnemyKills.Brawler = 6
  g.GameState.Resources.MetaCurrency = 50
  g.GameState.Resources.GiftPoints = 3
end

applyProgress()
Ctx.refresh(s, g, 1, {}, { [1] = true, [2] = true }, { [1] = playerName, [2] = partnerName })
Ctx.scoped(s, g.CurrentRun, hero, applyProgress)

Hub.endNight(g, g.CurrentRun, Night, {})
g.CurrentHubRoom = g.HubRoomData.Hub_Main
g.PreviousDeathAreaRoom = nil
g.CurrentRun.TextLinesRecord.MorosGrantsQuestLog = nil

local readyList, incompleteList = {}, {}
for _, qname in ipairs(g.QuestOrderData or {}) do
  local qd = g.QuestData[qname]
  if qd and not qd.DebugOnly and g.IsGameStateEligible(qd, qd.UnlockGameStateRequirements) then
    if g.IsGameStateEligible(qd, qd.CompleteGameStateRequirements) then
      readyList[#readyList + 1] = qname
    else
      incompleteList[#incompleteList + 1] = qname
    end
  end
end

game:H2TAutoSave(noop, { StartNextMap = "Hub_Main" })
assert(game.h2tSaveError == nil, "save error: " .. tostring(game.h2tSaveError))
assert(game.h2tSave and game.h2tSave.map == "Hub_Main", "expected saved map Hub_Main")
print(string.format("STAGED_HUB_MAIN_SAVE ok dir=%s ready=%d(%s) incomplete=%d(%s)",
  saveDir, #readyList, table.concat(readyList, ","), #incompleteList, table.concat(incompleteList, ",")))
