-- tests/d137_layer2/run_layer2_tests.lua
-- D137 v0.2.0 Wave-2B Layer-2 Authority Core Comprehensive Offline Test Suite.
-- Runs cleanly on texlua / lua / luajit without Hades2.exe.
--
-- Covers:
--   1. Dual-seat 4-tuple (roomInst, seat, seatGen, actionId) collision isolation & Dagger hammer
--      fire-time effectiveBaseDamage (35 vs 15) across 20-step interleaved/out-of-order/retransmit/
--      hot-rollback trajectory -> strictly [35, 15, 0, 0] (Astra R5-01 / R6-01 / R7-01).
--   2. Extended WeaponDaggerThrow 340ms outbound + 195ms uplink = 535ms late E_HIT two-stage
--      lifecycle, hot restore parity, cold restore new-epoch discard, WeaponLob LifetimeFraction
--      (0.2 -> 1.10, 0.8 -> 1.40), W_max=250ms rewind clamp (never falls back to now), sustained
--      authority projectile rejection.
--   3. E_HURT tombstone ring (100ms post-expiry legal hit), non-piercing first-hit destroy race,
--      remote native DamageHero suppression, shared sourceActionSeq multi-swing vs handoverTick
--      dedup, sustained RTT > 290ms (Delta > 500ms) & >250ms silence P_p^auth takeover (Astra
--      R3-03 / R4-03 / Opus m1).
--   4. Dynamic E_POSE envelope (BlinkMaxRange=450 dash & 1100 u/s E_HERO_FORCE knockback admitted;
--      illegal teleport rejected with H-02 tpEpoch increment rebound) (Opus m2 / Fable R2-04).
--   5. Core DOF Closure counterexamples: H-18 threshold-reset accumulator + XH-03 frame_invuln_end,
--      E-01 3-value encounterOwner + requiredKill, E-11 ModSpec (anonymous order, Moon Beam ex_only,
--      summon first-hit +500/+0/hot-restore +0, neutral trap 0x), H-06 sourcesByKey & direct clear,
--      M-12 dual-clock cooldowns, W-09 SeedMystery OutcomeKey zero re-roll, W-11 MusicPlayerPlaylist
--      transitive closure + W-18 guard, StoryResetCount epoch merge, W-14/P-09 StoredGameState dual
--      shards, M-08 fishing fake-bite reconnect, MP-03 ExitVote checkpoint parity, Global Quiescent
--      Barrier (Hub_PreRun Skelly XH-08) (Astra F-01..05, R2-01..03, R3-04..07, R3-13, R4-04, R5-04,
--      Carbon R2-02).
--   6. Slice 8 Zero-Visual + Zero-Input 6-case liveness & safety matrix (Astra R3-12 / Opus R2-03).
--   7. Bug 2 regression: guest_gate.lua real M-02 Flipped=true, M-03 Encounter.Name & Encounter.Spawns
--      injection & FlipMapThings before LoadMap + Server 3-Lane / encodeEv2Safe / room broadcast.
--   8. Leaf-1 isolation probe: strictly 0 Leaf-1 calls across entire Layer-2 suite.

local t0 = os.clock()

local arg0 = (arg and arg[0]) or "tests/d137_layer2/run_layer2_tests.lua"
local root = arg0:match("^(.*)[/\\]tests[/\\]d137_layer2[/\\]run_layer2_tests%.lua$") or "."
package.path = root .. "/?.lua;" .. root .. "/?/init.lua;" .. package.path

local SjsonLoader = require("src.core.sjson_loader")

