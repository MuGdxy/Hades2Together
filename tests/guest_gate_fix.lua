-- Guest gate and view: session flags, reload audit, follow, persistent-state
-- digest and the F7-F10 boundary frames (offline, repository only).
--   lua tests/guest_gate_fix.lua
local root = (arg and arg[0] or ""):match("^(.*)[/\\]tests[/\\]guest_gate_fix%.lua$") or "."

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

local function stockGame()
  local g = { SessionState = {}, SessionMapState = {}, calls = {},
    RoomData = { F_Combat01 = { Name = "F_Combat01", HeroStartPoint = 510 }, F_Reprieve01 = { Name = "F_Reprieve01" } },
    HubRoomData = { Hub_Main = { LoadPackages = { "Moros" } } },
    GameState = { QuestStatus = { Q = "Unlocked" }, Resources = { Gold = 5 } },
    MapState = { ActiveObstacles = {}, RoomRequiredObjects = {} } }
  for _, name in ipairs({ "StartRoom", "RestoreUnlockRoomExits", "LoadMap", "SetupObstacle", "RunEventsGeneric",
    "CheckQuestStatus", "UnlockAchievement", "SacrificeHealth", "UseLoot", "CreateRoom", "RandomChance" }) do
    g[name] = function() g.calls[name] = (g.calls[name] or 0) + 1 end
  end
  g.SetPlayerInvulnerable = function(flag) g.CurrentRun.Hero.InvulnerableFlags[flag] = true end
  g.SetPlayerVulnerable = function(flag) g.CurrentRun.Hero.InvulnerableFlags[flag] = nil end
  g.CurrentRun = { RoomHistory = {}, RoomCreations = { F_Combat01 = 2 },
    Hero = { ObjectId = 40000, Health = 30, InvulnerableFlags = {} }, CurrentRoom = { Name = "F_Reprieve01" } }
  g.thread = function(fn) fn() end
  return g
end

-- --------------------------------------------------------- session flags ----

test("uninstall restores the session flags to their values before the gate", function()
  local g = stockGame()
  g.SessionState.BlockSpawns = true -- set by the stock EditingMode option
  local state = Gate.new()
  Gate.install(state, g, "load")
  g.StartRoom(g.CurrentRun, g.CurrentRun.CurrentRoom)
  eq(g.SessionState.BlockHeroDeath, true)
  Gate.uninstall(state, g)
  eq(g.SessionState.BlockSpawns, true, "pre-gate value kept")
  eq(g.SessionState.BlockHeroDeath, nil, "gate value removed")
  eq(g.CurrentRun.Hero.InvulnerableFlags.H2TGuest, nil)
end)

test("a hot reload keeps the first installation order and the guard", function()
  local g = stockGame()
  local state = Gate.new()
  Gate.install(state, g, "RoomLogic.lua")
  local first = state.startRoomInstalledSeq
  g.StartRoom(g.CurrentRun, g.CurrentRun.CurrentRoom)
  local fresh = loader()
  local Fresh, FreshStatus = fresh.import("hack/guest_gate.lua"), fresh.import("hack/guest_gate_status.lua")
  Gate.uninstall(state, g)
  eq(g.SessionState.BlockSpawns, nil, "restored during the reload gap")
  Fresh.install(state, g, "reload")
  eq(state.startRoomInstalledSeq, first, "first installation kept")
  eq(g.SessionState.BlockSpawns, true, "guard back after the reinstall")
  local lines = {}
  FreshStatus.lines(state, g, lines)
  assert(table.concat(lines, "\n"):find("installedBeforeStartRoom=true", 1, true))
  Fresh.uninstall(state, g)
  eq(g.SessionState.BlockSpawns, nil)
end)

-- ---------------------------------------------------------------- follow ----

