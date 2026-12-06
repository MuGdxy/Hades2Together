-- D137 v0.2.0 Wave-6A Authority Operations, Combat & State Machine Regression Suite.
-- Covers all 8 Round-3 Astra (#1, #2, #3, #4, #7) & Opus (M-1, M-2, M-3) defects
-- end-to-end with REAL production modules and REAL retail Hades II scripts
-- (CombatLogic.lua, StoreLogic.lua, SurfaceShopLogic.lua).

local SCRIPTS_DIR = arg[1] or [[C:\Program Files (x86)\Steam\steamapps\common\Hades II\Content\Scripts]]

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

local function makeEnv(customGame)
  local calls = {}
  local callCounts = {}
  local function record(name, args)
    calls[#calls + 1] = { name = name, args = args }
    callCounts[name] = (callCounts[name] or 0) + 1
  end

  local positions = { [40000] = { X = 100, Y = 200 } }
  local angles = { [40000] = 0 }
  local nextProj = 900

  local rawGame = customGame
  if not rawGame then
    rawGame = {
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
    function rawGame.AddTraitToHero(args)
      local hero = rawGame.CurrentRun and rawGame.CurrentRun.Hero
      if type(hero) ~= "table" or type(args) ~= "table" then return nil end
      local tr = args.TraitData or { Name = args.TraitName, Rarity = args.Rarity }
      tr.Name = tr.Name or args.TraitName
      hero.Traits = hero.Traits or {}
      hero.Traits[#hero.Traits + 1] = tr
      hero.TraitDictionary = hero.TraitDictionary or {}
      hero.TraitDictionary[tr.Name] = hero.TraitDictionary[tr.Name] or {}
      hero.TraitDictionary[tr.Name][#hero.TraitDictionary[tr.Name] + 1] = tr
      return tr
    end
  end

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

local function loadRetailFunction(file, fnName, targetEnv)
  local f = assert(io.open(SCRIPTS_DIR .. "/" .. file, "r"))
  local src = f:read("*a")
  f:close()
  local a = assert(src:find("function " .. fnName .. "%("), "cannot find " .. fnName .. " in " .. file)
  local b = src:find("\nfunction ", a + 1)
  local chunk = b and src:sub(a, b - 1) or src:sub(a)
  assert(load(chunk, "retail-" .. fnName, "t", targetEnv))()
end

-- ============================================================================
-- Test 1: Astra Blocker #1 — Authority Room-Transition Ordering Before poll() & pending
-- ============================================================================
runTest("1. Astra Blocker #1: late old-room E_POSE rejected with zero Teleport side-effect & new-room spawn anchor preserved", function()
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
  c1:send(Messages.hello("P1", nil, 2, nil, BinWire.VERSION)); c1:flush()
  local _, c2 = pipe.connectClient("76561198000060002", SteamTransport, clock)
  c2:send(Messages.hello("P2", nil, 2, nil, BinWire.VERSION)); c2:flush()
  server:poll()
  fx.registerGuestHero(game, 2, guestHero, 1500, 300)

  server:step()
  eq(server.adjudicate.roomInst, 10, "room 10 active")
  eq(server.adjudicate:getSeat(2).pose.x, 1500, "room 10 pose.x == 1500")
  c1:drain(); c2:drain()

  -- Transition authority to room 11 with new spawn (200, 900)
  fx.g.SessionState.MapLoads = 11
  fx.g.CurrentRun.CurrentRoom = {
    Name = "F_Combat02", Flipped = false, ExitsUnlocked = false,
    Encounter = { Name = "GeneratedF02", Completed = false, Spawns = {} },
  }
  game.map = "F_Combat02"
  game.roomLoad = {
    room = fx.g.CurrentRun.CurrentRoom, name = "F_Combat02", generation = 11,
    mapState = fx.g.SessionMapState, run = fx.g.CurrentRun, encounters = {}, encounterSerial = 0, id = 11,
  }
  fx.registerGuestHero(game, 2, guestHero, 200, 900)

  -- In-flight late room-10 E_POSE(1501, 300), stale room-10 E_ROOM_READY, and valid room-11 E_ROOM_READY!
  local tpBefore = fx.callCounts.Teleport or 0
  local latePose = Messages.ePose(Messages.env(2, 1, 10, 0, server.tick, now), {
    x = 1501, y = 300, z = 0, vx = 0, vy = 0, vz = 0, aimAngle = 0, mode = "walk", ackSnapTick = server.tick,
  })
  c2:send(latePose, { lane = NetBudget.LANE_SNAPSHOT })
  c2:send(Messages.eRoomReady(Messages.env(2, 1, 10, 0, server.tick, now)), { lane = NetBudget.LANE_EVENT })
  c2:send(Messages.eRoomReady(Messages.env(2, 1, 11, 1, server.tick, now)), { lane = NetBudget.LANE_EVENT })
  c2:flush()

  now = now + NetBudget.SIM_DT
  server:step()

  eq(server.adjudicate.roomInst, 11, "adjudicator transitioned to room 11 BEFORE poll/pending")
  eq(server.adjudicate.stats.poseAccepted, 0, "late room-10 E_POSE strictly rejected (poseAccepted == 0)")
  eq(fx.callCounts.Teleport or 0, tpBefore, "late room-10 E_POSE caused ZERO Teleport side-effects")
  eq(fx.positions[guestHero.ObjectId].X, 200, "authority guest hero X preserved at 200")
  eq(fx.positions[guestHero.ObjectId].Y, 900, "authority guest hero Y preserved at 900")
  eq(server.adjudicate:getSeat(2).pose.x, 200, "adjudicate seat 2 anchor X == 200")
  eq(server.adjudicate:getSeat(2).pose.y, 900, "adjudicate seat 2 anchor Y == 900")
  eq(server.adjudicate:getSeat(2).tpEpoch, 1, "tpEpoch bumped once to 1")
  eq(#roomReadyHits, 1, "only room-11 E_ROOM_READY released room barrier (stale room-10 rejected)")
  eq(roomReadyHits[1].inst, 11, "accepted E_ROOM_READY belonged to room 11")

  -- Reconcile anchor and send first valid room-11 E_POSE -> accepted cleanly!
  local items = c2:drain()
  local anchorPose = nil
  for _, it in ipairs(items) do
    if it.kind == "E_POSE" and it.msg.env.roomInst == 11 then anchorPose = it.msg end
  end
  ok(anchorPose ~= nil, "received room-11 Lane 0 E_POSE anchor")
  eq(anchorPose.x, 200, "anchor x == 200")
  eq(anchorPose.y, 900, "anchor y == 900")

  local pred = Predictor.new({ seat = 2 })
  pred:reconcileTeleport(anchorPose, anchorPose.env.tpEpoch)
  local intent = Phi.empty(); intent.move = { x = 0.25, y = 0 }
  local firstPose = pred:step(intent, 1 / 30).pose
  firstPose.env.viewTick = server.tick
  c2:send(firstPose, { lane = NetBudget.LANE_SNAPSHOT }); c2:flush()

  now = now + NetBudget.SIM_DT
  server:step()
  eq(server.adjudicate.stats.poseAccepted, 1, "first legal room-11 E_POSE accepted")
  ok(fx.positions[guestHero.ObjectId].X > 200 and fx.positions[guestHero.ObjectId].X < 215, "guest hero moved cleanly from 200")
end)

-- ============================================================================
-- Test 2: Astra Blocker #2 — Cross-Room Projectile Tombstones (3:p7/907 vs 4:p7/914)
-- ============================================================================
runTest("2. Astra Blocker #2: room transition resets tombstones & consumedHurtKeys so 4:p7/914 never hits 3:p7/907", function()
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
  fx.g.SessionState.MapLoads = 3
  game.map = "F_Combat01"
  game.roomLoad = {
    room = fx.g.CurrentRun.CurrentRoom, name = "F_Combat01", generation = 3,
    mapState = fx.g.SessionMapState, run = fx.g.CurrentRun, encounters = {}, encounterSerial = 0, id = 3,
  }
  fx.g.ActiveEnemies[601] = { ObjectId = 601, Name = "Brawler", Health = 200, MaxHealth = 200 }
  fx.positions[601] = { X = 300, Y = 200 }

  local guestHero = {
    ObjectId = 1000002, Name = "_PlayerUnit", Health = 100, MaxHealth = 100,
    Traits = {}, TraitDictionary = {}, InvulnerableFlags = {}, UntargetableFlags = {}, PhasingFlags = {},
  }

  local now = 20.0
  local clock = function() return now end
  local pipe = makeSteamPipe()
  local server = assert(Server.liveSteam(pipe.serverApi, 0, game, clock))

  local _, c1 = pipe.connectClient("76561198000070001", SteamTransport, clock)
  c1:send(Messages.hello("P1", nil, 2, nil, BinWire.VERSION)); c1:flush()
  local _, c2 = pipe.connectClient("76561198000070002", SteamTransport, clock)
  c2:send(Messages.hello("P2", nil, 2, nil, BinWire.VERSION)); c2:flush()
  server:poll()
  fx.registerGuestHero(game, 2, guestHero, 220, 200)
  server:step(); c1:drain(); c2:drain()

  -- Room 3: spawn 7 enemy projectiles -> 3:p7 (native 907)
  local id3
  for _ = 1, 7 do
    id3 = fx.g.CreateProjectileFromUnit({ Name = "BrawlerShot", Id = 601, Angle = 180, LocationX = 220, LocationY = 200 })
  end
  eq(id3, 907, "room 3 7th native id == 907")
  now = now + NetBudget.SIM_DT; server:step()
  local tomb3 = server.adjudicate.projTrapTombstones[7]
  eq(tomb3.wireKey, "3:p7", "room 3 tombstone wireKey == '3:p7'")
  eq(tomb3.roomInst, 3, "room 3 tombstone roomInst == 3")
  eq(tomb3.nativeObjectId, 907, "room 3 tombstone nativeObjectId == 907")

  local function lastExpireId()
    for i = #fx.calls, 1, -1 do
      if fx.calls[i].name == "ExpireProjectiles" then
        return fx.calls[i].args and fx.calls[i].args.Id
      end
    end
    return nil
  end

  local r3Hit = server.adjudicate:handleHurt(Messages.eHurt(Messages.env(2, 1, 3, 0, server.tick, now), {
    hurtId = 1, producer = "client", sourceKey = 601, sourceActionSeq = tomb3.sourceActionSeq,
    projKey = 7, subHitIdx = 0, weaponName = "BrawlerShot", heroPos = { x = 220, y = 200 },
  }), server.tick)
  eq(r3Hit.accepted, true, "room 3 3:p7 legal hit accepted")
  eq(tomb3.destroyed, true, "room 3 3:p7 marked destroyed")
  eq(lastExpireId(), 907, "room 3 expired native ID 907")

  -- Transition to room 4!
  fx.g.SessionState.MapLoads = 4
  fx.g.CurrentRun.CurrentRoom = { Name = "F_Combat02", Flipped = false, Encounter = { Name = "GeneratedF02", Completed = false, Spawns = {} } }
  game.map = "F_Combat02"
  game.roomLoad = {
    room = fx.g.CurrentRun.CurrentRoom, name = "F_Combat02", generation = 4,
    mapState = fx.g.SessionMapState, run = fx.g.CurrentRun, encounters = {}, encounterSerial = 0, id = 4,
  }
  now = now + NetBudget.SIM_DT; server:step()
  eq(server.adjudicate.roomInst, 4, "room transitioned to 4")
  eq(server.adjudicate.projTrapTombstones[7], nil, "room 3 tombstone cleared on room change")

  -- Room 4: spawn 7 enemy projectiles -> 4:p7 (native 914)
  local id4
  for _ = 1, 7 do
    id4 = fx.g.CreateProjectileFromUnit({ Name = "BrawlerShot", Id = 601, Angle = 180, LocationX = 220, LocationY = 200 })
  end
  eq(id4, 914, "room 4 7th native id == 914")
  now = now + NetBudget.SIM_DT; server:step()
  local tomb4 = server.adjudicate.projTrapTombstones[7]
  ok(tomb4 ~= nil, "room 4 tombstone registered under key 7")
  eq(tomb4.wireKey, "4:p7", "room 4 tombstone wireKey == '4:p7'")
  eq(tomb4.roomInst, 4, "room 4 tombstone roomInst == 4")
  eq(tomb4.nativeObjectId, 914, "room 4 tombstone nativeObjectId == 914")
  eq(tomb4.destroyed, false, "room 4 tombstone starts unconsumed")

  local r4Hit = server.adjudicate:handleHurt(Messages.eHurt(Messages.env(2, 1, 4, server.adjudicate:getSeat(2).tpEpoch, server.tick, now), {
    hurtId = 2, producer = "client", sourceKey = 601, sourceActionSeq = tomb4.sourceActionSeq,
    projKey = 7, subHitIdx = 0, weaponName = "BrawlerShot", heroPos = { x = 220, y = 200 },
  }), server.tick)
  eq(r4Hit.accepted, true, "room 4 4:p7 legal hit accepted for same seat 2 (no stale duplicate_hurt!)")
  eq(lastExpireId(), 914, "room 4 expired exact native ID 914 (NOT 907!)")

  -- Second seat on consumed non-piercing 4:p7 -> proj_consumed!
  local r4Dup = server.adjudicate:handleHurt(Messages.eHurt(Messages.env(1, 1, 4, server.adjudicate:getSeat(1).tpEpoch, server.tick, now), {
    hurtId = 3, producer = "client", sourceKey = 601, sourceActionSeq = tomb4.sourceActionSeq,
    projKey = 7, subHitIdx = 1, weaponName = "BrawlerShot", heroPos = { x = 100, y = 200 },
  }), server.tick)
  eq(r4Dup.accepted, false, "second seat rejected on consumed 4:p7")
  eq(r4Dup.reason, "proj_consumed", "second seat reject reason == proj_consumed")
end)

-- ============================================================================
-- Test 3: Opus Blocker M-1 — Real Authoritative Enemy Attack Damage Lookup
-- ============================================================================
runTest("3. Opus Blocker M-1: E_HURT melee/AOE and projectiles look up real WeaponData/ProjectileData/GetProjectileProperty damage (never constant 10)", function()
  local fx = makeEnv()
  local Session = fx.env.import("protocol/session.lua")
  local Game = fx.env.import("hack/game.lua")
  local Server = fx.env.import("authority/server.lua")
  local Predictor = fx.env.import("client/predictor.lua")
  local Messages = fx.env.import("protocol/messages.lua")
  local NetBudget = fx.env.import("protocol/net_budget.lua")
  local SteamTransport = fx.env.import("net/steam_transport.lua")
  local BinWire = fx.env.import("protocol/bin_wire.lua")

  fx.g.WeaponData.ScreamerSwipe = { Name = "ScreamerSwipe", Damage = 6 }
  fx.g.WeaponData.ChronosScytheSlam = { Name = "ChronosScytheSlam", AIData = { ProjectileName = "ChronosScytheSlamProj" } }
  fx.g.ProjectileData.ChronosScytheSlamProj = { Name = "ChronosScytheSlamProj", Damage = 45 }
  fx.g.ProjectileData.BrawlerHeavyBolt = { Name = "BrawlerHeavyBolt", Damage = 24 }

  -- Active enemy 603 has live GetProjectileProperty override = 31
  fx.g.GetProjectileProperty = function(args)
    if args and args.Id == 603 and args.WeaponName == "TyphonBeam" and args.Property == "Damage" then
      return 31
    end
    return nil
  end

  fx.g.ActiveEnemies[601] = { ObjectId = 601, Name = "Screamer", Health = 100, MaxHealth = 100 }
  fx.g.ActiveEnemies[602] = { ObjectId = 602, Name = "Chronos", Health = 5000, MaxHealth = 5000 }
  fx.g.ActiveEnemies[603] = { ObjectId = 603, Name = "Typhon", Health = 8000, MaxHealth = 8000 }
  fx.positions[601] = { X = 230, Y = 200 }
  fx.positions[602] = { X = 240, Y = 200 }
  fx.positions[603] = { X = 250, Y = 200 }

  local session = Session.new("serve", 4)
  local game = Game.new(session)
  game.map = "F_Combat01"
  game.roomLoad = {
    room = fx.g.CurrentRun.CurrentRoom, name = "F_Combat01", generation = 1,
    mapState = fx.g.SessionMapState, run = fx.g.CurrentRun, encounters = {}, encounterSerial = 0, id = 1,
  }
  local guestHero = {
    ObjectId = 1000002, Name = "_PlayerUnit", Health = 200, MaxHealth = 200,
    Traits = {}, TraitDictionary = {}, InvulnerableFlags = {}, UntargetableFlags = {}, PhasingFlags = {},
  }

  local now = 10.0
  local clock = function() return now end
  local pipe = makeSteamPipe()
  local server = assert(Server.liveSteam(pipe.serverApi, 0, game, clock))
  local _, c1 = pipe.connectClient("76561198000080001", SteamTransport, clock)
  c1:send(Messages.hello("P1", nil, 2, nil, BinWire.VERSION)); c1:flush()
  local _, c2 = pipe.connectClient("76561198000080002", SteamTransport, clock)
  c2:send(Messages.hello("P2", nil, 2, nil, BinWire.VERSION)); c2:flush()
  server:poll()
  fx.registerGuestHero(game, 2, guestHero, 220, 200)
  server:step(); c1:drain(); c2:drain()

  local pred = Predictor.new({ seat = 2 })
  pred:setRoomContext(1, 1, 0)
  pred.viewTick = server.tick

  -- 1. ScreamerSwipe -> 6 damage (from WeaponData)
  local m1 = assert(pred:reportHurt({ sourceKey = 601, sourceActionSeq = 0, weaponName = "ScreamerSwipe" }))
  m1.env.viewTick = server.tick
  c2:send(m1, { lane = NetBudget.LANE_EVENT }); c2:flush()
  now = now + NetBudget.SIM_DT; server:step()
  eq(guestHero.Health, 194, "ScreamerSwipe dealt real 6 dmg (200 -> 194, NOT 10!)")

  -- 2. ChronosScytheSlam -> 45 damage (from WeaponData.AIData.ProjectileName -> ProjectileData)
  local m2 = assert(pred:reportHurt({ sourceKey = 602, sourceActionSeq = 0, weaponName = "ChronosScytheSlam" }))
  m2.env.viewTick = server.tick
  c2:send(m2, { lane = NetBudget.LANE_EVENT }); c2:flush()
  now = now + NetBudget.SIM_DT; server:step()
  eq(guestHero.Health, 149, "ChronosScytheSlam dealt real 45 dmg (194 -> 149, NOT 10!)")

  -- 3. TyphonBeam -> 31 damage (from live GetProjectileProperty on active enemy 603)
  local m3 = assert(pred:reportHurt({ sourceKey = 603, sourceActionSeq = 0, weaponName = "TyphonBeam" }))
  m3.env.viewTick = server.tick
  c2:send(m3, { lane = NetBudget.LANE_EVENT }); c2:flush()
  now = now + NetBudget.SIM_DT; server:step()
  eq(guestHero.Health, 118, "TyphonBeam dealt live GetProjectileProperty 31 dmg (149 -> 118)")

  -- 4. Projectile tombstone registered via stepAdjudicateThreats looks up ProjectileData (24 dmg!)
  fx.g.CreateProjectileFromUnit({ Name = "BrawlerHeavyBolt", Id = 601, Angle = 180, LocationX = 220, LocationY = 200 })
  now = now + NetBudget.SIM_DT; server:step()
  local tomb = server.adjudicate.projTrapTombstones[1]
  ok(tomb ~= nil, "BrawlerHeavyBolt tombstone registered")
  eq(tomb.damage, 24, "tombstone resolved real ProjectileData damage == 24 (NOT 10!)")
  local m4 = Messages.eHurt(Messages.env(2, 1, 1, 0, server.tick, now), {
    hurtId = 4, producer = "client", sourceKey = 601, sourceActionSeq = tomb.sourceActionSeq,
    projKey = 1, subHitIdx = 0, weaponName = "BrawlerHeavyBolt", heroPos = { x = 220, y = 200 },
  })
  c2:send(m4, { lane = NetBudget.LANE_EVENT }); c2:flush()
  now = now + NetBudget.SIM_DT; server:step()
  eq(guestHero.Health, 94, "BrawlerHeavyBolt E_HURT dealt real 24 dmg (118 -> 94)")

  -- 5. Unknown weapon with no data in any authoritative table falls back cleanly to 10
  local m5 = assert(pred:reportHurt({ sourceKey = 601, sourceActionSeq = 0, subHitIdx = 1, weaponName = "UnknownFallbackClaw" }))
  m5.env.viewTick = server.tick
  c2:send(m5, { lane = NetBudget.LANE_EVENT }); c2:flush()
  now = now + NetBudget.SIM_DT; server:step()
  eq(guestHero.Health, 84, "genuinely unknown enemy weapon falls back to 10 (94 -> 84)")
end)

-- ============================================================================
-- Test 4: Opus Major M-2 — Scoped Remote Enemy Damage Suppression (Preserve Procs/DoT)
-- ============================================================================
runTest("4. Opus Major M-2: native suppression only targets active direct weapon fire; Zeus/Hestia/Artemis/DoT/revenge apply 1x natively", function()
  local fx = makeEnv()
  local Session = fx.env.import("protocol/session.lua")
  local Down = fx.env.import("hack/down.lua")
  local Adjudicate = fx.env.import("authority/adjudicate.lua")
  local Messages = fx.env.import("protocol/messages.lua")

  local session = Session.new("serve", 4)
  assert(Session.join(session, "host", 1, 0) == 1)
  assert(Session.join(session, "guest", 2, 0) == 2)
  local guestHero = { ObjectId = 77, Name = "_PlayerUnit" }
  local adj = Adjudicate.new({ roomInst = 3, simTick = 10 })
  adj:registerSeat(2, { seatGen = 1, isRemote = true })
  local game = { session = session, adjudicate = adj, SeatHero = function(_, s) return s == 2 and guestHero or nil end }
  local stock = { SessionMapState = {} }
  local enemy = { ObjectId = 500, Name = "Screamer", Health = 300, MaxHealth = 300 }
  local function original(victim, args) victim.Health = victim.Health - (args.DamageAmount or 0); return true end

  -- Register an active direct fire instance for seat 2: WeaponStaffSwing -> ProjectileStaffSwing
  local fireMsg = Messages.eAtkFire(Messages.env(2, 1, 3, 0, 10, 1.0), {
    actionId = 1, weaponName = "WeaponStaffSwing", origin = { x = 0, y = 0, z = 0 }, aimAngle = 0,
  })
  local fireRes = adj:handleAtkFire(fireMsg, 10, { sourceProjectile = "ProjectileStaffSwing" })
  eq(fireRes.accepted, true, "WeaponStaffSwing E_ATK_FIRE accepted")

  -- 4a. Direct matching weapon hit MUST be suppressed (handled 1x via E_HIT)
  local hpBefore = enemy.Health
  Down.damage(game, stock, original, enemy, {
    AttackerTable = guestHero, SourceWeapon = "WeaponStaffSwing", SourceProjectile = "ProjectileStaffSwing1", DamageAmount = 20,
  })
  eq(enemy.Health, hpBefore, "direct active WeaponStaffSwing hit suppressed natively")

  -- 4b. Zeus boon bolt proc -> MUST apply natively!
  Down.damage(game, stock, original, enemy, {
    AttackerTable = guestHero, SourceProjectile = "ZeusOnHitStrike", DamageAmount = 30,
  })
  eq(enemy.Health, 270, "Zeus boon bolt proc applied 30 natively (300 -> 270)")

  -- 4c. Zeus proc even if SourceWeapon was forwarded -> distinct SourceProjectile still preserved!
  Down.damage(game, stock, original, enemy, {
    AttackerTable = guestHero, SourceWeapon = "WeaponStaffSwing", SourceProjectile = "ZeusOnHitStrike", DamageAmount = 30,
  })
  eq(enemy.Health, 240, "Zeus proc with forwarded SourceWeapon still applied 30 natively (270 -> 240)")

  -- 4d. Hestia burn DoT tick -> MUST apply natively!
  Down.damage(game, stock, original, enemy, {
    AttackerTable = guestHero, EffectName = "BurnEffect", DamageAmount = 6,
  })
  eq(enemy.Health, 234, "Hestia burn DoT applied 6 natively (240 -> 234)")

  -- 4e. Effect damage flagged with IsEffectDamage=true -> NEVER suppressed even with SourceWeapon!
  Down.damage(game, stock, original, enemy, {
    AttackerTable = guestHero, SourceWeapon = "WeaponStaffSwing", IsEffectDamage = true, DamageAmount = 8,
  })
  eq(enemy.Health, 226, "IsEffectDamage=true preserved natively (234 -> 226)")

  -- 4f. Artemis crit volley proc (AttackerId only) -> MUST apply natively!
  Down.damage(game, stock, original, enemy, {
    AttackerId = 77, SourceProjectile = "ArtemisCastVolley", DamageAmount = 15,
  })
  eq(enemy.Health, 211, "Artemis crit volley proc applied 15 natively (226 -> 211)")

  -- 4g. Sustained authority weapon (WeaponCastArm) -> NEVER suppressed!
  local castFire = Messages.eAtkFire(Messages.env(2, 1, 3, 0, 11, 1.1), {
    actionId = 2, weaponName = "WeaponCastArm", origin = { x = 0, y = 0, z = 0 }, aimAngle = 0,
  })
  eq(adj:handleAtkFire(castFire, 11, { sourceProjectile = "ProjectileCast" }).accepted, true, "WeaponCastArm accepted")
  Down.damage(game, stock, original, enemy, {
    AttackerTable = guestHero, SourceWeapon = "WeaponCastArm", SourceProjectile = "ProjectileCast", DamageAmount = 12,
  })
  eq(enemy.Health, 199, "sustained WeaponCastArm applied 12 natively (211 -> 199)")
end)

-- ============================================================================
-- Test 5: Opus Major M-3 — LobLifetimeDamageTrait Strictly 1.5x with REAL Retail CombatLogic.lua
-- ============================================================================
runTest("5. Opus Major M-3: LobLifetimeDamageTrait applies strictly 1.5x (NEVER 2.25x) through REAL retail CombatLogic.lua Damage", function()
  local function noop() end
  local loading = true
  local function auto()
    return setmetatable({}, { __index = function(t, k) local v = auto(); rawset(t, k, v); return v end })
  end
  local stock = setmetatable({}, {
    __index = function(t, key)
      if key:match("^On%u") then return noop end
      if _G[key] ~= nil then return _G[key] end
      if loading and key:match("^%u") then local v = auto(); rawset(t, key, v); return v end
    end,
  })
  stock._G, stock.Import = stock, noop
  stock.Color = setmetatable({}, { __index = function() return {} end })
  stock.TraitData, stock.TraitSetData, stock.LootData = {}, {}, { TrialUpgrade = { PermanentTraits = {} } }
  stock.ToLookup = function(list)
    local lookup = {}
    for _, value in ipairs(list) do lookup[value] = true end
    return lookup
  end
  for _, script in ipairs({ "UtilityLogic", "EventLogic", "WeaponSets", "WeaponLogic", "TraitLogic",
      "CombatLogic", "RunLogic", "HeroData" }) do
    assert(loadfile(SCRIPTS_DIR .. "/" .. script .. ".lua", "t", stock))()
  end
  loading = false

  ok(type(stock.Damage) == "function" and type(stock.CalculateDamageMultipliers) == "function",
    "retail CombatLogic.lua Damage & CalculateDamageMultipliers loaded")

  stock.MetaUpgradeData = { EnemyDamageShrineUpgrade = { ChangeValue = 1 } }
  stock.ConfigOptionCache = { DamageMultiplier = 1.0, DamageTakenMultiplier = 1.0, EasyMode = false }
  stock.SessionState = { MapLoads = 1, GlobalCooldowns = {}, GlobalCounts = {} }
  stock.SessionMapState = {
    HandlingDeath = false, DeferredObstacleInitializationFinished = true,
    FirstHitRecord = {}, ExProjectileIds = {}, DashVolleys = {}, AmmoVolleys = {},
    PulseAmmoVolleys = {}, SummonFirstHitRecord = {}, ConsecutiveMoonBeamHits = {},
    LobGunSpecialHits = {}, DoubleStrikeProjectiles = {}, PresentationQueue = {},
    SpellUsed = false,
  }
  stock.MapState = { SpellSummons = {}, ActiveObstacles = {}, OfferedExitDoors = {} }
  stock.GameState = {
    DamageDealtByHeroRecord = {}, DamageDealtByEnemiesRecord = {},
    DamageDealtByCharmedEnemiesRecord = {}, DamageTakenFromRecord = {},
    WeaponsUnlocked = {}, WeaponsTouched = {},
  }
  stock.ScreenState = { ActiveObjectives = {} }
  stock.FrameState = { DeferredDamagePresentation = {} }
  stock.WeaponData = { WeaponLob = { Name = "WeaponLob", Projectile = "ProjectileLob" } }
  stock.ProjectileData = { ProjectileLob = { Name = "ProjectileLob", Damage = 40 } }
  stock.EffectData = {}
  stock.UnitSets = { PlayerSummons = {} }
  stock.RandomChance = function() return false end
  stock.IsScreenOpen = function() return false end
  stock.IsCharmed = function() return false end
  stock.IsExWeapon = function() return false end
  for _, name in ipairs({ "GenericDamagePresentation", "CreateHealthBar", "UpdateHealthBar", "SetAnimation",
      "DamagePresentation", "ArmorDamagePresentation", "SpecialHitPresentation", "DisplayDamageText",
      "CheckOnDamagedPowers", "OnHealthBufferDamage", "TriggerCooldown", "PlaySound", "CreateAnimation",
      "Shake", "PlayVoiceLines", "thread", "resume", "DebugAssert", "CheckComboPowers", "RecordDamage",
      "CheckOnDamageEnemyPowers", "UpdateHealthUI" }) do
    stock[name] = noop
  end

  local hostHero = stock.CreateNewHero(nil, { WeaponName = "WeaponLob" })
  local guestHero = stock.CreateNewHero(nil, { WeaponName = "WeaponLob" })
  hostHero.ObjectId, guestHero.ObjectId = 40000, 1000002
  for _, hero in ipairs({ hostHero, guestHero }) do
    for key in pairs(stock.PreCacheTraitValues or {}) do
      hero.HeroTraitValuesCache[key] = hero.HeroTraitValuesCache[key] or {}
    end
    hero.HeroTraitValuesCache.OnDamageEnemyFunction = hero.HeroTraitValuesCache.OnDamageEnemyFunction or {}
    hero.InvulnerableFlags, hero.UntargetableFlags, hero.ImmuneToForceFlags, hero.PhasingFlags = {}, {}, {}, {}
  end

  -- Equip retail LobLifetimeDamageTrait (LifetimeNonExMultiplier = 0.50 -> 1.5x at LifetimeFraction = 1.0)!
  guestHero.Traits = { { Name = "LobLifetimeDamageTrait" } }
  guestHero.TraitDictionary = { LobLifetimeDamageTrait = { guestHero.Traits[1] } }
  guestHero.OutgoingDamageModifiers = {
    {
      Name = "LobLifetimeDamageTrait",
      ValidWeapons = { "WeaponLob" },
      ValidWeaponsLookup = { WeaponLob = true },
      LifetimeNonExMultiplier = 0.50,
    },
  }

  local room = { Name = "F_Combat01", Encounter = {} }
  stock.CurrentRun = {
    Hero = hostHero,
    CurrentRoom = room,
    DamageDealtByHeroRecord = {},
    DamageDealtByEnemiesRecord = {},
    DamageDealtByCharmedEnemiesRecord = {},
    DamageTakenFromRecord = {},
    TotalDamageTaken = 0,
  }
  local enemy = { ObjectId = 601, Name = "Brawler", Health = 200, MaxHealth = 200, IncomingDamageModifiers = {} }
  stock.ActiveEnemies = { [601] = enemy }

  local fx = makeEnv(stock)
  local Session = fx.env.import("protocol/session.lua")
  local Game = fx.env.import("hack/game.lua")
  local Adjudicate = fx.env.import("authority/adjudicate.lua")
  local Server = fx.env.import("authority/server.lua")
  local Messages = fx.env.import("protocol/messages.lua")

  local session = Session.new("serve", 4)
  assert(Session.join(session, "Host", 1, 0) == 1)
  assert(Session.join(session, "Guest", 2, 0) == 2)
  local game = Game.new(session)
  game.map = "F_Combat01"
  game.roomLoad = { room = room, name = "F_Combat01", generation = 1, mapState = stock.SessionMapState, run = stock.CurrentRun, encounters = {}, encounterSerial = 0, id = 1 }
  fx.registerGuestHero(game, 2, guestHero, 100, 200)

  local adj = Adjudicate.new({ roomInst = 1, simTick = 10 })
  adj:registerSeat(2, { seatGen = 1, isRemote = true, traits = { "LobLifetimeDamageTrait" } })
  adj:recordEnemySnapshot(10, { { id = 601, x = 200, y = 200, alive = true } })
  local srvStub = setmetatable({ game = game, session = session, adjudicate = adj }, Server)
  srvStub:bindAdjudicateCallbacks(adj, true)

  local fireRes = adj:handleAtkFire(Messages.eAtkFire(Messages.env(2, 1, 1, 0, 10, 1.0), {
    actionId = 1, weaponName = "WeaponLob", origin = { x = 100, y = 200, z = 0 }, aimAngle = 0,
  }), 10)
  eq(fireRes.accepted, true, "WeaponLob fire accepted")
  local lobBase = fireRes.effectiveBaseDamage
  ok(lobBase > 0, "WeaponLob base damage > 0 (got " .. tostring(lobBase) .. ")")

  -- LifetimeFraction = 1.0 -> MUST be strictly lobBase * 1.5 (NEVER lobBase * 2.25!)
  local hit1 = adj:handleHit(Messages.eHit(Messages.env(2, 1, 1, 0, 10, 1.1), {
    attackId = 1, hitSeq = 1, targetKey = 601, targetPos = { x = 200, y = 200 },
    weaponName = "WeaponLob", sourceProjectile = "ProjectileLob",
  }), 10, { lifetimeFraction = 1.0 })
  eq(hit1.accepted, true, "WeaponLob hit 1 accepted")
  eq(hit1.damage, lobBase * 1.5, "adjudicate damage == lobBase * 1.5 (1.5x)")
  eq(hit1.lifetimeMultiplierApplied, true, "lifetimeMultiplierApplied flagged true")
  eq(enemy.Health, 200 - lobBase * 1.5, "REAL retail Damage applied strictly 1.5x (NEVER 2.25x!)")

  -- LifetimeFraction = 0.5 -> MUST be strictly round(lobBase * 1.25) (NEVER round(lobBase * 1.5625)!)
  local hit2 = adj:handleHit(Messages.eHit(Messages.env(2, 1, 1, 0, 10, 1.2), {
    attackId = 1, hitSeq = 2, targetKey = 601, targetPos = { x = 200, y = 200 },
    weaponName = "WeaponLob", sourceProjectile = "ProjectileLob",
  }), 10, { lifetimeFraction = 0.5 })
  eq(hit2.accepted, true, "WeaponLob hit 2 accepted")
  eq(hit2.damage, lobBase * 1.25, "adjudicate damage == lobBase * 1.25 (1.25x)")
  local expectedRoundedHit2 = math.floor(lobBase * 1.25 + 0.5)
  eq(enemy.Health, 200 - lobBase * 1.5 - expectedRoundedHit2, "REAL retail Damage applied strictly round(1.25x) (NEVER 1.5625x!)")
end)

-- ============================================================================
-- Test 6: Astra Blocker #3 — Headless Well Reroll with REAL Retail StoreLogic.lua
-- ============================================================================
runTest("6. Astra Blocker #3: headless well reroll never crashes DestroyStoreButtons(nil), preserves purchased slots, rolls back on failure, deduplicates resends", function()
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

  -- Load REAL retail RerollStore & DestroyStoreButtons from Content/Scripts/StoreLogic.lua!
  local stock = setmetatable({
    CurrentRun = fx.g.CurrentRun,
    IsEmpty = function(t) return type(t) ~= "table" or next(t) == nil end,
  }, { __index = _G })
  loadRetailFunction("StoreLogic.lua", "RerollStore", stock)
  loadRetailFunction("StoreLogic.lua", "DestroyStoreButtons", stock)
  fx.g.RerollStore = stock.RerollStore

  fx.g.CurrentRun.NumRerolls = 2
  fx.g.CurrentRun.CurrentRoom.Store = {
    StoreOptions = {
      [1] = { Name = "OldItemA", Type = "Consumable" },
      [2] = { Name = "OldItemB", Type = "Consumable" },
    },
  }

  local now = 10.0
  local clock = function() return now end
  local pipe = makeSteamPipe()
  local server = assert(Server.liveSteam(pipe.serverApi, 0, game, clock))
  local _, c1 = pipe.connectClient("76561198000090001", SteamTransport, clock)
  c1:send(Messages.hello("Alice", nil, 2, nil, BinWire.VERSION)); c1:flush()
  server:step(); c1:drain()

  local env1 = Messages.env(1, 1, 1, 0, server.tick, now)

  -- Part A: Partial retail sandbox (RerollStore fails because StoreData/FillInShopOptions missing):
  -- MUST NOT crash server:step(), MUST NOT consume NumRerolls, and MUST roll back opToken=10!
  local failReroll = Messages.eShopOp(env1, { opToken = 10, shopKind = "well", slotIdx = 1, op = "reroll" })
  c1:send(failReroll, { lane = NetBudget.LANE_EVENT }); c1:flush()
  now = now + NetBudget.SIM_DT
  local stepOk, stepErr = pcall(server.step, server)
  eq(stepOk, true, "server:step() did NOT crash on retail RerollStore failure: " .. tostring(stepErr))
  eq(fx.g.CurrentRun.NumRerolls, 2, "failed reroll did NOT decrement NumRerolls (stays 2)")

  -- Part B: Wire headless FillInShopOptions + StoreData + purchased slot preservation -> RETRY SAME opToken=10!
  local fillCalls = 0
  local lastExclusions = nil
  fx.g.StoreData = { RoomShop = { Name = "RoomShop", MaxOffers = 3 } }
  fx.g.CurrentRun.CurrentRoom.IndexesPurchased = { 1 }
  fx.g.FillInShopOptions = function(args)
    fillCalls = fillCalls + 1
    lastExclusions = args and args.ExclusionNames
    return {
      StoreOptions = {
        [1] = { Name = "PurchasedSlotPlaceholder", Type = "Consumable" },
        [2] = { Name = "FreshItemX", Type = "Consumable" },
        [3] = { Name = "FreshItemY", Type = "Consumable" },
      },
    }
  end

  c1:send(failReroll, { lane = NetBudget.LANE_EVENT })
  -- Also send duplicate resend of opToken=10 in the same batch!
  c1:send(failReroll, { lane = NetBudget.LANE_EVENT })
  c1:flush()
  now = now + NetBudget.SIM_DT
  server:step()

  eq(fillCalls, 1, "retried opToken=10 succeeded after rollback & duplicate resend deduplicated (FillInShopOptions called once)")
  ok(type(lastExclusions) == "table" and #lastExclusions >= 1, "exclusion list passed to FillInShopOptions")
  eq(fx.g.CurrentRun.NumRerolls, 1, "NumRerolls decremented strictly once after commit (2 -> 1)")
  eq(#fx.g.CurrentRun.CurrentRoom.Store.StoreOptions, 2, "IndexesPurchased[1] cleared & collapsed cleanly (2 options remain)")
  eq(fx.g.CurrentRun.CurrentRoom.Store.StoreOptions[1].Name, "FreshItemX", "new option 1 == FreshItemX")
  eq(fx.g.CurrentRun.CurrentRoom.Store.StoreOptions[2].Name, "FreshItemY", "new option 2 == FreshItemY")

  -- Part C: Exhaust remaining reroll, then verify NumRerolls == 0 refuses cleanly
  fx.g.CurrentRun.NumRerolls = 0
  c1:send(Messages.eShopOp(env1, { opToken = 11, shopKind = "well", slotIdx = 1, op = "reroll" }), { lane = NetBudget.LANE_EVENT }); c1:flush()
  now = now + NetBudget.SIM_DT; server:step()
  eq(fillCalls, 1, "zero-reroll request refused without calling FillInShopOptions")
  eq(fx.g.CurrentRun.NumRerolls, 0, "NumRerolls remains 0")
end)

-- ============================================================================
-- Test 7: Astra Major #4 — Surface Shop Buy -> Speedup Lifecycle
-- ============================================================================
runTest("7. Astra Major #4: surface shop speedup deducts SpeedUpResourceCosts, delivers item, clears slot, rejects unpurchased/unaffordable/dup", function()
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
  fx.g.CurrentRun.CurrentRoom.Name = "N_Hub"
  game.map = "N_Hub"
  game.roomLoad = {
    room = fx.g.CurrentRun.CurrentRoom, name = "N_Hub", generation = 1,
    mapState = fx.g.SessionMapState, run = fx.g.CurrentRun, encounters = {}, encounterSerial = 0, id = 1,
  }

  fx.g.GameState.Resources = { Money = 100, MetaCurrency = 0 }
  fx.g.CurrentRun.CurrentRoom.Store = {
    StoreOptions = {
      [1] = {
        Name = "SurfaceDelayedBones",
        ResourceCosts = { Money = 20 },
        SpeedUpResourceCosts = { Money = 5 },
        RoomDelay = 2,
        AddResources = { MetaCurrency = 50 },
      },
      [2] = {
        Name = "MetaCurrencyRange",
        Purchased = true,
        SpeedUpResourceCosts = { Money = 5 },
        AddResources = { MetaCurrency = 25 },
      },
    },
  }

  local now = 10.0
  local clock = function() return now end
  local pipe = makeSteamPipe()
  local server = assert(Server.liveSteam(pipe.serverApi, 0, game, clock))
  local _, c1 = pipe.connectClient("76561198000100001", SteamTransport, clock)
  c1:send(Messages.hello("Alice", nil, 2, nil, BinWire.VERSION)); c1:flush()
  server:step(); c1:drain()

  local env1 = Messages.env(1, 1, 1, 0, server.tick, now)

  -- 7a. Speedup on UNPURCHASED slot 1 -> rejected (not_purchased), zero money deducted!
  c1:send(Messages.eShopOp(env1, { opToken = 1, shopKind = "surface", slotIdx = 1, op = "speedup" }), { lane = NetBudget.LANE_EVENT }); c1:flush()
  now = now + NetBudget.SIM_DT; server:step()
  eq(fx.g.GameState.Resources.Money, 100, "speedup on unpurchased slot deducted 0 Money")
  eq(fx.g.GameState.Resources.MetaCurrency, 0, "unpurchased speedup delivered nothing")

  -- 7b. Speedup on pre-purchased slot 2 (exact r3-ops scenario!) -> deducts 5 (100->95), delivers 25 MetaCurrency, clears slot!
  local speedSlot2 = Messages.eShopOp(env1, { opToken = 99, shopKind = "surface", slotIdx = 2, op = "speedup" })
  c1:send(speedSlot2, { lane = NetBudget.LANE_EVENT })
  c1:send(speedSlot2, { lane = NetBudget.LANE_EVENT }) -- duplicate opToken=99
  c1:flush()
  now = now + NetBudget.SIM_DT; server:step()
  eq(fx.g.GameState.Resources.Money, 95, "surface speedup deducted 5 Money strictly once (100 -> 95)")
  eq(fx.g.GameState.Resources.MetaCurrency, 25, "surface speedup delivered 25 MetaCurrency")
  eq(fx.g.CurrentRun.CurrentRoom.Store.StoreOptions[2], nil, "speedup cleared StoreOptions[2]")

  -- 7c. Re-attempting speedup on already-cleared slot 2 with NEW opToken -> rejected (shop_slot_empty), zero deduction!
  c1:send(Messages.eShopOp(env1, { opToken = 100, shopKind = "surface", slotIdx = 2, op = "speedup" }), { lane = NetBudget.LANE_EVENT }); c1:flush()
  now = now + NetBudget.SIM_DT; server:step()
  eq(fx.g.GameState.Resources.Money, 95, "already-delivered slot speedup deducted 0 Money")

  -- 7d. Full 2-step surface buy (slot 1: 95 -> 75, Purchased=true, pending) -> speedup (75 -> 70, delivers +50 MetaCurrency)!
  c1:send(Messages.eShopOp(env1, { opToken = 2, shopKind = "surface", slotIdx = 1, op = "buy" }), { lane = NetBudget.LANE_EVENT }); c1:flush()
  now = now + NetBudget.SIM_DT; server:step()
  eq(fx.g.GameState.Resources.Money, 75, "surface delayed buy deducted 20 Money (95 -> 75)")
  ok(fx.g.CurrentRun.CurrentRoom.Store.StoreOptions[1] ~= nil and fx.g.CurrentRun.CurrentRoom.Store.StoreOptions[1].Purchased == true,
    "surface delayed buy kept slot pending with Purchased=true")
  eq(fx.g.GameState.Resources.MetaCurrency, 25, "delayed buy has not delivered yet")

  -- Speedup now rushes delivery! (also tests retrying rolled-back opToken=1!)
  c1:send(Messages.eShopOp(env1, { opToken = 1, shopKind = "surface", slotIdx = 1, op = "speedup" }), { lane = NetBudget.LANE_EVENT }); c1:flush()
  now = now + NetBudget.SIM_DT; server:step()
  eq(fx.g.GameState.Resources.Money, 70, "surface speedup deducted 5 Money (75 -> 70)")
  eq(fx.g.GameState.Resources.MetaCurrency, 75, "surface speedup delivered +50 MetaCurrency (25 -> 75)")
  eq(fx.g.CurrentRun.CurrentRoom.Store.StoreOptions[1], nil, "speedup cleared StoreOptions[1]")
end)

-- ============================================================================
-- Test 8: Astra Major #7 — E_SPELL_CHOOSE, E_TALENT_INVEST, E_HUB_CLAIM & E_BOON_CHOOSE Op Decoupling
-- ============================================================================
runTest("8. Astra Major #7: E_SPELL_CHOOSE, E_TALENT_INVEST, E_HUB_CLAIM execute authoritatively & E_BOON_CHOOSE decouples opToken from opportunity ID", function()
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

  -- Setup SpellData + SpellOptions + TalentTree factory
  fx.g.SpellData = {
    SpellTimeSlow = { Name = "SpellTimeSlow", TraitName = "SpellTimeSlowTrait" },
    SpellLaser = { Name = "SpellLaser", TraitName = "SpellLaserTrait" },
  }
  fx.g.CreateTalentTree = function()
    return {
      [1] = {
        [1] = { Name = "TimeSlowDurationTalent", Rarity = "Common" },
      },
      [2] = {
        [1] = { Name = "TimeSlowCritTalent", Rarity = "Rare", LinkFrom = { 1 }, GoldCost = 30 },
      },
    }
  end
  assert(game:OpenSpellOffer(1, {
    [1] = { SpellName = "SpellTimeSlow", TraitName = "SpellTimeSlowTrait", BonusTalentPoints = 1 },
    [2] = { SpellName = "SpellLaser", TraitName = "SpellLaserTrait" },
  }))
  fx.g.CurrentRun.NumTalentPoints = 0

  -- Setup MarketItems, GardenPlots, CookStatus, FamiliarData
  fx.g.GameState.Resources = { Money = 100, MetaCurrency = 10, PlantFMoly = 2, GiftPoints = 0 }
  fx.g.CurrentRun.MarketItems = {
    [1] = {
      FlipSides = true,
      [1] = { Cost = { MetaCurrency = 2 }, BuyName = "Money", BuyAmount = 15, Priority = true },
    },
  }
  fx.g.GameState.GardenPlots = { [501] = { ObjectId = 501 } }
  fx.g.GameState.CookStatus = {
    [1] = { ItemName = "WorldUpgradeShadow", TimeRemaining = 0 },
  }
  fx.g.WorldUpgradeData = {
    WorldUpgradeShadow = { Name = "WorldUpgradeShadow", AddResources = { GiftPoints = 3 } },
  }
  fx.g.FamiliarData = { FrogFamiliar = { Name = "FrogFamiliar" } }

  -- Spy ChooseBoon to verify E_BOON_CHOOSE passes active opportunity "1/1/1" (NEVER tostring(opToken)!)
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
    if op ~= "1/1/1" then
      return nil, "stale or unavailable boon opportunity " .. tostring(op)
    end
    activeBoonOffer = nil
    return { id = 1, trait = choice }
  end

  local now = 10.0
  local clock = function() return now end
  local pipe = makeSteamPipe()
  local server = assert(Server.liveSteam(pipe.serverApi, 0, game, clock))
  local _, c1 = pipe.connectClient("76561198000110001", SteamTransport, clock)
  c1:send(Messages.hello("Alice", nil, 2, nil, BinWire.VERSION)); c1:flush()
  server:step(); c1:drain()

  local env1 = Messages.env(1, 1, 1, 0, server.tick, now)

  -- 8a. E_SPELL_CHOOSE (spellIdx=1 -> SpellTimeSlowTrait + SlottedSpell + 1 BonusTalentPoint) + duplicate dedup
  local spellMsg = Messages.eSpellChoose(env1, { opToken = 91, spellIdx = 1 })
  c1:send(spellMsg, { lane = NetBudget.LANE_EVENT })
  c1:send(spellMsg, { lane = NetBudget.LANE_EVENT })
  c1:flush()
  now = now + NetBudget.SIM_DT; server:step()
  ok(fx.g.CurrentRun.Hero.SlottedSpell ~= nil and fx.g.CurrentRun.Hero.SlottedSpell.Name == "SpellTimeSlow",
    "E_SPELL_CHOOSE slotted SpellTimeSlow")
  eq(fx.g.CurrentRun.NumTalentPoints, 1, "E_SPELL_CHOOSE granted 1 bonus talent point strictly once")
  eq(#fx.g.CurrentRun.Hero.Traits, 1, "E_SPELL_CHOOSE granted SpellTimeSlowTrait strictly once")

  -- 8b. E_TALENT_INVEST: col=2,row=1 BEFORE prereq col=1,row=1 MUST be rejected (and rollback token 92!)
  c1:send(Messages.eTalentInvest(env1, { opToken = 92, col = 2, row = 1 }), { lane = NetBudget.LANE_EVENT }); c1:flush()
  now = now + NetBudget.SIM_DT; server:step()
  eq(fx.g.CurrentRun.Hero.SlottedSpell.Talents[2][1].Invested, nil, "locked col 2 talent rejected before prereq")
  eq(fx.g.CurrentRun.NumTalentPoints, 1, "locked talent did NOT spend talent point")

  -- Invest col=1,row=1 (free point) + duplicate resend!
  local t1 = Messages.eTalentInvest(env1, { opToken = 93, col = 1, row = 1 })
  c1:send(t1, { lane = NetBudget.LANE_EVENT })
  c1:send(t1, { lane = NetBudget.LANE_EVENT })
  c1:flush()
  now = now + NetBudget.SIM_DT; server:step()
  eq(fx.g.CurrentRun.Hero.SlottedSpell.Talents[1][1].Invested, true, "col 1 row 1 talent invested")
  eq(fx.g.CurrentRun.NumTalentPoints, 0, "spent 1 talent point strictly once")
  eq(fx.g.CurrentRun.InvestedTalentPoints, 1, "InvestedTalentPoints == 1")

  -- Now col=2,row=1 with payGold=true succeeds (reusing rolled-back opToken=92!)
  c1:send(Messages.eTalentInvest(env1, { opToken = 92, col = 2, row = 1, payGold = true }), { lane = NetBudget.LANE_EVENT }); c1:flush()
  now = now + NetBudget.SIM_DT; server:step()
  eq(fx.g.CurrentRun.Hero.SlottedSpell.Talents[2][1].Invested, true, "col 2 row 1 talent invested via payGold after prereq met")
  eq(fx.g.GameState.Resources.Money, 70, "payGold deducted 30 Money (100 -> 70)")

  -- 8c. E_HUB_CLAIM: market_trade (sell_one + dedup + unknown item rejection), garden_plant, cauldron_cook, shrine_lease, familiar_equip
  local mTrade = Messages.eHubClaim(env1, { opToken = 201, payload = { kind = "market_trade", mode = "sell_one", itemKey = "MetaCurrency" } })
  c1:send(mTrade, { lane = NetBudget.LANE_EVENT })
  c1:send(mTrade, { lane = NetBudget.LANE_EVENT })
  c1:flush()
  now = now + NetBudget.SIM_DT; server:step()
  eq(fx.g.GameState.Resources.MetaCurrency, 8, "market_trade sell_one spent 2 MetaCurrency strictly once (10 -> 8)")
  eq(fx.g.GameState.Resources.Money, 85, "market_trade sell_one credited +15 Money (70 -> 85)")

  -- Unknown market item MUST return error (NOT silent true!)
  local beforeMoney = fx.g.GameState.Resources.Money
  c1:send(Messages.eHubClaim(env1, { opToken = 202, payload = { kind = "market_trade", mode = "sell_one", itemKey = "NonExistentResource" } }), { lane = NetBudget.LANE_EVENT }); c1:flush()
  now = now + NetBudget.SIM_DT; server:step()
  local errItems = c1:drain()
  local sawMarketErr = false
  for _, it in ipairs(errItems) do
    if it.kind == "error" and tostring(it.msg.reason):find("market_item_not_found", 1, true) then
      sawMarketErr = true
    end
  end
  ok(sawMarketErr, "unknown market_trade item explicitly rejected with market_item_not_found")
  eq(fx.g.GameState.Resources.Money, beforeMoney, "rejected market_trade mutated zero currency")

  -- garden_plant, cauldron_cook, shrine_lease, familiar_equip
  c1:send(Messages.eHubClaim(env1, { opToken = 203, payload = { kind = "garden_plant", plotId = 501, seedName = "PlantFMoly" } }), { lane = NetBudget.LANE_EVENT })
  c1:send(Messages.eHubClaim(env1, { opToken = 204, payload = { kind = "cauldron_cook", recipeId = "WorldUpgradeShadow" } }), { lane = NetBudget.LANE_EVENT })
  c1:send(Messages.eHubClaim(env1, { opToken = 205, payload = { kind = "shrine_lease", op = "acquire" } }), { lane = NetBudget.LANE_EVENT })
  c1:send(Messages.eHubClaim(env1, { opToken = 206, payload = { kind = "familiar_equip", familiarId = "FrogFamiliar" } }), { lane = NetBudget.LANE_EVENT })
  c1:flush()
  now = now + NetBudget.SIM_DT; server:step()
  eq(fx.g.GameState.GardenPlots[501].SeedName, "PlantFMoly", "E_HUB_CLAIM garden_plant planted plot 501")
  eq(fx.g.GameState.Resources.PlantFMoly, 1, "E_HUB_CLAIM garden_plant spent 1 seed (2 -> 1)")
  eq(fx.g.GameState.CookStatus[1], nil, "E_HUB_CLAIM cauldron_cook collected ready cook slot")
  eq(fx.g.GameState.Resources.GiftPoints, 3, "E_HUB_CLAIM cauldron_cook granted +3 GiftPoints")
  eq(game:HubClaimState().shrine.seat, 1, "E_HUB_CLAIM shrine_lease acquired for seat 1")
  eq(fx.g.GameState.EquippedFamiliar, "FrogFamiliar", "E_HUB_CLAIM familiar_equip equipped FrogFamiliar")

  -- 8d. E_BOON_CHOOSE with numeric opToken=77 & choiceIdx=2 -> passes real opportunity "1/1/1" and "ZeusSpecialBoon" (NEVER "77"!)
  local boonMsg = Messages.eBoonChoose(env1, { opToken = 77, choiceIdx = 2 })
  c1:send(boonMsg, { lane = NetBudget.LANE_EVENT })
  c1:send(boonMsg, { lane = NetBudget.LANE_EVENT }) -- duplicate opToken=77
  c1:flush()
  now = now + NetBudget.SIM_DT; server:step()
  eq(#boonCalls, 1, "E_BOON_CHOOSE invoked ChooseBoon strictly once (duplicate opToken=77 rejected)")
  eq(boonCalls[1].op, "1/1/1", "E_BOON_CHOOSE passed active opportunity '1/1/1' (NOT '77'!)")
  eq(boonCalls[1].choice, "ZeusSpecialBoon", "E_BOON_CHOOSE resolved choiceIdx=2 -> 'ZeusSpecialBoon'")
end)

io.write(("\nW6-A Authority Ops Suite Summary: %d passed, %d failed\n"):format(passed, failed))
if failed > 0 then os.exit(1) end
