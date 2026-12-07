-- Players carry their own state in and out (D088, user decision; the closure
-- is multiplayer/closure.lua, docs/scale.md §8). Authority only. Part of the
-- Game class (hack/game.lua).
--
--   leave: the seat's personal closure (its partition now, without world
--          entries) goes to that player's window only; the window writes it to
--          its H2T closure file (client/closure_file.lua). No world or main
--          story state leaves.
--   join:  a closure the window brings is stripped to the personal partition
--          (world keys, story keys, main story records dropped by the perseat
--          partition table) and written over this identity's personal record
--          in the world through the one write entry (Game:SeatPersonalApply);
--          without one the world's record stands; a brand-new identity clones
--          an online player (hack/seat_personal.lua; `clone` picks whom).

local Closure = import("multiplayer/closure.lua")
local SeatContext = import("hack/seat_context.lua")
local Personal = import("hack/seat_personal.lua")
local Session = import("protocol/session.lua")

local Part = { methods = {} }
local Game = Part.methods

function Game:ClosureState()
  self.closureLink = self.closureLink or { seats = {}, nextId = 1 }
  return self.closureLink
end

local function personalState(self)
  local s = self:SeatContext()
  if not (s and s.personal and SeatContext.active(s)) then return nil, "seat context is off (no per-seat partitions)" end
  if not Personal.attach(s.personal, rom.game) then return nil, "no GameState" end
  return s.personal
end

local function record(self, seat)
  local st = self:ClosureState()
  st.seats[seat] = st.seats[seat] or { sent = 0, adopted = 0 }
  return st.seats[seat]
end

-- The seat's closure as transport parts: id, { part, ... }, or nil and why.
function Game:ClosureParts(seat)
  local P, why = personalState(self)
  if not P then return nil, why end
  local id = Personal.identity(P, seat)
  local doc = Closure.make(id, Personal.partition(P, rom.game, seat).GameState, os.time())
  local text = Closure.encode(doc)
  local st = self:ClosureState()
  local cid = st.nextId
  st.nextId = cid + 1
  local rec = record(self, seat)
  rec.sent, rec.lastSent = rec.sent + 1, { id = cid, identity = id, bytes = #text, digest = doc.digest }
  return cid, Closure.parts(text)
end

-- A closure the seat's window brought (the whole text): stripped, then
-- written over this identity's personal record. Returns { applied, refused,
-- dropped, identity, digest } or nil and why.
function Game:AdoptClosure(seat, text)
  local doc, why = Closure.decode(text)
  local rec = record(self, seat)
  if not doc then rec.lastAdopt = { result = "refused", why = why }; return nil, why end
  local P, off = personalState(self)
  if not P then rec.lastAdopt = { result = "refused", why = off }; return nil, off end
  local personal, dropped = Closure.strip(doc.GameState)
  local current = Personal.partition(P, rom.game, seat).GameState
  local result, err = self:SeatPersonalApply(seat, Closure.ops(current, personal))
  if not result then rec.lastAdopt = { result = "refused", why = err }; return nil, err end
  if type(personal) == "table" and type(personal.PrimaryWeaponName) == "string"
    and type(self.EquipSeatPrimaryWeapon) == "function" and type(self.SeatHero) == "function" then
    local hero = self:SeatHero(seat)
    if type(hero) == "table" and type(hero.Weapons) == "table" and not hero.Weapons[personal.PrimaryWeaponName] then
      pcall(self.EquipSeatPrimaryWeapon, self, seat, personal.PrimaryWeaponName)
    end
  end
  rec.adopted = rec.adopted + 1
  rec.lastAdopt = { result = "adopted", identity = Personal.identity(P, seat), from = tostring(doc.identity),
    applied = result.applied, refused = #result.refused, dropped = #dropped, droppedKeys = dropped,
    digest = Personal.digest(P, rom.game, seat) }
  return { applied = result.applied, refused = #result.refused, dropped = #dropped, identity = rec.lastAdopt.identity }
end

-- clone <name> <seat|identity|random>: whom a brand-new identity copies
-- (D088-4; the default is a random online player, hack/seat_personal.lua).
function Game:CloneCommand(words)
  local req = words[#words] and words[#words]:match("^req=([%w_%-]+)$")
  local n = req and #words - 1 or #words
  local tail = req and (" req=" .. req) or ""
  if not self.session or not Session.isAuthority(self.session) then return "ERR clone requires the authority" .. tail end
  local name, from = words[2], words[3]
  if n ~= 3 or type(name) ~= "string" or type(from) ~= "string" then return "ERR usage: clone <name> <seat|identity|random>" .. tail end
  local P, why = personalState(self)
  if not P then return "ERR " .. why .. tail end
  local source = from
  local seat = tonumber(from)
  if seat then
    source = self.session.slots[seat] and self.session.slots[seat].name
    if not source then return "ERR seat " .. from .. " is not in the roster" .. tail end
  end
  P.cloneFrom = P.cloneFrom or {}
  P.cloneFrom[name] = source ~= "random" and source or nil
  return ("OK clone %s from=%s"):format(name, source) .. tail
end

-- closure seat=<s> sent=<n> lastSent=<id>:<identity>:<bytes>:<digest> adopted=<n>
-- lastAdopt=<result>:<identity><<doc identity>:applied=<n>:refused=<n>:dropped=<n>:<digest|why> dropped=<keys>
function Game:ClosureLines()
  local st = self:ClosureState()
  local seats, lines = {}, {}
  for seat in pairs(st.seats) do seats[#seats + 1] = seat end
  table.sort(seats)
  for _, seat in ipairs(seats) do
    local r = st.seats[seat]
    local s, a = r.lastSent, r.lastAdopt
    lines[#lines + 1] = ("closure seat=%d sent=%d lastSent=%s adopted=%d lastAdopt=%s dropped=%s"):format(seat, r.sent,
      s and ("%d:%s:%d:%s"):format(s.id, tostring(s.identity):gsub("[%s:]", "_"), s.bytes, s.digest) or "none", r.adopted,
      not a and "none" or a.result == "adopted" and ("adopted:%s<%s:applied=%d:refused=%d:dropped=%d:%s"):format(
        tostring(a.identity):gsub("[%s:<]", "_"), tostring(a.from):gsub("[%s:<]", "_"), a.applied, a.refused, a.dropped, a.digest)
        or ("refused:" .. tostring(a.why):gsub("%s", "_")),
      a and a.droppedKeys and #a.droppedKeys > 0 and table.concat(a.droppedKeys, ","):gsub("%s", "_"):sub(1, 400) or "none")
  end
  return lines
end

return Part
