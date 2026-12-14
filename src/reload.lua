---@meta _
---@diagnostic disable: lowercase-global

local Reload = {}

local envyImport = import
local pluginEnv = _ENV
local active
local control
local gameState
local frameError
local playerServer
local playerClient
local playerClock
local playerError
local steamLobby
local webServer
local webError
local ringLog
local nextPlayerUpdate = 0
local nextHudUpdate = 0
local nextSteamRetry = 0
local steamRetryWarned = false
local hudError
-- Guest view (every play client). The gate state outlives a
-- hot reload: it holds the stock originals the gate replaced.
local gateState
-- The guest pipeline's own state (client/guest.lua; migrated by it after a reload).
local guestState
local guestError
-- The puppet log of the guest pipeline (ctx.puppetReport). Hell2Modding's
-- rom.log.* reads the caller's _ENV upvalue (sol::this_environment); a Lua
-- closure that names no global has none, and the call raises "Optional has
-- no value". This function names rom, so it always has its _ENV.
local function puppetReport(text) rom.log.info("[H2T-puppet] " .. text) end
-- Hot reload count and time (os.time) of the last successful load; the
-- rebound list names the live objects whose class changed to the new copy.
local generation = 0
-- Hot reloads refused because the resident state schema changed (below).
local refusals = 0
-- D040 screenshot guard (hack/shot_guard.lua): armed once per process before
-- the game scripts run. It holds the loader's patch object, which restores
-- the stock bytes when collected, so it lives here (no hot reload replaces
-- this file).
local shotGuard
-- D111/M5.2: active authority frame pump binding ("imgui" | "app_update" | "imgui_fallback").
local framePumpMode = "imgui"

