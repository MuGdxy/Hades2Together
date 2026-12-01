-- The guest's own seat (docs/research/guest-render.md §10, docs/guest-view.md
-- "本席预测"): the local stock hero is the prediction of this seat.
--
-- * Input: every sample the play client sends to the authority carries a
--   `seq`; Own.record keeps the local hero position (plus any correction still
--   being smoothed in) at that send.
-- * Reconciliation: a snap2 acknowledges `ack[seat]`. The error is the seat's
--   authority position minus the local record for that seq. Below DEADBAND
--   nothing happens; up to THRESHOLD the local hero is moved by the error over
--   SMOOTH seconds; above it (or right after the authority damaged the seat,
--   a possible knockback) the hero jumps by the error at once. Records after
--   the ack are shifted by the same error so it is never applied twice.
-- * Pause: while the authority has the seat down (hud hp <= 0) or a local menu
--   is open, local control is blocked (stock AddInputBlock) and the hero is put
--   on the authority position of every new snapshot; released when both end.
-- * HUD: the local hero's Health/MaxHealth/Mana/MaxMana show hud[seat].
-- * CLI: a command file holds a script of input segments; the same sample is
--   submitted to the local stock pad sampler (hack/host_input.lua) and sent to
--   the authority with its seq.
--
-- The functions without `g` are pure and tested offline (tests/own_seat.lua).

local Aim = import("hack/aim.lua")

local Own = {
  THRESHOLD = 96, -- units; config.ownSnapThreshold
  DEADBAND = 4, -- units; config.ownDeadband
  SMOOTH = 0.1, -- seconds; config.ownSmoothSeconds
  HIT_HOLD = 0.5, -- seconds after an authority dmg on the seat: errors snap
  HISTORY = 256, -- seq records kept
  SAMPLES = 4096, -- error samples kept per run for the percentiles
  STEADY = 1.0, -- seconds without input before the steady state
  TURN = 20, -- degrees; config.ownTurnThreshold: facing errors above it turn the local hero
  BLOCK = "H2TOwnSeat",
}

local function finite(v) return type(v) == "number" and v == v and math.abs(v) < math.huge end

function Own.new(config)
  config = config or {}
  local own = {
    threshold = tonumber(config.ownSnapThreshold) or Own.THRESHOLD,
    deadband = tonumber(config.ownDeadband) or Own.DEADBAND,
    smooth = tonumber(config.ownSmoothSeconds) or Own.SMOOTH,
    turn = tonumber(config.ownTurnThreshold) or Own.TURN,
    history = {}, order = {}, rx = 0, ry = 0, rt = 0,
    commandId = nil, segments = nil,
  }
  Own.resetStats(own)
  return own
end

function Own.resetStats(own, run)
  own.run = run
  own.samples, own.errors = 0, {}
  own.smoothed, own.snapped, own.paused, own.skipped = 0, 0, 0, 0
  -- Facing (D044): the authority hero `a` against the local facing recorded
  -- for the same seq; turns = corrections applied.
  own.angleSamples, own.angleErrors, own.turns = 0, {}, 0
  own.localLatency, own.ackLatency, own.authLatency = {}, {}, {}
  own.starts = {}
end

-- Drops records and pending correction (a new room instance or alignment).
function Own.clear(own)
  own.history, own.order = {}, {}
  own.rx, own.ry, own.rt = 0, 0, 0
  own.lastAck = nil
end

