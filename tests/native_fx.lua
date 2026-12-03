-- D097: guest harmless native projectiles (CreateProjectileFromUnit +
-- ExpireProjectiles), accurate authority projectile coordinates, MapState.Reticles
-- / visual anchors, world-coord fx(x, y), CreateAnimationsBetween, and D040 gate.
--   luatex --luaonly tests/native_fx.lua [<Hades II>/Content/Scripts]

local root = (arg and arg[0] or ""):match("^(.*)[/\\]tests[/\\]native_fx%.lua$") or "."
local scriptsDir = arg and arg[1] or nil

local function loader()
  local env = setmetatable({ _PLUGIN = { plugins_mod_folder_path = root .. "/src" } }, { __index = _G })
  env._G = env
  local modules = {}
  function env.import(path)
    if not modules[path] then modules[path] = assert(loadfile(root .. "/src/" .. path, "t", env))() end
    return modules[path]
  end
  return env
end

local env = loader()
local Codec = env.import("protocol/codec.lua")
local Messages = env.import("protocol/messages.lua")
local WorldView = env.import("hack/world_view.lua")
local Puppet = env.import("hack/puppet.lua")
local Present = env.import("client/present.lua")
local View = env.import("client/view.lua")
local Gate = env.import("hack/guest_gate.lua")

local failures, passed = 0, 0
local function test(name, fn)
  local ok, err = pcall(fn)
  if ok then
    passed = passed + 1
    print("ok   " .. name)
  else
    failures = failures + 1
    print("FAIL " .. name .. "\n" .. tostring(err))
  end
end

local function eq(actual, expected, label)
  if actual ~= expected then
    error((label or "assert") .. ": expected " .. tostring(expected) .. ", got " .. tostring(actual), 2)
  end
end

local function near(actual, expected, label)
  if type(actual) ~= "number" or math.abs(actual - expected) > 1e-4 then
    error((label or "near") .. ": expected " .. tostring(expected) .. ", got " .. tostring(actual), 2)
  end
end

-- Sample projectile SJSON fixture for offline tests.
local SAMPLE_PROJECTILES_SJSON = [[
{ Projectiles = [
  {
    Name = "1_BaseEnemyProjectile"
    AffectsEnemies = true
    Thing = { Graphic = "null" Scale = 1.0 }
  }
  {
    Name = "HecateMeteor"
    InheritFrom = "1_BaseEnemyProjectile"
    Type = "INSTANT"
    Fuse = 1.6
    DetonateFx = "HecateMeteorImpact"
    GroupName = "FX_Terrain"
    Thing = { Graphic = "HecateMeteorWarningDecal" Scale = 1.0 }
  }
  {
    Name = "HecateLaser"
    InheritFrom = "1_BaseEnemyProjectile"
    Type = "ARC"
    AttachToOwner = true
    GroupName = "FX_Standing_Add"
    DissipateFx = "HecateLaserEnd"
    Thing = { Graphic = "HecateLaser" }
  }
  {
    Name = "HecatePolymorph"
    InheritFrom = "1_BaseEnemyProjectile"
    Type = "HOMING"
    GroupName = "Standing"
    Thing = { Graphic = "HecatePolymorphProjectile" Scale = 1.25 }
  }
  {
    Name = "ChronosRipple"
    InheritFrom = "1_BaseEnemyProjectile"
    Type = "INSTANT"
    Fuse = 0.0
    DetonateFx = "ChronosRippleExplosion"
    GroupName = "FX_Terrain"
    Thing = { Graphic = "null" }
  }
] }
]]

local function sampleReader(rel)
  if rel == "Game/Projectiles/Enemy_BiomeF_Projectiles.sjson" then return SAMPLE_PROJECTILES_SJSON end
  return nil
end

-- -------------------------------------------------------------- protocol ----

test("protocol: c=fx, extended c=proj, extended fx/anim and between validate and round-trip", function()
  local snap = Messages.snap2(10, 5.0, { name = "F_Boss01", inst = 3, exits = false, combat = true },
    { 1, 2 }, {
      { k = "3:1", id = 100, c = "unit", n = "Hecate", x = 500, y = 400, a = 180, hp = 3000, mhp = 3000, al = true },
      { k = "3:2", id = 200, c = "fx", n = "BlankObstacle", x = 1200, y = 700, a = 45,
        clip = "ChronosRiftInteriorIn", sr = 430, sp = 0.8, g = "FX_Terrain_Top", sc = 1.1, vis = 0.9 },
      { k = "3:p1", c = "proj", n = "HecateMeteor", o = "3:1", x = 1200, y = 700, a = 90,
        spd = 0, rng = 1, sc = 1.2, br = 1.5, sm = 0.85, ft = true, t0 = 10 },
      { k = "3:p2", c = "proj", n = "HecatePolymorph", o = "3:1", x = 500, y = 400, a = 0,
        spd = 830, rng = 7400, tgt = "3:1", t0 = 10 },
    }, { { hp = 50, mhp = 50, mp = 30, mmp = 30 }, { hp = 50, mhp = 50, mp = 30, mmp = 30 } })
  eq(Messages.validSnap2(snap), true, "snap2 valid")
  local dec = assert(Codec.decode(Codec.encode(snap)))
  eq(Messages.validSnap2(dec), true, "decoded snap2 valid")
  eq(dec.ents[2].clip, "ChronosRiftInteriorIn")
  eq(dec.ents[2].sr, 430)
  eq(dec.ents[3].ft, true)
  eq(dec.ents[3].br, 1.5)
  eq(dec.ents[4].tgt, "3:1")

  local ev = Messages.ev2(11, {
    { k = "anim", e = "3:2", clip = "CerbAoEDecal_In", sr = 350, g = "FX_Terrain_Top" },
    { k = "fx", x = 800, y = 600, op = "create", name = "CerbAoEBlast", g = "FX_Terrain",
      ox = 10, oy = -20, sc = 1.5, sr = 300, a = 180 },
    { k = "between", name = "HeraRope", e = "3:1", e2 = "3:2", g = "FX_Standing_Add",
      st = true, mst = true, uz = false, sa = true },
    { k = "between", name = "BlinkTrailFxIn", x = 100, y = 200, x2 = 400, y2 = 500, st = true },
    { k = "proj", p = "3:p3", n = "HecateMeteor", o = "3:1", x = 1200, y = 700, a = 0,
      sc = 1.2, br = 1.5, sm = 0.85, ft = true },
  })
  eq(Messages.validEv2(ev), true, "ev2 valid")
  eq(Messages.validEv2(assert(Codec.decode(Codec.encode(ev)))), true, "decoded ev2 valid")

  -- Negative checks: strict whitelists and D065 (no localized text).
  local function snapWith(e) return Messages.snap2(1, 0, nil, { 0 }, { e }, { false }) end
  eq(Messages.validSnap2(snapWith({ k = "1:1", c = "unit", n = "Hecate", clip = "Foo" })), false, "clip only on fx")
  eq(Messages.validSnap2(snapWith({ k = "1:1", c = "unit", n = "Hecate", sr = 200 })), false, "sr only on fx")
  eq(Messages.validSnap2(snapWith({ k = "1:1", c = "fx", clip = "红圈", x = 0, y = 0 })), false, "D065 rejects localized clip")
  eq(Messages.validSnap2(snapWith({ k = "1:1", c = "fx", sr = 0, x = 0, y = 0 })), false, "sr must be > 0")
  eq(Messages.validSnap2(snapWith({ k = "1:1", c = "unit", ft = true })), false, "ft only on proj")
  eq(Messages.validEv2(Messages.ev2(1, { { k = "between", name = "HeraRope", e = "1:1" } })), false, "between needs destination")
  eq(Messages.validEv2(Messages.ev2(1, { { k = "between", name = "Bad Name", x = 0, y = 0, x2 = 1, y2 = 1 } })), false, "between bad name")
  eq(Messages.validEv2(Messages.ev2(1, { { k = "proj", p = "1:p1", n = "HecateMeteor", br = -1 } })), false, "br must be > 0")
end)

