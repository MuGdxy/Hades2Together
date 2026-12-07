-- Cutscene / presentation global synchronization barrier (D093 + D093 addendum),
-- authority side. Pure state machine; zero game or socket dependencies.
-- Backed by multiplayer/barrier.lua (B11).

local Barrier = import("multiplayer/barrier.lua")

local Cutscene = {
  STATE_SCHEMA = 1, -- resident state schema (src/reload.lua)
  TIMEOUT = 60,
}

local VALID_REPORT = {
  done = "done",
  skipped = "skipped",
  skip = "skipped",
}

local LABELS = {
  empty = "all_done",
  ready = "all_done",
  timeout = "timeout",
}

local function bump(st, key)
  st.counts = st.counts or {}
  st.counts[key] = (st.counts[key] or 0) + 1
end

local function release(st, reason, now)
  if not st.active then return false end
  if st.barrier and st.barrier.active then
    Barrier.finish(st.barrier, reason, now, reason == "timeout")
  end
  st.missing = reason == "timeout" and (st.barrier and { table.unpack(st.barrier.missing) } or Cutscene.pending(st)) or {}
  st.active = false
  st.releasedAt = now
  st.reason = reason
  bump(st, reason)
  return true
end

local function copyCue(cue)
  if type(cue) ~= "table" then return nil end
  local out = {}
  for k, v in pairs(cue) do out[k] = v end
  return out
end

function Cutscene.new()
  return {
    active = false,
    serial = 0,
    id = nil,
    kind = nil,
    inst = nil,
    cue = nil,
    states = {},
    online = {},
    startedAt = nil,
    releasedAt = nil,
    timeout = Cutscene.TIMEOUT,
    reason = nil,
    missing = {},
    holds = 0,
    counts = {},
  }
end

function Cutscene.timeout(value)
  return Barrier.validSeconds(value, Cutscene.TIMEOUT)
end

-- Starts a new cutscene barrier for `onlineSeats`. Returns id, active, reason.
-- If no online seat is present, completes immediately with reason "no_guests".
function Cutscene.start(st, kind, onlineSeats, now, timeout, inst, cue)
  if st.active then
    release(st, "replaced", now)
  end
  st.serial = (st.serial or 0) + 1
  st.holds = (st.holds or 0) + 1
  local t = now or 0
  local dur = Cutscene.timeout(timeout)
  local b = Barrier.new({
    participants = onlineSeats,
    now = t,
    timeout = dur,
    pruneOnly = true,
    pendingLabel = "watching",
  })
  st.barrier = b
  st.id = st.serial
  st.kind = type(kind) == "string" and kind ~= "" and kind or "StoryCutscene"
  st.inst = inst
  st.cue = copyCue(cue)
  st.online = b.participants
  st.states = b.states
  st.startedAt = t
  st.releasedAt = nil
  st.timeout = dur
  st.reason = nil
  st.missing = {}
  bump(st, "started")
  if #b.participants == 0 then
    Barrier.finish(b, "no_guests", t, false)
    st.active = false
    st.releasedAt = t
    st.reason = "no_guests"
    bump(st, "no_guests")
    return st.id, false, "no_guests"
  end
  st.active = true
  return st.id, true, nil
end

-- Returns sorted list of online seats still in "watching".
function Cutscene.pending(st)
  if not st or not st.barrier then return {} end
  return Barrier.pending(st.barrier)
end

-- Records a seat's completion ("done") or skip ("skipped" / "skip").
-- Idempotent: repeated reports from a seat already finished are ignored.
-- Returns ok, status ("done" | "skipped" | "already" | "all_done") or false, why.
function Cutscene.report(st, seat, state, now)
  if not st or not st.active then
    if st then bump(st, "rejected") end
    return false, "inactive"
  end
  local mapped = VALID_REPORT[state]
  if not mapped then
    bump(st, "rejected")
    return false, "invalid state"
  end
  local cur = st.states and st.states[seat]
  if cur == nil then
    bump(st, "rejected")
    return false, "unknown seat"
  end
  if cur ~= "watching" then
    return true, "already"
  end
  Barrier.mark(st.barrier, seat, mapped, now or 0)
  bump(st, mapped)
  if #Barrier.pending(st.barrier) == 0 then
    release(st, "all_done", now or 0)
    return true, "all_done"
  end
  return true, mapped
