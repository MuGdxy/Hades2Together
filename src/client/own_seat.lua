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
-- * Pause: while the authority has the seat down (hud hp <= 0), blocks the
--   seat's input (hud.blk: a dialogue, a presentation) or a local menu is open, local control is blocked (stock AddInputBlock) and the hero is put
--   on the authority position of every new snapshot; released when both end.
-- * Time scale (bossmp M4): the local hero runs at the authority's world
--   time scale for the seats' units (snap2 room.tm: Chronos' time slow, a
--   simulation slow-down; 1 without it), set on the stock unit with the
--   engine's ElapsedTimeMultiplier as retail does for HeroTeam.
-- * HUD: the local hero's Health/MaxHealth/Mana/MaxMana show hud[seat].
-- * CLI (test package, test/own_input.lua): a script of semantic intent segments
--   translated through Layer-1 Phi into Layer-2a Predictor (client/predictor.lua).
--
-- The functions without `g` are pure and tested offline.

local Phi = import("input/phi.lua")
local okCfg, Config = pcall(import, "config.lua")
Config = (okCfg and type(Config) == "table") and Config or nil
local MpApi = import("multiplayer/mp_api.lua")
local Fallback = MpApi.Fallback
local Migrate = import("migrate.lua")

local function finite(v) return type(v) == "number" and v == v and math.abs(v) < math.huge end

local function unitFacing(g, id)
  if type(g) ~= "table" or type(id) ~= "number" or type(g.GetAngle) ~= "function" then return nil end
  local ok, a = pcall(g.GetAngle, { Id = id })
  if ok and finite(a) then return a % 360 end
  return nil
end

local function faceUnit(g, id, angle)
  if type(g) ~= "table" or type(id) ~= "number" or not finite(angle) then return false end
  local ok = pcall(function()
    if type(g.SetAngle) == "function" then g.SetAngle({ Id = id, Angle = angle }) end
    if type(g.SetGoalAngle) == "function" then g.SetGoalAngle({ Id = id, Angle = angle, CompleteAngle = true }) end
  end)
  return ok
end

local function schemaDefault(key, fallback)
  local spec = Config and type(Config.SCHEMA) == "table" and Config.SCHEMA[key]
  if type(spec) == "table" and finite(spec.default) then return spec.default end
  return fallback
end

local function resolveParam(cfg, key, fallback)
  if Config and type(Config.resolve) == "function" then
    local val = Config.resolve(cfg, key)
    if finite(val) then return val end
  end
  if type(cfg) == "table" and finite(tonumber(cfg[key])) then return tonumber(cfg[key]) end
  return schemaDefault(key, fallback)
end

local Own = {
  THRESHOLD = schemaDefault("ownSnapThreshold", 96), -- px; config.ownSnapThreshold
  DEADBAND = schemaDefault("ownDeadband", 4), -- px; config.ownDeadband
  SMOOTH = schemaDefault("ownSmoothSeconds", 0.10), -- s; config.ownSmoothSeconds
  HIT_HOLD = schemaDefault("ownHitHoldSec", 0.5), -- s; config.ownHitHoldSec: seconds after an authority dmg on the seat: errors snap
  HISTORY = schemaDefault("ownHistoryLimit", 256), -- seq records kept; config.ownHistoryLimit
  SAMPLES = schemaDefault("ownErrorSampleLimit", 4096), -- error samples kept per run; config.ownErrorSampleLimit
  STEADY = schemaDefault("ownSteadyIdleSec", 1.0), -- s; config.ownSteadyIdleSec: seconds without input before steady state (D079)
  TURN = schemaDefault("ownTurnThreshold", 20), -- deg; config.ownTurnThreshold: facing errors above it turn the local hero
  PAUSE_DEADZONE = schemaDefault("ownPauseDeadzone", 6), -- px; config.ownPauseDeadzone
  PAUSE_FULL_STICK_DIST = schemaDefault("ownPauseFullStickDist", 18), -- px; config.ownPauseFullStickDist
  PAUSE_MIN_STICK = schemaDefault("ownPauseMinStick", 0.32), -- config.ownPauseMinStick: minimum stick magnitude above deadzone
  PAUSE_LEAD_GAIN = schemaDefault("ownPauseLeadGain", 0.65), -- config.ownPauseLeadGain: bounded 1-snapshot velocity feedforward
  PAUSE_LEAD_MAX = schemaDefault("ownPauseLeadMax", 26), -- px; config.ownPauseLeadMax
  PAUSE_MOVE_SUCCESS = schemaDefault("ownPauseMoveSuccessDist", 6), -- px; config.ownPauseMoveSuccessDist: engine Move() SuccessDistance fallback
  PAUSE_SETTLE_GRACE = schemaDefault("ownPauseSettleGraceSec", 0.10), -- s; config.ownPauseSettleGraceSec
  PAUSE_RELEASE_GRACE = schemaDefault("ownPauseReleaseGraceSec", 0.15), -- s; config.ownPauseReleaseGraceSec
  PAUSE_TURN = schemaDefault("ownPauseTurnDeg", 2.0), -- deg; config.ownPauseTurnDeg
  BLOCK = "H2TOwnSeat",
  SCRIPTED_MOVE_BLOCK = "H2TScriptedMove",
  -- D093: combat/movement controls frozen during a cutscene barrier without
  -- AddInputBlock so UI exit interactions (Skip Cutscene button) remain live.
  COMBAT_KEYS = { "Use", "Move", "Rush", "Shout", "Assist", "Attack1", "Attack2", "Attack3", "AutoLock", "Gift", "Emote", "Reload" },
}
Own.STATE_SCHEMA = 1 -- resident state schema (src/reload.lua): the own seat state (Own.migrate fills new fields)

function Own.new(config)
  config = config or {}
  local own = {
    threshold = resolveParam(config, "ownSnapThreshold", Own.THRESHOLD),
    deadband = resolveParam(config, "ownDeadband", Own.DEADBAND),
    smooth = resolveParam(config, "ownSmoothSeconds", Own.SMOOTH),
    hitHold = resolveParam(config, "ownHitHoldSec", Own.HIT_HOLD),
    historyLimit = resolveParam(config, "ownHistoryLimit", Own.HISTORY),
    sampleLimit = resolveParam(config, "ownErrorSampleLimit", Own.SAMPLES),
    steadyIdle = resolveParam(config, "ownSteadyIdleSec", Own.STEADY),
    turn = resolveParam(config, "ownTurnThreshold", Own.TURN),
    pauseDeadzone = resolveParam(config, "ownPauseDeadzone", Own.PAUSE_DEADZONE),
    pauseFullStickDist = resolveParam(config, "ownPauseFullStickDist", Own.PAUSE_FULL_STICK_DIST),
    pauseMinStick = resolveParam(config, "ownPauseMinStick", Own.PAUSE_MIN_STICK),
    pauseLeadGain = resolveParam(config, "ownPauseLeadGain", Own.PAUSE_LEAD_GAIN),
    pauseLeadMax = resolveParam(config, "ownPauseLeadMax", Own.PAUSE_LEAD_MAX),
    pauseMoveSuccessDist = resolveParam(config, "ownPauseMoveSuccessDist", Own.PAUSE_MOVE_SUCCESS),
    pauseSettleGrace = resolveParam(config, "ownPauseSettleGraceSec", Own.PAUSE_SETTLE_GRACE),
    pauseReleaseGrace = resolveParam(config, "ownPauseReleaseGraceSec", Own.PAUSE_RELEASE_GRACE),
    pauseTurn = resolveParam(config, "ownPauseTurnDeg", Own.PAUSE_TURN),
    pauseDriveMode = "none",
    fallbacks = Fallback.newBucket(),
    history = {}, order = {}, rx = 0, ry = 0, rt = 0, lastTp = 0,
    commandId = nil, segments = nil,
  }
  Own.resetStats(own)
  return own
end

-- An own seat state from an earlier copy (hot reload) gets the fields of
-- Own.new(config) it lacks (src/migrate.lua). Returns the count added.
function Own.migrate(own, config)
  return Migrate.fill(own, Own.new(config))
end

function Own.resetStats(own, run)
  own.run = run
  own.samples, own.errors = 0, {}
  own.smoothed, own.snapped, own.paused, own.skipped = 0, 0, 0, 0
  own.tpSnaps, own.pauseMoves, own.pausePadSubmits, own.pauseMaxErr = 0, 0, 0, 0
  -- Facing (D044): the authority hero `a` against the local facing recorded
  -- for the same seq; turns = corrections applied.
  own.angleSamples, own.angleErrors, own.turns = 0, {}, 0
  own.localLatency, own.ackLatency, own.authLatency = {}, {}, {}
  own.starts = {}
  -- Actions of this run (pred2 readback): weapon fires of the local hero
  -- (stock WeaponsFiredRecord deltas, Game:LocalWeaponFires) and of the seat's hero on
  -- the authority (snap2 act ph = fire, one per (w, t0)); snaps = new
  -- snapshots seen.
  own.localFires, own.authFires, own.authFireSeen, own.snapsSeen = {}, {}, {}, 0
