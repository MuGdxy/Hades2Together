---@meta _
---@diagnostic disable: lowercase-global

local Reload = {}

local envyImport = import
local pluginEnv = _ENV
local active
local control
local gameState
local frameError
local observerError
local observer
local playerServer
local playerClient
local playerClock
local playerError
local nextPlayerUpdate = 0
local nextSnapshot = 0
local nextObserverStatus = 0
local nextHudUpdate = 0
local hudError
-- Guest view (config.guestView on a play client). The gate state outlives a
-- hot reload: it holds the stock originals the gate replaced.
local gateState
-- Hot reload count and time (os.time) of the last successful load; the
-- rebound list names the live objects whose class changed to the new copy.
local generation = 0
local nextViewStatus = 0
local nextGateAudit = 0
local viewError
local ownError

local function guestView()
  return config.guestView == true and config.role == "play" and not config.observerSnapshots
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

  local candidate = env.import("ready.lua")
  candidate.Nameplates = env.import("hack/nameplates.lua")
  if config.privateCrossroads then
    candidate.Profile = env.import("hack/crossroads_profile.lua")
  end
  local required = {
    ["hack/menu.lua"] = { "new", "pump", "publish" },
    ["hack/nameplates.lua"] = { "update", "write" },
    ["hack/game.lua"] = { "new", "Install", "OnMap", "CheckEnter",
      "Enter", "BeginPlayback", "PushInput", "SubmitInput", "UpdateInputOwner", "Step", "BodyReport", "RoomRewards", "ReadHeroes",
      "NightStatus",
      "SelectBoon", "GrantGuestBoon", "ClaimGuestBoon", "ClaimBoon", "ObserveTraitGrant", "ApplyGuestSplash",
      "KillAll", "KillAllReceipt", "PrepareScene", "SceneReceipts",
      "RewardCommand" },
    ["dev/bridge.lua"] = { "controlRoot", "sync", "statusText", "claimLines", "actorLine", "killAllLine" },
    ["dev/console.lua"] = { "new", "execute" },
    ["dev/inputs.lua"] = { "parse", "stick" },
    ["protocol/session.lua"] = { "new", "join", "count", "drop", "isAuthority" },
  }
  for path, methods in pairs(required) do
    local module = env.import(path)
    for _, method in ipairs(methods) do
      assert(type(module[method]) == "function", path .. " is missing " .. method)
    end
  end
  assert(candidate.Game == loaded["hack/game.lua"]
    and candidate.Menu == loaded["hack/menu.lua"]
    and candidate.Session == loaded["protocol/session.lua"], "ready.lua must return Game, Menu and Session")
  if config.observerSnapshots or config.cliSnapshots or config.playerPort then
    assert(type(candidate.Game.ReadActors) == "function", "hack/game.lua is missing ReadActors")
  end
  if config.role == "play" then
    assert(type(candidate.Game.ReadLocalInput) == "function", "hack/game.lua is missing ReadLocalInput")
    candidate.BoonMenu = env.import("client/boon_menu.lua")
    assert(type(candidate.BoonMenu.draw) == "function", "client/boon_menu.lua is missing draw")
    candidate.ExitPrompt = env.import("client/exit_prompt.lua")
  end
  if guestView() then
    candidate.Gate = env.import("hack/guest_gate.lua")
    candidate.View = env.import("client/view.lua")
    candidate.Own = env.import("client/own_seat.lua")
    for _, method in ipairs({ "new", "install", "uninstall", "lines" }) do
      assert(type(candidate.Gate[method]) == "function", "hack/guest_gate.lua is missing " .. method)
    end
    for _, method in ipairs({ "update", "publish" }) do
      assert(type(candidate.View[method]) == "function", "client/view.lua is missing " .. method)
    end
  end
  -- The live network objects keep their sockets, seats and state; a reload
  -- swaps their classes for the new copies (rebind below), so a change to
  -- server.lua, play.lua or connection.lua takes effect without a restart.
  if config.playerPort and not config.observerSnapshots then
    if config.role == "play" then
      candidate.Play = env.import("client/play.lua")
      candidate.Client = env.import("client/connection.lua")
      assert(type(candidate.Play.new) == "function" and type(candidate.Play.step) == "function",
        "client/play.lua is missing new or step")
      assert(type(candidate.Client.connect) == "function", "client/connection.lua is missing connect")
    else
      candidate.Server = env.import("authority/server.lua")
      assert(type(candidate.Server.live) == "function" and type(candidate.Server.step) == "function",
        "authority/server.lua is missing live or step")
    end
  end
  if config.observerSnapshots or config.role == "play" then
    local ok, status = pcall(envyImport, "dev/observer_status.lua", env)
    if ok and type(status) == "table" and type(status.publish) == "function" then
      candidate.ObserverStatus = status
    elseif active then
      candidate.ObserverStatus = active.ObserverStatus
    end
  end
  return candidate
