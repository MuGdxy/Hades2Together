-- D137 v0.2.0 Wave-5A Authority Combat & State Machine Regression Suite.
-- Covers all 7 Round-2 Astra & Opus defects end-to-end with REAL production modules
-- and REAL retail Content/Scripts/CombatLogic.lua Damage / DamageHero / ProcessHealthBuffer.

local SCRIPTS_DIR = arg[1] or [[C:\Program Files (x86)\Steam\steamapps\common\Hades II\Content\Scripts]]

local passed, failed = 0, 0
local function runTest(name, fn)
  local ok, err = pcall(fn)
  if ok then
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

-- Helper: in-memory Steam P2P pipe supporting 3-Lane send_lane & recv_messages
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

  return { serverApi = serverApi, connectClient = connectClient }
end

-- Helper: isolated module loader with configurable rom.game
local function makeEnv(customGame)
  local calls = {}
  local callCounts = {}
  local function record(name, args)
    calls[#calls + 1] = { name = name, args = args }
    callCounts[name] = (callCounts[name] or 0) + 1
  end

  local positions = { [40000] = { X = 100, Y = 200 } }
  local angles = { [40000] = 0 }
  local triggers = {}
  local nextProj = 900

  local rawGame = customGame
  if not rawGame then
    rawGame = {
      _worldTime = 10.0,
      SessionState = { MapLoads = 1, GlobalCooldowns = {}, GlobalCounts = {} },
      SessionMapState = { HandlingDeath = false, DeferredObstacleInitializationFinished = true },
      GameState = { Resources = { Money = 100 }, SpeechRecord = {} },
      MapState = { ActiveObstacles = {}, OfferedExitDoors = {}, RoomRequiredObjects = {}, Reticles = {} },
      LootObjects = {},
      ActiveEnemies = {},
      WeaponData = {},
      ProjectileData = {},
      EnemyData = {},
      RoomData = {},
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
    function rawGame.OnProjectileCreation(handlers) triggers.created = handlers[1] end
    function rawGame.OnProjectileDeath(handlers) triggers.ended = handlers[1] end
    function rawGame.OnWeaponCharging(handlers) triggers.charging = handlers[1] end
    function rawGame.OnWeaponFired(handlers) triggers.fired = handlers[1] end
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
    triggers = triggers,
    record = record,
    registerGuestHero = registerGuestHero,
  }
end

-- ============================================================================
-- Test 1: Astra Blocker #1 — Retail Content/Scripts/CombatLogic.lua Damage / DamageHero
-- Tests: native suppression, forged-flag suppression, survival (100->80), HealthBuffer
-- absorption, CheckLastStand rescue, and lethal Kill (no LastStand) using REAL retail code!
-- ============================================================================
runTest("1. Astra Blocker #1: ApplyAdjudicatedHeroDamage runs REAL retail CombatLogic.lua Damage/DamageHero (survival, shield, LastStand, lethal)", function()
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

  -- Verify we really loaded retail CombatLogic.lua Damage & DamageHero!
  ok(type(stock.Damage) == "function" and type(stock.DamageHero) == "function" and type(stock.ProcessHealthBuffer) == "function",
    "retail CombatLogic.lua Damage/DamageHero/ProcessHealthBuffer loaded")

  -- Minimal engine/presentation leaves (NO hand-rolled HP deduction!).
  stock.MetaUpgradeData = { EnemyDamageShrineUpgrade = { ChangeValue = 1 } }
  stock.ConfigOptionCache = { DamageMultiplier = 1.0, DamageTakenMultiplier = 1.0, EasyMode = false }
  stock.SessionState = { MapLoads = 1, GlobalCooldowns = {}, GlobalCounts = {}, BlockHeroDeath = false, BlockHeroDamage = false }
  stock.SessionMapState = { HandlingDeath = false, DeferredObstacleInitializationFinished = true,
    FirstHitRecord = {}, ExProjectileIds = {}, DashVolleys = {},
    AmmoVolleys = {}, PulseAmmoVolleys = {}, SummonFirstHitRecord = {}, ConsecutiveMoonBeamHits = {},
    LobGunSpecialHits = {}, DoubleStrikeProjectiles = {}, PresentationQueue = {} }
  stock.MapState = { SpellSummons = {}, ActiveObstacles = {}, OfferedExitDoors = {} }
  stock.GameState = { DamageDealtByHeroRecord = {}, DamageDealtByEnemiesRecord = {},
    DamageDealtByCharmedEnemiesRecord = {}, DamageTakenFromRecord = {}, WeaponsUnlocked = {}, WeaponsTouched = {} }
  stock.ScreenState = { ActiveObjectives = {} }
  stock.FrameState = { DeferredDamagePresentation = {} }
  stock.WeaponData = { EnemyBolt = { Name = "EnemyBolt" } }
  stock.ProjectileData = { EnemyBolt = { Name = "EnemyBolt" } }
  stock.EffectData = {}
  stock._worldTime = 10
  stock.RandomChance = function() return false end

  local killCount = 0
  local lastStandChecks = 0
  local lastStandRescues = 0
  local damageHeroCalls = 0
  local origDamageHero = stock.DamageHero
  stock.DamageHero = function(victim, triggerArgs)
    damageHeroCalls = damageHeroCalls + 1
    return origDamageHero(victim, triggerArgs)
  end
  stock.CheckLastStand = function(victim, triggerArgs)
    lastStandChecks = lastStandChecks + 1
    if type(victim.LastStands) == "table" and #victim.LastStands > 0 then
      table.remove(victim.LastStands)
      victim.Health = 50
      lastStandRescues = lastStandRescues + 1
      return true
    end
    return false
  end
  stock.Kill = function(victim, triggerArgs)
    killCount = killCount + 1
    victim.IsDead = true
  end

  for _, name in ipairs({ "GenericDamagePresentation", "CreateHealthBar", "UpdateHealthBar", "SetAnimation",
      "BlockedDamageInvulnerablePresentation", "CheckOnDamagedPowers", "CalculateManaGain", "CancelFishing",
      "CheckInvulnerabilityFrameTrigger", "UpdateHealthUI", "Shake", "PlaySound", "CreateAnimation",
      "HeroDamagePresentation", "PlayVoiceLines", "MarkObjectiveFailed", "PerfectClearObjectiveFailedPresentation",
      "DisplayDamageText", "ValidateCheckpoint", "DamagePresentation", "ArmorDamagePresentation",
      "SpecialHitPresentation", "HealthTickDecrementPresentation", "OnHealthBufferDamage", "TriggerCooldown",
      "thread", "resume", "DebugAssert" }) do
    stock[name] = noop
  end
  stock.IsScreenOpen = function() return false end
  stock.IsCharmed = function() return false end

  local hostHero = stock.CreateNewHero(nil, { WeaponName = stock.HeroData.DefaultWeapon })
  local guestHero = stock.CreateNewHero(nil, { WeaponName = stock.HeroData.DefaultWeapon })
  hostHero.ObjectId, guestHero.ObjectId = 40000, 1000002
  hostHero.Health, hostHero.MaxHealth = 100, 100
  guestHero.Health, guestHero.MaxHealth = 100, 100
  guestHero.HealthBuffer = 0
  guestHero.LastStands = {}
  for _, hero in ipairs({ hostHero, guestHero }) do
    for key in pairs(stock.PreCacheTraitValues or {}) do
      hero.HeroTraitValuesCache[key] = hero.HeroTraitValuesCache[key] or {}
    end
    hero.HeroTraitValuesCache.OnDamageEnemyFunction = hero.HeroTraitValuesCache.OnDamageEnemyFunction or {}
    hero.InvulnerableFlags, hero.UntargetableFlags, hero.ImmuneToForceFlags, hero.PhasingFlags = {}, {}, {}, {}
  end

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
  stock.ActiveEnemies = {
    [601] = { ObjectId = 601, Name = "Brawler", Health = 200, MaxHealth = 200 },
  }

  local fx = makeEnv(stock)
  local Session = fx.env.import("protocol/session.lua")
  local Game = fx.env.import("hack/game.lua")
  local Adjudicate = fx.env.import("authority/adjudicate.lua")
  local Server = fx.env.import("authority/server.lua")
  local Messages = fx.env.import("protocol/messages.lua")
  local Down = fx.env.import("hack/down.lua")

  local session = Session.new("serve", 4)
  assert(Session.join(session, "Host", 1, 0) == 1)
  assert(Session.join(session, "Guest", 2, 0) == 2)
  local game = Game.new(session)
  game.map = "F_Combat01"
  game.roomLoad = { room = room, name = "F_Combat01", generation = 1, mapState = stock.SessionMapState, run = stock.CurrentRun, encounters = {}, encounterSerial = 0, id = 1 }
  fx.registerGuestHero(game, 2, guestHero, 220, 200)

  -- Hook stock.Damage through production Down.damage!
  local retailDamage = stock.Damage
  stock.Damage = function(victim, args, ...)
    return Down.damage(game, stock, retailDamage, victim, args, ...)
  end

  local adj = Adjudicate.new({ roomInst = 1, simTick = 10 })
  adj:registerSeat(1, { seatGen = 1, isRemote = true, health = 100, maxHealth = 100 })
  adj:registerSeat(2, { seatGen = 1, isRemote = true, health = 100, maxHealth = 100 })
  local srvStub = setmetatable({ game = game, session = session, adjudicate = adj }, Server)
  srvStub:bindAdjudicateCallbacks(adj, true)

  -- 1a. Native Damage on remote seat 2 MUST be suppressed (HP stays 100, DamageHero NOT called).
  stock.Damage(guestHero, { DamageAmount = 25, SourceWeapon = "EnemyBolt" })
  eq(guestHero.Health, 100, "native damage suppressed on remote seat 2")
  eq(damageHeroCalls, 0, "DamageHero not called for suppressed native damage")

  -- 1b. Forged H2TAdjudicated=true outside withAuthorityDamage MUST ALSO be suppressed.
  stock.Damage(guestHero, { DamageAmount = 25, SourceWeapon = "EnemyBolt", H2TAdjudicated = true })
  eq(guestHero.Health, 100, "forged H2TAdjudicated outside withAuthorityDamage suppressed")
  eq(damageHeroCalls, 0, "DamageHero not called for forged H2TAdjudicated")

  -- Register an enemy projectile for legal E_HURT sequence
  adj:registerProjectileOrTrap({ projKey = 11, sourceKey = 601, weaponName = "EnemyBolt", damage = 20, spawnTick = 10, nonPiercing = false })
  adj:registerProjectileOrTrap({ projKey = 12, sourceKey = 601, weaponName = "EnemyBolt", damage = 15, spawnTick = 10, nonPiercing = false })
  adj:registerProjectileOrTrap({ projKey = 13, sourceKey = 601, weaponName = "EnemyBolt", damage = 30, spawnTick = 10, nonPiercing = false })
  adj:registerProjectileOrTrap({ projKey = 14, sourceKey = 601, weaponName = "EnemyBolt", damage = 30, spawnTick = 10, nonPiercing = false })
  adj:registerProjectileOrTrap({ projKey = 15, sourceKey = 601, weaponName = "EnemyBolt", damage = 30, spawnTick = 10, nonPiercing = false })

  -- 1c. Survival damage (100 -> 80) via REAL retail Damage -> DamageHero!
  local r1 = adj:handleHurt(Messages.eHurt(Messages.env(2, 1, 1, 0, 10, 1.0), {
    hurtId = 1, producer = "client", sourceKey = 601, sourceActionSeq = adj.projTrapTombstones[11].sourceActionSeq,
    projKey = 11, subHitIdx = 0, weaponName = "EnemyBolt", heroPos = { x = 220, y = 200 },
  }), 10)
  eq(r1.accepted, true, "survival E_HURT accepted")
  eq(guestHero.Health, 80, "REAL retail Damage reduced guestHero HP 100 -> 80")
  eq(adj:getSeat(2).health, 80, "adjudicate seat health synced to 80")
  eq(damageHeroCalls, 1, "retail DamageHero invoked strictly once inside Damage")
  eq(stock.CurrentRun.TotalDamageTaken, 20, "retail DamageHero recorded TotalDamageTaken == 20")
  eq(stock.CurrentRun.DamageTakenFromRecord.Brawler, 20, "retail DamageHero recorded DamageTakenFromRecord.Brawler == 20")
  eq(stock.CurrentRun.Hero, hostHero, "CurrentRun.Hero restored after guest Damage")

  -- 1d. HealthBuffer (shield) absorption via REAL retail ProcessHealthBuffer!
  guestHero.HealthBuffer = 25
  local r2 = adj:handleHurt(Messages.eHurt(Messages.env(2, 1, 1, 0, 10, 1.1), {
    hurtId = 2, producer = "client", sourceKey = 601, sourceActionSeq = adj.projTrapTombstones[12].sourceActionSeq,
    projKey = 12, subHitIdx = 0, weaponName = "EnemyBolt", heroPos = { x = 220, y = 200 },
  }), 10)
  eq(r2.accepted, true, "shielded E_HURT accepted")
  eq(guestHero.HealthBuffer, 10, "retail ProcessHealthBuffer absorbed 15 of 25 shield -> 10 remaining")
  eq(guestHero.Health, 80, "guestHero HP protected by HealthBuffer (still 80)")
  eq(damageHeroCalls, 2, "DamageHero called once for shielded hit")

  -- Deplete remaining 10 shield with a 30 damage hit (retail shield breaks without HP bleed)
  local r3 = adj:handleHurt(Messages.eHurt(Messages.env(2, 1, 1, 0, 10, 1.2), {
    hurtId = 3, producer = "client", sourceKey = 601, sourceActionSeq = adj.projTrapTombstones[13].sourceActionSeq,
    projKey = 13, subHitIdx = 0, weaponName = "EnemyBolt", heroPos = { x = 220, y = 200 },
  }), 10)
  eq(r3.accepted, true, "shield-break E_HURT accepted")
  eq(guestHero.HealthBuffer, 0, "HealthBuffer depleted to 0")
  eq(guestHero.Health, 80, "retail shield-gate protected HP on break")

  -- 1e. LastStand rescue via REAL retail Damage -> CheckLastStand!
  guestHero.Health = 10
  guestHero.LastStands = { { Name = "ExtraChance" } }
  local r4 = adj:handleHurt(Messages.eHurt(Messages.env(2, 1, 1, 0, 10, 1.3), {
    hurtId = 4, producer = "client", sourceKey = 601, sourceActionSeq = adj.projTrapTombstones[14].sourceActionSeq,
    projKey = 14, subHitIdx = 0, weaponName = "EnemyBolt", heroPos = { x = 220, y = 200 },
  }), 10)
  eq(r4.accepted, true, "LastStand E_HURT accepted")
  eq(lastStandChecks, 1, "retail Damage invoked CheckLastStand")
  eq(lastStandRescues, 1, "LastStand rescued hero")
  eq(guestHero.Health, 50, "hero revived to 50 HP by LastStand")
  eq(killCount, 0, "Kill NOT called when CheckLastStand rescues hero")
  eq(adj:getSeat(2).alive, true, "adjudicate seat stays alive after LastStand")

  -- 1f. Lethal damage (no LastStand) -> REAL retail Damage -> Kill!
  guestHero.Health = 15
  guestHero.LastStands = {}
  local r5 = adj:handleHurt(Messages.eHurt(Messages.env(2, 1, 1, 0, 10, 1.4), {
    hurtId = 5, producer = "client", sourceKey = 601, sourceActionSeq = adj.projTrapTombstones[15].sourceActionSeq,
    projKey = 15, subHitIdx = 0, weaponName = "EnemyBolt", heroPos = { x = 220, y = 200 },
  }), 10)
  eq(r5.accepted, true, "lethal E_HURT accepted")
  eq(guestHero.Health, 0, "guestHero HP dropped to 0")
  eq(killCount, 1, "retail Damage invoked Kill exactly once on lethal hit")
  eq(guestHero.IsDead, true, "guestHero marked IsDead")
  eq(adj:getSeat(2).alive, false, "adjudicate seat marked not alive")
end)

-- ============================================================================
-- Test 2: Opus Blocker N-2 — Remote Guest Attacks Deal Strictly 1x Damage (No 2x Double-Damage)
-- Plus exemption for authority-owned sustained weapons/projectiles!
-- ============================================================================
runTest("2. Opus Blocker N-2: remote seat enemy damage suppressed natively so E_HIT deals strictly 1x (sustained authority weapons exempted)", function()
  local fx = makeEnv()
  local Session = fx.env.import("protocol/session.lua")
  local Game = fx.env.import("hack/game.lua")
  local Server = fx.env.import("authority/server.lua")
  local Messages = fx.env.import("protocol/messages.lua")
  local NetBudget = fx.env.import("protocol/net_budget.lua")
  local SteamTransport = fx.env.import("net/steam_transport.lua")
  local BinWire = fx.env.import("protocol/bin_wire.lua")
  local Down = fx.env.import("hack/down.lua")

  local session = Session.new("serve", 4)
  local game = Game.new(session)
  game.map = "F_Combat01"
  game.roomLoad = {
    room = fx.g.CurrentRun.CurrentRoom, name = "F_Combat01", generation = 1,
    mapState = fx.g.SessionMapState, run = fx.g.CurrentRun, encounters = {}, encounterSerial = 0, id = 1,
  }

  local enemy = { ObjectId = 601, Name = "Brawler", Health = 200, MaxHealth = 200, IsDead = false }
  fx.g.ActiveEnemies[601] = enemy
  fx.positions[601] = { X = 250, Y = 200 }

  local guestHero = {
    ObjectId = 1000002, Name = "_PlayerUnit", Health = 100, MaxHealth = 100,
    Traits = {}, TraitDictionary = {}, InvulnerableFlags = {}, UntargetableFlags = {}, PhasingFlags = {},
  }

  -- Wire production Down.damage hook on fx.g.Damage!
  local rawDamage = fx.g.Damage
  fx.g.Damage = function(victim, triggerArgs, ...)
    return Down.damage(game, fx.g, rawDamage, victim, triggerArgs, ...)
  end

  -- Simulate FireWeaponFromUnit triggering a native OnHit -> Damage on enemy 601!
  local origFire = fx.g.FireWeaponFromUnit
  fx.g.FireWeaponFromUnit = function(args)
    origFire(args)
    if args and args.Id == guestHero.ObjectId then
      fx.g.Damage(enemy, {
        DamageAmount = 15,
        AttackerTable = guestHero,
        AttackerId = guestHero.ObjectId,
        SourceWeapon = args.Weapon,
        SourceProjectile = args.Weapon == "WeaponCastArm" and "ProjectileCast" or "ProjectileDaggerSliceLeft",
      })
    end
  end

  local now = 10.0
  local clock = function() return now end
  local pipe = makeSteamPipe()
  local server = assert(Server.liveSteam(pipe.serverApi, 0, game, clock))

  local _, c1 = pipe.connectClient("76561198000010001", SteamTransport, clock)
  c1:send(Messages.hello("P1", nil, 2, nil, BinWire.VERSION)); c1:flush()
  local _, c2 = pipe.connectClient("76561198000010002", SteamTransport, clock)
  c2:send(Messages.hello("P2", nil, 2, nil, BinWire.VERSION)); c2:flush()
  server:poll()
  fx.registerGuestHero(game, 2, guestHero, 220, 200)

  -- Tick 1: record enemy snapshot
  server:step()
  c1:drain(); c2:drain()

  -- Seat 2 fires WeaponDagger (triggers native Damage inside FireWeaponFromUnit) AND sends E_HIT!
  local env2 = Messages.env(2, 1, 1, 0, server.tick, now)
  c2:send(Messages.eAtkFire(env2, {
    actionId = 1, weaponName = "WeaponDagger", origin = { x = 220, y = 200, z = 0 }, aimAngle = 0,
  }), { lane = NetBudget.LANE_EVENT })
  c2:send(Messages.eHit(env2, {
    attackId = 1, hitSeq = 1, targetKey = 601, targetPos = { x = 250, y = 200 },
    weaponName = "WeaponDagger", sourceProjectile = "ProjectileDaggerSliceLeft",
  }), { lane = NetBudget.LANE_EVENT })
  c2:flush()

  now = now + NetBudget.SIM_DT
  server:step()

  -- Native damage was suppressed; ONLY adjudicated E_HIT (20) applied -> 200 - 20 = 180 (NEVER double-counted!)
  eq(enemy.Health, 180, "remote WeaponDagger deals strictly 1x damage (200 - 20 = 180, zero native double-count)")
  eq(fx.callCounts.Damage or 0, 1, "underlying Damage executed strictly once")

  -- Also verify suppression works when only AttackerId is provided (AttackerTable == nil)
  fx.g.Damage(enemy, {
    DamageAmount = 20,
    AttackerId = guestHero.ObjectId,
    SourceWeapon = "WeaponDagger",
    SourceProjectile = "ProjectileDaggerSliceLeft",
  })
  eq(enemy.Health, 180, "native enemy damage with only AttackerId also suppressed")

  -- Authority-owned sustained weapon (`WeaponCastArm` / `ProjectileCast`):
  -- client E_HIT is rejected (`authority_owned_projectile`), native authority Damage MUST pass through 1x!
  local env2b = Messages.env(2, 1, 1, 0, server.tick, now)
  c2:send(Messages.eAtkFire(env2b, {
    actionId = 2, weaponName = "WeaponCastArm", origin = { x = 220, y = 200, z = 0 }, aimAngle = 0,
  }), { lane = NetBudget.LANE_EVENT })
  c2:send(Messages.eHit(env2b, {
    attackId = 2, hitSeq = 1, targetKey = 601, targetPos = { x = 250, y = 200 },
    weaponName = "WeaponCastArm", sourceProjectile = "ProjectileCast",
  }), { lane = NetBudget.LANE_EVENT })
  c2:flush()

  now = now + NetBudget.SIM_DT
  server:step()

  eq(enemy.Health, 165, "sustained authority WeaponCastArm applies strictly 1x native damage (180 - 15 = 165)")
  eq(fx.callCounts.Damage or 0, 2, "underlying Damage executed once for sustained authority weapon")
end)

-- ============================================================================
-- Test 3: Astra Blocker #2 — Real ViewSnapshot "3:p7" Projectile -> stepAdjudicateThreats
-- -> Legal E_HURT(projKey = 7) -> 1x Hit + ExpireProjectiles(nativeObjectId) + 2nd Seat proj_consumed
-- ============================================================================
runTest("3. Astra Blocker #2: ViewSnapshot '3:p7' projectile maps cleanly to u32 projKey=7, legal E_HURT consumes once and expires native ID", function()
  local fx = makeEnv()
  local Session = fx.env.import("protocol/session.lua")
  local Game = fx.env.import("hack/game.lua")
  local Server = fx.env.import("authority/server.lua")
  local WorldView = fx.env.import("hack/world_view.lua")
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

  local _, c1 = pipe.connectClient("76561198000020001", SteamTransport, clock)
  c1:send(Messages.hello("P1", nil, 2, nil, BinWire.VERSION)); c1:flush()
  local _, c2 = pipe.connectClient("76561198000020002", SteamTransport, clock)
  c2:send(Messages.hello("P2", nil, 2, nil, BinWire.VERSION)); c2:flush()
  server:poll()
  fx.registerGuestHero(game, 2, guestHero, 220, 200)

  -- Step 1: installs WorldView hooks and enters room inst=3
  server:step()
  eq(server.adjudicate.roomInst, 3, "roomInst == 3")
  c1:drain(); c2:drain()

  -- Spawn 7 enemy projectiles through hooked CreateProjectileFromUnit so the 7th is "3:p7" (nativeId = 907)!
  local seventhNativeId = nil
  for i = 1, 7 do
    seventhNativeId = fx.g.CreateProjectileFromUnit({
      Name = "BrawlerShot", Id = 601, Angle = 180, LocationX = 220, LocationY = 200,
    })
  end
  eq(seventhNativeId, 907, "7th native projectile ObjectId == 907")
  eq(WorldView.resolveNativeProjectileId(game, 7), 907, "resolveNativeProjectileId(7) == 907")
  eq(WorldView.resolveNativeProjectileId(game, "3:p7"), 907, "resolveNativeProjectileId('3:p7') == 907")

  -- Step 2: real ViewSnapshot emits "3:p7" with id=7; stepAdjudicateThreats registers tombstone under u32 key 7!
  now = now + NetBudget.SIM_DT
  local stepRes = server:step()
  local rawSnap = stepRes.view.rawSnap
  eq(Messages.validSnap2(rawSnap), true, "ViewSnapshot with projectile id=seq passes strict Messages.validSnap2")

  local foundP7 = nil
  for _, e in ipairs(rawSnap.ents) do
    if e.k == "3:p7" then foundP7 = e; break end
  end
  ok(foundP7 ~= nil, "ViewSnapshot contains projectile entity k='3:p7'")
  eq(foundP7.id, 7, "projectile entity '3:p7' carries numeric room-unique u32 id=7")

  local tomb7 = server.adjudicate.projTrapTombstones[7]
  ok(tomb7 ~= nil, "stepAdjudicateThreats registered tombstone under canonical u32 key 7")
  eq(tomb7.wireKey, "3:p7", "tombstone retains wireKey='3:p7'")
  eq(tomb7.nativeObjectId, 907, "tombstone retains nativeObjectId=907")
  eq(server.adjudicate.projTrapTombstones["3:p7"], nil, "no disjoint string tombstone key '3:p7'")

  -- Seat 2 sends a 100% legal Messages.eHurt with u32 projKey=7!
  local hurtMsg2 = Messages.eHurt(Messages.env(2, 1, 3, 0, server.tick, now), {
    hurtId = 1, producer = "client", sourceKey = 601, sourceActionSeq = tomb7.sourceActionSeq,
    projKey = 7, subHitIdx = 0, weaponName = "BrawlerShot", heroPos = { x = 220, y = 200 },
  })
  eq(Messages.validEHurt(hurtMsg2), true, "legal E_HURT with u32 projKey=7 validates")
  c2:send(hurtMsg2, { lane = NetBudget.LANE_EVENT }); c2:flush()

  now = now + NetBudget.SIM_DT
  server:step()

  eq(guestHero.Health, 90, "seat 2 took 10 dmg from legal E_HURT(projKey=7)")
  eq(fx.callCounts.ExpireProjectiles or 0, 1, "ExpireProjectiles called once")
  local expCall = nil
  for _, c in ipairs(fx.calls) do if c.name == "ExpireProjectiles" then expCall = c.args end end
  eq(expCall and expCall.Id, 907, "ExpireProjectiles targeted exact nativeObjectId=907 (NOT seq 7!)")

  -- Seat 1 tries to report E_HURT on the same non-piercing projectile 7 -> rejected with proj_consumed!
  local rDup = server.adjudicate:handleHurt(Messages.eHurt(Messages.env(1, 1, 3, 0, server.tick, now), {
    hurtId = 1, producer = "client", sourceKey = 601, sourceActionSeq = tomb7.sourceActionSeq,
    projKey = 7, subHitIdx = 0, weaponName = "BrawlerShot", heroPos = { x = 100, y = 200 },
  }), server.tick)
  eq(rDup.accepted, false, "second seat E_HURT on consumed non-piercing projectile rejected")
  eq(rDup.reason, "proj_consumed", "reject reason == proj_consumed")
  eq(fx.g.CurrentRun.Hero.Health, 100, "seat 1 HP untouched")
  eq(fx.callCounts.ExpireProjectiles or 0, 1, "ExpireProjectiles NOT called a second time")
end)

-- ============================================================================
-- Test 4: Opus Blocker N-1 + Astra Major #11 — Room Change Pose Re-Seed, Non-H2TPoseStep
-- Teleport Sync, and Authority IsLocationBlocked Wall Rejection + Phasing Exemption
-- ============================================================================
runTest("4. Opus N-1 & Astra #11: room transition re-seeds pose (no old-room yank), external Teleport syncs, and IsLocationBlocked rejects walls with phasing exemption", function()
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

  -- Wall at x >= 208 in room 11 (retail PowersLogic.lua:5082 relative OffsetX/OffsetY signature)
  local wallEnabled = false
  fx.g.IsLocationBlocked = function(args)
    if not wallEnabled or type(args) ~= "table" then return false end
    local base = args.Id and fx.positions[args.Id] or nil
    if base then
      local tx = base.X + (tonumber(args.OffsetX) or 0)
      return tx >= 208
    end
    local loc = args.Location
    return loc ~= nil and loc.X >= 208
  end

  local session = Session.new("serve", 4)
  local game = Game.new(session)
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

  local _, c1 = pipe.connectClient("76561198000030001", SteamTransport, clock)
  c1:send(Messages.hello("P1", nil, 2, nil, BinWire.VERSION)); c1:flush()
  local _, c2 = pipe.connectClient("76561198000030002", SteamTransport, clock)
  c2:send(Messages.hello("P2", nil, 2, nil, BinWire.VERSION)); c2:flush()
  server:poll()
  -- Room 10: guest hero stands at exit (1500, 300)
  fx.registerGuestHero(game, 2, guestHero, 1500, 300)

  server:step()
  eq(server.adjudicate.roomInst, 10, "room 10 active")
  eq(server.adjudicate:getSeat(2).pose.x, 1500, "room 10 seat 2 pose seeded at (1500,300)")
  eq(server.adjudicate:getSeat(2).pose.y, 300, "room 10 seat 2 pose.y == 300")
  c1:drain(); c2:drain()

  -- Transition to room 11: guest hero spawns at (200, 900)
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

  now = now + NetBudget.SIM_DT
  server:step()

  eq(server.adjudicate.roomInst, 11, "room transitioned to 11")
  eq(server.adjudicate:getSeat(2).pose.x, 200, "adjudicator seat 2 pose re-seeded to new room x=200 (NOT 1500!)")
  eq(server.adjudicate:getSeat(2).pose.y, 900, "adjudicator seat 2 pose re-seeded to new room y=900 (NOT 300!)")
  eq(server.adjudicate:getSeat(2).tpEpoch, 1, "tpEpoch bumped to 1 on room transition")

  -- Client receives Lane 0 room(11) + Lane 0 anchor E_POSE(roomInst=11, tpEpoch=1, x=200, y=900)!
  local room11Items = c2:drain()
  local anchorPose = nil
  for _, it in ipairs(room11Items) do
    if it.kind == "E_POSE" and it.msg.env.roomInst == 11 then anchorPose = it.msg end
  end
  ok(anchorPose ~= nil, "server sent Lane 0 E_POSE anchor rebound on room change")
  eq(anchorPose.x, 200, "anchor E_POSE.x == 200")
  eq(anchorPose.y, 900, "anchor E_POSE.y == 900")
  eq(anchorPose.env.tpEpoch, 1, "anchor E_POSE.tpEpoch == 1")

  -- Client Predictor reconciles anchor and sends its FIRST new-room E_POSE -> DIRECTLY ACCEPTED!
  local pred = Predictor.new({ seat = 2 })
  pred:reconcileTeleport(anchorPose, anchorPose.env.tpEpoch)
  local intent = Phi.empty(); intent.move = { x = 0.2, y = 0 }
  local firstPose = pred:step(intent, 1 / 30).pose
  firstPose.env.viewTick = server.tick
  c2:send(firstPose, { lane = NetBudget.LANE_SNAPSHOT }); c2:flush()

  now = now + NetBudget.SIM_DT
  server:step()
  eq(server.adjudicate.stats.poseAccepted, 1, "first new-room E_POSE directly accepted")
  ok(math.abs(fx.positions[guestHero.ObjectId].X - 203.6) < 2.0, "authority guest hero stepped smoothly near x~203.6 (NEVER yanked to 1500!)")
  eq(fx.positions[guestHero.ObjectId].Y, 900, "authority guest hero y stayed 900 (NEVER yanked to 300!)")
  c2:drain()

  -- Part B: Astra Major #11 — Authority IsLocationBlocked collision rejection & phasing exemption!
  wallEnabled = true
  local tpBeforeWall = fx.callCounts.Teleport or 0
  local blockedPose = Messages.ePose(Messages.env(2, 1, 11, server.adjudicate:getSeat(2).tpEpoch, server.tick, now), {
    x = 210, y = 900, z = 0, vx = 300, vy = 0, vz = 0, aimAngle = 0, mode = "walk", ackSnapTick = server.tick,
  })
  c2:send(blockedPose, { lane = NetBudget.LANE_SNAPSHOT }); c2:flush()
  now = now + NetBudget.SIM_DT
  server:step()
  eq(fx.callCounts.Teleport or 0, tpBeforeWall, "blocked wall E_POSE NEVER calls native Teleport")
  eq(server.adjudicate.stats.poseRejected, 1, "wall E_POSE rejected by authority isLocationBlocked")
  eq(server.adjudicate:getSeat(2).tpEpoch, 2, "tpEpoch bumped to 2 on wall rejection rebound")
  c2:drain()

  -- Enable hero phasing flag -> phasing exemption allows passing through blocked tile!
  guestHero.PhasingFlags = { DashPhase = true }
  now = now + NetBudget.SIM_DT
  server:step() -- syncs hero.PhasingFlags into st.phasingFlags
  local phasingPose = Messages.ePose(Messages.env(2, 1, 11, server.adjudicate:getSeat(2).tpEpoch, server.tick, now), {
    x = 210, y = 900, z = 0, vx = 300, vy = 0, vz = 0, aimAngle = 0, mode = "walk", ackSnapTick = server.tick,
  })
  c2:send(phasingPose, { lane = NetBudget.LANE_SNAPSHOT }); c2:flush()
  now = now + NetBudget.SIM_DT
  server:step()
  eq(server.adjudicate.stats.poseAccepted, 2, "phasing hero exempted from isLocationBlocked")
  eq(fx.positions[guestHero.ObjectId].X, 210, "phasing hero stepped cleanly to x=210")
  guestHero.PhasingFlags = {}
  wallEnabled = false
  c2:drain()

  -- Part C: Non-H2TPoseStep authority Teleport (e.g., Boss teleport / entrance alignment)
  fx.g.Teleport({ Id = guestHero.ObjectId, OffsetX = 650, OffsetY = 420 })
  now = now + NetBudget.SIM_DT
  server:step()
  eq(server.adjudicate:getSeat(2).pose.x, 650, "external authority Teleport updated adjudicate pose.x to 650")
  eq(server.adjudicate:getSeat(2).pose.y, 420, "external authority Teleport updated adjudicate pose.y to 420")
  eq(server.adjudicate:getSeat(2).tpEpoch, 3, "external authority Teleport bumped tpEpoch to 3")
  local tpItems = c2:drain()
  local sawTpAnchor = false
  for _, it in ipairs(tpItems) do
    if it.kind == "E_POSE" and it.msg.x == 650 and it.msg.y == 420 and it.msg.env.tpEpoch == 3 then
      sawTpAnchor = true
    end
  end
  ok(sawTpAnchor, "external authority Teleport emitted Lane 0 E_POSE anchor rebound (650, 420, tpEpoch=3)")
end)

-- ============================================================================
-- Test 5: Astra Major #7 — Same-Room Reconnect opId=1 Dedup Scoped by seatGen
-- ============================================================================
runTest("5. Astra Major #7: same-room reconnect seatGen=2 admits opId=1 for E_INTERACT & E_HUB_CLAIM while blocking same-gen dup & stale gen", function()
  local fx = makeEnv()
  local Adjudicate = fx.env.import("authority/adjudicate.lua")
  local Messages = fx.env.import("protocol/messages.lua")

  local adj = Adjudicate.new({ roomInst = 5, simTick = 10 })
  adj:registerSeat(1, { seatGen = 1 })

  -- E_INTERACT: gen 1 opId=1 -> accepted; dup gen 1 opId=1 -> rejected
  local i1 = Messages.eInteract(Messages.env(1, 1, 5, 0, 10, 1.0), {
    opId = 1, targetObjectId = 701, interactKind = "use", heroPos = { x = 10, y = 20 },
  })
  eq(adj:dispatch(1, i1, 10).accepted, true, "gen 1 opId=1 interact accepted")
  local i1Dup = adj:dispatch(1, i1, 11)
  eq(i1Dup.accepted, false, "gen 1 duplicate opId=1 rejected")
  eq(i1Dup.reason, "duplicate_interact", "reason == duplicate_interact")

  -- E_HUB_CLAIM: gen 1 opToken=1 -> accepted; dup gen 1 opToken=1 -> rejected
  local h1 = Messages.eHubClaim(Messages.env(1, 1, 5, 0, 10, 1.0), {
    opToken = 1, payload = { kind = "shrine_lease", op = "acquire" },
  })
  eq(adj:dispatch(1, h1, 10).accepted, true, "gen 1 opToken=1 hubClaim accepted")
  local h1Dup = adj:dispatch(1, h1, 11)
  eq(h1Dup.accepted, false, "gen 1 duplicate opToken=1 hubClaim rejected")
  eq(h1Dup.reason, "duplicate_hub_claim", "reason == duplicate_hub_claim")

  -- Same-room reconnect: seat 1 re-registers with seatGen=2 in the SAME roomInst=5!
  adj:registerSeat(1, { seatGen = 2 })

  local i2 = Messages.eInteract(Messages.env(1, 2, 5, 0, 12, 2.0), {
    opId = 1, targetObjectId = 701, interactKind = "use", heroPos = { x = 10, y = 20 },
  })
  eq(adj:dispatch(1, i2, 12).accepted, true, "reconnected gen 2 opId=1 interact ACCEPTED (not false duplicate!)")
  eq(adj:dispatch(1, i2, 13).reason, "duplicate_interact", "gen 2 duplicate opId=1 still rejected")

  local h2 = Messages.eHubClaim(Messages.env(1, 2, 5, 0, 12, 2.0), {
    opToken = 1, payload = { kind = "shrine_lease", op = "acquire" },
  })
  eq(adj:dispatch(1, h2, 12).accepted, true, "reconnected gen 2 opToken=1 hubClaim ACCEPTED")
  eq(adj:dispatch(1, h2, 13).reason, "duplicate_hub_claim", "gen 2 duplicate opToken=1 still rejected")

  -- Old generation gen 1 still rejected as stale_seat_gen!
  local iOld = Messages.eInteract(Messages.env(1, 1, 5, 0, 14, 2.5), {
    opId = 2, targetObjectId = 701, interactKind = "use", heroPos = { x = 10, y = 20 },
  })
  eq(adj:dispatch(1, iOld, 14).reason, "stale_seat_gen", "old gen 1 interact rejected as stale_seat_gen")
end)

-- ============================================================================
-- Test 6: Envelope Guards on E_LEAVE / E_ROOM_READY / Consensus
-- ============================================================================
runTest("6. Stale E_LEAVE/E_ROOM_READY/consensus rejected by validateEnvelope", function()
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

  -- Track consensus side-effects
  local counts = { roomReady = 0, exitVote = 0, talk = 0, boon = 0, cutscene = 0, runClear = 0, hubBuy = 0, hubGift = 0, hubDepart = 0, rerollStore = 0 }
  function game:RoomSyncReady() counts.roomReady = counts.roomReady + 1 end
  function game:ExitVote() counts.exitVote = counts.exitVote + 1; return "ok" end
  function game:Talk() counts.talk = counts.talk + 1; return "ok" end
  function game:ChooseBoon() counts.boon = counts.boon + 1; return { id = 1 } end
  function game:CutsceneReport() counts.cutscene = counts.cutscene + 1 end
  function game:RunClearClose() counts.runClear = counts.runClear + 1; return "ok" end
  function game:WorldBuy() counts.hubBuy = counts.hubBuy + 1; return "ok" end
  function game:HubGift() counts.hubGift = counts.hubGift + 1; return "ok" end
  function game:HubDepart() counts.hubDepart = counts.hubDepart + 1; return "ok" end

  -- Setup shop options, sell options, and RerollStore on CurrentRoom!
  fx.g.GameState.Resources = { Money = 100 }
  fx.g.CurrentRun.Hero.Traits = { { Name = "ZeusWeaponBoon" } }
  fx.g.CurrentRun.NumRerolls = 2
  fx.g.CurrentRun.CurrentRoom.Store = {
    StoreOptions = {
      [1] = { Name = "HealthItem", Type = "Consumable", ResourceCosts = { Money = 50 }, HealAmount = 20 },
    },
  }
  fx.g.CurrentRun.CurrentRoom.SellOptions = {
    [1] = { Name = "ZeusWeaponBoon", Value = 75 },
  }
  fx.g.CurrentRun.Hero.Health = 70
  fx.g.RerollStore = function() counts.rerollStore = counts.rerollStore + 1 end

  local now = 40.0
  local clock = function() return now end
  local pipe = makeSteamPipe()
  local server = assert(Server.liveSteam(pipe.serverApi, 0, game, clock))

  -- Connect Alice (gen=1), disconnect, reconnect (gen=2)
  local _, c1 = pipe.connectClient("76561198000040001", SteamTransport, clock)
  c1:send(Messages.hello("Alice", nil, 2, nil, BinWire.VERSION)); c1:flush()
  server:step(); c1:drain()
  c1:close("drop"); server:poll()

  local _, c2 = pipe.connectClient("76561198000040002", SteamTransport, clock)
  c2:send(Messages.hello("Alice", nil, 2, nil, BinWire.VERSION)); c2:flush()
  server:step()
  local welcome2 = c2:drain()[1].msg
  eq(welcome2.generation, 2, "reconnected Alice has generation == 2")

  -- Send STALE generation (seatGen=1) E_ROOM_READY, E_LEAVE, and all consensus boundaries!
  local staleEnv = Messages.env(1, 1, 1, 0, server.tick, now)
  c2:send(Messages.eRoomReady(staleEnv), { lane = NetBudget.LANE_EVENT })
  c2:send(Messages.eExitVote(staleEnv, { voteId = 1, op = "propose", doorId = 703 }), { lane = NetBudget.LANE_EVENT })
  c2:send(Messages.eTalk(staleEnv, { dlgId = 1, op = "advance" }), { lane = NetBudget.LANE_EVENT })
  c2:send(Messages.eBoonChoose(staleEnv, { opToken = 1, choiceIdx = 1 }), { lane = NetBudget.LANE_EVENT })
  c2:send(Messages.eCutscene(staleEnv, { cutId = 1, op = "skip" }), { lane = NetBudget.LANE_EVENT })
  c2:send(Messages.eRunClearClose(staleEnv, { clearId = 1 }), { lane = NetBudget.LANE_EVENT })
  c2:send(Messages.eHubBuy(staleEnv, { buyId = 1, op = "propose", itemName = "CauldronItem" }), { lane = NetBudget.LANE_EVENT })
  c2:send(Messages.eHubGift(staleEnv, { opToken = 1, npcId = "NPC_Hecate", resourceName = "GiftPoints", amount = 1 }), { lane = NetBudget.LANE_EVENT })
  c2:send(Messages.eHubDepart(staleEnv, { kind = "run", doorId = 703 }), { lane = NetBudget.LANE_EVENT })
  c2:send(Messages.eLeave(staleEnv, { reason = "stale_old_conn" }), { lane = NetBudget.LANE_EVENT })
  c2:flush()

  now = now + NetBudget.SIM_DT
  server:step()

  -- ZERO side-effects executed and connection MUST remain open!
  for k, v in pairs(counts) do
    eq(v, 0, "stale seatGen=1 never triggered " .. k)
  end
  eq(#server.peers, 1, "stale E_LEAVE did NOT close gen=2 connection")
  ok(not server.peers[1].stream.closing and not server.peers[1].stream.closed, "gen=2 peer stream remains open")
  c2:drain()

  -- Valid generation (seatGen=2) E_ROOM_READY executes!
  local goodEnv = Messages.env(1, 2, 1, 0, server.tick, now)
  c2:send(Messages.eRoomReady(goodEnv), { lane = NetBudget.LANE_EVENT }); c2:flush()
  now = now + NetBudget.SIM_DT
  server:step()
  eq(counts.roomReady, 1, "valid seatGen=2 E_ROOM_READY passed envelope check and ran")

  -- Valid seatGen=2 E_LEAVE gracefully closes the connection!
  c2:send(Messages.eLeave(goodEnv, { reason = "user_quit" }), { lane = NetBudget.LANE_EVENT }); c2:flush()
  now = now + NetBudget.SIM_DT
  server:step()
  ok(server.peers[1] == nil or server.peers[1].stream.closing or server.peers[1].stream.closed,
    "valid seatGen=2 E_LEAVE gracefully closes connection")
end)

-- ============================================================================
-- Test 7: Opus Major N-4 + Astra Major #6 — Server:sendView BinWire.seedBaseline & Boon/Grant Clearing
-- ============================================================================
runTest("7. Opus N-4 & Astra #6: Server:sendView calls BinWire.seedBaseline on Lane 0 sync and syncs boon/grant clear transitions", function()
  local fx = makeEnv()
  local Session = fx.env.import("protocol/session.lua")
  local Game = fx.env.import("hack/game.lua")
  local Server = fx.env.import("authority/server.lua")
  local Messages = fx.env.import("protocol/messages.lua")
  local SteamTransport = fx.env.import("net/steam_transport.lua")
  local BinWire = fx.env.import("protocol/bin_wire.lua")
  local NetBudget = fx.env.import("protocol/net_budget.lua")

  -- Install a spy for BinWire.seedBaseline (counting server-side peer.lane1Codec calls;
  -- W5-B client cacheSnap2Meta also seeds its own c1.peerSnapCodec symmetrically on drain!)
  local seedCalls = {}
  local server = nil
  local prevSeed = BinWire.seedBaseline
  BinWire.seedBaseline = function(codec, tick, state)
    if server and server.peers and server.peers[1] and codec == server.peers[1].lane1Codec then
      seedCalls[#seedCalls + 1] = { codec = codec, tick = tick, state = state }
    end
    if type(prevSeed) == "function" then
      return prevSeed(codec, tick, state)
    end
  end

  local session = Session.new("serve", 4)
  local game = Game.new(session)
  game.map = "F_Combat01"
  game.roomLoad = {
    room = fx.g.CurrentRun.CurrentRoom, name = "F_Combat01", generation = 1,
    mapState = fx.g.SessionMapState, run = fx.g.CurrentRun, encounters = {}, encounterSerial = 0, id = 1,
  }

  local activeBoon = nil
  local activeGrant = nil
  function game:SeatBoons() return activeBoon and { [1] = activeBoon } or {} end
  function game:SeatGrants() return activeGrant and { [1] = activeGrant } or {} end

  local now = 50.0
  local clock = function() return now end
  local pipe = makeSteamPipe()
  server = assert(Server.liveSteam(pipe.serverApi, 0, game, clock))

  local _, c1 = pipe.connectClient("76561198000050001", SteamTransport, clock)
  c1:send(Messages.hello("Alice", nil, 2, nil, BinWire.VERSION)); c1:flush()

  -- Step 1: initial join -> Lane 0 snap2_sync -> BinWire.seedBaseline called!
  server:step()
  eq(#seedCalls, 1, "initial Lane 0 snap2_sync invoked BinWire.seedBaseline")
  eq(seedCalls[1].codec, server.peers[1].lane1Codec, "seedBaseline received peer.lane1Codec")
  eq(seedCalls[1].tick, server.tick, "seedBaseline received view.tick")
  ok(type(seedCalls[1].state) == "table" and type(seedCalls[1].state.entities) == "table", "seedBaseline received lane1State with entities")
  c1:drain()

  -- Step 2: steady state -> Lane 1 delta (no new seedBaseline)
  now = now + NetBudget.SIM_DT
  server:step()
  eq(#seedCalls, 1, "steady-state Lane 1 tick did NOT trigger redundant snap2_sync/seedBaseline")
  c1:drain()

  -- Step 3: Boon menu opens (nil -> "1/1/1") -> Lane 0 snap2_sync + seedBaseline!
  activeBoon = { op = "1/1/1", loot = "ZeusUpgrade", opts = { { n = "ZeusWeaponBoon" } } }
  now = now + NetBudget.SIM_DT
  server:step()
  eq(#seedCalls, 2, "boon open triggered Lane 0 snap2_sync + BinWire.seedBaseline")
  local openItems = c1:drain()
  local sawOpenBoon = false
  for _, it in ipairs(openItems) do
    if it.kind == "snap2" and it.msg.own and it.msg.own.boon and it.msg.own.boon.op == "1/1/1" then
      sawOpenBoon = true
    end
  end
  ok(sawOpenBoon, "client received snap2_sync with own.boon.op == '1/1/1'")

  -- Step 4: Steady state while boon stays open -> Lane 1 (no extra sync!)
  now = now + NetBudget.SIM_DT
  server:step()
  eq(#seedCalls, 2, "unchanged open boon stayed on Lane 1")
  c1:drain()

  -- Step 5: Boon menu CLOSES ("1/1/1" -> nil) -> MUST immediately trigger Lane 0 snap2_sync to sync clear!
  activeBoon = nil
  now = now + NetBudget.SIM_DT
  server:step()
  eq(#seedCalls, 3, "boon CLEAR ('1/1/1' -> nil) immediately triggered Lane 0 snap2_sync + BinWire.seedBaseline")
  local clearItems = c1:drain()
  local sawClearedSnap = false
  for _, it in ipairs(clearItems) do
    if it.kind == "snap2" and it.msg._lane1 ~= true and (it.msg.own == nil or it.msg.own.boon == nil) then
      sawClearedSnap = true
    end
  end
  ok(sawClearedSnap, "client received Lane 0 snap2_sync clearing own.boon")

  -- Step 6: Steady state after clear -> back to Lane 1!
  now = now + NetBudget.SIM_DT
  server:step()
  eq(#seedCalls, 3, "post-clear steady state returned to Lane 1")
  c1:drain()

  -- Step 7: Grant appears (nil -> seq=1) then clears (seq=1 -> nil) -> both trigger Lane 0 snap2_sync!
  activeGrant = { seq = 1, loot = "ZeusUpgrade", n = "ZeusWeaponBoon" }
  now = now + NetBudget.SIM_DT
  server:step()
  eq(#seedCalls, 4, "grant appear triggered Lane 0 snap2_sync")
  c1:drain()

  activeGrant = nil
  now = now + NetBudget.SIM_DT
  server:step()
  eq(#seedCalls, 5, "grant clear triggered Lane 0 snap2_sync")
  c1:drain()

  BinWire.seedBaseline = prevSeed
end)

-- ============================================================================
-- Test 8: Live C++ Native Hero Hit Bridge (Down.damage -> AdjudicateNativeHeroHit -> handleHurt)
-- Verifies real enemy melee cleave, non-piercing bolts, dash i-frame dodge, dedup, and DoT ticks!
-- ============================================================================
runTest("8. Live authority C++ enemy hits adjudicate real HP damage on Seat 1 & Seat 2 while honoring WeaponBlink dash i-frames and non-piercing consumption", function()
  local fx = makeEnv()
  local Session = fx.env.import("protocol/session.lua")
  local Game = fx.env.import("hack/game.lua")
  local Server = fx.env.import("authority/server.lua")
  local Messages = fx.env.import("protocol/messages.lua")
  local NetBudget = fx.env.import("protocol/net_budget.lua")
  local SteamTransport = fx.env.import("net/steam_transport.lua")
  local BinWire = fx.env.import("protocol/bin_wire.lua")
  local Down = fx.env.import("hack/down.lua")

  local session = Session.new("serve", 4)
  local game = Game.new(session)
  fx.g.SessionState.MapLoads = 1
  game.map = "F_Combat01"
  game.roomLoad = {
    room = fx.g.CurrentRun.CurrentRoom, name = "F_Combat01", generation = 1,
    mapState = fx.g.SessionMapState, run = fx.g.CurrentRun, encounters = {}, encounterSerial = 0, id = 1,
  }

  local brawler = { ObjectId = 601, Name = "Brawler", Health = 200, MaxHealth = 200, IsDead = false }
  fx.g.ActiveEnemies[601] = brawler
  fx.positions[601] = { X = 230, Y = 200 }
  fx.g.ProjectileData = fx.g.ProjectileData or {}
  fx.g.ProjectileData.BrawlerMelee = { Name = "BrawlerMelee", Type = "ARC", UnlimitedUnitPenetration = true }
  fx.g.ProjectileData.MageRanged = { Name = "MageRanged", Type = "STRAIGHT", NumPenetrations = 0 }

  local hostHero = fx.g.CurrentRun.Hero
  hostHero.Health, hostHero.MaxHealth = 100, 100
  hostHero.InvulnerableFlags = {}

  local guestHero = {
    ObjectId = 1000002, Name = "_PlayerUnit", Health = 100, MaxHealth = 100,
    Traits = {}, TraitDictionary = {}, InvulnerableFlags = {}, UntargetableFlags = {}, PhasingFlags = {},
  }

  local rawDamage = fx.g.Damage
  fx.g.Damage = function(victim, triggerArgs, ...)
    return Down.damage(game, fx.g, rawDamage, victim, triggerArgs, ...)
  end

  local now = 30.0
  local clock = function() return now end
  local pipe = makeSteamPipe()
  local server = assert(Server.liveSteam(pipe.serverApi, 0, game, clock))

  local _, c1 = pipe.connectClient("76561198000080001", SteamTransport, clock)
  c1:send(Messages.hello("Starlight", nil, 2, nil, BinWire.VERSION)); c1:flush()
  local _, c2 = pipe.connectClient("76561198000080002", SteamTransport, clock)
  c2:send(Messages.hello("Moyuan", nil, 2, nil, BinWire.VERSION)); c2:flush()
  server:poll()
  fx.registerGuestHero(game, 2, guestHero, 220, 200)

  server:step()
  c1:drain(); c2:drain()

  -- 8a. Unattributed synthetic Damage and friendly hero attacker stay strictly suppressed
  fx.g.Damage(guestHero, { DamageAmount = 25, SourceWeapon = "Synthetic" })
  fx.g.Damage(guestHero, { DamageAmount = 25, AttackerTable = hostHero, AttackerId = hostHero.ObjectId, SourceWeapon = "WeaponStaffSwing" })
  eq(guestHero.Health, 100, "unattributed & friendly hits suppressed")

  -- 8b. Live Brawler ARC cleave (ProjectileId = 950) hits BOTH Seat 1 and Seat 2 once each, and dedups repeat trigger!
  fx.g.Damage(hostHero, {
    AttackerTable = brawler, AttackerId = 601, AttackerName = "Brawler",
    SourceWeapon = "BrawlerMelee", SourceProjectile = "BrawlerMelee", ProjectileId = 950, DamageAmount = 11,
  })
  fx.g.Damage(hostHero, {
    AttackerTable = brawler, AttackerId = 601, AttackerName = "Brawler",
    SourceWeapon = "BrawlerMelee", SourceProjectile = "BrawlerMelee", ProjectileId = 950, DamageAmount = 11,
  })
  fx.g.Damage(guestHero, {
    AttackerTable = brawler, AttackerId = 601, AttackerName = "Brawler",
    SourceWeapon = "BrawlerMelee", SourceProjectile = "BrawlerMelee", ProjectileId = 950, DamageAmount = 11,
  })
  eq(hostHero.Health, 89, "Seat 1 took 11 cleave damage strictly once (100 -> 89)")
  eq(guestHero.Health, 89, "Seat 2 also took 11 ARC cleave damage (100 -> 89)")
  eq(server.adjudicate.stats.hurtsAccepted, 2, "hurtsAccepted == 2 after dual cleave")

  -- 8c. Seat 2 dashes (WeaponBlink -> RushWeaponInvulnerable): incoming non-piercing MageRanged bolt (ProjectileId = 951)
  --     is dodged by Seat 2 (0 dmg, bolt NOT consumed), then hits non-dashing Seat 1 (14 dmg + ExpireProjectiles),
  --     and cannot hit Seat 2 afterwards (proj_consumed)!
  local env2 = Messages.env(2, 1, 1, 0, server.tick, now)
  c2:send(Messages.eAtkFire(env2, {
    actionId = 1, weaponName = "WeaponBlink", origin = { x = 220, y = 200, z = 0 }, aimAngle = 0,
  }), { lane = NetBudget.LANE_EVENT })
  c2:flush()
  now = now + NetBudget.SIM_DT
  server:step()

  local expBefore = fx.callCounts.ExpireProjectiles or 0
  fx.g.Damage(guestHero, {
    AttackerTable = brawler, AttackerId = 601, AttackerName = "Mage",
    SourceWeapon = "MageRanged", SourceProjectile = "MageRanged", ProjectileId = 951, DamageAmount = 14,
  })
  eq(guestHero.Health, 89, "dashing Seat 2 dodged MageRanged via RushWeaponInvulnerable i-frames (HP stays 89)")
  eq(fx.callCounts.ExpireProjectiles or 0, expBefore, "dodged bolt NOT prematurely expired")

  fx.g.Damage(hostHero, {
    AttackerTable = brawler, AttackerId = 601, AttackerName = "Mage",
    SourceWeapon = "MageRanged", SourceProjectile = "MageRanged", ProjectileId = 951, DamageAmount = 14,
  })
  eq(hostHero.Health, 75, "non-dashing Seat 1 took 14 damage from MageRanged (89 -> 75)")
  eq(fx.callCounts.ExpireProjectiles or 0, expBefore + 1, "ExpireProjectiles called once when bolt hit Seat 1")

  -- Advance past 16-frame dash i-frames; consumed bolt 951 still cannot hit Seat 2
  for _ = 1, 18 do
    now = now + NetBudget.SIM_DT
    server:step()
  end
  fx.g.Damage(guestHero, {
    AttackerTable = brawler, AttackerId = 601, AttackerName = "Mage",
    SourceWeapon = "MageRanged", SourceProjectile = "MageRanged", ProjectileId = 951, DamageAmount = 14,
  })
  eq(guestHero.Health, 89, "consumed non-piercing bolt 951 rejected for Seat 2 (HP stays 89)")

  -- 8d. Non-projectile status effect / hazard tick deducts once per tick and syncs snap2 HUD HP!
  fx.g.Damage(hostHero, {
    AttackerTable = brawler, AttackerId = 601, AttackerName = "Brawler",
    EffectName = "BurnEffect", IsEffectDamage = true, DamageAmount = 5,
  })
  fx.g.Damage(hostHero, {
    AttackerTable = brawler, AttackerId = 601, AttackerName = "Brawler",
    EffectName = "BurnEffect", IsEffectDamage = true, DamageAmount = 5,
  })
  eq(hostHero.Health, 70, "same-tick duplicate DoT hit deduped (75 -> 70)")
  now = now + NetBudget.SIM_DT
  local stepHud = server:step()
  eq(stepHud.view.rawSnap.hud[1].hp, 70, "snap2 HUD HP synced to 70 for Seat 1")
  eq(stepHud.view.rawSnap.hud[2].hp, 89, "snap2 HUD HP synced to 89 for Seat 2")
end)

io.write(("\nW5-A Combat Suite Summary: %d passed, %d failed\n"):format(passed, failed))
if failed > 0 then os.exit(1) end
