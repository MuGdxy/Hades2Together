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

-- CreateUpgradeChoiceButton's trait data for one row, CurrentRun.Hero = the seat.
local function buttonData(g, loot, item)
  local hero = SeatContext.taskHero(g)
  if item.Type == "TransformingTrait" and type(item.SecondaryItemName) == "string" then
    -- Retail UpgradeChoiceLogic.lua:350-380: curse carries blessing in OnExpire.TraitData.
    local blessing = g.GetProcessedTraitData({ Unit = hero, TraitName = item.ItemName, Rarity = item.Rarity })
    local curse = g.GetProcessedTraitData({ Unit = hero, TraitName = item.SecondaryItemName, Rarity = item.Rarity })
    curse.OnExpire = curse.OnExpire or {}
    curse.OnExpire.TraitData = blessing
    curse.TraitTitle = "ChaosCombo_" .. tostring(curse.Name) .. "_" .. tostring(blessing.Name)
    if type(g.SetTraitTextData) == "function" then
      pcall(g.SetTraitTextData, blessing)
      pcall(g.SetTraitTextData, curse)
    end
    local data = type(g.DeepCopyTable) == "function" and g.DeepCopyTable(curse) or curse
    if type(g.GetExtractData) == "function" then
      data.ExtractData = data.ExtractData or {}
      for _, value in pairs(g.GetExtractData(blessing) or {}) do
        if value.ExtractAs then data.ExtractData[value.ExtractAs] = blessing[value.ExtractAs] end
      end
    end
    return data
  end
  local data = g.GetProcessedTraitData({ Unit = hero, TraitName = item.ItemName, Rarity = item.Rarity })
  local stackNum = 0
  if not data.BlockStacking and g.IsGodTrait(item.ItemName) and not loot.IgnoreStackBoost then
    if item.StackNum then
      stackNum = item.StackNum
    else
      local maxRank = g.GetTotalHeroTraitValue("MaxBonusBoonRankWeighted")
      local distribution = g.GetHeroTraitValues("MaxBonusBoonRankDistribution", { First = true })[1]
      if not g.IsEmpty(distribution) and not g.IsEmpty(distribution[maxRank]) then
        stackNum = g.GetRandomValueFromWeightedList(distribution[maxRank])
      else
        stackNum = g.RandomInt(0, maxRank)
      end
      if g.IsFateValid() and g.GetTotalHeroTraitValue("FatedBoonLevelBonus") > 0 then
        stackNum = stackNum + g.GetTotalHeroTraitValue("FatedBoonLevelBonus") + 1
      end
    end
  end
  if item.TraitToReplace ~= nil then
    data.TraitToReplace, data.OldRarity = item.TraitToReplace, item.OldRarity
    local newNum = g.GetTraitCount(hero, { Name = item.TraitToReplace }) + g.GetTotalHeroTraitValue("ExchangeLevelBonus")
    if newNum > 1 then
      data = g.GetProcessedTraitData({ Unit = hero, TraitName = item.ItemName, StackNum = newNum, Rarity = item.Rarity,
        RarityMultiplier = data.RarityMultiplier })
      data.TraitToReplace = item.TraitToReplace
    end
  elseif stackNum > 0 and not loot.StackOnly then
    data = g.GetProcessedTraitData({ Unit = hero, TraitName = item.ItemName, Rarity = item.Rarity, StackNum = stackNum })
  end
  return data
end

local function draw(g, source, previous)
  local loot = lootCopy(g, source)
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
        roll.data[item.ItemName] = buttonData(g, loot, item)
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
