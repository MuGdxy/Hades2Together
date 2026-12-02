-- tools/dual/god.lua: dual god on/off per seat and the hold/release used by dual enter.
--   texlua tests/dual_god.lua
local God = assert(loadfile("tools/dual/god.lua"))()

local function eq(actual, expected, label)
  if actual ~= expected then
    error((label or "assert") .. ": expected " .. tostring(expected) .. ", got " .. tostring(actual), 2)
  end
end

-- Stock semantics of CombatLogic.lua SetUnitInvulnerable / SetUnitVulnerable.
local vulnerableCalls = 0
local g = {}
function g.SetUnitInvulnerable(unit, flag)
  unit.InvulnerableFlags = unit.InvulnerableFlags or {}
  unit.InvulnerableFlags[flag] = true
  unit.engineInvulnerable = true
end
function g.SetUnitVulnerable(unit, flag)
  vulnerableCalls = vulnerableCalls + 1
  unit.InvulnerableFlags = unit.InvulnerableFlags or {}
  unit.InvulnerableFlags[flag] = nil
  if next(unit.InvulnerableFlags) == nil then unit.engineInvulnerable = false end
end

local host = { ObjectId = 40000, Health = 30 }
local guest = { ObjectId = 1000001, Health = 25 }
g.CurrentRun = { Hero = host }
local game = { session = { slots = { [1] = {}, [2] = {} } } }
function game:BoundGuestUnit(seat) return seat == 2 and guest or nil end
-- No host seat: every seat's hero through Game:SeatHero (seat 1 has the stock unit).
function game:SeatHero(seat) if seat == 1 then return host end return self:BoundGuestUnit(seat) end

local state = God.new()
eq(God.line(state, g, game), "seat1=off:30 seat2=off:25")

-- On for seat 2: stock flag set, HP locked against damage.
eq(#God.set(state, g, game, 2, true), 1)
eq(guest.InvulnerableFlags[God.FLAG], true)
eq(guest.engineInvulnerable, true)
guest.Health = 10
God.update(state, g, game)
eq(guest.Health, 25, "HP lock")
host.Health = 20
God.update(state, g, game)
eq(host.Health, 20, "seat 1 untouched")
eq(God.line(state, g, game), "seat1=off:20 seat2=on:25")

-- A new room binds a new unit: the flag follows it and the old one is released.
local nextGuest = { ObjectId = 1000002, Health = 30 }
local oldGuest = guest
guest = nextGuest
God.update(state, g, game)
eq(oldGuest.InvulnerableFlags[God.FLAG], nil, "old unit released")
eq(nextGuest.InvulnerableFlags[God.FLAG], true, "new unit protected")
nextGuest.Health = 1
God.update(state, g, game)
eq(nextGuest.Health, 30)

-- Off keeps other stock invulnerability sources.
nextGuest.InvulnerableFlags.Dash = true
God.set(state, g, game, 2, false)
eq(nextGuest.InvulnerableFlags[God.FLAG], nil)
eq(nextGuest.engineInvulnerable, true, "other flag still protects")
nextGuest.Health = 5
God.update(state, g, game)
eq(nextGuest.Health, 5, "no lock when off")
nextGuest.InvulnerableFlags.Dash = nil

-- dual enter: hold turns every seat on, release restores the previous state.
host.Health = 30
God.set(state, g, game, 1, true)
God.push(state, g, game)
eq(God.line(state, g, game), "seat1=on:30 seat2=on:5")
God.push(state, g, game) -- a second hold does not overwrite the saved state
God.pop(state, g, game)
eq(God.line(state, g, game), "seat1=on:30 seat2=off:5", "restored to before hold")
eq(nextGuest.InvulnerableFlags[God.FLAG], nil)
eq(host.InvulnerableFlags[God.FLAG], true)
God.pop(state, g, game) -- release without hold is a no-op
eq(God.line(state, g, game), "seat1=on:30 seat2=off:5")

-- all off.
God.set(state, g, game, "all", false)
eq(God.line(state, g, game), "seat1=off:30 seat2=off:5")
eq(host.InvulnerableFlags[God.FLAG], nil)
print("dual_god: ok")
