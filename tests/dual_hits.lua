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
local game = { session = { slots = { [1] = {}, [2] = {} } } }
function game:BoundGuestUnit(seat) return seat == 2 and guest or nil end
-- No host seat: every seat's hero through Game:SeatHero (seat 1 has the stock unit).
function game:SeatHero(seat) if seat == 1 then return host end return self:BoundGuestUnit(seat) end

eq(Hits.seatOf(game, g, 40000), 1, "host hero")
eq(Hits.seatOf(game, g, 1000001), 2, "guest unit")
eq(Hits.seatOf(game, g, 555), 0, "other attacker")
eq(Hits.seatOf(game, g, nil), 0, "no attacker")

local lines, queuedLines, now = {}, {}, 100
local state = Hits.new()
-- textq lines (damage number queue) are checked on their own below.
local function sink(l) if l:find("^textq") then queuedLines[#queuedLines + 1] = l else lines[#lines + 1] = l end end
eq(Hits.install(state, g, function() return game end, function() return now end, sink), true)
eq(Hits.install(state, g, function() return game end, function() return now end, function() end), false, "idempotent")

-- Seat 1 hit by AttackerId, original return values passed through.
local brawler = { ObjectId = 501, Name = "Brawler", Health = 50 }
local a, b = g.DamageEnemy(brawler, { AttackerId = 40000, DamageAmount = 20, SourceWeapon = "WeaponStaffSwing" })
eq(a, "stock"); eq(b, 7); eq(stockCalls, 1); eq(brawler.Health, 30)
eq(lines[1], "hit\t100.000000\t1\t40000\t501\tBrawler\t20\tWeaponStaffSwing\t0\t-\t-\t0\t20")

-- Seat 2 via AttackerTable only; the kill flag when Health reaches 0.
now = 101.5
g.DamageEnemy(brawler, { AttackerTable = guest, DamageAmount = 45, SourceProjectile = "ProjectileStaffSwing3" })
eq(brawler.Health, 0)
eq(lines[2], "hit\t101.500000\t2\t1000001\t501\tBrawler\t30\tProjectileStaffSwing3\t1\t-\t-\t0\t45")

-- No Health drop (e.g. a blocked hit): no line. Unknown attacker: seat 0.
g.DamageEnemy({ ObjectId = 502, Name = "Wringer", Health = 10 }, { AttackerId = 40000, DamageAmount = 0 })
eq(#lines, 2, "zero damage")
g.DamageEnemy({ ObjectId = 503, Name = "Wringer", Health = 10 }, { AttackerId = 9, DamageAmount = 2.5 })
eq(lines[3], "hit\t101.500000\t0\t9\t503\tWringer\t2.50\t-\t0\t-\t-\t0\t2.5000")

-- A failing sink or record does not break the stock call.
local broken = Hits.new()
local g2 = { DamageEnemy = g.DamageEnemy }
Hits.install(broken, g2, function() error("boom") end, function() return 0 end, function() end)
local v = { ObjectId = 504, Name = "X", Health = 5 }
eq(select(1, g2.DamageEnemy(v, { AttackerId = 40000, DamageAmount = 1 })), "stock")
eq(v.Health, 4); eq(broken.errors, 3) -- record, hurt and textq each fail, counted

eq(Hits.line(state), "hits installed=true calls=5 hits=4 hurts=0 errors=0 textQueued=0 queueBy=0:SkipDamageTextIfNoDamage=1,1:SkipDamageTextIfNoDamage=2,2:SkipDamageTextIfNoDamage=1 text=0 textBy=none") -- g2 wraps the first wrapper

-- Damage intermediates: the stock Damage calls CalculateDamageMultipliers
-- with the engine base in DamageAmount, then DamageEnemy with the result.
local g3 = { CurrentRun = { Hero = host } }
function g3.CalculateDamageMultipliers(attacker, victim, weaponData, args) return 10 end
function g3.DamageEnemy(victim, args) victim.Health = math.max(0, victim.Health - args.DamageAmount) end
local heroHits = 0
function g3.DamageHero(victim, args) heroHits = heroHits + 1 end
local function damage(victim, args)
  local m = g3.CalculateDamageMultipliers(args.AttackerTable, victim, nil, args)
  args.DamageAmount = args.DamageAmount * m
  if victim == g3.CurrentRun.Hero then return g3.DamageHero(victim, args) end
  return g3.DamageEnemy(victim, args)
end
local s3, l3 = Hits.new(), {}
Hits.install(s3, g3, function() return game end, function() return 7 end, function(l) if not l:find("^textq") then l3[#l3 + 1] = l end end)
damage({ ObjectId = 601, Name = "Brawler", Health = 255 }, { AttackerTable = guest, DamageAmount = 20, IsCrit = true,
  SourceWeapon = "WeaponStaffSwing" })
eq(l3[1], "hit\t7.000000\t2\t1000001\t601\tBrawler\t200\tWeaponStaffSwing\t0\t20\t10\t1\t200")
-- Enemy -> seat heroes: the guest through DamageEnemy, the primary hero through DamageHero.
local brawler2 = { ObjectId = 602, Name = "Brawler" }
guest.Health = 30
damage(guest, { AttackerTable = brawler2, DamageAmount = 1, SourceWeapon = "BrawlerPunch" })
-- The guest's Health drop is also a seat-0 `hit` (bots counts only seats >= 1).
eq(l3[2], "hit\t7.000000\t0\t602\t1000001\t-\t10\tBrawlerPunch\t0\t1\t10\t0\t10")
eq(l3[3], "hurt\t7.000000\t2\t1000001\t602\tBrawler\t10\tBrawlerPunch\t1\t10\t0")
damage(host, { AttackerTable = brawler2, DamageAmount = 1, SourceWeapon = "BrawlerPunch" })
eq(l3[4], "hurt\t7.000000\t1\t40000\t602\tBrawler\t10\tBrawlerPunch\t1\t10\t0")
eq(heroHits, 1); eq(#l3, 4)
eq(Hits.install(s3, g3, function() return game end, function() return 7 end, function() end), false, "idempotent")
game.SeatScopeLine = function() return "seatScope enter=2 restore=2 error=0" end
eq(Hits.line(s3, game), "hits installed=true calls=2 hits=2 hurts=2 errors=0 textQueued=0 queueBy=0:SkipDamageTextIfNoDamage=1,2:SkipDamageTextIfNoDamage=1 text=0 textBy=none seatScope enter=2 restore=2 error=0")
-- dual reload: a second copy of the module on the same state wraps nothing
-- again, and the installed wrappers call the newest copy.
local Hits2 = assert(loadfile("tools/dual/hits.lua"))()
local recorded = 0
local record = Hits2.record
Hits2.record = function(...) recorded = recorded + 1; return record(...) end
local wrapper = g3.DamageEnemy
eq(Hits2.install(s3, g3, function() return game end, function() return 7 end, function() end), false, "reload idempotent")
eq(g3.DamageEnemy, wrapper, "one wrapper")
eq(s3.module, Hits2, "newest copy")
damage({ ObjectId = 603, Name = "Brawler", Health = 50 }, { AttackerId = 40000, DamageAmount = 5, SourceWeapon = "WeaponStaffSwing" })
eq(recorded, 1, "wrapper dispatches to the new copy")
-- dual reset: counters back to zero, wrappers stay.
Hits2.clear(s3)
eq(Hits2.line(s3, game), "hits installed=true calls=0 hits=0 hurts=0 errors=0 textQueued=0 queueBy=none text=0 textBy=none seatScope enter=2 restore=2 error=0")

-- Damage numbers: the stock DamageEnemy queues DisplayDamageText unless the
-- victim skips it or the hit is Silent (CombatLogic.lua:1530-1537); the
-- stock DisplayDamageText returns early in a fixed order (CombatPresentation.lua:1302).
local g4 = { CurrentRun = { Hero = host }, SessionMapState = { PresentationQueue = {} },
  ConfigOptionCache = { ShowDamageNumbers = true, ShowUIAnimations = true },
  ProjectileData = { Quiet = { SkipDamageText = true } } }
function g4.DamageEnemy(victim, args)
  victim.Health = victim.Health - args.DamageAmount
  if not victim.SkipDamageText and not args.Silent then
    table.insert(g4.SessionMapState.PresentationQueue, { FunctionName = "DisplayDamageText", Source = victim, Args = args, Threaded = true })
  end
end
local shown = 0
function g4.DisplayDamageText(victim, args) shown = shown + 1; return "stock text" end
local s4, l4 = Hits.new(), {}
Hits.install(s4, g4, function() return game end, function() return 9 end, function(l) l4[#l4 + 1] = l end)
eq(Hits.installText(s4, g4, function() return game end, function() return 9 end, function(l) l4[#l4 + 1] = l end), true)
eq(Hits.installText(s4, g4, function() return game end, function() return 9 end, function() end), false, "idempotent")
local enemy = { ObjectId = 701, Name = "Brawler", Health = 100, BlockDamageNumbersByGroups = { "EnemyTeam" } }
g4.DamageEnemy(enemy, { AttackerTable = host, AttackerId = 40000, DamageAmount = 20 })
eq(l4[#l4], "textq	9.000000	1	701	20	1	queued")
g4.DamageEnemy(enemy, { AttackerTable = guest, DamageAmount = 25, Silent = true })
eq(l4[#l4], "textq	9.000000	2	701	25	0	Silent")
-- The queue runs it by name: the wrapper records the outcome and calls the original.
local item = g4.SessionMapState.PresentationQueue[1]
eq(g4[item.FunctionName](item.Source, item.Args), "stock text"); eq(shown, 1)
eq(l4[#l4], "text	9.000000	1	40000	701	20	shown	-	EnemyTeam")
-- An attacker in a blocked group (an enemy hitting an enemy) is blocked; so is a SkipDamageText projectile.
g4.DisplayDamageText(enemy, { AttackerTable = { ObjectId = 702, Groups = { "GroundEnemies", "EnemyTeam" } }, DamageAmount = 3 })
eq(l4[#l4], "text	9.000000	0	702	701	3	BlockDamageNumbersByGroups	EnemyTeam,GroundEnemies	EnemyTeam")
g4.DisplayDamageText(enemy, { AttackerTable = guest, DamageAmount = 4, SourceProjectile = "Quiet" })
eq(l4[#l4], "text	9.000000	2	1000001	701	4	ProjectileSkipDamageText	-	EnemyTeam")
g4.ConfigOptionCache.ShowDamageNumbers = false
eq(Hits.textGate(g4, enemy, {}), "ShowDamageNumbers")
eq(Hits.line(s4), "hits installed=true calls=2 hits=2 hurts=0 errors=0 textQueued=1 queueBy=1:queued=1,2:Silent=1 text=3 textBy=0:BlockDamageNumbersByGroups=1,1:shown=1,2:ProjectileSkipDamageText=1")
print("dual_hits ok")
