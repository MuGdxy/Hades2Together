-- Read / write sets of the Crossroads (hub) interactions (D068/D070/D071/
-- D072/D073; docs/research/hub-local.md §1.2, hub-two-maps.md) traced on the
-- installed retail scripts with tests/lib/rw_trace.lua. Writes the graphview
-- trace JSON (docs/research/sync-graph.md on h2t-graphview).
--
--   luatex --luaonly tools/research/hub_trace.lua <Content/Scripts> [out.json] [--check]
-- (--check compares with the file instead of writing it)
--
-- Each action is the retail function that performs the state change (the
-- handler a screen button calls, not the screen opening), run once on one
-- stock world: retail GameStateInit / RunStateInit, the hero back from a night
-- (IsDead, the night's last room F_Boss01), CurrentHubRoom = the map the object
-- stands on. A case's `setup` prepares its pre-state outside the trace (not
-- recorded); only `fn` is traced. Each case carries its serial reason (D071)
-- and classification reason; the class itself comes from the trace.
-- --check: exit 1 when an action's class differs from `expect`, an action has
-- no serial reason, a map change did not reach LoadMap, the trace fails, or
-- the JSON differs from the committed file.
local scripts = assert(arg[1], "usage: hub_trace.lua <Content/Scripts> [out.json] [--check]")
local out, check = "tools/research/hub_trace.json", false
for i = 2, #arg do if arg[i] == "--check" then check = true else out = arg[i] end end
local SeatState = dofile("src/multiplayer/seat_state.lua")
local Trace = dofile("tests/lib/rw_trace.lua")

local function noop() end
local captured = {}
-- Presentation stubbed for every action (HUD, trait tray); appended to each
-- action's desc as COMMON_STUBS.
local STUB_UI = { "HideCombatUI", "ShowCombatUI", "TraitUIAdd", "TraitUIRemove" }
local COMMON_STUBS = "通用桩（同 seat_trace.lua 并加 HUD）：PlayVoiceLines、资源飞字、CheckQuestStatus、成就、"
  .. "HideCombatUI/ShowCombatUI/TraitUIAdd/TraitUIRemove；LoadMap/RequestSave 只记参数；引擎查询给数值替身（角度、距离、语音 id）"
local function comps(skip)
  -- screen components: any name is a component with an id
  -- (skip: a pattern of names that are not there, e.g. the card grid)
  return setmetatable({}, { __index = function(t, k)
    if skip and tostring(k):match(skip) then return nil end
    local c = { Id = 0, Name = k, Data = {} }; rawset(t, k, c); return c
  end })
end
-- pairs in key order: Lua 5.3 seeds its string hash per run, so retail
-- pairs() loops (some with a break) would make the trace differ run to run.
-- Sorted order is one of the orders the game can see; __pairs (the tracer's
-- proxies) is honoured.
local function keyLess(a, b)
  local ta, tb = type(a), type(b)
  if ta ~= tb then return ta < tb end
  if ta == "number" or ta == "string" then return a < b end
  return tostring(a) < tostring(b)
