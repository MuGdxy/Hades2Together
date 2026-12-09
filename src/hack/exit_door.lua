-- Cross-room exit vote (D039) on the authority: the vote state, the door
-- checks, carrying out a decision with the stock door use and the authority
-- window's prompt. Part of the Game class (hack/game.lua).

local Messages = import("protocol/messages.lua")
local Session = import("protocol/session.lua")
local ExitVote = import("multiplayer/exit_vote.lua")
local ExitPrompt = import("client/exit_prompt.lua")
local Hooks = import("hack/hooks.lua")
local MpApi = import("multiplayer/mp_api.lua")
local SeatContext = import("hack/seat_context.lua")
local TeleportAction = import("hack/teleport_action.lua")
local Util = import("hack/game_util.lua")
local finite = Util.finite
local stockId = Util.stockId
local roomInstance = Util.roomInstance
local atan2 = math.atan2 or math.atan

local function faceUnitDeg(g, id, deg)
  if type(g) ~= "table" or type(id) ~= "number" or not finite(deg) then return end
  pcall(function()
    if type(g.SetAngle) == "function" then g.SetAngle({ Id = id, Angle = deg }) end
    if type(g.SetGoalAngle) == "function" then g.SetGoalAngle({ Id = id, Angle = deg, CompleteAngle = true }) end
  end)
end

local Part = { methods = {} }
local Game = Part.methods

-- Cross-room exit vote (D039, multiplayer/exit_vote.lua). State lives on this
-- persistent instance. Game:ExitVote is the one authority entry: a seat's
-- stock door use (InterceptDoorUse), the control queue (exit ... CLI, control
-- page) and the seats' exitVote messages (authority/server.lua) all call it.
function Game:ExitVoteState()
  self.exitVote = self.exitVote or ExitVote.new()
  return self.exitVote
end

local function exitClock(self)
  return self.roomSyncClock and self.roomSyncClock() or os.clock()
end

local function exitTick(self)
  return self.roomSync and self.roomSync.tick or 0
end

-- The room instance id (same as snap2 room.inst), the stock room and its name.
function Game:ExitVoteRoom()
  local room = self:ActiveRoom(rom.game)
  local load = room and self:LoadedRoom(room)
  if not load then return nil end
  return roomInstance(self, load), room, load.name
end

-- The stock usability of an offered exit door (RoomLogic.lua AttemptUseDoor
-- 751-759: InUse, ReadyToUse, CheckRoomExitsReady 3100, CheckSpecialDoorRequirement
-- 876; an EncounterCost door starts an encounter instead of leaving, 761-806).
-- Returns the door table, or nil and why.
function Game:ExitDoorCheck(id)
  local g = rom.game
  local map = g.MapState
  local door = stockId(id) and type(map) == "table" and type(map.OfferedExitDoors) == "table" and map.OfferedExitDoors[id]
  if type(door) ~= "table" or door.ObjectId ~= id then return nil, "door " .. tostring(id) .. " is not an offered exit" end
  local room = g.CurrentRun and g.CurrentRun.CurrentRoom
  if type(room) ~= "table" or room.Leaving then return nil, "room is being left" end
  if self.roomSync and self.roomSync.phase == "waiting" then return nil, "room is still starting (D036 barrier)" end
  if door.InUse then return nil, "door is in use" end
  if not door.ReadyToUse then return nil, "exit is locked (ReadyToUse=false)" end
  if type(g.CheckRoomExitsReady) == "function" and not g.CheckRoomExitsReady(room) then
    return nil, "room exits not ready (CheckRoomExitsReady)"
  end
  if type(g.CheckSpecialDoorRequirement) == "function" then
    local why = g.CheckSpecialDoorRequirement(door)
    if why ~= nil then return nil, "special door requirement " .. tostring(why) end
  end
  if door.EncounterCost ~= nil then return nil, "door has an encounter cost" end
  return door
end

