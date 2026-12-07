-- A seat's use of anything in the room (D047 P5, M0 G6; D037: the CLI `use`,
-- the seat window's Use press and a retail use all reach Game:SeatUse).
-- Part of the Game class (hack/game.lua). Authority only.
--
-- Sibling parts share the small helpers exported on Part:
--   hack/seat_progression.lua  Selene spell offers & Path of Stars talent sessions
--   hack/seat_shops.lua        Well/Surface/Store ops & Crossroads hub claims
--
-- Retail has one player: the engine's use event runs the OnUsed handler
-- (InteractLogic.lua:303-353: RecordUse, OnUseEvents, OnUsedGameStateRequirements,
-- DisableOnUse, then CallFunctionName(usee.OnUsedFunctionName, usee, args,
-- user)) with CurrentRun.Hero as the user. Here a seat uses an object and the
-- same handler body runs as a retail task in that seat's context (D047-3: the
-- user is the subject of everything it starts, presentations included):
--
--   share     the room's tracked boon drop / hammer / pom share (D001/D025/D049/D062)
--   door      an offered exit door: starts or joins the exit vote (D039)
--   vote      ship's wheel, Crossroads run/room doors (D061-1): starts/joins exit vote
--   pickup    a non-loot room reward (D062 consumables): one per seat, kept until last
--   loot      any other loot (shop, bonus): refused (D078: authority shows no menu)
--   npc       an NPC (UseNPC): dialogue's Game:UseNpc around the retail use
--   object    anything else with a retail use: once, in the user's context

local MpApi = import("gameplay/mp_api.lua")
local Hooks = import("hack/hooks.lua")
local SeatContext = import("hack/seat_context.lua")
local Session = import("protocol/session.lua")
local StockBoon = import("hack/stock_boon.lua")
local Shares = import("gameplay/shares.lua")
local Util = import("hack/game_util.lua")
local AuthSink = import("hack/auth_sink.lua")
local stockId = Util.stockId

local Part = { methods = {} }
local Game = Part.methods

-- Reach of a Use press when the object names no InteractDistance (ObstacleData.lua).
Part.USE_REACH = 200

-- Uses that leave the room or start the night for everyone (D061-1).
Part.VOTE_EVENTS = { UseShipWheelForward = true, UseShipWheelLeft = true, UseShipWheelRight = true }
Part.VOTE_FUNCTIONS = { UseEscapeDoor = true, DeathAreaSwitchRoom = true, UseDreamRunDoor = true }

-- ---- Shared Helpers (exported for seat_progression.lua & seat_shops.lua) ---

local function currentLoad(self, g)
  local run = g and g.CurrentRun
  return run and run.CurrentRoom and self:LoadedRoom(run.CurrentRoom)
end
Part.currentLoad = currentLoad

local function canActInSeat(self, seat)
  local hero = type(self.SeatHero) == "function" and self:SeatHero(seat) or nil
  if type(hero) == "table" then return true end
  local s = type(self.SeatContext) == "function" and self:SeatContext() or self.seatContext
  local P = s and s.personal
  return P ~= nil and (P.parked == true or P.parkSuspended == true) and P.seatId ~= nil and P.seatId[seat] ~= nil
end

local function runInSeat(self, seat, fn, ...)
  if canActInSeat(self, seat) then
    return AuthSink.withSeat(self, seat, fn, ...)
  end
  return fn(...)
end
Part.runInSeat = runInSeat

local function recordInteractDispatch(self, seat, target, kind, result, why)
  local st = self:UseState()
  st.requests[seat] = {
    target = tostring(target or "press"),
    id = type(target) == "number" and target or nil,
    kind = kind,
    result = result,
    why = not result and why or nil,
    at = self:UseClock(),
    n = ((st.requests[seat] and st.requests[seat].n) or 0) + 1,
  }
  return result, why
end
Part.recordInteractDispatch = recordInteractDispatch

local function deepCopyTable(value, seen)
  if type(value) ~= "table" then return value end
  seen = seen or {}
  if seen[value] then return seen[value] end
  local out = {}
  seen[value] = out
  for k, v in pairs(value) do
    out[deepCopyTable(k, seen)] = deepCopyTable(v, seen)
  end
  return out
end
Part.deepCopyTable = deepCopyTable

local function resourceAmountOf(g, resName)
  if type(g) ~= "table" then return 0 end
  if type(g.GetResourceAmount) == "function" then
    local val = g.GetResourceAmount(resName)
    if type(val) == "number" then return val end
  end
  if type(g.GameState) == "table" and type(g.GameState.Resources) == "table" then
    return tonumber(g.GameState.Resources[resName]) or 0
  end
  return 0
end
Part.resourceAmountOf = resourceAmountOf

local function canAffordCosts(g, costs)
  if type(costs) ~= "table" then return true, nil end
  for resName, amount in pairs(costs) do
    if type(amount) == "number" and amount > 0 and resourceAmountOf(g, resName) < amount then
      return false, "insufficient_" .. tostring(resName)
    end
  end
  return true, nil