-- ------------------------------------------------------------- authority ----

local function authorityWorld()
  local g = { positions = {}, angles = {}, names = {}, liveProjs = {}, triggers = {}, _worldTime = 20, nextId = 5000 }
  g.MapState = { OfferedExitDoors = {}, ActiveObstacles = {}, Reticles = {} }
  g.LootObjects, g.ActiveEnemies = {}, {}
  for _, name in ipairs(WorldView.WRAPPED) do
    g[name] = function() end
  end
  g.SpawnObstacle = function(args)
    g.nextId = g.nextId + 1
    local id = g.nextId
    g.names[id] = args.Name
    if args.LocationX and args.LocationY then
      g.positions[id] = { args.LocationX, args.LocationY }
    elseif args.DestinationId and g.positions[args.DestinationId] then
      local p = g.positions[args.DestinationId]
      g.positions[id] = { p[1] + (args.OffsetX or 0), p[2] + (args.OffsetY or 0) }
    end
    return id
  end
  g.CreateProjectileFromUnit = function(args)
    g.nextId = g.nextId + 1
    local pid = g.nextId
    g.liveProjs[pid] = true
    if g.spawnProjPos then g.positions[pid] = g.spawnProjPos end
    if g.spawnProjAngle then g.angles[pid] = g.spawnProjAngle end
    return pid
  end
  g.GetLocation = function(args)
    local p = g.positions[args.Id]
    return p and { X = p[1], Y = p[2] } or nil
  end
  g.GetAngle = function(args) return g.angles[args.Id] end
  g.GetAngleBetween = function(args) return g.angleBetween or 135 end
  g.IdExists = function(args) return g.positions[args.Id] ~= nil or g.liveProjs[args.Id] == true end
  g.GetName = function(args) return g.names[args.Id] end
  g.GetProjectileDataValue = function(args)
    if args.Property == "Speed" then return 600 end
    if args.Property == "Range" then return 1000 end
  end
  g.OnProjectileCreation = function(h) g.triggers.created = h[1] end
  g.OnProjectileDeath = function(h) g.triggers.ended = h[1] end
  return g
end

