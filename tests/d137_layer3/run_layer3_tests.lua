-- tests/d137_layer3/run_layer3_tests.lua
-- D137 v0.2.0 Layer-3 Visual/Client Decoupling Offline Verification Suite.
--
-- Covers real production Layer-3 modules:
--   1. 4 obsolete visual mirror modules deleted & zero residual references in whitelist
--   2. H-17 unbound from visual presentation name lists (SeatBlock) & MP-05 explicit cutscene subscription
--   3. Unified continuous adaptive jitter buffer clamp(Ts + 3*sigma_j, Ts, 200.0 ms),
--      <= 35 ms obstacle-clamped extrapolation, and > 250 ms puppet pose freeze
--   4. WorldView D137 observable DOF projection & clean Console/Status diagnostics
--
-- Run: texlua tests/d137_layer3/run_layer3_tests.lua

local t0 = os.clock()

local scriptPath = debug and debug.getinfo and debug.getinfo(1, "S").source:gsub("^@", "") or ""
local repoRoot = scriptPath:gsub("[/\\]tests[/\\]d137_layer3[/\\]run_layer3_tests%.lua$", "")
if repoRoot == "" or repoRoot == scriptPath then
  repoRoot = "."
end
package.path = repoRoot .. "/?.lua;" .. repoRoot .. "/?/init.lua;" .. package.path

