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
-- * CLI (test package, test/own_input.lua): a script of input segments; the
--   same sample is submitted to the local stock pad sampler
--   (hack/host_input.lua) and sent to the authority with its seq.
--
-- The functions without `g` are pure and tested offline (tests/own_seat.lua).

local Aim = import("hack/aim.lua")
local Migrate = import("migrate.lua")

local Own = {
  THRESHOLD = 96, -- units; config.ownSnapThreshold
  DEADBAND = 4, -- units; config.ownDeadband
  SMOOTH = 0.1, -- seconds; config.ownSmoothSeconds
  HIT_HOLD = 0.5, -- seconds after an authority dmg on the seat: errors snap
  HISTORY = 256, -- seq records kept
  SAMPLES = 4096, -- error samples kept per run for the percentiles
  STEADY = 1.0, -- seconds without input before the steady state (kept by D079: the definition of
               -- "the player is idle" for the steady-state error readback, not a completion test)
  TURN = 20, -- degrees; config.ownTurnThreshold: facing errors above it turn the local hero
  PAUSE_DEADZONE = 10, -- px: stop physical pause locomotion within this radius of authority target (matches Puppet.HERO_MOVE_DEADZONE)
  PAUSE_FULL_STICK_DIST = 28, -- px: full proportional drive distance (matches Puppet.HERO_FULL_STICK_DIST)
  PAUSE_MOVE_SUCCESS = 6, -- px: engine Move() SuccessDistance while tracking authority pause marker
  PAUSE_SETTLE_GRACE = 0.08, -- seconds after last authority movement before braking inside deadzone
  PAUSE_TURN = 2.0, -- degrees; keep settled paused hero aligned with authority facing
  BLOCK = "H2TOwnSeat",
  -- D093: combat/movement controls frozen during a cutscene barrier without
  -- AddInputBlock so UI exit interactions (Skip Cutscene button) remain live.
  COMBAT_KEYS = { "Use", "Move", "Rush", "Shout", "Assist", "Attack1", "Attack2", "Attack3", "AutoLock", "Gift", "Emote", "Reload" },
}
Own.STATE_SCHEMA = 1 -- resident state schema (src/reload.lua): the own seat state (Own.migrate fills new fields)

local function finite(v) return type(v) == "number" and v == v and math.abs(v) < math.huge end

