-- A seat's share of a boon opportunity (D001/D025: every seat its own
-- roll, claimed once), drawn and granted by retail functions in that seat's
-- context (D047 P2): CurrentRun.Hero is the seat's hero table while retail
-- runs, so every lookup, requirement, rarity bonus, exchange and grant side
-- effect applies to that seat exactly as it does to the primary.
--
--   draw    a per-seat copy of the loot (CreateLoot, RoomLogic.lua:2240) and
--           retail SetTraitsOnLoot (TraitLogic.lua:1760), or the reroll call of
--           RerollBoonLoot (UpgradeChoiceLogic.lua:706); the rows retail would
--           block (CreateBoonLootButtons, UpgradeChoiceLogic.lua:152-161);
--           the button data of every row (CreateUpgradeChoiceButton,
--           UpgradeChoiceLogic.lua:141-196).
--   grant   the hero part of HandleUpgradeChoiceSelection
--           (UpgradeChoiceLogic.lua:940-970): RemoveWeaponTrait for an
--           exchange, AddTraitToHero, CheckNewTraitManaReserveShrineUpgrade;
--           a StackOnly loot (pom) levels the held trait (IncreaseTraitLevel,
--           UpgradeChoiceLogic.lua:958-962).
--
-- The draw uses a private random stream (Guest.stream) in place of the world
-- RNG, so a seat's roll is its own and leaves the world sequence untouched.
-- Not taken per seat (world or presentation parts of the menu): the banning
-- shrine's BannedTraits, LogUpgradeChoice, CurrentRun.PickedTraits, codex
-- unlocks, double boon/reward chances and the menu presentation. The world
-- part of the first claim (exit unlock, LootPickups) is hack/stock_boon.lua's.
local SeatContext = import("hack/seat_context.lua")
local AuthSink = import("hack/auth_sink.lua")
local Guest = {}

function Guest.stream(salt, room, offer, seat, round)
  local seed = 1
  for _, n in ipairs({ salt, room, offer, seat, round }) do
    for c in (tostring(n) .. "/"):gmatch(".") do seed = (seed * 131 + c:byte()) % 2147483647 end
  end
  seed = math.max(seed, 1)
  return function()
    seed = (seed * 48271) % 2147483647
    return (seed - 1) / 2147483646
  end
end

-- The retail Rng interface (RandomLogic.lua) over a private stream.
local function seatRng(random)
  local rng = {}
  function rng:Random(a, b)
    if a and b then return a + math.floor(random() * (b - a + 1)) end
    if a then return 1 + math.floor(random() * a) end
    return random()
  end
  function rng:RandomGaussian()
    local u = math.max(random(), 1e-12)
    return math.sqrt(-2 * math.log(u)) * math.cos(2 * math.pi * random())
  end
  return rng
end

-- f(...) with retail's world RNG (GetGlobalRng, read by RandomChance,
-- RandomInt, GetRandomValue, RemoveRandomValue ... when no rng is passed)
-- replaced by `rng`. Synchronous: nothing in a draw waits.
local function withRng(g, rng, f, ...)
  local original = g.GetGlobalRng
  g.GetGlobalRng = function() return rng end
  local results = table.pack(pcall(f, ...))
  g.GetGlobalRng = original
  if not results[1] then error(results[2], 0) end
  return table.unpack(results, 2, results.n)
end

-- The per-instance fields CreateLoot copies onto a new loot object.
local INSTANCE = { "StackNum", "ExchangeOnlyFromLootName", "IgnoreRoomRarityBonus", "BoughtFromShop" }

local function lootCopy(g, source)
  local data = type(g.LootData) == "table" and g.LootData[source.Name]
  assert(type(data) == "table", "no LootData for " .. tostring(source.Name))
  local loot = g.DeepCopyTable(data)
  for _, key in ipairs(INSTANCE) do
    if source[key] ~= nil then loot[key] = source[key] end
  end
  return loot
end

