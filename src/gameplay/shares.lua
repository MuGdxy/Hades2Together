-- Room reward shares: the one per-seat record of a room reward (D001/D025,
-- D049, D062; lead decision: one share model for every room reward). Pure:
-- no game calls.
--
-- One record per reward the room drops, kept on the loaded room
-- (load.shares). Every seat has its own share of it; retail rolls and grants
-- each share in that seat's context (hack/stock_boon.lua for a boon,
-- hack/seat_use.lua for every other reward). Fields every record has:
--   share       "boon" (a god's boon: per-seat options and receipt,
--               gameplay/boon.lua) | "pickup" (any other room reward: hammer,
--               pom, consumables)
--   kind        the retail reward name (ApolloUpgrade, WeaponUpgrade,
--               MaxHealthDrop ...)
--   id          the record id (a boon's opportunity id, the room-scoped
--               boon/<room>/<id>/<round> of the boon messages)
--   object      the world object standing for the reward now (retail may
--               leave a copy for the next seat); firstId the first one
--   seats       [seat] = { consumed = <what the seat got>, ... }
--   order       the seats in the order they took their share
--   firstClaim  the first seat that took its share: it does the world part
--               (the room's requirement, the exits)
-- byId maps every world object id the reward stood as to its record.
local Shares = {}

function Shares.registry(load)
  load.shares = load.shares or { list = {}, byId = {} }
  return load.shares
end

-- A new record of `share` for `object` (fields merged in), registered.
function Shares.new(load, share, object, fields)
  local reg = Shares.registry(load)
  local record = { share = share, kind = object and object.Name, object = object,
    firstId = object and object.ObjectId, seats = {}, order = {} }
  for key, value in pairs(fields or {}) do record[key] = value end
  reg.list[#reg.list + 1] = record
  if object and object.ObjectId ~= nil then reg.byId[object.ObjectId] = record end
  return record
end

-- The record a world object id stands for, or nil.
function Shares.find(load, id)
  local reg = load and load.shares
  return reg and id ~= nil and reg.byId[id] or nil
end

-- Records of this room (of one share kind when given), oldest first.
function Shares.list(load, share)
  local out = {}
  for _, record in ipairs(load and load.shares and load.shares.list or {}) do
    if share == nil or record.share == share then out[#out + 1] = record end
  end
  return out
end

-- A copy retail left for the next seat now stands for the record.
function Shares.adopt(load, record, object)
  Shares.registry(load).byId[object.ObjectId] = record
  record.object = object
  record.copies = (record.copies or 0) + 1
end

function Shares.taken(record, seat)
  local entry = record.seats[seat]
  return entry ~= nil and entry.consumed ~= nil
end

-- Records that `seat` took its share (got `what`). Returns whether it was
-- the reward's first claim.
function Shares.claim(record, seat, what)
  record.seats[seat] = record.seats[seat] or {}
  record.seats[seat].consumed = record.seats[seat].consumed or what or true
  for _, other in ipairs(record.order) do
    if other == seat then return false end
  end
  record.order[#record.order + 1] = seat
  if record.firstClaim == nil then
    record.firstClaim = seat
    return true
  end
  return false
end

-- Takes a claim back (the retail use could not start).
function Shares.unclaim(record, seat)
  record.seats[seat] = nil
  for i = #record.order, 1, -1 do
    if record.order[i] == seat then table.remove(record.order, i) end
  end
  if record.firstClaim == seat then record.firstClaim = record.order[1] end
end

-- The seats of `seats` (sorted list) that have not taken their share.
function Shares.waiting(record, seats, except)
  local out = {}
  for _, seat in ipairs(seats) do
    if seat ~= except and not Shares.taken(record, seat) then out[#out + 1] = seat end
  end
  return out
end

-- One readback row. stands: the world object still exists.
function Shares.row(record, stands)
  return ("share share=%s kind=%s id=%s first=%s object=%s taken=%s firstClaim=%s copies=%d stands=%s"):format(
    tostring(record.share), tostring(record.kind), tostring(record.id), tostring(record.firstId),
    tostring(record.object and record.object.ObjectId), #record.order > 0 and table.concat(record.order, ",") or "none",
    tostring(record.firstClaim or "none"), record.copies or 0, tostring(stands))
end

return Shares
