-- The personal / world partition of retail state (D057/D058/D062/D064/D066,
-- D068-1, D069, D070, D071; docs/perseat.md). Pure: no game calls.
--
-- Every top-level key of retail GameState is exactly one of
--   personal  one value per seat (wallet, loadout, gifts, private dialogue
--             records ...): each seat's retail code reads and writes its own
--             (hack/seat_personal.lua swaps them with the seat context),
--   world     one value for the team (the world's story, the cauldron, the
--             night's history ...), with a merge operator (D070):
--               sum        counts: a write is a delta, deltas add up
--               union      sets / true-marks: a write adds members
--               max        monotone values (play time): the larger wins
--               once       a mark set once (true, a first value) and never
--                          changed back: repeated writes are idempotent
--               exclusive  anything else (one owner, first come, order):
--                          not commutative, needs a read-version check or a
--                          lease (D070-3)
--   derived   a cache retail recomputes from other keys; it travels with the
--             partition named by `of`.
-- A key may be split: a table whose entries are personal by default with
-- some entries world (the world inventory of story keys inside Resources,
-- the tools inside WeaponsUnlocked, the main story lines inside
-- TextLinesRecord). The same rows apply to the CurrentRun records listed in
-- RUN (the night's copy of a GameState record follows it).
--
-- Entry points:
--   SeatState.classify(tbl, key)  -> part, merge, row   (tbl "GameState.X",
--                                    "CurrentRun.X" or "X" = GameState.X;
--                                    key nil = the table level)
--   SeatState.extract(GameState, CurrentRun) -> personal  (deep copy)
--   SeatState.worldOf(GameState, CurrentRun) -> world     (deep copy)
--   SeatState.compose(world, personal) -> GameState, CurrentRun  (retail shape)
--   SeatState.encode(value), SeatState.digest(value)   (key-order free, D069-3)
local SeatState = {}

-- Story keys of the world inventory (D058-1): one copy in the world, the
-- story never gives a second. HadesSpearPoints: PresentationBiomeI.lua:1156
-- (given once); MixerMythic: PresentationBiomeQ.lua:2399 CheckTyphonReward
-- (once, guarded by TyphonDefeatedWithStormStop); MixerShadow: only from the
-- cauldron recipe WorldUpgradeMixerShadow (GhostAdminData_Items.lua:135),
-- whose product goes to the world inventory (D061-6).
SeatState.WORLD_RESOURCES = { "HadesSpearPoints", "MixerMythic", "MixerShadow" }
-- Tools: unlock is world, use is personal (D058-5, D061-9). Tools share
-- WeaponsUnlocked with weapons and aspects (WeaponShopLogic.lua:515;
-- WeaponShopData.lua:3165-3300 ToolPickaxe, ToolPickaxe2, ...).
SeatState.TOOL_PATTERN = "^Tool%u" -- every such name in WeaponShopData must be in TOOLS (tools/research/seat_state.lua checks)
SeatState.TOOLS = { "ToolExorcismBook", "ToolExorcismBook2", "ToolFishingRod", "ToolFishingRod2", "ToolPickaxe",
  "ToolPickaxe2", "ToolShovel", "ToolShovel2" }

local function lookup(list)
  local out = {}
  for _, v in ipairs(list) do out[v] = true end
  return out
end
local worldResource = lookup(SeatState.WORLD_RESOURCES)
SeatState.TOOL_SET = lookup(SeatState.TOOLS)
local mainline = {}
-- Test marks consulted first: a function returning { name = true | false }
-- (the dialog task's `talk mainline <TextLines> on|off`, Game.talkMainlineTest).
local mainlineMarks = nil
function SeatState.setMainlineMarks(fn) mainlineMarks = fn end
local function marks()
  local t = mainlineMarks and mainlineMarks()
  return type(t) == "table" and t or nil
end
local function isMainline(k)
  local m = marks()
  if m and m[k] ~= nil then return m[k] == true end
  return mainline[k] == true
end

-- Main story text lines (D066/D068-1): their TextLinesRecord is world. Set
-- from gameplay/mainline_choices.lua `dialogues` (dialog task) when present.
function SeatState.setMainline(set)
  mainline = {}
  for k, v in pairs(set or {}) do
    if type(k) == "string" and v then mainline[k] = true elseif type(v) == "string" then mainline[v] = true end
  end
end
function SeatState.mainline() return mainline end
-- The static list of the dialog task (gameplay/mainline_choices.lua
-- `dialogues`: the lines M0's gates read). Its gift tiers stay personal:
-- a main story gift's records are written into every seat (D064/D066 supplement).
-- Its main story choices (`choices`: their TextLinesChoiceRecord is read by a
-- main story gate and voted, D057/D063-2) are world as well.
function SeatState.loadMainline(list)
  local set = {}
  for k, v in pairs(type(list) == "table" and list.dialogues or {}) do if v then set[k] = true end end
  for k, v in pairs(type(list) == "table" and list.choices or {}) do if v then set[k] = true end end
  SeatState.setMainline(set)
end
if type(import) == "function" then
  local ok, list = pcall(import, "gameplay/mainline_choices.lua")
  if ok and type(list) == "table" then SeatState.loadMainline(list) end
end

-- Split rules: entry key -> true when that entry is world.
SeatState.SPLITS = {
  resources = { merge = "sum", world = function(k) return worldResource[k] == true end,
    why = "剧情钥匙只有一份，进世界库存（D058-1），任一席读到同一值" },
  tools = { merge = "once", world = function(k) return SeatState.TOOL_SET[k] == true end,
    why = "工具解锁算世界（D058-5），武器与形态解锁随席" },
  mainline = { merge = "once", world = isMainline,
    why = "主线对白记录世界一份、走同步点（D066、D068-1）；非主线句各席各看一遍" },
}

-- Every entry key a split table may hold as world, as a list (the swap moves
-- exactly these between the tables of the seat that holds the world,
-- hack/seat_personal.lua): the story keys, the tools, the main story lines
-- (static list and test marks).
function SeatState.worldKeys(split)
  if split == "resources" then return SeatState.WORLD_RESOURCES end
  if split == "tools" then return SeatState.TOOLS end
  local out, seen = {}, {}
  for k in pairs(mainline) do out[#out + 1] = k; seen[k] = true end
  for k, v in pairs(marks() or {}) do if v == true and not seen[k] then out[#out + 1] = k end end
  return out
end

-- Rows: { key, part, merge|of, why, split }. Retail sites (where) come from
-- the scan in tools/research/seat_state.lua, not from this table.
-- part p = personal, w = world, d = derived (merge column holds `of`).
local P, W, D = "personal", "world", "derived"
local ROWS = {
  -- Wallet (D057-2, D058, per-seat-resources R1/R2)
  { "Resources", P, nil, "钱包：每席一份（D057-2）；剧情钥匙转发世界库存", "resources" },
  { "LifetimeResourcesGained", P, nil, "钱包的累计获得（随钱包）", "resources" },
  { "LifetimeResourcesSpent", P, nil, "钱包的累计花费（随钱包）", "resources" },
  { "ResourcesViewed", P, nil, "资源界面的已看标记（本席界面）" },
  { "UnviewedLastResourceGained", P, nil, "最近获得但未看的资源（本席 HUD）" },
  { "ResourcesInEscrow", P, nil, "剧情重置时托管的钱包内容（StoryResetLogic.lua:182），随钱包", "resources" },
  { "ResourceAssertIgnored", P, nil, "钱包为负时的断言忽略标记（随钱包）" },
  { "NextCharonPointCache", P, nil, "卡戎点进度（随本席花费的金币）" },
  { "MoneySpentTowardCharonPoints", P, nil, "本席花费的金币（卡戎点）" },
  { "MailboxStatus", P, nil, "卡戎邮箱兑换（个人兑换，per-seat-resources §3）" },
  { "MailboxSales", P, nil, "邮箱兑换记录（个人）" },
  { "MarketSales", P, nil, "经纪人兑换记录（个人）" },
  { "StoreItemPins", P, nil, "商店钉选（本席界面）" },
  { "StoreItemPinsPurchased", P, nil, "钉选已买（本席界面）" },
  { "RemovedMaxRankMetaUpgradePins", P, nil, "钉选补丁标记（随钉选）" },
  -- Loadout (D057 supplement, D058-4/5, RunLogic.lua:481-484 equips these on the hero)
  { "PrimaryWeaponName", P, nil, "本席武器选择（开局装到本席英雄）" },
  { "LastWeaponUpgradeName", P, nil, "本席各武器的形态选择" },
  { "WeaponsUnlocked", P, nil, "武器/形态解锁随席；工具解锁转发世界（D058-5）", "tools" },
  { "WeaponsTouched", P, nil, "本席拿过的武器" },
  { "WeaponUnlocks", P, nil, "本席武器解锁演出记录" },
  { "SeenWeaponUnlocks", P, nil, "本席武器解锁已看" },
  { "LastAwardTrait", P, nil, "本席信物选择（RunLogic.lua:481）" },
  { "KeepsakeChambers", P, nil, "本席信物等级进度" },
  { "SaveFirstKeepsakeName", P, nil, "本席首个信物记录" },
  { "NewKeepsakeItem", P, nil, "本席新信物标记（NPC 给的信物随送礼者，D064-1）" },
  { "EquippedFamiliar", P, nil, "本席装备的使魔（装备个人，D058-5）" },
  { "FamiliarUpgrades", P, nil, "本席使魔升级（个人购买）" },
  { "FamiliarCostumes", P, nil, "本席使魔服装（个人购买）" },
  { "FamiliarStatus", P, nil, "本席使魔状态" },
  { "FamiliarUses", P, nil, "本席使魔使用次数" },
  { "FamiliarResourceSpawnChance", P, nil, "本席使魔找资源概率（随本席使魔）" },
  { "MetaUpgradeState", P, nil, "本席塔罗（RunLogic.lua:484 装到本席英雄）" },
  { "MetaUpgradeCardLayout", P, nil, "本席塔罗布局" },
  { "CurrentMetaUpgradeLayout", P, nil, "本席当前塔罗布局" },
  { "PrevMetaUpgradeLayout", P, nil, "本席上一个塔罗布局" },
  { "SavedMetaUpgradeLayouts", P, nil, "本席保存的塔罗布局" },
  { "MetaUpgradeLayoutsArt", P, nil, "本席塔罗布局图样" },
  { "MetaUpgradeLimitLevel", P, nil, "本席塔罗容量（个人购买）" },
  { "BadgeRank", P, nil, "本席徽章（个人外观）" },
  { "SprintAutoHoldDetected", P, nil, "本席冲刺按住习惯（输入）" },
  { "LastPickedTraitName", P, nil, "本席最近选的祝福" },
  -- Gifts and relationships (D064-1); main story reads use the team view (D064-2, second part)
  { "GiftRecord", P, nil, "送礼记录每席一份（D064-1）" },
  { "GiftTextLinesOrderRecord", P, nil, "送礼对白顺序每席一份（D064-1）" },
  { "GiftResourceRecord", P, nil, "送礼花费记录每席一份（D064-1）" },
  { "GiftPresentation", P, nil, "送礼演出标记（随送礼者）" },
  -- Private dialogue records (D063, D068-1); main story lines are world
  { "TextLinesRecord", P, nil, "非主线对白记录按席（D068-1），主线句世界一份", "mainline" },
  { "TextLinesChoiceRecord", P, nil, "对白选项结果随交互者（D063-2），主线句世界一份", "mainline" },
  { "SpeechRecord", P, nil, "本席听过的语音（私聊各自进行，D063/D068-1）" },
  { "SpeechRecordContexts", P, nil, "本席语音上下文记录" },
  { "PlayedRandomLines", P, nil, "本席随机语音已播" },
  { "LastPlayedRandomLines", P, nil, "本席最近随机语音" },
  { "PlayedRandomTextLines", P, nil, "本席随机对白已播" },
  { "NPCInteractions", P, nil, "本席与 NPC 的交互次数（私聊各自进行）" },
  { "SpecialInteractRecord", P, nil, "本席特殊交互（抚摸等，随送礼者）" },
  { "TextLinePanelCount", P, nil, "对白面板计数（本席界面）" },
  { "TextLinePanelSkipCount", P, nil, "对白跳过计数（本席界面）" },
  -- Personal UI and tutorial state
  { "ItemsViewed", P, nil, "本席已看物品（界面新标记）" },
  { "ScreensViewed", P, nil, "本席已看界面" },
  { "CodexEntriesViewed", P, nil, "本席已看图鉴条目" },
  { "LayoutSetArtViewed", P, nil, "本席已看布局图" },
  { "ItemInteractions", P, nil, "本席物品交互次数（拾取说明）" },
  { "InspectData", P, nil, "本席查看数据（界面）" },
  { "InventoryCategoryIndex", P, nil, "本席背包分类页（界面）" },
  { "RunHistoryGameStatsSortMode", P, nil, "本席统计排序（界面）" },
  { "ActiveObjectiveSet", P, nil, "本席教程提示（界面）" },
  { "CompletedObjectiveSets", P, nil, "本席完成的教程提示" },
  { "ObjectivesCompleted", P, nil, "本席完成的提示目标" },
  { "LastObjectiveFailedRun", P, nil, "本席提示失败记录" },
  -- World: progression and story (D025)
  { "WorldUpgrades", W, "once", "釜咒语（世界购买，D058-2）：解锁后不撤销" },
  { "WorldUpgradesAdded", W, "once", "已加入的咒语与装饰（世界）" },
  { "WorldUpgradesRevealed", W, "once", "已揭示的咒语（世界）" },
  { "WorldUpgradesViewed", W, "union", "已看的咒语（世界界面；集合并）" },
  { "CosmeticsPurchasedCountCache", D, W, "装饰购买计数缓存（由 WorldUpgradesAdded 算出）" },
  { "LastGhostAdminPurchase", W, "exclusive", "最近一次世界购买（顺序相关）" },
  { "CookStatus", W, "exclusive", "釜配方状态（世界购买，D061-6；顺序相关）" },
  { "CauldronWitchcraftCount", W, "sum", "施咒次数（增量相加）" },
  { "FamiliarsUnlocked", W, "once", "使魔解锁算世界（D058-5）" },
  { "ShrineUpgrades", W, "exclusive", "誓约全队统一（D058-6、D068-2）：持锁写入" },
  { "SpentShrinePointsCache", D, W, "誓约点缓存（由 ShrineUpgrades 算出）" },
  { "ActiveShrineBounty", W, "exclusive", "当前混沌试炼（本夜规则，世界）" },
  { "StoredActiveShrineBounty", W, "exclusive", "试炼前保存的誓约（世界）" },
  { "LastRandomBountyKeepsakeName", W, "exclusive", "随机试炼抽到的信物（世界）" },
  { "LastRandomBountyWeaponName", W, "exclusive", "随机试炼抽到的武器（世界）" },
  { "BountiesCompleted", W, "union", "完成的试炼（集合并）" },
  { "ShrineBountiesCompleted", W, "union", "完成的誓约试炼（集合并）" },
  { "PackagedBountyClears", W, "sum", "试炼通关次数（增量相加）" },
  { "PackagedBountyAttempts", W, "sum", "试炼尝试次数（增量相加）" },
  { "PackgedBountyAttempts", W, "sum", "原版数据里的拼写错误路径，无写入（世界）" },
  { "PackagedBountyClearRecordTime", W, "exclusive", "试炼最快时间（世界记录）" },
  { "PackagedBountyClearStreak", W, "exclusive", "试炼连胜（顺序相关）" },
  { "PackagedBountyHighestClearStreak", W, "max", "试炼最高连胜（取最大）" },
  { "RandomBountyClearStreak", W, "exclusive", "随机试炼连胜（顺序相关）" },
  { "RandomBountyHighestClearStreak", W, "max", "随机试炼最高连胜（取最大）" },
  { "QuestsViewed", W, "once", "命运之书已看（主线门槛读它，M0 4.3）" },
  { "QuestsCompleted", W, "once", "命运之书已领（世界写入，D068-3）" },
  { "QuestStatus", W, "exclusive", "任务状态 nil→Unlocked→CashedOut（QuestLogLogic.lua:616/222）；CashedOut 同时发奖（每席一份，D060-2），重复领取会重复发奖，故为互斥：领奖走申请（D068-3）" },
  { "QuestsUpdated", W, "union", "任务更新标记（集合并）" },
  { "GardenPlots", W, "exclusive", "花园地块世界一份（D068-4），同一地块只一人操作" },
  { "GardenLastSeedPlanted", P, nil, "种植界面的默认种子（GardenLogic.lua:124 写，ResourceLogic.lua:448 只作本席界面初选且查本席钱包）" },
  { "Flags", W, "once", "标记表：原版所有写入都是 Flags.X = true（置真不撤销）" },
  { "GamePhase", W, "exclusive", "剧情阶段（世界）" },
  { "GamePhaseRunsRemaining", W, "exclusive", "剧情阶段剩余夜数（世界）" },
  { "StoryResetCount", W, "sum", "剧情重置次数（增量相加）" },
  { "ReachedTrueEnding", W, "once", "达成真结局（一次性）" },
  { "TyphonDefeatedWithStormStop", W, "once", "止风后击败提丰（神话材料只掉一次）" },
  { "TyphonFakeDeathCount", W, "sum", "提丰假死次数（增量相加）" },
  { "TyphonTremorPresentation", W, "once", "提丰震动演出（一次性）" },
  { "IntroducedEagle", W, "once", "鹰的引入（一次性）" },
  { "SkyEntranceIntroduced", W, "once", "天空入口引入（一次性）" },
  { "SkyEntranceInputSuccess", W, "once", "天空入口输入成功（一次性）" },
  { "FatedStatus", W, "exclusive", "命运状态（世界）" },
  { "OlympianFinalBattleAssists", W, "sum", "最终战援助次数（增量相加）" },
  { "LastRemembranceCompletedRunCount", W, "exclusive", "回忆房完成夜数（世界）" },
  { "FrogPetRunCount", W, "sum", "青蛙抚摸夜数（世界；(x or 0) + 1）" },
  { "ActiveLitter", W, "exclusive", "营地的猫（世界对象）" },
  { "ExorcisedNames", W, "union", "驱魔过的亡魂（集合并，任务读）" },
  { "FishCaught", W, "sum", "钓到的鱼（增量相加，任务读）" },
  { "FishingSuccesses", W, "sum", "钓鱼成功次数（增量相加）" },
  { "FishingSuccessesManual", W, "sum", "手动钓鱼成功（增量相加）" },
  { "FishingSuccessesFamiliar", W, "sum", "使魔钓鱼成功（增量相加）" },
  { "FishingFails", W, "sum", "钓鱼失败（增量相加）" },
  { "ExorcismSuccesses", W, "sum", "驱魔成功（增量相加）" },
  { "ExorcismSuccessesManual", W, "sum", "手动驱魔成功（增量相加）" },
  { "ExorcismSuccessesFamiliar", W, "sum", "使魔驱魔成功（增量相加）" },
  { "ExorcismFails", W, "sum", "驱魔失败（增量相加）" },
  { "HarvestSuccesses", W, "sum", "采集成功（增量相加）" },
  { "HarvestSuccessesManual", W, "sum", "手动采集（增量相加）" },
  { "HarvestSuccessesFamiliar", W, "sum", "使魔采集（增量相加）" },
  { "PickaxeSuccesses", W, "sum", "挖矿成功（增量相加）" },
  { "PickaxeSuccessesManual", W, "sum", "手动挖矿（增量相加）" },
  { "PickaxeSuccessesFamiliar", W, "sum", "使魔挖矿（增量相加）" },
  { "ShovelSuccesses", W, "sum", "挖掘成功（增量相加）" },
  { "ShovelSuccessesManual", W, "sum", "手动挖掘（增量相加）" },
  { "ShovelSuccessesFamiliar", W, "sum", "使魔挖掘（增量相加）" },
  { "FieldsRewardFindersActivated", W, "sum", "田野寻宝启动次数（增量相加）" },
  { "UseRecord", W, "sum", "物件使用次数（RecordUse 增量相加；一次性物件读它）" },
  { "AchievementsUnlocked", W, "union", "成就（房主平台，集合并）" },
  { "UnlockedMusicPlayerSongs", W, "union", "点唱机曲目（世界购买，集合并）" },
  { "MusicPlayerSongName", W, "exclusive", "点唱机当前曲目（世界，一首）" },
  { "MusicPlayerPlaylist", W, "exclusive", "点唱机播放列表（世界）" },
  { "EasyModeLevel", W, "sum", "神明模式等级（存档设置，世界；每夜结束加一）" },
  { "EasyModeHadMaxPresentation", W, "once", "神明模式满级演出（一次性）" },
  { "LifetimeRecordsBackCompatChecked", W, "once", "存档补丁标记（一次性）" },
  { "PatchedClearedWithRecords", W, "once", "存档补丁标记（一次性）" },
  { "PatchedCosmeticRefunds", W, "once", "存档补丁标记（一次性）" },
  { "PatchedFinalBossMixers", W, "once", "存档补丁标记（一次性）" },
  { "PatchedHecateAboutChronosBossW01", W, "once", "存档补丁标记（一次性）" },
  { "PatchedPostGigarosMixerIBoss", W, "once", "存档补丁标记（一次性）" },
  { "PatchedRunResults3", W, "once", "存档补丁标记（一次性）" },
  { "PatchedShrineBountyRewards", W, "once", "存档补丁标记（一次性）" },
  { "PatchedSpeechRecords2", W, "once", "存档补丁标记（一次性）" },
  { "RemovedPreTyphonSurfaceRecords", W, "once", "存档补丁标记（一次性）" },
  { "IllegalConversationModification", W, "exclusive", "对白篡改标记（存档保护，世界）" },
  -- World: the nights (RunHistory is the team's history, D025)
  { "RunHistory", W, "exclusive", "夜的历史（EndRun 追加，顺序相关）" },
  { "WeaponHistory", W, "exclusive", "每夜武器历史（随 RunHistory）" },
  { "TotalTime", W, "max", "总时长（单调，取最大）" },
  { "GameplayTime", W, "max", "游戏时长（单调，取最大）" },
  { "NextRunSeed", W, "exclusive", "下一夜种子（世界随机）" },
  { "NextBiomeStateName", W, "exclusive", "下一夜区域状态（世界）" },
  { "BiomeStateRecord", W, "exclusive", "区域状态记录（世界）" },
  { "BiomeVisits", W, "sum", "区域到访次数（增量相加）" },
  { "BiomeMapRecord", W, "union", "到过的地图（集合并）" },
  { "BiomeMusicPlayCounts", W, "sum", "区域音乐计数（增量相加）" },
  { "BiomeMusicLastFirstPlayed", W, "exclusive", "区域音乐上次首播（世界）" },
  { "LocationName", W, "exclusive", "当前位置名（世界）" },
  { "LastDreamStartingBiome", W, "exclusive", "上次梦境起点（世界）" },
  { "LastDreamRunCleared", W, "exclusive", "上次梦境通关（世界）" },
  { "LastSurfaceRunRecord", W, "exclusive", "上次地表夜记录（世界）" },
  { "LastUnderworldRunRecord", W, "exclusive", "上次冥界夜记录（世界）" },
  { "LastKilledByName", W, "exclusive", "上次死于谁（一夜结束，世界）" },
  { "CauseOfDeath", W, "exclusive", "上次死因（世界）" },
  { "CauseOfDeathDisplay", W, "exclusive", "上次死因显示（世界）" },
  { "TimesCleared", W, "sum", "通关次数（增量相加）" },
  { "TimesClearedWeapon", W, "sum", "各武器通关次数（增量相加）" },
  { "ConsecutiveClears", W, "exclusive", "连续通关（顺序相关）" },
  { "ConsecutiveClearsRecord", W, "max", "最高连续通关（取最大）" },
  { "WeaponRecordsClearTime", W, "exclusive", "各武器最快通关（世界记录）" },
  { "WeaponRecordsShrinePoints", W, "max", "各武器最高誓约（取最大）" },
  { "RecordClearedShrineThreshold", W, "max", "誓约门槛记录（取最大）" },
  { "RecordLastClearedShrineReward", W, "exclusive", "上次誓约奖励（世界）" },
  { "ClearedWithWeapons", W, "union", "用过通关的武器（集合并，任务读）" },
  { "ClearedWithAspects", W, "union", "用过通关的形态（集合并）" },
  { "ClearedWithFamiliars", W, "union", "用过通关的使魔（集合并）" },
  { "ClearedWithMetaUpgrades", W, "union", "用过通关的塔罗（集合并）" },
  { "ClearedFullRunWithKeepsakes", W, "union", "用过通关的信物（集合并）" },
  { "DreamRunClearedWithWeapons", W, "union", "梦境通关武器（集合并）" },
  { "LifetimeTraitStats", W, "sum", "祝福终身统计（增量相加）" },
  { "LifetimeWeaponStats", W, "sum", "武器终身统计（增量相加）" },
  { "TraitsTaken", W, "union", "拿过的祝福（集合并，图鉴/任务读）" },
  { "TraitsSeen", W, "union", "见过的祝福（集合并）" },
  { "TraitsSold", W, "sum", "卖出的祝福（增量相加）" },
  { "TraitUses", W, "sum", "祝福使用次数（增量相加）" },
  { "WeaponKills", W, "sum", "各武器击杀（增量相加）" },
  { "EnemyKills", W, "sum", "敌人击杀（增量相加）" },
  { "EnemyEliteAttributeKills", W, "sum", "精英击杀（增量相加）" },
  { "TotalRequiredEnemyKills", W, "sum", "必杀敌人总数（增量相加）" },
  { "SpawnRecord", W, "sum", "刷怪记录（增量相加）" },
  { "WeaponsFiredRecord", W, "sum", "武器发射记录（增量相加）" },
  { "ProjectileRecord", W, "sum", "弹体记录（增量相加）" },
  { "DamageTakenFromRecord", W, "sum", "受伤来源（增量相加）" },
  { "DamageDealtRecord", W, "sum", "伤害记录（增量相加）" },
  { "DamageDealtByHeroRecord", W, "sum", "英雄伤害（增量相加）" },
  { "DamageDealtByEnemiesRecord", W, "sum", "敌人伤害（增量相加）" },
  { "DamageDealtByCharmedEnemiesRecord", W, "sum", "魅惑敌人伤害（增量相加）" },
  { "HealthRecord", W, "sum", "生命来源记录（世界；(x or 0) + n）" },
  { "ActualHealthRecord", W, "sum", "实际回复记录（世界；(x or 0) + n）" },
  { "LastBossHealthBarRecord", W, "exclusive", "守卫血条记录（世界）" },
  { "LastBossDifficultyRecord", W, "exclusive", "守卫难度记录（世界）" },
  { "PolymorphRecord", W, "sum", "变形记录（增量相加）" },
  { "TriggerRecord", W, "sum", "触发记录（增量相加）" },
  { "LootPickups", W, "sum", "奖励拾取次数（第一席领取时记，增量相加）" },
  { "SpellSummons", W, "sum", "召唤物记录（世界；计数）" },
  { "NemesisTakeExitRecord", W, "sum", "复仇女神抢门记录（增量相加）" },
  { "NemesisTakeRoomExitRecord", W, "sum", "复仇女神抢房记录（增量相加）" },
  { "NemesisBetWinnings", W, "sum", "与复仇女神赌注（增量相加）" },
  { "NPCShopItemStolenRecord", W, "sum", "商店被偷记录（增量相加）" },
  { "ErisCurseRewardTaken", W, "union", "厄里斯诅咒奖励（集合并）" },
  { "NightmaresOccurred", W, "sum", "噩梦次数（增量相加）" },
  { "SurfaceShopPurchases", W, "sum", "地表商店购买（增量相加）" },
  { "MusicRecord", W, "sum", "音乐记录（增量相加）" },
  { "MusicEndRecord", W, "sum", "音乐结束记录（增量相加）" },
  { "ScyllaDefeatMusicRecord", W, "union", "斯库拉音乐（集合并）" },
  { "PlayedRandomRunIntroData", W, "union", "夜的开场已播（集合并）" },
  { "PlayedRunOutros", W, "union", "夜的尾声已播（集合并）" },
  { "RemainingRunOutros", W, "exclusive", "尾声剩余队列（按顺序取出）" },
  { "PlayedGhostEavesdroppers", W, "union", "亡魂闲谈已播（集合并）" },
  { "RemainingGhostEavesdroppers", W, "exclusive", "亡魂闲谈剩余队列（按顺序取出）" },
  { "PlayedRunClearMessages", W, "union", "通关信息已播（集合并）" },
  { "RemainingRunClearMessages", W, "exclusive", "通关信息剩余队列（按顺序取出）" },
  { "PlayedQuestInterstitials", W, "union", "任务插画已播（集合并）" },
  { "ReturnedRandomEligibleSourceNames", W, "exclusive", "随机来源轮换（顺序相关）" },
  { "IsDreamRun", W, "exclusive", "原版数据里的路径（实为 CurrentRun 字段），无写入" },
  -- Derived caches (retail recomputes them)
  { "ClearedRunsCache", D, W, "由 RunHistory 算出" },
  { "ClearedUnderworldRunsCache", D, W, "由 RunHistory 算出" },
  { "ClearedSurfaceRunsCache", D, W, "由 RunHistory 算出" },
  { "CompletedRunsCache", D, W, "由 RunHistory 算出" },
  { "ClearedDreamRunsCache", D, W, "由 RunHistory 算出" },
  { "CompletedDreamRunsCache", D, W, "由 RunHistory 算出" },
  { "HighestShrinePointClearUnderworldCache", D, W, "由 RunHistory 算出" },
  { "HighestShrinePointClearSurfaceCache", D, W, "由 RunHistory 算出" },
  { "HighestShrinePointClearDreamCache", D, W, "由 RunHistory 算出" },
  { "HighestRunDepthCache", D, W, "由 RunHistory 算出" },
  { "FastestUnderworldClearTimeCache", D, W, "由 RunHistory 算出" },
  { "FastestSurfaceClearTimeCache", D, W, "由 RunHistory 算出" },
  { "EncountersOccurredCache", D, W, "由 RunHistory 算出" },
  { "EncountersCompletedCache", D, W, "由 RunHistory 算出" },
  { "RoomCountCache", D, W, "由 RunHistory 算出" },
  { "RoomsEntered", W, "sum", "到过房间累计计数（D137 W-11：RunHistory 裁剪与 StoryResetLogic.lua:140 致不可派生）" },
  { "CodexEntriesUnlockedCache", D, W, "由世界记录算出的图鉴解锁数" },
  { "MaxMetaUpgradeCostCache", D, P, "由本席塔罗算出（随席）" },
  { "MetaUpgradeCostCache", D, P, "由本席塔罗算出（随席）" },
  { "MetaUpgradeUnlockedCountCache", D, P, "由本席塔罗算出（随席）" },
  { "MetaUpgradeMaxLevelCountCache", D, P, "由本席塔罗算出（随席）" },
}

-- CurrentRun records that follow their GameState record (the night's copy:
-- NarrativeLogic.lua:356-359 writes both). Every other CurrentRun key is the
-- night's world state (the seat-held hero fields are P4, hack/seat_fields.lua).
local RUN_ROWS = {
  { "TextLinesRecord", "mainline" },
  { "HubTextLinesRecord", "mainline" },
  { "TextLinesChoiceRecord", "mainline" },
  { "SpeechRecord", nil },
  { "SpeechRecordContexts", nil },
  { "NPCInteractions", nil },
  { "GiftRecord", nil },
  { "GiftResourceRecord", nil },
  { "SpecialInteractRecord", nil },
  { "ResourcesGained", "resources" },
  { "ResourcesSpent", "resources" },
  { "ObjectivesCompleted", nil },
  { "WeaponsUnlocked", "tools" },
}

-- Personal keys of the night without a GameState record: the seat's own
-- bookkeeping of the night (checked against retail, hub-local.md §1.3).
-- Third column true: a value, not a record table (a new night starts it at
-- nil; a record table starts empty).
local RUN_PERSONAL = {
  { "NextHeroStartPoint", "本席下一张图的出生点（DeathLoopLogic.lua:293 Hub 内换图写，HubPresentation.lua:4243 读）：Hub 内换图是个人行为（D067/D068）", true },
  { "NextHeroEndPoint", "本席换图的走位终点（与 NextHeroStartPoint 同写）：本席位置", true },
  { "StoredHeroLocation", "本席英雄存放点（换图前记下、回图时读）：本席位置", true },
  { "StoredHeroAngle", "本席英雄存放朝向（同上）", true },
  { "BadgePurchased", "本夜本席买的第几枚徽章（置值，本席界面读）", true },
  { "LineHistory", "本席最近说过的句子（table.insert，选句避重复）：本席对白" },
  { "ScreenViewRecord", "本席打开各界面的次数（计数，本席界面）" },
  { "MapStates", "各图离开时的图状态（RecordMapState：Destroyed、GiftedThisRun、ConversationThisRun、Animation），只在回到同一张图时重放；一夜内回到同一张图只发生在 Hub，Hub 各席本地运行（D068），故随席" },
}

-- World records of the night whose writes commute (D070): retail writes
-- them as `(x[k] or 0) + n` / `x = x + n` (counts and sums; a decrement is a
-- negative increment), `math.max(x, v)` or `x[k] = true` (marks). Found by
-- the tracer (tools/research/seat_trace.lua) and by the commutative-write
-- scan (tools/research/seat_state.lua, which fails on such a key left to
-- RUN_DEFAULT). Every other CurrentRun key is exclusive (RUN_DEFAULT).
local RUN_WORLD = {
  { "ConsumableRecord", "sum", "本夜消耗品使用次数（InteractLogic.lua:976 计数，增量相加）" },
  { "TriggerRecord", "sum", "本夜触发次数（计数）" },
  { "UseRecord", "sum", "本夜物件使用次数（RecordUse 计数）" },
  { "BiomeUseRecord", "sum", "本区域物件使用次数（计数）" },
  { "SpawnRecord", "sum", "本夜刷怪记录（计数）" },
  { "ProjectileRecord", "sum", "本夜弹体记录（计数）" },
  { "WeaponsFiredRecord", "sum", "本夜武器发射（计数）" },
  { "DamageTakenFromRecord", "sum", "本夜受伤来源（伤害累加）" },
  { "DamageDealtByHeroRecord", "sum", "本夜英雄伤害（累加）" },
  { "DamageDealtByEnemiesRecord", "sum", "本夜敌人伤害（累加）" },
  { "DamageDealtByCharmedEnemiesRecord", "sum", "本夜魅惑敌人伤害（累加）" },
  { "NPCShopItemStolenRecord", "sum", "本夜商店被偷（计数）" },
  { "FishCaught", "sum", "本夜钓到的鱼（计数）" },
  { "ExorcisedNames", "sum", "本夜驱魔（计数）" },
  { "ActivationRecord", "once", "本夜激活过的物件（置真）" },
  { "HubPortraitCount", "max", "Hub 肖像数（DeathLoopLogic.lua:324 math.max）" },
  { "HealthRecord", "sum", "本夜生命来源记录（(x or 0) + n）" },
  { "ActualHealthRecord", "sum", "本夜实际回复记录（(x or 0) + n）" },
  { "FishingSuccesses", "sum", "本夜钓鱼成功（计数）" },
  { "FishingSuccessesManual", "sum", "本夜手动钓鱼成功（计数）" },
  { "FishingSuccessesFamiliar", "sum", "本夜使魔钓鱼成功（计数）" },
  { "FishingFails", "sum", "本夜钓鱼失败（计数）" },
  { "ExorcismSuccesses", "sum", "本夜驱魔成功（计数）" },
  { "ExorcismSuccessesManual", "sum", "本夜手动驱魔成功（计数）" },
  { "ExorcismSuccessesFamiliar", "sum", "本夜使魔驱魔成功（计数）" },
  { "ExorcismFails", "sum", "本夜驱魔失败（计数）" },
  { "HarvestSuccesses", "sum", "本夜采集成功（计数）" },
  { "HarvestSuccessesManual", "sum", "本夜手动采集成功（计数）" },
  { "HarvestSuccessesFamiliar", "sum", "本夜使魔采集成功（计数）" },
  { "PickaxeSuccesses", "sum", "本夜采矿成功（计数）" },
  { "PickaxeSuccessesManual", "sum", "本夜手动采矿成功（计数）" },
  { "PickaxeSuccessesFamiliar", "sum", "本夜使魔采矿成功（计数）" },
  { "ShovelSuccesses", "sum", "本夜挖掘成功（计数）" },
  { "ShovelSuccessesManual", "sum", "本夜手动挖掘成功（计数）" },
  { "ShovelSuccessesFamiliar", "sum", "本夜使魔挖掘成功（计数）" },
  { "BiomeHarvestPointsSeen", "sum", "本区域出现过的采集点（计数，刷点上限读）" },
  { "ToolElementsSpawned", "sum", "本夜刷出的工具元素（计数）" },
  { "ActiveBountyClears", "sum", "本夜誓约悬赏清除（计数）" },
  { "BiomeBoonSkipCount", "sum", "本区域跳过祝福次数（ShrineLogic.lua:921 加一）" },
  { "BiomeStateChangeCount", "sum", "本区域状态切换次数（计数）" },
  { "BiomeMusicPlayCounts", "sum", "本区域曲目播放次数（计数）" },
  { "MusicRecord", "sum", "本夜曲目播放（计数）" },
  { "MusicEndRecord", "sum", "本夜曲目结束（计数）" },
  { "EnemyKills", "sum", "本夜击杀（计数）" },
  { "NemesisTakeExitRecord", "sum", "复仇女神抢门记录（计数）" },
  { "NemesisTakeRoomExitRecord", "sum", "复仇女神抢房间门记录（计数）" },
  { "NumGhostGroupsActive", "sum", "活动幽魂组数（加一减一）" },
  { "NumSubRoomsSpawned", "sum", "本夜生成的子房间数（计数）" },
  { "PoseidonDoubleRewardCount", "sum", "波塞冬双倍奖励次数（计数）" },
  { "RemainingClockworkGoals", "sum", "发条目标剩余数（减一）" },
  { "RoomCreations", "sum", "本夜各房间生成次数（计数）" },
  { "ShadeMercsCollected", "sum", "本夜收集的亡魂佣兵（计数）" },
  { "TraitCache", "sum", "本夜获得过的祝福（计数）" },
  { "TraitsSold", "sum", "本夜卖出的祝福（计数）" },
  { "WellShopPurchases", "sum", "本夜井商店各物品购买（计数）" },
  { "WellPurchases", "sum", "本夜井商店购买次数（计数）" },
  { "SurfaceShopPurchases", "sum", "本夜地表商店购买（计数，与 GameState 同名记录同写）" },
  { "GameplayTime", "sum", "本夜游戏时间（累加）" },
  { "TotalTime", "sum", "本夜总时间（累加）" },
  { "BiomeTime", "sum", "本区域时间（累加；RoomLogic.lua:1211 先夹到 0 以上）" },
}

-- Derived values of the night: recomputed by the retail code that writes
-- them, never sent (third column: the partition of their inputs).
local RUN_DERIVED = {
  { "BlockTimerFlags", W, "计时器暂停标记：动作内加了又删，净变化为空" },
  { "ErisCurseDamageMultiplierDisplay", W, "由 ErisCurseDamageMultiplier 算出的显示值（ShrineLogic.lua:825）" },
}

-- CurrentRun tables with per-entry rows (the table itself stays the night's
-- world state): classify("CurrentRun.CurrentRoom", "UseRecord") and
-- classify("CurrentRun.CurrentRoom.UseRecord") answer the entry.
local RUN_ENTRIES = {
  CurrentRoom = {
    { "UseRecord", W, "sum", "本房间物件使用次数（InteractLogic.lua:298，与 GameState/CurrentRun.UseRecord 同一次计数）" },
    { "AcquiredSlot", D, W, "最近获得祝福的槽位（TraitLogic.lua:487 只写，原版无读）" },
    { "EliteAttributeCount", W, "sum", "本房间精英词缀数（计数）" },
    { "EncountersCleared", W, "sum", "本房间清掉的遭遇（计数）" },
    { "LastStandsUsed", W, "sum", "本房间用掉的复活（按复活名计数；英雄自己的计数在 CurrentRun.Hero）" },
    { "MusicRecord", W, "sum", "本房间曲目播放（计数）" },
    { "MusicEndRecord", W, "sum", "本房间曲目结束（计数）" },
    { "NemesisTakeExitRecord", W, "sum", "本房间复仇女神抢门（计数）" },
    { "NemesisTakeRoomExitRecord", W, "sum", "本房间复仇女神抢房间门（计数）" },
    { "PrometheusFireWavesHit", W, "sum", "本房间普罗米修斯火浪命中（计数）" },
    { "RoomCreations", W, "sum", "本房间生成次数（计数）" },
    { "StoreItemsPurchased", W, "sum", "本房间商店购买（计数）" },
    { "TraitsSold", W, "sum", "本房间卖出的祝福（计数）" },
  },
}

-- Built indexes.
SeatState.GAME = {}   -- key -> row
SeatState.RUN = {}    -- key -> row
SeatState.ORDER = { GameState = {}, CurrentRun = {} }
for _, r in ipairs(ROWS) do
  local row = { table = "GameState", key = r[1], part = r[2], why = r[4], split = r[5] }
  if r[2] == D then row.of = r[3] else row.merge = r[3] end
  assert(SeatState.GAME[r[1]] == nil, "duplicate row " .. r[1])
  SeatState.GAME[r[1]] = row
  table.insert(SeatState.ORDER.GameState, r[1])
end
for _, r in ipairs(RUN_ROWS) do
  local base = assert(SeatState.GAME[r[1]] or (r[1] == "HubTextLinesRecord" and SeatState.GAME.TextLinesRecord)
    or (r[1] == "ResourcesGained" and SeatState.GAME.LifetimeResourcesGained)
    or (r[1] == "ResourcesSpent" and SeatState.GAME.LifetimeResourcesSpent), "run row without a GameState row " .. r[1])
  SeatState.RUN[r[1]] = { table = "CurrentRun", key = r[1], part = P, split = r[2],
    why = "本夜的 " .. base.key .. "（随 GameState 同名记录）" }
  table.insert(SeatState.ORDER.CurrentRun, r[1])
end
for _, r in ipairs(RUN_PERSONAL) do
  SeatState.RUN[r[1]] = { table = "CurrentRun", key = r[1], part = P, why = r[2], scalar = r[3] or nil }
  table.insert(SeatState.ORDER.CurrentRun, r[1])
end
for _, r in ipairs(RUN_WORLD) do
  assert(SeatState.RUN[r[1]] == nil, "duplicate run row " .. r[1])
  SeatState.RUN[r[1]] = { table = "CurrentRun", key = r[1], part = W, merge = r[2], why = r[3] }
  table.insert(SeatState.ORDER.CurrentRun, r[1])
end
for _, r in ipairs(RUN_DERIVED) do
  assert(SeatState.RUN[r[1]] == nil, "duplicate run row " .. r[1])
  SeatState.RUN[r[1]] = { table = "CurrentRun", key = r[1], part = D, of = r[2], why = r[3] }
  table.insert(SeatState.ORDER.CurrentRun, r[1])
end
for _, name in ipairs({ "CurrentRoom" }) do
  assert(SeatState.RUN[name] == nil, "duplicate run row " .. name)
  local row = { table = "CurrentRun", key = name, part = W, merge = "exclusive", entries = {}, entryOrder = {},
    why = "本夜的世界状态（当前房间；逐项见下）" }
  for _, e in ipairs(RUN_ENTRIES[name]) do
    local entry = { table = "CurrentRun." .. name, key = e[1], part = e[2], why = e[4] }
    if e[2] == D then entry.of = e[3] else entry.merge = e[3] end
    row.entries[e[1]] = entry
    row.entryOrder[#row.entryOrder + 1] = e[1]
  end
  SeatState.RUN[name] = row
  table.insert(SeatState.ORDER.CurrentRun, name)
end
SeatState.RUN_DEFAULT = { table = "CurrentRun", key = "*", part = W, merge = "exclusive",
  why = "本夜的世界状态（房间、遭遇、奖励）由权威运行；随席的英雄字段见 P4" }

-- tbl: "GameState.X" | "CurrentRun.X" | "X". Returns part, merge, row.
-- key: an entry of a split table (nil = the table level; a split table
-- answers "personal" with row.split set).
function SeatState.classify(tbl, key)
  local root, name = tostring(tbl):match("^(%a+)%.(.+)$")
  if not root then root, name = "GameState", tbl end
  local row
  if root == "CurrentRun" then
    -- an entry row, by a dotted name ("CurrentRoom.UseRecord") or by key
    local top, sub = name:match("^([%w_]+)%.([%w_]+)$")
    local parent = SeatState.RUN[top or name]
    local entry = parent and parent.entries and parent.entries[sub or key]
    if entry then row = entry; key = nil
    else row = SeatState.RUN[name] or SeatState.RUN_DEFAULT end
  elseif root == "GameState" then row = SeatState.GAME[name]
  end
  if not row then return nil, nil, nil end
  if row.part == D then return D, row.of, row end
  if key ~= nil and row.split then
    local split = SeatState.SPLITS[row.split]
    if split.world(key) then return W, split.merge, row end
  end
  return row.part, row.merge, row
end

-- The partition a value of row lives in: "personal" or "world".
local function home(row) return row.part == D and row.of or row.part end
SeatState.home = home

-- Personal top-level keys (swapped whole), in a stable order.
function SeatState.personalKeys(root)
  local out = {}
  for _, key in ipairs(SeatState.ORDER[root]) do
    local row = (root == "GameState" and SeatState.GAME or SeatState.RUN)[key]
    if home(row) == P then out[#out + 1] = key end
  end
  return out
end

local function deepcopy(v, seen)
  if type(v) ~= "table" then return v end
  seen = seen or {}
  if seen[v] then return seen[v] end
  local out = {}
  seen[v] = out
  for k, x in next, v do out[deepcopy(k, seen)] = deepcopy(x, seen) end
  return out
end
SeatState.deepcopy = deepcopy

-- Raw iteration (a seat table may carry the forwarding metatable).
local function entries(t)
  local mt = getmetatable(t)
  local pairsFn = mt and mt.__pairs
  if pairsFn then return pairsFn(t) end
  return next, t, nil
end

local function splitPart(row, t, wantWorld)
  if type(t) ~= "table" then return wantWorld and nil or deepcopy(t) end
  local split = SeatState.SPLITS[row.split]
  local out = {}
  for k, v in entries(t) do
    if (split.world(k) == true) == wantWorld then out[k] = deepcopy(v) end
  end
  return out
end

-- The personal partition of a GameState / CurrentRun pair (deep copy):
-- { GameState = { key = value }, CurrentRun = { key = value } }.
function SeatState.extract(gs, run)
  local out = { GameState = {}, CurrentRun = {} }
  for root, src in pairs({ GameState = gs, CurrentRun = run }) do
    if type(src) == "table" then
      local rows = root == "GameState" and SeatState.GAME or SeatState.RUN
      for _, key in ipairs(SeatState.personalKeys(root)) do
        local row = rows[key]
        if row.split then out[root][key] = splitPart(row, src[key], false)
        else out[root][key] = deepcopy(src[key]) end
      end
    end
  end
  return out
end

-- The world partition (deep copy): every GameState key that is not
-- personal (unknown keys included: they are not anyone's), the world
-- entries of split tables, and the CurrentRun keys that are not personal.
function SeatState.worldOf(gs, run)
  local out = { GameState = {}, CurrentRun = {} }
  for root, src in pairs({ GameState = gs, CurrentRun = run }) do
    if type(src) == "table" then
      local rows = root == "GameState" and SeatState.GAME or SeatState.RUN
      for key, value in entries(src) do
        local row = rows[key]
        if row and home(row) == P then
          if row.split then out[root][key] = splitPart(row, value, true) end
        else
          out[root][key] = deepcopy(value)
        end
      end
    end
  end
  return out
end

-- A retail-shaped GameState and CurrentRun from a world and one seat's
-- personal partition (deep copies; split tables merged).
function SeatState.compose(world, personal)
  local result = {}
  for _, root in ipairs({ "GameState", "CurrentRun" }) do
    local w, p = world and world[root], personal and personal[root]
    if w ~= nil or p ~= nil then
      local t = deepcopy(w or {})
      for key, value in pairs(p or {}) do
        local row = (root == "GameState" and SeatState.GAME or SeatState.RUN)[key]
        if row and row.split and type(value) == "table" then
          local merged = type(t[key]) == "table" and t[key] or {}
          for k, v in pairs(value) do merged[k] = deepcopy(v) end
          t[key] = merged
        else
          t[key] = deepcopy(value)
        end
      end
      result[root] = t
    end
  end
  return result.GameState, result.CurrentRun
end

-- Canonical text of a value: tables with keys sorted by type then value,
-- numbers in %.17g, so equal values give equal text whatever the insertion
-- order (D069-3). Functions and userdata are written as their type.
-- Strings by their bytes: Lua's `<` on strings is the C strcoll of the
-- process locale, which differs between processes (the game collates case
-- insensitively, offline Lua bytewise; D065 windows may run other languages),
-- and a canonical text must not (D088 live run 2: a closure the authority
-- made failed its digest offline because NPCInteractions/NewKeepsakeItem sorted
-- the other way).
local function bytesLess(a, b)
  local n = math.min(#a, #b)
  for i = 1, n do
    local x, y = a:byte(i), b:byte(i)
    if x ~= y then return x < y end
  end
  return #a < #b
end
local function keyLess(a, b)
  local ta, tb = type(a), type(b)
  if ta ~= tb then return bytesLess(ta, tb) end
  if ta == "number" then return a < b end
  if ta == "string" then return bytesLess(a, b) end
  if ta == "boolean" then return (a and 1 or 0) < (b and 1 or 0) end
  return bytesLess(tostring(a), tostring(b))
end
local function enc(v, out, depth)
  local t = type(v)
  if t == "nil" then out[#out + 1] = "n"
  elseif t == "boolean" then out[#out + 1] = v and "T" or "F"
  elseif t == "number" then
    if v == math.floor(v) and v > -2^53 and v < 2^53 then out[#out + 1] = ("i%d"):format(v)
    else out[#out + 1] = ("d%.17g"):format(v) end
  elseif t == "string" then out[#out + 1] = ("s%d:%s"):format(#v, v)
  elseif t == "table" then
    assert(depth < 64, "encode: nesting deeper than 64 (a cycle?)")
    local keys = {}
    for k in entries(v) do keys[#keys + 1] = k end
    table.sort(keys, keyLess)
    out[#out + 1] = "{"
    for _, k in ipairs(keys) do
      enc(k, out, depth + 1)
      out[#out + 1] = "="
      enc(v[k], out, depth + 1)
      out[#out + 1] = ";"
    end
    out[#out + 1] = "}"
  else out[#out + 1] = "?" .. t end
end
function SeatState.encode(value)
  local out = {}
  enc(value, out, 0)
  return table.concat(out)
end

-- 32-bit FNV-1a in plain arithmetic (Lua 5.2 in game, 5.3 offline: no
-- shared bit operator), xor done byte-wise.
local function xor8(a, b)
  local r, bit = 0, 1
  for _ = 1, 8 do
    local x, y = a % 2, b % 2
    if x ~= y then r = r + bit end
    a, b, bit = (a - x) / 2, (b - y) / 2, bit * 2
  end
  return r
end
local function fnv(s, basis)
  local h = basis
  for i = 1, #s do
    local low = h % 256
    h = h - low + xor8(low, s:byte(i))
    -- h * 16777619 mod 2^32 = (h * 2^24 + h * 403) mod 2^32
    h = ((h % 256) * 16777216 + h * 403) % 4294967296
  end
  return h
end
SeatState.fnv1a32 = function(s) return fnv(s, 2166136261) end

-- Two FNV-1a passes (standard basis, and a second basis) as 16 hex digits.
function SeatState.digest(value)
  local s = type(value) == "string" and value or SeatState.encode(value)
  return ("%08x%08x"):format(fnv(s, 2166136261), fnv(s, 3735928559))
end

-- Reach (D073): what an action can actually read and write. personal keys
-- are reached only by their seat; world keys by everyone (global) unless
-- they stand on one map (the garden plots of Hub_Main: DeathLoopData.lua:4083
-- HubGardenPlot in Hub_Main's obstacles).
-- (GardenPlots is global: every map load's DoPatches iterates it, PatchLogic.lua:52,
-- and the world clock writes it on any map, GardenLogic.lua:160; serialcheck 2026-12-02.)
function SeatState.reach(row)
  if row.part == "display" then return "display" end
  if home(row) == P then return "personal" end
  return "global"
end

-- Display data (D073): what other seats see of a seat (eventually
-- consistent, not part of synchronization): never in GameState.
SeatState.DISPLAY = {
  { "position", "他席位置（快照/中转，最终一致）" }, { "facing", "他席朝向" },
  { "animation", "他席动作与动画（D041 由状态推出）" }, { "costume", "他席外观" }, { "nameplate", "他席名牌" },
}

-- Versioned deltas for streaming (D074). A partition (or any value of the
-- shape { root = { top = value } }) changes by ops at the "table + key" grain:
--   { op = "set", path = { root, top [, entry] }, value = <deep copy> }
--   { op = "del", path = { root, top [, entry] } }
-- diff(old, new) gives the ops that turn old into new; apply(base, ops)
-- returns a new value (base is not changed). chunk(ops, meta) packs them into
-- parts of at most meta.maxBytes encoded bytes, each { v, base, i, n, ops }
-- (sendable on its own, any order); assemble(parts) gives the ops back or
-- nil and the missing part numbers. A version becomes visible only by its
-- commit mark { v, base, digest } (commit(value, v, base)): the receiver
-- applies the assembled ops to its copy of version `base` and publishes the
-- result only when its digest equals the mark's (verify).
local function same(a, b)
  if type(a) ~= type(b) then return false end
  if type(a) ~= "table" then return a == b end
  return SeatState.encode(a) == SeatState.encode(b)
end
function SeatState.diff(old, new)
  old, new = old or {}, new or {}
  local ops = {}
  local roots = {}
  for r in pairs(old) do roots[r] = true end
  for r in pairs(new) do roots[r] = true end
  local rootList = {}
  for r in pairs(roots) do rootList[#rootList + 1] = r end
  table.sort(rootList, keyLess)
  for _, root in ipairs(rootList) do
    local o, n = old[root] or {}, new[root] or {}
    local tops = {}
    for k in entries(o) do tops[k] = true end
    for k in entries(n) do tops[k] = true end
    local topList = {}
    for k in pairs(tops) do topList[#topList + 1] = k end
    table.sort(topList, keyLess)
    for _, top in ipairs(topList) do
      local ov, nv = o[top], n[top]
      if nv == nil then
        if ov ~= nil then ops[#ops + 1] = { op = "del", path = { root, top } } end
      elseif type(ov) == "table" and type(nv) == "table" then
        local keys = {}
        for k in entries(ov) do keys[k] = true end
        for k in entries(nv) do keys[k] = true end
        local keyList = {}
        for k in pairs(keys) do keyList[#keyList + 1] = k end
        table.sort(keyList, keyLess)
        for _, k in ipairs(keyList) do
          local a, b = ov[k], nv[k]
          if b == nil then ops[#ops + 1] = { op = "del", path = { root, top, k } }
          elseif not same(a, b) then ops[#ops + 1] = { op = "set", path = { root, top, k }, value = deepcopy(b) } end
        end
      elseif not same(ov, nv) then
        ops[#ops + 1] = { op = "set", path = { root, top }, value = deepcopy(nv) }
      end
    end
  end
  return ops
end

function SeatState.apply(base, ops)
  local out = deepcopy(base or {})
  for _, op in ipairs(ops or {}) do
    local root, top, k = op.path[1], op.path[2], op.path[3]
    out[root] = out[root] or {}
    if k == nil then
      out[root][top] = op.op == "set" and deepcopy(op.value) or nil
    else
      if type(out[root][top]) ~= "table" then out[root][top] = {} end
      out[root][top][k] = op.op == "set" and deepcopy(op.value) or nil
    end
  end
  return out
end

function SeatState.chunk(ops, meta)
  meta = meta or {}
  local maxBytes = meta.maxBytes or 4096
  local parts, cur, size = {}, {}, 0
  for _, op in ipairs(ops) do
    local n = #SeatState.encode(op)
    if #cur > 0 and size + n > maxBytes then parts[#parts + 1] = cur; cur, size = {}, 0 end
    cur[#cur + 1] = op
    size = size + n
  end
  if #cur > 0 or #parts == 0 then parts[#parts + 1] = cur end
  local out = {}
  for i, list in ipairs(parts) do out[i] = { v = meta.version, base = meta.base, i = i, n = #parts, ops = list } end
  return out
end

function SeatState.assemble(parts)
  local byIndex, n, v, base = {}, nil, nil, nil
  for _, part in ipairs(parts or {}) do
    if n == nil then n, v, base = part.n, part.v, part.base end
    if part.n ~= n or part.v ~= v or part.base ~= base then return nil, "mixed versions" end
    byIndex[part.i] = part
  end
  if n == nil then return nil, "no parts" end
  local missing, ops = {}, {}
  for i = 1, n do
    local part = byIndex[i]
    if not part then missing[#missing + 1] = i
    else for _, op in ipairs(part.ops) do ops[#ops + 1] = op end end
  end
  if #missing > 0 then return nil, "missing " .. table.concat(missing, ",") end
  return ops, v, base
end

function SeatState.commit(value, v, base) return { v = v, base = base, digest = SeatState.digest(value) } end
function SeatState.verify(value, mark) return type(mark) == "table" and SeatState.digest(value) == mark.digest end

-- Rows for tools/research/seat_state.tsv (graphview input, D070/D071/D073):
-- { table, key, part, merge, of, where, why, reach, layer }. key "*" = the
-- table level.
-- sites: optional { ["GameState.X"] = "File.lua:line" } (the retail scan).
function SeatState.rows(sites)
  sites = sites or {}
  local out = {}
  local function add(t, k, part, merge, of, where, why, reach, layer)
    out[#out + 1] = { table = t, key = k, part = part, merge = merge or "", of = of or "", where = where or "", why = why or "",
      reach = reach or "", layer = layer or "" }
  end
  local mergeWhy = {
    sum = "增量相加，任意顺序结果相同", union = "集合并，任意顺序结果相同", max = "单调值取最大，任意顺序结果相同",
    once = "一次性置值，重复写幂等", exclusive = "不可交换：需读版本校验或租约（D070-3）",
  }
  for _, root in ipairs({ "GameState", "CurrentRun" }) do
    local rows = root == "GameState" and SeatState.GAME or SeatState.RUN
    for _, key in ipairs(SeatState.ORDER[root]) do
      local row = rows[key]
      local why = row.why
      if row.merge then why = why .. "；" .. mergeWhy[row.merge] end
      add(root .. "." .. key, "*", row.part, row.merge, row.of, sites[root .. "." .. key], why, SeatState.reach(row))
      for _, k in ipairs(row.entryOrder or {}) do
        local e = row.entries[k]
        add(root .. "." .. key, k, e.part, e.merge, e.of, sites[root .. "." .. key .. "." .. k] or sites[root .. "." .. key],
          e.why .. (e.merge and ("；" .. mergeWhy[e.merge]) or ""), SeatState.reach(e))
      end
      if row.split then
        local split = SeatState.SPLITS[row.split]
        local keys = {}
        if row.split == "resources" then keys = SeatState.WORLD_RESOURCES
        elseif row.split == "mainline" then for k in pairs(mainline) do keys[#keys + 1] = k end
        elseif row.split == "tools" then keys = SeatState.TOOLS or {} end
        table.sort(keys)
        for _, k in ipairs(keys) do
          add(root .. "." .. key, k, W, split.merge, nil, sites[root .. "." .. key], split.why .. "；" .. mergeWhy[split.merge],
            "global")
        end
      end
    end
  end
  add("CurrentRun", "*", W, "exclusive", nil, "RunLogic.lua:RunStateInit", SeatState.RUN_DEFAULT.why .. "；" .. mergeWhy.exclusive,
    "global")
  for _, d in ipairs(SeatState.DISPLAY) do
    add("Display.Seat", d[1], "display", nil, nil, "H2T snap2/hubPeers", d[2], "display", "display")
  end
  return out
end

-- D137 §5.1c: StoryResetCount epoch-based merge for W-01 / W-05 / W-08 world tables.
-- Higher StoryResetCount epoch replaces lower epoch (handling non-monotonic resets).
function SeatState.mergeEpoch(localTbl, incomingTbl)
  local le = type(localTbl) == "table" and tonumber(localTbl.epoch) or 0
  local re = type(incomingTbl) == "table" and tonumber(incomingTbl.epoch) or 0
  if re > le then return deepcopy(incomingTbl), "replaced_higher_epoch" end
  if re < le then return deepcopy(localTbl), "kept_higher_epoch" end
  local out = deepcopy(localTbl or {})
  for k, v in pairs(incomingTbl or {}) do
    if k ~= "epoch" then
      if type(v) == "table" then
        out[k] = type(out[k]) == "table" and out[k] or {}
        for sk, sv in pairs(v) do
          if out[k][sk] == nil or sv == true then out[k][sk] = deepcopy(sv) end
        end
      elseif out[k] == nil then
        out[k] = v
      end
    end
  end
  out.epoch = le
  return out, "merged_same_epoch"
end

return SeatState
