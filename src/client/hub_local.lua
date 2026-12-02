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

local GraphCodec = import("protocol/graph_codec.lua")
local Messages = import("protocol/messages.lua")
local Stream = import("authority/hub_stream.lua")

local HubLocal = {}

function HubLocal.new()
  return { mode = "view", installs = 0, leaves = 0, chunks = 0, bytes = 0, versions = 0, commits = 0, nacks = 0,
    errors = 0, staged = {}, stagedV = 0 }
end

-- A new connection: its stream starts from nothing.
function HubLocal.resetStream(st)
  st.staged, st.stagedV, st.open, st.pendingCommit = {}, 0, nil, nil
end

local function send(st, msg)
  if type(st.send) == "function" then pcall(st.send, msg) end
end

local function nack(st, v, why)
  st.nacks = st.nacks + 1
  st.error = why
  HubLocal.resetStream(st)
  send(st, Messages.hubNack(v))
end

local function stagedDigest(st)
  local digests = {}
  for name, text in pairs(st.staged) do digests[name] = Stream.hash(text) end
  return Stream.versionDigest(digests)
end

-- The staged copy as a retail-shaped state.
local function decode(st)
  local view = { GameState = {} }
  for name, text in pairs(st.staged) do
    local value, err = GraphCodec.decode(text)
    if type(value) ~= "table" then return nil, name .. ": " .. tostring(err) end
    if name == "R" then view.CurrentRun = value.value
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
  st.ready = { id = commit.v, head = { kind = commit.kind, map = commit.map, current = commit.current,
    previous = commit.previous }, value = value }
  st.commits = st.commits + 1
  st.commitAt = st.now
end

-- A complete version: folded into the staged copy, checked by its digest.
local function fold(st, open)
  for _, name in ipairs(open.removed or {}) do st.staged[name] = nil end
  for name, parts in pairs(open.parts) do st.staged[name] = table.concat(parts) end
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

-- Installs the ready state (see the header).
function HubLocal.install(st, g, Gate, gateState)
  local ready = st.ready
  local head, value = ready.head, ready.value
  Gate.setMode(gateState, g, "local")
  g.GameState, g.CurrentRun = value.GameState, value.CurrentRun
  local hubs = type(g.HubRoomData) == "table" and g.HubRoomData or {}
  -- After a death the session has no hub room (StartDeathLoop runs);
  -- a resume enters as after a hub door (DeathAreaRoomTransition).
  g.CurrentHubRoom, g.PreviousDeathAreaRoom = hubs[head.current], hubs[head.previous]
  load(g, Gate, gateState, head.map)
  st.mode, st.installedId, st.map, st.kind = "local", ready.id, head.map, head.kind
  st.installs = st.installs + 1
  send(st, Messages.hubAck(ready.id))
end

-- Back to puppet mode (gate default deny).
function HubLocal.leave(st, g, Gate, gateState)
  Gate.setMode(gateState, g, "view")
  st.mode, st.installedId = "view", nil
  st.leaves = st.leaves + 1
end

-- Once per frame before the view update. Returns true while the guest is in
-- local mode (the view neither follows nor aligns, the own seat does not reconcile).
function HubLocal.frame(st, view, g, Gate, gateState)
  local newest = view.snaps[#view.snaps]
  local localRoom = newest and newest.room and newest.room.mode == "local"
  if localRoom and st.ready and st.ready.id ~= st.installedId and gateState and gateState.installed
    and not gateState.following then
    local ok, err = pcall(HubLocal.install, st, g, Gate, gateState)
    if not ok then st.errors, st.error = st.errors + 1, "install: " .. tostring(err) end
  elseif newest and not localRoom and st.mode == "local" then
    local ok, err = pcall(HubLocal.leave, st, g, Gate, gateState)
    if not ok then st.errors, st.error = st.errors + 1, "leave: " .. tostring(err) end
  end
  return st.mode == "local"
end

function HubLocal.lines(st, g, out)
  local hub = g and g.CurrentHubRoom
  out[#out + 1] = ("hubLocal mode=%s installed=%s map=%s kind=%s localHub=%s installs=%d leaves=%d errors=%d error=%s"):format(
    st.mode, tostring(st.installedId or "none"), tostring(st.map or "none"), tostring(st.kind or "none"),
    type(hub) == "table" and tostring(hub.Name) or "none", st.installs, st.leaves, st.errors,
    st.error and tostring(st.error):gsub("%s", "_"):sub(1, 160) or "none")
  out[#out + 1] = ("hubStream v=%d committed=%s chunks=%d bytes=%d versions=%d commits=%d open=%s nacks=%d"):format(
    st.stagedV, tostring(st.ready and st.ready.id or "none"), st.chunks, st.bytes, st.versions, st.commits,
    st.open and (st.open.v .. ":" .. st.open.need) or "none", st.nacks)
end

return HubLocal
