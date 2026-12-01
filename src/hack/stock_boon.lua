-- Translate the retail single-hero choice and AddTraitData return into
-- authority data. Menu objects never leave this adapter.
local Boon = import("gameplay/boon.lua")
local GuestBoon = import("hack/guest_boon.lua")
local SeatContext = import("hack/seat_context.lua")
local Session = import("protocol/session.lua")
local Messages = import("protocol/messages.lua")
local Stock = {}

-- Any ordinary Olympian boon drop: a LootData entry with GodLoot (stock
-- LootData_<God>.lua, e.g. ApolloUpgrade, PoseidonUpgrade). Created loot
-- copies its LootData fields, so the object itself also carries GodLoot.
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

-- A guest grant is an ordinary new trait from the beneficiary's own roll.
-- Its slot (possibly none) is the stock TraitData slot.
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

function Stock.guestGrantRound(reward, seat, option)
  local member = reward.guests and reward.guests[seat]
  local entry = reward.seats and reward.seats[seat]
  if not grantDefinition(option) or not member or not entry or entry.slot ~= member.slot or not member.slot.connected
    or (entry.selected and entry.selected ~= option) or (entry.consumed and entry.consumed ~= option) then return end
  local roll = member.rolls[member.round]
  if roll and roll.rarities and roll.rarities[option] then
    for _, offered in ipairs(entry.options or {}) do
      if offered == option then return member.round end
    end
  end
end

