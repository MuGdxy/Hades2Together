-- Single authoritative config schema, key lists, and defaults shared by
-- main.lua (hot-reload), authority/web.lua (status summary), and tunable
-- algorithm/control-loop modules (D126 zero-magic-number constitution).
--
-- Schema metadata, validate(), resolve(), and KEYS are exposed via metatable
-- __index so pairs(config) ONLY iterates real configuration fields.

local SCHEMA = {
  -- -------------------------------------------------------- Group 1: nav_scatter
  scatterCellSize = {
    default = 64,
    min = 24,
    max = 128,
    integer = true,
    unit = "px",
    group = "nav_scatter",
    meaning = "Local Flood-Fill grid step size / 局部 Flood-Fill 网格步长",
  },
  scatterMaxRadius = {
    default = 320,
    min = 128,
    max = 960,
    unit = "px",
    group = "nav_scatter",
    meaning = "Maximum sampling radius of local connected walkable domain / 局部连通域最大采样半径",
  },
  scatterMaxCells = {
    default = 144,
    min = 16,
    max = 512,
    integer = true,
    unit = "cells",
    group = "nav_scatter",
    meaning = "Bounded Flood-Fill cell budget keeping cold solve within 1-2 ms / 有界 Flood-Fill 格数上限（控预算在 1–2ms）",
  },
  scatterMinSep = {
    default = 104,
    min = 40,
    max = 400,
    unit = "px",
    group = "nav_scatter",
    meaning = "Minimum target pairwise hero separation d_min / 角色两两最小期望间距 d_min",
  },
  scatterWallClearance = {
    default = 88,
    min = 0,
    max = 200,
    unit = "px",
    group = "nav_scatter",
    meaning = "Obstacle distance-field (SDF) clearance safety margin r_wall / 离墙障碍距离场安全余量 r_wall",
  },
  scatterAvoidRadius = {
    default = 84,
    min = 32,
    max = 240,
    unit = "px",
    group = "nav_scatter",
    meaning = "Dynamic inter-hero avoidance sensing radius / 动态角色避障感知半径",
  },
  scatterConeDeg = {
    default = 160,
    min = 30,
    max = 360,
    unit = "deg",
    group = "nav_scatter",
    meaning = "Forward scatter total cone angle avoiding rear hemisphere / 避开背后方向的前向散射总扇角",
  },
  scatterHeadingJitterDeg = {
    default = 20,
    min = 0,
    max = 90,
    unit = "deg",
    group = "nav_scatter",
    meaning = "Rotation-invariant per-seat terminal heading randomization amplitude / 最终目标朝向的旋转不变随机化幅度",
  },
  scatterAnchorWeight = {
    default = 1.0,
    min = 0.01,
    max = 100,
    unit = "1",
    group = "nav_scatter",
    meaning = "Quadratic anchor proximity weight w_a / 贴近出生锚点二次权重 w_a",
  },
  scatterMoveWeight = {
    default = 0.15,
    min = 0,
    max = 50,
    unit = "1",
    group = "nav_scatter",
    meaning = "Current-position inertia weight w_m preventing path crossings / 顺应当前站位防交叉惯性权重 w_m",
  },
  scatterSepWeight = {
    default = 25.0,
    min = 0.1,
    max = 200,
    unit = "1",
    group = "nav_scatter",
    meaning = "Pairwise anti-overlap quadratic penalty weight w_s / 两两防重叠二次惩罚权重 w_s",
  },
  scatterWallWeight = {
    default = 6.0,
    min = 0,
    max = 100,
    unit = "1",
    group = "nav_scatter",
    meaning = "Obstacle clearance SDF barrier penalty weight w_b / 障碍距离场余量惩罚权重 w_b",
  },
  scatterConeWeight = {
    default = 36.0,
    min = 0,
    max = 200,
    unit = "1",
    group = "nav_scatter",
    meaning = "Forward-cone second-order hinge penalty weight w_cone / 前向扇角二阶锥惩罚权重 w_cone",
  },
  scatterApproachDist = {
    default = 75,
    min = 0,
    max = 200,
    unit = "px",
    group = "nav_scatter",
    meaning = "Terminal turn-while-walking tangent approach activation distance / 末段边走边转身切线进近作用距离",
  },
  scatterMinContract = {
    default = 0.65,
    min = 0.50,
    max = 0.99,
    unit = "1",
    group = "nav_scatter",
    meaning = "Lyapunov strict monotonic contraction lower bound v.u_hat during terminal approach / 末段进近 Lyapunov 严格单调收缩下界 v·u_hat",
  },

  -- ----------------------------------------------------------- Group 2: seat_nav
  seatNavL1Limit = {
    default = 2048,
    min = 128,
    max = 16384,
    integer = true,
    unit = "entries",
    group = "seat_nav",
    meaning = "L1 room-scoped static obstacle tile cache cap / L1 房间静态障碍格缓存上限",
  },
  seatNavL2Limit = {
    default = 24,
    min = 4,
    max = 256,
    integer = true,
    unit = "domains",
    group = "seat_nav",
    meaning = "L2 local connected-domain & SDF LRU cache cap / L2 局部连通域/SDF LRU 缓存上限",
  },
  seatNavL3Limit = {
    default = 32,
    min = 4,
    max = 256,
    integer = true,
    unit = "solutions",
    group = "seat_nav",
    meaning = "L3 scatter endpoint solution LRU cache cap / L3 散射终点解 LRU 缓存上限",
  },
  seatNavArrivalTol = {
    default = 96,
    min = 24,
    max = 240,
    unit = "px",
    group = "seat_nav",
    meaning = "Arrival distance tolerance before safe TeleportAction fallback / 到达容差，超过则兜底安全传送",
  },
  seatNavOverlapRadius = {
    default = 64,
    min = 24,
    max = 200,
    unit = "px",
    group = "seat_nav",
    meaning = "Initial pairwise distance threshold triggering H2TSeatNav phasing & overlap scatter / 触发解重叠穿人与散开的起始间距阈值",
  },
  seatNavSteerStepSec = {
    default = 0.03,
    min = 0.01,
    max = 0.10,
    unit = "s",
    group = "seat_nav",
    meaning = "Authority ~30 Hz closed-loop proportional steering step interval / 权威 30Hz 闭环比例控制步进周期",
  },
  seatNavStallTimeoutSec = {
    default = 0.75,
    min = 0.20,
    max = 5.0,
    unit = "s",
    group = "seat_nav",
    meaning = "No-progress stall detection timeout before safe fallback / 无进展卡滞判定超时",
  },
  seatNavDefaultTimeoutSec = {
    default = 5.0,
    min = 0.5,
    max = 30.0,
    unit = "s",
    group = "seat_nav",
    meaning = "Default overall timeout guard for a single SeatNavMove takeover / 单次接管寻路总超时保护",
  },

  -- ----------------------------------------------------------- Group 3: own_seat
  ownSnapThreshold = {
    default = 96,
    min = 32,
    max = 320,
    unit = "px",
    group = "own_seat",
    meaning = "Reconciliation distance above which the local hero snaps immediately / 超阈值直接瞬移纠偏的距离边界",
  },
  ownDeadband = {
    default = 4,
    min = 0,
    max = 24,
    unit = "px",
    group = "own_seat",
    meaning = "Free-movement prediction error deadband / 自由移动预测误差死区",
  },
  ownSmoothSeconds = {
    default = 0.10,
    min = 0.02,
    max = 0.50,
    unit = "s",
    group = "own_seat",
    meaning = "Time window to absorb sub-threshold prediction error smoothly / 误差平滑吸收时间窗",
  },
  ownTurnThreshold = {
    default = 20,
    min = 2,
    max = 90,
    unit = "deg",
    group = "own_seat",
    meaning = "Free-movement facing correction threshold / 自由移动朝向纠偏角度阈值",
  },
  ownPauseDeadzone = {
    default = 6,
    min = 1,
    max = 24,
    unit = "px",
    group = "own_seat",
    meaning = "Pause closed-loop localPad arrival stop deadzone / 暂停闭环 localPad 到达停步死区",
  },
  ownPauseFullStickDist = {
    default = 18,
    min = 8,
    max = 96,
    unit = "px",
    group = "own_seat",
    meaning = "Pause closed-loop full-stick proportional drive distance / 暂停闭环满摇杆推力距离阈值",
  },
  ownPauseLeadMax = {
    default = 26,
    min = 0,
    max = 64,
    unit = "px",
    group = "own_seat",
    meaning = "Maximum 1-snapshot velocity feedforward lead during pause tracking / 暂停闭环 1-step 速度前馈上限",
  },
  ownPauseSettleGraceSec = {
    default = 0.10,
    min = 0.02,
    max = 0.50,
    unit = "s",
    group = "own_seat",
    meaning = "Braking confirmation grace after authority stops moving / 权威停步后的刹停确认宽限时间",
  },
  ownPauseReleaseGraceSec = {
    default = 0.15,
    min = 0.02,
    max = 0.50,
    unit = "s",
    group = "own_seat",
    meaning = "Post-release input silence buffer preventing localPad echo upstream / 暂停驱动释放后静默防回传缓冲时间",
  },
  ownPauseTurnDeg = {
    default = 2.0,
    min = 0.5,
    max = 20,
    unit = "deg",
    group = "own_seat",
    meaning = "Settled paused hero fine facing alignment deadzone / 暂停静止态朝向精修角度死区",
  },

  -- ------------------------------------------------------ Group 4: authority_obs
  hubStreamBgBytesPerSec = {
    default = 65536,
    min = 8192,
    max = 1048576,
    integer = true,
    unit = "B/s",
    group = "authority_obs",
    meaning = "Background warmup and incremental hub state streaming rate / 后台预热/增量流控速率",
  },
  hubStreamSyncBurstBytesPerSec = {
    default = 4194304,
    min = 262144,
    max = 33554432,
    integer = true,
    unit = "B/s",
    group = "authority_obs",
    meaning = "Blocking sync-point commit burst streaming rate / 同步点阻塞提交突发速率",
  },
  ringLogCapacity = {
    default = 512,
    min = 16,
    max = 8192,
    integer = true,
    unit = "entries",
    group = "authority_obs",
    meaning = "Authority O(1) fixed-capacity circular log buffer size / 权威 O(1) 环形缓冲日志容量",
  },

  -- -------------------------------------------------------- Group 5: agent_bridge
  agentObservePeriodSec = {
    default = 0.10,
    min = 0.02,
    max = 2.0,
    unit = "s",
    group = "agent_bridge",
    meaning = "AgentBridge player-observe.json export interval / AgentBridge 观测快照导出周期",
  },
  agentViewportHalfW = {
    default = 1050,
    min = 300,
    max = 3000,
    integer = true,
    unit = "px",
    group = "agent_bridge",
    meaning = "AgentBridge exported viewport half-width / AgentBridge 导出视口半宽",
  },
  agentViewportHalfH = {
    default = 650,
    min = 200,
    max = 2000,
    integer = true,
    unit = "px",
    group = "agent_bridge",
    meaning = "AgentBridge exported viewport half-height / AgentBridge 导出视口半高",
  },
  agentNearInteractableDistPx = {
    default = 380,
    min = 60,
    max = 1500,
    unit = "px",
    group = "agent_bridge",
    meaning = "Radius for matching an ally's nearest interactable object / 判定队友最近可交互对象的半径阈值",
  },
  agentAllyMoveSpeedEpsPx = {
    default = 15,
    min = 1,
    max = 200,
    unit = "px/s",
    group = "agent_bridge",
    meaning = "Ally speed deadband above which moving=true is reported / 判定队友正在移动的速度死区阈值",
  },
  agentMaxInteractables = {
    default = 64,
    min = 8,
    max = 256,
    integer = true,
    unit = "entries",
    group = "agent_bridge",
    meaning = "Maximum number of interactables exported in player-observe.json / 导出可交互对象列表上限",
  },
  agentMaxAllyTraits = {
    default = 12,
    min = 1,
    max = 32,
    integer = true,
    unit = "entries",
    group = "agent_bridge",
    meaning = "Maximum number of ally traits synced in snap2 hud.tr / snap2 hud.tr 同步队友祝福/特性上限",
  },
  agentNavGridStepPx = {
    default = 80,
    min = 32,
    max = 200,
    integer = true,
    unit = "px",
    group = "agent_bridge",
    meaning = "Whole-room static terrain BFS nav-grid cell step / 全房静态地形 BFS 网格步长",
  },
  agentNavGridMaxCells = {
    default = 3600,
    min = 256,
    max = 16384,
    integer = true,
    unit = "cells",
    group = "agent_bridge",
    meaning = "Whole-room static terrain BFS maximum visited cell budget / 全房静态地形 BFS 最大格数预算",
  },
  agentNavGridMaxRadiusPx = {
    default = 7600,
    min = 1000,
    max = 20000,
    integer = true,
    unit = "px",
    group = "agent_bridge",
    meaning = "Whole-room static terrain BFS maximum scan radius from hero / 全房静态地形 BFS 最大扫描半径",
  },
  agentRadarProbeDistPx = {
    default = 160,
    min = 60,
    max = 500,
    integer = true,
    unit = "px",
    group = "agent_bridge",
    meaning = "8-direction local obstacle radar base probe distance (rings 0.625x/1.375x/2.125x) / 8方向局部障碍雷达基准探测距离",
  },
}