end
Part.canAffordCosts = canAffordCosts

local function spendResources(g, costs, sourceName)
  if type(costs) ~= "table" then return true end
  if type(g.SpendResources) == "function" then
    g.SpendResources(costs, sourceName or "ShopOp", { SkipQuestStatusCheck = true })
    return true
  end
  if type(g.SpendResource) == "function" then
    for resName, amount in pairs(costs) do
      if type(amount) == "number" and amount > 0 then
        g.SpendResource(resName, amount, sourceName or "ShopOp", { SkipQuestStatusCheck = true })
      end
    end
    return true
  end
  if type(g.GameState) == "table" then
    g.GameState.Resources = g.GameState.Resources or {}
    for resName, amount in pairs(costs) do
      if type(amount) == "number" and amount > 0 then
        g.GameState.Resources[resName] = math.max(0, (tonumber(g.GameState.Resources[resName]) or 0) - amount)
      end
    end
    return true
  end
  return false
end
Part.spendResources = spendResources

local function addResource(g, resName, amount, sourceName)
  local amt = tonumber(amount) or 0
  if amt <= 0 or type(resName) ~= "string" or resName == "" then return false end
  if type(g.AddResource) == "function" then
    g.AddResource(resName, amt, sourceName or "AuthorityOp")
    return true
  end
  if type(g.GameState) == "table" then
    g.GameState.Resources = g.GameState.Resources or {}
    g.GameState.Resources[resName] = (tonumber(g.GameState.Resources[resName]) or 0) + amt
    return true
  end
  return false
end
Part.addResource = addResource

-- ---- Candidate Discovery & Target Resolution -------------------------------

local function isVote(object)
  if Part.VOTE_FUNCTIONS[object.OnUsedFunctionName] then return true end
  for _, event in ipairs(type(object.OnUseEvents) == "table" and object.OnUseEvents or {}) do
    if type(event) == "table" and Part.VOTE_EVENTS[event.FunctionName] then return true end
  end
  return false
end

local function hasUse(object)
  return type(object) == "table" and (type(object.OnUsedFunctionName) == "string" or type(object.OnUseEvents) == "table")
end

local function costly(object)
  for _, amount in pairs(type(object.ResourceCosts) == "table" and object.ResourceCosts or {}) do
    if type(amount) == "number" and amount > 0 then return true end
  end
  return false
end

function Game:UseKind(object, load)
  local g = rom.game
  local map = g.MapState or {}
  local id = object.ObjectId
  if load and StockBoon.offerOf(g, load, id) then return "share" end
  if type(map.OfferedExitDoors) == "table" and map.OfferedExitDoors[id] == object then return "door" end
  if isVote(object) then return "vote" end
  if object.OnUsedFunctionName == "UseNPC" then return "npc" end
  local loot = type(g.LootObjects) == "table" and g.LootObjects[id] == object
  local required = type(map.RoomRequiredObjects) == "table" and map.RoomRequiredObjects[id] == object
  local record = load and Shares.find(load, id)
  if loot or object.OnUsedFunctionName == "UseLoot" then return "loot" end
  if (record and record.share == "pickup") or (required and object.OnUsedFunctionName == "UseConsumableItem" and not costly(object)) then
    return "pickup"
  end
  return "object"
end

