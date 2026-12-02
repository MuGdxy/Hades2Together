-- Enemy target choice among seats (D047 P5, hack/aggro.lua) against the
-- installed retail scheduler and enemy AI: Main.lua's thread / resume / wait /
-- update, EnemyAILogic's SetAI / GetTargetId / StagedAI / IsAIActive and
-- EventLogic's CallFunctionName run unchanged; only engine leaves are
-- fixtures. H2T is the real hack/game.lua install with the seat context on.
--   arg[1] = installed Content/Scripts
local scripts = assert(arg[1], "pass the installed Content/Scripts directory")
local function noop() end
local loading = true
local function auto() return setmetatable({}, { __index = function(t, k) local v = auto(); rawset(t, k, v); return v end, __call = noop }) end
local stock = setmetatable({}, { __index = function(t, key)
  if key:match("^On%u") then return noop end -- engine trigger registration
  if _G[key] ~= nil then return _G[key] end
  if loading and key:match("^%u") then local v = auto(); rawset(t, key, v); return v end
end })
stock._G, stock.Import = stock, noop
for _, script in ipairs({ "UtilityLogic", "EventLogic", "EnemyAILogic", "Main" }) do
  assert(loadfile(scripts .. "/" .. script .. ".lua", "t", stock))()
end
loading = false

local function eq(a, b, what) if a ~= b then error(("%s: expected %s, got %s"):format(what, tostring(b), tostring(a)), 2) end end
local passed = 0
local function check(name, fn) fn(); passed = passed + 1; print("ok   " .. name) end

-- Engine leaves.
for _, name in ipairs({ "DebugPrint", "DebugAssert", "RandomSynchronize", "SetThreadWait", "DisableRoomTraps",
  "EnableRoomTraps", "ExpireProjectiles", "killWaitUntilThreads", "killTaggedThreads", "RunThreadedEvents",
  "RunEventsGeneric", "Stop", "draw" }) do stock[name] = noop end
stock.IsCharmed = function() return false end
stock.GetRandomArrayValue = function(t) return t and t[1] end -- engine RNG leaf (one AI function per stage here)
local positions = {}
stock.GetClosest = function(args)
  local best, bestD
  local ex, ey = table.unpack(positions[args.Id])
  for _, id in ipairs(args.DestinationIds) do
    local x, y = table.unpack(positions[id])
    local d = (x - ex) ^ 2 + (y - ey) ^ 2
    if not bestD or d < bestD then best, bestD = id, d end
  end
  return best or 0
end
stock.GetLocation = function(args) local p = positions[args.Id]; return p and { X = p[1], Y = p[2] } end
stock.IdExists = function() return true end
stock.IsAlive = function() return true end

local function hero(id)
  return { ObjectId = id, Health = 30, MaxHealth = 30, Traits = {}, TraitDictionary = {}, HeroTraitValuesCache = {},
    InvulnerableFlags = {}, UntargetableFlags = {}, ImmuneToForceFlags = {}, PhasingFlags = {} }
end
local host, guest = hero(40000), hero(1000002)
positions[40000], positions[1000002] = { 0, 0 }, { 1000, 0 }
local room = { Name = "F_Combat01", Encounter = {} }
local run = { Hero = host, CurrentRoom = room }
stock.CurrentRun = run
stock.ActiveEnemies, stock.MapState = {}, { GroupHealthWaiters = {}, AggroedUnits = {} }
stock.SessionMapState = { ElapsedTimeMultiplierIgnores = {} }
stock.SessionState = { MapLoads = 1 }
stock.FrameState, stock.ActiveScreens = {}, {}
stock.Damage = function(victim, args)
  local amount = args.DamageAmount or 0
  victim.Health = victim.Health - amount
end
local enemyId = 80
local function enemy(x)
  enemyId = enemyId + 1
  local unit = { ObjectId = enemyId, Name = "Brawler", Health = 1000, MaxHealth = 1000, WeaponHistory = {}, WeaponOptions = {} }
  positions[enemyId] = { x or 100, 0 }
  stock.ActiveEnemies[enemyId] = unit
  return unit
end

local config = { seatContext = "on", aggroLastAttacker = 0.8, aggroSeed = 12345 }
local env = setmetatable({ config = config, rom = { game = stock, log = { warning = error, info = noop }, data = {
  h2t_guest_capacity = true, h2t_guest_actor = function(seat)
    if seat == 2 then return { actor = guest, id = guest.ObjectId, load = 1 } end
  end,
} } }, { __index = _G })
local modules = {}
function env.import(path)
  if not modules[path] then modules[path] = assert(loadfile("src/" .. path, "t", env))() end
  return modules[path]
