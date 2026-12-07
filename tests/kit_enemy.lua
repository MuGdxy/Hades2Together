-- Centralized monster test kit (kit/enemy.lua): list, lock (standard, shielded
-- DumbFireThreadName, plural OnDamaged*, shields, and multi-stage Boss lockstage),
-- per-step UpdateLockedEnemies coordinate pin, unlock restoration, and spawn.

local positions = {
  [40000] = { X = 1000, Y = 1000 },
  [601] = { X = 1200, Y = 1000 },
  [602] = { X = 1500, Y = 1100 },
  [603] = { X = 1300, Y = 900 },
  [604] = { X = 1400, Y = 900 },
}
local killedThreads, killedWaiters, props, unitProps = {}, {}, {}, {}
local nextSpawnId = 900

local stock = {
  CurrentRun = { CurrentRoom = { Name = "F_Combat01" } },
  EnemyData = {
    Screamer = { Name = "Screamer", MaxHealth = 180, Health = 180, HitShields = 2 },
  },
  ActiveEnemies = {
    -- Standard melee/shielded elite enemy
    [601] = {
      ObjectId = 601,
      Name = "Guard2",
      Health = 320,
      MaxHealth = 320,
      HealthBuffer = 120,
      HitShields = 2,
      AIThreadName = "AIThread_Guard2_601",
      AINotifyName = "Within_Guard2_601",
      DumbFireThreadName = "DumbFireThreadName601",
      ProjectileBlockDumbFireWeapons = { "GuardCounter" },
      OnDamagedFunctionName = "RetaliateSingle",
      OnDamagedFunctionNames = { RetaliateMulti = true },
      OnDamagedEvents = { { FunctionName = "OnDamagedEvt" } },
      RetreatAfterHit = true,
    },
    -- Multi-stage Boss with AIEndHealthThreshold
    [602] = {
      ObjectId = 602,
      Name = "BossHecate01",
      Health = 2500,
      MaxHealth = 2500,
      HealthBuffer = 0,
      HitShields = 0,
      AIThreadName = "AIThread_Hecate_602",
      AIEndHealthThreshold = 0.66,
    },
    -- Background prop (0 MaxHealth, outside EnemyTeam) -> excluded from default `enemy list` / `enemy lock all`
    [603] = {
      ObjectId = 603,
      Name = "DestructibleTree",
      Health = 0,
      MaxHealth = 0,
    },
    -- Ambient friendly ShadeMerc -> excluded from default `enemy list` / `enemy lock all`
    [604] = {
      ObjectId = 604,
      Name = "ShadeMerc",
      Health = 10,
      MaxHealth = 10,
    },
  },
}

function stock.GetIds(args)
  if args.Name == "EnemyTeam" then return { 601, 602, 604, 901 } end
  return { 40000 }
end
function stock.GetLocation(args)
  local p = positions[args.Id]
  return p and { X = p.X, Y = p.Y } or nil
end
function stock.Teleport(args)
  local base = args.DestinationId and positions[args.DestinationId] or { X = 0, Y = 0 }
  positions[args.Id] = { X = base.X + (args.OffsetX or 0), Y = base.Y + (args.OffsetY or 0) }
end
function stock.killTaggedThreads(tag) killedThreads[tag] = (killedThreads[tag] or 0) + 1 end
function stock.killWaitUntilThreads(tag) killedWaiters[tag] = (killedWaiters[tag] or 0) + 1 end
function stock.Stop() end
function stock.Halt() end
function stock.SetVulnerable() end
function stock.AddToGroup() end
function stock.SetThingProperty(args)
  props[args.DestinationId] = props[args.DestinationId] or {}
  props[args.DestinationId][args.Property] = args.Value
end
function stock.SetUnitProperty(args)
  unitProps[args.DestinationId] = unitProps[args.DestinationId] or {}
  unitProps[args.DestinationId][args.Property] = args.Value
end
function stock.DeepCopyTable(t)
  local out = {}
  for k, v in pairs(t) do out[k] = type(v) == "table" and stock.DeepCopyTable(v) or v end
  return out
end
function stock.SpawnUnit(args)
  nextSpawnId = nextSpawnId + 1
  local base = positions[args.DestinationId] or { X = 0, Y = 0 }
  positions[nextSpawnId] = { X = base.X + (args.OffsetX or 0), Y = base.Y + (args.OffsetY or 0) }
  return nextSpawnId
end
function stock.SetupUnit(unit)
  stock.ActiveEnemies[unit.ObjectId] = unit
end

local env = setmetatable({ config = {}, rom = { game = stock, log = { info = function() end, warning = function() end } } }, { __index = _G })
local modules = {}
function env.import(path)
  if not modules[path] then
    local kitFile = path:match("^kit/(.*)$")
    modules[path] = assert(loadfile(kitFile and ("kit/" .. kitFile) or ("src/" .. path), "t", env))()
  end
  return modules[path]
