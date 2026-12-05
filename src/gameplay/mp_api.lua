-- D136 Interface #2: Explicit Centralized Multiplayer API Facade & Unified
-- Explicit Fallback Primitive (docs/architecture-target.md §5).
--
-- Pure module (zero engine/rom globals; offline-testable under tests/run.lua).
--
-- Constitutional boundary:
--   Interface #1 (Retail Engine API, multiplayer-adapted):
--     All gameplay behaviors identical to single-player Hades II (combat, room
--     transitions, NPC interaction, dialogue, boons, presentations) execute
--     directly through retail engine logic.
--   Interface #2 (Explicit Centralized Multiplayer API — this module):
--     All capabilities added *specifically* because of multiplayer are
--     consolidated behind this explicit, bounded, whitelisted facade:
--       * scatter         - multi-seat formation scatter & collision-free nav
--       * roomBarrier     - room-entry synchronization barrier (D036)
--       * cutsceneBarrier - locking cutscene/presentation barrier (D093/D095)
--       * exitVote        - cross-room exit door consensus vote (D039)
--       * hubMerge        - Crossroads local-mode merge, claims, leases & depart (D068)
--       * dialogueSync    - shared mainline dialogue & choice voting (D056/D057)
--       * fallbacks       - explicit named fallback recording, counting & telemetry
--     No ad-hoc multiplayer mechanism may bypass this contract or silently fall
--     back without recording through Fallback.record().

local okCfg, Config = pcall(import, "config.lua")
Config = (okCfg and type(Config) == "table") and Config or nil

local function schemaDefault(key, fallback)
  local spec = Config and type(Config.SCHEMA) == "table" and Config.SCHEMA[key]
  if type(spec) == "table" and type(spec.default) == "number" then return spec.default end
  return fallback
end

local MpApi = {}

-- ---------------------------------------------------------------------------
-- B3: Unified Explicit Fallback Primitive
-- ---------------------------------------------------------------------------

local Fallback = {
  MAX_RECENT = schemaDefault("fallbackMaxRecent", 32),
}

local function makeBucket()
  return {
    total = 0,
    byName = {},
    recent = {},
    last = nil,
  }
end

local globalBucket = makeBucket()
local defaultLogger = nil

function Fallback.newBucket()
  return makeBucket()
end

function Fallback.global()
  return globalBucket
end

function Fallback.resetGlobal()
  globalBucket = makeBucket()
  return globalBucket
end

function Fallback.setDefaultLogger(fn)
  defaultLogger = type(fn) == "function" and fn or nil
  return defaultLogger
end

function Fallback.getDefaultLogger()
  return defaultLogger
end