-- A new connection (audit B #4): its seq numbers start again at 1, so every
-- record and ack of the previous connection is meaningless. Acks above the
-- newest seq sent on this connection are refused (Own.reconcile).
function Own.reconnect(own)
  Own.clear(own)
  own.sentSeq = 0
  own.connections = (own.connections or 0) + 1
end

-- The position the local hero will have once the pending correction is in.
function Own.predicted(own, x, y)
  return x + own.rx, y + own.ry
end

function Own.record(own, seq, x, y, now, moving, angle)
  if type(seq) ~= "number" or not finite(x) or not finite(y) then return end
  local px, py = Own.predicted(own, x, y)
  own.history[seq] = { x = px, y = py, at = now, moving = moving, a = finite(angle) and angle or nil }
  local order = own.order
  order[#order + 1] = seq
  while #order > Own.HISTORY do own.history[table.remove(order, 1)] = nil end
end

-- The record for seq or the newest one before it.
function Own.lookup(own, seq)
  if type(seq) ~= "number" then return nil end
  local exact = own.history[seq]
  if exact then return exact, seq end
  local best
  for _, s in ipairs(own.order) do
    if s <= seq and (not best or s > best) then best = s end
  end
  return best and own.history[best], best
end

local function forget(own, upTo)
  local keep = {}
  for _, s in ipairs(own.order) do
    if s > upTo then keep[#keep + 1] = s else own.history[s] = nil end
  end
  own.order = keep
end

local function shift(own, after, dx, dy, da)
  for _, s in ipairs(own.order) do
    if s > after then
      local r = own.history[s]
      r.x, r.y = r.x + dx, r.y + dy
      if da and r.a then r.a = (r.a + da) % 360 end
    end
  end
end

-- Signed smallest turn from a to b in degrees (-180, 180].
function Own.turn(a, b)
  local d = (b - a) % 360
  return d > 180 and d - 360 or d
end

local function sample(own, e)
  own.samples = own.samples + 1
  local list = own.errors
  list[#list + 1] = e
  if #list > Own.SAMPLES then table.remove(list, 1) end
end

-- The seat's entity and hud in a snapshot.
function Own.authority(snap, seat)
  if type(snap) ~= "table" or not seat then return nil end
  local ent
  for _, e in ipairs(snap.ents or {}) do
    if e.c == "hero" and e.s == seat then ent = e end
  end
  local hud = snap.hud and snap.hud[seat]
  local ack = snap.ack and snap.ack[seat]
  return ent, type(hud) == "table" and hud or nil, ack
end

-- Decides what a new snapshot asks of the local hero. Pure.
-- Returns an action table: kind = "none" | "smooth" | "snap" | "pause" | "skip",
-- with dx/dy (the move to apply), err (distance) and reason.
function Own.reconcile(own, snap, seat, now, menuOpen)
  local ent, hud, ack = Own.authority(snap, seat)
  if not ent or not finite(ent.x) or not finite(ent.y) then return { kind = "skip", reason = "no authority position" } end
  local down = hud and type(hud.hp) == "number" and hud.hp <= 0
  own.authX, own.authY, own.authTick, own.ack = ent.x, ent.y, snap.tick, ack
  own.authA = finite(ent.a) and ent.a or nil
  if down or menuOpen then
    own.pausedBy = down and "down" or "menu"
    return { kind = "pause", reason = own.pausedBy, x = ent.x, y = ent.y }
  end
  own.pausedBy = nil
  if type(ack) ~= "number" or ack <= 0 then return { kind = "skip", reason = "no ack" } end
  -- An ack this connection cannot have earned (a previous connection's seq).
  if type(own.sentSeq) == "number" and ack > own.sentSeq then
    own.futureAcks = (own.futureAcks or 0) + 1
    return { kind = "skip", reason = "future ack" }
  end
  if own.lastAck and ack < own.lastAck then return { kind = "skip", reason = "old ack" } end
  local rec, at = Own.lookup(own, ack)
  if not rec then return { kind = "skip", reason = "no record" } end
  own.lastAck = ack
  local dx, dy = ent.x - rec.x, ent.y - rec.y
  local err = math.sqrt(dx * dx + dy * dy)
  own.lastErr, own.localAtAckX, own.localAtAckY = err, rec.x, rec.y
  sample(own, err)
  -- The records up to the ack are settled; later ones carry the correction.
  forget(own, at)
  -- Facing: the seat's facing is authority state (snap2 `a`). Above the turn
  -- threshold the local hero turns by the error; later records carry it.
  local turn
  if finite(ent.a) and rec.a then
    local da = Own.turn(rec.a, ent.a)
    own.lastAngleErr = math.abs(da)
    own.angleSamples = own.angleSamples + 1
    local list = own.angleErrors
    list[#list + 1] = math.abs(da)
    if #list > Own.SAMPLES then table.remove(list, 1) end
    if math.abs(da) > own.turn then
      turn = da
      shift(own, at, 0, 0, da)
    end
  end
  local hit = own.hitUntil and now < own.hitUntil
  if err <= own.deadband then return { kind = "none", err = err, turn = turn } end
  shift(own, at, dx, dy)
  if err > own.threshold or hit then
    return { kind = "snap", dx = dx, dy = dy, err = err, reason = hit and "hit" or "threshold", turn = turn }
  end
  return { kind = "smooth", dx = dx, dy = dy, err = err, turn = turn }
end

-- Adds a correction to the pending one (smooth) or returns it whole (snap).
function Own.schedule(own, action)
  if action.kind == "smooth" then
    own.rx, own.ry, own.rt = own.rx + action.dx, own.ry + action.dy, own.smooth
    own.smoothed = own.smoothed + 1
  elseif action.kind == "snap" then
    own.snapped = own.snapped + 1
    -- A pending smooth part is folded into the jump.
    local dx, dy = action.dx + own.rx, action.dy + own.ry
    own.rx, own.ry, own.rt = 0, 0, 0
    return dx, dy
  end
end

-- The part of the pending correction to apply this frame (dt seconds). Pure.
function Own.step(own, dt)
  if own.rt <= 0 or (own.rx == 0 and own.ry == 0) then
    own.rx, own.ry, own.rt = 0, 0, 0
    return 0, 0
  end
  local f = dt >= own.rt and 1 or dt / own.rt
  local mx, my = own.rx * f, own.ry * f
  own.rx, own.ry, own.rt = own.rx - mx, own.ry - my, own.rt - dt
  if f >= 1 then own.rx, own.ry, own.rt = 0, 0, 0 end
  return mx, my
end

-- Percentile (nearest rank) of a list of numbers.
function Own.percentile(list, p)
  if #list == 0 then return nil end
  local sorted = {}
  for i, v in ipairs(list) do sorted[i] = v end
  table.sort(sorted)
  local rank = math.max(1, math.ceil(p * #sorted))
  return sorted[rank]
end

-- HUD values the local hero should show: hud[seat] as is.
function Own.hudValues(hud)
  if type(hud) ~= "table" or not finite(hud.hp) or not finite(hud.mhp) then return nil end
  return { hp = hud.hp, mhp = hud.mhp, mp = finite(hud.mp) and hud.mp or 0, mmp = finite(hud.mmp) and hud.mmp or 0 }
end

----------------------------------------------------------------- CLI input ----
-- Command file (<USERPROFILE>\Hades2Together\own-input.txt, written by
-- `h2t.ps1 view input|script`): first line `<id>`, then one segment per line
-- `<moveX> <moveY> <buttons> <seconds> [<aimDegrees>]` (the aim: D044,
-- hack/aim.lua, stock angle frame). A new id replaces the running script;
-- `<id>` alone (no segments) stops it.
function Own.parseCommand(text)
  if type(text) ~= "string" then return nil end
  local lines = {}
  for line in text:gmatch("[^\r\n]+") do
    if line:match("%S") then lines[#lines + 1] = line end
  end
  local id = tonumber(lines[1] and lines[1]:match("^%s*(%d+)%s*$"))
  if not id then return nil end
  local segments = {}
  for i = 2, #lines do
    local x, y, b, s, a = lines[i]:match("^%s*(%S+)%s+(%S+)%s+(%S+)%s+(%S+)%s*(%S*)%s*$")
    x, y, b, s = tonumber(x), tonumber(y), tonumber(b), tonumber(s)
    local aimX, aimY = 0, 0
    if a and a ~= "" then aimX, aimY = Aim.axes(tonumber(a)) end
    if not (x and y and b and s and aimX) or math.abs(x) > 1 or math.abs(y) > 1 or s < 0 or s > 600
        or b < 0 or b ~= math.floor(b) or (b > 3 and b ~= 16) then
      return nil, "bad segment line " .. i
    end
    segments[#segments + 1] = { moveX = x, moveY = y, buttons = b, seconds = s, aimX = aimX, aimY = aimY }
  end
  return { id = id, segments = segments }
end

-- Reads the command file at most every 0.1 s; starts a script with a new id.
function Own.poll(own, now, path)
  if now < (own.nextPoll or 0) then return end
  own.nextPoll = now + 0.1
  local file = io.open(path, "rb")
  if not file then return end
  local text = file:read("*a")
  file:close()
  local command, err = Own.parseCommand(text)
  if not command then
    own.commandError = err
    return
  end
  if command.id == own.commandId then return end
  own.commandError = nil
  Own.start(own, command, now)
  return true
end

function Own.start(own, command, now)
  own.commandId = command.id
  own.segments, own.segment, own.segmentAt = command.segments, 1, now
  if #command.segments == 0 then own.segments = nil end
  Own.resetStats(own, command.id)
  own.lastInputAt, own.scriptStart = now, now
end

-- The scripted sample for now, or nil once the script is over (then once a
-- neutral sample so the authority and the local pad release).
function Own.sample(own, now)
  local segments = own.segments
  if not segments then return nil end
  local seg = segments[own.segment]
  while seg and now - own.segmentAt >= seg.seconds do
    own.segmentAt = own.segmentAt + seg.seconds
    own.segment = own.segment + 1
    seg = segments[own.segment]
    own.segmentStarted = nil
  end
  if not seg then
    own.segments, own.scriptEnd = nil, now
    return { moveX = 0, moveY = 0, buttons = 0 }, true
  end
  return seg
end

---------------------------------------------------------------- engine side ----
local function location(g, id)
  if type(id) ~= "number" or type(g.GetLocation) ~= "function" then return end
  local ok, p = pcall(g.GetLocation, { Id = id })
  if ok and type(p) == "table" and finite(p.X) and finite(p.Y) then return p.X, p.Y end
end
Own.location = location

local function moveBy(g, id, dx, dy)
  local x, y = location(g, id)
  if not x then return false end
  g.Teleport({ Id = id, OffsetX = x + dx, OffsetY = y + dy })
  return true
end

local function block(own, g, on)
  if on == (own.blocked or false) then return end
  local f = on and g.AddInputBlock or g.RemoveInputBlock
  if type(f) == "function" then pcall(f, { Name = Own.BLOCK }) end
  own.blocked = on or nil
  if on then own.paused = own.paused + 1 end
end

-- HUD: hands hud[seat] to the writer (Game:ApplyOwnHud), which shows it on
-- the local hero and returns the local readback and the number of writes.
function Own.applyHud(own, hud, writer)
  local values = Own.hudValues(hud)
  if not values or type(writer) ~= "function" then return end
  own.hudAuthority = values
  local readback, writes = writer(values)
  if readback then own.hudLocal = readback end
  own.hudWrites = (own.hudWrites or 0) + (writes or 0)
end

-- Per draw frame after View.update. snap is the newest whole snapshot of the
-- current room (nil while none), heroId the local hero, hudWriter the HUD
-- writer (Game:ApplyOwnHud). g gives only GetLocation, Teleport and the input
-- block functions.
function Own.frame(own, g, now, snap, seat, heroId, menuOpen, view, hudWriter)
  local dt = own.lastFrame and math.max(0, now - own.lastFrame) or 0
  own.lastFrame = now
  if view then
    -- A new room instance or alignment: the old records are another frame.
    if view.alignedInst ~= own.alignedInst or view.alignments ~= own.alignments then
      own.alignedInst, own.alignments = view.alignedInst, view.alignments
      Own.clear(own)
    end
    -- The authority damaged this seat (ev2 dmg on its key, client/view.lua).
    if (view.ownHits or 0) ~= (own.seenHits or 0) then
      own.seenHits = view.ownHits
      own.hitUntil, own.hits = now + Own.HIT_HOLD, (own.hits or 0) + 1
    end
  end
  if type(heroId) ~= "number" then return end
  local x, y = location(g, heroId)
  own.localX, own.localY = x, y
  own.localA = Aim.facing(g, heroId)
  -- Input to local motion: the first frame the hero is elsewhere after a
  -- scripted move segment started from rest.
  if own.segmentStarted and x and not own.segmentStarted.localAt then
    local s = own.segmentStarted
    if math.abs(x - s.x) > 0.5 or math.abs(y - s.y) > 0.5 then
      s.localAt = now
      own.localLatency[#own.localLatency + 1] = (now - s.at) * 1000
    end
  end
  if snap and snap ~= own.snap then
    own.snap = snap
    local ent, hud, ack = Own.authority(snap, seat)
    if hud then Own.applyHud(own, hud, hudWriter) end
    own.lastHud = hud
    -- Input to authority: the first snapshot that acknowledges the segment's
    -- seq, and the first whose seat position moved.
    local s = own.segmentStarted
    if s and type(ack) == "number" and s.seq and ack >= s.seq and not s.ackAt then
      s.ackAt = now
      own.ackLatency[#own.ackLatency + 1] = (now - s.at) * 1000
    end
    if s and ent and finite(ent.x) and not s.authAt then
      if not s.authX then s.authX, s.authY = ent.x, ent.y
      elseif math.abs(ent.x - s.authX) > 0.5 or math.abs(ent.y - s.authY) > 0.5 then
        s.authAt = now
        own.authLatency[#own.authLatency + 1] = (now - s.at) * 1000
      end
    end
    local action = Own.reconcile(own, snap, seat, now, menuOpen)
    own.lastAction = action.kind
    if action.kind == "pause" then
      block(own, g, true)
      Own.clear(own)
      if x and (math.abs(x - action.x) > 0.5 or math.abs(y - action.y) > 0.5) then
        g.Teleport({ Id = heroId, OffsetX = action.x, OffsetY = action.y })
      end
    else
      block(own, g, false)
      if action.kind == "skip" then own.skipped = own.skipped + 1 end
      local jx, jy = Own.schedule(own, action)
      if jx then moveBy(g, heroId, jx, jy) end
      if action.turn then
        local a = Aim.facing(g, heroId)
        if a and Aim.face(g, heroId, (a + action.turn) % 360) then own.turns = own.turns + 1 end
      end
    end
  end
  if not own.blocked then
    local mx, my = Own.step(own, dt)
    if mx ~= 0 or my ~= 0 then moveBy(g, heroId, mx, my) end
  end
end

local function fmt(v, f)
  if v == nil then return "none" end
  return (f or "%.1f"):format(v)
end

function Own.steady(own, now)
  return own.lastInputAt == nil or (not own.segments and now - own.lastInputAt >= Own.STEADY)
end

function Own.lines(own, now, lines)
  local errs = own.errors
  local ex, ey
  if own.localX and own.authX then ex, ey = own.localX - own.authX, own.localY - own.authY end
  local hl, ha = own.hudLocal or {}, own.hudAuthority or {}
  lines[#lines + 1] = ("ownSeat run=%s local=%s,%s authority=%s,%s authTick=%s ack=%s err=%s errNow=%s samples=%d errMedian=%s errP95=%s errMax=%s smooth=%d snap=%d pause=%d skipped=%d pausedBy=%s blocked=%s steady=%s threshold=%s deadband=%s smoothSeconds=%s hudLocalHp=%s hudAuthHp=%s hudLocalMhp=%s hudAuthMhp=%s hudLocalMp=%s hudAuthMp=%s hudLocalMmp=%s hudAuthMmp=%s hudTooltip=%s hudWrites=%d hits=%d"):format(
    tostring(own.run or "none"), fmt(own.localX), fmt(own.localY), fmt(own.authX), fmt(own.authY),
    tostring(own.authTick or "none"), tostring(own.ack or "none"), fmt(own.lastErr, "%.2f"),
    ex and ("%.2f"):format(math.sqrt(ex * ex + ey * ey)) or "none",
    own.samples, fmt(Own.percentile(errs, 0.5), "%.2f"), fmt(Own.percentile(errs, 0.95), "%.2f"),
    fmt(Own.percentile(errs, 1), "%.2f"), own.smoothed, own.snapped, own.paused, own.skipped,
    tostring(own.pausedBy or "none"), tostring(own.blocked == true), tostring(Own.steady(own, now)),
    tostring(own.threshold), tostring(own.deadband), tostring(own.smooth),
    tostring(hl.hp), tostring(ha.hp), tostring(hl.mhp), tostring(ha.mhp), tostring(hl.mp), tostring(ha.mp),
    tostring(hl.mmp), tostring(ha.mmp), tostring(hl.tooltip), own.hudWrites or 0, own.hits or 0)
  local function lat(list)
    return ("%s/%s/%s/n%d"):format(fmt(Own.percentile(list, 0.5)), fmt(Own.percentile(list, 0.95)),
      fmt(Own.percentile(list, 1)), #list)
  end
  lines[#lines + 1] = ("ownInput run=%s active=%s segment=%s pad=%s padSeq=%s padApplied=%s sentSeq=%s localLatencyMs=%s ackLatencyMs=%s authLatencyMs=%s padRefused=%s"):format(
    tostring(own.commandId or "none"), tostring(own.segments ~= nil), tostring(own.segments and own.segment or "none"),
    tostring(own.padPhase or "none"), tostring(own.padSeq or "none"), tostring(own.padApplied or "none"),
    tostring(own.sentSeq or "none"), lat(own.localLatency), lat(own.ackLatency), lat(own.authLatency),
    (tostring(own.padRefused or "none"):gsub("%s", "_")))
  -- Moves from rest of this run: seq@send time (socket.gettime), to pair with
  -- the authority's receive and first moved snapshot (tools/dual probe logs).
  local starts = {}
  for i = math.max(1, #own.starts - 39), #own.starts do
    starts[#starts + 1] = ("%d@%.3f"):format(own.starts[i].seq, own.starts[i].at)
  end
  lines[#lines + 1] = "ownStarts " .. (#starts > 0 and table.concat(starts, ",") or "none")
  -- Audit B #4: connections of this run, acks refused as another connection's.
  lines[#lines + 1] = ("ownNet connections=%d sentSeq=%s lastAck=%s futureAcks=%d lastAction=%s"):format(
    own.connections or 0, tostring(own.sentSeq or "none"), tostring(own.lastAck or "none"), own.futureAcks or 0,
    tostring(own.lastAction or "none"))
  -- Facing (D044): error against the acked authority `a`, turns applied.
  local angles = own.angleErrors
  lines[#lines + 1] = ("ownFacing local=%s authority=%s angleErr=%s samples=%d angleMedian=%s angleP95=%s angleMax=%s turns=%d turnThreshold=%s"):format(
    fmt(own.localA), fmt(own.authA), fmt(own.lastAngleErr), own.angleSamples,
    fmt(Own.percentile(angles, 0.5)), fmt(Own.percentile(angles, 0.95)), fmt(Own.percentile(angles, 1)),
    own.turns, tostring(own.turn))
  if own.aimLine then lines[#lines + 1] = own.aimLine end
end

return Own