end

local Session = env.import("protocol/session.lua")
local Enemy = env.import("kit/enemy.lua")
local session = Session.new("serve")
local hero = { ObjectId = 40000, Name = "_PlayerUnit" }
local game = {
  session = session,
  roomLoad = 1,
  SeatOfHero = function(_, u) return u == hero and 1 or nil end,
  Representative = function() return hero end,
  location = function(_, id)
    local p = positions[id]
    return p and p.X or nil, p and p.Y or nil
  end,
}
for k, fn in pairs(Enemy.methods) do game[k] = fn end
local console = { session = session }

local function eq(a, b, msg)
  if a ~= b then error((msg or "eq") .. ": expected " .. tostring(b) .. ", got " .. tostring(a), 2) end
end

-- 1. `enemy list` excludes 0-HP DestructibleTree and friendly ShadeMerc
local listReply = Enemy.enemy(console, { "enemy", "list" }, { game = game })
assert(listReply:find("count=2", 1, true), listReply)
assert(listReply:find("id=601 name=Guard2", 1, true), listReply)
assert(listReply:find("id=602 name=BossHecate01", 1, true), listReply)
assert(not listReply:find("DestructibleTree", 1, true), "DestructibleTree excluded")
assert(not listReply:find("ShadeMerc", 1, true), "ShadeMerc excluded")

-- 2. `enemy lock Guard2` freezes AI, DumbFireThreadName, retaliation hooks, armor & shields, and pins coordinates
local lockReply = Enemy.enemy(console, { "enemy", "lock", "Guard2", "x=1250,y=1020", "hp=500", "armor=0", "shields=0" }, { game = game })
assert(lockReply:find("OK enemy lock count=1 601:Guard2@1250,1020(hp=500/500)", 1, true), lockReply)
local g2 = stock.ActiveEnemies[601]
eq(g2.AIDisabled, true, "AIDisabled")
eq(g2.Health, 500, "HP set")
eq(g2.HealthBuffer, 0, "Armor cleared")
eq(g2.HitShields, 0, "HitShields cleared")
eq(g2.OnDamagedFunctionName, nil, "singular OnDamaged cleared")
eq(g2.OnDamagedFunctionNames, nil, "plural OnDamagedFunctionNames cleared")
eq(g2.OnDamagedEvents, nil, "OnDamagedEvents cleared")
eq(g2.ProjectileBlockDumbFireWeapons, nil, "ProjectileBlockDumbFireWeapons cleared")
eq(killedThreads["AIThread_Guard2_601"], 1, "AIThread killed")
eq(killedThreads["DumbFireThreadName601"], 1, "DumbFireThread killed")
eq(props[601].ImmuneToForce, true, "ImmuneToForce")
eq(props[601].Grip, 999999, "Grip")
eq(unitProps[601].Speed, 0, "Speed=0")

-- Simulate hit-stun root motion nudging Guard2 by 15px -> UpdateLockedEnemies snaps it back!
positions[601] = { X = 1265, Y = 1028 }
game:UpdateLockedEnemies()
eq(positions[601].X, 1250, "pinned X restored")
eq(positions[601].Y, 1020, "pinned Y restored")

-- 3. `enemy lock BossHecate01 lockstage` clears AIEndHealthThreshold while locked, and `enemy unlock` restores it
local bossLock = Enemy.enemy(console, { "enemy", "lock", "602", "lockstage" }, { game = game })
assert(bossLock:find("OK enemy lock count=1 602:BossHecate01", 1, true), bossLock)
eq(stock.ActiveEnemies[602].AIEndHealthThreshold, nil, "Boss phase threshold cleared under lockstage")

local unlockAll = Enemy.enemy(console, { "enemy", "unlock", "all" }, { game = game })
assert(unlockAll:find("OK enemy unlock count=2 ids=601,602", 1, true), unlockAll)
eq(g2.AIDisabled, false, "Guard2 AI restored")
eq(g2.OnDamagedFunctionName, "RetaliateSingle", "OnDamaged restored")
eq(type(g2.OnDamagedFunctionNames), "table", "OnDamagedFunctionNames restored")
eq(type(g2.ProjectileBlockDumbFireWeapons), "table", "ProjectileBlockDumbFireWeapons restored")
eq(stock.ActiveEnemies[602].AIEndHealthThreshold, 0.66, "Boss phase threshold restored")

-- 4. `enemy spawn Screamer locked` spawns and locks in one step
local spReply = Enemy.enemy(console, { "enemy", "spawn", "Screamer", "locked", "x=1150,y=980", "hp=400", "shields=0" }, { game = game })
assert(spReply:find("OK enemy spawn id=901 name=Screamer hp=400/400 armor=0 shields=0 x=1150 y=980 locked=true", 1, true), spReply)
eq(stock.ActiveEnemies[901].AIDisabled, true, "Spawned Screamer locked")

print("kit_enemy passed")
