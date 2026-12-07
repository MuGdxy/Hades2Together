-- Boon opportunities of a room, the same for every seat (D001/D025: every
-- seat its own roll, claimed once; D049: no seat is special; P3).
--
-- A boon loot object retail drops (any Olympian, LootData GodLoot) is one
-- opportunity. Every seat in the roster gets its own share: a roll drawn by
-- retail in that seat's context (hack/guest_boon.lua) and granted by retail
-- AddTraitToHero in that seat's context. The retail choice menu never opens
-- on the authority for it (seats choose from their own window or the CLI,
-- `reward choose`; the window's choice screen belongs to guestui).
--
-- The world object is the opportunity's: the first claim of any seat does
-- the world part of retail HandleUpgradeChoiceSelection (UpgradeChoiceLogic
-- .lua:1028-1066: RoomRequiredObjects, LastReward, LootPickups, then
-- CheckRoomExitsReady -> UnlockRoomExits), so nobody waits on anyone to
-- leave; the object stays until every online seat has claimed its share
-- (or the room is left), then it is destroyed (DestroyOnPickup).
local Boon = import("multiplayer/boon.lua")
local Shares = import("multiplayer/shares.lua")
local GuestBoon = import("hack/guest_boon.lua")
local AuthSink = import("hack/auth_sink.lua")
local SeatContext = import("hack/seat_context.lua")
local Session = import("protocol/session.lua")
local Messages = import("protocol/messages.lua")
local Stock = {}

-- A room reward loot drop whose choice is per seat (D062, D078: the authority
-- rolls and grants, a seat's window shows the choice): any free LootData
-- loot -- a god's boon, a hammer (WeaponUpgrade), a pom (StackUpgrade,
-- StackOnly), or Chaos (TrialUpgrade, TransformingTraits). Created loot
-- copies its LootData fields, so the object carries them too.
function Stock.isShareLoot(g, source)
  if type(source) ~= "table" or type(source.Name) ~= "string" then return false end
  local data = type(g.LootData) == "table" and g.LootData[source.Name]
  if type(data) ~= "table" and source.GodLoot ~= true then return false end
  for _, amount in pairs(type(source.ResourceCosts) == "table" and source.ResourceCosts or {}) do
    if type(amount) == "number" and amount > 0 then return false end
  end
  return true
end

-- Any ordinary Olympian boon drop: a LootData entry with GodLoot (stock
-- LootData_<God>.lua, e.g. ApolloUpgrade, PoseidonUpgrade).
function Stock.isBoonLoot(g, source)
  if type(source) ~= "table" or type(source.Name) ~= "string" or source.StackOnly or source.TransformingTraits then
    return false
  end
  local data = type(g.LootData) == "table" and g.LootData[source.Name]
  return source.GodLoot == true or (type(data) == "table" and data.GodLoot == true)
end

-- Trait names offered by any GodLoot pool. Static data; cached per LootData table.
local boonNameCache = setmetatable({}, { __mode = "k" })
function Stock.boonTraitNames(g)
  local data = g and g.LootData
  if type(data) ~= "table" then return {} end
  local names = boonNameCache[data]
  if names then return names end
  names = {}
  for _, loot in pairs(data) do
    if type(loot) == "table" and loot.GodLoot == true then
      for _, key in ipairs({ "PriorityUpgrades", "WeaponUpgrades", "Traits" }) do
        for _, name in ipairs(type(loot[key]) == "table" and loot[key] or {}) do names[name] = true end
      end
    end
  end
  boonNameCache[data] = names
  return names
end

-- A grant is an ordinary new trait from the beneficiary's own roll. Its
-- slot (possibly none) is the stock TraitData slot.
local function grantDefinition(name)
  local g = rom and rom.game
  local data = type(name) == "string" and g and type(g.TraitData) == "table" and g.TraitData[name]
  if type(data) == "table" then return data end
end

function Stock.readHeld(unit)
  if type(unit.Traits) ~= "table" then return end
  local boons = Stock.boonTraitNames(rom and rom.game)
  local held = {}
  for _, trait in pairs(unit.Traits) do
    if type(trait) ~= "table" then return end
    if boons[trait.Name] then
      -- Retail GetTraitCount(unit, { TraitData = trait }) defaults an unset StackNum to one.
      local stacks = trait.StackNum
      if stacks == nil then stacks = 1 end
      if not Messages.validTick(stacks) or stacks < 1 or type(trait.Rarity) ~= "string"
        or not trait.Rarity:match("^[%w_]+$") then return end
      held[#held + 1] = { name = trait.Name, rarity = trait.Rarity, stacks = stacks }
    end
  end
  table.sort(held, function(a, b) return a.name < b.name end)
  return held
end

-- The roll round a seat may claim `option` in, or nil.
function Stock.seatGrantRound(reward, seat, option)
  local member = reward.shares and reward.shares[seat]
  local entry = reward.seats and reward.seats[seat]
  if not grantDefinition(option) or not member or not entry or entry.slot ~= member.slot or not Session.slotOnline(member.slot)
    or (entry.selected and entry.selected ~= option) or (entry.consumed and entry.consumed ~= option) then return end
  local roll = member.rolls[member.round]
  if roll and roll.rarities and roll.rarities[option] then
    for _, offered in ipairs(entry.options or {}) do
      if offered == option then return member.round end
    end
  end
end

-- The share record of an opportunity (multiplayer/shares.lua, share "loot"), created for the
-- visible offer on first use.
function Stock.reward(load, id)
  local offer = load.boonOffer
  if id and (not offer or offer.id ~= id) then
    for _, reward in ipairs(Shares.list(load, "loot")) do
      if reward.id == id then return reward end
    end
    return
  end
  if not offer then return end
  if offer.reward then return offer.reward end
  for _, prior in ipairs(Shares.list(load, "loot")) do
    if prior.id == offer.id and prior.encounterId == offer.encounterId then
      offer.reward = prior
      return prior
    end
  end
  -- encounter: the per-seat kinds retail decided for its reward (lead 1B).
  offer.reward = Shares.new(load, "loot", offer.source, { id = offer.id, encounterId = offer.encounterId,
    encounter = offer.encounter })
  return offer.reward
end

-- The visible offer while its world object stands in this room's encounter
-- (required until the first claim, then kept until every online seat claimed).
function Stock.current(g, load)
  local offer = load and load.boonOffer
  if not offer or load.room.Leaving or load.room.Encounter ~= offer.encounter or offer.gone then return end
  local source, map = offer.source, g.MapState
  local required = map and map.RoomRequiredObjects and map.RoomRequiredObjects[offer.objectId] == source
  if Stock.isShareLoot(g, source) and source.ObjectId == offer.objectId
    and (required or (offer.reward and offer.reward.firstClaim))
    and g.LootObjects and g.LootObjects[offer.objectId] == source
    and map and map.RewardPointsUsed and map.RewardPointsUsed[offer.point or load.room.SpawnRewardOnId] == offer.objectId then
    return offer
  end
end

-- A loot object registered as a share besides the room reward (lead 1B: a
-- challenge switch's pom, hack/reward_kinds.lua): load.lootOffers[objectId].
-- Its record takes `kinds` (per-seat kinds); every seat's share is opened.
function Stock.register(game, g, load, source, kinds)
  load.offerSerial = (load.offerSerial or 0) + 1
  load.offers = load.offers or {}
  load.offers[source] = load.offerSerial
  local offer = { source = source, objectId = source.ObjectId, id = load.offerSerial, registered = true }
  offer.reward = Shares.new(load, "loot", source, { id = offer.id, kinds = kinds })
  load.lootOffers = load.lootOffers or {}
  load.lootOffers[source.ObjectId] = offer
  Stock.openShares(game, g, load, offer)
  return offer
end

-- A registered offer while its object stands in this room. Before the first
-- claim, require IsUseable (Fields cage boons stay UseableOff until their cage
-- encounter ends and retail calls UseableOn, EncounterLogic.lua:2942).
local function standing(g, load, offer)
  if offer.gone or load.room.Leaving then return false end
  local source, id, map = offer.source, offer.objectId, g.MapState
  if source.ObjectId ~= id or g.IdExists({ Id = id }) ~= true then return false end
  if not Stock.isShareLoot(g, source) then return false end
  if not (offer.reward and offer.reward.firstClaim) and type(g.IsUseable) == "function"
    and g.IsUseable({ Id = id }) ~= true then return false end
  return (type(g.LootObjects) == "table" and g.LootObjects[id] == source)
    or (type(map) == "table" and type(map.ActiveObstacles) == "table" and map.ActiveObstacles[id] == source)
end

-- Every offer standing now: the room reward's, then the registered ones.
function Stock.offers(g, load)
  local list = {}
  local current = load and Stock.current(g, load)
  if current then list[1] = current end
  local ids = {}
  for id in pairs(load and load.lootOffers or {}) do ids[#ids + 1] = id end
  table.sort(ids)
  for _, id in ipairs(ids) do
    local offer = load.lootOffers[id]
    if standing(g, load, offer) then list[#list + 1] = offer end
  end
  return list
end

-- The standing offer whose world object is `id`, or nil.
function Stock.offerOf(g, load, id)
  if id == nil then return end
  for _, offer in ipairs(Stock.offers(g, load)) do
    if offer.objectId == id then return offer end
  end
end

-- The standing offer of a share record, or nil.
function Stock.offerFor(g, load, reward)
  for _, offer in ipairs(Stock.offers(g, load)) do
    if offer.reward == reward then return offer end
  end
end

-- Shares stay claimable while the object stands, and after it is gone for
-- the rest of the encounter once any seat claimed.
local function available(g, load, reward)
  local offer = Stock.offerFor(g, load, reward)
  if offer then return true, offer end
  return not load.room.Leaving and reward.firstClaim ~= nil and reward.encounterId ~= nil
    and load.encounters[load.room.Encounter] == reward.encounterId
end

local function roll(game, g, load, offer, seat, member, round)
  local previous = member.rolls[round - 1]
  member.rolls[round] = GuestBoon.roll(game, g, g.CurrentRun, offer, member.unit,
    game.guestBoonSeed or 1, load.id, seat, round, previous)
  member.round = round
end

-- The share of `seat` in `offer` (default: the visible room reward), drawn
-- the first time it is asked for while the object stands (a seat bound after
-- the drop still gets its own). nil when the seat has no hero here, its
-- share is another kind, or the offer is gone.
function Stock.share(game, g, load, seat, offer)
  if not game.session or not Session.isAuthority(game.session) then return end
  offer = offer or Stock.current(g, load)
  if not offer then
    local reward = load.boonOffer and load.boonOffer.reward
    return reward and reward.shares and reward.shares[seat], reward
  end
  local reward = offer.reward or Stock.reward(load)
  reward.shares = reward.shares or {}
  local member = reward.shares[seat]
  if member then return member, reward end
  -- A seat whose share is another kind (lead 1B: the consolation prize)
  -- takes that kind, no options (Game:UseOwnKind).
  if Shares.otherKind(reward, seat) then return nil, reward end
  local slot, unit = game.session.slots[seat], game:SeatHero(seat)
  if not slot or type(unit) ~= "table" or not unit.ObjectId then return nil, reward end
  member = { slot = slot, unit = unit, actorId = unit.ObjectId, rolls = {} }
  reward.shares[seat] = member
  roll(game, g, load, offer, seat, member, 1)
  return member, reward
end

-- Every roster seat's share, on the first observation of a drop.
function Stock.openShares(game, g, load, offer)
  if not game.session or not Session.isAuthority(game.session) then return end
  for seat in pairs(game.session.slots) do Stock.share(game, g, load, seat, offer) end
end

-- Projects every share's options into the receipt (Boon.setOptions), or
-- withholds them when the seat's binding changed. Returns the receipt while
-- it is claimable.
function Stock.readOptions(game, g, load, reward)
  if not game.session or not Session.isAuthority(game.session) then return end
  reward = reward or Stock.reward(load)
  if not reward then return end
  if not available(g, load, reward) then return end
  for seat, member in pairs(reward.shares or {}) do
    local options = member.rolls[member.round].options
    if options and member.slot == game.session.slots[seat] and member.unit.ObjectId == member.actorId
      and game:SeatHero(seat) == member.unit then
      Boon.setOptions(game.session, reward, seat, member.actorId, options)
    else
      Boon.withholdOptions(reward, seat)
    end
  end
  return reward
end

-- The world part of the retail choice (UpgradeChoiceLogic.lua:1028-1066),
-- once per opportunity, run as the representative (class C); then the exit
-- check as retail does it after the choice.
local function firstClaim(game, g, load, offer, reward)
  local source, map = offer.source, g.MapState
  if map and map.RoomRequiredObjects then map.RoomRequiredObjects[source.ObjectId] = nil end
  if source.LastRewardEligible then
    g.CurrentRun.LastReward = { Type = "Boon", Name = source.Name, DisplayName = source.Name }
  end
  if type(g.IncrementTableValue) == "function" and g.GameState and g.GameState.LootPickups then
    g.IncrementTableValue(g.GameState.LootPickups, source.Name)
  end
  -- Wake SpawnRoomReward(WaitUntilPickup = true) (RewardLogic.lua:448-455),
  -- e.g. F_Opening01/N_Opening01, whose retail screen was bypassed (D078).
  if type(g.notifyExistingWaiters) == "function" then
    if source.MenuNotify ~= nil and type(g.UIData) == "table" and g.UIData.BoonMenuId ~= nil then
      pcall(g.notifyExistingWaiters, g.UIData.BoonMenuId)
    end
    if source.NotifyName ~= nil then
      pcall(g.notifyExistingWaiters, source.NotifyName)
    end
  end
  local room = g.CurrentRun.CurrentRoom
  if type(g.CheckRoomExitsReady) == "function" and g.CheckRoomExitsReady(room) then
    -- UnlockRoomExits waits on its presentation: a retail thread, started
    -- at the top level, so it runs as the representative.
    g.thread(g.UnlockRoomExits, g.CurrentRun, room)
    reward.unlocked = true
  end
end

-- After every online seat claimed: the object leaves the world (retail
-- DestroyOnPickup).
local function allClaimed(game, g, offer, reward)
  if offer.gone then return true end
  for seat, slot in pairs(game.session.slots) do
    local entry = reward.seats and reward.seats[seat]
    if Session.slotOnline(slot) and game:SeatHero(seat) and not (entry and entry.consumed)
      and Shares.kind(reward, seat) ~= Shares.NONE then return false end
  end
  offer.gone = true
  local source = offer.source
  if type(g.UseableOff) == "function" then g.UseableOff({ Id = source.ObjectId }) end
  if source.DestroyOnPickup and type(g.Destroy) == "function" then
    g.Destroy({ Id = source.ObjectId })
    if g.LootObjects and g.LootObjects[source.ObjectId] == source then g.LootObjects[source.ObjectId] = nil end
    -- A loot object built as a consumable (a challenge switch's pom, CreateConsumableItem).
    local map = g.MapState
    if type(map) == "table" and type(map.ActiveObstacles) == "table" and map.ActiveObstacles[source.ObjectId] == source then
      map.ActiveObstacles[source.ObjectId] = nil
    end
  end
  return true
end

-- `seat` takes its share of a standing offer as another kind than the loot
-- (lead 1B, Game:UseOwnKind): the retail consumable of its kind, then the
-- object leaves when every online seat claimed. Returns what it did or nil
-- and why.
function Stock.takeOwnKind(game, seat, load, offer)
  local g = rom.game
  local reward = offer and (offer.reward or Stock.reward(load))
  if not reward or not Shares.otherKind(reward, seat) then return nil, "no share of another kind" end
  return game:UseOwnKind(seat, reward, offer.source, function()
    if type(game.NoteSeatGrant) == "function" then pcall(game.NoteSeatGrant, game, seat, Shares.kind(reward, seat)) end
    pcall(allClaimed, game, g, offer, reward)
  end)
end

-- Authority-only commit of the selection issued by Game:SelectBoon. The
-- caller supplies no actor, rarity or instance data.
function Stock.grantSeat(game, roomId, rewardId, seat, selection)
  local g, session = rom.game, game.session
  if not session or not Session.isAuthority(session) or type(selection) ~= "table"
    or selection.seat ~= seat then return nil, "invalid selection" end
  local load = g.CurrentRun and game:LoadedRoom(g.CurrentRun.CurrentRoom)
  local reward = load and load.id == roomId and Stock.reward(load, rewardId)
  if not reward or reward.id ~= rewardId or load.room.Leaving then return nil, "stale opportunity" end
  local member = reward.shares and reward.shares[seat]
  local entry = reward.seats and reward.seats[seat]
  local function bound()
    return member and entry and reward.shares[seat] == member and reward.seats[seat] == entry
      and member.slot == session.slots[seat] and entry.slot == member.slot
      and Session.slotOnline(member.slot) and entry.actor == member.actorId and member.unit.ObjectId == member.actorId
      and game:SeatHero(seat) == member.unit
  end
  if not bound() then return nil, "seat binding changed" end
  if entry.consumed and entry.grantedSelection == selection then return entry.instanceId end
  local name = entry.selected
  local allowed, offer = available(g, load, reward)
  if entry.pending ~= selection or not grantDefinition(name) or not allowed
    or (offer and offer.source.UpgradeOnPick) then
    return nil, "no matching ordinary selection"
  end
  local rolled = member.rolls[member.round]
  if not (rolled.data and rolled.data[name]) then return nil, "missing rolled option" end
  if entry.preparing then return nil, "grant in progress" end

  -- Retail AddTraitToHero with CurrentRun.Hero = the seat's hero table
  -- (hack/guest_boon.lua). quiet: the HUD trait add is the seat's own
  -- window's (D040/D041); the authority window sits nobody.
  local unit = member.unit
  entry.preparing = true
  local id = table.concat({ "h2t", roomId, rewardId, seat, unit.ObjectId }, "/")
  local trait, why = GuestBoon.grant(game, g, g.CurrentRun, unit, rolled, name, true, id)
  -- A pom levels a held trait (IncreaseTraitLevel): the receipt's instance is this grant's id.
  local instance = rolled.loot and rolled.loot.StackOnly and id or (trait and trait.Id)
  entry.preparing = nil
  if not trait then return nil, why end
  local confirmedName = (rolled.loot and rolled.loot.TransformingTraits and type(trait.OnExpire) == "table"
    and type(trait.OnExpire.TraitData) == "table" and trait.OnExpire.TraitData.Name) or trait.Name
  local checked, confirmed = pcall(Boon.confirm, session, reward, selection, unit.ObjectId, confirmedName, instance)
  if checked and confirmed then
    entry.grantedSelection, entry.rarity = selection, trait.Rarity
    if offer then
      Shares.claim(reward, seat, trait.Name)
      -- The first loot claim does the world part (a seat that took another
      -- kind first released the requirement only, Game:UseOwnKind).
      if not reward.lootClaimed then
        reward.lootClaimed = seat
        local ok, err = pcall(firstClaim, game, g, load, offer, reward)
        if not ok then reward.worldError = tostring(err):gsub("%s+", " "):sub(1, 160) end
      end
      pcall(allClaimed, game, g, offer, reward)
    end
    if type(game.NoteSeatGrant) == "function" then pcall(game.NoteSeatGrant, game, seat, reward.kind, trait.Name) end
    return instance
  end
  -- No receipt: take the trait back the retail way, in the same context
  -- (SkipExpire so rolling back a transforming Chaos curse does not grant its blessing).
  pcall(AuthSink.withSeat, game, seat, g.RemoveTraitData, unit, trait, { SkipExpire = true })
  return nil, "grant not confirmed"
end

return Stock
