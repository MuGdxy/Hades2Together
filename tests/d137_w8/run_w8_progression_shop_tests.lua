-- D137 v0.2.0 Wave-8B Progression & Shop Regression Suite.
-- Closes Round-5 Codex GPT 6.2 Astra:
--   1. Blocker #1: Selene spell session lifecycle (reject pre-pickup PregenerateSpells;
--      accept after real CreateSpellButtons drains SelectedSpells; reject after consume/close/room change).
--   2. Major #3: Escalating boon reroll retail cost (SpentRerolls[id] + baseCost), eligibility
--      (BlockReroll / Hammer / PanelRerollMetaUpgrade), rollback on failure, and per-seat isolation.
--   3. Major #4: Strict Path of Stars talent session (reject ReadOnly screen, no-session, closed
--      session, and stale-room session; accept exactly 1 base pick on real investable session).
--   4. Major #5: Symmetric Market Buy/Sell FlipSides enforcement across ALL lookup paths
--      (category scan, slotIdx, and same-resource-name items) with real GenerateMarketItems.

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
  local nextConn = 200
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

local function shallowCopy(v)
  if type(v) ~= "table" then return v end
  local out = {}
  for k, val in pairs(v) do out[k] = val end
  return out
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

local function loadRetailTable(file, tableName, targetEnv)
  local f = assert(io.open(SCRIPTS_DIR .. "/" .. file, "r"))
  local src = f:read("*a")
  f:close()
  local a = assert(src:find(tableName .. "%s*=%s*\r?\n?{"), "cannot find table " .. tableName .. " in " .. file)
  local b = assert(src:find("\n}", a), "cannot find closing brace for " .. tableName)
  local chunk = src:sub(a, b + 1)
  assert(load(chunk, "retail-table-" .. tableName, "t", targetEnv))()
end

