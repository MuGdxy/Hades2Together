-- Continuous streaming of a seat's state with commit markers (D074, D076,
-- docs/research/hub-local.md §3.2, docs/research/netflow.md). Pure: no game, no socket.
--
-- The authority keeps, per seat connection, the units it streamed (a unit is
-- one top-level key of the saved state, or the whole run table so its internal shared
-- references survive) and their text digests. Scanning is priority/deadline-ordered
-- under a per-step budget of encoded bytes (no frame hitch): each step encodes the
-- next units of the current cycle; a unit whose text changed is kept; when the
-- cycle ends the changed units make a new version v (the previous version
-- plus these units). A version is a small manifest (hubVersion) and its units
-- cut into chunks (hubChunk); take() sends from a token bucket (the network
-- budget in bytes per second; a chunk waits until the bucket holds its size),
-- manifests first. At most one background version is in flight: a new cycle starts
-- only when the previous version is out, so the queue never grows beyond one
-- version and values that change every frame (timers) cost one version per
-- send time, not one per scan.
--
-- D074/D076 netflow optimizations (100% protocol compatible):
--   Priority / deadline (EDF + SRPT) scheduling: units and commits carry
--   optional priority/deadline; an urgent commitNow preempts an incomplete
--   low-priority background warmup version by rebasing on the last wire-completed
--   version (completedV/completedDigests) and deferring the interrupted
--   background units until after the commit drains.
--
-- A sync point forces a full cycle at once (a consistent version of this
-- moment) and asks for its commit (hubCommit): it goes out after every
-- chunk up to that version. The guest makes a version visible only on its
-- commit (client/hub_local.lua). nack(): the guest's integrity check failed:
-- everything is streamed again.

local okCfg, Config = pcall(import, "config.lua")
Config = (okCfg and type(Config) == "table") and Config or nil
local MpApi = import("gameplay/mp_api.lua")
local Fallback = MpApi.Fallback
local Messages = import("protocol/messages.lua")
local NetBudget = import("protocol/net_budget.lua")

local function schemaDefault(key, fallback)
  local spec = Config and type(Config.SCHEMA) == "table" and Config.SCHEMA[key]
  if type(spec) == "table" and type(spec.default) == "number" then return spec.default end
  return fallback
end

local Stream = {}

-- D137 §3.4: hubStream runs on Lane 2 (Reliable Bulk Paced) with <= 2 KiB chunk
-- slicing on TCP fallback and cbPendingReliable <= 16 KiB backpressure on Steam.
Stream.LANE = NetBudget.LANE_BULK
Stream.CHUNK = NetBudget.TCP_BULK_CHUNK_BYTES
Stream.STEAM_PENDING_LIMIT = NetBudget.STEAM_BULK_PENDING_LIMIT
-- Background warmup/incremental streaming rate (config.hubStreamBgBytesPerSec).
Stream.BG_RATE = schemaDefault("hubStreamBgBytesPerSec", 64 * 1024)
-- High-speed burst budget for sync-point commits (entry / resume / reinstall /
-- claim / merge / mirror): drains a multi-MB hub entry state in < 0.5-1 s
-- during room transitions while keeping background/delta warmup at BG_RATE.
Stream.COMMIT_BURST_RATE = schemaDefault("hubStreamSyncBurstBytesPerSec", 4 * 1024 * 1024)
Stream.COMMIT_STEP_CAP = schemaDefault("hubStreamCommitStepCapBytes", 512 * 1024)
Stream.MANIFEST_HEADROOM = schemaDefault("hubStreamManifestHeadroomBytes", 256)
Stream.MISSING_DT_DEFAULT = schemaDefault("hubStreamMissingDtSec", 0.05)
Stream.BURST_MIN_WINDOW = schemaDefault("hubStreamBurstMinWindowSec", 0.05)