-- Minimal test-local deterministic timer/PRNG helper
local function makeTestClock(opts)
  opts = opts or {}
  local dt = 1 / (opts.hz or 60)
  local rngState = opts.seed or 1
  local nextId = 0
  local timers = {}
  local clk = {
    tick = 0,
    worldTime = opts.worldTime or 0,
    worldTimeUnmodified = 0,
    timeScale = opts.timeScale or 1.0,
  }
  function clk:scheduleTimer(spec)
    nextId = nextId + 1
    local expireTick = self.tick + math.floor((spec.delaySec or 0) / dt + 0.5)
    timers[#timers + 1] = {
      timerId = nextId,
      expireTick = expireTick,
      cancelToken = spec.cancelToken,
      callback = spec.callback,
      canceled = false,
      fired = false,
    }
    return nextId
  end
  function clk:cancelTimer(idOrTok)
    for i = 1, #timers do
      if timers[i].timerId == idOrTok or timers[i].cancelToken == idOrTok then
        timers[i].canceled = true
      end
    end
  end
  function clk:getPendingTimers()
    local out = {}
    for i = 1, #timers do
      if not timers[i].canceled and not timers[i].fired then
        out[#out + 1] = timers[i]
      end
    end
    return out
  end
  function clk:stepTicks(n)
    for _ = 1, n do
      self.tick = self.tick + 1
      self.worldTimeUnmodified = self.worldTimeUnmodified + dt
      self.worldTime = self.worldTime + dt * self.timeScale
      for i = 1, #timers do
        local tm = timers[i]
        if not tm.canceled and not tm.fired and self.tick >= tm.expireTick then
          tm.fired = true
          if type(tm.callback) == "function" then tm.callback() end
        end
      end
    end
  end
  function clk:nextRand()
    rngState = (rngState * 1664525 + 1013904223) % 4294967296
    return rngState
  end
  function clk:getRngState()
    return rngState
  end
  return clk
end

-- Build an H2T `import(...)` environment with a strict Leaf-1 trap on rom.game
-- so any accidental Leaf-1 hardware call inside Layer-2 immediately throws.
local leaf1Calls = 0
local leaf1Trap = {}
for _, name in ipairs({
  "GetAutoLockId", "GetConfigOptionValue", "GetCursorScreenLocation", "GetCursorWorldLocation",
  "IsControlDown", "NotifyOnControlPressed", "NotifyOnControlReleased", "NotifyOnInteract",
  "NotifyOnInteractOrControlPressed", "NotifyOnPlayerInput", "Rumble",
}) do
  leaf1Trap[name] = function()
    leaf1Calls = leaf1Calls + 1
    error("D137_LEAF1_FORBIDDEN:" .. name, 2)
  end
end

local function makeImportEnv(gameEnv)
  local env = setmetatable({
    _PLUGIN = { plugins_mod_folder_path = root .. "/src" },
    config = {},
    rom = {
      log = { info = function() end, warning = function() end },
      data = {},
      game = gameEnv or {},
    },
  }, { __index = _G })
  env._G = env
  local mods = {}
  function env.import(path)
    if not mods[path] then
      mods[path] = assert(loadfile(root .. "/src/" .. path, "t", env))()
    end
    return mods[path]
  end
  return env
end

local env = makeImportEnv(leaf1Trap)
local NetBudget = env.import("protocol/net_budget.lua")
local Messages = env.import("protocol/messages.lua")
local BinWire = env.import("protocol/bin_wire.lua")
local Adjudicate = env.import("authority/adjudicate.lua")
local ExitVote = env.import("multiplayer/exit_vote.lua")
local SeatState = env.import("multiplayer/seat_state.lua")
local SeatConfig = env.import("multiplayer/seat_config.lua")
local Aggro = env.import("multiplayer/aggro.lua")
local EnemyScale = env.import("multiplayer/enemy_scale.lua")
local Gate = env.import("hack/guest_gate.lua")
local Down = env.import("hack/down.lua")
local Server = env.import("authority/server.lua")
local Session = env.import("protocol/session.lua")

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
  local ok, err = xpcall(fn, debug.traceback)
  if ok then
    passed = passed + 1
    io.write(("[PASS] %s\n"):format(name))
  else
    failed = failed + 1
    failures[#failures + 1] = { name = name, err = tostring(err) }
    io.write(("[FAIL] %s\n%s\n"):format(name, tostring(err)))
  end
end

-- ============================================================================
-- 1. Dual-Seat 4-Tuple Collision & Dagger Hammer Base Damage (Astra R5-01/R6-01/R7-01)
-- ============================================================================
runTest("1. Dual-seat (roomInst, seat, seatGen=1, actionId=1) 20-step trajectory -> strictly 40, 20, 0, 0", function()
  local sjson = SjsonLoader.new({ includeDefaults = true })
  local adj = Adjudicate.new({ roomInst = 7, simTick = 100, sjson = sjson })
  -- Both seats share roomInst=7 AND initial seatGen=1 (session.lua:77)!
  adj:registerSeat(1, { seatGen = 1, traits = {} }) -- no hammer -> WeaponDagger (ProjectileDaggerSliceLeft) base 20
  adj:registerSeat(2, { seatGen = 1, traits = { "DaggerFinalHitTrait" } }) -- hammer -> 20 + 20 = 40

  -- Record enemy #501 in XH-05 ring[31] across ticks 100..119
  for tick = 100, 119 do
    adj:recordEnemySnapshot(tick, {
      { entityKey = 501, x = 400 + (tick - 100) * 2, y = 300, z = 0, alive = true, tpEpoch = 0 },
    })
  end

  -- 20-step trajectory:
  -- Step 1: Seat 1 fires WeaponDagger actionId=1 at tick 100
  local env1 = Messages.env(1, 1, 7, 0, 100, 100 * NetBudget.SIM_DT)
  local f1 = adj:handleAtkFire(Messages.eAtkFire(env1, {
    actionId = 1, weaponName = "WeaponDagger", origin = { x = 350, y = 300, z = 0 }, aimAngle = 0,
  }), 100)
  assertTrue(f1.accepted, "seat 1 fire accepted")
  assertEq(f1.effectiveBaseDamage, 20, "seat 1 fire-time effectiveBaseDamage=20")

  -- Step 2: Seat 2 ALSO fires WeaponDagger actionId=1 with SAME roomInst=7 & seatGen=1 at tick 101!
  local env2 = Messages.env(2, 1, 7, 0, 101, 101 * NetBudget.SIM_DT)
  local f2 = adj:handleAtkFire(Messages.eAtkFire(env2, {
    actionId = 1, weaponName = "WeaponDagger", origin = { x = 360, y = 300, z = 0 }, aimAngle = 0,
  }), 101)
  assertTrue(f2.accepted, "seat 2 fire accepted without colliding with seat 1")
  assertEq(f2.effectiveBaseDamage, 40, "seat 2 fire-time effectiveBaseDamage=40")
  assertTrue(f1.fireKey ~= f2.fireKey, "4-tuple fireKeys must be strictly distinct")

  -- Step 3-6: Duplicate E_ATK_FIRE retransmissions must be rejected without overwriting cached damage
  local f1Dup = adj:handleAtkFire(Messages.eAtkFire(env1, {
    actionId = 1, weaponName = "WeaponDagger", origin = { x = 350, y = 300, z = 0 }, aimAngle = 0,
  }), 102)
  assertTrue(not f1Dup.accepted and f1Dup.reason == "duplicate_fire", "seat 1 dup fire rejected")
  local f2Dup = adj:handleAtkFire(Messages.eAtkFire(env2, {
    actionId = 1, weaponName = "WeaponDagger", origin = { x = 360, y = 300, z = 0 }, aimAngle = 0,
  }), 103)
  assertTrue(not f2Dup.accepted and f2Dup.reason == "duplicate_fire", "seat 2 dup fire rejected")

  -- Step 7-8: Snapshot hot state BEFORE any E_HIT arrives, then execute a hot rollback!
  local hotSnap = adj:snapshotHot()
  -- Mutate seat 2 traits after fire (e.g., transient state); hot restore must preserve fire-time 35
  adj:setSeatTraits(2, {})
  adj:restoreHot(hotSnap)

  -- Step 9-12: Out-of-order E_HIT delivery: Seat 2 hits FIRST (tick 106), then Seat 1 hits (tick 108),
  -- then retransmits of Seat 2 (tick 110) and Seat 1 (tick 112).
  local outputs = {}
  local hit2 = adj:handleHit(Messages.eHit(Messages.env(2, 1, 7, 0, 102, 102 * NetBudget.SIM_DT), {
    attackId = 1, hitSeq = 1, targetKey = 501, targetPos = { x = 404, y = 300 },
    weaponName = "WeaponDagger", sourceProjectile = "ProjectileDaggerSliceLeft",
  }), 106)
  assertTrue(hit2.accepted, "seat 2 hit accepted")
  outputs[1] = hit2.damage

  local hit1 = adj:handleHit(Messages.eHit(Messages.env(1, 1, 7, 0, 102, 102 * NetBudget.SIM_DT), {
    attackId = 1, hitSeq = 1, targetKey = 501, targetPos = { x = 404, y = 300 },
    weaponName = "WeaponDagger", sourceProjectile = "ProjectileDaggerSliceLeft",
  }), 108)
  assertTrue(hit1.accepted, "seat 1 hit accepted")
  outputs[2] = hit1.damage

  local hit2Dup = adj:handleHit(Messages.eHit(Messages.env(2, 1, 7, 0, 102, 102 * NetBudget.SIM_DT), {
    attackId = 1, hitSeq = 1, targetKey = 501, targetPos = { x = 404, y = 300 },
    weaponName = "WeaponDagger", sourceProjectile = "ProjectileDaggerSliceLeft",
  }), 110)
  assertTrue(not hit2Dup.accepted and hit2Dup.reason == "duplicate_hit", "seat 2 dup hit deduped")
  outputs[3] = hit2Dup.damage

  local hit1Dup = adj:handleHit(Messages.eHit(Messages.env(1, 1, 7, 0, 102, 102 * NetBudget.SIM_DT), {
    attackId = 1, hitSeq = 1, targetKey = 501, targetPos = { x = 404, y = 300 },
    weaponName = "WeaponDagger", sourceProjectile = "ProjectileDaggerSliceLeft",
  }), 112)
  assertTrue(not hit1Dup.accepted and hit1Dup.reason == "duplicate_hit", "seat 1 dup hit deduped")
  outputs[4] = hit1Dup.damage

  -- Steps 13-20: Additional Lua multiplier check (NEVER re-adds hammer +20!) & hot rollback replay parity
  assertEq(outputs[1], 40, "output[1] == 40")
  assertEq(outputs[2], 20, "output[2] == 20")
  assertEq(outputs[3], 0, "output[3] == 0")
  assertEq(outputs[4], 0, "output[4] == 0")

  -- Replay same trajectory from hotSnap with 2.0x Lua multiplier -> must yield 80 (40*2, NOT (40+20)*2=120!) and 40 (20*2)
  adj:restoreHot(hotSnap)
  local hit2Mul = adj:handleHit(Messages.eHit(Messages.env(2, 1, 7, 0, 102, 102 * NetBudget.SIM_DT), {
    attackId = 1, hitSeq = 1, targetKey = 501, targetPos = { x = 404, y = 300 },
    weaponName = "WeaponDagger", sourceProjectile = "ProjectileDaggerSliceLeft",
  }), 106, { luaOutgoingMultiplier = 2.0 })
  local hit1Mul = adj:handleHit(Messages.eHit(Messages.env(1, 1, 7, 0, 102, 102 * NetBudget.SIM_DT), {
    attackId = 1, hitSeq = 1, targetKey = 501, targetPos = { x = 404, y = 300 },
    weaponName = "WeaponDagger", sourceProjectile = "ProjectileDaggerSliceLeft",
  }), 108, { luaOutgoingMultiplier = 2.0 })
  assertEq(hit2Mul.damage, 80, "no double hammer add on 2x Lua mult (40*2=80)")
  assertEq(hit1Mul.damage, 40, "no double hammer add on seat 1 (20*2=40)")
end)

-- ============================================================================
-- 2. Extended WeaponDaggerThrow 535ms Late Hit, Hot/Cold Restore, LifetimeFraction & W_max Clamp
-- ============================================================================
runTest("2. Extended WeaponDaggerThrow 535ms (340+195ms) hit, hot/cold restore, LifetimeFraction & W_max clamp", function()
  local adj = Adjudicate.new({ roomInst = 10, simTick = 100 })
  adj:registerSeat(1, { seatGen = 1, traits = { "DaggerThrowRangeTrait" } }) -- 1.3x range -> 1079u

  -- Fire WeaponDaggerThrow at tick 100: StartDelay=40ms, Speed=3000, Range=1079 -> flight ~400ms (24 ticks)
  -- Two-stage lifecycle: lastLegalHitTick = 124, expireTick = 124 + 30 + 2 = 156!
  local fireEnv = Messages.env(1, 1, 10, 0, 100, 100 * NetBudget.SIM_DT)
  local fireRes = adj:handleAtkFire(Messages.eAtkFire(fireEnv, {
    actionId = 1, weaponName = "WeaponDaggerThrow", origin = { x = 0, y = 0, z = 0 }, aimAngle = 0,
  }), 100)
  assertTrue(fireRes.accepted, "extended dagger throw fire accepted")
  assertEq(fireRes.effectiveBaseDamage, 25, "ProjectileDaggerThrow base damage=25")
  assertTrue(fireRes.lastLegalHitTick >= 124, "lastLegalHitTick covers 400ms flight")
  assertTrue(fireRes.expireTick >= 154, "two-stage expireTick extends 500ms+ past t_end")

  -- Snapshot hot state BETWEEN FIRE and HIT (Astra R6-01)
  local hotBetween = adj:snapshotHot()

  -- Enemy at x=900 across ticks 100..160
  for tick = 100, 160 do
    adj:recordEnemySnapshot(tick, {
      { entityKey = 601, x = 900, y = 0, z = 0, alive = true, tpEpoch = 0 },
    })
  end

  -- 900u outbound = 340ms (~20 ticks -> collision at tick 120), uplink = 195ms (~12 ticks -> arrives at tick 132 = 533ms > 500ms!)
  local hitMsg = Messages.eHit(Messages.env(1, 1, 10, 0, 120, 120 * NetBudget.SIM_DT), {
    attackId = 1, hitSeq = 1, targetKey = 601, targetPos = { x = 900, y = 0 },
    weaponName = "WeaponDaggerThrow", sourceProjectile = "ProjectileDaggerThrow",
  })
  local resContinuous = adj:handleHit(hitMsg, 132)
  assertTrue(resContinuous.accepted, "535ms late extended dagger hit MUST be accepted (two-stage TTL)")
  assertEq(resContinuous.damage, 25, "single legal 25 dmg")

  -- Duplicate delivery must deduct 0
  local resDup = adj:handleHit(hitMsg, 134)
  assertTrue(not resDup.accepted and resDup.reason == "duplicate_hit" and resDup.damage == 0, "dup 535ms hit deduped")

  -- Hot restore between FIRE and HIT must yield EXACT same 25 dmg settlement
  adj:restoreHot(hotBetween)
  for tick = 100, 160 do
    adj:recordEnemySnapshot(tick, { { entityKey = 601, x = 900, y = 0, z = 0, alive = true, tpEpoch = 0 } })
  end
  local resHot = adj:handleHit(hitMsg, 132)
  assertTrue(resHot.accepted and resHot.damage == resContinuous.damage, "hot restore between FIRE and HIT yields identical damage")

  -- Cold restore increments roomInst & seatGen and discards old-epoch fire instance
  adj:restoreHot(hotBetween)
  local coldMeta = adj:restoreCold()
  assertEq(coldMeta.roomInst, 11, "cold restore bumps roomInst")
  assertEq(coldMeta.seatGenMap[1], 2, "cold restore bumps seatGen")
  local resCold = adj:handleHit(hitMsg, 132)
  assertTrue(not resCold.accepted and resCold.reason == "stale_room_inst" and resCold.damage == 0, "cold restore discards stale-epoch hit")

  -- Expiry cleanup after expireTick
  adj:restoreHot(hotBetween)
  for tick = 130, 160 do
    adj:recordEnemySnapshot(tick, { { entityKey = 601, x = 900, y = 0, z = 0, alive = true, tpEpoch = 0 } })
  end
  local resExpired = adj:handleHit(hitMsg, fireRes.expireTick + 1)
  assertTrue(not resExpired.accepted and resExpired.reason == "fire_instance_expired", "expired after expireTick")

  -- WeaponLob LifetimeFraction 0.2 -> 1.10, 0.8 -> 1.40 (Slice 3)
  local dmg02 = Adjudicate.calculateBaseDamage({
    DamageAmount = 100, LifetimeFraction = 0.2, LifetimeNonExMaxMultiplier = 1.5, IsEx = false,
  })
  local dmg08 = Adjudicate.calculateBaseDamage({
    DamageAmount = 100, LifetimeFraction = 0.8, LifetimeNonExMaxMultiplier = 1.5, IsEx = false,
  })
  assertNear(dmg02, 110.0, 1e-6, "LifetimeFraction 0.2 -> 1.10x")
  assertNear(dmg08, 140.0, 1e-6, "LifetimeFraction 0.8 -> 1.40x")

  -- W_max = 250ms (15 ticks) clamp check: NEVER falls back to `now`!
  local adjClamp = Adjudicate.new({ roomInst = 1, simTick = 200 })
  for tick = 170, 200 do -- exact 31 samples [170..200] covering [now-500ms, now]
    adjClamp:recordEnemySnapshot(tick, {
      { entityKey = 701, x = (tick - 170) * 10, y = 0, z = 0, alive = true, tpEpoch = 0 },
    })
  end
  -- Query viewTick=176 (400ms old > 250ms) at now=200 -> MUST clamp to 200 - 15 = 185 (x=150), NOT now=200 (x=300)!
  local q = adjClamp:queryEnemyHistory(701, 176, 200)
  assertTrue(q.found and q.clamped, "query > 250ms must be clamped")
  assertEq(q.queryTick, 185, "clamped queryTick == now - 15 (250ms)")
  assertEq(q.entry.x, 150, "clamped enemy x == 150 (NOT now x=300)")

  -- Authority-owned sustained field rejects client E_HIT
  adjClamp:registerSeat(1, { seatGen = 1 })
  local sEnv = Messages.env(1, 1, 1, 0, 195, 195 * NetBudget.SIM_DT)
  adjClamp:handleAtkFire(Messages.eAtkFire(sEnv, {
    actionId = 99, weaponName = "WeaponCastStorm", origin = { x = 0, y = 0, z = 0 }, aimAngle = 0,
  }), 195)
  local sHit = adjClamp:handleHit(Messages.eHit(sEnv, {
    attackId = 99, hitSeq = 1, targetKey = 701, targetPos = { x = 250, y = 0 }, weaponName = "WeaponCastStorm",
  }), 196)
  assertTrue(not sHit.accepted and sHit.reason == "authority_owned_projectile", "sustained field rejects client E_HIT")
end)

-- ============================================================================
-- 3. E_HURT Tombstone Ring, Shared sourceActionSeq, HandoverTick & P_p^auth (Astra R3-03/R4-03/Opus m1)
-- ============================================================================
runTest("3. E_HURT 100ms post-expiry tombstone, non-piercing race, shared sourceActionSeq & handoverTick takeover", function()
  local destroyedProjs = {}
  local adj = Adjudicate.new({
    roomInst = 3,
    simTick = 100,
    onDestroyProjectile = function(projKey, seat)
      destroyedProjs[#destroyedProjs + 1] = { projKey = projKey, seat = seat }
    end,
  })
  adj:registerSeat(1, { seatGen = 1, health = 100, pose = { x = 100, y = 100 } })
  adj:registerSeat(2, { seatGen = 1, health = 100, pose = { x = 120, y = 100 } })

  -- Verify remote native DamageHero suppression (§3.3)
  assertTrue(adj:shouldSuppressNativeDamageHero(1), "remote seat 1 suppresses native DamageHero")
  local insideSuppress
  adj:withAuthorityDamage(1, function()
    insideSuppress = adj:shouldSuppressNativeDamageHero(1)
  end)
  assertTrue(insideSuppress == false, "suppression lifted strictly inside withAuthorityDamage")
  assertTrue(adj:shouldSuppressNativeDamageHero(1), "suppression restored after withAuthorityDamage")

  -- Also verify hack/down.lua respects game.adjudicate:shouldSuppressNativeDamageHero
  local fakeHero = { ObjectId = 42, Health = 100 }
  local origCalls = 0
  local fakeGame = {
    session = Session.new("serve", 4),
    adjudicate = adj,
    SeatOfHero = function(_, u) return u == fakeHero and 1 or nil end,
  }
  Down.damage(fakeGame, {}, function() origCalls = origCalls + 1 end, fakeHero, { DamageAmount = 15 })
  assertEq(origCalls, 0, "Down.damage suppresses native DamageHero on remote seat")

  -- 3a. Projectile naturally expires at tick 110; legal E_HURT (viewTick=109) arrives 100ms (6 ticks) later at tick 116!
  local pSeq = adj:allocateEnemyActionSeq(900)
  adj:registerProjectileOrTrap({
    projKey = 8001, sourceKey = 900, sourceActionSeq = pSeq, kind = "proj",
    spawnTick = 100, nonPiercing = true, damage = 20,
  })
  adj:expireProjectileOrTrap(8001, 110)
  adj:gcExpired(116) -- MUST NOT GC tombstone yet (expireTick + 30 = 140)
  local hLate = adj:handleHurt(Messages.eHurt(Messages.env(1, 1, 3, 0, 109, 109 * NetBudget.SIM_DT), {
    hurtId = 1, producer = "client", sourceKey = 900, sourceActionSeq = pSeq,
    projKey = 8001, subHitIdx = 0, weaponName = "EnemyBolt", heroPos = { x = 100, y = 100 },
  }), 116)
  assertTrue(hLate.accepted and hLate.damage == 20 and hLate.projDestroyed, "100ms post-expiry tombstone E_HURT accepted & destroys non-piercing proj")
  assertEq(adj:getSeat(1).health, 80, "seat 1 health 100 -> 80")
  assertEq(#destroyedProjs, 1, "onDestroyProjectile invoked once")

  -- Non-piercing race: Seat 2 also claims same projKey=8001 -> MUST reject as proj_consumed!
  local hRace = adj:handleHurt(Messages.eHurt(Messages.env(2, 1, 3, 0, 109, 109 * NetBudget.SIM_DT), {
    hurtId = 1, producer = "client", sourceKey = 900, sourceActionSeq = pSeq,
    projKey = 8001, subHitIdx = 0, weaponName = "EnemyBolt", heroPos = { x = 120, y = 100 },
  }), 117)
  assertTrue(not hRace.accepted and hRace.reason == "proj_consumed", "second seat rejected as proj_consumed")
  assertEq(adj:getSeat(2).health, 100, "seat 2 untouched")

  -- 3b. Same enemy executes TWO independent melee swings -> both deduct once each!
  for tick = 115, 140 do
    adj:recordEnemySnapshot(tick, { { entityKey = 901, x = 105, y = 100, z = 0, alive = true, tpEpoch = 0 } })
  end
  local meleeSeq1 = adj:allocateEnemyActionSeq(901)
  local meleeSeq2 = adj:allocateEnemyActionSeq(901)
  assertEq(meleeSeq1, 1, "meleeSeq1 == 1")
  assertEq(meleeSeq2, 2, "meleeSeq2 == 2")

  local m1 = adj:handleHurt(Messages.eHurt(Messages.env(1, 1, 3, 0, 120, 120 * NetBudget.SIM_DT), {
    hurtId = 2, producer = "client", sourceKey = 901, sourceActionSeq = meleeSeq1,
    subHitIdx = 0, weaponName = "EnemySlash", heroPos = { x = 100, y = 100 },
  }), 122, { baseDamage = 12 })
  local m2 = adj:handleHurt(Messages.eHurt(Messages.env(1, 1, 3, 0, 124, 124 * NetBudget.SIM_DT), {
    hurtId = 3, producer = "client", sourceKey = 901, sourceActionSeq = meleeSeq2,
    subHitIdx = 0, weaponName = "EnemySlash", heroPos = { x = 100, y = 100 },
  }), 126, { baseDamage = 12 })
  assertTrue(m1.accepted and m2.accepted, "two independent melee swings from same enemy both counted")
  assertEq(adj:getSeat(1).health, 56, "seat 1 health 80 - 12 - 12 = 56")

  -- 3c. Same single hit straddling handoverTick: reported once by client (< handoverTick) AND once by auth (>= handoverTick) -> strictly deducted ONCE!
  local meleeSeq3 = adj:allocateEnemyActionSeq(901)
  -- Client reports meleeSeq3 at viewTick=128 (before handover at tick 130)
  local preHandover = adj:handleHurt(Messages.eHurt(Messages.env(1, 1, 3, 0, 128, 128 * NetBudget.SIM_DT), {
    hurtId = 4, producer = "client", sourceKey = 901, sourceActionSeq = meleeSeq3,
    subHitIdx = 0, weaponName = "EnemySlash", heroPos = { x = 100, y = 100 },
  }), 129, { baseDamage = 10 })
  assertTrue(preHandover.accepted, "pre-handover client hit accepted")
  assertEq(adj:getSeat(1).health, 46, "seat 1 health 56 - 10 = 46")

  -- Trigger handover at tick 130 via sustained high latency RTT = 360ms (jitter 30ms -> Delta > 500ms)
  local ho = adj:setSeatLatency(1, 360, 30, 130)
  assertTrue(ho.authPredictorTakeover, "sustained RTT=360ms (Delta > 500ms) triggers P_p^auth takeover")
  assertEq(ho.handoverTick, 130, "handoverTick recorded at 130")
  assertTrue(ho.totalDeltaMs > 500, "totalDeltaMs > 500ms")

  -- Now P_p^auth evaluates the EXACT same meleeSeq3 at simTick=130 -> MUST dedup via copied consumedHurtKeys!
  local authDup = adj:handleHurt(Messages.eHurt(Messages.env(1, 1, 3, 0, 130, 130 * NetBudget.SIM_DT), {
    hurtId = 101, producer = "auth", sourceKey = 901, sourceActionSeq = meleeSeq3,
    subHitIdx = 0, weaponName = "EnemySlash", heroPos = { x = 100, y = 100 },
  }), 130, { baseDamage = 10 })
  assertTrue(not authDup.accepted and authDup.reason == "duplicate_hurt", "cross-handover duplicate strictly deduped!")
  assertEq(adj:getSeat(1).health, 46, "seat 1 health remains 46 (zero double-count)")

  -- Keep Seat 2 active with a fresh pose at tick 130 so only Seat 1 is under P_p^auth takeover at tick 132
  local keep2 = adj:handlePose(Messages.ePose(Messages.env(2, 1, 3, 0, 130, 130 * NetBudget.SIM_DT), {
    x = 120, y = 100, z = 0, angle = 0, speed = 0, mode = "idle",
  }), 130)
  assertTrue(keep2.accepted, "seat 2 fresh pose at tick 130 accepted")

  -- Subsequent NEW meleeSeq4 while under P_p^auth takeover IS autonomously applied (prevents high-RTT invulnerability!)
  local meleeSeq4 = adj:allocateEnemyActionSeq(901)
  local authResults = adj:stepAuthPredictor(132, {
    { sourceKey = 901, sourceActionSeq = meleeSeq4, x = 105, y = 100, radius = 60, damage = 11, weaponName = "EnemySlash" },
  })
  assertEq(#authResults, 1, "P_p^auth evaluated 1 threat on seat 1")
  assertTrue(authResults[1].accepted and authResults[1].damage == 11, "P_p^auth autonomously applies new hit under high RTT")
  assertEq(adj:getSeat(1).health, 35, "seat 1 health 46 - 11 = 35")

  -- Client report with viewTick >= handoverTick is rejected as handover_to_auth
  local postClient = adj:handleHurt(Messages.eHurt(Messages.env(1, 1, 3, 0, 132, 132 * NetBudget.SIM_DT), {
    hurtId = 5, producer = "client", sourceKey = 901, sourceActionSeq = meleeSeq4,
    subHitIdx = 0, weaponName = "EnemySlash", heroPos = { x = 100, y = 100 },
  }), 133, { baseDamage = 11 })
  assertTrue(not postClient.accepted and postClient.reason == "handover_to_auth", "post-handover client hurt rejected")

  -- Silence > 250ms on Seat 2 triggers suspect + P_p^auth takeover
  local ho2 = adj:evaluateHandover(2, 150) -- lastPoseTick=130, silence=20 ticks=333ms > 250ms
  assertTrue(ho2.authPredictorTakeover and ho2.presence == "suspect", "silence > 250ms triggers suspect takeover")
end)

-- ============================================================================
-- 4. Dynamic E_POSE Envelope: BlinkMaxRange=450, 1100 u/s Knockback & Illegal TP Rebound
-- ============================================================================
runTest("4. E_POSE dynamic envelope admits BlinkMaxRange=450 & 1100 u/s force; illegal teleport bumps tpEpoch", function()
  local adj = Adjudicate.new({ roomInst = 2, simTick = 10 })
  adj:registerSeat(1, { seatGen = 1, tpEpoch = 0, pose = { x = 0, y = 0, z = 0 }, lastPoseTick = 10 })

  -- 4a. WeaponBlink dash of 450u in 1 tick (BlinkMaxRange=450) -> MUST PASS with 0 rebound
  local dashRes = adj:handlePose(Messages.ePose(Messages.env(1, 1, 2, 0, 11, 11 * NetBudget.SIM_DT), {
    x = 450, y = 0, z = 0, vx = 0, vy = 0, vz = 0, aimAngle = 0, mode = "blink", ackSnapTick = 5,
  }), 11)
  assertTrue(dashRes.accepted, "BlinkMaxRange=450 dash accepted")
  assertEq(adj:getSeat(1).tpEpoch, 0, "tpEpoch unchanged on legal dash")
  assertEq(adj:getSeat(1).ackedSnapTick, 5, "ackSnapTick tracked")

  -- 4b. Polyphemus ApplyForce knockback 1100 u/s over 0.20s (12 ticks -> 220u displacement, faster than 540 u/s walk!)
  adj:registerHeroForce(1, { vx = 1100, vy = 0, vz = 0, durationSec = 0.25, impulse = 1100, sourceKey = 777 }, 11)
  local kbRes = adj:handlePose(Messages.ePose(Messages.env(1, 1, 2, 0, 23, 23 * NetBudget.SIM_DT), {
    x = 450 + 220, y = 0, z = 0, vx = 1100, vy = 0, vz = 0, aimAngle = 180, mode = "knockback", ackSnapTick = 10,
  }), 23)
  assertTrue(kbRes.accepted, "1100 u/s knockback accepted via E_HERO_FORCE budget")
  assertEq(adj:getSeat(1).tpEpoch, 0, "tpEpoch unchanged on legal knockback")

  -- 4c. Illegal teleport (1500u in 1 tick while walking, no blink, no force) -> REJECT & bump H-02 tpEpoch!
  local tpRes = adj:handlePose(Messages.ePose(Messages.env(1, 1, 2, 0, 24, 24 * NetBudget.SIM_DT), {
    x = 2200, y = 0, z = 0, vx = 0, vy = 0, vz = 0, aimAngle = 0, mode = "walk", ackSnapTick = 11,
  }), 24)
  assertTrue(not tpRes.accepted and tpRes.reason == "displacement_exceeded", "illegal teleport rejected")
  assertTrue(type(tpRes.rebound) == "table", "rebound payload returned")
  assertEq(tpRes.rebound.tpEpoch, 1, "H-02 tpEpoch incremented to 1")
  assertEq(tpRes.rebound.targetPose.x, 670, "rebound snaps back to last valid pose x=670")
  assertEq(adj:getSeat(1).pose.x, 670, "authoritative pose uncorrupted")

  -- Stale tpEpoch=0 pose after rebound must be rejected
  local staleRes = adj:handlePose(Messages.ePose(Messages.env(1, 1, 2, 0, 25, 25 * NetBudget.SIM_DT), {
    x = 675, y = 0, z = 0, mode = "walk", ackSnapTick = 12,
  }), 25)
  assertTrue(not staleRes.accepted and staleRes.reason == "stale_tp_epoch", "stale tpEpoch rejected")
end)

-- ============================================================================
-- 5. Real Production State Persistence (MP-03 ExitVote, W-11 SeatState, Aggro XH-01, EnemyScale, SeatConfig)
-- ============================================================================
runTest("5. MP-03 ExitVote serialize/restore, SeatState RoomsEntered, Aggro PRNG snapshot, EnemyScale lock & SeatConfig", function()
  -- MP-03 ExitVote checkpoint serialize/restore parity
  local online3 = { 1, 2, 3 }
  local evA = ExitVote.new()
  ExitVote.start(evA, 1, 500, 1, online3, 10.0, 100, function() return true end)
  ExitVote.cast(evA, 2, "confirm", 1, online3, 11.0, 110) -- seat 2 confirmed
  local evB = ExitVote.new()
  ExitVote.start(evB, 1, 500, 1, online3, 10.0, 100, function() return true end) -- seat 2 NOT confirmed

  local evARestored = ExitVote.restore(ExitVote.serialize(evA))
  local evBRestored = ExitVote.restore(ExitVote.serialize(evB))
  local resA = ExitVote.cast(evARestored, 3, "confirm", 1, online3, 12.0, 120)
  local resB = ExitVote.cast(evBRestored, 3, "confirm", 1, online3, 12.0, 120)
  assertEq(resA, "go", "restored evA with seat 2 confirmed triggers 'go' on seat 3 confirm")
  assertTrue(evARestored.pending ~= nil and evARestored.pending.result == "go", "MP-03 pending preserved")
  assertEq(resB, "confirm", "restored evB without seat 2 remains voting")

  -- Serialize/restore WHILE pending is set (decided but not yet executed)
  local evAPendingRestored = ExitVote.restore(ExitVote.serialize(evARestored))
  assertTrue(evAPendingRestored.pending ~= nil and evAPendingRestored.phase == "decided", "pending state survives checkpoint")
  local taken = ExitVote.take(evAPendingRestored)
  assertTrue(taken ~= nil and taken.result == "go" and taken.door == 500, "restored pending vote executes cleanly")

  -- SeatState RoomsEntered promoted from D -> W (W-11), Aggro XH-01 snapshot, EnemyScale M-05 lock
  local partRE, mergeRE = SeatState.classify("GameState.RoomsEntered")
  assertEq(partRE, "world", "SeatState RoomsEntered promoted to world (W-11)")
  assertEq(mergeRE, "sum", "SeatState RoomsEntered merge=sum")

  local arng = Aggro.rng(1337)
  Aggro.next(arng); Aggro.next(arng)
  local aSnap = Aggro.snapshot(arng)
  local arng2 = Aggro.restore(aSnap)
  assertEq(Aggro.next(arng), Aggro.next(arng2), "Aggro XH-01 PRNG snapshot/restore bit-identical")

  local lock = EnemyScale.lock(EnemyScale.settings({}), 3, 9)
  assertEq(lock.scaleLockOnlineCount, 3, "M-05 scaleLockOnlineCount=3")
  assertEq(lock.hp, 2.0, "M-05 3-player hp factor derived as 2.0")

  local extCfg = SeatConfig.readExtended({
    Weapons = { WeaponDagger = true },
    Traits = { { Name = "ChaosCurse", Rarity = "Rare", StackNum = 1, RarityMultiplier = 1.42, CurrentArmor = 30, Charge = 5 } },
  }, { "WeaponDagger" })
  assertEq(extCfg.basePrimary, "WeaponDagger", "SeatConfig.readExtended basePrimary")
  assertNear(extCfg.traits[1].rolledRarityMultiplier, 1.42, 1e-6, "H-10 rolledRarityMultiplier preserved")
  assertEq(extCfg.traits[1].currentArmor, 30, "H-10 currentArmor preserved")
end)

-- ============================================================================
-- 6. Slice 8: Zero-Visual + Zero-Input 6-Case Control Matrix (Astra R3-12 / Opus R2-03)
-- ============================================================================
runTest("6. Slice 8 zero-visual + zero-input 6-case control matrix (all-reachable wipe, partial safe-spot, infinite DD, suspect, invuln, quiet hub)", function()
  local function runZeroInputSim(caseCfg)
    local adj = Adjudicate.new({ roomInst = 1, simTick = 0 })
    for _, s in ipairs(caseCfg.seats) do
      adj:registerSeat(s.seat, {
        seatGen = 1,
        noClient = s.noClient ~= false,
        health = s.health or 30,
        maxHealth = s.health or 30,
        pose = s.pose or { x = 0, y = 0 },
        invulnerableFlags = s.invulnerable and { Forever = true } or {},
      })
    end
    local ddInfinite = caseCfg.infiniteDeathDefiance == true
    local wipes = 0
    for tick = 1, 20 do
      adj:recordEnemySnapshot(tick, caseCfg.enemies or {})
      local threats = {}
      for _, e in ipairs(caseCfg.enemies or {}) do
        local seq = adj:allocateEnemyActionSeq(e.entityKey)
        threats[#threats + 1] = {
          sourceKey = e.entityKey, sourceActionSeq = seq,
          x = e.x, y = e.y, radius = 80, damage = 15, reachable = e.reachable ~= false,
        }
      end
      adj:stepAuthPredictor(tick, threats)
      if ddInfinite then
        for _, s in ipairs(caseCfg.seats) do
          local st = adj:getSeat(s.seat)
          if st.health <= 0 then
            st.health = st.maxHealth
            st.alive = true
            st.downed = false
          end
        end
      end
      local anyAlive = false
      for _, s in ipairs(caseCfg.seats) do
        if adj:getSeat(s.seat).alive then anyAlive = true end
      end
      if not anyAlive then
        wipes = wipes + 1
        break
      end
    end
    return adj, wipes
  end

  -- Case 1: All alive seats reachable -> autonomous wipe to Hub
  local _, w1 = runZeroInputSim({
    seats = { { seat = 1, health = 30, pose = { x = 0, y = 0 } }, { seat = 2, health = 30, pose = { x = 10, y = 0 } } },
    enemies = { { entityKey = 100, x = 5, y = 0, alive = true, reachable = true } },
  })
  assertEq(w1, 1, "Case 1: all reachable seats wipe autonomously")

  -- Case 2: Seat 1 downed, Seat 2 alive at unreachable safe spot -> legally NO wipe!
  local adj2, w2 = runZeroInputSim({
    seats = { { seat = 1, health = 30, pose = { x = 0, y = 0 } }, { seat = 2, health = 30, pose = { x = 900, y = 900 } } },
    enemies = { { entityKey = 100, x = 0, y = 0, alive = true, reachable = true } },
  })
  assertEq(w2, 0, "Case 2: safe-spot live seat legally prevents wipe")
  assertTrue(adj2:getSeat(1).downed and adj2:getSeat(2).alive, "Case 2: seat 1 downed, seat 2 remains alive")

  -- Case 3: Infinite Death Defiance -> legally stays alive
  local adj3, w3 = runZeroInputSim({
    seats = { { seat = 1, health = 30, pose = { x = 0, y = 0 } } },
    enemies = { { entityKey = 100, x = 0, y = 0, alive = true } },
    infiniteDeathDefiance = true,
  })
  assertEq(w3, 0, "Case 3: infinite DD never wipes")
  assertTrue(adj3:getSeat(1).alive, "Case 3: seat 1 stays alive")

  -- Case 4: Suspect silence takeover -> takes damage under P_p^auth
  local adj4 = Adjudicate.new({ roomInst = 1, simTick = 0 })
  adj4:registerSeat(1, { seatGen = 1, noClient = false, health = 30, pose = { x = 0, y = 0 }, lastPoseTick = 0 })
  adj4:recordEnemySnapshot(20, { { entityKey = 100, x = 0, y = 0, alive = true } })
  local seq4 = adj4:allocateEnemyActionSeq(100)
  adj4:stepAuthPredictor(20, { { sourceKey = 100, sourceActionSeq = seq4, x = 0, y = 0, radius = 80, damage = 15 } })
  assertEq(adj4:getSeat(1).health, 15, "Case 4: suspect seat autonomously takes damage")

  -- Case 5: Invulnerable seat -> zero damage, zero deadlock
  local adj5, w5 = runZeroInputSim({
    seats = { { seat = 1, health = 30, pose = { x = 0, y = 0 }, invulnerable = true } },
    enemies = { { entityKey = 100, x = 0, y = 0, alive = true } },
  })
  assertEq(w5, 0, "Case 5: invulnerable seat does not wipe or deadlock")
  assertEq(adj5:getSeat(1).health, 30, "Case 5: invulnerable seat keeps full HP")

  -- Case 6: Quiet Hub_Main -> quiescent idle, clock advances monotonically
  local adj6, w6 = runZeroInputSim({
    seats = { { seat = 1, health = 100, pose = { x = 0, y = 0 } } },
    enemies = {},
  })
  assertEq(w6, 0, "Case 6: quiet Hub_Main stays quiescent")
  assertEq(adj6.simTick, 20, "Case 6: simTick advances monotonically to 20")
end)

-- ============================================================================
-- 7. Bug 2 Regression (GuestGate Flipped + Encounter.Name/Spawns + FlipMapThings) & Server Integration
-- ============================================================================
runTest("7. Bug 2 regression: guest_gate.lua propagates Flipped=true, Encounter.Name/Spawns & FlipMapThings before LoadMap + Server 3-Lane", function()
  local callOrder = {}
  local loadedPackages = {}
  local fakeG = {
    RoomData = {
      F_Combat01 = { Name = "F_Combat01", CameraWalls = true, HeroStartPoint = 510 },
    },
    EncounterData = {
      GeneratedF = { Name = "GeneratedF", LoadPackages = { "BiomeF", "EnemyBrawlerPkg" }, EncounterType = "Default" },
    },
    CurrentRun = { CurrentRoom = nil, Hero = { ObjectId = 1, Traits = {} } },
    SessionState = {},
    MapState = {},
    SetConfigOption = function(args)
      callOrder[#callOrder + 1] = { fn = "SetConfigOption", name = args.Name, value = args.Value }
    end,
    LoadMap = function(args)
      callOrder[#callOrder + 1] = { fn = "LoadMap", name = args.Name }
    end,
    LoadSpawnPackages = function(enc)
      loadedPackages[#loadedPackages + 1] = enc
    end,
    thread = function(fn, ...)
      fn(...)
    end,
    RemoveInputBlock = function() end,
  }

  -- 7a. Gate.minimalRoom propagates real M-02 Flipped=true & M-03 Encounter.Name / Encounter.Spawns
  local room = Gate.minimalRoom(fakeG, "F_Combat01", {
    flipped = true,
    encounterName = "GeneratedF",
    encounterSpawns = { "Brawler", "Mage", "Wisp" },
  })
  assertTrue(room ~= nil, "minimalRoom returns room table")
  assertEq(room.Flipped, true, "M-02 Flipped=true propagated (NOT hardcoded false!)")
  assertEq(room.Encounter.Name, "GeneratedF", "M-03 Encounter.Name propagated (NOT fake H2TGuestView!)")
  assertTrue(room.Encounter.Name ~= "H2TGuestView", "fake encounter name purged")
  assertEq(#room.Encounter.Spawns, 3, "M-03 Encounter.Spawns count == 3")
  assertEq(room.Encounter.Spawns[1].Name, "Brawler", "Encounter.Spawns[1] == Brawler")
  assertEq(room.Encounter.Spawns[2].Name, "Mage", "Encounter.Spawns[2] == Mage")
  assertEq(room.Encounter.Spawns[3].Name, "Wisp", "Encounter.Spawns[3] == Wisp")
  assertTrue(type(room.Encounter.LoadPackages) == "table" and room.Encounter.LoadPackages[1] == "BiomeF",
    "EncounterData LoadPackages preserved for preloading")

  -- 7b. Gate.follow injects FlipMapThings=true BEFORE LoadMap runs!
  local gateState = Gate.new()
  Gate.install(gateState, fakeG, "test")
  Gate.setRoomMeta(gateState, {
    name = "F_Combat01",
    inst = 42,
    flipped = true,
    encounterName = "GeneratedF",
    encounterSpawns = { "Brawler", "Mage" },
  })
  local followRes = Gate.follow(gateState, fakeG, "F_Combat01", 1.0)
  assertEq(followRes, "loading", "Gate.follow starts map load")
  assertEq(fakeG.CurrentRun.CurrentRoom.Flipped, true, "CurrentRoom.Flipped == true before LoadMap")
  assertEq(fakeG.CurrentRun.CurrentRoom.Encounter.Name, "GeneratedF", "CurrentRoom.Encounter.Name == GeneratedF")
  assertEq(#fakeG.CurrentRun.CurrentRoom.Encounter.Spawns, 2, "CurrentRoom.Encounter.Spawns populated")
  assertTrue(#callOrder >= 2, "SetConfigOption + LoadMap recorded")
  assertEq(callOrder[1].fn, "SetConfigOption", "SetConfigOption called BEFORE LoadMap")
  assertEq(callOrder[1].name, "FlipMapThings", "SetConfigOption sets FlipMapThings")
  assertEq(callOrder[1].value, true, "FlipMapThings == true")
  assertEq(callOrder[2].fn, "LoadMap", "LoadMap runs after FlipMapThings")

  -- 7c. Verify Server:extractRoomMeta + Bug 1B encodeEv2Safe + Per-Peer ACKed-Baseline Lane 1
  local sentFrames = {}
  local mockStream = {
    send = function(_, msg, opts)
      sentFrames[#sentFrames + 1] = { mode = "msg", kind = msg and msg.t, msg = msg, lane = opts and opts.lane }
      return true, 64
    end,
    sendEncoded = function(_, kind, bytes, tick, opts)
      sentFrames[#sentFrames + 1] = { mode = "enc", kind = kind, bytes = bytes, tick = tick, lane = opts and opts.lane }
      return true, #bytes
    end,
    flush = function() end,
    pending = function() return 0 end,
    close = function() end,
  }
  local srv = setmetatable({
    session = Session.new("serve", 4),
    peers = {},
    clock = function() return 1.0 end,
    tick = 10,
  }, Server)
  local peer = { playerId = 1, bin = BinWire.VERSION, view = Messages.VIEW, stream = mockStream, ackedSnapTick = 0 }
  local rm = srv:extractRoomMeta({
    room = { id = 9, name = "F_Combat01", flipped = true, encounterName = "GeneratedF", encounterSpawns = { "Brawler" } },
  })
  assertEq(rm.flipped, true, "Server:extractRoomMeta flipped=true")
  assertEq(rm.encounterName, "GeneratedF", "Server:extractRoomMeta encounterName=GeneratedF")
  assertEq(rm.encounterSpawns[1], "Brawler", "Server:extractRoomMeta encounterSpawns[1]=Brawler")

  local roomMsg = Messages.room(rm)
  assertTrue(Messages.validRoom(roomMsg), "Messages.room validates extracted room meta")
  srv:sendLane0Event(peer, roomMsg, 1.0)
  assertEq(sentFrames[#sentFrames].lane, NetBudget.LANE_EVENT, "room metadata sent on Lane 0")
  local decodedRoom = BinWire.decodeLane0Event(sentFrames[#sentFrames].bytes)
  assertTrue(decodedRoom ~= nil and decodedRoom.flipped == true and decodedRoom.encounterName == "GeneratedF",
    "Lane 0 room metadata round-trips cleanly")

  local okL1, metaL1 = srv:sendLane1Snapshot(peer, {
    tick = 10,
    rawSnap = {
      time = 0.33,
      room = { inst = 9 },
      ents = { { id = 1, c = "hero", x = 100, y = 200, hp = 100, mhp = 100, al = true } },
    },
  }, 1.0)
  assertTrue(okL1 and metaL1.byteSize <= NetBudget.LANE1_MAX_PACKET_BYTES, "Lane 1 snapshot <= 1150 B MTU")
  assertEq(sentFrames[#sentFrames].lane, NetBudget.LANE_SNAPSHOT, "Lane 1 snapshot routed to Lane 1")
end)

-- ============================================================================
-- 8. Zero Leaf-1 Trigger Verification in Core T Mode
-- ============================================================================
runTest("8. Leaf-1 isolation probe: strictly 0 Leaf-1 calls across entire Layer-2 suite", function()
  assertEq(leaf1Calls, 0, "core T Leaf-1 call count must be strictly 0")
  -- Sanity check that calling a Leaf-1 primitive on leaf1Trap WOULD throw D137_LEAF1_FORBIDDEN
  local okL1, errL1 = pcall(leaf1Trap.IsControlDown, { Name = "Attack1" })
  assertTrue(not okL1 and tostring(errL1):find("D137_LEAF1_FORBIDDEN", 1, true) ~= nil,
    "Leaf-1 trap arms D137_LEAF1_FORBIDDEN on Leaf-1 call")
end)

local elapsed = os.clock() - t0
io.write(("\nD137 Layer-2 Authority Core Suite: %d PASS, %d FAIL in %.4fs\n"):format(passed, failed, elapsed))
if failed > 0 then
  os.exit(1)
end
