-- The Crossroads local mode on the authority (D068/D069, docs/research/hub-local.md
-- §0, §2). Part of the Game class (hack/game.lua).
--
-- While the authority's loaded room is a hub map and no sync point is running,
-- the room is in local mode: every seat runs its own Crossroads in its own
-- process (client/hub_local.lua) from a state the authority sends once
-- (hubState), and the authority keeps the world and arbitrates. snap2 marks
-- the room mode = "local" (hack/world_view.lua).
--
-- What a seat installs (§2.2):
--   entry  the state at the hub's death load, before the retail StartDeathLoop
--          ran (captured by the hook below): the seat's process runs the
--          same retail StartDeathLoop itself (its return presentation and
--          records), so both sides end with the same records;
--   resume the current state with the hub session globals set: the seat's
--          retail hub load takes DeathAreaRoomTransition (a seat that joins
--          or reconnects in the hub, or comes back after a sync point).
-- Each seat installs the world plus its own personal partition (H1; perseat's
-- gameplay/seat_state.lua and hack/seat_personal.lua): world keys by
-- reference (shared tables stay shared in the value graph), the seat's
-- personal keys as its own copies, and a split table (Resources, TextLinesRecord
-- ...) as one plain table of the world entries and the seat's entries. With
-- no personal partition attached (seat context off) the whole state is sent.

local GraphCodec = import("protocol/graph_codec.lua")
local SeatState = import("gameplay/seat_state.lua")
local Personal = import("hack/seat_personal.lua")
local HubRoom = import("hack/hub_room.lua")
local Messages = import("protocol/messages.lua")

local Part = { methods = {} }
local Game = Part.methods

function Game:HubLocalState()
  self.hubLocal = self.hubLocal or { serial = 0, entries = 0, built = 0, sent = {}, errors = 0 }
  return self.hubLocal
end

-- The hub map of the loaded room, when it is in local mode; else nil.
function Game:HubMode()
  local g = rom.game
  local room = self:ActiveRoom(g)
  if not room or not HubRoom.isMap(g, room.Name) then return nil end
  local st = self:HubLocalState()
  if st.syncPoint then return nil end
  return "local", room.Name
end