end

-- Local weapon fires since the last call: record is the local run's stock
-- WeaponsFiredRecord (Game:LocalWeaponFires, called by client/guest.lua). The
-- first call takes the baseline; after it a weapon's first fire (a new key)
-- counts too. A new record table (a new run) takes a new baseline.
function Own.localActions(own, record)
  if type(record) ~= "table" then return end
  local baseline = own.firedRecord ~= record
  if baseline then own.firedRecord, own.firedSeen = record, {} end
  local seen = own.firedSeen
  for weapon, n in pairs(record) do
    if type(n) == "number" then
      local before = seen[weapon] or 0
      if not baseline and n > before then own.localFires[weapon] = (own.localFires[weapon] or 0) + (n - before) end
      seen[weapon] = n
    end
  end
end

-- The seat's authority fire in a new snapshot (act ph = fire).
function Own.authActions(own, ent)
  local act = type(ent) == "table" and ent.act
  if type(act) ~= "table" or act.ph ~= "fire" or type(act.w) ~= "string" then return end
  local key = act.w .. "@" .. tostring(act.t0)
  if own.authFireSeen[key] then return end
  own.authFireSeen[key] = true
  own.authFires[act.w] = (own.authFires[act.w] or 0) + 1
end

-- Weapons fired on both sides / weapons fired on either side (1 without).
function Own.actionPresence(localFires, authFires)
  local both, either = 0, 0
  local names = {}
  for w in pairs(localFires) do names[w] = true end
  for w in pairs(authFires) do names[w] = true end
  for w in pairs(names) do
    either = either + 1
    if (localFires[w] or 0) > 0 and (authFires[w] or 0) > 0 then both = both + 1 end
  end
  return either == 0 and 1 or both / either
end

-- Action agreement: sum of min over weapons / sum of max (1 without actions).
function Own.actionMatch(localFires, authFires)
  local matched, total = 0, 0
  local names = {}
  for w in pairs(localFires) do names[w] = true end
  for w in pairs(authFires) do names[w] = true end
  for w in pairs(names) do
    local a, b = localFires[w] or 0, authFires[w] or 0
    matched, total = matched + math.min(a, b), total + math.max(a, b)
  end
  return total == 0 and 1 or matched / total, total
end

-- Drops records and pending correction (a new room instance or alignment).
function Own.clear(own)
  own.history, own.order = {}, {}
  own.pendingRecordSeq = nil
  own.rx, own.ry, own.rt = 0, 0, 0
  own.lastAck = nil
  own.lastTp = 0
  own.scriptedFires = nil
  own.scriptedMoveLockUntil = nil
  own.scriptedMoveSlowUntil = nil
  own.scriptedMoveSlowMul = nil
  own.scriptedSelfVelUntil = nil
  own.scriptedMoving = false
  own.scriptedMoveMode = nil
  own.scriptedLastMoveAng = nil
  own.scriptedGoalX, own.scriptedGoalY = nil, nil
  own.scriptedMoveIssuedAt = nil
  own.scriptedLocoClip = nil
  own.scriptedBaseSpeed = nil
  own.scriptedAppliedSpeed = nil
  own.scriptedSpeedHero = nil
  own.scriptedNavGoal = nil
  own.scriptedNavActiveSeq = nil
  own.scriptedNavCheckX = nil
  own.scriptedNavCheckY = nil
  own.scriptedNavCheckAt = nil
  own.scriptedNavCancel = nil
end

function Own.setNavGoal(own, goal)
  if type(own) ~= "table" or type(goal) ~= "table" then return false end
  local tid = type(goal.targetId) == "number" and goal.targetId > 0 and math.floor(goal.targetId) or nil
  local gx = finite(goal.x) and goal.x or nil
  local gy = finite(goal.y) and goal.y or nil
  if not tid and not (gx and gy) then return false end
  own.navGoalSeq = (own.navGoalSeq or 0) + 1
  own.scriptedNavGoal = {
    seq = own.navGoalSeq,
    targetId = tid,
    x = gx,
    y = gy,
    successDist = math.max(16, tonumber(goal.successDist) or 120),
    lookAhead = 2.0,
  }
  own.scriptedNavActiveSeq = nil
  own.scriptedNavCheckX = nil
  own.scriptedNavCheckY = nil
  own.scriptedNavCheckAt = nil
  own.scriptedNavCancel = nil
  return true
end

function Own.clearNavGoal(own)
  if type(own) ~= "table" then return false end
  own.scriptedNavGoal = nil
  own.scriptedNavActiveSeq = nil
  own.scriptedNavCheckX = nil
  own.scriptedNavCheckY = nil
  own.scriptedNavCheckAt = nil
  own.scriptedNavCancel = true
  return true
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
  local histLimit = own.historyLimit or Own.HISTORY
  while #order > histLimit do own.history[table.remove(order, 1)] = nil end
end

-- Seals a previously sent input seq with the local hero's post-integration
-- position at the end of its step (the causal moment matching authority ack=seq).
function Own.seal(own, seq, x, y, now, angle)
  if type(seq) ~= "number" or not finite(x) or not finite(y) then return false end
  local rec = own.history[seq]
  if not rec then return false end
  local px, py = Own.predicted(own, x, y)
  rec.x, rec.y, rec.at, rec.sealed = px, py, now or rec.at, true
  if finite(angle) then rec.a = angle end
  return true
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