end

local function stepPlayers(now)
  if gameState.privateCrossroads and gameState.privateCrossroads.frozen then return end
  if now < nextPlayerUpdate then return end
  nextPlayerUpdate = now + 0.05
  if playerServer then
    return assert(playerServer:step(control.inputTick)).snapshot
  end
  playerClient:step(gameState, rom.gui.is_open())
end

local function updateHud(now, hostSnapshot)
  local g = rom.game
  if config.observerSnapshots or type(g.CreateTextBox) ~= "function" then return end
  if gameState.privateCrossroads and gameState.privateCrossroads.frozen then return end
  if now < nextHudUpdate then return end
  nextHudUpdate = now + 0.05
  local state = gameState.nameplates or {}
  gameState.nameplates = state
  if playerClient and playerClient.view then
    -- Puppets replace the nameplate replicas; erase any left from before.
    active.Nameplates.update(state, g, nil, {}, playerClient.seat, gameState:HeroId())
  elseif playerClient then
    local snap = playerClient.snapshot
    local room = g.CurrentHubRoom or (g.CurrentRun and g.CurrentRun.CurrentRoom)
    playerClient.nameplates = state
    local remoteRoom = snap and snap.room
    active.Nameplates.update(state, g, room, remoteRoom and snap.heroes or {}, playerClient.seat, gameState:HeroId(), remoteRoom)
  elseif control then
    local room = gameState:ActiveRoom(g)
    local heroes = hostSnapshot and hostSnapshot.room and room and hostSnapshot.room.name == room.Name
      and hostSnapshot.heroes or gameState:ReadHeroes()
    local viewer = config.role == "serve+play" and gameState.hostSeat or nil
    active.Nameplates.update(state, g, room, heroes, viewer, gameState:HeroId())
  end
end

local function publishObserverStatus(snapshot, player)
  -- Status is optional. Send the network snapshot first and tolerate a missing
  -- control directory or a file that another process is reading.
  if active.ObserverStatus then
    pcall(active.ObserverStatus.publish, snapshot, player)
  end
end

local function stepObserver()
  local now = observer.clock()
  if now < nextSnapshot then
    return
  end
  nextSnapshot = now + 0.05
  local result, failure = observer:step()
  assert(result, failure)
  if not control and now >= nextObserverStatus then
    nextObserverStatus = now + 0.25
    publishObserverStatus(result.snapshot)
  end
end