-- A vote's target (D061-1): an offered exit door (Game:ExitDoorCheck) or
-- another use that leaves the room or starts the night for everyone (the
-- ship's wheel, the Crossroads run door; hack/seat_use.lua kind "vote"),
-- useable now. Returns the object and its kind, or nil and why.
function Game:VoteTargetCheck(id)
  local door, why = self:ExitDoorCheck(id)
  if door then return door, "door" end
  local g = rom.game
  local map = g.MapState
  local object = stockId(id) and type(map) == "table" and type(map.ActiveObstacles) == "table" and map.ActiveObstacles[id]
  if type(object) == "table" and object.ObjectId == id and self:UseKind(object) == "vote" then
    local room = g.CurrentRun and g.CurrentRun.CurrentRoom
    if type(room) == "table" and room.Leaving then return nil, "room is being left" end
    if self.roomSync and self.roomSync.phase == "waiting" then return nil, "room is still starting (D036 barrier)" end
    if g.IsUseable({ Id = id }) ~= true then return nil, "not useable now" end
    -- A ship's wheel is offered only from retail ShipsEncounterSetup on
    -- (MapState.ShipWheels[id].ReadyToUse, RoomLogic.lua:1390-1421). The
    -- room's central wheel is useable by default from the room's load until
    -- that setup turns it off: not a choice then (p5use live run 19).
    if type(object.Name) == "string" and object.Name:match("^ShipsSteeringWheel") then
      local offered = type(map.ShipWheels) == "table" and map.ShipWheels[id]
      if type(offered) ~= "table" or not offered.ReadyToUse then return nil, "the ship's wheel is not offered yet" end
    end
    return object, "vote"
  end
  return nil, why
end

-- The retail use of a decided vote target that is not a door (the ship's
-- wheel: OnUseEvents UseShipWheel* -> ShipWheelEnd, which advances the ship
-- room's next encounter, PresentationBiomeO.lua:880-940) as `seat`. The
-- vote's carry calls it; the test package's room clear calls it directly to
-- advance a ship room between its waves (lead request). Returns the use task,
-- or nil and why.
function Game:RunVoteUse(seat, id)
  local object, kind = self:VoteTargetCheck(id)
  if not object then return nil, kind end
  if kind ~= "vote" then return nil, "not a vote use (a door)" end
  return self:RunStockUse(seat, object, "vote")
end

-- The useable ship's wheel of this room (the lowest id), or nil.
function Game:ShipWheel()
  local map = rom.game.MapState
  local best
  for id, object in pairs(type(map) == "table" and type(map.ActiveObstacles) == "table" and map.ActiveObstacles or {}) do
    if type(object) == "table" and type(object.Name) == "string" and object.Name:match("^ShipsSteeringWheel")
      and self:VoteTargetCheck(id) and (not best or id < best) then best = id end
  end
  return best
end

-- exit start without a door: the usable offered door with the lowest id.
function Game:ExitDefaultDoor()
  local map = rom.game.MapState
  local ids = {}
  for id in pairs(type(map) == "table" and type(map.OfferedExitDoors) == "table" and map.OfferedExitDoors or {}) do
    if stockId(id) then ids[#ids + 1] = id end
  end
  table.sort(ids)
  local last
  for _, id in ipairs(ids) do
    local door, why = self:ExitDoorCheck(id)
    if door then return id end
    last = why
  end
  return nil, last or "no offered exit door"
end

-- seat: 1..maxPlayers; op: start | confirm | cancel; door: object id (start
-- only, optional); source: door | cli | guest | button. Returns the status
-- (started, joined, confirm, cancel, go, void, timeout) or nil and why.
function Game:ExitVote(seat, op, door, source)
  local ev = self:ExitVoteState()
  local now, tick = exitClock(self), exitTick(self)
  local inst = self:ExitVoteRoom()
  local status, why
  if not inst then
    why = "no loaded room"
  elseif op == "start" then
    if door == nil and not ev.vote then door, why = self:ExitDefaultDoor() end
    if door ~= nil or ev.vote then
      status, why = ExitVote.start(ev, seat, door, inst, self:OnlineSeats(), now, tick, function(id)
        local usable, reason = self:VoteTargetCheck(id)
        return usable ~= nil, reason
      end, config and config.exitVoteSeconds)
    end
  else
    status, why = ExitVote.cast(ev, seat, op, inst, self:OnlineSeats(), now, tick)
  end
  ev.requests = ev.requests or {}
  ev.requests[seat] = { op = op, door = door, source = source or "cli", status = status, why = why, at = now, tick = tick,
    n = ((ev.requests[seat] and ev.requests[seat].n) or 0) + 1 }
  if status then self:CarryExitVote() end
  return status, why
end

-- Timeout (D039 rule 5, D123): gather every online hero onto the connected
-- walkable domain in front of `door` via SeatNavScatter. Walks along A*
-- waypoints with a bounded timeout when invoked in a yieldable coroutine and
-- nearby, otherwise teleports cleanly to the verified connected scatter spot
-- via TeleportAction.run. Returns the readback seat:distance list.
function Game:GatherAtDoor(door, opts)
  opts = type(opts) == "table" and opts or {}
  local g = rom.game
  local seats = self:OnlineSeats()
  local dx, dy = self:location(door.ObjectId)
  local actors = {}
  local seatMeta = {}
  for _, seat in ipairs(seats) do
    local id = self:BindHero(seat)
    if id then
      local sx, sy = self:location(id)
      local idx = #actors + 1
      actors[idx] = {
        id = id,
        seat = seat,
        unitId = id,
        x = finite(sx) and sx or nil,
        y = finite(sy) and sy or nil,
        fixed = false,
      }
      seatMeta[seat] = { id = id, idx = idx, sx = sx, sy = sy }
    else
      seatMeta[seat] = { id = nil }
    end
  end

  local solved, _, domain
  if #actors > 0 then
    solved, _, domain = MpApi.authorityCall(self, "scatter", "solve", door.ObjectId, actors, {
      minSep = MpApi.resolveConfig(self, "seatNavExitGatherMinSepPx", opts.minSep),
      maxRadius = MpApi.resolveConfig(self, "seatNavExitGatherMaxRadiusPx", opts.maxRadius),
    })
  end

  local co, isMain = coroutine.running()
  local allowTeleport = opts.fallbackTeleport ~= false
  local canWalk = (opts.allowWalk == true or (co ~= nil and not isMain))
    and opts.walk ~= false
    and type(g.MoveHeroToRoomPosition) == "function"
    and type(g.SpawnObstacle) == "function"
  local walkMaxDist = MpApi.resolveConfig(self, "seatNavExitGatherWalkMaxDistPx", opts.walkMaxDist)
  local walkTimeout = MpApi.resolveConfig(self, "seatNavExitGatherTimeoutSec", opts.timeout)

  local parts = {}
  for _, seat in ipairs(seats) do
    local meta = seatMeta[seat]
    local id = meta and meta.id
    if id then
      local res = solved and meta.idx and solved[meta.idx]
      local offX = (res and finite(res.dx)) and math.floor(res.dx + 0.5) or 0
      local offY = (res and finite(res.dy)) and math.floor(res.dy + 0.5) or 0
      local tpArgs = { DestinationId = door.ObjectId, OffsetX = offX, OffsetY = offY }

      local walked = false
      if res and res.blocked then
        walked = true -- D136 B2 (R2d): refuse wall teleport when all outside-disk points and anchor are blocked
      elseif canWalk and res and finite(res.x) and finite(res.y) and finite(meta.sx) and finite(meta.sy) then
        local dGoal = math.sqrt((res.x - meta.sx) ^ 2 + (res.y - meta.sy) ^ 2)
        if finite(walkMaxDist) and dGoal <= walkMaxDist then
          walked = MpApi.authorityCall(self, "scatter", "move", seat, res.x, res.y, {
            domain = domain,
            unitId = id,
            timeout = walkTimeout,
            fallbackTeleport = allowTeleport,
            teleportArgs = tpArgs,
            faceTargetId = door.ObjectId,
          })
        end
      end
      if not walked and allowTeleport and type(g.Teleport) == "function" then
        TeleportAction.run(g, id, tpArgs)
        local fx, fy = self:location(id)
        if finite(fx) and finite(fy) and finite(dx) and finite(dy) then
          local ddx, ddy = dx - fx, dy - fy
          if ddx ~= 0 or ddy ~= 0 then
            faceUnitDeg(g, id, math.deg(atan2(-ddy, ddx)) % 360)
          end
        end
      end

      local x, y = self:location(id)
      local distance = (x and dx) and math.sqrt((x - dx) ^ 2 + (y - dy) ^ 2) or nil
      parts[#parts + 1] = seat .. ":" .. (distance and ("%.1f"):format(distance) or "unknown")
    else
      parts[#parts + 1] = seat .. ":nohero"
    end
  end
  return #parts > 0 and table.concat(parts, ",") or "none"
end

-- Carries out a go/timeout decision once: the stock AttemptUseDoor (the full
-- stock path: HealthCost, presentation, ReturnToPreviousRoom, OnUseSetRunData,
-- then LeaveRoom; RoomLogic.lua 749-874) in a stock thread, as the engine's
-- use event would have run it.
function Game:CarryExitVote()
  local ev = self.exitVote
  local vote = ev and ExitVote.take(ev)
  if not vote then return end
  local g = rom.game
  local door, kind = self:VoteTargetCheck(vote.door)
  local now, tick = exitClock(self), exitTick(self)
  if not door then return ExitVote.executed(ev, vote, false, kind, now, tick) end
  if kind == "vote" then
    if vote.result == "timeout" then vote.teleport = self:GatherAtDoor(door) end
    -- Another cross-room use (D061-1): its retail use as the initiator.
    local task, reason = self:RunVoteUse(vote.initiator, vote.door)
    ExitVote.executed(ev, vote, task ~= nil, reason, now, tick)
    return
  end
  -- The retail door use under every hook (the vote is decided).
  local original = Hooks.original(self:Hooks(), g, "AttemptUseDoor")
  if type(g.thread) ~= "function" or type(original) ~= "function" then
    return ExitVote.executed(ev, vote, false, "stock thread or AttemptUseDoor unavailable", now, tick)
  end
  local canWalkGather = type(g.MoveHeroToRoomPosition) == "function" and type(g.SpawnObstacle) == "function"
  if vote.result == "timeout" and not canWalkGather then
    vote.teleport = self:GatherAtDoor(door, { fallbackTeleport = true })
  end
  g.thread(function()
    if vote.result == "timeout" and canWalkGather then
      local locked = type(self.SeatBlockGameplay) == "function"
        and self:SeatBlockGameplay("all", "LeaveRoom", "room_barrier") == true
      local okGather, gatherRes = pcall(self.GatherAtDoor, self, door, { allowWalk = true, fallbackTeleport = true })
      if locked and type(self.SeatUnblockGameplay) == "function" then
        self:SeatUnblockGameplay("all", "LeaveRoom")
      end
      if okGather then vote.teleport = gatherRes end
    end
    original(door, {})
  end)
  ExitVote.executed(ev, vote, true, nil, now, tick)
  if rom.log then rom.log.info("[H2T-exit] " .. table.concat(ExitVote.lines(ev, now, Session.capacity(self.session)), " | ")) end
end

-- Once per update (Game:Step).
function Game:UpdateExitVote()
  local ev = self.exitVote
  if not ev then return end
  local inst, _, name = self:ExitVoteRoom()
  local now, tick = exitClock(self), exitTick(self)
  ExitVote.arrived(ev, inst, name, now, tick)
  -- While a map loads there is no room: a running vote waits for the next one.
  if inst then ExitVote.update(ev, inst, self:OnlineSeats(), now, tick) end
  self:CarryExitVote()
end

-- snap2 room.exit (hack/world_view.lua) with the door's stock preview.
function Game:ExitVoteView(inst, maxPlayers)
  local ev = self.exitVote
  if not ev then return nil end
  local vote = ev.vote or ev.last
  if vote and not vote.preview then
    local map = rom.game.MapState
    local door = type(map) == "table" and type(map.OfferedExitDoors) == "table" and map.OfferedExitDoors[vote.door]
    local room = type(door) == "table" and door.Room
    if type(room) == "table" then
      local reward = room.ForceLootName or room.ChosenRewardType
      vote.preview = { to = Messages.validResourceName(room.Name) and room.Name or nil,
        reward = Messages.validResourceName(reward) and reward or nil }
    end
  end
  return ExitVote.view(ev, inst, exitClock(self), maxPlayers, vote and vote.preview)
end

-- The authority window's prompt (client/exit_prompt.lua), display only: the
-- dedicated server sits nobody (D049), so it has no seat to vote as; seats
-- vote from their own windows, the CLI or a door use.
function Game:UpdateExitPrompt()
  if not self.roomSyncClock then return end
  local now = exitClock(self)
  -- D078: under authorityPresentation = false, keep the authority window free
  -- of player-facing HUD prompts (guests render their own exit prompt).
  if config ~= nil and config.authorityPresentation == false then
    if self.exitPrompt then
      ExitPrompt.update(self.exitPrompt, rom.game, nil, nil, now, now, {})
    end
    return
  end
  local inst = self:ExitVoteRoom()
  local exit = inst and self:ExitVoteView(inst, Session.capacity(self.session))
  local names = {}
  for seat, slot in pairs(self.session.slots) do names[seat] = slot.name end
  self.exitPrompt = self.exitPrompt or ExitPrompt.new()
  ExitPrompt.update(self.exitPrompt, rom.game, exit or nil, nil, now, now, names)
end

function Game:ExitVoteLines()
  local lines = ExitVote.lines(self.exitVote, exitClock(self), Session.capacity(self.session))
  local requests = self.exitVote and self.exitVote.requests or {}
  local seats = {}
  for seat in pairs(requests) do seats[#seats + 1] = seat end
  table.sort(seats)
  for _, seat in ipairs(seats) do
    local r = requests[seat]
    lines[#lines + 1] = ("exitRequest seat=%d n=%d op=%s door=%s source=%s status=%s why=%s tick=%s at=%.3f"):format(
      seat, r.n, r.op, tostring(r.door or "none"), r.source, tostring(r.status or "rejected"),
      r.why and (tostring(r.why):gsub("%s", "_")) or "none", tostring(r.tick), r.at)
  end
  lines[#lines + 1] = ("exitDoorHook installed=%s doorUses=%d"):format(
    tostring(Hooks.has(self:Hooks(), "AttemptUseDoor", "exitVote")), self.exitDoorUses or 0)
  ExitPrompt.lines(self.exitPrompt, rom.game, lines)
  return lines
end

-- Console: exit start <seat> [door] | exit confirm|cancel <seat> | exit status [req=<token>].
-- Any seat (D049: no seat is special); a seat's own client sends the same
-- request as an exitVote message. Both paths reach Game:ExitVote.
function Game:ExitVoteCommand(words)
  local req = words[#words] and words[#words]:match("^req=([%w_%-]+)$")
  local n = req and #words - 1 or #words
  local tail = req and (" req=" .. req) or ""
  local verb = words[2]
  local function reply(head)
    local out = { head .. tail }
    for _, line in ipairs(self:ExitVoteLines()) do out[#out + 1] = "  " .. line end
    return table.concat(out, "\n")
  end
  if verb == "status" and n == 2 then return reply("OK exit status") end
  local seat = tonumber((words[3] or ""):match("^[1-9]%d*$") or "")
  local door = n == 4 and tonumber((words[4] or ""):match("^[1-9]%d*$") or "") or nil
  local usage = "ERR usage: exit start <seat> [door] | exit confirm <seat> | exit cancel <seat> | exit status" .. tail
  if not seat or not Messages.EXIT_OPS[verb] or (verb == "start" and n ~= 3 and n ~= 4) or (verb ~= "start" and n ~= 3)
    or (n == 4 and not door) then return usage end
  if not (self.session and self.session.slots[seat]) then
    return "ERR exit " .. verb .. " seat=" .. seat .. " is not in the roster" .. tail
  end
  local status, why = MpApi.authorityCall(self, "exitVote", verb, seat, door, "cli")
  local request = "exit " .. verb .. " seat=" .. seat .. (door and (" door=" .. door) or "")
  if not status then return reply("ERR " .. request .. " " .. tostring(why)) end
  return reply("OK " .. request .. " status=" .. status)
end

-- A retail door use (registry owner "exitVote"; ObstacleData.lua:251-254
-- OnUseEvents { FunctionName = "AttemptUseDoor" } and the RoomData
-- OnUsedFunctionName entries reach the global by name, EventLogic.lua
-- CallFunctionName 62-73). The seat is the user's (the OnUsed subject, also
-- the running task's hero). Without a player server, for a door the stock
-- function refuses (or that starts an encounter), or with no seat behind the
-- use, the stock function runs as is. Otherwise it starts or joins the vote.
function Game:InterceptDoorUse(original, door, args, user, ...)
  if not self.roomSyncClock or type(door) ~= "table" or not stockId(door.ObjectId)
    or not self:ExitDoorCheck(door.ObjectId) then
    return original(door, args, user, ...)
  end
  local seat = self:SeatOfHero(user) or self:SeatOfHero(SeatContext.taskHero(rom.game))
  if not seat then return original(door, args, user, ...) end
  self.exitDoorUses = (self.exitDoorUses or 0) + 1
  local status, why = MpApi.authorityCall(self, "exitVote", "start", seat, door.ObjectId, "door")
  if not status and rom.log then rom.log.info("[H2T-exit] seat " .. seat .. " door use: " .. tostring(why)) end
end


return Part
