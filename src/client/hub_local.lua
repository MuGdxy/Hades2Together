-- The Crossroads local mode on a guest (D068/D069, docs/research/hub-local.md
-- §2): the guest runs its own Crossroads with the retail scripts, from the
-- state the authority streamed and committed (hack/hub_mode.lua), in memory only.
--
-- The state arrives as a stream (D074, docs/research/hub-local.md §3.2,
-- authority/hub_stream.lua): every complete version (manifest + chunks) is
-- folded into a staged copy that is not used; only a commit marker
-- (hubCommit) makes a version visible, when the staged copy is that version
-- and its digest matches. A digest that does not match is answered with
-- hubNack and the staged copy is dropped (the authority streams everything
-- again).
-- State (view.hub):
--   staged      { [unit] = text } the folded versions, stagedV the newest
--   open        the version being received
--   ready       { id, head, value } the newest committed state
--   mode        "view" (puppet mode) or "local"
--   installedId the committed version the local Crossroads runs on
-- Per frame (client/guest.lua, HubLocal.frame):
--   * the newest snap2 marks the room local and a committed state not yet
--     installed is ready: install it (gate local policy, GameState/CurrentRun
--     and the hub session globals in memory, then the retail LoadMap of its
--     map; the retail hub load path runs: StartDeathLoop after a death, else
--     DeathAreaRoomTransition), then hubAck;
--   * the newest snap2 no longer marks it local while the guest is local:
--     back to puppet mode (gate default deny); the view follows the
--     authority's room as usual.
-- Nothing is written to disk (D040 invariant 1 holds in both modes: the gate
-- refuses Gate.PERSIST and Gate.PLATFORM in local mode as well).

local GraphCodec = import("gameplay/value_graph.lua")
local MpApi = import("multiplayer/mp_api.lua")
local Fallback = MpApi.Fallback
local Messages = import("protocol/messages.lua")
local Phi = import("input/phi.lua")
local Stream = import("authority/hub_stream.lua")
local SeatState = import("multiplayer/seat_state.lua")
local Puppet = import("hack/puppet.lua")
local Present = import("client/present.lua")
local TeleportAction = import("hack/teleport_action.lua")
local CutscenePlay = import("client/cutscene_play.lua")

-- Fixed-frame sync check (D069-3, docs/research/hub-local.md §3.1): every
-- CHECK_TICKS snap2 ticks while local (config.hubCheckTicks), and once right
-- after each install, the guest sends the digests of its personal partition
-- and of its GameState's world partition; the authority compares and, on a
-- mismatch, commits its state again (kind reinstall), which the guest puts
-- in memory without a map load.

local SeatUplink = import("client/seat_uplink.lua")
local SeatConfig = import("multiplayer/seat_config.lua")
local WorldMerge = import("multiplayer/world_merge.lua")
local NavScatter = import("multiplayer/nav_scatter.lua")

local okCfg, Config = pcall(import, "config.lua")
Config = (okCfg and type(Config) == "table") and Config or nil

local function schemaDefault(key, fallback)
  local spec = Config and type(Config.SCHEMA) == "table" and Config.SCHEMA[key]
  if type(spec) == "table" and type(spec.default) == "number" then return spec.default end
  return fallback
end

local function resolveVisualParam(st, key, fallback)
  local cfgTable = (type(st) == "table" and type(st.config) == "table" and st.config)
    or (type(config) == "table" and config)
    or Config
  if Config and type(Config.resolve) == "function" then
    local val = Config.resolve(cfgTable, key)
    if type(val) == "number" then return val end
  end
  if type(cfgTable) == "table" and type(cfgTable[key]) == "number" then return cfgTable[key] end
  return schemaDefault(key, fallback)
end

local HubLocal = {}
HubLocal.CHECK_TICKS = schemaDefault("hubCheckTicksDefault", 100)

function HubLocal.new()
  return { mode = "view", installs = 0, leaves = 0, chunks = 0, bytes = 0, versions = 0, commits = 0, nacks = 0,
    errors = 0, staged = {}, stagedV = 0, checks = 0, reinstalls = 0 }
end