-- Isolated Hell2Modding-style environment for src/* modules that use `import(...)`.
local function makeModEnv()
  local env = setmetatable({
    _PLUGIN = { plugins_mod_folder_path = repoRoot .. "/src" },
    config = {},
    rom = {
      log = { info = function() end, warning = function() end },
      data = {},
      game = {},
    },
  }, { __index = _G })
  env._G = env
  local mods = {}
  function env.import(path)
    if not mods[path] then
      mods[path] = assert(loadfile(repoRoot .. "/src/" .. path, "t", env))()
    end
    return mods[path]
  end
  return env
end

local modEnv = makeModEnv()
local Messages = modEnv.import("protocol/messages.lua")
local Session = modEnv.import("protocol/session.lua")
local CutscenePart = modEnv.import("hack/cutscene.lua")
local CutscenePlay = modEnv.import("client/cutscene_play.lua")
local SeatBlockPart = modEnv.import("hack/seat_block.lua")
local WorldView = modEnv.import("hack/world_view.lua")
local Puppet = modEnv.import("hack/puppet.lua")
local View = modEnv.import("client/view.lua")
local Play = modEnv.import("client/play.lua")
local Console = modEnv.import("dev/console.lua")
local StatusPart = modEnv.import("dev/status.lua")

local passed, failed = 0, 0
local failures = {}

local function assertEq(actual, expected, msg)
  if actual ~= expected then
    error(("%s: expected %s, got %s"):format(msg or "assertEq", tostring(expected), tostring(actual)), 2)
  end
end

local function assertNear(actual, expected, eps, msg)
  eps = eps or 1e-2
  if type(actual) ~= "number" or type(expected) ~= "number" or math.abs(actual - expected) > eps then
    error(("%s: expected %.4f (+/- %.4f), got %s"):format(msg or "assertNear", expected, eps, tostring(actual)), 2)
  end
end

local function assertTrue(cond, msg)
  if not cond then
    error(msg or "assertion failed", 2)
  end
end

local function runTest(name, fn)
  local ok, err = xpcall(fn, debug.traceback)
  if ok then
    passed = passed + 1
    io.write(("[PASS] %s\n"):format(name))
  else
    failed = failed + 1
    failures[#failures + 1] = { name = name, err = tostring(err) }
    io.write(("[FAIL] %s:\n%s\n"):format(name, tostring(err)))
  end
end

-- ============================================================================
-- 1. Deleted Modules & Zero Residual References Audit
-- ============================================================================
runTest("1. Obsolete visual mirror & dead D137 modules deleted & zero residual references in whitelist", function()
  local deletedFiles = {
    "src/hack/pres_mirror.lua",
    "src/client/pres_mirror.lua",
    "src/hack/authlean.lua",
    "src/hack/room_intro.lua",
    "src/core/pres_extract.lua",
    "src/core/audio_decouple.lua",
    "src/gameplay/d137_closure.lua",
    "src/hack/seat_progression.lua",
    "src/hack/seat_shops.lua",
  }
  for _, rel in ipairs(deletedFiles) do
    local f = io.open(repoRoot .. "/" .. rel, "r")
    if f then
      f:close()
      error("File should have been deleted: " .. rel)
    end
  end

  local whitelist = {
    "src/hack/cutscene.lua",
    "src/client/cutscene_play.lua",
    "src/client/room_intro.lua",
    "src/hack/seat_block.lua",
    "src/hack/world_view.lua",
    "src/hack/puppet.lua",
    "src/client/view.lua",
    "src/client/play.lua",
    "src/dev/console.lua",
    "src/dev/status.lua",
  }
  local forbidden = {
    "pres_mirror", "PresMirror",
    "authlean", "Authlean",
    "hack/room_intro",
    "hack/aim",
    "protocol/actions",
    "hack/guest_input",
    "client/input",
  }
  for _, rel in ipairs(whitelist) do
    local f = assert(io.open(repoRoot .. "/" .. rel, "r"), "Missing whitelist file: " .. rel)
    local content = f:read("*a")
    f:close()
    for _, pat in ipairs(forbidden) do
      assertTrue(content:find(pat, 1, true) == nil,
        ("Forbidden reference '%s' found in %s"):format(pat, rel))
    end
  end
end)

-- ============================================================================
-- 2. H-17 Unbound from Presentation Names & MP-05 Cutscene Subscription
-- ============================================================================
runTest("2a. H-17 SeatBlock unbound from visual presentation names; only real gameplay locks write H-17", function()
  local game = setmetatable({
    session = Session.new("serve", 4),
    seatContext = { run = {}, seats = { [1] = true, [2] = true }, seatOf = {} },
    StockSeat = function() return 1 end,
  }, { __index = SeatBlockPart.methods })
  local hero1 = { ObjectId = 40000 }
  game.seatContext.seatOf[hero1] = 1
  modEnv.rom.game = {
    CurrentRun = game.seatContext.run,
    SessionMapState = {},
    EnemyData = {
      Chronos = {
        OnDeathFunctionName = "ChronosKillPresentation",
        AIStages = { { TransitionFunction = "ChronosPhaseTransition" } },
      },
      Typhon = {
        OnDeathFunctionName = "TyphonHeadKillPresentation",
        AIStages = { { ThreadedEvents = { { FunctionName = "TyphonHeadStageTransition" } } } },
      },
    },
  }
  game.seatContext.run.Hero = hero1

  local allEntries = SeatBlockPart.resolveAllEntries(modEnv.rom.game)
  assertEq(#allEntries, 2, "only LeaveRoom & LoadMap in all entries")
  assertEq(allEntries[1], "LeaveRoom", "LeaveRoom")
  assertEq(allEntries[2], "LoadMap", "LoadMap")

  local visualNames = {
    "BossIntro",
    "ChronosKillPresentation",
    "HecateKillPresentation",
    "LastKillPresentation",
    "DisplayInfoBanner",
    "ScyllaFinalStandPresentation",
    "SpellChargePresentation",
    "ChronosPhaseTransition",
  }
  local engineCalled = 0
  local noopNext = function() engineCalled = engineCalled + 1 end
  for _, vname in ipairs(visualNames) do
    game:SeatInputBlockCall(noopNext, true, { Name = vname })
    game:SeatMoveBlockCall(noopNext, false, vname)
    game:SeatControlBlockCall(noopNext, { "Attack1", "Use" }, false, vname)
    local okVis, reason = game:SeatBlockGameplay(1, vname)
    assertEq(okVis, false, "SeatBlockGameplay rejected " .. vname)
    assertEq(reason, "visual_presentation_rejected", "explicit reject reason")
  end
  assertEq(engineCalled, 0, "visual names never called engine input block")
  assertEq(game:SeatStockBlocks(1), nil, "H-17 completely empty after visual presentation attempts")

  local ok1 = game:SeatBlockGameplay(1, "PolyphemusGrab", "grab")
  assertTrue(ok1, "grab lock accepted")
  local blk = game:SeatStockBlocks(1)
  assertTrue(blk ~= nil and blk.moveBlocked and blk.attackBlocked and blk.interactBlocked, "H-17 set for grab")
  assertTrue(blk.reasons["stock:PolyphemusGrab"], "reason recorded")
  game:SeatUnblockGameplay(1, "PolyphemusGrab")
  assertEq(game:SeatStockBlocks(1), nil, "H-17 cleared after grab release")

  assertTrue(game:SeatBlockGameplay(1, "HeroDowned", "downed"), "downed lock accepted")
  assertTrue(game:SeatBlockGameplay("all", "MapLoad", "room_barrier"), "room_barrier lock accepted")
  assertTrue(game:SeatBlockGameplay(1, "DeathAreaRestoredEntrance", "xh03_protect"), "xh03_protect lock accepted")
  local blk2 = game:SeatStockBlocks(1)
  assertTrue(blk2.reasons["stock:HeroDowned"] and blk2.reasons["stock:MapLoad"] and blk2.reasons["stock:DeathAreaRestoredEntrance"],
    "all 3 real gameplay lock reasons active in H-17")
  game:SeatUnblockGameplay(1, "HeroDowned")
  game:SeatUnblockGameplay("all", "MapLoad")
  game:SeatUnblockGameplay(1, "DeathAreaRestoredEntrance")
  assertEq(game:SeatStockBlocks(1), nil, "H-17 cleanly empty after unblocking all gameplay locks")
end)

runTest("2b. MP-05 Cutscene consensus driven strictly by explicit subscription, zero authority world-lock hooks", function()
  local sess = Session.new("serve", 4)
  Session.join(sess, "Host")
  Session.join(sess, "Guest")
  local clockVal = 10.0
  local game = setmetatable({
    session = sess,
    roomSyncClock = function() return clockVal end,
    OnlineSeats = function() return { 1, 2 } end,
  }, { __index = CutscenePart.methods })

  local hooks = game:CutsceneHooks()
  assertEq(#hooks, 0, "CutsceneHooks returns empty list (no SetupAI/DoAttack/BossIntro lock)")

  local id0, active0, reason0 = game:StartCutsceneBarrier("BossIntro", 30)
  assertTrue(id0 ~= nil and active0 == false and reason0 == "no_subscribers", "zero subscribers passes instantaneously")

  game:CutsceneSubscribe(2, true)
  local id1, active1 = game:StartCutsceneBarrier("StoryCutscene", 30)
  assertTrue(active1 == true, "active with explicit subscriber seat 2")
  assertEq(game:CutsceneBarrierBlocks(1), false, "unsubscribed seat 1 is NOT blocked")
  assertEq(game:CutsceneBarrierBlocks(2), true, "subscribed seat 2 is watching")

  local cp = CutscenePlay.new()
  local wire = game:CutsceneView(nil)
  CutscenePlay.update(cp, {}, wire, 1, function() error("unsubscribed seat must not report") end, 1)
  assertEq(CutscenePlay.isActive(cp), false, "unsubscribed client did not start cutscene playback")

  local okRep, status = game:CutsceneReport(2, id1, "done", 12.0, "net")
  assertTrue(okRep and status == "all_done", "seat 2 done releases consensus")
  assertEq(game:CutsceneBarrierActive(), false, "consensus inactive after all subscribers done")
end)

-- ============================================================================
-- 3. Unified Continuous Adaptive Jitter Buffer + <=35ms Obstacle Clamp + 250ms Freeze
-- ============================================================================
runTest("3a. Unified continuous adaptive jitter buffer clamp(Ts + 3*sigma_j, Ts, 200ms) with zero LAN/WAN branching", function()
  local view = View.new()
  view.adaptiveBuffer = true
  local ts = 1000 / 30

  assertNear(View.targetBufferMs(view, 0.5, 0), ts, 1e-6, "0.5ms RTT, 0 jitter -> Ts")
  assertNear(View.targetBufferMs(view, 40, 0), ts, 1e-6, "40ms RTT, 0 jitter -> Ts (no artificial WAN jump)")
  assertNear(View.targetBufferMs(view, 180, 0), ts, 1e-6, "180ms RTT, 0 jitter -> Ts")

  assertNear(View.targetBufferMs(view, 60, 5), ts + 15, 0.05, "sigma=5ms -> 48.33ms")
  assertNear(View.targetBufferMs(view, 60, 15), ts + 45, 0.05, "sigma=15ms -> 78.33ms")
  assertNear(View.targetBufferMs(view, 180, 20), ts + 60, 0.05, "sigma=20ms -> 93.33ms")
  assertNear(View.targetBufferMs(view, 180, 40), ts + 120, 0.05, "sigma=40ms -> 153.33ms")

  assertNear(View.targetBufferMs(view, 250, 80), 200.0, 1e-6, "Extreme jitter clamped at 200.0ms")
  assertNear(View.targetBufferMs(view, 500, 500), 200.0, 1e-6, "Huge jitter clamped at 200.0ms")

  local play = Play.new({}, { playerName = "P1", serverAddress = "10.0.0.5", playerPort = 19191 })
  assertNear(play:updateNetworkMetrics(0.4, 0), ts, 1e-6, "Play 0 jitter -> Ts")
  assertNear(play:updateNetworkMetrics(60, 10), ts + 30, 0.05, "Play sigma=10ms -> 63.33ms")
  assertNear(play:updateNetworkMetrics(200, 100), 200.0, 1e-6, "Play extreme clamp 200.0ms")
end)

runTest("3b. <= 35 ms obstacle-clamped extrapolation & > 250 ms stale snapshot puppet freeze", function()
  local blockedAt = function(x, y) return x >= 510 end
  local mockG
  mockG = {
    IsLocationBlocked = function(args) return blockedAt(args.X, args.Y) end,
    IdExists = function() return true end,
    Stop = function() end,
    Teleport = function(args) mockG.lastTp = { x = args.OffsetX, y = args.OffsetY } end,
    SetAngle = function() end,
    SetGoalAngle = function() end,
  }

  local ent = { x = 100, y = 200, a = 0, vx = 400, vy = 0 }
  local ex, ey, ea, frozen = View.sampleExtrapolated(mockG, ent, 0.120, 120)
  assertEq(frozen, false, "not frozen at 120ms")
  assertNear(ex, 100 + 400 * 0.035, 1e-6, "extrapolation clamped to exactly 35ms (14.0u)")
  assertNear(ey, 200, 1e-6, "y unchanged")
  assertEq(ea, 0, "angle preserved")

  local entNearWall = { x = 505, y = 200, a = 0, vx = 400, vy = 0 }
  local wx, wy, _, wFrozen = View.sampleExtrapolated(mockG, entNearWall, 0.035, 35)
  assertEq(wFrozen, false, "not frozen at 35ms")
  assertNear(wx, 505, 1e-6, "blocked target clamped to last safe x=505")
  assertNear(wy, 200, 1e-6, "y safe")

  local fx, fy, _, isFrozen = View.sampleExtrapolated(mockG, ent, 0.035, 251)
  assertEq(isFrozen, true, "frozen past 250ms")
  assertNear(fx, 100, 1e-6, "frozen x does not advance")
  assertNear(fy, 200, 1e-6, "frozen y does not advance")

  local pState = Puppet.new()
  local p = { k = "1:1", c = "unit", n = "Shade", id = 7001, x = 100, y = 200, a = 0 }
  assertEq(Puppet.freezeIfStale(pState, mockG, p, 1260, 1000), true, "puppet frozen at 260ms stale")
  assertEq(p.frozen, true, "p.frozen == true")
  assertEq(pState.puppetsFrozen, 1, "puppetsFrozen counter incremented")
  mockG.lastTp = nil
  Puppet.place(pState, mockG, p, 300, 300, 90, false)
  assertEq(mockG.lastTp, nil, "frozen puppet refuses non-stepped movement")
  assertNear(p.x, 100, 1e-6, "puppet x stays frozen at 100")

  assertEq(Puppet.freezeIfStale(pState, mockG, p, 1270, 1260), false, "puppet unfrozen on fresh snapshot")
  Puppet.place(pState, mockG, p, 150, 210, 45, false)
  assertTrue(mockG.lastTp ~= nil and mockG.lastTp.x == 150 and mockG.lastTp.y == 210, "unfrozen puppet moves")
end)

-- ============================================================================
-- 4. WorldView D137 Full Observable DOFs & Pure Layer-3 Console/Status
-- ============================================================================
runTest("4. WorldView D137 observable DOFs (E-02/03/05, H-06/07/08/11, M-02/03, O-01..04) & clean Console/Status", function()
  local hero1 = {
    ObjectId = 40000,
    Name = "_PlayerUnit",
    Health = 80,
    MaxHealth = 100,
    Mana = 45,
    MaxMana = 60,
    HealthBuffer = 30,
    HitShields = 2,
    LastStands = {
      { Name = "ExtraChance", HealFraction = 0.4, HealAmount = 0, ManaFraction = 0.4, Icon = "ShouldBeStripped" },
    },
    MaxLastStands = 3,
    LastStandsUsed = 1,
    ActiveEffects = { RushWeaponInvulnerable = { stacks = 1, remainingSec = 0.2, modifier = 1 } },
  }
  local hero2 = { ObjectId = 40001, Name = "_PlayerUnit", Health = 0, MaxHealth = 100, IsDead = true }
  local elite = {
    ObjectId = 50001,
    Name = "GuardElite",
    Health = 220,
    MaxHealth = 300,
    HealthBuffer = 150,
    MaxHealthBuffer = 150,
    HitShields = 3,
    GripRemainingSec = 0.35,
    ActiveEffects = {
      AresStatus = { stacks = 2, remainingSec = 3.5, modifier = 1.2, isVulnerability = true, wasBlockedAtApply = false },
    },
  }
  local mockG = {
    _worldTime = 12.5,
    CurrentRun = {
      Hero = hero1,
      CurrentRoom = {
        Name = "F_Combat01",
        Flipped = true,
        Encounter = {
          Name = "GeneratedF",
          Spawns = { { Name = "GuardElite" }, { Name = "WretchAssassin" } },
        },
      },
    },
    ActiveEnemies = { [50001] = elite },
    LootObjects = { [60002] = { Name = "ZeusUpgrade", GodName = "Zeus", LootType = "Boon" } },
    MapState = {
      HealthBufferSources = { ArachneCostume = 20, HephTemp = 10 },
      TemporaryHealthBufferSources = { HephTemp = true },
      OfferedExitDoors = { [60001] = { Name = "DoorExit01", ReadyToUse = true, Room = { Name = "F_Combat02", ChosenRewardType = "Boon" } } },
      ActiveObstacles = {
        [60003] = { Name = "HealthFountainF", OnUsedFunctionName = "UseHealthFountain", HealFraction = 0.4 },
        [60004] = { Name = "LobAmmoPack", AmmoPack = true, OwnerSeat = 1, Vx = 120, Vy = -80, Vz = 200, PhysicsPhase = "ballistic" },
      },
    },
    IdExists = function() return true end,
    GetName = function(a) return "Obj" .. tostring(a.Id) end,
    GetLocation = function(a)
      if a.Id == 50001 then return { X = 400, Y = 300 } end
      return { X = 100, Y = 100 }
    end,
    GetZLocation = function(a) return a.Id == 60004 and 42 or 0 end,
    GetAngle = function() return 90 end,
    GetVelocity = function(a)
      if a.Id == 50001 then return { X = 180, Y = -60, Z = 10 } end
      if a.Id == 60004 then return { X = 120, Y = -80, Z = 200 } end
      return { X = 0, Y = 0, Z = 0 }
    end,
  }
  local sess = Session.new("serve", 2)
  Session.join(sess, "P1")
  Session.join(sess, "P2")
  local mockGame = {
    session = sess,
    SeatHero = function(_, s) return s == 1 and hero1 or hero2 end,
    StockSeat = function() return 1 end,
    ActiveRoom = function() return mockG.CurrentRun.CurrentRoom end,
    location = function() return 100, 200 end,
    InputStatus = function() return "ok" end,
    InputApplied = function() return 7 end,
    RepresentativeSeat = function() return 1 end,
    SaveGuardLine = function() return "saveGuard=ok" end,
  }
  local actors = {
    room = { id = 1, name = "F_Combat01", exitsUnlocked = true, encounter = { completed = false } },
    heroes = {
      { id = 40000, playerId = 1, kind = "_PlayerUnit", x = 100, y = 100, facing = 0, hp = 80, maxHp = 100, alive = true },
      { id = 40001, playerId = 2, kind = "_PlayerUnit", x = 120, y = 100, facing = 0, hp = 0, maxHp = 100, alive = false },
    },
    enemies = {
      { id = 50001, kind = "GuardElite", x = 400, y = 300, facing = 90, hp = 220, maxHp = 300, alive = true },
    },
    npcs = {},
  }

  local snap = WorldView.snapshot(mockGame, mockG, actors, 10, 2, { 0, 0 })
  assertTrue(Messages.validSnap2(snap), "WorldView.snapshot passes Messages.validSnap2")
  assertEq(snap.room.flipped, true, "snap2 room.flipped (M-02)")
  assertEq(snap.room.encounterName, "GeneratedF", "snap2 room.encounterName (M-03)")
  assertEq(#snap.room.encounterSpawns, 2, "snap2 room.encounterSpawns (M-03)")
  assertEq(snap.room.intro, nil, "no visual intro in snap2")
  assertEq(snap.room.bnr, nil, "no visual bnr in snap2")
  assertEq(snap.room.bgm, nil, "no visual bgm in snap2")

  local obs = WorldView.readObservableDofs(mockGame, mockG, actors, 10, 2)
  assertEq(obs.room.flipped, true, "obs M-02 flipped")
  assertEq(obs.room.encounterName, "GeneratedF", "obs M-03 encounterName")
  assertEq(obs.enemies[1].vitals.healthBuffer, 150, "obs E-03 elite yellow armor")
  assertEq(obs.enemies[1].vitals.hitShields, 3, "obs E-03 elite blue hit shields")
  assertEq(obs.enemies[1].kinematics.vx, 180, "obs E-02 vx momentum")
  assertEq(obs.enemies[1].kinematics.vz, 10, "obs E-02 vz momentum")
  assertEq(obs.enemies[1].activeEffects.AresStatus.isVulnerability, true, "obs E-05 activeEffects")
  assertEq(obs.heroes[1].armorAndShields.currentArmor, 30, "obs H-06 hero armor")
  assertEq(obs.heroes[1].armorAndShields.tempSourceFlags.HephTemp, true, "obs H-06 temp armor source")
  assertEq(#obs.heroes[1].lastStands.stack, 1, "obs H-07 LastStands stack")
  assertEq(obs.heroes[1].lastStands.stack[1].Icon, nil, "obs H-07 visual Icon stripped")
  assertEq(obs.heroes[1].lifeState.status, "alive", "obs H-08 hero1 alive")
  assertEq(obs.heroes[2].lifeState.status, "hub_dead", "obs H-08 hero2 hub_dead")
  assertEq(obs.heroes[1].activeEffects.RushWeaponInvulnerable.stacks, 1, "obs H-11 hero activeEffects")
  local foundAmmo = nil
  for _, obj in ipairs(obs.objects) do
    if obj.identity.kind == "ammoPack" then foundAmmo = obj end
  end
  assertTrue(foundAmmo ~= nil, "obs O-01 ammoPack discovered")
  assertEq(foundAmmo.kinematics.vx, 120, "obs O-02 ammo horizontal vx")
  assertEq(foundAmmo.kinematics.vz, 200, "obs O-02 ammo vertical vz")
  assertEq(foundAmmo.kinematics.physicsPhase, "ballistic", "obs O-02 physicsPhase")
  assertEq(foundAmmo.metadata.ownerSeat, 1, "obs O-04 ownerSeat")

  local con = Console.new(sess)
  assertEq(Console.execute(con, "authlean status"), "ERR unknown command", "authlean command removed")
  assertTrue(Console.execute(con, "status"):find("^OK role=serve") ~= nil, "Console status works")
  local submitted
  local inReply = Console.execute(con, "input 1 0.5 -0.25 dash", {
    input = function(seat, sample) submitted = { seat = seat, sample = sample }; return true end,
  })
  assertEq(inReply, "OK input 1", "Console input parses without Actions/Input")
  assertNear(submitted.sample.moveX, 0.5, 1e-6, "parsed moveX")
  assertEq(submitted.sample.channels[1], "dash", "parsed semantic channel")

  modEnv.rom.game = mockG
  local report = StatusPart.methods.BodyReport(mockGame)
  assertTrue(report:find("bodies map=F_Combat01", 1, true) ~= nil, "Status BodyReport works without guest_input")
end)

local elapsed = os.clock() - t0
io.write(("\nD137 Layer-3 Visual Decoupling Suite: %d PASS, %d FAIL in %.4fs\n"):format(passed, failed, elapsed))
if failed > 0 then
  os.exit(1)
end
