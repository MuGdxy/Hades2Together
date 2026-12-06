-- tests/d137_w4/run_w4_authority_tests.lua
-- D137 v0.2.0 Wave-4B1 Authority Live Wiring End-to-End Verification Suite.
-- Zero mock shadow code: drives REAL Server, Adjudicate, Game (input_route, seat_use,
-- menu, down, game, h2t_save, dialogue, auth_sink), SteamTransport, BinWire,
-- D137Closure.StoredGameState, AudioDecouple, and PresExtract over a recording rom.game proxy.
--
-- Run: texlua tests/d137_w4/run_w4_authority_tests.lua

local t0 = os.clock()
local arg0 = (arg and arg[0]) or "tests/d137_w4/run_w4_authority_tests.lua"
local root = arg0:match("^(.*)[/\\]tests[/\\]d137_w4[/\\]run_w4_authority_tests%.lua$") or "."
package.path = root .. "/?.lua;" .. root .. "/?/init.lua;" .. package.path

local passed, failed = 0, 0
local failures = {}

local function eq(actual, expected, label)
  if actual ~= expected then
    error(("%s: expected %s, got %s"):format(label or "eq", tostring(expected), tostring(actual)), 2)
  end
end

local function near(actual, expected, eps, label)
  eps = eps or 1e-4
  if type(actual) ~= "number" or type(expected) ~= "number" or math.abs(actual - expected) > eps then
    error(("%s: expected %s (+/- %s), got %s"):format(label or "near", tostring(expected), tostring(eps), tostring(actual)), 2)
  end
end

local function ok(cond, label)
  if not cond then error(label or "assertion failed", 2) end
end

local function deepEqual(a, b, path)
  path = path or "root"
  if type(a) ~= type(b) then
    return false, ("%s type %s ~= %s"):format(path, type(a), type(b))
  end
  if type(a) ~= "table" then
    if a ~= b then return false, ("%s %s ~= %s"):format(path, tostring(a), tostring(b)) end
    return true
  end
  for k, v in pairs(a) do
    local same, diff = deepEqual(v, b[k], path .. "." .. tostring(k))
    if not same then return false, diff end
  end
  for k in pairs(b) do
    if a[k] == nil then return false, ("%s.%s missing on left"):format(path, tostring(k)) end
  end
  return true
end

