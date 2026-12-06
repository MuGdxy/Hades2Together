-- tests/d137_layer1/run_layer1_tests.lua
-- D137 v0.2.0 Wave-2A Offline Verification Suite (Layer-1 Phi + Layer-2a Predictor P_p)
-- Run with: texlua tests/d137_layer1/run_layer1_tests.lua

package.path = "./?.lua;./?/init.lua;" .. package.path

-- Set up Hell2Modding-compatible global `import(...)` loader pointing to src/
local imported = {}
function _G.import(relPath)
  if imported[relPath] ~= nil then
    return imported[relPath]
  end
  local full = "src/" .. relPath
  local chunk, err = loadfile(full)
  if not chunk then
    error("import failed for " .. tostring(relPath) .. ": " .. tostring(err), 2)
  end
  local mod = chunk()
  imported[relPath] = mod
  return mod
end

local NetBudget = import("protocol/net_budget.lua")
local Messages = import("protocol/messages.lua")
local Phi = import("input/phi.lua")
local Predictor = import("client/predictor.lua")
local AiCompanion = import("client/ai_companion.lua")
local AgentBridge = import("client/agent_bridge.lua")
local HubLocal = import("client/hub_local.lua")
local Connection = import("client/connection.lua")
local InputRoute = import("hack/input_route.lua")
local SeatBind = import("hack/seat_bind.lua")
local LeafEnv = require("src.sim.leaf_env")

local passed, failed = 0, 0

local function assertTrue(cond, msg)
  if not cond then
    error("ASSERTION FAILED: " .. tostring(msg), 2)
  end
end

local function assertEq(actual, expected, msg)
  if actual ~= expected then
    error(string.format("ASSERTION FAILED (%s): expected %s, got %s",
      tostring(msg), tostring(expected), tostring(actual)), 2)
  end
end

local function assertNear(actual, expected, eps, msg)
  eps = eps or 1e-3
  if type(actual) ~= "number" or math.abs(actual - expected) > eps then
    error(string.format("ASSERTION FAILED (%s): expected %.6f +- %.6f, got %s",
      tostring(msg), expected, eps, tostring(actual)), 2)
  end
end

local function deepEqual(a, b, path)
  path = path or "$"
  if type(a) ~= type(b) then
    return false, string.format("%s type mismatch: %s vs %s", path, type(a), type(b))
  end
  if type(a) ~= "table" then
    if a ~= b then
      return false, string.format("%s value mismatch: %s vs %s", path, tostring(a), tostring(b))
    end
    return true
  end
  for k, va in pairs(a) do
    local ok, err = deepEqual(va, b[k], path .. "." .. tostring(k))
    if not ok then return false, err end
  end
  for k, vb in pairs(b) do
    if a[k] == nil then
      return false, string.format("%s.%s missing on left (right=%s)", path, tostring(k), tostring(vb))
    end
  end
  return true
end

local function assertNoForbiddenKeys(tbl, path)
  path = path or "$"
  if type(tbl) ~= "table" then return end
  for k, v in pairs(tbl) do
    if Phi.FORBIDDEN_INTENT_KEYS[k] then
      error("FORBIDDEN SOURCE/LEGACY KEY FOUND at " .. path .. "." .. tostring(k), 2)
    end
    if type(v) == "table" then
      assertNoForbiddenKeys(v, path .. "." .. tostring(k))
    end
  end
end

local function runTest(name, fn)
  local ok, err = pcall(fn)
  if ok then
    passed = passed + 1
    print("  [PASS] " .. name)
  else
    failed = failed + 1
    print("  [FAIL] " .. name .. " -> " .. tostring(err))
  end
end