end
local Session = env.import("protocol/session.lua")
local Aggro = env.import("gameplay/aggro.lua")
local session = Session.new("serve")
assert(Session.join(session, "Seat1") == 1 and Session.join(session, "Seat2") == 2)
local game = env.import("hack/game.lua").new(session)
game.map, game.roomLoad = room.Name, { room = room, name = room.Name, generation = 1, mapState = stock.SessionMapState,
  run = run, encounters = {}, encounterSerial = 0 }
function game:ActiveRoom() return room end
game.guestInputs = { [2] = { seatId = 2, actor = guest, id = guest.ObjectId, hero = host, room = room, load = 1,
  slot = session.slots[2], session = session } }
game:Install()
game:RefreshSeatContext()
local Ctx = modules["hack/seat_context.lua"]
local s = game:SeatContext()
assert(Ctx.active(s), "seat context on")

local now = 0
local function tick(dt)
  now = now + dt
  stock.update(now, now)
  game:RefreshSeatContext()
end
local function strike(seat, victim)
  local attacker = seat == 1 and host or guest
  stock.Damage(victim, { AttackerTable = attacker, AttackerId = attacker.ObjectId, DamageAmount = 1 })
end
local function counts(t, seat) return t[seat] or 0 end

check("rule: 80/20 toward the last attacker, the rest uniform over the others (fixed seed)", function()
  local rng = Aggro.rng(777)
  local n, picks = 20000, {}
  for _ = 1, n do
    local seat = Aggro.pick(rng, { 1, 2, 3 }, 2, 0.8, function() return 1 end)
    picks[seat] = (picks[seat] or 0) + 1
  end
  local p2, p1, p3 = picks[2] / n, picks[1] / n, picks[3] / n
  assert(math.abs(p2 - 0.8) < 0.01, "attacker share " .. p2)
  assert(math.abs(p1 - 0.1) < 0.01 and math.abs(p3 - 0.1) < 0.01, "others " .. p1 .. " " .. p3)
  -- Same seed, same sequence.
  local a, b = Aggro.rng(5), Aggro.rng(5)
  for _ = 1, 50 do eq(Aggro.next(a), Aggro.next(b), "fixed seed sequence") end
  eq(Aggro.pick(Aggro.rng(1), { 1, 2 }, nil, 0.8, function() return 2 end), 2, "nobody attacked: closest")
  eq(Aggro.pick(Aggro.rng(1), { 2 }, 1, 0.8, nil), 2, "one candidate")
  eq(Aggro.probability(1.5), 0.8, "out-of-range p falls back")
end)

