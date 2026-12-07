-- tests/d137_w7/run_w7_audio_rng_tests.lua
-- D137 v0.2.0 Wave-7C Regression Suite:
--   Astra Major #9 — Silenced Audio Retail RNG Guard Order Parity (AudioLogic.lua:1177-1345
--   & RequirementsLogic.lua:22-40).
--
-- Verifies that headless/silenced authority voice evaluation (AudioDecouple + AuthSink)
-- evaluates every guard in the EXACT same order as retail AudioLogic.lua:IsVoiceLineEligible,
-- so multi-line sequences, unmet GameStateRequirements, PlayOnce/PlayOnceThisRun/Cooldown
-- rejections, and mixed nested groups consume the exact same RNG cursor and commit the
-- exact same SpeechRecord as retail.
--
-- Run: texlua tests/d137_w7/run_w7_audio_rng_tests.lua [Content/Scripts]

local t0 = os.clock()
local arg0 = (arg and arg[0]) or "tests/d137_w7/run_w7_audio_rng_tests.lua"
local root = arg0:match("^(.*)[/\\]tests[/\\]d137_w7[/\\]run_w7_audio_rng_tests%.lua$") or "."
package.path = root .. "/?.lua;" .. root .. "/?/init.lua;" .. package.path

local DEFAULT_SCRIPTS = "C:\\Program Files (x86)\\Steam\\steamapps\\common\\Hades II\\Content\\Scripts"
local scriptsDir = (arg and arg[1] and arg[1] ~= "") and arg[1] or DEFAULT_SCRIPTS

local passed, failed = 0, 0

local function eq(actual, expected, label)
  if actual ~= expected then
    error(("%s: expected %s, got %s"):format(label or "eq", tostring(expected), tostring(actual)), 2)
  end
end

local function ok(cond, label)
  if not cond then
    error(label or "assertion failed", 2)
  end
end

local function runTest(name, fn)
  local success, err = xpcall(fn, debug.traceback)
  if success then
    passed = passed + 1
    io.write(("[PASS] %s\n"):format(name))
  else
    failed = failed + 1
    io.write(("[FAIL] %s\n%s\n"):format(name, tostring(err)))
  end
end

