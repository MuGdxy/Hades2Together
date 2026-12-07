-- Room reward shares: the one per-seat record of a room reward (D001/D025,
-- D049, D062; lead decision: one share model for every room reward). Pure:
-- no game calls.
--
-- One record per reward the room drops, kept on the loaded room
-- (load.shares). Every seat has its own share of it; retail rolls and grants
-- each share in that seat's context (hack/stock_boon.lua for loot,
-- hack/seat_use.lua for consumables). Fields every record has:
--   share       "loot" (a boon, hammer or pom: per-seat options and receipt,
--               multiplayer/boon.lua, chosen with `reward choose`) | "pickup"
--               (a consumable room reward)
--   kind        the retail reward name (ApolloUpgrade, WeaponUpgrade,
--               MaxHealthDrop ...)
--   id          the record id (a boon's opportunity id, the room-scoped
--               boon/<room>/<id>/<round> of the boon messages)
--   object      the world object standing for the reward; firstId its id
--   seats       [seat] = { consumed = <what the seat got>, ... }
--   order       the seats in the order they took their share
--   firstClaim  the first seat that took its share: it does the world part
--               (the room's requirement, the exits)
--   kinds       [seat] = the reward kind of that seat's share when retail
--               decided it per seat (lead 1B: the PerfectClear consolation,
--               a challenge switch's drops, evaluated in each seat's context,
--               hack/reward_kinds.lua); Shares.NONE: the seat has no share;
--               nil: every seat's share is `kind`
-- byId maps the reward's world object id to its record. decisions[encounter]
-- holds per-seat kinds decided before the reward's record exists.
local Shares = {}

-- The kind of a seat that has no share of a reward (retail gave its hero
-- nothing: a challenge switch's drops after that seat took damage).
Shares.NONE = "none"

function Shares.registry(load)
  load.shares = load.shares or { list = {}, byId = {} }
  return load.shares
end

-- Per-seat kinds retail decided for the reward `encounter` drops (lead 1B):
-- kinds[seat] = the kind of that seat's share. The next record of that
-- encounter's reward takes them (Shares.new with fields.encounter).
function Shares.decide(load, encounter, kinds)
  local reg = Shares.registry(load)
  reg.decisions = reg.decisions or setmetatable({}, { __mode = "k" })
  reg.decisions[encounter] = { kinds = kinds }
end

-- The kinds decided for `encounter`'s reward, bound to `object` (the first
-- object that asks is the reward; another object gets nil).
function Shares.decided(load, encounter, object)
  local reg = load and load.shares
  local decision = reg and reg.decisions and encounter ~= nil and reg.decisions[encounter]
  if not decision or object == nil then return nil end
  decision.object = decision.object or object
  if decision.object ~= object then return nil end
  return decision.kinds
end

-- A new record of `share` for `object` (fields merged in), registered.
-- fields.encounter: the encounter whose reward this is (takes its decided kinds).
function Shares.new(load, share, object, fields)
  local reg = Shares.registry(load)
  local record = { share = share, kind = object and object.Name, object = object,
    firstId = object and object.ObjectId, seats = {}, order = {} }
  for key, value in pairs(fields or {}) do record[key] = value end
  if record.kinds == nil and record.encounter ~= nil then
    record.kinds = Shares.decided(load, record.encounter, object)
  end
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

-- The kind of `seat`'s share: what it gets when it takes it.
function Shares.kind(record, seat)
  return record.kinds and record.kinds[seat] or record.kind
end

-- Whether `seat`'s share is another kind than the world object (it takes
-- its own kind, the object stays the others').
function Shares.otherKind(record, seat)
  return Shares.kind(record, seat) ~= record.kind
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

-- The seats of `seats` (sorted list) that have a share and have not taken it.
function Shares.waiting(record, seats, except)
  local out = {}
  for _, seat in ipairs(seats) do
    if seat ~= except and not Shares.taken(record, seat) and Shares.kind(record, seat) ~= Shares.NONE then
      out[#out + 1] = seat
    end
  end
  return out
end

-- "seat:kind,..." of the per-seat kinds, or "all" (every share is `kind`).
function Shares.kindsText(kinds)
  local seats = {}
  for seat in pairs(kinds or {}) do seats[#seats + 1] = seat end
  if #seats == 0 then return "all" end
  table.sort(seats)
  for i, seat in ipairs(seats) do seats[i] = seat .. ":" .. tostring(kinds[seat]) end
  return table.concat(seats, ",")
end

-- One readback row. stands: the world object still exists.
function Shares.row(record, stands)
  local got = {}
  for _, seat in ipairs(record.order) do
    got[#got + 1] = seat .. ":" .. tostring(record.seats[seat] and record.seats[seat].consumed)
  end
  return ("share share=%s kind=%s id=%s object=%s taken=%s firstClaim=%s stands=%s kinds=%s got=%s"):format(
    tostring(record.share), tostring(record.kind), tostring(record.id),
    tostring(record.object and record.object.ObjectId), #record.order > 0 and table.concat(record.order, ",") or "none",
    tostring(record.firstClaim or "none"), tostring(stands), Shares.kindsText(record.kinds),
    #got > 0 and table.concat(got, ",") or "none")
end

return Shares