local function frame()
  if control then
    local ok, err = pcall(active.Menu.pump, control, gameState)
    if not ok and not frameError then
      frameError = true
      rom.log.warning("[Hades2Together] control sync failed: " .. tostring(err))
    end
  end
  if observer then
    local ok, err = pcall(stepObserver)
    if not ok and not observerError then
      observerError = true
      rom.log.warning("[Hades2Together] snapshot sync failed: " .. tostring(err))
    end
  end
  local now = playerClock and playerClock() or os.clock()
  local hostSnapshot
  if playerClock then
    local ok, result = pcall(stepPlayers, now)
    if not ok and result ~= playerError then
      rom.log.warning("[Hades2Together] player network failed: " .. tostring(result))
    end
    playerError = not ok and result or nil
    if ok then hostSnapshot = result end
  end
  local ok, reason = pcall(updateHud, now, hostSnapshot)
  if not ok and reason ~= hudError then rom.log.warning("[Hades2Together] nameplates: " .. tostring(reason)) end
  hudError = not ok and reason or nil
  if playerClient and playerClient.view and active.View then
    local g = rom.game
    local room = g.CurrentRun and g.CurrentRun.CurrentRoom
    playerClient.view.puppets.report = playerClient.view.puppets.report
      or function(text) rom.log.info("[H2T-puppet] " .. text) end
    -- Audit B #9: a follow that loads too long fails, is reported and retried.
    if gateState and active.Gate.watchFollow then
      local watched, failure = pcall(active.Gate.watchFollow, gateState, g, now, config.followTimeout)
      if not watched then rom.log.warning("[Hades2Together] guest view follow watch: " .. tostring(failure)) end
    end
    local loading = gateState and gateState.following
    -- Seat labels: the display names of the v1 snapshot heroes by seat.
    local names = {}
    for _, hero in ipairs(playerClient.snapshot and playerClient.snapshot.heroes or {}) do
      if hero.playerId and type(hero.displayName) == "string" then names[hero.playerId] = hero.displayName end
    end
    local updated, reason = pcall(active.View.update, playerClient.view, g, now, playerClient.seat,
      gameState:HeroId(), not loading and room and room.Name or nil, names)
    if updated and reason and gateState and not loading then
      local followed, failure = pcall(active.Gate.follow, gateState, g, reason, now)
      if not followed then rom.log.warning("[Hades2Together] guest view follow: " .. tostring(failure)) end
    end
    if not updated and reason ~= viewError then rom.log.warning("[Hades2Together] guest view: " .. tostring(reason)) end
    viewError = not updated and reason or nil
    local own = playerClient.own
    if own and active.Own then
      -- The own seat (client/own_seat.lua): the local stock pad sampler, then
      -- reconciliation and HUD against the newest aligned snapshot.
      local padOk, phase, applied = pcall(gameState.UpdateLocalPad, gameState)
      own.padPhase = padOk and phase or ("error: " .. tostring(phase))
      own.padApplied = padOk and applied or nil
      local view = playerClient.view
      local newest = view.snaps[#view.snaps]
      local aligned = newest and not loading and room and newest.room.name == room.Name
        and view.alignedInst == newest.room.inst and newest or nil
      local ownOk, ownErr = pcall(active.Own.frame, own, g, now, aligned, playerClient.seat,
        gameState:HeroId(), rom.gui.is_open(), view, function(values) return gameState:ApplyOwnHud(values) end)
      if not ownOk and ownErr ~= ownError then rom.log.warning("[Hades2Together] own seat: " .. tostring(ownErr)) end
      ownError = not ownOk and ownErr or nil
    end
    if gateState and gateState.installed and not loading and now >= nextGateAudit and active.Gate.audit then
      -- Persistent state against the baseline of the first guest StartRoom.
      nextGateAudit = now + 5
      local audited, failure = pcall(active.Gate.audit, gateState, g)
      if not audited then rom.log.warning("[Hades2Together] guest gate audit: " .. tostring(failure)) end
    end
    if now >= nextViewStatus then
      nextViewStatus = now + 0.25
      local extra = { "connection=" .. tostring(playerClient.connection) .. " seat=" .. tostring(playerClient.seat) }
      if viewError then extra[#extra + 1] = "viewError=" .. tostring(viewError):gsub("%c", " "):sub(1, 200) end
      if playerClient.own and active.Own then
        pcall(active.Own.lines, playerClient.own, now, extra)
        if ownError then extra[#extra + 1] = "ownError=" .. tostring(ownError):gsub("%c", " "):sub(1, 200) end
      end
      pcall(active.View.publish, (os.getenv("USERPROFILE") or ".") .. "\\Hades2Together\\view-status.txt",
        playerClient.view, g, active.Gate, gateState, extra)
    end
  end
  if playerClient and now >= nextObserverStatus then
    nextObserverStatus = now + 0.25
    publishObserverStatus(playerClient.snapshot, playerClient)
  end
end

local function prepare()
  local candidate = candidateRuntime()
  if gameState then
    return candidate
  end

  if config.observerSnapshots or config.role == "play" then
    return candidate, nil, candidate.Game.new()
  end
  local session = candidate.Session.new(config.role, config.maxPlayers)
  local slot
  local private
  if candidate.Profile then
    assert(config.role == "serve" and config.maxPlayers == 4 and not config.stageName
      and not config.stagePlayerSeats and config.playerPort, "invalid private Crossroads authority configuration")
    private = candidate.Profile.new(session)
    slot = 1
  end
  if config.role == "serve+play" then slot = candidate.Session.join(session, config.playerName or "Player") end
  local newControl = candidate.Menu.new(session)
  local newGame = candidate.Game.new(session, slot)
  newGame.privateCrossroads = private
  if private then
    newGame.roomSerial = private.requestBase
    newGame.walletGiftQuoteSerial = private.requestBase
  end
  return candidate, newControl, newGame, slot
end

local function startPlayers()
  local socket = require("socket")
  if config.role == "play" then
    playerClient = active.Play.new(socket, config, function(line)
      rom.log.info("[H2T-play] " .. line)
    end)
    public.getRemoteSnapshot = function() return playerClient.snapshot, playerClient.seat end
    public.chooseRemoteBoon = function(opportunity, option) return playerClient:chooseBoon(opportunity, option) end
    -- D039/D037: the one guest entry for an exit vote (prompt buttons, the
    -- refused local door use, the test CLI probe).
    public.exitVote = function(op, door)
      if not playerClient.client or playerClient.connection ~= "joined" then return nil, "seat not connected" end
      return playerClient.client:exitVote(op, door)
    end
    if gateState then
      gateState.exitVoteFromDoor = public.exitVote
      -- The door table hack/puppet.lua binds to an unlocked exit: counted by the gate, then Client:exitVote.
      if playerClient.view then
        playerClient.view.puppets.doorUse = function(id) return active.Gate.exitVoteFromDoor(gateState, id) end
      end
    end
  else
    playerServer = assert(active.Server.live(socket, config.playerPort, gameState,
      config.bindAddress, config.stagePlayerSeats))
    rom.log.info("[Hades2Together] player listener " .. (config.bindAddress or "127.0.0.1") .. ":" .. playerServer:port())
  end
  playerClock = socket.gettime
end

local function startObserver()
  local Server = envyImport("authority/server.lua")
  local maxPlayers = control and active.Session.capacity(gameState.session) or config.maxPlayers
  observer = assert(Server.observe(require("socket"), config.port, function()
    return gameState:ReadActors()
  end, maxPlayers))
  rom.log.info("[Hades2Together] observing on 127.0.0.1:" .. observer:port())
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
  if playerServer then swap(playerServer, previous and previous.Server, candidate.Server, "server") end
  if playerClient then
    swap(playerClient, previous and previous.Play, candidate.Play, "play")
    swap(playerClient.client, previous and previous.Client, candidate.Client, "client")
  end
  return rebound
end

-- Reload facts for status lines (test probes read H2TReload): generation 0
-- is the first load; gate = the guest gate state (read only), so a probe can
-- check that each wrapped stock function is wrapped once.
local function publishReload(rebound)
  pluginEnv.H2TReload = { generation = generation, at = os.time and os.time() or nil, rebound = table.concat(rebound, ","),
    gate = gateState }
end

function Reload.load()
  local ok, candidate, newControl, newGame, slot = pcall(prepare)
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
    publishReload(rebound)
    frameError, observerError = nil, nil
  else
    rom.log.warning("[Hades2Together] Lua load failed: " .. tostring(candidate))
  end

  if active then
    -- The loader cleared these even when the candidate could not load.
    rom.gui.add_always_draw_imgui(frame)
    if active.BoonMenu and not config.observerSnapshots then
      rom.gui.add_imgui(function()
        if playerClient then active.BoonMenu.draw(playerClient, ImGui) end
        -- D039 prompt buttons: the same Client:exitVote as the CLI and the door use.
        if playerClient and playerClient.view and active.ExitPrompt then
          active.ExitPrompt.draw(playerClient.view.exitPrompt, ImGui, public.exitVote)
        end
      end)
    end
    if control and not config.observerSnapshots then
      -- D039 prompt buttons of the authority window: Game:ExitVote, as the CLI.
      rom.gui.add_imgui(function()
        if gameState and gameState.DrawExitPrompt then gameState:DrawExitPrompt(ImGui) end
      end)
    end
  end
  if newGame then
    if gameState.privateCrossroads then
      rom.on_import.post(function(path)
        -- RoomLogic imports this after RunLogic and the reward scripts, before
        -- it registers the stock callbacks for pre-creation and map load.
        if path == "DeathLoopLogic.lua" and not gameState.privateCrossroads.bootstrapArmed then
          gameState.privateCrossroads.bootstrapArmed = true
          active.Profile.bootstrap(gameState.privateCrossroads, gameState, rom.game)
        end
      end)
    end
    if config.observerSnapshots or control then gameState:Install() end
    if gateState then
      -- Wrap each stock target as soon as its script defines it, so StartRoom
      -- is replaced before OnAnyLoad first calls it.
      rom.on_import.post(function(path)
        if gateState.installed and active.Gate then active.Gate.install(gateState, rom.game, path) end
      end)
    end
    if config.playerPort and not config.observerSnapshots then
      local started, err = pcall(startPlayers)
      if not started then rom.log.warning("[Hades2Together] player network startup failed: " .. tostring(err)) end
      if gameState.privateCrossroads then
        gameState.privateCrossroads.listener = started and "listening" or
          ("failed: " .. tostring(err):gsub("%c", " "):sub(1, 160))
      end
    end
    if config.observerSnapshots or (config.cliSnapshots and control) then
      local started, err = pcall(startObserver)
      if not started then
        rom.log.warning("[Hades2Together] observer startup failed: " .. tostring(err))
      end
    end
    if not control then
      if config.observerSnapshots then publishObserverStatus() end
      return
    end
    active.Menu.publish(control, gameState, "waiting for first game update")
    print("[Hades2Together] status " .. control.statusPath)
    rom.log.info(string.format(
      "[Hades2Together] control queue ready, role=%s slot=%s page=http://127.0.0.1:%s/",
      gameState.session.role, tostring(slot), tostring(config.devPort)
    ))
  elseif ok then
    rom.log.info(("[Hades2Together] Lua reloaded generation=%d rebound=%s"):format(generation,
      pluginEnv.H2TReload and pluginEnv.H2TReload.rebound or ""))
  end
end

return Reload