-- B10: run retail CreateUpgradeChoiceButton (UpgradeChoiceLogic.lua:280-673)
-- directly inside AuthSink.runHeadless to build button.Data for one rolled row
-- in the seat's context (preserving TransformingTrait, MaxBonusBoonRankWeighted,
-- MaxBonusBoonRankDistribution, FatedBoonLevelBonus, ExchangeLevelBonus, and
-- StackOnly rarity resolution without hand-copying retail's 54-line formula).
local function headlessUpgradeScreen(loot)
  local empty = {}
  return {
    Components = {},
    BlockedIndexes = {},
    Source = loot,
    ButtonSpacingY = 0, ButtonOffsetX = 0,
    IconOffsetX = 0, IconOffsetY = 0, PinOffsetX = 0, PinOffsetY = 0,
    ExchangeIconScale = 1, ExchangeIconOffsetX = 0, ExchangeIconOffsetY = 0,
    ExchangeFlashSpeed = 0, ExchangeFlashMinFraction = 0, ExchangeFlashMaxFraction = 0, ExchangeFlashColor = empty,
    TooltipOffsetX = 0, LineHeight = 0, QuestIconOffsetX = 0, QuestIconOffsetY = 0,
    PurchaseButton = {}, RarityBackingAnimations = {}, Highlight = {},
    Icon = { Scale = 1 }, Frame = {}, ExchangeSymbol = { OffsetX = 0, OffsetY = 0 },
    RarityText = {}, TitleText = {}, DescriptionText = {},
    StatLineLeft = {}, StatLineRight = {}, FlavorText = {},
    ElementIcon = { XShift = 0, YShift = 0 },
  }
end

local BUTTON_SINKS = {
  AddInteractBlock = true,
  TraitLockedPresentation = true,
  GetTraitTooltipTitle = true,
  GetTraitFrame = true,
  GetTraitTooltip = true,
  HasActiveQuestForName = true,
  IsBoonRequiredForPins = true,
  IsBoonPinned = true,
  SetInteractProperty = true,
  CreateTextBox = true,
  CreateTextBoxWithFormat = true,
  ModifyTextBox = true,
  CreateAnimation = true,
  SetAnimation = true,
  SetAlpha = true,
  Flash = true,
  Attach = true,
  AttachLua = true,
  thread = true,
}

local function buttonData(g, loot, item, index)
  if type(rawget(g, "CreateUpgradeChoiceButton")) ~= "function" then
    return { Name = item.ItemName, Rarity = item.Rarity }
  end
  local screen = headlessUpgradeScreen(loot)
  local savedCX, savedCY = g.ScreenCenterX, g.ScreenCenterY
  if savedCX == nil then g.ScreenCenterX = 0 end
  if savedCY == nil then g.ScreenCenterY = 0 end
  local gs = type(g.GameState) == "table" and g.GameState or nil
  local savedSeen = gs and gs.TraitsSeen or nil
  local savedFlags = gs and gs.Flags or nil
  local savedTaken = gs and gs.TraitsTaken or nil
  if gs then
    gs.TraitsSeen = {} -- isolate: rolling options for a seat must not dirty GameState.TraitsSeen
    if gs.Flags == nil then gs.Flags = {} end
    if gs.TraitsTaken == nil then gs.TraitsTaken = {} end
  end
  local savedElem = g.TraitElementData
  local elemFallback = setmetatable({}, {
    __index = function(_, k)
      return (type(savedElem) == "table" and savedElem[k]) or { Icon = "" }
    end,
  })
  g.TraitElementData = elemFallback

  local nextCompId = 0
  local extraSinks = {}
  for k, v in pairs(BUTTON_SINKS) do extraSinks[k] = v end
  if type(g.SetTraitTextData) ~= "function" or type(g.PercentFormatNamesLookup) ~= "table" then
    extraSinks.SetTraitTextData = true
  end

  local ok, button = pcall(AuthSink.runHeadless, g, {
    skipWaits = true,
    extraSinks = extraSinks,
    overrides = {
      CreateScreenComponent = function()
        nextCompId = nextCompId - 1
        return { Id = nextCompId }
      end,
    },
  }, g.CreateUpgradeChoiceButton, screen, loot, index or 1, item, {})

  g.TraitElementData = savedElem
  if gs then
    gs.TraitsSeen = savedSeen
    if savedFlags == nil then gs.Flags = nil end
    if savedTaken == nil then gs.TraitsTaken = nil end
  end
  if savedCX == nil then g.ScreenCenterX = nil end
  if savedCY == nil then g.ScreenCenterY = nil end
  if not ok then error(button, 0) end
  return button.Data
end