-- Raw iteration of a seat table (it may carry perseat's forwarding metatable).
local function entries(t)
  local mt = getmetatable(t)
  if mt and mt.__pairs then return mt.__pairs(t) end
  return next, t, nil
end

-- The retail-shaped GameState/CurrentRun seat `seat` installs (see the header).
function Game:HubSeatView(seat)
  local g = rom.game
  local s = self.seatContext
  local P = s and s.personal
  if not P or not P.attached or P.gs ~= g.GameState then
    return { GameState = g.GameState, CurrentRun = g.CurrentRun }, "whole"
  end
  local personal = Personal.partition(P, g, seat)
  local view = {}
  for _, root in ipairs({ "GameState", "CurrentRun" }) do
    local src, out = g[root], {}
    for k, v in entries(src) do out[k] = v end
    for key, value in pairs(personal[root] or {}) do
      local _, _, row = SeatState.classify(root .. "." .. key)
      if row and row.split and type(value) == "table" then
        local only = {}
        only[root] = { [key] = src[key] }
        local world = SeatState.worldOf(only.GameState, only.CurrentRun)[root][key]
        local merged = type(world) == "table" and world or {}
        for k, v in pairs(value) do merged[k] = v end
        out[key] = merged
      else
        out[key] = value
      end
    end
    view[root] = out
  end
  return view, "seat"
end

local function sessionNames(g)
  local current, previous = g.CurrentHubRoom, g.PreviousDeathAreaRoom
  return { current = type(current) == "table" and current.Name or nil,
    previous = type(previous) == "table" and previous.Name or nil }
end

-- Registry hook (owner "hubLocal"): the retail StartDeathLoop of a hub load
-- (DeathLoopLogic.lua:268-287, the hub's OnLoadEvents after a death). The
-- state before it runs is the hub's entry state.
function Game:ObserveDeathLoop(nextFn, source, args, ...)
  local g = rom.game
  local st = self:HubLocalState()
  -- Each seat's view now (the online seats; a seat that comes later resumes).
  local texts = {}
  for seat, slot in pairs(self.session and self.session.slots or {}) do
    if slot.connected then
      local ok, text = pcall(function() return GraphCodec.encode((self:HubSeatView(seat))) end)
      if ok then texts[seat] = text else st.errors, st.lastError = st.errors + 1, "entry " .. seat .. ": " .. tostring(text) end
    end
  end
  st.entries = st.entries + 1
  st.entry = { texts = texts, load = g.SessionState and g.SessionState.MapLoads, run = g.CurrentRun, session = sessionNames(g) }
  return nextFn(source, args, ...)
end

function Game:HubLocalHooks()
  return { { "StartDeathLoop", function(nextFn, ...) return self:ObserveDeathLoop(nextFn, ...) end } }
end

-- The state a seat installs now (see the header), as hubState parts.
-- Returns the parts (Messages.hubState list) or nil and why.
function Game:HubStateParts(seat)
  local g = rom.game
  local mode, map = self:HubMode()
  if mode ~= "local" then return nil, "not in local mode" end
  if type(g.GameState) ~= "table" or type(g.CurrentRun) ~= "table" then return nil, "no run" end
  local st = self:HubLocalState()
  local load = g.SessionState and g.SessionState.MapLoads
  local entry = st.entry
  local kind, body
  if entry and entry.load == load and entry.run == g.CurrentRun and entry.texts[seat] then
    kind, body = "entry", entry.texts[seat]
  else
    local ok, text = pcall(function() return GraphCodec.encode((self:HubSeatView(seat))) end)
    if not ok then
      st.errors, st.lastError = st.errors + 1, "resume: " .. tostring(text)
      return nil, st.lastError
    end
    kind, body = "resume", text
  end
  local session = kind == "entry" and entry.session or sessionNames(g)
  -- The envelope travels in front of the state: map, kind, hub session, seat.
  local head = GraphCodec.encode({ map = map, kind = kind, seat = seat,
    current = session.current, previous = session.previous })
  local text = head .. "\0" .. body
  st.serial = st.serial + 1
  local id, size = st.serial, Messages.HUB_STATE_PART
  local n = math.ceil(#text / size)
  if n > Messages.HUB_STATE_PARTS then return nil, "state too large: " .. #text .. " bytes" end
  local parts = {}
  for i = 1, n do parts[i] = Messages.hubState(id, i, n, text:sub((i - 1) * size + 1, i * size)) end
  st.built = st.built + 1
  st.last = { id = id, seat = seat, kind = kind, map = map, bytes = #text, parts = n }
  return parts
end

-- A seat's connection was sent the state for this hub load: the server does
-- not send it again until the next load or a new connection.
function Game:HubStateSent(seat, conn)
  local st = self:HubLocalState()
  local g = rom.game
  st.sent[seat] = { load = g.SessionState and g.SessionState.MapLoads, conn = conn, id = st.last and st.last.id }
end

function Game:HubStateDue(seat, conn)
  local mode = self:HubMode()
  if mode ~= "local" then return false end
  local g = rom.game
  local sent = self:HubLocalState().sent[seat]
  return not sent or sent.conn ~= conn or sent.load ~= (g.SessionState and g.SessionState.MapLoads)
end

function Game:HubLocalLines()
  local st = self:HubLocalState()
  local mode, map = self:HubMode()
  local sent = {}
  for seat, s in pairs(st.sent) do sent[#sent + 1] = ("%d:%s@%s"):format(seat, tostring(s.id), tostring(s.load)) end
  table.sort(sent)
  local last = st.last
  return { ("hubLocal mode=%s map=%s entries=%d built=%d sent=%s last=%s errors=%d error=%s"):format(
    tostring(mode or "view"), tostring(map or "none"), st.entries, st.built, #sent > 0 and table.concat(sent, ",") or "none",
    last and ("%d:%s:%s:%dB:%dp"):format(last.id, last.kind, last.map, last.bytes, last.parts) or "none",
    st.errors, st.lastError and tostring(st.lastError):gsub("%s", "_"):sub(1, 120) or "none") }
end

return Part
