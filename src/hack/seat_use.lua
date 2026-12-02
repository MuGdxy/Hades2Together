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
--   pickup    a non-boon room reward (D062: consumables, hammer, pom, ...):
--             one per seat, each granted by retail in that seat's context;
--             the object stays until every online seat took its own
--   object    anything else with a retail use (bed, mirror, cage,
--             EndRunBoon, cauldron, NPC, shop item ...): once, in the
--             user's context
--
-- While a seat's use runs a retail presentation that freezes "the player"
-- (FreezePlayerUnit / an input block), every seat is frozen: its input is
-- neutral (Game:SeatInputBlock reason "cutscene", input_route.lua), so the
-- others hold still and watch the initiator's presentation (D047-3).

local SeatContext = import("hack/seat_context.lua")
local Session = import("protocol/session.lua")
local StockBoon = import("hack/stock_boon.lua")
local Util = import("hack/game_util.lua")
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
  local offer = load and StockBoon.current(g, load)
  if offer and offer.objectId == id then return "share" end
  if type(map.OfferedExitDoors) == "table" and map.OfferedExitDoors[id] == object then return "door" end
  if isVote(object) then return "vote" end
  local loot = type(g.LootObjects) == "table" and g.LootObjects[id] == object
  local required = type(map.RoomRequiredObjects) == "table" and map.RoomRequiredObjects[id] == object
  local record = load and load.useShares and load.useShares.byId[id]
  if record or ((loot or (required and object.OnUsedFunctionName == "UseConsumableItem")) and not costly(object)
    and not StockBoon.isBoonLoot(g, object)) then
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
-- that name), or nil: the closest useable thing in reach (a Use press).
function Game:UseTarget(seat, target, load)
  local hero = self:SeatHero(seat)
  if type(hero) ~= "table" or not hero.ObjectId then return nil, "seat " .. tostring(seat) .. " has no hero here" end
  local x, y = self:location(hero.ObjectId)
  if not x then return nil, "seat hero has no location" end
  local best, bestDistance, named
  for _, row in ipairs(self:UseCandidates(load)) do
    if target == nil or target == row.id or target == row.name then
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
local function stockUse(g, usee, user, done)
  local ok, err = pcall(function()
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
function Game:RunStockUse(seat, object, kind, usee)
  local g = rom.game
  local hero = self:SeatHero(seat)
  local run = g.CurrentRun
  if type(hero) ~= "table" or type(run) ~= "table" then return nil, "no run or seat hero" end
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
  end
  local s = self:SeatContext()
  if run.Hero ~= hero then
    SeatContext.scoped(s, run, hero, g.thread, stockUse, g, usee or object, hero, done)
  else
    g.thread(stockUse, g, usee or object, hero, done)
  end
  return task
end

function Game:UseState()
  self.useState = self.useState or { serial = 0, tasks = {}, requests = {}, frozenInputs = 0 }
  return self.useState
end

function Game:UseClock()
  return self.roomSyncClock and self.roomSyncClock() or os.clock()
end

-- D062: the per-seat record of a non-boon room reward (load.useShares). The
-- record follows the reward across the copies retail leaves for the next
-- seat; byId maps each copy's object id to it.
local function shareRecord(load, object)
  load.useShares = load.useShares or { byId = {}, list = {} }
  local shares = load.useShares
  local record = shares.byId[object.ObjectId]
  if not record then
    record = { name = object.Name, firstId = object.ObjectId, object = object, taken = {}, order = {},
      respawn = object.RespawnAfterUse }
    shares.byId[object.ObjectId] = record
    shares.list[#shares.list + 1] = record
  end
  return record
end

-- Online seats with a hero here (the seats a pickup waits for).
function Game:UseSeats()
  local seats = {}
  for seat, slot in pairs(self.session and self.session.slots or {}) do
    if slot.connected and self:SeatHero(seat) then seats[#seats + 1] = seat end
  end
  table.sort(seats)
  return seats
end

-- D062: `seat` takes its own copy of a non-boon room reward. Retail grants
-- it in the seat's context. The seats before the last leave the object for
-- the others:
--   loot (hammer, pom ...: UseLoot)    retail's own RespawnAfterUse: HandleLootPickup
--                                      leaves a fresh copy on the spot (its options
--                                      roll in the next taker's context); the copy
--                                      does not hold the exits (the first claim is
--                                      the world's, as for boons, D049)
--   consumable (UseConsumableItem ...) the retail use on a stand-in: an invisible
--                                      obstacle on the spot takes the use's removal
--                                      (UseableOff, Destroy); the first claim also
--                                      releases the room's requirement, so retail's
--                                      own CheckRoomExitsReady unlocks the exits
-- The last seat takes the object itself (retail removes it).
function Game:UsePickup(seat, row, load)
  local g = rom.game
  local object = row.object
  local record = shareRecord(load, object)
  if record.taken[seat] then return nil, "already-taken seat=" .. seat end
  local hero = self:SeatHero(seat)
  if not hero or hero.IsDead or self:SeatIsDown(seat) then return nil, "hero is down" end
  if g.AreScreensActive() then return nil, "a retail screen is open" end
  local waiting = {}
  for _, other in ipairs(self:UseSeats()) do
    if other ~= seat and not record.taken[other] then waiting[#waiting + 1] = other end
  end
  local last = #waiting == 0
  local first = next(record.taken) == nil
  local map = g.MapState
  local usee = object
  if object.OnUsedFunctionName == "UseLoot" then
    object.RespawnAfterUse = (not last) or record.respawn
    record.pendingCopy = not last and object or nil
  elseif not last then
    local ok, stand = pcall(g.SpawnObstacle, { Name = "BlankObstacle", DestinationId = object.ObjectId, Group = "Standing" })
    if not ok or not stockId(stand) then return nil, "no stand-in for the retail use" end
    usee = {}
    for key, value in pairs(object) do usee[key] = value end
    usee.ObjectId = stand
    if first and type(map) == "table" and type(map.RoomRequiredObjects) == "table" then
      map.RoomRequiredObjects[object.ObjectId] = nil
    end
  end
  record.taken[seat] = true
  record.order[#record.order + 1] = seat
  self.stockMenuSeat = seat
  local task, why = self:RunStockUse(seat, object, "pickup", usee)
  if not task then
    record.taken[seat] = nil
    table.remove(record.order)
    return nil, why
  end
  record.last = ("seat=%d %s%s"):format(seat, last and "last" or "kept", first and " first" or "")
  return ("pickup name=%s handler=%s seat=%d %s waiting=%s"):format(tostring(object.Name),
    tostring(object.OnUsedFunctionName), seat, last and "last" or "kept",
    #waiting > 0 and table.concat(waiting, ",") or "none")
end

-- CreateLoot (owner "use"): the copy retail's RespawnAfterUse leaves for the
-- next seat joins the pickup's record and does not hold the exits.
function Game:UseCreateLoot(nextFn, args, ...)
  local result = table.pack(nextFn(args, ...))
  local loot = result[1]
  local g = rom.game
  local load = g.CurrentRun and currentLoad(self, g)
  local shares = load and load.useShares
  if shares and type(args) == "table" and type(loot) == "table" and stockId(loot.ObjectId) then
    for _, record in ipairs(shares.list) do
      if record.pendingCopy and record.pendingCopy == args.LootData then
        record.pendingCopy, record.object = nil, loot
        shares.byId[loot.ObjectId] = record
        loot.RespawnAfterUse = record.respawn
        local map = g.MapState
        if type(map) == "table" and type(map.RoomRequiredObjects) == "table" then map.RoomRequiredObjects[loot.ObjectId] = nil end
        record.copies = (record.copies or 0) + 1
      end
    end
  end
  return table.unpack(result, 1, result.n)
end

-- Registry hooks (owner "use", Game:InstallHooks).
function Game:UseHooks()
  return {
    { "CreateLoot", function(nextFn, ...) return self:UseCreateLoot(nextFn, ...) end },
  }
end

-- A seat's use (D037: the CLI `use`, the seat window's Use press and the
-- reward CLI all end here). target: nil (Use press), an object id or name.
-- Returns what it did, or nil and why.
function Game:SeatUse(seat, target)
  local g = rom.game
  if not self.session or not Session.isAuthority(self.session) then return nil, "requires the authority" end
  if not self.session.slots[seat] then return nil, "seat " .. tostring(seat) .. " is not in the roster" end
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
      local status, reason = self:ExitVote(seat, "start", row.id, "use")
      result, why = status and (row.kind .. " " .. status) or nil, reason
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

-- Presentation freeze (D047-3): while a seat's use task runs and retail has
-- frozen "the player" (an input block, or FreezePlayerUnit's Move block),
-- every seat holds still. One reason of Game:SeatInputBlock.
function Game:CutsceneBlock()
  local st = self.useState
  if not st then return false end
  local running
  for _, task in ipairs(st.tasks) do
    if task.running and task.kind ~= "pickup" then running = task end
  end
  if not running then return false end
  local g = rom.game
  local blocked = type(g.IsInputAllowed) == "function" and g.IsInputAllowed({}) == false
  local map = g.SessionMapState
  -- FreezePlayerUnit: TogglePlayerMove(false, flag) (InteractLogic.lua:1539)
  -- and ToggleCombatControl(..., false, flag) on Move.
  local moveBlocks = type(map) == "table" and map.PlayerMoveBlocks
  if not blocked and type(moveBlocks) == "table" and next(moveBlocks) ~= nil then blocked = true end
  local controls = type(map) == "table" and map.PlayerControlBlocks
  local move = type(controls) == "table" and controls.Move
  if not blocked and type(move) == "table" then
    for flag in pairs(move) do
      if flag ~= "H2TNativeInput" then blocked = true end
    end
  end
  return blocked, running
end

-- The one per-seat input block (lead decision, audit B #5): why `seat` may
-- not act now, as { reasons = { <reason> = <detail>, ... }, first = <reason> }
-- or nil. SubmitInput neutralizes a blocked seat's input; snap2 `blk` carries
-- it so the seat's own window stops its local hero (client/own_seat.lua).
-- Reasons: cutscene (a seat's use holds the player in a presentation,
-- D047-3); talk (a dialogue, D056) once Game:TalkBlocks exists.
Part.BLOCK_ORDER = { "cutscene", "talk" }
function Game:SeatInputBlock(seat)
  local reasons
  local frozen, by = self:CutsceneBlock()
  if frozen then reasons = { cutscene = by and (by.seat .. ":" .. tostring(by.name)) or true } end
  if type(self.TalkBlocks) == "function" and self:TalkBlocks(seat) then
    reasons = reasons or {}
    reasons.talk = true
  end
  if not reasons then return nil end
  for _, reason in ipairs(Part.BLOCK_ORDER) do
    if reasons[reason] then return { reasons = reasons, first = reason } end
  end
  return { reasons = reasons, first = next(reasons) }
end

function Game:UseLines()
  local st = self.useState
  local lines = {}
  if not st then return { "use tasks=0 frozen=false frozenInputs=0" } end
  local frozen, by = self:CutsceneBlock()
  lines[1] = ("use tasks=%d frozen=%s by=%s frozenInputs=%d"):format(st.serial, tostring(frozen),
    by and (by.seat .. ":" .. tostring(by.name)) or "none", st.frozenInputs)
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
  for _, record in ipairs(load and load.useShares and load.useShares.list or {}) do
    local alive = record.object and stockId(record.object.ObjectId) and g.IdExists({ Id = record.object.ObjectId }) == true
    lines[#lines + 1] = ("useShare name=%s first=%s id=%s taken=%s copies=%d stands=%s last=%s"):format(record.name,
      tostring(record.firstId), tostring(record.object and record.object.ObjectId), #record.order > 0 and table.concat(record.order, ",") or "none",
      record.copies or 0, tostring(alive), tostring(record.last or "none"):gsub("%s", "_"))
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
