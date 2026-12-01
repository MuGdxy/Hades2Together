-- Guest view v2: presents the authority's snap2/ev2 stream with puppets.
--
-- Remote entities are interpolated on the authority clock `time`; the render
-- time trails the newest snapshot by View.DELAY_PERIODS snapshot periods.
-- ev2 records play when the render timeline reaches their tick. The local
-- stock hero stays the seat's own character (no prediction yet); the distance
-- between it and the authority position of this seat is recorded.
-- Message fields: docs/research/guest-render.md §9 (lead review: ack and hud
-- are arrays of length maxPlayers, an empty seat has ack=0 and hud=false).

local Puppet = import("hack/puppet.lua")

local View = { VERSION = 2, DELAY_PERIODS = 2, DEFAULT_PERIOD = 0.05, KEEP = 40, MAX_EVENTS = 512 }

local CLASSES = { hero = true, unit = true, obj = true, proj = true }

local function finite(value)
  return type(value) == "number" and value == value and math.abs(value) < math.huge
end

local function integer(value, min, max)
  return finite(value) and value % 1 == 0 and value >= min and (not max or value <= max)
end

local function name(value)
  return type(value) == "string" and #value > 0 and #value <= 128 and value:match("^[%w_]+$") ~= nil
end

local function key(value)
  return type(value) == "string" and #value > 0 and #value <= 40 and value:match("^[%w_:]+$") ~= nil
end

local function array(value, length)
  if type(value) ~= "table" then return false end
  local count = 0
  for index in pairs(value) do
    if not integer(index, 1, length) then return false end
    count = count + 1
  end
  return count == #value and (length == nil or count == length)
end

local function optional(value, check, ...)
  return value == nil or check(value, ...)
end

local function boolean(value) return type(value) == "boolean" end

local function validEntity(ent, capacity)
  if type(ent) ~= "table" or not key(ent.k) or not CLASSES[ent.c] then return false end
  if not optional(ent.id, integer, 1) or not optional(ent.n, name) then return false end
  for _, field in ipairs({ "x", "y", "a", "vx", "vy", "hp", "mhp", "vis", "sc" }) do
    if not optional(ent[field], finite) then return false end
  end
  if not optional(ent.al, boolean) or not optional(ent.s, integer, 1, capacity) then return false end
  if not optional(ent.st, name) then return false end
  if ent.c == "hero" or ent.c == "unit" then
    return name(ent.n) and finite(ent.x) and finite(ent.y)
  end
  return ent.c ~= "obj" or ent.id ~= nil or (name(ent.n) and finite(ent.x) and finite(ent.y))
end

function View.validSnap2(msg, capacity)
  if type(msg) ~= "table" or msg.t ~= "snap2" or msg.v ~= View.VERSION then return false end
  if not integer(msg.tick, 0, 9007199254740991) or not finite(msg.time) then return false end
  local room = msg.room
  if type(room) ~= "table" or not name(room.name) or not integer(room.inst, 0)
    or not optional(room.exits, boolean) or not optional(room.combat, boolean) then return false end
  if not array(msg.ack, capacity) or not array(msg.hud, capacity) then return false end
  for seat = 1, capacity do
    if not integer(msg.ack[seat], 0) then return false end
    local hud = msg.hud[seat]
    if hud ~= false then
      if type(hud) ~= "table" then return false end
      for _, field in ipairs({ "hp", "mhp", "mp", "mmp" }) do
        if not optional(hud[field], finite) then return false end
      end
    end
  end
  if not array(msg.ents) or #msg.ents > 1024 then return false end
  local seen = {}
  for _, ent in ipairs(msg.ents) do
    if not validEntity(ent, capacity) or seen[ent.k] then return false end
    seen[ent.k] = true
  end
  return true
end

local EVENTS = {
  anim = function(ev) return key(ev.e) and name(ev.clip) and optional(ev.sp, finite) end,
  fx = function(ev)
    return name(ev.name) and optional(ev.g, name) and (key(ev.e) or finite(ev.x) and finite(ev.y))
  end,
  proj = function(ev)
    return key(ev.p) and name(ev.n) and optional(ev.o, key) and finite(ev.x) and finite(ev.y)
      and optional(ev.a, finite) and optional(ev.spd, finite) and optional(ev.rng, finite) and optional(ev.g, name)
  end,
  pend = function(ev) return key(ev.p) end,
  dmg = function(ev) return key(ev.e) and finite(ev.amt) and optional(ev.crit, boolean) end,
  ui = function(ev, capacity) return integer(ev.s, 1, capacity) and name(ev.kind) end,
}