end
local function sortedPairs(t)
  local mt = getmetatable(t)
  local keys, vals = {}, {}
  if mt and mt.__pairs then
    local f, s, c = mt.__pairs(t)
    for k, v in f, s, c do keys[#keys + 1] = k; vals[k] = v end
  else
    for k, v in next, t do keys[#keys + 1] = k; vals[k] = v end
  end
  table.sort(keys, keyLess)
  local i = 0
  return function()
    i = i + 1
    local k = keys[i]
    if k ~= nil then return k, vals[k] end
  end, t, nil
end
local function world()
  local g = dofile("tests/lib/stock_world.lua")(scripts)
  rawset(g, "pairs", sortedPairs)
  -- Presentation is not state: fly-text, voice, sounds, screen-edge arrows;
  -- quest recomputation (CheckQuestStatus, the authority reruns it) and
  -- platform achievements (D040 PLATFORM) as in seat_trace.lua.
  for _, name in ipairs({ "ResourceGainPresentation", "ResourceSpendPresentation", "PlayVoiceLines", "CheckQuestStatus",
      "ConsumableUsedPresentation", "RemoveScreenEdgeIndicator", "RemoveStoreItem", "CheckRoomExitsReady",
      "CheckProgressAchievements", "CheckAchievement" }) do
    g[name] = noop
  end
  -- HUD shown / hidden around a dialogue or screen (HUDLogic.lua: UI only).
  for _, name in ipairs(STUB_UI) do g[name] = noop end
  -- Map load and save: captured, not run (D040 zero persistence).
  g.LoadMap = function(args) captured.LoadMap = args and args.Name end
  g.RequestSave = function(args) captured.RequestSave = args and (args.StartNextMap or args.DevSaveName) end
  g.wait, g.waitUntil, g.waitUnmodified = noop, noop, noop
  g._worldTime, g._worldTimeUnmodified = 1000, 1000
  -- Engine queries that answer numbers (the double answers nil).
  for _, name in ipairs({ "GetAngle", "GetAngleBetween", "GetDistance", "GetClosest", "PlaySpeech" }) do g[name] = function() return 0 end end
  g.ScreenCenterX, g.ScreenCenterY, g.ScreenScaleX, g.ScreenScaleY = 960, 540, 1, 1
  g.ScreenCenterNativeOffsetX, g.ScreenCenterNativeOffsetY = 0, 0
  for _, name in ipairs({ "GetIdsByType", "GetClosestIds", "GetInactiveIdsByType" }) do g[name] = function() return {} end end
  -- Session state a map load / boot sets up (UILogic.lua:46 HUDScreen,
  -- CodexLogic.lua:1 CodexInit, AudioLogic.lua), with screen components as ids.
  g.ScreenState.ActiveObjectives = g.ScreenState.ActiveObjectives or {}
  g.HUDScreen = g.DeepCopyTable(g.ScreenData.HUD)
  g.HUDScreen.Components = comps()
  g.CodexInit()
  g.AudioState.ActiveSpeechIds = g.AudioState.ActiveSpeechIds or {}
  g.GameState = {}
  g.GameStateInit()
  g.InitializeMetaUpgradeState()
  g.CurrentRun = {}
  g.RunStateInit()
  g.MapStateInit()
  g.SessionMapStateInit()
  g.MapState.RoomRequiredObjects = {}
  g.CurrentRun.Hero = g.CreateNewHero(nil, { WeaponName = g.HeroData.DefaultWeapon })
  local h = g.CurrentRun.Hero
  h.ObjectId = 40000
  h.IsDead = true
  -- Per-map hero state a map load sets (RoomLogic.lua:1687-1700).
  for _, k in ipairs({ "InvulnerableFlags", "UntargetableFlags", "ImmuneToForceFlags", "PhasingFlags", "QueuedVoiceLines",
      "ReserveManaSources", "ReserveHealthSources", "ActiveEffects" }) do h[k] = h[k] or {} end
  h.SpeechParams = h.SpeechParams or {}
  -- Back from a night: CurrentRun is the night that ended (hub-local.md §1.1),
  -- its CurrentRoom the night's last room (the retail room table of
  -- CreateRoom, RunLogic.lua:596-597: a copy of RoomData + RoomInit).
  local room = g.DeepCopyTable(g.RoomData.F_Boss01)
  g.RoomInit(room)
  room.Encounter = {}
  g.CurrentRun.CurrentRoom = room
  g.CurrentHubRoom = g.HubRoomData.Hub_Main
  g.ActiveEnemies = {}
  -- Weapon kits as AssignWeaponKits lays them out (WeaponShopLogic.lua:975).
  g.MapState.WeaponKits = {}
  for i, name in ipairs(g.WeaponSets.HeroPrimaryWeapons) do
    local kit = g.DeepCopyTable(g.WeaponData[name])
    kit.ObjectId = 7000 + i
    g.MapState.WeaponKits[kit.ObjectId] = kit
  end
  return g
end

local g = world()
local T = Trace.new(g, SeatState)
local hero = g.CurrentRun.Hero
local function screen(data, extra)
  local s = data and g.DeepCopyTable(data) or {}
  s.Components = comps()
  for k, v in pairs(extra or {}) do s[k] = v end
  return s
end
local function give(cost, times)
  for name, n in pairs(cost or {}) do g.GameState.Resources[name] = (g.GameState.Resources[name] or 0) + n * (times or 1) end
end
local function sortedKeys(t)
  local out = {}
  for k in pairs(t) do out[#out + 1] = k end
  table.sort(out)
  return out
end
local function onMap(name) return function() g.CurrentHubRoom = g.HubRoomData[name] end end

-- Shared fixtures built in setups.
local fx = {}

-- serial: D071 serializability reason; why: classification reason (both
-- Chinese, written from the traced write set below).
local cases = {
  -- A: NPC
  { expect = 3, info = { name = "Hub.NPCChat", label = "NPC 私聊句", area = "hub", map = "Hub_Main",
      where = "InteractLogic.lua:61 UseNPC → NarrativeLogic.lua:190 PlayTextLines（:356-359 写对白记录）",
      desc = "与赫卡忒（556921）说一句非主线闲聊：NextInteractLines 用原版 SetNextInteractLines 预选为 IsTextLineEligible 合格、按名排序第一个 HecateChat* 句（HecateChat01），再调原版 UseNPC。" },
    why = "对白记录（TextLinesRecord、HubTextLinesRecord、NPCInteractions）是本席个人；RecordUse 的 UseRecord 计数是世界 sum；但原版还写本夜簿记 CurrentRun.CurrentRoom.UseRecord、CurrentRun.MapStates.Hub_Main（NPC 的 ConversationThisRun）、ScreenViewRecord、LineHistory、BlockTimerFlags，这些按分区表属本夜世界、默认 exclusive，故 3 类",
    serial = "个人部分（对白记录）只本席写；UseRecord 计数按 sum 归约与顺序无关。不可交换的只有本夜簿记键（CurrentRoom.UseRecord、MapStates.Hub_Main、ScreenViewRecord、LineHistory；BlockTimerFlags 在动作内加后即删，净变化为空）：私聊在本席本地跑（D068），这些键的世界值只由权威在申请执行时写入（§1.3），带读版本号，过期者被拒并按原版当场重选句（InteractLogic.lua:128），所以等价于按权威提交顺序的串行",
    setup = function()
      onMap("Hub_Main")()
      local npc = g.DeepCopyTable(g.EnemyData.NPC_Hecate_01)
      npc.ObjectId = 556921
      g.ActiveEnemies = { [npc.ObjectId] = npc }
      for _, k in ipairs(sortedKeys(npc.InteractTextLineSets)) do
        if k:match("^HecateChat") and g.IsTextLineEligible(g.CurrentRun, npc, npc.InteractTextLineSets[k]) then
          g.SetNextInteractLines(npc, npc.InteractTextLineSets[k]); break
        end
      end
      fx.hecate = npc
    end,
    fn = function() g.UseNPC(fx.hecate, {}, hero) end },
  { expect = 3, info = { name = "Hub.Gift", label = "送礼", area = "hub", map = "Hub_Main",
      where = "GiftLogic.lua:171 GiveGift（ResourceLogic.lua:708 GiveSelectedGift 调它）",
      desc = "给赫卡忒送 1 瓶琼浆（GiftPoints）：送礼对白按原版 GetRandomEligibleTextLines（Spending）选出 HecateGift01，再调原版 GiveGift。" },
    why = "送礼记录、送礼对白顺序、钱包扣礼物、信物到手标记（GiftPresentation/NewKeepsakeItem）都是本席个人（D064）；不可交换的是本夜簿记 BlockTimerFlags、MapStates.Hub_Main（GiftedThisRun）、ScreenViewRecord、LineHistory，故 3 类",
    serial = "送礼的状态全在送礼者个人分区，他席不读不写；不可交换的只有本夜簿记（MapStates.Hub_Main.GiftedThisRun、ScreenViewRecord、LineHistory；BlockTimerFlags 动作内加删）：其世界值由权威按申请执行写入（§1.3，读版本校验），冲突者被拒后原版重判，等价于按提交顺序串行。主线送礼不走这里，是同步点（Sync.MainlineDialog）",
    setup = function()
      onMap("Hub_Main")()
      give({ GiftPoints = 1 }, 3)
      local npc = fx.hecate
      npc.NextInteractLines = nil
      fx.giftLines = g.GetRandomEligibleTextLines(npc, npc.GiftTextLineSets, g.GetNarrativeDataValue(npc, "GiftTextLinePriorities"), { Spending = { GiftPoints = 1 } })
    end,
    fn = function() g.GiveGift(fx.hecate, "GiftPoints", 1, fx.giftLines) end },

  -- B personal: screen + data
  { expect = 3, info = { name = "Hub.WeaponShop", label = "银池买武器", area = "hub", map = "Hub_PreRun",
      where = "WeaponShopLogic.lua:496 HandleWeaponShopPurchase（→ :541 DoWeaponShopPurchase）",
      desc = "武器商店（558210）买月石斧 WeaponAxe（10 银）：原版购买按钮处理函数，买后自动装备；前态：钱包有银、该项已看（WorldUpgradesViewed，界面悬停写的）。" },
    why = "钱包、WeaponsUnlocked、PrimaryWeaponName 是本席个人；但原版同时 AddWorldUpgrade（WorldUpgrades/WorldUpgradesAdded.WeaponAxe，once）、TraitsTaken（union），并经 UpdateWeaponKits → UpdateShrineRunDoorArrow（ShrinePresentation.lua:641）清空重算 GameState.ActiveShrineBounty（世界 exclusive），另有 CurrentRun.WorldUpgradesAdded、CurrentRoom.AcquiredSlot、StoredHeroLocation/Angle（存后即删）、BlockTimerFlags，故 3 类",
    serial = "个人写只在本席；WorldUpgrades/Added 置真幂等（once）、TraitsTaken 集合并，与顺序无关。不可交换的是 ActiveShrineBounty（按本席武器与誓约点重算混沌试炼）与本夜簿记：ActiveShrineBounty 归誓约台的 shrine 租约管辖，持租约者之外的写由权威在申请执行时按读版本校验，冲突者被拒；出发时以当时的世界值为准（Sync.Departure），因而等价于按提交顺序串行",
    setup = function()
      onMap("Hub_PreRun")()
      local item = g.WeaponShopItemData.WeaponAxe
      give(item.Cost)
      g.GameState.WorldUpgradesViewed.WeaponAxe = true
      fx.shop = screen(g.ScreenData.WeaponShop, { OpenedFrom = { ObjectId = 558210 }, ActiveCategoryIndex = 1, ItemButtons = {} })
      fx.shopButton = { Id = 0, Index = 1, Data = g.DeepCopyTable(item) }
      fx.shopButton.Data.Name = fx.shopButton.Data.Name or "WeaponAxe"
    end,
    fn = function() g.HandleWeaponShopPurchase(fx.shop, fx.shopButton) end },
  { expect = 1, info = { name = "Hub.TarotEquip", label = "装塔罗", area = "hub", map = "Hub_PreRun",
      where = "MetaUpgradeCardScreenLogic.lua:1020 MetaUpgradeCardAction（→ :1118 EquipMetaUpgradeButton）",
      desc = "塔罗祭坛（589766）装一张已解锁的牌 HealthRegen（花费 1）：原版卡牌按钮处理函数；桩：DoMetaUpgradeCardReveal（翻牌/缩放演出），卡牌格子按钮不存在（只有界面部件）；前态：该牌已解锁（MetaUpgradeState，InitializeMetaUpgradeState 初始化）。" },
    why = "只写 MetaUpgradeState（本席塔罗，含 CheckAutoEquipCards 自动装/卸的牌）与随席派生的塔罗花费缓存，全部个人，故 1 类",
    serial = "写集只在本席个人分区（MetaUpgradeState、MetaUpgradeCostCache/MaxMetaUpgradeCostCache 随席派生）：其他席的任何行为不读不写这些键，读写集不相交，任意交错等价于串行",
    setup = function()
      onMap("Hub_PreRun")()
      g.GameState.MetaUpgradeState.HealthRegen.Unlocked = true
      g.DoMetaUpgradeCardReveal = noop
      fx.tarot = screen(g.ScreenData.MetaUpgradeCardLayout, {})
      fx.tarot.ZoomLevel = fx.tarot.ZoomLevel or 1
      fx.tarot.Components = comps("MetaUpgrade$")
      fx.tarotButton = { Id = 0, CardName = "HealthRegen", CardState = "UNLOCKED", Row = 1, Column = 2 }
    end,
    fn = function() g.MetaUpgradeCardAction(fx.tarot, fx.tarotButton) end },
  { expect = 2, info = { name = "Hub.Keepsake", label = "换信物", area = "hub", map = "Hub_PreRun",
      where = "KeepsakeLogic.lua:1294 HandleUpgradeToggle；关界面时 :1196 EquipKeepsake",
      desc = "信物架选赫卡忒的信物 ManaOverTimeRefundKeepsake 并装到本席英雄：原版选择处理函数，再按关界面（KeepsakeScreenClose）的那一行装备；前态：送礼已给出该信物，界面按钮 Unlocked。" },
    why = "LastAwardTrait 与英雄特质是本席个人；AddTrait 把信物及其附带特质名写进 TraitsTaken（世界 union），无 exclusive 写，故 2 类",
    serial = "唯一的世界写是 TraitsTaken 集合并（ManaOverTimeRefundKeepsake、RoomRewardMaxManaTrait 加入集合）：并与顺序无关、重复加入幂等，任意交错等价于某个串行顺序；其余写只在本席个人分区",
    setup = function()
      onMap("Hub_PreRun")()
      fx.keepsake = g.GiftData.NPC_Hecate_01[1].Gift
      fx.rack = screen(g.ScreenData.KeepsakeRack, {})
      fx.rackButton = { Id = 0, Data = { Gift = fx.keepsake, Unlocked = true } }
    end,
    fn = function()
      g.HandleUpgradeToggle(fx.rack, fx.rackButton)
      g.EquipKeepsake(g.CurrentRun.Hero, g.GameState.LastAwardTrait, { FromLoot = true, AddToCache = (g.CurrentHubRoom == nil) })
    end },
  { expect = 1, info = { name = "Hub.Market", label = "掮客兑换", area = "hub", map = "Hub_Main",
      where = "MarketLogic.lua:447 HandleMarketPurchase",
      desc = "掮客（558096）资源页第一项：15 骨（MetaCurrency）换 1 塔罗点（MetaCardPointsCommon）：原版购买按钮处理函数。" },
    why = "只写本席钱包（扣骨、加塔罗点及累计）与 MarketSales，全部个人，故 1 类",
    serial = "写集只在本席个人分区（钱包、MarketSales）：他席行为不读不写，读写集不相交，任意交错等价于串行",
    setup = function()
      onMap("Hub_Main")()
      g.NotifyResultsTable = g.NotifyResultsTable or {}
      local s = screen(g.ScreenData.MarketScreen, { ActiveCategoryIndex = 1, NumItems = 0, NumSales = 0 })
      local item = g.DeepCopyTable(s.ItemCategories[1][1])
      give(item.Cost, 2)
      fx.market, fx.marketButton = s, { Id = 0, Index = 1, Data = item }
    end,
    fn = function() g.HandleMarketPurchase(fx.market, fx.marketButton) end },
  { expect = 3, info = { name = "Hub.CauldronRecipe", label = "釜：可重复配方", area = "hub", map = "Hub_Main",
      where = "GhostAdminLogic.lua:477 HandleGhostAdminPurchase（→ :508 DoGhostAdminPurchase）",
      desc = "釜（558175）可重复配方 WorldUpgradeMixerShadow（提炼暗影）：原版购买按钮处理函数；扣费在 CauldronResourceSpendPresentation（GhostAdminPresentation.lua:177，名为演出、实扣钱包，未打桩）；桩：PreActivateCriticalItemBackgroundPresentation（背景插画）；前态：钱包有料、该项已看。" },
    why = "钱包扣费是本席个人；但可重复配方也走 AddWorldUpgrade（WorldUpgrades/Added，once），并写 LastGhostAdminPurchase、CookStatus[558175]（GhostAdminLogic.lua:520，世界 exclusive）与本夜簿记，故 3 类（与 hub-local.md §1.2 把它列为个人项不符）",
    serial = "钱包只本席写；WorldUpgrades/Added 置真幂等。不可交换的是 CookStatus[558175]（釜一次只烹一锅）与 LastGhostAdminPurchase：按 §1.3 申请 cauldron 键、权威执行并加版本号，同一时刻只批准一席，被拒者刷新后原版看到釜正忙（SetupCauldronCookStatus），等价于按批准顺序串行",
    setup = function()
      onMap("Hub_Main")()
      local item = g.WorldUpgradeData.WorldUpgradeMixerShadow
      give(item.Cost)
      g.GameState.WorldUpgradesViewed.WorldUpgradeMixerShadow = true
      g.PreActivateCriticalItemBackgroundPresentation = noop
      fx.cauldron = screen(g.ScreenData.GhostAdmin, { OpenedFrom = { ObjectId = 558175 }, ActiveCategoryIndex = 1 })
      fx.recipeButton = { Id = 0, Data = g.DeepCopyTable(item) }
    end,
    fn = function() g.HandleGhostAdminPurchase(fx.cauldron, fx.recipeButton) end },
  { expect = 3, info = { name = "Hub.Badge", label = "买徽章", area = "hub", map = "Hub_Main",
      where = "BadgeLogic.lua:1 BadgeSellerUse",
      desc = "徽章商（酒保亡魂 590506）买第一枚徽章 Badge_Rank01_Tier01：原版使用函数（无界面，直接买）；前态：钱包有料。" },
    why = "BadgeRank 与钱包是本席个人；但原版还写 CurrentRun.BadgePurchased（本夜字段，分区表未列，默认世界 exclusive），故 3 类",
    serial = "BadgeRank、钱包只本席写。唯一不可交换的是 CurrentRun.BadgePurchased（本夜里“买了第几枚”的标记）：它的世界值由权威在申请执行时写（§1.3，读版本校验），冲突者被拒后原版重判，等价于按提交顺序串行；它实为本席的本夜记录，归入 RUN_PERSONAL 后本动作即为 1 类",
    setup = function()
      onMap("Hub_Main")()
      give(g.BadgeData[g.BadgeOrderData[1]].ResourceCost)
      fx.badgeSeller = { ObjectId = 590506, Name = "BartenderShade01" }
    end,
    fn = function() g.BadgeSellerUse(fx.badgeSeller, {}) end },

  -- B world
  { expect = 3, info = { name = "Hub.CauldronIncantation", label = "釜：关键咒语", area = "hub", map = "Hub_Main",
      where = "GhostAdminLogic.lua:477 HandleGhostAdminPurchase（→ :508 DoGhostAdminPurchase）",
      desc = "釜（558175）关键咒语 WorldUpgradeAltRunDoor（地表门）：原版购买按钮处理函数；花费含世界库存的 MixerShadow（D058-1）；桩同配方；前态：钱包与世界库存有料、该项已看。" },
    why = "WorldUpgrades/Added 置真（once），扣世界库存 MixerShadow（sum），并写 LastGhostAdminPurchase（exclusive）与本夜簿记，故 3 类",
    serial = "WorldUpgrades/Added 幂等；但扣世界库存 MixerShadow 读作门槛（HasResources，库存只有一份），LastGhostAdminPurchase 顺序相关，所以不能当可交换增量：世界购买是同步点（Sync.WorldPurchase，hub-local.md §1.2/§4），全员集合后权威在发起者上下文里执行，执行即唯一顺序，等价于串行",
    setup = function()
      onMap("Hub_Main")()
      local item = g.WorldUpgradeData.WorldUpgradeAltRunDoor
      give(item.Cost)
      g.GameState.WorldUpgradesViewed.WorldUpgradeAltRunDoor = true
      fx.cauldron2 = screen(g.ScreenData.GhostAdmin, { OpenedFrom = { ObjectId = 558175 }, ActiveCategoryIndex = 1 })
      fx.keyButton = { Id = 0, Data = g.DeepCopyTable(item) }
    end,
    fn = function() g.HandleGhostAdminPurchase(fx.cauldron2, fx.keyButton) end },
  { expect = 3, info = { name = "Hub.Cosmetic", label = "买装饰", area = "hub", map = "Hub_Main",
      where = "CosmeticsLogic.lua:276 HandleCosmeticShopPurchase（→ :322 DoCosmeticShopPurchase）",
      desc = "装饰店（560614）营帐页第一个未拥有的项 Cosmetic_TentBlanket01a：原版购买按钮处理函数；桩：购买后重开装饰店界面（OpenCosmeticsShopScreen）；前态：钱包有料、该项已看、CosmeticsPurchasedCountCache 按原版补丁（PatchLogic.lua:471）各类为 0。" },
    why = "加 WorldUpgrades/Added（once），但 RemoveCosmetics 把同位替代品（Cosmetic_TentBlanket01 等）从 WorldUpgrades 删掉（= nil），装饰计数缓存随世界派生，另有本夜簿记，故 3 类",
    serial = "WorldUpgrades 在装饰上不是单调置真：买一件会删掉同一位置的其他款（CosmeticsLogic.lua:300-305），两席并发买同位不同款结果取决于顺序。世界购买是同步点（Sync.WorldPurchase）：全员集合后权威执行，执行即唯一顺序，等价于串行",
    setup = function()
      onMap("Hub_Main")()
      g.OpenCosmeticsShopScreen = noop
      local s = screen(g.ScreenData.CosmeticsShop, { ActiveCategoryIndex = 1, OpenedFrom = { ObjectId = 560614 } })
      local name
      for _, n in ipairs(s.ItemCategories[1]) do
        if not g.GameState.WorldUpgradesAdded[n] then name = n; break end
      end
      local item = g.WorldUpgradeData[name]
      give(item.Cost)
      g.GameState.WorldUpgradesViewed[name] = true
      local cache = g.GameState.CosmeticsPurchasedCountCache
      for _, c in ipairs(s.ItemCategories) do cache[c.CacheName] = cache[c.CacheName] or 0 end
      cache.Total = cache.Total or 0
      fx.cosmetics, fx.cosmeticButton = s, { Id = 0, Data = g.DeepCopyTable(item) }
    end,
    fn = function() g.HandleCosmeticShopPurchase(fx.cosmetics, fx.cosmeticButton) end },
  { expect = 2, info = { name = "Hub.QuestView", label = "命运之书：查看", area = "hub", map = "Hub_Main",
      where = "QuestPresentation.lua:13 MouseOverQuest（→ :46 QuestScreenShowDescription，:112-113 写已看）",
      desc = "命运之书（560662）悬停一项任务 QuestUnlockMoros：原版悬停处理函数；前态：任务已完成（MorosFirstMeeting 已说、QuestStatus=Complete）。" },
    why = "只写 QuestsViewed（once）与 QuestsUpdated（union），无 exclusive，故 2 类",
    serial = "QuestsViewed 置真幂等，与顺序无关。QuestsUpdated 的写是删除（QuestPresentation.lua:113 = nil），对 union 并不可交换（与他席触发的 QueueQuestProgressUpdate 置真相冲）；按 hub-local.md §1.2 查看走申请 quest:<名>:viewed，由权威执行，置真也只在权威端发生，二者在权威上按执行顺序落地，因此仍等价于串行",
    setup = function()
      onMap("Hub_Main")()
      g.GameState.TextLinesRecord.MorosFirstMeeting = true
      g.GameState.QuestStatus.QuestUnlockMoros = "Complete"
      fx.questLog = screen(g.ScreenData.QuestLog, {})
      fx.questButton = { Id = 0, Index = 1, Data = g.QuestData.QuestUnlockMoros, Screen = fx.questLog }
    end,
    fn = function() g.MouseOverQuest(fx.questButton) end },
  { expect = 3, info = { name = "Hub.QuestCashOut", label = "命运之书：领奖", area = "hub", map = "Hub_Main",
      where = "QuestLogLogic.lua:211 CashOutQuest",
      desc = "命运之书领 QuestUnlockMoros 的奖励（1 琼浆进领奖者钱包）：原版领奖按钮处理函数；前态同查看。" },
    why = "奖励进本席钱包（个人）；QuestStatus 改为 CashedOut（世界 exclusive，D068-3），故 3 类",
    serial = "QuestStatus 是门槛（~= CashedOut 才发奖，QuestLogLogic.lua:221）：并发领奖会重复发奖，不可交换。领奖走申请 quest:<名>:cashout（hub-local.md §1.2），权威读版本校验后执行，并给每个在线席各发一份；后来者读到 CashedOut 被拒，等价于按批准顺序串行",
    fn = function() g.CashOutQuest(fx.questLog, fx.questButton) end },
  { expect = 3, info = { name = "Hub.Shrine", label = "誓约加一级", area = "hub", map = "Hub_PreRun",
      where = "ShrineLogic.lua:461 ShrineScreenRankUp",
      desc = "誓约台（589694）把 EnemyDamageShrineUpgrade 加一级：原版加级按钮处理函数；桩：ShrineScreenRankUpPresentation（界面刷新）。" },
    why = "写 ShrineUpgrades（世界 exclusive，D058-6/D068-2）与其派生缓存 SpentShrinePointsCache，故 3 类",
    serial = "ShrineUpgrades 加级有上限判断（读当前级），不可交换。打开誓约台的席持 shrine 租约，持租期间他席打不开（hub-local.md §1.2）：同一时刻只有一个写者，关闭时作为一次执行提交，等价于按租约顺序串行",
    setup = function()
      onMap("Hub_PreRun")()
      g.ShrineScreenRankUpPresentation = noop
      fx.shrine = screen(g.ScreenData.Shrine, { SelectedItem = { Id = 0, Data = g.MetaUpgradeData.EnemyDamageShrineUpgrade } })
    end,
    fn = function() g.ShrineScreenRankUp(fx.shrine, fx.shrine.SelectedItem) end },

  -- C: hero unit
  { expect = 3, info = { name = "Hub.WeaponKit", label = "武器架换武器", area = "hub", map = "Hub_PreRun",
      where = "InteractLogic.lua:2 UseWeaponKit（→ :26 PickupWeaponKit → CombatLogic.lua:4711 EquipPlayerWeapon）",
      desc = "武器架拿起姐妹刃 WeaponDagger：原版使用函数（本席英雄还没装它，走拾取分支）；武器架表按 AssignWeaponKits 摆（WeaponData 副本）；前态：WeaponDagger 已解锁。" },
    why = "PrimaryWeaponName、WeaponsTouched、英雄武器与特质是本席个人；TraitsTaken 是 union；但 UpdateWeaponKits → UpdateShrineRunDoorArrow 清空重算 ActiveShrineBounty（世界 exclusive），另有 CurrentRoom.AcquiredSlot、BlockTimerFlags，故 3 类",
    serial = "个人写只在本席；TraitsTaken 集合并与顺序无关。不可交换的 ActiveShrineBounty（混沌试炼随持有武器重选）归 shrine 租约：权威执行时按读版本校验，冲突者被拒；出发时按当时世界值（Sync.Departure）。本夜簿记同 NPC 私聊。故等价于按提交顺序串行",
    setup = function()
      onMap("Hub_PreRun")()
      g.GameState.WeaponsUnlocked.WeaponDagger = true
      for _, kit in pairs(g.MapState.WeaponKits) do if kit.Name == "WeaponDagger" then fx.kit = kit end end
    end,
    fn = function() g.UseWeaponKit(fx.kit, {}, g.CurrentRun.Hero) end },
  { expect = 3, info = { name = "Hub.Familiar", label = "装使魔", area = "hub", map = "Hub_PreRun",
      where = "FamiliarLogic.lua:104 UseFamiliar（→ :158 EquipFamiliar）",
      desc = "装青蛙使魔 FrogFamiliar：原版使用函数；使魔单位表最小化（AIDisabled=false，ReenableFamiliar 不起 AI 线程）；前态：FrogFamiliar 已解锁。" },
    why = "EquippedFamiliar 与英雄特质是本席个人；TraitsTaken 是 union；但加血上限特质经 Heal 写 HealthRecord/ActualHealthRecord（GameState 与 CurrentRun，分区表为 exclusive），另有 CurrentRoom.AcquiredSlot，故 3 类",
    serial = "个人写只在本席；TraitsTaken 集合并。HealthRecord/ActualHealthRecord 原版写法是 (x or 0)+n 的计数（HealthLogic.lua:75-78），实际可按 sum 归约，表里记为 exclusive；在改表之前，它们由权威在申请执行时写（§1.3，读版本校验），冲突者重试，等价于按提交顺序串行",
    setup = function()
      onMap("Hub_PreRun")()
      g.GameState.FamiliarsUnlocked.FrogFamiliar = true
      g.MapState.FamiliarKits = g.MapState.FamiliarKits or {}
      g.MapState.FamiliarKits[8001] = { ObjectId = 8001, Name = "FrogFamiliarKit" }
      fx.familiar = { Name = "FrogFamiliar", ObjectId = 8002, KitId = 8001, AIDisabled = false }
    end,
    fn = function() g.UseFamiliar(fx.familiar, {}, g.CurrentRun.Hero) end },

  -- D: map objects
  { expect = 3, info = { name = "Hub.GardenPlant", label = "花园播种", area = "hub", map = "Hub_Main",
      where = "GardenLogic.lua:74 GardenPlantSeed（UseGardenPlot GardenLogic.lua:15 空地块开背包，选种子后调它）",
      desc = "在地块 583640 种 1 颗 PlantFNightshadeSeed：原版种植函数（背包界面的种子按钮调它）；地块表就是 GameState.GardenPlots[583640]（SetupGardenPlot 存的同一张表）。" },
    why = "扣种子、GardenLastSeedPlanted、InventoryCategoryIndex 是本席个人；地块 GardenPlots[583640]（世界 exclusive，reach map:Hub_Main）被写，另有 BlockTimerFlags，故 3 类",
    serial = "地块状态只能一人操作（读 SeedName 为空才种）。种植前申请 plot:583640，同一时刻只批准一席（hub-local.md §1.2）；被拒者刷新地块后原版读到已种就不执行。地块 reach 是 map:Hub_Main，不在 Hub_Main 的席够不到（D073），等价于按批准顺序串行",
    setup = function()
      onMap("Hub_Main")()
      for _, id in ipairs({ 583640, 583641 }) do
        local plot = g.DeepCopyTable(g.ObstacleData.HubGardenPlot or g.ObstacleData.GardenPlot or {})
        plot.ObjectId, plot.Name, plot.TimesUsed = id, plot.Name or "HubGardenPlot", 0
        g.GameState.GardenPlots[id] = plot
      end
      g.GameState.Resources.PlantFNightshadeSeed = 2
    end,
    fn = function()
      local plot = g.GameState.GardenPlots[583640]
      g.GardenPlantSeed(screen(g.ScreenData.InventoryScreen, { Args = { PlantTarget = plot }, ActiveCategoryIndex = 2 }),
        { Id = 0, ResourceData = g.ResourceData.PlantFNightshadeSeed })
    end },
  { expect = 3, info = { name = "Hub.GardenHarvest", label = "花园收获", area = "hub", map = "Hub_Main",
      where = "GardenLogic.lua:15 UseGardenPlot（收获分支）",
      desc = "收获地块 583641（已成熟的 PlantFNightshadeSeed，结果取 RandomOutcomes 按名第一个）：原版使用函数；前态：地块 ReadyForHarvest。" },
    why = "收获物进本席钱包（个人）；地块 GardenPlots[583641] 被清空（世界 exclusive），故 3 类",
    serial = "收获读 ReadyForHarvest 作门槛，并发收获会重复发收获物。收获前申请 plot:583641，同一时刻只批准一席；被拒者刷新后原版读到已收获就什么都不做（GardenLogic.lua:24）；收获物进申请席钱包。等价于按批准顺序串行",
    setup = function()
      local plot = g.GameState.GardenPlots[583641]
      local seed = g.GardenData.Seeds.PlantFNightshadeSeed
      plot.SeedName, plot.ReadyForHarvest, plot.PlantId = "PlantFNightshadeSeed", true, 0
      plot.OutcomeKey = sortedKeys(seed.RandomOutcomes)[1]
    end,
    fn = function() g.UseGardenPlot(g.GameState.GardenPlots[583641], {}, g.CurrentRun.Hero) end },
  { expect = 3, info = { name = "Hub.FishingCatch", label = "钓到鱼", area = "hub", map = "Hub_Main",
      where = "HarvestPresentation.lua:947 FishingEndPresentation（Success；HarvestLogic.lua:1044 FishingSequence 调它）",
      desc = "钓鱼成功的结算：原版 FishingEndPresentation（名为演出，实写钓鱼计数、FishCaught 并进钱包）对 Hub_Main 的鱼 FishFCommon；钓鱼小游戏本身（StartFishing 的计时与输入）不跑。" },
    why = "鱼进本席钱包（个人）；GameState 的钓鱼计数与 FishCaught 是 sum；但 CurrentRun.FishingSuccesses/FishingSuccessesManual 不在 RUN_WORLD 表里，默认 exclusive，另有 BlockTimerFlags，故 3 类",
    serial = "钱包只本席写；GameState 计数与 FishCaught 是 (x or 0)+1 增量，按 sum 归约与顺序无关。CurrentRun.FishingSuccesses/Manual 同为计数，只是表里未列（归入 RUN_WORLD sum 后本动作即 2 类）；在改表之前它们由权威按申请执行写入（§1.3，读版本校验），等价于按提交顺序串行。钓鱼点每席图里各一份（hub-local.md §1.2）",
    setup = function() onMap("Hub_Main")() end,
    fn = function() g.FishingEndPresentation(g.FishingData.FishValues.FishFCommon, 0, { Success = true }) end },

  -- E: map change
  { expect = 3, info = { name = "Hub.SwitchRoom", label = "Hub 内换图", area = "hub", map = "Hub_Main",
      where = "DeathLoopLogic.lua:289 DeathAreaSwitchRoom",
      desc = "Hub_Main 的门（391697）去 Hub_PreRun：原版使用函数；桩：LoadMap、RequestSave 只记参数不执行（D040 零持久化），读回 LoadMap=Hub_PreRun。" },
    why = "NextHeroStartPoint 是本席个人（RUN_PERSONAL）；但同时写的 NextHeroEndPoint 与 HubPortraitCount（math.max）不在 RUN_PERSONAL，默认世界 exclusive，故 3 类",
    serial = "换图只影响本席在哪张图（hub-local.md §1.2，不投票）。NextHeroEndPoint 与 NextHeroStartPoint 同为本席出生/走位点，HubPortraitCount 取 max：两者实际可归个人或 max；在改表之前，进入已有他席的图时走汇合同步点（Sync.HubMerge，D072），两边先把增量归约到权威、拿到同一世界版本，等价于按归约顺序串行",
    setup = function() onMap("Hub_Main")() end,
    fn = function() g.DeathAreaSwitchRoom({ ObjectId = 391697 }, g.DeepCopyTable(g.HubRoomData.Hub_Main.ObstacleData[391697].OnUsedFunctionArgs)) end,
    loads = "Hub_PreRun" },
  { expect = 3, info = { name = "Hub.EscapeDoor", label = "出发", area = "hub", map = "Hub_PreRun",
      where = "DeathLoopLogic.lua:524 UseEscapeDoor（→ :548 StartOver → EndRun、StartNewRun）",
      desc = "出发门（420947，冥界 F）开新一夜：原版使用函数；桩：LoadMap、RequestSave 只记参数不执行。最后跑（StartNewRun 换掉 CurrentRun，新 CurrentRun 内部的写不在追踪内，GameState 的写在）。" },
    why = "EndRun 追加 RunHistory、写 FatedStatus、LocationName、上一夜 CurrentRun 的簿记（世界 exclusive），并在开局把每席装备装到英雄（个人），故 3 类",
    serial = "出发是同步点（Sync.Departure，hub-local.md §4）：全员集合、各席个人增量清空到权威，权威在发起者上下文里执行原版 UseEscapeDoor，执行即唯一顺序，等价于串行；之后进入新一夜的木偶模式",
    setup = function() onMap("Hub_PreRun")() end,
    fn = function() g.UseEscapeDoor({ ObjectId = 420947 }, g.DeepCopyTable(g.HubRoomData.Hub_PreRun.ObstacleData[420947].OnUsedFunctionArgs)) end,
    loads = true },
}
-- Kept without a trace (class omitted): no such object on the hub maps.
local omitted = {
  { name = "Hub.HarvestPoint", label = "采集点", area = "hub", map = "Hub_Main", segment = "Hub_Main",
    where = "HarvestLogic.lua:329 UseHarvestPoint",
    desc = "未追踪：Hub_Main.thing_bin 与 Hub_PreRun.thing_bin 里没有 HarvestPoint 对象（只有 FishingPoint 1 个、GardenPlot 6 个），原版 SetupHarvestPoints 只在 RoomLogic.lua:5068（夜里的房间）调用，HarvestData 的选项要求 RoomSetName（F/G/…），十字路口没有；hub-two-maps.md 表里的“采集点”在十字路口不存在。",
    why = "不在十字路口，不分类",
    serial = "不适用：十字路口没有这个交互，无读写集",
    reads = {}, writes = {} },
}

Trace.install(T)
local failures = 0
for _, case in ipairs(cases) do
  if case.setup then case.setup() end
  captured.LoadMap = nil
  local _, ok, err = Trace.run(T, case.info, case.fn)
  case.loaded = captured.LoadMap
  if not ok then failures = failures + 1; print("ERROR " .. case.info.name .. ": " .. tostring(err)) end
end
Trace.uninstall(T)

local doc = Trace.document(T, "perseat tools/research/hub_trace.lua (retail Content/Scripts, stock world)", {
  segments = {
    { name = "Hub_Main", label = "十字路口主厅", desc = "非战斗区（D068 本地模式）：NPC、釜、掮客、装饰店、命运之书、花园、钓鱼" },
    { name = "Hub_PreRun", label = "出发厅", desc = "非战斗区（D068 本地模式）：武器架、武器商店、誓约、塔罗、信物架、使魔、出发门" },
  },
  barriers = {
    { name = "Sync.Departure", label = "出发", desc = "集合同步点（hub-local.md §4）：全员到位、个人增量清空，权威执行原版 UseEscapeDoor，进入新一夜（木偶模式）",
      where = "DeathLoopLogic.lua:524 UseEscapeDoor", actions = { "Hub.EscapeDoor" }, segments = { "Hub_PreRun" } },
    { name = "Sync.MainlineDialog", label = "主线对话/主线送礼", desc = "集合同步点（D066，hub-local.md §4）：UseNPC/GiveGift 选到主线句时不在本地播，全员集合后权威共享播放；本表追踪的私聊句与私人送礼不经过这里",
      where = "InteractLogic.lua:61 UseNPC；GiftLogic.lua:171 GiveGift", actions = { "Hub.NPCChat", "Hub.Gift" }, segments = { "Hub_Main" } },
    { name = "Sync.WorldPurchase", label = "世界购买", desc = "集合同步点（hub-local.md §1.2/§4）：釜的关键咒语、装饰；本地界面的购买按钮改为发起同步点",
      where = "GhostAdminLogic.lua:477；CosmeticsLogic.lua:276", actions = { "Hub.CauldronIncantation", "Hub.Cosmetic" }, segments = { "Hub_Main" } },
    { name = "Sync.HubMerge", label = "跨图汇合", desc = "汇合同步点（D072，hub-local.md §4.1）：一席经 Hub 内门进入已有他席的图（Hub_Main↔Hub_PreRun）时，两边先把个人增量与可交换增量归约到权威、拿到同一世界版本 V，再各自继续本地运行；两图可达集合只在 personal 与 global 上相交，map:<图> 键（如花园地块）从此相交",
      where = "DeathLoopLogic.lua:289 DeathAreaSwitchRoom（LoadMap 处）", actions = { "Hub.SwitchRoom" }, segments = { "Hub_Main", "Hub_PreRun" } },
  },
})
for i, a in ipairs(doc.actions) do
  local case = cases[i]
  a.desc = a.desc .. "。" .. COMMON_STUBS
  a.serial, a.why = case.serial, case.why
end
for _, o in ipairs(omitted) do doc.actions[#doc.actions + 1] = o end
-- Canonical item order (table, key): first-touch order follows retail pairs()
-- over string keys, which Lua 5.3 hashes with a per-run seed.
local function byName(a, b) if a.table ~= b.table then return a.table < b.table end return a.key < b.key end
for _, a in ipairs(doc.actions) do table.sort(a.reads, byName); table.sort(a.writes, byName) end
table.sort(doc.fences, function(a, b)
  if a.from ~= b.from then return a.from < b.from end
  if a.to ~= b.to then return a.to < b.to end
  return byName(a, b)
end)

for i, a in ipairs(doc.actions) do
  local case = cases[i]
  local w = {}
  for _, x in ipairs(a.writes) do w[#w + 1] = x.table .. "." .. x.key .. "(" .. tostring(x.part) .. (x.merge and ("/" .. x.merge) or "") .. ")" end
  print(("%-24s class=%s writes=%s"):format(a.name, tostring(a.class or "-"), table.concat(w, " ")))
  if check then
    if case and case.expect and a.class ~= case.expect then failures = failures + 1; print("  expected class " .. case.expect) end
    if type(a.serial) ~= "string" or a.serial == "" then failures = failures + 1; print("  no serial reason") end
    if case and case.loads and not (case.loaded and (case.loads == true or case.loaded == case.loads)) then
      failures = failures + 1; print("  expected LoadMap " .. tostring(case.loads) .. ", got " .. tostring(case.loaded))
    end
  end
end
for _, case in ipairs(cases) do if case.loads then print(("%-24s LoadMap=%s"):format(case.info.name, tostring(case.loaded))) end end
local text = Trace.encodeJson(doc)
if check then
  -- --check does not write: it compares with the committed file.
  local f = io.open(out, "rb")
  local disk = f and f:read("*a") or ""
  if f then f:close() end
  if disk:gsub("\r", "") ~= text then failures = failures + 1; print("CHECK " .. out .. " differs; rerun without --check")
  else print("CHECK " .. out .. " up to date") end
else
  local f = assert(io.open(out, "wb"))
  f:write(text)
  f:close()
  print("wrote " .. out)
end
os.exit(failures == 0 and 0 or 1)