local function draw(g, source, previous)
  local loot = lootCopy(g, source)
  if loot.StackOnly and loot.StackNum == nil then loot.StackNum = 1 end
  if previous then
    local names = {}
    for _, name in ipairs(previous.all) do names[#names + 1] = name end
    g.SetTraitsOnLoot(loot, { BoonRaritiesOverride = previous.chances, IgnoreAllRarityBonus = true,
      IgnoreRoomRarityBonus = true, ExclusionNames = { g.GetRandomValue(names) } })
  else
    g.SetTraitsOnLoot(loot)
  end
  local items = loot.UpgradeOptions or {}
  local blocked = {}
  for i = 1, #items do blocked[#blocked + 1] = i end
  for _ = 1, g.CalcNumLootChoices(loot) do g.RemoveRandomValue(blocked) end
  local isBlocked = {}
  for _, index in pairs(blocked) do isBlocked[index] = true end
  local roll = { options = {}, all = {}, rarities = {}, data = {}, chances = loot.RarityChances, loot = loot }
  for index, item in ipairs(items) do
    if (item.Type == "Trait" or item.Type == "TransformingTrait") and type(item.ItemName) == "string" then
      roll.all[#roll.all + 1] = item.ItemName
      if not isBlocked[index] then
        roll.options[#roll.options + 1] = item.ItemName
        roll.data[item.ItemName] = buttonData(g, loot, item, index)
        roll.rarities[item.ItemName] = roll.data[item.ItemName].Rarity or item.Rarity
      end
    end
  end
  if #roll.options == 0 then
    -- Retail offers FallbackGold here (a world reward of the primary's menu).
    return { reason = "no eligible boon for this seat (retail fallback gold)", all = roll.all, chances = roll.chances }
  end
  return roll
end

-- The seat's roll for one opportunity and round, or { reason = ... }.
-- `unit` is the seat's hero table; previous is the roll being rerolled.
function Guest.roll(game, g, run, offer, unit, salt, room, seat, round, previous)
  local random = Guest.stream(salt, room, offer.id, seat, round)
  local s = game:SeatContext()
  local ok, result = pcall(SeatContext.scoped, s, run, unit, withRng, g, seatRng(random), draw, g, offer.source, previous)
  if ok then return result end
  return { reason = tostring(result):gsub("%s+", " "):sub(1, 160) }
end

local function grant(g, data, loot, quiet)
  if loot.StackOnly then
    local hero = SeatContext.taskHero(g)
    local held = hero.TraitDictionary and hero.TraitDictionary[data.Name] and hero.TraitDictionary[data.Name][1]
    assert(held, "the seat holds no " .. tostring(data.Name) .. " to level")
    -- Retail replaces the trait with a leveled copy and returns it.
    return g.IncreaseTraitLevel(held, loot.StackNum)
  end
  local args = { TraitData = data, FromLoot = true }
  if quiet then args.SkipAddToHUD, args.SkipNewTraitHighlight = true, true end
  if data.TraitToReplace then
    g.RemoveWeaponTrait(data.TraitToReplace, { Silent = quiet or nil })
  else
    args.PreProcessedForDisplay = true
  end
  local trait = g.AddTraitToHero(args)
  g.CheckNewTraitManaReserveShrineUpgrade(trait, { IsGodLoot = loot.GodLoot or loot.TreatAsGodLootByShops })
  return trait
end

-- Grants the rolled row `name` to the seat's hero table in its context and
-- returns the trait retail added. quiet: skip the HUD trait add (a D-class
-- presentation of the authority window; the guest's own window shows it).
-- id: the receipt's instance id (retail AddTraitData keeps a preset Id; its
-- own GetTraitUniqueId can repeat across seats within one frame).
function Guest.grant(game, g, run, unit, roll, name, quiet, id)
  local data = roll.data and roll.data[name]
  if not data then return nil, "option was not rolled for this seat" end
  if id ~= nil and not (roll.loot and roll.loot.StackOnly) then data.Id = id end
  local s = game:SeatContext()
  local ok, trait = pcall(SeatContext.scoped, s, run, unit, grant, g, data, roll.loot, quiet)
  if not ok then return nil, tostring(trait):gsub("%s+", " "):sub(1, 160) end
  local expected = data.Name or name
  if type(trait) ~= "table" or trait.Name ~= expected then return nil, "retail grant returned no trait" end
  return trait
end

return Guest