-- ============================================================================
-- Test 1: 4-Source Exact Identity (Axiom A1, V-07) + Empty Source (∅)
-- ============================================================================
runTest("T1_4Source_ExactIdentity_AxiomA1", function()
  local adKbm = Phi.newAdapter()
  local adPad = Phi.newAdapter()
  local adAi = Phi.newAdapter()
  local adCli = Phi.newAdapter()

  local function mkPred()
    return Predictor.new({
      seat = 2,
      seatGen = 1,
      roomInst = 7,
      tpEpoch = 0,
      x = 100,
      y = 200,
      angle = 0,
      weaponName = "WeaponStaffSwing",
      specialWeapon = "WeaponStaffBall",
      castWeapon = "WeaponCast",
      hexWeapon = "WeaponSpellLaser",
    })
  end

  local pKbm, pPad, pAi, pCli = mkPred(), mkPred(), mkPred(), mkPred()
  local dt = NetBudget.SIM_DT

  -- Step 1: Move pure east (+1, 0) + aim 0 deg
  -- Step 2: Dash east (aim 0 deg)
  -- Step 3: Attack primary fire (aim 45 deg, move 0)
  -- Step 4: Hold cast + move north (0, -1)
  -- Step 5: Release cast + interact
  -- Step 6: Neutral stop
  local cliLines = {
    "1 0 none 0.1 0",
    "1 0 dash 0.1 0",
    "0 0 attack 0.1 45",
    "0 -1 release,cast 0.1 90",
    "0 0 interact 0.1 90",
    "0 0 none 0.1 90",
  }

  local kbmInputs = {
    { keys = { right = true }, cursorWorld = { x = 300, y = 200 }, useEdges = true },
    { keys = { right = true, dash = true }, cursorWorld = { x = 300, y = 200 }, useEdges = true },
    { keys = { attack = true }, cursorWorld = { x = 200, y = 100 }, useEdges = true },
    { keys = { up = true, cast = true }, cursorWorld = { x = 100, y = 0 }, useEdges = true },
    { keys = { interact = true }, cursorWorld = { x = 100, y = 0 }, useEdges = true },
    { keys = {}, cursorWorld = { x = 100, y = 0 }, useEdges = true },
  }

  local padInputs = {
    { leftX = 1, leftY = 0, rightX = 1, rightY = 0, controls = {}, useEdges = true },
    { leftX = 1, leftY = 0, rightX = 1, rightY = 0, controls = { dash = true }, useEdges = true },
    { leftX = 0, leftY = 0, rightX = 1, rightY = -1, controls = { attack = true }, useEdges = true },
    { leftX = 0, leftY = -1, rightX = 0, rightY = -1, controls = { cast = true }, useEdges = true },
    { leftX = 0, leftY = 0, rightX = 0, rightY = -1, controls = { interact = true }, useEdges = true },
    { leftX = 0, leftY = 0, rightX = 0, rightY = -1, controls = {}, useEdges = true },
  }

  local aiInputs = {
    { move = { x = 1, y = 0 }, aimAngle = 0 },
    { move = { x = 1, y = 0 }, aimAngle = 0, actions = { { kind = "dash" } } },
    { move = { x = 0, y = 0 }, aimAngle = 45, actions = { { kind = "attack_fire", slot = "primary", weaponName = "WeaponStaffSwing" } } },
    { move = { x = 0, y = -1 }, aimAngle = 90, actions = { { kind = "attack_release", slot = "primary", weaponName = "WeaponStaffSwing" }, { kind = "attack_fire", slot = "cast", weaponName = "WeaponCast" } }, holds = { cast = true } },
    { move = { x = 0, y = 0 }, aimAngle = 90, actions = { { kind = "interact", interactKind = "use" } }, holds = { cast = false, use = true } },
    { move = { x = 0, y = 0 }, aimAngle = 90 },
  }

  local ctx = {
    heroPos = { x = 100, y = 200 },
    primaryWeapon = "WeaponStaffSwing",
    specialWeapon = "WeaponStaffBall",
    castWeapon = "WeaponCast",
    hexWeapon = "WeaponSpellLaser",
  }

  local outKbm, outPad, outAi, outCli = {}, {}, {}, {}

  for s = 1, #cliLines do
    -- Keep cursor-derived angle aligned with exact heroPos for KB+M step 3 (45 deg from current pose)
    if s == 3 then
      ctx.heroPos = { x = pKbm.x, y = pKbm.y }
      kbmInputs[3].cursorWorld = { x = pKbm.x + 100, y = pKbm.y - 100 }
    elseif s >= 4 then
      ctx.heroPos = { x = pKbm.x, y = pKbm.y }
      kbmInputs[s].cursorWorld = { x = pKbm.x, y = pKbm.y - 100 }
    else
      ctx.heroPos = { x = pKbm.x, y = pKbm.y }
      kbmInputs[s].cursorWorld = { x = pKbm.x + 200, y = pKbm.y }
    end

    local seg, err = Phi.parseCliSegmentLine(cliLines[s])
    assertTrue(seg ~= nil, "parseCliSegmentLine failed at step " .. s .. ": " .. tostring(err))

    local iKbm = Phi.fromKeyboardMouse(adKbm, kbmInputs[s], ctx)
    local iPad = Phi.fromGamepad(adPad, padInputs[s], ctx)
    local iAi = Phi.fromAi(adAi, aiInputs[s], ctx)
    local iCli = Phi.fromCli(adCli, seg, ctx)

    -- Note: KB+M sets aimPoint from cursorWorld while Pad/AI/CLI do not set aimPoint;
    -- compare both full canonical Intent (ignoring optional cursor aimPoint) AND full Predictor wire outputs!
    for label, intent in pairs({ kbm = iKbm, pad = iPad, ai = iAi, cli = iCli }) do
      local valid, vErr = Phi.validateIntent(intent)
      assertTrue(valid, label .. " intent invalid: " .. tostring(vErr))
      assertNoForbiddenKeys(intent, label .. ".step" .. s)
    end

    local rKbm = pKbm:step(iKbm, dt)
    local rPad = pPad:step(iPad, dt)
    local rAi = pAi:step(iAi, dt)
    local rCli = pCli:step(iCli, dt)

    local ok1, e1 = deepEqual(rKbm.routed, rPad.routed, "step" .. s .. ".kbm_vs_pad")
    assertTrue(ok1, e1)
    local ok2, e2 = deepEqual(rKbm.routed, rAi.routed, "step" .. s .. ".kbm_vs_ai")
    assertTrue(ok2, e2)
    local ok3, e3 = deepEqual(rKbm.routed, rCli.routed, "step" .. s .. ".kbm_vs_cli")
    assertTrue(ok3, e3)

    for _, item in ipairs(rKbm.routed) do
      assertTrue(Messages.validateD137(item.msg), "validateD137 failed on " .. tostring(item.msg.t))
      assertEq(item.lane, Messages.D137_LANE[item.msg.t], "lane mismatch for " .. tostring(item.msg.t))
      assertNoForbiddenKeys(item.msg, "wire." .. tostring(item.msg.t))
      outKbm[#outKbm + 1] = item
    end
    for _, item in ipairs(rPad.routed) do outPad[#outPad + 1] = item end
    for _, item in ipairs(rAi.routed) do outAi[#outAi + 1] = item end
    for _, item in ipairs(rCli.routed) do outCli[#outCli + 1] = item end
  end

  assertTrue(#outKbm >= 10, "expected >=10 routed boundary messages across 6 steps, got " .. #outKbm)
  local okAll1, eAll1 = deepEqual(outKbm, outPad, "all.kbm_vs_pad")
  local okAll2, eAll2 = deepEqual(outKbm, outAi, "all.kbm_vs_ai")
  local okAll3, eAll3 = deepEqual(outKbm, outCli, "all.kbm_vs_cli")
  assertTrue(okAll1, eAll1)
  assertTrue(okAll2, eAll2)
  assertTrue(okAll3, eAll3)

  -- Also verify empty source (∅)
  local emptyIntent = Phi.fromNone()
  local okEmpty = Phi.validateIntent(emptyIntent)
  assertTrue(okEmpty, "empty intent must validate")
  local pNone = mkPred()
  local rNone = pNone:step(emptyIntent, dt)
  assertEq(rNone.pose.mode, "idle", "empty source produces idle pose")
  assertEq(rNone.pose.x, 100, "empty source stays at x=100")
end)

-- ============================================================================
-- Test 2: 74 Leaf-1 Hooks & Strict Leaf-1 Containment (V-08, allowLayer1=false)
-- ============================================================================
runTest("T2_74Leaf1Hooks_And_Leaf1ForbiddenContainment", function()
  -- 11/11 Leaf-1 primitives match Wave-1B LeafEnv.LEAF1_NAMES
  assertEq(#Phi.LEAF1_PRIMITIVES, #LeafEnv.LEAF1_NAMES, "Leaf-1 primitive count must be 11")
  local leafSet = {}
  for _, name in ipairs(LeafEnv.LEAF1_NAMES) do leafSet[name] = true end
  for _, name in ipairs(Phi.LEAF1_PRIMITIVES) do
    assertTrue(leafSet[name], "Phi.LEAF1_PRIMITIVES missing in LeafEnv: " .. tostring(name))
  end

  -- 74 retail Leaf-1 control hooks sum exact
  local hookSum = 0
  for _, grp in ipairs(Phi.LEAF1_HOOK_COVERAGE) do
    hookSum = hookSum + grp.count
  end
  assertEq(hookSum, 74, "Phi.LEAF1_HOOK_COVERAGE must sum to exact 74")

  -- Phi.sampleHardware runs cleanly inside allowLayer1=true LeafEnv
  local simL1 = LeafEnv.create({
    allowLayer1 = true,
    configOverrides = { UseMouse = true, SprintAutoHold = true },
    layer1Mocks = {
      controlsDown = {
        Right = true,
        Attack2 = true,
      },
      cursorWorldLocation = { X = 300, Y = 100 },
      GetAutoLockId = function()
        return 42
      end,
    },
  })
  local adapter = Phi.newAdapter()
  local sampled = Phi.sampleHardware(adapter, simL1.env, { x = 100, y = 100 }, {
    heroId = 10,
    primaryWeapon = "WeaponStaffSwing",
  })
  assertTrue(Phi.validateIntent(sampled), "sampleHardware output must be valid canonical Intent")
  assertNoForbiddenKeys(sampled, "sampleHardware")
  assertEq(sampled.move.x, 1, "sampled move.x=1")
  assertEq(sampled.aimAngle, 0, "sampled cursor aim=0 deg")
  assertEq(sampled.actions[1] and sampled.actions[1].kind, "attack_fire", "sampled Attack2 -> attack_fire")
  assertTrue(simL1.stats.leaf1Calls > 0, "Phi.sampleHardware legitimately exercised Leaf-1 in Layer 1")

  -- Predictor runs STRICTLY inside allowLayer1=false LeafEnv with a wall at x in [120, 200]
  local simL2 = LeafEnv.create({
    allowLayer1 = false,
    blockedZones = {
      { minX = 120, maxX = 200, minY = -500, maxY = 500 },
    },
  })

  -- Confirm Leaf-1 really throws D137_LEAF1_FORBIDDEN on simL2
  local okForbidden, errForbidden = pcall(simL2.env.IsControlDown, { Name = "Attack2" })
  assertTrue(not okForbidden and tostring(errForbidden):find("D137_LEAF1_FORBIDDEN", 1, true) ~= nil,
    "LeafEnv(allowLayer1=false) must throw D137_LEAF1_FORBIDDEN")
  simL2.stats.leaf1Calls = 0

  -- Test all 4 sources walking & dashing into the wall using Predictor + simL2
  local function runAgainstWall(intentBuilder)
    local pred = Predictor.new({
      seat = 1,
      x = 80,
      y = 0,
      leafEnv = simL2,
    })
    for stepIdx = 1, 15 do
      local intent = intentBuilder(stepIdx)
      pred:step(intent, NetBudget.SIM_DT)
    end
    -- Try dashing straight through wall [120, 200]
    pred:step(Phi.fromAi(Phi.newAdapter(), { move = { x = 1, y = 0 }, actions = { { kind = "dash" } } }), NetBudget.SIM_DT)
    return pred.x, pred.y
  end

  local xK, yK = runAgainstWall(function() return Phi.fromKeyboardMouse(Phi.newAdapter(), { keys = { right = true }, useEdges = false }) end)
  local xP, yP = runAgainstWall(function() return Phi.fromGamepad(Phi.newAdapter(), { leftStick = { x = 1, y = 0 }, useEdges = false }) end)
  local xA, yA = runAgainstWall(function() return Phi.fromAi(Phi.newAdapter(), { move = { x = 1, y = 0 } }) end)
  local xC, yC = runAgainstWall(function() return Phi.fromCli(Phi.newAdapter(), { moveX = 1, moveY = 0, tokens = {} }) end)

  assertEq(simL2.stats.leaf1Calls, 0, "Predictor MUST invoke 0 Leaf-1 calls in Layer 2")
  assertTrue(simL2.stats.leaf2Calls > 0, "Predictor must invoke Leaf-2 IsLocationBlocked")
  assertTrue(xK < 120 and xP < 120 and xA < 120 and xC < 120, "Zero wall-clipping across all 4 sources")
  assertEq(xK, xP, "KB+M and Gamepad wall stop identical")
  assertEq(xK, xA, "KB+M and AI wall stop identical")
  assertEq(xK, xC, "KB+M and CLI wall stop identical")
  assertEq(yK, yA, "Y coordinate identical")
end)

-- ============================================================================
-- Test 3: SprintAutoHold Cross-Device Normalization (Astra R5-03 / Slice 5)
-- ============================================================================
runTest("T3_SprintAutoHold_CrossDeviceNormalization_R5_03", function()
  local adAuto = Phi.newAdapter({ sprintAutoHold = true })
  local adManual = Phi.newAdapter({ sprintAutoHold = false })

  local pAuto = Predictor.new({ seat = 1, x = 0, y = 0 })
  local pManual = Predictor.new({ seat = 1, x = 0, y = 0 })

  -- Both start dash
  local iDashAuto = Phi.fromKeyboardMouse(adAuto, { keys = { right = true, dash = true }, useEdges = true })
  local iDashMan = Phi.fromGamepad(adManual, { leftX = 1, leftY = 0, controls = { dash = true }, useEdges = true })
  pAuto:step(iDashAuto, NetBudget.SIM_DT)
  pManual:step(iDashMan, NetBudget.SIM_DT)

  -- Blink finishes: Auto user released dash key (still holding move); Manual user kept holding dash button
  local iEndAuto = Phi.fromKeyboardMouse(adAuto, { keys = { right = true, dash = false }, blinkEnded = true, useEdges = true })
  local iEndMan = Phi.fromGamepad(adManual, { leftX = 1, leftY = 0, controls = { dash = true }, blinkEnded = true, useEdges = true })
  assertNoForbiddenKeys(iEndAuto, "sprintAuto")
  assertNoForbiddenKeys(iEndMan, "sprintManual")

  local rAuto = pAuto:step(iEndAuto, NetBudget.SIM_DT)
  local rMan = pManual:step(iEndMan, NetBudget.SIM_DT)

  assertEq(rAuto.pose.mode, "sprint", "AutoHold adapter enters sprint mode")
  assertEq(rMan.pose.mode, "sprint", "ManualHold adapter enters sprint mode")
  assertNear(rAuto.pose.vx, NetBudget.HERO_BASE_SPEED * 1.25, 0.01, "AutoHold sprint vx=675")
  assertNear(rMan.pose.vx, NetBudget.HERO_BASE_SPEED * 1.25, 0.01, "ManualHold sprint vx=675")
  assertEq(rAuto.pose.x, rMan.pose.x, "Both devices advance to exact same sprint x")

  local function findEvent(events, tName)
    for _, ev in ipairs(events) do
      if ev.t == tName then return ev end
    end
    return nil
  end
  local leAuto = findEvent(rAuto.events, "E_ATK_LOCOMOTION_END")
  local leMan = findEvent(rMan.events, "E_ATK_LOCOMOTION_END")
  assertTrue(leAuto and leAuto.continueSprint == true and leAuto.canceled == false, "Auto E_ATK_LOCOMOTION_END continueSprint")
  assertTrue(leMan and leMan.continueSprint == true and leMan.canceled == false, "Manual E_ATK_LOCOMOTION_END continueSprint")

  local hAuto = findEvent(rAuto.events, "E_HOLD")
  local hMan = findEvent(rMan.events, "E_HOLD")
  assertTrue(hAuto and hAuto.channel == "sprint" and hAuto.pressed == true and hAuto.reason == "auto_continue", "Auto E_HOLD reason=auto_continue")
  assertTrue(hMan and hMan.channel == "sprint" and hMan.pressed == true and hMan.reason == "manual", "Manual E_HOLD reason=manual")

  -- Cancel sprint on both (stop moving / release dash)
  local iStopAuto = Phi.fromKeyboardMouse(adAuto, { keys = {}, useEdges = true })
  local iStopMan = Phi.fromGamepad(adManual, { leftX = 0, leftY = 0, controls = {}, useEdges = true })
  local rStopAuto = pAuto:step(iStopAuto, NetBudget.SIM_DT)
  local rStopMan = pManual:step(iStopMan, NetBudget.SIM_DT)
  assertEq(rStopAuto.pose.mode, "idle", "Auto stops sprinting -> idle")
  assertEq(rStopMan.pose.mode, "idle", "Manual stops sprinting -> idle")
  local hStopA = findEvent(rStopAuto.events, "E_HOLD")
  local hStopM = findEvent(rStopMan.events, "E_HOLD")
  assertTrue(hStopA and hStopA.channel == "sprint" and hStopA.pressed == false, "Auto emits E_HOLD(sprint, false)")
  assertTrue(hStopM and hStopM.channel == "sprint" and hStopM.pressed == false, "Manual emits E_HOLD(sprint, false)")
end)

-- ============================================================================
-- Test 4: Dynamic Displacement Envelope (450u Blink + 1100 u/s E_HERO_FORCE)
--         & 16-Frame Cancelable Dash Invulnerability
-- ============================================================================
runTest("T4_DynamicEnvelope_HeroForce_And_16FrameCancelableDash", function()
  -- 1. Legal 450u blink allowed (NetBudget.BLINK_MAX_RANGE = 450)
  local okBlink = Predictor.validatePoseDisplacement(
    { x = 0, y = 0 }, { x = 450, y = 0, mode = "blink" }, NetBudget.SIM_DT, { isBlink = true })
  assertTrue(okBlink, "450u blink must pass dynamic envelope")

  -- 2. H-10 scaled blink (1.25x -> 560u) allowed
  local okScaled = Predictor.validatePoseDisplacement(
    { x = 0, y = 0 }, { x = 560, y = 0, mode = "blink" }, NetBudget.SIM_DT, { isBlink = true, blinkRangeMul = 1.25 })
  assertTrue(okScaled, "H-10 scaled 560u blink must pass envelope")

  -- 3. Polyphemus 1100 u/s E_HERO_FORCE knockback allowed (and Predictor integrates it cleanly)
  local pred = Predictor.new({ seat = 1, x = 0, y = 0 })
  local forceMsg = Messages.eHeroForce(pred:makeEnv(), {
    forceId = 77,
    vx = 1100,
    vy = 0,
    vz = 0,
    impulse = 1100,
    durationSec = 0.20,
    sourceKey = 999,
  })
  assertTrue(pred:applyHeroForce(forceMsg), "applyHeroForce must accept valid E_HERO_FORCE")
  local prevX = pred.x
  local rForce = pred:step(Phi.empty(), NetBudget.SIM_DT)
  assertEq(rForce.pose.mode, "knockback", "E_HERO_FORCE sets mode=knockback")
  local okForce = Predictor.validatePoseDisplacement(
    { x = prevX, y = 0 }, rForce.pose, NetBudget.SIM_DT, { activeForces = { { vx = 1100, vy = 0, impulse = 1100 } } })
  assertTrue(okForce, "1100 u/s E_HERO_FORCE knockback must pass dynamic envelope")

  -- 4. Illegal 900u single-frame walk jump rejected
  local okCheat = Predictor.validatePoseDisplacement(
    { x = 0, y = 0 }, { x = 900, y = 0, mode = "walk" }, NetBudget.SIM_DT, {})
  assertTrue(not okCheat, "Illegal 900u walk jump must be rejected")

  -- 5. Teleport reconciliation (H-02 tpEpoch)
  assertTrue(pred:reconcileTeleport({ x = 500, y = 600, angle = 90 }, 1), "tpEpoch=1 accepted")
  assertEq(pred.x, 500, "reconciled x=500")
  assertEq(pred.tpEpoch, 1, "tpEpoch updated to 1")
  assertTrue(not pred:reconcileTeleport({ x = 0, y = 0 }, 1), "stale tpEpoch=1 ignored")

  -- 6. 16-frame dash invulnerability (uncanceled vs canceled)
  local pUnc = Predictor.new({ seat = 1, x = 0, y = 0 })
  pUnc:step(Phi.fromAi(Phi.newAdapter(), { move = { x = 1, y = 0 }, actions = { { kind = "dash" } } }), NetBudget.SIM_DT)
  assertTrue(pUnc:isInvulnerable(), "Dash frame 1 is invulnerable")
  local hDodged, reason = pUnc:reportHurt({ sourceKey = 501, sourceActionSeq = 10, weaponName = "EnemySwipe" })
  assertEq(hDodged, nil, "Hurt suppressed during dash iframe")
  assertEq(reason, "dodged_iframe", "Suppression reason is dodged_iframe")

  -- Step 15 more frames (frames 2..16 = 15 decrements, 250ms < 266.7ms): frame 16 still invulnerable
  for _ = 1, 15 do pUnc:step(Phi.empty(), NetBudget.SIM_DT) end
  assertTrue(pUnc:isInvulnerable(), "Frame 16 still inside 16-frame iframe window")

  -- Step 1 more frame (frame 17 = 16 decrements = 266.67ms): iframes expired cleanly
  pUnc:step(Phi.empty(), NetBudget.SIM_DT)
  assertTrue(not pUnc:isInvulnerable(), "Frame 17 iframes expired")
  local hLanded = pUnc:reportHurt({ sourceKey = 501, sourceActionSeq = 11, weaponName = "EnemySwipe" })
  assertTrue(hLanded ~= nil and hLanded.t == "E_HURT", "Hurt lands after 16-frame dash expires")

  -- Now test Cancelable=true: attack_fire on frame 4 immediately truncates iframes
  local pCan = Predictor.new({ seat = 1, x = 0, y = 0 })
  pCan:step(Phi.fromAi(Phi.newAdapter(), { move = { x = 1, y = 0 }, actions = { { kind = "dash" } } }), NetBudget.SIM_DT)
  for _ = 1, 2 do pCan:step(Phi.empty(), NetBudget.SIM_DT) end
  assertTrue(pCan:isInvulnerable(), "Still invulnerable on frame 3")
  local rCancel = pCan:step(Phi.fromAi(Phi.newAdapter(), { actions = { { kind = "attack_fire", slot = "primary" } } }), NetBudget.SIM_DT)
  assertTrue(not pCan:isInvulnerable(), "Cancelable=true dash attack immediately truncates iframes")
  local sawLocEnd = false
  for _, ev in ipairs(rCancel.events) do
    if ev.t == "E_ATK_LOCOMOTION_END" and ev.canceled == true then sawLocEnd = true end
  end
  assertTrue(sawLocEnd, "Dash cancel emits E_ATK_LOCOMOTION_END(canceled=true)")
  local hAfterCancel = pCan:reportHurt({ sourceKey = 501, sourceActionSeq = 12, weaponName = "EnemySwipe" })
  assertTrue(hAfterCancel ~= nil and hAfterCancel.t == "E_HURT", "Hurt lands immediately after dash cancel")
end)

-- ============================================================================
-- Test 5: Torch Dual-Entry Early Powershot (Astra R2-11)
-- ============================================================================
runTest("T5_TorchDualEntry_EarlyWindow_SeparatedFromFire_R2_11", function()
  local pred = Predictor.new({ seat = 1, x = 0, y = 0, weaponName = "WeaponTorch" })

  -- Entry 1: Blink / Dash opens E_ATK_EARLY_WINDOW(triggerKind="blink")
  local rBlink = pred:step(Phi.fromAi(Phi.newAdapter(), {
    move = { x = 1, y = 0 },
    actions = { { kind = "dash" } },
  }), NetBudget.SIM_DT)
  local sawBlinkWin = false
  for _, ev in ipairs(rBlink.events) do
    if ev.t == "E_ATK_EARLY_WINDOW" and ev.triggerKind == "blink" and ev.weaponName == "WeaponTorch" then
      sawBlinkWin = true
    end
  end
  assertTrue(sawBlinkWin, "Torch dash must emit E_ATK_EARLY_WINDOW(triggerKind='blink')")

  -- Entry 2: Release opens E_ATK_EARLY_WINDOW(triggerKind="release") with ZERO E_ATK_FIRE
  local rRel = pred:step(Phi.fromAi(Phi.newAdapter(), {
    actions = { { kind = "attack_release", slot = "primary", weaponName = "WeaponTorch" } },
  }), NetBudget.SIM_DT)
  local sawRelease, sawRelWin, sawFire = false, false, false
  for _, ev in ipairs(rRel.events) do
    if ev.t == "E_ATK_RELEASE" and ev.weaponName == "WeaponTorch" then sawRelease = true end
    if ev.t == "E_ATK_EARLY_WINDOW" and ev.triggerKind == "release" and ev.weaponName == "WeaponTorch" then sawRelWin = true end
    if ev.t == "E_ATK_FIRE" then sawFire = true end
  end
  assertTrue(sawRelease, "Torch release must emit E_ATK_RELEASE")
  assertTrue(sawRelWin, "Torch release must emit E_ATK_EARLY_WINDOW(triggerKind='release')")
  assertTrue(not sawFire, "Torch release MUST NOT emit spurious E_ATK_FIRE")
end)

-- ============================================================================
-- Test 6: Dagger WeaponDagger5 / WeaponDaggerBlink Local BLINK Prediction (§2.3)
-- ============================================================================
runTest("T6_WeaponDagger5_LocalBlinkPrediction", function()
  local pred = Predictor.new({
    seat = 1,
    x = 0,
    y = 0,
    weaponName = "WeaponDagger5",
    backstabDistance = 95,
  })
  pred:syncTargets({
    { id = 401, x = 250, y = 0, a = 180 },
  })

  local rFire = pred:step(Phi.fromAi(Phi.newAdapter(), {
    aimAngle = 0,
    markedTargetKeys = { 401 },
    actions = { { kind = "attack_fire", weaponName = "WeaponDagger5", markedTargetKeys = { 401 } } },
  }), NetBudget.SIM_DT)

  -- Local pose immediately predicted behind target: 250 + 95 = 345, facing back toward target (180 deg)
  assertNear(pred.x, 345, 0.1, "WeaponDagger5 predicted backstab landing x=345")
  assertNear(pred.y, 0, 0.1, "WeaponDagger5 predicted backstab landing y=0")
  assertNear(pred.angle, 180, 0.1, "WeaponDagger5 facing back at target (180 deg)")

  local fireEv = nil
  for _, ev in ipairs(rFire.events) do
    if ev.t == "E_ATK_FIRE" then fireEv = ev end
  end
  assertTrue(fireEv ~= nil, "E_ATK_FIRE emitted for WeaponDagger5")
  assertTrue(fireEv.blinkLandingPose ~= nil, "E_ATK_FIRE carries blinkLandingPose")
  assertNear(fireEv.blinkLandingPose.x, 345, 0.1, "blinkLandingPose.x == 345")
  assertEq(fireEv.markedTargetKeys and fireEv.markedTargetKeys[1], 401, "markedTargetKeys preserved")

  -- Wall clipping check on WeaponDagger5 blink
  local simWall = LeafEnv.create({
    allowLayer1 = false,
    blockedZones = { { minX = 300, maxX = 400, minY = -200, maxY = 200 } },
  })
  local predW = Predictor.new({ seat = 1, x = 0, y = 0, weaponName = "WeaponDagger5", backstabDistance = 95, leafEnv = simWall })
  predW:syncTargets({ { id = 401, x = 250, y = 0 } })
  predW:step(Phi.fromAi(Phi.newAdapter(), {
    actions = { { kind = "attack_fire", weaponName = "WeaponDagger5", markedTargetKeys = { 401 } } },
  }), NetBudget.SIM_DT)
  assertTrue(predW.x < 300, "WeaponDagger5 blink clips cleanly before wall")
  assertEq(simWall.stats.leaf1Calls, 0, "Zero Leaf-1 calls during WeaponDagger5 wall check")
end)

-- ============================================================================
-- Test 7: Market Trade E_HUB_CLAIM Bypassing Retail Hover (Astra R5-02)
-- ============================================================================
runTest("T7_MarketTrade_HubClaim_BypassesHover_R5_02", function()
  local ad = Phi.newAdapter()
  local pred = Predictor.new({ seat = 2, x = 0, y = 0 })

  assertTrue(Phi.selectMarketItem(ad, "MetaCardPointsCommon", 3), "selectMarketItem succeeds")
  for _, mode in ipairs({ "buy", "sell_one", "sell_all" }) do
    local msg, lane = HubLocal.marketTradeClaim(ad, pred, mode)
    assertTrue(msg ~= nil, "marketTradeClaim succeeded for mode=" .. mode)
    assertEq(msg.t, "E_HUB_CLAIM", "message type is E_HUB_CLAIM")
    assertEq(lane, NetBudget.LANE_EVENT, "E_HUB_CLAIM routes on Lane 0")
    assertEq(msg.payload.kind, "market_trade", "payload.kind == market_trade")
    assertEq(msg.payload.mode, mode, "payload.mode matches " .. mode)
    assertEq(msg.payload.itemKey, "MetaCardPointsCommon", "payload.itemKey from Phi adapter")
    assertEq(msg.payload.slotIdx, 3, "payload.slotIdx from Phi adapter")
    assertTrue(Messages.validateD137(msg), "market_trade E_HUB_CLAIM validates")
  end
end)

-- ============================================================================
-- Test 8: Bilateral E_HIT / E_HURT + E_SEAT_UPLINK + Module Integrations
-- ============================================================================
runTest("T8_BilateralHitHurt_Uplink_And_ModuleIntegrations", function()
  local pred = Predictor.new({ seat = 2, x = 10, y = 20, weaponName = "WeaponStaffSwing" })
  pred:syncTargets({ { id = 801, x = 110, y = 20 } })

  -- Fire StaffSwing -> reportHit with full triggerArgs
  pred:step(Phi.fromAi(Phi.newAdapter(), { actions = { { kind = "attack_fire", weaponName = "WeaponStaffSwing" } } }), NetBudget.SIM_DT)
  local hitMsg, hitLane = pred:reportHit({
    targetKey = 801,
    sourceProjectile = "ProjectileStaffSwing1",
    projectileVolley = 1,
    chargeMul = 1.5,
    effectArgs = { effectName = "BurnEffect", isVulnerability = false, modifier = 1.0, durationSec = 4.0, backstab = false },
  })
  assertTrue(hitMsg ~= nil and hitMsg.t == "E_HIT", "E_HIT emitted")
  assertEq(hitLane, NetBudget.LANE_EVENT, "E_HIT on Lane 0")
  assertEq(hitMsg.attackId, pred.lastFireActionId, "E_HIT bound 1:1 to E_ATK_FIRE.actionId")
  assertEq(hitMsg.sourceProjectile, "ProjectileStaffSwing1", "E_HIT carries sourceProjectile")
  assertEq(hitMsg.projectileVolley, 1, "E_HIT carries projectileVolley")
  assertNear(hitMsg.distanceSquared, 10000, 1, "E_HIT computes distanceSquared=100^2")
  assertEq(hitMsg.chargeMul, 1.5, "E_HIT carries chargeMul")
  assertEq(hitMsg.damage, nil, "E_HIT never carries client final damage")

  -- Reject authority-owned persistent weapons (WeaponLob, WeaponCast)
  local rej1, err1 = pred:reportHit({ targetKey = 801, weaponName = "WeaponLob" })
  assertEq(rej1, nil, "WeaponLob E_HIT rejected")
  assertEq(err1, "authority_owned_persistent_field", "WeaponLob rejection reason")
  local rej2, err2 = pred:reportHit({ targetKey = 801, weaponName = "WeaponCast" })
  assertEq(rej2, nil, "WeaponCast E_HIT rejected")
  assertEq(err2, "authority_owned_persistent_field", "WeaponCast rejection reason")

  -- Bilateral E_HURT monotonic hurtId + shared sourceActionSeq
  local h1, h1Lane = pred:reportHurt({ sourceKey = 801, sourceActionSeq = 42, weaponName = "EnemyClaw" })
  local h2 = pred:reportHurt({ sourceKey = 801, sourceActionSeq = 43, weaponName = "EnemyClaw" })
  assertTrue(h1 and h2, "Both E_HURT emitted")
  assertEq(h1Lane, NetBudget.LANE_EVENT, "E_HURT on Lane 0")
  assertEq(h1.hurtId, 1, "hurtId monotonic #1")
  assertEq(h2.hurtId, 2, "hurtId monotonic #2")
  assertEq(h1.sourceActionSeq, 42, "sourceActionSeq preserved")

  -- E_SEAT_UPLINK (closed discriminated union SeatUplinkPatch)
  local upMsg, upLane = pred:emitSeatUplink({ kind = "loadout", weapon = "WeaponTorch", aspect = "TorchDetonateAspect" })
  assertTrue(upMsg and upMsg.t == "E_SEAT_UPLINK" and upLane == NetBudget.LANE_EVENT, "E_SEAT_UPLINK emitted on Lane 0")

  -- AiCompanion produces zero-source-tag canonical Intent
  local ai = AiCompanion.new()
  local snap = {
    room = { combat = true, name = "F_Combat01" },
    ents = {
      { c = "hero", s = 1, x = 0, y = 0, a = 0, hp = 100, mhp = 100 },
      { c = "hero", s = 2, x = 100, y = 0, a = 0, hp = 100, mhp = 100 },
      { c = "unit", k = 900, x = 220, y = 0, hp = 50, mhp = 50 },
    },
  }
  local aiIntent = ai:step(snap, 2, 1.0)
  assertTrue(Phi.validateIntent(aiIntent), "AiCompanion:step emits valid canonical Intent")
  assertNoForbiddenKeys(aiIntent, "AiCompanion")

  -- AgentBridge parses semantic CLI script & produces valid canonical Intent
  local bridge, bErr = AgentBridge.new({ dir = "d137_layer1_test_bridge" })
  assertTrue(bridge ~= nil, "AgentBridge.new succeeds: " .. tostring(bErr))
  local parsed, pErr = AgentBridge.parseInputCommand("101\n1.0 0.0 attack,dash 0.35 45\n")
  assertTrue(parsed ~= nil, "AgentBridge parses semantic CLI script: " .. tostring(pErr))
  bridge.segments = parsed.segments
  bridge.segmentIndex = 1
  bridge.segmentAt = 10.0
  bridge.segmentFresh = true
  local cliIntent = bridge:sample(10.05)
  assertTrue(Phi.validateIntent(cliIntent), "AgentBridge:sample emits valid canonical Intent")
  assertNoForbiddenKeys(cliIntent, "AgentBridge")

  -- InputRoute.blockIntent strips controls cleanly under lock
  local lockedIntent = InputRoute.blockIntent(cliIntent, { block = true })
  assertEq(lockedIntent.move.x, 0, "blockIntent zeroes move.x")
  assertEq(#lockedIntent.actions, 0, "blockIntent clears actions")

  -- Connection:sendBoundary validates & queues D137 boundary messages
  local sentFrames = {}
  local mockClient = setmetatable({
    playerId = 2,
    seq = 0,
    transport = {
      send = function(_, kind, msg)
        sentFrames[#sentFrames + 1] = { kind = kind, msg = msg }
        return true
      end,
      flush = function() return true end,
    },
  }, { __index = Connection })
  local okSend, sendErr = mockClient:sendBoundary(hitMsg)
  assertTrue(okSend == true, "Connection:sendBoundary sends validated E_HIT: " .. tostring(sendErr))
  assertEq(#sentFrames, 1, "1 boundary frame transmitted")
  assertEq(sentFrames[1].kind, "E_HIT", "Transmitted frame kind is E_HIT")

  -- SeatBind pad-less Wave-1C 6-param h2t_guest_owner signature verification
  local ownerCalls = {}
  local roomObj = { Name = "F_Combat01" }
  local hostHero = { ObjectId = 40000 }
  _G.rom = {
    data = {
      h2t_guest_owner = function(...)
        ownerCalls[#ownerCalls + 1] = { n = select("#", ...), ... }
        return { id = 40001, epoch = 1, publication = 1, status = "ready" }
      end,
      h2t_guest_capacity = function() return 4 end,
      h2t_guest_actor = function() return nil end,
    },
    game = {
      CurrentRun = { CurrentRoom = roomObj, Hero = hostHero },
      SessionState = { MapLoads = 1 },
      SessionMapState = { DeferredObstacleInitializationFinished = true },
    },
  }
  local Session = import("protocol/session.lua")
  local sess = Session.new("serve", 4)
  Session.join(sess, "Host", 1, 1.0)
  Session.join(sess, "Guest", 2, 1.0)
  local mockGame = {
    session = sess,
    StockSeat = function() return 1 end,
    StockHero = function() return hostHero end,
    SeatWorld = function() return roomObj, hostHero, 1, _G.rom.game.CurrentRun end,
    ActiveRoom = function() return roomObj end,
    LoadedRoom = function() return { room = roomObj, generation = 1, name = "F_Combat01" } end,
    GuestSpawnPoint = function() return 55000 end,
    EnsureGuestActor = function() return true end,
    EquipGuestWeapon = function() return "ok" end,
    HeroId = function() return 40000 end,
  }
  for k, v in pairs(SeatBind.methods) do
    if mockGame[k] == nil then mockGame[k] = v end
  end
  mockGame:UpdateGuestSeats()
  assertEq(#ownerCalls, 1, "SeatBind called h2t_guest_owner once for seat 2")
  assertEq(ownerCalls[1].n, 6, "Wave-1C pad-less h2t_guest_owner takes EXACTLY 6 args (no connection)")
  assertEq(ownerCalls[1][1], 40000, "1st arg is hostId=40000")
  assertEq(ownerCalls[1][2], 1, "2nd arg is epoch=1")
  assertEq(ownerCalls[1][3], 55000, "3rd arg is pointId=55000")
  assertEq(ownerCalls[1][4], true, "4th arg is retain=true")
  assertEq(ownerCalls[1][5], 2, "5th arg is seat=2")
  assertEq(ownerCalls[1][6], false, "6th arg is reserve=false")
  _G.rom = nil
end)

-- ============================================================================
-- Test 9: 7 Deleted Legacy Modules Absent & Forbidden Key Rejection
-- ============================================================================
runTest("T9_7DeletedLegacyModules_And_ForbiddenKeyRejection", function()
  local deleted = {
    "src/protocol/actions.lua",
    "src/client/input.lua",
    "src/client/local_seat.lua",
    "src/authority/input_edges.lua",
    "src/hack/host_input.lua",
    "src/hack/guest_input.lua",
    "src/hack/aim.lua",
  }
  for _, path in ipairs(deleted) do
    local f = io.open(path, "rb")
    if f then
      f:close()
      error("Deleted legacy file STILL EXISTS: " .. path)
    end
  end

  local badKeys = { "source", "device", "aiLocked", "needsLocalPad", "humanNative", "buttons", "Attack2", "sprintAutoHold", "useMouse" }
  for _, k in ipairs(badKeys) do
    local bad = Phi.empty()
    bad[k] = true
    local ok, err = Phi.validateIntent(bad)
    assertTrue(not ok, "validateIntent must reject forbidden key: " .. k .. " (err=" .. tostring(err) .. ")")
  end
end)

-- ============================================================================
-- Test 10: Syntax Audit of All 21 Created/Modified Lua Files
-- ============================================================================
runTest("T10_LuaSyntaxAudit_All21Files", function()
  local files = {
    "src/input/phi.lua",
    "src/client/predictor.lua",
    "src/client/own_seat.lua",
    "src/client/guest.lua",
    "src/client/ai_companion.lua",
    "src/client/agent_bridge.lua",
    "src/client/connection.lua",
    "src/client/hub_local.lua",
    "src/hack/input_route.lua",
    "src/hack/seat_bind.lua",
    "src/hack/seat_nav.lua",
    "src/hack/seat_use.lua",
    "src/protocol/messages.lua",
    "src/protocol/bin_wire.lua",
    "tools/testpkg/own_input.lua",
    "tools/testpkg/authority.lua",
    "tools/testpkg/init.lua",
    "tools/testpkg/seatnav.lua",
    "tools/dual/aim.lua",
    "tools/dual/authority-probe.lua",
    "tools/dual/guest-probe.lua",
  }
  for _, f in ipairs(files) do
    local chunk, err = loadfile(f)
    assertTrue(chunk ~= nil, "Lua syntax error in " .. f .. ": " .. tostring(err))
  end
  assertEq(#files, 21, "Checked all 21 created/modified Lua files")
end)

print(string.format("d137_layer1_tests: %d passed, %d failed", passed, failed))
if failed > 0 then
  os.exit(1)
end