-- Records one explicit fallback occurrence into `bucket` (or the process-wide
-- bucket when `bucket` is nil), updates counters and bounded recent log, and
-- optionally alerts via `logFn(msg)`.
--
-- Signature: Fallback.record(bucket, name, detail, logFn) -> entry
function Fallback.record(bucket, name, detail, logFn)
  assert(type(name) == "string" and name ~= "", "Fallback.record requires a non-empty fallback name")
  local target = type(bucket) == "table" and bucket or globalBucket
  target.total = (target.total or 0) + 1
  target.byName = type(target.byName) == "table" and target.byName or {}
  target.byName[name] = (target.byName[name] or 0) + 1
  target.recent = type(target.recent) == "table" and target.recent or {}
  local detailStr = detail ~= nil and tostring(detail) or nil
  local entry = {
    name = name,
    detail = detailStr,
    count = target.byName[name],
    total = target.total,
  }
  local maxRecent = Config and Config.resolve and Config.resolve(nil, "fallbackMaxRecent") or Fallback.MAX_RECENT
  if type(maxRecent) ~= "number" or maxRecent < 1 then maxRecent = Fallback.MAX_RECENT end
  target.last = entry
  target.recent[#target.recent + 1] = entry
  while #target.recent > maxRecent do
    table.remove(target.recent, 1)
  end
  if target ~= globalBucket then
    globalBucket.total = (globalBucket.total or 0) + 1
    globalBucket.byName[name] = (globalBucket.byName[name] or 0) + 1
    globalBucket.last = entry
    globalBucket.recent[#globalBucket.recent + 1] = entry
    while #globalBucket.recent > maxRecent do
      table.remove(globalBucket.recent, 1)
    end
  end
  local logger = type(logFn) == "function" and logFn or defaultLogger
  if type(logger) == "function" then
    local msg = ("[H2T-fallback] %s count=%d%s"):format(
      name,
      entry.count,
      detailStr and (" detail=" .. detailStr) or ""
    )
    pcall(logger, msg)
  end
  return entry
end

function Fallback.count(bucket, name)
  local target = type(bucket) == "table" and bucket or globalBucket
  if name == nil then
    return target.total or 0
  end
  return type(target.byName) == "table" and (target.byName[name] or 0) or 0
end

function Fallback.snapshot(bucket)
  local target = type(bucket) == "table" and bucket or globalBucket
  local counts = {}
  for k, v in pairs(type(target.byName) == "table" and target.byName or {}) do
    counts[k] = v
  end
  return {
    total = target.total or 0,
    byName = counts,
    last = target.last and {
      name = target.last.name,
      detail = target.last.detail,
      count = target.last.count,
      total = target.last.total,
    } or nil,
  }
end

function Fallback.line(bucket, prefix)
  local tag = (type(prefix) == "string" and prefix ~= "") and prefix or "fallbacks"
  local target = type(bucket) == "table" and bucket or globalBucket
  local total = target.total or 0
  if total == 0 then
    return tag .. " total=0 none"
  end
  local parts = {}
  for name, n in pairs(type(target.byName) == "table" and target.byName or {}) do
    parts[#parts + 1] = name .. "=" .. tostring(n)
  end
  table.sort(parts)
  local last = target.last and tostring(target.last.name):gsub("%s", "_") or "none"
  return ("%s total=%d %s last=%s"):format(tag, total, table.concat(parts, " "), last)
end

MpApi.Fallback = Fallback

-- ---------------------------------------------------------------------------
-- B1: Explicit Whitelisted Multiplayer API Contract & Gateways
-- ---------------------------------------------------------------------------

MpApi.OPERATIONS = {
  scatter = {
    scope = "authority",
    description = "Multi-seat formation scatter, AutoActivate door exclusion & collision-free A* navigation",
    actions = { "domain", "solve", "move", "resolveOverlap" },
  },
  roomBarrier = {
    scope = "both",
    description = "Room-entry synchronization barrier across online seats (D036)",
    actions = { "ready", "status" },
  },
  cutsceneBarrier = {
    scope = "both",
    description = "Global locking cutscene & major presentation barrier (D093/D095)",
    actions = { "report", "status" },
  },
  exitVote = {
    scope = "both",
    description = "Cross-room exit door consensus voting (D039)",
    actions = { "start", "confirm", "cancel" },
  },
  hubMerge = {
    scope = "both",
    description = "Crossroads local-mode merge barrier, stream receipts, presence, sync checks, world claims, gifts, purchases & departure (D068/D074)",
    actions = { "claim", "gift", "buy", "talk", "depart", "mergeReady", "receipt", "position", "check" },
  },
  dialogueSync = {
    scope = "both",
    description = "Shared mainline dialogue advancement, cancellation, choice voting & private talk uplink (D056/D057/D075)",
    actions = { "advance", "vote", "choose", "cancel", "localMessage" },
  },
  boonChoice = {
    scope = "both",
    description = "Per-seat boon / reward choice & scoped claim submission (D037)",
    actions = { "choose", "claim" },
  },
  runClear = {
    scope = "both",
    description = "Per-seat run-clear summary screen close (D061-2)",
    actions = { "close" },
  },
  seatUplink = {
    scope = "both",
    description = "Per-seat personal state delta/commit uplink (H4/D075)",
    actions = { "message" },
  },
  fallbacks = {
    scope = "both",
    description = "Explicit named fallback recording, counting and telemetry (D136 B3)",
    actions = { "record", "count", "snapshot", "line" },
  },
}

function MpApi.isAllowedOperation(op)
  return type(op) == "string" and MpApi.OPERATIONS[op] ~= nil
end

function MpApi.listOperations()
  local out = {}
  for name in pairs(MpApi.OPERATIONS) do
    out[#out + 1] = name
  end
  table.sort(out)
  return out
end

function MpApi.isAllowedForScope(op, scope)
  local spec = type(op) == "string" and MpApi.OPERATIONS[op] or nil
  if not spec then return false end
  if scope == nil or spec.scope == "both" then return true end
  return spec.scope == scope
end

-- Dispatches strictly through the whitelisted Multiplayer API contract.
-- Enforces operation whitelist, scope isolation (client vs authority), and
-- action whitelist; any violation is explicitly refused.
function MpApi.dispatchScoped(scope, op, action, handlers, ...)
  local spec = type(op) == "string" and MpApi.OPERATIONS[op] or nil
  if not spec then
    return nil, "mp_api: unregistered operation " .. tostring(op)
  end
  if scope ~= nil and spec.scope ~= "both" and spec.scope ~= scope then
    return nil, ("mp_api: scope mismatch for %s (required=%s, actual=%s)"):format(
      op, tostring(spec.scope), tostring(scope))
  end
  local validAction = false
  for _, allowed in ipairs(spec.actions) do
    if allowed == action then
      validAction = true
      break
    end
  end
  if not validAction then
    return nil, ("mp_api: unregistered action %s.%s"):format(op, tostring(action))
  end
  local group = type(handlers) == "table" and handlers[op] or nil
  local fn = type(group) == "table" and group[action] or nil
  if type(fn) ~= "function" then
    return nil, ("mp_api: handler unavailable for %s.%s"):format(op, tostring(action))
  end
  return fn(...)
end

function MpApi.dispatch(op, action, handlers, ...)
  local scope = type(handlers) == "table" and handlers._scope or nil
  return MpApi.dispatchScoped(scope, op, action, handlers, ...)
end

-- Client-side centralized Multiplayer API gateway bound to a live play client
-- provider function `getClient() -> (client, joined)`.
function MpApi.newClientGateway(getClient, fallbackBucket)
  assert(type(getClient) == "function", "MpApi.newClientGateway requires getClient()")
  local bucket = type(fallbackBucket) == "table" and fallbackBucket or Fallback.newBucket()
  local function joinedClient()
    local client, joined = getClient()
    if not client or not joined then
      return nil, "seat not connected"
    end
    return client
  end

  local function requireMsgType(action, msg, allowed)
    local t = type(msg) == "table" and msg.t or nil
    if type(t) ~= "string" or not allowed[t] then
      Fallback.record(bucket, "mp_api_invalid_message",
        ("action=%s t=%s"):format(tostring(action), tostring(t or type(msg))))
      return nil, ("mp_api: invalid message type for %s (got %s)"):format(
        tostring(action), tostring(t or type(msg)))
    end
    return msg
  end

  local TALK_LOCAL_TYPES = { talkEffect = true, talkDone = true }
  local SEAT_UPLINK_TYPES = { seatDelta = true, seatCommit = true }
  local HUB_MERGE_READY_TYPES = { hubMergeReady = true }
  local HUB_RECEIPT_TYPES = { hubAck = true, hubNack = true }
  local HUB_POS_TYPES = { hubPos = true }
  local HUB_CHECK_TYPES = { hubCheck = true }

  local handlers = {
    _scope = "client",
    exitVote = {
      start = function(door)
        local c, err = joinedClient()
        if not c then return nil, err end
        return c:exitVote("start", door)
      end,
      confirm = function(door)
        local c, err = joinedClient()
        if not c then return nil, err end
        return c:exitVote("confirm", door)
      end,
      cancel = function(door)
        local c, err = joinedClient()
        if not c then return nil, err end
        return c:exitVote("cancel", door)
      end,
    },
    dialogueSync = {
      advance = function()
        local c, err = joinedClient()
        if not c then return nil, err end
        return c:talk("advance")
      end,
      vote = function(k)
        local c, err = joinedClient()
        if not c then return nil, err end
        return c:talk("vote", k)
      end,
      choose = function(k)
        local c, err = joinedClient()
        if not c then return nil, err end
        return c:talk("choose", k)
      end,
      cancel = function()
        local c, err = joinedClient()
        if not c then return nil, err end
        return c:talk("cancel")
      end,
      localMessage = function(msg)
        local okMsg, msgErr = requireMsgType("dialogueSync.localMessage", msg, TALK_LOCAL_TYPES)
        if not okMsg then return nil, msgErr end
        local c, err = joinedClient()
        if not c then return nil, err end
        return c:sendLocal(okMsg)
      end,
    },
    boonChoice = {
      choose = function(choice, op)
        local c, err = joinedClient()
        if not c then return nil, err end
        return c:chooseBoon(choice, op)
      end,
    },
    runClear = {
      close = function()
        local c, err = joinedClient()
        if not c then return nil, err end
        return c:closeRunClear()
      end,
    },
    seatUplink = {
      message = function(msg)
        local okMsg, msgErr = requireMsgType("seatUplink.message", msg, SEAT_UPLINK_TYPES)
        if not okMsg then return nil, msgErr end
        local c, err = joinedClient()
        if not c then return nil, err end
        return c:sendLocal(okMsg)
      end,
    },
    cutsceneBarrier = {
      report = function(idOrOp, op)
        local c, err = joinedClient()
        if not c then return nil, err end
        return c:cutscene(idOrOp, op)
      end,
      status = function()
        local c = getClient()
        return c and c.view and c.view.cutsceneView or nil
      end,
    },
    roomBarrier = {
      ready = function(inst)
        local c, err = joinedClient()
        if not c then return nil, err end
        return c:sendRoomReady(inst)
      end,
      status = function()
        local c = getClient()
        return c and { roomReadyInst = c.roomReadyInst, loadedRoom = c.loadedRoom } or nil
      end,
    },
    hubMerge = {
      claim = function(kind, target, arg, multi, acts, onAnswer)
        local c, err = joinedClient()
        if not c then return nil, err end
        return c:hubClaim(kind, target, arg, multi, acts, onAnswer)
      end,
      gift = function(npc, resource, amount, lines)
        local c, err = joinedClient()
        if not c then return nil, err end
        return c:hubGift(npc, resource, amount, lines)
      end,
      buy = function(op, item)
        local c, err = joinedClient()
        if not c then return nil, err end
        return c:hubBuy(op, item)
      end,
      talk = function(npc, lines, x, y)
        local c, err = joinedClient()
        if not c then return nil, err end
        return c:hubTalk(npc, lines, x, y)
      end,
      depart = function(kind, door, map, x, y, reach)
        local c, err = joinedClient()
        if not c then return nil, err end
        return c:hubDepart(kind, door, map, x, y, reach)
      end,
      mergeReady = function(msg)
        local okMsg, msgErr = requireMsgType("hubMerge.mergeReady", msg, HUB_MERGE_READY_TYPES)
        if not okMsg then return nil, msgErr end
        local c, err = joinedClient()
        if not c then return nil, err end
        return c:sendLocal(okMsg)
      end,
      receipt = function(msg)
        local okMsg, msgErr = requireMsgType("hubMerge.receipt", msg, HUB_RECEIPT_TYPES)
        if not okMsg then return nil, msgErr end
        local c, err = joinedClient()
        if not c then return nil, err end
        return c:hubReceipt(okMsg)
      end,
      position = function(msg)
        local okMsg, msgErr = requireMsgType("hubMerge.position", msg, HUB_POS_TYPES)
        if not okMsg then return nil, msgErr end
        local c, err = joinedClient()
        if not c then return nil, err end
        return c:hubReceipt(okMsg)
      end,
      check = function(msg)
        local okMsg, msgErr = requireMsgType("hubMerge.check", msg, HUB_CHECK_TYPES)
        if not okMsg then return nil, msgErr end
        local c, err = joinedClient()
        if not c then return nil, err end
        return c:hubReceipt(okMsg)
      end,
    },
    fallbacks = {
      record = function(name, detail, logFn) return Fallback.record(bucket, name, detail, logFn) end,
      count = function(name) return Fallback.count(bucket, name) end,
      snapshot = function() return Fallback.snapshot(bucket) end,
      line = function(prefix) return Fallback.line(bucket, prefix) end,
    },
  }

  local gateway = {
    scope = "client",
    fallbacks = bucket,
    operations = MpApi.listOperations(),
  }
  function gateway.call(op, action, ...)
    return MpApi.dispatchScoped("client", op, action, handlers, ...)
  end
  function gateway.roomReady(inst)
    return MpApi.dispatchScoped("client", "roomBarrier", "ready", handlers, inst)
  end
  function gateway.exitVote(op, door)
    return MpApi.dispatchScoped("client", "exitVote", op, handlers, door)
  end
  function gateway.talk(op, k)
    return MpApi.dispatchScoped("client", "dialogueSync", op, handlers, k)
  end
  function gateway.cutscene(idOrOp, op)
    return MpApi.dispatchScoped("client", "cutsceneBarrier", "report", handlers, idOrOp, op)
  end
  function gateway.hubClaim(kind, target, arg, multi, acts, onAnswer)
    return MpApi.dispatchScoped("client", "hubMerge", "claim", handlers, kind, target, arg, multi, acts, onAnswer)
  end
  function gateway.hubGift(npc, resource, amount, lines)
    return MpApi.dispatchScoped("client", "hubMerge", "gift", handlers, npc, resource, amount, lines)
  end
  function gateway.hubBuy(op, item)
    return MpApi.dispatchScoped("client", "hubMerge", "buy", handlers, op, item)
  end
  function gateway.hubTalk(npc, lines, x, y)
    return MpApi.dispatchScoped("client", "hubMerge", "talk", handlers, npc, lines, x, y)
  end
  function gateway.hubDepart(kind, door, map, x, y, reach)
    return MpApi.dispatchScoped("client", "hubMerge", "depart", handlers, kind, door, map, x, y, reach)
  end
  function gateway.hubMergeReady(msg)
    return MpApi.dispatchScoped("client", "hubMerge", "mergeReady", handlers, msg)
  end
  function gateway.hubReceipt(msg)
    return MpApi.dispatchScoped("client", "hubMerge", "receipt", handlers, msg)
  end
  function gateway.hubPos(msg)
    return MpApi.dispatchScoped("client", "hubMerge", "position", handlers, msg)
  end
  function gateway.hubCheck(msg)
    return MpApi.dispatchScoped("client", "hubMerge", "check", handlers, msg)
  end
  function gateway.chooseBoon(choice, op)
    return MpApi.dispatchScoped("client", "boonChoice", "choose", handlers, choice, op)
  end
  function gateway.closeRunClear()
    return MpApi.dispatchScoped("client", "runClear", "close", handlers)
  end
  function gateway.talkLocal(msg)
    return MpApi.dispatchScoped("client", "dialogueSync", "localMessage", handlers, msg)
  end
  function gateway.seatUplink(msg)
    return MpApi.dispatchScoped("client", "seatUplink", "message", handlers, msg)
  end
  return gateway
end

-- Authority-side centralized Multiplayer API gateway bound to a Game instance.
function MpApi.newAuthorityGateway(game, fallbackBucket)
  assert(type(game) == "table", "MpApi.newAuthorityGateway requires a game instance")
  local bucket = type(fallbackBucket) == "table" and fallbackBucket or (game.fallbacks or Fallback.newBucket())
  game.fallbacks = bucket

  local handlers = {
    _scope = "authority",
    scatter = {
      domain = function(anchor, opts)
        if type(game.SeatNavDomain) ~= "function" then return nil, "seatNav domain unavailable" end
        return game:SeatNavDomain(anchor, opts)
      end,
      solve = function(anchor, seats, opts)
        if type(game.SeatNavScatter) ~= "function" then return nil, "seatNav scatter unavailable" end
        return game:SeatNavScatter(anchor, seats, opts)
      end,
      move = function(seat, gx, gy, opts)
        if type(game.SeatNavMove) ~= "function" then return nil, "seatNav move unavailable" end
        return game:SeatNavMove(seat, gx, gy, opts)
      end,
      resolveOverlap = function(anchor, seats, opts)
        if type(game.SeatNavResolveOverlap) ~= "function" then return nil, "seatNav resolveOverlap unavailable" end
        return game:SeatNavResolveOverlap(anchor, seats, opts)
      end,
    },
    roomBarrier = {
      ready = function(seat, inst, now)
        if type(game.RoomSyncReady) ~= "function" then return nil, "roomReady unavailable" end
        return game:RoomSyncReady(seat, inst, now)
      end,
      status = function() return type(game.RoomSync) == "function" and game:RoomSync() or nil end,
    },
    cutsceneBarrier = {
      report = function(seat, id, op, now, source)
        if type(game.CutsceneReport) ~= "function" then return nil, "cutscene unavailable" end
        return game:CutsceneReport(seat, id, op, now, source)
      end,
      status = function() return type(game.CutsceneState) == "function" and game:CutsceneState() or nil end,
    },
    exitVote = {
      start = function(seat, door, source)
        if type(game.ExitVote) ~= "function" then return nil, "exitVote unavailable" end
        return game:ExitVote(seat, "start", door, source)
      end,
      confirm = function(seat, door, source)
        if type(game.ExitVote) ~= "function" then return nil, "exitVote unavailable" end
        return game:ExitVote(seat, "confirm", door, source)
      end,
      cancel = function(seat, door, source)
        if type(game.ExitVote) ~= "function" then return nil, "exitVote unavailable" end
        return game:ExitVote(seat, "cancel", door, source)
      end,
    },
    hubMerge = {
      claim = function(seat, msg, now)
        if type(game.HubClaim) ~= "function" then return nil, "hub claim unavailable" end
        return game:HubClaim(seat, msg, now)
      end,
      gift = function(seat, msg, now)
        if type(game.HubGift) ~= "function" then return nil, "hub gift unavailable" end
        return game:HubGift(seat, msg, now)
      end,
      buy = function(op, seat, item)
        if type(game.WorldBuy) ~= "function" then return nil, "world purchase unavailable" end
        return game:WorldBuy(op, seat, item)
      end,
      talk = function(seat, msg, now)
        if type(game.HubTalk) ~= "function" then return nil, "hub talk unavailable" end
        return game:HubTalk(seat, msg, now)
      end,
      depart = function(seat, msg, now)
        if type(game.HubDepart) ~= "function" then return nil, "hub departure unavailable" end
        return game:HubDepart(seat, msg, now)
      end,
      mergeReady = function(seat, msg, now)
        if type(game.HubMergeReady) ~= "function" then return nil, "hub merge unavailable" end
        return game:HubMergeReady(seat, msg, now)
      end,
      receipt = function(seat, conn, kind, v, now)
        if type(game.HubStreamReceipt) ~= "function" then return nil, "hub stream unavailable" end
        return game:HubStreamReceipt(seat, conn, kind, v, now)
      end,
      position = function(seat, msg, now)
        if type(game.HubPosition) ~= "function" then return nil, "hub presence unavailable" end
        return game:HubPosition(seat, msg, now)
      end,
      check = function(seat, conn, msg, now)
        if type(game.HubCheck) ~= "function" then return nil, "hub check unavailable" end
        return game:HubCheck(seat, conn, msg, now)
      end,
    },
    dialogueSync = {
      advance = function(seat, kOrSource, maybeSource)
        if type(game.Talk) ~= "function" then return nil, "talk unavailable" end
        local source = maybeSource ~= nil and maybeSource or (type(kOrSource) == "string" and kOrSource or nil)
        return game:Talk(seat, "advance", nil, source)
      end,
      vote = function(seat, k, source)
        if type(game.Talk) ~= "function" then return nil, "talk unavailable" end
        return game:Talk(seat, "vote", k, source)
      end,
      choose = function(seat, k, source)
        if type(game.Talk) ~= "function" then return nil, "talk unavailable" end
        return game:Talk(seat, "choose", k, source)
      end,
      cancel = function(seat, kOrSource, maybeSource)
        if type(game.Talk) ~= "function" then return nil, "talk unavailable" end
        local source = maybeSource ~= nil and maybeSource or (type(kOrSource) == "string" and kOrSource or nil)
        return game:Talk(seat, "cancel", nil, source)
      end,
      localMessage = function(seat, req)
        if type(game.TalkLocalMessage) ~= "function" then return nil, "talkLocal unavailable" end
        return game:TalkLocalMessage(seat, req)
      end,
    },
    boonChoice = {
      choose = function(seat, choice, op)
        if type(game.ChooseBoon) ~= "function" then return nil, "chooseBoon unavailable" end
        return game:ChooseBoon(seat, choice, op)
      end,
      claim = function(seat, room, reward, round, choice)
        if type(game.ClaimBoon) ~= "function" then return nil, "claimBoon unavailable" end
        return game:ClaimBoon(seat, room, reward, round, choice)
      end,
    },
    runClear = {
      close = function(seat, source)
        if type(game.RunClearClose) ~= "function" then return nil, "runClear unavailable" end
        return game:RunClearClose(seat, source)
      end,
    },
    seatUplink = {
      message = function(seat, req)
        if type(game.SeatUplinkMessage) ~= "function" then return nil, "seatUplink unavailable" end
        return game:SeatUplinkMessage(seat, req)
      end,
    },
    fallbacks = {
      record = function(name, detail, logFn) return Fallback.record(bucket, name, detail, logFn) end,
      count = function(name) return Fallback.count(bucket, name) end,
      snapshot = function() return Fallback.snapshot(bucket) end,
      line = function(prefix) return Fallback.line(bucket, prefix) end,
    },
  }

  local gateway = {
    scope = "authority",
    fallbacks = bucket,
    operations = MpApi.listOperations(),
  }
  function gateway.call(op, action, ...)
    return MpApi.dispatchScoped("authority", op, action, handlers, ...)
  end
  return gateway
end

-- Unified authority dispatch helper: routes through game:MpApi() when available
-- (or caches an authority gateway on partial/test game tables) so zero call sites
-- ever bypass Interface #2.
function MpApi.authorityCall(game, op, action, ...)
  if type(game) ~= "table" then
    return nil, "mp_api: authority game unavailable"
  end
  local gw
  if type(game.MpApi) == "function" then
    gw = game:MpApi()
  else
    gw = game._mpApi
    if type(gw) ~= "table" or type(gw.call) ~= "function" then
      gw = MpApi.newAuthorityGateway(game)
      game._mpApi = gw
    end
  end
  return gw.call(op, action, ...)
end

-- Shared declarative Config.SCHEMA parameter resolver safe under stripped
-- reload-test configs (eliminates per-module resolveNavCfg copy-paste).
function MpApi.resolveConfig(ownerOrCfg, key, override)
  local cfgTable = (type(ownerOrCfg) == "table" and type(ownerOrCfg.config) == "table" and ownerOrCfg.config)
    or (type(ownerOrCfg) == "table" and ownerOrCfg)
    or (type(config) == "table" and config)
    or Config
  if type(Config) == "table" and type(Config.resolve) == "function" then
    return Config.resolve(cfgTable, key, override)
  end
  if type(override) == "number" then return override end
  if type(cfgTable) == "table" and type(cfgTable[key]) == "number" then return cfgTable[key] end
  local spec = type(Config) == "table" and type(Config.SCHEMA) == "table" and Config.SCHEMA[key]
  return type(spec) == "table" and spec.default or nil
end

return MpApi
