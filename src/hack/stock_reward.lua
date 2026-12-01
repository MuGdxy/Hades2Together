-- Reward pickup and boon choice for any seat (D037: CLI and the control page
-- call these; the stock button or interaction runs the same stock function).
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
-- The primary seat drives the stock objects above. A guest seat owns a private,
-- independently rolled share of each boon opportunity (hack/guest_boon.lua) and
-- claims it through Game:ClaimBoon; the stock world object belongs to the primary.
local Session = import("protocol/session.lua")
local StockBoon = import("hack/stock_boon.lua")
local Reward = {}

local function seatOf(game, seat)
  local session = game.session
  if not session or not Session.isAuthority(session) then return nil, "requires the local authority" end
  if not Session.validSeat(seat, Session.capacity(session)) or not session.slots[seat] then
    return nil, "seat " .. tostring(seat) .. " is not in the roster"
  end
  local g = rom.game
  local unit
  if seat == game.hostSeat then unit = g.CurrentRun and g.CurrentRun.Hero else unit = game:BoundGuestUnit(seat) end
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
local function pickups(g)
  local map, rows, seen = g.MapState or {}, {}, {}
  local function consider(id, object)
    if seen[id] or type(object) ~= "table" or object.ObjectId ~= id or type(object.Name) ~= "string"
      or type(object.OnUsedFunctionName) ~= "string" then return end
    local loot = type(g.LootObjects) == "table" and g.LootObjects[id] == object
    local consumable = type(map.ActiveObstacles) == "table" and map.ActiveObstacles[id] == object
    if not loot and not consumable then return end
    if g.IdExists({ Id = id }) ~= true then return end
    seen[id] = true
    rows[#rows + 1] = { id = id, object = object, name = object.Name,
      kind = StockBoon.isBoonLoot(g, object) and "boon" or loot and "loot" or "consumable",
      useable = g.IsUseable({ Id = id }) == true, cost = costly(object),
      required = type(map.RoomRequiredObjects) == "table" and map.RoomRequiredObjects[id] == object }
  end
  for id, object in pairs(type(map.RoomRequiredObjects) == "table" and map.RoomRequiredObjects or {}) do consider(id, object) end
  for id, object in pairs(type(g.LootObjects) == "table" and g.LootObjects or {}) do consider(id, object) end
  table.sort(rows, function(a, b) return a.id < b.id end)
  return rows
end

-- The stock boon menu currently open, if any.
local function openMenu(g)
  local screen = g.ScreenAnchors and g.ScreenAnchors.ChoiceScreen
  if type(screen) == "table" and g.ActiveScreens and g.ActiveScreens[screen.Name] == screen and screen.KeepOpen
    and not screen.ChoiceMade then return screen end
end

local function menuRows(g, screen)
  local rows = {}
  local items = screen.Source and screen.Source.UpgradeOptions or {}
  for _, button in ipairs(screen.UpgradeButtons or {}) do
    local data = button.Data
    if type(data) == "table" and type(data.Name) == "string" then
      local item = items[button.Index]
      rows[#rows + 1] = { name = data.Name, rarity = data.Rarity, button = button,
        blocked = (item and item.Blocked) and true or false, replaces = data.TraitToReplace }
    end
  end
  return rows
end

