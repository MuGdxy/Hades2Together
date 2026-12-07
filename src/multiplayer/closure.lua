-- A player's personal closure (D088, user decision): the complete,
-- self-consistent copy of one player's personal partition, which the player
-- carries in and out of a session. The partition is the perseat one
-- (multiplayer/seat_state.lua SeatState.extract): the personal top-level keys of
-- GameState under their retail field names and paths, split tables with their
-- personal entries only (no story keys, tools or main story records). The
-- night's records are not part of it. Pure data; hack/closure_link.lua moves
-- it between the authority and the player's window.
--
-- Document (gameplay/value_graph.lua text):
--   { kind = "h2tclosure", version = 1, identity = <name>, savedAt = <epoch>,
--     GameState = { <personal key> = value, ... }, digest = SeatState.digest(GameState) }
local SeatState = import("multiplayer/seat_state.lua")
local Graph = import("gameplay/value_graph.lua")

local Closure = { KIND = "h2tclosure", VERSION = 1, PART_BYTES = 48 * 1024 }

-- The personal partition of a GameState-shaped table (anything else dropped)
-- and what was dropped: { "<key>" | "<key>.<entry>", ... } sorted.
function Closure.strip(gs)
  local personal = SeatState.extract(type(gs) == "table" and gs or {}, nil).GameState
  local dropped = {}
  for key, value in pairs(type(gs) == "table" and gs or {}) do
    local kept = personal[key]
    if kept == nil and value ~= nil then
      dropped[#dropped + 1] = tostring(key)
    elseif type(value) == "table" and type(kept) == "table" then
      local row = SeatState.GAME[key]
      if row and row.split then
        for entry in pairs(value) do
          if kept[entry] == nil then dropped[#dropped + 1] = tostring(key) .. "." .. tostring(entry) end
        end
      end
    end
  end
  table.sort(dropped)
  return personal, dropped
end

-- A closure of identity `id` from a GameState-shaped table (stripped first).
function Closure.make(id, gs, savedAt)
  local personal = Closure.strip(gs)
  return { kind = Closure.KIND, version = Closure.VERSION, identity = id, savedAt = savedAt,
    GameState = personal, digest = SeatState.digest(personal) }
end

function Closure.encode(doc) return (Graph.encode(doc)) end

-- doc or nil and why (wrong kind/version, digest mismatch).
function Closure.decode(text)
  if type(text) ~= "string" or text == "" then return nil, "empty" end
  local ok, doc, _, version = pcall(Graph.decode, text)
  if not ok or type(doc) ~= "table" then return nil, "unreadable" end
  if version ~= Graph.VERSION then return nil, "old format (h2t-graph " .. tostring(version) .. ")" end
  if doc.kind ~= Closure.KIND or doc.version ~= Closure.VERSION or type(doc.GameState) ~= "table" then
    return nil, "not a closure"
  end
  if SeatState.digest(doc.GameState) ~= doc.digest then return nil, "digest mismatch" end
  return doc
end

-- The write ops (hack/seat_personal.lua Personal.applyOps, the one write entry
-- into a seat's partition) that overwrite the seat's personal GameState with
-- `personal`: every key the closure carries is replaced, a whole value per
-- plain key, entry by entry for split tables (set what the closure has,
-- delete the seat's personal entries it does not). A key the closure does not
-- carry keeps the world's value: a complete closure carries every key, and a
-- partial one (an older H2T version, a hand-made file) must never leave retail
-- without a table it expects (live run 1: a 3-key closure deleted the rest and
-- retail AudioLogic failed on the missing LastPlayedRandomLines).
function Closure.ops(current, personal)
  local ops = {}
  current = type(current) == "table" and current or {}
  for _, key in ipairs(SeatState.personalKeys("GameState")) do
    local row = SeatState.GAME[key]
    local want, have = personal[key], current[key]
    if want ~= nil then
      if row.split and type(want) == "table" then
        for entry, value in pairs(want) do
          ops[#ops + 1] = { op = "set", path = { "GameState", key, entry }, value = value }
        end
        for entry in pairs(type(have) == "table" and have or {}) do
          if want[entry] == nil then ops[#ops + 1] = { op = "del", path = { "GameState", key, entry } } end
        end
      elseif not row.split then
        ops[#ops + 1] = { op = "set", path = { "GameState", key }, value = want }
      end
    end
  end
  return ops
end

-- Transport parts of a text (each under the frame limit) and their assembly.
function Closure.parts(text, size)
  size = size or Closure.PART_BYTES
  local out = {}
  for i = 1, math.max(1, #text), size do out[#out + 1] = text:sub(i, i + size - 1) end
  return out
end

-- buffer: { id, n, got = {}, count } ; adds part i of n; returns the text once complete.
function Closure.receive(buffer, id, i, n, s)
  if buffer.id ~= id then buffer.id, buffer.n, buffer.got, buffer.count = id, n, {}, 0 end
  if buffer.n ~= n or i < 1 or i > n or type(s) ~= "string" then return nil, "bad part" end
  if buffer.got[i] == nil then buffer.got[i] = s; buffer.count = buffer.count + 1 end
  if buffer.count < n then return nil end
  local text = table.concat(buffer.got, "", 1, n)
  buffer.id, buffer.got, buffer.count = nil, {}, 0
  return text
end

return Closure
