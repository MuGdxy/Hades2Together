-- Room-entry barrier (D036), authority side. Pure state; no game calls.
--
-- The stock StartRoom of a new room is held (hack/game.lua, HoldRoomStart)
-- right before SetupPreActivatedEnemies: the map and the heroes exist, no
-- map-placed unit is activated and no encounter has started. While it holds,
-- the player server keeps stepping and sending snap2 with room.sync="waiting"
-- and room.wait = the seats still loading. Each guest that declared view = 2
-- sends { t = "roomReady", inst } once it has loaded that room instance and
-- aligned to it. The hold ends when every required seat is ready, or after
-- the timeout, or when the player server closed (a signal: RoomSync.closed).
-- D079: a server that stalls (the authority loading, a loaded machine) does
-- not release it; only no server step at all for idleSeconds does (a guard,
-- config.roomSyncIdleSeconds, reason "server idle").
--
-- Required seats are computed on every server step: player connections that
-- own their seat and declared view = 2. Offline seats, watch connections and
-- view-less clients never block. A guest that joins a running room changes
-- nothing (the barrier only opens when a new room starts).

local RoomSync = { TIMEOUT = 30, IDLE = 30 }

function RoomSync.new()
  return { phase = "running", ready = {}, wait = {}, missing = {}, holds = 0 }
end

local function seconds(value, default)
  if type(value) == "number" and value == value and value > 0 and value < math.huge then return value end
  return default
end

function RoomSync.timeout(value) return seconds(value, RoomSync.TIMEOUT) end
function RoomSync.idle(value) return seconds(value, RoomSync.IDLE) end

-- The held coroutine calls this once. inst becomes known on the first server
-- step that reads the held room (RoomSync.update).
function RoomSync.hold(sync, room, now, tick, timeout, idle)
  sync.phase, sync.room, sync.inst, sync.name = "waiting", room, nil, room and room.Name
  sync.ready, sync.wait, sync.missing = {}, {}, {}
  sync.startedAt, sync.startedTick = now, tick
  sync.releasedAt, sync.releasedTick, sync.decidedAt = nil, nil, nil
  sync.release, sync.timedOut, sync.reason = nil, false, nil
  sync.required, sync.awaited, sync.appeared = {}, {}, {}
  sync.timeoutSeconds = RoomSync.timeout(timeout)
  sync.idleSeconds = RoomSync.idle(idle)
  sync.holds = (sync.holds or 0) + 1
end

local function decide(sync, reason, now)
  if sync.release then return end
  sync.release, sync.reason, sync.decidedAt = true, reason, now
  sync.awaited = { table.unpack(sync.required or {}) }
  if reason == "timeout" then
    sync.timedOut = true
    sync.missing = { table.unpack(sync.wait) }
  end
end