-- Guest shares of boon opportunities in this room, newest first.
local function guestShares(game, g, load, seat)
  local shares = {}
  local claims = load and load.boonClaims or {}
  for i = #claims, 1, -1 do
    local reward = claims[i]
    local member = reward.guests and reward.guests[seat]
    if member then
      local offer = load.boonOffer
      local objectId = offer and offer.id == reward.id and offer.objectId or nil
      shares[#shares + 1] = { reward = reward, member = member, objectId = objectId,
        entry = reward.seats and reward.seats[seat] }
    end
  end
  return shares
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
  game:RoomRewards() -- observe the stock object and open every seat's share first
  local lines = {}
  local function add(line) lines[#lines + 1] = "  " .. line end
  if seat == game.hostSeat then
    for _, row in ipairs(pickups(g)) do
      add(("reward id=%d type=%s name=%s useable=%s required=%s cost=%s"):format(row.id, row.kind, row.name,
        tostring(row.useable), tostring(row.required), tostring(row.cost)))
    end
    local screen = openMenu(g)
    if screen then
      -- input=ready once the stock HandleScreenInput waits on this screen and
      -- input is allowed (a press before that is not taken: menu opening).
      local ready = g.HasWaitUntil("ScreenInput" .. screen.Name) and g.IsInputAllowed({})
      add("menu source=" .. tostring(screen.Source and screen.Source.Name) .. " input=" .. (ready and "ready" or "waiting"))
      for _, row in ipairs(menuRows(g, screen)) do
        add(("option name=%s rarity=%s%s%s"):format(row.name, tostring(row.rarity),
          row.blocked and " blocked=true" or "", row.replaces and (" replaces=" .. tostring(row.replaces)) or ""))
      end
    end
  else
    for _, share in ipairs(guestShares(game, g, load, seat)) do
      local entry, member = share.entry, share.member
      local state = entry and entry.consumed and "consumed" or member.taken and "open" or "available"
      add(("reward id=%s type=boon name=%s share=seat%d round=%d state=%s%s"):format(
        tostring(share.objectId or ("offer" .. share.reward.id)), tostring(share.reward.kind), seat, member.round,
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
  end
  for _, held in ipairs(StockBoon.readHeld(unit) or {}) do
    add(("held name=%s rarity=%s stacks=%d"):format(held.name, held.rarity, held.stacks))
  end
  local header = ("seat=%d room=%s hero=%d"):format(seat, tostring(load.id), unit.ObjectId)
  return header, lines
end

-- The stock OnUsed handler body (InteractLogic.lua:303-353) for one object,
-- with the seat's hero as user. Runs inside a stock thread: UseLoot waits on
-- its presentation and the choice menu.
local function stockUse(g, usee, user)
  if usee.UnuseableWhenDead and usee.IsDead then return end
  if not usee.ManualRecordUse and usee.ObjectId ~= nil then g.RecordUse(usee.ObjectId, usee.Name) end
  if g.SessionMapState and g.SessionMapState.SprintActive and g.SessionMapState.WaitUntilAutoSprintInput then
    g.EndAutoSprint({ Halt = true, EndWeapon = true })
  end
  g.RunEventsGeneric(usee.OnUseEvents, usee)
  if usee.OnUsedGameStateRequirements == nil or g.IsGameStateEligible(usee, usee.OnUsedGameStateRequirements) then
    if usee.DisableOnUse then g.UseableOff({ Id = usee.ObjectId }) end
    if usee.UseSound ~= nil then g.PlaySound({ Name = usee.UseSound, Id = usee.ObjectId }) end
    if usee.OnUsedFunctionName ~= nil then
      g.CallFunctionName(usee.OnUsedFunctionName, usee, usee.OnUsedFunctionArgs, user)
    end
    if usee.NotifyName ~= nil then g.notifyExistingWaiters(usee.NotifyName) end
  elseif usee.OnUsedFailedPresentation ~= nil then
    g.CallFunctionName(usee.OnUsedFailedPresentation, usee, usee.OnUsedFailedPresentationArgs, user)
  end
end

function Reward.take(game, seat, id)
  local unit, reason = seatOf(game, seat)
  if not unit then return nil, reason end
  local g = rom.game
  local load = currentLoad(game, g)
  if not load then return nil, "no loaded room" end
  game:RoomRewards()
  if seat ~= game.hostSeat then
    -- A guest takes its own share of a boon opportunity; the stock object stays the primary's.
    for _, share in ipairs(guestShares(game, g, load, seat)) do
      if share.objectId == id or ("offer" .. share.reward.id) == tostring(id) then
        if share.entry and share.entry.consumed then
          return nil, "already claimed choice=" .. share.entry.consumed
        end
        local options, why = rollText(share.member.rolls[share.member.round])
        if not options then return nil, "no options for this seat: " .. tostring(why) end
        share.member.taken = true
        return "opened name=" .. tostring(share.reward.kind) .. " options=" .. table.concat(options, ",")
      end
    end
    for _, row in ipairs(pickups(g)) do
      if row.id == id then
        return nil, ("%s %s has no per-seat share; its stock effect applies to the primary hero"):format(row.kind, row.name)
      end
    end
    return nil, "no reward " .. tostring(id) .. " for seat " .. seat
  end
  local target
  for _, row in ipairs(pickups(g)) do if row.id == id then target = row end end
  if not target then return nil, "no stock pickup with id " .. tostring(id) end
  if not target.useable then return nil, "stock object is not useable (already taken?)" end
  if unit.IsDead then return nil, "hero is dead" end
  if g.AreScreensActive() then return nil, "a stock screen is open" end
  if type(g[target.object.OnUsedFunctionName]) ~= "function" then
    return nil, "unknown stock handler " .. target.object.OnUsedFunctionName
  end
  g.thread(stockUse, g, target.object, unit)
  return ("started handler=%s name=%s type=%s"):format(target.object.OnUsedFunctionName, target.name, target.kind)
end

function Reward.choose(game, seat, option)
  local unit, reason = seatOf(game, seat)
  if not unit then return nil, reason end
  local g = rom.game
  local load = currentLoad(game, g)
  if not load then return nil, "no loaded room" end
  game:RoomRewards() -- issue the current host menu round and guest options
  if seat ~= game.hostSeat then
    for _, share in ipairs(guestShares(game, g, load, seat)) do
      local entry = share.entry
      if entry and entry.consumed then
        if entry.consumed == option then return nil, "already claimed choice=" .. entry.consumed end
      elseif share.member.taken then
        local round = StockBoon.guestGrantRound(share.reward, seat, option)
        if round then return game:ClaimBoon(seat, load.id, share.reward.id, round, option) end
      end
    end
    for _, share in ipairs(guestShares(game, g, load, seat)) do
      if share.entry and share.entry.consumed then return nil, "already claimed choice=" .. share.entry.consumed end
      if not share.member.taken then return nil, "take the reward first" end
    end
    return nil, "option " .. option .. " is not offered to seat " .. seat
  end
  local screen = openMenu(g)
  if not screen then
    local offer = load.boonOffer
    local entry = offer and offer.reward and offer.reward.seats and offer.reward.seats[seat]
    if entry and entry.consumed then return nil, "already claimed choice=" .. entry.consumed end
    return nil, "no open reward menu"
  end
  local row
  for _, candidate in ipairs(menuRows(g, screen)) do
    if candidate.name == option and not candidate.blocked then row = candidate end
  end
  if not row then return nil, "option " .. option .. " is not on the open menu" end
  local offer = load.boonOffer
  if offer and offer.source == screen.Source and StockBoon.current(g, load) == offer and offer.reward then
    -- Tracked opportunity: the scoped path also records the per-seat receipt.
    local menu = offer.menu
    if not menu or not menu.buttons[option] then return nil, "option " .. option .. " not issued to this seat" end
    return game:ClaimBoon(seat, load.id, offer.id, menu.round, option)
  end
  -- Untracked stock menu (hammer, pom, bonus loot ...): the same button press.
  local button = row.button
  if button.OnPressedFunctionName == nil or not button.Id or g.IsUseable({ Id = button.Id }) ~= true
    or not g.HasWaitUntil("ScreenInput" .. screen.Name) then return nil, "stock menu is not accepting input" end
  StockBoon.pressButton(g, screen, button.Id)
  return nil, "stock selection dispatched; grant not confirmed", true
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
    local instance, why, dispatched = Reward.choose(game, seat, arg)
    local request = "reward choose seat=" .. seat .. " option=" .. arg
    if instance then return "OK " .. request .. " state=granted instance=" .. tostring(instance) .. tail end
    if dispatched then return "OK " .. request .. " state=dispatched (read back with reward list)" .. tail end
    return "ERR " .. request .. " " .. tostring(why) .. tail
  end
  return usage
end

return Reward
