-- tools/dual/hits.lua: per-seat hit attribution around the stock DamageEnemy.
--   texlua tests/dual_hits.lua
local Hits = assert(loadfile("tools/dual/hits.lua"))()

local function eq(actual, expected, label)
  if actual ~= expected then
    error((label or "assert") .. ": expected " .. tostring(expected) .. ", got " .. tostring(actual), 2)
  end
end

-- Stock semantics of DamageEnemy (CombatLogic.lua:1516-1522): Health drops
-- by triggerArgs.DamageAmount, clamped at 0.
local stockCalls = 0
local g = {}
function g.DamageEnemy(victim, args)
  stockCalls = stockCalls + 1
  victim.Health = math.max(0, victim.Health - (args.DamageAmount or 0))
  return "stock", 7
end

local host = { ObjectId = 40000 }
local guest = { ObjectId = 1000001 }
g.CurrentRun = { Hero = host }
local game = { hostSeat = 1, session = { slots = { [1] = {}, [2] = {} } } }
function game:BoundGuestUnit(seat) return seat == 2 and guest or nil end

eq(Hits.seatOf(game, g, 40000), 1, "host hero")
eq(Hits.seatOf(game, g, 1000001), 2, "guest unit")
eq(Hits.seatOf(game, g, 555), 0, "other attacker")
eq(Hits.seatOf(game, g, nil), 0, "no attacker")

local lines, now = {}, 100
local state = Hits.new()
eq(Hits.install(state, g, function() return game end, function() return now end, function(l) lines[#lines + 1] = l end), true)
eq(Hits.install(state, g, function() return game end, function() return now end, function() end), false, "idempotent")

-- Seat 1 hit by AttackerId, original return values passed through.
local brawler = { ObjectId = 501, Name = "Brawler", Health = 50 }
local a, b = g.DamageEnemy(brawler, { AttackerId = 40000, DamageAmount = 20, SourceWeapon = "WeaponStaffSwing" })
eq(a, "stock"); eq(b, 7); eq(stockCalls, 1); eq(brawler.Health, 30)
eq(lines[1], "hit\t100.000000\t1\t40000\t501\tBrawler\t20\tWeaponStaffSwing\t0")

-- Seat 2 via AttackerTable only; the kill flag when Health reaches 0.
now = 101.5
g.DamageEnemy(brawler, { AttackerTable = guest, DamageAmount = 45, SourceProjectile = "ProjectileStaffSwing3" })
eq(brawler.Health, 0)
eq(lines[2], "hit\t101.500000\t2\t1000001\t501\tBrawler\t30\tProjectileStaffSwing3\t1")

-- No Health drop (e.g. a blocked hit): no line. Unknown attacker: seat 0.
g.DamageEnemy({ ObjectId = 502, Name = "Wringer", Health = 10 }, { AttackerId = 40000, DamageAmount = 0 })
eq(#lines, 2, "zero damage")
g.DamageEnemy({ ObjectId = 503, Name = "Wringer", Health = 10 }, { AttackerId = 9, DamageAmount = 2.5 })
eq(lines[3], "hit\t101.500000\t0\t9\t503\tWringer\t2.50\t-\t0")

-- A failing sink or record does not break the stock call.
local broken = Hits.new()
local g2 = { DamageEnemy = g.DamageEnemy }
Hits.install(broken, g2, function() error("boom") end, function() return 0 end, function() end)
local v = { ObjectId = 504, Name = "X", Health = 5 }
eq(select(1, g2.DamageEnemy(v, { AttackerId = 40000, DamageAmount = 1 })), "stock")
eq(v.Health, 4); eq(broken.errors, 1)

eq(Hits.line(state), "hits installed=true calls=5 hits=4 errors=0") -- g2 wraps the first wrapper
print("dual_hits ok")
