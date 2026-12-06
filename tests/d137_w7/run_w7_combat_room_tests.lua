-- D137 v0.2.0 Wave-7A: Delayed OnMap Transition, Explicit Zero-Damage Projectiles,
-- Unified Direct-Weapon vs Proc Partition, Authoritative Enemy Weapon Priority &
-- Boon Reroll Guard Regression Suite.

local passed, failed = 0, 0
local function runTest(name, fn)
  local okCall, err = xpcall(fn, debug.traceback)
  if okCall then
    passed = passed + 1
    io.write("PASS  " .. name .. "\n")
  else
    failed = failed + 1
    io.write("FAIL  " .. name .. "\n  " .. tostring(err) .. "\n")
  end
end

local function eq(actual, expected, label)
  if actual ~= expected then
    error(("%s: expected %s, got %s"):format(label or "eq", tostring(expected), tostring(actual)), 2)
  end
end

local function ok(cond, label)
  if not cond then
    error(label or "assertion failed", 2)
  end
end

local HOST_STEAM_ID64 = "76561198000000001"
local function makeSteamPipe()
  local nextConn = 100
  local toServer, toClient = {}, {}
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
      toClient[conn] = toClient[conn] or {}
      toClient[conn][#toClient[conn] + 1] = { payload = bytes, lane = lane, unreliable = unreliable == true }
      return 1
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

  return { serverApi = serverApi, connectClient = connectClient }
end

local function makeEnv()
  local calls = {}
  local callCounts = {}
  local function record(name, args)
    calls[#calls + 1] = { name = name, args = args }
    callCounts[name] = (callCounts[name] or 0) + 1
  end

  local positions = { [40000] = { X = 100, Y = 200 } }
  local angles = { [40000] = 0 }
  local nextProj = 900

  local rawGame = {
    _worldTime = 10.0,
    SessionState = { MapLoads = 1, GlobalCooldowns = {}, GlobalCounts = {} },
    SessionMapState = { HandlingDeath = false, DeferredObstacleInitializationFinished = true },
    GameState = { Resources = { Money = 100 }, SpeechRecord = {}, GardenPlots = {}, CookStatus = {} },
    MapState = { ActiveObstacles = {}, OfferedExitDoors = {}, RoomRequiredObjects = {}, Reticles = {} },
    LootObjects = {},
    ActiveEnemies = {},
    WeaponData = {},
    ProjectileData = {},
    EnemyData = {},
    RoomData = {},
    TraitData = {},
    SpellData = {},
    StoreData = {},
    CurrentRun = {
      Hero = {
        ObjectId = 40000,
        Name = "_PlayerUnit",
        Health = 100,
        MaxHealth = 100,
        Mana = 100,
        MaxMana = 100,
        Traits = {},
        TraitDictionary = {},
        InvulnerableFlags = {},
        UntargetableFlags = {},
        PhasingFlags = {},
      },
      CurrentRoom = {
        Name = "F_Combat01",
        Flipped = false,
        ExitsUnlocked = false,
        Encounter = { Name = "GeneratedF01", Completed = false, Spawns = { { Name = "Brawler" } } },
      },
      NumRerolls = 2,
      NumTalentPoints = 0,
    },
  }
  function rawGame.GetLocation(args)
    local p = args and positions[args.Id]
    if p then return { X = p.X, Y = p.Y } end
    return nil
  end
  function rawGame.GetAngle(args) return (args and angles[args.Id]) or 0 end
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
  function rawGame.ProjectileExists(args)
    return args and args.Id and positions[args.Id] ~= nil or false
  end
  function rawGame.GetProjectileDataValue(args)
    if args and args.Property == "Speed" then return 600 end
    if args and args.Property == "Range" then return 900 end
    return nil
  end
  function rawGame.IsUseable() return true end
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
    if args and args.Id and type(args.Angle) == "number" then angles[args.Id] = args.Angle end
  end
  function rawGame.SetGoalAngle(args)
    record("SetGoalAngle", args)
    if args and args.Id and type(args.Angle) == "number" then angles[args.Id] = args.Angle end
  end
  function rawGame.FireWeaponFromUnit(args)
    record("FireWeaponFromUnit", args)
    return nil
  end
  function rawGame.CreateProjectileFromUnit(args)
    record("CreateProjectileFromUnit", args)
    nextProj = nextProj + 1
    positions[nextProj] = { X = args and args.LocationX or 220, Y = args and args.LocationY or 200 }
    return nextProj
  end
  function rawGame.OnProjectileCreation() end
  function rawGame.OnProjectileDeath() end
  function rawGame.OnWeaponCharging() end
  function rawGame.OnWeaponFired() end
  function rawGame.Damage(victim, triggerArgs)
    record("Damage", { victim = victim, args = triggerArgs })
    if type(victim) == "table" and type(triggerArgs) == "table" then
      local amt = tonumber(triggerArgs.DamageAmount) or 0
      victim.Health = math.max(0, (tonumber(victim.Health) or 0) - amt)
      if victim.Health <= 0 then victim.IsDead = true end
    end
  end
  function rawGame.ExpireProjectiles(args)
    record("ExpireProjectiles", args)
    if args and args.Id then positions[args.Id] = nil end
  end
  function rawGame.SetAnimation() end
  function rawGame.CreateAnimation() end
  function rawGame.StopAnimation() end
  function rawGame.SetAlpha() end
  function rawGame.SetScale() end
  function rawGame.SetColor() end
  function rawGame.PlaySpeech() end
  function rawGame.CreateAnimationsBetween() end
  function rawGame.SpawnObstacle() return 0 end
  function rawGame.thread(fn, ...) if type(fn) == "function" then fn(...) end end
  function rawGame.CallFunctionName(name, ...)
    if type(rawGame[name]) == "function" then return rawGame[name](...) end
  end
  function rawGame.RecordUse() end
  function rawGame.RunEventsGeneric() end
  function rawGame.IsGameStateEligible() return true end
  function rawGame.UseableOff() end
  function rawGame.PlaySound() end
  function rawGame.Shake() end
  function rawGame.PlayVoiceLines() end
  function rawGame.notifyExistingWaiters() end

  local guestHeroes = {}
  local rom = {
    game = rawGame,
    log = { info = function() end, warning = function() end, error = function() end },
    data = {
      h2t_guest_capacity = function() return 4 end,
      h2t_guest_owner = function() return { status = "ready" } end,
      h2t_guest_actor = function(seat) return guestHeroes[seat] end,
    },
  }
  local env = setmetatable({
    rom = rom,
    config = { authorityPresentation = false, seatContext = "on" },
  }, { __index = _G })
  env._G = env
  local loaded = {}
  function env.import(path)
    if not loaded[path] then
      loaded[path] = assert(loadfile("src/" .. path, "t", env))()
    end
    return loaded[path]
  end

  local function registerGuestHero(game, seat, hero, x, y)
    guestHeroes[seat] = { actor = hero, id = hero.ObjectId, load = rawGame.SessionState.MapLoads or 1 }
    positions[hero.ObjectId] = { X = x or 100, Y = y or 200 }
    angles[hero.ObjectId] = 0
    game.guestInputs = game.guestInputs or {}
    game.guestInputs[seat] = {
      seatId = seat,
      actor = hero,
      id = hero.ObjectId,
      hero = rawGame.CurrentRun.Hero,
      room = rawGame.CurrentRun.CurrentRoom,
      load = rawGame.SessionState.MapLoads or 1,
      slot = game.session and game.session.slots[seat] or nil,
      session = game.session,
    }
  end

  return {
    env = env,
    g = rawGame,
    rom = rom,
    calls = calls,
    callCounts = callCounts,
    positions = positions,
    angles = angles,
    record = record,
    registerGuestHero = registerGuestHero,
  }
end

-- ============================================================================
-- Test 1: Astra Blocker #1 — Delayed OnMap Transition & Pending Input Pause
-- ============================================================================
runTest("1. Astra Blocker #1: delayed OnMap allocates shared room ID immediately on ready & pauses pending inputs while loading", function()
  local fx = makeEnv()
  local Session = fx.env.import("protocol/session.lua")
  local Game = fx.env.import("hack/game.lua")
  local Server = fx.env.import("authority/server.lua")
  local Predictor = fx.env.import("client/predictor.lua")
  local Phi = fx.env.import("input/phi.lua")
  local Messages = fx.env.import("protocol/messages.lua")
  local NetBudget = fx.env.import("protocol/net_budget.lua")
  local SteamTransport = fx.env.import("net/steam_transport.lua")
  local BinWire = fx.env.import("protocol/bin_wire.lua")

  local session = Session.new("serve", 4)
  local game = Game.new(session)
  local roomReadyHits = {}
  function game:RoomSyncReady(seat, inst)
    roomReadyHits[#roomReadyHits + 1] = { seat = seat, inst = inst }
  end

  fx.g.SessionState.MapLoads = 10
  game.map = "F_Combat01"
  game.roomSerial = 10
  game.roomLoad = {
    room = fx.g.CurrentRun.CurrentRoom, name = "F_Combat01", generation = 10,
    mapState = fx.g.SessionMapState, run = fx.g.CurrentRun, encounters = {}, encounterSerial = 0, id = 10,
  }
  local guestHero = {
    ObjectId = 1000002, Name = "_PlayerUnit", Health = 100, MaxHealth = 100,
    Traits = {}, TraitDictionary = {}, InvulnerableFlags = {}, UntargetableFlags = {}, PhasingFlags = {},
  }

  local now = 30.0
  local clock = function() return now end
  local pipe = makeSteamPipe()
  local server = assert(Server.liveSteam(pipe.serverApi, 0, game, clock))

  local _, c1 = pipe.connectClient("76561198000060001", SteamTransport, clock)
  c1:send("hello", Messages.hello("P1", nil, 2, nil, BinWire.VERSION)); c1:flush()
  local _, c2 = pipe.connectClient("76561198000060002", SteamTransport, clock)
  c2:send("hello", Messages.hello("P2", nil, 2, nil, BinWire.VERSION)); c2:flush()
  server:poll()
  fx.registerGuestHero(game, 2, guestHero, 1500, 300)

  server:step()
  eq(server.adjudicate.roomInst, 10, "room 10 active")
  eq(server.adjudicate:getSeat(2).pose.x, 1500, "room 10 pose.x == 1500")
  c1:drain(); c2:drain()

  -- Part A: Begin delayed OnMap (DeferredObstacleInitializationFinished == false)
  fx.g.SessionState.MapLoads = 11
  fx.g.CurrentRun.CurrentRoom = {
    Name = "F_Combat02", Flipped = false, ExitsUnlocked = false,
    Encounter = { Name = "GeneratedF02", Completed = false, Spawns = {} },
  }
  fx.g.SessionMapState.DeferredObstacleInitializationFinished = false
  game:OnMap("F_Combat02")
  eq(game.roomLoad.id, nil, "OnMap while DeferredObstacleInitializationFinished=false leaves load.id == nil")
  local pendingMeta = game:RoomMeta()
  ok(pendingMeta ~= nil and pendingMeta.inst == nil and pendingMeta.pendingTransition == true,
    "RoomMeta reports inst=nil and pendingTransition=true while room is initializing")

  -- Send in-flight old-room E_POSE(1501, 300) + stale room-10 & valid room-11 E_ROOM_READY DURING loading!
  local tpBefore = fx.callCounts.Teleport or 0
  local latePose = Messages.ePose(Messages.env(2, 1, 10, 0, server.tick, now), {
    x = 1501, y = 300, z = 0, vx = 0, vy = 0, vz = 0, aimAngle = 0, mode = "walk", ackSnapTick = server.tick,
  })
  c2:send("E_POSE", latePose, { lane = NetBudget.LANE_SNAPSHOT })
  c2:send("E_ROOM_READY", Messages.eRoomReady(Messages.env(2, 1, 10, 0, server.tick, now)), { lane = NetBudget.LANE_EVENT })
  c2:send("E_ROOM_READY", Messages.eRoomReady(Messages.env(2, 1, 11, 1, server.tick, now)), { lane = NetBudget.LANE_EVENT })
  c2:flush()

  -- Step while STILL loading: side-effectful pending inputs MUST stay paused (zero Teleport, zero poseAccepted!)
  now = now + NetBudget.SIM_DT
  server:step()
  eq(server.adjudicate.stats.poseAccepted, 0, "pendingTransition pauses E_POSE (poseAccepted == 0)")
  eq(fx.callCounts.Teleport or 0, tpBefore, "pendingTransition causes ZERO Teleport side-effects")
  eq(#roomReadyHits, 0, "pendingTransition holds E_ROOM_READY until room resolves")

  -- Part B: DeferredObstacleInitializationFinished flips true + new-room guest hero spawns at (200, 900)
  fx.g.SessionMapState.DeferredObstacleInitializationFinished = true
  fx.registerGuestHero(game, 2, guestHero, 200, 900)
  local readyMeta = game:RoomMeta()
  eq(readyMeta.inst, 11, "RoomMeta allocates shared room inst == 11 immediately on ready")
  eq(readyMeta.pendingTransition, nil, "RoomMeta clears pendingTransition once ready")
  eq(game.roomLoad.id, 11, "RoomMeta wrote load.id == 11 via shared allocator")
  eq(game.roomSerial, 11, "roomSerial incremented strictly once to 11")

  -- Step now: adjudicate transitions to 11 & anchors (200, 900) BEFORE draining held pending inputs!
  now = now + NetBudget.SIM_DT
  server:step()
  eq(game.roomSerial, 11, "ReadActors reused load.id == 11 without double-incrementing roomSerial")
  eq(server.adjudicate.roomInst, 11, "adjudicate transitioned to room 11")
  eq(server.adjudicate.stats.poseAccepted, 0, "held old-room E_POSE rejected with stale_room_inst")
  eq(fx.callCounts.Teleport or 0, tpBefore, "held old-room E_POSE caused ZERO Teleport side-effects")
  eq(fx.positions[guestHero.ObjectId].X, 200, "authority guest hero X preserved at 200")
  eq(fx.positions[guestHero.ObjectId].Y, 900, "authority guest hero Y preserved at 900")
  eq(server.adjudicate:getSeat(2).pose.x, 200, "adjudicate seat 2 anchor X == 200")
  eq(server.adjudicate:getSeat(2).pose.y, 900, "adjudicate seat 2 anchor Y == 900")
  eq(server.adjudicate:getSeat(2).tpEpoch, 1, "tpEpoch bumped once to 1")
  eq(#roomReadyHits, 1, "only held room-11 E_ROOM_READY released barrier (stale room-10 rejected)")
  eq(roomReadyHits[1].inst, 11, "accepted E_ROOM_READY belonged to room 11")

  -- Reconcile anchor and confirm legal room-11 E_POSE succeeds cleanly
  local items = c2:drain()
  local anchorPose = nil
  for _, it in ipairs(items) do
    if it.kind == "E_POSE" and it.msg.env.roomInst == 11 then anchorPose = it.msg end
  end
  ok(anchorPose ~= nil, "received room-11 Lane 0 E_POSE anchor")
  local pred = Predictor.new({ seat = 2 })
  pred:reconcileTeleport(anchorPose, anchorPose.env.tpEpoch)
  local intent = Phi.empty(); intent.move = { x = 0.25, y = 0 }
  local firstPose = pred:step(intent, 1 / 30).pose
  firstPose.env.viewTick = server.tick
  c2:send("E_POSE", firstPose, { lane = NetBudget.LANE_SNAPSHOT }); c2:flush()

  now = now + NetBudget.SIM_DT
  server:step()
  eq(server.adjudicate.stats.poseAccepted, 1, "first legal room-11 E_POSE accepted")
  ok(fx.positions[guestHero.ObjectId].X > 200 and fx.positions[guestHero.ObjectId].X < 215, "guest hero moved cleanly")
end)

-- ============================================================================
-- Test 2: Astra Blocker #2 — Explicit Zero-Damage Enemy Projectiles
-- ============================================================================
runTest("2. Astra Blocker #2: explicit Damage=0 projectiles (CorruptedShadeLVacuum) deduct 0 HP while still consuming non-piercing projectile", function()
  local fx = makeEnv()
  local Session = fx.env.import("protocol/session.lua")
  local Game = fx.env.import("hack/game.lua")
  local Server = fx.env.import("authority/server.lua")
  local Messages = fx.env.import("protocol/messages.lua")
  local NetBudget = fx.env.import("protocol/net_budget.lua")
  local SteamTransport = fx.env.import("net/steam_transport.lua")
  local BinWire = fx.env.import("protocol/bin_wire.lua")

  fx.g.ProjectileData.CorruptedShadeLVacuum = { Name = "CorruptedShadeLVacuum", Damage = 0, CanHitWithoutDamage = true }
  fx.g.GetProjectileProperty = function(args)
    if args and args.WeaponName == "ZeroPropPulse" and args.Property == "Damage" then
      return 0
    end
    return nil
  end
  fx.g.ActiveEnemies[601] = { ObjectId = 601, Name = "CorruptedShadeL", Health = 200, MaxHealth = 200 }
  fx.positions[601] = { X = 230, Y = 200 }

  local session = Session.new("serve", 4)
  local game = Game.new(session)
  game.map = "H_Combat01"
  game.roomLoad = {
    room = fx.g.CurrentRun.CurrentRoom, name = "H_Combat01", generation = 1,
    mapState = fx.g.SessionMapState, run = fx.g.CurrentRun, encounters = {}, encounterSerial = 0, id = 1,
  }
  fx.g.CurrentRun.CurrentRoom.Name = "H_Combat01"
  local guestHero = {
    ObjectId = 1000002, Name = "_PlayerUnit", Health = 118, MaxHealth = 200,
    Traits = {}, TraitDictionary = {}, InvulnerableFlags = {}, UntargetableFlags = {}, PhasingFlags = {},
  }

  local now = 10.0
  local clock = function() return now end
  local pipe = makeSteamPipe()
  local server = assert(Server.liveSteam(pipe.serverApi, 0, game, clock))
  local _, c1 = pipe.connectClient("76561198000080001", SteamTransport, clock)
  c1:send("hello", Messages.hello("P1", nil, 2, nil, BinWire.VERSION)); c1:flush()
  local _, c2 = pipe.connectClient("76561198000080002", SteamTransport, clock)
  c2:send("hello", Messages.hello("P2", nil, 2, nil, BinWire.VERSION)); c2:flush()
  server:poll()
  fx.registerGuestHero(game, 2, guestHero, 220, 200)
  server:step(); c1:drain(); c2:drain()

  -- 2a. CorruptedShadeLVacuum (ProjectileData Damage=0) -> tombstone.damage == 0, HP stays 118
  fx.g.CreateProjectileFromUnit({ Name = "CorruptedShadeLVacuum", Id = 601, Angle = 180, LocationX = 220, LocationY = 200 })
  now = now + NetBudget.SIM_DT; server:step()
  local tomb = server.adjudicate.projTrapTombstones[1]
  ok(tomb ~= nil, "CorruptedShadeLVacuum tombstone registered")
  eq(tomb.damage, 0, "CorruptedShadeLVacuum tombstone damage == 0 (NEVER 10!)")

  local hurt0 = Messages.eHurt(Messages.env(2, 1, 1, 0, server.tick, now), {
    hurtId = 1, producer = "client", sourceKey = 601, sourceActionSeq = tomb.sourceActionSeq,
    projKey = 1, subHitIdx = 0, weaponName = "CorruptedShadeLVacuum", heroPos = { x = 220, y = 200 },
  })
  c2:send("E_HURT", hurt0, { lane = NetBudget.LANE_EVENT }); c2:flush()
  now = now + NetBudget.SIM_DT; server:step()
  eq(guestHero.Health, 118, "CorruptedShadeLVacuum hit dealt 0 HP damage (118 -> 118)")
  eq(tomb.destroyed, true, "non-piercing zero-damage projectile still consumed on first hit")

  -- Second seat on consumed zero-damage projectile rejected cleanly with proj_consumed
  local dup = server.adjudicate:handleHurt(Messages.eHurt(Messages.env(1, 1, 1, 0, server.tick, now), {
    hurtId = 2, producer = "client", sourceKey = 601, sourceActionSeq = tomb.sourceActionSeq,
    projKey = 1, subHitIdx = 0, weaponName = "CorruptedShadeLVacuum", heroPos = { x = 100, y = 200 },
  }), server.tick)
  eq(dup.accepted, false, "second seat rejected on consumed zero-damage projectile")
  eq(dup.reason, "proj_consumed", "reason == proj_consumed")

  -- 2b. Live GetProjectileProperty returning 0 -> tombstone.damage == 0, HP stays 118
  fx.g.CreateProjectileFromUnit({ Name = "ZeroPropPulse", Id = 601, Angle = 180, LocationX = 220, LocationY = 200 })
  now = now + NetBudget.SIM_DT; server:step()
  local tomb2 = server.adjudicate.projTrapTombstones[2]
  eq(tomb2.damage, 0, "GetProjectileProperty Damage=0 preserved as 0")
  local hurtProp = server.adjudicate:handleHurt(Messages.eHurt(Messages.env(2, 1, 1, 0, server.tick, now), {
    hurtId = 3, producer = "client", sourceKey = 601, sourceActionSeq = tomb2.sourceActionSeq,
    projKey = 2, subHitIdx = 0, weaponName = "ZeroPropPulse", heroPos = { x = 220, y = 200 },
  }), server.tick)
  eq(hurtProp.accepted, true, "ZeroPropPulse hit accepted")
  eq(hurtProp.damage, 0, "ZeroPropPulse damage == 0")
  eq(guestHero.Health, 118, "HP remains 118 after ZeroPropPulse")

  -- 2c. Genuinely undefined projectile still falls back cleanly to 10 (118 -> 108)
  fx.g.CreateProjectileFromUnit({ Name = "CompletelyUndefinedEnemyShot", Id = 601, Angle = 180, LocationX = 220, LocationY = 200 })
  now = now + NetBudget.SIM_DT; server:step()
  local tomb3 = server.adjudicate.projTrapTombstones[3]
  eq(tomb3.damage, 10, "genuinely undefined projectile falls back to 10")
  local hurtFallback = server.adjudicate:handleHurt(Messages.eHurt(Messages.env(2, 1, 1, 0, server.tick, now), {
    hurtId = 4, producer = "client", sourceKey = 601, sourceActionSeq = tomb3.sourceActionSeq,
    projKey = 3, subHitIdx = 0, weaponName = "CompletelyUndefinedEnemyShot", heroPos = { x = 220, y = 200 },
  }), server.tick)
  eq(hurtFallback.accepted, true, "undefined projectile hit accepted")
  eq(hurtFallback.damage, 10, "undefined projectile damage == 10")
  eq(guestHero.Health, 108, "HP reduced 118 -> 108 on undefined fallback")
end)

-- ============================================================================
-- Test 3: Opus P-1 / P-2 + Astra #3 — Unified Direct-Weapon vs Proc Partition
-- ============================================================================
runTest("3. Opus P-1/P-2 & Astra #3: symmetric belongsToFireInstance covers all Melinoe weapons 1x & rejects boon proc E_HIT as proc_native", function()
  local fx = makeEnv()
  local Session = fx.env.import("protocol/session.lua")
  local Down = fx.env.import("hack/down.lua")
  local Adjudicate = fx.env.import("authority/adjudicate.lua")
  local Messages = fx.env.import("protocol/messages.lua")
  local Predictor = fx.env.import("client/predictor.lua")
  local Play = fx.env.import("client/play.lua")
  local Game = fx.env.import("hack/game.lua")
  local Server = fx.env.import("authority/server.lua")

  local session = Session.new("serve", 4)
  assert(Session.join(session, "host", 1, 0) == 1)
  assert(Session.join(session, "guest", 2, 0) == 2)
  local guestHero = { ObjectId = 77, Name = "_PlayerUnit" }

  -- 3a. Exhaustive Melinoe weapon families on default production Adjudicate.new() (no custom sjson opt!)
  local cases = {
    { weapon = "WeaponStaffSwing",   proj = "ProjectileStaffSwing1",      base = 20 },
    { weapon = "WeaponStaffSwing",   proj = "ProjectileStaffSwing2",      base = 20 },
    { weapon = "WeaponStaffSwing",   proj = "ProjectileStaffSwing3",      base = 20 },
    { weapon = "WeaponStaffSwing",   proj = "ProjectileSwing5",           base = 20 },
    { weapon = "WeaponStaffBall",    proj = "ProjectileStaffBall",        base = 40 },
    { weapon = "WeaponDagger",       proj = "ProjectileDagger",           base = 15 },
    { weapon = "WeaponDagger",       proj = "ProjectileDaggerSliceLeft",  base = 15 },
    { weapon = "WeaponDaggerThrow",  proj = "ProjectileDaggerThrow",      base = 25 },
    { weapon = "WeaponDagger5",      proj = "ProjectileDaggerBackstab",   base = 50 },
    { weapon = "WeaponAxe",          proj = "ProjectileAxe3",             base = 40 },
    { weapon = "WeaponAxe",          proj = "ProjectileAxe2",             base = 40 },
    { weapon = "WeaponAxe",          proj = "ProjectileAxeOverhead",      base = 40 },
    { weapon = "WeaponAxeSpin",      proj = "ProjectileAxeSpin",          base = 25 },
    { weapon = "WeaponAxeBlock2",    proj = "ProjectileAxeSpecial",       base = 30 },
    { weapon = "WeaponTorch",        proj = "ProjectileTorchBall",        base = 20 },
    { weapon = "WeaponTorchSpecial", proj = "ProjectileTorchOrbit",       base = 25 },
    { weapon = "WeaponLob",          proj = "ProjectileLob",              base = 50 },
    { weapon = "WeaponLobSpecial",   proj = "ProjectileThrowBlink",       base = 30 },
    { weapon = "WeaponSuit",         proj = "ProjectileSuit",             base = 40 },
    { weapon = "WeaponSuit",         proj = "ProjectileSuit2",            base = 40 },
    { weapon = "WeaponSuitRanged",   proj = "ProjectileSuitRangedUnguided", base = 20 },
  }

  for idx, tc in ipairs(cases) do
    local adj = Adjudicate.new({ roomInst = 3, simTick = 100 })
    adj.getEffectiveBaseDamage = function() return tc.base end
    local billed = 0
    adj.onApplyEnemyDamage = function(_, dmg) billed = billed + dmg end
    adj:registerSeat(2, { seatGen = 1, isRemote = true, pose = { x = 0, y = 0 } })
    adj:recordEnemySnapshot(100, { { id = 500, x = 60, y = 0, alive = true } })

    local fr = adj:dispatch(2, Messages.eAtkFire(Messages.env(2, 1, 3, 0, 100, 3.3), {
      actionId = idx, weaponName = tc.weapon, origin = { x = 0, y = 0, z = 0 }, aimAngle = 0,
    }), 101)
    eq(fr.accepted, true, tc.weapon .. " E_ATK_FIRE accepted")

    local gameStub = { session = session, adjudicate = adj, SeatHero = function(_, s) return s == 2 and guestHero or nil end }
    local enemy = { ObjectId = 500, Health = 200 }
    local function original(v, a) v.Health = v.Health - (a.DamageAmount or 0) end

    -- Direct hit: native MUST be suppressed, E_HIT MUST be accepted -> total strictly == 1x base!
    Down.damage(gameStub, { SessionMapState = {} }, original, enemy, {
      AttackerTable = guestHero, SourceWeapon = tc.weapon, SourceProjectile = tc.proj, DamageAmount = tc.base,
    })
    eq(enemy.Health, 200, tc.weapon .. "/" .. tc.proj .. " native direct hit suppressed")

    local hr = adj:dispatch(2, Messages.eHit(Messages.env(2, 1, 3, 0, 100, 3.4), {
      attackId = idx, hitSeq = 1, targetKey = 500, targetPos = { x = 60, y = 0 },
      weaponName = tc.weapon, sourceProjectile = tc.proj, projectileVolley = 0, distanceSquared = 3600, chargeMul = 1,
    }), 102)
    eq(hr.accepted, true, tc.weapon .. "/" .. tc.proj .. " direct E_HIT accepted")
    eq((200 - enemy.Health) + billed, tc.base, tc.weapon .. "/" .. tc.proj .. " total damage strictly 1x")

    -- Boon proc on SAME fire instance: native MUST apply 1x, E_HIT MUST be rejected with proc_native!
    local hpBeforeProc = enemy.Health
    Down.damage(gameStub, { SessionMapState = {} }, original, enemy, {
      AttackerTable = guestHero, SourceWeapon = tc.weapon, SourceProjectile = "ZeusOnHitStrike", DamageAmount = 30,
    })
    eq(enemy.Health, hpBeforeProc - 30, tc.weapon .. " ZeusOnHitStrike applied 30 natively")

    local procHit = adj:dispatch(2, Messages.eHit(Messages.env(2, 1, 3, 0, 100, 3.5), {
      attackId = idx, hitSeq = 2, targetKey = 500, targetPos = { x = 60, y = 0 },
      weaponName = tc.weapon, sourceProjectile = "ZeusOnHitStrike", projectileVolley = 0, distanceSquared = 3600, chargeMul = 1,
    }), 102)
    eq(procHit.accepted, false, tc.weapon .. " ZeusOnHitStrike E_HIT rejected")
    eq(procHit.reason, "proc_native", tc.weapon .. " ZeusOnHitStrike reject reason == proc_native")
    eq(billed, tc.base, tc.weapon .. " ZeusOnHitStrike billed 0 extra via E_HIT")
  end

  -- 3b. End-to-end Play:onLocalHit + Adjudicate (exact r4-proc.lua path: enemy stops strictly at 270!)
  local adjP = Adjudicate.new({ roomInst = 3, simTick = 10 })
  adjP.getEffectiveBaseDamage = function() return 20 end
  adjP:registerSeat(2, { seatGen = 1, isRemote = true, pose = { x = 0, y = 0 } })
  adjP:recordEnemySnapshot(10, { { id = 500, x = 0, y = 0, alive = true } })
  local enemyP = { ObjectId = 500, Name = "Screamer", Health = 300, MaxHealth = 300 }
  local function origP(v, a) v.Health = v.Health - (a.DamageAmount or 0) end
  adjP.onApplyEnemyDamage = function(_, dmg) origP(enemyP, { DamageAmount = dmg }) end
  local gameP = { session = session, adjudicate = adjP, SeatHero = function(_, s) return s == 2 and guestHero or nil end }

  eq(adjP:handleAtkFire(Messages.eAtkFire(Messages.env(2, 1, 3, 0, 10, 1.0), {
    actionId = 1, weaponName = "WeaponStaffSwing", origin = { x = 0, y = 0, z = 0 }, aimAngle = 0,
  }), 10).accepted, true, "WeaponStaffSwing fired")

  Down.damage(gameP, { SessionMapState = {} }, origP, enemyP, {
    AttackerTable = guestHero, SourceWeapon = "WeaponStaffSwing", SourceProjectile = "ZeusOnHitStrike", DamageAmount = 30,
  })
  eq(enemyP.Health, 270, "ZeusOnHitStrike applied natively (300 -> 270)")

  local pred = Predictor.new({ seat = 2 })
  pred:setRoomContext(3, 1, 0); pred.viewTick = 10; pred.lastFireActionId = 1
  pred.activeFires[1] = { weaponName = "WeaponStaffSwing", origin = { x = 0, y = 0 } }
  local play = setmetatable({ view = {} }, { __index = Play })
  function play:ensurePredictor() return pred end
  local localProcMsg = assert(play:onLocalHit({
    targetKey = 500, targetPos = { x = 0, y = 0 }, SourceWeapon = "WeaponStaffSwing", SourceProjectile = "ZeusOnHitStrike",
  }))
  local procRes = adjP:handleHit(localProcMsg, 10)
  eq(procRes.accepted, false, "Play:onLocalHit ZeusOnHitStrike rejected by handleHit")
  eq(procRes.reason, "proc_native", "reason == proc_native")
  eq(enemyP.Health, 270, "enemy HP strictly stops at 270 (NEVER 250!)")

  -- 3c. Dynamic retail WeaponData + ComboWeapon via Game:ResolveWeaponProjectiles & RouteBoundary spawn recording
  local gameLive = Game.new(session)
  fx.g.WeaponData.WeaponCustomGlove = { Name = "WeaponCustomGlove", Projectile = "CustomGloveJab", ComboWeapon = "WeaponCustomGlove2" }
  fx.g.WeaponData.WeaponCustomGlove2 = { Name = "WeaponCustomGlove2", SecondaryProjectile = "CustomGloveUppercut" }
  fx.g.FireWeaponFromUnit = function(args)
    return { ProjectileName = "CustomGloveDynamicBurst", projKey = 888 }
  end
  fx.registerGuestHero(gameLive, 2, guestHero, 0, 0)
  local adjLive = Adjudicate.new({ roomInst = 3, simTick = 10 })
  adjLive:registerSeat(2, { seatGen = 1, isRemote = true, pose = { x = 0, y = 0 } })
  local srvStub = setmetatable({ game = gameLive, session = session, adjudicate = adjLive }, Server)
  srvStub:bindAdjudicateCallbacks(adjLive, true)

  local fireCustom = Messages.eAtkFire(Messages.env(2, 1, 3, 0, 10, 1.0), {
    actionId = 5, weaponName = "WeaponCustomGlove", origin = { x = 0, y = 0, z = 0 }, aimAngle = 0,
  })
  local fireCustomRes = adjLive:handleAtkFire(fireCustom, 10)
  eq(fireCustomRes.accepted, true, "custom WeaponData weapon fired")
  local okRoute = gameLive:RouteBoundary(2, fireCustom, fireCustomRes)
  eq(okRoute, true, "RouteBoundary recorded dynamic spawned projectile")
  local instLive = adjLive.activeFireInstances[fireCustomRes.fireKey]
  eq(adjLive:belongsToFireInstance(instLive, "WeaponCustomGlove", "CustomGloveJab"), true, "WeaponData.Projectile matched")
  eq(adjLive:belongsToFireInstance(instLive, "WeaponCustomGlove", "CustomGloveUppercut"), true, "ComboWeapon.SecondaryProjectile matched")
  eq(adjLive:belongsToFireInstance(instLive, "WeaponCustomGlove", "CustomGloveDynamicBurst"), true, "RouteBoundary spawned projectile matched")
  eq(adjLive:belongsToFireInstance(instLive, "WeaponCustomGlove", "ArtemisCastVolley"), false, "independent boon proc rejected")
end)

-- ============================================================================
-- Test 4: Opus Minor P-3 — Authoritative Enemy Weapon Priority
-- ============================================================================
runTest("4. Opus Minor P-3: enemy melee E_HURT trusts authoritative enemy weapon/EnemyData over client E_HURT.weaponName", function()
  local fx = makeEnv()
  local Adjudicate = fx.env.import("authority/adjudicate.lua")
  local Predictor = fx.env.import("client/predictor.lua")
  local Route = fx.env.import("hack/input_route.lua")

  fx.g.ActiveEnemies = {
    [11] = { ObjectId = 11, Name = "Screamer" },
    [12] = { ObjectId = 12, Name = "Chronos" },
    [13] = { ObjectId = 13, Name = "Chronos", CurrentWeapon = "ChronosHeavySweep" },
    [14] = { ObjectId = 14, Name = "CorruptedShadeL", CurrentWeapon = "CorruptedShadeLVacuum" },
    [15] = { ObjectId = 15, Name = "UnlistedMinion" },
  }
  fx.g.WeaponData = {
    ScreamerSwipe = { Projectile = "ScreamerSwipeProj" },
    ChronosScytheSlam = { Projectile = "ChronosSlamProj" },
    ChronosHeavySweep = { Damage = 55 },
    CorruptedShadeLVacuum = { Damage = 0 },
    FallbackClaw = { Damage = 14 },
  }
  fx.g.ProjectileData = {
    ScreamerSwipeProj = { Damage = 5 },
    ChronosSlamProj = { Damage = 40 },
    CorruptedShadeLVacuum = { Damage = 0 },
  }
  fx.g.EnemyData = {
    Screamer = { DefaultAIData = { ProjectileName = "ScreamerSwipeProj" } },
    Chronos = { DefaultAIData = { ProjectileName = "ChronosSlamProj" } },
  }

  local game = setmetatable({}, { __index = Route.methods })
  local function runMelee(srcKey, claimedWeapon, snapWeapon)
    local adj = Adjudicate.new({ roomInst = 3, simTick = 100 })
    adj.getEnemyAttackDamage = function(sk, w, pk, sjson, hint)
      return game:GetEnemyAttackBaseDamage(sk, w, pk, sjson or adj.sjson, hint)
    end
    adj:registerSeat(2, { seatGen = 1, isRemote = true, pose = { x = 0, y = 0 }, health = 200, maxHealth = 200 })
    adj:recordEnemySnapshot(100, { { id = srcKey, x = 20, y = 0, alive = true, currentWeapon = snapWeapon } })
    local pred = Predictor.new({ seat = 2 }); pred:setRoomContext(3, 1, 0); pred.viewTick = 100
    local msg = assert(pred:reportHurt({ sourceKey = srcKey, sourceActionSeq = 0, weaponName = claimedWeapon }))
    msg.env.viewTick = 100
    return adj:dispatch(2, msg, 101)
  end

  -- 4a. Screamer legitimate claim -> 5
  local r1 = runMelee(11, "ScreamerSwipe")
  eq(r1.accepted, true, "Screamer hurt accepted"); eq(r1.damage, 5, "Screamer damage == 5")

  -- 4b. Chronos legitimate claim -> 40
  local r2 = runMelee(12, "ChronosScytheSlam")
  eq(r2.accepted, true, "Chronos hurt accepted"); eq(r2.damage, 40, "Chronos damage == 40")

  -- 4c. Chronos with client default "EnemyWeapon" -> 40
  local r3 = runMelee(12, "EnemyWeapon")
  eq(r3.accepted, true, "Chronos default weapon hurt accepted"); eq(r3.damage, 40, "Chronos default damage == 40")

  -- 4d. Chronos with spoofed client claim "ScreamerSwipe" -> MUST STILL BE 40 (NEVER 5!)
  local r4 = runMelee(12, "ScreamerSwipe")
  eq(r4.accepted, true, "Chronos spoofed claim hurt accepted"); eq(r4.damage, 40, "Chronos spoofed claim still deals 40 (NOT 5!)")

  -- 4e. Live CurrentWeapon overrides EnemyData default (55 > 40) even when client spoofs ScreamerSwipe
  local r5 = runMelee(13, "ScreamerSwipe")
  eq(r5.accepted, true, "Chronos CurrentWeapon hurt accepted"); eq(r5.damage, 55, "live CurrentWeapon deals 55")

  -- 4f. Live CurrentWeapon with explicit Damage = 0 preserves 0 even if client claims ChronosScytheSlam (40)
  local r6 = runMelee(14, "ChronosScytheSlam")
  eq(r6.accepted, true, "zero-damage melee hurt accepted"); eq(r6.damage, 0, "authoritative zero-damage CurrentWeapon deals 0")

  -- 4g. Snapshot currentWeapon still authoritative even if enemy was already removed from ActiveEnemies
  fx.g.ActiveEnemies[99] = nil
  local r7 = runMelee(99, "ScreamerSwipe", "ChronosHeavySweep")
  eq(r7.accepted, true, "despawned-within-W_exist snapshot enemy hurt accepted")
  eq(r7.damage, 55, "recorded snapshot currentWeapon deals 55 even after ActiveEnemies removal")

  -- 4h. Unlisted enemy with no EnemyData/weapon falls back cleanly to WeaponData[weaponName]
  local r8 = runMelee(15, "FallbackClaw")
  eq(r8.accepted, true, "unlisted enemy fallback hurt accepted"); eq(r8.damage, 14, "fallback weaponName deals 14")

  -- 4i. Authoritative projectile (projKey ~= nil) spawned by Chronos resolves projectile (0), NOT Chronos melee (40)
  local projDmg = game:GetEnemyAttackBaseDamage(12, "CorruptedShadeLVacuum", "3:p1", nil)
  eq(projDmg, 0, "authoritative projectile damage takes precedence over caster melee default")
end)

-- ============================================================================
-- Test 5: Astra Major #4 — E_BOON_CHOOSE(reroll=true) Never Mis-Selects Boon
-- ============================================================================
runTest("5. Astra Major #4: E_BOON_CHOOSE(reroll=true) never falls into ChooseBoon when RerollBoon is absent, rolls back token, and invokes RerollBoon when present", function()
  local fx = makeEnv()
  local Session = fx.env.import("protocol/session.lua")
  local Game = fx.env.import("hack/game.lua")
  local Server = fx.env.import("authority/server.lua")
  local Messages = fx.env.import("protocol/messages.lua")
  local NetBudget = fx.env.import("protocol/net_budget.lua")
  local SteamTransport = fx.env.import("net/steam_transport.lua")
  local BinWire = fx.env.import("protocol/bin_wire.lua")

  local session = Session.new("serve", 4)
  local game = Game.new(session)
  game.map = "F_Combat01"
  game.roomLoad = {
    room = fx.g.CurrentRun.CurrentRoom, name = "F_Combat01", generation = 1,
    mapState = fx.g.SessionMapState, run = fx.g.CurrentRun, encounters = {}, encounterSerial = 0, id = 1,
  }

  local boonCalls = {}
  local activeBoonOffer = {
    op = "1/1/1",
    loot = "ZeusUpgrade",
    opts = { { n = "ZeusWeaponBoon" }, { n = "ZeusSpecialBoon" } },
  }
  function game:SeatBoons()
    return activeBoonOffer and { [1] = activeBoonOffer } or {}
  end
  function game:ChooseBoon(seat, choice, op)
    boonCalls[#boonCalls + 1] = { seat = seat, choice = choice, op = op }
    if op ~= "1/1/1" then return nil, "stale_op" end
    activeBoonOffer = nil
    return { id = 1, trait = choice }
  end
  -- Verify production Game now provides RerollBoon (W7-B), then locally disable it
  -- on this instance to test server.lua's defensive reroll_unavailable guard.
  ok(type(game.RerollBoon) == "function", "production Game provides RerollBoon (W7-B)")
  game.RerollBoon = false

  local now = 10.0
  local clock = function() return now end
  local pipe = makeSteamPipe()
  local server = assert(Server.liveSteam(pipe.serverApi, 0, game, clock))
  local _, c1 = pipe.connectClient("76561198000110001", SteamTransport, clock)
  c1:send("hello", Messages.hello("Alice", nil, 2, nil, BinWire.VERSION)); c1:flush()
  server:step(); c1:drain()

  local env1 = Messages.env(1, 1, 1, 0, server.tick, now)

  -- 5a. Send E_BOON_CHOOSE(opToken=77, choiceIdx=2, reroll=true) while RerollBoon is absent
  c1:send("E_BOON_CHOOSE", Messages.eBoonChoose(env1, { opToken = 77, choiceIdx = 2, reroll = true }), { lane = NetBudget.LANE_EVENT })
  c1:flush()
  now = now + NetBudget.SIM_DT; server:step()

  eq(#boonCalls, 0, "reroll=true NEVER fell through into ChooseBoon")
  ok(activeBoonOffer ~= nil, "active boon offer preserved unconsumed")
  local sawErr = false
  for _, it in ipairs(c1:drain()) do
    if it.kind == "error" and tostring(it.msg.reason):find("reroll_unavailable", 1, true) then
      sawErr = true
    end
  end
  ok(sawErr, "peer received explicit reroll_unavailable error")

  -- 5b. Wire Game:RerollBoon (as W7-B will provide) and verify reroll=true invokes RerollBoon strictly once
  -- (and can even reuse rolled-back opToken=77!)
  local rerollCalls = {}
  function game:RerollBoon(seat, op)
    rerollCalls[#rerollCalls + 1] = { seat = seat, op = op }
    return { op = "1/1/2" }
  end
  local rerollMsg = Messages.eBoonChoose(env1, { opToken = 77, choiceIdx = 2, reroll = true })
  c1:send("E_BOON_CHOOSE", rerollMsg, { lane = NetBudget.LANE_EVENT })
  c1:send("E_BOON_CHOOSE", rerollMsg, { lane = NetBudget.LANE_EVENT }) -- duplicate resend
  c1:flush()
  now = now + NetBudget.SIM_DT; server:step()
  eq(#rerollCalls, 1, "RerollBoon invoked strictly once (rolled-back opToken=77 reused, duplicate deduped)")
  eq(rerollCalls[1].op, "1/1/1", "RerollBoon received active offer op '1/1/1'")
  eq(#boonCalls, 0, "ChooseBoon still never called during reroll")

  -- 5c. Normal E_BOON_CHOOSE(reroll=false) selects boon cleanly
  c1:send("E_BOON_CHOOSE", Messages.eBoonChoose(env1, { opToken = 78, choiceIdx = 2, reroll = false }), { lane = NetBudget.LANE_EVENT })
  c1:flush()
  now = now + NetBudget.SIM_DT; server:step()
  eq(#boonCalls, 1, "normal E_BOON_CHOOSE invoked ChooseBoon once")
  eq(boonCalls[1].choice, "ZeusSpecialBoon", "normal E_BOON_CHOOSE selected ZeusSpecialBoon")
  eq(activeBoonOffer, nil, "offer consumed after normal choose")
end)

io.write(("\nW7-A Combat & Room Suite Summary: %d passed, %d failed\n"):format(passed, failed))
if failed > 0 then os.exit(1) end
