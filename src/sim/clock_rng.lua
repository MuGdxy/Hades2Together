-- src/sim/clock_rng.lua
-- D137 Layer-2 Offline Validation Harness:
-- Dual-clock simulation driver (_worldTime / _worldTimeUnmodified <-> W-13),
-- deterministic XH-01 PRNG streams (MRG32k3a, exact 53-bit float arithmetic across
-- Lua 5.1/LuaJIT/5.2/5.3/5.4/texlua) with bit-exact snapshot/restore,
-- and XH-03 deterministic gameplay timer scheduler ordered by (expireTick, priority, timerId).

local ClockRng = {}
ClockRng.__index = ClockRng

ClockRng.DEFAULT_HZ = 60
ClockRng.DEFAULT_DT = 1 / 60

local EPS = 1e-9

-- All XH-03 gameplay timer kinds (§5.2 + Wave-1B spec)
ClockRng.TIMER_KINDS = {
  boss_stage_wait = true,
  boss_invuln_wait = true,
  last_stand_window = true,
  dot_tick = true,
  spawn_wave = true,
  decay_tick = true,
  audio_cue_done = true,
  temp_armor_decay = true,
  frame_invuln_end = true,
  sprint_mana_drain = true,
  last_kill_window = true,
  unlock_exits_delay = true,
  major_quest_protect = true,
  familiar_guard_slow = true,
  familiar_guard_timescale = true,
  typhon_attack_windup = true,
  restored_entrance_walk = true,
  contract_exit_wait = true,
  notify_anim = true,
  notify_rotation = true,
  custom = true,
}

