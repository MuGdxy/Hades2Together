-- test/... is the test package (tools/testpkg, D029), staged next to src/.
local function readSource(root, name)
  local test = name:match("^test/(.*)$")
  local file = assert(io.open(test and (root .. "/tools/testpkg/" .. test) or (root .. "/src/" .. name), "rb"))
  local source = assert(file:read("*a"))
  file:close()
  return source
end

-- The loader's rom.memory over a pinned Hades2.exe image (src/hack/shot_guard.lua):
-- the screenshot guard arms; mock.memoryPatches counts the byte patches.
local function pinnedMemory(root, mock)
  local ShotGuard = assert(loadfile(root .. "/src/hack/shot_guard.lua", "t", setmetatable({}, { __index = _G })))()
  local image = {}
  for i, byte in ipairs(ShotGuard.PROLOGUE) do image[ShotGuard.TARGET + i - 1] = byte end
  for _, call in ipairs(ShotGuard.CALLERS) do
    local rel = ShotGuard.TARGET - (call + 5) + 0x100000000
    image[call] = 0xe8
    for i = 1, 4 do image[call + i] = rel % 256; rel = math.floor(rel / 256) end
  end
  mock.image, mock.memoryPatches = image, 0
  local Pointer = {}
  Pointer.__index = Pointer
  local function at(address) return setmetatable({ address = address }, Pointer) end
  function Pointer:add(offset) return at(self.address + offset) end
  function Pointer:is_null() return false end
  function Pointer:get_byte() return image[self.address] or 0 end
  function Pointer:patch_byte(value)
    local address, original = self.address, image[self.address]
    mock.memoryPatches = mock.memoryPatches + 1
    return { apply = function() image[address] = value end, restore = function() image[address] = original end }
  end
  return { get_module_base_address = function() return at(0) end }
end