local function isFinite(v)
  return type(v) == "number" and v == v and v > -math.huge and v < math.huge
end

-- Resolves `key` from `override -> target[key] -> SCHEMA[key].default` and
-- enforces [min, max] bounds and integer rounding. Returns:
--   value, clamped (bool), reason (nil | "invalid_number" | "non_integer" | "below_min" | "above_max" | "unknown_key")
local function resolve(target, key, override)
  local spec = SCHEMA[key]
  if not spec then
    local fallback = override
    if fallback == nil and type(target) == "table" then fallback = target[key] end
    return fallback, false, "unknown_key"
  end
  local raw = override
  if raw == nil and type(target) == "table" then
    raw = target[key]
  end
  if raw == nil then
    return spec.default, false, nil
  end
  if not isFinite(raw) then
    return spec.default, true, "invalid_number"
  end
  local val = raw
  local clamped = false
  local reason = nil
  if spec.integer then
    local rounded = math.floor(val + 0.5)
    if rounded ~= val then
      val = rounded
      clamped = true
      reason = "non_integer"
    end
  end
  if val < spec.min then
    val = spec.min
    clamped = true
    reason = "below_min"
  elseif val > spec.max then
    val = spec.max
    clamped = true
    reason = "above_max"
  end
  return val, clamped, reason
