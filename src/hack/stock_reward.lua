-- Reward pickup and boon choice for any seat (D037: CLI and the control page
-- call these; a seat's Use and the retail interaction run the same function).
--
-- Stock call chain (Content/Scripts, Steam v1.143476):
--   pickup   engine use event -> OnUsed handler (InteractLogic.lua:303-353):
--            RecordUse, RunEventsGeneric(OnUseEvents), OnUsedGameStateRequirements,
--            then CallFunctionName(usee.OnUsedFunctionName, usee, usee.OnUsedFunctionArgs, user)
--            boon/hammer/pom loot: OnUsedFunctionName = "UseLoot" (LootData.lua:23)
--              UseLoot (InteractLogic.lua:621) -> HandleLootPickup (693): UseableOff,
--              CurrentLootData = loot -> OpenUpgradeChoiceMenu (UpgradeChoiceLogic.lua:2):
--              ScreenAnchors.ChoiceScreen, CreateBoonLootButtons (113) -> HandleScreenInput
--            room consumable (MaxHealthDrop, resources, gold ...): OnUsedFunctionName =
--              "UseConsumableItem" (ConsumableData.lua, InteractLogic.lua:979): effect on
--              CurrentRun.Hero, RoomRequiredObjects[id] = nil, Destroy, then
--              CheckRoomExitsReady -> UnlockRoomExits (InteractLogic.lua:1147-1150)
--   choice   HandleScreenInput (UILogic.lua:883) waits on "ScreenInput<screen.Name>",
--            resolves the pressed component and calls its OnPressedFunctionName:
--            HandleUpgradeChoiceSelection (UpgradeChoiceLogic.lua:940) -> AddTraitToHero
--            (TraitLogic.lua:471) -> RoomRequiredObjects[source] = nil -> CloseUpgradeChoiceScreen
--            (1073) -> CheckRoomExitsReady (RoomLogic.lua:3100) -> UnlockRoomExits (3778)
--
-- Every seat is the same (D049): a tracked boon drop gives each seat its own,
-- independently rolled share (hack/stock_boon.lua, hack/guest_boon.lua),
-- opened by `take` (or the seat's Use) and claimed by `choose` through
-- Game:ClaimBoon; any other stock pickup (consumables, hammer, pom ...) runs
-- the stock OnUsed body in the taking seat's context, and a retail menu it
-- opens answers that seat.
local MpApi = import("gameplay/mp_api.lua")
local Session = import("protocol/session.lua")
local Boon = import("gameplay/boon.lua")
local StockBoon = import("hack/stock_boon.lua")
local GuestBoon = import("hack/guest_boon.lua")
local Shares = import("gameplay/shares.lua")
local SeatContext = import("hack/seat_context.lua")
local AuthSink = import("hack/auth_sink.lua")
local Reward = {}

local function seatOf(game, seat)
  local session = game.session
  if not session or not Session.isAuthority(session) then return nil, "requires the local authority" end
  if not Session.validSeat(seat, Session.capacity(session)) or not session.slots[seat] then
    return nil, "seat " .. tostring(seat) .. " is not in the roster"
  end
  local unit = game:SeatHero(seat)
  if type(unit) ~= "table" or not unit.ObjectId then return nil, "seat " .. seat .. " has no bound hero" end
  return unit
end

local function currentLoad(game, g)
  local run = g.CurrentRun
  return run and run.CurrentRoom and game:LoadedRoom(run.CurrentRoom)
end

local function costly(object)
  for _, amount in pairs(type(object.ResourceCosts) == "table" and object.ResourceCosts or {}) do
    if type(amount) == "number" and amount > 0 then return true end
  end
  return false
end

-- Stock pickup objects in this room: required room objects and loot with a
-- stock use handler that the engine still has.
local function pickups(g, load)
  local map, rows, seen = g.MapState or {}, {}, {}
  local function consider(id, object)
    if seen[id] or type(object) ~= "table" or object.ObjectId ~= id or type(object.Name) ~= "string"
      or type(object.OnUsedFunctionName) ~= "string" then return end
    local loot = type(g.LootObjects) == "table" and g.LootObjects[id] == object
    local consumable = type(map.ActiveObstacles) == "table" and map.ActiveObstacles[id] == object
    local shared = Shares.find(load, id) ~= nil
    if not loot and not consumable then return end
    if not shared and not loot and not (type(map.RoomRequiredObjects) == "table" and map.RoomRequiredObjects[id] == object) then
      return
    end
    if g.IdExists({ Id = id }) ~= true then return end
    seen[id] = true
    rows[#rows + 1] = { id = id, object = object, name = object.Name,
      kind = StockBoon.isBoonLoot(g, object) and "boon" or loot and "loot" or "consumable",
      useable = g.IsUseable({ Id = id }) == true, cost = costly(object),
      required = type(map.RoomRequiredObjects) == "table" and map.RoomRequiredObjects[id] == object }
  end
  for id, object in pairs(type(map.RoomRequiredObjects) == "table" and map.RoomRequiredObjects or {}) do consider(id, object) end
  for id, object in pairs(type(g.LootObjects) == "table" and g.LootObjects or {}) do consider(id, object) end
  -- A non-boon room reward some seats took stays for the others (D062,
  -- hack/seat_use.lua); it no longer holds the room.
  for _, record in ipairs(Shares.list(load, "pickup")) do
    local object = record.object
    if object and map.ActiveObstacles and map.ActiveObstacles[object.ObjectId] == object then
      consider(object.ObjectId, object)
    end
  end
  table.sort(rows, function(a, b) return a.id < b.id end)
  return rows
end

-- The seat's shares of loot opportunities in this room, newest first (a
-- standing offer's share is drawn on first use: the room reward's and the
-- registered ones, lead 1B).
local function seatShares(game, g, load, seat)
  for _, offer in ipairs(StockBoon.offers(g, load)) do StockBoon.share(game, g, load, seat, offer) end
  local shares = {}
  local claims = load and Shares.list(load, "loot") or {}
  for i = #claims, 1, -1 do
    local reward = claims[i]
    local member = reward.shares and reward.shares[seat]
    if member then
      local offer = StockBoon.offerFor(g, load, reward) or load.boonOffer
      local objectId = offer and offer.id == reward.id and offer.objectId or nil
      shares[#shares + 1] = { reward = reward, member = member, objectId = objectId,
        entry = reward.seats and reward.seats[seat] }
    end
  end
  return shares
end

-- A tracked loot drop's world object belongs to the shares, not to a pickup.
local function tracked(g, load, id)
  local offer = load.boonOffer
  return (offer ~= nil and offer.objectId == id) or (load.lootOffers ~= nil and load.lootOffers[id] ~= nil)
end

-- The standing loot offers whose share `seat` takes as another kind (lead 1B).
local function ownKindOffers(g, load, seat)
  local out = {}
  for _, offer in ipairs(StockBoon.offers(g, load)) do
    local record = offer.reward or StockBoon.reward(load)
    if record and Shares.otherKind(record, seat) then out[#out + 1] = { offer = offer, record = record } end
  end
  return out
end

local function rollText(roll)
  if roll.reason then return nil, roll.reason end
  return roll.options or {}
end

-- Lines: first a header, then two-space indented rows.
function Reward.list(game, seat)
  local unit, reason = seatOf(game, seat)
  if not unit then return nil, reason end
  local g = rom.game
  local load = currentLoad(game, g)
  if not load then return nil, "no loaded room" end
  game:SyncRoomOffers() -- observe the stock object and open every seat's share first
  local lines = {}
  local function add(line) lines[#lines + 1] = "  " .. line end
  -- A loot reward whose share for this seat is another kind (lead 1B).
  for _, own in ipairs(ownKindOffers(g, load, seat)) do
    local kind = Shares.kind(own.record, seat)
    add(("reward id=%d type=consumable name=%s seatKind=%s object=%s state=%s"):format(own.offer.objectId,
      tostring(kind), tostring(kind), tostring(own.record.kind),
      kind == Shares.NONE and "none" or Shares.taken(own.record, seat) and "taken" or "available"))
  end
  for _, share in ipairs(seatShares(game, g, load, seat)) do
    local entry, member = share.entry, share.member
    local state = entry and entry.consumed and "consumed" or member.taken and "open" or "available"
    add(("reward id=%s type=%s name=%s share=seat%d round=%d state=%s%s"):format(
      tostring(share.objectId or ("offer" .. share.reward.id)),
      StockBoon.isBoonLoot(g, { Name = share.reward.kind }) and "boon" or "loot", tostring(share.reward.kind), seat, member.round,
      state, entry and entry.consumed and (" choice=" .. entry.consumed) or ""))
    if member.taken and not (entry and entry.consumed) then
      local roll = member.rolls[member.round]
      local options, why = rollText(roll)
      if not options then add("menu unavailable reason=" .. tostring(why)) end
      for _, name in ipairs(options or {}) do
        add(("option name=%s rarity=%s"):format(name, tostring(roll.rarities and roll.rarities[name])))
      end
    end
  end
  for _, row in ipairs(pickups(g, load)) do
    if not tracked(g, load, row.id) then
      -- A room reward consumable's record (its per-seat kinds, lead 1B).
      local share = Shares.find(load, row.id)
      if not share and row.required and row.kind == "consumable" then share = game:PickupRecord(load, row.object) end
      local taken = {}
      for _, other in ipairs(share and share.order or {}) do taken[#taken + 1] = other end
      local own = share and Shares.otherKind(share, seat) and Shares.kind(share, seat)
      add(("reward id=%d type=%s name=%s useable=%s required=%s cost=%s taken=%s state=%s%s"):format(row.id, row.kind,
        own or row.name, tostring(row.useable), tostring(row.required), tostring(row.cost),
        #taken > 0 and table.concat(taken, ",") or "none", share and Shares.taken(share, seat) and "taken" or "available",
        own and (" seatKind=" .. own .. " object=" .. row.name) or ""))
    end
  end
  for _, held in ipairs(StockBoon.readHeld(unit) or {}) do
    add(("held name=%s rarity=%s stacks=%d"):format(held.name, held.rarity, held.stacks))
  end
  local header = ("seat=%d room=%s hero=%d"):format(seat, tostring(load.id), unit.ObjectId)
  return header, lines
end

-- Retail HandleLootPickup (InteractLogic.lua:714-718) & EventPresentation
-- (1357-1368) record the loot use and run loot history once per drop.
-- When mainline pickup dialogue plays, RecordUse MUST run AFTER PlayTextLines:
-- TrialUpgrade lines like ChaosAboutChronosNightmare01_B require
-- PathFalse = { "CurrentRun", "UseRecord", "TrialUpgrade" } inside PlayTextLines.
local function recordLootPickup(game, g, unit, seat, share)
  local source = share.reward.object
  if share.reward.pickupRecorded or type(source) ~= "table" then return end
  share.reward.pickupRecorded = seat
  local s = type(game.SeatContext) == "function" and game:SeatContext() or nil
  local function record()
    if source.ManualRecordUse and type(g.RecordUse) == "function" and source.ObjectId ~= nil then
      pcall(g.RecordUse, source.ObjectId, source.Name)
    end
    local run = g.CurrentRun
    if type(run) == "table" and type(source.Name) == "string" then
      if type(run.LootTypeHistory) == "table" then
        run.LootTypeHistory[source.Name] = (run.LootTypeHistory[source.Name] or 0) + 1
      end
      if type(run.LootBiomeRecord) == "table" then
        run.LootBiomeRecord[source.Name] = (run.LootBiomeRecord[source.Name] or 0) + 1
      end
    end
  end
  if s and SeatContext.active(s) and g.CurrentRun and g.CurrentRun.Hero ~= unit then
    SeatContext.scoped(s, g.CurrentRun, unit, record)
  else
    record()
  end
end

-- Retail LootPickupPresentation (EventPresentation.lua:1326-1368) picks pickup
-- dialogue on the loot before opening the choice menu; play mainline pickup
-- lines (e.g. ApolloFirstPickUp, ChaosAboutChronosNightmare01/_B) once as a
-- shared team dialogue with the taking seat as initiator (no gather), then
-- record use and open that seat's boon share when it ends.
local function pickupMainlineLines(game, g, unit, seat, source)
  if type(source) ~= "table" or source.BlockTextLines then return nil end
  if type(game.TalkMainlineDialogue) ~= "function" or type(g.PlayTextLines) ~= "function" then return nil end
  local function pick()
    if type(source.NextInteractLines) == "table" then
      if source.RecheckConversationOnLootPickup and type(g.IsTextLineEligible) == "function"
        and not g.IsTextLineEligible(g.CurrentRun, source, source.NextInteractLines) then
        source.NextInteractLines = nil
      else
        return source.NextInteractLines, true
      end
    end
    if type(source.InteractTextLineSets) == "table" and type(g.GetRandomEligibleTextLines) == "function" then
      local prio = type(g.GetNarrativeDataValue) == "function"
        and g.GetNarrativeDataValue(source, "InteractTextLinePriorities") or nil
      return g.GetRandomEligibleTextLines(source, source.InteractTextLineSets, prio), false
    end
  end
  local textLines, fromNext
  local s = type(game.SeatContext) == "function" and game:SeatContext() or nil
  if type(game.InSeatContext) == "function" then
    local ok, a, b = pcall(game.InSeatContext, game, seat, pick)
    if ok then textLines, fromNext = a, b end
  elseif s and SeatContext.active(s) and g.CurrentRun and g.CurrentRun.Hero ~= unit then
    textLines, fromNext = SeatContext.scoped(s, g.CurrentRun, unit, pick)
  else
    textLines, fromNext = pick()
  end
  if type(textLines) == "table" and type(textLines.Name) == "string" and game:TalkMainlineDialogue(textLines.Name) then
    return textLines, fromNext
  end
  return nil
end

function Reward.take(game, seat, id)
  local unit, reason = seatOf(game, seat)
  if not unit then return nil, reason end
  local g = rom.game
  local load = currentLoad(game, g)
  if not load then return nil, "no loaded room" end
  game:SyncRoomOffers()
  -- The visible loot reward taken as another kind (lead 1B): the retail
  -- consumable of the seat's kind (Game:UseOwnKind), no options.
  for _, own in ipairs(ownKindOffers(g, load, seat)) do
    local offer, record = own.offer, own.record
    if offer.objectId == id or ("offer" .. record.id) == tostring(id) then
      if Shares.taken(record, seat) then return nil, "already-taken seat=" .. seat end
      local result, why = StockBoon.takeOwnKind(game, seat, load, offer)
      if not result then return nil, why end
      return ("started handler=UseConsumableItem name=%s type=consumable %s"):format(tostring(Shares.kind(record, seat)), result)
    end
  end
  for _, share in ipairs(seatShares(game, g, load, seat)) do
    if share.objectId == id or ("offer" .. share.reward.id) == tostring(id) then
      if share.entry and share.entry.consumed then
        return nil, "already-taken choice=" .. share.entry.consumed
      end
      if share.reward.pickupTalking then
        return nil, "pickup dialogue in progress"
      end
      local options, why = rollText(share.member.rolls[share.member.round])
      if not options then return nil, "no options for this seat: " .. tostring(why) end
      local offer = share.objectId and StockBoon.offerOf(g, load, share.objectId) or StockBoon.offerFor(g, load, share.reward)
      if not share.reward.pickupTalked and not (offer and offer.dialoguePlayed) then
        local source = (offer and offer.source) or share.reward.object
        local textLines, fromNext = pickupMainlineLines(game, g, unit, seat, source)
        if textLines then
          if offer then offer.dialoguePlayed = true end
          if fromNext then source.NextInteractLines = nil end
          share.reward.pickupTalking = true
          local function playPickup()
            g.CurrentLootData = source
            local ok, err = pcall(g.PlayTextLines, source, textLines, { ScreenArgs = { SkipQuestStatusCheck = true } })
            recordLootPickup(game, g, unit, seat, share)
            share.reward.pickupTalking = nil
            share.reward.pickupTalked = textLines.Name
            share.member.taken = true
            if not ok then error(err, 0) end
          end
          local s = type(game.SeatContext) == "function" and game:SeatContext() or nil
          local function launch()
            if type(g.thread) ~= "function" then
              if s and SeatContext.active(s) and g.CurrentRun and g.CurrentRun.Hero ~= unit then
                return SeatContext.scoped(s, g.CurrentRun, unit, playPickup)
              end
              return playPickup()
            end
            if type(game.ThreadInSeatContext) == "function" then
              return game:ThreadInSeatContext(seat, playPickup)
            end
            if s and SeatContext.active(s) and g.CurrentRun and g.CurrentRun.Hero ~= unit then
              return SeatContext.scoped(s, g.CurrentRun, unit, g.thread, playPickup)
            end
            return g.thread(playPickup)
          end
          if type(game.RunSeatEvent) == "function" then game:RunSeatEvent(seat, launch) else launch() end
          return "talking name=" .. tostring(share.reward.kind) .. " lines=" .. tostring(textLines.Name)
        end
      end
      recordLootPickup(game, g, unit, seat, share)
      share.member.taken = true
      return "opened name=" .. tostring(share.reward.kind) .. " options=" .. table.concat(options, ",")
    end
  end
  local target
  for _, row in ipairs(pickups(g, load)) do if row.id == id and not tracked(g, load, id) then target = row end end
  if not target then return nil, "no reward " .. tostring(id) .. " for seat " .. seat end
  local share = Shares.find(load, id)
  if share and Shares.taken(share, seat) then return nil, "already-taken seat=" .. seat end
  if not target.useable then return nil, "stock object is not useable (already taken?)" end
  if unit.IsDead or game:SeatIsDown(seat) then return nil, "hero is down" end
  if type(g[target.object.OnUsedFunctionName]) ~= "function" then
    return nil, "unknown stock handler " .. target.object.OnUsedFunctionName
  end
  -- The same function as the seat's Use (hack/seat_use.lua): a non-boon room
  -- reward is one per seat (D062), any other pickup is the taker's; the
  -- retail OnUsed body runs as a retail task in the seat's context.
  local result, why = game:SeatUse(seat, id)
  if not result then return nil, why end
  if type(game.NoteSeatGrant) == "function" then pcall(game.NoteSeatGrant, game, seat, target.name) end
  return ("started handler=%s name=%s type=%s %s"):format(target.object.OnUsedFunctionName, target.name, target.kind, result)
end

-- Open boon/hammer/pom share of `seat` in the current loaded room as snap2
-- own.boon state (D041, guestui), or nil when none is open.
function Reward.openBoon(game, seat)
  local g = rom.game
  local load = currentLoad(game, g)
  if not load or load.room.Leaving then return nil end
  for _, share in ipairs(seatShares(game, g, load, seat)) do
    local entry, member = share.entry, share.member
    if member.taken and not (entry and entry.consumed) then
      local roll = member.rolls and member.rolls[member.round]
      local options = roll and rollText(roll)
      if options and #options > 0 then
        local opts = {}
        for _, name in ipairs(options) do
          if #opts >= 8 then break end
          local data = roll.data and roll.data[name]
          local rarity = roll.rarities and roll.rarities[name] or (data and data.Rarity)
          local level = data and type(data.StackNum) == "number" and data.StackNum >= 1 and math.floor(data.StackNum) or nil
          local rep = data and type(data.TraitToReplace) == "string" and data.TraitToReplace or nil
          opts[#opts + 1] = { n = name, r = rarity, l = level, rep = rep }
        end
        if #opts > 0 then
          return {
            op = ("%d/%d/%d"):format(load.id, share.reward.id, member.round),
            loot = share.reward.kind,
            stack = roll.loot and roll.loot.StackOnly == true or nil,
            opts = opts,
          }
        end
      end
    end
  end
  return nil
end

local function deepCopy(value, seen)
  if type(value) ~= "table" then return value end
  seen = seen or {}
  if seen[value] then return seen[value] end
  local out = {}
  seen[value] = out
  for k, v in pairs(value) do
    out[deepCopy(k, seen)] = deepCopy(v, seen)
  end
  return out
end

local function buildRollFromUpgradeOptions(loot, upgradeOptions, fallbackChances)
  if type(upgradeOptions) ~= "table" or #upgradeOptions == 0 then return nil end
  local roll = {
    options = {},
    all = {},
    rarities = {},
    data = {},
    chances = (type(loot) == "table" and loot.RarityChances) or fallbackChances,
    loot = loot,
  }
  local seen = {}
  for _, item in ipairs(upgradeOptions) do
    if type(item) == "table" then
      local name = item.ItemName or item.Name
      local itemType = item.Type
      if type(name) == "string" and name ~= "" and not seen[name]
        and (itemType == nil or itemType == "Trait" or itemType == "TransformingTrait") then
        seen[name] = true
        local rarity = type(item.Rarity) == "string" and item.Rarity or "Common"
        roll.all[#roll.all + 1] = name
        roll.options[#roll.options + 1] = name
        roll.rarities[name] = rarity
        roll.data[name] = {
          Name = name,
          Rarity = rarity,
          StackNum = item.StackNum,
          TraitToReplace = item.TraitToReplace,
        }
      end
    end
  end
  if #roll.options == 0 then return nil end
  return roll
end

local function heroHasTraitName(unit, name)
  if type(unit) ~= "table" or type(name) ~= "string" then return false end
  if type(unit.TraitDictionary) == "table" and type(unit.TraitDictionary[name]) == "table"
    and next(unit.TraitDictionary[name]) ~= nil then
    return true
  end
  for _, tr in ipairs(type(unit.Traits) == "table" and unit.Traits or {}) do
    if (type(tr) == "table" and tr.Name == name) or tr == name then return true end
  end
  return false
end

local function drawRerollPool(game, g, load, reward, source, unit, seat, nextRound, prevRoll)
  local lootName = (type(source) == "table" and source.Name) or reward.kind
  local lootDef = (type(g.LootData) == "table" and type(lootName) == "string" and g.LootData[lootName])
    or (type(source) == "table" and source)
    or (type(prevRoll) == "table" and prevRoll.loot)
  if type(lootDef) ~= "table" then return nil end
  local rawPool, seenPool = {}, {}
  for _, key in ipairs({ "PriorityUpgrades", "WeaponUpgrades", "Traits" }) do
    for _, name in ipairs(type(lootDef[key]) == "table" and lootDef[key] or {}) do
      if type(name) == "string" and name ~= "" and not seenPool[name] and not heroHasTraitName(unit, name) then
        seenPool[name] = true
        rawPool[#rawPool + 1] = name
      end
    end
  end
  if #rawPool == 0 then return nil end
  local prevOptions = (type(prevRoll) == "table" and (prevRoll.options or prevRoll.all)) or {}
  local prevSet = {}
  for _, name in ipairs(prevOptions) do prevSet[name] = true end
  local pool = {}
  for _, name in ipairs(rawPool) do
    if not prevSet[name] then pool[#pool + 1] = name end
  end
  if #pool == 0 and #prevOptions > 0 then
    local excludeOne = prevOptions[1]
    for _, name in ipairs(rawPool) do
      if name ~= excludeOne then pool[#pool + 1] = name end
    end
  end
  if #pool == 0 then return nil end
  local targetCount = math.max(1, math.min(#pool, (#prevOptions > 0 and #prevOptions or 3)))
  local rnd = GuestBoon.stream(game.guestBoonSeed or 1, load.id, reward.id, seat, nextRound)
  local available = {}
  for i = 1, #pool do available[i] = pool[i] end
  local upgradeOptions = {}
  for _ = 1, targetCount do
    if #available == 0 then break end
    local idx = 1 + math.floor(rnd() * #available)
    if idx < 1 then idx = 1 elseif idx > #available then idx = #available end
    local chosen = table.remove(available, idx)
    upgradeOptions[#upgradeOptions + 1] = { ItemName = chosen, Type = "Trait", Rarity = "Common" }
  end
  return buildRollFromUpgradeOptions(deepCopy(lootDef), upgradeOptions, type(prevRoll) == "table" and prevRoll.chances or nil)
end

-- D137 W7-B (Astra Major #4): Reroll an active, open, unconsumed boon offer for `seat`.
-- Validates offer match and NumRerolls >= 1, draws replacement options without mutating
-- the active offer on failure, and only decrements NumRerolls + bumps round/op on success.
function Reward.reroll(game, g, seat, offerOp)
  if type(g) == "number" and (seat == nil or type(seat) == "string" or type(seat) == "number") then
    offerOp = seat
    seat = g
    g = type(rom) == "table" and rom.game or nil
  end
  g = g or (type(rom) == "table" and rom.game or nil)
  local unit, reason = seatOf(game, seat)
  if not unit then return nil, reason end
  if type(g) ~= "table" then return nil, "no_game" end
  local load = currentLoad(game, g)
  if not load or (type(load.room) == "table" and load.room.Leaving) then
    return nil, "stale_offer"
  end
  if type(game.SyncRoomOffers) == "function" then
    pcall(game.SyncRoomOffers, game)
  end

  local matchedShare = nil
  for _, share in ipairs(seatShares(game, g, load, seat)) do
    local entry, member = share.entry, share.member
    local scope = ("%d/%d/%d"):format(load.id, share.reward.id, member.round)
    local opMatch = (offerOp == nil) or (offerOp == scope)
      or (type(offerOp) == "number" and share.objectId == offerOp)
    if opMatch and member.taken and not (entry and entry.consumed) and not share.reward.pickupTalking then
      matchedShare = share
      break
    end
  end
  if not matchedShare then
    return nil, "stale_offer"
  end

  local member = matchedShare.member
  local reward = matchedShare.reward
  if member.slot ~= game.session.slots[seat] or member.unit ~= unit or unit.ObjectId ~= member.actorId then
    return nil, "stale_offer"
  end
  local offer = matchedShare.objectId and StockBoon.offerOf(g, load, matchedShare.objectId)
    or StockBoon.offerFor(g, load, reward)
  local source = (offer and offer.source) or reward.object
  if type(source) == "table" and (source.BlockReroll == true or source.CanReroll == false) then
    return nil, "reroll_blocked"
  end
  local lootName = (type(source) == "table" and source.Name) or reward.kind
  local rerollCosts = type(g.RerollCosts) == "table" and g.RerollCosts or nil
  local baseCost
  if lootName == "WeaponUpgrade" then
    baseCost = (rerollCosts and tonumber(rerollCosts.Hammer)) or -1
  else
    baseCost = (rerollCosts and tonumber(rerollCosts.Boon)) or 1
  end
  if baseCost < 0 then
    return nil, "reroll_blocked"
  end
  local reuseIncrement = (rerollCosts and tonumber(rerollCosts.ReuseIncrement)) or 1
  local targetKey = (type(source) == "table" and source.ObjectId)
    or matchedShare.objectId
    or (offer and offer.objectId)
    or (offer and offer.id)
    or reward.id

  local function execute()
    local run = type(g.CurrentRun) == "table" and g.CurrentRun or nil
    local room = (run and type(run.CurrentRoom) == "table" and run.CurrentRoom)
      or (type(load.room) == "table" and load.room)
      or nil

    -- Retail UpgradeChoiceLogic.lua:225: check PanelRerollMetaUpgrade when retail
    -- trait data & HeroHasTrait are loaded (preserving lightweight offline mocks).
    if type(g.HeroHasTrait) == "function"
      and type(g.TraitData) == "table" and type(g.TraitData.PanelRerollMetaUpgrade) == "table" then
      local okHas, hasMeta = pcall(g.HeroHasTrait, "PanelRerollMetaUpgrade")
      if okHas and not hasMeta then
        return nil, "reroll_blocked"
      end
    end

    -- Retail UpgradeChoiceLogic.lua:240-244 & InteractLogic.lua:1322-1333:
    -- cost = baseCost + priorSpent, where priorSpent respects both per-seat isolation
    -- on shared rewards and external/retail CurrentRoom.SpentRerolls[targetKey].
    local roomSpent = (room and type(room.SpentRerolls) == "table" and targetKey ~= nil and tonumber(room.SpentRerolls[targetKey])) or 0
    load._h2tSpentRerollsByTarget = load._h2tSpentRerollsByTarget or {}
    local seatMap = (targetKey ~= nil) and load._h2tSpentRerollsByTarget[targetKey] or nil
    local memberSpent, totalRecorded = 0, 0
    if type(seatMap) == "table" then
      memberSpent = tonumber(seatMap[seat]) or 0
      for _, v in pairs(seatMap) do
        totalRecorded = totalRecorded + (tonumber(v) or 0)
      end
    end
    local externalDelta = math.max(0, roomSpent - totalRecorded)
    local priorSpent = memberSpent + externalDelta
    local cost = baseCost + priorSpent
    if cost < 0 then
      return nil, "reroll_blocked"
    end

    local numRerolls = run and tonumber(run.NumRerolls) or 0
    if numRerolls < cost then
      return nil, "no_rerolls"
    end

    local prevRoll = member.rolls and member.rolls[member.round] or nil
    local nextRound = (tonumber(member.round) or 1) + 1
    local prevAll = {}
    if type(prevRoll) == "table" then
      for _, name in ipairs(prevRoll.all or prevRoll.options or {}) do
        prevAll[#prevAll + 1] = name
      end
    end
    local prevForDraw = {
      all = prevAll,
      options = (type(prevRoll) == "table" and prevRoll.options) or prevAll,
      chances = (type(prevRoll) == "table" and prevRoll.chances)
        or (type(source) == "table" and source.RarityChances) or nil,
    }

    local newRoll, alreadySpent, alreadyBumpedSpent, drawErr = nil, false, false, nil

    -- Path 1: full retail GuestBoon.roll (SetTraitsOnLoot + CalcNumLootChoices + seat RNG)
    if type(g.SetTraitsOnLoot) == "function" and type(g.DeepCopyTable) == "function"
      and type(g.CalcNumLootChoices) == "function" and type(g.GetRandomValue) == "function"
      and type(g.RemoveRandomValue) == "function" and type(g.LootData) == "table"
      and type(source) == "table" and type(g.LootData[source.Name]) == "table" then
      local rollOffer = offer or { id = reward.id, source = source }
      local rolled = GuestBoon.roll(game, g, run, rollOffer, unit, game.guestBoonSeed or 1, load.id, seat, nextRound, prevForDraw)
      if type(rolled) == "table" and not rolled.reason and type(rolled.options) == "table" and #rolled.options > 0 then
        newRoll = rolled
      else
        drawErr = (type(rolled) == "table" and rolled.reason) or "reroll_failed"
      end
    -- Path 2: direct SetTraitsOnLoot (headless / lightweight retail mock)
    elseif type(g.SetTraitsOnLoot) == "function" then
      local baseLoot = (type(g.LootData) == "table" and type(source) == "table" and g.LootData[source.Name])
        or source or (type(prevRoll) == "table" and prevRoll.loot) or { Name = reward.kind }
      local lootCopy = deepCopy(baseLoot)
      local exclusions = nil
      if #prevAll > 0 then
        if type(g.GetRandomValue) == "function" then
          local okPick, picked = pcall(g.GetRandomValue, prevAll)
          if okPick and type(picked) == "string" then exclusions = { picked } end
        end
        exclusions = exclusions or prevAll
      end
      local okSet, errSet = pcall(g.SetTraitsOnLoot, lootCopy, {
        BoonRaritiesOverride = prevForDraw.chances,
        IgnoreAllRarityBonus = true,
        IgnoreRoomRarityBonus = true,
        ExclusionNames = exclusions,
      })
      if okSet then
        newRoll = buildRollFromUpgradeOptions(lootCopy, lootCopy.UpgradeOptions, prevForDraw.chances)
        if not newRoll then drawErr = "reroll_failed" end
      else
        drawErr = "reroll_failed:" .. tostring(errSet)
      end
    -- Path 3: AttemptPanelReroll hook (guarded headless screen; rolls back BOTH NumRerolls and SpentRerolls on failure)
    elseif type(g.AttemptPanelReroll) == "function" then
      local baseLoot = (type(g.LootData) == "table" and type(source) == "table" and g.LootData[source.Name])
        or source or (type(prevRoll) == "table" and prevRoll.loot) or { Name = reward.kind }
      local lootCopy = deepCopy(baseLoot)
      if type(lootCopy.UpgradeOptions) ~= "table" and #prevAll > 0 then
        lootCopy.UpgradeOptions = {}
        for _, name in ipairs(prevAll) do
          lootCopy.UpgradeOptions[#lootCopy.UpgradeOptions + 1] = {
            ItemName = name,
            Type = "Trait",
            Rarity = (type(prevRoll) == "table" and prevRoll.rarities and prevRoll.rarities[name]) or "Common",
          }
        end
      end
      local headlessScreen = { Name = "UpgradeChoice", Components = { RerollIcon = { Id = -1 } }, Source = lootCopy }
      local button = { Cost = cost, RerollId = targetKey, LootData = lootCopy, RerollFunctionName = "RerollBoonLoot" }
      local beforeRerolls = run and run.NumRerolls or nil
      local hadSpentTable = (room ~= nil and type(room.SpentRerolls) == "table")
      local beforeSpentVal = (hadSpentTable and targetKey ~= nil) and room.SpentRerolls[targetKey] or nil
      local okPanel, errPanel = pcall(g.AttemptPanelReroll, headlessScreen, button)
      if okPanel then
        newRoll = buildRollFromUpgradeOptions(lootCopy, lootCopy.UpgradeOptions, prevForDraw.chances)
      end
      if newRoll then
        alreadySpent = (run ~= nil and beforeRerolls ~= nil and run.NumRerolls == beforeRerolls - cost)
        alreadyBumpedSpent = (room ~= nil and targetKey ~= nil and type(room.SpentRerolls) == "table"
          and tonumber(room.SpentRerolls[targetKey]) == roomSpent + reuseIncrement)
      else
        if run ~= nil and beforeRerolls ~= nil then run.NumRerolls = beforeRerolls end
        if room ~= nil and targetKey ~= nil then
          if hadSpentTable then
            room.SpentRerolls[targetKey] = beforeSpentVal
          else
            room.SpentRerolls = nil
          end
        end
        drawErr = okPanel and "reroll_failed" or ("reroll_failed:" .. tostring(errPanel))
      end
    -- Path 4: deterministic pool draw from LootData when no retail reroll fn is wired
    else
      newRoll = drawRerollPool(game, g, load, reward, source, unit, seat, nextRound, prevRoll)
      if not newRoll then drawErr = "reroll_failed" end
    end

    if not newRoll or type(newRoll.options) ~= "table" or #newRoll.options == 0 then
      return nil, drawErr or "reroll_failed"
    end

    -- Commit strictly after replacement options are ready: NumRerolls, SpentRerolls, and round/op.
    if run and not alreadySpent then
      run.NumRerolls = numRerolls - cost
    end
    if room and targetKey ~= nil then
      room.SpentRerolls = room.SpentRerolls or {}
      if not alreadyBumpedSpent then
        room.SpentRerolls[targetKey] = roomSpent + reuseIncrement
      end
    end
    if targetKey ~= nil then
      seatMap = seatMap or {}
      load._h2tSpentRerollsByTarget[targetKey] = seatMap
      seatMap[seat] = memberSpent + reuseIncrement
    end
    member.rolls[nextRound] = newRoll
    member.round = nextRound
    if matchedShare.entry then
      matchedShare.entry.pending, matchedShare.entry.selected = nil, nil
    end
    Boon.setOptions(game.session, reward, seat, member.actorId, newRoll.options)
    local refreshed = Reward.openBoon(game, seat)
    if type(game.ownBoons) == "table" then
      game.ownBoons[seat] = refreshed
    end
    return refreshed or {
      op = ("%d/%d/%d"):format(load.id, reward.id, nextRound),
      loot = reward.kind,
      opts = {},
    }
  end

  local okAct, canAct = pcall(AuthSink.canAct, game, seat)
  if okAct and canAct == true then
    return AuthSink.withSeat(game, seat, execute)
  end
  local s = type(game.SeatContext) == "function" and game:SeatContext() or nil
  if s and SeatContext.active(s) and g.CurrentRun and g.CurrentRun.Hero ~= unit then
    return SeatContext.scoped(s, g.CurrentRun, unit, execute)
  end
  return execute()
end

function Reward.choose(game, seat, option, op)
  local unit, reason = seatOf(game, seat)
  if not unit then return nil, reason end
  local g = rom.game
  local load = currentLoad(game, g)
  if not load then return nil, "no loaded room" end
  game:SyncRoomOffers() -- issue every seat's options
  local shares = seatShares(game, g, load, seat)
  for _, share in ipairs(shares) do
    local entry = share.entry
    local scope = ("%d/%d/%d"):format(load.id, share.reward.id, share.member.round)
    local resolvedOption = option
    if type(option) == "number" and share.member.rolls then
      local roll = share.member.rolls[share.member.round]
      local opts = roll and rollText(roll)
      if type(opts) == "table" and type(opts[option]) == "string" then
        resolvedOption = opts[option]
      end
    end
    if entry and entry.consumed then
      if entry.consumed == resolvedOption and (op == nil or op == scope) then
        return nil, "already-taken choice=" .. entry.consumed
      end
    elseif share.member.taken and (op == nil or op == scope) then
      local round = StockBoon.seatGrantRound(share.reward, seat, resolvedOption)
      if round then return game:ClaimBoon(seat, load.id, share.reward.id, round, resolvedOption) end
    end
  end
  if op ~= nil then return nil, "stale or unavailable boon opportunity " .. tostring(op) end
  for _, share in ipairs(shares) do
    if share.entry and share.entry.consumed then return nil, "already-taken choice=" .. share.entry.consumed end
    if not share.member.taken then return nil, "take the reward first" end
  end
  return nil, "option " .. tostring(option) .. " is not offered to seat " .. seat
end

-- Console form: reward list|take|choose <seat> [id|option] [req=<token>].
-- One OK/ERR header line, then the indented rows of a list.
function Reward.command(game, words)
  local req = words[#words] and words[#words]:match("^req=([%w_%-]+)$")
  local n = req and #words - 1 or #words
  local verb, seat = words[2], tonumber((words[3] or ""):match("^[1-9]%d*$") or "")
  local tail = req and (" req=" .. req) or ""
  local usage = "ERR usage: reward list <seat> | reward take <seat> <rewardId> | reward choose <seat> <option>" .. tail
  if not seat then return usage end
  if verb == "list" and n == 3 then
    local header, lines = Reward.list(game, seat)
    if not header then return "ERR reward list seat=" .. seat .. " " .. tostring(lines) .. tail end
    local out = { "OK reward list " .. header .. tail }
    for _, line in ipairs(lines) do out[#out + 1] = line end
    return table.concat(out, "\n")
  end
  local arg = words[4]
  if n ~= 4 or not arg or #arg > 128 or not arg:match("^[%w_]+$") then return usage end
  if verb == "take" then
    local id = tonumber(arg:match("^%d+$") or "") or arg
    local result, why = Reward.take(game, seat, id)
    if not result then return "ERR reward take seat=" .. seat .. " id=" .. arg .. " " .. tostring(why) .. tail end
    return "OK reward take seat=" .. seat .. " id=" .. arg .. " " .. result .. tail
  elseif verb == "choose" then
    local instance, why, dispatched = MpApi.authorityCall(game, "boonChoice", "choose", seat, arg)
    local request = "reward choose seat=" .. seat .. " option=" .. arg
    if instance then return "OK " .. request .. " state=granted instance=" .. tostring(instance) .. tail end
    if dispatched then return "OK " .. request .. " state=dispatched (read back with reward list)" .. tail end
    return "ERR " .. request .. " " .. tostring(why) .. tail
  end
  return usage
end

return Reward