local function mockLoader(root)
  local mock = { edits = {}, frames = {}, imports = {}, maps = {}, warnings = {},
    info = {}, polls = 0, clock = 0, entered = {}, inputs = {}, forbiddenCalls = {},
    locations = {}, threads = {}, allowSave = false }
  -- A staged test plugin (tools/dual/plugin.ps1): the test package is installed.
  mock.edits["config.lua"] = readSource(root, "config.lua"):gsub("playerPort = 27780", "playerPort = false")
    :gsub("enabled = true,", "enabled = true, testPackage = true,")
    -- The authority (a dedicated server, D049); seat 1 is the first player to join.
    :gsub('role = "play"', 'role = "serve"')
  local controlPath = "mock-home\\Hades2Together\\"
  local commandsPath = controlPath .. "commands.txt"
  local statusPath = controlPath .. "status.txt"
  local files = {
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
  local private = setmetatable({ public = public }, { __index = public })
  public.rom = {
    game = game,
    paths = { Content = function() return "mock-content" end },
    gui = {
      add_always_draw_imgui = function(fn) mock.frames[#mock.frames + 1] = fn end,
      add_imgui = function(fn) mock.drawMenu = fn end,
      is_open = function() return mock.menuOpen end,
    },
    on_import = { pre = function(fn) mock.imports[#mock.imports + 1] = fn end,
      post = function(fn) mock.postImports = (mock.postImports or 0) + 1 end },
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
    -- Like Hell2Modding: rom.log.* finds the calling plugin through the calling
    -- function's _ENV (sol::this_environment). A Lua closure that names no
    -- global has no _ENV upvalue, and the live loader then raises "Optional has
    -- no value" (purge-1 regression: the guest's puppet report closure).
    log = {
      info = function(line) mock.requireEnv(); mock.info[#mock.info + 1] = line end,
      warning = function(line) mock.requireEnv(); mock.warnings[#mock.warnings + 1] = line end,
      error = error,
    },
  }
  function mock.requireEnv()
    local caller = debug.getinfo(3, "f")
    local fn = caller and caller.func
    for index = 1, math.huge do
      local name = fn and debug.getupvalue(fn, index)
      if not name then break end
      if name == "_ENV" then return end
    end
    mock.envlessLogs = (mock.envlessLogs or 0) + 1
    error("Optional has no value", 2)
  end
  public.rom.memory = pinnedMemory(root, mock)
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
    time = function() return mock.now or 1000 end,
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
  mock.private = private -- the plugin environment (H2TReload)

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

  -- The first player (seat 1, "Player") joins with the first queued
  -- commands, as a play process would; the authority itself sits nobody.
  function mock:queue(text)
    if not self.seated and not self.noSeat then
      self.seated = true
      text = "player add Player\n" .. text
    end
    files[commandsPath] = text
  end

  function mock:status()
    return files[statusPath]
  end

  -- A file of the mock file system (e.g. the plugin's sync.hold, tests of src/main.lua).
  function mock:setFile(path, text)
    files[path] = text
  end

  function mock:removeMapAsset(mapName)
    files["mock-content/Maps/" .. mapName .. ".map_text"] = nil
  end

  return mock
end

return function(root, test, eq, viewport)
  local hasSocket, socket = pcall(require, "socket")
  if hasSocket then
    test("play input uses the current TCP seat, snap2 carries seat names, reload rebinds the live objects", function()
      local host, guest = mockLoader(root), mockLoader(root)
      host.edits["config.lua"] = 'return {role="serve", playerPort=0}'
      host.edits["hack/input_route.lua"] = readSource(root, "hack/input_route.lua")
        :gsub("function Game:PushInput%(playerId, frame%).-\nend",
          "function Game:PushInput(playerId, frame) captureObservedGame(self); return captureInput(playerId, frame) end")
      host.game.CurrentRun = { Hero = { ObjectId = 40000, Health = 17, MaxHealth = 30 },
        CurrentRoom = { Name = "F_Combat01" } }
      host.game.GetName = function() return "_PlayerUnit" end
      host.game.IsAlive = function() return true end
      host.game.SessionState = { MapLoads = 1 }
      -- The authority has a world before it seats anyone (D087 Game:JoinFacts).
      host.game.GameState = {}
      local actor = { ObjectId = 82, Health = 24, MaxHealth = 30 }
      host.rom.data = { h2t_guest_capacity = true, h2t_guest_actor = function() return { id = 82, load = 1, actor = actor } end }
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
            slot = game.session.slots[seat], session = game.session, publication = 1 }
        end
        host.locations[82] = { X = frame.moveX, Y = frame.moveY }
        return capture(seat, frame)
      end
      local listener
      host.observerSocket = setmetatable({ tcp = function()
        listener = assert(socket.tcp())
        return listener
      end }, { __index = socket })
      host.game.SessionMapState = { DeferredObstacleInitializationFinished = true }
      host:reload()
      host.maps[1]({ name = "F_Combat01" })
      local port = assert(table.concat(host.info, "\n"):match("player listener 127%.0%.0%.1:(%d+)"))
      -- A serve instance starts empty. Its first real connection takes seat 1.
      -- Every player connection is a view = 2 connection.
      local primaryName = "渡鸦 甲"
      local View = import("client/view.lua")
      local primaryView = View.new()
      local primary = assert(import("client/connection.lua").connect(socket, port, primaryName, nil, nil, primaryView))
      -- Poll both ends until the welcome arrived (a loopback delivery is not
      -- guaranteed within one poll; the deadline only guards a dead socket).
      local welcomeBy = socket.gettime() + 30
      repeat
        host:poll(0)
        assert(primary:poll())
        if primary.playerId then break end
        socket.sleep(0.005)
      until socket.gettime() > welcomeBy
      eq(primary.playerId, 1)
      guest.edits["config.lua"] = 'return {role="play",playerName="Remote",playerPort=' .. port .. '}'
      local raw
      guest.observerSocket = setmetatable({ tcp = function()
        raw = assert(socket.tcp())
        return raw
      end }, { __index = socket })
      guest.game.CurrentRun = { Hero = { ObjectId = 777 }, CurrentRoom = { Name = "F_Combat01" } }
      local objects = { [777] = { X = 80, Y = 100 } }
      viewport(guest.game, objects)
      -- The view aligns the local hero to its authority position (View.align);
      -- every other move must be of an object the view spawned.
      local viewTeleport = guest.game.Teleport
      guest.game.Teleport = function(args)
        if args.Id ~= 777 then return viewTeleport(args) end
        objects[777].X, objects[777].Y, objects[777].aligned = args.OffsetX, args.OffsetY, true
      end
      guest.game.IsControlDown = function(args) return args.Name == "Right" or args.Name == "Attack2" end
      guest:reload()
      local function untilSeen(predicate)
        -- The predicate is the completion signal; 30 s only guards a dead
        -- connection (a loaded machine stalls seconds, D079 for tests).
        local deadline = socket.gettime() + 30
        repeat
          local now = socket.gettime()
          guest:poll(now)
          host:poll(now)
          assert(primary:poll())
          if predicate() then return end
          socket.sleep(0.005)
        until socket.gettime() > deadline
        error("network timeout: " .. table.concat(host.warnings, "/") .. " | guest: "
          .. table.concat(guest.warnings, "/") .. " | " .. table.concat(guest.info, "/"))
      end
      local function joined(log)
        local seat
        for _, line in ipairs(log) do seat = line:match("joined name=Remote seat=(%d+)") or seat end
        return tonumber(seat)
      end
      untilSeen(function() return #host.inputs > 0 and host.inputs[1].frame.moveX == 1 end)
      local seat = joined(guest.info)
      eq(seat, 2)
      eq(host.inputs[1].seat, seat)
      eq(host.inputs[1].frame.buttons, 2)
      -- snap2 names: the display name of each seat whose hero is in the room.
      untilSeen(function()
        local newest = primaryView.snaps[#primaryView.snaps]
        return newest and newest.names and newest.names[2] == "Remote"
      end)
      local names = View.names(primaryView.snaps[#primaryView.snaps])
      eq(names[1], primaryName)
      eq(names[2], "Remote")
      -- Cold start, first frames of the guest pipeline (client/guest.lua): the
      -- peer's hero becomes a puppet, its log calls reach the loader with an
      -- _ENV, and no frame of the view fails (purge-1 regression).
      local function puppetDrawn()
        for _, obj in pairs(objects) do
          if obj.spawned and obj.GrannyModel == "Melinoe_Mesh" then return true end
        end
      end
      -- The puppet and the local hero's alignment come from guest frames of
      -- their own: wait for both (under load the alignment can be a frame later).
      untilSeen(function() return puppetDrawn() and objects[777].aligned end)
      eq(objects[777].aligned, true)
      eq(guest.envlessLogs, nil, "every guest log call has an _ENV")
      for _, line in ipairs(guest.warnings) do
        assert(not line:find("guest view", 1, true), "guest view frame failed: " .. line)
      end
      guest.game.IsControlDown = function() return false end
      untilSeen(function() return host.inputs[#host.inputs].frame.moveX == 0 end)
      eq(host.inputs[#host.inputs].frame.buttons, 0)
      local lastSeq = host.inputs[#host.inputs].frame.seq
      local slot = host.observedGame.session.slots[seat]
      local function online() return slot.presence.state ~= "offline" end -- D080 presence
      raw:close()
      untilSeen(function() return not online() end)
      untilSeen(function() return online() and slot.connectionGeneration == 2 and host.inputs[#host.inputs].seat == seat end)
      local previous = #host.inputs
      guest.game.IsControlDown = function(args) return args.Name == "Left" end
      untilSeen(function() return #host.inputs > previous and host.inputs[#host.inputs].frame.moveX == -1 end)
      eq(host.inputs[#host.inputs].seat, seat)
      assert(host.inputs[#host.inputs].frame.seq > lastSeq)
      assert(host.observedGame.session.slots[seat] == slot)
      -- An old socket may already have bytes pending when the CLI replaces its generation.
      host:queue("player remove Remote\nplayer add Remote\n")
      untilSeen(function() return online() and slot.connectionGeneration == 3 end)
      -- The console holds the seat now; once it lets go the client takes it back.
      host:queue("player remove Remote\n")
      untilSeen(function() return online() and slot.connectionGeneration == 4 end)
      -- The authority's only menu is the exit vote prompt (D039): nothing without a vote.
      if host.drawMenu then
        host.public.ImGui = { Begin = function() error("host drew a window without a vote") end }
        host.drawMenu()
      end
      -- The guest's only menu is the exit vote prompt too.
      guest.public.ImGui = { Begin = function() error("guest drew a window without a vote") end }
      guest.drawMenu()
      -- An open overlay sends neutral input.
      guest.menuOpen = true
      untilSeen(function() return host.inputs[#host.inputs].frame.moveX == 0 end)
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
      -- The guest frame pipeline (client/guest.lua) is reloadable too: the edited
      -- copy runs from the next frame, once per load it migrates the live states.
      guest.edits["client/guest.lua"] = patch(readSource(root, "client/guest.lua"), "Guest",
        "local markedFrame = Guest.frame\nfunction Guest.frame(state, ctx) if state.marked ~= ctx.generation then state.marked = ctx.generation; ctx.log.info('mark guest-v2 generation=' .. ctx.generation .. ' migrated=' .. tostring(state.generation ~= ctx.generation)) end return markedFrame(state, ctx) end")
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
      local function count(lines, text)
        local n = 0
        for _, line in ipairs(lines) do if line == text then n = n + 1 end end
        return n
      end
      eq(count(host.info, "mark server-v2"), 1)
      eq(count(guest.info, "mark play-v2"), 1)
      -- Both reloads ran before the next frame: one frame of the edited copy, migrated once.
      eq(count(guest.info, "mark guest-v2 generation=2 migrated=true"), 1)
      primary:close()
      raw:close()
      listener:close()
    end)
  end
  test("a loader rerun during a plugin sync (sync.hold) is deferred; the first load and a stale hold are not", function()
    local mod = mockLoader(root)
    mod.public._PLUGIN = { plugins_mod_folder_path = "mock-plugin" }
    mod.now = 5000
    mod:setFile("mock-plugin/sync.hold", "5000")
    mod:reload()                        -- the first load of the process never waits
    eq(#mod.frames, 1)
    local generation = mod.private.H2TReload.generation
    mod:reload()                        -- a rerun while the files are being replaced
    eq(#mod.frames, 0)
    eq(mod.info[#mod.info], "[Hades2Together] Lua reload deferred: plugin sync in progress")
    eq(mod.private.H2TReload.generation, generation)
    mod.now = 5000 + 300                -- a sync that died five minutes ago does not block
    mod:reload()
    eq(#mod.frames, 1)
    eq(mod.private.H2TReload.generation, generation + 1)
    mod:setFile("mock-plugin/sync.hold", nil)   -- the sync finished: the rerun loads
    mod.now = 5000
    mod:reload()
    eq(#mod.frames, 1)
    eq(mod.private.H2TReload.generation, generation + 2)
  end)
  test("loader reload keeps the live instance and one control poll; edited modules take effect", function()
    local mod = mockLoader(root)
    mod.game.CurrentRun = { CurrentRoom = { Name = "F_Test" }, Hero = { ObjectId = 99 } }
    mod.game.GameState = { IllegalConversationModification = true }
    local inputSource, replacements = readSource(root, "hack/input_route.lua")
      :gsub("function Game:PushInput%(playerId, frame%).-\nend",
        "function Game:PushInput(playerId, frame)\n  captureObservedGame(self)\n  return captureInput(playerId, frame)\nend")
    eq(replacements, 1)
    mod.edits["hack/input_route.lua"] = inputSource
    mod:reload()
    eq(#mod.frames, 1)
    eq(#mod.imports, 0)
    local onMap = assert(mod.maps[1])
    mod:queue("player add Guest\nenter F_Test\ninput 2 1 0\n")
    local first = mod:poll(0)
    assert(first:find("OK input 2", 1, true), first)
    eq(#mod.entered, 0)
    assert(first:find("enter=ready F_Test", 1, true), first)
    eq(#mod.inputs, 1)
    eq(mod.inputs[1].seat, 2)
    eq(mod.inputs[1].frame.t, "in")
    eq(mod.inputs[1].frame.playerId, 2)
    eq(mod.inputs[1].frame.tick, 1)
    eq(mod.inputs[1].frame.seq, 1)
    eq(mod.inputs[1].frame.moveX, 1)

    -- Edits of two parts of the Game class: the status lines and the map load.
    mod.edits["dev/status.lua"] = readSource(root, "dev/status.lua")
      :gsub('{ "bodies" }', '{ "bodies updated" }')
      :gsub('return table.concat%(parts, " "%)', 'return table.concat(parts, " ") .. " map=" .. tostring(self.map)')
    mod.edits["hack/game.lua"] = readSource(root, "hack/game.lua"):gsub("self.map = name", 'self.map = name .. "-updated"')
    mod:queue("player add Guest\ninput 2 0 -1\n")
    mod:reload()
    mod:reload()
    eq(#mod.frames, 1)
    eq(#mod.imports, 0)
    eq(#mod.maps, 1)
    eq(mod.maps[1], onMap)
    eq(mod.polls, 1)
    eq(mod.info[#mod.info], "[Hades2Together] Lua reloaded generation=2 rebound=")

    local updated = mod:poll(0.0625)
    assert(updated:find("bodies updated", 1, true) and updated:find("id=99", 1, true), updated)
    assert(updated:find("OK rejoined 2 Guest", 1, true), updated)
    eq(mod.observedGame, mod.observedGame)
    eq(#mod.inputs, 2)
    eq(mod.inputs[2].frame.seq, 2)
    eq(mod.inputs[2].frame.moveY, -1)
    eq(mod.polls, 2)
    eq(#mod.forbiddenCalls, 0)
    eq(#mod.entered, 0)
    onMap({ name = "NewRoom" })
    local changedMap = mod:poll(0.125)
    assert(changedMap:find("map=NewRoom-updated", 1, true), changedMap)
    eq(#mod.warnings, 0)
  end)

  test("CLI sends validated held samples and release through the input contract", function()
    local mod = mockLoader(root)
    mod.game.CurrentRun = { CurrentRoom = { Name = "F_Combat01" }, Hero = { ObjectId = 99 } }
    local source = readSource(root, "hack/input_route.lua")
    mod.edits["hack/input_route.lua"] = source:gsub("function Game:PushInput%(playerId, frame%).-\nend",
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
    mod:queue("") -- seat 1 joins first (the stock seat)
    mod:poll(0)
    mod:queue("input 1 1 0\n")
    assert(mod:poll(0):find("ERR input unsupported waiting for stock pad recognition", 1, true))
    trace = { outcome = "complete", stock_same = true, owner_same = true,
      direct_neutral = true, handler_neutral = true, sample_neutral = true }
    mod:poll(0.02)
    mod:reload()
    mod:queue("input 1 0.8 0 Attack2\nplayer add Guest\ninput 2 1 0\ninput 1 0 0 Select\n")
    local report = mod:poll(0.04)
    assert(report:find("OK input 1", 1, true))
    assert(report:find("seat 2 has no native player input slot", 1, true))
    assert(report:find("ERR input unsupported pad sampler supports", 1, true))
    for i, value in ipairs({1, 2, 0.8, 0, 0, 0, 2}) do eq(submitted[1][i], value) end
    mod.game.IsInputAllowed = function() return false end
    mod:queue("input 1 0 0\nplayer remove 1\nplayer add Other\ninput 1 1 0\n")
    local offline = mod:poll(0.06)
    assert(offline:find("OK offline 1 Player\nOK joined 3 Other\nERR input seat 1 is disconnected", 1, true), offline)
    assert(mod:poll(0.08):find("1:Player:offline", 1, true))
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
    local changed = mod:poll(0.18)
    assert(changed:find("1:Player:pad_owner_changed", 1, true), changed)
    eq(table.concat(calls, ","), "install,arm,bind,connect1,clear1,disconnect1," ..
      "connect2,clear2,disconnect2,connect3,clear3,revoke")
  end)

  test("live CLI input refuses unsupported seats without spawning or moving actors", function()
    local mod = mockLoader(root)
    mod.game.CurrentRun = { CurrentRoom = { Name = "F_Combat01" }, Hero = { ObjectId = 99 } }
    mod.locations[99] = { X = 12, Y = 34 }
    mod:reload()
    mod:queue("input 1 0 0 Attack1\nplayer add P2\ninput 2 0 1\n")
    local unsupported = mod:poll(0)
    assert(unsupported:find("1:Player:waiting_for_room id=99:x=12:y=34", 1, true), unsupported)
    assert(unsupported:find("ERR input unsupported the retail Lua API cannot submit native player movement", 1, true), unsupported)
    assert(unsupported:find("ERR input unsupported seat 2 has no native player input slot", 1, true), unsupported)
    assert(unsupported:find("2:P2:unsupported", 1, true), unsupported)
    mod:reload()
    eq(mod:poll(1), unsupported)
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

  test("a hot reload across a changed resident state schema is refused; the running copy keeps working", function()
    local mod = mockLoader(root)
    mod:reload()
    mod:queue("player add\n")
    local first = mod:poll(0)
    assert(first:find("2:Fake1:up", 1, true), first)
    local schema = mod.private.H2TReload.schema
    assert(type(schema) == "string" and #schema == 8, tostring(schema))
    eq(mod.private.H2TReload.refused, 0)
    -- Same schema: an ordinary reload.
    mod.edits["dev/console.lua"] = readSource(root, "dev/console.lua"):gsub('"Fake"', '"Same"')
    mod:reload()
    eq(mod.info[#mod.info], "[Hades2Together] Lua reloaded generation=1 rebound=")
    mod:queue("player add\n")
    assert(mod:poll(0.03125):find("OK joined 3 Same2", 1, true))
    -- A module bumps its STATE_SCHEMA (its live objects are no longer readable by
    -- the other copy): refused, counted, the running copy stays and keeps polling.
    local session = readSource(root, "protocol/session.lua")
    mod.edits["protocol/session.lua"] = session:gsub("Session.STATE_SCHEMA = (%d+)", function(v) return "Session.STATE_SCHEMA = " .. (v + 1) end)
    mod.edits["dev/console.lua"] = readSource(root, "dev/console.lua"):gsub('"Fake"', '"New"')
    mod:reload()
    eq(#mod.warnings, 1)
    assert(mod.warnings[1]:find("Lua reload refused: resident state schema changed", 1, true), mod.warnings[1])
    assert(mod.warnings[1]:find("protocol/session.lua=", 1, true), mod.warnings[1])
    eq(mod.private.H2TReload.refused, 1)
    eq(mod.private.H2TReload.schema, schema, "the running schema")
    assert(mod.private.H2TReload.refusedSchema ~= schema)
    eq(#mod.frames, 1, "the frame callback is registered again")
    mod:queue("player add\n")
    local kept = mod:poll(0.0625)
    assert(kept:find("OK joined 4 Same3", 1, true), kept) -- the running console, not the refused one
    -- Back to the running schema: reloads again.
    mod.edits["protocol/session.lua"] = nil
    mod:reload()
    eq(mod.info[#mod.info], "[Hades2Together] Lua reloaded generation=2 rebound=")
    eq(mod.private.H2TReload.refused, 1)
    eq(#mod.warnings, 1)
  end)

  test("the screenshot guard is armed once per process before the first load and survives hot reloads (D040, shotiso)", function()
    local mod = mockLoader(root)
    mod:reload()
    eq(mod.private.H2TReload.shotGuard, "armed:patched")
    eq(mod.memoryPatches, 1)
    eq(mod.image[0x64860], 0xc3, "App::RequestScreenshot returns at once")
    eq(mod.info[1], "[Hades2Together] screenshot guard armed:patched", "logged first, before the game scripts")
    eq(#mod.warnings, 0)
    for round = 1, 2 do
      mod:reload()
      eq(mod.info[#mod.info], ("[Hades2Together] Lua reloaded generation=%d rebound="):format(round))
      eq(mod.memoryPatches, 1, "no second patch")
      eq(mod.private.H2TReload.shotGuard, "armed:patched", "still published")
    end
    collectgarbage("collect")
    eq(mod.image[0x64860], 0xc3, "the coordinator keeps the patch")
    -- Another game build: not armed, one warning, nothing patched.
    local other = mockLoader(root)
    other.image[0x64861] = 0x90
    other:reload()
    eq(other.memoryPatches, 0)
    eq(other.private.H2TReload.shotGuard, "off:unpinned_build:_prologue+1=0x90")
    eq(other.warnings[1], "[Hades2Together] screenshot guard off:unpinned_build:_prologue+1=0x90")
  end)

  test("the resident state schema digest lists every declaration, sorted", function()
    local mod = mockLoader(root)
    mod:reload()
    local Reload = mod.private.reloadRuntime
    local text = Reload.stateSchema({ ["b.lua"] = { STATE_SCHEMA = 2 }, ["a.lua"] = { STATE_SCHEMA = 1 }, ["c.lua"] = {} })
    eq(text, "a.lua=1,b.lua=2")
    local _, id1 = Reload.stateSchema({ ["a.lua"] = { STATE_SCHEMA = 1 } })
    local _, id2 = Reload.stateSchema({ ["a.lua"] = { STATE_SCHEMA = 2 } })
    assert(id1 ~= id2 and #id1 == 8)
    eq(select(1, Reload.stateSchema({})), "", "no declarations: the empty schema (builds before the mechanism)")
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
    assert(ready:find("id=99:x=12:y=34", 1, true) and ready:find("enter=ready F_Test", 1, true), ready)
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