-- An AI task the way retail starts one (thread(SetAI, name, enemy)): each
-- decision is a retail GetTargetId; the task then reads CurrentRun.Hero
-- after a wait, as every retail AI distance check does.
local log = {}
function stock.TestDecideAI(unit)
  while stock.IsAIActive(unit) and not unit.StopTest do
    local id = stock.GetTargetId(unit, {})
    stock.wait(0.1)
    log[#log + 1] = { target = id, afterWait = stock.CurrentRun.Hero.ObjectId }
  end
end

check("decisions in the enemy's AI task: retail GetTargetId answers the chosen seat; the task keeps it across waits", function()
  local e = enemy(100) -- closer to seat 1 (x=0) than seat 2 (x=1000)
  stock.thread(stock.SetAI, "TestDecideAI", e)
  for _ = 1, 3 do tick(0.1) end
  eq(log[1].target, host.ObjectId, "nobody attacked: the closest seat (1)")
  -- Seat 2 attacks once: 80/20 toward seat 2 over many decisions.
  strike(2, e)
  game:AggroCommand({ "aggro", "clear" })
  for i = #log, 1, -1 do log[i] = nil end
  for _ = 1, 1000 do tick(0.1) end
  local toGuest, consistent = 0, 0
  for _, row in ipairs(log) do
    if row.target == guest.ObjectId then toGuest = toGuest + 1 end
    if row.afterWait == row.target then consistent = consistent + 1 end
  end
  local share = toGuest / #log
  assert(#log >= 180, "decisions " .. #log)
  assert(share > 0.72 and share < 0.88, "seat 2 share after seat 2 attacked " .. share)
  eq(consistent, #log, "the task's context after its wait is its target")
  local rec = game.aggro.enemies[e]
  eq(rec.lastSeat, 2, "last attacker")
  eq(counts(rec.targeted, 1) + counts(rec.targeted, 2), rec.decisions, "every decision targeted a seat")
  -- Seat 1 attacks: the share flips.
  strike(1, e)
  for i = #log, 1, -1 do log[i] = nil end
  for _ = 1, 1000 do tick(0.1) end
  toGuest = 0
  for _, row in ipairs(log) do if row.target == guest.ObjectId then toGuest = toGuest + 1 end end
  share = toGuest / #log
  assert(share > 0.12 and share < 0.28, "seat 2 share after seat 1 attacked " .. share)
  eq(stock.CurrentRun.Hero, host, "rest value is the representative after the steps")
  e.StopTest = true
  tick(0.1)
  local lines = game:AggroLines()
  assert(lines[1]:match("^aggro p=0.80 decisions=%d+ attacker=%d+ other=%d+"), lines[1])
end)

check("a down or offline seat is never a candidate; a damaged enemy outside its AI task is scoped, not retasked", function()
  local e = enemy(900)
  strike(1, e)
  session.slots[1].connected = false
  game:RefreshSeatContext()
  for _ = 1, 20 do eq(stock.GetTargetId(e, {}), guest.ObjectId, "seat 1 offline: seat 2") end
  session.slots[1].connected = true
  game:RefreshSeatContext()
  guest.Health = 0
  for _ = 1, 20 do eq(stock.GetTargetId(e, {}), host.ObjectId, "seat 2 at 0 HP: seat 1") end
  guest.Health = 30
  -- The main thread (no AI task): one scoped call; the rest value is unchanged.
  local scoped = game.aggro.scoped or 0
  strike(2, e)
  local seen = {}
  for _ = 1, 50 do seen[stock.GetTargetId(e, {})] = true end
  assert(seen[guest.ObjectId], "seat 2 picked")
  assert((game.aggro.scoped or 0) > scoped, "scoped calls counted")
  eq(stock.CurrentRun.Hero, host, "no retask on the main thread")
end)

check("StagedAI and IsAIActive stop only when every seat is down", function()
  local e = enemy(500)
  local stages = {}
  function stock.TestStageAI(unit)
    stages[#stages + 1] = unit.AIStageActive
    unit.EndStage = nil
    while stock.IsAIActive(unit) and not unit.EndStage do
      stock.GetTargetId(unit, {})
      stock.wait(0.1)
    end
  end
  e.AIStages = { { RandomAIFunctionNames = { "TestStageAI" } }, { RandomAIFunctionNames = { "TestStageAI" } },
    { RandomAIFunctionNames = { "TestStageAI" } } }
  -- Seat 2 attacked: the task's context is seat 2 most of the time; force it.
  config.aggroLastAttacker = 1
  strike(2, e)
  stock.thread(stock.SetAI, "StagedAI", e)
  eq(stages[1], 1, "stage 1 started")
  tick(0.1)
  -- Seat 2 dies while the task waits (a guest seat dies as a plain unit: IsDead).
  guest.IsDead, guest.Health = true, 0
  game:RefreshSeatContext()
  for _ = 1, 20 do tick(0.1) end
  eq(#stages, 1, "stage 1 still runs with seat 1 standing")
  e.EndStage = true
  for _ = 1, 5 do tick(0.1) end
  eq(stages[2], 2, "stage 2 started although the task's target (seat 2) died")
  assert((s.n.aiFollowLive or 0) > 0, "the task followed a live seat")
  -- Every seat down: the stock hero dies too; the stages stop.
  host.IsDead = true
  game:RefreshSeatContext()
  for _ = 1, 40 do tick(0.1) end
  eq(#stages, 2, "no stage 3 once every seat is dead")
  -- IsAIActive as a dead seat with a live one left: still active.
  host.IsDead, host.Health = nil, 30
  game:RefreshSeatContext()
  local active = Ctx.scoped(s, run, guest, stock.IsAIActive, e)
  eq(active, true, "IsAIActive as the dead seat 2 while seat 1 stands")
  guest.IsDead, guest.Health = nil, 30
  config.aggroLastAttacker = 0.8
end)

check("one dispatcher per hooked name, aggro on GetTargetId/SetAI/IsAIActive and Damage", function()
  local Hooks = modules["hack/hooks.lua"]
  for _, name in ipairs({ "GetTargetId", "SetAI", "IsAIActive", "Damage" }) do
    eq(Hooks.depth(game:Hooks(), stock, name), 1, name .. " depth")
    local owners = Hooks.chain(game:Hooks(), name)
    local found = false
    for _, owner in ipairs(owners) do if owner == "aggro" then found = true end end
    assert(found, name .. " has the aggro hook")
  end
  eq(s.n.leak or 0, 0, "leak")
  eq(s.n.foreignWrite or 0, 0, "foreignWrite")
  eq(s.n.scopeAcrossYield or 0, 0, "a retask is not a scope across a yield")
end)

print(("aggro: %d checks passed"):format(passed))