end

-- Validates all present Schema keys on `target` (defaults to this config table).
-- Returns { ok = bool, checked = n, issues = { ... }, clamped = { [k] = v } }.
local function validate(target)
  local keys = {}
  for k in pairs(SCHEMA) do keys[#keys + 1] = k end
  table.sort(keys)
  local issues = {}
  local clampedMap = {}
  local checked = 0
  for _, k in ipairs(keys) do
    checked = checked + 1
    local raw = type(target) == "table" and target[k] or nil
    if raw ~= nil then
      local val, clamped, reason = resolve(target, k, raw)
      if clamped then
        local spec = SCHEMA[k]
        issues[#issues + 1] = {
          key = k,
          value = raw,
          clamped = val,
          min = spec.min,
          max = spec.max,
          integer = spec.integer == true,
          unit = spec.unit,
          group = spec.group,
          reason = reason,
        }
        clampedMap[k] = val
      end
    end
  end
  return {
    ok = (#issues == 0),
    checked = checked,
    issues = issues,
    clamped = clampedMap,
  }
end

local CONFIG_KEYS = {
  reload = {
    "exitVoteSeconds", "runClearSeconds", "worldBuySeconds",
    "roomSyncTimeout", "roomSyncIdleSeconds", "cutsceneTimeout",
    "followTimeout", "presenceSuspectSeconds", "presenceOfflineSeconds",
    "connectSeconds", "welcomeSeconds", "talkAutoTimeout",
    "diagnostics", "scale", "webEnabled", "webBind", "webPort",
    "authorityPresentation", "headlessAudioStub", "headlessUpdatePump",
    "aggroLastAttacker", "seatContextRepresentative",
    "seatAppearance", "seatRing",
    -- Group 1: nav_scatter
    "scatterCellSize", "scatterMaxRadius", "scatterMaxCells",
    "scatterMinSep", "scatterWallClearance", "scatterAvoidRadius",
    "scatterConeDeg", "scatterHeadingJitterDeg",
    "scatterAnchorWeight", "scatterMoveWeight", "scatterSepWeight",
    "scatterWallWeight", "scatterConeWeight",
    "scatterApproachDist", "scatterMinContract",
    -- Group 2: seat_nav
    "seatNavL1Limit", "seatNavL2Limit", "seatNavL3Limit",
    "seatNavArrivalTol", "seatNavOverlapRadius",
    "seatNavSteerStepSec", "seatNavStallTimeoutSec", "seatNavDefaultTimeoutSec",
    -- Group 3: own_seat
    "ownSnapThreshold", "ownDeadband", "ownSmoothSeconds", "ownTurnThreshold",
    "ownPauseDeadzone", "ownPauseFullStickDist", "ownPauseLeadMax",
    "ownPauseSettleGraceSec", "ownPauseReleaseGraceSec", "ownPauseTurnDeg",
    -- Group 4: authority_obs
    "hubStreamBgBytesPerSec", "hubStreamSyncBurstBytesPerSec", "ringLogCapacity",
    -- Group 5: agent_bridge
    "agentObservePeriodSec", "agentViewportHalfW", "agentViewportHalfH",
    "agentNearInteractableDistPx", "agentAllyMoveSpeedEpsPx",
    "agentMaxInteractables", "agentMaxAllyTraits",
    "agentNavGridStepPx", "agentNavGridMaxCells",
    "agentNavGridMaxRadiusPx", "agentRadarProbeDistPx",
    "steamEnabled", "steamVirtualPort", "steamLobbyType",
    -- D114/D128: local client partyVoice JSONL relay paths (never under Saved Games).
    "partyVoiceRxPath", "partyVoiceTxPath",
    -- D134: built-in pure-player AI companion driver on ai-guest play clients.
    "aiCompanion", "aiPreset", "aiPreferredRange", "aiPrimarySkill", "agentBridgeDir",
  },
  summary = {
    "role", "bindAddress", "playerPort", "transport",
    "steamEnabled", "steamVirtualPort", "steamLobbyType", "steamHostId", "steamAutoLobby",
    "webEnabled", "webBind", "webPort",
    "maxPlayers", "exitVoteSeconds", "runClearSeconds", "worldBuySeconds",
    "roomSyncTimeout", "roomSyncIdleSeconds", "cutsceneTimeout",
    "followTimeout", "presenceSuspectSeconds", "presenceOfflineSeconds",
    "connectSeconds", "welcomeSeconds", "talkAutoTimeout",
    "authorityPresentation", "headlessAudioStub", "headlessUpdatePump",
    "h2tSaveEnabled", "h2tSaveRestore",
    "diagnostics", "seatContextRepresentative", "aggroLastAttacker",
    -- Group 1: nav_scatter
    "scatterCellSize", "scatterMaxRadius", "scatterMaxCells",
    "scatterMinSep", "scatterWallClearance", "scatterAvoidRadius",
    "scatterConeDeg", "scatterHeadingJitterDeg",
    "scatterAnchorWeight", "scatterMoveWeight", "scatterSepWeight",
    "scatterWallWeight", "scatterConeWeight",
    "scatterApproachDist", "scatterMinContract",
    -- Group 2: seat_nav
    "seatNavL1Limit", "seatNavL2Limit", "seatNavL3Limit",
    "seatNavArrivalTol", "seatNavOverlapRadius",
    "seatNavSteerStepSec", "seatNavStallTimeoutSec", "seatNavDefaultTimeoutSec",
    -- Group 3: own_seat
    "ownSnapThreshold", "ownDeadband", "ownSmoothSeconds", "ownTurnThreshold",
    "ownPauseDeadzone", "ownPauseFullStickDist", "ownPauseLeadMax",
    "ownPauseSettleGraceSec", "ownPauseReleaseGraceSec", "ownPauseTurnDeg",
    -- Group 4: authority_obs
    "hubStreamBgBytesPerSec", "hubStreamSyncBurstBytesPerSec", "ringLogCapacity",
    -- Group 5: agent_bridge
    "agentObservePeriodSec", "agentViewportHalfW", "agentViewportHalfH",
    "agentNearInteractableDistPx", "agentAllyMoveSpeedEpsPx",
    "agentMaxInteractables", "agentMaxAllyTraits",
    "agentNavGridStepPx", "agentNavGridMaxCells",
    "agentNavGridMaxRadiusPx", "agentRadarProbeDistPx",
  },
}

local cfg = {
  enabled = true,
  -- serve: the authority (a dedicated server: it sits nobody, D048/D049/D060-5).
  -- play: a player; sends input and presents the authority's snapshots. The
  -- host runs one serve process and plays in a play process like everyone.
  role = "play",
  playerPort = 27780, -- Shared by play and the live authority. false disables player networking.
  bindAddress = "127.0.0.1", -- Set to the authority's LAN address for remote players.
  serverAddress = "127.0.0.1", -- play connects here.
  -- D108: Steam Lobby + Friends Invite + Valve SDR relay transport.
  -- transport = "tcp" (default) | "steam". When steamEnabled is true and Steam
  -- is logged in, the authority also listens on Steam P2P (steamVirtualPort) so
  -- local loopback clients and remote Steam friends can connect simultaneously.
  -- Degrades 100% transparently to TCP when Steam is absent or offline.
  transport = "tcp",
  steamEnabled = true,
  steamVirtualPort = 0,
  steamLobbyType = "friends_only", -- "friends_only" | "private" | "public"
  steamHostId = nil, -- optional host steamId64 string when transport == "steam"
  steamAutoLobby = false, -- authority creates a Steam lobby automatically on startup when true
  allowWatch = false, -- Test only: accept seatless read-only view connections (tools/trace).
  playerName = "Player",
  maxPlayers = 4,
  -- D039: seconds an exit vote waits for every seat before it times out
  -- (authority; a reload applies it to votes started afterwards).
  exitVoteSeconds = 30,
  -- D061-2: seconds the run-clear screen waits after the first seat closes (nil = exitVoteSeconds).
  runClearSeconds = nil,
  -- perseat: a pending world purchase (buy start) not confirmed by every online seat is cancelled after this (timeout protection, D079).
  worldBuySeconds = 60,
  -- D083: the authority's own save (hack/h2t_save.lua) at every retail autosave moment, and its restore
  -- once per authority start. h2tSaveDir: nil = <USERPROFILE>\Hades2Together (never under Saved Games).
  h2tSaveEnabled = true,
  h2tSaveRestore = true,
  h2tSaveDir = nil,
  -- D114/D128: optional local JSONL relay paths on play clients for cross-machine
  -- partyVoice companion CLI (must never point inside Saved Games).
  partyVoiceRxPath = nil,
  partyVoiceTxPath = nil,
  -- D134: built-in pure-player AI companion driver (enabled only on ai-guest instances).
  aiCompanion = false,
  aiPreset = nil,
  aiPreferredRange = nil,
  aiPrimarySkill = nil,
  agentBridgeDir = nil,
  -- D036: seconds the room-entry barrier waits for every seat's roomReady.
  roomSyncTimeout = 30,
  -- D093/D079: timeout protection (seconds) for locking cutscene barriers.
  cutsceneTimeout = 60,
  -- D079 guard: seconds without any player server step before a held room start is
  -- released (reason "server idle"). A stalled authority keeps the hold; a closed
  -- player server releases it at once (reason "server closed").
  roomSyncIdleSeconds = 30,
  -- Guest view: seconds a map follow may load before it fails and is retried
  -- (below roomSyncTimeout, so the retry can still make the same room).
  followTimeout = 20,
  -- Authority seat presence (D080, protocol/presence.lua): seconds since the
  -- last frame of a seat's upstream stream (a play client sends one per
  -- network step) before the seat is suspect (still online, readback only)
  -- and offline (it leaves votes, gatherings and barriers; its connection is
  -- closed). Timeout protection only (D079); a closed connection is offline at once.
  -- D079 guard: seconds a player connect may take before it fails (net/tcp.lua); the
  -- connect ends on its own signal, this only bounds a server that never answers.
  connectSeconds = 10,
  -- D079 guard: seconds a connected player waits for the authority's welcome before it reconnects.
  welcomeSeconds = 20,
  presenceSuspectSeconds = 3,
  presenceOfflineSeconds = 10,
  -- D055: built-in non-blocking HTTP status & ops panel on the authority (role == "serve").
  -- play clients never listen. webPort = false disables it; webBind defaults to loopback.
  webEnabled = true,
  webBind = "127.0.0.1",
  webPort = 27781,
  -- Guest diagnostics (view-status.txt: view, own seat, puppet and gate
  -- readbacks, every 0.25 s). Off in the release; the test package plugins
  -- (tools/dual/plugin.ps1) turn it on. A reload rereads it.
  diagnostics = false,
  -- Context of Lua tasks with no subject (D049): "lowest-live" or a seat number.
  seatContextRepresentative = "lowest-live",
  -- D047 P5 enemy targets (hack/aggro.lua): the chance an enemy picks the seat
  -- that last damaged it at a decision; otherwise another live seat, uniformly.
  aggroLastAttacker = 0.8,
  -- D078 (debug switch): the authority shows nothing at run time; true runs the
  -- stock display of a shared dialogue on the authority window too (its
  -- dialogue box, screen, line presentation functions). World state is the
  -- same either way (tests/dialogue_stock.lua runs both).
  authorityPresentation = false,
  -- D111 (M5.2 headless authority): when true (or when engine /DisableAudio=true
  -- is active on the authority), synthesize a non-zero speechId whenever retail
  -- PlaySpeech returns 0 and notify waitUntil(line.Cue) on the next frame so
  -- AudioLogic.lua:840-905 preserves SpeechRecord / PostLineFunctionName semantics.
  -- Default false: 100% zero behavior change for normal clients.
  headlessAudioStub = false,
  -- D111 (M5.2 headless authority): when true (or when native h2t_headless_status()
  -- reports appUpdatePump=true) and rom.data.h2t_headless_on_update is available,
  -- bind the authority frame() pump to App::Update instead of add_always_draw_imgui.
  -- Default false: 100% backward compatible with add_always_draw_imgui.
  headlessUpdatePump = false,
  -- D079: seconds a shared dialogue's auto line waits for its reporting window
  -- (the initiator, else the representative seat) before the authority moves
  -- it on (timeout guard, readback auto-timeout). Not a presentation time.
  talkAutoTimeout = 30,
  -- D120 seat looks (client/appearance.lua): the authority's default per seat, a
  -- list of { costume = "default"|"arachne_a".."arachne_h", tint = name|"#RRGGBB"|{r,g,b[,a]} };
  -- seat n takes entry ((n - 1) % #list) + 1. nil = Appearance.SEAT_DEFAULTS (8 distinct
  -- looks). The CLI `appearance <seat> ...` overrides a seat; a retail costume trait wins.
  seatAppearance = nil,
  -- D120 (each window): the seat's foot ring under every hero; false = outline and texture only.
  seatRing = true,

  -- D126 single-source-of-truth tunable parameters (see docs/design/parameters.md).
  -- Group 1: nav_scatter
  scatterCellSize = SCHEMA.scatterCellSize.default,
  scatterMaxRadius = SCHEMA.scatterMaxRadius.default,
  scatterMaxCells = SCHEMA.scatterMaxCells.default,
  scatterMinSep = SCHEMA.scatterMinSep.default,
  scatterWallClearance = SCHEMA.scatterWallClearance.default,
  scatterAvoidRadius = SCHEMA.scatterAvoidRadius.default,
  scatterConeDeg = SCHEMA.scatterConeDeg.default,
  scatterHeadingJitterDeg = SCHEMA.scatterHeadingJitterDeg.default,
  scatterAnchorWeight = SCHEMA.scatterAnchorWeight.default,
  scatterMoveWeight = SCHEMA.scatterMoveWeight.default,
  scatterSepWeight = SCHEMA.scatterSepWeight.default,
  scatterWallWeight = SCHEMA.scatterWallWeight.default,
  scatterConeWeight = SCHEMA.scatterConeWeight.default,
  scatterApproachDist = SCHEMA.scatterApproachDist.default,
  scatterMinContract = SCHEMA.scatterMinContract.default,
  -- Group 2: seat_nav
  seatNavL1Limit = SCHEMA.seatNavL1Limit.default,
  seatNavL2Limit = SCHEMA.seatNavL2Limit.default,
  seatNavL3Limit = SCHEMA.seatNavL3Limit.default,
  seatNavArrivalTol = SCHEMA.seatNavArrivalTol.default,
  seatNavOverlapRadius = SCHEMA.seatNavOverlapRadius.default,
  seatNavSteerStepSec = SCHEMA.seatNavSteerStepSec.default,
  seatNavStallTimeoutSec = SCHEMA.seatNavStallTimeoutSec.default,
  seatNavDefaultTimeoutSec = SCHEMA.seatNavDefaultTimeoutSec.default,
  -- Group 3: own_seat
  ownSnapThreshold = SCHEMA.ownSnapThreshold.default,
  ownDeadband = SCHEMA.ownDeadband.default,
  ownSmoothSeconds = SCHEMA.ownSmoothSeconds.default,
  ownTurnThreshold = SCHEMA.ownTurnThreshold.default,
  ownPauseDeadzone = SCHEMA.ownPauseDeadzone.default,
  ownPauseFullStickDist = SCHEMA.ownPauseFullStickDist.default,
  ownPauseLeadMax = SCHEMA.ownPauseLeadMax.default,
  ownPauseSettleGraceSec = SCHEMA.ownPauseSettleGraceSec.default,
  ownPauseReleaseGraceSec = SCHEMA.ownPauseReleaseGraceSec.default,
  ownPauseTurnDeg = SCHEMA.ownPauseTurnDeg.default,
  -- Group 4: authority_obs
  hubStreamBgBytesPerSec = SCHEMA.hubStreamBgBytesPerSec.default,
  hubStreamSyncBurstBytesPerSec = SCHEMA.hubStreamSyncBurstBytesPerSec.default,
  ringLogCapacity = SCHEMA.ringLogCapacity.default,
  -- Group 5: agent_bridge
  agentObservePeriodSec = SCHEMA.agentObservePeriodSec.default,
  agentViewportHalfW = SCHEMA.agentViewportHalfW.default,
  agentViewportHalfH = SCHEMA.agentViewportHalfH.default,
  agentNearInteractableDistPx = SCHEMA.agentNearInteractableDistPx.default,
  agentAllyMoveSpeedEpsPx = SCHEMA.agentAllyMoveSpeedEpsPx.default,
  agentMaxInteractables = SCHEMA.agentMaxInteractables.default,
  agentMaxAllyTraits = SCHEMA.agentMaxAllyTraits.default,
  agentNavGridStepPx = SCHEMA.agentNavGridStepPx.default,
  agentNavGridMaxCells = SCHEMA.agentNavGridMaxCells.default,
  agentNavGridMaxRadiusPx = SCHEMA.agentNavGridMaxRadiusPx.default,
  agentRadarProbeDistPx = SCHEMA.agentRadarProbeDistPx.default,

  scale = {
    enabled = true,
    hp = { 1.0, 1.5, 2.0, 2.5 },
    damage = { 1.0, 1.0, 1.0, 1.0 },
  },
}

return setmetatable(cfg, {
  __index = {
    KEYS = CONFIG_KEYS,
    SCHEMA = SCHEMA,
    validate = function(target) return validate(target == nil and cfg or target) end,
    resolve = resolve,
  },
})