-- The committed mirror (D074): the newest committed version and its state,
-- for any consumer (the Crossroads install, dialog's local private talk).
function HubLocal.committed(st)
  local ready = st.ready
  if ready then return ready.id, ready.value, ready.head end
end

local function send(st, msg)
  local mpApi = type(st) == "table" and st.mpApi or nil
  local t = type(msg) == "table" and msg.t or nil
  local fn = nil
  if type(mpApi) == "table" then
    if (t == "hubAck" or t == "hubNack") and type(mpApi.hubReceipt) == "function" then
      fn = mpApi.hubReceipt
    elseif t == "hubPos" and type(mpApi.hubPos) == "function" then
      fn = mpApi.hubPos
    elseif t == "hubCheck" and type(mpApi.hubCheck) == "function" then
      fn = mpApi.hubCheck
    elseif t == "hubMergeReady" and type(mpApi.hubMergeReady) == "function" then
      fn = mpApi.hubMergeReady
    elseif (t == "seatDelta" or t == "seatCommit") and type(mpApi.seatUplink) == "function" then
      fn = mpApi.seatUplink
    else
      st.fallbacks = st.fallbacks or Fallback.newBucket()
      Fallback.record(st.fallbacks, "hub_local_unknown_message", "t=" .. tostring(t))
      st.errors = (st.errors or 0) + 1
      st.error = "send unknown hub message: " .. tostring(t)
      return
    end
  elseif type(st.send) == "function" then
    fn = st.send
  end
  if type(fn) == "function" then
    local ok, err = pcall(fn, msg)
    if not ok then
      st.errors = (st.errors or 0) + 1
      st.error = "send " .. tostring(t or "?") .. ": " .. tostring(err)
    end
  end
end

-- The world part the check compares (D069-3, D070): only exclusive world keys.
-- A commutative world key (merge sum, max, union, once: GameState.TotalTime,
-- BiomeVisits ...) grows in every process between merges by design (class 2);
-- it agrees only after the authority's reduction, so its live value is not
-- compared (hub live run 6: TotalTime differed at every check).
-- World-derived in local mode (lead's coupling 1, §1.3): a seat's local
-- recomputation is its own display (a weapon change recomputes the Chaos
-- trial from its own weapon); the authority computes it at the departure.
-- Not compared.
HubLocal.LOCAL_DERIVED = { ActiveShrineBounty = true }

function HubLocal.checkedWorld(gs)
  local out = {}
  for k, v in pairs(SeatState.worldOf(gs, nil).GameState or {}) do
    local _, merge = SeatState.classify("GameState." .. tostring(k))
    if (merge == nil or merge == "exclusive") and not HubLocal.LOCAL_DERIVED[k] then out[k] = v end
  end
  return out
end

-- Per top-level key digests of a personal partition ({ GameState, CurrentRun })
-- and of a world GameState partition (the names both sides use).
function HubLocal.keyDigests(personal, world)
  local keys = {}
  for _, root in ipairs({ "GameState", "CurrentRun" }) do
    for k, v in pairs(personal and personal[root] or {}) do
      if type(k) == "string" then keys["P." .. root .. "." .. k] = SeatState.digest(v) end
    end
  end
  for k, v in pairs(world or {}) do
    if type(k) == "string" then keys["W." .. k] = SeatState.digest(v) end
  end
  return keys
end

-- This seat's personal changes go up (H4; client/seat_uplink.lua, the
-- seat's one uplink): the personal partition is diffed against the one the
-- authority holds (st.uplinkBase: the installed partition, then each
-- acknowledged upload). One version in flight; the next waits for its
-- receipt. Returns true when the authority holds this seat's partition as of
-- st.uplinkBase (nothing in flight): the sync check can compare now.
local function uplinkStep(st, up, g)
  -- After a reconnect nothing goes up (and nothing is checked) until this
  -- connection's commit is installed: an upload between the commit's snapshot
  -- and the install would be on the authority but not in the installed state
  -- (live runs 24-25: personal SpeechRecord mismatches after a rejoin).
  if st.uplinkHold then return false end
  local sendFn = function(msg) send(st, msg) end
  if up.resendFrom and up.inflight and up.inflight.owner == "hub" then
    SeatUplink.resend(up, sendFn)
    return false
  end
  if not SeatUplink.idle(up) then return false end
  if st.uplinkSent then
    -- The upload was acknowledged: its partition is the authority's, and its
    -- world increments are reduced there.
    st.uplinkBase, st.uplinkSent = st.uplinkSent, nil
    if st.worldSent then st.worldBase, st.worldSent = st.worldSent, nil end
    return true
  end
  if not st.uplinkBase or type(g.GameState) ~= "table" then return true end
  local after = SeatState.extract(g.GameState, g.CurrentRun)
  local ops = SeatState.diff(st.uplinkBase, after)
  -- The commutative world keys' increments since the common world (D070 class 2).
  local worldNow = st.worldBase and WorldMerge.snapshot(g.GameState, g.CurrentRun)
  local merges = worldNow and WorldMerge.ops(st.worldBase, worldNow) or {}
  for _, op in ipairs(merges) do ops[#ops + 1] = op end
  if #ops == 0 then return true end
  SeatUplink.send(up, ops, sendFn, "hub")
  st.uplinkSent = after
  st.worldSent = #merges > 0 and worldNow or nil
  st.mergeOps = (st.mergeOps or 0) + #merges
  st.uploads, st.uploadOps = (st.uploads or 0) + 1, (st.uploadOps or 0) + #ops
  local paths = {}
  for i, op in ipairs(ops) do
    if i > 4 then break end
    paths[#paths + 1] = table.concat(op.path, ".", 1, math.min(#op.path, 3))
  end
  st.lastUpload = table.concat(paths, ",")
  return false
end
HubLocal.uplinkStep = uplinkStep

-- One sync check of the installed state (see CHECK_TICKS). The personal part
-- is the partition the authority acknowledged (every local change goes up
-- before a check), so a personal mismatch is a real divergence of the two
-- copies, not this seat's own play still on its way.
function HubLocal.check(st, g, tick)
  if not st.installedId or type(g.GameState) ~= "table" then return end
  -- The vow altar's lease is this seat's: its vows differ from the authority's
  -- by its open screen until the close's commit (§1.3 (b)); no check meanwhile.
  if st.lease then st.leaseSkips = (st.leaseSkips or 0) + 1; return end
  local personalPart = st.uplinkBase or SeatState.extract(g.GameState, g.CurrentRun)
  local worldPart = HubLocal.checkedWorld(g.GameState)
  local personal, world = SeatState.digest(personalPart), SeatState.digest(worldPart)
  st.checks, st.lastCheck = st.checks + 1, tick
  send(st, Messages.hubCheck(tick, st.installedId, personal, world, HubLocal.keyDigests(personalPart, worldPart)))
end

-- Whether a committed key of `root` (or one entry of a split table) belongs
-- to the partition a reinstall replaces.
local function inPart(part, key, entry, root)
  if part == "all" or part == nil then return true end
  local home = SeatState.classify((root or "GameState") .. "." .. tostring(key), entry)
  if home == "derived" then return false end
  return (home == "world") == (part == "world")
end

-- Puts the committed `value` of key `key` of live root table `live` in place
-- for partition `part`: a split table only its entries of that partition.
local function replaceKey(root, live, key, value, part)
  local _, _, row = SeatState.classify(root .. "." .. tostring(key))
  if part ~= "all" and row and row.split and type(value) == "table" and type(live[key]) == "table" then
    local t = live[key]
    for k in pairs(t) do if inPart(part, key, k, root) and value[k] == nil then t[k] = nil end end
    for k, v in pairs(value) do if inPart(part, key, k, root) then t[k] = v end end
  elseif inPart(part, key, nil, root) then
    live[key] = value
  end
end

-- One diff op (SeatState.diff: { op = set|del, path = { root, top [, key] } })
-- applied in place to the live GameState/CurrentRun.
local function applyLive(g, op)
  local root, top, k = g[op.path[1]], op.path[2], op.path[3]
  if type(root) ~= "table" then return end
  if k == nil then
    root[top] = op.op == "set" and op.value or nil
  else
    if type(root[top]) ~= "table" then root[top] = {} end
    root[top][k] = op.op == "set" and op.value or nil
  end
end

-- Map objects bound to world tables (retail keeps the same table in the map
-- object and in GameState): after a world reinstall they are set up again
-- the way a map load does it, from the new world values. Garden plots
-- (GardenLogic.lua:1 SetupGardenPlot: OverwriteTableKeys from
-- GameState.GardenPlots, the plot object becomes the GameState entry again,
-- its plant spawned when seeded); the old plant object goes first.
local function refreshGarden(g, oldPlots)
  if type(g.SetupGardenPlot) ~= "function" then return 0 end
  local n = 0
  -- The plot objects: on the map's active obstacles, or (live run 18: not there
  -- on the guests) the set-up GameState.GardenPlots entries of the old world.
  local objs, seen = {}, {}
  for _, obj in pairs(g.MapState and g.MapState.ActiveObstacles or {}) do objs[#objs + 1] = obj end
  for _, obj in pairs(type(oldPlots) == "table" and oldPlots or {}) do objs[#objs + 1] = obj end
  for _, obj in ipairs(objs) do
    if type(obj) == "table" and obj.OnUsedFunctionName == "UseGardenPlot" and obj.ObjectId and not seen[obj.ObjectId] then
      seen[obj.ObjectId] = true
      if obj.PlantId and type(g.Destroy) == "function" then pcall(g.Destroy, { Id = obj.PlantId }) end
      obj.PlantId, obj.SeedName, obj.ReadyForHarvest = nil, nil, nil
      local ok = pcall(g.SetupGardenPlot, obj, obj.SetupGameStateRequirements and {} or nil)
      if ok then n = n + 1 end
    end
  end
  return n
end
HubLocal.refreshGarden = refreshGarden

-- Hub_Main's exit door to Hub_PreRun is locked by BlockHubExitForNarrative on
-- map load while a key Hecate event is queued or WorldUpgradeTimeStop is
-- affordable and unpurchased; UnblockHubExitForNarrative clears it on the
-- authority when that dialogue or purchase finishes. After a world reinstall on
-- a guest's local Hub_Main, clear any now-recorded PlayOnce queued line on hub
-- NPCs, re-evaluate every narrative-blocked obstacle's BlockHubExitForNarrative
-- SetupEvents requirements, and unblock once none hold.
local function refreshHubExit(g)
  local activeObs = type(g.MapState) == "table" and type(g.MapState.ActiveObstacles) == "table" and g.MapState.ActiveObstacles or nil
  if not activeObs then return 0 end
  local blocked = {}
  for _, obs in pairs(activeObs) do
    if type(obs) == "table" and obs.BlockedByNarrative == true then
      blocked[#blocked + 1] = obs
    end
  end
  if #blocked == 0 then return 0 end
  local rec = type(g.GameState) == "table" and g.GameState.TextLinesRecord
  if type(rec) == "table" then
    for _, unit in pairs(g.ActiveEnemies or {}) do
      local nl = type(unit) == "table" and unit.NextInteractLines
      if type(nl) == "table" and nl.PlayOnce and nl.Name and rec[nl.Name] then
        unit.NextInteractLines = nil
        if type(g.CheckAvailableTextLines) == "function" then pcall(g.CheckAvailableTextLines, unit) end
      end
    end
  end
  local unblocked = 0
  for _, obs in ipairs(blocked) do
    local stillBlocked = false
    if type(obs.SetupEvents) == "table" and type(g.IsGameStateEligible) == "function" then
      for _, ev in ipairs(obs.SetupEvents) do
        if type(ev) == "table" and ev.FunctionName == "BlockHubExitForNarrative" then
          if ev.GameStateRequirements == nil then
            stillBlocked = true
            break
          end
          local ok, res = pcall(g.IsGameStateEligible, obs, ev.GameStateRequirements)
          if ok and res == true then
            stillBlocked = true
            break
          end
        end
      end
    end
    if not stillBlocked then
      if type(g.UnblockHubExitForNarrative) == "function" then
        pcall(g.UnblockHubExitForNarrative)
      else
        obs.BlockedByNarrative = false
      end
      unblocked = unblocked + 1
    end
  end
  return unblocked
end
HubLocal.refreshHubExit = refreshHubExit

-- A reinstall commit while local: the partition the authority found
-- different is put in memory (top-level keys assigned in place; for a split
-- table only its entries of that partition; the local map and its objects
-- stay). The other partition keeps the seat's local values.
-- A personal reinstall replaces the GameState and the CurrentRun personal
-- keys (live run 12: CurrentRun.SpeechRecord was left out and differed at
-- every check). This seat's local writes made after the check was sent are
-- its own: they are rebased onto the authority's partition and go up next
-- (live run 12: a reinstall dropped a local write before it went up).
function HubLocal.reinstall(st, g)
  local ready = st.ready
  local part = ready.head.part or "all"
  local pending, pendingWorld
  if part ~= "world" and st.uplinkBase then
    pending = SeatState.diff(st.uplinkBase, SeatState.extract(g.GameState, g.CurrentRun))
  end
  if part ~= "personal" and st.worldBase then
    pendingWorld = WorldMerge.ops(st.worldBase, WorldMerge.snapshot(g.GameState, g.CurrentRun))
  end
  local oldPlots = g.GameState.GardenPlots
  for key, value in pairs(ready.value.GameState or {}) do replaceKey("GameState", g.GameState, key, value, part) end
  if part ~= "world" and type(g.CurrentRun) == "table" then
    -- The night's personal (and split mainline, when part == "all") keys;
    -- the world-only part of CurrentRun is not reinstalled while local.
    local run = ready.value.CurrentRun or {}
    for _, key in ipairs(SeatState.personalKeys("CurrentRun")) do replaceKey("CurrentRun", g.CurrentRun, key, run[key], part) end
  end
  -- The personal partition now is the authority's: the uplink builds on it,
  -- and the local writes since the check go on top of it (sent next).
  if part ~= "world" then
    st.uplinkBase, st.uplinkSent = SeatState.extract(g.GameState, g.CurrentRun), nil
    for _, op in ipairs(pending or {}) do applyLive(g, op) end
    st.rebased = (st.rebased or 0) + #(pending or {})
  end
  if part ~= "personal" then
    local okG, n = pcall(refreshGarden, g, oldPlots)
    if okG then st.refreshed = (st.refreshed or 0) + n end
    local okE, ne = pcall(refreshHubExit, g)
    if okE then st.refreshed = (st.refreshed or 0) + ne end
  end
  -- The world now is the authority's (with every seat's increments reduced):
  -- the common world for the next increments; this seat's own increments not
  -- yet sent go on top of it.
  if part ~= "personal" then
    st.worldBase, st.worldSent = WorldMerge.snapshot(g.GameState, g.CurrentRun), nil
    for _, op in ipairs(pendingWorld or {}) do WorldMerge.apply(g, op) end
    st.rebased = (st.rebased or 0) + #(pendingWorld or {})
  end
  st.installedId, st.installedSerial = ready.id, ready.serial
  st.reinstalls = st.reinstalls + 1
  send(st, Messages.hubAck(ready.id))
end

-- The CurrentRun keys a puppet-mode mirror keeps local: this window's own
-- hero unit and its room (the map it shows).
local MIRROR_KEEP = { Hero = true, CurrentRoom = true }

-- A mirror commit in puppet mode: the seat's state in memory (GameState
-- replaced; CurrentRun's keys but the local hero and room), no map load, the
-- gate stays default deny. Stock reads on this window (dialog's private
-- talk: IsTextLineEligible) then see the seat's own state.
function HubLocal.mirror(st, g)
  local ready = st.ready
  local value = ready.value
  if type(value.GameState) == "table" then g.GameState = value.GameState end
  local run, live = value.CurrentRun, g.CurrentRun
  if type(run) == "table" and type(live) == "table" then
    for k in pairs(live) do if not MIRROR_KEEP[k] and run[k] == nil then live[k] = nil end end
    for k, v in pairs(run) do if not MIRROR_KEEP[k] then live[k] = v end end
  end
  st.mirrorId, st.mirrorSerial, st.mirrors = ready.id, ready.serial, (st.mirrors or 0) + 1
  send(st, Messages.hubAck(ready.id))
end

-- The merge sync point (D072; docs/research/hub-local.md §4.1, H3.5), from
-- the authority: hubMergeReq (this seat's increments up, input held) and
-- hubMergeDone (the reduced world is commit v).
function HubLocal.mergeMessage(st, msg)
  if msg.t == "hubMergeReq" then
    st.merge = { id = msg.id, map = msg.map, state = "flush" }
    return true
  end
  if msg.t == "hubMergeDone" and st.merge and st.merge.id == msg.id then
    st.merge.doneV = msg.v
    return true
  end
  return msg.t == "hubMergeDone"
end

local HOLD = { Name = "H2TMerge" }
local function mergeStep(st, up, g)
  local m = st.merge
  if not m.held then
    -- This window's own stock input hold (a local input block, not the authority's).
    if type(g.AddInputBlock) == "function" then pcall(g.AddInputBlock, HOLD) end
    m.held, m.heldAt = true, os.clock()
  end
  if m.state == "flush" then
    local ok, ready = pcall(uplinkStep, st, up, g)
    if not ok then st.errors, st.error = st.errors + 1, "merge uplink: " .. tostring(ready) end
    if ok and ready and SeatUplink.idle(up) then
      local mergeMsg = Messages.hubMergeReady(m.id, up.v)
      if type(st.mpApi) == "table" and type(st.mpApi.hubMergeReady) == "function" then
        local okM, errM = pcall(st.mpApi.hubMergeReady, mergeMsg)
        if not okM then
          st.errors = (st.errors or 0) + 1
          st.error = "send hubMergeReady: " .. tostring(errM)
        end
      else
        send(st, mergeMsg)
      end
      m.state = "ready"
    end
  elseif m.state == "ready" and m.doneV and st.installedId and st.installedId >= m.doneV then
    if type(g.RemoveInputBlock) == "function" then pcall(g.RemoveInputBlock, HOLD) end
    st.merges = (st.merges or 0) + 1
    st.lastMerge = ("%d:%s:%d"):format(m.id, tostring(m.map), m.doneV)
    st.mergeHeld = os.clock() - (m.heldAt or os.clock()) -- a readback, not a criterion (D079)
    st.merge = nil
    st.checkDue = true
  end
end

-- D137 Astra R5-02: Crossroads market trade claim bypassing screen.SelectedItem hover.
-- Builds a validated E_HUB_CLAIM(market_trade: buy | sell_one | sell_all, itemKey, slotIdx?)
-- directly from Layer-1 Phi selection state via Layer-2a Predictor.
function HubLocal.marketTradeClaim(phiAdapter, predictor, mode, itemKey, slotIdx)
  local act, err = Phi.marketTradeAction(phiAdapter, mode, itemKey, slotIdx)
  if not act then return nil, err end
  if type(predictor) ~= "table" or type(predictor.emitHubClaim) ~= "function" then
    return nil, "missing_predictor"
  end
  return predictor:emitHubClaim(act.payload)
end

-- World write requests (H5): sent by Client:hubClaim, answered by the
-- authority with the commit that carries the result. Readback only: the data
-- arrives by that commit (a reinstall), and retail on the new state decides
-- what the next use does.
function HubLocal.claimSent(st, id, kind, target)
  st.claims = st.claims or { sent = 0, ok = 0, denied = 0 }
  st.claims.sent = st.claims.sent + 1
  st.claims.last = ("%d:%s:%s:sent"):format(id, kind, tostring(target))
  st.claimKinds = st.claimKinds or {}
  st.claimKinds[id] = kind
end

function HubLocal.claimResult(st, msg)
  st.claims = st.claims or { sent = 0, ok = 0, denied = 0 }
  local c = st.claims
  if msg.ok then c.ok = c.ok + 1 else c.denied = c.denied + 1 end
  c.last = ("%d:%s:v%s:%s"):format(msg.id, msg.ok and "ok" or "denied", tostring(msg.v), tostring(msg.why or ""):gsub("%s", "_"))
  -- The answer comes before its commit's chunks (a full state at the budget):
  -- the result is in memory once that version is installed (readback).
  c.waitV = msg.v
  -- The vow altar's lease (§1.3 (b)): held from its grant until its close is answered.
  local kind = st.claimKinds and st.claimKinds[msg.id]
  if st.claimKinds then st.claimKinds[msg.id] = nil end
  if kind == "shrine" and msg.ok then st.lease = msg.id
  elseif kind == "shrineClose" or (kind == "shrine" and st.lease == msg.id) then st.lease = nil end
  st.leaseLast = kind and kind:find("^shrine") and (kind .. ":" .. (msg.ok and "ok" or "denied")) or st.leaseLast
  return true
end

-- A new connection: its stream starts from nothing; the uplink waits for
-- this connection's commit (uplinkStep), and any merge hold from the dead
-- connection is marked stale so HubLocal.frame releases H2TMerge immediately.
function HubLocal.resetStream(st)
  if st.mode == "local" then st.uplinkHold = true end
  if st.merge then st.merge.stale = true end
  st.staged, st.stagedV, st.open, st.pendingCommit, st.stagedDigests = {}, 0, nil, nil, {}
end

-- Centralized Connection Epoch transition (called once per new connection in
-- Client initClient): invalidates every remote lease, merge hold, and orphaned
-- inflight uplink belonging to the previous dead connection epoch.
function HubLocal.onEpochChange(st, up, epoch)
  if type(st) == "table" then
    st.epoch = epoch or ((st.epoch or 0) + 1)
    -- Any remote Vow Altar lease held on the dead connection ended with it.
    st.lease = nil
    HubLocal.resetStream(st)
  end
  if type(up) == "table" and up.inflight then
    if type(st) == "table" and st.mode == "local" and up.inflight.owner == "talk" then
      -- Private dialogue TalkLocal.frame does not run in Crossroads local mode;
      -- dropping an orphaned talk inflight prevents it from blocking hubMerge.
      up.inflight, up.resendFrom = nil, nil
    elseif not up.resendFrom then
      up.resendFrom = up.acked or up.v
    end
  end
end

local function nack(st, v, why)
  st.nacks = st.nacks + 1
  st.error = why
  HubLocal.resetStream(st)
  send(st, Messages.hubNack(v))
end

-- The staged copy's digest (per-unit digests kept as units arrive).
local function stagedDigest(st)
  st.stagedDigests = st.stagedDigests or {}
  for name, text in pairs(st.staged) do
    if not st.stagedDigests[name] then st.stagedDigests[name] = Stream.hash(text) end
  end
  for name in pairs(st.stagedDigests) do if st.staged[name] == nil then st.stagedDigests[name] = nil end end
  return Stream.versionDigest(st.stagedDigests)
end

-- The staged copy as a retail-shaped state.
local function decode(st)
  local view = { GameState = {} }
  for name, text in pairs(st.staged) do
    local value, err = GraphCodec.decode(text)
    if type(value) ~= "table" then return nil, name .. ": " .. tostring(err) end
    if name == "R" or name == "R$" or name == "Rp" then
      view.CurrentRun = view.CurrentRun or {}
      for k, v in pairs(value.value) do view.CurrentRun[k] = v end
    elseif name:sub(1, 2) == "G." then view.GameState[name:sub(3)] = value.value end
  end
  if type(view.CurrentRun) ~= "table" then return nil, "no run" end
  return view
end

local function tryCommit(st)
  local commit = st.pendingCommit
  if not commit or st.stagedV < commit.v then return end
  st.pendingCommit = nil
  if st.stagedV ~= commit.v or stagedDigest(st) ~= commit.digest then
    return nack(st, commit.v, "commit " .. commit.v .. " does not match the staged version " .. st.stagedV)
  end
  local value, err = decode(st)
  if not value then return nack(st, commit.v, "commit " .. commit.v .. ": " .. tostring(err)) end
  st.commits = st.commits + 1
  -- serial: every commit is its own event (a reinstall may commit the same version again).
  st.ready = { id = commit.v, serial = st.commits, head = { kind = commit.kind, map = commit.map, current = commit.current,
    previous = commit.previous, part = commit.part, load = commit.load }, value = value }
  st.commitAt = st.now
end

-- A complete version: folded into the staged copy, checked by its digest.
local function fold(st, open)
  st.stagedDigests = st.stagedDigests or {}
  for _, name in ipairs(open.removed or {}) do st.staged[name], st.stagedDigests[name] = nil, nil end
  for name, parts in pairs(open.parts) do st.staged[name], st.stagedDigests[name] = table.concat(parts), nil end
  st.stagedV = open.v
  st.versions = st.versions + 1
  if stagedDigest(st) ~= open.digest then return nack(st, open.v, "version " .. open.v .. " digest") end
  tryCommit(st)
end

-- One stream message (client/connection.lua). Returns true when accepted,
-- false for a malformed message (the connection's protocol error).
function HubLocal.receive(st, msg, now)
  st.now = now
  if msg.t == "hubVersion" then
    if not Messages.validHubVersion(msg) then return false end
    st.open = { v = msg.v, units = msg.units, removed = msg.removed, digest = msg.digest, parts = {}, need = 0 }
    for name, n in pairs(msg.units) do st.open.parts[name] = {}; st.open.need = st.open.need + n end
    if st.open.need == 0 then local open = st.open; st.open = nil; fold(st, open) end
    return true
  elseif msg.t == "hubChunk" then
    if not Messages.validHubChunk(msg) then return false end
    local open = st.open
    if not open or open.v ~= msg.v or not open.parts[msg.unit] or open.units[msg.unit] ~= msg.n
      or open.parts[msg.unit][msg.i] ~= nil then
      st.errors, st.error = st.errors + 1, "stray chunk " .. msg.v .. ":" .. msg.unit .. ":" .. msg.i
      return true
    end
    open.parts[msg.unit][msg.i] = msg.part
    open.need = open.need - 1
    st.chunks, st.bytes = st.chunks + 1, st.bytes + #msg.part
    if open.need == 0 then st.open = nil; fold(st, open) end
    return true
  elseif msg.t == "hubCommit" then
    if not Messages.validHubCommit(msg) then return false end
    st.pendingCommit = msg
    tryCommit(st)
    return true
  end
  return false
end

-- The retail LoadMap of the local Crossroads (the gate's original under its
-- hook: in local mode the hook passes it anyway). g.thread runs it as the
-- engine runs a map change.
local function load(g, Gate, gateState, map)
  local fn = Gate.original and Gate.original(gateState, g, "LoadMap") or g.LoadMap
  g.thread(fn, { Name = map })
end

local DEATH_ANCHOR_KEYS = { "DeathBacking", "DeathBackground", "DeathFxBack", "DeathFxFront", "Transition" }

local function clearHubScreenArtifacts(g)
  if type(g) ~= "table" then return end
  if type(g.ScreenAnchors) == "table" then
    for _, key in ipairs(DEATH_ANCHOR_KEYS) do
      local id = g.ScreenAnchors[key]
      if type(id) == "number" and id > 0 then
        if type(g.IdExists) ~= "function" or g.IdExists({ Id = id }) == true then
          if type(g.DestroyTextBox) == "function" then pcall(g.DestroyTextBox, { Id = id }) end
          if type(g.Destroy) == "function" then pcall(g.Destroy, { Id = id }) end
        end
      end
      g.ScreenAnchors[key] = nil
    end
  end
  if type(g.GetIds) == "function" and type(g.SetAlpha) == "function" then
    local okD, dimmerIds = pcall(g.GetIds, { Name = "TentIntroDimmer_01" })
    if okD and type(dimmerIds) == "table" and #dimmerIds > 0 then
      pcall(g.SetAlpha, { Ids = dimmerIds, Fraction = 0, Duration = 0 })
    end
  end
end

-- Installs the ready state (see the header).
function HubLocal.install(st, g, Gate, gateState, up)
  clearHubScreenArtifacts(g)
  local ready = st.ready
  local head, value = ready.head, ready.value
  -- A resume (a reconnect, a later load of the hub) keeps this seat's own
  -- changes the authority has not acknowledged (its play while offline): they
  -- go on top of the installed state and up next, like a reinstall's rebase.
  -- An entry starts fresh (the night's state is the authority's).
  local pending, pendingWorld
  if head.kind == "resume" and st.uplinkBase and type(g.GameState) == "table" then
    pending = SeatState.diff(st.uplinkBase, SeatState.extract(g.GameState, g.CurrentRun))
    if st.worldBase then pendingWorld = WorldMerge.ops(st.worldBase, WorldMerge.snapshot(g.GameState, g.CurrentRun)) end
  end
  Gate.setMode(gateState, g, "local")
  -- D089: entering a non-flashback Crossroads clears SessionState.InFlashback
  -- (each guest ran SetupFlashback01 locally; the authority ran ConcludeFlashback's
  -- data step and committed Hub_Main) and restores UI / grading / music.
  if type(g.SessionState) == "table" and g.SessionState.InFlashback and not tostring(head.map or ""):match("^Flashback_") then
    g.SessionState.InFlashback = false
    if type(g.ShowCombatUI) == "function" then pcall(g.ShowCombatUI, "Flashback") end
    if type(g.AdjustColorGrading) == "function" then pcall(g.AdjustColorGrading, { Name = "Off", Duration = 0 }) end
    if type(g.StopSound) == "function" and type(g.AudioState) == "table" and g.AudioState.SecretMusicId then
      pcall(g.StopSound, { Id = g.AudioState.SecretMusicId, Duration = 0 })
      g.AudioState.SecretMusicId, g.AudioState.SecretMusicName = nil, nil
    end
  end
  -- Any open sync-point hold ends when loading a newly committed hub map.
  if st.merge and st.merge.held and type(g.RemoveInputBlock) == "function" then pcall(g.RemoveInputBlock, HOLD) end
  st.merge = nil
  if st.puppets then
    pcall(Puppet.ownMarker, st.puppets, g, nil, nil)
    pcall(Puppet.clear, st.puppets, g)
    st.puppets = nil
  end
  st.peerMotion = nil
  st.posKey, st.lastLocalMap, st.lastLocalX, st.lastLocalY, st.lastLocalAt = nil, nil, nil, nil, nil
  g.GameState, g.CurrentRun = value.GameState, value.CurrentRun
  -- The authority's copy of this seat's partition: the uplink diffs against it (H4).
  st.uplinkBase, st.uplinkSent = SeatState.extract(value.GameState, value.CurrentRun), nil
  st.worldBase, st.worldSent = WorldMerge.snapshot(value.GameState, value.CurrentRun), nil
  if (head.kind == "entry" or head.kind == "resume") and up and up.inflight and up.inflight.owner == "hub" then
    -- An entry starts fresh; a resume already rebased all unacknowledged local
    -- changes onto the installed state above. Any hub uplink still inflight
    -- from a dropped connection would never be acked and would deadlock hubMerge.
    up.inflight, up.resendFrom = nil, nil
  end
  for _, op in ipairs(pending or {}) do applyLive(g, op) end
  for _, op in ipairs(pendingWorld or {}) do WorldMerge.apply(g, op) end
  st.rebased = (st.rebased or 0) + #(pending or {}) + #(pendingWorld or {})
  st.uplinkHold = nil
  local hubs = type(g.HubRoomData) == "table" and g.HubRoomData or {}
  -- After a death the session has no hub room (StartDeathLoop runs);
  -- a resume enters as after a hub door (DeathAreaRoomTransition).
  g.CurrentHubRoom, g.PreviousDeathAreaRoom = hubs[head.current], hubs[head.previous]
  load(g, Gate, gateState, head.map)
  st.mode, st.installedId, st.installedSerial, st.map, st.kind = "local", ready.id, ready.serial, head.map, head.kind
  st.installs = st.installs + 1
  if head.kind == "entry" then st.entryInstalls, st.lastEntryMap = (st.entryInstalls or 0) + 1, head.map end
  send(st, Messages.hubAck(ready.id))
end

-- Back to puppet mode (gate default deny). The seat's last local changes go
-- up first (one version, when none is in flight; its receipt comes as usual).
function HubLocal.leave(st, g, Gate, gateState, up)
  if up then pcall(uplinkStep, st, up, g) end
  st.uplinkBase, st.worldBase, st.uplinkHold = nil, nil, nil
  if st.puppets then
    pcall(Puppet.ownMarker, st.puppets, g, nil, nil)
    pcall(Puppet.clear, st.puppets, g)
    st.puppets = nil
  end
  st.peerMotion = nil
  st.posKey, st.lastLocalMap, st.lastLocalX, st.lastLocalY, st.lastLocalAt = nil, nil, nil, nil, nil
  if type(g.SessionState) == "table" and g.SessionState.InFlashback then
    g.SessionState.InFlashback = false
    if type(g.ShowCombatUI) == "function" then pcall(g.ShowCombatUI, "Flashback") end
  end
  -- Kill leftover non-persistent retail Hub coroutines (e.g. StartDeathLoopPresentation,
  -- ShrineReturnPresentationEnd) before clearing CurrentHubRoom so none wake up
  -- on the outgoing Hub map and crash dereferencing CurrentHubRoom.
  local function keepThread(entry)
    if type(entry) ~= "table" then return false end
    if entry.Persist then return true end
    local tag = entry.tag or entry.Tag
    return type(tag) == "string" and tag:sub(1, 3) == "H2T"
  end
  for _, list in ipairs({ g._threads, g._workingThreads }) do
    if type(list) == "table" then
      for i = #list, 1, -1 do
        if not keepThread(list[i]) then table.remove(list, i) end
      end
    end
  end
  if type(g._eventListeners) == "table" then
    for ev, listeners in pairs(g._eventListeners) do
      if type(listeners) == "table" then
        local kept = {}
        for _, l in pairs(listeners) do
          if keepThread(l) then kept[#kept + 1] = l end
        end
        g._eventListeners[ev] = #kept > 0 and kept or nil
      end
    end
  end
  -- Clear any residual tent dimmer, death backdrop, color grading, or fade
  -- from an interrupted StartDeathLoopPresentation / DeathPresentation.
  -- D136 S3: atomic Duration = 0 visual reset (no 0.1s fade masking mode switch).
  clearHubScreenArtifacts(g)
  if type(g.AdjustColorGrading) == "function" then pcall(g.AdjustColorGrading, { Name = "Off", Duration = 0 }) end
  if type(g.AdjustFullscreenBloom) == "function" then pcall(g.AdjustFullscreenBloom, { Name = "Off", Duration = 0 }) end
  if type(g.FadeIn) == "function" then pcall(g.FadeIn, { Duration = 0 }) end
  -- D096: leaving Crossroads local mode clears CurrentHubRoom/PreviousDeathAreaRoom
  -- (retail StartOver clears both in DeathLoopLogic.lua:570-571; guests skip StartOver).
  -- Also replace CurrentRun.CurrentRoom with the outgoing hub map name: HubLocal.install
  -- copied the authority's previous-night CurrentRun (whose CurrentRoom.Name was the
  -- previous night's ending dungeon room, e.g. I_PostBoss01). Leaving that stale name
  -- would trick View.update into thinking the guest is already on that dungeon map when
  -- the next run enters the same room name, skipping Gate.follow and trapping the guest
  -- on the outgoing Hub_Main map.
  local leftMap = (type(g.CurrentHubRoom) == "table" and g.CurrentHubRoom.Name) or st.map or "Hub_Main"
  if type(g.CurrentRun) == "table" then
    g.CurrentRun.CurrentRoom = { Name = leftMap, H2TLeftHub = true }
  end
  g.CurrentHubRoom, g.PreviousDeathAreaRoom = nil, nil
  Gate.setMode(gateState, g, "view")
  st.mode, st.installedId, st.installedSerial = "view", nil, nil
  st.leaves = st.leaves + 1
end

-- Once per frame before the view update. Returns true while the guest is in
-- local mode, and while the newest snap2 marks the room local but its commit
-- has not been installed yet (waiting: the guest holds its current view; it
-- never follows a hub map as a puppet room). Then the view neither follows
-- nor aligns and the own seat does not reconcile.
function HubLocal.frame(st, view, g, Gate, gateState)
  st.gate = gateState
  view.uplink = view.uplink or SeatUplink.new()
  local up = view.uplink
  local newest = view.snaps[#view.snaps]
  local localRoom = newest and newest.room and newest.room.mode == "local"
  local fresh = st.ready and st.ready.serial ~= st.installedSerial
  -- A commit of another map load (one of the Crossroads left before a night,
  -- still ready or arriving late): never installed; this load's commit comes.
  local roomLoad = localRoom and newest.room.ld or nil
  if fresh and roomLoad ~= nil and st.ready.head.load ~= nil and st.ready.head.load ~= roomLoad and st.ready.head.kind ~= "mirror" then
    st.staleCommits, st.lastStale = (st.staleCommits or 0) + 1, ("%s:load%s/room%s"):format(st.ready.head.kind, tostring(st.ready.head.load), tostring(roomLoad))
    st.ready = nil
    fresh = false
  end
  local kind = st.ready and st.ready.head.kind
  if kind == "mirror" and st.ready.serial ~= st.mirrorSerial and st.mode ~= "local" then
    local ok, err = pcall(HubLocal.mirror, st, g)
    if not ok then st.errors, st.error = st.errors + 1, "mirror: " .. tostring(err); st.mirrorSerial = st.ready.serial end
    fresh = false
  elseif kind == "mirror" then
    fresh = false -- a mirror is never a local-mode install
  end
  if localRoom and st.mode == "local" and fresh and kind == "reinstall" then
    local ok, err = pcall(HubLocal.reinstall, st, g)
    if not ok then st.errors, st.error = st.errors + 1, "reinstall: " .. tostring(err) end
  elseif localRoom and fresh and gateState and gateState.installed
    and not gateState.following then
    local ok, err = pcall(HubLocal.install, st, g, Gate, gateState, up)
    if not ok then st.errors, st.error = st.errors + 1, "install: " .. tostring(err) end
    st.checkDue = true
  elseif newest and not localRoom and st.mode == "local" then
    if view and view.cutscenePlay then pcall(CutscenePlay.cancel, view.cutscenePlay, g, "room_change") end
    local ok, err = pcall(HubLocal.leave, st, g, Gate, gateState, up)
    if not ok then st.errors, st.error = st.errors + 1, "leave: " .. tostring(err) end
  end
  if st.mode == "local" then
    if st.merge and st.merge.stale then
      if st.merge.held and type(g.RemoveInputBlock) == "function" then pcall(g.RemoveInputBlock, HOLD) end
      st.merge = nil
    end
    if not st.present and view and view.present then st.present = view.present end
    if not st.seat and view and view.seat then st.seat = view.seat end
    local seat = st.seat or (view and view.seat)
    local ownName = newest and type(newest.names) == "table" and seat and type(newest.names[seat]) == "string" and newest.names[seat] or nil
    if not st.uplinkHold then
      local ok, err = pcall(HubLocal.presence, st, g, nil, ownName)
      if not ok then st.errors, st.error = st.errors + 1, "presence: " .. tostring(err) end
    end
    if st.merge then mergeStep(st, up, g) end
  elseif st.merge and st.merge.held then
    -- Left local mode (a sync point): the hold ends with it.
    if type(g.RemoveInputBlock) == "function" then pcall(g.RemoveInputBlock, HOLD) end
    st.merge = nil
  end
  if st.mode == "local" and newest and type(newest.tick) == "number" then
    local every = type(config) == "table" and tonumber(config.hubCheckTicks)
      or resolveVisualParam(st, "hubCheckTicksDefault", HubLocal.CHECK_TICKS)
    local slot = math.floor(newest.tick / every)
    if st.checkDue or (st.checkSlot and slot ~= st.checkSlot) then
      -- At each check slot the seat's changes go up first; the check waits
      -- for their receipt (polled each frame, D079: a receipt, not a time).
      local okUp, ready = pcall(uplinkStep, st, up, g)
      if not okUp then st.errors, st.error = st.errors + 1, "uplink: " .. tostring(ready); ready = true end
      if ready then
        st.checkDue = nil
        local ok, err = pcall(HubLocal.check, st, g, newest.tick)
        if not ok then st.errors, st.error = st.errors + 1, "check: " .. tostring(err) end
      else
        st.checkDue = true
      end
    end
    st.checkSlot = slot
  end
  if localRoom and st.mode ~= "local" then
    st.waitingSince = st.waitingSince or (newest and newest.tick)
    st.waits = (st.waits or 0) + 1
    return true
  end
  st.waitingSince = nil
  return st.mode == "local"
end

-- The presence relay (H3; D073 display data): this seat's local hero
-- position goes up at most every PRESENCE_SECONDS when it changed; the other
-- seats on this seat's map are drawn as hero puppets with their name labels.
-- D100 / D136 S7 & M10: pure unidirectional visual projection (Visual = f(State))
-- driven exclusively by Config.SCHEMA parameters; never mutates gameplay state.
HubLocal.PRESENCE_SECONDS = schemaDefault("hubPeerPresenceSec", 0.05)
HubLocal.TELEPORT_JUMP = schemaDefault("hubPeerTeleportJumpPx", 220)
HubLocal.MOVE_EPS = schemaDefault("hubPeerMoveEpsPx", 2.0)
HubLocal.CONVERGE_EPS_SQ = schemaDefault("hubPeerConvergeEpsPx", 0.25)
HubLocal.INTERP_ALPHA_CAP = schemaDefault("hubPeerInterpAlphaCap", 0.99)
HubLocal.STOP_GRACE = schemaDefault("hubPeerStopGraceSec", 0.15)
HubLocal.MOVE_CLIP = "MelinoeRun"
HubLocal.IDLE_CLIP = "MelinoeIdle"
local function clock() return os.clock() end

local function lerpAngleDeg(a, b, t)
  if type(a) ~= "number" then return b end
  if type(b) ~= "number" then return a end
  local delta = (b - a + 180) % 360 - 180
  return (a + delta * t) % 360
end

-- Per-frame hub peer smoothing rate (1/s) for 20Hz hubPos -> 60/120Hz smooth rendering.
HubLocal.INTERP_RATE = schemaDefault("hubPeerInterpRate", 18.0)
-- Fallback non-native hero puppet attack clip display timeout before returning to idle.
HubLocal.ACT_CLIP_TIMEOUT = schemaDefault("hubPeerActClipTimeoutSec", 0.35)

local function validClipName(v)
  return type(v) == "string" and v ~= "" and v ~= "null" and v:match("^[%w_]+$") and v or nil
end

-- Detects local weapon fires from stock CurrentRun.WeaponsFiredRecord deltas.
-- Snapshots existing counts on map entry so historical fires are never replayed.
local function detectLocalWeaponFire(st, g, map)
  local rec = type(g) == "table" and type(g.CurrentRun) == "table" and type(g.CurrentRun.WeaponsFiredRecord) == "table"
    and g.CurrentRun.WeaponsFiredRecord or nil
  if not rec then return nil, nil end
  if st.lastFiredMap ~= map or type(st.lastFiredRecord) ~= "table" then
    local snap = {}
    for w, n in pairs(rec) do
      if type(w) == "string" and type(n) == "number" then snap[w] = n end
    end
    st.lastFiredMap = map
    st.lastFiredRecord = snap
    return st.localActWpn, st.localActSeq
  end
  local fired = {}
  for w, n in pairs(rec) do
    if type(w) == "string" and type(n) == "number" then
      local prev = st.lastFiredRecord[w] or 0
      if n > prev and Messages.validResourceName(w) then
        fired[#fired + 1] = w
      end
      st.lastFiredRecord[w] = n
    end
  end
  if #fired > 0 then
    table.sort(fired, function(a, b)
      local ab = (a == "WeaponBlink") and 1 or 0
      local bb = (b == "WeaponBlink") and 1 or 0
      if ab ~= bb then return ab < bb end
      return a < b
    end)
    st.localActSeq = (st.localActSeq or 0) + 1
    st.localActWpn = fired[1]
    st.nextPos = 0
  end
  return st.localActWpn, st.localActSeq
end

local function resolveHeroActClip(st, g, weaponName)
  if type(weaponName) ~= "string" or weaponName == "" then return nil end
  st.present = st.present or Present.new()
  local d = Present.unit(st.present, g, "hero", "_PlayerUnit")
  local clip = Present.actClip(st.present, g, d, { w = weaponName, ph = "fire" })
    or Present.actClip(st.present, g, d, { w = weaponName, ph = "charge" })
  if clip then return clip end
  local wd = type(g) == "table" and type(g.WeaponData) == "table" and g.WeaponData[weaponName] or nil
  if type(wd) == "table" then
    return validClipName(wd.FireGraphic) or validClipName(wd.ChargeStartAnimation)
  end
  return nil
end

function HubLocal.markTeleport(st)
  if type(st) ~= "table" then return nil end
  st.localTp = (st.localTp or 0) + 1
  st.tpMarked = true
  st.nextPos = 0
  return st.localTp
end

local function resolveOwnName(st, ownNameOverride)
  if type(ownNameOverride) == "string" and ownNameOverride ~= "" then
    st.ownName = ownNameOverride
    return ownNameOverride
  end
  if st.seat ~= nil then
    for _, peer in ipairs(st.peers or {}) do
      if peer.s == st.seat and type(peer.name) == "string" and peer.name ~= "" then
        st.ownName = peer.name
        return peer.name
      end
    end
  end
  if type(st.ownName) == "string" and st.ownName ~= "" then return st.ownName end
  if st.seat ~= nil then return "Seat" .. tostring(st.seat) end
  return nil
end

local function localHeroWeapon(g, hero)
  if type(hero) ~= "table" then return nil end
  local primary = type(g) == "table" and type(g.WeaponSets) == "table" and g.WeaponSets.HeroPrimaryWeapons
  local wpn = primary and SeatConfig.primaryWeapon(hero, primary) or nil
  if not wpn and type(hero.Weapons) == "table" then
    local candidates = {}
    for name, equipped in pairs(hero.Weapons) do
      if equipped and Messages.validResourceName(name) and name:match("^Weapon") and name ~= "WeaponBlink" and name ~= "WeaponCast" then
        candidates[#candidates + 1] = name
      end
    end
    table.sort(candidates)
    wpn = candidates[1]
  end
  if wpn and Messages.validResourceName(wpn) then return wpn end
  return nil
end

function HubLocal.presence(st, g, nowOverride, ownNameOverride)
  local now = type(nowOverride) == "number" and nowOverride or clock()
  local hub, hero = g.CurrentHubRoom, g.CurrentRun and g.CurrentRun.Hero
  local map = type(hub) == "table" and hub.Name or nil
  local presenceSec = resolveVisualParam(st, "hubPeerPresenceSec", HubLocal.PRESENCE_SECONDS)
  local teleportJump = resolveVisualParam(st, "hubPeerTeleportJumpPx", HubLocal.TELEPORT_JUMP)
  local teleportMaxSpeed = resolveVisualParam(st, "viewTeleportMaxSpeedPx", 2200)
  local teleportMinSpan = resolveVisualParam(st, "viewTeleportMinSpanSec", 0.10)
  local moveEps = resolveVisualParam(st, "hubPeerMoveEpsPx", HubLocal.MOVE_EPS)
  local convergeEpsSq = resolveVisualParam(st, "hubPeerConvergeEpsPx", HubLocal.CONVERGE_EPS_SQ)
  local alphaCap = resolveVisualParam(st, "hubPeerInterpAlphaCap", HubLocal.INTERP_ALPHA_CAP)
  if map and hero and hero.ObjectId and type(g.GetLocation) == "function" then
    -- Deterministic local Crossroads multi-seat spawn separation: when each client
    -- loads a local hub map independently, retail places every seat at the identical
    -- HeroStartPoint/HeroEndPoint. Disperse seats >= 2 onto an unblocked connected
    -- NavScatter cell once per installed hub map before local input moves the hero.
    local seatNum = tonumber(st.seat)
    if seatNum and seatNum >= 2 and st.installedSerial ~= nil
      and st.spawnScatteredMap ~= (tostring(st.installedSerial) .. ":" .. tostring(map))
      and type(g.Teleport) == "function" and type(g.IsLocationBlocked) == "function"
      and (type(g.IsInputAllowed) ~= "function" or g.IsInputAllowed({}) == true) then
      local pt0 = g.GetLocation({ Id = hero.ObjectId })
      local hx0, hy0 = pt0 and (pt0.X or pt0.x), pt0 and (pt0.Y or pt0.y)
      if type(hx0) == "number" and type(hy0) == "number" then
        st.spawnScatteredMap = tostring(st.installedSerial) .. ":" .. tostring(map)
        local autoDoors = {}
        for oid, obj in pairs(g.MapState and g.MapState.ActiveObstacles or {}) do
          if type(obj) == "table" and obj.AutoActivate == true and obj.OnUsedFunctionName == "DeathAreaSwitchRoom" then
            local id = obj.ObjectId or (type(oid) == "number" and oid or nil)
            local dp = id and g.GetLocation({ Id = id }) or nil
            local dx0 = (dp and (dp.X or dp.x)) or obj.LocationX or obj.X
            local dy0 = (dp and (dp.Y or dp.y)) or obj.LocationY or obj.Y
            if type(dx0) == "number" and type(dy0) == "number" then
              local d0 = math.sqrt((hx0 - dx0) * (hx0 - dx0) + (hy0 - dy0) * (hy0 - dy0))
              local baseRad = (type(obj.InteractDistance) == "number" and obj.InteractDistance or 250) + 45
              local safeRad = math.max(0, math.min(baseRad, d0 - 8))
              if safeRad > 0 then
                autoDoors[#autoDoors + 1] = { x = dx0, y = dy0, r2 = safeRad * safeRad }
              end
            end
          end
        end
        local domain = NavScatter.buildLocalDomain(hx0, hy0, function(px, py)
          for i = 1, #autoDoors do
            local z = autoDoors[i]
            local adx, ady = px - z.x, py - z.y
            if adx * adx + ady * ady <= z.r2 then return true end
          end
          local okBlk, blk = pcall(g.IsLocationBlocked, {
            Id = hero.ObjectId,
            OffsetX = px - hx0,
            OffsetY = py - hy0,
            CheckUnits = false,
          })
          return okBlk and blk == true
        end, { cellSize = 48, maxRadius = 240, maxCells = 140 })
        local actors = {
          { id = 1, seat = 1, x = hx0, y = hy0, fixed = true },
        }
        for s = 2, seatNum do
          actors[#actors + 1] = { id = s, seat = s, x = hx0, y = hy0, fixed = false }
        end
        local solved = NavScatter.solveScatter(domain, actors, {
          anchorX = hx0,
          anchorY = hy0,
          minSep = 120,
          maxRadius = 210,
          desiredAngle = 315,
          coneAngleDeg = 150,
        })
        local myRes = solved and solved[#actors]
        if myRes and not myRes.blocked and type(myRes.x) == "number" and type(myRes.y) == "number" then
          local tx, ty = math.floor(myRes.x + 0.5), math.floor(myRes.y + 0.5)
          if ((tx - hx0) ^ 2 + (ty - hy0) ^ 2) >= (32 ^ 2) then
            pcall(g.Teleport, { Id = hero.ObjectId, OffsetX = tx, OffsetY = ty })
            HubLocal.markTeleport(st)
          end
        end
      end
    end
    local actWpn, actSeq = detectLocalWeaponFire(st, g, map)
    if now >= (st.nextPos or 0) then
      local point = g.GetLocation({ Id = hero.ObjectId })
      local x, y = point and (point.X or point.x), point and (point.Y or point.y)
      local a = type(g.GetAngle) == "function" and g.GetAngle({ Id = hero.ObjectId }) or 0
      if type(x) == "number" and type(y) == "number" then
        if st.tpMarked then
          st.tpMarked = nil
        elseif st.lastLocalMap == map and type(st.lastLocalX) == "number" and type(st.lastLocalY) == "number" then
          local dx, dy = x - st.lastLocalX, y - st.lastLocalY
          local dtLocal = type(st.lastLocalAt) == "number" and math.max(0, now - st.lastLocalAt) or 0
          local localJump = dtLocal > teleportMinSpan and math.max(teleportJump, dtLocal * teleportMaxSpeed) or teleportJump
          if dx * dx + dy * dy > localJump * localJump then
            st.localTp = (st.localTp or 0) + 1
          end
        end
        st.lastLocalMap, st.lastLocalX, st.lastLocalY, st.lastLocalAt = map, x, y, now
        local busy = g.PlayingTextLines == true and "talk" or nil
        local tp = st.localTp
        local wpn = localHeroWeapon(g, hero)
        local key = ("%s:%.1f:%.1f:%.1f:%s:%s:%s:%s:%s"):format(
          map, x, y, a, tostring(busy), tostring(tp), tostring(wpn), tostring(actWpn), tostring(actSeq))
        if key ~= st.posKey then
          st.posKey, st.nextPos = key, now + presenceSec
          st.posSent = (st.posSent or 0) + 1
          send(st, Messages.hubPos(map, x, y, a, busy, tp, wpn, actWpn, actSeq))
        end
      end
    end
  end
  -- Peers on this map.
  st.puppets = st.puppets or Puppet.new()
  if st.gate then st.puppets.gate = st.gate end
  local puppets = st.puppets
  if Puppet.room(puppets, g, 1) then
    st.peerMotion = {}
  end
  if type(g.IdExists) == "function" then
    local ownName = resolveOwnName(st, ownNameOverride)
    if hero and hero.ObjectId and ownName then
      puppets.ownHero = hero.ObjectId
      Puppet.ownMarker(puppets, g, hero.ObjectId, ownName)
    else
      Puppet.ownMarker(puppets, g, nil, nil)
    end
  end
  st.peerMotion = st.peerMotion or {}
  local seenPeers = {}
  st.drawn = 0
  local jumpSq = teleportJump * teleportJump
  local moveSq = moveEps * moveEps
  local stopGrace = resolveVisualParam(st, "hubPeerStopGraceSec", HubLocal.STOP_GRACE)
  local interpRate = resolveVisualParam(st, "hubPeerInterpRate", HubLocal.INTERP_RATE)
  local actClipTimeout = resolveVisualParam(st, "hubPeerActClipTimeoutSec", HubLocal.ACT_CLIP_TIMEOUT)
  for _, peer in ipairs(st.peers or {}) do
    if peer.s ~= st.seat and peer.map == map then
      local key = "peer:" .. peer.s
      local p = Puppet.ensure(puppets, g, { k = key, c = "hero", x = peer.x, y = peer.y, a = peer.a }, hero and hero.ObjectId)
      if p then
        seenPeers[key] = true
        local peerTp = type(peer.tp) == "number" and peer.tp or 0
        local peerAseq = type(peer.aseq) == "number" and peer.aseq or 0
        local m = st.peerMotion[key]
        if not m or (p.id and m.puppetId ~= p.id) then
          m = {
            puppetId = p.id,
            x = peer.x, y = peer.y, a = peer.a,
            rx = peer.x, ry = peer.y, ra = peer.a,
            at = now, sampleAt = now, samplePeriod = presenceSec,
            tp = peerTp, aseq = peerAseq, actUntil = nil,
            moving = false, lastMoveAt = nil,
          }
          st.peerMotion[key] = m
          Puppet.place(puppets, g, p, peer.x, peer.y, peer.a, true)
          Puppet.anim(puppets, g, p, HubLocal.IDLE_CLIP)
        else
          local dtFrame = math.max(0, math.min(0.25, now - (m.at or now)))
          local dtSample = math.max(0, now - (m.sampleAt or m.at or now))
          local peerJump = dtSample > teleportMinSpan and math.max(teleportJump, dtSample * teleportMaxSpeed) or teleportJump
          local dx, dy = peer.x - m.x, peer.y - m.y
          local distSq = dx * dx + dy * dy
          local teleported = (peerTp ~= m.tp) or (distSq > peerJump * peerJump)
          local attackTriggered = peerAseq > (m.aseq or 0) and type(peer.act) == "string"
          if peerAseq > (m.aseq or 0) then m.aseq = peerAseq end
          if teleported then
            TeleportAction.playStartFx(g, m.x, m.y)
            Puppet.place(puppets, g, p, peer.x, peer.y, peer.a, true)
            if p.id then TeleportAction.playEndFx(g, p.id) end
            m.x, m.y, m.a = peer.x, peer.y, peer.a
            m.rx, m.ry, m.ra = peer.x, peer.y, peer.a
            m.at, m.sampleAt, m.tp = now, now, peerTp
            m.moving, m.lastMoveAt, m.actUntil = false, nil, nil
            Puppet.anim(puppets, g, p, HubLocal.IDLE_CLIP)
            st.peerTeleports = (st.peerTeleports or 0) + 1
          else
            if distSq > moveSq then
              if dtSample > 0 and dtSample <= 0.60 then
                local clampedSample = math.max(presenceSec, math.min(0.55, dtSample))
                if m.lastMoveAt then
                  m.samplePeriod = (m.samplePeriod or presenceSec) * 0.5 + clampedSample * 0.5
                else
                  m.samplePeriod = clampedSample
                end
              end
              m.x, m.y, m.a, m.lastMoveAt, m.sampleAt = peer.x, peer.y, peer.a, now, now
              m.actUntil = nil
              if not m.moving then
                m.moving = true
                st.peerRuns = (st.peerRuns or 0) + 1
              end
              Puppet.anim(puppets, g, p, HubLocal.MOVE_CLIP)
            else
              m.x, m.y, m.a = peer.x, peer.y, peer.a
              local effectiveStopGrace = math.max(stopGrace, math.min(0.65, (m.samplePeriod or presenceSec) * 1.6))
              if m.moving and m.lastMoveAt and (now - m.lastMoveAt) >= effectiveStopGrace then
                m.moving = false
                m.samplePeriod = presenceSec
                st.peerIdles = (st.peerIdles or 0) + 1
                if not (m.actUntil and now < m.actUntil) then
                  Puppet.anim(puppets, g, p, HubLocal.IDLE_CLIP)
                end
              elseif not m.moving and m.actUntil and now >= m.actUntil then
                m.actUntil = nil
                Puppet.anim(puppets, g, p, HubLocal.IDLE_CLIP)
              end
            end
            -- Smoothly interpolate incoming hubPos samples across high-FPS render frames
            -- (scaling interpRate when an unfocused peer window emits lower-rate samples).
            local sp = m.samplePeriod or presenceSec
            local effRate = (m.moving and sp > 0.10) and math.max(6.0, math.min(interpRate, 2.4 / sp)) or interpRate
            local alpha = dtFrame > 0 and (1 - math.exp(-effRate * dtFrame)) or 1
            local rdx, rdy = m.x - (m.rx or m.x), m.y - (m.ry or m.y)
            if (rdx * rdx + rdy * rdy) <= convergeEpsSq or alpha >= alphaCap then
              m.rx, m.ry, m.ra = m.x, m.y, m.a
            else
              m.rx = (m.rx or m.x) + rdx * alpha
              m.ry = (m.ry or m.y) + rdy * alpha
              m.ra = lerpAngleDeg(m.ra, m.a, alpha)
            end
            m.at = now
            Puppet.place(puppets, g, p, m.rx, m.ry, m.ra, false)
            if attackTriggered then
              local clip = resolveHeroActClip(st, g, peer.act)
              if clip and p.id then
                p.clip = nil
                if Puppet.anim(puppets, g, p, clip) then
                  st.peerAttacks = (st.peerAttacks or 0) + 1
                  m.actUntil = now + actClipTimeout
                end
              end
            end
          end
        end
        Puppet.label(puppets, g, p, peer.name)
        st.drawn = st.drawn + 1
      end
    end
  end
  for key in pairs(st.peerMotion) do
    if not seenPeers[key] then st.peerMotion[key] = nil end
  end
  Puppet.sweep(puppets, g)
end

function HubLocal.lines(st, g, out)
  local hub = g and g.CurrentHubRoom
  -- entries: installs of an entry commit (a night's end into the Crossroads); flashback: the
  -- session's SessionState.InFlashback (retail SetupFlashback01; cleared at the flashback's end).
  out[#out + 1] = ("hubLocal mode=%s installed=%s map=%s kind=%s localHub=%s installs=%d entries=%d lastEntry=%s flashback=%s leaves=%d waitingSince=%s waits=%d errors=%d error=%s"):format(
    st.mode, tostring(st.installedId or "none"), tostring(st.map or "none"), tostring(st.kind or "none"),
    type(hub) == "table" and tostring(hub.Name) or "none", st.installs, st.entryInstalls or 0, tostring(st.lastEntryMap or "none"),
    tostring(g and type(g.SessionState) == "table" and g.SessionState.InFlashback == true), st.leaves, tostring(st.waitingSince or "none"),
    st.waits or 0, st.errors,
    st.error and tostring(st.error):gsub("%s", "_"):sub(1, 160) or "none")
  out[#out + 1] = ("hubStream v=%d committed=%s chunks=%d bytes=%d versions=%d commits=%d open=%s nacks=%d stale=%d lastStale=%s"):format(
    st.stagedV, tostring(st.ready and st.ready.id or "none"), st.chunks, st.bytes, st.versions, st.commits,
    st.open and (st.open.v .. ":" .. st.open.need) or "none", st.nacks, st.staleCommits or 0, tostring(st.lastStale or "none"))
  out[#out + 1] = ("hubCheck checks=%d reinstalls=%d lastTick=%s"):format(st.checks, st.reinstalls, tostring(st.lastCheck or "none"))
  out[#out + 1] = ("hubMirror mirrors=%d id=%s"):format(st.mirrors or 0, tostring(st.mirrorId or "none"))
  local c = st.claims or { sent = 0, ok = 0, denied = 0 }
  local installed = c.waitV == nil or (st.installedId ~= nil and st.installedId >= c.waitV)
  out[#out + 1] = ("hubClaim sent=%d ok=%d denied=%d refreshed=%d installed=%s last=%s lease=%s leaseLast=%s leaseSkips=%d"):format(c.sent,
    c.ok, c.denied, st.refreshed or 0, tostring(installed), tostring(c.last or "none"), tostring(st.lease or "none"),
    tostring(st.leaseLast or "none"), st.leaseSkips or 0)
  out[#out + 1] = ("hubMerge merges=%d last=%s open=%s held=%s mergeOps=%d"):format(st.merges or 0, tostring(st.lastMerge or "none"),
    st.merge and (st.merge.id .. ":" .. st.merge.state) or "none", st.mergeHeld and ("%.2f"):format(st.mergeHeld) or "none", st.mergeOps or 0)
  out[#out + 1] = ("hubUplink uploads=%d ops=%d inflight=%s rebased=%d last=%s"):format(st.uploads or 0, st.uploadOps or 0,
    tostring(st.uplinkSent ~= nil), st.rebased or 0, tostring(st.lastUpload or "none"))
  local peers = {}
  for _, peer in ipairs(st.peers or {}) do
    peers[#peers + 1] = ("%d:%s:%d,%d%s"):format(peer.s, peer.map, math.floor(peer.x), math.floor(peer.y), peer.busy and (":" .. peer.busy) or "")
  end
  local drawn = {}
  for key, p in pairs(st.puppets and st.puppets.byKey or {}) do
    local x, y = Puppet.location(g, p)
    drawn[#drawn + 1] = ("%s:%s:%s,%s"):format(key, tostring(p.id), x and math.floor(x) or "none", y and math.floor(y) or "none")
  end
  table.sort(drawn)
  out[#out + 1] = ("hubPeers sent=%d peers=%s drawn=%d puppets=%s ownArrow=%s"):format(st.posSent or 0,
    #peers > 0 and table.concat(peers, ",") or "none", st.drawn or 0, #drawn > 0 and table.concat(drawn, ",") or "none",
    tostring(st.puppets and st.puppets.own and st.puppets.own.id or "none"))
  local clips = {}
  local nativeActive = 0
  for key, p in pairs(st.puppets and st.puppets.byKey or {}) do
    local tag = p.nativeHero and ("native:slot=" .. tostring(p.nativeSlot) .. ":ready=" .. tostring(p.nativeReady == true) .. ":driving=" .. tostring(p.driving == true) .. ":status=" .. tostring(p.nativeStatus or "none"):gsub("%s", "_")) or tostring(p.clip or "none")
    clips[#clips + 1] = ("%s:%s"):format(key, tag)
    if p.nativeHero and not p.pending then nativeActive = nativeActive + 1 end
  end
  table.sort(clips)
  local skippedHeroTriggers = st.gate and st.gate.nativeHeroTriggersSkipped or 0
  local lastAuto = st.gate and st.gate.lastAutoActivate or "none"
  out[#out + 1] = ("hubMotion runs=%d idles=%d teleports=%d clips=%s nativeActive=%d nativeSpawned=%d nativeSubmits=%d skippedTriggers=%d lastAuto=%s attacks=%d"):format(
    st.peerRuns or 0, st.peerIdles or 0, st.peerTeleports or 0,
    #clips > 0 and table.concat(clips, ",") or "none",
    nativeActive, st.puppets and st.puppets.nativeHeroesSpawned or 0, st.puppets and st.puppets.nativeHeroSubmits or 0,
    skippedHeroTriggers, tostring(lastAuto), st.peerAttacks or 0)
end

return HubLocal
