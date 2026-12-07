-- D137 v0.2.0 Single Authoritative Real-Network Parameter Budget (§3.1–§3.5).
-- Pure Lua 5.2/5.3, zero external dependencies, read-only exported table.
-- Consumed by net/tcp.lua, net/steam_transport.lua, authority/hub_stream.lua,
-- protocol/messages.lua, protocol/bin_wire.lua, and Wave-2 prediction/authority modules.

local function freeze(tbl)
  return setmetatable({}, {
    __index = tbl,
    __newindex = function(_, key)
      error("NetBudget is read-only (attempted write to '" .. tostring(key) .. "')", 2)
    end,
    __pairs = function()
      return pairs(tbl)
    end,
    __ipairs = function()
      return ipairs(tbl)
    end,
    __len = function()
      return #tbl
    end,
    __metatable = false,
  })
end

local SIM_HZ = 60
local SIM_DT = 1 / SIM_HZ
local SNAP_HZ = 30
local SNAP_DT = 1 / SNAP_HZ

local T_BUF_MIN_MS = 66.7
local T_BUF_MAX_MS = 200.0
local T_BUF_LOCALHOST_MS = 33.3
local LOCALHOST_RTT_MAX_MS = 1.5
local LOCALHOST_JITTER_MAX_MS = 0.5

-- Pure adaptive jitter buffer formula (§3.1, §3.5):
--   Loopback (rttMs <= 1.5 and jitterSigmaMs <= 0.5): 33.3 ms
--   Otherwise: clamp(2 * Ts + 3 * sigma_j, 66.7, 200.0)
local function computeTargetBufferMs(rttMs, jitterSigmaMs)
  local rtt = (type(rttMs) == "number" and rttMs == rttMs and rttMs >= 0) and rttMs or 0
  local jitter = (type(jitterSigmaMs) == "number" and jitterSigmaMs == jitterSigmaMs and jitterSigmaMs >= 0)
    and jitterSigmaMs or 0
  if rtt <= LOCALHOST_RTT_MAX_MS and jitter <= LOCALHOST_JITTER_MAX_MS then
    return T_BUF_LOCALHOST_MS
  end
  local tsMs = SNAP_DT * 1000
  local raw = 2 * tsMs + 3 * jitter
  if raw < T_BUF_MIN_MS then
    return T_BUF_MIN_MS
  end
  if raw > T_BUF_MAX_MS then
    return T_BUF_MAX_MS
  end
  return raw
end

local RAW = {
  -- Tick rates & step intervals (§3.1)
  SIM_HZ = SIM_HZ,
  SIM_DT = SIM_DT,
  SNAP_HZ = SNAP_HZ,
  SNAP_DT = SNAP_DT,

  -- Authoritative history & validation windows (§3.1, §3.3)
  HISTORY_RING_LEN = 31,      -- closed interval [now - 500 ms, now] @ 60 Hz
  W_MAX_MS = 250,             -- E_HIT shooter rewind clamp ceiling
  W_CATCH_MS = 100,           -- slow projectile sweep catch-up window
  W_EXIST_MS = 500,           -- E_HURT victim existence validation window
  W_HIT_LATE_MS = 500,        -- activeFireInstances post-t_end late hit grace
  SUSPECT_SILENCE_MS = 250,   -- MP-01 E_POSE silence handover threshold

  -- Adaptive interpolation & extrapolation bounds (§3.1, §3.5)
  T_BUF_MIN_MS = T_BUF_MIN_MS,
  T_BUF_MAX_MS = T_BUF_MAX_MS,
  T_BUF_LOCALHOST_MS = T_BUF_LOCALHOST_MS,
  LOCALHOST_RTT_MAX_MS = LOCALHOST_RTT_MAX_MS,
  LOCALHOST_JITTER_MAX_MS = LOCALHOST_JITTER_MAX_MS,
  EXTRAPOLATE_MAX_MS = 250,
  OBSTACLE_EXTRAPOLATE_MAX_MS = 35,

  -- 3-Lane wire & pacing budgets (§3.4)
  ACK_BASELINE_RING_K = 32,
  LANE1_MAX_PACKET_BYTES = 1150,
  TCP_BULK_CHUNK_BYTES = 2048,
  STEAM_BULK_PENDING_LIMIT = 16384,

  -- Retail SJSON movement & dash bounds (§2.1, §3.1)
  HERO_BASE_SPEED = 540,
  BLINK_BASE_RANGE = 320,
  BLINK_MAX_RANGE = 450,
  BLINK_DURATION_SEC = 0.20,
  DASH_IFRAME_MS = 266.7,

  -- Canonical 3-Lane identifiers & Steam ConfigureConnectionLanes schedule (§3.4)
  LANE_EVENT = 0,
  LANE_SNAPSHOT = 1,
  LANE_BULK = 2,
  LANE_COUNT = 3,
  STEAM_LANE_PRIORITIES = freeze({ 0, 1, 1 }),
  STEAM_LANE_WEIGHTS = freeze({ 1, 4, 1 }),

  -- Pure helper functions
  computeTargetBufferMs = computeTargetBufferMs,
}

return freeze(RAW)