local function makeEnv()
  local positions = { [40000] = { X = 100, Y = 200 } }
  local angles = { [40000] = 0 }

  local rawGame = {
    _worldTime = 10.0,
    SessionState = { MapLoads = 1, GlobalCooldowns = {}, GlobalCounts = {} },
    SessionMapState = {
      HandlingDeath = false,
      DeferredObstacleInitializationFinished = true,
      DuoTalentEligibleSpell = {},
      DuoTalentEligibleGender = {},
    },
    ScreenState = { InTransition = false },
    ActiveScreens = {},
    GameState = {
      Resources = { Money = 100 },
      SpeechRecord = {},
      GardenPlots = {},
      CookStatus = {},
      LootPickups = {},
      TraitsTaken = {},
    },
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
  function rawGame.ShallowCopyTable(t) return shallowCopy(t) end
  function rawGame.IsEmpty(t) return type(t) ~= "table" or next(t) == nil end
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

local function hasErrorReason(drained, needle)
  for _, it in ipairs(drained or {}) do
    if it.kind == "error" and tostring(it.msg and it.msg.reason):find(needle, 1, true) then
      return true
    end
  end
  return false
end

-- ============================================================================
-- Test 1: Astra R5 Blocker #1 — Selene Spell Session Lifecycle with REAL
--         PregenerateSpells, GetEligibleSpells, and CreateSpellButtons
-- ============================================================================
runTest("1. Astra Blocker #1: Selene rejects pre-pickup PregenerateSpells, accepts real CreateSpellButtons (with drained SelectedSpells), rejects post-consume/close/room-change", function()
  local fx = makeEnv()
  local Session = fx.env.import("protocol/session.lua")
  local Game = fx.env.import("hack/game.lua")
  local Server = fx.env.import("authority/server.lua")
  local Messages = fx.env.import("protocol/messages.lua")
  local NetBudget = fx.env.import("protocol/net_budget.lua")
  local SteamTransport = fx.env.import("net/steam_transport.lua")
  local BinWire = fx.env.import("protocol/bin_wire.lua")

  fx.g.SpellData = {
    SpellTimeSlow = { Name = "SpellTimeSlow", TraitName = "SpellTimeSlowTrait", Talents = { Legendary = {} } },
    SpellLaser = { Name = "SpellLaser", TraitName = "SpellLaserTrait", Talents = { Legendary = {} } },
    SpellMeteor = { Name = "SpellMeteor", TraitName = "SpellMeteorTrait", Talents = { Legendary = {} } },
  }
  fx.g.TraitData = {
    SpellTimeSlowTrait = { Name = "SpellTimeSlowTrait", Icon = "IconTimeSlow" },
    SpellLaserTrait = { Name = "SpellLaserTrait", Icon = "IconLaser" },
    SpellMeteorTrait = { Name = "SpellMeteorTrait", Icon = "IconMeteor" },
  }

  local nextCompId = 5000
  local retailSpellEnv = setmetatable({
    SessionMapState = fx.g.SessionMapState,
    GameState = fx.g.GameState,
    CurrentRun = fx.g.CurrentRun,
    SpellData = fx.g.SpellData,
    TraitData = fx.g.TraitData,
    LootData = fx.g.LootData,
    Color = { Transparent = { 0, 0, 0, 0 } },
    ScreenCenterNativeOffsetX = 0,
    ScreenCenterNativeOffsetY = 0,
    ScreenData = {
      UpgradeChoice = {
        PurchaseButton = { Name = "ButtonSpell" },
        Highlight = {},
        Icon = {},
        IconOffsetX = 0,
        IconOffsetY = 0,
        TitleText = {},
        DescriptionText = {},
        TooltipOffsetX = 0,
        LineHeight = 20,
        StatLineLeft = {},
        StatLineRight = {},
        QuestIconOffsetX = 0,
        QuestIconOffsetY = 0,
        ButtonOffsetX = 0,
        Frame = {},
        BonusIconOffsetX = 0,
        BonusIconOffsetY = 0,
        SpellDuoIconOffsetX = 0,
        SpellDuoIconOffsetY = 0,
      },
    },
    SpellTalentData = {
      InitialBonuses = {
        [1] = { Animation = "MoonPhase1", Text = "Bonus1", BonusPoints = 2 },
        [2] = { Animation = "MoonPhase2", Text = "Bonus2", BonusPoints = 1 },
        [3] = { Animation = "MoonPhase3", Text = "Bonus3", BonusPoints = 0 },
      },
      ServeDuoGameRequirements = {},
    },
    IsEmpty = fx.g.IsEmpty,
    DeepCopyTable = deepCopy,
    ShallowCopyTable = shallowCopy,
    IsGameStateEligible = function() return true end,
    GetProcessedTraitData = function(args) return deepCopy(fx.g.TraitData[args.TraitName] or { Name = args.TraitName }) end,
    SetTraitTextData = function() end,
    GetTraitTooltip = function(td) return td.Name end,
    GetTraitFrame = function() return "Frame" end,
    HasActiveQuestForName = function() return false end,
    CreateScreenComponent = function(tbl)
      nextCompId = nextCompId + 1
      local c = shallowCopy(tbl or {})
      c.Id = nextCompId
      return c
    end,
    CreateTextBox = function() end,
    CreateTextBoxWithFormat = function() end,
    SetInteractProperty = function() end,
    SetAnimation = function() end,
    AttachLua = function() end,
    TeleportCursor = function() end,
    CreateAnimation = function() end,
    -- Deterministic ordering: remove SpellTimeSlow first when building buttons so PurchaseButton1 == SpellTimeSlow!
    RemoveRandomValue = function(tbl)
      for i = 1, #tbl do
        if tbl[i] == "SpellTimeSlow" then return table.remove(tbl, i) end
      end
      return table.remove(tbl, 1)
    end,
  }, { __index = _G })

  loadRetailFunction("SpellLogic.lua", "PregenerateSpells", retailSpellEnv)
  loadRetailFunction("SpellScreenLogic.lua", "GetEligibleSpells", retailSpellEnv)
  loadRetailFunction("SpellScreenLogic.lua", "CreateSpellButtons", retailSpellEnv)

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
  local _, c1 = pipe.connectClient("76561198000800001", SteamTransport, clock)
  c1:send("hello", Messages.hello("Alice", nil, 2, nil, BinWire.VERSION)); c1:flush()
  server:step(); c1:drain()

  local env1 = Messages.env(1, 1, 1, 0, server.tick, now)

  -- PHASE 1: Room setup runs REAL retail PregenerateSpells (NO pickup, NO SpellScreen yet!).
  retailSpellEnv.PregenerateSpells({ StripRequirements = true })
  eq(#fx.g.SessionMapState.SelectedSpells, 3, "retail PregenerateSpells populated 3 pre-gen spells")

  c1:send("E_SPELL_CHOOSE", Messages.eSpellChoose(env1, { opToken = 101, spellIdx = 1 }), { lane = NetBudget.LANE_EVENT }); c1:flush()
  now = now + NetBudget.SIM_DT; server:step()
  local errPre = c1:drain()
  ok(hasErrorReason(errPre, "no_spell_offer"), "pre-pickup E_SPELL_CHOOSE rejected with no_spell_offer")
  eq(fx.g.CurrentRun.Hero.SlottedSpell, nil, "SlottedSpell stays nil before pickup")
  eq(#fx.g.CurrentRun.Hero.Traits, 0, "0 traits granted before pickup")
  eq(#fx.g.SessionMapState.SelectedSpells, 3, "pre-pickup pool untouched by rejected E_SPELL_CHOOSE")

  -- PHASE 2: Real pickup opens SpellScreen and runs REAL retail GetEligibleSpells + CreateSpellButtons
  -- (WITHOUT hooks installed -> tests live ActiveScreens.SpellScreen button extraction!).
  local screen = { Name = "SpellScreen", StartX = 0, StartY = 0, SpacerY = 100, Components = {}, StripRequirements = true }
  fx.g.ActiveScreens.SpellScreen = screen
  retailSpellEnv.CreateSpellButtons(screen)

  eq(#fx.g.SessionMapState.SelectedSpells, 0, "retail CreateSpellButtons drained SessionMapState.SelectedSpells to 0")
  eq(screen.Components.PurchaseButton1.SpellName, "SpellTimeSlow", "PurchaseButton1 displays SpellTimeSlow")
  eq(screen.Components.PurchaseButton1.BonusTalentPoints, 2, "PurchaseButton1 carries BonusTalentPoints == 2")

  -- Reusing rolled-back opToken=101 MUST now SUCCEED and grant SpellTimeSlow + 2 bonus talent points!
  c1:send("E_SPELL_CHOOSE", Messages.eSpellChoose(env1, { opToken = 101, spellIdx = 1 }), { lane = NetBudget.LANE_EVENT }); c1:flush()
  now = now + NetBudget.SIM_DT; server:step()
  ok(fx.g.CurrentRun.Hero.SlottedSpell ~= nil and fx.g.CurrentRun.Hero.SlottedSpell.Name == "SpellTimeSlow",
    "post-CreateSpellButtons E_SPELL_CHOOSE granted SpellTimeSlow")
  eq(#fx.g.CurrentRun.Hero.Traits, 1, "granted SpellTimeSlowTrait")
  eq(fx.g.CurrentRun.Hero.Traits[1].Name, "SpellTimeSlowTrait", "trait name == SpellTimeSlowTrait")
  eq(fx.g.CurrentRun.NumTalentPoints, 2, "granted button BonusTalentPoints == 2")

  -- PHASE 3: Second E_SPELL_CHOOSE on same screen MUST be rejected with no_spell_offer!
  c1:drain()
  c1:send("E_SPELL_CHOOSE", Messages.eSpellChoose(env1, { opToken = 102, spellIdx = 2 }), { lane = NetBudget.LANE_EVENT }); c1:flush()
  now = now + NetBudget.SIM_DT; server:step()
  local errPost = c1:drain()
  ok(hasErrorReason(errPost, "no_spell_offer"), "post-consumption E_SPELL_CHOOSE rejected with no_spell_offer")
  eq(fx.g.CurrentRun.Hero.SlottedSpell.Name, "SpellTimeSlow", "SlottedSpell preserved after post-consume reject")
  eq(#fx.g.CurrentRun.Hero.Traits, 1, "no second spell trait granted")

  -- PHASE 4: Hooked CreateSpellButtons registers seat offer automatically, and OnScreenCloseFinished invalidates it!
  fx.g.CreateSpellButtons = retailSpellEnv.CreateSpellButtons
  fx.g.OnScreenCloseFinished = function(sc) fx.g.ActiveScreens[sc.Name] = nil end
  fx.g.AcceptAndCloseSpellScreen = function() end
  fx.g.OpenTalentScreen = function() end
  game:InstallHooks()

  fx.g.SessionMapState.SelectedSpells = { "SpellLaser", "SpellMeteor" }
  local screen2 = { Name = "SpellScreen", StartX = 0, StartY = 0, SpacerY = 100, Components = {}, StripRequirements = true }
  fx.g.ActiveScreens.SpellScreen = screen2
  fx.g.CreateSpellButtons(screen2)
  ok(game.seatSpellOffers and game.seatSpellOffers[1] ~= nil, "hooked CreateSpellButtons auto-registered seat 1 spell offer")
  eq(game.seatSpellOffers[1].options[1].SpellName, "SpellLaser", "auto-registered option 1 == SpellLaser")

  -- Closing screen invalidates the offer so a subsequent E_SPELL_CHOOSE rejects!
  fx.g.OnScreenCloseFinished(screen2)
  eq(game.seatSpellOffers[1], nil, "OnScreenCloseFinished cleared seat 1 spell offer")
  c1:drain()
  c1:send("E_SPELL_CHOOSE", Messages.eSpellChoose(env1, { opToken = 103, spellIdx = 1 }), { lane = NetBudget.LANE_EVENT }); c1:flush()
  now = now + NetBudget.SIM_DT; server:step()
  ok(hasErrorReason(c1:drain(), "no_spell_offer"), "E_SPELL_CHOOSE after SpellScreen close rejected")

  -- PHASE 5: Room change invalidates an open spell offer from the previous room!
  assert(game:OpenSpellOffer(1, { { SpellName = "SpellMeteor", TraitName = "SpellMeteorTrait" } }))
  local room2 = { Name = "F_Combat02", Encounter = {} }
  fx.g.CurrentRun.CurrentRoom = room2
  game.map = "F_Combat02"
  game.roomLoad = {
    room = room2, name = "F_Combat02", generation = 2,
    mapState = fx.g.SessionMapState, run = fx.g.CurrentRun, encounters = {}, encounterSerial = 0, id = 2,
  }
  local staleSpellRes, staleSpellWhy = game:HandleSpellChoose(1, Messages.eSpellChoose(env1, { opToken = 104, spellIdx = 1 }))
  eq(staleSpellRes, nil, "spell offer from previous room rejected")
  eq(staleSpellWhy, "no_spell_offer", "previous-room offer returns no_spell_offer")
  eq(fx.g.CurrentRun.Hero.SlottedSpell.Name, "SpellTimeSlow", "SlottedSpell untouched on room-stale reject")
end)

-- ============================================================================
-- Test 2: Astra R5 Major #3 — Escalating Boon Reroll Retail Cost, Eligibility,
--         Rollback & Per-Seat Isolation (with REAL RerollCosts & AttemptPanelReroll)
-- ============================================================================
runTest("2. Astra Major #3: 2nd boon reroll charges escalating retail cost (SpentRerolls[7001]=1 -> cost 2), rolls back on fail, enforces eligibility & per-seat isolation", function()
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

  -- Load REAL retail RerollCosts from MetaUpgradeData.lua!
  loadRetailTable("MetaUpgradeData.lua", "RerollCosts", fx.g)
  eq(fx.g.RerollCosts.Boon, 1, "retail RerollCosts.Boon == 1")
  eq(fx.g.RerollCosts.Hammer, -1, "retail RerollCosts.Hammer == -1")
  eq(fx.g.RerollCosts.ReuseIncrement, 1, "retail RerollCosts.ReuseIncrement == 1")

  fx.g.TraitData = {
    ZeusWeaponBoon = { Name = "ZeusWeaponBoon", Slot = "Melee" },
    ZeusSpecialBoon = { Name = "ZeusSpecialBoon", Slot = "Secondary" },
    ZeusSprintBoon = { Name = "ZeusSprintBoon", Slot = "Rush" },
    ZeusManaBoon = { Name = "ZeusManaBoon", Slot = "Mana" },
    ZeusCastBoon = { Name = "ZeusCastBoon", Slot = "Ranged" },
    PanelRerollMetaUpgrade = { Name = "PanelRerollMetaUpgrade" },
  }
  local hasPanelMeta = true
  fx.g.HeroHasTrait = function(name)
    if name == "PanelRerollMetaUpgrade" then return hasPanelMeta end
    return false
  end
  fx.g.LootData = {
    ZeusUpgrade = {
      Name = "ZeusUpgrade",
      GodLoot = true,
      Traits = { "ZeusWeaponBoon", "ZeusSpecialBoon", "ZeusSprintBoon", "ZeusManaBoon", "ZeusCastBoon" },
    },
    WeaponUpgrade = {
      Name = "WeaponUpgrade",
      Traits = { "ZeusWeaponBoon", "ZeusSpecialBoon" },
    },
  }

  local failDraw = false
  local drawCount = 0
  function fx.g.SetTraitsOnLoot(loot, args)
    drawCount = drawCount + 1
    if failDraw then error("boom draw") end
    local pool = { "ZeusWeaponBoon", "ZeusSpecialBoon", "ZeusSprintBoon", "ZeusManaBoon", "ZeusCastBoon" }
    local start = ((drawCount - 1) % 3) + 1
    loot.UpgradeOptions = {
      { ItemName = pool[start], Type = "Trait", Rarity = "Common" },
      { ItemName = pool[start + 1], Type = "Trait", Rarity = "Rare" },
    }
  end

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
  local _, c1 = pipe.connectClient("76561198000810001", SteamTransport, clock)
  c1:send("hello", Messages.hello("Alice", nil, 2, nil, BinWire.VERSION)); c1:flush()
  local _, c2 = pipe.connectClient("76561198000810002", SteamTransport, clock)
  c2:send("hello", Messages.hello("Bob", nil, 2, nil, BinWire.VERSION)); c2:flush()
  server:step(); c1:drain(); c2:drain()

  local hero2 = { ObjectId = 1000002, Name = "_GuestHero2", Health = 100, MaxHealth = 100, Traits = {}, TraitDictionary = {} }
  fx.registerGuestHero(game, 2, hero2, 110, 200)

  local lootObj = { ObjectId = 7001, Name = "ZeusUpgrade", GodLoot = true }
  fx.g.LootObjects[7001] = lootObj
  fx.positions[7001] = { X = 120, Y = 200 }
  StockBoon.register(game, fx.g, game.roomLoad, lootObj)
  assert(StockReward.take(game, 1, 7001))
  assert(StockReward.take(game, 2, 7001))
  server:step(); c1:drain(); c2:drain()

  local env1 = Messages.env(1, 1, 1, 0, server.tick, now)

  -- 2a. First reroll (cost 1): NumRerolls 2 -> 1, SpentRerolls[7001] = 1, op 1/1/1 -> 1/1/2.
  fx.g.CurrentRun.NumRerolls = 2
  c1:send("E_BOON_CHOOSE", Messages.eBoonChoose(env1, { opToken = 1, choiceIdx = 1, reroll = true }), { lane = NetBudget.LANE_EVENT }); c1:flush()
  now = now + NetBudget.SIM_DT; server:step()
  eq(fx.g.CurrentRun.NumRerolls, 1, "1st reroll deducted 1 (2 -> 1)")
  eq(fx.g.CurrentRun.CurrentRoom.SpentRerolls[7001], 1, "1st reroll recorded SpentRerolls[7001] == 1")
  eq(server.ownBoons[1].op, "1/1/2", "1st reroll bumped op to 1/1/2")

  -- 2b. EXACT Astra Major #3 repro: SpentRerolls[7001]=1, NumRerolls=1, actual cost=2 -> MUST REJECT!
  c1:drain()
  c1:send("E_BOON_CHOOSE", Messages.eBoonChoose(env1, { opToken = 2, choiceIdx = 1, reroll = true }), { lane = NetBudget.LANE_EVENT }); c1:flush()
  now = now + NetBudget.SIM_DT; server:step()
  ok(hasErrorReason(c1:drain(), "no_rerolls"), "2nd reroll with NumRerolls==1 (< cost 2) rejected with no_rerolls")
  eq(fx.g.CurrentRun.NumRerolls, 1, "rejected 2nd reroll kept NumRerolls == 1")
  eq(fx.g.CurrentRun.CurrentRoom.SpentRerolls[7001], 1, "rejected 2nd reroll kept SpentRerolls[7001] == 1")
  eq(server.ownBoons[1].op, "1/1/2", "rejected 2nd reroll kept op == 1/1/2")

  -- 2c. Failed draw at NumRerolls=2 preserves NumRerolls==2, SpentRerolls[7001]==1, op=='1/1/2'!
  fx.g.CurrentRun.NumRerolls = 2
  failDraw = true
  local fRes, fWhy = game:RerollBoon(1, "1/1/2")
  failDraw = false
  eq(fRes, nil, "failed 2nd draw returns nil")
  ok(tostring(fWhy):find("boom draw", 1, true) ~= nil, "failed 2nd draw propagates error")
  eq(fx.g.CurrentRun.NumRerolls, 2, "failed draw preserved NumRerolls == 2")
  eq(fx.g.CurrentRun.CurrentRoom.SpentRerolls[7001], 1, "failed draw preserved SpentRerolls[7001] == 1")
  eq(StockReward.openBoon(game, 1).op, "1/1/2", "failed draw preserved op == 1/1/2")

  -- 2d. Missing PanelRerollMetaUpgrade blocks reroll without touching NumRerolls or SpentRerolls!
  hasPanelMeta = false
  local noMetaRes, noMetaWhy = game:RerollBoon(1, "1/1/2")
  hasPanelMeta = true
  eq(noMetaRes, nil, "missing PanelRerollMetaUpgrade returns nil")
  eq(noMetaWhy, "reroll_blocked", "missing PanelRerollMetaUpgrade returns reroll_blocked")
  eq(fx.g.CurrentRun.NumRerolls, 2, "reroll_blocked preserved NumRerolls == 2")
  eq(fx.g.CurrentRun.CurrentRoom.SpentRerolls[7001], 1, "reroll_blocked preserved SpentRerolls[7001] == 1")

  -- 2e. 2nd reroll with NumRerolls=2 (cost=2) SUCCEEDS -> NumRerolls=0, SpentRerolls[7001]=2, op='1/1/3'!
  c1:send("E_BOON_CHOOSE", Messages.eBoonChoose(env1, { opToken = 2, choiceIdx = 1, reroll = true }), { lane = NetBudget.LANE_EVENT }); c1:flush()
  now = now + NetBudget.SIM_DT; server:step()
  eq(fx.g.CurrentRun.NumRerolls, 0, "2nd reroll deducted 2 (2 -> 0)")
  eq(fx.g.CurrentRun.CurrentRoom.SpentRerolls[7001], 2, "2nd reroll bumped SpentRerolls[7001] to 2")
  eq(server.ownBoons[1].op, "1/1/3", "2nd reroll advanced op 1/1/2 -> 1/1/3")

  -- 2f. Per-seat isolation: Seat 2's 1st reroll on shared loot 7001 STILL costs 1 (not 3)!
  fx.g.CurrentRun.NumRerolls = 1
  local s2Res, s2Why = game:RerollBoon(2, "1/1/1")
  ok(s2Res ~= nil, "seat 2 1st reroll on shared loot succeeded at cost 1: " .. tostring(s2Why))
  eq(fx.g.CurrentRun.NumRerolls, 0, "seat 2 1st reroll deducted 1 (1 -> 0)")
  eq(s2Res.op, "1/1/2", "seat 2 op advanced 1/1/1 -> 1/1/2")
  -- Seat 2's 2nd reroll now costs 2 (rejected at NumRerolls=1)!
  fx.g.CurrentRun.NumRerolls = 1
  local s2Second, s2SecondWhy = game:RerollBoon(2, "1/1/2")
  eq(s2Second, nil, "seat 2 2nd reroll rejected at NumRerolls==1")
  eq(s2SecondWhy, "no_rerolls", "seat 2 2nd reroll returns no_rerolls")

  -- 2g. Path 3 REAL retail AttemptPanelReroll rollback test (cost=3 for seat 1's 3rd reroll) + Hammer block!
  local savedSetTraits = fx.g.SetTraitsOnLoot
  fx.g.SetTraitsOnLoot = nil
  local panelEnv = setmetatable({
    CurrentRun = fx.g.CurrentRun,
    ScreenState = fx.g.ScreenState,
    RerollCosts = fx.g.RerollCosts,
    IncrementTableValue = fx.g.IncrementTableValue,
    CannotRerollPanelPresentation = function() end,
    AddInputBlock = function() end,
    HideTopMenuScreenTooltips = function() end,
    UpdateRerollUI = function() end,
    RandomSynchronize = function() end,
    InvalidateCheckpoint = function() end,
    PreRerollPanelPresentation = function() end,
    PostRerollPanelPresentation = function() end,
    RemoveInputBlock = function() end,
    wait = function() end,
    CallFunctionName = function() error("panel reroll simulated failure") end,
  }, { __index = _G })
  loadRetailFunction("InteractLogic.lua", "AttemptPanelReroll", panelEnv)
  fx.g.AttemptPanelReroll = panelEnv.AttemptPanelReroll

  local spentBeforePath3 = fx.g.CurrentRun.CurrentRoom.SpentRerolls[7001]
  fx.g.CurrentRun.NumRerolls = 3
  local p3Res, p3Why = game:RerollBoon(1, "1/1/3")
  eq(p3Res, nil, "failed Path 3 AttemptPanelReroll returns nil")
  ok(tostring(p3Why):find("panel reroll simulated failure", 1, true) ~= nil, "Path 3 failure reason propagated")
  eq(fx.g.CurrentRun.NumRerolls, 3, "Path 3 failure rolled back NumRerolls to 3")
  eq(fx.g.CurrentRun.CurrentRoom.SpentRerolls[7001], spentBeforePath3, "Path 3 failure rolled back SpentRerolls[7001]")
  fx.g.SetTraitsOnLoot = savedSetTraits
  fx.g.AttemptPanelReroll = nil

  -- Hammer (WeaponUpgrade) is blocked by RerollCosts.Hammer == -1!
  local hammerObj = { ObjectId = 7002, Name = "WeaponUpgrade" }
  fx.g.LootObjects[7002] = hammerObj
  fx.positions[7002] = { X = 140, Y = 200 }
  StockBoon.register(game, fx.g, game.roomLoad, hammerObj)
  assert(StockReward.take(game, 1, 7002))
  local hRes, hWhy = game:RerollBoon(1, "1/2/1")
  eq(hRes, nil, "Hammer reroll blocked")
  eq(hWhy, "reroll_blocked", "Hammer returns reroll_blocked")
end)

-- ============================================================================
-- Test 3: Astra R5 Major #4 — Strict Path of Stars Talent Session Lifecycle
-- ============================================================================
runTest("3. Astra Major #4: ReadOnly TalentScreen, no-session, closed session & room change NEVER mint free base point; real session grants exactly 1 base pick", function()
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
      [1] = { [1] = { Name = "TalentNode1", Rarity = "Common", GoldCost = 20 } },
      [2] = { [1] = { Name = "TalentNode2", Rarity = "Rare", LinkFrom = { 1 } } },
      [3] = { [1] = { Name = "TalentNode3", Rarity = "Epic", LinkFrom = { 1 } } },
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
  local _, c1 = pipe.connectClient("76561198000820001", SteamTransport, clock)
  c1:send("hello", Messages.hello("Alice", nil, 2, nil, BinWire.VERSION)); c1:flush()
  server:step(); c1:drain()

  local env1 = Messages.env(1, 1, 1, 0, server.tick, now)

  -- 3a. EXACT Astra Major #4 repro: ReadOnly TalentScreen, NumTalentPoints=0, no reward -> REJECTED!
  fx.g.ActiveScreens.TalentScreen = { Name = "TalentScreen", ReadOnly = true }
  c1:send("E_TALENT_INVEST", Messages.eTalentInvest(env1, { opToken = 1, col = 1, row = 1 }), { lane = NetBudget.LANE_EVENT }); c1:flush()
  now = now + NetBudget.SIM_DT; server:step()
  ok(hasErrorReason(c1:drain(), "talent_screen_readonly"), "ReadOnly TalentScreen rejected with talent_screen_readonly")
  eq(fx.g.CurrentRun.Hero.SlottedSpell.Talents[1][1].Invested, nil, "ReadOnly screen did NOT set Invested=true")
  eq(fx.g.CurrentRun.NumTalentPoints, 0, "NumTalentPoints remains 0")

  -- ReadOnly screen ALSO blocks payGold and extra NumTalentPoints!
  fx.g.CurrentRun.NumTalentPoints = 1
  c1:send("E_TALENT_INVEST", Messages.eTalentInvest(env1, { opToken = 2, col = 1, row = 1, payGold = true }), { lane = NetBudget.LANE_EVENT }); c1:flush()
  now = now + NetBudget.SIM_DT; server:step()
  ok(hasErrorReason(c1:drain(), "talent_screen_readonly"), "ReadOnly screen rejected payGold")
  eq(fx.g.GameState.Resources.Money, 100, "ReadOnly screen spent 0 Money")
  c1:send("E_TALENT_INVEST", Messages.eTalentInvest(env1, { opToken = 3, col = 1, row = 1 }), { lane = NetBudget.LANE_EVENT }); c1:flush()
  now = now + NetBudget.SIM_DT; server:step()
  ok(hasErrorReason(c1:drain(), "talent_screen_readonly"), "ReadOnly screen rejected even with NumTalentPoints==1")
  eq(fx.g.CurrentRun.NumTalentPoints, 1, "ReadOnly screen preserved NumTalentPoints == 1")
  fx.g.CurrentRun.NumTalentPoints = 0

  -- 3b. No screen / no session, NumTalentPoints=0, hero has talent tree -> REJECTED!
  fx.g.ActiveScreens.TalentScreen = nil
  c1:send("E_TALENT_INVEST", Messages.eTalentInvest(env1, { opToken = 4, col = 1, row = 1 }), { lane = NetBudget.LANE_EVENT }); c1:flush()
  now = now + NetBudget.SIM_DT; server:step()
  ok(hasErrorReason(c1:drain(), "no_talent_points"), "no-session at NumTalentPoints==0 rejected with no_talent_points")
  eq(fx.g.CurrentRun.Hero.SlottedSpell.Talents[1][1].Invested, nil, "no-session did NOT invest")

  -- 3c. Closed session (OpenTalentOffer -> CloseTalentOffer) at NumTalentPoints=0 -> REJECTED!
  assert(game:OpenTalentOffer(1, 1))
  game:CloseTalentOffer(1)
  c1:send("E_TALENT_INVEST", Messages.eTalentInvest(env1, { opToken = 5, col = 1, row = 1 }), { lane = NetBudget.LANE_EVENT }); c1:flush()
  now = now + NetBudget.SIM_DT; server:step()
  ok(hasErrorReason(c1:drain(), "no_talent_points"), "closed talent session rejected with no_talent_points")
  eq(fx.g.CurrentRun.Hero.SlottedSpell.Talents[1][1].Invested, nil, "closed session did NOT invest")

  -- 3d. Hooked OpenTalentScreen(ReadOnly=true) does NOT open a session; OpenTalentScreen(ReadOnly=false) DOES,
  --     and OnScreenCloseFinished closes it!
  fx.g.OpenTalentScreen = function(args, spellItem)
    fx.g.ActiveScreens.TalentScreen = { Name = "TalentScreen", ReadOnly = args and args.ReadOnly == true }
  end
  fx.g.OnScreenCloseFinished = function(sc) fx.g.ActiveScreens[sc.Name] = nil end
  fx.g.CreateSpellButtons = function() end
  fx.g.AcceptAndCloseSpellScreen = function() end
  game:InstallHooks()

  fx.g.OpenTalentScreen({ ReadOnly = true }, nil)
  eq(game.seatTalentSessions and game.seatTalentSessions[1], nil, "hooked OpenTalentScreen(ReadOnly=true) opened NO session")
  fx.g.OnScreenCloseFinished(fx.g.ActiveScreens.TalentScreen)

  fx.g.OpenTalentScreen({ ReadOnly = false }, { AddTalentPoints = 1 })
  ok(game.seatTalentSessions and game.seatTalentSessions[1] ~= nil and game.seatTalentSessions[1].baseAvailable == true,
    "hooked OpenTalentScreen(ReadOnly=false) opened investable session")
  fx.g.OnScreenCloseFinished(fx.g.ActiveScreens.TalentScreen)
  eq(game.seatTalentSessions[1], nil, "OnScreenCloseFinished closed talent session")

  -- 3e. Live non-ReadOnly ActiveScreens.TalentScreen with NumTalentPoints==0: 1st pick ACCEPTED, 2nd pick REJECTED!
  fx.g.ActiveScreens.TalentScreen = { Name = "TalentScreen", ReadOnly = false }
  c1:send("E_TALENT_INVEST", Messages.eTalentInvest(env1, { opToken = 6, col = 1, row = 1 }), { lane = NetBudget.LANE_EVENT }); c1:flush()
  now = now + NetBudget.SIM_DT; server:step()
  eq(fx.g.CurrentRun.Hero.SlottedSpell.Talents[1][1].Invested, true, "non-ReadOnly TalentScreen 1st pick succeeded")
  eq(fx.g.CurrentRun.NumTalentPoints, 0, "NumTalentPoints stays 0")

  c1:drain()
  c1:send("E_TALENT_INVEST", Messages.eTalentInvest(env1, { opToken = 7, col = 2, row = 1 }), { lane = NetBudget.LANE_EVENT }); c1:flush()
  now = now + NetBudget.SIM_DT; server:step()
  ok(hasErrorReason(c1:drain(), "no_talent_points"), "2nd pick on consumed TalentScreen rejected")
  eq(fx.g.CurrentRun.Hero.SlottedSpell.Talents[2][1].Invested, nil, "2nd node NOT invested")

  -- 3f. Room change invalidates prior room's OpenTalentOffer!
  fx.g.ActiveScreens.TalentScreen = nil
  assert(game:OpenTalentOffer(1, 1))
  local room2 = { Name = "F_Combat02", Encounter = {} }
  fx.g.CurrentRun.CurrentRoom = room2
  game.map = "F_Combat02"
  game.roomLoad = {
    room = room2, name = "F_Combat02", generation = 2,
    mapState = fx.g.SessionMapState, run = fx.g.CurrentRun, encounters = {}, encounterSerial = 0, id = 2,
  }
  local staleRes, staleWhy = game:HandleTalentInvest(1, Messages.eTalentInvest(env1, { opToken = 8, col = 2, row = 1 }))
  eq(staleRes, nil, "prior-room OpenTalentOffer invalidated after room change")
  eq(staleWhy, "no_talent_points", "stale talent session returns no_talent_points")
  eq(fx.g.CurrentRun.Hero.SlottedSpell.Talents[2][1].Invested, nil, "stale session did NOT invest")
end)

-- ============================================================================
-- Test 4: Astra R5 Major #5 — Symmetric Market Buy/Sell FlipSides Enforcement
--         with REAL MarketLogic.lua:GenerateMarketItems
-- ============================================================================
runTest("4. Astra Major #5: Market buy/sell direction strictly enforces FlipSides across all lookup paths (including slotIdx and shared resource names)", function()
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

  local buyGiftTemplate = { BuyName = "GiftPoints", BuyAmount = 2, Cost = { Money = 10 }, Priority = true }
  local buyMolyTemplate = { BuyName = "PlantFMoly", BuyAmount = 1, Cost = { Money = 5 }, Priority = true }
  local sellMolyTemplate = { BuyName = "Bones", BuyAmount = 5, Cost = { PlantFMoly = 1 } }
  fx.g.ScreenData = {
    MarketScreen = {
      ItemCategories = {
        [1] = {
          Name = "MarketScreen_Resources",
          -- Buy tab (FlipSides nil/false)
          [1] = buyGiftTemplate,
          [2] = buyMolyTemplate,
        },
        [2] = {
          Name = "MarketScreen_Sell",
          FlipSides = true,
          [1] = sellMolyTemplate,
        },
      },
    },
  }

  -- Generate live CurrentRun.MarketItems using REAL retail MarketLogic.lua:GenerateMarketItems!
  local marketEnv = setmetatable({
    CurrentRun = fx.g.CurrentRun,
    ScreenData = fx.g.ScreenData,
    IsGameStateEligible = function() return true end,
    DeepCopyTable = deepCopy,
  }, { __index = _G })
  loadRetailFunction("MarketLogic.lua", "GenerateMarketItems", marketEnv)
  fx.g.CurrentRun.MarketItems = nil
  marketEnv.GenerateMarketItems(nil, {})
  eq(#fx.g.CurrentRun.MarketItems[1], 2, "retail GenerateMarketItems populated 2 buy-tab items")
  eq(#fx.g.CurrentRun.MarketItems[2], 1, "retail GenerateMarketItems populated 1 sell-tab item")

  fx.g.GameState.Resources = { Money = 100, GiftPoints = 0, PlantFMoly = 3, Bones = 0 }
  fx.g.GameState.MarketSales = 0

  local now = 10.0
  local clock = function() return now end
  local pipe = makeSteamPipe()
  local server = assert(Server.liveSteam(pipe.serverApi, 0, game, clock))
  local _, c1 = pipe.connectClient("76561198000830001", SteamTransport, clock)
  c1:send("hello", Messages.hello("Alice", nil, 2, nil, BinWire.VERSION)); c1:flush()
  server:step(); c1:drain()

  local env1 = Messages.env(1, 1, 1, 0, server.tick, now)

  -- 4a. EXACT Astra Major #5 repro: sell_all(Money) on buy tab (with and without slotIdx=1) MUST BE REJECTED!
  c1:send("E_HUB_CLAIM", Messages.eHubClaim(env1, {
    opToken = 1,
    payload = { kind = "market_trade", mode = "sell_all", itemKey = "Money" },
  }), { lane = NetBudget.LANE_EVENT }); c1:flush()
  now = now + NetBudget.SIM_DT; server:step()
  ok(hasErrorReason(c1:drain(), "market_item_not_found"), "sell_all(Money) on buy tab rejected")
  eq(fx.g.GameState.Resources.Money, 100, "Money untouched (100)")
  eq(fx.g.GameState.Resources.GiftPoints, 0, "GiftPoints untouched (0)")
  eq(fx.g.CurrentRun.MarketItems[1][1].SoldOut, nil, "buy-tab item SoldOut untouched")
  eq(fx.g.GameState.MarketSales, 0, "MarketSales untouched (0)")

  -- Also reject sell_all(Money, slotIdx=1) AND sell_one(Money, slotIdx=1)!
  c1:send("E_HUB_CLAIM", Messages.eHubClaim(env1, {
    opToken = 2,
    payload = { kind = "market_trade", mode = "sell_all", itemKey = "Money", slotIdx = 1 },
  }), { lane = NetBudget.LANE_EVENT })
  c1:send("E_HUB_CLAIM", Messages.eHubClaim(env1, {
    opToken = 3,
    payload = { kind = "market_trade", mode = "sell_one", itemKey = "Money", slotIdx = 1 },
  }), { lane = NetBudget.LANE_EVENT }); c1:flush()
  now = now + NetBudget.SIM_DT; server:step()
  ok(hasErrorReason(c1:drain(), "market_item_not_found"), "sell_all/sell_one with slotIdx=1 on buy tab rejected")
  eq(fx.g.GameState.Resources.Money, 100, "Money still 100")
  eq(fx.g.GameState.Resources.GiftPoints, 0, "GiftPoints still 0")
  eq(fx.g.CurrentRun.MarketItems[1][1].SoldOut, nil, "buy-tab item SoldOut still nil")

  -- 4b. Buying from FlipSides=true sell tab (by name or slotIdx=1) MUST BE REJECTED!
  c1:send("E_HUB_CLAIM", Messages.eHubClaim(env1, {
    opToken = 4,
    payload = { kind = "market_trade", mode = "buy", itemKey = "Bones" },
  }), { lane = NetBudget.LANE_EVENT })
  c1:send("E_HUB_CLAIM", Messages.eHubClaim(env1, {
    opToken = 5,
    payload = { kind = "market_trade", mode = "buy", itemKey = "Bones", slotIdx = 1 },
  }), { lane = NetBudget.LANE_EVENT }); c1:flush()
  now = now + NetBudget.SIM_DT; server:step()
  ok(hasErrorReason(c1:drain(), "market_item_not_found"), "buy(Bones) targeting FlipSides sell tab rejected")
  eq(fx.g.GameState.Resources.Bones, 0, "Bones untouched (0)")
  eq(fx.g.GameState.Resources.PlantFMoly, 3, "PlantFMoly untouched (3)")
  eq(fx.g.CurrentRun.MarketItems[2][1].SoldOut, nil, "sell-tab item SoldOut untouched")

  -- 4c. Shared resource name across tabs (PlantFMoly buyable on Buy tab slot 2, sellable on Sell tab slot 1):
  --     buy(PlantFMoly) hits Buy tab only; sell_all(PlantFMoly) hits Sell tab only!
  c1:send("E_HUB_CLAIM", Messages.eHubClaim(env1, {
    opToken = 6,
    payload = { kind = "market_trade", mode = "buy", itemKey = "PlantFMoly" },
  }), { lane = NetBudget.LANE_EVENT }); c1:flush()
  now = now + NetBudget.SIM_DT; server:step()
  eq(fx.g.GameState.Resources.Money, 95, "buy(PlantFMoly) spent 5 Money on Buy tab (100 -> 95)")
  eq(fx.g.GameState.Resources.PlantFMoly, 4, "buy(PlantFMoly) granted +1 PlantFMoly (3 -> 4)")
  eq(fx.g.GameState.Resources.Bones, 0, "buy(PlantFMoly) did NOT touch Sell tab Bones")

  -- Valid buy(GiftPoints, slotIdx=1) on Buy tab succeeds!
  c1:send("E_HUB_CLAIM", Messages.eHubClaim(env1, {
    opToken = 7,
    payload = { kind = "market_trade", mode = "buy", itemKey = "GiftPoints", slotIdx = 1 },
  }), { lane = NetBudget.LANE_EVENT }); c1:flush()
  now = now + NetBudget.SIM_DT; server:step()
  eq(fx.g.GameState.Resources.Money, 85, "buy(GiftPoints) spent 10 Money (95 -> 85)")
  eq(fx.g.GameState.Resources.GiftPoints, 2, "buy(GiftPoints) granted +2 GiftPoints")

  -- Valid sell_all(PlantFMoly, slotIdx=1) on Sell tab succeeds and sells all 4 PlantFMoly -> 20 Bones!
  c1:send("E_HUB_CLAIM", Messages.eHubClaim(env1, {
    opToken = 8,
    payload = { kind = "market_trade", mode = "sell_all", itemKey = "PlantFMoly", slotIdx = 1 },
  }), { lane = NetBudget.LANE_EVENT }); c1:flush()
  now = now + NetBudget.SIM_DT; server:step()
  eq(fx.g.GameState.Resources.PlantFMoly, 0, "sell_all(PlantFMoly) sold all 4 PlantFMoly")
  eq(fx.g.GameState.Resources.Bones, 20, "sell_all(PlantFMoly) credited 4 * 5 == 20 Bones")
  eq(fx.g.CurrentRun.MarketItems[2][1].SoldOut, true, "live sell-tab copy marked SoldOut=true")
  eq(buyGiftTemplate.SoldOut, nil, "static buyGiftTemplate remains read-only")
  eq(sellMolyTemplate.SoldOut, nil, "static sellMolyTemplate remains read-only")
end)

-- ============================================================================
-- Test 5: Astra R6 #1, #2, #3 — Selene Mixed Path No Double-Grant, Seat-1/Seat-2
--         Offer Isolation, & Retail Blocking OpenTalentScreen Close Lifecycle
-- ============================================================================
runTest("5. Astra R6 #1/#2/#3: Selene mixed network+retail accept pays once, Seat 2 cannot steal Seat 1 offer, and retail blocking OpenTalentScreen closes session cleanly", function()
  local fx = makeEnv()
  local Session = fx.env.import("protocol/session.lua")
  local Game = fx.env.import("hack/game.lua")
  local Server = fx.env.import("authority/server.lua")
  local Messages = fx.env.import("protocol/messages.lua")
  local NetBudget = fx.env.import("protocol/net_budget.lua")
  local SteamTransport = fx.env.import("net/steam_transport.lua")
  local BinWire = fx.env.import("protocol/bin_wire.lua")

  fx.g.SpellData = {
    SpellTimeSlow = { Name = "SpellTimeSlow", TraitName = "SpellTimeSlowTrait", Talents = { Legendary = {} } },
    SpellLaser = { Name = "SpellLaser", TraitName = "SpellLaserTrait", Talents = { Legendary = {} } },
    SpellMeteor = { Name = "SpellMeteor", TraitName = "SpellMeteorTrait", Talents = { Legendary = {} } },
  }
  fx.g.TraitData = {
    SpellTimeSlowTrait = { Name = "SpellTimeSlowTrait", Icon = "IconTimeSlow" },
    SpellLaserTrait = { Name = "SpellLaserTrait", Icon = "IconLaser" },
    SpellMeteorTrait = { Name = "SpellMeteorTrait", Icon = "IconMeteor" },
  }

  local nextCompId = 6000
  local closeStartedCount, closeFinishedCount = 0, 0
  local retailSpellEnv = setmetatable({
    SessionMapState = fx.g.SessionMapState,
    GameState = fx.g.GameState,
    CurrentRun = fx.g.CurrentRun,
    SpellData = fx.g.SpellData,
    TraitData = fx.g.TraitData,
    LootData = fx.g.LootData,
    UIData = { SpellMenuId = "SpellMenu" },
    Color = { Transparent = { 0, 0, 0, 0 } },
    ScreenCenterNativeOffsetX = 0,
    ScreenCenterNativeOffsetY = 0,
    ScreenData = {
      UpgradeChoice = {
        PurchaseButton = { Name = "ButtonSpell" },
        Highlight = {},
        Icon = {},
        IconOffsetX = 0,
        IconOffsetY = 0,
        TitleText = {},
        DescriptionText = {},
        TooltipOffsetX = 0,
        LineHeight = 20,
        StatLineLeft = {},
        StatLineRight = {},
        QuestIconOffsetX = 0,
        QuestIconOffsetY = 0,
        ButtonOffsetX = 0,
        Frame = {},
        BonusIconOffsetX = 0,
        BonusIconOffsetY = 0,
        SpellDuoIconOffsetX = 0,
        SpellDuoIconOffsetY = 0,
      },
    },
    SpellTalentData = {
      InitialBonuses = {
        [1] = { Animation = "MoonPhase1", Text = "Bonus1", BonusPoints = 2 },
        [2] = { Animation = "MoonPhase2", Text = "Bonus2", BonusPoints = 1 },
        [3] = { Animation = "MoonPhase3", Text = "Bonus3", BonusPoints = 0 },
      },
      ServeDuoGameRequirements = {},
    },
    IsEmpty = fx.g.IsEmpty,
    DeepCopyTable = deepCopy,
    ShallowCopyTable = shallowCopy,
    IsGameStateEligible = function() return true end,
    GetProcessedTraitData = function(args) return deepCopy(fx.g.TraitData[args.TraitName] or { Name = args.TraitName }) end,
    SetTraitTextData = function() end,
    GetTraitTooltip = function(td) return td.Name end,
    GetTraitFrame = function() return "Frame" end,
    HasActiveQuestForName = function() return false end,
    CreateScreenComponent = function(tbl)
      nextCompId = nextCompId + 1
      local c = shallowCopy(tbl or {})
      c.Id = nextCompId
      return c
    end,
    CreateTextBox = function() end,
    CreateTextBoxWithFormat = function() end,
    SetInteractProperty = function() end,
    SetAnimation = function() end,
    AttachLua = function() end,
    TeleportCursor = function() end,
    CreateAnimation = function() end,
    RemoveRandomValue = function(tbl) return table.remove(tbl, 1) end,
    CreateTalentTree = function()
      return {
        [1] = { [1] = { Name = "TalentNode1", Rarity = "Common", GoldCost = 20 } },
        [2] = { [1] = { Name = "TalentNode2", Rarity = "Rare", LinkFrom = { 1 } } },
      }
    end,
    AddTraitToHero = function(args)
      local tr = { Name = args.TraitName }
      table.insert(fx.g.CurrentRun.Hero.Traits, tr)
      return tr
    end,
  }, { __index = _G })
  for _, fnName in ipairs({
    "AddInputBlock", "SetAlpha", "SelectSpellPresentation", "SetConfigOption",
    "OnScreenCloseStarted", "Destroy", "CloseScreen", "AltAspectRatioFramesHide",
    "CloseSpellScreenPresentation", "SetPlayerVulnerable", "RemovePlayerImmuneToForce",
    "OnScreenCloseFinished", "RemoveInputBlock", "ShowCombatUI", "notifyExistingWaiters",
    "UpdateTalentPointInvestedCache", "wait", "thread", "CheckRoomExitsReady", "GetAllIds",
  }) do
    retailSpellEnv[fnName] = function() end
  end

  loadRetailFunction("SpellScreenLogic.lua", "GetEligibleSpells", retailSpellEnv)
  loadRetailFunction("SpellScreenLogic.lua", "CreateSpellButtons", retailSpellEnv)
  loadRetailFunction("SpellScreenLogic.lua", "AcceptAndCloseSpellScreen", retailSpellEnv)

  fx.g.CreateSpellButtons = retailSpellEnv.CreateSpellButtons
  fx.g.AcceptAndCloseSpellScreen = retailSpellEnv.AcceptAndCloseSpellScreen
  fx.g.OnScreenCloseStarted = function(sc) closeStartedCount = closeStartedCount + 1 end
  fx.g.OnScreenCloseFinished = function(sc)
    closeFinishedCount = closeFinishedCount + 1
    if type(sc) == "table" and sc.Name then
      fx.g.ActiveScreens[sc.Name] = nil
    end
  end
  fx.g.CloseScreen = function() end
  fx.g.GetAllIds = function() return { 1 } end
  fx.g.CreateTalentTree = retailSpellEnv.CreateTalentTree
  fx.g.OpenTalentScreen = function(args, spellItem)
    local live = { Name = "TalentScreen", ReadOnly = args and args.ReadOnly == true, Source = spellItem }
    fx.g.ActiveScreens.TalentScreen = live
    if not live.ReadOnly then
      -- Retail TalentScreenLogic.lua:125 blocking HandleScreenInput runs close hooks BEFORE OpenTalentScreen returns!
      fx.g.OnScreenCloseStarted(live)
      fx.g.OnScreenCloseFinished(live)
    end
  end

  local session = Session.new("serve", 4)
  local game = Game.new(session)
  game.map = "F_Combat01"
  game.roomLoad = {
    room = fx.g.CurrentRun.CurrentRoom, name = "F_Combat01", generation = 1,
    mapState = fx.g.SessionMapState, run = fx.g.CurrentRun, encounters = {}, encounterSerial = 0, id = 1,
  }
  game:InstallHooks()

  local now = 10.0
  local clock = function() return now end
  local pipe = makeSteamPipe()
  local server = assert(Server.liveSteam(pipe.serverApi, 0, game, clock))
  local _, c1 = pipe.connectClient("76561198000900001", SteamTransport, clock)
  c1:send("hello", Messages.hello("Alice", nil, 2, nil, BinWire.VERSION)); c1:flush()
  local _, c2 = pipe.connectClient("76561198000900002", SteamTransport, clock)
  c2:send("hello", Messages.hello("Bob", nil, 2, nil, BinWire.VERSION)); c2:flush()
  server:step(); c1:drain(); c2:drain()

  local hero2 = { ObjectId = 1000002, Name = "_GuestHero2", Health = 100, MaxHealth = 100, Traits = {}, TraitDictionary = {} }
  fx.registerGuestHero(game, 2, hero2, 110, 200)
  local env1 = Messages.env(1, 1, 1, 0, server.tick, now)
  local env2 = Messages.env(2, 1, 1, 0, server.tick, now)

  -- 5a. Astra R6 #2: Seat 1 opens Selene SpellScreen; Seat 2 MUST NOT steal it!
  fx.g.SessionMapState.SelectedSpells = { "SpellTimeSlow", "SpellLaser", "SpellMeteor" }
  local screen1 = {
    Name = "SpellScreen", StartX = 0, StartY = 0, SpacerY = 100, Components = {}, StripRequirements = true,
    Source = { ObjectId = 55, BoughtFromShop = true },
  }
  fx.g.ActiveScreens.SpellScreen = screen1
  fx.g.CreateSpellButtons(screen1)
  eq(screen1._h2tSpellOfferSeat, 1, "CreateSpellButtons stamped _h2tSpellOfferSeat == 1")
  ok(game.seatSpellOffers and game.seatSpellOffers[1] ~= nil, "seat 1 offer registered")

  c2:send("E_SPELL_CHOOSE", Messages.eSpellChoose(env2, { opToken = 500, spellIdx = 1 }), { lane = NetBudget.LANE_EVENT }); c2:flush()
  now = now + NetBudget.SIM_DT; server:step()
  ok(hasErrorReason(c2:drain(), "no_spell_offer"), "seat 2 E_SPELL_CHOOSE against seat 1 screen rejected with no_spell_offer")
  eq(hero2.SlottedSpell, nil, "seat 2 SlottedSpell remains nil")
  eq(#hero2.Traits, 0, "seat 2 gained 0 traits")
  eq(screen1._h2tSpellOfferConsumed, nil, "seat 1 screen remains unconsumed")

  -- Also verify unhooked ActiveScreens.SpellScreen (without CreateSpellButtons hook) still belongs to seat 1!
  game.seatSpellOffers = {}
  screen1._h2tSpellOfferSeat = nil
  c2:send("E_SPELL_CHOOSE", Messages.eSpellChoose(env2, { opToken = 501, spellIdx = 1 }), { lane = NetBudget.LANE_EVENT }); c2:flush()
  now = now + NetBudget.SIM_DT; server:step()
  ok(hasErrorReason(c2:drain(), "no_spell_offer"), "seat 2 rejected against unhooked host SpellScreen")
  eq(hero2.SlottedSpell, nil, "seat 2 SlottedSpell still nil")
  eq(screen1._h2tSpellOfferConsumed, nil, "unhooked host screen still unconsumed")

  -- 5b. Astra R6 #1: Seat 1 claims via network E_SPELL_CHOOSE -> screen closes cleanly,
  --     AND subsequent retail AcceptAndCloseSpellScreen does NOT double-grant!
  c1:send("E_SPELL_CHOOSE", Messages.eSpellChoose(env1, { opToken = 600, spellIdx = 1 }), { lane = NetBudget.LANE_EVENT }); c1:flush()
  now = now + NetBudget.SIM_DT; server:step()
  eq(fx.g.CurrentRun.Hero.SlottedSpell.Name, "SpellTimeSlow", "seat 1 granted SpellTimeSlow")
  eq(#fx.g.CurrentRun.Hero.Traits, 1, "seat 1 granted 1 trait")
  eq(fx.g.CurrentRun.NumTalentPoints, 2, "seat 1 granted +2 bonus points")
  eq(screen1._h2tSpellOfferConsumed, true, "screen1 marked consumed")
  eq(screen1.Closing, true, "screen1 marked Closing")
  eq(fx.g.ActiveScreens.SpellScreen, nil, "HandleSpellChoose closed/detached live retail SpellScreen")
  ok(closeStartedCount >= 1 and closeFinishedCount >= 1, "HandleSpellChoose invoked retail close hooks")

  -- Invoke hooked retail AcceptAndCloseSpellScreen on the already-consumed screen1 -> ZERO duplicate grant!
  fx.g.AcceptAndCloseSpellScreen(screen1, screen1.Components.PurchaseButton1)
  eq(#fx.g.CurrentRun.Hero.Traits, 1, "retail AcceptAndCloseSpellScreen did NOT double-grant trait")
  eq(fx.g.CurrentRun.NumTalentPoints, 2, "retail AcceptAndCloseSpellScreen did NOT double-grant BonusTalentPoints")

  -- Reverse order: local AcceptAndCloseSpellScreen runs first -> subsequent network E_SPELL_CHOOSE rejected!
  fx.g.SessionMapState.SelectedSpells = { "SpellLaser", "SpellMeteor" }
  local screen2 = {
    Name = "SpellScreen", StartX = 0, StartY = 0, SpacerY = 100, Components = {}, StripRequirements = true,
    Source = { ObjectId = 56, BoughtFromShop = true },
  }
  fx.g.ActiveScreens.SpellScreen = screen2
  fx.g.CreateSpellButtons(screen2)
  fx.g.AcceptAndCloseSpellScreen(screen2, screen2.Components.PurchaseButton1)
  eq(#fx.g.CurrentRun.Hero.Traits, 2, "local AcceptAndCloseSpellScreen granted 1 trait (1 -> 2)")
  eq(fx.g.CurrentRun.NumTalentPoints, 4, "local AcceptAndCloseSpellScreen granted +2 bonus (2 -> 4)")
  c1:drain()
  c1:send("E_SPELL_CHOOSE", Messages.eSpellChoose(env1, { opToken = 601, spellIdx = 1 }), { lane = NetBudget.LANE_EVENT }); c1:flush()
  now = now + NetBudget.SIM_DT; server:step()
  ok(hasErrorReason(c1:drain(), "no_spell_offer"), "network E_SPELL_CHOOSE after local AcceptAndCloseSpellScreen rejected")
  eq(#fx.g.CurrentRun.Hero.Traits, 2, "no duplicate trait after local accept")
  eq(fx.g.CurrentRun.NumTalentPoints, 4, "no duplicate bonus after local accept")

  -- 5c. Astra R6 #3: Retail blocking OpenTalentScreen fires OnScreenClose* DURING nextFn ->
  --     session MUST be closed when OpenTalentScreen returns, rejecting free base node!
  fx.g.CurrentRun.NumTalentPoints = 0
  fx.g.OpenTalentScreen({ ReadOnly = false }, { AddTalentPoints = 1 })
  eq(fx.g.ActiveScreens.TalentScreen, nil, "retail blocking OpenTalentScreen closed TalentScreen before returning")
  eq(game.seatTalentSessions and game.seatTalentSessions[1], nil, "seatTalentSessions[1] cleared by blocking close")
  local postRes, postWhy = game:HandleTalentInvest(1, Messages.eTalentInvest(env1, { opToken = 700, col = 1, row = 1 }))
  eq(postRes, nil, "post-close E_TALENT_INVEST rejected")
  eq(postWhy, "no_talent_points", "post-close reject reason == no_talent_points")
  eq(fx.g.CurrentRun.Hero.SlottedSpell.Talents[1][1].Invested, nil, "no free node minted after blocking close")

  -- Even if OnScreenClose* was NOT called during nextFn, returning with no live ActiveScreens.TalentScreen
  -- MUST immediately close the temporary session!
  local savedOpen = fx.g.OpenTalentScreen
  local unhookedNext = function(args, spellItem)
    fx.g.ActiveScreens.TalentScreen = nil
  end
  game:SeatUseOpenTalentScreen(unhookedNext, { ReadOnly = false }, { AddTalentPoints = 1 })
  eq(game.seatTalentSessions and game.seatTalentSessions[1], nil, "OpenTalentScreen returning without live screen closes session immediately")
  local postRes2, postWhy2 = game:HandleTalentInvest(1, Messages.eTalentInvest(env1, { opToken = 701, col = 1, row = 1 }))
  eq(postRes2, nil, "post-return no-screen E_TALENT_INVEST rejected")
  eq(postWhy2, "no_talent_points", "post-return no-screen reject reason == no_talent_points")
  fx.g.OpenTalentScreen = savedOpen
end)

io.write(("\nW8-B Progression & Shop Suite Summary: %d passed, %d failed\n"):format(passed, failed))
if failed > 0 then os.exit(1) end