-- MRG32k3a constants (L'Ecuyer 1999)
-- Max intermediate product: 1403580 * 4294967087 ~= 6.03e15 < 2^53 (9.007e15),
-- guaranteeing bit-identical integer arithmetic in IEEE-754 double on every Lua runtime.
local M1 = 4294967087 -- 2^32 - 209
local M2 = 4294944443 -- 2^32 - 22853
local NORM = 1 / 4294967088 -- (M1 + 1)^-1

local function deepCopy(val, seen)
  if type(val) ~= "table" then
    return val
  end
  seen = seen or {}
  if seen[val] then
    return seen[val]
  end
  local out = {}
  seen[val] = out
  for k, v in pairs(val) do
    out[deepCopy(k, seen)] = deepCopy(v, seen)
  end
  return out
end

-- Seed mixer using pure 32-bit safe arithmetic (no Lua 5.3 bitwise dependency)
local function mixSeedStep(x)
  -- Lehmer-style multiplicative mixer modulo M1
  x = (x * 16807 + 1234567) % M1
  if x == 0 then
    x = 1
  end
  return x
end

local function makeRngStream(seed)
  local s = math.floor(tonumber(seed) or 1)
  s = ((s % M1) + M1) % M1
  if s == 0 then
    s = 1
  end
  local s10 = mixSeedStep(s)
  local s11 = mixSeedStep(s10 + 17)
  local s12 = mixSeedStep(s11 + 31)
  local s20 = (mixSeedStep(s12 + 53) % (M2 - 1)) + 1
  local s21 = (mixSeedStep(s20 + 79) % (M2 - 1)) + 1
  local s22 = (mixSeedStep(s21 + 97) % (M2 - 1)) + 1
  local st = {
    seed = math.floor(tonumber(seed) or 1),
    s10 = s10,
    s11 = s11,
    s12 = s12,
    s20 = s20,
    s21 = s21,
    s22 = s22,
    cursor = 0,
    hasSpare = false,
    spareVal = 0.0,
  }
  return st
end

local function stepStreamRaw(st)
  local p1 = (1403580 * st.s11 - 810728 * st.s10) % M1
  st.s10, st.s11, st.s12 = st.s11, st.s12, p1

  local p2 = (527612 * st.s22 - 1370589 * st.s20) % M2
  st.s20, st.s21, st.s22 = st.s21, st.s22, p2

  st.cursor = st.cursor + 1
  local z = (p1 - p2) % M1
  -- Map to [0, 1) strictly (never returning 1.0)
  return z * NORM
end

local function normalizeClockDomain(domain)
  if domain == "unmodified" or domain == "unscaled" then
    return "unmodified"
  end
  return "gameplay"
end

function ClockRng.new(opts)
  opts = opts or {}
  local hz = opts.hz or ClockRng.DEFAULT_HZ
  assert(type(hz) == "number" and hz > 0, "hz must be a positive number")
  local seed = opts.seed ~= nil and opts.seed or 12345

  local self = setmetatable({
    hz = hz,
    defaultDt = 1 / hz,
    tick = opts.tick or 0,
    worldTime = opts.worldTime or 0.0,
    worldTimeUnmodified = opts.worldTimeUnmodified or 0.0,
    timeScale = opts.timeScale ~= nil and opts.timeScale or 1.0,
    startTimestamp = opts.startTimestamp or 1700000000.0,
    rngStreams = {},
    nextRngId = 1,
    timers = {},
    nextTimerId = 1,
    firedHistory = {},
  }, ClockRng)

  self:randomseed(seed, 1)
  return self
end

function ClockRng:setTimeScale(scale)
  assert(type(scale) == "number" and scale >= 0, "timeScale must be >= 0")
  self.timeScale = scale
  return self.timeScale
end

function ClockRng:getTimeScale()
  return self.timeScale
end

function ClockRng:getTime()
  return self.startTimestamp + self.worldTimeUnmodified
end

function ClockRng:getWorldTime()
  return self.worldTime
end

function ClockRng:getWorldTimeUnmodified()
  return self.worldTimeUnmodified
end

-- ==================== XH-01 Deterministic PRNG ====================

function ClockRng:_ensureStream(id)
  local streamId = (id ~= nil and id > 0) and id or 1
  local st = self.rngStreams[streamId]
  if not st then
    st = makeRngStream(12345 + streamId * 7919)
    self.rngStreams[streamId] = st
    if streamId >= self.nextRngId then
      self.nextRngId = streamId + 1
    end
  end
  return st, streamId
end

function ClockRng:randomseed(seed, id)
  local streamId
  if id == nil or id < 0 then
    streamId = self.nextRngId
    self.nextRngId = self.nextRngId + 1
  else
    streamId = math.floor(id)
    if streamId >= self.nextRngId then
      self.nextRngId = streamId + 1
    end
  end
  self.rngStreams[streamId] = makeRngStream(seed)
  return streamId
end

function ClockRng:random(id)
  local st = self:_ensureStream(id)
  return stepStreamRaw(st)
end

function ClockRng:randomint(low, high, id)
  local lo, hi, streamId
  if high == nil then
    lo = 1
    hi = math.floor(low)
    streamId = id
  else
    lo = math.floor(low)
    hi = math.floor(high)
    streamId = id
  end
  if hi < lo then
    lo, hi = hi, lo
  end
  local st = self:_ensureStream(streamId)
  local u = stepStreamRaw(st)
  local span = hi - lo + 1
  local offset = math.floor(u * span)
  if offset >= span then
    offset = span - 1
  end
  return lo + offset
end

function ClockRng:randomgaussian(id)
  local st = self:_ensureStream(id)
  if st.hasSpare then
    st.hasSpare = false
    return st.spareVal
  end
  local u1 = stepStreamRaw(st)
  if u1 < 1e-12 then
    u1 = 1e-12
  end
  local u2 = stepStreamRaw(st)
  local r = math.sqrt(-2.0 * math.log(u1))
  local theta = 2.0 * math.pi * u2
  st.spareVal = r * math.sin(theta)
  st.hasSpare = true
  return r * math.cos(theta)
end

function ClockRng:snapshotRng()
  local streams = {}
  for id, st in pairs(self.rngStreams) do
    streams[id] = {
      seed = st.seed,
      s10 = st.s10,
      s11 = st.s11,
      s12 = st.s12,
      s20 = st.s20,
      s21 = st.s21,
      s22 = st.s22,
      cursor = st.cursor,
      hasSpare = st.hasSpare,
      spareVal = st.spareVal,
    }
  end
  return {
    nextRngId = self.nextRngId,
    streams = streams,
  }
end

function ClockRng:restoreRng(snap)
  assert(type(snap) == "table" and type(snap.streams) == "table", "invalid RNG snapshot")
  self.nextRngId = snap.nextRngId or 1
  self.rngStreams = {}
  for id, st in pairs(snap.streams) do
    self.rngStreams[id] = {
      seed = st.seed,
      s10 = st.s10,
      s11 = st.s11,
      s12 = st.s12,
      s20 = st.s20,
      s21 = st.s21,
      s22 = st.s22,
      cursor = st.cursor,
      hasSpare = st.hasSpare,
      spareVal = st.spareVal,
    }
  end
end

-- ==================== XH-03 Deterministic Timer Scheduler ====================

function ClockRng:scheduleTimer(spec)
  assert(type(spec) == "table", "scheduleTimer requires a spec table")
  local kind = spec.kind or "custom"
  local domain = normalizeClockDomain(spec.clockDomain)
  local timerId = self.nextTimerId
  self.nextTimerId = self.nextTimerId + 1

  local delaySec = spec.delaySec
  if delaySec == nil then
    delaySec = spec.remainingSec
  end
  if delaySec == nil then
    delaySec = spec.durationSec
  end

  local useExpireTick = (spec.expireTick ~= nil and delaySec == nil)
  local expireTick = spec.expireTick
  if expireTick == nil then
    local effScale = (domain == "gameplay" and self.timeScale > 0) and self.timeScale or 1.0
    local delay = tonumber(delaySec) or 0
    local estTicks = math.max(0, math.floor((delay / (self.defaultDt * effScale)) + 0.5))
    expireTick = self.tick + estTicks
  end

  local timer = {
    timerId = timerId,
    kind = kind,
    clockDomain = domain,
    remainingSec = delaySec ~= nil and math.max(0, tonumber(delaySec)) or nil,
    useExpireTick = useExpireTick,
    expireTick = expireTick,
    scheduledTick = self.tick,
    priority = spec.priority ~= nil and spec.priority or 100,
    cancelToken = spec.cancelToken,
    targetKey = spec.targetKey,
    payload = spec.payload ~= nil and deepCopy(spec.payload) or nil,
    callback = spec.callback,
    intervalSec = spec.intervalSec,
    repeatCount = spec.repeatCount, -- nil = one-shot, number > 0 = remaining repeats, -1 = infinite
    canceled = false,
  }
  self.timers[timerId] = timer
  return timerId
end

function ClockRng:cancelTimer(timerIdOrToken)
  local canceled = 0
  if type(timerIdOrToken) == "number" then
    local t = self.timers[timerIdOrToken]
    if t and not t.canceled then
      t.canceled = true
      self.timers[timerIdOrToken] = nil
      canceled = 1
    end
  elseif type(timerIdOrToken) == "string" then
    for id, t in pairs(self.timers) do
      if t.cancelToken == timerIdOrToken and not t.canceled then
        t.canceled = true
        self.timers[id] = nil
        canceled = canceled + 1
      end
    end
  end
  return canceled
end

function ClockRng:getPendingTimers()
  local list = {}
  for _, t in pairs(self.timers) do
    if not t.canceled then
      list[#list + 1] = {
        timerId = t.timerId,
        kind = t.kind,
        clockDomain = t.clockDomain,
        remainingSec = t.remainingSec,
        expireTick = t.expireTick,
        priority = t.priority,
        cancelToken = t.cancelToken,
        targetKey = t.targetKey,
        payload = deepCopy(t.payload),
      }
    end
  end
  table.sort(list, function(a, b)
    if a.expireTick ~= b.expireTick then
      return a.expireTick < b.expireTick
    end
    if a.priority ~= b.priority then
      return a.priority < b.priority
    end
    return a.timerId < b.timerId
  end)
  return list
end

local function compareTimers(a, b)
  if a.expireTick ~= b.expireTick then
    return a.expireTick < b.expireTick
  end
  if a.priority ~= b.priority then
    return a.priority < b.priority
  end
  return a.timerId < b.timerId
end

function ClockRng:step(dt)
  dt = dt or self.defaultDt
  assert(type(dt) == "number" and dt > 0, "dt must be a positive number")

  self.tick = self.tick + 1
  local scaledDt = dt * self.timeScale
  self.worldTime = self.worldTime + scaledDt
  self.worldTimeUnmodified = self.worldTimeUnmodified + dt

  local due = {}
  for _, t in pairs(self.timers) do
    if not t.canceled then
      if t.useExpireTick then
        if self.tick >= t.expireTick then
          due[#due + 1] = t
        end
      else
        local stepDelta = (t.clockDomain == "unmodified") and dt or scaledDt
        t.remainingSec = t.remainingSec - stepDelta
        if t.remainingSec <= EPS then
          -- Lock effective expireTick if timeScale shifted it
          if t.expireTick > self.tick then
            t.expireTick = self.tick
          end
          due[#due + 1] = t
        end
      end
    end
  end

  table.sort(due, compareTimers)

  local fired = {}
  for i = 1, #due do
    local t = due[i]
    -- Re-check canceled in case an earlier timer in the same tick canceled this one via cancelToken
    if not t.canceled and self.timers[t.timerId] == t then
      local keepRepeating = false
      if t.intervalSec and t.intervalSec > 0 then
        if t.repeatCount == -1 then
          keepRepeating = true
        elseif type(t.repeatCount) == "number" and t.repeatCount > 1 then
          t.repeatCount = t.repeatCount - 1
          keepRepeating = true
        end
      end

      if keepRepeating then
        t.remainingSec = (t.remainingSec or 0) + t.intervalSec
        local effScale = (t.clockDomain == "gameplay" and self.timeScale > 0) and self.timeScale or 1.0
        t.expireTick = self.tick + math.max(1, math.floor((t.intervalSec / (self.defaultDt * effScale)) + 0.5))
      else
        self.timers[t.timerId] = nil
      end

      local record = {
        timerId = t.timerId,
        kind = t.kind,
        clockDomain = t.clockDomain,
        priority = t.priority,
        cancelToken = t.cancelToken,
        targetKey = t.targetKey,
        payload = deepCopy(t.payload),
        tick = self.tick,
        worldTime = self.worldTime,
        worldTimeUnmodified = self.worldTimeUnmodified,
      }
      fired[#fired + 1] = record
      self.firedHistory[#self.firedHistory + 1] = record

      if type(t.callback) == "function" then
        t.callback(record, self)
      end
    end
  end

  return {
    tick = self.tick,
    worldTime = self.worldTime,
    worldTimeUnmodified = self.worldTimeUnmodified,
    fired = fired,
  }
end

function ClockRng:stepTicks(n, dt)
  local allFired = {}
  for _ = 1, n do
    local res = self:step(dt)
    for i = 1, #res.fired do
      allFired[#allFired + 1] = res.fired[i]
    end
  end
  return {
    tick = self.tick,
    worldTime = self.worldTime,
    worldTimeUnmodified = self.worldTimeUnmodified,
    fired = allFired,
  }
end

-- ==================== Dual-Clock Cooldown Helpers (UtilityLogic.lua:807-864) ====================

function ClockRng:checkCooldown(cooldowns, name, duration, unmodified)
  if name == nil or duration == nil or duration <= 0.0 then
    return true
  end
  if cooldowns[name] == nil then
    cooldowns[name] = -999
  end
  local now = unmodified and self.worldTimeUnmodified or self.worldTime
  if now > cooldowns[name] + duration - EPS then
    cooldowns[name] = now
    return true
  end
  return false
end

function ClockRng:checkCooldownNoTrigger(cooldowns, name, duration, unmodified)
  if name == nil or duration == nil or cooldowns[name] == nil then
    return true
  end
  local now = unmodified and self.worldTimeUnmodified or self.worldTime
  return now > cooldowns[name] + duration - EPS
end

function ClockRng:triggerCooldown(cooldowns, name, unmodified)
  if name == nil then
    return
  end
  cooldowns[name] = unmodified and self.worldTimeUnmodified or self.worldTime
end

-- ==================== Clock + Full Snapshot / Restore ====================

function ClockRng:snapshotClock()
  return {
    hz = self.hz,
    defaultDt = self.defaultDt,
    tick = self.tick,
    worldTime = self.worldTime,
    worldTimeUnmodified = self.worldTimeUnmodified,
    timeScale = self.timeScale,
    startTimestamp = self.startTimestamp,
  }
end

function ClockRng:restoreClock(snap)
  assert(type(snap) == "table", "invalid clock snapshot")
  self.hz = snap.hz or self.hz
  self.defaultDt = snap.defaultDt or (1 / self.hz)
  self.tick = snap.tick or 0
  self.worldTime = snap.worldTime or 0.0
  self.worldTimeUnmodified = snap.worldTimeUnmodified or 0.0
  self.timeScale = snap.timeScale ~= nil and snap.timeScale or 1.0
  self.startTimestamp = snap.startTimestamp or self.startTimestamp
end

function ClockRng:snapshotTimers()
  local saved = {}
  for id, t in pairs(self.timers) do
    saved[id] = {
      timerId = t.timerId,
      kind = t.kind,
      clockDomain = t.clockDomain,
      remainingSec = t.remainingSec,
      useExpireTick = t.useExpireTick,
      expireTick = t.expireTick,
      scheduledTick = t.scheduledTick,
      priority = t.priority,
      cancelToken = t.cancelToken,
      targetKey = t.targetKey,
      payload = deepCopy(t.payload),
      callback = t.callback,
      intervalSec = t.intervalSec,
      repeatCount = t.repeatCount,
      canceled = t.canceled,
    }
  end
  return {
    nextTimerId = self.nextTimerId,
    timers = saved,
  }
end

function ClockRng:restoreTimers(snap)
  assert(type(snap) == "table" and type(snap.timers) == "table", "invalid timers snapshot")
  self.nextTimerId = snap.nextTimerId or 1
  self.timers = {}
  for id, t in pairs(snap.timers) do
    self.timers[id] = {
      timerId = t.timerId,
      kind = t.kind,
      clockDomain = t.clockDomain,
      remainingSec = t.remainingSec,
      useExpireTick = t.useExpireTick,
      expireTick = t.expireTick,
      scheduledTick = t.scheduledTick,
      priority = t.priority,
      cancelToken = t.cancelToken,
      targetKey = t.targetKey,
      payload = deepCopy(t.payload),
      callback = t.callback,
      intervalSec = t.intervalSec,
      repeatCount = t.repeatCount,
      canceled = t.canceled,
    }
  end
end

function ClockRng:snapshot()
  return {
    clock = self:snapshotClock(),
    rng = self:snapshotRng(),
    timers = self:snapshotTimers(),
  }
end

function ClockRng:restore(snap)
  assert(type(snap) == "table", "invalid full snapshot")
  if snap.clock then
    self:restoreClock(snap.clock)
  end
  if snap.rng then
    self:restoreRng(snap.rng)
  end
  if snap.timers then
    self:restoreTimers(snap.timers)
  end
end

return ClockRng