local function makeModEnv(g, cfg)
  local env = setmetatable({
    _PLUGIN = { plugins_mod_folder_path = root .. "/src" },
    config = cfg or { authorityPresentation = false },
    rom = {
      game = g,
      data = {},
      log = { info = function() end, warning = function() end },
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

local function hasRetailScripts(dir)
  local f = io.open(dir .. "\\AudioLogic.lua", "rb")
  if f then f:close(); return true end
  return false
end

local function loadRetailFunction(dir, file, fnName, env)
  local f = assert(io.open(dir .. "\\" .. file, "rb"))
  local src = f:read("*a")
  f:close()
  local a = assert(src:find("function " .. fnName .. "%("), "missing function " .. fnName)
  local b = assert(src:find("\nfunction ", a + 1), "missing next function after " .. fnName)
  assert(load(src:sub(a, b - 1), "retail-" .. fnName, "t", env))()
end

local function makeDecisionStream(seq)
  local cursor = 0
  local fn = function(_chance)
    cursor = cursor + 1
    local v = seq[cursor]
    if v == nil then return false end
    return v == true
  end
  return fn, function() return cursor end
end

local function makeRetailAudioEnv(seq, eligibleFn, cooldownFn)
  local rcFn, getCursor = makeDecisionStream(seq)
  local env = setmetatable({
    RandomChance = rcFn,
    IsGameStateEligible = eligibleFn or function() return true end,
    CheckCooldownNoTrigger = cooldownFn or function() return true end,
    GameState = { SpeechRecord = {}, SpeechRecordContexts = {}, Flags = {}, TextLinesRecord = {} },
    CurrentRun = { Hero = { ObjectId = 1 }, CurrentRoom = { Name = "F_Combat01", SpeechRecord = {} }, SpeechRecord = {}, SpeechRecordContexts = {} },
  }, { __index = _G })
  loadRetailFunction(scriptsDir, "AudioLogic.lua", "IsVoiceLineEligible", env)
  return env, getCursor
end

local function makeSilentAudioPair(seq, eligibleFn, cooldownFn)
  local rcFn, getCursor = makeDecisionStream(seq)
  local g = {
    RandomChance = rcFn,
    IsGameStateEligible = eligibleFn or function() return true end,
    CheckCooldownNoTrigger = cooldownFn or function() return true end,
    GameState = { SpeechRecord = {}, SpeechRecordContexts = {}, Flags = {}, TextLinesRecord = {} },
    CurrentRun = { Hero = { ObjectId = 1 }, CurrentRoom = { Name = "F_Combat01", SpeechRecord = {} }, SpeechRecord = {}, SpeechRecordContexts = {} },
  }
  local env = makeModEnv(g, { authorityPresentation = false })
  local AuthSink = env.import("hack/auth_sink.lua")
  local AudioDecouple = env.import("core/audio_decouple.lua")
  return g, AuthSink, AudioDecouple, getCursor
end

-- ============================================================================
-- Test 1: Exact Astra R4 #9 Reproducer (Single Lines, Unmet Requirements + Next)
-- ============================================================================
runTest("1. Astra #9 exact reproducer: consecutive lines with [true, false] and [false, true] match retail AudioLogic.lua RNG cursor & SpeechRecord 1:1", function()
  ok(hasRetailScripts(scriptsDir), "installed retail Content/Scripts required at " .. scriptsDir)

  local lineA = {
    Cue = "/VO/Unmet",
    ChanceToPlay = 0.5,
    GameStateRequirements = { { PathTrue = { "GameState", "NeverReached" } } },
  }
  local lineB = {
    Cue = "/VO/Next",
    ChanceToPlay = 0.5,
  }

  -- Case 1a: exact Astra R4 [true, false] stream
  local stockEnv, stockCursor = makeRetailAudioEnv({ true, false }, function() return false end)
  local g, AuthSink, _, silentCursor = makeSilentAudioPair({ true, false }, function() return false end)

  local ra = stockEnv.IsVoiceLineEligible(lineA, nil, nil, nil, {})
  local rb = stockEnv.IsVoiceLineEligible(lineB, nil, nil, nil, {})
  local sa = AuthSink.commitSilencedAudio(g, "PlayVoiceLines", { lineA })
  local sb = AuthSink.commitSilencedAudio(g, "PlayVoiceLines", { lineB })

  eq(ra, false, "retail lineA ineligible")
  eq(rb, false, "retail lineB ineligible (consumed 2nd RNG value=false)")
  eq(sa.committed, 0, "silent lineA committed 0")
  eq(sb.committed, 0, "silent lineB committed 0 (matches retail!)")
  eq(g.GameState.SpeechRecord["/VO/Unmet"], nil, "lineA not recorded")
  eq(g.GameState.SpeechRecord["/VO/Next"], nil, "lineB not recorded")
  eq(silentCursor(), stockCursor(), "RNG cursor matches retail exactly")
  eq(silentCursor(), 2, "both consumed exactly 2 RNG draws")

  -- Case 1b: [false, true] stream -> lineA short-circuits at ChanceToPlay BEFORE calling IsGameStateEligible!
  local stockReqCalls, silentReqCalls = 0, 0
  local stockEnv2, stockCursor2 = makeRetailAudioEnv({ false, true }, function()
    stockReqCalls = stockReqCalls + 1
    return false
  end)
  local g2, AuthSink2, _, silentCursor2 = makeSilentAudioPair({ false, true }, function()
    silentReqCalls = silentReqCalls + 1
    return false
  end)

  local ra2 = stockEnv2.IsVoiceLineEligible(lineA, nil, nil, nil, {})
  local rb2 = stockEnv2.IsVoiceLineEligible(lineB, nil, nil, nil, {})
  local sa2 = AuthSink2.commitSilencedAudio(g2, "PlayVoiceLines", { lineA })
  local sb2 = AuthSink2.commitSilencedAudio(g2, "PlayVoiceLines", { lineB })

  eq(ra2, false, "retail lineA rejected at ChanceToPlay")
  eq(rb2, true, "retail lineB passes on 2nd draw=true")
  eq(sa2.committed, 0, "silent lineA committed 0")
  eq(sb2.committed, 1, "silent lineB committed 1")
  eq(g2.GameState.SpeechRecord["/VO/Next"], 1, "lineB recorded once")
  eq(stockReqCalls, 0, "retail skipped IsGameStateEligible when ChanceToPlay failed")
  eq(silentReqCalls, 0, "silent skipped IsGameStateEligible when ChanceToPlay failed")
  eq(silentCursor2(), stockCursor2(), "RNG cursor matches retail (2 == 2)")
end)

-- ============================================================================
-- Test 2: Whole-Group ChanceToPlay BEFORE Group GameStateRequirements
-- ============================================================================
runTest("2. Whole-group ChanceToPlay precedes group GameStateRequirements (multi-group sequence RNG parity)", function()
  ok(hasRetailScripts(scriptsDir), "installed retail Content/Scripts required at " .. scriptsDir)

  local groupA = {
    ChanceToPlay = 0.5,
    GameStateRequirements = { { PathTrue = { "GameState", "Flags", "UnmetGroupFlag" } } },
    { Cue = "/VO/GroupA_01" },
  }
  local groupB = {
    ChanceToPlay = 0.5,
    { Cue = "/VO/GroupB_01" },
  }

  local stockEnv, stockCursor = makeRetailAudioEnv({ true, false }, function() return false end)
  local g, AuthSink, _, silentCursor = makeSilentAudioPair({ true, false }, function() return false end)

  eq(stockEnv.IsVoiceLineEligible(groupA, nil, nil, nil, {}), false, "retail groupA ineligible")
  eq(stockEnv.IsVoiceLineEligible(groupB, nil, nil, nil, {}), false, "retail groupB ineligible after groupA consumed draw #1")
  eq(AuthSink.commitSilencedAudio(g, "PlayVoiceLines", groupA).committed, 0, "silent groupA committed 0")
  eq(AuthSink.commitSilencedAudio(g, "PlayVoiceLines", groupB).committed, 0, "silent groupB committed 0")
  eq(g.GameState.SpeechRecord["/VO/GroupB_01"], nil, "groupB cue not recorded")
  eq(silentCursor(), stockCursor(), "group RNG cursor matches retail (2 == 2)")
end)

-- ============================================================================
-- Test 3: Full AudioLogic.lua:1177-1345 Pre-Chance vs Post-Chance Guard Order
-- ============================================================================
runTest("3. Complete AudioLogic.lua:1177-1345 guard order: pre-ChanceToPlay short-circuits vs post-ChanceToPlay RNG consumption", function()
  ok(hasRetailScripts(scriptsDir), "installed retail Content/Scripts required at " .. scriptsDir)

  -- Part A: Pre-ChanceToPlay guards MUST return false with 0 RNG draws
  local preCases = {
    {
      label = "RequiredSourceValue (:1191)",
      line = { Cue = "/VO/PreSrc", RequiredSourceValue = "Ready", ChanceToPlay = 0.5 },
      parent = nil,
      source = { Ready = false },
      args = {},
    },
    {
      label = "RequiredSourceValueFalse (:1194)",
      line = { Cue = "/VO/PreSrcFalse", RequiredSourceValueFalse = "Blocked", ChanceToPlay = 0.5 },
      parent = nil,
      source = { Blocked = true },
      args = {},
    },
    {
      label = "RequiredMinElapsedTime (:1200)",
      line = { Cue = "/VO/PreMinTime", RequiredMinElapsedTime = 10, ChanceToPlay = 0.5 },
      parent = nil,
      source = {},
      args = { ElapsedTime = 4 },
    },
    {
      label = "RequiredMaxElapsedTime (:1203)",
      line = { Cue = "/VO/PreMaxTime", RequiredMaxElapsedTime = 5, ChanceToPlay = 0.5 },
      parent = nil,
      source = {},
      args = { ElapsedTime = 9 },
    },
    {
      label = "parentLine.RecheckRequirementsForSubLines (:1208)",
      line = { Cue = "/VO/PreParentRecheck", ChanceToPlay = 0.5 },
      parent = { RecheckRequirementsForSubLines = true, GameStateRequirements = { { PathTrue = { "GameState", "Never" } } } },
      source = {},
      args = {},
    },
  }

  for _, tc in ipairs(preCases) do
    local stockEnv, stockCursor = makeRetailAudioEnv({ true }, function() return false end)
    local g, AuthSink, _, silentCursor = makeSilentAudioPair({ true }, function() return false end)
    local rStock = stockEnv.IsVoiceLineEligible(tc.line, nil, tc.parent, tc.source, tc.args)
    local rSilent = AuthSink.commitSilencedAudio(g, "PlayVoiceLine", tc.line, nil, tc.parent, tc.source, tc.args)
    eq(rStock, false, tc.label .. " retail false")
    eq(rSilent.committed, 0, tc.label .. " silent committed 0")
    eq(stockCursor(), 0, tc.label .. " retail 0 RNG draws")
    eq(silentCursor(), 0, tc.label .. " silent 0 RNG draws")
  end

  -- Part B: Post-ChanceToPlay guards MUST consume 1 RNG draw when ChanceToPlay passes
  --   PlayOnce (:1271), PlayOnceThisRun (:1283), PlayOnceFromTableThisRun (:1225),
  --   CooldownTime (:1296), RequiresSourceAlive (:1337)
  local function checkPostCase(label, setupFn, line, source, args, cdFn)
    local stockEnv, stockCursor = makeRetailAudioEnv({ true }, function() return true end, cdFn)
    local g, AuthSink, _, silentCursor = makeSilentAudioPair({ true }, function() return true end, cdFn)
    setupFn(stockEnv)
    setupFn(g)
    local rStock = stockEnv.IsVoiceLineEligible(line, nil, nil, source, args)
    local rSilent
    if line.Cue then
      rSilent = AuthSink.commitSilencedAudio(g, "PlayVoiceLine", line, nil, nil, source, args)
    else
      rSilent = AuthSink.commitSilencedAudio(g, "PlayVoiceLines", line, false, source, args)
    end
    eq(rStock, false, label .. " retail false")
    eq(rSilent.committed, 0, label .. " silent committed 0")
    eq(stockCursor(), 1, label .. " retail consumed 1 RNG draw")
    eq(silentCursor(), 1, label .. " silent consumed 1 RNG draw")
  end

  checkPostCase(
    "PlayOnce replay (:1271)",
    function(t) t.GameState.SpeechRecord["/VO/Once"] = 1 end,
    { Cue = "/VO/Once", PlayOnce = true, ChanceToPlay = 0.5 },
    {}, {}
  )
  checkPostCase(
    "PlayOnceThisRun replay (:1283)",
    function(t) t.CurrentRun.SpeechRecord["/VO/OnceRun"] = 1 end,
    { Cue = "/VO/OnceRun", PlayOnceThisRun = true, ChanceToPlay = 0.5 },
    {}, {}
  )
  checkPostCase(
    "PlayOnceFromTableThisRun (:1225)",
    function(t) t.CurrentRun.SpeechRecord["/VO/TabSub"] = 1 end,
    { PlayOnceFromTableThisRun = true, ChanceToPlay = 0.5, { Cue = "/VO/TabSub" } },
    {}, {}
  )
  checkPostCase(
    "CooldownTime (:1296)",
    function() end,
    { Cue = "/VO/OnCD", CooldownName = "CD_Test", CooldownTime = 5.0, ChanceToPlay = 0.5 },
    {}, {},
    function() return false end
  )
  checkPostCase(
    "RequiresSourceAlive (:1337)",
    function() end,
    { Cue = "/VO/DeadSrc", ChanceToPlay = 0.5 },
    { IsDead = true }, { RequiresSourceAlive = true }
  )
end)

-- ============================================================================
-- Test 4: 12-Event Heterogeneous Sequence vs Real Retail AudioLogic + RequirementsLogic
-- ============================================================================
runTest("4. 12-event heterogeneous sequence matches real retail AudioLogic.lua + RequirementsLogic.lua cursor & SpeechRecord at every step", function()
  ok(hasRetailScripts(scriptsDir), "installed retail Content/Scripts required at " .. scriptsDir)

  -- Deterministic 32-value decision stream
  local stream = {
    true, false, true, true, false, true, false, true,
    true, false, true, true, true, false, true, false,
    true, true, false, true, false, true, true, false,
    true, false, false, true, true, true, false, true,
  }

  local stockRc, stockCursor = makeDecisionStream(stream)
  local silentRc, silentCursor = makeDecisionStream(stream)

  local function makeFullRetailWorld(rcFn)
    local g = dofile(root .. "/tests/lib/stock_world.lua")(scriptsDir)
    g.GameState = {}
    g.GameStateInit()
    g.CurrentRun = {}
    g.RunStateInit()
    g.MapStateInit()
    g.SessionMapStateInit()
    g.CurrentRun.Hero = g.CreateNewHero(nil, { WeaponName = g.HeroData.DefaultWeapon })
    g.CurrentRun.CurrentRoom = { Name = "F_Combat01", SpeechRecord = {} }
    g.RandomChance = rcFn
    g.CheckCooldownNoTrigger = function(name) return name ~= "ActiveCooldown" end
    return g
  end

  local stockG = makeFullRetailWorld(stockRc)
  local silentG = makeFullRetailWorld(silentRc)
  local silentEnv = makeModEnv(silentG, { authorityPresentation = false })
  local AuthSink = silentEnv.import("hack/auth_sink.lua")

  local events = {
    -- 1. Unmet PathTrue + ChanceToPlay=0.5 (draw #1=true -> fails PathTrue)
    { line = { Cue = "/VO/Seq01", ChanceToPlay = 0.5, GameStateRequirements = { { PathTrue = { "GameState", "Flags", "UnlockSeq" } } } } },
    -- 2. Simple ChanceToPlay=0.5 (draw #2=false -> fails ChanceToPlay)
    { line = { Cue = "/VO/Seq02", ChanceToPlay = 0.5 } },
    -- 3. PlayOnce + ChanceToPlay=0.5 (draw #3=true -> commits!)
    { line = { Cue = "/VO/Seq03", PlayOnce = true, ChanceToPlay = 0.5 } },
    -- 4. Replay #3 PlayOnce (draw #4=true -> fails PlayOnce AFTER consuming draw #4!)
    { line = { Cue = "/VO/Seq03", PlayOnce = true, ChanceToPlay = 0.5 } },
    -- 5. Unlock flag then retry #1 (draw #5=false -> fails ChanceToPlay)
    { mutate = function(w) w.GameState.Flags.UnlockSeq = true end,
      line = { Cue = "/VO/Seq01", ChanceToPlay = 0.5, GameStateRequirements = { { PathTrue = { "GameState", "Flags", "UnlockSeq" } } } } },
    -- 6. Retry #1 again (draw #6=true -> commits!)
    { line = { Cue = "/VO/Seq01", ChanceToPlay = 0.5, GameStateRequirements = { { PathTrue = { "GameState", "Flags", "UnlockSeq" } } } } },
    -- 7. RequiredSourceValue fails BEFORE ChanceToPlay -> 0 draws!
    { line = { Cue = "/VO/Seq07", RequiredSourceValue = "SpecialFlag", ChanceToPlay = 0.5 }, source = { SpecialFlag = false } },
    -- 8. Cooldown active AFTER ChanceToPlay (draw #7=false -> fails at ChanceToPlay; draw #8=true -> fails at Cooldown)
    { line = { Cue = "/VO/Seq08", CooldownName = "ActiveCooldown", CooldownTime = 10, ChanceToPlay = 0.5 } },
    { line = { Cue = "/VO/Seq08", CooldownName = "ActiveCooldown", CooldownTime = 10, ChanceToPlay = 0.5 } },
    -- 9. ChanceToPlayAgain on already-played /VO/Seq01 (draw #9=true passes ChanceToPlay, draw #10=false fails ChanceToPlayAgain!)
    { line = { Cue = "/VO/Seq01", ChanceToPlay = 0.5, ChanceToPlayAgain = 0.4 } },
    -- 10. ChanceToPlayAgain again (draw #11=true, draw #12=true -> commits!)
    { line = { Cue = "/VO/Seq01", ChanceToPlay = 0.5, ChanceToPlayAgain = 0.4 } },
    -- 11. RequiresSourceAlive with dead source AFTER ChanceToPlay (draw #13=true -> fails RequiresSourceAlive)
    { line = { Cue = "/VO/Seq11", ChanceToPlay = 0.5 }, source = { IsDead = true }, args = { RequiresSourceAlive = true } },
    -- 12. Final line checks cursor stayed 100% locked in step (draw #14=false -> rejected on both!)
    { line = { Cue = "/VO/Seq12", ChanceToPlay = 0.5 } },
  }

  for idx, ev in ipairs(events) do
    if ev.mutate then
      ev.mutate(stockG)
      ev.mutate(silentG)
    end
    local stockOk = stockG.IsVoiceLineEligible(ev.line, nil, nil, ev.source, ev.args or {})
    if stockOk then
      stockG.GameState.SpeechRecord[ev.line.Cue] = (stockG.GameState.SpeechRecord[ev.line.Cue] or 0) + 1
      stockG.CurrentRun.SpeechRecord[ev.line.Cue] = (stockG.CurrentRun.SpeechRecord[ev.line.Cue] or 0) + 1
    end
    local silentRes = AuthSink.commitSilencedAudio(silentG, "PlayVoiceLine", ev.line, nil, nil, ev.source, ev.args or {})

    eq(silentRes.committed == 1, stockOk, ("step %d commit matches retail eligibility"):format(idx))
    eq(silentCursor(), stockCursor(), ("step %d RNG cursor matches retail"):format(idx))
    eq(silentG.GameState.SpeechRecord[ev.line.Cue], stockG.GameState.SpeechRecord[ev.line.Cue],
      ("step %d GameState.SpeechRecord[%s] matches retail"):format(idx, ev.line.Cue))
  end

  eq(stockCursor(), 14, "exact total RNG draws == 14")
  eq(silentCursor(), 14, "silent total RNG draws == 14")
end)

-- ============================================================================
-- Test 5: Offline checkRequirements ChanceToPlay Order & Mixed Nested Order & Non-Double-Roll
-- ============================================================================
runTest("5. Offline checkRequirements ChanceToPlay order (RequirementsLogic.lua:35-40), parent non-double-roll & mixed group ipairs order", function()
  local draws = 0
  local stream = { true, false, true }
  local g = {
    RandomChance = function()
      draws = draws + 1
      return stream[draws] == true
    end,
    -- Intentionally NO IsGameStateEligible to exercise offline evaluator!
    GameState = { SpeechRecord = {}, SpeechRecordContexts = {}, Flags = {} },
    CurrentRun = { Hero = { ObjectId = 1 }, CurrentRoom = { SpeechRecord = {} }, SpeechRecord = {}, SpeechRecordContexts = {} },
  }
  local env = makeModEnv(g, { authorityPresentation = false })
  local AudioDecouple = env.import("core/audio_decouple.lua")
  local AuthSink = env.import("hack/auth_sink.lua")

  -- 5a. Offline checkRequirements: reqs.ChanceToPlay runs BEFORE PathTrue (matching RequirementsLogic.lua:35-40)
  local ctx = { game = g, state = { GameState = g.GameState, CurrentRun = g.CurrentRun } }
  local okReq = AudioDecouple.checkRequirements(ctx, {
    ChanceToPlay = 0.5,
    { PathTrue = { "GameState", "Flags", "Missing" } },
  })
  eq(okReq, false, "unmet PathTrue still rejects")
  eq(draws, 1, "offline checkRequirements evaluated reqs.ChanceToPlay BEFORE PathTrue")

  -- 5b. Skip/Force short-circuit BEFORE reqs.ChanceToPlay (RequirementsLogic.lua:22-29)
  eq(AudioDecouple.checkRequirements(ctx, { Skip = true, ChanceToPlay = 0.5 }), false, "Skip rejects")
  eq(AudioDecouple.checkRequirements(ctx, { Force = true, ChanceToPlay = 0.5 }), true, "Force accepts")
  eq(draws, 1, "Skip and Force did not consume ChanceToPlay")

  -- 5c. Parent group with GameStateRequirements.ChanceToPlay (WITHOUT RecheckRequirementsForSubLines)
  -- MUST NOT re-roll on each child line!
  draws = 0
  stream = { true, true, true }
  local parentGroup = {
    GameStateRequirements = { ChanceToPlay = 0.5 },
    { Cue = "/VO/Child1" },
    { Cue = "/VO/Child2" },
    { Cue = "/VO/Child3" },
  }
  local resParent = AuthSink.commitSilencedAudio(g, "PlayVoiceLines", parentGroup)
  eq(resParent.committed, 3, "all 3 children committed")
  eq(draws, 1, "parent GameStateRequirements.ChanceToPlay rolled strictly ONCE, not once per child")

  -- 5d. Mixed group (nested sub-group at [1], direct cue at [2]) preserves exact ipairs RNG order!
  draws = 0
  stream = { false, true } -- [1] fails ChanceToPlay (draw #1=false), [2] passes (draw #2=true)
  local mixed = {
    BreakIfPlayed = true,
    { ChanceToPlay = 0.5, { Cue = "/VO/NestedFirst" } },
    { Cue = "/VO/DirectSecond", ChanceToPlay = 0.5 },
  }
  local resMixed = AuthSink.commitSilencedAudio(g, "PlayVoiceLines", mixed)
  eq(resMixed.committed, 1, "mixed group committed second entry")
  eq(resMixed.cues[1], "/VO/DirectSecond", "ipairs order respected: [1] consumed false, [2] consumed true")
  eq(draws, 2, "exactly 2 RNG draws in ipairs order")
end)

-- ============================================================================
-- Test 6: Astra R7 Major #5 — Retail Narrative Callbacks & Parent Cooldowns
--   (GhostAdminData.lua:781-795 HecateSpokeRecently + CauldronCastingVoiceLines)
-- ============================================================================
runTest("6. Astra R7 #5: silent AuthSink.commitSilencedAudio executes parent TriggerCooldowns/Cooldowns, PlayedThreadedFunctionName & OnLinePlayedSomething", function()
  local calls = {}
  local cooldowns = {}
  local g = {
    _worldTime = 100.0,
    GameState = { SpeechRecord = {}, SpeechRecordContexts = {}, GlobalCooldowns = {} },
    SessionState = { GlobalCooldowns = {} },
    CurrentRun = { Hero = { ObjectId = 1 }, CurrentRoom = { SpeechRecord = {} }, SpeechRecord = {}, SpeechRecordContexts = {} },
    ActiveEnemies = {},
  }
  local env = makeModEnv(g, { authorityPresentation = false })
  local AuthSink = env.import("hack/auth_sink.lua")

  g.CauldronCastingVoiceLines = function(source, args)
    calls[#calls + 1] = "followup:" .. tostring(args and args.VoiceLines and args.VoiceLines[1] and args.VoiceLines[1].Cue)
    -- Simulate real HubPresentation.lua:4066 invoking PlayVoiceLines inside silenced authority
    if args and args.VoiceLines then
      AuthSink.commitSilencedAudio(g, "PlayVoiceLines", args.VoiceLines, true)
    end
  end
  g.PostLineHook = function(source, args)
    calls[#calls + 1] = "post:" .. tostring(args and args.Tag)
  end
  g.CallFunctionName = function(name, ...)
    return g[name](...)
  end
  g.thread = function(fn, ...)
    return fn(...)
  end
  g.TriggerCooldown = function(name)
    cooldowns[#cooldowns + 1] = name
    calls[#calls + 1] = "cd:" .. tostring(name)
    g.SessionState.GlobalCooldowns[name] = g._worldTime
  end

  -- Exact GhostAdminData.lua:781-795 shape
  local hecateGroup = {
    Cooldowns = {
      { Name = "SoMoteItBeUtteredRecently", Time = 30 },
    },
    TriggerCooldowns = { "HecateSpokeRecently" },
    {
      Cue = "/VO/Hecate_0065",
      Text = "So mote it be...",
      PlayedThreadedFunctionName = "CauldronCastingVoiceLines",
      PlayedThreadedFunctionArgs = {
        VoiceLines = {
          { Cue = "/VO/Melinoe_3918", Text = "So mote it be..." },
        },
      },
      PostLineFunctionName = "PostLineHook",
      PostLineFunctionArgs = { Tag = "after_hecate" },
    },
  }

  local r1 = AuthSink.commitSilencedAudio(g, "PlayVoiceLines", hecateGroup)
  eq(r1.committed, 1, "Hecate cue committed once")
  eq(g.GameState.SpeechRecord["/VO/Hecate_0065"], 1, "Hecate cue recorded in SpeechRecord")
  eq(g.GameState.SpeechRecord["/VO/Melinoe_3918"], 1, "Melinoe follow-up cue committed via CauldronCastingVoiceLines")
  eq(g.SessionState.GlobalCooldowns.HecateSpokeRecently, 100.0, "parent TriggerCooldowns triggered HecateSpokeRecently")
  eq(g.SessionState.GlobalCooldowns.SoMoteItBeUtteredRecently, 100.0, "parent Cooldowns triggered SoMoteItBeUtteredRecently")
  eq(g.GameState.GlobalCooldowns.SoMoteItBeUtteredRecently, 100.0, "monotonic clock recorded local cooldown timestamp")
  eq(#cooldowns, 2, "both parent cooldowns triggered via TriggerCooldown")

  local sawFollowup, sawPost = false, false
  for _, entry in ipairs(calls) do
    if entry == "followup:/VO/Melinoe_3918" then sawFollowup = true end
    if entry == "post:after_hecate" then sawPost = true end
  end
  ok(sawFollowup, "PlayedThreadedFunctionName CauldronCastingVoiceLines dispatched")
  ok(sawPost, "PostLineFunctionName dispatched")

  -- Monotonic clock cooldown gate: 10s later (< 30s) must be blocked by SoMoteItBeUtteredRecently!
  g._worldTime = 110.0
  local rBlocked = AuthSink.commitSilencedAudio(g, "PlayVoiceLines", hecateGroup)
  eq(rBlocked.committed, 0, "replaying within 30s cooldown window is blocked")
  eq(g.GameState.SpeechRecord["/VO/Hecate_0065"], 1, "SpeechRecord unchanged while on cooldown")

  -- 35s after initial trigger (>= 30s): eligible again!
  g._worldTime = 135.0
  local rAfterCd = AuthSink.commitSilencedAudio(g, "PlayVoiceLines", hecateGroup)
  eq(rAfterCd.committed, 1, "replaying after 30s cooldown window succeeds")
  eq(g.GameState.SpeechRecord["/VO/Hecate_0065"], 2, "Hecate cue recorded a second time after cooldown expiry")

  -- Verify global g.OnLinePlayedSomething is invoked with retail (line, source, args, originalArgs) signature
  local onPlayedSaw = {}
  g.OnLinePlayedSomething = function(line, source, args, origArgs)
    onPlayedSaw[#onPlayedSaw + 1] = {
      cue = line and line.Cue,
      hasParent = type(args) == "table" and type(args.ParentLines) == "table" and #args.ParentLines >= 1,
      origArgsOk = type(origArgs) == "table",
    }
  end
  local rHook = AuthSink.commitSilencedAudio(g, "PlayVoiceLines", {
    TriggerCooldowns = { "TestParentCD" },
    { Cue = "/VO/OnPlayedCheck_01" },
  })
  eq(rHook.committed, 1, "OnLinePlayedSomething test committed")
  eq(#onPlayedSaw, 1, "global g.OnLinePlayedSomething invoked once")
  eq(onPlayedSaw[1].cue, "/VO/OnPlayedCheck_01", "OnLinePlayedSomething received line")
  eq(onPlayedSaw[1].hasParent, true, "OnLinePlayedSomething received args.ParentLines")
  eq(onPlayedSaw[1].origArgsOk, true, "OnLinePlayedSomething received originalArgs")
end)

-- ============================================================================
-- Test 7: Astra R8 Major #4 — Retail RandomRemaining Voice Group Rotation &
--         Per-Cue LastPlayedRandomLines Parity (AudioLogic.lua:865-867, 923-950)
-- ============================================================================
runTest("7. Astra R8 #4: AuthSink RandomRemaining rotates without consecutive repeats, keys LastPlayedRandomLines[cue]=true, resets exhausted pool & uses retail RandomInt", function()
  -- 7a. Two eligible lines {A, B} over 5 commits with NO RandomInt/GetGlobalRng on g (exact r8_random.lua shape):
  --     NEVER emits consecutive repeats (impossible in retail), ALWAYS keys LastPlayedRandomLines[cue] == true!
  local g2 = {
    CurrentRun = { Hero = {}, CurrentRoom = {} },
    GameState = {},
    SessionState = {},
  }
  local env2 = makeModEnv(g2, { authorityPresentation = false })
  local AuthSink2 = env2.import("hack/auth_sink.lua")
  local group2 = { RandomRemaining = true, { Cue = "A" }, { Cue = "B" } }
  local seq2 = {}
  for i = 1, 5 do
    local r = AuthSink2.commitSilencedAudio(g2, "PlayVoiceLines", group2)
    eq(r.committed, 1, ("commit %d committed 1 cue"):format(i))
    local cue = r.cues[1]
    ok(cue == "A" or cue == "B", "emitted cue is A or B")
    eq(g2.GameState.LastPlayedRandomLines[cue], true, ("commit %d set LastPlayedRandomLines[%s] == true"):format(i, cue))
    local other = (cue == "A") and "B" or "A"
    eq(g2.GameState.LastPlayedRandomLines[other], nil, ("commit %d cleared previous LastPlayedRandomLines[%s]"):format(i, other))
    if i > 1 then
      ok(cue ~= seq2[i - 1], ("commit %d must not repeat previous cue %s"):format(i, tostring(seq2[i - 1])))
    end
    seq2[i] = cue
  end
  eq(g2.GameState.SpeechRecord.A + g2.GameState.SpeechRecord.B, 5, "total SpeechRecord count == 5")
  ok(g2.GameState.SpeechRecord.A >= 2 and g2.GameState.SpeechRecord.B >= 2, "both A and B rotated across 5 commits")

  -- 7b. Three eligible lines {A, B, C} with deterministic retail g.RandomInt:
  --     cycles all 3 before repeating, clears exhausted PlayedRandomLines, never repeats across cycle reset!
  local picks = { 2, 2, 1, 2, 1, 1 } -- pick idx: B (of A,B,C), C (of A,C), A (of A), C (of B,C after reset!), A (of A,B), B (of B)
  local pickCursor = 0
  local g3 = {
    CurrentRun = { Hero = {}, CurrentRoom = {} },
    GameState = {},
    SessionState = {},
    RandomInt = function(lo, hi)
      pickCursor = pickCursor + 1
      local v = picks[pickCursor] or lo
      if v < lo then v = lo end
      if v > hi then v = hi end
      return v
    end,
  }
  local env3 = makeModEnv(g3, { authorityPresentation = false })
  local AuthSink3 = env3.import("hack/auth_sink.lua")
  local group3 = { RandomRemaining = true, { Cue = "A" }, { Cue = "B" }, { Cue = "C" } }
  local expected3 = { "B", "C", "A", "C", "A", "B" }
  for i = 1, #expected3 do
    local r = AuthSink3.commitSilencedAudio(g3, "PlayVoiceLines", group3)
    eq(r.cues[1], expected3[i], ("3-line rotation step %d"):format(i))
    eq(g3.GameState.LastPlayedRandomLines[expected3[i]], true, ("3-line step %d LastPlayedRandomLines[%s] == true"):format(i, expected3[i]))
  end
  eq(pickCursor, 6, "g.RandomInt invoked on every RandomRemaining selection")
end)

io.write(("\n=== W7-C Audio RNG Parity: %d passed, %d failed (%.3fs) ===\n"):format(
  passed, failed, os.clock() - t0))
if failed > 0 then os.exit(1) end