test("follow builds a minimal room: no CreateRoom, no RNG, no run counter", function()
  local g = stockGame()
  local state = Gate.new()
  Gate.install(state, g, "test")
  local function counts(t)
    local keys = {}
    for k, v in pairs(t) do keys[#keys + 1] = tostring(k) .. "=" .. tostring(v) end
    table.sort(keys)
    return table.concat(keys, ",")
  end
  local creations = counts(g.CurrentRun.RoomCreations)
  eq(Gate.follow(state, g, "F_Combat01"), "loading")
  eq(g.calls.CreateRoom, nil)
  eq(g.calls.RandomChance, nil)
  eq(counts(g.CurrentRun.RoomCreations), creations)
  local room = g.CurrentRun.CurrentRoom
  eq(room.Name, "F_Combat01"); eq(room.Encounter.Name, "F_Combat01"); eq(room.HeroStartPoint, 510)
  eq(room.RoomCreations, nil)
  eq(g.calls.LoadMap, 1, "stock LoadMap body")
  eq(state.rejected.LoadMap, nil)
  -- OnAnyLoad -> guest StartRoom; then the same name is not loaded again.
  g.StartRoom(g.CurrentRun, room)
  eq(Gate.follow(state, g, "F_Combat01"), "already")
  eq(g.calls.LoadMap, 1)
  -- A hub map is never followed as a puppet room (D068: the Crossroads runs in
  -- local mode, client/hub_local.lua); a minimal room with a hub name stops the
  -- game thread in the retail DoPatches (PatchLogic.lua:738, hub live run 3).
  eq(Gate.follow(state, g, "Hub_Main"), "hub map")
  eq(g.CurrentRun.CurrentRoom.Name, "F_Combat01", "the room record is untouched")
  eq(Gate.follow(state, g, "Nowhere"), "cannot follow to Nowhere")
  -- Any other LoadMap is refused and counted.
  g.LoadMap({ Name = "Hub_PreRun" })
  eq(g.calls.LoadMap, 1, "only the F_Combat01 follow reached the stock LoadMap")
  eq(state.rejected.LoadMap, 1)
end)

test("a failing LoadMap restores the previous CurrentRoom", function()
  local g = stockGame()
  g.LoadMap = function() error("load failed") end
  local state = Gate.new()
  Gate.install(state, g, "test")
  local previous = g.CurrentRun.CurrentRoom
  eq(Gate.follow(state, g, "F_Combat01"), "loading")
  eq(g.CurrentRun.CurrentRoom, previous)
  assert(state.followError:find("load failed", 1, true), state.followError)
  eq(state.following, nil)
end)

-- --------------------------------------------------- refused entry points ----

test("platform, load-path and interaction entries are refused and counted", function()
  local g = stockGame()
  local state = Gate.new()
  Gate.install(state, g, "test")
  g.CheckQuestStatus({ Silent = true })
  g.UnlockAchievement({ Name = "A" })
  g.SacrificeHealth({ SacrificeHealth = 3, DeductHealth = true })
  g.UseLoot({}, {})
  g.RunEventsGeneric({ { FunctionName = "X" } }, {})
  eq(g.calls.CheckQuestStatus, nil); eq(g.calls.UnlockAchievement, nil); eq(g.calls.SacrificeHealth, nil)
  eq(g.calls.UseLoot, nil); eq(g.calls.RunEventsGeneric, nil)
  local lines = {}
  GateStatus.lines(state, g, lines)
  local text = table.concat(lines, "\n")
  assert(text:find("gatePlatform UnlockAchievement=1", 1, true), text)
  assert(text:find("CheckQuestStatus=1", 1, true), text)
  assert(text:find("RunEventsGeneric=1", 1, true), text)
  assert(text:find("gateInteract RecordUse=0 UseLoot=1", 1, true), text)
  assert(text:find("SacrificeHealth=1", 1, true), text)
end)

test("a set-up obstacle keeps its look only and leaves every registry", function()
  local g = stockGame()
  local calls = {}
  for _, name in ipairs({ "Activate", "SetAnimation", "UseableOff", "AttachLua" }) do
    g[name] = function(args) calls[#calls + 1] = name .. ":" .. tostring(args.Id or args.DestinationId) end
  end
  local state = Gate.new()
  Gate.install(state, g, "test")
  g.SetupObstacle({ Name = "HealthFountain", ObjectId = 42, Activate = true, Animation = "Fountain", BlockExitUntilUsed = true })
  eq(table.concat(calls, ","), "Activate:42,SetAnimation:42,UseableOff:42")
  eq(g.MapState.ActiveObstacles[42], nil)
  eq(g.MapState.RoomRequiredObjects[42], nil)
  -- Something registered before the gate is purged by the guest StartRoom.
  g.MapState.RoomRequiredObjects[43] = {}
  g.MapState.ActiveObstacles[43] = {}
  g.StartRoom(g.CurrentRun, g.CurrentRun.CurrentRoom)
  eq(g.MapState.RoomRequiredObjects[43], nil)
  eq(g.MapState.ActiveObstacles[43], nil)
  eq(state.purged, 1, "one object, both registries")
end)

-- ------------------------------------------------------ persistent state ----

-- D040: in-memory GameState changes are no failure. DoPatches (save migration
-- in memory) and UpdateTimers (GameState/run clocks; RunLogic.lua:2602-2690:
-- its only presentations are TimedBuffKeepsake, ChaosTimeCurse and the biome
-- timer, none of which a guest's local run has) run as stock; what D040 counts
-- (persistence, platform) stays at zero.
test("DoPatches and UpdateTimers run as stock in memory; persistence and platform stay zero", function()
  local g = stockGame()
  g.DoPatches = function() g.GameState.Patched = (g.GameState.Patched or 0) + 1 end
  g.UpdateTimers = function(dt) g.GameState.TotalTime = (g.GameState.TotalTime or 0) + dt end
  local state = Gate.new()
  Gate.install(state, g, "test")
  g.DoPatches()
  g.StartRoom(g.CurrentRun, g.CurrentRun.CurrentRoom)
  g.DoPatches()
  g.UpdateTimers(0.016)
  eq(g.GameState.Patched, 2)
  eq(g.GameState.TotalTime, 0.016)
  eq(state.rejected.DoPatches, nil); eq(state.rejected.UpdateTimers, nil)
  eq(GateStatus.total(state, Gate.PERSIST), 0)
  eq(GateStatus.total(state, Gate.PLATFORM), 0)
end)

-- D079: a hidden local obstacle is destroyed on the next guest frame
-- (Gate.frame), not after a wait; the stock caller can still use the id in the
-- code that spawned it, however long that takes on the clock.
test("a hidden local obstacle is destroyed on the next guest frame, never in its own", function()
  local g = stockGame()
  local alive, destroyed, nextId = {}, {}, 700
  g.SpawnObstacle = function() nextId = nextId + 1; alive[nextId] = true; return nextId end
  g.IdExists = function(args) return alive[args.Id] == true end
  g.Destroy = function(args) alive[args.Id] = nil; destroyed[#destroyed + 1] = args.Id end
  for _, name in ipairs({ "SetAlpha", "UseableOff", "SetThingProperty" }) do g[name] = function() end end
  g.wait = function() error("the gate must not wait for a duration") end
  local state = Gate.new()
  Gate.install(state, g, "test")
  local first = g.SpawnObstacle({ Name = "LobAmmoPack", AttachedTable = {} })
  eq(state.spawns.hidden, 1); eq(alive[first], true, "still there for its caller")
  eq(Gate.frame(state, g), 1, "destroyed on the next frame")
  eq(alive[first], nil); eq(state.localSpawned[first], nil); eq(state.spawns.destroyed, 1)
  local second = g.SpawnObstacle({ Name = "LobAmmoPack", AttachedTable = {} })
  local line
  local lines = {}; GateStatus.lines(state, g, lines)
  for _, l in ipairs(lines) do if l:find("^gateLocal ") then line = l end end
  eq(line:match("pendingDestroy=(%d+)"), "1", line)
  eq(Gate.frame(state, g), 1); eq(alive[second], nil)
  eq(Gate.frame(state, g), 0, "nothing twice"); eq(#destroyed, 2); eq(state.spawns.destroyed, 2)
end)

-- ----------------------------------------------------------------- view ----

local function snap(tick, time, inst, name, ents)
  return { t = "snap2", v = 2, tick = tick, time = time, room = inst and { name = name or "A", inst = inst, exits = false, combat = false },
    ack = { 0, 0 }, hud = { false, false }, ents = ents or {} }
end

local function viewWorld()
  local objects, nextId = {}, 900000
  local g = { objects = objects, SessionState = { MapLoads = 1 }, SessionMapState = {}, MapState = { ActiveObstacles = {}, RoomRequiredObjects = {} },
    EnemyData = { Brawler = {} }, UnitSetData = { Allies = { Frinos = {} } }, ObstacleData = { HealthFountain = {} }, spawned = {} }
  local function spawn(kind, args)
    nextId = nextId + 1
    objects[nextId] = { kind = kind, name = args.Name, X = args.LocationX or 0, Y = args.LocationY or 0 }
    g.spawned[#g.spawned + 1] = kind .. ":" .. args.Name
    return nextId
  end
  g.IdExists = function(args) return objects[args.Id] ~= nil end
  g.SpawnUnit = function(args) return spawn("unit", args) end
  g.SpawnObstacle = function(args) return spawn("obstacle", args) end
  for _, name in ipairs({ "LoadPackages", "SetThingProperty", "SetUnitProperty", "RemoveFromGroup", "SetInvulnerable",
    "Activate", "SetScale", "SetGoalAngle", "SetAngle", "Destroy" }) do g[name] = function() end end
  g.UseableOff = function(args) objects[args.Id].useable = false end
  g.Teleport = function(args) local o = objects[args.Id]; o.X, o.Y, o.teleports = args.OffsetX, args.OffsetY, (o.teleports or 0) + 1 end
  g.SetAnimation = function(args) objects[args.DestinationId].animation = args.Name end
  g.GetLocation = function(args) local o = objects[args.Id]; return o and { X = o.X, Y = o.Y } end
  g.GetName = function(args) return objects[args.Id] and objects[args.Id].name end
  objects[40000] = { kind = "map", name = "_PlayerUnit", X = 1, Y = 2 }
  objects[42] = { kind = "map", name = "HealthFountain", X = 5, Y = 5 }
  objects[43] = { kind = "map", name = nil, X = 6, Y = 6 }
  return g
end

test("F7: no follow while the local map is already the newest; instance and tick never go back", function()
  local view = View.new()
  View.snapshot(view, snap(1, 0.05, 1, "A"), 0.05)
  View.snapshot(view, snap(2, 0.10, 1, "A"), 0.10)
  View.snapshot(view, snap(3, 0.15, 2, "B"), 0.15)
  eq(View.update(view, {}, 0.16, 1, 1, "B"), nil, "local B while rendering A")
  eq(view.waitingRoom, 1)
  eq(View.update(view, {}, 0.16, 1, 1, "A"), "B", "local A must follow B")
  eq(View.snapshot(view, snap(4, 0.20, 1, "A"), 0.20), nil, "instance 1 after 2")
  -- A loading frame without a room still raises the tick mark.
  eq(View.snapshot(view, snap(5, 0.25), 0.25), true)
  eq(View.snapshot(view, snap(5, 0.25, 2, "B"), 0.25), nil, "same tick after a no-room frame")
  eq(View.snapshot(view, snap(6, 0.30, 2, "B"), 0.30), true)
  eq(view.dropped.staleInst, 1); eq(view.dropped.staleTick, 1)
end)

test("F8: unknown unit names never spawn, unknown objects spawn as BlankObstacle, map objects need a readable equal name", function()
  local g, puppets = viewWorld(), Puppet.new()
  eq(Puppet.ensure(puppets, g, { k = "1:1", c = "unit", n = "NotAUnit", x = 1, y = 1 }, 40000), nil)
  eq(puppets.refused.unknownUnit, 1)
  assert(Puppet.ensure(puppets, g, { k = "1:2", c = "unit", n = "Frinos", x = 1, y = 1 }, 40000), "UnitSetData unit")
  local blank = Puppet.ensure(puppets, g, { k = "1:3", c = "obj", n = "NotAnObstacle", x = 1, y = 1 }, 40000)
  eq(g.objects[blank.id].name, "BlankObstacle")
  eq(puppets.refused.unknownObject, 1)
  local fountain = Puppet.ensure(puppets, g, { k = "1:4", c = "obj", n = "HealthFountain", id = 42 }, 40000)
  eq(fountain.native, true)
  eq(g.objects[42].useable, false, "taken-over map object made unusable")
  -- Nameless map object: not taken over; without a place nothing is drawn.
  eq(Puppet.ensure(puppets, g, { k = "1:5", c = "obj", n = "HealthFountain", id = 43 }, 40000), nil)
  eq(puppets.refused.objNotNative, 1)
  -- Without GetName nothing is taken over either.
  g.GetName = nil
  eq(Puppet.ensure(Puppet.new(), g, { k = "1:6", c = "obj", n = "HealthFountain", id = 42 }, 40000), nil)
  eq(table.concat(g.spawned, ","), "unit:Frinos,obstacle:BlankObstacle")
end)

local function part(tick, i, n, ents, room)
  local s = snap(tick, tick * 0.05, 1, room or "A", ents)
  s.part, s.parts = i, n
  return s
end
local function unit(k) return { k = k, c = "unit", n = "Brawler", x = 0, y = 0 } end

test("F9: parts are reset on reconnect, must agree, keys stay unique and the frame is bounded", function()
  local view = View.new()
  View.snapshot(view, part(1, 1, 2, { unit("1:1") }), 0)
  View.reset(view) -- reconnect
  eq(view.partial, nil, "reset drops the half frame")
  View.snapshot(view, part(1, 2, 2, { unit("1:2") }), 0)
  eq(#view.snaps, 0, "a part of the old stream does not complete a frame")
  -- Disagreeing room between parts: whole frame dropped.
  View.snapshot(view, part(2, 1, 2, { unit("1:1") }), 0)
  View.snapshot(view, part(2, 2, 2, { unit("1:2") }, "B"), 0)
  eq(#view.snaps, 0); eq(view.dropped.inconsistentParts, 1)
  -- Disagreeing hud.
  View.snapshot(view, part(3, 1, 2, { unit("1:1") }), 0)
  local p = part(3, 2, 2, { unit("1:2") }); p.hud = { false, { hp = 1, mhp = 1, mp = 1, mmp = 1 } }
  View.snapshot(view, p, 0)
  eq(#view.snaps, 0); eq(view.dropped.inconsistentParts, 2)
  -- The same key in two parts.
  View.snapshot(view, part(4, 1, 2, { unit("1:1") }), 0)
  View.snapshot(view, part(4, 2, 2, { unit("1:1") }), 0)
  eq(#view.snaps, 0); eq(view.dropped.duplicateKey, 1)
  -- Over the frame budget.
  local many = {}
  for i = 1, 1024 do many[i] = unit("1:" .. i) end
  for i = 1, 5 do View.snapshot(view, part(5, i, 5, many), 0) end
  eq(#view.snaps, 0); eq(view.dropped.frameTooLarge, 1)
  -- A good frame still assembles.
  View.snapshot(view, part(6, 1, 2, { unit("1:1") }), 0)
  View.snapshot(view, part(6, 2, 2, { unit("1:2") }), 0)
  eq(#view.snaps, 1); eq(#view.snaps[1].ents, 2)
end)

test("F9: a late ev2 of the previous room is never played in the new one", function()
  local g, view = viewWorld(), View.new()
  for i = 1, 3 do View.snapshot(view, snap(i, i * 0.05, 1, "A", { unit("1:9") }), i * 0.05) end
  for i = 4, 8 do View.snapshot(view, snap(i, i * 0.05, 2, "A", { unit("2:9") }), i * 0.05) end
  View.events(view, { t = "ev2", v = 2, tick = 3, list = { { k = "anim", e = "1:9", clip = "Old" } } })
  eq(#view.events, 0, "dropped on arrival")
  -- Queued before the new instance was seen, played after: dropped too.
  local fresh = View.new()
  for i = 1, 3 do View.snapshot(fresh, snap(i, i * 0.05, 1, "A", { unit("1:9") }), i * 0.05) end
  View.events(fresh, { t = "ev2", v = 2, tick = 3, list = { { k = "anim", e = "2:9", clip = "Old" } } })
  for i = 4, 9 do View.snapshot(fresh, snap(i, i * 0.05, 2, "A", { unit("2:9") }), i * 0.05) end
  View.update(fresh, g, 0.45, 1, 40000, "A")
  eq(fresh.played, 0)
  eq(fresh.dropped.lateEvents, 1)
  eq(view.dropped.lateEvents, 1)
end)

test("F10: an own hero without a position is not aligned, not subtracted, and an error is raised once", function()
  local g, view = viewWorld(), View.new()
  local own = { k = "1:4", c = "hero", s = 1 } -- no x/y
  for i = 1, 3 do View.snapshot(view, snap(i, i * 0.05, 1, "A", { own }), i * 0.05) end
  eq(View.update(view, g, 0.2, 1, 40000, "A"), nil)
  eq(view.alignments, nil)
  eq(view.ownMissing, 1)
  eq(view.deviation.samples, 0)
  eq(g.objects[40000].teleports, nil)
  -- A drawing error on the newest frame is raised once, then held.
  g.IdExists = function() error("engine fault") end
  View.snapshot(view, snap(4, 0.2, 1, "A", { unit("1:9") }), 0.2)
  local first = select(2, pcall(View.update, view, g, 0.5, 1, 40000, "A"))
  assert(tostring(first):find("engine fault", 1, true), tostring(first))
  eq(pcall(View.update, view, g, 0.51, 1, 40000, "A"), true, "held, not raised again")
  eq(view.heldOnError, 1)
  eq(view.errors, 1)
end)

-- ----------------------------------------------------------- seat labels ----

local function labelWorld()
  local g = viewWorld()
  g.Attach = function(args)
    local o, t = g.objects[args.Id], g.objects[args.DestinationId]
    o.attachedTo, o.X, o.Y = args.DestinationId, t.X + (args.OffsetX or 0), t.Y + (args.OffsetY or 0)
  end
  g.CreateTextBox = function(args) g.objects[args.Id].text = args.RawText end
  g.SetColor, g.AddOutline = function() end, function() end
  g.Destroy = function(args) g.objects[args.Id] = nil end
  return g
end

local function heroEnt(k, s, x, y) return { k = k, c = "hero", n = "_PlayerUnit", s = s, x = x, y = y, a = 0 } end

local function labels(g)
  local out = {}
  for id, o in pairs(g.objects) do
    -- The D120 foot ring (client/appearance.lua, RespawnCircle) is attached too; it is not a seat label.
    if o.attachedTo and o.animation ~= "RespawnCircle" then out[#out + 1] = { id = id, target = o.attachedTo, text = o.text, arrow = o.animation == "Arrow_DownHighlight" } end
  end
  table.sort(out, function(a, b) return a.id < b.id end)
  return out
end

test("seat labels: one name label per peer hero puppet, the seat arrow on the local hero, rebuilt per instance", function()
  local g, view = labelWorld(), View.new()
  local names = { "Host", "Guest Two", "Third" }
  -- The seat names arrive in snap2 (names: seat -> name or false).
  local function frame(tick, inst, ents, now, who)
    local msg = snap(tick, tick * 0.05, inst, "A", ents)
    msg.names = who or names
    View.snapshot(view, msg, tick * 0.05)
    View.update(view, g, now, 2, 40000, "A")
  end
  local ents = { heroEnt("1:3", 1, 100, 100), heroEnt("1:4", 2, 1, 2), heroEnt("1:5", 3, 300, 300) }
  for i = 1, 3 do frame(i, 1, ents, 0.2) end
  local list = labels(g)
  eq(#list, 3, "two peer labels and one arrow")
  local peer = view.puppets.byKey["1:3"]
  eq(peer.label.attachedTo, peer.id)
  eq(g.objects[peer.label.id].text, "Host")
  eq(g.objects[peer.label.id].attachedTo, peer.id)
  eq(view.puppets.own.attachedTo, 40000)
  eq(g.objects[view.puppets.own.id].animation, "Arrow_DownHighlight")
  eq(view.puppets.own.kind, "arrow")
  -- Readback lines.
  local lines = {}
  View.lines(view, g, lines)
  local text = table.concat(lines, "\n")
  assert(text:find(("labelId=%d labelAttachedTo=%d labelText=Host labelKind=label labelExists=true labelDx=0.00 labelDy=-164.00")
    :format(peer.label.id, peer.id), 1, true), text)
  assert(text:find("ownHero id=40000 labelId=%d+ labelAttachedTo=40000 labelText=Guest%%20Two labelKind=arrow labelExists=true"), text)
  -- Steady frames make nothing new.
  local made = view.puppets.labelsMade
  for i = 4, 6 do frame(i, 1, ents, 0.3) end
  eq(view.puppets.labelsMade, made, "no relabel while nothing changes")
  -- A renamed seat: the label is replaced, still exactly one.
  frame(7, 1, ents, 0.4, { "Host2", "Guest Two", "Third" })
  eq(g.objects[peer.label.id].text, "Host2")
  eq(#labels(g), 3)
  -- A peer leaves: its puppet and label go.
  local gone = view.puppets.byKey["1:5"].label.id
  frame(8, 1, { ents[1], ents[2] }, 0.5)
  eq(g.objects[gone], nil, "label destroyed with its puppet")
  eq(#labels(g), 2)
  -- New room instance: puppets and labels rebuilt, one each again.
  local oldPeerLabel, oldArrow = view.puppets.byKey["1:3"].label.id, view.puppets.own.id
  for i = 9, 12 do frame(i, 2, { heroEnt("2:3", 1, 50, 50), heroEnt("2:4", 2, 1, 2) }, 0.65) end
  eq(g.objects[oldPeerLabel], nil); eq(g.objects[oldArrow], nil)
  local after = labels(g)
  eq(#after, 2)
  eq(view.puppets.byKey["2:3"].label.attachedTo, view.puppets.byKey["2:3"].id)
  eq(view.puppets.own.attachedTo, 40000)
  -- Without a known name nothing is attached (no guessed label).
  local g2, view2 = labelWorld(), View.new()
  for i = 1, 3 do
    View.snapshot(view2, snap(i, i * 0.05, 1, "A", ents), i * 0.05)
    View.update(view2, g2, 0.2, 2, 40000, "A")
  end
  eq(#labels(g2), 0)
end)

test("StartNewGame routes HubRoomData maps to orig(nil) + Hero.IsDead = true and passes RoomData maps through", function()
  local g = stockGame()
  g.HubRoomData.Hub_PreRun = { Name = "Hub_PreRun" }
  g.RoomData.F_Opening01 = { Name = "F_Opening01", GameStart = true }
  local calls = {}
  g.StartNewGame = function(mapName)
    calls[#calls + 1] = mapName == nil and "<nil>" or mapName
    g.GameState = { fresh = true }
    g.CurrentRun = { Hero = { ObjectId = 40000 } }
  end
  local state = Gate.new()
  Gate.install(state, g, "RunLogic.lua")

  g.StartNewGame("Hub_PreRun")
  eq(calls[1], "<nil>", "Hub_PreRun routes to orig(nil)")
  eq(g.CurrentRun.Hero.IsDead, true, "Hub_PreRun sets Hero.IsDead = true")

  g.StartNewGame("Hub_Main")
  eq(calls[2], "<nil>", "Hub_Main routes to orig(nil)")
  eq(g.CurrentRun.Hero.IsDead, true, "Hub_Main sets Hero.IsDead = true")

  g.StartNewGame("F_Opening01")
  eq(calls[3], "F_Opening01", "F_Opening01 passes through unchanged")
  eq(g.CurrentRun.Hero.IsDead, nil, "F_Opening01 leaves Hero.IsDead nil")
  Gate.uninstall(state, g)
end)

test("hub cold-boot DeathAreaRoomTransition and RunEventsGeneric route cleanly to Gate.startRoom with 0 step errors", function()
  local g = stockGame()
  g.HubRoomData.Hub_PreRun = { Name = "Hub_PreRun" }
  g.HubRoomData.Hub_Main = {
    Name = "Hub_Main",
    LoadPackages = { "Moros" },
    OnLoadEvents = { { FunctionName = "StartDeathLoop", Args = {} } },
  }
  for _, name in ipairs({ "SetupHeroObject", "SwitchActiveUnit", "DisableRoomTraps", "LoadPackages",
    "RemoveInputBlock", "UpdateWeaponMana", "RefillMana", "ToggleCombatControl" }) do
    g[name] = function() g.calls[name] = (g.calls[name] or 0) + 1 end
  end
  g.StartDeathLoop = function() error("StartDeathLoop must never run on guest") end
  g.DeathAreaRoomTransition = function() error("DeathAreaRoomTransition must never run on guest") end
  g.CombatControlsDefaults = { "Attack1" }

  local state = Gate.new()
  Gate.install(state, g, "RoomLogic.lua")

  g.DeathAreaRoomTransition(g.HubRoomData.Hub_PreRun)
  eq(state.lastStartPath, "hub_transition", "Hub_PreRun routed via hub_transition")
  eq(state.roomName, "Hub_PreRun", "state.roomName set to Hub_PreRun")
  eq(state.startFailed, 0, "0 start failures on Hub_PreRun cold boot")

  g.RunEventsGeneric(g.HubRoomData.Hub_Main.OnLoadEvents, g.HubRoomData.Hub_Main)
  eq(state.roomName, "Hub_Main", "state.roomName set to Hub_Main")
  eq(state.startFailed, 0, "0 start failures on Hub_Main cold boot")
  eq(state.rejected.HubOnLoadEvents, 1, "HubOnLoadEvents counted")
  Gate.uninstall(state, g)
end)

print(("%d passed, %d failed"):format(passed, failures))
if failures > 0 then os.exit(1) end
