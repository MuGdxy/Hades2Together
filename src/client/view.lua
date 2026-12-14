-- Guest view v2: presents the authority's snap2/ev2 stream with puppets.
--
-- Remote entities are interpolated on the authority clock `time`; the render
-- time trails the newest snapshot by View.DELAY_PERIODS snapshot periods.
-- Clips are derived from the snapshot state and the stock data
-- (client/present.lua, D041); ev2 records play when the render timeline
-- reaches their tick and only decorate: an anim the state already carries is
-- ignored, other anim/proj events are the fallback. The local
-- stock hero stays the seat's own character; client/own_seat.lua predicts and
-- reconciles it, this module aligns it once per room instance and records the
-- distance to the authority position of this seat.
-- Message fields: docs/research/guest-render.md §9 and docs/view-protocol.md
-- (ack/hud are arrays of length maxPlayers; a large snap2 comes in parts).

local Migrate = import("migrate.lua")
local okCfg, Config = pcall(import, "config.lua")
Config = (okCfg and type(Config) == "table") and Config or nil
local MpApi = import("multiplayer/mp_api.lua")
local Fallback = MpApi.Fallback
local Messages = import("protocol/messages.lua")
local NetBudget = import("protocol/net_budget.lua")
local Puppet = import("hack/puppet.lua")
local Present = import("client/present.lua")
local Gate = import("hack/guest_gate.lua")
local ExitPrompt = import("client/exit_prompt.lua")
local HubLocal = import("client/hub_local.lua")
local Camera = import("multiplayer/camera.lua")
local CameraWindow = import("hack/camera.lua")
local WalletHud = import("client/wallet_hud.lua")
local SeatWallet = import("multiplayer/seat_wallet.lua")
local DialogueView = import("client/dialogue_view.lua")
local TalkLocal = import("client/talk_local.lua")
local SeatUplink = import("client/seat_uplink.lua")
local StoryView = import("client/story_view.lua")
local BossBar = import("client/boss_bar.lua")
local BoonMenu = import("client/boon_menu.lua")
local RunClearView = import("client/run_clear_view.lua")
local CutsceneView = import("client/cutscene_view.lua")
local CutscenePlay = import("client/cutscene_play.lua")
local RoomIntro = import("client/room_intro.lua")
local DownNotice = import("client/down_notice.lua")
local VoiceSubtitles = import("client/voice_subtitles.lua")
local GuestUi = import("client/guest_ui.lua")
local Appearance = import("client/appearance.lua")

local function finite(value)
  return type(value) == "number" and value == value and math.abs(value) < math.huge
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

local function activeCfg(view, explicit)
  if type(explicit) == "table" then return explicit end
  if type(view) == "table" and type(view.config) == "table" then return view.config end
  return type(config) == "table" and config or nil
end

local View = {
  VERSION = Messages.VIEW,
  DELAY_PERIODS = schemaDefault("viewDelayPeriods", 2),
  DEFAULT_PERIOD = schemaDefault("viewDefaultPeriodSec", 0.05),
  KEEP = schemaDefault("viewSnapshotKeep", 40),
  MAX_EVENTS = schemaDefault("viewMaxEvents", 8192),
  OFFSET_WINDOW = schemaDefault("viewOffsetWindow", 20),
  MAX_FRAME_ENTS = Messages.VIEW_LIMITS.frameEnts,
  -- D137 §3.1/§3.5 authoritative adaptive buffer & extrapolation bounds from NetBudget.
  BUFFER_MIN_MS = NetBudget.T_BUF_MIN_MS,
  BUFFER_MAX_MS = NetBudget.T_BUF_MAX_MS,
  EXTRAPOLATE_MAX_MS = NetBudget.EXTRAPOLATE_MAX_MS,
  OBSTACLE_EXTRAPOLATE_MAX_MS = NetBudget.OBSTACLE_EXTRAPOLATE_MAX_MS,
  CLOCK_JUMP_RESET = schemaDefault("viewClockJumpResetSec", 1.0),
  JITTER_SAMPLE_CAP = schemaDefault("viewJitterSampleCapSec", 0.25),
  JITTER_EWMA_ALPHA = schemaDefault("viewJitterEwmaAlpha", 0.0625),
  RATE_MIN_WINDOW = schemaDefault("viewRateMinWindowSec", 0.2),
  BUFFER_INIT_JITTER_FACTOR = schemaDefault("viewBufferInitJitterFactor", 0.5),
  BUFFER_SHRINK_RATE = schemaDefault("viewBufferShrinkRate", 0.02),
  BUFFER_STARVE_BUMP_PERIODS = schemaDefault("viewBufferStarveBumpPeriods", 0.25),
  -- D100: safety jump threshold for unhooked internal teleports (non-projectiles)
  -- and fallbackClip locomotion recovery grace window (seconds).
  TELEPORT_JUMP_DIST = schemaDefault("viewTeleportJumpDistPx", 350),
  TELEPORT_MAX_SPEED = schemaDefault("viewTeleportMaxSpeedPx", 2200),
  TELEPORT_MIN_SPAN = schemaDefault("viewTeleportMinSpanSec", 0.10),
  FALLBACK_MOVE_RECOVER = schemaDefault("viewFallbackMoveRecoverSec", 0.35),
}
View.STATE_SCHEMA = 1 -- resident state schema (src/reload.lua): the guest view state (View.migrate fills new fields)

-- Messages.validSnap2 plus what only the seat's client knows: ack and hud
-- have one entry per seat of this session, entity keys are unique within a
-- part and seats are within the session.
function View.validSnap2(msg, capacity)
  if not Messages.validSnap2(msg) or #msg.ack ~= capacity or #msg.hud ~= capacity then return false end
  local seen = {}
  for _, ent in ipairs(msg.ents) do
    if seen[ent.k] or (ent.s ~= nil and ent.s > capacity) then return false end
    seen[ent.k] = true
  end
  return true
end

function View.validEv2(msg, capacity)
  return Messages.validEv2(msg)
end

-- Unified continuous adaptive jitter buffer target in milliseconds (zero LAN/WAN/localhost branching):
--   clamp(Ts + 3 * sigma_j, Ts, T_BUF_MAX_MS)
function View.targetBufferMs(view, rttMs, jitterSigmaMs)
  local sigma = jitterSigmaMs
  if sigma == nil and type(view) == "table" then
    sigma = type(view.jitter) == "number" and (view.jitter * 1000) or 0
  end
  local rtt = rttMs
  if rtt == nil and type(view) == "table" and type(view.rttMs) == "number" then
    rtt = view.rttMs
  end
  return NetBudget.computeTargetBufferMs(rtt, sigma)
end

