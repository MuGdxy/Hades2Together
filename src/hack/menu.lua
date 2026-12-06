-- Polls the queue on game updates. The control page runs in its own process.
--
-- D122 closed-source engine necessity: Hades II has no native external control
-- or telemetry IPC; this file bridges the authority game loop with the control
-- directory status/ring-log files and console commands.

local Bridge = import("dev/bridge.lua")
local Console = import("dev/console.lua")

local Session = import("protocol/session.lua")
local Messages = import("protocol/messages.lua")
local Phi = import("input/phi.lua")
local MpApi = import("gameplay/mp_api.lua")
local Fallback = MpApi.Fallback
local Camera = import("gameplay/camera.lua")
local CameraHack = import("hack/camera.lua")
local Nameplates = import("hack/nameplates.lua")
local WorldView = import("hack/world_view.lua")
local RingLog = import("authority/ring_log.lua")

local Menu = {}

function Menu.new(session)
  local root = Bridge.controlRoot()
  return {
    console = Console.new(session),
    commandsPath = root .. "\\commands.txt",
    statusPath = root .. "\\status.txt",
  }
end

function Menu.publish(control, game, state, force)
  local claims = Bridge.claimLines(game:RoomRewards())
  local boundIds = {}
  local heroes = game:ReadHeroes(boundIds)
  local night = game:NightStatus()
  local buf = {}
  local function emit(text) buf[#buf + 1] = text end
  emit(Bridge.statusText(control.console))
  emit("control=" .. state .. "\n")
  if control.results then
    emit(table.concat(control.results, "\n") .. "\n")
  end
  emit(("night=%s generation=%s room=%s roomGeneration=%s\n"):format(
    night.phase, night.generation or "none", night.room or "none", night.roomGeneration or "none"))
  emit(night.roomId and ("room=%s id=%d\n"):format(night.room, night.roomId) or "room=unavailable\n")
  emit(game:BodyReport() .. "\n")
  if game.SavedGamesRedirectLine then emit(game:SavedGamesRedirectLine() .. "\n") end
  -- Lines of an installed test package (D029: env kill-all and enter receipts).
  if type(game.TestStatusLines) == "function" then
    for _, line in ipairs(game:TestStatusLines()) do emit(line .. "\n") end
  end
  -- Room-entry barrier (D036): authority only.
  if Session.isAuthority(game.session) then emit(game:RoomSyncLine() .. "\n") end
  -- Down seats and the end of a night (hack/down.lua): authority only.
  if Session.isAuthority(game.session) then emit(game:DownLine() .. "\n") end
  -- Enemy difficulty by the online count (D058-7, hack/enemy_scale.lua): authority only.
  if Session.isAuthority(game.session) and game.EnemyScaleLine then emit(game:EnemyScaleLine() .. "\n") end
  -- Players' closures in and out (D088, hack/closure_link.lua): authority only.
  if Session.isAuthority(game.session) and game.ClosureLines then
    for _, line in ipairs(game:ClosureLines()) do emit(line .. "\n") end
  end
  -- Player connections (authority/server.lua Server:netLines).
  for _, line in ipairs(type(game.netLines) == "table" and game.netLines or {}) do emit(line .. "\n") end
  -- Seat context (D047): authority only.
  if Session.isAuthority(game.session) and game.SeatContextLines then
    for _, line in ipairs(game:SeatContextLines()) do emit(line .. "\n") end
  end
  -- D047 P5 (hack/aggro.lua, hack/seat_use.lua): authority only.
  if Session.isAuthority(game.session) and game.P5Lines then
    for _, line in ipairs(game:P5Lines()) do emit(line .. "\n") end
  end
  -- Retail wrapper registry (hack/hooks.lua): one chain per hooked global.
  if Session.isAuthority(game.session) and game.HookLines then
    for _, line in ipairs(game:HookLines()) do emit(line .. "\n") end
  end
  -- Retail input blocks per seat (combat-risk M1, hack/seat_block.lua).
  if Session.isAuthority(game.session) and game.SeatBlockLines then
    for _, line in ipairs(game:SeatBlockLines()) do emit(line .. "\n") end
  end
  -- World events on every seat (D081, combat-risk M3/M4/M5, hack/seat_world.lua).
  if Session.isAuthority(game.session) and game.SeatWorldLines then
    for _, line in ipairs(game:SeatWorldLines()) do emit(line .. "\n") end
  end
  -- Cross-room exit vote (D039): authority only.
  if Session.isAuthority(game.session) then
    for _, line in ipairs(game:ExitVoteLines()) do emit(line .. "\n") end
    -- The Crossroads local mode (D068).
    for _, line in ipairs(game:HubLocalLines()) do emit(line .. "\n") end
    -- Each seat's personal state changes from its guest (H4).
    for _, line in ipairs(game:SeatUplinkLines()) do emit(line .. "\n") end
    -- World write requests from the local Crossroads (H5).
    for _, line in ipairs(game:HubClaimLines()) do emit(line .. "\n") end
    for _, line in ipairs(game:HubTalkLines()) do emit(line .. "\n") end
    for _, line in ipairs(game:WorldClockLines()) do emit(line .. "\n") end
    -- Dialogue and its choice vote (D056/D057).
    for _, line in ipairs(game:TalkLines()) do emit(line .. "\n") end
    -- The story scenes (M0 G11-G13): the Fated List, the remembrance, the end credits.
    for _, line in ipairs(game:StoryLines()) do emit(line .. "\n") end
    -- Per-seat run-clear screen (D061-2) and authority guestUi summary.
    if game.RunClearLines then
      for _, line in ipairs(game:RunClearLines()) do emit(line .. "\n") end
    end
    -- Locking cutscene / presentation global barrier (D093, hack/cutscene.lua).
    if game.CutsceneLines then
      for _, line in ipairs(game:CutsceneLines()) do emit(line .. "\n") end
    end
    if game.GuestUiLine then emit(game:GuestUiLine() .. "\n") end
    -- Built-in HTTP status & ops server (D055, authority/web.lua).
    if control.authWebLine then emit(control.authWebLine .. "\n") end
    -- Fixed-capacity O(1) ring log bounded snapshot (D122, authority/ring_log.lua).
    if game.ringLog then
      RingLog.flush(game.ringLog, nil, force)
    end
    -- Speech/subtitle ev2 sync counters (D041/D065/D078, hack/world_view.lua).
    emit(WorldView.speechLine(game.worldView) .. "\n")
    -- Teleport direct-jump counters (D100, hack/world_view.lua).
    emit(WorldView.teleportLine(game.worldView) .. "\n")
    -- Authority bbox + margin frame-all camera (D101, hack/camera.lua).
    emit(CameraHack.line(game.authorityCamera or Camera.new(), "camera") .. "\n")
    -- D123: Flood-Fill / QP scatter / A* profile & L1/L2/L3 cache telemetry (hack/seat_nav.lua).
    if game.SeatNavLine then emit(game:SeatNavLine() .. "\n") end
    -- D136 B3: explicit authority and global fallback telemetry.
    emit(Fallback.line(game.fallbacks, "authorityFallbacks") .. "\n")
    emit(Fallback.line(Fallback.global(), "globalFallbacks") .. "\n")
  end
  for _, hero in ipairs(heroes) do emit(Bridge.actorLine("hero", hero) .. "\n") end
  local plates = {}
  Nameplates.write(game.nameplates, heroes, plates)
  for _, line in ipairs(plates) do emit(line .. "\n") end
  for seat in pairs(game.session.slots) do
    if not boundIds[seat] then emit("unbound seat=" .. seat .. "\n") end
  end
  for _, line in ipairs(claims) do emit(line .. "\n") end
  local text = table.concat(buf)
  if not force and control.lastStatusText == text then
    control.statusSkipped = (control.statusSkipped or 0) + 1
    return false
  end
  local report = io.open(control.statusPath, "wb")
  if report then
    report:write(text)
    report:close()
    control.lastStatusText = text
    control.statusWrites = (control.statusWrites or 0) + 1
    return true
  end
  return false
end

function Menu.handlers(game, tick, cfg)
  local mpApi = type(game.MpApi) == "function" and game:MpApi() or nil
  return {
    input = function(playerId, state)
      if type(game.RouteBoundary) == "function" then
        local adapter = game._consolePhiAdapter or Phi.newAdapter()
        game._consolePhiAdapter = adapter
        local intent = Phi.fromCli(adapter, {
          moveX = type(state) == "table" and state.moveX or 0,
          moveY = type(state) == "table" and state.moveY or 0,
          tokens = type(state) == "table" and state.channels or {},
        })
        local env = Messages.env(playerId, 1, 1, 0, tick or 0, os.clock())
        local pose = Messages.ePose(env, {
          x = intent.move.x,
          y = intent.move.y,
          z = 0,
          vx = intent.move.x,
          vy = intent.move.y,
          vz = 0,
          aimAngle = intent.aimAngle or 0,
          mode = (intent.move.x ~= 0 or intent.move.y ~= 0) and "walk" or "idle",
          ackSnapTick = 0,
        })
        return game:RouteBoundary(playerId, pose)
      end
      return nil, "input routing unavailable"
    end,
    boon = function(seat, room, reward, round, choice)
      return MpApi.authorityCall(game, "boonChoice", "claim", seat, room, reward, round, choice)
    end,
    mpApi = mpApi,
    game = game,
    config = cfg,
    command = function(words)
      if words[1] == "exit" then return game:ExitVoteCommand(words) end
      if words[1] == "runclear" then return game:RunClearCommand(words) end
      if words[1] == "cutscene" then return game:CutsceneCommand(words) end
      if words[1] == "seatctx" then return game:SeatContextCommand(words) end
      if words[1] == "aggro" then return game:AggroCommand(words) end
      if words[1] == "use" then return game:UseCommand(words) end
      if words[1] == "wallet" then return game:WalletCommand(words) end
      if words[1] == "buy" then return game:WorldBuyCommand(words) end
      if words[1] == "gift" then return game:TeamGiftCommand(words) end
      if words[1] == "h2tsave" then return game:H2TSaveCommand(words) end
      if words[1] == "talk" then return game:TalkCommand(words) end
      if words[1] == "scale" then return game:ScaleCommand(words) end
      if words[1] == "clone" then return game:CloneCommand(words) end
      if words[1] == "questlog" then return game:QuestLogCommand(words) end
      if words[1] == "story" then return game:StoryCommand(words) end
      return game:RewardCommand(words)
    end,
  }
end

function Menu.execute(control, game, line, cfg)
  return Console.execute(control.console, line, Menu.handlers(game, control.inputTick or 0, cfg))
end

function Menu.pump(control, game)
  if type(game.UpdateInputOwner) == "function" then game:UpdateInputOwner() end
  local console = control.console
  local tick = (control.inputTick or 0) + 1
  control.inputTick = tick
  local results = Bridge.sync(console, control.commandsPath, Menu.handlers(game, tick))
  if #results > 0 then
    control.results = results
  end
  local now = os.clock()
  local dt = 0
  if control.lastClock then
    dt = now - control.lastClock
  end
  control.lastClock = now
  game:Install()
  game:Step(dt, tick)
  if Session.isAuthority(game.session) then
    if type(game.SyncRoomOffers) == "function" then pcall(game.SyncRoomOffers, game) end
    pcall(CameraHack.updateAuthority, game, now)
  end
  Menu.publish(control, game, "polling", #results > 0)
end

return Menu
