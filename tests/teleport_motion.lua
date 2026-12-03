-- D100 offline unit tests:
--   1. Authority WorldView Teleport wrapper: monotonic tp counter, zeroed vx/vy,
--      same-tick pre-teleport start-FX world re-anchoring, seatWorld fan-out
--      capture, and protocol validation (snap2 entity tp + hubPos/hubPeers tp).
--   2. Guest View.sample & View.update: zero linear interpolation across tp
--      changes for all f in (0, 1), single-step jump at boundary, and safety
--      jump fallback for unhooked non-projectile teleports.
--   3. Guest Own.reconcile & Own.frame: forced snap on ent.tp change even when
--      error < THRESHOLD (96 px), clearing pending smooth, and idle/no-ack snap.
--   4. TeleportAction three-stage visual action: TeleportDisappear at origin
--      anchor + SFX -> Teleport -> ThanatosTeleport (Scale = 0.5) at dest,
--      plus opts.silent = true mode.
--   5. Crossroads HubLocal peer motion: normal walk -> MelinoeRun, anti-jitter
--      grace hold -> MelinoeIdle after 0.15s, teleport jump/tp -> direct place
--      with origin/dest VFX and MelinoeIdle.
--   6. View fallbackClip recovery: protects active acts and stationary clips,
--      recovers to derived MelinoeRun on act end, covered SetAnimation, or
--      sustained act-free movement.
--
--   luatex --luaonly tests/teleport_motion.lua

local root = (arg and arg[0] or ""):match("^(.*)[/\\]tests[/\\]teleport_motion%.lua$") or "."

local function loader()
  local env = setmetatable({
    _PLUGIN = { plugins_mod_folder_path = root .. "/src" },
    config = {},
    rom = { log = { info = function() end, warning = function() end }, data = {} },
  }, { __index = _G })
  env._G = env
  local modules = {}
  function env.import(path)
    if not modules[path] then
      modules[path] = assert(loadfile(root .. "/src/" .. path, "t", env))()
    end
    return modules[path]
  end
  return env
end

local env = loader()
local Codec = env.import("protocol/codec.lua")
local Messages = env.import("protocol/messages.lua")
local Session = env.import("protocol/session.lua")
local Hooks = env.import("hack/hooks.lua")
local WorldView = env.import("hack/world_view.lua")
local TeleportAction = env.import("hack/teleport_action.lua")
local View = env.import("client/view.lua")
local Own = env.import("client/own_seat.lua")
local HubLocal = env.import("client/hub_local.lua")

local failures, passed = 0, 0
local function test(name, fn)
  local ok, err = xpcall(fn, debug.traceback)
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
    error((label or "eq") .. ": expected " .. tostring(expected) .. ", got " .. tostring(actual), 2)
  end
end

local function near(actual, expected, label, tol)
  if type(actual) ~= "number" or math.abs(actual - expected) > (tol or 1e-6) then
    error((label or "near") .. ": expected " .. tostring(expected) .. ", got " .. tostring(actual), 2)
  end
end

local function ok(cond, label)
  if not cond then error(label or "assertion failed", 2) end
end

-- ---------------------------------------------------------------- Test 1: Protocol + WorldView Teleport