local function runTest(name, fn)
  local success, err = xpcall(fn, debug.traceback)
  if success then
    passed = passed + 1
    io.write(("[PASS] %s\n"):format(name))
  else
    failed = failed + 1
    failures[#failures + 1] = { name = name, err = tostring(err) }
    io.write(("[FAIL] %s\n%s\n"):format(name, tostring(err)))
  end
end

-- Build an isolated H2T `import(...)` runtime with a live recording rom.game proxy.
local function makeEnv(cfgOverride)
  local calls = {}
  local callCounts = {}
  local positions = {}
  local angles = {}

  local function record(name, args)
    calls[#calls + 1] = { fn = name, args = args }
    callCounts[name] = (callCounts[name] or 0) + 1
  end

  local rawGame = {
    GameState = {
      Resources = {},
      LifetimeResourcesGained = {},
      LifetimeResourcesSpent = {},
      SpeechRecord = {},
      TextLinesRecord = {},
      UseRecord = {},
      RoomsEntered = {},
      WorldUpgrades = {},
      WorldUpgradesAdded = {},
    },
    CurrentRun = {
      Hero = {
        ObjectId = 40000,
        Name = "_PlayerUnit",
        Health = 100,
        MaxHealth = 100,
        HealthBuffer = 0,
        PrimaryWeaponName = "WeaponDagger",
        Traits = {},
        TraitDictionary = {},
        InvulnerableFlags = {},
        UntargetableFlags = {},
        PhasingFlags = {},
        ActiveEffects = {},
      },
      CurrentRoom = {
        Name = "F_Combat01",
        Flipped = true,
        ExitsUnlocked = false,
        Encounter = {
          Name = "GeneratedF",
          Completed = false,
          Spawns = { { Name = "Guard" }, { Name = "Brawler" } },
        },
        ChallengeEncounter = { Name = "TimeChallengeF" },
        SpeechRecord = {},
      },
      SpeechRecord = {},
      TextLinesRecord = {},
      BossHealthBarRecord = {},
      RoomHistory = {},
    },
    ActiveEnemies = {},
    LootObjects = {},
    MapState = {
      ActiveObstacles = {},
      OfferedExitDoors = {},
      RoomRequiredObjects = {},
    },
    SessionMapState = {
      DeferredObstacleInitializationFinished = true,
      PlayerControlBlocks = {},
      PlayerMoveBlocks = {},
      InputBlocks = {},
    },
    SessionState = { MapLoads = 1 },
    NextSeeds = { [1] = 123456 },
    RoomData = {
      F_Combat01 = { Name = "F_Combat01", RoomSetName = "F" },
      F_Combat02 = { Name = "F_Combat02", RoomSetName = "F" },
    },
    HubRoomData = {
      Hub_Main = { Name = "Hub_Main" },
      Hub_PreRun = { Name = "Hub_PreRun" },
    },
    ActiveScreens = {},
    FrameState = {},
  }

  positions[40000] = { X = 100, Y = 200 }
  angles[40000] = 0

  function rawGame.GetLocation(args)
    local p = args and positions[args.Id]
    if p then return { X = p.X, Y = p.Y } end
    return nil
  end
  function rawGame.GetAngle(args)
    return (args and angles[args.Id]) or 0
  end
  function rawGame.GetName(args)
    if args and args.Id == 40000 then return "_PlayerUnit" end
    if args and rawGame.ActiveEnemies[args.Id] then return rawGame.ActiveEnemies[args.Id].Name end
    return "Unit"
  end
  function rawGame.IsAlive(args)
    if args and args.Id == 40000 then return rawGame.CurrentRun.Hero.IsDead ~= true end
    local e = args and rawGame.ActiveEnemies[args.Id]
    if e then return e.IsDead ~= true and (e.Health or 0) > 0 end
    return true
  end
  function rawGame.IdExists(args)
    if not args or not args.Id then return false end
    return positions[args.Id] ~= nil or rawGame.ActiveEnemies[args.Id] ~= nil
      or rawGame.MapState.ActiveObstacles[args.Id] ~= nil
      or rawGame.MapState.OfferedExitDoors[args.Id] ~= nil
  end
  function rawGame.IsUseable(args) return true end
  function rawGame.AreScreensActive() return false end
  function rawGame.GetIds(args)
    if args and args.Name == "EnemyTeam" then
      local ids = {}
      for id, u in pairs(rawGame.ActiveEnemies) do
        if u.OnUsedFunctionName ~= "UseNPC" then ids[#ids + 1] = id end
      end
      table.sort(ids)
      return ids
    end
    return {}
  end
  function rawGame.Teleport(args)
    record("Teleport", args)
    if args and args.Id and type(args.OffsetX) == "number" and type(args.OffsetY) == "number" then
      positions[args.Id] = { X = args.OffsetX, Y = args.OffsetY }
    end
  end
  function rawGame.SetAngle(args)
    record("SetAngle", args)
    if args and args.Id and type(args.Angle) == "number" then
      angles[args.Id] = args.Angle
    end
  end
  function rawGame.SetGoalAngle(args)
    record("SetGoalAngle", args)
    if args and args.Id and type(args.Angle) == "number" then
      angles[args.Id] = args.Angle
    end
  end
  function rawGame.FireWeaponFromUnit(args)
    record("FireWeaponFromUnit", args)
    return 77001
  end
  function rawGame.Damage(victim, triggerArgs)
    record("Damage", { victim = victim, args = triggerArgs })
    if type(victim) == "table" and type(triggerArgs) == "table" then
      local amt = tonumber(triggerArgs.DamageAmount) or 0
      victim.Health = math.max(0, (tonumber(victim.Health) or 0) - amt)
      if victim.Health <= 0 then victim.IsDead = true end
    end
  end
  function rawGame.DamageHero(victim, triggerArgs)
    record("DamageHero", { victim = victim, args = triggerArgs })
    if type(victim) == "table" and type(triggerArgs) == "table" then
      local amt = tonumber(triggerArgs.DamageAmount) or 0
      victim.Health = math.max(0, (tonumber(victim.Health) or 0) - amt)
      if victim.Health <= 0 then victim.IsDead = true end
    end
  end
  function rawGame.ExpireProjectiles(args)
    record("ExpireProjectiles", args)
  end
  function rawGame.SetVulnerable(args)
    record("SetVulnerable", args)
  end
  function rawGame.SetInvulnerable(args)
    record("SetInvulnerable", args)
  end
  function rawGame.ClearEffect(args)
    record("ClearEffect", args)
  end
  function rawGame.UseableOn(args)
    record("UseableOn", args)
  end
  function rawGame.UseableOff(args)
    record("UseableOff", args)
  end
  function rawGame.SetUnitProperty(args)
    record("SetUnitProperty", args)
  end
  function rawGame.GiveGift(target, resource, amount)
    record("GiveGift", { target = target, resource = resource, amount = amount })
  end
  function rawGame.AttemptReroll(run, target)
    record("AttemptReroll", { run = run, target = target })
  end
  function rawGame.thread(fn, ...)
    fn(...)
  end
  function rawGame.resume() end
  function rawGame.CallFunctionName(name, ...)
    record("CallFunctionName", { name = name })
    if type(rawGame[name]) == "function" then
      return rawGame[name](...)
    end
  end
  function rawGame.RecordUse(id, name)
    rawGame.GameState.UseRecord[name or id] = (rawGame.GameState.UseRecord[name or id] or 0) + 1
  end
  function rawGame.RunEventsGeneric() end
  function rawGame.IsGameStateEligible() return true end

  local cfg = {
    role = "serve",
    maxPlayers = 4,
    authorityPresentation = false,
  }
  for k, v in pairs(cfgOverride or {}) do cfg[k] = v end

  local guestActors = {}
  local env = setmetatable({
    _PLUGIN = { plugins_mod_folder_path = root .. "/src" },
    config = cfg,
    rom = {
      log = { info = function() end, warning = function() end, error = error },
      game = rawGame,
      data = {
        h2t_guest_capacity = function() return 4 end,
        h2t_guest_owner = function() return { status = "ok" } end,
        h2t_guest_actor = function(seat) return guestActors[seat] end,
      },
    },
  }, { __index = _G })
  env._G = env

  local mods = {}
  function env.import(path)
    if not mods[path] then
      mods[path] = assert(loadfile(root .. "/src/" .. path, "t", env))()
    end
    return mods[path]
  end

  local function registerGuestHero(game, seat, heroObj, x, y)
    positions[heroObj.ObjectId] = { X = x, Y = y }
    angles[heroObj.ObjectId] = 0
    guestActors[seat] = { id = heroObj.ObjectId, load = 1, actor = heroObj }
    game.guestInputs = game.guestInputs or {}
    game.guestInputs[seat] = {
      seatId = seat,
      id = heroObj.ObjectId,
      actor = heroObj,
      hero = rawGame.CurrentRun.Hero,
      room = rawGame.CurrentRun.CurrentRoom,
      load = 1,
      slot = game.session.slots[seat],
      session = game.session,
      publication = 1,
      ready = true,
    }
  end

  return {
    env = env,
    g = rawGame,
    cfg = cfg,
    calls = calls,
    callCounts = callCounts,
    positions = positions,
    angles = angles,
    registerGuestHero = registerGuestHero,
  }
end

-- In-memory Steam P2P pipe connecting client <-> server streams over real SteamTransport.
local HOST_STEAM_ID64 = "76561198000000001"
local function makeSteamPipe()
  local nextConn = 100
  local toServer, toClient = {}, {}
  local sentToClientLog = {}
  local serverEvents = {}
  local closedConns = {}

  local serverApi = {
    available = function() return true end,
    init_relay = function() return true end,
    listen_p2p = function() return 1 end,
    close_listen_socket = function() end,
    accept_connection = function() return 1 end,
    poll_connections = function()
      local out = serverEvents
      serverEvents = {}
      return out
    end,
    configure_lanes = function() return 1 end,
    send_lane = function(conn, bytes, lane, unreliable)
      sentToClientLog[#sentToClientLog + 1] = {
        conn = conn,
        bytes = bytes,
        len = #bytes,
        lane = lane,
        unreliable = unreliable == true,
      }
      toClient[conn] = toClient[conn] or {}
      toClient[conn][#toClient[conn] + 1] = { payload = bytes, lane = lane, unreliable = unreliable == true }
      return 1 -- k_EResultOK
    end,
    recv_messages = function(conn, maxN)
      local q = toServer[conn]
      if not q or #q == 0 then return {} end
      local out = {}
      local n = math.min(#q, maxN or 64)
      for i = 1, n do out[i] = table.remove(q, 1) end
      return out
    end,
    close_connection = function(conn) closedConns[conn] = true end,
    connection_info = function(conn)
      return { ok = true, state = closedConns[conn] and 4 or 3, cbPendingReliable = 0 }
    end,
    pending_reliable = function() return 0 end,
  }

  local function connectClient(steamId, SteamTransport, clock)
    nextConn = nextConn + 1
    local conn = nextConn
    toServer[conn] = {}
    toClient[conn] = {}
    local remoteId = steamId or ("7656119800000" .. tostring(conn))
    serverEvents[#serverEvents + 1] = { conn = conn, state = 1, listenSocket = 1, remoteSteamId64 = remoteId }
    serverEvents[#serverEvents + 1] = { conn = conn, state = 3, listenSocket = 1, remoteSteamId64 = remoteId }
    local clientApi = {
      available = function() return true end,
      init_relay = function() return true end,
      connect_p2p = function() return conn end,
      configure_lanes = function() return 1 end,
      poll_connections = function()
        return { { conn = conn, state = closedConns[conn] and 4 or 3 } }
      end,
      send_lane = function(_, bytes, lane, unreliable)
        toServer[conn][#toServer[conn] + 1] = { payload = bytes, lane = lane, unreliable = unreliable == true }
        return 1
      end,
      recv_messages = function(_, maxN)
        local q = toClient[conn]
        if not q or #q == 0 then return {} end
        local out = {}
        local n = math.min(#q, maxN or 64)
        for i = 1, n do out[i] = table.remove(q, 1) end
        return out
      end,
      close_connection = function()
        closedConns[conn] = true
        serverEvents[#serverEvents + 1] = { conn = conn, state = 4, listenSocket = 1, endDebug = "client_closed" }
      end,
      connection_info = function()
        return { ok = true, state = closedConns[conn] and 4 or 3, cbPendingReliable = 0 }
      end,
      pending_reliable = function() return 0 end,
    }
    local stream = assert(SteamTransport.connect(clientApi, HOST_STEAM_ID64, 0, clock))
    stream.connectBy = nil
    stream.connected = true
    return conn, stream
  end

  return {
    serverApi = serverApi,
    connectClient = connectClient,
    sentToClientLog = sentToClientLog,
    toClient = toClient,
    toServer = toServer,
    closedConns = closedConns,
  }
end

local function makeFramed(bytes)
  local n = #bytes
  local b1 = math.floor(n / 16777216) % 256
  local b2 = math.floor(n / 65536) % 256
  local b3 = math.floor(n / 256) % 256
  local b4 = n % 256
  return string.char(b1, b2, b3, b4) .. bytes
end

-- ============================================================================
-- Test 1: Opus `route_noop` Counterexample Closed (Real Teleport/SetAngle/Fire + CLI input)
-- ============================================================================
runTest("1. Opus route_noop closed: Server E_POSE/E_ATK_FIRE + CLI menu.lua input drive real rom.game Teleport/SetAngle/FireWeaponFromUnit", function()
  local fx = makeEnv()
  local Session = fx.env.import("protocol/session.lua")
  local Game = fx.env.import("hack/game.lua")
  local Server = fx.env.import("authority/server.lua")
  local Messages = fx.env.import("protocol/messages.lua")
  local BinWire = fx.env.import("protocol/bin_wire.lua")
  local NetBudget = fx.env.import("protocol/net_budget.lua")
  local SteamTransport = fx.env.import("net/steam_transport.lua")
  local Menu = fx.env.import("hack/menu.lua")

  local session = Session.new("serve", 4)
  local game = Game.new(session)
  game.map = "F_Combat01"
  game.roomLoad = {
    room = fx.g.CurrentRun.CurrentRoom,
    name = "F_Combat01",
    generation = 1,
    mapState = fx.g.SessionMapState,
    run = fx.g.CurrentRun,
    encounters = {},
    encounterSerial = 0,
    id = 1,
  }
  local enemy = { ObjectId = 501, Name = "Guard", Health = 200, MaxHealth = 200, IsDead = false }
  fx.g.ActiveEnemies[501] = enemy
  fx.positions[501] = { X = 180, Y = 200 }

  local now = 10.0
  local clock = function() return now end
  local pipe = makeSteamPipe()
  local server = assert(Server.liveSteam(pipe.serverApi, 0, game, clock))
  eq(game.adjudicate, server.adjudicate, "game.adjudicate shared with server.adjudicate immediately")

  -- Connect Seat 1 ("Host") and Seat 2 ("Guest")
  local _, s1 = pipe.connectClient("76561198000000101", SteamTransport, clock)
  s1:send("hello", Messages.hello("Host", nil, 2, nil, BinWire.VERSION))
  s1:flush()

  local _, s2 = pipe.connectClient("76561198000000102", SteamTransport, clock)
  s2:send("hello", Messages.hello("Guest", nil, 2, nil, BinWire.VERSION))
  s2:flush()

  server:poll()
  local guestHero = {
    ObjectId = 1000002,
    Name = "_PlayerUnit",
    Health = 100,
    MaxHealth = 100,
    PrimaryWeaponName = "WeaponDagger",
    Traits = { { Name = "DaggerFinalHitTrait" } },
    TraitDictionary = { DaggerFinalHitTrait = true },
    InvulnerableFlags = {},
    UntargetableFlags = {},
    PhasingFlags = {},
  }
  fx.registerGuestHero(game, 2, guestHero, 120, 200)

  -- Step once so room & enemy history are recorded at tick 1
  server:step()
  local w2 = s2:drain()
  ok(#w2 >= 1 and w2[1].kind == "welcome" and w2[1].msg.playerId == 2, "seat 2 received welcome")
  eq(w2[1].msg.generation, 1, "welcome carries generation=1")

  -- Seat 2 sends real E_POSE moving (120,200) -> (129,200) + E_ATK_FIRE WeaponDagger + E_HIT on enemy 501
  local env2 = Messages.env(2, 1, 1, 0, 1, now)
  s2:send("E_POSE", Messages.ePose(env2, {
    x = 129, y = 200, z = 0, vx = 540, vy = 0, vz = 0, aimAngle = 15, mode = "walk", ackSnapTick = 1,
  }), { lane = NetBudget.LANE_SNAPSHOT })
  s2:send("E_ATK_FIRE", Messages.eAtkFire(env2, {
    actionId = 1, weaponName = "WeaponDagger", origin = { x = 129, y = 200, z = 0 }, aimAngle = 15,
  }), { lane = NetBudget.LANE_EVENT })
  s2:send("E_HIT", Messages.eHit(env2, {
    attackId = 1, hitSeq = 1, targetKey = 501, targetPos = { x = 180, y = 200 },
    weaponName = "WeaponDagger", sourceProjectile = "ProjectileDaggerSliceLeft",
  }), { lane = NetBudget.LANE_EVENT })
  s2:flush()

  now = now + NetBudget.SIM_DT
  server:step()

  ok((fx.callCounts.Teleport or 0) >= 1, "real rom.game.Teleport called (>0)")
  ok((fx.callCounts.SetAngle or 0) >= 1, "real rom.game.SetAngle called (>0)")
  ok((fx.callCounts.SetGoalAngle or 0) >= 1, "real rom.game.SetGoalAngle called (>0)")
  ok((fx.callCounts.FireWeaponFromUnit or 0) >= 1, "real rom.game.FireWeaponFromUnit called (>0)")
  near(fx.positions[1000002].X, 129, 1e-4, "guest hero real X moved to 129")
  near(fx.positions[1000002].Y, 200, 1e-4, "guest hero real Y at 200")
  near(fx.angles[1000002], 15, 1e-4, "guest hero real angle synced to 15")
  eq(enemy.Health, 160, "enemy real HP dropped 200 - 40 = 160 via Damage()")

  -- CLI `menu.lua input <seat> <moveX> <moveY>` starts from real hero pose (129, 200)
  -- and moves by speed * dt = 540 * (1/60) = 9 units (NOT setting x = 1!).
  local tpBefore = fx.callCounts.Teleport or 0
  local fireBefore = fx.callCounts.FireWeaponFromUnit or 0
  local handlers = Menu.handlers(game, 5)
  local okCli, errCli = handlers.input(2, { moveX = 1, moveY = 0, channels = { "attack" } })
  ok(okCli == true, "CLI input accepted: " .. tostring(errCli))
  ok((fx.callCounts.Teleport or 0) > tpBefore, "CLI input called real Teleport")
  ok((fx.callCounts.FireWeaponFromUnit or 0) > fireBefore, "CLI input attack token called real FireWeaponFromUnit")
  near(fx.positions[1000002].X, 129 + NetBudget.HERO_BASE_SPEED * NetBudget.SIM_DT, 1e-3,
    "CLI input predicted world step from current hero X (129 + 9 = 138, NOT 1!)")
  near(fx.positions[1000002].Y, 200, 1e-3, "CLI input preserved Y=200")
end)

-- ============================================================================
-- Test 2: Dual Non-Default Weapon Seats Real HP Deduction + Remote Native DamageHero Shielding + Handover
-- ============================================================================
runTest("2. Dual-seat weapon damage (20 vs 40) + remote DamageHero suppression + non-piercing E_HURT + >250ms silence handover", function()
  local fx = makeEnv()
  local Session = fx.env.import("protocol/session.lua")
  local Game = fx.env.import("hack/game.lua")
  local Down = fx.env.import("hack/down.lua")
  local Server = fx.env.import("authority/server.lua")
  local Messages = fx.env.import("protocol/messages.lua")
  local BinWire = fx.env.import("protocol/bin_wire.lua")
  local NetBudget = fx.env.import("protocol/net_budget.lua")
  local SteamTransport = fx.env.import("net/steam_transport.lua")

  local session = Session.new("serve", 4)
  local game = Game.new(session)
  game.map = "F_Combat01"
  game.roomLoad = {
    room = fx.g.CurrentRun.CurrentRoom,
    name = "F_Combat01",
    generation = 1,
    mapState = fx.g.SessionMapState,
    run = fx.g.CurrentRun,
    encounters = {},
    encounterSerial = 0,
    id = 1,
  }

  local enemy = { ObjectId = 601, Name = "Brawler", Health = 200, MaxHealth = 200, IsDead = false }
  fx.g.ActiveEnemies[601] = enemy
  fx.positions[601] = { X = 250, Y = 200 }

  -- Seat 1: WeaponDagger NO hammer (base 15)
  fx.g.CurrentRun.Hero.Health = 100
  fx.g.CurrentRun.Hero.MaxHealth = 100
  fx.g.CurrentRun.Hero.Traits = {}
  fx.g.CurrentRun.Hero.TraitDictionary = {}
  fx.positions[40000] = { X = 200, Y = 200 }

  -- Seat 2: WeaponDagger WITH DaggerFinalHitTrait hammer (base 15 + 20 = 35)
  local guestHero = {
    ObjectId = 1000002,
    Name = "_PlayerUnit",
    Health = 100,
    MaxHealth = 100,
    Traits = { { Name = "DaggerFinalHitTrait" } },
    TraitDictionary = { DaggerFinalHitTrait = true },
    InvulnerableFlags = {},
    UntargetableFlags = {},
    PhasingFlags = {},
  }

  local now = 20.0
  local clock = function() return now end
  local pipe = makeSteamPipe()
  local server = assert(Server.liveSteam(pipe.serverApi, 0, game, clock))
  eq(game.adjudicate, server.adjudicate, "shared game.adjudicate == server.adjudicate")

  local _, s1 = pipe.connectClient("76561198000000201", SteamTransport, clock)
  s1:send("hello", Messages.hello("P1", nil, 2, nil, BinWire.VERSION)); s1:flush()

  local _, s2 = pipe.connectClient("76561198000000202", SteamTransport, clock)
  s2:send("hello", Messages.hello("P2", nil, 2, nil, BinWire.VERSION)); s2:flush()

  server:poll()
  fx.registerGuestHero(game, 2, guestHero, 220, 200)

  -- Capture Damage triggerArgs to check full provenance
  local damageLogs = {}
  local baseDamage = fx.g.Damage
  fx.g.Damage = function(victim, tArgs)
    damageLogs[#damageLogs + 1] = { victim = victim, args = tArgs }
    return baseDamage(victim, tArgs)
  end

  -- Tick 1: record enemy snapshot
  server:step()
  s1:drain(); s2:drain()

  -- Both seats fire WeaponDagger with identical actionId=1 & seatGen=1, then hit enemy 601
  local e1 = Messages.env(1, 1, 1, 0, 1, now)
  local e2 = Messages.env(2, 1, 1, 0, 1, now)
  s1:send("E_ATK_FIRE", Messages.eAtkFire(e1, {
    actionId = 1, weaponName = "WeaponDagger", origin = { x = 200, y = 200, z = 0 }, aimAngle = 0,
  }), { lane = NetBudget.LANE_EVENT })
  s2:send("E_ATK_FIRE", Messages.eAtkFire(e2, {
    actionId = 1, weaponName = "WeaponDagger", origin = { x = 220, y = 200, z = 0 }, aimAngle = 0,
  }), { lane = NetBudget.LANE_EVENT })
  s1:send("E_HIT", Messages.eHit(e1, {
    attackId = 1, hitSeq = 1, targetKey = 601, targetPos = { x = 250, y = 200 },
    weaponName = "WeaponDagger", sourceProjectile = "ProjectileDaggerSliceLeft",
    projectileVolley = 1, distanceSquared = 2500,
  }), { lane = NetBudget.LANE_EVENT })
  s2:send("E_HIT", Messages.eHit(e2, {
    attackId = 1, hitSeq = 1, targetKey = 601, targetPos = { x = 250, y = 200 },
    weaponName = "WeaponDagger", sourceProjectile = "ProjectileDaggerSliceLeft",
    projectileVolley = 2, distanceSquared = 900,
  }), { lane = NetBudget.LANE_EVENT })
  s1:flush(); s2:flush()

  now = now + NetBudget.SIM_DT
  server:step()

  -- Enemy started at 200; Seat 1 dealt 20 and Seat 2 dealt 40 -> 140!
  eq(enemy.Health, 140, "enemy HP strictly reduced by 20 (seat 1) + 40 (seat 2) = 60")
  eq(#damageLogs, 2, "Damage invoked twice (once per seat)")
  eq(damageLogs[1].args.DamageAmount, 20, "seat 1 effective damage = 20")
  eq(damageLogs[1].args.SourceProjectile, "ProjectileDaggerSliceLeft", "seat 1 SourceProjectile forwarded")
  eq(damageLogs[1].args.ProjectileVolley, 1, "seat 1 ProjectileVolley forwarded")
  eq(damageLogs[1].args.DistanceSquared, 2500, "seat 1 DistanceSquared forwarded")
  ok(type(damageLogs[1].args.LifetimeFraction) == "number", "seat 1 LifetimeFraction forwarded")
  eq(damageLogs[2].args.DamageAmount, 40, "seat 2 hammer effective damage = 40")

  -- Native DamageHero on remote Seat 2 MUST be suppressed via shared game.adjudicate!
  local nativeHitCount = 0
  Down.damage(game, fx.g, function(v, a)
    nativeHitCount = nativeHitCount + 1
    fx.g.DamageHero(v, a)
  end, guestHero, { DamageAmount = 25 })
  eq(nativeHitCount, 0, "native DamageHero suppressed on remote seat 2 via shared game.adjudicate")
  eq(guestHero.Health, 100, "guestHero HP untouched by suppressed native hit")

  -- Inject a hostile non-piercing projectile into actors.projectiles and step Server so
  -- Server's main loop calls adj:registerProjectileOrTrap automatically.
  local activeHostileProjs = {
    { projKey = 9901, sourceKey = 601, weaponName = "EnemyBolt", damage = 18, x = 220, y = 200, nonPiercing = true },
  }
  local baseReadActors = server.readActors
  server.readActors = function()
    local a = baseReadActors()
    a.projectiles = activeHostileProjs
    return a
  end

  now = now + NetBudget.SIM_DT
  server:step()
  ok(server.adjudicate.projTrapTombstones[9901] ~= nil, "server main loop registered hostile projectile 9901")

  -- Seat 2 reports legal E_HURT from projectile 9901 first -> deducts HP ONCE & calls ExpireProjectiles!
  local srcSeq = server.adjudicate.projTrapTombstones[9901].sourceActionSeq
  local hurtTick = server.tick
  s2:send("E_HURT", Messages.eHurt(Messages.env(2, 1, 1, 0, hurtTick, now), {
    hurtId = 1, producer = "client", sourceKey = 601, sourceActionSeq = srcSeq,
    projKey = 9901, subHitIdx = 0, weaponName = "EnemyBolt", heroPos = { x = 220, y = 200 },
  }), { lane = NetBudget.LANE_EVENT })
  -- Seat 1 sends a fresh E_POSE so it is healthy/online before the silence handover test below.
  s1:send("E_POSE", Messages.ePose(Messages.env(1, 1, 1, 0, hurtTick, now), {
    x = 200, y = 200, z = 0, vx = 0, vy = 0, vz = 0, aimAngle = 0, mode = "idle", ackSnapTick = hurtTick,
  }), { lane = NetBudget.LANE_SNAPSHOT })
  s2:flush(); s1:flush()

  now = now + NetBudget.SIM_DT
  server:step()

  eq(guestHero.Health, 82, "seat 2 real HP deducted ONCE via E_HURT (100 - 18 = 82)")
  eq(fx.callCounts.ExpireProjectiles or 0, 1, "ExpireProjectiles called once on first legal E_HURT")

  -- Seat 1 ALSO tries to report E_HURT on the same non-piercing projectile (within tombstone grace) -> must be rejected!
  s1:send("E_HURT", Messages.eHurt(Messages.env(1, 1, 1, 0, hurtTick, now), {
    hurtId = 1, producer = "client", sourceKey = 601, sourceActionSeq = srcSeq,
    projKey = 9901, subHitIdx = 0, weaponName = "EnemyBolt", heroPos = { x = 200, y = 200 },
  }), { lane = NetBudget.LANE_EVENT })
  s1:flush()
  now = now + NetBudget.SIM_DT
  server:step()

  eq(fx.g.CurrentRun.Hero.Health, 100, "seat 1 unaffected: non-piercing projectile already consumed by seat 2")
  eq(fx.callCounts.ExpireProjectiles or 0, 1, "ExpireProjectiles NOT called a second time on rejected race")
  ok(server.adjudicate:getSeat(1).authPredictorTakeover ~= true, "seat 1 is still client-driven before silence")

  -- Silence handover test (>250ms = >15 ticks silence on Seat 1):
  -- Seat 2 keeps sending E_POSE, Seat 1 is silent for 18 ticks while an enemy projectile overlaps Seat 1 at (200, 200).
  activeHostileProjs = {
    { projKey = 9902, sourceKey = 601, weaponName = "EnemyOrb", damage = 22, x = 200, y = 200, radius = 60, nonPiercing = true },
  }
  for stepIdx = 1, 18 do
    now = now + NetBudget.SIM_DT
    -- Seat 2 stays active with heartbeats/E_POSE
    s2:send("E_POSE", Messages.ePose(Messages.env(2, 1, 1, 0, server.tick, now), {
      x = 220, y = 200, z = 0, vx = 0, vy = 0, vz = 0, aimAngle = 0, mode = "idle", ackSnapTick = server.tick,
    }), { lane = NetBudget.LANE_SNAPSHOT })
    s2:flush()
    server:step()
  end
  ok(server.adjudicate:getSeat(1).authPredictorTakeover == true, "silent seat 1 taken over by P_p^auth after >250ms")
  eq(fx.g.CurrentRun.Hero.Health, 78, "P_p^auth autonomously applied real hero damage (100 - 22 = 78)")
end)

-- ============================================================================
-- Test 3: Real Lane 1 ACKed-Baseline (<= 1150 B), Packet Loss Survival, snap_resync_req & Consistent RoomMeta
-- ============================================================================
runTest("3. Real Lane 1 TAG_LANE1 <= 1150 B (zero allowOversize), packet-drop survival, snap_resync_req, and consistent RoomMeta", function()
  local fx = makeEnv()
  local Session = fx.env.import("protocol/session.lua")
  local Game = fx.env.import("hack/game.lua")
  local Server = fx.env.import("authority/server.lua")
  local Messages = fx.env.import("protocol/messages.lua")
  local BinWire = fx.env.import("protocol/bin_wire.lua")
  local NetBudget = fx.env.import("protocol/net_budget.lua")
  local SteamTransport = fx.env.import("net/steam_transport.lua")

  local session = Session.new("serve", 4)
  local game = Game.new(session)
  game.map = "F_Combat01"
  game.roomLoad = {
    room = fx.g.CurrentRun.CurrentRoom,
    name = "F_Combat01",
    generation = 1,
    mapState = fx.g.SessionMapState,
    run = fx.g.CurrentRun,
    encounters = {},
    encounterSerial = 0,
    id = 1,
  }
  -- Spawn 80 enemies to stress the 1150 B Lane 1 MTU budget!
  for i = 1, 80 do
    local id = 2000 + i
    fx.g.ActiveEnemies[id] = { ObjectId = id, Name = "Guard", Health = 100, MaxHealth = 100, IsDead = false }
    fx.positions[id] = { X = 100 + i * 15, Y = 200 + (i % 5) * 20 }
  end

  local now = 5.0
  local clock = function() return now end
  local pipe = makeSteamPipe()
  local server = assert(Server.liveSteam(pipe.serverApi, 0, game, clock))

  local conn1, s1 = pipe.connectClient("76561198000000301", SteamTransport, clock)
  s1:send("hello", Messages.hello("Runner", nil, 2, nil, BinWire.VERSION)); s1:flush()

  -- Tick 1: first frame -> welcome + standalone Lane 0 `room` + Lane 0 `snap2_sync` keyframe
  server:step()
  local tick1Items = s1:drain()
  local sawWelcome, sawRoom, sawSnap2 = false, false, false
  for _, item in ipairs(tick1Items) do
    if item.kind == "welcome" then sawWelcome = true end
    if item.kind == "room" then
      sawRoom = true
      eq(item.msg.name, "F_Combat01", "Lane 0 room name")
      eq(item.msg.flipped, true, "Lane 0 room flipped=true")
      eq(item.msg.encounterName, "GeneratedF", "Lane 0 room encounterName")
    end
    if item.kind == "snap2" then sawSnap2 = true end
  end
  ok(sawWelcome and sawRoom and sawSnap2, "tick 1 delivered welcome + Lane 0 room + Lane 0 snap2_sync")

  -- Tick 2 (steady state, 80 enemies moving): MUST send TAG_LANE1 on Lane 1 with total wire len <= 1150 B!
  local logStart = #pipe.sentToClientLog
  fx.positions[2001].X = fx.positions[2001].X + 10
  now = now + NetBudget.SNAP_DT
  server:step()

  local lane1FramesTick2 = 0
  for i = logStart + 1, #pipe.sentToClientLog do
    local pkt = pipe.sentToClientLog[i]
    if pkt.lane == NetBudget.LANE_SNAPSHOT then
      lane1FramesTick2 = lane1FramesTick2 + 1
      ok(pkt.len <= NetBudget.LANE1_MAX_PACKET_BYTES,
        ("Lane 1 wire frame must be <= 1150 B (got %d)"):format(pkt.len))
      eq(pkt.bytes:byte(5), BinWire.TAG_LANE1, "Lane 1 payload starts with TAG_LANE1 (0x05)")
      eq(pkt.unreliable, true, "Lane 1 sent unreliable=true")
    end
  end
  eq(lane1FramesTick2, 1, "tick 2 sent exactly 1 TAG_LANE1 packet on Lane 1")

  -- SIMULATE LOSS OF TICK 2: discard all packets currently in toClient[conn1]!
  pipe.toClient[conn1] = {}

  -- Tick 3: server has NOT received ACK for tick 2 -> emits decodable TAG_LANE1 packet; client stays connected!
  fx.positions[2001].X = fx.positions[2001].X + 10
  now = now + NetBudget.SNAP_DT
  server:step()
  local tick3Items = s1:drain()
  eq(s1.closed, nil, "client connection MUST survive lost Lane 1 frame (Opus F-1 / Astra #1)")
  local gotL1Tick3 = nil
  for _, item in ipairs(tick3Items) do
    if item.kind == "lane1_snap" or (item.kind == "snap2" and item.msg and item.msg._lane1 == true) then
      gotL1Tick3 = item.msg
    end
  end
  ok(gotL1Tick3 ~= nil and gotL1Tick3.tick == 3, "client decoded Lane 1 tick 3 after dropping tick 2")

  -- Client ACKs tick 3 via E_POSE.ackSnapTick = 3
  s1:send("E_POSE", Messages.ePose(Messages.env(1, 1, 1, 0, 3, now), {
    x = 100, y = 200, z = 0, vx = 0, vy = 0, vz = 0, aimAngle = 0, mode = "idle", ackSnapTick = 3,
  }), { lane = NetBudget.LANE_SNAPSHOT })
  s1:flush()

  -- Tick 4 (ACKed baseline = 3) -> DROP TICK 4!
  fx.positions[2002].X = fx.positions[2002].X + 12
  now = now + NetBudget.SNAP_DT
  server:step()
  pipe.toClient[conn1] = {}

  -- Tick 5: STILL anchored on ACKed baseline tick 3 -> decodes cleanly as delta with baselineTick == 3!
  fx.positions[2002].X = fx.positions[2002].X + 12
  now = now + NetBudget.SNAP_DT
  server:step()
  local tick5Items = s1:drain()
  eq(s1.closed, nil, "connection survives dropped delta tick 4")
  local gotL1Tick5 = nil
  for _, item in ipairs(tick5Items) do
    if item.kind == "lane1_snap" or (item.kind == "snap2" and item.msg and item.msg._lane1 == true) then
      gotL1Tick5 = item.msg
    end
  end
  local baseTick5 = gotL1Tick5 and (gotL1Tick5.baselineTick or (gotL1Tick5._lane1Meta and gotL1Tick5._lane1Meta.baselineTick))
  ok(gotL1Tick5 ~= nil and gotL1Tick5.tick == 5 and baseTick5 == 3,
    "tick 5 decoded cleanly against ACKed baseline tick 3")

  -- Client sends `snap_resync_req` -> next tick MUST deliver a Lane 0 `snap2_sync` keyframe!
  s1:send("snap_resync_req", { t = "snap_resync_req" }, { lane = NetBudget.LANE_EVENT })
  s1:flush()
  now = now + NetBudget.SNAP_DT
  server:step()
  local resyncItems = s1:drain()
  local gotResyncKf = false
  for _, item in ipairs(resyncItems) do
    if item.kind == "snap2" then gotResyncKf = true end
  end
  ok(gotResyncKf, "snap_resync_req triggers Lane 0 snap2_sync keyframe on next tick")

  -- RoomMeta source consistency check (Opus F-6): never mix Room B's flipped/encounter onto Room A!
  fx.g.CurrentRun.CurrentRoom = {
    Name = "F_Combat02",
    Flipped = true,
    Encounter = { Name = "BossHecate", Spawns = { { Name = "Hecate" } } },
  }
  local metaA = server:extractRoomMeta({
    room = { id = 1, name = "F_Combat01", flipped = false, encounterName = "GeneratedF", encounterSpawns = { "Guard" } },
  })
  eq(metaA.name, "F_Combat01", "extractRoomMeta keeps actors.room name")
  eq(metaA.flipped, false, "extractRoomMeta does NOT leak Room B flipped=true onto Room A")
  eq(metaA.encounterName, "GeneratedF", "extractRoomMeta does NOT leak Room B encounterName onto Room A")
end)

-- ============================================================================
-- Test 4: Reconnect welcome.generation + Stale Room Recovery + Validate-Before-Actuate & Semantic Interact
-- ============================================================================
runTest("4. Reconnect generation + stale_room_inst rebound + validate-before-actuate opId dedup + gift/reroll semantic branches", function()
  local fx = makeEnv()
  local Session = fx.env.import("protocol/session.lua")
  local Game = fx.env.import("hack/game.lua")
  local Server = fx.env.import("authority/server.lua")
  local Messages = fx.env.import("protocol/messages.lua")
  local BinWire = fx.env.import("protocol/bin_wire.lua")
  local NetBudget = fx.env.import("protocol/net_budget.lua")
  local SteamTransport = fx.env.import("net/steam_transport.lua")

  local session = Session.new("serve", 4)
  local game = Game.new(session)
  game.map = "F_Combat01"
  game.roomLoad = {
    room = fx.g.CurrentRun.CurrentRoom,
    name = "F_Combat01",
    generation = 1,
    mapState = fx.g.SessionMapState,
    run = fx.g.CurrentRun,
    encounters = {},
    encounterSerial = 0,
    id = 1,
  }

  -- Count real SeatUse invocations!
  local seatUseCount = 0
  local origSeatUse = game.SeatUse
  function game:SeatUse(seat, target)
    seatUseCount = seatUseCount + 1
    return origSeatUse(self, seat, target)
  end

  -- Repeatable world object + NPC + rerollable door
  fx.g.MapState.ActiveObstacles[701] = { ObjectId = 701, Name = "RepeatableShrine", OnUsedFunctionName = "TestShrineUse" }
  fx.positions[701] = { X = 110, Y = 200 }
  local shrineRan = 0
  fx.g.TestShrineUse = function() shrineRan = shrineRan + 1 end

  fx.g.ActiveEnemies[702] = { ObjectId = 702, Name = "NPC_Hecate", OnUsedFunctionName = "UseNPC" }
  fx.positions[702] = { X = 120, Y = 200 }

  fx.g.MapState.OfferedExitDoors[703] = { ObjectId = 703, Name = "ExitDoor01" }
  fx.positions[703] = { X = 130, Y = 200 }

  local now = 30.0
  local clock = function() return now end
  local pipe = makeSteamPipe()
  local server = assert(Server.liveSteam(pipe.serverApi, 0, game, clock))

  -- Connect Seat 1 ("Alice") -> generation 1
  local _, c1 = pipe.connectClient("76561198000000401", SteamTransport, clock)
  c1:send("hello", Messages.hello("Alice", nil, 2, nil, BinWire.VERSION)); c1:flush()
  server:step()
  local items1 = c1:drain()
  eq(items1[1].kind, "welcome")
  eq(items1[1].msg.generation, 1, "initial welcome.generation == 1")

  -- Disconnect Seat 1 and reconnect -> generation MUST be 2!
  c1:close("drop")
  server:poll()
  local _, c1b = pipe.connectClient("76561198000000402", SteamTransport, clock)
  c1b:send("hello", Messages.hello("Alice", nil, 2, nil, BinWire.VERSION)); c1b:flush()
  server:step()
  local items1b = c1b:drain()
  eq(items1b[1].kind, "welcome")
  eq(items1b[1].msg.playerId, 1, "rejoined same seat 1")
  eq(items1b[1].msg.generation, 2, "rejoined welcome.generation == 2")

  -- Send STALE generation (seatGen=1) E_INTERACT -> SeatUse MUST NOT BE CALLED (0 times!),
  -- and authority MUST proactively send back E_POSE rebound (seatGen=2) + room metadata!
  c1b:send("E_INTERACT", Messages.eInteract(Messages.env(1, 1, 1, 0, 2, now), {
    opId = 10, targetObjectId = 701, interactKind = "use", heroPos = { x = 100, y = 200 },
  }), { lane = NetBudget.LANE_EVENT })
  c1b:flush()
  now = now + NetBudget.SIM_DT
  server:step()

  eq(seatUseCount, 0, "stale seatGen=1 E_INTERACT NEVER reaches SeatUse (validate-before-actuate)")
  eq(shrineRan, 0, "shrine handler never executed for stale generation")
  local staleItems = c1b:drain()
  local sawReboundGen2, sawRoomResync = false, false
  for _, it in ipairs(staleItems) do
    if it.kind == "E_POSE" and it.msg.env.seatGen == 2 then sawReboundGen2 = true end
    if it.kind == "room" and it.msg.inst == 1 then sawRoomResync = true end
  end
  ok(sawReboundGen2, "authority sent E_POSE rebound with seatGen=2 on stale_seat_gen")
  ok(sawRoomResync, "authority sent Lane 0 room metadata on stale_seat_gen")

  -- Valid generation (seatGen=2), opId=42 -> executes SeatUse ONCE; duplicate opId=42 -> SeatUse STILL 1!
  local goodEnv = Messages.env(1, 2, 1, 0, 3, now)
  c1b:send("E_INTERACT", Messages.eInteract(goodEnv, {
    opId = 42, targetObjectId = 701, interactKind = "use", heroPos = { x = 100, y = 200 },
  }), { lane = NetBudget.LANE_EVENT })
  c1b:send("E_INTERACT", Messages.eInteract(goodEnv, {
    opId = 42, targetObjectId = 701, interactKind = "use", heroPos = { x = 100, y = 200 },
  }), { lane = NetBudget.LANE_EVENT })
  c1b:flush()
  now = now + NetBudget.SIM_DT
  server:step()
  eq(seatUseCount, 1, "duplicate opId=42 blocked BEFORE RouteBoundary; SeatUse called strictly once")
  eq(shrineRan, 1, "repeatable shrine ran strictly once")

  -- Semantic dispatch: `gift` -> GiveGift (NOT SeatUse); `reroll` -> AttemptReroll (NOT SeatUse)!
  c1b:send("E_INTERACT", Messages.eInteract(goodEnv, {
    opId = 43, targetObjectId = 702, interactKind = "gift", itemName = "GiftPoints", amount = 1, heroPos = { x = 100, y = 200 },
  }), { lane = NetBudget.LANE_EVENT })
  c1b:send("E_INTERACT", Messages.eInteract(goodEnv, {
    opId = 44, targetObjectId = 703, interactKind = "reroll", heroPos = { x = 100, y = 200 },
  }), { lane = NetBudget.LANE_EVENT })
  c1b:flush()
  now = now + NetBudget.SIM_DT
  server:step()
  eq(seatUseCount, 1, "gift and reroll NEVER folded into SeatUse")
  eq(fx.callCounts.GiveGift or 0, 1, "gift routed to retail GiveGift")
  eq(fx.callCounts.AttemptReroll or 0, 1, "reroll routed to retail AttemptReroll")

  -- Room transitions to inst=2; client sends stale roomInst=1 E_POSE -> receives rebound(roomInst=2) + room(inst=2)!
  fx.g.SessionState.MapLoads = 2
  fx.g.CurrentRun.CurrentRoom = {
    Name = "F_Combat02",
    Flipped = false,
    ExitsUnlocked = false,
    Encounter = { Name = "GeneratedF02", Completed = false, Spawns = { { Name = "Guard" } } },
  }
  game.map = "F_Combat02"
  game.roomLoad = {
    room = fx.g.CurrentRun.CurrentRoom,
    name = "F_Combat02",
    generation = 2,
    mapState = fx.g.SessionMapState,
    run = fx.g.CurrentRun,
    encounters = {},
    encounterSerial = 0,
    id = 2,
  }
  now = now + NetBudget.SIM_DT
  server:step()
  eq(server.adjudicate.roomInst, 2, "server updated adjudicate.roomInst to 2 on room transition")
  c1b:drain()

  -- Now send stale roomInst=1 E_POSE
  c1b:send("E_POSE", Messages.ePose(Messages.env(1, 2, 1, 0, server.tick, now), {
    x = 105, y = 200, z = 0, vx = 300, vy = 0, vz = 0, aimAngle = 0, mode = "walk", ackSnapTick = server.tick,
  }), { lane = NetBudget.LANE_SNAPSHOT })
  c1b:flush()
  now = now + NetBudget.SIM_DT
  server:step()
  local roomStaleItems = c1b:drain()
  local sawRoom2Rebound, sawRoom2Meta = false, false
  for _, it in ipairs(roomStaleItems) do
    if it.kind == "E_POSE" and it.msg.env.roomInst == 2 and it.msg.env.seatGen == 2 then sawRoom2Rebound = true end
    if it.kind == "room" and it.msg.inst == 2 and it.msg.name == "F_Combat02" then sawRoom2Meta = true end
  end
  ok(sawRoom2Rebound, "stale_room_inst triggers E_POSE rebound with roomInst=2")
  ok(sawRoom2Meta, "stale_room_inst triggers Lane 0 room metadata with inst=2")
end)

-- ============================================================================
-- Test 5: Dual-Seat Distinct StoredGameState (W-14 / P-09) Save & Restore via D137Closure
-- ============================================================================
runTest("5. Per-seat StoredGameState (W-14 / P-09) saves & restores distinct PrimaryWeaponName per seat via D137Closure", function()
  local tmpRoot = os.getenv("AGENT_SERVER_TMP") or os.getenv("TEMP") or "."
  local saveDir = tmpRoot .. "\\h2t_w4_stored_gs_" .. tostring(os.time()) .. "_" .. tostring(math.random(1000, 9999))
  os.execute('mkdir "' .. saveDir .. '" >NUL 2>&1')

  local function makeSaveGame()
    local fx = makeEnv({
      h2tSaveEnabled = true,
      h2tSaveRestore = true,
      h2tSaveDir = saveDir,
    })
    local Session = fx.env.import("protocol/session.lua")
    local Game = fx.env.import("hack/game.lua")
    local Ctx = fx.env.import("hack/seat_context.lua")
    local session = Session.new("serve", 4)
    Session.join(session, "Alice")
    Session.join(session, "Bob")
    local game = Game.new(session)
    local h1 = fx.g.CurrentRun.Hero
    local h2 = {
      ObjectId = 1000002,
      Health = 100,
      MaxHealth = 100,
      Traits = {},
      TraitDictionary = {},
      HeroTraitValuesCache = {},
      InvulnerableFlags = {},
      UntargetableFlags = {},
      ImmuneToForceFlags = {},
      PhasingFlags = {},
    }
    fx.registerGuestHero(game, 2, h2, 150, 200)
    local s = game:SeatContext()
    Ctx.install(s, fx.g, game:Hooks())
    Ctx.refresh(s, fx.g, 1, { [2] = h2 }, { [1] = true, [2] = true }, { [1] = "Alice", [2] = "Bob" })
    Ctx.scoped(s, fx.g.CurrentRun, h1, function() end)
    Ctx.scoped(s, fx.g.CurrentRun, h2, function() end)
    return fx, game, s, Ctx
  end

  -- Save authority: default has WeaponStaffSwing, Alice has WeaponDagger, Bob has WeaponAxe, shared W-14 ShrineUpgrades
  local fxS, gameS, sS = makeSaveGame()
  fxS.g.StoredGameState = {
    ShrineUpgrades = { EnemyDamageShrineUpgrade = 2 },
    ActiveShrineBounty = "Bounty_F_Test",
    PrimaryWeaponName = "WeaponStaffSwing",
    LastWeaponUpgradeName = { WeaponStaffSwing = "StaffClearCastAspect" },
    LastAwardTrait = "ForceAthenaBoonKeepsake",
    EquippedFamiliar = "FrogFamiliar",
    MetaUpgradeState = { BonusHealth = 1 },
  }
  sS.personal.players["Alice"].StoredGameState = {
    PrimaryWeaponName = "WeaponDagger",
    LastWeaponUpgradeName = { WeaponDagger = "DaggerBlockAspect" },
    LastAwardTrait = "ForceZeusBoonKeepsake",
    EquippedFamiliar = "CatFamiliar",
    MetaUpgradeState = { BonusDodge = 3 },
  }
  sS.personal.players["Bob"].StoredGameState = {
    PrimaryWeaponName = "WeaponAxe",
    LastWeaponUpgradeName = { WeaponAxe = "AxeRallyAspect" },
    LastAwardTrait = "ForcePoseidonBoonKeepsake",
    EquippedFamiliar = "RavenFamiliar",
    MetaUpgradeState = { BonusMana = 2 },
  }

  local saved, saveErr = gameS:H2TSave("F_Combat01")
  ok(saved ~= nil, "H2TSave succeeded: " .. tostring(saveErr))

  -- Restore on a brand-new authority instance (no LoadMap -> direct restore + RestoreSeatStoredGameState)
  local fxR = makeEnv({
    h2tSaveEnabled = true,
    h2tSaveRestore = true,
    h2tSaveDir = saveDir,
  })
  fxR.g.LoadMap = nil -- force direct H2TSaveRestoreOnce path
  local SessionR = fxR.env.import("protocol/session.lua")
  local GameR = fxR.env.import("hack/game.lua")
  local CtxR = fxR.env.import("hack/seat_context.lua")
  local sessionR = SessionR.new("serve", 4)
  SessionR.join(sessionR, "Alice")
  SessionR.join(sessionR, "Bob")
  local gameR = GameR.new(sessionR)
  gameR:H2TSaveRestoreOnce()
  eq(gameR.h2tRestore and gameR.h2tRestore.result, "restored", "H2TSaveRestoreOnce restored save")

  local sR = gameR:SeatContext()
  eq(sR.personal.players["Alice"].StoredGameState.PrimaryWeaponName, "WeaponDagger",
    "Alice restored WeaponDagger (NOT _default!)")
  eq(sR.personal.players["Alice"].StoredGameState.LastAwardTrait, "ForceZeusBoonKeepsake",
    "Alice restored Zeus keepsake")
  eq(sR.personal.players["Bob"].StoredGameState.PrimaryWeaponName, "WeaponAxe",
    "Bob restored WeaponAxe (NOT _default!)")
  eq(sR.personal.players["Bob"].StoredGameState.LastAwardTrait, "ForcePoseidonBoonKeepsake",
    "Bob restored Poseidon keepsake")
  eq(sR.personal.players["Alice"].StoredGameState.ShrineUpgrades.EnemyDamageShrineUpgrade, 2,
    "Alice inherits shared W-14 ShrineUpgrades")
  eq(sR.personal.players["Bob"].StoredGameState.ShrineUpgrades.EnemyDamageShrineUpgrade, 2,
    "Bob inherits shared W-14 ShrineUpgrades")

  -- Bind seats and verify RestoreSeatStoredGameState restores each seat's exact weapon into g.StoredGameState
  CtxR.refresh(sR, fxR.g, 1, {}, { [1] = true, [2] = true }, { [1] = "Alice", [2] = "Bob" })
  local restored1 = gameR:RestoreSeatStoredGameState(1)
  eq(restored1.PrimaryWeaponName, "WeaponDagger", "seat 1 restored WeaponDagger")
  eq(fxR.g.StoredGameState.PrimaryWeaponName, "WeaponDagger", "g.StoredGameState matches seat 1 WeaponDagger")
  local restored2 = gameR:RestoreSeatStoredGameState(2)
  eq(restored2.PrimaryWeaponName, "WeaponAxe", "seat 2 restored WeaponAxe")
  eq(fxR.g.StoredGameState.PrimaryWeaponName, "WeaponAxe", "g.StoredGameState matches seat 2 WeaponAxe")
  eq(fxR.g.StoredGameState.ActiveShrineBounty, "Bounty_F_Test", "shared W-14 ActiveShrineBounty preserved")

  os.remove(saveDir .. "\\h2tsave.cur")
  os.remove(saveDir .. "\\h2tsave.prev")
  os.remove(saveDir .. "\\h2tsave.tmp")
  os.execute('rmdir "' .. saveDir .. '" >NUL 2>&1')
end)

-- ============================================================================
-- Test 6: Silent Authority AudioDecouple (100% SpeechRecord Parity) + PresExtract.execute
-- ============================================================================
runTest("6. Silent authority AudioDecouple produces 100% identical SpeechRecord + PresExtract.execute drives Typhon/Heracles/BossBar/Credits", function()
  -- Part A: Headed vs Silent Headless SpeechRecord parity through real dialogue.lua + auth_sink.lua!
  local function runDialogueScenario(headed)
    local fx = makeEnv({ authorityPresentation = headed })
    local Session = fx.env.import("protocol/session.lua")
    local Game = fx.env.import("hack/game.lua")
    local Dialogue = fx.env.import("authority/dialogue.lua")

    local session = Session.new("serve", 4)
    Session.join(session, "Alice")
    local game = Game.new(session)

    local hardwareAudioCalls = 0
    -- Retail-shaped PlaySpeech & PlayVoiceLines (mirrors Content/Scripts/AudioLogic.lua:840-870)
    fx.g.PlaySpeech = function(args)
      hardwareAudioCalls = hardwareAudioCalls + 1
      return 100 + hardwareAudioCalls
    end
    fx.g.PlayVoiceLines = function(lines)
      for i = 1, #lines do
        local ln = lines[i]
        local cue = ln and ln.Cue
        if cue and not (ln.PlayOnce and (fx.g.GameState.SpeechRecord[cue] or 0) > 0) then
          local playedId = fx.g.PlaySpeech({ Name = cue })
          if playedId and playedId > 0 then
            fx.g.GameState.SpeechRecord[cue] = (fx.g.GameState.SpeechRecord[cue] or 0) + 1
            fx.g.CurrentRun.SpeechRecord[cue] = (fx.g.CurrentRun.SpeechRecord[cue] or 0) + 1
            fx.g.CurrentRun.CurrentRoom.SpeechRecord[cue] = (fx.g.CurrentRun.CurrentRoom.SpeechRecord[cue] or 0) + 1
          end
        end
      end
    end

    -- Open a shared talk session on current coroutine so Game:TalkLine takes the shared path!
    local t = game:TalkState()
    Dialogue.start(t, 1, "NPC_Hecate", "HecateIntro01", 10, 1, 1, true)
    game.talkSharedTasks = { [coroutine.running() or "main"] = true }
    -- In tests without coroutine, TalkSharedTask checks coroutine.running() -> run inside a coroutine!
    local co = coroutine.create(function()
      game.talkSharedTasks = { [coroutine.running()] = true }
      local voiceSet = {
        { Cue = "/VO/Hecate_0001", PlayOnce = true },
        { Cue = "/VO/Hecate_0002" },
      }
      local function stockDisplayTextLine(screen, source, line)
        -- Plays voice lines AND a direct PlaySpeech cue (just like retail NarrativeLogic + AudioLogic)
        fx.g.PlayVoiceLines(voiceSet)
        -- Replay same PlayOnce voiceSet to verify PlayOnce eligibility parity!
        fx.g.PlayVoiceLines(voiceSet)
        local sid = fx.g.PlaySpeech({ Name = line.Cue })
        if sid and sid > 0 then
          fx.g.GameState.SpeechRecord[line.Cue] = (fx.g.GameState.SpeechRecord[line.Cue] or 0) + 1
          fx.g.CurrentRun.SpeechRecord[line.Cue] = (fx.g.CurrentRun.SpeechRecord[line.Cue] or 0) + 1
          fx.g.CurrentRun.CurrentRoom.SpeechRecord[line.Cue] = (fx.g.CurrentRun.CurrentRoom.SpeechRecord[line.Cue] or 0) + 1
        end
        return true
      end
      game:TalkLine(stockDisplayTextLine, {}, { Name = "NPC_Hecate" }, { Cue = "/VO/Melinoe_0042" }, { Name = "HecateIntro01" })
    end)
    local okCo, errCo = coroutine.resume(co)
    ok(okCo, "TalkLine coroutine ran cleanly: " .. tostring(errCo))

    return {
      gs = fx.g.GameState.SpeechRecord,
      run = fx.g.CurrentRun.SpeechRecord,
      room = fx.g.CurrentRun.CurrentRoom.SpeechRecord,
      hardwareAudioCalls = hardwareAudioCalls,
    }
  end

  local headedRes = runDialogueScenario(true)
  local silentRes = runDialogueScenario(false)

  ok(headedRes.hardwareAudioCalls > 0, "headed path calls hardware PlaySpeech")
  eq(silentRes.hardwareAudioCalls, 0, "silent authority executes ZERO hardware PlaySpeech calls")

  local sameGs, diffGs = deepEqual(headedRes.gs, silentRes.gs, "GameState.SpeechRecord")
  ok(sameGs, "GameState.SpeechRecord 100% identical between headed & silent: " .. tostring(diffGs))
  local sameRun, diffRun = deepEqual(headedRes.run, silentRes.run, "CurrentRun.SpeechRecord")
  ok(sameRun, "CurrentRun.SpeechRecord 100% identical between headed & silent: " .. tostring(diffRun))
  local sameRoom, diffRoom = deepEqual(headedRes.room, silentRes.room, "CurrentRoom.SpeechRecord")
  ok(sameRoom, "CurrentRoom.SpeechRecord 100% identical between headed & silent: " .. tostring(diffRoom))
  eq(silentRes.gs["/VO/Hecate_0001"], 1, "PlayOnce cue recorded exactly once")
  eq(silentRes.gs["/VO/Hecate_0002"], 2, "repeatable cue recorded twice")
  eq(silentRes.gs["/VO/Melinoe_0042"], 1, "direct PlaySpeech cue recorded once via AudioDecouple")

  -- Part B: PresExtract.execute real authority execution (Typhon un-invulnerable, Heracles exit unlock, BossBar, Credits)
  local fxP = makeEnv({ authorityPresentation = false })
  local SessionP = fxP.env.import("protocol/session.lua")
  local GameP = fxP.env.import("hack/game.lua")
  local sessionP = SessionP.new("serve", 4)
  SessionP.join(sessionP, "Alice")
  local gameP = GameP.new(sessionP)

  -- 1) ChronosPolymorphChallengeEndPresentation via headless hook + ExecutePresentationCore
  local chronos = { ObjectId = 801, Name = "Chronos", Health = 100, MaxHealth = 100, CannotDieFromDamage = true, InvulnerableFlags = { ChronosPolymorph = true } }
  local typhon = { ObjectId = 802, Name = "TyphonHead", Health = 5000, MaxHealth = 5000, Hiding = true, AIActive = false, UseBossHealthBar = true, InvulnerableFlags = { TyphonHeadChronosCurse = true } }
  fxP.g.ActiveEnemies[801] = chronos
  fxP.g.ActiveEnemies[802] = typhon
  fxP.g.CurrentRun.Hero.BabyPolymorph = true
  fxP.g.ChronosPolymorphChallengeEndPresentation = function() error("visual presentation should be replaced by PresExtract core") end
  fxP.g.HeraclesExit = function() error("visual presentation should be replaced by PresExtract core") end

  gameP:InstallPresentationHooks()
  local resTyphon = fxP.g.ChronosPolymorphChallengeEndPresentation({ chronosId = 801, typhonId = 802 })
  ok(resTyphon and resTyphon.ok == true and resTyphon.typhonCurseCleared == true, "ChronosPolymorphChallengeEndPresentation executed via PresExtract")
  eq(chronos.CannotDieFromDamage, false, "Chronos death immunity cleared")
  eq(chronos.IsDead, true, "Chronos killed")
  eq(typhon.InvulnerableFlags.TyphonHeadChronosCurse, nil, "Typhon TyphonHeadChronosCurse invulnerability cleared!")
  eq(typhon.AIActive, true, "Typhon AI woken!")
  eq(fxP.g.CurrentRun.Hero.BabyPolymorph, false, "Hero baby polymorph cleared")
  ok((fxP.callCounts.SetVulnerable or 0) >= 2, "real rom.game.SetVulnerable invoked")

  -- 2) HeraclesExit unlocks room exits & clears RoomRequiredObjects
  local heracles = { ObjectId = 803, Name = "NPC_Heracles" }
  fxP.g.ActiveEnemies[803] = heracles
  fxP.g.MapState.RoomRequiredObjects[803] = heracles
  fxP.g.MapState.OfferedExitDoors[901] = { ObjectId = 901, ReadyToUse = false, State = "locked" }
  fxP.g.CurrentRun.CurrentRoom.ExitsUnlocked = false

  local resHeracles = fxP.g.HeraclesExit(heracles, { ObjectiveSet = "HeraclesEncounter" })
  ok(resHeracles and resHeracles.ok == true and resHeracles.exitsUnlocked == true, "HeraclesExit executed via PresExtract")
  eq(fxP.g.MapState.RoomRequiredObjects[803], nil, "Heracles cleared from RoomRequiredObjects")
  eq(fxP.g.CurrentRun.CurrentRoom.ExitsUnlocked, true, "room exits unlocked")
  eq(fxP.g.MapState.OfferedExitDoors[901].ReadyToUse, true, "exit door ReadyToUse=true")
  ok((fxP.callCounts.UseableOn or 0) >= 1, "real rom.game.UseableOn invoked on door")

  -- 3) Game:Step auto-updates UpdatedBossHealthBarRecord via PresExtract.execute
  typhon.Health = 1000 -- ratio = 0.20
  gameP:StepPresentationCores()
  near(fxP.g.CurrentRun.BossHealthBarRecord.TyphonHead, 0.20, 1e-6, "UpdatedBossHealthBarRecord tracked Typhon HP ratio 0.20")

  -- 4) EndCreditsExitTimer via Game:ExecutePresentationCore
  local resCredits = gameP:ExecutePresentationCore("EndCreditsExitTimer", { creditsSettlementToken = "w4_credits_1" })
  ok(resCredits and resCredits.ok == true and resCredits.killedHero == true, "EndCreditsExitTimer executed")
  eq(fxP.g.CurrentRun.PlayedTrueEnding, true, "PlayedTrueEnding committed")
  eq(fxP.g.GameState.ReachedTrueEnding, true, "ReachedTrueEnding committed")
  eq(fxP.g.GameState.WorldUpgrades.Cosmetic_SunMoonTimeSculpture01, true, "true-ending sculpture unlocked (retail PresentationBiomeI key)")
end)

local elapsed = os.clock() - t0
io.write(("\nd137_w4_authority: %d passed, %d failed (%.3fs)\n"):format(passed, failed, elapsed))
if failed > 0 then
  os.exit(1)
end
os.exit(0)
