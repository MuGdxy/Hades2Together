-- The Crossroads local mode on a guest (D068/D069, docs/research/hub-local.md
-- §2): the guest runs its own Crossroads with the retail scripts, from the
-- state the authority sent (hubState, hack/hub_mode.lua), in memory only.
--
-- State (view.hub):
--   assembling  the hubState parts of one id being joined
--   ready       { id, head, value } the newest complete state
--   mode        "view" (puppet mode) or "local"
--   installedId the state the local Crossroads runs on
-- Per frame (client/guest.lua, HubLocal.frame):
--   * the newest snap2 marks the room local and a state not yet installed is
--     ready: install it (gate local policy, GameState/CurrentRun and the hub
--     session globals in memory, then the retail LoadMap of its map; the
--     retail hub load path runs: StartDeathLoop after a death, else
--     DeathAreaRoomTransition);
--   * the newest snap2 no longer marks it local while the guest is local:
--     back to puppet mode (gate default deny); the view follows the
--     authority's room as usual.
-- Nothing is written to disk (D040 invariant 1 holds in both modes: the gate
-- refuses Gate.PERSIST and Gate.PLATFORM in local mode as well).

local GraphCodec = import("protocol/graph_codec.lua")
local Messages = import("protocol/messages.lua")

local HubLocal = {}

function HubLocal.new()
  return { mode = "view", installs = 0, leaves = 0, parts = 0, states = 0, errors = 0 }
end

-- One hubState part (client/connection.lua). Returns true when accepted,
-- false for a malformed message (the connection's protocol error), nil when
-- the joined state does not decode (counted in errors; the stream goes on).
function HubLocal.part(st, msg)
  if not Messages.validHubState(msg) then return false end
  local cur = st.assembling
  if not cur or cur.id ~= msg.id then
    cur = { id = msg.id, n = msg.n, got = 0, list = {} }
    st.assembling = cur
  end
  if cur.n ~= msg.n or cur.list[msg.i] ~= nil then return false end
  cur.list[msg.i], cur.got = msg.part, cur.got + 1
  st.parts = st.parts + 1
  if cur.got < cur.n then return true end
  st.assembling = nil
  local text = table.concat(cur.list)
  local cut = text:find("\0", 1, true)
  local head, value, err
  if cut then
    head, err = GraphCodec.decode(text:sub(1, cut - 1))
    if head then value, err = GraphCodec.decode(text:sub(cut + 1)) end
  else
    err = "no envelope"
  end
  if type(head) ~= "table" or type(value) ~= "table" or not Messages.validResourceName(head.map)
    or type(value.GameState) ~= "table" or type(value.CurrentRun) ~= "table" then
    st.errors, st.error = st.errors + 1, "state " .. msg.id .. ": " .. tostring(err or "incomplete")
    return nil
  end
  st.ready = { id = cur.id, head = head, value = value, bytes = #text }
  st.states = st.states + 1
  return true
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
  out[#out + 1] = ("hubLocal mode=%s installed=%s map=%s kind=%s localHub=%s installs=%d leaves=%d parts=%d states=%d ready=%s errors=%d error=%s"):format(
    st.mode, tostring(st.installedId or "none"), tostring(st.map or "none"), tostring(st.kind or "none"),
    type(hub) == "table" and tostring(hub.Name) or "none", st.installs, st.leaves, st.parts, st.states,
    st.ready and (st.ready.id .. ":" .. st.ready.bytes .. "B") or "none", st.errors,
    st.error and tostring(st.error):gsub("%s", "_"):sub(1, 160) or "none")
end

return HubLocal