local function stockAuthorityWorld()
  local g = { positions = {}, calls = {}, _worldTime = 10.0, MapState = { OfferedExitDoors = {}, ActiveObstacles = {} },
    LootObjects = {}, ActiveEnemies = {} }
  for _, name in ipairs(WorldView.WRAPPED) do
    g[name] = function(...)
      g.calls[#g.calls + 1] = { name = name, args = { ... } }
    end
  end
  g.GetLocation = function(args)
    local p = g.positions[args.Id]
    return p and { X = p[1], Y = p[2] } or nil
  end
  g.IdExists = function(args) return g.positions[args.Id] ~= nil end
  g.GetAngle = function() return 0 end
  g.Teleport = function(args)
    g.calls[#g.calls + 1] = { name = "Teleport", args = args }
    local base = args.DestinationId and g.positions[args.DestinationId] or { 0, 0 }
    g.positions[args.Id] = { base[1] + (args.OffsetX or 0), base[2] + (args.OffsetY or 0) }
  end
  return g
end

local function actorsIn(inst, heroes, enemies)
  return {
    room = { id = inst, name = "F_Combat01", exitsUnlocked = false },
    heroes = heroes or {},
    enemies = enemies or {},
  }
end

local function entityById(snap, id)
  for _, e in ipairs(snap.ents) do
    if e.id == id then return e end
  end
end

test("1. protocol validates tp on snap2 entities and hubPos/hubPeers", function()
  local eOk = { k = "7:1", id = 40000, c = "hero", n = "_PlayerUnit", s = 1, x = 100, y = 200, tp = 3 }
  eq(Messages.validViewEntity(eOk), true, "positive integer tp valid")
  for _, bad in ipairs({ 0, -1, 1.5, "1", 0 / 0, true }) do
    local eBad = { k = "7:1", c = "hero", x = 0, y = 0, tp = bad }
    eq(Messages.validViewEntity(eBad), false, "bad tp rejected: " .. tostring(bad))
  end
  local snap = Messages.snap2(1, 10, { name = "F_Combat01", inst = 7, exits = false, combat = true }, { 0 }, { eOk }, { false })
  eq(Messages.validSnap2(snap), true, "snap2 with tp valid")
  local decoded = assert(Codec.decode(Codec.encode(snap)))
  eq(decoded.ents[1].tp, 3, "tp roundtrips codec")

  local hp = Messages.hubPos("Hub_Main", 10, 20, 90, nil, 2)
  eq(Messages.validHubPos(hp), true, "hubPos with tp valid")
  eq(Messages.validHubPos(Messages.hubPos("Hub_Main", 10, 20, 90, nil, 0)), false, "hubPos tp=0 rejected")
  eq(Messages.validHubPeers(Messages.hubPeers({ { s = 1, map = "Hub_Main", x = 10, y = 20, a = 0, tp = 2 } })), true, "hubPeers with tp valid")
  eq(Messages.validHubPeers(Messages.hubPeers({ { s = 1, map = "Hub_Main", x = 10, y = 20, a = 0, tp = -2 } })), false, "hubPeers tp=-2 rejected")
end)

test("2. WorldView Teleport wrapper increments tp, zeroes vx/vy, ignores <=24px nudge, re-anchors start FX", function()
  local g = stockAuthorityWorld()
  g.positions[40000] = { 100, 200 }
  g.positions[50000] = { 300, 400 }
  local game = { session = Session.new("serve", 2) }
  local hooks = Hooks.new()
  function game:Hooks() return hooks end

  local function readHeroes()
    local h = g.positions[40000]
    local e = g.positions[50000]
    return { { id = 40000, kind = "_PlayerUnit", x = h[1], y = h[2], hp = 30, maxHp = 30, alive = true, playerId = 1, facing = 0 } },
      { { id = 50000, kind = "Hecate", x = e[1], y = e[2], hp = 500, maxHp = 500, alive = true, facing = 90 } }
  end

  local h1, e1 = readHeroes()
  local s1 = WorldView.snapshot(game, g, actorsIn(7, h1, e1), 1, 2, {})
  eq(entityById(s1, 40000).tp, nil, "no tp before teleport")
  eq(entityById(s1, 50000).tp, nil, "no boss tp before teleport")

  -- Micro-nudge (10 px <= 24 px): should NOT increment tp
  g._worldTime = 10.05
  g.Teleport({ Id = 40000, OffsetX = 110, OffsetY = 200 })
  local h2, e2 = readHeroes()
  local s2 = WorldView.snapshot(game, g, actorsIn(7, h2, e2), 2, 2, {})
  eq(entityById(s2, 40000).tp, nil, "10px nudge does not bump tp")
  ok((entityById(s2, 40000).vx or 0) > 0, "small nudge keeps normal velocity")

  -- Boss three-stage stock teleport: StartFx -> Teleport (>24px) -> EndFx in same tick!
  g._worldTime = 10.10
  g.CreateAnimation({ Name = "HecateTeleportFxStart", DestinationId = 50000 })
  g.Teleport({ Id = 50000, OffsetX = 1300, OffsetY = 900 })
  g.CreateAnimation({ Name = "HecateTeleportFxEnd", DestinationId = 50000 })

  -- Hero explicit teleport (>24px)
  g.Teleport({ Id = 40000, OffsetX = 910, OffsetY = 200 })

  local h3, e3 = readHeroes()
  local s3 = WorldView.snapshot(game, g, actorsIn(7, h3, e3), 3, 2, {})
  eq(Messages.validSnap2(s3), true, "snap3 valid")
  local eh3 = entityById(s3, 40000)
  local eb3 = entityById(s3, 50000)
  eq(eh3.tp, 1, "hero tp incremented to 1")
  eq(eh3.vx, 0, "hero vx zeroed on teleport tick")
  eq(eh3.vy, 0, "hero vy zeroed on teleport tick")
  eq(eb3.tp, 1, "boss tp incremented to 1")
  eq(eb3.vx, 0, "boss vx zeroed on teleport tick")
  eq(eb3.vy, 0, "boss vy zeroed on teleport tick")

  -- Check drained ev2: start FX was re-anchored to old world coords (300, 400), end FX kept on boss key
  local drained = WorldView.drain(game)
  eq(#drained, 1, "one ev2 tick")
  eq(Messages.validEv2(drained[1]), true, "ev2 valid")
  local startEv, endEv
  for _, ev in ipairs(drained[1].list) do
    if ev.name == "HecateTeleportFxStart" then startEv = ev end
    if ev.name == "HecateTeleportFxEnd" then endEv = ev end
  end
  ok(startEv ~= nil, "start FX captured")
  eq(startEv.e, nil, "start FX detached from entity key")
  eq(startEv.x, 300, "start FX re-anchored to pre-teleport X")
  eq(startEv.y, 400, "start FX re-anchored to pre-teleport Y")
  ok(endEv ~= nil, "end FX captured")
  eq(endEv.e, eb3.k, "end FX anchored to boss entity at destination")
  eq(endEv.x, nil, "end FX has no world x")

  -- Next tick: normal movement resumes velocity while tp stays 1
  g._worldTime = 10.15
  g.positions[40000] = { 930, 200 }
  local h4, e4 = readHeroes()
  local s4 = WorldView.snapshot(game, g, actorsIn(7, h4, e4), 4, 2, {})
  local eh4 = entityById(s4, 40000)
  eq(eh4.tp, 1, "tp stays monotonic 1")
  near(eh4.vx, 400, "normal vx restored next tick", 1e-3)

  -- Second teleport bumps tp to 2
  g._worldTime = 10.20
  g.Teleport({ Id = 40000, OffsetX = 100, OffsetY = 100 })
  local h5, e5 = readHeroes()
  local s5 = WorldView.snapshot(game, g, actorsIn(7, h5, e5), 5, 2, {})
  eq(entityById(s5, 40000).tp, 2, "second teleport bumps tp to 2")
  eq(entityById(s5, 40000).vx, 0, "second teleport zeroes vx")

  -- Verify hook priority order: WorldView Teleport hook runs inside seatWorld (priority 65)
  Hooks.set(hooks, g, "Teleport", "seatWorld", function(nextFn, args, ...)
    local res = nextFn(args, ...)
    if args.Id == 40000 then
      nextFn({ Id = 50000, OffsetX = 2000, OffsetY = 2000 })
    end
    return res
  end)
  g._worldTime = 10.25
  g.Teleport({ Id = 40000, OffsetX = 500, OffsetY = 500 })
  local h6, e6 = readHeroes()
  local s6 = WorldView.snapshot(game, g, actorsIn(7, h6, e6), 6, 2, {})
  eq(entityById(s6, 40000).tp, 3, "primary hero tp=3")
  eq(entityById(s6, 50000).tp, 2, "fanned-out guest/boss inside seatWorld also captured tp=2")
end)

-- ---------------------------------------------------------------- Test 2: View.sample & View.update zero interpolation

local function guestWorld()
  local objects, nextId, calls = {}, 900000, { SetAnimation = {}, Teleport = {}, CreateAnimation = {} }
  local g = { objects = objects, calls = calls, SessionState = { MapLoads = 1 }, SessionMapState = {},
    EnemyData = { Hecate = {} }, HeroData = {} }
  local function spawn(kind, args)
    nextId = nextId + 1
    objects[nextId] = { kind = kind, name = args.Name, X = args.LocationX or 0, Y = args.LocationY or 0,
      groups = {}, props = {} }
    return nextId
  end
  g.IdExists = function(args) return objects[args.Id] ~= nil end
  g.SpawnUnit = function(args) return spawn("unit", args) end
  g.SpawnObstacle = function(args) return spawn("obstacle", args) end
  g.LoadPackages = function() end
  g.Destroy = function(args) objects[args.Id] = nil end
  g.Teleport = function(args)
    local o = objects[args.Id]
    o.X, o.Y = args.OffsetX, args.OffsetY
    calls.Teleport[#calls.Teleport + 1] = { id = args.Id, x = args.OffsetX, y = args.OffsetY }
  end
  g.SetAngle = function(args) objects[args.Id].angle = args.Angle end
  g.SetGoalAngle = function(args) objects[args.Id].angle = args.Angle end
  g.SetAnimation = function(args)
    objects[args.DestinationId].animation = args.Name
    calls.SetAnimation[#calls.SetAnimation + 1] = { id = args.DestinationId, name = args.Name }
  end
  g.SetThingProperty = function(args) objects[args.DestinationId].props[args.Property] = args.Value end
  g.SetUnitProperty = function(args) objects[args.DestinationId].props[args.Property] = args.Value end
  g.SetScale = function(args) objects[args.Id].scale = args.Fraction end
  g.RemoveFromGroup = function() end
  g.UseableOff = function() end
  g.SetInvulnerable = function() end
  g.GetName = function(args) return objects[args.Id] and objects[args.Id].name end
  g.GetLocation = function(args) local o = objects[args.Id]; return o and { X = o.X, Y = o.Y } end
  g.CreateAnimation = function(args)
    calls.CreateAnimation[#calls.CreateAnimation + 1] = args
  end
  objects[40000] = { kind = "map", name = "_PlayerUnit", X = 100, Y = 100, groups = {}, props = {} }
  return g
end

local function heroSjson(relative)
  if relative == "Game/Units/PlayerUnits.sjson" then
    return '{ Units = [ { Name = "_PlayerUnit" MoveGraphic = "MelinoeRun" Thing = { Graphic = "MelinoeIdle" } } ] }'
  end
  if relative == "Game/Weapons/PlayerWeapons.sjson" then
    return '{ Weapons = [ { Name = "WeaponStaffSwing" FireGraphic = "Melinoe_Staff_Attack1_Fire" } ] }'
  end
end

local function makeSnap(tick, time, inst, ents)
  return {
    t = "snap2", v = 2, tick = tick, time = time,
    room = { name = "F_Combat01", inst = inst, exits = false, combat = true },
    ack = { 0, 1 },
    hud = { false, { hp = 30, mhp = 30, mp = 50, mmp = 100 } },
    ents = ents,
  }
end

test("3. View.sample never linearly interpolates when to.tp ~= from.tp or on >350px non-proj jump", function()
  local a = { time = 10.00, byKey = {
    ["7:1"] = { k = "7:1", c = "hero", x = 100, y = 200, a = 0 },
    ["7:2"] = { k = "7:2", c = "unit", x = 0, y = 0, a = 0 },
    ["7:3"] = { k = "7:3", c = "unit", x = 0, y = 0, a = 0 },
    ["7:p1"] = { k = "7:p1", c = "proj", x = 0, y = 0, a = 0 },
  } }
  local b = { time = 10.05, byKey = {
    -- Explicit tp change even over short distance (50 px)
    ["7:1"] = { k = "7:1", c = "hero", x = 150, y = 200, a = 180, tp = 1 },
    -- Unhooked huge jump (>350 px in 50ms) without tp
    ["7:2"] = { k = "7:2", c = "unit", x = 600, y = 0, a = 90 },
    -- Normal movement (80 px in 50ms) without tp
    ["7:3"] = { k = "7:3", c = "unit", x = 80, y = 40, a = 90 },
    -- Fast projectile (>350 px in 50ms) still interpolates
    ["7:p1"] = { k = "7:p1", c = "proj", x = 500, y = 0, a = 0 },
  } }

  for _, f in ipairs({ 0, 0.01, 0.25, 0.5, 0.75, 0.99 }) do
    local x1, y1, a1, step1 = View.sample(a, b, f, "7:1")
    eq(x1, 100, "tp hero holds origin x at f=" .. f)
    eq(y1, 200, "tp hero holds origin y at f=" .. f)
    eq(a1, 0, "tp hero holds origin angle at f=" .. f)
    eq(step1, true, "tp hero flagged stepped")

    local x2, y2, _, step2 = View.sample(a, b, f, "7:2")
    eq(x2, 0, "fallback jump unit holds origin x at f=" .. f)
    eq(y2, 0, "fallback jump unit holds origin y at f=" .. f)
    eq(step2, true, "fallback jump flagged stepped")
  end

  local x1End, y1End, a1End = View.sample(a, b, 1.0, "7:1")
  eq(x1End, 150, "tp hero steps cleanly to dest x at f=1")
  eq(y1End, 200, "tp hero steps cleanly to dest y at f=1")
  eq(a1End, 180, "tp hero steps cleanly to dest angle at f=1")

  -- Normal movement still interpolates smoothly
  local x3, y3, a3, step3 = View.sample(a, b, 0.5, "7:3")
  near(x3, 40, "normal unit lerps x"); near(y3, 20, "normal unit lerps y"); near(a3, 45, "normal unit lerps angle")
  eq(step3, nil, "normal unit not stepped")

  -- Fast projectile still interpolates
  local xp = View.sample(a, b, 0.5, "7:p1")
  near(xp, 250, "projectile lerps x")
end)

test("4. View.update across teleport snaps draws zero intermediate positions on remote puppet", function()
  local g, view = guestWorld(), View.new(heroSjson)
  local snaps = {
    makeSnap(1, 10.00, 7, { { k = "7:3", id = 40211, c = "hero", n = "_PlayerUnit", s = 1, x = 100, y = 200, a = 0 } }),
    makeSnap(2, 10.05, 7, { { k = "7:3", id = 40211, c = "hero", n = "_PlayerUnit", s = 1, x = 100, y = 200, a = 0 } }),
    makeSnap(3, 10.10, 7, { { k = "7:3", id = 40211, c = "hero", n = "_PlayerUnit", s = 1, x = 1100, y = 700, a = 180, tp = 1 } }),
    makeSnap(4, 10.15, 7, { { k = "7:3", id = 40211, c = "hero", n = "_PlayerUnit", s = 1, x = 1100, y = 700, a = 180, tp = 1 } }),
  }
  for _, s in ipairs(snaps) do View.snapshot(view, s, s.time + 90) end

  -- Sweep renderTime from 10.05 through 10.12 in fine 5ms steps
  for step = 0, 14 do
    local now = 100.15 + step * 0.005 -- renderTime = 10.05 + step * 0.005
    View.update(view, g, now, 2, 40000, "F_Combat01")
    local p = view.puppets.byKey["7:3"]
    local o = g.objects[p.id]
    local atOrigin = (o.X == 100 and o.Y == 200)
    local atDest = (o.X == 1100 and o.Y == 700)
    ok(atOrigin or atDest, ("intermediate lerp frame at step=%d: (%.1f, %.1f)"):format(step, o.X, o.Y))
  end
  local p = view.puppets.byKey["7:3"]
  eq(g.objects[p.id].X, 1100, "arrived at dest X")
  eq(g.objects[p.id].Y, 700, "arrived at dest Y")
  ok(view.tpObserved >= 1, "tpObserved incremented")
  ok(view.tpSteps >= 1, "tpSteps incremented")
end)

-- ---------------------------------------------------------------- Test 3: Own.reconcile & Own.frame

test("5. Own.reconcile and Own.frame force instant snap on ent.tp change even below 96px threshold", function()
  local own = Own.new({})
  local g = { pos = { x = 120, y = 200 }, teleports = {} }
  g.GetLocation = function() return { X = g.pos.x, Y = g.pos.y } end
  g.Teleport = function(args)
    g.pos.x, g.pos.y = args.OffsetX, args.OffsetY
    g.teleports[#g.teleports + 1] = { x = args.OffsetX, y = args.OffsetY }
  end

  local function ownSnap(tick, ack, x, y, tp)
    return {
      tick = tick, time = tick * 0.05, room = { name = "F_Combat01", inst = 3 },
      ack = { 10, ack },
      hud = { false, { hp = 30, mhp = 30, mp = 50, mmp = 100 } },
      ents = { { k = "3:2", c = "hero", s = 2, x = x, y = y, tp = tp } },
    }
  end

  -- First establish pending smooth correction (+20 px)
  Own.record(own, 1, 100, 200, 0.05)
  Own.record(own, 2, 120, 200, 0.10)
  Own.frame(own, g, 1.00, ownSnap(10, 1, 120, 200, nil), 2, 40000, false)
  eq(own.lastAction, "smooth", "normal 20px error smooths")
  eq(own.smoothed, 1, "smoothed=1")
  ok(own.rx > 0 and own.rt > 0, "pending smooth active")

  -- Authority teleports seat 2 by only 40 px (< 96 px THRESHOLD) with tp=1!
  local smoothedBefore = own.smoothed
  local snappedBefore = own.snapped
  Own.frame(own, g, 1.02, ownSnap(11, 2, 180, 200, 1), 2, 40000, false)
  eq(own.lastAction, "snap", "tp change forces snap below 96px threshold")
  eq(own.snapped, snappedBefore + 1, "snapped incremented")
  eq(own.smoothed, smoothedBefore, "smoothed NOT incremented")
  eq(own.tpSnaps, 1, "tpSnaps incremented")
  eq(own.rx, 0, "pending smooth rx cleared")
  eq(own.ry, 0, "pending smooth ry cleared")
  eq(own.rt, 0, "pending smooth rt cleared")
  near(g.pos.x, 180, "local hero snapped directly to 180")

  -- Idle guest (ack=0, empty history) also snaps directly on tp=2!
  local ownIdle = Own.new({})
  local g2 = { pos = { x = 50, y = 60 }, teleports = {} }
  g2.GetLocation = function() return { X = g2.pos.x, Y = g2.pos.y } end
  g2.Teleport = function(args)
    g2.pos.x, g2.pos.y = args.OffsetX, args.OffsetY
    g2.teleports[#g2.teleports + 1] = { x = args.OffsetX, y = args.OffsetY }
  end
  Own.frame(ownIdle, g2, 2.00, ownSnap(20, 0, 500, 600, 2), 2, 40000, false)
  eq(ownIdle.lastAction, "snap", "idle guest snaps on tp change without ack")
  eq(ownIdle.snapped, 1, "idle snapped=1")
  eq(ownIdle.smoothed, 0, "idle smoothed=0")
  near(g2.pos.x, 500, "idle hero placed at 500")
  near(g2.pos.y, 600, "idle hero placed at 600")
end)

-- ---------------------------------------------------------------- Test 4: TeleportAction 3-stage

test("6. TeleportAction executes 3 stages (TeleportDisappear -> Teleport -> ThanatosTeleport) and supports silent mode", function()
  local seq = {}
  local pos = { [40000] = { X = 100, Y = 200 } }
  local anchors = {}
  local nextAnchor = 800000
  local pendingThreads = {}
  local g = {
    GetLocation = function(args)
      local p = pos[args.Id] or anchors[args.Id]
      return p and { X = p.X, Y = p.Y } or nil
    end,
    IdExists = function(args) return pos[args.Id] ~= nil or anchors[args.Id] ~= nil end,
    SpawnObstacle = function(args)
      nextAnchor = nextAnchor + 1
      anchors[nextAnchor] = { X = args.LocationX, Y = args.LocationY }
      seq[#seq + 1] = { op = "SpawnObstacle", id = nextAnchor, x = args.LocationX, y = args.LocationY, name = args.Name }
      return nextAnchor
    end,
    CreateAnimation = function(args)
      seq[#seq + 1] = { op = "CreateAnimation", id = args.DestinationId, name = args.Name, scale = args.Scale }
    end,
    PlaySound = function(args)
      seq[#seq + 1] = { op = "PlaySound", name = args.Name, id = args.Id }
    end,
    Teleport = function(args)
      seq[#seq + 1] = { op = "Teleport", id = args.Id, ox = args.OffsetX, oy = args.OffsetY }
      pos[args.Id] = { X = args.OffsetX, Y = args.OffsetY }
    end,
    Destroy = function(args)
      anchors[args.Id] = nil
      seq[#seq + 1] = { op = "Destroy", id = args.Id }
    end,
    thread = function(fn) pendingThreads[#pendingThreads + 1] = fn end,
    wait = function(s) seq[#seq + 1] = { op = "wait", sec = s } end,
  }

  local destArgs = { OffsetX = 900, OffsetY = 450 }
  local ran, info = TeleportAction.run(g, 40000, destArgs)
  eq(ran, true, "TeleportAction.run succeeded")
  eq(destArgs.Id, nil, "caller destArgs not mutated")
  eq(info.startX, 100); eq(info.startY, 200)
  eq(info.endX, 900); eq(info.endY, 450)
  eq(#seq, 5, "SpawnObstacle + StartFx + PlaySound + Teleport + EndFx")
  eq(seq[1].op, "SpawnObstacle"); eq(seq[1].x, 100); eq(seq[1].y, 200)
  eq(seq[2].op, "CreateAnimation"); eq(seq[2].name, "TeleportDisappear"); eq(seq[2].id, seq[1].id)
  eq(seq[3].op, "PlaySound"); eq(seq[3].name, "/SFX/Menu Sounds/ChaosRoomEnterExit")
  eq(seq[4].op, "Teleport"); eq(seq[4].id, 40000); eq(seq[4].ox, 900); eq(seq[4].oy, 450)
  eq(seq[5].op, "CreateAnimation"); eq(seq[5].name, "ThanatosTeleport"); eq(seq[5].id, 40000); eq(seq[5].scale, 0.5)

  -- Cleanup thread destroys temp anchor
  eq(#pendingThreads, 1, "cleanup thread scheduled")
  pendingThreads[1]()
  eq(anchors[seq[1].id], nil, "temp anchor destroyed after ttl")

  -- Silent mode skips start/end VFX and SFX
  seq = {}
  local ranSilent, infoSilent = TeleportAction.run(g, 40000, { OffsetX = 300, OffsetY = 300 }, { silent = true })
  eq(ranSilent, true, "silent run ok")
  eq(infoSilent.silent, true, "silent flag")
  eq(#seq, 1, "silent only calls Teleport")
  eq(seq[1].op, "Teleport"); eq(seq[1].ox, 300); eq(seq[1].oy, 300)
end)

-- ---------------------------------------------------------------- Test 5: Crossroads HubLocal peer motion

test("7. HubLocal peer walking switches to MelinoeRun, holds across grace window, returns to MelinoeIdle, teleports keep Idle + FX", function()
  local g = guestWorld()
  g.CurrentHubRoom = { Name = "Hub_Main" }
  g.CurrentRun = { Hero = { ObjectId = 40000 } }
  g.PlaySound = function() end
  local st = HubLocal.new()
  st.seat = 2
  local sent = {}
  st.send = function(msg) sent[#sent + 1] = msg end

  -- Initial placement: peer 1 appears at (500, 500) -> MelinoeIdle
  st.peers = { { s = 1, map = "Hub_Main", x = 500, y = 500, a = 0, name = "Host" } }
  HubLocal.presence(st, g, 1.00)
  local p = assert(st.puppets.byKey["peer:1"], "peer puppet spawned")
  eq(p.clip, "MelinoeIdle", "initial idle clip")

  -- Peer 1 walks 30 px -> MelinoeRun
  st.peers = { { s = 1, map = "Hub_Main", x = 530, y = 500, a = 0, name = "Host" } }
  HubLocal.presence(st, g, 1.05)
  eq(p.clip, "MelinoeRun", "walking peer plays MelinoeRun")
  eq(st.peerRuns, 1, "peerRuns=1")

  -- Peer 1 holds still for 0.10s (< 0.15s STOP_GRACE): stays MelinoeRun (anti-jitter)
  HubLocal.presence(st, g, 1.15)
  eq(p.clip, "MelinoeRun", "stays MelinoeRun inside 0.15s grace window")

  -- Peer 1 stays still past 0.15s grace (1.21 - 1.05 = 0.16s): switches to MelinoeIdle
  HubLocal.presence(st, g, 1.21)
  eq(p.clip, "MelinoeIdle", "returns to MelinoeIdle after grace window")
  eq(st.peerIdles, 1, "peerIdles=1")

  -- Peer 1 walks again, then teleports by >220 px (or bumped tp): plays start/end FX and lands in MelinoeIdle!
  st.peers = { { s = 1, map = "Hub_Main", x = 560, y = 500, a = 0, name = "Host" } }
  HubLocal.presence(st, g, 1.26)
  eq(p.clip, "MelinoeRun", "running again")
  local fxBefore = #g.calls.CreateAnimation
  st.peers = { { s = 1, map = "Hub_Main", x = 1200, y = 900, a = 90, name = "Host", tp = 1 } }
  HubLocal.presence(st, g, 1.31)
  eq(p.clip, "MelinoeIdle", "teleported peer lands in MelinoeIdle, not MelinoeRun")
  eq(g.objects[p.id].X, 1200, "peer placed directly at dest X")
  eq(g.objects[p.id].Y, 900, "peer placed directly at dest Y")
  eq(st.peerTeleports, 1, "peerTeleports=1")
  eq(#g.calls.CreateAnimation - fxBefore, 2, "start + end teleport VFX played on peer teleport")
  eq(g.calls.CreateAnimation[fxBefore + 1].Name, "TeleportDisappear", "origin vanish FX")
  eq(g.calls.CreateAnimation[fxBefore + 2].Name, "ThanatosTeleport", "dest appear FX")

  -- Local HubLocal.markTeleport sends hubPos with tp immediately
  g.objects[40000].X, g.objects[40000].Y = 800, 800
  HubLocal.markTeleport(st)
  HubLocal.presence(st, g, 1.32)
  eq(sent[#sent].t, "hubPos", "hubPos emitted")
  eq(sent[#sent].tp, 1, "hubPos carries local tp=1")

  -- HubLocal.lines includes hubMotion readback
  local lines = {}
  HubLocal.lines(st, g, lines)
  local joined = table.concat(lines, "\n")
  ok(joined:find("hubMotion runs=2 idles=1 teleports=1 clips=peer:1:MelinoeIdle", 1, true) ~= nil, "hubMotion line: " .. joined)
end)

-- ---------------------------------------------------------------- Test 6: View fallbackClip recovery

test("8. View fallbackClip protects active acts and stationary clips, recovers to MelinoeRun when done", function()
  local g, view = guestWorld(), View.new(heroSjson)
  local function peerMoving(x, act)
    return { k = "7:3", id = 40211, c = "hero", n = "_PlayerUnit", s = 1, x = x, y = 200, a = 0, vx = 400, vy = 0, act = act }
  end
  local function peerIdle(x)
    return { k = "7:3", id = 40211, c = "hero", n = "_PlayerUnit", s = 1, x = x, y = 200, a = 0, vx = 0, vy = 0 }
  end
  local function feed(tick, time, ent, now)
    View.snapshot(view, makeSnap(tick, time, 7, { ent }), time + 90)
    View.update(view, g, now, 2, 40000, "F_Combat01")
  end

  -- Case A: moving puppet plays fallback clip while act is active -> protected during act -> recovers on act end!
  local act = { w = "WeaponStaffSpecial", ph = "fire", t0 = 2 } -- not in SJSON -> derived stays MelinoeRun
  feed(1, 10.00, peerMoving(100), 100.00)
  feed(2, 10.05, peerMoving(120, act), 100.15)
  feed(3, 10.10, peerMoving(140, act), 100.20)
  local p = view.puppets.byKey["7:3"]
  eq(p.clip, "MelinoeRun", "initially running")

  -- Fallback clip arrives during active act at tick 3
  View.events(view, { t = "ev2", v = 2, tick = 3, list = { { k = "anim", e = "7:3", clip = "Melinoe_Staff_Special_Fire" } } })
  feed(4, 10.15, peerMoving(160, act), 100.25)
  eq(p.clip, "Melinoe_Staff_Special_Fire", "fallback clip plays during active act")
  eq(p.source, "event-fallback", "source is event-fallback")

  -- Still active 0.50s later: MUST NOT interrupt while ent.act is active!
  feed(5, 10.70, peerMoving(300, act), 100.80)
  feed(6, 10.75, peerMoving(320, act), 100.85)
  eq(p.clip, "Melinoe_Staff_Special_Fire", "protected while act is still active")

  -- Act ends at tick 7 while still moving: immediately recovers back to MelinoeRun!
  feed(7, 10.80, peerMoving(340, nil), 100.90)
  feed(8, 10.85, peerMoving(360, nil), 100.95)
  feed(9, 10.90, peerMoving(380, nil), 101.00)
  eq(p.clip, "MelinoeRun", "recovers to MelinoeRun once act ends")
  eq(p.source, "derived", "source restored to derived")
  ok(view.fallbackRecovered >= 1, "fallbackRecovered incremented")

  -- Case B: moving puppet plays fallback clip WITHOUT act -> protected briefly, then recovers after >=0.35s sustained motion
  View.events(view, { t = "ev2", v = 2, tick = 9, list = { { k = "anim", e = "7:3", clip = "Melinoe_Equip_Flourish" } } })
  feed(10, 10.95, peerMoving(400, nil), 101.05)
  eq(p.clip, "Melinoe_Equip_Flourish", "act-free fallback plays")
  -- 0.15s later (< 0.35s): not cut off yet
  feed(11, 11.10, peerMoving(440, nil), 101.20)
  eq(p.clip, "Melinoe_Equip_Flourish", "not cut off inside 0.35s hold")
  -- 0.45s later (>= 0.35s sustained motion): recovers to MelinoeRun!
  feed(12, 11.40, peerMoving(520, nil), 101.50)
  feed(13, 11.45, peerMoving(540, nil), 101.55)
  eq(p.clip, "MelinoeRun", "recovers to MelinoeRun after sustained act-free movement")
  eq(p.source, "derived", "source restored to derived")

  -- Case C: authority sends covered SetAnimation ("MelinoeRun") while in event-fallback -> recovers immediately
  View.events(view, { t = "ev2", v = 2, tick = 13, list = { { k = "anim", e = "7:3", clip = "Melinoe_Custom_Pose" } } })
  feed(14, 11.50, peerMoving(560, nil), 101.60)
  eq(p.clip, "Melinoe_Custom_Pose", "custom pose active")
  View.events(view, { t = "ev2", v = 2, tick = 14, list = { { k = "anim", e = "7:3", clip = "MelinoeRun" } } })
  feed(15, 11.55, peerMoving(580, nil), 101.65)
  eq(p.clip, "MelinoeRun", "covered SetAnimation immediately recovers fallback to MelinoeRun")
  eq(p.source, "derived", "source derived after covered clip")

  -- Case D: stationary puppet playing emote/talk fallback -> NEVER interrupted even after 2.0s!
  feed(16, 11.60, peerIdle(580), 101.70)
  feed(17, 11.65, peerIdle(580), 101.75)
  feed(18, 11.70, peerIdle(580), 101.80)
  eq(p.clip, "MelinoeIdle", "idle now")
  View.events(view, { t = "ev2", v = 2, tick = 18, list = { { k = "anim", e = "7:3", clip = "Melinoe_Cauldron_Spell" } } })
  feed(19, 11.75, peerIdle(580), 101.85)
  eq(p.clip, "Melinoe_Cauldron_Spell", "stationary fallback plays")
  feed(20, 14.00, peerIdle(580), 104.10)
  feed(21, 14.05, peerIdle(580), 104.15)
  eq(p.clip, "Melinoe_Cauldron_Spell", "stationary fallback NOT interrupted after >2s")
  eq(p.source, "event-fallback", "still event-fallback while idle")
end)

test("9. D101 real H2TGuest peer hero unit: slot>=2, D040 isolation, proportional h2t_guest_submit, tp snap, and clean retirement", function()
  local Puppet = env.import("hack/puppet.lua")
  local things, isolated, submits, owners, redirects, retired = {}, {}, {}, {}, {}, {}
  local nextId, nextUnitId = 8000, 1000000
  local g = {
    SessionState = { MapLoads = 5 },
    SessionMapState = {},
    CurrentRun = { Hero = { ObjectId = 40000 } },
    IdExists = function(args) return things[args.Id] ~= nil end,
    GetLocation = function(args) local t = things[args.Id]; return t and { X = t.x, Y = t.y } or nil end,
    GetAngle = function(args) return things[args.Id] and things[args.Id].a or 0 end,
    IsLocationBlocked = function() return false end,
    SpawnObstacle = function(args)
      nextId = nextId + 1
      things[nextId] = { x = args.LocationX or 0, y = args.LocationY or 0, a = 0, name = args.Name }
      return nextId
    end,
    Destroy = function(args) things[args.Id] = nil end,
    Teleport = function(args)
      local t = things[args.Id]
      if t then t.x, t.y = args.OffsetX, args.OffsetY; t.teleports = (t.teleports or 0) + 1 end
    end,
    SetGoalAngle = function(args) if things[args.Id] then things[args.Id].a = args.Angle end end,
    SetAngle = function(args) if things[args.Id] then things[args.Id].a = args.Angle end end,
    SetUnitProperty = function(args) isolated[args.DestinationId .. ":" .. args.Property] = args.Value end,
    SetThingProperty = function(args) isolated[args.DestinationId .. ":" .. args.Property] = args.Value end,
    RemoveFromGroup = function(args) isolated[args.Id .. ":teams"] = table.concat(args.Names, ",") end,
    UseableOff = function(args) isolated[args.Id .. ":useable"] = false end,
    SetInvulnerable = function(args) isolated[args.Id .. ":invuln"] = true end,
    SetAnimation = function(args) if things[args.DestinationId] then things[args.DestinationId].anim = args.Name end end,
  }
  things[40000] = { x = 100, y = 100, a = 0 }

  local nativeSlots = {}
  local native = {
    h2t_guest_capacity = function() return 4 end,
    register_file_redirect = function(virtual, real) redirects[virtual] = real end,
    h2t_guest_owner = function(host, load, point, retain, conn, slot, reserve)
      owners[#owners + 1] = { host = host, load = load, point = point, retain = retain, slot = slot }
      if not retain then
        local cur = nativeSlots[slot]
        if cur then things[cur.id] = nil; retired[#retired + 1] = slot; nativeSlots[slot] = nil end
        return { epoch = 0, status = "empty" }
      end
      local cur = nativeSlots[slot]
      if not cur then
        -- Frame 1 queues join; Frame 2 publishes the real H2TGuest unit.
        nativeSlots[slot] = { queued = true, load = load }
        return { epoch = 0, status = "waiting for original input return" }
      elseif cur.queued then
        nextUnitId = nextUnitId + 1
        cur.queued, cur.id, cur.pub = false, nextUnitId, nextUnitId - 999900
        things[cur.id] = { x = 200, y = 100, a = 0, isUnit = true }
      end
      return { id = cur.id, publication = cur.pub, inputBound = true, epoch = load, status = "ready" }
    end,
    h2t_guest_connection = function(load, pub, token, online, slot)
      local cur = nativeSlots[slot]
      if cur and cur.pub == pub then cur.token = online and token or nil; return true end
      return false
    end,
    h2t_guest_clear = function(pub, token, slot)
      local cur = nativeSlots[slot]
      return cur ~= nil and cur.pub == pub and cur.token == token
    end,
    h2t_guest_submit = function(load, pub, token, seq, mx, my, ax, ay, buttons, slot)
      eq(buttons, 0, "peer H2TGuest never submits combat/use buttons")
      eq(ax, 0, "aimX always 0")
      eq(ay, 0, "aimY always 0")
      submits[#submits + 1] = { slot = slot, seq = seq, mx = mx, my = my, buttons = buttons }
      return true
    end,
  }

  local ps = Puppet.new()
  ps.native = native
  ps.modPath = "C:/mock/mod"
  ps.ownHero = 40000
  Puppet.room(ps, g, 1)

  -- Frame 1: allocates slot 2 (never slot 1!), registers H2TGuest.thing_bin, queues join.
  local ent = { k = "1:peer", c = "hero", n = "_PlayerUnit", x = 200, y = 100, a = 90 }
  local p = Puppet.ensure(ps, g, ent, 40000, 1.0)
  ok(p and p.nativeHero == true, "created as nativeHero")
  eq(p.nativeSlot, 2, "never uses slot 1 (reserved for local hero)")
  eq(p.pending, true, "frame 1 pending input_return")
  eq(redirects["Maps/bin/H2TGuest.thing_bin"], "C:/mock/mod/hack/H2TGuest.bin", "H2TGuest.thing_bin redirected")

  -- Frame 2: real H2TGuest unit published, D040 isolated, spawn marker destroyed, channel connected & cleared!
  p = Puppet.ensure(ps, g, ent, 40000, 1.05)
  eq(p.pending, false, "published on frame 2")
  ok(type(p.id) == "number" and p.id >= 1000001, "real H2TGuest unit id assigned")
  eq(p.spawnMarker, nil, "temporary spawn marker destroyed")
  eq(p.nativeReady, true, "private virtual pad channel ready")
  eq(ps.byId[p.id], p, "registered in byId for viewLocal foreign=0")
  -- D040 full isolation verified:
  eq(isolated[p.id .. ":CollideWithObstacles"], false, "CollideWithObstacles=false")
  eq(isolated[p.id .. ":CollideWithUnits"], false, "CollideWithUnits=false")
  eq(isolated[p.id .. ":StopsProjectiles"], false, "StopsProjectiles=false")
  eq(isolated[p.id .. ":teams"], "EnemyTeam,HeroTeam", "removed from EnemyTeam and HeroTeam")
  eq(isolated[p.id .. ":useable"], false, "UseableOff")
  eq(isolated[p.id .. ":invuln"], true, "SetInvulnerable")

  -- Normal walking target 60px right -> proportional full stick (1, 0) via h2t_guest_submit, NO Teleport!
  local tpBefore = things[p.id].teleports or 0
  Puppet.place(ps, g, p, 260, 100, 0, false)
  eq(#submits, 1, "submitted movement stick")
  near(submits[1].mx, 1.0, "full +X stick")
  near(submits[1].my, 0.0, "zero Y stick")
  eq(things[p.id].teleports or 0, tpBefore, "did not Teleport during normal running")

  -- Arrived within deadzone -> submits neutral (0, 0) to trigger stock MelinoeStop -> MelinoeIdle!
  things[p.id].x, things[p.id].y = 256, 100
  Puppet.place(ps, g, p, 260, 100, 180, false)
  eq(#submits, 2, "submitted neutral stop")
  near(submits[2].mx, 0.0, "neutral X")
  near(submits[2].my, 0.0, "neutral Y")
  eq(things[p.id].a, 180, "turned to facing 180 on idle")

  -- Explicit teleport (stepped=true) -> direct Teleport!
  Puppet.place(ps, g, p, 600, 400, 90, true)
  eq(things[p.id].x, 600, "teleported X")
  eq(things[p.id].y, 400, "teleported Y")
  ok((things[p.id].teleports or 0) > tpBefore, "explicit teleport called Teleport")

  -- Clean retirement on Puppet.clear!
  Puppet.clear(ps, g)
  eq(#retired, 1, "retired native H2TGuest slot")
  eq(retired[1], 2, "retired slot 2")
  eq(ps.nativeSlots[2], nil, "slot 2 freed")
end)

print(("teleport_motion: %d passed, %d failed"):format(passed, failures))
if failures > 0 then os.exit(1) end
