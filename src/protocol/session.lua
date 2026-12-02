local Presence = import("protocol/presence.lua")

local Session = {}
Session.STATE_SCHEMA = 2 -- resident state schema (src/reload.lua): session slots; 2: slot.presence replaced slot.connected (D080)

Session.MAX_PLAYERS = 4
-- serve: the authority, a dedicated server that sits nobody; play: a player
-- (D048/D049, D060-5: there is no authority that is also a seat).
Session.ROLES = {
  serve = true,
  play = true,
}

function Session.validSeat(value, maxPlayers)
  return type(value) == "number" and value >= 1 and value <= (maxPlayers or 9007199254740991)
    and value % 1 == 0
end

function Session.capacity(session)
  return session.maxPlayers or Session.MAX_PLAYERS
end

function Session.new(role, maxPlayers)
  if not Session.ROLES[role] then
    error("unknown role " .. tostring(role))
  end
  if maxPlayers == nil then
    maxPlayers = Session.MAX_PLAYERS
  end
  assert(Session.validSeat(maxPlayers), "invalid maxPlayers")
  return {
    role = role,
    slots = {},
    maxPlayers = maxPlayers,
  }
end

function Session.isAuthority(session)
  return session.role == "serve"
end

function Session.loadsClient(session)
  return session.role == "play"
end

function Session.count(session)
  local count = 0
  for _ in pairs(session.slots) do
    count = count + 1
  end
  return count
end

function Session.findSeat(session, name)
  for index, slot in pairs(session.slots) do
    if slot.name == name then
      return index
    end
  end
end

-- D080: a seat's online state is its presence record (protocol/presence.lua),
-- the one state every consumer reads. The slot has no `connected` field:
-- reading it raises, so code written against the old field fails loudly.
local SLOT = {
  __index = function(_, key)
    if key == "connected" then error("slot.connected was removed (D080): use Session.online/slotOnline/onlineSeats", 2) end
  end,
  __newindex = function(slot, key, value)
    if key == "connected" then error("slot.connected was removed (D080): use Session.release/join", 2) end
    rawset(slot, key, value)
  end,
}

-- A seat record outside a session roster (a play client's local pad seat, tests).
function Session.newSlot(name, now)
  return setmetatable({ name = name, presence = Presence.join(nil, now), connectionGeneration = 1 }, SLOT)
end

function Session.slotOnline(slot)
  return slot ~= nil and Presence.online(slot.presence)
end

function Session.online(session, seat)
  return Session.slotOnline(session.slots[seat])
end

-- The online seats (online or suspect), sorted.
function Session.onlineSeats(session)
  local seats = {}
  for seat, slot in pairs(session.slots) do
    if Session.slotOnline(slot) then seats[#seats + 1] = seat end
  end
  table.sort(seats)
  return seats
end

-- D087 (user): who may take a seat now. A name the roster holds reconnects
-- at any time; a new identity is seated only while the team is at the
-- crossroads, or in a brand-new world (no H2T restore, no identity on record
-- in the world, never saved: the first arrivals form the team). Otherwise it
-- is held (queued) until one of these holds. facts (the authority's game):
--   known   the host world has this identity on record (D083 restore, a save)
--   hub     the authority is at the crossroads (Hub_Main / Hub_PreRun)
--   fresh   a brand-new world
--   loading the authority has no world yet
-- Returns how ("known" | "hub" | "fresh-world") or nil and the queue reason.
function Session.admit(session, name, facts)
  facts = facts or {}
  if Session.findSeat(session, name) or facts.known then return "known" end
  if facts.loading then return nil, "loading" end
  if facts.hub then return "hub" end
  if facts.fresh then return "fresh-world" end
  return nil, "night"
end

-- A seat stays with the name that took it, including across a disconnect.
-- now: the clock of the join (presence since), optional.
function Session.join(session, name, seatId, now)
  if type(name) ~= "string" or name == "" then
    return nil, "name required"
  end
  local maxPlayers = Session.capacity(session)
  if seatId ~= nil and not Session.validSeat(seatId, maxPlayers) then
    return nil, "invalid seat"
  end
  local reserved = Session.findSeat(session, name)
  if reserved then
    if seatId ~= nil and seatId ~= reserved then
      return nil, "name reserved at another seat"
    end
    local slot = session.slots[reserved]
    if not Session.slotOnline(slot) then
      slot.connectionGeneration = (slot.connectionGeneration or 1) + 1
    end
    Presence.join(slot.presence, now)
    return reserved, "rejoined"
  end
  if seatId then
    if session.slots[seatId] then
      return nil, "seat occupied"
    end
  else
    seatId = 1
    while seatId <= maxPlayers and session.slots[seatId] do
      seatId = seatId + 1
    end
    if seatId > maxPlayers then
      return nil, "full"
    end
  end
  session.slots[seatId] = Session.newSlot(name, now)
  return seatId, "joined"
end

-- The seat goes offline: its connection closed (reason "closed", the default)
-- or an explicit offline ("offline-msg"). A seat already offline keeps the
-- reason that took it offline (heartbeat-timeout before the server's close).
function Session.release(session, index, reason, now)
  local slot = session.slots[index]
  if not slot then
    return false
  end
  Presence.leave(slot.presence, reason or "closed", now)
  return true
end

-- Frees a seat when its first join fails. A disconnect uses release instead.
function Session.drop(session, index)
  if not session.slots[index] then
    return false
  end
  session.slots[index] = nil
  return true
end

return Session
