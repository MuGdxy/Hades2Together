local function readSource(root, name)
  local file = assert(io.open(root .. "/src/" .. name, "rb"))
  local source = assert(file:read("*a"))
  file:close()
  return source
end

local function mockLoader(root)
  local mock = { edits = {}, frames = {}, imports = {}, maps = {}, warnings = {},
    info = {}, polls = 0, clock = 0, entered = {}, inputs = {}, forbiddenCalls = {},
    locations = {}, threads = {}, allowSave = false }
  mock.edits["config.lua"] = readSource(root, "config.lua"):gsub("playerPort = 27780", "playerPort = false")
  local controlPath = "mock-home\\Hades2Together\\"
  local commandsPath = controlPath .. "commands.txt"
  local statusPath = controlPath .. "status.txt"
  local files = {
    [controlPath .. "inputs.txt"] = "2 1 0 0.05\n2 0 1 5\n",
    ["mock-content/Maps/F_Test.map_text"] = "",
    ["mock-content/Maps/F_Combat01.map_text"] = "",
  }

  local game = { RoomData = { F_Test = { DebugOnly = true }, F_Combat01 = {} } }
  function game.StartNewGame() end
  function game.GetConfigOptionValue(args)
    assert(args.Name == "AllowSaveLoad")
    return mock.allowSave
  end
  function game.thread(fn)
    local co = coroutine.create(fn)
    mock.threads[#mock.threads + 1] = co
    assert(coroutine.resume(co))
  end
  function game.OnAnyLoad(args)
    mock.maps[#mock.maps + 1] = args[1]
  end
  function game.GetLocation(args)
    return mock.locations[args.Id] or { X = 0, Y = 0 }
  end
  for _, method in ipairs({ "SpawnObstacle", "SpawnUnit", "Move", "Stop", "Teleport", "SendControlInput",
    "SetAnimation", "SetAngle", "SetGoalAngle" }) do
    game[method] = function()
      mock.forbiddenCalls[#mock.forbiddenCalls + 1] = method
      error("unexpected call to " .. method)
    end
  end
  function game.LoadMap(args)
    mock.entered[#mock.entered + 1] = args.Name
  end
  mock.game = game

  local public = setmetatable({ _PLUGIN = { plugins_mod_folder_path = root .. "/src" } }, {
    __index = _G,
  })
  public.captureInput = function(seat, frame)
    mock.inputs[#mock.inputs + 1] = { seat = seat, frame = frame }
    return true
  end
  public.captureObservedGame = function(instance)
    mock.observedGame = instance
    if mock.observerFailure then
      error(mock.observerFailure, 0)
    end
  end
  public.require = function(name)
    assert(name == "socket")
    return mock.observerSocket
  end
  public.bindObserver = function(socket, port, readActors, maxPlayers)
    assert(socket == mock.observerSocket and port == 0)
    mock.observerStarts = (mock.observerStarts or 0) + 1
    mock.observerCapacity = maxPlayers
    local function read()
      mock.observed = readActors()
      return mock.observed
    end
    if mock.observerFactory then
      mock.liveObserver = assert(mock.observerFactory(socket, port, read, maxPlayers))
      return mock.liveObserver
    end
    return {
      port = function() return 12345 end,
      clock = function() return mock.clock end,
      step = function()
        read()
        mock.observerTick = (mock.observerTick or 0) + 1
        return { snapshot = {
          tick = mock.observerTick, heroes = mock.observed.heroes,
          enemies = mock.observed.enemies, room = mock.observed.room,
        } }
      end,
    }
  end
  local private = setmetatable({ public = public }, { __index = public })
  public.rom = {
    game = game,
    paths = { Content = function() return "mock-content" end },
    gui = {
      add_always_draw_imgui = function(fn) mock.frames[#mock.frames + 1] = fn end,
      add_imgui = function(fn) mock.drawMenu = fn end,
      is_open = function() return mock.menuOpen end,
    },
    on_import = { pre = function(fn) mock.imports[#mock.imports + 1] = fn end },
    mods = { ["LuaENVY-ENVY"] = { auto = function()
      -- ENVY binds each entry chunk to the same private environment on reload.
      local fn = debug.getinfo(2, "f").func
      local index = 1
      while debug.getupvalue(fn, index) ~= "_ENV" do
        assert(debug.getupvalue(fn, index))
        index = index + 1
      end
      debug.upvaluejoin(fn, index, function() return private end, 1)
    end } },
    log = {
      info = function(line) mock.info[#mock.info + 1] = line end,
      warning = function(line) mock.warnings[#mock.warnings + 1] = line end,
      error = error,
    },
  }
  mock.rom = public.rom
  mock.public = public
  public.io = { open = function(path, mode)
    if path == statusPath and mode == "wb" and mock.statusError then
      error(mock.statusError, 0)
    end
    if mode == "rb" and files[path] == nil then
      return nil
    end
    if mode == "wb" then
      files[path] = ""
    end
    return {
      read = function() return files[path] end,
      write = function(_, chunk)
        files[path] = (files[path] or "") .. chunk
        return true
      end,
      close = function() return true end,
    }
  end }
  public.os = {
    getenv = function() return "mock-home" end,
    clock = function() return mock.clock end,
    rename = function(from, to)
      assert(from == commandsPath)
      mock.polls = mock.polls + 1
      if mock.pollError then
        error(mock.pollError, 0)
      end
      if files[from] == nil or files[to] ~= nil then
        return nil
      end
      files[to], files[from] = files[from], nil
      return true
    end,
    remove = function(path) files[path] = nil end,
  }

  private.import = function(path, env)
    -- Like ENVY 1.2.1, every import compiles the current file in the supplied
    -- environment or the plugin's private environment.
    return assert(load(mock.edits[path] or readSource(root, path), "@" .. path, "t", env or private))()
  end
  private.import_as_fallback = function(fallback)
    getmetatable(private).__index = function(_, key)
      local value = fallback[key]
      if value ~= nil then
        return value
      end
      return public[key]
    end
  end
  private._G = private

  function mock:reload()
    -- Hell2Modding clears both loader callback lists, keeps the plugin
    -- environment and reruns main.lua. The game's OnAnyLoad list survives.
    self.frames, self.imports, self.drawMenu = {}, {}, nil
    assert(loadfile(root .. "/src/main.lua", "t", public))()
  end

  function mock:poll(time)
    self.clock = time
    for _, frame in ipairs(self.frames) do
      frame()
    end
    return files[statusPath] or ""
  end

  function mock:queue(text)
    files[commandsPath] = text
  end

  function mock:status()
    return files[statusPath]
  end

  function mock:removeMapAsset(mapName)
    files["mock-content/Maps/" .. mapName .. ".map_text"] = nil
  end

  function mock:setInputs(text)
    files[controlPath .. "inputs.txt"] = text
  end

  return mock
end

return function(root, test, eq, viewport)
  local hasSocket, socket = pcall(require, "socket")
  if hasSocket then
    test("play input and boon requests use the current TCP seat and receive authoritative snapshots", function()
      local host, guest = mockLoader(root), mockLoader(root)
      host.edits["config.lua"] = 'return {role="serve", playerPort=0}'
      host.edits["hack/game.lua"] = readSource(root, "hack/game.lua")
        :gsub("function Game:PushInput%(playerId, frame%).-\nend",
          "function Game:PushInput(playerId, frame) captureObservedGame(self); return captureInput(playerId, frame) end")
      host.game.CurrentRun = { Hero = { ObjectId = 40000, Health = 17, MaxHealth = 30 },
        CurrentRoom = { Name = "F_Combat01" } }
      host.game.GetName = function() return "_PlayerUnit" end
      host.game.IsAlive = function() return true end
      host.game.SessionState = { MapLoads = 1 }
      local actor = { ObjectId = 82, Health = 24, MaxHealth = 30 }
      host.rom.data = { h2t_guest_actor = function() return { id = 82, load = 1, actor = actor } end }
      local capture = host.public.captureInput
      host.public.captureInput = function(seat, frame)
        assert(seat == 2)
        -- The fixture replaces native input. Supply its room-owned binding
        -- on first use, and retain it across the simulated reconnect.
        local game = host.observedGame
        if not game.guestInputs[seat] then
          local run = host.game.CurrentRun
          game.guestInputs[seat] = { actor = actor, id = actor.ObjectId, hero = run.Hero,
            room = run.CurrentRoom, load = host.game.SessionState.MapLoads,
            slot = game.session.slots[seat], session = game.session }
        end
        host.locations[82] = { X = frame.moveX, Y = frame.moveY }
        return capture(seat, frame)
      end
      local listener
      host.observerSocket = setmetatable({ tcp = function()
        listener = assert(socket.tcp())
        return listener
      end }, { __index = socket })
      host:reload()
      local port = assert(table.concat(host.info, "\n"):match("player listener 127%.0%.0%.1:(%d+)"))
      -- A serve instance starts empty. Its first real connection owns the stock hero.
      local primaryName = "渡鸦 甲"
      local primary = assert(import("client/connection.lua").connect(socket, port, primaryName))
      host:poll(0)
      assert(primary:poll())
      eq(primary.playerId, 1)
      eq(primary.snapshot.heroes[1].playerId, primary.playerId)
      eq(primary.snapshot.heroes[1].id, 40000)
      eq(primary.snapshot.heroes[1].displayName, primaryName)
      guest.edits["config.lua"] = 'return {role="play",playerName="Remote",playerPort=' .. port .. '}'
      local raw
      guest.observerSocket = setmetatable({ tcp = function()
        raw = assert(socket.tcp())
        return raw
      end }, { __index = socket })
      guest.game.CurrentRun = { Hero = { ObjectId = 777 }, CurrentRoom = { Name = "F_Combat01" } }
      local objects = { [777] = { X = 80, Y = 100 } }
      viewport(guest.game, objects)
      guest.game.IsControlDown = function(args) return args.Name == "Right" or args.Name == "Attack2" end
      guest:reload()
      local function untilSeen(predicate)
        local deadline = socket.gettime() + 3
        repeat
          local now = socket.gettime()
          guest:poll(now)
          host:poll(now)
          if predicate() then return end
          socket.sleep(0.005)
        until socket.gettime() > deadline
        error("network timeout: " .. table.concat(host.warnings, "/") .. " " .. tostring(guest:status()))
      end
      untilSeen(function()
        local snap = guest.public.getRemoteSnapshot()
        return snap and snap.heroes[2] and snap.heroes[2].x == 1
      end)
      local snapshot, seat = guest.public.getRemoteSnapshot()
      eq(seat, 2)
      eq(snapshot.heroes[1].id, 40000)
      eq(snapshot.heroes[1].hp, 17)
      eq(snapshot.heroes[2].id, 82)
      eq(snapshot.heroes[2].playerId, seat)
      eq(host.inputs[1].seat, seat)
      eq(host.inputs[1].frame.moveX, 1)
      eq(host.inputs[1].frame.buttons, 2)
      guest.game.IsControlDown = function() return false end
      untilSeen(function() return host.inputs[#host.inputs].frame.moveX == 0 end)
      eq(host.inputs[#host.inputs].frame.buttons, 0)
      local lastSeq = host.inputs[#host.inputs].frame.seq
      local slot = host.observedGame.session.slots[seat]
      raw:close()
      untilSeen(function() return not slot.connected end)
      untilSeen(function() return slot.connected and slot.connectionGeneration == 2
        and guest.public.getRemoteSnapshot() and host.inputs[#host.inputs].seat == seat end)
      local previous = #host.inputs
      guest.game.IsControlDown = function(args) return args.Name == "Left" end
      untilSeen(function() return #host.inputs > previous and host.inputs[#host.inputs].frame.moveX == -1 end)
      eq(host.inputs[#host.inputs].seat, seat)
      assert(host.inputs[#host.inputs].frame.seq > lastSeq)
      assert(host.observedGame.session.slots[seat] == slot)
      -- Only the game-side offer and grant result are fixtures. Both plugin
      -- endpoints, the authenticated request and the snapshot use real TCP.
      local game = host.observedGame
      host:queue("player add Other\n")
      local option, opportunity = "PoseidonWeaponBoon", "7/2/1"
      local special = "PoseidonSpecialBoon"
      local claim = { playerId = seat, state = "eligible", options = { option },
        opportunity = opportunity, grantOption = option }
      local other = { playerId = 3, state = "eligible", options = { option },
        opportunity = "7/2/2", grantOption = option }
      local readActors = game.ReadActors
      function game:ReadActors()
        local actors = readActors(self)
        actors.room = { id = 7, name = "F_Combat01", leaving = false, exitsUnlocked = false,
          rewards = { { id = 2, encounterId = 1, kind = "PoseidonUpgrade", claims = { claim, other } } } }
        return actors
      end
      local token, selections = {}, 0
      function game:SelectBoon(room, reward, beneficiary, choice, round)
        assert(room == 7 and reward == 2 and round == 1 and beneficiary == seat and choice == special)
        selections = selections + 1
        return token
      end
      function game:GrantGuestBoon(room, reward, beneficiary, selection)
        assert(room == 7 and reward == 2 and beneficiary == seat and selection == token)
        claim.state, claim.choice = "consumed", special
        claim.opportunity, claim.grantOption, claim.grantOptions = nil, nil, nil
        return "fixture-instance"
      end
      local function remoteClaim()
        local snap = guest.public.getRemoteSnapshot()
        return snap and snap.room and snap.room.rewards and snap.room.rewards[1].claims[1]
      end
      untilSeen(function() return remoteClaim() and remoteClaim().opportunity == opportunity end)
      untilSeen(function() return guest:status():find("nameplate seat=2 actor=82 target=777", 1, true) end)
      local found, arrow = {}
      for id, obj in pairs(objects) do
        if obj.text then found[obj.text] = obj.parent end
        if obj.animation == "Arrow_DownHighlight" then
          eq(arrow, nil)
          eq(obj.parent, 777)
          arrow = id
        end
      end
      assert(found[primaryName] and found[primaryName] ~= 40000)
      eq(objects[found[primaryName]].GrannyModel, "Melinoe_Mesh")
      eq(found.Remote, nil)
      assert(arrow and guest:status():find("target=777 label=none arrow=" .. arrow .. " name=Remote", 1, true))
      assert(game.session.slots[3].name == "Other")
      assert(not guest.public.chooseRemoteBoon("7/2/2", option))
      assert(not guest.public.chooseRemoteBoon(opportunity, "PoseidonCastBoon"))
      -- Even a hand-written frame cannot name a different beneficiary.
      local writer = assert(import("net/tcp.lua").attach(raw))
      assert(writer:send("boon", { t = "boon", playerId = 3, opportunity = opportunity, option = option }))
      writer:flush()
      untilSeen(function() return guest:status():find("invalid boon request", 1, true) end)
      eq(selections, 0)
      assert(guest.public.chooseRemoteBoon(opportunity, option))
      -- An old socket may already have bytes pending when the CLI replaces its generation.
      previous = #host.inputs
      host:queue("player remove Remote\nplayer add Remote\n")
      untilSeen(function() return guest:status():find("connection=retrying", 1, true) end)
      eq(objects[arrow], nil)
      eq(#host.inputs, previous)
      eq(selections, 0)
      assert(slot.connected and slot.connectionGeneration == 3)
      claim.options = { option, special, "PoseidonCastBoon" }
      claim.grantOptions = { option, special }
      host:queue("player remove Remote\n")
      untilSeen(function() return slot.connectionGeneration == 4 and remoteClaim() and remoteClaim().opportunity end)
      untilSeen(function()
        return guest:status():find("nameplate seat=2 actor=82 target=777 label=none arrow=%d+ name=Remote") ~= nil
      end)
      local own = remoteClaim()
      assert(not guest.public.chooseRemoteBoon(own.opportunity, "PoseidonCastBoon"))
      local labels, buttons = {}, {}
      guest.public.ImGui = {
        Begin = function() return true end, End = function() end,
        TextUnformatted = function(label) labels[label] = true end,
        Button = function(label)
          buttons[#buttons+1] = label
          return label == special .. "##" .. opportunity
        end,
      }
      -- The authority's only menu is the exit vote prompt (D039): nothing without a vote.
      if host.drawMenu then
        host.public.ImGui = { Begin = function() error("host drew a window without a vote") end }
        host.drawMenu()
      end
      guest.menuOpen = true
      guest.drawMenu()
      eq(table.concat(buttons, ","), option .. "##" .. opportunity .. "," .. special .. "##" .. opportunity)
      untilSeen(function()
        return remoteClaim() and remoteClaim().state == "consumed" and host.inputs[#host.inputs].frame.moveX == 0
      end)
      buttons = {}
      guest.drawMenu()
      eq(#buttons, 0)
      assert(labels[special] and labels["PoseidonUpgrade #2 | consumed"])
      eq(selections, 1)
      eq(remoteClaim().playerId, seat)
      eq(remoteClaim().choice, special)
      eq(guest.public.getRemoteSnapshot().room.rewards[1].claims[2].state, "eligible")
      assert(not guest.public.chooseRemoteBoon(opportunity, option))
      eq(#guest.maps, 0)
      eq(guest.polls, 0)
      -- dual reload (docs/dual-instance.md): a hot reload gives the live
      -- server, play client and connection the new classes; the sockets,
      -- seat and connection generation stay.
      local function patch(source, class, code)
        local text, n = source:gsub("\nreturn " .. class .. "%s*$", "\n" .. code .. "\nreturn " .. class .. "\n")
        eq(n, 1)
        return text
      end
      host.edits["authority/server.lua"] = patch(readSource(root, "authority/server.lua"), "Server",
        "local markedStep = Server.step\nfunction Server:step(...) if not self.marked then self.marked = true; rom.log.info('mark server-v2') end return markedStep(self, ...) end")
      guest.edits["client/play.lua"] = patch(readSource(root, "client/play.lua"), "Play",
        "local markedStep = Play.step\nfunction Play:step(...) if not self.marked then self.marked = true; rom.log.info('mark play-v2') end return markedStep(self, ...) end")
      guest.edits["client/connection.lua"] = patch(readSource(root, "client/connection.lua"), "Client",
        "function Client:reloadMark() return 'client-v2' end")
      local generationBefore = slot.connectionGeneration
      for round = 1, 2 do
        host:reload()
        guest:reload()
        eq(host.info[#host.info], ("[Hades2Together] Lua reloaded generation=%d rebound=server"):format(round))
        eq(guest.info[#guest.info], ("[Hades2Together] Lua reloaded generation=%d rebound=play,client"):format(round))
        eq(#host.frames, 1)
        eq(#guest.frames, 1)
      end
      local inputsBefore = #host.inputs
      guest.menuOpen = false
      guest.game.IsControlDown = function(args) return args.Name == "Right" end
      untilSeen(function() return #host.inputs > inputsBefore and host.inputs[#host.inputs].frame.moveX == 1 end)
      eq(host.inputs[#host.inputs].seat, seat)
      eq(slot.connectionGeneration, generationBefore)
      eq(select(2, guest.public.getRemoteSnapshot()), seat)
      local function count(lines, text)
        local n = 0
        for _, line in ipairs(lines) do if line == text then n = n + 1 end end
        return n
      end
      eq(count(host.info, "mark server-v2"), 1)
      eq(count(guest.info, "mark play-v2"), 1)
      primary:close()
      raw:close()
      listener:close()
    end)
  end
  test("observer bootstrap preserves its listener and only reads the game", function()
    local mod = mockLoader(root)
    mod.observerSocket = {}
    mod.edits["config.lua"] = "return { observerSnapshots = true, port = 0 }"
    mod.edits["authority/server.lua"] = "return { observe = bindObserver }"
    mod.edits["hack/menu.lua"] = [[
      local function forbidden() error("observer used CLI game controls") end
      return { new = forbidden, pump = forbidden, publish = forbidden }
    ]]
    local game = readSource(root, "hack/game.lua"):gsub("return Game\n", [[
      local function forbidden() error("observer used a game write method") end
      Game.BindHero, Game.PushInput, Game.Step = forbidden, forbidden, forbidden
      local read = Game.ReadActors
      Game.ReadActors = function(self)
        local sample = read(self)
        sample.version = VERSION
        return sample
      end
      return Game
    ]])
    mod.edits["hack/game.lua"] = game:gsub("VERSION", '"first"')
    mod:reload()
    assert(mod:status():find("snapshot=waiting", 1, true))
    mod.game.CurrentRun = { CurrentRoom = {
      Name = "F_Combat01", Encounter = { Name = "FIntroFight", Completed = false },
    } }
    mod.game.SessionState = { MapLoads = 1 }
    mod.game.SessionMapState = { DeferredObstacleInitializationFinished = true }
    eq(#mod.maps, 1)
    mod.maps[1]({ name = "F_Combat01" })
    local firstStatus = mod:poll(0)
    assert(firstStatus:find("Read-only observer\ntick=1\n", 1, true), firstStatus)
    assert(firstStatus:find("room=F_Combat01 id=1", 1, true), firstStatus)
    assert(firstStatus:find("encounter=FIntroFight id=1 completed=false", 1, true), firstStatus)
    eq(mod.observed.version, "first")
    eq(mod.observed.room.id, 1)
    eq(mod.observed.room.encounter.id, 1)
    eq(mod.observerStarts, 1)
    eq(#mod.frames, 1)
    eq(mod.polls, 0)
    eq(#mod.warnings, 0)

    mod.edits["hack/game.lua"] = game:gsub("VERSION", '"second"')
    mod:reload()
    mod:poll(0.01)
    eq(mod.observed.version, "first")
    mod:poll(0.06)
    eq(mod.observed.version, "second")
    eq(mod.observerTick, 2)
    eq(mod:status(), firstStatus)
    eq(mod.observed.room.id, 1)
    eq(mod.observed.room.encounter.id, 1)
    eq(mod.observerStarts, 1)
    eq(#mod.frames, 1)
    eq(#mod.maps, 1)
    eq(mod.polls, 0)
    eq(#mod.warnings, 0)
    mod.statusError = "fixture status sink failed"
    eq(mod:poll(0.26), firstStatus)
    eq(mod.observerTick, 3)
    eq(#mod.warnings, 0)
    mod.statusError = nil
    mod.edits["dev/observer_status.lua"] = "error('invalid optional status edit')"
    mod:reload()
    local recovered = mod:poll(0.52)
    assert(recovered:find("tick=4\n", 1, true), recovered)
    eq(#mod.warnings, 0)
    eq(mod.observerStarts, 1)

    mod.edits["dev/observer_status.lua"] = "return 17"
    mod.edits["hack/game.lua"] = game:gsub("VERSION", '"third"')
    mod:reload()
    local afterMalformedReturn = mod:poll(0.78)
    assert(afterMalformedReturn:find("tick=5\n", 1, true), afterMalformedReturn)
    eq(mod.observed.version, "third")
    eq(mod.observerStarts, 1)
    eq(#mod.frames, 1)
    eq(#mod.warnings, 0)
  end)

  test("authority CLI pumps every frame while its game publishes read-only snapshots", function()
    local mod = mockLoader(root)
    mod.observerSocket = {}
    local socketAvailable, socket = pcall(require, "socket")
    if socketAvailable then
      mod.observerFactory = import("authority/server.lua").observe
      mod.observerSocket = setmetatable({ gettime = function() return mod.clock end }, { __index = socket })
    end
    local function snapshotTick()
      return mod.liveObserver and mod.liveObserver.tick or mod.observerTick
    end
    mod.edits["config.lua"] = 'return { role = "serve+play", cliSnapshots = true, port = 0, maxPlayers = 5 }'
    mod.edits["authority/server.lua"] = "return { observe = bindObserver }"
    mod.edits["dev/observer_status.lua"] = "error('CLI must own status.txt')"
    mod.game.CurrentRun = {
      Hero = { ObjectId = 99, Health = 30, MaxHealth = 30 },
      CurrentRoom = { Name = "F_Combat01" },
    }
    mod.game.SessionState = { MapLoads = 1 }
    mod.game.SessionMapState = { DeferredObstacleInitializationFinished = true }
    mod.game.GetName = function() return "_PlayerUnit" end
    mod.game.IsAlive = function() return true end
    local game = readSource(root, "hack/game.lua"):gsub("return Game\n", [[
      local step = Game.Step
      Game.PushInput = function(self, seat, frame)
        return captureInput(seat, frame)
      end
      function Game:Step(dt, tick)
        self.compatibilityTick = tick
        return step(self, dt, tick)
      end
      local read = Game.ReadActors
      function Game:ReadActors()
        captureObservedGame(self)
        local sample = read(self)
        sample.inputTick = self.compatibilityTick
        sample.version = VERSION
        return sample
      end
      return Game
    ]])
    mod.edits["hack/game.lua"] = game:gsub("VERSION", '"first"')

    mod:reload()
    local subscriber
    if mod.liveObserver then
      subscriber = assert(import("client/connection.lua").connect(socket, mod.liveObserver:port(), "Player"))
    end
    local function receive(tick, hp, expectedError)
      if not subscriber then
        return
      end
      local rejection
      for _ = 1, 100 do
        for _, item in ipairs(assert(subscriber:poll())) do
          if item.kind == "error" then
            rejection = item.msg.reason
          end
        end
        if subscriber.tick == tick and rejection == expectedError then
          eq(subscriber.snapshot.heroes[1].hp, hp)
          return
        end
        socket.sleep(0.005)
      end
      error("subscriber did not receive the expected snapshot or error")
    end
    mod.maps[1]({ name = "F_Combat01" })
    mod:setInputs("name 5 Fifth\n5 0.5 0 0.001\n")
    mod:queue("play\n")
    local status = mod:poll(0)
    assert(status:find("control=polling", 1, true), status)
    assert(status:find("OK play", 1, true), status)
    assert(not status:find("control=observer", 1, true), status)
    local instance = assert(mod.observedGame)
    eq(instance.session.maxPlayers, 5)
    eq(mod.observerCapacity, 5)
    eq(mod.observed.inputTick, 1)
    eq(mod.observed.heroes[1].id, 99)
    eq(instance.session.slots[1].name, "Player")
    for id = 2, 4 do eq(instance.session.slots[id], nil) end
    eq(instance.session.slots[5].name, "Fifth")
    eq(mod.inputs[1].seat, 5)
    eq(mod.inputs[1].frame.playerId, 5)
    eq(mod.inputs[1].frame.moveX, 0.5)
    receive(1, 30)
    if subscriber then
      eq(subscriber.maxPlayers, 5)
      assert(subscriber:sendInput({ moveX = 1, buttons = 1 }))
    end

    mod:queue("player add Guest\nplayer add Another\ninput 1 0.5 0 Attack2\n")
    status = mod:poll(0.01)
    assert(status:find("OK joined 3 Another", 1, true), status)
    eq(mod.polls, 2)
    eq(snapshotTick(), 1)
    eq(#mod.inputs, 3)
    eq(mod.inputs[2].seat, 1)
    eq(mod.inputs[2].frame.tick, 2)
    eq(mod.inputs[2].frame.moveX, 0.5)
    eq(mod.inputs[2].frame.buttons, 2)
    eq(mod.inputs[3].seat, 5)
    eq(mod.inputs[3].frame.moveX, 0)

    mod.observerFailure = "fixture reader failed"
    mod:poll(0.06)
    mod:poll(0.12)
    eq(mod.polls, 4)
    eq(snapshotTick(), 1)
    eq(#mod.warnings, 1)
    assert(mod.warnings[1]:find("snapshot sync failed: fixture reader failed", 1, true))
    mod.observerFailure = nil

    mod.edits["hack/game.lua"] = game:gsub("VERSION", '"second"')
    mod:reload()
    mod:reload()
    eq(#mod.frames, 1)
    eq(#mod.maps, 1)
    eq(mod.observerStarts, 1)
    eq(mod.observed.version, "first")
    mod.game.CurrentRun.Hero.Health = 24
    status = mod:poll(0.18)
    eq(mod.observedGame, instance)
    eq(snapshotTick(), 2)
    eq(mod.observed.version, "second")
    eq(mod.observed.inputTick, 5)
    eq(mod.observed.heroes[1].hp, 24)
    eq(instance.session.slots[3].name, "Another")
    assert(status:find("control=polling", 1, true), status)
    eq(#mod.inputs, 3)
    receive(2, 24, "observer connection is read-only")
    mod:setInputs("name 4 Reserved\nname 5 Reserved\n")
    mod:queue("play\n")
    status = mod:poll(0.20)
    assert(status:find("name reserved at another seat", 1, true), status)
    eq(instance.session.slots[4], nil)
    mod:setInputs("name 5 Fifth\n5 1 0 0.1\n")
    mod:queue("player remove Fifth\nplay\n")
    mod:poll(0.22)
    eq(instance.session.slots[5].connected, false)
    eq(#mod.inputs, 3)
    if subscriber then
      subscriber:close()
      mod.liveObserver:close()
    end
  end)

  test("observer status formats only the fields supplied by the authoritative snapshot", function()
    local Status = import("dev/observer_status.lua")
    local snapshot = {
      tick = 42, heroes = { { id = 40000, hp = 19.5, maxHp = 30 } },
      enemies = { { id = 1000001, hp = 0, maxHp = 255, kind = "Brawler" } },
      room = {
        id = 2, name = "F_Combat01", leaving = false, exitsUnlocked = true,
        exits = {
          { id = 10, readyToUse = false, inUse = false },
          { id = 20, readyToUse = true, inUse = true, destination = "F_Reprieve01" },
        },
      },
    }
    local first = Status.format(snapshot)
    assert(first:find("tick=42\n", 1, true))
    assert(first:find("encounter=unavailable\n", 1, true))
    assert(first:find("hero id=40000 hp=19.5/30\n", 1, true))
    assert(first:find("enemy id=1000001 hp=0/255 kind=Brawler\n", 1, true))
    snapshot.heroes[1].x, snapshot.heroes[1].y = 21.5, -10
    local remote = Status.format(snapshot, { connection = "joined", seat = 5, sentSeq = 7 })
    assert(remote:find("hero id=40000 hp=19.5/30 x=21.5 y=-10\n", 1, true))
    assert(first:find("door id=10 readyToUse=false inUse=false\n", 1, true))
    assert(first:find("door id=20 readyToUse=true inUse=true destination=F_Reprieve01\n", 1, true))
    eq(first:find("reward", 1, true), nil)
    snapshot.room.rewards = { { id = 3, kind = "PoseidonUpgrade", encounterId = 2, objectId = 2000032 } }
    local reward = Status.format(snapshot)
    assert(reward:find("reward id=3 kind=PoseidonUpgrade encounterId=2 objectId=2000032\n", 1, true))
    snapshot.room.exits = {}
    assert(Status.format(snapshot):find("doors=none\n", 1, true))
    snapshot.room = nil
    local loading = Status.format(snapshot)
    assert(loading:find("room=unavailable\n", 1, true))
    assert(loading:match("observerStatus=complete\n$"))
    eq(loading:find("door ", 1, true), nil)
    eq(loading:find("reward", 1, true), nil)
  end)

  test("loader reload preserves playback input frames and installs one control poll", function()
    local mod = mockLoader(root)
    mod.game.CurrentRun = { CurrentRoom = { Name = "F_Test" }, Hero = { ObjectId = 99 } }
    mod.game.GameState = { IllegalConversationModification = true }
    local gameSource, replacements = readSource(root, "hack/game.lua")
      :gsub("function Game:PushInput%(playerId, frame%).-\nend",
        "function Game:PushInput(playerId, frame)\n  captureObservedGame(self)\n  return captureInput(playerId, frame)\nend")
    eq(replacements, 1)
    mod.edits["hack/game.lua"] = gameSource
    mod:reload()
    eq(#mod.frames, 1)
    eq(#mod.imports, 0)
    local onMap = assert(mod.maps[1])
    mod:queue("player add Guest\nenter F_Test\nplay\n")
    local first = mod:poll(0)
    assert(first:find("OK play", 1, true), first)
    eq(#mod.entered, 0)
    assert(first:find("enter=ready F_Test", 1, true), first)
    mod:poll(0.03125)
    eq(#mod.inputs, 2)
    eq(mod.inputs[1].seat, 2)
    eq(mod.inputs[1].frame.t, "in")
    eq(mod.inputs[1].frame.playerId, 2)
    eq(mod.inputs[1].frame.tick, 1)
    eq(mod.inputs[1].frame.seq, 1)
    eq(mod.inputs[2].frame.moveX, 1)
    eq(mod.inputs[2].frame.moveY, 0)

    mod.edits["hack/game.lua"] = gameSource
      :gsub('"bodies hero="', '"bodies updated hero="')
      :gsub('return table.concat%(parts, " "%)', 'return table.concat(parts, " ") .. " map=" .. tostring(self.map)')
      :gsub("self.map = name", 'self.map = name .. "-updated"')
    mod.edits["dev/inputs.lua"] = readSource(root, "dev/inputs.lua")
      :gsub("return step.mx, step.my, true", "return step.mx, -step.my, true")
    mod:queue("player add Guest\n")
    mod:reload()
    mod:reload()
    eq(#mod.frames, 1)
    eq(#mod.imports, 0)
    eq(#mod.maps, 1)
    eq(mod.maps[1], onMap)
    eq(mod.polls, 2)
    eq(mod.info[#mod.info], "[Hades2Together] Lua reloaded generation=2 rebound=")

    local updated = mod:poll(0.0625)
    assert(updated:find("bodies updated hero=99", 1, true), updated)
    assert(updated:find("OK rejoined 2 Guest", 1, true), updated)
    eq(#mod.inputs, 3)
    eq(mod.inputs[3].frame.tick, 3)
    eq(mod.inputs[3].frame.seq, 3)
    eq(mod.inputs[3].frame.moveX, 0)
    eq(mod.inputs[3].frame.moveY, -1)
    eq(mod.polls, 3)
    eq(#mod.forbiddenCalls, 0)
    eq(#mod.entered, 0)
    local nextReport = mod:poll(0.09375)
    assert(nextReport:find("OK rejoined 2 Guest", 1, true), nextReport)
    onMap({ name = "NewRoom" })
    local changedMap = mod:poll(0.125)
    assert(changedMap:find("map=NewRoom-updated", 1, true), changedMap)
    -- An older plugin retained the active script and clock, but no connection snapshot.
    local retained = mod.observedGame
    assert(retained.playing and retained.playTime > 0)
    retained.playbackSeats, retained.playStarted = nil, nil
    local sent = #mod.inputs
    mod:queue("player remove Guest\nplayer add Guest\n")
    mod:reload()
    local migrated = mod:poll(0.15)
    assert(migrated:find("OK rejoined 2 Guest", 1, true), migrated)
    eq(retained.session.slots[2].connectionGeneration, 2)
    eq(#mod.inputs, sent)
    eq(retained.playing, false)
    mod:queue("play\n")
    mod:poll(0.18)
    eq(#mod.inputs, sent + 1)
    eq(mod.inputs[sent + 1].seat, 2)
    eq(#mod.warnings, 0)
  end)

  test("CLI sends validated held samples and release through the playback input contract", function()
    local mod = mockLoader(root)
    mod.game.CurrentRun = { CurrentRoom = { Name = "F_Combat01" }, Hero = { ObjectId = 99 } }
    local source = readSource(root, "hack/game.lua")
    mod.edits["hack/game.lua"] = source:gsub("function Game:PushInput%(playerId, frame%).-\nend",
      "function Game:PushInput(playerId, frame)\n  return captureInput(playerId, frame)\nend")
    mod:reload()
    mod:queue(table.concat({
      "help",
      "input 1 -0.5 1 Attack1 Rush Attack1",
      "input 1 0 0",
      "input 1 0 0 SpawnObstacle",
      "input 1 0 0 256",
      "input 1 \rinput 1 0 0 Attack1",
      "input 1 1.1 0 Attack2",
      "input 1 0",
      "input 5 0 0",
      "input 2 0 0",
    }, "\r\n"))
    local report = mod:poll(0)
    assert(report:find("V1 actions: Attack1 Attack2 Attack3 Rush Use Shout Select Cancel", 1, true), report)
    assert(report:find("ERR unknown input action SpawnObstacle", 1, true), report)
    assert(report:find("ERR unknown input action 256", 1, true), report)
    assert(report:find("ERR expected one command per line", 1, true), report)
    assert(report:find("ERR input axes must be numbers in [-1,1]", 1, true), report)
    assert(report:find("ERR input seat must be 1-4", 1, true), report)
    assert(report:find("ERR input seat 2 is disconnected", 1, true), report)
    eq(#mod.inputs, 2)
    local held, release = mod.inputs[1].frame, mod.inputs[2].frame
    eq(held.t, "in")
    eq(held.tick, 1)
    eq(held.playerId, 1)
    eq(held.seq, 1)
    eq(held.moveX, -0.5)
    eq(held.moveY, 1)
    eq(held.aimX, 0)
    eq(held.aimY, 0)
    eq(held.buttons, 9)
    eq(release.buttons, 0)
    eq(release.seq, 2)

    mod:queue("player remove 1\ninput 1 1 0\nplayer add Player\ninput 1 0 0\n")
    local rejoined = mod:poll(0.03125)
    assert(rejoined:find("OK offline 1 Player\nERR input seat 1 is disconnected\nOK rejoined 1 Player\nOK input 1", 1, true), rejoined)
    eq(#mod.inputs, 3)
    eq(mod.inputs[3].frame.seq, 3)
    eq(mod.inputs[3].frame.moveX, 0)

    mod:setInputs("1 2 0 1\n1 0 1 1\n")
    mod:queue("play\n")
    mod:poll(0.0625)
    eq(#mod.inputs, 4)
    local playback = mod.inputs[4].frame
    eq(playback.tick, 3)
    eq(playback.seq, 4)
    eq(playback.moveX, 0)
    eq(playback.moveY, 1)
    eq(playback.buttons, 0)
  end)

  test("host sampler isolates reconnects across and within a CLI pump", function()
    local mod = mockLoader(root)
    mod.game.CurrentRun = { CurrentRoom = { Name = "Room" }, Hero = { ObjectId = 91 } }
    mod.game.SessionState = { MapLoads = 7 }
    mod.game.IsInputAllowed = function() return true end
    local calls, submitted = {}, {}
    local function record(name, result)
      return function(...)
        calls[#calls + 1] = name
        return result
      end
    end
    local trace = { outcome = "zero_pads" }
    mod.rom.data = {
      h2t_sampler_install = record("install", "ready"),
      h2t_sampler_observe = function(id) eq(id, 91) return trace end,
      h2t_sampler_arm = record("arm", "attached"),
      h2t_active_bind = function(id, epoch)
        eq(id, 91) eq(epoch, 7) return record("bind", true)()
      end,
      h2t_active_connect = function(token) return record("connect" .. token, true)() end,
      h2t_active_clear = function(token) return record("clear" .. token, true)() end,
      h2t_active_disconnect = function(token) return record("disconnect" .. token, true)() end,
      h2t_active_audit = function() return { batch = 3, valid = true, complete = true, sequence = 0 } end,
      h2t_active_revoke = record("revoke", true),
      h2t_active_submit = function(...)
        submitted[#submitted + 1] = {...}
        return true
      end,
    }
    mod:reload()
    mod:queue("input 1 1 0\n")
    assert(mod:poll(0):find("ERR input unsupported waiting for stock pad recognition", 1, true))
    trace = { outcome = "complete", stock_same = true, owner_same = true,
      direct_neutral = true, handler_neutral = true, sample_neutral = true }
    mod:poll(0.02)
    mod:reload()
    mod:queue("input 1 0.8 0 Attack2\nplayer add Guest\ninput 2 1 0\ninput 1 0 0 Rush\n")
    local report = mod:poll(0.04)
    assert(report:find("OK input 1", 1, true))
    assert(report:find("seat 2 has no native player input slot", 1, true))
    assert(report:find("ERR input unsupported host sampler supports", 1, true))
    for i, value in ipairs({1, 2, 0.8, 0, 0, 0, 2}) do eq(submitted[1][i], value) end
    mod.game.IsInputAllowed = function() return false end
    mod:queue("input 1 0 0\nplayer remove 1\nplayer add Other\ninput 1 1 0\n")
    local offline = mod:poll(0.06)
    assert(offline:find("OK offline 1 Player\nOK joined 3 Other\nERR input seat 1 is disconnected", 1, true), offline)
    assert(mod:poll(0.08):find("hostInput=offline", 1, true))
    for i, value in ipairs({1, 4, 0, 0, 0, 0, 0}) do eq(submitted[2][i], value) end
    eq(#submitted, 2)
    mod.game.IsInputAllowed = function() return true end
    mod:queue("player add Player\ninput 1 1 0\n")
    assert(mod:poll(0.10):find("waiting for neutral batch", 1, true))
    eq(#submitted, 2)
    mod:queue("input 1 0.4 0 Attack1\n")
    mod:poll(0.12)
    eq(submitted[3][1], 2)
    mod:queue("player remove 1\nplayer add Player\ninput 1 -1 0\n")
    assert(mod:poll(0.14):find("waiting for neutral batch", 1, true))
    eq(#submitted, 3)
    mod:queue("input 1 -1 0\n")
    mod:poll(0.16)
    eq(submitted[4][1], 3)
    eq(submitted[4][3], -1)
    mod.game.CurrentRun.Hero = { ObjectId = 92 }
    assert(mod:poll(0.18):find("host owner changed", 1, true))
    eq(table.concat(calls, ","), "install,arm,bind,connect1,clear1,disconnect1," ..
      "connect2,clear2,disconnect2,connect3,clear3,revoke")
  end)

  test("live CLI playback refuses unsupported seats without spawning or moving actors", function()
    local mod = mockLoader(root)
    mod.game.CurrentRun = { CurrentRoom = { Name = "F_Combat01" }, Hero = { ObjectId = 99 } }
    mod.locations[99] = { X = 12, Y = 34 }
    mod:setInputs("1 1 0 1\n2 0 1 1\n")
    mod:reload()
    mod:queue("input 1 0 0 Attack1\nplay\n")
    local unsupported = mod:poll(0)
    assert(unsupported:find("hero=99:x=12:y=34", 1, true), unsupported)
    assert(unsupported:find("play=unsupported the retail Lua API cannot submit native player movement", 1, true), unsupported)
    assert(unsupported:find("ERR input unsupported the retail Lua API cannot submit native player movement", 1, true), unsupported)
    assert(unsupported:find("2:P2:unsupported", 1, true), unsupported)
    mod:reload()
    eq(mod:poll(1), unsupported)

    mod:setInputs("2 1 0 1\n")
    mod:queue("play\n")
    local extraSeat = mod:poll(2)
    assert(extraSeat:find("play=unsupported seat 2 has no native player input slot", 1, true), extraSeat)
    eq(mod:poll(3), extraSeat)
    eq(#mod.forbiddenCalls, 0)
    eq(#mod.warnings, 0)
  end)

  test("a bad edit keeps the last good control pump and a corrected edit replaces it", function()
    local mod = mockLoader(root)
    local loadMap = mod.game.LoadMap
    mod.game.LoadMap = nil
    mod:reload()
    mod:queue("player add\nenter F_Test\n")
    local waiting = mod:poll(0)
    assert(waiting:find("2:Fake1:up", 1, true), waiting)
    assert(waiting:find("enter=waiting", 1, true), waiting)

    mod.edits["dev/console.lua"] = "local broken ="
    mod:queue("player add\n")
    mod:reload()
    eq(#mod.warnings, 1)
    assert(mod.warnings[1]:find("dev/console.lua", 1, true), mod.warnings[1])
    eq(#mod.frames, 1)
    eq(#mod.imports, 0)
    local lastGood = mod:poll(0.03125)
    assert(lastGood:find("OK joined 3 Fake2", 1, true), lastGood)
    assert(lastGood:find("enter=waiting", 1, true), lastGood)

    mod.edits["dev/console.lua"] = '_G.LoadMap = function() end; error("broken module")'
    mod:reload()
    eq(#mod.warnings, 2)
    assert(mod.warnings[2]:find("broken module", 1, true), mod.warnings[2])
    local stillWaiting = mod:poll(0.0625)
    assert(stillWaiting:find("enter=waiting", 1, true), stillWaiting)

    mod.edits["dev/console.lua"] = "return {}"
    mod:reload()
    eq(#mod.warnings, 3)
    assert(mod.warnings[3]:find("dev/console.lua is missing", 1, true), mod.warnings[3])

    mod.edits["dev/console.lua"] = readSource(root, "dev/console.lua"):gsub('"Fake"', '"Dev"')
    mod.game.LoadMap = loadMap
    mod:queue("player add\n")
    mod:reload()
    eq(#mod.frames, 1)
    eq(#mod.imports, 0)
    eq(#mod.maps, 1)
    eq(mod.polls, 3)
    local corrected = mod:poll(0.09375)
    assert(corrected:find("OK joined 4 Dev3", 1, true), corrected)
    assert(corrected:find("2:Fake1:up 3:Fake2:up", 1, true), corrected)
    eq(#mod.entered, 1)
    mod:poll(0.125)
    eq(#mod.entered, 1)
    eq(#mod.warnings, 3)
  end)

  test("a control poll failure warns once and later polls recover", function()
    local mod = mockLoader(root)
    mod:reload()
    mod:queue("player add\n")
    mod.pollError = "queue unavailable"
    mod:poll(0)
    mod:poll(1)
    eq(#mod.warnings, 1)
    assert(mod.warnings[1]:find("control sync failed: queue unavailable", 1, true), mod.warnings[1])
    mod.pollError = nil
    local recovered = mod:poll(2)
    assert(recovered:find("OK joined 2 Fake1", 1, true), recovered)
    eq(#mod.warnings, 1)
  end)

  test("enter schedules a yielding load once and waits for a real hero", function()
    local mod = mockLoader(root)
    mod.game.LoadMap = function(args)
      mod.entered[#mod.entered + 1] = args.Name
      coroutine.yield()
      mod.game.GameState = { IllegalConversationModification = true }
      mod.game.CurrentRun = { CurrentRoom = { Name = "F_Test" }, Hero = { ObjectId = 99 } }
      mod.locations[99] = { X = 12, Y = 34 }
    end
    mod:reload()
    mod:queue("enter F_Test\n")
    local loading = mod:poll(0)
    assert(loading:find("enter=loading F_Test", 1, true), loading)
    mod:reload()
    mod:queue("enter F_Test\n")
    local stillLoading = mod:poll(1)
    assert(stillLoading:find("enter=loading F_Test", 1, true), stillLoading)
    eq(#mod.threads, 1)
    assert(coroutine.resume(mod.threads[1]))
    local ready = mod:poll(2)
    assert(ready:find("hero=99:x=12:y=34 enter=ready F_Test", 1, true), ready)
    eq(#mod.entered, 1)
  end)

  test("enter refuses unsafe runs and reports a recoverable load error once", function()
    local mod = mockLoader(root)
    mod:reload()
    mod:queue("enter F_Opening01\n")
    local unsafe = mod:poll(0)
    assert(unsafe:find("failed unsupported map F_Opening01", 1, true), unsafe)
    mod:removeMapAsset("F_Test")
    mod:queue("enter\n")
    local unavailable = mod:poll(0.5)
    assert(unavailable:find("failed F_Test is unavailable", 1, true), unavailable)
    mod.allowSave = true
    mod:queue("enter F_Combat01\n")
    local saves = mod:poll(1)
    assert(saves:find("restart with /AllowSaveLoad=false", 1, true), saves)
    mod.allowSave = false
    mod.game.GameState = {}
    mod:queue("enter F_Combat01\n")
    local active = mod:poll(2)
    assert(active:find("failed a run is already active", 1, true), active)
    eq(#mod.threads, 0)
    mod.game.GameState = nil
    local calls = 0
    mod.game.LoadMap = function()
      calls = calls + 1
      if calls == 1 then
        coroutine.yield()
        error("map asset missing", 0)
      end
      coroutine.yield()
    end
    mod:queue("enter F_Combat01\n")
    mod:poll(3)
    assert(coroutine.resume(mod.threads[1]))
    local failed = mod:poll(4)
    assert(failed:find("enter=failed map asset missing", 1, true), failed)
    eq(mod:poll(5), failed)
    eq(calls, 1)
    mod:queue("enter F_Combat01\n")
    mod:poll(6)
    local timeout = mod:poll(27)
    assert(timeout:find("did not finish loading", 1, true), timeout)
    mod:queue("enter F_Combat01\n")
    eq(mod:poll(28), timeout)
    eq(calls, 2)
  end)
end
