-- A seat's use of anything in the room (D047 P5, M0 G6; D037: the CLI `use`,
-- the seat window's Use press and a retail use all reach Game:SeatUse).
-- Part of the Game class (hack/game.lua). Authority only.
--
-- Retail has one player: the engine's use event runs the OnUsed handler
-- (InteractLogic.lua:303-353: RecordUse, OnUseEvents, OnUsedGameStateRequirements,
-- DisableOnUse, then CallFunctionName(usee.OnUsedFunctionName, usee, args,
-- user)) with CurrentRun.Hero as the user. Here a seat uses an object and the
-- same handler body runs as a retail task in that seat's context (D047-3: the
-- user is the subject of everything it starts, presentations included):
--
--   share     the room's tracked boon drop: the seat's own share
--             (hack/stock_reward.lua take; D001/D025/D049)
--   door      an offered exit door: starts or joins the exit vote (D039)
--   vote      a use that leaves the room or changes the night for everyone
--             (D061-1: the ship's wheel, the Crossroads run and room doors):
--             starts or joins the same vote; a go or timeout runs the
--             retail use as the initiator (hack/exit_door.lua)
--   share     (also) a hammer or pom room reward: the same per-seat share as a
--             boon (D062, D078: rolled and granted by retail in the seat's
--             context, chosen with `reward choose`; no retail menu opens on
--             the authority)
--   pickup    a non-loot room reward (D062: consumables): one per seat, each
--             granted by retail in that seat's context; the object stays until
--             every online seat took its own
--   loot      any other loot (shop, bonus): refused -- its retail use opens a
--             choice menu on the authority (D078: the authority shows nothing)
--   npc       an NPC (UseNPC): the dialogue's Game:UseNpc (hack/dialogue.lua:
--             its talk session, D066 gathering) around the same retail use
--   object    anything else with a retail use (bed, mirror, cage,
--             EndRunBoon, cauldron ...): once, in the user's context
--
-- While a seat's use runs a retail presentation that freezes "the player"
-- (FreezePlayerUnit / an input block), every seat is frozen: its input is
-- neutral (Game:SeatInputBlock reason "cutscene", hack/input_route.lua), so the
-- others hold still and watch the initiator's presentation (D047-3).

local MpApi = import("gameplay/mp_api.lua")
local SeatContext = import("hack/seat_context.lua")
local Session = import("protocol/session.lua")
local StockBoon = import("hack/stock_boon.lua")
local Shares = import("gameplay/shares.lua")
local Util = import("hack/game_util.lua")
local AuthSink = import("hack/auth_sink.lua")
local stockId = Util.stockId

local Part = { methods = {} }
local Game = Part.methods

-- Reach of a Use press when the object names no InteractDistance (200, the
-- common value in ObstacleData.lua).
Part.USE_REACH = 200

-- Uses that leave the room or start the night for everyone (D061-1): the
-- ship's wheel (OnUseEvents UseShipWheel*, PresentationBiomeO.lua:880-940),
-- the Crossroads run door and room doors (UseEscapeDoor, DeathAreaSwitchRoom).
Part.VOTE_EVENTS = { UseShipWheelForward = true, UseShipWheelLeft = true, UseShipWheelRight = true }
Part.VOTE_FUNCTIONS = { UseEscapeDoor = true, DeathAreaSwitchRoom = true, UseDreamRunDoor = true }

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

local function currentLoad(self, g)
  local run = g.CurrentRun
  return run and run.CurrentRoom and self:LoadedRoom(run.CurrentRoom)
end

-- What `object` is to a seat's use (see the header), or nil.
function Game:UseKind(object, load)
  local g = rom.game
  local map = g.MapState or {}
  local id = object.ObjectId
  -- The room reward's loot or a registered loot share (lead 1B: a challenge switch's pom).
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

-- Every object of this room a seat could use now: retail world objects
-- (MapState.ActiveObstacles), loot (LootObjects) and NPCs (ActiveEnemies)
-- with a retail use, useable by the engine; offered exit doors.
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

