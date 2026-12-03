-- Authority presentation slimming via generic visibility sink (B12 / D078 / D079;
-- src/hack/auth_sink.lua, src/hack/authlean.lua, src/gameplay/presentation_effects.lua)
-- on the installed retail scripts: verifies config.authorityPresentation = true vs
-- false produces byte-identical canonical state digests (modulo explicit audio/HUD
-- allowlist) across combat, Boss, Cauldron, Fishing (both branches), Flashback,
-- ALL 5 WaitEvent entries (zero hangs), and full EndCredits01 scroll (via retail
-- SpawnCredit under AuthSink.runHeadless).
--   luatex --luaonly tests/authlean_stock.lua <Content/Scripts>
local scripts = assert(arg[1], "pass the installed Content/Scripts directory")

local passed, failed = 0, 0
local function eq(a, b, what)
  if a ~= b then error(("%s: expected %s, got %s"):format(what, tostring(b), tostring(a)), 2) end
end
local function check(name, fn)
  local ok, err = xpcall(fn, debug.traceback)
  if ok then
    passed = passed + 1
    print("ok   " .. name)
  else
    failed = failed + 1
    print("FAIL " .. name .. "\n" .. tostring(err))
  end
end

-- Canonical deterministic serializer for state digest comparison, skipping
-- explicit presentation-only audio/HUD keys.
local ALLOWLIST = {
  AudioState = true,
  PlayingCues = true,
  SpeechRecord = true,
  SpeechRecordAlt = true,
  LastPlayedRandomLines = true,
  PlayedRandomLines = true,
  BossHealthBarRecord = true,
  ScreenAnchors = true,
  QueuedVoiceLines = true,
  ScreenComponents = true,
  ActiveScreens = true,
}

