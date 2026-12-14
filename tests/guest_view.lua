-- Guest view v2: gate, puppets, interpolation and event timeline, offline.
--   lua tests/guest_view.lua
local root = (arg and arg[0] or ""):match("^(.*)[/\\]tests[/\\]guest_view%.lua$") or "."

local function loader()
  local environment = setmetatable({}, { __index = _G })
  local modules = {}
  function environment.import(path)
    if not modules[path] then
      modules[path] = assert(loadfile(root .. "/src/" .. path, "t", environment))()
    end
    return modules[path]
  end
  return environment
end

local env = loader()
local Gate = env.import("hack/guest_gate.lua")
local GateStatus = env.import("hack/guest_gate_status.lua")
local Puppet = env.import("hack/puppet.lua")
local View = env.import("client/view.lua")
local Connection = env.import("client/connection.lua")
local Codec = env.import("protocol/codec.lua")

local failures, passed = 0, 0
local function test(name, fn)
  local ok, err = pcall(fn)
  if ok then passed = passed + 1; print("ok   " .. name)
  else failures = failures + 1; print("FAIL " .. name); print(tostring(err)) end
end
local function eq(actual, expected, label)
  if actual ~= expected then
    error((label or "assert") .. ": expected " .. tostring(expected) .. ", got " .. tostring(actual), 2)
  end
end
local function near(actual, expected, label)
  if type(actual) ~= "number" or math.abs(actual - expected) > 1e-6 then
    error((label or "near") .. ": expected " .. tostring(expected) .. ", got " .. tostring(actual), 2)
  end
end

-- ---------------------------------------------------------------- gate ----