-- Resident state schema (lead, after the presence live runs): the live
-- objects outlive a hot reload (session slots, server peers, streams, view,
-- own seat, gate, Game). A module whose objects do declares
-- `STATE_SCHEMA = <integer>` and bumps it when new and old code can no longer
-- read each other's objects (D080: slot.connected became slot.presence).
-- The digest of every declaration in the candidate's module graph must equal
-- the running one; otherwise the reload is refused (the running copy stays,
-- H2TReload.refused counts it) and only a restart loads the files: dual/trio
-- reload see the refusal and restart the instances.
local function stateSchema(loaded)
  local parts = {}
  for path, module in pairs(loaded) do
    local version = type(module) == "table" and rawget(module, "STATE_SCHEMA") or nil
    if version ~= nil then parts[#parts + 1] = path .. "=" .. tostring(version) end
  end
  table.sort(parts)
  local text = table.concat(parts, ",")
  -- A short id for status lines (djb2).
  local hash = 5381
  for i = 1, #text do hash = (hash * 33 + text:byte(i)) % 4294967296 end
  return text, ("%08x"):format(hash)
end
Reload.stateSchema = stateSchema

local function guestView()
  return config.role == "play"
end

local function candidateRuntime()
  local env = setmetatable({}, { __index = pluginEnv })
  env._G = env
  local loaded = {}
  env.import = function(path)
    if loaded[path] == nil then
      local module = envyImport(path, env)
      assert(type(module) == "table", path .. " must return a table")
      loaded[path] = module
    end
    return loaded[path]
  end

  -- The runtime module graph, built without registering callbacks or polling.
  local candidate = { Session = env.import("protocol/session.lua"), Menu = env.import("hack/menu.lua"),
    Game = env.import("hack/game.lua"), MpApi = env.import("multiplayer/mp_api.lua"),
    Phi = env.import("input/phi.lua"), Predictor = env.import("client/predictor.lua"),
    Adjudicate = env.import("authority/adjudicate.lua") }
  candidate.Nameplates = env.import("hack/nameplates.lua")
  local required = {
    ["multiplayer/mp_api.lua"] = { "isAllowedOperation", "listOperations", "dispatch", "newClientGateway", "newAuthorityGateway" },
    ["input/phi.lua"] = { "newAdapter", "empty", "validateIntent", "fromKeyboardMouse", "fromGamepad", "fromAi", "fromCli" },
    ["client/predictor.lua"] = { "new" },
    ["authority/adjudicate.lua"] = { "new" },
    ["hack/menu.lua"] = { "new", "pump", "publish" },
    ["hack/nameplates.lua"] = { "update", "write" },
    ["hack/game.lua"] = { "new", "Install", "OnMap", "Step", "BodyReport", "RoomRewards", "ReadHeroes",
      "NightStatus",
      "SelectBoon", "ClaimBoon", "SeatHero", "StockSeat", "Representative",
      "RewardCommand", "ObserveHeroSetup", "InstallHubObserver", "GuestCombatRun",
      -- Called by the retail hooks the registry keeps across a reload.
      "InstallHooks", "RefreshHooks", "SeatDownHooks", "RewardHooks", "RoomSyncHooks", "GuardSave" },
    ["dev/bridge.lua"] = { "controlRoot", "sync", "statusText", "claimLines", "actorLine" },
    ["dev/console.lua"] = { "new", "execute" },
    ["protocol/session.lua"] = { "new", "join", "count", "drop", "isAuthority" },
  }
  for path, methods in pairs(required) do
    local module = env.import(path)
    for _, method in ipairs(methods) do
      assert(type(module[method]) == "function", path .. " is missing " .. method)
    end
  end
  if config.playerPort then
    assert(type(candidate.Game.ReadActors) == "function", "hack/game.lua is missing ReadActors")
  end
  if config.role == "play" then
    candidate.ExitPrompt = env.import("client/exit_prompt.lua")
    candidate.DialogueView = env.import("client/dialogue_view.lua")
    candidate.GuestUi = env.import("client/guest_ui.lua")
  end
  if guestView() then
    candidate.Gate = env.import("hack/guest_gate.lua")
    candidate.GateStatus = env.import("hack/guest_gate_status.lua")
    candidate.View = env.import("client/view.lua")
    candidate.Own = env.import("client/own_seat.lua")
    candidate.Guest = env.import("client/guest.lua")
    assert(type(candidate.Guest.frame) == "function" and type(candidate.Guest.new) == "function",
      "client/guest.lua is missing frame or new")
    for _, method in ipairs({ "new", "install", "uninstall", "follow", "watchFollow", "frame" }) do
      assert(type(candidate.Gate[method]) == "function", "hack/guest_gate.lua is missing " .. method)
    end
    assert(type(candidate.GateStatus.lines) == "function", "hack/guest_gate_status.lua is missing lines")
    for _, method in ipairs({ "update", "publish", "migrate" }) do
      assert(type(candidate.View[method]) == "function", "client/view.lua is missing " .. method)
    end
  end
  -- The live network objects keep their sockets, seats and state; a reload
  -- swaps their classes for the new copies (rebind below), so a change to
  -- server.lua, play.lua or connection.lua takes effect without a restart.
  if config.playerPort then
    if config.role == "play" then
      candidate.Play = env.import("client/play.lua")
      candidate.Client = env.import("client/connection.lua")
      candidate.SteamLobby = env.import("net/steam_lobby.lua")
      assert(type(candidate.Play.new) == "function" and type(candidate.Play.step) == "function",
        "client/play.lua is missing new or step")
      assert(type(candidate.Client.connect) == "function", "client/connection.lua is missing connect")
    else
      candidate.Server = env.import("authority/server.lua")
      candidate.SteamLobby = env.import("net/steam_lobby.lua")
      assert(type(candidate.Server.live) == "function" and type(candidate.Server.step) == "function",
        "authority/server.lua is missing live or step")
    end
  end
  if config.role == "serve" then
    candidate.AuthWeb = env.import("authority/web.lua")
    candidate.RingLog = env.import("authority/ring_log.lua")
    candidate.Bridge = env.import("dev/bridge.lua")
    for _, method in ipairs({ "listen", "adopt", "step", "close", "statusLine" }) do
      assert(type(candidate.AuthWeb[method]) == "function", "authority/web.lua is missing " .. method)
    end
  end
  -- The centralized test kit (D029, kit/*.lua): only a staged test plugin has
  -- kit/ and config.testPackage (or config.kit); it extends the candidate's modules.
  if config.testPackage or config.kit then
    local okKit, kitMod = pcall(env.import, "kit/init.lua")
    if not okKit then
      kitMod = env.import("test/init.lua")
    end
    assert(type(kitMod.install) == "function", "kit/init.lua is missing install")
    candidate.Kit = kitMod
    candidate.TestPackage = kitMod
    kitMod.install(candidate)
  end
  candidate.stateSchema, candidate.stateSchemaId = stateSchema(loaded)
  return candidate
end

local SERVER_NET_PERIOD = 1 / 30 -- exact 2 frames @ 60 FPS authority (30.00 Hz)
local function stepServer(now)
  if now < nextPlayerUpdate then
    -- Drain incoming TCP/Steam frames every 60Hz frame so client inputs & roomReady
    -- never wait up to 33ms sitting in the OS socket buffer.
    pcall(playerServer.poll, playerServer)
    return
  end
  -- Fixed-step phase accumulator locks 60 FPS authority at exact 30.0 Hz.
  if nextPlayerUpdate == 0 or now - nextPlayerUpdate > 0.25 then
    nextPlayerUpdate = now + SERVER_NET_PERIOD
  else
    nextPlayerUpdate = nextPlayerUpdate + SERVER_NET_PERIOD
  end
  return assert(playerServer:step(control.inputTick)).actors
end

local function updateHud(now, hostActors)
  local g = rom.game
  if type(g.CreateTextBox) ~= "function" then return end
  if now < nextHudUpdate then return end
  nextHudUpdate = now + 0.05
  local state = gameState.nameplates or {}
  gameState.nameplates = state
  -- A guest labels its puppets (hack/puppet.lua); the authority window its real heroes
  -- only when authorityPresentation is enabled (D078).
  if control then
    local room = gameState:ActiveRoom(g)
    if config ~= nil and config.authorityPresentation == false then
      if next(state) ~= nil then
        active.Nameplates.update(state, g, room, {}, nil, nil)
      end
      return
    end
    local heroes = hostActors and hostActors.room and room and hostActors.room.name == room.Name
      and hostActors.heroes or gameState:ReadHeroes()
    -- The authority window sits nobody (D049): a label over every seat's hero.
    active.Nameplates.update(state, g, room, heroes, nil, gameState:HeroId())
  end
end

local function pushRing(level, src, msg)
  if ringLog and active and active.RingLog then
    active.RingLog.push(ringLog, level, src, msg, playerClock and playerClock() or os.clock())
  end
end

local function maybeAttachSteam(now)
  if not playerServer or config.steamEnabled == false then return end
  if playerServer.steamListener and not playerServer.steamListener.closed then return end
  if now < nextSteamRetry then return end
  nextSteamRetry = now + 2.0
  if not steamLobby and active and active.SteamLobby
    and type(rom) == "table" and type(rom.data) == "table" and type(rom.data.h2t_steam_available) == "function" then
    steamLobby = active.SteamLobby.new({
      virtualPort = config.steamVirtualPort or 0,
      maxPlayers = config.maxPlayers or 4,
      lobbyType = config.steamLobbyType or "friends_only",
    })
    if webServer then webServer.steamLobby = steamLobby end
  end
  if type(playerServer.attachSteam) ~= "function" then return end
  local okAttach, errAttach = playerServer:attachSteam(nil, config.steamVirtualPort or 0)
  if okAttach and playerServer.steamListener then
    steamRetryWarned = false
    rom.log.info("[Hades2Together] steam SDR P2P listener ready vport=" .. tostring(playerServer.steamListener:port()))
    if steamLobby and config.steamAutoLobby == true and not steamLobby.lobbyId
      and (steamLobby.state == "idle" or steamLobby.state == "error") then
      local okLobby, errLobby = steamLobby:create(config.maxPlayers or 4, config.steamLobbyType or "friends_only")
      if okLobby then
        rom.log.info("[Hades2Together] steam auto-lobby create requested")
      else
        rom.log.warning("[Hades2Together] steam auto-lobby create failed: " .. tostring(errLobby))
      end
    end
  elseif not steamRetryWarned then
    steamRetryWarned = true
    rom.log.warning("[Hades2Together] steam SDR P2P listener deferred: " .. tostring(errAttach or playerServer.steamError))
  end
end

local function frame()
  if control then
    local ok, err = pcall(active.Menu.pump, control, gameState)
    if not ok and not frameError then
      frameError = true
      pushRing("warn", "control", "control sync failed: " .. tostring(err))
      rom.log.warning("[Hades2Together] control sync failed: " .. tostring(err))
    end
  end
  local now = playerClock and playerClock() or os.clock()
  local hostActors
  if playerServer then
    pcall(maybeAttachSteam, now)
    if steamLobby and type(steamLobby.poll) == "function" then
      pcall(steamLobby.poll, steamLobby)
    end
    local ok, result = pcall(stepServer, now)
    if not ok and result ~= playerError then
      pushRing("warn", "network", "player network failed: " .. tostring(result))
      rom.log.warning("[Hades2Together] player network failed: " .. tostring(result))
    end
    playerError = not ok and result or nil
    if ok then hostActors = result end
  end
  if webServer then
    local okWeb, errWeb = pcall(webServer.step, webServer, now)
    if not okWeb and errWeb ~= webError then
      pushRing("warn", "authWeb", "authWeb failed: " .. tostring(errWeb))
      rom.log.warning("[Hades2Together] authWeb failed: " .. tostring(errWeb))
    end
    webError = not okWeb and errWeb or nil
    if control then control.authWebLine = webServer:statusLine() end
  end
  local ok, reason = pcall(updateHud, now, hostActors)
  if not ok and reason ~= hudError then rom.log.warning("[Hades2Together] nameplates: " .. tostring(reason)) end
  hudError = not ok and reason or nil
  -- The guest's frame pipeline (client/guest.lua, reloadable).
  if playerClient and active.Guest then
    guestState = guestState or active.Guest.new()
    local ok, err = pcall(active.Guest.frame, guestState, { g = rom.game, play = playerClient, game = gameState,
      gateState = gateState, modules = active, config = config, log = rom.log, puppetReport = puppetReport, gui = rom.gui,
      data = rom.data, generation = generation, now = now })
    if not ok and err ~= guestError then rom.log.warning("[Hades2Together] guest frame: " .. tostring(err)) end
    guestError = not ok and err or nil
  end
end

local function prepare()
  local candidate = candidateRuntime()
  if gameState then
    return candidate
  end

  if config.role == "play" then
    return candidate, nil, candidate.Game.new()
  end
  local session = candidate.Session.new(config.role, config.maxPlayers)
  local newControl = candidate.Menu.new(session)
  local newGame = candidate.Game.new(session)
  return candidate, newControl, newGame
end

local function startPlayers()
  local socket = require("socket")
  if config.steamEnabled ~= false and active.SteamLobby
    and type(rom) == "table" and type(rom.data) == "table" and type(rom.data.h2t_steam_available) == "function" then
    steamLobby = active.SteamLobby.new({
      virtualPort = config.steamVirtualPort or 0,
      maxPlayers = config.maxPlayers or 4,
      lobbyType = config.steamLobbyType or "friends_only",
    })
  end
  if config.role == "play" then
    playerClient = active.Play.new(socket, config, function(line)
      rom.log.info("[H2T-play] " .. line)
    end, { lobby = steamLobby })
    -- D136 Interface #2: single centralized client Multiplayer API gateway.
    -- D136 B1 + X-1: share the exact same client MpApi gateway across GUI, AI (AgentBridge), Gate, and CLI.
    local mpApi = playerClient.mpApi or active.MpApi.newClientGateway(function()
      return playerClient.client, playerClient.connection == "joined"
    end)
    playerClient.mpApi = mpApi
    if playerClient.view then playerClient.view.mpApi = mpApi end
    public.mpApi = mpApi
    -- D039/D037: the one guest entry for an exit vote (prompt buttons, the
    -- refused local door use, the test CLI probe).
    public.exitVote = mpApi.exitVote
    if gateState then
      gateState.exitVoteFromDoor = mpApi.exitVote
      -- H5: a world write request from the local Crossroads (the gate's routed use).
      gateState.hubClaim = mpApi.hubClaim
      -- H7: a main story gift from the local Crossroads.
      gateState.hubGift = mpApi.hubGift
      -- H7: a world purchase from the local Crossroads.
      gateState.hubBuy = mpApi.hubBuy
      -- H7/D089: main story lines chosen in the local Crossroads become a sync request.
      gateState.hubTalk = mpApi.hubTalk
      -- Test marks (trio hub mainline): a line treated as main story or not on this window.
      gateState.isMainlineTest = function(name)
        local hub = playerClient.view and playerClient.view.hub
        return hub and hub.mainlineTest and hub.mainlineTest[name]
      end
      -- H6: a departure door used in the local Crossroads becomes a departure request.
      gateState.hubDepart = mpApi.hubDepart
      -- The door table hack/puppet.lua binds to an unlocked exit: counted by the gate, then Client:exitVote.
      playerClient.view.puppets.doorUse = function(id) return active.Gate.exitVoteFromDoor(gateState, id) end
    end
    -- D056/D057/D037: the one guest entry for a dialogue advance or vote (dialogue buttons, test CLI probe).
    public.talk = mpApi.talk
    -- D093/D037: the one guest entry for reporting cutscene done or skip.
    public.cutscene = mpApi.cutscene
  else
    local steamOpts = config.steamEnabled ~= false and {
      enabled = true,
      virtualPort = config.steamVirtualPort or 0,
    } or nil
    playerServer = assert(active.Server.live(socket, config.playerPort, gameState, config.bindAddress, steamOpts))
    if playerServer and gameState then
      if type(playerServer.ensureAdjudicate) == "function" then
        playerServer:ensureAdjudicate()
      end
      gameState.adjudicate = playerServer.adjudicate
    end
    rom.log.info("[Hades2Together] player listener " .. (config.bindAddress or "127.0.0.1") .. ":" .. playerServer:port())
    if playerServer.steamListener then
      rom.log.info("[Hades2Together] steam SDR P2P listener ready vport=" .. tostring(playerServer.steamListener:port()))
      if steamLobby and config.steamAutoLobby == true then
        local okLobby, errLobby = steamLobby:create(config.maxPlayers or 4, config.steamLobbyType or "friends_only")
        if okLobby then
          rom.log.info("[Hades2Together] steam auto-lobby create requested")
        else
          rom.log.warning("[Hades2Together] steam auto-lobby create failed: " .. tostring(errLobby))
        end
      end
    elseif steamOpts then
      steamRetryWarned = true
      nextSteamRetry = 0
      local diagStr = ""
      if type(rom) == "table" and type(rom.data) == "table" and type(rom.data.h2t_steam_diag) == "function" then
        local okD, d = pcall(rom.data.h2t_steam_diag)
        if okD and type(d) == "table" then
          diagStr = string.format(" [dll=%s bound=%s core=%s hu=%s v023=%s find=%s loggedOn=%s sid=%s]",
            tostring(d.dllLoaded), tostring(d.bound), tostring(d.hasCore), tostring(d.hSteamUser),
            tostring(d.hasUserV023), tostring(d.hasUserFind), tostring(d.loggedOn), tostring(d.steamId64))
        end
      end
      rom.log.warning("[Hades2Together] steam SDR P2P listener deferred at startup (will retry): " .. tostring(playerServer.steamError) .. diagStr)
    end
  end
  playerClock = socket.gettime
end

-- Restores the stock functions of the previous gate module, then (guest view
-- on) installs the candidate's wrappers on the same state.
local function armGate(previous, candidate)
  if gateState and previous and previous.Gate then previous.Gate.uninstall(gateState, rom.game) end
  if not (candidate.Gate and guestView()) then return end
  gateState = gateState or candidate.Gate.new()
  gateState.report = function(text) rom.log.info("[H2T-gate] " .. text) end
  candidate.Gate.install(gateState, rom.game, "load")
end

-- Gives the live server or client the class of the new copy (sockets, seat
-- and connection state stay in the object). An object whose class is not the
-- previous copy's (set by someone else) is left alone. Returns the names
-- rebound.
local function rebind(previous, candidate)
  local rebound = {}
  local function swap(object, old, new, name)
    if type(object) == "table" and new and getmetatable(object) ~= new and (not old or getmetatable(object) == old) then
      setmetatable(object, new)
      rebound[#rebound + 1] = name
    end
  end
  if playerServer then
    swap(playerServer, previous and previous.Server, candidate.Server, "server")
    if playerServer.adjudicate and candidate.Adjudicate then
      swap(playerServer.adjudicate, previous and previous.Adjudicate, candidate.Adjudicate, "adjudicate")
    end
    if gameState and playerServer.adjudicate then
      gameState.adjudicate = playerServer.adjudicate
      if type(playerServer.bindAdjudicateCallbacks) == "function" then
        playerServer:bindAdjudicateCallbacks(playerServer.adjudicate)
      end
    end
  end
  if webServer and candidate.AuthWeb then
    swap(webServer, previous and previous.AuthWeb, candidate.AuthWeb, "authWeb")
    candidate.AuthWeb.adopt(webServer, {
      game = gameState,
      control = control,
      server = playerServer,
      steamLobby = steamLobby,
      ringLog = ringLog,
      config = config,
      menu = candidate.Menu,
      reloadInfo = pluginEnv.H2TReload,
      pluginPath = _PLUGIN and _PLUGIN.plugins_mod_folder_path or nil,
      clock = playerClock,
    })
  end
  if steamLobby and candidate.SteamLobby then
    swap(steamLobby, previous and previous.SteamLobby, candidate.SteamLobby, "steamLobby")
  end
  if playerClient then
    swap(playerClient, previous and previous.Play, candidate.Play, "play")
    swap(playerClient.client, previous and previous.Client, candidate.Client, "client")
    if playerClient.predictor and candidate.Predictor then
      swap(playerClient.predictor, previous and previous.Predictor, candidate.Predictor, "predictor")
    end
  end
  return rebound
end

-- Reload facts for status lines (test probes read H2TReload): generation 0
-- is the first load; gate = the guest gate state (read only), so a probe can
-- check that each wrapped stock function is wrapped once.
local function publishReload(rebound)
  pluginEnv.H2TReload = { generation = generation, at = os.time and os.time() or nil, rebound = table.concat(rebound, ","),
    gate = gateState, schema = active and active.stateSchemaId, refused = refusals,
    shotGuard = shotGuard and shotGuard.text,
    pumpMode = framePumpMode,
    refusedSchema = pluginEnv.H2TReload and pluginEnv.H2TReload.refusedSchema }
end

-- D111/M5.2: route authority frame() onto native App::Update (H3) when the
-- headless loader exposes rom.data.h2t_headless_on_update and either
-- config.headlessUpdatePump == true or the native status enables appUpdatePump.
-- Ordinary clients and non-headless runs keep rom.gui.add_always_draw_imgui(frame)
-- 100% unchanged.
local function wantsHeadlessUpdatePump()
  if type(config) ~= "table" or config.role ~= "serve" then return false end
  local data = type(rom) == "table" and rom.data or nil
  if type(data) ~= "table" or type(data.h2t_headless_on_update) ~= "function" then
    return false
  end
  if config.headlessUpdatePump == true then return true end
  if type(data.h2t_headless_status) == "function" then
    local ok, st = pcall(data.h2t_headless_status)
    if ok and type(st) == "table" and st.appUpdatePump == true then
      return true
    end
  end
  return false
end

local function bindFramePump()
  local data = type(rom) == "table" and rom.data or nil
  if wantsHeadlessUpdatePump() then
    local ok, err = pcall(data.h2t_headless_on_update, frame)
    if ok then
      framePumpMode = "app_update"
      if pluginEnv.H2TReload then pluginEnv.H2TReload.pumpMode = framePumpMode end
      return framePumpMode
    end
    rom.log.warning("[Hades2Together] headless App::Update pump registration failed, falling back to imgui: " .. tostring(err))
    framePumpMode = "imgui_fallback"
  else
    if framePumpMode == "app_update" and type(data) == "table" and type(data.h2t_headless_on_update) == "function" then
      pcall(data.h2t_headless_on_update, nil)
    end
    framePumpMode = "imgui"
  end
  rom.gui.add_always_draw_imgui(frame)
  if pluginEnv.H2TReload then pluginEnv.H2TReload.pumpMode = framePumpMode end
  return framePumpMode
end

function Reload.pumpMode()
  return framePumpMode
end

local function armShotGuard()
  if shotGuard then return end
  local loaded, ShotGuard = pcall(envyImport, "hack/shot_guard.lua")
  if not loaded or type(ShotGuard) ~= "table" then
    shotGuard = { armed = false, text = "off:module_" .. tostring(ShotGuard):gsub("%s+", "_") }
  else
    shotGuard = ShotGuard.arm(rom.memory)
    shotGuard.text = ShotGuard.describe(shotGuard)
  end
  local line = "[Hades2Together] screenshot guard " .. shotGuard.text
  if shotGuard.armed then rom.log.info(line) else rom.log.warning(line) end
end

local function syncAuthWeb(isStartup)
  if not active or not active.AuthWeb or config.role ~= "serve" then
    if webServer then
      webServer:close()
      webServer = nil
    end
    if control then control.authWebLine = nil end
    return
  end
  local hasSocket, socket = pcall(require, "socket")
  if not hasSocket or type(socket) ~= "table" or type(socket.tcp) ~= "function" then
    return
  end
  playerClock = playerClock or socket.gettime
  local bind = config.webBind or "127.0.0.1"
  local port = config.webPort
  local wants = config.webEnabled == true and type(port) == "number"
  if webServer then
    if not wants or webServer.bind ~= tostring(bind) or webServer.requestedPort ~= port or webServer.state == "error" then
      webServer:close()
      webServer = nil
    else
      webServer.reloadInfo = pluginEnv.H2TReload
      if control then control.authWebLine = webServer:statusLine() end
      return
    end
  end
  if not wants then
    if control then
      control.authWebLine = ("authWeb state=disabled bind=%s port=%s requests=0 errors=0"):format(
        tostring(bind), tostring(port or "none"))
    end
    return
  end
  webServer = active.AuthWeb.listen(socket, {
    game = gameState,
    control = control,
    server = playerServer,
    steamLobby = steamLobby,
    ringLog = ringLog,
    config = config,
    menu = active.Menu,
    reloadInfo = pluginEnv.H2TReload,
    pluginPath = _PLUGIN and _PLUGIN.plugins_mod_folder_path or nil,
    clock = playerClock,
  })
  if control then control.authWebLine = webServer:statusLine() end
  if webServer.state == "listening" then
    rom.log.info(("[Hades2Together] authWeb listening http://%s:%s/"):format(webServer.bind, tostring(webServer:port())))
  elseif webServer.state == "error" then
    rom.log.warning(("[Hades2Together] authWeb listen failed (%s:%s): %s"):format(
      webServer.bind, tostring(port), tostring(webServer.lastError)))
  elseif isStartup then
    rom.log.info("[Hades2Together] authWeb disabled")
  end
end

function Reload.load()
  armShotGuard()
  if not guestView() and type(rom) == "table" and type(rom.data) == "table"
    and type(rom.data.h2t_set_live_pause) == "function" then
    pcall(rom.data.h2t_set_live_pause, false)
  end
  local ok, candidate, newControl, newGame = pcall(prepare)
  local refused = ok and gameState and active and candidate.stateSchema ~= active.stateSchema
  if refused then
    -- The live objects belong to the running schema: keep the running copy.
    ok, refusals = false, refusals + 1
    rom.log.warning(("[Hades2Together] Lua reload refused: resident state schema changed (%s -> %s; %s -> %s), restart to load these files"):format(
      tostring(active.stateSchemaId), tostring(candidate.stateSchemaId), active.stateSchema ~= "" and active.stateSchema or "none",
      candidate.stateSchema ~= "" and candidate.stateSchema or "none"))
    pluginEnv.H2TReload = pluginEnv.H2TReload or {}
    pluginEnv.H2TReload.refusedSchema = candidate.stateSchemaId
    pluginEnv.H2TReload.refused = refusals
  end
  if ok then
    local armed, armError = pcall(armGate, active, candidate)
    if not armed then rom.log.warning("[Hades2Together] guest gate failed: " .. tostring(armError)) end
    local rebound = {}
    if gameState then
      -- OnAnyLoad still owns a callback with this instance as its receiver.
      setmetatable(gameState, { __index = candidate.Game })
      generation = generation + 1
      local swapped, result = pcall(rebind, active, candidate)
      if swapped then rebound = result
      else rom.log.warning("[Hades2Together] live object rebind failed: " .. tostring(result)) end
    else
      control, gameState = newControl, newGame
    end
    active = candidate
    if active.MpApi and active.MpApi.Fallback and type(active.MpApi.Fallback.setDefaultLogger) == "function" then
      active.MpApi.Fallback.setDefaultLogger(function(msg)
        if type(rom) == "table" and type(rom.log) == "table" and type(rom.log.warning) == "function" then
          -- Never pass rom.log.warning directly to C pcall: sol::this_environment inspects the
          -- immediate caller frame and throws "Optional has no value" when called from a C frame.
          pcall(function() rom.log.warning(msg) end)
        end
      end)
    end
    if type(public) == "table" and config.role ~= "play" and gameState and type(gameState.MpApi) == "function" then
      public.mpApi = gameState:MpApi()
    end
    if config.role == "serve" and active.RingLog then
      if not ringLog then
        local logPath = active.Bridge and (active.Bridge.controlRoot() .. "\\authority-ring.log") or nil
        ringLog = active.RingLog.new(config.ringLogCapacity, logPath)
      end
      if gameState then gameState.ringLog = ringLog end
    end
    publishReload(rebound)
    frameError = nil
  elseif not refused then
    rom.log.warning("[Hades2Together] Lua load failed: " .. tostring(candidate))
  end

  if active then
    -- The loader cleared these even when the candidate could not load.
    bindFramePump()
  end
  if newGame then
    if control then
      gameState:Install()
      if type(rom) == "table" and type(rom.on_import) == "table" and type(rom.on_import.post) == "function" then
        -- Wrap stock RandomInit and StartNewGame as soon as their scripts finish
        -- importing, before the first OnPreThingCreation runs on cold boot.
        rom.on_import.post(function(_)
          if control and gameState and type(gameState.RefreshHooks) == "function" then
            gameState:RefreshHooks()
          end
        end)
      end
    end
    if gateState then
      -- Wrap each stock target as soon as its script defines it, so StartRoom
      -- is replaced before OnAnyLoad first calls it.
      rom.on_import.post(function(path)
        if gateState.installed and active.Gate then active.Gate.install(gateState, rom.game, path) end
      end)
    end
    if config.playerPort then
      local started, err = pcall(startPlayers)
      if not started then rom.log.warning("[Hades2Together] player network startup failed: " .. tostring(err)) end
    end
    local webOk, webErr = pcall(syncAuthWeb, true)
    if not webOk then rom.log.warning("[Hades2Together] authWeb startup failed: " .. tostring(webErr)) end
    if not control then return end
    pushRing("info", "startup", ("authority ready role=%s port=%s web=%s:%s"):format(
      tostring(gameState.session.role), tostring(config.playerPort or false),
      tostring(config.webBind or "127.0.0.1"), tostring(config.webPort or false)))
    active.Menu.publish(control, gameState, "waiting for first game update")
    print("[Hades2Together] status " .. control.statusPath)
    rom.log.info(string.format(
      "[Hades2Together] control queue ready, role=%s web=http://%s:%s/",
      gameState.session.role, tostring(config.webBind or "127.0.0.1"), tostring(config.webPort or false)
    ))
  elseif ok then
    local webOk, webErr = pcall(syncAuthWeb, false)
    if not webOk then rom.log.warning("[Hades2Together] authWeb reload failed: " .. tostring(webErr)) end
    pushRing("info", "reload", ("Lua reloaded generation=%d rebound=%s"):format(generation,
      pluginEnv.H2TReload and pluginEnv.H2TReload.rebound or ""))
    rom.log.info(("[Hades2Together] Lua reloaded generation=%d rebound=%s"):format(generation,
      pluginEnv.H2TReload and pluginEnv.H2TReload.rebound or ""))
  end
end

return Reload
