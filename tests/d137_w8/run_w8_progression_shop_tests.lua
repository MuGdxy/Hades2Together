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
  c1:send(Messages.hello("Alice", nil, 2, nil, BinWire.VERSION)); c1:flush()
  server:step(); c1:drain()

  local env1 = Messages.env(1, 1, 1, 0, server.tick, now)

  -- PHASE 1: Room setup runs REAL retail PregenerateSpells (NO pickup, NO SpellScreen yet!).
  retailSpellEnv.PregenerateSpells({ StripRequirements = true })
  eq(#fx.g.SessionMapState.SelectedSpells, 3, "retail PregenerateSpells populated 3 pre-gen spells")

  c1:send(Messages.eSpellChoose(env1, { opToken = 101, spellIdx = 1 }), { lane = NetBudget.LANE_EVENT }); c1:flush()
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
  c1:send(Messages.eSpellChoose(env1, { opToken = 101, spellIdx = 1 }), { lane = NetBudget.LANE_EVENT }); c1:flush()
  now = now + NetBudget.SIM_DT; server:step()
  ok(fx.g.CurrentRun.Hero.SlottedSpell ~= nil and fx.g.CurrentRun.Hero.SlottedSpell.Name == "SpellTimeSlow",
    "post-CreateSpellButtons E_SPELL_CHOOSE granted SpellTimeSlow")
  eq(#fx.g.CurrentRun.Hero.Traits, 1, "granted SpellTimeSlowTrait")
  eq(fx.g.CurrentRun.Hero.Traits[1].Name, "SpellTimeSlowTrait", "trait name == SpellTimeSlowTrait")
  eq(fx.g.CurrentRun.NumTalentPoints, 2, "granted button BonusTalentPoints == 2")

  -- PHASE 3: Second E_SPELL_CHOOSE on same screen MUST be rejected with no_spell_offer!
  c1:drain()
  c1:send(Messages.eSpellChoose(env1, { opToken = 102, spellIdx = 2 }), { lane = NetBudget.LANE_EVENT }); c1:flush()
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
  c1:send(Messages.eSpellChoose(env1, { opToken = 103, spellIdx = 1 }), { lane = NetBudget.LANE_EVENT }); c1:flush()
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
  c1:send(Messages.hello("Alice", nil, 2, nil, BinWire.VERSION)); c1:flush()
  local _, c2 = pipe.connectClient("76561198000810002", SteamTransport, clock)
  c2:send(Messages.hello("Bob", nil, 2, nil, BinWire.VERSION)); c2:flush()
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
  c1:send(Messages.eBoonChoose(env1, { opToken = 1, choiceIdx = 1, reroll = true }), { lane = NetBudget.LANE_EVENT }); c1:flush()
  now = now + NetBudget.SIM_DT; server:step()
  eq(fx.g.CurrentRun.NumRerolls, 1, "1st reroll deducted 1 (2 -> 1)")
  eq(fx.g.CurrentRun.CurrentRoom.SpentRerolls[7001], 1, "1st reroll recorded SpentRerolls[7001] == 1")
  eq(server.ownBoons[1].op, "1/1/2", "1st reroll bumped op to 1/1/2")

  -- 2b. EXACT Astra Major #3 repro: SpentRerolls[7001]=1, NumRerolls=1, actual cost=2 -> MUST REJECT!
  c1:drain()
  c1:send(Messages.eBoonChoose(env1, { opToken = 2, choiceIdx = 1, reroll = true }), { lane = NetBudget.LANE_EVENT }); c1:flush()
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
  c1:send(Messages.eBoonChoose(env1, { opToken = 2, choiceIdx = 1, reroll = true }), { lane = NetBudget.LANE_EVENT }); c1:flush()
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
  c1:send(Messages.hello("Alice", nil, 2, nil, BinWire.VERSION)); c1:flush()
  server:step(); c1:drain()

  local env1 = Messages.env(1, 1, 1, 0, server.tick, now)

  -- 3a. EXACT Astra Major #4 repro: ReadOnly TalentScreen, NumTalentPoints=0, no reward -> REJECTED!
  fx.g.ActiveScreens.TalentScreen = { Name = "TalentScreen", ReadOnly = true }
  c1:send(Messages.eTalentInvest(env1, { opToken = 1, col = 1, row = 1 }), { lane = NetBudget.LANE_EVENT }); c1:flush()
  now = now + NetBudget.SIM_DT; server:step()
  ok(hasErrorReason(c1:drain(), "talent_screen_readonly"), "ReadOnly TalentScreen rejected with talent_screen_readonly")
  eq(fx.g.CurrentRun.Hero.SlottedSpell.Talents[1][1].Invested, nil, "ReadOnly screen did NOT set Invested=true")
  eq(fx.g.CurrentRun.NumTalentPoints, 0, "NumTalentPoints remains 0")

  -- ReadOnly screen ALSO blocks payGold and extra NumTalentPoints!
  fx.g.CurrentRun.NumTalentPoints = 1
  c1:send(Messages.eTalentInvest(env1, { opToken = 2, col = 1, row = 1, payGold = true }), { lane = NetBudget.LANE_EVENT }); c1:flush()
  now = now + NetBudget.SIM_DT; server:step()
  ok(hasErrorReason(c1:drain(), "talent_screen_readonly"), "ReadOnly screen rejected payGold")
  eq(fx.g.GameState.Resources.Money, 100, "ReadOnly screen spent 0 Money")
  c1:send(Messages.eTalentInvest(env1, { opToken = 3, col = 1, row = 1 }), { lane = NetBudget.LANE_EVENT }); c1:flush()
  now = now + NetBudget.SIM_DT; server:step()
  ok(hasErrorReason(c1:drain(), "talent_screen_readonly"), "ReadOnly screen rejected even with NumTalentPoints==1")
  eq(fx.g.CurrentRun.NumTalentPoints, 1, "ReadOnly screen preserved NumTalentPoints == 1")
  fx.g.CurrentRun.NumTalentPoints = 0

  -- 3b. No screen / no session, NumTalentPoints=0, hero has talent tree -> REJECTED!
  fx.g.ActiveScreens.TalentScreen = nil
  c1:send(Messages.eTalentInvest(env1, { opToken = 4, col = 1, row = 1 }), { lane = NetBudget.LANE_EVENT }); c1:flush()
  now = now + NetBudget.SIM_DT; server:step()
  ok(hasErrorReason(c1:drain(), "no_talent_points"), "no-session at NumTalentPoints==0 rejected with no_talent_points")
  eq(fx.g.CurrentRun.Hero.SlottedSpell.Talents[1][1].Invested, nil, "no-session did NOT invest")

  -- 3c. Closed session (OpenTalentOffer -> CloseTalentOffer) at NumTalentPoints=0 -> REJECTED!
  assert(game:OpenTalentOffer(1, 1))
  game:CloseTalentOffer(1)
  c1:send(Messages.eTalentInvest(env1, { opToken = 5, col = 1, row = 1 }), { lane = NetBudget.LANE_EVENT }); c1:flush()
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
  c1:send(Messages.eTalentInvest(env1, { opToken = 6, col = 1, row = 1 }), { lane = NetBudget.LANE_EVENT }); c1:flush()
  now = now + NetBudget.SIM_DT; server:step()
  eq(fx.g.CurrentRun.Hero.SlottedSpell.Talents[1][1].Invested, true, "non-ReadOnly TalentScreen 1st pick succeeded")
  eq(fx.g.CurrentRun.NumTalentPoints, 0, "NumTalentPoints stays 0")

  c1:drain()
  c1:send(Messages.eTalentInvest(env1, { opToken = 7, col = 2, row = 1 }), { lane = NetBudget.LANE_EVENT }); c1:flush()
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
  c1:send(Messages.hello("Alice", nil, 2, nil, BinWire.VERSION)); c1:flush()
  server:step(); c1:drain()

  local env1 = Messages.env(1, 1, 1, 0, server.tick, now)

  -- 4a. EXACT Astra Major #5 repro: sell_all(Money) on buy tab (with and without slotIdx=1) MUST BE REJECTED!
  c1:send(Messages.eHubClaim(env1, {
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
  c1:send(Messages.eHubClaim(env1, {
    opToken = 2,
    payload = { kind = "market_trade", mode = "sell_all", itemKey = "Money", slotIdx = 1 },
  }), { lane = NetBudget.LANE_EVENT })
  c1:send(Messages.eHubClaim(env1, {
    opToken = 3,
    payload = { kind = "market_trade", mode = "sell_one", itemKey = "Money", slotIdx = 1 },
  }), { lane = NetBudget.LANE_EVENT }); c1:flush()
  now = now + NetBudget.SIM_DT; server:step()
  ok(hasErrorReason(c1:drain(), "market_item_not_found"), "sell_all/sell_one with slotIdx=1 on buy tab rejected")
  eq(fx.g.GameState.Resources.Money, 100, "Money still 100")
  eq(fx.g.GameState.Resources.GiftPoints, 0, "GiftPoints still 0")
  eq(fx.g.CurrentRun.MarketItems[1][1].SoldOut, nil, "buy-tab item SoldOut still nil")

  -- 4b. Buying from FlipSides=true sell tab (by name or slotIdx=1) MUST BE REJECTED!
  c1:send(Messages.eHubClaim(env1, {
    opToken = 4,
    payload = { kind = "market_trade", mode = "buy", itemKey = "Bones" },
  }), { lane = NetBudget.LANE_EVENT })
  c1:send(Messages.eHubClaim(env1, {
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
  c1:send(Messages.eHubClaim(env1, {
    opToken = 6,
    payload = { kind = "market_trade", mode = "buy", itemKey = "PlantFMoly" },
  }), { lane = NetBudget.LANE_EVENT }); c1:flush()
  now = now + NetBudget.SIM_DT; server:step()
  eq(fx.g.GameState.Resources.Money, 95, "buy(PlantFMoly) spent 5 Money on Buy tab (100 -> 95)")
  eq(fx.g.GameState.Resources.PlantFMoly, 4, "buy(PlantFMoly) granted +1 PlantFMoly (3 -> 4)")
  eq(fx.g.GameState.Resources.Bones, 0, "buy(PlantFMoly) did NOT touch Sell tab Bones")

  -- Valid buy(GiftPoints, slotIdx=1) on Buy tab succeeds!
  c1:send(Messages.eHubClaim(env1, {
    opToken = 7,
    payload = { kind = "market_trade", mode = "buy", itemKey = "GiftPoints", slotIdx = 1 },
  }), { lane = NetBudget.LANE_EVENT }); c1:flush()
  now = now + NetBudget.SIM_DT; server:step()
  eq(fx.g.GameState.Resources.Money, 85, "buy(GiftPoints) spent 10 Money (95 -> 85)")
  eq(fx.g.GameState.Resources.GiftPoints, 2, "buy(GiftPoints) granted +2 GiftPoints")

  -- Valid sell_all(PlantFMoly, slotIdx=1) on Sell tab succeeds and sells all 4 PlantFMoly -> 20 Bones!
  c1:send(Messages.eHubClaim(env1, {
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
  c1:send(Messages.hello("Alice", nil, 2, nil, BinWire.VERSION)); c1:flush()
  local _, c2 = pipe.connectClient("76561198000900002", SteamTransport, clock)
  c2:send(Messages.hello("Bob", nil, 2, nil, BinWire.VERSION)); c2:flush()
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

  c2:send(Messages.eSpellChoose(env2, { opToken = 500, spellIdx = 1 }), { lane = NetBudget.LANE_EVENT }); c2:flush()
  now = now + NetBudget.SIM_DT; server:step()
  ok(hasErrorReason(c2:drain(), "no_spell_offer"), "seat 2 E_SPELL_CHOOSE against seat 1 screen rejected with no_spell_offer")
  eq(hero2.SlottedSpell, nil, "seat 2 SlottedSpell remains nil")
  eq(#hero2.Traits, 0, "seat 2 gained 0 traits")
  eq(screen1._h2tSpellOfferConsumed, nil, "seat 1 screen remains unconsumed")

  -- Also verify unhooked ActiveScreens.SpellScreen (without CreateSpellButtons hook) still belongs to seat 1!
  game.seatSpellOffers = {}
  screen1._h2tSpellOfferSeat = nil
  c2:send(Messages.eSpellChoose(env2, { opToken = 501, spellIdx = 1 }), { lane = NetBudget.LANE_EVENT }); c2:flush()
  now = now + NetBudget.SIM_DT; server:step()
  ok(hasErrorReason(c2:drain(), "no_spell_offer"), "seat 2 rejected against unhooked host SpellScreen")
  eq(hero2.SlottedSpell, nil, "seat 2 SlottedSpell still nil")
  eq(screen1._h2tSpellOfferConsumed, nil, "unhooked host screen still unconsumed")

  -- 5b. Astra R6 #1: Seat 1 claims via network E_SPELL_CHOOSE -> screen closes cleanly,
  --     AND subsequent retail AcceptAndCloseSpellScreen does NOT double-grant!
  c1:send(Messages.eSpellChoose(env1, { opToken = 600, spellIdx = 1 }), { lane = NetBudget.LANE_EVENT }); c1:flush()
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
  c1:send(Messages.eSpellChoose(env1, { opToken = 601, spellIdx = 1 }), { lane = NetBudget.LANE_EVENT }); c1:flush()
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

-- ============================================================================
-- Test 6: Astra R7 #1, #3 & Broader #3 — Retail OpenSpellScreen Coroutine Close
--         & HasDuoTalent Parity, Blocking TalentScreen Seat Isolation, and
--         Strict missing_add_trait_to_hero Failure (No appendFallbackTrait)
-- ============================================================================
runTest("6. Astra R7 #1/#3/Broader#3: network Selene close releases retail flags, blocks HandleScreenInput reopen & sets HasDuoTalent; blocking TalentScreen isolates Seat 2; missing AddTraitToHero fails atomically", function()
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
    TalentNode1 = { Name = "TalentNode1", IsDuoBoon = true },
  }
  fx.g.UIData = { SpellMenuId = "SpellMenu" }
  fx.g.Color = { Transparent = { 0, 0, 0, 0 } }
  fx.g.ScreenCenterNativeOffsetX = 0
  fx.g.ScreenCenterNativeOffsetY = 0
  fx.g.ScreenData = {
    SpellScreen = { Name = "SpellScreen", Components = {}, StripRequirements = true, StartX = 0, StartY = 0, SpacerY = 100 },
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
  }
  fx.g.SpellTalentData = {
    InitialBonuses = {
      [1] = { Animation = "MoonPhase1", Text = "Bonus1", BonusPoints = 2 },
      [2] = { Animation = "MoonPhase2", Text = "Bonus2", BonusPoints = 1 },
      [3] = { Animation = "MoonPhase3", Text = "Bonus3", BonusPoints = 0 },
    },
    ServeDuoGameRequirements = {
      { PathTrue = { "GameState", "TextLinesRecord", "SeleneGrantsOlympianDuos01" } },
    },
  }
  fx.g.CurrentRun.Hero.ImmuneToForceFlags = {}

  local nextCompId = 7000
  local serveDuoEligible = true
  local retailCalls = {
    setVulnerable = 0,
    removeImmuneToForce = 0,
    showCombatUI = 0,
    unfreeze = 0,
    altAspectHide = 0,
    inputLoopEntered = 0,
    closeStarted = 0,
    closeFinished = 0,
    notified = {},
  }

  -- Load REAL retail SpellScreenLogic.lua & CombatLogic.lua flag functions directly into fx.g!
  fx.g.SetInvulnerable = function() end
  fx.g.SetVulnerable = function() end
  fx.g.SetThingProperty = function() end
  fx.g.HeroHasTrait = function() return false end
  fx.g.HasResourceCost = function() return false end
  fx.g.InvalidateCheckpoint = function() end
  fx.g.HideCombatUI = function() end
  fx.g.LootPickupPresentation = function() end
  fx.g.RecordConsumableItem = function() end
  fx.g.SetAlpha = function() end
  fx.g.AltAspectRatioFramesShow = function() end
  fx.g.AltAspectRatioFramesHide = function() retailCalls.altAspectHide = retailCalls.altAspectHide + 1 end
  fx.g.SetConfigOption = function() end
  fx.g.OpenSpellScreenPresentation = function() end
  fx.g.CreateScreenFromData = function(sc) sc.Components.TitleText = { Id = 10 } end
  fx.g.ModifyTextBox = function() end
  fx.g.GetProcessedTraitData = function(args) return deepCopy(fx.g.TraitData[args.TraitName] or { Name = args.TraitName }) end
  fx.g.SetTraitTextData = function() end
  fx.g.GetTraitTooltip = function(td) return td.Name end
  fx.g.GetTraitFrame = function() return "Frame" end
  fx.g.HasActiveQuestForName = function() return false end
  fx.g.CreateScreenComponent = function(tbl)
    nextCompId = nextCompId + 1
    local c = shallowCopy(tbl or {})
    c.Id = nextCompId
    return c
  end
  fx.g.CreateTextBox = function() end
  fx.g.CreateTextBoxWithFormat = function() end
  fx.g.SetInteractProperty = function() end
  fx.g.SetAnimation = function() end
  fx.g.AttachLua = function() end
  fx.g.TeleportCursor = function() end
  fx.g.CreateAnimation = function() end
  fx.g.AddInputBlock = function() end
  fx.g.RemoveInputBlock = function() end
  fx.g.SelectSpellPresentation = function() end
  fx.g.CloseSpellScreenPresentation = function() end
  fx.g.CloseScreen = function() end
  fx.g.GetAllIds = function() return { 1 } end
  fx.g.UpdateTalentPointInvestedCache = function() end
  fx.g.UnfreezePlayerUnit = function(flag)
    if flag == "SpellScreen" then retailCalls.unfreeze = retailCalls.unfreeze + 1 end
  end
  fx.g.ShowCombatUI = function(flag)
    if flag == "SpellScreen" then retailCalls.showCombatUI = retailCalls.showCombatUI + 1 end
  end
  fx.g.notifyExistingWaiters = function(id)
    retailCalls.notified[tostring(id)] = (retailCalls.notified[tostring(id)] or 0) + 1
  end
  fx.g.IsGameStateEligible = function(_, reqs)
    if reqs == fx.g.SpellTalentData.ServeDuoGameRequirements then
      return serveDuoEligible
    end
    return true
  end
  fx.g.OnScreenOpened = function(sc)
    fx.g.ActiveScreens[sc.Name] = sc
  end
  fx.g.OnScreenCloseStarted = function(sc)
    retailCalls.closeStarted = retailCalls.closeStarted + 1
    if type(sc) == "table" then sc.Closing = true; sc.KeepOpen = false end
  end
  fx.g.OnScreenCloseFinished = function(sc)
    retailCalls.closeFinished = retailCalls.closeFinished + 1
    if type(sc) == "table" and sc.Name then fx.g.ActiveScreens[sc.Name] = nil end
  end
  fx.g.HandleScreenInput = function(sc)
    if type(sc) == "table" and sc.Name == "SpellScreen" then
      retailCalls.inputLoopEntered = retailCalls.inputLoopEntered + 1
    end
    coroutine.yield("input_loop")
  end
  fx.g.CreateTalentTree = function()
    return {
      [1] = { [1] = { Name = "TalentNode1", Rarity = "Common", GoldCost = 20 } },
      [2] = { [1] = { Name = "TalentNode2", Rarity = "Rare", LinkFrom = { 1 } } },
    }
  end
  fx.g.wait = function() coroutine.yield("wait") end

  local retailEnv = setmetatable(fx.g, { __index = _G })
  loadRetailFunction("CombatLogic.lua", "SetPlayerInvulnerable", retailEnv)
  loadRetailFunction("CombatLogic.lua", "SetPlayerVulnerable", retailEnv)
  loadRetailFunction("CombatLogic.lua", "AddPlayerImmuneToForce", retailEnv)
  loadRetailFunction("CombatLogic.lua", "RemovePlayerImmuneToForce", retailEnv)
  loadRetailFunction("SpellScreenLogic.lua", "GetEligibleSpells", retailEnv)
  loadRetailFunction("SpellScreenLogic.lua", "CreateSpellButtons", retailEnv)
  loadRetailFunction("SpellScreenLogic.lua", "OpenSpellScreen", retailEnv)
  loadRetailFunction("SpellScreenLogic.lua", "AcceptAndCloseSpellScreen", retailEnv)

  local origSetVuln = fx.g.SetPlayerVulnerable
  fx.g.SetPlayerVulnerable = function(flag)
    if flag == "SpellScreen" then retailCalls.setVulnerable = retailCalls.setVulnerable + 1 end
    return origSetVuln(flag)
  end
  local origRemForce = fx.g.RemovePlayerImmuneToForce
  fx.g.RemovePlayerImmuneToForce = function(flag)
    if flag == "SpellScreen" then retailCalls.removeImmuneToForce = retailCalls.removeImmuneToForce + 1 end
    return origRemForce(flag)
  end

  fx.g.OpenTalentScreen = function(args, spellItem)
    local live = { Name = "TalentScreen", ReadOnly = args and args.ReadOnly == true, Source = spellItem }
    if spellItem and spellItem.SkipOpenHooks then
      -- Exact r7_talent.lua shape: ActiveScreens.TalentScreen exists WITHOUT OnScreenOpened/HandleScreenInput!
      fx.g.ActiveScreens.TalentScreen = live
      coroutine.yield(live)
    else
      fx.g.OnScreenOpened(live)
      fx.g.HandleScreenInput(live)
    end
    fx.g.OnScreenCloseStarted(live)
    fx.g.OnScreenCloseFinished(live)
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
  local _, c1 = pipe.connectClient("76561198000950001", SteamTransport, clock)
  c1:send(Messages.hello("Alice", nil, 2, nil, BinWire.VERSION)); c1:flush()
  local _, c2 = pipe.connectClient("76561198000950002", SteamTransport, clock)
  c2:send(Messages.hello("Bob", nil, 2, nil, BinWire.VERSION)); c2:flush()
  server:step(); c1:drain(); c2:drain()

  local hero2 = { ObjectId = 1000002, Name = "_GuestHero2", Health = 100, MaxHealth = 100, Traits = {}, TraitDictionary = {} }
  fx.registerGuestHero(game, 2, hero2, 110, 200)
  local env1 = Messages.env(1, 1, 1, 0, server.tick, now)
  local env2 = Messages.env(2, 1, 1, 0, server.tick, now)

  -- 6a. Real retail OpenSpellScreen coroutine suspended at wait(0.5):
  --     network E_SPELL_CHOOSE releases all retail flags, sets HasDuoTalent=true,
  --     and prevents resumed OpenSpellScreen from re-opening KeepOpen or entering HandleScreenInput!
  fx.g.SessionMapState.SelectedSpells = { "SpellTimeSlow", "SpellLaser", "SpellMeteor" }
  fx.g.SessionMapState.DuoTalentEligibleSpell = { SpellTimeSlow = true, SpellLaser = true }
  serveDuoEligible = true
  local spellCo = coroutine.create(function()
    fx.g.OpenSpellScreen({ Name = "SpellDrop", ObjectId = 55, StripRequirements = true }, {})
  end)
  local okCo1, yieldTag = coroutine.resume(spellCo)
  eq(okCo1, true, "OpenSpellScreen coroutine started cleanly: " .. tostring(yieldTag))
  eq(yieldTag, "wait", "OpenSpellScreen suspended at retail 0.5s wait")
  local screen1 = fx.g.ActiveScreens.SpellScreen
  ok(screen1 ~= nil, "live SpellScreen active during wait")
  eq(fx.g.CurrentRun.Hero.UntargetableFlags.SpellScreen, true, "retail set UntargetableFlags.SpellScreen=true")
  eq(fx.g.CurrentRun.Hero.InvulnerableFlags.SpellScreen, true, "retail set InvulnerableFlags.SpellScreen=true")
  eq(fx.g.CurrentRun.Hero.ImmuneToForceFlags.SpellScreen, true, "retail set ImmuneToForceFlags.SpellScreen=true")

  c1:send(Messages.eSpellChoose(env1, { opToken = 800, spellIdx = 1 }), { lane = NetBudget.LANE_EVENT }); c1:flush()
  now = now + NetBudget.SIM_DT; server:step()
  eq(fx.g.CurrentRun.Hero.SlottedSpell.Name, "SpellTimeSlow", "network E_SPELL_CHOOSE granted SpellTimeSlow")
  eq(fx.g.CurrentRun.Hero.SlottedSpell.HasDuoTalent, true, "network E_SPELL_CHOOSE initialized HasDuoTalent == true")
  eq(fx.g.CurrentRun.Hero.UntargetableFlags.SpellScreen, nil, "UntargetableFlags.SpellScreen cleared")
  eq(fx.g.CurrentRun.Hero.InvulnerableFlags.SpellScreen, nil, "InvulnerableFlags.SpellScreen cleared")
  eq(fx.g.CurrentRun.Hero.ImmuneToForceFlags.SpellScreen, nil, "ImmuneToForceFlags.SpellScreen cleared")
  eq(retailCalls.setVulnerable, 1, "SetPlayerVulnerable('SpellScreen') called once")
  eq(retailCalls.removeImmuneToForce, 1, "RemovePlayerImmuneToForce('SpellScreen') called once")
  eq(retailCalls.showCombatUI, 1, "ShowCombatUI('SpellScreen') called once")
  eq(retailCalls.unfreeze, 1, "UnfreezePlayerUnit('SpellScreen') called once")
  eq(fx.g.ActiveScreens.SpellScreen, nil, "ActiveScreens.SpellScreen detached")
  eq(screen1.KeepOpen, false, "screen1.KeepOpen == false before coroutine resume")

  -- Resume OpenSpellScreen past wait(0.5) -> SpellScreenLogic.lua:117-118 sets KeepOpen=true and calls HandleScreenInput!
  local okCo2, coErr2 = coroutine.resume(spellCo)
  eq(okCo2, true, "OpenSpellScreen resumed and exited cleanly: " .. tostring(coErr2))
  eq(coroutine.status(spellCo), "dead", "OpenSpellScreen coroutine exited instead of blocking in HandleScreenInput")
  eq(retailCalls.inputLoopEntered, 0, "hooked HandleScreenInput NEVER entered input loop on consumed SpellScreen")
  eq(screen1.KeepOpen, false, "screen1.KeepOpen reset to false after resume")
  eq(fx.g.CurrentRun.Hero.UntargetableFlags.SpellScreen, nil, "UntargetableFlags.SpellScreen stays nil after resume")
  eq(retailCalls.setVulnerable, 1, "releaseSpellScreenState is idempotent (no duplicate SetPlayerVulnerable)")

  -- Also verify HasDuoTalent == false when ServeDuoGameRequirements fails, and nil when spell is not duo-eligible!
  serveDuoEligible = false
  assert(game:OpenSpellOffer(1, {
    { SpellName = "SpellLaser", TraitName = "SpellLaserTrait" },
    { SpellName = "SpellMeteor", TraitName = "SpellMeteorTrait" },
  }))
  c1:send(Messages.eSpellChoose(env1, { opToken = 801, spellIdx = 1 }), { lane = NetBudget.LANE_EVENT }); c1:flush()
  now = now + NetBudget.SIM_DT; server:step()
  eq(fx.g.CurrentRun.Hero.SlottedSpell.Name, "SpellLaser", "SpellLaser granted")
  eq(fx.g.CurrentRun.Hero.SlottedSpell.HasDuoTalent, false, "HasDuoTalent == false when ServeDuoGameRequirements unmet")

  serveDuoEligible = true
  assert(game:OpenSpellOffer(1, { { SpellName = "SpellMeteor", TraitName = "SpellMeteorTrait" } }))
  c1:send(Messages.eSpellChoose(env1, { opToken = 802, spellIdx = 1 }), { lane = NetBudget.LANE_EVENT }); c1:flush()
  now = now + NetBudget.SIM_DT; server:step()
  eq(fx.g.CurrentRun.Hero.SlottedSpell.Name, "SpellMeteor", "SpellMeteor granted")
  eq(fx.g.CurrentRun.Hero.SlottedSpell.HasDuoTalent, nil, "HasDuoTalent == nil when spell not in DuoTalentEligibleSpell")

  -- 6b. Astra R7 #3: Seat 2 MUST NOT spend Seat 1's Path of Stars reward while Seat 1 is inside blocking OpenTalentScreen!
  hero2.SlottedSpell = {
    Name = "SpellLaser",
    Talents = { [1] = { [1] = { Name = "TalentNode1", Rarity = "Common" } } },
  }
  fx.g.CurrentRun.NumTalentPoints = 0

  -- Case 1: Real hooked OnScreenOpened + HandleScreenInput stamps ownership immediately before waiting!
  local talCo1 = coroutine.create(function()
    fx.g.OpenTalentScreen({ ReadOnly = false }, { AddTalentPoints = 1 })
  end)
  local okT1, tTag1 = coroutine.resume(talCo1)
  eq(okT1, true, "blocking OpenTalentScreen (hooked) started cleanly")
  eq(tTag1, "input_loop", "blocking OpenTalentScreen suspended in HandleScreenInput")
  local liveT1 = fx.g.ActiveScreens.TalentScreen
  ok(liveT1 ~= nil, "live TalentScreen active while blocked")
  eq(liveT1._h2tTalentSessionSeat, 1, "OnScreenOpened/HandleScreenInput stamped _h2tTalentSessionSeat == 1 before wait")
  eq(game.seatTalentSessions[1].source, liveT1, "in-flight talent session bound to live TalentScreen before wait")

  c2:drain()
  c2:send(Messages.eTalentInvest(env2, { opToken = 810, col = 1, row = 1 }), { lane = NetBudget.LANE_EVENT }); c2:flush()
  now = now + NetBudget.SIM_DT; server:step()
  ok(hasErrorReason(c2:drain(), "no_talent_points"), "Seat 2 rejected during Seat 1 hooked blocking OpenTalentScreen")
  eq(hero2.SlottedSpell.Talents[1][1].Invested, nil, "Seat 2 did NOT invest during Seat 1 blocking TalentScreen")
  eq(liveT1._h2tBaseConsumed, nil, "Seat 1 TalentScreen base choice untouched by Seat 2")
  assert(coroutine.resume(talCo1))
  eq(coroutine.status(talCo1), "dead", "blocking OpenTalentScreen (hooked) closed cleanly")

  -- Case 2: Unhooked inner open (exact r7_talent.lua shape, no OnScreenOpened/HandleScreenInput)!
  local talCo2 = coroutine.create(function()
    fx.g.OpenTalentScreen({ ReadOnly = false }, { AddTalentPoints = 1, SkipOpenHooks = true })
  end)
  local okT2, liveT2 = coroutine.resume(talCo2)
  ok(okT2 and liveT2 ~= nil and game.seatTalentSessions[1] ~= nil, "blocking OpenTalentScreen (unhooked inner) suspended")
  eq(liveT2._h2tTalentSessionSeat, nil, "unstamped live TalentScreen in unhooked inner mock")

  c2:drain()
  c2:send(Messages.eTalentInvest(env2, { opToken = 811, col = 1, row = 1 }), { lane = NetBudget.LANE_EVENT }); c2:flush()
  now = now + NetBudget.SIM_DT; server:step()
  ok(hasErrorReason(c2:drain(), "no_talent_points"), "Seat 2 rejected against unstamped in-flight Seat 1 TalentScreen")
  eq(hero2.SlottedSpell.Talents[1][1].Invested, nil, "Seat 2 did NOT invest against unstamped in-flight TalentScreen")
  eq(liveT2._h2tBaseConsumed, nil, "unstamped Seat 1 TalentScreen base choice untouched by Seat 2")

  -- Seat 1 itself CAN still invest its 1 base choice while inside its own blocking OpenTalentScreen!
  c1:send(Messages.eTalentInvest(env1, { opToken = 812, col = 1, row = 1 }), { lane = NetBudget.LANE_EVENT }); c1:flush()
  now = now + NetBudget.SIM_DT; server:step()
  eq(fx.g.CurrentRun.Hero.SlottedSpell.Talents[1][1].Invested, true, "Seat 1 invested its own base choice while inside blocking OpenTalentScreen")
  eq(liveT2._h2tTalentSessionSeat, 1, "resolveTalentSession stamped _h2tTalentSessionSeat == 1 for owner")
  eq(liveT2._h2tBaseConsumed, true, "Seat 1 consumed its own base choice")
  assert(coroutine.resume(talCo2))
  eq(game.seatTalentSessions[1], nil, "blocking OpenTalentScreen closed session on return")

  -- 6c. Astra R7 Broader #3: Missing AddTraitToHero MUST fail explicitly with missing_add_trait_to_hero
  --     and perform ZERO partial state mutation (no appendFallbackTrait)!
  local savedAddTrait = fx.g.AddTraitToHero
  fx.g.AddTraitToHero = nil

  local prevSlotted = fx.g.CurrentRun.Hero.SlottedSpell
  local prevTraitCount = #fx.g.CurrentRun.Hero.Traits
  fx.g.CurrentRun.NumTalentPoints = 0
  local spellOffer = assert(game:OpenSpellOffer(1, {
    { SpellName = "SpellTimeSlow", TraitName = "SpellTimeSlowTrait", BonusTalentPoints = 2 },
  }))
  local spRes, spWhy = game:HandleSpellChoose(1, Messages.eSpellChoose(env1, { opToken = 820, spellIdx = 1 }))
  eq(spRes, nil, "HandleSpellChoose without AddTraitToHero returns nil")
  eq(spWhy, "missing_add_trait_to_hero", "HandleSpellChoose returns missing_add_trait_to_hero")
  eq(fx.g.CurrentRun.Hero.SlottedSpell, prevSlotted, "failed HandleSpellChoose did NOT mutate SlottedSpell")
  eq(#fx.g.CurrentRun.Hero.Traits, prevTraitCount, "failed HandleSpellChoose added 0 traits")
  eq(fx.g.CurrentRun.NumTalentPoints, 0, "failed HandleSpellChoose did NOT grant BonusTalentPoints")
  eq(spellOffer.consumed, false, "failed HandleSpellChoose did NOT consume spell offer")
  eq(game.seatSpellOffers[1], spellOffer, "failed HandleSpellChoose preserved seatSpellOffers[1]")

  -- Talent invest without AddTraitToHero: base pick, extra NumTalentPoints, and payGold ALL fail atomically!
  local prevInvestedPts = fx.g.CurrentRun.InvestedTalentPoints
  fx.g.CurrentRun.Hero.SlottedSpell.ObtainedDuoTalent = nil
  local talSess = assert(game:OpenTalentOffer(1, 1))
  local tBaseRes, tBaseWhy = game:HandleTalentInvest(1, Messages.eTalentInvest(env1, { opToken = 821, col = 2, row = 1 }))
  eq(tBaseRes, nil, "HandleTalentInvest (base) without AddTraitToHero returns nil")
  eq(tBaseWhy, "missing_add_trait_to_hero", "HandleTalentInvest (base) returns missing_add_trait_to_hero")
  eq(fx.g.CurrentRun.Hero.SlottedSpell.Talents[2][1].Invested, nil, "failed talent invest did NOT set Invested=true")
  eq(talSess.baseAvailable, true, "failed talent invest preserved baseAvailable == true")
  eq(talSess.consumed, false, "failed talent invest preserved consumed == false")
  eq(fx.g.CurrentRun.InvestedTalentPoints, prevInvestedPts, "failed talent invest preserved InvestedTalentPoints")
  eq(#fx.g.CurrentRun.Hero.Traits, prevTraitCount, "failed talent invest added 0 traits")

  fx.g.CurrentRun.NumTalentPoints = 1
  local tPtRes, tPtWhy = game:HandleTalentInvest(1, Messages.eTalentInvest(env1, { opToken = 822, col = 2, row = 1 }))
  eq(tPtRes, nil, "HandleTalentInvest (NumTalentPoints) without AddTraitToHero returns nil")
  eq(tPtWhy, "missing_add_trait_to_hero", "HandleTalentInvest (NumTalentPoints) returns missing_add_trait_to_hero")
  eq(fx.g.CurrentRun.NumTalentPoints, 1, "failed talent invest preserved NumTalentPoints == 1")
  eq(fx.g.CurrentRun.Hero.SlottedSpell.Talents[2][1].Invested, nil, "node still uninvested")

  fx.g.GameState.Resources.Money = 100
  local tGoldRes, tGoldWhy = game:HandleTalentInvest(1, Messages.eTalentInvest(env1, { opToken = 823, col = 2, row = 1, payGold = true }))
  eq(tGoldRes, nil, "HandleTalentInvest (payGold) without AddTraitToHero returns nil")
  eq(tGoldWhy, "missing_add_trait_to_hero", "HandleTalentInvest (payGold) returns missing_add_trait_to_hero")
  eq(fx.g.GameState.Resources.Money, 100, "failed payGold talent invest spent 0 Money")
  eq(fx.g.CurrentRun.Hero.SlottedSpell.Talents[2][1].Invested, nil, "node still uninvested after payGold failure")

  -- Level-up of an ALREADY-owned trait via HeroHasTrait/GetHeroTrait/IncreaseTraitLevel succeeds without AddTraitToHero!
  local leveled = 0
  local existingTrait = { Name = "TalentNode2", StackNum = 1 }
  fx.g.HeroHasTrait = function(n) return n == "TalentNode2" end
  fx.g.GetHeroTrait = function(n) return n == "TalentNode2" and existingTrait or nil end
  fx.g.IncreaseTraitLevel = function(tr) leveled = leveled + 1; tr.StackNum = (tr.StackNum or 1) + 1 end
  local tLvlRes, tLvlWhy = game:HandleTalentInvest(1, Messages.eTalentInvest(env1, { opToken = 824, col = 2, row = 1 }))
  ok(tLvlRes ~= nil, "level-up existing talent trait succeeded via IncreaseTraitLevel: " .. tostring(tLvlWhy))
  eq(leveled, 1, "IncreaseTraitLevel invoked once")
  eq(existingTrait.StackNum, 2, "existing talent trait leveled up to StackNum == 2")
  eq(fx.g.CurrentRun.Hero.SlottedSpell.Talents[2][1].Invested, true, "leveled-up node marked Invested=true")

  fx.g.AddTraitToHero = savedAddTrait
end)

-- ============================================================================
-- Test 7: Astra R8 Closure — Non-Yielding Retail CloseScreen, Ready Room Exit
--         Unlock & Path of Stars Double-Payout Prevention Across Network + UI
-- ============================================================================
runTest("7. Astra R8 #1/#2/#3: non-yielding Selene close with retail waitUnmodified/CloseScreen, ready room exit unlock, and Path of Stars single-payout across network + retail OnTalentPressed/TryCloseTalentTree", function()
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
  }
  fx.g.TraitData = {
    SpellTimeSlowTrait = { Name = "SpellTimeSlowTrait", Icon = "IconTimeSlow" },
    SpellLaserTrait = { Name = "SpellLaserTrait", Icon = "IconLaser" },
    TalentNode1 = { Name = "TalentNode1" },
    TalentNode2 = { Name = "TalentNode2" },
    TalentNode3 = { Name = "TalentNode3" },
  }
  fx.g.Color = { Transparent = { 0, 0, 0, 0 } }
  fx.g.ScreenCenterNativeOffsetX = 0
  fx.g.ScreenCenterNativeOffsetY = 0
  fx.g.UIData = { SpellMenuId = "SpellMenu", TalentMenuId = "TalentMenu" }
  fx.g.ScreenData = {
    SpellScreen = { Name = "SpellScreen", BlockExitsReady = true, StartX = 0, StartY = 0, SpacerY = 100, Components = {}, ComponentData = {} },
    UpgradeChoice = {
      PurchaseButton = { Name = "ButtonSpell" }, Highlight = {}, Icon = {},
      IconOffsetX = 0, IconOffsetY = 0, TitleText = {}, DescriptionText = {},
      TooltipOffsetX = 0, LineHeight = 20, StatLineLeft = {}, StatLineRight = {},
      QuestIconOffsetX = 0, QuestIconOffsetY = 0, ButtonOffsetX = 0, Frame = {},
      BonusIconOffsetX = 0, BonusIconOffsetY = 0, SpellDuoIconOffsetX = 0, SpellDuoIconOffsetY = 0,
    },
  }
  fx.g.SpellTalentData = {
    InitialBonuses = {
      [1] = { Animation = "MoonPhase1", Text = "Bonus1", BonusPoints = 0 },
      [2] = { Animation = "MoonPhase2", Text = "Bonus2", BonusPoints = 0 },
      [3] = { Animation = "MoonPhase3", Text = "Bonus3", BonusPoints = 0 },
    },
    ServeDuoGameRequirements = {},
  }
  fx.g.CurrentRun.Hero.ImmuneToForceFlags = {}

  local nextCompId = 9000
  local destroyedIdBatches = {}
  local unlockDispatchedViaThread = 0
  local unlockCalls = 0
  local roomHasRequiredObj = false

  fx.g.SetInvulnerable = function() end
  fx.g.SetVulnerable = function() end
  fx.g.SetThingProperty = function() end
  fx.g.HeroHasTrait = function() return false end
  fx.g.HasResourceCost = function() return false end
  fx.g.InvalidateCheckpoint = function() end
  fx.g.HideCombatUI = function() end
  fx.g.LootPickupPresentation = function() end
  fx.g.RecordConsumableItem = function() end
  fx.g.SetAlpha = function() end
  fx.g.AltAspectRatioFramesShow = function() end
  fx.g.AltAspectRatioFramesHide = function() end
  fx.g.SetConfigOption = function() end
  fx.g.OpenSpellScreenPresentation = function() end
  fx.g.CreateScreenFromData = function(sc) sc.Components.TitleText = { Id = 10 } end
  fx.g.ModifyTextBox = function() end
  fx.g.HideTopMenuScreenTooltips = function() end
  fx.g.ClearUseTarget = function() end
  fx.g.GetProcessedTraitData = function(args) return deepCopy(fx.g.TraitData[args.TraitName] or { Name = args.TraitName }) end
  fx.g.SetTraitTextData = function() end
  fx.g.GetTraitTooltip = function(td) return td.Name end
  fx.g.GetTraitFrame = function() return "Frame" end
  fx.g.HasActiveQuestForName = function() return false end
  fx.g.CreateScreenComponent = function(tbl)
    nextCompId = nextCompId + 1
    local c = shallowCopy(tbl or {})
    c.Id = nextCompId
    return c
  end
  fx.g.CreateTextBox = function() end
  fx.g.CreateTextBoxWithFormat = function() end
  fx.g.SetInteractProperty = function() end
  fx.g.SetAnimation = function() end
  fx.g.AttachLua = function() end
  fx.g.TeleportCursor = function() end
  fx.g.CreateAnimation = function() end
  fx.g.AddInputBlock = function() end
  fx.g.RemoveInputBlock = function() end
  fx.g.SelectSpellPresentation = function() end
  fx.g.CloseSpellScreenPresentation = function() end
  fx.g.GetAllIds = function() return { 901, 902 } end
  fx.g.UpdateTalentPointInvestedCache = function() end
  fx.g.UnfreezePlayerUnit = function() end
  fx.g.ShowCombatUI = function() end
  fx.g.UpdateTalentContextualAction = function() end
  fx.g.RecreateTalentTree = function() end
  fx.g.UpdateAdditionalTalentPointButton = function() end
  fx.g.TalentScreenCloseFinishedPresentation = function() end
  fx.g.ConcatTableValues = function(dst, src)
    if type(src) == "table" then
      for _, v in ipairs(src) do dst[#dst + 1] = v end
    end
  end
  fx.g.Destroy = function(args)
    if type(args) == "table" and type(args.Ids) == "table" then
      destroyedIdBatches[#destroyedIdBatches + 1] = args.Ids
    end
  end
  fx.g.HasRoomRequiredObject = function() return roomHasRequiredObj end
  fx.g.DebugPrint = function() end
  fx.g.CurrentRun.CurrentRoom.ActiveEncounters = {}
  fx.g.CurrentRun.CurrentRoom.ExitsUnlocked = false
  fx.g.UnlockRoomExits = function(run, room)
    unlockCalls = unlockCalls + 1
    room.ExitsUnlocked = true
  end
  fx.g.thread = function(fn, ...)
    if fn == fx.g.UnlockRoomExits then
      unlockDispatchedViaThread = unlockDispatchedViaThread + 1
    end
    if type(fn) == "function" then fn(...) end
  end
  fx.g.OnScreenOpened = function(sc) fx.g.ActiveScreens[sc.Name] = sc end
  fx.g.OnScreenCloseStarted = function(sc)
    if type(sc) == "table" then sc.Closing = true; sc.KeepOpen = false end
  end
  fx.g.OnScreenCloseFinished = function(sc)
    if type(sc) == "table" and sc.Name then fx.g.ActiveScreens[sc.Name] = nil end
  end
  fx.g.HandleScreenInput = function() coroutine.yield("input_loop") end
  fx.g.wait = function() coroutine.yield("wait") end
  fx.g.CreateTalentTree = function()
    return {
      [1] = {
        [1] = { Name = "TalentNode1", Rarity = "Common" },
        [2] = { Name = "TalentNode2", Rarity = "Common" },
      },
      [2] = {
        [1] = { Name = "TalentNode3", Rarity = "Rare", LinkFrom = { 1 } },
      },
    }
  end

  local retailEnv = setmetatable(fx.g, { __index = _G })
  loadRetailFunction("Main.lua", "waitUnmodified", retailEnv)
  loadRetailFunction("UILogic.lua", "CloseScreen", retailEnv)
  loadRetailFunction("RoomLogic.lua", "CheckRoomExitsReady", retailEnv)
  loadRetailFunction("CombatLogic.lua", "SetPlayerInvulnerable", retailEnv)
  loadRetailFunction("CombatLogic.lua", "SetPlayerVulnerable", retailEnv)
  loadRetailFunction("CombatLogic.lua", "AddPlayerImmuneToForce", retailEnv)
  loadRetailFunction("CombatLogic.lua", "RemovePlayerImmuneToForce", retailEnv)
  loadRetailFunction("SpellScreenLogic.lua", "GetEligibleSpells", retailEnv)
  loadRetailFunction("SpellScreenLogic.lua", "CreateSpellButtons", retailEnv)
  loadRetailFunction("SpellScreenLogic.lua", "OpenSpellScreen", retailEnv)
  loadRetailFunction("SpellScreenLogic.lua", "AcceptAndCloseSpellScreen", retailEnv)
  loadRetailFunction("TalentScreenLogic.lua", "TryCloseTalentTree", retailEnv)
  loadRetailFunction("TalentScreenLogic.lua", "OnTalentPressed", retailEnv)

  fx.g.OpenTalentScreen = function(args, spellItem)
    local live = {
      Name = "TalentScreen",
      ReadOnly = args and args.ReadOnly == true,
      Source = spellItem,
      Components = { TalentPin = { Id = 1 }, TalentHover = { Id = 2 }, BackgroundImage = { Id = 4 } },
      QueuedTalents = {},
      DefaultTalentScale = 1,
    }
    fx.g.OnScreenOpened(live)
    fx.g.HandleScreenInput(live)
    fx.g.OnScreenCloseStarted(live)
    fx.g.OnScreenCloseFinished(live)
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
  local _, c1 = pipe.connectClient("76561198000970001", SteamTransport, clock)
  c1:send(Messages.hello("Alice", nil, 2, nil, BinWire.VERSION)); c1:flush()
  server:step(); c1:drain()
  local env1 = Messages.env(1, 1, 1, 0, server.tick, now)

  -- 7a. Astra R8 Blocker #1 + Major #2: Real retail waitUnmodified + CloseScreen + CheckRoomExitsReady.
  --     Server:step() runs on the non-yielding authority frame -> MUST NOT throw yield error,
  --     MUST release UntargetableFlags/InvulnerableFlags/ImmuneToForceFlags, destroy component IDs,
  --     detach SpellScreen, and unlock ready room exits via thread(UnlockRoomExits)!
  fx.g.SessionMapState.SelectedSpells = { "SpellTimeSlow", "SpellLaser" }
  local spellCo = coroutine.create(function()
    fx.g.OpenSpellScreen({ Name = "SpellDrop", ObjectId = 55, StripRequirements = true }, {})
  end)
  local okStart, tag = coroutine.resume(spellCo)
  eq(okStart, true, "OpenSpellScreen started cleanly: " .. tostring(tag))
  eq(tag, "wait", "OpenSpellScreen yielded at 0.5s wait")
  eq(fx.g.CheckRoomExitsReady(fx.g.CurrentRun.CurrentRoom), false, "retail CheckRoomExitsReady blocked while SpellScreen is open")

  c1:send(Messages.eSpellChoose(env1, { opToken = 900, spellIdx = 1 }), { lane = NetBudget.LANE_EVENT }); c1:flush()
  now = now + NetBudget.SIM_DT
  local okStep, errStep = pcall(function() server:step() end)
  eq(okStep, true, "non-yielding authority server:step() succeeded with retail CloseScreen installed: " .. tostring(errStep))
  eq(fx.g.CurrentRun.Hero.SlottedSpell.Name, "SpellTimeSlow", "SpellTimeSlow granted")
  eq(fx.g.CurrentRun.Hero.UntargetableFlags.SpellScreen, nil, "UntargetableFlags.SpellScreen cleared")
  eq(fx.g.CurrentRun.Hero.InvulnerableFlags.SpellScreen, nil, "InvulnerableFlags.SpellScreen cleared")
  eq(fx.g.CurrentRun.Hero.ImmuneToForceFlags.SpellScreen, nil, "ImmuneToForceFlags.SpellScreen cleared")
  eq(fx.g.ActiveScreens.SpellScreen, nil, "ActiveScreens.SpellScreen detached")
  ok(#destroyedIdBatches >= 1, "component IDs destroyed synchronously without yielding CloseScreen")
  eq(fx.g.CheckRoomExitsReady(fx.g.CurrentRun.CurrentRoom), true, "retail CheckRoomExitsReady now true")
  eq(fx.g.CurrentRun.CurrentRoom.ExitsUnlocked, true, "ready room exits unlocked after final Selene reward")
  eq(unlockDispatchedViaThread, 1, "UnlockRoomExits dispatched via g.thread")
  eq(unlockCalls, 1, "UnlockRoomExits called once")
  local okRes, errRes = coroutine.resume(spellCo)
  eq(okRes, true, "resumed OpenSpellScreen exited cleanly: " .. tostring(errRes))
  eq(coroutine.status(spellCo), "dead", "OpenSpellScreen coroutine terminated")

  -- When another room-required object remains, exits MUST stay locked!
  fx.g.CurrentRun.CurrentRoom.ExitsUnlocked = false
  roomHasRequiredObj = true
  assert(game:OpenSpellOffer(1, { { SpellName = "SpellLaser", TraitName = "SpellLaserTrait" } }))
  c1:send(Messages.eSpellChoose(env1, { opToken = 901, spellIdx = 1 }), { lane = NetBudget.LANE_EVENT }); c1:flush()
  now = now + NetBudget.SIM_DT; server:step()
  eq(fx.g.CurrentRun.CurrentRoom.ExitsUnlocked, false, "exits stay locked when HasRoomRequiredObject() is true")
  roomHasRequiredObj = false

  -- 7b. Astra R8 Major #3 (Hooked AND Unhooked retail OnTalentPressed/TryCloseTalentTree):
  --     One Path of Stars reward (2 starting nodes [1][1] and [1][2]) MUST NEVER pay twice!
  fx.g.CurrentRun.NumTalentPoints = 0
  fx.g.CurrentRun.InvestedTalentPoints = 0
  fx.g.CurrentRun.CurrentRoom.ExitsUnlocked = false
  local talCo = coroutine.create(function()
    fx.g.OpenTalentScreen({ ReadOnly = false }, { AddTalentPoints = 1 })
  end)
  local okT, tTag = coroutine.resume(talCo)
  eq(okT, true, "OpenTalentScreen started")
  eq(tTag, "input_loop", "OpenTalentScreen suspended in HandleScreenInput")
  local liveT = fx.g.ActiveScreens.TalentScreen
  ok(liveT ~= nil, "live TalentScreen open")

  -- Network spends the 1 base pick on [1][1]
  c1:send(Messages.eTalentInvest(env1, { opToken = 910, col = 1, row = 1 }), { lane = NetBudget.LANE_EVENT }); c1:flush()
  now = now + NetBudget.SIM_DT; server:step()
  local tree = fx.g.CurrentRun.Hero.SlottedSpell.Talents
  eq(tree[1][1].Invested, true, "network base pick invested [1][1]")
  eq(fx.g.CurrentRun.InvestedTalentPoints, 1, "InvestedTalentPoints == 1")
  eq(fx.g.ActiveScreens.TalentScreen, nil, "consumed TalentScreen detached immediately")
  eq(liveT.KeepOpen, false, "consumed TalentScreen KeepOpen == false")
  eq(liveT.AllInvested, true, "consumed TalentScreen sealed AllInvested == true")
  eq(fx.g.CurrentRun.CurrentRoom.ExitsUnlocked, true, "ready room exits unlocked after final Path of Stars pick")

  -- Attempt 1: Hooked retail OnTalentPressed on second starting node [1][2] -> MUST NOT invest!
  local hookPressCo = coroutine.create(fx.g.OnTalentPressed)
  local okHP, errHP = coroutine.resume(hookPressCo, liveT, { Id = 3, Valid = true, TalentColumn = 1, TalentRow = 2 })
  eq(okHP, true, "hooked OnTalentPressed ran cleanly: " .. tostring(errHP))
  eq(tree[1][2].Invested, nil, "hooked OnTalentPressed did NOT invest second starting node")
  eq(fx.g.CurrentRun.InvestedTalentPoints, 1, "InvestedTalentPoints stayed 1 after hooked OnTalentPressed")

  -- Attempt 2: Unhooked raw retail OnTalentPressed/TryCloseTalentTree (exact r8_rewards.lua shape) -> MUST NOT invest!
  local rawPressEnv = setmetatable({}, { __index = fx.g })
  loadRetailFunction("TalentScreenLogic.lua", "TryCloseTalentTree", rawPressEnv)
  loadRetailFunction("TalentScreenLogic.lua", "OnTalentPressed", rawPressEnv)
  local rawPressCo = coroutine.create(rawPressEnv.OnTalentPressed)
  local okRP, errRP = coroutine.resume(rawPressCo, liveT, { Id = 3, Valid = true, TalentColumn = 1, TalentRow = 2 })
  eq(okRP, true, "raw retail OnTalentPressed ran cleanly: " .. tostring(errRP))
  eq(tree[1][2].Invested, nil, "raw retail OnTalentPressed did NOT invest second starting node")
  eq(fx.g.CurrentRun.InvestedTalentPoints, 1, "InvestedTalentPoints stayed 1 after raw retail OnTalentPressed")
  assert(coroutine.resume(talCo))
  eq(game.seatTalentSessions[1], nil, "talent session cleared after coroutine return")

  -- 7c. Reverse direction: local retail OnTalentPressed spends base pick (pausing at wait(0.3));
  --     concurrent network E_TALENT_INVEST MUST be rejected with no_talent_points!
  fx.g.CurrentRun.Hero.SlottedSpell.Talents = fx.g.CreateTalentTree()
  fx.g.CurrentRun.NumTalentPoints = 0
  fx.g.CurrentRun.InvestedTalentPoints = 0
  local talCoRev = coroutine.create(function()
    fx.g.OpenTalentScreen({ ReadOnly = false }, { AddTalentPoints = 1 })
  end)
  assert(coroutine.resume(talCoRev))
  local liveRev = fx.g.ActiveScreens.TalentScreen
  local localPressCo = coroutine.create(fx.g.OnTalentPressed)
  local okLP, lpTag = coroutine.resume(localPressCo, liveRev, { Id = 3, Valid = true, TalentColumn = 1, TalentRow = 1 })
  eq(okLP, true, "local hooked OnTalentPressed succeeded: " .. tostring(lpTag))
  eq(lpTag, "wait", "local TryCloseTalentTree suspended at wait(0.3)")
  eq(fx.g.CurrentRun.Hero.SlottedSpell.Talents[1][1].Invested, true, "local UI invested [1][1]")

  c1:drain()
  c1:send(Messages.eTalentInvest(env1, { opToken = 911, col = 1, row = 2 }), { lane = NetBudget.LANE_EVENT }); c1:flush()
  now = now + NetBudget.SIM_DT; server:step()
  ok(hasErrorReason(c1:drain(), "no_talent_points"), "network E_TALENT_INVEST rejected after local OnTalentPressed spent base pick")
  eq(fx.g.CurrentRun.Hero.SlottedSpell.Talents[1][2].Invested, nil, "second starting node NOT invested after reverse race")
  assert(coroutine.resume(talCoRev))
end)

-- ============================================================================
-- Test 8: Astra R9 Closure — Path of Stars Final-Node Extra-Point Close,
--         Pre-Screen Pickup Wait Single-Payout, & Repeatable AcquireFunctionName
-- ============================================================================
runTest("8. Astra R9 #1/#2/#3: final-node extra-point closes TalentScreen & unlocks exits, pre-screen OpenTalentScreen pickup wait prevents double-payout, and repeatable PotionUsesTalent dispatches AcquireFunctionName", function()
  local fx = makeEnv()
  local Session = fx.env.import("protocol/session.lua")
  local Game = fx.env.import("hack/game.lua")
  local Server = fx.env.import("authority/server.lua")
  local Messages = fx.env.import("protocol/messages.lua")
  local NetBudget = fx.env.import("protocol/net_budget.lua")
  local SteamTransport = fx.env.import("net/steam_transport.lua")
  local BinWire = fx.env.import("protocol/bin_wire.lua")

  fx.g.TraitData = {
    SpellTimeSlowTrait = { Name = "SpellTimeSlowTrait", Icon = "IconTimeSlow" },
    TalentNode1 = { Name = "TalentNode1" },
    TalentNode2 = { Name = "TalentNode2" },
    TalentNode3 = { Name = "TalentNode3" },
    PotionUsesTalent = {
      Name = "PotionUsesTalent",
      AcquireFunctionName = "GrantPotionBonusCharges",
      AcquireFunctionArgs = { BonusCharges = 1 },
    },
  }
  fx.g.UIData = { SpellMenuId = "SpellMenu", TalentMenuId = "TalentMenu" }
  fx.g.ScreenData = {
    TalentScreen = {
      Name = "TalentScreen",
      BlockExitsReady = true,
      DefaultTalentScale = 1,
      Components = {},
      ComponentData = {},
    },
  }
  for _, name in ipairs({
    "TitleText", "SpellIcon", "SpellFrame", "SpellText", "SpellDescription",
    "CloseButton", "TalentPointText", "TalentPin", "TalentHover", "BackgroundImage",
  }) do
    fx.g.ScreenData.TalentScreen.Components[name] = { Id = 1 }
  end
  fx.g.CurrentRun.Hero.ImmuneToForceFlags = {}
  fx.g.CurrentRun.CurrentRoom.ActiveEncounters = {}
  fx.g.CurrentRun.CurrentRoom.ExitsUnlocked = false
  fx.g.GlobalVoiceLines = {}
  fx.g.ScreenAnchors = {}

  local empty = function() end
  for _, fnName in ipairs({
    "SetInvulnerable", "SetVulnerable", "SetThingProperty", "InvalidateCheckpoint",
    "HideCombatUI", "RecordConsumableItem", "SetAlpha", "AltAspectRatioFramesShow",
    "AltAspectRatioFramesHide", "SetConfigOption", "ModifyTextBox", "HideTopMenuScreenTooltips",
    "ClearUseTarget", "SetAnimation", "UnfreezePlayerUnit", "ShowCombatUI",
    "UpdateTalentContextualAction", "RecreateTalentTree", "UpdateAdditionalTalentPointButton",
    "TalentScreenCloseFinishedPresentation", "DebugPrint", "Shake", "StopSound",
    "SetThreadWait", "AdjustFullscreenBloom", "AdjustColorGrading", "DrawScreenRelative",
    "ShakeScreen", "AddTimerBlock", "RemoveTimerBlock", "RemoveScreenEdgeIndicator",
    "LoadVoiceBanks", "CreateTalentTreeIcons", "UpdateTalentButtons", "GetNarrativeDataValue",
    "GetRandomEligibleTextLines", "UseableOn", "UseableOff", "CreateAnimation",
    "AddInputBlock", "RemoveInputBlock", "CreateTextBox", "CreateTextBoxWithFormat",
    "SetInteractProperty", "AttachLua", "TeleportCursor",
  }) do
    fx.g[fnName] = empty
  end
  fx.g.CreateScreenFromData = function(sc)
    sc.Components = sc.Components or {}
    for k, v in pairs(fx.g.ScreenData.TalentScreen.Components) do
      sc.Components[k] = sc.Components[k] or { Id = v.Id }
    end
  end
  fx.g.GetAllIds = function() return { 901, 902 } end
  fx.g.GetTraitFrame = function() return "Frame" end
  fx.g.SpawnObstacle = function() return 55 end
  fx.g.CreateScreenObstacle = function() return 44 end
  fx.g.HasRoomRequiredObject = function() return false end
  fx.g.ConcatTableValues = function(dst, src)
    if type(src) == "table" then
      for _, v in ipairs(src) do dst[#dst + 1] = v end
    end
  end
  fx.g.UnlockRoomExits = function(_, room) room.ExitsUnlocked = true end
  fx.g.OnScreenOpened = function(sc) fx.g.ActiveScreens[sc.Name] = sc end
  fx.g.OnScreenCloseStarted = function(sc)
    if type(sc) == "table" then sc.Closing = true; sc.KeepOpen = false end
  end
  fx.g.OnScreenCloseFinished = function(sc)
    if type(sc) == "table" and sc.Name then fx.g.ActiveScreens[sc.Name] = nil end
  end
  local inputLoopEntries = 0
  fx.g.HandleScreenInput = function()
    inputLoopEntries = inputLoopEntries + 1
    coroutine.yield("input_loop")
  end
  fx.g.wait = function() coroutine.yield("wait") end
  fx.g.HeroHasTrait = function() return false end
  fx.g.GetHeroTrait = function(name) return { Name = name, Icon = "Icon" } end
  fx.g.CreateTalentTree = function()
    return {
      [1] = {
        [1] = { Name = "TalentNode1", Rarity = "Common" },
        [2] = { Name = "TalentNode2", Rarity = "Common" },
      },
      [2] = {
        [1] = { Name = "TalentNode3", Rarity = "Rare", LinkFrom = { 1 } },
      },
    }
  end
  fx.g.CurrentRun.Hero.SlottedSpell = {
    Name = "SpellTimeSlow",
    TraitName = "SpellTimeSlowTrait",
    Talents = fx.g.CreateTalentTree(),
  }

  local retailEnv = setmetatable(fx.g, { __index = _G })
  loadRetailFunction("Main.lua", "waitUnmodified", retailEnv)
  loadRetailFunction("UILogic.lua", "CloseScreen", retailEnv)
  loadRetailFunction("RoomLogic.lua", "CheckRoomExitsReady", retailEnv)
  loadRetailFunction("CombatLogic.lua", "SetPlayerInvulnerable", retailEnv)
  loadRetailFunction("CombatLogic.lua", "SetPlayerVulnerable", retailEnv)
  loadRetailFunction("CombatLogic.lua", "AddPlayerImmuneToForce", retailEnv)
  loadRetailFunction("CombatLogic.lua", "RemovePlayerImmuneToForce", retailEnv)
  loadRetailFunction("SpellLogic.lua", "UpdateTalentPointInvestedCache", retailEnv)
  loadRetailFunction("SpellLogic.lua", "GrantPotionBonusCharges", retailEnv)
  loadRetailFunction("EventPresentation.lua", "LootPickupPresentation", retailEnv)
  loadRetailFunction("RoomPresentation.lua", "BoonInteractPresentation", retailEnv)
  loadRetailFunction("TalentScreenLogic.lua", "OpenTalentScreen", retailEnv)
  loadRetailFunction("TalentScreenLogic.lua", "LeaveTalentTree", retailEnv)
  loadRetailFunction("TalentScreenLogic.lua", "TryCloseTalentTree", retailEnv)
  loadRetailFunction("TalentScreenLogic.lua", "OnTalentPressed", retailEnv)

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
  local _, c1 = pipe.connectClient("76561198000980001", SteamTransport, clock)
  c1:send(Messages.hello("Alice", nil, 2, nil, BinWire.VERSION)); c1:flush()
  server:step(); c1:drain()
  local env1 = Messages.env(1, 1, 1, 0, server.tick, now)

  local function advanceToInputLoop(co)
    for _ = 1, 20 do
      local okStep, tag = coroutine.resume(co)
      assert(okStep, tostring(tag))
      if tag == "input_loop" then return true end
      if coroutine.status(co) == "dead" then return false end
    end
    error("OpenTalentScreen did not reach HandleScreenInput")
  end

  -- 8a. Astra R9 Blocker #1: Investing the final remaining node with extra NumTalentPoints (both 1 and >1)
  --     MUST set AllInvested=true, detach TalentScreen, satisfy CheckRoomExitsReady, and unlock exits!
  for _, startPts in ipairs({ 1, 3 }) do
    fx.g.CurrentRun.Hero.SlottedSpell.Talents = fx.g.CreateTalentTree()
    local tree = fx.g.CurrentRun.Hero.SlottedSpell.Talents
    tree[1][2].Invested = true
    tree[2][1].Invested = true
    fx.g.CurrentRun.NumTalentPoints = startPts
    fx.g.CurrentRun.InvestedTalentPoints = 0
    fx.g.CurrentRun.AllSpellInvestedCache = false
    fx.g.CurrentRun.CurrentRoom.ExitsUnlocked = false

    local talCo = coroutine.create(function()
      fx.g.OpenTalentScreen({ ReadOnly = false }, { Name = "MinorTalentDrop", ObjectId = 55, AddTalentPoints = 1 })
    end)
    assert(advanceToInputLoop(talCo), "OpenTalentScreen reached input loop")
    local liveT = assert(fx.g.ActiveScreens.TalentScreen)
    liveT.AllInvested = false
    liveT.KeepOpen = true
    liveT.BlockExitsReady = true
    eq(fx.g.CheckRoomExitsReady(fx.g.CurrentRun.CurrentRoom), false, "exits blocked while TalentScreen open")

    c1:send(Messages.eTalentInvest(env1, { opToken = 1000 + startPts, col = 1, row = 1 }), { lane = NetBudget.LANE_EVENT }); c1:flush()
    now = now + NetBudget.SIM_DT; server:step()

    fx.g.LeaveTalentTree(liveT, {})
    eq(tree[1][1].Invested, true, "final node invested (startPts=" .. startPts .. ")")
    eq(fx.g.CurrentRun.NumTalentPoints, startPts - 1, "extra NumTalentPoints decremented once")
    eq(fx.g.CurrentRun.AllSpellInvestedCache, true, "retail UpdateTalentPointInvestedCache reports tree complete")
    eq(liveT.AllInvested, true, "liveT.AllInvested set true on final node")
    eq(liveT.KeepOpen, false, "liveT.KeepOpen cleared on final node")
    eq(fx.g.ActiveScreens.TalentScreen, nil, "TalentScreen detached immediately on final node")
    eq(game.seatTalentSessions[1], nil, "seatTalentSessions[1] cleared on final node")
    eq(fx.g.CheckRoomExitsReady(fx.g.CurrentRun.CurrentRoom), true, "retail CheckRoomExitsReady now true")
    eq(fx.g.CurrentRun.CurrentRoom.ExitsUnlocked, true, "room exits unlocked after final node")
    assert(coroutine.resume(talCo))
    eq(coroutine.status(talCo), "dead", "OpenTalentScreen coroutine exited cleanly")
  end

  -- 8b. Astra R9 Major #2: Pre-screen OpenTalentScreen pickup presentation wait (LootPickupPresentation)
  --     MUST reject early network E_TALENT_INVEST so 1-point MinorTalentDrop pays strictly ONCE!
  fx.g.CurrentRun.Hero.SlottedSpell.Talents = fx.g.CreateTalentTree()
  fx.g.CurrentRun.NumTalentPoints = 0
  fx.g.CurrentRun.InvestedTalentPoints = 0
  fx.g.CurrentRun.CurrentRoom.ExitsUnlocked = false
  local talPickupCo = coroutine.create(function()
    fx.g.OpenTalentScreen({}, { Name = "MinorTalentDrop", ObjectId = 55, AddTalentPoints = 1 })
  end)
  local okP, whyP = coroutine.resume(talPickupCo)
  eq(okP, true, "OpenTalentScreen started pickup presentation: " .. tostring(whyP))
  eq(fx.g.ActiveScreens.TalentScreen, nil, "ActiveScreens.TalentScreen is nil during pickup wait")
  eq(coroutine.status(talPickupCo), "suspended", "OpenTalentScreen suspended in pickup presentation")

  c1:drain()
  c1:send(Messages.eTalentInvest(env1, { opToken = 1010, col = 1, row = 1 }), { lane = NetBudget.LANE_EVENT }); c1:flush()
  now = now + NetBudget.SIM_DT; server:step()
  ok(hasErrorReason(c1:drain(), "talent_screen_not_ready"), "pre-screen E_TALENT_INVEST rejected with talent_screen_not_ready")
  local treePickup = fx.g.CurrentRun.Hero.SlottedSpell.Talents
  eq(treePickup[1][1].Invested, nil, "pre-screen E_TALENT_INVEST did NOT invest [1][1]")
  eq(fx.g.CurrentRun.InvestedTalentPoints, 0, "pre-screen E_TALENT_INVEST left InvestedTalentPoints == 0")

  -- Even with extra NumTalentPoints > 0, pre-screen wait still rejects!
  fx.g.CurrentRun.NumTalentPoints = 1
  c1:drain()
  c1:send(Messages.eTalentInvest(env1, { opToken = 1011, col = 1, row = 1 }), { lane = NetBudget.LANE_EVENT }); c1:flush()
  now = now + NetBudget.SIM_DT; server:step()
  ok(hasErrorReason(c1:drain(), "talent_screen_not_ready"), "pre-screen E_TALENT_INVEST rejected even with NumTalentPoints > 0")
  eq(fx.g.CurrentRun.NumTalentPoints, 1, "pre-screen reject preserved NumTalentPoints")
  fx.g.CurrentRun.NumTalentPoints = 0

  -- Resume OpenTalentScreen until HandleScreenInput -> local OnTalentPressed grants strictly 1 pick!
  assert(advanceToInputLoop(talPickupCo), "OpenTalentScreen reached HandleScreenInput after pickup wait")
  local livePickup = assert(fx.g.ActiveScreens.TalentScreen)
  local localPressCo = coroutine.create(fx.g.OnTalentPressed)
  local okLP, whyLP = coroutine.resume(localPressCo, livePickup, { Id = 3, Valid = true, TalentColumn = 1, TalentRow = 2 })
  eq(okLP, true, "local OnTalentPressed succeeded after pickup wait: " .. tostring(whyLP))
  eq(treePickup[1][1].Invested, nil, "first node stayed nil")
  eq(treePickup[1][2].Invested, true, "second node invested by local UI")
  eq(fx.g.CurrentRun.InvestedTalentPoints, 1, "MinorTalentDrop granted strictly 1 selection")
  eq(fx.g.CurrentRun.NumTalentPoints, 0, "NumTalentPoints stayed 0")
  for _ = 1, 10 do
    if coroutine.status(localPressCo) == "dead" then break end
    assert(coroutine.resume(localPressCo))
  end
  eq(coroutine.status(localPressCo), "dead", "local OnTalentPressed coroutine finished cleanly")
  eq(fx.g.ActiveScreens.TalentScreen, nil, "local OnTalentPressed detached TalentScreen on close")
  assert(coroutine.resume(talPickupCo))

  -- Defense-in-depth Guard #2: if an in-flight session is already exhausted before OnScreenOpened,
  -- opening the screen immediately closes/detaches it and skips HandleScreenInput!
  local entriesBeforeGuard2 = inputLoopEntries
  local talGuardCo = coroutine.create(function()
    fx.g.OpenTalentScreen({}, { Name = "MinorTalentDrop", ObjectId = 55, AddTalentPoints = 1 })
  end)
  assert(coroutine.resume(talGuardCo))
  eq(fx.g.ActiveScreens.TalentScreen, nil, "Guard #2 suspended before OnScreenOpened")
  local inFlightSess = assert(game.seatTalentSessions[1])
  inFlightSess.baseAvailable = false
  inFlightSess.consumed = true
  local reachedLoop = advanceToInputLoop(talGuardCo)
  eq(reachedLoop, false, "already-consumed in-flight session skipped HandleScreenInput")
  eq(inputLoopEntries, entriesBeforeGuard2, "HandleScreenInput not entered on already-consumed session")
  eq(fx.g.ActiveScreens.TalentScreen, nil, "already-consumed TalentScreen detached on open")

  -- 8c. Astra R9 Major #3: Repeatable PotionUsesTalent dispatches AcquireFunctionName (GrantPotionBonusCharges)
  --     in BOTH flushQueuedTalents (network close with locally queued node) AND HandleTalentInvest (direct network invest)!
  fx.g.CurrentRun.Hero.SlottedSpell.Talents = fx.g.CreateTalentTree()
  fx.g.CurrentRun.NumTalentPoints = 0
  fx.g.CurrentRun.InvestedTalentPoints = 0
  fx.g.CurrentRun.CurrentRoom.ExitsUnlocked = false
  fx.g.CurrentRun.Hero.SlottedTraits = { Spell = "SpellPotionTrait" }

  local potion = { Name = "PotionUsesTalent", Level = 1 }
  local slotted = { RemainingUses = 2 }
  local savedHeroHas = fx.g.HeroHasTrait
  local savedGetHero = fx.g.GetHeroTrait
  fx.g.HeroHasTrait = function(n) return n == potion.Name end
  fx.g.GetHeroTrait = function(n)
    if n == potion.Name then return potion
    elseif n == "SpellPotionTrait" then return slotted
    else return { Name = n, Icon = "Icon" } end
  end
  fx.g.IncreaseTraitLevel = function(t) t.Level = (t.Level or 1) + 1 end

  -- Path 1: Queued repeatable PotionUsesTalent flushed during network close matches retail TryCloseTalentTree!
  local talChargeCo = coroutine.create(function()
    fx.g.OpenTalentScreen({ ReadOnly = false }, { Name = "MinorTalentDrop", ObjectId = 55, AddTalentPoints = 1 })
  end)
  assert(advanceToInputLoop(talChargeCo), "OpenTalentScreen reached input loop for charge test")
  local liveCharge = assert(fx.g.ActiveScreens.TalentScreen)
  local queueNode = fx.g.CurrentRun.Hero.SlottedSpell.Talents[1][2]
  queueNode.Name = potion.Name
  queueNode.QueuedInvested = true
  liveCharge.QueuedTalents = { queueNode }

  c1:send(Messages.eTalentInvest(env1, { opToken = 1020, col = 1, row = 1 }), { lane = NetBudget.LANE_EVENT }); c1:flush()
  now = now + NetBudget.SIM_DT; server:step()
  eq(potion.Level, 2, "flushed queued PotionUsesTalent leveled 1 -> 2")
  eq(slotted.RemainingUses, 3, "flushed queued PotionUsesTalent dispatched GrantPotionBonusCharges (2 -> 3)")
  local networkUses = slotted.RemainingUses

  -- Compare against raw retail TryCloseTalentTree on identical state!
  potion.Level, slotted.RemainingUses = 1, 2
  queueNode.Invested = nil
  local rawRefScreen = { Name = "TalentScreen", AllInvested = true, Components = liveCharge.Components, QueuedTalents = { queueNode }, ReadOnly = false }
  local rawRefEnv = setmetatable({}, { __index = fx.g })
  loadRetailFunction("TalentScreenLogic.lua", "TryCloseTalentTree", rawRefEnv)
  local rawRefCo = coroutine.create(rawRefEnv.TryCloseTalentTree)
  local okRef, refTag = coroutine.resume(rawRefCo, rawRefScreen, {})
  eq(okRef, true, "raw retail TryCloseTalentTree succeeded: " .. tostring(refTag))
  eq(networkUses, slotted.RemainingUses, "network close RemainingUses matches retail TryCloseTalentTree (3 == 3)")
  assert(coroutine.resume(talChargeCo))

  -- Path 2: Direct network HandleTalentInvest on already-owned repeatable PotionUsesTalent!
  fx.g.CurrentRun.Hero.SlottedSpell.Talents = fx.g.CreateTalentTree()
  fx.g.CurrentRun.Hero.SlottedSpell.Talents[1][1].Name = potion.Name
  potion.Level, slotted.RemainingUses = 1, 2
  fx.g.CurrentRun.NumTalentPoints = 0
  assert(game:OpenTalentOffer(1, 1))
  c1:send(Messages.eTalentInvest(env1, { opToken = 1021, col = 1, row = 1 }), { lane = NetBudget.LANE_EVENT }); c1:flush()
  now = now + NetBudget.SIM_DT; server:step()
  eq(fx.g.CurrentRun.Hero.SlottedSpell.Talents[1][1].Invested, true, "direct network invest marked PotionUsesTalent node invested")
  eq(potion.Level, 2, "direct network invest leveled PotionUsesTalent 1 -> 2")
  eq(slotted.RemainingUses, 3, "direct network invest dispatched GrantPotionBonusCharges (2 -> 3)")

  fx.g.HeroHasTrait = savedHeroHas
  fx.g.GetHeroTrait = savedGetHero
end)

-- ============================================================================
-- Test 9: Astra R10 Closure — Path of Stars payGold Guards & Final-Node Close,
--         Overlapping Seat Pickup Coroutine Ownership, & Live Button Refresh
-- ============================================================================
runTest("9. Astra R10 #1/#2/#3: payGold respects pickup-wait/ReadOnly/seat guards & closes final-node TalentScreen; overlapping pickups bind exact coroutine seat; incomplete-tree pick refreshes live UpdateTalentButtons", function()
  local fx = makeEnv()
  local Session = fx.env.import("protocol/session.lua")
  local Game = fx.env.import("hack/game.lua")
  local Server = fx.env.import("authority/server.lua")
  local SeatContext = fx.env.import("hack/seat_context.lua")
  local Messages = fx.env.import("protocol/messages.lua")
  local NetBudget = fx.env.import("protocol/net_budget.lua")
  local SteamTransport = fx.env.import("net/steam_transport.lua")
  local BinWire = fx.env.import("protocol/bin_wire.lua")

  fx.g.TraitData = {
    SpellTimeSlowTrait = { Name = "SpellTimeSlowTrait", Icon = "IconTimeSlow" },
    TalentNode1 = { Name = "TalentNode1" },
    TalentNode2 = { Name = "TalentNode2" },
    TalentNode3 = { Name = "TalentNode3" },
  }
  fx.g.UIData = { SpellMenuId = "SpellMenu", TalentMenuId = "TalentMenu" }
  fx.g.ScreenData = {
    TalentScreen = {
      Name = "TalentScreen",
      BlockExitsReady = true,
      DefaultTalentScale = 1,
      Components = {},
      ComponentData = {},
    },
  }
  for _, name in ipairs({
    "TitleText", "SpellIcon", "SpellFrame", "SpellText", "SpellDescription",
    "CloseButton", "TalentPointText", "TalentPin", "TalentHover", "BackgroundImage",
  }) do
    fx.g.ScreenData.TalentScreen.Components[name] = { Id = (name == "TalentPointText") and 107 or 1 }
  end
  fx.g.CurrentRun.Hero.ImmuneToForceFlags = {}
  fx.g.CurrentRun.Hero.HeroTraitValuesCache = {}
  fx.g.CurrentRun.CurrentRoom.ActiveEncounters = {}
  fx.g.CurrentRun.CurrentRoom.ExitsUnlocked = false
  fx.g.GlobalVoiceLines = {}
  fx.g.ScreenAnchors = {}

  local empty = function() end
  local lastPointText = nil
  for _, fnName in ipairs({
    "SetInvulnerable", "SetVulnerable", "SetThingProperty", "InvalidateCheckpoint",
    "HideCombatUI", "RecordConsumableItem", "SetAlpha", "AltAspectRatioFramesShow",
    "AltAspectRatioFramesHide", "SetConfigOption", "HideTopMenuScreenTooltips",
    "ClearUseTarget", "SetAnimation", "UnfreezePlayerUnit", "ShowCombatUI",
    "UpdateTalentContextualAction", "TalentScreenCloseFinishedPresentation",
    "DebugPrint", "Shake", "StopSound", "SetThreadWait", "AdjustFullscreenBloom",
    "AdjustColorGrading", "DrawScreenRelative", "ShakeScreen", "AddTimerBlock",
    "RemoveTimerBlock", "RemoveScreenEdgeIndicator", "LoadVoiceBanks",
    "GetNarrativeDataValue", "GetRandomEligibleTextLines", "UseableOn", "UseableOff",
    "CreateAnimation", "AddInputBlock", "RemoveInputBlock", "CreateTextBox",
    "CreateTextBoxWithFormat", "SetInteractProperty", "AttachLua", "TeleportCursor",
    "HighlightTalentButton", "SetColor", "InvalidTalentActionPresentation", "Damage",
  }) do
    fx.g[fnName] = empty
  end
  fx.g.ModifyTextBox = function(args)
    if type(args) == "table" and args.Id == 107 then
      lastPointText = args.Text
    end
  end
  fx.g.CreateScreenFromData = function(sc)
    sc.Components = sc.Components or {}
    local idx = 100
    for k, v in pairs(fx.g.ScreenData.TalentScreen.Components) do
      idx = idx + 1
      local id = (k == "TalentPointText") and 107 or v.Id
      sc.Components[k] = sc.Components[k] or { Id = id }
    end
  end
  fx.g.CreateTalentTreeIcons = function(s)
    local talents = fx.g.CurrentRun.Hero.SlottedSpell.Talents
    for col, column in ipairs(talents) do
      for row, node in pairs(column) do
        s.Components["TalentObject" .. col .. "_" .. row] = {
          Id = 10 * col + row,
          Data = node,
          TalentRow = row,
          TalentColumn = col,
          LinkObjects = {},
        }
      end
    end
  end
  fx.g.CreateScreenComponent = function() return { Id = 88 } end
  fx.g.GetAllIds = function() return { 901, 902 } end
  fx.g.GetTraitFrame = function() return "Frame" end
  fx.g.SpawnObstacle = function() return 55 end
  fx.g.CreateScreenObstacle = function() return 44 end
  fx.g.HasRoomRequiredObject = function() return false end
  fx.g.ConcatTableValues = function(dst, src)
    if type(src) == "table" then
      for _, v in ipairs(src) do dst[#dst + 1] = v end
    end
  end
  fx.g.UnlockRoomExits = function(_, room) room.ExitsUnlocked = true end
  fx.g.OnScreenOpened = function(sc) fx.g.ActiveScreens[sc.Name] = sc end
  fx.g.OnScreenCloseStarted = function(sc)
    if type(sc) == "table" then sc.Closing = true; sc.KeepOpen = false end
  end
  fx.g.OnScreenCloseFinished = function(sc)
    if type(sc) == "table" and sc.Name then fx.g.ActiveScreens[sc.Name] = nil end
  end
  fx.g.HandleScreenInput = function() coroutine.yield("input_loop") end
  fx.g.wait = function() coroutine.yield("wait") end
  fx.g.HeroHasTrait = function() return false end
  fx.g.GetHeroTrait = function(name) return { Name = name, Icon = "Icon" } end
  fx.g.CreateTalentTree = function()
    return {
      [1] = {
        [1] = { Name = "TalentNode1", Rarity = "Common" },
        [2] = { Name = "TalentNode2", Rarity = "Common" },
      },
      [2] = {
        [1] = { Name = "TalentNode3", Rarity = "Rare", LinkFrom = { 1 } },
      },
    }
  end
  fx.g.CurrentRun.Hero.SlottedSpell = {
    Name = "SpellTimeSlow",
    TraitName = "SpellTimeSlowTrait",
    Talents = fx.g.CreateTalentTree(),
  }

  local retailEnv = setmetatable(fx.g, { __index = _G })
  loadRetailFunction("Main.lua", "waitUnmodified", retailEnv)
  loadRetailFunction("Main.lua", "resume", retailEnv)
  loadRetailFunction("UILogic.lua", "CloseScreen", retailEnv)
  loadRetailFunction("RoomLogic.lua", "CheckRoomExitsReady", retailEnv)
  loadRetailFunction("CombatLogic.lua", "SetPlayerInvulnerable", retailEnv)
  loadRetailFunction("CombatLogic.lua", "SetPlayerVulnerable", retailEnv)
  loadRetailFunction("CombatLogic.lua", "AddPlayerImmuneToForce", retailEnv)
  loadRetailFunction("CombatLogic.lua", "RemovePlayerImmuneToForce", retailEnv)
  loadRetailFunction("SpellLogic.lua", "UpdateTalentPointInvestedCache", retailEnv)
  loadRetailFunction("EventPresentation.lua", "LootPickupPresentation", retailEnv)
  loadRetailFunction("RoomPresentation.lua", "BoonInteractPresentation", retailEnv)
  loadRetailFunction("TalentScreenLogic.lua", "OpenTalentScreen", retailEnv)
  loadRetailFunction("TalentScreenLogic.lua", "UpdateTalentButtons", retailEnv)
  loadRetailFunction("TalentScreenLogic.lua", "UpdateAdditionalTalentPointButton", retailEnv)
  loadRetailFunction("TalentScreenLogic.lua", "RecreateTalentTree", retailEnv)
  loadRetailFunction("TalentScreenLogic.lua", "LeaveTalentTree", retailEnv)
  loadRetailFunction("TalentScreenLogic.lua", "TryCloseTalentTree", retailEnv)
  loadRetailFunction("TalentScreenLogic.lua", "OnTalentPressed", retailEnv)

  local session = Session.new("serve", 4)
  local game = Game.new(session)
  game.map = "F_Combat01"
  game.roomLoad = {
    room = fx.g.CurrentRun.CurrentRoom, name = "F_Combat01", generation = 1,
    mapState = fx.g.SessionMapState, run = fx.g.CurrentRun, encounters = {}, encounterSerial = 0, id = 1,
  }
  game:InstallHooks()
  assert(SeatContext.install(game:SeatContext(), fx.g))

  local now = 10.0
  local clock = function() return now end
  local pipe = makeSteamPipe()
  local server = assert(Server.liveSteam(pipe.serverApi, 0, game, clock))
  local _, c1 = pipe.connectClient("76561198000990001", SteamTransport, clock)
  c1:send(Messages.hello("Alice", nil, 2, nil, BinWire.VERSION)); c1:flush()
  local _, c2 = pipe.connectClient("76561198000990002", SteamTransport, clock)
  c2:send(Messages.hello("Bob", nil, 2, nil, BinWire.VERSION)); c2:flush()
  server:step(); c1:drain(); c2:drain()

  local hero2 = deepCopy(fx.g.CurrentRun.Hero)
  hero2.ObjectId = 1000002
  hero2.Name = "_GuestHero2"
  hero2.HeroTraitValuesCache = {}
  fx.registerGuestHero(game, 2, hero2, 110, 200)
  game:RefreshSeatContext()

  local env1 = Messages.env(1, 1, 1, 0, server.tick, now)
  local env2 = Messages.env(2, 1, 1, 0, server.tick, now)

  local function stepCo(co)
    return SeatContext.onResume(game:SeatContext(), fx.g, function(th) return coroutine.resume(th) end, false, co, {}, nil)
  end
  local function advanceCoToInputLoop(co)
    for _ = 1, 20 do
      local okStep, tag = stepCo(co)
      assert(okStep, tostring(tag))
      if tag == "input_loop" then return true end
      if coroutine.status(co) == "dead" then return false end
    end
    error("OpenTalentScreen did not reach HandleScreenInput")
  end

  -- 9a. Astra R10 Blocker #1: payGold MUST respect pre-screen pickup wait AND cross-seat ownership,
  --     AND close TalentScreen + unlock room exits when buying the final remaining node!
  fx.g.CurrentRun.Hero.SlottedSpell.Talents = fx.g.CreateTalentTree()
  fx.g.CurrentRun.NumTalentPoints = 0
  fx.g.CurrentRun.InvestedTalentPoints = 0
  fx.g.GameState.Resources.Money = 100
  local waitCo = coroutine.create(function()
    fx.g.OpenTalentScreen({}, { Name = "MinorTalentDrop", ObjectId = 55, AddTalentPoints = 1 })
  end)
  assert(stepCo(waitCo))
  eq(fx.g.ActiveScreens.TalentScreen, nil, "ActiveScreens.TalentScreen nil during pickup wait")
  c1:drain()
  c1:send(Messages.eTalentInvest(env1, { opToken = 1101, col = 1, row = 1, payGold = true }), { lane = NetBudget.LANE_EVENT }); c1:flush()
  now = now + NetBudget.SIM_DT; server:step()
  ok(hasErrorReason(c1:drain(), "talent_screen_not_ready"), "payGold during pickup wait rejected with talent_screen_not_ready")
  eq(fx.g.CurrentRun.Hero.SlottedSpell.Talents[1][1].Invested, nil, "payGold during pickup wait did NOT invest node")
  eq(fx.g.GameState.Resources.Money, 100, "payGold during pickup wait spent 0 Money")

  -- Finish pickup wait so Seat 1's TalentScreen opens; Seat 2 MUST NOT payGold against Seat 1's screen!
  assert(advanceCoToInputLoop(waitCo), "waitCo reached HandleScreenInput")
  local seat1OpenScreen = assert(fx.g.ActiveScreens.TalentScreen)
  eq(seat1OpenScreen._h2tTalentSessionSeat, 1, "seat1OpenScreen owned by Seat 1")
  c2:drain()
  c2:send(Messages.eTalentInvest(env2, { opToken = 1102, col = 1, row = 1, payGold = true }), { lane = NetBudget.LANE_EVENT }); c2:flush()
  now = now + NetBudget.SIM_DT; server:step()
  ok(hasErrorReason(c2:drain(), "no_talent_points"), "Seat 2 payGold rejected against Seat 1 TalentScreen")
  eq(hero2.SlottedSpell.Talents[1][1].Invested, nil, "Seat 2 did NOT invest via payGold on Seat 1 screen")
  eq(fx.g.GameState.Resources.Money, 100, "Seat 2 rejected payGold spent 0 Money")
  eq(fx.g.ActiveScreens.TalentScreen, seat1OpenScreen, "Seat 1 TalentScreen remained open")
  -- Close Seat 1's open screen before final-node loop
  fx.g.OnScreenCloseStarted(seat1OpenScreen)
  fx.g.OnScreenCloseFinished(seat1OpenScreen)
  assert(stepCo(waitCo))
  eq(coroutine.status(waitCo), "dead", "waitCo exited cleanly")

  -- Final-node payGold for startPts in { 0, 1, 3 } MUST close TalentScreen, set AllInvested=true & unlock exits!
  for idx, startPts in ipairs({ 0, 1, 3 }) do
    fx.g.CurrentRun.Hero.SlottedSpell.Talents = fx.g.CreateTalentTree()
    local tree = fx.g.CurrentRun.Hero.SlottedSpell.Talents
    tree[1][2].Invested = true
    tree[2][1].Invested = true
    fx.g.CurrentRun.NumTalentPoints = startPts
    fx.g.CurrentRun.InvestedTalentPoints = 0
    fx.g.CurrentRun.AllSpellInvestedCache = false
    fx.g.CurrentRun.CurrentRoom.ExitsUnlocked = false
    fx.g.GameState.Resources.Money = 100

    local goldCo = coroutine.create(function()
      fx.g.OpenTalentScreen({ ReadOnly = false }, { Name = "MinorTalentDrop", ObjectId = 55, AddTalentPoints = 1 })
    end)
    assert(advanceCoToInputLoop(goldCo), "goldCo reached HandleScreenInput")
    local liveT = assert(fx.g.ActiveScreens.TalentScreen)
    eq(liveT.AllInvested, false, "liveT.AllInvested starts false with 1 remaining node")
    eq(fx.g.CheckRoomExitsReady(fx.g.CurrentRun.CurrentRoom), false, "exits blocked while TalentScreen open")

    c1:send(Messages.eTalentInvest(env1, { opToken = 1110 + idx, col = 1, row = 1, payGold = true }), { lane = NetBudget.LANE_EVENT }); c1:flush()
    now = now + NetBudget.SIM_DT; server:step()

    fx.g.LeaveTalentTree(liveT, {})
    eq(tree[1][1].Invested, true, "payGold invested final node (startPts=" .. startPts .. ")")
    eq(fx.g.GameState.Resources.Money, 50, "payGold deducted 50 Money")
    eq(fx.g.CurrentRun.NumTalentPoints, startPts, "payGold preserved NumTalentPoints")
    eq(fx.g.CurrentRun.AllSpellInvestedCache, true, "retail UpdateTalentPointInvestedCache reports tree complete")
    eq(liveT.AllInvested, true, "payGold final node set liveT.AllInvested == true")
    eq(liveT.KeepOpen, false, "payGold final node cleared liveT.KeepOpen")
    eq(fx.g.ActiveScreens.TalentScreen, nil, "payGold final node detached TalentScreen")
    eq(game.seatTalentSessions[1], nil, "payGold final node cleared seatTalentSessions[1]")
    eq(fx.g.CheckRoomExitsReady(fx.g.CurrentRun.CurrentRoom), true, "retail CheckRoomExitsReady now true")
    eq(fx.g.CurrentRun.CurrentRoom.ExitsUnlocked, true, "room exits unlocked after payGold final node")
    assert(stepCo(goldCo))
    eq(coroutine.status(goldCo), "dead", "goldCo exited cleanly")
  end

  -- 9b. Astra R10 Major #2: Overlapping retail pickups on Seat 1 and Seat 2 MUST bind the visible
  --     TalentScreen to the exact coroutine/seat that opened it, without cross-claiming or cross-closing!
  fx.g.CurrentRun.Hero.SlottedSpell.Talents = fx.g.CreateTalentTree()
  hero2.SlottedSpell.Talents = fx.g.CreateTalentTree()
  fx.g.CurrentRun.NumTalentPoints = 0
  fx.g.GameState.Resources.Money = 100
  local function openFor(seat, id)
    return coroutine.create(function()
      game:InSeatContext(seat, function()
        eq(game:SeatOfHero(fx.g.CurrentRun.Hero), seat, "InSeatContext active hero matches seat " .. seat)
        fx.g.OpenTalentScreen({}, { Name = "MinorTalentDrop", ObjectId = id, AddTalentPoints = 1 })
      end)
    end)
  end
  local co1, co2 = openFor(1, 55), openFor(2, 56)
  assert(stepCo(co1))
  assert(stepCo(co2))
  ok(game.seatTalentSessions[1] ~= nil and game.seatTalentSessions[2] ~= nil, "both seats have active in-flight sessions")

  -- Seat 2 finishes pickup presentation first while Seat 1 is still waiting!
  assert(advanceCoToInputLoop(co2), "Seat 2 reached HandleScreenInput first")
  local scr2 = assert(fx.g.ActiveScreens.TalentScreen)
  eq(scr2.Source.ObjectId, 56, "visible screen is Seat 2's pickup (ObjectId 56)")
  eq(scr2._h2tTalentSessionSeat, 2, "visible screen stamped to Seat 2 (exact opening coroutine)")

  -- Seat 1 (still in pickup wait) MUST NOT claim or close Seat 2's screen via points OR payGold!
  c1:drain()
  c1:send(Messages.eTalentInvest(env1, { opToken = 1120, col = 1, row = 1 }), { lane = NetBudget.LANE_EVENT })
  c1:send(Messages.eTalentInvest(env1, { opToken = 1121, col = 1, row = 1, payGold = true }), { lane = NetBudget.LANE_EVENT }); c1:flush()
  now = now + NetBudget.SIM_DT; server:step()
  ok(hasErrorReason(c1:drain(), "talent_screen_not_ready"), "Seat 1 rejected with talent_screen_not_ready while waiting for own screen")
  eq(scr2._h2tTalentSessionConsumed, nil, "Seat 2 screen NOT consumed by Seat 1")
  eq(fx.g.ActiveScreens.TalentScreen, scr2, "Seat 2 screen still active")
  eq(game:SeatHero(1).SlottedSpell.Talents[1][1].Invested, nil, "Seat 1 did NOT get node during pickup wait")
  eq(game:SeatHero(2).SlottedSpell.Talents[1][1].Invested, nil, "Seat 2 untouched by Seat 1")
  eq(fx.g.GameState.Resources.Money, 100, "Seat 1 rejected payGold spent 0 Money")

  -- Seat 2 invests its own node -> closes Seat 2's screen WITHOUT killing Seat 1's still-in-flight session!
  c2:send(Messages.eTalentInvest(env2, { opToken = 1122, col = 1, row = 1 }), { lane = NetBudget.LANE_EVENT }); c2:flush()
  now = now + NetBudget.SIM_DT; server:step()
  eq(game:SeatHero(2).SlottedSpell.Talents[1][1].Invested, true, "Seat 2 invested its own node")
  eq(fx.g.ActiveScreens.TalentScreen, nil, "Seat 2 screen closed and detached")
  eq(game.seatTalentSessions[2], nil, "Seat 2 session cleared")
  ok(game.seatTalentSessions[1] ~= nil and game.seatTalentSessions[1].openedInCall == true,
    "closing Seat 2 screen preserved Seat 1's still-in-flight session")
  assert(stepCo(co2))
  eq(coroutine.status(co2), "dead", "Seat 2 coroutine exited cleanly")

  -- Now Seat 1 finishes pickup presentation -> opens Seat 1's screen and invests cleanly!
  assert(advanceCoToInputLoop(co1), "Seat 1 reached HandleScreenInput")
  local scr1 = assert(fx.g.ActiveScreens.TalentScreen)
  eq(scr1.Source.ObjectId, 55, "visible screen is Seat 1's pickup (ObjectId 55)")
  eq(scr1._h2tTalentSessionSeat, 1, "visible screen stamped to Seat 1")
  c1:send(Messages.eTalentInvest(env1, { opToken = 1123, col = 1, row = 1 }), { lane = NetBudget.LANE_EVENT }); c1:flush()
  now = now + NetBudget.SIM_DT; server:step()
  eq(game:SeatHero(1).SlottedSpell.Talents[1][1].Invested, true, "Seat 1 invested its own node after own screen opened")
  eq(fx.g.ActiveScreens.TalentScreen, nil, "Seat 1 screen closed cleanly")
  assert(stepCo(co1))
  eq(coroutine.status(co1), "dead", "Seat 1 coroutine exited cleanly")

  -- 9c. Astra R10 Major #3: Incomplete-tree network investment (both point-funded AND payGold) MUST
  --     refresh live TalentScreen buttons via retail UpdateTalentButtons so dependent retail OnTalentPressed succeeds!
  for _, useGold in ipairs({ false, true }) do
    local tree = fx.g.CreateTalentTree()
    tree[1][2].Invested = true
    fx.g.CurrentRun.Hero.SlottedSpell.Talents = tree
    fx.g.CurrentRun.NumTalentPoints = useGold and 0 or 1
    fx.g.CurrentRun.InvestedTalentPoints = 0
    fx.g.CurrentRun.CurrentRoom.ExitsUnlocked = false
    fx.g.GameState.Resources.Money = 100
    lastPointText = nil

    local btnCo = coroutine.create(function()
      fx.g.OpenTalentScreen({}, { Name = "MinorTalentDrop", ObjectId = 55, AddTalentPoints = 1 })
    end)
    assert(advanceCoToInputLoop(btnCo), "btnCo reached HandleScreenInput")
    local screen = assert(fx.g.ActiveScreens.TalentScreen)
    local child = screen.Components.TalentObject2_1
    eq(child.Valid, nil, "child button starts invalid before prerequisite (useGold=" .. tostring(useGold) .. ")")
    eq(screen.Components.TalentObject1_1.Valid, true, "root button starts valid")

    -- Network buys prerequisite [1][1], leaving [2][1] remaining -> screen stays open AND refreshes buttons!
    c1:send(Messages.eTalentInvest(env1, {
      opToken = useGold and 1131 or 1130,
      col = 1,
      row = 1,
      payGold = useGold,
    }), { lane = NetBudget.LANE_EVENT }); c1:flush()
    now = now + NetBudget.SIM_DT; server:step()

    eq(tree[1][1].Invested, true, "network prerequisite [1][1] invested")
    eq(fx.g.ActiveScreens.TalentScreen, screen, "incomplete-tree pick kept TalentScreen open")
    eq(child.Valid, true, "incomplete-tree pick immediately unlocked dependent child button.Valid == true")
    if not useGold then
      eq(lastPointText, 1, "UpdateAdditionalTalentPointButton refreshed TalentPointText to remaining 1")
    end

    -- Local retail OnTalentPressed on newly unlocked child + LeaveTalentTree finishes and closes screen!
    local pressed = coroutine.create(fx.g.OnTalentPressed)
    local okPress, pressTag = coroutine.resume(pressed, screen, child)
    eq(okPress, true, "local OnTalentPressed on unlocked child succeeded: " .. tostring(pressTag))
    fx.g.LeaveTalentTree(screen, {})
    eq(tree[2][1].Invested, true, "local retail click invested unlocked child [2][1]")
    eq(fx.g.ActiveScreens.TalentScreen, nil, "TalentScreen closed after local retail click finished tree")
    eq(fx.g.CurrentRun.CurrentRoom.ExitsUnlocked, true, "room exits unlocked after finishing tree")
    assert(stepCo(btnCo))
    eq(coroutine.status(btnCo), "dead", "btnCo exited cleanly")
  end
end)

-- ============================================================================
-- Test 10: Astra R11 Closure — Per-Seat TalentScreen Registry & Foreground
--          Restore, Strictly Once-Only Close Lifecycle & ReadOnly Isolation
-- ============================================================================
runTest("10. Astra R11 #1/#2/#3: per-seat TalentScreen registry & foreground restore, strictly once-only close preserving newer screen, and ReadOnly inspection isolation", function()
  local fx = makeEnv()
  local Session = fx.env.import("protocol/session.lua")
  local Game = fx.env.import("hack/game.lua")
  local Server = fx.env.import("authority/server.lua")
  local SeatContext = fx.env.import("hack/seat_context.lua")
  local Messages = fx.env.import("protocol/messages.lua")
  local NetBudget = fx.env.import("protocol/net_budget.lua")
  local SteamTransport = fx.env.import("net/steam_transport.lua")
  local BinWire = fx.env.import("protocol/bin_wire.lua")

  fx.g.TraitData = {
    SpellTimeSlowTrait = { Name = "SpellTimeSlowTrait", Icon = "IconTimeSlow" },
    TalentNode1 = { Name = "TalentNode1" },
    TalentNode2 = { Name = "TalentNode2" },
    TalentNode3 = { Name = "TalentNode3" },
  }
  fx.g.UIData = { SpellMenuId = "SpellMenu", TalentMenuId = "TalentMenu" }
  fx.g.ScreenData = {
    TalentScreen = {
      Name = "TalentScreen",
      BlockExitsReady = true,
      DefaultTalentScale = 1,
      Components = {},
      ComponentData = {},
    },
  }
  for _, name in ipairs({
    "TitleText", "SpellIcon", "SpellFrame", "SpellText", "SpellDescription",
    "CloseButton", "TalentPointText", "TalentPin", "TalentHover", "BackgroundImage",
  }) do
    fx.g.ScreenData.TalentScreen.Components[name] = { Id = (name == "TalentPointText") and 107 or 1 }
  end
  fx.g.CurrentRun.Hero.ImmuneToForceFlags = {}
  fx.g.CurrentRun.Hero.HeroTraitValuesCache = {}
  fx.g.CurrentRun.CurrentRoom.ActiveEncounters = {}
  fx.g.CurrentRun.CurrentRoom.ExitsUnlocked = false
  fx.g.GlobalVoiceLines = {}
  fx.g.ScreenAnchors = {}
  fx.g.GameState.ScreensViewed = {}
  fx.g.CurrentRun.ScreenViewRecord = {}
  fx.g.ActiveScreenOrder = {}
  fx.g.GamepadNavigationDefaults = {}
  fx.g.CombatUI = {}
  fx.g.NotifyResultsTable = {}
  fx.g._events = {}
  fx.g.IsInputAllowed = function() return true end
  fx.g.GetComponentById = function() return nil end
  fx.g.GetComponentByHotkey = function() return nil end

  local empty = function() end
  for _, fnName in ipairs({
    "SetInvulnerable", "SetVulnerable", "SetThingProperty", "InvalidateCheckpoint",
    "HideCombatUI", "RecordConsumableItem", "SetAlpha", "AltAspectRatioFramesShow",
    "AltAspectRatioFramesHide", "SetConfigOption", "ModifyTextBox", "HideTopMenuScreenTooltips",
    "ClearUseTarget", "SetAnimation", "UnfreezePlayerUnit", "ShowCombatUI",
    "UpdateTalentContextualAction", "TalentScreenCloseFinishedPresentation",
    "DebugPrint", "Shake", "StopSound", "SetThreadWait", "AdjustFullscreenBloom",
    "AdjustColorGrading", "DrawScreenRelative", "ShakeScreen", "AddTimerBlock",
    "RemoveTimerBlock", "RemoveScreenEdgeIndicator", "LoadVoiceBanks",
    "GetNarrativeDataValue", "GetRandomEligibleTextLines", "UseableOn", "UseableOff",
    "CreateAnimation", "AddInputBlock", "RemoveInputBlock", "CreateTextBox",
    "CreateTextBoxWithFormat", "SetInteractProperty", "AttachLua", "TeleportCursor",
    "HighlightTalentButton", "SetColor", "InvalidTalentActionPresentation", "Damage",
    "GenericScreenOpenStartPresentation", "CheckQuestStatus", "FreezePlayerUnit",
    "EnableGamepadCursor", "ZeroMouseTether", "UnzeroMouseTether", "HideAllUseButtons",
    "ShowAllUseButtons", "DisableGamepadCursor", "GenericScreenClosePresentation",
    "StartHideAfterDelayThread", "GenericScreenCloseFinishedPresentation",
    "SetGamepadNavigation", "NotifyOnInteractOrControlPressed", "ShowTraitTrayScreen",
  }) do
    fx.g[fnName] = empty
  end
  fx.g.CreateScreenFromData = function(sc)
    sc.Components = sc.Components or {}
    for k, v in pairs(fx.g.ScreenData.TalentScreen.Components) do
      sc.Components[k] = sc.Components[k] or { Id = v.Id }
    end
  end
  fx.g.CreateTalentTreeIcons = function(s)
    local talents = fx.g.CurrentRun.Hero.SlottedSpell.Talents
    for col, column in ipairs(talents) do
      for row, node in pairs(column) do
        s.Components["TalentObject" .. col .. "_" .. row] = {
          Id = 10 * col + row,
          Data = node,
          TalentRow = row,
          TalentColumn = col,
          LinkObjects = {},
        }
      end
    end
  end
  fx.g.CreateScreenComponent = function() return { Id = 88 } end
  fx.g.GetAllIds = function() return { 901, 902 } end
  fx.g.GetTraitFrame = function() return "Frame" end
  fx.g.SpawnObstacle = function() return 55 end
  fx.g.CreateScreenObstacle = function() return 44 end
  fx.g.HasRoomRequiredObject = function() return false end
  fx.g.ConcatTableValues = function(dst, src)
    if type(src) == "table" then
      for _, v in ipairs(src) do dst[#dst + 1] = v end
    end
  end
  fx.g.UnlockRoomExits = function(_, room) room.ExitsUnlocked = true end
  fx.g.wait = function() coroutine.yield("wait") end
  fx.g.HeroHasTrait = function() return false end
  fx.g.GetHeroTrait = function(name) return { Name = name, Icon = "Icon" } end
  fx.g.CreateTalentTree = function()
    return {
      [1] = {
        [1] = { Name = "TalentNode1", Rarity = "Common" },
        [2] = { Name = "TalentNode2", Rarity = "Common" },
      },
      [2] = {
        [1] = { Name = "TalentNode3", Rarity = "Rare", LinkFrom = { 1 } },
      },
    }
  end
  fx.g.CurrentRun.Hero.SlottedSpell = {
    Name = "SpellTimeSlow",
    TraitName = "SpellTimeSlowTrait",
    Talents = fx.g.CreateTalentTree(),
  }

  local retailEnv = setmetatable(fx.g, { __index = _G })
  loadRetailFunction("Main.lua", "waitUnmodified", retailEnv)
  loadRetailFunction("Main.lua", "waitUntil", retailEnv)
  loadRetailFunction("Main.lua", "resume", retailEnv)
  loadRetailFunction("UtilityLogic.lua", "RemoveValueAndCollapse", retailEnv)
  loadRetailFunction("UILogic.lua", "OnScreenOpened", retailEnv)
  loadRetailFunction("UILogic.lua", "GetTopScreen", retailEnv)
  loadRetailFunction("UILogic.lua", "OnScreenCloseStarted", retailEnv)
  loadRetailFunction("UILogic.lua", "OnScreenCloseFinished", retailEnv)
  loadRetailFunction("UILogic.lua", "HandleScreenInput", retailEnv)
  loadRetailFunction("UILogic.lua", "CloseScreen", retailEnv)
  loadRetailFunction("RoomLogic.lua", "CheckRoomExitsReady", retailEnv)
  loadRetailFunction("CombatLogic.lua", "SetPlayerInvulnerable", retailEnv)
  loadRetailFunction("CombatLogic.lua", "SetPlayerVulnerable", retailEnv)
  loadRetailFunction("CombatLogic.lua", "AddPlayerImmuneToForce", retailEnv)
  loadRetailFunction("CombatLogic.lua", "RemovePlayerImmuneToForce", retailEnv)
  loadRetailFunction("SpellLogic.lua", "UpdateTalentPointInvestedCache", retailEnv)
  loadRetailFunction("EventPresentation.lua", "LootPickupPresentation", retailEnv)
  loadRetailFunction("RoomPresentation.lua", "BoonInteractPresentation", retailEnv)
  loadRetailFunction("TalentScreenLogic.lua", "OpenTalentScreen", retailEnv)
  loadRetailFunction("TalentScreenLogic.lua", "UpdateTalentButtons", retailEnv)
  loadRetailFunction("TalentScreenLogic.lua", "UpdateAdditionalTalentPointButton", retailEnv)
  loadRetailFunction("TalentScreenLogic.lua", "RecreateTalentTree", retailEnv)
  loadRetailFunction("TalentScreenLogic.lua", "LeaveTalentTree", retailEnv)
  loadRetailFunction("TalentScreenLogic.lua", "TryCloseTalentTree", retailEnv)
  loadRetailFunction("TalentScreenLogic.lua", "OnTalentPressed", retailEnv)

  local startCount, finishCount = {}, {}
  local origStart = fx.g.OnScreenCloseStarted
  fx.g.OnScreenCloseStarted = function(s, ...)
    startCount[s] = (startCount[s] or 0) + 1
    return origStart(s, ...)
  end
  local origFinish = fx.g.OnScreenCloseFinished
  fx.g.OnScreenCloseFinished = function(s, ...)
    finishCount[s] = (finishCount[s] or 0) + 1
    return origFinish(s, ...)
  end

  local session = Session.new("serve", 4)
  local game = Game.new(session)
  game.map = "F_Combat01"
  game.roomLoad = {
    room = fx.g.CurrentRun.CurrentRoom, name = "F_Combat01", generation = 1,
    mapState = fx.g.SessionMapState, run = fx.g.CurrentRun, encounters = {}, encounterSerial = 0, id = 1,
  }
  game:InstallHooks()
  assert(SeatContext.install(game:SeatContext(), fx.g))

  local now = 10.0
  local clock = function() return now end
  local pipe = makeSteamPipe()
  local server = assert(Server.liveSteam(pipe.serverApi, 0, game, clock))
  local _, c1 = pipe.connectClient("76561198000991001", SteamTransport, clock)
  c1:send(Messages.hello("Alice", nil, 2, nil, BinWire.VERSION)); c1:flush()
  local _, c2 = pipe.connectClient("76561198000991002", SteamTransport, clock)
  c2:send(Messages.hello("Bob", nil, 2, nil, BinWire.VERSION)); c2:flush()
  server:step(); c1:drain(); c2:drain()

  local hero2 = deepCopy(fx.g.CurrentRun.Hero)
  hero2.ObjectId = 1000002
  hero2.Name = "_GuestHero2"
  hero2.HeroTraitValuesCache = {}
  fx.registerGuestHero(game, 2, hero2, 110, 200)
  game:RefreshSeatContext()

  local env1 = Messages.env(1, 1, 1, 0, server.tick, now)
  local env2 = Messages.env(2, 1, 1, 0, server.tick, now)

  local function stepCo(co)
    return SeatContext.onResume(game:SeatContext(), fx.g, function(th) return coroutine.resume(th) end, false, co, {}, nil)
  end
  local function advanceToInputLoop(co)
    for _ = 1, 20 do
      local okStep, tag = stepCo(co)
      assert(okStep, tostring(tag))
      if type(tag) == "table" and tag.event == "ScreenInputTalentScreen" then return true end
      if coroutine.status(co) == "dead" then return false end
    end
    error("OpenTalentScreen did not reach HandleScreenInput")
  end
  local function drainCo(co)
    for _ = 1, 20 do
      if coroutine.status(co) == "dead" then return end
      local okStep, err = stepCo(co)
      assert(okStep, tostring(err))
    end
    error("coroutine did not exit cleanly")
  end
  local function openFor(seat, id, args)
    return coroutine.create(function()
      game:InSeatContext(seat, function()
        local item = id and { Name = "MinorTalentDrop", ObjectId = id, AddTalentPoints = 1 } or nil
        fx.g.OpenTalentScreen(args or {}, item)
      end)
    end)
  end

  -- 10a. Astra R11 Blocker #1: Both seats reach HandleScreenInput; closing foreground OR background first
  --      preserves the other seat's open TalentScreen, restores foreground, keeps exits locked until both close!
  for _, order in ipairs({ "foreground_first", "background_first" }) do
    game:SeatHero(1).SlottedSpell.Talents = fx.g.CreateTalentTree()
    game:SeatHero(2).SlottedSpell.Talents = fx.g.CreateTalentTree()
    fx.g.CurrentRun.NumTalentPoints = 0
    fx.g.CurrentRun.InvestedTalentPoints = 0
    fx.g.CurrentRun.CurrentRoom.ExitsUnlocked = false

    local co1, co2 = openFor(1, 55), openFor(2, 56)
    assert(advanceToInputLoop(co2), "Seat 2 reached HandleScreenInput (" .. order .. ")")
    local scr2 = assert(fx.g.ActiveScreens.TalentScreen)
    assert(advanceToInputLoop(co1), "Seat 1 reached HandleScreenInput (" .. order .. ")")
    local scr1 = assert(fx.g.ActiveScreens.TalentScreen)
    ok(scr1 ~= scr2 and scr1.Source.ObjectId == 55 and scr2.Source.ObjectId == 56, "two distinct screens open")
    eq(game.openTalentScreens[1], scr1, "openTalentScreens[1] == scr1")
    eq(game.openTalentScreens[2], scr2, "openTalentScreens[2] == scr2")
    eq(#fx.g.ActiveScreenOrder, 2, "ActiveScreenOrder has 2 TalentScreen entries")

    if order == "foreground_first" then
      c1:drain(); c2:drain()
      c1:send(Messages.eTalentInvest(env1, { opToken = 1201, col = 1, row = 1 }), { lane = NetBudget.LANE_EVENT }); c1:flush()
      now = now + NetBudget.SIM_DT; server:step()
      eq(game:SeatHero(1).SlottedSpell.Talents[1][1].Invested, true, "fg-first: Seat 1 invested")
      eq(fx.g.ActiveScreens.TalentScreen, scr2, "fg-first: closing Seat 1 restored Seat 2 scr2 to ActiveScreens.TalentScreen")
      eq(#fx.g.ActiveScreenOrder, 1, "fg-first: ActiveScreenOrder still has 1 entry for scr2")
      eq(fx.g.CheckRoomExitsReady(fx.g.CurrentRun.CurrentRoom), false, "fg-first: CheckRoomExitsReady false while scr2 open")
      eq(fx.g.CurrentRun.CurrentRoom.ExitsUnlocked, false, "fg-first: exits stay locked while scr2 open")
      ok(game.seatTalentSessions[2] ~= nil, "fg-first: Seat 2 session preserved")

      c2:send(Messages.eTalentInvest(env2, { opToken = 1202, col = 1, row = 1 }), { lane = NetBudget.LANE_EVENT }); c2:flush()
      now = now + NetBudget.SIM_DT; server:step()
      eq(game:SeatHero(2).SlottedSpell.Talents[1][1].Invested, true, "fg-first: Seat 2 invested")
      eq(hasErrorReason(c2:drain(), "no_talent_points"), false, "fg-first: Seat 2 received NO no_talent_points")
      eq(scr2.KeepOpen, false, "fg-first: scr2 KeepOpen cleared")
      eq(game.seatTalentSessions[2], nil, "fg-first: Seat 2 session cleared")
      eq(fx.g.ActiveScreens.TalentScreen, nil, "fg-first: ActiveScreens.TalentScreen nil after both close")
      eq(#fx.g.ActiveScreenOrder, 0, "fg-first: ActiveScreenOrder empty after both close")
      eq(game:SeatHero(2).InvulnerableFlags.TalentScreen, nil, "fg-first: Seat 2 invulnerability cleared")
      eq(fx.g.CurrentRun.CurrentRoom.ExitsUnlocked, true, "fg-first: exits unlocked only after both close")
    else
      c1:drain(); c2:drain()
      c2:send(Messages.eTalentInvest(env2, { opToken = 1203, col = 1, row = 1 }), { lane = NetBudget.LANE_EVENT }); c2:flush()
      now = now + NetBudget.SIM_DT; server:step()
      eq(game:SeatHero(2).SlottedSpell.Talents[1][1].Invested, true, "bg-first: Seat 2 invested while scr1 foreground")
      eq(fx.g.ActiveScreens.TalentScreen, scr1, "bg-first: closing Seat 2 preserved Seat 1 scr1 in ActiveScreens.TalentScreen")
      eq(#fx.g.ActiveScreenOrder, 1, "bg-first: ActiveScreenOrder still has 1 entry for scr1")
      eq(fx.g.CurrentRun.CurrentRoom.ExitsUnlocked, false, "bg-first: exits stay locked while scr1 open")

      c1:send(Messages.eTalentInvest(env1, { opToken = 1204, col = 1, row = 1 }), { lane = NetBudget.LANE_EVENT }); c1:flush()
      now = now + NetBudget.SIM_DT; server:step()
      eq(game:SeatHero(1).SlottedSpell.Talents[1][1].Invested, true, "bg-first: Seat 1 invested")
      eq(fx.g.ActiveScreens.TalentScreen, nil, "bg-first: ActiveScreens.TalentScreen nil after both close")
      eq(#fx.g.ActiveScreenOrder, 0, "bg-first: ActiveScreenOrder empty after both close")
      eq(fx.g.CurrentRun.CurrentRoom.ExitsUnlocked, true, "bg-first: exits unlocked after both close")
    end
    drainCo(co1)
    drainCo(co2)
  end

  -- 10b. Astra R11 Major #2: Suspended TryCloseTalentTree resuming after sync close (both UI re-entry AND
  --      network payGold final-node close) MUST run OnScreenCloseStarted/Finished strictly ONCE and preserve Seat 2's newer screen!
  -- Subcase 1: UI re-entry during wait(0.3)
  do
    local tree = fx.g.CreateTalentTree()
    tree[1][2].Invested = true
    game:SeatHero(1).SlottedSpell.Talents = tree
    game:SeatHero(2).SlottedSpell.Talents = fx.g.CreateTalentTree()
    fx.g.CurrentRun.NumTalentPoints = 1
    fx.g.CurrentRun.InvestedTalentPoints = 0
    fx.g.CurrentRun.CurrentRoom.ExitsUnlocked = false
    fx.g.GameState.Resources.Money = 100

    local btnCo = openFor(1, 71)
    assert(advanceToInputLoop(btnCo), "reentry: Seat 1 reached input loop")
    local screen = assert(fx.g.ActiveScreens.TalentScreen)
    c1:send(Messages.eTalentInvest(env1, { opToken = 1210, col = 1, row = 1 }), { lane = NetBudget.LANE_EVENT }); c1:flush()
    now = now + NetBudget.SIM_DT; server:step()
    local child = screen.Components.TalentObject2_1
    eq(child.Valid, true, "reentry: child unlocked")

    local pressed = coroutine.create(function() game:InSeatContext(1, fx.g.OnTalentPressed, screen, child) end)
    local okPress, pressTag = stepCo(pressed)
    eq(okPress, true, "reentry: OnTalentPressed yielded at wait(0.3): " .. tostring(pressTag))
    eq(pressTag, "wait", "reentry: suspended inside TryCloseTalentTree wait")

    fx.g.LeaveTalentTree(screen, {})
    eq(startCount[screen], 1, "reentry: OnScreenCloseStarted ran once")
    eq(finishCount[screen], 1, "reentry: OnScreenCloseFinished ran once")
    eq(fx.g.ActiveScreens.TalentScreen, nil, "reentry: old screen detached")

    -- Seat 2 opens a newer screen before suspended `pressed` resumes!
    fx.g.CurrentRun.CurrentRoom.ExitsUnlocked = false
    local otherCo = openFor(2, 81)
    assert(advanceToInputLoop(otherCo), "reentry: Seat 2 opened newer screen")
    local nextScreen = assert(fx.g.ActiveScreens.TalentScreen)
    eq(nextScreen.Source.ObjectId, 81, "reentry: newer screen is Seat 2 (81)")

    drainCo(pressed)
    eq(startCount[screen], 1, "reentry: resuming suspended TryCloseTalentTree kept OnScreenCloseStarted count == 1")
    eq(finishCount[screen], 1, "reentry: resuming suspended TryCloseTalentTree kept OnScreenCloseFinished count == 1")
    eq(fx.g.ActiveScreens.TalentScreen, nextScreen, "reentry: Seat 2 newer screen preserved in ActiveScreens.TalentScreen")
    eq(#fx.g.ActiveScreenOrder, 1, "reentry: ActiveScreenOrder preserved Seat 2 entry")
    eq(fx.g.CurrentRun.CurrentRoom.ExitsUnlocked, false, "reentry: resumed old close did NOT unlock exits while Seat 2 open")

    drainCo(btnCo)
    c2:send(Messages.eTalentInvest(env2, { opToken = 1211, col = 1, row = 1 }), { lane = NetBudget.LANE_EVENT }); c2:flush()
    now = now + NetBudget.SIM_DT; server:step()
    eq(fx.g.ActiveScreens.TalentScreen, nil, "reentry: Seat 2 screen closed cleanly")
    eq(fx.g.CurrentRun.CurrentRoom.ExitsUnlocked, true, "reentry: exits unlocked after Seat 2 closed")
    drainCo(otherCo)
  end

  -- Subcase 2: Network payGold final-node close during wait(0.3)
  do
    local h1 = game:SeatHero(1)
    h1.SlottedSpell.Talents = fx.g.CreateTalentTree()
    h1.SlottedSpell.Talents[1][2].Invested = true
    game:SeatHero(2).SlottedSpell.Talents = fx.g.CreateTalentTree()
    fx.g.CurrentRun.NumTalentPoints = 0
    fx.g.CurrentRun.InvestedTalentPoints = 0
    fx.g.CurrentRun.CurrentRoom.ExitsUnlocked = false
    fx.g.GameState.Resources.Money = 100

    local firstCo = openFor(1, 63)
    assert(advanceToInputLoop(firstCo), "netclose: Seat 1 reached input loop")
    local scr = assert(fx.g.ActiveScreens.TalentScreen)
    local p = coroutine.create(function() game:InSeatContext(1, fx.g.OnTalentPressed, scr, scr.Components.TalentObject1_1) end)
    local okP, tagP = stepCo(p)
    eq(okP, true, "netclose: OnTalentPressed yielded")
    eq(tagP, "wait", "netclose: suspended inside TryCloseTalentTree wait(0.3)")
    eq(scr._h2tTryCloseActive, true, "netclose: TryCloseActive flag set")

    c1:send(Messages.eTalentInvest(env1, { opToken = 1212, col = 2, row = 1, payGold = true }), { lane = NetBudget.LANE_EVENT }); c1:flush()
    now = now + NetBudget.SIM_DT; server:step()
    eq(h1.SlottedSpell.Talents[2][1].Invested, true, "netclose: payGold invested final node")
    eq(fx.g.GameState.Resources.Money, 50, "netclose: payGold spent 50 Money")
    eq(finishCount[scr], 1, "netclose: first close finished once")

    local nextCo = openFor(2, 64)
    assert(advanceToInputLoop(nextCo), "netclose: Seat 2 opened newer screen")
    local second = assert(fx.g.ActiveScreens.TalentScreen)
    eq(second._h2tTalentSessionSeat, 2, "netclose: newer screen owned by Seat 2")

    drainCo(p)
    eq(finishCount[scr], 1, "netclose: resuming suspended TryCloseTalentTree kept finish count == 1")
    eq(fx.g.ActiveScreens.TalentScreen, second, "netclose: Seat 2 newer screen preserved")
    drainCo(firstCo)

    c2:send(Messages.eTalentInvest(env2, { opToken = 1213, col = 1, row = 1 }), { lane = NetBudget.LANE_EVENT }); c2:flush()
    now = now + NetBudget.SIM_DT; server:step()
    eq(fx.g.ActiveScreens.TalentScreen, nil, "netclose: Seat 2 screen closed cleanly")
    drainCo(nextCo)
  end

  -- 10c. Astra R11 Major #3: Closing a ReadOnly TalentScreen MUST NEVER cancel another seat's pending pickup
  --      AND restores another seat's already-open investable TalentScreen into ActiveScreens.TalentScreen!
  do
    game:SeatHero(1).SlottedSpell.Talents = fx.g.CreateTalentTree()
    game:SeatHero(2).SlottedSpell.Talents = fx.g.CreateTalentTree()
    fx.g.CurrentRun.NumTalentPoints = 0
    fx.g.GameState.Resources.Money = 100

    local inspectCo = openFor(1, nil, { ReadOnly = true })
    assert(advanceToInputLoop(inspectCo), "inspect: ReadOnly screen reached input loop")
    local ro = assert(fx.g.ActiveScreens.TalentScreen)
    eq(ro.ReadOnly, true, "inspect: ReadOnly == true")

    local pendingCo = openFor(2, 89)
    assert(stepCo(pendingCo))
    local saved = assert(game.seatTalentSessions[2])
    eq(saved.awaitingScreen, true, "inspect: Seat 2 session awaitingScreen == true")
    eq(saved.openedInCall, true, "inspect: Seat 2 session openedInCall == true")

    local leaveCo = coroutine.create(function() game:InSeatContext(1, fx.g.LeaveTalentTree, ro, {}) end)
    drainCo(leaveCo)
    drainCo(inspectCo)
    eq(game.seatTalentSessions[2], saved, "inspect: closing ReadOnly screen preserved Seat 2 pending session")
    eq(saved.closed, false, "inspect: Seat 2 pending session NOT closed")
    eq(coroutine.status(pendingCo), "suspended", "inspect: Seat 2 pickup still suspended")

    c2:drain()
    c2:send(Messages.eTalentInvest(env2, { opToken = 1220, col = 1, row = 1, payGold = true }), { lane = NetBudget.LANE_EVENT }); c2:flush()
    now = now + NetBudget.SIM_DT; server:step()
    ok(hasErrorReason(c2:drain(), "talent_screen_not_ready"), "inspect: Seat 2 premature payGold rejected with talent_screen_not_ready")
    eq(game:SeatHero(2).SlottedSpell.Talents[1][1].Invested, nil, "inspect: Seat 2 did NOT invest before own screen")
    eq(fx.g.GameState.Resources.Money, 100, "inspect: Seat 2 spent 0 Money")

    -- Seat 2 finishes pickup -> opens own screen -> Seat 1 opens & closes ReadOnly on top -> Seat 2 screen restored!
    assert(advanceToInputLoop(pendingCo), "inspect: Seat 2 reached input loop")
    local scr2 = assert(fx.g.ActiveScreens.TalentScreen)
    eq(scr2.Source.ObjectId, 89, "inspect: Seat 2 own screen opened")
    local inspectTop = openFor(1, nil, { ReadOnly = true })
    assert(advanceToInputLoop(inspectTop), "inspect-top: Seat 1 ReadOnly opened over Seat 2")
    local ro2 = assert(fx.g.ActiveScreens.TalentScreen)
    eq(ro2.ReadOnly, true, "inspect-top: foreground is ReadOnly")
    local leaveTop = coroutine.create(function() game:InSeatContext(1, fx.g.LeaveTalentTree, ro2, {}) end)
    drainCo(leaveTop)
    drainCo(inspectTop)
    eq(fx.g.ActiveScreens.TalentScreen, scr2, "inspect-top: closing ReadOnly restored Seat 2 investable screen")
    eq(game.seatTalentSessions[2], saved, "inspect-top: Seat 2 session intact")

    c2:send(Messages.eTalentInvest(env2, { opToken = 1221, col = 1, row = 1 }), { lane = NetBudget.LANE_EVENT }); c2:flush()
    now = now + NetBudget.SIM_DT; server:step()
    eq(game:SeatHero(2).SlottedSpell.Talents[1][1].Invested, true, "inspect-top: Seat 2 invested cleanly")
    eq(fx.g.ActiveScreens.TalentScreen, nil, "inspect-top: Seat 2 screen closed cleanly")
    drainCo(pendingCo)
  end
end)

-- ============================================================================
-- Test 11: Astra R12 Closure — Complete TalentScreen Stack Invariants (4 Axioms)
--   11a. Axiom 1 (r12_inspection_order): Unified stack tracks ReadOnly + investable
--        TalentScreens; closing foreground reward restores underlying ReadOnly
--        inspection without unlocking exits early.
--   11b. Axiom 2 (r12_unlock_tray): Deferred room-exit unlock retries when
--        blocking ReadOnly TalentScreen / TraitTrayScreen / UpgradeChoice closes.
--   11c. Axiom 3 (r12_flags): Shared screen-name UI flags (GamepadCursor,
--        ZeroMouseTether, TimerBlock) persist while ANY TalentScreen remains open
--        and release cleanly once the last TalentScreen closes.
--   11d. Axiom 4 (r12_resumed): Late-resuming closed TryCloseTalentTree preserves
--        all 3 hero protection flags (Untargetable, Invulnerable, ImmuneToForce)
--        for a newer same-seat TalentScreen, and releases them when it closes.
-- ============================================================================
runTest("11. Astra R12 #1/#2/#3/#4: unified ReadOnly+investable TalentScreen stack, deferred exit unlock across TraitTray/UpgradeChoice, GamepadCursor/TimerBlock retention, and resumed TryCloseTalentTree hero protection preservation", function()
  local fx = makeEnv()
  local Session = fx.env.import("protocol/session.lua")
  local Game = fx.env.import("hack/game.lua")
  local Server = fx.env.import("authority/server.lua")
  local SeatContext = fx.env.import("hack/seat_context.lua")
  local Messages = fx.env.import("protocol/messages.lua")
  local NetBudget = fx.env.import("protocol/net_budget.lua")
  local SteamTransport = fx.env.import("net/steam_transport.lua")
  local BinWire = fx.env.import("protocol/bin_wire.lua")

  fx.g.TraitData = {
    SpellTimeSlowTrait = { Name = "SpellTimeSlowTrait", Icon = "IconTimeSlow" },
    TalentNode1 = { Name = "TalentNode1" },
    TalentNode2 = { Name = "TalentNode2" },
    TalentNode3 = { Name = "TalentNode3" },
  }
  fx.g.UIData = { SpellMenuId = "SpellMenu", TalentMenuId = "TalentMenu", ZeroMouseFlags = {} }
  fx.g.ScreenData = {
    TalentScreen = {
      Name = "TalentScreen",
      BlockExitsReady = true,
      DefaultTalentScale = 1,
      Components = {},
      ComponentData = {},
    },
  }
  for _, name in ipairs({
    "TitleText", "SpellIcon", "SpellFrame", "SpellText", "SpellDescription",
    "CloseButton", "TalentPointText", "TalentPin", "TalentHover", "BackgroundImage",
  }) do
    fx.g.ScreenData.TalentScreen.Components[name] = { Id = (name == "TalentPointText") and 107 or 1 }
  end
  fx.g.CurrentRun.Hero.ImmuneToForceFlags = {}
  fx.g.CurrentRun.Hero.HeroTraitValuesCache = {}
  fx.g.CurrentRun.CurrentRoom.ActiveEncounters = {}
  fx.g.CurrentRun.CurrentRoom.ExitsUnlocked = false
  fx.g.MapState.BlockTimerFlags = {}
  fx.g.CurrentRun.BlockTimerFlags = {}
  fx.g.GamepadCursorRequests = {}
  fx.g.GlobalVoiceLines = {}
  fx.g.ScreenAnchors = {}
  fx.g.GameState.ScreensViewed = {}
  fx.g.CurrentRun.ScreenViewRecord = {}
  fx.g.ActiveScreenOrder = {}
  fx.g.GamepadNavigationDefaults = {}
  fx.g.CombatUI = {}
  fx.g.NotifyResultsTable = {}
  fx.g._events = {}
  fx.g.ConfigOptionCache = { HUDOpacity = 1 }
  fx.g.HUDScreen = {
    SlottedTraitComponents = {},
    ActiveTraitComponents = {},
    Components = {
      DreamActive = { Id = 9 },
      BountyActive = { Id = 10 },
      WeaponSlotIcon = { Id = 11 },
      FamiliarSlotIcon = { Id = 12 },
    },
  }
  fx.g.IsInputAllowed = function() return true end
  fx.g.GetComponentById = function() return nil end
  fx.g.GetComponentByHotkey = function() return nil end

  local configValues = {}
  local empty = function() end
  for _, fnName in ipairs({
    "SetInvulnerable", "SetVulnerable", "SetThingProperty", "InvalidateCheckpoint",
    "HideCombatUI", "RecordConsumableItem", "SetAlpha", "AltAspectRatioFramesShow",
    "AltAspectRatioFramesHide", "ModifyTextBox", "HideTopMenuScreenTooltips",
    "ClearUseTarget", "SetAnimation", "UnfreezePlayerUnit", "ShowCombatUI",
    "UpdateTalentContextualAction", "TalentScreenCloseFinishedPresentation",
    "DebugPrint", "Shake", "StopSound", "SetThreadWait", "AdjustFullscreenBloom",
    "AdjustColorGrading", "DrawScreenRelative", "ShakeScreen",
    "RemoveScreenEdgeIndicator", "LoadVoiceBanks", "GetNarrativeDataValue",
    "GetRandomEligibleTextLines", "UseableOn", "UseableOff", "CreateAnimation",
    "AddInputBlock", "RemoveInputBlock", "CreateTextBox", "CreateTextBoxWithFormat",
    "SetInteractProperty", "AttachLua", "TeleportCursor", "HighlightTalentButton",
    "SetColor", "InvalidTalentActionPresentation", "Damage",
    "GenericScreenOpenStartPresentation", "CheckQuestStatus", "FreezePlayerUnit",
    "HideAllUseButtons", "ShowAllUseButtons", "GenericScreenClosePresentation",
    "StartHideAfterDelayThread", "GenericScreenCloseFinishedPresentation",
    "SetGamepadNavigation", "NotifyOnInteractOrControlPressed",
    "UpdateTimerDependentTraits", "ShowHealthUI", "ShowManaMeter", "ShowAmmoUI",
    "ShowDaggerUI", "ShowSuitUI", "ShowObjectivesUI", "HideObjectivesUI",
    "ShowResourceUIs", "ShowTraitUI", "killTaggedThreads", "SetAdvancedTooltipMixing",
  }) do
    fx.g[fnName] = empty
  end
  fx.g.SetConfigOption = function(v)
    if type(v) == "table" and v.Name ~= nil then
      configValues[v.Name] = v.Value
    end
  end
  fx.g.TableLength = function(t)
    local n = 0
    for _ in pairs(t or {}) do n = n + 1 end
    return n
  end
  fx.g.MergeTables = function() return {} end
  fx.g.CreateScreenFromData = function(sc)
    sc.Components = sc.Components or {}
    for k, v in pairs(fx.g.ScreenData.TalentScreen.Components) do
      sc.Components[k] = sc.Components[k] or { Id = v.Id }
    end
  end
  fx.g.CreateTalentTreeIcons = function(s)
    local talents = fx.g.CurrentRun.Hero.SlottedSpell.Talents
    for col, column in ipairs(talents) do
      for row, node in pairs(column) do
        s.Components["TalentObject" .. col .. "_" .. row] = {
          Id = 10 * col + row,
          Data = node,
          TalentRow = row,
          TalentColumn = col,
          LinkObjects = {},
        }
      end
    end
  end
  fx.g.CreateScreenComponent = function() return { Id = 88 } end
  fx.g.GetAllIds = function() return { 901, 902 } end
  fx.g.GetTraitFrame = function() return "Frame" end
  fx.g.SpawnObstacle = function() return 55 end
  fx.g.CreateScreenObstacle = function() return 44 end
  fx.g.HasRoomRequiredObject = function() return false end
  fx.g.ConcatTableValues = function(dst, src)
    if type(src) == "table" then
      for _, v in ipairs(src) do dst[#dst + 1] = v end
    end
  end
  fx.g.UnlockRoomExits = function(_, room) room.ExitsUnlocked = true end
  fx.g.wait = function() coroutine.yield("wait") end
  fx.g.HeroHasTrait = function() return false end
  fx.g.GetHeroTrait = function(name) return { Name = name, Icon = "Icon" } end
  fx.g.CreateTalentTree = function()
    return {
      [1] = {
        [1] = { Name = "TalentNode1", Rarity = "Common" },
        [2] = { Name = "TalentNode2", Rarity = "Common" },
      },
      [2] = {
        [1] = { Name = "TalentNode3", Rarity = "Rare", LinkFrom = { 1 } },
      },
    }
  end
  fx.g.CurrentRun.Hero.SlottedSpell = {
    Name = "SpellTimeSlow",
    TraitName = "SpellTimeSlowTrait",
    Talents = fx.g.CreateTalentTree(),
  }

  local retailEnv = setmetatable(fx.g, { __index = _G })
  loadRetailFunction("Main.lua", "waitUnmodified", retailEnv)
  loadRetailFunction("Main.lua", "waitUntil", retailEnv)
  loadRetailFunction("Main.lua", "resume", retailEnv)
  loadRetailFunction("UtilityLogic.lua", "RemoveValueAndCollapse", retailEnv)
  loadRetailFunction("UILogic.lua", "OnScreenOpened", retailEnv)
  loadRetailFunction("UILogic.lua", "IsScreenOpen", retailEnv)
  loadRetailFunction("UILogic.lua", "GetTopScreen", retailEnv)
  loadRetailFunction("UILogic.lua", "OnScreenCloseStarted", retailEnv)
  loadRetailFunction("UILogic.lua", "OnScreenCloseFinished", retailEnv)
  loadRetailFunction("UILogic.lua", "HandleScreenInput", retailEnv)
  loadRetailFunction("UILogic.lua", "CloseScreen", retailEnv)
  loadRetailFunction("UILogic.lua", "EnableGamepadCursor", retailEnv)
  loadRetailFunction("UILogic.lua", "DisableGamepadCursor", retailEnv)
  loadRetailFunction("UILogic.lua", "ZeroMouseTether", retailEnv)
  loadRetailFunction("UILogic.lua", "UnzeroMouseTether", retailEnv)
  loadRetailFunction("RunLogic.lua", "AddTimerBlock", retailEnv)
  loadRetailFunction("RunLogic.lua", "RemoveTimerBlock", retailEnv)
  loadRetailFunction("RunLogic.lua", "HasTimerBlock", retailEnv)
  loadRetailFunction("RoomLogic.lua", "CheckRoomExitsReady", retailEnv)
  loadRetailFunction("CombatLogic.lua", "SetPlayerInvulnerable", retailEnv)
  loadRetailFunction("CombatLogic.lua", "SetPlayerVulnerable", retailEnv)
  loadRetailFunction("CombatLogic.lua", "AddPlayerImmuneToForce", retailEnv)
  loadRetailFunction("CombatLogic.lua", "RemovePlayerImmuneToForce", retailEnv)
  loadRetailFunction("SpellLogic.lua", "UpdateTalentPointInvestedCache", retailEnv)
  loadRetailFunction("EventPresentation.lua", "LootPickupPresentation", retailEnv)
  loadRetailFunction("RoomPresentation.lua", "BoonInteractPresentation", retailEnv)
  loadRetailFunction("TalentScreenLogic.lua", "OpenTalentScreen", retailEnv)
  loadRetailFunction("TalentScreenLogic.lua", "UpdateTalentButtons", retailEnv)
  loadRetailFunction("TalentScreenLogic.lua", "UpdateAdditionalTalentPointButton", retailEnv)
  loadRetailFunction("TalentScreenLogic.lua", "RecreateTalentTree", retailEnv)
  loadRetailFunction("TalentScreenLogic.lua", "LeaveTalentTree", retailEnv)
  loadRetailFunction("TalentScreenLogic.lua", "TryCloseTalentTree", retailEnv)
  loadRetailFunction("TalentScreenLogic.lua", "OnTalentPressed", retailEnv)
  loadRetailFunction("TraitTrayLogic.lua", "ShowTraitTrayScreen", retailEnv)
  loadRetailFunction("TraitTrayLogic.lua", "TraitTrayScreenClose", retailEnv)

  fx.g.OpenTraitTrayScreen = function()
    fx.g.OnScreenOpened({
      Name = "TraitTrayScreen",
      HideBounty = true,
      ItemCategories = {},
      Components = {},
      Pins = {},
      HoverFrame = 17,
    }, { SkipBlockTimer = true })
  end

  local finishCount = {}
  local origFinish = fx.g.OnScreenCloseFinished
  fx.g.OnScreenCloseFinished = function(s, ...)
    finishCount[s] = (finishCount[s] or 0) + 1
    return origFinish(s, ...)
  end

  local session = Session.new("serve", 4)
  local game = Game.new(session)
  game.map = "F_Combat01"
  game.roomLoad = {
    room = fx.g.CurrentRun.CurrentRoom, name = "F_Combat01", generation = 1,
    mapState = fx.g.SessionMapState, run = fx.g.CurrentRun, encounters = {}, encounterSerial = 0, id = 1,
  }
  game:InstallHooks()
  assert(SeatContext.install(game:SeatContext(), fx.g))

  local now = 10.0
  local clock = function() return now end
  local pipe = makeSteamPipe()
  local server = assert(Server.liveSteam(pipe.serverApi, 0, game, clock))
  local _, c1 = pipe.connectClient("76561198000992001", SteamTransport, clock)
  c1:send(Messages.hello("Alice", nil, 2, nil, BinWire.VERSION)); c1:flush()
  local _, c2 = pipe.connectClient("76561198000992002", SteamTransport, clock)
  c2:send(Messages.hello("Bob", nil, 2, nil, BinWire.VERSION)); c2:flush()
  server:step(); c1:drain(); c2:drain()

  local hero2 = deepCopy(fx.g.CurrentRun.Hero)
  hero2.ObjectId = 1000002
  hero2.Name = "_GuestHero2"
  hero2.HeroTraitValuesCache = {}
  fx.registerGuestHero(game, 2, hero2, 110, 200)
  game:RefreshSeatContext()

  local env1 = Messages.env(1, 1, 1, 0, server.tick, now)
  local env2 = Messages.env(2, 1, 1, 0, server.tick, now)

  local function stepCo(co)
    return SeatContext.onResume(game:SeatContext(), fx.g, function(th) return coroutine.resume(th) end, false, co, {}, nil)
  end
  local function advanceToInputLoop(co)
    for _ = 1, 20 do
      local okStep, tag = stepCo(co)
      assert(okStep, tostring(tag))
      if type(tag) == "table" and tag.event == "ScreenInputTalentScreen" then return true end
      if coroutine.status(co) == "dead" then return false end
    end
    error("OpenTalentScreen did not reach HandleScreenInput")
  end
  local function drainCo(co)
    for _ = 1, 20 do
      if coroutine.status(co) == "dead" then return end
      local okStep, err = stepCo(co)
      assert(okStep, tostring(err))
    end
    error("coroutine did not exit cleanly")
  end
  local function openFor(seat, id, args)
    return coroutine.create(function()
      game:InSeatContext(seat, function()
        local item = id and { Name = "MinorTalentDrop", ObjectId = id, AddTalentPoints = 1 } or nil
        fx.g.OpenTalentScreen(args or {}, item)
      end)
    end)
  end
  local function closeActiveTraitTray(seat)
    local tray = assert(fx.g.ActiveScreens.TraitTrayScreen, "expected TraitTrayScreen to open after ReadOnly close")
    drainCo(coroutine.create(function()
      game:InSeatContext(seat, fx.g.TraitTrayScreenClose, tray, {})
    end))
    eq(fx.g.ActiveScreens.TraitTrayScreen, nil, "TraitTrayScreen closed cleanly")
  end

  local room = fx.g.CurrentRun.CurrentRoom

  -- 11a. Axiom 1 (r12_inspection_order): ReadOnly opened FIRST, investable reward opened OVER it.
  do
    game:SeatHero(1).SlottedSpell.Talents = fx.g.CreateTalentTree()
    game:SeatHero(2).SlottedSpell.Talents = fx.g.CreateTalentTree()
    fx.g.CurrentRun.NumTalentPoints = 0
    fx.g.CurrentRun.InvestedTalentPoints = 0
    room.ExitsUnlocked = false

    local earlier = openFor(1, nil, { ReadOnly = true })
    assert(advanceToInputLoop(earlier), "11a: ReadOnly reached input loop")
    local ro = assert(fx.g.ActiveScreens.TalentScreen)
    ok(ro.ReadOnly == true and ro.BlockExitsReady == true, "11a: ReadOnly screen has BlockExitsReady")

    local co2 = openFor(2, 71)
    assert(advanceToInputLoop(co2), "11a: Seat 2 reward reached input loop")
    local top = assert(fx.g.ActiveScreens.TalentScreen)
    ok(not top.ReadOnly and top ~= ro, "11a: foreground is Seat 2 investable reward")

    c2:send(Messages.eTalentInvest(env2, { opToken = 1301, col = 1, row = 1 }), { lane = NetBudget.LANE_EVENT }); c2:flush()
    now = now + NetBudget.SIM_DT; server:step()
    eq(game:SeatHero(2).SlottedSpell.Talents[1][1].Invested, true, "11a: Seat 2 invested")
    eq(ro.KeepOpen, true, "11a: ReadOnly inspection still KeepOpen == true")
    eq(fx.g.ActiveScreens.TalentScreen, ro, "11a: closing foreground reward restored older ReadOnly inspection")
    eq(#fx.g.ActiveScreenOrder, 1, "11a: ActiveScreenOrder retains 1 entry for ReadOnly")
    eq(fx.g.CheckRoomExitsReady(room), false, "11a: CheckRoomExitsReady false while ReadOnly open")
    eq(room.ExitsUnlocked, false, "11a: exits NOT unlocked prematurely while ReadOnly open")
    eq(configValues.GamepadCursorControl, true, "11a: restored ReadOnly keeps GamepadCursorControl")
    eq(fx.g.GamepadCursorRequests.TalentScreen, "TalentScreen", "11a: restored ReadOnly keeps GamepadCursorRequests.TalentScreen")
    eq(fx.g.HasTimerBlock(fx.g.CurrentRun), true, "11a: restored ReadOnly keeps TimerBlock")

    -- Close ReadOnly inspection -> opens TraitTray -> close TraitTray -> deferred exit unlock succeeds!
    drainCo(coroutine.create(function() game:InSeatContext(1, fx.g.LeaveTalentTree, ro, {}) end))
    drainCo(earlier)
    drainCo(co2)
    closeActiveTraitTray(1)
    eq(fx.g.ActiveScreens.TalentScreen, nil, "11a: ActiveScreens.TalentScreen nil after ReadOnly close")
    eq(#fx.g.ActiveScreenOrder, 0, "11a: ActiveScreenOrder empty after all screens close")
    eq(configValues.GamepadCursorControl, false, "11a: GamepadCursorControl disabled after all screens close")
    eq(fx.g.HasTimerBlock(fx.g.CurrentRun), false, "11a: TimerBlock cleared after all screens close")
    eq(room.ExitsUnlocked, true, "11a: deferred exit unlock ran once ReadOnly closed")
  end

  -- 11b. Axiom 2 (r12_unlock_tray): Reward opened FIRST, ReadOnly opened OVER it;
  --      background reward claimed while inspection is in front -> room unlocks after inspection & TraitTray close,
  --      AND also defers across another blocking screen (UpgradeChoice.BlockExitsReady).
  do
    game:SeatHero(1).SlottedSpell.Talents = fx.g.CreateTalentTree()
    game:SeatHero(2).SlottedSpell.Talents = fx.g.CreateTalentTree()
    fx.g.CurrentRun.NumTalentPoints = 0
    fx.g.CurrentRun.InvestedTalentPoints = 0
    room.ExitsUnlocked = false

    local co2 = openFor(2, 89)
    assert(advanceToInputLoop(co2), "11b: Seat 2 reward reached input loop")
    local co1 = openFor(1, nil, { ReadOnly = true })
    assert(advanceToInputLoop(co1), "11b: Seat 1 ReadOnly opened over Seat 2")
    local ro = assert(fx.g.ActiveScreens.TalentScreen)
    eq(ro.ReadOnly, true, "11b: ReadOnly in foreground")

    c2:send(Messages.eTalentInvest(env2, { opToken = 1302, col = 1, row = 1 }), { lane = NetBudget.LANE_EVENT }); c2:flush()
    now = now + NetBudget.SIM_DT; server:step()
    eq(game:SeatHero(2).SlottedSpell.Talents[1][1].Invested, true, "11b: Seat 2 claimed background reward")
    eq(fx.g.ActiveScreens.TalentScreen, ro, "11b: ReadOnly remained foreground")
    eq(fx.g.CheckRoomExitsReady(room), false, "11b: exits still blocked by ReadOnly")
    eq(room.ExitsUnlocked, false, "11b: exits stay locked while ReadOnly open")
    eq(game._pendingExitUnlockRoom, room, "11b: deferred exit unlock room recorded")

    drainCo(coroutine.create(function() game:InSeatContext(1, fx.g.LeaveTalentTree, ro, {}) end))
    drainCo(co1)
    drainCo(co2)
    closeActiveTraitTray(1)
    eq(#fx.g.ActiveScreenOrder, 0, "11b: ActiveScreenOrder empty after TraitTray closes")
    eq(fx.g.ActiveScreens.TalentScreen, nil, "11b: ActiveScreens.TalentScreen nil")
    eq(fx.g.CheckRoomExitsReady(room), true, "11b: CheckRoomExitsReady true after all screens close")
    eq(room.ExitsUnlocked, true, "11b: room exits unlocked after ReadOnly + TraitTray close")
    eq(game._pendingExitUnlockRoom, nil, "11b: pending exit unlock cleared after unlock")

    -- Subcase 11b-2: An UpgradeChoice screen with BlockExitsReady == true also open delays unlock until it closes!
    game:SeatHero(2).SlottedSpell.Talents = fx.g.CreateTalentTree()
    room.ExitsUnlocked = false
    local boonScreen = { Name = "UpgradeChoice", BlockExitsReady = true, Components = {} }
    fx.g.OnScreenOpened(boonScreen)
    local co2b = openFor(2, 90)
    assert(advanceToInputLoop(co2b), "11b-2: Seat 2 reward opened")
    c2:send(Messages.eTalentInvest(env2, { opToken = 1303, col = 1, row = 1 }), { lane = NetBudget.LANE_EVENT }); c2:flush()
    now = now + NetBudget.SIM_DT; server:step()
    drainCo(co2b)
    eq(fx.g.ActiveScreens.TalentScreen, nil, "11b-2: TalentScreen closed")
    eq(room.ExitsUnlocked, false, "11b-2: UpgradeChoice.BlockExitsReady keeps exits locked")
    eq(game._pendingExitUnlockRoom, room, "11b-2: pending unlock stays armed while UpgradeChoice open")
    fx.g.OnScreenCloseStarted(boonScreen)
    fx.g.OnScreenCloseFinished(boonScreen)
    eq(room.ExitsUnlocked, true, "11b-2: closing UpgradeChoice triggers deferred exit unlock")
    eq(game._pendingExitUnlockRoom, nil, "11b-2: pending unlock cleared after UpgradeChoice close")
  end

  -- 11c. Axiom 3 (r12_flags): Closing 1 of 2 TalentScreens preserves GamepadCursor, ZeroMouseTether, and TimerBlock
  --      for BOTH foreground_first and background_first close orders, and releases all cleanly when the 2nd closes.
  for _, order in ipairs({ "foreground_first", "background_first" }) do
    game:SeatHero(1).SlottedSpell.Talents = fx.g.CreateTalentTree()
    game:SeatHero(2).SlottedSpell.Talents = fx.g.CreateTalentTree()
    fx.g.CurrentRun.NumTalentPoints = 0
    fx.g.CurrentRun.InvestedTalentPoints = 0
    room.ExitsUnlocked = false

    local co1, co2 = openFor(1, 55), openFor(2, 56)
    assert(advanceToInputLoop(co2), "11c: Seat 2 reached input loop (" .. order .. ")")
    local scr2 = assert(fx.g.ActiveScreens.TalentScreen)
    assert(advanceToInputLoop(co1), "11c: Seat 1 reached input loop (" .. order .. ")")
    local scr1 = assert(fx.g.ActiveScreens.TalentScreen)
    eq(configValues.GamepadCursorControl, true, "11c: cursor enabled with both screens (" .. order .. ")")
    eq(configValues.ZeroMouseTether, true, "11c: ZeroMouseTether enabled with both screens (" .. order .. ")")
    eq(fx.g.HasTimerBlock(fx.g.CurrentRun), true, "11c: timer blocked with both screens (" .. order .. ")")

    if order == "foreground_first" then
      c1:send(Messages.eTalentInvest(env1, { opToken = 1310, col = 1, row = 1 }), { lane = NetBudget.LANE_EVENT }); c1:flush()
      now = now + NetBudget.SIM_DT; server:step()
      eq(fx.g.ActiveScreens.TalentScreen, scr2, "11c fg-first: scr2 restored")
      eq(configValues.GamepadCursorControl, true, "11c fg-first: remaining scr2 retains GamepadCursorControl")
      eq(fx.g.GamepadCursorRequests.TalentScreen, "TalentScreen", "11c fg-first: retains GamepadCursorRequests.TalentScreen")
      eq(configValues.ZeroMouseTether, true, "11c fg-first: remaining scr2 retains ZeroMouseTether")
      eq(fx.g.HasTimerBlock(fx.g.CurrentRun), true, "11c fg-first: remaining scr2 retains TimerBlock")

      c2:send(Messages.eTalentInvest(env2, { opToken = 1311, col = 1, row = 1 }), { lane = NetBudget.LANE_EVENT }); c2:flush()
      now = now + NetBudget.SIM_DT; server:step()
    else
      c2:send(Messages.eTalentInvest(env2, { opToken = 1312, col = 1, row = 1 }), { lane = NetBudget.LANE_EVENT }); c2:flush()
      now = now + NetBudget.SIM_DT; server:step()
      eq(fx.g.ActiveScreens.TalentScreen, scr1, "11c bg-first: scr1 preserved")
      eq(configValues.GamepadCursorControl, true, "11c bg-first: remaining scr1 retains GamepadCursorControl")
      eq(fx.g.GamepadCursorRequests.TalentScreen, "TalentScreen", "11c bg-first: retains GamepadCursorRequests.TalentScreen")
      eq(configValues.ZeroMouseTether, true, "11c bg-first: remaining scr1 retains ZeroMouseTether")
      eq(fx.g.HasTimerBlock(fx.g.CurrentRun), true, "11c bg-first: remaining scr1 retains TimerBlock")

      c1:send(Messages.eTalentInvest(env1, { opToken = 1313, col = 1, row = 1 }), { lane = NetBudget.LANE_EVENT }); c1:flush()
      now = now + NetBudget.SIM_DT; server:step()
    end
    drainCo(co1)
    drainCo(co2)
    eq(fx.g.ActiveScreens.TalentScreen, nil, "11c: both closed (" .. order .. ")")
    eq(configValues.GamepadCursorControl, false, "11c: GamepadCursorControl released after last close (" .. order .. ")")
    eq(fx.g.GamepadCursorRequests.TalentScreen, nil, "11c: GamepadCursorRequests cleared (" .. order .. ")")
    eq(configValues.ZeroMouseTether, false, "11c: ZeroMouseTether released (" .. order .. ")")
    eq(fx.g.HasTimerBlock(fx.g.CurrentRun), false, "11c: TimerBlock released after last close (" .. order .. ")")
    eq(room.ExitsUnlocked, true, "11c: exits unlocked after both close (" .. order .. ")")
  end

  -- 11d. Axiom 4 (r12_resumed): Late-resuming closed TryCloseTalentTree preserves all 3 hero protections
  --      for a newer same-seat TalentScreen (ReadOnly inspection) and releases them cleanly when it closes.
  do
    local h1 = game:SeatHero(1)
    h1.SlottedSpell.Talents = fx.g.CreateTalentTree()
    h1.SlottedSpell.Talents[1][2].Invested = true
    fx.g.CurrentRun.NumTalentPoints = 0
    fx.g.CurrentRun.InvestedTalentPoints = 0
    room.ExitsUnlocked = false
    fx.g.GameState.Resources.Money = 100

    local firstCo = openFor(1, 63)
    assert(advanceToInputLoop(firstCo), "11d: Seat 1 reached input loop")
    local scr = assert(fx.g.ActiveScreens.TalentScreen)
    local p = coroutine.create(function()
      game:InSeatContext(1, fx.g.OnTalentPressed, scr, scr.Components.TalentObject1_1)
    end)
    local okP, tagP = stepCo(p)
    eq(okP, true, "11d: OnTalentPressed yielded")
    eq(tagP, "wait", "11d: suspended inside TryCloseTalentTree wait(0.3)")

    -- Network payGold closes final node synchronously while `p` is suspended.
    c1:send(Messages.eTalentInvest(env1, { opToken = 1320, col = 2, row = 1, payGold = true }), { lane = NetBudget.LANE_EVENT }); c1:flush()
    now = now + NetBudget.SIM_DT; server:step()
    eq(h1.SlottedSpell.Talents[2][1].Invested, true, "11d: payGold invested final node")
    eq(finishCount[scr], 1, "11d: old screen closed once")

    -- Seat 1 opens a newer ReadOnly inspection BEFORE old coroutine `p` resumes.
    local nextCo = openFor(1, nil, { ReadOnly = true })
    assert(advanceToInputLoop(nextCo), "11d: Seat 1 newer ReadOnly opened")
    local second = assert(fx.g.ActiveScreens.TalentScreen)
    eq(second.ReadOnly, true, "11d: newer screen is ReadOnly")
    eq(h1.UntargetableFlags.TalentScreen, true, "11d: newer screen set UntargetableFlags")
    eq(h1.InvulnerableFlags.TalentScreen, true, "11d: newer screen set InvulnerableFlags")
    eq(h1.ImmuneToForceFlags.TalentScreen, true, "11d: newer screen set ImmuneToForceFlags")

    -- Resume old suspended TryCloseTalentTree coroutine `p`!
    drainCo(p)
    eq(finishCount[scr], 1, "11d: old screen OnScreenCloseFinished count stayed == 1")
    eq(fx.g.ActiveScreens.TalentScreen, second, "11d: newer same-seat ReadOnly preserved in foreground")
    eq(h1.UntargetableFlags.TalentScreen, true, "11d: newer same-seat screen retained UntargetableFlags")
    eq(h1.InvulnerableFlags.TalentScreen, true, "11d: newer same-seat screen retained InvulnerableFlags")
    eq(h1.ImmuneToForceFlags.TalentScreen, true, "11d: newer same-seat screen retained ImmuneToForceFlags")
    drainCo(firstCo)

    -- Closing the newer same-seat ReadOnly screen now cleanly releases all 3 hero protections!
    drainCo(coroutine.create(function() game:InSeatContext(1, fx.g.LeaveTalentTree, second, {}) end))
    drainCo(nextCo)
    closeActiveTraitTray(1)
    eq(fx.g.ActiveScreens.TalentScreen, nil, "11d: newer ReadOnly screen closed cleanly")
    eq(h1.UntargetableFlags.TalentScreen, nil, "11d: UntargetableFlags released after newer screen closed")
    eq(h1.InvulnerableFlags.TalentScreen, nil, "11d: InvulnerableFlags released after newer screen closed")
    eq(h1.ImmuneToForceFlags.TalentScreen, nil, "11d: ImmuneToForceFlags released after newer screen closed")
  end
end)

-- ============================================================================
-- Test 12: Astra R13 Closure — No Cross-Seat Re-Freeze, Exact Identity Screen
--          Order & Top-Screen-Only Gamepad Navigation
--   12a. Blocker (r13_host_controls & r13_local_controls): Both seat orders
--        (Seat 2 net + Seat 1 retail, AND Seat 1 net + Seat 2 retail) with REAL
--        retail FreezePlayerUnit/UnfreezePlayerUnit + SeatBlock + Adjudicate
--        walk check -> zero residual move_blocked!
--   12b. Major A (r13_three_seats): 3-seat [Talent#1, Talent#2, UpgradeChoice]
--        -> closing Talent#2 preserves UpgradeChoice gamepad step 8, WrapY true
--        & ExclusiveInteractGroup == nil; closing UpgradeChoice then restores
--        Talent#1 navigation cleanly!
--   12c. Major B (r13_interleaved): Interleaved [Talent#1, UpgradeChoice, Talent#2]
--        -> closing Talent#2 yields exact order {"TalentScreen", "UpgradeChoice"}
--        with UpgradeChoice still on top and step 8 / WrapY true / Exclusive nil!
-- ============================================================================
runTest("12. Astra R13 Closure: no cross-seat re-freeze (both seat orders), exact identity screen order & top-screen-only gamepad nav", function()
  local fx = makeEnv()
  local Session = fx.env.import("protocol/session.lua")
  local Game = fx.env.import("hack/game.lua")
  local Server = fx.env.import("authority/server.lua")
  local SeatContext = fx.env.import("hack/seat_context.lua")
  local Messages = fx.env.import("protocol/messages.lua")
  local NetBudget = fx.env.import("protocol/net_budget.lua")
  local SteamTransport = fx.env.import("net/steam_transport.lua")
  local BinWire = fx.env.import("protocol/bin_wire.lua")

  fx.g.TraitData = {
    SpellTimeSlowTrait = { Name = "SpellTimeSlowTrait", Icon = "IconTimeSlow" },
    TalentNode1 = { Name = "TalentNode1" },
    TalentNode2 = { Name = "TalentNode2" },
    TalentNode3 = { Name = "TalentNode3" },
  }
  fx.g.UIData = { SpellMenuId = "SpellMenu", TalentMenuId = "TalentMenu", ZeroMouseFlags = {} }
  fx.g.SessionMapState.PlayerMoveBlocks = {}
  fx.g.SessionMapState.PlayerControlBlocks = {}
  fx.g.CurrentRun.Hero.ImmuneToForceFlags = {}
  fx.g.CurrentRun.Hero.HeroTraitValuesCache = {}
  fx.g.CurrentRun.CurrentRoom.ActiveEncounters = {}
  fx.g.CurrentRun.CurrentRoom.ExitsUnlocked = false
  fx.g.MapState.BlockTimerFlags = {}
  fx.g.CurrentRun.BlockTimerFlags = {}
  fx.g.GamepadCursorRequests = {}
  fx.g.GlobalVoiceLines = {}
  fx.g.ScreenAnchors = {}
  fx.g.GameState.ScreensViewed = {}
  fx.g.CurrentRun.ScreenViewRecord = {}
  fx.g.ActiveScreenOrder = {}
  fx.g.GamepadNavigationDefaults = {}
  fx.g.CombatUI = {}
  fx.g.NotifyResultsTable = {}
  fx.g._events = {}
  fx.g.ConfigOptionCache = { HUDOpacity = 1 }
  fx.g.WeaponSetLookups = { HeroSecondaryWeaponsLinked = {} }
  fx.g.MapState.EquippedWeapons = {}
  fx.g.IsInputAllowed = function() return true end
  fx.g.GetComponentById = function() return nil end
  fx.g.GetComponentByHotkey = function() return nil end

  local configValues = {}
  local empty = function() end
  for _, fnName in ipairs({
    "SetInvulnerable", "SetVulnerable", "SetThingProperty", "InvalidateCheckpoint",
    "HideCombatUI", "RecordConsumableItem", "SetAlpha", "AltAspectRatioFramesShow",
    "AltAspectRatioFramesHide", "ModifyTextBox", "HideTopMenuScreenTooltips",
    "ClearUseTarget", "SetAnimation", "ShowCombatUI", "Stop", "ToggleMove", "ToggleControl",
    "UpdateTalentContextualAction", "TalentScreenCloseFinishedPresentation",
    "DebugPrint", "Shake", "StopSound", "SetThreadWait", "AdjustFullscreenBloom",
    "AdjustColorGrading", "DrawScreenRelative", "ShakeScreen",
    "RemoveScreenEdgeIndicator", "LoadVoiceBanks", "GetNarrativeDataValue",
    "GetRandomEligibleTextLines", "UseableOn", "UseableOff", "CreateAnimation",
    "AddInputBlock", "RemoveInputBlock", "CreateTextBox", "CreateTextBoxWithFormat",
    "SetInteractProperty", "AttachLua", "TeleportCursor", "HighlightTalentButton",
    "SetColor", "InvalidTalentActionPresentation", "Damage",
    "GenericScreenOpenStartPresentation", "CheckQuestStatus",
    "HideAllUseButtons", "ShowAllUseButtons", "GenericScreenClosePresentation",
    "StartHideAfterDelayThread", "GenericScreenCloseFinishedPresentation",
    "NotifyOnInteractOrControlPressed", "UpdateTimerDependentTraits",
    "UnblockCombatUI", "UpgradeChoiceScreenOpenStartPresentation", "RandomSynchronize",
  }) do
    fx.g[fnName] = empty
  end
  fx.g.HasExchangeOnLoot = function() return false end
  fx.g.SetConfigOption = function(v)
    if type(v) == "table" and v.Name ~= nil then
      configValues[v.Name] = v.Value
    end
  end
  fx.g.TableLength = function(t)
    local n = 0
    for _ in pairs(t or {}) do n = n + 1 end
    return n
  end
  fx.g.MergeTables = function() return {} end

  local retailEnv = setmetatable(fx.g, { __index = _G })
  local function loadRetailNav(file)
    local f = assert(io.open(SCRIPTS_DIR .. "/" .. file, "r"))
    local data = f:read("*a")
    f:close()
    local tblSrc = assert(data:match("GamepadNavigation%s*=%s*(%b{})"), "missing GamepadNavigation in " .. file)
    return assert(load("return " .. tblSrc, "retail-nav-" .. file, "t", retailEnv))()
  end

  fx.g.ScreenData = {
    TalentScreen = {
      Name = "TalentScreen",
      BlockExitsReady = true,
      DefaultTalentScale = 1,
      Components = {},
      ComponentData = {},
      GamepadNavigation = loadRetailNav("TalentScreenData.lua"),
    },
    UpgradeChoice = {
      Name = "UpgradeChoice",
      BlockExitsReady = true,
      Components = { ShopBackgroundGradient = { Id = 111 }, TitleText = { Id = 112 } },
      ComponentData = { OlympusBackground = {} },
      GamepadNavigation = loadRetailNav("UpgradeChoiceData.lua"),
    },
  }
  for _, name in ipairs({
    "TitleText", "SpellIcon", "SpellFrame", "SpellText", "SpellDescription",
    "CloseButton", "TalentPointText", "TalentPin", "TalentHover", "BackgroundImage",
  }) do
    fx.g.ScreenData.TalentScreen.Components[name] = { Id = (name == "TalentPointText") and 107 or 1 }
  end

  fx.g.CreateScreenFromData = function(sc)
    sc.Components = sc.Components or {}
    local template = fx.g.ScreenData[sc.Name]
    if type(template) == "table" and type(template.Components) == "table" then
      for k, v in pairs(template.Components) do
        sc.Components[k] = sc.Components[k] or { Id = v.Id }
      end
    end
    fx.g.SetGamepadNavigation(sc)
  end
  fx.g.CreateBoonLootButtons = function(s)
    s.Components.PurchaseButton1 = {
      Id = 113,
      OnPressedFunctionName = "HandleUpgradeChoiceSelection",
      Group = "Combat_Menu",
    }
  end
  fx.g.CreateTalentTreeIcons = function(s)
    local talents = fx.g.CurrentRun.Hero.SlottedSpell.Talents
    for col, column in ipairs(talents) do
      for row, node in pairs(column) do
        s.Components["TalentObject" .. col .. "_" .. row] = {
          Id = 10 * col + row,
          Data = node,
          TalentRow = row,
          TalentColumn = col,
          LinkObjects = {},
        }
      end
    end
  end
  fx.g.CreateScreenComponent = function() return { Id = 88 } end
  fx.g.GetAllIds = function() return { 901, 902 } end
  fx.g.GetTraitFrame = function() return "Frame" end
  fx.g.SpawnObstacle = function() return 55 end
  fx.g.CreateScreenObstacle = function() return 44 end
  fx.g.HasRoomRequiredObject = function() return false end
  fx.g.ConcatTableValues = function(dst, src)
    if type(src) == "table" then
      for _, v in ipairs(src) do dst[#dst + 1] = v end
    end
  end
  fx.g.UnlockRoomExits = function(_, room) room.ExitsUnlocked = true end
  fx.g.wait = function() coroutine.yield("wait") end
  fx.g.HeroHasTrait = function() return false end
  fx.g.GetHeroTrait = function(name) return { Name = name, Icon = "Icon" } end
  fx.g.CreateTalentTree = function()
    return {
      [1] = {
        [1] = { Name = "TalentNode1", Rarity = "Common" },
        [2] = { Name = "TalentNode2", Rarity = "Common" },
      },
      [2] = {
        [1] = { Name = "TalentNode3", Rarity = "Rare", LinkFrom = { 1 } },
      },
    }
  end
  fx.g.CurrentRun.Hero.SlottedSpell = {
    Name = "SpellTimeSlow",
    TraitName = "SpellTimeSlowTrait",
    Talents = fx.g.CreateTalentTree(),
  }

  loadRetailFunction("Main.lua", "waitUnmodified", retailEnv)
  loadRetailFunction("Main.lua", "waitUntil", retailEnv)
  loadRetailFunction("Main.lua", "resume", retailEnv)
  loadRetailFunction("UtilityLogic.lua", "RemoveValueAndCollapse", retailEnv)
  loadRetailFunction("UILogic.lua", "OnScreenOpened", retailEnv)
  loadRetailFunction("UILogic.lua", "IsScreenOpen", retailEnv)
  loadRetailFunction("UILogic.lua", "GetTopScreen", retailEnv)
  loadRetailFunction("UILogic.lua", "OnScreenCloseStarted", retailEnv)
  loadRetailFunction("UILogic.lua", "OnScreenCloseFinished", retailEnv)
  loadRetailFunction("UILogic.lua", "HandleScreenInput", retailEnv)
  loadRetailFunction("UILogic.lua", "CloseScreen", retailEnv)
  loadRetailFunction("UILogic.lua", "EnableGamepadCursor", retailEnv)
  loadRetailFunction("UILogic.lua", "DisableGamepadCursor", retailEnv)
  loadRetailFunction("UILogic.lua", "ZeroMouseTether", retailEnv)
  loadRetailFunction("UILogic.lua", "UnzeroMouseTether", retailEnv)
  loadRetailFunction("UILogic.lua", "SetGamepadNavigation", retailEnv)
  loadRetailFunction("UILogic.lua", "FreezePlayerUnit", retailEnv)
  loadRetailFunction("UILogic.lua", "UnfreezePlayerUnit", retailEnv)
  for _, fn in ipairs({
    "ClearCombatControlBlock", "ToggleCombatControl", "TogglePlayerMove",
    "AddControlBlock", "RemoveControlBlock",
  }) do
    loadRetailFunction("InteractLogic.lua", fn, retailEnv)
  end
  loadRetailFunction("RunLogic.lua", "AddTimerBlock", retailEnv)
  loadRetailFunction("RunLogic.lua", "RemoveTimerBlock", retailEnv)
  loadRetailFunction("RunLogic.lua", "HasTimerBlock", retailEnv)
  loadRetailFunction("RoomLogic.lua", "CheckRoomExitsReady", retailEnv)
  loadRetailFunction("CombatLogic.lua", "SetPlayerInvulnerable", retailEnv)
  loadRetailFunction("CombatLogic.lua", "SetPlayerVulnerable", retailEnv)
  loadRetailFunction("CombatLogic.lua", "AddPlayerImmuneToForce", retailEnv)
  loadRetailFunction("CombatLogic.lua", "RemovePlayerImmuneToForce", retailEnv)
  loadRetailFunction("SpellLogic.lua", "UpdateTalentPointInvestedCache", retailEnv)
  loadRetailFunction("EventPresentation.lua", "LootPickupPresentation", retailEnv)
  loadRetailFunction("RoomPresentation.lua", "BoonInteractPresentation", retailEnv)
  loadRetailFunction("TalentScreenLogic.lua", "OpenTalentScreen", retailEnv)
  loadRetailFunction("TalentScreenLogic.lua", "UpdateTalentButtons", retailEnv)
  loadRetailFunction("TalentScreenLogic.lua", "UpdateAdditionalTalentPointButton", retailEnv)
  loadRetailFunction("TalentScreenLogic.lua", "RecreateTalentTree", retailEnv)
  loadRetailFunction("TalentScreenLogic.lua", "LeaveTalentTree", retailEnv)
  loadRetailFunction("TalentScreenLogic.lua", "TryCloseTalentTree", retailEnv)
  loadRetailFunction("TalentScreenLogic.lua", "OnTalentPressed", retailEnv)
  loadRetailFunction("UpgradeChoiceLogic.lua", "OpenUpgradeChoiceMenu", retailEnv)

  local session = Session.new("serve", 4)
  local game = Game.new(session)
  game.map = "F_Combat01"
  game.roomLoad = {
    room = fx.g.CurrentRun.CurrentRoom, name = "F_Combat01", generation = 1,
    mapState = fx.g.SessionMapState, run = fx.g.CurrentRun, encounters = {}, encounterSerial = 0, id = 1,
  }
  game:InstallHooks()
  assert(SeatContext.install(game:SeatContext(), fx.g))

  local now = 10.0
  local clock = function() return now end
  local pipe = makeSteamPipe()
  local server = assert(Server.liveSteam(pipe.serverApi, 0, game, clock))
  local _, c1 = pipe.connectClient("76561198000993001", SteamTransport, clock)
  c1:send(Messages.hello("Alice", nil, 2, nil, BinWire.VERSION)); c1:flush()
  local _, c2 = pipe.connectClient("76561198000993002", SteamTransport, clock)
  c2:send(Messages.hello("Bob", nil, 2, nil, BinWire.VERSION)); c2:flush()
  local _, c3 = pipe.connectClient("76561198000993003", SteamTransport, clock)
  c3:send(Messages.hello("Carol", nil, 2, nil, BinWire.VERSION)); c3:flush()
  server:step(); c1:drain(); c2:drain(); c3:drain()

  local hero2 = deepCopy(fx.g.CurrentRun.Hero)
  hero2.ObjectId = 1000002
  hero2.Name = "_GuestHero2"
  hero2.HeroTraitValuesCache = {}
  fx.registerGuestHero(game, 2, hero2, 110, 200)

  local hero3 = deepCopy(fx.g.CurrentRun.Hero)
  hero3.ObjectId = 1000003
  hero3.Name = "_GuestHero3"
  hero3.HeroTraitValuesCache = {}
  fx.registerGuestHero(game, 3, hero3, 120, 200)
  game:RefreshSeatContext()

  local clients = { [1] = c1, [2] = c2, [3] = c3 }
  local function stepCo(co)
    return SeatContext.onResume(game:SeatContext(), fx.g, function(th) return coroutine.resume(th) end, false, co, {}, nil)
  end
  local function advanceToEvent(co, eventName)
    for _ = 1, 20 do
      local okStep, tag = stepCo(co)
      assert(okStep, tostring(tag))
      if type(tag) == "table" and tag.event == eventName then return true end
      if coroutine.status(co) == "dead" then return false end
    end
    error("coroutine did not reach " .. tostring(eventName))
  end
  local function drainCo(co)
    for _ = 1, 20 do
      if coroutine.status(co) == "dead" then return end
      local okStep, err = stepCo(co)
      assert(okStep, tostring(err))
    end
    error("coroutine did not exit cleanly")
  end
  local function openTalentFor(seat, id)
    return coroutine.create(function()
      game:InSeatContext(seat, function()
        fx.g.OpenTalentScreen({}, { Name = "MinorTalentDrop", ObjectId = id, AddTalentPoints = 1 })
      end)
    end)
  end
  local function openBoonFor(seat)
    local co = coroutine.create(function()
      game:InSeatContext(seat, fx.g.OpenUpgradeChoiceMenu, { Name = "ZeusUpgrade" }, {})
    end)
    assert(advanceToEvent(co, "ScreenInputUpgradeChoice"), "boon screen reached input loop")
    return co, assert(fx.g.ActiveScreens.UpgradeChoice)
  end
  local function seatTalentBlocked(s)
    local b = game:SeatStockBlocks(s)
    return b and b.reasons and b.reasons["stock:TalentScreen"] == true or false
  end

  local room = fx.g.CurrentRun.CurrentRoom

  -- 12a. Astra R13 Blocker (BOTH seat orders): Seat A finishes over network, Seat B finishes locally via retail OnTalentPressed.
  --      Neither seat may retain move_blocked or stock:TalentScreen after both menus close!
  for idx, pair in ipairs({ { net = 2, localSeat = 1, op = 1401 }, { net = 1, localSeat = 2, op = 1402 } }) do
    game:SeatHero(1).SlottedSpell.Talents = fx.g.CreateTalentTree()
    game:SeatHero(2).SlottedSpell.Talents = fx.g.CreateTalentTree()
    fx.g.CurrentRun.NumTalentPoints = 0
    fx.g.CurrentRun.InvestedTalentPoints = 0
    room.ExitsUnlocked = false

    local co2 = openTalentFor(2, 80 + idx * 2)
    assert(advanceToEvent(co2, "ScreenInputTalentScreen"), "12a: Seat 2 opened")
    local co1 = openTalentFor(1, 81 + idx * 2)
    assert(advanceToEvent(co1, "ScreenInputTalentScreen"), "12a: Seat 1 opened")
    eq(seatTalentBlocked(1), true, "12a: Seat 1 blocked while both open")
    eq(seatTalentBlocked(2), true, "12a: Seat 2 blocked while both open")

    local netSeat, locSeat = pair.net, pair.localSeat
    local netCo = (netSeat == 1) and co1 or co2
    local locCo = (locSeat == 1) and co1 or co2
    local netEnv = Messages.env(netSeat, 1, 1, 0, server.tick, now)
    clients[netSeat]:send(Messages.eTalentInvest(netEnv, { opToken = pair.op, col = 1, row = 1 }), { lane = NetBudget.LANE_EVENT })
    clients[netSeat]:flush()
    now = now + NetBudget.SIM_DT; server:step()
    drainCo(netCo)

    -- Closing seat is immediately unblocked while remaining seat STILL holds its own TalentScreen block!
    eq(seatTalentBlocked(netSeat), false, ("12a(%d): network-closing seat %d unblocked immediately"):format(idx, netSeat))
    eq(seatTalentBlocked(locSeat), true, ("12a(%d): remaining seat %d stays blocked until local confirm"):format(idx, locSeat))

    local remaining = assert(fx.g.ActiveScreens.TalentScreen)
    local btn = assert(remaining.Components.TalentObject1_1)
    eq(btn.Valid, true, "12a: remaining TalentObject1_1 valid")
    drainCo(coroutine.create(function()
      game:InSeatContext(locSeat, fx.g.OnTalentPressed, remaining, btn)
    end))
    drainCo(locCo)

    now = now + NetBudget.SIM_DT; server:step()
    eq(fx.g.ActiveScreens.TalentScreen, nil, "12a: all TalentScreens closed")
    eq(seatTalentBlocked(1), false, ("12a(%d): Seat 1 unblocked after both close"):format(idx))
    eq(seatTalentBlocked(2), false, ("12a(%d): Seat 2 unblocked after both close"):format(idx))
    eq(fx.g.SessionMapState.PlayerMoveBlocks.TalentScreen, nil, "12a: engine PlayerMoveBlocks.TalentScreen cleared")

    local finalBlk = game:SeatStockBlocks(netSeat)
    eq(finalBlk and finalBlk.moveBlocked or false, false, ("12a(%d): net seat moveBlocked == false"):format(idx))
    eq(finalBlk and finalBlk.attackBlocked or false, false, ("12a(%d): net seat attackBlocked == false"):format(idx))
    eq(finalBlk and finalBlk.interactBlocked or false, false, ("12a(%d): net seat interactBlocked == false"):format(idx))

    local adj = server:ensureAdjudicate()
    local st = assert(adj:getSeat(netSeat))
    local walkPose = Messages.ePose(
      Messages.env(netSeat, st.seatGen, adj.roomInst, st.tpEpoch, server.tick, now),
      { x = st.pose.x + adj.poseBaseTol + 1, y = st.pose.y, z = 0, vx = 0, vy = 0, vz = 0, aimAngle = 0, mode = "walk", ackSnapTick = 0 }
    )
    local outcome = adj:handlePose(walkPose, server.tick + 1)
    eq(outcome.accepted, true, ("12a(%d): authority walk accepted after menus closed (reason=%s)"):format(idx, tostring(outcome.reason)))
    eq(room.ExitsUnlocked, true, "12a: room exits unlocked after both close")
  end

  -- 12b. Astra R13 Major A (r13_three_seats): [Talent(S2), Talent(S3), UpgradeChoice(S1)].
  --      Closing Seat 3's TalentScreen preserves UpgradeChoice gamepad navigation (step=8, WrapY=true, Exclusive=nil),
  --      and later closing UpgradeChoice restores Seat 2's TalentScreen navigation (step=32, Exclusive=Combat_Menu_Overlay).
  do
    game:SeatHero(2).SlottedSpell.Talents = fx.g.CreateTalentTree()
    game:SeatHero(3).SlottedSpell.Talents = fx.g.CreateTalentTree()
    fx.g.CurrentRun.NumTalentPoints = 0
    fx.g.CurrentRun.InvestedTalentPoints = 0
    room.ExitsUnlocked = false

    local co2 = openTalentFor(2, 91)
    assert(advanceToEvent(co2, "ScreenInputTalentScreen"), "12b: Seat 2 TalentScreen opened")
    local scr2 = assert(fx.g.ActiveScreens.TalentScreen)
    local co3 = openTalentFor(3, 92)
    assert(advanceToEvent(co3, "ScreenInputTalentScreen"), "12b: Seat 3 TalentScreen opened")
    local boonCo, upgrade = openBoonFor(1)
    eq(fx.g.GetTopScreen(), upgrade, "12b: UpgradeChoice is top screen")
    eq(configValues.FreeFormSelectStepDistance, 8, "12b: UpgradeChoice initial step == 8")
    eq(configValues.FreeFormSelectWrapY, true, "12b: UpgradeChoice initial WrapY == true")
    eq(configValues.ExclusiveInteractGroup, nil, "12b: UpgradeChoice initial ExclusiveInteractGroup == nil")

    c3:send(Messages.eTalentInvest(Messages.env(3, 1, 1, 0, server.tick, now), { opToken = 1410, col = 1, row = 1 }), { lane = NetBudget.LANE_EVENT })
    c3:flush()
    now = now + NetBudget.SIM_DT; server:step(); drainCo(co3)

    eq(game:SeatHero(3).SlottedSpell.Talents[1][1].Invested, true, "12b: Seat 3 invested")
    eq(fx.g.GetTopScreen(), upgrade, "12b: UpgradeChoice remains top screen after Seat 3 closes")
    eq(table.concat(fx.g.ActiveScreenOrder, ","), "TalentScreen,UpgradeChoice", "12b: exact ActiveScreenOrder preserved")
    eq(fx.g.ActiveScreens.TalentScreen, scr2, "12b: Seat 2 TalentScreen restored in ActiveScreens.TalentScreen")
    eq(configValues.FreeFormSelectStepDistance, 8, "12b: UpgradeChoice retains retail step == 8")
    eq(configValues.FreeFormSelectWrapY, true, "12b: UpgradeChoice retains retail WrapY == true")
    eq(configValues.ExclusiveInteractGroup, nil, "12b: UpgradeChoice retains ExclusiveInteractGroup == nil")
    eq(configValues.GamepadCursorControl, true, "12b: GamepadCursorControl stays enabled")
    eq(fx.g.GamepadCursorRequests.TalentScreen, "TalentScreen", "12b: TalentScreen cursor request kept")
    eq(fx.g.HasTimerBlock(fx.g.CurrentRun), true, "12b: TimerBlock kept")

    -- Now close UpgradeChoice -> Seat 2's TalentScreen becomes top and regains its navigation + ZeroMouseTether!
    fx.g.OnScreenCloseStarted(upgrade)
    fx.g.OnScreenCloseFinished(upgrade)
    drainCo(boonCo)
    eq(fx.g.GetTopScreen(), scr2, "12b: closing UpgradeChoice exposes Seat 2 TalentScreen on top")
    eq(table.concat(fx.g.ActiveScreenOrder, ","), "TalentScreen", "12b: ActiveScreenOrder == TalentScreen")
    eq(configValues.FreeFormSelectStepDistance, 32, "12b: Seat 2 TalentScreen regains step == 32 on top")
    eq(configValues.ExclusiveInteractGroup, "Combat_Menu_Overlay", "12b: Seat 2 TalentScreen regains Combat_Menu_Overlay on top")
    eq(configValues.ZeroMouseTether, true, "12b: Seat 2 TalentScreen regains ZeroMouseTether on top")

    -- Close Seat 2's TalentScreen -> everything releases cleanly and exits unlock.
    c2:send(Messages.eTalentInvest(Messages.env(2, 1, 1, 0, server.tick, now), { opToken = 1411, col = 1, row = 1 }), { lane = NetBudget.LANE_EVENT })
    c2:flush()
    now = now + NetBudget.SIM_DT; server:step(); drainCo(co2)
    eq(#fx.g.ActiveScreenOrder, 0, "12b: ActiveScreenOrder empty after all close")
    eq(fx.g.ActiveScreens.TalentScreen, nil, "12b: TalentScreen nil after all close")
    eq(room.ExitsUnlocked, true, "12b: room exits unlocked after all close")
  end

  -- 12c. Astra R13 Major B (r13_interleaved): Interleaved [Talent#1(S2), UpgradeChoice(S1), Talent#2(S3)].
  --      Closing Talent#2 (index 3) removes index 3 (NOT index 1!), yielding EXACT order
  --      {"TalentScreen", "UpgradeChoice"} with UpgradeChoice on top and step=8 / WrapY=true / Exclusive=nil!
  do
    game:SeatHero(2).SlottedSpell.Talents = fx.g.CreateTalentTree()
    game:SeatHero(3).SlottedSpell.Talents = fx.g.CreateTalentTree()
    fx.g.CurrentRun.NumTalentPoints = 0
    fx.g.CurrentRun.InvestedTalentPoints = 0
    room.ExitsUnlocked = false

    local co2 = openTalentFor(2, 95)
    assert(advanceToEvent(co2, "ScreenInputTalentScreen"), "12c: Seat 2 Talent#1 opened")
    local scr2 = assert(fx.g.ActiveScreens.TalentScreen)
    local boonCo, upgrade = openBoonFor(1)
    eq(fx.g.GetTopScreen(), upgrade, "12c: UpgradeChoice on top of Talent#1")
    eq(configValues.FreeFormSelectStepDistance, 8, "12c: UpgradeChoice step == 8")
    local co3 = openTalentFor(3, 96)
    assert(advanceToEvent(co3, "ScreenInputTalentScreen"), "12c: Seat 3 Talent#2 opened on top of UpgradeChoice")
    local scr3 = assert(fx.g.ActiveScreens.TalentScreen)
    ok(scr3 ~= scr2, "12c: distinct TalentScreen tables")
    eq(fx.g.GetTopScreen(), scr3, "12c: Talent#2 is top screen")
    eq(table.concat(fx.g.ActiveScreenOrder, ","), "TalentScreen,UpgradeChoice,TalentScreen", "12c: 3-screen interleaved order")

    c3:send(Messages.eTalentInvest(Messages.env(3, 1, 1, 0, server.tick, now), { opToken = 1420, col = 1, row = 1 }), { lane = NetBudget.LANE_EVENT })
    c3:flush()
    now = now + NetBudget.SIM_DT; server:step(); drainCo(co3)

    eq(game:SeatHero(3).SlottedSpell.Talents[1][1].Invested, true, "12c: Seat 3 invested")
    eq(table.concat(fx.g.ActiveScreenOrder, ","), "TalentScreen,UpgradeChoice", "12c: closing Talent#2 leaves exact order TalentScreen,UpgradeChoice")
    eq(fx.g.GetTopScreen(), upgrade, "12c: middle UpgradeChoice is top after Talent#2 closes")
    eq(fx.g.ActiveScreens.TalentScreen, scr2, "12c: older Talent#1 remains bound under ActiveScreens.TalentScreen")
    eq(configValues.FreeFormSelectStepDistance, 8, "12c: UpgradeChoice regains step == 8 after Talent#2 closes")
    eq(configValues.FreeFormSelectWrapY, true, "12c: UpgradeChoice regains WrapY == true after Talent#2 closes")
    eq(configValues.ExclusiveInteractGroup, nil, "12c: UpgradeChoice has ExclusiveInteractGroup == nil after Talent#2 closes")

    -- Clean up remaining screens and verify full release.
    fx.g.OnScreenCloseStarted(upgrade)
    fx.g.OnScreenCloseFinished(upgrade)
    drainCo(boonCo)
    eq(fx.g.GetTopScreen(), scr2, "12c: closing UpgradeChoice exposes Talent#1")
    eq(configValues.FreeFormSelectStepDistance, 32, "12c: Talent#1 regains step == 32")
    eq(configValues.ExclusiveInteractGroup, "Combat_Menu_Overlay", "12c: Talent#1 regains Combat_Menu_Overlay")
    c2:send(Messages.eTalentInvest(Messages.env(2, 1, 1, 0, server.tick, now), { opToken = 1421, col = 1, row = 1 }), { lane = NetBudget.LANE_EVENT })
    c2:flush()
    now = now + NetBudget.SIM_DT; server:step(); drainCo(co2)
    eq(#fx.g.ActiveScreenOrder, 0, "12c: ActiveScreenOrder empty after all close")
    eq(fx.g.ActiveScreens.TalentScreen, nil, "12c: TalentScreen nil after all close")
    eq(room.ExitsUnlocked, true, "12c: room exits unlocked after all close")
  end
end)

-- ============================================================================
-- Test 13: Astra R14 Final 3 Screen-Stack Majors
--   13a. Major #1 (r14_paid_same): same-seat ReadOnly inspection + paid MinorTalentDrop
--        keeps seat movement/input blocked until the seat's LAST TalentScreen closes,
--        while a different seat's TalentScreen still unfreezes independently.
--   13b. Major #2 (r14_hud): SpellScreen / TalentScreen closing over UpgradeChoice
--        releases its own CombatUIHide / ObjectiveUIHide flag without prematurely
--        showing HUD, so HUD restores cleanly once UpgradeChoice also closes.
--   13c. Major #3 (r14_retail_boons): two concurrent UpgradeChoice screens restore the
--        surviving UpgradeChoice into ActiveScreens (with cursor/timer/nav) before
--        retryPendingExitUnlock, keeping room exits locked until both boons finish.
-- ============================================================================
runTest("13. Astra R14 Closure: same-seat TalentScreen freeze retention, per-flag ShowCombatUI release & surviving UpgradeChoice ActiveScreens restore before deferred exit unlock", function()
  local fx = makeEnv()
  local Session = fx.env.import("protocol/session.lua")
  local Game = fx.env.import("hack/game.lua")
  local Server = fx.env.import("authority/server.lua")
  local SeatContext = fx.env.import("hack/seat_context.lua")
  local Messages = fx.env.import("protocol/messages.lua")
  local NetBudget = fx.env.import("protocol/net_budget.lua")
  local SteamTransport = fx.env.import("net/steam_transport.lua")
  local BinWire = fx.env.import("protocol/bin_wire.lua")

  local function empty() end
  fx.g.SessionMapState.PlayerMoveBlocks = {}
  fx.g.SessionMapState.PlayerControlBlocks = {}
  fx.g.SessionMapState.AllTalentsInvested = false
  fx.g.SessionMapState.WeaponsDisabled = false
  fx.g.ActiveScreenOrder = {}
  fx.g.GamepadCursorRequests = {}
  fx.g.GamepadNavigationDefaults = {
    "FreeFormSelectStepDistance",
    "FreeFormSelectWrapY",
    "ExclusiveInteractGroup",
  }
  fx.g.GameState.ScreensViewed = {}
  fx.g.GameState.Resources = { Money = 200 }
  fx.g.CurrentRun.ScreenViewRecord = {}
  fx.g.CurrentRun.ActiveBounty = nil
  fx.g.CurrentRun.BlockTimerFlags = {}
  fx.g.CurrentRun.CurrentRoom.ActiveEncounters = {}
  fx.g.CurrentRun.CurrentRoom.ExitsUnlocked = false
  fx.g.CurrentRun.Hero.HeroTraitValuesCache = {}
  fx.g.CurrentRun.Hero.ImmuneToForceFlags = {}
  fx.g.CurrentRun.Hero.InvulnerableFlags = {}
  fx.g.CurrentRun.Hero.UntargetableFlags = {}
  fx.g.UIData = { TalentMenuId = "TalentMenu", SpellMenuId = "SpellMenu", BoonMenuId = "BoonMenu", ZeroMouseFlags = {} }
  fx.g.ConfigOptionCache = { HUDOpacity = 1, ShowUIAnimations = true }
  fx.g.GlobalVoiceLines = {}
  fx.g.WeaponSets = { HeroAllWeapons = {}, HeroPrimaryWeapons = {}, HeroSecondaryWeapons = {} }
  fx.g.WeaponSetLookups = { HeroSecondaryWeaponsLinked = {} }
  fx.g.ScreenAnchors = {}
  fx.g.NotifyResultsTable = {}
  fx.g._events = {}
  fx.g.CombatUI = { AutoHideEnabled = false }
  fx.g.MapState.BlockTimerFlags = {}
  fx.g.MapState.EquippedWeapons = {}
  fx.g.MapState.CombatUIHide = {}
  fx.g.MapState.ObjectiveUIHide = {}
  fx.g.IsInputAllowed = function() return true end
  fx.g.GetComponentById = function() return nil end
  fx.g.GetComponentByHotkey = function() return nil end
  fx.g.HasExchangeOnLoot = function() return false end
  fx.g.LootData = { ZeusUpgrade = { Name = "ZeusUpgrade", GodLoot = true } }
  fx.g.SpellData = {
    SpellTimeSlow = { Name = "SpellTimeSlow", TraitName = "SpellTimeSlowTrait", Talents = { Legendary = {} } },
    SpellLaser = { Name = "SpellLaser", TraitName = "SpellLaserTrait", Talents = { Legendary = {} } },
    SpellMeteor = { Name = "SpellMeteor", TraitName = "SpellMeteorTrait", Talents = { Legendary = {} } },
  }
  fx.g.TraitData = {
    SpellTimeSlowTrait = { Name = "SpellTimeSlowTrait", Icon = "IconTimeSlow" },
    SpellLaserTrait = { Name = "SpellLaserTrait", Icon = "IconLaser" },
    SpellMeteorTrait = { Name = "SpellMeteorTrait", Icon = "IconMeteor" },
    TalentNode1 = { Name = "TalentNode1", Icon = "IconNode1" },
    TalentNode2 = { Name = "TalentNode2", Icon = "IconNode2" },
    TalentNode3 = { Name = "TalentNode3", Icon = "IconNode3" },
  }
  fx.g.SpellTalentData = {
    InitialBonuses = {
      [1] = { Animation = "MoonPhase1", Text = "Bonus1", BonusPoints = 2 },
      [2] = { Animation = "MoonPhase2", Text = "Bonus2", BonusPoints = 1 },
      [3] = { Animation = "MoonPhase3", Text = "Bonus3", BonusPoints = 0 },
    },
    ServeDuoGameRequirements = {
      { PathTrue = { "GameState", "TextLinesRecord", "SeleneGrantsOlympianDuos01" } },
    },
  }
  fx.g.Color = { Transparent = { 0, 0, 0, 0 } }
  fx.g.ScreenCenterNativeOffsetX = 0
  fx.g.ScreenCenterNativeOffsetY = 0
  fx.g.DefaultControlGroups = { "Move", "Attack1", "Attack2", "Attack3", "Rush", "Use", "Shout" }
  fx.g.AllCombatControls = { "Attack1", "Attack2", "Attack3", "Rush", "Use", "Shout" }
  fx.g.MoveControls = { "Move" }
  for _, name in ipairs({
    "SetInvulnerable", "SetVulnerable", "Damage", "AddInputBlock", "RemoveInputBlock",
    "UpdateTalentContextualAction", "InvalidTalentActionPresentation", "StopSound",
    "SetThreadWait", "AdjustFullscreenBloom", "AdjustColorGrading", "DrawScreenRelative",
    "ShakeScreen", "GetNarrativeDataValue", "GetRandomEligibleTextLines",
    "GenericScreenCloseFinishedPresentation", "NotifyOnInteractOrControlPressed",
    "UpdateTimerDependentTraits", "RandomSynchronize",
    "DebugPrint", "HideAllUseButtons", "ShowAllUseButtons", "GenericScreenOpenStartPresentation",
    "GenericScreenClosePresentation", "StartHideAfterDelayThread", "CheckQuestStatus",
    "HideTopMenuScreenTooltips", "ModifyTextBox", "ClearUseTarget", "InvalidateCheckpoint",
    "AltAspectRatioFramesShow", "AltAspectRatioFramesHide", "LoadVoiceBanks",
    "SetAlpha", "RemoveScreenEdgeIndicator", "RecordConsumableItem", "SetAnimation",
    "SetThingProperty", "UseableOn", "ToggleControl", "SetPlayerPhasing",
    "SetPlayerUnphasing", "TalentScreenCloseFinishedPresentation", "ShowTraitTrayScreen",
    "SpellDropInteractPresentationEnd", "UpdateTalentButtonsPresentation", "CreateTextBox",
    "CreateTextBoxWithFormat", "SetInteractProperty", "AttachLua", "TeleportCursor",
    "CreateAnimation", "OpenUpgradeChoiceMenuPresentation", "BoonInteractPresentationEnd",
    "OpenSpellScreenPresentation", "SetTraitTextData", "killTaggedThreads", "CheckObjectiveSet",
    "UseHeroTraitsWithValue", "AngleTowardTarget", "GodLootPickupPresentation", "RemoveStoreItem",
    "HandleCharonPurchase", "UpdateTraitSummary", "HideTraitUI", "HideMoneyUI", "HideRerollUI",
    "HideResourceUIs", "HideManaMeter", "HideHealthUI", "HideAmmoUI", "HideDaggerUI",
    "HideAxeUI", "HideLobUI", "HideSuitUI", "ShowManaMeter", "ShowAmmoUI", "ShowAxeUI",
    "ShowSuitUI", "ShowLobUI", "ShowDaggerUI", "ShowHealthUI", "ShowTraitUI",
    "ShowResourceUIs", "ShowObjectivesUI", "HideAfterDelay", "CreateTalentLink",
    "SetUnitProperty", "SetScale", "Flash", "StopAnimation", "HighlightTalentButton",
    "TalentScreenSelectPresentation", "TalentScreenOpenPresentation", "OpenTalentScreenPresentation",
    "UpgradeChoiceScreenOpenStartPresentation", "UpgradeChoiceScreenOpenEndPresentation",
    "HandleUpgradeChoiceSelection", "SetWeaponProperty", "RemoveFromGroup", "AddToGroup",
    "SetColor", "Move", "Stop", "Halt", "EndAutoLock", "ToggleMove", "UpdateRerollUI",
    "SetPlayerVulnerablePresentation", "DestroyTextBox", "RerollBoonLoot",
  }) do
    fx.g[name] = empty
  end
  fx.g.HideObjectivesUI = function(flag) fx.g.MapState.ObjectiveUIHide[flag] = true end
  fx.g.HasResourceCost = function() return false end
  fx.g.HasResources = function(cost) return fx.g.GameState.Resources.Money >= ((cost and cost.Money) or 0) end
  fx.g.SpendResources = function(cost)
    fx.g.GameState.Resources.Money = fx.g.GameState.Resources.Money - ((cost and cost.Money) or 0)
  end
  fx.g.GetProcessedTraitData = function(args)
    return deepCopy(fx.g.TraitData[args.TraitName] or { Name = args.TraitName })
  end
  fx.g.GetTraitTooltip = function(td) return td.Name end
  fx.g.HasActiveQuestForName = function() return false end
  fx.g.IsGameStateEligible = function() return true end
  fx.g.wait = function() coroutine.yield("wait") end

  local configValues = {}
  fx.g.SetConfigOption = function(v)
    if type(v) == "table" and v.Name ~= nil then
      configValues[v.Name] = v.Value
    end
  end
  fx.g.TableLength = function(t)
    local n = 0
    for _ in pairs(t or {}) do n = n + 1 end
    return n
  end
  fx.g.MergeTables = function() return {} end

  local retailEnv = setmetatable(fx.g, { __index = _G })
  local function loadRetailNav(file)
    local f = assert(io.open(SCRIPTS_DIR .. "/" .. file, "r"))
    local data = f:read("*a")
    f:close()
    local tblSrc = assert(data:match("GamepadNavigation%s*=%s*(%b{})"), "missing GamepadNavigation in " .. file)
    return assert(load("return " .. tblSrc, "retail-nav-" .. file, "t", retailEnv))()
  end

  fx.g.ScreenData = {
    TalentScreen = {
      Name = "TalentScreen",
      BlockExitsReady = true,
      DefaultTalentScale = 1,
      Components = {},
      ComponentData = {},
      GamepadNavigation = loadRetailNav("TalentScreenData.lua"),
    },
    SpellScreen = {
      Name = "SpellScreen",
      BlockExitsReady = true,
      StartX = 0,
      StartY = 0,
      SpacerY = 100,
      StripRequirements = true,
      Components = { TitleText = { Id = 10 } },
      ComponentData = {},
    },
    UpgradeChoice = {
      Name = "UpgradeChoice",
      BlockExitsReady = true,
      Components = { ShopBackgroundGradient = { Id = 111 }, TitleText = { Id = 112 } },
      ComponentData = { OlympusBackground = {} },
      GamepadNavigation = loadRetailNav("UpgradeChoiceData.lua"),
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
  }
  for _, name in ipairs({
    "TitleText", "SpellIcon", "SpellFrame", "SpellText", "SpellDescription",
    "CloseButton", "TalentPointText", "TalentPin", "TalentHover", "BackgroundImage",
  }) do
    fx.g.ScreenData.TalentScreen.Components[name] = { Id = (name == "TalentPointText") and 107 or 1 }
  end

  local nextCompId = 8000
  fx.g.CreateScreenComponent = function(t)
    local v = shallowCopy(t or {})
    nextCompId = nextCompId + 1
    v.Id = nextCompId
    return v
  end
  fx.g.CreateScreenFromData = function(sc)
    sc.Components = sc.Components or {}
    local template = fx.g.ScreenData[sc.Name]
    if type(template) == "table" and type(template.Components) == "table" then
      for k, v in pairs(template.Components) do
        sc.Components[k] = sc.Components[k] or { Id = v.Id }
      end
    end
    fx.g.SetGamepadNavigation(sc)
  end
  fx.g.CreateBoonLootButtons = function(s)
    s.Components.PurchaseButton1 = {
      Id = 113,
      OnPressedFunctionName = "HandleUpgradeChoiceSelection",
      Group = "Combat_Menu",
    }
  end
  fx.g.CreateTalentTreeIcons = function(s)
    local talents = fx.g.CurrentRun.Hero.SlottedSpell.Talents
    for col, column in ipairs(talents) do
      for row, node in pairs(column) do
        s.Components["TalentObject" .. col .. "_" .. row] = {
          Id = 10 * col + row,
          Data = node,
          TalentRow = row,
          TalentColumn = col,
          LinkObjects = {},
        }
      end
    end
  end
  fx.g.GetAllIds = function() return { 901, 902 } end
  fx.g.GetTraitFrame = function() return "Frame" end
  fx.g.SpawnObstacle = function() return 55 end
  fx.g.CreateScreenObstacle = function() return 44 end
  fx.g.HasRoomRequiredObject = function() return false end
  fx.g.ConcatTableValues = function(dst, src)
    if type(src) == "table" then
      for _, v in ipairs(src) do dst[#dst + 1] = v end
    end
  end
  fx.g.UnlockRoomExits = function(_, room) room.ExitsUnlocked = true end
  fx.g.HeroHasTrait = function() return false end
  fx.g.GetHeroTrait = function(name) return { Name = name, Icon = "Icon" } end
  fx.g.CreateTalentTree = function()
    return {
      [1] = {
        [1] = { Name = "TalentNode1", Rarity = "Common" },
        [2] = { Name = "TalentNode2", Rarity = "Common" },
      },
      [2] = {
        [1] = { Name = "TalentNode3", Rarity = "Rare", LinkFrom = { 1 } },
      },
    }
  end
  fx.g.CurrentRun.Hero.SlottedSpell = {
    Name = "SpellTimeSlow",
    TraitName = "SpellTimeSlowTrait",
    Talents = fx.g.CreateTalentTree(),
  }

  for _, item in ipairs({
    { "Main.lua", "waitUnmodified" },
    { "Main.lua", "waitUntil" },
    { "Main.lua", "resume" },
    { "UtilityLogic.lua", "RemoveValueAndCollapse" },
    { "HUDLogic.lua", "UnblockCombatUI" },
    { "HUDLogic.lua", "ShowCombatUI" },
    { "HUDLogic.lua", "HideCombatUI" },
    { "UILogic.lua", "AreScreensActive" },
    { "UILogic.lua", "OnScreenOpened" },
    { "UILogic.lua", "IsScreenOpen" },
    { "UILogic.lua", "GetTopScreen" },
    { "UILogic.lua", "OnScreenCloseStarted" },
    { "UILogic.lua", "OnScreenCloseFinished" },
    { "UILogic.lua", "HandleScreenInput" },
    { "UILogic.lua", "CloseScreen" },
    { "UILogic.lua", "EnableGamepadCursor" },
    { "UILogic.lua", "DisableGamepadCursor" },
    { "UILogic.lua", "ZeroMouseTether" },
    { "UILogic.lua", "UnzeroMouseTether" },
    { "UILogic.lua", "SetGamepadNavigation" },
    { "UILogic.lua", "FreezePlayerUnit" },
    { "UILogic.lua", "UnfreezePlayerUnit" },
    { "InteractLogic.lua", "ClearCombatControlBlock" },
    { "InteractLogic.lua", "ToggleCombatControl" },
    { "InteractLogic.lua", "TogglePlayerMove" },
    { "InteractLogic.lua", "AddControlBlock" },
    { "InteractLogic.lua", "RemoveControlBlock" },
    { "InteractLogic.lua", "UseConsumableItem" },
    { "InteractLogic.lua", "HandleLootPickup" },
    { "InteractLogic.lua", "UseLoot" },
    { "InteractPresentation.lua", "PlayInteractAnimation" },
    { "RunLogic.lua", "AddTimerBlock" },
    { "RunLogic.lua", "RemoveTimerBlock" },
    { "RunLogic.lua", "HasTimerBlock" },
    { "RoomLogic.lua", "CheckRoomExitsReady" },
    { "CombatLogic.lua", "SetPlayerInvulnerable" },
    { "CombatLogic.lua", "SetPlayerVulnerable" },
    { "CombatLogic.lua", "AddPlayerImmuneToForce" },
    { "CombatLogic.lua", "RemovePlayerImmuneToForce" },
    { "SpellLogic.lua", "UpdateTalentPointInvestedCache" },
    { "EventPresentation.lua", "LootPickupPresentation" },
    { "RoomPresentation.lua", "BoonInteractPresentation" },
    { "RoomPresentation.lua", "ConsumableUsedPresentation" },
    { "SpellScreenLogic.lua", "OpenSpellScreen" },
    { "SpellScreenLogic.lua", "GetEligibleSpells" },
    { "SpellScreenLogic.lua", "CreateSpellButtons" },
    { "TalentScreenLogic.lua", "OpenTalentScreen" },
    { "TalentScreenLogic.lua", "UpdateTalentButtons" },
    { "TalentScreenLogic.lua", "UpdateAdditionalTalentPointButton" },
    { "TalentScreenLogic.lua", "RecreateTalentTree" },
    { "TalentScreenLogic.lua", "LeaveTalentTree" },
    { "TalentScreenLogic.lua", "TryCloseTalentTree" },
    { "TalentScreenLogic.lua", "OnTalentPressed" },
    { "UpgradeChoiceLogic.lua", "OpenUpgradeChoiceMenu" },
    { "UpgradeChoiceLogic.lua", "CloseUpgradeChoiceScreen" },
  }) do
    loadRetailFunction(item[1], item[2], retailEnv)
  end

  local session = Session.new("serve", 4)
  local game = Game.new(session)
  game.map = "F_Combat01"
  game.roomLoad = {
    room = fx.g.CurrentRun.CurrentRoom, name = "F_Combat01", generation = 1,
    mapState = fx.g.SessionMapState, run = fx.g.CurrentRun, encounters = {}, encounterSerial = 0, id = 1,
  }
  game:InstallHooks()
  assert(SeatContext.install(game:SeatContext(), fx.g))

  local now = 10.0
  local clock = function() return now end
  local pipe = makeSteamPipe()
  local server = assert(Server.liveSteam(pipe.serverApi, 0, game, clock))
  local _, c1 = pipe.connectClient("76561198000994001", SteamTransport, clock)
  c1:send(Messages.hello("Alice", nil, 2, nil, BinWire.VERSION)); c1:flush()
  local _, c2 = pipe.connectClient("76561198000994002", SteamTransport, clock)
  c2:send(Messages.hello("Bob", nil, 2, nil, BinWire.VERSION)); c2:flush()
  local _, c3 = pipe.connectClient("76561198000994003", SteamTransport, clock)
  c3:send(Messages.hello("Carol", nil, 2, nil, BinWire.VERSION)); c3:flush()
  server:step(); c1:drain(); c2:drain(); c3:drain()

  local hero2 = deepCopy(fx.g.CurrentRun.Hero)
  hero2.ObjectId = 1000002
  hero2.Name = "_GuestHero2"
  hero2.HeroTraitValuesCache = {}
  fx.registerGuestHero(game, 2, hero2, 110, 200)

  local hero3 = deepCopy(fx.g.CurrentRun.Hero)
  hero3.ObjectId = 1000003
  hero3.Name = "_GuestHero3"
  hero3.HeroTraitValuesCache = {}
  fx.registerGuestHero(game, 3, hero3, 120, 200)
  game:RefreshSeatContext()

  local function stepCo(co)
    return SeatContext.onResume(game:SeatContext(), fx.g, function(th) return coroutine.resume(th) end, false, co, {}, nil)
  end
  local function advanceToEvent(co, eventName)
    for _ = 1, 20 do
      local okStep, tag = stepCo(co)
      assert(okStep, tostring(tag))
      if type(tag) == "table" and tag.event == eventName then return true end
      if coroutine.status(co) == "dead" then return false end
    end
    error("coroutine did not reach " .. tostring(eventName))
  end
  local function drainCo(co)
    for _ = 1, 20 do
      if coroutine.status(co) == "dead" then return end
      local okStep, err = stepCo(co)
      assert(okStep, tostring(err))
    end
    error("coroutine did not exit cleanly")
  end
  local function openTalentFor(seat, id)
    return coroutine.create(function()
      game:InSeatContext(seat, function()
        fx.g.OpenTalentScreen({}, { Name = "MinorTalentDrop", ObjectId = id, AddTalentPoints = 1 })
      end)
    end)
  end
  local function openBoonFor(seat)
    local co = coroutine.create(function()
      game:InSeatContext(seat, fx.g.OpenUpgradeChoiceMenu, { Name = "ZeusUpgrade" }, {})
    end)
    assert(advanceToEvent(co, "ScreenInputUpgradeChoice"), "boon screen reached input loop")
    return co, assert(fx.g.ActiveScreens.UpgradeChoice)
  end
  local function seatTalentBlocked(s)
    local b = game:SeatStockBlocks(s)
    return b and b.reasons and b.reasons["stock:TalentScreen"] == true or false
  end

  local room = fx.g.CurrentRun.CurrentRoom

  -- 13a. Astra R14 Major #1 (r14_paid_same): same-seat ReadOnly inspection + paid MinorTalentDrop
  --      retains Seat 1's movement/input lock until inspection closes, while Seat 2 unblocks independently.
  do
    game:SeatHero(1).SlottedSpell.Talents = fx.g.CreateTalentTree()
    game:SeatHero(2).SlottedSpell.Talents = fx.g.CreateTalentTree()
    fx.g.CurrentRun.NumTalentPoints = 0
    fx.g.CurrentRun.InvestedTalentPoints = 0
    room.ExitsUnlocked = false

    local inspect = coroutine.create(function()
      game:InSeatContext(1, fx.g.OpenTalentScreen, { ReadOnly = true })
    end)
    assert(advanceToEvent(inspect, "ScreenInputTalentScreen"), "13a: Seat 1 ReadOnly opened")
    local ro = assert(fx.g.ActiveScreens.TalentScreen)
    eq(ro.ReadOnly, true, "13a: ro is ReadOnly")
    eq(seatTalentBlocked(1), true, "13a: Seat 1 blocked on ReadOnly open")

    local co2 = openTalentFor(2, 7012)
    assert(advanceToEvent(co2, "ScreenInputTalentScreen"), "13a: Seat 2 TalentScreen opened")
    eq(seatTalentBlocked(2), true, "13a: Seat 2 blocked while open")

    fx.positions[7011] = { X = 105, Y = 200 }
    fx.g.MapState.ActiveObstacles[7011] = {
      ObjectId = 7011,
      Name = "MinorTalentDrop",
      OnUsedFunctionName = "UseConsumableItem",
      UseFunctionName = "OpenTalentScreen",
      UseFunctionArgs = {},
      ResourceCosts = { Money = 60 },
      AddTalentPoints = 1,
    }
    local reward = coroutine.create(function()
      game:UseCommand({ "use", "1", "7011" })
    end)
    assert(advanceToEvent(reward, "ScreenInputTalentScreen"), "13a: Seat 1 paid TalentScreen opened")
    ok(fx.g.ActiveScreens.TalentScreen ~= ro, "13a: paid drop pushed distinct TalentScreen above ReadOnly")

    -- Seat 2 finishes its own TalentScreen -> Seat 2 unblocks immediately while Seat 1 stays blocked!
    c2:send(Messages.eTalentInvest(Messages.env(2, 1, 1, 0, server.tick, now), { opToken = 1509, col = 1, row = 1 }), { lane = NetBudget.LANE_EVENT })
    c2:flush()
    now = now + NetBudget.SIM_DT; server:step(); drainCo(co2)
    eq(seatTalentBlocked(2), false, "13a: different seat (Seat 2) unblocked independently")
    eq(seatTalentBlocked(1), true, "13a: Seat 1 remains blocked")

    -- Seat 1 finishes its paid MinorTalentDrop over network while ReadOnly inspection is STILL open!
    c1:send(Messages.eTalentInvest(Messages.env(1, 1, 1, 0, server.tick, now), { opToken = 1510, col = 1, row = 1 }), { lane = NetBudget.LANE_EVENT })
    c1:flush()
    now = now + NetBudget.SIM_DT; server:step(); drainCo(reward)
    now = now + NetBudget.SIM_DT; server:step()

    eq(game:SeatHero(1).SlottedSpell.Talents[1][1].Invested, true, "13a: Seat 1 invested node 1_1")
    eq(fx.g.GetTopScreen(), ro, "13a: ReadOnly inspection restored to top")
    eq(ro.KeepOpen, true, "13a: ReadOnly inspection still KeepOpen")
    eq(seatTalentBlocked(1), true, "13a: Seat 1 retains input lock while ReadOnly inspection stays open")
    eq(fx.g.SessionMapState.PlayerMoveBlocks.TalentScreen, true, "13a: engine PlayerMoveBlocks.TalentScreen retained for Seat 1")

    local adj = server:ensureAdjudicate()
    local st1 = assert(adj:getSeat(1))
    local walkPose = Messages.ePose(
      Messages.env(1, st1.seatGen, adj.roomInst, st1.tpEpoch, server.tick, now),
      { x = st1.pose.x + adj.poseBaseTol + 1, y = st1.pose.y, z = 0, vx = 0, vy = 0, vz = 0, aimAngle = 0, mode = "walk", ackSnapTick = 0 }
    )
    local blockedOutcome = adj:handlePose(walkPose, server.tick + 1)
    eq(blockedOutcome.accepted, false, "13a: authority walk rejected while Seat 1 inspection remains open")
    eq(blockedOutcome.reason, "move_blocked", "13a: rejection reason == move_blocked")

    -- Now close Seat 1's remaining ReadOnly inspection -> Seat 1 cleanly unblocks and walks!
    drainCo(coroutine.create(function()
      game:InSeatContext(1, fx.g.LeaveTalentTree, ro)
    end))
    drainCo(inspect)
    now = now + NetBudget.SIM_DT; server:step()

    eq(fx.g.ActiveScreens.TalentScreen, nil, "13a: ActiveScreens.TalentScreen nil after inspection closes")
    eq(seatTalentBlocked(1), false, "13a: Seat 1 unblocked once last TalentScreen closes")
    eq(fx.g.SessionMapState.PlayerMoveBlocks.TalentScreen, nil, "13a: engine PlayerMoveBlocks.TalentScreen cleared")
    local walkPoseAfter = Messages.ePose(
      Messages.env(1, st1.seatGen, adj.roomInst, st1.tpEpoch, server.tick, now),
      { x = st1.pose.x + adj.poseBaseTol + 1, y = st1.pose.y, z = 0, vx = 0, vy = 0, vz = 0, aimAngle = 0, mode = "walk", ackSnapTick = 0 }
    )
    local openOutcome = adj:handlePose(walkPoseAfter, server.tick + 1)
    eq(openOutcome.accepted, true, ("13a: authority walk accepted after Seat 1 inspection closes (reason=%s)"):format(tostring(openOutcome.reason)))
    eq(room.ExitsUnlocked, true, "13a: room exits unlocked once Seat 1 inspection closes")
  end

  -- 13b. Astra R14 Major #2 (r14_hud): SpellScreen & TalentScreen over UpgradeChoice always release
  --      their own CombatUIHide/ObjectiveUIHide flags without prematurely showing HUD.
  do
    fx.g.MapState.CombatUIHide = {}
    fx.g.MapState.ObjectiveUIHide = {}
    fx.g.ShowingCombatUI = nil
    fx.g.SessionMapState.SelectedSpells = { "SpellTimeSlow", "SpellLaser", "SpellMeteor" }
    game:SeatHero(1).SlottedSpell = nil
    room.ExitsUnlocked = false

    local boonCo, boon = openBoonFor(2)
    eq(fx.g.MapState.CombatUIHide.UpgradeChoice, true, "13b: UpgradeChoice hid CombatUI")

    local spellCo = coroutine.create(function()
      game:InSeatContext(1, fx.g.OpenSpellScreen, { Name = "SpellDrop", ObjectId = 111, StripRequirements = true }, {})
    end)
    assert(advanceToEvent(spellCo, "ScreenInputSpellScreen"), "13b: SpellScreen opened above UpgradeChoice")
    eq(fx.g.MapState.CombatUIHide.SpellScreen, true, "13b: SpellScreen set CombatUIHide.SpellScreen")
    eq(fx.g.MapState.ObjectiveUIHide.SpellScreen, true, "13b: SpellScreen set ObjectiveUIHide.SpellScreen")

    c1:send(Messages.eSpellChoose(Messages.env(1, 1, 1, 0, server.tick, now), { opToken = 1520, spellIdx = 1 }), { lane = NetBudget.LANE_EVENT })
    c1:flush()
    now = now + NetBudget.SIM_DT; server:step(); drainCo(spellCo)

    eq(game:SeatHero(1).SlottedSpell.Name, "SpellTimeSlow", "13b: Seat 1 claimed SpellTimeSlow")
    eq(fx.g.ActiveScreens.SpellScreen, nil, "13b: SpellScreen detached")
    eq(fx.g.MapState.CombatUIHide.SpellScreen, nil, "13b: SpellScreen released CombatUIHide.SpellScreen immediately")
    eq(fx.g.MapState.ObjectiveUIHide.SpellScreen, nil, "13b: SpellScreen released ObjectiveUIHide.SpellScreen immediately")
    eq(fx.g.MapState.CombatUIHide.UpgradeChoice, true, "13b: UpgradeChoice still holds CombatUIHide.UpgradeChoice")
    ok(fx.g.ShowingCombatUI ~= true, "13b: HUD stays hidden while UpgradeChoice remains open")

    -- Also verify TalentScreen closing over UpgradeChoice releases its own CombatUIHide.TalentScreen flag!
    game:SeatHero(1).SlottedSpell.Talents = fx.g.CreateTalentTree()
    fx.g.CurrentRun.NumTalentPoints = 0
    local talCo = openTalentFor(1, 112)
    assert(advanceToEvent(talCo, "ScreenInputTalentScreen"), "13b: TalentScreen opened above UpgradeChoice")
    eq(fx.g.MapState.CombatUIHide.TalentScreen, true, "13b: TalentScreen set CombatUIHide.TalentScreen")
    c1:send(Messages.eTalentInvest(Messages.env(1, 1, 1, 0, server.tick, now), { opToken = 1521, col = 1, row = 1 }), { lane = NetBudget.LANE_EVENT })
    c1:flush()
    now = now + NetBudget.SIM_DT; server:step(); drainCo(talCo)
    eq(fx.g.MapState.CombatUIHide.TalentScreen, nil, "13b: TalentScreen released CombatUIHide.TalentScreen")
    eq(fx.g.MapState.ObjectiveUIHide.TalentScreen, nil, "13b: TalentScreen released ObjectiveUIHide.TalentScreen")
    ok(fx.g.ShowingCombatUI ~= true, "13b: HUD still hidden while UpgradeChoice remains open")

    drainCo(coroutine.create(function()
      game:InSeatContext(2, fx.g.CloseUpgradeChoiceScreen, boon, { LootData = {} })
    end))
    drainCo(boonCo)

    eq(#fx.g.ActiveScreenOrder, 0, "13b: ActiveScreenOrder empty after both close")
    eq(next(fx.g.ActiveScreens), nil, "13b: ActiveScreens empty after both close")
    fx.g.ShowCombatUI("AutoHide")
    eq(fx.g.MapState.CombatUIHide.SpellScreen, nil, "13b: CombatUIHide.SpellScreen nil")
    eq(fx.g.MapState.CombatUIHide.TalentScreen, nil, "13b: CombatUIHide.TalentScreen nil")
    eq(fx.g.MapState.CombatUIHide.UpgradeChoice, nil, "13b: CombatUIHide.UpgradeChoice nil")
    eq(fx.g.MapState.ObjectiveUIHide.SpellScreen, nil, "13b: ObjectiveUIHide.SpellScreen nil")
    eq(fx.g.ShowingCombatUI, true, "13b: ShowingCombatUI restored to true once all menus closed")
  end

  -- 13c. Astra R14 Major #3 (r14_retail_boons): two concurrent UpgradeChoice screens restore
  --      surviving UpgradeChoice into ActiveScreens (with cursor/timer/nav) before retryPendingExitUnlock,
  --      so exits wait until BOTH boon screens close.
  do
    game:SeatHero(3).SlottedSpell.Talents = fx.g.CreateTalentTree()
    fx.g.CurrentRun.NumTalentPoints = 0
    fx.g.CurrentRun.InvestedTalentPoints = 0
    fx.g.ScreenState = {}
    fx.g.ActiveEnemies = {}
    fx.g.LootObjects = {}
    fx.g.CurrentRun.LootTypeHistory = {}
    fx.g.CurrentRun.LootBiomeRecord = {}
    room.ExitsUnlocked = false

    local function useLootFor(seat, id)
      return coroutine.create(function()
        game:InSeatContext(seat, function()
          fx.g.UseLoot({ Name = "ZeusUpgrade", GodLoot = true, ObjectId = id }, {}, fx.g.CurrentRun.Hero)
        end)
      end)
    end

    local co2 = useLootFor(2, 201)
    local ok2, tag2 = stepCo(co2); assert(ok2, tostring(tag2)); eq(fx.g.AreScreensActive(), false, "13c: co2 paused before screen")
    local co1 = useLootFor(1, 202)
    local ok1, tag1 = stepCo(co1); assert(ok1, tostring(tag1)); eq(fx.g.AreScreensActive(), false, "13c: co1 paused before screen")
    local talentCo = openTalentFor(3, 109)
    assert(advanceToEvent(talentCo, "ScreenInputTalentScreen"), "13c: Seat 3 TalentScreen opened")
    assert(advanceToEvent(co2, "ScreenInputUpgradeChoice"), "13c: Seat 2 lower UpgradeChoice opened")
    local lower = assert(fx.g.ActiveScreens.UpgradeChoice)
    assert(advanceToEvent(co1, "ScreenInputUpgradeChoice"), "13c: Seat 1 upper UpgradeChoice opened")
    local upper = assert(fx.g.ActiveScreens.UpgradeChoice)
    ok(upper ~= lower, "13c: distinct UpgradeChoice screen instances")
    eq(fx.g.GetTopScreen(), upper, "13c: upper UpgradeChoice is top screen")
    eq(fx.g.CheckRoomExitsReady(room), false, "13c: exits blocked while screens open")

    c3:send(Messages.eTalentInvest(Messages.env(3, 1, 1, 0, server.tick, now), { opToken = 1530, col = 1, row = 1 }), { lane = NetBudget.LANE_EVENT })
    c3:flush()
    now = now + NetBudget.SIM_DT; server:step(); drainCo(talentCo)
    eq(game._pendingExitUnlockRoom, room, "13c: deferred exit unlock queued after TalentScreen closed")
    eq(room.ExitsUnlocked, false, "13c: exits still locked while two UpgradeChoice screens remain")

    -- Close Seat 1's upper UpgradeChoice -> Seat 2's lower UpgradeChoice MUST be restored into ActiveScreens!
    drainCo(coroutine.create(function()
      game:InSeatContext(1, fx.g.CloseUpgradeChoiceScreen, upper, { LootData = {} })
    end))
    drainCo(co1)

    eq(lower.KeepOpen, true, "13c: surviving lower UpgradeChoice still KeepOpen")
    eq(table.concat(fx.g.ActiveScreenOrder, ","), "UpgradeChoice", "13c: ActiveScreenOrder retains UpgradeChoice")
    eq(fx.g.ActiveScreens.UpgradeChoice, lower, "13c: surviving lower UpgradeChoice restored into ActiveScreens.UpgradeChoice")
    eq(fx.g.GetTopScreen(), lower, "13c: GetTopScreen() returns surviving lower UpgradeChoice")
    eq(fx.g.CheckRoomExitsReady(room), false, "13c: CheckRoomExitsReady stays false while lower UpgradeChoice is open")
    eq(room.ExitsUnlocked, false, "13c: deferred room exit unlock waits for lower UpgradeChoice")
    eq(fx.g.GamepadCursorRequests.UpgradeChoice, "UpgradeChoice", "13c: surviving UpgradeChoice retains gamepad cursor request")
    eq(fx.g.HasTimerBlock(fx.g.CurrentRun), true, "13c: surviving UpgradeChoice retains timer block")
    eq(configValues.FreeFormSelectStepDistance, 8, "13c: surviving UpgradeChoice retains retail gamepad step == 8")
    eq(configValues.FreeFormSelectWrapY, true, "13c: surviving UpgradeChoice retains retail WrapY == true")
    eq(configValues.ZeroMouseTether, true, "13c: surviving UpgradeChoice retains ZeroMouseTether == true")

    -- Close Seat 2's lower UpgradeChoice -> ActiveScreens empties and deferred exit unlock fires!
    drainCo(coroutine.create(function()
      game:InSeatContext(2, fx.g.CloseUpgradeChoiceScreen, lower, { LootData = {} })
    end))
    drainCo(co2)

    eq(fx.g.ActiveScreens.UpgradeChoice, nil, "13c: ActiveScreens.UpgradeChoice nil after second boon closes")
    eq(#fx.g.ActiveScreenOrder, 0, "13c: ActiveScreenOrder empty after second boon closes")
    eq(fx.g.CheckRoomExitsReady(room), true, "13c: CheckRoomExitsReady true after second boon closes")
    eq(room.ExitsUnlocked, true, "13c: deferred room exits unlocked once second boon closes")
  end
end)

-- ============================================================================
-- Test 14: Astra R15 & Opus R15 Closure — Stacked SpellScreen Lifecycle,
--          UpgradeChoice Anchor/HUD Preservation, Same-Seat SpellScreen Lock,
--          and Unresolved-Seat Freeze No-Op Guard
--   14a. Blocker #1 (r15_scheduler): two seats use paid SpellDrop during retail
--        pickup presentation -> both SpellScreens record sourceIsScreen=true via
--        per-coroutine _inFlightSpellByCo -> claiming lower then upper closes
--        both screens, drains both input listeners, clears protections & unlocks exits.
--   14b. Major #2 & Minor #4 (r15_tray): closing upper UpgradeChoice preserves
--        ScreenAnchors.ChoiceScreen, CombatUIHide.UpgradeChoice & ObjectiveUIHide.UpgradeChoice
--        (ShowingCombatUI stays hidden); opening & closing retail TraitTrayScreen on
--        surviving boon succeeds with zero errors; closing lower boon reveals HUD & exits.
--   14c. Major #3 (r15_same_spell): same seat opens two overlapping SpellScreens ->
--        claiming foreground screen keeps remaining SpellScreen top with KeepOpen=true,
--        retains hero Untargetable/Invulnerable/ImmuneToForce + authority move_blocked,
--        promotes surviving seatSpellOffers[1], and claiming remaining screen cleanly
--        releases freeze/protections & unlocks exits.
--   14d. Opus R15 Minor guard: unresolved owner seat on surviving TalentScreen/SpellScreen
--        never invokes FreezePlayerUnit in an unknown seat context (strict no-op).
-- ============================================================================
runTest("14. Astra R15 & Opus R15 Closure: stacked SpellScreen close/lock/offer promotion, UpgradeChoice anchor/HUD & TraitTray, and unresolved-seat freeze no-op", function()
  local fx = makeEnv()
  local Session = fx.env.import("protocol/session.lua")
  local Game = fx.env.import("hack/game.lua")
  local Server = fx.env.import("authority/server.lua")
  local SeatContext = fx.env.import("hack/seat_context.lua")
  local Messages = fx.env.import("protocol/messages.lua")
  local NetBudget = fx.env.import("protocol/net_budget.lua")
  local SteamTransport = fx.env.import("net/steam_transport.lua")
  local BinWire = fx.env.import("protocol/bin_wire.lua")

  local function empty() end
  fx.g.SessionMapState.PlayerMoveBlocks = {}
  fx.g.SessionMapState.PlayerControlBlocks = {}
  fx.g.SessionMapState.AllTalentsInvested = false
  fx.g.SessionMapState.WeaponsDisabled = false
  fx.g.SessionMapState.ElapsedTimeMultiplierIgnores = {}
  fx.g.SessionMapState.PresentationQueue = {}
  fx.g.FrameState = {}
  fx.g.ActiveScreenOrder = {}
  fx.g.GamepadCursorRequests = {}
  fx.g.GamepadNavigationDefaults = {
    "FreeFormSelectStepDistance",
    "FreeFormSelectWrapY",
    "ExclusiveInteractGroup",
  }
  fx.g.GameState.ScreensViewed = {}
  fx.g.GameState.Resources = { Money = 200 }
  fx.g.CurrentRun.ScreenViewRecord = {}
  fx.g.CurrentRun.ActiveBounty = nil
  fx.g.CurrentRun.BlockTimerFlags = {}
  fx.g.CurrentRun.CurrentRoom.ActiveEncounters = {}
  fx.g.CurrentRun.CurrentRoom.ExitsUnlocked = false
  fx.g.CurrentRun.Hero.HeroTraitValuesCache = {}
  fx.g.CurrentRun.Hero.ImmuneToForceFlags = {}
  fx.g.CurrentRun.Hero.InvulnerableFlags = {}
  fx.g.CurrentRun.Hero.UntargetableFlags = {}
  fx.g.UIData = { TalentMenuId = "TalentMenu", SpellMenuId = "SpellMenu", BoonMenuId = "BoonMenu", ZeroMouseFlags = {} }
  fx.g.ConfigOptionCache = { HUDOpacity = 1, ShowUIAnimations = true }
  fx.g.GlobalVoiceLines = {}
  fx.g.WeaponSets = { HeroAllWeapons = {}, HeroPrimaryWeapons = {}, HeroSecondaryWeapons = {} }
  fx.g.WeaponSetLookups = { HeroSecondaryWeaponsLinked = {} }
  fx.g.ScreenAnchors = {}
  fx.g.NotifyResultsTable = {}
  fx.g._events = {}
  fx.g.CombatUI = { AutoHideEnabled = false, HideThreadName = "auto" }
  fx.g.MapState.BlockTimerFlags = {}
  fx.g.MapState.EquippedWeapons = {}
  fx.g.MapState.CombatUIHide = {}
  fx.g.MapState.ObjectiveUIHide = {}
  fx.g.IsInputAllowed = function() return true end
  fx.g.GetComponentById = function() return nil end
  fx.g.GetComponentByHotkey = function() return nil end
  fx.g.HasExchangeOnLoot = function() return false end
  fx.g.HasHeroTraitValue = function() return false end
  fx.g.LootData = { ZeusUpgrade = { Name = "ZeusUpgrade", GodLoot = true } }
  fx.g.SpellData = {
    SpellTimeSlow = { Name = "SpellTimeSlow", TraitName = "SpellTimeSlowTrait", Talents = { Legendary = {} } },
    SpellLaser = { Name = "SpellLaser", TraitName = "SpellLaserTrait", Talents = { Legendary = {} } },
    SpellMeteor = { Name = "SpellMeteor", TraitName = "SpellMeteorTrait", Talents = { Legendary = {} } },
  }
  fx.g.TraitData = {
    SpellTimeSlowTrait = { Name = "SpellTimeSlowTrait", Icon = "IconTimeSlow" },
    SpellLaserTrait = { Name = "SpellLaserTrait", Icon = "IconLaser" },
    SpellMeteorTrait = { Name = "SpellMeteorTrait", Icon = "IconMeteor" },
    TalentNode1 = { Name = "TalentNode1", Icon = "IconNode1" },
    TalentNode2 = { Name = "TalentNode2", Icon = "IconNode2" },
    TalentNode3 = { Name = "TalentNode3", Icon = "IconNode3" },
  }
  fx.g.SpellTalentData = {
    InitialBonuses = {
      [1] = { Animation = "MoonPhase1", Text = "Bonus1", BonusPoints = 2 },
      [2] = { Animation = "MoonPhase2", Text = "Bonus2", BonusPoints = 1 },
      [3] = { Animation = "MoonPhase3", Text = "Bonus3", BonusPoints = 0 },
    },
    ServeDuoGameRequirements = {
      { PathTrue = { "GameState", "TextLinesRecord", "SeleneGrantsOlympianDuos01" } },
    },
  }
  fx.g.Color = { Transparent = { 0, 0, 0, 0 } }
  fx.g.ScreenCenterNativeOffsetX = 0
  fx.g.ScreenCenterNativeOffsetY = 0
  fx.g.DefaultControlGroups = { "Move", "Attack1", "Attack2", "Attack3", "Rush", "Use", "Shout" }
  fx.g.AllCombatControls = { "Attack1", "Attack2", "Attack3", "Rush", "Use", "Shout" }
  fx.g.MoveControls = { "Move" }
  for _, name in ipairs({
    "SetInvulnerable", "SetVulnerable", "Damage", "AddInputBlock", "RemoveInputBlock",
    "UpdateTalentContextualAction", "InvalidTalentActionPresentation", "StopSound",
    "SetThreadWait", "AdjustFullscreenBloom", "AdjustColorGrading", "DrawScreenRelative",
    "ShakeScreen", "GetNarrativeDataValue", "GetRandomEligibleTextLines",
    "GenericScreenCloseFinishedPresentation", "NotifyOnInteractOrControlPressed",
    "UpdateTimerDependentTraits", "RandomSynchronize",
    "DebugPrint", "HideAllUseButtons", "ShowAllUseButtons", "GenericScreenOpenStartPresentation",
    "GenericScreenClosePresentation", "StartHideAfterDelayThread", "CheckQuestStatus",
    "HideTopMenuScreenTooltips", "ModifyTextBox", "ClearUseTarget", "InvalidateCheckpoint",
    "AltAspectRatioFramesShow", "AltAspectRatioFramesHide", "LoadVoiceBanks",
    "SetAlpha", "RemoveScreenEdgeIndicator", "RecordConsumableItem", "SetAnimation",
    "SetThingProperty", "UseableOn", "ToggleControl", "SetPlayerPhasing",
    "SetPlayerUnphasing", "TalentScreenCloseFinishedPresentation",
    "SpellDropInteractPresentationEnd", "UpdateTalentButtonsPresentation", "CreateTextBox",
    "CreateTextBoxWithFormat", "SetInteractProperty", "AttachLua", "TeleportCursor",
    "CreateAnimation", "OpenUpgradeChoiceMenuPresentation", "BoonInteractPresentationEnd",
    "OpenSpellScreenPresentation", "SetTraitTextData", "killTaggedThreads", "CheckObjectiveSet",
    "UseHeroTraitsWithValue", "AngleTowardTarget", "GodLootPickupPresentation",
    "HandleCharonPurchase", "UpdateTraitSummary", "HideTraitUI", "HideMoneyUI", "HideRerollUI",
    "HideResourceUIs", "HideManaMeter", "HideHealthUI", "HideAmmoUI", "HideDaggerUI",
    "HideAxeUI", "HideLobUI", "HideSuitUI", "ShowManaMeter", "ShowAmmoUI", "ShowAxeUI",
    "ShowSuitUI", "ShowLobUI", "ShowDaggerUI", "ShowHealthUI", "ShowTraitUI",
    "ShowResourceUIs", "ShowObjectivesUI", "HideAfterDelay", "CreateTalentLink",
    "SetUnitProperty", "SetScale", "Flash", "StopAnimation", "HighlightTalentButton",
    "TalentScreenSelectPresentation", "TalentScreenOpenPresentation", "OpenTalentScreenPresentation",
    "UpgradeChoiceScreenOpenStartPresentation", "UpgradeChoiceScreenOpenEndPresentation",
    "HandleUpgradeChoiceSelection", "SetWeaponProperty", "RemoveFromGroup", "AddToGroup",
    "SetColor", "Move", "Stop", "Halt", "EndAutoLock", "ToggleMove", "UpdateRerollUI",
    "SetPlayerVulnerablePresentation", "DestroyTextBox", "RerollBoonLoot",
    "draw", "DoRumble", "DestroyOnDelay", "RecordUse", "TraitTrayScreenShowCategory",
    "MarkObjectiveComplete", "SetAdvancedTooltipMixing",
  }) do
    fx.g[name] = empty
  end
  fx.g.HideObjectivesUI = function(flag) fx.g.MapState.ObjectiveUIHide[flag] = true end
  fx.g.HasResources = function(cost) return fx.g.GameState.Resources.Money >= ((cost and cost.Money) or 0) end
  fx.g.SpendResources = function(cost)
    fx.g.GameState.Resources.Money = fx.g.GameState.Resources.Money - ((cost and cost.Money) or 0)
  end
  fx.g.GetProcessedTraitData = function(args)
    return deepCopy(fx.g.TraitData[args.TraitName] or { Name = args.TraitName })
  end
  fx.g.GetTraitTooltip = function(td) return td.Name end
  fx.g.HasActiveQuestForName = function() return false end
  fx.g.IsGameStateEligible = function() return true end
  fx.g.TableClear = function(t) for k in pairs(t) do t[k] = nil end end
  fx.g.RemoveFirstIndexValue = function(t) return table.remove(t, 1) end
  fx.g.TableLength = function(t)
    local n = 0
    for _ in pairs(t or {}) do n = n + 1 end
    return n
  end
  fx.g.MergeTables = function() return {} end
  fx.g.SetConfigOption = empty

  local retailEnv = setmetatable(fx.g, { __index = _G })
  local function loadRetailNav(file)
    local f = assert(io.open(SCRIPTS_DIR .. "/" .. file, "r"))
    local data = f:read("*a")
    f:close()
    local tblSrc = assert(data:match("GamepadNavigation%s*=%s*(%b{})"), "missing GamepadNavigation in " .. file)
    return assert(load("return " .. tblSrc, "retail-nav-" .. file, "t", retailEnv))()
  end

  fx.g.ScreenData = {
    TalentScreen = {
      Name = "TalentScreen",
      BlockExitsReady = true,
      DefaultTalentScale = 1,
      Components = {},
      ComponentData = {},
      GamepadNavigation = loadRetailNav("TalentScreenData.lua"),
    },
    SpellScreen = {
      Name = "SpellScreen",
      BlockExitsReady = true,
      StartX = 0,
      StartY = 0,
      SpacerY = 100,
      StripRequirements = true,
      Components = { TitleText = { Id = 10 } },
      ComponentData = {},
    },
    UpgradeChoice = {
      Name = "UpgradeChoice",
      BlockExitsReady = true,
      Components = { ShopBackgroundGradient = { Id = 111 }, TitleText = { Id = 112 } },
      ComponentData = { OlympusBackground = {} },
      GamepadNavigation = loadRetailNav("UpgradeChoiceData.lua"),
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
    TraitTrayScreen = {
      Name = "TraitTrayScreen",
      ItemCategories = {},
      Components = { InfoButton = { Id = 7 }, ScrollLeft = { Id = 8 }, ScrollRight = { Id = 9 } },
      ComponentData = {},
      Pins = {},
      Frames = {},
      HoverFrame = 17,
      BountyIconShiftX = 0,
    },
  }
  fx.g.HUDScreen = {
    SlottedTraitComponents = {},
    ActiveTraitComponents = {},
    Components = {
      DreamActive = { Id = 9, OffsetX = 0 },
      BountyActive = { Id = 10, OffsetX = 0 },
      WeaponSlotIcon = { Id = 11 },
      FamiliarSlotIcon = { Id = 12 },
    },
  }
  for _, name in ipairs({
    "TitleText", "SpellIcon", "SpellFrame", "SpellText", "SpellDescription",
    "CloseButton", "TalentPointText", "TalentPin", "TalentHover", "BackgroundImage",
  }) do
    fx.g.ScreenData.TalentScreen.Components[name] = { Id = (name == "TalentPointText") and 107 or 1 }
  end

  local nextCompId = 9000
  fx.g.CreateScreenComponent = function(t)
    local v = shallowCopy(t or {})
    nextCompId = nextCompId + 1
    v.Id = nextCompId
    return v
  end
  fx.g.CreateScreenFromData = function(sc)
    sc.Components = sc.Components or {}
    local template = fx.g.ScreenData[sc.Name]
    if type(template) == "table" and type(template.Components) == "table" then
      for k, v in pairs(template.Components) do
        sc.Components[k] = sc.Components[k] or { Id = v.Id }
      end
    end
    fx.g.SetGamepadNavigation(sc)
  end
  fx.g.CreateBoonLootButtons = function(s)
    s.Components.PurchaseButton1 = {
      Id = 113,
      OnPressedFunctionName = "HandleUpgradeChoiceSelection",
      Group = "Combat_Menu",
    }
  end
  fx.g.CreateTalentTreeIcons = function(s)
    local talents = fx.g.CurrentRun.Hero.SlottedSpell.Talents
    for col, column in ipairs(talents) do
      for row, node in pairs(column) do
        s.Components["TalentObject" .. col .. "_" .. row] = {
          Id = 10 * col + row,
          Data = node,
          TalentRow = row,
          TalentColumn = col,
          LinkObjects = {},
        }
      end
    end
  end
  fx.g.GetAllIds = function() return { 901, 902 } end
  fx.g.GetTraitFrame = function() return "Frame" end
  fx.g.SpawnObstacle = function() return 55 end
  fx.g.CreateScreenObstacle = function() return 44 end
  fx.g.HasRoomRequiredObject = function() return false end
  fx.g.ConcatTableValues = function(dst, src)
    if type(src) == "table" then
      for _, v in ipairs(src) do dst[#dst + 1] = v end
    end
  end
  fx.g.UnlockRoomExits = function(_, room) room.ExitsUnlocked = true end
  fx.g.HeroHasTrait = function() return false end
  fx.g.GetHeroTrait = function(name) return { Name = name, Icon = "Icon" } end
  fx.g.CreateTalentTree = function()
    return {
      [1] = {
        [1] = { Name = "TalentNode1", Rarity = "Common" },
        [2] = { Name = "TalentNode2", Rarity = "Common" },
      },
      [2] = {
        [1] = { Name = "TalentNode3", Rarity = "Rare", LinkFrom = { 1 } },
      },
    }
  end
  fx.g.CurrentRun.Hero.SlottedSpell = {
    Name = "SpellTimeSlow",
    TraitName = "SpellTimeSlowTrait",
    Talents = fx.g.CreateTalentTree(),
  }

  for _, item in ipairs({
    { "UtilityLogic.lua", "RemoveValueAndCollapse" },
    { "HUDLogic.lua", "UnblockCombatUI" },
    { "HUDLogic.lua", "ShowCombatUI" },
    { "HUDLogic.lua", "HideCombatUI" },
    { "UILogic.lua", "AreScreensActive" },
    { "UILogic.lua", "OnScreenOpened" },
    { "UILogic.lua", "IsScreenOpen" },
    { "UILogic.lua", "GetTopScreen" },
    { "UILogic.lua", "OnScreenCloseStarted" },
    { "UILogic.lua", "OnScreenCloseFinished" },
    { "UILogic.lua", "HandleScreenInput" },
    { "UILogic.lua", "CloseScreen" },
    { "UILogic.lua", "EnableGamepadCursor" },
    { "UILogic.lua", "DisableGamepadCursor" },
    { "UILogic.lua", "ZeroMouseTether" },
    { "UILogic.lua", "UnzeroMouseTether" },
    { "UILogic.lua", "SetGamepadNavigation" },
    { "UILogic.lua", "FreezePlayerUnit" },
    { "UILogic.lua", "UnfreezePlayerUnit" },
    { "InteractLogic.lua", "ClearCombatControlBlock" },
    { "InteractLogic.lua", "ToggleCombatControl" },
    { "InteractLogic.lua", "TogglePlayerMove" },
    { "InteractLogic.lua", "AddControlBlock" },
    { "InteractLogic.lua", "RemoveControlBlock" },
    { "InteractLogic.lua", "AddInteractBlock" },
    { "InteractLogic.lua", "RemoveInteractBlock" },
    { "InteractLogic.lua", "UseConsumableItem" },
    { "InteractLogic.lua", "HandleLootPickup" },
    { "InteractLogic.lua", "UseLoot" },
    { "InteractPresentation.lua", "PlayInteractAnimation" },
    { "InteractPresentation.lua", "RemoveInteractAnimationInputBlock" },
    { "ResourceLogic.lua", "HasResourceCost" },
    { "StoreLogic.lua", "RemoveStoreItem" },
    { "RunLogic.lua", "AddTimerBlock" },
    { "RunLogic.lua", "RemoveTimerBlock" },
    { "RunLogic.lua", "HasTimerBlock" },
    { "RoomLogic.lua", "CheckRoomExitsReady" },
    { "CombatLogic.lua", "SetPlayerInvulnerable" },
    { "CombatLogic.lua", "SetPlayerVulnerable" },
    { "CombatLogic.lua", "AddPlayerImmuneToForce" },
    { "CombatLogic.lua", "RemovePlayerImmuneToForce" },
    { "SpellLogic.lua", "UpdateTalentPointInvestedCache" },
    { "EventPresentation.lua", "LootPickupPresentation" },
    { "RoomPresentation.lua", "BoonInteractPresentation" },
    { "RoomPresentation.lua", "ConsumableUsedPresentation" },
    { "SpellScreenLogic.lua", "OpenSpellScreen" },
    { "SpellScreenLogic.lua", "GetEligibleSpells" },
    { "SpellScreenLogic.lua", "CreateSpellButtons" },
    { "TalentScreenLogic.lua", "OpenTalentScreen" },
    { "TalentScreenLogic.lua", "UpdateTalentButtons" },
    { "TalentScreenLogic.lua", "UpdateAdditionalTalentPointButton" },
    { "TalentScreenLogic.lua", "RecreateTalentTree" },
    { "TalentScreenLogic.lua", "LeaveTalentTree" },
    { "TalentScreenLogic.lua", "TryCloseTalentTree" },
    { "TalentScreenLogic.lua", "OnTalentPressed" },
    { "UpgradeChoiceLogic.lua", "OpenUpgradeChoiceMenu" },
    { "UpgradeChoiceLogic.lua", "CloseUpgradeChoiceScreen" },
    { "UpgradeChoiceLogic.lua", "UpgradeChoiceScreenOpenTraitTray" },
    { "UpgradeChoiceLogic.lua", "UpgradeChoiceScreenCloseTraitTray" },
    { "TraitTrayLogic.lua", "ShowTraitTrayScreen" },
    { "TraitTrayLogic.lua", "OpenTraitTrayScreen" },
    { "TraitTrayLogic.lua", "TraitTrayScreenClose" },
  }) do
    loadRetailFunction(item[1], item[2], retailEnv)
  end

  -- Load REAL retail Main.lua coroutine scheduler (thread / resume / update / notifyExistingWaiters).
  local mainFile = assert(io.open(SCRIPTS_DIR .. "/Main.lua", "r"))
  local mainSrc = mainFile:read("*a")
  mainFile:close()
  assert(load(mainSrc:sub(1, assert(mainSrc:find("function draw(", 1, true)) - 1), "retail-main-scheduler", "t", retailEnv))()
  fx.g.thread(function() end)

  local session = Session.new("serve", 4)
  local game = Game.new(session)
  game.map = "F_Combat01"
  game.roomLoad = {
    room = fx.g.CurrentRun.CurrentRoom, name = "F_Combat01", generation = 1,
    mapState = fx.g.SessionMapState, run = fx.g.CurrentRun, encounters = {}, encounterSerial = 0, id = 1,
  }
  game:InstallHooks()
  assert(SeatContext.install(game:SeatContext(), fx.g))

  local now = 10.0
  local clock = function() return now end
  local pipe = makeSteamPipe()
  local server = assert(Server.liveSteam(pipe.serverApi, 0, game, clock))
  local _, c1 = pipe.connectClient("76561198000995001", SteamTransport, clock)
  c1:send(Messages.hello("Alice", nil, 2, nil, BinWire.VERSION)); c1:flush()
  local _, c2 = pipe.connectClient("76561198000995002", SteamTransport, clock)
  c2:send(Messages.hello("Bob", nil, 2, nil, BinWire.VERSION)); c2:flush()
  local _, c3 = pipe.connectClient("76561198000995003", SteamTransport, clock)
  c3:send(Messages.hello("Carol", nil, 2, nil, BinWire.VERSION)); c3:flush()
  server:step(); c1:drain(); c2:drain(); c3:drain()

  local hero2 = deepCopy(fx.g.CurrentRun.Hero)
  hero2.ObjectId = 1000002
  hero2.Name = "_GuestHero2"
  hero2.HeroTraitValuesCache = {}
  fx.registerGuestHero(game, 2, hero2, 110, 200)

  local hero3 = deepCopy(fx.g.CurrentRun.Hero)
  hero3.ObjectId = 1000003
  hero3.Name = "_GuestHero3"
  hero3.HeroTraitValuesCache = {}
  fx.registerGuestHero(game, 3, hero3, 120, 200)
  game:RefreshSeatContext()

  local room = fx.g.CurrentRun.CurrentRoom
  local simFrame = 0
  local function stepFrames(count)
    for _ = 1, count do
      simFrame = simFrame + 1
      fx.g.update(simFrame / 60, simFrame / 60)
    end
  end

  local disabledTargets = {}
  fx.g.UseableOff = function(args)
    if type(args) == "table" and args.Id ~= nil then disabledTargets[args.Id] = true end
  end
  local prevIsUseable = fx.g.IsUseable
  fx.g.IsUseable = function(args)
    if type(args) == "table" and args.Id ~= nil and disabledTargets[args.Id] then return false end
    return prevIsUseable(args)
  end

  -- 14a. Astra R15 Blocker #1 (r15_scheduler): two seats use paid SpellDrop during retail
  --      pickup presentation; claiming lower then foreground closes both screens, leaves 0
  --      input listeners, clears protections, and unlocks room exits.
  do
    fx.g.CurrentRun.NumTalentPoints = 0
    fx.g.CurrentRun.InvestedTalentPoints = 0
    room.ExitsUnlocked = false
    game:SeatHero(1).SlottedSpell = nil
    game:SeatHero(2).SlottedSpell = nil
    fx.g.SessionMapState.SelectedSpells = { "SpellTimeSlow", "SpellLaser", "SpellMeteor" }
    fx.g.SessionMapState.DuoTalentEligibleSpell = {}
    disabledTargets[8100] = nil

    local item = {
      Name = "SpellDrop",
      ObjectId = 8100,
      OnUsedFunctionName = "OpenSpellScreen",
      ResourceCosts = { Money = 100 },
      ManualRecordUse = true,
      StripRequirements = true,
    }
    fx.positions[8100] = { X = 106, Y = 200 }
    fx.g.MapState.ActiveObstacles[8100] = item
    room.Store = { StoreOptions = { { Name = "SpellDrop" } }, SpawnedStoreItems = { item } }

    ok(tostring(game:UseCommand({ "use", "1", "8100" })):find("^OK "), "14a: seat 1 use started")
    local one = assert(fx.g.ActiveScreens.SpellScreen)
    eq(fx.g.IsUseable({ Id = 8100 }), true, "14a: item remains useable during pickup presentation")
    ok(tostring(game:UseCommand({ "use", "2", "8100" })):find("^OK "), "14a: seat 2 use started")
    local two = assert(fx.g.ActiveScreens.SpellScreen)
    ok(two ~= one, "14a: distinct overlapping SpellScreen instances")

    stepFrames(240)
    eq(#(fx.g._eventListeners.ScreenInputSpellScreen or {}), 2, "14a: both retail input loops waiting")
    eq(game.seatSpellOffers[1].sourceIsScreen, true, "14a: lower seat 1 offer records sourceIsScreen == true")
    eq(game.seatSpellOffers[2].sourceIsScreen, true, "14a: upper seat 2 offer records sourceIsScreen == true")

    c1:send(Messages.eSpellChoose(Messages.env(1, 1, 1, 0, server.tick, now), { opToken = 1601, spellIdx = 1 }), { lane = NetBudget.LANE_EVENT })
    c1:flush()
    now = now + NetBudget.SIM_DT; server:step()
    c2:send(Messages.eSpellChoose(Messages.env(2, 1, 1, 0, server.tick, now), { opToken = 1602, spellIdx = 1 }), { lane = NetBudget.LANE_EVENT })
    c2:flush()
    now = now + NetBudget.SIM_DT; server:step()
    stepFrames(300)
    now = now + NetBudget.SIM_DT; server:step()

    ok(game:SeatHero(1).SlottedSpell ~= nil, "14a: Seat 1 received spell")
    ok(game:SeatHero(2).SlottedSpell ~= nil, "14a: Seat 2 received spell")
    eq(one.KeepOpen, false, "14a: lower SpellScreen closed")
    eq(two.KeepOpen, false, "14a: upper SpellScreen closed")
    eq(fx.g.ActiveScreens.SpellScreen, nil, "14a: ActiveScreens.SpellScreen nil")
    eq(#(fx.g._eventListeners.ScreenInputSpellScreen or {}), 0, "14a: zero leaked ScreenInputSpellScreen listeners")
    eq(game:UseState().tasks[1].running, false, "14a: Seat 1 pickup task exited")
    eq(game:UseState().tasks[2].running, false, "14a: Seat 2 pickup task exited")
    eq(game:SeatHero(1).UntargetableFlags.SpellScreen, nil, "14a: Seat 1 UntargetableFlags.SpellScreen cleared")
    eq(game:SeatHero(2).UntargetableFlags.SpellScreen, nil, "14a: Seat 2 UntargetableFlags.SpellScreen cleared")
    eq(fx.g.CheckRoomExitsReady(room), true, "14a: CheckRoomExitsReady true after both spells claimed")
    eq(room.ExitsUnlocked, true, "14a: room exits unlocked after both spells claimed")

    c1:drain()
    c1:send(Messages.eSpellChoose(Messages.env(1, 1, 1, 0, server.tick, now), { opToken = 1603, spellIdx = 1 }), { lane = NetBudget.LANE_EVENT })
    c1:flush()
    now = now + NetBudget.SIM_DT; server:step()
    ok(hasErrorReason(c1:drain(), "no_spell_offer"), "14a: repeat E_SPELL_CHOOSE rejected with no_spell_offer")
  end

  -- 14b. Astra R15 Major #2 & Minor #4 (r15_tray): closing upper UpgradeChoice restores
  --      ScreenAnchors.ChoiceScreen and suppresses premature ShowCombatUI; opening & closing
  --      retail TraitTrayScreen on surviving boon succeeds with zero errors; closing lower boon
  --      restores HUD & unlocks exits.
  do
    fx.g.MapState.CombatUIHide = {}
    fx.g.MapState.ObjectiveUIHide = {}
    fx.g.ShowingCombatUI = nil
    fx.g.ScreenState = {}
    fx.g.ActiveEnemies = {}
    fx.g.LootObjects = {}
    fx.g.CurrentRun.LootTypeHistory = {}
    fx.g.CurrentRun.LootBiomeRecord = {}
    fx.g.SessionState.InFlashback = nil
    room.ExitsUnlocked = false
    game:SeatHero(3).SlottedSpell = { Name = "SpellTimeSlow", TraitName = "SpellTimeSlowTrait", Talents = fx.g.CreateTalentTree() }
    fx.g.CurrentRun.NumTalentPoints = 0
    fx.g.CurrentRun.InvestedTalentPoints = 0

    local function stepCo(co)
      return SeatContext.onResume(game:SeatContext(), fx.g, function(th) return coroutine.resume(th) end, false, co, {}, nil)
    end
    local function advanceToEvent(co, eventName)
      for _ = 1, 20 do
        local okStep, tag = stepCo(co)
        assert(okStep, tostring(tag))
        if type(tag) == "table" and tag.event == eventName then return true end
        if coroutine.status(co) == "dead" then return false end
      end
      error("coroutine did not reach " .. tostring(eventName))
    end
    local function drainCo(co)
      for _ = 1, 20 do
        if coroutine.status(co) == "dead" then return end
        local okStep, err = stepCo(co)
        assert(okStep, tostring(err))
      end
      error("coroutine did not exit cleanly")
    end

    local function useLootFor(seat, id)
      return coroutine.create(function()
        game:InSeatContext(seat, function()
          fx.g.UseLoot({ Name = "ZeusUpgrade", GodLoot = true, ObjectId = id }, {}, fx.g.CurrentRun.Hero)
        end)
      end)
    end

    local co2 = useLootFor(2, 301)
    local ok2, tag2 = stepCo(co2); assert(ok2, tostring(tag2))
    local co1 = useLootFor(1, 302)
    local ok1, tag1 = stepCo(co1); assert(ok1, tostring(tag1))
    local talentCo = coroutine.create(function()
      game:InSeatContext(3, function()
        fx.g.OpenTalentScreen({}, { Name = "MinorTalentDrop", ObjectId = 309, AddTalentPoints = 1 })
      end)
    end)
    assert(advanceToEvent(talentCo, "ScreenInputTalentScreen"), "14b: Seat 3 TalentScreen opened")
    assert(advanceToEvent(co2, "ScreenInputUpgradeChoice"), "14b: Seat 2 lower UpgradeChoice opened")
    local lower = assert(fx.g.ActiveScreens.UpgradeChoice)
    assert(advanceToEvent(co1, "ScreenInputUpgradeChoice"), "14b: Seat 1 upper UpgradeChoice opened")
    local upper = assert(fx.g.ActiveScreens.UpgradeChoice)
    ok(upper ~= lower, "14b: distinct UpgradeChoice instances")

    c3:send(Messages.eTalentInvest(Messages.env(3, 1, 1, 0, server.tick, now), { opToken = 1610, col = 1, row = 1 }), { lane = NetBudget.LANE_EVENT })
    c3:flush()
    now = now + NetBudget.SIM_DT; server:step(); drainCo(talentCo)
    eq(game._pendingExitUnlockRoom, room, "14b: deferred exit unlock queued")

    -- Close upper UpgradeChoice -> surviving lower boon retains ChoiceScreen anchor & hidden HUD!
    drainCo(coroutine.create(function()
      game:InSeatContext(1, fx.g.CloseUpgradeChoiceScreen, upper, { LootData = {} })
    end))
    drainCo(co1)

    eq(lower.KeepOpen, true, "14b: surviving lower boon still KeepOpen")
    eq(fx.g.GetTopScreen(), lower, "14b: surviving lower boon is top screen")
    eq(fx.g.ScreenAnchors.ChoiceScreen, lower, "14b: ScreenAnchors.ChoiceScreen restored to surviving lower boon")
    eq(fx.g.MapState.CombatUIHide.UpgradeChoice, true, "14b: CombatUIHide.UpgradeChoice preserved while lower boon open")
    eq(fx.g.MapState.ObjectiveUIHide.UpgradeChoice, true, "14b: ObjectiveUIHide.UpgradeChoice preserved while lower boon open")
    ok(fx.g.ShowingCombatUI ~= true, "14b: combat HUD stays hidden while lower boon open")

    -- Open & close retail TraitTrayScreen on surviving lower boon -> MUST NOT error on nil ChoiceScreen!
    lower.Components.TraitTrayButton = { Id = 14 }
    local trayOpener = coroutine.create(function()
      game:InSeatContext(2, fx.g.UpgradeChoiceScreenOpenTraitTray, lower, lower.Components.TraitTrayButton)
    end)
    assert(advanceToEvent(trayOpener, "ScreenInputTraitTrayScreen"), "14b: retail TraitTrayScreen opened")
    local tray = assert(fx.g.ActiveScreens.TraitTrayScreen)
    drainCo(coroutine.create(function()
      game:InSeatContext(2, fx.g.TraitTrayScreenClose, tray, {})
    end))
    drainCo(trayOpener)
    eq(fx.g.ActiveScreens.TraitTrayScreen, nil, "14b: TraitTrayScreen closed cleanly")
    eq(fx.g.ActiveScreens.UpgradeChoice, lower, "14b: surviving boon remains active after tray close")
    eq(fx.g.ScreenAnchors.ChoiceScreen, lower, "14b: ChoiceScreen anchor intact after tray close")
    eq(fx.g.MapState.CombatUIHide.UpgradeChoice, true, "14b: CombatUIHide.UpgradeChoice re-hidden after tray close")

    -- Close surviving lower boon -> HUD reveals & deferred exit unlock fires!
    drainCo(coroutine.create(function()
      game:InSeatContext(2, fx.g.CloseUpgradeChoiceScreen, lower, { LootData = {} })
    end))
    drainCo(co2)
    stepFrames(30)

    eq(fx.g.ActiveScreens.UpgradeChoice, nil, "14b: ActiveScreens.UpgradeChoice nil after lower boon closes")
    eq(fx.g.ScreenAnchors.ChoiceScreen, nil, "14b: ScreenAnchors.ChoiceScreen nil after lower boon closes")
    eq(fx.g.MapState.CombatUIHide.UpgradeChoice, nil, "14b: CombatUIHide.UpgradeChoice cleared after lower boon closes")
    eq(fx.g.MapState.ObjectiveUIHide.UpgradeChoice, nil, "14b: ObjectiveUIHide.UpgradeChoice cleared after lower boon closes")
    eq(fx.g.ShowingCombatUI, true, "14b: ShowingCombatUI revealed once all boons close")
    eq(fx.g.CheckRoomExitsReady(room), true, "14b: CheckRoomExitsReady true once all boons close")
    eq(room.ExitsUnlocked, true, "14b: room exits unlocked once all boons close")
  end

  -- 14c. Astra R15 Major #3 (r15_same_spell): same seat opens two overlapping SpellScreens ->
  --      claiming foreground screen keeps remaining screen top with KeepOpen=true, retains hero
  --      protections and move_blocked, promotes remaining offer, and claiming remaining screen
  --      releases freeze/protections & unlocks exits.
  do
    game:InSeatContext(1, function() fx.g.GameState.Resources.Money = 200 end)
    fx.g.CurrentRun.NumTalentPoints = 0
    fx.g.CurrentRun.InvestedTalentPoints = 0
    fx.g.MapState.CombatUIHide = {}
    fx.g.MapState.ObjectiveUIHide = {}
    fx.g.ShowingCombatUI = nil
    room.ExitsUnlocked = false
    game:SeatHero(1).SlottedSpell = nil
    fx.g.SessionMapState.SelectedSpells = { "SpellTimeSlow", "SpellLaser", "SpellMeteor" }
    fx.g.SessionMapState.DuoTalentEligibleSpell = {}
    disabledTargets[8101] = nil

    local item = {
      Name = "SpellDrop",
      ObjectId = 8101,
      OnUsedFunctionName = "OpenSpellScreen",
      ResourceCosts = { Money = 100 },
      ManualRecordUse = true,
      StripRequirements = true,
    }
    fx.positions[8101] = { X = 106, Y = 200 }
    fx.g.MapState.ActiveObstacles[8101] = item
    room.Store = { StoreOptions = { { Name = "SpellDrop" } }, SpawnedStoreItems = { item } }

    now = now + NetBudget.SIM_DT; server:step()
    local adjPre = server:ensureAdjudicate()
    local st1Pre = assert(adjPre:getSeat(1))
    local walkPre = adjPre:handlePose(Messages.ePose(
      Messages.env(1, st1Pre.seatGen, adjPre.roomInst, st1Pre.tpEpoch, server.tick, now),
      { x = st1Pre.pose.x + adjPre.poseBaseTol + 1, y = st1Pre.pose.y, z = 0, vx = 0, vy = 0, vz = 0, aimAngle = 0, mode = "walk", ackSnapTick = 0 }
    ), server.tick + 1)
    eq(walkPre.accepted, true, ("14c: Seat 1 starts unblocked before SpellScreen opens (reason=%s)"):format(tostring(walkPre.reason)))

    ok(tostring(game:UseCommand({ "use", "1", "8101" })):find("^OK "), "14c: first same-seat use started")
    local one = assert(fx.g.ActiveScreens.SpellScreen)
    ok(tostring(game:UseCommand({ "use", "1", "8101" })):find("^OK "), "14c: second same-seat use started")
    local two = assert(fx.g.ActiveScreens.SpellScreen)
    ok(two ~= one, "14c: distinct same-seat SpellScreen instances")

    stepFrames(240)
    eq(#(fx.g._eventListeners.ScreenInputSpellScreen or {}), 2, "14c: both same-seat input loops waiting")

    -- Claim foreground SpellScreen (`two`) over network!
    c1:send(Messages.eSpellChoose(Messages.env(1, 1, 1, 0, server.tick, now), { opToken = 1620, spellIdx = 1 }), { lane = NetBudget.LANE_EVENT })
    c1:flush()
    now = now + NetBudget.SIM_DT; server:step()
    stepFrames(120)
    now = now + NetBudget.SIM_DT; server:step()

    local adj = server:ensureAdjudicate()
    local st1 = assert(adj:getSeat(1))
    local walkDuring = adj:handlePose(Messages.ePose(
      Messages.env(1, st1.seatGen, adj.roomInst, st1.tpEpoch, server.tick, now),
      { x = st1.pose.x + adj.poseBaseTol + 1, y = st1.pose.y, z = 0, vx = 0, vy = 0, vz = 0, aimAngle = 0, mode = "walk", ackSnapTick = 0 }
    ), server.tick + 1)

    eq(fx.g.GetTopScreen(), one, "14c: remaining first SpellScreen restored to top")
    eq(one.KeepOpen, true, "14c: remaining first SpellScreen stays KeepOpen")
    eq(two.Closing, true, "14c: foreground second SpellScreen closed")
    eq(game:SeatHero(1).UntargetableFlags.SpellScreen, true, "14c: Hero 1 retains UntargetableFlags.SpellScreen")
    eq(game:SeatHero(1).InvulnerableFlags.SpellScreen, true, "14c: Hero 1 retains InvulnerableFlags.SpellScreen")
    eq(game:SeatHero(1).ImmuneToForceFlags.SpellScreen, true, "14c: Hero 1 retains ImmuneToForceFlags.SpellScreen")
    eq(walkDuring.accepted, false, "14c: authority rejects walk while remaining SpellScreen is open")
    eq(walkDuring.reason, "move_blocked", "14c: rejection reason == move_blocked")
    eq(fx.g.MapState.CombatUIHide.SpellScreen, true, "14c: CombatUIHide.SpellScreen preserved while remaining SpellScreen open")
    ok(game.seatSpellOffers[1] ~= nil and game.seatSpellOffers[1].source == one,
      "14c: surviving same-seat SpellScreen offer promoted into seatSpellOffers[1]")

    -- Now claim the remaining SpellScreen (`one`) over network -> protections & freeze release, exits unlock!
    c1:send(Messages.eSpellChoose(Messages.env(1, 1, 1, 0, server.tick, now), { opToken = 1621, spellIdx = 1 }), { lane = NetBudget.LANE_EVENT })
    c1:flush()
    now = now + NetBudget.SIM_DT; server:step()
    stepFrames(120)
    now = now + NetBudget.SIM_DT; server:step()

    local walkAfter = adj:handlePose(Messages.ePose(
      Messages.env(1, st1.seatGen, adj.roomInst, st1.tpEpoch, server.tick, now),
      { x = st1.pose.x + adj.poseBaseTol + 1, y = st1.pose.y, z = 0, vx = 0, vy = 0, vz = 0, aimAngle = 0, mode = "walk", ackSnapTick = 0 }
    ), server.tick + 1)

    eq(one.KeepOpen, false, "14c: remaining first SpellScreen now closed")
    eq(fx.g.ActiveScreens.SpellScreen, nil, "14c: ActiveScreens.SpellScreen nil after both close")
    eq(#(fx.g._eventListeners.ScreenInputSpellScreen or {}), 0, "14c: zero leaked listeners after both close")
    eq(game:SeatHero(1).UntargetableFlags.SpellScreen, nil, "14c: Hero 1 UntargetableFlags.SpellScreen cleared")
    eq(walkAfter.accepted, true, ("14c: authority accepts walk after last SpellScreen closes (reason=%s)"):format(tostring(walkAfter.reason)))
    eq(fx.g.MapState.CombatUIHide.SpellScreen, nil, "14c: CombatUIHide.SpellScreen cleared after last SpellScreen closes")
    eq(fx.g.CheckRoomExitsReady(room), true, "14c: CheckRoomExitsReady true after last SpellScreen closes")
    eq(room.ExitsUnlocked, true, "14c: room exits unlocked after last SpellScreen closes")
  end

  -- 14d. Opus R15 Minor guard: unresolved owner seat on surviving TalentScreen/SpellScreen
  --      MUST be a strict no-op and NEVER call FreezePlayerUnit in an unknown seat context.
  do
    local fx2 = makeEnv()
    local Session2 = fx2.env.import("protocol/session.lua")
    local Game2 = fx2.env.import("hack/game.lua")
    local session2 = Session2.new("serve", 4)
    local game2 = Game2.new(session2)
    game2.SeatOfHero = function() return nil end
    game2.RepresentativeSeat = function() return nil end
    game2.StockSeat = function() return nil end
    session2.slots = {}

    local freezeCalls = 0
    fx2.g.FreezePlayerUnit = function() freezeCalls = freezeCalls + 1 end
    fx2.g.UnfreezePlayerUnit = function() end
    fx2.g.OnScreenOpened = function(sc)
      fx2.g.ActiveScreens[sc.Name] = sc
      fx2.g.ActiveScreenOrder = fx2.g.ActiveScreenOrder or {}
      fx2.g.ActiveScreenOrder[#fx2.g.ActiveScreenOrder + 1] = sc.Name
    end
    fx2.g.OnScreenCloseFinished = function(sc) fx2.g.ActiveScreens[sc.Name] = nil end
    game2:InstallHooks()

    local t1 = { Name = "TalentScreen", ReadOnly = true, Components = {} }
    local t2 = { Name = "TalentScreen", ReadOnly = true, Components = {} }
    fx2.g.OnScreenOpened(t1)
    fx2.g.OnScreenOpened(t2)
    fx2.g.OnScreenCloseFinished(t2)
    eq(freezeCalls, 0, "14d: unresolved-seat TalentScreen close never calls FreezePlayerUnit")

    local s1 = { Name = "SpellScreen", Components = {} }
    local s2 = { Name = "SpellScreen", Components = {} }
    fx2.g.OnScreenOpened(s1)
    fx2.g.OnScreenOpened(s2)
    fx2.g.OnScreenCloseFinished(s2)
    eq(freezeCalls, 0, "14d: unresolved-seat SpellScreen close never calls FreezePlayerUnit")
  end
end)

-- ============================================================================
-- Test 15: Astra R16 Closure — Out-of-Order SpellScreen/TalentScreen Z-Order
--          Selection & In-Flight Local Accept Visibility / Exit-Unlock Deferral
--   15a. Major #1 (r16_order): Two paid SpellScreens open on the same seat;
--        first yields in LootPickupPresentation dialogue while second creates
--        buttons first (SpellTimeSlow), then first finishes dialogue and creates
--        buttons last (SpellLaser). Active offer MUST stay foreground (two),
--        E_SPELL_CHOOSE grants SpellTimeSlow and closes two, promotes one, and
--        second E_SPELL_CHOOSE grants SpellLaser and unlocks exits. Also verifies
--        symmetric TalentScreen out-of-order setup never overwrites higher rank.
--   15b. Major #2 (r16_stock): Seat 2 clicks local retail AcceptAndCloseSpellScreen
--        (yielding in SelectSpellPresentation); Seat 1 claims remotely during
--        animation -> ActiveScreens.SpellScreen stays two, CombatUIHide stays set,
--        AcceptAndCloseSpellScreen input block stays intact, CheckRoomExitsReady
--        and ExitsUnlocked stay false through OnScreenCloseFinished and pre-grant,
--        racing Seat 2 network claim rejects without double-grant, and exits unlock
--        once local grant and close complete. Also verifies symmetric TryCloseTalentTree
--        deferred exit unlock through post-OnScreenCloseFinished wait.
-- ============================================================================
runTest("15. Astra R16 Closure: reverse-order SpellScreen/TalentScreen z-order selection and in-flight local accept visibility & deferred exit unlock", function()
  local fx = makeEnv()
  local Session = fx.env.import("protocol/session.lua")
  local Game = fx.env.import("hack/game.lua")
  local Server = fx.env.import("authority/server.lua")
  local SeatContext = fx.env.import("hack/seat_context.lua")
  local Messages = fx.env.import("protocol/messages.lua")
  local NetBudget = fx.env.import("protocol/net_budget.lua")
  local SteamTransport = fx.env.import("net/steam_transport.lua")
  local BinWire = fx.env.import("protocol/bin_wire.lua")

  local function empty() end
  fx.g.SessionMapState.PlayerMoveBlocks = {}
  fx.g.SessionMapState.PlayerControlBlocks = {}
  fx.g.SessionMapState.AllTalentsInvested = false
  fx.g.SessionMapState.WeaponsDisabled = false
  fx.g.SessionMapState.ElapsedTimeMultiplierIgnores = {}
  fx.g.SessionMapState.PresentationQueue = {}
  fx.g.FrameState = {}
  fx.g.ActiveScreenOrder = {}
  fx.g.GamepadCursorRequests = {}
  fx.g.GamepadNavigationDefaults = {
    "FreeFormSelectStepDistance",
    "FreeFormSelectWrapY",
    "ExclusiveInteractGroup",
  }
  fx.g.GameState.ScreensViewed = {}
  fx.g.GameState.Resources = { Money = 200 }
  fx.g.CurrentRun.ScreenViewRecord = {}
  fx.g.CurrentRun.ActiveBounty = nil
  fx.g.CurrentRun.BlockTimerFlags = {}
  fx.g.CurrentRun.CurrentRoom.ActiveEncounters = {}
  fx.g.CurrentRun.CurrentRoom.ExitsUnlocked = false
  fx.g.CurrentRun.Hero.HeroTraitValuesCache = {}
  fx.g.CurrentRun.Hero.ImmuneToForceFlags = {}
  fx.g.CurrentRun.Hero.InvulnerableFlags = {}
  fx.g.CurrentRun.Hero.UntargetableFlags = {}
  fx.g.UIData = { TalentMenuId = "TalentMenu", SpellMenuId = "SpellMenu", BoonMenuId = "BoonMenu", ZeroMouseFlags = {} }
  fx.g.ConfigOptionCache = { HUDOpacity = 1, ShowUIAnimations = true }
  fx.g.GlobalVoiceLines = {}
  fx.g.WeaponSets = { HeroAllWeapons = {}, HeroPrimaryWeapons = {}, HeroSecondaryWeapons = {} }
  fx.g.WeaponSetLookups = { HeroSecondaryWeaponsLinked = {} }
  fx.g.ScreenAnchors = {}
  fx.g.NotifyResultsTable = {}
  fx.g._events = {}
  fx.g.CombatUI = { AutoHideEnabled = false, HideThreadName = "auto" }
  fx.g.MapState.BlockTimerFlags = {}
  fx.g.MapState.EquippedWeapons = {}
  fx.g.MapState.CombatUIHide = {}
  fx.g.MapState.ObjectiveUIHide = {}
  fx.g.IsInputAllowed = function() return true end
  fx.g.GetComponentByHotkey = function() return nil end
  fx.g.HasExchangeOnLoot = function() return false end
  fx.g.HasHeroTraitValue = function() return false end
  fx.g.SpellData = {
    SpellTimeSlow = { Name = "SpellTimeSlow", TraitName = "SpellTimeSlowTrait", Talents = { Legendary = {} } },
    SpellLaser = { Name = "SpellLaser", TraitName = "SpellLaserTrait", Talents = { Legendary = {} } },
    SpellMeteor = { Name = "SpellMeteor", TraitName = "SpellMeteorTrait", Talents = { Legendary = {} } },
  }
  fx.g.TraitData = {
    SpellTimeSlowTrait = { Name = "SpellTimeSlowTrait", Icon = "IconTimeSlow" },
    SpellLaserTrait = { Name = "SpellLaserTrait", Icon = "IconLaser" },
    SpellMeteorTrait = { Name = "SpellMeteorTrait", Icon = "IconMeteor" },
    TalentNode1 = { Name = "TalentNode1", Icon = "IconNode1" },
    TalentNode2 = { Name = "TalentNode2", Icon = "IconNode2" },
    TalentNode3 = { Name = "TalentNode3", Icon = "IconNode3" },
  }
  fx.g.SpellTalentData = {
    InitialBonuses = {
      [1] = { Animation = "MoonPhase1", Text = "Bonus1", BonusPoints = 2 },
      [2] = { Animation = "MoonPhase2", Text = "Bonus2", BonusPoints = 1 },
      [3] = { Animation = "MoonPhase3", Text = "Bonus3", BonusPoints = 0 },
    },
    ServeDuoGameRequirements = {
      { PathTrue = { "GameState", "TextLinesRecord", "SeleneGrantsOlympianDuos01" } },
    },
  }
  fx.g.Color = { Transparent = { 0, 0, 0, 0 } }
  fx.g.ScreenCenterNativeOffsetX = 0
  fx.g.ScreenCenterNativeOffsetY = 0
  fx.g.DefaultControlGroups = { "Move", "Attack1", "Attack2", "Attack3", "Rush", "Use", "Shout" }
  fx.g.AllCombatControls = { "Attack1", "Attack2", "Attack3", "Rush", "Use", "Shout" }
  fx.g.MoveControls = { "Move" }
  local activeInputBlocks = {}
  for _, name in ipairs({
    "SetInvulnerable", "SetVulnerable", "Damage",
    "UpdateTalentContextualAction", "InvalidTalentActionPresentation", "StopSound",
    "SetThreadWait", "AdjustFullscreenBloom", "AdjustColorGrading", "DrawScreenRelative",
    "ShakeScreen", "GetNarrativeDataValue", "GetRandomEligibleTextLines",
    "GenericScreenCloseFinishedPresentation", "NotifyOnInteractOrControlPressed",
    "UpdateTimerDependentTraits", "RandomSynchronize",
    "DebugPrint", "HideAllUseButtons", "ShowAllUseButtons", "GenericScreenOpenStartPresentation",
    "GenericScreenClosePresentation", "StartHideAfterDelayThread", "CheckQuestStatus",
    "HideTopMenuScreenTooltips", "ModifyTextBox", "ClearUseTarget", "InvalidateCheckpoint",
    "AltAspectRatioFramesShow", "AltAspectRatioFramesHide", "LoadVoiceBanks",
    "SetAlpha", "RemoveScreenEdgeIndicator", "RecordConsumableItem", "SetAnimation",
    "SetThingProperty", "UseableOn", "ToggleControl", "SetPlayerPhasing",
    "SetPlayerUnphasing", "TalentScreenCloseFinishedPresentation",
    "SpellDropInteractPresentationEnd", "UpdateTalentButtonsPresentation", "CreateTextBox",
    "CreateTextBoxWithFormat", "SetInteractProperty", "AttachLua", "TeleportCursor",
    "CreateAnimation", "OpenSpellScreenPresentation", "CloseSpellScreenPresentation",
    "SpellReadyPresentation", "SetTraitTextData", "killTaggedThreads", "CheckObjectiveSet",
    "UseHeroTraitsWithValue", "AngleTowardTarget", "GodLootPickupPresentation",
    "HandleCharonPurchase", "UpdateTraitSummary", "HideTraitUI", "HideMoneyUI", "HideRerollUI",
    "HideResourceUIs", "HideManaMeter", "HideHealthUI", "HideAmmoUI", "HideDaggerUI",
    "HideAxeUI", "HideLobUI", "HideSuitUI", "ShowManaMeter", "ShowAmmoUI", "ShowAxeUI",
    "ShowSuitUI", "ShowLobUI", "ShowDaggerUI", "ShowHealthUI", "ShowTraitUI",
    "ShowResourceUIs", "ShowObjectivesUI", "HideAfterDelay", "CreateTalentLink",
    "SetUnitProperty", "SetScale", "Flash", "StopAnimation", "HighlightTalentButton",
    "TalentScreenSelectPresentation", "TalentScreenOpenPresentation", "OpenTalentScreenPresentation",
    "SetWeaponProperty", "RemoveFromGroup", "AddToGroup",
    "SetColor", "Move", "Stop", "Halt", "EndAutoLock", "ToggleMove", "UpdateRerollUI",
    "SetPlayerVulnerablePresentation", "DestroyTextBox",
    "draw", "DoRumble", "DestroyOnDelay", "RecordUse", "RefillMana",
    "MarkObjectiveComplete", "SetAdvancedTooltipMixing",
  }) do
    fx.g[name] = empty
  end
  fx.g.AddInputBlock = function(args)
    if type(args) == "table" and args.Name ~= nil then activeInputBlocks[args.Name] = true end
  end
  fx.g.RemoveInputBlock = function(args)
    if type(args) == "table" and args.Name ~= nil then activeInputBlocks[args.Name] = nil end
  end
  fx.g.HideObjectivesUI = function(flag) fx.g.MapState.ObjectiveUIHide[flag] = true end
  fx.g.HasResources = function(cost) return fx.g.GameState.Resources.Money >= ((cost and cost.Money) or 0) end
  fx.g.SpendResources = function(cost)
    fx.g.GameState.Resources.Money = fx.g.GameState.Resources.Money - ((cost and cost.Money) or 0)
  end
  fx.g.GetProcessedTraitData = function(args)
    return deepCopy(fx.g.TraitData[args.TraitName] or { Name = args.TraitName })
  end
  fx.g.GetTraitTooltip = function(td) return td.Name end
  fx.g.HasActiveQuestForName = function() return false end
  fx.g.IsGameStateEligible = function() return true end
  fx.g.TableClear = function(t) for k in pairs(t) do t[k] = nil end end
  fx.g.RemoveFirstIndexValue = function(t) return table.remove(t, 1) end
  fx.g.TableLength = function(t)
    local n = 0
    for _ in pairs(t or {}) do n = n + 1 end
    return n
  end
  fx.g.MergeTables = function() return {} end
  fx.g.SetConfigOption = empty

  local retailEnv = setmetatable(fx.g, { __index = _G })
  local function loadRetailNav(file)
    local f = assert(io.open(SCRIPTS_DIR .. "/" .. file, "r"))
    local data = f:read("*a")
    f:close()
    local tblSrc = assert(data:match("GamepadNavigation%s*=%s*(%b{})"), "missing GamepadNavigation in " .. file)
    return assert(load("return " .. tblSrc, "retail-nav-" .. file, "t", retailEnv))()
  end

  fx.g.ScreenData = {
    TalentScreen = {
      Name = "TalentScreen",
      BlockExitsReady = true,
      DefaultTalentScale = 1,
      Components = {},
      ComponentData = {},
      GamepadNavigation = loadRetailNav("TalentScreenData.lua"),
    },
    SpellScreen = {
      Name = "SpellScreen",
      BlockExitsReady = true,
      StartX = 0,
      StartY = 0,
      SpacerY = 100,
      StripRequirements = true,
      Components = { TitleText = { Id = 10 }, Background = { Id = 11 } },
      ComponentData = {},
    },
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
  }
  fx.g.HUDScreen = {
    SlottedTraitComponents = {},
    ActiveTraitComponents = {},
    Components = {
      DreamActive = { Id = 9, OffsetX = 0 },
      BountyActive = { Id = 10, OffsetX = 0 },
      WeaponSlotIcon = { Id = 11 },
      FamiliarSlotIcon = { Id = 12 },
    },
  }
  for _, name in ipairs({
    "TitleText", "SpellIcon", "SpellFrame", "SpellText", "SpellDescription",
    "CloseButton", "TalentPointText", "TalentPin", "TalentHover", "BackgroundImage",
  }) do
    fx.g.ScreenData.TalentScreen.Components[name] = { Id = (name == "TalentPointText") and 107 or 1 }
  end

  local nextCompId = 9000
  fx.g.CreateScreenComponent = function(t)
    local v = shallowCopy(t or {})
    nextCompId = nextCompId + 1
    v.Id = nextCompId
    return v
  end
  fx.g.CreateScreenFromData = function(sc)
    sc.Components = sc.Components or {}
    local template = fx.g.ScreenData[sc.Name]
    if type(template) == "table" and type(template.Components) == "table" then
      for k, v in pairs(template.Components) do
        sc.Components[k] = sc.Components[k] or { Id = v.Id }
      end
    end
    fx.g.SetGamepadNavigation(sc)
  end
  fx.g.CreateTalentTreeIcons = function(s)
    local talents = fx.g.CurrentRun.Hero.SlottedSpell.Talents
    for col, column in ipairs(talents) do
      for row, node in pairs(column) do
        s.Components["TalentObject" .. col .. "_" .. row] = {
          Id = 10 * col + row,
          Data = node,
          TalentRow = row,
          TalentColumn = col,
          LinkObjects = {},
        }
      end
    end
  end
  fx.g.GetAllIds = function() return { 901, 902 } end
  fx.g.GetTraitFrame = function() return "Frame" end
  fx.g.SpawnObstacle = function() return 55 end
  fx.g.CreateScreenObstacle = function() return 44 end
  fx.g.HasRoomRequiredObject = function() return false end
  fx.g.ConcatTableValues = function(dst, src)
    if type(src) == "table" then
      for _, v in ipairs(src) do dst[#dst + 1] = v end
    end
  end
  fx.g.UnlockRoomExits = function(_, room) room.ExitsUnlocked = true end
  fx.g.HeroHasTrait = function() return false end
  fx.g.GetHeroTrait = function(name) return { Name = name, Icon = "Icon" } end
  fx.g.CreateTalentTree = function()
    return {
      [1] = {
        [1] = { Name = "TalentNode1", Rarity = "Common" },
        [2] = { Name = "TalentNode2", Rarity = "Common" },
      },
      [2] = {
        [1] = { Name = "TalentNode3", Rarity = "Rare", LinkFrom = { 1 } },
      },
    }
  end

  for _, item in ipairs({
    { "UtilityLogic.lua", "RemoveValueAndCollapse" },
    { "HUDLogic.lua", "UnblockCombatUI" },
    { "HUDLogic.lua", "ShowCombatUI" },
    { "HUDLogic.lua", "HideCombatUI" },
    { "UILogic.lua", "AreScreensActive" },
    { "UILogic.lua", "OnScreenOpened" },
    { "UILogic.lua", "IsScreenOpen" },
    { "UILogic.lua", "GetTopScreen" },
    { "UILogic.lua", "GetComponentById" },
    { "UILogic.lua", "OnScreenCloseStarted" },
    { "UILogic.lua", "OnScreenCloseFinished" },
    { "UILogic.lua", "HandleScreenInput" },
    { "UILogic.lua", "CloseScreen" },
    { "UILogic.lua", "EnableGamepadCursor" },
    { "UILogic.lua", "DisableGamepadCursor" },
    { "UILogic.lua", "ZeroMouseTether" },
    { "UILogic.lua", "UnzeroMouseTether" },
    { "UILogic.lua", "SetGamepadNavigation" },
    { "UILogic.lua", "FreezePlayerUnit" },
    { "UILogic.lua", "UnfreezePlayerUnit" },
    { "InteractLogic.lua", "ClearCombatControlBlock" },
    { "InteractLogic.lua", "ToggleCombatControl" },
    { "InteractLogic.lua", "TogglePlayerMove" },
    { "InteractLogic.lua", "AddControlBlock" },
    { "InteractLogic.lua", "RemoveControlBlock" },
    { "InteractLogic.lua", "AddInteractBlock" },
    { "InteractLogic.lua", "RemoveInteractBlock" },
    { "InteractLogic.lua", "UseConsumableItem" },
    { "InteractPresentation.lua", "PlayInteractAnimation" },
    { "InteractPresentation.lua", "RemoveInteractAnimationInputBlock" },
    { "ResourceLogic.lua", "HasResourceCost" },
    { "StoreLogic.lua", "RemoveStoreItem" },
    { "RunLogic.lua", "AddTimerBlock" },
    { "RunLogic.lua", "RemoveTimerBlock" },
    { "RunLogic.lua", "HasTimerBlock" },
    { "RoomLogic.lua", "CheckRoomExitsReady" },
    { "CombatLogic.lua", "SetPlayerInvulnerable" },
    { "CombatLogic.lua", "SetPlayerVulnerable" },
    { "CombatLogic.lua", "AddPlayerImmuneToForce" },
    { "CombatLogic.lua", "RemovePlayerImmuneToForce" },
    { "SpellLogic.lua", "UpdateTalentPointInvestedCache" },
    { "EventPresentation.lua", "LootPickupPresentation" },
    { "RoomPresentation.lua", "BoonInteractPresentation" },
    { "RoomPresentation.lua", "ConsumableUsedPresentation" },
    { "SpellPresentation.lua", "SelectSpellPresentation" },
    { "SpellScreenLogic.lua", "OpenSpellScreen" },
    { "SpellScreenLogic.lua", "GetEligibleSpells" },
    { "SpellScreenLogic.lua", "CreateSpellButtons" },
    { "SpellScreenLogic.lua", "AcceptAndCloseSpellScreen" },
    { "TalentScreenLogic.lua", "OpenTalentScreen" },
    { "TalentScreenLogic.lua", "UpdateTalentButtons" },
    { "TalentScreenLogic.lua", "UpdateAdditionalTalentPointButton" },
    { "TalentScreenLogic.lua", "RecreateTalentTree" },
    { "TalentScreenLogic.lua", "LeaveTalentTree" },
    { "TalentScreenLogic.lua", "TryCloseTalentTree" },
    { "TalentScreenLogic.lua", "OnTalentPressed" },
  }) do
    loadRetailFunction(item[1], item[2], retailEnv)
  end

  local mainFile = assert(io.open(SCRIPTS_DIR .. "/Main.lua", "r"))
  local mainSrc = mainFile:read("*a")
  mainFile:close()
  assert(load(mainSrc:sub(1, assert(mainSrc:find("function draw(", 1, true)) - 1), "retail-main-scheduler", "t", retailEnv))()
  fx.g.thread(function() end)

  local session = Session.new("serve", 4)
  local game = Game.new(session)
  game.map = "F_Combat01"
  game.roomLoad = {
    room = fx.g.CurrentRun.CurrentRoom, name = "F_Combat01", generation = 1,
    mapState = fx.g.SessionMapState, run = fx.g.CurrentRun, encounters = {}, encounterSerial = 0, id = 1,
  }
  game:InstallHooks()
  assert(SeatContext.install(game:SeatContext(), fx.g))

  local now = 10.0
  local clock = function() return now end
  local pipe = makeSteamPipe()
  local server = assert(Server.liveSteam(pipe.serverApi, 0, game, clock))
  local _, c1 = pipe.connectClient("76561198000996001", SteamTransport, clock)
  c1:send(Messages.hello("Alice", nil, 2, nil, BinWire.VERSION)); c1:flush()
  local _, c2 = pipe.connectClient("76561198000996002", SteamTransport, clock)
  c2:send(Messages.hello("Bob", nil, 2, nil, BinWire.VERSION)); c2:flush()
  server:step(); c1:drain(); c2:drain()

  local hero2 = deepCopy(fx.g.CurrentRun.Hero)
  hero2.ObjectId = 1000002
  hero2.Name = "_GuestHero2"
  hero2.HeroTraitValuesCache = {}
  fx.registerGuestHero(game, 2, hero2, 110, 200)
  game:RefreshSeatContext()

  local room = fx.g.CurrentRun.CurrentRoom
  local simFrame = 0
  local function stepFrames(count)
    for _ = 1, count do
      simFrame = simFrame + 1
      fx.g.update(simFrame / 60, simFrame / 60)
    end
  end

  local disabledTargets = {}
  fx.g.UseableOff = function(args)
    if type(args) == "table" and args.Id ~= nil then disabledTargets[args.Id] = true end
  end
  local prevIsUseable = fx.g.IsUseable
  fx.g.IsUseable = function(args)
    if type(args) == "table" and args.Id ~= nil and disabledTargets[args.Id] then return false end
    return prevIsUseable(args)
  end

  -- 15a. Astra R16 Major #1 (r16_order): reverse button-creation z-order on same seat
  --      MUST keep foreground SpellScreen offer active, grant visible SpellTimeSlow, close
  --      foreground screen, promote lower screen (SpellLaser), and also guard TalentScreen.
  do
    game:InSeatContext(1, function() fx.g.GameState.Resources.Money = 200 end)
    fx.g.CurrentRun.NumTalentPoints = 0
    fx.g.CurrentRun.InvestedTalentPoints = 0
    fx.g.MapState.CombatUIHide = {}
    fx.g.MapState.ObjectiveUIHide = {}
    fx.g.ShowingCombatUI = nil
    room.ExitsUnlocked = false
    game:SeatHero(1).SlottedSpell = nil
    game:SeatHero(1).Traits = {}
    game:SeatHero(1).TraitDictionary = {}
    fx.g.SessionMapState.SelectedSpells = { "SpellTimeSlow", "SpellLaser", "SpellMeteor" }
    fx.g.SessionMapState.DuoTalentEligibleSpell = {}
    disabledTargets[8201] = nil

    local item = {
      Name = "SpellDrop",
      ObjectId = 8201,
      OnUsedFunctionName = "OpenSpellScreen",
      ResourceCosts = { Money = 100 },
      ManualRecordUse = true,
      StripRequirements = true,
      NextInteractLines = { Name = "SeleneTestR16" },
    }
    fx.positions[8201] = { X = 106, Y = 200 }
    fx.g.MapState.ActiveObstacles[8201] = item
    room.Store = { StoreOptions = { { Name = "SpellDrop" } }, SpawnedStoreItems = { item } }

    -- Dialogue on first pickup yields 6s while second pickup creates buttons FIRST (SpellTimeSlow).
    -- When dialogue finishes, re-seed SelectedSpells so first pickup's PurchaseButton1 is deterministically SpellLaser!
    fx.g.PlayTextLines = function()
      fx.g.wait(6)
      fx.g.SessionMapState.SelectedSpells = { "SpellLaser", "SpellMeteor", "SpellTimeSlow" }
    end

    ok(tostring(game:UseCommand({ "use", "1", "8201" })):find("^OK "), "15a: first same-seat use started")
    local one = assert(fx.g.ActiveScreens.SpellScreen)
    ok(tostring(game:UseCommand({ "use", "1", "8201" })):find("^OK "), "15a: second same-seat use started")
    local two = assert(fx.g.ActiveScreens.SpellScreen)
    ok(two ~= one, "15a: distinct same-seat SpellScreen instances")

    -- Step 2s: `two` finishes CreateSpellButtons FIRST (no dialogue); `one` is still yielding in PlayTextLines!
    stepFrames(120)
    ok(two.Components.PurchaseButton1 ~= nil, "15a: foreground screen created buttons first")
    eq(one.Components.PurchaseButton1, nil, "15a: lower screen still waiting on dialogue")
    eq(two.Components.PurchaseButton1.SpellName, "SpellTimeSlow", "15a: foreground PurchaseButton1 == SpellTimeSlow")
    eq(game.seatSpellOffers[1].source, two, "15a: active offer is foreground screen two")

    -- Finish 6s dialogue so `one` creates buttons LAST (SpellLaser)!
    stepFrames(480)
    eq(#(fx.g._eventListeners.ScreenInputSpellScreen or {}), 2, "15a: both same-seat input loops waiting")
    eq(one.Components.PurchaseButton1.SpellName, "SpellLaser", "15a: lower screen PurchaseButton1 == SpellLaser")
    eq(fx.g.GetTopScreen(), two, "15a: visible foreground screen is still two")
    eq(game.seatSpellOffers[1].source, two, "15a: late CreateSpellButtons on lower screen MUST NOT overwrite foreground offer")

    -- Claim visible foreground menu (`two`, spellIdx=1 -> SpellTimeSlow)!
    c1:send(Messages.eSpellChoose(Messages.env(1, 1, 1, 0, server.tick, now), { opToken = 1701, spellIdx = 1 }), { lane = NetBudget.LANE_EVENT })
    c1:flush()
    now = now + NetBudget.SIM_DT; server:step()
    stepFrames(120)
    now = now + NetBudget.SIM_DT; server:step()

    eq(game:SeatHero(1).SlottedSpell.Name, "SpellTimeSlow", "15a: granted visible foreground spell SpellTimeSlow (not lower SpellLaser)")
    eq(two.Closing, true, "15a: foreground screen two closed")
    eq(two.KeepOpen, false, "15a: foreground screen two KeepOpen == false")
    eq(one.Closing, nil, "15a: lower screen one NOT closed")
    eq(one.KeepOpen, true, "15a: lower screen one remains KeepOpen")
    eq(fx.g.GetTopScreen(), one, "15a: lower screen one promoted to top")
    eq(game.seatSpellOffers[1].source, one, "15a: lower screen one offer promoted after two closed")
    eq(game:SeatHero(1).UntargetableFlags.SpellScreen, true, "15a: Seat 1 retains protections while one open")
    eq(room.ExitsUnlocked, false, "15a: exits stay locked while one open")

    -- Now claim promoted lower screen (`one`, spellIdx=1 -> SpellLaser)!
    c1:send(Messages.eSpellChoose(Messages.env(1, 1, 1, 0, server.tick, now), { opToken = 1702, spellIdx = 1 }), { lane = NetBudget.LANE_EVENT })
    c1:flush()
    now = now + NetBudget.SIM_DT; server:step()
    stepFrames(120)
    now = now + NetBudget.SIM_DT; server:step()

    eq(game:SeatHero(1).SlottedSpell.Name, "SpellLaser", "15a: second choice granted promoted lower screen spell SpellLaser")
    eq(one.KeepOpen, false, "15a: lower screen one now closed")
    eq(fx.g.ActiveScreens.SpellScreen, nil, "15a: ActiveScreens.SpellScreen nil after both close")
    eq(#(fx.g._eventListeners.ScreenInputSpellScreen or {}), 0, "15a: zero leaked input listeners")
    eq(game:SeatHero(1).UntargetableFlags.SpellScreen, nil, "15a: Seat 1 protections cleared")
    eq(fx.g.CheckRoomExitsReady(room), true, "15a: CheckRoomExitsReady true after both close")
    eq(room.ExitsUnlocked, true, "15a: exits unlocked after both close")

    -- Symmetric TalentScreen out-of-order setup guard: lower-ranked TalentScreen finishing
    -- setup late MUST NOT overwrite higher-ranked visible TalentScreen in openTalentScreens[1]
    -- or seatTalentSessions[1].
    fx.g.PlayTextLines = empty
    room.ExitsUnlocked = false
    fx.g.CurrentRun.NumTalentPoints = 0
    fx.g.CurrentRun.InvestedTalentPoints = 0
    game:SeatHero(1).SlottedSpell.Talents = fx.g.CreateTalentTree()
    local ts1, ts2 = nil, nil
    local ts1Src = { Name = "MinorTalentDrop", ObjectId = 8211, AddTalentPoints = 1 }
    local ts2Src = { Name = "MinorTalentDrop", ObjectId = 8212, AddTalentPoints = 1 }
    -- Delay first TalentScreen's HandleScreenInput wait longer than second via custom wait hook on ts1.
    local waitTag = 0
    local origWait = fx.g.wait
    fx.g.wait = function(dur, ...)
      if dur == 0.5 then
        waitTag = waitTag + 1
        if waitTag == 1 then
          return origWait(5.0, ...)
        end
      end
      return origWait(dur, ...)
    end
    fx.g.thread(function()
      game:InSeatContext(1, fx.g.OpenTalentScreen, {}, ts1Src)
    end)
    stepFrames(150)
    ts1 = assert(fx.g.ActiveScreens.TalentScreen)
    fx.g.thread(function()
      game:InSeatContext(1, fx.g.OpenTalentScreen, {}, ts2Src)
    end)
    stepFrames(150)
    ts2 = assert(fx.g.ActiveScreens.TalentScreen)
    fx.g.wait = origWait
    ok(ts1 ~= ts2, "15a-talent: distinct same-seat TalentScreen instances")

    -- Step 0.75s: ts2 reaches HandleScreenInput first; then step 5s: ts1 reaches HandleScreenInput LATE!
    stepFrames(45)
    eq(game.openTalentScreens[1], ts2, "15a-talent: foreground ts2 registered in openTalentScreens[1]")
    eq(game.seatTalentSessions[1].source, ts2, "15a-talent: foreground ts2 registered in seatTalentSessions[1]")
    stepFrames(360)
    eq(game.openTalentScreens[1], ts2, "15a-talent: late ts1 HandleScreenInput did NOT overwrite openTalentScreens[1]")
    eq(game.seatTalentSessions[1].source, ts2, "15a-talent: late ts1 HandleScreenInput did NOT overwrite seatTalentSessions[1]")

    -- Claim ts2 -> ts1 promoted cleanly!
    c1:send(Messages.eTalentInvest(Messages.env(1, 1, 1, 0, server.tick, now), { opToken = 1703, col = 1, row = 1 }), { lane = NetBudget.LANE_EVENT })
    c1:flush()
    now = now + NetBudget.SIM_DT; server:step()
    stepFrames(60)
    eq(ts2.Closing, true, "15a-talent: foreground ts2 closed")
    eq(ts1.KeepOpen, true, "15a-talent: lower ts1 stays KeepOpen")
    eq(fx.g.ActiveScreens.TalentScreen, ts1, "15a-talent: lower ts1 restored to foreground")
    eq(game.openTalentScreens[1], ts1, "15a-talent: lower ts1 promoted into openTalentScreens[1]")
    eq(room.ExitsUnlocked, false, "15a-talent: exits stay locked while ts1 open")

    -- Claim ts1 -> all closed and exits unlocked!
    c1:send(Messages.eTalentInvest(Messages.env(1, 1, 1, 0, server.tick, now), { opToken = 1704, col = 1, row = 2 }), { lane = NetBudget.LANE_EVENT })
    c1:flush()
    now = now + NetBudget.SIM_DT; server:step()
    stepFrames(60)
    eq(ts1.KeepOpen, false, "15a-talent: lower ts1 now closed")
    eq(fx.g.ActiveScreens.TalentScreen, nil, "15a-talent: ActiveScreens.TalentScreen nil")
    eq(room.ExitsUnlocked, true, "15a-talent: exits unlocked after both TalentScreens close")
  end

  -- 15b. Astra R16 Major #2 (r16_stock): remote claim during another seat's in-flight local
  --      AcceptAndCloseSpellScreen MUST keep visible screen live, preserve CombatUIHide &
  --      AcceptAndCloseSpellScreen input block, reject racing network double-grant, keep room
  --      exits locked through OnScreenCloseFinished AND pre-grant, and unlock once grant + close finish!
  do
    game:InSeatContext(1, function() fx.g.GameState.Resources.Money = 200 end)
    game:InSeatContext(2, function() fx.g.GameState.Resources.Money = 200 end)
    fx.g.CurrentRun.NumTalentPoints = 0
    fx.g.CurrentRun.InvestedTalentPoints = 0
    fx.g.MapState.CombatUIHide = {}
    fx.g.MapState.ObjectiveUIHide = {}
    fx.g.ShowingCombatUI = nil
    for k in pairs(activeInputBlocks) do activeInputBlocks[k] = nil end
    room.ExitsUnlocked = false
    game:SeatHero(1).SlottedSpell = nil
    game:SeatHero(1).Traits = {}
    game:SeatHero(1).TraitDictionary = {}
    game:SeatHero(2).SlottedSpell = nil
    game:SeatHero(2).Traits = {}
    game:SeatHero(2).TraitDictionary = {}
    fx.g.SessionMapState.SelectedSpells = { "SpellTimeSlow", "SpellLaser", "SpellMeteor" }
    fx.g.SessionMapState.DuoTalentEligibleSpell = {}
    disabledTargets[8202] = nil
    fx.g.PlayTextLines = empty

    local item = {
      Name = "SpellDrop",
      ObjectId = 8202,
      OnUsedFunctionName = "OpenSpellScreen",
      ResourceCosts = { Money = 100 },
      ManualRecordUse = true,
      StripRequirements = true,
    }
    fx.positions[8202] = { X = 106, Y = 200 }
    fx.g.MapState.ActiveObstacles[8202] = item
    room.Store = { StoreOptions = { { Name = "SpellDrop" } }, SpawnedStoreItems = { item } }

    fx.g.thread(function()
      game:InSeatContext(1, fx.g.OpenSpellScreen, item, {}, game:SeatHero(1))
    end)
    local one = assert(fx.g.ActiveScreens.SpellScreen)
    fx.g.thread(function()
      game:InSeatContext(2, fx.g.OpenSpellScreen, item, {}, game:SeatHero(2))
    end)
    local two = assert(fx.g.ActiveScreens.SpellScreen)
    ok(two ~= one, "15b: distinct overlapping SpellScreen instances")

    stepFrames(240)
    eq(#(fx.g._eventListeners.ScreenInputSpellScreen or {}), 2, "15b: both retail input loops waiting")

    -- Trigger Seat 2's local retail button click -> yields inside SelectSpellPresentation waitUnmodified(0.1)!
    local pick = assert(two.Components.PurchaseButton1)
    fx.g.NotifyResultsTable.ScreenInputSpellScreen = pick.Id
    fx.g.notifyExistingWaiters("ScreenInputSpellScreen")
    eq(two._h2tSpellOfferConsumed, true, "15b: local accept marked offer consumed to block double-grant")
    eq(two._h2tSpellLocalAcceptInFlight, true, "15b: local accept marked in-flight")
    eq(two.Closing, nil, "15b: screen two not yet closing during SelectSpellPresentation")
    eq(two.KeepOpen, true, "15b: screen two still KeepOpen during SelectSpellPresentation")
    eq(game:SeatHero(2).SlottedSpell, nil, "15b: Seat 2 SlottedSpell still nil before grant")
    eq(game:SeatStockBlocks(2).reasons["stock:AcceptAndCloseSpellScreen"], true, "15b: Seat 2 AcceptAndCloseSpellScreen input block active")

    -- Duplicate local click while in-flight MUST be a strict no-op (never tears down screen two)!
    game:InSeatContext(2, fx.g.AcceptAndCloseSpellScreen, two, pick)
    eq(two.Closing, nil, "15b: duplicate local click did NOT close in-flight screen two")
    eq(two.KeepOpen, true, "15b: duplicate local click kept screen two open")

    -- Spy on AddTraitToHero so we verify room.ExitsUnlocked is STILL false right AFTER
    -- OnScreenCloseFinished(two) and right BEFORE SpellScreenLogic.lua:360 grants SlottedSpell!
    local exitsAtSeat2TraitGrant = nil
    local origAddTrait = fx.g.AddTraitToHero
    fx.g.AddTraitToHero = function(args, ...)
      if fx.g.CurrentRun.Hero == game:SeatHero(2) and exitsAtSeat2TraitGrant == nil then
        exitsAtSeat2TraitGrant = room.ExitsUnlocked
      end
      return origAddTrait(args, ...)
    end

    -- While Seat 2 is yielding in SelectSpellPresentation, Seat 1 claims `one` over network!
    c1:send(Messages.eSpellChoose(Messages.env(1, 1, 1, 0, server.tick, now), { opToken = 1711, spellIdx = 1 }), { lane = NetBudget.LANE_EVENT })
    c1:flush()
    now = now + NetBudget.SIM_DT; server:step()

    ok(game:SeatHero(1).SlottedSpell ~= nil, "15b: Seat 1 received spell")
    eq(one.KeepOpen, false, "15b: Seat 1 screen closed")
    eq(two.KeepOpen, true, "15b: Seat 2 animating screen stays KeepOpen")
    eq(game:SeatHero(2).SlottedSpell, nil, "15b: Seat 2 grant still outstanding")
    eq(fx.g.ActiveScreens.SpellScreen, two, "15b: ActiveScreens.SpellScreen retained as animating screen two")
    eq(fx.g.MapState.CombatUIHide.SpellScreen, true, "15b: CombatUIHide.SpellScreen preserved while two animates")
    eq(game:SeatStockBlocks(2).reasons["stock:AcceptAndCloseSpellScreen"], true, "15b: Seat 2 AcceptAndCloseSpellScreen input block not stripped by Seat 1 close")
    eq(fx.g.CheckRoomExitsReady(room), false, "15b: CheckRoomExitsReady false while Seat 2 animates")
    eq(room.ExitsUnlocked, false, "15b: room exits remain locked while Seat 2 animates")

    -- Racing network E_SPELL_CHOOSE from Seat 2 during local animation MUST reject with no_spell_offer!
    c2:drain()
    c2:send(Messages.eSpellChoose(Messages.env(2, 1, 1, 0, server.tick, now), { opToken = 1712, spellIdx = 1 }), { lane = NetBudget.LANE_EVENT })
    c2:flush()
    now = now + NetBudget.SIM_DT; server:step()
    ok(hasErrorReason(c2:drain(), "no_spell_offer"), "15b: racing Seat 2 network claim rejected with no_spell_offer")
    eq(game:SeatHero(2).SlottedSpell, nil, "15b: racing Seat 2 network claim did not double-grant")
    eq(room.ExitsUnlocked, false, "15b: exits still locked after rejected racing claim")

    -- Advance frames until Seat 2's SelectSpellPresentation + CloseScreen + grant + wait(0.2) complete!
    stepFrames(300)
    now = now + NetBudget.SIM_DT; server:step()
    fx.g.AddTraitToHero = origAddTrait

    eq(exitsAtSeat2TraitGrant, false, "15b: exits remained locked across OnScreenCloseFinished up to grant at line 360")
    ok(game:SeatHero(2).SlottedSpell ~= nil, "15b: Seat 2 received local spell grant")
    eq(#game:SeatHero(2).Traits, 1, "15b: Seat 2 received exactly 1 spell trait (no double-grant)")
    eq(two.KeepOpen, false, "15b: Seat 2 screen closed after local grant")
    eq(two._h2tSpellLocalAcceptInFlight, nil, "15b: Seat 2 local-accept in-flight flag cleared")
    eq(fx.g.ActiveScreens.SpellScreen, nil, "15b: ActiveScreens.SpellScreen nil after both complete")
    eq(#(fx.g._eventListeners.ScreenInputSpellScreen or {}), 0, "15b: zero leaked listeners")
    eq(fx.g.MapState.CombatUIHide.SpellScreen, nil, "15b: CombatUIHide.SpellScreen cleared")
    eq(fx.g.CheckRoomExitsReady(room), true, "15b: CheckRoomExitsReady true after local grant & close complete")
    eq(room.ExitsUnlocked, true, "15b: room exits unlocked once Seat 2 local grant & close complete")

    -- Symmetric TryCloseTalentTree exit-unlock deferral across wait(0.3) AND post-OnScreenCloseFinished wait(0.2)!
    room.ExitsUnlocked = false
    game:SeatHero(1).SlottedSpell.Talents = fx.g.CreateTalentTree()
    game:SeatHero(2).SlottedSpell.Talents = fx.g.CreateTalentTree()
    game:InSeatContext(1, function()
      fx.g.CurrentRun.NumTalentPoints = 0
      fx.g.CurrentRun.InvestedTalentPoints = 0
    end)
    game:InSeatContext(2, function()
      fx.g.CurrentRun.NumTalentPoints = 0
      fx.g.CurrentRun.InvestedTalentPoints = 0
    end)

    fx.g.thread(function()
      game:InSeatContext(1, fx.g.OpenTalentScreen, {}, { Name = "MinorTalentDrop", ObjectId = 8221, AddTalentPoints = 1 })
    end)
    stepFrames(150)
    local tal1 = assert(fx.g.ActiveScreens.TalentScreen)
    fx.g.thread(function()
      game:InSeatContext(2, fx.g.OpenTalentScreen, {}, { Name = "MinorTalentDrop", ObjectId = 8222, AddTalentPoints = 1 })
    end)
    stepFrames(150)
    local tal2 = assert(fx.g.ActiveScreens.TalentScreen)
    stepFrames(60)
    eq(#(fx.g._eventListeners.ScreenInputTalentScreen or {}), 2, "15b-talent: both TalentScreen input loops waiting")

    local exitsAtTal2PostCloseFinished = nil
    local origRoomWait = fx.g.wait
    fx.g.wait = function(dur, threadName, ...)
      if threadName == fx.g.RoomThreadName and dur == 0.2 and exitsAtTal2PostCloseFinished == nil then
        exitsAtTal2PostCloseFinished = room.ExitsUnlocked
      end
      return origRoomWait(dur, threadName, ...)
    end

    -- Seat 2 clicks locally -> yields in TryCloseTalentTree wait(0.3)!
    fx.g.thread(function()
      game:InSeatContext(2, fx.g.OnTalentPressed, tal2, tal2.Components.TalentObject1_1)
    end)
    eq(tal2._h2tTryCloseActive, true, "15b-talent: Seat 2 local TryCloseTalentTree in flight")

    -- Seat 1 claims remotely while Seat 2 is inside TryCloseTalentTree wait(0.3)!
    c1:send(Messages.eTalentInvest(Messages.env(1, 1, 1, 0, server.tick, now), { opToken = 1721, col = 1, row = 1 }), { lane = NetBudget.LANE_EVENT })
    c1:flush()
    now = now + NetBudget.SIM_DT; server:step()
    eq(fx.g.ActiveScreens.TalentScreen, tal2, "15b-talent: Seat 2 TalentScreen retained in foreground while TryCloseTalentTree animates")
    eq(room.ExitsUnlocked, false, "15b-talent: exits stay locked while Seat 2 TryCloseTalentTree animates")

    stepFrames(240)
    fx.g.wait = origRoomWait
    eq(exitsAtTal2PostCloseFinished, false, "15b-talent: exits stayed locked at post-OnScreenCloseFinished wait(0.2)")
    eq(fx.g.ActiveScreens.TalentScreen, nil, "15b-talent: ActiveScreens.TalentScreen nil after both close")
    eq(room.ExitsUnlocked, true, "15b-talent: exits unlocked once TryCloseTalentTree completes")
  end
end)

-- ============================================================================
-- Test 16: Astra R17 & Opus R17 Closure — Map-Load Cleanup, Foreground-Screen
--          Gating, CheckRoomExitsReady Door Gate & Error Input-Block Release
--   16a. Blocker #1 (r17_map_wire): LoadMap + KillNonPersistentThreads + OnMap
--        cancelling suspended AcceptAndCloseSpellScreen (and room-change pruning
--        without KillNonPersistentThreads for TryCloseTalentTree) cleans stale
--        in-flight callbacks so the NEXT room unlocks exits cleanly.
--   16b. Major #2 (r17_preready & r17_confirm): Pre-buttons foreground
--        SpellScreen AND local-accept-in-flight foreground SpellScreen reject
--        same-seat E_SPELL_CHOOSE without falling through to a hidden lower
--        SpellScreen; symmetric TalentScreen ReadOnly/pre-screen/closing gate.
--   16c. Major #3 (r17_door_ready & r17_door): CheckRoomExitsReady hook blocks
--        ExitDoorCheck & retail AttemptUseDoor through the post-OnScreenCloseStarted
--        (Closing=true) / pre-grant (SlottedSpell==nil) window, and admits &
--        unlocks once AcceptAndCloseSpellScreen completes.
--   16d. Opus R17 Minor: Error inside AcceptAndCloseSpellScreen releases
--        AcceptAndCloseSpellScreen input block when no other accept is in flight.
-- ============================================================================
runTest("16. Astra R17 & Opus R17 Closure: map-load cleanup, foreground-screen gate, CheckRoomExitsReady door gate & error input-block release", function()
  local fx = makeEnv()
  local Session = fx.env.import("protocol/session.lua")
  local Game = fx.env.import("hack/game.lua")
  local Server = fx.env.import("authority/server.lua")
  local SeatContext = fx.env.import("hack/seat_context.lua")
  local Messages = fx.env.import("protocol/messages.lua")
  local NetBudget = fx.env.import("protocol/net_budget.lua")
  local SteamTransport = fx.env.import("net/steam_transport.lua")
  local BinWire = fx.env.import("protocol/bin_wire.lua")

  local function empty() end
  fx.g.SessionMapState.PlayerMoveBlocks = {}
  fx.g.SessionMapState.PlayerControlBlocks = {}
  fx.g.SessionMapState.AllTalentsInvested = false
  fx.g.SessionMapState.WeaponsDisabled = false
  fx.g.SessionMapState.ElapsedTimeMultiplierIgnores = {}
  fx.g.SessionMapState.PresentationQueue = {}
  fx.g.FrameState = {}
  fx.g.ActiveScreenOrder = {}
  fx.g.GamepadCursorRequests = {}
  fx.g.GamepadNavigationDefaults = {
    "FreeFormSelectStepDistance",
    "FreeFormSelectWrapY",
    "ExclusiveInteractGroup",
  }
  fx.g.GameState.ScreensViewed = {}
  fx.g.GameState.Resources = { Money = 500 }
  fx.g.CurrentRun.ScreenViewRecord = {}
  fx.g.CurrentRun.ActiveBounty = nil
  fx.g.CurrentRun.BlockTimerFlags = {}
  fx.g.CurrentRun.CurrentRoom.ActiveEncounters = {}
  fx.g.CurrentRun.CurrentRoom.ExitsUnlocked = false
  fx.g.CurrentRun.Hero.HeroTraitValuesCache = {}
  fx.g.CurrentRun.Hero.ImmuneToForceFlags = {}
  fx.g.CurrentRun.Hero.InvulnerableFlags = {}
  fx.g.CurrentRun.Hero.UntargetableFlags = {}
  fx.g.UIData = { TalentMenuId = "TalentMenu", SpellMenuId = "SpellMenu", BoonMenuId = "BoonMenu", ZeroMouseFlags = {} }
  fx.g.ConfigOptionCache = { HUDOpacity = 1, ShowUIAnimations = true }
  fx.g.GlobalVoiceLines = {}
  fx.g.WeaponSets = { HeroAllWeapons = {}, HeroPrimaryWeapons = {}, HeroSecondaryWeapons = {} }
  fx.g.WeaponSetLookups = { HeroSecondaryWeaponsLinked = {} }
  fx.g.ScreenAnchors = {}
  fx.g.NotifyResultsTable = {}
  fx.g._events = {}
  fx.g.CombatUI = { AutoHideEnabled = false, HideThreadName = "auto" }
  fx.g.MapState.BlockTimerFlags = {}
  fx.g.MapState.EquippedWeapons = {}
  fx.g.MapState.CombatUIHide = {}
  fx.g.MapState.ObjectiveUIHide = {}
  fx.g.RoomThreadName = "RoomThread"
  fx.g.RoomData = { BaseRoom = {} }
  fx.g.IsInputAllowed = function() return true end
  fx.g.GetComponentByHotkey = function() return nil end
  fx.g.HasExchangeOnLoot = function() return false end
  fx.g.HasHeroTraitValue = function() return false end
  fx.g.SpellData = {
    SpellTimeSlow = { Name = "SpellTimeSlow", TraitName = "SpellTimeSlowTrait", Talents = { Legendary = {} } },
    SpellLaser = { Name = "SpellLaser", TraitName = "SpellLaserTrait", Talents = { Legendary = {} } },
    SpellMeteor = { Name = "SpellMeteor", TraitName = "SpellMeteorTrait", Talents = { Legendary = {} } },
  }
  fx.g.TraitData = {
    SpellTimeSlowTrait = { Name = "SpellTimeSlowTrait", Icon = "IconTimeSlow" },
    SpellLaserTrait = { Name = "SpellLaserTrait", Icon = "IconLaser" },
    SpellMeteorTrait = { Name = "SpellMeteorTrait", Icon = "IconMeteor" },
    TalentNode1 = { Name = "TalentNode1", Icon = "IconNode1" },
    TalentNode2 = { Name = "TalentNode2", Icon = "IconNode2" },
    TalentNode3 = { Name = "TalentNode3", Icon = "IconNode3" },
  }
  fx.g.SpellTalentData = {
    InitialBonuses = {
      [1] = { Animation = "MoonPhase1", Text = "Bonus1", BonusPoints = 2 },
      [2] = { Animation = "MoonPhase2", Text = "Bonus2", BonusPoints = 1 },
      [3] = { Animation = "MoonPhase3", Text = "Bonus3", BonusPoints = 0 },
    },
    ServeDuoGameRequirements = {
      { PathTrue = { "GameState", "TextLinesRecord", "SeleneGrantsOlympianDuos01" } },
    },
  }
  fx.g.Color = { Transparent = { 0, 0, 0, 0 } }
  fx.g.ScreenCenterNativeOffsetX = 0
  fx.g.ScreenCenterNativeOffsetY = 0
  fx.g.DefaultControlGroups = { "Move", "Attack1", "Attack2", "Attack3", "Rush", "Use", "Shout" }
  fx.g.AllCombatControls = { "Attack1", "Attack2", "Attack3", "Rush", "Use", "Shout" }
  fx.g.MoveControls = { "Move" }

  local activeInputBlocks = {}
  for _, name in ipairs({
    "SetInvulnerable", "SetVulnerable", "Damage",
    "UpdateTalentContextualAction", "InvalidTalentActionPresentation", "StopSound",
    "SetThreadWait", "AdjustFullscreenBloom", "AdjustColorGrading", "DrawScreenRelative",
    "ShakeScreen", "GetNarrativeDataValue", "GetRandomEligibleTextLines",
    "GenericScreenCloseFinishedPresentation", "NotifyOnInteractOrControlPressed",
    "UpdateTimerDependentTraits", "RandomSynchronize",
    "DebugPrint", "HideAllUseButtons", "ShowAllUseButtons", "GenericScreenOpenStartPresentation",
    "GenericScreenClosePresentation", "StartHideAfterDelayThread", "CheckQuestStatus",
    "HideTopMenuScreenTooltips", "ModifyTextBox", "ClearUseTarget", "InvalidateCheckpoint",
    "AltAspectRatioFramesShow", "AltAspectRatioFramesHide", "LoadVoiceBanks",
    "SetAlpha", "RemoveScreenEdgeIndicator", "RecordConsumableItem", "SetAnimation",
    "SetThingProperty", "UseableOn", "ToggleControl", "SetPlayerPhasing",
    "SetPlayerUnphasing", "TalentScreenCloseFinishedPresentation",
    "SpellDropInteractPresentationEnd", "UpdateTalentButtonsPresentation", "CreateTextBox",
    "CreateTextBoxWithFormat", "SetInteractProperty", "AttachLua", "TeleportCursor",
    "CreateAnimation", "OpenSpellScreenPresentation", "CloseSpellScreenPresentation",
    "SpellReadyPresentation", "SetTraitTextData", "killTaggedThreads", "CheckObjectiveSet",
    "UseHeroTraitsWithValue", "AngleTowardTarget", "GodLootPickupPresentation",
    "HandleCharonPurchase", "UpdateTraitSummary", "HideTraitUI", "HideMoneyUI", "HideRerollUI",
    "HideResourceUIs", "HideManaMeter", "HideHealthUI", "HideAmmoUI", "HideDaggerUI",
    "HideAxeUI", "HideLobUI", "HideSuitUI", "ShowManaMeter", "ShowAmmoUI", "ShowAxeUI",
    "ShowSuitUI", "ShowLobUI", "ShowDaggerUI", "ShowHealthUI", "ShowTraitUI",
    "ShowResourceUIs", "ShowObjectivesUI", "HideAfterDelay", "CreateTalentLink",
    "SetUnitProperty", "SetScale", "Flash", "StopAnimation", "HighlightTalentButton",
    "TalentScreenSelectPresentation", "TalentScreenOpenPresentation", "OpenTalentScreenPresentation",
    "SetWeaponProperty", "RemoveFromGroup", "AddToGroup",
    "SetColor", "Move", "Stop", "Halt", "EndAutoLock", "ToggleMove", "UpdateRerollUI",
    "SetPlayerVulnerablePresentation", "DestroyTextBox",
    "draw", "DoRumble", "DestroyOnDelay", "RecordUse", "RefillMana",
    "MarkObjectiveComplete", "SetAdvancedTooltipMixing",
    "ShowGunUI", "HideGunUI", "HideObjectivesUI", "HideRunIntro", "HideCombatUIThread",
    "ToggleCombatControl", "TogglePlayerMove", "SetConfigOption", "CreateScreenFromData",
    "UpdateHeroTraitDictionary", "ShowTraitTrayScreen", "PlayTextLines",
    "PlaySound", "PlayVoiceLines", "CannotUseDoorPresentation",
    "DeferredCombatPresentation", "DeferredUIScripts", "DeferredAudioScripts",
  }) do
    if fx.g[name] == nil then fx.g[name] = empty end
  end
  fx.g.AddInputBlock = function(args)
    if type(args) == "table" and args.Name then activeInputBlocks[args.Name] = true end
  end
  fx.g.RemoveInputBlock = function(args)
    if type(args) == "table" and args.Name then activeInputBlocks[args.Name] = nil end
  end
  fx.g.GetConfigOptionValue = function() return false end
  fx.g.HeroHasTrait = function() return false end
  fx.g.GetHeroTrait = function() return { Name = "SpellTimeSlowTrait", Icon = "IconTimeSlow" } end
  fx.g.GetProcessedTraitData = function(args) return deepCopy(fx.g.TraitData[args.TraitName] or { Name = args.TraitName }) end
  fx.g.GetTraitTooltip = function(td) return td and td.Name or "Trait" end
  fx.g.GetTraitFrame = function() return "Frame" end
  fx.g.HasActiveQuestForName = function() return false end
  fx.g.HasRoomRequiredObject = function() return false end
  fx.g.HasResources = function(costs)
    if type(costs) ~= "table" then return true end
    for k, amt in pairs(costs) do
      if (fx.g.GameState.Resources[k] or 0) < amt then return false end
    end
    return true
  end
  fx.g.SpendResources = function(costs)
    if type(costs) ~= "table" then return end
    for k, amt in pairs(costs) do
      fx.g.GameState.Resources[k] = (fx.g.GameState.Resources[k] or 0) - amt
    end
  end
  fx.g.GetResourceAmount = function(k) return fx.g.GameState.Resources[k] or 0 end
  fx.g.UnlockRoomExits = function(_, targetRoom)
    if type(targetRoom) == "table" then targetRoom.ExitsUnlocked = true end
  end
  fx.g.TableClear = function(t) if type(t) == "table" then for k in pairs(t) do t[k] = nil end end end
  fx.g.TableLength = function(t)
    local n = 0
    if type(t) == "table" then for _ in pairs(t) do n = n + 1 end end
    return n
  end
  fx.g.ConcatTableValues = function(dst, src)
    if type(dst) ~= "table" or type(src) ~= "table" then return dst end
    for _, v in ipairs(src) do dst[#dst + 1] = v end
    return dst
  end
  fx.g.RemoveFirstIndexValue = function(t)
    if type(t) == "table" and #t > 0 then return table.remove(t, 1) end
    return nil
  end
  fx.g.RemoveValueAndCollapse = function(t, val)
    if type(t) ~= "table" then return false end
    for i = #t, 1, -1 do
      if t[i] == val then table.remove(t, i); return true end
    end
    return false
  end
  fx.g.Contains = function(t, val)
    if type(t) ~= "table" then return false end
    for _, v in pairs(t) do if v == val then return true end end
    return false
  end
  fx.g.GetAllIds = function(comps)
    local ids = {}
    if type(comps) == "table" then
      for _, v in pairs(comps) do
        if type(v) == "table" and type(v.Id) == "number" then ids[#ids + 1] = v.Id end
      end
    end
    return ids
  end
  local nextCompId = 9600
  fx.g.CreateScreenComponent = function(tbl)
    nextCompId = nextCompId + 1
    local c = shallowCopy(tbl or {})
    c.Id = nextCompId
    return c
  end
  fx.g.CreateTalentTree = function()
    return {
      [1] = {
        [1] = { Name = "TalentNode1", Rarity = "Common" },
        [2] = { Name = "TalentNode2", Rarity = "Common" },
      },
      [2] = {
        [1] = { Name = "TalentNode3", Rarity = "Rare", LinkFrom = { 1, 2 } },
      },
    }
  end
  fx.g.CreateScreenObstacle = function() return 44 end
  fx.g.CreateTalentTreeIcons = function(sc)
    local tree = fx.g.CurrentRun.Hero.SlottedSpell.Talents
    for colIdx, col in ipairs(tree) do
      for rowIdx, node in pairs(col) do
        local comp = fx.g.CreateScreenComponent({ Name = "ButtonTalent" })
        comp.TalentColumn = colIdx
        comp.TalentRow = rowIdx
        comp.Data = node
        comp.Valid = true
        comp.LinkObjects = {}
        comp.OnPressedFunctionName = "OnTalentPressed"
        sc.Components["TalentObject" .. colIdx .. "_" .. rowIdx] = comp
      end
    end
  end
  fx.g.ScreenData = {
    SpellScreen = {
      Name = "SpellScreen",
      BlockExitsReady = true,
      StartX = 0, StartY = 0, SpacerY = 100,
      Components = {
        Background = { Id = 9501 },
        TitleText = { Id = 9502 },
        FlavorText = { Id = 9503 },
        SelectButton = { Id = 9504 },
      },
      ComponentData = { Background = {} },
    },
    TalentScreen = {
      Name = "TalentScreen",
      BlockExitsReady = true,
      DefaultTalentScale = 1,
      Components = {
        BackgroundImage = { Id = 9511 },
        SpellIcon = { Id = 9512 },
        SpellFrame = { Id = 9513 },
        SpellText = { Id = 9514 },
        SpellDescription = { Id = 9515 },
        TitleText = { Id = 9516 },
        FlavorText = { Id = 9517 },
        CloseButton = { Id = 9518 },
        TalentPointText = { Id = 9519 },
        TalentPin = { Id = 9520 },
        TalentHover = { Id = 9521 },
      },
      ComponentData = { BackgroundImage = {} },
    },
    UpgradeChoice = {
      PurchaseButton = { Name = "ButtonSpell" },
      Highlight = {}, Icon = {}, IconOffsetX = 0, IconOffsetY = 0,
      TitleText = {}, DescriptionText = {}, TooltipOffsetX = 0, LineHeight = 20,
      StatLineLeft = {}, StatLineRight = {}, QuestIconOffsetX = 0, QuestIconOffsetY = 0,
      ButtonOffsetX = 0, Frame = {}, BonusIconOffsetX = 0, BonusIconOffsetY = 0,
      SpellDuoIconOffsetX = 0, SpellDuoIconOffsetY = 0,
    },
  }

  local retailEnv = setmetatable({}, {
    __index = function(_, k)
      local v = fx.g[k]
      if v ~= nil then return v end
      return _G[k]
    end,
    __newindex = function(_, k, v) fx.g[k] = v end,
  })
  for _, item in ipairs({
    { "HUDLogic.lua", "UnblockCombatUI" },
    { "HUDLogic.lua", "ShowCombatUI" },
    { "HUDLogic.lua", "HideCombatUI" },
    { "UILogic.lua", "AreScreensActive" },
    { "UILogic.lua", "OnScreenOpened" },
    { "UILogic.lua", "IsScreenOpen" },
    { "UILogic.lua", "GetTopScreen" },
    { "UILogic.lua", "GetComponentById" },
    { "UILogic.lua", "OnScreenCloseStarted" },
    { "UILogic.lua", "OnScreenCloseFinished" },
    { "UILogic.lua", "HandleScreenInput" },
    { "UILogic.lua", "CloseScreen" },
    { "UILogic.lua", "EnableGamepadCursor" },
    { "UILogic.lua", "DisableGamepadCursor" },
    { "UILogic.lua", "ZeroMouseTether" },
    { "UILogic.lua", "UnzeroMouseTether" },
    { "UILogic.lua", "SetGamepadNavigation" },
    { "UILogic.lua", "FreezePlayerUnit" },
    { "UILogic.lua", "UnfreezePlayerUnit" },
    { "InteractLogic.lua", "ClearCombatControlBlock" },
    { "InteractLogic.lua", "ToggleCombatControl" },
    { "InteractLogic.lua", "TogglePlayerMove" },
    { "InteractLogic.lua", "AddControlBlock" },
    { "InteractLogic.lua", "RemoveControlBlock" },
    { "InteractLogic.lua", "AddInteractBlock" },
    { "InteractLogic.lua", "RemoveInteractBlock" },
    { "InteractLogic.lua", "UseConsumableItem" },
    { "InteractPresentation.lua", "PlayInteractAnimation" },
    { "InteractPresentation.lua", "RemoveInteractAnimationInputBlock" },
    { "ResourceLogic.lua", "HasResourceCost" },
    { "StoreLogic.lua", "RemoveStoreItem" },
    { "RunLogic.lua", "AddTimerBlock" },
    { "RunLogic.lua", "RemoveTimerBlock" },
    { "RunLogic.lua", "HasTimerBlock" },
    { "RoomLogic.lua", "CheckRoomExitsReady" },
    { "RoomLogic.lua", "AttemptUseDoor" },
    { "RoomLogic.lua", "CheckSpecialDoorRequirement" },
    { "CombatLogic.lua", "SetPlayerInvulnerable" },
    { "CombatLogic.lua", "SetPlayerVulnerable" },
    { "CombatLogic.lua", "AddPlayerImmuneToForce" },
    { "CombatLogic.lua", "RemovePlayerImmuneToForce" },
    { "SpellLogic.lua", "UpdateTalentPointInvestedCache" },
    { "EventPresentation.lua", "LootPickupPresentation" },
    { "RoomPresentation.lua", "ConsumableUsedPresentation" },
    { "SpellPresentation.lua", "SelectSpellPresentation" },
    { "SpellScreenLogic.lua", "OpenSpellScreen" },
    { "SpellScreenLogic.lua", "GetEligibleSpells" },
    { "SpellScreenLogic.lua", "CreateSpellButtons" },
    { "SpellScreenLogic.lua", "AcceptAndCloseSpellScreen" },
    { "TalentScreenLogic.lua", "OpenTalentScreen" },
    { "TalentScreenLogic.lua", "UpdateTalentButtons" },
    { "TalentScreenLogic.lua", "UpdateAdditionalTalentPointButton" },
    { "TalentScreenLogic.lua", "RecreateTalentTree" },
    { "TalentScreenLogic.lua", "LeaveTalentTree" },
    { "TalentScreenLogic.lua", "TryCloseTalentTree" },
    { "TalentScreenLogic.lua", "OnTalentPressed" },
  }) do
    loadRetailFunction(item[1], item[2], retailEnv)
  end

  local mainFile = assert(io.open(SCRIPTS_DIR .. "/Main.lua", "r"))
  local mainSrc = mainFile:read("*a")
  mainFile:close()
  assert(load(mainSrc:sub(1, assert(mainSrc:find("function draw(", 1, true)) - 1), "retail-main-scheduler", "t", retailEnv))()
  loadRetailFunction("Main.lua", "LoadMap", retailEnv)
  fx.g.thread(function() end)

  local session = Session.new("serve", 4)
  local game = Game.new(session)
  game.map = "F_Combat01"
  game.roomSerial = 1
  game.roomLoad = {
    room = fx.g.CurrentRun.CurrentRoom, name = "F_Combat01", generation = 1,
    mapState = fx.g.SessionMapState, run = fx.g.CurrentRun, encounters = {}, encounterSerial = 0, id = 1,
  }
  game:InstallHooks()
  assert(SeatContext.install(game:SeatContext(), fx.g))

  local now = 10.0
  local clock = function() return now end
  local pipe = makeSteamPipe()
  local server = assert(Server.liveSteam(pipe.serverApi, 0, game, clock))
  local _, c1 = pipe.connectClient("76561198000997001", SteamTransport, clock)
  c1:send(Messages.hello("Alice", nil, 2, nil, BinWire.VERSION)); c1:flush()
  local _, c2 = pipe.connectClient("76561198000997002", SteamTransport, clock)
  c2:send(Messages.hello("Bob", nil, 2, nil, BinWire.VERSION)); c2:flush()
  server:step(); c1:drain(); c2:drain()

  local hero2 = deepCopy(fx.g.CurrentRun.Hero)
  hero2.ObjectId = 1000002
  hero2.Name = "_GuestHero2"
  hero2.HeroTraitValuesCache = {}
  fx.registerGuestHero(game, 2, hero2, 110, 200)
  game:RefreshSeatContext()

  local room = fx.g.CurrentRun.CurrentRoom
  local simFrame = 0
  local function stepFrames(count)
    for _ = 1, count do
      simFrame = simFrame + 1
      fx.g.update(simFrame / 60, simFrame / 60)
    end
  end
  local function sendEnv(seatId)
    local adj = server:ensureAdjudicate()
    local st = assert(adj:getSeat(seatId))
    return Messages.env(seatId, st.seatGen, adj.roomInst, st.tpEpoch, server.tick, now)
  end

  local disabledTargets = {}
  fx.g.UseableOff = function(args)
    if type(args) == "table" and args.Id ~= nil then disabledTargets[args.Id] = true end
  end
  local prevIsUseable = fx.g.IsUseable
  fx.g.IsUseable = function(args)
    if type(args) == "table" and args.Id ~= nil and disabledTargets[args.Id] then return false end
    return prevIsUseable(args)
  end

  -- 16a. Blocker #1 (r17_map_wire): LoadMap + KillNonPersistentThreads + OnMap cancelling
  --      suspended AcceptAndCloseSpellScreen, AND room-change pruning without
  --      KillNonPersistentThreads for suspended TryCloseTalentTree -> next room unlocks cleanly!
  do
    room.ExitsUnlocked = true
    game:SeatHero(1).SlottedSpell = nil
    game:SeatHero(1).Traits = {}
    game:SeatHero(1).TraitDictionary = {}
    fx.g.SessionMapState.SelectedSpells = { "SpellTimeSlow", "SpellLaser", "SpellMeteor" }
    fx.g.SessionMapState.DuoTalentEligibleSpell = {}
    local item1 = { Name = "SpellDrop", ObjectId = 8601, StripRequirements = true }
    fx.g.thread(function()
      game:InSeatContext(1, fx.g.OpenSpellScreen, item1, {}, game:SeatHero(1))
    end)
    local sc1 = assert(fx.g.ActiveScreens.SpellScreen)
    stepFrames(240)
    ok(sc1.Components.PurchaseButton1 ~= nil, "16a: room 1 SpellScreen created buttons")

    fx.g.NotifyResultsTable.ScreenInputSpellScreen = sc1.Components.PurchaseButton1.Id
    fx.g.notifyExistingWaiters("ScreenInputSpellScreen")
    for _ = 1, 240 do
      if game:SeatHero(1).SlottedSpell ~= nil then break end
      stepFrames(1)
    end
    ok(game:SeatHero(1).SlottedSpell ~= nil, "16a: room 1 local grant completed")
    eq(sc1._h2tSpellLocalAcceptInFlight, true, "16a: AcceptAndCloseSpellScreen suspended in post-grant wait(0.2)")
    eq(fx.g.ActiveScreens.SpellScreen, nil, "16a: room 1 UI already closed")

    -- Trigger REAL retail LoadMap (calls KillNonPersistentThreads -> LoadMapInternal -> game:OnMap)
    -- BEFORE wait(0.2) expires!
    fx.g.LoadMapInternal = function(args)
      fx.g.SessionState.MapLoads = fx.g.SessionState.MapLoads + 1
      fx.g.SessionMapState = deepCopy(fx.g.SessionMapState)
      fx.g.CurrentRun.CurrentRoom = deepCopy(room)
      room = fx.g.CurrentRun.CurrentRoom
      room.Name = args.Name
      room.ExitsUnlocked = false
      game:OnMap(room.Name)
    end
    fx.g.thread(fx.g.LoadMap, { Name = "F_Combat02" })
    stepFrames(240)
    eq(room.Name, "F_Combat02", "16a: loaded room 2 F_Combat02")
    eq(game._inFlightLocalSpellAccepts[sc1], nil, "16a: KillNonPersistentThreads cleared stale room-1 in-flight spell accept")
    eq(sc1._h2tSpellLocalAcceptInFlight, nil, "16a: room-1 screen in-flight flag cleared")

    -- Claim a new SpellDrop in room 2 over the wire -> exits MUST unlock!
    fx.g.SessionMapState.SelectedSpells = { "SpellTimeSlow", "SpellLaser", "SpellMeteor" }
    local item2 = { Name = "SpellDrop", ObjectId = 8602, StripRequirements = true }
    fx.g.thread(function()
      game:InSeatContext(1, fx.g.OpenSpellScreen, item2, {}, game:SeatHero(1))
    end)
    local sc2 = assert(fx.g.ActiveScreens.SpellScreen)
    stepFrames(240)
    ok(sc2.Components.PurchaseButton1 ~= nil, "16a: room 2 SpellScreen created buttons")
    now = now + NetBudget.SIM_DT; server:step()
    c1:send(Messages.eSpellChoose(sendEnv(1), { opToken = 1801, spellIdx = 1 }), { lane = NetBudget.LANE_EVENT })
    c1:flush()
    now = now + NetBudget.SIM_DT; server:step()
    stepFrames(120)
    eq(sc2._h2tSpellOfferConsumed, true, "16a: room 2 spell granted")
    eq(sc2.KeepOpen, false, "16a: room 2 SpellScreen closed")
    eq(fx.g.CheckRoomExitsReady(room), true, "16a: room 2 CheckRoomExitsReady == true")
    eq(room.ExitsUnlocked, true, "16a: room 2 exits unlocked after cancelled room-1 local spell callback")

    -- Subcheck: Pure room/load/mapState pruning WITHOUT KillNonPersistentThreads for TryCloseTalentTree!
    game:SeatHero(1).SlottedSpell.Talents = fx.g.CreateTalentTree()
    game:InSeatContext(1, function()
      fx.g.CurrentRun.NumTalentPoints = 0
      fx.g.CurrentRun.InvestedTalentPoints = 0
    end)
    room.ExitsUnlocked = false
    fx.g.thread(function()
      game:InSeatContext(1, fx.g.OpenTalentScreen, {}, { Name = "MinorTalentDrop", ObjectId = 8603, AddTalentPoints = 1 })
    end)
    stepFrames(180)
    local talRoom2 = assert(fx.g.ActiveScreens.TalentScreen)
    fx.g.thread(function()
      game:InSeatContext(1, fx.g.OnTalentPressed, talRoom2, talRoom2.Components.TalentObject1_1)
    end)
    eq(talRoom2._h2tTryCloseActive, true, "16a-talent: TryCloseTalentTree suspended in room 2")
    ok(game._inFlightLocalTalentCloses[talRoom2] ~= nil, "16a-talent: in-flight talent close recorded")

    -- Simulate direct map transition WITHOUT calling KillNonPersistentThreads!
    fx.g.ActiveScreens.TalentScreen = nil
    fx.g.SessionState.MapLoads = fx.g.SessionState.MapLoads + 1
    fx.g.SessionMapState = deepCopy(fx.g.SessionMapState)
    fx.g.CurrentRun.CurrentRoom = deepCopy(room)
    room = fx.g.CurrentRun.CurrentRoom
    room.Name = "F_Combat03"
    room.ExitsUnlocked = false
    game:OnMap(room.Name)
    eq(fx.g.CheckRoomExitsReady(room), true, "16a-talent: room 3 CheckRoomExitsReady prunes stale room-2 TryCloseTalentTree")
    eq(game._inFlightLocalTalentCloses[talRoom2], nil, "16a-talent: stale room-2 in-flight talent close pruned")
    eq(talRoom2._h2tTryCloseActive, nil, "16a-talent: stale room-2 _h2tTryCloseActive cleared")
    -- Clean up the intentionally-orphaned room-2 coroutine before 16b resets SlottedSpell = nil.
    fx.g.KillNonPersistentThreads()
    stepFrames(5)
  end

  -- 16b. Major #2 (r17_preready & r17_confirm): Pre-buttons foreground SpellScreen AND
  --      local-accept-in-flight foreground SpellScreen MUST reject same-seat E_SPELL_CHOOSE
  --      without falling through to hidden lower SpellScreen; symmetric TalentScreen gate.
  do
    game:InSeatContext(1, function() fx.g.GameState.Resources.Money = 500 end)
    room.ExitsUnlocked = false
    game:SeatHero(1).SlottedSpell = nil
    game:SeatHero(1).Traits = {}
    game:SeatHero(1).TraitDictionary = {}
    fx.g.SessionMapState.SelectedSpells = { "SpellTimeSlow", "SpellLaser", "SpellMeteor" }
    fx.g.SessionMapState.DuoTalentEligibleSpell = {}
    disabledTargets[8611] = nil
    disabledTargets[8612] = nil
    fx.g.PlayTextLines = empty

    -- 16b-1: Pre-ready foreground SpellScreen (in 6s PlayTextLines dialogue, no buttons yet)
    local lowerItem = {
      Name = "SpellDrop", ObjectId = 8611, OnUsedFunctionName = "OpenSpellScreen",
      ResourceCosts = { Money = 100 }, ManualRecordUse = true, StripRequirements = true,
    }
    fx.positions[8611] = { X = 106, Y = 200 }
    fx.g.MapState.ActiveObstacles[8611] = lowerItem
    room.Store = { StoreOptions = { { Name = "SpellDrop" } }, SpawnedStoreItems = { lowerItem } }

    ok(tostring(game:UseCommand({ "use", "1", "8611" })):find("^OK "), "16b-1: lower use started")
    local scLower = assert(fx.g.ActiveScreens.SpellScreen)
    stepFrames(240)
    ok(scLower.Components.PurchaseButton1 ~= nil, "16b-1: lower SpellScreen ready with buttons")
    local lowerSpellName = scLower.Components.PurchaseButton1.SpellName

    local upperItem = {
      Name = "SpellDrop", ObjectId = 8612, OnUsedFunctionName = "OpenSpellScreen",
      ResourceCosts = { Money = 100 }, ManualRecordUse = true, StripRequirements = true,
      NextInteractLines = { Name = "SeleneR17Dialogue" },
    }
    fx.positions[8612] = { X = 106, Y = 200 }
    fx.g.MapState.ActiveObstacles[8612] = upperItem
    room.Store = { StoreOptions = { { Name = "SpellDrop" } }, SpawnedStoreItems = { upperItem } }
    fx.g.PlayTextLines = function()
      fx.g.wait(6)
      fx.g.SessionMapState.SelectedSpells = { "SpellMeteor", "SpellLaser", "SpellTimeSlow" }
    end

    ok(tostring(game:UseCommand({ "use", "1", "8612" })):find("^OK "), "16b-1: upper use started")
    local scUpper = assert(fx.g.ActiveScreens.SpellScreen)
    ok(scUpper ~= scLower, "16b-1: distinct stacked SpellScreens")
    eq(fx.g.GetTopScreen(), scUpper, "16b-1: pre-ready scUpper is foreground")
    eq(scUpper.Components.PurchaseButton1, nil, "16b-1: scUpper has no buttons yet during dialogue")

    c1:drain()
    now = now + NetBudget.SIM_DT; server:step()
    c1:send(Messages.eSpellChoose(sendEnv(1), { opToken = 1811, spellIdx = 1 }), { lane = NetBudget.LANE_EVENT })
    c1:flush()
    now = now + NetBudget.SIM_DT; server:step()
    ok(hasErrorReason(c1:drain(), "spell_screen_not_ready"), "16b-1: pre-buttons foreground rejects with spell_screen_not_ready")
    eq(game:SeatHero(1).SlottedSpell, nil, "16b-1: pre-buttons choice did NOT grant lower spell")
    eq(scLower.Closing, nil, "16b-1: hidden lower SpellScreen preserved (Closing == nil)")
    eq(scLower._h2tSpellOfferConsumed, nil, "16b-1: hidden lower offer unconsumed")

    -- Finish 6s dialogue -> scUpper builds buttons (SpellMeteor) -> claim scUpper then promoted scLower!
    fx.g.PlayTextLines = empty
    stepFrames(600)
    ok(scUpper.Components.PurchaseButton1 ~= nil, "16b-1: scUpper created buttons after dialogue")
    eq(scUpper.Components.PurchaseButton1.SpellName, "SpellMeteor", "16b-1: scUpper button 1 == SpellMeteor")
    now = now + NetBudget.SIM_DT; server:step()
    c1:send(Messages.eSpellChoose(sendEnv(1), { opToken = 1812, spellIdx = 1 }), { lane = NetBudget.LANE_EVENT })
    c1:flush()
    now = now + NetBudget.SIM_DT; server:step()
    stepFrames(120)
    eq(game:SeatHero(1).SlottedSpell.Name, "SpellMeteor", "16b-1: foreground scUpper granted SpellMeteor")
    eq(scUpper.KeepOpen, false, "16b-1: scUpper closed")
    eq(fx.g.ActiveScreens.SpellScreen, scLower, "16b-1: scLower restored to foreground")
    eq(scLower.Closing, nil, "16b-1: scLower still open")

    now = now + NetBudget.SIM_DT; server:step()
    c1:send(Messages.eSpellChoose(sendEnv(1), { opToken = 1813, spellIdx = 1 }), { lane = NetBudget.LANE_EVENT })
    c1:flush()
    now = now + NetBudget.SIM_DT; server:step()
    stepFrames(120)
    eq(game:SeatHero(1).SlottedSpell.Name, lowerSpellName, "16b-1: promoted scLower granted cleanly")
    eq(scLower.KeepOpen, false, "16b-1: scLower closed")
    eq(fx.g.ActiveScreens.SpellScreen, nil, "16b-1: ActiveScreens.SpellScreen nil")
    eq(room.ExitsUnlocked, true, "16b-1: exits unlocked after both SpellScreens closed")

    -- 16b-2: Local-accept-in-flight foreground SpellScreen (r17_confirm)
    room.ExitsUnlocked = false
    game:SeatHero(1).SlottedSpell = nil
    game:SeatHero(1).Traits = {}
    game:SeatHero(1).TraitDictionary = {}
    fx.g.SessionMapState.SelectedSpells = { "SpellTimeSlow", "SpellLaser", "SpellMeteor" }
    local confirmItem = {
      Name = "SpellDrop", ObjectId = 8613, OnUsedFunctionName = "OpenSpellScreen",
      ResourceCosts = { Money = 100 }, ManualRecordUse = true, StripRequirements = true,
    }
    fx.positions[8613] = { X = 106, Y = 200 }
    fx.g.MapState.ActiveObstacles[8613] = confirmItem
    room.Store = { StoreOptions = { { Name = "SpellDrop" } }, SpawnedStoreItems = { confirmItem } }
    fx.g.thread(function() game:InSeatContext(1, fx.g.OpenSpellScreen, confirmItem, {}, game:SeatHero(1)) end)
    local scOne = assert(fx.g.ActiveScreens.SpellScreen)
    fx.g.thread(function() game:InSeatContext(1, fx.g.OpenSpellScreen, confirmItem, {}, game:SeatHero(1)) end)
    local scTwo = assert(fx.g.ActiveScreens.SpellScreen)
    ok(scTwo ~= scOne, "16b-2: distinct overlapping same-seat SpellScreens")
    stepFrames(240)
    eq(#(fx.g._eventListeners.ScreenInputSpellScreen or {}), 2, "16b-2: both SpellScreen input loops waiting")

    local pickTwo = assert(scTwo.Components.PurchaseButton1)
    fx.g.NotifyResultsTable.ScreenInputSpellScreen = pickTwo.Id
    fx.g.notifyExistingWaiters("ScreenInputSpellScreen")
    eq(scTwo._h2tSpellLocalAcceptInFlight, true, "16b-2: scTwo local accept in flight")
    eq(fx.g.GetTopScreen(), scTwo, "16b-2: scTwo still foreground during SelectSpellPresentation")

    c1:drain()
    now = now + NetBudget.SIM_DT; server:step()
    c1:send(Messages.eSpellChoose(sendEnv(1), { opToken = 1816, spellIdx = 1 }), { lane = NetBudget.LANE_EVENT })
    c1:flush()
    now = now + NetBudget.SIM_DT; server:step()
    local confirmErr = c1:drain()
    ok(hasErrorReason(confirmErr, "spell_accept_in_flight"), "16b-2: in-flight foreground rejects with spell_accept_in_flight")
    eq(scOne.Closing, nil, "16b-2: duplicate confirmation did NOT close hidden lower SpellScreen")
    eq(game:SeatHero(1).SlottedSpell, nil, "16b-2: no premature grant from lower screen")

    -- Complete scTwo local grant -> exactly 1 trait, scOne restored & claimable!
    stepFrames(300)
    ok(game:SeatHero(1).SlottedSpell ~= nil, "16b-2: scTwo granted spell")
    eq(#game:SeatHero(1).Traits, 1, "16b-2: exactly 1 spell trait granted (no double-grant)")
    eq(fx.g.ActiveScreens.SpellScreen, scOne, "16b-2: scOne restored to foreground after scTwo finished")
    eq(scOne.Closing, nil, "16b-2: scOne still open for claim")
    eq(room.ExitsUnlocked, false, "16b-2: exits stay locked while scOne remains open")

    -- Claim promoted scOne -> succeeds and unlocks exits!
    now = now + NetBudget.SIM_DT; server:step()
    c1:send(Messages.eSpellChoose(sendEnv(1), { opToken = 1817, spellIdx = 1 }), { lane = NetBudget.LANE_EVENT })
    c1:flush()
    now = now + NetBudget.SIM_DT; server:step()
    stepFrames(120)
    eq(scOne.KeepOpen, false, "16b-2: scOne closed after claim")
    eq(fx.g.ActiveScreens.SpellScreen, nil, "16b-2: ActiveScreens.SpellScreen nil")
    eq(room.ExitsUnlocked, true, "16b-2: exits unlocked once both SpellScreens closed")

    -- 16b-3: Symmetric TalentScreen foreground gating (same-seat ReadOnly over investable)
    room.ExitsUnlocked = false
    game:SeatHero(1).SlottedSpell.Talents = fx.g.CreateTalentTree()
    game:InSeatContext(1, function()
      fx.g.CurrentRun.NumTalentPoints = 0
      fx.g.CurrentRun.InvestedTalentPoints = 0
    end)
    fx.g.thread(function()
      game:InSeatContext(1, fx.g.OpenTalentScreen, {}, { Name = "MinorTalentDrop", ObjectId = 8615, AddTalentPoints = 1 })
    end)
    stepFrames(180)
    local tsLower = assert(fx.g.ActiveScreens.TalentScreen)
    fx.g.thread(function()
      game:InSeatContext(1, fx.g.OpenTalentScreen, { ReadOnly = true }, nil)
    end)
    stepFrames(180)
    local tsRoTop = assert(fx.g.ActiveScreens.TalentScreen)
    eq(tsRoTop.ReadOnly, true, "16b-3: same-seat ReadOnly TalentScreen opened on top of investable TalentScreen")

    c1:drain()
    now = now + NetBudget.SIM_DT; server:step()
    c1:send(Messages.eTalentInvest(sendEnv(1), { opToken = 1814, col = 1, row = 1 }), { lane = NetBudget.LANE_EVENT })
    c1:flush()
    now = now + NetBudget.SIM_DT; server:step()
    ok(hasErrorReason(c1:drain(), "talent_screen_readonly"), "16b-3: same-seat ReadOnly foreground blocks fall-through to lower investable TalentScreen")
    eq(game:SeatHero(1).SlottedSpell.Talents[1][1].Invested, nil, "16b-3: lower TalentScreen untouched while ReadOnly is on top")

    -- Close ReadOnly top -> lower TalentScreen promoted and invests cleanly!
    fx.g.thread(function()
      game:InSeatContext(1, fx.g.LeaveTalentTree, tsRoTop, {})
    end)
    stepFrames(180)
    eq(fx.g.ActiveScreens.TalentScreen, tsLower, "16b-3: lower investable TalentScreen restored after ReadOnly closes")
    c1:send(Messages.eTalentInvest(sendEnv(1), { opToken = 1815, col = 1, row = 1 }), { lane = NetBudget.LANE_EVENT })
    c1:flush()
    now = now + NetBudget.SIM_DT; server:step()
    stepFrames(120)
    eq(game:SeatHero(1).SlottedSpell.Talents[1][1].Invested, true, "16b-3: lower investable TalentScreen invested cleanly after ReadOnly closed")
    eq(room.ExitsUnlocked, true, "16b-3: exits unlocked after investable TalentScreen closed")
  end

  -- 16c. Major #3 (r17_door_ready & r17_door): CheckRoomExitsReady hook blocks ExitDoorCheck
  --      and retail AttemptUseDoor during the post-OnScreenCloseStarted (Closing=true) /
  --      pre-grant (SlottedSpell==nil) window, and admits & unlocks once grant finishes.
  do
    fx.registerGuestHero(game, 2, hero2, 110, 200)
    game:RefreshSeatContext()
    for _, initialUnlocked in ipairs({ true, false }) do
      game:InSeatContext(1, function() fx.g.GameState.Resources.Money = 300 end)
      game:InSeatContext(2, function() fx.g.GameState.Resources.Money = 300 end)
      room.ExitsUnlocked = initialUnlocked
      game:SeatHero(1).SlottedSpell = nil
      game:SeatHero(1).Traits = {}
      game:SeatHero(1).TraitDictionary = {}
      game:SeatHero(2).SlottedSpell = nil
      game:SeatHero(2).Traits = {}
      game:SeatHero(2).TraitDictionary = {}
      fx.g.SessionMapState.SelectedSpells = { "SpellTimeSlow", "SpellLaser", "SpellMeteor" }
      fx.g.SessionMapState.DuoTalentEligibleSpell = {}
      disabledTargets[8620] = nil

      local readyDoor = { Name = "ExitDoor", ObjectId = 8630, ReadyToUse = true, UnlockedUseSound = "Door" }
      fx.g.MapState.OfferedExitDoors = { [8630] = readyDoor }
      local beganLeave = false
      fx.g.LeaveRoom = function() beganLeave = true end

      local item = {
        Name = "SpellDrop", ObjectId = 8620, OnUsedFunctionName = "OpenSpellScreen",
        ResourceCosts = { Money = 100 }, ManualRecordUse = true, StripRequirements = true,
      }
      fx.positions[8620] = { X = 106, Y = 200 }
      fx.g.MapState.ActiveObstacles[8620] = item
      room.Store = { StoreOptions = { { Name = "SpellDrop" } }, SpawnedStoreItems = { item } }

      fx.g.thread(function() game:InSeatContext(1, fx.g.OpenSpellScreen, item, {}, game:SeatHero(1)) end)
      local s1 = assert(fx.g.ActiveScreens.SpellScreen)
      fx.g.thread(function() game:InSeatContext(2, fx.g.OpenSpellScreen, item, {}, game:SeatHero(2)) end)
      local s2 = assert(fx.g.ActiveScreens.SpellScreen)
      ok(s2 ~= s1, "16c: distinct overlapping SpellScreens")
      stepFrames(240)

      -- Seat 2 clicks locally -> advance 9 frames into post-OnScreenCloseStarted / pre-grant window!
      fx.g.NotifyResultsTable.ScreenInputSpellScreen = s2.Components.PurchaseButton1.Id
      fx.g.notifyExistingWaiters("ScreenInputSpellScreen")
      stepFrames(9)
      eq(s2.Closing, true, "16c: Seat 2 screen entered Closing=true")
      eq(s2._h2tSpellLocalAcceptInFlight, true, "16c: Seat 2 local accept still in flight")
      eq(game:SeatHero(2).SlottedSpell, nil, "16c: Seat 2 SlottedSpell still nil before grant")
      eq(game:ExitDoorCheck(8630), nil, "16c: ExitDoorCheck blocked before Seat 1 remote claim")

      -- Seat 1 claims over network -> ActiveScreens.SpellScreen becomes nil while Seat 2 STILL awaits grant!
      now = now + NetBudget.SIM_DT; server:step()
      c1:send(Messages.eSpellChoose(sendEnv(1), { opToken = initialUnlocked and 1821 or 1822, spellIdx = 1 }), { lane = NetBudget.LANE_EVENT })
      c1:flush()
      now = now + NetBudget.SIM_DT; server:step()
      eq(fx.g.ActiveScreens.SpellScreen, nil, "16c: ActiveScreens.SpellScreen nil in pre-grant window")
      eq(game:SeatHero(2).SlottedSpell, nil, "16c: Seat 2 still awaiting local grant at line 360")
      eq(fx.g.CheckRoomExitsReady(room), false, "16c: hooked CheckRoomExitsReady false during pre-grant window")
      eq(game:ExitDoorCheck(8630), nil, "16c: ExitDoorCheck refuses door during pre-grant window")

      local Hooks = fx.env.import("hack/hooks.lua")
      local retailAttemptUseDoor = Hooks.original(game:Hooks(), fx.g, "AttemptUseDoor") or fx.g.AttemptUseDoor
      game:InSeatContext(1, retailAttemptUseDoor, readyDoor, {})
      eq(readyDoor.InUse, nil, "16c: retail AttemptUseDoor did NOT mark door.InUse")
      eq(beganLeave, false, "16c: retail AttemptUseDoor did NOT call LeaveRoom before Seat 2 grant")
      if not initialUnlocked then
        eq(room.ExitsUnlocked, false, "16c: locked room stays locked before Seat 2 grant")
      end

      -- Advance frames so Seat 2 finishes grant & AcceptAndCloseSpellScreen returns!
      stepFrames(300)
      ok(game:SeatHero(2).SlottedSpell ~= nil, "16c: Seat 2 received local spell grant")
      eq(s2._h2tSpellLocalAcceptInFlight, nil, "16c: Seat 2 local accept flag cleared")
      eq(fx.g.CheckRoomExitsReady(room), true, "16c: CheckRoomExitsReady true after Seat 2 grant")
      eq(room.ExitsUnlocked, true, "16c: room exits unlocked after Seat 2 grant")
      eq(game:ExitDoorCheck(8630), readyDoor, "16c: ExitDoorCheck now admits ready door")
      game:InSeatContext(1, retailAttemptUseDoor, readyDoor, {})
      eq(beganLeave, true, "16c: retail AttemptUseDoor succeeds after Seat 2 grant completes")
    end
  end

  -- 16d. Opus R17 Minor: error inside AcceptAndCloseSpellScreen releases
  --      AcceptAndCloseSpellScreen input block when no other accept is in flight.
  do
    local fxErr = makeEnv()
    local SessionErr = fxErr.env.import("protocol/session.lua")
    local GameErr = fxErr.env.import("hack/game.lua")
    local sessionErr = SessionErr.new("serve", 4)
    local gameErr = GameErr.new(sessionErr)
    gameErr.map = "F_Combat01"
    gameErr.roomLoad = {
      room = fxErr.g.CurrentRun.CurrentRoom, name = "F_Combat01", generation = 1,
      mapState = fxErr.g.SessionMapState, run = fxErr.g.CurrentRun, encounters = {}, encounterSerial = 0, id = 1,
    }
    local blocks = {}
    fxErr.g.AddInputBlock = function(a) if type(a) == "table" and a.Name then blocks[a.Name] = true end end
    fxErr.g.RemoveInputBlock = function(a) if type(a) == "table" and a.Name then blocks[a.Name] = nil end end
    fxErr.g.AcceptAndCloseSpellScreen = function()
      fxErr.g.AddInputBlock({ Name = "AcceptAndCloseSpellScreen" })
      error("simulated retail failure inside AcceptAndCloseSpellScreen")
    end
    gameErr:InstallHooks()

    local errScreen = { Name = "SpellScreen", Components = {} }
    local okAccept, errMsg = pcall(fxErr.g.AcceptAndCloseSpellScreen, errScreen, {})
    eq(okAccept, false, "16d: error propagated from AcceptAndCloseSpellScreen")
    ok(tostring(errMsg):find("simulated retail failure", 1, true) ~= nil, "16d: original error message preserved")
    eq(blocks["AcceptAndCloseSpellScreen"], nil, "16d: AcceptAndCloseSpellScreen input block released on error")
    eq(errScreen._h2tSpellLocalAcceptInFlight, nil, "16d: in-flight flag cleared on error")
    eq(gameErr._inFlightLocalSpellAccepts[errScreen], nil, "16d: in-flight table entry cleared on error")
  end
end)

-- ============================================================================
-- Test 17: Astra R18 & Opus R18 Closure — ReadOnly Pending Unlock, Cancelled
--          Input Block Release, Stale-Room Coroutine Gate & Error Cleanup
--   17a. Opus R18 Blocker (r18_readonly_exit): SeatUseCheckRoomExitsReady records
--        _pendingExitUnlockRoom when blocking a one-shot room-clear unlock during
--        a ReadOnly TalentScreen, unlocks once inspection closes (and stays locked
--        if enemies remain).
--   17b. Astra R18 Blocker #1 (r18_walk): LoadMap / KillNonPersistentThreads (and
--        direct room-change prune) cancelling in-flight AcceptAndCloseSpellScreen
--        releases Seat 1's AcceptAndCloseSpellScreen input block so Seat 1 walks
--        freely in the next room while Seat 2 is isolated.
--   17c. Astra R18 Major #2 (r18_resume): Stale-room TryCloseTalentTree and
--        AcceptAndCloseSpellScreen coroutines resuming after a direct room
--        transition cannot unlock the next room (weak _coStartRoom gate).
--   17d. Astra R18 Major #3 (r18_error): Error inside AcceptAndCloseSpellScreen
--        (e.g. SetAnimation SpellScreenOut) and TryCloseTalentTree releases move
--        lock, CombatUIHide, hero protections, ActiveScreens, and input block.
--   17e. Astra R18 Major #4 (r18_preopen): Pre-open error inside OpenSpellScreen
--        (e.g. HasResources) or OpenTalentScreen before OnScreenOpened leaves
--        the already-open menu, KeepOpen, and offer/session completely intact.
-- ============================================================================
runTest("17. Astra R18 & Opus R18 Closure: ReadOnly pending unlock, cancelled input block, stale-room coroutine gate & error-path cleanup", function()
  local fx = makeEnv()
  local Session = fx.env.import("protocol/session.lua")
  local Game = fx.env.import("hack/game.lua")
  local Server = fx.env.import("authority/server.lua")
  local SeatContext = fx.env.import("hack/seat_context.lua")
  local Messages = fx.env.import("protocol/messages.lua")
  local NetBudget = fx.env.import("protocol/net_budget.lua")
  local SteamTransport = fx.env.import("net/steam_transport.lua")
  local BinWire = fx.env.import("protocol/bin_wire.lua")

  local function empty() end
  fx.g.SessionMapState.PlayerMoveBlocks = {}
  fx.g.SessionMapState.PlayerControlBlocks = {}
  fx.g.SessionMapState.AllTalentsInvested = false
  fx.g.SessionMapState.WeaponsDisabled = false
  fx.g.SessionMapState.ElapsedTimeMultiplierIgnores = {}
  fx.g.SessionMapState.PresentationQueue = {}
  fx.g.FrameState = {}
  fx.g.ActiveScreenOrder = {}
  fx.g.GamepadCursorRequests = {}
  fx.g.GamepadNavigationDefaults = {
    "FreeFormSelectStepDistance",
    "FreeFormSelectWrapY",
    "ExclusiveInteractGroup",
  }
  fx.g.GameState.ScreensViewed = {}
  fx.g.GameState.Resources = { Money = 500 }
  fx.g.CurrentRun.ScreenViewRecord = {}
  fx.g.CurrentRun.ActiveBounty = nil
  fx.g.CurrentRun.BlockTimerFlags = {}
  fx.g.CurrentRun.CurrentRoom.ActiveEncounters = {}
  fx.g.CurrentRun.CurrentRoom.ExitsUnlocked = false
  fx.g.CurrentRun.Hero.HeroTraitValuesCache = {}
  fx.g.CurrentRun.Hero.ImmuneToForceFlags = {}
  fx.g.CurrentRun.Hero.InvulnerableFlags = {}
  fx.g.CurrentRun.Hero.UntargetableFlags = {}
  fx.g.UIData = { TalentMenuId = "TalentMenu", SpellMenuId = "SpellMenu", BoonMenuId = "BoonMenu", ZeroMouseFlags = {} }
  fx.g.ConfigOptionCache = { HUDOpacity = 1, ShowUIAnimations = true }
  fx.g.GlobalVoiceLines = {}
  fx.g.WeaponSets = { HeroAllWeapons = {}, HeroPrimaryWeapons = {}, HeroSecondaryWeapons = {} }
  fx.g.WeaponSetLookups = { HeroSecondaryWeaponsLinked = {} }
  fx.g.ScreenAnchors = {}
  fx.g.NotifyResultsTable = {}
  fx.g._events = {}
  fx.g.CombatUI = { AutoHideEnabled = false, HideThreadName = "auto" }
  fx.g.MapState.BlockTimerFlags = {}
  fx.g.MapState.EquippedWeapons = {}
  fx.g.MapState.CombatUIHide = {}
  fx.g.MapState.ObjectiveUIHide = {}
  fx.g.RoomThreadName = "RoomThread"
  fx.g.RoomData = { BaseRoom = {} }
  fx.g.GetComponentByHotkey = function() return nil end
  fx.g.HasExchangeOnLoot = function() return false end
  fx.g.HasHeroTraitValue = function() return false end
  fx.g.SpellData = {
    SpellTimeSlow = { Name = "SpellTimeSlow", TraitName = "SpellTimeSlowTrait", Talents = { Legendary = {} } },
    SpellLaser = { Name = "SpellLaser", TraitName = "SpellLaserTrait", Talents = { Legendary = {} } },
    SpellMeteor = { Name = "SpellMeteor", TraitName = "SpellMeteorTrait", Talents = { Legendary = {} } },
  }
  fx.g.TraitData = {
    SpellTimeSlowTrait = { Name = "SpellTimeSlowTrait", Icon = "IconTimeSlow" },
    SpellLaserTrait = { Name = "SpellLaserTrait", Icon = "IconLaser" },
    SpellMeteorTrait = { Name = "SpellMeteorTrait", Icon = "IconMeteor" },
    TalentNode1 = { Name = "TalentNode1", Icon = "IconNode1" },
    TalentNode2 = { Name = "TalentNode2", Icon = "IconNode2" },
    TalentNode3 = { Name = "TalentNode3", Icon = "IconNode3" },
  }
  fx.g.SpellTalentData = {
    InitialBonuses = {
      [1] = { Animation = "MoonPhase1", Text = "Bonus1", BonusPoints = 2 },
      [2] = { Animation = "MoonPhase2", Text = "Bonus2", BonusPoints = 1 },
      [3] = { Animation = "MoonPhase3", Text = "Bonus3", BonusPoints = 0 },
    },
    ServeDuoGameRequirements = {},
  }
  fx.g.Color = { Transparent = { 0, 0, 0, 0 } }
  fx.g.ScreenCenterNativeOffsetX = 0
  fx.g.ScreenCenterNativeOffsetY = 0
  fx.g.DefaultControlGroups = { "Move", "Attack1", "Attack2", "Attack3", "Rush", "Use", "Shout" }
  fx.g.AllCombatControls = { "Attack1", "Attack2", "Attack3", "Rush", "Use", "Shout" }
  fx.g.MoveControls = { "Move" }

  local activeInputBlocks = {}
  for _, name in ipairs({
    "SetInvulnerable", "SetVulnerable", "Damage",
    "UpdateTalentContextualAction", "InvalidTalentActionPresentation", "StopSound",
    "SetThreadWait", "AdjustFullscreenBloom", "AdjustColorGrading", "DrawScreenRelative",
    "ShakeScreen", "GetNarrativeDataValue", "GetRandomEligibleTextLines",
    "GenericScreenCloseFinishedPresentation", "NotifyOnInteractOrControlPressed",
    "UpdateTimerDependentTraits", "RandomSynchronize",
    "DebugPrint", "HideAllUseButtons", "ShowAllUseButtons", "GenericScreenOpenStartPresentation",
    "GenericScreenClosePresentation", "StartHideAfterDelayThread", "CheckQuestStatus",
    "HideTopMenuScreenTooltips", "ModifyTextBox", "ClearUseTarget", "InvalidateCheckpoint",
    "AltAspectRatioFramesShow", "AltAspectRatioFramesHide", "LoadVoiceBanks",
    "SetAlpha", "RemoveScreenEdgeIndicator", "RecordConsumableItem", "SetAnimation",
    "SetThingProperty", "UseableOn", "ToggleControl", "SetPlayerPhasing",
    "SetPlayerUnphasing", "TalentScreenCloseFinishedPresentation",
    "SpellDropInteractPresentationEnd", "UpdateTalentButtonsPresentation", "CreateTextBox",
    "CreateTextBoxWithFormat", "SetInteractProperty", "AttachLua", "TeleportCursor",
    "CreateAnimation", "OpenSpellScreenPresentation", "CloseSpellScreenPresentation",
    "SpellReadyPresentation", "SetTraitTextData", "killTaggedThreads", "CheckObjectiveSet",
    "UseHeroTraitsWithValue", "AngleTowardTarget", "GodLootPickupPresentation",
    "HandleCharonPurchase", "UpdateTraitSummary", "HideTraitUI", "HideMoneyUI", "HideRerollUI",
    "HideResourceUIs", "HideManaMeter", "HideHealthUI", "HideAmmoUI", "HideDaggerUI",
    "HideAxeUI", "HideLobUI", "HideSuitUI", "ShowManaMeter", "ShowAmmoUI", "ShowAxeUI",
    "ShowSuitUI", "ShowLobUI", "ShowDaggerUI", "ShowHealthUI", "ShowTraitUI",
    "ShowResourceUIs", "ShowObjectivesUI", "HideAfterDelay", "CreateTalentLink",
    "SetUnitProperty", "SetScale", "Flash", "StopAnimation", "HighlightTalentButton",
    "TalentScreenSelectPresentation", "TalentScreenOpenPresentation", "OpenTalentScreenPresentation",
    "SetWeaponProperty", "RemoveFromGroup", "AddToGroup",
    "SetColor", "Move", "Stop", "Halt", "EndAutoLock", "ToggleMove", "UpdateRerollUI",
    "SetPlayerVulnerablePresentation", "DestroyTextBox",
    "draw", "DoRumble", "DestroyOnDelay", "RecordUse", "RefillMana",
    "MarkObjectiveComplete", "SetAdvancedTooltipMixing",
    "ShowGunUI", "HideGunUI", "HideObjectivesUI", "HideRunIntro", "HideCombatUIThread",
    "ToggleCombatControl", "TogglePlayerMove", "SetConfigOption", "CreateScreenFromData",
    "UpdateHeroTraitDictionary", "ShowTraitTrayScreen", "PlayTextLines",
    "PlaySound", "PlayVoiceLines", "CannotUseDoorPresentation",
    "DeferredCombatPresentation", "DeferredUIScripts", "DeferredAudioScripts",
  }) do
    if fx.g[name] == nil then fx.g[name] = empty end
  end
  fx.g.AddInputBlock = function(args)
    if type(args) == "table" and args.Name then activeInputBlocks[args.Name] = true end
  end
  fx.g.RemoveInputBlock = function(args)
    if type(args) == "table" and args.Name then activeInputBlocks[args.Name] = nil end
  end
  fx.g.IsInputAllowed = function()
    return next(activeInputBlocks) == nil
  end
  fx.g.GetConfigOptionValue = function() return false end
  fx.g.HeroHasTrait = function() return false end
  fx.g.GetHeroTrait = function() return { Name = "SpellTimeSlowTrait", Icon = "IconTimeSlow" } end
  fx.g.GetProcessedTraitData = function(args) return deepCopy(fx.g.TraitData[args.TraitName] or { Name = args.TraitName }) end
  fx.g.GetTraitTooltip = function(td) return td and td.Name or "Trait" end
  fx.g.GetTraitFrame = function() return "Frame" end
  fx.g.HasActiveQuestForName = function() return false end
  fx.g.HasRoomRequiredObject = function() return false end
  fx.g.HasResources = function(costs)
    if type(costs) ~= "table" then return true end
    for k, amt in pairs(costs) do
      if (fx.g.GameState.Resources[k] or 0) < amt then return false end
    end
    return true
  end
  fx.g.SpendResources = function(costs)
    if type(costs) ~= "table" then return end
    for k, amt in pairs(costs) do
      fx.g.GameState.Resources[k] = (fx.g.GameState.Resources[k] or 0) - amt
    end
  end
  fx.g.GetResourceAmount = function(k) return fx.g.GameState.Resources[k] or 0 end
  local unlockCalls = 0
  fx.g.UnlockRoomExits = function(_, targetRoom)
    unlockCalls = unlockCalls + 1
    if type(targetRoom) == "table" then targetRoom.ExitsUnlocked = true end
  end
  fx.g.TableClear = function(t) if type(t) == "table" then for k in pairs(t) do t[k] = nil end end end
  fx.g.TableLength = function(t)
    local n = 0
    if type(t) == "table" then for _ in pairs(t) do n = n + 1 end end
    return n
  end
  fx.g.ConcatTableValues = function(dst, src)
    if type(dst) ~= "table" or type(src) ~= "table" then return dst end
    for _, v in ipairs(src) do dst[#dst + 1] = v end
    return dst
  end
  fx.g.RemoveFirstIndexValue = function(t)
    if type(t) == "table" and #t > 0 then return table.remove(t, 1) end
    return nil
  end
  fx.g.RemoveValueAndCollapse = function(t, val)
    if type(t) ~= "table" then return false end
    for i = #t, 1, -1 do
      if t[i] == val then table.remove(t, i); return true end
    end
    return false
  end
  fx.g.Contains = function(t, val)
    if type(t) ~= "table" then return false end
    for _, v in pairs(t) do if v == val then return true end end
    return false
  end
  fx.g.GetAllIds = function(comps)
    local ids = {}
    if type(comps) == "table" then
      for _, v in pairs(comps) do
        if type(v) == "table" and type(v.Id) == "number" then ids[#ids + 1] = v.Id end
      end
    end
    return ids
  end
  local nextCompId = 9800
  fx.g.CreateScreenComponent = function(tbl)
    nextCompId = nextCompId + 1
    local c = shallowCopy(tbl or {})
    c.Id = nextCompId
    return c
  end
  fx.g.CreateTalentTree = function()
    return {
      [1] = {
        [1] = { Name = "TalentNode1", Rarity = "Common" },
        [2] = { Name = "TalentNode2", Rarity = "Common" },
      },
      [2] = {
        [1] = { Name = "TalentNode3", Rarity = "Rare", LinkFrom = { 1, 2 } },
      },
    }
  end
  fx.g.CreateScreenObstacle = function() return 45 end
  fx.g.CreateTalentTreeIcons = function(sc)
    local tree = fx.g.CurrentRun.Hero.SlottedSpell.Talents
    for colIdx, col in ipairs(tree) do
      for rowIdx, node in pairs(col) do
        local comp = fx.g.CreateScreenComponent({ Name = "ButtonTalent" })
        comp.TalentColumn = colIdx
        comp.TalentRow = rowIdx
        comp.Data = node
        comp.Valid = true
        comp.LinkObjects = {}
        comp.OnPressedFunctionName = "OnTalentPressed"
        sc.Components["TalentObject" .. colIdx .. "_" .. rowIdx] = comp
      end
    end
  end
  fx.g.ScreenData = {
    SpellScreen = {
      Name = "SpellScreen",
      BlockExitsReady = true,
      StartX = 0, StartY = 0, SpacerY = 100,
      Components = {
        Background = { Id = 9701 },
        TitleText = { Id = 9702 },
        FlavorText = { Id = 9703 },
        SelectButton = { Id = 9704 },
      },
      ComponentData = { Background = {} },
    },
    TalentScreen = {
      Name = "TalentScreen",
      BlockExitsReady = true,
      DefaultTalentScale = 1,
      Components = {
        BackgroundImage = { Id = 9711 },
        SpellIcon = { Id = 9712 },
        SpellFrame = { Id = 9713 },
        SpellText = { Id = 9714 },
        SpellDescription = { Id = 9715 },
        TitleText = { Id = 9716 },
        FlavorText = { Id = 9717 },
        CloseButton = { Id = 9718 },
        TalentPointText = { Id = 9719 },
        TalentPin = { Id = 9720 },
        TalentHover = { Id = 9721 },
      },
      ComponentData = { BackgroundImage = {} },
    },
    UpgradeChoice = {
      PurchaseButton = { Name = "ButtonSpell" },
      Highlight = {}, Icon = {}, IconOffsetX = 0, IconOffsetY = 0,
      TitleText = {}, DescriptionText = {}, TooltipOffsetX = 0, LineHeight = 20,
      StatLineLeft = {}, StatLineRight = {}, QuestIconOffsetX = 0, QuestIconOffsetY = 0,
      ButtonOffsetX = 0, Frame = {}, BonusIconOffsetX = 0, BonusIconOffsetY = 0,
      SpellDuoIconOffsetX = 0, SpellDuoIconOffsetY = 0,
    },
  }

  local retailEnv = setmetatable({}, {
    __index = function(_, k)
      local v = fx.g[k]
      if v ~= nil then return v end
      return _G[k]
    end,
    __newindex = function(_, k, v) fx.g[k] = v end,
  })
  for _, item in ipairs({
    { "HUDLogic.lua", "UnblockCombatUI" },
    { "HUDLogic.lua", "ShowCombatUI" },
    { "HUDLogic.lua", "HideCombatUI" },
    { "UILogic.lua", "AreScreensActive" },
    { "UILogic.lua", "OnScreenOpened" },
    { "UILogic.lua", "IsScreenOpen" },
    { "UILogic.lua", "GetTopScreen" },
    { "UILogic.lua", "GetComponentById" },
    { "UILogic.lua", "OnScreenCloseStarted" },
    { "UILogic.lua", "OnScreenCloseFinished" },
    { "UILogic.lua", "HandleScreenInput" },
    { "UILogic.lua", "CloseScreen" },
    { "UILogic.lua", "EnableGamepadCursor" },
    { "UILogic.lua", "DisableGamepadCursor" },
    { "UILogic.lua", "ZeroMouseTether" },
    { "UILogic.lua", "UnzeroMouseTether" },
    { "UILogic.lua", "SetGamepadNavigation" },
    { "UILogic.lua", "FreezePlayerUnit" },
    { "UILogic.lua", "UnfreezePlayerUnit" },
    { "InteractLogic.lua", "ClearCombatControlBlock" },
    { "InteractLogic.lua", "ToggleCombatControl" },
    { "InteractLogic.lua", "TogglePlayerMove" },
    { "InteractLogic.lua", "AddControlBlock" },
    { "InteractLogic.lua", "RemoveControlBlock" },
    { "InteractLogic.lua", "AddInteractBlock" },
    { "InteractLogic.lua", "RemoveInteractBlock" },
    { "InteractLogic.lua", "UseConsumableItem" },
    { "InteractPresentation.lua", "PlayInteractAnimation" },
    { "InteractPresentation.lua", "RemoveInteractAnimationInputBlock" },
    { "ResourceLogic.lua", "HasResourceCost" },
    { "StoreLogic.lua", "RemoveStoreItem" },
    { "RunLogic.lua", "AddTimerBlock" },
    { "RunLogic.lua", "RemoveTimerBlock" },
    { "RunLogic.lua", "HasTimerBlock" },
    { "RoomLogic.lua", "CheckRoomExitsReady" },
    { "CombatLogic.lua", "SetPlayerInvulnerable" },
    { "CombatLogic.lua", "SetPlayerVulnerable" },
    { "CombatLogic.lua", "AddPlayerImmuneToForce" },
    { "CombatLogic.lua", "RemovePlayerImmuneToForce" },
    { "SpellLogic.lua", "UpdateTalentPointInvestedCache" },
    { "EventPresentation.lua", "LootPickupPresentation" },
    { "RoomPresentation.lua", "ConsumableUsedPresentation" },
    { "SpellPresentation.lua", "SelectSpellPresentation" },
    { "SpellScreenLogic.lua", "OpenSpellScreen" },
    { "SpellScreenLogic.lua", "GetEligibleSpells" },
    { "SpellScreenLogic.lua", "CreateSpellButtons" },
    { "SpellScreenLogic.lua", "AcceptAndCloseSpellScreen" },
    { "TalentScreenLogic.lua", "OpenTalentScreen" },
    { "TalentScreenLogic.lua", "UpdateTalentButtons" },
    { "TalentScreenLogic.lua", "UpdateAdditionalTalentPointButton" },
    { "TalentScreenLogic.lua", "RecreateTalentTree" },
    { "TalentScreenLogic.lua", "LeaveTalentTree" },
    { "TalentScreenLogic.lua", "TryCloseTalentTree" },
    { "TalentScreenLogic.lua", "OnTalentPressed" },
  }) do
    loadRetailFunction(item[1], item[2], retailEnv)
  end

  local mainFile = assert(io.open(SCRIPTS_DIR .. "/Main.lua", "r"))
  local mainSrc = mainFile:read("*a")
  mainFile:close()
  assert(load(mainSrc:sub(1, assert(mainSrc:find("function draw(", 1, true)) - 1), "retail-main-scheduler", "t", retailEnv))()
  loadRetailFunction("Main.lua", "LoadMap", retailEnv)
  fx.g.thread(function() end)

  local session = Session.new("serve", 4)
  local game = Game.new(session)
  game.map = "F_Combat01"
  game.roomSerial = 1
  game.roomLoad = {
    room = fx.g.CurrentRun.CurrentRoom, name = "F_Combat01", generation = 1,
    mapState = fx.g.SessionMapState, run = fx.g.CurrentRun, encounters = {}, encounterSerial = 0, id = 1,
  }
  game:InstallHooks()
  assert(SeatContext.install(game:SeatContext(), fx.g))

  local now = 10.0
  local clock = function() return now end
  local pipe = makeSteamPipe()
  local server = assert(Server.liveSteam(pipe.serverApi, 0, game, clock))
  local _, c1 = pipe.connectClient("76561198000998001", SteamTransport, clock)
  c1:send(Messages.hello("Alice", nil, 2, nil, BinWire.VERSION)); c1:flush()
  local _, c2 = pipe.connectClient("76561198000998002", SteamTransport, clock)
  c2:send(Messages.hello("Bob", nil, 2, nil, BinWire.VERSION)); c2:flush()
  server:step(); c1:drain(); c2:drain()

  local hero2 = deepCopy(fx.g.CurrentRun.Hero)
  hero2.ObjectId = 1000002
  hero2.Name = "_GuestHero2"
  hero2.HeroTraitValuesCache = {}
  fx.registerGuestHero(game, 2, hero2, 110, 200)
  game:RefreshSeatContext()

  local room = fx.g.CurrentRun.CurrentRoom
  local simFrame = 0
  local function stepFrames(count)
    for _ = 1, count do
      simFrame = simFrame + 1
      fx.g.update(simFrame / 60, simFrame / 60)
    end
  end
  local function sendEnv(seatId)
    local adj = server:ensureAdjudicate()
    local st = assert(adj:getSeat(seatId))
    return Messages.env(seatId, st.seatGen, adj.roomInst, st.tpEpoch, server.tick, now)
  end

  -- 17a. Opus R18 Blocker (r18_readonly_exit): One-shot room-clear CheckRoomExitsReady
  --      during a ReadOnly TalentScreen records _pendingExitUnlockRoom, unlocks when
  --      inspection closes (and stays locked if active encounter is still incomplete).
  do
    room.ExitsUnlocked = false
    unlockCalls = 0
    -- Case A: active encounter still incomplete -> closing ReadOnly inspection MUST NOT unlock.
    room.ActiveEncounters = { { Name = "GeneratedF01", Completed = false } }
    local ro1 = { Name = "TalentScreen", ReadOnly = true, Components = {}, _h2tScreenOwnerSeat = 1 }
    fx.g.OnScreenOpened(ro1, {})
    eq(fx.g.CheckRoomExitsReady(room), false, "17a-alive: CheckRoomExitsReady blocked during ReadOnly inspection")
    eq(game._pendingExitUnlockRoom, room, "17a-alive: _pendingExitUnlockRoom recorded during ReadOnly inspection")
    fx.g.OnScreenCloseStarted(ro1)
    fx.g.OnScreenCloseFinished(ro1)
    eq(room.ExitsUnlocked, false, "17a-alive: exits stay locked when encounter is incomplete after ReadOnly close")
    eq(unlockCalls, 0, "17a-alive: UnlockRoomExits not called while encounter incomplete")
    eq(game._pendingExitUnlockRoom, nil, "17a-alive: _pendingExitUnlockRoom cleared after non-ready retry")

    -- Case B: last enemy dies (encounter completes) during ReadOnly inspection -> closing inspection unlocks exits!
    room.ActiveEncounters = { { Name = "GeneratedF01", Completed = true } }
    local ro2 = { Name = "TalentScreen", ReadOnly = true, Components = {}, _h2tScreenOwnerSeat = 1 }
    fx.g.OnScreenOpened(ro2, {})
    if fx.g.CheckRoomExitsReady(room) then
      fx.g.UnlockRoomExits(fx.g.CurrentRun, room)
    end
    eq(unlockCalls, 0, "17a-clear: UnlockRoomExits deferred while ReadOnly inspection is open")
    eq(room.ExitsUnlocked, false, "17a-clear: exits stay locked while ReadOnly inspection is open")
    eq(game._pendingExitUnlockRoom, room, "17a-clear: _pendingExitUnlockRoom recorded for deferred unlock")
    fx.g.OnScreenCloseStarted(ro2)
    fx.g.OnScreenCloseFinished(ro2)
    eq(unlockCalls, 1, "17a-clear: UnlockRoomExits ran once after ReadOnly inspection closed")
    eq(room.ExitsUnlocked, true, "17a-clear: room exits unlocked after ReadOnly inspection closed")
    eq(game._pendingExitUnlockRoom, nil, "17a-clear: _pendingExitUnlockRoom cleared after unlock")
    eq(fx.g.CheckRoomExitsReady(room), true, "17a-clear: CheckRoomExitsReady now true")
    room.ActiveEncounters = {}
  end

  -- 17b. Astra R18 Blocker #1 (r18_walk): LoadMap + KillNonPersistentThreads cancelling
  --      in-flight AcceptAndCloseSpellScreen releases Seat 1's AcceptAndCloseSpellScreen
  --      input block so Seat 1 walks freely in the next room (and Seat 2 stays isolated).
  do
    room.ExitsUnlocked = true
    game:SeatHero(1).SlottedSpell = nil
    game:SeatHero(1).Traits = {}
    game:SeatHero(1).TraitDictionary = {}
    fx.g.SessionMapState.SelectedSpells = { "SpellTimeSlow", "SpellLaser", "SpellMeteor" }
    fx.g.SessionMapState.DuoTalentEligibleSpell = {}
    local item1 = { Name = "SpellDrop", ObjectId = 8701, StripRequirements = true }
    fx.g.thread(function()
      game:InSeatContext(1, fx.g.OpenSpellScreen, item1, {}, game:SeatHero(1))
    end)
    local sc1 = assert(fx.g.ActiveScreens.SpellScreen)
    stepFrames(240)
    ok(sc1.Components.PurchaseButton1 ~= nil, "17b: room 1 SpellScreen created buttons")

    fx.g.NotifyResultsTable.ScreenInputSpellScreen = sc1.Components.PurchaseButton1.Id
    fx.g.notifyExistingWaiters("ScreenInputSpellScreen")
    stepFrames(9)
    eq(sc1.Closing, true, "17b: sc1 entered Closing=true")
    eq(sc1._h2tSpellLocalAcceptInFlight, true, "17b: AcceptAndCloseSpellScreen in flight")
    eq(game:SeatHero(1).SlottedSpell, nil, "17b: cancelled before SlottedSpell grant")
    ok(game:SeatStockBlocks(1).reasons["stock:AcceptAndCloseSpellScreen"] == true,
      "17b: Seat 1 holds AcceptAndCloseSpellScreen input block before LoadMap")

    fx.g.LoadMapInternal = function(args)
      fx.g.SessionState.MapLoads = fx.g.SessionState.MapLoads + 1
      fx.g.SessionMapState = deepCopy(fx.g.SessionMapState)
      fx.g.CurrentRun.CurrentRoom = deepCopy(room)
      room = fx.g.CurrentRun.CurrentRoom
      fx.g.ActiveScreens = {}
      fx.g.ActiveScreenOrder = {}
      fx.g.ScreenAnchors = {}
      fx.g.MapState.CombatUIHide = {}
      fx.g.MapState.ObjectiveUIHide = {}
      fx.g.CurrentRun.Hero.InvulnerableFlags = {}
      fx.g.CurrentRun.Hero.ImmuneToForceFlags = {}
      fx.g.CurrentRun.Hero.UntargetableFlags = {}
      room.Name = args.Name
      room.ExitsUnlocked = false
      game:OnMap(room.Name)
    end
    fx.g.thread(fx.g.LoadMap, { Name = "F_Combat02" })
    stepFrames(240)
    eq(room.Name, "F_Combat02", "17b: loaded F_Combat02")
    eq(game._inFlightLocalSpellAccepts[sc1], nil, "17b: KillNonPersistentThreads cleared in-flight spell accept")
    eq(sc1._h2tSpellLocalAcceptInFlight, nil, "17b: cleared _h2tSpellLocalAcceptInFlight")
    local blk1 = game:SeatInputBlock(1)
    eq(blk1 and blk1.reasons["stock:AcceptAndCloseSpellScreen"] or nil, nil,
      "17b: Seat 1 stock:AcceptAndCloseSpellScreen input block released on LoadMap cancel")
    eq(game:InSeatContext(1, fx.g.IsInputAllowed, {}), true,
      "17b: Seat 1 IsInputAllowed == true in F_Combat02")
    now = now + NetBudget.SIM_DT; server:step()
    local adj = server:ensureAdjudicate()
    for seat = 1, 2 do
      local st = assert(adj:getSeat(seat))
      local w = adj:handlePose(Messages.ePose(sendEnv(seat), {
        x = st.pose.x + adj.poseBaseTol + 1, y = st.pose.y, z = 0,
        vx = 0, vy = 0, vz = 0, aimAngle = 0, mode = "walk", ackSnapTick = 0,
      }), server.tick + 1)
      eq(w.accepted, true, ("17b: seat %d walk accepted in F_Combat02 (reason=%s)"):format(seat, tostring(w.reason)))
    end
  end

  -- 17c. Astra R18 Major #2 (r18_resume): Resuming a stale-room TryCloseTalentTree
  --      or AcceptAndCloseSpellScreen coroutine after a direct room transition MUST NOT
  --      unlock the next room (F_Combat03 / F_Combat04).
  do
    -- 17c-1: Stale-room TryCloseTalentTree coroutine.
    game:SeatHero(1).SlottedSpell = {
      Name = "SpellTimeSlow", TraitName = "SpellTimeSlowTrait", Talents = fx.g.CreateTalentTree(),
    }
    game:InSeatContext(1, function()
      fx.g.CurrentRun.NumTalentPoints = 0
      fx.g.CurrentRun.InvestedTalentPoints = 0
    end)
    room.ExitsUnlocked = false
    fx.g.thread(function()
      game:InSeatContext(1, fx.g.OpenTalentScreen, {}, { Name = "MinorTalentDrop", ObjectId = 8703, AddTalentPoints = 1 })
    end)
    stepFrames(180)
    local talRoom2 = assert(fx.g.ActiveScreens.TalentScreen)
    fx.g.thread(function()
      game:InSeatContext(1, fx.g.OnTalentPressed, talRoom2, talRoom2.Components.TalentObject1_1)
    end)
    eq(talRoom2._h2tTryCloseActive, true, "17c-1: TryCloseTalentTree suspended in room 2")

    -- Direct room transition WITHOUT KillNonPersistentThreads!
    fx.g.ActiveScreens.TalentScreen = nil
    fx.g.SessionState.MapLoads = fx.g.SessionState.MapLoads + 1
    fx.g.SessionMapState = deepCopy(fx.g.SessionMapState)
    fx.g.CurrentRun.CurrentRoom = deepCopy(room)
    room = fx.g.CurrentRun.CurrentRoom
    room.Name = "F_Combat03"
    room.ExitsUnlocked = false
    game:OnMap(room.Name)
    eq(fx.g.CheckRoomExitsReady(room), true, "17c-1: room 3 ready after pruning stale room-2 TryCloseTalentTree")
    stepFrames(240)
    eq(room.ExitsUnlocked, false, "17c-1: stale room-2 TryCloseTalentTree resuming in room 3 MUST NOT unlock room 3")
    eq(game._pendingExitUnlockRoom, nil, "17c-1: stale coroutine did not poison _pendingExitUnlockRoom")
    eq(fx.g.CheckRoomExitsReady(room), true, "17c-1: room 3 remains ready for real room-3 callers")
    fx.g.KillNonPersistentThreads()
    stepFrames(5)

    -- 17c-2: Stale-room AcceptAndCloseSpellScreen coroutine (direct room change without KillNonPersistentThreads).
    game:SeatHero(1).SlottedSpell = nil
    game:SeatHero(1).Traits = {}
    game:SeatHero(1).TraitDictionary = {}
    fx.g.SessionMapState.SelectedSpells = { "SpellTimeSlow", "SpellLaser", "SpellMeteor" }
    local item3 = { Name = "SpellDrop", ObjectId = 8704, StripRequirements = true }
    fx.g.thread(function()
      game:InSeatContext(1, fx.g.OpenSpellScreen, item3, {}, game:SeatHero(1))
    end)
    local sc3 = assert(fx.g.ActiveScreens.SpellScreen)
    stepFrames(240)
    fx.g.NotifyResultsTable.ScreenInputSpellScreen = sc3.Components.PurchaseButton1.Id
    fx.g.notifyExistingWaiters("ScreenInputSpellScreen")
    stepFrames(9)
    eq(sc3._h2tSpellLocalAcceptInFlight, true, "17c-2: AcceptAndCloseSpellScreen suspended in room 3")

    fx.g.ActiveScreens.SpellScreen = nil
    fx.g.SessionState.MapLoads = fx.g.SessionState.MapLoads + 1
    fx.g.SessionMapState = deepCopy(fx.g.SessionMapState)
    fx.g.CurrentRun.CurrentRoom = deepCopy(room)
    room = fx.g.CurrentRun.CurrentRoom
    room.Name = "F_Combat04"
    room.ExitsUnlocked = false
    game:OnMap(room.Name)
    -- Pruning releases Seat 1's cancelled room-3 AcceptAndCloseSpellScreen input block too!
    eq(fx.g.CheckRoomExitsReady(room), true, "17c-2: room 4 ready after pruning stale room-3 AcceptAndCloseSpellScreen")
    local blkDirect = game:SeatInputBlock(1)
    eq(blkDirect and blkDirect.reasons["stock:AcceptAndCloseSpellScreen"] or nil, nil,
      "17c-2: direct room-change prune released stale room-3 AcceptAndCloseSpellScreen input block")
    stepFrames(240)
    eq(room.ExitsUnlocked, false, "17c-2: stale room-3 AcceptAndCloseSpellScreen resuming in room 4 MUST NOT unlock room 4")
    fx.g.KillNonPersistentThreads()
    stepFrames(5)
  end

  -- 17d. Astra R18 Major #3 (r18_error): Error inside AcceptAndCloseSpellScreen (SetAnimation
  --      SpellScreenOut) and TryCloseTalentTree releases move lock, CombatUIHide, hero
  --      protections, ActiveScreens, and input blocks without premature release flag!
  do
    -- 17d-1: AcceptAndCloseSpellScreen presentation error.
    game:SeatHero(1).SlottedSpell = nil
    game:SeatHero(1).Traits = {}
    game:SeatHero(1).TraitDictionary = {}
    fx.g.SessionMapState.SelectedSpells = { "SpellTimeSlow", "SpellLaser", "SpellMeteor" }
    local itemErr = { Name = "SpellDrop", ObjectId = 8705, StripRequirements = true }
    fx.g.thread(function()
      game:InSeatContext(1, fx.g.OpenSpellScreen, itemErr, {}, game:SeatHero(1))
    end)
    local scErr = assert(fx.g.ActiveScreens.SpellScreen)
    stepFrames(240)
    ok(scErr.Components.PurchaseButton1 ~= nil, "17d-1: SpellScreen buttons created")

    local origAnim = fx.g.SetAnimation
    fx.g.SetAnimation = function(a, ...)
      if type(a) == "table" and a.Name == "SpellScreenOut" then
        error("injected presentation failure")
      end
      return origAnim(a, ...)
    end
    fx.g.NotifyResultsTable.ScreenInputSpellScreen = scErr.Components.PurchaseButton1.Id
    fx.g.notifyExistingWaiters("ScreenInputSpellScreen")
    local okStep, errStep = pcall(stepFrames, 100)
    fx.g.SetAnimation = origAnim
    eq(okStep, false, "17d-1: presentation error propagated")
    ok(tostring(errStep):find("injected presentation failure", 1, true) ~= nil, "17d-1: original error preserved")

    local bErr = game:SeatInputBlock(1)
    eq(fx.g.ActiveScreens.SpellScreen, nil, "17d-1: ActiveScreens.SpellScreen detached on error")
    eq(bErr and bErr.reasons["stock:AcceptAndCloseSpellScreen"] or nil, nil,
      "17d-1: AcceptAndCloseSpellScreen input block cleared on error")
    eq(bErr and bErr.move or false, false, "17d-1: SpellScreen movement lock released on error")
    eq(fx.g.MapState.CombatUIHide.SpellScreen, nil, "17d-1: CombatUIHide.SpellScreen released on error")
    eq(game:SeatHero(1).InvulnerableFlags.SpellScreen, nil, "17d-1: InvulnerableFlags.SpellScreen released on error")
    eq(game:SeatHero(1).UntargetableFlags.SpellScreen, nil, "17d-1: UntargetableFlags.SpellScreen released on error")
    eq(game:SeatHero(1).ImmuneToForceFlags.SpellScreen, nil, "17d-1: ImmuneToForceFlags.SpellScreen released on error")
    eq(game.seatSpellOffers and game.seatSpellOffers[1], nil, "17d-1: spell offer cleared on error")
    eq(game:InSeatContext(1, fx.g.IsInputAllowed, {}), true, "17d-1: Seat 1 input allowed after error")

    -- 17d-2: Symmetric TryCloseTalentTree presentation error releases TalentScreen state!
    game:SeatHero(1).SlottedSpell = {
      Name = "SpellTimeSlow", TraitName = "SpellTimeSlowTrait", Talents = fx.g.CreateTalentTree(),
    }
    game:InSeatContext(1, function()
      fx.g.CurrentRun.NumTalentPoints = 0
      fx.g.CurrentRun.InvestedTalentPoints = 0
    end)
    fx.g.thread(function()
      game:InSeatContext(1, fx.g.OpenTalentScreen, {}, { Name = "MinorTalentDrop", ObjectId = 8706, AddTalentPoints = 1 })
    end)
    stepFrames(180)
    local talErr = assert(fx.g.ActiveScreens.TalentScreen)
    talErr.SelectedTalent = talErr.Components.TalentObject1_1.Data
    local origSetAlpha = fx.g.SetAlpha
    fx.g.SetAlpha = function()
      error("injected talent close failure")
    end
    local okTalErr, msgTalErr = pcall(function()
      game:InSeatContext(1, fx.g.TryCloseTalentTree, talErr, talErr.Components.TalentObject1_1)
    end)
    fx.g.SetAlpha = origSetAlpha
    eq(okTalErr, false, "17d-2: TryCloseTalentTree error propagated")
    ok(tostring(msgTalErr):find("injected talent close failure", 1, true) ~= nil, "17d-2: original talent error preserved")
    local bTalErr = game:SeatInputBlock(1)
    eq(fx.g.ActiveScreens.TalentScreen, nil, "17d-2: ActiveScreens.TalentScreen detached on error")
    eq(bTalErr and bTalErr.move or false, false, "17d-2: TalentScreen movement lock released on error")
    eq(fx.g.MapState.CombatUIHide.TalentScreen, nil, "17d-2: CombatUIHide.TalentScreen released on error")
    eq(game:SeatHero(1).InvulnerableFlags.TalentScreen, nil, "17d-2: InvulnerableFlags.TalentScreen released on error")
    eq(game:SeatHero(1).UntargetableFlags.TalentScreen, nil, "17d-2: UntargetableFlags.TalentScreen released on error")
    fx.g.KillNonPersistentThreads()
    stepFrames(5)
  end

  -- 17e. Astra R18 Major #4 (r18_preopen): Pre-open error in OpenSpellScreen (HasResources)
  --      or OpenTalentScreen BEFORE OnScreenOpened MUST NOT grab or close an already-open screen!
  do
    -- 17e-1: OpenSpellScreen pre-open error preserves existing live SpellScreen & offer.
    game:SeatHero(1).SlottedSpell = nil
    game:SeatHero(1).Traits = {}
    game:SeatHero(1).TraitDictionary = {}
    fx.g.SessionMapState.SelectedSpells = { "SpellTimeSlow", "SpellLaser", "SpellMeteor" }
    local itemKeep = { Name = "SpellDrop", ObjectId = 8707, StripRequirements = true }
    fx.g.thread(function()
      game:InSeatContext(1, fx.g.OpenSpellScreen, itemKeep, {}, game:SeatHero(1))
    end)
    local scKeep = assert(fx.g.ActiveScreens.SpellScreen)
    stepFrames(240)
    ok(scKeep.Components.PurchaseButton1 ~= nil, "17e-1: original SpellScreen created buttons")

    local origHasResources = fx.g.HasResources
    fx.g.HasResources = function() error("injected purchase check error") end
    local okPreSpell, msgPreSpell = pcall(function()
      game:InSeatContext(1, fx.g.OpenSpellScreen, { Name = "SpellDrop", ObjectId = 8708, ResourceCosts = { Money = 25 } }, {}, game:SeatHero(1))
    end)
    fx.g.HasResources = origHasResources
    eq(okPreSpell, false, "17e-1: pre-open OpenSpellScreen error propagated")
    ok(tostring(msgPreSpell):find("injected purchase check error", 1, true) ~= nil, "17e-1: pre-open error message preserved")
    eq(fx.g.ActiveScreens.SpellScreen, scKeep, "17e-1: original SpellScreen stays registered in ActiveScreens")
    eq(scKeep.KeepOpen, true, "17e-1: original SpellScreen KeepOpen stays true")
    eq(scKeep.Closing, nil, "17e-1: original SpellScreen Closing stays nil")
    ok(game.seatSpellOffers and game.seatSpellOffers[1] ~= nil, "17e-1: original SpellScreen offer stays intact")

    -- Clean up scKeep before 17e-2.
    fx.g.KillNonPersistentThreads()
    fx.g.ActiveScreens.SpellScreen = nil
    game:CloseSpellOffer(1)

    -- 17e-2: OpenTalentScreen pre-open error preserves existing live TalentScreen & session!
    game:SeatHero(1).SlottedSpell = {
      Name = "SpellTimeSlow", TraitName = "SpellTimeSlowTrait", Talents = fx.g.CreateTalentTree(),
    }
    game:InSeatContext(1, function()
      fx.g.CurrentRun.NumTalentPoints = 0
      fx.g.CurrentRun.InvestedTalentPoints = 0
    end)
    fx.g.thread(function()
      game:InSeatContext(1, fx.g.OpenTalentScreen, {}, { Name = "MinorTalentDrop", ObjectId = 8709, AddTalentPoints = 1 })
    end)
    stepFrames(180)
    local talKeep = assert(fx.g.ActiveScreens.TalentScreen)
    local origTalSess = assert(game.seatTalentSessions and game.seatTalentSessions[1])

    local origLootPickupPres = fx.g.LootPickupPresentation
    fx.g.LootPickupPresentation = function()
      error("injected pre-open talent presentation error")
    end
    local okPreTal, msgPreTal = pcall(function()
      game:InSeatContext(1, fx.g.OpenTalentScreen, {}, { Name = "MinorTalentDrop", ObjectId = 8710, AddTalentPoints = 1 })
    end)
    fx.g.LootPickupPresentation = origLootPickupPres
    eq(okPreTal, false, "17e-2: pre-open OpenTalentScreen error propagated")
    ok(tostring(msgPreTal):find("injected pre-open talent", 1, true) ~= nil, "17e-2: pre-open talent error message preserved")
    eq(fx.g.ActiveScreens.TalentScreen, talKeep, "17e-2: original TalentScreen stays registered in ActiveScreens")
    eq(talKeep.KeepOpen, true, "17e-2: original TalentScreen KeepOpen stays true")
    eq(talKeep.Closing, nil, "17e-2: original TalentScreen Closing stays nil")
    eq(game.seatTalentSessions[1], origTalSess, "17e-2: original TalentScreen session preserved after pre-open error")
    eq(origTalSess.closed, false, "17e-2: original TalentScreen session still open")
    fx.g.KillNonPersistentThreads()
  end
end)

-- ============================================================================
-- Test 18: Astra R19 Closure — Cancelled Opener Unwind, STALE_ROOM_ABORT,
--          Per-Seat Boolean Guards, Pre-Screen Rollback & ReadOnly Error Cleanup
--   18a. Blocker #1 (r19_pickup_map): LoadMap / KillNonPersistentThreads during
--        OpenTalentScreen / OpenSpellScreen LootPickupPresentation releases
--        stock:LootPickupFunction & BlockTimerFlags.OpenTalentScreen so Seat 1
--        walks freely in the next room with HasTimerBlock == false.
--   18b. Major #2 (r19_wire & r19_saved): Stale-room AcceptAndCloseSpellScreen
--        resuming after a direct room transition aborts via STALE_ROOM_ABORT
--        before AddTraitToHero / SlottedSpell assignment, preserving newer
--        network E_SPELL_CHOOSE and restored SlottedSpell + talent trees.
--   18c. Major #3 (r19_two): Overlapping Seat 1 + Seat 2 AcceptAndCloseSpellScreen
--        where Seat 1 throws in SpellScreenOut releases Seat 1's input block
--        (explicit if/else, no Lua and/or fallthrough) while Seat 2 succeeds.
--   18d. Major #4 (r19_talent_open): Pre-screen OpenTalentScreen failure rolls
--        back NumTalentPoints, BlockTimerFlags.OpenTalentScreen, CombatUIHide,
--        hero protections, and LootPickupFunction across repeated retries.
--   18e. Major #5 (r19_inspect): ReadOnly OpenTalentScreen failing after
--        OnScreenOpened (LoadVoiceBanks) detaches ActiveScreens.TalentScreen,
--        unfreezes & unprotects Seat 1, restores CheckRoomExitsReady == true,
--        and retries any pending exit unlock.
-- ============================================================================
runTest("18. Astra R19 Closure: cancelled opener unwind, STALE_ROOM_ABORT, overlapping boolean guard, pre-screen rollback & ReadOnly post-open error cleanup", function()
  local fx = makeEnv()
  local Session = fx.env.import("protocol/session.lua")
  local Game = fx.env.import("hack/game.lua")
  local Server = fx.env.import("authority/server.lua")
  local SeatContext = fx.env.import("hack/seat_context.lua")
  local Messages = fx.env.import("protocol/messages.lua")
  local NetBudget = fx.env.import("protocol/net_budget.lua")
  local SteamTransport = fx.env.import("net/steam_transport.lua")
  local BinWire = fx.env.import("protocol/bin_wire.lua")

  local function empty() end
  fx.g.SessionMapState.PlayerMoveBlocks = {}
  fx.g.SessionMapState.PlayerControlBlocks = {}
  fx.g.SessionMapState.AllTalentsInvested = false
  fx.g.SessionMapState.WeaponsDisabled = false
  fx.g.SessionMapState.ElapsedTimeMultiplierIgnores = {}
  fx.g.SessionMapState.PresentationQueue = {}
  fx.g.FrameState = {}
  fx.g.ActiveScreenOrder = {}
  fx.g.GamepadCursorRequests = {}
  fx.g.GamepadNavigationDefaults = {
    "FreeFormSelectStepDistance",
    "FreeFormSelectWrapY",
    "ExclusiveInteractGroup",
  }
  fx.g.GameState.ScreensViewed = {}
  fx.g.GameState.Resources = { Money = 500 }
  fx.g.CurrentRun.ScreenViewRecord = {}
  fx.g.CurrentRun.ActiveBounty = nil
  fx.g.CurrentRun.BlockTimerFlags = {}
  fx.g.CurrentRun.CurrentRoom.ActiveEncounters = {}
  fx.g.CurrentRun.CurrentRoom.ExitsUnlocked = false
  fx.g.CurrentRun.Hero.HeroTraitValuesCache = {}
  fx.g.CurrentRun.Hero.ImmuneToForceFlags = {}
  fx.g.CurrentRun.Hero.InvulnerableFlags = {}
  fx.g.CurrentRun.Hero.UntargetableFlags = {}
  fx.g.UIData = { TalentMenuId = "TalentMenu", SpellMenuId = "SpellMenu", BoonMenuId = "BoonMenu", ZeroMouseFlags = {} }
  fx.g.ConfigOptionCache = { HUDOpacity = 1, ShowUIAnimations = true }
  fx.g.GlobalVoiceLines = {}
  fx.g.WeaponSets = { HeroAllWeapons = {}, HeroPrimaryWeapons = {}, HeroSecondaryWeapons = {} }
  fx.g.WeaponSetLookups = { HeroSecondaryWeaponsLinked = {} }
  fx.g.ScreenAnchors = {}
  fx.g.NotifyResultsTable = {}
  fx.g._events = {}
  fx.g.CombatUI = { AutoHideEnabled = false, HideThreadName = "auto" }
  fx.g.MapState.BlockTimerFlags = {}
  fx.g.MapState.EquippedWeapons = {}
  fx.g.MapState.CombatUIHide = {}
  fx.g.MapState.ObjectiveUIHide = {}
  fx.g.RoomThreadName = "RoomThread"
  fx.g.RoomData = { BaseRoom = {} }
  fx.g.GetComponentByHotkey = function() return nil end
  fx.g.HasExchangeOnLoot = function() return false end
  fx.g.HasHeroTraitValue = function() return false end
  fx.g.SpellData = {
    SpellTimeSlow = { Name = "SpellTimeSlow", TraitName = "SpellTimeSlowTrait", Talents = { Legendary = {} } },
    SpellLaser = { Name = "SpellLaser", TraitName = "SpellLaserTrait", Talents = { Legendary = {} } },
    SpellMeteor = { Name = "SpellMeteor", TraitName = "SpellMeteorTrait", Talents = { Legendary = {} } },
  }
  fx.g.TraitData = {
    SpellTimeSlowTrait = { Name = "SpellTimeSlowTrait", Icon = "IconTimeSlow" },
    SpellLaserTrait = { Name = "SpellLaserTrait", Icon = "IconLaser" },
    SpellMeteorTrait = { Name = "SpellMeteorTrait", Icon = "IconMeteor" },
    TalentNode1 = { Name = "TalentNode1", Icon = "IconNode1" },
    TalentNode2 = { Name = "TalentNode2", Icon = "IconNode2" },
    TalentNode3 = { Name = "TalentNode3", Icon = "IconNode3" },
  }
  fx.g.SpellTalentData = {
    InitialBonuses = {
      [1] = { Animation = "MoonPhase1", Text = "Bonus1", BonusPoints = 2 },
      [2] = { Animation = "MoonPhase2", Text = "Bonus2", BonusPoints = 1 },
      [3] = { Animation = "MoonPhase3", Text = "Bonus3", BonusPoints = 0 },
    },
    ServeDuoGameRequirements = {},
  }
  fx.g.Color = { Transparent = { 0, 0, 0, 0 } }
  fx.g.ScreenCenterNativeOffsetX = 0
  fx.g.ScreenCenterNativeOffsetY = 0
  fx.g.DefaultControlGroups = { "Move", "Attack1", "Attack2", "Attack3", "Rush", "Use", "Shout" }
  fx.g.AllCombatControls = { "Attack1", "Attack2", "Attack3", "Rush", "Use", "Shout" }
  fx.g.MoveControls = { "Move" }

  local activeInputBlocks = {}
  for _, name in ipairs({
    "SetInvulnerable", "SetVulnerable", "Damage", "Shake",
    "UpdateTalentContextualAction", "InvalidTalentActionPresentation", "StopSound",
    "SetThreadWait", "AdjustFullscreenBloom", "AdjustColorGrading", "DrawScreenRelative",
    "ShakeScreen", "GetNarrativeDataValue", "GetRandomEligibleTextLines",
    "GenericScreenCloseFinishedPresentation", "NotifyOnInteractOrControlPressed",
    "UpdateTimerDependentTraits", "RandomSynchronize",
    "DebugPrint", "HideAllUseButtons", "ShowAllUseButtons", "GenericScreenOpenStartPresentation",
    "GenericScreenClosePresentation", "StartHideAfterDelayThread", "CheckQuestStatus",
    "HideTopMenuScreenTooltips", "ModifyTextBox", "ClearUseTarget", "InvalidateCheckpoint",
    "AltAspectRatioFramesShow", "AltAspectRatioFramesHide", "LoadVoiceBanks",
    "SetAlpha", "RemoveScreenEdgeIndicator", "RecordConsumableItem", "SetAnimation",
    "SetThingProperty", "UseableOn", "ToggleControl", "SetPlayerPhasing",
    "SetPlayerUnphasing", "TalentScreenCloseFinishedPresentation",
    "SpellDropInteractPresentationEnd", "UpdateTalentButtonsPresentation", "CreateTextBox",
    "CreateTextBoxWithFormat", "SetInteractProperty", "AttachLua", "TeleportCursor",
    "CreateAnimation", "OpenSpellScreenPresentation", "CloseSpellScreenPresentation",
    "SpellReadyPresentation", "SetTraitTextData", "killTaggedThreads", "CheckObjectiveSet",
    "UseHeroTraitsWithValue", "AngleTowardTarget", "GodLootPickupPresentation",
    "HandleCharonPurchase", "UpdateTraitSummary", "HideTraitUI", "HideMoneyUI", "HideRerollUI",
    "HideResourceUIs", "HideManaMeter", "HideHealthUI", "HideAmmoUI", "HideDaggerUI",
    "HideAxeUI", "HideLobUI", "HideSuitUI", "ShowManaMeter", "ShowAmmoUI", "ShowAxeUI",
    "ShowSuitUI", "ShowLobUI", "ShowDaggerUI", "ShowHealthUI", "ShowTraitUI",
    "ShowResourceUIs", "ShowObjectivesUI", "HideAfterDelay", "CreateTalentLink",
    "SetUnitProperty", "SetScale", "Flash", "StopAnimation", "HighlightTalentButton",
    "TalentScreenSelectPresentation", "TalentScreenOpenPresentation", "OpenTalentScreenPresentation",
    "SetWeaponProperty", "RemoveFromGroup", "AddToGroup",
    "SetColor", "Move", "Stop", "Halt", "EndAutoLock", "ToggleMove", "UpdateRerollUI",
    "SetPlayerVulnerablePresentation", "DestroyTextBox",
    "draw", "DoRumble", "DestroyOnDelay", "RecordUse", "RefillMana",
    "MarkObjectiveComplete", "SetAdvancedTooltipMixing",
    "ShowGunUI", "HideGunUI", "HideObjectivesUI", "HideRunIntro", "HideCombatUIThread",
    "ToggleCombatControl", "TogglePlayerMove", "SetConfigOption", "CreateScreenFromData",
    "UpdateHeroTraitDictionary", "ShowTraitTrayScreen", "PlayTextLines",
    "PlaySound", "PlayVoiceLines", "CannotUseDoorPresentation",
    "DeferredCombatPresentation", "DeferredUIScripts", "DeferredAudioScripts",
  }) do
    if fx.g[name] == nil then fx.g[name] = empty end
  end
  fx.g.SpawnObstacle = function() return 733 end
  fx.g.CreateScreenObstacle = function() return 734 end
  fx.g.AddInputBlock = function(args)
    if type(args) == "table" and args.Name then activeInputBlocks[args.Name] = true end
  end
  fx.g.RemoveInputBlock = function(args)
    if type(args) == "table" and args.Name then activeInputBlocks[args.Name] = nil end
  end
  fx.g.IsInputAllowed = function()
    return next(activeInputBlocks) == nil
  end
  fx.g.GetConfigOptionValue = function() return false end
  fx.g.HeroHasTrait = function() return false end
  fx.g.GetHeroTrait = function() return { Name = "SpellTimeSlowTrait", Icon = "IconTimeSlow" } end
  fx.g.GetProcessedTraitData = function(args) return deepCopy(fx.g.TraitData[args.TraitName] or { Name = args.TraitName }) end
  fx.g.GetTraitTooltip = function(td) return td and td.Name or "Trait" end
  fx.g.GetTraitFrame = function() return "Frame" end
  fx.g.HasActiveQuestForName = function() return false end
  fx.g.HasRoomRequiredObject = function() return false end
  fx.g.HasResources = function(costs)
    if type(costs) ~= "table" then return true end
    for k, amt in pairs(costs) do
      if (fx.g.GameState.Resources[k] or 0) < amt then return false end
    end
    return true
  end
  fx.g.SpendResources = function(costs)
    if type(costs) ~= "table" then return end
    for k, amt in pairs(costs) do
      fx.g.GameState.Resources[k] = (fx.g.GameState.Resources[k] or 0) - amt
    end
  end
  fx.g.GetResourceAmount = function(k) return fx.g.GameState.Resources[k] or 0 end
  local unlockCalls = 0
  fx.g.UnlockRoomExits = function(_, targetRoom)
    unlockCalls = unlockCalls + 1
    if type(targetRoom) == "table" then targetRoom.ExitsUnlocked = true end
  end
  fx.g.TableClear = function(t) if type(t) == "table" then for k in pairs(t) do t[k] = nil end end end
  fx.g.TableLength = function(t)
    local n = 0
    if type(t) == "table" then for _ in pairs(t) do n = n + 1 end end
    return n
  end
  fx.g.ConcatTableValues = function(dst, src)
    if type(dst) ~= "table" or type(src) ~= "table" then return dst end
    for _, v in ipairs(src) do dst[#dst + 1] = v end
    return dst
  end
  fx.g.RemoveFirstIndexValue = function(t)
    if type(t) == "table" and #t > 0 then return table.remove(t, 1) end
    return nil
  end
  fx.g.RemoveValueAndCollapse = function(t, val)
    if type(t) ~= "table" then return false end
    for i = #t, 1, -1 do
      if t[i] == val then table.remove(t, i); return true end
    end
    return false
  end
  fx.g.Contains = function(t, val)
    if type(t) ~= "table" then return false end
    for _, v in pairs(t) do if v == val then return true end end
    return false
  end
  fx.g.GetAllIds = function(comps)
    local ids = {}
    if type(comps) == "table" then
      for _, v in pairs(comps) do
        if type(v) == "table" and type(v.Id) == "number" then ids[#ids + 1] = v.Id end
      end
    end
    return ids
  end
  local nextCompId = 9900
  fx.g.CreateScreenComponent = function(tbl)
    nextCompId = nextCompId + 1
    local c = shallowCopy(tbl or {})
    c.Id = nextCompId
    return c
  end
  fx.g.CreateTalentTree = function()
    return {
      [1] = {
        [1] = { Name = "TalentNode1", Rarity = "Common" },
        [2] = { Name = "TalentNode2", Rarity = "Common" },
      },
      [2] = {
        [1] = { Name = "TalentNode3", Rarity = "Rare", LinkFrom = { 1, 2 } },
      },
    }
  end
  fx.g.CreateTalentTreeIcons = function(sc)
    local tree = fx.g.CurrentRun.Hero.SlottedSpell.Talents
    for colIdx, col in ipairs(tree) do
      for rowIdx, node in pairs(col) do
        local comp = fx.g.CreateScreenComponent({ Name = "ButtonTalent" })
        comp.TalentColumn = colIdx
        comp.TalentRow = rowIdx
        comp.Data = node
        comp.Valid = true
        comp.LinkObjects = {}
        comp.OnPressedFunctionName = "OnTalentPressed"
        sc.Components["TalentObject" .. colIdx .. "_" .. rowIdx] = comp
      end
    end
  end
  fx.g.ScreenData = {
    SpellScreen = {
      Name = "SpellScreen",
      BlockExitsReady = true,
      StartX = 0, StartY = 0, SpacerY = 100,
      Components = {
        Background = { Id = 9751 },
        TitleText = { Id = 9752 },
        FlavorText = { Id = 9753 },
        SelectButton = { Id = 9754 },
      },
      ComponentData = { Background = {} },
    },
    TalentScreen = {
      Name = "TalentScreen",
      BlockExitsReady = true,
      DefaultTalentScale = 1,
      Components = {
        BackgroundImage = { Id = 9761 },
        SpellIcon = { Id = 9762 },
        SpellFrame = { Id = 9763 },
        SpellText = { Id = 9764 },
        SpellDescription = { Id = 9765 },
        TitleText = { Id = 9766 },
        FlavorText = { Id = 9767 },
        CloseButton = { Id = 9768 },
        TalentPointText = { Id = 9769 },
        TalentPin = { Id = 9770 },
        TalentHover = { Id = 9771 },
      },
      ComponentData = { BackgroundImage = {} },
    },
    UpgradeChoice = {
      PurchaseButton = { Name = "ButtonSpell" },
      Highlight = {}, Icon = {}, IconOffsetX = 0, IconOffsetY = 0,
      TitleText = {}, DescriptionText = {}, TooltipOffsetX = 0, LineHeight = 20,
      StatLineLeft = {}, StatLineRight = {}, QuestIconOffsetX = 0, QuestIconOffsetY = 0,
      ButtonOffsetX = 0, Frame = {}, BonusIconOffsetX = 0, BonusIconOffsetY = 0,
      SpellDuoIconOffsetX = 0, SpellDuoIconOffsetY = 0,
    },
  }

  local retailEnv = setmetatable({}, {
    __index = function(_, k)
      local v = fx.g[k]
      if v ~= nil then return v end
      return _G[k]
    end,
    __newindex = function(_, k, v) fx.g[k] = v end,
  })
  for _, item in ipairs({
    { "HUDLogic.lua", "UnblockCombatUI" },
    { "HUDLogic.lua", "ShowCombatUI" },
    { "HUDLogic.lua", "HideCombatUI" },
    { "UILogic.lua", "AreScreensActive" },
    { "UILogic.lua", "OnScreenOpened" },
    { "UILogic.lua", "IsScreenOpen" },
    { "UILogic.lua", "GetTopScreen" },
    { "UILogic.lua", "GetComponentById" },
    { "UILogic.lua", "OnScreenCloseStarted" },
    { "UILogic.lua", "OnScreenCloseFinished" },
    { "UILogic.lua", "HandleScreenInput" },
    { "UILogic.lua", "CloseScreen" },
    { "UILogic.lua", "EnableGamepadCursor" },
    { "UILogic.lua", "DisableGamepadCursor" },
    { "UILogic.lua", "ZeroMouseTether" },
    { "UILogic.lua", "UnzeroMouseTether" },
    { "UILogic.lua", "SetGamepadNavigation" },
    { "UILogic.lua", "FreezePlayerUnit" },
    { "UILogic.lua", "UnfreezePlayerUnit" },
    { "InteractLogic.lua", "ClearCombatControlBlock" },
    { "InteractLogic.lua", "ToggleCombatControl" },
    { "InteractLogic.lua", "TogglePlayerMove" },
    { "InteractLogic.lua", "AddControlBlock" },
    { "InteractLogic.lua", "RemoveControlBlock" },
    { "InteractLogic.lua", "AddInteractBlock" },
    { "InteractLogic.lua", "RemoveInteractBlock" },
    { "ResourceLogic.lua", "HasResourceCost" },
    { "StoreLogic.lua", "RemoveStoreItem" },
    { "RunLogic.lua", "AddTimerBlock" },
    { "RunLogic.lua", "RemoveTimerBlock" },
    { "RunLogic.lua", "HasTimerBlock" },
    { "RoomLogic.lua", "CheckRoomExitsReady" },
    { "CombatLogic.lua", "SetPlayerInvulnerable" },
    { "CombatLogic.lua", "SetPlayerVulnerable" },
    { "CombatLogic.lua", "AddPlayerImmuneToForce" },
    { "CombatLogic.lua", "RemovePlayerImmuneToForce" },
    { "SpellLogic.lua", "UpdateTalentPointInvestedCache" },
    { "EventPresentation.lua", "LootPickupPresentation" },
    { "SpellPresentation.lua", "SelectSpellPresentation" },
    { "SpellScreenLogic.lua", "OpenSpellScreen" },
    { "SpellScreenLogic.lua", "GetEligibleSpells" },
    { "SpellScreenLogic.lua", "CreateSpellButtons" },
    { "SpellScreenLogic.lua", "AcceptAndCloseSpellScreen" },
    { "TalentScreenLogic.lua", "OpenTalentScreen" },
    { "TalentScreenLogic.lua", "UpdateTalentButtons" },
    { "TalentScreenLogic.lua", "UpdateAdditionalTalentPointButton" },
    { "TalentScreenLogic.lua", "RecreateTalentTree" },
    { "TalentScreenLogic.lua", "LeaveTalentTree" },
    { "TalentScreenLogic.lua", "TryCloseTalentTree" },
    { "TalentScreenLogic.lua", "OnTalentPressed" },
  }) do
    loadRetailFunction(item[1], item[2], retailEnv)
  end

  local mainFile = assert(io.open(SCRIPTS_DIR .. "/Main.lua", "r"))
  local mainSrc = mainFile:read("*a")
  mainFile:close()
  assert(load(mainSrc:sub(1, assert(mainSrc:find("function draw(", 1, true)) - 1), "retail-main-scheduler", "t", retailEnv))()
  loadRetailFunction("Main.lua", "LoadMap", retailEnv)
  fx.g.thread(function() end)

  local session = Session.new("serve", 4)
  local game = Game.new(session)
  game.map = "F_Combat01"
  game.roomSerial = 1
  game.roomLoad = {
    room = fx.g.CurrentRun.CurrentRoom, name = "F_Combat01", generation = 1,
    mapState = fx.g.SessionMapState, run = fx.g.CurrentRun, encounters = {}, encounterSerial = 0, id = 1,
  }
  game:InstallHooks()
  assert(SeatContext.install(game:SeatContext(), fx.g))

  local now = 10.0
  local clock = function() return now end
  local pipe = makeSteamPipe()
  local server = assert(Server.liveSteam(pipe.serverApi, 0, game, clock))
  local _, c1 = pipe.connectClient("76561198000999001", SteamTransport, clock)
  c1:send(Messages.hello("Alice", nil, 2, nil, BinWire.VERSION)); c1:flush()
  local _, c2 = pipe.connectClient("76561198000999002", SteamTransport, clock)
  c2:send(Messages.hello("Bob", nil, 2, nil, BinWire.VERSION)); c2:flush()
  server:step(); c1:drain(); c2:drain()

  local hero2 = deepCopy(fx.g.CurrentRun.Hero)
  hero2.ObjectId = 1000002
  hero2.Name = "_GuestHero2"
  hero2.HeroTraitValuesCache = {}
  fx.registerGuestHero(game, 2, hero2, 110, 200)
  game:RefreshSeatContext()

  local room = fx.g.CurrentRun.CurrentRoom
  local simFrame = 0
  local function stepFrames(count)
    for _ = 1, count do
      simFrame = simFrame + 1
      fx.g.update(simFrame / 60, simFrame / 60)
    end
  end
  local function sendEnv(seatId)
    local adj = server:ensureAdjudicate()
    local st = assert(adj:getSeat(seatId))
    return Messages.env(seatId, st.seatGen, adj.roomInst, st.tpEpoch, server.tick, now)
  end

  -- 18a. Astra R19 Blocker #1 (r19_pickup_map): LoadMap / KillNonPersistentThreads
  --      during OpenTalentScreen pickup presentation releases stock:LootPickupFunction
  --      and BlockTimerFlags.OpenTalentScreen so Seat 1 walks freely in the next room.
  do
    local origBoonInteract = fx.g.BoonInteractPresentation
    loadRetailFunction("RoomPresentation.lua", "BoonInteractPresentation", retailEnv)
    game:SeatHero(1).SlottedSpell = {
      Name = "SpellLaser", TraitName = "SpellLaserTrait", Talents = fx.g.CreateTalentTree(),
    }
    fx.g.thread(function()
      game:InSeatContext(1, fx.g.OpenTalentScreen, {}, {
        Name = "TalentDrop", ObjectId = 8801, AddTalentPoints = 3, BlockTextLines = true,
      })
    end)
    eq(fx.g.CurrentRun.BlockTimerFlags.OpenTalentScreen, true, "18a: OpenTalentScreen timer block held before LoadMap")
    eq(fx.g.ActiveScreens.TalentScreen, nil, "18a: TalentScreen not yet opened during pickup wait")
    eq(game.seatTalentSessions[1].awaitingScreen, true, "18a: session awaitingScreen during pickup wait")
    eq(game:SeatStockBlocks(1).reasons["stock:LootPickupFunction"], true, "18a: LootPickupFunction held before LoadMap")

    fx.g.LoadMapInternal = function(args)
      fx.g.SessionState.MapLoads = fx.g.SessionState.MapLoads + 1
      fx.g.SessionMapState = deepCopy(fx.g.SessionMapState)
      fx.g.CurrentRun.CurrentRoom = deepCopy(room)
      room = fx.g.CurrentRun.CurrentRoom
      fx.g.ActiveScreens = {}
      fx.g.ActiveScreenOrder = {}
      fx.g.ScreenAnchors = {}
      fx.g.MapState.CombatUIHide = {}
      fx.g.MapState.ObjectiveUIHide = {}
      fx.g.CurrentRun.Hero.InvulnerableFlags = {}
      fx.g.CurrentRun.Hero.ImmuneToForceFlags = {}
      fx.g.CurrentRun.Hero.UntargetableFlags = {}
      room.Name = args.Name
      room.ExitsUnlocked = false
      game:OnMap(room.Name)
    end
    fx.g.thread(fx.g.LoadMap, { Name = "F_Combat02" })
    stepFrames(240)
    eq(room.Name, "F_Combat02", "18a: loaded F_Combat02")
    local blk1 = game:SeatInputBlock(1)
    eq(blk1 and blk1.reasons["stock:LootPickupFunction"] or nil, nil, "18a: LootPickupFunction released after LoadMap")
    eq(fx.g.CurrentRun.BlockTimerFlags.OpenTalentScreen, nil, "18a: OpenTalentScreen timer block released after LoadMap")
    eq(fx.g.HasTimerBlock(fx.g.CurrentRun), false, "18a: HasTimerBlock == false in new room")
    now = now + NetBudget.SIM_DT; server:step()
    local adj = server:ensureAdjudicate()
    local st1 = assert(adj:getSeat(1))
    local walk1 = adj:handlePose(Messages.ePose(sendEnv(1), {
      x = st1.pose.x + adj.poseBaseTol + 1, y = st1.pose.y, z = 0,
      vx = 0, vy = 0, vz = 0, aimAngle = 0, mode = "walk", ackSnapTick = 0,
    }), server.tick + 1)
    eq(walk1.accepted, true, "18a: Seat 1 walks freely in F_Combat02 (reason=" .. tostring(walk1.reason) .. ")")

    -- Symmetric: OpenSpellScreen cancelled during LootPickupPresentation also releases LootPickupFunction & freeze!
    game:SeatHero(1).SlottedSpell = nil
    game:SeatHero(1).Traits = {}
    game:SeatHero(1).TraitDictionary = {}
    fx.g.SessionMapState.SelectedSpells = { "SpellTimeSlow", "SpellLaser", "SpellMeteor" }
    fx.g.thread(function()
      game:InSeatContext(1, fx.g.OpenSpellScreen, {
        Name = "SpellDrop", ObjectId = 8802, StripRequirements = true, BlockTextLines = true,
      }, {}, game:SeatHero(1))
    end)
    eq(game:SeatStockBlocks(1).reasons["stock:LootPickupFunction"], true, "18a-spell: LootPickupFunction held during spell pickup")
    fx.g.thread(fx.g.LoadMap, { Name = "F_Combat03" })
    stepFrames(240)
    eq(room.Name, "F_Combat03", "18a-spell: loaded F_Combat03")
    local blkSpell = game:SeatInputBlock(1)
    eq(blkSpell and blkSpell.reasons["stock:LootPickupFunction"] or nil, nil, "18a-spell: LootPickupFunction released")
    eq(blkSpell and blkSpell.move or false, false, "18a-spell: SpellScreen move lock released")
    fx.g.BoonInteractPresentation = origBoonInteract
  end

  -- 18b. Astra R19 Major #2 (r19_wire & r19_saved): Stale-room AcceptAndCloseSpellScreen
  --      resuming in a new room (without KillNonPersistentThreads) aborts via STALE_ROOM_ABORT
  --      and NEVER overwrites a newer E_SPELL_CHOOSE or restored SlottedSpell + talent tree.
  do
    local function runStaleSpellOverwriteCase(label, useNetworkGrant)
      game:SeatHero(1).SlottedSpell = nil
      game:SeatHero(1).Traits = {}
      game:SeatHero(1).TraitDictionary = {}
      fx.g.SessionMapState.SelectedSpells = { "SpellTimeSlow", "SpellLaser", "SpellMeteor" }
      fx.g.SessionMapState.DuoTalentEligibleSpell = {}
      local oldItem = { Name = "SpellDrop", ObjectId = 8810 + (useNetworkGrant and 1 or 2), StripRequirements = true }
      fx.g.thread(function()
        game:InSeatContext(1, fx.g.OpenSpellScreen, oldItem, {}, game:SeatHero(1))
      end)
      local scOld = assert(fx.g.ActiveScreens.SpellScreen)
      stepFrames(240)
      fx.g.NotifyResultsTable.ScreenInputSpellScreen = scOld.Components.PurchaseButton1.Id
      fx.g.notifyExistingWaiters("ScreenInputSpellScreen")
      stepFrames(9)
      eq(scOld._h2tSpellLocalAcceptInFlight, true, label .. ": old AcceptAndCloseSpellScreen suspended")
      local oldChoice = scOld.Components.PurchaseButton1.SpellName
      local newChoice = (oldChoice == "SpellLaser") and "SpellTimeSlow" or "SpellLaser"

      -- Direct room transition WITHOUT KillNonPersistentThreads.
      fx.g.ActiveScreens.SpellScreen = nil
      fx.g.SessionState.MapLoads = fx.g.SessionState.MapLoads + 1
      fx.g.SessionMapState = deepCopy(fx.g.SessionMapState)
      fx.g.CurrentRun.CurrentRoom = deepCopy(room)
      room = fx.g.CurrentRun.CurrentRoom
      room.Name = useNetworkGrant and "F_Combat04" or "F_Combat05"
      room.ExitsUnlocked = false
      game:OnMap(room.Name)
      eq(fx.g.CheckRoomExitsReady(room), true, label .. ": new room exits ready after pruning stale accept")

      local hero1 = game:SeatHero(1)
      if useNetworkGrant then
        fx.g.SessionMapState.SelectedSpells = { newChoice, oldChoice, "SpellMeteor" }
        fx.g.SessionMapState.DuoTalentEligibleSpell = {}
        fx.g.thread(function()
          game:InSeatContext(1, fx.g.OpenSpellScreen, { Name = "SpellDrop", ObjectId = 8815, StripRequirements = true }, {}, hero1)
        end)
        local fresh = assert(fx.g.ActiveScreens.SpellScreen)
        ok(fresh ~= scOld and fresh.Components.PurchaseButton1.SpellName == newChoice, label .. ": fresh SpellScreen ready")
        now = now + NetBudget.SIM_DT; server:step()
        c1:send(Messages.eSpellChoose(sendEnv(1), { opToken = 1901, spellIdx = 1 }), { lane = NetBudget.LANE_EVENT }); c1:flush()
        now = now + NetBudget.SIM_DT; server:step()
        eq(fresh._h2tSpellOfferConsumed, true, label .. ": fresh offer consumed over wire")
        eq(hero1.SlottedSpell.Name, newChoice, label .. ": hero received newChoice over wire")
      else
        hero1.SlottedSpell = deepCopy(fx.g.SpellData[newChoice])
        hero1.SlottedSpell.Talents = fx.g.CreateTalentTree()
        hero1.SlottedSpell.Talents[1][1].Invested = true
      end
      local expectedSlot = hero1.SlottedSpell
      local traitsBefore = #hero1.Traits

      -- Resume the stale-room coroutine cleanly (must NOT throw uncaught error or overwrite SlottedSpell!).
      stepFrames(240)
      eq(hero1.SlottedSpell, expectedSlot, label .. ": stale local confirm did NOT overwrite newer SlottedSpell/tree")
      eq(hero1.SlottedSpell.Name, newChoice, label .. ": SlottedSpell.Name preserved")
      eq(#hero1.Traits, traitsBefore, label .. ": stale local confirm did NOT grant old spell trait")
      if not useNetworkGrant then
        eq(hero1.SlottedSpell.Talents[1][1].Invested, true, label .. ": invested talent node survived")
        eq(room.ExitsUnlocked, false, label .. ": stale confirm did NOT unlock new room")
      end
      fx.g.KillNonPersistentThreads()
      stepFrames(5)
    end
    runStaleSpellOverwriteCase("18b-wire", true)
    runStaleSpellOverwriteCase("18b-saved", false)
  end

  -- 18c. Astra R19 Major #3 (r19_two): Overlapping Seat 1 + Seat 2 local spell
  --      confirmations where Seat 1 fails in SpellScreenOut MUST release Seat 1's
  --      stock:AcceptAndCloseSpellScreen input block while Seat 2 completes.
  do
    fx.registerGuestHero(game, 2, hero2, 110, 200)
    game:RefreshSeatContext()
    local sc = {}
    local errs = {}
    local function openFor(s)
      game:SeatHero(s).SlottedSpell = nil
      game:SeatHero(s).Traits = {}
      game:SeatHero(s).TraitDictionary = {}
      fx.g.SessionMapState.SelectedSpells = { "SpellTimeSlow", "SpellLaser", "SpellMeteor" }
      fx.g.SessionMapState.DuoTalentEligibleSpell = {}
      fx.g.thread(function()
        local okOpen, msgOpen = pcall(function()
          game:InSeatContext(s, fx.g.OpenSpellScreen, {
            Name = "SpellDrop", ObjectId = 8820 + s, StripRequirements = true,
          }, {}, game:SeatHero(s))
        end)
        if not okOpen then errs[s] = msgOpen end
      end)
      sc[s] = assert(fx.g.ActiveScreens.SpellScreen)
      stepFrames(240)
    end
    openFor(1)
    openFor(2)

    local origAnim = fx.g.SetAnimation
    fx.g.SetAnimation = function(a, ...)
      if type(a) == "table" and a.Name == "SpellScreenOut" and fx.g.CurrentRun.Hero == game:SeatHero(1) then
        error("injected seat1 SpellScreenOut error")
      end
      return origAnim(a, ...)
    end
    local function clickBtn(s)
      fx.g.NotifyResultsTable.ScreenInputSpellScreen = sc[s].Components.PurchaseButton1.Id
      fx.g.notifyExistingWaiters("ScreenInputSpellScreen")
    end
    clickBtn(1)
    stepFrames(4)
    clickBtn(2)
    stepFrames(1)
    eq(sc[1]._h2tSpellLocalAcceptInFlight, true, "18c: Seat 1 accept in flight")
    eq(sc[2]._h2tSpellLocalAcceptInFlight, true, "18c: Seat 2 accept in flight")
    stepFrames(240)
    fx.g.SetAnimation = origAnim

    ok(errs[1] ~= nil and tostring(errs[1]):find("injected seat1 SpellScreenOut error", 1, true) ~= nil,
      "18c: Seat 1 animation error propagated")
    eq(errs[2], nil, "18c: Seat 2 confirmation succeeded without error")
    ok(game:SeatHero(2).SlottedSpell ~= nil, "18c: Seat 2 received SlottedSpell")
    eq(fx.g.ActiveScreens.SpellScreen, nil, "18c: ActiveScreens.SpellScreen cleared")
    local b1 = game:SeatInputBlock(1)
    eq(b1 and b1.reasons["stock:AcceptAndCloseSpellScreen"] or nil, nil,
      "18c: Seat 1 stock:AcceptAndCloseSpellScreen released despite concurrent Seat 2 accept")
    eq(game:InSeatContext(1, fx.g.IsInputAllowed, {}), true, "18c: Seat 1 IsInputAllowed == true")
    eq(game:InSeatContext(2, fx.g.IsInputAllowed, {}), true, "18c: Seat 2 IsInputAllowed == true")
  end

  -- 18d. Astra R19 Major #4 (r19_talent_open): Pre-screen OpenTalentScreen failure
  --      rolls back NumTalentPoints, BlockTimerFlags.OpenTalentScreen, CombatUIHide,
  --      hero protections, and LootPickupFunction across repeated failed retries.
  do
    game:SeatHero(1).SlottedSpell = {
      Name = "SpellLaser", TraitName = "SpellLaserTrait", Talents = fx.g.CreateTalentTree(),
    }
    game:InSeatContext(1, function()
      fx.g.CurrentRun.NumTalentPoints = 0
      fx.g.CurrentRun.InvestedTalentPoints = 0
    end)
    local origPick = fx.g.LootPickupPresentation
    fx.g.LootPickupPresentation = function() error("injected loot presentation") end
    for attempt = 1, 2 do
      local okCall, errMsg = pcall(function()
        game:InSeatContext(1, fx.g.OpenTalentScreen, {}, { Name = "TalentDrop", ObjectId = 8831, AddTalentPoints = 3 })
      end)
      eq(okCall, false, "18d attempt " .. attempt .. ": error propagated")
      ok(tostring(errMsg):find("injected loot presentation", 1, true) ~= nil, "18d attempt " .. attempt .. ": error preserved")
      eq(fx.g.CurrentRun.NumTalentPoints, 0, "18d attempt " .. attempt .. ": NumTalentPoints rolled back to 0")
      eq(fx.g.CurrentRun.BlockTimerFlags.OpenTalentScreen, nil, "18d attempt " .. attempt .. ": OpenTalentScreen timer cleared")
      eq(fx.g.HasTimerBlock(fx.g.CurrentRun), false, "18d attempt " .. attempt .. ": HasTimerBlock == false")
      eq(fx.g.MapState.CombatUIHide.TalentScreen, nil, "18d attempt " .. attempt .. ": CombatUIHide.TalentScreen cleared")
      eq(game:SeatHero(1).InvulnerableFlags.TalentScreen, nil, "18d attempt " .. attempt .. ": InvulnerableFlags cleared")
      eq(game:SeatHero(1).UntargetableFlags.TalentScreen, nil, "18d attempt " .. attempt .. ": UntargetableFlags cleared")
      eq(game:SeatHero(1).ImmuneToForceFlags.TalentScreen, nil, "18d attempt " .. attempt .. ": ImmuneToForceFlags cleared")
      local b = game:SeatInputBlock(1)
      eq(b and b.reasons["stock:LootPickupFunction"] or nil, nil, "18d attempt " .. attempt .. ": LootPickupFunction cleared")
    end
    fx.g.LootPickupPresentation = origPick
  end

  -- 18e. Astra R19 Major #5 (r19_inspect): ReadOnly OpenTalentScreen failing AFTER
  --      OnScreenOpened (LoadVoiceBanks) detaches ActiveScreens.TalentScreen, clears
  --      hero protections/freeze/HUD/timer, restores CheckRoomExitsReady == true, and
  --      retries any pending exit unlock.
  do
    room.ExitsUnlocked = false
    room.ActiveEncounters = {}
    unlockCalls = 0
    local origLoadVB = fx.g.LoadVoiceBanks
    fx.g.LoadVoiceBanks = function()
      -- Simulate a one-shot exit check arriving while the ReadOnly screen is registered.
      eq(fx.g.CheckRoomExitsReady(room), false, "18e: CheckRoomExitsReady blocked while ReadOnly screen registered")
      error("injected loader failure")
    end
    local okRO, errRO = pcall(function()
      game:InSeatContext(1, fx.g.OpenTalentScreen, { ReadOnly = true })
    end)
    fx.g.LoadVoiceBanks = origLoadVB
    eq(okRO, false, "18e: LoadVoiceBanks error propagated")
    ok(tostring(errRO):find("injected loader failure", 1, true) ~= nil, "18e: original error preserved")
    eq(fx.g.ActiveScreens.TalentScreen, nil, "18e: ActiveScreens.TalentScreen detached on ReadOnly post-open failure")
    eq(game:SeatHero(1).InvulnerableFlags.TalentScreen, nil, "18e: InvulnerableFlags.TalentScreen cleared")
    eq(game:SeatHero(1).UntargetableFlags.TalentScreen, nil, "18e: UntargetableFlags.TalentScreen cleared")
    eq(game:SeatHero(1).ImmuneToForceFlags.TalentScreen, nil, "18e: ImmuneToForceFlags.TalentScreen cleared")
    eq(fx.g.MapState.CombatUIHide.TalentScreen, nil, "18e: CombatUIHide.TalentScreen cleared")
    eq(fx.g.HasTimerBlock(fx.g.CurrentRun), false, "18e: TalentScreen timer block cleared")
    local bInspect = game:SeatInputBlock(1)
    eq(bInspect and bInspect.move or false, false, "18e: Seat 1 unfrozen after ReadOnly post-open failure")
    eq(fx.g.CheckRoomExitsReady(room), true, "18e: CheckRoomExitsReady restored to true")
    eq(room.ExitsUnlocked, true, "18e: pending room exit unlock retried after ReadOnly post-open failure")
    eq(unlockCalls, 1, "18e: UnlockRoomExits ran exactly once")
  end
end)

-- ============================================================================
-- Test 19: Astra R20 Closure — Ref-Counted Opener Locks, Delta Points Rollback,
--          Early Opener STALE_ROOM_ABORT, Surviving-Screen Protection Parity &
--          Pre-nextFn OnScreenOpened Binding
--   19a. Blocker #1 (r20_last_error, r20_abort_map, r20_waiting + external):
--        0->1 external ownership + Add/RemoveInputBlock & Add/RemoveTimerBlock
--        ref-counting across overlapping same-seat openers.
--   19b. Major #2 (r20_points_retail & r20_points_control):
--        Failed OpenTalentScreen subtracts ONLY its own addedExtra delta,
--        preserving points credited by a concurrent pickup.
--   19c. Major #3 (r20_old_open & r20_old_wire + TalentScreen symmetry):
--        Stale-room OpenSpellScreen / OpenTalentScreen aborts early via
--        STALE_ROOM_ABORT before creating buttons or entering HandleScreenInput.
--   19d. Major #4 (r20_protect):
--        Stale-room AcceptAndCloseSpellScreen aborts on SetPlayerVulnerable and
--        restores all 3 protection flags (Invulnerable/Untargetable/ImmuneToForce)
--        for a surviving new-room SpellScreen without self-aborting cleanup.
--   19e. Major #5 (r20_register):
--        Exception DURING retail OnScreenOpened (SetConfigOption UseOcclusion)
--        cleanly detaches ActiveScreens.TalentScreen & ActiveScreenOrder,
--        clears freeze/protections/HUD/timer, and restores CheckRoomExitsReady.
-- ============================================================================
runTest("19. Astra R20 Closure: ref-counted opener locks, delta points rollback, early stale opener abort, surviving protections & mid-OnScreenOpened cleanup", function()
  local fx = makeEnv()
  local Session = fx.env.import("protocol/session.lua")
  local Game = fx.env.import("hack/game.lua")
  local Server = fx.env.import("authority/server.lua")
  local SeatContext = fx.env.import("hack/seat_context.lua")
  local Messages = fx.env.import("protocol/messages.lua")
  local NetBudget = fx.env.import("protocol/net_budget.lua")
  local SteamTransport = fx.env.import("net/steam_transport.lua")
  local BinWire = fx.env.import("protocol/bin_wire.lua")

  local function empty() end
  fx.g.SessionMapState.PlayerMoveBlocks = {}
  fx.g.SessionMapState.PlayerControlBlocks = {}
  fx.g.SessionMapState.AllTalentsInvested = false
  fx.g.SessionMapState.WeaponsDisabled = false
  fx.g.SessionMapState.ElapsedTimeMultiplierIgnores = {}
  fx.g.SessionMapState.PresentationQueue = {}
  fx.g.FrameState = {}
  fx.g.ActiveScreenOrder = {}
  fx.g.GamepadCursorRequests = {}
  fx.g.GamepadNavigationDefaults = {
    "FreeFormSelectStepDistance",
    "FreeFormSelectWrapY",
    "ExclusiveInteractGroup",
  }
  fx.g.GameState.ScreensViewed = {}
  fx.g.GameState.Resources = { Money = 500 }
  fx.g.CurrentRun.ScreenViewRecord = {}
  fx.g.CurrentRun.ActiveBounty = nil
  fx.g.CurrentRun.BlockTimerFlags = {}
  fx.g.CurrentRun.CurrentRoom.ActiveEncounters = {}
  fx.g.CurrentRun.CurrentRoom.ExitsUnlocked = false
  fx.g.CurrentRun.Hero.HeroTraitValuesCache = {}
  fx.g.CurrentRun.Hero.ImmuneToForceFlags = {}
  fx.g.CurrentRun.Hero.InvulnerableFlags = {}
  fx.g.CurrentRun.Hero.UntargetableFlags = {}
  fx.g.UIData = { TalentMenuId = "TalentMenu", SpellMenuId = "SpellMenu", BoonMenuId = "BoonMenu", ZeroMouseFlags = {} }
  fx.g.ConfigOptionCache = { HUDOpacity = 1, ShowUIAnimations = true }
  fx.g.GlobalVoiceLines = {}
  fx.g.WeaponSets = { HeroAllWeapons = {}, HeroPrimaryWeapons = {}, HeroSecondaryWeapons = {} }
  fx.g.WeaponSetLookups = { HeroSecondaryWeaponsLinked = {} }
  fx.g.ScreenAnchors = {}
  fx.g.NotifyResultsTable = {}
  fx.g._events = {}
  fx.g.CombatUI = { AutoHideEnabled = false, HideThreadName = "auto" }
  fx.g.MapState.BlockTimerFlags = {}
  fx.g.MapState.EquippedWeapons = {}
  fx.g.MapState.CombatUIHide = {}
  fx.g.MapState.ObjectiveUIHide = {}
  fx.g.RoomThreadName = "RoomThread"
  fx.g.RoomData = { BaseRoom = {} }
  fx.g.GetComponentByHotkey = function() return nil end
  fx.g.HasExchangeOnLoot = function() return false end
  fx.g.HasHeroTraitValue = function() return false end
  fx.g.SpellData = {
    SpellTimeSlow = { Name = "SpellTimeSlow", TraitName = "SpellTimeSlowTrait", Talents = { Legendary = {} } },
    SpellLaser = { Name = "SpellLaser", TraitName = "SpellLaserTrait", Talents = { Legendary = {} } },
    SpellMeteor = { Name = "SpellMeteor", TraitName = "SpellMeteorTrait", Talents = { Legendary = {} } },
  }
  fx.g.TraitData = {
    SpellTimeSlowTrait = { Name = "SpellTimeSlowTrait", Icon = "IconTimeSlow" },
    SpellLaserTrait = { Name = "SpellLaserTrait", Icon = "IconLaser" },
    SpellMeteorTrait = { Name = "SpellMeteorTrait", Icon = "IconMeteor" },
    TalentNode1 = { Name = "TalentNode1", Icon = "IconNode1" },
    TalentNode2 = { Name = "TalentNode2", Icon = "IconNode2" },
    TalentNode3 = { Name = "TalentNode3", Icon = "IconNode3" },
  }
  fx.g.SpellTalentData = {
    InitialBonuses = {
      [1] = { Animation = "MoonPhase1", Text = "Bonus1", BonusPoints = 2 },
      [2] = { Animation = "MoonPhase2", Text = "Bonus2", BonusPoints = 1 },
      [3] = { Animation = "MoonPhase3", Text = "Bonus3", BonusPoints = 0 },
    },
    ServeDuoGameRequirements = {},
  }
  fx.g.Color = { Transparent = { 0, 0, 0, 0 } }
  fx.g.ScreenCenterNativeOffsetX = 0
  fx.g.ScreenCenterNativeOffsetY = 0
  fx.g.DefaultControlGroups = { "Move", "Attack1", "Attack2", "Attack3", "Rush", "Use", "Shout" }
  fx.g.AllCombatControls = { "Attack1", "Attack2", "Attack3", "Rush", "Use", "Shout" }
  fx.g.MoveControls = { "Move" }

  local activeInputBlocks = {}
  for _, name in ipairs({
    "SetInvulnerable", "SetVulnerable", "Damage", "Shake",
    "UpdateTalentContextualAction", "InvalidTalentActionPresentation", "StopSound",
    "SetThreadWait", "AdjustFullscreenBloom", "AdjustColorGrading", "DrawScreenRelative",
    "ShakeScreen", "GetNarrativeDataValue", "GetRandomEligibleTextLines",
    "GenericScreenCloseFinishedPresentation", "NotifyOnInteractOrControlPressed",
    "UpdateTimerDependentTraits", "RandomSynchronize",
    "DebugPrint", "HideAllUseButtons", "ShowAllUseButtons", "GenericScreenOpenStartPresentation",
    "GenericScreenClosePresentation", "StartHideAfterDelayThread", "CheckQuestStatus",
    "HideTopMenuScreenTooltips", "ModifyTextBox", "ClearUseTarget", "InvalidateCheckpoint",
    "AltAspectRatioFramesShow", "AltAspectRatioFramesHide", "LoadVoiceBanks",
    "SetAlpha", "RemoveScreenEdgeIndicator", "RecordConsumableItem", "SetAnimation",
    "SetThingProperty", "UseableOn", "ToggleControl", "SetPlayerPhasing",
    "SetPlayerUnphasing", "TalentScreenCloseFinishedPresentation",
    "SpellDropInteractPresentationEnd", "UpdateTalentButtonsPresentation", "CreateTextBox",
    "CreateTextBoxWithFormat", "SetInteractProperty", "AttachLua", "TeleportCursor",
    "CreateAnimation", "OpenSpellScreenPresentation", "CloseSpellScreenPresentation",
    "SpellReadyPresentation", "SetTraitTextData", "killTaggedThreads", "CheckObjectiveSet",
    "UseHeroTraitsWithValue", "AngleTowardTarget", "GodLootPickupPresentation",
    "HandleCharonPurchase", "UpdateTraitSummary", "HideTraitUI", "HideMoneyUI", "HideRerollUI",
    "HideResourceUIs", "HideManaMeter", "HideHealthUI", "HideAmmoUI", "HideDaggerUI",
    "HideAxeUI", "HideLobUI", "HideSuitUI", "ShowManaMeter", "ShowAmmoUI", "ShowAxeUI",
    "ShowSuitUI", "ShowLobUI", "ShowDaggerUI", "ShowHealthUI", "ShowTraitUI",
    "ShowResourceUIs", "ShowObjectivesUI", "HideAfterDelay", "CreateTalentLink",
    "SetUnitProperty", "SetScale", "Flash", "StopAnimation", "HighlightTalentButton",
    "TalentScreenSelectPresentation", "TalentScreenOpenPresentation", "OpenTalentScreenPresentation",
    "SetWeaponProperty", "RemoveFromGroup", "AddToGroup",
    "SetColor", "Move", "Stop", "Halt", "EndAutoLock", "ToggleMove", "UpdateRerollUI",
    "SetPlayerVulnerablePresentation", "DestroyTextBox",
    "draw", "DoRumble", "DestroyOnDelay", "RecordUse", "RefillMana",
    "MarkObjectiveComplete", "SetAdvancedTooltipMixing",
    "ShowGunUI", "HideGunUI", "HideObjectivesUI", "HideRunIntro", "HideCombatUIThread",
    "ToggleCombatControl", "TogglePlayerMove", "SetConfigOption", "CreateScreenFromData",
    "UpdateHeroTraitDictionary", "ShowTraitTrayScreen", "PlayTextLines",
    "PlaySound", "PlayVoiceLines", "CannotUseDoorPresentation",
    "DeferredCombatPresentation", "DeferredUIScripts", "DeferredAudioScripts",
  }) do
    if fx.g[name] == nil then fx.g[name] = empty end
  end
  fx.g.SpawnObstacle = function() return 733 end
  fx.g.CreateScreenObstacle = function() return 734 end
  fx.g.AddInputBlock = function(args)
    if type(args) == "table" and args.Name then activeInputBlocks[args.Name] = true end
  end
  fx.g.RemoveInputBlock = function(args)
    if type(args) == "table" and args.Name then activeInputBlocks[args.Name] = nil end
  end
  fx.g.IsInputAllowed = function()
    return next(activeInputBlocks) == nil
  end
  fx.g.GetConfigOptionValue = function() return false end
  fx.g.HeroHasTrait = function() return false end
  fx.g.GetHeroTrait = function() return { Name = "SpellTimeSlowTrait", Icon = "IconTimeSlow" } end
  fx.g.GetProcessedTraitData = function(args) return deepCopy(fx.g.TraitData[args.TraitName] or { Name = args.TraitName }) end
  fx.g.GetTraitTooltip = function(td) return td and td.Name or "Trait" end
  fx.g.GetTraitFrame = function() return "Frame" end
  fx.g.HasActiveQuestForName = function() return false end
  fx.g.HasRoomRequiredObject = function() return false end
  fx.g.HasResources = function(costs)
    if type(costs) ~= "table" then return true end
    for k, amt in pairs(costs) do
      if (fx.g.GameState.Resources[k] or 0) < amt then return false end
    end
    return true
  end
  fx.g.SpendResources = function(costs)
    if type(costs) ~= "table" then return end
    for k, amt in pairs(costs) do
      fx.g.GameState.Resources[k] = (fx.g.GameState.Resources[k] or 0) - amt
    end
  end
  fx.g.GetResourceAmount = function(k) return fx.g.GameState.Resources[k] or 0 end
  local unlockCalls = 0
  fx.g.UnlockRoomExits = function(_, targetRoom)
    unlockCalls = unlockCalls + 1
    if type(targetRoom) == "table" then targetRoom.ExitsUnlocked = true end
  end
  fx.g.TableClear = function(t) if type(t) == "table" then for k in pairs(t) do t[k] = nil end end end
  fx.g.TableLength = function(t)
    local n = 0
    if type(t) == "table" then for _ in pairs(t) do n = n + 1 end end
    return n
  end
  fx.g.ConcatTableValues = function(dst, src)
    if type(dst) ~= "table" or type(src) ~= "table" then return dst end
    for _, v in ipairs(src) do dst[#dst + 1] = v end
    return dst
  end
  fx.g.RemoveFirstIndexValue = function(t)
    if type(t) == "table" and #t > 0 then return table.remove(t, 1) end
    return nil
  end
  fx.g.RemoveValueAndCollapse = function(t, val)
    if type(t) ~= "table" then return false end
    for i = #t, 1, -1 do
      if t[i] == val then table.remove(t, i); return true end
    end
    return false
  end
  fx.g.Contains = function(t, val)
    if type(t) ~= "table" then return false end
    for _, v in pairs(t) do if v == val then return true end end
    return false
  end
  fx.g.GetAllIds = function(comps)
    local ids = {}
    if type(comps) == "table" then
      for _, v in pairs(comps) do
        if type(v) == "table" and type(v.Id) == "number" then ids[#ids + 1] = v.Id end
      end
    end
    return ids
  end
  local nextCompId = 19900
  fx.g.CreateScreenComponent = function(tbl)
    nextCompId = nextCompId + 1
    local c = shallowCopy(tbl or {})
    c.Id = nextCompId
    return c
  end
  fx.g.CreateTalentTree = function()
    return {
      [1] = {
        [1] = { Name = "TalentNode1", Rarity = "Common" },
        [2] = { Name = "TalentNode2", Rarity = "Common" },
      },
      [2] = {
        [1] = { Name = "TalentNode3", Rarity = "Rare", LinkFrom = { 1, 2 } },
      },
    }
  end
  fx.g.CreateTalentTreeIcons = function(sc)
    local tree = fx.g.CurrentRun.Hero.SlottedSpell.Talents
    for colIdx, col in ipairs(tree) do
      for rowIdx, node in pairs(col) do
        local comp = fx.g.CreateScreenComponent({ Name = "ButtonTalent" })
        comp.TalentColumn = colIdx
        comp.TalentRow = rowIdx
        comp.Data = node
        comp.Valid = true
        comp.LinkObjects = {}
        comp.OnPressedFunctionName = "OnTalentPressed"
        sc.Components["TalentObject" .. colIdx .. "_" .. rowIdx] = comp
      end
    end
  end
  fx.g.ScreenData = {
    SpellScreen = {
      Name = "SpellScreen",
      BlockExitsReady = true,
      StartX = 0, StartY = 0, SpacerY = 100,
      Components = {
        Background = { Id = 19751 },
        TitleText = { Id = 19752 },
        FlavorText = { Id = 19753 },
        SelectButton = { Id = 19754 },
      },
      ComponentData = { Background = {} },
    },
    TalentScreen = {
      Name = "TalentScreen",
      BlockExitsReady = true,
      DefaultTalentScale = 1,
      Components = {
        BackgroundImage = { Id = 19761 },
        SpellIcon = { Id = 19762 },
        SpellFrame = { Id = 19763 },
        SpellText = { Id = 19764 },
        SpellDescription = { Id = 19765 },
        TitleText = { Id = 19766 },
        FlavorText = { Id = 19767 },
        CloseButton = { Id = 19768 },
        TalentPointText = { Id = 19769 },
        TalentPin = { Id = 19770 },
        TalentHover = { Id = 19771 },
      },
      ComponentData = { BackgroundImage = {} },
    },
    UpgradeChoice = {
      PurchaseButton = { Name = "ButtonSpell" },
      Highlight = {}, Icon = {}, IconOffsetX = 0, IconOffsetY = 0,
      TitleText = {}, DescriptionText = {}, TooltipOffsetX = 0, LineHeight = 20,
      StatLineLeft = {}, StatLineRight = {}, QuestIconOffsetX = 0, QuestIconOffsetY = 0,
      ButtonOffsetX = 0, Frame = {}, BonusIconOffsetX = 0, BonusIconOffsetY = 0,
      SpellDuoIconOffsetX = 0, SpellDuoIconOffsetY = 0,
    },
  }

  local retailEnv = setmetatable({}, {
    __index = function(_, k)
      local v = fx.g[k]
      if v ~= nil then return v end
      return _G[k]
    end,
    __newindex = function(_, k, v)
      fx.g[k] = v
    end,
  })
  for _, item in ipairs({
    { "HUDLogic.lua", "UnblockCombatUI" },
    { "HUDLogic.lua", "ShowCombatUI" },
    { "HUDLogic.lua", "HideCombatUI" },
    { "UILogic.lua", "AreScreensActive" },
    { "UILogic.lua", "OnScreenOpened" },
    { "UILogic.lua", "IsScreenOpen" },
    { "UILogic.lua", "GetTopScreen" },
    { "UILogic.lua", "GetComponentById" },
    { "UILogic.lua", "OnScreenCloseStarted" },
    { "UILogic.lua", "OnScreenCloseFinished" },
    { "UILogic.lua", "HandleScreenInput" },
    { "UILogic.lua", "CloseScreen" },
    { "UILogic.lua", "EnableGamepadCursor" },
    { "UILogic.lua", "DisableGamepadCursor" },
    { "UILogic.lua", "ZeroMouseTether" },
    { "UILogic.lua", "UnzeroMouseTether" },
    { "UILogic.lua", "SetGamepadNavigation" },
    { "UILogic.lua", "FreezePlayerUnit" },
    { "UILogic.lua", "UnfreezePlayerUnit" },
    { "InteractLogic.lua", "ClearCombatControlBlock" },
    { "InteractLogic.lua", "ToggleCombatControl" },
    { "InteractLogic.lua", "TogglePlayerMove" },
    { "InteractLogic.lua", "AddControlBlock" },
    { "InteractLogic.lua", "RemoveControlBlock" },
    { "InteractLogic.lua", "AddInteractBlock" },
    { "InteractLogic.lua", "RemoveInteractBlock" },
    { "ResourceLogic.lua", "HasResourceCost" },
    { "StoreLogic.lua", "RemoveStoreItem" },
    { "RunLogic.lua", "AddTimerBlock" },
    { "RunLogic.lua", "RemoveTimerBlock" },
    { "RunLogic.lua", "HasTimerBlock" },
    { "RoomLogic.lua", "CheckRoomExitsReady" },
    { "CombatLogic.lua", "SetPlayerInvulnerable" },
    { "CombatLogic.lua", "SetPlayerVulnerable" },
    { "CombatLogic.lua", "AddPlayerImmuneToForce" },
    { "CombatLogic.lua", "RemovePlayerImmuneToForce" },
    { "SpellLogic.lua", "UpdateTalentPointInvestedCache" },
    { "EventPresentation.lua", "LootPickupPresentation" },
    { "RoomPresentation.lua", "BoonInteractPresentation" },
    { "SpellPresentation.lua", "SelectSpellPresentation" },
    { "SpellScreenLogic.lua", "OpenSpellScreen" },
    { "SpellScreenLogic.lua", "GetEligibleSpells" },
    { "SpellScreenLogic.lua", "CreateSpellButtons" },
    { "SpellScreenLogic.lua", "AcceptAndCloseSpellScreen" },
    { "TalentScreenLogic.lua", "OpenTalentScreen" },
    { "TalentScreenLogic.lua", "UpdateTalentButtons" },
    { "TalentScreenLogic.lua", "UpdateAdditionalTalentPointButton" },
    { "TalentScreenLogic.lua", "RecreateTalentTree" },
    { "TalentScreenLogic.lua", "LeaveTalentTree" },
    { "TalentScreenLogic.lua", "TryCloseTalentTree" },
    { "TalentScreenLogic.lua", "OnTalentPressed" },
  }) do
    loadRetailFunction(item[1], item[2], retailEnv)
  end

  local mainFile = assert(io.open(SCRIPTS_DIR .. "/Main.lua", "r"))
  local mainSrc = mainFile:read("*a")
  mainFile:close()
  assert(load(mainSrc:sub(1, assert(mainSrc:find("function draw(", 1, true)) - 1), "retail-main-scheduler", "t", retailEnv))()
  loadRetailFunction("Main.lua", "LoadMap", retailEnv)
  fx.g.thread(function() end)

  local session = Session.new("serve", 4)
  local game = Game.new(session)
  game.map = "F_Combat01"
  game.roomSerial = 1
  game.roomLoad = {
    room = fx.g.CurrentRun.CurrentRoom, name = "F_Combat01", generation = 1,
    mapState = fx.g.SessionMapState, run = fx.g.CurrentRun, encounters = {}, encounterSerial = 0, id = 1,
  }
  game:InstallHooks()
  assert(SeatContext.install(game:SeatContext(), fx.g))

  local now = 10.0
  local clock = function() return now end
  local pipe = makeSteamPipe()
  local server = assert(Server.liveSteam(pipe.serverApi, 0, game, clock))
  local _, c1 = pipe.connectClient("76561198000999101", SteamTransport, clock)
  c1:send(Messages.hello("Alice", nil, 2, nil, BinWire.VERSION)); c1:flush()
  server:step(); c1:drain()
  game:RefreshSeatContext()

  local room = fx.g.CurrentRun.CurrentRoom
  fx.g.LoadMapInternal = function(args)
    fx.g.SessionState.MapLoads = fx.g.SessionState.MapLoads + 1
    fx.g.SessionMapState = deepCopy(fx.g.SessionMapState)
    fx.g.CurrentRun.CurrentRoom = deepCopy(room)
    room = fx.g.CurrentRun.CurrentRoom
    fx.g.ActiveScreens = {}
    fx.g.ActiveScreenOrder = {}
    fx.g.ScreenAnchors = {}
    fx.g.MapState.CombatUIHide = {}
    fx.g.MapState.ObjectiveUIHide = {}
    fx.g.MapState.BlockTimerFlags = {}
    fx.g.CurrentRun.Hero.InvulnerableFlags = {}
    fx.g.CurrentRun.Hero.ImmuneToForceFlags = {}
    fx.g.CurrentRun.Hero.UntargetableFlags = {}
    room.Name = args.Name
    room.ExitsUnlocked = false
    game:OnMap(room.Name)
  end

  local simFrame = 0
  local function stepFrames(count)
    for _ = 1, count do
      simFrame = simFrame + 1
      fx.g.update(simFrame / 60, simFrame / 60)
    end
  end
  local function sendEnv(seatId)
    local adj = server:ensureAdjudicate()
    local st = assert(adj:getSeat(seatId))
    return Messages.env(seatId, st.seatGen, adj.roomInst, st.tpEpoch, server.tick, now)
  end
  local function tryWalk(seatId)
    now = now + NetBudget.SIM_DT; server:step()
    local adj = server:ensureAdjudicate()
    local st = assert(adj:getSeat(seatId))
    return adj:handlePose(Messages.ePose(sendEnv(seatId), {
      x = st.pose.x + adj.poseBaseTol + 1, y = st.pose.y, z = 0,
      vx = 0, vy = 0, vz = 0, aimAngle = 0, mode = "walk", ackSnapTick = 0,
    }), server.tick + 1)
  end

  -- 19a. Astra R20 Blocker #1 (r20_last_error, r20_abort_map, r20_waiting + external):
  --      Ref-counted 0->1 opener ownership across overlapping same-seat pickups.
  do
    -- 19a-i (r20_last_error): two overlapping TalentDrops both fail -> all locks & points released.
    game:SeatHero(1).SlottedSpell = { Name = "SpellLaser", TraitName = "SpellLaserTrait", Talents = fx.g.CreateTalentTree() }
    fx.g.CurrentRun.NumTalentPoints = 0
    local origGrading = fx.g.AdjustColorGrading
    fx.g.AdjustColorGrading = function(a, ...)
      if type(a) == "table" and a.Name == "Devotion" then error("injected grading failure") end
      return origGrading(a, ...)
    end
    local errs = {}
    for i = 1, 2 do
      fx.g.thread(function()
        local okC, msg = pcall(function()
          game:InSeatContext(1, fx.g.OpenTalentScreen, {}, {
            Name = "TalentDrop", AddTalentPoints = 3, ObjectId = 9000 + i, BlockTextLines = true,
          })
        end)
        if not okC then errs[i] = msg end
      end)
      stepFrames(5)
    end
    stepFrames(240)
    ok(errs[1] ~= nil and errs[2] ~= nil, "19a-i: both overlapping openers failed")
    eq(fx.g.CurrentRun.NumTalentPoints, 0, "19a-i: both failed deltas rolled back to 0")
    eq(fx.g.CurrentRun.BlockTimerFlags.OpenTalentScreen, nil, "19a-i: OpenTalentScreen timer cleared")
    eq(fx.g.HasTimerBlock(fx.g.CurrentRun), false, "19a-i: HasTimerBlock == false")
    local blkLast = game:SeatInputBlock(1)
    eq(blkLast and blkLast.reasons["stock:LootPickupFunction"] or nil, nil, "19a-i: LootPickupFunction released")
    eq(fx.g.MapState.CombatUIHide.TalentScreen, nil, "19a-i: CombatUIHide.TalentScreen cleared")
    eq(game:SeatHero(1).InvulnerableFlags.TalentScreen, nil, "19a-i: InvulnerableFlags.TalentScreen cleared")
    eq(tryWalk(1).accepted, true, "19a-i: Seat 1 walks freely after both overlapping failures")

    -- 19a-ii (r20_abort_map): Opener 1 fails while Opener 2 waits, then retail LoadMap cancels Opener 2.
    local errsMap = {}
    for i = 1, 2 do
      fx.g.thread(function()
        local okC, msg = pcall(function()
          game:InSeatContext(1, fx.g.OpenTalentScreen, {}, {
            Name = "TalentDrop", AddTalentPoints = 3, ObjectId = 9010 + i, BlockTextLines = true,
          })
        end)
        if not okC then errsMap[i] = msg end
      end)
      stepFrames(18)
    end
    ok(errsMap[1] ~= nil and errsMap[2] == nil, "19a-ii: first failed while second was waiting")
    fx.g.thread(fx.g.LoadMap, { Name = "F_Combat02" })
    stepFrames(240)
    fx.g.AdjustColorGrading = origGrading
    eq(room.Name, "F_Combat02", "19a-ii: loaded F_Combat02")
    eq(fx.g.CurrentRun.BlockTimerFlags.OpenTalentScreen, nil, "19a-ii: OpenTalentScreen timer cleared on LoadMap")
    eq(fx.g.HasTimerBlock(fx.g.CurrentRun), false, "19a-ii: HasTimerBlock == false after LoadMap")
    local blkMap = game:SeatInputBlock(1)
    eq(blkMap and blkMap.reasons["stock:LootPickupFunction"] or nil, nil, "19a-ii: LootPickupFunction released after LoadMap")
    eq(tryWalk(1).accepted, true, "19a-ii: Seat 1 walks freely in F_Combat02")

    -- 19a-iii (r20_waiting): no fault; Opener 1 finishes & claims over wire while Opener 2 is STILL waiting ->
    --          LootPickupFunction & OpenTalentScreen timer stay held until Opener 2 finishes!
    game:SeatHero(1).SlottedSpell = { Name = "SpellLaser", TraitName = "SpellLaserTrait", Talents = fx.g.CreateTalentTree() }
    fx.g.CurrentRun.NumTalentPoints = 0
    fx.g.thread(function()
      game:InSeatContext(1, fx.g.OpenTalentScreen, {}, { Name = "MinorTalentDrop", AddTalentPoints = 1, ObjectId = 9021, BlockTextLines = true })
    end)
    stepFrames(65)
    fx.g.thread(function()
      game:InSeatContext(1, fx.g.OpenTalentScreen, {}, { Name = "MinorTalentDrop", AddTalentPoints = 1, ObjectId = 9022, BlockTextLines = true })
    end)
    stepFrames(80)
    local firstSc = assert(fx.g.ActiveScreens.TalentScreen)
    eq(firstSc.Source.ObjectId, 9021, "19a-iii: first TalentScreen open while second still waiting")
    now = now + NetBudget.SIM_DT; server:step()
    c1:send(Messages.eTalentInvest(sendEnv(1), { opToken = 19001, col = 1, row = 1 }), { lane = NetBudget.LANE_EVENT }); c1:flush()
    now = now + NetBudget.SIM_DT; server:step()
    eq(firstSc._h2tTalentSessionConsumed, true, "19a-iii: first TalentScreen claimed over wire")
    eq(game:SeatStockBlocks(1) and game:SeatStockBlocks(1).reasons["stock:LootPickupFunction"] or nil, true,
      "19a-iii: LootPickupFunction retained while second opener is waiting")
    eq(fx.g.HasTimerBlock(fx.g.CurrentRun), true, "19a-iii: OpenTalentScreen timer block retained while second opener is waiting")
    local walkWhileWait = tryWalk(1)
    eq(walkWhileWait.accepted, false, "19a-iii: Seat 1 still move_blocked until second presentation finishes")
    eq(walkWhileWait.reason, "move_blocked", "19a-iii: rejection reason == move_blocked")
    -- Let second opener finish pickup, open, and claim over wire -> all locks cleanly release!
    stepFrames(120)
    local secondSc = assert(fx.g.ActiveScreens.TalentScreen)
    eq(secondSc.Source.ObjectId, 9022, "19a-iii: second TalentScreen opened cleanly")
    eq(game:SeatHero(1).InvulnerableFlags.TalentScreen, true, "19a-iii: second TalentScreen retains hero invulnerability")
    eq(fx.g.MapState.CombatUIHide.TalentScreen, true, "19a-iii: second TalentScreen retains CombatUIHide")
    now = now + NetBudget.SIM_DT; server:step()
    c1:send(Messages.eTalentInvest(sendEnv(1), { opToken = 19002, col = 2, row = 1 }), { lane = NetBudget.LANE_EVENT }); c1:flush()
    now = now + NetBudget.SIM_DT; server:step()
    stepFrames(60)
    eq(fx.g.ActiveScreens.TalentScreen, nil, "19a-iii: second TalentScreen closed")
    eq(fx.g.HasTimerBlock(fx.g.CurrentRun), false, "19a-iii: timer block released after second finishes")
    eq(tryWalk(1).accepted, true, "19a-iii: Seat 1 walks freely after second closes")

    -- 19a-iv (external preservation): pre-existing external blocks survive overlapping opener failures!
    game:InSeatContext(1, fx.g.AddInputBlock, { Name = "LootPickupFunction" })
    fx.g.AddTimerBlock(fx.g.CurrentRun, "OpenTalentScreen")
    local origGradingExt = fx.g.AdjustColorGrading
    fx.g.AdjustColorGrading = function(a, ...)
      if type(a) == "table" and a.Name == "Devotion" then error("ext fail") end
      return origGradingExt(a, ...)
    end
    for i = 1, 2 do
      fx.g.thread(function()
        pcall(function()
          game:InSeatContext(1, fx.g.OpenTalentScreen, {}, { Name = "TalentDrop", AddTalentPoints = 3, ObjectId = 9030 + i, BlockTextLines = true })
        end)
      end)
      stepFrames(5)
    end
    stepFrames(240)
    fx.g.AdjustColorGrading = origGradingExt
    eq(game:SeatStockBlocks(1) and game:SeatStockBlocks(1).reasons["stock:LootPickupFunction"] or nil, true,
      "19a-iv: pre-existing external LootPickupFunction preserved")
    eq(fx.g.CurrentRun.BlockTimerFlags.OpenTalentScreen, true, "19a-iv: pre-existing external OpenTalentScreen timer preserved")
    game:InSeatContext(1, fx.g.RemoveInputBlock, { Name = "LootPickupFunction" })
    fx.g.RemoveTimerBlock(fx.g.CurrentRun, "OpenTalentScreen")
    eq(tryWalk(1).accepted, true, "19a-iv: external locks release cleanly when external caller removes them")
  end

  -- 19b. Astra R20 Major #2 (r20_points_retail & r20_points_control):
  --      Failed OpenTalentScreen subtracts ONLY its own addedExtra delta.
  do
    local function runPointsCase(label, failFirst, expectedDelta)
      game:SeatHero(1).SlottedSpell = { Name = "SpellLaser", TraitName = "SpellLaserTrait", Talents = fx.g.CreateTalentTree() }
      fx.g.CurrentRun.NumTalentPoints = 0
      local before = fx.g.CurrentRun.NumTalentPoints
      local errs = {}
      local origRecord = fx.g.RecordConsumableItem
      fx.g.RecordConsumableItem = function(item, ...)
        if failFirst and item.ObjectId == 9041 then error("injected first record failure") end
        return origRecord(item, ...)
      end
      local function openDrop(item)
        fx.g.thread(function()
          local okC, msg = pcall(function() game:InSeatContext(1, fx.g.OpenTalentScreen, {}, item) end)
          if not okC then errs[item.ObjectId] = msg end
        end)
      end
      openDrop({ Name = "TalentDrop", AddTalentPoints = 3, ObjectId = 9041, BlockTextLines = true })
      eq(fx.g.CurrentRun.NumTalentPoints, before + 2, label .. ": first drop added +2")
      stepFrames(5)
      openDrop({ Name = "TalentBigDrop", AddTalentPoints = 5, ObjectId = 9042, BlockTextLines = true })
      eq(fx.g.CurrentRun.NumTalentPoints, before + 6, label .. ": both drops credited +6")
      stepFrames(240)
      fx.g.RecordConsumableItem = origRecord
      local fresh = assert(fx.g.ActiveScreens.TalentScreen)
      eq(fresh.Source.ObjectId, 9042, label .. ": second pickup screen opened cleanly")
      if failFirst then
        ok(errs[9041] ~= nil and errs[9042] == nil, label .. ": only first pickup errored")
      else
        eq(errs[9041], nil, label .. ": control first succeeded")
        eq(errs[9042], nil, label .. ": control second succeeded")
      end
      eq(fx.g.CurrentRun.NumTalentPoints, before + expectedDelta, label .. ": exact delta points preserved")
      fx.g.KillNonPersistentThreads()
      fx.g.ActiveScreens = {}
      fx.g.ActiveScreenOrder = {}
      fx.g.MapState.CombatUIHide = {}
      game:InSeatContext(1, fx.g.UnfreezePlayerUnit, "TalentScreen")
      fx.g.RemoveTimerBlock(fx.g.CurrentRun, "TalentScreen")
      stepFrames(5)
    end
    runPointsCase("19b-fail", true, 4)
    runPointsCase("19b-ctrl", false, 6)
  end

  -- 19c. Astra R20 Major #3 (r20_old_open & r20_old_wire + TalentScreen symmetry):
  --      Stale-room OpenSpellScreen & OpenTalentScreen abort early via STALE_ROOM_ABORT
  --      before creating buttons, entering HandleScreenInput, or opening a stale screen.
  do
    game:SeatHero(1).SlottedSpell = nil
    game:SeatHero(1).Traits = {}
    game:SeatHero(1).TraitDictionary = {}
    fx.g.SessionMapState.SelectedSpells = { "SpellTimeSlow", "SpellLaser", "SpellMeteor" }
    fx.g.thread(function()
      game:InSeatContext(1, fx.g.OpenSpellScreen, {
        Name = "SpellDrop", ObjectId = 9051, StripRequirements = true, BlockTextLines = true,
      }, {}, game:SeatHero(1))
    end)
    local oldSpellSc = assert(fx.g.ActiveScreens.SpellScreen)
    eq(oldSpellSc.Components.PurchaseButton1, nil, "19c-spell: buttons not created yet during pickup wait")
    fx.g.LoadMapInternal({ Name = "F_Combat03" })
    eq(fx.g.CheckRoomExitsReady(room), true, "19c-spell: F_Combat03 exits ready before old opener resumes")
    stepFrames(240)
    eq(oldSpellSc.Components.PurchaseButton1, nil, "19c-spell: stale opener aborted before CreateSpellButtons")
    eq(oldSpellSc.KeepOpen, false, "19c-spell: stale opener never entered HandleScreenInput")
    eq(fx.g.ActiveScreens.SpellScreen, nil, "19c-spell: stale opener did not pollute ActiveScreens")
    eq(game.seatSpellOffers and game.seatSpellOffers[1] or nil, nil, "19c-spell: no stale spell offer registered")
    now = now + NetBudget.SIM_DT; server:step()
    c1:send(Messages.eSpellChoose(sendEnv(1), { opToken = 19010, spellIdx = 1 }), { lane = NetBudget.LANE_EVENT }); c1:flush()
    now = now + NetBudget.SIM_DT; server:step()
    eq(game:SeatHero(1).SlottedSpell, nil, "19c-spell: wire E_SPELL_CHOOSE rejected in F_Combat03")
    eq(room.ExitsUnlocked, false, "19c-spell: F_Combat03 exits remained untouched")
    eq(tryWalk(1).accepted, true, "19c-spell: Seat 1 walks freely in F_Combat03")

    -- Symmetric: stale-room OpenTalentScreen aborts cleanly before OnScreenOpened!
    game:SeatHero(1).SlottedSpell = { Name = "SpellLaser", TraitName = "SpellLaserTrait", Talents = fx.g.CreateTalentTree() }
    fx.g.thread(function()
      game:InSeatContext(1, fx.g.OpenTalentScreen, {}, {
        Name = "TalentDrop", AddTalentPoints = 3, ObjectId = 9052, BlockTextLines = true,
      })
    end)
    eq(fx.g.ActiveScreens.TalentScreen, nil, "19c-talent: waiting in pickup presentation")
    fx.g.LoadMapInternal({ Name = "F_Combat04" })
    stepFrames(240)
    eq(fx.g.ActiveScreens.TalentScreen, nil, "19c-talent: stale opener aborted before opening TalentScreen in F_Combat04")
    eq(tryWalk(1).accepted, true, "19c-talent: Seat 1 walks freely in F_Combat04")
  end

  -- 19d. Astra R20 Major #4 (r20_protect):
  --      Stale-room AcceptAndCloseSpellScreen aborts on SetPlayerVulnerable and restores
  --      ALL 3 hero protection flags + freeze for a surviving new-room SpellScreen.
  do
    local origBoon = fx.g.BoonInteractPresentation
    fx.g.BoonInteractPresentation = empty
    game:SeatHero(1).SlottedSpell = nil
    game:SeatHero(1).Traits = {}
    game:SeatHero(1).TraitDictionary = {}
    fx.g.SessionMapState.SelectedSpells = { "SpellTimeSlow", "SpellLaser", "SpellMeteor" }
    fx.g.thread(function()
      game:InSeatContext(1, fx.g.OpenSpellScreen, {
        Name = "SpellDrop", ObjectId = 9061, StripRequirements = true, BlockTextLines = true,
      }, {}, game:SeatHero(1))
    end)
    local scOld = assert(fx.g.ActiveScreens.SpellScreen)
    stepFrames(240)
    fx.g.NotifyResultsTable.ScreenInputSpellScreen = scOld.Components.PurchaseButton1.Id
    fx.g.notifyExistingWaiters("ScreenInputSpellScreen")
    stepFrames(9)
    eq(scOld._h2tSpellLocalAcceptInFlight, true, "19d: old AcceptAndCloseSpellScreen suspended mid-confirm")

    -- Direct room transition WITHOUT KillNonPersistentThreads, then open a NEW SpellScreen!
    fx.g.LoadMapInternal({ Name = "F_Combat05" })
    fx.g.SessionMapState.SelectedSpells = { "SpellLaser", "SpellMeteor", "SpellTimeSlow" }
    fx.g.thread(function()
      game:InSeatContext(1, fx.g.OpenSpellScreen, {
        Name = "SpellDrop", ObjectId = 9062, StripRequirements = true, BlockTextLines = true,
      }, {}, game:SeatHero(1))
    end)
    local fresh = assert(fx.g.ActiveScreens.SpellScreen)
    ok(fresh ~= scOld, "19d: fresh SpellScreen opened in F_Combat05")
    local hero1 = game:SeatHero(1)
    eq(hero1.InvulnerableFlags.SpellScreen, true, "19d: fresh starts Invulnerable")
    eq(hero1.UntargetableFlags.SpellScreen, true, "19d: fresh starts Untargetable")
    eq(hero1.ImmuneToForceFlags.SpellScreen, true, "19d: fresh starts ImmuneToForce")

    -- Resume the stale-room confirmation coroutine!
    stepFrames(240)
    eq(fx.g.ActiveScreens.SpellScreen, fresh, "19d: fresh SpellScreen still registered")
    eq(fresh.KeepOpen, true, "19d: fresh SpellScreen still KeepOpen")
    eq(hero1.InvulnerableFlags.SpellScreen, true, "19d: InvulnerableFlags.SpellScreen preserved")
    eq(hero1.UntargetableFlags.SpellScreen, true, "19d: UntargetableFlags.SpellScreen preserved")
    eq(hero1.ImmuneToForceFlags.SpellScreen, true, "19d: ImmuneToForceFlags.SpellScreen preserved")
    eq(tryWalk(1).accepted, false, "19d: fresh SpellScreen freeze preserved")

    -- Clean up fresh SpellScreen via KillNonPersistentThreads + LoadMap.
    fx.g.BoonInteractPresentation = origBoon
    fx.g.thread(fx.g.LoadMap, { Name = "F_Combat06" })
    stepFrames(240)
    eq(tryWalk(1).accepted, true, "19d: clean recovery in F_Combat06")
  end

  -- 19e. Astra R20 Major #5 (r20_register):
  --      Exception DURING retail OnScreenOpened (SetConfigOption UseOcclusion=false)
  --      detaches ActiveScreens.TalentScreen & ActiveScreenOrder, releases freeze/
  --      protections/HUD/timer, restores CheckRoomExitsReady == true, and retries
  --      pending exit unlock.
  do
    game:SeatHero(1).SlottedSpell = { Name = "SpellLaser", TraitName = "SpellLaserTrait", Talents = fx.g.CreateTalentTree() }
    room.ExitsUnlocked = false
    room.ActiveEncounters = {}
    unlockCalls = 0
    local origSetCfg = fx.g.SetConfigOption
    fx.g.SetConfigOption = function(a, ...)
      if type(a) == "table" and a.Name == "UseOcclusion" and a.Value == false then
        -- Simulate one-shot exit check arriving right before the mid-OnScreenOpened error.
        eq(fx.g.CheckRoomExitsReady(room), false, "19e: CheckRoomExitsReady blocked while TalentScreen registered mid-OnScreenOpened")
        error("injected UseOcclusion failure")
      end
      return origSetCfg(a, ...)
    end
    local okRO, errRO = pcall(function()
      game:InSeatContext(1, fx.g.OpenTalentScreen, { ReadOnly = true })
    end)
    fx.g.SetConfigOption = origSetCfg
    eq(okRO, false, "19e: mid-OnScreenOpened error propagated")
    ok(tostring(errRO):find("injected UseOcclusion failure", 1, true) ~= nil, "19e: original error preserved")
    eq(fx.g.ActiveScreens.TalentScreen, nil, "19e: ActiveScreens.TalentScreen detached")
    eq(#fx.g.ActiveScreenOrder, 0, "19e: ActiveScreenOrder cleaned")
    eq(game:SeatHero(1).InvulnerableFlags.TalentScreen, nil, "19e: InvulnerableFlags cleared")
    eq(game:SeatHero(1).UntargetableFlags.TalentScreen, nil, "19e: UntargetableFlags cleared")
    eq(game:SeatHero(1).ImmuneToForceFlags.TalentScreen, nil, "19e: ImmuneToForceFlags cleared")
    eq(fx.g.MapState.CombatUIHide.TalentScreen, nil, "19e: CombatUIHide cleared")
    eq(fx.g.HasTimerBlock(fx.g.CurrentRun), false, "19e: timer block cleared")
    local blkRO = game:SeatInputBlock(1)
    eq(blkRO and blkRO.move or false, false, "19e: Seat 1 unfrozen")
    eq(fx.g.CheckRoomExitsReady(room), true, "19e: CheckRoomExitsReady restored to true")
    eq(room.ExitsUnlocked, true, "19e: pending exit unlock retried after mid-OnScreenOpened failure")
    eq(unlockCalls, 1, "19e: UnlockRoomExits ran once")
  end
end)

-- ============================================================================
-- Test 20: Astra R21 Closure — LootPickupPresentation Hook & External Claim
--          Retirement, Cancel-Point TalentPoints Rollback, Stale-Room
--          SetConfigOption Abort, and Failed Screen UI Component Destruction
--   20a. Blocker #1 (r21_full_cancel, r21_use_mixed & external retirement):
--        Overlapping retail UseLoot (boon) and TalentDrop track
--        LootPickupFunction uniformly via LootPickupPresentation; external
--        release while tracked holders remain retires external ownership.
--   20b. Major #2 (r21_points_wire):
--        Cancelling an unrecorded TalentDrop via LoadMap/KillNonPersistentThreads
--        (or stale-room abort) rolls back addedExtra NumTalentPoints so no
--        phantom points fund E_TALENT_INVEST in the next room.
--   20c. Major #3 (r21_nav_r20_protect):
--        Resumed stale-room AcceptAndCloseSpellScreen aborts before
--        SetConfigOption, preserving a surviving new-room SpellScreen's
--        FreeFormSelectWrapY & ExclusiveInteractGroup plus hero protections.
--   20d. Major #4 (r21_components):
--        Failed local AcceptAndCloseSpellScreen, TryCloseTalentTree, and
--        OpenTalentScreen destroy allocated screen.Components via Destroy.
-- ============================================================================
runTest("20. Astra R21 Closure: LootPickupPresentation ref-counting, cancel points rollback, SetConfigOption stale abort & failed UI component destruction", function()
  local fx = makeEnv()
  local Session = fx.env.import("protocol/session.lua")
  local Game = fx.env.import("hack/game.lua")
  local Server = fx.env.import("authority/server.lua")
  local SeatContext = fx.env.import("hack/seat_context.lua")
  local Messages = fx.env.import("protocol/messages.lua")
  local NetBudget = fx.env.import("protocol/net_budget.lua")
  local SteamTransport = fx.env.import("net/steam_transport.lua")
  local BinWire = fx.env.import("protocol/bin_wire.lua")

  local function empty() end
  fx.g.SessionMapState.PlayerMoveBlocks = {}
  fx.g.SessionMapState.PlayerControlBlocks = {}
  fx.g.SessionMapState.AllTalentsInvested = false
  fx.g.SessionMapState.WeaponsDisabled = false
  fx.g.SessionMapState.ElapsedTimeMultiplierIgnores = {}
  fx.g.SessionMapState.PresentationQueue = {}
  fx.g.FrameState = {}
  fx.g.ActiveScreenOrder = {}
  fx.g.GamepadCursorRequests = {}
  fx.g.GamepadNavigationDefaults = {
    "FreeFormSelectStepDistance",
    "FreeFormSelectWrapY",
    "ExclusiveInteractGroup",
  }
  fx.g.GameState.ScreensViewed = {}
  fx.g.GameState.Resources = { Money = 500 }
  fx.g.CurrentRun.ScreenViewRecord = {}
  fx.g.CurrentRun.ActiveBounty = nil
  fx.g.CurrentRun.BlockTimerFlags = {}
  fx.g.CurrentRun.CurrentRoom.ActiveEncounters = {}
  fx.g.CurrentRun.CurrentRoom.ExitsUnlocked = false
  fx.g.CurrentRun.Hero.HeroTraitValuesCache = {}
  fx.g.CurrentRun.Hero.ImmuneToForceFlags = {}
  fx.g.CurrentRun.Hero.InvulnerableFlags = {}
  fx.g.CurrentRun.Hero.UntargetableFlags = {}
  fx.g.UIData = { TalentMenuId = "TalentMenu", SpellMenuId = "SpellMenu", BoonMenuId = "BoonMenu", ZeroMouseFlags = {} }
  fx.g.ConfigOptionCache = { HUDOpacity = 1, ShowUIAnimations = true }
  fx.g.GlobalVoiceLines = {}
  fx.g.WeaponSets = { HeroAllWeapons = {}, HeroPrimaryWeapons = {}, HeroSecondaryWeapons = {} }
  fx.g.WeaponSetLookups = { HeroSecondaryWeaponsLinked = {} }
  fx.g.ScreenAnchors = {}
  fx.g.NotifyResultsTable = {}
  fx.g._events = {}
  fx.g.CombatUI = { AutoHideEnabled = false, HideThreadName = "auto" }
  fx.g.MapState.BlockTimerFlags = {}
  fx.g.MapState.EquippedWeapons = {}
  fx.g.MapState.CombatUIHide = {}
  fx.g.MapState.ObjectiveUIHide = {}
  fx.g.RoomThreadName = "RoomThread"
  fx.g.RoomData = { BaseRoom = {} }
  fx.g.GetComponentByHotkey = function() return nil end
  fx.g.HasExchangeOnLoot = function() return false end
  fx.g.HasHeroTraitValue = function() return false end
  fx.g.SpellData = {
    SpellTimeSlow = { Name = "SpellTimeSlow", TraitName = "SpellTimeSlowTrait", Talents = { Legendary = {} } },
    SpellLaser = { Name = "SpellLaser", TraitName = "SpellLaserTrait", Talents = { Legendary = {} } },
    SpellMeteor = { Name = "SpellMeteor", TraitName = "SpellMeteorTrait", Talents = { Legendary = {} } },
  }
  fx.g.TraitData = {
    SpellTimeSlowTrait = { Name = "SpellTimeSlowTrait", Icon = "IconTimeSlow" },
    SpellLaserTrait = { Name = "SpellLaserTrait", Icon = "IconLaser" },
    SpellMeteorTrait = { Name = "SpellMeteorTrait", Icon = "IconMeteor" },
    TalentNode1 = { Name = "TalentNode1", Icon = "IconNode1" },
    TalentNode2 = { Name = "TalentNode2", Icon = "IconNode2" },
    TalentNode3 = { Name = "TalentNode3", Icon = "IconNode3" },
  }
  fx.g.SpellTalentData = {
    InitialBonuses = {
      [1] = { Animation = "MoonPhase1", Text = "Bonus1", BonusPoints = 2 },
      [2] = { Animation = "MoonPhase2", Text = "Bonus2", BonusPoints = 1 },
      [3] = { Animation = "MoonPhase3", Text = "Bonus3", BonusPoints = 0 },
    },
    ServeDuoGameRequirements = {},
  }
  fx.g.Color = { Transparent = { 0, 0, 0, 0 } }
  fx.g.ScreenCenterNativeOffsetX = 0
  fx.g.ScreenCenterNativeOffsetY = 0
  fx.g.DefaultControlGroups = { "Move", "Attack1", "Attack2", "Attack3", "Rush", "Use", "Shout" }
  fx.g.AllCombatControls = { "Attack1", "Attack2", "Attack3", "Rush", "Use", "Shout" }
  fx.g.MoveControls = { "Move" }

  local activeInputBlocks = {}
  local configState = {}
  local destroyedIds = {}
  for _, name in ipairs({
    "SetInvulnerable", "SetVulnerable", "Damage", "Shake",
    "UpdateTalentContextualAction", "InvalidTalentActionPresentation", "StopSound",
    "SetThreadWait", "AdjustFullscreenBloom", "AdjustColorGrading", "DrawScreenRelative",
    "ShakeScreen", "GetNarrativeDataValue", "GetRandomEligibleTextLines",
    "GenericScreenCloseFinishedPresentation", "NotifyOnInteractOrControlPressed",
    "UpdateTimerDependentTraits", "RandomSynchronize",
    "DebugPrint", "HideAllUseButtons", "ShowAllUseButtons", "GenericScreenOpenStartPresentation",
    "GenericScreenClosePresentation", "StartHideAfterDelayThread", "CheckQuestStatus",
    "HideTopMenuScreenTooltips", "ModifyTextBox", "ClearUseTarget", "InvalidateCheckpoint",
    "AltAspectRatioFramesShow", "AltAspectRatioFramesHide", "LoadVoiceBanks",
    "SetAlpha", "RemoveScreenEdgeIndicator", "RecordConsumableItem", "SetAnimation",
    "SetThingProperty", "UseableOn", "ToggleControl", "SetPlayerPhasing",
    "SetPlayerUnphasing", "TalentScreenCloseFinishedPresentation",
    "SpellDropInteractPresentationEnd", "UpdateTalentButtonsPresentation", "CreateTextBox",
    "CreateTextBoxWithFormat", "SetInteractProperty", "AttachLua", "TeleportCursor",
    "CreateAnimation", "OpenSpellScreenPresentation", "CloseSpellScreenPresentation",
    "SpellReadyPresentation", "SetTraitTextData", "killTaggedThreads", "CheckObjectiveSet",
    "UseHeroTraitsWithValue", "AngleTowardTarget", "GodLootPickupPresentation",
    "HandleCharonPurchase", "UpdateTraitSummary", "HideTraitUI", "HideMoneyUI", "HideRerollUI",
    "HideResourceUIs", "HideManaMeter", "HideHealthUI", "HideAmmoUI", "HideDaggerUI",
    "HideAxeUI", "HideLobUI", "HideSuitUI", "HideStaffUI", "HideTorchUI",
    "ShowManaMeter", "ShowAmmoUI", "ShowAxeUI", "ShowDaggerUI", "ShowStaffUI", "ShowTorchUI",
    "ShowSuitUI", "ShowLobUI", "ShowHealthUI", "ShowTraitUI",
    "ShowResourceUIs", "ShowObjectivesUI", "HideAfterDelay", "CreateTalentLink",
    "SetUnitProperty", "SetScale", "Flash", "StopAnimation", "HighlightTalentButton",
    "TalentScreenSelectPresentation", "TalentScreenOpenPresentation", "OpenTalentScreenPresentation",
    "SetWeaponProperty", "RemoveFromGroup", "AddToGroup",
    "SetColor", "Move", "Stop", "Halt", "EndAutoLock", "ToggleMove", "UpdateRerollUI",
    "SetPlayerVulnerablePresentation", "DestroyTextBox",
    "draw", "DoRumble", "DestroyOnDelay", "RecordUse", "RefillMana",
    "MarkObjectiveComplete", "SetAdvancedTooltipMixing",
    "ShowGunUI", "HideGunUI", "HideObjectivesUI", "HideRunIntro", "HideCombatUIThread",
    "ToggleCombatControl", "TogglePlayerMove", "CreateScreenFromData",
    "UpdateHeroTraitDictionary", "ShowTraitTrayScreen", "PlayTextLines",
    "PlaySound", "PlayVoiceLines", "CannotUseDoorPresentation",
    "DeferredCombatPresentation", "DeferredUIScripts", "DeferredAudioScripts",
    "UpgradeChoiceScreenOpenStartPresentation", "CreateBoonLootButtons",
    "UpgradeChoiceScreenCloseStartPresentation", "UpgradeChoiceScreenCloseFinishedPresentation",
  }) do
    if fx.g[name] == nil then fx.g[name] = empty end
  end
  fx.g.SetConfigOption = function(args)
    if type(args) == "table" and args.Name ~= nil then
      configState[args.Name] = args.Value
    end
  end
  local baseDestroy = fx.g.Destroy
  fx.g.Destroy = function(args, ...)
    if type(args) == "table" then
      if args.Id ~= nil then destroyedIds[args.Id] = true end
      for _, id in pairs(args.Ids or {}) do destroyedIds[id] = true end
    end
    return baseDestroy(args, ...)
  end
  fx.g.SpawnObstacle = function() return 743 end
  fx.g.CreateScreenObstacle = function() return 744 end
  fx.g.AddInputBlock = function(args)
    if type(args) == "table" and args.Name then activeInputBlocks[args.Name] = true end
  end
  fx.g.RemoveInputBlock = function(args)
    if type(args) == "table" and args.Name then activeInputBlocks[args.Name] = nil end
  end
  fx.g.IsInputAllowed = function()
    return next(activeInputBlocks) == nil
  end
  fx.g.GetConfigOptionValue = function() return false end
  fx.g.HeroHasTrait = function() return false end
  fx.g.GetHeroTrait = function() return { Name = "SpellTimeSlowTrait", Icon = "IconTimeSlow" } end
  fx.g.GetProcessedTraitData = function(args) return deepCopy(fx.g.TraitData[args.TraitName] or { Name = args.TraitName }) end
  fx.g.GetTraitTooltip = function(td) return td and td.Name or "Trait" end
  fx.g.GetTraitFrame = function() return "Frame" end
  fx.g.HasActiveQuestForName = function() return false end
  fx.g.HasRoomRequiredObject = function() return false end
  fx.g.HasResources = function(costs)
    if type(costs) ~= "table" then return true end
    for k, amt in pairs(costs) do
      if (fx.g.GameState.Resources[k] or 0) < amt then return false end
    end
    return true
  end
  fx.g.SpendResources = function(costs)
    if type(costs) ~= "table" then return end
    for k, amt in pairs(costs) do
      fx.g.GameState.Resources[k] = (fx.g.GameState.Resources[k] or 0) - amt
    end
  end
  fx.g.GetResourceAmount = function(k) return fx.g.GameState.Resources[k] or 0 end
  fx.g.UnlockRoomExits = function(_, targetRoom)
    if type(targetRoom) == "table" then targetRoom.ExitsUnlocked = true end
  end
  fx.g.TableClear = function(t) if type(t) == "table" then for k in pairs(t) do t[k] = nil end end end
  fx.g.TableLength = function(t)
    local n = 0
    if type(t) == "table" then for _ in pairs(t) do n = n + 1 end end
    return n
  end
  fx.g.ConcatTableValues = function(dst, src)
    if type(dst) ~= "table" or type(src) ~= "table" then return dst end
    for _, v in ipairs(src) do dst[#dst + 1] = v end
    return dst
  end
  fx.g.RemoveFirstIndexValue = function(t)
    if type(t) == "table" and #t > 0 then return table.remove(t, 1) end
    return nil
  end
  fx.g.RemoveValueAndCollapse = function(t, val)
    if type(t) ~= "table" then return false end
    for i = #t, 1, -1 do
      if t[i] == val then table.remove(t, i); return true end
    end
    return false
  end
  fx.g.Contains = function(t, val)
    if type(t) ~= "table" then return false end
    for _, v in pairs(t) do if v == val then return true end end
    return false
  end
  fx.g.GetAllIds = function(comps)
    local ids = {}
    if type(comps) == "table" then
      for _, v in pairs(comps) do
        if type(v) == "table" and type(v.Id) == "number" then ids[#ids + 1] = v.Id end
      end
    end
    return ids
  end
  local nextCompId = 20100
  fx.g.CreateScreenComponent = function(tbl)
    nextCompId = nextCompId + 1
    local c = shallowCopy(tbl or {})
    c.Id = nextCompId
    return c
  end
  fx.g.CreateTalentTree = function()
    return {
      [1] = {
        [1] = { Name = "TalentNode1", Rarity = "Common" },
        [2] = { Name = "TalentNode2", Rarity = "Common" },
      },
      [2] = {
        [1] = { Name = "TalentNode3", Rarity = "Rare", LinkFrom = { 1, 2 } },
      },
    }
  end
  fx.g.CreateTalentTreeIcons = function(sc)
    local tree = fx.g.CurrentRun.Hero.SlottedSpell.Talents
    for colIdx, col in ipairs(tree) do
      for rowIdx, node in pairs(col) do
        local comp = fx.g.CreateScreenComponent({ Name = "ButtonTalent" })
        comp.TalentColumn = colIdx
        comp.TalentRow = rowIdx
        comp.Data = node
        comp.Valid = true
        comp.LinkObjects = {}
        comp.OnPressedFunctionName = "OnTalentPressed"
        sc.Components["TalentObject" .. colIdx .. "_" .. rowIdx] = comp
      end
    end
  end
  fx.g.ScreenData = {
    SpellScreen = {
      Name = "SpellScreen",
      BlockExitsReady = true,
      StartX = 0, StartY = 0, SpacerY = 100,
      Components = {
        Background = { Id = 20751 },
        TitleText = { Id = 20752 },
        FlavorText = { Id = 20753 },
        SelectButton = { Id = 20754 },
      },
      ComponentData = { Background = {} },
    },
    TalentScreen = {
      Name = "TalentScreen",
      BlockExitsReady = true,
      DefaultTalentScale = 1,
      Components = {
        BackgroundImage = { Id = 20761 },
        SpellIcon = { Id = 20762 },
        SpellFrame = { Id = 20763 },
        SpellText = { Id = 20764 },
        SpellDescription = { Id = 20765 },
        TitleText = { Id = 20766 },
        FlavorText = { Id = 20767 },
        CloseButton = { Id = 20768 },
        TalentPointText = { Id = 20769 },
        TalentPin = { Id = 20770 },
        TalentHover = { Id = 20771 },
      },
      ComponentData = { BackgroundImage = {} },
    },
    UpgradeChoice = {
      Name = "UpgradeChoice",
      BlockExitsReady = true,
      Components = { ShopBackgroundGradient = { Id = 20781 }, TitleText = { Id = 20782 } },
      ComponentData = { OlympusBackground = {} },
      GamepadNavigation = {},
      PurchaseButton = { Name = "ButtonSpell" },
      Highlight = {}, Icon = {}, IconOffsetX = 0, IconOffsetY = 0,
      TitleText = {}, DescriptionText = {}, TooltipOffsetX = 0, LineHeight = 20,
      StatLineLeft = {}, StatLineRight = {}, QuestIconOffsetX = 0, QuestIconOffsetY = 0,
      ButtonOffsetX = 0, Frame = {}, BonusIconOffsetX = 0, BonusIconOffsetY = 0,
      SpellDuoIconOffsetX = 0, SpellDuoIconOffsetY = 0,
    },
  }

  local retailEnv = setmetatable({}, {
    __index = function(_, k)
      local v = fx.g[k]
      if v ~= nil then return v end
      return _G[k]
    end,
    __newindex = function(_, k, v)
      fx.g[k] = v
    end,
  })
  for _, item in ipairs({
    { "HUDLogic.lua", "UnblockCombatUI" },
    { "HUDLogic.lua", "ShowCombatUI" },
    { "HUDLogic.lua", "HideCombatUI" },
    { "UILogic.lua", "AreScreensActive" },
    { "UILogic.lua", "OnScreenOpened" },
    { "UILogic.lua", "IsScreenOpen" },
    { "UILogic.lua", "GetTopScreen" },
    { "UILogic.lua", "GetComponentById" },
    { "UILogic.lua", "OnScreenCloseStarted" },
    { "UILogic.lua", "OnScreenCloseFinished" },
    { "UILogic.lua", "HandleScreenInput" },
    { "UILogic.lua", "CloseScreen" },
    { "UILogic.lua", "EnableGamepadCursor" },
    { "UILogic.lua", "DisableGamepadCursor" },
    { "UILogic.lua", "ZeroMouseTether" },
    { "UILogic.lua", "UnzeroMouseTether" },
    { "UILogic.lua", "SetGamepadNavigation" },
    { "UILogic.lua", "FreezePlayerUnit" },
    { "UILogic.lua", "UnfreezePlayerUnit" },
    { "InteractLogic.lua", "ClearCombatControlBlock" },
    { "InteractLogic.lua", "ToggleCombatControl" },
    { "InteractLogic.lua", "TogglePlayerMove" },
    { "InteractLogic.lua", "AddControlBlock" },
    { "InteractLogic.lua", "RemoveControlBlock" },
    { "InteractLogic.lua", "AddInteractBlock" },
    { "InteractLogic.lua", "RemoveInteractBlock" },
    { "InteractLogic.lua", "UseLoot" },
    { "InteractLogic.lua", "HandleLootPickup" },
    { "UpgradeChoiceLogic.lua", "OpenUpgradeChoiceMenu" },
    { "UpgradeChoiceLogic.lua", "CloseUpgradeChoiceScreen" },
    { "ResourceLogic.lua", "HasResourceCost" },
    { "StoreLogic.lua", "RemoveStoreItem" },
    { "RunLogic.lua", "AddTimerBlock" },
    { "RunLogic.lua", "RemoveTimerBlock" },
    { "RunLogic.lua", "HasTimerBlock" },
    { "RoomLogic.lua", "CheckRoomExitsReady" },
    { "CombatLogic.lua", "SetPlayerInvulnerable" },
    { "CombatLogic.lua", "SetPlayerVulnerable" },
    { "CombatLogic.lua", "AddPlayerImmuneToForce" },
    { "CombatLogic.lua", "RemovePlayerImmuneToForce" },
    { "SpellLogic.lua", "UpdateTalentPointInvestedCache" },
    { "EventPresentation.lua", "LootPickupPresentation" },
    { "RoomPresentation.lua", "BoonInteractPresentation" },
    { "SpellPresentation.lua", "SelectSpellPresentation" },
    { "SpellScreenLogic.lua", "OpenSpellScreen" },
    { "SpellScreenLogic.lua", "GetEligibleSpells" },
    { "SpellScreenLogic.lua", "CreateSpellButtons" },
    { "SpellScreenLogic.lua", "AcceptAndCloseSpellScreen" },
    { "TalentScreenLogic.lua", "OpenTalentScreen" },
    { "TalentScreenLogic.lua", "UpdateTalentButtons" },
    { "TalentScreenLogic.lua", "UpdateAdditionalTalentPointButton" },
    { "TalentScreenLogic.lua", "RecreateTalentTree" },
    { "TalentScreenLogic.lua", "LeaveTalentTree" },
    { "TalentScreenLogic.lua", "TryCloseTalentTree" },
    { "TalentScreenLogic.lua", "OnTalentPressed" },
  }) do
    loadRetailFunction(item[1], item[2], retailEnv)
  end

  local mainFile = assert(io.open(SCRIPTS_DIR .. "/Main.lua", "r"))
  local mainSrc = mainFile:read("*a")
  mainFile:close()
  assert(load(mainSrc:sub(1, assert(mainSrc:find("function draw(", 1, true)) - 1), "retail-main-scheduler", "t", retailEnv))()
  loadRetailFunction("Main.lua", "LoadMap", retailEnv)
  fx.g.thread(function() end)

  local session = Session.new("serve", 4)
  local game = Game.new(session)
  game.map = "F_Combat01"
  game.roomSerial = 1
  game.roomLoad = {
    room = fx.g.CurrentRun.CurrentRoom, name = "F_Combat01", generation = 1,
    mapState = fx.g.SessionMapState, run = fx.g.CurrentRun, encounters = {}, encounterSerial = 0, id = 1,
  }
  game:InstallHooks()
  assert(SeatContext.install(game:SeatContext(), fx.g))

  local now = 10.0
  local clock = function() return now end
  local pipe = makeSteamPipe()
  local server = assert(Server.liveSteam(pipe.serverApi, 0, game, clock))
  local _, c1 = pipe.connectClient("76561198000999201", SteamTransport, clock)
  c1:send(Messages.hello("Alice", nil, 2, nil, BinWire.VERSION)); c1:flush()
  server:step(); c1:drain()
  game:RefreshSeatContext()

  local room = fx.g.CurrentRun.CurrentRoom
  fx.g.LoadMapInternal = function(args)
    fx.g.SessionState.MapLoads = fx.g.SessionState.MapLoads + 1
    fx.g.SessionMapState = deepCopy(fx.g.SessionMapState)
    fx.g.CurrentRun.CurrentRoom = deepCopy(room)
    room = fx.g.CurrentRun.CurrentRoom
    fx.g.ActiveScreens = {}
    fx.g.ActiveScreenOrder = {}
    fx.g.ScreenAnchors = {}
    fx.g.MapState.CombatUIHide = {}
    fx.g.MapState.ObjectiveUIHide = {}
    fx.g.MapState.BlockTimerFlags = {}
    fx.g.CurrentRun.Hero.InvulnerableFlags = {}
    fx.g.CurrentRun.Hero.ImmuneToForceFlags = {}
    fx.g.CurrentRun.Hero.UntargetableFlags = {}
    room.Name = args.Name
    room.ExitsUnlocked = false
    game:OnMap(room.Name)
  end

  local simFrame = 0
  local function stepFrames(count)
    for _ = 1, count do
      simFrame = simFrame + 1
      fx.g.update(simFrame / 60, simFrame / 60)
    end
  end
  local function sendEnv(seatId)
    local adj = server:ensureAdjudicate()
    local st = assert(adj:getSeat(seatId))
    return Messages.env(seatId, st.seatGen, adj.roomInst, st.tpEpoch, server.tick, now)
  end
  local function tryWalk(seatId)
    now = now + NetBudget.SIM_DT; server:step()
    local adj = server:ensureAdjudicate()
    local st = assert(adj:getSeat(seatId))
    return adj:handlePose(Messages.ePose(sendEnv(seatId), {
      x = st.pose.x + adj.poseBaseTol + 1, y = st.pose.y, z = 0,
      vx = 0, vy = 0, vz = 0, aimAngle = 0, mode = "walk", ackSnapTick = 0,
    }), server.tick + 1)
  end

  -- 20a. Astra R21 Blocker #1 (r21_full_cancel, r21_use_mixed & external retirement):
  --      Overlapping retail UseLoot (boon) and OpenTalentScreen share LootPickupFunction
  --      cleanly via LootPickupPresentation hook and external-claim retirement.
  do
    -- 20a-i (r21_full_cancel): Boon starts first -> TalentDrop starts -> Boon closes -> LoadMap cancels TalentDrop.
    game:SeatHero(1).SlottedSpell = { Name = "SpellLaser", TraitName = "SpellLaserTrait", Talents = fx.g.CreateTalentTree() }
    fx.g.CurrentRun.NumTalentPoints = 0
    fx.g.thread(function()
      game:InSeatContext(1, fx.g.UseLoot, { Name = "ZeusUpgrade", GodLoot = true, ObjectId = 9201, BlockTextLines = true }, { SkipInteractAnim = true }, game:SeatHero(1))
    end)
    stepFrames(95)
    eq(game:SeatStockBlocks(1) and game:SeatStockBlocks(1).reasons["stock:LootPickupFunction"] or nil, true,
      "20a-i: boon pickup holds LootPickupFunction")
    fx.g.thread(function()
      game:InSeatContext(1, fx.g.OpenTalentScreen, {}, { Name = "MinorTalentDrop", AddTalentPoints = 1, ObjectId = 9202, BlockTextLines = true })
    end)
    stepFrames(62)
    local boonScreen = assert(fx.g.ActiveScreens.UpgradeChoice)
    fx.g.thread(function()
      game:InSeatContext(1, fx.g.CloseUpgradeChoiceScreen, boonScreen, { LootData = {} })
    end)
    stepFrames(35)
    eq(fx.g.ActiveScreens.UpgradeChoice, nil, "20a-i: retail boon screen finished close")
    eq(fx.g.ActiveScreens.TalentScreen, nil, "20a-i: talent still in pickup")
    eq(tryWalk(1).accepted, false, "20a-i: talent pickup retains movement block after boon finished")
    fx.g.thread(fx.g.LoadMap, { Name = "F_Combat02" })
    stepFrames(240)
    eq(room.Name, "F_Combat02", "20a-i: loaded F_Combat02")
    eq(game:SeatStockBlocks(1) and game:SeatStockBlocks(1).reasons["stock:LootPickupFunction"] or nil, nil,
      "20a-i: cancelled talent released LootPickupFunction")
    eq(tryWalk(1).accepted, true, "20a-i: Seat 1 walks freely in F_Combat02")

    -- 20a-ii (r21_use_mixed): TalentDrop starts first -> Boon starts -> TalentDrop claimed over wire -> Boon retains lock until done!
    local savedOpenUpg = fx.g.OpenUpgradeChoiceMenu
    fx.g.OpenUpgradeChoiceMenu = empty
    local boonDone = false
    game:SeatHero(1).SlottedSpell = { Name = "SpellLaser", TraitName = "SpellLaserTrait", Talents = fx.g.CreateTalentTree() }
    fx.g.CurrentRun.NumTalentPoints = 0
    fx.g.thread(function()
      game:InSeatContext(1, fx.g.OpenTalentScreen, {}, { Name = "MinorTalentDrop", AddTalentPoints = 1, ObjectId = 9203, BlockTextLines = true })
    end)
    stepFrames(65)
    fx.g.thread(function()
      game:InSeatContext(1, fx.g.UseLoot, { Name = "ZeusUpgrade", GodLoot = true, ObjectId = 9204, BlockTextLines = true }, { SkipInteractAnim = true }, game:SeatHero(1))
      boonDone = true
    end)
    stepFrames(80)
    local talSc = assert(fx.g.ActiveScreens.TalentScreen)
    now = now + NetBudget.SIM_DT; server:step()
    c1:send(Messages.eTalentInvest(sendEnv(1), { opToken = 20001, col = 1, row = 1 }), { lane = NetBudget.LANE_EVENT }); c1:flush()
    now = now + NetBudget.SIM_DT; server:step()
    eq(talSc._h2tTalentSessionConsumed, true, "20a-ii: talent claimed over wire")
    eq(boonDone, false, "20a-ii: boon pickup still waiting")
    eq(tryWalk(1).accepted, false, "20a-ii: boon pickup retains seat lock after talent finished")
    stepFrames(180)
    fx.g.OpenUpgradeChoiceMenu = savedOpenUpg
    eq(boonDone, true, "20a-ii: boon pickup finished")
    eq(tryWalk(1).accepted, true, "20a-ii: Seat 1 walks freely once boon pickup finishes")

    -- 20a-iii (external retirement): external holder releases while TalentDrop is still running -> LoadMap releases cleanly!
    game:InSeatContext(1, fx.g.AddInputBlock, { Name = "LootPickupFunction" })
    fx.g.AddTimerBlock(fx.g.CurrentRun, "OpenTalentScreen")
    fx.g.thread(function()
      game:InSeatContext(1, fx.g.OpenTalentScreen, {}, { Name = "MinorTalentDrop", AddTalentPoints = 1, ObjectId = 9205, BlockTextLines = true })
    end)
    stepFrames(5)
    game:InSeatContext(1, fx.g.RemoveInputBlock, { Name = "LootPickupFunction" })
    fx.g.RemoveTimerBlock(fx.g.CurrentRun, "OpenTalentScreen")
    eq(tryWalk(1).accepted, false, "20a-iii: TalentDrop retains LootPickupFunction after external release")
    eq(fx.g.HasTimerBlock(fx.g.CurrentRun), true, "20a-iii: TalentDrop retains OpenTalentScreen timer after external release")
    fx.g.thread(fx.g.LoadMap, { Name = "F_Combat03" })
    stepFrames(240)
    eq(fx.g.HasTimerBlock(fx.g.CurrentRun), false, "20a-iii: OpenTalentScreen timer released after LoadMap cancel")
    eq(tryWalk(1).accepted, true, "20a-iii: Seat 1 walks freely after LoadMap cancel")
  end

  -- 20b. Astra R21 Major #2 (r21_points_wire):
  --      Cancelling an unrecorded TalentDrop via LoadMap/KillNonPersistentThreads
  --      (and via direct LoadMapInternal stale abort) rolls back addedExtra NumTalentPoints.
  do
    local hero = game:SeatHero(1)
    hero.SlottedSpell = { Name = "SpellLaser", TraitName = "SpellLaserTrait", Talents = fx.g.CreateTalentTree() }
    fx.g.CurrentRun.NumTalentPoints = 0
    local records = 0
    local origRecord = fx.g.RecordConsumableItem
    fx.g.RecordConsumableItem = function(...)
      records = records + 1
      return origRecord(...)
    end
    fx.g.thread(function()
      game:InSeatContext(1, fx.g.OpenTalentScreen, {}, { Name = "TalentDrop", AddTalentPoints = 3, ObjectId = 9210, BlockTextLines = true })
    end)
    stepFrames(5)
    eq(fx.g.ActiveScreens.TalentScreen, nil, "20b: TalentDrop still in pickup presentation")
    eq(fx.g.CurrentRun.NumTalentPoints, 2, "20b: retail pre-added +2 before pickup presentation")
    fx.g.thread(fx.g.LoadMap, { Name = "F_Combat04" })
    stepFrames(240)
    fx.g.RecordConsumableItem = origRecord
    eq(records, 0, "20b: cancelled before RecordConsumableItem ran")
    eq(fx.g.CurrentRun.NumTalentPoints, 0, "20b: unrecorded addedExtra rolled back to 0 on LoadMap cancel")
    now = now + NetBudget.SIM_DT; server:step()
    c1:send(Messages.eTalentInvest(sendEnv(1), { opToken = 20005, col = 1, row = 1 }), { lane = NetBudget.LANE_EVENT }); c1:flush()
    now = now + NetBudget.SIM_DT; server:step()
    eq(hero.SlottedSpell.Talents[1][1].Invested == true, false, "20b: cancelled pickup cannot fund new-room E_TALENT_INVEST")

    -- Symmetric: direct LoadMapInternal (no KillNonPersistentThreads) -> STALE_ROOM_ABORT rolls back once (idempotently)!
    fx.g.CurrentRun.NumTalentPoints = 1
    fx.g.thread(function()
      game:InSeatContext(1, fx.g.OpenTalentScreen, {}, { Name = "TalentDrop", AddTalentPoints = 3, ObjectId = 9211, BlockTextLines = true })
    end)
    stepFrames(5)
    eq(fx.g.CurrentRun.NumTalentPoints, 3, "20b-stale: pre-added +2 on top of 1 existing point")
    fx.g.LoadMapInternal({ Name = "F_Combat05" })
    stepFrames(240)
    eq(fx.g.CurrentRun.NumTalentPoints, 1, "20b-stale: rolled back exactly +2 (preserved pre-existing 1 point, no double-subtract)")
  end

  -- 20c. Astra R21 Major #3 (r21_nav_r20_protect):
  --      Resumed stale-room AcceptAndCloseSpellScreen aborts BEFORE mutating SetConfigOption,
  --      preserving new-room SpellScreen FreeFormSelectWrapY & ExclusiveInteractGroup.
  do
    local origBoon = fx.g.BoonInteractPresentation
    fx.g.BoonInteractPresentation = empty
    local hero1 = game:SeatHero(1)
    hero1.SlottedSpell = nil
    hero1.Traits = {}
    hero1.TraitDictionary = {}
    fx.g.SessionMapState.SelectedSpells = { "SpellTimeSlow", "SpellLaser", "SpellMeteor" }
    fx.g.thread(function()
      game:InSeatContext(1, fx.g.OpenSpellScreen, {
        Name = "SpellDrop", ObjectId = 9220, StripRequirements = true, BlockTextLines = true,
      }, {}, hero1)
    end)
    local scOld = assert(fx.g.ActiveScreens.SpellScreen)
    stepFrames(240)
    fx.g.NotifyResultsTable.ScreenInputSpellScreen = scOld.Components.PurchaseButton1.Id
    fx.g.notifyExistingWaiters("ScreenInputSpellScreen")
    stepFrames(1)
    eq(scOld._h2tSpellLocalAcceptInFlight, true, "20c: old AcceptAndCloseSpellScreen suspended in SelectSpellPresentation")

    -- Direct room transition WITHOUT KillNonPersistentThreads, then open a fresh SpellScreen.
    fx.g.LoadMapInternal({ Name = "F_Combat06" })
    fx.g.SessionMapState.SelectedSpells = { "SpellLaser", "SpellMeteor", "SpellTimeSlow" }
    fx.g.thread(function()
      game:InSeatContext(1, fx.g.OpenSpellScreen, {
        Name = "SpellDrop", ObjectId = 9221, StripRequirements = true, BlockTextLines = true,
      }, {}, hero1)
    end)
    local fresh = assert(fx.g.ActiveScreens.SpellScreen)
    ok(fresh ~= scOld, "20c: fresh SpellScreen opened in F_Combat06")
    eq(configState.FreeFormSelectWrapY, true, "20c: fresh FreeFormSelectWrapY == true before resume")
    eq(configState.ExclusiveInteractGroup, "Combat_Menu_Overlay", "20c: fresh ExclusiveInteractGroup == Combat_Menu_Overlay before resume")
    stepFrames(240)
    eq(fx.g.ActiveScreens.SpellScreen, fresh, "20c: fresh SpellScreen still registered")
    eq(fresh.KeepOpen, true, "20c: fresh SpellScreen still KeepOpen")
    eq(configState.FreeFormSelectWrapY, true, "20c: stale resume did NOT clobber FreeFormSelectWrapY")
    eq(configState.ExclusiveInteractGroup, "Combat_Menu_Overlay", "20c: stale resume did NOT clobber ExclusiveInteractGroup")
    eq(hero1.InvulnerableFlags.SpellScreen, true, "20c: fresh InvulnerableFlags preserved")
    eq(hero1.UntargetableFlags.SpellScreen, true, "20c: fresh UntargetableFlags preserved")
    eq(hero1.ImmuneToForceFlags.SpellScreen, true, "20c: fresh ImmuneToForceFlags preserved")
    fx.g.BoonInteractPresentation = origBoon
    fx.g.thread(fx.g.LoadMap, { Name = "F_Combat07" })
    stepFrames(240)
    eq(tryWalk(1).accepted, true, "20c: clean recovery in F_Combat07")
  end

  -- 20d. Astra R21 Major #4 (r21_components):
  --      Failed local AcceptAndCloseSpellScreen (and failed TryCloseTalentTree / OpenTalentScreen)
  --      destroys allocated UI components via Destroy so no orphaned UI widgets remain.
  do
    local origBoon = fx.g.BoonInteractPresentation
    fx.g.BoonInteractPresentation = empty
    local hero1 = game:SeatHero(1)
    hero1.SlottedSpell = nil
    hero1.Traits = {}
    hero1.TraitDictionary = {}
    fx.g.SessionMapState.SelectedSpells = { "SpellTimeSlow", "SpellLaser", "SpellMeteor" }
    fx.g.thread(function()
      game:InSeatContext(1, fx.g.OpenSpellScreen, {
        Name = "SpellDrop", ObjectId = 9230, StripRequirements = true, BlockTextLines = true,
      }, {}, hero1)
    end)
    local scErr = assert(fx.g.ActiveScreens.SpellScreen)
    stepFrames(240)
    local backId = scErr.Components.Background.Id
    local btnId = scErr.Components.PurchaseButton1.Id
    destroyedIds[backId] = nil
    destroyedIds[btnId] = nil

    local origAnim = fx.g.SetAnimation
    fx.g.SetAnimation = function(a, ...)
      if type(a) == "table" and a.Name == "SpellScreenOut" then
        error("injected SpellScreenOut failure")
      end
      return origAnim(a, ...)
    end
    fx.g.NotifyResultsTable.ScreenInputSpellScreen = btnId
    fx.g.notifyExistingWaiters("ScreenInputSpellScreen")
    local okStep, errStep = pcall(stepFrames, 240)
    fx.g.SetAnimation = origAnim
    eq(okStep, false, "20d-spell: presentation error propagated")
    ok(tostring(errStep):find("injected SpellScreenOut failure", 1, true) ~= nil, "20d-spell: original error preserved")
    eq(fx.g.ActiveScreens.SpellScreen, nil, "20d-spell: ActiveScreens.SpellScreen detached")
    eq(destroyedIds[backId], true, "20d-spell: failed SpellScreen destroyed Background component")
    eq(destroyedIds[btnId], true, "20d-spell: failed SpellScreen destroyed PurchaseButton1 component")
    eq(tryWalk(1).accepted, true, "20d-spell: Seat 1 walks freely after failed SpellScreen close")

    -- Symmetric: failed TryCloseTalentTree destroys TalentScreen components!
    hero1.SlottedSpell = { Name = "SpellLaser", TraitName = "SpellLaserTrait", Talents = fx.g.CreateTalentTree() }
    fx.g.CurrentRun.NumTalentPoints = 0
    fx.g.thread(function()
      game:InSeatContext(1, fx.g.OpenTalentScreen, {}, {
        Name = "MinorTalentDrop", AddTalentPoints = 1, ObjectId = 9231, BlockTextLines = true,
      })
    end)
    stepFrames(240)
    local talErr = assert(fx.g.ActiveScreens.TalentScreen)
    local talBgId = talErr.Components.BackgroundImage.Id
    local talBtnId = talErr.Components.TalentObject1_1.Id
    destroyedIds[talBgId] = nil
    destroyedIds[talBtnId] = nil
    local origAnim2 = fx.g.SetAnimation
    fx.g.SetAnimation = function(a, ...)
      if type(a) == "table" and a.Name == "TalentScreenOut" then
        error("injected TalentScreenOut failure")
      end
      return origAnim2(a, ...)
    end
    talErr.SelectedTalent = hero1.SlottedSpell.Talents[1][1]
    fx.g.thread(function()
      game:InSeatContext(1, fx.g.TryCloseTalentTree, talErr, talErr.Components.TalentObject1_1)
    end)
    local okTalClose, errTalClose = pcall(stepFrames, 60)
    fx.g.SetAnimation = origAnim2
    eq(okTalClose, false, "20d-talent: TalentScreenOut error propagated")
    ok(tostring(errTalClose):find("injected TalentScreenOut failure", 1, true) ~= nil, "20d-talent: original error preserved")
    eq(fx.g.ActiveScreens.TalentScreen, nil, "20d-talent: ActiveScreens.TalentScreen detached")
    eq(destroyedIds[talBgId], true, "20d-talent: failed TalentScreen destroyed BackgroundImage")
    eq(destroyedIds[talBtnId], true, "20d-talent: failed TalentScreen destroyed TalentObject1_1")
    fx.g.BoonInteractPresentation = origBoon
    fx.g.KillNonPersistentThreads()
    stepFrames(5)
  end
end)

-- ============================================================================
-- Test 21: Astra R22 Closure — Safe UI Component Destruction Order/Guards,
--          Pre-Opener RecordConsumableItem Shop Points Preservation,
--          Run-Scoped NumTalentPoints Rollback, and Unified HandleLootPickup
--          Timer Ref-Counting & Stale-Room Abort
--   21a. Blocker #1 (r22_inspection, r22_cleanup):
--        Persistent ModifyTextBox fault during OpenTalentScreen({ReadOnly=true})
--        or AcceptAndCloseSpellScreen still unregisters/detaches/releases state
--        FIRST and destroys UI components (including per-ID Destroy fallback).
--   21b. Major #2 (r22_paid):
--        Shop-bought TalentDrop via UseConsumableItem records consumable BEFORE
--        OpenTalentScreen, preserving paid NumTalentPoints across LoadMap cancel,
--        while unrecorded direct OpenTalentScreen still rolls back.
--   21c. Major #3 (r22_restore, r22_restore_window):
--        Stale opener cleanup never debits a separately restored CurrentRun.
--   21d. Major #4 (r22_clock, r22_both):
--        Cancelled UseLoot releases HandleLootPickup timer block so retail
--        UpdateTimers advances GameplayTime & BiomeTime; overlapping same-seat
--        boons ref-count HandleLootPickup timer until the last boon finishes.
--   21e. Major #5 (r22_boon_resume, r22_boon_window):
--        Surviving HandleLootPickup across direct LoadMapInternal or started in
--        LoadMap's 0.02s pre-load wait aborts via STALE_ROOM_ABORT before
--        opening UpgradeChoice in the new room and releases all blocks.
-- ============================================================================
runTest("21. Astra R22 Closure: safe UI destroy, paid shop TalentDrop rollback guard, run-scoped rollback, and HandleLootPickup timer/stale-abort lifecycle", function()
  local fx = makeEnv()
  local Session = fx.env.import("protocol/session.lua")
  local Game = fx.env.import("hack/game.lua")
  local Server = fx.env.import("authority/server.lua")
  local SeatContext = fx.env.import("hack/seat_context.lua")
  local Messages = fx.env.import("protocol/messages.lua")
  local NetBudget = fx.env.import("protocol/net_budget.lua")
  local SteamTransport = fx.env.import("net/steam_transport.lua")
  local BinWire = fx.env.import("protocol/bin_wire.lua")

  local function empty() end
  fx.g.SessionMapState.PlayerMoveBlocks = {}
  fx.g.SessionMapState.PlayerControlBlocks = {}
  fx.g.SessionMapState.AllTalentsInvested = false
  fx.g.SessionMapState.WeaponsDisabled = false
  fx.g.SessionMapState.ElapsedTimeMultiplierIgnores = {}
  fx.g.SessionMapState.PresentationQueue = {}
  fx.g.FrameState = {}
  fx.g.ActiveScreenOrder = {}
  fx.g.GamepadCursorRequests = {}
  fx.g.GamepadNavigationDefaults = {
    "FreeFormSelectStepDistance",
    "FreeFormSelectWrapY",
    "ExclusiveInteractGroup",
  }
  fx.g.GameState.ScreensViewed = {}
  fx.g.GameState.ItemInteractions = {}
  fx.g.GameState.Resources = { Money = 500 }
  fx.g.GameState.TotalTime = 0
  fx.g.GameState.GameplayTime = 0
  fx.g.CurrentRun.ScreenViewRecord = {}
  fx.g.CurrentRun.ConsumableRecord = {}
  fx.g.CurrentRun.TotalTime = 0
  fx.g.CurrentRun.GameplayTime = 0
  fx.g.CurrentRun.BiomeTime = 65
  fx.g.CurrentRun.ActiveBiomeTimer = false
  fx.g.IsBiomeTimerPaused = function() return false end
  fx.g.CurrentRun.ActiveBounty = nil
  fx.g.CurrentRun.BlockTimerFlags = {}
  fx.g.CurrentRun.CurrentRoom.ActiveEncounters = {}
  fx.g.CurrentRun.CurrentRoom.ExitsUnlocked = false
  fx.g.CurrentRun.Hero.HeroTraitValuesCache = {}
  fx.g.CurrentRun.Hero.ImmuneToForceFlags = {}
  fx.g.CurrentRun.Hero.InvulnerableFlags = {}
  fx.g.CurrentRun.Hero.UntargetableFlags = {}
  fx.g.UIData = { TalentMenuId = "TalentMenu", SpellMenuId = "SpellMenu", BoonMenuId = "BoonMenu", ZeroMouseFlags = {} }
  fx.g.ConfigOptionCache = { HUDOpacity = 1, ShowUIAnimations = true }
  fx.g.GlobalVoiceLines = {}
  fx.g.WeaponSets = { HeroAllWeapons = {}, HeroPrimaryWeapons = {}, HeroSecondaryWeapons = {} }
  fx.g.WeaponSetLookups = { HeroSecondaryWeaponsLinked = {} }
  fx.g.ScreenAnchors = {}
  fx.g.NotifyResultsTable = {}
  fx.g._events = {}
  fx.g.CombatUI = { AutoHideEnabled = false, HideThreadName = "auto" }
  fx.g.MapState.BlockTimerFlags = {}
  fx.g.MapState.EquippedWeapons = {}
  fx.g.MapState.CombatUIHide = {}
  fx.g.MapState.ObjectiveUIHide = {}
  fx.g.RoomThreadName = "RoomThread"
  fx.g.RoomData = { BaseRoom = {} }
  fx.g.GetComponentByHotkey = function() return nil end
  fx.g.HasExchangeOnLoot = function() return false end
  fx.g.HasHeroTraitValue = function() return false end
  fx.g.SpellData = {
    SpellTimeSlow = { Name = "SpellTimeSlow", TraitName = "SpellTimeSlowTrait", Talents = { Legendary = {} } },
    SpellLaser = { Name = "SpellLaser", TraitName = "SpellLaserTrait", Talents = { Legendary = {} } },
    SpellMeteor = { Name = "SpellMeteor", TraitName = "SpellMeteorTrait", Talents = { Legendary = {} } },
  }
  fx.g.TraitData = {
    SpellTimeSlowTrait = { Name = "SpellTimeSlowTrait", Icon = "IconTimeSlow" },
    SpellLaserTrait = { Name = "SpellLaserTrait", Icon = "IconLaser" },
    SpellMeteorTrait = { Name = "SpellMeteorTrait", Icon = "IconMeteor" },
    TalentNode1 = { Name = "TalentNode1", Icon = "IconNode1" },
    TalentNode2 = { Name = "TalentNode2", Icon = "IconNode2" },
    TalentNode3 = { Name = "TalentNode3", Icon = "IconNode3" },
    ZeusWeaponBoon = { Name = "ZeusWeaponBoon", Slot = "Melee", Icon = "IconZeus" },
  }
  fx.g.LootData = {
    ZeusUpgrade = {
      Name = "ZeusUpgrade", GodLoot = true,
      Traits = { "ZeusWeaponBoon" },
      UpgradeOptions = { { ItemName = "ZeusWeaponBoon", Type = "Trait", Rarity = "Common" } },
    },
  }
  fx.g.SpellTalentData = {
    InitialBonuses = {
      [1] = { Animation = "MoonPhase1", Text = "Bonus1", BonusPoints = 2 },
      [2] = { Animation = "MoonPhase2", Text = "Bonus2", BonusPoints = 1 },
      [3] = { Animation = "MoonPhase3", Text = "Bonus3", BonusPoints = 0 },
    },
    ServeDuoGameRequirements = {},
  }
  fx.g.Color = { Transparent = { 0, 0, 0, 0 } }
  fx.g.ScreenCenterNativeOffsetX = 0
  fx.g.ScreenCenterNativeOffsetY = 0
  fx.g.DefaultControlGroups = { "Move", "Attack1", "Attack2", "Attack3", "Rush", "Use", "Shout" }
  fx.g.AllCombatControls = { "Attack1", "Attack2", "Attack3", "Rush", "Use", "Shout" }
  fx.g.MoveControls = { "Move" }

  local activeInputBlocks = {}
  local configState = {}
  local destroyedIds = {}
  for _, name in ipairs({
    "SetInvulnerable", "SetVulnerable", "Damage", "Shake",
    "UpdateTalentContextualAction", "InvalidTalentActionPresentation", "StopSound",
    "SetThreadWait", "AdjustFullscreenBloom", "AdjustColorGrading", "DrawScreenRelative",
    "ShakeScreen", "GetNarrativeDataValue", "GetRandomEligibleTextLines",
    "GenericScreenCloseFinishedPresentation", "NotifyOnInteractOrControlPressed",
    "UpdateTimerDependentTraits", "RandomSynchronize",
    "DebugPrint", "HideAllUseButtons", "ShowAllUseButtons", "GenericScreenOpenStartPresentation",
    "GenericScreenClosePresentation", "StartHideAfterDelayThread", "CheckQuestStatus",
    "HideTopMenuScreenTooltips", "ModifyTextBox", "ClearUseTarget", "InvalidateCheckpoint",
    "AltAspectRatioFramesShow", "AltAspectRatioFramesHide", "LoadVoiceBanks",
    "SetAlpha", "RemoveScreenEdgeIndicator", "RecordConsumableItem", "SetAnimation",
    "SetThingProperty", "UseableOn", "ToggleControl", "SetPlayerPhasing",
    "SetPlayerUnphasing", "TalentScreenCloseFinishedPresentation",
    "SpellDropInteractPresentationEnd", "UpdateTalentButtonsPresentation", "CreateTextBox",
    "CreateTextBoxWithFormat", "SetInteractProperty", "AttachLua", "TeleportCursor",
    "CreateAnimation", "OpenSpellScreenPresentation", "CloseSpellScreenPresentation",
    "SpellReadyPresentation", "SetTraitTextData", "killTaggedThreads", "CheckObjectiveSet",
    "UseHeroTraitsWithValue", "AngleTowardTarget", "GodLootPickupPresentation",
    "HandleCharonPurchase", "UpdateTraitSummary", "HideTraitUI", "HideMoneyUI", "HideRerollUI",
    "HideResourceUIs", "HideManaMeter", "HideHealthUI", "HideAmmoUI", "HideDaggerUI",
    "HideAxeUI", "HideLobUI", "HideSuitUI", "HideStaffUI", "HideTorchUI",
    "ShowManaMeter", "ShowAmmoUI", "ShowAxeUI", "ShowDaggerUI", "ShowStaffUI", "ShowTorchUI",
    "ShowSuitUI", "ShowLobUI", "ShowHealthUI", "ShowTraitUI",
    "ShowResourceUIs", "ShowObjectivesUI", "HideAfterDelay", "CreateTalentLink",
    "SetUnitProperty", "SetScale", "Flash", "StopAnimation", "HighlightTalentButton",
    "TalentScreenSelectPresentation", "TalentScreenOpenPresentation", "OpenTalentScreenPresentation",
    "SetWeaponProperty", "RemoveFromGroup", "AddToGroup",
    "SetColor", "Move", "Stop", "Halt", "EndAutoLock", "ToggleMove", "UpdateRerollUI",
    "SetPlayerVulnerablePresentation", "DestroyTextBox",
    "draw", "DoRumble", "DestroyOnDelay", "RecordUse", "RefillMana",
    "MarkObjectiveComplete", "SetAdvancedTooltipMixing",
    "ShowGunUI", "HideGunUI", "HideObjectivesUI", "HideRunIntro", "HideCombatUIThread",
    "ToggleCombatControl", "TogglePlayerMove", "CreateScreenFromData",
    "UpdateHeroTraitDictionary", "ShowTraitTrayScreen", "PlayTextLines",
    "PlaySound", "PlayVoiceLines", "CannotUseDoorPresentation",
    "DeferredCombatPresentation", "DeferredUIScripts", "DeferredAudioScripts",
    "UpgradeChoiceScreenOpenStartPresentation", "CreateBoonLootButtons",
    "UpgradeChoiceScreenCloseStartPresentation", "UpgradeChoiceScreenCloseFinishedPresentation",
    "CheckCodexUnlock",
  }) do
    if fx.g[name] == nil then fx.g[name] = empty end
  end
  fx.g.SetConfigOption = function(args)
    if type(args) == "table" and args.Name ~= nil then
      configState[args.Name] = args.Value
    end
  end
  local baseDestroy = fx.g.Destroy
  fx.g.Destroy = function(args, ...)
    if type(args) == "table" then
      if args.Id ~= nil then destroyedIds[args.Id] = true end
      for _, id in pairs(args.Ids or {}) do destroyedIds[id] = true end
    end
    return baseDestroy(args, ...)
  end
  fx.g.SpawnObstacle = function() return 743 end
  fx.g.CreateScreenObstacle = function() return 744 end
  fx.g.AddInputBlock = function(args)
    if type(args) == "table" and args.Name then activeInputBlocks[args.Name] = true end
  end
  fx.g.RemoveInputBlock = function(args)
    if type(args) == "table" and args.Name then activeInputBlocks[args.Name] = nil end
  end
  fx.g.IsInputAllowed = function()
    return next(activeInputBlocks) == nil
  end
  fx.g.GetConfigOptionValue = function() return false end
  fx.g.HeroHasTrait = function() return false end
  fx.g.GetHeroTrait = function() return { Name = "SpellTimeSlowTrait", Icon = "IconTimeSlow" } end
  fx.g.GetProcessedTraitData = function(args) return deepCopy(fx.g.TraitData[args.TraitName] or { Name = args.TraitName }) end
  fx.g.GetTraitTooltip = function(td) return td and td.Name or "Trait" end
  fx.g.GetTraitFrame = function() return "Frame" end
  fx.g.HasActiveQuestForName = function() return false end
  fx.g.HasRoomRequiredObject = function() return false end
  fx.g.HasResources = function(costs)
    if type(costs) ~= "table" then return true end
    for k, amt in pairs(costs) do
      if (fx.g.GameState.Resources[k] or 0) < amt then return false end
    end
    return true
  end
  fx.g.SpendResources = function(costs)
    if type(costs) ~= "table" then return end
    for k, amt in pairs(costs) do
      fx.g.GameState.Resources[k] = (fx.g.GameState.Resources[k] or 0) - amt
    end
  end
  fx.g.GetResourceAmount = function(k) return fx.g.GameState.Resources[k] or 0 end
  fx.g.UnlockRoomExits = function(_, targetRoom)
    if type(targetRoom) == "table" then targetRoom.ExitsUnlocked = true end
  end
  fx.g.TableClear = function(t) if type(t) == "table" then for k in pairs(t) do t[k] = nil end end end
  fx.g.TableLength = function(t)
    local n = 0
    if type(t) == "table" then for _ in pairs(t) do n = n + 1 end end
    return n
  end
  fx.g.ConcatTableValues = function(dst, src)
    if type(dst) ~= "table" or type(src) ~= "table" then return dst end
    for _, v in ipairs(src) do dst[#dst + 1] = v end
    return dst
  end
  fx.g.RemoveFirstIndexValue = function(t)
    if type(t) == "table" and #t > 0 then return table.remove(t, 1) end
    return nil
  end
  fx.g.RemoveValueAndCollapse = function(t, val)
    if type(t) ~= "table" then return false end
    for i = #t, 1, -1 do
      if t[i] == val then table.remove(t, i); return true end
    end
    return false
  end
  fx.g.Contains = function(t, val)
    if type(t) ~= "table" then return false end
    for _, v in pairs(t) do if v == val then return true end end
    return false
  end
  fx.g.GetAllIds = function(comps)
    local ids = {}
    if type(comps) == "table" then
      for _, v in pairs(comps) do
        if type(v) == "table" and type(v.Id) == "number" then ids[#ids + 1] = v.Id end
      end
    end
    return ids
  end
  local nextCompId = 21100
  fx.g.CreateScreenComponent = function(tbl)
    nextCompId = nextCompId + 1
    local c = shallowCopy(tbl or {})
    c.Id = nextCompId
    return c
  end
  fx.g.CreateTalentTree = function()
    return {
      [1] = {
        [1] = { Name = "TalentNode1", Rarity = "Common" },
        [2] = { Name = "TalentNode2", Rarity = "Common" },
      },
      [2] = {
        [1] = { Name = "TalentNode3", Rarity = "Rare", LinkFrom = { 1, 2 } },
      },
    }
  end
  fx.g.CreateTalentTreeIcons = function(sc)
    local tree = fx.g.CurrentRun.Hero.SlottedSpell.Talents
    for colIdx, col in ipairs(tree) do
      for rowIdx, node in pairs(col) do
        local comp = fx.g.CreateScreenComponent({ Name = "ButtonTalent" })
        comp.TalentColumn = colIdx
        comp.TalentRow = rowIdx
        comp.Data = node
        comp.Valid = true
        comp.LinkObjects = {}
        comp.OnPressedFunctionName = "OnTalentPressed"
        sc.Components["TalentObject" .. colIdx .. "_" .. rowIdx] = comp
      end
    end
  end
  fx.g.ScreenData = {
    SpellScreen = {
      Name = "SpellScreen",
      BlockExitsReady = true,
      StartX = 0, StartY = 0, SpacerY = 100,
      Components = {
        Background = { Id = 21751 },
        TitleText = { Id = 21752 },
        FlavorText = { Id = 21753 },
        SelectButton = { Id = 21754 },
      },
      ComponentData = { Background = {} },
    },
    TalentScreen = {
      Name = "TalentScreen",
      BlockExitsReady = true,
      DefaultTalentScale = 1,
      Components = {
        BackgroundImage = { Id = 21761 },
        SpellIcon = { Id = 21762 },
        SpellFrame = { Id = 21763 },
        SpellText = { Id = 21764 },
        SpellDescription = { Id = 21765 },
        TitleText = { Id = 21766 },
        FlavorText = { Id = 21767 },
        CloseButton = { Id = 21768 },
        TalentPointText = { Id = 21769 },
        TalentPin = { Id = 21770 },
        TalentHover = { Id = 21771 },
      },
      ComponentData = { BackgroundImage = {} },
    },
    UpgradeChoice = {
      Name = "UpgradeChoice",
      BlockExitsReady = true,
      Components = { ShopBackgroundGradient = { Id = 21781 }, TitleText = { Id = 21782 } },
      ComponentData = { OlympusBackground = {} },
      GamepadNavigation = {},
      PurchaseButton = { Name = "ButtonSpell" },
      Highlight = {}, Icon = {}, IconOffsetX = 0, IconOffsetY = 0,
      TitleText = {}, DescriptionText = {}, TooltipOffsetX = 0, LineHeight = 20,
      StatLineLeft = {}, StatLineRight = {}, QuestIconOffsetX = 0, QuestIconOffsetY = 0,
      ButtonOffsetX = 0, Frame = {}, BonusIconOffsetX = 0, BonusIconOffsetY = 0,
      SpellDuoIconOffsetX = 0, SpellDuoIconOffsetY = 0,
    },
  }

  local retailEnv = setmetatable({}, {
    __index = function(_, k)
      local v = fx.g[k]
      if v ~= nil then return v end
      return _G[k]
    end,
    __newindex = function(_, k, v)
      fx.g[k] = v
    end,
  })
  for _, entry in ipairs({
    { "HUDLogic.lua", "UnblockCombatUI" },
    { "HUDLogic.lua", "ShowCombatUI" },
    { "HUDLogic.lua", "HideCombatUI" },
    { "UILogic.lua", "AreScreensActive" },
    { "UILogic.lua", "OnScreenOpened" },
    { "UILogic.lua", "IsScreenOpen" },
    { "UILogic.lua", "GetTopScreen" },
    { "UILogic.lua", "GetComponentById" },
    { "UILogic.lua", "OnScreenCloseStarted" },
    { "UILogic.lua", "OnScreenCloseFinished" },
    { "UILogic.lua", "HandleScreenInput" },
    { "UILogic.lua", "CloseScreen" },
    { "UILogic.lua", "EnableGamepadCursor" },
    { "UILogic.lua", "DisableGamepadCursor" },
    { "UILogic.lua", "ZeroMouseTether" },
    { "UILogic.lua", "UnzeroMouseTether" },
    { "UILogic.lua", "SetGamepadNavigation" },
    { "UILogic.lua", "FreezePlayerUnit" },
    { "UILogic.lua", "UnfreezePlayerUnit" },
    { "InteractLogic.lua", "ClearCombatControlBlock" },
    { "InteractLogic.lua", "ToggleCombatControl" },
    { "InteractLogic.lua", "TogglePlayerMove" },
    { "InteractLogic.lua", "AddControlBlock" },
    { "InteractLogic.lua", "RemoveControlBlock" },
    { "InteractLogic.lua", "AddInteractBlock" },
    { "InteractLogic.lua", "RemoveInteractBlock" },
    { "InteractLogic.lua", "GetGenusName" },
    { "InteractLogic.lua", "RecordConsumableItem" },
    { "InteractLogic.lua", "UseConsumableItem" },
    { "InteractLogic.lua", "UseLoot" },
    { "InteractLogic.lua", "HandleLootPickup" },
    { "UpgradeChoiceLogic.lua", "OpenUpgradeChoiceMenu" },
    { "UpgradeChoiceLogic.lua", "CloseUpgradeChoiceScreen" },
    { "ResourceLogic.lua", "HasResourceCost" },
    { "StoreLogic.lua", "RemoveStoreItem" },
    { "RunLogic.lua", "AddTimerBlock" },
    { "RunLogic.lua", "RemoveTimerBlock" },
    { "RunLogic.lua", "HasTimerBlock" },
    { "RunLogic.lua", "UpdateTimers" },
    { "RoomLogic.lua", "CheckRoomExitsReady" },
    { "CombatLogic.lua", "SetPlayerInvulnerable" },
    { "CombatLogic.lua", "SetPlayerVulnerable" },
    { "CombatLogic.lua", "AddPlayerImmuneToForce" },
    { "CombatLogic.lua", "RemovePlayerImmuneToForce" },
    { "SpellLogic.lua", "UpdateTalentPointInvestedCache" },
    { "EventPresentation.lua", "LootPickupPresentation" },
    { "RoomPresentation.lua", "BoonInteractPresentation" },
    { "RoomPresentation.lua", "ConsumableUsedPresentation" },
    { "SpellPresentation.lua", "SelectSpellPresentation" },
    { "SpellScreenLogic.lua", "OpenSpellScreen" },
    { "SpellScreenLogic.lua", "GetEligibleSpells" },
    { "SpellScreenLogic.lua", "CreateSpellButtons" },
    { "SpellScreenLogic.lua", "AcceptAndCloseSpellScreen" },
    { "TalentScreenLogic.lua", "OpenTalentScreen" },
    { "TalentScreenLogic.lua", "UpdateTalentButtons" },
    { "TalentScreenLogic.lua", "UpdateAdditionalTalentPointButton" },
    { "TalentScreenLogic.lua", "RecreateTalentTree" },
    { "TalentScreenLogic.lua", "LeaveTalentTree" },
    { "TalentScreenLogic.lua", "TryCloseTalentTree" },
    { "TalentScreenLogic.lua", "OnTalentPressed" },
  }) do
    loadRetailFunction(entry[1], entry[2], retailEnv)
  end

  local mainFile = assert(io.open(SCRIPTS_DIR .. "/Main.lua", "r"))
  local mainSrc = mainFile:read("*a")
  mainFile:close()
  assert(load(mainSrc:sub(1, assert(mainSrc:find("function draw(", 1, true)) - 1), "retail-main-scheduler", "t", retailEnv))()
  loadRetailFunction("Main.lua", "LoadMap", retailEnv)
  fx.g.thread(function() end)

  local session = Session.new("serve", 4)
  local game = Game.new(session)
  game.map = "F_Combat01"
  game.roomSerial = 1
  game.roomLoad = {
    room = fx.g.CurrentRun.CurrentRoom, name = "F_Combat01", generation = 1,
    mapState = fx.g.SessionMapState, run = fx.g.CurrentRun, encounters = {}, encounterSerial = 0, id = 1,
  }
  game:InstallHooks()
  assert(SeatContext.install(game:SeatContext(), fx.g))

  local now = 10.0
  local clock = function() return now end
  local pipe = makeSteamPipe()
  local server = assert(Server.liveSteam(pipe.serverApi, 0, game, clock))
  local _, c1 = pipe.connectClient("76561198000999221", SteamTransport, clock)
  c1:send(Messages.hello("Alice", nil, 2, nil, BinWire.VERSION)); c1:flush()
  server:step(); c1:drain()
  game:RefreshSeatContext()

  local room = fx.g.CurrentRun.CurrentRoom
  fx.g.LoadMapInternal = function(args)
    fx.g.SessionState.MapLoads = fx.g.SessionState.MapLoads + 1
    fx.g.SessionMapState = deepCopy(fx.g.SessionMapState)
    fx.g.CurrentRun.CurrentRoom = deepCopy(room)
    room = fx.g.CurrentRun.CurrentRoom
    fx.g.ActiveScreens = {}
    fx.g.ActiveScreenOrder = {}
    fx.g.ScreenAnchors = {}
    fx.g.MapState.CombatUIHide = {}
    fx.g.MapState.ObjectiveUIHide = {}
    fx.g.MapState.BlockTimerFlags = {}
    fx.g.CurrentRun.Hero.InvulnerableFlags = {}
    fx.g.CurrentRun.Hero.ImmuneToForceFlags = {}
    fx.g.CurrentRun.Hero.UntargetableFlags = {}
    room.Name = args.Name
    room.ExitsUnlocked = false
    game:OnMap(room.Name)
  end

  local simFrame = 0
  local function stepFrames(count)
    for _ = 1, count do
      simFrame = simFrame + 1
      fx.g.update(simFrame / 60, simFrame / 60)
    end
  end
  local function sendEnv(seatId)
    local adj = server:ensureAdjudicate()
    local st = assert(adj:getSeat(seatId))
    return Messages.env(seatId, st.seatGen, adj.roomInst, st.tpEpoch, server.tick, now)
  end
  local function tryWalk(seatId)
    now = now + NetBudget.SIM_DT; server:step()
    local adj = server:ensureAdjudicate()
    local st = assert(adj:getSeat(seatId))
    return adj:handlePose(Messages.ePose(sendEnv(seatId), {
      x = st.pose.x + adj.poseBaseTol + 1, y = st.pose.y, z = 0,
      vx = 0, vy = 0, vz = 0, aimAngle = 0, mode = "walk", ackSnapTick = 0,
    }), server.tick + 1)
  end

  -- 21a. Blocker #1 (r22_inspection & r22_cleanup):
  --      Persistent ModifyTextBox fault on ReadOnly TalentScreen or AcceptAndCloseSpellScreen
  --      still completes unregister/detach/release AND destroys allocated UI components.
  do
    local h = game:SeatHero(1)
    h.SlottedSpell = { Name = "SpellLaser", TraitName = "SpellLaserTrait", Talents = fx.g.CreateTalentTree() }
    local spellTextId = fx.g.ScreenData.TalentScreen.Components.SpellText.Id
    local bgId = fx.g.ScreenData.TalentScreen.Components.BackgroundImage.Id
    destroyedIds[spellTextId] = nil
    destroyedIds[bgId] = nil
    local origModify = fx.g.ModifyTextBox
    fx.g.ModifyTextBox = function(a, ...)
      local bad = (type(a) == "table" and a.Id == spellTextId)
      if type(a) == "table" and type(a.Ids) == "table" then
        for _, id in pairs(a.Ids) do if id == spellTextId then bad = true end end
      end
      if bad then error("component text update failed") end
      return origModify(a, ...)
    end
    local okOpen, msgOpen = pcall(function()
      game:InSeatContext(1, fx.g.OpenTalentScreen, { ReadOnly = true })
    end)
    fx.g.ModifyTextBox = origModify
    eq(okOpen, false, "21a-inspect: injected ModifyTextBox fault propagated")
    ok(tostring(msgOpen):find("component text update failed", 1, true) ~= nil, "21a-inspect: original error preserved")
    stepFrames(240)
    eq(fx.g.ActiveScreens.TalentScreen, nil, "21a-inspect: failed ReadOnly screen detached")
    eq(h.InvulnerableFlags.TalentScreen, nil, "21a-inspect: TalentScreen invulnerability released")
    eq(fx.g.CheckRoomExitsReady(room), true, "21a-inspect: room exits ready")
    eq(tryWalk(1).accepted, true, "21a-inspect: Seat 1 walks freely")
    eq(destroyedIds[bgId], true, "21a-inspect: BackgroundImage destroyed despite ModifyTextBox fault")
    eq(destroyedIds[spellTextId], true, "21a-inspect: SpellText destroyed despite ModifyTextBox fault")

    -- r22_cleanup + per-ID Destroy fallback: persistent ModifyTextBox fault + batch Destroy fault on SpellScreen close
    local origBoon = fx.g.BoonInteractPresentation
    fx.g.BoonInteractPresentation = empty
    h.SlottedSpell = nil
    h.Traits = {}
    h.TraitDictionary = {}
    fx.g.SessionMapState.SelectedSpells = { "SpellTimeSlow", "SpellLaser", "SpellMeteor" }
    fx.g.thread(function()
      game:InSeatContext(1, fx.g.OpenSpellScreen, {
        Name = "SpellDrop", ObjectId = 9310, StripRequirements = true, BlockTextLines = true,
      }, {}, h)
    end)
    local scErr = assert(fx.g.ActiveScreens.SpellScreen)
    stepFrames(240)
    local backId = scErr.Components.Background.Id
    local btnId = scErr.Components.PurchaseButton1.Id
    destroyedIds[backId] = nil
    destroyedIds[btnId] = nil
    local origDestroy = fx.g.Destroy
    fx.g.ModifyTextBox = function(a, ...)
      if type(a) == "table" and a.Ids and a.BlockTooltip then
        for _, id in pairs(a.Ids) do
          if id == btnId then error("injected component update failure") end
        end
      end
      return origModify(a, ...)
    end
    fx.g.Destroy = function(a, ...)
      if type(a) == "table" and type(a.Ids) == "table" then
        error("injected batch destroy failure")
      end
      return origDestroy(a, ...)
    end
    fx.g.NotifyResultsTable.ScreenInputSpellScreen = btnId
    fx.g.notifyExistingWaiters("ScreenInputSpellScreen")
    local okClose, msgClose = pcall(stepFrames, 240)
    fx.g.ModifyTextBox = origModify
    fx.g.Destroy = origDestroy
    fx.g.BoonInteractPresentation = origBoon
    eq(okClose, false, "21a-cleanup: injected ModifyTextBox close fault propagated")
    ok(tostring(msgClose):find("injected component update failure", 1, true) ~= nil, "21a-cleanup: error preserved")
    stepFrames(60)
    eq(fx.g.ActiveScreens.SpellScreen, nil, "21a-cleanup: SpellScreen detached")
    eq(destroyedIds[backId], true, "21a-cleanup: Background destroyed via per-ID Destroy fallback")
    eq(destroyedIds[btnId], true, "21a-cleanup: PurchaseButton1 destroyed via per-ID Destroy fallback")
    local blocks = game:SeatStockBlocks(1)
    eq(blocks and blocks.reasons["stock:AcceptAndCloseSpellScreen"] or nil, nil, "21a-cleanup: accept block released")
    eq(tryWalk(1).accepted, true, "21a-cleanup: Seat 1 walks freely")
  end

  -- 21b. Major #2 (r22_paid):
  --      Shop-bought TalentDrop via UseConsumableItem records consumable BEFORE OpenTalentScreen;
  --      LoadMap cancel preserves paid NumTalentPoints, while direct unrecorded OpenTalentScreen rolls back.
  do
    local h = game:SeatHero(1)
    h.SlottedSpell = { Name = "SpellLaser", TraitName = "SpellLaserTrait", Talents = fx.g.CreateTalentTree() }
    fx.g.CurrentRun.NumTalentPoints = 0
    fx.g.CurrentRun.ConsumableRecord = {}
    local item = {
      Name = "TalentDrop", ObjectId = 9381, GenusName = "SpellDrop", AddTalentPoints = 3,
      ResourceCosts = { Money = 60 }, UseFunctionName = "OpenTalentScreen", UseFunctionArgs = {},
      OnUsedFunctionName = "UseConsumableItem", BlockTextLines = true,
    }
    fx.g.GameState.Resources.Money = 120
    fx.g.MapState.ActiveObstacles[item.ObjectId] = item
    fx.g.thread(function() game:UseCommand({ "use", "1", tostring(item.ObjectId) }) end)
    stepFrames(5)
    eq(fx.g.CurrentRun.ConsumableRecord.TalentDrop, 1, "21b: shop purchase recorded before OpenTalentScreen")
    eq(fx.g.GameState.Resources.Money, 60, "21b: shop purchase charged 60 gold")
    eq(fx.g.CurrentRun.NumTalentPoints, 2, "21b: shop purchase credited +2 extra points")
    fx.g.thread(fx.g.LoadMap, { Name = "F_Combat02" })
    stepFrames(240)
    eq(fx.g.CurrentRun.ConsumableRecord.TalentDrop, 1, "21b: purchase record preserved after LoadMap")
    eq(fx.g.GameState.Resources.Money, 60, "21b: spent gold unchanged after LoadMap")
    eq(fx.g.CurrentRun.NumTalentPoints, 2, "21b: paid points preserved across LoadMap cancel")

    -- Control: unrecorded direct OpenTalentScreen still rolls back its +2 on LoadMap cancel!
    fx.g.thread(function()
      game:InSeatContext(1, fx.g.OpenTalentScreen, {}, {
        Name = "TalentDrop", ObjectId = 9382, AddTalentPoints = 3, BlockTextLines = true,
      })
    end)
    stepFrames(5)
    eq(fx.g.CurrentRun.NumTalentPoints, 4, "21b-ctrl: unrecorded pickup provisionally credited +2 (2 -> 4)")
    fx.g.thread(fx.g.LoadMap, { Name = "F_Combat03" })
    stepFrames(240)
    eq(fx.g.CurrentRun.NumTalentPoints, 2, "21b-ctrl: unrecorded pickup rolled back +2 (4 -> 2), keeping paid 2")
  end

  -- 21c. Major #3 (r22_restore & r22_restore_window):
  --      Stale opener cleanup never debits a separately restored CurrentRun.
  do
    local h = game:SeatHero(1)
    h.SlottedSpell = { Name = "SpellLaser", TraitName = "SpellLaserTrait", Talents = fx.g.CreateTalentTree() }
    fx.g.CurrentRun.NumTalentPoints = 0
    local savedRun = deepCopy(fx.g.CurrentRun)
    savedRun.NumTalentPoints = 5
    local savedWorld = deepCopy(fx.g.GameState)
    fx.g.thread(function()
      game:InSeatContext(1, fx.g.OpenTalentScreen, {}, {
        Name = "TalentDrop", AddTalentPoints = 3, ObjectId = 9301, BlockTextLines = true,
      })
    end)
    stepFrames(5)
    eq(fx.g.CurrentRun.NumTalentPoints, 2, "21c: old run got provisional +2")
    game.h2tPendingRestore = { gameState = savedWorld, run = savedRun, map = "F_Combat04" }
    assert(game:H2TSaveApplyPending())
    fx.g.LoadMapInternal({ Name = "F_Combat04" })
    eq(fx.g.CurrentRun, savedRun, "21c: saved run is active")
    fx.g.CheckRoomExitsReady(room)
    stepFrames(240)
    eq(savedRun.NumTalentPoints, 5, "21c: restored run keeps all 5 points untouched by stale old-run cleanup")

    -- Window variant: purchase started during LoadMap 0.02s wait before H2TSaveRandomInit swaps CurrentRun!
    local savedRun2 = deepCopy(fx.g.CurrentRun)
    savedRun2.NumTalentPoints = 7
    fx.g.CurrentRun.NumTalentPoints = 0
    local itemW = {
      Name = "TalentDrop", ObjectId = 9383, GenusName = "SpellDrop", AddTalentPoints = 3,
      ResourceCosts = { Money = 60 }, UseFunctionName = "OpenTalentScreen", UseFunctionArgs = {},
      OnUsedFunctionName = "UseConsumableItem", BlockTextLines = true,
    }
    fx.g.GameState.Resources.Money = 120
    fx.g.MapState.ActiveObstacles[itemW.ObjectId] = itemW
    game.h2tPendingRestore = { map = "F_Combat05", gameState = deepCopy(fx.g.GameState), run = savedRun2 }
    local origInternal = fx.g.LoadMapInternal
    fx.g.LoadMapInternal = function(a)
      game:H2TSaveRandomInit(empty)
      return origInternal(a)
    end
    fx.g.thread(fx.g.LoadMap, { Name = "F_Combat05" })
    fx.g.thread(function() game:UseCommand({ "use", "1", tostring(itemW.ObjectId) }) end)
    stepFrames(240)
    fx.g.LoadMapInternal = origInternal
    eq(fx.g.CurrentRun, savedRun2, "21c-window: restored run active")
    fx.g.CheckRoomExitsReady(room)
    eq(savedRun2.NumTalentPoints, 7, "21c-window: restored run keeps all 7 points")
    game:RefreshSeatContext()
  end

  -- 21d. Major #4 (r22_clock & r22_both):
  --      Cancelled UseLoot releases HandleLootPickup timer block; overlapping same-seat
  --      boons ref-count HandleLootPickup timer until the last boon finishes presentation.
  do
    local function startBoon(id)
      fx.g.thread(function()
        game:InSeatContext(1, fx.g.UseLoot,
          { Name = "ZeusUpgrade", GodLoot = true, ObjectId = id, BlockTextLines = true },
          { SkipInteractAnim = true }, game:SeatHero(1))
      end)
    end

    -- r22_clock: cancelled UseLoot via LoadMap must NOT freeze GameplayTime/BiomeTime in next room
    startBoon(9400)
    stepFrames(5)
    eq(fx.g.HasTimerBlock(fx.g.CurrentRun), true, "21d-clock: HandleLootPickup timer active during pickup")
    eq(game:SeatStockBlocks(1).reasons["stock:LootPickupFunction"], true, "21d-clock: LootPickupFunction active")
    fx.g.thread(fx.g.LoadMap, { Name = "F_Combat06" })
    stepFrames(240)
    eq(fx.g.HasTimerBlock(fx.g.CurrentRun), false, "21d-clock: cancelled UseLoot released HandleLootPickup timer")
    eq(fx.g.CurrentRun.BlockTimerFlags.HandleLootPickup, nil, "21d-clock: BlockTimerFlags.HandleLootPickup cleared")
    fx.g.CurrentRun.TotalTime = 10; fx.g.GameState.TotalTime = 10
    fx.g.CurrentRun.GameplayTime = 20; fx.g.GameState.GameplayTime = 20
    fx.g.CurrentRun.ActiveBiomeTimer = true; fx.g.CurrentRun.BiomeTime = 65
    fx.g.IsBiomeTimerPaused = function() return false end
    fx.g.UpdateTimers(1)
    eq(fx.g.CurrentRun.TotalTime, 11, "21d-clock: TotalTime advanced 10 -> 11")
    eq(fx.g.CurrentRun.GameplayTime, 21, "21d-clock: GameplayTime advanced 20 -> 21")
    eq(fx.g.CurrentRun.BiomeTime, 64, "21d-clock: BiomeTime ticked 65 -> 64")

    -- r22_both: two overlapping same-seat boons ref-count HandleLootPickup timer cleanly
    startBoon(9401)
    stepFrames(95)
    eq(fx.g.ActiveScreens.UpgradeChoice, nil, "21d-both: boon 1 still in presentation")
    startBoon(9402)
    stepFrames(62)
    local upper = assert(fx.g.ActiveScreens.UpgradeChoice)
    eq(upper.Source.ObjectId, 9401, "21d-both: boon 1 UpgradeChoice opened")
    fx.g.thread(function()
      game:InSeatContext(1, fx.g.CloseUpgradeChoiceScreen, upper, { LootData = {} })
    end)
    stepFrames(35)
    eq(fx.g.ActiveScreens.UpgradeChoice, nil, "21d-both: boon 1 UpgradeChoice closed")
    eq(game:SeatStockBlocks(1).reasons["stock:LootPickupFunction"], true, "21d-both: boon 2 still holds LootPickupFunction")
    eq(fx.g.HasTimerBlock(fx.g.CurrentRun), true, "21d-both: boon 2 still holds HandleLootPickup timer")
    stepFrames(60)
    local second = assert(fx.g.ActiveScreens.UpgradeChoice)
    eq(second.Source.ObjectId, 9402, "21d-both: boon 2 UpgradeChoice opened")
    eq(fx.g.CurrentRun.BlockTimerFlags.HandleLootPickup, nil,
      "21d-both: HandleLootPickup timer released after last boon finished presentation")
    fx.g.thread(function()
      game:InSeatContext(1, fx.g.CloseUpgradeChoiceScreen, second, { LootData = {} })
    end)
    stepFrames(60)
    eq(fx.g.ActiveScreens.UpgradeChoice, nil, "21d-both: boon 2 UpgradeChoice closed cleanly")
    eq(fx.g.HasTimerBlock(fx.g.CurrentRun), false, "21d-both: HasTimerBlock false after both boons complete")
    eq(tryWalk(1).accepted, true, "21d-both: Seat 1 walks freely after both boons complete")

    -- External HandleLootPickup timer ownership retirement: external caller acquires before boon,
    -- releases while boon is still in presentation, and boon cancellation releases cleanly.
    fx.g.AddTimerBlock(fx.g.CurrentRun, "HandleLootPickup")
    startBoon(9403)
    stepFrames(5)
    fx.g.RemoveTimerBlock(fx.g.CurrentRun, "HandleLootPickup")
    eq(fx.g.CurrentRun.BlockTimerFlags.HandleLootPickup, true,
      "21d-ext: external release while boon live retains HandleLootPickup timer")
    fx.g.thread(fx.g.LoadMap, { Name = "F_Combat06b" })
    stepFrames(240)
    eq(fx.g.CurrentRun.BlockTimerFlags.HandleLootPickup, nil,
      "21d-ext: cancelling boon after external release retires HandleLootPickup timer")
    eq(fx.g.HasTimerBlock(fx.g.CurrentRun), false, "21d-ext: HasTimerBlock false in new room")
  end

  -- 21e. Major #5 (r22_boon_resume & r22_boon_window):
  --      Surviving UseLoot/HandleLootPickup coroutine across direct LoadMapInternal OR
  --      started during LoadMap's 0.02s pre-load wait aborts before opening UpgradeChoice.
  do
    local function startBoon(id)
      fx.g.thread(function()
        game:InSeatContext(1, fx.g.UseLoot,
          { Name = "ZeusUpgrade", GodLoot = true, ObjectId = id, BlockTextLines = true },
          { SkipInteractAnim = true }, game:SeatHero(1))
      end)
    end

    -- Direct room transition (no KillNonPersistentThreads, with CheckRoomExitsReady)
    startBoon(9405)
    stepFrames(5)
    fx.g.LoadMapInternal({ Name = "F_Combat07" })
    fx.g.CheckRoomExitsReady(room)
    eq(fx.g.ActiveScreens.UpgradeChoice, nil, "21e-resume: no menu immediately after room load")
    stepFrames(240)
    eq(fx.g.ActiveScreens.UpgradeChoice, nil, "21e-resume: old room boon did NOT open UpgradeChoice in F_Combat07")
    eq(fx.g.HasTimerBlock(fx.g.CurrentRun), false, "21e-resume: HandleLootPickup timer released")
    eq(fx.g.CheckRoomExitsReady(room), true, "21e-resume: F_Combat07 exits ready")
    eq(tryWalk(1).accepted, true, "21e-resume: Seat 1 walks freely in F_Combat07")

    -- Direct room transition WITHOUT calling CheckRoomExitsReady before coroutine wakes up
    startBoon(9406)
    stepFrames(5)
    fx.g.LoadMapInternal({ Name = "F_Combat08" })
    stepFrames(240)
    eq(fx.g.ActiveScreens.UpgradeChoice, nil, "21e-resume-noprune: old boon aborted cleanly even without pre-prune")
    eq(fx.g.HasTimerBlock(fx.g.CurrentRun), false, "21e-resume-noprune: HandleLootPickup timer released on self-abort")
    eq(game:SeatStockBlocks(1) and game:SeatStockBlocks(1).reasons["stock:LootPickupFunction"] or nil, nil,
      "21e-resume-noprune: LootPickupFunction released on self-abort")
    eq(tryWalk(1).accepted, true, "21e-resume-noprune: Seat 1 walks freely in F_Combat08")

    -- LoadMap 0.02s pre-load wait window (started AFTER KillNonPersistentThreads, BEFORE LoadMapInternal)
    fx.g.thread(fx.g.LoadMap, { Name = "F_Combat09" })
    eq(room.Name, "F_Combat08", "21e-window: loader still in pre-load wait")
    startBoon(9407)
    eq(game:SeatStockBlocks(1).reasons["stock:LootPickupFunction"], true, "21e-window: boon started during pre-load wait")
    stepFrames(6)
    eq(room.Name, "F_Combat09", "21e-window: F_Combat09 loaded")
    fx.g.CheckRoomExitsReady(room)
    eq(fx.g.ActiveScreens.UpgradeChoice, nil, "21e-window: no menu on entry")
    stepFrames(240)
    eq(fx.g.ActiveScreens.UpgradeChoice, nil, "21e-window: pre-load-window boon did NOT open UpgradeChoice in F_Combat09")
    eq(fx.g.HasTimerBlock(fx.g.CurrentRun), false, "21e-window: HandleLootPickup timer released")
    eq(fx.g.CheckRoomExitsReady(room), true, "21e-window: F_Combat09 exits ready")
    eq(tryWalk(1).accepted, true, "21e-window: Seat 1 walks freely in F_Combat09")
  end
end)

-- ============================================================================
-- Test 22: Astra R23 Closure — Outermost UseLoot Lifecycle, Nested
--          STALE_ROOM_ABORT Propagation, InteractAnim Cleanup, Same-Room Paid
--          TalentDrop Rollback Guard & Boon Error Hero Protection Unwind
--   22a. Blocker #1 (r23_pre_cancel, r23_open_cancel):
--        LoadMap during PlayInteractAnimation (frame 1 pre-spawn & frame 6
--        mid-RemoveInteractAnimationInputBlock) releases stock:UseLoot,
--        stock:MelinoeInteractEquip, MelinoeInteractEquip timer, and UseLoot
--        hero protections so Seat 1 walks freely in F_Combat02.
--   22b. Major #2 (r23_pre):
--        Surviving UseLoot coroutine across direct LoadMapInternal during
--        PlayInteractAnimation aborts via STALE_ROOM_ABORT before HandleLootPickup
--        and never opens old object 9305's UpgradeChoice in F_Combat02.
--   22c. Major #3 (r23_new_boon & overlapping same-seat UseLoot):
--        Nested STALE_ROOM_ABORT propagates out of SeatUseHandleLootPickup into
--        SeatUseUseLoot, bypassing stale retail UseLoot cleanup and preserving
--        all 4 hero protections on new-room boon 9333; same-room overlapping
--        UseLoot calls also retain protections until the last boon finishes.
--   22d. Major #4 (r23_paid_fault, r23_paid_control):
--        Same-room presentation error inside OpenTalentScreen never strips
--        already-recorded shop-bought TalentDrop points (consumableRecorded),
--        while unrecorded direct OpenTalentScreen still rolls back on error.
--   22e. Major #5 (r23_boon_error):
--        Same-room presentation error inside UseLoot/HandleLootPickup unwinds
--        all 4 hero protection flags (UseLoot untargetable/force-immune/invuln
--        + HandleLootPickup invuln), timer blocks, and input blocks cleanly.
-- ============================================================================
runTest("22. Astra R23 Closure: UseLoot outer lifecycle, nested STALE_ROOM_ABORT, MelinoeInteractEquip unwind, paid TalentDrop fault guard & boon error protection cleanup", function()
  local fx = makeEnv()
  local Session = fx.env.import("protocol/session.lua")
  local Game = fx.env.import("hack/game.lua")
  local Server = fx.env.import("authority/server.lua")
  local SeatContext = fx.env.import("hack/seat_context.lua")
  local Messages = fx.env.import("protocol/messages.lua")
  local NetBudget = fx.env.import("protocol/net_budget.lua")
  local SteamTransport = fx.env.import("net/steam_transport.lua")
  local BinWire = fx.env.import("protocol/bin_wire.lua")

  local function empty() end
  fx.g.SessionMapState.PlayerMoveBlocks = {}
  fx.g.SessionMapState.PlayerControlBlocks = {}
  fx.g.SessionMapState.AllTalentsInvested = false
  fx.g.SessionMapState.WeaponsDisabled = false
  fx.g.SessionMapState.ElapsedTimeMultiplierIgnores = {}
  fx.g.SessionMapState.PresentationQueue = {}
  fx.g.FrameState = {}
  fx.g.ActiveScreenOrder = {}
  fx.g.GamepadCursorRequests = {}
  fx.g.GamepadNavigationDefaults = {
    "FreeFormSelectStepDistance",
    "FreeFormSelectWrapY",
    "ExclusiveInteractGroup",
  }
  fx.g.GameState.ScreensViewed = {}
  fx.g.GameState.ItemInteractions = {}
  fx.g.GameState.Resources = { Money = 500 }
  fx.g.GameState.TotalTime = 0
  fx.g.GameState.GameplayTime = 0
  fx.g.CurrentRun.ScreenViewRecord = {}
  fx.g.CurrentRun.ConsumableRecord = {}
  fx.g.CurrentRun.TotalTime = 0
  fx.g.CurrentRun.GameplayTime = 0
  fx.g.CurrentRun.BiomeTime = 65
  fx.g.CurrentRun.ActiveBiomeTimer = false
  fx.g.IsBiomeTimerPaused = function() return false end
  fx.g.CurrentRun.ActiveBounty = nil
  fx.g.CurrentRun.BlockTimerFlags = {}
  fx.g.CurrentRun.CurrentRoom.ActiveEncounters = {}
  fx.g.CurrentRun.CurrentRoom.ExitsUnlocked = false
  fx.g.CurrentRun.Hero.HeroTraitValuesCache = {}
  fx.g.CurrentRun.Hero.ImmuneToForceFlags = {}
  fx.g.CurrentRun.Hero.InvulnerableFlags = {}
  fx.g.CurrentRun.Hero.UntargetableFlags = {}
  fx.g.CurrentRun.Hero.Weapons = {}
  fx.g.UIData = { TalentMenuId = "TalentMenu", SpellMenuId = "SpellMenu", BoonMenuId = "BoonMenu", ZeroMouseFlags = {} }
  fx.g.ConfigOptionCache = { HUDOpacity = 1, ShowUIAnimations = true }
  fx.g.GlobalVoiceLines = {}
  fx.g.WeaponSets = { HeroAllWeapons = {}, HeroPrimaryWeapons = {}, HeroSecondaryWeapons = {} }
  fx.g.WeaponSetLookups = { HeroSecondaryWeaponsLinked = {} }
  fx.g.ScreenAnchors = {}
  fx.g.NotifyResultsTable = {}
  fx.g._events = {}
  fx.g.CombatUI = { AutoHideEnabled = false, HideThreadName = "auto" }
  fx.g.MapState.BlockTimerFlags = {}
  fx.g.MapState.EquippedWeapons = {}
  fx.g.MapState.CombatUIHide = {}
  fx.g.MapState.ObjectiveUIHide = {}
  fx.g.RoomThreadName = "RoomThread"
  fx.g.RoomData = { BaseRoom = {} }
  fx.g.GetComponentByHotkey = function() return nil end
  fx.g.HasExchangeOnLoot = function() return false end
  fx.g.HasHeroTraitValue = function() return false end
  fx.g.GetEquippedWeaponValue = function() return nil end
  fx.g.SpellData = {
    SpellTimeSlow = { Name = "SpellTimeSlow", TraitName = "SpellTimeSlowTrait", Talents = { Legendary = {} } },
    SpellLaser = { Name = "SpellLaser", TraitName = "SpellLaserTrait", Talents = { Legendary = {} } },
    SpellMeteor = { Name = "SpellMeteor", TraitName = "SpellMeteorTrait", Talents = { Legendary = {} } },
  }
  fx.g.TraitData = {
    SpellTimeSlowTrait = { Name = "SpellTimeSlowTrait", Icon = "IconTimeSlow" },
    SpellLaserTrait = { Name = "SpellLaserTrait", Icon = "IconLaser" },
    SpellMeteorTrait = { Name = "SpellMeteorTrait", Icon = "IconMeteor" },
    TalentNode1 = { Name = "TalentNode1", Icon = "IconNode1" },
    TalentNode2 = { Name = "TalentNode2", Icon = "IconNode2" },
    TalentNode3 = { Name = "TalentNode3", Icon = "IconNode3" },
    ZeusWeaponBoon = { Name = "ZeusWeaponBoon", Slot = "Melee", Icon = "IconZeus" },
  }
  fx.g.LootData = {
    ZeusUpgrade = {
      Name = "ZeusUpgrade", GodLoot = true,
      Traits = { "ZeusWeaponBoon" },
      UpgradeOptions = { { ItemName = "ZeusWeaponBoon", Type = "Trait", Rarity = "Common" } },
    },
  }
  fx.g.SpellTalentData = {
    InitialBonuses = {
      [1] = { Animation = "MoonPhase1", Text = "Bonus1", BonusPoints = 2 },
      [2] = { Animation = "MoonPhase2", Text = "Bonus2", BonusPoints = 1 },
      [3] = { Animation = "MoonPhase3", Text = "Bonus3", BonusPoints = 0 },
    },
    ServeDuoGameRequirements = {},
  }
  fx.g.Color = { Transparent = { 0, 0, 0, 0 } }
  fx.g.ScreenCenterNativeOffsetX = 0
  fx.g.ScreenCenterNativeOffsetY = 0
  fx.g.DefaultControlGroups = { "Move", "Attack1", "Attack2", "Attack3", "Rush", "Use", "Shout" }
  fx.g.AllCombatControls = { "Attack1", "Attack2", "Attack3", "Rush", "Use", "Shout" }
  fx.g.MoveControls = { "Move" }

  local activeInputBlocks = {}
  local configState = {}
  for _, name in ipairs({
    "SetInvulnerable", "SetVulnerable", "Damage", "Shake",
    "UpdateTalentContextualAction", "InvalidTalentActionPresentation", "StopSound",
    "SetThreadWait", "AdjustFullscreenBloom", "AdjustColorGrading", "DrawScreenRelative",
    "ShakeScreen", "GetNarrativeDataValue", "GetRandomEligibleTextLines",
    "GenericScreenCloseFinishedPresentation", "NotifyOnInteractOrControlPressed",
    "UpdateTimerDependentTraits", "RandomSynchronize",
    "DebugPrint", "HideAllUseButtons", "ShowAllUseButtons", "GenericScreenOpenStartPresentation",
    "GenericScreenClosePresentation", "StartHideAfterDelayThread", "CheckQuestStatus",
    "HideTopMenuScreenTooltips", "ModifyTextBox", "ClearUseTarget", "InvalidateCheckpoint",
    "AltAspectRatioFramesShow", "AltAspectRatioFramesHide", "LoadVoiceBanks",
    "SetAlpha", "RemoveScreenEdgeIndicator", "RecordConsumableItem", "SetAnimation",
    "SetThingProperty", "UseableOn", "ToggleControl", "SetPlayerPhasing",
    "SetPlayerUnphasing", "TalentScreenCloseFinishedPresentation",
    "SpellDropInteractPresentationEnd", "UpdateTalentButtonsPresentation", "CreateTextBox",
    "CreateTextBoxWithFormat", "SetInteractProperty", "AttachLua", "TeleportCursor",
    "CreateAnimation", "OpenSpellScreenPresentation", "CloseSpellScreenPresentation",
    "SpellReadyPresentation", "SetTraitTextData", "killTaggedThreads", "CheckObjectiveSet",
    "UseHeroTraitsWithValue", "AngleTowardTarget", "GodLootPickupPresentation",
    "HandleCharonPurchase", "UpdateTraitSummary", "HideTraitUI", "HideMoneyUI", "HideRerollUI",
    "HideResourceUIs", "HideManaMeter", "HideHealthUI", "HideAmmoUI", "HideDaggerUI",
    "HideAxeUI", "HideLobUI", "HideSuitUI", "HideStaffUI", "HideTorchUI",
    "ShowManaMeter", "ShowAmmoUI", "ShowAxeUI", "ShowDaggerUI", "ShowStaffUI", "ShowTorchUI",
    "ShowSuitUI", "ShowLobUI", "ShowHealthUI", "ShowTraitUI",
    "ShowResourceUIs", "ShowObjectivesUI", "HideAfterDelay", "CreateTalentLink",
    "SetUnitProperty", "SetScale", "Flash", "StopAnimation", "HighlightTalentButton",
    "TalentScreenSelectPresentation", "TalentScreenOpenPresentation", "OpenTalentScreenPresentation",
    "SetWeaponProperty", "RemoveFromGroup", "AddToGroup",
    "SetColor", "Move", "Stop", "Halt", "EndAutoLock", "ToggleMove", "UpdateRerollUI",
    "SetPlayerVulnerablePresentation", "DestroyTextBox",
    "draw", "DoRumble", "DestroyOnDelay", "RecordUse", "RefillMana",
    "MarkObjectiveComplete", "SetAdvancedTooltipMixing",
    "ShowGunUI", "HideGunUI", "HideObjectivesUI", "HideRunIntro", "HideCombatUIThread",
    "ToggleCombatControl", "TogglePlayerMove", "CreateScreenFromData",
    "UpdateHeroTraitDictionary", "ShowTraitTrayScreen", "PlayTextLines",
    "PlaySound", "PlayVoiceLines", "CannotUseDoorPresentation",
    "DeferredCombatPresentation", "DeferredUIScripts", "DeferredAudioScripts",
    "UpgradeChoiceScreenOpenStartPresentation", "CreateBoonLootButtons",
    "UpgradeChoiceScreenCloseStartPresentation", "UpgradeChoiceScreenCloseFinishedPresentation",
    "CheckCodexUnlock",
  }) do
    if fx.g[name] == nil then fx.g[name] = empty end
  end
  fx.g.SetConfigOption = function(args)
    if type(args) == "table" and args.Name ~= nil then
      configState[args.Name] = args.Value
    end
  end
  fx.g.SpawnObstacle = function() return 743 end
  fx.g.CreateScreenObstacle = function() return 744 end
  fx.g.AddInputBlock = function(args)
    if type(args) == "table" and args.Name then activeInputBlocks[args.Name] = true end
  end
  fx.g.RemoveInputBlock = function(args)
    if type(args) == "table" and args.Name then activeInputBlocks[args.Name] = nil end
  end
  fx.g.IsInputAllowed = function() return next(activeInputBlocks) == nil end
  fx.g.GetConfigOptionValue = function() return false end
  fx.g.HeroHasTrait = function() return false end
  fx.g.GetHeroTrait = function() return { Name = "SpellTimeSlowTrait", Icon = "IconTimeSlow" } end
  fx.g.GetProcessedTraitData = function(args) return deepCopy(fx.g.TraitData[args.TraitName] or { Name = args.TraitName }) end
  fx.g.GetTraitTooltip = function(td) return td and td.Name or "Trait" end
  fx.g.GetTraitFrame = function() return "Frame" end
  fx.g.HasActiveQuestForName = function() return false end
  fx.g.HasRoomRequiredObject = function() return false end
  fx.g.HasResources = function(costs)
    if type(costs) ~= "table" then return true end
    for k, amt in pairs(costs) do
      if (fx.g.GameState.Resources[k] or 0) < amt then return false end
    end
    return true
  end
  fx.g.SpendResources = function(costs)
    if type(costs) ~= "table" then return end
    for k, amt in pairs(costs) do
      fx.g.GameState.Resources[k] = (fx.g.GameState.Resources[k] or 0) - amt
    end
  end
  fx.g.GetResourceAmount = function(k) return fx.g.GameState.Resources[k] or 0 end
  fx.g.UnlockRoomExits = function(_, targetRoom)
    if type(targetRoom) == "table" then targetRoom.ExitsUnlocked = true end
  end
  fx.g.TableClear = function(t) if type(t) == "table" then for k in pairs(t) do t[k] = nil end end end
  fx.g.TableLength = function(t)
    local n = 0
    if type(t) == "table" then for _ in pairs(t) do n = n + 1 end end
    return n
  end
  fx.g.ConcatTableValues = function(dst, src)
    if type(dst) ~= "table" or type(src) ~= "table" then return dst end
    for _, v in ipairs(src) do dst[#dst + 1] = v end
    return dst
  end
  fx.g.RemoveFirstIndexValue = function(t)
    if type(t) == "table" and #t > 0 then return table.remove(t, 1) end
    return nil
  end
  fx.g.RemoveValueAndCollapse = function(t, val)
    if type(t) ~= "table" then return false end
    for i = #t, 1, -1 do
      if t[i] == val then table.remove(t, i); return true end
    end
    return false
  end
  fx.g.Contains = function(t, val)
    if type(t) ~= "table" then return false end
    for _, v in pairs(t) do if v == val then return true end end
    return false
  end
  fx.g.GetAllIds = function(comps)
    local ids = {}
    if type(comps) == "table" then
      for _, v in pairs(comps) do
        if type(v) == "table" and type(v.Id) == "number" then ids[#ids + 1] = v.Id end
      end
    end
    return ids
  end
  local nextCompId = 22100
  fx.g.CreateScreenComponent = function(tbl)
    nextCompId = nextCompId + 1
    local c = shallowCopy(tbl or {})
    c.Id = nextCompId
    return c
  end
  fx.g.CreateTalentTree = function()
    return {
      [1] = {
        [1] = { Name = "TalentNode1", Rarity = "Common" },
        [2] = { Name = "TalentNode2", Rarity = "Common" },
      },
      [2] = {
        [1] = { Name = "TalentNode3", Rarity = "Rare", LinkFrom = { 1, 2 } },
      },
    }
  end
  fx.g.CreateTalentTreeIcons = function(sc)
    local tree = fx.g.CurrentRun.Hero.SlottedSpell.Talents
    for colIdx, col in ipairs(tree) do
      for rowIdx, node in pairs(col) do
        local comp = fx.g.CreateScreenComponent({ Name = "ButtonTalent" })
        comp.TalentColumn = colIdx
        comp.TalentRow = rowIdx
        comp.Data = node
        comp.Valid = true
        comp.LinkObjects = {}
        comp.OnPressedFunctionName = "OnTalentPressed"
        sc.Components["TalentObject" .. colIdx .. "_" .. rowIdx] = comp
      end
    end
  end
  fx.g.ScreenData = {
    TalentScreen = {
      Name = "TalentScreen",
      BlockExitsReady = true,
      DefaultTalentScale = 1,
      Components = {
        BackgroundImage = { Id = 22761 },
        SpellIcon = { Id = 22762 },
        SpellFrame = { Id = 22763 },
        SpellText = { Id = 22764 },
        SpellDescription = { Id = 22765 },
        TitleText = { Id = 22766 },
        FlavorText = { Id = 22767 },
        CloseButton = { Id = 22768 },
        TalentPointText = { Id = 22769 },
        TalentPin = { Id = 22770 },
        TalentHover = { Id = 22771 },
      },
      ComponentData = { BackgroundImage = {} },
    },
    UpgradeChoice = {
      Name = "UpgradeChoice",
      BlockExitsReady = true,
      Components = { ShopBackgroundGradient = { Id = 22781 }, TitleText = { Id = 22782 } },
      ComponentData = { OlympusBackground = {} },
      GamepadNavigation = {},
      PurchaseButton = { Name = "ButtonSpell" },
      Highlight = {}, Icon = {}, IconOffsetX = 0, IconOffsetY = 0,
      TitleText = {}, DescriptionText = {}, TooltipOffsetX = 0, LineHeight = 20,
      StatLineLeft = {}, StatLineRight = {}, QuestIconOffsetX = 0, QuestIconOffsetY = 0,
      ButtonOffsetX = 0, Frame = {}, BonusIconOffsetX = 0, BonusIconOffsetY = 0,
      SpellDuoIconOffsetX = 0, SpellDuoIconOffsetY = 0,
    },
  }

  local retailEnv = setmetatable({}, {
    __index = function(_, k)
      local v = fx.g[k]
      if v ~= nil then return v end
      return _G[k]
    end,
    __newindex = function(_, k, v)
      fx.g[k] = v
    end,
  })
  for _, entry in ipairs({
    { "HUDLogic.lua", "UnblockCombatUI" },
    { "HUDLogic.lua", "ShowCombatUI" },
    { "HUDLogic.lua", "HideCombatUI" },
    { "UILogic.lua", "AreScreensActive" },
    { "UILogic.lua", "OnScreenOpened" },
    { "UILogic.lua", "IsScreenOpen" },
    { "UILogic.lua", "GetTopScreen" },
    { "UILogic.lua", "GetComponentById" },
    { "UILogic.lua", "OnScreenCloseStarted" },
    { "UILogic.lua", "OnScreenCloseFinished" },
    { "UILogic.lua", "HandleScreenInput" },
    { "UILogic.lua", "CloseScreen" },
    { "UILogic.lua", "EnableGamepadCursor" },
    { "UILogic.lua", "DisableGamepadCursor" },
    { "UILogic.lua", "ZeroMouseTether" },
    { "UILogic.lua", "UnzeroMouseTether" },
    { "UILogic.lua", "SetGamepadNavigation" },
    { "UILogic.lua", "FreezePlayerUnit" },
    { "UILogic.lua", "UnfreezePlayerUnit" },
    { "InteractLogic.lua", "ClearCombatControlBlock" },
    { "InteractLogic.lua", "ToggleCombatControl" },
    { "InteractLogic.lua", "TogglePlayerMove" },
    { "InteractLogic.lua", "AddControlBlock" },
    { "InteractLogic.lua", "RemoveControlBlock" },
    { "InteractLogic.lua", "AddInteractBlock" },
    { "InteractLogic.lua", "RemoveInteractBlock" },
    { "InteractLogic.lua", "GetGenusName" },
    { "InteractLogic.lua", "RecordConsumableItem" },
    { "InteractLogic.lua", "UseConsumableItem" },
    { "InteractLogic.lua", "UseLoot" },
    { "InteractLogic.lua", "HandleLootPickup" },
    { "InteractPresentation.lua", "PlayInteractAnimation" },
    { "InteractPresentation.lua", "RemoveInteractAnimationInputBlock" },
    { "UpgradeChoiceLogic.lua", "OpenUpgradeChoiceMenu" },
    { "UpgradeChoiceLogic.lua", "CloseUpgradeChoiceScreen" },
    { "ResourceLogic.lua", "HasResourceCost" },
    { "StoreLogic.lua", "RemoveStoreItem" },
    { "RunLogic.lua", "AddTimerBlock" },
    { "RunLogic.lua", "RemoveTimerBlock" },
    { "RunLogic.lua", "HasTimerBlock" },
    { "RoomLogic.lua", "CheckRoomExitsReady" },
    { "CombatLogic.lua", "SetPlayerInvulnerable" },
    { "CombatLogic.lua", "SetPlayerVulnerable" },
    { "CombatLogic.lua", "AddPlayerImmuneToForce" },
    { "CombatLogic.lua", "RemovePlayerImmuneToForce" },
    { "SpellLogic.lua", "UpdateTalentPointInvestedCache" },
    { "EventPresentation.lua", "LootPickupPresentation" },
    { "RoomPresentation.lua", "BoonInteractPresentation" },
    { "RoomPresentation.lua", "ConsumableUsedPresentation" },
    { "TalentScreenLogic.lua", "OpenTalentScreen" },
    { "TalentScreenLogic.lua", "UpdateTalentButtons" },
    { "TalentScreenLogic.lua", "UpdateAdditionalTalentPointButton" },
    { "TalentScreenLogic.lua", "RecreateTalentTree" },
    { "TalentScreenLogic.lua", "LeaveTalentTree" },
    { "TalentScreenLogic.lua", "TryCloseTalentTree" },
    { "TalentScreenLogic.lua", "OnTalentPressed" },
  }) do
    loadRetailFunction(entry[1], entry[2], retailEnv)
  end

  local mainFile = assert(io.open(SCRIPTS_DIR .. "/Main.lua", "r"))
  local mainSrc = mainFile:read("*a")
  mainFile:close()
  assert(load(mainSrc:sub(1, assert(mainSrc:find("function draw(", 1, true)) - 1), "retail-main-scheduler", "t", retailEnv))()
  loadRetailFunction("Main.lua", "LoadMap", retailEnv)
  fx.g.thread(function() end)

  local session = Session.new("serve", 4)
  local game = Game.new(session)
  game.map = "F_Combat01"
  game.roomSerial = 1
  game.roomLoad = {
    room = fx.g.CurrentRun.CurrentRoom, name = "F_Combat01", generation = 1,
    mapState = fx.g.SessionMapState, run = fx.g.CurrentRun, encounters = {}, encounterSerial = 0, id = 1,
  }
  game:InstallHooks()
  assert(SeatContext.install(game:SeatContext(), fx.g))

  local now = 10.0
  local clock = function() return now end
  local pipe = makeSteamPipe()
  local server = assert(Server.liveSteam(pipe.serverApi, 0, game, clock))
  local _, c1 = pipe.connectClient("76561198000999231", SteamTransport, clock)
  c1:send(Messages.hello("Alice", nil, 2, nil, BinWire.VERSION)); c1:flush()
  server:step(); c1:drain()
  game:RefreshSeatContext()

  local room = fx.g.CurrentRun.CurrentRoom
  fx.g.LoadMapInternal = function(args)
    fx.g.SessionState.MapLoads = fx.g.SessionState.MapLoads + 1
    fx.g.SessionMapState = deepCopy(fx.g.SessionMapState)
    fx.g.CurrentRun.CurrentRoom = deepCopy(room)
    room = fx.g.CurrentRun.CurrentRoom
    fx.g.ActiveScreens = {}
    fx.g.ActiveScreenOrder = {}
    fx.g.ScreenAnchors = {}
    fx.g.MapState.CombatUIHide = {}
    fx.g.MapState.ObjectiveUIHide = {}
    fx.g.MapState.BlockTimerFlags = {}
    fx.g.CurrentRun.Hero.InvulnerableFlags = {}
    fx.g.CurrentRun.Hero.ImmuneToForceFlags = {}
    fx.g.CurrentRun.Hero.UntargetableFlags = {}
    room.Name = args.Name
    room.ExitsUnlocked = false
    game:OnMap(room.Name)
  end

  local simFrame = 0
  local function stepFrames(count)
    for _ = 1, count do
      simFrame = simFrame + 1
      fx.g.update(simFrame / 60, simFrame / 60)
    end
  end
  local function sendEnv(seatId)
    local adj = server:ensureAdjudicate()
    local st = assert(adj:getSeat(seatId))
    return Messages.env(seatId, st.seatGen, adj.roomInst, st.tpEpoch, server.tick, now)
  end
  local function tryWalk(seatId)
    now = now + NetBudget.SIM_DT; server:step()
    local adj = server:ensureAdjudicate()
    local st = assert(adj:getSeat(seatId))
    return adj:handlePose(Messages.ePose(sendEnv(seatId), {
      x = st.pose.x + adj.poseBaseTol + 1, y = st.pose.y, z = 0,
      vx = 0, vy = 0, vz = 0, aimAngle = 0, mode = "walk", ackSnapTick = 0,
    }), server.tick + 1)
  end

  -- 22a. Blocker #1 (r23_pre_cancel & r23_open_cancel):
  --      LoadMap during PlayInteractAnimation (frame 1 before RemoveInteractAnimationInputBlock
  --      spawns, AND frame 6 after it spawns, AND after menu opens) releases stock:UseLoot,
  --      stock:MelinoeInteractEquip, and MelinoeInteractEquip timer block cleanly.
  do
    local function startDefaultBoon(id)
      fx.g.thread(function()
        game:InSeatContext(1, fx.g.UseLoot,
          { Name = "ZeusUpgrade", GodLoot = true, ObjectId = id, BlockTextLines = true },
          {}, game:SeatHero(1))
      end)
    end

    -- Frame 1 pre-spawn cancel (exact r23_pre_cancel)
    startDefaultBoon(9305)
    stepFrames(1)
    local preBlk = game:SeatStockBlocks(1)
    eq(preBlk and preBlk.reasons["stock:UseLoot"], true, "22a-pre: UseLoot block active at frame 1")
    eq(preBlk and preBlk.reasons["stock:MelinoeInteractEquip"], true, "22a-pre: MelinoeInteractEquip block active at frame 1")
    fx.g.thread(fx.g.LoadMap, { Name = "F_Combat02" }); stepFrames(5)
    eq(fx.g.CheckRoomExitsReady(room), true, "22a-pre: F_Combat02 exits ready after pre-cancel")
    eq(fx.g.ActiveScreens.UpgradeChoice, nil, "22a-pre: no UpgradeChoice opened")
    stepFrames(240)
    eq(fx.g.ActiveScreens.UpgradeChoice, nil, "22a-pre: no delayed UpgradeChoice in F_Combat02")
    local postBlk = game:SeatStockBlocks(1)
    eq(postBlk and postBlk.reasons["stock:UseLoot"] or nil, nil, "22a-pre: stock:UseLoot released")
    eq(postBlk and postBlk.reasons["stock:MelinoeInteractEquip"] or nil, nil, "22a-pre: stock:MelinoeInteractEquip released")
    eq(fx.g.HasTimerBlock(fx.g.CurrentRun), false, "22a-pre: MelinoeInteractEquip timer block released")
    eq(tryWalk(1).accepted, true, "22a-pre: Seat 1 walks freely in F_Combat02")

    -- Frame 6 cancel (after RemoveInteractAnimationInputBlock spawned, before 0.25s elapses)
    startDefaultBoon(9306)
    stepFrames(6)
    fx.g.thread(fx.g.LoadMap, { Name = "F_Combat02b" }); stepFrames(240)
    local midBlk = game:SeatStockBlocks(1)
    eq(midBlk and midBlk.reasons["stock:UseLoot"] or nil, nil, "22a-mid: stock:UseLoot released")
    eq(midBlk and midBlk.reasons["stock:MelinoeInteractEquip"] or nil, nil, "22a-mid: stock:MelinoeInteractEquip released")
    eq(fx.g.HasTimerBlock(fx.g.CurrentRun), false, "22a-mid: timer block released")
    eq(tryWalk(1).accepted, true, "22a-mid: Seat 1 walks freely after mid-anim cancel")

    -- Control (r23_open_cancel): LoadMap after UpgradeChoice is open
    startDefaultBoon(9307)
    stepFrames(240)
    ok(fx.g.ActiveScreens.UpgradeChoice ~= nil, "22a-open: UpgradeChoice opened normally")
    fx.g.thread(fx.g.LoadMap, { Name = "F_Combat02c" }); stepFrames(240)
    eq(fx.g.ActiveScreens.UpgradeChoice, nil, "22a-open: UpgradeChoice closed on LoadMap")
    eq(tryWalk(1).accepted, true, "22a-open: Seat 1 walks freely after open-menu LoadMap")
  end

  -- 22b. Major #2 (r23_pre):
  --      Surviving UseLoot coroutine across direct LoadMapInternal during PlayInteractAnimation
  --      aborts via STALE_ROOM_ABORT before HandleLootPickup and never opens old boon 9305.
  do
    local function startDefaultBoon(id)
      fx.g.thread(function()
        game:InSeatContext(1, fx.g.UseLoot,
          { Name = "ZeusUpgrade", GodLoot = true, ObjectId = id, BlockTextLines = true },
          {}, game:SeatHero(1))
      end)
    end

    -- With CheckRoomExitsReady after LoadMapInternal
    startDefaultBoon(9305)
    stepFrames(1)
    fx.g.LoadMapInternal({ Name = "F_Combat03" })
    eq(fx.g.CheckRoomExitsReady(room), true, "22b: F_Combat03 exits ready immediately")
    eq(fx.g.ActiveScreens.UpgradeChoice, nil, "22b: no UpgradeChoice immediately")
    stepFrames(240)
    eq(fx.g.ActiveScreens.UpgradeChoice, nil, "22b: old boon 9305 did NOT open UpgradeChoice in F_Combat03")
    eq(fx.g.CheckRoomExitsReady(room), true, "22b: F_Combat03 exits still ready")
    eq(fx.g.HasTimerBlock(fx.g.CurrentRun), false, "22b: no leaked timer block")
    eq(tryWalk(1).accepted, true, "22b: Seat 1 walks freely in F_Combat03")

    -- Without calling CheckRoomExitsReady before coroutine wakes up
    startDefaultBoon(9308)
    stepFrames(1)
    fx.g.LoadMapInternal({ Name = "F_Combat03b" })
    stepFrames(240)
    eq(fx.g.ActiveScreens.UpgradeChoice, nil, "22b-noprune: old boon 9308 aborted cleanly without pre-prune")
    eq(fx.g.HasTimerBlock(fx.g.CurrentRun), false, "22b-noprune: timer block released on self-abort")
    eq(tryWalk(1).accepted, true, "22b-noprune: Seat 1 walks freely in F_Combat03b")
  end

  -- 22c. Major #3 (r23_new_boon & overlapping same-seat UseLoot):
  --      Nested STALE_ROOM_ABORT propagates out of HandleLootPickup into UseLoot, bypassing
  --      stale retail UseLoot cleanup and preserving all 4 hero protections on new-room boon 9333.
  do
    local function startSkipBoon(id)
      fx.g.thread(function()
        game:InSeatContext(1, fx.g.UseLoot,
          { Name = "ZeusUpgrade", GodLoot = true, ObjectId = id, BlockTextLines = true },
          { SkipInteractAnim = true }, game:SeatHero(1))
      end)
    end

    startSkipBoon(9305)
    stepFrames(75)
    fx.g.LoadMapInternal({ Name = "F_Combat04" })
    fx.g.CheckRoomExitsReady(room)
    startSkipBoon(9333)
    local h = game:SeatHero(1)
    eq(h.UntargetableFlags.UseLoot, true, "22c: new boon 9333 acquired UntargetableFlags.UseLoot")
    eq(h.ImmuneToForceFlags.UseLoot, true, "22c: new boon 9333 acquired ImmuneToForceFlags.UseLoot")
    eq(h.InvulnerableFlags.UseLoot, true, "22c: new boon 9333 acquired InvulnerableFlags.UseLoot")
    eq(h.InvulnerableFlags.HandleLootPickup, true, "22c: new boon 9333 acquired InvulnerableFlags.HandleLootPickup")
    stepFrames(40)
    eq(fx.g.ActiveScreens.UpgradeChoice, nil, "22c: boon 9333 still in pickup presentation")
    local blk = game:SeatStockBlocks(1)
    eq(blk and blk.reasons["stock:LootPickupFunction"], true, "22c: boon 9333 retains LootPickupFunction")
    eq(h.UntargetableFlags.UseLoot, true, "22c: boon 9333 retains UntargetableFlags.UseLoot after old callback")
    eq(h.ImmuneToForceFlags.UseLoot, true, "22c: boon 9333 retains ImmuneToForceFlags.UseLoot after old callback")
    eq(h.InvulnerableFlags.UseLoot, true, "22c: boon 9333 retains InvulnerableFlags.UseLoot after old callback")
    eq(h.InvulnerableFlags.HandleLootPickup, true, "22c: boon 9333 retains InvulnerableFlags.HandleLootPickup after old callback")

    -- Clean up boon 9333 and verify same-room overlapping UseLoot preserves protections until last finishes
    fx.g.thread(fx.g.LoadMap, { Name = "F_Combat04b" }); stepFrames(240)
    eq(tryWalk(1).accepted, true, "22c-cleanup: Seat 1 walks freely in F_Combat04b")
    local done1, done2 = false, false
    fx.g.thread(function()
      game:InSeatContext(1, fx.g.UseLoot,
        { Name = "ZeusUpgrade", GodLoot = true, ObjectId = 9341, BlockTextLines = true },
        { SkipInteractAnim = true }, game:SeatHero(1))
      done1 = true
    end)
    stepFrames(95)
    fx.g.thread(function()
      game:InSeatContext(1, fx.g.UseLoot,
        { Name = "ZeusUpgrade", GodLoot = true, ObjectId = 9342, BlockTextLines = true },
        { SkipInteractAnim = true }, game:SeatHero(1))
      done2 = true
    end)
    stepFrames(62)
    local sc1 = assert(fx.g.ActiveScreens.UpgradeChoice)
    eq(sc1.Source.ObjectId, 9341, "22c-overlap: boon 9341 opened first")
    fx.g.thread(function()
      game:InSeatContext(1, fx.g.CloseUpgradeChoiceScreen, sc1, { LootData = {} })
      sc1.KeepOpen = false
      fx.g.notifyExistingWaiters("ScreenInputUpgradeChoice")
    end)
    stepFrames(35)
    eq(fx.g.ActiveScreens.UpgradeChoice, nil, "22c-overlap: boon 9341 closed")
    eq(done1, true, "22c-overlap: boon 9341 UseLoot finished and ran retail cleanup")
    eq(done2, false, "22c-overlap: boon 9342 UseLoot still in flight")
    eq(h.UntargetableFlags.UseLoot, true, "22c-overlap: boon 9342 retains UntargetableFlags.UseLoot")
    eq(h.ImmuneToForceFlags.UseLoot, true, "22c-overlap: boon 9342 retains ImmuneToForceFlags.UseLoot")
    eq(h.InvulnerableFlags.UseLoot, true, "22c-overlap: boon 9342 retains InvulnerableFlags.UseLoot")
    eq(h.InvulnerableFlags.HandleLootPickup, true, "22c-overlap: boon 9342 retains InvulnerableFlags.HandleLootPickup")
    stepFrames(60)
    local sc2 = assert(fx.g.ActiveScreens.UpgradeChoice)
    eq(sc2.Source.ObjectId, 9342, "22c-overlap: boon 9342 opened")
    fx.g.thread(function()
      game:InSeatContext(1, fx.g.CloseUpgradeChoiceScreen, sc2, { LootData = {} })
      sc2.KeepOpen = false
      fx.g.notifyExistingWaiters("ScreenInputUpgradeChoice")
    end)
    stepFrames(60)
    eq(fx.g.ActiveScreens.UpgradeChoice, nil, "22c-overlap: boon 9342 closed")
    eq(done2, true, "22c-overlap: boon 9342 UseLoot finished")
    eq(h.UntargetableFlags.UseLoot, nil, "22c-overlap: UntargetableFlags.UseLoot released after last boon")
    eq(h.ImmuneToForceFlags.UseLoot, nil, "22c-overlap: ImmuneToForceFlags.UseLoot released after last boon")
    eq(h.InvulnerableFlags.UseLoot, nil, "22c-overlap: InvulnerableFlags.UseLoot released after last boon")
    eq(h.InvulnerableFlags.HandleLootPickup, nil, "22c-overlap: InvulnerableFlags.HandleLootPickup released after last boon")
    eq(tryWalk(1).accepted, true, "22c-overlap: Seat 1 walks freely after both boons finish")
  end

  -- 22d. Major #4 (r23_paid_fault & r23_paid_control):
  --      Same-room presentation error inside OpenTalentScreen preserves paid shop TalentDrop
  --      NumTalentPoints, while unrecorded direct OpenTalentScreen still rolls back on error.
  do
    local h = game:SeatHero(1)
    h.SlottedSpell = { Name = "SpellLaser", TraitName = "SpellLaserTrait", Talents = fx.g.CreateTalentTree() }
    fx.g.CurrentRun.NumTalentPoints = 0
    fx.g.CurrentRun.ConsumableRecord = {}
    local item = {
      Name = "TalentDrop", ObjectId = 9381, GenusName = "SpellDrop", AddTalentPoints = 3,
      ResourceCosts = { Money = 60 }, UseFunctionName = "OpenTalentScreen", UseFunctionArgs = {},
      OnUsedFunctionName = "UseConsumableItem", BlockTextLines = true,
    }
    fx.g.GameState.Resources.Money = 120
    fx.g.MapState.ActiveObstacles[item.ObjectId] = item
    fx.g.thread(function() game:UseCommand({ "use", "1", tostring(item.ObjectId) }) end)
    stepFrames(5)
    eq(fx.g.CurrentRun.ConsumableRecord.TalentDrop, 1, "22d-fault: purchase recorded")
    eq(fx.g.GameState.Resources.Money, 60, "22d-fault: 60 gold charged")
    eq(fx.g.CurrentRun.NumTalentPoints, 2, "22d-fault: +2 extra points credited")

    local failed = false
    local origGrading = fx.g.AdjustColorGrading
    fx.g.AdjustColorGrading = function(a)
      if type(a) == "table" and a.Name == "Devotion" then
        failed = true
        error("pickup grading failed")
      end
    end
    pcall(stepFrames, 240)
    fx.g.AdjustColorGrading = origGrading
    eq(failed, true, "22d-fault: Devotion AdjustColorGrading fault triggered")
    eq(fx.g.CurrentRun.ConsumableRecord.TalentDrop, 1, "22d-fault: purchase record preserved")
    eq(fx.g.GameState.Resources.Money, 60, "22d-fault: spent gold unchanged")
    eq(fx.g.CurrentRun.NumTalentPoints, 2, "22d-fault: paid shop TalentDrop retains its +2 credited points")
    eq(tryWalk(1).accepted, true, "22d-fault: Seat 1 walks freely after presentation fault")

    -- Control 1: unrecorded direct OpenTalentScreen STILL rolls back on same-room presentation error!
    local unrecFailed = false
    fx.g.AdjustColorGrading = function(a)
      if type(a) == "table" and a.Name == "Devotion" then
        unrecFailed = true
        error("unrecorded grading failed")
      end
    end
    fx.g.thread(function()
      game:InSeatContext(1, fx.g.OpenTalentScreen, {}, {
        Name = "TalentDrop", ObjectId = 9382, AddTalentPoints = 3, BlockTextLines = true,
      })
    end)
    stepFrames(5)
    eq(fx.g.CurrentRun.NumTalentPoints, 4, "22d-unrec: unrecorded provisional +2 added (2 -> 4)")
    pcall(stepFrames, 240)
    fx.g.AdjustColorGrading = origGrading
    eq(unrecFailed, true, "22d-unrec: unrecorded fault triggered")
    eq(fx.g.CurrentRun.NumTalentPoints, 2, "22d-unrec: unrecorded provisional +2 rolled back (4 -> 2), keeping paid 2")

    -- Control 2 (r23_paid_control): normal paid shop TalentDrop opens screen and retains points
    fx.g.CurrentRun.NumTalentPoints = 0
    fx.g.CurrentRun.ConsumableRecord = {}
    local itemOk = {
      Name = "TalentDrop", ObjectId = 9383, GenusName = "SpellDrop", AddTalentPoints = 3,
      ResourceCosts = { Money = 60 }, UseFunctionName = "OpenTalentScreen", UseFunctionArgs = {},
      OnUsedFunctionName = "UseConsumableItem", BlockTextLines = true,
    }
    fx.g.GameState.Resources.Money = 120
    fx.g.MapState.ActiveObstacles[itemOk.ObjectId] = itemOk
    fx.g.thread(function() game:UseCommand({ "use", "1", tostring(itemOk.ObjectId) }) end)
    stepFrames(240)
    ok(fx.g.ActiveScreens.TalentScreen ~= nil, "22d-ctrl: normal paid TalentDrop opened TalentScreen")
    eq(fx.g.CurrentRun.NumTalentPoints, 2, "22d-ctrl: normal paid TalentDrop retained +2 points")
    fx.g.thread(fx.g.LoadMap, { Name = "F_Combat05" }); stepFrames(240)
  end

  -- 22e. Major #5 (r23_boon_error + PlayInteractAnimation fault):
  --      Same-room presentation error inside UseLoot/HandleLootPickup unwinds all 4 hero
  --      protection flags (UseLoot untargetable/force-immune/invuln + HandleLootPickup invuln),
  --      timer blocks, and input blocks cleanly.
  do
    local h = game:SeatHero(1)
    local failed, settled = false, false
    local origGrading = fx.g.AdjustColorGrading
    fx.g.AdjustColorGrading = function(a)
      if type(a) == "table" and a.Name == "Devotion" then
        failed = true
        error("pickup grading failed")
      end
    end
    fx.g.thread(function()
      local okUse, errUse = pcall(function()
        game:InSeatContext(1, fx.g.UseLoot,
          { Name = "ZeusUpgrade", GodLoot = true, ObjectId = 9305, BlockTextLines = true },
          { SkipInteractAnim = true }, h)
      end)
      ok(not okUse and tostring(errUse):find("pickup grading failed", 1, true) ~= nil, "22e: error propagated")
      settled = true
    end)
    stepFrames(240)
    fx.g.AdjustColorGrading = origGrading
    eq(failed, true, "22e: Devotion fault triggered")
    eq(settled, true, "22e: caller observed propagated error")
    eq(fx.g.ActiveScreens.UpgradeChoice, nil, "22e: no UpgradeChoice active")
    eq(h.UntargetableFlags.UseLoot, nil, "22e: UntargetableFlags.UseLoot released")
    eq(h.ImmuneToForceFlags.UseLoot, nil, "22e: ImmuneToForceFlags.UseLoot released")
    eq(h.InvulnerableFlags.UseLoot, nil, "22e: InvulnerableFlags.UseLoot released")
    eq(h.InvulnerableFlags.HandleLootPickup, nil, "22e: InvulnerableFlags.HandleLootPickup released")
    eq(fx.g.HasTimerBlock(fx.g.CurrentRun), false, "22e: HandleLootPickup timer block released")
    eq(tryWalk(1).accepted, true, "22e: Seat 1 walks freely after failed UseLoot")

    -- Default interact-anim error variant (throws inside PlayInteractAnimation before RemoveInteractAnimationInputBlock)
    local animFailed, animSettled = false, false
    local origAnim = fx.g.SetAnimation
    fx.g.SetAnimation = function(a, ...)
      if type(a) == "table" and a.Name == "MelinoeBoonPreInteract" then
        animFailed = true
        error("interact anim failed")
      end
      return origAnim(a, ...)
    end
    fx.g.thread(function()
      local okUse, errUse = pcall(function()
        game:InSeatContext(1, fx.g.UseLoot,
          { Name = "ZeusUpgrade", GodLoot = true, ObjectId = 9309, BlockTextLines = true },
          {}, h)
      end)
      ok(not okUse and tostring(errUse):find("interact anim failed", 1, true) ~= nil, "22e-anim: error propagated")
      animSettled = true
    end)
    stepFrames(60)
    fx.g.SetAnimation = origAnim
    eq(animFailed, true, "22e-anim: interact anim fault triggered")
    eq(animSettled, true, "22e-anim: caller observed propagated error")
    eq(h.UntargetableFlags.UseLoot, nil, "22e-anim: UntargetableFlags.UseLoot released")
    eq(h.ImmuneToForceFlags.UseLoot, nil, "22e-anim: ImmuneToForceFlags.UseLoot released")
    eq(h.InvulnerableFlags.UseLoot, nil, "22e-anim: InvulnerableFlags.UseLoot released")
    local animBlk = game:SeatStockBlocks(1)
    eq(animBlk and animBlk.reasons["stock:UseLoot"] or nil, nil, "22e-anim: stock:UseLoot released")
    eq(animBlk and animBlk.reasons["stock:MelinoeInteractEquip"] or nil, nil, "22e-anim: stock:MelinoeInteractEquip released")
    eq(fx.g.HasTimerBlock(fx.g.CurrentRun), false, "22e-anim: MelinoeInteractEquip timer block released")
    eq(tryWalk(1).accepted, true, "22e-anim: Seat 1 walks freely after failed PlayInteractAnimation")
  end
end)

-- ============================================================================
-- Test 23: Astra R24 Closure — Exact 1-to-1 MelinoeInteractEquip Ownership
--          (PlayInteractAnimation, PickupWeaponKitInteractPresentation,
--           RemoveInteractAnimationInputBlock) & OpenUpgradeChoiceMenu Error Cleanup
-- ============================================================================
runTest("23. Astra R24 Closure: 1-to-1 MelinoeInteractEquip binding across weapon kit/PlayInteractAnimation/remover & OpenUpgradeChoiceMenu mid-build error teardown", function()
  local fx = makeEnv()
  local Session = fx.env.import("protocol/session.lua")
  local Game = fx.env.import("hack/game.lua")
  local Server = fx.env.import("authority/server.lua")
  local SeatContext = fx.env.import("hack/seat_context.lua")
  local Messages = fx.env.import("protocol/messages.lua")
  local NetBudget = fx.env.import("protocol/net_budget.lua")
  local SteamTransport = fx.env.import("net/steam_transport.lua")
  local BinWire = fx.env.import("protocol/bin_wire.lua")

  local function empty() end
  fx.g.SessionMapState.PlayerMoveBlocks = {}
  fx.g.SessionMapState.PlayerControlBlocks = {}
  fx.g.SessionMapState.AllTalentsInvested = false
  fx.g.SessionMapState.WeaponsDisabled = false
  fx.g.SessionMapState.ElapsedTimeMultiplierIgnores = {}
  fx.g.SessionMapState.PresentationQueue = {}
  fx.g.FrameState = {}
  fx.g.ActiveScreenOrder = {}
  fx.g.GamepadCursorRequests = {}
  fx.g.GamepadNavigationDefaults = {
    "FreeFormSelectStepDistance",
    "FreeFormSelectWrapY",
    "ExclusiveInteractGroup",
  }
  fx.g.GameState.ScreensViewed = {}
  fx.g.GameState.ItemInteractions = {}
  fx.g.GameState.Resources = { Money = 500 }
  fx.g.GameState.TotalTime = 0
  fx.g.GameState.GameplayTime = 0
  fx.g.CurrentRun.ScreenViewRecord = {}
  fx.g.CurrentRun.ConsumableRecord = {}
  fx.g.CurrentRun.TotalTime = 0
  fx.g.CurrentRun.GameplayTime = 0
  fx.g.CurrentRun.BiomeTime = 65
  fx.g.CurrentRun.ActiveBiomeTimer = false
  fx.g.IsBiomeTimerPaused = function() return false end
  fx.g.CurrentRun.ActiveBounty = nil
  fx.g.CurrentRun.BlockTimerFlags = {}
  fx.g.CurrentRun.CurrentRoom.ActiveEncounters = {}
  fx.g.CurrentRun.CurrentRoom.ExitsUnlocked = false
  fx.g.CurrentRun.Hero.HeroTraitValuesCache = {}
  fx.g.CurrentRun.Hero.ImmuneToForceFlags = {}
  fx.g.CurrentRun.Hero.InvulnerableFlags = {}
  fx.g.CurrentRun.Hero.UntargetableFlags = {}
  fx.g.CurrentRun.Hero.Weapons = {}
  fx.g.UIData = { TalentMenuId = "TalentMenu", SpellMenuId = "SpellMenu", BoonMenuId = "BoonMenu", ZeroMouseFlags = {} }
  fx.g.ConfigOptionCache = { HUDOpacity = 1, ShowUIAnimations = true }
  fx.g.GlobalVoiceLines = {}
  fx.g.WeaponSets = { HeroAllWeapons = {}, HeroPrimaryWeapons = {}, HeroSecondaryWeapons = {} }
  fx.g.WeaponSetLookups = { HeroSecondaryWeaponsLinked = {} }
  fx.g.ScreenAnchors = {}
  fx.g.NotifyResultsTable = {}
  fx.g._events = {}
  fx.g.CombatUI = { AutoHideEnabled = false, HideThreadName = "auto" }
  fx.g.MapState.BlockTimerFlags = {}
  fx.g.MapState.EquippedWeapons = {}
  fx.g.MapState.CombatUIHide = {}
  fx.g.MapState.ObjectiveUIHide = {}
  fx.g.RoomThreadName = "RoomThread"
  fx.g.RoomData = { BaseRoom = {} }
  fx.g.GetComponentByHotkey = function() return nil end
  fx.g.HasExchangeOnLoot = function() return false end
  fx.g.HasHeroTraitValue = function() return false end
  fx.g.GetEquippedWeaponValue = function() return nil end
  fx.g.GetWeaponData = function() return {} end
  fx.g.TraitData = {
    ZeusWeaponBoon = { Name = "ZeusWeaponBoon", Slot = "Melee", Icon = "IconZeus" },
  }
  fx.g.LootData = {
    ZeusUpgrade = {
      Name = "ZeusUpgrade", GodLoot = true,
      Traits = { "ZeusWeaponBoon" },
      UpgradeOptions = { { ItemName = "ZeusWeaponBoon", Type = "Trait", Rarity = "Common" } },
    },
  }
  fx.g.Color = { Transparent = { 0, 0, 0, 0 } }
  fx.g.ScreenCenterNativeOffsetX = 0
  fx.g.ScreenCenterNativeOffsetY = 0
  fx.g.DefaultControlGroups = { "Move", "Attack1", "Attack2", "Attack3", "Rush", "Use", "Shout" }
  fx.g.AllCombatControls = { "Attack1", "Attack2", "Attack3", "Rush", "Use", "Shout" }
  fx.g.MoveControls = { "Move" }

  local activeInputBlocks = {}
  local configState = {}
  for _, name in ipairs({
    "SetInvulnerable", "SetVulnerable", "Damage", "Shake", "StopSound",
    "SetThreadWait", "AdjustFullscreenBloom", "AdjustColorGrading", "DrawScreenRelative",
    "ShakeScreen", "GetNarrativeDataValue", "GetRandomEligibleTextLines",
    "GenericScreenCloseFinishedPresentation", "NotifyOnInteractOrControlPressed",
    "UpdateTimerDependentTraits", "RandomSynchronize",
    "DebugPrint", "HideAllUseButtons", "ShowAllUseButtons", "GenericScreenOpenStartPresentation",
    "GenericScreenClosePresentation", "StartHideAfterDelayThread", "CheckQuestStatus",
    "HideTopMenuScreenTooltips", "ModifyTextBox", "ClearUseTarget", "InvalidateCheckpoint",
    "AltAspectRatioFramesShow", "AltAspectRatioFramesHide", "LoadVoiceBanks",
    "SetAlpha", "RemoveScreenEdgeIndicator", "RecordConsumableItem", "SetAnimation",
    "SetThingProperty", "UseableOn", "ToggleControl", "SetPlayerPhasing",
    "SetPlayerUnphasing", "CreateTextBox", "CreateTextBoxWithFormat", "SetInteractProperty",
    "AttachLua", "TeleportCursor", "CreateAnimation", "SetTraitTextData", "killTaggedThreads",
    "CheckObjectiveSet", "UseHeroTraitsWithValue", "AngleTowardTarget", "GodLootPickupPresentation",
    "HandleCharonPurchase", "UpdateTraitSummary", "HideTraitUI", "HideMoneyUI", "HideRerollUI",
    "HideResourceUIs", "HideManaMeter", "HideHealthUI", "HideAmmoUI", "HideDaggerUI",
    "HideAxeUI", "HideLobUI", "HideSuitUI", "HideStaffUI", "HideTorchUI",
    "ShowManaMeter", "ShowAmmoUI", "ShowAxeUI", "ShowDaggerUI", "ShowStaffUI", "ShowTorchUI",
    "ShowSuitUI", "ShowLobUI", "ShowHealthUI", "ShowTraitUI",
    "ShowResourceUIs", "ShowObjectivesUI", "HideAfterDelay", "SetUnitProperty", "SetScale",
    "Flash", "StopAnimation", "SetWeaponProperty", "RemoveFromGroup", "AddToGroup",
    "SetColor", "Move", "Stop", "Halt", "EndAutoLock", "ToggleMove", "UpdateRerollUI",
    "SetPlayerVulnerablePresentation", "DestroyTextBox",
    "draw", "DoRumble", "DestroyOnDelay", "RecordUse", "RefillMana",
    "MarkObjectiveComplete", "SetAdvancedTooltipMixing",
    "ShowGunUI", "HideGunUI", "HideObjectivesUI", "HideRunIntro", "HideCombatUIThread",
    "ToggleCombatControl", "TogglePlayerMove", "CreateScreenFromData",
    "UpdateHeroTraitDictionary", "ShowTraitTrayScreen", "PlayTextLines",
    "PlaySound", "PlayVoiceLines", "CannotUseDoorPresentation",
    "DeferredCombatPresentation", "DeferredUIScripts", "DeferredAudioScripts",
    "UpgradeChoiceScreenOpenStartPresentation", "CreateBoonLootButtons",
    "UpgradeChoiceScreenCloseStartPresentation", "UpgradeChoiceScreenCloseFinishedPresentation",
    "CheckCodexUnlock",
    "ClearObjectives", "EndRamWeapons", "IsWeaponUntouched", "UnequipWeaponUpgrade",
    "EquipPlayerWeapon", "EquipWeaponUpgrade", "SelectCodexEntry", "RunEventsGeneric",
    "UpdateWeaponKits", "SpawnSkelly", "SetWeaponKitUseText", "RefreshUseButton",
    "HasAnyAspectUnlocked", "CheckAutoObjectiveSets",
  }) do
    if fx.g[name] == nil then fx.g[name] = empty end
  end
  fx.g.SetConfigOption = function(a)
    if type(a) == "table" and a.Name ~= nil then configState[a.Name] = a.Value end
  end
  fx.g.SpawnObstacle = function() return 743 end
  fx.g.CreateScreenObstacle = function() return 744 end
  fx.g.AddInputBlock = function(a)
    if type(a) == "table" and a.Name then activeInputBlocks[a.Name] = true end
  end
  fx.g.RemoveInputBlock = function(a)
    if type(a) == "table" and a.Name then activeInputBlocks[a.Name] = nil end
  end
  fx.g.IsInputAllowed = function() return next(activeInputBlocks) == nil end
  fx.g.GetConfigOptionValue = function() return false end
  fx.g.HeroHasTrait = function() return false end
  fx.g.HasActiveQuestForName = function() return false end
  fx.g.HasRoomRequiredObject = function() return false end
  fx.g.UnlockRoomExits = function(_, targetRoom)
    if type(targetRoom) == "table" then targetRoom.ExitsUnlocked = true end
  end
  fx.g.TableClear = function(t) if type(t) == "table" then for k in pairs(t) do t[k] = nil end end end
  fx.g.TableLength = function(t)
    local n = 0
    if type(t) == "table" then for _ in pairs(t) do n = n + 1 end end
    return n
  end
  fx.g.RemoveFirstIndexValue = function(t)
    if type(t) == "table" and #t > 0 then return table.remove(t, 1) end
    return nil
  end
  fx.g.RemoveValueAndCollapse = function(t, val)
    if type(t) ~= "table" then return false end
    for i = #t, 1, -1 do
      if t[i] == val then table.remove(t, i); return true end
    end
    return false
  end
  fx.g.Contains = function(t, val)
    if type(t) ~= "table" then return false end
    for _, v in pairs(t) do if v == val then return true end end
    return false
  end
  fx.g.GetAllIds = function(comps)
    local ids = {}
    if type(comps) == "table" then
      for _, v in pairs(comps) do
        if type(v) == "table" and type(v.Id) == "number" then ids[#ids + 1] = v.Id end
      end
    end
    return ids
  end
  fx.g.ScreenData = {
    UpgradeChoice = {
      Name = "UpgradeChoice",
      BlockExitsReady = true,
      Components = { ShopBackgroundGradient = { Id = 23781 }, TitleText = { Id = 23782 } },
      ComponentData = { OlympusBackground = {} },
      GamepadNavigation = {},
    },
  }

  local retailEnv = setmetatable({}, {
    __index = function(_, k)
      local v = fx.g[k]
      if v ~= nil then return v end
      return _G[k]
    end,
    __newindex = function(_, k, v) fx.g[k] = v end,
  })
  for _, entry in ipairs({
    { "HUDLogic.lua", "UnblockCombatUI" },
    { "HUDLogic.lua", "ShowCombatUI" },
    { "HUDLogic.lua", "HideCombatUI" },
    { "UILogic.lua", "AreScreensActive" },
    { "UILogic.lua", "OnScreenOpened" },
    { "UILogic.lua", "IsScreenOpen" },
    { "UILogic.lua", "GetTopScreen" },
    { "UILogic.lua", "GetComponentById" },
    { "UILogic.lua", "OnScreenCloseStarted" },
    { "UILogic.lua", "OnScreenCloseFinished" },
    { "UILogic.lua", "HandleScreenInput" },
    { "UILogic.lua", "CloseScreen" },
    { "UILogic.lua", "EnableGamepadCursor" },
    { "UILogic.lua", "DisableGamepadCursor" },
    { "UILogic.lua", "ZeroMouseTether" },
    { "UILogic.lua", "UnzeroMouseTether" },
    { "UILogic.lua", "SetGamepadNavigation" },
    { "UILogic.lua", "FreezePlayerUnit" },
    { "UILogic.lua", "UnfreezePlayerUnit" },
    { "InteractLogic.lua", "ClearCombatControlBlock" },
    { "InteractLogic.lua", "ToggleCombatControl" },
    { "InteractLogic.lua", "TogglePlayerMove" },
    { "InteractLogic.lua", "AddControlBlock" },
    { "InteractLogic.lua", "RemoveControlBlock" },
    { "InteractLogic.lua", "AddInteractBlock" },
    { "InteractLogic.lua", "RemoveInteractBlock" },
    { "InteractLogic.lua", "GetGenusName" },
    { "InteractLogic.lua", "UseLoot" },
    { "InteractLogic.lua", "HandleLootPickup" },
    { "InteractPresentation.lua", "PlayInteractAnimation" },
    { "InteractPresentation.lua", "RemoveInteractAnimationInputBlock" },
    { "UpgradeChoiceLogic.lua", "OpenUpgradeChoiceMenu" },
    { "UpgradeChoiceLogic.lua", "CloseUpgradeChoiceScreen" },
    { "ResourceLogic.lua", "HasResourceCost" },
    { "RunLogic.lua", "AddTimerBlock" },
    { "RunLogic.lua", "RemoveTimerBlock" },
    { "RunLogic.lua", "HasTimerBlock" },
    { "RoomLogic.lua", "CheckRoomExitsReady" },
    { "CombatLogic.lua", "SetPlayerInvulnerable" },
    { "CombatLogic.lua", "SetPlayerVulnerable" },
    { "CombatLogic.lua", "AddPlayerImmuneToForce" },
    { "CombatLogic.lua", "RemovePlayerImmuneToForce" },
    { "EventPresentation.lua", "LootPickupPresentation" },
    { "RoomPresentation.lua", "BoonInteractPresentation" },
  }) do
    loadRetailFunction(entry[1], entry[2], retailEnv)
  end

  local mainFile = assert(io.open(SCRIPTS_DIR .. "/Main.lua", "r"))
  local mainSrc = mainFile:read("*a")
  mainFile:close()
  assert(load(mainSrc:sub(1, assert(mainSrc:find("function draw(", 1, true)) - 1), "retail-main-scheduler", "t", retailEnv))()
  loadRetailFunction("Main.lua", "LoadMap", retailEnv)
  fx.g.thread(function() end)

  local session = Session.new("serve", 4)
  local game = Game.new(session)
  game.map = "F_Combat01"
  game.roomSerial = 1
  game.roomLoad = {
    room = fx.g.CurrentRun.CurrentRoom, name = "F_Combat01", generation = 1,
    mapState = fx.g.SessionMapState, run = fx.g.CurrentRun, encounters = {}, encounterSerial = 0, id = 1,
  }
  game:InstallHooks()
  assert(SeatContext.install(game:SeatContext(), fx.g))

  local now = 10.0
  local clock = function() return now end
  local pipe = makeSteamPipe()
  local server = assert(Server.liveSteam(pipe.serverApi, 0, game, clock))
  local _, c1 = pipe.connectClient("76561198000999241", SteamTransport, clock)
  c1:send(Messages.hello("Alice", nil, 2, nil, BinWire.VERSION)); c1:flush()
  local _, c2 = pipe.connectClient("76561198000999242", SteamTransport, clock)
  c2:send(Messages.hello("Bob", nil, 2, nil, BinWire.VERSION)); c2:flush()
  server:step(); c1:drain(); c2:drain()
  local guestHero = deepCopy(game:SeatHero(1))
  guestHero.ObjectId = 202
  fx.registerGuestHero(game, 2, guestHero, 110, 200)
  game:RefreshSeatContext()
  assert(game:SeatHero(2) == guestHero)

  local room = fx.g.CurrentRun.CurrentRoom
  fx.g.LoadMapInternal = function(a)
    fx.g.SessionState.MapLoads = fx.g.SessionState.MapLoads + 1
    fx.g.SessionMapState = deepCopy(fx.g.SessionMapState)
    fx.g.CurrentRun.CurrentRoom = deepCopy(room)
    room = fx.g.CurrentRun.CurrentRoom
    fx.g.ActiveScreens = {}
    fx.g.ActiveScreenOrder = {}
    fx.g.ScreenAnchors = {}
    fx.g.MapState.CombatUIHide = {}
    fx.g.MapState.ObjectiveUIHide = {}
    fx.g.MapState.BlockTimerFlags = {}
    fx.g.CurrentRun.Hero.InvulnerableFlags = {}
    fx.g.CurrentRun.Hero.ImmuneToForceFlags = {}
    fx.g.CurrentRun.Hero.UntargetableFlags = {}
    guestHero.InvulnerableFlags = {}
    guestHero.ImmuneToForceFlags = {}
    guestHero.UntargetableFlags = {}
    room.Name = a.Name
    room.ExitsUnlocked = false
    fx.registerGuestHero(game, 2, guestHero, 110, 200)
    game:OnMap(room.Name)
    game:RefreshSeatContext()
  end

  local simFrame = 0
  local function stepFrames(count)
    for _ = 1, count do
      simFrame = simFrame + 1
      fx.g.update(simFrame / 60, simFrame / 60)
    end
  end
  local function sendEnv(seatId)
    local adj = server:ensureAdjudicate()
    local st = assert(adj:getSeat(seatId))
    return Messages.env(seatId, st.seatGen, adj.roomInst, st.tpEpoch, server.tick, now)
  end
  local function tryWalk(seatId)
    now = now + NetBudget.SIM_DT; server:step()
    local adj = server:ensureAdjudicate()
    local st = assert(adj:getSeat(seatId))
    return adj:handlePose(Messages.ePose(sendEnv(seatId), {
      x = st.pose.x + adj.poseBaseTol + 1, y = st.pose.y, z = 0,
      vx = 0, vy = 0, vz = 0, aimAngle = 0, mode = "walk", ackSnapTick = 0,
    }), server.tick + 1)
  end
  local function heldBlock(seatId, flag)
    local b = game:SeatStockBlocks(seatId)
    return b and b.reasons["stock:" .. flag] or nil
  end

  -- Load weapon-kit functions dynamically AFTER InstallHooks (matches Astra R24 repros).
  for _, e in ipairs({
    { "InteractLogic.lua", "UseWeaponKit" },
    { "InteractLogic.lua", "PickupWeaponKit" },
    { "InteractPresentation.lua", "PickupWeaponKitInteractPresentation" },
  }) do
    loadRetailFunction(e[1], e[2], retailEnv)
  end

  -- 23a. Blocker #1 (r24_weapon_direct, r24_weapon_load, r24_weapon_control):
  --      Weapon-kit MelinoeInteractEquip (input-only, no timer block) unwinds cleanly
  --      on direct LoadMapInternal, on LoadMap, and on normal same-room completion.
  do
    local function swapUntilEquipOnly(id)
      fx.g.thread(function()
        game:InSeatContext(1, fx.g.UseWeaponKit, { ObjectId = id, Name = "WeaponStaffSwing" }, {}, game:SeatHero(1))
      end)
      eq(heldBlock(1, "PickupWeaponKit"), true, "23a: PickupWeaponKit acquired")
      for _ = 1, 30 do
        stepFrames(1)
        if not heldBlock(1, "PickupWeaponKit") then break end
      end
      eq(heldBlock(1, "PickupWeaponKit"), nil, "23a: PickupWeaponKit finished")
      eq(heldBlock(1, "MelinoeInteractEquip"), true, "23a: MelinoeInteractEquip still active")
    end

    -- Direct LoadMapInternal + CheckRoomExitsReady (r24_weapon_direct)
    swapUntilEquipOnly(9750)
    fx.g.LoadMapInternal({ Name = "F_Combat02" })
    fx.g.CheckRoomExitsReady(room)
    stepFrames(240)
    eq(heldBlock(1, "MelinoeInteractEquip"), nil, "23a-direct: MelinoeInteractEquip released")
    eq(tryWalk(1).accepted, true, "23a-direct: owner walks after direct LoadMapInternal")

    -- Retail LoadMap (r24_weapon_load)
    swapUntilEquipOnly(9751)
    fx.g.thread(fx.g.LoadMap, { Name = "F_Combat03" })
    stepFrames(240)
    eq(heldBlock(1, "MelinoeInteractEquip"), nil, "23a-load: MelinoeInteractEquip released")
    eq(tryWalk(1).accepted, true, "23a-load: owner walks after LoadMap")

    -- Same-room completion control (r24_weapon_control)
    swapUntilEquipOnly(9752)
    stepFrames(240)
    eq(heldBlock(1, "MelinoeInteractEquip"), nil, "23a-ctrl: MelinoeInteractEquip released normally")
    eq(tryWalk(1).accepted, true, "23a-ctrl: owner walks after normal weapon swap")
  end

  -- 23b. Major #2 (r24_dead_animation & r24_dead_control):
  --      Standalone PlayInteractAnimation failing at SetAnimation before spawning
  --      RemoveInteractAnimationInputBlock immediately releases input & timer blocks
  --      and never leaves a dead ownerCo orphan blocking later animations.
  do
    local okCall, errMsg
    local origAnim = fx.g.SetAnimation
    fx.g.SetAnimation = function(...)
      fx.g.SetAnimation = origAnim
      error("animation unavailable")
    end
    fx.g.thread(function()
      okCall, errMsg = pcall(function()
        game:InSeatContext(1, fx.g.PlayInteractAnimation, 9701)
      end)
    end)
    eq(okCall, false, "23b: standalone PlayInteractAnimation error propagated")
    ok(tostring(errMsg):find("animation unavailable", 1, true) ~= nil, "23b: error message preserved")
    eq(heldBlock(1, "MelinoeInteractEquip"), nil, "23b: failed PlayInteractAnimation released input block immediately")
    eq(fx.g.HasTimerBlock(fx.g.CurrentRun), false, "23b: failed PlayInteractAnimation released timer block immediately")
    eq(tryWalk(1).accepted, true, "23b: Seat 1 walks immediately after failed standalone PlayInteractAnimation")

    local done = false
    fx.g.thread(function()
      game:InSeatContext(1, fx.g.PlayInteractAnimation, 9702)
      done = true
    end)
    stepFrames(240)
    eq(done, true, "23b: subsequent PlayInteractAnimation finished")
    eq(heldBlock(1, "MelinoeInteractEquip"), nil, "23b: input block cleared after subsequent animation")
    eq(fx.g.HasTimerBlock(fx.g.CurrentRun), false, "23b: timer block cleared after subsequent animation")
    eq(tryWalk(1).accepted, true, "23b: Seat 1 walks after subsequent animation")

    -- Healthy back-to-back control (r24_dead_control)
    local ok1, done2 = false, false
    fx.g.thread(function() ok1 = pcall(function() game:InSeatContext(1, fx.g.PlayInteractAnimation, 9703) end) end)
    stepFrames(60)
    eq(ok1, true, "23b-ctrl: first PlayInteractAnimation succeeded")
    fx.g.thread(function() game:InSeatContext(1, fx.g.PlayInteractAnimation, 9704); done2 = true end)
    stepFrames(240)
    eq(done2, true, "23b-ctrl: second PlayInteractAnimation succeeded")
    eq(tryWalk(1).accepted, true, "23b-ctrl: Seat 1 walks freely after control animations")
  end

  -- 23c. Major #3 (r24_kit_overlap, r24_guest_overlap, r24_guest_solo + reverse order):
  --      An input-only weapon-kit RemoveInteractAnimationInputBlock NEVER steals a
  --      surviving same-seat or cross-seat PlayInteractAnimation input or timer holder.
  do
    -- Same-seat overlap (r24_kit_overlap): weapon kit first -> PlayInteractAnimation 7 frames later
    fx.g.thread(function() game:InSeatContext(1, fx.g.PickupWeaponKitInteractPresentation, { ObjectId = 9760 }) end)
    stepFrames(1)
    eq(heldBlock(1, "MelinoeInteractEquip"), true, "23c-same: weapon kit acquired input block")
    stepFrames(6)
    fx.g.thread(function() game:InSeatContext(1, fx.g.PlayInteractAnimation, 9761) end)
    stepFrames(12)
    eq(heldBlock(1, "MelinoeInteractEquip"), true, "23c-same: newer PlayInteractAnimation retains input block after weapon-kit remover")
    eq(fx.g.HasTimerBlock(fx.g.CurrentRun), true, "23c-same: newer PlayInteractAnimation retains timer block after weapon-kit remover")
    eq(tryWalk(1).accepted, false, "23c-same: Seat 1 stays movement-blocked during newer PlayInteractAnimation")
    stepFrames(48)
    eq(heldBlock(1, "MelinoeInteractEquip"), nil, "23c-same: input block released after PlayInteractAnimation finishes")
    eq(fx.g.HasTimerBlock(fx.g.CurrentRun), false, "23c-same: timer block released after PlayInteractAnimation finishes")
    eq(tryWalk(1).accepted, true, "23c-same: Seat 1 walks freely after both finish")

    -- Cross-seat overlap (r24_guest_overlap): Seat 1 weapon kit -> Seat 2 PlayInteractAnimation
    fx.g.thread(function() game:InSeatContext(1, fx.g.PickupWeaponKitInteractPresentation, { ObjectId = 9762 }) end)
    stepFrames(1)
    eq(heldBlock(1, "MelinoeInteractEquip"), true, "23c-guest: Seat 1 weapon kit acquired input block")
    stepFrames(6)
    fx.g.thread(function() game:InSeatContext(2, fx.g.PlayInteractAnimation, 9763) end)
    stepFrames(12)
    eq(heldBlock(1, "MelinoeInteractEquip"), nil, "23c-guest: Seat 1 released its own weapon-kit block")
    eq(heldBlock(2, "MelinoeInteractEquip"), true, "23c-guest: Seat 2 retains its input block")
    eq(tryWalk(2).accepted, false, "23c-guest: Seat 2 stays protected during animation")
    eq(fx.g.HasTimerBlock(fx.g.CurrentRun), true, "23c-guest: Seat 1 weapon-kit remover preserves Seat 2 shared run timer")
    stepFrames(48)
    eq(tryWalk(2).accepted, true, "23c-guest: Seat 2 walks after its interaction ends")
    eq(fx.g.HasTimerBlock(fx.g.CurrentRun), false, "23c-guest: shared run timer released after Seat 2 finishes")

    -- Reverse order same-seat overlap: PlayInteractAnimation suspended at waitUnmodified(0.08)
    -- while PickupWeaponKitInteractPresentation spawns its remover on the same seat.
    fx.g.thread(function() game:InSeatContext(1, fx.g.PlayInteractAnimation, 9764) end)
    stepFrames(2)
    fx.g.thread(function() game:InSeatContext(1, fx.g.PickupWeaponKitInteractPresentation, { ObjectId = 9765 }) end)
    stepFrames(16)
    eq(heldBlock(1, "MelinoeInteractEquip"), true, "23c-rev: PlayInteractAnimation retains input block when weapon kit remover finishes first")
    eq(fx.g.HasTimerBlock(fx.g.CurrentRun), true, "23c-rev: PlayInteractAnimation retains timer block when weapon kit remover finishes first")
    stepFrames(48)
    eq(heldBlock(1, "MelinoeInteractEquip"), nil, "23c-rev: input block released after PlayInteractAnimation remover finishes")
    eq(fx.g.HasTimerBlock(fx.g.CurrentRun), false, "23c-rev: timer block released after PlayInteractAnimation remover finishes")
    eq(tryWalk(1).accepted, true, "23c-rev: Seat 1 walks freely")

    -- Guest solo control (r24_guest_solo)
    fx.g.thread(function() game:InSeatContext(2, fx.g.PlayInteractAnimation, 9766) end)
    stepFrames(12)
    eq(tryWalk(2).accepted, false, "23c-solo: Seat 2 protected during solo animation")
    eq(fx.g.HasTimerBlock(fx.g.CurrentRun), true, "23c-solo: solo animation holds run timer")
    stepFrames(48)
    eq(tryWalk(2).accepted, true, "23c-solo: Seat 2 walks after solo animation ends")
    eq(fx.g.HasTimerBlock(fx.g.CurrentRun), false, "23c-solo: run timer cleared after solo animation")
  end

  -- 23d. Major #4 (r24_boon_ui_error, r24_ui_control + stacked UpgradeChoice preservation):
  --      OpenUpgradeChoiceMenu failing after OnScreenOpened (e.g. inside CreateBoonLootButtons)
  --      tears down ActiveScreens.UpgradeChoice, ScreenAnchors.ChoiceScreen, BoonMenuOpen invuln,
  --      UpgradeChoice freeze/timer/HUD hide, and restores CheckRoomExitsReady without clobbering
  --      a surviving UpgradeChoice on another seat.
  do
    local h1 = game:SeatHero(1)
    local h2 = game:SeatHero(2)
    local loot = { Name = "ZeusUpgrade", GodLoot = true, ObjectId = 9703, BlockTextLines = true }
    local origCreate = fx.g.CreateBoonLootButtons
    local hit, errMsg = false, nil
    fx.g.CreateBoonLootButtons = function()
      hit = true
      error("button creation failed")
    end
    fx.g.thread(function()
      local okUse
      okUse, errMsg = pcall(function()
        game:InSeatContext(1, fx.g.UseLoot, loot, {}, h1)
      end)
      eq(okUse, false, "23d: UseLoot propagated CreateBoonLootButtons error")
    end)
    stepFrames(240)
    fx.g.CreateBoonLootButtons = origCreate
    eq(hit, true, "23d: CreateBoonLootButtons fault triggered (err=" .. tostring(errMsg) .. ")")
    ok(tostring(errMsg):find("button creation failed", 1, true) ~= nil, "23d: error message preserved")
    eq(fx.g.ActiveScreens.UpgradeChoice, nil, "23d: failed menu cleared ActiveScreens.UpgradeChoice")
    eq(fx.g.ScreenAnchors.ChoiceScreen, nil, "23d: failed menu cleared ScreenAnchors.ChoiceScreen")
    eq(fx.g.CheckRoomExitsReady(room), true, "23d: CheckRoomExitsReady restored after failed menu")
    eq(tryWalk(1).accepted, true, "23d: Seat 1 walks freely after failed menu")
    eq(h1.InvulnerableFlags.BoonMenuOpen, nil, "23d: BoonMenuOpen invulnerability released")
    eq(h1.InvulnerableFlags.UseLoot, nil, "23d: UseLoot invulnerability released")
    eq(h1.InvulnerableFlags.HandleLootPickup, nil, "23d: HandleLootPickup invulnerability released")
    eq(fx.g.HasTimerBlock(fx.g.CurrentRun), false, "23d: UpgradeChoice timer block released")
    eq(fx.g.MapState.CombatUIHide.UpgradeChoice, nil, "23d: UpgradeChoice HUD hide released")

    -- Cross-seat stacked UpgradeChoice: Seat 2 keeps its live menu when Seat 1's menu fails mid-build
    local loot2 = { Name = "ZeusUpgrade", GodLoot = true, ObjectId = 9704, BlockTextLines = true }
    fx.g.thread(function()
      game:InSeatContext(2, fx.g.UseLoot, loot2, { SkipInteractAnim = true }, h2)
    end)
    stepFrames(240)
    local sc2 = assert(fx.g.ActiveScreens.UpgradeChoice)
    eq(sc2.Source.ObjectId, 9704, "23d-stack: Seat 2 UpgradeChoice opened")
    eq(h2.InvulnerableFlags.BoonMenuOpen, true, "23d-stack: Seat 2 holds BoonMenuOpen")

    local stackHit = false
    fx.g.CreateBoonLootButtons = function()
      stackHit = true
      error("seat 1 button build failed")
    end
    fx.g.thread(function()
      pcall(function()
        game:InSeatContext(1, fx.g.OpenUpgradeChoiceMenu, { Name = "ZeusUpgrade", GodLoot = true, ObjectId = 9705, BlockTextLines = true }, {})
      end)
    end)
    stepFrames(240)
    fx.g.CreateBoonLootButtons = origCreate
    eq(stackHit, true, "23d-stack: Seat 1 fault triggered while Seat 2 open")
    eq(tryWalk(1).accepted, true, "23d-stack: Seat 1 walks freely after its own menu failed")
    eq(h1.InvulnerableFlags.BoonMenuOpen, nil, "23d-stack: Seat 1 BoonMenuOpen cleared")
    eq(fx.g.ActiveScreens.UpgradeChoice, sc2, "23d-stack: Seat 2 surviving UpgradeChoice preserved")
    eq(fx.g.ScreenAnchors.ChoiceScreen, sc2, "23d-stack: Seat 2 surviving ChoiceScreen preserved")
    eq(h2.InvulnerableFlags.BoonMenuOpen, true, "23d-stack: Seat 2 BoonMenuOpen preserved")
    eq(fx.g.HasTimerBlock(fx.g.CurrentRun), true, "23d-stack: Seat 2 UpgradeChoice timer block preserved")

    -- Close Seat 2's surviving menu cleanly
    fx.g.thread(function()
      game:InSeatContext(2, fx.g.CloseUpgradeChoiceScreen, sc2, { LootData = {} })
      sc2.KeepOpen = false
      fx.g.notifyExistingWaiters("ScreenInputUpgradeChoice")
    end)
    stepFrames(240)
    eq(fx.g.ActiveScreens.UpgradeChoice, nil, "23d-stack: Seat 2 menu closed cleanly")
    eq(h2.InvulnerableFlags.BoonMenuOpen, nil, "23d-stack: Seat 2 BoonMenuOpen released")
    eq(tryWalk(2).accepted, true, "23d-stack: Seat 2 walks freely after close")

    -- Same-seat close-then-fail stacked UpgradeChoice: sc1 opens on Seat 1, sc2 starts on Seat 1,
    -- sc1 closes first (preserving BoonMenuOpen/freeze/timer/HUD for sc2), then sc2 fails in
    -- CreateBoonLootButtons -> Seat 1 MUST still unwind all 4 cleanly (not misclassified as external).
    fx.g.thread(function()
      game:InSeatContext(1, fx.g.UseLoot, { Name = "ZeusUpgrade", GodLoot = true, ObjectId = 9707, BlockTextLines = true }, { SkipInteractAnim = true }, h1)
    end)
    stepFrames(240)
    local sc1Stack = assert(fx.g.ActiveScreens.UpgradeChoice)
    eq(sc1Stack.Source.ObjectId, 9707, "23d-closefail: sc1 opened on Seat 1")
    local closeFailHit = false
    fx.g.CreateBoonLootButtons = function()
      closeFailHit = true
      error("sc2 button build failed")
    end
    fx.g.thread(function()
      pcall(function()
        game:InSeatContext(1, fx.g.OpenUpgradeChoiceMenu, { Name = "ZeusUpgrade", GodLoot = true, ObjectId = 9708, BlockTextLines = true }, {})
      end)
    end)
    stepFrames(5)
    fx.g.thread(function()
      game:InSeatContext(1, fx.g.CloseUpgradeChoiceScreen, sc1Stack, { LootData = {} })
      sc1Stack.KeepOpen = false
      fx.g.notifyExistingWaiters("ScreenInputUpgradeChoice")
    end)
    stepFrames(240)
    fx.g.CreateBoonLootButtons = origCreate
    eq(closeFailHit, true, "23d-closefail: sc2 fault triggered after sc1 closed")
    eq(fx.g.ActiveScreens.UpgradeChoice, nil, "23d-closefail: ActiveScreens.UpgradeChoice cleared")
    eq(fx.g.ScreenAnchors.ChoiceScreen, nil, "23d-closefail: ScreenAnchors.ChoiceScreen cleared")
    eq(h1.InvulnerableFlags.BoonMenuOpen, nil, "23d-closefail: BoonMenuOpen released when last stacked menu failed")
    eq(fx.g.HasTimerBlock(fx.g.CurrentRun), false, "23d-closefail: UpgradeChoice timer block released")
    eq(fx.g.MapState.CombatUIHide.UpgradeChoice, nil, "23d-closefail: UpgradeChoice HUD hide released")
    eq(tryWalk(1).accepted, true, "23d-closefail: Seat 1 walks freely after stacked close-then-fail")

    -- Normal control (r24_ui_control)
    local doneCtrl = false
    fx.g.thread(function()
      game:InSeatContext(1, fx.g.UseLoot, { Name = "ZeusUpgrade", GodLoot = true, ObjectId = 9706, BlockTextLines = true }, {}, h1)
      doneCtrl = true
    end)
    stepFrames(240)
    local scCtrl = assert(fx.g.ActiveScreens.UpgradeChoice)
    fx.g.thread(function()
      game:InSeatContext(1, fx.g.CloseUpgradeChoiceScreen, scCtrl, { LootData = {} })
      scCtrl.KeepOpen = false
      fx.g.notifyExistingWaiters("ScreenInputUpgradeChoice")
    end)
    stepFrames(240)
    eq(doneCtrl, true, "23d-ctrl: normal UseLoot completed")
    eq(fx.g.ActiveScreens.UpgradeChoice, nil, "23d-ctrl: ActiveScreens.UpgradeChoice cleared")
    eq(fx.g.CheckRoomExitsReady(room), true, "23d-ctrl: CheckRoomExitsReady == true")
    eq(tryWalk(1).accepted, true, "23d-ctrl: Seat 1 walks freely")
    eq(h1.InvulnerableFlags.BoonMenuOpen, nil, "23d-ctrl: BoonMenuOpen released")
  end
end)

-- ============================================================================
-- Test 24: Astra R25 Closure — PickupWeaponKit Outer Hook & Stale Abort,
--          Stale Boon STALE_ROOM_ABORT Propagation, Closed-Boon Interleave &
--          Fault-Tolerant SetWeaponProperty Teardown
-- ============================================================================
runTest("24. Astra R25 Closure: PickupWeaponKit outer hook & stale abort, stale boon PostPickupFunctionName abort, closed-boon teardown & throwing SetWeaponProperty recovery", function()
  local fx = makeEnv()
  local Session = fx.env.import("protocol/session.lua")
  local Game = fx.env.import("hack/game.lua")
  local Server = fx.env.import("authority/server.lua")
  local SeatContext = fx.env.import("hack/seat_context.lua")
  local Messages = fx.env.import("protocol/messages.lua")
  local NetBudget = fx.env.import("protocol/net_budget.lua")
  local SteamTransport = fx.env.import("net/steam_transport.lua")
  local BinWire = fx.env.import("protocol/bin_wire.lua")

  local function empty() end
  fx.g.SessionMapState.PlayerMoveBlocks = {}
  fx.g.SessionMapState.PlayerControlBlocks = {}
  fx.g.SessionMapState.AllTalentsInvested = false
  fx.g.SessionMapState.WeaponsDisabled = false
  fx.g.SessionMapState.ElapsedTimeMultiplierIgnores = {}
  fx.g.SessionMapState.PresentationQueue = {}
  fx.g.FrameState = {}
  fx.g.ActiveScreenOrder = {}
  fx.g.GamepadCursorRequests = {}
  fx.g.GamepadNavigationDefaults = {
    "FreeFormSelectStepDistance",
    "FreeFormSelectWrapY",
    "ExclusiveInteractGroup",
  }
  fx.g.GameState.ScreensViewed = {}
  fx.g.GameState.ItemInteractions = {}
  fx.g.GameState.Resources = { Money = 500 }
  fx.g.GameState.TotalTime = 0
  fx.g.GameState.GameplayTime = 0
  fx.g.GameState.WeaponsUnlocked = {}
  fx.g.GameState.WeaponsTouched = {}
  fx.g.CurrentRun.ScreenViewRecord = {}
  fx.g.CurrentRun.ConsumableRecord = {}
  fx.g.CurrentRun.WeaponsUnlocked = {}
  fx.g.CurrentRun.TotalTime = 0
  fx.g.CurrentRun.GameplayTime = 0
  fx.g.CurrentRun.BiomeTime = 65
  fx.g.CurrentRun.ActiveBiomeTimer = false
  fx.g.IsBiomeTimerPaused = function() return false end
  fx.g.CurrentRun.ActiveBounty = nil
  fx.g.CurrentRun.BlockTimerFlags = {}
  fx.g.CurrentRun.CurrentRoom.ActiveEncounters = {}
  fx.g.CurrentRun.CurrentRoom.ExitsUnlocked = false
  fx.g.CurrentRun.Hero.HeroTraitValuesCache = {}
  fx.g.CurrentRun.Hero.ImmuneToForceFlags = {}
  fx.g.CurrentRun.Hero.InvulnerableFlags = {}
  fx.g.CurrentRun.Hero.UntargetableFlags = {}
  fx.g.CurrentRun.Hero.Weapons = {}
  fx.g.UIData = { TalentMenuId = "TalentMenu", SpellMenuId = "SpellMenu", BoonMenuId = "BoonMenu", ZeroMouseFlags = {} }
  fx.g.ConfigOptionCache = { HUDOpacity = 1, ShowUIAnimations = true }
  fx.g.GlobalVoiceLines = {}
  fx.g.WeaponSets = {
    HeroAllWeapons = {},
    HeroPrimaryWeapons = {},
    HeroSecondaryWeapons = {},
    HeroWeaponSets = { WeaponStaffSwing = {} },
  }
  fx.g.WeaponSetLookups = { HeroSecondaryWeaponsLinked = {} }
  fx.g.ScreenAnchors = {}
  fx.g.NotifyResultsTable = {}
  fx.g._events = {}
  fx.g.CombatUI = { AutoHideEnabled = false, HideThreadName = "auto" }
  fx.g.MapState.BlockTimerFlags = {}
  fx.g.MapState.EquippedWeapons = {}
  fx.g.MapState.CombatUIHide = {}
  fx.g.MapState.ObjectiveUIHide = {}
  fx.g.RoomThreadName = "RoomThread"
  fx.g.RoomData = { BaseRoom = {} }
  fx.g.GetComponentByHotkey = function() return nil end
  fx.g.HasExchangeOnLoot = function() return false end
  fx.g.HasHeroTraitValue = function() return false end
  fx.g.GetEquippedWeaponValue = function() return nil end
  fx.g.GetWeaponData = function() return {} end
  fx.g.TraitData = {
    ZeusWeaponBoon = { Name = "ZeusWeaponBoon", Slot = "Melee", Icon = "IconZeus" },
  }
  fx.g.LootData = {
    ZeusUpgrade = {
      Name = "ZeusUpgrade", GodLoot = true,
      Traits = { "ZeusWeaponBoon" },
      UpgradeOptions = { { ItemName = "ZeusWeaponBoon", Type = "Trait", Rarity = "Common" } },
    },
  }
  fx.g.Color = { Transparent = { 0, 0, 0, 0 } }
  fx.g.ScreenCenterNativeOffsetX = 0
  fx.g.ScreenCenterNativeOffsetY = 0
  fx.g.DefaultControlGroups = { "Move", "Attack1", "Attack2", "Attack3", "Rush", "Use", "Shout" }
  fx.g.AllCombatControls = { "Attack1", "Attack2", "Attack3", "Rush", "Use", "Shout" }
  fx.g.MoveControls = { "Move" }

  local activeInputBlocks = {}
  local configState = {}
  for _, name in ipairs({
    "SetInvulnerable", "SetVulnerable", "Damage", "Shake", "StopSound",
    "SetThreadWait", "AdjustFullscreenBloom", "AdjustColorGrading", "DrawScreenRelative",
    "ShakeScreen", "GetNarrativeDataValue", "GetRandomEligibleTextLines",
    "GenericScreenCloseFinishedPresentation", "NotifyOnInteractOrControlPressed",
    "UpdateTimerDependentTraits", "RandomSynchronize",
    "DebugPrint", "HideAllUseButtons", "ShowAllUseButtons", "GenericScreenOpenStartPresentation",
    "GenericScreenClosePresentation", "StartHideAfterDelayThread", "CheckQuestStatus",
    "HideTopMenuScreenTooltips", "ModifyTextBox", "ClearUseTarget", "InvalidateCheckpoint",
    "AltAspectRatioFramesShow", "AltAspectRatioFramesHide", "LoadVoiceBanks",
    "SetAlpha", "RemoveScreenEdgeIndicator", "RecordConsumableItem", "SetAnimation",
    "SetThingProperty", "UseableOn", "ToggleControl", "SetPlayerPhasing",
    "SetPlayerUnphasing", "CreateTextBox", "CreateTextBoxWithFormat", "SetInteractProperty",
    "AttachLua", "TeleportCursor", "CreateAnimation", "SetTraitTextData", "killTaggedThreads",
    "CheckObjectiveSet", "UseHeroTraitsWithValue", "AngleTowardTarget", "GodLootPickupPresentation",
    "HandleCharonPurchase", "UpdateTraitSummary", "HideTraitUI", "HideMoneyUI", "HideRerollUI",
    "HideResourceUIs", "HideManaMeter", "HideHealthUI", "HideAmmoUI", "HideDaggerUI",
    "HideAxeUI", "HideLobUI", "HideSuitUI", "HideStaffUI", "HideTorchUI",
    "ShowManaMeter", "ShowAmmoUI", "ShowAxeUI", "ShowDaggerUI", "ShowStaffUI", "ShowTorchUI",
    "ShowSuitUI", "ShowLobUI", "ShowHealthUI", "ShowTraitUI",
    "ShowResourceUIs", "ShowObjectivesUI", "HideAfterDelay", "SetUnitProperty", "SetScale",
    "Flash", "StopAnimation", "SetWeaponProperty", "RemoveFromGroup", "AddToGroup",
    "SetColor", "Move", "Stop", "Halt", "EndAutoLock", "ToggleMove", "UpdateRerollUI",
    "SetPlayerVulnerablePresentation", "DestroyTextBox",
    "draw", "DoRumble", "DestroyOnDelay", "RecordUse", "RefillMana",
    "MarkObjectiveComplete", "SetAdvancedTooltipMixing",
    "ShowGunUI", "HideGunUI", "HideObjectivesUI", "HideRunIntro", "HideCombatUIThread",
    "ToggleCombatControl", "TogglePlayerMove", "CreateScreenFromData",
    "UpdateHeroTraitDictionary", "ShowTraitTrayScreen", "PlayTextLines",
    "PlaySound", "PlayVoiceLines", "CannotUseDoorPresentation",
    "DeferredCombatPresentation", "DeferredUIScripts", "DeferredAudioScripts",
    "UpgradeChoiceScreenOpenStartPresentation", "CreateBoonLootButtons",
    "UpgradeChoiceScreenCloseStartPresentation", "UpgradeChoiceScreenCloseFinishedPresentation",
    "CheckCodexUnlock",
    "ClearObjectives", "EndRamWeapons", "IsWeaponUntouched", "UnequipWeaponUpgrade",
    "EquipPlayerWeapon", "EquipWeaponUpgrade", "SelectCodexEntry", "RunEventsGeneric",
    "UpdateWeaponKits", "SpawnSkelly", "SetWeaponKitUseText", "RefreshUseButton",
    "HasAnyAspectUnlocked", "CheckAutoObjectiveSets", "CheckAutoObjectives",
    "EquipWeapon", "UnequipWeapon", "RemoveTableValues", "RemoveTrait",
    "IsBonusUnusedWeapon", "HandleWeaponAnimSwaps", "EquipPlayerWeaponPresentation",
    "CheckWeaponUpgradeAchievements", "OrderAndApplyPropertyChanges",
    "StopSecretMusicTheme", "StopStatusAnimation",
  }) do
    if fx.g[name] == nil then fx.g[name] = empty end
  end
  fx.g.ConcatTableValues = function(t, src)
    for _, v in ipairs(src or {}) do t[#t + 1] = v end
  end
  fx.g.ToLookup = function(values)
    local t = {}
    for _, v in ipairs(values) do t[v] = true end
    return t
  end
  fx.g.OverwriteTableKeys = function(t, k)
    for n, v in pairs(k) do t[n] = v end
  end
  fx.g.SetConfigOption = function(a)
    if type(a) == "table" and a.Name ~= nil then configState[a.Name] = a.Value end
  end
  fx.g.SpawnObstacle = function() return 743 end
  fx.g.CreateScreenObstacle = function() return 744 end
  fx.g.AddInputBlock = function(a)
    if type(a) == "table" and a.Name then activeInputBlocks[a.Name] = true end
  end
  fx.g.RemoveInputBlock = function(a)
    if type(a) == "table" and a.Name then activeInputBlocks[a.Name] = nil end
  end
  fx.g.IsInputAllowed = function() return next(activeInputBlocks) == nil end
  fx.g.GetConfigOptionValue = function() return false end
  fx.g.HeroHasTrait = function() return false end
  fx.g.HasActiveQuestForName = function() return false end
  fx.g.HasRoomRequiredObject = function() return false end
  fx.g.UnlockRoomExits = function(_, targetRoom)
    if type(targetRoom) == "table" then targetRoom.ExitsUnlocked = true end
  end
  fx.g.TableClear = function(t) if type(t) == "table" then for k in pairs(t) do t[k] = nil end end end
  fx.g.TableLength = function(t)
    local n = 0
    if type(t) == "table" then for _ in pairs(t) do n = n + 1 end end
    return n
  end
  fx.g.RemoveFirstIndexValue = function(t)
    if type(t) == "table" and #t > 0 then return table.remove(t, 1) end
    return nil
  end
  fx.g.RemoveValueAndCollapse = function(t, val)
    if type(t) ~= "table" then return false end
    for i = #t, 1, -1 do
      if t[i] == val then table.remove(t, i); return true end
    end
    return false
  end
  fx.g.Contains = function(t, val)
    if type(t) ~= "table" then return false end
    for _, v in pairs(t) do if v == val then return true end end
    return false
  end
  fx.g.GetAllIds = function(comps)
    local ids = {}
    if type(comps) == "table" then
      for _, v in pairs(comps) do
        if type(v) == "table" and type(v.Id) == "number" then ids[#ids + 1] = v.Id end
      end
    end
    return ids
  end
  fx.g.ScreenData = {
    UpgradeChoice = {
      Name = "UpgradeChoice",
      BlockExitsReady = true,
      Components = { ShopBackgroundGradient = { Id = 24781 }, TitleText = { Id = 24782 } },
      ComponentData = { OlympusBackground = {} },
      GamepadNavigation = {},
    },
  }

  local retailEnv = setmetatable({}, {
    __index = function(_, k)
      local v = fx.g[k]
      if v ~= nil then return v end
      return _G[k]
    end,
    __newindex = function(_, k, v) fx.g[k] = v end,
  })
  for _, entry in ipairs({
    { "HUDLogic.lua", "UnblockCombatUI" },
    { "HUDLogic.lua", "ShowCombatUI" },
    { "HUDLogic.lua", "HideCombatUI" },
    { "UILogic.lua", "AreScreensActive" },
    { "UILogic.lua", "OnScreenOpened" },
    { "UILogic.lua", "IsScreenOpen" },
    { "UILogic.lua", "GetTopScreen" },
    { "UILogic.lua", "GetComponentById" },
    { "UILogic.lua", "OnScreenCloseStarted" },
    { "UILogic.lua", "OnScreenCloseFinished" },
    { "UILogic.lua", "HandleScreenInput" },
    { "UILogic.lua", "CloseScreen" },
    { "UILogic.lua", "EnableGamepadCursor" },
    { "UILogic.lua", "DisableGamepadCursor" },
    { "UILogic.lua", "ZeroMouseTether" },
    { "UILogic.lua", "UnzeroMouseTether" },
    { "UILogic.lua", "SetGamepadNavigation" },
    { "UILogic.lua", "FreezePlayerUnit" },
    { "UILogic.lua", "UnfreezePlayerUnit" },
    { "InteractLogic.lua", "ClearCombatControlBlock" },
    { "InteractLogic.lua", "ToggleCombatControl" },
    { "InteractLogic.lua", "TogglePlayerMove" },
    { "InteractLogic.lua", "AddControlBlock" },
    { "InteractLogic.lua", "RemoveControlBlock" },
    { "InteractLogic.lua", "AddInteractBlock" },
    { "InteractLogic.lua", "RemoveInteractBlock" },
    { "InteractLogic.lua", "GetGenusName" },
    { "InteractLogic.lua", "UseLoot" },
    { "InteractLogic.lua", "HandleLootPickup" },
    { "InteractPresentation.lua", "PlayInteractAnimation" },
    { "InteractPresentation.lua", "RemoveInteractAnimationInputBlock" },
    { "UpgradeChoiceLogic.lua", "OpenUpgradeChoiceMenu" },
    { "UpgradeChoiceLogic.lua", "CloseUpgradeChoiceScreen" },
    { "ResourceLogic.lua", "HasResourceCost" },
    { "RunLogic.lua", "AddTimerBlock" },
    { "RunLogic.lua", "RemoveTimerBlock" },
    { "RunLogic.lua", "HasTimerBlock" },
    { "RoomLogic.lua", "CheckRoomExitsReady" },
    { "CombatLogic.lua", "SetPlayerInvulnerable" },
    { "CombatLogic.lua", "SetPlayerVulnerable" },
    { "CombatLogic.lua", "AddPlayerImmuneToForce" },
    { "CombatLogic.lua", "RemovePlayerImmuneToForce" },
    { "EventPresentation.lua", "LootPickupPresentation" },
    { "RoomPresentation.lua", "BoonInteractPresentation" },
    { "EncounterPresentation.lua", "ArtemisExitPresentation" },
  }) do
    loadRetailFunction(entry[1], entry[2], retailEnv)
  end

  local mainFile = assert(io.open(SCRIPTS_DIR .. "/Main.lua", "r"))
  local mainSrc = mainFile:read("*a")
  mainFile:close()
  assert(load(mainSrc:sub(1, assert(mainSrc:find("function draw(", 1, true)) - 1), "retail-main-scheduler", "t", retailEnv))()
  loadRetailFunction("Main.lua", "LoadMap", retailEnv)
  fx.g.thread(function() end)

  local session = Session.new("serve", 4)
  local game = Game.new(session)
  game.map = "F_Combat01"
  game.roomSerial = 1
  game.roomLoad = {
    room = fx.g.CurrentRun.CurrentRoom, name = "F_Combat01", generation = 1,
    mapState = fx.g.SessionMapState, run = fx.g.CurrentRun, encounters = {}, encounterSerial = 0, id = 1,
  }
  game:InstallHooks()
  assert(SeatContext.install(game:SeatContext(), fx.g))

  local now = 10.0
  local clock = function() return now end
  local pipe = makeSteamPipe()
  local server = assert(Server.liveSteam(pipe.serverApi, 0, game, clock))
  local _, c1 = pipe.connectClient("76561198000999251", SteamTransport, clock)
  c1:send(Messages.hello("Alice", nil, 2, nil, BinWire.VERSION)); c1:flush()
  local _, c2 = pipe.connectClient("76561198000999252", SteamTransport, clock)
  c2:send(Messages.hello("Bob", nil, 2, nil, BinWire.VERSION)); c2:flush()
  server:step(); c1:drain(); c2:drain()
  local guestHero = deepCopy(game:SeatHero(1))
  guestHero.ObjectId = 202
  fx.registerGuestHero(game, 2, guestHero, 110, 200)
  game:RefreshSeatContext()
  assert(game:SeatHero(2) == guestHero)

  local room = fx.g.CurrentRun.CurrentRoom
  fx.g.LoadMapInternal = function(a)
    fx.g.SessionState.MapLoads = fx.g.SessionState.MapLoads + 1
    fx.g.SessionMapState = deepCopy(fx.g.SessionMapState)
    fx.g.CurrentRun.CurrentRoom = deepCopy(room)
    room = fx.g.CurrentRun.CurrentRoom
    fx.g.ActiveScreens = {}
    fx.g.ActiveScreenOrder = {}
    fx.g.ScreenAnchors = {}
    fx.g.MapState.CombatUIHide = {}
    fx.g.MapState.ObjectiveUIHide = {}
    fx.g.MapState.BlockTimerFlags = {}
    fx.g.CurrentRun.Hero.InvulnerableFlags = {}
    fx.g.CurrentRun.Hero.ImmuneToForceFlags = {}
    fx.g.CurrentRun.Hero.UntargetableFlags = {}
    guestHero.InvulnerableFlags = {}
    guestHero.ImmuneToForceFlags = {}
    guestHero.UntargetableFlags = {}
    room.Name = a.Name
    room.ExitsUnlocked = false
    fx.registerGuestHero(game, 2, guestHero, 110, 200)
    game:OnMap(room.Name)
    game:RefreshSeatContext()
  end

  local simFrame = 0
  local function stepFrames(count)
    for _ = 1, count do
      simFrame = simFrame + 1
      fx.g.update(simFrame / 60, simFrame / 60)
    end
  end
  local function sendEnv(seatId)
    local adj = server:ensureAdjudicate()
    local st = assert(adj:getSeat(seatId))
    return Messages.env(seatId, st.seatGen, adj.roomInst, st.tpEpoch, server.tick, now)
  end
  local function tryWalk(seatId)
    now = now + NetBudget.SIM_DT; server:step()
    local adj = server:ensureAdjudicate()
    local st = assert(adj:getSeat(seatId))
    return adj:handlePose(Messages.ePose(sendEnv(seatId), {
      x = st.pose.x + adj.poseBaseTol + 1, y = st.pose.y, z = 0,
      vx = 0, vy = 0, vz = 0, aimAngle = 0, mode = "walk", ackSnapTick = 0,
    }), server.tick + 1)
  end
  local function heldBlock(seatId, flag)
    local b = game:SeatStockBlocks(seatId)
    return b and b.reasons["stock:" .. flag] or nil
  end

  -- 24a. Blocker #1 (r25_early_load): early LoadMap at frame 4 while BOTH PickupWeaponKit
  --      and MelinoeInteractEquip are held unwinds both blocks in BOTH unhooked dynamic-load
  --      order and hooked retail order, plus error unwind & multi-seat isolation.
  do
    for _, e in ipairs({
      { "InteractLogic.lua", "UseWeaponKit" },
      { "InteractLogic.lua", "PickupWeaponKit" },
      { "InteractPresentation.lua", "PickupWeaponKitInteractPresentation" },
    }) do
      loadRetailFunction(e[1], e[2], retailEnv)
    end

    -- Dynamic unhooked order (matches r25_early_load.lua directly)
    local equippedIn = nil
    local savedEquip = fx.g.EquipPlayerWeapon
    fx.g.EquipPlayerWeapon = function() equippedIn = room.Name end
    fx.g.thread(function()
      game:InSeatContext(1, fx.g.UseWeaponKit, { ObjectId = 9850, Name = "WeaponStaffSwing" }, {}, game:SeatHero(1))
    end)
    stepFrames(4)
    eq(heldBlock(1, "PickupWeaponKit"), true, "24a-dyn: PickupWeaponKit held at frame 4")
    eq(heldBlock(1, "MelinoeInteractEquip"), true, "24a-dyn: MelinoeInteractEquip held at frame 4")
    fx.g.thread(fx.g.LoadMap, { Name = "F_Combat02" })
    stepFrames(240)
    eq(heldBlock(1, "PickupWeaponKit"), nil, "24a-dyn: PickupWeaponKit released on early LoadMap")
    eq(heldBlock(1, "MelinoeInteractEquip"), nil, "24a-dyn: MelinoeInteractEquip released on early LoadMap")
    eq(tryWalk(1).accepted, true, "24a-dyn: owner walks after early LoadMap")
    eq(equippedIn, nil, "24a-dyn: old swap never calls EquipPlayerWeapon in destination")
    fx.g.EquipPlayerWeapon = savedEquip

    -- Now load real retail EquipPlayerWeapon and reinstall hooks (real retail order)
    loadRetailFunction("CombatLogic.lua", "EquipPlayerWeapon", retailEnv)
    game:InstallHooks()

    -- Hooked retail order: early LoadMap at frame 4 AND at frame 1 (pre-presentation wait(0.02))
    fx.g.GameState.PrimaryWeaponName = "WeaponAxe"
    game:SeatHero(1).Weapons = { WeaponAxe = true }
    fx.g.thread(function()
      game:InSeatContext(1, fx.g.UseWeaponKit, { ObjectId = 9851, Name = "WeaponStaffSwing" }, {}, game:SeatHero(1))
    end)
    stepFrames(4)
    eq(heldBlock(1, "PickupWeaponKit"), true, "24a-hook: PickupWeaponKit held at frame 4")
    eq(heldBlock(1, "MelinoeInteractEquip"), true, "24a-hook: MelinoeInteractEquip held at frame 4")
    fx.g.thread(fx.g.LoadMap, { Name = "F_Combat03" })
    stepFrames(240)
    eq(heldBlock(1, "PickupWeaponKit"), nil, "24a-hook: PickupWeaponKit released on early LoadMap")
    eq(heldBlock(1, "MelinoeInteractEquip"), nil, "24a-hook: MelinoeInteractEquip released on early LoadMap")
    eq(tryWalk(1).accepted, true, "24a-hook: owner walks after hooked early LoadMap")
    eq(fx.g.GameState.PrimaryWeaponName, "WeaponAxe", "24a-hook: LoadMap preserved WeaponAxe")

    -- Frame 1 pre-presentation LoadMap (only PickupWeaponKit held)
    fx.g.thread(function()
      game:InSeatContext(1, fx.g.UseWeaponKit, { ObjectId = 9852, Name = "WeaponStaffSwing" }, {}, game:SeatHero(1))
    end)
    eq(heldBlock(1, "PickupWeaponKit"), true, "24a-f1: PickupWeaponKit held before presentation")
    fx.g.thread(fx.g.LoadMap, { Name = "F_Combat04" })
    stepFrames(240)
    eq(heldBlock(1, "PickupWeaponKit"), nil, "24a-f1: PickupWeaponKit released on frame-1 LoadMap")
    eq(tryWalk(1).accepted, true, "24a-f1: owner walks after frame-1 LoadMap")

    -- Fault inside PickupWeaponKit releases PickupWeaponKit block immediately without leaking
    local origClear = fx.g.ClearObjectives
    local kitErr = nil
    fx.g.ClearObjectives = function()
      fx.g.ClearObjectives = origClear
      error("clear objectives boom")
    end
    fx.g.thread(function()
      local okKit
      okKit, kitErr = pcall(function()
        game:InSeatContext(1, fx.g.PickupWeaponKit, { ObjectId = 9853, Name = "WeaponStaffSwing" }, {})
      end)
      eq(okKit, false, "24a-err: PickupWeaponKit error propagated")
    end)
    ok(tostring(kitErr):find("clear objectives boom", 1, true) ~= nil, "24a-err: original error preserved")
    eq(heldBlock(1, "PickupWeaponKit"), nil, "24a-err: PickupWeaponKit input block released on error")
    eq(tryWalk(1).accepted, true, "24a-err: Seat 1 walks after PickupWeaponKit error")
  end

  -- 24b. Major #2 (r25_equip_complete, r25_equip_cancel + pre-EquipPlayerWeapon wait):
  --      Direct LoadMapInternal at frame 4 (during PickupWeaponKitInteractPresentation) OR
  --      right before EquipPlayerWeapon aborts cleanly via STALE_ROOM_ABORT so destination
  --      weapon selection is NEVER overwritten.
  do
    local ok1, err1
    fx.g.GameState.PrimaryWeaponName = nil
    game:SeatHero(1).Weapons = {}
    fx.g.thread(function()
      ok1, err1 = pcall(function()
        game:InSeatContext(1, fx.g.UseWeaponKit, { ObjectId = 9854, Name = "WeaponStaffSwing" }, {}, game:SeatHero(1))
      end)
    end)
    stepFrames(4)
    eq(heldBlock(1, "PickupWeaponKit"), true, "24b: PickupWeaponKit held at frame 4")
    eq(heldBlock(1, "MelinoeInteractEquip"), true, "24b: MelinoeInteractEquip held at frame 4")
    fx.g.LoadMapInternal({ Name = "F_Combat05" })
    fx.g.CheckRoomExitsReady(room)
    fx.g.GameState.PrimaryWeaponName = "WeaponAxe"
    game:SeatHero(1).Weapons = { WeaponAxe = true }
    stepFrames(240)
    eq(ok1, true, "24b: stale UseWeaponKit aborted cleanly without uncaught error: " .. tostring(err1))
    eq(fx.g.GameState.PrimaryWeaponName, "WeaponAxe", "24b: destination WeaponAxe survives old swap")
    eq(game:SeatHero(1).Weapons.WeaponStaffSwing, nil, "24b: old WeaponStaffSwing never added to destination hero")
    eq(heldBlock(1, "PickupWeaponKit"), nil, "24b: PickupWeaponKit released")
    eq(heldBlock(1, "MelinoeInteractEquip"), nil, "24b: MelinoeInteractEquip released")
    eq(tryWalk(1).accepted, true, "24b: Seat 1 walks freely in destination")

    -- Direct LoadMapInternal during post-presentation wait(0.02) right before EquipPlayerWeapon
    local ok2, err2
    game:SeatHero(1).Weapons = {}
    fx.g.thread(function()
      ok2, err2 = pcall(function()
        game:InSeatContext(1, fx.g.UseWeaponKit, { ObjectId = 9855, Name = "WeaponStaffSwing" }, {}, game:SeatHero(1))
      end)
    end)
    -- Advance until PickupWeaponKitInteractPresentation finishes (~9 frames) while PickupWeaponKit still waits before EquipPlayerWeapon
    stepFrames(9)
    eq(game:SeatHero(1).Weapons.WeaponStaffSwing, nil, "24b-pre-equip: EquipPlayerWeapon has not fired yet")
    fx.g.LoadMapInternal({ Name = "F_Combat06" })
    fx.g.GameState.PrimaryWeaponName = "WeaponAxe"
    game:SeatHero(1).Weapons = { WeaponAxe = true }
    stepFrames(240)
    eq(ok2, true, "24b-pre-equip: stale EquipPlayerWeapon aborted cleanly: " .. tostring(err2))
    eq(fx.g.GameState.PrimaryWeaponName, "WeaponAxe", "24b-pre-equip: destination WeaponAxe preserved")
    eq(game:SeatHero(1).Weapons.WeaponStaffSwing, nil, "24b-pre-equip: old WeaponStaffSwing never equipped")
    eq(tryWalk(1).accepted, true, "24b-pre-equip: Seat 1 walks freely")

    -- Normal same-room completion control still equips WeaponStaffSwing cleanly
    local okCtrl, errCtrl
    game:SeatHero(1).Weapons = {}
    fx.g.thread(function()
      okCtrl, errCtrl = pcall(function()
        game:InSeatContext(1, fx.g.UseWeaponKit, { ObjectId = 9856, Name = "WeaponStaffSwing" }, {}, game:SeatHero(1))
      end)
    end)
    stepFrames(240)
    eq(okCtrl, true, "24b-ctrl: normal UseWeaponKit succeeded: " .. tostring(errCtrl))
    eq(fx.g.GameState.PrimaryWeaponName, "WeaponStaffSwing", "24b-ctrl: WeaponStaffSwing equipped in same room")
    eq(game:SeatHero(1).Weapons.WeaponStaffSwing, true, "24b-ctrl: Hero.Weapons.WeaponStaffSwing == true")
    eq(heldBlock(1, "PickupWeaponKit"), nil, "24b-ctrl: PickupWeaponKit cleared")
    eq(heldBlock(1, "MelinoeInteractEquip"), nil, "24b-ctrl: MelinoeInteractEquip cleared")
    eq(tryWalk(1).accepted, true, "24b-ctrl: Seat 1 walks freely after normal swap")
  end

  -- 24c. Major #3 (r25_artemis, r25_artemis_control + same-room normal control):
  --      Abandoned Artemis UseLoot menu across direct LoadMapInternal propagates
  --      STALE_ROOM_ABORT out of SeatUseOpenUpgradeChoiceMenu into HandleLootPickup/UseLoot
  --      so PostPickupFunctionName="ArtemisExitPresentation" NEVER runs in destination.
  do
    local fadedIn = nil
    local origSetAlpha = fx.g.SetAlpha
    fx.g.SetAlpha = function(a, ...)
      if type(a) == "table" and a.Id == 9863 and a.Fraction == 0 then
        fadedIn = room.Name
      end
      return origSetAlpha(a, ...)
    end
    local origCall = fx.g.CallFunctionName
    fx.g.CallFunctionName = function(name, ...)
      if name == "ArtemisExitPresentation" then
        return fx.g.ArtemisExitPresentation(...)
      end
      return origCall(name, ...)
    end

    room.Encounter = { ArtemisId = 9863 }
    local artemis = {
      Name = "NPC_Artemis_Field_01", ObjectId = 9863, TreatAsGodLootByShops = true,
      BlockTextLines = true, PostPickupFunctionName = "ArtemisExitPresentation",
      PostPickupFunctionArgs = { WaitTime = 3.5 },
    }
    local okArt, errArt
    fx.g.thread(function()
      okArt, errArt = pcall(function()
        game:InSeatContext(1, fx.g.UseLoot, artemis, {
          SkipInteractAnim = true, SkipSound = true, SkipBoonInteractPresentation = true,
          PackageName = "NPC_Artemis_Field_01", PreserveContextArt = true,
        }, game:SeatHero(1))
      end)
    end)
    stepFrames(240)
    ok(fx.g.ActiveScreens.UpgradeChoice ~= nil, "24c: Artemis UpgradeChoice opened")
    fx.g.LoadMapInternal({ Name = "F_Combat07" })
    fx.g.CheckRoomExitsReady(room)
    fx.g.notifyExistingWaiters("ScreenInputUpgradeChoice")
    stepFrames(440)
    eq(okArt, true, "24c: stale Artemis UseLoot unwound cleanly without error: " .. tostring(errArt))
    eq(fadedIn, nil, "24c: abandoned Artemis never ran ArtemisExitPresentation in destination")
    eq(artemis.Mute, nil, "24c: abandoned Artemis source was never muted in destination")
    eq(tryWalk(1).accepted, true, "24c: Seat 1 walks freely in destination")

    -- Same-room normal close control: ArtemisExitPresentation DOES run in same room
    local artCtrl = {
      Name = "NPC_Artemis_Field_01", ObjectId = 9863, TreatAsGodLootByShops = true,
      BlockTextLines = true, PostPickupFunctionName = "ArtemisExitPresentation",
      PostPickupFunctionArgs = { WaitTime = 0.05 },
    }
    fx.g.thread(function()
      game:InSeatContext(1, fx.g.UseLoot, artCtrl, {
        SkipInteractAnim = true, SkipSound = true, SkipBoonInteractPresentation = true,
      }, game:SeatHero(1))
    end)
    stepFrames(240)
    local scArt = assert(fx.g.ActiveScreens.UpgradeChoice)
    fx.g.thread(function()
      game:InSeatContext(1, fx.g.CloseUpgradeChoiceScreen, scArt, { LootData = {} })
      scArt.KeepOpen = false
      fx.g.notifyExistingWaiters("ScreenInputUpgradeChoice")
    end)
    stepFrames(240)
    eq(fadedIn, "F_Combat07", "24c-ctrl: normal same-room Artemis close ran ArtemisExitPresentation")
    eq(artCtrl.Mute, true, "24c-ctrl: normal same-room Artemis close marked source Mute")
    eq(tryWalk(1).accepted, true, "24c-ctrl: Seat 1 walks freely after normal Artemis close")

    fx.g.SetAlpha = origSetAlpha
    fx.g.CallFunctionName = origCall
  end

  -- 24d. Major #4 (r25_boon_interleave, r25_boon_control):
  --      A closed boon whose HandleScreenInput coroutine is still waiting NEVER suppresses
  --      teardown of a subsequent failed OpenUpgradeChoiceMenu on the same seat.
  do
    local h1 = game:SeatHero(1)
    local function makeLoot(id)
      return { Name = "ZeusUpgrade", ObjectId = id, GodLoot = true, BlockTextLines = true }
    end

    -- Interleaved closed-boon + failed-boon (r25_boon_interleave)
    local oldDone = false
    fx.g.thread(function()
      game:InSeatContext(1, fx.g.UseLoot, makeLoot(9870), { SkipInteractAnim = true }, h1)
      oldDone = true
    end)
    stepFrames(240)
    local sc1 = assert(fx.g.ActiveScreens.UpgradeChoice)
    local closed = false
    fx.g.thread(function()
      game:InSeatContext(1, fx.g.CloseUpgradeChoiceScreen, sc1, { LootData = {} })
      closed = true
    end)
    for _ = 1, 90 do
      stepFrames(1)
      if closed then break end
    end
    eq(closed, true, "24d: Boon 1 CloseUpgradeChoiceScreen finished")
    eq(oldDone, false, "24d: Boon 1 HandleScreenInput coroutine still waiting")
    eq(fx.g.ActiveScreens.UpgradeChoice, nil, "24d: ActiveScreens.UpgradeChoice is nil after Boon 1 close")

    local fail2 = false
    local origCreateScreen = fx.g.CreateScreenFromData
    fx.g.CreateScreenFromData = function(...)
      fx.g.CreateScreenFromData = origCreateScreen
      error("failed UI creation")
    end
    fx.g.thread(function()
      local ok2 = pcall(function()
        game:InSeatContext(1, fx.g.OpenUpgradeChoiceMenu, makeLoot(9871), {})
      end)
      fail2 = not ok2
    end)
    fx.g.notifyExistingWaiters("ScreenInputUpgradeChoice")
    stepFrames(120)
    eq(oldDone, true, "24d: Boon 1 coroutine exited after wake")
    eq(fail2, true, "24d: Boon 2 fault propagated")
    eq(fx.g.ActiveScreens.UpgradeChoice, nil, "24d: no stale UpgradeChoice screen remains")
    eq(tryWalk(1).accepted, true, "24d: Seat 1 walks after closed-boon + failed-boon interleave")
    eq(fx.g.HasTimerBlock(fx.g.CurrentRun), false, "24d: UpgradeChoice timer released")
    eq(fx.g.MapState.CombatUIHide.UpgradeChoice, nil, "24d: CombatUIHide.UpgradeChoice released")

    -- Control where Boon 1 wakes before Boon 2 starts (r25_boon_control)
    local oldDoneCtrl = false
    fx.g.thread(function()
      game:InSeatContext(1, fx.g.UseLoot, makeLoot(9872), { SkipInteractAnim = true }, h1)
      oldDoneCtrl = true
    end)
    stepFrames(240)
    local scCtrl = assert(fx.g.ActiveScreens.UpgradeChoice)
    local closedCtrl = false
    fx.g.thread(function()
      game:InSeatContext(1, fx.g.CloseUpgradeChoiceScreen, scCtrl, { LootData = {} })
      closedCtrl = true
    end)
    for _ = 1, 90 do
      stepFrames(1)
      if closedCtrl then break end
    end
    fx.g.notifyExistingWaiters("ScreenInputUpgradeChoice")
    stepFrames(60)
    eq(oldDoneCtrl, true, "24d-ctrl: Boon 1 exited before Boon 2")
    local failCtrl = false
    fx.g.CreateScreenFromData = function(...)
      fx.g.CreateScreenFromData = origCreateScreen
      error("failed UI creation control")
    end
    fx.g.thread(function()
      local okC = pcall(function()
        game:InSeatContext(1, fx.g.OpenUpgradeChoiceMenu, makeLoot(9873), {})
      end)
      failCtrl = not okC
    end)
    stepFrames(120)
    eq(failCtrl, true, "24d-ctrl: Boon 2 fault propagated")
    eq(tryWalk(1).accepted, true, "24d-ctrl: Seat 1 walks freely")
    eq(fx.g.HasTimerBlock(fx.g.CurrentRun), false, "24d-ctrl: timer released")
  end

  -- 24e. Major #5 (r25_weapon_property, r25_property_control):
  --      Throwing SetWeaponProperty during teardownFailedUpgradeChoiceMenu NEVER aborts
  --      UnfreezePlayerUnit / RemoveTimerBlock / ShowCombatUI; when restore succeeds,
  --      SetWeaponProperty(Value=true) is still invoked.
  do
    local h1 = game:SeatHero(1)
    local origSetWeapon = fx.g.SetWeaponProperty
    fx.g.WeaponSetLookups.HeroSecondaryWeaponsLinked.WeaponTest = true
    fx.g.MapState.EquippedWeapons.WeaponTest = true

    -- Both disable and restore throw (r25_weapon_property)
    fx.g.SetWeaponProperty = function(a)
      if type(a) == "table" and a.WeaponName == "WeaponTest" then
        error("weapon property unavailable")
      end
    end
    local failedBoth, errBoth = false, nil
    fx.g.thread(function()
      local okCall
      okCall, errBoth = pcall(function()
        game:InSeatContext(1, fx.g.UseLoot, { Name = "ZeusUpgrade", ObjectId = 9880, GodLoot = true, BlockTextLines = true }, {}, h1)
      end)
      failedBoth = not okCall
    end)
    stepFrames(240)
    eq(failedBoth, true, "24e: UseLoot propagated SetWeaponProperty error")
    ok(tostring(errBoth):find("weapon property unavailable", 1, true) ~= nil, "24e: original SetWeaponProperty error preserved")
    eq(fx.g.ActiveScreens.UpgradeChoice, nil, "24e: ActiveScreens.UpgradeChoice detached")
    eq(fx.g.CheckRoomExitsReady(room), true, "24e: CheckRoomExitsReady restored")
    eq(tryWalk(1).accepted, true, "24e: Seat 1 walks freely despite throwing restore SetWeaponProperty")
    eq(h1.InvulnerableFlags.BoonMenuOpen, nil, "24e: BoonMenuOpen invulnerability released")
    eq(fx.g.HasTimerBlock(fx.g.CurrentRun), false, "24e: UpgradeChoice timer released despite throwing SetWeaponProperty")
    eq(fx.g.MapState.CombatUIHide.UpgradeChoice, nil, "24e: CombatUIHide.UpgradeChoice released")

    -- Disable throws, restore succeeds (r25_property_control)
    local switches = {}
    fx.g.SetWeaponProperty = function(a)
      if type(a) == "table" and a.WeaponName == "WeaponTest" then
        switches[#switches + 1] = a.Value
        if not a.Value then
          error("weapon property unavailable")
        end
      end
    end
    local failedDisable = false
    fx.g.thread(function()
      local okCall = pcall(function()
        game:InSeatContext(1, fx.g.UseLoot, { Name = "ZeusUpgrade", ObjectId = 9881, GodLoot = true, BlockTextLines = true }, {}, h1)
      end)
      failedDisable = not okCall
    end)
    stepFrames(240)
    eq(failedDisable, true, "24e-ctrl: disable fault propagated")
    eq(switches[1], false, "24e-ctrl: disable attempted with Value=false")
    eq(switches[2], true, "24e-ctrl: teardown still restored SetWeaponProperty with Value=true")
    eq(tryWalk(1).accepted, true, "24e-ctrl: Seat 1 walks freely")
    eq(fx.g.HasTimerBlock(fx.g.CurrentRun), false, "24e-ctrl: timer released")

    fx.g.SetWeaponProperty = origSetWeapon
    fx.g.WeaponSetLookups.HeroSecondaryWeaponsLinked.WeaponTest = nil
    fx.g.MapState.EquippedWeapons.WeaponTest = nil
  end
end)

-- ============================================================================
-- Test 25: Astra R26 Closure — Frame-0 EndRamWeapons Tracking, Dynamic Stale
--          Equip No-Op, Dynamic Overlap Retention & Interrupted Aspect Restore
-- ============================================================================
local function makeCase25Rig(opts)
    opts = opts or {}
    local fx = makeEnv()
    local Session = fx.env.import("protocol/session.lua")
    local Game = fx.env.import("hack/game.lua")
    local Server = fx.env.import("authority/server.lua")
    local Messages = fx.env.import("protocol/messages.lua")
    local NetBudget = fx.env.import("protocol/net_budget.lua")
    local SteamTransport = fx.env.import("net/steam_transport.lua")
    local BinWire = fx.env.import("protocol/bin_wire.lua")
    local SeatContext = fx.env.import("hack/seat_context.lua")
    local empty = function() end

    fx.g.SessionMapState.PlayerMoveBlocks = {}
    fx.g.SessionMapState.PlayerControlBlocks = {}
    fx.g.SessionMapState.AllTalentsInvested = false
    fx.g.SessionMapState.WeaponsDisabled = false
    fx.g.SessionMapState.ElapsedTimeMultiplierIgnores = {}
    fx.g.SessionMapState.PresentationQueue = {}
    fx.g.FrameState = {}
    fx.g.ActiveScreenOrder = {}
    fx.g.GamepadCursorRequests = {}
    fx.g.GameState.ScreensViewed = {}
    fx.g.GameState.ItemInteractions = {}
    fx.g.GameState.Resources = { Money = 500 }
    fx.g.GameState.TotalTime = 0
    fx.g.GameState.GameplayTime = 0
    fx.g.GameState.WeaponsUnlocked = {}
    fx.g.GameState.WeaponsTouched = {}
    fx.g.CurrentRun.ScreenViewRecord = {}
    fx.g.CurrentRun.ConsumableRecord = {}
    fx.g.CurrentRun.WeaponsUnlocked = {}
    fx.g.CurrentRun.TotalTime = 0
    fx.g.CurrentRun.GameplayTime = 0
    fx.g.CurrentRun.BiomeTime = 65
    fx.g.CurrentRun.ActiveBiomeTimer = false
    fx.g.IsBiomeTimerPaused = function() return false end
    fx.g.CurrentRun.ActiveBounty = nil
    fx.g.CurrentRun.BlockTimerFlags = {}
    fx.g.CurrentRun.CurrentRoom.ActiveEncounters = {}
    fx.g.CurrentRun.CurrentRoom.ExitsUnlocked = false
    fx.g.CurrentRun.Hero.HeroTraitValuesCache = {}
    fx.g.CurrentRun.Hero.ImmuneToForceFlags = {}
    fx.g.CurrentRun.Hero.InvulnerableFlags = {}
    fx.g.CurrentRun.Hero.UntargetableFlags = {}
    fx.g.CurrentRun.Hero.Weapons = {}
    fx.g.CurrentRun.Hero.TraitAnimationAnchors = {}
    fx.g.UIData = { TalentMenuId = "TalentMenu", SpellMenuId = "SpellMenu", BoonMenuId = "BoonMenu", ZeroMouseFlags = {} }
    fx.g.ConfigOptionCache = { HUDOpacity = 1, ShowUIAnimations = true }
    fx.g.GlobalVoiceLines = {}
    fx.g.WeaponData = { WeaponAxe = {}, WeaponStaffSwing = {} }
    fx.g.WeaponSets = {
      HeroAllWeapons = {},
      HeroPrimaryWeapons = { "WeaponAxe", "WeaponStaffSwing" },
      HeroSecondaryWeapons = {},
      HeroWeaponSets = { WeaponStaffSwing = {}, WeaponAxe = {} },
    }
    fx.g.WeaponSetLookups = { HeroSecondaryWeaponsLinked = {} }
    fx.g.ScreenAnchors = {}
    fx.g.NotifyResultsTable = {}
    fx.g._events = {}
    fx.g.CombatUI = { AutoHideEnabled = false, HideThreadName = "auto" }
    fx.g.MapState.BlockTimerFlags = {}
    fx.g.MapState.EquippedWeapons = {}
    fx.g.MapState.CombatUIHide = {}
    fx.g.MapState.ObjectiveUIHide = {}
    fx.g.RoomThreadName = "RoomThread"
    fx.g.RoomData = { BaseRoom = {} }
    fx.g.GetWeaponData = function() return {} end
    fx.g.DefaultControlGroups = { "Move", "Attack1", "Attack2", "Attack3", "Rush", "Use", "Shout" }
    fx.g.AllCombatControls = { "Attack1", "Attack2", "Attack3", "Rush", "Use", "Shout" }
    fx.g.MoveControls = { "Move" }

    local activeInputBlocks = {}
    for _, name in ipairs({
      "SetInvulnerable", "SetVulnerable", "Damage", "Shake", "StopSound",
      "SetThreadWait", "AdjustFullscreenBloom", "AdjustColorGrading", "DrawScreenRelative",
      "ShakeScreen", "GetNarrativeDataValue", "GetRandomEligibleTextLines",
      "DebugPrint", "HideAllUseButtons", "ShowAllUseButtons", "CheckQuestStatus",
      "ClearUseTarget", "InvalidateCheckpoint", "LoadVoiceBanks",
      "SetAlpha", "SetAnimation", "SetThingProperty", "UseableOn", "ToggleControl",
      "SetPlayerPhasing", "SetPlayerUnphasing", "CreateAnimation", "killTaggedThreads",
      "CheckObjectiveSet", "UseHeroTraitsWithValue", "AngleTowardTarget",
      "SetUnitProperty", "SetScale", "Flash", "StopAnimation", "SetWeaponProperty",
      "RemoveFromGroup", "AddToGroup", "SetColor", "Move", "Stop", "Halt",
      "EndAutoLock", "ToggleMove", "draw", "DoRumble", "DestroyOnDelay", "RecordUse",
      "RefillMana", "MarkObjectiveComplete", "ToggleCombatControl", "TogglePlayerMove",
      "UpdateHeroTraitDictionary", "PlaySound", "PlayVoiceLines",
      "DeferredCombatPresentation", "DeferredUIScripts", "DeferredAudioScripts",
      "ClearObjectives", "EndRamWeapons", "IsWeaponUntouched", "UnequipWeaponUpgrade",
      "EquipPlayerWeapon", "EquipWeaponUpgrade", "SelectCodexEntry", "RunEventsGeneric",
      "UpdateWeaponKits", "SpawnSkelly", "SetWeaponKitUseText", "RefreshUseButton",
      "HasAnyAspectUnlocked", "CheckAutoObjectiveSets", "CheckAutoObjectives",
      "EquipWeapon", "UnequipWeapon", "RemoveTableValues", "RemoveTrait",
      "IsBonusUnusedWeapon", "HandleWeaponAnimSwaps", "EquipPlayerWeaponPresentation",
      "CheckWeaponUpgradeAchievements", "OrderAndApplyPropertyChanges",
      "ProcessHeroTraitChanges", "ClampSprintSpeed", "TraitUIRemove",
      "RemoveHealthBufferSource", "CheckActivatedTraits", "InvalidateTraitCache",
      "UpdateWeaponKitUpgrade", "UpdateTimerDependentTraits",
    }) do
      if fx.g[name] == nil then fx.g[name] = empty end
    end
    fx.g.ConcatTableValues = function(t, src)
      for _, v in ipairs(src or {}) do t[#t + 1] = v end
    end
    fx.g.ToLookup = function(values)
      local t = {}
      for _, v in ipairs(values) do t[v] = true end
      return t
    end
    fx.g.OverwriteTableKeys = function(t, k)
      for n, v in pairs(k) do t[n] = v end
    end
    fx.g.AddInputBlock = function(a)
      if type(a) == "table" and a.Name then activeInputBlocks[a.Name] = true end
    end
    fx.g.RemoveInputBlock = function(a)
      if type(a) == "table" and a.Name then activeInputBlocks[a.Name] = nil end
    end
    fx.g.IsInputAllowed = function() return next(activeInputBlocks) == nil end
    fx.g.HeroHasTrait = function(name)
      local hero = fx.g.CurrentRun and fx.g.CurrentRun.Hero
      if type(hero) ~= "table" or type(hero.Traits) ~= "table" then return false end
      for _, v in pairs(hero.Traits) do
        if type(v) == "table" and v.Name == name then return true end
      end
      return false
    end
    fx.g.HasRoomRequiredObject = function() return false end
    fx.g.TableClear = function(t) if type(t) == "table" then for k in pairs(t) do t[k] = nil end end end
    fx.g.TableLength = function(t)
      local n = 0
      if type(t) == "table" then for _ in pairs(t) do n = n + 1 end end
      return n
    end
    fx.g.RemoveFirstIndexValue = function(t)
      if type(t) == "table" and #t > 0 then return table.remove(t, 1) end
      return nil
    end
    fx.g.RemoveValueAndCollapse = function(t, val)
      if type(t) ~= "table" then return false end
      for i = #t, 1, -1 do
        if t[i] == val then table.remove(t, i); return true end
      end
      return false
    end
    fx.g.Contains = function(t, val)
      if type(t) ~= "table" then return false end
      for _, v in pairs(t) do if v == val then return true end end
      return false
    end

    local retailEnv = setmetatable({}, {
      __index = function(_, k)
        local v = fx.g[k]
        if v ~= nil then return v end
        return _G[k]
      end,
      __newindex = function(_, k, v) fx.g[k] = v end,
    })
    for _, entry in ipairs({
      { "InteractPresentation.lua", "RemoveInteractAnimationInputBlock" },
      { "RunLogic.lua", "AddTimerBlock" },
      { "RunLogic.lua", "RemoveTimerBlock" },
      { "RunLogic.lua", "HasTimerBlock" },
      { "RoomLogic.lua", "CheckRoomExitsReady" },
      { "EventPresentation.lua", "FirstTimeWeaponPickupPresentation" },
    }) do
      loadRetailFunction(entry[1], entry[2], retailEnv)
    end
    if opts.loadEquipBeforeHooks then
      loadRetailFunction("CombatLogic.lua", "EquipPlayerWeapon", retailEnv)
    end
    if opts.loadAspectBeforeHooks then
      loadRetailFunction("WeaponUpgradeLogic.lua", "UnequipWeaponUpgrade", retailEnv)
      loadRetailFunction("TraitLogic.lua", "RemoveTraitData", retailEnv)
      if opts.loadRealEquipUpgrade then
        loadRetailFunction("WeaponUpgradeLogic.lua", "EquipWeaponUpgrade", retailEnv)
      end
    end
    if opts.loadKitBeforeHooks then
      for _, entry in ipairs({
        { "InteractLogic.lua", "UseWeaponKit" },
        { "InteractLogic.lua", "PickupWeaponKit" },
        { "InteractPresentation.lua", "PickupWeaponKitInteractPresentation" },
      }) do
        loadRetailFunction(entry[1], entry[2], retailEnv)
      end
    end

    local mainFile = assert(io.open(SCRIPTS_DIR .. "/Main.lua", "r"))
    local mainSrc = mainFile:read("*a")
    mainFile:close()
    assert(load(mainSrc:sub(1, assert(mainSrc:find("function draw(", 1, true)) - 1), "retail-main-scheduler", "t", retailEnv))()
    loadRetailFunction("Main.lua", "LoadMap", retailEnv)
    fx.g.thread(function() end)

    local session = Session.new("serve", 4)
    local game = Game.new(session)
    game.map = "F_Combat01"
    game.roomSerial = 1
    game.roomLoad = {
      room = fx.g.CurrentRun.CurrentRoom, name = "F_Combat01", generation = 1,
      mapState = fx.g.SessionMapState, run = fx.g.CurrentRun, encounters = {}, encounterSerial = 0, id = 1,
    }
    if opts.preInstallMt then
      setmetatable(fx.g, { __newindex = rawset })
    end
    game:InstallHooks()
    assert(SeatContext.install(game:SeatContext(), fx.g))

    if not opts.loadKitBeforeHooks then
      for _, entry in ipairs({
        { "InteractLogic.lua", "UseWeaponKit" },
        { "InteractLogic.lua", "PickupWeaponKit" },
        { "InteractPresentation.lua", "PickupWeaponKitInteractPresentation" },
      }) do
        loadRetailFunction(entry[1], entry[2], retailEnv)
      end
    end

    local now = 10.0
    local clock = function() return now end
    local pipe = makeSteamPipe()
    local server = assert(Server.liveSteam(pipe.serverApi, 0, game, clock))
    local _, c1 = pipe.connectClient("76561198000999261", SteamTransport, clock)
    c1:send(Messages.hello("Alice", nil, 2, nil, BinWire.VERSION)); c1:flush()
    server:step(); c1:drain()
    game:RefreshSeatContext()

    local room = fx.g.CurrentRun.CurrentRoom
    fx.g.LoadMapInternal = function(a)
      fx.g.SessionState.MapLoads = fx.g.SessionState.MapLoads + 1
      fx.g.SessionMapState = deepCopy(fx.g.SessionMapState)
      fx.g.CurrentRun.CurrentRoom = deepCopy(room)
      room = fx.g.CurrentRun.CurrentRoom
      fx.g.ActiveScreens = {}
      fx.g.ActiveScreenOrder = {}
      fx.g.ScreenAnchors = {}
      fx.g.MapState.BlockTimerFlags = {}
      room.Name = a.Name
      room.ExitsUnlocked = false
      game:OnMap(room.Name)
      game:RefreshSeatContext()
    end

    local simFrame = 0
    local function stepFrames(count)
      for _ = 1, count do
        simFrame = simFrame + 1
        fx.g.update(simFrame / 60, simFrame / 60)
      end
    end
    local function sendEnv(seatId)
      local adj = server:ensureAdjudicate()
      local st = assert(adj:getSeat(seatId))
      return Messages.env(seatId, st.seatGen, adj.roomInst, st.tpEpoch, server.tick, now)
    end
    local function tryWalk(seatId)
      now = now + NetBudget.SIM_DT; server:step()
      local adj = server:ensureAdjudicate()
      local st = assert(adj:getSeat(seatId))
      return adj:handlePose(Messages.ePose(sendEnv(seatId), {
        x = st.pose.x + adj.poseBaseTol + 1, y = st.pose.y, z = 0,
        vx = 0, vy = 0, vz = 0, aimAngle = 0, mode = "walk", ackSnapTick = 0,
      }), server.tick + 1)
    end
    local function heldBlock(seatId, flag)
      local b = game:SeatStockBlocks(seatId)
      return b and b.reasons["stock:" .. flag] or nil
    end

    return {
      fx = fx,
      game = game,
      retailEnv = retailEnv,
      stepFrames = stepFrames,
      tryWalk = tryWalk,
      heldBlock = heldBlock,
      getRoom = function() return room end,
    }
end

-- ============================================================================
-- Test 25: Astra R26 Closure — Frame-0 Deferred Tracking, Dynamic Stale Equip
--          No-Op, Dynamic Overlap Retention & Interrupted Aspect Restore
-- ============================================================================
runTest("25. Astra R26 Closure: frame-0 deferred tracking, dynamic stale equip no-op, dynamic overlap retention & interrupted weapon aspect restore", function()

  -- 25a. Blocker #1 (r26_dynamic_first, r26_hooked_first):
  --      Frame-1 LoadMap BEFORE MelinoeInteractEquip is set unwinds stock:PickupWeaponKit
  --      in BOTH dynamic-load order (via EndRamWeapons frame-0 tracking) AND hooked order.
  for _, hooked in ipairs({ false, true }) do
    local tag = hooked and "25a-hook" or "25a-dyn"
    local r = makeCase25Rig({ loadKitBeforeHooks = hooked })
    local h = r.game:SeatHero(1)
    r.fx.g.thread(function()
      r.game:InSeatContext(1, r.fx.g.UseWeaponKit, {
        Name = "WeaponStaffSwing", ObjectId = 9871, FirstTimeEquipAnimation = "EquipTest",
      }, {}, h)
    end)
    r.stepFrames(1)
    eq(r.heldBlock(1, "PickupWeaponKit"), true, tag .. ": PickupWeaponKit held on frame 1")
    eq(r.heldBlock(1, "MelinoeInteractEquip"), nil, tag .. ": MelinoeInteractEquip not yet held on frame 1")
    r.fx.g.thread(r.fx.g.LoadMap, { Name = "F_Combat02" })
    r.stepFrames(240)
    eq(r.heldBlock(1, "PickupWeaponKit"), nil, tag .. ": PickupWeaponKit released after frame-1 LoadMap")
    eq(r.tryWalk(1).accepted, true, tag .. ": Seat 1 walks freely in destination room")
  end

  -- 25b. Major #2 (r26_dyn_equip):
  --      Dynamic-load PickupWeaponKit suspended across LoadMapInternal MUST NOT call
  --      EquipPlayerWeapon or drop a live destination PickupWeaponKit block when resumed.
  do
    local r = makeCase25Rig({ loadEquipBeforeHooks = true, loadKitBeforeHooks = false })
    local h = r.game:SeatHero(1)
    local okCall, err = nil, nil
    r.fx.g.thread(function()
      okCall, err = pcall(function()
        r.game:InSeatContext(1, r.fx.g.UseWeaponKit, { ObjectId = 9750, Name = "WeaponStaffSwing" }, {}, h)
      end)
    end)
    r.stepFrames(4)
    eq(r.heldBlock(1, "PickupWeaponKit"), true, "25b: PickupWeaponKit held at frame 4")
    eq(r.heldBlock(1, "MelinoeInteractEquip"), true, "25b: MelinoeInteractEquip held at frame 4")
    r.fx.g.LoadMapInternal({ Name = "F_Combat02" })
    r.fx.g.CheckRoomExitsReady(r.getRoom())
    r.fx.g.GameState.PrimaryWeaponName = "WeaponAxe"
    h.Weapons = { WeaponAxe = true }
    r.stepFrames(240)
    eq(okCall, true, "25b: old dynamic coroutine exited cleanly (err=" .. tostring(err) .. ")")
    eq(r.fx.g.GameState.PrimaryWeaponName, "WeaponAxe", "25b: destination PrimaryWeaponName stayed WeaponAxe")
    eq(h.Weapons.WeaponStaffSwing, nil, "25b: old staff was NOT added to hero.Weapons")
    eq(r.tryWalk(1).accepted, true, "25b: Seat 1 walks freely in F_Combat02")

    -- Verify stale dynamic swap waking up does NOT drop a live new-room swap's PickupWeaponKit!
    r.fx.g.IsWeaponUntouched = function(name) return name == "WeaponStaffSwing" end
    local oldDone = false
    h.Weapons = {}
    r.fx.g.thread(function()
      r.game:InSeatContext(1, r.fx.g.UseWeaponKit, { ObjectId = 9752, Name = "WeaponAxe" }, {}, h)
      oldDone = true
    end)
    r.stepFrames(2)
    r.fx.g.LoadMapInternal({ Name = "F_Combat03" })
    r.fx.g.CheckRoomExitsReady(r.getRoom())
    h.Weapons = { WeaponAxe = true }
    r.fx.g.thread(function()
      r.game:InSeatContext(1, r.fx.g.UseWeaponKit, {
        ObjectId = 9753, Name = "WeaponStaffSwing", FirstTimeEquipAnimation = "EquipTest",
      }, {}, h)
    end)
    r.stepFrames(35)
    eq(oldDone, true, "25b-live: old dynamic coroutine finished in background")
    eq(r.heldBlock(1, "PickupWeaponKit"), true, "25b-live: live destination swap retained PickupWeaponKit")
    eq(r.tryWalk(1).accepted, false, "25b-live: Seat 1 stays blocked during live destination reveal")
    r.stepFrames(120)
    eq(r.heldBlock(1, "PickupWeaponKit"), nil, "25b-live: PickupWeaponKit released after live reveal finishes")
    eq(r.tryWalk(1).accepted, true, "25b-live: Seat 1 walks freely after live swap finishes")
  end

  -- 25c. Major #3 (r26_overlap, r26_overlap_hook):
  --      Two overlapping swaps on Seat 1 keep PickupWeaponKit held until the second swap finishes,
  --      in BOTH dynamic-load order AND hooked order.
  for _, hooked in ipairs({ false, true }) do
    local tag = hooked and "25c-hook" or "25c-dyn"
    local r = makeCase25Rig({ loadKitBeforeHooks = hooked })
    local h = r.game:SeatHero(1)
    r.fx.g.IsWeaponUntouched = function(name) return name == "WeaponAxe" end
    local function startSwap(name, id)
      r.fx.g.thread(function()
        r.game:InSeatContext(1, r.fx.g.UseWeaponKit, {
          Name = name, ObjectId = id, FirstTimeEquipAnimation = "EquipTest",
        }, {}, h)
      end)
    end
    startSwap("WeaponStaffSwing", 9871)
    r.stepFrames(5)
    startSwap("WeaponAxe", 9872)
    r.stepFrames(32)
    eq(r.heldBlock(1, "PickupWeaponKit"), true, tag .. ": PickupWeaponKit stays held during 2nd reveal")
    eq(r.tryWalk(1).accepted, false, tag .. ": authority blocks walking during 2nd reveal")
    r.stepFrames(120)
    eq(r.heldBlock(1, "PickupWeaponKit"), nil, tag .. ": PickupWeaponKit released after 2nd reveal finishes")
    eq(r.tryWalk(1).accepted, true, tag .. ": Seat 1 walks freely after both swaps complete")
  end

  -- 25d. Major #4 (r26_partial, r26_partial_direct, r26_partial_retail, r26_partial_control,
  --      plus real retail EquipWeaponUpgrade restore before & after EquipPlayerWeapon):
  --      Cancelling or stale-aborting PickupWeaponKit after UnequipWeaponUpgrade restores the
  --      stripped aspect for the weapon left equipped on the hero.
  for _, mode in ipairs({ "loadmap", "direct", "direct_retail", "control" }) do
    local r = makeCase25Rig({
      loadEquipBeforeHooks = (mode == "direct_retail"),
      loadAspectBeforeHooks = true,
      loadKitBeforeHooks = true,
    })
    local h = r.game:SeatHero(1)
    r.fx.g.GetEquippedWeapon = function() return r.fx.g.GameState.PrimaryWeaponName end
    r.fx.g.GameState.PrimaryWeaponName = "WeaponAxe"
    h.Weapons = { WeaponAxe = true }
    local oldAspect = { Name = "AxeArmCastAspect", IsWeaponEnchantment = true }
    h.Traits = { oldAspect }
    local committed = false
    if mode == "direct_retail" then
      loadRetailFunction("CombatLogic.lua", "EquipPlayerWeapon", r.retailEnv)
      local origEquip = r.fx.g.EquipPlayerWeapon
      r.fx.g.EquipPlayerWeapon = function(...) committed = true; return origEquip(...) end
      r.game:InstallHooks()
    else
      r.fx.g.EquipPlayerWeapon = function(k) committed = true; r.fx.g.GameState.PrimaryWeaponName = k.Name end
      r.game:InstallHooks()
    end
    local finished, err = nil, nil
    r.fx.g.thread(function()
      finished, err = pcall(function()
        r.game:InSeatContext(1, r.fx.g.UseWeaponKit, { Name = "WeaponStaffSwing", ObjectId = 9761 }, {}, h)
      end)
    end)
    if mode == "control" then
      r.stepFrames(4)
      eq(r.fx.g.HeroHasTrait("AxeArmCastAspect"), true, "25d-control: aspect still present at frame 4")
      eq(committed, false, "25d-control: EquipPlayerWeapon not yet called")
      r.fx.g.thread(r.fx.g.LoadMap, { Name = "F_Combat02" })
      r.stepFrames(240)
      eq(err, nil, "25d-control: no error")
      eq(r.fx.g.HeroHasTrait("AxeArmCastAspect"), true, "25d-control: aspect survives pre-unequip cancel")
    else
      for _ = 1, 30 do
        r.stepFrames(1)
        if not r.fx.g.HeroHasTrait("AxeArmCastAspect") then break end
      end
      eq(err, nil, "25d-" .. mode .. ": no error before interrupt")
      eq(r.fx.g.HeroHasTrait("AxeArmCastAspect"), false, "25d-" .. mode .. ": UnequipWeaponUpgrade stripped aspect")
      eq(committed, false, "25d-" .. mode .. ": EquipPlayerWeapon not yet called")
      if mode == "loadmap" then
        r.fx.g.thread(r.fx.g.LoadMap, { Name = "F_Combat02" })
      else
        r.fx.g.LoadMapInternal({ Name = "F_Combat02" })
        r.fx.g.CheckRoomExitsReady(r.getRoom())
      end
      r.stepFrames(240)
      eq(err, nil, "25d-" .. mode .. ": clean unwind with no error")
      eq(committed, false, "25d-" .. mode .. ": EquipPlayerWeapon never ran after interrupt")
      eq(r.fx.g.GameState.PrimaryWeaponName, "WeaponAxe", "25d-" .. mode .. ": original WeaponAxe preserved")
      eq(r.fx.g.HeroHasTrait("AxeArmCastAspect"), true, "25d-" .. mode .. ": original AxeArmCastAspect restored")
      eq(r.tryWalk(1).accepted, true, "25d-" .. mode .. ": Seat 1 walks freely in F_Combat02")
    end
  end

  -- 25d-retail-upgrade: real retail EquipWeaponUpgrade restores aspect BOTH pre-EquipPlayerWeapon
  -- AND post-EquipPlayerWeapon (interrupted at line 41 wait(0.02) before line 42 EquipWeaponUpgrade).
  do
    local r = makeCase25Rig({
      loadEquipBeforeHooks = true,
      loadAspectBeforeHooks = true,
      loadRealEquipUpgrade = true,
      loadKitBeforeHooks = true,
    })
    local h = r.game:SeatHero(1)
    r.fx.g.GetEquippedWeapon = function() return r.fx.g.GameState.PrimaryWeaponName end
    r.fx.g.GetWeaponUpgradeLevel = function() return 1 end
    r.fx.g.TraitRarityData = { WeaponRarityUpgradeOrder = { [1] = "Common" } }
    r.fx.g.WeaponData = { WeaponAxe = {}, WeaponStaffSwing = {} }
    r.fx.g.TraitData = {
      AxeArmCastAspect = { Name = "AxeArmCastAspect", IsWeaponEnchantment = true },
      StaffClearCastAspect = { Name = "StaffClearCastAspect", IsWeaponEnchantment = true },
    }
    r.fx.g.GameState.LastWeaponUpgradeName = {
      WeaponAxe = "AxeArmCastAspect",
      WeaponStaffSwing = "StaffClearCastAspect",
    }
    r.fx.g.GameState.PrimaryWeaponName = "WeaponAxe"
    h.Weapons = { WeaponAxe = true }
    h.Traits = { { Name = "AxeArmCastAspect", IsWeaponEnchantment = true } }

    -- Interrupt AFTER EquipPlayerWeapon (WeaponStaffSwing equipped) and BEFORE EquipWeaponUpgrade!
    r.fx.g.thread(function()
      r.game:InSeatContext(1, r.fx.g.UseWeaponKit, { Name = "WeaponStaffSwing", ObjectId = 9765 }, {}, h)
    end)
    for _ = 1, 30 do
      r.stepFrames(1)
      if r.fx.g.GameState.PrimaryWeaponName == "WeaponStaffSwing" then break end
    end
    eq(r.fx.g.GameState.PrimaryWeaponName, "WeaponStaffSwing", "25d-post-equip: WeaponStaffSwing equipped")
    eq(r.fx.g.HeroHasTrait("StaffClearCastAspect"), false, "25d-post-equip: StaffClearCastAspect not yet equipped")
    r.fx.g.thread(r.fx.g.LoadMap, { Name = "F_Combat02" })
    r.stepFrames(240)
    eq(r.fx.g.GameState.PrimaryWeaponName, "WeaponStaffSwing", "25d-post-equip: WeaponStaffSwing kept")
    eq(r.fx.g.HeroHasTrait("StaffClearCastAspect"), true, "25d-post-equip: StaffClearCastAspect equipped on interrupt")
    eq(r.tryWalk(1).accepted, true, "25d-post-equip: Seat 1 walks freely")
  end
end)

-- ============================================================================
-- Test 26: Astra R27 Closure — Canonical Deferred Hooks.ensure, Unrelated
--          EndRamWeapons Isolation, Invested MoonBeam Restore, Late Equip
--          Fault Aspect Repair & Dynamic Stale Tail Termination
-- ============================================================================
runTest("26. Astra R27 Closure: canonical deferred Hooks.ensure, unrelated EndRamWeapons isolation, MoonBeam talent restore, late equip aspect repair & dynamic stale tail abort", function()
  -- 26a. Blocker #1 (r27_shop, r27_shop_control, r27_unrelated_done) + Hooks invariants:
  --      EndRamWeapons is NOT hooked; dynamic UseWeaponKit/PickupWeaponKit attach via
  --      canonical Hooks.ensure (depth == 1, uninstall clean); overlapping UseWeaponShop
  --      and PreNarrativeUnequipAnimation NEVER leak PickupWeaponKit input blocks.
  do
    local r = makeCase25Rig({ loadEquipBeforeHooks = true, loadKitBeforeHooks = false })
    local Hooks = r.fx.env.import("hack/hooks.lua")
    local g = r.fx.g
    local h = r.game:SeatHero(1)
    eq(Hooks.depth(r.game:Hooks(), g, "UseWeaponKit"), 1, "26a: dynamic UseWeaponKit hooked at depth 1")
    eq(Hooks.depth(r.game:Hooks(), g, "PickupWeaponKit"), 1, "26a: dynamic PickupWeaponKit hooked at depth 1")
    eq(Hooks.depth(r.game:Hooks(), g, "EndRamWeapons"), 0, "26a: EndRamWeapons is NOT hooked")

    loadRetailFunction("WeaponShopLogic.lua", "UseWeaponShop", r.retailEnv)
    loadRetailFunction("WeaponShopPresentation.lua", "UsedWeaponShopPresentation", r.retailEnv)
    g.LockCamera = function() end
    g.UseableOff = function() end
    g.UseableOn = function() end
    g.WeaponShopItemData = { NewAspect = { PreOpenRevealVoiceLines = {} } }
    g.IsGameStateEligible = function() return true end
    g.GameState.WorldUpgradesRevealed = {}
    g.StopStatusAnimation = function() end
    g.ScreenData = g.ScreenData or {}
    g.ScreenData.WeaponShop = { ItemCategories = {} }
    g.OpenWeaponShopScreen = function() return {} end
    g.PlayInteractAnimation = function() end
    g.GetEquippedWeaponValue = function() return nil end

    local finished, err, other = nil, nil, false
    g.thread(function()
      finished, err = pcall(function()
        r.game:InSeatContext(1, g.UseWeaponKit, { Name = "WeaponStaffSwing", ObjectId = 9773 }, {}, h)
      end)
    end)
    r.stepFrames(1)
    eq(r.heldBlock(1, "PickupWeaponKit"), true, "26a-shop: PickupWeaponKit held at frame 1")
    g.thread(function()
      r.game:InSeatContext(1, g.UseWeaponShop, { ObjectId = 9774 }, {})
      other = true
    end)
    r.stepFrames(240)
    eq(finished, true, "26a-shop: pickup finished cleanly (err=" .. tostring(err) .. ")")
    eq(other, true, "26a-shop: UseWeaponShop finished cleanly")
    eq(r.heldBlock(1, "PickupWeaponKit"), nil, "26a-shop: PickupWeaponKit released after overlapping shop")
    eq(r.tryWalk(1).accepted, true, "26a-shop: Seat 1 walks freely")

    -- Control: sequential UseWeaponShop after pickup completes.
    finished, err, other = nil, nil, false
    g.thread(function()
      finished, err = pcall(function()
        r.game:InSeatContext(1, g.UseWeaponKit, { Name = "WeaponAxe", ObjectId = 9775 }, {}, h)
      end)
    end)
    r.stepFrames(100)
    eq(r.heldBlock(1, "PickupWeaponKit"), nil, "26a-shop-ctrl: PickupWeaponKit released")
    g.thread(function()
      r.game:InSeatContext(1, g.UseWeaponShop, { ObjectId = 9774 }, {})
      other = true
    end)
    r.stepFrames(240)
    eq(finished, true, "26a-shop-ctrl: pickup finished")
    eq(other, true, "26a-shop-ctrl: shop finished")
    eq(r.tryWalk(1).accepted, true, "26a-shop-ctrl: Seat 1 walks freely")

    -- Overlapping PreNarrativeUnequipAnimation (r27_unrelated / r27_unrelated_done).
    loadRetailFunction("InteractPresentation.lua", "PreNarrativeUnequipAnimation", r.retailEnv)
    finished, err, other = nil, nil, false
    g.thread(function()
      finished, err = pcall(function()
        r.game:InSeatContext(1, g.UseWeaponKit, { Name = "WeaponStaffSwing", ObjectId = 9773 }, {}, h)
      end)
    end)
    r.stepFrames(1)
    eq(r.heldBlock(1, "PickupWeaponKit"), true, "26a-narr: PickupWeaponKit held at frame 1")
    g.thread(function()
      r.game:InSeatContext(1, g.PreNarrativeUnequipAnimation)
      other = true
      g.wait(10.0)
    end)
    r.stepFrames(80)
    eq(finished, true, "26a-narr: pickup finished while narrative waits (err=" .. tostring(err) .. ")")
    eq(other, true, "26a-narr: PreNarrativeUnequipAnimation ran")
    eq(r.heldBlock(1, "PickupWeaponKit"), nil, "26a-narr: PickupWeaponKit released while narrative waits")
    eq(r.tryWalk(1).accepted, true, "26a-narr: Seat 1 walks freely while narrative waits")
    r.stepFrames(600)
    eq(r.heldBlock(1, "PickupWeaponKit"), nil, "26a-narr-done: PickupWeaponKit stays nil after narrative ends")
    eq(r.tryWalk(1).accepted, true, "26a-narr-done: Seat 1 walks freely after narrative ends")

    -- Hooks.uninstall clears chains and __newindex becomes a pure rawset no-op.
    Hooks.uninstall(r.game:Hooks(), g)
    eq(Hooks.depth(r.game:Hooks(), g, "UseWeaponKit"), 0, "26a-uninstall: UseWeaponKit unhooked")
    g.UseWeaponKit = nil
    local freshFn = function() return "fresh" end
    g.UseWeaponKit = freshFn
    eq(g.UseWeaponKit, freshFn, "26a-uninstall: post-uninstall nil->fn assignment is raw no-op")
    eq(Hooks.depth(r.game:Hooks(), g, "UseWeaponKit"), 0, "26a-uninstall: depth remains 0")
  end

  -- 26b. Major #2 (r27_moonbeam, r27_moonbeam_control):
  --      Cancelling a swap after UnequipWeaponUpgrade preserves invested MoonBeam talents
  --      and restores CurrentRun.AllSpellInvestedCache == true (not regenerated uninvested tree).
  for _, cancelPhase in ipairs({ "after_unequip", "before_unequip" }) do
    local r = makeCase25Rig({
      loadEquipBeforeHooks = true,
      loadAspectBeforeHooks = true,
      loadRealEquipUpgrade = true,
      loadKitBeforeHooks = true,
    })
    local g = r.fx.g
    local h = r.game:SeatHero(1)
    g.GetEquippedWeapon = function() return g.GameState.PrimaryWeaponName end
    g.GetWeaponUpgradeLevel = function() return 1 end
    g.TraitRarityData = { WeaponRarityUpgradeOrder = { "Common" } }
    g.GameState.LastWeaponUpgradeName = {
      WeaponSuit = "SuitHexAspect",
      WeaponStaffSwing = "StaffClearCastAspect",
    }
    g.TraitData = {
      SuitHexAspect = { Name = "SuitHexAspect", IsWeaponEnchantment = true, LinkedSpell = "MoonBeam" },
      StaffClearCastAspect = { Name = "StaffClearCastAspect", IsWeaponEnchantment = true },
      SpellMoonBeamTrait = { Name = "SpellMoonBeamTrait" },
    }
    g.WeaponData.WeaponSuit = {}
    g.WeaponSets.HeroPrimaryWeapons = { "WeaponSuit", "WeaponStaffSwing" }
    g.WeaponSets.HeroWeaponSets.WeaponSuit = {}
    g.GameState.PrimaryWeaponName = "WeaponSuit"
    h.Weapons = { WeaponSuit = true }
    h.Traits = { deepCopy(g.TraitData.SuitHexAspect), deepCopy(g.TraitData.SpellMoonBeamTrait) }
    g.SpellData = {
      MoonBeam = {
        Name = "MoonBeam",
        TraitName = "SpellMoonBeamTrait",
        Talents = { Repeatable = { "MoonBeamDamageTalent", "MoonBeamCountTalent" } },
      },
    }
    g.SpellTalentData = { TalentTreeStructures = { { Name = "probe", Structure = { { {} }, { {} } } } } }
    g.ShallowCopyTable = deepCopy
    g.GetTalentRarity = function() return "Common" end
    g.GetRandomValue = function(t) return t[1] end
    g.RemoveRandomValue = function(t) return table.remove(t, 1) end
    g.IncrementTableValue = function(t, k) t[k] = (t[k] or 0) + 1 end
    loadRetailFunction("SpellLogic.lua", "CreateTalentTree", r.retailEnv)
    loadRetailFunction("SpellLogic.lua", "UpdateTalentPointInvestedCache", r.retailEnv)
    loadRetailFunction("WeaponUpgradeLogic.lua", "UnequipLinkedSpell", r.retailEnv)
    h.SlottedSpell = { Name = "MoonBeam", Talents = g.CreateTalentTree(g.SpellData.MoonBeam) }
    for _, col in ipairs(h.SlottedSpell.Talents) do col[1].Invested = true end
    g.GetHeroTrait = function(n)
      for _, v in pairs(h.Traits) do if v.Name == n then return v end end
    end
    g.SpellUnreadyPresentation = function() end
    g.UpdateSpellActiveStatus = function() end
    g.UpdateTalentPointInvestedCache()
    eq(g.CurrentRun.AllSpellInvestedCache, true, "26b-" .. cancelPhase .. ": AllSpellInvestedCache initially true")

    local done, err = nil, nil
    g.thread(function()
      done, err = pcall(function()
        r.game:InSeatContext(1, g.UseWeaponKit, { Name = "WeaponStaffSwing", ObjectId = 9771 }, {}, h)
      end)
    end)
    if cancelPhase == "after_unequip" then
      for _ = 1, 30 do
        r.stepFrames(1)
        if not g.HeroHasTrait("SuitHexAspect") then break end
      end
      eq(err, nil, "26b-after_unequip: no error before interrupt")
      eq(g.HeroHasTrait("SuitHexAspect"), false, "26b-after_unequip: SuitHexAspect stripped")
      eq(h.SlottedSpell, nil, "26b-after_unequip: SlottedSpell cleared by UnequipLinkedSpell")
      eq(g.CurrentRun.AllSpellInvestedCache, false, "26b-after_unequip: cache dropped to false during swap")
    else
      r.stepFrames(4)
      eq(g.HeroHasTrait("SuitHexAspect"), true, "26b-before_unequip: SuitHexAspect still present at frame 4")
    end
    g.thread(g.LoadMap, { Name = "F_Combat02" })
    r.stepFrames(240)
    eq(err, nil, "26b-" .. cancelPhase .. ": cancelled cleanly with no error")
    eq(g.HeroHasTrait("SuitHexAspect"), true, "26b-" .. cancelPhase .. ": SuitHexAspect preserved/restored")
    ok(type(h.SlottedSpell) == "table" and type(h.SlottedSpell.Talents) == "table",
      "26b-" .. cancelPhase .. ": SlottedSpell restored")
    eq(h.SlottedSpell.Talents[1][1].Invested, true, "26b-" .. cancelPhase .. ": col 1 talent invested preserved")
    eq(h.SlottedSpell.Talents[2][1].Invested, true, "26b-" .. cancelPhase .. ": col 2 talent invested preserved")
    eq(g.CurrentRun.AllSpellInvestedCache, true, "26b-" .. cancelPhase .. ": AllSpellInvestedCache restored to true")
    eq(r.tryWalk(1).accepted, true, "26b-" .. cancelPhase .. ": Seat 1 walks freely")
  end

  -- 26c. Major #3 (r27_committed, r27_late, r27_late_control):
  --      Late error inside EquipPlayerWeapon (OrderAndApplyPropertyChanges or
  --      EquipPlayerWeaponPresentation) AFTER PrimaryWeaponName commits MUST repair
  --      the committed new weapon's aspect (StaffClearCastAspect).
  for _, mode in ipairs({ "order_error", "pres_error", "control" }) do
    local r = makeCase25Rig({
      loadEquipBeforeHooks = true,
      loadAspectBeforeHooks = true,
      loadRealEquipUpgrade = true,
      loadKitBeforeHooks = true,
    })
    local g = r.fx.g
    local h = r.game:SeatHero(1)
    g.GetWeaponUpgradeLevel = function() return 1 end
    g.TraitRarityData = { WeaponRarityUpgradeOrder = { "Common" } }
    g.GameState.LastWeaponUpgradeName = {
      WeaponSuit = "SuitHexAspect",
      WeaponStaffSwing = "StaffClearCastAspect",
    }
    g.TraitData = {
      SuitHexAspect = { Name = "SuitHexAspect", IsWeaponEnchantment = true, LinkedSpell = "MoonBeam" },
      StaffClearCastAspect = { Name = "StaffClearCastAspect", IsWeaponEnchantment = true },
      SpellMoonBeamTrait = { Name = "SpellMoonBeamTrait" },
    }
    g.WeaponData.WeaponSuit = {}
    g.WeaponSets.HeroPrimaryWeapons = { "WeaponSuit", "WeaponStaffSwing" }
    g.WeaponSets.HeroWeaponSets.WeaponSuit = {}
    g.GameState.PrimaryWeaponName = "WeaponSuit"
    h.Weapons = { WeaponSuit = true }
    h.Traits = { deepCopy(g.TraitData.SuitHexAspect), deepCopy(g.TraitData.SpellMoonBeamTrait) }
    g.SpellData = { MoonBeam = { Name = "MoonBeam", TraitName = "SpellMoonBeamTrait" } }
    h.SlottedSpell = { Name = "MoonBeam", Talents = { { Name = "MoonBeamDamageTalent", PointsInvested = 2 } } }
    g.CreateTalentTree = function() return { { Name = "MoonBeamDamageTalent", PointsInvested = 0 } } end
    g.GetHeroTrait = function(n)
      for _, v in pairs(h.Traits) do if v.Name == n then return v end end
    end
    g.SpellUnreadyPresentation = function() end
    g.UpdateTalentPointInvestedCache = function() end
    g.UpdateSpellActiveStatus = function() end
    loadRetailFunction("WeaponUpgradeLogic.lua", "UnequipLinkedSpell", r.retailEnv)
    if mode == "order_error" then
      loadRetailFunction("WeaponUpgradeLogic.lua", "GetEquippedWeapon", r.retailEnv)
      g.OrderAndApplyPropertyChanges = function() error("equip presentation unavailable") end
    else
      g.GetEquippedWeapon = function() return g.GameState.PrimaryWeaponName end
      if mode == "pres_error" then
        g.EquipPlayerWeaponPresentation = function() error("equip presentation unavailable") end
      end
    end

    local done, err = nil, nil
    g.thread(function()
      done, err = pcall(function()
        r.game:InSeatContext(1, g.UseWeaponKit, { Name = "WeaponStaffSwing", ObjectId = 9771 }, {}, h)
      end)
    end)
    r.stepFrames(240)
    if mode == "control" then
      eq(done, true, "26c-control: swap succeeded without error (err=" .. tostring(err) .. ")")
    else
      eq(done, false, "26c-" .. mode .. ": late equip error propagated")
      ok(tostring(err):find("equip presentation unavailable", 1, true) ~= nil,
        "26c-" .. mode .. ": preserved error message")
    end
    eq(g.GameState.PrimaryWeaponName, "WeaponStaffSwing", "26c-" .. mode .. ": WeaponStaffSwing committed")
    eq(g.HeroHasTrait("StaffClearCastAspect"), true, "26c-" .. mode .. ": StaffClearCastAspect equipped")
    eq(g.HeroHasTrait("SuitHexAspect"), false, "26c-" .. mode .. ": SuitHexAspect stays unequipped")
    eq(r.tryWalk(1).accepted, true, "26c-" .. mode .. ": Seat 1 walks freely")
  end

  -- 26d. Major #4 (r27_codex, r27_tail, r27_tail_control, r27_window, r27_window_control):
  --      Dynamic-load stale swap aborts cleanly at the outer UseWeaponKit/PickupWeaponKit
  --      boundary and NEVER runs SelectCodexEntry, SpawnSkelly, or MelinoeInteractEquip in
  --      the destination room.
  for _, hooked in ipairs({ false, true }) do
    local tag = hooked and "26d-hook" or "26d-dyn"
    -- Frame-4 transition: codex + SpawnSkelly tail must NOT execute in F_Combat02.
    do
      local r = makeCase25Rig({ loadEquipBeforeHooks = true, loadKitBeforeHooks = hooked })
      local g = r.fx.g
      local h = r.game:SeatHero(1)
      g.CodexData = { Weapons = { Entries = { WeaponStaffSwing = {}, WeaponAxe = {} } } }
      g.CodexStatus = { Enabled = true, SelectedEntryNames = { Weapons = "WeaponAxe" } }
      loadRetailFunction("CodexLogic.lua", "SelectCodexEntry", r.retailEnv)
      loadRetailFunction("DeathLoopLogic.lua", "SpawnSkelly", r.retailEnv)
      local activated = nil
      g.ActivatePrePlaced = function() activated = r.getRoom().Name end
      g.CheckConversations = function() end
      g.thread(function()
        r.game:InSeatContext(1, g.UseWeaponKit, { Name = "WeaponStaffSwing", ObjectId = 9773 }, {}, h)
      end)
      r.stepFrames(4)
      eq(r.heldBlock(1, "PickupWeaponKit"), true, tag .. "-tail: PickupWeaponKit held at frame 4")
      g.LoadMapInternal({ Name = "F_Combat02" })
      g.CheckRoomExitsReady(r.getRoom())
      r.stepFrames(300)
      eq(g.CodexStatus.SelectedEntryNames.Weapons, "WeaponAxe", tag .. "-tail: destination codex untouched")
      eq(g.MapState.SkellySpawned, nil, tag .. "-tail: destination Skelly not spawned")
      eq(activated, nil, tag .. "-tail: destination ActivatePrePlaced not called")
      eq(r.tryWalk(1).accepted, true, tag .. "-tail: Seat 1 walks freely")
    end

    -- Frame-1 transition: MelinoeInteractEquip must NEVER reapply across frames 1..28.
    do
      local r = makeCase25Rig({ loadEquipBeforeHooks = true, loadKitBeforeHooks = hooked })
      local g = r.fx.g
      local h = r.game:SeatHero(1)
      g.thread(function()
        r.game:InSeatContext(1, g.UseWeaponKit, { Name = "WeaponStaffSwing", ObjectId = 9773 }, {}, h)
      end)
      r.stepFrames(1)
      eq(r.heldBlock(1, "PickupWeaponKit"), true, tag .. "-win: PickupWeaponKit held at frame 1")
      g.LoadMapInternal({ Name = "F_Combat02" })
      g.CheckRoomExitsReady(r.getRoom())
      eq(r.tryWalk(1).accepted, true, tag .. "-win: initial walk accepted")
      for f = 1, 28 do
        r.stepFrames(1)
        eq(r.heldBlock(1, "MelinoeInteractEquip"), nil, tag .. "-win: frame " .. f .. " no stale MelinoeInteractEquip")
        eq(r.tryWalk(1).accepted, true, tag .. "-win: frame " .. f .. " walk remains accepted")
      end
    end
  end
end)

-- ============================================================================
-- Test 27: Astra R28 Closure — Untracked PickupWeaponKit KillNonPersistent
--          Cleanup, Narrow Deferred __newindex, Newer MoonBeam Pick Retention,
--          EquipWeapon Fault Primary Reconciliation & Pre-Commit Mana Balance
-- ============================================================================
runTest("27. Astra R28 Closure: KillNonPersistent untracked PickupWeaponKit unwind, narrow deferred Hooks.ensure, newer MoonBeam pick retention, EquipWeapon primary reconciliation & pre-commit mana preservation", function()
  -- 27a. Blocker #1 (r28_reload, r28_proxy, r28_reload_control):
  --      Reloaded or proxy-table unhooked PickupWeaponKit MUST still have its
  --      stock:PickupWeaponKit input block unwound on LoadMap (KillNonPersistentThreads).
  for _, mode in ipairs({ "reload", "proxy", "control" }) do
    local r = makeCase25Rig({
      loadEquipBeforeHooks = true,
      loadKitBeforeHooks = (mode ~= "proxy"),
      preInstallMt = (mode == "proxy"),
    })
    local g = r.fx.g
    local h = r.game:SeatHero(1)
    local Hooks = r.fx.env.import("hack/hooks.lua")
    if mode == "reload" or mode == "control" then
      for _, entry in ipairs({
        { "InteractLogic.lua", "UseWeaponKit" },
        { "InteractLogic.lua", "PickupWeaponKit" },
        { "InteractPresentation.lua", "PickupWeaponKitInteractPresentation" },
      }) do
        loadRetailFunction(entry[1], entry[2], r.retailEnv)
      end
      if mode == "reload" then
        r.game:RefreshHooks()
        eq(Hooks.depth(r.game:Hooks(), g, "PickupWeaponKit"), 1, "27a-reload: RefreshHooks re-attaches reloaded kit")
      else
        r.game:InstallHooks()
        eq(Hooks.depth(r.game:Hooks(), g, "PickupWeaponKit"), 1, "27a-control: InstallHooks re-attaches reloaded kit")
      end
    else
      local mt = getmetatable(g)
      ok(type(mt) == "table" and mt._h2tDeferredHooks ~= true, "27a-proxy: pre-existing metatable preserved")
      eq(Hooks.depth(r.game:Hooks(), g, "PickupWeaponKit"), 0, "27a-proxy: late kit stays unhooked under proxy mt")
    end
    g.thread(function()
      r.game:InSeatContext(1, g.UseWeaponKit, { Name = "WeaponStaffSwing", ObjectId = 9773 }, {}, h)
    end)
    r.stepFrames(1)
    eq(r.heldBlock(1, "PickupWeaponKit"), true, "27a-" .. mode .. ": PickupWeaponKit held at frame 1")
    if mode == "proxy" then
      r.game:RefreshHooks()
    end
    g.thread(g.LoadMap, { Name = "F_Combat02" })
    r.stepFrames(240)
    eq(r.heldBlock(1, "PickupWeaponKit"), nil, "27a-" .. mode .. ": PickupWeaponKit unwound on LoadMap")
    eq(r.tryWalk(1).accepted, true, "27a-" .. mode .. ": Seat 1 walks freely in destination room")
  end

  -- 27b. Major #2 (r28_foreign_wrapper, r28_wrapper_control):
  --      __newindex MUST ignore unrelated globals and call Hooks.ensure(..., false) so a
  --      two-layer foreign wrapper around CheckRoomExitsReady NEVER recurses, even when
  --      either an unrelated global or a pending registered hook is assigned later.
  for _, assignKind in ipairs({ "none", "unrelated", "pending_registered" }) do
    local r = makeCase25Rig({ loadKitBeforeHooks = (assignKind ~= "pending_registered") })
    local g = r.fx.g
    local Hooks = r.fx.env.import("hack/hooks.lua")
    local function decorate(f) return function(...) return f(...) end end
    local dispatch = g.CheckRoomExitsReady
    local calls = 0
    local forwarded = decorate(dispatch)
    g.CheckRoomExitsReady = function(...)
      calls = calls + 1
      assert(calls < 8, "room readiness recursively re-entered")
      return forwarded(...)
    end
    g.CheckRoomExitsReady(r.getRoom())
    eq(calls, 1, "27b-" .. assignKind .. ": baseline wrapper ran once")
    calls = 0
    if assignKind == "unrelated" then
      g.NewRetailPresentation = function() end
    elseif assignKind == "pending_registered" then
      eq(rawget(g, "CloseSpellScreenPresentation"), nil, "27b-pending_registered: CloseSpellScreenPresentation starts nil")
      g.CloseSpellScreenPresentation = function() end
      eq(Hooks.depth(r.game:Hooks(), g, "CloseSpellScreenPresentation"), 1, "27b-pending_registered: pending registered hook attached at depth 1")
    end
    local okCall, res = pcall(g.CheckRoomExitsReady, r.getRoom())
    ok(okCall, "27b-" .. assignKind .. ": CheckRoomExitsReady succeeded: " .. tostring(res))
    eq(calls, 1, "27b-" .. assignKind .. ": foreign wrapper ran exactly once")
  end

  -- 27c. Major #3 (r28_pick, r28_pick_control):
  --      Pre-commit rollback MUST NOT overwrite a newer live SlottedSpell tree created by
  --      an independent EquipWeaponUpgrade + OnTalentPressed before LoadMap cancels the swap.
  for _, killBeforeEquip in ipairs({ false, true }) do
    local tag = killBeforeEquip and "27c-control" or "27c-pick"
    local r = makeCase25Rig({
      loadEquipBeforeHooks = true,
      loadAspectBeforeHooks = true,
      loadRealEquipUpgrade = true,
      loadKitBeforeHooks = true,
    })
    local g = r.fx.g
    local h = r.game:SeatHero(1)
    g.GetEquippedWeapon = function() return g.GameState.PrimaryWeaponName end
    g.GetWeaponUpgradeLevel = function() return 1 end
    g.TraitRarityData = { WeaponRarityUpgradeOrder = { "Common" } }
    g.GameState.LastWeaponUpgradeName = {
      WeaponSuit = "SuitHexAspect",
      WeaponStaffSwing = "StaffClearCastAspect",
    }
    g.TraitData = {
      SuitHexAspect = { Name = "SuitHexAspect", IsWeaponEnchantment = true, LinkedSpell = "MoonBeam" },
      StaffClearCastAspect = { Name = "StaffClearCastAspect", IsWeaponEnchantment = true },
      SpellMoonBeamTrait = { Name = "SpellMoonBeamTrait" },
    }
    g.WeaponData.WeaponSuit = {}
    g.WeaponSets.HeroPrimaryWeapons = { "WeaponSuit", "WeaponStaffSwing" }
    g.WeaponSets.HeroWeaponSets.WeaponSuit = {}
    g.GameState.PrimaryWeaponName = "WeaponSuit"
    h.Weapons = { WeaponSuit = true }
    h.Traits = { deepCopy(g.TraitData.SuitHexAspect), deepCopy(g.TraitData.SpellMoonBeamTrait) }
    g.SpellData = {
      MoonBeam = {
        Name = "MoonBeam",
        TraitName = "SpellMoonBeamTrait",
        Talents = { Repeatable = { "MoonBeamDamageTalent", "MoonBeamCountTalent" } },
      },
    }
    g.SpellTalentData = { TalentTreeStructures = { { Name = "probe", Structure = { { {} }, { {} } } } } }
    g.ShallowCopyTable = deepCopy
    g.GetTalentRarity = function() return "Common" end
    g.GetRandomValue = function(t) return t[1] end
    g.RemoveRandomValue = function(t) return table.remove(t, 1) end
    g.IncrementTableValue = function(t, k) t[k] = (t[k] or 0) + 1 end
    loadRetailFunction("SpellLogic.lua", "CreateTalentTree", r.retailEnv)
    loadRetailFunction("SpellLogic.lua", "UpdateTalentPointInvestedCache", r.retailEnv)
    loadRetailFunction("WeaponUpgradeLogic.lua", "UnequipLinkedSpell", r.retailEnv)
    h.SlottedSpell = { Name = "MoonBeam", Talents = g.CreateTalentTree(g.SpellData.MoonBeam) }
    g.GetHeroTrait = function(n)
      for _, v in pairs(h.Traits) do if v.Name == n then return v end end
    end
    g.SpellUnreadyPresentation = function() end
    g.UpdateSpellActiveStatus = function() end
    g.UpdateTalentPointInvestedCache()
    eq(g.CurrentRun.AllSpellInvestedCache, false, tag .. ": initial cache false")

    local done, err = nil, nil
    g.thread(function()
      done, err = pcall(function()
        r.game:InSeatContext(1, g.UseWeaponKit, { Name = "WeaponStaffSwing", ObjectId = 9771 }, {}, h)
      end)
    end)
    for _ = 1, 30 do
      r.stepFrames(1)
      if not g.HeroHasTrait("SuitHexAspect") then break end
    end
    eq(err, nil, tag .. ": no error before independent equip")
    eq(g.HeroHasTrait("SuitHexAspect"), false, tag .. ": SuitHexAspect stripped")
    eq(h.SlottedSpell, nil, tag .. ": SlottedSpell cleared")
    if killBeforeEquip then
      g.KillNonPersistentThreads()
    end
    g.EquipWeaponUpgrade(h)
    eq(g.HeroHasTrait("SuitHexAspect"), true, tag .. ": independent EquipWeaponUpgrade restored aspect")
    g.SetConfigOption = function() end
    local selected = h.SlottedSpell.Talents[1][1]
    g.RecreateTalentTree = function() end
    g.TraitData[selected.Name] = { Name = selected.Name }
    g.UpdateTalentContextualAction = function() end
    g.SetAlpha = function() end
    loadRetailFunction("TalentScreenLogic.lua", "OnTalentPressed", r.retailEnv)
    loadRetailFunction("TalentScreenLogic.lua", "TryCloseTalentTree", r.retailEnv)
    local sc = { Name = "TalentScreen", Components = { TalentPin = { Id = 111 }, TalentHover = { Id = 112 } }, DefaultTalentScale = 1, QueuedTalents = {} }
    local button = { Id = 113, Valid = true, TalentColumn = 1, TalentRow = 1 }
    g.thread(function() r.game:InSeatContext(1, g.OnTalentPressed, sc, button) end)
    eq(selected.Invested, true, tag .. ": newer pick invested before LoadMap")
    eq(g.HeroHasTrait(selected.Name), true, tag .. ": newer pick trait granted")
    g.thread(g.LoadMap, { Name = "F_Combat02" })
    r.stepFrames(240)
    eq(h.SlottedSpell.Talents[1][1].Invested, true, tag .. ": newer invested pick preserved after LoadMap rollback")
    eq(g.HeroHasTrait(selected.Name), true, tag .. ": newer pick trait preserved")
    eq(r.tryWalk(1).accepted, true, tag .. ": Seat 1 walks freely")
  end

  -- 27d. Major #4 (r28_engine_stock, r28_engine_control + no-aspect weapon):
  --      Error inside EquipWeapon after PrimaryWeaponName commits MUST reconcile hero.Weapons
  --      so ONLY the committed primary weapon remains (and its aspect is equipped if configured).
  for _, mode in ipairs({ "engine_error", "engine_control", "no_aspect_error" }) do
    local r = makeCase25Rig({
      loadEquipBeforeHooks = true,
      loadAspectBeforeHooks = true,
      loadRealEquipUpgrade = true,
      loadKitBeforeHooks = true,
    })
    local g = r.fx.g
    local h = r.game:SeatHero(1)
    g.GetEquippedWeapon = function() return g.GameState.PrimaryWeaponName end
    g.GetWeaponUpgradeLevel = function() return 1 end
    g.TraitRarityData = { WeaponRarityUpgradeOrder = { "Common" } }
    g.GameState.LastWeaponUpgradeName = {
      WeaponSuit = "SuitHexAspect",
    }
    if mode ~= "no_aspect_error" then
      g.GameState.LastWeaponUpgradeName.WeaponStaffSwing = "StaffClearCastAspect"
    end
    g.TraitData = {
      SuitHexAspect = { Name = "SuitHexAspect", IsWeaponEnchantment = true, LinkedSpell = "MoonBeam" },
      StaffClearCastAspect = { Name = "StaffClearCastAspect", IsWeaponEnchantment = true },
      SpellMoonBeamTrait = { Name = "SpellMoonBeamTrait" },
    }
    g.WeaponSets.HeroPrimaryWeapons = { "WeaponStaffSwing", "WeaponAxe", "WeaponDagger", "WeaponTorch", "WeaponLob", "WeaponSuit" }
    for _, w in ipairs(g.WeaponSets.HeroPrimaryWeapons) do
      g.WeaponData[w] = g.WeaponData[w] or {}
      g.WeaponSets.HeroWeaponSets[w] = g.WeaponSets.HeroWeaponSets[w] or {}
    end
    g.GameState.PrimaryWeaponName = "WeaponSuit"
    h.Weapons = { WeaponSuit = true }
    h.Traits = { deepCopy(g.TraitData.SuitHexAspect), deepCopy(g.TraitData.SpellMoonBeamTrait) }
    g.SpellData = {
      MoonBeam = {
        Name = "MoonBeam",
        TraitName = "SpellMoonBeamTrait",
        Talents = { Repeatable = { "MoonBeamDamageTalent", "MoonBeamCountTalent" } },
      },
    }
    g.SpellTalentData = { TalentTreeStructures = { { Name = "probe", Structure = { { {} }, { {} } } } } }
    g.ShallowCopyTable = deepCopy
    g.GetTalentRarity = function() return "Common" end
    g.GetRandomValue = function(t) return t[1] end
    g.RemoveRandomValue = function(t) return table.remove(t, 1) end
    g.IncrementTableValue = function(t, k) t[k] = (t[k] or 0) + 1 end
    loadRetailFunction("SpellLogic.lua", "CreateTalentTree", r.retailEnv)
    loadRetailFunction("SpellLogic.lua", "UpdateTalentPointInvestedCache", r.retailEnv)
    loadRetailFunction("WeaponUpgradeLogic.lua", "UnequipLinkedSpell", r.retailEnv)
    h.SlottedSpell = { Name = "MoonBeam", Talents = g.CreateTalentTree(g.SpellData.MoonBeam) }
    for _, col in ipairs(h.SlottedSpell.Talents) do col[1].Invested = true end
    g.GetHeroTrait = function(n)
      for _, v in pairs(h.Traits) do if v.Name == n then return v end end
    end
    g.SpellUnreadyPresentation = function() end
    g.UpdateSpellActiveStatus = function() end
    g.UpdateTalentPointInvestedCache()

    local done, err = nil, nil
    local function startSwap()
      g.thread(function()
        done, err = pcall(function()
          r.game:InSeatContext(1, g.UseWeaponKit, { Name = "WeaponStaffSwing", ObjectId = 9771 }, {}, h)
        end)
      end)
    end
    startSwap()
    for _ = 1, 30 do
      r.stepFrames(1)
      if not g.HeroHasTrait("SuitHexAspect") then break end
    end
    eq(err, nil, "27d-" .. mode .. ": no error before EquipWeapon")
    loadRetailFunction("WeaponUpgradeLogic.lua", "GetEquippedWeapon", r.retailEnv)
    if mode ~= "engine_control" then
      g.EquipWeapon = function() error("equip engine call failed") end
    end
    startSwap()
    r.stepFrames(240)
    if mode == "engine_control" then
      eq(err, nil, "27d-engine_control: swap succeeded cleanly")
    else
      ok(tostring(err):find("equip engine call failed", 1, true) ~= nil, "27d-" .. mode .. ": engine error propagated")
    end
    eq(g.GameState.PrimaryWeaponName, "WeaponStaffSwing", "27d-" .. mode .. ": WeaponStaffSwing committed")
    eq(g.GetEquippedWeapon(), "WeaponStaffSwing", "27d-" .. mode .. ": GetEquippedWeapon returns WeaponStaffSwing")
    eq(h.Weapons.WeaponSuit, nil, "27d-" .. mode .. ": old primary WeaponSuit cleared")
    eq(h.Weapons.WeaponStaffSwing, true, "27d-" .. mode .. ": new primary WeaponStaffSwing equipped")
    if mode == "no_aspect_error" then
      eq(g.GameState.LastWeaponUpgradeName.WeaponStaffSwing, nil, "27d-no_aspect_error: no staff aspect configured")
      eq(g.HeroHasTrait("StaffClearCastAspect"), false, "27d-no_aspect_error: no unselected staff aspect awarded")
    else
      eq(g.HeroHasTrait("StaffClearCastAspect"), true, "27d-" .. mode .. ": StaffClearCastAspect equipped")
    end
    eq(g.HeroHasTrait("SuitHexAspect"), false, "27d-" .. mode .. ": SuitHexAspect stays unequipped")
    eq(r.tryWalk(1).accepted, true, "27d-" .. mode .. ": Seat 1 walks freely")
  end

  -- 27e. Moderate #5 (r28_mana, r28_mana_control):
  --      Pre-commit rollback calling retail EquipWeaponUpgrade MUST preserve hero.Mana (7)
  --      and SessionMapState.CumulativeManaRegen instead of refilling mana to 100.
  for _, cancelPhase in ipairs({ "after_unequip", "before_unequip" }) do
    local r = makeCase25Rig({
      loadEquipBeforeHooks = true,
      loadAspectBeforeHooks = true,
      loadRealEquipUpgrade = true,
      loadKitBeforeHooks = true,
    })
    local g = r.fx.g
    local h = r.game:SeatHero(1)
    g.GetEquippedWeapon = function() return g.GameState.PrimaryWeaponName end
    g.GetWeaponUpgradeLevel = function() return 1 end
    g.TraitRarityData = { WeaponRarityUpgradeOrder = { "Common" } }
    g.GameState.LastWeaponUpgradeName = {
      WeaponSuit = "SuitHexAspect",
      WeaponStaffSwing = "StaffClearCastAspect",
    }
    g.TraitData = {
      SuitHexAspect = { Name = "SuitHexAspect", IsWeaponEnchantment = true, LinkedSpell = "MoonBeam" },
      StaffClearCastAspect = { Name = "StaffClearCastAspect", IsWeaponEnchantment = true },
      SpellMoonBeamTrait = { Name = "SpellMoonBeamTrait" },
    }
    g.WeaponData.WeaponSuit = {}
    g.WeaponSets.HeroPrimaryWeapons = { "WeaponSuit", "WeaponStaffSwing" }
    g.WeaponSets.HeroWeaponSets.WeaponSuit = {}
    g.GameState.PrimaryWeaponName = "WeaponSuit"
    h.Weapons = { WeaponSuit = true }
    h.Traits = { deepCopy(g.TraitData.SuitHexAspect), deepCopy(g.TraitData.SpellMoonBeamTrait) }
    g.SpellData = {
      MoonBeam = {
        Name = "MoonBeam",
        TraitName = "SpellMoonBeamTrait",
        Talents = { Repeatable = { "MoonBeamDamageTalent", "MoonBeamCountTalent" } },
      },
    }
    g.SpellTalentData = { TalentTreeStructures = { { Name = "probe", Structure = { { {} }, { {} } } } } }
    g.ShallowCopyTable = deepCopy
    g.GetTalentRarity = function() return "Common" end
    g.GetRandomValue = function(t) return t[1] end
    g.RemoveRandomValue = function(t) return table.remove(t, 1) end
    g.IncrementTableValue = function(t, k) t[k] = (t[k] or 0) + 1 end
    loadRetailFunction("SpellLogic.lua", "CreateTalentTree", r.retailEnv)
    loadRetailFunction("SpellLogic.lua", "UpdateTalentPointInvestedCache", r.retailEnv)
    loadRetailFunction("WeaponUpgradeLogic.lua", "UnequipLinkedSpell", r.retailEnv)
    for _, n in ipairs({ "RefillMana", "ManaDelta", "GetHeroMaxAvailableMana" }) do
      loadRetailFunction("ManaLogic.lua", n, r.retailEnv)
    end
    g.ManaRegenPresentation = function() end
    g.UpdateWeaponMana = function() end
    g.UpdateManaMeterUI = function() end
    h.SlottedSpell = { Name = "MoonBeam", Talents = g.CreateTalentTree(g.SpellData.MoonBeam) }
    for _, col in ipairs(h.SlottedSpell.Talents) do col[1].Invested = true end
    g.GetHeroTrait = function(n)
      for _, v in pairs(h.Traits) do if v.Name == n then return v end end
    end
    g.SpellUnreadyPresentation = function() end
    g.UpdateSpellActiveStatus = function() end
    g.UpdateTalentPointInvestedCache()
    h.Mana = 7
    h.MaxMana = 100
    h.ReserveManaSources = {}
    g.SessionMapState.TrackManaRegen = true

    local done, err = nil, nil
    g.thread(function()
      done, err = pcall(function()
        r.game:InSeatContext(1, g.UseWeaponKit, { Name = "WeaponStaffSwing", ObjectId = 9771 }, {}, h)
      end)
    end)
    if cancelPhase == "after_unequip" then
      for _ = 1, 30 do
        r.stepFrames(1)
        if not g.HeroHasTrait("SuitHexAspect") then break end
      end
      eq(err, nil, "27e-after_unequip: no error before cancel")
      eq(g.HeroHasTrait("SuitHexAspect"), false, "27e-after_unequip: aspect stripped")
    else
      r.stepFrames(4)
      eq(g.HeroHasTrait("SuitHexAspect"), true, "27e-before_unequip: aspect still present")
    end
    eq(h.Mana, 7, "27e-" .. cancelPhase .. ": Mana stays 7 before LoadMap")
    g.thread(g.LoadMap, { Name = "F_Combat02" })
    r.stepFrames(240)
    eq(h.Mana, 7, "27e-" .. cancelPhase .. ": cancelled swap keeps Mana == 7")
    eq(g.SessionMapState.CumulativeManaRegen, nil, "27e-" .. cancelPhase .. ": CumulativeManaRegen untouched")
    eq(g.GameState.PrimaryWeaponName, "WeaponSuit", "27e-" .. cancelPhase .. ": PrimaryWeaponName remains WeaponSuit")
    eq(g.HeroHasTrait("SuitHexAspect"), true, "27e-" .. cancelPhase .. ": SuitHexAspect preserved/restored")
    eq(h.SlottedSpell.Talents[1][1].Invested, true, "27e-" .. cancelPhase .. ": MoonBeam col 1 preserved")
    eq(h.SlottedSpell.Talents[2][1].Invested, true, "27e-" .. cancelPhase .. ": MoonBeam col 2 preserved")
    eq(r.tryWalk(1).accepted, true, "27e-" .. cancelPhase .. ": Seat 1 walks freely")
  end
end)

-- ============================================================================
-- Test 28: Astra R29 Closure — Recursive wrapsDispatcher & Canonical Ensure,
--          Native Pre-Commit EquipWeapon 3-View Rollback + Retry, Independent
--          Accepted Spell Retention, Surviving Persistent Input Block Owner &
--          UpdateWeaponMana(0) Re-Evaluation on Mana Rollback
-- ============================================================================
runTest("28. Astra R29 Closure: canonical ensure on reload/proxy/authority, pre-commit EquipWeapon 3-view rollback + retry, accepted spell preservation, persistent owner preservation & UpdateWeaponMana(0) rollback", function()
  -- 28a. Blocker #1 (r29_authority, r29_authority_control, r29_reload, r29_proxy, r29_direct_control):
  --      Reloaded or proxy-table weapon kit MUST be hooked via canonical Hooks.ensure(reg, g, true)
  --      in RefreshHooks / RunStockUse / InSeatContext so stale tasks abort across LoadMap / H2TSaveRandomInit
  --      and NEVER overwrite the destination run's weapon or Codex selection.
  for _, mode in ipairs({ "authority_refresh", "authority_install", "direct_reload", "direct_proxy", "direct_install" }) do
    local isProxy = (mode == "direct_proxy")
    local isAuthority = (mode == "authority_refresh" or mode == "authority_install")
    local r = makeCase25Rig({
      loadEquipBeforeHooks = true,
      loadKitBeforeHooks = not isProxy,
      preInstallMt = isProxy,
    })
    local g = r.fx.g
    local h = r.game:SeatHero(1)
    if not isProxy then
      for _, entry in ipairs({
        { "InteractLogic.lua", "UseWeaponKit" },
        { "InteractLogic.lua", "PickupWeaponKit" },
        { "InteractPresentation.lua", "PickupWeaponKitInteractPresentation" },
      }) do
        loadRetailFunction(entry[1], entry[2], r.retailEnv)
      end
      if mode == "authority_install" or mode == "direct_install" then
        r.game:InstallHooks()
      else
        r.game:RefreshHooks()
      end
    end
    g.CodexData = { Weapons = { Entries = { WeaponStaffSwing = {}, WeaponAxe = {} } } }
    g.CodexStatus = { Enabled = true, SelectedEntryNames = { Weapons = "WeaponAxe" } }
    loadRetailFunction("CodexLogic.lua", "SelectCodexEntry", r.retailEnv)
    if isAuthority then
      local kit = { Name = "WeaponStaffSwing", ObjectId = 9773, OnUsedFunctionName = "UseWeaponKit" }
      g.MapState.ActiveObstacles = g.MapState.ActiveObstacles or {}
      g.MapState.ActiveObstacles[9773] = kit
      local savedRun = deepCopy(g.CurrentRun)
      savedRun.Hero.Weapons = { WeaponAxe = true }
      local savedGs = deepCopy(g.GameState)
      savedGs.PrimaryWeaponName = "WeaponAxe"
      r.game.h2tPendingRestore = { map = "F_Combat02", gameState = savedGs, run = savedRun }
      local origInternal = g.LoadMapInternal
      g.LoadMapInternal = function(a)
        r.game:H2TSaveRandomInit(function() end)
        return origInternal(a)
      end
      g.thread(g.LoadMap, { Name = "F_Combat02" })
      ok(r.getRoom().Name ~= "F_Combat02", "28a-" .. mode .. ": LoadMap still in pre-transition wait")
      local msg = r.game:UseCommand({ "use", "1", "9773" })
      ok(type(msg) == "string" and msg:find("OK", 1, true) ~= nil, "28a-" .. mode .. ": UseCommand accepted")
      for _ = 1, 20 do
        r.stepFrames(1)
        if r.getRoom().Name == "F_Combat02" then break end
      end
      eq(r.getRoom().Name, "F_Combat02", "28a-" .. mode .. ": transitioned to F_Combat02")
      g.CheckRoomExitsReady(r.getRoom())
      eq(g.CurrentRun, savedRun, "28a-" .. mode .. ": restored run active")
      eq(g.GameState.PrimaryWeaponName, "WeaponAxe", "28a-" .. mode .. ": restored PrimaryWeaponName == WeaponAxe")
    else
      g.thread(function()
        r.game:InSeatContext(1, g.UseWeaponKit, { Name = "WeaponStaffSwing", ObjectId = 9773 }, {}, h)
      end)
      r.stepFrames(4)
      eq(r.heldBlock(1, "PickupWeaponKit"), true, "28a-" .. mode .. ": PickupWeaponKit held before LoadMapInternal")
      g.LoadMapInternal({ Name = "F_Combat02" })
      g.CheckRoomExitsReady(r.getRoom())
      g.GameState.PrimaryWeaponName = "WeaponAxe"
      h.Weapons = { WeaponAxe = true }
    end
    r.stepFrames(300)
    eq(g.GameState.PrimaryWeaponName, "WeaponAxe", "28a-" .. mode .. ": incoming WeaponAxe survives old kit")
    eq(g.CodexStatus.SelectedEntryNames.Weapons, "WeaponAxe", "28a-" .. mode .. ": incoming Codex selection survives old kit")
    eq(r.tryWalk(1).accepted, true, "28a-" .. mode .. ": Seat 1 walks freely")
  end

  -- 28b. Major #2 (r29_engine, r29_engine_control):
  --      Native EquipWeapon error BEFORE mutating native equipment / MapState.EquippedWeapons MUST
  --      roll back GameState.PrimaryWeaponName and hero.Weapons to WeaponSuit so all 3 views agree,
  --      restore SuitHexAspect + invested MoonBeam, and allow retrying the staff kit cleanly.
  for _, injectFault in ipairs({ true, false }) do
    local tag = injectFault and "28b-fault" or "28b-control"
    local r = makeCase25Rig({
      loadEquipBeforeHooks = true,
      loadAspectBeforeHooks = true,
      loadRealEquipUpgrade = true,
      loadKitBeforeHooks = true,
    })
    local g = r.fx.g
    local h = r.game:SeatHero(1)
    g.GetEquippedWeapon = function() return g.GameState.PrimaryWeaponName end
    g.GetWeaponUpgradeLevel = function() return 1 end
    g.TraitRarityData = { WeaponRarityUpgradeOrder = { "Common" } }
    g.GameState.LastWeaponUpgradeName = {
      WeaponSuit = "SuitHexAspect",
      WeaponStaffSwing = "StaffClearCastAspect",
    }
    g.TraitData = {
      SuitHexAspect = { Name = "SuitHexAspect", IsWeaponEnchantment = true, LinkedSpell = "MoonBeam" },
      StaffClearCastAspect = { Name = "StaffClearCastAspect", IsWeaponEnchantment = true },
      SpellMoonBeamTrait = { Name = "SpellMoonBeamTrait" },
    }
    g.WeaponSets.HeroPrimaryWeapons = { "WeaponStaffSwing", "WeaponAxe", "WeaponDagger", "WeaponTorch", "WeaponLob", "WeaponSuit" }
    for _, w in ipairs(g.WeaponSets.HeroPrimaryWeapons) do
      g.WeaponData[w] = g.WeaponData[w] or {}
      g.WeaponSets.HeroWeaponSets[w] = g.WeaponSets.HeroWeaponSets[w] or {}
    end
    g.GameState.PrimaryWeaponName = "WeaponSuit"
    h.Weapons = { WeaponSuit = true }
    h.Traits = { deepCopy(g.TraitData.SuitHexAspect), deepCopy(g.TraitData.SpellMoonBeamTrait) }
    g.SpellData = {
      MoonBeam = {
        Name = "MoonBeam",
        TraitName = "SpellMoonBeamTrait",
        Talents = { Repeatable = { "MoonBeamDamageTalent", "MoonBeamCountTalent" } },
      },
    }
    g.SpellTalentData = { TalentTreeStructures = { { Name = "probe", Structure = { { {} }, { {} } } } } }
    g.ShallowCopyTable = deepCopy
    g.GetTalentRarity = function() return "Common" end
    g.GetRandomValue = function(t) return t[1] end
    g.RemoveRandomValue = function(t) return table.remove(t, 1) end
    g.IncrementTableValue = function(t, k) t[k] = (t[k] or 0) + 1 end
    loadRetailFunction("SpellLogic.lua", "CreateTalentTree", r.retailEnv)
    loadRetailFunction("SpellLogic.lua", "UpdateTalentPointInvestedCache", r.retailEnv)
    loadRetailFunction("WeaponUpgradeLogic.lua", "UnequipLinkedSpell", r.retailEnv)
    for _, n in ipairs({ "RemoveTableValues", "OverwriteTableKeys" }) do
      loadRetailFunction("UtilityLogic.lua", n, r.retailEnv)
    end
    g.ToLookup = function(t) local s = {}; for _, v in ipairs(t) do s[v] = true end; return s end
    h.SlottedSpell = { Name = "MoonBeam", Talents = g.CreateTalentTree(g.SpellData.MoonBeam) }
    for _, col in ipairs(h.SlottedSpell.Talents) do col[1].Invested = true end
    g.GetHeroTrait = function(n)
      for _, v in pairs(h.Traits) do if v.Name == n then return v end end
    end
    g.SpellUnreadyPresentation = function() end
    g.UpdateSpellActiveStatus = function() end
    g.UpdateTalentPointInvestedCache()
    g.MapState.EquippedWeapons = { WeaponSuit = true }
    local native = { WeaponSuit = true }
    local fault = injectFault
    local attempts = 0
    g.EquipWeapon = function(a)
      if not a.Names then return end
      attempts = attempts + 1
      if fault then
        fault = false
        error("first engine equip failed")
      end
      for _, n in ipairs(a.Names) do native[n] = true end
    end
    g.UnequipWeapon = function(a)
      for _, n in ipairs(a.Names or {}) do native[n] = nil end
    end
    g.HasAnyAspectUnlocked = function() return false end

    local done, err = nil, nil
    local function startSwap()
      g.thread(function()
        done, err = pcall(function()
          r.game:InSeatContext(1, g.UseWeaponKit, { Name = "WeaponStaffSwing", ObjectId = 9771 }, {}, h)
        end)
      end)
    end
    startSwap()
    r.stepFrames(240)
    if injectFault then
      eq(done, false, tag .. ": first EquipWeapon fault propagated")
      ok(tostring(err):find("first engine equip failed", 1, true) ~= nil, tag .. ": exact fault message")
      eq(g.GameState.PrimaryWeaponName, "WeaponSuit", tag .. ": GameState rolled back to WeaponSuit")
      eq(h.Weapons.WeaponSuit, true, tag .. ": hero.Weapons kept WeaponSuit")
      eq(h.Weapons.WeaponStaffSwing, nil, tag .. ": hero.Weapons cleared premature WeaponStaffSwing")
      eq(g.MapState.EquippedWeapons.WeaponSuit, true, tag .. ": MapState.EquippedWeapons stayed WeaponSuit")
      eq(g.HeroHasTrait("SuitHexAspect"), true, tag .. ": SuitHexAspect restored on pre-commit rollback")
      eq(h.SlottedSpell.Talents[1][1].Invested, true, tag .. ": MoonBeam col 1 restored")
      eq(h.SlottedSpell.Talents[2][1].Invested, true, tag .. ": MoonBeam col 2 restored")
    else
      eq(done, true, tag .. ": clean swap succeeded")
    end
    startSwap()
    r.stepFrames(240)
    eq(done, true, tag .. ": retry succeeded cleanly: " .. tostring(err))
    eq(g.GameState.PrimaryWeaponName, "WeaponStaffSwing", tag .. ": GameState == WeaponStaffSwing")
    eq(h.Weapons.WeaponStaffSwing, true, tag .. ": hero.Weapons has WeaponStaffSwing")
    eq(h.Weapons.WeaponSuit, nil, tag .. ": hero.Weapons cleared WeaponSuit")
    eq(native.WeaponStaffSwing, true, tag .. ": native engine equipped WeaponStaffSwing")
    eq(g.MapState.EquippedWeapons.WeaponStaffSwing, true, tag .. ": MapState.EquippedWeapons has WeaponStaffSwing")
    eq(native.WeaponSuit, nil, tag .. ": native engine unequipped WeaponSuit")
    eq(g.MapState.EquippedWeapons.WeaponSuit, nil, tag .. ": MapState.EquippedWeapons cleared WeaponSuit")
    eq(r.tryWalk(1).accepted, true, tag .. ": Seat 1 walks freely")
  end

  -- 28c. Major #3 (r29_spell, r29_spell_control):
  --      Pre-commit rollback calling retail EquipWeaponUpgrade MUST preserve an independent
  --      TimeSlow spell accepted via HandleSpellChoose even when SuitHexAspect is still missing.
  for _, killBeforeOffer in ipairs({ false, true }) do
    local tag = killBeforeOffer and "28c-control" or "28c-spell"
    local r = makeCase25Rig({
      loadEquipBeforeHooks = true,
      loadAspectBeforeHooks = true,
      loadRealEquipUpgrade = true,
      loadKitBeforeHooks = true,
    })
    local g = r.fx.g
    local h = r.game:SeatHero(1)
    g.GetEquippedWeapon = function() return g.GameState.PrimaryWeaponName end
    g.GetWeaponUpgradeLevel = function() return 1 end
    g.TraitRarityData = { WeaponRarityUpgradeOrder = { "Common" } }
    g.GameState.LastWeaponUpgradeName = {
      WeaponSuit = "SuitHexAspect",
      WeaponStaffSwing = "StaffClearCastAspect",
    }
    g.TraitData = {
      SuitHexAspect = { Name = "SuitHexAspect", IsWeaponEnchantment = true, LinkedSpell = "MoonBeam" },
      StaffClearCastAspect = { Name = "StaffClearCastAspect", IsWeaponEnchantment = true },
      SpellMoonBeamTrait = { Name = "SpellMoonBeamTrait" },
      SpellTimeSlowTrait = { Name = "SpellTimeSlowTrait" },
    }
    g.WeaponSets.HeroPrimaryWeapons = { "WeaponStaffSwing", "WeaponAxe", "WeaponDagger", "WeaponTorch", "WeaponLob", "WeaponSuit" }
    for _, w in ipairs(g.WeaponSets.HeroPrimaryWeapons) do
      g.WeaponData[w] = g.WeaponData[w] or {}
      g.WeaponSets.HeroWeaponSets[w] = g.WeaponSets.HeroWeaponSets[w] or {}
    end
    g.GameState.PrimaryWeaponName = "WeaponSuit"
    h.Weapons = { WeaponSuit = true }
    h.Traits = { deepCopy(g.TraitData.SuitHexAspect), deepCopy(g.TraitData.SpellMoonBeamTrait) }
    g.SpellData = {
      MoonBeam = {
        Name = "MoonBeam",
        TraitName = "SpellMoonBeamTrait",
        Talents = { Repeatable = { "MoonBeamDamageTalent", "MoonBeamCountTalent" } },
      },
      TimeSlow = {
        Name = "TimeSlow",
        TraitName = "SpellTimeSlowTrait",
        Talents = { Repeatable = { "TimeSlowDamageTalent", "TimeSlowDurationTalent" } },
      },
    }
    g.SpellTalentData = { TalentTreeStructures = { { Name = "probe", Structure = { { {} }, { {} } } } } }
    g.ShallowCopyTable = deepCopy
    g.GetTalentRarity = function() return "Common" end
    g.GetRandomValue = function(t) return t[1] end
    g.RemoveRandomValue = function(t) return table.remove(t, 1) end
    g.IncrementTableValue = function(t, k) t[k] = (t[k] or 0) + 1 end
    loadRetailFunction("SpellLogic.lua", "CreateTalentTree", r.retailEnv)
    loadRetailFunction("SpellLogic.lua", "UpdateTalentPointInvestedCache", r.retailEnv)
    loadRetailFunction("WeaponUpgradeLogic.lua", "UnequipLinkedSpell", r.retailEnv)
    h.SlottedSpell = { Name = "MoonBeam", Talents = g.CreateTalentTree(g.SpellData.MoonBeam) }
    for _, col in ipairs(h.SlottedSpell.Talents) do col[1].Invested = true end
    g.GetHeroTrait = function(n)
      for _, v in pairs(h.Traits) do if v.Name == n then return v end end
    end
    g.SpellUnreadyPresentation = function() end
    g.UpdateSpellActiveStatus = function() end
    g.UpdateTalentPointInvestedCache()

    local done, err = nil, nil
    g.thread(function()
      done, err = pcall(function()
        r.game:InSeatContext(1, g.UseWeaponKit, { Name = "WeaponStaffSwing", ObjectId = 9771 }, {}, h)
      end)
    end)
    for _ = 1, 30 do
      r.stepFrames(1)
      if not g.HeroHasTrait("SuitHexAspect") then break end
    end
    eq(err, nil, tag .. ": no error before spell accept")
    eq(g.HeroHasTrait("SuitHexAspect"), false, tag .. ": SuitHexAspect stripped")
    eq(h.SlottedSpell, nil, tag .. ": SlottedSpell cleared")
    if killBeforeOffer then
      g.KillNonPersistentThreads()
    end
    assert(r.game:OpenSpellOffer(1, { { SpellName = "TimeSlow", TraitName = "SpellTimeSlowTrait" } }))
    local res, why = r.game:HandleSpellChoose(1, { t = "E_SPELL_CHOOSE", spellIdx = 1 })
    ok(res ~= nil, tag .. ": HandleSpellChoose accepted TimeSlow: " .. tostring(why))
    eq(h.SlottedSpell.Name, "TimeSlow", tag .. ": TimeSlow slotted")
    eq(g.HeroHasTrait("SpellTimeSlowTrait"), true, tag .. ": SpellTimeSlowTrait granted")
    if not killBeforeOffer then
      g.KillNonPersistentThreads()
    end
    eq(h.SlottedSpell.Name, "TimeSlow", tag .. ": accepted TimeSlow survives rollback")
    eq(g.HeroHasTrait("SpellTimeSlowTrait"), true, tag .. ": SpellTimeSlowTrait preserved")
    eq(g.HeroHasTrait("SuitHexAspect"), true, tag .. ": SuitHexAspect restored")
    eq(r.tryWalk(1).accepted, true, tag .. ": Seat 1 walks freely")
  end

  -- 28d. Moderate #4 (r29_persistent, r29_persistent_control):
  --      KillNonPersistentThreads MUST NOT release a PickupWeaponKit input block owned by a
  --      surviving persistent coroutine (wait(1.0, "externalWeaponKit", true)).
  for _, runKill in ipairs({ true, false }) do
    local tag = runKill and "28d-persistent" or "28d-control"
    local r = makeCase25Rig({ loadEquipBeforeHooks = true, loadKitBeforeHooks = true })
    local g = r.fx.g
    local completed = false
    g.thread(function()
      r.game:InSeatContext(1, function()
        g.AddInputBlock({ Name = "PickupWeaponKit" })
        g.wait(1.0, "externalWeaponKit", true)
        completed = true
        g.RemoveInputBlock({ Name = "PickupWeaponKit" })
      end)
    end)
    eq(r.heldBlock(1, "PickupWeaponKit"), true, tag .. ": PickupWeaponKit held by persistent coroutine")
    eq(r.tryWalk(1).accepted, false, tag .. ": walk blocked while persistent owner holds lock")
    if runKill then
      g.KillNonPersistentThreads()
    end
    eq(r.tryWalk(1).accepted, false, tag .. ": walk stays blocked until surviving persistent owner releases")
    r.stepFrames(160)
    eq(completed, true, tag .. ": persistent owner resumed and finished")
    eq(r.heldBlock(1, "PickupWeaponKit"), nil, tag .. ": PickupWeaponKit released by persistent owner")
    eq(r.tryWalk(1).accepted, true, tag .. ": walk accepted after persistent owner releases")
  end

  -- 28e. Moderate #5 (r29_mana, r29_mana_control):
  --      Pre-commit mana rollback MUST call UpdateWeaponMana(0) so a mana-gated weapon
  --      (WeaponCastArm, ManaCost=15) returns to AllowFire=false at hero.Mana=7 immediately.
  for _, extraUpdate in ipairs({ false, true }) do
    local tag = extraUpdate and "28e-control" or "28e-mana"
    local r = makeCase25Rig({
      loadEquipBeforeHooks = true,
      loadAspectBeforeHooks = true,
      loadRealEquipUpgrade = true,
      loadKitBeforeHooks = true,
    })
    local g = r.fx.g
    local h = r.game:SeatHero(1)
    g.GetEquippedWeapon = function() return g.GameState.PrimaryWeaponName end
    g.GetWeaponUpgradeLevel = function() return 1 end
    g.TraitRarityData = { WeaponRarityUpgradeOrder = { "Common" } }
    g.GameState.LastWeaponUpgradeName = {
      WeaponSuit = "SuitHexAspect",
      WeaponStaffSwing = "StaffClearCastAspect",
    }
    g.TraitData = {
      SuitHexAspect = { Name = "SuitHexAspect", IsWeaponEnchantment = true, LinkedSpell = "MoonBeam" },
      StaffClearCastAspect = { Name = "StaffClearCastAspect", IsWeaponEnchantment = true },
      SpellMoonBeamTrait = { Name = "SpellMoonBeamTrait" },
    }
    g.WeaponSets.HeroPrimaryWeapons = { "WeaponStaffSwing", "WeaponAxe", "WeaponDagger", "WeaponTorch", "WeaponLob", "WeaponSuit" }
    for _, w in ipairs(g.WeaponSets.HeroPrimaryWeapons) do
      g.WeaponData[w] = g.WeaponData[w] or {}
      g.WeaponSets.HeroWeaponSets[w] = g.WeaponSets.HeroWeaponSets[w] or {}
    end
    g.GameState.PrimaryWeaponName = "WeaponSuit"
    h.Weapons = { WeaponSuit = true }
    h.Traits = { deepCopy(g.TraitData.SuitHexAspect), deepCopy(g.TraitData.SpellMoonBeamTrait) }
    g.SpellData = {
      MoonBeam = {
        Name = "MoonBeam",
        TraitName = "SpellMoonBeamTrait",
        Talents = { Repeatable = { "MoonBeamDamageTalent", "MoonBeamCountTalent" } },
      },
    }
    g.SpellTalentData = { TalentTreeStructures = { { Name = "probe", Structure = { { {} }, { {} } } } } }
    g.ShallowCopyTable = deepCopy
    g.GetTalentRarity = function() return "Common" end
    g.GetRandomValue = function(t) return t[1] end
    g.RemoveRandomValue = function(t) return table.remove(t, 1) end
    g.IncrementTableValue = function(t, k) t[k] = (t[k] or 0) + 1 end
    loadRetailFunction("SpellLogic.lua", "CreateTalentTree", r.retailEnv)
    loadRetailFunction("SpellLogic.lua", "UpdateTalentPointInvestedCache", r.retailEnv)
    loadRetailFunction("WeaponUpgradeLogic.lua", "UnequipLinkedSpell", r.retailEnv)
    for _, n in ipairs({
      "RefillMana", "ManaDelta", "GetHeroMaxAvailableMana",
      "UpdateWeaponMana", "SetWeaponManaAllowedFire", "SetWeaponManaDisallowedFire", "GetManaCost",
    }) do
      loadRetailFunction("ManaLogic.lua", n, r.retailEnv)
    end
    g.ManaRegenPresentation = function() end
    g.UIScriptsDeferred = {}
    loadRetailFunction("HUDLogic.lua", "UpdateManaMeterUI", r.retailEnv)
    h.SlottedSpell = { Name = "MoonBeam", Talents = g.CreateTalentTree(g.SpellData.MoonBeam) }
    for _, col in ipairs(h.SlottedSpell.Talents) do col[1].Invested = true end
    g.GetHeroTrait = function(n)
      for _, v in pairs(h.Traits) do if v.Name == n then return v end end
    end
    g.SpellUnreadyPresentation = function() end
    g.UpdateSpellActiveStatus = function() end
    g.UpdateTalentPointInvestedCache()
    h.Mana = 7
    h.MaxMana = 100
    h.ReserveManaSources = {}
    g.SessionMapState.TrackManaRegen = true
    local w = "WeaponCastArm"
    g.WeaponData[w] = { Name = w, ManaCost = 15 }
    h.AllLinkedWeaponsCache = { w }
    h.WeaponDataOverride = {}
    h.HeroTraitValuesCache = {}
    h.ManaDrain = {}
    g.MapState.EquippedWeapons[w] = true
    g.WeaponSetLookups = g.WeaponSetLookups or {}
    g.WeaponSetLookups.HeroSpellWeapons = {}
    g.SessionState = g.SessionState or {}
    g.GetWeaponData = function(_, n) return g.WeaponData[n] end
    g.SetManaIndicatorAllowed = function() end
    g.SetManaIndicatorDisallowed = function() end
    g.LastMomentManaRestoreEligible = function() return false end
    g.round = function(v) return math.floor(v + 0.5) end
    local allow = nil
    local origSetWeaponProperty = g.SetWeaponProperty
    g.SetWeaponProperty = function(a)
      if a.WeaponName == w and a.Property == "AllowFire" then allow = a.Value end
      if origSetWeaponProperty then return origSetWeaponProperty(a) end
    end
    g.UpdateWeaponMana(0)
    eq(allow, false, tag .. ": 15-mana cast initially disabled at Mana=7")

    local done, err = nil, nil
    g.thread(function()
      done, err = pcall(function()
        r.game:InSeatContext(1, g.UseWeaponKit, { Name = "WeaponStaffSwing", ObjectId = 9771 }, {}, h)
      end)
    end)
    for _ = 1, 30 do
      r.stepFrames(1)
      if not g.HeroHasTrait("SuitHexAspect") then break end
    end
    eq(err, nil, tag .. ": no error before KillNonPersistentThreads")
    eq(g.HeroHasTrait("SuitHexAspect"), false, tag .. ": SuitHexAspect stripped")
    g.KillNonPersistentThreads()
    if extraUpdate then
      g.UpdateWeaponMana(0)
    end
    eq(h.Mana, 7, tag .. ": Mana balance restored to 7")
    eq(allow, false, tag .. ": WeaponCastArm AllowFire re-evaluated to false at Mana=7")
    eq(g.UIScriptsDeferred.ManaMeterDirty, true, tag .. ": HUD ManaMeterDirty marked")
    eq(g.SessionMapState.CumulativeManaRegen, nil, tag .. ": CumulativeManaRegen untouched")
    eq(r.tryWalk(1).accepted, true, tag .. ": Seat 1 walks freely")
  end
end)

-- ============================================================================
-- Test 29: Astra R30 + Opus R30 Closure — Running-Refresh Entry Resolve,
--          Prototype __index Wrapper, Post-Equip UnequipWeapon Reconcile,
--          Live SlottedSpell Tree Identity, Linked-Spell Cleanup & Untouched Rollback
-- ============================================================================
runTest("29. Astra R30 Closure: running-refresh resolveEntry, prototype __index wrapper, UnequipWeapon reconcile, live SlottedSpell tree, linked-spell cleanup & untouched weapon rollback", function()
  -- 29a. Blocker #1 (r30_running_refresh, r26_dyn_equip):
  --      Reloading UseWeaponKit/PickupWeaponKit/PickupWeaponKitInteractPresentation
  --      (or only callee PickupWeaponKit) onto plain game table and starting via
  --      InSeatContext BEFORE RefreshHooks MUST still route through hooks so
  --      LoadMapInternal aborts the stale swap and preserves destination WeaponAxe + Codex.
  for _, mode in ipairs({ "reload_all_refresh_mid", "reload_all_no_refresh", "reload_callee_only" }) do
    local r = makeCase25Rig({ loadEquipBeforeHooks = true, loadKitBeforeHooks = true })
    local g = r.fx.g
    local h = r.game:SeatHero(1)
    if mode == "reload_callee_only" then
      loadRetailFunction("InteractLogic.lua", "PickupWeaponKit", r.retailEnv)
      loadRetailFunction("InteractPresentation.lua", "PickupWeaponKitInteractPresentation", r.retailEnv)
    else
      for _, e in ipairs({
        { "InteractLogic.lua", "UseWeaponKit" },
        { "InteractLogic.lua", "PickupWeaponKit" },
        { "InteractPresentation.lua", "PickupWeaponKitInteractPresentation" },
      }) do
        loadRetailFunction(e[1], e[2], r.retailEnv)
      end
    end
    g.CodexData = { Weapons = { Entries = { WeaponStaffSwing = {}, WeaponAxe = {} } } }
    g.CodexStatus = { Enabled = true, SelectedEntryNames = { Weapons = "WeaponAxe" } }
    loadRetailFunction("CodexLogic.lua", "SelectCodexEntry", r.retailEnv)
    local done, err = nil, nil
    g.thread(function()
      done, err = pcall(function()
        r.game:InSeatContext(1, g.UseWeaponKit, { Name = "WeaponStaffSwing", ObjectId = 9773 }, {}, h)
      end)
    end)
    r.stepFrames(4)
    eq(r.heldBlock(1, "PickupWeaponKit"), true, "29a-" .. mode .. ": PickupWeaponKit held")
    if mode == "reload_all_refresh_mid" then
      r.game:RefreshHooks()
    end
    g.LoadMapInternal({ Name = "F_Combat02" })
    g.CheckRoomExitsReady(r.getRoom())
    g.GameState.PrimaryWeaponName = "WeaponAxe"
    h.Weapons = { WeaponAxe = true }
    r.stepFrames(300)
    eq(done, true, "29a-" .. mode .. ": stale coroutine exited cleanly (" .. tostring(err) .. ")")
    eq(g.GameState.PrimaryWeaponName, "WeaponAxe", "29a-" .. mode .. ": destination WeaponAxe survives")
    eq(g.CodexStatus.SelectedEntryNames.Weapons, "WeaponAxe", "29a-" .. mode .. ": destination Codex survives")
    eq(r.tryWalk(1).accepted, true, "29a-" .. mode .. ": Seat 1 walks freely")
  end

  -- 29b. Major #2 (r30_ready, r30_ready_control):
  --      Prototype metatable __index wrapper over CheckRoomExitsReady MUST stay on top
  --      across RefreshHooks() without installing a self-call cycle.
  for _, doRefresh in ipairs({ true, false }) do
    local tag = doRefresh and "29b-refresh" or "29b-control"
    local r = makeCase25Rig({ loadEquipBeforeHooks = true, loadKitBeforeHooks = true })
    local g = r.fx.g
    local calls = 0
    local registry = setmetatable({}, { __index = { ready = g.CheckRoomExitsReady } })
    local function wrapper(...)
      calls = calls + 1
      if calls > 1 then error("room readiness wrapper re-entered") end
      return registry.ready(...)
    end
    g.CheckRoomExitsReady = wrapper
    if doRefresh then
      r.game:RefreshHooks()
    end
    local okCall, res = pcall(g.CheckRoomExitsReady, r.getRoom())
    eq(okCall, true, tag .. ": room readiness query completes")
    eq(res, true, tag .. ": ready room returns true")
    eq(calls, 1, tag .. ": wrapper called exactly once")
    eq(g.CheckRoomExitsReady, wrapper, tag .. ": prototype wrapper stays on top")
  end

  -- 29c. Major #3 (r30_unequip, r30_unequip_control + persistent fault recovered on retry):
  --      Throwing inside bulk UnequipWeapon after EquipWeapon adds target MUST reconcile
  --      native EquippedWeapons and MapState.EquippedWeapons (and retry also repairs any
  --      residual stale primary if UnequipWeapon kept throwing during the first error).
  for _, mode in ipairs({ "transient_fault", "persistent_fault", "control" }) do
    local tag = "29c-" .. mode
    local r = makeCase25Rig({
      loadEquipBeforeHooks = true,
      loadAspectBeforeHooks = true,
      loadRealEquipUpgrade = true,
      loadKitBeforeHooks = true,
    })
    local g = r.fx.g
    local h = r.game:SeatHero(1)
    g.GetEquippedWeapon = function() return g.GameState.PrimaryWeaponName end
    g.GetWeaponUpgradeLevel = function() return 1 end
    g.TraitRarityData = { WeaponRarityUpgradeOrder = { "Common" } }
    g.GameState.LastWeaponUpgradeName = {
      WeaponSuit = "SuitHexAspect",
      WeaponStaffSwing = "StaffClearCastAspect",
    }
    g.TraitData = {
      SuitHexAspect = { Name = "SuitHexAspect", IsWeaponEnchantment = true, LinkedSpell = "MoonBeam" },
      StaffClearCastAspect = { Name = "StaffClearCastAspect", IsWeaponEnchantment = true },
      SpellMoonBeamTrait = { Name = "SpellMoonBeamTrait" },
    }
    g.WeaponSets.HeroPrimaryWeapons = { "WeaponStaffSwing", "WeaponAxe", "WeaponDagger", "WeaponTorch", "WeaponLob", "WeaponSuit" }
    for _, w in ipairs(g.WeaponSets.HeroPrimaryWeapons) do
      g.WeaponData[w] = g.WeaponData[w] or {}
      g.WeaponSets.HeroWeaponSets[w] = g.WeaponSets.HeroWeaponSets[w] or {}
    end
    g.GameState.PrimaryWeaponName = "WeaponSuit"
    h.Weapons = { WeaponSuit = true }
    h.Traits = { deepCopy(g.TraitData.SuitHexAspect), deepCopy(g.TraitData.SpellMoonBeamTrait) }
    g.SpellData = {
      MoonBeam = {
        Name = "MoonBeam",
        TraitName = "SpellMoonBeamTrait",
        Talents = { Repeatable = { "MoonBeamDamageTalent", "MoonBeamCountTalent" } },
      },
    }
    g.SpellTalentData = { TalentTreeStructures = { { Name = "probe", Structure = { { {} }, { {} } } } } }
    g.ShallowCopyTable = deepCopy
    g.GetTalentRarity = function() return "Common" end
    g.GetRandomValue = function(t) return t[1] end
    g.RemoveRandomValue = function(t) return table.remove(t, 1) end
    g.IncrementTableValue = function(t, k) t[k] = (t[k] or 0) + 1 end
    loadRetailFunction("SpellLogic.lua", "CreateTalentTree", r.retailEnv)
    loadRetailFunction("SpellLogic.lua", "UpdateTalentPointInvestedCache", r.retailEnv)
    loadRetailFunction("WeaponUpgradeLogic.lua", "UnequipLinkedSpell", r.retailEnv)
    for _, n in ipairs({ "RemoveTableValues", "OverwriteTableKeys" }) do
      loadRetailFunction("UtilityLogic.lua", n, r.retailEnv)
    end
    g.ToLookup = function(t)
      local s = {}
      for _, v in ipairs(t) do s[v] = true end
      return s
    end
    h.SlottedSpell = { Name = "MoonBeam", Talents = g.CreateTalentTree(g.SpellData.MoonBeam) }
    for _, col in ipairs(h.SlottedSpell.Talents) do col[1].Invested = true end
    g.GetHeroTrait = function(n)
      for _, v in pairs(h.Traits) do if v.Name == n then return v end end
    end
    g.SpellUnreadyPresentation = function() end
    g.UpdateSpellActiveStatus = function() end
    g.UpdateTalentPointInvestedCache()
    g.MapState.EquippedWeapons = { WeaponSuit = true }
    local native = { WeaponSuit = true }
    local failBudget = (mode == "transient_fault") and 1 or ((mode == "persistent_fault") and 3 or 0)
    g.EquipWeapon = function(a)
      if not a.Names then return end
      for _, n in ipairs(a.Names) do native[n] = true end
    end
    g.UnequipWeapon = function(a)
      if a.Names and failBudget > 0 then
        failBudget = failBudget - 1
        error("first engine equip failed")
      end
      for _, n in ipairs(a.Names or {}) do native[n] = nil end
    end
    g.HasAnyAspectUnlocked = function() return false end

    local done, err = nil, nil
    local function start()
      g.thread(function()
        done, err = pcall(function()
          r.game:InSeatContext(1, g.UseWeaponKit, { Name = "WeaponStaffSwing", ObjectId = 9771 }, {}, h)
        end)
      end)
    end
    start()
    r.stepFrames(240)
    if mode == "control" then
      eq(done, true, tag .. ": control succeeds cleanly")
    else
      eq(done, false, tag .. ": fault propagated")
      ok(tostring(err):find("first engine equip failed", 1, true) ~= nil, tag .. ": fault reason preserved")
    end
    if mode == "transient_fault" then
      eq(native.WeaponSuit, nil, tag .. ": transient fault reconciled native immediately")
      eq(g.MapState.EquippedWeapons.WeaponSuit, nil, tag .. ": transient fault reconciled MapState immediately")
    end
    failBudget = 0
    start()
    r.stepFrames(240)
    eq(done, true, tag .. ": retry succeeds cleanly (" .. tostring(err) .. ")")
    eq(g.GameState.PrimaryWeaponName, "WeaponStaffSwing", tag .. ": PrimaryWeaponName == WeaponStaffSwing")
    eq(native.WeaponStaffSwing, true, tag .. ": native has WeaponStaffSwing")
    eq(g.MapState.EquippedWeapons.WeaponStaffSwing, true, tag .. ": MapState has WeaponStaffSwing")
    eq(native.WeaponSuit, nil, tag .. ": native removed WeaponSuit")
    eq(g.MapState.EquippedWeapons.WeaponSuit, nil, tag .. ": MapState removed WeaponSuit")
    eq(h.Weapons.WeaponSuit, nil, tag .. ": hero.Weapons removed WeaponSuit")
    eq(r.tryWalk(1).accepted, true, tag .. ": Seat 1 walks freely")
  end

  -- 29d. Major #4 (r30_live_tree, r30_live_tree_control):
  --      Rollback MUST keep the live hero.SlottedSpell table identity so queued
  --      TalentScreen.QueuedTalents nodes stay attached to the hero's live tree.
  for _, pressBeforeRollback in ipairs({ true, false }) do
    local tag = pressBeforeRollback and "29d-live-tree" or "29d-control"
    local r = makeCase25Rig({
      loadEquipBeforeHooks = true,
      loadAspectBeforeHooks = true,
      loadRealEquipUpgrade = true,
      loadKitBeforeHooks = true,
    })
    local g = r.fx.g
    local h = r.game:SeatHero(1)
    g.GetEquippedWeapon = function() return g.GameState.PrimaryWeaponName end
    g.GetWeaponUpgradeLevel = function() return 1 end
    g.TraitRarityData = { WeaponRarityUpgradeOrder = { "Common" } }
    g.GameState.LastWeaponUpgradeName = {
      WeaponSuit = "SuitHexAspect",
      WeaponStaffSwing = "StaffClearCastAspect",
    }
    g.TraitData = {
      SuitHexAspect = { Name = "SuitHexAspect", IsWeaponEnchantment = true, LinkedSpell = "MoonBeam" },
      StaffClearCastAspect = { Name = "StaffClearCastAspect", IsWeaponEnchantment = true },
      SpellMoonBeamTrait = { Name = "SpellMoonBeamTrait" },
    }
    g.WeaponSets.HeroPrimaryWeapons = { "WeaponStaffSwing", "WeaponSuit" }
    for _, w in ipairs(g.WeaponSets.HeroPrimaryWeapons) do
      g.WeaponData[w] = g.WeaponData[w] or {}
      g.WeaponSets.HeroWeaponSets[w] = g.WeaponSets.HeroWeaponSets[w] or {}
    end
    g.GameState.PrimaryWeaponName = "WeaponSuit"
    h.Weapons = { WeaponSuit = true }
    h.Traits = { deepCopy(g.TraitData.SuitHexAspect), deepCopy(g.TraitData.SpellMoonBeamTrait) }
    g.SpellData = {
      MoonBeam = {
        Name = "MoonBeam",
        TraitName = "SpellMoonBeamTrait",
        Talents = { Repeatable = { "MoonBeamDamageTalent", "MoonBeamCountTalent" } },
      },
    }
    g.SpellTalentData = { TalentTreeStructures = { { Name = "probe", Structure = { { {} }, { {} } } } } }
    g.ShallowCopyTable = deepCopy
    g.GetTalentRarity = function() return "Common" end
    g.GetRandomValue = function(t) return t[1] end
    g.RemoveRandomValue = function(t) return table.remove(t, 1) end
    g.IncrementTableValue = function(t, k) t[k] = (t[k] or 0) + 1 end
    loadRetailFunction("SpellLogic.lua", "CreateTalentTree", r.retailEnv)
    loadRetailFunction("SpellLogic.lua", "UpdateTalentPointInvestedCache", r.retailEnv)
    loadRetailFunction("WeaponUpgradeLogic.lua", "UnequipLinkedSpell", r.retailEnv)
    h.SlottedSpell = { Name = "MoonBeam", Talents = g.CreateTalentTree(g.SpellData.MoonBeam) }
    for _, col in ipairs(h.SlottedSpell.Talents) do col[1].Invested = true end
    g.GetHeroTrait = function(n)
      for _, v in pairs(h.Traits) do if v.Name == n then return v end end
    end
    g.SpellUnreadyPresentation = function() end
    g.UpdateSpellActiveStatus = function() end
    g.UpdateTalentPointInvestedCache()

    local done, err = nil, nil
    g.thread(function()
      done, err = pcall(function()
        r.game:InSeatContext(1, g.UseWeaponKit, { Name = "WeaponStaffSwing", ObjectId = 9771 }, {}, h)
      end)
    end)
    for _ = 1, 30 do
      r.stepFrames(1)
      if not g.HeroHasTrait("SuitHexAspect") then break end
    end
    eq(err, nil, tag .. ": no error before independent EquipWeaponUpgrade")
    g.EquipWeaponUpgrade(h)
    g.SetConfigOption = function() end
    g.RecreateTalentTree = function() end
    g.UpdateTalentContextualAction = function() end
    g.SetAlpha = function() end
    g.UpdateAdditionalTalentPointButton = function() end
    loadRetailFunction("TalentScreenLogic.lua", "OnTalentPressed", r.retailEnv)
    loadRetailFunction("TalentScreenLogic.lua", "TryCloseTalentTree", r.retailEnv)
    local sc = {
      Name = "TalentScreen",
      Components = { TalentPin = { Id = 111 }, TalentHover = { Id = 112 } },
      DefaultTalentScale = 1,
      QueuedTalents = {},
      KeepOpen = true,
    }
    g.ActiveScreens.TalentScreen = sc
    g.ScreenAnchors.TalentScreen = sc
    local btn = { Id = 113, Valid = true, TalentColumn = 1, TalentRow = 1 }
    local spellBeforeRollback = h.SlottedSpell
    local selected = h.SlottedSpell.Talents[1][1]
    g.TraitData[selected.Name] = { Name = selected.Name }
    g.CurrentRun.NumTalentPoints = 1
    if pressBeforeRollback then
      g.thread(function() r.game:InSeatContext(1, g.OnTalentPressed, sc, btn) end)
      eq(sc.QueuedTalents[1], selected, tag .. ": first node queued before rollback")
    end
    g.EquipPlayerWeapon = function() error("pre-commit equipment error") end
    r.stepFrames(180)
    eq(done, false, tag .. ": pre-commit equipment error propagated")
    eq(h.SlottedSpell, spellBeforeRollback, tag .. ": live SlottedSpell table identity preserved across rollback")
    if not pressBeforeRollback then
      selected = h.SlottedSpell.Talents[1][1]
      g.thread(function() r.game:InSeatContext(1, g.OnTalentPressed, sc, btn) end)
    end
    local second = h.SlottedSpell.Talents[2][1]
    g.TraitData[second.Name] = { Name = second.Name }
    btn.TalentColumn = 2
    g.thread(function() r.game:InSeatContext(1, g.OnTalentPressed, sc, btn) end)
    eq(second.Invested, true, tag .. ": second node committed")
    eq(g.HeroHasTrait(selected.Name), true, tag .. ": queued talent trait granted")
    eq(h.SlottedSpell.Talents[1][1].Invested, true, tag .. ": queued talent invested in live tree")
  end

  -- 29e. Major #5 (r30_charge, r30_charge_control, r30_fire, r30_fire_control):
  --      Restoring SuitHexAspect alongside newer accepted TimeSlow MUST remove the
  --      side-effect SpellMoonBeamTrait (and WeaponSpellMoonBeam) so retail
  --      SpellCheckCharges and SpellFire both select TimeSlow / SpellTimeSlowTrait.
  for _, checkKind in ipairs({ "charge", "fire" }) do
    for _, triggerRollback in ipairs({ true, false }) do
      local tag = ("29e-%s-%s"):format(checkKind, triggerRollback and "rollback" or "control")
      local r = makeCase25Rig({
        loadEquipBeforeHooks = true,
        loadAspectBeforeHooks = true,
        loadRealEquipUpgrade = true,
        loadKitBeforeHooks = true,
      })
      local g = r.fx.g
      local h = r.game:SeatHero(1)
      g.GetEquippedWeapon = function() return g.GameState.PrimaryWeaponName end
      g.GetWeaponUpgradeLevel = function() return 1 end
      g.TraitRarityData = { WeaponRarityUpgradeOrder = { "Common" } }
      g.GameState.LastWeaponUpgradeName = {
        WeaponSuit = "SuitHexAspect",
        WeaponStaffSwing = "StaffClearCastAspect",
      }
      g.TraitData = {
        SuitHexAspect = { Name = "SuitHexAspect", IsWeaponEnchantment = true, LinkedSpell = "MoonBeam" },
        StaffClearCastAspect = { Name = "StaffClearCastAspect", IsWeaponEnchantment = true },
        SpellMoonBeamTrait = { Name = "SpellMoonBeamTrait" },
        SpellTimeSlowTrait = { Name = "SpellTimeSlowTrait" },
      }
      g.WeaponSets.HeroPrimaryWeapons = { "WeaponStaffSwing", "WeaponSuit" }
      for _, w in ipairs(g.WeaponSets.HeroPrimaryWeapons) do
        g.WeaponData[w] = g.WeaponData[w] or {}
        g.WeaponSets.HeroWeaponSets[w] = g.WeaponSets.HeroWeaponSets[w] or {}
      end
      g.GameState.PrimaryWeaponName = "WeaponSuit"
      h.Weapons = { WeaponSuit = true }
      h.Traits = { deepCopy(g.TraitData.SuitHexAspect), deepCopy(g.TraitData.SpellMoonBeamTrait) }
      g.SpellData = {
        MoonBeam = {
          Name = "MoonBeam",
          TraitName = "SpellMoonBeamTrait",
          Talents = { Repeatable = { "MoonBeamDamageTalent", "MoonBeamCountTalent" } },
        },
        TimeSlow = {
          Name = "TimeSlow",
          TraitName = "SpellTimeSlowTrait",
          Talents = { Repeatable = { "TimeSlowDamageTalent", "TimeSlowDurationTalent" } },
        },
      }
      g.SpellTalentData = { TalentTreeStructures = { { Name = "probe", Structure = { { {} }, { {} } } } } }
      g.ShallowCopyTable = deepCopy
      g.GetTalentRarity = function() return "Common" end
      g.GetRandomValue = function(t) return t[1] end
      g.RemoveRandomValue = function(t) return table.remove(t, 1) end
      g.IncrementTableValue = function(t, k) t[k] = (t[k] or 0) + 1 end
      loadRetailFunction("SpellLogic.lua", "CreateTalentTree", r.retailEnv)
      loadRetailFunction("SpellLogic.lua", "UpdateTalentPointInvestedCache", r.retailEnv)
      loadRetailFunction("WeaponUpgradeLogic.lua", "UnequipLinkedSpell", r.retailEnv)
      h.SlottedSpell = { Name = "MoonBeam", Talents = g.CreateTalentTree(g.SpellData.MoonBeam) }
      for _, col in ipairs(h.SlottedSpell.Talents) do col[1].Invested = true end
      g.GetHeroTrait = function(n)
        for _, v in pairs(h.Traits) do if v.Name == n then return v end end
      end
      g.SpellUnreadyPresentation = function() end
      g.UpdateSpellActiveStatus = function() end
      g.UpdateTalentPointInvestedCache()

      local done, err = nil, nil
      g.thread(function()
        done, err = pcall(function()
          r.game:InSeatContext(1, g.UseWeaponKit, { Name = "WeaponStaffSwing", ObjectId = 9771 }, {}, h)
        end)
      end)
      for _ = 1, 30 do
        r.stepFrames(1)
        if not g.HeroHasTrait("SuitHexAspect") then break end
      end
      eq(err, nil, tag .. ": no error before accepting TimeSlow")

      local baseAdd = g.AddTraitToHero
      g.AddTraitToHero = function(a)
        local t = baseAdd(a)
        if a.TraitName == "SpellMoonBeamTrait" or a.TraitName == "SpellTimeSlowTrait" then
          local entry = g.GetHeroTrait(a.TraitName)
          entry.Slot = "Spell"
          if checkKind == "charge" then
            entry.PreEquipWeapons = {
              a.TraitName == "SpellMoonBeamTrait" and "WeaponSpellMoonBeam" or "WeaponSpellTimeSlow",
            }
          end
        end
        return t
      end
      assert(r.game:OpenSpellOffer(1, { { SpellName = "TimeSlow", TraitName = "SpellTimeSlowTrait" } }))
      local res, why = r.game:HandleSpellChoose(1, { t = "E_SPELL_CHOOSE", spellIdx = 1 })
      assert(res, why)
      if triggerRollback then
        g.KillNonPersistentThreads()
        eq(g.HeroHasTrait("SuitHexAspect"), true, tag .. ": SuitHexAspect restored")
      end
      eq(h.SlottedSpell.Name, "TimeSlow", tag .. ": TimeSlow remains SlottedSpell")
      eq(g.HeroHasTrait("SpellTimeSlowTrait"), true, tag .. ": SpellTimeSlowTrait present")
      eq(g.HeroHasTrait("SpellMoonBeamTrait"), false, tag .. ": stale SpellMoonBeamTrait cleaned up")

      if checkKind == "charge" then
        local disabled = nil
        g.GetWeaponData = function(_, n) return { Name = n } end
        g.GetManaSpendCost = function() return 100 end
        g.CurrentRun.SpellCharge = 0
        g.StartCooldownBuff = function() end
        g.TraitUIActivateTrait = function() end
        g.SetAnimationFrameTarget = function() end
        g.SetWeaponProperty = function(a)
          if a.Property == "Enabled" and not a.Value then disabled = a.WeaponName end
        end
        loadRetailFunction("SpellLogic.lua", "SpellCheckCharges", r.retailEnv)
        g.SpellCheckCharges(h, {})
        eq(disabled, "WeaponSpellTimeSlow", tag .. ": SpellCheckCharges disables WeaponSpellTimeSlow")
      else
        local observed = nil
        g.OnSpellFired = function() end
        g.StartCooldownBuff = function() end
        g.SpellUnreadyPresentation = function(t) observed = t.Name end
        g.notifyExistingWaiters = function() end
        loadRetailFunction("SpellLogic.lua", "SpellFire", r.retailEnv)
        g.SpellFire(h, { Name = "WeaponSpellTimeSlow" })
        eq(observed, "SpellTimeSlowTrait", tag .. ": SpellFire presents SpellTimeSlowTrait")
      end
    end
  end

  -- 29f. Moderate #6 (r30_first, r30_first_control):
  --      Pre-commit native EquipWeapon failure MUST roll back GameState.WeaponsTouched
  --      so retrying an untouched weapon still triggers FirstTimeWeaponPickupPresentation once.
  for _, injectFault in ipairs({ true, false }) do
    local tag = injectFault and "29f-fault" or "29f-control"
    local r = makeCase25Rig({
      loadEquipBeforeHooks = true,
      loadAspectBeforeHooks = true,
      loadRealEquipUpgrade = true,
      loadKitBeforeHooks = true,
    })
    local g = r.fx.g
    local h = r.game:SeatHero(1)
    g.GetEquippedWeapon = function() return g.GameState.PrimaryWeaponName end
    g.GetWeaponUpgradeLevel = function() return 1 end
    g.TraitRarityData = { WeaponRarityUpgradeOrder = { "Common" } }
    g.GameState.LastWeaponUpgradeName = {
      WeaponSuit = "SuitHexAspect",
      WeaponStaffSwing = "StaffClearCastAspect",
    }
    g.TraitData = {
      SuitHexAspect = { Name = "SuitHexAspect", IsWeaponEnchantment = true, LinkedSpell = "MoonBeam" },
      StaffClearCastAspect = { Name = "StaffClearCastAspect", IsWeaponEnchantment = true },
      SpellMoonBeamTrait = { Name = "SpellMoonBeamTrait" },
    }
    g.WeaponSets.HeroPrimaryWeapons = { "WeaponStaffSwing", "WeaponSuit" }
    for _, w in ipairs(g.WeaponSets.HeroPrimaryWeapons) do
      g.WeaponData[w] = g.WeaponData[w] or {}
      g.WeaponSets.HeroWeaponSets[w] = g.WeaponSets.HeroWeaponSets[w] or {}
    end
    g.GameState.PrimaryWeaponName = "WeaponSuit"
    h.Weapons = { WeaponSuit = true }
    h.Traits = { deepCopy(g.TraitData.SuitHexAspect), deepCopy(g.TraitData.SpellMoonBeamTrait) }
    g.SpellData = {
      MoonBeam = {
        Name = "MoonBeam",
        TraitName = "SpellMoonBeamTrait",
        Talents = { Repeatable = { "MoonBeamDamageTalent", "MoonBeamCountTalent" } },
      },
    }
    g.SpellTalentData = { TalentTreeStructures = { { Name = "probe", Structure = { { {} }, { {} } } } } }
    g.ShallowCopyTable = deepCopy
    g.GetTalentRarity = function() return "Common" end
    g.GetRandomValue = function(t) return t[1] end
    g.RemoveRandomValue = function(t) return table.remove(t, 1) end
    g.IncrementTableValue = function(t, k) t[k] = (t[k] or 0) + 1 end
    loadRetailFunction("SpellLogic.lua", "CreateTalentTree", r.retailEnv)
    loadRetailFunction("SpellLogic.lua", "UpdateTalentPointInvestedCache", r.retailEnv)
    loadRetailFunction("WeaponUpgradeLogic.lua", "UnequipLinkedSpell", r.retailEnv)
    for _, n in ipairs({ "RemoveTableValues", "OverwriteTableKeys" }) do
      loadRetailFunction("UtilityLogic.lua", n, r.retailEnv)
    end
    g.ToLookup = function(t)
      local s = {}
      for _, v in ipairs(t) do s[v] = true end
      return s
    end
    h.SlottedSpell = { Name = "MoonBeam", Talents = g.CreateTalentTree(g.SpellData.MoonBeam) }
    for _, col in ipairs(h.SlottedSpell.Talents) do col[1].Invested = true end
    g.GetHeroTrait = function(n)
      for _, v in pairs(h.Traits) do if v.Name == n then return v end end
    end
    g.SpellUnreadyPresentation = function() end
    g.UpdateSpellActiveStatus = function() end
    g.UpdateTalentPointInvestedCache()
    g.MapState.EquippedWeapons = { WeaponSuit = true }
    local native = { WeaponSuit = true }
    local fault = injectFault
    g.EquipWeapon = function(a)
      if not a.Names then return end
      if fault then
        fault = false
        error("first engine equip failed")
      end
      for _, n in ipairs(a.Names) do native[n] = true end
    end
    g.UnequipWeapon = function(a)
      for _, n in ipairs(a.Names or {}) do native[n] = nil end
    end
    g.HasAnyAspectUnlocked = function() return false end
    loadRetailFunction("UpgradeLogic.lua", "IsWeaponUntouched", r.retailEnv)
    g.GameState.WeaponsTouched.WeaponStaffSwing = nil
    local first = 0
    g.FirstTimeWeaponPickupPresentation = function() first = first + 1 end

    local done, err = nil, nil
    local function start()
      g.thread(function()
        done, err = pcall(function()
          r.game:InSeatContext(1, g.UseWeaponKit, { Name = "WeaponStaffSwing", ObjectId = 9771 }, {}, h)
        end)
      end)
    end
    start()
    r.stepFrames(240)
    if injectFault then
      eq(done, false, tag .. ": first attempt threw")
      eq(g.GameState.WeaponsTouched.WeaponStaffSwing, nil, tag .. ": WeaponsTouched rolled back on pre-commit failure")
      eq(first, 0, tag .. ": FirstTimeWeaponPickupPresentation not called on failure")
    else
      eq(done, true, tag .. ": control first attempt succeeded")
      eq(first, 1, tag .. ": FirstTimeWeaponPickupPresentation called once on control")
    end
    start()
    r.stepFrames(240)
    eq(done, true, tag .. ": second call succeeded (" .. tostring(err) .. ")")
    eq(native.WeaponStaffSwing, true, tag .. ": staff equipped in engine")
    eq(g.MapState.EquippedWeapons.WeaponStaffSwing, true, tag .. ": staff published to MapState")
    eq(native.WeaponSuit, nil, tag .. ": WeaponSuit removed from engine")
    eq(first, 1, tag .. ": FirstTimeWeaponPickupPresentation invoked exactly once")
  end
end)

-- ============================================================================
-- Test 30: Astra R31 Closure — CallFunctionName/OnUsed & ThreadInSeatContext
--          Reloaded Kit, Restored Linked Aspect Next Swap, Concurrent Shop
--          Purchase livePrimary, Witness Cache Invalidation, Locked Prototype
--          Wrapper & Native Spell Unequip Consistency
-- ============================================================================
runTest("30. Astra R31 Closure: CallFunctionName/OnUsed & ThreadInSeatContext kit re-attach, non-dangling LinkedSpell swap, concurrent WeaponAxe preservation, witness cache, locked prototype & spell native parity", function()
  -- 30a. Blocker #1 (r31_save, r31_save_control, r31_onused, r31_onused_control, r31_thread):
  --      Reloading UseWeaponKit/PickupWeaponKit/PickupWeaponKitInteractPresentation onto
  --      the plain game table BEFORE RefreshHooks and invoking via retail OnUsed
  --      (CallFunctionName) or ThreadInSeatContext MUST still re-attach and abort stale swaps
  --      so incoming WeaponAxe + Codex survive both LoadMap+H2TSaveRandomInit and LoadMapInternal.
  for _, mode in ipairs({ "save", "save_control", "onused", "onused_control", "thread" }) do
    local tag = "30a-" .. mode
    local r = makeCase25Rig({ loadEquipBeforeHooks = true, loadKitBeforeHooks = true })
    local g = r.fx.g
    local h = r.game:SeatHero(1)
    for _, e in ipairs({
      { "InteractLogic.lua", "UseWeaponKit" },
      { "InteractLogic.lua", "PickupWeaponKit" },
      { "InteractPresentation.lua", "PickupWeaponKitInteractPresentation" },
    }) do
      loadRetailFunction(e[1], e[2], r.retailEnv)
    end
    g.CodexData = { Weapons = { Entries = { WeaponStaffSwing = {}, WeaponAxe = {} } } }
    g.CodexStatus = { Enabled = true, SelectedEntryNames = { Weapons = "WeaponAxe" } }
    loadRetailFunction("CodexLogic.lua", "SelectCodexEntry", r.retailEnv)

    local kit = { Name = "WeaponStaffSwing", ObjectId = 9773, OnUsedFunctionName = "UseWeaponKit", ManualRecordUse = true }
    local f = assert(io.open(SCRIPTS_DIR .. "/InteractLogic.lua", "r"))
    local script = f:read("*a")
    f:close()
    local iOn = assert(script:find("OnUsed{", 1, true))
    local jOn = assert(script:find("function UseNPCPostTextLines", iOn, true))
    local onUsedEvent = nil
    g.OnUsed = function(t) onUsedEvent = t[1] end
    assert(load(script:sub(iOn, jOn - 1), "retail-OnUsed", "t", r.retailEnv))()

    if mode == "save" or mode == "save_control" then
      local savedRun = deepCopy(g.CurrentRun)
      savedRun.Hero.Weapons = { WeaponAxe = true }
      local savedGs = deepCopy(g.GameState)
      savedGs.PrimaryWeaponName = "WeaponAxe"
      r.game.h2tPendingRestore = { map = "F_Combat02", gameState = savedGs, run = savedRun }
      local internal = g.LoadMapInternal
      g.LoadMapInternal = function(a)
        r.game:H2TSaveRandomInit(function() end)
        return internal(a)
      end
      g.thread(g.LoadMap, { Name = "F_Combat02" })
      ok(r.getRoom().Name ~= "F_Combat02", tag .. ": LoadMap still in pre-transition wait")
      if mode == "save_control" then
        r.game:RefreshHooks()
      end
      g.thread(onUsedEvent, { TriggeredByTable = kit, UserTable = h, triggeredById = 9773 })
      r.game:RefreshHooks()
      for _ = 1, 20 do
        r.stepFrames(1)
        if r.getRoom().Name == "F_Combat02" then break end
      end
      eq(g.CurrentRun, savedRun, tag .. ": H2TSaveRandomInit restored savedRun")
      eq(g.GameState.PrimaryWeaponName, "WeaponAxe", tag .. ": saved WeaponAxe active after load")
      g.CheckRoomExitsReady(r.getRoom())
    else
      if mode == "onused_control" then
        r.game:RefreshHooks()
      end
      if mode == "thread" then
        assert(r.game:ThreadInSeatContext(1, g.UseWeaponKit, { Name = "WeaponStaffSwing", ObjectId = 9773 }, {}, h))
      else
        g.thread(onUsedEvent, { TriggeredByTable = kit, UserTable = h, triggeredById = 9773 })
      end
      r.stepFrames(4)
      eq(r.heldBlock(1, "PickupWeaponKit"), true, tag .. ": PickupWeaponKit held before direct transition")
      r.game:RefreshHooks()
      g.LoadMapInternal({ Name = "F_Combat02" })
      g.CheckRoomExitsReady(r.getRoom())
      g.GameState.PrimaryWeaponName = "WeaponAxe"
      h.Weapons = { WeaponAxe = true }
    end
    r.stepFrames(300)
    eq(g.GameState.PrimaryWeaponName, "WeaponAxe", tag .. ": incoming WeaponAxe survives stale kit")
    eq(g.CodexStatus.SelectedEntryNames.Weapons, "WeaponAxe", tag .. ": incoming Codex survives stale kit")
    eq(r.tryWalk(1).accepted, true, tag .. ": Seat 1 walks freely")
  end

  -- 30b. Major #2 (r31_aspect_load, r31_aspect) & 30f. Moderate #6 (r31_spell_native, r31_spell_native_control):
  --      Restoring SuitHexAspect after accepting TimeSlow MUST NOT leave a dangling
  --      LinkedSpell="MoonBeam" (so subsequent Suit->Staff swap succeeds cleanly without
  --      crashing UnequipLinkedSpell) and MUST NOT leave WeaponSpellMoonBeam in native/MapState.
  for _, mode in ipairs({ "aspect_load", "aspect_error", "spell_native_fault", "spell_native_control" }) do
    local tag = "30b-" .. mode
    local r = makeCase25Rig({
      loadEquipBeforeHooks = true,
      loadAspectBeforeHooks = true,
      loadRealEquipUpgrade = true,
      loadKitBeforeHooks = true,
    })
    local g = r.fx.g
    local h = r.game:SeatHero(1)
    g.GetEquippedWeapon = function() return g.GameState.PrimaryWeaponName end
    g.GetWeaponUpgradeLevel = function() return 1 end
    g.TraitRarityData = { WeaponRarityUpgradeOrder = { "Common" } }
    g.GameState.LastWeaponUpgradeName = {
      WeaponSuit = "SuitHexAspect",
      WeaponStaffSwing = "StaffClearCastAspect",
    }
    g.TraitData = {
      SuitHexAspect = { Name = "SuitHexAspect", IsWeaponEnchantment = true, LinkedSpell = "MoonBeam" },
      StaffClearCastAspect = { Name = "StaffClearCastAspect", IsWeaponEnchantment = true },
      SpellMoonBeamTrait = { Name = "SpellMoonBeamTrait" },
      SpellTimeSlowTrait = { Name = "SpellTimeSlowTrait" },
    }
    g.WeaponSets.HeroPrimaryWeapons = { "WeaponStaffSwing", "WeaponAxe", "WeaponDagger", "WeaponTorch", "WeaponLob", "WeaponSuit" }
    for _, w in ipairs(g.WeaponSets.HeroPrimaryWeapons) do
      g.WeaponData[w] = g.WeaponData[w] or {}
      g.WeaponSets.HeroWeaponSets[w] = g.WeaponSets.HeroWeaponSets[w] or {}
    end
    g.GameState.PrimaryWeaponName = "WeaponSuit"
    h.Weapons = { WeaponSuit = true }
    h.Traits = { deepCopy(g.TraitData.SuitHexAspect), deepCopy(g.TraitData.SpellMoonBeamTrait) }
    g.SpellData = {
      MoonBeam = {
        Name = "MoonBeam",
        TraitName = "SpellMoonBeamTrait",
        Talents = { Repeatable = { "MoonBeamDamageTalent", "MoonBeamCountTalent" } },
      },
      TimeSlow = {
        Name = "TimeSlow",
        TraitName = "SpellTimeSlowTrait",
        Talents = { Repeatable = { "TimeSlowDamageTalent", "TimeSlowDurationTalent" } },
      },
    }
    g.SpellTalentData = { TalentTreeStructures = { { Name = "probe", Structure = { { {} }, { {} } } } } }
    g.ShallowCopyTable = deepCopy
    g.GetTalentRarity = function() return "Common" end
    g.GetRandomValue = function(t) return t[1] end
    g.RemoveRandomValue = function(t) return table.remove(t, 1) end
    g.IncrementTableValue = function(t, k) t[k] = (t[k] or 0) + 1 end
    loadRetailFunction("SpellLogic.lua", "CreateTalentTree", r.retailEnv)
    loadRetailFunction("SpellLogic.lua", "UpdateTalentPointInvestedCache", r.retailEnv)
    loadRetailFunction("WeaponUpgradeLogic.lua", "UnequipLinkedSpell", r.retailEnv)
    h.SlottedSpell = { Name = "MoonBeam", Talents = g.CreateTalentTree(g.SpellData.MoonBeam) }
    for _, col in ipairs(h.SlottedSpell.Talents) do col[1].Invested = true end
    g.GetHeroTrait = function(n)
      for _, v in pairs(h.Traits) do if v.Name == n then return v end end
    end
    g.SpellUnreadyPresentation = function() end
    g.UpdateSpellActiveStatus = function() end
    g.UpdateTalentPointInvestedCache()

    local done, err = nil, nil
    local function start()
      g.thread(function()
        done, err = pcall(function()
          r.game:InSeatContext(1, g.UseWeaponKit, { Name = "WeaponStaffSwing", ObjectId = 9771 }, {}, h)
        end)
      end)
    end
    start()
    for _ = 1, 30 do
      r.stepFrames(1)
      if not g.HeroHasTrait("SuitHexAspect") then break end
    end
    eq(err, nil, tag .. ": no error before accepting TimeSlow")
    eq(g.HeroHasTrait("SuitHexAspect"), false, tag .. ": SuitHexAspect stripped")

    local engine = { WeaponSpellTimeSlow = false }
    local throwAtCleanup = (mode == "spell_native_fault")
    g.GameData = g.GameData or {}
    g.GameData.MissingPackages = {}
    loadRetailFunction("TraitLogic.lua", "EquipReferencedWeapons", r.retailEnv)
    local oldEquip, oldUnequip = g.EquipWeapon, g.UnequipWeapon
    g.EquipWeapon = function(a)
      if a.Name then engine[a.Name] = true end
      return oldEquip(a)
    end
    g.UnequipWeapon = function(a)
      if a.Name then
        if throwAtCleanup and a.Name == "WeaponSpellMoonBeam" then
          throwAtCleanup = false
          error("unequip linked spell failed")
        end
        engine[a.Name] = nil
      end
      return oldUnequip(a)
    end
    local baseAdd = g.AddTraitToHero
    g.AddTraitToHero = function(a)
      local t = baseAdd(a)
      if t then
        for k, v in pairs(g.TraitData[a.TraitName] or {}) do t[k] = v end
      end
      if a.TraitName == "SpellMoonBeamTrait" or a.TraitName == "SpellTimeSlowTrait" then
        local entry = g.GetHeroTrait(a.TraitName)
        entry.Slot = "Spell"
        entry.PreEquipWeapons = {
          a.TraitName == "SpellMoonBeamTrait" and "WeaponSpellMoonBeam" or "WeaponSpellTimeSlow",
        }
        g.EquipReferencedWeapons(entry)
      end
      return t
    end
    assert(r.game:OpenSpellOffer(1, { { SpellName = "TimeSlow", TraitName = "SpellTimeSlowTrait" } }))
    local res, why = r.game:HandleSpellChoose(1, { t = "E_SPELL_CHOOSE", spellIdx = 1 })
    assert(res, why)
    eq(h.SlottedSpell.Name, "TimeSlow", tag .. ": TimeSlow accepted")

    local stockEquip = g.EquipPlayerWeapon
    if mode == "aspect_load" then
      g.thread(g.LoadMap, { Name = "F_Combat02" })
      r.stepFrames(240)
      eq(r.getRoom().Name, "F_Combat02", tag .. ": transitioned to F_Combat02")
    else
      g.EquipPlayerWeapon = function() error("before staff equip") end
      r.stepFrames(200)
      eq(done, false, tag .. ": pre-commit equip error propagated")
      g.EquipPlayerWeapon = stockEquip
    end
    eq(h.SlottedSpell.Name, "TimeSlow", tag .. ": TimeSlow preserved after rollback")
    eq(g.TraitData.SuitHexAspect.LinkedSpell, "MoonBeam", tag .. ": global TraitData.SuitHexAspect untouched")
    eq(engine.WeaponSpellMoonBeam, nil, tag .. ": WeaponSpellMoonBeam absent from native engine")
    eq(g.MapState.EquippedWeapons.WeaponSpellMoonBeam, nil, tag .. ": WeaponSpellMoonBeam absent from MapState")
    eq(g.HeroHasTrait("SpellMoonBeamTrait"), false, tag .. ": SpellMoonBeamTrait absent from hero")
    eq(g.HeroHasTrait("SuitHexAspect"), true, tag .. ": SuitHexAspect restored on hero")

    if mode == "aspect_load" or mode == "aspect_error" then
      done, err = nil, nil
      start()
      r.stepFrames(300)
      eq(done, true, tag .. ": subsequent Suit->Staff swap completes (" .. tostring(err) .. ")")
      eq(g.GameState.PrimaryWeaponName, "WeaponStaffSwing", tag .. ": staff equipped on retry")
      eq(h.SlottedSpell and h.SlottedSpell.Name, "TimeSlow", tag .. ": TimeSlow survives subsequent swap")
      eq(r.tryWalk(1).accepted, true, tag .. ": Seat 1 walks freely")
    end
  end

  -- 30c. Major #3 (r31_shop, r31_shop_control):
  --      A concurrent DoWeaponShopPurchase(WeaponAxe) while an older staff pickup is
  --      suspended MUST survive when the older staff pickup's native EquipWeapon throws
  --      before committing.
  for _, purchaseBeforeStaff in ipairs({ false, true }) do
    local tag = purchaseBeforeStaff and "30c-control" or "30c-overlap"
    local r = makeCase25Rig({
      loadEquipBeforeHooks = true,
      loadAspectBeforeHooks = true,
      loadRealEquipUpgrade = true,
      loadKitBeforeHooks = true,
    })
    local g = r.fx.g
    local h = r.game:SeatHero(1)
    g.GetEquippedWeapon = function() return g.GameState.PrimaryWeaponName end
    g.GetWeaponUpgradeLevel = function() return 1 end
    g.TraitRarityData = { WeaponRarityUpgradeOrder = { "Common" } }
    g.GameState.LastWeaponUpgradeName = {
      WeaponSuit = "SuitHexAspect",
      WeaponStaffSwing = "StaffClearCastAspect",
    }
    g.TraitData = {
      SuitHexAspect = { Name = "SuitHexAspect", IsWeaponEnchantment = true, LinkedSpell = "MoonBeam" },
      StaffClearCastAspect = { Name = "StaffClearCastAspect", IsWeaponEnchantment = true },
      SpellMoonBeamTrait = { Name = "SpellMoonBeamTrait" },
    }
    g.WeaponSets.HeroPrimaryWeapons = { "WeaponStaffSwing", "WeaponAxe", "WeaponDagger", "WeaponTorch", "WeaponLob", "WeaponSuit" }
    for _, w in ipairs(g.WeaponSets.HeroPrimaryWeapons) do
      g.WeaponData[w] = g.WeaponData[w] or {}
      g.WeaponSets.HeroWeaponSets[w] = g.WeaponSets.HeroWeaponSets[w] or {}
    end
    g.GameState.PrimaryWeaponName = "WeaponSuit"
    h.Weapons = { WeaponSuit = true }
    h.Traits = { deepCopy(g.TraitData.SuitHexAspect), deepCopy(g.TraitData.SpellMoonBeamTrait) }
    g.SpellData = {
      MoonBeam = {
        Name = "MoonBeam",
        TraitName = "SpellMoonBeamTrait",
        Talents = { Repeatable = { "MoonBeamDamageTalent", "MoonBeamCountTalent" } },
      },
    }
    g.SpellTalentData = { TalentTreeStructures = { { Name = "probe", Structure = { { {} }, { {} } } } } }
    g.ShallowCopyTable = deepCopy
    g.GetTalentRarity = function() return "Common" end
    g.GetRandomValue = function(t) return t[1] end
    g.RemoveRandomValue = function(t) return table.remove(t, 1) end
    g.IncrementTableValue = function(t, k) t[k] = (t[k] or 0) + 1 end
    loadRetailFunction("SpellLogic.lua", "CreateTalentTree", r.retailEnv)
    loadRetailFunction("SpellLogic.lua", "UpdateTalentPointInvestedCache", r.retailEnv)
    loadRetailFunction("WeaponUpgradeLogic.lua", "UnequipLinkedSpell", r.retailEnv)
    for _, n in ipairs({ "RemoveTableValues", "OverwriteTableKeys" }) do
      loadRetailFunction("UtilityLogic.lua", n, r.retailEnv)
    end
    g.ToLookup = function(t)
      local s = {}
      for _, v in ipairs(t) do s[v] = true end
      return s
    end
    h.SlottedSpell = { Name = "MoonBeam", Talents = g.CreateTalentTree(g.SpellData.MoonBeam) }
    for _, col in ipairs(h.SlottedSpell.Talents) do col[1].Invested = true end
    g.GetHeroTrait = function(n)
      for _, v in pairs(h.Traits) do if v.Name == n then return v end end
    end
    g.SpellUnreadyPresentation = function() end
    g.UpdateSpellActiveStatus = function() end
    g.UpdateTalentPointInvestedCache()
    g.MapState.EquippedWeapons = { WeaponSuit = true }
    local native = { WeaponSuit = true }
    local fault = true
    g.EquipWeapon = function(a)
      if not a.Names then return end
      if fault and a.Names[1] == "WeaponStaffSwing" then
        fault = false
        error("first engine equip failed")
      end
      for _, n in ipairs(a.Names) do native[n] = true end
    end
    g.UnequipWeapon = function(a)
      for _, n in ipairs(a.Names or {}) do native[n] = nil end
    end
    g.HasAnyAspectUnlocked = function() return false end

    local done, err = nil, nil
    local function startStaff()
      g.thread(function()
        done, err = pcall(function()
          r.game:InSeatContext(1, g.UseWeaponKit, { Name = "WeaponStaffSwing", ObjectId = 9771 }, {}, h)
        end)
      end)
    end
    local function buyAxe()
      for _, n in ipairs({
        "WeaponShopPurchasePreActivatePresentation",
        "WeaponShopPurchasePostActivatePresentation",
        "RequestPreRunLoadoutChangeSave",
        "ActivateConditionalItem",
        "UpdateAffordabilityStatus",
      }) do
        g[n] = function() end
      end
      g.MapState.WeaponKits = {}
      g.WeaponData.WeaponAxe.Name = "WeaponAxe"
      g.R31ShopActivate = function() return { Name = "WeaponAxe", ObjectId = 9772 } end
      loadRetailFunction("WeaponShopLogic.lua", "DoWeaponShopPurchase", r.retailEnv)
      r.game:InSeatContext(1, g.DoWeaponShopPurchase, {}, { Data = { Name = "WeaponAxe", OnActivateFunctionName = "R31ShopActivate" } })
      eq(g.GameState.PrimaryWeaponName, "WeaponAxe", tag .. ": DoWeaponShopPurchase committed WeaponAxe")
      ok(h.Weapons.WeaponAxe and native.WeaponAxe and g.MapState.EquippedWeapons.WeaponAxe, tag .. ": WeaponAxe live in all 3 views")
    end

    if purchaseBeforeStaff then
      buyAxe()
      startStaff()
      for _ = 1, 30 do
        r.stepFrames(1)
        if not g.HeroHasTrait("SuitHexAspect") then break end
      end
    else
      startStaff()
      for _ = 1, 30 do
        r.stepFrames(1)
        if not g.HeroHasTrait("SuitHexAspect") then break end
      end
      buyAxe()
    end
    r.stepFrames(240)
    eq(done, false, tag .. ": staff native EquipWeapon error propagated")
    ok(tostring(err):find("first engine equip failed", 1, true) ~= nil, tag .. ": expected fault message")
    eq(native.WeaponAxe, true, tag .. ": WeaponAxe stays equipped in native engine")
    eq(g.MapState.EquippedWeapons.WeaponAxe, true, tag .. ": WeaponAxe stays in MapState.EquippedWeapons")
    eq(g.GameState.PrimaryWeaponName, "WeaponAxe", tag .. ": PrimaryWeaponName remains WeaponAxe")
    eq(h.Weapons.WeaponAxe, true, tag .. ": hero.Weapons retains WeaponAxe")
  end

  -- 30d. Major #4 (r31_open_gate, r31_gate_control, r31_rebind, r31_rebind_control):
  --      Witness-validated cache MUST invalidate when a mutable wrapper's target changes
  --      (dispatcher->retail re-attaches room gate; retail->dispatcher prevents recursion).
  do
    local r = makeCase25Rig({ loadEquipBeforeHooks = true, loadKitBeforeHooks = true })
    local g = r.fx.g
    local Hooks = r.fx.env.import("hack/hooks.lua")
    local retail = Hooks.original(r.game:Hooks(), g, "CheckRoomExitsReady")
    local registry = { ready = g.CheckRoomExitsReady }
    local wrapper = function(...) return registry.ready(...) end
    g.CheckRoomExitsReady = wrapper
    r.game:RefreshHooks()
    local sc = { Name = "TalentScreen", KeepOpen = true, ReadOnly = true }
    g.ActiveScreens.TalentScreen = sc
    g.ScreenAnchors.TalentScreen = sc
    eq(g.CheckRoomExitsReady(r.getRoom()), false, "30d-gate: initially blocked with ReadOnly TalentScreen")
    registry.ready = retail
    r.game:RefreshHooks()
    eq(g.CheckRoomExitsReady(r.getRoom()), false, "30d-gate: stays blocked after registry.ready rebounds to retail")
  end
  do
    local r = makeCase25Rig({ loadEquipBeforeHooks = true, loadKitBeforeHooks = true })
    local g = r.fx.g
    local calls = 0
    local saved = g.CheckRoomExitsReady
    local registry = { ready = function() return true end }
    local function wrapper(...)
      calls = calls + 1
      if calls > 1 then error("30d-rebind: room readiness wrapper re-entered") end
      return registry.ready(...)
    end
    g.CheckRoomExitsReady = wrapper
    r.game:InSeatContext(1, function() end)
    registry.ready = saved
    r.game:RefreshHooks()
    local okCall, res = pcall(g.CheckRoomExitsReady, r.getRoom())
    eq(okCall, true, "30d-rebind: CheckRoomExitsReady completes without cycle")
    eq(res, true, "30d-rebind: ready room returns true")
    eq(calls, 1, "30d-rebind: wrapper invoked exactly once")
  end

  -- 30e. Major #5 (r31_locked):
  --      Prototype wrapper with __metatable = "locked" on the forwarding instance itself
  --      MUST be detected via debug.getmetatable without installing a cycle.
  do
    local r = makeCase25Rig({ loadEquipBeforeHooks = true, loadKitBeforeHooks = true })
    local g = r.fx.g
    local calls = 0
    local registry = setmetatable({}, { __index = { ready = g.CheckRoomExitsReady }, __metatable = "locked" })
    local function wrapper(...)
      calls = calls + 1
      if calls > 1 then error("30e-locked: room readiness wrapper re-entered") end
      return registry.ready(...)
    end
    g.CheckRoomExitsReady = wrapper
    r.game:RefreshHooks()
    local okCall, res = pcall(g.CheckRoomExitsReady, r.getRoom())
    eq(okCall, true, "30e-locked: CheckRoomExitsReady completes cleanly")
    eq(res, true, "30e-locked: ready room returns true")
    eq(calls, 1, "30e-locked: locked prototype wrapper called exactly once")
  end
end)

-- ============================================================================
-- Test 31: Astra R32 Closure — Unhooked CallFunctionName+Kit Co-Room Tracking,
--          Hooks Cycle Unwrap & __index Shadow Witness, Newer Aspect Retention,
--          DoWeaponShopPurchase Rollback & Partial UnequipLinkedSpell Restore
-- ============================================================================
runTest("31. Astra R32 Closure: unhooked OnUsed+CallFunctionName co-room abort, hooks cycle unwrap & __index shadow witness, newer shop aspect retention, DoWeaponShopPurchase rollback & partial UnequipLinkedSpell weapon restore", function()
  -- 31a. Blocker #1 (r32_event, r32_event_control):
  --      Reloading UseWeaponKit/PickupWeaponKit/PickupWeaponKitInteractPresentation AND
  --      CallFunctionName during LoadMap pre-transition wait, starting retail OnUsed before
  --      RefreshHooks -> seatBlock AddInputBlock co-room tracking MUST abort the stale swap
  --      on destination resume so incoming WeaponAxe + Codex survive and Seat 1 walks freely.
  for _, mode in ipairs({ "unhooked_event", "event_control" }) do
    local tag = "31a-" .. mode
    local r = makeCase25Rig({ loadEquipBeforeHooks = true, loadKitBeforeHooks = true })
    local g = r.fx.g
    local h = r.game:SeatHero(1)
    g.CodexData = { Weapons = { Entries = { WeaponStaffSwing = {}, WeaponAxe = {} } } }
    g.CodexStatus = { Enabled = true, SelectedEntryNames = { Weapons = "WeaponAxe" } }
    loadRetailFunction("CodexLogic.lua", "SelectCodexEntry", r.retailEnv)
    local kit = { Name = "WeaponStaffSwing", ObjectId = 9773, OnUsedFunctionName = "UseWeaponKit", ManualRecordUse = true }
    local f = assert(io.open(SCRIPTS_DIR .. "/InteractLogic.lua", "r"))
    local script = f:read("*a")
    f:close()
    local iOn = assert(script:find("OnUsed{", 1, true))
    local jOn = assert(script:find("function UseNPCPostTextLines", iOn, true))
    local event = nil
    g.OnUsed = function(t) event = t[1] end
    assert(load(script:sub(iOn, jOn - 1), "retail-OnUsed", "t", r.retailEnv))()

    local savedRun = deepCopy(g.CurrentRun)
    savedRun.Hero.Weapons = { WeaponAxe = true }
    local savedGs = deepCopy(g.GameState)
    savedGs.PrimaryWeaponName = "WeaponAxe"
    r.game.h2tPendingRestore = { map = "F_Combat02", gameState = savedGs, run = savedRun }
    local internal = g.LoadMapInternal
    g.LoadMapInternal = function(a)
      r.game:H2TSaveRandomInit(function() end)
      return internal(a)
    end
    g.thread(g.LoadMap, { Name = "F_Combat02" })
    ok(r.getRoom().Name ~= "F_Combat02", tag .. ": LoadMap still in pre-transition wait")
    for _, e in ipairs({
      { "InteractLogic.lua", "UseWeaponKit" },
      { "InteractLogic.lua", "PickupWeaponKit" },
      { "InteractPresentation.lua", "PickupWeaponKitInteractPresentation" },
    }) do
      loadRetailFunction(e[1], e[2], r.retailEnv)
    end
    r.retailEnv._G = g
    loadRetailFunction("EventLogic.lua", "CallFunctionName", r.retailEnv)
    if mode == "event_control" then
      r.game:RefreshHooks()
    end
    g.thread(event, { TriggeredByTable = kit, UserTable = h, triggeredById = 9773 })
    r.game:RefreshHooks()
    for _ = 1, 20 do
      r.stepFrames(1)
      if r.getRoom().Name == "F_Combat02" then break end
    end
    eq(g.CurrentRun, savedRun, tag .. ": H2TSaveRandomInit restored savedRun")
    eq(g.GameState.PrimaryWeaponName, "WeaponAxe", tag .. ": saved WeaponAxe active at arrival")
    g.CheckRoomExitsReady(r.getRoom())
    r.stepFrames(300)
    eq(g.GameState.PrimaryWeaponName, "WeaponAxe", tag .. ": incoming weapon survives stale unhooked kit")
    eq(g.CodexStatus.SelectedEntryNames.Weapons, "WeaponAxe", tag .. ": incoming codex survives stale unhooked kit")
    eq(r.tryWalk(1).accepted, true, tag .. ": Seat 1 walks freely in destination room")
  end

  -- 31b. Major #2 (r32_cycle):
  --      Mutable wrapper adopted when pointing to retail, then rebound back to dispatcher,
  --      MUST unwrap cleanly on RefreshHooks without recursing.
  do
    local r = makeCase25Rig({ loadEquipBeforeHooks = true, loadKitBeforeHooks = true })
    local g = r.fx.g
    local Hooks = r.fx.env.import("hack/hooks.lua")
    local retail = Hooks.original(r.game:Hooks(), g, "CheckRoomExitsReady")
    local saved = g.CheckRoomExitsReady
    local registry = { ready = saved }
    local count = 0
    local wrapper = function(...)
      count = count + 1
      if count > 4 then error("31b: recursive readiness") end
      return registry.ready(...)
    end
    g.CheckRoomExitsReady = wrapper
    r.game:RefreshHooks()
    local sc = { Name = "TalentScreen", KeepOpen = true, ReadOnly = true }
    g.ActiveScreens.TalentScreen = sc
    g.ScreenAnchors.TalentScreen = sc
    eq(g.CheckRoomExitsReady(r.getRoom()), false, "31b: initially blocked with ReadOnly TalentScreen")
    registry.ready = retail
    r.game:RefreshHooks()
    registry.ready = saved
    r.game:RefreshHooks()
    g.ActiveScreens.TalentScreen = nil
    g.ScreenAnchors.TalentScreen = nil
    eq(g.CheckRoomExitsReady(r.getRoom()), true, "31b: room ready after close with zero recursion")
  end

  -- 31c. Major #3 (r32_shadow):
  --      Raw field assignment shadowing an __index prototype dispatcher MUST invalidate
  --      the witness in O(1) and re-attach CheckRoomExitsReady so open screen stays blocking.
  do
    local r = makeCase25Rig({ loadEquipBeforeHooks = true, loadKitBeforeHooks = true })
    local g = r.fx.g
    local Hooks = r.fx.env.import("hack/hooks.lua")
    local retail = Hooks.original(r.game:Hooks(), g, "CheckRoomExitsReady")
    local registry = setmetatable({}, { __index = { ready = g.CheckRoomExitsReady } })
    local wrapper = function(...) return registry.ready(...) end
    g.CheckRoomExitsReady = wrapper
    r.game:RefreshHooks()
    local sc = { Name = "TalentScreen", KeepOpen = true, ReadOnly = true }
    g.ActiveScreens.TalentScreen = sc
    g.ScreenAnchors.TalentScreen = sc
    eq(g.CheckRoomExitsReady(r.getRoom()), false, "31c: initially blocked with ReadOnly TalentScreen")
    registry.ready = retail
    r.game:RefreshHooks()
    eq(g.CheckRoomExitsReady(r.getRoom()), false, "31c: room stays blocked after raw shadow rebind")
  end

  -- 31d. Major #4 (r32_shop_load, r32_shop_load_control, r32_shop_aspect):
  --      Buying a newer aspect (SuitMarkCritAspect) via DoWeaponShopPurchase while a
  --      WeaponStaffSwing swap is suspended MUST NOT have SuitHexAspect + MoonBeam
  --      reinstated when the staff swap cancels (LoadMap) or faults before commit.
  for _, mode in ipairs({ "shop_load", "shop_load_control", "shop_aspect_fault" }) do
    local tag = "31d-" .. mode
    local r = makeCase25Rig({
      loadEquipBeforeHooks = true,
      loadAspectBeforeHooks = true,
      loadRealEquipUpgrade = true,
      loadKitBeforeHooks = true,
    })
    local g = r.fx.g
    local h = r.game:SeatHero(1)
    g.GetEquippedWeapon = function() return g.GameState.PrimaryWeaponName end
    g.GetWeaponUpgradeLevel = function() return 1 end
    g.TraitRarityData = { WeaponRarityUpgradeOrder = { "Common" } }
    g.GameState.LastWeaponUpgradeName = {
      WeaponSuit = "SuitHexAspect",
      WeaponStaffSwing = "StaffClearCastAspect",
    }
    g.TraitData = {
      SuitHexAspect = { Name = "SuitHexAspect", IsWeaponEnchantment = true, LinkedSpell = "MoonBeam" },
      SuitMarkCritAspect = { Name = "SuitMarkCritAspect", RequiredWeapon = "WeaponSuit", IsWeaponEnchantment = true },
      StaffClearCastAspect = { Name = "StaffClearCastAspect", IsWeaponEnchantment = true },
      SpellMoonBeamTrait = { Name = "SpellMoonBeamTrait" },
    }
    g.WeaponSets.HeroPrimaryWeapons = { "WeaponStaffSwing", "WeaponAxe", "WeaponDagger", "WeaponTorch", "WeaponLob", "WeaponSuit" }
    for _, w in ipairs(g.WeaponSets.HeroPrimaryWeapons) do
      g.WeaponData[w] = g.WeaponData[w] or {}
      g.WeaponSets.HeroWeaponSets[w] = g.WeaponSets.HeroWeaponSets[w] or {}
    end
    g.WeaponData.WeaponSuit.Name = "WeaponSuit"
    g.GameState.PrimaryWeaponName = "WeaponSuit"
    h.Weapons = { WeaponSuit = true }
    h.Traits = { deepCopy(g.TraitData.SuitHexAspect), deepCopy(g.TraitData.SpellMoonBeamTrait) }
    g.SpellData = {
      MoonBeam = {
        Name = "MoonBeam",
        TraitName = "SpellMoonBeamTrait",
        Talents = { Repeatable = { "MoonBeamDamageTalent", "MoonBeamCountTalent" } },
      },
    }
    g.SpellTalentData = { TalentTreeStructures = { { Name = "probe", Structure = { { {} }, { {} } } } } }
    g.ShallowCopyTable = deepCopy
    g.GetTalentRarity = function() return "Common" end
    g.GetRandomValue = function(t) return t[1] end
    g.RemoveRandomValue = function(t) return table.remove(t, 1) end
    g.IncrementTableValue = function(t, k) t[k] = (t[k] or 0) + 1 end
    loadRetailFunction("SpellLogic.lua", "CreateTalentTree", r.retailEnv)
    loadRetailFunction("SpellLogic.lua", "UpdateTalentPointInvestedCache", r.retailEnv)
    loadRetailFunction("WeaponUpgradeLogic.lua", "UnequipLinkedSpell", r.retailEnv)
    for _, n in ipairs({ "RemoveTableValues", "OverwriteTableKeys" }) do
      loadRetailFunction("UtilityLogic.lua", n, r.retailEnv)
    end
    h.SlottedSpell = { Name = "MoonBeam", Talents = g.CreateTalentTree(g.SpellData.MoonBeam) }
    for _, col in ipairs(h.SlottedSpell.Talents) do col[1].Invested = true end
    g.GetHeroTrait = function(n)
      for _, v in pairs(h.Traits) do if v.Name == n then return v end end
    end
    g.SpellUnreadyPresentation = function() end
    g.UpdateSpellActiveStatus = function() end
    g.UpdateTalentPointInvestedCache()
    g.MapState.EquippedWeapons = { WeaponSuit = true }
    local native = { WeaponSuit = true }
    local fault = true
    g.EquipWeapon = function(a)
      if not a.Names then return end
      if fault and a.Names[1] == "WeaponStaffSwing" then
        fault = false
        error("first engine equip failed")
      end
      for _, n in ipairs(a.Names) do native[n] = true end
    end
    g.UnequipWeapon = function(a)
      for _, n in ipairs(a.Names or {}) do native[n] = nil end
    end
    g.HasAnyAspectUnlocked = function() return false end

    local done, err = nil, nil
    local function startStaffSwap()
      g.thread(function()
        done, err = pcall(function()
          r.game:InSeatContext(1, g.UseWeaponKit, { Name = "WeaponStaffSwing", ObjectId = 9771 }, {}, h)
        end)
      end)
    end
    local function buyMarkCritAspect()
      for _, n in ipairs({
        "WeaponShopPurchasePreActivatePresentation", "WeaponShopPurchasePostActivatePresentation",
        "RequestPreRunLoadoutChangeSave", "ActivateConditionalItem", "UpdateAffordabilityStatus",
      }) do
        g[n] = function() end
      end
      g.MapState.WeaponKits = {}
      g.R32ShopActivate = function() return { Name = "WeaponAxe", ObjectId = 9772 } end
      loadRetailFunction("WeaponShopLogic.lua", "DoWeaponShopPurchase", r.retailEnv)
      r.game:InSeatContext(1, g.DoWeaponShopPurchase, {}, {
        Data = { Name = "SuitMarkCritAspect", OnActivateFunctionName = "R32ShopActivate" },
      })
      eq(g.GameState.LastWeaponUpgradeName.WeaponSuit, "SuitMarkCritAspect", tag .. ": shop selected SuitMarkCritAspect")
      eq(g.HeroHasTrait("SuitMarkCritAspect"), true, tag .. ": SuitMarkCritAspect equipped")
      eq(g.HeroHasTrait("SuitHexAspect"), false, tag .. ": SuitHexAspect unequipped")
    end

    if mode ~= "shop_load_control" then
      startStaffSwap()
      for _ = 1, 30 do
        r.stepFrames(1)
        if not g.HeroHasTrait("SuitHexAspect") then break end
      end
    end
    buyMarkCritAspect()
    if mode == "shop_aspect_fault" then
      r.stepFrames(240)
      eq(done, false, tag .. ": staff swap faulted as expected")
      ok(tostring(err):find("first engine equip failed", 1, true) ~= nil, tag .. ": expected fault message")
    else
      g.thread(g.LoadMap, { Name = "F_Combat02" })
      r.stepFrames(240)
      eq(r.getRoom().Name, "F_Combat02", tag .. ": reached destination room")
    end
    eq(g.GameState.LastWeaponUpgradeName.WeaponSuit, "SuitMarkCritAspect", tag .. ": SuitMarkCritAspect stays configured")
    eq(g.HeroHasTrait("SuitMarkCritAspect"), true, tag .. ": SuitMarkCritAspect preserved")
    eq(g.HeroHasTrait("SuitHexAspect"), false, tag .. ": displaced SuitHexAspect NOT re-granted")
    eq(h.SlottedSpell, nil, tag .. ": displaced MoonBeam NOT re-granted")
  end

  -- 31e. Major #5 (r32_shop_failure):
  --      DoWeaponShopPurchase failing natively before commit MUST restore SuitHexAspect
  --      and MoonBeam alongside PrimaryWeaponName = WeaponSuit.
  do
    local r = makeCase25Rig({
      loadEquipBeforeHooks = true,
      loadAspectBeforeHooks = true,
      loadRealEquipUpgrade = true,
      loadKitBeforeHooks = true,
    })
    local g = r.fx.g
    local h = r.game:SeatHero(1)
    g.GetEquippedWeapon = function() return g.GameState.PrimaryWeaponName end
    g.GetWeaponUpgradeLevel = function() return 1 end
    g.TraitRarityData = { WeaponRarityUpgradeOrder = { "Common" } }
    g.GameState.LastWeaponUpgradeName = {
      WeaponSuit = "SuitHexAspect",
      WeaponStaffSwing = "StaffClearCastAspect",
    }
    g.TraitData = {
      SuitHexAspect = { Name = "SuitHexAspect", IsWeaponEnchantment = true, LinkedSpell = "MoonBeam" },
      StaffClearCastAspect = { Name = "StaffClearCastAspect", IsWeaponEnchantment = true },
      SpellMoonBeamTrait = { Name = "SpellMoonBeamTrait" },
    }
    g.WeaponSets.HeroPrimaryWeapons = { "WeaponStaffSwing", "WeaponAxe", "WeaponDagger", "WeaponTorch", "WeaponLob", "WeaponSuit" }
    for _, w in ipairs(g.WeaponSets.HeroPrimaryWeapons) do
      g.WeaponData[w] = g.WeaponData[w] or {}
      g.WeaponSets.HeroWeaponSets[w] = g.WeaponSets.HeroWeaponSets[w] or {}
    end
    g.WeaponData.WeaponAxe.Name = "WeaponAxe"
    g.GameState.PrimaryWeaponName = "WeaponSuit"
    h.Weapons = { WeaponSuit = true }
    h.Traits = { deepCopy(g.TraitData.SuitHexAspect), deepCopy(g.TraitData.SpellMoonBeamTrait) }
    g.SpellData = {
      MoonBeam = {
        Name = "MoonBeam",
        TraitName = "SpellMoonBeamTrait",
        Talents = { Repeatable = { "MoonBeamDamageTalent", "MoonBeamCountTalent" } },
      },
    }
    g.SpellTalentData = { TalentTreeStructures = { { Name = "probe", Structure = { { {} }, { {} } } } } }
    g.ShallowCopyTable = deepCopy
    g.GetTalentRarity = function() return "Common" end
    g.GetRandomValue = function(t) return t[1] end
    g.RemoveRandomValue = function(t) return table.remove(t, 1) end
    g.IncrementTableValue = function(t, k) t[k] = (t[k] or 0) + 1 end
    loadRetailFunction("SpellLogic.lua", "CreateTalentTree", r.retailEnv)
    loadRetailFunction("SpellLogic.lua", "UpdateTalentPointInvestedCache", r.retailEnv)
    loadRetailFunction("WeaponUpgradeLogic.lua", "UnequipLinkedSpell", r.retailEnv)
    for _, n in ipairs({ "RemoveTableValues", "OverwriteTableKeys" }) do
      loadRetailFunction("UtilityLogic.lua", n, r.retailEnv)
    end
    h.SlottedSpell = { Name = "MoonBeam", Talents = g.CreateTalentTree(g.SpellData.MoonBeam) }
    for _, col in ipairs(h.SlottedSpell.Talents) do col[1].Invested = true end
    g.GetHeroTrait = function(n)
      for _, v in pairs(h.Traits) do if v.Name == n then return v end end
    end
    g.SpellUnreadyPresentation = function() end
    g.UpdateSpellActiveStatus = function() end
    g.UpdateTalentPointInvestedCache()
    g.MapState.EquippedWeapons = { WeaponSuit = true }
    local native = { WeaponSuit = true }
    g.EquipWeapon = function(a)
      if not a.Names then return end
      if a.Names[1] == "WeaponAxe" then error("first engine equip failed") end
      for _, n in ipairs(a.Names) do native[n] = true end
    end
    g.UnequipWeapon = function(a)
      for _, n in ipairs(a.Names or {}) do native[n] = nil end
    end
    for _, n in ipairs({
      "WeaponShopPurchasePreActivatePresentation", "WeaponShopPurchasePostActivatePresentation",
      "RequestPreRunLoadoutChangeSave", "ActivateConditionalItem", "UpdateAffordabilityStatus",
    }) do
      g[n] = function() end
    end
    g.MapState.WeaponKits = {}
    g.R32ShopActivate = function() return { Name = "WeaponAxe", ObjectId = 9772 } end
    loadRetailFunction("WeaponShopLogic.lua", "DoWeaponShopPurchase", r.retailEnv)

    local origSpellName = h.SlottedSpell.Name
    local okShop, msgShop = pcall(function()
      r.game:InSeatContext(1, g.DoWeaponShopPurchase, {}, {
        Data = { Name = "WeaponAxe", OnActivateFunctionName = "R32ShopActivate" },
      })
    end)
    eq(okShop, false, "31e: native EquipWeapon fault propagated from DoWeaponShopPurchase")
    ok(tostring(msgShop):find("first engine equip failed", 1, true) ~= nil, "31e: expected fault message")
    eq(g.GameState.PrimaryWeaponName, "WeaponSuit", "31e: WeaponSuit stays primary")
    eq(native.WeaponSuit, true, "31e: WeaponSuit stays equipped natively")
    eq(g.HeroHasTrait("SuitHexAspect"), true, "31e: SuitHexAspect restored after failed shop equip")
    ok(h.SlottedSpell ~= nil and h.SlottedSpell.Name == origSpellName, "31e: MoonBeam restored after failed shop equip")
    eq(h.SlottedSpell.Talents[1][1].Invested, true, "31e: MoonBeam invested col 1 preserved")
    eq(h.SlottedSpell.Talents[2][1].Invested, true, "31e: MoonBeam invested col 2 preserved")
  end

  -- 31f. Major #6 (r32_moon_retail, r32_moon_control):
  --      Partial UnequipLinkedSpell failure inside SpellUnreadyPresentation -> StopAnimation
  --      (after UnequipWeapon + MapState.EquippedWeapons[w]=nil, before trait removal) MUST
  --      re-equip WeaponSpellMoonBeam in both native engine and MapState.EquippedWeapons.
  for _, mode in ipairs({ "partial_stop_anim", "control_unequip_fault" }) do
    local tag = "31f-" .. mode
    local r = makeCase25Rig({
      loadEquipBeforeHooks = true,
      loadAspectBeforeHooks = true,
      loadRealEquipUpgrade = true,
      loadKitBeforeHooks = true,
    })
    local g = r.fx.g
    local h = r.game:SeatHero(1)
    g.GetEquippedWeapon = function() return g.GameState.PrimaryWeaponName end
    g.GetWeaponUpgradeLevel = function() return 1 end
    g.TraitRarityData = { WeaponRarityUpgradeOrder = { "Common" } }
    g.GameState.LastWeaponUpgradeName = {
      WeaponSuit = "SuitHexAspect",
      WeaponStaffSwing = "StaffClearCastAspect",
    }
    g.TraitData = {
      SuitHexAspect = { Name = "SuitHexAspect", IsWeaponEnchantment = true, LinkedSpell = "MoonBeam" },
      StaffClearCastAspect = { Name = "StaffClearCastAspect", IsWeaponEnchantment = true },
      SpellMoonBeamTrait = { Name = "SpellMoonBeamTrait" },
    }
    g.WeaponSets.HeroPrimaryWeapons = { "WeaponStaffSwing", "WeaponAxe", "WeaponDagger", "WeaponTorch", "WeaponLob", "WeaponSuit" }
    for _, w in ipairs(g.WeaponSets.HeroPrimaryWeapons) do
      g.WeaponData[w] = g.WeaponData[w] or {}
      g.WeaponSets.HeroWeaponSets[w] = g.WeaponSets.HeroWeaponSets[w] or {}
    end
    g.GameState.PrimaryWeaponName = "WeaponSuit"
    h.Weapons = { WeaponSuit = true }
    h.Traits = { deepCopy(g.TraitData.SuitHexAspect), deepCopy(g.TraitData.SpellMoonBeamTrait) }
    local spellW = "WeaponSpellMoonBeam"
    h.Traits[2].PreEquipWeapons = { spellW }
    g.SpellData = {
      MoonBeam = {
        Name = "MoonBeam",
        TraitName = "SpellMoonBeamTrait",
        Talents = { Repeatable = { "MoonBeamDamageTalent", "MoonBeamCountTalent" } },
      },
    }
    g.SpellTalentData = { TalentTreeStructures = { { Name = "probe", Structure = { { {} }, { {} } } } } }
    g.ShallowCopyTable = deepCopy
    g.GetTalentRarity = function() return "Common" end
    g.GetRandomValue = function(t) return t[1] end
    g.RemoveRandomValue = function(t) return table.remove(t, 1) end
    g.IncrementTableValue = function(t, k) t[k] = (t[k] or 0) + 1 end
    loadRetailFunction("SpellLogic.lua", "CreateTalentTree", r.retailEnv)
    loadRetailFunction("SpellLogic.lua", "UpdateTalentPointInvestedCache", r.retailEnv)
    loadRetailFunction("WeaponUpgradeLogic.lua", "UnequipLinkedSpell", r.retailEnv)
    h.SlottedSpell = { Name = "MoonBeam", Talents = g.CreateTalentTree(g.SpellData.MoonBeam) }
    for _, col in ipairs(h.SlottedSpell.Talents) do col[1].Invested = true end
    g.GetHeroTrait = function(n)
      for _, v in pairs(h.Traits) do if v.Name == n then return v end end
    end
    g.SpellUnreadyPresentation = function() end
    g.UpdateSpellActiveStatus = function() end
    g.UpdateTalentPointInvestedCache()

    local engine = { [spellW] = true }
    g.MapState.EquippedWeapons = { [spellW] = true, WeaponSuit = true }
    local origEquip, origUnequip = g.EquipWeapon, g.UnequipWeapon
    g.EquipWeapon = function(a)
      if a and a.Name then engine[a.Name] = true end
      return origEquip(a)
    end
    local seen = false
    if mode == "partial_stop_anim" then
      g.UnequipWeapon = function(a)
        if a and a.Name then engine[a.Name] = nil end
        return origUnequip(a)
      end
      loadRetailFunction("SpellPresentation.lua", "SpellUnreadyPresentation", r.retailEnv)
      local origStop = g.StopAnimation
      g.StopAnimation = function(a)
        if a and a.Name == "HexReadyLoop" then
          seen = true
          error("presentation fault")
        end
        if origStop then return origStop(a) end
      end
    else
      g.UnequipWeapon = function(a)
        if a and a.Name then
          seen = true
          error("presentation fault")
        end
        return origUnequip(a)
      end
    end

    local done, err = nil, nil
    g.thread(function()
      done, err = pcall(function()
        r.game:InSeatContext(1, g.UseWeaponKit, { Name = "WeaponStaffSwing", ObjectId = 9771 }, {}, h)
      end)
    end)
    r.stepFrames(200)
    eq(seen, true, tag .. ": fault triggered")
    eq(done, false, tag .. ": swap fault propagated")
    ok(tostring(err):find("presentation fault", 1, true) ~= nil, tag .. ": expected fault message")
    eq(g.HeroHasTrait("SuitHexAspect"), true, tag .. ": SuitHexAspect preserved")
    ok(h.SlottedSpell ~= nil and h.SlottedSpell.Name == "MoonBeam", tag .. ": MoonBeam preserved")
    eq(engine[spellW], true, tag .. ": native WeaponSpellMoonBeam restored")
    eq(g.MapState.EquippedWeapons[spellW], true, tag .. ": MapState.EquippedWeapons[WeaponSpellMoonBeam] restored")
    eq(r.tryWalk(1).accepted, true, tag .. ": Seat 1 walks freely")
  end
end)

-- ============================================================================
-- Test 32: Astra R33 & Opus U-2 Closure — DoWeaponShopPurchase Room Boundary,
--          WeaponShopActivate Ref-Counted Lifecycle, Strong GC-Immune Unhooked
--          Block Claims + Aspect Snapshot, Persistent Co Cleanliness,
--          Symmetric Multi-Owner Overlap, Same-Primary Single-Aspect Rollback,
--          UnequipWeapon Wrapper Tail Fault & Event-Driven Hooks Unwrap
-- ============================================================================
runTest("32. Astra R33 & Opus U-2 Closure: DoWeaponShopPurchase room/lock/single-aspect lifecycle, strong GC-immune unhooked claims & multi-owner overlap, persistent co release, UnequipWeapon tail fault & event-driven hooks unwrap", function()
  local function makeShopWeaponRig()
    local r = makeCase25Rig({
      loadEquipBeforeHooks = true,
      loadAspectBeforeHooks = true,
      loadRealEquipUpgrade = true,
      loadKitBeforeHooks = true,
    })
    local g = r.fx.g
    local h = r.game:SeatHero(1)
    g.GetEquippedWeapon = function() return g.GameState.PrimaryWeaponName end
    g.GetWeaponUpgradeLevel = function() return 1 end
    g.TraitRarityData = { WeaponRarityUpgradeOrder = { "Common" } }
    g.GameState.LastWeaponUpgradeName = {
      WeaponSuit = "SuitHexAspect",
      WeaponStaffSwing = "StaffClearCastAspect",
    }
    g.TraitData = {
      SuitHexAspect = { Name = "SuitHexAspect", IsWeaponEnchantment = true, LinkedSpell = "MoonBeam" },
      SuitMarkCritAspect = { Name = "SuitMarkCritAspect", RequiredWeapon = "WeaponSuit", IsWeaponEnchantment = true },
      StaffClearCastAspect = { Name = "StaffClearCastAspect", IsWeaponEnchantment = true },
      SpellMoonBeamTrait = { Name = "SpellMoonBeamTrait" },
    }
    g.WeaponSets.HeroPrimaryWeapons = { "WeaponStaffSwing", "WeaponAxe", "WeaponDagger", "WeaponTorch", "WeaponLob", "WeaponSuit" }
    for _, w in ipairs(g.WeaponSets.HeroPrimaryWeapons) do
      g.WeaponData[w] = g.WeaponData[w] or {}
      g.WeaponData[w].Name = w
      g.WeaponSets.HeroWeaponSets[w] = g.WeaponSets.HeroWeaponSets[w] or {}
    end
    g.GameState.PrimaryWeaponName = "WeaponSuit"
    h.Weapons = { WeaponSuit = true }
    h.Traits = { deepCopy(g.TraitData.SuitHexAspect), deepCopy(g.TraitData.SpellMoonBeamTrait) }
    g.SpellData = {
      MoonBeam = {
        Name = "MoonBeam",
        TraitName = "SpellMoonBeamTrait",
        Talents = { Repeatable = { "MoonBeamDamageTalent", "MoonBeamCountTalent" } },
      },
    }
    g.SpellTalentData = { TalentTreeStructures = { { Name = "probe", Structure = { { {} }, { {} } } } } }
    g.ShallowCopyTable = deepCopy
    g.GetTalentRarity = function() return "Common" end
    g.GetRandomValue = function(t) return t[1] end
    g.RemoveRandomValue = function(t) return table.remove(t, 1) end
    g.IncrementTableValue = function(t, k) t[k] = (t[k] or 0) + 1 end
    loadRetailFunction("SpellLogic.lua", "CreateTalentTree", r.retailEnv)
    loadRetailFunction("SpellLogic.lua", "UpdateTalentPointInvestedCache", r.retailEnv)
    loadRetailFunction("WeaponUpgradeLogic.lua", "UnequipLinkedSpell", r.retailEnv)
    for _, n in ipairs({ "RemoveTableValues", "OverwriteTableKeys" }) do
      loadRetailFunction("UtilityLogic.lua", n, r.retailEnv)
    end
    g.ToLookup = function(t)
      local s = {}
      for _, v in ipairs(t) do s[v] = true end
      return s
    end
    h.SlottedSpell = { Name = "MoonBeam", Talents = g.CreateTalentTree(g.SpellData.MoonBeam) }
    for _, col in ipairs(h.SlottedSpell.Talents) do col[1].Invested = true end
    g.GetHeroTrait = function(n)
      for _, v in pairs(h.Traits) do if v.Name == n then return v end end
    end
    g.SpellUnreadyPresentation = function() end
    g.UpdateSpellActiveStatus = function() end
    g.UpdateTalentPointInvestedCache()
    g.MapState.EquippedWeapons = { WeaponSuit = true }
    g.HasAnyAspectUnlocked = function() return false end
    return r, g, h
  end

  local function loadShopPurchaseEnv(r, g, useRealPrePres)
    for _, n in ipairs({
      "WeaponShopPurchasePreActivatePresentation", "WeaponShopPurchasePostActivatePresentation",
      "RequestPreRunLoadoutChangeSave", "ActivateConditionalItem", "UpdateAffordabilityStatus",
    }) do
      g[n] = function() end
    end
    g.MapState.WeaponKits = {}
    g.R33ShopActivate = function() return { Name = "WeaponAxe", ObjectId = 9772 } end
    loadRetailFunction("WeaponShopLogic.lua", "DoWeaponShopPurchase", r.retailEnv)
    if useRealPrePres then
      for _, n in ipairs({
        "FreezePlayerUnit", "HideCombatUI", "GetWeaponKit", "PanCamera", "AdjustFullscreenBloom",
        "ShakeScreen", "PlaySound", "PlayVoiceLines", "LegendaryAspectPresentation",
        "FocusCamera", "SetAnimation", "SpawnSkelly",
      }) do
        g[n] = g[n] or function() end
      end
      loadRetailFunction("WeaponShopPresentation.lua", "WeaponShopPurchasePreActivatePresentation", r.retailEnv)
    end
  end

  -- 32a. Blocker #1 (r33_saved_purchase, r33_shop_room):
  --      Pending retail DoWeaponShopPurchase inside WeaponShopPurchasePreActivatePresentation
  --      across LoadMap + H2TSaveRandomInit (or direct LoadMapInternal) MUST abort cleanly
  --      and NEVER overwrite the restored/destination hero's WeaponSuit with WeaponAxe.
  for _, mode in ipairs({ "saved_restore", "direct_load_internal" }) do
    local tag = "32a-" .. mode
    local r, g, _ = makeShopWeaponRig()
    local native = { WeaponSuit = true }
    g.EquipWeapon = function(a)
      if not a or not a.Names then return end
      for _, n in ipairs(a.Names) do native[n] = true end
    end
    g.UnequipWeapon = function(a)
      for _, n in ipairs((a and a.Names) or {}) do native[n] = nil end
    end
    loadShopPurchaseEnv(r, g, true)

    if mode == "saved_restore" then
      local savedRun = deepCopy(g.CurrentRun)
      local savedGs = deepCopy(g.GameState)
      savedGs.PrimaryWeaponName = "WeaponSuit"
      r.game.h2tPendingRestore = { map = "F_Combat02", gameState = savedGs, run = savedRun }
      local origInternal = g.LoadMapInternal
      g.LoadMapInternal = function(a)
        r.game:H2TSaveRandomInit(function() end)
        return origInternal(a)
      end
      g.thread(g.LoadMap, { Name = "F_Combat02" })
      ok(r.getRoom().Name ~= "F_Combat02", tag .. ": LoadMap still in pre-transition wait")
      g.thread(function()
        pcall(function()
          r.game:InSeatContext(1, g.DoWeaponShopPurchase, { OpenedFrom = { ObjectId = 9772 } }, {
            Data = { Name = "WeaponAxe", OnActivateFunctionName = "R33ShopActivate" },
          })
        end)
      end)
      eq(r.heldBlock(1, "WeaponShopActivate"), true, tag .. ": WeaponShopActivate held in presentation")
      for _ = 1, 20 do
        r.stepFrames(1)
        if r.getRoom().Name == "F_Combat02" then break end
      end
      eq(g.CurrentRun, savedRun, tag .. ": saved run installed")
      eq(g.GameState.PrimaryWeaponName, "WeaponSuit", tag .. ": saved weapon is WeaponSuit")
      g.CheckRoomExitsReady(r.getRoom())
    else
      g.thread(function()
        pcall(function()
          r.game:InSeatContext(1, g.DoWeaponShopPurchase, { OpenedFrom = { ObjectId = 9772 } }, {
            Data = { Name = "WeaponAxe", OnActivateFunctionName = "R33ShopActivate" },
          })
        end)
      end)
      r.stepFrames(1)
      eq(r.heldBlock(1, "WeaponShopActivate"), true, tag .. ": WeaponShopActivate held")
      eq(r.tryWalk(1).accepted, false, tag .. ": movement blocked during presentation")
      g.LoadMapInternal({ Name = "F_Combat02" })
      g.CheckRoomExitsReady(r.getRoom())
      eq(r.getRoom().Name, "F_Combat02", tag .. ": reached destination room")
      g.GameState.PrimaryWeaponName = "WeaponSuit"
    end
    r.stepFrames(400)
    eq(g.GameState.PrimaryWeaponName, "WeaponSuit", tag .. ": old shop purchase did NOT overwrite WeaponSuit")
    eq(r.tryWalk(1).accepted, true, tag .. ": Seat 1 walks freely in destination")
  end

  -- 32b. Blocker #2 (r33_cancel_shop, r33_unlock_shop, r33_shop_lock):
  --      Cancelling retail WeaponShopPurchasePreActivatePresentation via ordinary LoadMap
  --      OR faulting native EquipWeapon in the same room MUST release WeaponShopActivate.
  for _, mode in ipairs({ "cancel_loadmap", "same_room_fault" }) do
    local tag = "32b-" .. mode
    local r, g, h = makeShopWeaponRig()
    local native = { WeaponSuit = true }
    local fault = (mode == "same_room_fault")
    g.EquipWeapon = function(a)
      if not a or not a.Names then return end
      if fault and a.Names[1] == "WeaponAxe" then
        fault = false
        error("first engine equip failed")
      end
      for _, n in ipairs(a.Names) do native[n] = true end
    end
    g.UnequipWeapon = function(a)
      for _, n in ipairs((a and a.Names) or {}) do native[n] = nil end
    end
    loadShopPurchaseEnv(r, g, true)

    local done, msg = nil, nil
    g.thread(function()
      done, msg = pcall(function()
        r.game:InSeatContext(1, g.DoWeaponShopPurchase, { OpenedFrom = { ObjectId = 9772 } }, {
          Data = { Name = "WeaponAxe", OnActivateFunctionName = "R33ShopActivate" },
        })
      end)
    end)
    r.stepFrames(1)
    eq(r.heldBlock(1, "WeaponShopActivate"), true, tag .. ": WeaponShopActivate held")
    eq(r.tryWalk(1).accepted, false, tag .. ": movement blocked during presentation")
    if mode == "cancel_loadmap" then
      g.thread(g.LoadMap, { Name = "F_Combat02" })
      r.stepFrames(400)
      eq(r.getRoom().Name, "F_Combat02", tag .. ": transitioned to destination")
      g.CheckRoomExitsReady(r.getRoom())
      eq(r.heldBlock(1, "WeaponShopActivate"), nil, tag .. ": WeaponShopActivate released after LoadMap")
      eq(r.tryWalk(1).accepted, true, tag .. ": Seat 1 walks freely after LoadMap cancel")
    else
      r.stepFrames(400)
      eq(done, false, tag .. ": native fault propagated")
      ok(tostring(msg):find("first engine equip failed", 1, true) ~= nil, tag .. ": expected fault message")
      eq(g.GameState.PrimaryWeaponName, "WeaponSuit", tag .. ": WeaponSuit preserved")
      eq(g.HeroHasTrait("SuitHexAspect"), true, tag .. ": SuitHexAspect restored")
      ok(h.SlottedSpell ~= nil and h.SlottedSpell.Name == "MoonBeam", tag .. ": MoonBeam restored")
      eq(r.heldBlock(1, "WeaponShopActivate"), nil, tag .. ": WeaponShopActivate released on fault")
      eq(r.tryWalk(1).accepted, true, tag .. ": Seat 1 walks freely after failed shop equip")
    end
  end

  -- 32c. Blocker #3 (r33_gc, r33_prune, r33_raw_aspect_control):
  --      Strong ref-counted unhooked block claims survive coroutine GC before prune,
  --      releasing PickupWeaponKit/MelinoeInteractEquip AND restoring SuitHexAspect + MoonBeam.
  for _, mode in ipairs({ "raw_gc", "raw_prune", "refreshed_control" }) do
    local tag = "32c-" .. mode
    local r, g, h = makeShopWeaponRig()
    local kit = { Name = "WeaponStaffSwing", ObjectId = 9773, OnUsedFunctionName = "UseWeaponKit", ManualRecordUse = true }
    local f = assert(io.open(SCRIPTS_DIR .. "/InteractLogic.lua"))
    local script = f:read("*a")
    f:close()
    local i = assert(script:find("OnUsed{", 1, true))
    local j = assert(script:find("function UseNPCPostTextLines", i, true))
    local onUsedFn = nil
    g.OnUsed = function(t) onUsedFn = t[1] end
    assert(load(script:sub(i, j - 1), "retail-OnUsed", "t", r.retailEnv))()
    for _, e in ipairs({
      { "InteractLogic.lua", "UseWeaponKit" },
      { "InteractLogic.lua", "PickupWeaponKit" },
      { "InteractPresentation.lua", "PickupWeaponKitInteractPresentation" },
    }) do
      loadRetailFunction(e[1], e[2], r.retailEnv)
    end
    r.retailEnv._G = g
    loadRetailFunction("EventLogic.lua", "CallFunctionName", r.retailEnv)
    if mode == "refreshed_control" then
      r.game:RefreshHooks()
    end

    g.thread(onUsedFn, { TriggeredByTable = kit, UserTable = h, triggeredById = 9773 })
    for _ = 1, 40 do
      r.stepFrames(1)
      if not g.HeroHasTrait("SuitHexAspect") then break end
    end
    eq(g.HeroHasTrait("SuitHexAspect"), false, tag .. ": SuitHexAspect stripped before cancel")
    eq(h.SlottedSpell, nil, tag .. ": MoonBeam stripped before cancel")
    g.thread(g.LoadMap, { Name = "F_Combat02" })
    r.stepFrames(240)
    if mode == "raw_gc" then
      collectgarbage()
      collectgarbage()
    end
    g.CheckRoomExitsReady(r.getRoom())
    eq(r.heldBlock(1, "PickupWeaponKit"), nil, tag .. ": PickupWeaponKit released")
    eq(r.heldBlock(1, "MelinoeInteractEquip"), nil, tag .. ": MelinoeInteractEquip released")
    eq(g.GameState.PrimaryWeaponName, "WeaponSuit", tag .. ": WeaponSuit preserved")
    eq(g.HeroHasTrait("SuitHexAspect"), true, tag .. ": SuitHexAspect restored")
    ok(h.SlottedSpell ~= nil and h.SlottedSpell.Name == "MoonBeam", tag .. ": MoonBeam restored")
    eq(r.tryWalk(1).accepted, true, tag .. ": Seat 1 walks freely")
  end

  -- 32d. Major #4 (r33_released, r33_released_control):
  --      Releasing the last block of an unhooked claim clears _coStartRoom/_coAbortable
  --      stamped by OnSeatBlockAddInput, so a persistent coroutine can equip in the new room.
  for _, didAddRemove in ipairs({ true, false }) do
    local tag = didAddRemove and "32d-released" or "32d-control"
    local r = makeCase25Rig({ loadEquipBeforeHooks = true, loadKitBeforeHooks = true })
    local g = r.fx.g
    local completed = false
    g.thread(function()
      r.game:InSeatContext(1, function()
        if didAddRemove then
          g.AddInputBlock({ Name = "PickupWeaponKit" })
          g.RemoveInputBlock({ Name = "PickupWeaponKit" })
        end
        g.wait(1.0, "externalWeaponKit", true)
        local okEq = pcall(g.EquipPlayerWeapon, { Name = "WeaponStaffSwing" })
        completed = okEq
      end)
    end)
    eq(r.heldBlock(1, "PickupWeaponKit"), nil, tag .. ": PickupWeaponKit already released")
    eq(r.tryWalk(1).accepted, true, tag .. ": walks before room change")
    g.LoadMapInternal({ Name = "F_Combat02" })
    g.CheckRoomExitsReady(r.getRoom())
    eq(r.tryWalk(1).accepted, true, tag .. ": walks in new room")
    r.stepFrames(160)
    eq(completed, true, tag .. ": persistent coroutine equipped weapon cleanly in new room")
    eq(r.tryWalk(1).accepted, true, tag .. ": walks freely after completion")
  end

  -- 32e. Major #5 (r33_overlap, r33_overlap_control, r33_new_owner, r33_new_owner_control):
  --      Overlapping unhooked block owners keep PickupWeaponKit held until the last live owner
  --      releases, and cross-room pruning of an old unhooked owner NEVER releases a destination owner.
  for _, withFirstStaff in ipairs({ true, false }) do
    local tag = withFirstStaff and "32e-overlap" or "32e-overlap-control"
    local r = makeCase25Rig({ loadEquipBeforeHooks = true, loadKitBeforeHooks = true })
    local g = r.fx.g
    local h = r.game:SeatHero(1)
    for _, e in ipairs({
      { "InteractLogic.lua", "UseWeaponKit" },
      { "InteractLogic.lua", "PickupWeaponKit" },
      { "InteractPresentation.lua", "PickupWeaponKitInteractPresentation" },
      { "EventPresentation.lua", "FirstTimeWeaponPickupPresentation" },
      { "HubPresentation.lua", "PreOpenWeaponUpgradeScreenPresentation" },
    }) do
      loadRetailFunction(e[1], e[2], r.retailEnv)
    end
    local f = assert(io.open(SCRIPTS_DIR .. "/InteractLogic.lua"))
    local script = f:read("*a")
    f:close()
    local i = assert(script:find("OnUsed{", 1, true))
    local j = assert(script:find("function UseNPCPostTextLines", i, true))
    local onUsedFn = nil
    g.OnUsed = function(t) onUsedFn = t[1] end
    assert(load(script:sub(i, j - 1), "retail-OnUsed", "t", r.retailEnv))()
    r.retailEnv._G = g
    loadRetailFunction("EventLogic.lua", "CallFunctionName", r.retailEnv)
    local function startKit(name, id)
      g.thread(function()
        r.game:InSeatContext(1, onUsedFn, {
          TriggeredByTable = {
            Name = name, ObjectId = id, FirstTimeEquipAnimation = "EquipTest",
            OnUsedFunctionName = "UseWeaponKit", ManualRecordUse = true,
          },
          UserTable = h,
          triggeredById = id,
        })
      end)
    end
    g.IsWeaponUntouched = function(name) return name == "WeaponAxe" end
    if withFirstStaff then
      startKit("WeaponStaffSwing", 9871)
    end
    r.stepFrames(5)
    startKit("WeaponAxe", 9872)
    r.stepFrames(32)
    eq(r.tryWalk(1).accepted, false, tag .. ": authority keeps blocking movement during axe reveal")
  end
  for _, withOldOwner in ipairs({ true, false }) do
    local tag = withOldOwner and "32e-new-owner" or "32e-new-owner-control"
    local r = makeCase25Rig({ loadEquipBeforeHooks = true, loadKitBeforeHooks = true })
    local g = r.fx.g
    local function own(dur)
      g.thread(function()
        r.game:InSeatContext(1, function()
          g.AddInputBlock({ Name = "PickupWeaponKit" })
          g.wait(dur, "foreign", true)
          g.RemoveInputBlock({ Name = "PickupWeaponKit" })
        end)
      end)
    end
    if withOldOwner then
      own(0.7)
      eq(r.heldBlock(1, "PickupWeaponKit"), true, tag .. ": old owner holds PickupWeaponKit")
    end
    g.LoadMapInternal({ Name = "F_Combat02" })
    own(1.5)
    eq(r.heldBlock(1, "PickupWeaponKit"), true, tag .. ": new owner holds PickupWeaponKit")
    g.CheckRoomExitsReady(r.getRoom())
    r.stepFrames(55)
    eq(r.heldBlock(1, "PickupWeaponKit"), true, tag .. ": new-room owner survives old-owner prune & expiry")
    eq(r.tryWalk(1).accepted, false, tag .. ": movement stays blocked while new owner is live")
  end

  -- 32f. Major #6 (r33_single_aspect, r33_single_aspect_control):
  --      Failed same-primary aspect purchase rolls back LastWeaponUpgradeName to SuitHexAspect
  --      so exactly 1 suit aspect (SuitHexAspect + MoonBeam) remains; control leaves SuitMarkCritAspect.
  for _, injectFault in ipairs({ true, false }) do
    local tag = injectFault and "32f-fault" or "32f-control"
    local r, g, h = makeShopWeaponRig()
    local baseAdd = g.AddTraitToHero
    g.AddTraitToHero = function(a)
      local t = baseAdd(a)
      if t and a.TraitName == "SuitMarkCritAspect" then t.IsWeaponEnchantment = true end
      return t
    end
    local native = { WeaponSuit = true }
    local fault = injectFault
    g.EquipWeapon = function(a)
      if not a or not a.Names then return end
      if fault and a.Names[1] == "WeaponSuit" then
        fault = false
        error("first engine equip failed")
      end
      for _, n in ipairs(a.Names) do native[n] = true end
    end
    g.UnequipWeapon = function(a)
      for _, n in ipairs((a and a.Names) or {}) do native[n] = nil end
    end
    loadShopPurchaseEnv(r, g, false)

    local okCall, msgCall = pcall(function()
      r.game:InSeatContext(1, g.DoWeaponShopPurchase, {}, {
        Data = { Name = "SuitMarkCritAspect", OnActivateFunctionName = "R33ShopActivate" },
      })
    end)
    local aspectCount = 0
    for _, tr in pairs(h.Traits) do
      if tr.Name == "SuitHexAspect" or tr.Name == "SuitMarkCritAspect" then
        aspectCount = aspectCount + 1
      end
    end
    eq(aspectCount, 1, tag .. ": exactly one suit aspect present")
    if injectFault then
      eq(okCall, false, tag .. ": native fault propagated")
      ok(tostring(msgCall):find("first engine equip failed", 1, true) ~= nil, tag .. ": expected fault message")
      eq(g.GameState.LastWeaponUpgradeName.WeaponSuit, "SuitHexAspect", tag .. ": LastWeaponUpgradeName rolled back")
      eq(g.HeroHasTrait("SuitHexAspect"), true, tag .. ": SuitHexAspect restored")
      eq(g.HeroHasTrait("SuitMarkCritAspect"), false, tag .. ": SuitMarkCritAspect NOT granted")
      ok(h.SlottedSpell ~= nil and h.SlottedSpell.Name == "MoonBeam", tag .. ": MoonBeam restored")
    else
      eq(okCall, true, tag .. ": purchase succeeded")
      eq(g.GameState.LastWeaponUpgradeName.WeaponSuit, "SuitMarkCritAspect", tag .. ": SuitMarkCritAspect selected")
      eq(g.HeroHasTrait("SuitMarkCritAspect"), true, tag .. ": SuitMarkCritAspect equipped")
      eq(g.HeroHasTrait("SuitHexAspect"), false, tag .. ": SuitHexAspect unequipped")
    end
  end

  -- 32g. Moderate #8 (r33_native_tail):
  --      UnequipWeapon wrapper throwing AFTER native removal of WeaponSpellMoonBeam (while
  --      MapState.EquippedWeapons[w] is still true) MUST force native re-equip on rollback.
  do
    local r, g, h = makeShopWeaponRig()
    local spellW = "WeaponSpellMoonBeam"
    local engine = { [spellW] = true }
    h.Traits[2].PreEquipWeapons = { spellW }
    g.MapState.EquippedWeapons = { [spellW] = true, WeaponSuit = true }
    local origEquip, origUnequip = g.EquipWeapon, g.UnequipWeapon
    g.EquipWeapon = function(a)
      if a and a.Name then engine[a.Name] = true end
      return origEquip(a)
    end
    local seen = false
    g.UnequipWeapon = function(a)
      if a and a.Name then engine[a.Name] = nil end
      local v = origUnequip(a)
      if a and a.Name == spellW then
        seen = true
        error("presentation fault")
      end
      return v
    end
    local done, err = nil, nil
    g.thread(function()
      done, err = pcall(function()
        r.game:InSeatContext(1, g.UseWeaponKit, { Name = "WeaponStaffSwing", ObjectId = 9771 }, {}, h)
      end)
    end)
    r.stepFrames(200)
    eq(seen, true, "32g: UnequipWeapon wrapper tail fault triggered")
    eq(done, false, "32g: fault propagated")
    ok(tostring(err):find("presentation fault", 1, true) ~= nil, "32g: expected fault message")
    eq(g.HeroHasTrait("SuitHexAspect"), true, "32g: SuitHexAspect preserved")
    ok(h.SlottedSpell ~= nil and h.SlottedSpell.Name == "MoonBeam", "32g: MoonBeam preserved")
    eq(engine[spellW], true, "32g: native WeaponSpellMoonBeam force-reequipped")
    eq(g.MapState.EquippedWeapons[spellW], true, "32g: MapState.EquippedWeapons[WeaponSpellMoonBeam] preserved")
    eq(r.tryWalk(1).accepted, true, "32g: Seat 1 walks freely")
  end

  -- 32h. Major #7 & Moderate #9 (r33_double, r33_latest, r33_history, r33_cost):
  --      Event-driven hooks unwrap runs owner once (hits == 1), unwraps to latest redefinition,
  --      bounds retained closures to <= 2 across 100 replacements, and performs 0 upvalue reads
  --      across repeated steady-state ensureNames(..., true) calls.
  do
    local Hooks = makeEnv().env.import("hack/hooks.lua")
    local gH = { Ready = function() return "retail_v1" end }
    local regH = Hooks.new()
    local hits = 0
    Hooks.set(regH, gH, "Ready", "owner", function(nextFn, ...)
      hits = hits + 1
      return nextFn(...)
    end)
    local disp = gH.Ready
    local route = { fn = function() return "stub" end }
    local wrap = function(...) return route.fn(...) end
    gH.Ready = wrap
    Hooks.ensure(regH, gH, true)
    gH.Ready = function() return "retail_v2" end
    Hooks.ensure(regH, gH, true)
    eq(gH.Ready(), "retail_v2", "32h: retail_v2 active")
    gH.Ready = wrap
    Hooks.ensure(regH, gH, true)
    route.fn = disp
    Hooks.ensure(regH, gH, true)
    hits = 0
    eq(gH.Ready(), "retail_v2", "32h: rebound wrapper unwraps to latest retail_v2")
    eq(hits, 1, "32h: owner hook called exactly once on cycle unwrap")

    local weak = setmetatable({}, { __mode = "v" })
    for idx = 1, 100 do
      local data = { id = idx }
      weak[idx] = data
      gH.Ready = function() return data.id end
      Hooks.ensure(regH, gH, true)
    end
    collectgarbage()
    collectgarbage()
    local retained = 0
    for _ in pairs(weak) do retained = retained + 1 end
    ok(retained <= 2, "32h: retained reload generations <= 2 (got " .. tostring(retained) .. ")")

    local origGetUp = debug.getupvalue
    local upCalls = 0
    debug.getupvalue = function(...)
      upCalls = upCalls + 1
      return origGetUp(...)
    end
    for _ = 1, 10 do Hooks.ensureNames(regH, gH, { "Ready" }, true) end
    debug.getupvalue = origGetUp
    eq(upCalls, 0, "32h: steady-state ensureNames performs 0 debug.getupvalue reads")
  end
end)

-- ============================================================================
-- Test 33: Astra R34 Closure — Child MelinoeInteractEquip Handoff, Pooled
--          Worker Cleanup, Per-Seat Shop Freeze, Raw Aspect/Unequip Restore,
--          Shop writeGen/SkipAutoEquip Retention & Shop Child-Thread Stale Drop
-- ============================================================================
runTest("33. Astra R34 Closure: child MelinoeInteractEquip release, pooled worker cleanup, overlapping shop freeze/HUD, raw aspect/unequip restore, newer/off-rank selection retention & shop child-thread abort", function()
  local function makeR34Rig()
    local r = makeCase25Rig({
      loadEquipBeforeHooks = true,
      loadAspectBeforeHooks = true,
      loadRealEquipUpgrade = true,
      loadKitBeforeHooks = true,
    })
    local g = r.fx.g
    local h = r.game:SeatHero(1)
    g.GetEquippedWeapon = function() return g.GameState.PrimaryWeaponName end
    g.GetWeaponUpgradeLevel = function() return 1 end
    g.TraitRarityData = { WeaponRarityUpgradeOrder = { "Common" } }
    g.GameState.LastWeaponUpgradeName = {
      WeaponSuit = "SuitHexAspect",
      WeaponStaffSwing = "StaffClearCastAspect",
    }
    g.TraitData = {
      SuitHexAspect = { Name = "SuitHexAspect", IsWeaponEnchantment = true, LinkedSpell = "MoonBeam" },
      SuitMarkCritAspect = { Name = "SuitMarkCritAspect", RequiredWeapon = "WeaponSuit", IsWeaponEnchantment = true },
      AxeArmCastAspect = { Name = "AxeArmCastAspect", RequiredWeapon = "WeaponAxe", IsWeaponEnchantment = true },
      StaffClearCastAspect = { Name = "StaffClearCastAspect", IsWeaponEnchantment = true },
      SpellMoonBeamTrait = { Name = "SpellMoonBeamTrait" },
    }
    g.WeaponSets.HeroPrimaryWeapons = { "WeaponStaffSwing", "WeaponAxe", "WeaponDagger", "WeaponTorch", "WeaponLob", "WeaponSuit" }
    for _, w in ipairs(g.WeaponSets.HeroPrimaryWeapons) do
      g.WeaponData[w] = g.WeaponData[w] or {}
      g.WeaponData[w].Name = w
      g.WeaponSets.HeroWeaponSets[w] = g.WeaponSets.HeroWeaponSets[w] or {}
    end
    g.GameState.PrimaryWeaponName = "WeaponSuit"
    h.Weapons = { WeaponSuit = true }
    h.Traits = { deepCopy(g.TraitData.SuitHexAspect), deepCopy(g.TraitData.SpellMoonBeamTrait) }
    g.SpellData = {
      MoonBeam = {
        Name = "MoonBeam",
        TraitName = "SpellMoonBeamTrait",
        Talents = { Repeatable = { "MoonBeamDamageTalent", "MoonBeamCountTalent" } },
      },
    }
    g.SpellTalentData = { TalentTreeStructures = { { Name = "probe", Structure = { { {} }, { {} } } } } }
    g.ShallowCopyTable = deepCopy
    g.GetTalentRarity = function() return "Common" end
    g.GetRandomValue = function(t) return t[1] end
    g.RemoveRandomValue = function(t) return table.remove(t, 1) end
    g.IncrementTableValue = function(t, k) t[k] = (t[k] or 0) + 1 end
    loadRetailFunction("SpellLogic.lua", "CreateTalentTree", r.retailEnv)
    loadRetailFunction("SpellLogic.lua", "UpdateTalentPointInvestedCache", r.retailEnv)
    loadRetailFunction("WeaponUpgradeLogic.lua", "UnequipLinkedSpell", r.retailEnv)
    for _, n in ipairs({ "RemoveTableValues", "OverwriteTableKeys" }) do
      loadRetailFunction("UtilityLogic.lua", n, r.retailEnv)
    end
    g.ToLookup = function(t)
      local s = {}
      for _, v in ipairs(t) do s[v] = true end
      return s
    end
    h.SlottedSpell = { Name = "MoonBeam", Talents = g.CreateTalentTree(g.SpellData.MoonBeam) }
    for _, col in ipairs(h.SlottedSpell.Talents) do col[1].Invested = true end
    g.GetHeroTrait = function(n)
      for _, v in pairs(h.Traits) do if v.Name == n then return v end end
    end
    g.SpellUnreadyPresentation = function() end
    g.UpdateSpellActiveStatus = function() end
    g.UpdateTalentPointInvestedCache()
    g.MapState.EquippedWeapons = { WeaponSuit = true }
    g.HasAnyAspectUnlocked = function() return false end
    return r, g, h
  end

  local function loadRawKitOnUsed(r, g, reloadUnequip)
    local f = assert(io.open(SCRIPTS_DIR .. "/InteractLogic.lua"))
    local script = f:read("*a")
    f:close()
    local i = assert(script:find("OnUsed{", 1, true))
    local j = assert(script:find("function UseNPCPostTextLines", i, true))
    local onUsedFn = nil
    g.OnUsed = function(t) onUsedFn = t[1] end
    assert(load(script:sub(i, j - 1), "retail-OnUsed", "t", r.retailEnv))()
    for _, e in ipairs({
      { "InteractLogic.lua", "UseWeaponKit" },
      { "InteractLogic.lua", "PickupWeaponKit" },
      { "InteractPresentation.lua", "PickupWeaponKitInteractPresentation" },
    }) do
      loadRetailFunction(e[1], e[2], r.retailEnv)
    end
    r.retailEnv._G = g
    loadRetailFunction("EventLogic.lua", "CallFunctionName", r.retailEnv)
    if reloadUnequip then
      loadRetailFunction("WeaponUpgradeLogic.lua", "UnequipWeaponUpgrade", r.retailEnv)
    end
    return onUsedFn
  end

  -- 33a. Blocker #1 (r34_normal, r34_normal_control):
  --      Completed reloaded unhooked weapon swap delegates MelinoeInteractEquip release
  --      to child coroutine RemoveInteractAnimationInputBlock; Seat 1 MUST walk freely.
  for _, refreshFirst in ipairs({ false, true }) do
    local tag = refreshFirst and "33a-control" or "33a-raw"
    local r, g, h = makeR34Rig()
    local onUsedFn = loadRawKitOnUsed(r, g, false)
    local kit = { Name = "WeaponStaffSwing", ObjectId = 9773, OnUsedFunctionName = "UseWeaponKit", ManualRecordUse = true }
    if refreshFirst then
      r.game:RefreshHooks()
    end
    g.thread(onUsedFn, { TriggeredByTable = kit, UserTable = h, triggeredById = 9773 })
    r.stepFrames(400)
    eq(g.GameState.PrimaryWeaponName, "WeaponStaffSwing", tag .. ": retail swap completed")
    eq(r.heldBlock(1, "PickupWeaponKit"), nil, tag .. ": PickupWeaponKit released")
    eq(r.heldBlock(1, "MelinoeInteractEquip"), nil, tag .. ": MelinoeInteractEquip released by child")
    eq(r.tryWalk(1).accepted, true, tag .. ": Seat 1 walks freely after completed swap")
  end

  -- 33b. Blocker #2 (r34_pooled):
  --      Faulted unhooked swap coroutine reused from the retail coroutine pool MUST release
  --      its pending PickupWeaponKit and MelinoeInteractEquip blocks cleanly.
  do
    local r, g, h = makeR34Rig()
    local onUsedFn = loadRawKitOnUsed(r, g, false)
    local kit = { Name = "WeaponStaffSwing", ObjectId = 9773, OnUsedFunctionName = "UseWeaponKit", ManualRecordUse = true }
    local finished, worker, err = nil, nil, nil
    g.thread(function()
      worker = coroutine.running()
      local anim = g.SetAnimation
      g.SetAnimation = function(a)
        if a.Name == "Melinoe_InteractToEquip" then error("raw kit animation failed") end
        return anim(a)
      end
      finished, err = pcall(onUsedFn, { TriggeredByTable = kit, UserTable = h, triggeredById = 9773 })
      g.SetAnimation = anim
    end)
    r.stepFrames(50)
    eq(finished, false, "33b: animation error caught")
    ok(tostring(err):find("raw kit animation failed", 1, true) ~= nil, "33b: expected error message")
    local reused = false
    g.thread(function() reused = (worker == coroutine.running()) end)
    eq(reused, true, "33b: pooled worker coroutine was reused")
    g.thread(g.LoadMap, { Name = "F_Combat02" })
    r.stepFrames(200)
    collectgarbage()
    g.CheckRoomExitsReady(r.getRoom())
    eq(r.heldBlock(1, "PickupWeaponKit"), nil, "33b: PickupWeaponKit released on pooled reuse")
    eq(r.heldBlock(1, "MelinoeInteractEquip"), nil, "33b: MelinoeInteractEquip released on pooled reuse")
    eq(r.tryWalk(1).accepted, true, "33b: Seat 1 walks freely after pooled worker reuse")
  end

  -- 33c. Blocker #3 (r34_freeze, r34_freeze_control):
  --      Overlapping Seat 1 WeaponShop purchases that both error MUST release WeaponShopActivate
  --      input block, PlayerMoveBlocks.WeaponShopActivate, and CombatUIHide.WeaponShopActivate.
  for _, launchCount in ipairs({ 2, 1 }) do
    local tag = launchCount == 2 and "33c-overlap" or "33c-control"
    local r, g, _ = makeR34Rig()
    local native = { WeaponSuit = true }
    g.EquipWeapon = function(a)
      if not a or not a.Names then return end
      if a.Names[1] == "WeaponAxe" then error("first engine equip failed") end
      for _, n in ipairs(a.Names) do native[n] = true end
    end
    g.UnequipWeapon = function(a)
      for _, n in ipairs((a and a.Names) or {}) do native[n] = nil end
    end
    for _, n in ipairs({
      "WeaponShopPurchasePreActivatePresentation", "WeaponShopPurchasePostActivatePresentation",
      "RequestPreRunLoadoutChangeSave", "ActivateConditionalItem", "UpdateAffordabilityStatus",
    }) do
      g[n] = function() end
    end
    g.MapState.WeaponKits = {}
    g.R34ShopActivate = function() return { Name = "WeaponAxe", ObjectId = 9772 } end
    loadRetailFunction("WeaponShopLogic.lua", "DoWeaponShopPurchase", r.retailEnv)
    for _, n in ipairs({
      "FreezePlayerUnit", "HideCombatUI", "GetWeaponKit", "PanCamera", "AdjustFullscreenBloom",
      "ShakeScreen", "PlaySound", "PlayVoiceLines", "LegendaryAspectPresentation",
      "FocusCamera", "SetAnimation", "SpawnSkelly",
    }) do
      g[n] = g[n] or function() end
    end
    loadRetailFunction("WeaponShopPresentation.lua", "WeaponShopPurchasePreActivatePresentation", r.retailEnv)
    for _, e in ipairs({
      { "UILogic.lua", "FreezePlayerUnit" },
      { "UILogic.lua", "UnfreezePlayerUnit" },
      { "InteractLogic.lua", "TogglePlayerMove" },
      { "InteractLogic.lua", "ToggleCombatControl" },
      { "InteractLogic.lua", "ClearCombatControlBlock" },
    }) do
      loadRetailFunction(e[1], e[2], r.retailEnv)
    end
    g.ToggleMove = g.ToggleMove or function() end
    g.HideCombatUI = function(flag) g.MapState.CombatUIHide[flag] = true end
    g.ShowCombatUI = function(flag) g.MapState.CombatUIHide[flag] = nil end
    r.game:RefreshHooks()

    local results = {}
    local function launch()
      g.thread(function()
        local _, msg = pcall(function()
          r.game:InSeatContext(1, g.DoWeaponShopPurchase, { OpenedFrom = { ObjectId = 9772 } }, {
            Data = { Name = "WeaponAxe", OnActivateFunctionName = "R34ShopActivate" },
          })
        end)
        results[#results + 1] = tostring(msg)
      end)
    end
    launch()
    r.stepFrames(1)
    eq(r.heldBlock(1, "WeaponShopActivate"), true, tag .. ": WeaponShopActivate held")
    if launchCount == 2 then
      launch()
      r.stepFrames(1)
    end
    r.stepFrames(400)
    eq(#results, launchCount, tag .. ": all shop coroutines completed")
    for _, msg in ipairs(results) do
      ok(msg:find("first engine equip failed", 1, true) ~= nil, tag .. ": expected error (" .. msg .. ")")
    end
    eq(r.heldBlock(1, "WeaponShopActivate"), nil, tag .. ": WeaponShopActivate input released")
    eq(g.SessionMapState.PlayerMoveBlocks.WeaponShopActivate, nil, tag .. ": PlayerMoveBlocks released")
    eq(g.MapState.CombatUIHide.WeaponShopActivate, nil, tag .. ": CombatUIHide cleared")
    eq(r.tryWalk(1).accepted, true, tag .. ": Seat 1 walks freely")
  end

  -- 33d. Major #4 (r33_raw_aspect & r34_raw_unequip):
  --      Cancelled raw unhooked swap (with hooked OR reloaded unhooked UnequipWeaponUpgrade)
  --      MUST restore SuitHexAspect + MoonBeam and walk freely on LoadMap WITHOUT CheckRoomExitsReady.
  for _, reloadUnequip in ipairs({ false, true }) do
    local tag = reloadUnequip and "33d-raw-unequip" or "33d-raw-aspect"
    local r, g, h = makeR34Rig()
    local onUsedFn = loadRawKitOnUsed(r, g, reloadUnequip)
    local kit = { Name = "WeaponStaffSwing", ObjectId = 9773, OnUsedFunctionName = "UseWeaponKit", ManualRecordUse = true }
    g.thread(onUsedFn, { TriggeredByTable = kit, UserTable = h, triggeredById = 9773 })
    for _ = 1, 40 do
      r.stepFrames(1)
      if not g.HeroHasTrait("SuitHexAspect") then break end
    end
    eq(g.HeroHasTrait("SuitHexAspect"), false, tag .. ": SuitHexAspect stripped before cancel")
    eq(h.SlottedSpell, nil, tag .. ": MoonBeam stripped before cancel")
    g.thread(g.LoadMap, { Name = "F_Combat02" })
    r.stepFrames(240)
    eq(g.GameState.PrimaryWeaponName, "WeaponSuit", tag .. ": PrimaryWeaponName remains WeaponSuit")
    eq(g.HeroHasTrait("SuitHexAspect"), true, tag .. ": SuitHexAspect restored on LoadMap")
    ok(h.SlottedSpell ~= nil and h.SlottedSpell.Name == "MoonBeam", tag .. ": MoonBeam restored on LoadMap")
    eq(r.tryWalk(1).accepted, true, tag .. ": Seat 1 walks freely without CheckRoomExitsReady")
  end

  -- 33e. Major #5 (r34_newer, r34_newer_control):
  --      Earlier presentation-faulted purchase MUST NOT overwrite a newer completed SkipAutoEquip
  --      purchase's LastWeaponUpgradeName.WeaponSuit even when both target SuitMarkCritAspect.
  for _, upgradeBeforeFault in ipairs({ true, false }) do
    local tag = upgradeBeforeFault and "33e-newer" or "33e-control"
    local r, g, _ = makeR34Rig()
    local baseAdd = g.AddTraitToHero
    g.AddTraitToHero = function(a)
      local t = baseAdd(a)
      if t and a.TraitName == "SuitMarkCritAspect" then t.IsWeaponEnchantment = true end
      return t
    end
    g.MapState.WeaponKits = {}
    for _, n in ipairs({
      "WeaponShopPurchasePostActivatePresentation", "WeaponShopPurchaseNoEquipPresentation",
      "OpenWeaponShopScreen", "RequestPreRunLoadoutChangeSave", "ActivateConditionalItem", "UpdateAffordabilityStatus",
    }) do
      g[n] = function() end
    end
    loadRetailFunction("WeaponShopLogic.lua", "DoWeaponShopPurchase", r.retailEnv)
    local started, firstErr = false, nil
    g.WeaponShopPurchasePreActivatePresentation = function()
      started = true
      g.wait(1.0)
      error("earlier presentation fault")
    end
    g.thread(function()
      local _, msg = pcall(function()
        r.game:InSeatContext(1, g.DoWeaponShopPurchase, {}, { Data = { Name = "SuitMarkCritAspect" } })
      end)
      firstErr = msg
    end)
    eq(started, true, tag .. ": earlier purchase started presentation")
    local function upgrade()
      r.game:InSeatContext(1, g.DoWeaponShopPurchase, {}, {
        Data = { Name = "SuitMarkCritAspect2", WeaponName = "WeaponSuit", TraitUpgrade = "SuitMarkCritAspect", SkipAutoEquip = true },
      })
    end
    if upgradeBeforeFault then
      upgrade()
    else
      r.stepFrames(200)
      upgrade()
    end
    eq(g.HeroHasTrait("SuitMarkCritAspect"), true, tag .. ": SuitMarkCritAspect equipped")
    eq(g.GameState.LastWeaponUpgradeName.WeaponSuit, "SuitMarkCritAspect", tag .. ": SuitMarkCritAspect selected")
    r.stepFrames(200)
    ok(tostring(firstErr):find("earlier presentation fault", 1, true) ~= nil, tag .. ": earlier fault observed")
    eq(g.GameState.LastWeaponUpgradeName.WeaponSuit, "SuitMarkCritAspect", tag .. ": newer selection retained")
  end

  -- 33f. Major #6 (r34_off_rank, r34_off_rank_control):
  --      Cancelling WeaponShopPurchaseNoEquipPresentation via LoadMap on an inactive weapon's
  --      SkipAutoEquip rank-up MUST retain the committed LastWeaponUpgradeName.WeaponAxe.
  for _, cancelMidPres in ipairs({ true, false }) do
    local tag = cancelMidPres and "33f-off-rank" or "33f-control"
    local r, g, _ = makeR34Rig()
    g.MapState.WeaponKits = {}
    for _, n in ipairs({
      "WeaponShopPurchasePreActivatePresentation", "WeaponShopPurchasePostActivatePresentation",
      "OpenWeaponShopScreen", "ActivateConditionalItem", "UpdateAffordabilityStatus",
      "PlayVoiceLines", "FocusCamera", "GetWeaponKit", "UseableOff", "PlaySound", "SetAnimation",
    }) do
      g[n] = g[n] or function() end
    end
    g.CurrentHubRoom = { ZoomFraction = 1 }
    g.HideCombatUI = function(n) g.MapState.CombatUIHide[n] = true end
    g.ShowCombatUI = function(n) g.MapState.CombatUIHide[n] = nil end
    loadRetailFunction("WeaponShopLogic.lua", "DoWeaponShopPurchase", r.retailEnv)
    loadRetailFunction("WeaponShopPresentation.lua", "WeaponShopPurchaseNoEquipPresentation", r.retailEnv)
    g.GameState.LastWeaponUpgradeName.WeaponAxe = "AxeRecoveryAspect"
    local requested = nil
    g.RequestPreRunLoadoutChangeSave = function()
      requested = g.GameState.LastWeaponUpgradeName.WeaponAxe
    end
    local okBuy, msgBuy = nil, nil
    g.thread(function()
      okBuy, msgBuy = pcall(function()
        r.game:InSeatContext(1, g.DoWeaponShopPurchase, {}, {
          Id = 9873,
          Data = { Name = "AxeArmCastAspect2", WeaponName = "WeaponAxe", TraitUpgrade = "AxeArmCastAspect", SkipAutoEquip = true },
        })
      end)
    end)
    eq(g.MapState.CombatUIHide.WeaponShopPurchaseNoEquipPresentation, true, tag .. ": NoEquipPresentation active")
    if not cancelMidPres then
      r.stepFrames(170)
      eq(okBuy, true, tag .. ": completed purchase succeeded (" .. tostring(msgBuy) .. ")")
    end
    g.thread(g.LoadMap, { Name = "F_Combat02" })
    r.stepFrames(300)
    g.CheckRoomExitsReady(r.getRoom())
    eq(requested, "AxeArmCastAspect", tag .. ": retail requested save for AxeArmCastAspect")
    eq(g.GameState.LastWeaponUpgradeName.WeaponAxe, requested, tag .. ": committed inactive weapon selection retained")
    eq(r.tryWalk(1).accepted, true, tag .. ": Seat 1 walks freely in destination")
  end

  -- 33g. Major #7 (r34_npc, r34_npc_control):
  --      SpawnSkelly child thread spawned by WeaponShopPurchasePreActivatePresentation MUST be
  --      dropped on resume in destination room (direct LoadMapInternal OR LoadMap).
  for _, directLoad in ipairs({ true, false }) do
    local tag = directLoad and "33g-direct" or "33g-loadmap"
    local r, g, _ = makeR34Rig()
    local native = { WeaponSuit = true }
    g.EquipWeapon = function(a)
      if not a or not a.Names then return end
      for _, n in ipairs(a.Names) do native[n] = true end
    end
    g.UnequipWeapon = function(a)
      for _, n in ipairs((a and a.Names) or {}) do native[n] = nil end
    end
    for _, n in ipairs({
      "WeaponShopPurchasePostActivatePresentation", "RequestPreRunLoadoutChangeSave",
      "ActivateConditionalItem", "UpdateAffordabilityStatus",
      "FreezePlayerUnit", "HideCombatUI", "GetWeaponKit", "PanCamera", "AdjustFullscreenBloom",
      "ShakeScreen", "PlaySound", "PlayVoiceLines", "LegendaryAspectPresentation", "FocusCamera", "SetAnimation",
    }) do
      g[n] = g[n] or function() end
    end
    g.MapState.WeaponKits = {}
    g.R34NpcActivate = function() return { Name = "WeaponAxe", ObjectId = 9772 } end
    local activatedAt, checkedAt = nil, nil
    g.ActivatePrePlaced = function() activatedAt = r.getRoom().Name end
    g.CheckConversations = function() checkedAt = r.getRoom().Name end
    loadRetailFunction("DeathLoopLogic.lua", "SpawnSkelly", r.retailEnv)
    loadRetailFunction("WeaponShopLogic.lua", "DoWeaponShopPurchase", r.retailEnv)
    loadRetailFunction("WeaponShopPresentation.lua", "WeaponShopPurchasePreActivatePresentation", r.retailEnv)

    g.thread(function()
      pcall(function()
        r.game:InSeatContext(1, g.DoWeaponShopPurchase, { OpenedFrom = { ObjectId = 9772 } }, {
          Data = { Name = "WeaponAxe", OnActivateFunctionName = "R34NpcActivate" },
        })
      end)
    end)
    for _ = 1, 120 do
      r.stepFrames(1)
      if g.MapState.SkellySpawned then break end
    end
    eq(g.MapState.SkellySpawned, true, tag .. ": SpawnSkelly started and yielded")
    eq(activatedAt, nil, tag .. ": ActivatePrePlaced not called yet")
    if directLoad then
      g.LoadMapInternal({ Name = "F_Combat02" })
      g.CheckRoomExitsReady(r.getRoom())
    else
      g.thread(g.LoadMap, { Name = "F_Combat02" })
    end
    r.stepFrames(400)
    eq(activatedAt, nil, tag .. ": stale SpawnSkelly did NOT activate NPC in F_Combat02")
    eq(checkedAt, nil, tag .. ": stale SpawnSkelly did NOT run CheckConversations in F_Combat02")
  end
end)

io.write(("\nW8-B Progression & Shop Suite Summary: %d passed, %d failed\n"):format(passed, failed))
if failed > 0 then os.exit(1) end
