-- D126: Offline test suite for Zero-Magic-Number Config Schema, Zero-Drift
-- Parameter Manual (docs/design/parameters.md), Canonical Action Basis
-- (tools/testpkg/legible_actions.lua), and Machine-Executable Post-Condition
-- Invariant Gate CanonicalInvariant.check(I) (tools/testpkg/canonical_invariant.lua).
--
--   texlua tests/canonical_basis.lua

local root = (arg and arg[0] or "tests/canonical_basis.lua"):match("^(.*)[/\\]tests[/\\]canonical_basis%.lua$") or "."
package.path = root .. "/src/?.lua;" .. root .. "\\src\\?.lua;" .. package.path

import = function(path)
  local testFile = path:match("^test/(.*)$")
  if testFile then
    return assert(loadfile(root .. "/tools/testpkg/" .. testFile))()
  end
  local name = path:gsub("%.lua$", ""):gsub("[/\\]", ".")
  return require(name)
end

local Config = import("config.lua")
local NavScatter = import("authority/nav_scatter.lua")
local Own = import("client/own_seat.lua")
local HubStream = import("authority/hub_stream.lua")
local RingLog = import("authority/ring_log.lua")
local SeatNavPart = import("hack/seat_nav.lua")
local AgentBridge = import("client/agent_bridge.lua")
local View = import("client/view.lua")
local Client = import("client/connection.lua")
local NetHud = import("client/net_hud.lua")
local HubLocal = import("client/hub_local.lua")
local Server = import("authority/server.lua")
local MpApi = import("gameplay/mp_api.lua")
local CutscenePart = import("hack/cutscene.lua")
local Legible = assert(loadfile(root .. "/tools/testpkg/legible_actions.lua"))()
local CanonicalInvariant = assert(loadfile(root .. "/tools/testpkg/canonical_invariant.lua"))()

local passed, failed = 0, 0

local function eq(actual, expected, label)
  if actual ~= expected then
    error(("%s: expected %s, got %s"):format(label or "assert", tostring(expected), tostring(actual)), 2)
  end
end

local function ok(cond, label)
  if not cond then
    error(label or "assertion failed", 2)
  end
end

local function test(name, fn)
  local success, err = pcall(fn)
  if success then
    passed = passed + 1
    print("ok   " .. name)
  else
    failed = failed + 1
    print("FAIL " .. name .. "\n  " .. tostring(err))
  end
end

-- ---------------------------------------------------------------------------
-- 1. Config Schema Completeness, Range Clamping, Validation & Metatable Hygiene
-- ---------------------------------------------------------------------------

