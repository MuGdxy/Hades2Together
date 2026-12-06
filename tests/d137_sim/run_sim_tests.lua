-- tests/d137_sim/run_sim_tests.lua
-- D137 Layer-2 Offline Validation Harness — Comprehensive Pure-Lua Test Suite.
-- Runs cleanly in < 2s on texlua / lua / luajit without launching Hades2.exe.

local t0 = os.clock()

-- Ensure repository root is on package.path regardless of working directory
local scriptPath = debug and debug.getinfo and debug.getinfo(1, "S").source:gsub("^@", "") or ""
local repoRoot = scriptPath:gsub("[/\\]tests[/\\]d137_sim[/\\]run_sim_tests%.lua$", "")
if repoRoot == "" or repoRoot == scriptPath then
  repoRoot = "."
end
package.path = repoRoot .. "/?.lua;" .. repoRoot .. "/?/init.lua;" .. package.path

local SjsonLoader = require("src.sim.sjson_loader")
local ClockRng = require("src.sim.clock_rng")
local LeafEnv = require("src.sim.leaf_env")
local Lens = require("src.sim.lens")

local passed, failed = 0, 0
local failures = {}

local function assertEq(actual, expected, msg)
  if actual ~= expected then
    error(("%s: expected %s, got %s"):format(msg or "assertEq", tostring(expected), tostring(actual)), 2)
  end
end

local function assertNear(actual, expected, eps, msg)
  eps = eps or 1e-6
  if type(actual) ~= "number" or type(expected) ~= "number" or math.abs(actual - expected) > eps then
    error(("%s: expected %s (+/- %s), got %s"):format(msg or "assertNear", tostring(expected), tostring(eps), tostring(actual)), 2)
  end
end

local function assertTrue(cond, msg)
  if not cond then
    error(msg or "assertion failed", 2)
  end
end