function Game:UseCandidates(load)
  local g = rom.game
  local rows, seen = {}, {}
  local function consider(id, object)
    if seen[id] or not stockId(id) or not hasUse(object) or object.ObjectId ~= id then return end
    if object.IsDead and object.UnuseableWhenDead then return end
    if g.IdExists({ Id = id }) ~= true then return end
    seen[id] = true
    local kind = self:UseKind(object, load)
    if kind == "door" and not self:ExitDoorCheck(id) then return end
    if kind == "vote" and not self:VoteTargetCheck(id) then return end
    if kind ~= "share" and kind ~= "door" and g.IsUseable({ Id = id }) ~= true then return end
    rows[#rows + 1] = { id = id, object = object, name = object.Name, kind = kind }
  end
  local map = g.MapState or {}
  for id, object in pairs(type(map.ActiveObstacles) == "table" and map.ActiveObstacles or {}) do consider(id, object) end
  for id, object in pairs(type(g.LootObjects) == "table" and g.LootObjects or {}) do consider(id, object) end
  for id, object in pairs(type(g.ActiveEnemies) == "table" and g.ActiveEnemies or {}) do
    if object.OnUsedFunctionName == "UseNPC" then consider(id, object) end
  end
  for id, door in pairs(type(map.OfferedExitDoors) == "table" and map.OfferedExitDoors or {}) do consider(id, door) end
  table.sort(rows, function(a, b) return a.id < b.id end)
  return rows
end

local function reachOf(object)
  return object.InteractDistance or (type(object.NextInteractLines) == "table" and object.NextInteractLines.InteractDistance)
    or Part.USE_REACH
end

function Game:SeatInUseReach(seat, object)
  local hero = self:SeatHero(seat)
  if type(hero) ~= "table" or not hero.ObjectId or type(object) ~= "table" or not object.ObjectId then return false end
  local x, y = self:location(hero.ObjectId)
  local ox, oy = self:location(object.ObjectId)
  local reach = reachOf(object)
  if not x or not ox then return false, nil, reach end
  local distance = math.sqrt((ox - x) ^ 2 + (oy - y) ^ 2)
  return distance <= reach, distance, reach
end

function Game:UseTarget(seat, target, load, filter)
  local hero = self:SeatHero(seat)
  if type(hero) ~= "table" or not hero.ObjectId then return nil, "seat " .. tostring(seat) .. " has no hero here" end
  local x, y = self:location(hero.ObjectId)
  if not x then return nil, "seat hero has no location" end
  local best, bestDistance, named
  for _, row in ipairs(self:UseCandidates(load)) do
    if (target == nil or target == row.id or target == row.name) and (filter == nil or filter(row)) then
      named = row
      local ox, oy = self:location(row.id)
      local distance = ox and math.sqrt((ox - x) ^ 2 + (oy - y) ^ 2) or math.huge
      if (target ~= nil or distance <= reachOf(row.object)) and (not bestDistance or distance < bestDistance) then
        best, bestDistance = row, distance
      end
    end
  end
  if best then
    best.distance = bestDistance
    return best
  end
  if target == nil then return nil, "nothing to use in reach" end
  return nil, named and "not useable" or ("no useable " .. tostring(target) .. " in this room")
end

-- ---- Retail OnUsed Execution & Shared Pickup Lifecycle ---------------------

-- Retail OnUsed handler body (InteractLogic.lua:303-353); runs inside a retail task.
local function stockUse(g, usee, user, done, prelude)
  local ok, err = pcall(function()
    if prelude then prelude() end
    if usee.UnuseableWhenDead and usee.IsDead then return end
    if not usee.ManualRecordUse and usee.ObjectId ~= nil then g.RecordUse(usee.ObjectId, usee.Name) end
    if g.SessionMapState and g.SessionMapState.SprintActive and g.SessionMapState.WaitUntilAutoSprintInput then
      g.EndAutoSprint({ Halt = true, EndWeapon = true })
    end
    g.RunEventsGeneric(usee.OnUseEvents, usee)
    if usee.OnUsedGameStateRequirements == nil or g.IsGameStateEligible(usee, usee.OnUsedGameStateRequirements) then
      if usee.DisableOnUse then g.UseableOff({ Id = usee.ObjectId }) end
      if usee.UseSound ~= nil then g.PlaySound({ Name = usee.UseSound, Id = usee.ObjectId }) end
      if usee.ShakeSelf ~= nil then g.Shake({ Id = usee.ObjectId, Distance = 2, Speed = 300, Duration = 0.15 }) end
      if usee.OnUsedVoiceLines ~= nil then g.thread(g.PlayVoiceLines, usee.OnUsedVoiceLines, true) end
      if usee.OnUsedGlobalVoiceLines ~= nil and g.GlobalVoiceLines then
        g.thread(g.PlayVoiceLines, g.GlobalVoiceLines[usee.OnUsedGlobalVoiceLines], true)
      end
      if usee.OnUsedFunctionName ~= nil then
        g.CallFunctionName(usee.OnUsedFunctionName, usee, usee.OnUsedFunctionArgs, user)
      end
      if usee.NotifyName ~= nil then g.notifyExistingWaiters(usee.NotifyName) end
    elseif usee.OnUsedFailedPresentation ~= nil then
      g.CallFunctionName(usee.OnUsedFailedPresentation, usee, usee.OnUsedFailedPresentationArgs, user)
    end
  end)
  if done then done(ok, err) end
  if not ok then error(err, 0) end
end
Part.stockUse = stockUse

function Game:RunStockUse(seat, object, kind, usee, prelude, afterDone)
  local g = rom.game
  local hero = self:SeatHero(seat)
  local run = g.CurrentRun
  local s = self:SeatContext()
  local P = s and s.personal
  local parked = P ~= nil and (P.parked == true or P.parkSuspended == true)
  local user = parked and (type(run) == "table" and type(run.Hero) == "table" and run.Hero or nil)
    or (type(hero) == "table" and hero or nil)
  if type(user) ~= "table" or type(run) ~= "table" then return nil, "no run or seat hero" end
  if type(g.thread) ~= "function" or type(g.CallFunctionName) ~= "function" then return nil, "retail thread unavailable" end
  local st = self:UseState()
  st.serial = st.serial + 1
  local task = { serial = st.serial, seat = seat, name = object.Name, id = object.ObjectId, kind = kind, running = true,
    started = self:UseClock() }
  st.tasks[#st.tasks + 1] = task
  while #st.tasks > 8 do table.remove(st.tasks, 1) end
  local function done(ok, err)
    task.running, task.ok, task.ended = false, ok, self:UseClock()
    if not ok then task.error = tostring(err):gsub("%s+", " "):sub(1, 160) end
    if afterDone then afterDone(ok, err) end
  end
  if type(self.hooks) == "table" and type(g) == "table" then
    Hooks.ensure(self.hooks, g, true)
  end
  local ok = AuthSink.threadWithSeat(self, seat, stockUse, g, usee or object, user, done, prelude)
  if not ok then return nil, "seat context unavailable" end
  return task
end

function Game:UseState()
  self.useState = self.useState or { serial = 0, tasks = {}, requests = {}, protected = {}, intercepted = 0 }
  if not self.useState.protected then self.useState.protected = {} end
  return self.useState
end

-- B14: protect a shared consumable's ObjectId until the last online seat claims it.
local function protectPickup(self, g, object)
  local st = self:UseState()
  local id = object.ObjectId
  local map = g.MapState
  local enc = g.CurrentRun and g.CurrentRun.CurrentRoom and g.CurrentRun.CurrentRoom.Encounter
  local entry = st.protected[id]
  if not entry then
    entry = {
      object = object,
      active = 0,
      hadObstacle = type(map) == "table" and type(map.ActiveObstacles) == "table" and map.ActiveObstacles[id] == object,
      restoreMap = type(enc) == "table" and type(enc.RewardsToRestore) == "table" and enc.RewardsToRestore or nil,
      restoreVal = type(enc) == "table" and type(enc.RewardsToRestore) == "table" and enc.RewardsToRestore[id] or nil,
    }
    st.protected[id] = entry
  end
  entry.active = entry.active + 1
  return entry
end

local function restoreProtectedEntry(g, id, entry)
  local map = type(g) == "table" and g.MapState
  if entry.hadObstacle and type(map) == "table" and type(map.ActiveObstacles) == "table" then
    map.ActiveObstacles[id] = entry.object
  end
  if entry.restoreVal ~= nil and type(entry.restoreMap) == "table" then
    entry.restoreMap[id] = entry.restoreVal
  end
end

local function releasePickupProtection(self, g, id)
  local st = self:UseState()
  local entry = st.protected[id]
  if not entry then return end
  restoreProtectedEntry(g, id, entry)
  entry.active = entry.active - 1
  if entry.active <= 0 then
    st.protected[id] = nil
  end
end

local function clearPickupProtection(self, id)
  local st = self.useState
  if st and st.protected then st.protected[id] = nil end
end

local function filterProtected(self, nextFn, args, restoreOnBlock, ...)
  local st = self.useState
  local prot = st and st.protected
  if not prot or next(prot) == nil or type(args) ~= "table" then
    return nextFn(args, ...)
  end
  local g = rom and rom.game
  if type(args.Ids) == "table" then
    local kept, blocked = {}, false
    for _, id in ipairs(args.Ids) do
      if prot[id] then
        blocked = true
        if restoreOnBlock then restoreProtectedEntry(g, id, prot[id]) end
      else
        kept[#kept + 1] = id
      end
    end
    if not blocked then return nextFn(args, ...) end
    st.intercepted = (st.intercepted or 0) + 1
    if #kept == 0 then return nil end
    local copy = {}
    for k, v in pairs(args) do copy[k] = v end
    copy.Ids = kept
    return nextFn(copy, ...)
  elseif args.Id ~= nil and prot[args.Id] then
    if restoreOnBlock then restoreProtectedEntry(g, args.Id, prot[args.Id]) end
    st.intercepted = (st.intercepted or 0) + 1
    return nil
  end
  return nextFn(args, ...)
end

function Game:SeatUseDestroy(nextFn, args, ...)
  return filterProtected(self, nextFn, args, true, ...)
end

function Game:SeatUseUseableOff(nextFn, args, ...)
  return filterProtected(self, nextFn, args, false, ...)
end

-- Combines core shared-pickup hooks with progression screen hooks (hack/seat_progression.lua).
function Game:SeatUseHooks()
  local hooks = {
    { "Destroy", function(nextFn, ...) return self:SeatUseDestroy(nextFn, ...) end },
    { "UseableOff", function(nextFn, ...) return self:SeatUseUseableOff(nextFn, ...) end },
  }
  if type(self.SeatProgressionHooks) == "function" then
    for _, entry in ipairs(self:SeatProgressionHooks()) do
      hooks[#hooks + 1] = entry
    end
  end
  return hooks
end

function Game:UseClock()
  return self.roomSyncClock and self.roomSyncClock() or os.clock()
end

function Game:UseSeats()
  local seats = {}
  for seat, slot in pairs(self.session and self.session.slots or {}) do
    if Session.slotOnline(slot) and self:SeatHero(seat) then seats[#seats + 1] = seat end
  end
  table.sort(seats)
  return seats
end

local function rewardEncounter(g, object)
  local room = g.CurrentRun and g.CurrentRun.CurrentRoom
  local map = g.MapState
  for _, id in pairs(type(map) == "table" and type(map.RewardPointsUsed) == "table" and map.RewardPointsUsed or {}) do
    if id == object.ObjectId then return room and room.Encounter end
  end
end

function Game:PickupRecord(load, object)
  return Shares.find(load, object.ObjectId)
    or Shares.new(load, "pickup", object, { id = object.ObjectId, encounter = rewardEncounter(rom.game, object) })
end

local function retire(g, object)
  local map = g.MapState
  if type(g.UseableOff) == "function" then g.UseableOff({ Id = object.ObjectId }) end
  if type(map) == "table" then
    if type(map.RoomRequiredObjects) == "table" then map.RoomRequiredObjects[object.ObjectId] = nil end
    if type(map.ActiveObstacles) == "table" and map.ActiveObstacles[object.ObjectId] == object then
      map.ActiveObstacles[object.ObjectId] = nil
    end
  end
  local encounter = g.CurrentRun and g.CurrentRun.CurrentRoom and g.CurrentRun.CurrentRoom.Encounter
  if type(encounter) == "table" and type(encounter.RewardsToRestore) == "table" then
    encounter.RewardsToRestore[object.ObjectId] = nil
  end
  if type(g.Destroy) == "function" then g.Destroy({ Id = object.ObjectId }) end
end

function Game:SeatKindItem(seat, kind, objectId)
  local g = rom.game
  local function build()
    local map = type(g.MapState) == "table" and g.MapState or nil
    local obstacles = map and type(map.ActiveObstacles) == "table" and map.ActiveObstacles or nil
    local prevObstacle = obstacles and obstacles[objectId] or nil
    local ok, item = pcall(AuthSink.runHeadless, g, {
      hooks = type(self.Hooks) == "function" and self:Hooks() or nil,
      skipWaits = true,
      extraSinks = {
        AddToGroup = true,
        LoadVoiceBanks = true,
        LoadPackages = true,
        UpdateCostText = true,
        DebugAssert = true,
      },
    }, g.CreateConsumableItem, objectId, kind, nil, { IgnoreSounds = true, RunProgressUpgradeEligible = true })
    if obstacles then obstacles[objectId] = prevObstacle end
    if not ok then error(item, 0) end
    if type(item) ~= "table" then return nil end
    item.IgnorePurchase = true
    item.PurchaseRequirements = nil
    item.ResourceCosts = nil
    item.ManualRecordUse = nil
    if type(g.ApplyConsumableItemResourceMultiplier) == "function" then
      g.ApplyConsumableItemResourceMultiplier(g.CurrentRun.CurrentRoom, item)
    end
    if item.ExtractValues ~= nil and type(g.ExtractValues) == "function" then
      g.ExtractValues(g.CurrentRun.Hero, item, item)
    end
    return item
  end
  return AuthSink.withSeat(self, seat, build)
end

function Game:UseOwnKind(seat, record, object, after)
  local g = rom.game
  if Shares.taken(record, seat) then return nil, "already-taken seat=" .. seat end
  local hero = self:SeatHero(seat)
  if not hero or hero.IsDead or self:SeatIsDown(seat) then return nil, "hero is down" end
  if g.AreScreensActive() then return nil, "a retail screen is open" end
  local kind = Shares.kind(record, seat)
  if kind == Shares.NONE then return nil, "seat " .. seat .. " has no share of this reward" end
  local built, item = pcall(self.SeatKindItem, self, seat, kind, object.ObjectId)
  if not built or type(item) ~= "table" then
    return nil, "no retail consumable " .. tostring(kind) .. (built and "" or (": " .. tostring(item)))
  end
  local map = g.MapState
  local waiting = Shares.waiting(record, self:UseSeats(), seat)
  local last = (not after) and (#waiting == 0)
  local required = record.firstClaim == nil and type(map) == "table" and type(map.RoomRequiredObjects) == "table"
    and map.RoomRequiredObjects[object.ObjectId] or nil
  if required then map.RoomRequiredObjects[object.ObjectId] = nil end
  Shares.claim(record, seat, kind)
  local id = object.ObjectId
  local afterDone
  if last then
    clearPickupProtection(self, id)
  else
    protectPickup(self, g, object)
    afterDone = function() releasePickupProtection(self, g, id) end
  end
  local task, why = self:RunStockUse(seat, object, "pickup", item, nil, afterDone)
  if not task then
    if not last then releasePickupProtection(self, g, id) end
    Shares.unclaim(record, seat)
    if required then map.RoomRequiredObjects[object.ObjectId] = required end
    return nil, why
  end
  if after then
    if #waiting == 0 then clearPickupProtection(self, id) end
    after(record)
  elseif last and g.IdExists({ Id = id }) == true then
    retire(g, object)
  end
  return ("own kind=%s object=%s seat=%d waiting=%s"):format(tostring(kind), tostring(object.Name), seat,
    #waiting > 0 and table.concat(waiting, ",") or "none")
end

function Game:UsePickup(seat, row, load)
  local g = rom.game
  local object = row.object
  local record = self:PickupRecord(load, object)
  if Shares.taken(record, seat) then return nil, "already-taken seat=" .. seat end
  if Shares.otherKind(record, seat) then
    local result, why = self:UseOwnKind(seat, record, object)
    if not result then return nil, why end
    return ("pickup name=%s handler=%s %s"):format(tostring(object.Name), tostring(object.OnUsedFunctionName), result)
  end
  local hero = self:SeatHero(seat)
  if not hero or hero.IsDead or self:SeatIsDown(seat) then return nil, "hero is down" end
  if g.AreScreensActive() then return nil, "a retail screen is open" end
  local waiting = Shares.waiting(record, self:UseSeats(), seat)
  local last = #waiting == 0
  local first = record.firstClaim == nil
  local map = g.MapState
  local id = object.ObjectId
  local required = first and type(map) == "table" and type(map.RoomRequiredObjects) == "table"
    and map.RoomRequiredObjects[id] or nil
  local afterDone
  if last then
    clearPickupProtection(self, id)
  else
    protectPickup(self, g, object)
    if required then map.RoomRequiredObjects[id] = nil end
    afterDone = function() releasePickupProtection(self, g, id) end
  end
  Shares.claim(record, seat, object.Name)
  local task, why = self:RunStockUse(seat, object, "pickup", object, nil, afterDone)
  if not task then
    if not last then releasePickupProtection(self, g, id) end
    Shares.unclaim(record, seat)
    if required then map.RoomRequiredObjects[id] = required end
    return nil, why
  end
  return ("pickup name=%s handler=%s seat=%d %s waiting=%s"):format(tostring(object.Name),
    tostring(object.OnUsedFunctionName), seat, last and "last" or "kept",
    #waiting > 0 and table.concat(waiting, ",") or "none")
end

-- ---- Semantic E_INTERACT & Core SeatUse Dispatch ---------------------------

local function findWorldObject(g, id)
  if type(g) ~= "table" or id == nil then return nil end
  local map = type(g.MapState) == "table" and g.MapState or nil
  if map then
    if type(map.ActiveObstacles) == "table" and map.ActiveObstacles[id] then return map.ActiveObstacles[id] end
    if type(map.OfferedExitDoors) == "table" and map.OfferedExitDoors[id] then return map.OfferedExitDoors[id] end
  end
  if type(g.LootObjects) == "table" and g.LootObjects[id] then return g.LootObjects[id] end
  if type(g.ActiveEnemies) == "table" and g.ActiveEnemies[id] then return g.ActiveEnemies[id] end
  return nil
end

function Game:RerollBoon(seat, offerOp)
  local StockReward = import("hack/stock_reward.lua")
  return StockReward.reroll(self, type(rom) == "table" and rom.game or nil, seat, offerOp)
end

-- Dispatch validated E_INTERACT semantically by kind (`use`/`gift`/`reroll`/
-- `sell`/`buy`/`garden_plant`/`harvest_start`/`special`) to its retail entry point.
function Game:HandleInteract(seat, msg)
  if type(msg) ~= "table" or msg.t ~= "E_INTERACT" then
    return nil, "invalid E_INTERACT"
  end
  local g = type(rom) == "table" and rom.game or nil
  local target = msg.targetObjectId
  local kind = msg.interactKind or msg.kind or "use"

  if kind == "gift" then
    local resource = msg.itemName or "GiftPoints"
    local amount = msg.amount or 1
    if type(self.TeamGift) == "function" then
      local s = type(self.SeatContext) == "function" and self:SeatContext() or nil
      if s and SeatContext.active(s) and s.personal and s.personal.attached then
        local res, why = self:TeamGift(seat, target, resource, amount)
        return recordInteractDispatch(self, seat, target, "gift", res and ("gift:" .. tostring(res.result or "given")) or nil, why)
      end
    end
    local targetObj = findWorldObject(g, target)
    if type(g) == "table" and type(g.GiveGift) == "function" and targetObj then
      runInSeat(self, seat, g.GiveGift, targetObj, resource, amount)
      return recordInteractDispatch(self, seat, target, "gift", "gift:" .. tostring(resource))
    end
    return recordInteractDispatch(self, seat, target, "gift", nil, "gift unavailable")
  end

  if kind == "reroll" then
    local targetObj = findWorldObject(g, target)
    if type(self.RerollBoon) == "function" then
      local res, why = self:RerollBoon(seat, target)
      if res then return recordInteractDispatch(self, seat, target, "reroll", "reroll:boon") end
      if why == "no_rerolls" or why == "reroll_blocked" then
        return recordInteractDispatch(self, seat, target, "reroll", nil, why)
      end
    end
    if type(g) == "table" then
      local hero = type(self.SeatHero) == "function" and self:SeatHero(seat) or nil
      local res = runInSeat(self, seat, function()
        if type(g.AttemptReroll) == "function" then
          g.AttemptReroll(g.CurrentRun, targetObj)
          return "reroll:attempt"
        end
        if type(targetObj) == "table" and type(targetObj.RerollFunctionName) == "string"
          and type(g.CallFunctionName) == "function" then
          g.CallFunctionName(targetObj.RerollFunctionName, targetObj, targetObj.RerollFunctionArgs, hero)
          return "reroll:" .. targetObj.RerollFunctionName
        end
        if type(g.RerollBoonLoot) == "function" and targetObj then
          g.RerollBoonLoot(targetObj)
          return "reroll:loot"
        end
        return nil
      end)
      if res then return recordInteractDispatch(self, seat, target, "reroll", res) end
    end
    return recordInteractDispatch(self, seat, target, "reroll", nil, "reroll unavailable")
  end

  if kind == "buy" then
    local itemName = msg.itemName
    if type(self.WorldBuy) == "function" and type(itemName) == "string" and itemName ~= "" then
      local res, why = self:WorldBuy("start", seat, itemName)
      return recordInteractDispatch(self, seat, target, "buy", res and ("buy:" .. itemName) or nil, why)
    end
    local targetObj = findWorldObject(g, target)
    if type(g) == "table" and targetObj then
      local res = runInSeat(self, seat, function()
        if type(g.PurchaseConsumableItem) == "function" then
          g.PurchaseConsumableItem(g.CurrentRun, targetObj)
          return "buy:consumable"
        elseif type(g.UseStoreItem) == "function" then
          g.UseStoreItem(targetObj)
          return "buy:store"
        end
        return nil
      end)
      if res then return recordInteractDispatch(self, seat, target, "buy", res) end
    end
    return recordInteractDispatch(self, seat, target, "buy", nil, "buy unavailable")
  end

  if kind == "sell" then
    local targetObj = findWorldObject(g, target)
    if type(g) == "table" then
      local res = runInSeat(self, seat, function()
        if type(g.SellTrait) == "function" and msg.itemName then
          g.SellTrait(g.CurrentRun, msg.itemName)
          return "sell:" .. tostring(msg.itemName)
        elseif type(g.HandleSellChoice) == "function" then
          g.HandleSellChoice(g.CurrentRun, targetObj, msg.itemName)
          return "sell:choice"
        end
        return nil
      end)
      if res then return recordInteractDispatch(self, seat, target, "sell", res) end
    end
    return recordInteractDispatch(self, seat, target, "sell", nil, "sell unavailable")
  end

  if kind == "garden_plant" then
    if type(self.HubClaim) == "function" and target and msg.itemName then
      local res, why = self:HubClaim(seat, { kind = "plant", target = target, arg = msg.itemName, multi = msg.multiMode }, self:UseClock())
      return recordInteractDispatch(self, seat, target, "garden_plant", res and "garden_plant:claim" or nil, why)
    end
    if type(g) == "table" and type(g.GardenPlantSeed) == "function" then
      local targetObj = findWorldObject(g, target)
      runInSeat(self, seat, g.GardenPlantSeed, targetObj, msg.itemName)
      return recordInteractDispatch(self, seat, target, "garden_plant", "garden_plant:retail")
    end
    return self:SeatUse(seat, target)
  end

  return self:SeatUse(seat, target)
end

-- A seat's use (D037: CLI `use`, E_INTERACT and the reward CLI all end here).
function Game:SeatUse(seat, target)
  local g = rom.game
  if not self.session or not Session.isAuthority(self.session) then return nil, "requires the authority" end
  if not self.session.slots[seat] then return nil, "seat " .. tostring(seat) .. " is not in the roster" end
  local held = type(self.FlashbackUseRefusal) == "function" and self:FlashbackUseRefusal(seat)
  if held then return nil, held end
  local load = currentLoad(self, g) or nil
  local row, why = self:UseTarget(seat, target, load)
  local st = self:UseState()
  local result
  if row then
    if row.kind == "share" then
      local StockReward = import("hack/stock_reward.lua")
      local taken, reason = StockReward.take(self, seat, row.id)
      result, why = taken and ("share " .. taken) or nil, reason
    elseif row.kind == "door" or row.kind == "vote" then
      local status, reason = MpApi.authorityCall(self, "exitVote", "start", seat, row.id, "use")
      result, why = status and (row.kind .. " " .. status) or nil, reason
    elseif row.kind == "npc" then
      local status, reason = self:UseNpc(seat, row.object)
      result, why = status and ("npc " .. tostring(row.name) .. " " .. status) or nil, reason
    elseif row.kind == "loot" then
      why = "loot outside the room's reward: its retail use opens a choice menu on the authority (D078)"
    elseif row.kind == "pickup" then
      if not load then why = "no loaded room" else result, why = self:UsePickup(seat, row, load) end
    else
      if self:SeatIsDown(seat) then
        why = "hero is down"
      else
        local task, reason = self:RunStockUse(seat, row.object, "object")
        result, why = task and ("object name=" .. tostring(row.name) .. " started task=" .. task.serial) or nil, reason
      end
    end
  end
  st.requests[seat] = { target = tostring(target or "press"), id = row and row.id, name = row and row.name,
    kind = row and row.kind, result = result, why = not result and why or nil, at = self:UseClock(),
    n = ((st.requests[seat] and st.requests[seat].n) or 0) + 1 }
  return result, why
end

-- Presentation freeze (D047-3): when a running non-pickup use task holds the user,
-- every seat holds still (reason cutscene of Game:SeatInputBlock).
function Game:CutsceneBlock()
  local st = self.useState
  if not st then return false end
  local running
  for _, task in ipairs(st.tasks) do
    if task.running and task.kind ~= "pickup" then running = task end
  end
  if not running then return false end
  local block = type(self.SeatStockBlocks) == "function" and self:SeatStockBlocks(running.seat)
  return block ~= nil and (block.stop or block.move) == true, running
end

function Game:UseLines()
  local st = self.useState
  local lines = {}
  if not st then return { "use tasks=0 frozen=false by=none" } end
  local frozen, by = self:CutsceneBlock()
  lines[1] = ("use tasks=%d frozen=%s by=%s"):format(st.serial, tostring(frozen),
    by and (by.seat .. ":" .. tostring(by.name)) or "none")
  for _, task in ipairs(st.tasks) do
    lines[#lines + 1] = ("useTask n=%d seat=%d kind=%s name=%s id=%s running=%s ok=%s error=%s"):format(task.serial,
      task.seat, task.kind, tostring(task.name), tostring(task.id), tostring(task.running), tostring(task.ok),
      task.error and task.error:gsub("%s", "_") or "none")
  end
  local seats = {}
  for seat in pairs(st.requests) do seats[#seats + 1] = seat end
  table.sort(seats)
  for _, seat in ipairs(seats) do
    local r = st.requests[seat]
    lines[#lines + 1] = ("useRequest seat=%d n=%d target=%s id=%s name=%s kind=%s result=%s why=%s"):format(seat, r.n,
      r.target, tostring(r.id), tostring(r.name), tostring(r.kind), r.result and r.result:gsub("%s", "_") or "none",
      r.why and tostring(r.why):gsub("%s", "_") or "none")
  end
  local g = rom.game
  local load = g.CurrentRun and currentLoad(self, g)
  for _, record in ipairs(load and Shares.list(load) or {}) do
    local alive = record.object and stockId(record.object.ObjectId) and g.IdExists({ Id = record.object.ObjectId }) == true
    lines[#lines + 1] = Shares.row(record, alive)
  end
  return lines
end

function Game:UseCommand(words)
  local req = words[#words] and words[#words]:match("^req=([%w_%-]+)$")
  local n = req and #words - 1 or #words
  local tail = req and (" req=" .. req) or ""
  local usage = "ERR usage: use <seat> [objectId|name] | use list <seat>" .. tail
  if words[2] == "list" then
    local seat = n == 3 and tonumber((words[3] or ""):match("^[1-9]%d*$") or "")
    if not seat then return usage end
    local g = rom.game
    local load = currentLoad(self, g) or nil
    local hero = self:SeatHero(seat)
    local hx, hy
    if hero and hero.ObjectId then hx, hy = self:location(hero.ObjectId) end
    local out = { "OK use list seat=" .. seat .. tail }
    for _, row in ipairs(self:UseCandidates(load)) do
      local x, y = self:location(row.id)
      local distance = (x and hx) and ("%.0f"):format(math.sqrt((x - hx) ^ 2 + (y - hy) ^ 2)) or "unknown"
      out[#out + 1] = ("  object id=%d name=%s kind=%s handler=%s distance=%s reach=%s"):format(row.id, tostring(row.name),
        row.kind, tostring(row.object.OnUsedFunctionName or "events"), distance, tostring(reachOf(row.object)))
    end
    return table.concat(out, "\n")
  end
  local seat = tonumber((words[2] or ""):match("^[1-9]%d*$") or "")
  if not seat or (n ~= 2 and n ~= 3) then return usage end
  local target
  if n == 3 then
    if #words[3] > 128 or not words[3]:match("^[%w_]+$") then return usage end
    target = tonumber(words[3]:match("^%d+$") or "") or words[3]
  end
  local result, why = self:SeatUse(seat, target)
  local request = "use seat=" .. seat .. " target=" .. tostring(target or "press")
  if not result then return "ERR " .. request .. " " .. tostring(why) .. tail end
  return "OK " .. request .. " " .. result .. tail
end

return Part