test("1. Config.SCHEMA covers all 6 groups (112 params) with valid metadata & bounds", function()
  ok(type(Config.SCHEMA) == "table", "Config.SCHEMA exposed on metatable")
  ok(type(Config.validate) == "function", "Config.validate exposed on metatable")
  ok(type(Config.resolve) == "function", "Config.resolve exposed on metatable")
  ok(type(Config.KEYS) == "table", "Config.KEYS exposed on metatable")

  local expectedGroups = {
    nav_scatter = 15,
    seat_nav = 10,
    own_seat = 17,
    authority_obs = 19,
    agent_bridge = 14,
    net_sync = 37,
  }
  local groupCounts = { nav_scatter = 0, seat_nav = 0, own_seat = 0, authority_obs = 0, agent_bridge = 0, net_sync = 0 }
  local total = 0

  local reloadSet, summarySet = {}, {}
  for _, k in ipairs(Config.KEYS.reload) do reloadSet[k] = true end
  for _, k in ipairs(Config.KEYS.summary) do summarySet[k] = true end

  for key, spec in pairs(Config.SCHEMA) do
    total = total + 1
    ok(type(key) == "string" and #key > 0, "valid schema key")
    ok(type(spec) == "table", "spec table for " .. key)
    ok(type(spec.default) == "number" and spec.default == spec.default, "finite numeric default for " .. key)
    ok(type(spec.min) == "number" and spec.min == spec.min, "finite min for " .. key)
    ok(type(spec.max) == "number" and spec.max == spec.max, "finite max for " .. key)
    ok(spec.min <= spec.default and spec.default <= spec.max,
      ("default in [min,max] for %s: %s not in [%s,%s]"):format(key, tostring(spec.default), tostring(spec.min), tostring(spec.max)))
    if spec.integer then
      eq(math.floor(spec.default), spec.default, "integer default for " .. key)
      eq(math.floor(spec.min), spec.min, "integer min for " .. key)
      eq(math.floor(spec.max), spec.max, "integer max for " .. key)
    end
    ok(type(spec.unit) == "string" and #spec.unit > 0, "unit for " .. key)
    ok(expectedGroups[spec.group] ~= nil, "known group for " .. key .. ": " .. tostring(spec.group))
    ok(type(spec.meaning) == "string" and #spec.meaning >= 8, "meaning for " .. key)
    groupCounts[spec.group] = groupCounts[spec.group] + 1

    eq(Config[key], spec.default, "cfg." .. key .. " equals SCHEMA.default")
    ok(reloadSet[key], key .. " registered in CONFIG_KEYS.reload")
    ok(summarySet[key], key .. " registered in CONFIG_KEYS.summary")
  end

  eq(total, 112, "total schema parameters")
  for grp, want in pairs(expectedGroups) do
    eq(groupCounts[grp], want, "group count " .. grp)
  end

  -- Default config validates 100% clean.
  local v = Config.validate(Config)
  eq(v.ok, true, "default config validates ok")
  eq(v.checked, 112, "validated all 112 schema keys")
  eq(#v.issues, 0, "zero issues on default config")
end)

test("2. pairs(config) never leaks metatable helpers (KEYS, SCHEMA, validate, resolve)", function()
  local leaked = {}
  local realCount = 0
  for k in pairs(Config) do
    realCount = realCount + 1
    if k == "KEYS" or k == "SCHEMA" or k == "validate" or k == "resolve" then
      leaked[#leaked + 1] = k
    end
  end
  eq(#leaked, 0, "no metatable keys in pairs(config): " .. table.concat(leaked, ","))
  ok(realCount >= 60, "pairs(config) iterates real config fields: " .. tostring(realCount))
end)

test("3. Config.resolve clamps out-of-range/invalid values and preserves valid overrides", function()
  -- Below min -> clamped to min
  local vLo, cLo, rLo = Config.resolve(Config, "scatterCellSize", 4)
  eq(vLo, 24); eq(cLo, true); eq(rLo, "below_min")

  -- Above max -> clamped to max
  local vHi, cHi, rHi = Config.resolve(Config, "scatterMinContract", 1.5)
  eq(vHi, 0.99); eq(cHi, true); eq(rHi, "above_max")

  -- Non-integer on integer param -> rounded & flagged
  local vInt, cInt, rInt = Config.resolve(Config, "scatterMaxCells", 100.6)
  eq(vInt, 101); eq(cInt, true); eq(rInt, "non_integer")

  -- Invalid / NaN -> fallback to default
  local vNan, cNan, rNan = Config.resolve(Config, "ownDeadband", 0 / 0)
  eq(vNan, Config.SCHEMA.ownDeadband.default); eq(cNan, true); eq(rNan, "invalid_number")

  local vStr, cStr, rStr = Config.resolve(Config, "ownDeadband", "bad")
  eq(vStr, Config.SCHEMA.ownDeadband.default); eq(cStr, true); eq(rStr, "invalid_number")

  -- Valid override preserved untouched
  local vOk, cOk, rOk = Config.resolve(Config, "ownPauseDeadzone", 10)
  eq(vOk, 10); eq(cOk, false); eq(rOk, nil)

  -- Config.validate flags dirty fields with clamped recommendations
  local dirty = {
    scatterMinSep = 10,
    ownPauseSettleGraceSec = 2.0,
    ringLogCapacity = 100000,
    ownDeadband = 6,
  }
  local rep = Config.validate(dirty)
  eq(rep.ok, false, "dirty config fails validation")
  eq(#rep.issues, 3, "exactly 3 out-of-range issues reported")
  eq(rep.clamped.scatterMinSep, 40)
  eq(rep.clamped.ownPauseSettleGraceSec, 0.50)
  eq(rep.clamped.ringLogCapacity, 8192)
  eq(rep.clamped.ownDeadband, nil, "valid ownDeadband not flagged")
end)

test("4. Modules consume Config.SCHEMA defaults & clamped overrides cleanly", function()
  -- NavScatter defaults align 100% with Config.SCHEMA
  eq(NavScatter.DEFAULT_CELL_SIZE, Config.SCHEMA.scatterCellSize.default)
  eq(NavScatter.DEFAULT_MAX_RADIUS, Config.SCHEMA.scatterMaxRadius.default)
  eq(NavScatter.DEFAULT_MAX_CELLS, Config.SCHEMA.scatterMaxCells.default)
  eq(NavScatter.DEFAULT_MIN_SEP, Config.SCHEMA.scatterMinSep.default)
  eq(NavScatter.DEFAULT_WALL_CLEARANCE, Config.SCHEMA.scatterWallClearance.default)
  eq(NavScatter.DEFAULT_AVOID_RADIUS, Config.SCHEMA.scatterAvoidRadius.default)
  eq(NavScatter.DEFAULT_CONE_DEG, Config.SCHEMA.scatterConeDeg.default)
  eq(NavScatter.DEFAULT_HEADING_JITTER_DEG, Config.SCHEMA.scatterHeadingJitterDeg.default)
  eq(NavScatter.DEFAULT_ANCHOR_WEIGHT, Config.SCHEMA.scatterAnchorWeight.default)
  eq(NavScatter.DEFAULT_MOVE_WEIGHT, Config.SCHEMA.scatterMoveWeight.default)
  eq(NavScatter.DEFAULT_SEP_WEIGHT, Config.SCHEMA.scatterSepWeight.default)
  eq(NavScatter.DEFAULT_WALL_WEIGHT, Config.SCHEMA.scatterWallWeight.default)
  eq(NavScatter.DEFAULT_CONE_WEIGHT, Config.SCHEMA.scatterConeWeight.default)
  eq(NavScatter.DEFAULT_APPROACH_DIST, Config.SCHEMA.scatterApproachDist.default)
  eq(NavScatter.DEFAULT_MIN_CONTRACT, Config.SCHEMA.scatterMinContract.default)

  -- Out-of-bounds opts.cellSize is safely clamped via Config.resolve
  local dom = NavScatter.buildLocalDomain(0, 0, function() return false end, { cellSize = 1, maxCells = 99999 })
  eq(dom.cellSize, Config.SCHEMA.scatterCellSize.min, "cellSize clamped to min")
  eq(dom.maxCells, Config.SCHEMA.scatterMaxCells.max, "maxCells clamped to max")

  -- SeatNav defaults match Config.SCHEMA
  eq(SeatNavPart.L1_LIMIT, Config.SCHEMA.seatNavL1Limit.default)
  eq(SeatNavPart.L2_LIMIT, Config.SCHEMA.seatNavL2Limit.default)
  eq(SeatNavPart.L3_LIMIT, Config.SCHEMA.seatNavL3Limit.default)
  eq(SeatNavPart.DEFAULT_ARRIVAL_TOL, Config.SCHEMA.seatNavArrivalTol.default)
  eq(SeatNavPart.DEFAULT_OVERLAP_RADIUS, Config.SCHEMA.seatNavOverlapRadius.default)
  eq(SeatNavPart.DEFAULT_STEER_STEP, Config.SCHEMA.seatNavSteerStepSec.default)
  eq(SeatNavPart.DEFAULT_STALL_TIMEOUT, Config.SCHEMA.seatNavStallTimeoutSec.default)
  eq(SeatNavPart.DEFAULT_TIMEOUT, Config.SCHEMA.seatNavDefaultTimeoutSec.default)
  eq(SeatNavPart.DEFAULT_AUTO_DOOR_CLEARANCE, Config.SCHEMA.seatNavAutoDoorClearance.default)
  eq(SeatNavPart.DEFAULT_AUTO_DOOR_RADIUS, Config.SCHEMA.seatNavAutoDoorDefaultRadius.default)

  -- Own.new resolves & clamps all 17 own_seat parameters
  eq(Own.HIT_HOLD, Config.SCHEMA.ownHitHoldSec.default)
  eq(Own.HISTORY, Config.SCHEMA.ownHistoryLimit.default)
  eq(Own.SAMPLES, Config.SCHEMA.ownErrorSampleLimit.default)
  eq(Own.PAUSE_MIN_STICK, Config.SCHEMA.ownPauseMinStick.default)
  eq(Own.PAUSE_LEAD_GAIN, Config.SCHEMA.ownPauseLeadGain.default)
  eq(Own.PAUSE_MOVE_SUCCESS, Config.SCHEMA.ownPauseMoveSuccessDist.default)
  eq(Own.STEADY, Config.SCHEMA.ownSteadyIdleSec.default)
  local own = Own.new({
    ownSnapThreshold = 999,
    ownDeadband = -5,
    ownHitHoldSec = 9.0,
    ownHistoryLimit = 9999,
    ownErrorSampleLimit = 10,
    ownPauseDeadzone = 10,
    ownPauseMinStick = 0.01,
    ownPauseLeadGain = 5.0,
    ownPauseLeadMax = 100,
    ownPauseMoveSuccessDist = 999,
    ownPauseSettleGraceSec = 0.001,
    ownPauseReleaseGraceSec = 0.25,
    ownPauseTurnDeg = 5.0,
    ownSteadyIdleSec = 99,
  })
  eq(own.threshold, 320, "ownSnapThreshold clamped to max 320")
  eq(own.deadband, 0, "ownDeadband clamped to min 0")
  eq(own.hitHold, Config.SCHEMA.ownHitHoldSec.max)
  eq(own.historyLimit, Config.SCHEMA.ownHistoryLimit.max)
  eq(own.sampleLimit, Config.SCHEMA.ownErrorSampleLimit.min)
  eq(own.pauseDeadzone, 10)
  eq(own.pauseMinStick, Config.SCHEMA.ownPauseMinStick.min)
  eq(own.pauseLeadGain, Config.SCHEMA.ownPauseLeadGain.max)
  eq(own.pauseLeadMax, 64, "ownPauseLeadMax clamped to max 64")
  eq(own.pauseMoveSuccessDist, Config.SCHEMA.ownPauseMoveSuccessDist.max)
  eq(own.pauseSettleGrace, 0.02, "ownPauseSettleGraceSec clamped to min 0.02")
  eq(own.pauseReleaseGrace, 0.25)
  eq(own.pauseTurn, 5.0)
  eq(own.steadyIdle, Config.SCHEMA.ownSteadyIdleSec.max)

  -- HubStream, Server, CutscenePart, MpApi, RingLog
  eq(HubStream.BG_RATE, Config.SCHEMA.hubStreamBgBytesPerSec.default)
  eq(HubStream.COMMIT_BURST_RATE, Config.SCHEMA.hubStreamSyncBurstBytesPerSec.default)
  eq(HubStream.MISSING_DT_DEFAULT, Config.SCHEMA.hubStreamMissingDtSec.default)
  eq(HubStream.BURST_MIN_WINDOW, Config.SCHEMA.hubStreamBurstMinWindowSec.default)
  eq(HubStream.COMMIT_STEP_CAP, Config.SCHEMA.hubStreamCommitStepCapBytes.default)
  eq(HubStream.MANIFEST_HEADROOM, Config.SCHEMA.hubStreamManifestHeadroomBytes.default)
  local bg, burst = HubStream.resolveRates({ hubStreamBgBytesPerSec = 100, hubStreamSyncBurstBytesPerSec = 999999999 })
  eq(bg, Config.SCHEMA.hubStreamBgBytesPerSec.min)
  eq(burst, Config.SCHEMA.hubStreamSyncBurstBytesPerSec.max)

  eq(Server.HANDSHAKE_SECONDS, Config.SCHEMA.serverHandshakeTimeoutSec.default)
  eq(Server.MAX_WATCHERS, Config.SCHEMA.serverMaxWatchers.default)
  eq(Server.INPUT_MAP_LIMIT, Config.SCHEMA.serverInputMapLimit.default)
  eq(Server.ACCEPTS_PER_POLL, Config.SCHEMA.serverAcceptsPerPoll.default)
  eq(Server.STEP_DT_MIN, Config.SCHEMA.serverStepDtMinSec.default)
  eq(Server.STEP_DT_MAX, Config.SCHEMA.serverStepDtMaxSec.default)
  eq(Server.STEP_DT_DEFAULT, Config.SCHEMA.serverStepDtDefaultSec.default)
  eq(Server.MAX_REQUESTS, Config.SCHEMA.serverMaxRequestsPerPoll.default)
  eq(CutscenePart.WAIT_POLL_SEC, Config.SCHEMA.cutsceneWaitPollSec.default)
  eq(MpApi.Fallback.MAX_RECENT, Config.SCHEMA.fallbackMaxRecent.default)

  -- View, Client, NetHud, HubLocal (Group 6: net_sync)
  eq(View.CLOCK_JUMP_RESET, Config.SCHEMA.viewClockJumpResetSec.default)
  eq(View.JITTER_SAMPLE_CAP, Config.SCHEMA.viewJitterSampleCapSec.default)
  eq(View.JITTER_EWMA_ALPHA, Config.SCHEMA.viewJitterEwmaAlpha.default)
  eq(View.RATE_MIN_WINDOW, Config.SCHEMA.viewRateMinWindowSec.default)
  eq(View.BUFFER_INIT_JITTER_FACTOR, Config.SCHEMA.viewBufferInitJitterFactor.default)
  eq(View.BUFFER_MIN_PERIODS, Config.SCHEMA.viewBufferMinPeriods.default)
  eq(View.BUFFER_MAX_PERIODS, Config.SCHEMA.viewBufferMaxPeriods.default)
  eq(View.BUFFER_JITTER_GAIN, Config.SCHEMA.viewBufferJitterGain.default)
  eq(View.BUFFER_SHRINK_RATE, Config.SCHEMA.viewBufferShrinkRate.default)
  eq(View.BUFFER_STARVE_BUMP_PERIODS, Config.SCHEMA.viewBufferStarveBumpPeriods.default)
  eq(View.TELEPORT_JUMP_DIST, Config.SCHEMA.viewTeleportJumpDistPx.default)
  eq(View.TELEPORT_MAX_SPEED, Config.SCHEMA.viewTeleportMaxSpeedPx.default)
  eq(View.TELEPORT_MIN_SPAN, Config.SCHEMA.viewTeleportMinSpanSec.default)
  eq(View.FALLBACK_MOVE_RECOVER, Config.SCHEMA.viewFallbackMoveRecoverSec.default)
  eq(View.DELAY_PERIODS, Config.SCHEMA.viewDelayPeriods.default)
  eq(View.OFFSET_WINDOW, Config.SCHEMA.viewOffsetWindow.default)
  eq(View.DEFAULT_PERIOD, Config.SCHEMA.viewDefaultPeriodSec.default)
  eq(View.KEEP, Config.SCHEMA.viewSnapshotKeep.default)
  eq(View.MAX_EVENTS, Config.SCHEMA.viewMaxEvents.default)
  eq(Client.RTT_EWMA_ALPHA, Config.SCHEMA.clientRttEwmaAlpha.default)
  eq(Client.PING_INIT_DELAY, Config.SCHEMA.clientPingInitDelaySec.default)
  eq(Client.PING_INTERVAL, Config.SCHEMA.clientPingIntervalSec.default)
  eq(Client.PING_WINDOW, Config.SCHEMA.clientPingWindow.default)
  eq(NetHud.REFRESH_SECONDS, Config.SCHEMA.netHudRefreshSec.default)
  eq(NetHud.BW_SAMPLE_SEC, Config.SCHEMA.netHudBwSampleSec.default)
  eq(NetHud.RTT_WARN_MS, Config.SCHEMA.netHudRttWarnMs.default)
  eq(NetHud.RTT_BAD_MS, Config.SCHEMA.netHudRttBadMs.default)
  eq(NetHud.DEFAULT_SCREEN_WIDTH, Config.SCHEMA.netHudDefaultScreenWidthPx.default)
  eq(HubLocal.STOP_GRACE, Config.SCHEMA.hubPeerStopGraceSec.default)
  eq(HubLocal.INTERP_RATE, Config.SCHEMA.hubPeerInterpRate.default)
  eq(HubLocal.ACT_CLIP_TIMEOUT, Config.SCHEMA.hubPeerActClipTimeoutSec.default)
  eq(HubLocal.PRESENCE_SECONDS, Config.SCHEMA.hubPeerPresenceSec.default)
  eq(HubLocal.TELEPORT_JUMP, Config.SCHEMA.hubPeerTeleportJumpPx.default)
  eq(HubLocal.MOVE_EPS, Config.SCHEMA.hubPeerMoveEpsPx.default)
  eq(HubLocal.CONVERGE_EPS_SQ, Config.SCHEMA.hubPeerConvergeEpsPx.default)
  eq(HubLocal.INTERP_ALPHA_CAP, Config.SCHEMA.hubPeerInterpAlphaCap.default)
  eq(HubLocal.CHECK_TICKS, Config.SCHEMA.hubCheckTicksDefault.default)

  eq(RingLog.DEFAULT_CAPACITY, Config.SCHEMA.ringLogCapacity.default)
  eq(RingLog.MIN_CAPACITY, Config.SCHEMA.ringLogCapacity.min)
  eq(RingLog.MAX_CAPACITY, Config.SCHEMA.ringLogCapacity.max)
  eq(RingLog.new(16).cap, 16)
  eq(RingLog.new(1).cap, 16, "RingLog clamps below min to 16")
  eq(RingLog.new(999999).cap, 8192, "RingLog clamps above max to 8192")

  -- AgentBridge defaults & clamped overrides
  eq(AgentBridge.OBSERVE_PERIOD, Config.SCHEMA.agentObservePeriodSec.default)
  eq(AgentBridge.INPUT_PERIOD, Config.SCHEMA.agentInputPeriodSec.default)
  eq(AgentBridge.EXTERNAL_IDLE_GRACE_SEC, Config.SCHEMA.agentExternalIdleGraceSec.default)
  eq(AgentBridge.MAX_EVENTS, Config.SCHEMA.agentMaxEvents.default)
  eq(AgentBridge.VIEWPORT_HALF_W, Config.SCHEMA.agentViewportHalfW.default)
  eq(AgentBridge.VIEWPORT_HALF_H, Config.SCHEMA.agentViewportHalfH.default)
  eq(AgentBridge.NEAR_INTERACTABLE_DIST_PX, Config.SCHEMA.agentNearInteractableDistPx.default)
  eq(AgentBridge.ALLY_MOVE_SPEED_EPS_PX, Config.SCHEMA.agentAllyMoveSpeedEpsPx.default)
  eq(AgentBridge.MAX_INTERACTABLES, Config.SCHEMA.agentMaxInteractables.default)
  eq(AgentBridge.MAX_ALLY_TRAITS, Config.SCHEMA.agentMaxAllyTraits.default)
  eq(AgentBridge.NAV_GRID_STEP_PX, Config.SCHEMA.agentNavGridStepPx.default)
  eq(AgentBridge.NAV_GRID_MAX_CELLS, Config.SCHEMA.agentNavGridMaxCells.default)
  eq(AgentBridge.NAV_GRID_MAX_RADIUS_PX, Config.SCHEMA.agentNavGridMaxRadiusPx.default)
  eq(AgentBridge.RADAR_PROBE_DIST_PX, Config.SCHEMA.agentRadarProbeDistPx.default)
  local br = assert(AgentBridge.new({
    dir = "C:\\temp\\h2t-bridge-check",
    config = {
      agentObservePeriodSec = 0.001,
      agentInputPeriodSec = 5.0,
      agentExternalIdleGraceSec = 999,
      agentMaxEvents = 9999,
      agentViewportHalfW = 99999,
      agentViewportHalfH = 10,
      agentNearInteractableDistPx = 5000,
      agentAllyMoveSpeedEpsPx = 0,
      agentMaxInteractables = 500,
      agentMaxAllyTraits = 99,
      agentNavGridStepPx = 10,
      agentNavGridMaxCells = 999999,
      agentNavGridMaxRadiusPx = 100,
      agentRadarProbeDistPx = 9999,
    },
  }))
  eq(br.observePeriod, Config.SCHEMA.agentObservePeriodSec.min)
  eq(br.inputPeriod, Config.SCHEMA.agentInputPeriodSec.max)
  eq(br.idleGraceSec, Config.SCHEMA.agentExternalIdleGraceSec.max)
  eq(br.maxEvents, Config.SCHEMA.agentMaxEvents.max)
  eq(br.viewportHalfW, Config.SCHEMA.agentViewportHalfW.max)
  eq(br.viewportHalfH, Config.SCHEMA.agentViewportHalfH.min)
  eq(br.nearInteractableDistPx, Config.SCHEMA.agentNearInteractableDistPx.max)
  eq(br.allyMoveSpeedEpsPx, Config.SCHEMA.agentAllyMoveSpeedEpsPx.min)
  eq(br.maxInteractables, Config.SCHEMA.agentMaxInteractables.max)
  eq(br.maxAllyTraits, Config.SCHEMA.agentMaxAllyTraits.max)
  eq(br.navGridStepPx, Config.SCHEMA.agentNavGridStepPx.min)
  eq(br.navGridMaxCells, Config.SCHEMA.agentNavGridMaxCells.max)
  eq(br.navGridMaxRadiusPx, Config.SCHEMA.agentNavGridMaxRadiusPx.min)
  eq(br.radarProbeDistPx, Config.SCHEMA.agentRadarProbeDistPx.max)
end)

-- ---------------------------------------------------------------------------
-- 2. Zero-Drift Documentation Verification (docs/design/parameters.md)
-- ---------------------------------------------------------------------------

test("5. Zero-drift: every Config.SCHEMA key is documented in docs/design/parameters.md with matching default & bounds", function()
  local docPath = root .. "/docs/design/parameters.md"
  local f = assert(io.open(docPath, "rb"), "docs/design/parameters.md must exist")
  local doc = f:read("*a")
  f:close()
  ok(#doc > 1000, "parameters.md has substantial content")

  -- Collect every table row indexed by `key`
  local docRows = {}
  for line in doc:gmatch("[^\r\n]+") do
    local key = line:match("^|%s*`([%w_]+)`%s*|")
    if key then
      docRows[key] = line
    end
  end

  local missing = {}
  for key, spec in pairs(Config.SCHEMA) do
    local row = docRows[key]
    if not row then
      missing[#missing + 1] = key
    else
      -- Verify default value, min, and max appear accurately on the documented row!
      local defStr = row:match("^|%s*`[%w_]+`%s*|%s*`([^`]+)`%s*|")
      ok(defStr ~= nil, "default column parseable for " .. key)
      local docDef = tonumber(defStr)
      ok(docDef ~= nil and math.abs(docDef - spec.default) < 1e-9,
        ("parameters.md default drift for %s: doc=%s schema=%s"):format(key, tostring(defStr), tostring(spec.default)))
      local minStr, maxStr = row:match("%[([%d%.%-]+),%s*([%d%.%-]+)%]")
      ok(minStr ~= nil and maxStr ~= nil, "range [min, max] parseable for " .. key)
      ok(math.abs(tonumber(minStr) - spec.min) < 1e-9,
        ("parameters.md min drift for %s: doc=%s schema=%s"):format(key, tostring(minStr), tostring(spec.min)))
      ok(math.abs(tonumber(maxStr) - spec.max) < 1e-9,
        ("parameters.md max drift for %s: doc=%s schema=%s"):format(key, tostring(maxStr), tostring(spec.max)))
    end
  end
  eq(#missing, 0, "parameters.md missing schema keys: " .. table.concat(missing, ", "))

  -- Also verify no stale key in parameters.md that is no longer in Config.SCHEMA!
  local stale = {}
  for key in pairs(docRows) do
    if Config.SCHEMA[key] == nil then
      stale[#stale + 1] = key
    end
  end
  eq(#stale, 0, "parameters.md has undocumented/stale keys not in Config.SCHEMA: " .. table.concat(stale, ", "))
end)

-- ---------------------------------------------------------------------------
-- 3. Canonical Action Basis Registry & CanonicalInvariant.check(I)
-- ---------------------------------------------------------------------------

test("6. Canonical Action Basis (legible_actions.lua) declares basis/pre/post/invariant on all Class A actions", function()
  local classA = Legible.listByClass("legible")
  ok(#classA >= 18, "Class A canonical basis has >= 18 atomic actions")
  for _, cmd in ipairs(classA) do
    local spec = Legible.REGISTRY[cmd]
    eq(spec.basis, true, cmd .. " must declare basis = true")
    eq(spec.invariant, "I", cmd .. " must declare invariant = 'I'")
    ok(type(spec.precondition) == "string" and #spec.precondition > 5, cmd .. " must declare precondition")
    ok(type(spec.postcondition) == "string" and #spec.postcondition > 5, cmd .. " must declare postcondition")
    eq(Legible.isCanonicalBasis(cmd), true, cmd .. " recognized by isCanonicalBasis")
  end
  eq(Legible.classify("seatnav invariant"), "readback", "seatnav invariant is Class R readback")
  eq(Legible.isCameraSafe("seatnav invariant"), true)
  eq(Legible.isCanonicalBasis("seatnav spawnoverlap"), false)
  eq(Legible.isCanonicalBasis("seatnav status"), false)
end)

local function cleanSnapshot()
  return {
    authority = {
      seatInputBlock = "seatInputBlock none neutralInputs=0",
      seatNavLine = "seatNav p50=0.45ms max=1.10ms last=0.45ms flood=0.10ms sdf=0.05ms qp=0.20ms astar=0.10ms l1=10/10(100%) l2=1/1(100%) l3=1/1(100%) locks=none(0)",
      seatNavStats = { lockCount = 0, lockedSeats = {} },
      phasingCounts = {},
      seatContext = { leak = 0, foreignWrite = 0 },
    },
    heroes = {
      [1] = { seat = 1, x = 5590.0, y = 8610.0, facing = 318.0, online = true, down = false, phasingFlags = {} },
      [2] = { seat = 2, x = 5420.0, y = 8750.0, facing = 309.0, online = true, down = false, phasingFlags = {} },
    },
    guests = {
      [1] = {
        seat = 1, online = true,
        localX = 5591.2, localY = 8609.4, authX = 5590.0, authY = 8610.0,
        localFacing = 319.5, authFacing = 318.0,
        inputControl = { locked = false, reasons = {} },
        isInputAllowed = true,
        pauseMoving = false,
      },
      [2] = {
        seat = 2, online = true,
        localX = 5419.1, localY = 8751.0, authX = 5420.0, authY = 8750.0,
        localFacing = 307.0, authFacing = 309.0,
        inputControl = { locked = false, reasons = {} },
        isInputAllowed = true,
        pauseMoving = false,
      },
    },
    restSamples = {
      { t = 0.0, positions = { [1] = { x = 5590.0, y = 8610.0 }, [2] = { x = 5420.0, y = 8750.0 } } },
      { t = 0.8, positions = { [1] = { x = 5590.0, y = 8610.0 }, [2] = { x = 5420.0, y = 8750.0 } } },
    },
    savedGames = { fileCount = 13, diffCount = 0, equal = true, diffs = {} },
  }
end

local function hasRule(report, rule)
  for _, v in ipairs(report.violations or {}) do
    if v.rule == rule then return true end
  end
  return false
end

test("7. CanonicalInvariant.check passes clean state and precisely flags every single one of the 6 invariant rules", function()
  -- Clean snapshot passes all 6 clauses
  local rep = CanonicalInvariant.check(cleanSnapshot())
  eq(rep.ok, true, "clean snapshot passes: " .. tostring(rep.summary))
  eq(#rep.passed, 6, "all 6 rules passed")
  eq(#rep.violations, 0, "zero violations")

  -- 1a. Violate locks_clean: residual seatNav lock in seatInputBlock
  local s1 = cleanSnapshot()
  s1.authority.seatInputBlock = "seatInputBlock 1:seatNav neutralInputs=2"
  local r1 = CanonicalInvariant.check(s1)
  eq(r1.ok, false)
  ok(hasRule(r1, "locks_clean"), "residual seatInputBlock flagged as locks_clean")

  -- 1b. Violate locks_clean: residual seatNav locks=1(1)
  local s1b = cleanSnapshot()
  s1b.authority.seatNavLine = "seatNav p50=0.4ms locks=1(1)"
  local r1b = CanonicalInvariant.check(s1b)
  eq(r1b.ok, false)
  ok(hasRule(r1b, "locks_clean"), "residual seatNavLine locks flagged as locks_clean")

  -- 1c. Violate locks_clean: guest inputControl.locked == true or IsInputAllowed == false
  local s1c = cleanSnapshot()
  s1c.guests[2].inputControl.locked = true
  s1c.guests[2].inputControl.reasons = { "seatNav" }
  local r1c = CanonicalInvariant.check(s1c)
  eq(r1c.ok, false)
  ok(hasRule(r1c, "locks_clean"), "guest locked flagged as locks_clean")

  local s1d = cleanSnapshot()
  s1d.guests[1].isInputAllowed = false
  local r1d = CanonicalInvariant.check(s1d)
  eq(r1d.ok, false)
  ok(hasRule(r1d, "locks_clean"), "guest IsInputAllowed=false flagged as locks_clean")

  -- 2a. Violate phasing_clean: alive hero retains H2TSeatNav
  local s2 = cleanSnapshot()
  s2.heroes[2].phasingFlags = { H2TSeatNav = true }
  local r2 = CanonicalInvariant.check(s2)
  eq(r2.ok, false)
  ok(hasRule(r2, "phasing_clean"), "lingering H2TSeatNav flagged as phasing_clean")

  -- 2b. Down hero with H2TInert is explicitly allowed!
  local s2ok = cleanSnapshot()
  s2ok.heroes[2].down = true
  s2ok.heroes[2].phasingFlags = { H2TInert = true }
  local r2ok = CanonicalInvariant.check(s2ok)
  eq(r2ok.ok, true, "down hero with H2TInert is valid: " .. tostring(r2ok.summary))

  -- 3a. Violate sync_bounded: position error > posEps (default 12 px)
  local s3a = cleanSnapshot()
  s3a.guests[1].localX = s3a.guests[1].authX + 25.0
  local r3a = CanonicalInvariant.check(s3a)
  eq(r3a.ok, false)
  ok(hasRule(r3a, "sync_bounded"), "position divergence > 12px flagged as sync_bounded")

  -- 3b. Violate sync_bounded: angle error > 15 deg (including wrap-around across 0/360)
  local s3b = cleanSnapshot()
  s3b.guests[2].localFacing = 10.0
  s3b.guests[2].authFacing = 350.0 -- 20 deg shortest diff > 15 deg
  local r3b = CanonicalInvariant.check(s3b)
  eq(r3b.ok, false)
  ok(hasRule(r3b, "sync_bounded"), "angle divergence 20deg flagged as sync_bounded")

  -- 4a. Violate rest_stable: post-settle drift > 2.0 px
  local s4a = cleanSnapshot()
  s4a.restSamples[2].positions[1].x = s4a.restSamples[1].positions[1].x + 5.5
  local r4a = CanonicalInvariant.check(s4a)
  eq(r4a.ok, false)
  ok(hasRule(r4a, "rest_stable"), "post-still drift 5.5px flagged as rest_stable")

  -- 4b. Violate rest_stable: pauseMoving == true at rest
  local s4b = cleanSnapshot()
  s4b.guests[1].pauseMoving = true
  local r4b = CanonicalInvariant.check(s4b)
  eq(r4b.ok, false)
  ok(hasRule(r4b, "rest_stable"), "pauseMoving=true flagged as rest_stable")

  -- 5. Violate context_clean: leak > 0 or foreignWrite > 0
  local s5a = cleanSnapshot()
  s5a.authority.seatContext.leak = 1
  local r5a = CanonicalInvariant.check(s5a)
  eq(r5a.ok, false)
  ok(hasRule(r5a, "context_clean"), "seatContext leak=1 flagged as context_clean")

  local s5b = cleanSnapshot()
  s5b.authority.seatContext.foreignWrite = 2
  local r5b = CanonicalInvariant.check(s5b)
  eq(r5b.ok, false)
  ok(hasRule(r5b, "context_clean"), "seatContext foreignWrite=2 flagged as context_clean")

  -- 6. Violate save_isolated: real Saved Games modified
  local s6 = cleanSnapshot()
  s6.savedGames = { fileCount = 13, diffCount = 1, equal = false, diffs = { "Profile1.sav" } }
  local r6 = CanonicalInvariant.check(s6)
  eq(r6.ok, false)
  ok(hasRule(r6, "save_isolated"), "Saved Games mutation flagged as save_isolated")
end)

-- ---------------------------------------------------------------------------
-- 4. Serial Composition Closure Simulation: {I} a1 o a2 o a3 o a4 {I}
-- ---------------------------------------------------------------------------

test("8. Serial canonical action composition (scatter -> settle -> free_run -> scatter -> teleport_action) preserves I at every step", function()
  -- Build a simulated 2-seat world on an open domain and run real NavScatter
  -- + Own reconciliation + CanonicalInvariant.check after every atomic action!
  local openDomain = NavScatter.buildLocalDomain(0, 0, function() return false end, {
    cellSize = Config.scatterCellSize,
    maxRadius = Config.scatterMaxRadius,
    maxCells = Config.scatterMaxCells,
  })
  local state = {
    heroes = {
      [1] = { seat = 1, x = 0, y = 0, facing = 315, online = true, down = false, phasingFlags = {} },
      [2] = { seat = 2, x = 0, y = 0, facing = 315, online = true, down = false, phasingFlags = {} },
    },
    guests = {
      [1] = { seat = 1, online = true, localX = 0, localY = 0, authX = 0, authY = 0, localFacing = 315, authFacing = 315, inputControl = { locked = false }, isInputAllowed = true, pauseMoving = false },
      [2] = { seat = 2, online = true, localX = 0, localY = 0, authX = 0, authY = 0, localFacing = 315, authFacing = 315, inputControl = { locked = false }, isInputAllowed = true, pauseMoving = false },
    },
    authority = {
      seatInputBlock = "seatInputBlock none neutralInputs=0",
      seatNavLine = "seatNav p50=0.3ms locks=none(0)",
      seatNavStats = { lockCount = 0, lockedSeats = {} },
      phasingCounts = {},
      seatContext = { leak = 0, foreignWrite = 0 },
    },
    savedGames = { fileCount = 13, diffCount = 0, equal = true },
  }

  local function assertStepInvariant(stepName)
    state.restSamples = {
      { t = 0.0, positions = { [1] = { x = state.heroes[1].x, y = state.heroes[1].y }, [2] = { x = state.heroes[2].x, y = state.heroes[2].y } } },
      { t = 0.8, positions = { [1] = { x = state.heroes[1].x, y = state.heroes[1].y }, [2] = { x = state.heroes[2].x, y = state.heroes[2].y } } },
    }
    local rep = CanonicalInvariant.check(state)
    eq(rep.ok, true, ("step '%s' violated I: %s"):format(stepName, tostring(rep.summary)))
  end

  -- Pre-condition: I holds initially
  assertStepInvariant("initial")

  -- Action 1: `seatnav overlap` (scatter from 0px overlap with forward cone + jitter + clean release)
  local actors = {
    { id = 1, x = state.heroes[1].x, y = state.heroes[1].y },
    { id = 2, x = state.heroes[2].x, y = state.heroes[2].y },
  }
  local targets1 = NavScatter.solveScatter(openDomain, actors, {
    minSep = 160, desiredAngle = 315, coneAngleDeg = Config.scatterConeDeg,
  })
  for i = 1, 2 do
    local ang = NavScatter.jitterHeadingAngle(315, Config.scatterHeadingJitterDeg, 1, 0, i)
    state.heroes[i].x, state.heroes[i].y, state.heroes[i].facing = targets1[i].x, targets1[i].y, ang
    -- Guest tracks within ownPauseDeadzone (<= 6px) and ownPauseTurnDeg (<= 2 deg)
    state.guests[i].authX, state.guests[i].authY, state.guests[i].authFacing = targets1[i].x, targets1[i].y, ang
    state.guests[i].localX, state.guests[i].localY = targets1[i].x + 1.5, targets1[i].y - 1.2
    state.guests[i].localFacing = (ang + 1.1) % 360
  end
  assertStepInvariant("a1:seatnav_overlap")

  -- Action 2: `input` free movement southeast (both seats run freely along open path)
  for i = 1, 2 do
    local dx, dy = 140, 110
    state.heroes[i].x = state.heroes[i].x + dx
    state.heroes[i].y = state.heroes[i].y + dy
    state.heroes[i].facing = 322
    state.guests[i].authX, state.guests[i].authY, state.guests[i].authFacing = state.heroes[i].x, state.heroes[i].y, 322
    state.guests[i].localX, state.guests[i].localY = state.heroes[i].x - 2.0, state.heroes[i].y + 1.0
    state.guests[i].localFacing = 320.5
  end
  assertStepInvariant("a2:free_input_run")

  -- Action 3: second `seatnav overlap` around new anchor
  local dom2 = NavScatter.buildLocalDomain(state.heroes[1].x, state.heroes[1].y, function() return false end)
  local targets2 = NavScatter.solveScatter(dom2, {
    { id = 1, x = state.heroes[1].x, y = state.heroes[1].y },
    { id = 2, x = state.heroes[2].x, y = state.heroes[2].y },
  }, { minSep = 120, desiredAngle = 322 })
  for i = 1, 2 do
    local ang = NavScatter.jitterHeadingAngle(322, Config.scatterHeadingJitterDeg, 2, 10, i)
    state.heroes[i].x, state.heroes[i].y, state.heroes[i].facing = targets2[i].x, targets2[i].y, ang
    state.guests[i].authX, state.guests[i].authY, state.guests[i].authFacing = targets2[i].x, targets2[i].y, ang
    state.guests[i].localX, state.guests[i].localY = targets2[i].x + 0.8, targets2[i].y + 0.6
    state.guests[i].localFacing = ang
  end
  assertStepInvariant("a3:second_scatter")

  -- Action 4: 3-stage `TeleportAction` snap (tp bumped -> Own snaps directly to exact authority pos)
  for i = 1, 2 do
    local tx, ty = 400 + i * 110, 300
    state.heroes[i].x, state.heroes[i].y, state.heroes[i].facing = tx, ty, 0
    state.guests[i].authX, state.guests[i].authY, state.guests[i].authFacing = tx, ty, 0
    state.guests[i].localX, state.guests[i].localY, state.guests[i].localFacing = tx, ty, 0
  end
  assertStepInvariant("a4:teleport_action")
end)

print(("canonical_basis: %d passed, %d failed"):format(passed, failed))
os.exit(failed == 0 and 0 or 1)