-- Resolves (bgBytesPerSec, syncBurstBytesPerSec) from config via Config.SCHEMA,
-- keeping backward compatibility with legacy hubStreamBytesPerSecond /
-- hubStreamCommitBytesPerSecond overrides.
function Stream.resolveRates(cfg)
  cfg = type(cfg) == "table" and cfg or Config or {}
  local bgOverride = cfg.hubStreamBgBytesPerSec
  if bgOverride == nil then bgOverride = cfg.hubStreamBytesPerSecond end
  local burstOverride = cfg.hubStreamSyncBurstBytesPerSec
  if burstOverride == nil then burstOverride = cfg.hubStreamCommitBytesPerSecond end
  if Config and type(Config.resolve) == "function" then
    local bg = Config.resolve(cfg, "hubStreamBgBytesPerSec", tonumber(bgOverride))
    local burst = Config.resolve(cfg, "hubStreamSyncBurstBytesPerSec", tonumber(burstOverride))
    return bg, burst
  end
  return tonumber(bgOverride) or Stream.BG_RATE, tonumber(burstOverride) or Stream.COMMIT_BURST_RATE
end

-- Scheduling priority tiers (lower integer = higher urgency).
Stream.PRIORITY = {
  COMMIT = 1,     -- commit-blocking / tight sync point (claim, merge, depart, reinstall)
  SYNC = 2,       -- hub entry / resume / mirror commit
  DELTA = 3,      -- incremental world or scalar run delta
  BACKGROUND = 4, -- large background warmup table
}

local HUGE_DEADLINE = 1e30

-- Integrity digest of a text: two polynomial lanes mod 2^32 (exact in
-- doubles: 131 * 2^32 < 2^53) and the length. Lua 5.2 has no bit operators.
function Stream.hash(text)
  local a, b, n = 7, 11, #text
  for i = 1, n, 256 do
    local bytes = { text:byte(i, math.min(i + 255, n)) }
    for k = 1, #bytes do
      local c = bytes[k]
      a = (a * 31 + c) % 4294967296
      b = (b * 131 + c) % 4294967296
    end
  end
  return ("%08x%08x%x"):format(a, b, n)
end

local function copyMap(t)
  local out = {}
  if type(t) == "table" then
    for k, v in pairs(t) do out[k] = v end
  end
  return out
end

function Stream.new()
  return {
    v = 0, digests = {}, queue = {}, versions = {}, commit = nil, committed = nil, cycle = nil,
    sent = 0, chunks = 0, cycles = 0, nacks = 0, window = { at = nil, bytes = 0 }, peak = 0, commits = 0,
    encoded = 0, lastCommitMs = nil, nextCycle = 0, credit = 0, lastUnits = {},
    -- Netflow scheduling & observability state (all optional/defaulted for hot-reload safety)
    completedV = 0, completedDigests = {}, inflight = {}, deferred = nil,
    prioReorders = 0,
    fallbacks = Fallback.newBucket(),
  }
end

local function resolveUnitPolicy(st, name, opts)
  local prio, deadline
  local op = opts and opts.policies and opts.policies[name]
  if type(op) == "table" then
    prio, deadline = op.priority, op.deadline
  elseif type(op) == "number" then
    prio = op
  end
  if prio == nil and opts and opts.priorities then prio = opts.priorities[name] end
  if deadline == nil and opts and opts.deadlines then deadline = opts.deadlines[name] end
  if prio == nil and opts and opts.priority ~= nil then prio = opts.priority end
  if deadline == nil and opts and opts.deadline ~= nil then deadline = opts.deadline end
  return prio or Stream.PRIORITY.DELTA, deadline or HUGE_DEADLINE
end