local function runTest(name, fn)
  local ok, err = pcall(fn)
  if ok then
    passed = passed + 1
    io.write(("[PASS] %s\n"):format(name))
  else
    failed = failed + 1
    failures[#failures + 1] = { name = name, err = tostring(err) }
    io.write(("[FAIL] %s: %s\n"):format(name, tostring(err)))
  end
end

-- ============================================================================
-- 1. Leaf Three-Set Exact Identity & 35-Key Config Schema (Acceptance #1)
-- ============================================================================
runTest("1. Leaf sets exact identity (11 + 177 + 81 = 269) & 35-key CONFIG_SCHEMA", function()
  assertEq(#LeafEnv.LEAF1_NAMES, 11, "#LEAF1_NAMES")
  assertEq(#LeafEnv.LEAF2_NAMES, 177, "#LEAF2_NAMES")
  assertEq(#LeafEnv.LEAF3_NAMES, 81, "#LEAF3_NAMES")
  assertEq(#LeafEnv.LEAF1_NAMES + #LeafEnv.LEAF2_NAMES + #LeafEnv.LEAF3_NAMES, 269, "total Leaf count")

  local function countKeys(t)
    local n = 0
    for _ in pairs(t) do n = n + 1 end
    return n
  end
  assertEq(countKeys(LeafEnv.LEAF1_SET), 11, "unique LEAF1_SET")
  assertEq(countKeys(LeafEnv.LEAF2_SET), 177, "unique LEAF2_SET")
  assertEq(countKeys(LeafEnv.LEAF3_SET), 81, "unique LEAF3_SET")

  -- Pairwise disjoint checks
  for name in pairs(LeafEnv.LEAF1_SET) do
    assertTrue(not LeafEnv.LEAF2_SET[name], "LEAF1 & LEAF2 overlap: " .. name)
    assertTrue(not LeafEnv.LEAF3_SET[name], "LEAF1 & LEAF3 overlap: " .. name)
  end
  for name in pairs(LeafEnv.LEAF2_SET) do
    assertTrue(not LeafEnv.LEAF3_SET[name], "LEAF2 & LEAF3 overlap: " .. name)
  end

  -- Explicitly excluded Lua helpers / dead comment symbols must NOT appear
  for _, forbidden in ipairs({ "ReloadAmmo", "UpdateWeaponMana", "BlockEffect" }) do
    assertTrue(not LeafEnv.LEAF1_SET[forbidden], forbidden .. " must not be in LEAF1")
    assertTrue(not LeafEnv.LEAF2_SET[forbidden], forbidden .. " must not be in LEAF2")
    assertTrue(not LeafEnv.LEAF3_SET[forbidden], forbidden .. " must not be in LEAF3")
  end

  -- Every single one of the 269 primitives must be bound as a function on sim.env
  local sim = LeafEnv.create()
  for _, list in ipairs({ LeafEnv.LEAF1_NAMES, LeafEnv.LEAF2_NAMES, LeafEnv.LEAF3_NAMES }) do
    for i = 1, #list do
      local name = list[i]
      assertEq(type(sim.env[name]), "function", "env binding missing for " .. name)
    end
  end
  for _, forbidden in ipairs({ "ReloadAmmo", "UpdateWeaponMana", "BlockEffect" }) do
    assertEq(sim.env[forbidden], nil, forbidden .. " must not exist on env")
  end

  -- CONFIG_SCHEMA exact category partition: 2 + 6 + 14 + 13 = 35
  local counts = { leaf1_peripheral = 0, leaf2_combat = 0, leaf2_host_bool = 0, leaf2_ui_cache = 0 }
  local total = 0
  for key, meta in pairs(LeafEnv.CONFIG_SCHEMA) do
    assertTrue(counts[meta.category] ~= nil, "unexpected config category for " .. key)
    counts[meta.category] = counts[meta.category] + 1
    total = total + 1
    assertEq(type(meta.default), meta.type, "default type mismatch for " .. key)
  end
  assertEq(counts.leaf1_peripheral, 2, "leaf1_peripheral count")
  assertEq(counts.leaf2_combat, 6, "leaf2_combat count")
  assertEq(counts.leaf2_host_bool, 14, "leaf2_host_bool count")
  assertEq(counts.leaf2_ui_cache, 13, "leaf2_ui_cache count")
  assertEq(total, 35, "CONFIG_SCHEMA total count")
end)

-- ============================================================================
-- 2. Leaf-1 Out-of-Bounds Probe (Acceptance #2)
-- ============================================================================
runTest("2. Leaf-1 forbidden probe throws D137_LEAF1_FORBIDDEN on all 11 primitives in core T mode", function()
  local sim = LeafEnv.create({ allowLayer1 = false })
  local env = sim.env

  local directLeaf1 = {
    { "GetAutoLockId", { Id = 1 } },
    { "GetCursorScreenLocation", {} },
    { "GetCursorWorldLocation", {} },
    { "IsControlDown", { Name = "Attack1" } },
    { "NotifyOnControlPressed", { Names = { "Use" }, Notify = "N1" } },
    { "NotifyOnControlReleased", { Names = { "Attack2" }, Notify = "N2" } },
    { "NotifyOnInteract", { Notify = "N3" } },
    { "NotifyOnInteractOrControlPressed", { Notify = "N4" } },
    { "NotifyOnPlayerInput", { Notify = "N5" } },
    { "Rumble", { Fraction = 0.5 } },
  }
  for i = 1, #directLeaf1 do
    local name, arg = directLeaf1[i][1], directLeaf1[i][2]
    local ok, err = pcall(env[name], arg)
    assertTrue(not ok, name .. " should throw in core T mode")
    assertTrue(tostring(err):find("D137_LEAF1_FORBIDDEN", 1, true) ~= nil,
      name .. " error must include D137_LEAF1_FORBIDDEN, got: " .. tostring(err))
  end

  -- GetConfigOptionValue for peripheral keys UseMouse & SprintAutoHold MUST throw D137_LEAF1_FORBIDDEN
  for _, pkey in ipairs({ "UseMouse", "SprintAutoHold" }) do
    local ok, err = pcall(env.GetConfigOptionValue, { Name = pkey })
    assertTrue(not ok, "GetConfigOptionValue(" .. pkey .. ") should throw in core T mode")
    assertTrue(tostring(err):find("D137_LEAF1_FORBIDDEN", 1, true) ~= nil,
      pkey .. " error must include D137_LEAF1_FORBIDDEN, got: " .. tostring(err))
  end

  -- Layer-1 Phi/P_p test mode permits all 11 Leaf-1 calls cleanly
  local simL1 = LeafEnv.create({
    allowLayer1 = true,
    configOverrides = { UseMouse = true, SprintAutoHold = true },
    layer1Mocks = {
      controlsDown = { Attack1 = true },
      cursorWorldLocation = { X = 420, Y = 180 },
    },
  })
  assertEq(simL1.env.GetConfigOptionValue({ Name = "UseMouse" }), true, "allowLayer1 UseMouse")
  assertEq(simL1.env.GetConfigOptionValue({ Name = "SprintAutoHold" }), true, "allowLayer1 SprintAutoHold")
  assertEq(simL1.env.IsControlDown({ Name = "Attack1" }), true, "allowLayer1 IsControlDown")
  local pos = simL1.env.GetCursorWorldLocation({})
  assertEq(pos.X, 420, "allowLayer1 cursor X")
  assertEq(pos.Y, 180, "allowLayer1 cursor Y")
end)

-- ============================================================================
-- 3. Leaf-2 Counterfactual Pillar Regen + Rotation/Z/Physics + Layer-3 Strip (Acceptance #3)
-- ============================================================================
runTest("3. Leaf-2 counterfactual pillar regen prediction (Astra R3-02 / Fable R3-01) & Layer-3 strip invariance", function()
  local function runScenario(stripLayer3)
    local sim = LeafEnv.create({
      stripLayer3 = stripLayer3,
      animDurations = { PillarRegen = 1.0, PillarRegenFast = 0.5 },
    })
    local env = sim.env

    local pillarA = env.SpawnObstacle({ Name = "ElysiumPillar", OffsetX = 100, OffsetY = 0 })
    local pillarB = env.SpawnObstacle({ Name = "ElysiumPillar", OffsetX = 300, OffsetY = 0 })
    local hero = env.SpawnUnit({ Name = "_PlayerUnit", OffsetX = 0, OffsetY = 0 })

    -- Noisy Layer-3 calls that MUST have zero effect on Layer-2 world state
    env.CreateAnimation({ DestinationId = pillarA, Name = "VfxSpark" })
    env.PlaySound({ Name = "/SFX/Test", Id = pillarA })
    env.FocusCamera({ Fraction = 0.85 })
    env.ShakeScreen({ Distance = 10 })
    env.SetConfigOption({ Name = "UseOcclusion", Value = false })
    env.SetConfigOption({ Name = "FlipMapThings", Value = true })

    local wakeTicks = {}
    sim:onNotify("RegenPillarA", function(entry) wakeTicks.A = entry.tick end)
    sim:onNotify("RegenPillarB", function(entry) wakeTicks.B = entry.tick end)

    -- Tick 0: Pillar A starts PillarRegen (1.0s @ 1.0x speed -> finishes at tick 60)
    env.SetAnimation({ DestinationId = pillarA, Name = "PillarRegen" })

    -- Advance 15 ticks (now tick 15)
    sim:stepTicks(15)

    -- Tick 15: Pillar B starts PillarRegen at 2.0x speed (1.0s @ 2.0x -> 0.5s = 30 ticks -> finishes at tick 45)
    env.SetAnimation({ DestinationId = pillarB, Name = "PillarRegen" })
    env.SetAnimationSpeedMultiplier({ DestinationId = pillarB, PlaySpeed = 2.0 })

    -- Advance 5 ticks (now tick 20); both pillars register NotifyOnAnimationTimeRemaining on the SAME tick!
    sim:stepTicks(5)
    assertEq(sim.clock.tick, 20, "registration tick")
    env.NotifyOnAnimationTimeRemaining({ Id = pillarA, Animation = "PillarRegen", Remaining = 0, Notify = "RegenPillarA" })
    env.NotifyOnAnimationTimeRemaining({ Id = pillarB, Animation = "PillarRegen", Remaining = 0, Notify = "RegenPillarB" })

    -- Also test rotation, Z-location, and physics velocity
    env.SetAngle({ Id = hero, Angle = 0 })
    env.SetGoalAngle({ Id = hero, Angle = 90 })
    local rotTick
    sim:onNotify("HeroRotDone", function(entry) rotTick = entry.tick end)
    env.NotifyOnRotationComplete({ Id = hero, Notify = "HeroRotDone" })

    env.AdjustZLocation({ Id = hero, Distance = 60, Duration = 0.25 })
    env.ApplyForce({ Id = pillarA, Speed = 300, Angle = 0 })
    env.ApplyUpwardForce({ Id = pillarB, Speed = 200 })
    local speedA, vxA = env.GetVelocity({ Id = pillarA })
    assertNear(speedA, 300, 1e-4, "ApplyForce velocity magnitude")
    assertNear(vxA, 300, 1e-4, "ApplyForce vx")

    -- Step 5 ticks and verify ballistic upward lift before gravity lands pillarB
    sim:stepTicks(5)
    assertTrue(env.GetZLocation({ Id = pillarB }) > 0, "ApplyUpwardForce lifts pillarB into air")

    -- Step 45 more ticks (to tick 70)
    sim:stepTicks(45)

    assertEq(wakeTicks.B, 45, "Pillar B counterfactual wake tick (15 + 30 = 45)")
    assertEq(wakeTicks.A, 60, "Pillar A counterfactual wake tick (0 + 60 = 60)")
    assertTrue(wakeTicks.B ~= wakeTicks.A, "pillars must predict distinct wake ticks")
    assertTrue(rotTick ~= nil and rotTick >= 20, "NotifyOnRotationComplete must fire")
    assertNear(env.GetAngle({ Id = hero }), 90, 1e-4, "hero rotated to 90 deg")
    assertNear(env.GetZLocation({ Id = hero }), 60, 1e-4, "hero Z reached 60")
    assertNear(env.GetZLocation({ Id = pillarB }), 0, 1e-4, "pillarB landed under gravity")
    assertEq(sim.world.flipMapThings, true, "SetConfigOption(FlipMapThings) applied")

    return sim:snapshotWorld()
  end

  local worldFull = runScenario(false)
  local worldStripped = runScenario(true)
  assertTrue(Lens.deepEqual(worldFull, worldStripped),
    "stripping Layer 3 must yield bit-for-bit identical Layer-2 world evolution")

  -- Additional check: SwapAnimation + SetAnimationFrameTarget + StopAnimation
  local sim2 = LeafEnv.create({ animDurations = { ShortAnim = 0.25, LongAnim = 2.0 } })
  local u = sim2.env.SpawnUnit({ Name = "Dummy" })
  sim2.env.SwapAnimation({ DestinationId = u, Name = "LongAnim", DestinationName = "ShortAnim" })
  sim2.env.SetAnimation({ DestinationId = u, Name = "LongAnim" })
  local swappedWake
  sim2:onNotify("SwappedDone", function(e) swappedWake = e.tick end)
  sim2.env.NotifyOnAnimationTimeRemaining({ Id = u, Animation = "ShortAnim", Remaining = 0, Notify = "SwappedDone" })
  sim2:stepTicks(20)
  assertEq(swappedWake, 15, "SwapAnimation resolved to 0.25s = 15 ticks")

  sim2.env.SetAnimation({ DestinationId = u, Name = "LongAnim" })
  sim2.env.SetAnimationFrameTarget({ DestinationId = u, Fraction = 0.8, Instant = true })
  local ent = sim2:getEntity(u)
  assertNear(ent.anim.elapsed, 0.20, 1e-6, "SetAnimationFrameTarget Instant jumped to 80% of 0.25s")
  sim2.env.StopAnimation({ DestinationId = u })
  assertEq(ent.anim.active, false, "StopAnimation deactivated anim")
end)

-- ============================================================================
-- 4. Leaf-2 35-Key Config Oracle & Combat Multipliers (Acceptance #4)
-- ============================================================================
runTest("4. Leaf-2 35-key Config Oracle types & combat damage multipliers (Astra R4-02)", function()
  local simA = LeafEnv.create({
    configOverrides = {
      DamageMultiplier = 1.0,
      DamageTakenMultiplier = 1.0,
      EasyMode = false,
      EasyModeResistanceCap = 0.8,
    },
  })
  local simB = LeafEnv.create({
    configOverrides = {
      DamageMultiplier = 1.5,
      DamageTakenMultiplier = 2.0,
      EasyMode = true,
      EasyModeResistanceCap = 0.6,
    },
  })
  local simC = LeafEnv.create({
    configOverrides = {
      DamageMultiplier = 0.75,
      DamageTakenMultiplier = 2.0,
      EasyMode = true,
      EasyModeResistanceCap = 0.8,
    },
  })

  -- Astra R4-02 regressions: DebugEnemyCapOverride numeric comparison & GraphicsQualityPreset string enum
  local enemyCap = simA.env.GetConfigOptionValue({ Name = "DebugEnemyCapOverride" })
  assertEq(type(enemyCap), "number", "DebugEnemyCapOverride must be number")
  assertEq(enemyCap, 0, "DebugEnemyCapOverride default 0")
  assertEq(enemyCap > 0, false, "DebugEnemyCapOverride > 0 must not error")

  local preset = simA.env.GetConfigOptionValue({ Name = "GraphicsQualityPreset" })
  assertEq(preset, "GraphicsQualityPreset_High", "GraphicsQualityPreset exact string enum")
  assertTrue(preset ~= "GraphicsQualityPreset_Low", "GraphicsQualityPreset string compare")

  -- All 33 non-peripheral keys readable with zero errors and exact schema types
  for key, meta in pairs(LeafEnv.CONFIG_SCHEMA) do
    if not meta.leaf1 then
      local val = simA.env.GetConfigOptionValue({ Name = key })
      assertEq(type(val), meta.type, "runtime type for config key " .. key)
    end
  end

  -- Outgoing & incoming damage verification across distinct multiplier configs
  assertNear(simA:computeDamage({ baseDamage = 100, isHeroOutgoing = true }), 100.0, 1e-6, "simA outgoing")
  assertNear(simB:computeDamage({ baseDamage = 100, isHeroOutgoing = true }), 150.0, 1e-6, "simB outgoing 1.5x")
  assertNear(simC:computeDamage({ baseDamage = 100, isHeroOutgoing = true }), 75.0, 1e-6, "simC outgoing 0.75x")

  assertNear(simA:computeDamage({ baseDamage = 100, isHeroIncoming = true, easyModeLevel = 30 }), 100.0, 1e-6, "simA incoming (EasyMode=false)")
  -- EasyMode level 30 => raw resist 0.20 + 0.60 = 0.80, capped at 0.60 in simB => 100 * 2.0 * (1 - 0.60) = 80
  assertNear(simB:computeDamage({ baseDamage = 100, isHeroIncoming = true, easyModeLevel = 30 }), 80.0, 1e-6, "simB incoming capped 0.6")
  -- Same level 30 in simC with cap 0.80 => 100 * 2.0 * (1 - 0.80) = 40
  assertNear(simC:computeDamage({ baseDamage = 100, isHeroIncoming = true, easyModeLevel = 30 }), 40.0, 1e-6, "simC incoming capped 0.8")
  -- EasyMode level 5 => raw resist 0.30 (< cap 0.60) => 100 * 2.0 * (1 - 0.30) = 140
  assertNear(simB:computeDamage({ baseDamage = 100, isHeroIncoming = true, easyModeLevel = 5 }), 140.0, 1e-6, "simB incoming uncapped level 5")

  -- Slice 3 sanity: ProjectileProperty Add override on ProjectileDagger (15 vs 35)
  local hero1 = simA.env.SpawnUnit({ Name = "_PlayerUnit" })
  local hero2 = simA.env.SpawnUnit({ Name = "_PlayerUnit" })
  simA.env.SetProjectileProperty({
    WeaponName = "WeaponDagger",
    ProjectileName = "ProjectileDagger",
    DestinationId = hero2,
    Property = "Damage",
    Value = 20,
    ValueChangeType = "Add",
  })
  assertEq(simA.env.GetProjectileProperty({ Id = hero1, ProjectileName = "ProjectileDagger", Property = "Damage" }), 15, "no-hammer dagger dmg")
  assertEq(simA.env.GetProjectileProperty({ Id = hero2, ProjectileName = "ProjectileDagger", Property = "Damage" }), 35, "DaggerFinalHitTrait dmg")
end)

-- ============================================================================
-- 5. Dual-Clock (W-13), XH-03 Timer Scheduler & XH-01 PRNG Snapshot (Acceptance #5)
-- ============================================================================
runTest("5. Dual clock (0.35 slow vs 1.0 normal), XH-03 priority/cancel & PRNG 100-draw snapshot restore", function()
  -- 5a. Dual clock advancement & cooldown recovery under 0.35 slow-time vs 1.0 normal
  local sim = LeafEnv.create({ seed = 424242, timeScale = 0.35 })
  local cooldowns = {}
  -- Trigger two 1.0s cooldowns at t=0: one on worldTime (gameplay), one on worldTimeUnmodified
  assertTrue(sim.clock:checkCooldown(cooldowns, "cd_world", 1.0, false), "initial cd_world")
  assertTrue(sim.clock:checkCooldown(cooldowns, "cd_unmod", 1.0, true), "initial cd_unmod")

  -- Step 60 ticks (1.0s real time, 0.35s gameplay time)
  sim:stepTicks(60)
  assertNear(sim.env._worldTime, 0.35, 1e-6, "_worldTime at 60 ticks @ 0.35x")
  assertNear(sim.env._worldTimeUnmodified, 1.0, 1e-6, "_worldTimeUnmodified at 60 ticks")
  assertEq(sim.clock:checkCooldownNoTrigger(cooldowns, "cd_world", 1.0, false), false, "cd_world still cooling at 0.35s")
  assertEq(sim.clock:checkCooldownNoTrigger(cooldowns, "cd_unmod", 1.0, true), true, "cd_unmod ready at 1.0s unmodified")

  -- Snapshot at tick 60, then run forward to find exact tick when cd_world first unlocks
  local snapAt60 = sim.clock:snapshot()
  local cdCopy = Lens.deepCopy(cooldowns)
  local firstUnlockTickContinuous
  for _ = 1, 200 do
    sim:step()
    if sim.clock:checkCooldown(cooldowns, "cd_world", 1.0, false) then
      firstUnlockTickContinuous = sim.clock.tick
      break
    end
  end
  assertTrue(firstUnlockTickContinuous ~= nil, "cd_world must unlock under 0.35x slow")
  -- 1.0 / (0.35 / 60) = 171.428 -> tick 172!
  assertEq(firstUnlockTickContinuous, 172, "exact cd_world unlock tick under 0.35x slow")

  -- Restore cold snapshot into a brand-new LeafEnv and verify identical unlock tick
  local simRestored = LeafEnv.create({ seed = 999 })
  simRestored.clock:restore(snapAt60)
  simRestored.env._worldTime = simRestored.clock.worldTime
  simRestored.env._worldTimeUnmodified = simRestored.clock.worldTimeUnmodified
  local firstUnlockTickRestored
  for _ = 1, 200 do
    simRestored:step()
    if simRestored.clock:checkCooldown(cdCopy, "cd_world", 1.0, false) then
      firstUnlockTickRestored = simRestored.clock.tick
      break
    end
  end
  assertEq(firstUnlockTickRestored, firstUnlockTickContinuous, "restored cooldown unlock tick must match continuous")

  -- Switch to 1.0 normal speed and verify equal advancement
  local simNorm = LeafEnv.create({ seed = 777, timeScale = 1.0 })
  simNorm:stepTicks(60)
  assertNear(simNorm.env._worldTime, 1.0, 1e-6, "normal _worldTime")
  assertNear(simNorm.env._worldTimeUnmodified, 1.0, 1e-6, "normal _worldTimeUnmodified")

  -- 5b. XH-03 strict total ordering (expireTick, priority, timerId) & cancelToken
  local clk = ClockRng.new({ seed = 101, timeScale = 1.0 })
  local order = {}
  local tidA = clk:scheduleTimer({
    kind = "dot_tick", expireTick = 10, priority = 20, cancelToken = "group_x",
    callback = function(r) order[#order + 1] = "dot_p20_" .. r.timerId end,
  })
  local tidB = clk:scheduleTimer({
    kind = "frame_invuln_end", expireTick = 10, priority = 10,
    callback = function(r)
      order[#order + 1] = "invuln_p10_" .. r.timerId
      -- Cancel a lower-priority timer scheduled for the exact same tick!
      clk:cancelTimer("cancel_me")
    end,
  })
  clk:scheduleTimer({
    kind = "temp_armor_decay", expireTick = 10, priority = 30, cancelToken = "cancel_me",
    callback = function() order[#order + 1] = "SHOULD_NOT_FIRE" end,
  })
  local tidC = clk:scheduleTimer({
    kind = "boss_invuln_wait", expireTick = 10, priority = 20,
    callback = function(r) order[#order + 1] = "boss_p20_" .. r.timerId end,
  })
  clk:scheduleTimer({
    kind = "unlock_exits_delay", expireTick = 5, priority = 50,
    callback = function() order[#order + 1] = "exits_t5" end,
  })
  -- Also verify all remaining named XH-03 kinds are accepted & scheduled cleanly
  for _, kind in ipairs({
    "last_kill_window", "major_quest_protect", "familiar_guard_timescale",
    "restored_entrance_walk", "contract_exit_wait",
  }) do
    assertTrue(ClockRng.TIMER_KINDS[kind] == true, "TIMER_KINDS includes " .. kind)
    local id = clk:scheduleTimer({ kind = kind, delaySec = 0.5, cancelToken = "extra_kinds" })
    assertTrue(id > 0, "scheduled " .. kind)
  end
  assertEq(clk:cancelTimer("extra_kinds"), 5, "cancelToken cancels all 5 extra timers")

  clk:stepTicks(10)
  assertEq(table.concat(order, ","),
    ("exits_t5,invuln_p10_%d,dot_p20_%d,boss_p20_%d"):format(tidB, tidA, tidC),
    "XH-03 strict (expireTick, priority, timerId) ordering & same-tick cancelToken")

  -- 5c. PRNG snapshot & restore: 100 consecutive mixed draws (random, randomint, randomgaussian) bit-for-bit identical
  local rngSim = ClockRng.new({ seed = 20261206 })
  -- Advance 13 draws (including 1 gaussian to leave Box-Muller spare cached!)
  for _ = 1, 12 do rngSim:random(1) end
  local _ = rngSim:randomgaussian(1)
  local rngSnap = rngSim:snapshotRng()

  local seq1 = {}
  for i = 1, 100 do
    local mode = i % 3
    if mode == 1 then
      seq1[i] = rngSim:random(1)
    elseif mode == 2 then
      seq1[i] = rngSim:randomint(-1000, 1000, 1)
    else
      seq1[i] = rngSim:randomgaussian(1)
    end
  end

  -- Restore into a fresh ClockRng instance and verify all 100 draws match bit-for-bit
  local rngSim2 = ClockRng.new({ seed = 1 })
  rngSim2:restoreRng(rngSnap)
  for i = 1, 100 do
    local mode = i % 3
    local val
    if mode == 1 then
      val = rngSim2:random(1)
    elseif mode == 2 then
      val = rngSim2:randomint(-1000, 1000, 1)
    else
      val = rngSim2:randomgaussian(1)
    end
    assertEq(val, seq1[i], "PRNG draw #" .. tostring(i) .. " bit-exact match")
  end
end)

-- ============================================================================
-- 6. Lens Three Laws + Skull Ammo Idempotency + Atomic Rollback (Acceptance #6)
-- ============================================================================
runTest("6. Lens GetPut/PutGet/PutPut laws (4 domains), skull ammo idempotency & atomic rollback", function()
  -- 6a. Combat Hero Lens: laws + Lob ammo 5x restore idempotency + AddEffectBlock rollback + H-06 sourcesByKey
  local heroLens = Lens.domains.combatHero
  local uHero = {
    Health = 80, MaxHealth = 100,
    ReserveHealthSources = { Vow = 10 }, ReserveHealthExtra = 0,
    Mana = 60, MaxMana = 100,
    ReserveManaSources = {}, ManaDrainSources = {}, ManaRegenSources = { Apollo = 10 },
    HealthBuffer = 35,
    HealthBufferSources = { ArachneCostume = 20, TempShieldA = 15 },
    TempHealthBufferSources = { TempShieldA = true },
    HitShields = 1,
    Traits = { { name = "AphroditeWeaponBoon", rarity = "Rare", stackNum = 1 } },
    TraitDictionary = { AphroditeWeaponBoon = true },
    ActiveEffects = { RushWeaponInvulnerable = { stacks = 1, remainingSec = 0.25, modifier = 1.0 } },
    InvulnerableFlags = {}, PhasingFlags = {}, ImmuneToForceFlags = {},
    EffectBlockFlags = { HeroOnHitStun = true },
    Ammo = { WeaponLob = { current = 4, max = 4, inFlight = 0 } },
    DamageWindow = { currentAccum = 5, pendingDeducts = {}, frameInvulnTimerId = nil },
    -- Pure visual noise ignored by get() and preserved cleanly on u
    Appearance = { model = "Melinoe_Mesh" },
  }

  local qHero1 = heroLens.get(uHero)
  qHero1.healthState.health = 65
  qHero1.ammo.WeaponLob = { current = 5, max = 5, inFlight = 1 }
  local qHero2 = heroLens.get(uHero)
  qHero2.healthState.health = 90
  qHero2.ammo.WeaponLob = { current = 3, max = 5, inFlight = 0 }

  local invalidHeroQ = heroLens.get(uHero)
  invalidHeroQ.activeEffects.HeroOnHitStun = { stacks = 1, remainingSec = 0.5, modifier = 1.0 } -- blocked by EffectBlockFlags!

  local heroLawRes = Lens.verifyLaws(heroLens, {
    { name = "combat_hero_basic", u = uHero, q1 = qHero1, q2 = qHero2, invalidQ = invalidHeroQ },
  })
  assertTrue(heroLawRes.ok, "CombatHeroLens laws failed: " .. (heroLawRes.failures[1] and heroLawRes.failures[1].detail or ""))

  -- First apply(equip_lob_trait) adds +1 skull ammo ONCE; 5 consecutive restore() calls add ZERO extra skulls!
  local uAfterEquip, dqEquip, okEquip, errEquip = heroLens.apply(uHero, {
    op = "equip_lob_trait",
    weaponName = "WeaponLob",
    trait = { name = "LobAmmoTrait", rarity = "Epic", ammoBonus = 1 },
    removeManaRegenSource = "Apollo",
  })
  assertTrue(okEquip and errEquip == nil, "equip_lob_trait should succeed")
  assertEq(dqEquip.ammoAdded, 1, "first apply adds 1 skull")
  assertEq(uAfterEquip.Ammo.WeaponLob.max, 5, "max ammo is 5 after first equip")
  assertEq(uAfterEquip.Ammo.WeaponLob.current, 5, "current ammo is 5 after first equip")
  assertEq(uAfterEquip.ManaRegenSources.Apollo, nil, "one-shot mana regen removal executed in apply")

  local qAfterEquip = heroLens.get(uAfterEquip)
  local uCur = uAfterEquip
  for i = 1, 5 do
    local uNext, okR, errR = heroLens.restore(uCur, qAfterEquip)
    assertTrue(okR and errR == nil, "restore #" .. i .. " must succeed")
    assertEq(uNext.Ammo.WeaponLob.max, 5, "restore #" .. i .. " must keep max ammo == 5")
    assertEq(uNext.Ammo.WeaponLob.current, 5, "restore #" .. i .. " must keep current ammo == 5")
    uCur = uNext
  end

  -- Atomic failure rollback on AddEffectBlock rejection during apply & restore
  local uBlocked, _, okBlock = heroLens.apply(uCur, { op = "add_effect_block", effectName = "ChillEffect" })
  assertTrue(okBlock, "add_effect_block succeeds")
  local uSnapshotBeforeFail = Lens.deepCopy(uBlocked)
  local uAfterFailApply, dqFail, okFailApply, errFailApply = heroLens.apply(uBlocked, {
    op = "apply_effect", effectName = "ChillEffect", remainingSec = 3.0,
  })
  assertEq(okFailApply, false, "apply_effect on blocked effect must fail")
  assertTrue(dqFail == nil and errFailApply ~= nil, "failed apply returns nil dq & non-nil err")
  assertTrue(Lens.deepEqual(uAfterFailApply, uSnapshotBeforeFail), "failed apply must preserve u atomically")
  assertTrue(Lens.deepEqual(uBlocked, uSnapshotBeforeFail), "original u must have zero dirty writes")

  -- H-06 sourcesByKey sequential temp armor removal
  local uArm1, _, okA1 = heroLens.apply(uHero, { op = "add_armor_source", sourceId = "TempShieldB", amount = 25, isTemp = true })
  assertTrue(okA1 and uArm1.HealthBuffer == 60, "armor sum 20 + 15 + 25 = 60")
  local uArm2, _, okA2 = heroLens.apply(uArm1, { op = "remove_armor_source", sourceId = "TempShieldA" })
  assertTrue(okA2 and uArm2.HealthBuffer == 45, "after removing TempShieldA: 45")
  local uArm3, _, okA3 = heroLens.apply(uArm2, { op = "remove_armor_source", sourceId = "TempShieldB" })
  assertTrue(okA3 and uArm3.HealthBuffer == 20, "after removing TempShieldB: 20 remains from ArachneCostume")

  -- 6b. Enemy Lens (E-01/03/04/05/11)
  local enemyLens = Lens.domains.enemy
  local uEnemy = {
    EntityKey = 2001, TemplateName = "Guard", IsNpc = false, IsBoss = false,
    EncounterOwner = "main", RequiredKill = true, EliteAttributes = { Armored = true },
    Health = 200, MaxHealth = 200, HealthBuffer = 50, MaxHealthBuffer = 50, HitShields = 1, Alive = true,
    InvulnerableFlags = {}, UntargetableFlags = {}, EffectBlockFlags = { Stun = true },
    Charmed = false, AllowDodge = false,
    ActiveEffects = {
      Burn = { stacks = 2, remainingSec = 3.0, modifier = 1.0, isVulnerability = true, wasBlockedAtApply = false },
    },
    VulnerabilityEffects = { Burn = true },
    DamageModifiers = {
      incoming = {
        { templateId = "MoonBeamVuln", conditionRef = "ex_only", capturedParams = { mult = 1.5 } },
        { templateId = "CerberusTrap", conditionRef = "neutral_trap_only", capturedParams = { mult = 0.0 } },
      },
      outgoing = {},
    },
  }
  local qE1 = enemyLens.get(uEnemy); qE1.vitals.health = 120; qE1.identity.encounterOwner = "challenge"
  local qE2 = enemyLens.get(uEnemy); qE2.vitals.health = 80; qE2.identity.encounterOwner = "none"
  local badE = enemyLens.get(uEnemy); badE.identity.encounterOwner = "bogus_owner"
  local enemyLawRes = Lens.verifyLaws(enemyLens, {
    { name = "enemy_basic", u = uEnemy, q1 = qE1, q2 = qE2, invalidQ = badE },
  })
  assertTrue(enemyLawRes.ok, "EnemyLens laws failed")

  -- E-04 EffectBlock rollback on EnemyLens
  local uEBefore = Lens.deepCopy(uEnemy)
  local uEBlocked, _, okEB, errEB = enemyLens.apply(uEnemy, { op = "apply_effect", effectName = "Stun" })
  assertEq(okEB, false, "blocked enemy effect rejected")
  assertTrue(errEB ~= nil and Lens.deepEqual(uEBlocked, uEBefore), "enemy rollback atomic")

  -- 6c. Room Lens (M-02/03/04)
  local roomLens = Lens.domains.room
  local uRoom = {
    Flipped = true,
    Encounter = { Name = "GeneratedF" },
    ChallengeEncounter = { Name = "TimeChallengeF" },
    SpawnTemplates = { Guard = true, Wisp = true },
    MainEncounterRuntime = { inProgress = true, completed = false, currentWave = 2 },
    ChallengeEncounterRuntime = { inProgress = true, completed = false, currentWave = 1 },
    PendingSpawnQueue = {},
    ZoomFraction = 0.85, -- visual noise ignored by get()
  }
  local qR1 = roomLens.get(uRoom); qR1.flipped = false; qR1.encounters.main.currentWave = 3
  local qR2 = roomLens.get(uRoom); qR2.flipped = true; qR2.encounters.main.completed = true
  local badR = roomLens.get(uRoom); badR.encounterTemplates.mainEncounterName = ""
  local roomLawRes = Lens.verifyLaws(roomLens, {
    { name = "room_basic", u = uRoom, q1 = qR1, q2 = qR2, invalidQ = badR },
  })
  assertTrue(roomLawRes.ok, "RoomLens laws failed")

  -- 6d. Economy & Garden Lens (P-01, W-09 OutcomeKey preservation + insufficient funds rollback)
  local econLens = Lens.domains.economyGarden
  local uEcon = {
    Economy = {
      resources = { Money = 100, MetaCurrency = 50 },
      lifetimeGained = { Money = 100, MetaCurrency = 50 },
      lifetimeSpent = {},
      escrow = {},
      storeItemPins = { PinRecipeA = true },
      storeItemPinsPurchased = {},
    },
    Garden = {
      gardenPlots = {
        [5501] = { seedName = "SeedMystery", outcomeKey = "PlantFMoly", ticksRemaining = 3, readyForHarvest = false },
      },
      activeLitter = {},
    },
  }
  local qEc1 = econLens.get(uEcon)
  qEc1.gardenAndLitter.gardenPlots[5502] = { seedName = "SeedMystery", outcomeKey = "PlantGCattail", ticksRemaining = 5, readyForHarvest = false }
  local qEc2 = econLens.get(uEcon)
  qEc2.economy.resources.Money = 40
  local badEc = econLens.get(uEcon)
  badEc.gardenAndLitter.gardenPlots[5501].outcomeKey = "" -- missing OutcomeKey must fail atomically!
  local econLawRes = Lens.verifyLaws(econLens, {
    { name = "econ_garden_basic", u = uEcon, q1 = qEc1, q2 = qEc2, invalidQ = badEc },
  })
  assertTrue(econLawRes.ok, "EconomyGardenLens laws failed")

  -- Insufficient funds atomic rollback
  local uEconSnap = Lens.deepCopy(uEcon)
  local uOver, _, okOver, errOver = econLens.apply(uEcon, { op = "spend_resource", resource = "Money", amount = 999 })
  assertEq(okOver, false, "overspend rejected")
  assertTrue(errOver ~= nil and Lens.deepEqual(uOver, uEconSnap), "overspend atomic rollback")
end)

-- ============================================================================
-- 7. SJSON Loader: Parser, Inheritance, Fixtures & Optional Retail Spot-Check
-- ============================================================================
runTest("7. SJSON loader parses comments/BOM/InheritFrom/Slides, fixtures & built-in D137 constants", function()
  local loader = SjsonLoader.new()
  local blink = loader:getWeapon("WeaponBlink")
  assertEq(blink.WeaponRange, 320, "builtin WeaponBlink.WeaponRange")
  assertEq(blink.BlinkMaxRange, 450, "builtin WeaponBlink.BlinkMaxRange")
  assertEq(blink.Effects[1].Name, "RushWeaponInvulnerable", "builtin RushWeaponInvulnerable")
  assertEq(blink.Effects[1].DurationFrames, 16, "builtin DurationFrames=16")
  assertEq(blink.Effects[1].Cancelable, true, "builtin Cancelable=true")
  assertEq(loader:getUnit("_PlayerUnit").Speed, 540.0, "builtin _PlayerUnit.Speed=540")
  assertEq(loader:getProjectile("ProjectileDagger").Damage, 15, "builtin ProjectileDagger.Damage=15")

  -- Custom SJSON text with UTF-8 BOM, // and /* */ comments, optional commas, null, InheritFrom, Slides
  local sampleSjson = "\239\187\191{\n"
    .. "  // Weapon definitions\n"
    .. "  Weapons = [\n"
    .. "    { Name = \"BaseTestWep\" Cooldown = 0.25 ChargeFx = null }\n"
    .. "    { Name = \"ChildTestWep\" InheritFrom = \"BaseTestWep\" BlinkMaxRange = 450 }\n"
    .. "  ]\n"
    .. "  Animations = [\n"
    .. "    {\n"
    .. "      Name = \"SlideAnim\"\n"
    .. "      Slides = [\n"
    .. "        /* Frame 1 */ { DurationFrames = 4 }\n"
    .. "        { DurationFrames = 6 }\n"
    .. "        { DurationFrames = 2 }\n"
    .. "      ]\n"
    .. "    }\n"
    .. "  ]\n"
    .. "}\n"
  local parsed, perr = loader:loadText(sampleSjson)
  assertTrue(parsed ~= nil and perr == nil, "loadText should succeed: " .. tostring(perr))
  local child = loader:getWeapon("ChildTestWep")
  assertEq(child.Cooldown, 0.25, "InheritFrom inherited Cooldown")
  assertEq(child.BlinkMaxRange, 450, "ChildTestWep BlinkMaxRange")
  assertEq(child.ChargeFx, nil, "null maps to nil")
  assertNear(loader:getAnimationDurationSec("SlideAnim", 60), 12 / 60, 1e-6, "Slides sum = 12 frames / 60 fps")

  -- Fixture injection works cleanly without retail directory
  local customLoader = SjsonLoader.new({
    includeDefaults = false,
    fixtures = {
      weapons = { CustomDash = { BlinkMaxRange = 510 } },
      animations = { CustomRegen = { NumFrames = 90, PlaySpeed = 60 } },
    },
  })
  assertEq(customLoader:getWeapon("CustomDash").BlinkMaxRange, 510, "injected weapon fixture")
  assertNear(customLoader:getAnimationDurationSec("CustomRegen"), 1.5, 1e-6, "injected animation fixture")

  -- Bonus retail spot-check if local Steam install is present (does not fail when absent)
  local retailRoot = "C:/Program Files (x86)/Steam/steamapps/common/Hades II/Content/Game"
  local probe = io.open(retailRoot .. "/Weapons/PlayerWeapons.sjson", "rb")
  if probe then
    probe:close()
    local retailLoader = SjsonLoader.new({ contentRoot = retailRoot, includeDefaults = false })
    local rBlink, rErr = retailLoader:loadNamedFromFile("Weapons/PlayerWeapons.sjson", "weapons", "WeaponBlink")
    assertTrue(rBlink ~= nil and rErr == nil, "retail WeaponBlink parse failed: " .. tostring(rErr))
    assertEq(rBlink.WeaponRange, 320, "retail WeaponBlink.WeaponRange")
    assertEq(rBlink.BlinkMaxRange, 450, "retail WeaponBlink.BlinkMaxRange")
    assertEq(rBlink.Effects[1].DurationFrames, 16, "retail RushWeaponInvulnerable.DurationFrames")
    assertEq(rBlink.Effects[1].Cancelable, true, "retail RushWeaponInvulnerable.Cancelable")
  end
end)

-- ============================================================================
-- Summary
-- ============================================================================
local elapsed = os.clock() - t0
io.write(("\nD137 Offline Sim Suite: %d PASS, %d FAIL in %.4fs\n"):format(passed, failed, elapsed))
if failed > 0 then
  os.exit(1)
end
