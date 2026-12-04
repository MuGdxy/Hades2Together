-- Offline unit tests for D111/M5.2 headless authority Lua support:
--   1. Default mode (headlessAudioStub = false, DisableAudio = false):
--      zero hooks installed on PlaySpeech, 100% zero side effects
--   2. Silent PlaySpeech semantic stub (config.headlessAudioStub = true AND
--      auto-detected GetConfigOptionValue("DisableAudio") == true):
--      reproduces retail AudioLogic.lua:840-905 (SpeechRecord, OnLinePlayedSomething,
--      PlayedThreadedFunctionName, PostLineEvents, PostLineFunctionName) with zero
--      hang on waitUntil(line.Cue), plus WorldView ev2 capture coexistence & StopSpeech
--   3. Step-based FlushHeadlessAudio fallback when retail thread/wait is absent
--   4. src/reload.lua App::Update pump switch (rom.data.h2t_headless_on_update),
--      hot reload persistence & toggle back to add_always_draw_imgui, and error fallback
--
--   luatex --luaonly tests/headless_authority.lua

local passed, failed = 0, 0

local function eq(actual, expected, label)
  if actual ~= expected then
    error((label or "assert") .. ": expected " .. tostring(expected) .. ", got " .. tostring(actual), 2)
  end
end

local function assertTrue(cond, label)
  if not cond then error(label or "assertion failed", 2) end
end

local function test(name, fn)
  local ok, err = xpcall(fn, debug.traceback)
  if ok then
    passed = passed + 1
    print("ok   " .. name)
  else
    failed = failed + 1
    print("FAIL " .. name .. "\n" .. tostring(err))
  end
end