function Own.new(config)
  config = config or {}
  local own = {
    threshold = tonumber(config.ownSnapThreshold) or Own.THRESHOLD,
    deadband = tonumber(config.ownDeadband) or Own.DEADBAND,
    smooth = tonumber(config.ownSmoothSeconds) or Own.SMOOTH,
    turn = tonumber(config.ownTurnThreshold) or Own.TURN,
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
  own.tpSnaps, own.pauseMoves = 0, 0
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
  own.rx, own.ry, own.rt = 0, 0, 0
  own.lastAck = nil
  own.lastTp = 0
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
    if #list > Own.SAMPLES then table.remove(list, 1) end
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
  if dist > Own.PAUSE_DEADZONE then
    local ux, uy = dx / dist, dy / dist
    local mag = math.min(1.0, dist / Own.PAUSE_FULL_STICK_DIST)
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
  -- mode: nil (unblocked) | "input" (AddInputBlock) | "combat" (ToggleCombatControl + TogglePlayerMove only)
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

local function clearPauseState(own)
  own.pauseMoving = nil
  own.pauseMarker = nil
  own.pauseGoalX, own.pauseGoalY, own.pauseGoalMoving = nil, nil, nil
  own.pauseAuthX, own.pauseAuthY, own.pauseMovedAt = nil, nil, nil
end

local function stopPauseMove(own, g, heroId, destroyMarker)
  if own.pauseMoving then
    own.pauseMoving = nil
    if type(g.Stop) == "function" then
      pcall(g.Stop, { Id = heroId })
    end
  end
  own.pauseGoalX, own.pauseGoalY, own.pauseGoalMoving = nil, nil, nil
  if destroyMarker then
    destroyPauseMarker(own, g)
    own.pauseAuthX, own.pauseAuthY, own.pauseMovedAt = nil, nil, nil
  end
end

local function startPauseMove(own, g, heroId, tx, ty, continueToGoal)
  if type(g.Move) == "function" and type(g.SpawnObstacle) == "function" then
    local marker = ensurePauseMarker(own, g, tx, ty)
    if marker then
      local ok = pcall(g.Move, {
        Id = heroId,
        DestinationId = marker,
        SuccessDistance = Own.PAUSE_MOVE_SUCCESS,
        ContinueToGoal = continueToGoal == true,
      })
      if ok then
        own.pauseMoving = true
        own.pauseMoves = (own.pauseMoves or 0) + 1
        return true
      end
    end
  end
  -- Minimal engine-double fallback when Move/SpawnObstacle are not provided.
  if type(g.Teleport) == "function" then
    pcall(g.Teleport, { Id = heroId, OffsetX = tx, OffsetY = ty })
  end
  return false
end

-- Per draw frame after View.update. snap is the newest whole snapshot of the
-- current room (nil while none), heroId the local hero, hudWriter the HUD
-- writer (Game:ApplyOwnHud). g gives GetLocation, Teleport, Move/Stop/
-- SpawnObstacle/Destroy/IdExists (physical pause locomotion), the input block
-- functions and SetThingProperty (the time scale).
function Own.frame(own, g, now, snap, seat, heroId, menuOpen, view, hudWriter)
  local dt = own.lastFrame and math.max(0, now - own.lastFrame) or 0
  own.lastFrame = now
  if view then
    -- A new room instance or alignment: the old records are another frame.
    if view.alignedInst ~= own.alignedInst or view.alignments ~= own.alignments then
      own.alignedInst, own.alignments = view.alignedInst, view.alignments
      clearPauseState(own)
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
      local mode = ((action.reason == "blocked" or action.reason == "down") and isCutsceneCombatOnly(hud, view)) and "combat" or "input"
      block(own, g, mode)
      Own.clear(own)
      own.lastTp = action.tp or 0
      local authMoved = own.pauseAuthX ~= nil and (math.abs(action.x - own.pauseAuthX) > 1.0 or math.abs(action.y - own.pauseAuthY) > 1.0)
      own.pauseAuthX, own.pauseAuthY = action.x, action.y
      if authMoved then own.pauseMovedAt = now end
      local localPres = localPresentationActive(view)
      local drive = Own.pauseDrive(own, x, y, action, localPres)
      if drive.kind == "snap" then
        stopPauseMove(own, g, heroId, false)
        if drive.dist > 0.5 then
          g.Teleport({ Id = heroId, OffsetX = drive.x, OffsetY = drive.y })
        end
      elseif drive.kind == "move" then
        own.pauseGoalX, own.pauseGoalY, own.pauseGoalMoving = drive.x, drive.y, authMoved
        startPauseMove(own, g, heroId, drive.x, drive.y, authMoved)
      elseif drive.kind == "stop" then
        if not authMoved or not own.pauseMovedAt or (now - own.pauseMovedAt) >= Own.PAUSE_SETTLE_GRACE then
          stopPauseMove(own, g, heroId, false)
        end
      elseif drive.kind == "local_pres" then
        stopPauseMove(own, g, heroId, false)
      end
      if action.reason ~= "down" and not own.pauseMoving and not localPres and finite(own.authA) then
        local a = Aim.facing(g, heroId)
        if a == nil or math.abs(Own.turn(a, own.authA)) > Own.PAUSE_TURN then
          if Aim.face(g, heroId, own.authA % 360) then own.turns = own.turns + 1 end
        end
      end
    else
      if own.blocked or own.pauseMoving or own.pauseMarker then
        if own.rx ~= 0 or own.ry ~= 0 then
          moveBy(g, heroId, own.rx, own.ry)
          own.rx, own.ry, own.rt = 0, 0, 0
        end
        stopPauseMove(own, g, heroId, true)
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
        local a = Aim.facing(g, heroId)
        if a and math.abs(Own.turn(a, own.authA)) > own.turn then
          if Aim.face(g, heroId, own.authA % 360) then own.turns = own.turns + 1 end
        end
      end
    end
  end
  local mx, my = Own.step(own, dt)
  if mx ~= 0 or my ~= 0 then moveBy(g, heroId, mx, my) end
  if own.blocked and own.pauseMoving and x and y and finite(own.pauseGoalX) and finite(own.pauseGoalY) then
    local pdx, pdy = own.pauseGoalX - x, own.pauseGoalY - y
    local pdist = math.sqrt(pdx * pdx + pdy * pdy)
    if pdist <= Own.PAUSE_DEADZONE and (not own.pauseGoalMoving or not own.pauseMovedAt or (now - own.pauseMovedAt) >= Own.PAUSE_SETTLE_GRACE) then
      stopPauseMove(own, g, heroId, false)
    end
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
  lines[#lines + 1] = ("ownSeat run=%s local=%s,%s authority=%s,%s authTick=%s ack=%s err=%s errNow=%s samples=%d errMedian=%s errP95=%s errMax=%s smooth=%d snap=%d pause=%d skipped=%d pausedBy=%s blocked=%s steady=%s threshold=%s deadband=%s smoothSeconds=%s hudLocalHp=%s hudAuthHp=%s hudLocalMhp=%s hudAuthMhp=%s hudLocalMp=%s hudAuthMp=%s hudLocalMmp=%s hudAuthMmp=%s hudTooltip=%s hudWrites=%d hits=%d tpSnaps=%d lastTp=%d pauseMoves=%d pauseMoving=%s"):format(
    tostring(own.run or "none"), fmt(own.localX), fmt(own.localY), fmt(own.authX), fmt(own.authY),
    tostring(own.authTick or "none"), tostring(own.ack or "none"), fmt(own.lastErr, "%.2f"),
    ex and ("%.2f"):format(math.sqrt(ex * ex + ey * ey)) or "none",
    own.samples, fmt(Own.percentile(errs, 0.5), "%.2f"), fmt(Own.percentile(errs, 0.95), "%.2f"),
    fmt(Own.percentile(errs, 1), "%.2f"), own.smoothed, own.snapped, own.paused, own.skipped,
    tostring(own.pausedBy or "none"), tostring(own.blocked == true), tostring(Own.steady(own, now)),
    tostring(own.threshold), tostring(own.deadband), tostring(own.smooth),
    tostring(hl.hp), tostring(ha.hp), tostring(hl.mhp), tostring(ha.mhp), tostring(hl.mp), tostring(ha.mp),
    tostring(hl.mmp), tostring(ha.mmp), tostring(hl.tooltip), own.hudWrites or 0, own.hits or 0,
    own.tpSnaps or 0, own.lastTp or 0, own.pauseMoves or 0, tostring(own.pauseMoving == true))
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
end

return Own
