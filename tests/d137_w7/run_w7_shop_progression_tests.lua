-- D137 v0.2.0 Wave-7B Boon Reroll, Strict Spell Offers, 1-Point Talent Session,
-- Live-Only Market & Hermes Surface Delivery Price Normalization Regression Suite.
-- Closes Round-4 Codex GPT 6.2 Astra Major #4, #5, #6, #7, #8 end-to-end with REAL
-- production modules and REAL retail Hades II scripts (StoreLogic.lua, MarketLogic.lua).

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

local function deepCopy(v, seen)
  if type(v) ~= "table" then return v end
  seen = seen or {}
  if seen[v] then return seen[v] end
  local out = {}
  seen[v] = out
  for k, val in pairs(v) do out[deepCopy(k, seen)] = deepCopy(val, seen) end
  return out
end

local function makeEnv()
  local positions = { [40000] = { X = 100, Y = 200 } }
  local angles = { [40000] = 0 }

  local rawGame = {
    _worldTime = 10.0,
    SessionState = { MapLoads = 1, GlobalCooldowns = {}, GlobalCounts = {} },
    SessionMapState = { HandlingDeath = false, DeferredObstacleInitializationFinished = true },
    GameState = { Resources = { Money = 100 }, SpeechRecord = {}, GardenPlots = {}, CookStatus = {}, LootPickups = {} },
    MapState = { ActiveObstacles = {}, OfferedExitDoors = {}, RoomRequiredObjects = {}, RewardPointsUsed = {}, Reticles = {} },
    LootObjects = {},
    ActiveEnemies = {},
    WeaponData = {},
    ProjectileData = {},
    EnemyData = {},
    RoomData = {},
    TraitData = {},
    LootData = {},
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
        Encounter = { Name = "GeneratedF01", Completed = false, Spawns = {} },
      },
      NumRerolls = 2,
      NumTalentPoints = 0,
      RunDepthCache = 3,
      LootTypeHistory = {},
      LootBiomeRecord = {},
    },
  }

  function rawGame.DeepCopyTable(t) return deepCopy(t) end
  function rawGame.GetLocation(args)
    local p = args and positions[args.Id]
    if p then return { X = p.X, Y = p.Y } end
    return nil
  end
  function rawGame.GetAngle(args) return (args and angles[args.Id]) or 0 end
  function rawGame.GetName(args)
    if args and args.Id == 40000 then return "_PlayerUnit" end
    return "Unit"
  end
  function rawGame.IsAlive(args)
    if args and args.Id == 40000 then return rawGame.CurrentRun.Hero.IsDead ~= true end
    return true
  end
  function rawGame.IdExists(args)
    if not args or not args.Id then return false end
    return positions[args.Id] ~= nil
      or rawGame.LootObjects[args.Id] ~= nil
      or rawGame.MapState.ActiveObstacles[args.Id] ~= nil
      or rawGame.MapState.OfferedExitDoors[args.Id] ~= nil
  end
  function rawGame.IsUseable() return true end
  function rawGame.AreScreensActive() return false end
  function rawGame.GetIds() return {} end
  function rawGame.GetGlobalRng()
    return {
      Random = function(_, a, b)
        if a and b then return a end
        if a then return 1 end
        return 0.5
      end,
    }
  end
  function rawGame.GetRandomValue(tbl)
    if type(tbl) ~= "table" or #tbl == 0 then return nil end
    return tbl[1]
  end
  function rawGame.RemoveRandomValue(tbl)
    if type(tbl) ~= "table" or #tbl == 0 then return nil end
    return table.remove(tbl, 1)
  end
  function rawGame.CalcNumLootChoices() return 3 end
  function rawGame.CheckNewTraitManaReserveShrineUpgrade() end
  function rawGame.IncrementTableValue(tbl, key, amt)
    if type(tbl) == "table" and key ~= nil then
      tbl[key] = (tonumber(tbl[key]) or 0) + (amt or 1)
    end
  end
  function rawGame.CheckRoomExitsReady() return false end
  function rawGame.Destroy(args)
    if args and args.Id then
      rawGame.LootObjects[args.Id] = nil
      rawGame.MapState.ActiveObstacles[args.Id] = nil
      positions[args.Id] = nil
    end
  end
  function rawGame.UseableOff() end
  function rawGame.RecordUse() end
  function rawGame.RunEventsGeneric() end
  function rawGame.IsGameStateEligible() return true end
  function rawGame.PlaySound() end
  function rawGame.Shake() end
  function rawGame.PlayVoiceLines() end
  function rawGame.notifyExistingWaiters() end
  function rawGame.AddTraitToHero(args)
    local hero = rawGame.CurrentRun and rawGame.CurrentRun.Hero
    if type(hero) ~= "table" or type(args) ~= "table" then return nil end
    local tr = deepCopy(args.TraitData or { Name = args.TraitName, Rarity = args.Rarity })
    tr.Name = tr.Name or args.TraitName
    hero.Traits = hero.Traits or {}
    hero.Traits[#hero.Traits + 1] = tr
    hero.TraitDictionary = hero.TraitDictionary or {}
    hero.TraitDictionary[tr.Name] = hero.TraitDictionary[tr.Name] or {}
    hero.TraitDictionary[tr.Name][#hero.TraitDictionary[tr.Name] + 1] = tr
    return tr
  end
  function rawGame.thread(fn, ...) if type(fn) == "function" then fn(...) end end
  function rawGame.CallFunctionName(name, ...)
    if type(rawGame[name]) == "function" then return rawGame[name](...) end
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
    positions = positions,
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
-- Test 1: Astra Major #4 — Game:RerollBoon / Reward.reroll & E_BOON_CHOOSE(reroll=true)
-- ============================================================================
runTest("1. Astra Major #4: E_BOON_CHOOSE(reroll=true) rerolls options, decrements NumRerolls on success only, bumps op, preserves offer on failure", function()
  local fx = makeEnv()
  local Session = fx.env.import("protocol/session.lua")
  local Game = fx.env.import("hack/game.lua")
  local Server = fx.env.import("authority/server.lua")
  local StockBoon = fx.env.import("hack/stock_boon.lua")
  local StockReward = fx.env.import("hack/stock_reward.lua")
  local Messages = fx.env.import("protocol/messages.lua")
  local NetBudget = fx.env.import("protocol/net_budget.lua")
  local SteamTransport = fx.env.import("net/steam_transport.lua")
  local BinWire = fx.env.import("protocol/bin_wire.lua")

  fx.g.TraitData = {
    ZeusWeaponBoon = { Name = "ZeusWeaponBoon", Slot = "Melee" },
    ZeusSpecialBoon = { Name = "ZeusSpecialBoon", Slot = "Secondary" },
    ZeusSprintBoon = { Name = "ZeusSprintBoon", Slot = "Rush" },
    ZeusManaBoon = { Name = "ZeusManaBoon", Slot = "Mana" },
    ZeusCastBoon = { Name = "ZeusCastBoon", Slot = "Ranged" },
  }
  fx.g.LootData = {
    ZeusUpgrade = {
      Name = "ZeusUpgrade",
      GodLoot = true,
      Traits = { "ZeusWeaponBoon", "ZeusSpecialBoon", "ZeusSprintBoon", "ZeusManaBoon", "ZeusCastBoon" },
    },
  }

  local failSetTraits = false
  local setTraitsCalls = 0
  local lastExclusions = nil
  function fx.g.SetTraitsOnLoot(loot, args)
    setTraitsCalls = setTraitsCalls + 1
    if failSetTraits then
      error("simulated SetTraitsOnLoot failure")
    end
    local excluded = {}
    if type(args) == "table" and type(args.ExclusionNames) == "table" then
      lastExclusions = args.ExclusionNames
      for _, n in ipairs(args.ExclusionNames) do excluded[n] = true end
    end
    if setTraitsCalls == 1 then
      loot.UpgradeOptions = {
        { ItemName = "ZeusWeaponBoon", Type = "Trait", Rarity = "Common" },
        { ItemName = "ZeusSpecialBoon", Type = "Trait", Rarity = "Rare" },
      }
    else
      local opts = {}
      for _, name in ipairs({ "ZeusSprintBoon", "ZeusManaBoon", "ZeusCastBoon" }) do
        if not excluded[name] then
          opts[#opts + 1] = { ItemName = name, Type = "Trait", Rarity = "Epic" }
        end
      end
      loot.UpgradeOptions = opts
    end
  end

  function fx.g.AddTraitToHero(args)
    local hero = fx.g.CurrentRun.Hero
    local tr = deepCopy(args.TraitData or { Name = args.TraitName })
    tr.Name = tr.Name or args.TraitName
    tr.Rarity = tr.Rarity or "Common"
    tr.Id = tr.Id or ("trait_" .. tr.Name)
    hero.Traits = hero.Traits or {}
    hero.Traits[#hero.Traits + 1] = tr
    hero.TraitDictionary = hero.TraitDictionary or {}
    hero.TraitDictionary[tr.Name] = hero.TraitDictionary[tr.Name] or {}
    hero.TraitDictionary[tr.Name][#hero.TraitDictionary[tr.Name] + 1] = tr
    return tr
  end

  local session = Session.new("serve", 4)
  local game = Game.new(session)
  ok(type(game.RerollBoon) == "function", "Game:RerollBoon method exposed on Game")

  game.map = "F_Combat01"
  game.roomLoad = {
    room = fx.g.CurrentRun.CurrentRoom, name = "F_Combat01", generation = 1,
    mapState = fx.g.SessionMapState, run = fx.g.CurrentRun, encounters = {}, encounterSerial = 0, id = 1,
  }

  local now = 10.0
  local clock = function() return now end
  local pipe = makeSteamPipe()
  local server = assert(Server.liveSteam(pipe.serverApi, 0, game, clock))
  local _, c1 = pipe.connectClient("76561198000200001", SteamTransport, clock)
  c1:send(Messages.hello("Alice", nil, 2, nil, BinWire.VERSION)); c1:flush()
  server:step(); c1:drain()

  -- Register a real boon drop & open seat 1's share (round 1 -> op "1/1/1")
  local lootObj = { ObjectId = 7001, Name = "ZeusUpgrade", GodLoot = true, DestroyOnPickup = true }
  fx.g.LootObjects[7001] = lootObj
  fx.positions[7001] = { X = 120, Y = 200 }
  StockBoon.register(game, fx.g, game.roomLoad, lootObj)
  assert(StockReward.take(game, 1, 7001))
  server:step(); c1:drain()

  ok(server.ownBoons[1] ~= nil, "seat 1 has active ownBoon after take")
  eq(server.ownBoons[1].op, "1/1/1", "initial boon op == '1/1/1'")
  eq(server.ownBoons[1].opts[1].n, "ZeusWeaponBoon", "round 1 option 1 == ZeusWeaponBoon")
  eq(server.ownBoons[1].opts[2].n, "ZeusSpecialBoon", "round 1 option 2 == ZeusSpecialBoon")

  local env1 = Messages.env(1, 1, 1, 0, server.tick, now)

  -- 1a. Send E_BOON_CHOOSE(reroll=true) + duplicate opToken=10 resend!
  fx.g.CurrentRun.NumRerolls = 2
  local rerollMsg = Messages.eBoonChoose(env1, { opToken = 10, choiceIdx = 2, reroll = true })
  c1:send(rerollMsg, { lane = NetBudget.LANE_EVENT })
  c1:send(rerollMsg, { lane = NetBudget.LANE_EVENT })
  c1:flush()
  now = now + NetBudget.SIM_DT; server:step()

  eq(#fx.g.CurrentRun.Hero.Traits, 0, "reroll=true did NOT grant or consume a boon")
  eq(fx.g.CurrentRun.NumRerolls, 1, "NumRerolls decremented strictly once (2 -> 1)")
  ok(type(lastExclusions) == "table" and #lastExclusions >= 1, "reroll passed ExclusionNames to SetTraitsOnLoot")
  ok(server.ownBoons[1] ~= nil, "boon offer still active after reroll")
  eq(server.ownBoons[1].op, "1/1/2", "boon op advanced to round 2 ('1/1/2')")
  eq(server.ownBoons[1].opts[1].n, "ZeusSprintBoon", "round 2 option 1 == ZeusSprintBoon")
  eq(server.ownBoons[1].opts[2].n, "ZeusManaBoon", "round 2 option 2 == ZeusManaBoon")

  -- 1b. Stale offerOp ("1/1/1") rejected cleanly without spending NumRerolls or harming active "1/1/2"!
  local staleRes, staleWhy = game:RerollBoon(1, "1/1/1")
  eq(staleRes, nil, "stale offerOp reroll returns nil")
  eq(staleWhy, "stale_offer", "stale offerOp returns 'stale_offer'")
  eq(fx.g.CurrentRun.NumRerolls, 1, "stale offerOp left NumRerolls untouched at 1")
  eq(StockReward.openBoon(game, 1).op, "1/1/2", "stale offerOp preserved active '1/1/2'")

  -- 1c. Second reroll requires escalating retail cost (base 1 + SpentRerolls[7001]=1 == 2),
  -- and failure during SetTraitsOnLoot preserves active offer, NumRerolls & SpentRerolls!
  eq(fx.g.CurrentRun.CurrentRoom.SpentRerolls[7001], 1, "1st reroll recorded SpentRerolls[7001] == 1")
  local lowRes, lowWhy = game:RerollBoon(1, "1/1/2")
  eq(lowRes, nil, "2nd reroll with NumRerolls==1 (< cost 2) returns nil")
  eq(lowWhy, "no_rerolls", "2nd reroll with NumRerolls==1 returns 'no_rerolls'")
  eq(fx.g.CurrentRun.NumRerolls, 1, "rejected 2nd reroll preserved NumRerolls == 1")
  eq(fx.g.CurrentRun.CurrentRoom.SpentRerolls[7001], 1, "rejected 2nd reroll preserved SpentRerolls[7001] == 1")

  fx.g.CurrentRun.NumRerolls = 2
  failSetTraits = true
  local failRes, failWhy = game:RerollBoon(1, "1/1/2")
  failSetTraits = false
  eq(failRes, nil, "failed SetTraitsOnLoot reroll returns nil")
  ok(tostring(failWhy):find("simulated SetTraitsOnLoot failure", 1, true) ~= nil, "failure reason propagated")
  eq(fx.g.CurrentRun.NumRerolls, 2, "failed reroll preserved NumRerolls == 2")
  eq(fx.g.CurrentRun.CurrentRoom.SpentRerolls[7001], 1, "failed reroll preserved SpentRerolls[7001] == 1")
  eq(StockReward.openBoon(game, 1).op, "1/1/2", "failed reroll preserved active offer '1/1/2'")

  -- 1d. NumRerolls == 0 refuses cleanly and rolls back opToken=11!
  fx.g.CurrentRun.NumRerolls = 0
  c1:send(Messages.eBoonChoose(env1, { opToken = 11, choiceIdx = 1, reroll = true }), { lane = NetBudget.LANE_EVENT }); c1:flush()
  now = now + NetBudget.SIM_DT; server:step()
  local drained = c1:drain()
  local sawNoRerolls = false
  for _, it in ipairs(drained) do
    if it.kind == "error" and tostring(it.msg.reason):find("no_rerolls", 1, true) then
      sawNoRerolls = true
    end
  end
  ok(sawNoRerolls, "zero NumRerolls explicitly rejected with no_rerolls")
  eq(fx.g.CurrentRun.NumRerolls, 0, "NumRerolls remains 0")
  eq(server.ownBoons[1].op, "1/1/2", "zero-reroll rejection preserved active offer '1/1/2'")
  eq(#fx.g.CurrentRun.Hero.Traits, 0, "zero-reroll rejection did NOT grant boon")

  -- 1e. Reusing rolled-back opToken=11 with reroll=false selects from the NEW round-2 options!
  c1:send(Messages.eBoonChoose(env1, { opToken = 11, choiceIdx = 2, reroll = false }), { lane = NetBudget.LANE_EVENT }); c1:flush()
  now = now + NetBudget.SIM_DT; server:step()
  eq(#fx.g.CurrentRun.Hero.Traits, 1, "choosing after reroll granted 1 trait")
  eq(fx.g.CurrentRun.Hero.Traits[1].Name, "ZeusManaBoon", "granted new round-2 choiceIdx=2 ('ZeusManaBoon')")
  eq(server.ownBoons[1], nil, "boon offer closed after claim")

  -- 1f. Rerolling after consumption returns stale_offer & preserves NumRerolls!
  fx.g.CurrentRun.NumRerolls = 3
  local afterRes, afterWhy = game:RerollBoon(1, "1/1/2")
  eq(afterRes, nil, "reroll after claim returns nil")
  eq(afterWhy, "stale_offer", "reroll after claim returns stale_offer")
  eq(fx.g.CurrentRun.NumRerolls, 3, "reroll after claim preserved NumRerolls == 3")
end)

-- ============================================================================
-- Test 2: Astra Major #5 — Strict Authoritative Spell Offers (Zero SpellData Fallback)
-- ============================================================================
runTest("2. Astra Major #5: HandleSpellChoose strictly requires an unconsumed authoritative spell offer (no global SpellData fallback)", function()
  local fx = makeEnv()
  local Session = fx.env.import("protocol/session.lua")
  local Game = fx.env.import("hack/game.lua")
  local Server = fx.env.import("authority/server.lua")
  local Messages = fx.env.import("protocol/messages.lua")
  local NetBudget = fx.env.import("protocol/net_budget.lua")
  local SteamTransport = fx.env.import("net/steam_transport.lua")
  local BinWire = fx.env.import("protocol/bin_wire.lua")

  fx.g.SpellData = {
    SpellTimeSlow = { Name = "SpellTimeSlow", TraitName = "SpellTimeSlowTrait" },
    SpellLaser = { Name = "SpellLaser", TraitName = "SpellLaserTrait" },
    SpellMeteor = { Name = "SpellMeteor", TraitName = "SpellMeteorTrait" },
  }

  local session = Session.new("serve", 4)
  local game = Game.new(session)
  game.map = "F_Combat01"
  game.roomLoad = {
    room = fx.g.CurrentRun.CurrentRoom, name = "F_Combat01", generation = 1,
    mapState = fx.g.SessionMapState, run = fx.g.CurrentRun, encounters = {}, encounterSerial = 0, id = 1,
  }

  local now = 10.0
  local clock = function() return now end
  local pipe = makeSteamPipe()
  local server = assert(Server.liveSteam(pipe.serverApi, 0, game, clock))
  local _, c1 = pipe.connectClient("76561198000210001", SteamTransport, clock)
  c1:send(Messages.hello("Alice", nil, 2, nil, BinWire.VERSION)); c1:flush()
  local _, c2 = pipe.connectClient("76561198000210002", SteamTransport, clock)
  c2:send(Messages.hello("Bob", nil, 2, nil, BinWire.VERSION)); c2:flush()
  server:step(); c1:drain(); c2:drain()

  local env1 = Messages.env(1, 1, 1, 0, server.tick, now)

  -- 2a. With NO active spell offer (despite global SpellData populated!), E_SPELL_CHOOSE MUST be rejected!
  c1:send(Messages.eSpellChoose(env1, { opToken = 20, spellIdx = 1 }), { lane = NetBudget.LANE_EVENT }); c1:flush()
  now = now + NetBudget.SIM_DT; server:step()
  eq(fx.g.CurrentRun.Hero.SlottedSpell, nil, "no spell granted when no authoritative offer exists")
  eq(#fx.g.CurrentRun.Hero.Traits, 0, "no spell trait granted without offer")
  local err1 = c1:drain()
  local sawNoOffer = false
  for _, it in ipairs(err1) do
    if it.kind == "error" and tostring(it.msg.reason):find("no_spell_offer", 1, true) then sawNoOffer = true end
  end
  ok(sawNoOffer, "missing spell offer explicitly rejected with no_spell_offer")

  -- 2b. Seat 2's offer cannot be claimed by seat 1!
  assert(game:OpenSpellOffer(2, {
    { SpellName = "SpellMeteor", TraitName = "SpellMeteorTrait" },
  }))
  c1:send(Messages.eSpellChoose(env1, { opToken = 21, spellIdx = 1 }), { lane = NetBudget.LANE_EVENT }); c1:flush()
  now = now + NetBudget.SIM_DT; server:step()
  eq(fx.g.CurrentRun.Hero.SlottedSpell, nil, "seat 1 cannot claim seat 2's spell offer")

  -- 2c. Open authoritative offer for seat 1; out-of-range idx fails without consuming offer; valid idx succeeds and consumes!
  assert(game:OpenSpellOffer(1, {
    { SpellName = "SpellTimeSlow", TraitName = "SpellTimeSlowTrait" },
    { SpellName = "SpellLaser", TraitName = "SpellLaserTrait" },
  }))
  c1:send(Messages.eSpellChoose(env1, { opToken = 22, spellIdx = 9 }), { lane = NetBudget.LANE_EVENT }); c1:flush()
  now = now + NetBudget.SIM_DT; server:step()
  eq(fx.g.CurrentRun.Hero.SlottedSpell, nil, "invalid_spell_idx did not grant spell")
  ok(game.seatSpellOffers[1] ~= nil and game.seatSpellOffers[1].consumed == false, "invalid_spell_idx preserved unconsumed offer")

  c1:send(Messages.eSpellChoose(env1, { opToken = 23, spellIdx = 1 }), { lane = NetBudget.LANE_EVENT }); c1:flush()
  now = now + NetBudget.SIM_DT; server:step()
  ok(fx.g.CurrentRun.Hero.SlottedSpell ~= nil and fx.g.CurrentRun.Hero.SlottedSpell.Name == "SpellTimeSlow", "valid spellIdx=1 slotted SpellTimeSlow")
  eq(game.seatSpellOffers[1], nil, "authoritative spell offer cleared immediately on consumption")

  -- 2d. Second E_SPELL_CHOOSE with fresh opToken in same room MUST be rejected (cannot swap to SpellLaser)!
  c1:drain()
  c1:send(Messages.eSpellChoose(env1, { opToken = 24, spellIdx = 1 }), { lane = NetBudget.LANE_EVENT }); c1:flush()
  now = now + NetBudget.SIM_DT; server:step()
  eq(fx.g.CurrentRun.Hero.SlottedSpell.Name, "SpellTimeSlow", "consumed offer cannot be re-claimed to overwrite SlottedSpell")
  eq(#fx.g.CurrentRun.Hero.Traits, 1, "no second spell trait granted after offer consumed")
  local err2 = c1:drain()
  local sawSecondNoOffer = false
  for _, it in ipairs(err2) do
    if it.kind == "error" and tostring(it.msg.reason):find("no_spell_offer", 1, true) then sawSecondNoOffer = true end
  end
  ok(sawSecondNoOffer, "post-consumption E_SPELL_CHOOSE explicitly rejected with no_spell_offer")

  -- 2e. Pre-pickup SessionMapState.SelectedSpells MUST be rejected; live SpellScreen buttons are strictly single-use!
  fx.g.SessionMapState.SelectedSpells = { "SpellLaser" }
  c1:send(Messages.eSpellChoose(env1, { opToken = 25, spellIdx = 1 }), { lane = NetBudget.LANE_EVENT }); c1:flush()
  now = now + NetBudget.SIM_DT; server:step()
  eq(fx.g.CurrentRun.Hero.SlottedSpell.Name, "SpellTimeSlow", "pre-pickup SelectedSpells alone MUST NOT grant SpellLaser")
  eq(#fx.g.CurrentRun.Hero.Traits, 1, "pre-pickup SelectedSpells granted 0 traits")

  fx.g.ActiveScreens = {
    SpellScreen = {
      Name = "SpellScreen",
      Components = {
        PurchaseButton1 = { SpellName = "SpellLaser", TraitName = "SpellLaserTrait" },
      },
    },
  }
  c1:send(Messages.eSpellChoose(env1, { opToken = 25, spellIdx = 1 }), { lane = NetBudget.LANE_EVENT }); c1:flush()
  now = now + NetBudget.SIM_DT; server:step()
  eq(fx.g.CurrentRun.Hero.SlottedSpell.Name, "SpellLaser", "live SpellScreen PurchaseButton1 offer granted once")
  eq(fx.g.ActiveScreens.SpellScreen._h2tSpellOfferConsumed, true, "SpellScreen marked consumed immediately")
  c1:send(Messages.eSpellChoose(env1, { opToken = 26, spellIdx = 1 }), { lane = NetBudget.LANE_EVENT }); c1:flush()
  now = now + NetBudget.SIM_DT; server:step()
  eq(#fx.g.CurrentRun.Hero.Traits, 2, "consumed SpellScreen cannot be claimed a second time")
end)

-- ============================================================================
-- Test 3: Astra Major #6 — 1-Point Path of Stars Base Selection (NumTalentPoints == 0)
-- ============================================================================
runTest("3. Astra Major #6: normal 1-point talent reward (NumTalentPoints == 0) commits exactly 1 base node, then rejects until new reward/extra points", function()
  local fx = makeEnv()
  local Session = fx.env.import("protocol/session.lua")
  local Game = fx.env.import("hack/game.lua")
  local Server = fx.env.import("authority/server.lua")
  local Messages = fx.env.import("protocol/messages.lua")
  local NetBudget = fx.env.import("protocol/net_budget.lua")
  local SteamTransport = fx.env.import("net/steam_transport.lua")
  local BinWire = fx.env.import("protocol/bin_wire.lua")

  fx.g.CurrentRun.Hero.SlottedSpell = {
    Name = "SpellTimeSlow",
    TraitName = "SpellTimeSlowTrait",
    Talents = {
      [1] = { [1] = { Name = "TalentNode1", Rarity = "Common" } },
      [2] = { [1] = { Name = "TalentNode2", Rarity = "Common", LinkFrom = { 1 }, GoldCost = 25 } },
      [3] = { [1] = { Name = "TalentNode3", Rarity = "Rare", LinkFrom = { 1 } } },
      [4] = { [1] = { Name = "TalentNode4", Rarity = "Epic", LinkFrom = { 1 } } },
      [5] = { [1] = { Name = "TalentNode5", Rarity = "Heroic", LinkFrom = { 1 } } },
    },
  }
  fx.g.CurrentRun.NumTalentPoints = 0
  fx.g.GameState.Resources = { Money = 100 }

  local session = Session.new("serve", 4)
  local game = Game.new(session)
  game.map = "F_Combat01"
  game.roomLoad = {
    room = fx.g.CurrentRun.CurrentRoom, name = "F_Combat01", generation = 1,
    mapState = fx.g.SessionMapState, run = fx.g.CurrentRun, encounters = {}, encounterSerial = 0, id = 1,
  }

  local now = 10.0
  local clock = function() return now end
  local pipe = makeSteamPipe()
  local server = assert(Server.liveSteam(pipe.serverApi, 0, game, clock))
  local _, c1 = pipe.connectClient("76561198000220001", SteamTransport, clock)
  c1:send(Messages.hello("Alice", nil, 2, nil, BinWire.VERSION)); c1:flush()
  server:step(); c1:drain()

  local env1 = Messages.env(1, 1, 1, 0, server.tick, now)

  -- Without an open investable Path of Stars reward session, NumTalentPoints==0 MUST reject!
  c1:send(Messages.eTalentInvest(env1, { opToken = 29, col = 1, row = 1 }), { lane = NetBudget.LANE_EVENT }); c1:flush()
  now = now + NetBudget.SIM_DT; server:step()
  eq(fx.g.CurrentRun.Hero.SlottedSpell.Talents[1][1].Invested, nil, "no-session invest at NumTalentPoints==0 rejected")

  -- Open an explicit 1-point Path of Stars reward session (AddTalentPoints=1 -> NumTalentPoints stays 0, base=1)
  assert(game:OpenTalentOffer(1, 1))

  -- 3a. Locked node (prereq unmet) rejected WITHOUT consuming the 1 base point!
  c1:send(Messages.eTalentInvest(env1, { opToken = 30, col = 2, row = 1 }), { lane = NetBudget.LANE_EVENT }); c1:flush()
  now = now + NetBudget.SIM_DT; server:step()
  eq(fx.g.CurrentRun.Hero.SlottedSpell.Talents[2][1].Invested, nil, "locked col 2 rejected")

  -- 3b. Valid 1st node at NumTalentPoints == 0 SUCCEEDS using the 1 base selection!
  c1:send(Messages.eTalentInvest(env1, { opToken = 31, col = 1, row = 1 }), { lane = NetBudget.LANE_EVENT }); c1:flush()
  now = now + NetBudget.SIM_DT; server:step()
  eq(fx.g.CurrentRun.Hero.SlottedSpell.Talents[1][1].Invested, true, "1-point reward at NumTalentPoints==0 invested col=1,row=1")
  eq(fx.g.CurrentRun.NumTalentPoints, 0, "NumTalentPoints stays 0 (never negative)")
  eq(fx.g.CurrentRun.InvestedTalentPoints, 1, "InvestedTalentPoints == 1")

  -- 3c. Second node at NumTalentPoints == 0 MUST be rejected (base selection already spent!)
  c1:drain()
  c1:send(Messages.eTalentInvest(env1, { opToken = 32, col = 2, row = 1 }), { lane = NetBudget.LANE_EVENT }); c1:flush()
  now = now + NetBudget.SIM_DT; server:step()
  eq(fx.g.CurrentRun.Hero.SlottedSpell.Talents[2][1].Invested, nil, "2nd node rejected after 1 base point exhausted")
  local drained = c1:drain()
  local sawNoPts = false
  for _, it in ipairs(drained) do
    if it.kind == "error" and tostring(it.msg.reason):find("no_talent_points", 1, true) then sawNoPts = true end
  end
  ok(sawNoPts, "exhausted talent reward explicitly rejected with no_talent_points")

  -- 3d. payGold=true still works independently of exhausted free base point!
  c1:send(Messages.eTalentInvest(env1, { opToken = 33, col = 2, row = 1, payGold = true }), { lane = NetBudget.LANE_EVENT }); c1:flush()
  now = now + NetBudget.SIM_DT; server:step()
  eq(fx.g.CurrentRun.Hero.SlottedSpell.Talents[2][1].Invested, true, "payGold=true invested col=2,row=1")
  eq(fx.g.GameState.Resources.Money, 75, "payGold spent 25 Money (100 -> 75)")

  -- 3e. Opening a 2-point Path of Stars reward (AddTalentPoints=2 -> NumTalentPoints += 1, base=1 -> 2 total invests!)
  assert(game:OpenTalentOffer(1, 2))
  eq(fx.g.CurrentRun.NumTalentPoints, 1, "OpenTalentOffer(1, 2) added AddTalentPoints-1 == 1 extra point")

  c1:send(Messages.eTalentInvest(env1, { opToken = 34, col = 3, row = 1 }), { lane = NetBudget.LANE_EVENT }); c1:flush()
  now = now + NetBudget.SIM_DT; server:step()
  eq(fx.g.CurrentRun.Hero.SlottedSpell.Talents[3][1].Invested, true, "1st pick of 2-point reward invested col=3")
  eq(fx.g.CurrentRun.NumTalentPoints, 0, "1st pick decremented extra NumTalentPoints (1 -> 0)")

  c1:send(Messages.eTalentInvest(env1, { opToken = 35, col = 4, row = 1 }), { lane = NetBudget.LANE_EVENT }); c1:flush()
  now = now + NetBudget.SIM_DT; server:step()
  eq(fx.g.CurrentRun.Hero.SlottedSpell.Talents[4][1].Invested, true, "2nd pick of 2-point reward consumed base choice at NumTalentPoints==0")
  eq(fx.g.CurrentRun.NumTalentPoints, 0, "NumTalentPoints remains 0")

  c1:send(Messages.eTalentInvest(env1, { opToken = 36, col = 5, row = 1 }), { lane = NetBudget.LANE_EVENT }); c1:flush()
  now = now + NetBudget.SIM_DT; server:step()
  eq(fx.g.CurrentRun.Hero.SlottedSpell.Talents[5][1].Invested, nil, "3rd pick of 2-point reward rejected (no_talent_points)")
end)

-- ============================================================================
-- Test 4: Astra Major #7 — Live-Only Market Stock & Read-Only Static ScreenData
-- ============================================================================
runTest("4. Astra Major #7: market_trade uses only live generated CurrentRun.MarketItems (with REAL MarketLogic.lua) and never reads/mutates static ScreenData", function()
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
  game.map = "Hub_Main"
  game.roomLoad = {
    room = fx.g.CurrentRun.CurrentRoom, name = "Hub_Main", generation = 1,
    mapState = fx.g.SessionMapState, run = fx.g.CurrentRun, encounters = {}, encounterSerial = 0, id = 1,
  }

  local hiddenTemplate = {
    BuyName = "LockedReward",
    BuyAmount = 7,
    Cost = { Money = 1 },
    GameStateRequirements = { { PathTrue = { "GameState", "NeverReached" } } },
  }
  local unlockedTemplate = {
    BuyName = "GiftPoints",
    BuyAmount = 2,
    Cost = { Money = 10 },
  }
  local sellTemplate = {
    BuyName = "MetaCurrency",
    BuyAmount = 15,
    Cost = { PlantFMoly = 1 },
  }
  fx.g.ScreenData = {
    MarketScreen = {
      ItemCategories = {
        [1] = {
          Name = "MarketScreen_Resources",
          ShowItemsWithUnmetRequirements = true,
          [1] = unlockedTemplate,
          [2] = hiddenTemplate,
        },
        [2] = {
          Name = "MarketScreen_Sell",
          FlipSides = true,
          [1] = sellTemplate,
        },
      },
    },
  }
  fx.g.IsGameStateEligible = function(source, reqs)
    if type(reqs) == "table" and reqs[1] and reqs[1].PathTrue and reqs[1].PathTrue[2] == "NeverReached" then
      return false
    end
    return true
  end

  fx.g.GameState.Resources = { Money = 100, GiftPoints = 0, PlantFMoly = 3, MetaCurrency = 0 }
  fx.g.CurrentRun.MarketItems = { {} }

  local now = 10.0
  local clock = function() return now end
  local pipe = makeSteamPipe()
  local server = assert(Server.liveSteam(pipe.serverApi, 0, game, clock))
  local _, c1 = pipe.connectClient("76561198000230001", SteamTransport, clock)
  c1:send(Messages.hello("Alice", nil, 2, nil, BinWire.VERSION)); c1:flush()
  server:step(); c1:drain()

  local env1 = Messages.env(1, 1, 1, 0, server.tick, now)

  -- 4a. Empty live CurrentRun.MarketItems -> MUST NOT buy from static ScreenData & MUST NOT set SoldOut on template!
  c1:send(Messages.eHubClaim(env1, {
    opToken = 40,
    payload = { kind = "market_trade", mode = "buy", itemKey = "LockedReward" },
  }), { lane = NetBudget.LANE_EVENT }); c1:flush()
  now = now + NetBudget.SIM_DT; server:step()
  eq(fx.g.GameState.Resources.LockedReward, nil, "unlisted static LockedReward was NOT granted")
  eq(fx.g.GameState.Resources.Money, 100, "Money untouched (100)")
  eq(hiddenTemplate.SoldOut, nil, "static ScreenData hiddenTemplate.SoldOut stays nil")

  -- Even an eligible static template NOT generated into CurrentRun.MarketItems yet MUST be rejected!
  c1:send(Messages.eHubClaim(env1, {
    opToken = 41,
    payload = { kind = "market_trade", mode = "buy", itemKey = "GiftPoints" },
  }), { lane = NetBudget.LANE_EVENT }); c1:flush()
  now = now + NetBudget.SIM_DT; server:step()
  eq(fx.g.GameState.Resources.GiftPoints, 0, "not-yet-generated GiftPoints NOT granted from static ScreenData")
  eq(unlockedTemplate.SoldOut, nil, "static unlockedTemplate.SoldOut stays nil")

  -- 4b. Run REAL retail MarketLogic.lua:GenerateMarketItems!
  local marketEnv = setmetatable({
    CurrentRun = fx.g.CurrentRun,
    ScreenData = fx.g.ScreenData,
    IsGameStateEligible = fx.g.IsGameStateEligible,
    DeepCopyTable = deepCopy,
  }, { __index = _G })
  loadRetailFunction("MarketLogic.lua", "GenerateMarketItems", marketEnv)
  fx.g.CurrentRun.MarketItems = nil
  marketEnv.GenerateMarketItems(nil, {})
  ok(type(fx.g.CurrentRun.MarketItems) == "table" and #fx.g.CurrentRun.MarketItems[1] == 2,
    "retail GenerateMarketItems populated category 1 (1 unlocked + 1 HasUnmetRequirements)")
  eq(fx.g.CurrentRun.MarketItems[1][2].HasUnmetRequirements, true, "retail marked LockedReward HasUnmetRequirements=true")

  -- Attempting to buy HasUnmetRequirements=true live copy MUST STILL be rejected!
  c1:send(Messages.eHubClaim(env1, {
    opToken = 42,
    payload = { kind = "market_trade", mode = "buy", itemKey = "LockedReward" },
  }), { lane = NetBudget.LANE_EVENT }); c1:flush()
  now = now + NetBudget.SIM_DT; server:step()
  eq(fx.g.GameState.Resources.LockedReward, nil, "HasUnmetRequirements=true live copy rejected")
  eq(fx.g.GameState.Resources.Money, 100, "Money untouched on ineligible live copy")
  eq(fx.g.CurrentRun.MarketItems[1][2].SoldOut, nil, "ineligible live copy not mutated")

  -- Buying eligible live copy succeeds & marks ONLY live copy SoldOut (static template untouched!)
  c1:send(Messages.eHubClaim(env1, {
    opToken = 43,
    payload = { kind = "market_trade", mode = "buy", itemKey = "GiftPoints" },
  }), { lane = NetBudget.LANE_EVENT }); c1:flush()
  now = now + NetBudget.SIM_DT; server:step()
  eq(fx.g.GameState.Resources.GiftPoints, 2, "live GiftPoints bought (+2)")
  eq(fx.g.GameState.Resources.Money, 90, "Money deducted (100 -> 90)")
  eq(fx.g.CurrentRun.MarketItems[1][1].SoldOut, true, "live copy marked SoldOut=true")
  eq(unlockedTemplate.SoldOut, nil, "static ScreenData template remains 100% read-only (SoldOut==nil)")

  -- Re-buying now-SoldOut live item explicitly returns market_item_sold_out!
  c1:drain()
  c1:send(Messages.eHubClaim(env1, {
    opToken = 44,
    payload = { kind = "market_trade", mode = "buy", itemKey = "GiftPoints" },
  }), { lane = NetBudget.LANE_EVENT }); c1:flush()
  now = now + NetBudget.SIM_DT; server:step()
  eq(fx.g.GameState.Resources.GiftPoints, 2, "SoldOut item cannot be bought again")
  eq(fx.g.GameState.Resources.Money, 90, "SoldOut buy deducted 0 Money")
  local soldOutMsgs = c1:drain()
  local sawSoldOut = false
  for _, it in ipairs(soldOutMsgs) do
    if it.kind == "error" and tostring(it.msg.reason):find("market_item_sold_out", 1, true) then sawSoldOut = true end
  end
  ok(sawSoldOut, "SoldOut item explicitly rejected with market_item_sold_out")

  -- 4c. FlipSides sell category rejected for mode="buy", succeeds for mode="sell_all"!
  c1:send(Messages.eHubClaim(env1, {
    opToken = 45,
    payload = { kind = "market_trade", mode = "buy", itemKey = "MetaCurrency" },
  }), { lane = NetBudget.LANE_EVENT }); c1:flush()
  now = now + NetBudget.SIM_DT; server:step()
  eq(fx.g.GameState.Resources.MetaCurrency, 0, "FlipSides sell item rejected for mode='buy'")

  c1:send(Messages.eHubClaim(env1, {
    opToken = 46,
    payload = { kind = "market_trade", mode = "sell_all", itemKey = "PlantFMoly" },
  }), { lane = NetBudget.LANE_EVENT }); c1:flush()
  now = now + NetBudget.SIM_DT; server:step()
  eq(fx.g.GameState.Resources.PlantFMoly, 0, "sell_all sold all 3 PlantFMoly")
  eq(fx.g.GameState.Resources.MetaCurrency, 45, "sell_all credited 3 * 15 == 45 MetaCurrency")
  eq(sellTemplate.SoldOut, nil, "static sellTemplate remains read-only (SoldOut==nil)")
end)

-- ============================================================================
-- Test 5: Astra Major #8 — Hermes Surface Delivery Normalization with REAL StoreLogic.lua
-- ============================================================================
runTest("5. Astra Major #8: Hermes surface buy+speedup deep-copies & zeroes delivery costs + sets PendingShopItem=true through REAL StoreLogic.lua:SpawnStoreItemInWorld", function()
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

  -- Load REAL retail SpawnStoreItemInWorld from Content/Scripts/StoreLogic.lua!
  local hermesBilled, boonBilled = nil, nil
  local spawnedHermesObj, spawnedBoonObj = nil, nil
  local forceSpawnFail = false
  local retailEngine = setmetatable({
    MapState = fx.g.MapState,
    CurrentRun = fx.g.CurrentRun,
    SetThingProperty = function() end,
    SetObstacleProperty = function() end,
    CreateHermesLoot = function(args)
      if forceSpawnFail then return nil end
      hermesBilled = args.ResourceCosts and args.ResourceCosts.Money
      spawnedHermesObj = { ObjectId = 800, Name = "ShopHermesUpgrade", ResourceCosts = args.ResourceCosts }
      return spawnedHermesObj
    end,
    GiveLoot = function(args)
      if forceSpawnFail then return nil end
      boonBilled = args.ResourceCosts and args.ResourceCosts.Money
      spawnedBoonObj = { ObjectId = 801, Name = "ZeusUpgrade", ResourceCosts = args.ResourceCosts }
      return spawnedBoonObj
    end,
  }, { __index = _G })
  loadRetailFunction("StoreLogic.lua", "SpawnStoreItemInWorld", retailEngine)
  fx.g.SpawnStoreItemInWorld = retailEngine.SpawnStoreItemInWorld
  fx.g.SelectSurfaceItemSpawnPoint = function() return 555 end

  fx.g.TraitData = { StorePendingDeliveryItem = { Name = "StorePendingDeliveryItem" } }
  local addedTraits = {}
  fx.g.AddTraitToHero = function(args)
    local tr = args.TraitData
    addedTraits[#addedTraits + 1] = tr
    fx.g.CurrentRun.Hero.TraitDictionary.StorePendingDeliveryItem = fx.g.CurrentRun.Hero.TraitDictionary.StorePendingDeliveryItem or {}
    table.insert(fx.g.CurrentRun.Hero.TraitDictionary.StorePendingDeliveryItem, tr)
    return tr
  end
  local removedTraits = {}
  fx.g.RemoveTraitData = function(hero, trait, opts)
    removedTraits[#removedTraits + 1] = { trait = trait, opts = opts }
    local list = hero.TraitDictionary and hero.TraitDictionary.StorePendingDeliveryItem
    if type(list) == "table" then
      for i = #list, 1, -1 do
        if list[i] == trait then table.remove(list, i) end
      end
    end
  end

  local hermesOption = {
    Name = "ShopHermesUpgrade",
    Cost = 20,
    ResourceCosts = { Money = 20 },
    SpeedUpResourceCosts = { Money = 5 },
    RoomDelay = 2,
  }
  local boonOption = {
    Name = "ZeusSurfaceBoon",
    Type = "Boon",
    Cost = 40,
    ResourceCosts = { Money = 40 },
    SpeedUpResourceCosts = { Money = 10 },
    RoomDelay = 2,
    Args = { ForceLootName = "ZeusUpgrade", Cost = 40, ResourceCosts = { Money = 40 } },
  }
  fx.g.GameState.Resources = { Money = 95 }
  fx.g.CurrentRun.CurrentRoom.Store = {
    StoreOptions = { [1] = hermesOption, [2] = boonOption },
    SpawnedStoreItems = {},
  }

  local now = 10.0
  local clock = function() return now end
  local pipe = makeSteamPipe()
  local server = assert(Server.liveSteam(pipe.serverApi, 0, game, clock))
  local _, c1 = pipe.connectClient("76561198000240001", SteamTransport, clock)
  c1:send(Messages.hello("Alice", nil, 2, nil, BinWire.VERSION)); c1:flush()
  server:step(); c1:drain()

  local env1 = Messages.env(1, 1, 1, 0, server.tick, now)

  -- 5a. Buy delayed ShopHermesUpgrade (95 -> 75): pending delivery normalized to 0 cost + PendingShopItem=true, original untouched!
  c1:send(Messages.eShopOp(env1, { opToken = 50, shopKind = "surface", slotIdx = 1, op = "buy" }), { lane = NetBudget.LANE_EVENT }); c1:flush()
  now = now + NetBudget.SIM_DT; server:step()

  eq(fx.g.GameState.Resources.Money, 75, "surface buy deducted 20 Money (95 -> 75)")
  eq(hermesOption.ResourceCosts.Money, 20, "original StoreOptions[1].ResourceCosts.Money NOT mutated (deep copy)")
  eq(#addedTraits, 1, "StorePendingDeliveryItem trait added")
  local pendingHermes = addedTraits[1].OnExpire.SpawnShopItem
  ok(pendingHermes ~= hermesOption, "SpawnShopItem is a distinct deep copy")
  ok(pendingHermes.ResourceCosts ~= hermesOption.ResourceCosts, "ResourceCosts table deep-copied")
  eq(pendingHermes.Cost, 0, "pending delivery Cost == 0")
  eq(pendingHermes.ResourceCosts.Money, 0, "pending delivery ResourceCosts.Money == 0")
  eq(pendingHermes.CostOverride, 0, "pending delivery CostOverride == 0")
  eq(pendingHermes.PendingShopItem, true, "pending delivery PendingShopItem == true")
  eq(pendingHermes.Purchased, nil, "pending delivery cleared Purchased flag")

  -- 5b. If SpawnStoreItemInWorld fails during speedup, DO NOT deduct rush cost, remove trait, or clear slot!
  forceSpawnFail = true
  c1:send(Messages.eShopOp(env1, { opToken = 51, shopKind = "surface", slotIdx = 1, op = "speedup" }), { lane = NetBudget.LANE_EVENT }); c1:flush()
  now = now + NetBudget.SIM_DT; server:step()
  forceSpawnFail = false

  eq(fx.g.GameState.Resources.Money, 75, "failed spawn did NOT deduct speedup cost (stays 75)")
  eq(#removedTraits, 0, "failed spawn did NOT remove StorePendingDeliveryItem trait")
  ok(fx.g.CurrentRun.CurrentRoom.Store.StoreOptions[1] ~= nil, "failed spawn preserved StoreOptions[1]")

  -- 5c. Retry same rolled-back opToken=51 now that SpawnStoreItemInWorld succeeds!
  c1:send(Messages.eShopOp(env1, { opToken = 51, shopKind = "surface", slotIdx = 1, op = "speedup" }), { lane = NetBudget.LANE_EVENT }); c1:flush()
  now = now + NetBudget.SIM_DT; server:step()

  eq(hermesBilled, 0, "REAL retail SpawnStoreItemInWorld spawned ShopHermesUpgrade with price 0 (NEVER 20!)")
  eq(fx.g.GameState.Resources.Money, 70, "surface speedup deducted 5 Money (75 -> 70)")
  eq(#fx.g.CurrentRun.CurrentRoom.Store.SpawnedStoreItems, 0, "delivered item NOT re-added to SpawnedStoreItems")
  eq(fx.g.MapState.SurfaceShopItems[1], "ShopHermesUpgrade", "delivered item recorded in MapState.SurfaceShopItems")
  eq(spawnedHermesObj.BlockBoughtTextLines, true, "spawned delivery sets BlockBoughtTextLines=true")
  eq(#removedTraits, 1, "StorePendingDeliveryItem removed with SkipExpire=true after confirmed spawn")
  eq(removedTraits[1].opts.SkipExpire, true, "RemoveTraitData passed SkipExpire=true")
  eq(fx.g.CurrentRun.CurrentRoom.Store.StoreOptions[1], nil, "StoreOptions[1] cleared after confirmed delivery")

  -- 5d. Nested Args boon delivery (slot 2): Args.ResourceCosts.Money & Args.Cost zeroed, original Args untouched!
  c1:send(Messages.eShopOp(env1, { opToken = 52, shopKind = "surface", slotIdx = 2, op = "buy" }), { lane = NetBudget.LANE_EVENT }); c1:flush()
  now = now + NetBudget.SIM_DT; server:step()
  eq(fx.g.GameState.Resources.Money, 30, "slot 2 buy deducted 40 Money (70 -> 30)")
  eq(boonOption.Args.ResourceCosts.Money, 40, "original slot 2 Args.ResourceCosts.Money untouched (deep copy)")
  local pendingBoon = addedTraits[2].OnExpire.SpawnShopItem
  ok(pendingBoon.Args ~= boonOption.Args, "nested Args deep-copied")
  eq(pendingBoon.Args.ResourceCosts.Money, 0, "pending boon Args.ResourceCosts.Money == 0")
  eq(pendingBoon.Args.Cost, 0, "pending boon Args.Cost == 0")
  eq(pendingBoon.PendingShopItem, true, "pending boon PendingShopItem == true")

  c1:send(Messages.eShopOp(env1, { opToken = 53, shopKind = "surface", slotIdx = 2, op = "speedup" }), { lane = NetBudget.LANE_EVENT }); c1:flush()
  now = now + NetBudget.SIM_DT; server:step()
  eq(boonBilled, 0, "REAL retail SpawnStoreItemInWorld GiveLoot received 0 cost")
  eq(fx.g.GameState.Resources.Money, 20, "slot 2 speedup deducted 10 Money (30 -> 20)")
  eq(#fx.g.CurrentRun.CurrentRoom.Store.SpawnedStoreItems, 0, "delivered boon NOT added to SpawnedStoreItems")
  eq(fx.g.CurrentRun.CurrentRoom.Store.StoreOptions[2], nil, "StoreOptions[2] cleared after confirmed delivery")
end)

io.write(("\nW7-B Shop & Progression Suite Summary: %d passed, %d failed\n"):format(passed, failed))
if failed > 0 then os.exit(1) end