local function shift(own, after, dx, dy)
  for _, s in ipairs(own.order) do
    if s > after then
      local r = own.history[s]
      r.x, r.y = r.x + dx, r.y + dy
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
  local limit = own.sampleLimit or Own.SAMPLES
  while #list > limit do table.remove(list, 1) end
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
  local tp = type(ent.tp) == "number" and ent.tp or 0
  local tpChanged = tp ~= (own.lastTp or 0)
  -- Audit B #5: the authority blocks this seat (hud.blk: a dialogue D056, a
  -- retail block of this seat): the local hero stands still at the authority
  -- position, unless only its attacks are blocked (hud.bmv).
  local blocked = hud and hud.blk ~= nil and hud.bmv ~= true
  if down or menuOpen or blocked then
    own.lastTp = tp
    own.pausedBy = down and "down" or (blocked and "blocked" or "menu")
    return { kind = "pause", reason = own.pausedBy, x = ent.x, y = ent.y, tp = tp, tpChanged = tpChanged or nil }
  end
  own.pausedBy = nil
  local function teleportSnapAbsolute()
    own.lastTp = tp
    own.tpSnaps = (own.tpSnaps or 0) + 1
    return { kind = "snap", x = ent.x, y = ent.y, absolute = true, err = 0, reason = "teleport" }
  end
  if type(ack) ~= "number" or ack <= 0 then
    if tpChanged then return teleportSnapAbsolute() end
    return { kind = "skip", reason = "no ack" }
  end
  -- An ack this connection cannot have earned (a previous connection's seq).
  if type(own.sentSeq) == "number" and ack > own.sentSeq then
    own.futureAcks = (own.futureAcks or 0) + 1
    if tpChanged then return teleportSnapAbsolute() end
    return { kind = "skip", reason = "future ack" }
  end
  if own.lastAck and ack < own.lastAck then
    if tpChanged then return teleportSnapAbsolute() end
    return { kind = "skip", reason = "old ack" }
  end
  local rec, at = Own.lookup(own, ack)
  if not rec then
    if tpChanged then return teleportSnapAbsolute() end
    return { kind = "skip", reason = "no record" }
  end
  -- If authority acked the currently integrating step before the next send
  -- sealed it (sub-period localhost RTT), compare against the live post-step
  -- predicted position rather than the stale start-of-step sample.
  if at == own.pendingRecordSeq and not rec.sealed and finite(own.localX) and finite(own.localY) then
    rec.x, rec.y = Own.predicted(own, own.localX, own.localY)
    rec.sealed = true
  end
  own.lastAck = ack
  own.lastTp = tp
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
    local limit = own.sampleLimit or Own.SAMPLES
    while #list > limit do table.remove(list, 1) end
    if math.abs(da) > own.turn then
      turn = da
      -- Facing is a convergent target, not an additive integral: only update
      -- subsequent stationary records still sitting at the old facing so
      -- actively-turning moving records are never shifted by +da into a spin.
      local targetA = ent.a % 360
      for _, s in ipairs(own.order) do
        if s > at then
          local r = own.history[s]
          if r and r.a and not r.moving and math.abs(Own.turn(r.a, rec.a)) <= own.turn then
            r.a = targetA
          end
        end
      end
    end
  end
  if tpChanged then
    own.tpSnaps = (own.tpSnaps or 0) + 1
    shift(own, at, dx, dy)
    return { kind = "snap", dx = dx, dy = dy, err = err, reason = "teleport", turn = turn }
  end
  if err <= own.deadband then return { kind = "none", err = err, turn = turn } end
  shift(own, at, dx, dy)
  if err > own.threshold then
    return { kind = "snap", dx = dx, dy = dy, err = err, reason = "threshold", turn = turn }
  end
  return { kind = "smooth", dx = dx, dy = dy, err = err, turn = turn }
end

-- Adds a correction to the pending exponential observer (smooth) or returns it whole (snap).
function Own.schedule(own, action)
  if action.kind == "smooth" then
    own.rx, own.ry, own.rt = own.rx + action.dx, own.ry + action.dy, own.smooth
    own.smoothed = own.smoothed + 1
  elseif action.kind == "snap" then
    own.snapped = own.snapped + 1
    if action.absolute then
      own.rx, own.ry, own.rt = 0, 0, 0
      return nil, nil, action.x, action.y
    end
    -- A pending smooth part is folded into the jump.
    local dx, dy = action.dx + own.rx, action.dy + own.ry
    own.rx, own.ry, own.rt = 0, 0, 0
    return dx, dy
  end
end

-- Continuous first-order exponential observer step (framerate-invariant):
-- contracts pending residual r by exp(-dt / tau) with time constant tau = own.smooth.
function Own.step(own, dt)
  local rx, ry = own.rx, own.ry
  if rx == 0 and ry == 0 then
    own.rt = 0
    return 0, 0
  end
  if type(dt) ~= "number" or dt <= 0 then return 0, 0 end
  local tau = (type(own.smooth) == "number" and own.smooth > 0) and own.smooth or Own.SMOOTH
  local f = 1 - math.exp(-dt / tau)
  local mx, my = rx * f, ry * f
  local remX, remY = rx - mx, ry - my
  if remX * remX + remY * remY < 0.0025 then
    mx, my = rx, ry
    own.rx, own.ry, own.rt = 0, 0, 0
  else
    own.rx, own.ry, own.rt = remX, remY, tau
  end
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

-- Pure decision for how a paused local hero should follow the authority
-- position (D125): uses real physical locomotion (Move/Stop) inside threshold
-- instead of zero-velocity Teleport gliding, preserving strict teleport snaps
-- on down / explicit tpChanged / threshold jumps and yielding to local
-- presentations (RoomIntro / CutscenePlay).
function Own.pauseDrive(own, x, y, action, localPres)
  if not finite(x) or not finite(y) or type(action) ~= "table" or not finite(action.x) or not finite(action.y) then
    return { kind = "none" }
  end
  local dx, dy = action.x - x, action.y - y
  local dist = math.sqrt(dx * dx + dy * dy)
  if action.reason == "down" or action.tpChanged or dist > own.threshold then
    local why = action.reason == "down" and "down" or (action.tpChanged and "teleport" or "threshold")
    return { kind = "snap", x = action.x, y = action.y, dist = dist, reason = why }
  end
  if localPres == true then
    return { kind = "local_pres", dist = dist }
  end
  local pauseDeadzone = own.pauseDeadzone or Own.PAUSE_DEADZONE
  local pauseFullStickDist = own.pauseFullStickDist or Own.PAUSE_FULL_STICK_DIST
  if dist > pauseDeadzone then
    local ux, uy = dx / dist, dy / dist
    local mag = math.min(1.0, dist / pauseFullStickDist)
    return {
      kind = "move",
      x = action.x,
      y = action.y,
      dx = dx,
      dy = dy,
      dist = dist,
      moveX = ux * mag,
      moveY = uy * mag,
    }
  end
  return { kind = "stop", dist = dist }
end

-- HUD values the local hero should show: hud[seat] as is.
function Own.hudValues(hud)
  if type(hud) ~= "table" or not finite(hud.hp) or not finite(hud.mhp) then return nil end
  return { hp = hud.hp, mhp = hud.mhp, mp = finite(hud.mp) and hud.mp or 0, mmp = finite(hud.mmp) and hud.mmp or 0 }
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

local function isCutsceneCombatOnly(hud, view)
  if type(hud) ~= "table" or type(hud.blk) ~= "table" then return false end
  local hasCutscene = false
  for _, reason in ipairs(hud.blk) do
    if reason == "cutsceneBarrier" then hasCutscene = true end
  end
  if not hasCutscene then return false end
  if #hud.blk == 1 then return true end
  return type(view) == "table" and type(view.cutsceneView) == "table" and view.cutsceneView.phase == "watching"
end

local function block(own, g, mode)
  -- mode: nil (unblocked) | "input" (AddInputBlock) | "combat" (ToggleCombatControl + TogglePlayerMove)
  if mode == "combat" and (type(g.ToggleCombatControl) ~= "function" or type(g.TogglePlayerMove) ~= "function") then
    mode = "input"
  end
  local prev = own.blockMode or (own.blocked and "input" or nil)
  if mode == prev then return end
  if prev == "input" then
    if type(g.RemoveInputBlock) == "function" then pcall(g.RemoveInputBlock, { Name = Own.BLOCK }) end
  elseif prev == "combat" then
    if type(g.ClearCombatControlBlock) == "function" then
      pcall(g.ClearCombatControlBlock, Own.BLOCK)
    elseif type(g.ToggleCombatControl) == "function" then
      pcall(g.ToggleCombatControl, Own.COMBAT_KEYS, true, Own.BLOCK)
    end
    if type(g.TogglePlayerMove) == "function" then pcall(g.TogglePlayerMove, true, Own.BLOCK) end
  end
  if mode == "input" then
    if type(g.AddInputBlock) == "function" then pcall(g.AddInputBlock, { Name = Own.BLOCK }) end
  elseif mode == "combat" then
    pcall(g.ToggleCombatControl, Own.COMBAT_KEYS, false, Own.BLOCK)
    pcall(g.TogglePlayerMove, false, Own.BLOCK)
  end
  own.blockMode = mode
  own.blocked = mode ~= nil or nil
  if mode ~= nil and prev == nil then own.paused = own.paused + 1 end
end

-- The time scale of the newest snapshot (room.tm, 1 without), pure.
function Own.timeScale(snap)
  local room = type(snap) == "table" and snap.room or nil
  local tm = type(room) == "table" and tonumber(room.tm) or nil
  if tm and tm == tm and tm >= 0 and tm < 1 then return tm end
  return 1
end

-- Puts the local hero at the snapshot's time scale when it (or the hero) changed.
local function applyTimeScale(own, g, heroId, snap)
  local tm = Own.timeScale(snap)
  if own.timeScaleValue == tm and own.timeScaleHero == heroId then return end
  if type(g.SetThingProperty) ~= "function" then return end
  local ok = pcall(g.SetThingProperty, { Property = "ElapsedTimeMultiplier", Value = tm, ValueChangeType = "Absolute",
    DataValue = false, DestinationId = heroId })
  if ok then
    own.timeScaleValue, own.timeScaleHero = tm, heroId
    own.timeScaleApplied = (own.timeScaleApplied or 0) + 1
  end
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

local function localPresentationActive(view)
  if type(view) ~= "table" then return false end
  local cp = view.cutscenePlay
  if type(cp) == "table" and cp.active ~= nil and not cp.active.cancelled then return true end
  local ri = view.roomIntro
  if type(ri) == "table" and ri.active ~= nil and not ri.active.cancelled then return true end
  return false
end

local function markerAlive(g, id)
  if type(id) ~= "number" or id <= 0 then return false end
  if type(g.IdExists) == "function" then
    local ok, exists = pcall(g.IdExists, { Id = id })
    return ok and exists == true
  end
  return true
end

local function destroyPauseMarker(own, g)
  local id = own.pauseMarker
  own.pauseMarker = nil
  if markerAlive(g, id) and type(g.Destroy) == "function" then
    pcall(g.Destroy, { Id = id })
  end
end

local function ensurePauseMarker(own, g, tx, ty)
  local mx, my = math.floor(tx + 0.5), math.floor(ty + 0.5)
  if markerAlive(g, own.pauseMarker) and type(g.Teleport) == "function" then
    if pcall(g.Teleport, { Id = own.pauseMarker, OffsetX = mx, OffsetY = my }) then
      return own.pauseMarker
    end
  end
  own.pauseMarker = nil
  if type(g.SpawnObstacle) ~= "function" then return nil end
  local ok, id = pcall(g.SpawnObstacle, {
    Name = "InvisibleTarget",
    Group = "Scripting",
    LocationX = mx,
    LocationY = my,
    H2TView = true,
  })
  if ok and type(id) == "number" and id > 0 then
    own.pauseMarker = id
    return id
  end
  return nil
end

local function destroyScriptedMarker(own, g)
  local id = own.scriptedMarker
  local curLoad = type(g) == "table" and type(g.SessionState) == "table" and g.SessionState.MapLoads or nil
  local sameLoad = (curLoad == nil) or (own.scriptedMarkerLoad == curLoad)
  own.scriptedMarker = nil
  own.scriptedMarkerLoad = nil
  if sameLoad and markerAlive(g, id) and type(g.Destroy) == "function" then
    pcall(g.Destroy, { Id = id })
  end
end

local function ensureScriptedMarker(own, g, tx, ty)
  local curLoad = type(g) == "table" and type(g.SessionState) == "table" and g.SessionState.MapLoads or nil
  if own.scriptedMarkerLoad ~= curLoad then
    own.scriptedMarker = nil
    own.scriptedMarkerLoad = curLoad
  end
  local mx, my = math.floor(tx + 0.5), math.floor(ty + 0.5)
  if markerAlive(g, own.scriptedMarker) and type(g.Teleport) == "function" then
    if pcall(g.Teleport, { Id = own.scriptedMarker, OffsetX = mx, OffsetY = my }) then
      return own.scriptedMarker
    end
  end
  own.scriptedMarker = nil
  if type(g.SpawnObstacle) ~= "function" then return nil end
  local ok, id = pcall(g.SpawnObstacle, {
    Name = "InvisibleTarget",
    Group = "Scripting",
    LocationX = mx,
    LocationY = my,
    H2TView = true,
  })
  if ok and type(id) == "number" and id > 0 then
    own.scriptedMarker = id
    own.scriptedMarkerLoad = curLoad
    return id
  end
  return nil
end

local function syncScriptedSpeed(own, g, heroId, speedFactor)
  if type(g) ~= "table" or type(g.SetUnitProperty) ~= "function" then return end
  if own.scriptedSpeedHero ~= heroId or not finite(own.scriptedBaseSpeed) then
    local base = 540
    if type(g.GetUnitDataValue) == "function" then
      local okSp, sp = pcall(g.GetUnitDataValue, { Id = heroId, Property = "Speed" })
      if okSp and finite(sp) and sp >= 100 then
        base = sp
      else
        pcall(g.SetUnitProperty, { Property = "Speed", Value = 540, DestinationId = heroId })
        own.scriptedAppliedSpeed = 540
      end
    end
    own.scriptedBaseSpeed = base
    own.scriptedSpeedHero = heroId
  end
  local targetSpeed = math.max(80, math.floor(own.scriptedBaseSpeed * (speedFactor or 1.0) + 0.5))
  if own.scriptedAppliedSpeed ~= targetSpeed then
    if pcall(g.SetUnitProperty, { Property = "Speed", Value = targetSpeed, DestinationId = heroId }) then
      own.scriptedAppliedSpeed = targetSpeed
    end
  end
end

local function restoreScriptedSpeed(own, g, heroId)
  if type(g) ~= "table" or type(g.SetUnitProperty) ~= "function" then return end
  local base = (own.scriptedSpeedHero == heroId and finite(own.scriptedBaseSpeed) and own.scriptedBaseSpeed >= 100)
    and own.scriptedBaseSpeed or nil
  if base and own.scriptedAppliedSpeed and own.scriptedAppliedSpeed ~= base then
    pcall(g.SetUnitProperty, { Property = "Speed", Value = base, DestinationId = heroId })
  end
  own.scriptedAppliedSpeed = nil
end

local function setScriptedMoveBlock(own, g, active)
  local want = active == true
  if (own.scriptedMoveBlocked == true) == want then return end
  if type(g) == "table" then
    if want and type(g.AddInputBlock) == "function" then
      pcall(g.AddInputBlock, { Name = Own.SCRIPTED_MOVE_BLOCK })
    elseif (not want) and type(g.RemoveInputBlock) == "function" then
      pcall(g.RemoveInputBlock, { Name = Own.SCRIPTED_MOVE_BLOCK })
    end
  end
  own.scriptedMoveBlocked = want or nil
end

local function checkExternalInputAllowed(own, g)
  if type(g) ~= "table" or type(g.IsInputAllowed) ~= "function" then return true end
  if own and own.scriptedMoveBlocked and type(g.RemoveInputBlock) == "function" and type(g.AddInputBlock) == "function" then
    pcall(g.RemoveInputBlock, { Name = Own.SCRIPTED_MOVE_BLOCK })
    local okIn, allowed = pcall(g.IsInputAllowed, {})
    pcall(g.AddInputBlock, { Name = Own.SCRIPTED_MOVE_BLOCK })
    return (not okIn) or (allowed ~= false)
  end
  local okIn, allowed = pcall(g.IsInputAllowed, {})
  return (not okIn) or (allowed ~= false)
end

local function stopScriptedMove(own, g, heroId, keepSelfVel)
  restoreScriptedSpeed(own, g, heroId)
  if not keepSelfVel then
    if type(g.Stop) == "function" then pcall(g.Stop, { Id = heroId }) end
    if type(g.Halt) == "function" then pcall(g.Halt, { Id = heroId }) end
  end
  setScriptedMoveBlock(own, g, false)
  own.scriptedMoving = false
  own.scriptedMoveMode = nil
  own.scriptedLastMoveAng = nil
  own.scriptedGoalX, own.scriptedGoalY = nil, nil
  own.scriptedMoveIssuedAt = nil
  own.scriptedLocoClip = nil
end

local function clearPauseState(own)
  own.pauseMoving = nil
  own.pausePadDriving = nil
  own.pauseAllowPad = nil
  own.pauseDriveMode = "none"
  own.pauseMarker = nil
  own.pauseGoalX, own.pauseGoalY, own.pauseGoalMoving = nil, nil, nil
  own.pauseLeadX, own.pauseLeadY = 0, 0
  own.pauseAuthX, own.pauseAuthY, own.pauseMovedAt = nil, nil, nil
end

local function padDriverReady(padDriver)
  return type(padDriver) == "table" and type(padDriver.ready) == "function"
    and type(padDriver.drive) == "function" and padDriver.ready() == true
end

local function submitPausePad(own, padDriver, mx, my, now)
  if not padDriverReady(padDriver) then return false end
  own.padSeq = (own.padSeq or 0) + 1
  local ok, accepted = pcall(padDriver.drive, mx, my, own.padSeq)
  if ok and accepted then
    own.pausePadSubmits = (own.pausePadSubmits or 0) + 1
    if now then own.pauseNeutralUntil = now + (own.pauseReleaseGrace or Own.PAUSE_RELEASE_GRACE) end
    return true
  end
  return false
end

local function hasBlockingLocalScreen(g)
  if type(g) ~= "table" then return false end
  if g.PlayingTextLines == true then return true end
  if type(g.ActiveScreens) == "table" then
    for name, scr in pairs(g.ActiveScreens) do
      if type(name) == "string" and name ~= "" and name ~= "HUDScreen" and scr ~= nil then
        return true
      end
    end
  end
  return false
end

local function stepScriptedNavGoal(own, g, heroId, now, canDrive)
  if own.scriptedNavCancel then
    own.scriptedNavCancel = nil
    if own.scriptedMoving or own.scriptedMoveBlocked then
      stopScriptedMove(own, g, heroId, false)
    end
  end
  local goal = own.scriptedNavGoal
  if type(goal) ~= "table" then return false end
  if not canDrive then
    if own.scriptedMoving or own.scriptedMoveBlocked then
      stopScriptedMove(own, g, heroId, false)
    end
    own.scriptedNavActiveSeq = nil
    own.scriptedNavCheckAt = nil
    return true
  end
  if type(g.Move) ~= "function" then
    own.scriptedNavGoal = nil
    return false
  end
  local destId, gx, gy = nil, goal.x, goal.y
  if type(goal.targetId) == "number" and markerAlive(g, goal.targetId) then
    destId = goal.targetId
    local tx, ty = location(g, destId)
    if finite(tx) and finite(ty) then gx, gy = tx, ty end
  elseif finite(gx) and finite(gy) then
    destId = ensureScriptedMarker(own, g, gx, gy)
  end
  if not destId then
    own.scriptedNavGoal = nil
    own.scriptedNavActiveSeq = nil
    stopScriptedMove(own, g, heroId, false)
    return true
  end
  local hx, hy = location(g, heroId)
  local dist = nil
  if finite(hx) and finite(hy) and finite(gx) and finite(gy) then
    dist = math.sqrt((gx - hx) * (gx - hx) + (gy - hy) * (gy - hy))
  elseif type(g.GetDistance) == "function" then
    local okD, d = pcall(g.GetDistance, { Id = heroId, DestinationId = destId })
    if okD and finite(d) then dist = d end
  end
  local function finishNavArrival()
    own.scriptedNavGoal = nil
    own.scriptedNavActiveSeq = nil
    own.scriptedNavCheckX, own.scriptedNavCheckY, own.scriptedNavCheckAt = nil, nil, nil
    stopScriptedMove(own, g, heroId, false)
    if type(goal.targetId) == "number" and type(g.AngleTowardTarget) == "function" then
      pcall(g.AngleTowardTarget, { Id = heroId, DestinationId = destId })
    end
  end
  if dist and dist <= goal.successDist then
    finishNavArrival()
    return true
  end
  if own.scriptedNavActiveSeq == goal.seq and finite(hx) and finite(hy) then
    local nearContact = dist and dist <= (goal.successDist + 42)
    local checkWindow = nearContact and 0.22 or 0.45
    if not own.scriptedNavCheckAt then
      own.scriptedNavCheckX, own.scriptedNavCheckY, own.scriptedNavCheckAt = hx, hy, now
    elseif (now - own.scriptedNavCheckAt) >= checkWindow then
      local mdx = hx - (own.scriptedNavCheckX or hx)
      local mdy = hy - (own.scriptedNavCheckY or hy)
      local movedPx = math.sqrt(mdx * mdx + mdy * mdy)
      own.scriptedNavCheckX, own.scriptedNavCheckY, own.scriptedNavCheckAt = hx, hy, now
      if movedPx < 10 then
        if nearContact then
          finishNavArrival()
          return true
        end
        -- Retail EnemyAILogic.lua:1901 adaptive LookAheadMultiplier escalation (2.0 -> 2.5 -> 3.0)
        goal.lookAhead = math.min(3.0, (goal.lookAhead or 2.0) + 0.5)
        own.scriptedNavActiveSeq = nil
      end
    end
  end
  if own.scriptedNavActiveSeq ~= goal.seq then
    setScriptedMoveBlock(own, g, true)
    syncScriptedSpeed(own, g, heroId, 1.0)
    local okMove = pcall(g.Move, {
      Id = heroId,
      DestinationId = destId,
      SuccessDistance = math.max(12, math.floor(goal.successDist - 12)),
      LookAheadMultiplier = goal.lookAhead or 2.0,
    })
    if okMove then
      own.scriptedMoving = true
      own.scriptedMoveMode = "nav_engine"
      own.scriptedNavActiveSeq = goal.seq
      own.scriptedNavCheckX, own.scriptedNavCheckY, own.scriptedNavCheckAt = hx, hy, now
    end
  end
  return true
end

local function stepScriptedLocomotion(own, g, heroId, now, canDrive)
  local sm = own.scriptedDrive == true and own.scriptedMove or nil
  local hasManualIntent = type(sm) == "table" and (
    ((sm.x or 0) * (sm.x or 0) + (sm.y or 0) * (sm.y or 0)) > 0.01
    or type(sm.dashAngle) == "number"
    or (type(own.scriptedFires) == "table" and #own.scriptedFires > 0)
  )
  if hasManualIntent and own.scriptedNavGoal ~= nil then
    own.scriptedNavGoal = nil
    own.scriptedNavActiveSeq = nil
  end
  if not hasManualIntent and (own.scriptedNavGoal ~= nil or own.scriptedNavCancel) then
    if stepScriptedNavGoal(own, g, heroId, now, canDrive) then
      return
    end
  end
  if type(sm) == "table" and canDrive then
    if type(own.scriptedFires) == "table" and #own.scriptedFires > 0 and type(g.FireWeaponFromUnit) == "function" then
      local fires = own.scriptedFires
      own.scriptedFires = {}
      for i = 1, #fires do
        local f = fires[i]
        if type(f) == "table" and type(f.weaponName) == "string" then
          local ang = (type(f.aimAngle) == "number" and finite(f.aimAngle)) and (f.aimAngle % 360) or 0
          faceUnit(g, heroId, ang)
          if f.weaponName == "WeaponBlink" then
            -- Retail dash-cancel clears active weapon root / self-slow windows
            own.scriptedMoveLockUntil = nil
            own.scriptedMoveSlowUntil = nil
            own.scriptedMoveSlowMul = nil
            own.scriptedSelfVelUntil = nil
            local okBlink = pcall(g.FireWeaponFromUnit, { Weapon = "WeaponBlink", Id = heroId, Angle = ang, AutoEquip = true })
            if okBlink then
              own.scriptedBlinkUntil = now + 0.18
              own.scriptedAnimBusyUntil = now + 0.22
              own.scriptedLocoClip = nil
            end
          else
            local pol = type(f.policy) == "table" and f.policy
              or { rootSec = 0.26, slowSec = 0, speedMul = 0, cancelMovement = true, hasSelfVelocity = false }
            -- Obey retail PlayerWeapons.sjson CancelMovement / RootOwnerWhileFiring / BlockMoveInput:
            -- stop prior running inertia BEFORE firing so stationary swings never slide across the floor,
            -- while letting weapons with SelfVelocity (e.g. WeaponStaffBall -610 recoil) play native recoil.
            if pol.cancelMovement or (pol.rootSec or 0) > 0 then
              stopScriptedMove(own, g, heroId, false)
            end
            local okFire = pcall(g.FireWeaponFromUnit, {
              Weapon = f.weaponName,
              Id = heroId,
              Angle = ang,
              AutoEquip = true,
              ClearAllFireRequests = false,
            })
            if okFire then
              if (pol.rootSec or 0) > 0 then
                own.scriptedMoveLockUntil = math.max(own.scriptedMoveLockUntil or 0, now + pol.rootSec)
                own.scriptedAnimBusyUntil = math.max(own.scriptedAnimBusyUntil or 0, now + pol.rootSec)
                if pol.hasSelfVelocity then
                  own.scriptedSelfVelUntil = now + pol.rootSec
                end
              elseif (pol.slowSec or 0) > 0 and (pol.speedMul or 1) < 1 then
                own.scriptedMoveSlowUntil = math.max(own.scriptedMoveSlowUntil or 0, now + pol.slowSec)
                own.scriptedMoveSlowMul = pol.speedMul
                own.scriptedAnimBusyUntil = math.max(own.scriptedAnimBusyUntil or 0, now + 0.18)
              else
                own.scriptedAnimBusyUntil = math.max(own.scriptedAnimBusyUntil or 0, now + 0.20)
              end
              own.scriptedLocoClip = nil
            end
          end
        end
      end
    elseif type(sm.dashAngle) == "number" and type(g.FireWeaponFromUnit) == "function" then
      local ang = sm.dashAngle % 360
      sm.dashAngle = nil
      own.scriptedMoveLockUntil = nil
      own.scriptedMoveSlowUntil = nil
      own.scriptedMoveSlowMul = nil
      own.scriptedSelfVelUntil = nil
      faceUnit(g, heroId, ang)
      local okBlink = pcall(g.FireWeaponFromUnit, { Weapon = "WeaponBlink", Id = heroId, Angle = ang, AutoEquip = true })
      if okBlink then
        own.scriptedBlinkUntil = now + 0.18
        own.scriptedAnimBusyUntil = now + 0.22
        own.scriptedLocoClip = nil
      end
    end
    local blinking = own.scriptedBlinkUntil and now < own.scriptedBlinkUntil
    local moveLocked = own.scriptedMoveLockUntil and now < own.scriptedMoveLockUntil
    local animBusy = own.scriptedAnimBusyUntil and now < own.scriptedAnimBusyUntil
    if moveLocked then
      if own.scriptedMoving then
        local keepVel = (own.scriptedSelfVelUntil ~= nil and now < own.scriptedSelfVelUntil)
        stopScriptedMove(own, g, heroId, keepVel)
      end
    elseif not blinking then
      local mx, my = sm.x or 0, sm.y or 0
      local moveAng = ((mx * mx + my * my) > 0.01) and Phi.angleFromVector(mx, my) or nil
      if moveAng then
        local slowMul = (own.scriptedMoveSlowUntil and now < own.scriptedMoveSlowUntil)
          and (own.scriptedMoveSlowMul or 1.0) or 1.0
        local speedFactor = (sm.sprint and 1.25 or 1.0) * slowMul
        local hx, hy = location(g, heroId)
        local ux, uy = Phi.vectorFromAngle(moveAng)
        -- Drive real C++ Unit::MoveTo via a reusable H2TView InvisibleTarget lead marker
        -- (RoomPresentation.lua:809-840) while holding TogglePlayerMove(false, "H2TScriptedMove")
        -- so physical neutral stick (0,0) does not cancel Unit::MoveTo. Hades II natively plays
        -- StartGraphic -> MoveGraphic (with weapon SwapAnimations, turn lean, & footsteps)
        -- and enforces all obstacle/unit colliders with zero ApplyForce knockback drift.
        if type(g.Move) == "function" and type(g.SpawnObstacle) == "function"
          and finite(hx) and finite(hy) and finite(ux) and finite(uy) then
          setScriptedMoveBlock(own, g, true)
          syncScriptedSpeed(own, g, heroId, speedFactor)
          local moveMag = math.min(1.0, math.sqrt(mx * mx + my * my))
          local leadPx = math.max(54, math.floor(180 * moveMag + 0.5))
          local tx, ty = hx + ux * leadPx, hy + uy * leadPx
          local angChanged = (own.scriptedLastMoveAng == nil) or (Phi.angleDiff(moveAng, own.scriptedLastMoveAng) >= 2.0)
          local remD2 = (finite(own.scriptedGoalX) and finite(own.scriptedGoalY))
            and ((own.scriptedGoalX - hx) * (own.scriptedGoalX - hx) + (own.scriptedGoalY - hy) * (own.scriptedGoalY - hy))
            or 0
          local needIssue = (not own.scriptedMoving)
            or (own.scriptedMoveMode ~= "move")
            or angChanged
            or (remD2 <= (math.max(32, leadPx * 0.52) ^ 2))
            or ((now - (own.scriptedMoveIssuedAt or 0)) >= 0.22)
          if needIssue then
            local marker = ensureScriptedMarker(own, g, tx, ty)
            if marker then
              local okMove = pcall(g.Move, {
                Id = heroId,
                DestinationId = marker,
                SuccessDistance = 6,
                ContinueToGoal = true,
              })
              if okMove then
                own.scriptedMoving = true
                own.scriptedMoveMode = "move"
                own.scriptedLastMoveAng = moveAng
                own.scriptedGoalX, own.scriptedGoalY = tx, ty
                own.scriptedMoveIssuedAt = now
              end
            end
          end
        end
      else
        if own.scriptedMoving or own.scriptedMoveBlocked then
          stopScriptedMove(own, g, heroId, false)
        end
        if type(sm.aimAngle) == "number" and finite(sm.aimAngle) then
          faceUnit(g, heroId, sm.aimAngle % 360)
        end
      end
    end
  elseif own.scriptedMoving or own.scriptedMoveBlocked then
    stopScriptedMove(own, g, heroId, false)
  end
end

local function findNearestLocalUsable(g, hx, hy)
  if type(g) ~= "table" or not finite(hx) or not finite(hy) then return nil end
  local mapState = type(g.MapState) == "table" and g.MapState or {}
  local hasExists = type(g.IdExists) == "function"
  local hasUseable = type(g.IsUseable) == "function"
  local bestObj, bestId, bestD2 = nil, nil, math.huge
  local function scan(tbl, isEnemyTable)
    if type(tbl) ~= "table" then return end
    for oid, obj in pairs(tbl) do
      if type(obj) == "table" then
        local id = obj.ObjectId or (type(oid) == "number" and oid or nil)
        local fn = type(obj.OnUsedFunctionName) == "string" and obj.OnUsedFunctionName ~= "" and obj.OnUsedFunctionName or nil
        local hasUse = (fn ~= nil) or (type(obj.OnUseEvents) == "table")
        if isEnemyTable and (obj.IsDead == true or (fn ~= "UseNPC" and type(obj.NextInteractLines) ~= "table")) then
          hasUse = false
        end
        if type(id) == "number" and id > 0 and hasUse and obj.BlockedByNarrative ~= true and obj.ReadyToUse ~= false then
          local exOk = (not hasExists) or (g.IdExists({ Id = id }) == true)
          local usOk = (not hasUseable) or (g.IsUseable({ Id = id }) ~= false)
          if exOk and usOk then
            local ox, oy = location(g, id)
            if not ox then
              ox, oy = obj.LocationX or obj.X, obj.LocationY or obj.Y
            end
            if finite(ox) and finite(oy) then
              local ux = ox + (finite(obj.InteractOffsetX) and obj.InteractOffsetX or 0)
              local uy = oy + (finite(obj.InteractOffsetY) and obj.InteractOffsetY or 0)
              local reach = (finite(obj.InteractDistance) and obj.InteractDistance or 200) + 40
              local dx, dy = ux - hx, uy - hy
              local d2 = dx * dx + dy * dy
              if d2 <= (reach * reach) and d2 < bestD2 then
                bestObj, bestId, bestD2 = obj, id, d2
              end
            end
          end
        end
      end
    end
  end
  scan(mapState.ActiveObstacles, false)
  scan(g.ActiveEnemies, true)
  scan(mapState.WeaponKits, false)
  scan(mapState.OfferedExitDoors, false)
  scan(g.LootObjects, false)
  return bestObj, bestId
end

-- Pure-player scripted locomotion & retail OnUsed interaction in Crossroads local mode (D068 / D137).
function Own.driveScriptedLocal(own, g, heroId, now, heroTable)
  if type(own) ~= "table" or type(g) ~= "table" or type(heroId) ~= "number" or heroId <= 0 then return end
  local screenBlocked = hasBlockingLocalScreen(g)
  local inputAllowed = checkExternalInputAllowed(own, g)
  local canDrive = inputAllowed and (not screenBlocked) and (not own.blocked)
  stepScriptedLocomotion(own, g, heroId, now, canDrive)
  local wantInteract = own.scriptedInteract == true
  own.scriptedInteract = nil
  own.scriptedGift = nil
  if wantInteract and canDrive and type(g.thread) == "function" and type(g.CallFunctionName) == "function" then
    local hx, hy = location(g, heroId)
    own.localX, own.localY = hx, hy
    own.localA = unitFacing(g, heroId)
    local usee, useeId = findNearestLocalUsable(g, hx, hy)
    if usee and useeId then
      own.scriptedNavGoal = nil
      own.scriptedNavActiveSeq = nil
      stopScriptedMove(own, g, heroId, false)
      if type(g.AngleTowardTarget) == "function" then
        pcall(g.AngleTowardTarget, { Id = heroId, DestinationId = useeId })
      end
      g.thread(function()
        if usee.UnuseableWhenDead and usee.IsDead then return end
        if not usee.ManualRecordUse and useeId ~= nil and type(g.RecordUse) == "function" then
          g.RecordUse(useeId, usee.Name)
        end
        if g.SessionMapState and g.SessionMapState.SprintActive and g.SessionMapState.WaitUntilAutoSprintInput
          and type(g.EndAutoSprint) == "function" then
          g.EndAutoSprint({ Halt = true, EndWeapon = true })
        end
        if type(g.RunEventsGeneric) == "function" then g.RunEventsGeneric(usee.OnUseEvents, usee) end
        local eligible = (usee.OnUsedGameStateRequirements == nil)
          or (type(g.IsGameStateEligible) ~= "function")
          or g.IsGameStateEligible(usee, usee.OnUsedGameStateRequirements)
        if eligible then
          if usee.DisableOnUse and type(g.UseableOff) == "function" then g.UseableOff({ Id = useeId }) end
          if usee.UseSound ~= nil and type(g.PlaySound) == "function" then g.PlaySound({ Name = usee.UseSound, Id = useeId }) end
          if usee.ShakeSelf ~= nil and type(g.Shake) == "function" then g.Shake({ Id = useeId, Distance = 2, Speed = 300, Duration = 0.15 }) end
          if usee.OnUsedVoiceLines ~= nil and type(g.PlayVoiceLines) == "function" then g.thread(g.PlayVoiceLines, usee.OnUsedVoiceLines, true) end
          if usee.OnUsedGlobalVoiceLines ~= nil and type(g.GlobalVoiceLines) == "table" and type(g.PlayVoiceLines) == "function" then
            g.thread(g.PlayVoiceLines, g.GlobalVoiceLines[usee.OnUsedGlobalVoiceLines], true)
          end
          if usee.OnUsedFunctionName ~= nil then
            g.CallFunctionName(usee.OnUsedFunctionName, usee, usee.OnUsedFunctionArgs, heroTable)
          end
          if usee.NotifyName ~= nil and type(g.notifyExistingWaiters) == "function" then
            g.notifyExistingWaiters(usee.NotifyName)
          end
        elseif usee.OnUsedFailedPresentation ~= nil then
          g.CallFunctionName(usee.OnUsedFailedPresentation, usee, usee.OnUsedFailedPresentationArgs, heroTable)
        end
      end)
    end
  else
    local hx, hy = location(g, heroId)
    own.localX, own.localY = hx, hy
    own.localA = unitFacing(g, heroId)
  end
end

local function stopPauseMove(own, g, heroId, destroyMarker, padDriver, now)
  if own.pausePadDriving then
    submitPausePad(own, padDriver, 0, 0, now)
    own.pausePadDriving = nil
    own.pauseMoving = nil
    own.pauseDriveMode = "none"
    if heroId ~= nil and type(g.Stop) == "function" then
      pcall(g.Stop, { Id = heroId })
    end
  elseif own.pauseMoving then
    own.pauseMoving = nil
    own.pauseDriveMode = "none"
    if heroId ~= nil and type(g.Stop) == "function" then
      pcall(g.Stop, { Id = heroId })
    end
  end
  own.pauseGoalX, own.pauseGoalY, own.pauseGoalMoving = nil, nil, nil
  own.pauseLeadX, own.pauseLeadY = 0, 0
  if destroyMarker then
    own.pauseAllowPad = nil
    destroyPauseMarker(own, g)
    own.pauseAuthX, own.pauseAuthY, own.pauseMovedAt = nil, nil, nil
  end
end

local function startPauseMove(own, g, heroId, tx, ty, continueToGoal, reason)
  own.fallbacks = own.fallbacks or Fallback.newBucket()
  local successDist = own.pauseMoveSuccessDist or Own.PAUSE_MOVE_SUCCESS
  if type(g.Move) == "function" and type(g.SpawnObstacle) == "function" then
    local marker = ensurePauseMarker(own, g, tx, ty)
    if marker then
      local ok = pcall(g.Move, {
        Id = heroId,
        DestinationId = marker,
        SuccessDistance = successDist,
        ContinueToGoal = continueToGoal == true,
      })
      if ok then
        own.pauseMoving = true
        own.pauseMoves = (own.pauseMoves or 0) + 1
        if own.pauseDriveMode ~= "move_fallback" then
          Fallback.record(own.fallbacks, "own_pause_drive_move_fallback", tostring(reason or "pad_unavailable"))
        end
        own.pauseDriveMode = "move_fallback"
        return true
      end
    end
  end
  -- D136 F4: explicit fallback when neither localPad nor engine Move/SpawnObstacle are available.
  if type(g.Teleport) == "function" then
    Fallback.record(own.fallbacks, "own_pause_drive_teleport_fallback", tostring(reason or "move_unavailable"))
    own.pauseDriveMode = "teleport_fallback"
    pcall(g.Teleport, { Id = heroId, OffsetX = tx, OffsetY = ty })
  else
    Fallback.record(own.fallbacks, "own_pause_drive_teleport_unavailable", tostring(reason or "teleport_unavailable"))
    own.pauseDriveMode = "teleport_unavailable"
  end
  return false
end

function Own.release(own, g, padDriver, heroId, now)
  if type(own) ~= "table" or type(g) ~= "table" then return end
  if own.pauseMoving or own.pausePadDriving or own.pauseMarker then
    stopPauseMove(own, g, heroId, true, padDriver, now)
  end
  if (own.scriptedMoving or own.scriptedMoveBlocked) and type(heroId) == "number" then
    stopScriptedMove(own, g, heroId, false)
  else
    setScriptedMoveBlock(own, g, false)
  end
  own.scriptedNavGoal = nil
  own.scriptedNavActiveSeq = nil
  destroyScriptedMarker(own, g)
  clearPauseState(own)
  own.pausedBy = nil
  block(own, g, nil)
end

-- Per draw frame after View.update. snap is the newest whole snapshot of the
-- current room (nil while none), heroId the local hero, hudWriter the HUD
-- writer (Game:ApplyOwnHud), padDriver optional { ready, drive } for 60Hz
-- closed-loop localPad pause tracking. g gives GetLocation, Teleport, Move/Stop/
-- SpawnObstacle/Destroy/IdExists (fallback pause locomotion), the input block
-- functions and SetThingProperty (the time scale).
function Own.frame(own, g, now, snap, seat, heroId, menuOpen, view, hudWriter, padDriver)
  local dt = own.lastFrame and math.max(0, now - own.lastFrame) or 0
  own.lastFrame = now
  if view then
    -- A new room instance or alignment: the old records are another frame.
    if view.alignedInst ~= own.alignedInst or view.alignments ~= own.alignments then
      own.alignedInst, own.alignments = view.alignedInst, view.alignments
      setScriptedMoveBlock(own, g, false)
      destroyScriptedMarker(own, g)
      clearPauseState(own)
      Own.clear(own)
    end
    -- The authority damaged this seat (ev2 dmg on its key, client/view.lua).
    if (view.ownHits or 0) ~= (own.seenHits or 0) then
      own.seenHits = view.ownHits
      own.hitUntil, own.hits = now + (own.hitHold or Own.HIT_HOLD), (own.hits or 0) + 1
    end
  end
  if type(heroId) ~= "number" then return end
  own.nativeLocomotion = (type(g) == "table" and type(g.Move) == "function" and type(g.SpawnObstacle) == "function") or nil
  if type(own.pendingReboundPose) == "table" and type(snap) == "table" and type(snap.room) == "table" then
    local rp = own.pendingReboundPose
    own.pendingReboundPose = nil
    if rp.roomInst == snap.room.inst and finite(rp.x) and finite(rp.y) then
      local cx, cy = location(g, heroId)
      if not cx or ((rp.x - cx) * (rp.x - cx) + (rp.y - cy) * (rp.y - cy)) > (16 * 16) then
        if type(g.Halt) == "function" then pcall(g.Halt, { Id = heroId }) end
        if type(g.Stop) == "function" then pcall(g.Stop, { Id = heroId }) end
        if type(g.Teleport) == "function" then
          pcall(g.Teleport, { Id = heroId, OffsetX = rp.x, OffsetY = rp.y })
        end
      end
    end
  end
  -- D137 engine-native scripted/AI character locomotion: drive the local hero through Hades II's
  -- C++ Unit::Move / Unit::Stop / FireWeaponFromUnit("WeaponBlink") character navigation layer
  -- (never raw ApplyForce knockback impulses or UI Move(Angle) tweens).
  stepScriptedLocomotion(own, g, heroId, now,
    (not menuOpen) and (not own.blocked) and type(snap) == "table" and type(snap.room) == "table")
  own.scriptedInteract = nil
  own.scriptedGift = nil
  local x, y = location(g, heroId)
  own.localX, own.localY = x, y
  own.localA = unitFacing(g, heroId)
  if own.predictor and type(snap) == "table" and snap ~= own.snap then
    own.predictor:setAckSnapTick(snap.tick or 0)
    if type(snap.ents) == "table" then own.predictor:syncTargets(snap.ents) end
    -- Note: visual D100 `ent.tp` is distinct from Adjudicate's authority `tpEpoch`
    -- (which is synchronized strictly via Lane 0 `E_POSE` rebounds & `setRoomContext`).
  end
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
    applyTimeScale(own, g, heroId, snap)
    local ent, hud, ack = Own.authority(snap, seat)
    own.snapsSeen = own.snapsSeen + 1
    Own.authActions(own, ent)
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
      local cutsceneCombat = (action.reason == "blocked" or action.reason == "down") and isCutsceneCombatOnly(hud, view)
      local restMode = (menuOpen == true or cutsceneCombat) and "combat" or "input"
      Own.clear(own)
      own.lastTp = action.tp or 0
      local prevAuthX, prevAuthY = own.pauseAuthX, own.pauseAuthY
      local authDx = prevAuthX ~= nil and (action.x - prevAuthX) or 0
      local authDy = prevAuthY ~= nil and (action.y - prevAuthY) or 0
      local authStep = math.sqrt(authDx * authDx + authDy * authDy)
      local authMoved = prevAuthX ~= nil and authStep > 1.0
      own.pauseAuthX, own.pauseAuthY = action.x, action.y
      if authMoved then
        own.pauseMovedAt = now
        local leadGain = own.pauseLeadGain or Own.PAUSE_LEAD_GAIN
        local lead = math.min(own.pauseLeadMax or Own.PAUSE_LEAD_MAX, authStep * leadGain)
        own.pauseLeadX = (authDx / authStep) * lead
        own.pauseLeadY = (authDy / authStep) * lead
      else
        own.pauseLeadX, own.pauseLeadY = 0, 0
      end
      local localPres = localPresentationActive(view)
      local usePad = (action.reason == "blocked") and not menuOpen and not localPres and not cutsceneCombat and padDriverReady(padDriver)
      own.pauseAllowPad = usePad or nil
      local drive = Own.pauseDrive(own, x, y, action, localPres)
      if drive.dist and drive.kind ~= "snap" and drive.kind ~= "local_pres" then
        if drive.dist > (own.pauseMaxErr or 0) then own.pauseMaxErr = drive.dist end
      end
      local settleGrace = own.pauseSettleGrace or Own.PAUSE_SETTLE_GRACE
      local pauseTurn = own.pauseTurn or Own.PAUSE_TURN
      if drive.kind == "snap" then
        block(own, g, restMode)
        stopPauseMove(own, g, heroId, false, padDriver, now)
        if drive.dist > 0.5 then
          g.Teleport({ Id = heroId, OffsetX = drive.x, OffsetY = drive.y })
        end
      elseif drive.kind == "move" then
        own.pauseGoalX, own.pauseGoalY, own.pauseGoalMoving = drive.x, drive.y, authMoved
        if not usePad then
          block(own, g, restMode)
          local fbReason = menuOpen and "menu_open" or (cutsceneCombat and "cutscene_combat" or (action.reason ~= "blocked" and tostring(action.reason) or "pad_unavailable"))
          startPauseMove(own, g, heroId, drive.x, drive.y, authMoved, fbReason)
        else
          -- Driven once per frame (60Hz) by the closed-loop localPad block below.
          block(own, g, "pad_drive")
        end
      elseif drive.kind == "stop" then
        own.pauseGoalX, own.pauseGoalY, own.pauseGoalMoving = action.x, action.y, authMoved
        if not authMoved or not own.pauseMovedAt or (now - own.pauseMovedAt) >= settleGrace then
          stopPauseMove(own, g, heroId, false, padDriver, now)
          block(own, g, restMode)
        elseif not usePad then
          block(own, g, restMode)
        end
      elseif drive.kind == "local_pres" then
        block(own, g, restMode)
        stopPauseMove(own, g, heroId, false, padDriver, now)
      else
        block(own, g, restMode)
      end
      if action.reason ~= "down" and not own.pauseMoving and not localPres and finite(own.authA) then
        local a = unitFacing(g, heroId)
        if a == nil or math.abs(Own.turn(a, own.authA)) > pauseTurn then
          if faceUnit(g, heroId, own.authA % 360) then own.turns = own.turns + 1 end
        end
      end
    else
      if own.blocked or own.pauseMoving or own.pausePadDriving or own.pauseMarker then
        if own.rx ~= 0 or own.ry ~= 0 then
          moveBy(g, heroId, own.rx, own.ry)
          own.rx, own.ry, own.rt = 0, 0, 0
        end
        stopPauseMove(own, g, heroId, true, padDriver, now)
      end
      block(own, g, nil)
      if action.kind == "skip" then own.skipped = own.skipped + 1 end
      local jx, jy, ax, ay = Own.schedule(own, action)
      if ax and ay then
        own.history, own.order = {}, {}
        g.Teleport({ Id = heroId, OffsetX = ax, OffsetY = ay })
      elseif jx then
        moveBy(g, heroId, jx, jy)
      end
      if action.turn and finite(own.authA) then
        local a = unitFacing(g, heroId)
        if a and math.abs(Own.turn(a, own.authA)) > own.turn then
          if faceUnit(g, heroId, own.authA % 360) then own.turns = own.turns + 1 end
        end
      end
    end
  end
  local mx, my = Own.step(own, dt)
  if mx ~= 0 or my ~= 0 then moveBy(g, heroId, mx, my) end
  -- D125: per-frame (60Hz) closed-loop localPad proportional tracking while
  -- authority pauses/drives this seat, keeping dual-window error minimal with
  -- genuine retail MelinoeRun velocity and zero overshoot/slide.
  local pauseDeadzone = own.pauseDeadzone or Own.PAUSE_DEADZONE
  local pauseFullStickDist = own.pauseFullStickDist or Own.PAUSE_FULL_STICK_DIST
  local settleGrace = own.pauseSettleGrace or Own.PAUSE_SETTLE_GRACE
  local pauseTurn = own.pauseTurn or Own.PAUSE_TURN
  if own.blocked and own.pauseAllowPad and x and y and finite(own.pauseGoalX) and finite(own.pauseGoalY) and padDriverReady(padDriver) then
    local leadActive = own.pauseGoalMoving and own.pauseMovedAt and (now - own.pauseMovedAt) < 0.07
    local targetX = own.pauseGoalX + (leadActive and (own.pauseLeadX or 0) or 0)
    local targetY = own.pauseGoalY + (leadActive and (own.pauseLeadY or 0) or 0)
    local rawDx, rawDy = own.pauseGoalX - x, own.pauseGoalY - y
    local rawDist = math.sqrt(rawDx * rawDx + rawDy * rawDy)
    if rawDist > (own.pauseMaxErr or 0) then own.pauseMaxErr = rawDist end
    local pdx, pdy = targetX - x, targetY - y
    local pdist = math.sqrt(pdx * pdx + pdy * pdy)
    if pdist > pauseDeadzone and rawDist <= own.threshold then
      block(own, g, "pad_drive")
      local minStick = own.pauseMinStick or Own.PAUSE_MIN_STICK
      local mag = math.min(1.0, math.max(minStick, pdist / pauseFullStickDist))
      if submitPausePad(own, padDriver, (pdx / pdist) * mag, (pdy / pdist) * mag, now) then
        if not own.pausePadDriving then own.pauseMoves = (own.pauseMoves or 0) + 1 end
        own.pausePadDriving = true
        own.pauseMoving = true
        own.pauseDriveMode = "local_pad"
      end
    elseif rawDist <= pauseDeadzone then
      if own.pausePadDriving then
        submitPausePad(own, padDriver, 0, 0, now)
        own.pausePadDriving = nil
        own.pauseMoving = nil
        own.pauseDriveMode = "none"
        if (not own.pauseGoalMoving or not own.pauseMovedAt or (now - own.pauseMovedAt) >= settleGrace) and type(g.Stop) == "function" then
          pcall(g.Stop, { Id = heroId })
        end
      end
      if not own.pauseGoalMoving or not own.pauseMovedAt or (now - own.pauseMovedAt) >= settleGrace then
        block(own, g, "input")
        if finite(own.authA) then
          local a = unitFacing(g, heroId)
          if a == nil or math.abs(Own.turn(a, own.authA)) > pauseTurn then
            if faceUnit(g, heroId, own.authA % 360) then own.turns = own.turns + 1 end
          end
        end
      end
    end
  elseif own.blocked and own.pauseMoving and x and y and finite(own.pauseGoalX) and finite(own.pauseGoalY) then
    local pdx, pdy = own.pauseGoalX - x, own.pauseGoalY - y
    local pdist = math.sqrt(pdx * pdx + pdy * pdy)
    if pdist <= pauseDeadzone and (not own.pauseGoalMoving or not own.pauseMovedAt or (now - own.pauseMovedAt) >= settleGrace) then
      stopPauseMove(own, g, heroId, false, padDriver)
    end
  end
end

local function fmt(v, f)
  if v == nil then return "none" end
  return (f or "%.1f"):format(v)
end

function Own.steady(own, now)
  return own.lastInputAt == nil or (not own.segments and now - own.lastInputAt >= (own.steadyIdle or Own.STEADY))
end

function Own.lines(own, now, lines)
  local errs = own.errors
  local ex, ey
  if own.localX and own.authX then ex, ey = own.localX - own.authX, own.localY - own.authY end
  local hl, ha = own.hudLocal or {}, own.hudAuthority or {}
  lines[#lines + 1] = ("ownSeat run=%s local=%s,%s authority=%s,%s authTick=%s ack=%s err=%s errNow=%s samples=%d errMedian=%s errP95=%s errMax=%s smooth=%d snap=%d pause=%d skipped=%d pausedBy=%s blocked=%s steady=%s threshold=%s deadband=%s smoothSeconds=%s hudLocalHp=%s hudAuthHp=%s hudLocalMhp=%s hudAuthMhp=%s hudLocalMp=%s hudAuthMp=%s hudLocalMmp=%s hudAuthMmp=%s hudTooltip=%s hudWrites=%d hits=%d tpSnaps=%d lastTp=%d pauseMoves=%d pauseMoving=%s pausePadSubmits=%d pauseMaxErr=%s pauseDriveMode=%s"):format(
    tostring(own.run or "none"), fmt(own.localX), fmt(own.localY), fmt(own.authX), fmt(own.authY),
    tostring(own.authTick or "none"), tostring(own.ack or "none"), fmt(own.lastErr, "%.2f"),
    ex and ("%.2f"):format(math.sqrt(ex * ex + ey * ey)) or "none",
    own.samples, fmt(Own.percentile(errs, 0.5), "%.2f"), fmt(Own.percentile(errs, 0.95), "%.2f"),
    fmt(Own.percentile(errs, 1), "%.2f"), own.smoothed, own.snapped, own.paused, own.skipped,
    tostring(own.pausedBy or "none"), tostring(own.blocked == true), tostring(Own.steady(own, now)),
    tostring(own.threshold), tostring(own.deadband), tostring(own.smooth),
    tostring(hl.hp), tostring(ha.hp), tostring(hl.mhp), tostring(ha.mhp), tostring(hl.mp), tostring(ha.mp),
    tostring(hl.mmp), tostring(ha.mmp), tostring(hl.tooltip), own.hudWrites or 0, own.hits or 0,
    own.tpSnaps or 0, own.lastTp or 0, own.pauseMoves or 0, tostring(own.pauseMoving == true),
    own.pausePadSubmits or 0, fmt(own.pauseMaxErr or 0, "%.2f"), tostring(own.pauseDriveMode or "none"))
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
  local function fires(map)
    local list = {}
    for w, n in pairs(map) do list[#list + 1] = w .. ":" .. n end
    table.sort(list)
    return #list > 0 and table.concat(list, ",") or "none"
  end
  local match, actions = Own.actionMatch(own.localFires, own.authFires)
  local unsupported = {}
  local pad = own.padEdges and own.padEdges.stats
  for name, n in pairs(pad and pad.unsupported or {}) do unsupported[#unsupported + 1] = name .. ":" .. n end
  table.sort(unsupported)
  lines[#lines + 1] = ("ownActions run=%s local=%s authority=%s match=%.3f presence=%.3f actions=%d snaps=%d padTaps=%d padExpanded=%d padWaits=%d padResets=%d padUnsupported=%s"):format(
    tostring(own.run or "none"), fires(own.localFires), fires(own.authFires), match,
    Own.actionPresence(own.localFires, own.authFires), actions, own.snapsSeen,
    pad and pad.taps or 0, pad and pad.expanded or 0, pad and pad.waits or 0, pad and pad.resets or 0,
    #unsupported > 0 and table.concat(unsupported, ",") or "none")
  lines[#lines + 1] = ("ownTimeScale value=%s applied=%d"):format(tostring(own.timeScaleValue or 1), own.timeScaleApplied or 0)
  lines[#lines + 1] = Fallback.line(own.fallbacks, "ownFallbacks")
end

return Own