end

-- Syncs participating online seats (D080 offline exemption): offline seats are
-- removed from the waiting set; if every remaining online seat is done/skipped
-- (or none remain), releases immediately with reason = "all_done".
function Cutscene.syncOnline(st, onlineSeats, now)
  if not st or not st.active then return false, nil end
  st.online = Barrier.syncParticipants(st.barrier, onlineSeats)
  if #Barrier.pending(st.barrier) == 0 then
    release(st, "all_done", now or 0)
    return true, "all_done"
  end
  return false, nil
end

-- Checks timeout guard (D079) and empty-pending release.
-- Returns released (bool), reason (string | nil).
function Cutscene.step(st, now)
  if not st or not st.active then return false, nil end
  now = now or 0
  local done, reason = Barrier.check(st.barrier, now, LABELS)
  if done then
    release(st, reason, now)
    return true, reason
  end
  return false, nil
end

-- Ends an active barrier due to room change or server shutdown.
function Cutscene.abandon(st, reason, now)
  if not st or not st.active then return false end
  return release(st, reason or "abandoned", now or 0)
end

-- Compact snap2 room.cut wire structure, or nil when inactive / other room inst.
function Cutscene.wire(st, now, inst)
  if not st or not st.active then return nil end
  if inst ~= nil and st.inst ~= nil and st.inst ~= inst then return nil end
  local states = {}
  local count = 0
  for _, seat in ipairs(st.online or {}) do
    local s = st.states and st.states[seat]
    if s then
      states[seat] = s
      count = count + 1
    end
  end
  if count == 0 then return nil end
  local wire = {
    id = st.id,
    kind = st.kind,
    states = states,
    left = Barrier.remaining(st.barrier, now or st.startedAt or 0, true),
  }
  if st.cue then wire.cue = copyCue(st.cue) end
  return wire
end

local function joinSeats(list)
  if not list or #list == 0 then return "none" end
  local parts = {}
  for _, v in ipairs(list) do parts[#parts + 1] = tostring(v) end
  return table.concat(parts, ",")
end

local function formatCue(cue)
  if type(cue) ~= "table" or type(cue.op) ~= "string" then return "none" end
  local parts = { cue.op }
  if type(cue.tbl) == "string" then parts[#parts + 1] = cue.tbl end
  if type(cue.key) == "string" then parts[#parts + 1] = cue.key
  elseif type(cue.idx) == "number" then parts[#parts + 1] = tostring(cue.idx)
  elseif type(cue.biomeStart) == "string" and type(cue.biomeEnd) == "string" then
    parts[#parts + 1] = cue.biomeStart .. "_" .. cue.biomeEnd
  end
  return table.concat(parts, ":"):gsub("%s", "_")
end

-- Structured status line for authority status.txt.
function Cutscene.line(st)
  if not st then
    return "cutsceneBarrier active=false id=none kind=none watching=none done=none skipped=none missing=none reason=none holds=0 cue=none"
  end
  local watching, done, skipped = {}, {}, {}
  local seats = {}
  for seat in pairs(st.states or {}) do seats[#seats + 1] = seat end
  table.sort(seats)
  for _, seat in ipairs(seats) do
    local s = st.states[seat]
    if s == "watching" then watching[#watching + 1] = seat
    elseif s == "done" then done[#done + 1] = seat
    elseif s == "skipped" then skipped[#skipped + 1] = seat end
  end
  return ("cutsceneBarrier active=%s id=%s kind=%s watching=%s done=%s skipped=%s missing=%s reason=%s holds=%d cue=%s"):format(
    tostring(st.active == true),
    tostring(st.id or "none"),
    tostring(st.kind or "none"):gsub("%s", "_"),
    joinSeats(watching),
    joinSeats(done),
    joinSeats(skipped),
    joinSeats(st.missing),
    tostring(st.reason or "none"):gsub("%s", "_"),
    st.holds or 0,
    formatCue(st.cue))
end

return Cutscene
