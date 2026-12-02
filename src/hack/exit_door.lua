-- Cross-room exit vote (D039) on the authority: the vote state, the door
-- checks, carrying out a decision with the stock door use and the authority
-- window's prompt. Part of the Game class (hack/game.lua).

local Messages = import("protocol/messages.lua")
local Session = import("protocol/session.lua")
local ExitVote = import("authority/exit_vote.lua")
local ExitPrompt = import("client/exit_prompt.lua")
local Util = import("hack/game_util.lua")
local stockId = Util.stockId
local roomInstance = Util.roomInstance

local Part = { methods = {} }
local Game = Part.methods

-- Cross-room exit vote (D039, authority/exit_vote.lua). State lives on this
-- persistent instance. Game:ExitVote is the one authority entry: the host's
-- stock door use (InterceptDoorUse), the control queue (exit ... CLI, control
-- page, the host's prompt buttons) and the guests' exitVote messages
-- (authority/server.lua) all call it.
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

-- D022: online = seats whose connection is up (the host seat always is).
function Game:ExitVoteOnline()
  local seats = {}
  for seat, slot in pairs(self.session and self.session.slots or {}) do
    if slot.connected then seats[#seats + 1] = seat end
  end
  table.sort(seats)
  return seats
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
      status, why = ExitVote.start(ev, seat, door, inst, self:ExitVoteOnline(), now, tick, function(id)
        local usable, reason = self:ExitDoorCheck(id)
        return usable ~= nil, reason
      end, config and config.exitVoteSeconds)
    end
  else
    status, why = ExitVote.cast(ev, seat, op, inst, self:ExitVoteOnline(), now, tick)
  end
  ev.requests = ev.requests or {}
  ev.requests[seat] = { op = op, door = door, source = source or "cli", status = status, why = why, at = now, tick = tick,
    n = ((ev.requests[seat] and ev.requests[seat].n) or 0) + 1 }
  if status then self:CarryExitVote() end
  return status, why
end

-- Timeout (D039 rule 5): every online hero to the door, side by side in front
-- of it (stock Teleport with DestinationId and offsets). Returns the readback
-- seat:distance list (distance from the door right after the teleport).
function Game:GatherAtDoor(door)
  local g = rom.game
  local seats = self:ExitVoteOnline()
  local dx, dy = self:location(door.ObjectId)
  local parts = {}
  for index, seat in ipairs(seats) do
    local id = self:BindHero(seat)
    if id and type(g.Teleport) == "function" then
      pcall(g.Teleport, { Id = id, DestinationId = door.ObjectId,
        OffsetX = (index - (#seats + 1) / 2) * 90, OffsetY = 140 })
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
  local door, why = self:ExitDoorCheck(vote.door)
  local now, tick = exitClock(self), exitTick(self)
  if not door then return ExitVote.executed(ev, vote, false, why, now, tick) end
  if vote.result == "timeout" then vote.teleport = self:GatherAtDoor(door) end
  local original = self.exitDoorOriginal or g.AttemptUseDoor
  if type(g.thread) ~= "function" or type(original) ~= "function" then
    return ExitVote.executed(ev, vote, false, "stock thread or AttemptUseDoor unavailable", now, tick)
  end
  g.thread(original, door, {})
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
  if inst then ExitVote.update(ev, inst, self:ExitVoteOnline(), now, tick) end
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

-- The authority window's own prompt (client/exit_prompt.lua); only with a
-- player server (without one the stock door use is unchanged).
function Game:UpdateExitPrompt()
  if not self.roomSyncClock then return end
  local inst = self:ExitVoteRoom()
  local exit = inst and self:ExitVoteView(inst, Session.capacity(self.session))
  local names = {}
  for seat, slot in pairs(self.session.slots) do names[seat] = slot.name end
  self.exitPrompt = self.exitPrompt or ExitPrompt.new()
  local now = exitClock(self)
  ExitPrompt.update(self.exitPrompt, rom.game, exit or nil, self.hostSeat, now, now, names)
end

-- The host's prompt buttons (reload.lua ImGui) call this: the same function as the CLI.
function Game:DrawExitPrompt(ui)
  if not self.exitPrompt then return end
  ExitPrompt.draw(self.exitPrompt, ui, function(op) return self:ExitVote(self.hostSeat, op, nil, "button") end)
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
  lines[#lines + 1] = ("exitDoorHook installed=%s hostDoorUses=%d"):format(tostring(self.exitDoorHook == true),
    self.exitDoorUses or 0)
  ExitPrompt.lines(self.exitPrompt, rom.game, lines)
  return lines
end

-- Console: exit start <seat> [door] | exit confirm|cancel <seat> | exit status [req=<token>].
-- Only the host seat goes through the control queue; a guest seat votes from
-- its own client (exitVote message). Both paths reach Game:ExitVote.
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
  if seat ~= self.hostSeat then
    return "ERR exit " .. verb .. " seat=" .. seat .. " is a guest seat: it votes from its own client" .. tail
  end
  local status, why = self:ExitVote(seat, verb, door, "cli")
  local request = "exit " .. verb .. " seat=" .. seat .. (door and (" door=" .. door) or "")
  if not status then return reply("ERR " .. request .. " " .. tostring(why)) end
  return reply("OK " .. request .. " status=" .. status)
end

function Game:InstallExitVote()
  local g = rom.game
  if self.exitDoorHook or not self.session or not Session.isAuthority(self.session) then return end
  local original = g.AttemptUseDoor
  if type(original) ~= "function" then return end
  self.exitDoorHook, self.exitDoorOriginal = true, original
  -- ObstacleData.lua:251-254 OnUseEvents { FunctionName = "AttemptUseDoor" } and
  -- the RoomData OnUsedFunctionName entries reach the global by name
  -- (EventLogic.lua CallFunctionName 62-73), so the wrapper sees every stock door use.
  g.AttemptUseDoor = function(door, args, ...) return self:InterceptDoorUse(original, door, args, ...) end
end

-- The host's stock door use. Without a player server, or for a door the stock
-- function refuses (or that starts an encounter), the stock function runs as
-- is (its own CannotUseDoorPresentation). Otherwise it starts or joins the vote.
function Game:InterceptDoorUse(original, door, args, ...)
  if not self.roomSyncClock or type(door) ~= "table" or not stockId(door.ObjectId)
    or not self:ExitDoorCheck(door.ObjectId) then
    return original(door, args, ...)
  end
  self.exitDoorUses = (self.exitDoorUses or 0) + 1
  local status, why = self:ExitVote(self.hostSeat, "start", door.ObjectId, "door")
  if not status and rom.log then rom.log.info("[H2T-exit] host door use: " .. tostring(why)) end
end


return Part