-- Minimal coroutine scheduler matching retail Main.lua wait / waitUntil / notifyExistingWaiters.
local function makeScheduler()
  local sched = {
    waitingEvent = {}, -- eventName -> { co, ... }
    timed = {},        -- { { co = co, wakeAt = t }, ... }
    now = 0,
    notifiedEvents = {},
  }
  function sched.thread(fn, ...)
    local co = coroutine.create(fn)
    local ok, err = coroutine.resume(co, ...)
    if not ok then error(err, 0) end
    return co
  end
  function sched.wait(dt)
    local co = assert(coroutine.running(), "wait outside coroutine")
    sched.timed[#sched.timed + 1] = { co = co, wakeAt = sched.now + (tonumber(dt) or 0) }
    coroutine.yield()
  end
  function sched.waitUntil(eventName)
    local co = assert(coroutine.running(), "waitUntil outside coroutine")
    local list = sched.waitingEvent[eventName]
    if not list then list = {}; sched.waitingEvent[eventName] = list end
    list[#list + 1] = co
    coroutine.yield()
  end
  function sched.notifyExistingWaiters(eventName)
    sched.notifiedEvents[#sched.notifiedEvents + 1] = eventName
    local list = sched.waitingEvent[eventName]
    if not list then return end
    sched.waitingEvent[eventName] = nil
    for _, co in ipairs(list) do
      if coroutine.status(co) == "suspended" then
        local ok, err = coroutine.resume(co)
        if not ok then error(err, 0) end
      end
    end
  end
  function sched.tick(dt)
    sched.now = sched.now + dt
    local due, keep = {}, {}
    for _, item in ipairs(sched.timed) do
      if item.wakeAt <= sched.now then
        due[#due + 1] = item.co
      else
        keep[#keep + 1] = item
      end
    end
    sched.timed = keep
    for _, co in ipairs(due) do
      if coroutine.status(co) == "suspended" then
        local ok, err = coroutine.resume(co)
        if not ok then error(err, 0) end
      end
    end
  end
  return sched
end

local function makeAuthorityEnv(cfg, g)
  local env = setmetatable({
    _PLUGIN = { plugins_mod_folder_path = "src" },
    config = cfg,
    rom = {
      game = g,
      log = { info = function() end, warning = function() end, error = error },
    },
  }, { __index = _G })
  env._G = env
  local modules = {}
  function env.import(path)
    if not modules[path] then
      modules[path] = assert(loadfile("src/" .. path, "t", env))()
    end
    return modules[path]
  end
  return env
end

-- Exact retail AudioLogic.lua:832-905 contract excerpt.
local function runRetailPlayVoiceLineBody(g, line, source, parentLine, args)
  parentLine = parentLine or {}
  args = args or {}
  local playedSpeechId = g.PlaySpeech({
    Name = line.Cue,
    Queue = args.Queue,
    SubtitleColor = source.SubtitleColor,
    UseSubtitles = true,
    Actor = args.Actor,
  })
  local playedSomething = nil
  if playedSpeechId > 0 then
    playedSomething = line.Cue
    g.CurrentRun.CurrentRoom.SpeechRecord[line.Cue] = (g.CurrentRun.CurrentRoom.SpeechRecord[line.Cue] or 0) + 1
    g.GameState.SpeechRecord[line.Cue] = (g.GameState.SpeechRecord[line.Cue] or 0) + 1
    g.CurrentRun.SpeechRecord[line.Cue] = (g.CurrentRun.SpeechRecord[line.Cue] or 0) + 1
    g.OnLinePlayedSomething(line, source, args)
    if line.PlayedThreadedFunctionName ~= nil then
      g.thread(g.CallFunctionName, line.PlayedThreadedFunctionName, source, line.PlayedThreadedFunctionArgs)
    end
    g.SessionMapState.PlayingCues[line.Cue] = true
    g.waitUntil(line.Cue)
    g.SessionMapState.PlayingCues[line.Cue] = nil
    if line.PostLineEvents ~= nil then
      g.RunEventsGeneric(line.PostLineEvents, source)
    end
    if line.PostLineWait then
      g.wait(line.PostLineWait)
    end
    if line.PostLineFunctionName ~= nil then
      g.CallFunctionName(line.PostLineFunctionName, source, line.PostLineFunctionArgs, args)
    end
    source.PlayingVoiceLine = nil
  else
    source.PlayingVoiceLine = nil
  end
  return playedSpeechId, playedSomething
end

-- ---------------------------------------------------------------- 1. Default off
test("default headlessAudioStub=false has zero hooks and zero behavior change", function()
  local g = {
    PlaySpeech = function() return 0 end,
    StopSpeech = function() end,
    GetConfigOptionValue = function(a)
      if a.Name == "DisableAudio" then return false end
      return nil
    end,
  }
  local cfg = { role = "serve", authorityPresentation = false, headlessAudioStub = false }
  local env = makeAuthorityEnv(cfg, g)
  local Session = env.import("protocol/session.lua")
  local Game = env.import("hack/game.lua")
  local Hooks = env.import("hack/hooks.lua")

  local game = Game.new(Session.new("serve", 2))
  game:InstallHooks()

  eq(game:HeadlessAudioEnabled(), false, "disabled by default")
  eq(Hooks.has(game:Hooks(), "PlaySpeech", "headlessAudio"), false, "PlaySpeech not hooked when off")
  eq(Hooks.has(game:Hooks(), "StopSpeech", "headlessAudio"), false, "StopSpeech not hooked when off")
  eq(g.PlaySpeech({ Name = "/VO/Hecate_0001" }), 0, "retail 0 passed through untouched")
end)

-- ---------------------------------------------------------------- 2. Silent PlaySpeech semantic parity
test("headlessAudioStub preserves AudioLogic SpeechRecord, PostLineEvents, PostLineFunctionName without hanging", function()
  local sched = makeScheduler()
  local events = {}
  local disableAudio = false
  local retailPlayCalls = 0
  local g = {
    GameState = { SpeechRecord = {} },
    CurrentRun = { SpeechRecord = {}, CurrentRoom = { SpeechRecord = {} } },
    SessionMapState = { PlayingCues = {} },
    MapState = { OfferedExitDoors = {}, ActiveObstacles = {} },
    LootObjects = {},
    ActiveEnemies = {},
    thread = sched.thread,
    wait = sched.wait,
    waitUntil = sched.waitUntil,
    notifyExistingWaiters = sched.notifyExistingWaiters,
    GetConfigOptionValue = function(a)
      if a.Name == "DisableAudio" then return disableAudio end
      return nil
    end,
    PlaySpeech = function(a)
      retailPlayCalls = retailPlayCalls + 1
      return 0 -- Engine returns 0 when /DisableAudio=true (AudioManager::mState == 0)
    end,
    StopSpeech = function() end,
    OnLinePlayedSomething = function(line) events[#events + 1] = "played:" .. line.Cue end,
    RunEventsGeneric = function(ev) events[#events + 1] = "postEvents:" .. ev[1] end,
    CallFunctionName = function(fnName) events[#events + 1] = "call:" .. fnName end,
    GetLocation = function() return { X = 100, Y = 200 } end,
    IdExists = function() return false end,
    GetName = function() return nil end,
    OnProjectileCreation = function() end,
    OnProjectileDeath = function() end,
  }
  local cfg = { role = "serve", authorityPresentation = false, headlessAudioStub = true }
  local env = makeAuthorityEnv(cfg, g)
  local Session = env.import("protocol/session.lua")
  local Game = env.import("hack/game.lua")
  local Hooks = env.import("hack/hooks.lua")
  local WorldView = env.import("hack/world_view.lua")

  local game = Game.new(Session.new("serve", 2))
  game:InstallHooks()
  -- Also mount WorldView so we prove worldView (50) captures ev2 BEFORE headlessAudio (56)!
  WorldView.snapshot(game, g, {
    room = { id = 1, name = "F_Combat01", exitsUnlocked = false },
    heroes = {},
    enemies = {},
  }, 1, 1, { 0, 0 })

  eq(Hooks.PRIORITY.headlessAudio, 56, "headlessAudio priority is 56 (after worldView=50 and authlean=55)")
  local chain = Hooks.chain(game:Hooks(), "PlaySpeech")
  eq(table.concat(chain, ">"), "worldView>headlessAudio", "WorldView captures before headlessAudio stubs")

  local line = {
    Cue = "/VO/Hecate_0105",
    PlayedThreadedFunctionName = "OnHecateTauntStart",
    PostLineEvents = { "UnlockNextWave" },
    PostLineWait = 0.02,
    PostLineFunctionName = "StartHecatePhase2",
  }
  local source = { PlayingVoiceLine = true, SubtitleColor = { 255, 200, 255, 255 } }
  local finished = false
  local gotSid, gotPlayed

  sched.thread(function()
    gotSid, gotPlayed = runRetailPlayVoiceLineBody(g, line, source)
    finished = true
  end)

  -- Immediately after starting: PlaySpeech returned synthetic > 0, SpeechRecord incremented,
  -- and AudioLogic is cleanly suspended at waitUntil("/VO/Hecate_0105").
  assertTrue(type(gotSid) == "nil" and not finished, "voice thread yielded cleanly at waitUntil(cue)")
  eq(retailPlayCalls, 1, "underlying PlaySpeech still called once")
  eq(g.GameState.SpeechRecord["/VO/Hecate_0105"], 1, "GameState.SpeechRecord recorded")
  eq(g.CurrentRun.SpeechRecord["/VO/Hecate_0105"], 1, "CurrentRun.SpeechRecord recorded")
  eq(g.CurrentRun.CurrentRoom.SpeechRecord["/VO/Hecate_0105"], 1, "CurrentRoom.SpeechRecord recorded")
  eq(g.SessionMapState.PlayingCues["/VO/Hecate_0105"], true, "PlayingCues active while waiting")

  -- Advance 1 frame (~16ms): headlessAudio fires notifyExistingWaiters(line.Cue), waking waitUntil!
  sched.tick(0.017)
  eq(g.SessionMapState.PlayingCues["/VO/Hecate_0105"], nil, "PlayingCues cleared after waitUntil woke")
  eq(finished, false, "waiting for PostLineWait 0.02s")

  -- Advance past PostLineWait: PostLineFunctionName executes and coroutine finishes cleanly.
  sched.tick(0.025)
  eq(finished, true, "AudioLogic voice line completed with zero hang")
  assertTrue(gotSid >= 900001, "synthetic speechId > 0: " .. tostring(gotSid))
  eq(gotPlayed, "/VO/Hecate_0105", "playedSomething preserved")
  eq(source.PlayingVoiceLine, nil, "PlayingVoiceLine cleared")
  eq(table.concat(events, ","),
    "played:/VO/Hecate_0105,call:OnHecateTauntStart,postEvents:UnlockNextWave,call:StartHecatePhase2",
    "all AudioLogic callbacks fired in exact retail order")

  -- WorldView ev2 still captured the cue for guests!
  local drained = WorldView.drain(game)
  eq(#drained, 1, "WorldView captured ev2 batch")
  eq(drained[1].list[1].k, "speech", "ev2 speech event captured")
  eq(drained[1].list[1].cue, "/VO/Hecate_0105", "ev2 speech cue preserved")

  -- Auto-detection when config.headlessAudioStub=false but engine reports /DisableAudio=true:
  cfg.headlessAudioStub = false
  disableAudio = true
  game:RefreshHooks()
  eq(game:HeadlessAudioEnabled(), true, "auto-enabled when engine DisableAudio=true")
  eq(Hooks.has(game:Hooks(), "PlaySpeech", "headlessAudio"), true, "hook stays installed on DisableAudio=true")

  -- Turning DisableAudio back off cleanly unhooks PlaySpeech!
  disableAudio = false
  game:RefreshHooks()
  eq(game:HeadlessAudioEnabled(), false, "auto-disabled when DisableAudio=false and config=false")
  eq(Hooks.has(game:Hooks(), "PlaySpeech", "headlessAudio"), false, "PlaySpeech unhooked cleanly")
end)

-- ---------------------------------------------------------------- 3. Step fallback & StopSpeech & passthrough
test("headlessAudio passes through positive speechId, wakes via FlushHeadlessAudio fallback and StopSpeech", function()
  local notified = {}
  local nextRet = 42
  local g = {
    PlaySpeech = function() return nextRet end,
    StopSpeech = function() end,
    notifyExistingWaiters = function(cue) notified[#notified + 1] = cue end,
  }
  local cfg = { role = "serve", headlessAudioStub = true }
  local env = makeAuthorityEnv(cfg, g)
  local Session = env.import("protocol/session.lua")
  local Game = env.import("hack/game.lua")
  local game = Game.new(Session.new("serve", 2))
  game:InstallHooks()

  -- Positive retail speechId passes straight through untouched.
  eq(g.PlaySpeech({ Name = "/VO/RealAudio_0001" }), 42, "positive retail speechId untouched")
  eq(#notified, 0, "no synthetic notify for positive retail speechId")

  -- /EmptyCue never synthesized.
  nextRet = 0
  eq(g.PlaySpeech({ Name = "/EmptyCue" }), 0, "/EmptyCue stays 0")

  -- Without g.thread/g.wait, FlushHeadlessAudio defers 1 Step then wakes waitUntil.
  local sid1 = g.PlaySpeech({ Name = "/VO/StepFallback_0001" })
  assertTrue(sid1 >= 900001, "synthetic id returned")
  eq(game:FlushHeadlessAudio(), 0, "first step marks ready (does not notify before waitUntil)")
  eq(#notified, 0, "not notified on same tick")
  eq(game:FlushHeadlessAudio(), 1, "second step notifies waiter")
  eq(notified[1], "/VO/StepFallback_0001", "fallback notified exact cue")

  -- StopSpeech on an active synthetic id notifies immediately.
  local sid2 = g.PlaySpeech({ Name = "/VO/StoppedEarly_0002" })
  g.StopSpeech({ Id = sid2 })
  eq(notified[2], "/VO/StoppedEarly_0002", "StopSpeech woke waiter immediately")
  eq(game:FlushHeadlessAudio(), 0, "already notified cue not double-notified")

  local line = game:HeadlessAudioLine()
  assertTrue(line:find("stubbed=2", 1, true) ~= nil, "status line stubbed=2: " .. line)
  assertTrue(line:find("notified=2", 1, true) ~= nil, "status line notified=2: " .. line)
  assertTrue(line:find("stopped=1", 1, true) ~= nil, "status line stopped=1: " .. line)
  assertTrue(line:find("passthrough=1", 1, true) ~= nil, "status line passthrough=1: " .. line)
end)

-- ---------------------------------------------------------------- 4. reload.lua App::Update pump switching
test("src/reload.lua binds App::Update pump when native hook is present, hot-reloads cleanly, and keeps default imgui untouched", function()
  local function readSource(name)
    local f = assert(io.open("src/" .. name, "rb"))
    local s = assert(f:read("*a"))
    f:close()
    return s
  end

  local function makeReloadHarness(opts)
    local h = {
      imguiFrames = {},
      nativeUpdateFn = nil,
      nativeRegisterCalls = 0,
      warnings = {},
      info = {},
      edits = {},
      files = {},
      clock = 0,
    }
    local cfgSrc = readSource("config.lua")
      :gsub("playerPort = 27780", "playerPort = false")
      :gsub("webEnabled = true", "webEnabled = false")
      :gsub('role = "play"', 'role = "' .. (opts.role or "serve") .. '"')
    if opts.headlessUpdatePump then
      cfgSrc = cfgSrc:gsub("headlessUpdatePump = false", "headlessUpdatePump = true")
    end
    h.edits["config.lua"] = cfgSrc

    local game = { RoomData = {} }
    function game.OnAnyLoad() end

    local public = setmetatable({ _PLUGIN = { plugins_mod_folder_path = "src" } }, { __index = _G })
    local private = setmetatable({ public = public }, { __index = public })
    public.rom = {
      game = game,
      paths = { Content = function() return "mock-content" end },
      gui = {
        add_always_draw_imgui = function(fn) h.imguiFrames[#h.imguiFrames + 1] = fn end,
        add_imgui = function() end,
        is_open = function() return false end,
      },
      on_import = { pre = function() end, post = function() end },
      mods = {
        ["LuaENVY-ENVY"] = {
          auto = function()
            local fn = debug.getinfo(2, "f").func
            local i = 1
            while debug.getupvalue(fn, i) ~= "_ENV" do i = i + 1 end
            debug.upvaluejoin(fn, i, function() return private end, 1)
          end,
        },
      },
      log = {
        info = function(line) h.info[#h.info + 1] = line end,
        warning = function(line) h.warnings[#h.warnings + 1] = line end,
        error = error,
      },
      data = opts.withNativeHook and {
        h2t_headless_status = function()
          return { enabled = true, appUpdatePump = opts.nativePumpEnabled == true }
        end,
        h2t_headless_on_update = function(fn)
          h.nativeRegisterCalls = h.nativeRegisterCalls + 1
          if opts.failNativeRegister then error("native hook unavailable") end
          h.nativeUpdateFn = fn
          return h.nativeRegisterCalls
        end,
      } or nil,
    }
    public.io = {
      open = function(path, mode)
        if mode == "rb" and h.files[path] == nil then return nil end
        if mode == "wb" then h.files[path] = "" end
        return {
          read = function() return h.files[path] end,
          write = function(_, chunk) h.files[path] = (h.files[path] or "") .. chunk; return true end,
          close = function() return true end,
        }
      end,
    }
    public.os = {
      getenv = function() return "mock-home" end,
      clock = function() return h.clock end,
      time = function() return 1000 end,
      rename = function() return nil end,
      remove = function() end,
    }
    private.import = function(path, env)
      return assert(load(h.edits[path] or readSource(path), "@" .. path, "t", env or private))()
    end
    private.import_as_fallback = function(fallback)
      getmetatable(private).__index = function(_, key)
        local v = fallback[key]
        if v ~= nil then return v end
        return public[key]
      end
    end
    private._G = private
    h.private = private
    function h:load()
      self.imguiFrames = {}
      assert(loadfile("src/main.lua", "t", public))()
    end
    return h
  end

  -- Case A: Ordinary mode (no native hook, default config) -> add_always_draw_imgui used.
  local normal = makeReloadHarness({ role = "serve", withNativeHook = false, headlessUpdatePump = false })
  normal:load()
  eq(#normal.imguiFrames, 1, "ordinary mode binds add_always_draw_imgui")
  eq(normal.private.H2TReload.pumpMode, "imgui", "ordinary pumpMode is imgui")

  -- Case B: Play client never uses headless App::Update pump even if native hook exists.
  local guest = makeReloadHarness({ role = "play", withNativeHook = true, nativePumpEnabled = true, headlessUpdatePump = true })
  guest:load()
  eq(#guest.imguiFrames, 1, "play client stays on add_always_draw_imgui")
  eq(guest.nativeUpdateFn, nil, "play client never binds h2t_headless_on_update")
  eq(guest.private.H2TReload.pumpMode, "imgui", "play pumpMode is imgui")

  -- Case C: Authority with native h2t_headless_on_update + headlessUpdatePump=true binds App::Update.
  local headless = makeReloadHarness({ role = "serve", withNativeHook = true, nativePumpEnabled = false, headlessUpdatePump = true })
  headless:load()
  eq(#headless.imguiFrames, 0, "headless App::Update mode does not double-bind imgui")
  assertTrue(type(headless.nativeUpdateFn) == "function", "frame() registered on h2t_headless_on_update")
  eq(headless.private.H2TReload.pumpMode, "app_update", "pumpMode is app_update")
  -- Calling the registered update pump executes frame() cleanly without error.
  headless.clock = 1.0
  headless.nativeUpdateFn(0.016)
  eq(headless.private.H2TReload.generation, 0, "initial generation 0")

  -- Hot reload stays on App::Update pump cleanly.
  headless:load()
  eq(headless.private.H2TReload.generation, 1, "hot reload bumped generation to 1")
  eq(headless.nativeRegisterCalls, 2, "hot reload re-registered App::Update callback")
  eq(#headless.imguiFrames, 0, "still not double-bound to imgui after reload")

  -- Hot reload toggling headlessUpdatePump=false cleanly unregisters App::Update and restores imgui!
  headless.edits["config.lua"] = headless.edits["config.lua"]:gsub("headlessUpdatePump = true", "headlessUpdatePump = false")
  headless:load()
  eq(headless.nativeUpdateFn, nil, "toggling off cleared native update callback")
  eq(#headless.imguiFrames, 1, "toggling off restored add_always_draw_imgui")
  eq(headless.private.H2TReload.pumpMode, "imgui", "pumpMode returned to imgui")

  -- Case D: Error in h2t_headless_on_update safely falls back to add_always_draw_imgui.
  local fallback = makeReloadHarness({ role = "serve", withNativeHook = true, nativePumpEnabled = true, failNativeRegister = true })
  fallback:load()
  eq(#fallback.imguiFrames, 1, "error in native hook falls back to imgui")
  eq(fallback.private.H2TReload.pumpMode, "imgui_fallback", "pumpMode records imgui_fallback")
end)

print(("headless_authority: %d passed, %d failed"):format(passed, failed))
if failed > 0 then os.exit(1) end