local function canonical(v, seen, path)
  local t = type(v)
  if t == "nil" then return "nil" end
  if t == "boolean" or t == "number" then return tostring(v) end
  if t == "string" then return string.format("%q", v) end
  if t ~= "table" then return "<" .. t .. ">" end
  if seen[v] then return "<ref:" .. seen[v] .. ">" end
  seen[v] = path
  local keys = {}
  for k in pairs(v) do
    if not (type(k) == "string" and ALLOWLIST[k] == true) then
      keys[#keys + 1] = k
    end
  end
  table.sort(keys, function(a, b)
    local ta, tb = type(a), type(b)
    if ta ~= tb then return ta < tb end
    if ta == "number" or ta == "string" then return a < b end
    return tostring(a) < tostring(b)
  end)
  local parts = { "{" }
  for _, k in ipairs(keys) do
    local ks = type(k) == "string" and k or tostring(k)
    parts[#parts + 1] = ks .. "=" .. canonical(v[k], seen, path .. "." .. ks) .. ","
  end
  parts[#parts + 1] = "}"
  return table.concat(parts)
end

local function stateDigest(g)
  return canonical({
    GameState = g.GameState,
    CurrentRun = g.CurrentRun,
    SessionState = g.SessionState,
  }, {}, "root")
end

-- Build an isolated stock world + authority Game instance for one mode.
local function buildWorld(authorityPresentation)
  local g = dofile("tests/lib/stock_world.lua")(scripts)
  local noop = function() end
  local clock = 0
  local counters = {}

  local function resetCounters()
    counters.createAnim = 0
    counters.playSound = 0
    counters.createTextBox = 0
    counters.createScreenObstacle = 0
    counters.simSpeed = 0
    counters.kills = 0
    counters.inputBlocks = 0
    counters.notifyWait = 0
    counters.moves = 0
  end
  resetCounters()

  g.wait = function(t) clock = clock + (tonumber(t) or 0) end
  g.waitUnmodified = function(t) clock = clock + (tonumber(t) or 0) end
  g.waitUntil = function() counters.notifyWait = counters.notifyWait + 1 end
  g.notifyExistingWaiters = noop
  g.thread = function(f, ...)
    local w = g.wait
    g.wait = noop
    local out = table.pack(pcall(f, ...))
    g.wait = w
    if not out[1] then error(out[2], 0) end
    return table.unpack(out, 2, out.n)
  end

  g.CreateAnimation = function() counters.createAnim = counters.createAnim + 1; return 1 end
  g.PlaySound = function() counters.playSound = counters.playSound + 1; return 1 end
  g.CreateTextBox = function() counters.createTextBox = counters.createTextBox + 1; return 1 end
  g.CreateScreenObstacle = function() counters.createScreenObstacle = counters.createScreenObstacle + 1; return 9001 end
  g.SpawnScreenObstacle = g.CreateScreenObstacle
  g.Move = function() counters.moves = counters.moves + 1 end
  for _, name in ipairs({
    "ModifyTextBox", "DestroyTextBox", "Destroy", "DestroyOnDelay", "SetAlpha",
    "SetScale", "SetColor", "SetAnimation", "StopAnimation", "Flash", "Shake", "ShakeScreen",
    "FocusCamera", "LockCamera", "PanCamera", "AdjustColorGrading", "AdjustFullscreenBloom",
    "AdjustRadialBlurStrength", "AdjustRadialBlurDistance", "AdjustZoom", "FadeOut", "FadeIn",
    "Rumble", "DoRumble", "SetVolume", "SetSoundCueValue", "StopSound", "StopSecretMusic",
    "MusicPlayer", "PlayVoiceLines", "PlayVoiceLine", "AltAspectRatioFramesShow",
    "AltAspectRatioFramesHide", "TwinsSingingStart", "SetCameraClamp", "DestroyCameraWalls",
    "SetThingProperty", "SetUnitProperty", "SetConfigOption", "Teleport", "AngleTowardTarget",
    "SetAudioEffectState", "FullScreenFadeInAnimation", "ShowCombatUI", "HideCombatUI",
    "MarkObjectiveComplete", "ResourceGainPresentation", "DisplayInfoBanner", "InCombatText",
    "SpendResourcePresentation", "ResourceIconUpdatePresentation", "UpdateResourceUI",
  }) do
    g[name] = noop
  end
  g.GetDefaultClampIds = function() return {} end
  g.GetIdsByType = function() return {} end
  g.GetIds = function() return {} end
  g.IdExists = function() return true end
  g.RandomChance = function() return false end
  g.NotifyOnAnimationTimeRemaining = function() counters.notifyWait = counters.notifyWait + 1 end
  g.NotifyOnControlPressed = function() counters.notifyWait = counters.notifyWait + 1 end
  g.AddInputBlock = function() counters.inputBlocks = counters.inputBlocks + 1 end
  g.RemoveInputBlock = function() counters.inputBlocks = counters.inputBlocks - 1 end
  g.AddSimSpeedChange = function() counters.simSpeed = counters.simSpeed + 1 end
  g.RemoveSimSpeedChange = function() counters.simSpeed = counters.simSpeed + 1 end
  g.Kill = function() counters.kills = counters.kills + 1 end
  g.UnlockWorldUpgrade = function(name)
    g.GameState.WorldUpgradesAdded = g.GameState.WorldUpgradesAdded or {}
    g.GameState.WorldUpgradesAdded[name] = true
  end
  g.ScreenCenterX, g.ScreenCenterY = 960, 540
  g.ScreenScaleX, g.ScreenScaleY = 1, 1
  g.ScreenCenterNativeOffsetX, g.ScreenCenterNativeOffsetY, g.ScreenHeight = 0, 0, 1080
  g.ScreenState = { NativeAspetRatio = true }
  g.Color = g.Color or { Black = { 0, 0, 0, 255 }, White = { 255, 255, 255, 255 }, Red = { 255, 0, 0, 255 } }

  local cfg = { authorityPresentation = authorityPresentation }
  local env = setmetatable({
    config = cfg,
    rom = { game = g, log = { warning = error, info = noop } },
  }, { __index = _G })
  local modules = {}
  function env.import(path)
    if not modules[path] then modules[path] = assert(loadfile("src/" .. path, "t", env))() end
    return modules[path]
  end

  local Hooks = env.import("hack/hooks.lua")
  local Session = env.import("protocol/session.lua")
  local Authlean = env.import("hack/authlean.lua")
  local Credits = env.import("hack/credits.lua")
  local CreditsTime = env.import("gameplay/credits_time.lua")
  local ExitDoor = env.import("hack/exit_door.lua")

  local session = Session.new("serve")
  session.slots[1] = { name = "Guest1" }
  session.slots[2] = { name = "Guest2" }

  local methods = {}
  for _, part in ipairs({ Authlean, Credits, ExitDoor }) do
    for k, v in pairs(part.methods) do methods[k] = v end
  end
  local game = setmetatable({ session = session, hooks = Hooks.new() }, { __index = methods })
  function game:Hooks() return self.hooks end
  function game:SeatHero() return g.CurrentRun.Hero end
  function game:InstallHooks()
    Hooks.syncAll(self.hooks, g, {
      credits = self:CreditsHooks(),
      authlean = self:AuthleanHooks(),
    })
  end

  local function reset()
    cfg.authorityPresentation = authorityPresentation
    g.ScreenAnchors = {}
    g.AudioState = { AmbienceId = 1, SecretMusicId = 2 }
    g.GameState = {}
    g.GameStateInit()
    g.CurrentRun = {}
    g.RunStateInit()
    g.MapStateInit()
    g.SessionMapStateInit()
    g.SessionState = { MapLoads = 1 }
    g.CurrentRun.Hero = g.CreateNewHero(nil, { WeaponName = g.HeroData.DefaultWeapon })
    g.CurrentRun.Hero.ObjectId = 40001
    g.CurrentRun.Hero.UntargetableFlags = {}
    g.CurrentRun.CurrentRoom = { Name = "F_Combat01", Encounter = {} }
    g.GameState.Resources = { MetaCardPointsCommon = 10, PlantFMoly = 5 }
    g.CurrentRun.ResourcesGained = {}
    g.CurrentHubRoom = nil
    game.authlean = { sunkCalls = 0, waitEvents = 0, creditsBypassed = 0 }
    game.credits = nil
    game.creditsLast = nil
    game.exitPrompt = nil
    game:InstallHooks()
    clock = 0
    resetCounters()
  end
  reset()

  return {
    g = g,
    game = game,
    cfg = cfg,
    Hooks = Hooks,
    CreditsTime = CreditsTime,
    counters = counters,
    clock = function() return clock end,
    resetClock = function() clock = 0 end,
    reset = reset,
  }
end

local worldRetail = buildWorld(true)
local worldLean = buildWorld(false)

local function both()
  worldRetail.reset()
  worldLean.reset()
  return worldRetail, worldLean
end

-- ---------------------------------------------------------------------------
-- 1. B12 Hook priority, primitive sink registration, and dynamic toggle
-- ---------------------------------------------------------------------------
check("B12: Hooks.PRIORITY.authlean = 55, primitive sinks + 3 WaitEvent policies, zero per-*Presentation hooks", function()
  local _, w = both()
  eq(w.Hooks.PRIORITY.authlean, 55, "priority")
  -- Pure-visual engine primitives are sunk globally on the authority:
  eq(w.Hooks.has(w.game:Hooks(), "CreateAnimation", "authlean"), true, "CreateAnimation sunk")
  eq(w.Hooks.has(w.game:Hooks(), "PlaySound", "authlean"), true, "PlaySound sunk")
  eq(w.Hooks.has(w.game:Hooks(), "CreateTextBox", "authlean"), true, "CreateTextBox sunk")
  -- Thing constructors that return numeric IDs indexed by HUDLogic.lua:1068
  -- must NOT be sunk globally (only inside scoped AuthSink.runHeadless):
  eq(w.Hooks.has(w.game:Hooks(), "CreateScreenObstacle", "authlean"), false, "CreateScreenObstacle kept for HUDLogic")
  eq(w.Hooks.has(w.game:Hooks(), "SpawnScreenObstacle", "authlean"), false, "SpawnScreenObstacle kept for UILogic")
  -- Root WaitEvent policies are hooked:
  eq(w.Hooks.has(w.game:Hooks(), "FullScreenFadeOutAnimation", "authlean"), true, "FullScreenFadeOutAnimation policy")
  eq(w.Hooks.has(w.game:Hooks(), "SpellHintPresentation", "authlean"), true, "SpellHintPresentation policy")
  eq(w.Hooks.has(w.game:Hooks(), "WaitForEndOverlookAdvancedInput", "authlean"), true, "Overlook policy")
  -- Individual *Presentation Lua functions are NOT hooked (950-entry table retired!):
  eq(w.Hooks.has(w.game:Hooks(), "ActivateFusePresentation", "authlean"), false, "no per-function PureVisual hook")
  eq(w.Hooks.has(w.game:Hooks(), "CauldronResourceSpendPresentation", "authlean"), false, "StateOrEngine runs natively")
  eq(w.Hooks.has(w.game:Hooks(), "FishingEndPresentation", "authlean"), false, "FishingEndPresentation runs natively")
  -- Excluded engine primitives stay untouched:
  eq(w.Hooks.has(w.game:Hooks(), "LockCamera", "authlean"), false, "LockCamera preserved for D101 camera")
  eq(w.Hooks.has(w.game:Hooks(), "AdjustZoom", "authlean"), false, "AdjustZoom preserved for D101 camera")
  eq(w.Hooks.has(w.game:Hooks(), "SetAlpha", "authlean"), false, "SetAlpha preserved for flashback/credits")
  eq(w.game:AuthleanLine(), "authlean enabled=true sunkCalls=0 waitEvents=0 creditsBypassed=0", "status line")

  local rOff = w.game:AuthleanCommand({ "authlean", "off" })
  eq(rOff:match("^OK authlean enabled=false") ~= nil, true, rOff)
  eq(w.Hooks.has(w.game:Hooks(), "CreateAnimation", "authlean"), false, "unhooked when off")
  eq(w.Hooks.has(w.game:Hooks(), "FullScreenFadeOutAnimation", "authlean"), false, "WaitEvent unhooked when off")

  local rOn = w.game:AuthleanCommand({ "authlean", "on" })
  eq(rOn:match("^OK authlean enabled=true") ~= nil, true, rOn)
  eq(w.Hooks.has(w.game:Hooks(), "CreateAnimation", "authlean"), true, "re-hooked when on")
end)

-- ---------------------------------------------------------------------------
-- 2. Combat presentations: visuals sunk, exact retail timing, identical digest
-- ---------------------------------------------------------------------------
check("Combat presentations: pure visuals sunk, real retail wait pacing preserved, identical digest", function()
  local a, b = both()
  for _, w in ipairs({ a, b }) do
    w.resetClock()
    w.g.ActivateFusePresentation({ ObjectId = 7001, FuseActivationSound = "/SFX/Hit", FuseWarningAnimation = "Spark" }, 1.0)
    w.g.ChronosTimeSlowPresentation({ ObjectId = 7002 })
  end

  eq(b.counters.createAnim, 0, "lean sinks CreateAnimation")
  eq(b.counters.playSound, 0, "lean sinks PlaySound")
  eq(b.counters.createScreenObstacle, a.counters.createScreenObstacle, "CreateScreenObstacle kept globally for HUDLogic")
  eq(a.counters.playSound > 0, true, "retail plays sound")
  eq(a.counters.createAnim > 0, true, "retail creates animation")
  eq(math.abs(a.clock() - b.clock()) < 1e-6, true, ("clock match: retail=%.4f lean=%.4f"):format(a.clock(), b.clock()))
  eq(b.game.authlean.sunkCalls > 0, true, "sunkCalls incremented: " .. tostring(b.game.authlean.sunkCalls))
  eq(stateDigest(a.g), stateDigest(b.g), "combat canonical digest")
end)

-- ---------------------------------------------------------------------------
-- 3. Boss presentations: gameplay simSpeed preserved, visuals sunk in BOTH
-- ---------------------------------------------------------------------------
check("Boss: HecateDarkSideTransformPresentation keeps simSpeed while sinking visuals; EndPresentation keeps wait", function()
  local a, b = both()
  for _, w in ipairs({ a, b }) do
    local boss = { ObjectId = 8001, Name = "Hecate", WeaponHistory = {} }
    w.resetClock()
    w.g.HecateDarkSideTransformPresentation({ Victim = boss })
    w.g.HecateDarkSideEndPresentation({ Victim = boss })
  end

  eq(a.counters.simSpeed > 0, true, "retail simSpeed changed")
  eq(b.counters.simSpeed, a.counters.simSpeed, "lean preserves simSpeed changes")
  eq(b.counters.createAnim, 0, "lean sinks CreateAnimation even in StateOrEngine presentations")
  eq(b.counters.playSound, 0, "lean sinks PlaySound even in StateOrEngine presentations")
  eq(math.abs(a.clock() - b.clock()) < 1e-6, true, ("boss clock match: %.4f vs %.4f"):format(a.clock(), b.clock()))
  eq(stateDigest(a.g), stateDigest(b.g), "boss canonical digest")
end)

-- ---------------------------------------------------------------------------
-- 4. Cauldron trap: CauldronResourceSpendPresentation spends resources identically
-- ---------------------------------------------------------------------------
check("Cauldron trap: CauldronResourceSpendPresentation preserves SpendResource in both modes", function()
  local a, b = both()
  for _, w in ipairs({ a, b }) do
    local screen = {
      ResourceSpendTextInitialOffsetY = 0,
      ResourceSpendTextSpacingY = 30,
      ResourceSpendTextOffsetY = 0,
    }
    local saleData = {
      Name = "WorldUpgradeTest",
      Cost = { MetaCardPointsCommon = 3, PlantFMoly = 2 },
      SkipPreRevealVoiceLines = true,
    }
    w.g.CauldronResourceSpendPresentation(screen, saleData, 123)
  end

  eq(a.g.GameState.Resources.MetaCardPointsCommon, 7, "retail spent MetaCardPointsCommon")
  eq(b.g.GameState.Resources.MetaCardPointsCommon, 7, "lean spent MetaCardPointsCommon")
  eq(a.g.GameState.Resources.PlantFMoly, 3, "retail spent PlantFMoly")
  eq(b.g.GameState.Resources.PlantFMoly, 3, "lean spent PlantFMoly")
  eq(b.counters.createTextBox, 0, "lean skips cauldron spend text boxes")
  eq(stateDigest(a.g), stateDigest(b.g), "cauldron canonical digest")
end)

-- ---------------------------------------------------------------------------
-- 5. Fishing: FishingEndPresentation writes fish state; dynamic wait branches exact!
-- ---------------------------------------------------------------------------
check("Fishing: FishingEndPresentation writes state; GiftActivityFishingEndPresentation matches BOTH runtime wait branches", function()
  local a, b = both()
  for _, w in ipairs({ a, b }) do
    local fishData = { Name = "FishFCommon", Biome = "F" }
    w.g.FishingEndPresentation(fishData, 9001, { Success = true, UsedFamiliar = false })
    w.resetClock()
    w.g.CurrentRun.Hero.FishingState = "Success"
    w.g.GiftActivityFishingEndPresentation({ ObjectId = 9002 }, {})
  end
  eq(math.abs(a.clock() - 3.5) < 1e-6, true, "retail Success wait = 3.5s")
  eq(math.abs(b.clock() - 3.5) < 1e-6, true, "lean Success wait = 3.5s (not static sum 5.0s!)")

  for _, w in ipairs({ a, b }) do
    w.resetClock()
    w.g.CurrentRun.Hero.FishingState = "Failed"
    w.g.GiftActivityFishingEndPresentation({ ObjectId = 9002 }, {})
  end
  eq(math.abs(a.clock() - 1.5) < 1e-6, true, "retail Failed wait = 1.5s")
  eq(math.abs(b.clock() - 1.5) < 1e-6, true, "lean Failed wait = 1.5s")

  eq(a.g.GameState.FishCaught.FishFCommon, 1, "retail FishCaught")
  eq(b.g.GameState.FishCaught.FishFCommon, 1, "lean FishCaught")
  eq(a.g.CurrentRun.FishingSuccesses, 1, "retail FishingSuccesses")
  eq(b.g.CurrentRun.FishingSuccesses, 1, "lean FishingSuccesses")
  eq(stateDigest(a.g), stateDigest(b.g), "fishing canonical digest")
end)

-- ---------------------------------------------------------------------------
-- 6. Flashback & ALL 5 WaitEvent entries: zero hangs, exact state digest
-- ---------------------------------------------------------------------------
check("Flashback & all 5 WaitEvent presentations: state preserved, transitive callers unblocked, zero hangs", function()
  local a, b = both()
  local overlookCalls = { a = 0, b = 0 }
  for tag, w in pairs({ a = a, b = b }) do
    w.g.SessionState.InFlashback = true
    w.g.MelBackToBedroomPresentation(w.g.CurrentRun.CurrentRoom, {})
    w.g.FullScreenFadeOutAnimation("RoomTransitionIn")
    -- Transitive callers of FullScreenFadeOutAnimation run natively without hangs:
    w.g.AltTavernaStartPresentation({}, {})
    w.g.DionysusBathHouseEndPresentation({}, {})
    w.g.SpellHintPresentation()
    w.g.MapState.InOverlookAdvanced = true
    w.g.TestOverlookReturn = function()
      overlookCalls[tag] = overlookCalls[tag] + 1
      w.g.MapState.InOverlookAdvanced = false
    end
    w.g.WaitForEndOverlookAdvancedInput(w.g.CurrentRun.CurrentRoom, {}, "TestOverlookReturn")
  end

  eq(a.g.SessionState.InFlashback, false, "retail InFlashback cleared")
  eq(b.g.SessionState.InFlashback, false, "lean InFlashback cleared")
  eq(overlookCalls.a, 1, "retail overlook return called")
  eq(overlookCalls.b, 1, "lean overlook return called after bounded wait")
  eq(b.g.MapState.InOverlookAdvanced, false, "lean cleared InOverlookAdvanced")
  eq(b.counters.notifyWait, 0, "lean did not call engine NotifyOn*/waitUntil for any WaitEvent")
  eq(b.game.authlean.waitEvents, 5, "3 FullScreenFadeOutAnimation + SpellHint + Overlook handled")
  eq(stateDigest(a.g), stateDigest(b.g), "flashback+waitEvent canonical digest")
end)

-- ---------------------------------------------------------------------------
-- 7. EndCredits01 full scroll: retail SpawnCredit under AuthSink.runHeadless
-- ---------------------------------------------------------------------------
check("EndCredits01: retail SpawnCredit under AuthSink skips all UI/Move with exact CreditsTime & ending state", function()
  local a, b = both()
  local sched = assert(a.CreditsTime.schedule(a.g.CreditsData))

  for _, w in ipairs({ a, b }) do
    w.g.CurrentRun.CurrentRoom = { Name = "EndCredits01", Encounter = {} }
    w.g.SessionMapState.WrappingMoveSpeed = {}
    w.resetClock()
    w.g.EndingCreditsPresentation({}, { CameraPanId = 1, CameraZoom = 1, ChariotId = 2 })
  end

  eq(a.counters.createTextBox > 100, true, "retail drew credits text boxes: " .. a.counters.createTextBox)
  eq(b.counters.createTextBox, 0, "lean drew 0 credits text boxes")
  eq(b.counters.createScreenObstacle, 0, "lean created 0 credits screen obstacles")
  eq(a.counters.moves > 100, true, "retail moved credits text obstacles: " .. a.counters.moves)
  eq(b.counters.moves < 10, true, "lean skipped all SpawnCredit Move calls (only chariot/scene moves remain): " .. b.counters.moves)
  eq(b.game.authlean.creditsBypassed, #a.g.CreditsData.ScrollingCredits, "all credits entries ran through AuthSink")
  eq(math.abs(a.clock() - b.clock()) < 1e-6, true, ("credits total clock match: %.4f vs %.4f"):format(a.clock(), b.clock()))
  eq(a.g.CurrentRun.PlayedTrueEnding, true, "retail PlayedTrueEnding")
  eq(b.g.CurrentRun.PlayedTrueEnding, true, "lean PlayedTrueEnding")
  eq(a.g.GameState.ReachedTrueEnding, true, "retail ReachedTrueEnding")
  eq(b.g.GameState.ReachedTrueEnding, true, "lean ReachedTrueEnding")
  eq(a.g.GameState.WorldUpgrades.Cosmetic_SunMoonTimeSculpture01, true, "retail sculpture")
  eq(b.g.GameState.WorldUpgrades.Cosmetic_SunMoonTimeSculpture01, true, "lean sculpture")
  eq(a.counters.kills, 1, "retail Kill(Hero)")
  eq(b.counters.kills, 1, "lean Kill(Hero)")
  eq(stateDigest(a.g), stateDigest(b.g), "credits canonical digest")
  eq(sched.total > 300, true, "real CreditsData schedule loaded")
end)

-- ---------------------------------------------------------------------------
-- 8. Authority ExitPrompt UI cleanup when authorityPresentation == false
-- ---------------------------------------------------------------------------
check("Authority ExitPrompt suppressed when config.authorityPresentation == false", function()
  local _, w = both()
  w.game.roomSyncClock = function() return 10 end
  w.game.ExitVoteRoom = function() return 1 end
  w.game.ExitVoteView = function()
    return { id = 1, door = 300, initiator = 1, to = "F_Combat02", reward = "ZeusUpgrade",
      t0 = 0, deadline = 30, left = 29, votes = { "confirm", "pending" } }
  end
  w.game:UpdateExitPrompt()
  eq(w.counters.createTextBox, 0, "no ExitPrompt text boxes created when authorityPresentation == false")

  w.cfg.authorityPresentation = true
  w.game:InstallHooks()
  w.game:UpdateExitPrompt()
  eq(w.game.exitPrompt.shown, true, "ExitPrompt shown when authorityPresentation == true")
  eq(w.counters.createTextBox > 0, true, "ExitPrompt created text boxes in debug mode")

  w.cfg.authorityPresentation = false
  w.game:InstallHooks()
  w.game:UpdateExitPrompt()
  eq(w.game.exitPrompt.shown, false, "ExitPrompt cleared when switched back to false")
end)

-- ---------------------------------------------------------------------------
-- 9. B15 WaitForEndOverlookAdvancedInput waitUntil wakeup timing (early & timeout)
-- ---------------------------------------------------------------------------
check("B15: WaitForEndOverlookAdvancedInput wakes via waitUntil + notifyExistingWaiters without 0.1s polling", function()
  local _, w = both()
  local g = w.g
  local savedThread, savedWait, savedWaitUntil, savedNotify = g.thread, g.wait, g.waitUntil, g.notifyExistingWaiters
  local now = 0
  local timers, waiters = {}, {}
  local waitDurations, waitUntilEvents = {}, {}

  g.wait = function(dur)
    waitDurations[#waitDurations + 1] = dur
    local co = assert(coroutine.running())
    timers[#timers + 1] = { at = now + dur, co = co }
    coroutine.yield()
  end
  g.waitUntil = function(ev)
    waitUntilEvents[#waitUntilEvents + 1] = ev
    local co = assert(coroutine.running())
    waiters[ev] = waiters[ev] or {}
    table.insert(waiters[ev], co)
    coroutine.yield()
  end
  g.notifyExistingWaiters = function(ev)
    local list = waiters[ev]
    if not list then return end
    waiters[ev] = nil
    for _, co in ipairs(list) do
      if coroutine.status(co) == "suspended" then assert(coroutine.resume(co)) end
    end
  end
  g.thread = function(fn, ...)
    local co = coroutine.create(fn)
    assert(coroutine.resume(co, ...))
    return co
  end
  local function advance(dt)
    now = now + dt
    local i = 1
    while i <= #timers do
      if timers[i].at <= now then
        local t = table.remove(timers, i)
        if coroutine.status(t.co) == "suspended" then assert(coroutine.resume(t.co)) end
      else
        i = i + 1
      end
    end
  end

  local retCalls = 0
  g.MapState.InOverlookAdvanced = true
  g.TestOverlookEarly = function() retCalls = retCalls + 1; g.MapState.InOverlookAdvanced = false end
  local co1 = g.thread(function()
    g.WaitForEndOverlookAdvancedInput(g.CurrentRun.CurrentRoom, {}, "TestOverlookEarly")
  end)
  eq(coroutine.status(co1), "suspended", "suspended on waitUntil")
  eq(#waitUntilEvents, 1, "one waitUntil call")
  eq(waitUntilEvents[1], "H2TAuthleanOverlookEnd", "overlook event name")
  eq(#waitDurations, 1, "one timeout timer, no 0.1s polling")
  eq(waitDurations[1], 1.0, "single 1.0s timeout wait")
  advance(0.2)
  eq(retCalls, 0, "still waiting before signal")
  w.game:AuthleanNotifyOverlookEnd()
  eq(coroutine.status(co1), "dead", "woken immediately on notifyExistingWaiters")
  eq(retCalls, 1, "returnFunction ran on early wakeup")
  advance(1.0)
  eq(retCalls, 1, "expired timeout does not re-trigger")

  local retCalls2 = 0
  g.MapState.InOverlookAdvanced = true
  g.TestOverlookTimeout = function() retCalls2 = retCalls2 + 1; g.MapState.InOverlookAdvanced = false end
  local co2 = g.thread(function()
    g.WaitForEndOverlookAdvancedInput(g.CurrentRun.CurrentRoom, {}, "TestOverlookTimeout")
  end)
  advance(0.5)
  eq(coroutine.status(co2), "suspended", "still suspended at 0.5s")
  eq(retCalls2, 0, "not fired before timeout")
  advance(0.6)
  eq(coroutine.status(co2), "dead", "woken at 1.0s timeout")
  eq(retCalls2, 1, "returnFunction ran on timeout")
  eq(#waitDurations, 2, "only 2 single-shot timeout waits total (zero 0.1s polling)")

  g.thread, g.wait, g.waitUntil, g.notifyExistingWaiters = savedThread, savedWait, savedWaitUntil, savedNotify
end)

print(("authlean_stock: %d passed, %d failed"):format(passed, failed))
if failed > 0 then os.exit(1) end