-- Includes an anchored offer retained from a plugin version that stored
-- receipts only after consumption.
function Stock.reward(load, id)
  local offer = load.boonOffer
  if id and (not offer or offer.id ~= id) then
    for _, reward in ipairs(load.boonClaims or {}) do
      if reward.id == id then return reward end
    end
    return
  end
  if not offer then return end
  if offer.reward then return offer.reward end
  load.boonClaims = load.boonClaims or {}
  for _, prior in ipairs(load.boonClaims) do
    if prior.id == offer.id and prior.encounterId == offer.encounterId then
      offer.reward = prior
      return prior
    end
  end
  offer.reward = { id = offer.id, kind = offer.source.Name, encounterId = offer.encounterId }
  load.boonClaims[#load.boonClaims + 1] = offer.reward
  return offer.reward
end

function Stock.current(g, load)
  local offer = load and load.boonOffer
  if not offer or load.room.Leaving or load.room.Encounter ~= offer.encounter then return end
  local source, map = offer.source, g.MapState
  if Stock.isBoonLoot(g, source) and source.ObjectId == offer.objectId
    and map and map.RoomRequiredObjects and map.RoomRequiredObjects[offer.objectId] == source
    and map.RewardPointsUsed and map.RewardPointsUsed[offer.point or load.room.SpawnRewardOnId] == offer.objectId then
    return offer
  end
end

-- After stock pickup the world object is gone. Only the confirmed host
-- receipt can keep the original guests' rolls available in this encounter.
local function available(game, g, load, reward)
  local offer = Stock.current(g, load)
  if offer and offer.reward == reward then return true, offer end
  local host = reward.seats and reward.seats[game.hostSeat]
  return not load.room.Leaving and reward.encounterId ~= nil
    and load.encounters[load.room.Encounter] == reward.encounterId
    and host and host.slot == game.session.slots[game.hostSeat] and host.consumed and host.instanceId ~= nil
end

local function choiceScreen(g, source)
  local screen = g.ScreenAnchors and g.ScreenAnchors.ChoiceScreen
  if screen and g.ActiveScreens and g.ActiveScreens[screen.Name] == screen
    and screen.Source == source and g.CurrentLootData == source then return screen end
end

-- A remote click addresses the same component and waiting stock coroutine as
-- local screen input. Snapshot tokens expire across rerolls and reconnects.
function Stock.hostMenu(game, g, offer, verifyIssued)
  local reward = offer.reward
  local slot = game.session.slots[game.hostSeat]
  local entry = reward.seats and reward.seats[game.hostSeat]
  local screen = choiceScreen(g, offer.source)
  local hero = g.CurrentRun.Hero
  local previous = offer.menu
  offer.menu = nil
  if not screen or not screen.KeepOpen or screen.ChoiceMade or not slot or not slot.connected
    or not entry or entry.slot ~= slot or not entry.options or entry.consumed or not hero or hero.IsDead
    or hero.ObjectId ~= entry.actor or not g.HasWaitUntil("ScreenInput" .. screen.Name)
    or not g.IsInputAllowed({}) then return end
  for _, other in pairs(g.ActiveScreens) do
    if other ~= screen and other.IgnoreOtherScreenInput then return end
  end
  local generation = slot.connectionGeneration or 1
  local offered = {}
  for _, name in ipairs(entry.options) do offered[name] = not entry.selected or entry.selected == name end
  for _, trait in pairs(hero.Traits or {}) do if trait.Name then offered[trait.Name] = nil end end
  local buttons, same = {}, previous and previous.screen == screen and previous.generation == generation
    and previous.items == offer.source.UpgradeOptions and previous.slot == slot and previous.hero == hero
  for _, button in ipairs(screen.UpgradeButtons or {}) do
    local data = button.Data
    local item = offer.source.UpgradeOptions[button.Index]
    if data and offered[data.Name] and item and button.Id and item.ItemName == data.Name and not item.Blocked
      and not item.TraitToReplace and not data.TraitToReplace and (not item.Rarity or data.Rarity == item.Rarity)
      and button.Type == "Trait" and button.Screen == screen
      and button.LootData == offer.source and button.OnPressedFunctionName == "HandleUpgradeChoiceSelection"
      and g.GetComponentById(screen.Components, button.Id) == button and g.IsUseable({ Id = button.Id }) then
      if buttons[data.Name] then return end
      buttons[data.Name] = { button = button, data = data, id = button.Id, rarity = data.Rarity }
      local old = same and previous.buttons[data.Name]
      same = old and old.button == button and old.data == data and old.id == button.Id and old.rarity == data.Rarity
    end
  end
  if not next(buttons) then return end
  if same then
    for name in pairs(previous.buttons) do if not buttons[name] then same = false end end
  end
  if not same then
    if verifyIssued then return end
    offer.menuRound = (offer.menuRound or 0) + 1
  end
  offer.menu = { screen = screen, items = offer.source.UpgradeOptions, buttons = buttons,
    round = offer.menuRound, generation = generation, slot = slot, hero = hero }
  return offer.menu
end

function Stock.chooseHost(game, seat, room, rewardId, round, name)
  local g = rom.game
  local run = g.CurrentRun
  local load = run and game:LoadedRoom(run.CurrentRoom)
  local offer = load and load.id == room and Stock.current(g, load)
  if not Session.isAuthority(game.session) or seat ~= game.hostSeat or not offer or offer.id ~= rewardId
    or not offer.reward then return nil, "stale host opportunity" end
  local issued, slot = offer.menu, game.session.slots[seat]
  if not issued or issued.round ~= round or issued.slot ~= slot or not slot.connected
    or issued.generation ~= (slot.connectionGeneration or 1) or not issued.buttons[name] then
    return nil, "host option was not offered to this connection"
  end
  local _, current = Stock.readOptions(game, g, load, offer.reward)
  if current ~= offer then return nil, "host offer unavailable" end
  local menu = Stock.hostMenu(game, g, offer, true)
  local row = menu and menu.round == round and menu.buttons[name]
  if not row then return nil, "stock option no longer available" end
  Stock.pressButton(g, menu.screen, row.id)
  local entry = offer.reward.seats[seat]
  if entry.consumed == name then return entry.instanceId end
  -- Third value: the press reached the stock screen; the grant runs in its coroutine.
  return nil, "stock selection dispatched; grant not confirmed", true
end

-- The stock menu button path: HandleScreenInput (UILogic.lua) waits on
-- "ScreenInput<screen.Name>", reads NotifyResultsTable for the pressed
-- component ID, checks IsInputAllowed/IsUseable and calls the button's
-- OnPressedFunctionName (HandleUpgradeChoiceSelection for a boon row).
-- GiftLogic and CloseUpgradeChoiceScreen deliver stock Lua menu events the
-- same way: write the event payload and wake its current waiter.
function Stock.pressButton(g, screen, componentId)
  local event = "ScreenInput" .. screen.Name
  g.CancelNotify({ Name = event })
  g.NotifyResultsTable[event] = componentId
  g.notifyExistingWaiters(event)
end

local function generatedOptions(g, offer)
  local source = offer.source
  local items = source.UpgradeOptions
  if type(items) ~= "table" or source.StackOnly or source.UpgradeOnPick then return end
  local ok, limit = pcall(g.CalcNumLootChoices, source)
  if not ok or type(limit) ~= "number" or limit % 1 ~= 0 or limit < 0 then return end

  local count, marked = 0, 0
  for index, item in pairs(items) do
    if type(index) ~= "number" or index % 1 ~= 0 or index < 1 or index > #items
      or type(item) ~= "table" then return end
    count = count + 1
    if item.Blocked then marked = marked + 1 end
  end
  if count ~= #items then return end

  -- Retail draws blocked indices before sorting, then marks the sorted loot
  -- rows as each button is built. LogUpgradeChoice reads those same rows.
  local screen = choiceScreen(g, source)
  if screen then
    offer.locksObserved = false
    if type(screen.BlockedIndexes) == "table" then
      local lockedCount = 0
      -- RemoveRandomValue removes a key without compacting after its last draw.
      for _, index in pairs(screen.BlockedIndexes) do
        if not items[index] or not items[index].Blocked then return end
        lockedCount = lockedCount + 1
      end
      if lockedCount > 0 and lockedCount >= count - limit then
        offer.locksObserved = true
      end
    end
  end
  if limit == 0 then return {} end
  if count > limit and (not offer.locksObserved or marked < count - limit) then return end
  local options = {}
  for _, item in ipairs(items) do
    if item.Type == "Trait" and not item.Blocked and not item.TraitToReplace then
      options[#options + 1] = item.ItemName
    end
  end
  return options
end

local function rollGuest(game, g, load, offer, seat, member, round)
  local previous = member.rolls[round - 1]
  member.rolls[round] = GuestBoon.roll(game, g, g.CurrentRun, offer, member.unit,
    game.guestBoonSeed or 1, load.id, seat, round, previous)
  member.round = round
end

function Stock.openGuests(game, g, load)
  if not game.session or not Session.isAuthority(game.session) then return end
  local offer = Stock.current(g, load)
  if not offer then return end
  local reward = Stock.reward(load)
  if reward.guests then return end
  reward.guests = {}
  for seat, slot in pairs(game.session.slots) do
    local unit = game:BoundGuestUnit(seat)
    local scoped = offer.scene and offer.scene.members[seat]
    if unit and (not offer.scene or (scoped and scoped.slot == slot and scoped.unit == unit and scoped.id == unit.ObjectId)) then
      local member = { slot = slot, unit = unit, actorId = unit.ObjectId, rolls = {} }
      reward.guests[seat] = member
      rollGuest(game, g, load, offer, seat, member, 1)
    end
  end
end

-- Authority event boundary for an already accepted beneficiary-specific
-- reroll. Opening the stock screen or replacing the host list never calls it.
function Stock.onGuestReroll(game, g, load, rewardId, seat, unit, round)
  if not game.session or not Session.isAuthority(game.session) or not g.CurrentRun
    or game:LoadedRoom(g.CurrentRun.CurrentRoom) ~= load then return false end
  local offer = Stock.current(g, load)
  if not offer or offer.id ~= rewardId or offer.scene then return false end
  local reward = offer.reward
  local member = reward and reward.guests and reward.guests[seat]
  if not member or member.slot ~= game.session.slots[seat] or member.unit ~= unit
    or unit.ObjectId ~= member.actorId or game:BoundGuestUnit(seat) ~= unit then return false end
  if member.rolls[round] then return true end
  local entry = reward.seats and reward.seats[seat]
  if round ~= member.round + 1 or not member.rolls[member.round].all or (entry and entry.consumed) then return false end
  Boon.withholdOptions(reward, seat)
  rollGuest(game, g, load, offer, seat, member, round)
  return true
end

function Stock.readOptions(game, g, load, reward)
  if not game.session or not Session.isAuthority(game.session) then return end
  reward = reward or Stock.reward(load)
  if not reward then return end
  local allowed, offer = available(game, g, load, reward)
  if not allowed then return end
  for seat, member in pairs(reward.guests or {}) do
    local options = member.rolls[member.round].options
    if options and member.slot == game.session.slots[seat] and member.unit.ObjectId == member.actorId
      and game:BoundGuestUnit(seat) == member.unit then
      Boon.setOptions(game.session, reward, seat, member.actorId, options)
    else
      Boon.withholdOptions(reward, seat)
    end
  end
  if not offer then return reward end
  local run = g.CurrentRun
  if offer.candidates ~= offer.source.UpgradeOptions then
    if offer.reward then Boon.withholdOptions(offer.reward, game.hostSeat) end
    offer.candidates, offer.locksObserved = offer.source.UpgradeOptions, false
  end
  if run and run.CurrentRoom == load.room and run.Hero and run.Hero.ObjectId
    and game:BindHero(game.hostSeat) == run.Hero.ObjectId then
    local scoped = offer.scene and offer.scene.members[game.hostSeat]
    local inScope = not offer.scene or (scoped and scoped.slot == game.session.slots[game.hostSeat]
      and scoped.unit == run.Hero and scoped.id == run.Hero.ObjectId)
    local options = inScope and generatedOptions(g, offer)
    if options and Boon.setOptions(game.session, reward, game.hostSeat, run.Hero.ObjectId, options) then
      return reward, offer
    end
  end
  if offer.reward then Boon.withholdOptions(offer.reward, game.hostSeat) end
  return reward
end

-- Authority-only commit of the selection issued by Game:SelectBoon. The
-- caller supplies no actor, rarity or instance data.
function Stock.grantGuest(game, roomId, rewardId, seat, selection)
  local g, session = rom.game, game.session
  if not session or not Session.isAuthority(session) or type(selection) ~= "table"
    or selection.seat ~= seat then return nil, "invalid selection" end
  local load = g.CurrentRun and game:LoadedRoom(g.CurrentRun.CurrentRoom)
  local reward = load and load.id == roomId and Stock.reward(load, rewardId)
  if not reward or reward.id ~= rewardId or load.room.Leaving then return nil, "stale opportunity" end
  local member = reward.guests and reward.guests[seat]
  local entry = reward.seats and reward.seats[seat]
  local function bound()
    return member and entry and reward.guests[seat] == member and reward.seats[seat] == entry
      and member.slot == session.slots[seat] and entry.slot == member.slot
      and member.slot.connected and entry.actor == member.actorId and member.unit.ObjectId == member.actorId
      and game:BoundGuestUnit(seat) == member.unit
  end
  if not bound() then return nil, "guest binding changed" end
  if entry.consumed and entry.grantedSelection == selection then return entry.instanceId end
  local name = entry.selected
  local allowed, offer = available(game, g, load, reward)
  if entry.pending ~= selection or not grantDefinition(name) or not allowed
    or (offer and (offer.source.StackOnly or offer.source.UpgradeOnPick)) then
    return nil, "no matching ordinary selection"
  end
  local roll = member.rolls[member.round]
  if not (roll.data and roll.data[name]) then return nil, "missing rolled option" end
  if entry.preparing then return nil, "grant in progress" end

  -- Retail AddTraitToHero with CurrentRun.Hero = the seat's hero table
  -- (hack/guest_boon.lua). quiet: the authority window's HUD shows its own seat.
  local unit = member.unit
  entry.preparing = true
  local id = table.concat({ "h2t", roomId, rewardId, seat, unit.ObjectId }, "/")
  local trait, why = GuestBoon.grant(game, g, g.CurrentRun, unit, roll, name, true, id)
  entry.preparing = nil
  if not trait then return nil, why end
  local checked, confirmed = pcall(Boon.confirm, session, reward, selection, unit.ObjectId, trait.Name, trait.Id)
  if checked and confirmed then
    entry.grantedSelection, entry.rarity = selection, trait.Rarity
    return trait.Id
  end
  -- No receipt: take the trait back the retail way, in the same context.
  pcall(SeatContext.scoped, game:SeatContext(), g.CurrentRun, unit, g.RemoveTraitData, unit, trait)
  return nil, "grant not confirmed"
end

local function selected(game, g, unit, data, args)
  local run = g.CurrentRun
  -- The primary's stock menu only (a guest seat's retail grant runs with
  -- CurrentRun.Hero = that seat, hack/guest_boon.lua).
  if not run or not unit or unit ~= run.Hero or unit ~= game:PrimaryHero() or type(data) ~= "table"
    or args.TraitData ~= data or data.TraitToReplace then return end
  local load = game:LoadedRoom(run.CurrentRoom)
  if not load then return end
  local _, offer = Stock.readOptions(game, g, load)
  if not offer then return end
  local screen = choiceScreen(g, offer.source)
  if not screen or screen.ChoiceMade ~= true then return end
  for _, trait in pairs(unit.Traits or {}) do
    if trait.Name == data.Name then return end
  end
  for _, button in ipairs(screen.UpgradeButtons or {}) do
    local item = offer.source.UpgradeOptions[button.Index]
    if button.Type == "Trait" and button.OnPressedFunctionName == "HandleUpgradeChoiceSelection"
      and button.Screen == screen and button.LootData == offer.source and button.Data == data
      and item and item.ItemName == data.Name and not item.Blocked then
      -- This observes the stock beneficiary even if their connection is down.
      -- Network/player intents enter Game:SelectBoon and require an online seat.
      local selection = Boon.select(game.session, offer.reward, game.hostSeat, unit.ObjectId, data.Name)
      if selection then return { load = load, offer = offer, selection = selection, actor = unit.ObjectId } end
    end
  end
end

local function committed(game, g, pending, unit, result)
  local run, offer = g.CurrentRun, pending.offer
  if not run or run.Hero ~= unit or unit.ObjectId ~= pending.actor or not run.CurrentRoom
    or game:LoadedRoom(run.CurrentRoom) ~= pending.load or run.CurrentRoom.Encounter ~= offer.encounter
    or Stock.current(g, pending.load) ~= offer or type(result) ~= "table" then return end
  for _, trait in pairs(unit.Traits or {}) do
    if trait == result then
      return Boon.confirm(game.session, offer.reward, pending.selection, unit.ObjectId, result.Name, result.Id)
    end
  end
end

function Stock.onGrant(game, g, original, ...)
  local unit, data, args = ...
  if type(args) ~= "table" or args.FromLoot ~= true or args.PreProcessedForDisplay ~= true then
    return original(...)
  end
  local ok, pending = pcall(selected, game, g, unit, data, args)
  if not ok or not pending then return original(...) end
  local results = table.pack(pcall(original, ...))
  if results[1] then pcall(committed, game, g, pending, unit, results[2]) end
  Boon.cancel(pending.offer.reward, pending.selection)
  if not results[1] then error(results[2], 0) end
  return table.unpack(results, 2, results.n)
end

return Stock
