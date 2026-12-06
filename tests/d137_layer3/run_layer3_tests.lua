-- tests/d137_layer3/run_layer3_tests.lua
-- D137 v0.2.0 Wave-2C (layer3-visual-decouple) Offline Verification Suite.
--
-- Covers all 5 Wave-2C acceptance criteria:
--   1. 4 obsolete visual modules deleted & zero residual references in whitelist
--   2. PresExtract state-core extraction + zero-visual isomorphism in LeafEnv (Theorem 7.1)
--   3. AudioDecouple deterministic narrative writes independent of playedSpeechId > 0 (Opus F-04)
--   4. H-17 unbound from visual presentation name lists (V-05) & MP-05 explicit subscription (V-02)
--   5. Adaptive jitter buffer bounds (33.3 / 81.7-111.7 / 126.7-186.7 / 200.0 ms),
--      <= 35 ms obstacle-clamped extrapolation, and > 250 ms puppet pose freeze
--   6. WorldView D137 full observable DOF projection & pure Layer-3 Console/Status diagnostics
--
-- Run: texlua tests/d137_layer3/run_layer3_tests.lua

local t0 = os.clock()

local scriptPath = debug and debug.getinfo and debug.getinfo(1, "S").source:gsub("^@", "") or ""
local repoRoot = scriptPath:gsub("[/\\]tests[/\\]d137_layer3[/\\]run_layer3_tests%.lua$", "")
if repoRoot == "" or repoRoot == scriptPath then
  repoRoot = "."
end
package.path = repoRoot .. "/?.lua;" .. repoRoot .. "/?/init.lua;" .. package.path

local LeafEnv = require("src.sim.leaf_env")
local ClockRng = require("src.sim.clock_rng")
local PresExtract = require("src.core.pres_extract")
local AudioDecouple = require("src.core.audio_decouple")