local function stockGame()
  local calls = {}
  local g = { calls = calls, SessionState = {}, SessionMapState = { DeferredUnitInitialization = { [5] = "Brawler" } },
    RoomData = { F_Combat01 = { Name = "F_Combat01" } }, CombatControlsDefaults = { "Attack1" } }
  local function spy(name, result)
    g[name] = function(...)
      calls[#calls + 1] = name
      calls[name] = (calls[name] or 0) + 1
      return result
    end
  end
  for _, name in ipairs({ "RestoreUnlockRoomExits", "StartEncounter", "SetupUnit", "Kill", "SpawnRoomReward",
    "UnlockRoomExits", "RequestSave", "SaveCheckpoint", "Save", "ValidateCheckpoint", "SetupPreActivatedEnemies",
    "LeaveRoom", "DamageHero", "PlayTextLines", "PlayTextLine" }) do
    spy(name, "stock " .. name)
  end
  g.StartRoom = function(currentRun, currentRoom)
    calls[#calls + 1] = "StartRoom"
    calls.StartRoom = (calls.StartRoom or 0) + 1
    g.SetupHeroObject(currentRun)
    g.SwitchActiveUnit({ Id = currentRun.Hero.ObjectId })
    g.DisableRoomTraps()
    g.LoadSpawnPackages({ Room = currentRoom })
    g.SetupPreActivatedEnemies(currentRun, currentRoom)
    g.SetupRoomArt(currentRun, currentRoom)
    g.FadeIn({ Duration = 0.5 })
    g.StartEncounter(currentRun, currentRoom)
    g.SpawnRoomReward(currentRoom)
    g.UnlockRoomExits(currentRun, currentRoom)
    return "stock StartRoom"
  end
  for _, name in ipairs({ "CreateCameraWalls", "AddInputBlock", "SetupHeroObject", "ValidateMaxHealth", "ValidateMaxMana",
    "SwitchActiveUnit", "DisableRoomTraps", "LoadSpawnPackages", "FadeOut", "SetupRoomArt", "SetConfigOption",
    "SetCameraClamp", "Teleport", "LockCamera", "AdjustZoom", "FadeIn", "RemoveInputBlock", "UpdateWeaponMana",
    "RefillMana", "ToggleCombatControl", "ShowCombatUI", "CheckDashOverride", "SetPlayerVulnerable" }) do
    spy(name)
  end
  g.GetDefaultClampIds = function() return { 1, 2 } end
  g.SetPlayerInvulnerable = function(flag)
    calls[#calls + 1] = "SetPlayerInvulnerable:" .. flag
    g.CurrentRun.Hero.InvulnerableFlags[flag] = true
  end
  g.CurrentRun = { RoomHistory = {}, Hero = { ObjectId = 40000, Health = 30, InvulnerableFlags = {} },
    CurrentRoom = { Name = "F_Combat01", Encounter = { Name = "FIntroFight" } } }
  return g
end

test("gate wraps every stock entry, refuses and counts, and replaces StartRoom", function()
  local g = stockGame()
  local originals = {}
  for _, name in ipairs(Gate.REJECT) do originals[name] = g[name] end
  originals.StartRoom = g.StartRoom
  local state = Gate.new()
  Gate.install(state, g, "RoomLogic.lua")
  for _, name in ipairs(Gate.REJECT) do
    if g[name] == originals[name] then error(name .. " not wrapped") end
  end
  eq(g.StartEncounter(g.CurrentRun, g.CurrentRun.CurrentRoom, {}), nil, "refused StartEncounter returns nil")
  g.Kill({}, {})
  g.Kill({}, {})
  g.RequestSave({})
  g.SaveCheckpoint({})
  eq(state.rejected.StartEncounter, 1)
  eq(state.rejected.Kill, 2)
  eq(state.rejected.RequestSave, 1)
  eq(state.rejected.SaveCheckpoint, 1)
  eq(g.calls.StartEncounter, nil, "stock StartEncounter body ran")
  eq(g.calls.Kill, nil, "stock Kill body ran")
  eq(g.calls.RequestSave, nil)
  -- OnAnyLoad -> StartRoom runs retail StartRoom inside D040 sandbox (D136 A1 & S2):
  -- Phase 1 performs room state setup with ZERO visual calls and ZERO forbidden spawns/encounters.
  g.StartRoom(g.CurrentRun, g.CurrentRun.CurrentRoom)
  eq(g.calls.StartRoom, 1, "retail StartRoom ran inside D040 sandbox")
  eq(state.startRoom, 1)
  eq(g.calls.SetupHeroObject, 1)
  eq(g.calls.SwitchActiveUnit, 1)
  eq(g.calls.ToggleCombatControl, 1)
  eq(g.calls.LockCamera, nil, "D136 S2: Phase 1 makes zero camera calls")
  eq(g.calls.FadeIn, nil, "D136 S2: Phase 1 makes zero FadeIn calls")
  eq(g.calls.LoadSpawnPackages, 1)
  eq(g.calls.SetupPreActivatedEnemies, nil, "map units were set up")
  eq(g.calls.StartEncounter, nil, "sandboxed StartEncounter did not run")
  eq(g.calls.SpawnRoomReward, nil)
  eq(g.calls.UnlockRoomExits, nil)
  -- Phase 2: standalone read-only visual projection pass executes camera & fade.
  eq(Gate.projectRoomVisuals(state, g), true)
  eq(g.calls.LockCamera, 1)
  eq(g.calls.FadeIn, 1)
  eq(g.SessionMapState.DeferredUnitInitialization, nil)
  eq(g.SessionState.BlockSpawns, true)
  eq(g.SessionState.BlockHeroDeath, true)
  eq(g.CurrentRun.Hero.InvulnerableFlags.H2TGuest, true)
  eq(state.heroHp, 30)
  -- Install order evidence: the StartRoom wrapper came before the first call.
  if not (state.startRoomInstalledSeq < state.firstStartRoomSeq) then error("install after StartRoom") end
  local lines = {}
  g.ActiveEnemies, g.RequiredKillEnemies = {}, {}
  GateStatus.lines(state, g, lines)
  local text = table.concat(lines, "\n")
  assert(text:find("installedBeforeStartRoom=true", 1, true), text)
  assert(text:find("StartEncounter=1 SetupUnit=0 Kill=2", 1, true), text)
  assert(text:find("registry ActiveEnemies count=0", 1, true), text)
  -- ExitsUnlocked rooms enter through RestoreUnlockRoomExits: same guest path.
  g.RestoreUnlockRoomExits(g.CurrentRun, g.CurrentRun.CurrentRoom)
  eq(state.startRoom, 2)
  eq(g.calls.RestoreUnlockRoomExits, nil)
end)

test("gate wraps a target defined by a later script and restores all originals", function()
  local g = stockGame()
  local kill = g.Kill
  g.Kill = nil
  local state = Gate.new()
  Gate.install(state, g, "RoomLogic.lua")
  eq(g.Kill, nil)
  g.Kill = kill -- CombatLogic.lua defines it after RoomLogic.lua
  Gate.install(state, g, "CombatLogic.lua")
  if g.Kill == kill then error("late Kill not wrapped") end
  g.Kill()
  eq(state.rejected.Kill, 1)
  local found
  for _, line in ipairs(state.log) do if line:find("installed Kill via CombatLogic.lua", 1, true) then found = true end end
  eq(found, true, "install log")
  -- One registry layer per target (hack/hooks.lua).
  local Hooks = loader().import("hack/hooks.lua")
  eq(Hooks.depth(state.hooks, g, "Kill"), 1, "Kill hooked once")
  local originals = {}
  for name, chain in pairs(state.hooks.chains) do originals[name] = chain.original end
  Gate.uninstall(state, g)
  for name, fn in pairs(originals) do eq(g[name], fn, name .. " restored") end
  eq(g.Kill, kill)
  eq(g.Kill(), "stock Kill")
  eq(state.rejected.Kill, 1, "restored Kill still counted")
  eq(next(state.hooks.chains), nil)
end)

test("a hot reload restores the old wrappers and reinstalls the new module on the same counters", function()
  local g = stockGame()
  local stockStart, stockSave = g.StartRoom, g.RequestSave
  local state = Gate.new()
  Gate.install(state, g, "load")
  g.RequestSave()
  local oldWrapper = g.RequestSave
  -- The reload coordinator: previous module uninstalls, candidate installs.
  local Fresh = loader().import("hack/guest_gate.lua")
  if Fresh == Gate then error("expected a fresh module instance") end
  Gate.uninstall(state, g)
  eq(g.RequestSave, stockSave)
  Fresh.install(state, g, "load")
  if g.RequestSave == oldWrapper or g.RequestSave == stockSave then error("new wrapper not installed") end
  g.RequestSave()
  eq(state.rejected.RequestSave, 2)
  eq(g.calls.RequestSave, nil)
  Fresh.uninstall(state, g)
  eq(g.StartRoom, stockStart)
  eq(g.RequestSave, stockSave)
end)

-- -------------------------------------------------------------- puppets ----

local function world()
  local objects, nextId, calls = {}, 900000, { SetAnimation = {}, SetupUnit = 0 }
  local g = { objects = objects, calls = calls, SessionState = { MapLoads = 1 }, SessionMapState = {},
    EnemyData = { Brawler = { LoadPackages = { "BiomeF" } }, Screamer = {} },
    ObstacleData = { ErebusExitDoor = { UnlockedAnimation = "ErebusExitDoorUnlocked" } } }
  local function spawn(kind, args)
    nextId = nextId + 1
    objects[nextId] = { kind = kind, name = args.Name, X = args.LocationX or 0, Y = args.LocationY or 0,
      groups = { EnemyTeam = kind == "unit" }, props = {}, useable = true }
    return nextId
  end
  g.IdExists = function(args) return objects[args.Id] ~= nil end
  g.SpawnUnit = function(args) assert(objects[args.DestinationId], "anchor"); return spawn("unit", args) end
  g.SpawnObstacle = function(args) return spawn("obstacle", args) end
  g.SetupUnit = function() calls.SetupUnit = calls.SetupUnit + 1 end
  g.LoadPackages = function(args) calls.packages = (calls.packages or 0) + 1 end
  g.Destroy = function(args) assert(objects[args.Id].kind ~= "map", "destroyed a map object"); objects[args.Id] = nil end
  g.Teleport = function(args)
    local o = objects[args.Id]
    o.X, o.Y, o.teleports = args.OffsetX, args.OffsetY, (o.teleports or 0) + 1
  end
  g.SetAngle = function(args) assert(objects[args.Id].kind ~= "unit", "SetAngle on a unit"); objects[args.Id].angle = args.Angle end
  g.SetGoalAngle = function(args) assert(args.CompleteAngle); objects[args.Id].angle = args.Angle end
  g.SetAnimation = function(args)
    objects[args.DestinationId].animation = args.Name
    calls.SetAnimation[#calls.SetAnimation + 1] = args.DestinationId .. ":" .. args.Name
  end
  g.SetThingProperty = function(args) objects[args.DestinationId].props[args.Property] = args.Value end
  g.SetUnitProperty = function(args) objects[args.DestinationId].props[args.Property] = args.Value end
  g.SetScale = function(args) objects[args.Id].scale = args.Fraction end
  g.AddToGroup = function(args)
    if args.Name then objects[args.Id].groups[args.Name] = true end
    for _, n in ipairs(args.Names or {}) do objects[args.Id].groups[n] = true end
  end
  g.RemoveFromGroup = function(args) for _, n in ipairs(args.Names) do objects[args.Id].groups[n] = false end end
  g.UseableOff = function(args) objects[args.Id].useable = false end
  g.SetInvulnerable = function(args) objects[args.Id].invulnerable = true end
  g.Activate = function(args) objects[args.Id].active = true end
  g.GetName = function(args) return objects[args.Id] and objects[args.Id].name end
  g.GetLocation = function(args) local o = objects[args.Id]; return o and { X = o.X, Y = o.Y } end
  g.CreateAnimation = function(args) calls.fx = (calls.fx or 0) + 1 end
  objects[40000] = { kind = "map", name = "_PlayerUnit", X = 1000, Y = 800, groups = {}, props = {} }
  objects[557401] = { kind = "map", name = "ErebusExitDoor", X = 1500, Y = 300, groups = {}, props = {} }
  return g
end

local function snap(tick, time, inst, ents)
  return { t = "snap2", v = 2, tick = tick, time = time, room = { name = "F_Combat01", inst = inst, exits = false, combat = true },
    ack = { 0, 7, 0, 0 }, hud = { false, { hp = 30, mhp = 30, mp = 60, mmp = 60 }, false, false }, ents = ents }
end

local function brawler(k, x, y, a) return { k = k, id = 40388, c = "unit", n = "Brawler", x = x, y = y, a = a, hp = 255, mhp = 255, al = true } end
local function peer(x, y) return { k = "7:3", id = 40211, c = "hero", n = "_PlayerUnit", s = 1, x = x, y = y, a = 0 } end
local function own(x, y) return { k = "7:4", id = 40212, c = "hero", n = "_PlayerUnit", s = 2, x = x, y = y, a = 0 } end
local function door(st) return { k = "7:12", id = 557401, c = "obj", n = "ErebusExitDoor", st = st } end

-- Feeds snapshots at local receive time = time + 90, then renders at now.
local function drive(view, g, snaps, now)
  for _, s in ipairs(snaps) do
    assert(View.validSnap2(s, 4), "invalid test snapshot")
    View.snapshot(view, s, s.time + 90)
  end
  View.update(view, g, now, 2, 40000, "F_Combat01")
end

test("puppets spawn isolated without SetupUnit and map objects are driven in place", function()
  local g, view = world(), View.new()
  drive(view, g, { snap(1, 10.0, 7, { brawler("7:9", 100, 200, 90), peer(300, 400), own(1000, 800), door("locked") }),
    snap(2, 10.05, 7, { brawler("7:9", 100, 200, 90), peer(300, 400), own(1000, 800), door("locked") }) }, 100.30)
  local p = view.puppets.byKey["7:9"]
  local o = g.objects[p.id]
  eq(o.kind, "unit")
  eq(o.name, "Brawler")
  eq(g.calls.SetupUnit, 0, "SetupUnit")
  eq(o.props.CollideWithUnits, false)
  eq(o.props.CollideWithObstacles, false)
  eq(o.props.StopsProjectiles, false)
  eq(o.groups.EnemyTeam, false)
  eq(o.useable, false)
  eq(o.invulnerable, true)
  eq(o.X, 100); eq(o.Y, 200); eq(o.angle, 90)
  eq(g.calls.packages, 2, "Brawler packages")
  local hero = g.objects[view.puppets.byKey["7:3"].id]
  eq(hero.name, "BlankObstacle")
  eq(hero.props.GrannyModel, "Melinoe_Mesh")
  eq(hero.props.StopsProjectiles, false)
  eq(hero.animation, "MelinoeIdle")
  eq(view.puppets.byKey["7:4"], nil, "own seat is the local hero, not a puppet")
  local d = view.puppets.byKey["7:12"]
  eq(d.native, true)
  eq(d.id, 557401)
  eq(g.objects[557401].active, true)
  eq(view.puppets.spawned, 2, "only unit and peer hero spawned")
  -- Door unlocks: stock unlocked animation on the map object itself.
  drive(view, g, { snap(3, 10.10, 7, { brawler("7:9", 100, 200, 90), peer(300, 400), own(1000, 800), door("unlocked") }) }, 100.40)
  eq(g.objects[557401].animation, "ErebusExitDoorUnlocked")
  eq(d.stateChanges, 1)
end)

test("hostile enemy puppets keep EnemyTeam and projectile collision when combat onLocalHit is bound, and disarm on death", function()
  local g, view = world(), View.new()
  view.puppets.gate = { onLocalHit = function() end }
  drive(view, g, { snap(1, 10.0, 7, { brawler("7:9", 100, 200, 90), peer(300, 400), own(1000, 800) }),
    snap(2, 10.05, 7, { brawler("7:9", 100, 200, 90), peer(300, 400), own(1000, 800) }) }, 100.30)
  local p = view.puppets.byKey["7:9"]
  local o = g.objects[p.id]
  eq(o.groups.EnemyTeam, true, "live hostile puppet stays in EnemyTeam for local OnHit & AutoLock")
  eq(o.groups.HeroTeam, false, "HeroTeam still removed")
  eq(o.props.StopsProjectiles, nil, "StopsProjectiles left at retail default while alive")
  eq(o.props.ImmuneToForce, true, "ImmuneToForce prevents local knockback desync")
  eq(o.invulnerable, true, "invulnerable locally so authority adjudicates HP")
  -- Once dead, corpse sheds EnemyTeam and StopsProjectiles immediately.
  local deadBrawler = brawler("7:9", 100, 200, 90)
  deadBrawler.hp = 0
  deadBrawler.al = false
  drive(view, g, { snap(3, 10.10, 7, { deadBrawler, peer(300, 400), own(1000, 800) }) }, 100.40)
  eq(o.groups.EnemyTeam, false, "dead puppet drops EnemyTeam")
  eq(o.props.StopsProjectiles, false, "dead puppet stops blocking projectiles")
end)

test("puppets keep their Thing per entity key, rebuild on a new key or room instance", function()
  local g, view = world(), View.new()
  drive(view, g, { snap(1, 10.0, 7, { brawler("7:9", 0, 0, 0), peer(0, 0) }),
    snap(2, 10.05, 7, { brawler("7:9", 10, 0, 0), peer(0, 0) }) }, 100.20)
  local first = view.puppets.byKey["7:9"].id
  drive(view, g, { snap(3, 10.10, 7, { brawler("7:9", 20, 0, 0), peer(0, 0) }) }, 100.25)
  eq(view.puppets.byKey["7:9"].id, first, "same key, same Thing")
  -- The same key now names another kind: a new Thing.
  local other = brawler("7:9", 20, 0, 0); other.n = "Screamer"
  drive(view, g, { snap(4, 10.15, 7, { other, peer(0, 0) }) }, 100.30)
  local second = view.puppets.byKey["7:9"].id
  if second == first then error("key reused with another unit kept the old Thing") end
  eq(g.objects[first], nil, "old Thing destroyed")
  -- Entity gone from the snapshot: destroyed.
  drive(view, g, { snap(5, 10.20, 7, { peer(0, 0) }) }, 100.35)
  eq(view.puppets.byKey["7:9"], nil)
  eq(g.objects[second], nil)
  -- New room instance: every puppet destroyed and rebuilt.
  local heroBefore = view.puppets.byKey["7:3"].id
  drive(view, g, { snap(6, 10.25, 8, { peer(0, 0) }) }, 100.40)
  eq(view.puppets.rebuilds, 1)
  eq(g.objects[heroBefore], nil, "old instance hero destroyed")
  if view.puppets.byKey["7:3"].id == heroBefore then error("not rebuilt") end
  eq(view.puppets.inst, 8)
  -- A new local map load forgets ids without destroying (the engine did).
  g.SessionState.MapLoads = 2
  local kept = view.puppets.byKey["7:3"].id
  drive(view, g, { snap(7, 10.30, 8, { peer(0, 0) }) }, 100.45)
  if g.objects[kept] == nil then error("destroyed a possibly reused id after map load") end
end)

test("a unit Thing moved or turned by its own clip is put back on the authority pose", function()
  local g, view = world(), View.new()
  local still = { brawler("7:9", 100, 200, 90) }
  drive(view, g, { snap(1, 10.0, 7, still), snap(2, 10.05, 7, still) }, 100.2)
  local o = g.objects[view.puppets.byKey["7:9"].id]
  g.GetAngle = function(args) return g.objects[args.Id].angle end
  o.X, o.angle = 175, 255 -- the attack clip lunged and turned the Thing
  drive(view, g, { snap(3, 10.10, 7, still) }, 100.25)
  eq(o.X, 100); eq(o.Y, 200); eq(o.angle, 90)
  eq(view.puppets.corrections, 1)
  local teleports = o.teleports
  drive(view, g, { snap(4, 10.15, 7, still) }, 100.30)
  eq(o.teleports, teleports, "no teleport while the Thing stays on the pose")
end)

-- -------------------------------------------------------- interpolation ----

test("interpolation trails two periods and blends position and shortest angle", function()
  local g, view = world(), View.new()
  local snaps = {
    snap(10, 10.00, 7, { brawler("7:9", 0, 0, 350) }),
    snap(11, 10.05, 7, { brawler("7:9", 100, -40, 10) }),
    snap(12, 10.10, 7, { brawler("7:9", 200, -80, 30) }),
  }
  drive(view, g, snaps, 100.125)
  near(View.authorityNow(view, 100.125), 10.125, "authority clock")
  near(View.period(view), 0.05, "period")
  near(view.renderTime, 10.025, "render time")
  near(view.delay, 0.075, "delay behind the newest snapshot")
  near(view.renderTick, 10.5, "render tick")
  local o = g.objects[view.puppets.byKey["7:9"].id]
  near(o.X, 50, "x"); near(o.Y, -20, "y"); near(o.angle, 0, "angle wraps through 0")
  View.update(view, g, 100.16, 2, 40000, "F_Combat01")
  near(o.X, 120, "x at 10.06"); near(o.Y, -48, "y at 10.06"); near(o.angle, 14, "angle at 10.06")
  -- Past the newest snapshot (within 250ms stale timeout) the newest position holds;
  -- past 250ms without fresh snapshots the puppet freezes (D137 §3.1).
  View.update(view, g, 100.28, 2, 40000, "F_Combat01")
  near(o.X, 200); near(o.Y, -80)
  View.update(view, g, 101, 2, 40000, "F_Combat01")
  eq(view.puppetsFrozen, true)
  near(o.X, 200); near(o.Y, -80)
  -- A late (older) snapshot is ignored.
  eq(View.snapshot(view, snap(11, 10.05, 7, { brawler("7:9", 999, 999, 0) }), 101), nil)
end)

test("authority time running faster than the wall keeps two periods of buffer", function()
  local g, view = world(), View.new()
  local ents = { brawler("7:9", 0, 0, 0) }
  -- 20 Hz on the wall, 0.0556 s of authority game time per step (rate 1.112).
  for i = 0, 30 do View.snapshot(view, snap(100 + i, 10 + i * 0.0556, 7, ents), 50 + i * 0.05) end
  near(view.rate, 0.0556 / 0.05, "rate")
  local now = 50 + 30 * 0.05 + 0.02
  View.update(view, g, now, 2, 40000, "F_Combat01")
  near(view.delay, 2 * 0.0556 - 0.02 * view.rate, "delay in authority seconds")
  eq(view.starved, nil, "never ran past the newest snapshot")
end)

test("the local hero is aligned once per room instance, then only its deviation is recorded", function()
  local g, view = world(), View.new()
  local peerStill = peer(300, 400)
  drive(view, g, { snap(1, 10.0, 7, { own(1003, 804), peerStill }), snap(2, 10.05, 7, { own(1003, 804), peerStill }) }, 100.2)
  eq(view.alignments, 1)
  eq(g.objects[40000].X, 1003, "local hero teleported to the seat's authority x")
  eq(g.objects[40000].Y, 804)
  near(view.deviation.last, 0)
  local peerId = view.puppets.byKey["7:3"].id
  local teleports = g.objects[peerId].teleports
  -- The player walks the local hero with stock controls: no realignment, the
  -- peer puppet (still on the authority) does not move with it.
  for step = 1, 6 do
    g.objects[40000].X, g.objects[40000].Y = 1003 + 3 * step, 804 + 4 * step
    drive(view, g, { snap(2 + step, 10.05 + step * 0.05, 7, { own(1003, 804), peerStill }) }, 100.2 + step * 0.05)
  end
  eq(view.alignments, 1)
  near(view.deviation.last, 30, "3-4-5 times 6")
  eq(g.objects[peerId].X, 300); eq(g.objects[peerId].Y, 400)
  eq(g.objects[peerId].teleports, teleports, "peer puppet moved while only the local hero walked")
  -- A new room instance aligns again.
  drive(view, g, { snap(20, 11.0, 8, { own(500, 600) }) }, 101.2)
  eq(view.alignments, 2)
  eq(g.objects[40000].X, 500)
end)

-- PlayerUnits.sjson extract (D041 derivation: client/present.lua).
local function heroData(relative)
  if relative == "Game/Units/PlayerUnits.sjson" then
    return '{ Units = [ { Name = "_PlayerUnit" MoveGraphic = "MelinoeRun" Thing = { Graphic = "MelinoeIdle" } } ] }'
  end
end

test("a peer hero runs or idles by the derived velocity rule; an anim event outside the data is the fallback", function()
  local g, view = world(), View.new(heroData)
  local moving = peer(0, 0); moving.vx, moving.vy = 120, 0
  drive(view, g, { snap(1, 10.0, 7, { moving }), snap(2, 10.05, 7, { moving }) }, 100.2)
  local p = view.puppets.byKey["7:3"]
  eq(g.objects[p.id].animation, "MelinoeRun")
  local calls = p.animCalls
  drive(view, g, { snap(3, 10.10, 7, { moving }) }, 100.25)
  eq(p.animCalls, calls, "still running: no restart")
  drive(view, g, { snap(4, 10.15, 7, { peer(0, 0) }) }, 100.30)
  eq(g.objects[p.id].animation, "MelinoeIdle")
  -- A clip the hero's data does not derive plays as the fallback until the
  -- derived clip changes.
  View.events(view, { t = "ev2", v = 2, tick = 4, list = { { k = "anim", e = "7:3", clip = "Melinoe_Staff_Cast_Start" } } })
  drive(view, g, { snap(5, 10.20, 7, { peer(0, 0) }) }, 100.40)
  eq(g.objects[p.id].animation, "Melinoe_Staff_Cast_Start")
  eq(p.source, "event-fallback")
  drive(view, g, { snap(6, 10.25, 7, { moving }), snap(7, 10.30, 7, { moving }), snap(8, 10.35, 7, { moving }) }, 100.55)
  eq(g.objects[p.id].animation, "MelinoeRun")
  eq(p.source, "derived")
end)

-- --------------------------------------------------------------- events ----

test("events play when the render timeline reaches their tick and anim only calls SetAnimation on a clip change", function()
  local g, view = world(), View.new()
  g.GetProjectileDataValue = function(args)
    if args.Name == "BrawlerMelee" and args.Property == "Graphic" then return "BrawlerSwipeBase" end
  end
  local ents = { brawler("7:9", 0, 0, 0) }
  for i = 0, 6 do View.snapshot(view, snap(100 + i, 10 + i * 0.05, 7, ents), 100 + i * 0.05) end
  View.events(view, { t = "ev2", v = 2, tick = 103, list = {
    { k = "anim", e = "7:9", clip = "Enemy_Brawler_Move" },
    { k = "proj", p = "7:p41", n = "BrawlerMelee", o = "7:9", x = 0, y = 0, a = 90, spd = 100, rng = 600 } } })
  View.events(view, { t = "ev2", v = 2, tick = 104, list = { { k = "anim", e = "7:9", clip = "Enemy_Brawler_Move" } } })
  View.events(view, { t = "ev2", v = 2, tick = 105, list = { { k = "anim", e = "7:9", clip = "Enemy_Brawler_Idle" },
    { k = "pend", p = "7:p41" } } })
  -- now - 90.1 = render time; tick 102.9 at 10.145
  View.update(view, g, 100.245, 2, 40000, "F_Combat01")
  near(view.renderTick, 102.9)
  eq(#g.calls.SetAnimation, 0, "played early")
  View.update(view, g, 100.26, 2, 40000, "F_Combat01")
  eq(#g.calls.SetAnimation, 2, "brawler clip + projectile graphic")
  local brawlerId = view.puppets.byKey["7:9"].id
  eq(g.calls.SetAnimation[1], brawlerId .. ":Enemy_Brawler_Move")
  local proj = view.puppets.byKey["7:p41"]
  eq(g.objects[proj.id].animation, "BrawlerSwipeBase")
  eq(g.objects[proj.id].props.StopsProjectiles, false)
  -- Projectile moves along 90 degrees (up): y decreases by spd * dt.
  View.update(view, g, 100.305, 2, 40000, "F_Combat01")
  eq(view.played, 3)
  eq(#g.calls.SetAnimation, 2, "same clip again must not restart the animation")
  near(g.objects[proj.id].X, 0); near(g.objects[proj.id].Y, -4.5, "projectile y")
  View.update(view, g, 100.36, 2, 40000, "F_Combat01")
  eq(#g.calls.SetAnimation, 3)
  eq(g.calls.SetAnimation[3], brawlerId .. ":Enemy_Brawler_Idle")
  eq(view.puppets.byKey["7:p41"], nil, "projectile ended")
  eq(g.objects[proj.id], nil)
  eq(view.eventCounts.pend, 1)
  eq(view.puppets.byKey["7:9"].animCalls, 2)
end)

test("the guest follows the authority map with a stock LoadMap and rebuilds after the load", function()
  local g, view = world(), View.new()
  local state = Gate.new()
  local loads = {}
  g.RoomData = { F_Combat01 = { Name = "F_Combat01" }, F_Reprieve01 = { Name = "F_Reprieve01" } }
  g.CurrentRun = { CurrentRoom = { Name = "F_Reprieve01" }, Hero = { ObjectId = 40000 } }
  g.CreateRoom = function(data, args)
    eq(args.SkipChooseReward, true); eq(args.SkipChooseEncounter, true)
    return { Name = data.Name }
  end
  local pending
  g.thread = function(fn) pending = fn end
  g.LoadMap = function(args) loads[#loads + 1] = args.Name end
  Gate.install(state, g, "test")
  local ents = { brawler("7:9", 1, 2, 0), own(1100, 900) }
  for i = 1, 3 do View.snapshot(view, snap(i, 10 + i * 0.05, 7, ents), 100 + i * 0.05) end
  local follow = View.update(view, g, 100.3, 2, 40000, g.CurrentRun.CurrentRoom.Name)
  eq(follow, "F_Combat01")
  eq(next(view.puppets.byKey), nil, "no puppets on the wrong map")
  eq(Gate.follow(state, g, follow), "loading")
  eq(g.CurrentRun.CurrentRoom.Name, "F_Combat01")
  eq(g.CurrentRun.CurrentRoom.Encounter.Name, "F_Combat01")
  eq(Gate.follow(state, g, follow), "loading", "one load at a time")
  pending()
  eq(#loads, 1); eq(loads[1], "F_Combat01")
  eq(state.following, nil)
  eq(state.follows, 1)
  -- The map load ran OnAnyLoad -> guest StartRoom; the view now draws and aligns.
  g.SessionState.MapLoads = 2
  eq(View.update(view, g, 100.31, 2, 40000, "F_Combat01"), nil)
  eq(view.alignments, 1)
  eq(g.objects[40000].X, 1100)
  eq(g.objects[view.puppets.byKey["7:9"].id].name, "Brawler")
  for _, name in ipairs(Gate.REJECT) do eq(state.rejected[name], nil, name) end
end)

-- ----------------------------------------------------------- connection ----

test("the client declares view=2 and validates snap2/ev2 on its real accept path", function()
  local BinWire = env.import("protocol/bin_wire.lua")
  local sent, inbox = {}, ""
  local api = { gettime = function() return 50 end }
  api.tcp = function()
    return {
      settimeout = function() return 1 end,
      connect = function() return 1 end,
      send = function(_, data) sent[#sent + 1] = data; return #data end,
      receive = function(_, n)
        if #inbox == 0 then return nil, "timeout", "" end
        local take = inbox:sub(1, n)
        inbox = inbox:sub(#take + 1)
        if #take < n then return nil, "timeout", take end
        return take
      end,
      close = function() end,
    }
  end
  local function frame4(body)
    return string.char(
      math.floor(#body / 16777216) % 256,
      math.floor(#body / 65536) % 256,
      math.floor(#body / 256) % 256,
      #body % 256
    ) .. body
  end
  local function binSnap(tick, time, inst, ents)
    local s = snap(tick, time, inst, ents)
    s._binWire = true
    return s
  end
  local view = View.new()
  local client = assert(Connection.connect(api, 27780, "Guest", "127.0.0.1", false, view))
  local hello = assert(Codec.decode(sent[1]:sub(5)))
  eq(hello.t, "hello"); eq(hello.view, 2); eq(hello.bin, BinWire.VERSION)
  -- Every client is a view client: none connects without a view state.
  eq(pcall(Connection.connect, api, 27780, "Guest", "127.0.0.1", false), false, "client without a view")
  eq(client:accept({ t = "welcome", protocol = 1, playerId = 2, maxPlayers = 4, bin = BinWire.VERSION }), true)
  -- Opus S-2: legacy non-BinWire Codec text-object snap2 is strictly rejected!
  eq(client:accept(snap(1, 5, 7, { brawler("7:9", 1, 2, 3) })), false, "raw text snap2 without BinWire rejected")
  -- Real BinWire TAG_SNAP wire frame delivered through Tcp -> Connection:poll succeeds!
  local enc = BinWire.newEncoder()
  inbox = frame4(BinWire.encodeSnap(enc, snap(1, 5, 7, { brawler("7:9", 1, 2, 3) })))
  local polled, pollErr = client:poll()
  eq(pollErr, nil, "real BinWire TAG_SNAP poll ok")
  eq(#polled, 1, "real BinWire TAG_SNAP applied")
  eq(client:accept(binSnap(1, 5, 7, {})), nil, "same tick ignored")
  local sparse = binSnap(2, 5.05, 7, {}); sparse.ack = { 0, 1 }
  eq(client:accept(sparse), false, "ack must have maxPlayers entries")
  local badHud = binSnap(2, 5.05, 7, {}); badHud.hud = { false, 3, false, false }
  eq(client:accept(badHud), false)
  local dup = binSnap(2, 5.05, 7, { brawler("7:9", 0, 0, 0), brawler("7:9", 0, 0, 0) })
  eq(client:accept(dup), false, "duplicate entity key")
  local bigSeat = binSnap(2, 5.05, 7, { own(0, 0) }); bigSeat.ents[1].s = 5
  eq(client:accept(bigSeat), false, "seat beyond the session")
  eq(client:accept({ t = "ev2", v = 2, tick = 1, list = { { k = "anim", e = "7:9", clip = "Enemy_Brawler_Move" } } }), true)
  eq(client:accept({ t = "ev2", v = 2, tick = 1, list = { { k = "anim", e = "7:9" } } }), false)
  eq(client:accept({ t = "ev2", v = 2, tick = 1, list = { { k = "future", x = 1 } } }), false, "unknown kind")
  -- A large snapshot arrives in parts of one tick; it counts once complete.
  local p1 = binSnap(3, 5.10, 7, { brawler("7:9", 1, 2, 3) }); p1.part, p1.parts = 1, 2
  local p2 = binSnap(3, 5.10, 7, { peer(4, 5) }); p2.part, p2.parts = 2, 2
  eq(client:accept(p1), true)
  eq(#view.snaps, 1, "first part alone is not a snapshot")
  eq(client:accept(p2), true)
  eq(#view.snaps, 2)
  eq(#view.snaps[2].ents, 2, "parts merged")
  eq(view.snaps[2].byKey["7:3"].x, 4)
  -- An entity the authority could not name is accepted but not puppeted.
  local noName = binSnap(4, 5.15, 7, { { k = "7:10", c = "unit", x = 0, y = 0 } })
  eq(client:accept(noName), true)
  eq(#view.events, 1)
  -- A v1 snapshot is no message of this protocol: the connection closes.
  eq(client:accept({ t = "snap", tick = 9, heroes = {}, enemies = {} }), false)
  -- Wire-spoofed Codec text snap2 attempting to smuggle _binWire = true MUST still be rejected!
  local spoof = snap(5, 5.20, 7, {}); spoof._binWire = true
  inbox = frame4(Codec.encode(spoof))
  local spOk, spErr = client:poll()
  eq(spOk, nil, "wire-spoofed Codec text snap2 rejected")
  eq(spErr, "invalid server message")
end)

test("hot reload: a state from an earlier copy gets the new fields and keeps its own (audit B #8)", function()
  local Own = env.import("client/own_seat.lua")
  local Guest = env.import("client/guest.lua")
  -- A view made by an older copy: no damage text, no exit prompt, a puppet
  -- table without the refused counters; its own data stays.
  local view = View.new()
  view.damageText, view.exitPrompt, view.puppets.refused, view.received = nil, nil, nil, 41
  local added = View.migrate(view)
  eq(added >= 3, true, "fields added")
  eq(type(view.damageText.counts), "table"); eq(type(view.exitPrompt.ids), "table")
  eq(type(view.puppets.refused), "table"); eq(view.received, 41, "own value kept")
  eq(View.migrate(view), 0, "nothing left to add")
  local own = Own.new({})
  own.turn, own.samples = nil, 7
  Own.migrate(own, { ownTurnThreshold = 30 })
  eq(own.turn, 30); eq(own.samples, 7)
  -- The pipeline migrates once per load generation.
  local state = { nextNet = 5 }
  local ctx = { play = { view = view, own = own }, modules = { View = View, Own = Own, Gate = Gate }, config = {},
    gateState = Gate.new(), generation = 3 }
  ctx.gateState.followTimeouts = nil
  Guest.migrate(state, ctx)
  eq(state.generation, 3); eq(state.nextNet, 5); eq(state.nextStatus, 0); eq(ctx.gateState.followTimeouts, 0)
end)

test("D103: guest_gate target lists have zero duplicates across all categories while keeping full coverage", function()
  local lists = {
    ROUTED = Gate.ROUTED, REJECT = Gate.REJECT, LOAD_REJECT = Gate.LOAD_REJECT,
    PLATFORM = Gate.PLATFORM, PERSIST = Gate.PERSIST, LOCAL_SPAWN = Gate.LOCAL_SPAWN,
    INTERACT = Gate.INTERACT, SYNC_ENTRIES = Gate.SYNC_ENTRIES,
    LOCAL_CLAIMS = Gate.LOCAL_CLAIMS, LOCAL_SYNC_HOOKS = Gate.LOCAL_SYNC_HOOKS,
  }
  local seen = {}
  local count = 0
  for label, list in pairs(lists) do
    for _, name in ipairs(list) do
      assert(not seen[name], ("duplicate gate entry %s in %s and %s"):format(name, label, tostring(seen[name])))
      seen[name] = label
      count = count + 1
    end
  end
  eq(count, 77, "exact target union size preserved (76 + StartNewGame)")
  for _, mustKeep in ipairs({ "RequestSave", "SaveCheckpoint", "Save", "ValidateCheckpoint", "SaveProfile", "SetConfigOption", "UseEscapeDoor", "UseShrineObject" }) do
    assert(seen[mustKeep] ~= nil, "still guarded: " .. mustKeep)
    eq(Gate.localKept(mustKeep), true, "still kept in local mode: " .. mustKeep)
  end
end)

test("Bug 1: exitDoor and room interactables (loot/pickup/fountain) attach UseText + inert D040 prompt while breakables stay UseableOff", function()
  local g, view = world(), View.new()
  local Puppet = env.import("hack/puppet.lua")
  g.MapState = { ActiveObstacles = {}, OfferedExitDoors = {}, RoomRequiredObjects = {} }
  g.LootObjects = {}
  g.attached = {}
  g.interactProps = {}
  g.AttachLua = function(args) g.attached[args.Id] = args.Table end
  g.UseableOn = function(args) g.objects[args.Id].useable = true end
  g.SetInteractProperty = function(args) g.interactProps[args.DestinationId] = args end
  g.LootData = {
    BaseLoot = { UseText = "UseLoot", InteractDistance = 210 },
    ApolloUpgrade = { InheritFrom = { "BaseLoot" } },
  }
  g.ConsumableData = {
    MaxHealthDrop = { UseText = "UseMaxHealthDrop", InteractDistance = 185 },
  }
  g.ObstacleData.ErebusExitDoor = {
    UnlockedAnimation = "ErebusExitDoorUnlocked",
    UnlockedUseText = "UseLeaveRoom",
    InteractDistance = 240,
    UsePromptOffsetY = -40,
  }
  g.ObstacleData.HealthFountain = {
    AvailableUseText = "UseFountain",
    InteractDistance = 200,
  }
  g.objects[600001] = { kind = "map", name = "HealthFountain", X = 400, Y = 500, groups = {}, props = {} }
  g.objects[600002] = { kind = "map", name = "BreakableUrn01", X = 450, Y = 500, groups = {}, props = {} }
  view.puppets.doorUse = function() return true end

  local ents = {
    peer(300, 400),
    own(1000, 800),
    { k = "7:12", id = 557401, c = "obj", n = "ErebusExitDoor", sub = "door", st = "unlocked", x = 1500, y = 300 },
    { k = "7:20", id = 700001, c = "obj", n = "ApolloUpgrade", sub = "loot", st = "present", x = 600, y = 600 },
    { k = "7:21", id = 700002, c = "obj", n = "MaxHealthDrop", sub = "pickup", st = "present", x = 650, y = 600 },
    { k = "7:23", id = 600002, c = "obj", n = "BreakableUrn01", sub = "breakable", st = "intact", x = 450, y = 500 },
  }
  drive(view, g, { snap(1, 10.0, 7, ents), snap(2, 10.05, 7, ents) }, 100.30)

  -- Native fountain / well / shop prompt binding (sub = "fountain" | "well" | "shop", st = "available" -> "used")
  local pFount = Puppet.ensure(view.puppets, g,
    { k = "7:22", id = 600001, c = "obj", n = "HealthFountain", sub = "fountain", st = "available", x = 400, y = 500 }, 40000, 100.30)
  Puppet.objectState(view.puppets, g, pFount, "available")

  -- Exit door unlocked -> UseText, InteractDistance, DOOR_HANDLER, UseableOn
  local doorTbl = g.attached[557401]
  eq(doorTbl and doorTbl.UseText, "UseLeaveRoom", "door UseText")
  eq(doorTbl and doorTbl.InteractDistance, 240, "door InteractDistance")
  eq(doorTbl and doorTbl.UsePromptOffsetY, -40, "door prompt offset")
  eq(doorTbl and doorTbl.OnUsedFunctionName, Puppet.DOOR_HANDLER)
  eq(g.interactProps[557401] and g.interactProps[557401].Value, 240)
  eq(g.objects[557401].useable, true, "unlocked door useable")

  -- Loot & pickup & available fountain -> UseText + INERT_USE_HANDLER + UseableOn
  local pLoot = view.puppets.byKey["7:20"]
  local lootTbl = g.attached[pLoot.id]
  eq(lootTbl and lootTbl.UseText, "UseLoot", "inherited loot UseText")
  eq(lootTbl and lootTbl.InteractDistance, 210)
  eq(lootTbl and lootTbl.OnUsedFunctionName, Puppet.INERT_USE_HANDLER)
  eq(g.objects[pLoot.id].useable, true, "loot useable")

  local pPickup = view.puppets.byKey["7:21"]
  local pickupTbl = g.attached[pPickup.id]
  eq(pickupTbl and pickupTbl.UseText, "UseMaxHealthDrop", "consumable UseText")
  eq(pickupTbl and pickupTbl.OnUsedFunctionName, Puppet.INERT_USE_HANDLER)
  eq(g.objects[pPickup.id].useable, true, "pickup useable")

  -- Fallback UseText when LootData / ConsumableData omit custom UseText
  local pFallbackLoot = { c = "obj", n = "UnknownBoon", sub = "loot", id = 700003 }
  local fbSt = { byKey = {}, byId = {}, failures = {} }
  local fbG = { AttachLua = function(a) fbSt[a.Id] = a.Table end, UseableOn = function() return true end, UseableOff = function() end }
  Puppet.interactPrompt(fbSt, fbG, pFallbackLoot, "present")
  eq(fbSt[700003] and fbSt[700003].UseText, "UseLoot", "loot fallback UseText")
  local pFallbackPickup = { c = "obj", n = "UnknownDrop", sub = "pickup", id = 700004 }
  Puppet.interactPrompt(fbSt, fbG, pFallbackPickup, "present")
  eq(fbSt[700004] and fbSt[700004].UseText, "UseResourcePickup", "pickup fallback UseText")

  local fountTbl = g.attached[600001]
  eq(fountTbl and fountTbl.UseText, "UseFountain", "fountain AvailableUseText")
  eq(fountTbl and fountTbl.OnUsedFunctionName, Puppet.INERT_USE_HANDLER)
  eq(g.objects[600001].useable, true, "available fountain useable")

  -- Triggering H2TGuestPromptOnly causes zero gameplay mutation (D040)
  local beforeObs, beforeLoot = #g.MapState.ActiveObstacles, #g.LootObjects
  g[Puppet.INERT_USE_HANDLER](lootTbl)
  eq(#g.MapState.ActiveObstacles, beforeObs, "D040: ActiveObstacles untouched")
  eq(#g.LootObjects, beforeLoot, "D040: LootObjects untouched")

  -- Breakable stays UseableOff and gets no prompt
  eq(g.objects[600002].useable, false, "breakable stays UseableOff")
  eq(g.attached[600002], nil, "breakable gets no prompt AttachLua")

  -- Locking door and marking loot/fountain taken/used disables prompts cleanly
  local lockedEnts = {
    peer(300, 400),
    own(1000, 800),
    { k = "7:12", id = 557401, c = "obj", n = "ErebusExitDoor", sub = "door", st = "locked", x = 1500, y = 300 },
    { k = "7:20", id = 700001, c = "obj", n = "ApolloUpgrade", sub = "loot", st = "present", x = 600, y = 600 },
  }
  drive(view, g, { snap(3, 10.10, 7, lockedEnts) }, 100.40)
  Puppet.objectState(view.puppets, g, pLoot, "taken")
  Puppet.objectState(view.puppets, g, pFount, "used")
  eq(g.objects[557401].useable, false, "relocked door UseableOff")
  eq(g.attached[557401].UseText, nil, "relocked door clears UseText")
  eq(g.objects[pLoot.id].useable, false, "taken loot UseableOff")
  eq(g.attached[pLoot.id].UseText, nil, "taken loot clears UseText")
  eq(g.objects[600001].useable, false, "used fountain UseableOff")
  eq(g.attached[600001].UseText, nil, "used fountain clears UseText")
end)

test("Puppet.ensure caches IdExists per snapshot tick and Puppet.place skips GetLocation while moving", function()
  local g = world()
  local idExistsCalls, getLocCalls = 0, 0
  local origIdExists, origGetLoc = g.IdExists, g.GetLocation
  g.IdExists = function(a) idExistsCalls = idExistsCalls + 1; return origIdExists(a) end
  g.GetLocation = function(a) getLocCalls = getLocCalls + 1; return origGetLoc(a) end

  local state = Puppet.new()
  local e = { k = "1:10", c = "unit", n = "Screamer", x = 100, y = 100, a = 0, al = true }
  local p = Puppet.ensure(state, g, e, 40000, 1.0, 10)
  Puppet.place(state, g, p, 100, 100, 0)
  idExistsCalls, getLocCalls = 0, 0

  -- Same tick (240 FPS intermediate draw frame): IdExists skipped, moving unit skips drifted GetLocation
  Puppet.ensure(state, g, e, 40000, 1.0, 10)
  Puppet.place(state, g, p, 105, 100, 10)
  eq(idExistsCalls, 0, "IdExists skipped within same snapshot tick")
  eq(getLocCalls, 0, "drifted GetLocation skipped when moving and turning")

  -- New tick: IdExists re-verified once; stationary unit still checks drifted GetLocation
  Puppet.ensure(state, g, e, 40000, 1.033, 11)
  eq(idExistsCalls, 1, "IdExists verified once on new snapshot tick")
  Puppet.place(state, g, p, 105, 100, 10)
  eq(getLocCalls, 1, "stationary unit checks drifted GetLocation")
end)

test("Adaptive jitter buffer uses unified continuous formula clamp(Ts + 3*sigma, Ts, 200ms) with zero LAN/WAN branching", function()
  local view = View.new()
  view.adaptiveBuffer = true
  view.rttMs = 15
  local T = 1 / 30
  -- 1. Zero-jitter stream (even with 15ms RTT): converges to 1*Ts (33.3 ms), zero artificial WAN jump
  for i = 0, 90 do
    local t = 10.0 + i * T
    local now = 100.0 + i * T
    View.snapshot(view, snap(i + 1, t, 1, { own(100 + i, 100) }), now)
    View.renderTime(view, now)
  end
  eq(view.bufDelay < 0.045, true, ("zero-jitter bufDelay=%.4f expected < 0.0450"):format(view.bufDelay))
  eq(view.bufDelay >= 0.032, true, "floor near 1*Ts (33.3ms)")

  -- 2. Arrival jitter (+/-15ms): buffer expands smoothly with actual jitter within [33.3ms, 200.0ms]
  view.rttMs = 50
  local lowBuf = view.bufDelay
  for i = 91, 120 do
    local t = 10.0 + i * T
    local jitterOffset = (i % 2 == 0) and 0.015 or -0.015
    local now = 100.0 + i * T + jitterOffset
    View.snapshot(view, snap(i + 1, t, 1, { own(100 + i, 100) }), now)
    View.renderTime(view, now)
  end
  eq(view.bufDelay > lowBuf + 0.5 * T, true, ("jittered bufDelay=%.4f must expand above %.4f"):format(view.bufDelay, lowBuf + 0.5 * T))
  eq(view.bufDelay >= 0.0332 and view.bufDelay <= 0.2001, true, ("jittered bufDelay=%.4f within [33.3ms, 200ms]"):format(view.bufDelay))

  -- 3. Transient authority clock catchup (2.5x rate) & room transition must NEVER inflate bufDelay > 200ms
  for i = 121, 145 do
    local t = 10.0 + 120 * T + (i - 120) * T * 2.5
    local now = 100.0 + i * T
    View.snapshot(view, snap(i + 1, t, 1, { own(100 + i, 100) }), now)
    View.renderTime(view, now)
  end
  eq(view.bufDelay <= 0.2001, true, ("rate-burst bufDelay=%.4f must stay <= 200ms"):format(view.bufDelay))
  eq(view.rate <= 1.5001, true, ("clamped view.rate=%.4f must stay <= 1.5"):format(view.rate))
  -- Room instance bump resets arrivals/jitter/bufDelay cleanly
  View.snapshot(view, snap(147, 50.0, 2, { own(500, 500) }), 106.0)
  eq(view.jitter, 0, "room change resets jitter")
  eq(view.bufDelay, nil, "room change resets bufDelay")
end)

test("GuestStartRoom teleports directly to authority snap2 entrance coordinates before immediate FadeIn (zero guessing, zero black-screen delay)", function()
  local g = stockGame()
  local teleports, fades = {}, 0
  g.IdExists = function(a) return a.Id == 40000 end
  g.Teleport = function(a) teleports[#teleports + 1] = a end
  g.LockCamera = function() end
  g.FadeIn = function(a) fades = fades + 1 end
  g.RoomData.F_Combat10 = { Name = "F_Combat10" } -- HeroStartPoint is nil in retail RoomData!
  g.LoadMap = function() end
  g.thread = function(fn, ...) fn(...) end

  local gs = Gate.new()
  Gate.install(gs, g, "RoomLogic.lua")
  local view = View.new()
  local s1 = snap(1, 10.00, 9, { own(1450, 620) })
  s1.room.name = "F_Combat10"
  local s2 = snap(2, 10.05, 9, { own(1450, 620) })
  s2.room.name = "F_Combat10"
  View.snapshot(view, s1, 100.00)
  View.snapshot(view, s2, 100.05)

  -- View.update triggers follow with exact authority door coordinates (1450, 620)
  local followRoom = View.update(view, g, 100.15, 2, 40000, "F_Opening01")
  eq(followRoom, "F_Combat10")
  eq(view.follow.x, 1450); eq(view.follow.y, 620)

  -- Gate.follow passes exact coordinates to GuestStartRoom -> Teleport in Phase 1, then immediate FadeIn(0) in Phase 2!
  Gate.follow(gs, g, followRoom, 100.15, view.follow)
  Gate.startRoom(gs, g, g.CurrentRun, g.CurrentRun.CurrentRoom, false)
  eq(#teleports, 1, "teleported directly to authority door coordinates")
  eq(teleports[1].OffsetX, 1450); eq(teleports[1].OffsetY, 620)
  eq(fades, 0, "D136 S2: Phase 1 state init makes zero FadeIn calls")
  eq(Gate.projectRoomVisuals(gs, g), true)
  eq(fades, 1, "FadeIn runs immediately in Phase 2 with zero artificial black-screen hold")
end)

test("World::Stop pause (>1s arrival gap) resets View.arrivals window without corrupting view.rate", function()
  local view = View.new()
  for i = 0, 10 do View.snapshot(view, snap(i + 1, 10.0 + i * 0.033, 1, { own(100, 100) }), 100.0 + i * 0.033) end
  -- 6-second World::Stop pause (without disconnect)
  View.snapshot(view, snap(12, 10.363, 1, { own(100, 100) }), 106.363)
  eq(#view.arrivals, 1, "stale pre-pause arrivals cleared")
  eq(view.rate, 1, "rate reset cleanly to 1.0")
end)

print(("%d passed, %d failed"):format(passed, failures))
if failures > 0 then os.exit(1) end