-- One server step. inst: the room instance id of the held room once the
-- authority reads it (nil before). required: sorted seat list.
-- present: set of seats whose hero is in this step's snapshot. After a
-- release the first appearance of each awaited seat is recorded (appeared).
function RoomSync.update(sync, inst, required, now, tick, present)
  sync.seen, sync.tick = now, tick
  if sync.phase ~= "waiting" then
    for _, seat in ipairs(sync.awaited or {}) do
      if present and present[seat] and not sync.appeared[seat] then sync.appeared[seat] = now end
    end
    return
  end
  sync.required = required
  if inst and not sync.inst then sync.inst = inst end
  local wait = {}
  for _, seat in ipairs(required) do
    if not sync.ready[seat] then wait[#wait + 1] = seat end
  end
  sync.wait = wait
  if #wait == 0 then return decide(sync, #required == 0 and "no guests" or "ready", now) end
  if now - sync.startedAt >= sync.timeoutSeconds then return decide(sync, "timeout", now) end
end

-- A roomReady from seat. Returns true when it counted, else false and why.
function RoomSync.ready(sync, seat, inst, now)
  if sync.phase ~= "waiting" then return false, "running" end
  if not sync.inst then return false, "instance unknown" end
  if inst ~= sync.inst then return false, "stale instance" end
  if sync.ready[seat] then return false, "duplicate" end
  sync.ready[seat] = now
  return true
end

-- The player server closed (Server:close): the hold ends at once.
function RoomSync.closed(sync, now)
  if sync.phase == "waiting" then decide(sync, "server closed", now) end
end

-- Polled by the held coroutine. Also ends the hold on its own if no server
-- step came for idleSeconds (guard) or the server never reported the timeout.
function RoomSync.holding(sync, now)
  if sync.phase ~= "waiting" then return false end
  if sync.release then return false end
  if not sync.seen or now - sync.seen > (sync.idleSeconds or RoomSync.IDLE) then
    decide(sync, "server idle", now)
    return false
  end
  if now - sync.startedAt >= sync.timeoutSeconds then
    decide(sync, "timeout", now)
    return false
  end
  return true
end

-- The held coroutine resumed and runs the rest of StartRoom.
function RoomSync.released(sync, now, tick)
  if sync.phase ~= "waiting" then return end
  if not sync.release then decide(sync, "aborted", now) end
  sync.phase, sync.releasedAt, sync.releasedTick, sync.room = "running", now, tick, nil
  sync.wait = {}
end

-- The held room is no longer the current room (another load killed its coroutine).
function RoomSync.abandon(sync, now, tick)
  if sync.phase ~= "waiting" then return end
  decide(sync, "abandoned", now)
  RoomSync.released(sync, now, tick)
end

-- snap2 room fields for room instance inst.
function RoomSync.view(sync, inst)
  if sync and sync.phase == "waiting" and (sync.inst == nil or sync.inst == inst) then
    return "waiting", { table.unpack(sync.wait) }
  end
  return "running", {}
end

local function seats(map)
  local list = {}
  for seat in pairs(map) do list[#list + 1] = seat end
  table.sort(list)
  return list
end

local function stamp(value)
  return value and ("%.3f"):format(value) or "none"
end

local function list(values)
  local out = {}
  for _, value in ipairs(values) do out[#out + 1] = tostring(value) end
  return #out > 0 and table.concat(out, ",") or "none"
end

-- One status line, e.g.
-- roomSync phase=waiting inst=7 room=F_Combat01 ready=none wait=2 startedAt=... releasedAt=none timedOut=false ...
function RoomSync.line(sync)
  if not sync or not sync.startedAt then return "roomSync phase=running inst=none holds=0" end
  local ready = {}
  for _, seat in ipairs(seats(sync.ready)) do ready[#ready + 1] = seat .. "@" .. stamp(sync.ready[seat]) end
  local appeared = {}
  for _, seat in ipairs(seats(sync.appeared or {})) do appeared[#appeared + 1] = seat .. "@" .. stamp(sync.appeared[seat]) end
  return ("roomSync phase=%s inst=%s room=%s ready=%s wait=%s startedAt=%s startedTick=%s decidedAt=%s releasedAt=%s releasedTick=%s timedOut=%s missing=%s reason=%s timeout=%s idle=%s holds=%d appeared=%s"):format(
    sync.phase, tostring(sync.inst or "none"), tostring(sync.name or "none"),
    #ready > 0 and table.concat(ready, ",") or "none", list(sync.wait),
    stamp(sync.startedAt), tostring(sync.startedTick or "none"), stamp(sync.decidedAt),
    stamp(sync.releasedAt), tostring(sync.releasedTick or "none"), tostring(sync.timedOut == true),
    list(sync.missing), (tostring(sync.reason or "none"):gsub("%s", "_")), tostring(sync.timeoutSeconds), tostring(sync.idleSeconds or RoomSync.IDLE), sync.holds or 0,
    #appeared > 0 and table.concat(appeared, ",") or "none")
end

return RoomSync
