-- D137 v0.2.0 Wave-8A Regression Suite:
--   1. Retail SJSON 100% parity drift-guard & live ContentRoot wiring (Opus Q-1 & Q-2)
--   2. Offline Adjudicate + Game:GetEffectiveBaseDamage exact retail billing (Opus Q-1 & Q-2)
--   3. Interleaved weapon action/projectile binding & anti-prefix-bleed (Astra Major #2)
--   4. Same-weapon overlapping shots via ProjectileId -> actionId binding (Astra Major #2)
--   5. Pre-OnMap transition freeze when CurrentRoom changes before LoadMap (Astra Note #6)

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

local function makeEnv(opts)
  opts = opts or {}
  local calls = {}
  local callCounts = {}
  local function record(name, args)
    calls[#calls + 1] = { name = name, args = args }
    callCounts[name] = (callCounts[name] or 0) + 1
  end

  local positions = { [40000] = { X = 100, Y = 200 } }
  local angles = { [40000] = 0 }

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
  function rawGame.GetProjectileProperty() return nil end
  function rawGame.GetProjectileDataValue() return nil end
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
  function rawGame.FireWeaponFromUnit(args) record("FireWeaponFromUnit", args) end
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
    paths = opts.contentRoot and { Content = function() return opts.contentRoot end } or nil,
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

local function detectRetailContentRoot()
  local envRoot = os.getenv("H2T_CONTENT_ROOT")
  local candidates = {}
  if type(envRoot) == "string" and envRoot ~= "" then
    candidates[#candidates + 1] = envRoot
  end
  candidates[#candidates + 1] = "C:/Program Files (x86)/Steam/steamapps/common/Hades II/Content"
  for _, root in ipairs(candidates) do
    local clean = root:gsub("[/\\]+$", "")
    local f1 = io.open(clean .. "/Game/Weapons/PlayerWeapons.sjson", "rb")
    local f2 = io.open(clean .. "/Game/Projectiles/PlayerProjectiles.sjson", "rb")
    if f1 and f2 then
      f1:close()
      f2:close()
      return clean
    end
    if f1 then f1:close() end
    if f2 then f2:close() end
  end
  return nil
end

-- ============================================================================
-- Test 1: Opus Q-1 & Q-2 — Retail SJSON 100% Parity Drift-Guard & ContentRoot
-- ============================================================================
runTest("1. Opus Q-1/Q-2: BUILTIN_FIXTURES 100% retail SJSON parity, Game:ContentRoot() & Server:ensureAdjudicate live loading", function()
  local retailRoot = detectRetailContentRoot()
  local fxOffline = makeEnv({})
  local SjsonLoader = fxOffline.env.import("core/sjson_loader.lua")
  local Session = fxOffline.env.import("protocol/session.lua")
  local Game = fxOffline.env.import("hack/game.lua")
  local Server = fxOffline.env.import("authority/server.lua")

  -- Offline Game:ContentRoot() returns nil safely when rom.paths is absent
  local offlineGame = Game.new(Session.new("serve", 4))
  eq(offlineGame:ContentRoot(), nil, "offline Game:ContentRoot() returns nil")

  -- Nonexistent contentRoot safely retains builtin defaults without error
  local safeLoader = SjsonLoader.new({ contentRoot = "Z:/nonexistent_h2t_content_dir_12345" })
  eq(safeLoader:getWeapon("WeaponDagger").Projectile, "ProjectileDaggerSliceLeft", "WeaponDagger.Projectile == ProjectileDaggerSliceLeft")
  eq(safeLoader:getProjectile("ProjectileDaggerSliceLeft").Damage, 20, "builtin ProjectileDaggerSliceLeft == 20")
  eq(safeLoader:getProjectile("ProjectileAxeSpin").Damage, 50, "builtin ProjectileAxeSpin == 50")
  eq(safeLoader:getProjectile("ProjectileAxeOverhead").Damage, 180, "builtin ProjectileAxeOverhead == 180")
  eq(safeLoader:getProjectile("ProjectileLob").Damage, 40, "builtin ProjectileLob == 40")

  -- Purity guard: src/authority/server.lua MUST contain zero `rom.` references
  local sf = assert(io.open("src/authority/server.lua", "rb"))
  local serverSrc = sf:read("*a")
  sf:close()
  ok(serverSrc:find("rom%.") == nil, "src/authority/server.lua must contain zero rom. references")

  if retailRoot then
    local builtin = SjsonLoader.new({ includeDefaults = true })
    local retailOnly = SjsonLoader.new({ contentRoot = retailRoot, includeDefaults = false })

    -- Zero weapon Projectile mismatches against parsed retail PlayerWeapons.sjson
    local wChecked, wMismatches = 0, {}
    for wName in pairs(builtin.weapons) do
      local r = retailOnly:getWeapon(wName)
      if r ~= nil then
        wChecked = wChecked + 1
        local b = builtin:getWeapon(wName)
        if b.Projectile ~= r.Projectile then
          wMismatches[#wMismatches + 1] = ("%s: builtin=%s retail=%s"):format(wName, tostring(b.Projectile), tostring(r.Projectile))
        end
      end
    end
    ok(wChecked >= 45, "checked >= 45 retail weapons (got " .. tostring(wChecked) .. ")")
    eq(#wMismatches, 0, "0 weapon Projectile mismatches: " .. table.concat(wMismatches, "; "))

    -- Zero projectile Damage mismatches against parsed retail PlayerProjectiles.sjson (following InheritFrom)
    local pChecked, pMismatches = 0, {}
    for pName in pairs(builtin.projectiles) do
      local r = retailOnly:getProjectile(pName)
      if r ~= nil then
        pChecked = pChecked + 1
        local b = builtin:getProjectile(pName)
        if b.Damage ~= r.Damage then
          pMismatches[#pMismatches + 1] = ("%s: builtin=%s retail=%s"):format(pName, tostring(b.Damage), tostring(r.Damage))
        end
      end
    end
    ok(pChecked >= 60, "checked >= 60 retail projectiles (got " .. tostring(pChecked) .. ")")
    eq(#pMismatches, 0, "0 projectile Damage mismatches: " .. table.concat(pMismatches, "; "))

    -- SjsonLoader.new({ contentRoot = retailRoot }) & loadFromContentRoot resolve exact retail damages
    local liveLoader = SjsonLoader.new({ contentRoot = retailRoot })
    local viaFactory = SjsonLoader.loadFromContentRoot(retailRoot)
    for _, check in ipairs({
      { w = "WeaponDagger",      p = "ProjectileDaggerSliceLeft", dmg = 20 },
      { w = "WeaponAxeSpin",     p = "ProjectileAxeSpin",         dmg = 50 },
      { w = "WeaponAxe3",        p = "ProjectileAxeOverhead",     dmg = 180 },
      { w = "WeaponLob",         p = "ProjectileLob",             dmg = 40 },
      { w = "WeaponDagger5",     p = "ProjectileDaggerBackstab",  dmg = 100 },
      { w = "WeaponAxeBlock2",   p = "ProjectileAxeSpecial",      dmg = 20 },
      { w = "WeaponTorch",       p = "ProjectileTorchBall",       dmg = 30 },
      { w = "WeaponTorchSpecial",p = "ProjectileTorchOrbit",      dmg = 20 },
      { w = "WeaponLobSpecial",  p = "ProjectileThrowBlink",      dmg = 45 },
    }) do
      eq(liveLoader:getWeapon(check.w).Projectile, check.p, "liveLoader " .. check.w .. " -> " .. check.p)
      eq(liveLoader:getProjectile(check.p).Damage, check.dmg, "liveLoader " .. check.p .. " Damage")
      eq(viaFactory:getProjectile(check.p).Damage, check.dmg, "loadFromContentRoot " .. check.p .. " Damage")
    end

    -- Verify Game:ContentRoot() + Server:ensureAdjudicate() wire retail contentRoot automatically
    local fxLive = makeEnv({ contentRoot = retailRoot })
    local LiveSession = fxLive.env.import("protocol/session.lua")
    local LiveGame = fxLive.env.import("hack/game.lua")
    local LiveServer = fxLive.env.import("authority/server.lua")
    local liveGame = LiveGame.new(LiveSession.new("serve", 4))
    eq(liveGame:ContentRoot(), retailRoot, "Game:ContentRoot() returns rom.paths.Content()")
    local srv = setmetatable({ game = liveGame, lastRoomInst = 1, tick = 0 }, { __index = LiveServer })
    local adj = srv:ensureAdjudicate()
    eq(adj.sjson.contentRoot, retailRoot, "Server:ensureAdjudicate passes ContentRoot to Adjudicate SjsonLoader")
    eq(adj.sjson:getWeapon("WeaponDagger").Projectile, "ProjectileDaggerSliceLeft", "live adjudicator WeaponDagger -> ProjectileDaggerSliceLeft")
    eq(adj.sjson:getProjectile("ProjectileAxeOverhead").Damage, 180, "live adjudicator ProjectileAxeOverhead == 180")
    -- Also confirm multi-projectile family lists survive retail overlay
    local staffProjs = adj.sjson:getWeaponProjectiles("WeaponStaffSwing")
    local hasSwing2 = false
    for i = 1, #staffProjs do
      if staffProjs[i] == "ProjectileStaffSwing2" then hasSwing2 = true end
    end
    ok(hasSwing2, "retail SJSON overlay preserves WeaponStaffSwing multi-projectile family")
  end
end)

-- ============================================================================
-- Test 2: Opus Q-1/Q-2 — Offline Adjudicate + Game:GetEffectiveBaseDamage Billing
-- ============================================================================
runTest("2. Opus Q-1/Q-2: offline Adjudicate + Game:GetEffectiveBaseDamage bills exact retail damages when GetProjectileProperty returns nil", function()
  local fx = makeEnv({})
  local Messages = fx.env.import("protocol/messages.lua")
  local Adjudicate = fx.env.import("authority/adjudicate.lua")
  local Route = fx.env.import("hack/input_route.lua")

  local checks = {
    { weapon = "WeaponDagger",       proj = "ProjectileDaggerSliceLeft",   dmg = 20 },
    { weapon = "WeaponAxeSpin",      proj = "ProjectileAxeSpin",           dmg = 50 },
    { weapon = "WeaponAxe3",         proj = "ProjectileAxeOverhead",       dmg = 180 },
    { weapon = "WeaponLob",          proj = "ProjectileLob",               dmg = 40 },
    { weapon = "WeaponAxe",          proj = "ProjectileAxe3",              dmg = 70 },
    { weapon = "WeaponAxe2",         proj = "ProjectileAxe2",              dmg = 90 },
    { weapon = "WeaponDagger5",      proj = "ProjectileDaggerBackstab",    dmg = 100 },
    { weapon = "WeaponDaggerDouble", proj = "ProjectileDaggerSliceDouble", dmg = 90 },
    { weapon = "WeaponDaggerDash",   proj = "ProjectileDaggerDash",        dmg = 45 },
    { weapon = "WeaponTorch",        proj = "ProjectileTorchBall",         dmg = 30 },
    { weapon = "WeaponTorchSpecial", proj = "ProjectileTorchOrbit",        dmg = 20 },
    { weapon = "WeaponLobSpecial",   proj = "ProjectileThrowBlink",        dmg = 45 },
    { weapon = "WeaponSuitRanged",   proj = "ProjectileSuitRangedUnguided",dmg = 30 },
  }

  for _, tc in ipairs(checks) do
    local adj = Adjudicate.new({ roomInst = 3, simTick = 100 })
    local game = setmetatable({ adjudicate = adj, SeatHero = function() return { ObjectId = 77 } end }, { __index = Route.methods })
    adj.getEffectiveBaseDamage = function(seat, w, projName, staticBase)
      return game:GetEffectiveBaseDamage(seat, w, projName, adj.sjson, staticBase)
    end
    local billed = nil
    adj.onApplyEnemyDamage = function(_, dmg) billed = dmg end
    adj:registerSeat(2, { seatGen = 1, isRemote = true, pose = { x = 0, y = 0 } })
    adj:recordEnemySnapshot(100, { { id = 500, x = 60, y = 0, alive = true } })

    local fr = adj:dispatch(2, Messages.eAtkFire(Messages.env(2, 1, 3, 0, 100, 3.3), {
      actionId = 1, weaponName = tc.weapon, origin = { x = 0, y = 0, z = 0 }, aimAngle = 0,
    }), 101)
    eq(fr.accepted, true, tc.weapon .. " fire accepted")
    eq(fr.sourceProjectile, tc.proj, tc.weapon .. " resolved sourceProjectile == " .. tc.proj)

    local hr = adj:dispatch(2, Messages.eHit(Messages.env(2, 1, 3, 0, 100, 3.4), {
      attackId = 1, hitSeq = 1, targetKey = 500, targetPos = { x = 60, y = 0 },
      weaponName = tc.weapon, sourceProjectile = tc.proj, projectileVolley = 0, distanceSquared = 3600, chargeMul = 1,
    }), 102)
    eq(hr.accepted, true, tc.weapon .. " E_HIT accepted")
    eq(billed, tc.dmg, tc.weapon .. " billed exact retail damage " .. tostring(tc.dmg))
  end
end)

-- ============================================================================
-- Test 3: Astra Major #2 — Interleaved Attacks (Order A & B) + Forged Mismatch
-- ============================================================================
runTest("3. Astra Major #2: interleaved Throw/Melee (both orders) attribute to exact firing actionId & authority rejects forged cross-weapon E_HIT", function()
  local fx = makeEnv({})
  local Session = fx.env.import("protocol/session.lua")
  local Down = fx.env.import("hack/down.lua")
  local Adjudicate = fx.env.import("authority/adjudicate.lua")
  local Messages = fx.env.import("protocol/messages.lua")
  local Predictor = fx.env.import("client/predictor.lua")
  local Play = fx.env.import("client/play.lua")
  local Phi = fx.env.import("input/phi.lua")
  local NetBudget = fx.env.import("protocol/net_budget.lua")
  local Gate = fx.env.import("hack/guest_gate.lua")

  local session = Session.new("serve", 4)
  assert(Session.join(session, "host", 1, 0) == 1)
  assert(Session.join(session, "guest", 2, 0) == 2)
  local guestHero = { ObjectId = 77, Name = "_PlayerUnit" }

  local function runInterleaved(orderLabel, firstWeapon, secondWeapon, lateHitSpec, expectedActionId, expectedDmg)
    local adj = Adjudicate.new({ roomInst = 3, simTick = 10 })
    adj:registerSeat(2, { seatGen = 1, isRemote = true, pose = { x = 0, y = 0 } })
    adj:recordEnemySnapshot(10, { { id = 500, x = 60, y = 0, alive = true } })
    local enemy = { ObjectId = 500, Name = "Screamer", Health = 300, MaxHealth = 300 }
    local function origDamage(v, a) v.Health = v.Health - (a.DamageAmount or 0) end
    adj.onApplyEnemyDamage = function(_, dmg) origDamage(enemy, { DamageAmount = dmg }) end
    local gameStub = { session = session, adjudicate = adj, SeatHero = function(_, s) return s == 2 and guestHero or nil end }

    local pred = Predictor.new({ seat = 2, weaponName = "WeaponDagger", specialWeapon = "WeaponDaggerThrow" })
    pred:setRoomContext(3, 1, 0)
    pred.viewTick = 10
    pred.nextActionId = 100
    pred:syncTargets({ { id = 500, x = 60, y = 0 } })

    local play = setmetatable({ view = { puppets = { byId = { [9500] = { id = 9500, k = "3:u500", x = 60, y = 0 } } }, snaps = {} } }, { __index = Play })
    function play:ensurePredictor() return pred end

    -- Wire real guest_gate route.resume -> play:onLocalHit
    local gateState = { installed = true, viewObstacleIds = { [9500] = true }, onLocalHit = function(ta) return play:onLocalHit(ta) end }
    local resumeCalls = 0
    local gateG = { CurrentRun = { Hero = guestHero }, resume = function() resumeCalls = resumeCalls + 1 end }
    Gate.install(gateState, gateG)

    -- Fire action 101 (firstWeapon) then action 102 (secondWeapon) via real Predictor:step -> Adjudicate:handleAtkFire
    for i, wName in ipairs({ firstWeapon, secondWeapon }) do
      local intent = Phi.empty()
      intent.actions = { { kind = "attack_fire", weaponName = wName } }
      local stepOut = pred:step(intent, NetBudget.SIM_DT)
      local fireMsg = nil
      for _, ev in ipairs(stepOut.events) do
        if ev.t == "E_ATK_FIRE" then fireMsg = ev; break end
      end
      ok(fireMsg ~= nil, orderLabel .. ": emitted E_ATK_FIRE for " .. wName)
      eq(fireMsg.actionId, 100 + i, orderLabel .. ": actionId == " .. tostring(100 + i))
      local fr = adj:handleAtkFire(fireMsg, 10 + i)
      eq(fr.accepted, true, orderLabel .. ": authority accepted " .. wName)
    end

    -- Native hit on authority for the LATE first weapon -> MUST be suppressed (0 native HP loss)
    local hpBefore = enemy.Health
    Down.damage(gameStub, { SessionMapState = {} }, origDamage, enemy, {
      AttackerTable = guestHero,
      SourceWeapon = lateHitSpec.SourceWeapon,
      SourceProjectile = lateHitSpec.SourceProjectile,
      DamageAmount = expectedDmg,
    })
    eq(enemy.Health, hpBefore, orderLabel .. ": native direct hit suppressed (0 native delta)")

    -- Guest view obstacle collision via real guest_gate route.resume -> Play:onLocalHit -> Predictor:reportHit
    gateG.resume(nil, nil, function() end, {
      TriggeredById = 9500,
      SourceWeapon = lateHitSpec.SourceWeapon,
      SourceProjectile = lateHitSpec.SourceProjectile,
    })
    local queued = pred:drainPendingEvents()
    eq(#queued, 1, orderLabel .. ": exactly 1 E_HIT queued via guest_gate")
    local hitMsg = queued[1]
    eq(hitMsg.attackId, expectedActionId, orderLabel .. ": E_HIT attackId == " .. tostring(expectedActionId))
    eq(hitMsg.weaponName, lateHitSpec.SourceWeapon, orderLabel .. ": E_HIT weaponName preserved")
    eq(hitMsg.sourceProjectile, lateHitSpec.SourceProjectile, orderLabel .. ": E_HIT sourceProjectile preserved")

    local res = adj:handleHit(hitMsg, 13)
    eq(res.accepted, true, orderLabel .. ": authority accepted E_HIT")
    eq(res.damage, expectedDmg, orderLabel .. ": adjudicated damage == " .. tostring(expectedDmg))
    eq(hpBefore - enemy.Health, expectedDmg, orderLabel .. ": total enemy HP delta strictly 1x (" .. tostring(expectedDmg) .. ")")

    -- Independent boon proc MUST stay native 1x & be rejected from E_HIT with proc_native
    local hpBeforeProc = enemy.Health
    Down.damage(gameStub, { SessionMapState = {} }, origDamage, enemy, {
      AttackerTable = guestHero, SourceWeapon = secondWeapon, SourceProjectile = "ZeusOnHitStrike", DamageAmount = 30,
    })
    eq(enemy.Health, hpBeforeProc - 30, orderLabel .. ": ZeusOnHitStrike applied 30 natively")
    local procHit = assert(play:onLocalHit({
      targetKey = 500, targetPos = { x = 60, y = 0 }, SourceWeapon = secondWeapon, SourceProjectile = "ZeusOnHitStrike",
    }))
    local procRes = adj:handleHit(procHit, 13)
    eq(procRes.accepted, false, orderLabel .. ": ZeusOnHitStrike E_HIT rejected")
    eq(procRes.reason, "proc_native", orderLabel .. ": ZeusOnHitStrike reject reason == proc_native")
    eq(enemy.Health, hpBeforeProc - 30, orderLabel .. ": enemy HP untouched by rejected proc E_HIT")

    return adj, enemy
  end

  -- Order A: Throw (101, 25) -> Melee (102, 20) -> late Throw hits -> MUST bill 25 (actionId=101)!
  local adjA, enemyA = runInterleaved(
    "Order A (Throw->Melee->late Throw)",
    "WeaponDaggerThrow", "WeaponDagger",
    { SourceWeapon = "WeaponDaggerThrow", SourceProjectile = "ProjectileDaggerThrow" },
    101, 25
  )

  -- Order B: Melee (101, 20) -> Throw (102, 25) -> late Melee hits -> MUST bill 20 (actionId=101)!
  runInterleaved(
    "Order B (Melee->Throw->late Melee)",
    "WeaponDagger", "WeaponDaggerThrow",
    { SourceWeapon = "WeaponDagger", SourceProjectile = "ProjectileDaggerSliceLeft" },
    101, 20
  )

  -- Forged cross-weapon mismatch: claim melee attackId=102 with ProjectileDaggerThrow -> MUST REJECT!
  local inst102 = adjA.activeFireInstances[Adjudicate.fireKey(3, 2, 1, 102)]
  eq(adjA:belongsToFireInstance(inst102, "WeaponDaggerThrow", "ProjectileDaggerThrow"), false,
    "belongsToFireInstance(melee102, WeaponDaggerThrow, ProjectileDaggerThrow) == false")
  eq(adjA:belongsToFireInstance(inst102, "WeaponDagger", "ProjectileDaggerThrow"), false,
    "belongsToFireInstance(melee102, spoofed WeaponDagger, ProjectileDaggerThrow) == false")

  local hpBeforeForge = enemyA.Health
  local forged1 = adjA:handleHit(Messages.eHit(Messages.env(2, 1, 3, 0, 10, 1.3), {
    attackId = 102, hitSeq = 99, targetKey = 500, targetPos = { x = 60, y = 0 },
    weaponName = "WeaponDaggerThrow", sourceProjectile = "ProjectileDaggerThrow",
  }), 14)
  eq(forged1.accepted, false, "forged E_HIT (attackId=102, WeaponDaggerThrow/ProjectileDaggerThrow) rejected")
  eq(forged1.reason, "weapon_mismatch", "forged cross-weapon reason == weapon_mismatch")
  eq(forged1.damage, 0, "forged E_HIT damage == 0")

  local forged2 = adjA:handleHit(Messages.eHit(Messages.env(2, 1, 3, 0, 10, 1.4), {
    attackId = 102, hitSeq = 100, targetKey = 500, targetPos = { x = 60, y = 0 },
    weaponName = "WeaponDagger", sourceProjectile = "ProjectileDaggerThrow",
  }), 14)
  eq(forged2.accepted, false, "forged E_HIT (attackId=102, spoofed WeaponDagger + ProjectileDaggerThrow) rejected")
  eq(forged2.reason, "weapon_mismatch", "spoofed weaponName + cross-weapon proj reason == weapon_mismatch")
  eq(enemyA.Health, hpBeforeForge, "forged mismatches dealt 0 HP damage")
end)

-- ============================================================================
-- Test 4: Astra Major #2 — Same-Weapon Overlapping Shots via ProjectileId Map
-- ============================================================================
runTest("4. Astra Major #2: ProjectileId -> actionId binding distinguishes two overlapping shots of the same weapon", function()
  local fx = makeEnv({})
  local Adjudicate = fx.env.import("authority/adjudicate.lua")
  local Predictor = fx.env.import("client/predictor.lua")
  local Play = fx.env.import("client/play.lua")
  local Phi = fx.env.import("input/phi.lua")
  local NetBudget = fx.env.import("protocol/net_budget.lua")
  local Gate = fx.env.import("hack/guest_gate.lua")

  local adj = Adjudicate.new({ roomInst = 4, simTick = 20 })
  adj:registerSeat(2, { seatGen = 1, isRemote = true, pose = { x = 0, y = 0 } })
  adj:recordEnemySnapshot(20, { { id = 501, x = 80, y = 0, alive = true } })

  local pred = Predictor.new({ seat = 2, weaponName = "WeaponDagger", specialWeapon = "WeaponDaggerThrow" })
  pred:setRoomContext(4, 1, 0)
  pred.viewTick = 20
  pred.nextActionId = 200
  pred:syncTargets({ { id = 501, x = 80, y = 0 } })

  local play = setmetatable({ view = { puppets = { byId = {} }, snaps = {} } }, { __index = Play })
  function play:ensurePredictor() return pred end

  -- Wire guest_gate OnProjectileCreation hook via _combatBoundPlay (same as live guest.lua)
  local registeredCreateCb = nil
  local gateG = {
    OnProjectileCreation = function(spec)
      registeredCreateCb = spec[1]
    end,
  }
  local gateState = { installed = true, viewProjectiles = {}, _combatBoundPlay = play }
  Gate.install(gateState, gateG)
  gateG.OnProjectileCreation({ function() end })
  ok(type(registeredCreateCb) == "function", "OnProjectileCreation wrapper registered")

  -- Shot 1 (actionId=201, normal throw -> base 25), spawns ProjectileId=9001
  local step1 = pred:step({ move = { x = 0, y = 0 }, holds = {}, actions = { { kind = "attack_fire", weaponName = "WeaponDaggerThrow" } } }, NetBudget.SIM_DT)
  local fire1
  for _, ev in ipairs(step1.events) do if ev.t == "E_ATK_FIRE" then fire1 = ev end end
  eq(fire1.actionId, 201, "shot 1 actionId == 201")
  eq(adj:handleAtkFire(fire1, 21).accepted, true, "shot 1 registered on authority (25 dmg)")
  registeredCreateCb({ ProjectileId = 9001, SourceWeapon = "WeaponDaggerThrow", Name = "ProjectileDaggerThrow" })
  eq(pred.projectileActionMap[9001], 201, "ProjectileId 9001 bound to actionId 201")

  -- Grant temporary +20 damage buff before Shot 2 (actionId=202 -> base 45), spawns ProjectileId=9002
  adj:getSeat(2).projectileProps.ProjectileDaggerThrow = { Damage = 45 }
  local step2 = pred:step({ move = { x = 0, y = 0 }, holds = {}, actions = { { kind = "attack_fire", weaponName = "WeaponDaggerThrow" } } }, NetBudget.SIM_DT)
  local fire2
  for _, ev in ipairs(step2.events) do if ev.t == "E_ATK_FIRE" then fire2 = ev end end
  eq(fire2.actionId, 202, "shot 2 actionId == 202")
  eq(adj:handleAtkFire(fire2, 22).accepted, true, "shot 2 registered on authority (45 dmg)")
  registeredCreateCb({ ProjectileId = 9002, SourceWeapon = "WeaponDaggerThrow", Name = "ProjectileDaggerThrow" })
  eq(pred.projectileActionMap[9002], 202, "ProjectileId 9002 bound to actionId 202")

  -- Shot 1 (ProjectileId=9001) arrives LATE after Shot 2 was fired -> MUST resolve actionId=201 & bill 25!
  local hit1 = assert(play:onLocalHit({
    targetKey = 501, targetPos = { x = 80, y = 0 },
    ProjectileId = 9001, SourceWeapon = "WeaponDaggerThrow", SourceProjectile = "ProjectileDaggerThrow",
  }))
  eq(hit1.attackId, 201, "overlapping shot 1 resolved to actionId 201 via ProjectileId 9001")
  local res1 = adj:handleHit(hit1, 23)
  eq(res1.accepted, true, "shot 1 accepted")
  eq(res1.damage, 25, "shot 1 billed original 25 fire-time damage (NOT shot 2's 45!)")

  -- Shot 2 (ProjectileId=9002) hits -> resolves actionId=202 & bills 45!
  local hit2 = assert(play:onLocalHit({
    targetKey = 501, targetPos = { x = 80, y = 0 },
    ProjectileId = 9002, SourceWeapon = "WeaponDaggerThrow", SourceProjectile = "ProjectileDaggerThrow",
  }))
  eq(hit2.attackId, 202, "overlapping shot 2 resolved to actionId 202 via ProjectileId 9002")
  local res2 = adj:handleHit(hit2, 24)
  eq(res2.accepted, true, "shot 2 accepted")
  eq(res2.damage, 45, "shot 2 billed buffed 45 fire-time damage")
end)

-- ============================================================================
-- Test 5: Astra Note #6 — Pre-OnMap Freeze When CurrentRoom Changes Before LoadMap
-- ============================================================================
runTest("5. Astra Note #6: pre-OnMap CurrentRoom switch freezes stale movement until OnMap + DeferredObstacleInitializationFinished complete", function()
  local fx = makeEnv({})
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

  local _, c1 = pipe.connectClient("76561198000090001", SteamTransport, clock)
  c1:send(Messages.hello("P1", nil, 2, nil, BinWire.VERSION)); c1:flush()
  local _, c2 = pipe.connectClient("76561198000090002", SteamTransport, clock)
  c2:send(Messages.hello("P2", nil, 2, nil, BinWire.VERSION)); c2:flush()
  server:poll()
  fx.registerGuestHero(game, 2, guestHero, 1500, 300)

  server:step()
  eq(game:IsRoomTransitionPending(), false, "steady-state Room 10 is NOT pending")
  eq(server.adjudicate.roomInst, 10, "room 10 active")
  c1:drain(); c2:drain()

  -- 5a. Retail RoomLogic.lua:4392 replaces CurrentRoom BEFORE LoadMap/OnMap!
  -- roomLoad STILL has old id=10, name="F_Combat01", DeferredObstacleInitializationFinished=true!
  local newRoom = {
    Name = "F_Combat02", Flipped = false, ExitsUnlocked = false,
    Encounter = { Name = "GeneratedF02", Completed = false, Spawns = {} },
  }
  fx.g.CurrentRun.CurrentRoom = newRoom
  eq(game:IsRoomTransitionPending(), true, "pre-OnMap CurrentRoom change MUST flag IsRoomTransitionPending() == true")
  local preMeta = game:RoomMeta()
  ok(preMeta ~= nil and preMeta.inst == nil and preMeta.pendingTransition == true,
    "RoomMeta reports inst=nil and pendingTransition=true during pre-OnMap window")

  local tpBefore = fx.callCounts.Teleport or 0
  c2:send(Messages.ePose(Messages.env(2, 1, 10, 0, server.tick, now), {
    x = 1501, y = 300, z = 0, vx = 0, vy = 0, vz = 0, aimAngle = 0, mode = "walk", ackSnapTick = server.tick,
  }), { lane = NetBudget.LANE_SNAPSHOT })
  c2:flush()

  now = now + NetBudget.SIM_DT
  server:step()
  eq(server.adjudicate.stats.poseAccepted, 0, "pre-OnMap window pauses stale room-10 E_POSE (0 accepted)")
  eq(fx.callCounts.Teleport or 0, tpBefore, "pre-OnMap window executes 0 Teleports")

  -- 5b. OnMap fires with DeferredObstacleInitializationFinished = false -> remains frozen
  fx.g.SessionState.MapLoads = 11
  fx.g.SessionMapState.DeferredObstacleInitializationFinished = false
  game:OnMap("F_Combat02")
  eq(game:IsRoomTransitionPending(), true, "during OnMap init IsRoomTransitionPending() == true")
  now = now + NetBudget.SIM_DT
  server:step()
  eq(server.adjudicate.stats.poseAccepted, 0, "still 0 accepted poses during OnMap init")
  eq(fx.callCounts.Teleport or 0, tpBefore, "still 0 Teleports during OnMap init")

  -- 5c. DeferredObstacleInitializationFinished flips true + new-room spawn at (200, 900)
  fx.g.SessionMapState.DeferredObstacleInitializationFinished = true
  fx.registerGuestHero(game, 2, guestHero, 200, 900)
  eq(game:IsRoomTransitionPending(), false, "once OnMap + DeferredObstacleInitializationFinished complete, IsRoomTransitionPending() == false")
  local readyMeta = game:RoomMeta()
  eq(readyMeta.inst, 11, "resolved room 11")
  eq(readyMeta.pendingTransition, nil, "pendingTransition cleared")

  now = now + NetBudget.SIM_DT
  server:step()
  eq(server.adjudicate.roomInst, 11, "adjudicate transitioned to room 11")
  eq(server.adjudicate.stats.poseAccepted, 0, "held room-10 E_POSE rejected after room-11 transition")
  eq(fx.positions[guestHero.ObjectId].X, 200, "new-room spawn X preserved at 200")
  eq(fx.positions[guestHero.ObjectId].Y, 900, "new-room spawn Y preserved at 900")

  -- Reconcile room-11 anchor and confirm new-room movement resumes cleanly
  local items = c2:drain()
  local anchorPose = nil
  for _, it in ipairs(items) do
    if it.kind == "E_POSE" and it.msg.env.roomInst == 11 then anchorPose = it.msg end
  end
  ok(anchorPose ~= nil, "received room-11 anchor E_POSE")
  local pred = Predictor.new({ seat = 2 })
  pred:reconcileTeleport(anchorPose, anchorPose.env.tpEpoch)
  local intent = Phi.empty(); intent.move = { x = 0.25, y = 0 }
  local nextPose = pred:step(intent, 1 / 30).pose
  nextPose.env.viewTick = server.tick
  c2:send(nextPose, { lane = NetBudget.LANE_SNAPSHOT }); c2:flush()

  now = now + NetBudget.SIM_DT
  server:step()
  eq(server.adjudicate.stats.poseAccepted, 1, "new-room movement resumed cleanly (poseAccepted == 1)")
  ok(fx.positions[guestHero.ObjectId].X > 200 and fx.positions[guestHero.ObjectId].X < 215, "guest hero moved cleanly in room 11")
end)

-- ============================================================================
-- Test 6: Opus R6 R-1 — Per-Sub-Projectile Billing & Fire-Time Snapshot Invariance
-- ============================================================================
runTest("6. Opus R6 R-1: combo/dash/backstab/charged sub-projectiles bill own retail damage & preserve fire-time trait snapshot", function()
  local retailRoot = detectRetailContentRoot()
  local fx = makeEnv({ contentRoot = retailRoot })
  local Messages = fx.env.import("protocol/messages.lua")
  local Session = fx.env.import("protocol/session.lua")
  local Down = fx.env.import("hack/down.lua")
  local Adjudicate = fx.env.import("authority/adjudicate.lua")
  local Route = fx.env.import("hack/input_route.lua")

  local session = Session.new("serve", 4)
  assert(Session.join(session, "host", 1, 0) == 1)
  assert(Session.join(session, "guest", 2, 0) == 2)
  local guestHero = { ObjectId = 77, Name = "PlayerUnit", Traits = {}, TraitDictionary = {} }

  local cases = {
    { fire = "WeaponStaffSwing", hitW = "WeaponStaffSwing",   hitP = "ProjectileStaffSwing1",       dmg = 20,  expectEHit = true  },
    { fire = "WeaponStaffSwing", hitW = "WeaponStaffSwing2",  hitP = "ProjectileStaffSwing2",       dmg = 25,  expectEHit = true  },
    { fire = "WeaponStaffSwing", hitW = "WeaponStaffSwing3",  hitP = "ProjectileStaffSwing3",       dmg = 60,  expectEHit = true  },
    { fire = "WeaponStaffSwing", hitW = "WeaponStaffDash",    hitP = "ProjectileStaffDash",         dmg = 30,  expectEHit = true  },
    { fire = "WeaponDagger",     hitW = "WeaponDagger",       hitP = "ProjectileDaggerBackstab",    dmg = 100, expectEHit = true  },
    { fire = "WeaponDagger",     hitW = "WeaponDaggerDouble", hitP = "ProjectileDaggerSliceDouble", dmg = 90,  expectEHit = true  },
    { fire = "WeaponDagger",     hitW = "WeaponDagger2",      hitP = "ProjectileDaggerSliceDouble", dmg = 90,  expectEHit = false },
    { fire = "WeaponAxe",        hitW = "WeaponAxe2",         hitP = "ProjectileAxe2",              dmg = 90,  expectEHit = true  },
    { fire = "WeaponLob",        hitW = "WeaponLob",          hitP = "ProjectileLobCharged",        dmg = 150, expectEHit = true  },
  }

  for _, tc in ipairs(cases) do
    local adj = Adjudicate.new({ roomInst = 3, simTick = 100, contentRoot = retailRoot })
    local game = setmetatable({ session = session, adjudicate = adj, SeatHero = function(_, s) return s == 2 and guestHero or nil end },
      { __index = Route.methods })
    adj.getEffectiveBaseDamage = function(seat, w, projName, staticBase)
      return game:GetEffectiveBaseDamage(seat, w, projName, adj.sjson, staticBase)
    end
    local billed = 0
    local lastTriggerArgs = nil
    adj.onApplyEnemyDamage = function(_, dmg, ta)
      billed = billed + dmg
      lastTriggerArgs = ta
    end
    adj:registerSeat(2, { seatGen = 1, isRemote = true, pose = { x = 0, y = 0 } })
    adj:recordEnemySnapshot(100, { { id = 500, x = 60, y = 0, alive = true } })
    local fr = adj:dispatch(2, Messages.eAtkFire(Messages.env(2, 1, 3, 0, 100, 3.3), {
      actionId = 1, weaponName = tc.fire, origin = { x = 0, y = 0, z = 0 }, aimAngle = 0,
    }), 101)
    eq(fr.accepted, true, tc.fire .. " fire accepted")

    -- Astra R7 Major #2: Mutating live engine GetProjectileProperty AFTER firing MUST NOT
    -- affect sub-projectile billing on its first hit (fire-time 60, NEVER hit-time 75!).
    local prevGetProjProp = fx.g.GetProjectileProperty
    if tc.hitP == "ProjectileStaffSwing3" then
      fx.g.GetProjectileProperty = function(args)
        if args and (args.WeaponName == "WeaponStaffSwing3" or args.WeaponName == "ProjectileStaffSwing3") then
          return 75
        end
        return nil
      end
    end

    local enemy = { ObjectId = 500, Health = 1000 }
    Down.damage(game, { SessionMapState = {} }, function(v, a) v.Health = v.Health - a.DamageAmount end, enemy,
      { AttackerTable = guestHero, SourceWeapon = tc.hitW, SourceProjectile = tc.hitP, DamageAmount = tc.dmg })
    local hr = adj:dispatch(2, Messages.eHit(Messages.env(2, 1, 3, 0, 100, 3.4), {
      attackId = 1, hitSeq = 1, targetKey = 500, targetPos = { x = 60, y = 0 },
      weaponName = tc.hitW, sourceProjectile = tc.hitP, projectileVolley = 0, distanceSquared = 3600, chargeMul = 1,
    }), 102)
    fx.g.GetProjectileProperty = prevGetProjProp
    eq(hr.accepted, tc.expectEHit, tc.fire .. "/" .. tc.hitP .. " E_HIT accepted == " .. tostring(tc.expectEHit))
    local total = (1000 - enemy.Health) + billed
    eq(total, tc.dmg, tc.fire .. "/" .. tc.hitP .. " exact 1x retail billing == " .. tostring(tc.dmg))
    if tc.expectEHit then
      eq(enemy.Health, 1000, tc.fire .. "/" .. tc.hitP .. " native hit suppressed")
      eq(hr.effectiveBaseDamage, tc.dmg, tc.fire .. "/" .. tc.hitP .. " res.effectiveBaseDamage")
      eq(lastTriggerArgs.DamageAmount, tc.dmg, tc.fire .. "/" .. tc.hitP .. " triggerArgs.DamageAmount")
      local inst = adj.activeFireInstances[Adjudicate.fireKey(3, 2, 1, 1)]
      eq(inst.projEffectiveBaseDamage[tc.hitP], tc.dmg, tc.fire .. "/" .. tc.hitP .. " cached on fireInst")
    end
  end

  -- Astra R7 Major #2 extra guards:
  --   (a) Fire-time buffed GetProjectileProperty (75) preserved even after post-fire reset to nil (60)
  --   (b) Unforeseen dynamic sub-projectile NEVER calls hit-time live getEffectiveBaseDamage in handleHit
  do
    local adjLive = Adjudicate.new({ roomInst = 4, simTick = 150, contentRoot = retailRoot })
    local gameLive = setmetatable({ session = session, adjudicate = adjLive, SeatHero = function(_, s) return s == 2 and guestHero or nil end },
      { __index = Route.methods })
    local hitPhase = false
    local hitTimeLiveQueries = 0
    fx.g.GetProjectileProperty = function(args)
      if hitPhase then
        hitTimeLiveQueries = hitTimeLiveQueries + 1
        return 999
      end
      if args and args.WeaponName == "WeaponStaffSwing3" then return 75 end
      return nil
    end
    adjLive.getEffectiveBaseDamage = function(seat, w, projName, staticBase)
      if hitPhase then hitTimeLiveQueries = hitTimeLiveQueries + 1 end
      return gameLive:GetEffectiveBaseDamage(seat, w, projName, adjLive.sjson, staticBase)
    end
    adjLive:registerSeat(2, { seatGen = 1, isRemote = true, pose = { x = 0, y = 0 } })
    adjLive:recordEnemySnapshot(150, { { id = 550, x = 60, y = 0, alive = true } })

    local fLive = adjLive:dispatch(2, Messages.eAtkFire(Messages.env(2, 1, 4, 0, 150, 5.0), {
      actionId = 7, weaponName = "WeaponStaffSwing", origin = { x = 0, y = 0, z = 0 }, aimAngle = 0,
    }), 151)
    eq(fLive.accepted, true, "live fire accepted")

    hitPhase = true
    -- (a) Pre-computed sub-projectile bills fire-time 75 (NOT hit-time 999!) with 0 hit-time queries
    local hSwing3 = adjLive:dispatch(2, Messages.eHit(Messages.env(2, 1, 4, 0, 150, 5.1), {
      attackId = 7, hitSeq = 1, targetKey = 550, targetPos = { x = 60, y = 0 },
      weaponName = "WeaponStaffSwing3", sourceProjectile = "ProjectileStaffSwing3",
    }), 152)
    eq(hSwing3.accepted, true, "ProjectileStaffSwing3 accepted")
    eq(hSwing3.damage, 75, "ProjectileStaffSwing3 billed fire-time 75 (not hit-time 999)")
    eq(hitTimeLiveQueries, 0, "handleHit made 0 hit-time live GetProjectileProperty queries for known sub-projectile")

    -- (b) Dynamic unforeseen prefix-matched sub-projectile NEVER calls live getEffectiveBaseDamage in handleHit
    local hDyn = adjLive:dispatch(2, Messages.eHit(Messages.env(2, 1, 4, 0, 150, 5.2), {
      attackId = 7, hitSeq = 2, targetKey = 550, targetPos = { x = 60, y = 0 },
      weaponName = "WeaponStaffSwing", sourceProjectile = "ProjectileStaffSwingDynamicBonus",
    }), 153)
    eq(hDyn.accepted, true, "dynamic sub-projectile accepted")
    eq(hitTimeLiveQueries, 0, "handleHit made 0 hit-time live queries even for dynamic unforeseen sub-projectile")
    fx.g.GetProjectileProperty = function() return nil end
  end

  -- Fire-time trait & projectileProps snapshot invariance: mutating traits/props AFTER E_ATK_FIRE
  -- MUST NOT alter sub-projectile billing for the already-fired instance!
  local adjSnap = Adjudicate.new({ roomInst = 5, simTick = 200, contentRoot = retailRoot })
  adjSnap:registerSeat(2, {
    seatGen = 1, isRemote = true, pose = { x = 0, y = 0 },
    traits = { "DaggerFinalHitTrait" }, -- +20 to ProjectileDaggerSliceLeft & ProjectileDaggerSliceRight (20 -> 40)
  })
  adjSnap:recordEnemySnapshot(200, { { id = 600, x = 50, y = 0, alive = true } })
  local fSnap = adjSnap:dispatch(2, Messages.eAtkFire(Messages.env(2, 1, 5, 0, 200, 6.0), {
    actionId = 10, weaponName = "WeaponDagger", origin = { x = 0, y = 0, z = 0 }, aimAngle = 0,
  }), 201)
  eq(fSnap.accepted, true, "Dagger fire with DaggerFinalHitTrait accepted")
  eq(fSnap.effectiveBaseDamage, 40, "base ProjectileDaggerSliceLeft billed 20+20 == 40 at fire time")

  -- Mutate seat traits & projectileProps AFTER fire time (remove trait + overwrite damage to 999)
  adjSnap:setSeatTraits(2, {})
  adjSnap:setSeatProjectileProp(2, "ProjectileDaggerSliceRight", "Damage", 999)
  adjSnap:setSeatProjectileProp(2, "ProjectileDaggerBackstab", "Damage", 999)

  -- Sub-projectile 1: ProjectileDaggerSliceRight under WeaponDagger2 STILL gets fire-time +20 (20+20 == 40, NOT 20 or 999)!
  local hSliceRight = adjSnap:dispatch(2, Messages.eHit(Messages.env(2, 1, 5, 0, 200, 6.1), {
    attackId = 10, hitSeq = 1, targetKey = 600, targetPos = { x = 50, y = 0 },
    weaponName = "WeaponDagger2", sourceProjectile = "ProjectileDaggerSliceRight",
  }), 202)
  eq(hSliceRight.accepted, true, "ProjectileDaggerSliceRight accepted")
  eq(hSliceRight.damage, 40, "ProjectileDaggerSliceRight used fire-time DaggerFinalHitTrait snapshot (40)")

  -- Sub-projectile 2: ProjectileDaggerBackstab gets retail 100 (NOT post-fire 999 override)!
  local hBackstab = adjSnap:dispatch(2, Messages.eHit(Messages.env(2, 1, 5, 0, 200, 6.2), {
    attackId = 10, hitSeq = 2, targetKey = 600, targetPos = { x = 50, y = 0 },
    weaponName = "WeaponDagger", sourceProjectile = "ProjectileDaggerBackstab",
  }), 203)
  eq(hBackstab.accepted, true, "ProjectileDaggerBackstab accepted")
  eq(hBackstab.damage, 100, "ProjectileDaggerBackstab billed retail 100, ignoring post-fire 999 override")
end)

io.write(("\nW8-A Combat, SJSON Parity & Pre-OnMap Freeze Suite: %d passed, %d failed\n"):format(passed, failed))
if failed > 0 then os.exit(1) end