-- The version digest: the sorted unit=digest list of every unit of the version.
local function versionDigest(digests)
  local names = {}
  for name in pairs(digests) do names[#names + 1] = name end
  table.sort(names)
  local parts = {}
  for _, name in ipairs(names) do parts[#parts + 1] = name .. "=" .. digests[name] end
  return Stream.hash(table.concat(parts, ";"))
end
Stream.versionDigest = versionDigest

-- A new cycle over `names` (the seat's units now).
-- Optional `opts`: { priority, deadline, policies, priorities, deadlines, isCommit }.
function Stream.begin(st, names, opts)
  local items = {}
  for idx, name in ipairs(names) do
    local prio, deadline = resolveUnitPolicy(st, name, opts)
    items[idx] = { name = name, prio = prio, deadline = deadline, idx = idx }
  end
  table.sort(items, function(a, b)
    if a.prio ~= b.prio then return a.prio < b.prio end
    if a.deadline ~= b.deadline then return a.deadline < b.deadline end
    return a.idx < b.idx
  end)
  local list, reordered = {}, false
  for i, it in ipairs(items) do
    list[i] = it.name
    if it.idx ~= i then reordered = true end
  end
  if reordered then st.prioReorders = (st.prioReorders or 0) + 1 end
  st.cycle = {
    names = list, index = 1, changed = {}, seen = {},
    opts = opts,
    isCommit = opts and opts.isCommit or false,
    priority = opts and opts.priority or Stream.PRIORITY.DELTA,
    deadline = opts and opts.deadline or HUGE_DEADLINE,
  }
end

-- One unit of the cycle: its current text.
-- Optional `opts`: { digest, priority, deadline }.
function Stream.unit(st, name, text, opts)
  local cycle = st.cycle
  cycle.seen[name] = true
  local d = opts and opts.digest or Stream.hash(text)
  st.encoded = st.encoded + #text
  if st.digests[name] ~= d then
    local prio, deadline = resolveUnitPolicy(st, name, cycle.opts)
    if opts and opts.priority ~= nil then prio = opts.priority end
    if opts and opts.deadline ~= nil then deadline = opts.deadline end
    cycle.changed[#cycle.changed + 1] = {
      name = name, text = text, digest = d,
      prio = prio, deadline = deadline, idx = #cycle.changed + 1,
    }
  end
end

local function bytesOf(msg)
  if msg.t == "hubChunk" then return #msg.part + 32 end
  return 96
end

local function emitVersion(st, changed, removed, isCommit, verPrio, verDeadline)
  if #changed == 0 and #removed == 0 then return nil end
  -- Order chunks by (priority, deadline, smallest-size first, original index)
  -- when priorities/deadlines differ or multiple units are present.
  local ordered = {}
  for i, u in ipairs(changed) do
    ordered[i] = {
      name = u.name, text = u.text, digest = u.digest,
      prio = u.prio or verPrio or Stream.PRIORITY.DELTA,
      deadline = u.deadline or verDeadline or HUGE_DEADLINE,
      idx = i,
    }
  end
  table.sort(ordered, function(a, b)
    if a.prio ~= b.prio then return a.prio < b.prio end
    if a.deadline ~= b.deadline then return a.deadline < b.deadline end
    if #a.text ~= #b.text then return #a.text < #b.text end
    return a.idx < b.idx
  end)
  for i, u in ipairs(ordered) do
    if u.idx ~= i then
      st.prioReorders = (st.prioReorders or 0) + 1
      break
    end
  end

  local base = st.baseOverride ~= nil and st.baseOverride or st.v
  st.baseOverride = nil
  st.v = st.v + 1
  for _, name in ipairs(removed) do st.digests[name] = nil end
  local units = {}
  st.lastUnits = {}
  for _, unit in ipairs(ordered) do st.lastUnits[#st.lastUnits + 1] = unit.name end
  table.sort(st.lastUnits)
  for _, unit in ipairs(ordered) do
    st.digests[unit.name] = unit.digest
    units[unit.name] = math.max(1, math.ceil(#unit.text / Stream.CHUNK))
  end
  local digest = versionDigest(st.digests)
  local manifest = Messages.hubVersion(st.v, base, units, digest, #removed > 0 and removed or nil)
  st.queue[#st.queue + 1] = manifest
  local msgCount = 1
  local totalBytes = bytesOf(manifest)
  local savedUnits = {}
  for _, unit in ipairs(ordered) do
    local n = units[unit.name]
    savedUnits[#savedUnits + 1] = {
      name = unit.name, text = unit.text, digest = unit.digest,
      prio = unit.prio, deadline = unit.deadline,
    }
    for i = 1, n do
      local chunk = Messages.hubChunk(st.v, unit.name, i, n,
        unit.text:sub((i - 1) * Stream.CHUNK + 1, i * Stream.CHUNK))
      st.queue[#st.queue + 1] = chunk
      msgCount = msgCount + 1
      totalBytes = totalBytes + bytesOf(chunk)
    end
  end
  st.versions[st.v] = digest
  st.versions[st.v - 8] = nil
  st.inflight = st.inflight or {}
  st.inflight[#st.inflight + 1] = {
    v = st.v,
    remaining = msgCount,
    started = false,
    sentBytes = 0,
    totalBytes = totalBytes,
    digestsSnapshot = copyMap(st.digests),
    changed = savedUnits,
    removed = removed,
    isCommit = isCommit == true,
    priority = verPrio or Stream.PRIORITY.DELTA,
    deadline = verDeadline or HUGE_DEADLINE,
  }
  return st.v
end

-- Ends the cycle: the changed units (and the units no longer there) make a
-- new version. Returns v or nil (nothing changed).
function Stream.close(st)
  local cycle = st.cycle
  st.cycle, st.cycles = nil, st.cycles + 1
  local removed = {}
  -- A partial cycle (some units only) removes nothing: the others keep their versions.
  if not cycle.partial then
    for name in pairs(st.digests) do if not cycle.seen[name] then removed[#removed + 1] = name end end
  end
  table.sort(removed)
  return emitVersion(st, cycle.changed, removed, cycle.isCommit, cycle.priority, cycle.deadline)
end

-- Re-queue any background units deferred by an urgent commit preemption once the queue drains.
local function flushDeferred(st)
  local def = st.deferred
  if not def or st.queue[1] or st.commit then return nil end
  st.deferred = nil
  local changed, removed = {}, {}
  for _, u in ipairs(def.changed or {}) do
    if st.digests[u.name] ~= u.digest then
      changed[#changed + 1] = u
    end
  end
  for _, name in ipairs(def.removed or {}) do
    if st.digests[name] ~= nil then
      removed[#removed + 1] = name
    end
  end
  table.sort(removed)
  if #changed == 0 and #removed == 0 then return nil end
  return emitVersion(st, changed, removed, false, def.priority or Stream.PRIORITY.BACKGROUND, def.deadline or HUGE_DEADLINE)
end

-- Advances the cycle by up to `cpuBytes` of encoded text. encode(name) ->
-- text; names() -> the unit names now (a new cycle starts every `period`
-- seconds). Returns the new version when a cycle closed.
-- Optional `opts`: { priority, deadline, policies, priorities, deadlines, partial }.
-- When `opts` is `true` (or `opts.partial`
-- is true), units omitted from names() keep their last version instead of
-- being marked removed (used in local hub mode to skip the multi-MB world run
-- unit "R" while only reinstalls are needed).
function Stream.scan(st, names, encode, cpuBytes, now, period, opts)
  local partial = opts == true or (type(opts) == "table" and opts.partial == true)
  local scanOpts = type(opts) == "table" and opts or nil
  if not st.cycle then
    if st.queue[1] then return nil end -- one version in flight
    if st.deferred then
      local dv = flushDeferred(st)
      if dv then return dv end
    end
    if now < st.nextCycle then return nil end
    st.nextCycle = now + (period or 1)
    Stream.begin(st, names(), scanOpts)
    if partial then st.cycle.partial = true end
  end
  local cycle, used = st.cycle, 0
  while cycle.index <= #cycle.names and (used == 0 or used < cpuBytes) do
    local name = cycle.names[cycle.index]
    cycle.index = cycle.index + 1
    local text = encode(name)
    if text then
      Stream.unit(st, name, text)
      used = used + #text
    end
  end
  if cycle.index > #cycle.names then return Stream.close(st) end
end

local function commitPriority(info, partial, opts)
  if opts and opts.priority ~= nil then return opts.priority end
  if partial or (info and (info.kind == "reinstall" or info.kind == "claim" or info.kind == "merge")) then
    return Stream.PRIORITY.COMMIT
  end
  return Stream.PRIORITY.SYNC
end

-- Preempts an incomplete background (non-commit) version in st.queue when an urgent
-- commit arrives, rebasing st.digests to the last wire-completed version so the
-- guest's stagedDigest stays 100% consistent (HubLocal.receive replaces st.open).
local function maybePreemptBackground(st, urgentPrio)
  if st.commit then return false end
  local inflight = st.inflight
  if not inflight or #inflight ~= 1 then return false end
  local bg = inflight[1]
  if bg.isCommit then return false end
  if bg.priority < urgentPrio then return false end
  local remainingBytes = bg.totalBytes - bg.sentBytes
  if bg.started and remainingBytes <= Stream.CHUNK then return false end
  -- Save background units to resume after the urgent commit drains.
  st.deferred = {
    changed = bg.changed,
    removed = bg.removed,
    priority = bg.priority,
    deadline = bg.deadline,
  }
  st.queue = {}
  st.inflight = {}
  st.digests = copyMap(st.completedDigests or {})
  st.baseOverride = st.completedV or 0
  st.prioReorders = (st.prioReorders or 0) + 1
  return true
end

-- Supersedes an incomplete unsent queue when a full (non-partial) commitNow
-- arrives while earlier uncommitted/superseded versions are still queued: every
-- unit is about to be re-encoded fresh, so dropping the stale unsent tail and
-- rebasing on completedV/completedDigests avoids unbounded multi-version backlog
-- (e.g. rapid hub loads during reset --night) while preserving D074 atomicity.
local function supersedeQueuedForFullCommit(st)
  if not st.queue[1] then return false end
  st.queue = {}
  st.inflight = {}
  st.deferred = nil
  st.commit = nil
  st.digests = copyMap(st.completedDigests or {})
  st.baseOverride = st.completedV or 0
  st.prioReorders = (st.prioReorders or 0) + 1
  return true
end

-- A sync point: a full cycle now (one consistent version of this moment),
-- then its commit. info: { kind, map, current, previous }.
-- partial: `names` is a subset (a world reinstall needs the world state units
-- only; live run 15: the night's run unit, changed every frame, made each merge
-- commit about 4 s at the budget). The version is still a full one: units not
-- named keep their last version on the guest.
-- Optional `opts`: { priority, deadline, policies, priorities, deadlines }.
function Stream.commitNow(st, names, encode, info, now, partial, opts)
  local prio = commitPriority(info, partial, opts)
  if not partial and st.commit and st.queue[1] then
    supersedeQueuedForFullCommit(st)
  else
    maybePreemptBackground(st, prio)
  end
  local beginOpts = {
    isCommit = true,
    priority = prio,
    deadline = opts and opts.deadline or HUGE_DEADLINE,
    policies = opts and opts.policies,
    priorities = opts and opts.priorities,
    deadlines = opts and opts.deadlines,
  }
  Stream.begin(st, names, beginOpts)
  st.cycle.partial = partial or nil
  for _, name in ipairs(st.cycle.names) do
    local text = encode(name)
    if text then Stream.unit(st, name, text) end
  end
  Stream.close(st)
  st.commit = {
    v = st.v, digest = st.versions[st.v] or versionDigest(st.digests),
    info = info, asked = now, priority = prio, deadline = beginOpts.deadline,
  }
  return st.v
end

-- Queued messages the token bucket allows (rate: bytes per second, dt: this
-- step's seconds; the bucket holds at most one chunk and a manifest for
-- background/delta traffic, or up to COMMIT_STEP_CAP at commitRate when a
-- sync-point commit is actively draining), then the commit if its chunks are
-- all out. now: the clock (1 s peak window).
local function resolveStreamParam(key, fallback)
  if Config and type(Config.resolve) == "function" then
    local val = Config.resolve(type(config) == "table" and config or nil, key)
    if type(val) == "number" and val > 0 then return val end
  end
  return schemaDefault(key, fallback)
end

function Stream.sendOpts()
  return { lane = Stream.LANE }
end

function Stream.canPushSteam(cbPendingReliable)
  if type(cbPendingReliable) ~= "number" or cbPendingReliable ~= cbPendingReliable then
    return true
  end
  return cbPendingReliable <= Stream.STEAM_PENDING_LIMIT
end

function Stream.take(st, rate, now, dt, commitRate, opts)
  local out, used = {}, 0
  if type(opts) == "table" then
    local pendingRel = opts.cbPendingReliable
    if pendingRel == nil then pendingRel = opts.pendingReliable end
    if pendingRel == nil and type(opts.stream) == "table" and type(opts.stream.pendingReliable) == "function" then
      pendingRel = opts.stream:pendingReliable()
    end
    if type(pendingRel) == "number" and pendingRel > Stream.STEAM_PENDING_LIMIT then
      return out
    end
  end
  rate = tonumber(rate) or Stream.BG_RATE
  local missingDt = resolveStreamParam("hubStreamMissingDtSec", Stream.MISSING_DT_DEFAULT)
  local burstMinWin = resolveStreamParam("hubStreamBurstMinWindowSec", Stream.BURST_MIN_WINDOW)
  local commitStepCap = resolveStreamParam("hubStreamCommitStepCapBytes", Stream.COMMIT_STEP_CAP)
  local manifestHeadroom = resolveStreamParam("hubStreamManifestHeadroomBytes", Stream.MANIFEST_HEADROOM)
  local stepDt = dt
  if type(stepDt) ~= "number" or stepDt ~= stepDt or stepDt <= 0 then
    st.fallbacks = st.fallbacks or Fallback.newBucket()
    Fallback.record(st.fallbacks, "hub_stream_missing_dt",
      "dt=" .. tostring(dt) .. " default=" .. tostring(missingDt))
    stepDt = missingDt
  end
  -- Allow the token bucket to sustain `rate` at `stepDt` while keeping every
  -- emitted hubChunk strictly <= Stream.CHUNK (2048 B) for TCP interleaving.
  local stepBudgetCap = math.min(rate * stepDt + manifestHeadroom, 4 * Stream.CHUNK + manifestHeadroom)
  local baseCap = math.max(Stream.CHUNK + manifestHeadroom, stepBudgetCap)
  local urgentCommit = st.commit ~= nil
    and (st.commit.priority or Stream.PRIORITY.SYNC) <= Stream.PRIORITY.SYNC
    and type(commitRate) == "number" and commitRate > rate
  local effRate = urgentCommit and commitRate or rate
  local cap = urgentCommit
    and math.max(baseCap, math.min(commitRate * math.max(stepDt, burstMinWin), commitStepCap))
    or baseCap
  st.credit = math.min(cap, (st.credit or 0) + effRate * stepDt)
  while st.queue[1] and bytesOf(st.queue[1]) <= st.credit do
    local msg = table.remove(st.queue, 1)
    local n = bytesOf(msg)
    st.credit, used = st.credit - n, used + n
    out[#out + 1] = msg
    if msg.t == "hubChunk" then st.chunks = st.chunks + 1 end
    local inflight = st.inflight
    if inflight and inflight[1] then
      local cur = inflight[1]
      cur.started = true
      cur.sentBytes = cur.sentBytes + n
      cur.remaining = cur.remaining - 1
      if cur.remaining <= 0 then
        table.remove(inflight, 1)
        st.completedV = cur.v
        st.completedDigests = cur.digestsSnapshot
      end
    end
  end
  local commit = st.commit
  if commit and not st.queue[1] then
    local info = commit.info or {}
    out[#out + 1] = Messages.hubCommit(commit.v, commit.digest, info.kind, info.map, info.current, info.previous, info.part, info.load)
    used = used + 96
    st.commit, st.pendingAck = nil, { v = commit.v, asked = commit.asked }
    st.commits = st.commits + 1
    -- Never carry burst credit into subsequent background warmup scans.
    st.credit = math.min(st.credit, Stream.CHUNK + manifestHeadroom)
  end
  if not st.queue[1] and not st.commit and st.deferred then
    flushDeferred(st)
  end
  st.sent = st.sent + used
  local w = st.window
  if not w.at or now - w.at >= 1 then w.at, w.bytes = now, 0 end
  w.bytes = w.bytes + used
  if w.bytes > st.peak then st.peak = w.bytes end
  return out
end

-- Pushes paced Lane 2 bulk messages directly onto a Tcp or SteamTransport stream.
-- Checks Steam cbPendingReliable <= 16 KiB before dequeuing any chunks.
function Stream.pushToTransport(st, transportStream, rate, now, dt, commitRate)
  if type(transportStream) ~= "table" or type(transportStream.send) ~= "function" then
    return 0
  end
  local takeOpts
  if transportStream.transport == "steam" and type(transportStream.pendingReliable) == "function" then
    takeOpts = { cbPendingReliable = transportStream:pendingReliable() }
  end
  local msgs = Stream.take(st, rate, now, dt, commitRate, takeOpts)
  local sendOpts = { lane = Stream.LANE }
  local pushed = 0
  for i = 1, #msgs do
    local ok = transportStream:send(msgs[i], sendOpts)
    if ok then pushed = pushed + 1 end
  end
  return pushed
end

-- The guest made version v visible (installed it).
function Stream.ack(st, v, now)
  local pending = st.pendingAck
  if pending and pending.v == v then
    st.lastCommitMs = pending.asked and math.floor((now - pending.asked) * 1000 + 0.5) or nil
    st.pendingAck = nil
  end
  st.committed = v
end

-- The guest's integrity check failed: stream every unit again (from v + 1).
function Stream.nack(st)
  st.nacks = st.nacks + 1
  st.digests, st.queue, st.cycle, st.nextCycle = {}, {}, nil, 0
  st.completedV, st.completedDigests, st.inflight, st.deferred, st.baseOverride = 0, {}, {}, nil, nil
end

function Stream.pending(st)
  local bytes = 0
  for _, msg in ipairs(st.queue) do bytes = bytes + bytesOf(msg) end
  return bytes
end

function Stream.line(st, seat, budget)
  local last = {}
  for i = 1, math.min(4, #(st.lastUnits or {})) do last[i] = st.lastUnits[i] end
  -- sent/encoded are cumulative byte counters that exceed 2^31-1 on long-running servers
  -- (Lua 5.2 MSVC %d is 32-bit signed int and throws 'not a number in proper range').
  return ("hubStream seat=%s v=%d sent=%.0f peak=%d budget=%d pending=%d chunks=%d cycles=%d encoded=%.0f commits=%d committed=%s lastCommitMs=%s nacks=%d lastUnits=%d:%s prioReorders=%d"):format(
    tostring(seat), st.v, st.sent, st.peak, budget or 0, Stream.pending(st), st.chunks, st.cycles, st.encoded,
    st.commits, tostring(st.committed or "none"), tostring(st.lastCommitMs or "none"), st.nacks,
    #(st.lastUnits or {}), #last > 0 and table.concat(last, ",") or "none",
    st.prioReorders or 0)
end

function Stream.fallbackLine(st, seat)
  return Fallback.line(st and st.fallbacks, "hubStreamFallbacks_" .. tostring(seat or 0))
end

return Stream