test("authority: projectile captures true spawn location (GetLocation, FireFromTarget, FireFromId, BarrelLength) and params", function()
  local g = authorityWorld()
  local game = { session = { slots = {} } }
  g.positions[10] = { 100, 100 } -- Boss (Hecate)
  g.positions[20] = { 1500, 900 } -- Target player
  g.positions[30] = { 800, 300 } -- FireFromId anchor
  g.angles[10] = 0

  local actors = {
    heroes = { { id = 20, kind = "_PlayerUnit", x = 1500, y = 900, hp = 50, maxHp = 50, alive = true, playerId = 1, facing = 0 } },
    enemies = { { id = 10, kind = "Hecate", x = 100, y = 100, hp = 3000, maxHp = 3000, alive = true, facing = 0 } },
    room = { id = 5, name = "F_Boss01", exitsUnlocked = false },
  }
  WorldView.snapshot(game, g, actors, 1, 2, {})
  WorldView.drain(game)

  -- 1) FireFromTarget = true without GetLocation(pid): must land at DestinationId (1500, 900), NOT boss feet (100, 100)!
  g.spawnProjPos, g.spawnProjAngle = nil, nil
  local pMeteor = g.CreateProjectileFromUnit({
    Name = "HecateMeteor", Id = 10, DestinationId = 20, FireFromTarget = true,
    ScaleMultiplier = 1.25, BlastRadiusModifier = 1.4, SpeedMultiplier = 0.8, Range = 430,
  })
  -- 2) Engine GetLocation(pid, IsProjectile=true) directly reports true position
  --    while angle falls back to GetAngleBetween(owner, DestinationId) = 135
  --    (never GetAngle(pid) which returns 0 in retail).
  g.spawnProjPos, g.spawnProjAngle = { 420, 310 }, 0
  local pMarker = g.CreateProjectileFromUnit({ Name = "HecateRanged", Id = 10, DestinationId = 20 })
  -- 3) FireFromId fallback.
  g.spawnProjPos, g.spawnProjAngle = nil, nil
  local pFromId = g.CreateProjectileFromUnit({ Name = "HecateTorchRing", Id = 10, FireFromId = 30, Angle = 90 })
  -- 4) BarrelLength fallback along angle 0 (+X by 100).
  local pBarrel = g.CreateProjectileFromUnit({ Name = "HecateMelee1", Id = 10, Angle = 0, BarrelLength = 100, DestinationId = 20 })

  local msgs = WorldView.drain(game)
  eq(#msgs, 1)
  eq(Messages.validEv2(msgs[1]), true, "valid ev2")
  local list = msgs[1].list
  eq(#list, 4)

  -- Meteor
  eq(list[1].n, "HecateMeteor")
  near(list[1].x, 1500, "meteor x at target")
  near(list[1].y, 900, "meteor y at target")
  eq(list[1].ft, true)
  near(list[1].sc, 1.25)
  near(list[1].br, 1.4)
  near(list[1].sm, 0.8)
  near(list[1].rng, 430)
  eq(list[1].tgt, nil, "FireFromTarget does not set homing tgt")

  -- Marker (from GetLocation(pid, IsProjectile=true); angle from GetAngleBetween=135, never GetAngle(pid)=0)
  near(list[2].x, 420)
  near(list[2].y, 310)
  near(list[2].a, 135)
  eq(list[2].tgt, "5:1", "non-FireFromTarget DestinationId maps to hero entity key")

  -- FireFromId
  near(list[3].x, 800)
  near(list[3].y, 300)

  -- BarrelLength
  near(list[4].x, 200)
  near(list[4].y, 100)

  -- Snapshot also carries c="proj" with true location and extra params.
  local snap2 = WorldView.snapshot(game, g, actors, 2, 2, {})
  eq(Messages.validSnap2(snap2), true, "snap2 with projectiles valid")
  local foundMeteor
  for _, e in ipairs(snap2.ents) do
    if e.c == "proj" and e.n == "HecateMeteor" then foundMeteor = e end
  end
  assert(foundMeteor, "meteor in snap2")
  near(foundMeteor.x, 1500)
  near(foundMeteor.y, 900)
  eq(foundMeteor.ft, true)
  near(foundMeteor.br, 1.4)

  -- OnProjectileDeath removes it from snap2 and emits pend.
  g.triggers.ended({ ProjectileId = pMeteor })
  local endMsgs = WorldView.drain(game)
  eq(endMsgs[1].list[1].k, "pend")
  eq(endMsgs[1].list[1].p, list[1].p)
  assert(pMarker and pFromId and pBarrel)
end)

test("authority: MapState.Reticles, temp InvisibleTarget markers, CreateAnimation params, and CreateAnimationsBetween", function()
  local g = authorityWorld()
  local game = { session = { slots = {} } }
  g.positions[10] = { 100, 100 }
  g.positions[20] = { 600, 400 }
  local actors = {
    heroes = { { id = 20, kind = "_PlayerUnit", x = 600, y = 400, hp = 50, maxHp = 50, alive = true, playerId = 1, facing = 0 } },
    enemies = { { id = 10, kind = "Chronos", x = 100, y = 100, hp = 5000, maxHp = 5000, alive = true, facing = 0 } },
    room = { id = 6, name = "I_Boss01", exitsUnlocked = false },
  }
  WorldView.snapshot(game, g, actors, 1, 2, {})
  WorldView.drain(game)

  -- 1) Retail MapState.Reticles pattern (EnemyAILogic.lua:4268-4292)
  local retId = g.SpawnObstacle({ Name = "BlankObstacle", DestinationId = 20, Group = "FX_Terrain_Top" })
  g.SetAnimation({ Name = "ChronosRiftInteriorIn", DestinationId = retId, ScaleRadius = 320 })
  g.angles[retId] = 60
  g.MapState.Reticles[retId] = "ChronosRiftInteriorIn"

  -- 2) Retail LeapWarningAnimation pattern (InvisibleTarget + CreateAnimation)
  local leapId = g.SpawnObstacle({ Name = "InvisibleTarget", LocationX = 900, LocationY = 500 })
  g.CreateAnimation({ Name = "CerbAoEDecal_In", DestinationId = leapId, OffsetX = 5, OffsetY = -10, Scale = 1.4, ScaleRadius = 260, Angle = 15, Group = "FX_Terrain" })

  -- 3) UI BlankObstacle must NOT be tracked as c="fx"
  local uiId = g.SpawnObstacle({ Name = "BlankObstacle", LocationX = 10, LocationY = 10, Group = "Combat_Menu" })
  g.SetAnimation({ Name = "SomeUiButton", DestinationId = uiId, Group = "Combat_Menu" })

  -- 4) CreateAnimationsBetween (entity-to-entity and coord fallback)
  g.CreateAnimationsBetween({ Id = 10, DestinationId = 20, Animation = "HeraRope", Stretch = true, MaintainStretch = true, UseZLocation = false, Group = "FX_Standing_Add" })
  g.positions[999] = { 123, 456 }
  g.CreateAnimationsBetween({ Id = 10, DestinationId = 999, Animation = "BlinkTrailFxIn", Stretch = true, SetAnimation = true })

  local snap = WorldView.snapshot(game, g, actors, 2, 2, {})
  eq(Messages.validSnap2(snap), true, "snap2 with fx anchors valid")
  local fxById = {}
  for _, e in ipairs(snap.ents) do
    if e.c == "fx" then fxById[e.id] = e end
  end
  assert(fxById[retId], "reticle emitted as c=fx")
  eq(fxById[retId].clip, "ChronosRiftInteriorIn")
  near(fxById[retId].sr, 320)
  eq(fxById[retId].g, "FX_Terrain_Top")
  near(fxById[retId].x, 600)
  near(fxById[retId].y, 400)
  near(fxById[retId].a, 60)

  assert(fxById[leapId], "InvisibleTarget CreateAnimation emitted as c=fx")
  near(fxById[leapId].x, 900)
  near(fxById[leapId].y, 500)
  eq(fxById[uiId], nil, "UI group BlankObstacle excluded")

  local evMsgs = WorldView.drain(game)
  eq(Messages.validEv2(evMsgs[1]), true, "valid ev2")
  local foundFx, foundBetween1, foundBetween2
  for _, ev in ipairs(evMsgs[1].list) do
    if ev.k == "fx" and ev.name == "CerbAoEDecal_In" then foundFx = ev end
    if ev.k == "between" and ev.name == "HeraRope" then foundBetween1 = ev end
    if ev.k == "between" and ev.name == "BlinkTrailFxIn" then foundBetween2 = ev end
  end
  assert(foundFx, "CreateAnimation recorded")
  near(foundFx.ox, 5); near(foundFx.oy, -10); near(foundFx.sc, 1.4); near(foundFx.sr, 260); near(foundFx.a, 15)
  eq(foundFx.g, "FX_Terrain")
  assert(foundBetween1, "entity-to-entity between recorded")
  eq(foundBetween1.e, "6:2"); eq(foundBetween1.e2, "6:1"); eq(foundBetween1.st, true); eq(foundBetween1.mst, true); eq(foundBetween1.uz, false)
  assert(foundBetween2, "coord fallback between recorded")
  eq(foundBetween2.e, "6:2"); eq(foundBetween2.e2, nil); near(foundBetween2.x2, 123); near(foundBetween2.y2, 456); eq(foundBetween2.sa, true)

  -- Reticle destroyed and leap anchor stopped -> both leave snap2!
  g.MapState.Reticles[retId] = nil
  g.positions[retId] = nil
  g.StopAnimation({ Name = "CerbAoEDecal_In", DestinationId = leapId })
  local after = WorldView.snapshot(game, g, actors, 3, 2, {})
  local remainingFx = 0
  for _, e in ipairs(after.ents) do if e.c == "fx" then remainingFx = remainingFx + 1 end end
  eq(remainingFx, 0, "reticle and stopped anchor removed from snap2")