-- The one "in reach" test (a Use press, D066 gathering): the seat's hero is
-- within the object's retail interaction distance. Returns in-reach, the
-- distance and the reach (nil distance: no location).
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

-- The seat's target: `target` an object id or a retail name (the closest of
-- that name, reach not checked), or nil: the closest useable thing in reach
-- (a Use press). filter(row): only candidates it accepts (an NPC use).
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

-- The retail OnUsed handler body (InteractLogic.lua:303-353) for `usee` with
-- `user` (the seat's hero) as the engine passes it; runs inside a retail task.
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

-- The retail use of `object` by `seat` as a retail task in the seat's
-- context (started inside the seat's scope, the task keeps that context).
-- The task is tracked (Game:CutsceneBlock, the use rows) until it returns.
-- `prelude` (optional) runs first in the same task (an NPC's per-seat lines).
-- `afterDone` (optional) runs right after `stockUse` finishes (even on error).
function Game:RunStockUse(seat, object, kind, usee, prelude, afterDone)
  local g = rom.game
  local hero = self:SeatHero(seat)
  local run = g.CurrentRun
  local s = self:SeatContext()
  local P = s and s.personal
  -- In the Crossroads local mode the authority's personal tables are parked and
  -- there is no per-seat combat hero: ThreadInSeatContext lifts park into
  -- `seat`'s partition and uses CurrentRun.Hero as the engine's user (D068/D089).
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
  local ok = AuthSink.threadWithSeat(self, seat, stockUse, g, usee or object, user, done, prelude)
  if not ok then return nil, "seat context unavailable" end
  return task
end

function Game:UseState()
  self.useState = self.useState or { serial = 0, tasks = {}, requests = {}, protected = {}, intercepted = 0 }
  if not self.useState.protected then self.useState.protected = {} end
  return self.useState
end

-- B14: shared consumable lifecycle interception. While a non-last seat's
-- UseConsumableItem runs on a shared pickup, its ObjectId is protected so
-- retail Destroy / UseableOff are suppressed and ActiveObstacles /
-- RewardsToRestore are restored once the use ends; the last seat clears
-- protection so retail retires the real object cleanly.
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
  -- Retail UseConsumableItem clears ActiveObstacles/RewardsToRestore right
  -- before calling Destroy and then yields on wait(0.2, "CheckRoomExitsReady");
  -- restoring immediately here keeps the pickup visible across that wait too.
  return filterProtected(self, nextFn, args, true, ...)
end

function Game:SeatUseUseableOff(nextFn, args, ...)
  return filterProtected(self, nextFn, args, false, ...)
end

function Game:SeatUseHooks()
  return {
    { "Destroy", function(nextFn, ...) return self:SeatUseDestroy(nextFn, ...) end },
    { "UseableOff", function(nextFn, ...) return self:SeatUseUseableOff(nextFn, ...) end },
  }
end

function Game:UseClock()
  return self.roomSyncClock and self.roomSyncClock() or os.clock()
end

-- Online seats with a hero here (the seats a pickup waits for).
function Game:UseSeats()
  local seats = {}
  for seat, slot in pairs(self.session and self.session.slots or {}) do
    if Session.slotOnline(slot) and self:SeatHero(seat) then seats[#seats + 1] = seat end
  end
  table.sort(seats)
  return seats
end

-- The encounter whose reward `object` is: the room's encounter when retail
-- SpawnRoomReward placed it on a reward point (MapState.RewardPointsUsed).
local function rewardEncounter(g, object)
  local room = g.CurrentRun and g.CurrentRun.CurrentRoom
  local map = g.MapState
  for _, id in pairs(type(map) == "table" and type(map.RewardPointsUsed) == "table" and map.RewardPointsUsed or {}) do
    if id == object.ObjectId then return room and room.Encounter end
  end
end

-- The share record of a consumable room reward (gameplay/shares.lua).
function Game:PickupRecord(load, object)
  return Shares.find(load, object.ObjectId)
    or Shares.new(load, "pickup", object, { id = object.ObjectId, encounter = rewardEncounter(rom.game, object) })
end

-- The room reward object leaves the world after its last share was taken by
-- a seat whose kind is not the object's: the removal of retail
-- UseConsumableItem (InteractLogic.lua:1110-1116).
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

-- B10 / B14: build the retail consumable `kind` bound to the real reward's
-- `objectId` by invoking retail CreateConsumableItem (InteractLogic.lua:819-914)
-- inside AuthSink.withSeat + AuthSink.runHeadless, sinking AttachLua / AddToGroup /
-- packages and preserving MapState.ActiveObstacles[objectId] so the real room
-- reward obstacle is never clobbered.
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

-- lead 1B / B14: `seat`'s share of a room reward is another kind than the
-- object (record.kinds, hack/reward_kinds.lua: e.g. consolation prize). The
-- seat runs retail UseConsumableItem on a pure consumable data table referencing
-- the real object's ObjectId (no BlankObstacle stand-in); Destroy/UseableOff
-- interception keeps the real object alive until no online seat waits for it
-- (or `after(record)` retires a loot share).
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

-- D062 / B14: `seat` takes its own copy of a consumable room reward
-- (UseConsumableItem). Retail runs directly on the real reward object in the
-- seat's context (no BlankObstacle stand-in). For seats before the last,
-- Destroy / UseableOff are intercepted via SeatUseHooks and ActiveObstacles /
-- RewardsToRestore are preserved while RoomRequiredObjects is released on the
-- first claim so exits unlock; the last seat clears protection so retail
-- disables and destroys the object cleanly. A seat whose share is another kind
-- (lead 1B) takes its own (Game:UseOwnKind).
function Game:UsePickup(seat, row, load)
  local g = rom.game
  local object = row.object
  -- The reward's share record (gameplay/shares.lua).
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

-- Lookup a world object by id across obstacles, doors, loot, and enemies.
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

-- D137 v0.2.0 (Astra #5): Dispatch validated E_INTERACT semantically by kind
-- (`use`/`gift`/`reroll`/`sell`/`buy`/`garden_plant`/`harvest_start`/`special`)
-- to its real retail entry point without folding gift/reroll/sell/buy into SeatUse!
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
      if AuthSink.canAct(self, seat) then
        AuthSink.withSeat(self, seat, g.GiveGift, targetObj, resource, amount)
      else
        g.GiveGift(targetObj, resource, amount)
      end
      return recordInteractDispatch(self, seat, target, "gift", "gift:" .. tostring(resource))
    end
    return recordInteractDispatch(self, seat, target, "gift", nil, "gift unavailable")
  end

  if kind == "reroll" then
    local targetObj = findWorldObject(g, target)
    if type(self.RerollBoon) == "function" then
      local res, why = self:RerollBoon(seat, target)
      if res then return recordInteractDispatch(self, seat, target, "reroll", "reroll:boon") end
    end
    if type(g) == "table" then
      local hero = type(self.SeatHero) == "function" and self:SeatHero(seat) or nil
      local runFn = function()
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
      end
      local res = AuthSink.canAct(self, seat) and AuthSink.withSeat(self, seat, runFn) or runFn()
      if res then
        return recordInteractDispatch(self, seat, target, "reroll", res)
      end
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
    if type(g) == "table" then
      local runFn = function()
        if type(g.PurchaseConsumableItem) == "function" and targetObj then
          g.PurchaseConsumableItem(g.CurrentRun, targetObj)
          return "buy:consumable"
        elseif type(g.UseStoreItem) == "function" and targetObj then
          g.UseStoreItem(targetObj)
          return "buy:store"
        end
        return nil
      end
      local res = AuthSink.canAct(self, seat) and AuthSink.withSeat(self, seat, runFn) or runFn()
      if res then return recordInteractDispatch(self, seat, target, "buy", res) end
    end
    return recordInteractDispatch(self, seat, target, "buy", nil, "buy unavailable")
  end

  if kind == "sell" then
    local targetObj = findWorldObject(g, target)
    if type(g) == "table" then
      local runFn = function()
        if type(g.SellTrait) == "function" and msg.itemName then
          g.SellTrait(g.CurrentRun, msg.itemName)
          return "sell:" .. tostring(msg.itemName)
        elseif type(g.HandleSellChoice) == "function" then
          g.HandleSellChoice(g.CurrentRun, targetObj, msg.itemName)
          return "sell:choice"
        end
        return nil
      end
      local res = AuthSink.canAct(self, seat) and AuthSink.withSeat(self, seat, runFn) or runFn()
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
      local runFn = function() g.GardenPlantSeed(targetObj, msg.itemName) end
      if AuthSink.canAct(self, seat) then AuthSink.withSeat(self, seat, runFn) else runFn() end
      return recordInteractDispatch(self, seat, target, "garden_plant", "garden_plant:retail")
    end
    return self:SeatUse(seat, target)
  end

  -- "use" / "special" / "harvest_start"
  return self:SeatUse(seat, target)
end

local function resolveShopItem(g, room, shopKind, slotIdx)
  if type(room) == "table" and type(room.Store) == "table" then
    if type(room.Store.StoreOptions) == "table" and room.Store.StoreOptions[slotIdx] ~= nil then
      return room.Store.StoreOptions[slotIdx], room.Store.StoreOptions, slotIdx
    end
    if type(room.Store.SpawnedStoreItems) == "table" and room.Store.SpawnedStoreItems[slotIdx] ~= nil then
      return room.Store.SpawnedStoreItems[slotIdx], room.Store.SpawnedStoreItems, slotIdx
    end
  end
  if shopKind == "world" and type(g) == "table" and type(g.MapState) == "table" and type(g.MapState.ActiveObstacles) == "table" then
    local items = {}
    for id, obj in pairs(g.MapState.ActiveObstacles) do
      if type(obj) == "table" and (obj.OnUsedFunctionName == "UseStoreItem" or obj.OnUsedFunctionName == "PurchaseConsumableItem" or (obj.ResourceCosts ~= nil and obj.Purchased ~= true)) then
        items[#items + 1] = { id = id, obj = obj }
      end
    end
    table.sort(items, function(a, b) return a.id < b.id end)
    if items[slotIdx] then
      return items[slotIdx].obj, nil, nil
    end
  end
  return nil, nil, nil
end

local function shopCostsOf(item)
  if type(item) ~= "table" then return nil end
  if type(item.ResourceCosts) == "table" then return item.ResourceCosts end
  if type(item.Cost) == "number" and item.Cost > 0 then
    return { Money = item.Cost }
  end
  return nil
end

local function resourceAmountOf(g, resName)
  if type(g) ~= "table" then return 0 end
  if type(g.GetResourceAmount) == "function" then
    local ok, val = pcall(g.GetResourceAmount, resName)
    if ok and type(val) == "number" then return val end
  end
  if type(g.GameState) == "table" and type(g.GameState.Resources) == "table" then
    return tonumber(g.GameState.Resources[resName]) or 0
  end
  return 0
end

local function spendShopCosts(g, costs, sourceName)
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

-- D137 W5-A (Astra Major #8): Execute validated & deduplicated E_SHOP_OP (`buy` | `speedup` | `sell` | `reroll`)
-- in the seat's context with real resource deduction/credit, item delivery, and reroll dispatch.
function Game:HandleShopOp(seat, msg, adjRes)
  if type(msg) ~= "table" or msg.t ~= "E_SHOP_OP" then
    return nil, "invalid E_SHOP_OP"
  end
  local g = type(rom) == "table" and rom.game or nil
  if type(g) ~= "table" then
    return recordInteractDispatch(self, seat, msg.slotIdx, "shop:" .. tostring(msg.op), nil, "no_game")
  end
  local op = msg.op
  local shopKind = msg.shopKind
  local slotIdx = msg.slotIdx

  local function execute()
    local run = type(g.CurrentRun) == "table" and g.CurrentRun or nil
    local room = run and type(run.CurrentRoom) == "table" and run.CurrentRoom or nil

    if op == "buy" or op == "speedup" then
      local item, container, containerKey = resolveShopItem(g, room, shopKind, slotIdx)
      if type(item) ~= "table" or item.Purchased == true then
        return nil, "shop_slot_empty"
      end
      local costs = shopCostsOf(item)
      if type(costs) == "table" then
        for resName, amount in pairs(costs) do
          if type(amount) == "number" and amount > 0 and resourceAmountOf(g, resName) < amount then
            return nil, "insufficient_" .. tostring(resName)
          end
        end
      end
      spendShopCosts(g, costs, item.Name or "ShopOp")
      if type(g.PurchaseConsumableItem) == "function" and item.ObjectId ~= nil then
        g.PurchaseConsumableItem(run, item)
      elseif type(g.UseStoreItem) == "function" and item.ObjectId ~= nil then
        g.UseStoreItem(item)
      elseif item.Type == "Trait" and type(g.AddTraitToHero) == "function" then
        g.AddTraitToHero({ TraitName = item.Name })
      elseif type(g.AddConsumableItem) == "function" then
        g.AddConsumableItem(run, item)
      elseif type(item.AddResources) == "table" and type(g.AddResources) == "function" then
        g.AddResources(item.AddResources, item.Name or "ShopOp")
      else
        local hero = (type(self.SeatHero) == "function" and self:SeatHero(seat)) or (run and run.Hero) or nil
        if type(hero) == "table" then
          if item.Type == "Trait" and type(item.Name) == "string" then
            hero.Traits = hero.Traits or {}
            hero.Traits[#hero.Traits + 1] = { Name = item.Name }
          end
          if type(item.HealAmount) == "number" and item.HealAmount > 0 and type(hero.Health) == "number" then
            local maxHp = type(hero.MaxHealth) == "number" and hero.MaxHealth or (hero.Health + item.HealAmount)
            hero.Health = math.min(maxHp, hero.Health + item.HealAmount)
          end
        end
        if type(item.AddResources) == "table" and type(g.GameState) == "table" then
          g.GameState.Resources = g.GameState.Resources or {}
          for rName, rAmt in pairs(item.AddResources) do
            g.GameState.Resources[rName] = (tonumber(g.GameState.Resources[rName]) or 0) + (tonumber(rAmt) or 0)
          end
        end
      end
      item.Purchased = true
      if container ~= nil and containerKey ~= nil then
        container[containerKey] = nil
      end
      if run then
        run.WellPurchases = (run.WellPurchases or 0) + 1
      end
      return "shop:" .. op .. ":" .. tostring(item.Name or slotIdx)
    end

    if op == "sell" then
      local sellOpts = room and type(room.SellOptions) == "table" and room.SellOptions or nil
      local sellData = sellOpts and sellOpts[slotIdx] or nil
      if type(sellData) ~= "table" then
        return nil, "sell_slot_empty"
      end
      local traitName = sellData.Name or sellData.UpgradeName
      local sellValue = tonumber(sellData.Value) or 0
      if type(g.RemoveWeaponTrait) == "function" and traitName then
        g.RemoveWeaponTrait(traitName, { Silent = true })
      elseif type(g.RemoveTrait) == "function" and run and run.Hero and traitName then
        g.RemoveTrait(run.Hero, traitName)
      elseif type(g.SellTrait) == "function" and traitName then
        g.SellTrait(run, traitName)
      else
        local hero = (type(self.SeatHero) == "function" and self:SeatHero(seat)) or (run and run.Hero) or nil
        if type(hero) == "table" and type(hero.Traits) == "table" and traitName then
          for i = #hero.Traits, 1, -1 do
            local tr = hero.Traits[i]
            if (type(tr) == "table" and tr.Name == traitName) or tr == traitName then
              table.remove(hero.Traits, i)
              break
            end
          end
        end
      end
      if sellValue > 0 then
        if type(g.AddResource) == "function" then
          g.AddResource("Money", sellValue, "TraitSell")
        elseif type(g.GameState) == "table" then
          g.GameState.Resources = g.GameState.Resources or {}
          g.GameState.Resources.Money = (tonumber(g.GameState.Resources.Money) or 0) + sellValue
        end
      end
      sellOpts[slotIdx] = nil
      room.TraitsSold = (room.TraitsSold or 0) + 1
      return "shop:sell:" .. tostring(traitName or slotIdx)
    end

    if op == "reroll" then
      if run and type(run.NumRerolls) == "number" and run.NumRerolls <= 0 then
        return nil, "no_rerolls"
      end
      if shopKind == "sell" and type(g.GenerateSellTraitShop) == "function" and room then
        if run and type(run.NumRerolls) == "number" then run.NumRerolls = run.NumRerolls - 1 end
        room.SellOptions = nil
        g.GenerateSellTraitShop(room, {})
        return "shop:reroll:sell"
      elseif type(g.RerollStore) == "function" then
        if run and type(run.NumRerolls) == "number" then run.NumRerolls = run.NumRerolls - 1 end
        g.RerollStore(nil, { Data = room and room.Store or nil })
        return "shop:reroll:store"
      elseif type(g.AttemptReroll) == "function" then
        g.AttemptReroll(run, room and room.Store or room)
        return "shop:reroll:attempt"
      elseif type(g.FillInShopOptions) == "function" and room then
        if run and type(run.NumRerolls) == "number" then run.NumRerolls = run.NumRerolls - 1 end
        g.FillInShopOptions({ RoomName = room.Name, StoreData = room.Store })
        return "shop:reroll:fill"
      end
      return nil, "shop_reroll_unavailable"
    end

    return nil, "unsupported_shop_op:" .. tostring(op)
  end

  local res, why
  if AuthSink.canAct(self, seat) then
    res, why = AuthSink.withSeat(self, seat, execute)
  else
    res, why = execute()
  end
  return recordInteractDispatch(self, seat, slotIdx, "shop:" .. tostring(op), res, why)
end

-- A seat's use (D037: the CLI `use`, E_INTERACT and the reward CLI all end here).
-- Returns what it did, or nil and why.
function Game:SeatUse(seat, target)
  local g = rom.game
  if not self.session or not Session.isAuthority(self.session) then return nil, "requires the authority" end
  if not self.session.slots[seat] then return nil, "seat " .. tostring(seat) .. " is not in the roster" end
  -- The remembrance (hack/flashback.lua, D061-8): only Chronos acts.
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
      -- NPC dialogue (D056/D057/D063/D066, hack/dialogue.lua): its talk session
      -- around the one retail OnUsed (Game:RunStockUse).
      local status, reason = self:UseNpc(seat, row.object)
      result, why = status and ("npc " .. tostring(row.name) .. " " .. status) or nil, reason
    elseif row.kind == "loot" then
      why = "loot outside the room's reward: its retail use opens a choice menu on the authority (D078)"
    elseif row.kind == "pickup" then
      if not load then
        why = "no loaded room"
      else
        result, why = self:UsePickup(seat, row, load)
      end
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

-- Presentation freeze (D047-3): a seat's use task runs and retail, in that
-- task, stopped or held the user (FreezePlayerUnit, an input block: recorded
-- for the user's seat since P7, Game:SeatStockBlocks, hack/seat_block.lua).
-- Then every seat holds still (reason cutscene of Game:SeatInputBlock).
-- Returns frozen and the running task.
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
  -- Every room reward's per-seat shares, boons and pickups alike (gameplay/shares.lua).
  for _, record in ipairs(load and Shares.list(load) or {}) do
    local alive = record.object and stockId(record.object.ObjectId) and g.IdExists({ Id = record.object.ObjectId }) == true
    lines[#lines + 1] = Shares.row(record, alive)
  end
  return lines
end

-- Console: use <seat> [<object id>|<retail name>] [req=<token>]. Without a
-- target: what the seat's Use press would use. `use list <seat>`: the
-- candidates with their kind and distance.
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