function View.validEv2(msg, capacity)
  if type(msg) ~= "table" or msg.t ~= "ev2" or msg.v ~= View.VERSION then return false end
  if not integer(msg.tick, 0, 9007199254740991) or not array(msg.list) or #msg.list > 256 then return false end
  for _, ev in ipairs(msg.list) do
    if type(ev) ~= "table" or type(ev.k) ~= "string" then return false end
    local check = EVENTS[ev.k]
    -- Unknown kinds are skipped, so a newer authority can add them.
    if check and not check(ev, capacity) then return false end
  end
  return true
end

function View.new()
  return { snaps = {}, events = {}, puppets = Puppet.new(), received = 0, played = 0,
    eventCounts = {}, deviation = { samples = 0 }, ui = {} }
end

-- Drops the buffered stream (a reconnect); puppets stay until the next room.
function View.reset(view)
  view.snaps, view.events, view.offset, view.lastTime, view.alignedInst = {}, {}, nil, nil, nil
end

local function index(snap)
  local byKey = {}
  for _, ent in ipairs(snap.ents) do byKey[ent.k] = ent end
  snap.byKey = byKey
  return snap
end

-- Accepts a validated snap2. Returns nil for a stale one.
function View.snapshot(view, msg, now)
  local snaps = view.snaps
  local newest = snaps[#snaps]
  if newest and msg.tick <= newest.tick then return nil end
  if newest and msg.time < newest.time then View.reset(view); snaps = view.snaps; newest = nil end
  snaps[#snaps + 1] = index(msg)
  if #snaps > View.KEEP then table.remove(snaps, 1) end
  view.received = view.received + 1
  -- The least delayed snapshot defines the local -> authority clock offset.
  local offset = msg.time - now
  if not view.offset or offset > view.offset then view.offset = offset end
  return true
end

function View.events(view, msg)
  local queue = view.events
  for _, ev in ipairs(msg.list) do
    if #queue >= View.MAX_EVENTS then table.remove(queue, 1) end
    queue[#queue + 1] = { tick = msg.tick, ev = ev }
  end
  return true
end

-- Median spacing of the buffered snapshots.
function View.period(view)
  local snaps, gaps = view.snaps, {}
  for i = 2, #snaps do gaps[#gaps + 1] = snaps[i].time - snaps[i - 1].time end
  if #gaps == 0 then return View.DEFAULT_PERIOD end
  table.sort(gaps)
  return gaps[math.floor((#gaps + 1) / 2)]
end

function View.renderTime(view, now)
  if not view.offset then return nil end
  return now + view.offset - View.DELAY_PERIODS * View.period(view)
end

-- The snapshot pair around time t: a.time <= t <= b.time, or the newest one.
function View.bracket(view, t)
  local snaps = view.snaps
  if #snaps == 0 or t < snaps[1].time then return nil end
  for i = #snaps, 1, -1 do
    local a = snaps[i]
    if a.time <= t then
      local b = snaps[i + 1]
      if not b then return a, a, 0 end
      local span = b.time - a.time
      return a, b, span > 0 and (t - a.time) / span or 0
    end
  end
end

local function lerpAngle(a, b, f)
  local delta = (b - a + 180) % 360 - 180
  return (a + delta * f) % 360
end

-- Interpolated position of entity k at the bracket (a, b, f).
function View.sample(a, b, f, k)
  local from, to = a.byKey[k], b.byKey[k]
  if not from then return nil end
  if not to or not from.x or not to.x then return from.x, from.y, from.a end
  local x = from.x + (to.x - from.x) * f
  local y = from.y + (to.y - from.y) * f
  local angle = from.a
  if from.a and to.a then angle = lerpAngle(from.a, to.a, f) end
  return x, y, angle
end

local function heroLocation(g, id)
  if type(id) ~= "number" or type(g.GetLocation) ~= "function" then return end
  local ok, point = pcall(g.GetLocation, { Id = id })
  if ok and type(point) == "table" and finite(point.X) and finite(point.Y) then return point.X, point.Y end
end

-- Distance between the local stock hero and this seat's authority position in
-- the newest snapshot (input for the next task, prediction).
local function recordDeviation(view, g, seat, heroId)
  local newest = view.snaps[#view.snaps]
  if not newest or newest == view.deviation.snap then return end
  view.deviation.snap = newest
  local own
  for _, ent in ipairs(newest.ents) do
    if ent.c == "hero" and ent.s == seat then own = ent end
  end
  local x, y = heroLocation(g, heroId)
  if not own or not x then return end
  local d = view.deviation
  local distance = math.sqrt((x - own.x) ^ 2 + (y - own.y) ^ 2)
  d.samples, d.last, d.tick = d.samples + 1, distance, newest.tick
  d.max = math.max(d.max or 0, distance)
  d.sum = (d.sum or 0) + distance
  d.localX, d.localY, d.authorityX, d.authorityY = x, y, own.x, own.y
end

local function play(view, g, item, renderTime)
  local ev, puppets = item.ev, view.puppets
  view.eventCounts[ev.k] = (view.eventCounts[ev.k] or 0) + 1
  view.played = view.played + 1
  if ev.k == "anim" then
    local p = puppets.byKey[ev.e]
    if p then p.animEvent = true; Puppet.anim(puppets, g, p, ev.clip, ev.sp) else view.pendingClip = view.pendingClip or {}; view.pendingClip[ev.e] = ev end
  elseif ev.k == "fx" then
    local p = ev.e and puppets.byKey[ev.e]
    if p then g.CreateAnimation({ Name = ev.name, DestinationId = p.id, Group = ev.g }) end
  elseif ev.k == "proj" then
    Puppet.projectile(puppets, g, ev, renderTime)
  elseif ev.k == "pend" then
    Puppet.endProjectile(puppets, g, ev.p)
  elseif ev.k == "dmg" then
    view.lastDamage = ev
    local p = puppets.byKey[ev.e]
    if p and type(g.Flash) == "function" then
      pcall(g.Flash, { Id = p.id, Speed = 4, MinFraction = 0, MaxFraction = 0.8, Color = { 1, 1, 1, 1 }, Duration = 0.15 })
    end
  elseif ev.k == "ui" then
    if ev.s == view.seat then view.ui[#view.ui + 1] = ev end
  end
end

-- Puts the local hero on this seat's authority position once after joining and
-- once per authority room instance, so both share one world frame. After that
-- the distance is only recorded (reconciliation belongs to prediction).
function View.align(view, g, snap, seat, heroId)
  if view.alignedInst == snap.room.inst then return end
  for _, ent in ipairs(snap.ents) do
    if ent.c == "hero" and ent.s == seat and type(heroId) == "number" and g.IdExists({ Id = heroId }) then
      g.Teleport({ Id = heroId, OffsetX = ent.x, OffsetY = ent.y })
      view.alignedInst, view.alignments = snap.room.inst, (view.alignments or 0) + 1
      view.alignedTick = snap.tick
      return true
    end
  end
end

-- Per draw frame. g is the game environment, now the local clock (seconds),
-- localRoom the loaded local map (nil while a load runs). Returns the
-- authority map name when the local map differs and must follow it.
function View.update(view, g, now, seat, heroId, localRoom)
  view.seat = seat
  local renderTime = View.renderTime(view, now)
  view.renderTime = renderTime
  if not renderTime then return end
  local a, b, f = View.bracket(view, renderTime)
  if not a then return end
  local newest = view.snaps[#view.snaps]
  view.delay = newest.time - renderTime
  view.renderTick = a.tick + (b.tick - a.tick) * f
  -- The caller follows the authority room (Gate.follow) while this is set.
  if localRoom ~= newest.room.name or a.room.name ~= newest.room.name then
    view.roomMismatch = newest.room.name .. "~=" .. tostring(localRoom)
    return newest.room.name
  end
  view.roomMismatch = nil
  local puppets = view.puppets
  if Puppet.room(puppets, g, a.room.inst) then view.pendingClip, view.alignedInst = nil, nil end
  View.align(view, g, newest, seat, heroId)
  for _, ent in ipairs(a.ents) do
    if ent.c ~= "proj" and not (ent.c == "hero" and ent.s == seat) then
      local p = Puppet.ensure(puppets, g, ent, heroId)
      if p then
        local x, y, angle = View.sample(a, b, f, ent.k)
        Puppet.place(puppets, g, p, x, y, angle)
        if ent.c == "obj" then Puppet.objectState(puppets, g, p, ent.st) end
        if ent.c == "hero" and not p.animEvent then
          -- No anim event for this hero yet: the authority velocity picks the clip.
          local moving = (ent.vx or 0) ~= 0 or (ent.vy or 0) ~= 0
          Puppet.anim(puppets, g, p, moving and "MelinoeRun" or "MelinoeIdle")
        end
        local pending = view.pendingClip and view.pendingClip[ent.k]
        if pending then
          p.animEvent = true
          Puppet.anim(puppets, g, p, pending.clip, pending.sp)
          view.pendingClip[ent.k] = nil
        end
      end
    end
  end
  Puppet.sweep(puppets, g)
  local queue = view.events
  while queue[1] and queue[1].tick <= view.renderTick do
    play(view, g, table.remove(queue, 1), renderTime)
  end
  Puppet.moveProjectiles(puppets, g, renderTime)
  recordDeviation(view, g, seat, heroId)
end

function View.lines(view, g, lines)
  local newest = view.snaps[#view.snaps]
  lines[#lines + 1] = ("view received=%d buffered=%d played=%d queued=%d period=%.4f delay=%s renderTime=%s renderTick=%s newestTick=%s room=%s inst=%s mismatch=%s"):format(
    view.received, #view.snaps, view.played, #view.events, View.period(view),
    view.delay and ("%.4f"):format(view.delay) or "none",
    view.renderTime and ("%.4f"):format(view.renderTime) or "none",
    view.renderTick and ("%.2f"):format(view.renderTick) or "none",
    newest and tostring(newest.tick) or "none", newest and newest.room.name or "none",
    newest and tostring(newest.room.inst) or "none", tostring(view.roomMismatch or "none"))
  local counts = {}
  for kind, count in pairs(view.eventCounts) do counts[#counts + 1] = kind .. "=" .. count end
  table.sort(counts)
  lines[#lines + 1] = "viewEvents " .. (#counts > 0 and table.concat(counts, " ") or "none")
  local d = view.deviation
  lines[#lines + 1] = ("seatAlign count=%d inst=%s tick=%s"):format(view.alignments or 0,
    tostring(view.alignedInst), tostring(view.alignedTick))
  lines[#lines + 1] = ("seatDeviation samples=%d last=%s max=%s mean=%s local=%s,%s authority=%s,%s"):format(
    d.samples, d.last and ("%.2f"):format(d.last) or "none", d.max and ("%.2f"):format(d.max) or "none",
    d.samples > 0 and ("%.2f"):format(d.sum / d.samples) or "none",
    d.localX and ("%.1f"):format(d.localX) or "none", d.localY and ("%.1f"):format(d.localY) or "none",
    d.authorityX and ("%.1f"):format(d.authorityX) or "none", d.authorityY and ("%.1f"):format(d.authorityY) or "none")
  if newest and view.seat then
    local hud = newest.hud[view.seat]
    if hud then
      lines[#lines + 1] = ("seatHud hp=%s mhp=%s mp=%s mmp=%s ack=%s"):format(tostring(hud.hp), tostring(hud.mhp),
        tostring(hud.mp), tostring(hud.mmp), tostring(newest.ack[view.seat]))
    end
  end
  Puppet.lines(view.puppets, g, lines)
end

-- Optional gate state is the module in hack/guest_gate.lua.
function View.publish(path, view, g, gate, gateState, extra)
  local lines = { ("view=2 utc=%.3f"):format(os.time()) }
  for _, line in ipairs(extra or {}) do lines[#lines + 1] = line end
  if gate and gateState then gate.lines(gateState, g, lines) end
  Puppet.localLines(g, lines)
  if view then View.lines(view, g, lines) end
  lines[#lines + 1] = "viewStatus=complete"
  local file, err = io.open(path, "wb")
  if not file then return nil, err end
  file:write(table.concat(lines, "\n"), "\n")
  file:close()
  return true
end

return View