end)

-- ------------------------------------------------------------------ guest ----

local function guestWorld()
  local objects, projs, nextId, nextPid = {}, {}, 900000, 700000
  local calls = { createProj = {}, expireProj = {}, setAnim = {}, createAnim = {}, between = {},
    stockOnProjCreate = 0, stockOnProjDeath = 0, spawnObstacle = {} }
  local g = {
    objects = objects, projs = projs, calls = calls,
    SessionState = { MapLoads = 1 }, SessionMapState = {},
    EnemyData = { Hecate = { LoadPackages = { "BiomeF" } } },
    ObstacleData = {}, ConsumableData = {}, LootData = {},
    MapState = { ActiveObstacles = {}, RoomRequiredObjects = {} },
    ActiveEnemies = {}, RequiredKillEnemies = {}, LootObjects = {},
    CurrentRun = { Hero = { ObjectId = 40000, Health = 50, InvulnerableFlags = {} }, CurrentRoom = { Name = "F_Boss01" } },
  }
  g.IdExists = function(args) return objects[args.Id] ~= nil or projs[args.Id] ~= nil end
  g.SpawnUnit = function(args)
    nextId = nextId + 1
    objects[nextId] = { kind = "unit", name = args.Name, X = 0, Y = 0, props = {}, groups = {} }
    return nextId
  end
  g.SpawnObstacle = function(args)
    nextId = nextId + 1
    calls.spawnObstacle[#calls.spawnObstacle + 1] = args
    objects[nextId] = { kind = "obstacle", name = args.Name, group = args.Group,
      X = args.LocationX or 0, Y = args.LocationY or 0, props = {}, groups = {} }
    return nextId
  end
  g.Destroy = function(args) objects[args.Id] = nil end
  g.Teleport = function(args)
    local o = objects[args.Id]
    if o then o.X, o.Y, o.teleports = args.OffsetX, args.OffsetY, (o.teleports or 0) + 1 end
  end
  g.SetAngle = function(args) if objects[args.Id] then objects[args.Id].angle = args.Angle end end
  g.SetGoalAngle = function(args) if objects[args.Id] then objects[args.Id].angle = args.Angle end end
  g.SetScale = function(args) if objects[args.Id] then objects[args.Id].scale = args.Fraction end end
  g.SetAlpha = function(args) if objects[args.Id] then objects[args.Id].alpha = args.Fraction end end
  g.SetThingProperty = function(args) if objects[args.DestinationId] then objects[args.DestinationId].props[args.Property] = args.Value end end
  g.SetUnitProperty = function(args) if objects[args.DestinationId] then objects[args.DestinationId].props[args.Property] = args.Value end end
  g.RemoveFromGroup = function() end
  g.UseableOff = function() end
  g.SetInvulnerable = function() end
  g.LoadPackages = function() end
  g.GetName = function(args) return objects[args.Id] and objects[args.Id].name end
  g.GetLocation = function(args) local o = objects[args.Id]; return o and { X = o.X, Y = o.Y } end
  g.GetIds = function() return {} end
  g.SetAnimation = function(args)
    calls.setAnim[#calls.setAnim + 1] = args
    if objects[args.DestinationId] then objects[args.DestinationId].animation = args.Name end
  end
  g.CreateAnimation = function(args) calls.createAnim[#calls.createAnim + 1] = args end
  g.StopAnimation = function() end
  g.CreateAnimationsBetween = function(args) calls.between[#calls.between + 1] = args end

  -- Simulated engine triggers registered by stock CombatLogic.lua.
  local onProjCreateHandlers, onProjDeathHandlers = {}, {}
  g.OnProjectileCreation = function(spec) onProjCreateHandlers[#onProjCreateHandlers + 1] = spec[1] end
  g.OnProjectileDeath = function(spec) onProjDeathHandlers[#onProjDeathHandlers + 1] = spec[1] end

  g.CreateProjectileFromUnit = function(args)
    if g.failNextProj then
      g.failNextProj = nil
      error("simulated engine failure")
    end
    nextPid = nextPid + 1
    projs[nextPid] = { args = args, alive = true }
    calls.createProj[#calls.createProj + 1] = { pid = nextPid, args = args }
    -- Fire OnProjectileCreation synchronously to verify gate.spawningViewProjectile catches it!
    for _, fn in ipairs(onProjCreateHandlers) do fn({ ProjectileId = nextPid, name = args.Name }) end
    return nextPid
  end
  g.ExpireProjectiles = function(args)
    calls.expireProj[#calls.expireProj + 1] = args
    if args.ProjectileId and projs[args.ProjectileId] then
      local name = projs[args.ProjectileId].args.Name
      projs[args.ProjectileId] = nil
      for _, fn in ipairs(onProjDeathHandlers) do fn({ ProjectileId = args.ProjectileId, name = name }) end
    end
  end

  objects[40000] = { kind = "map", name = "_PlayerUnit", X = 1000, Y = 800, props = {}, groups = {} }
  return g, onProjCreateHandlers, onProjDeathHandlers
end

test("guest: harmless native projectiles (HecateMeteor, HecateLaser, HecatePolymorph), ExpireProjectiles, gate trigger guard, and SJSON fallback", function()
  local g = guestWorld()
  local gateState = Gate.new()
  Gate.install(gateState, g, "startup")

  -- Simulate stock CombatLogic.lua registering OnProjectileCreation & OnProjectileDeath AFTER Gate.install!
  g.OnProjectileCreation({ function() g.calls.stockOnProjCreate = g.calls.stockOnProjCreate + 1 end })
  g.OnProjectileDeath({ function() g.calls.stockOnProjDeath = g.calls.stockOnProjDeath + 1 end })

  local view = View.new(sampleReader)
  view.puppets.gate = gateState

  local function snap(tick, time, ents)
    return {
      t = "snap2", v = 2, tick = tick, time = time,
      room = { name = "F_Boss01", inst = 3, exits = false, combat = true },
      ack = { 1, 2 },
      hud = { { hp = 50, mhp = 50, mp = 30, mmp = 30 }, { hp = 50, mhp = 50, mp = 30, mmp = 30 } },
      ents = ents,
    }
  end

  local hecate = { k = "3:1", id = 10, c = "unit", n = "Hecate", x = 500, y = 400, a = 0, hp = 3000, mhp = 3000, al = true }
  local ownHero = { k = "3:2", id = 20, c = "hero", n = "_PlayerUnit", s = 2, x = 1000, y = 800, a = 0 }
  local meteor = { k = "3:p1", c = "proj", n = "HecateMeteor", o = "3:1", x = 1500, y = 900, a = 0,
    sc = 1.2, br = 1.3, sm = 0.9, ft = true, t0 = 1 }
  local laser = { k = "3:p2", c = "proj", n = "HecateLaser", o = "3:1", x = 500, y = 400, a = 45, t0 = 1 }
  local poly = { k = "3:p3", c = "proj", n = "HecatePolymorph", o = "3:1", x = 500, y = 400, a = 180, tgt = "3:2", t0 = 1 }

  View.snapshot(view, snap(1, 10.0, { hecate, ownHero, meteor, laser, poly }), 100.0)
  View.snapshot(view, snap(2, 10.05, { hecate, ownHero, meteor, laser, poly }), 100.05)
  View.update(view, g, 100.15, 2, 40000, "F_Boss01")

  eq(view.puppets.nativeProjSpawned, 3, "3 native projectiles spawned")
  eq(#g.calls.createProj, 3)

  -- Verify sanitized DataProperties on all 3!
  local byName = {}
  for _, rec in ipairs(g.calls.createProj) do byName[rec.args.Name] = rec end

  local mArgs = byName.HecateMeteor.args
  eq(mArgs.FireFromTarget, true, "meteor FireFromTarget")
  near(g.objects[mArgs.DestinationId].X, 1500, "meteor anchor X")
  near(g.objects[mArgs.DestinationId].Y, 900, "meteor anchor Y")
  near(mArgs.ScaleMultiplier, 1.2)
  near(mArgs.BlastRadiusModifier, 1.3)
  near(mArgs.SpeedMultiplier, 0.9)
  local dp = mArgs.DataProperties
  eq(dp.Damage, 0); eq(dp.AffectsEnemies, false); eq(dp.AffectsFriends, false); eq(dp.AffectsSelf, false)
  eq(dp.CheckUnitImpact, false); eq(dp.CheckObstacleImpact, false); eq(dp.CanHitWithoutDamage, false)
  eq(dp.ImpactVelocity, 0); eq(dp.SpawnCount, 0); eq(dp.FizzleOldSpawnsOnDetonate, false)
  eq(dp.ClearEffects, true); eq(dp.ClearOnAttackEffects, true); eq(dp.DieWithOwner, false)
  eq(dp.CanBeProjectileDefenseDestroyedByLayer, "null")

  -- HecateLaser: AttachToOwner = true -> Id is Hecate puppet, NO FireFromTarget, DieWithOwner = true
  local hecatePuppetId = view.puppets.byKey["3:1"].id
  local lArgs = byName.HecateLaser.args
  eq(lArgs.Id, hecatePuppetId, "laser attached to Hecate puppet")
  eq(lArgs.FireFromTarget, nil, "laser does not use FireFromTarget")
  eq(lArgs.DataProperties.DieWithOwner, true, "attached laser DieWithOwner")
  near(lArgs.Angle, 45)

  -- HecatePolymorph: HOMING -> Id is Hecate puppet, DestinationId is own local hero (40000), ClearEffects = true
  local pArgs = byName.HecatePolymorph.args
  eq(pArgs.Id, hecatePuppetId)
  eq(pArgs.DestinationId, 40000, "homing projectile targets ownHero")
  eq(pArgs.DataProperties.ClearEffects, true)
  eq(pArgs.DataProperties.CanHitWithoutDamage, false)

  -- Stock OnProjectileCreation did NOT run for view projectiles!
  eq(g.calls.stockOnProjCreate, 0, "stock OnProjectileCreation skipped for view projectiles")
  eq(gateState.viewProjTriggersSkipped, 3)

  -- Stock OnProjectileCreation STILL runs for local hero's own prediction projectile!
  local ownPid = g.CreateProjectileFromUnit({ Name = "ProjectileStaffSwing", Id = 40000 })
  eq(g.calls.stockOnProjCreate, 1, "local hero projectile still triggers stock handler")
  g.ExpireProjectiles({ ProjectileId = ownPid })
  eq(g.calls.stockOnProjDeath, 1, "local hero projectile death still triggers stock handler")

  -- ev2 pend immediately expires HecateMeteor via ExpireProjectiles({ ProjectileId = ..., BlockSpawns = true })
  -- AND trailing snapshot does NOT respawn it!
  View.events(view, { t = "ev2", v = 2, tick = 2, list = { { k = "pend", p = "3:p1" } } })
  View.snapshot(view, snap(3, 10.10, { hecate, ownHero, meteor, laser, poly }), 100.10)
  View.update(view, g, 100.25, 2, 40000, "F_Boss01")
  eq(view.puppets.nativeProjExpired, 1, "meteor expired on pend")
  eq(view.puppets.byKey["3:p1"], nil, "meteor removed")
  eq(g.calls.stockOnProjDeath, 1, "stock OnProjectileDeath NOT called for expired view projectile")
  eq(view.puppets.nativeProjSpawned, 3, "trailing snap did NOT respawn ended meteor")

  -- Fallback when CreateProjectileFromUnit fails: uses SJSON Thing.Graphic/GroupName, NEVER GetProjectileDataValue("Graphic")
  local badQuery = 0
  g.GetProjectileDataValue = function() badQuery = badQuery + 1; return "Wrong" end
  g.failNextProj = true
  View.events(view, { t = "ev2", v = 2, tick = 3, list = {
    { k = "proj", p = "3:p9", n = "HecateMeteor", o = "3:1", x = 700, y = 600, a = 0 } } })
  View.update(view, g, 100.30, 2, 40000, "F_Boss01")
  eq(view.puppets.nativeProjFallback, 1, "fallback counted")
  eq(badQuery, 0, "GetProjectileDataValue never queried when SJSON knows Thing.Graphic")
  local fb = view.puppets.byKey["3:p9"]
  assert(fb and not fb.nativeProj, "fallback BlankObstacle created")
  eq(fb.graphic, "HecateMeteorWarningDecal", "SJSON Thing.Graphic used")
  eq(g.objects[fb.id].group, "FX_Terrain", "SJSON GroupName used")

  -- D040 invariants: zero gate local spawns, zero foreign objects!
  eq(gateState.spawns.hidden, 0, "gateLocalSpawn hidden=0")
  eq(gateState.rejected.SpawnObstacle or 0, 0, "gate SpawnObstacle rejected=0")
  eq(gateState.rejected.DamageHero or 0, 0, "DamageHero=0")
  local loc = View.localObjects(view, g, gateState)
  eq(#loc.foreign, 0, "viewLocal foreign=0")
end)

test("guest: c=fx reticles with ScaleRadius/Group, world-coord fx(x, y), own-hero fx, and CreateAnimationsBetween", function()
  local g = guestWorld()
  local gateState = Gate.new()
  Gate.install(gateState, g, "startup")
  local view = View.new(sampleReader)
  view.puppets.gate = gateState

  local function snap(tick, time, ents)
    return {
      t = "snap2", v = 2, tick = tick, time = time,
      room = { name = "I_Boss01", inst = 4, exits = false, combat = true },
      ack = { 1, 2 },
      hud = { { hp = 50, mhp = 50, mp = 30, mmp = 30 }, { hp = 50, mhp = 50, mp = 30, mmp = 30 } },
      ents = ents,
    }
  end

  local boss = { k = "4:1", id = 10, c = "unit", n = "Hecate", x = 300, y = 300, a = 0, hp = 3000, mhp = 3000, al = true }
  local ownHero = { k = "4:2", id = 20, c = "hero", n = "_PlayerUnit", s = 2, x = 1000, y = 800, a = 0 }
  local reticle = { k = "4:3", id = 30, c = "fx", n = "BlankObstacle", x = 1100, y = 750, a = 30,
    clip = "ChronosRiftInteriorIn", sr = 430, g = "FX_Terrain_Top", sc = 1.1 }

  View.snapshot(view, snap(1, 10.0, { boss, ownHero, reticle }), 100.0)
  View.snapshot(view, snap(2, 10.05, { boss, ownHero, reticle }), 100.05)
  View.events(view, { t = "ev2", v = 2, tick = 1, list = {
    { k = "fx", x = 1400, y = 600, op = "create", name = "WorldBlastFx", g = "FX_Terrain", ox = 8, oy = -4, sc = 1.5, sr = 280, a = 90 },
    { k = "fx", e = "4:2", op = "create", name = "BossTargetWarnFx", g = "FX_Standing_Top" },
    { k = "between", name = "HeraRope", e = "4:1", e2 = "4:2", g = "FX_Standing_Add", st = true, mst = true, uz = false },
  } })
  View.update(view, g, 100.15, 2, 40000, "I_Boss01")

  -- 1) Reticle puppet spawned in FX_Terrain_Top with ScaleRadius = 430 and angle 30
  local rp = view.puppets.byKey["4:3"]
  assert(rp, "reticle puppet spawned")
  eq(view.puppets.reticlesSpawned, 1)
  eq(g.objects[rp.id].group, "FX_Terrain_Top")
  near(g.objects[rp.id].X, 1100); near(g.objects[rp.id].Y, 750); near(g.objects[rp.id].angle, 30)
  near(g.objects[rp.id].scale, 1.1)
  local foundRetAnim
  for _, a in ipairs(g.calls.setAnim) do
    if a.DestinationId == rp.id and a.Name == "ChronosRiftInteriorIn" then foundRetAnim = a end
  end
  assert(foundRetAnim, "reticle SetAnimation called")
  near(foundRetAnim.ScaleRadius, 430)

  -- 2) World-coordinate fx(x, y) played on a temp anchor at (1400, 600) with full geometry args!
  eq(view.puppets.worldFxPlayed, 1, "world fx played")
  local foundWorldFx, foundOwnFx
  for _, a in ipairs(g.calls.createAnim) do
    if a.Name == "WorldBlastFx" then foundWorldFx = a end
    if a.Name == "BossTargetWarnFx" then foundOwnFx = a end
  end
  assert(foundWorldFx, "WorldBlastFx called")
  near(g.objects[foundWorldFx.DestinationId].X, 1400)
  near(g.objects[foundWorldFx.DestinationId].Y, 600)
  near(foundWorldFx.OffsetX, 8); near(foundWorldFx.OffsetY, -4); near(foundWorldFx.Scale, 1.5); near(foundWorldFx.ScaleRadius, 280); near(foundWorldFx.Angle, 90)
  assert(foundOwnFx, "own-hero target fx played")
  eq(foundOwnFx.DestinationId, 40000)

  -- 3) CreateAnimationsBetween forwarded between boss puppet and ownHero (40000)!
  eq(view.puppets.betweenPlayed, 1)
  eq(#g.calls.between, 1)
  eq(g.calls.between[1].Animation, "HeraRope")
  eq(g.calls.between[1].Id, view.puppets.byKey["4:1"].id)
  eq(g.calls.between[1].DestinationId, 40000)
  eq(g.calls.between[1].Stretch, true)
  eq(g.calls.between[1].MaintainStretch, true)
  eq(g.calls.between[1].UseZLocation, false)

  -- 4) Reticle leaves snap2 -> automatically destroyed; temp anchor sweeps after TEMP_FX_TTL.
  local reticleObjId = rp.id
  local worldAnchorId = foundWorldFx.DestinationId
  View.snapshot(view, snap(3, 10.10, { boss, ownHero }), 100.10)
  View.snapshot(view, snap(4, 18.00, { boss, ownHero }), 108.00)
  View.update(view, g, 108.20, 2, 40000, "I_Boss01")
  eq(view.puppets.byKey["4:3"], nil, "reticle swept")
  eq(g.objects[reticleObjId], nil, "reticle Thing destroyed")
  eq(g.objects[worldAnchorId], nil, "temp world fx anchor swept after TTL")

  -- 5) Diagnostics line includes nativeFx metrics and D040 invariants hold.
  local lines = {}
  Puppet.lines(view.puppets, g, lines)
  local text = table.concat(lines, "\n")
  assert(text:find("nativeFx nativeProjSpawned=0", 1, true), text)
  assert(text:find("reticles=1", 1, true), text)
  assert(text:find("worldFx=1", 1, true), text)
  assert(text:find("between=1", 1, true), text)
  eq(gateState.spawns.hidden, 0, "no hidden local spawns")
  local loc = View.localObjects(view, g, gateState)
  eq(#loc.foreign, 0, "viewLocal foreign=0")
end)

test("live-discovered edge cases: ARC laser IdExists lifetime, same-frame instant detonate, screen UI BlankObstacle excluded", function()
  -- 1) Authority ARC laser (Speed=28 deg/s, Range=0): stays live in snap2 past
  --    0.25s while IdExists(pid) is true, and drops once IdExists becomes false.
  local g = authorityWorld()
  local game = { session = { slots = {} } }
  g.positions[100] = { 1000, 800 }
  local actors = {
    heroes = { { id = 20, kind = "_PlayerUnit", x = 1200, y = 800, hp = 50, maxHp = 50, alive = true, playerId = 1, facing = 0 } },
    enemies = { { id = 100, kind = "Hecate", x = 1000, y = 800, hp = 3000, maxHp = 3000, alive = true, facing = 0 } },
    room = { id = 7, name = "F_Boss01", exitsUnlocked = false },
  }
  WorldView.snapshot(game, g, actors, 1, 2, {})
  g.GetProjectileDataValue = function(args)
    if args.Property == "Speed" then return 28 end
    if args.Property == "Range" then return 0 end
  end
  g.spawnProjPos = { 1000, 800 }
  g._worldTime = 20.0
  local laserPid = g.CreateProjectileFromUnit({ Name = "HecateLaser", Id = 100, Angle = -30, Range = 0 })
  -- At +2.5s (> 0.25s!), IdExists is true so HecateLaser must STILL be in snap2.
  g._worldTime = 22.5
  local snapMid = WorldView.snapshot(game, g, actors, 2, 2, {})
  local foundLaser = false
  for _, e in ipairs(snapMid.ents) do
    if e.c == "proj" and e.n == "HecateLaser" then foundLaser = true end
  end
  eq(foundLaser, true, "ARC laser stays live in snap2 while IdExists=true")
  -- Once engine destroys laser (IdExists=false), it leaves snap2 on next snapshot.
  g.positions[laserPid] = nil
  g.liveProjs[laserPid] = nil
  g._worldTime = 24.5
  local snapEnd = WorldView.snapshot(game, g, actors, 3, 2, {})
  local laserStillThere = false
  for _, e in ipairs(snapEnd.ents) do
    if e.c == "proj" and e.n == "HecateLaser" then laserStillThere = true end
  end
  eq(laserStillThere, false, "ARC laser leaves snap2 once IdExists=false")

  -- 2) Screen-space UI BlankObstacle (created by CreateScreenObstacle, NOT
  --    SpawnObstacle and NOT in MapState.Reticles) must NOT be promoted to c=fx!
  g.names[9999] = "BlankObstacle"
  g.positions[9999] = { 400, 300 }
  g.SetAnimation({ DestinationId = 9999, Name = "Portrait_Hecate_Default_01" })
  local snapUi = WorldView.snapshot(game, g, actors, 4, 2, {})
  for _, e in ipairs(snapUi.ents) do
    assert(e.id ~= 9999, "CreateScreenObstacle portrait must not be synced as c=fx")
  end

  -- 3) Same-frame Fuse=0 INSTANT projectile (ChronosRipple): proj + pend on the
  --    same tick must NOT synchronously cancel via ExpireProjectiles so its
  --    DetonateFx plays on the next engine tick, while gate still suppresses OnProjectileDeath.
  local gg = guestWorld()
  local gateState = Gate.new()
  Gate.install(gateState, gg, "startup")
  gg.OnProjectileCreation({ function() gg.calls.stockOnProjCreate = gg.calls.stockOnProjCreate + 1 end })
  gg.OnProjectileDeath({ function() gg.calls.stockOnProjDeath = gg.calls.stockOnProjDeath + 1 end })
  local view = View.new(sampleReader)
  view.puppets.gate = gateState
  local function gsnap(tick, time, ents)
    return {
      t = "snap2", v = 2, tick = tick, time = time,
      room = { name = "I_Boss01", inst = 5, exits = false, combat = true },
      ack = { 1, 2 },
      hud = { { hp = 50, mhp = 50, mp = 30, mmp = 30 }, { hp = 50, mhp = 50, mp = 30, mmp = 30 } },
      ents = ents,
    }
  end
  local boss = { k = "5:1", id = 10, c = "unit", n = "Hecate", x = 500, y = 400, a = 0, hp = 3000, mhp = 3000, al = true }
  local ownHero = { k = "5:2", id = 20, c = "hero", n = "_PlayerUnit", s = 2, x = 1000, y = 800, a = 0 }
  View.snapshot(view, gsnap(1, 10.0, { boss, ownHero }), 100.0)
  View.snapshot(view, gsnap(2, 10.05, { boss, ownHero }), 100.05)
  View.events(view, Messages.ev2(2, {
    { k = "proj", p = "5:p1", n = "ChronosRipple", o = "5:1", x = 900, y = 700, a = 0, ft = true },
    { k = "pend", p = "5:p1" },
  }))
  View.update(view, gg, 100.15, 2, 40000, "I_Boss01")
  eq(view.puppets.nativeProjSpawned, 1, "ChronosRipple spawned")
  eq(view.puppets.nativeProjExpired, 1, "ChronosRipple counted expired")
  eq(#gg.calls.expireProj, 0, "same-frame INSTANT/Fuse=0 skips synchronous ExpireProjectiles")
  eq(view.puppets.byKey["5:p1"], nil, "ChronosRipple removed from byKey")
  local pid = gg.calls.createProj[1].pid
  eq(gateState.viewProjectiles[pid], true, "gate keeps viewProjectiles mark until natural OnProjectileDeath")
end)

test("D101 authority: OnProjectileCreation (args.Angle==nil) uses owner facing instead of GetAngle(pid)==0, and queries IsProjectile/ProjectileExists", function()
  local g = authorityWorld()
  local projLocCalls, projExistCalls = {}, {}
  local realProjPos = { [3000001] = { 1234, 567 } }
  local realProjAlive = { [3000001] = true }
  -- Retail engine behavior: GetAngle({ Id = pid }) returns 0; IdExists({ Id = pid }) returns false;
  -- GetLocation({ Id = pid }) returns {}; only IsProjectile=true and ProjectileExists work!
  g.GetAngle = function(args)
    if args.Id == 20 then return 180 end
    return 0
  end
  g.IdExists = function(args)
    if args.Id == 3000001 then return false end
    return g.positions[args.Id] ~= nil
  end
  g.ProjectileExists = function(args)
    projExistCalls[#projExistCalls + 1] = args.Id
    return realProjAlive[args.Id] == true
  end
  g.GetLocation = function(args)
    if args.IsProjectile then
      projLocCalls[#projLocCalls + 1] = args.Id
      local p = realProjPos[args.Id]
      return p and { X = p[1], Y = p[2] } or {}
    end
    local p = g.positions[args.Id]
    return p and { X = p[1], Y = p[2] } or {}
  end

  local game = { session = { slots = {} } }
  g.positions[20] = { 1200, 560 }
  local actors = {
    heroes = { { id = 20, kind = "_PlayerUnit", x = 1200, y = 560, hp = 50, maxHp = 50, alive = true, playerId = 1, facing = 180 } },
    enemies = {},
    room = { id = 9, name = "F_Combat01", exitsUnlocked = false },
  }
  WorldView.snapshot(game, g, actors, 1, 2, {})
  WorldView.drain(game)

  -- Player native weapon projectile: args.Angle is nil, LocationX/Y present, GetAngle(pid)==0.
  g.triggers.created({
    ProjectileId = 3000001, name = "ProjectileStaffBall", triggeredById = 20,
    LocationX = 1234, LocationY = 567, WeaponName = "WeaponStaffBall",
  })
  local evs = WorldView.drain(game)
  eq(#evs, 1, "ev2 emitted")
  local ev = evs[1].list[1]
  eq(ev.k, "proj")
  eq(ev.n, "ProjectileStaffBall")
  near(ev.a, 180, "must use owner facing 180, never locked to GetAngle(pid)==0")
  near(ev.x, 1234, "x from IsProjectile GetLocation")
  near(ev.y, 567, "y from IsProjectile GetLocation")
  assert(#projLocCalls >= 1 and projLocCalls[1] == 3000001, "GetLocation called with IsProjectile=true")

  -- Next snapshot tracks live projectile via ProjectileExists (even though IdExists==false) and moves with IsProjectile location.
  realProjPos[3000001] = { 910, 567 }
  local snap2 = WorldView.snapshot(game, g, actors, 2, 2, {})
  local found
  for _, e in ipairs(snap2.ents) do if e.c == "proj" and e.n == "ProjectileStaffBall" then found = e end end
  assert(found, "projectile kept alive via ProjectileExists")
  near(found.x, 910, "live projectile x updated via IsProjectile")
  near(found.a, 180, "live projectile angle stays 180")
  assert(#projExistCalls >= 1 and projExistCalls[1] == 3000001, "ProjectileExists queried")

  -- When ProjectileExists turns false, snapshot drops it cleanly.
  realProjAlive[3000001] = false
  local snap3 = WorldView.snapshot(game, g, actors, 3, 2, {})
  local stillThere = false
  for _, e in ipairs(snap3.ents) do if e.c == "proj" and e.n == "ProjectileStaffBall" then stillThere = true end end
  eq(stillThere, false, "projectile removed once ProjectileExists==false")
end)

-- --------------------------------------------------------- installed SJSON ----

if scriptsDir then
  local contentDir = scriptsDir:gsub("[/\\]Scripts[/\\]?$", "")
  local function diskReader(rel)
    local f = io.open(contentDir .. "/" .. rel, "rb")
    if not f then return nil end
    local text = f:read("*a")
    f:close()
    return text
  end

  test("installed SJSON: all 16 projectile SJSON files parse cleanly and resolve Hecate/Boss Thing.Graphic, GroupName, AttachToOwner", function()
    local P = Present.new(diskReader)
    local meteor = Present.projectile(P, "HecateMeteor")
    eq(next(P.fileErrors), nil, "zero SJSON parse errors across all 16 projectile files")
    assert(meteor and meteor.known, "HecateMeteor found")
    eq(meteor.graphic, "HecateMeteorWarningDecal")
    eq(meteor.group, "FX_Terrain")
    eq(meteor.attachToOwner, false)
    eq(meteor.detonateFx, "HecateMeteorImpact")
    near(meteor.fuse, 1.6)

    local laser = Present.projectile(P, "HecateLaser")
    assert(laser and laser.known, "HecateLaser found")
    eq(laser.attachToOwner, true)
    eq(laser.type, "ARC")
    eq(laser.group, "FX_Standing_Add")
    eq(laser.dissipateFx, "HecateLaserEnd")

    local torchRing = Present.projectile(P, "HecateTorchRing")
    eq(torchRing.graphic, "TorchRingHecateFx")
    eq(torchRing.group, "FX_Terrain")

    local dsRing = Present.projectile(P, "HecateDSRing")
    eq(dsRing.graphic, "HecateDarksideRing")
    eq(dsRing.group, "FX_Terrain")

    local wolf = Present.projectile(P, "HecateWolfHowlBlast")
    eq(wolf.graphic, "HecateWolfHowlNova")
    eq(wolf.group, "FX_Terrain")

    local ranged = Present.projectile(P, "HecateRanged")
    eq(ranged.graphic, "HecateRangedOrbStart")
    near(ranged.scale, 2.5)

    local poly = Present.projectile(P, "HecatePolymorph")
    eq(poly.graphic, "HecatePolymorphProjectile")
    eq(poly.type, "HOMING")
  end)
end

print(("native_fx: %d passed, %d failed"):format(passed, failures))
if failures > 0 then os.exit(1) end