-- Isolated Hell2Modding-style environment for src/* modules that use `import(...)`.
local function makeModEnv()
  local env = setmetatable({
    _PLUGIN = { plugins_mod_folder_path = repoRoot .. "/src" },
    config = {},
    rom = {
      log = { info = function() end, warning = function() end },
      data = {},
      game = {},
    },
  }, { __index = _G })
  env._G = env
  local mods = {}
  function env.import(path)
    if not mods[path] then
      mods[path] = assert(loadfile(repoRoot .. "/src/" .. path, "t", env))()
    end
    return mods[path]
  end
  return env
end

local modEnv = makeModEnv()
local NetBudget = modEnv.import("protocol/net_budget.lua")
local Messages = modEnv.import("protocol/messages.lua")
local Session = modEnv.import("protocol/session.lua")
local CutscenePart = modEnv.import("hack/cutscene.lua")
local CutscenePlay = modEnv.import("client/cutscene_play.lua")
local RoomIntro = modEnv.import("client/room_intro.lua")
local SeatBlockPart = modEnv.import("hack/seat_block.lua")
local WorldView = modEnv.import("hack/world_view.lua")
local Puppet = modEnv.import("hack/puppet.lua")
local View = modEnv.import("client/view.lua")
local Play = modEnv.import("client/play.lua")
local Console = modEnv.import("dev/console.lua")
local StatusPart = modEnv.import("dev/status.lua")

local passed, failed = 0, 0
local failures = {}

local function assertEq(actual, expected, msg)
  if actual ~= expected then
    error(("%s: expected %s, got %s"):format(msg or "assertEq", tostring(expected), tostring(actual)), 2)
  end
end

local function assertNear(actual, expected, eps, msg)
  eps = eps or 1e-2
  if type(actual) ~= "number" or type(expected) ~= "number" or math.abs(actual - expected) > eps then
    error(("%s: expected %.4f (+/- %.4f), got %s"):format(msg or "assertNear", expected, eps, tostring(actual)), 2)
  end
end

local function assertTrue(cond, msg)
  if not cond then
    error(msg or "assertion failed", 2)
  end
end

local function deepEqual(a, b, path)
  path = path or "root"
  if type(a) ~= type(b) then
    return false, path .. ": type " .. type(a) .. " ~= " .. type(b)
  end
  if type(a) ~= "table" then
    if type(a) == "number" and math.abs(a - b) <= 1e-9 then return true end
    if a ~= b then return false, path .. ": " .. tostring(a) .. " ~= " .. tostring(b) end
    return true
  end
  for k, v in pairs(a) do
    local ok, why = deepEqual(v, b[k], path .. "." .. tostring(k))
    if not ok then return false, why end
  end
  for k in pairs(b) do
    if a[k] == nil then return false, path .. "." .. tostring(k) .. ": extra key on right" end
  end
  return true
end

local function runTest(name, fn)
  local ok, err = xpcall(fn, debug.traceback)
  if ok then
    passed = passed + 1
    io.write(("[PASS] %s\n"):format(name))
  else
    failed = failed + 1
    failures[#failures + 1] = { name = name, err = tostring(err) }
    io.write(("[FAIL] %s:\n%s\n"):format(name, tostring(err)))
  end
end

-- ============================================================================
-- 1. Deleted Modules & Zero Residual References Audit (Acceptance #1)
-- ============================================================================
runTest("1. Four old visual mirror files deleted & zero residual references in whitelist", function()
  local deletedFiles = {
    "src/hack/pres_mirror.lua",
    "src/client/pres_mirror.lua",
    "src/hack/authlean.lua",
    "src/hack/room_intro.lua",
  }
  for _, rel in ipairs(deletedFiles) do
    local f = io.open(repoRoot .. "/" .. rel, "r")
    if f then
      f:close()
      error("File should have been deleted: " .. rel)
    end
  end

  local whitelist = {
    "src/core/pres_extract.lua",
    "src/core/audio_decouple.lua",
    "src/hack/cutscene.lua",
    "src/client/cutscene_play.lua",
    "src/client/room_intro.lua",
    "src/hack/seat_block.lua",
    "src/hack/world_view.lua",
    "src/hack/puppet.lua",
    "src/client/view.lua",
    "src/client/play.lua",
    "src/dev/console.lua",
    "src/dev/status.lua",
  }
  local forbidden = {
    "pres_mirror", "PresMirror",
    "authlean", "Authlean",
    "hack/room_intro",
    "hack/aim",
    "protocol/actions",
    "hack/guest_input",
    "client/input",
  }
  for _, rel in ipairs(whitelist) do
    local f = assert(io.open(repoRoot .. "/" .. rel, "r"), "Missing whitelist file: " .. rel)
    local content = f:read("*a")
    f:close()
    for _, pat in ipairs(forbidden) do
      assertTrue(content:find(pat, 1, true) == nil,
        ("Forbidden reference '%s' found in %s"):format(pat, rel))
    end
  end
end)

-- ============================================================================
-- 2. Presentation State-Core Extraction & Zero-Visual Isomorphism (Acceptance #2)
-- ============================================================================
runTest("2a. Cleaned Row K contains ONLY ScyllaFinalStandPresentation & SpellChargePresentation", function()
  assertEq(#PresExtract.PURE_VISUAL_ROW_K_LIST, 2, "Row K count")
  assertTrue(PresExtract.isPureVisual("ScyllaFinalStandPresentation"), "ScyllaFinalStandPresentation is Row K")
  assertTrue(PresExtract.isPureVisual("SpellChargePresentation"), "SpellChargePresentation is Row K")
  assertTrue(not PresExtract.isPureVisual("ChronosPolymorphChallengeEndPresentation"), "ChronosPolymorph not Row K")
  assertTrue(not PresExtract.isPureVisual("HeraclesExit"), "HeraclesExit not Row K")
  assertTrue(not PresExtract.isPureVisual("DeathAreaRestoredEntrance"), "DeathAreaRestoredEntrance not Row K")
  assertTrue(not PresExtract.isPureVisual("ContractExitPresentation"), "ContractExitPresentation not Row K")
  assertTrue(not PresExtract.isPureVisual("UpdatedBossHealthBarRecord"), "UpdatedBossHealthBarRecord not Row K")
  assertTrue(not PresExtract.isPureVisual("MarketScreenMouseOverItem"), "MarketScreenMouseOverItem not Row K")
  assertEq(PresExtract.SCAN_SUMMARY.extractedToLayer2 + PresExtract.SCAN_SUMMARY.pureVisualRowK,
    PresExtract.SCAN_SUMMARY.totalWriteFunctions, "446 + 2 == 448")

  -- Row K execution produces zero Layer-2 state change between headed & headless
  local eqRes = PresExtract.runHeadlessEquivalenceCheck(function(sim, PE)
    local heroId = sim.env.SpawnUnit({ Name = "_PlayerUnit", LocationX = 100, LocationY = 100 })
    local ctx = { sim = sim, state = { CurrentRun = { Hero = { ObjectId = heroId } } } }
    local r1 = PE.execute("ScyllaFinalStandPresentation", ctx, { zoomFraction = 0.85 })
    local r2 = PE.execute("SpellChargePresentation", ctx, { heroId = heroId })
    assertTrue(r1.pureVisual and r2.pureVisual, "Row K marked pureVisual")
    return ctx.state
  end)
  assertTrue(eqRes.ok, "Row K equivalence: " .. tostring(eqRes.diff))
  assertTrue(eqRes.headed.leaf3Calls >= 3, "headed invoked Layer-3 visual calls")
  assertEq(eqRes.headless.leaf3Calls, 0, "headless had zero Layer-3 calls")
end)

runTest("2b. ChronosPolymorphChallengeEndPresentation: Chronos dies + Typhon curse cleared, zero deadlock", function()
  local eqRes = PresExtract.runHeadlessEquivalenceCheck(function(sim, PE)
    local heroId = sim.env.SpawnUnit({ Name = "_PlayerUnit", LocationX = 300, LocationY = 300 })
    local chronosId = sim.env.SpawnUnit({ Name = "Chronos", LocationX = 500, LocationY = 300 })
    local typhonId = sim.env.SpawnUnit({ Name = "TyphonHead", LocationX = 800, LocationY = 300 })
    sim.env.ApplyEffect({ DestinationId = heroId, EffectName = "ChronosPolymorphStun", DataProperties = { Duration = 30 } })
    sim.env.SetInvulnerable({ Id = chronosId, Name = "ChronosPolymorph" })
    sim.env.SetInvulnerable({ Id = typhonId, Name = "TyphonHeadChronosCurse" })

    local wokeCount = 0
    sim:onTrigger("TyphonAIWake", function() wokeCount = wokeCount + 1 end)

    local ctx = {
      sim = sim,
      state = {
        CurrentRun = { Hero = { ObjectId = heroId, BabyPolymorph = true } },
        ActiveEnemies = {
          [chronosId] = { ObjectId = chronosId, Name = "Chronos", Health = 1000, CannotDieFromDamage = true, IsDead = false, InvulnerableFlags = { ChronosPolymorph = true } },
          [typhonId] = { ObjectId = typhonId, Name = "TyphonHead", Health = 5000, Hiding = true, IsDead = false, InvulnerableFlags = { TyphonHeadChronosCurse = true } },
        },
      },
    }
    local res = PE.execute("ChronosPolymorphChallengeEndPresentation", ctx, {
      heroId = heroId, chronosId = chronosId, typhonId = typhonId,
    })
    assertTrue(res.ok and res.chronosDead and res.typhonCurseCleared and res.typhonAiWoken, "result flags")
    assertEq(sim.env.HasEffect({ Id = heroId, EffectName = "ChronosPolymorphStun" }), false, "stun cleared")
    assertEq(sim.env.IsAlive({ Id = chronosId }), false, "Chronos dead")
    assertEq(ctx.state.ActiveEnemies[chronosId].IsDead, true, "Chronos IsDead")
    assertEq(sim.env.IsInvulnerable({ Id = typhonId }), false, "Typhon invuln cleared")
    assertEq(ctx.state.ActiveEnemies[typhonId].InvulnerableFlags.TyphonHeadChronosCurse, nil, "Typhon curse flag nil")
    assertEq(wokeCount, 1, "Typhon AI wake triggered")
    return ctx.state
  end)
  assertTrue(eqRes.ok, "ChronosPolymorph equivalence failed: " .. tostring(eqRes.diff))
  assertTrue(eqRes.headed.leaf3Calls > 0, "headed fired Layer-3 visuals")
  assertEq(eqRes.headless.leaf3Calls, 0, "headless stripped Layer-3 visuals")
end)

runTest("2c. HeraclesExit & AthenaExitPresentation unlock room exits without softlock", function()
  local eqRes = PresExtract.runHeadlessEquivalenceCheck(function(sim, PE)
    local heraclesId = sim.env.SpawnUnit({ Name = "NPC_Heracles_01", LocationX = 400, LocationY = 400 })
    local athenaId = sim.env.SpawnUnit({ Name = "NPC_Athena_01", LocationX = 450, LocationY = 400 })
    local doorId = sim.env.SpawnObstacle({ Name = "DoorExit01", LocationX = 900, LocationY = 400 })
    sim.env.UseableOff({ Id = doorId })
    local ctx = {
      sim = sim,
      state = {
        CurrentRun = { CurrentRoom = { ExitsUnlocked = false }, BlockTimerFlags = { AthenaPresence = true } },
        MapState = {
          RoomRequiredObjects = { [heraclesId] = true, [athenaId] = true },
          OfferedExitDoors = { [doorId] = { ObjectId = doorId, ReadyToUse = false } },
        },
        ActiveEnemies = {
          [heraclesId] = { ObjectId = heraclesId, Name = "NPC_Heracles_01" },
          [athenaId] = { ObjectId = athenaId, Name = "NPC_Athena_01" },
        },
      },
    }
    PE.execute("AthenaExitPresentation", ctx, { athenaId = athenaId })
    assertEq(ctx.state.MapState.RoomRequiredObjects[athenaId], nil, "Athena removed from required")
    assertEq(ctx.state.CurrentRun.BlockTimerFlags.AthenaPresence, nil, "AthenaPresence timer block cleared")
    assertEq(ctx.state.CurrentRun.CurrentRoom.ExitsUnlocked, false, "Exits stay locked while Heracles is still required")

    PE.execute("HeraclesExit", ctx, { heraclesId = heraclesId })
    assertEq(ctx.state.MapState.RoomRequiredObjects[heraclesId], nil, "Heracles removed from required")
    assertEq(ctx.state.CurrentRun.CurrentRoom.ExitsUnlocked, true, "Exits unlocked once all required objects cleared (CheckRoomExitsReady)")
    assertEq(ctx.state.MapState.OfferedExitDoors[doorId].ReadyToUse, true, "Door ready")
    assertEq(sim.env.IsUseable({ Id = doorId }), true, "Door useable in engine")
    return ctx.state
  end)
  assertTrue(eqRes.ok, "Heracles/Athena equivalence failed: " .. tostring(eqRes.diff))
  assertTrue(eqRes.headed.leaf3Calls > 0 and eqRes.headless.leaf3Calls == 0, "Layer-3 strip verified")
end)

runTest("2d. DeathAreaRestoredEntrance: exact 3.8s lock/collision/invuln/move/unlock tick parity", function()
  local eqRes = PresExtract.runHeadlessEquivalenceCheck(function(sim, PE)
    local heroId = sim.env.SpawnUnit({ Name = "_PlayerUnit", OffsetX = 100, OffsetY = 200 })
    local endPointId = sim.env.SpawnObstacle({ Name = "HeroEndPoint", OffsetX = 360, OffsetY = 200 })
    local ctx = {
      sim = sim,
      state = {
        CurrentRun = {
          Hero = { ObjectId = heroId },
          CurrentRoom = { HeroEndPoint = endPointId },
        },
      },
    }
    local res = PE.execute("DeathAreaRestoredEntrance", ctx, {
      heroId = heroId,
      destObjId = endPointId,
      walkDelaySec = 3.8,
      walkSpeed = 260,
      arriveDistance = 20,
      moveTimeoutSec = 2.0,
    })
    assertEq(res.entrance.lockedTick, 0, "locked at tick 0")
    assertEq(sim.env.IsInputAllowed(), false, "H-17 input blocked at tick 0")
    assertEq(sim.env.IsInvulnerable({ Id = heroId }), true, "hero invulnerable at tick 0")
    assertEq(sim.env.GetUnitProperty({ Id = heroId, Property = "CollideWithObstacles" }), false, "obstacle collision off")
    assertEq(sim.env.GetUnitProperty({ Id = heroId, Property = "CollideWithUnits" }), false, "unit collision off")

    -- Step 227 ticks (3.783s < 3.8s): still locked & pre_walk
    sim:stepTicks(227)
    assertEq(res.entrance.phase, "pre_walk", "still pre_walk at tick 227")
    assertEq(sim.env.IsInputAllowed(), false, "still blocked at tick 227")

    -- Step 1 more tick -> tick 228 (exact 3.8s @ 60Hz): walk starts!
    sim:stepTicks(1)
    assertEq(res.entrance.phase, "walking", "walk starts at tick 228")
    assertEq(res.entrance.walkStartTick, 228, "walkStartTick == 228")

    -- Step 120 more ticks (2.0s): hero arrives at endPointId (~1.0s walk), restores collision/vulns/input!
    sim:stepTicks(120)
    assertEq(res.entrance.phase, "unlocked", "unlocked after arrival")
    assertEq(res.entrance.finishReason, "arrived", "arrived cleanly before timeout")
    assertTrue(res.entrance.unlockedTick > 228 and res.entrance.unlockedTick < 348, "exact arrival tick window")
    assertEq(sim.env.IsInputAllowed(), true, "input restored")
    assertEq(sim.env.IsInvulnerable({ Id = heroId }), false, "invuln cleared")
    assertEq(sim.env.GetUnitProperty({ Id = heroId, Property = "CollideWithObstacles" }), true, "obstacle collision restored")
    assertEq(sim.env.GetUnitProperty({ Id = heroId, Property = "CollideWithUnits" }), true, "unit collision restored")
    return ctx.state
  end)
  assertTrue(eqRes.ok, "DeathAreaRestoredEntrance equivalence failed: " .. tostring(eqRes.diff))
  assertTrue(eqRes.headed.leaf3Calls > 0 and eqRes.headless.leaf3Calls == 0, "Layer-3 strip verified")
end)

runTest("2e. LastKillPresentation: invuln + 0.35 slow window tick parity", function()
  local eqRes = PresExtract.runHeadlessEquivalenceCheck(function(sim, PE)
    local heroId = sim.env.SpawnUnit({ Name = "_PlayerUnit", LocationX = 200, LocationY = 200 })
    local ctx = { sim = sim, state = { CurrentRun = { Hero = { ObjectId = heroId } } } }
    PE.execute("LastKillPresentation", ctx, {
      heroId = heroId,
      slowFactor = 0.35,
      slowDurationSec = 0.45,
      invulnDurationSec = 0.95,
    })
    assertNear(sim.clock:getTimeScale(), 0.35, 1e-6, "0.35 simSpeed active")
    assertEq(sim.env.IsInvulnerable({ Id = heroId }), true, "LastKill invuln active")

    -- Step 27 ticks (0.45s unmodified): slow ends, invuln still active!
    sim:stepTicks(27)
    assertNear(sim.clock:getTimeScale(), 1.0, 1e-6, "simSpeed restored at 0.45s")
    assertEq(sim.env.IsInvulnerable({ Id = heroId }), true, "invuln still active at 0.45s")
    assertEq(ctx.state.SessionMapState.LastKill.slowEndedTick, 27, "slowEndedTick == 27")

    -- Step 30 more ticks -> tick 57 (0.95s unmodified): invuln ends!
    sim:stepTicks(30)
    assertEq(sim.env.IsInvulnerable({ Id = heroId }), false, "invuln ended at 0.95s")
    assertEq(ctx.state.SessionMapState.LastKill.invulnEndedTick, 57, "invulnEndedTick == 57")
    return ctx.state
  end)
  assertTrue(eqRes.ok, "LastKillPresentation equivalence failed: " .. tostring(eqRes.diff))
  assertTrue(eqRes.headed.leaf3Calls > 0 and eqRes.headless.leaf3Calls == 0, "Layer-3 strip verified")
end)

runTest("2f. UpdatedBossHealthBarRecord: 0.25 threshold both sides cross-night eligibility parity", function()
  local eqRes = PresExtract.runHeadlessEquivalenceCheck(function(sim, PE)
    local ctx = { sim = sim, state = {} }
    -- Below 0.25 (0.20) -> eligible; above 0.25 (0.30) -> NOT eligible
    PE.execute("UpdatedBossHealthBarRecord", ctx, { bossName = "Chronos", health = 200, maxHealth = 1000 })
    PE.execute("UpdatedBossHealthBarRecord", ctx, { bossName = "Hecate", health = 300, maxHealth = 1000 })
    PE.commitBossHealthBarRecord(ctx.state)
    assertNear(ctx.state.GameState.LastBossHealthBarRecord.Chronos, 0.20, 1e-6, "Chronos ratio")
    assertNear(ctx.state.GameState.LastBossHealthBarRecord.Hecate, 0.30, 1e-6, "Hecate ratio")
    assertTrue(PE.isBossLowHealthEligible(ctx.state.GameState, "Chronos", 0.25), "0.20 <= 0.25 eligible")
    assertTrue(not PE.isBossLowHealthEligible(ctx.state.GameState, "Hecate", 0.25), "0.30 > 0.25 ineligible")
    return ctx.state
  end)
  assertTrue(eqRes.ok, "UpdatedBossHealthBarRecord equivalence failed: " .. tostring(eqRes.diff))
  assertTrue(eqRes.headed.leaf3Calls > 0 and eqRes.headless.leaf3Calls == 0, "Layer-3 strip verified")
end)

runTest("2g. FamiliarPresentation 0.01 slow: normal completion AND <=0.06s cancel branches", function()
  -- Branch A: normal completion
  local eqComplete = PresExtract.runHeadlessEquivalenceCheck(function(sim, PE)
    local heroId = sim.env.SpawnUnit({ Name = "_PlayerUnit", LocationX = 100, LocationY = 100 })
    local ctx = { sim = sim, state = { CurrentRun = { Hero = { ObjectId = heroId } } } }
    local r = PE.execute("FamiliarPresentation", ctx, { heroId = heroId, seat = 1, durationSec = 0.45 })
    assertNear(sim.clock:getTimeScale(), 0.01, 1e-6, "0.01 slow active")
    assertEq(sim.env.IsInvulnerable({ Id = heroId }), true, "guard invuln active")
    sim:stepTicks(27) -- 0.45s unmodified
    assertNear(sim.clock:getTimeScale(), 1.0, 1e-6, "0.01 slow restored after completion")
    assertEq(sim.env.IsInvulnerable({ Id = heroId }), false, "guard invuln cleared")
    assertEq(r.guard.completed, true, "guard completed")
    assertEq(r.guard.canceled, false, "guard not canceled")
    assertEq(r.guard.endedTick, 27, "completed at tick 27")
    return ctx.state
  end)
  assertTrue(eqComplete.ok, "FamiliarPresentation complete branch failed: " .. tostring(eqComplete.diff))
  assertTrue(eqComplete.headed.leaf3Calls > 0 and eqComplete.headless.leaf3Calls == 0, "Layer-3 strip verified")

  -- Branch B: canceled within 0.06s (at tick 2 = 0.0333s)
  local eqCancel = PresExtract.runHeadlessEquivalenceCheck(function(sim, PE)
    local heroId = sim.env.SpawnUnit({ Name = "_PlayerUnit", LocationX = 100, LocationY = 100 })
    local ctx = { sim = sim, state = { CurrentRun = { Hero = { ObjectId = heroId } } } }
    local r = PE.execute("FamiliarPresentation", ctx, { heroId = heroId, seat = 1, durationSec = 0.45 })
    sim:stepTicks(2) -- 0.0333s <= 0.06s
    local okCancel, info = PE.cancelFamiliarGuard(ctx, r.token)
    assertTrue(okCancel and info.canceledWithinWindow, "canceled within 0.06s window")
    assertNear(sim.clock:getTimeScale(), 1.0, 1e-6, "simSpeed immediately restored on cancel")
    assertEq(sim.env.IsInvulnerable({ Id = heroId }), false, "invuln immediately cleared on cancel")
    assertEq(r.guard.canceled, true, "guard marked canceled")
    assertEq(r.guard.endedTick, 2, "canceled at tick 2")
    -- Advancing past 0.45s must not re-fire the canceled timer
    sim:stepTicks(40)
    assertEq(r.guard.endedTick, 2, "canceled timer did not double-fire")
    return ctx.state
  end)
  assertTrue(eqCancel.ok, "FamiliarPresentation cancel branch failed: " .. tostring(eqCancel.diff))
  assertTrue(eqCancel.headed.leaf3Calls > 0 and eqCancel.headless.leaf3Calls == 0, "Layer-3 strip verified")
end)

runTest("2h. Remaining high-risk presentations (ContractExit, UnlockExits, BloodMoon, 5 Typhon, MajorQuest, 4 Hub, Fishing, Credits, Flashbacks, Anomaly)", function()
  local eqRes = PresExtract.runHeadlessEquivalenceCheck(function(sim, PE)
    local heroId = sim.env.SpawnUnit({ Name = "_PlayerUnit", LocationX = 200, LocationY = 200 })
    local victimId = sim.env.SpawnUnit({ Name = "EliteGuard", LocationX = 400, LocationY = 200 })
    local doorId = sim.env.SpawnObstacle({ Name = "ContractDoor", LocationX = 600, LocationY = 200 })
    local bedId = sim.env.SpawnObstacle({ Name = "BedroomAnchor", LocationX = 50, LocationY = 50 })
    local ctx = {
      sim = sim,
      state = {
        GameState = {
          Resources = { MetaCurrency = 500, Gems = 100 },
          StoreItemPins = { WorldUpgradeCauldron01 = true },
        },
        CurrentRun = {
          Hero = { ObjectId = heroId, Health = 60, MaxHealth = 100 },
          CurrentRoom = { ExitsUnlocked = false },
        },
        MapState = {
          OfferedExitDoors = { [doorId] = { ObjectId = doorId, ReadyToUse = false } },
          PendingMoneyDrops = { { amount = 25 }, { amount = 15 } },
        },
        ActiveEnemies = { [victimId] = { ObjectId = victimId, Name = "EliteGuard" } },
      },
    }

    -- ContractExitPresentation
    PE.execute("ContractExitPresentation", ctx, { heroId = heroId, doorId = doorId, firstMeeting = true, waitSec = 0.5, voiceCue = "/VO/ZagreusContract01" })
    assertEq(sim.env.IsInputAllowed(), false, "ContractExit blocked")
    sim:stepTicks(30)
    assertEq(sim.env.IsInputAllowed(), true, "ContractExit unlocked")

    -- UnlockRoomExits + InstantUseMoneyDrops
    PE.execute("UnlockRoomExits", ctx, { delaySec = 0.25 })
    sim:stepTicks(15)
    assertEq(ctx.state.CurrentRun.CurrentRoom.ExitsUnlocked, true, "UnlockRoomExits fired")
    assertEq(ctx.state.GameState.Resources.Money, 40, "InstantUseMoneyDrops collected 40")

    -- SpellBloodMoonBeamHitPresentation
    PE.execute("SpellBloodMoonBeamHitPresentation", ctx, { heroId = heroId, victimId = victimId })
    assertEq(sim.env.HasEffect({ Id = victimId, EffectName = "AresStatus" }), true, "AresStatus applied")

    -- All 5 Typhon PresentationBiomeQ combat attack coroutines
    local typhonAttacks = {
      "TyphonIncursionTailImpale",
      "TyphonIncursionArmSlam",
      "TyphonIncursionArmFlick",
      "TyphonHeadTailWeapon",
      "TyphonHeadArmWeapon",
    }
    for _, atk in ipairs(typhonAttacks) do
      local tr = PE.execute(atk, ctx, { targetId = heroId, windupSec = 0.2 })
      assertTrue(tr.ok, atk .. " scheduled")
    end
    sim:stepTicks(15)
    assertEq(#ctx.state.MapState.TyphonAttacksFired, 5, "all 5 Typhon combat coroutines fired")

    -- MajorQuestCompletedPresentation
    PE.execute("MajorQuestCompletedPresentation", ctx, { heroId = heroId, questId = "QuestTrueEnding", durationSec = 0.2 })
    assertEq(sim.env.IsInputAllowed(), false, "MajorQuest blocked")
    sim:stepTicks(12)
    assertEq(sim.env.IsInputAllowed(), true, "MajorQuest unblocked")
    assertEq(ctx.state.GameState.QuestStatus.QuestTrueEnding, "Complete", "QuestStatus written")

    -- 4 Hub SpendResource presentations + insufficient funds rollback
    local p1 = PE.execute("GhostAdminPurchasePresentation", ctx, { itemName = "WorldUpgradeCauldron01", cost = { MetaCurrency = 100 } })
    local p2 = PE.execute("CosmeticPurchasePresentation", ctx, { itemName = "CosmeticRug01", cost = { Gems = 20 } })
    local p3 = PE.execute("FamiliarCostumePurchasePresentation", ctx, { familiarId = "FrogFamiliar", itemName = "FrogCostumeAlt", cost = { Gems = 10 } })
    local p4 = PE.execute("MusicPlayerPurchasePresentation", ctx, { itemName = "SongOlympus01", cost = { MetaCurrency = 50 } })
    local pFail = PE.execute("CosmeticPurchasePresentation", ctx, { itemName = "TooExpensive", cost = { Gems = 9999 } })
    assertTrue(p1.ok and p2.ok and p3.ok and p4.ok, "4 Hub purchases succeeded")
    assertTrue(not pFail.ok, "insufficient funds rejected")
    assertEq(ctx.state.GameState.Resources.MetaCurrency, 350, "MetaCurrency deducted")
    assertEq(ctx.state.GameState.Resources.Gems, 70, "Gems deducted (and unchanged on failure)")
    assertEq(ctx.state.GameState.StoreItemPinsPurchased.WorldUpgradeCauldron01, true, "StoreItemPinsPurchased updated")

    -- FishingEndPresentation
    PE.execute("FishingEndPresentation", ctx, { outcome = "success", fishName = "FishFCommon", healAmount = 15 })
    PE.execute("FishingEndPresentation", ctx, { outcome = "familiar", fishName = "FishFRare" })
    PE.execute("FishingEndPresentation", ctx, { outcome = "too_late" })
    assertEq(ctx.state.GameState.FishingSuccesses, 2, "2 fishing successes")
    assertEq(ctx.state.GameState.FishingFails, 1, "1 fishing fail")
    assertEq(ctx.state.CurrentRun.Hero.Health, 75, "fishing heal applied")

    -- Flashbacks & Bedroom & Anomaly
    PE.execute("SetupFlashbackPlayerUnitHades", ctx, { heroId = heroId })
    assertEq(ctx.state.CurrentRun.Hero.Weapons.FlashbackHadesBlink, true, "Hades blink equipped")
    PE.execute("SetupFlashbackPlayerUnitChronos", ctx, { heroId = heroId, scale = 1.3 })
    assertNear(sim:getEntity(heroId).scale, 1.3, 1e-6, "Chronos scale 1.3 applied")
    PE.execute("MelBackToBedroomPresentation", ctx, { heroId = heroId, destObjId = bedId })
    assertEq(ctx.state.CurrentRun.InFlashback, false, "InFlashback cleared")
    PE.execute("ExitToAnomalyPresentation", ctx, { lineId = "ChronosAnomaly01" })
    assertEq(ctx.state.GameState.TextLinesRecord.ChronosAnomaly01, true, "Anomaly W-05 written")

    -- EndCreditsExitTimer + idempotent token dedup
    local c1 = PE.execute("EndCreditsExitTimer", ctx, { creditsSettlementToken = "tok_1" })
    local c2 = PE.execute("EndCreditsExitTimer", ctx, { creditsSettlementToken = "tok_1" })
    assertTrue(c1.ok and not c1.deduplicated and c1.killedHero, "EndCredits settled")
    assertTrue(c2.ok and c2.deduplicated, "EndCredits replay deduplicated")
    assertEq(ctx.state.CurrentRun.PlayedTrueEnding, true, "PlayedTrueEnding")
    assertEq(ctx.state.GameState.ReachedTrueEnding, true, "ReachedTrueEnding")
    assertEq(ctx.state.GameState.WorldUpgrades.Cosmetic_SunMoonTimeSculpture01, true, "Sun/Moon sculpture unlocked (retail PresentationBiomeI key)")
    return ctx.state
  end)
  assertTrue(eqRes.ok, "Comprehensive presentations equivalence failed: " .. tostring(eqRes.diff))
  assertTrue(eqRes.headed.leaf3Calls > 0 and eqRes.headless.leaf3Calls == 0, "Layer-3 strip verified")
end)

-- ============================================================================
-- 3. Deterministic Audio Narrative Decoupling (Acceptance #3, Opus F-04)
-- ============================================================================
runTest("3. AudioDecouple: playedSpeechId==0 (headless) vs >0 (headed) produce 100% identical SpeechRecord & PlayTextLines", function()
  local function runAudioScenario(returnHandle)
    local clock = ClockRng.new({ seed = 77777 })
    local seq = 100
    local callbackTicks = {}
    local env = {
      PlaySpeech = function()
        if not returnHandle then return 0 end
        seq = seq + 1
        return seq
      end,
    }
    local ctx = { env = env, clock = clock, state = { GameState = { Flags = { MetHecate = true } } } }

    -- 1. PlayVoiceLines with PlayOnce, PlayOnceThisRun, PlayOnceContext, Cooldown, RandomRemaining, and static XH-03 audio_cue_done
    local r1 = AudioDecouple.playVoiceLines(ctx, {
      {
        Cue = "/VO/Melinoe_Intro01",
        PlayOnce = true,
        PlayOnceContext = "BiomeF",
        CooldownName = "IntroCD",
        CooldownTime = 5.0,
        DurationSec = 0.5,
        GameStateRequirements = { RequiredTrueFlags = { "MetHecate" } },
        PlayedThreadedFunction = function()
          callbackTicks[#callbackTicks + 1] = clock.tick
        end,
      },
      { Cue = "/VO/Melinoe_Blocked", GameStateRequirements = { RequiredTrueFlags = { "NotSet" } } },
    })
    assertTrue(r1.played, "first voice line played")
    assertEq(#r1.cues, 1, "only eligible cue played")
    if returnHandle then
      assertTrue(r1.audioHandles[1] > 0, "headed returned positive handle")
    else
      assertEq(r1.audioHandles[1], 0, "headless returned 0 handle")
    end

    -- Replay same PlayOnce line: must be skipped deterministically in BOTH modes
    local r1Dup = AudioDecouple.playVoiceLines(ctx, {
      { Cue = "/VO/Melinoe_Intro01", PlayOnce = true },
    })
    assertEq(r1Dup.played, false, "PlayOnce line not replayed")

    -- RandomRemaining selection
    local rRand = AudioDecouple.playVoiceLines(ctx, {
      RandomRemaining = true,
      { Cue = "/VO/CombatA" },
      { Cue = "/VO/CombatB" },
      { Cue = "/VO/CombatC" },
    }, { tableKey = "CombatLines" })
    assertTrue(rRand.played and #rRand.cues == 1, "random line selected")

    -- PlayTextLines with choice + embedded cues
    local rText = AudioDecouple.playTextLines(ctx, "HecateFirstMeeting", {
      PlayOnce = true,
      Lines = {
        { Cue = "/VO/Hecate_0001" },
        { Cue = "/VO/Melinoe_0002" },
      },
    }, { choiceId = "Choice_Accept" })
    assertTrue(rText.played, "TextLines committed")

    -- Step 30 ticks (0.5s): static XH-03 audio_cue_done callback fires identically
    clock:stepTicks(30)
    assertEq(#callbackTicks, 1, "audio_cue_done fired")
    assertEq(callbackTicks[1], 30, "audio_cue_done fired at tick 30")

    -- Rotate SpeechRecordLastRun
    AudioDecouple.rotateSpeechRecordLastRun(ctx.state)
    return ctx.state, callbackTicks
  end

  local headlessState, headlessCb = runAudioScenario(false)
  local headedState, headedCb = runAudioScenario(true)

  local ok, diff = deepEqual(headlessState, headedState, "AudioState")
  assertTrue(ok, "Headless vs headed audio state mismatch: " .. tostring(diff))
  local okCb, diffCb = deepEqual(headlessCb, headedCb, "AudioCb")
  assertTrue(okCb, "Audio callback tick mismatch: " .. tostring(diffCb))
  assertEq(headlessState.GameState.SpeechRecord["/VO/Melinoe_Intro01"], 1, "SpeechRecord committed even when playedSpeechId==0")
  assertEq(headlessState.GameState.SpeechRecordLastRun["/VO/Melinoe_Intro01"], 1, "SpeechRecordLastRun rotated")
  assertEq(headlessState.GameState.TextLinesRecord.HecateFirstMeeting, true, "TextLinesRecord committed")
  assertEq(headlessState.GameState.TextLinesChoiceRecord.HecateFirstMeeting, "Choice_Accept", "ChoiceRecord committed")
end)

-- ============================================================================
-- 4. H-17 Unbound from Presentation Names (V-05) & MP-05 Cutscene Subscription (V-02)
-- ============================================================================
runTest("4a. H-17 SeatBlock unbound from visual presentation names (V-05); only real gameplay locks write H-17", function()
  local game = setmetatable({
    session = Session.new("serve", 4),
    seatContext = { run = {}, seats = { [1] = true, [2] = true }, seatOf = {} },
    StockSeat = function() return 1 end,
  }, { __index = SeatBlockPart.methods })
  local hero1 = { ObjectId = 40000 }
  game.seatContext.seatOf[hero1] = 1
  modEnv.rom.game = {
    CurrentRun = game.seatContext.run,
    SessionMapState = {},
    EnemyData = {
      Chronos = {
        OnDeathFunctionName = "ChronosKillPresentation",
        AIStages = { { TransitionFunction = "ChronosPhaseTransition" } },
      },
      Typhon = {
        OnDeathFunctionName = "TyphonHeadKillPresentation",
        AIStages = { { ThreadedEvents = { { FunctionName = "TyphonHeadStageTransition" } } } },
      },
    },
  }
  game.seatContext.run.Hero = hero1

  -- resolveAllEntries must NEVER include *KillPresentation / *StageTransition / BossIntro
  local allEntries = SeatBlockPart.resolveAllEntries(modEnv.rom.game)
  assertEq(#allEntries, 2, "only LeaveRoom & LoadMap in all entries")
  assertEq(allEntries[1], "LeaveRoom", "LeaveRoom")
  assertEq(allEntries[2], "LoadMap", "LoadMap")

  -- Visual presentation names MUST NOT block hero movement/attack/interact (H-17 stays nil)
  local visualNames = {
    "BossIntro",
    "ChronosKillPresentation",
    "HecateKillPresentation",
    "LastKillPresentation",
    "DisplayInfoBanner",
    "ScyllaFinalStandPresentation",
    "SpellChargePresentation",
    "ChronosPhaseTransition",
  }
  local engineCalled = 0
  local noopNext = function() engineCalled = engineCalled + 1 end
  for _, vname in ipairs(visualNames) do
    game:SeatInputBlockCall(noopNext, true, { Name = vname })
    game:SeatMoveBlockCall(noopNext, false, vname)
    game:SeatControlBlockCall(noopNext, { "Attack1", "Use" }, false, vname)
    local okVis, reason = game:SeatBlockGameplay(1, vname)
    assertEq(okVis, false, "SeatBlockGameplay rejected " .. vname)
    assertEq(reason, "visual_presentation_rejected", "explicit reject reason")
  end
  assertEq(engineCalled, 0, "visual names never called engine input block")
  assertEq(game:SeatStockBlocks(1), nil, "H-17 completely empty after visual presentation attempts")

  -- Genuine gameplay locks MUST set H-17: grab, downed, room_barrier, xh03_protect
  local ok1 = game:SeatBlockGameplay(1, "PolyphemusGrab", "grab")
  assertTrue(ok1, "grab lock accepted")
  local blk = game:SeatStockBlocks(1)
  assertTrue(blk ~= nil and blk.moveBlocked and blk.attackBlocked and blk.interactBlocked, "H-17 set for grab")
  assertTrue(blk.reasons["stock:PolyphemusGrab"], "reason recorded")
  game:SeatUnblockGameplay(1, "PolyphemusGrab")
  assertEq(game:SeatStockBlocks(1), nil, "H-17 cleared after grab release")

  assertTrue(game:SeatBlockGameplay(1, "HeroDowned", "downed"), "downed lock accepted")
  assertTrue(game:SeatBlockGameplay("all", "MapLoad", "room_barrier"), "room_barrier lock accepted")
  assertTrue(game:SeatBlockGameplay(1, "DeathAreaRestoredEntrance", "xh03_protect"), "xh03_protect lock accepted")
  local blk2 = game:SeatStockBlocks(1)
  assertTrue(blk2.reasons["stock:HeroDowned"] and blk2.reasons["stock:MapLoad"] and blk2.reasons["stock:DeathAreaRestoredEntrance"],
    "all 3 real gameplay lock reasons active in H-17")
  game:SeatUnblockGameplay(1, "HeroDowned")
  game:SeatUnblockGameplay("all", "MapLoad")
  game:SeatUnblockGameplay(1, "DeathAreaRestoredEntrance")
  assertEq(game:SeatStockBlocks(1), nil, "H-17 cleanly empty after unblocking all gameplay locks")
end)

runTest("4b. MP-05 Cutscene consensus driven strictly by explicit subscription, zero authority world-lock hooks (V-02)", function()
  local sess = Session.new("serve", 4)
  Session.join(sess, "Host")
  Session.join(sess, "Guest")
  local clockVal = 10.0
  local game = setmetatable({
    session = sess,
    roomSyncClock = function() return clockVal end,
    OnlineSeats = function() return { 1, 2 } end,
  }, { __index = CutscenePart.methods })

  -- Zero reverse-locking hooks installed on authority!
  local hooks = game:CutsceneHooks()
  assertEq(#hooks, 0, "CutsceneHooks returns empty list (no SetupAI/DoAttack/BossIntro lock)")

  -- With 0 subscribers: instant pass, active=false
  local id0, active0, reason0 = game:StartCutsceneBarrier("BossIntro", 30)
  assertTrue(id0 ~= nil and active0 == false and reason0 == "no_subscribers", "zero subscribers passes instantaneously")

  -- Subscribe ONLY seat 2
  game:CutsceneSubscribe(2, true)
  local id1, active1 = game:StartCutsceneBarrier("StoryCutscene", 30)
  assertTrue(active1 == true, "active with explicit subscriber seat 2")
  assertEq(game:CutsceneBarrierBlocks(1), false, "unsubscribed seat 1 is NOT blocked")
  assertEq(game:CutsceneBarrierBlocks(2), true, "subscribed seat 2 is watching")

  -- Client CutscenePlay ignores unsubscribed seat 1 even if room.cut is present
  local cp = CutscenePlay.new()
  local wire = game:CutsceneView(nil)
  CutscenePlay.update(cp, {}, wire, 1, function() error("unsubscribed seat must not report") end, 1)
  assertEq(CutscenePlay.isActive(cp), false, "unsubscribed client did not start cutscene playback")

  -- Subscribed seat 2 finishes -> consensus releases cleanly
  local okRep, status = game:CutsceneReport(2, id1, "done", 12.0, "net")
  assertTrue(okRep and status == "all_done", "seat 2 done releases consensus")
  assertEq(game:CutsceneBarrierActive(), false, "consensus inactive after all subscribers done")
end)

-- ============================================================================
-- 5. Adaptive Jitter Buffer Bounds + <=35ms Obstacle Clamp + 250ms Freeze (Acceptance #5)
-- ============================================================================
runTest("5a. Adaptive jitter buffer exact bounds (Localhost / WAN / Inter-region / Extreme clamp)", function()
  local view = View.new()
  view.adaptiveBuffer = true

  -- Localhost: 33.3 ms
  assertNear(View.targetBufferMs(view, 0.5, 0.3), 33.3, 1e-6, "Localhost 33.3ms")
  assertNear(View.targetBufferMs(view, 1.0, 0.5), 33.3, 1e-6, "Localhost upper boundary 33.3ms")

  -- WAN low-jitter floor: 66.7 ms
  assertNear(View.targetBufferMs(view, 40, 0), 66.7, 1e-6, "WAN floor 66.7ms")

  -- Regional WAN (sigma_j = 5..15 ms) -> 81.7..111.7 ms
  assertNear(View.targetBufferMs(view, 60, 5), 81.67, 0.05, "WAN sigma=5ms -> 81.7ms")
  assertNear(View.targetBufferMs(view, 60, 15), 111.67, 0.05, "WAN sigma=15ms -> 111.7ms")

  -- Inter-Region WAN (sigma_j = 20..40 ms) -> 126.7..186.7 ms
  assertNear(View.targetBufferMs(view, 180, 20), 126.67, 0.05, "Inter-region sigma=20ms -> 126.7ms")
  assertNear(View.targetBufferMs(view, 180, 40), 186.67, 0.05, "Inter-region sigma=40ms -> 186.7ms")

  -- Extreme jitter -> hard clamp 200.0 ms
  assertNear(View.targetBufferMs(view, 250, 80), 200.0, 1e-6, "Extreme jitter clamped at 200.0ms")
  assertNear(View.targetBufferMs(view, 500, 500), 200.0, 1e-6, "Huge jitter clamped at 200.0ms")

  -- Verify Play:updateNetworkMetrics wires identically into View
  local play = Play.new({}, { playerName = "P1", serverAddress = "10.0.0.5", playerPort = 19191 })
  assertNear(play:updateNetworkMetrics(0.4, 0.2), 33.3, 1e-6, "Play localhost 33.3ms")
  assertNear(play:updateNetworkMetrics(60, 10), 96.67, 0.05, "Play WAN sigma=10ms -> 96.7ms")
  assertNear(play:updateNetworkMetrics(200, 100), 200.0, 1e-6, "Play extreme clamp 200.0ms")
end)

runTest("5b. <= 35 ms obstacle-clamped extrapolation & > 250 ms stale snapshot puppet freeze", function()
  local blockedAt = function(x, y) return x >= 510 end
  local mockG
  mockG = {
    IsLocationBlocked = function(args) return blockedAt(args.X, args.Y) end,
    IdExists = function() return true end,
    Stop = function() end,
    Teleport = function(args) mockG.lastTp = { x = args.OffsetX, y = args.OffsetY } end,
    SetAngle = function() end,
    SetGoalAngle = function() end,
  }

  -- 1. Unblocked extrapolation clamped at 35 ms even when 120 ms requested
  local ent = { x = 100, y = 200, a = 0, vx = 400, vy = 0 }
  local ex, ey, ea, frozen = View.sampleExtrapolated(mockG, ent, 0.120, 120)
  assertEq(frozen, false, "not frozen at 120ms")
  assertNear(ex, 100 + 400 * 0.035, 1e-6, "extrapolation clamped to exactly 35ms (14.0u)")
  assertNear(ey, 200, 1e-6, "y unchanged")
  assertEq(ea, 0, "angle preserved")

  -- 2. Obstacle-clamped extrapolation: target x = 505 + 400 * 0.035 = 519 >= 510 (blocked) -> holds at 505
  local entNearWall = { x = 505, y = 200, a = 0, vx = 400, vy = 0 }
  local wx, wy, _, wFrozen = View.sampleExtrapolated(mockG, entNearWall, 0.035, 35)
  assertEq(wFrozen, false, "not frozen at 35ms")
  assertNear(wx, 505, 1e-6, "blocked target clamped to last safe x=505")
  assertNear(wy, 200, 1e-6, "y safe")

  -- 3. > 250 ms stale timeout: freezes pose immediately
  local fx, fy, _, isFrozen = View.sampleExtrapolated(mockG, ent, 0.035, 251)
  assertEq(isFrozen, true, "frozen past 250ms")
  assertNear(fx, 100, 1e-6, "frozen x does not advance")
  assertNear(fy, 200, 1e-6, "frozen y does not advance")

  -- 4. Puppet.freezeIfStale & Puppet.place hold pose when stale > 250 ms, then unfreeze on fresh snap
  local pState = Puppet.new()
  local p = { k = "1:1", c = "unit", n = "Shade", id = 7001, x = 100, y = 200, a = 0 }
  assertEq(Puppet.freezeIfStale(pState, mockG, p, 1260, 1000), true, "puppet frozen at 260ms stale")
  assertEq(p.frozen, true, "p.frozen == true")
  assertEq(pState.puppetsFrozen, 1, "puppetsFrozen counter incremented")
  mockG.lastTp = nil
  Puppet.place(pState, mockG, p, 300, 300, 90, false)
  assertEq(mockG.lastTp, nil, "frozen puppet refuses non-stepped movement")
  assertNear(p.x, 100, 1e-6, "puppet x stays frozen at 100")

  -- Fresh snapshot arrives (delta = 10ms <= 250ms) -> unfreezes and moves normally
  assertEq(Puppet.freezeIfStale(pState, mockG, p, 1270, 1260), false, "puppet unfrozen on fresh snapshot")
  Puppet.place(pState, mockG, p, 150, 210, 45, false)
  assertTrue(mockG.lastTp ~= nil and mockG.lastTp.x == 150 and mockG.lastTp.y == 210, "unfrozen puppet moves")
end)

-- ============================================================================
-- 6. WorldView D137 Full Observable DOFs & Pure Layer-3 Console/Status
-- ============================================================================
runTest("6. WorldView D137 observable DOFs (E-02/03/05, H-06/07/08/11, M-02/03, O-01..04) & clean Console/Status", function()
  local hero1 = {
    ObjectId = 40000,
    Name = "_PlayerUnit",
    Health = 80,
    MaxHealth = 100,
    Mana = 45,
    MaxMana = 60,
    HealthBuffer = 30,
    HitShields = 2,
    LastStands = {
      { Name = "ExtraChance", HealFraction = 0.4, HealAmount = 0, ManaFraction = 0.4, Icon = "ShouldBeStripped" },
    },
    MaxLastStands = 3,
    LastStandsUsed = 1,
    ActiveEffects = { RushWeaponInvulnerable = { stacks = 1, remainingSec = 0.2, modifier = 1 } },
  }
  local hero2 = { ObjectId = 40001, Name = "_PlayerUnit", Health = 0, MaxHealth = 100, IsDead = true }
  local elite = {
    ObjectId = 50001,
    Name = "GuardElite",
    Health = 220,
    MaxHealth = 300,
    HealthBuffer = 150,
    MaxHealthBuffer = 150,
    HitShields = 3,
    GripRemainingSec = 0.35,
    ActiveEffects = {
      AresStatus = { stacks = 2, remainingSec = 3.5, modifier = 1.2, isVulnerability = true, wasBlockedAtApply = false },
    },
  }
  local mockG = {
    _worldTime = 12.5,
    CurrentRun = {
      Hero = hero1,
      CurrentRoom = {
        Name = "F_Combat01",
        Flipped = true,
        Encounter = {
          Name = "GeneratedF",
          Spawns = { { Name = "GuardElite" }, { Name = "WretchAssassin" } },
        },
      },
    },
    ActiveEnemies = { [50001] = elite },
    LootObjects = { [60002] = { Name = "ZeusUpgrade", GodName = "Zeus", LootType = "Boon" } },
    MapState = {
      HealthBufferSources = { ArachneCostume = 20, HephTemp = 10 },
      TemporaryHealthBufferSources = { HephTemp = true },
      OfferedExitDoors = { [60001] = { Name = "DoorExit01", ReadyToUse = true, Room = { Name = "F_Combat02", ChosenRewardType = "Boon" } } },
      ActiveObstacles = {
        [60003] = { Name = "HealthFountainF", OnUsedFunctionName = "UseHealthFountain", HealFraction = 0.4 },
        [60004] = { Name = "LobAmmoPack", AmmoPack = true, OwnerSeat = 1, Vx = 120, Vy = -80, Vz = 200, PhysicsPhase = "ballistic" },
      },
    },
    IdExists = function() return true end,
    GetName = function(a) return "Obj" .. tostring(a.Id) end,
    GetLocation = function(a)
      if a.Id == 50001 then return { X = 400, Y = 300 } end
      return { X = 100, Y = 100 }
    end,
    GetZLocation = function(a) return a.Id == 60004 and 42 or 0 end,
    GetAngle = function() return 90 end,
    GetVelocity = function(a)
      if a.Id == 50001 then return { X = 180, Y = -60, Z = 10 } end
      if a.Id == 60004 then return { X = 120, Y = -80, Z = 200 } end
      return { X = 0, Y = 0, Z = 0 }
    end,
  }
  local sess = Session.new("serve", 2)
  Session.join(sess, "P1")
  Session.join(sess, "P2")
  local mockGame = {
    session = sess,
    SeatHero = function(_, s) return s == 1 and hero1 or hero2 end,
    StockSeat = function() return 1 end,
    ActiveRoom = function() return mockG.CurrentRun.CurrentRoom end,
    location = function() return 100, 200 end,
    InputStatus = function() return "ok" end,
    InputApplied = function() return 7 end,
    RepresentativeSeat = function() return 1 end,
    SaveGuardLine = function() return "saveGuard=ok" end,
  }
  local actors = {
    room = { id = 1, name = "F_Combat01", exitsUnlocked = true, encounter = { completed = false } },
    heroes = {
      { id = 40000, playerId = 1, kind = "_PlayerUnit", x = 100, y = 100, facing = 0, hp = 80, maxHp = 100, alive = true },
      { id = 40001, playerId = 2, kind = "_PlayerUnit", x = 120, y = 100, facing = 0, hp = 0, maxHp = 100, alive = false },
    },
    enemies = {
      { id = 50001, kind = "GuardElite", x = 400, y = 300, facing = 90, hp = 220, maxHp = 300, alive = true },
    },
    npcs = {},
  }

  -- 1. snap2 strictly passes Messages.validSnap2 and contains M-02/M-03 without visual intro/bnr/bgm
  local snap = WorldView.snapshot(mockGame, mockG, actors, 10, 2, { 0, 0 })
  assertTrue(Messages.validSnap2(snap), "WorldView.snapshot passes Messages.validSnap2")
  assertEq(snap.room.flipped, true, "snap2 room.flipped (M-02)")
  assertEq(snap.room.encounterName, "GeneratedF", "snap2 room.encounterName (M-03)")
  assertEq(#snap.room.encounterSpawns, 2, "snap2 room.encounterSpawns (M-03)")
  assertEq(snap.room.intro, nil, "no visual intro in snap2")
  assertEq(snap.room.bnr, nil, "no visual bnr in snap2")
  assertEq(snap.room.bgm, nil, "no visual bgm in snap2")

  -- 2. Full D137 observable DOF snapshot
  local obs = WorldView.readObservableDofs(mockGame, mockG, actors, 10, 2)
  assertEq(obs.room.flipped, true, "obs M-02 flipped")
  assertEq(obs.room.encounterName, "GeneratedF", "obs M-03 encounterName")
  assertEq(obs.enemies[1].vitals.healthBuffer, 150, "obs E-03 elite yellow armor")
  assertEq(obs.enemies[1].vitals.hitShields, 3, "obs E-03 elite blue hit shields")
  assertEq(obs.enemies[1].kinematics.vx, 180, "obs E-02 vx momentum")
  assertEq(obs.enemies[1].kinematics.vz, 10, "obs E-02 vz momentum")
  assertEq(obs.enemies[1].activeEffects.AresStatus.isVulnerability, true, "obs E-05 activeEffects")
  assertEq(obs.heroes[1].armorAndShields.currentArmor, 30, "obs H-06 hero armor")
  assertEq(obs.heroes[1].armorAndShields.tempSourceFlags.HephTemp, true, "obs H-06 temp armor source")
  assertEq(#obs.heroes[1].lastStands.stack, 1, "obs H-07 LastStands stack")
  assertEq(obs.heroes[1].lastStands.stack[1].Icon, nil, "obs H-07 visual Icon stripped")
  assertEq(obs.heroes[1].lifeState.status, "alive", "obs H-08 hero1 alive")
  assertEq(obs.heroes[2].lifeState.status, "hub_dead", "obs H-08 hero2 hub_dead")
  assertEq(obs.heroes[1].activeEffects.RushWeaponInvulnerable.stacks, 1, "obs H-11 hero activeEffects")
  local foundAmmo = nil
  for _, obj in ipairs(obs.objects) do
    if obj.identity.kind == "ammoPack" then foundAmmo = obj end
  end
  assertTrue(foundAmmo ~= nil, "obs O-01 ammoPack discovered")
  assertEq(foundAmmo.kinematics.vx, 120, "obs O-02 ammo horizontal vx")
  assertEq(foundAmmo.kinematics.vz, 200, "obs O-02 ammo vertical vz")
  assertEq(foundAmmo.kinematics.physicsPhase, "ballistic", "obs O-02 physicsPhase")
  assertEq(foundAmmo.metadata.ownerSeat, 1, "obs O-04 ownerSeat")

  -- 3. Console & Status clean Layer-3 V_diag
  local con = Console.new(sess)
  assertEq(Console.execute(con, "authlean status"), "ERR unknown command", "authlean command removed")
  assertTrue(Console.execute(con, "status"):find("^OK role=serve") ~= nil, "Console status works")
  local submitted
  local inReply = Console.execute(con, "input 1 0.5 -0.25 dash", {
    input = function(seat, sample) submitted = { seat = seat, sample = sample }; return true end,
  })
  assertEq(inReply, "OK input 1", "Console input parses without Actions/Input")
  assertNear(submitted.sample.moveX, 0.5, 1e-6, "parsed moveX")
  assertEq(submitted.sample.channels[1], "dash", "parsed semantic channel")

  modEnv.rom.game = mockG
  local report = StatusPart.methods.BodyReport(mockGame)
  assertTrue(report:find("bodies map=F_Combat01", 1, true) ~= nil, "Status BodyReport works without guest_input")
end)

-- ============================================================================
-- Summary
-- ============================================================================
local elapsed = os.clock() - t0
io.write(("\nD137 Layer-3 Visual Decoupling Suite: %d PASS, %d FAIL in %.4fs\n"):format(passed, failed, elapsed))
if failed > 0 then
  os.exit(1)
end
