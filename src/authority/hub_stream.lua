-- Continuous streaming of a seat's state with commit markers (D074,
-- docs/research/hub-local.md §3.2). Pure: no game, no socket.
--
-- The authority keeps, per seat connection, the units it streamed (a unit is
-- one top-level key of the saved state, or the whole run table so its internal shared
-- references survive) and their text digests. Scanning is round robin under
-- a per-step budget of encoded bytes (no frame hitch): each step encodes the
-- next units of the current cycle; a unit whose text changed is kept; when the
-- cycle ends the changed units make a new version v (the previous version
-- plus these units). A version is a small manifest (hubVersion) and its units
-- cut into chunks (hubChunk); take() sends from a token bucket (the network
-- budget in bytes per second; a chunk waits until the bucket holds its size),
-- manifests first. At most one version is in flight: a new cycle starts only
-- when the previous version is out, so the queue never grows beyond one
-- version and values that change every frame (timers) cost one version per
-- send time, not one per scan.
-- A sync point forces a full cycle at once (a consistent version of this
-- moment) and asks for its commit (hubCommit): it goes out after every
-- chunk up to that version. The guest makes a version visible only on its
-- commit (client/hub_local.lua). nack(): the guest's integrity check failed:
-- everything is streamed again.

local Messages = import("protocol/messages.lua")

local Stream = {}

Stream.CHUNK = 8 * 1024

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

function Stream.new()
  return { v = 0, digests = {}, queue = {}, versions = {}, commit = nil, committed = nil, cycle = nil,
    sent = 0, chunks = 0, cycles = 0, nacks = 0, window = { at = nil, bytes = 0 }, peak = 0, commits = 0,
    encoded = 0, lastCommitMs = nil, nextCycle = 0, credit = 0, lastUnits = {} }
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
function Stream.begin(st, names)
  local list = {}
  for _, name in ipairs(names) do list[#list + 1] = name end
  st.cycle = { names = list, index = 1, changed = {}, seen = {} }
end

-- One unit of the cycle: its current text.
function Stream.unit(st, name, text)
  local cycle = st.cycle
  cycle.seen[name] = true
  local d = Stream.hash(text)
  st.encoded = st.encoded + #text
  if st.digests[name] ~= d then cycle.changed[#cycle.changed + 1] = { name = name, text = text, digest = d } end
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
  if #cycle.changed == 0 and #removed == 0 then return nil end
  local base = st.v
  st.v = st.v + 1
  for _, name in ipairs(removed) do st.digests[name] = nil end
  local units = {}
  st.lastUnits = {}
  for _, unit in ipairs(cycle.changed) do st.lastUnits[#st.lastUnits + 1] = unit.name end
  table.sort(st.lastUnits)
  for _, unit in ipairs(cycle.changed) do
    st.digests[unit.name] = unit.digest
    units[unit.name] = math.max(1, math.ceil(#unit.text / Stream.CHUNK))
  end
  local digest = versionDigest(st.digests)
  st.queue[#st.queue + 1] = Messages.hubVersion(st.v, base, units, digest, #removed > 0 and removed or nil)
  for _, unit in ipairs(cycle.changed) do
    local n = units[unit.name]
    for i = 1, n do
      st.queue[#st.queue + 1] = Messages.hubChunk(st.v, unit.name, i, n,
        unit.text:sub((i - 1) * Stream.CHUNK + 1, i * Stream.CHUNK))
    end
  end
  st.versions[st.v] = digest
  st.versions[st.v - 8] = nil
  return st.v
end

-- Advances the cycle by up to `cpuBytes` of encoded text. encode(name) ->
-- text; names() -> the unit names now (a new cycle starts every `period`
-- seconds). Returns the new version when a cycle closed.
-- partial: when true, units omitted from names() keep their last version
-- instead of being marked removed (used in local hub mode to skip the
-- multi-MB world run unit "R" while only reinstalls are needed).
function Stream.scan(st, names, encode, cpuBytes, now, period, partial)
  if not st.cycle then
    if st.queue[1] then return nil end -- one version in flight
    if now < st.nextCycle then return nil end
    st.nextCycle = now + (period or 1)
    Stream.begin(st, names())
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

-- A sync point: a full cycle now (one consistent version of this moment),
-- then its commit. info: { kind, map, current, previous }.
-- partial: `names` is a subset (a world reinstall needs the world state units
-- only; live run 15: the night's run unit, changed every frame, made each merge
-- commit about 4 s at the budget). The version is still a full one: units not
-- named keep their last version on the guest.
function Stream.commitNow(st, names, encode, info, now, partial)
  Stream.begin(st, names)
  st.cycle.partial = partial or nil
  for _, name in ipairs(st.cycle.names) do
    local text = encode(name)
    if text then Stream.unit(st, name, text) end
  end
  Stream.close(st)
  st.commit = { v = st.v, digest = st.versions[st.v] or versionDigest(st.digests), info = info, asked = now }
  return st.v
end

local function bytesOf(msg)
  if msg.t == "hubChunk" then return #msg.part + 32 end
  return 96
end

-- Queued messages the token bucket allows (rate: bytes per second, dt: this
-- step's seconds; the bucket holds at most one chunk and a manifest), then
-- the commit if its chunks are all out. now: the clock (1 s peak window).
function Stream.take(st, rate, now, dt)
  local out, used = {}, 0
  local cap = Stream.CHUNK + 256
  st.credit = math.min(cap, (st.credit or 0) + rate * (dt or 0.05))
  while st.queue[1] and bytesOf(st.queue[1]) <= st.credit do
    local msg = table.remove(st.queue, 1)
    local n = bytesOf(msg)
    st.credit, used = st.credit - n, used + n
    out[#out + 1] = msg
    if msg.t == "hubChunk" then st.chunks = st.chunks + 1 end
  end
  local commit = st.commit
  if commit and not st.queue[1] then
    local info = commit.info or {}
    out[#out + 1] = Messages.hubCommit(commit.v, commit.digest, info.kind, info.map, info.current, info.previous, info.part, info.load)
    used = used + 96
    st.commit, st.pendingAck = nil, { v = commit.v, asked = commit.asked }
    st.commits = st.commits + 1
  end
  st.sent = st.sent + used
  local w = st.window
  if not w.at or now - w.at >= 1 then w.at, w.bytes = now, 0 end
  w.bytes = w.bytes + used
  if w.bytes > st.peak then st.peak = w.bytes end
  return out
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
end

function Stream.pending(st)
  local bytes = 0
  for _, msg in ipairs(st.queue) do bytes = bytes + bytesOf(msg) end
  return bytes
end

function Stream.line(st, seat, budget)
  local last = {}
  for i = 1, math.min(4, #(st.lastUnits or {})) do last[i] = st.lastUnits[i] end
  return ("hubStream seat=%s v=%d sent=%d peak=%d budget=%d pending=%d chunks=%d cycles=%d encoded=%d commits=%d committed=%s lastCommitMs=%s nacks=%d lastUnits=%d:%s"):format(
    tostring(seat), st.v, st.sent, st.peak, budget or 0, Stream.pending(st), st.chunks, st.cycles, st.encoded,
    st.commits, tostring(st.committed or "none"), tostring(st.lastCommitMs or "none"), st.nacks,
    #(st.lastUnits or {}), #last > 0 and table.concat(last, ",") or "none")
end

return Stream