-- D137 §3.1/§3.5 stale snapshot & obstacle-clamped extrapolation state.
function View.extrapolationState(view, now)
  if type(view) ~= "table" or type(view.newestAt) ~= "number" or type(now) ~= "number" then
    return { mode = "interpolate", staleMs = 0, extrapSec = 0, frozen = false }
  end
  local staleMs = math.max(0, (now - view.newestAt) * 1000)
  if staleMs > NetBudget.EXTRAPOLATE_MAX_MS then
    return { mode = "frozen", staleMs = staleMs, extrapSec = 0, frozen = true }
  end
  local newest = view.snaps and view.snaps[#view.snaps]
  local delay = view.bufDelay or (View.targetBufferMs(view) / 1000)
  local authNow = View.authorityNow(view, now)
  if newest and authNow then
    local rawTarget = authNow - delay
    if rawTarget > newest.time then
      local overSec = rawTarget - newest.time
      local clampedSec = math.min(overSec, NetBudget.OBSTACLE_EXTRAPOLATE_MAX_MS / 1000)
      return { mode = "extrapolate", staleMs = staleMs, extrapSec = clampedSec, frozen = false }
    end
  end
  return { mode = "interpolate", staleMs = staleMs, extrapSec = 0, frozen = false }
end

-- Extrapolates an entity pose by at most 35 ms with obstacle collision clamping,
-- freezing pose completely past 250 ms without a fresh snapshot.
function View.sampleExtrapolated(g, ent, extrapSec, staleMs)
  if type(ent) ~= "table" then return nil, nil, nil, false end
  if type(staleMs) == "number" and staleMs > NetBudget.EXTRAPOLATE_MAX_MS then
    return ent.x, ent.y, ent.a, true
  end
  local dt = type(extrapSec) == "number" and extrapSec or 0
  if dt <= 0 or not finite(ent.x) or not finite(ent.y) then
    return ent.x, ent.y, ent.a, false
  end
  local maxDt = NetBudget.OBSTACLE_EXTRAPOLATE_MAX_MS / 1000
  if dt > maxDt then dt = maxDt end
  local nx = ent.x + (finite(ent.vx) and ent.vx or 0) * dt
  local ny = ent.y + (finite(ent.vy) and ent.vy or 0) * dt
  if type(g) == "table" and type(g.IsLocationBlocked) == "function" then
    local refId = type(ent.id) == "number" and ent.id > 0 and ent.id or nil
    if refId and type(g.GetLocation) == "function" then
      local okLoc, loc = pcall(g.GetLocation, { Id = refId })
      if okLoc and type(loc) == "table" and type(loc.X) == "number" and type(loc.Y) == "number" then
        local ok, blocked = pcall(g.IsLocationBlocked, {
          Id = refId,
          OffsetX = nx - loc.X,
          OffsetY = ny - loc.Y,
          CheckUnits = false,
        })
        if ok and blocked == true then
          return ent.x, ent.y, ent.a, false
        end
        return nx, ny, ent.a, false
      end
    end
    local ok, blocked = pcall(g.IsLocationBlocked, { X = nx, Y = ny })
    if ok and blocked == true then
      return ent.x, ent.y, ent.a, false
    end
  end
  return nx, ny, ent.a, false
end

function View.new(reader)
  local view = { snaps = {}, events = {}, puppets = Puppet.new(), received = 0, played = 0,
    eventCounts = {}, deviation = { samples = 0 }, instStart = {}, dropped = {}, stream = 1,
    present = Present.new(reader), derived = {}, presentCalls = { derived = 0, fallback = 0 }, presentCovered = 0,
    fallbackClips = {}, exitPrompt = ExitPrompt.new(), talkView = DialogueView.new(), damageText = View.newDamageText(),
    bossBar = BossBar.new(), boonMenu = BoonMenu.new(), runClear = RunClearView.new(), cutsceneView = CutsceneView.new(),
    cutscenePlay = CutscenePlay.new(), roomIntro = RoomIntro.new(),
    downNotice = DownNotice.new(), voiceSubtitles = VoiceSubtitles.new(), appearance = Appearance.new(),
    imguiDraws = 0, speechPlayed = 0, tpObserved = 0, tpSteps = 0, fallbackRecovered = 0, hub = HubLocal.new(),
    puppetsFrozen = false, targetBufferMs = NetBudget.T_BUF_MIN_MS,
    fallbacks = Fallback.newBucket() }
  view.puppets.present = view.present
  -- The seat's one uplink (client/seat_uplink.lua), shared by its private dialogue and its Crossroads local play.
  view.uplink = SeatUplink.new()
  view.talkLocal = TalkLocal.new(view.uplink)
  return view
end

-- D041 damage numbers: pure snap2 state-driven hp drops (and hud[seat].hp for
-- the own hero), pending queue, counters and a bounded log of numbers shown.
-- A view state from an earlier copy of this module (hot reload) gets the
-- fields of View.new() it lacks (src/migrate.lua). Returns the count added.
function View.migrate(view)
  return Migrate.fill(view, View.new())
end

function View.newDamageText()
  return { hp = {}, own = nil, pending = {}, log = {}, seq = 0,
    counts = { state = 0, own = 0, noPuppet = 0, errors = 0 } }
end

local function drop(view, why, n)
  view.dropped = view.dropped or {}
  view.dropped[why] = (view.dropped[why] or 0) + (n or 1)
end

local function clearBuffer(view)
  view.snaps, view.events, view.offset, view.lastTime, view.alignedInst = {}, {}, nil, nil, nil
  view.arrivals, view.rate, view.partial, view.lastRender = nil, nil, nil, nil
  view._period, view._periodSnaps, view._ownHpTick = nil, nil, nil
end

-- Drops the buffered stream (a reconnect: a new stream, so the order marks,
-- any half-assembled frame and every delayed record of the old stream go
-- too: clips waiting for their puppet, ui records, the pending follow). The
-- stream number changes, so a local room bound to an instance of the old
-- stream needs a fresh load (Gate.stale). Puppets stay until the next room.
function View.reset(view, g)
  clearBuffer(view)
  view.highTick, view.highInst, view.instStart, view.errorTick = nil, nil, {}, nil
  view.pendingClip, view.follow, view.ownKey, view.ownHp = nil, nil, nil, nil
  view.ownSnapVis, view.ownSnapVisInst = nil, nil
  view.roomMeta, view.lastRebound, view.lastReboundPred, view.pendingForces = nil, nil, nil, nil
  view.ownBoon, view.ownGrant = nil, nil
  if view.boonMenu then view.boonMenu.lastGrantSeq = nil end
  if type(g) == "table" then
    if view.exitPrompt then ExitPrompt.update(view.exitPrompt, g, nil, view.seat, 0, 0, {}) end
    if view.talkView then DialogueView.update(view.talkView, g, nil, view.seat, 0, 0, {}) end
    if view.bossBar then BossBar.clear(view.bossBar, g) end
    if view.boonMenu then BoonMenu.clear(view.boonMenu, g) end
    if view.runClear then RunClearView.clear(view.runClear, g) end
    if view.cutscenePlay then CutscenePlay.cancel(view.cutscenePlay, g, "reset") end
    if view.roomIntro then RoomIntro.cancel(view.roomIntro, g, "reset") end
    if view.cutsceneView then CutsceneView.clear(view.cutsceneView, g) end
    if view.downNotice then DownNotice.clear(view.downNotice, g) end
    if view.voiceSubtitles then VoiceSubtitles.reset(view.voiceSubtitles, g) end
  end
  view.derived, view.presentTick, view.presentInst, view.snapProj = {}, nil, nil, nil
  local text = view.damageText or View.newDamageText()
  text.hp, text.own, text.pending = {}, nil, {}
  view.damageText = text
  view.stream = (view.stream or 1) + 1
  view.epoch = (view.epoch or 0) + 1
  view.jitter, view.bufDelay, view._bufNow = nil, nil, nil
end

local function index(snap)
  local byKey = {}
  for _, ent in ipairs(snap.ents) do byKey[ent.k] = ent end
  snap.byKey = byKey
  return snap
end

local function same(a, b)
  if type(a) ~= "table" or type(b) ~= "table" then return a == b end
  for k, v in pairs(a) do if not same(v, b[k]) then return false end end
  for k in pairs(b) do if a[k] == nil then return false end end
  return true
end

-- Collects the parts of one tick; returns the whole snapshot once complete.
-- Every part must repeat the same room, time, ack and hud; entity keys are
-- unique across the parts and the whole frame holds at most MAX_FRAME_ENTS.
-- A frame that breaks any of these is dropped as a whole.
local function assemble(view, msg)
  if not msg.parts then return msg end
  local partial = view.partial
  if partial and msg.tick < partial.tick then drop(view, "lateParts"); return nil end
  if not partial or partial.tick ~= msg.tick then
    if partial then view.droppedParts = (view.droppedParts or 0) + 1 end
    partial = { tick = msg.tick, parts = msg.parts, got = {}, count = 0, ents = 0, first = msg }
    view.partial = partial
  end
  local first = partial.first
  if partial.parts ~= msg.parts or partial.got[msg.part] then return nil end
  if msg.time ~= first.time or not same(msg.room, first.room) or not same(msg.ack, first.ack)
    or not same(msg.hud, first.hud) or not same(msg.names, first.names) or not same(msg.app, first.app) then
    view.partial = nil
    drop(view, "inconsistentParts")
    return nil
  end
  partial.ents = partial.ents + #msg.ents
  if partial.ents > View.MAX_FRAME_ENTS then
    view.partial = nil
    drop(view, "frameTooLarge")
    return nil
  end
  partial.got[msg.part], partial.count = msg, partial.count + 1
  if partial.count < partial.parts then return nil end
  view.partial = nil
  local whole = { t = msg.t, v = msg.v, tick = msg.tick, time = msg.time, room = msg.room, ack = msg.ack, hud = msg.hud,
    names = msg.names, app = msg.app, ents = {} }
  local seen = {}
  for part = 1, partial.parts do
    for _, ent in ipairs(partial.got[part].ents) do
      if seen[ent.k] then drop(view, "duplicateKey"); return nil end
      seen[ent.k] = true
      whole.ents[#whole.ents + 1] = ent
    end
  end
  view.assembled = (view.assembled or 0) + 1
  return whole
end

-- Accepts a validated snap2 (or one part). Returns nil for a stale one: a
-- tick at or below the newest accepted frame (with or without a room) or a
-- room instance below the newest one.
function View.snapshot(view, msg, now)
  if view.highTick and msg.tick <= view.highTick then drop(view, "staleTick"); return nil end
  -- The own seat's configuration (multiplayer/seat_config.lua): state of the
  -- seat, independent of the room; the newest version wins.
  local own = msg.own
  if own and (not view.ownConfig or own.v >= view.ownConfig.v or own.s ~= view.ownConfig.s) then
    local kept = view.ownConfig
    local cfg = own.cfg or (kept and kept.s == own.s and kept.v == own.v and kept.cfg) or nil
    view.ownConfig = { s = own.s, v = own.v, cfg = cfg }
    view.ownConfigs = (view.ownConfigs or 0) + (own.cfg and 1 or 0)
  end
  -- The own seat's wallet (multiplayer/seat_wallet.lua, perseat): newest version wins.
  if own and own.wal then view.ownWallet = SeatWallet.receive(view.ownWallet, own.wal, own.s) end
  -- The own seat's open boon offer and latest grant (D041, guestui; first snap2 part only).
  if msg.part == nil or msg.part == 1 then
    view.ownBoon = own and own.boon or nil
    if own and own.gr then view.ownGrant = own.gr end
  end
  if msg.room and view.highInst and msg.room.inst < view.highInst then drop(view, "staleInst"); return nil end
  msg = assemble(view, msg)
  if not msg then return true end
  view.highTick = msg.tick
  -- No loaded authority room (loading, title): nothing to present.
  if not msg.room then view.noRoom = msg.tick; return true end
  if not view.highInst or msg.room.inst > view.highInst then
    view.highInst = msg.room.inst
    view.instStart = view.instStart or {}
    view.instStart[msg.room.inst] = msg.tick
    -- Room-transition stalls must not poison the new room's clock rate or adaptive jitter buffer.
    view.arrivals = nil
    view.rate = 1
    view.jitter = 0
    view.bufDelay = nil
    view._bufNow = nil
  end
  local snaps = view.snaps
  local newest = snaps[#snaps]
  if newest and msg.time < newest.time then clearBuffer(view); snaps = view.snaps; newest = nil end
  local cfg = activeCfg(view)
  local keepLimit = resolveParam(cfg, "viewSnapshotKeep", View.KEEP)
  snaps[#snaps + 1] = index(msg)
  view.newestAt = now -- D039: the exit prompt counts down from this arrival.
  while #snaps > keepLimit do table.remove(snaps, 1) end
  view._period = nil
  view.received = view.received + 1
  -- Clock: the last OFFSET_WINDOW arrivals give the rate of authority time
  -- per local second (game time can run faster or slower than the wall) and
  -- the least delayed arrival anchors it.
  local clockJumpReset = resolveParam(cfg, "viewClockJumpResetSec", View.CLOCK_JUMP_RESET)
  local jitterSampleCap = resolveParam(cfg, "viewJitterSampleCapSec", View.JITTER_SAMPLE_CAP)
  local jitterAlpha = resolveParam(cfg, "viewJitterEwmaAlpha", View.JITTER_EWMA_ALPHA)
  local offsetWindow = resolveParam(cfg, "viewOffsetWindow", View.OFFSET_WINDOW)
  local rateMinWindow = resolveParam(cfg, "viewRateMinWindowSec", View.RATE_MIN_WINDOW)
  local window = view.arrivals or {}
  view.arrivals = window
  local prevArr = window[#window]
  -- World::Stop() / OS pause guard: a wall-clock jump > clockJumpReset invalidates old
  -- arrival timestamps so view.rate and jitter estimator never skew on resume.
  if prevArr and (now - prevArr.now) > clockJumpReset then
    window = {}
    view.arrivals = window
    prevArr = nil
    view._bufNow = nil
  end
  if prevArr and msg.time > prevArr.time and now >= prevArr.now then
    local rate = (type(view.rate) == "number" and view.rate > 0) and view.rate or 1
    local expectedDt = (msg.time - prevArr.time) / rate
    local actualDt = now - prevArr.now
    local d = math.abs(actualDt - expectedDt)
    if d > jitterSampleCap then d = jitterSampleCap end
    local j = view.jitter
    if j == nil then j = d else j = j + (d - j) * jitterAlpha end
    view.jitter = j
    view.jitterSamples = (view.jitterSamples or 0) + 1
  end
  window[#window + 1] = { now = now, time = msg.time }
  while #window > offsetWindow do table.remove(window, 1) end
  local first, last = window[1], window[#window]
  view.rate = 1
  if last.now - first.now > rateMinWindow and last.time > first.time then
    local rawRate = (last.time - first.time) / (last.now - first.now)
    -- Clamp against transient headless catchup / room-load bursts so view.rate never explodes.
    if rawRate < 0.5 then rawRate = 0.5 elseif rawRate > 1.5 then rawRate = 1.5 end
    view.rate = rawRate
  end
  view.offset = true
  return true
end

-- Events of a tick before a room instance started belong to a previous
-- room: they are dropped, never played in the newer one.
local function beforeInst(view, tick, inst)
  local start = inst and view.instStart and view.instStart[inst]
  return start ~= nil and tick < start
end

function View.events(view, msg)
  if beforeInst(view, msg.tick, view.highInst) then drop(view, "lateEvents", #msg.list); return true end
  local maxEvents = resolveParam(activeCfg(view), "viewMaxEvents", View.MAX_EVENTS)
  local queue = view.events
  for _, ev in ipairs(msg.list) do
    while #queue >= maxEvents do table.remove(queue, 1) end
    queue[#queue + 1] = { tick = msg.tick, ev = ev }
  end
  return true
end

-- Median spacing of the buffered snapshots (cached per snapshot arrival).
function View.period(view)
  local snaps = view.snaps
  if view._period ~= nil and view._periodSnaps == snaps and view._periodCount == #snaps then
    return view._period
  end
  local gaps = {}
  for i = 2, #snaps do gaps[#gaps + 1] = snaps[i].time - snaps[i - 1].time end
  local defaultPeriod = resolveParam(activeCfg(view), "viewDefaultPeriodSec", View.DEFAULT_PERIOD)
  local p = #gaps == 0 and defaultPeriod or nil
  if not p then
    table.sort(gaps)
    p = gaps[math.floor((#gaps + 1) / 2)]
  end
  view._period, view._periodSnaps, view._periodCount = p, snaps, #snaps
  return p
end

-- Never past the newest snapshot: without data the view holds, it does not guess.
-- Never backward within a stream: a jittered arrival can lower the estimate
-- (a new rate, a new anchor), but the world on screen does not run back in
-- time, and the clips derived up to the render bracket (View.derive, which
-- only moves forward) stay those of the snapshot the bracket reads.
function View.authorityNow(view, now)
  local best
  for _, arrival in ipairs(view.arrivals or {}) do
    local t = arrival.time + (now - arrival.now) * view.rate
    if not best or t > best then best = t end
  end
  return best
end

function View.renderTime(view, now)
  if not view.offset or not view.arrivals then return nil end
  local cfg = activeCfg(view)
  local period = View.period(view)
  local delayPeriods = resolveParam(cfg, "viewDelayPeriods", View.DELAY_PERIODS)
  local jitterSampleCap = resolveParam(cfg, "viewJitterSampleCapSec", View.JITTER_SAMPLE_CAP)
  local delay
  if view.adaptiveBuffer then
    -- D137 §3.1/§3.5 authoritative adaptive jitter buffer via NetBudget.computeTargetBufferMs:
    --   Localhost (rtt <= 1.5ms, sigma_j <= 0.5ms): 33.3 ms
    --   WAN / Inter-region: clamp(2*Ts + 3*sigma_j, 66.7, 200.0) ms
    local shrinkRate = resolveParam(cfg, "viewBufferShrinkRate", View.BUFFER_SHRINK_RATE)
    local rate = (type(view.rate) == "number" and view.rate > 0) and view.rate or 1
    local targetMs = View.targetBufferMs(view)
    view.targetBufferMs = targetMs
    -- Keep view.bufDelay strictly in wall-clock seconds bounded by NetBudget [33.3ms, 200ms];
    -- convert to authority-time (`delay = cur * rate`) only when subtracting from authorityNow.
    local maxWallSec = NetBudget.T_BUF_MAX_MS / 1000
    local target = math.min(maxWallSec, targetMs / 1000)
    local cur = view.bufDelay
    if cur == nil then
      cur = target
    elseif cur > maxWallSec then
      cur = math.min(cur, maxWallSec)
    end
    if target > cur then
      cur = target
    elseif cur > target then
      local dtWall = view._bufNow and math.max(0, now - view._bufNow) or 0
      local effShrink = (cur - target > 0.05) and math.max(shrinkRate, 0.15) or shrinkRate
      local maxDrop = effShrink * dtWall
      if cur - target > maxDrop then cur = cur - maxDrop else cur = target end
    end
    view.bufDelay = cur
    view._bufNow = now
    delay = cur * rate
  else
    delay = delayPeriods * period
  end
  local t = View.authorityNow(view, now) - delay
  local newest = view.snaps[#view.snaps]
  if newest and t > newest.time then
    view.starved = (view.starved or 0) + 1
    -- Arrival jitter is measured purely from real snapshot arrival intervals in View.snapshot;
    -- never artificially inflate view.jitter from 60 Hz render phase overshoot.
    t = newest.time
  end
  if view.lastRender and t < view.lastRender then
    view.renderHeld = (view.renderHeld or 0) + 1
    t = view.lastRender
  end
  view.lastRender = t
  return t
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
-- D100: when a teleport occurred between a and b (from.tp ~= to.tp, or a
-- non-projectile single-step displacement exceeds the sprint/dash safety
-- ceiling), never linearly interpolate — hold from while f < 1 and step
-- directly to to at f >= 1 (or once the bracket enters b).
function View.sample(a, b, f, k, cfg)
  local from, to = a.byKey[k], b.byKey[k]
  if not from then return nil end
  if not to or not from.x or not to.x then return from.x, from.y, from.a end
  local stepped = (from.tp or 0) ~= (to.tp or 0)
  if not stepped and from.c ~= "proj" then
    local dx, dy = to.x - from.x, to.y - from.y
    local span = (type(a.time) == "number" and type(b.time) == "number") and (b.time - a.time) or 0
    local cfgTable = activeCfg(nil, cfg)
    local limit = resolveParam(cfgTable, "viewTeleportJumpDistPx", View.TELEPORT_JUMP_DIST)
    local maxSpeed = resolveParam(cfgTable, "viewTeleportMaxSpeedPx", View.TELEPORT_MAX_SPEED)
    local minSpan = resolveParam(cfgTable, "viewTeleportMinSpanSec", View.TELEPORT_MIN_SPAN)
    if span > minSpan then limit = math.max(limit, span * maxSpeed) end
    if dx * dx + dy * dy > limit * limit then stepped = true end
  end
  if stepped then
    if f >= 1 then return to.x, to.y, to.a, true end
    return from.x, from.y, from.a, true
  end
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
  if not own or not finite(own.x) or not finite(own.y) then return end
  local x, y = heroLocation(g, heroId)
  if not x then return end
  local d = view.deviation
  local distance = math.sqrt((x - own.x) ^ 2 + (y - own.y) ^ 2)
  d.samples, d.last, d.tick = d.samples + 1, distance, newest.tick
  d.max = math.max(d.max or 0, distance)
  d.sum = (d.sum or 0) + distance
  d.localX, d.localY, d.authorityX, d.authorityY = x, y, own.x, own.y
end

-- An anim event on a puppet: ignored when the derivation of that entity can
-- produce the clip (the state carries it), else played as the fallback until
-- the derived clip changes, a covered clip arrives, its act ends, or sustained
-- act-free motion restores locomotion (D100).
local function fallbackClip(view, g, p, clip, speed, scaleRadius, renderTime)
  local puppets = view.puppets
  if (p.c == "unit" or p.c == "hero") and Present.covers(view.present, g, p, clip) then
    view.presentCovered = (view.presentCovered or 0) + 1
    if p.source == "event-fallback" then
      p.derivedClip, p.fallbackAt, p.fallbackHadAct, p.fallbackMoveSince = nil, nil, nil, nil
      local rec = view.derived and view.derived[p.k]
      if rec and rec.clip then
        p.derivedClip = rec.clip
        if Puppet.anim(puppets, g, p, rec.clip) then
          view.presentCalls.derived = view.presentCalls.derived + 1
        end
        p.source = "derived"
        view.fallbackRecovered = (view.fallbackRecovered or 0) + 1
      end
    end
    return
  end
  if p.c == "unit" or p.c == "hero" then
    local name = tostring(p.n) .. ":" .. tostring(clip)
    view.fallbackClips[name] = (view.fallbackClips[name] or 0) + 1
  end
  p.animEvent = true
  if Puppet.anim(puppets, g, p, clip, speed, scaleRadius) then
    p.source = "event-fallback"
    p.fallbackAt = renderTime
    p.fallbackHadAct = (p.act ~= nil)
    p.fallbackMoveSince = (p.act == nil and p.rec and p.rec.moving) and renderTime or nil
    view.presentCalls.fallback = view.presentCalls.fallback + 1
  end
end

-- A projectile key that a buffered snapshot holds: the state draws it.
local function snapshotProjectile(view, key)
  if view.snapProj and view.snapProj[key] then return true end
  for _, snap in ipairs(view.snaps) do
    if snap.byKey[key] then return true end
  end
  return false
end

local function play(view, g, item, renderTime)
  local ev, puppets = item.ev, view.puppets
  view.eventCounts[ev.k] = (view.eventCounts[ev.k] or 0) + 1
  view.played = view.played + 1
  if ev.k == "anim" then
    local p = puppets.byKey[ev.e]
    if p then fallbackClip(view, g, p, ev.clip, ev.sp, ev.sr, renderTime) else view.pendingClip = view.pendingClip or {}; view.pendingClip[ev.e] = ev end
  elseif ev.k == "fx" then
    -- D097: world-coordinate fx(x, y), own-hero target FX, or spawned puppets.
    if ev.e == nil then
      Puppet.effectAt(puppets, g, ev, renderTime)
    elseif view.ownKey ~= nil and ev.e == view.ownKey then
      Puppet.effectOnId(puppets, g, puppets.ownHero, ev)
    else
      local p = puppets.byKey[ev.e]
      if p and not p.native then Puppet.effect(puppets, g, p, ev) end
    end
  elseif ev.k == "between" then
    Puppet.between(puppets, g, ev, view.ownKey, renderTime)
  elseif ev.k == "proj" then
    -- This seat's own projectiles are the local stock hero's (prediction
    -- display, fired by the engine): the authority's copy is not drawn again.
    if ev.o ~= nil and ev.o == view.ownKey then
      view.ownProjSkipped = (view.ownProjSkipped or 0) + 1
    elseif snapshotProjectile(view, ev.p) then
      view.projCovered = (view.projCovered or 0) + 1
    else
      -- Died between two snapshots: only the event knows it (fallback).
      view.projFallback = (view.projFallback or 0) + 1
      Puppet.projectile(puppets, g, ev, renderTime)
    end
  elseif ev.k == "pend" then
    local p = puppets.byKey[ev.p]
    if p and (p.nativeProj or not p.fromSnap) then Puppet.endProjectile(puppets, g, ev.p) end
  elseif ev.k == "speech" then
    if type(g.PlaySpeech) == "function" then
      local id
      if ev.e ~= nil then
        if view.ownKey ~= nil and ev.e == view.ownKey then
          id = puppets.ownHero
        else
          local p = puppets.byKey[ev.e]
          id = p and p.id or nil
        end
      end
      local ok = pcall(g.PlaySpeech, {
        Name = ev.cue,
        Id = id,
        Queue = ev.q,
        UseSubtitles = ev.sub ~= false,
        SubtitleColor = ev.col,
      })
      if ok then
        view.speechPlayed = (view.speechPlayed or 0) + 1
        view.speechLastCue = ev.cue
      end
    end
  end
end

-- Puts the local hero on this seat's authority position once after joining and
-- once per authority room instance, so both share one world frame. After that
-- the distance is only recorded (reconciliation belongs to prediction).
function View.align(view, g, snap, seat, heroId)
  if view.alignedInst == snap.room.inst then return end
  for _, ent in ipairs(snap.ents) do
    if ent.c == "hero" and ent.s == seat and not (finite(ent.x) and finite(ent.y)) then
      -- No authority position for this seat in this frame: no alignment.
      view.ownMissing = (view.ownMissing or 0) + 1
      return
    end
    if ent.c == "hero" and ent.s == seat and type(heroId) == "number" and g.IdExists({ Id = heroId }) then
      g.Teleport({ Id = heroId, OffsetX = ent.x, OffsetY = ent.y })
      if finite(ent.a) then
        local ang = ent.a % 360
        if type(g.SetAngle) == "function" then pcall(g.SetAngle, { Id = heroId, Angle = ang }) end
        if type(g.SetGoalAngle) == "function" then pcall(g.SetGoalAngle, { Id = heroId, Angle = ang, CompleteAngle = true }) end
      end
      if type(g.LockCamera) == "function" then
        pcall(g.LockCamera, { Id = heroId, Duration = 0 })
      end
      view.alignedInst, view.alignments = snap.room.inst, (view.alignments or 0) + 1
      view.alignedTick = snap.tick
      return true
    end
  end
end

-- D041 damage numbers from state: an hp drop of a unit or a peer hero between
-- two consecutive snapshots of one room instance (hud[seat].hp for the own
-- hero) is one number, amount = the drop. Not a number: the first snapshot
-- of a key or of a room instance (no baseline), a rise (heal), a key that
-- left and came back (baseline forgotten), anything after al = false or hp 0
-- (a dead unit takes no hits; the drop to the dead record is the killing hit).
function View.hpDrops(view, snap, seat)
  local text = view.damageText
  local last, seen = text.hp, {}
  for _, ent in ipairs(snap.ents) do
    if (ent.c == "unit" or ent.c == "hero") and not (ent.c == "hero" and ent.s == seat) and finite(ent.hp) then
      local prev = last[ent.k]
      if prev and prev.n == ent.n and prev.al and ent.hp < prev.hp then
        text.pending[#text.pending + 1] = { k = ent.k, amount = prev.hp - ent.hp, from = prev.tick, tick = snap.tick }
      end
      last[ent.k] = { hp = ent.hp, n = ent.n, al = ent.al ~= false and ent.hp > 0, tick = snap.tick }
      seen[ent.k] = true
    end
  end
  for k in pairs(last) do if not seen[k] then last[k] = nil end end
  local hud = seat and snap.hud[seat]
  if type(hud) == "table" and finite(hud.hp) then
    local prev = text.own
    if prev and prev.hp > 0 and hud.hp < prev.hp then
      text.pending[#text.pending + 1] = { own = true, amount = prev.hp - hud.hp, from = prev.tick, tick = snap.tick, mhp = hud.mhp }
    end
    text.own = { hp = hud.hp, tick = snap.tick }
  else
    text.own = nil
  end
end

-- The stock record of a puppet's kind (SkipDamageText, HealthBarOffsetY, ...).
local function stockRecord(g, p)
  if p.c == "hero" then return type(g.HeroData) == "table" and g.HeroData or nil end
  for _, name in ipairs({ "EnemyData", "ObstacleData" }) do
    local data = type(g[name]) == "table" and g[name] or nil
    if data and type(data[p.n]) == "table" then return data[p.n] end
  end
end

-- One stock damage number: DisplayDamageText on a puppet (the victim is the
-- stock record of its kind seen through a table with the puppet's id), the
-- stock player number DisplayPlayerDamageText on the own local hero. Both
-- run in a stock thread, as the stock presentation queue runs them.
local function showText(view, g, entry, heroId)
  local text = view.damageText
  local ok, err
  if entry.own then
    if type(heroId) ~= "number" then
      text.counts.noPuppet = text.counts.noPuppet + 1
      return
    end
    local args = { triggeredById = heroId, DamageAmount = entry.amount, IsCrit = entry.crit or nil }
    if finite(entry.mhp) and entry.mhp > 0 then args.PercentMaxDealt = entry.amount / entry.mhp end
    ok, err = pcall(g.thread, g.DisplayPlayerDamageText, args)
    entry.id = heroId
  else
    local p = view.puppets.byKey[entry.k]
    if not p or type(p.id) ~= "number" then
      text.counts.noPuppet = text.counts.noPuppet + 1
      return
    end
    local victim = setmetatable({ ObjectId = p.id }, { __index = stockRecord(g, p) })
    ok, err = pcall(g.thread, g.DisplayDamageText, victim, { DamageAmount = entry.amount, IsCrit = entry.crit or nil })
    entry.id = p.id
  end
  if not ok then
    text.counts.errors, text.lastError = text.counts.errors + 1, tostring(err)
    return
  end
  text.counts[entry.src] = (text.counts[entry.src] or 0) + 1
  text.seq = text.seq + 1
  entry.seq = text.seq
  text.log[#text.log + 1] = entry
  if #text.log > 256 then table.remove(text.log, 1) end
end

-- Shows the pure-state hp drops derived up to the render bracket's snapshot.
function View.damageNumbers(view, g, _, heroId)
  local text = view.damageText
  for _, entry in ipairs(text.pending) do
    entry.src = entry.own and "own" or "state"
    showText(view, g, entry, heroId)
  end
  text.pending = {}
end

-- Per draw frame. g is the game environment, now the local clock (seconds),
-- localRoom the loaded local map (nil while a load runs). Returns the
-- authority map name when the local map differs and must follow it.
-- Runs the derivation over every snapshot from the last derived one up to
-- the render bracket's earlier snapshot a, in tick order, so the result does
-- not depend on the draw rate. Keys that left the snapshot are forgotten.
function View.derive(view, g, a, seat)
  if view.presentInst ~= a.room.inst then
    view.derived, view.presentTick, view.presentInst = {}, nil, a.room.inst
    -- A new room instance: no hp of the previous room is a baseline.
    local text = view.damageText
    text.hp, text.own, text.pending = {}, nil, {}
  end
  local derived = view.derived
  for _, snap in ipairs(view.snaps) do
    if snap.room and snap.room.inst == a.room.inst and snap.tick <= a.tick
      and (not view.presentTick or snap.tick > view.presentTick) then
      local seen = {}
      for _, ent in ipairs(snap.ents) do
        if (ent.c == "unit" or ent.c == "hero") and not (ent.c == "hero" and ent.s == seat) and type(ent.n) == "string" then
          local prev = derived[ent.k]
          if prev and prev.n ~= ent.n then prev = nil end
          local rec = Present.step(view.present, g, ent, prev, snap.tick)
          rec.n, rec.act = ent.n, ent.act
          derived[ent.k] = rec
          seen[ent.k] = true
        end
      end
      for k in pairs(derived) do if not seen[k] then derived[k] = nil end end
      View.hpDrops(view, snap, seat)
      view.presentTick = snap.tick
    end
  end
  return derived
end

-- Applies the derived clip (and the death effect) of entity ent to puppet p.
local function present(view, g, p, ent, renderTime)
  local rec = view.derived[ent.k]
  p.act, p.rec = ent.act, rec
  if not rec then return end
  -- D100: prevent moving puppets from getting stuck sliding in an old fallback
  -- pose while still protecting active skill acts and stationary animations.
  if p.source == "event-fallback" then
    if ent.act ~= nil then
      p.fallbackHadAct = true
      p.fallbackMoveSince = nil
    elseif p.fallbackHadAct then
      p.derivedClip, p.fallbackAt, p.fallbackHadAct, p.fallbackMoveSince = nil, nil, nil, nil
      view.fallbackRecovered = (view.fallbackRecovered or 0) + 1
    elseif rec.moving then
      local recoverSec = resolveParam(activeCfg(view), "viewFallbackMoveRecoverSec", View.FALLBACK_MOVE_RECOVER)
      if p.fallbackMoveSince == nil then
        p.fallbackMoveSince = renderTime
      elseif type(renderTime) == "number" and (renderTime - p.fallbackMoveSince) + 1e-6 >= recoverSec then
        p.derivedClip, p.fallbackAt, p.fallbackHadAct, p.fallbackMoveSince = nil, nil, nil, nil
        view.fallbackRecovered = (view.fallbackRecovered or 0) + 1
      end
    else
      p.fallbackMoveSince = nil
    end
  end
  if rec.clip and rec.clip ~= p.derivedClip then
    p.derivedClip = rec.clip
    if Puppet.anim(view.puppets, g, p, rec.clip) then
      view.presentCalls.derived = view.presentCalls.derived + 1
    end
    p.source = "derived"
    p.fallbackAt, p.fallbackHadAct, p.fallbackMoveSince = nil, nil, nil
  end
  if rec.deathFx and not p.deathFx and not p.native then
    p.deathFx = rec.deathFx
    Puppet.effect(view.puppets, g, p, { op = "create", name = rec.deathFx })
  end
  -- A down seat's hero (Present.step rec.hidden): hidden while down, shown again when alive.
  local hidden = rec.hidden == true
  if hidden ~= (p.downHidden == true) and not p.native then
    p.downHidden = hidden
    Puppet.effect(view.puppets, g, p, { op = "alpha", val = hidden and 0 or 1, dur = 0 })
  end
end

local update
function View.update(view, g, now, seat, heroId, localRoom)
  local newest = view.snaps[#view.snaps]
  -- A frame that failed to draw is not drawn again: the same error once.
  if newest and view.errorTick == newest.tick then
    view.heldOnError = (view.heldOnError or 0) + 1
    return
  end
  -- The traceback of a failing frame (an engine error such as "Optional has no
  -- value" names no Lua line): viewErrorTrace in the status, the log once per message.
  local trace = type(debug) == "table" and debug.traceback or function(message) return message end
  local ok, result = xpcall(update, function(message) return { message = message, trace = trace(tostring(message), 2) } end,
    view, g, now, seat, heroId, localRoom)
  if ok then return result end
  view.errorTick, view.errors = newest and newest.tick, (view.errors or 0) + 1
  view.errorTrace = result.trace
  error(result.message, 0)
end

-- Seat display names of a snapshot (snap2 names: seat -> name or false).
function View.names(snap)
  local names = {}
  for seat, name in ipairs(snap and snap.names or {}) do
    if type(name) == "string" then names[seat] = name end
  end
  return names
end

-- The look a window paints for a seat (D120): the snap2 app entry, or the
-- seat default for a snapshot without one (an older authority).
function View.appearanceOf(snap, seat)
  return Appearance.fromWire(seat, type(snap) == "table" and type(snap.app) == "table" and snap.app[seat] or nil)
end

update = function(view, g, now, seat, heroId, localRoom)
  view.seat = seat
  -- Without a seat (reconnecting) the own hero cannot be told from peers.
  if not seat then return end
  local renderTime = View.renderTime(view, now)
  view.renderTime = renderTime
  if not renderTime then return end
  local a, b, f = View.bracket(view, renderTime)
  if not a then return end
  local newest = view.snaps[#view.snaps]
  view.delay = newest.time - renderTime
  view.renderTick = a.tick + (b.tick - a.tick) * f
  -- R2: the record of a follow this view asked for is bound to the authority
  -- room instance it was asked for; a local record of the same map that is
  -- not bound to the newest instance is loaded again (Gate.stale).
  if view.follow and Gate.bind(g, view.follow.name, view.follow.inst, view.stream) then view.follow = nil end
  local stale = localRoom == newest.room.name and Gate.stale(g, localRoom, newest.room.inst, view.stream)
  -- The caller follows the authority room (Gate.follow) while this is set.
  if localRoom ~= newest.room.name or stale then
    view.loadedRoomName = nil
    if view.roomIntro then RoomIntro.onRoomChange(view.roomIntro, g, newest.room.inst) end
    if view.bossBar and view.bossBar.inst ~= newest.room.inst then
      BossBar.clear(view.bossBar, g)
      view.bossBar.inst = newest.room.inst
    end
    local spawnX, spawnY, spawnA, spawnVis, spawnSource, borrowedSeat
    for _, ent in ipairs(newest.ents or {}) do
      if ent.c == "hero" and finite(ent.x) and finite(ent.y) then
        if ent.s == seat then
          spawnX, spawnY, spawnSource = ent.x, ent.y, "own_hero"
          spawnA = (type(ent.a) == "number" and finite(ent.a)) and ent.a or nil
          spawnVis = (type(ent.vis) == "number" and finite(ent.vis)) and ent.vis or nil
          break
        elseif spawnX == nil then
          spawnX, spawnY, spawnSource, borrowedSeat = ent.x, ent.y, "authority_stock_hero", ent.s
          spawnA = (type(ent.a) == "number" and finite(ent.a)) and ent.a or nil
          spawnVis = (type(ent.vis) == "number" and finite(ent.vis)) and ent.vis or nil
        end
      end
    end
    if not spawnSource then
      spawnSource = "room_hero_start_point"
    end
    if spawnSource ~= "own_hero" then
      local prevFollow = view.follow
      local sameFollow = type(prevFollow) == "table" and prevFollow.inst == newest.room.inst
        and prevFollow.source == spawnSource
      if not sameFollow then
        view.fallbacks = view.fallbacks or Fallback.newBucket()
        if spawnSource == "authority_stock_hero" then
          Fallback.record(view.fallbacks, "follow_spawn_borrowed_hero",
            ("room=%s inst=%s seat=%s fromSeat=%s"):format(tostring(newest.room.name), tostring(newest.room.inst), tostring(seat), tostring(borrowedSeat)))
        else
          Fallback.record(view.fallbacks, "follow_spawn_missing_hero",
            ("room=%s inst=%s seat=%s"):format(tostring(newest.room.name), tostring(newest.room.inst), tostring(seat)))
        end
      end
    end
    view.roomMismatch = newest.room.name .. "~=" .. tostring(localRoom) .. (stale and "(stale)" or "")
    local meta = (type(view.roomMeta) == "table" and view.roomMeta.inst == newest.room.inst and view.roomMeta.name == newest.room.name)
      and view.roomMeta or newest.room
    view.follow = {
      name = newest.room.name,
      inst = newest.room.inst,
      x = spawnX,
      y = spawnY,
      a = spawnA,
      vis = spawnVis,
      source = spawnSource,
      flipped = meta.flipped,
      encounterName = meta.encounterName,
      encounterSpawns = meta.encounterSpawns,
      challengeEncounterName = meta.challengeEncounterName or newest.room.challengeEncounterName,
    }
    if stale then view.staleFollows = (view.staleFollows or 0) + 1 end
    return newest.room.name
  end
  view.loadedRoomName = localRoom
  view.roomMismatch = nil
  -- Room-entry barrier (D036): the local map matches this authority room instance.
  if view.onRoom then view.onRoom(newest.room.inst, newest.room.name, g) end
  -- Cross-room exit vote prompt (D039, D060-6): the newest room.exit state + stock buttons.
  view.exitPrompt = view.exitPrompt or ExitPrompt.new()
  local names = View.names(newest)
  ExitPrompt.update(view.exitPrompt, g, newest.room.exit, seat, now, view.newestAt, names, view.exitVote)
  -- Active guardian/boss health bars (D041).
  view.bossBar = view.bossBar or BossBar.new()
  BossBar.update(view.bossBar, g, newest.room.boss, newest.room.inst)
  -- Per-seat boon/reward choice menu + local reward acquisition presentation (D037/D040/D041).
  view.boonMenu = view.boonMenu or BoonMenu.new()
  BoonMenu.update(view.boonMenu, g, view.ownBoon, view.chooseBoon, newest.room.inst)
  BoonMenu.updateGrant(view.boonMenu, g, view.ownGrant, heroId, view.received <= 1)
  -- Per-seat run-clear screen (D061-2, D039 timer).
  view.runClear = view.runClear or RunClearView.new()
  RunClearView.update(view.runClear, g, newest.room.clear, seat, now, view.newestAt, names, view.closeRunClear, newest.room.inst)
  -- Locking cutscene / presentation global barrier (D093) + local replay (D095).
  view.cutscenePlay = view.cutscenePlay or CutscenePlay.new()
  CutscenePlay.update(view.cutscenePlay, g, newest.room.cut, seat, view.cutscene, newest.room.inst)
  view.cutsceneView = view.cutsceneView or CutsceneView.new()
  CutsceneView.update(view.cutsceneView, g, newest.room.cut, seat, now, view.newestAt, names, view.cutscene, newest.room.inst,
    function() CutscenePlay.cancel(view.cutscenePlay, g, "skipped") end)
  -- Local room entrance projection: cancel prior room immediately.
  view.roomIntro = view.roomIntro or RoomIntro.new()
  RoomIntro.onRoomChange(view.roomIntro, g, newest.room.inst)
  -- Own-seat downed status notice (D026/D061-3).
  view.downNotice = view.downNotice or DownNotice.new()
  DownNotice.update(view.downNotice, g, newest.hud and newest.hud[seat], newest.room.inst)
  -- In-game partyVoice subtitle overlay (D114/D128, Combat_Menu_Overlay).
  view.voiceSubtitles = view.voiceSubtitles or VoiceSubtitles.new()
  VoiceSubtitles.update(view.voiceSubtitles, g, view.partyVoice, now, newest.room.inst)
  -- The own seat's wallet (perseat, rule 9): this window's resources and HUD line.
  view.walletHud = view.walletHud or WalletHud.new()
  WalletHud.update(view.walletHud, g, view.ownWallet)
  -- Dialogue (D056) and its choice vote (D057): the newest room.dlg state.
  view.story = view.story or StoryView.new()
  view.talkView = view.talkView or DialogueView.new()
  DialogueView.update(view.talkView, g, newest.room.dlg, seat, now, view.newestAt, names, view.talk)
  -- D066: the gathering prompt of a main story dialogue.
  DialogueView.updateGather(view.talkView, g, newest.room.gat, seat, names)
  -- Align own local hero on Frame 0 as soon as the local room matches newest.room.name
  -- (Own.frame reconciles against newest immediately; waiting ~100ms for jitter-buffered `a`
  -- would re-teleport heroId and reset Own mid-entrance walk).
  local alignedThisFrame = false
  if view.alignedInst ~= newest.room.inst then
    View.align(view, g, newest, seat, heroId)
    alignedThisFrame = true
  end
  -- The local map is already the newest one while the render time is still
  -- in an earlier room: nothing to draw yet and nothing to follow.
  if a.room.name ~= newest.room.name or a.room.inst ~= b.room.inst then
    view.waitingRoom = (view.waitingRoom or 0) + 1
    return
  end
  local puppets = view.puppets
  puppets.present = view.present
  if Puppet.room(puppets, g, a.room.inst) then
    view.pendingClip, view.snapProj = nil, nil
    if view.alignedInst ~= a.room.inst then view.alignedInst = nil end
  end
  if not alignedThisFrame and view.alignedInst ~= newest.room.inst then
    View.align(view, g, newest, seat, heroId)
  end
  local ownHud = newest.hud and newest.hud[seat]
  -- D104a: drive view.ownHits (own_seat knockback telemetry) directly from
  -- snap2 hud[seat].hp drops in the current room instance (ev2 k="dmg" retired).
  -- Scan only when a newer snapshot arrived instead of looping all 40 snaps every draw frame.
  if view._ownHpTick ~= newest.tick then
    view._ownHpTick = newest.tick
    for _, snap in ipairs(view.snaps) do
      if snap.room and snap.room.inst == newest.room.inst then
        local h = snap.hud and snap.hud[seat]
        if type(h) == "table" and finite(h.hp) then
          local prev = view.ownHp
          if not prev or prev.inst ~= snap.room.inst then
            view.ownHp = { inst = snap.room.inst, hp = h.hp, tick = snap.tick }
          elseif snap.tick > prev.tick then
            if prev.hp > 0 and h.hp < prev.hp then
              view.ownHits = (view.ownHits or 0) + 1
            end
            view.ownHp = { inst = snap.room.inst, hp = h.hp, tick = snap.tick }
          end
        end
      end
    end
  end
  local introSpec = RoomIntro.resolveLocalEntrance(g, newest.room and newest.room.name)
  RoomIntro.update(view.roomIntro, g, newest.room, seat, heroId, {
    cutsceneActive = CutscenePlay.isActive(view.cutscenePlay),
    blocked = type(ownHud) == "table" and ownHud.blk ~= nil and ownHud.bmv ~= true,
    enableLocalIntro = (type(introSpec) == "table" and introSpec.fn == "RoomEntranceMaterialize") or nil,
  })
  for _, ent in ipairs(newest.ents) do
    if ent.c == "hero" and ent.s == seat then
      view.ownKey = ent.k
      break
    end
  end
  local ownVis = 1.0
  local foundOwnHero, anyHeroEnt = false, false
  for _, ent in ipairs(a.ents) do
    if ent.c == "hero" then
      anyHeroEnt = true
      if ent.s == seat then
        foundOwnHero = true
        if view.ownKey == nil then view.ownKey = ent.k end
        if type(ent.vis) == "number" and finite(ent.vis) then ownVis = ent.vis end
      end
    end
  end
  if not foundOwnHero then
    if anyHeroEnt or (view.ownSnapVisInst == a.room.inst and view.ownSnapVis ~= nil and view.ownSnapVis <= 0.05) then
      ownVis = 0.0
    end
  end
  puppets.ownHero, puppets.ownKey = heroId, view.ownKey
  if (view.ownSnapVis ~= ownVis or view.ownSnapVisInst ~= a.room.inst)
    and type(heroId) == "number" and heroId > 0 and type(g.SetAlpha) == "function" then
    view.ownSnapVis = ownVis
    view.ownSnapVisInst = a.room.inst
    pcall(g.SetAlpha, { Id = heroId, Fraction = ownVis, Duration = 0 })
  end
  Puppet.ownMarker(puppets, g, heroId, ownVis > 0.05 and names[seat] or nil)
  -- D120: the seat's costume texture, outline and foot ring, painted once per change.
  view.appearance = view.appearance or Appearance.new()
  local ring = Appearance.ringEnabled(config)
  Appearance.room(view.appearance, g, a.room.inst)
  Appearance.apply(view.appearance, g, heroId, seat, View.appearanceOf(newest, seat), "own",
    { keepTexture = Appearance.ownTrait(g), ring = ring and ownVis > 0.05 })
  View.derive(view, g, a, seat)
  view.snapProj = view.snapProj or {}
  local extrap = View.extrapolationState(view, now)
  view.puppetsFrozen = extrap.frozen == true
  local nowMs = type(now) == "number" and (now * 1000) or 0
  local freshMs = type(view.newestAt) == "number" and (view.newestAt * 1000) or nowMs
  for _, ent in ipairs(a.ents) do
    local own = ent.c == "hero" and ent.s == seat
    if ent.c == "proj" then
      view.snapProj[ent.k] = true
      -- This seat's own projectiles are the local stock hero's (prediction display).
      if ent.o ~= nil and ent.o == view.ownKey then
        view.ownProjEnts = view.ownProjEnts or {}
        if not view.ownProjEnts[ent.k] then
          view.ownProjEnts[ent.k] = true
          view.ownProjSkipped = (view.ownProjSkipped or 0) + 1
        end
        own = true
      end
    end
    if not own and Puppet.drawable(ent) then
      local p = Puppet.ensure(puppets, g, ent, heroId, renderTime, a.tick)
      if p then
        local entTp = type(ent.tp) == "number" and ent.tp or 0
        if p.tp == nil then
          p.tp = entTp
        elseif entTp ~= p.tp then
          p.tp = entTp
          view.tpObserved = (view.tpObserved or 0) + 1
        end
        local frozen = Puppet.freezeIfStale(puppets, g, p, nowMs, freshMs)
        if not frozen then
          local x, y, angle, stepped = View.sample(a, b, f, ent.k, activeCfg(view))
          if extrap.mode == "extrapolate" and a == b and not stepped and ent.c ~= "obj" then
            local ex, ey, ea = View.sampleExtrapolated(g, ent, extrap.extrapSec, extrap.staleMs)
            if finite(ex) and finite(ey) then x, y, angle = ex, ey, ea end
          end
          if stepped and p.lastStepTick ~= b.tick then
            p.lastStepTick = b.tick
            view.tpSteps = (view.tpSteps or 0) + 1
          end
          Puppet.place(puppets, g, p, x, y, angle, stepped)
        end
        if ent.c == "obj" then Puppet.objectState(puppets, g, p, ent.st) end
        if ent.c == "fx" then Puppet.fxState(puppets, g, p, ent) end
        if ent.c == "hero" then
          local pVis = (type(ent.vis) == "number" and finite(ent.vis)) and ent.vis or 1.0
          if p.snapVis ~= pVis and p.id and type(g.SetAlpha) == "function" then
            p.snapVis = pVis
            pcall(g.SetAlpha, { Id = p.id, Fraction = pVis, Duration = 0 })
          end
          Puppet.label(puppets, g, p, pVis > 0.05 and names[ent.s] or nil)
        end
        -- The story scenes (M0 G12/G13): a hero puppet in a form or hidden.
        local storyDrawn = ent.c == "hero" and StoryView.puppet(view.story, g, p, ent, a.room)
        if (ent.c == "hero" or ent.c == "unit") and not storyDrawn then present(view, g, p, ent, renderTime) end
        if ent.c == "hero" and not storyDrawn then
          local pVis = (type(ent.vis) == "number" and finite(ent.vis)) and ent.vis or 1.0
          Appearance.apply(view.appearance, g, p.id, ent.s, View.appearanceOf(newest, ent.s), "puppet", { ring = ring and pVis > 0.05 })
        end
        local pending = view.pendingClip and view.pendingClip[ent.k]
        if pending then
          view.pendingClip[ent.k] = nil
          fallbackClip(view, g, p, pending.clip, pending.sp, pending.sr, renderTime)
        end
      end
    end
  end
  Puppet.sweep(puppets, g)
  Appearance.sweep(view.appearance, g)
  Puppet.sweepTempAnchors(puppets, g, renderTime, a.tick)
  -- The story scenes (M0 G12/G13): this window's own hero and the credits' scroll.
  StoryView.update(view.story, g, a.room, seat, heroId)
  view.lastNow = now
  -- Pure vanilla single-hero guest camera by default (zero frame-all peer pull
  -- or hold-flicker resets); opt-in frame-all via config.guestFrameAllCamera.
  view.camera = view.camera or Camera.new()
  local cfg = activeCfg(view)
  local guestFrameAll = type(cfg) == "table" and cfg.guestFrameAllCamera == true
  local okCamera, errCamera = pcall(CameraWindow.guest, view.camera, g, heroId, seat, a, puppets, localRoom, now,
    CutscenePlay.camera(view.cutscenePlay) or StoryView.camera(view.story, a.room, seat)
      or RoomIntro.camera(view.roomIntro),
    { frameAll = guestFrameAll })
  if not okCamera then view.camera.error = tostring(errCamera) end
  View.damageNumbers(view, g, view.presentTick, heroId)
  local queue = view.events
  while queue[1] and queue[1].tick <= view.renderTick do
    local item = table.remove(queue, 1)
    if beforeInst(view, item.tick, a.room.inst) then drop(view, "lateEvents") else play(view, g, item, renderTime) end
  end
  Puppet.moveProjectiles(puppets, g, renderTime)
  recordDeviation(view, g, seat, heroId)
end

function View.lines(view, g, lines)
  local newest = view.snaps[#view.snaps]
  lines[#lines + 1] = ("view rate=%.4f starved=%d renderHeld=%d received=%d buffered=%d played=%d queued=%d period=%.4f delay=%s renderTime=%s renderTick=%s newestTick=%s room=%s inst=%s mismatch=%s"):format(
    view.rate or 1, view.starved or 0, view.renderHeld or 0, view.received, #view.snaps, view.played, #view.events, View.period(view),
    view.delay and ("%.4f"):format(view.delay) or "none",
    view.renderTime and ("%.4f"):format(view.renderTime) or "none",
    view.renderTick and ("%.2f"):format(view.renderTick) or "none",
    newest and tostring(newest.tick) or "none", newest and newest.room.name or "none",
    newest and tostring(newest.room.inst) or "none", tostring(view.roomMismatch or "none"))
  -- D039: the exit vote state of the newest snapshot, the last request sent and the prompt.
  local exit = newest and newest.room.exit
  lines[#lines + 1] = exit and ("exitState id=%d door=%d to=%s reward=%s initiator=%d left=%.1f votes=%s res=%s"):format(
    exit.id, exit.door, tostring(exit.to or "none"), tostring(exit.reward or "none"), exit.initiator, exit.left,
    table.concat(exit.votes, ","), tostring(exit.res or "none")) or "exitState none"
  local sent = view.exitSent
  lines[#lines + 1] = sent and ("exitSent n=%d op=%s door=%s ok=%s reason=%s at=%.3f"):format(sent.n, sent.op,
    tostring(sent.door or "none"), tostring(sent.ok), sent.reason and (tostring(sent.reason):gsub("%s", "_")) or "none",
    sent.at) or "exitSent none"
  ExitPrompt.lines(view.exitPrompt, g, lines)
  lines[#lines + 1] = GuestUi.line(view, g)
  BossBar.lines(view.bossBar, g, lines)
  BoonMenu.lines(view.boonMenu, g, lines)
  RunClearView.lines(view.runClear, g, lines)
  CutsceneView.lines(view.cutsceneView, g, lines)
  CutscenePlay.lines(view.cutscenePlay, lines)
  RoomIntro.lines(view.roomIntro, lines)
  local cutSent = view.cutsceneSent
  lines[#lines + 1] = cutSent and ("cutsceneSent n=%d id=%s op=%s ok=%s reason=%s at=%.3f"):format(cutSent.n,
    tostring(cutSent.id or "none"), tostring(cutSent.op), tostring(cutSent.ok),
    cutSent.reason and (tostring(cutSent.reason):gsub("%s", "_")) or "none", cutSent.at) or "cutsceneSent none"
  DownNotice.lines(view.downNotice, g, lines)
  lines[#lines + 1] = Appearance.line(view.appearance or Appearance.new())
  StoryView.lines(view.story or StoryView.new(), g, lines, view.puppets)
  lines[#lines + 1] = Camera.line(view.camera or Camera.new(), "camera")
  WalletHud.lines(view.walletHud, g, view.ownWallet, lines)
  -- D056/D057: the dialogue state of the newest snapshot, the last request sent and the guest's dialogue view.
  local talk = view.talkSent
  lines[#lines + 1] = talk and ("talkSent n=%d op=%s k=%s ok=%s reason=%s at=%.3f to=%s"):format(talk.n, talk.op,
    tostring(talk.k or "none"), tostring(talk.ok), talk.reason and (tostring(talk.reason):gsub("%s", "_")) or "none",
    talk.at, talk.local_ and "local" or "authority") or "talkSent none"
  DialogueView.lines(view.talkView, g, lines)
  TalkLocal.lines(view.talkLocal, lines)
  if view.uplink then lines[#lines + 1] = SeatUplink.line(view.uplink) end
  Puppet.doorLines(view.puppets, lines)
  local counts = {}
  for kind, count in pairs(view.eventCounts) do counts[#counts + 1] = kind .. "=" .. count end
  table.sort(counts)
  lines[#lines + 1] = "viewEvents " .. (#counts > 0 and table.concat(counts, " ") or "none")
  lines[#lines + 1] = ("speechSync played=%d lastCue=%s"):format(
    view.speechPlayed or 0, tostring(view.speechLastCue or "none"))
  lines[#lines + 1] = ("teleportSync tpObserved=%d tpSteps=%d fallbackRecovered=%d"):format(
    view.tpObserved or 0, view.tpSteps or 0, view.fallbackRecovered or 0)
  -- D041: SetAnimation calls on puppets by source, anim events the state
  -- already carried (covered), and the fallback clips by unit.
  local calls = view.presentCalls or { derived = 0, fallback = 0 }
  local total = calls.derived + calls.fallback
  local fallback = {}
  for name, n in pairs(view.fallbackClips or {}) do fallback[#fallback + 1] = name .. "=" .. n end
  table.sort(fallback)
  local files = {}
  for key, err in pairs(view.present and view.present.fileErrors or {}) do files[#files + 1] = key .. ":" .. tostring(err):gsub("%s", "_") end
  table.sort(files)
  lines[#lines + 1] = ("present derived=%d fallback=%d derivedShare=%s covered=%d projCovered=%d projFallback=%d dataErrors=%s fallbackClips=%s"):format(
    calls.derived, calls.fallback, total > 0 and ("%.3f"):format(calls.derived / total) or "none", view.presentCovered or 0,
    view.projCovered or 0, view.projFallback or 0, #files > 0 and table.concat(files, ",") or "none",
    #fallback > 0 and table.concat(fallback, ",", 1, math.min(#fallback, 40)) or "none")
  local drops = {}
  for why, n in pairs(view.dropped or {}) do drops[#drops + 1] = why .. "=" .. n end
  table.sort(drops)
  lines[#lines + 1] = ("viewGuard highTick=%s highInst=%s waitingRoom=%d ownMissing=%d errors=%d heldOnError=%d drops=%s"):format(
    tostring(view.highTick), tostring(view.highInst), view.waitingRoom or 0, view.ownMissing or 0, view.errors or 0,
    view.heldOnError or 0, #drops > 0 and table.concat(drops, ",") or "none")
  local text = view.damageText
  if text then
    local c = text.counts
    local recent = {}
    for i = math.max(1, #text.log - 7), #text.log do
      local e = text.log[i]
      recent[#recent + 1] = ("%s@%s:%s:%s%s"):format(e.own and "own" or tostring(e.k), tostring(e.tick), tostring(e.amount),
        e.src, e.crit and ":crit" or "")
    end
    lines[#lines + 1] = ("dmgText seq=%d state=%d own=%d event=0 crit=0 covered=0 noPuppet=%d errors=%d recent=%s"):format(
      text.seq, c.state or 0, c.own or 0, c.noPuppet or 0, c.errors or 0, #recent > 0 and table.concat(recent, ",") or "none")
  end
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
      lines[#lines + 1] = ("seatHud hp=%s mhp=%s mp=%s mmp=%s ack=%s blk=%s bmv=%s"):format(tostring(hud.hp), tostring(hud.mhp),
        tostring(hud.mp), tostring(hud.mmp), tostring(newest.ack[view.seat]),
        type(hud.blk) == "table" and table.concat(hud.blk, ",") or "none", tostring(hud.bmv == true))
    end
  end
  lines[#lines + 1] = Fallback.line(view.fallbacks, "viewFallbacks")
  if view.netHud then lines[#lines + 1] = Fallback.line(view.netHud.fallbacks, "netHudFallbacks") end
  lines[#lines + 1] = Fallback.line(Fallback.global(), "globalFallbacks")
  Puppet.lines(view.puppets, g, lines)
end

local function ids(g, group)
  if type(g.GetIds) ~= "function" then return {} end
  local ok, result = pcall(g.GetIds, { Name = group })
  return ok and type(result) == "table" and result or {}
end

-- D040 display only from the authority. The gameplay objects the local
-- engine shows: units of the gameplay teams, active exit doors, entries of
-- the local gameplay registries and the gate's watched local spawns. Each
-- must be the local hero, a puppet (spawned for an authority entity) or a
-- native map object the view took over (an authority obj with that id);
-- anything else is reported as foreign. Hidden local spawns (alpha 0, the
-- gate's spawn watch) are not visible. The local hero's own projectiles are
-- engine projectiles without a Thing id: the prediction exception.
function View.localObjects(view, g, gateState)
  local candidates, order = {}, {}
  local function add(id, source)
    if type(id) ~= "number" or id <= 0 or candidates[id] then return end
    candidates[id] = source
    order[#order + 1] = id
  end
  for _, group in ipairs({ "EnemyTeam", "HeroTeam", "ExitDoors" }) do
    for _, id in ipairs(ids(g, group)) do add(id, group) end
  end
  for _, name in ipairs({ "LootObjects", "ActiveEnemies", "RequiredKillEnemies" }) do
    for id in pairs(type(g[name]) == "table" and g[name] or {}) do add(id, name) end
  end
  local map = type(g.MapState) == "table" and g.MapState or {}
  for _, name in ipairs({ "ActiveObstacles", "RoomRequiredObjects" }) do
    for id in pairs(type(map[name]) == "table" and map[name] or {}) do add(id, name) end
  end
  local hidden = gateState and gateState.localSpawned or {}
  for id in pairs(hidden) do add(id, "localSpawn") end
  table.sort(order)
  local hero = view and view.puppets and view.puppets.ownHero -- the local hero id View.update was given
  local byId = view and view.puppets and view.puppets.byId or {}
  local natives = {}
  for _, p in pairs(view and view.puppets and view.puppets.byKey or {}) do
    if p.native and p.id then natives[p.id] = p end
  end
  local result = { checked = 0, hero = 0, puppet = 0, native = 0, hidden = 0, foreign = {} }
  for _, id in ipairs(order) do
    local exists = type(g.IdExists) ~= "function" or g.IdExists({ Id = id }) == true
    if exists then
      result.checked = result.checked + 1
      if id == hero then result.hero = result.hero + 1
      elseif byId[id] then result.puppet = result.puppet + 1
      elseif natives[id] then result.native = result.native + 1
      elseif hidden[id] then result.hidden = result.hidden + 1
      else
        local name
        if type(g.GetName) == "function" then
          local ok, value = pcall(g.GetName, { Id = id })
          name = ok and value or nil
        end
        result.foreign[#result.foreign + 1] = ("%d:%s:%s"):format(id, tostring(name), candidates[id])
      end
    end
  end
  return result
end

function View.localLines(view, g, gateState, lines)
  local r = View.localObjects(view, g, gateState)
  lines[#lines + 1] = ("viewLocal checked=%d hero=%d puppet=%d native=%d hidden=%d foreign=%d subset=%s ownProjSkipped=%d ids=%s"):format(
    r.checked, r.hero, r.puppet, r.native, r.hidden, #r.foreign, tostring(#r.foreign == 0),
    view and view.ownProjSkipped or 0, #r.foreign > 0 and table.concat(r.foreign, ",", 1, math.min(#r.foreign, 20)) or "none")
  -- D040 messages to the authority (client/connection.lua send whitelist).
  local sent = view and view.sent
  if sent then
    local parts = {}
    for t, n in pairs(sent.allowed) do parts[#parts + 1] = t .. "=" .. n end
    table.sort(parts)
    local refused = {}
    for t, n in pairs(sent.refused) do refused[#refused + 1] = t .. "=" .. n end
    table.sort(refused)
    lines[#lines + 1] = ("viewSend %s refused=%s"):format(#parts > 0 and table.concat(parts, " ") or "none",
      #refused > 0 and table.concat(refused, ",") or "none")
  end
end

-- Optional gate state is the module in hack/guest_gate.lua.
function View.publish(path, view, g, gateStatus, gateState, extra)
  local lines = { ("view=2 utc=%.3f"):format(os.time()) }
  for _, line in ipairs(extra or {}) do lines[#lines + 1] = line end
  if gateStatus and gateState then gateStatus.lines(gateState, g, lines) end
  Puppet.localLines(g, lines)
  if view then View.lines(view, g, lines) end
  local ok, err = pcall(View.localLines, view, g, gateState, lines)
  if not ok then lines[#lines + 1] = "viewLocal error=" .. tostring(err):gsub("%s", "_"):sub(1, 160) end
  lines[#lines + 1] = "viewStatus=complete"
  local file, err = io.open(path, "wb")
  if not file then return nil, err end
  file:write(table.concat(lines, "\n"), "\n")
  file:close()
  return true
end

return View
