-- tests/d137_w6/run_w6_audio_save_tests.lua
-- D137 v0.2.0 Wave-6B Regression Suite:
--   1. Astra Major #5: Silenced Audio ChanceToPlay probability gate (group & line,
--      retail AudioLogic.lua:1214-1218 parity, single-sample no-double-roll,
--      boundary <=0 / >=1, deterministic RNG fallback, deterministic-first ordering,
--      SuccessiveChanceToPlay / ChanceToPlayAgain / PlayVoiceLine / playTextLines).
--   2. Astra Major #6: Pre-join retail StoredGameState ownership across seat_personal.lua
--      and h2t_save.lua (retail BountyLogic.lua StoredGameStateInit before first Ctx.refresh,
--      primary seat ownership, zero template/seat-2 leakage, consumption clearing without
--      resurrection, H2TSave/H2TSaveRestoreOnce round-trip, placeholder->named transfer,
--      and parked Crossroads seat-2-first isolation).
--
-- Run: texlua tests/d137_w6/run_w6_audio_save_tests.lua [Content/Scripts] [scratch_dir]

local t0 = os.clock()
local arg0 = (arg and arg[0]) or "tests/d137_w6/run_w6_audio_save_tests.lua"
local root = arg0:match("^(.*)[/\\]tests[/\\]d137_w6[/\\]run_w6_audio_save_tests%.lua$") or "."
package.path = root .. "/?.lua;" .. root .. "/?/init.lua;" .. package.path

local DEFAULT_SCRIPTS = "C:\\Program Files (x86)\\Steam\\steamapps\\common\\Hades II\\Content\\Scripts"
local scriptsDir = (arg and arg[1] and arg[1] ~= "") and arg[1] or DEFAULT_SCRIPTS
local scratchBase = (arg and arg[2] and arg[2] ~= "") and arg[2]
  or os.getenv("AGENT_SERVER_TMP")
  or (root .. "\\.tmp_w6b")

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

-- ============================================================================
-- Test 1a: Astra Major #5 — Real Retail AudioLogic.lua IsVoiceLineEligible Parity
-- ============================================================================
runTest("1a. Astra #5: AuthSink.commitSilencedAudio matches real retail AudioLogic.lua IsVoiceLineEligible on line & group ChanceToPlay (single sample, no double roll)", function()
  ok(hasRetailScripts(scriptsDir), "installed retail Content/Scripts required at " .. scriptsDir)

  local rollResult = false
  local rollCalls = 0
  local lastChanceArg = nil
  local function controlledChance(c)
    rollCalls = rollCalls + 1
    lastChanceArg = c
    return rollResult
  end

  local voiceEnv = setmetatable({
    RandomChance = controlledChance,
    IsGameStateEligible = function() return true end,
    GameState = { SpeechRecord = {}, SpeechRecordContexts = {} },
    CurrentRun = { SpeechRecord = {}, SpeechRecordContexts = {} },
  }, { __index = _G })
  loadRetailFunction(scriptsDir, "AudioLogic.lua", "IsVoiceLineEligible", voiceEnv)
  ok(type(voiceEnv.IsVoiceLineEligible) == "function", "loaded retail AudioLogic.lua:IsVoiceLineEligible")

  local g = {
    GameState = { SpeechRecord = {}, SpeechRecordContexts = {} },
    CurrentRun = { Hero = { ObjectId = 1 }, CurrentRoom = { Name = "F_Combat01", SpeechRecord = {} }, SpeechRecord = {}, SpeechRecordContexts = {} },
    RandomChance = controlledChance,
    IsGameStateEligible = function() return true end,
  }
  local env = makeModEnv(g, { authorityPresentation = false })
  local AuthSink = env.import("hack/auth_sink.lua")

  -- Part A: Exact Astra r3-retail.lua single-line ChanceToPlay = 0.5 case
  local line = { Cue = "/VO/R3", ChanceToPlay = 0.5 }

  rollResult = false
  rollCalls = 0
  local retailFail = voiceEnv.IsVoiceLineEligible(line, nil, nil, nil, {})
  eq(retailFail, false, "retail IsVoiceLineEligible returns false on failing RandomChance")
  eq(rollCalls, 1, "retail sampled once")

  rollCalls = 0
  local prodFail = AuthSink.commitSilencedAudio(g, "PlayVoiceLines", { line })
  eq(prodFail.committed, 0, "AuthSink commits 0 on failing ChanceToPlay")
  eq(g.GameState.SpeechRecord["/VO/R3"], nil, "SpeechRecord remains empty on failing ChanceToPlay")
  eq(rollCalls, 1, "production sampled RandomChance strictly once")
  eq(lastChanceArg, 0.5, "RandomChance received exact 0.5")

  -- Flip to passing random -> 100% parity with retail!
  rollResult = true
  rollCalls = 0
  local retailPass = voiceEnv.IsVoiceLineEligible(line, nil, nil, nil, {})
  eq(retailPass, true, "retail IsVoiceLineEligible returns true on passing RandomChance")

  rollCalls = 0
  local prodPass = AuthSink.commitSilencedAudio(g, "PlayVoiceLines", { line })
  eq(prodPass.committed, 1, "AuthSink commits 1 on passing ChanceToPlay")
  eq(g.GameState.SpeechRecord["/VO/R3"], 1, "SpeechRecord recorded count 1 on passing ChanceToPlay")
  eq(rollCalls, 1, "production sampled RandomChance strictly once on pass")

  -- Part B: Real retail AudioData.lua:4060-4090 group shape (ChanceToPlay = 0.75 on group)
  local group = {
    BreakIfPlayed = true,
    RandomRemaining = true,
    PlayOnceFromTableThisRun = true,
    ChanceToPlay = 0.75,
    { Cue = "/VO/Melinoe_0283", Text = "Lost too much blood..." },
    { Cue = "/VO/Melinoe_0284", Text = "That was careless." },
    { Cue = "/VO/Melinoe_0285", Text = "Ungh..." },
  }

  rollResult = false
  rollCalls = 0
  eq(voiceEnv.IsVoiceLineEligible(group, nil, nil, nil, {}), false, "retail rejects group when ChanceToPlay=0.75 fails")

  rollCalls = 0
  local grpFail = AuthSink.commitSilencedAudio(g, "PlayVoiceLines", group)
  eq(grpFail.committed, 0, "AuthSink commits 0 when group ChanceToPlay=0.75 fails")
  eq(rollCalls, 1, "group ChanceToPlay sampled strictly ONCE (no double-roll between AuthSink and AudioDecouple)")
  eq(lastChanceArg, 0.75, "group RandomChance received 0.75")
  eq(g.GameState.SpeechRecord["/VO/Melinoe_0283"], nil, "no child cue committed on group fail")
  eq(g.GameState.SpeechRecord["/VO/Melinoe_0284"], nil, "no child cue committed on group fail")

  rollResult = true
  rollCalls = 0
  eq(voiceEnv.IsVoiceLineEligible(group, nil, nil, nil, {}), true, "retail accepts group when ChanceToPlay=0.75 passes")

  rollCalls = 0
  local grpPass = AuthSink.commitSilencedAudio(g, "PlayVoiceLines", group)
  eq(grpPass.committed, 1, "AuthSink commits 1 when group ChanceToPlay=0.75 passes")
  eq(rollCalls, 1, "group ChanceToPlay sampled strictly ONCE on pass (no p^2 bug)")
  ok(grpPass.cues[1] ~= nil and g.GameState.SpeechRecord[grpPass.cues[1]] == 1, "selected group cue recorded")
end)

-- ============================================================================
-- Test 1b: Astra Major #5 — Boundaries (<=0 / >=1), Deterministic RNG Fallbacks,
--          Deterministic-First Sampling Order, & PlayVoiceLine / PlayTextLines
-- ============================================================================
runTest("1b. Astra #5: ChanceToPlay boundaries (<=0 / >=1), rng:nextFloat / clock RNG fallback, deterministic-first sampling order & SuccessiveChanceToPlay", function()
  local g = {
    GameState = { SpeechRecord = {}, TextLinesRecord = {} },
    CurrentRun = { Hero = { ObjectId = 1 }, CurrentRoom = { Name = "F_Combat01", SpeechRecord = {} }, SpeechRecord = {} },
  }
  local env = makeModEnv(g, { authorityPresentation = false })
  local AudioDecouple = env.import("core/audio_decouple.lua")
  local AuthSink = env.import("hack/auth_sink.lua")

  -- 1. Boundary guarantees: <= 0.0 ALWAYS rejected, >= 1.0 ALWAYS accepted regardless of RandomChance
  local calls = 0
  g.RandomChance = function() calls = calls + 1; return true end
  local rZero = AuthSink.commitSilencedAudio(g, "PlayVoiceLines", { { Cue = "/VO/Zero", ChanceToPlay = 0.0 } })
  local rNeg = AuthSink.commitSilencedAudio(g, "PlayVoiceLines", { { Cue = "/VO/Neg", ChanceToPlay = -0.25 } })
  eq(rZero.committed, 0, "ChanceToPlay=0.0 always rejected")
  eq(rNeg.committed, 0, "ChanceToPlay=-0.25 always rejected")
  eq(calls, 0, "ChanceToPlay<=0 short-circuits without calling RandomChance")

  g.RandomChance = function() calls = calls + 1; return false end
  local rOne = AuthSink.commitSilencedAudio(g, "PlayVoiceLines", { { Cue = "/VO/One", ChanceToPlay = 1.0 } })
  local rOver = AuthSink.commitSilencedAudio(g, "PlayVoiceLines", { { Cue = "/VO/Over", ChanceToPlay = 1.5 } })
  eq(rOne.committed, 1, "ChanceToPlay=1.0 always accepted")
  eq(rOver.committed, 1, "ChanceToPlay=1.5 always accepted")
  eq(calls, 0, "ChanceToPlay>=1 short-circuits without calling RandomChance")

  -- 2. Retail AudioLogic.lua:1214-1271 guard order: ChanceToPlay runs BEFORE
  -- GameStateRequirements (:1220) and PlayOnce (:1271) to keep RNG cursors 1:1 with retail.
  calls = 0
  g.RandomChance = function() calls = calls + 1; return true end
  local gatedLine = {
    Cue = "/VO/OrderCheck",
    PlayOnce = true,
    ChanceToPlay = 0.5,
    GameStateRequirements = {
      { PathTrue = { "GameState", "TextLinesRecord", "RequiredFlag" } },
    },
  }
  -- Requirement unmet -> retail samples ChanceToPlay first, then rejects on GameStateRequirements
  local rReqFail = AuthSink.commitSilencedAudio(g, "PlayVoiceLines", { gatedLine })
  eq(rReqFail.committed, 0, "unmet requirement skips line")
  eq(calls, 1, "ChanceToPlay sampled before GameStateRequirements (retail AudioLogic.lua:1214->1220)")

  -- Requirement met -> samples RandomChance once and commits
  g.GameState.TextLinesRecord.RequiredFlag = true
  local rReqPass = AuthSink.commitSilencedAudio(g, "PlayVoiceLines", { gatedLine })
  eq(rReqPass.committed, 1, "met requirement + passing chance commits")
  eq(calls, 2, "ChanceToPlay sampled once on passing evaluation")

  -- Replay PlayOnce -> retail samples ChanceToPlay (:1214) before rejecting on PlayOnce (:1271)
  local rPlayOnce = AuthSink.commitSilencedAudio(g, "PlayVoiceLines", { gatedLine })
  eq(rPlayOnce.committed, 0, "PlayOnce blocks second commit")
  eq(calls, 3, "ChanceToPlay sampled before PlayOnce (retail AudioLogic.lua:1214->1271)")

  -- 3. Fallback to rng:nextFloat() when RandomChance is absent
  local nextVal = 0.7
  local ctxRng = {
    rng = { nextFloat = function() return nextVal end },
    state = { GameState = { SpeechRecord = {} }, CurrentRun = { Hero = {}, CurrentRoom = {} } },
  }
  local rRngFail = AudioDecouple.playVoiceLines(ctxRng, { { Cue = "/VO/RngLine", ChanceToPlay = 0.5 } })
  eq(rRngFail.committed, 0, "rng:nextFloat()=0.7 >= 0.5 rejects")
  nextVal = 0.2
  local rRngPass = AudioDecouple.playVoiceLines(ctxRng, { { Cue = "/VO/RngLine", ChanceToPlay = 0.5 } })
  eq(rRngPass.committed, 1, "rng:nextFloat()=0.2 < 0.5 accepts")

  -- 4. Deterministic clock PRNG stream gives 100% identical results across headless & headed
  local function makeDetClock(seed)
    local s = seed
    return {
      random = function()
        s = (s * 1664525 + 1013904223) % 4294967296
        return s / 4294967296
      end,
    }
  end
  local function runWithSeed(handleVal)
    local clk = makeDetClock(424242)
    local c = {
      clock = clk,
      env = { PlaySpeech = function() return handleVal end },
      state = { GameState = { SpeechRecord = {} }, CurrentRun = { Hero = {}, CurrentRoom = {} } },
    }
    local hits = {}
    for i = 1, 20 do
      local r = AudioDecouple.playVoiceLines(c, { ChanceToPlay = 0.5, { Cue = "/VO/Stream_" .. i } })
      hits[i] = r.committed
    end
    return hits, c.state.GameState.SpeechRecord
  end
  local h0, sr0 = runWithSeed(0)
  local h1, sr1 = runWithSeed(99)
  local totalHits = 0
  for i = 1, 20 do
    eq(h0[i], h1[i], "headless vs headed deterministic clock RNG parity at i=" .. i)
    eq(sr0["/VO/Stream_" .. i], sr1["/VO/Stream_" .. i], "SpeechRecord parity at i=" .. i)
    totalHits = totalHits + h0[i]
  end
  ok(totalHits > 0 and totalHits < 20, "0.5 probability produced realistic mix (" .. totalHits .. "/20)")

  -- 5. SuccessiveChanceToPlay & ChanceToPlayAgain + PlayVoiceLine + playTextLines
  local allowRepeat = false
  g.RandomChance = function() return allowRepeat end
  local repeatGroup = {
    SuccessiveChanceToPlay = 0.3,
    { Cue = "/VO/RepeatA" },
  }
  -- First play: not yet in SpeechRecord -> SuccessiveChanceToPlay does not block
  eq(AuthSink.commitSilencedAudio(g, "PlayVoiceLines", repeatGroup).committed, 1, "first play passes SuccessiveChanceToPlay")
  -- Second play: already in SpeechRecord + RandomChance=false -> blocked!
  eq(AuthSink.commitSilencedAudio(g, "PlayVoiceLines", repeatGroup).committed, 0, "second play blocked by failing SuccessiveChanceToPlay")
  allowRepeat = true
  eq(AuthSink.commitSilencedAudio(g, "PlayVoiceLines", repeatGroup).committed, 1, "second play passes when SuccessiveChanceToPlay succeeds")

  -- PlayVoiceLine direct single-line ChanceToPlay
  allowRepeat = false
  eq(AuthSink.commitSilencedAudio(g, "PlayVoiceLine", { Cue = "/VO/SingleVL", ChanceToPlay = 0.5 }).committed, 0, "PlayVoiceLine blocked on false")
  allowRepeat = true
  eq(AuthSink.commitSilencedAudio(g, "PlayVoiceLine", { Cue = "/VO/SingleVL", ChanceToPlay = 0.5 }).committed, 1, "PlayVoiceLine committed on true")

  -- playTextLines ChanceToPlay
  local ctxText = {
    randomChance = function() return false end,
    state = { GameState = {}, CurrentRun = { Hero = {}, CurrentRoom = {} } },
  }
  eq(AudioDecouple.playTextLines(ctxText, "TL_Chance", { ChanceToPlay = 0.5, Cue = "/VO/TL" }).played, false, "playTextLines rejects failing ChanceToPlay")
  ctxText.randomChance = function() return true end
  eq(AudioDecouple.playTextLines(ctxText, "TL_Chance", { ChanceToPlay = 0.5, Cue = "/VO/TL" }).played, true, "playTextLines accepts passing ChanceToPlay")
end)

-- ============================================================================
-- Helper: Boot full retail BountyLogic.lua authority for Astra Major #6 tests
-- ============================================================================
local function bootRetailAuthority(saveDir)
  local g = dofile(root .. "/tests/lib/stock_world.lua")(scriptsDir)
  local function noop() end
  for _, fn in ipairs({
    "ResourceGainPresentation", "ResourceSpendPresentation", "PlayVoiceLines",
    "CheckQuestStatus", "ShrineUpgradeExtractValues", "GetCurrentMetaUpgradeCost",
    "GetTotalSpentShrinePoints",
  }) do
    g[fn] = noop
  end
  g.LoadMap = nil
  local equipped = {}
  g.EquipPlayerWeapon = function(weaponData, _)
    equipped[#equipped + 1] = {
      heroId = g.CurrentRun and g.CurrentRun.Hero and g.CurrentRun.Hero.ObjectId,
      weapon = weaponData and weaponData.Name,
    }
    g.GameState.PrimaryWeaponName = weaponData and weaponData.Name
  end
  g.GameState = {}
  g.GameStateInit()
  g.InitializeMetaUpgradeState()
  g.CurrentRun = {}
  g.RunStateInit()
  g.MapStateInit()
  g.SessionMapStateInit()
  g.SessionState = g.SessionState or { MapLoads = 1 }

  local h1 = g.CreateNewHero(nil, { WeaponName = "WeaponDagger" })
  local h2 = g.CreateNewHero(nil, { WeaponName = "WeaponStaffSwing" })
  h1.ObjectId, h2.ObjectId = 40001, 40002
  g.CurrentRun.Hero = h1
  g.CurrentRun.CurrentRoom = { Name = "F_Combat01", Encounter = {} }

  local env = makeModEnv(g, {
    authorityPresentation = false,
    h2tSaveEnabled = saveDir ~= nil,
    h2tSaveRestore = saveDir ~= nil,
    h2tSaveDir = saveDir,
  })
  local Session = env.import("protocol/session.lua")
  local Game = env.import("hack/game.lua")
  local Ctx = env.import("hack/seat_context.lua")
  local Hooks = env.import("hack/hooks.lua")
  local Personal = env.import("hack/seat_personal.lua")
  local AuthSink = env.import("hack/auth_sink.lua")

  local session = Session.new("serve", 4)
  Session.join(session, "Alice")
  Session.join(session, "Bob")
  local game = Game.new(session)
  local heroes = { [1] = h1, [2] = h2 }
  function game:SeatHero(seat) return heroes[seat] end

  local s = game:SeatContext()
  local reg = game:Hooks()
  assert(Ctx.setMode(s, g, "on", reg))
  Ctx.scoped(Ctx.new(), g.CurrentRun, h1, g.UpdateHeroTraitDictionary)
  Ctx.scoped(Ctx.new(), g.CurrentRun, h2, g.UpdateHeroTraitDictionary)

  return {
    g = g, env = env, game = game, s = s, reg = reg, heroes = heroes,
    Ctx = Ctx, Hooks = Hooks, Personal = Personal, AuthSink = AuthSink,
    equipped = equipped,
  }
end

-- ============================================================================
-- Test 2a: Astra Major #6 — Pre-Join Retail StoredGameState Ownership & Restore
-- ============================================================================
runTest("2a. Astra #6: pre-join retail StoredGameStateInit before first Ctx.refresh transfers to seat 1, restores WeaponAxe via retail RestorePackagedBountyGameState, never leaks to template/seat 2, never resurrects", function()
  ok(hasRetailScripts(scriptsDir), "installed retail Content/Scripts required at " .. scriptsDir)
  local a1 = bootRetailAuthority(nil)

  -- Retail single-player game enters a Packaged Bounty BEFORE multiplayer Ctx.refresh!
  a1.g.GameState.PrimaryWeaponName = "WeaponAxe"
  a1.g.GameState.LastAwardTrait = "ForceAthenaBoonKeepsake"
  a1.g.GameState.ShrineUpgrades.EnemyDamageShrineUpgrade = 4
  a1.g.GameState.ActiveShrineBounty = "Bounty_PreJoinTrial"
  a1.g.StoredGameStateInit(a1.g.GameState)
  eq(a1.g.StoredGameState.PrimaryWeaponName, "WeaponAxe", "pre-join retail StoredGameStateInit created WeaponAxe")

  -- Simulate bounty equipping temporary trial weapon before multiplayer bind
  a1.g.GameState.PrimaryWeaponName = "WeaponTorch"

  -- First Ctx.refresh binds primary seat 1 (Alice) and secondary seat 2 (Bob)
  a1.Ctx.refresh(a1.s, a1.g, 1, { [2] = a1.heroes[2] }, { [1] = true, [2] = true }, { [1] = "Alice", [2] = "Bob" })

  -- Template MUST NOT hold Alice's pre-join backup!
  eq(a1.s.personal.templateStoredGameState, nil, "templateStoredGameState stays nil (no template copy)")
  eq(a1.s.personal.players["Alice"].StoredGameState.PrimaryWeaponName, "WeaponAxe", "Alice owns pre-join StoredGameState")

  -- Secondary seat 2 (Bob) MUST NEVER inherit Alice's pre-join WeaponAxe backup!
  a1.AuthSink.withSeat(a1.game, 2, function()
    eq(rawget(a1.g, "StoredGameState"), nil, "seat 2 sees nil StoredGameState (never inherits Alice's WeaponAxe)")
    a1.g.RestorePackagedBountyGameState()
    eq(#a1.equipped, 0, "seat 2 RestorePackagedBountyGameState does NOT equip WeaponAxe")
  end)
  eq(a1.s.personal.players["Bob"].StoredGameState, nil, "Bob stored record stays nil")

  -- Primary seat 1 (Alice) sees WeaponAxe and restores cleanly via REAL retail RestorePackagedBountyGameState()
  a1.AuthSink.withSeat(a1.game, 1, function()
    local stored = rawget(a1.g, "StoredGameState")
    ok(type(stored) == "table", "seat 1 live g.StoredGameState is non-nil")
    eq(stored.PrimaryWeaponName, "WeaponAxe", "seat 1 live g.StoredGameState is WeaponAxe")
    eq(stored.LastAwardTrait, "ForceAthenaBoonKeepsake", "seat 1 keepsake preserved")
    a1.g.RestorePackagedBountyGameState()
    eq(rawget(a1.g, "StoredGameState"), nil, "retail RestorePackagedBountyGameState cleared live g.StoredGameState")
    eq(#a1.equipped, 1, "EquipPlayerWeapon invoked once for Alice")
    eq(a1.equipped[1].heroId, 40001, "EquipPlayerWeapon targeted seat 1 hero")
    eq(a1.equipped[1].weapon, "WeaponAxe", "Alice restored WeaponAxe")
    eq(a1.g.GameState.LastAwardTrait, "ForceAthenaBoonKeepsake", "Alice restored keepsake")
    eq(a1.g.GameState.ShrineUpgrades.EnemyDamageShrineUpgrade, 4, "Alice restored ShrineUpgrades")
    eq(a1.g.GameState.ActiveShrineBounty, "Bounty_PreJoinTrial", "Alice restored ActiveShrineBounty")
  end)

  -- Sync check: Alice's stored backup is now cleared and MUST NEVER resurrect across seat switches!
  eq(a1.s.personal.players["Alice"].StoredGameState, nil, "Alice stored backup cleared after consumption")
  a1.AuthSink.withSeat(a1.game, 2, function()
    eq(rawget(a1.g, "StoredGameState"), nil, "seat 2 still nil")
  end)
  a1.AuthSink.withSeat(a1.game, 1, function()
    eq(rawget(a1.g, "StoredGameState"), nil, "seat 1 consumed backup NEVER resurrects")
    a1.g.RestorePackagedBountyGameState()
    eq(#a1.equipped, 1, "second RestorePackagedBountyGameState is a no-op")
  end)

  a1.Ctx.detach(a1.s, a1.g)
  a1.Hooks.uninstall(a1.reg, a1.g)
end)

-- ============================================================================
-- Test 2b: Astra Major #6 — H2TSave & H2TSaveRestoreOnce Round-Trip of Pre-Join Backup
-- ============================================================================
runTest("2b. Astra #6: H2TSave preserves unconsumed pre-join StoredGameState strictly for seat 1 (no seat 2 leakage), and post-consume save stays cleared", function()
  ok(hasRetailScripts(scriptsDir), "installed retail Content/Scripts required at " .. scriptsDir)
  local saveDir = scratchBase .. "\\w6b_prejoin_save_" .. tostring(os.time()) .. "_" .. tostring(math.random(1000, 9999))
  os.execute('mkdir "' .. saveDir .. '" >NUL 2>&1')

  -- Authority 1: pre-join StoredGameStateInit BEFORE Ctx.refresh, bind seats, save BEFORE consuming!
  local a1 = bootRetailAuthority(saveDir)
  a1.g.GameState.PrimaryWeaponName = "WeaponAxe"
  a1.g.GameState.LastAwardTrait = "ForceHermesBoonKeepsake"
  a1.g.GameState.ShrineUpgrades.EnemyDamageShrineUpgrade = 2
  a1.g.GameState.ActiveShrineBounty = "Bounty_PreJoinSave"
  a1.g.StoredGameStateInit(a1.g.GameState)

  a1.Ctx.refresh(a1.s, a1.g, 1, { [2] = a1.heroes[2] }, { [1] = true, [2] = true }, { [1] = "Alice", [2] = "Bob" })
  local saved, err = a1.game:H2TSave("F_Combat01")
  ok(saved ~= nil, "H2TSave succeeded: " .. tostring(err))
  local doc = assert(a1.game:H2TSaveRead())
  ok(type(doc.storedGameState) == "table", "saved doc contains storedGameState")
  eq(doc.storedGameState.personal.Alice.primaryWeapon, "WeaponAxe", "saved doc assigns WeaponAxe to Alice")
  eq(doc.storedGameState.personal.Bob, nil, "saved doc has NO StoredGameState for Bob")
  eq(doc.storedGameState.personal._default, nil, "saved doc has NO _default pollution")
  a1.Ctx.detach(a1.s, a1.g)
  a1.Hooks.uninstall(a1.reg, a1.g)

  -- Authority 2: fresh boot, restore save, bind seats (including secondary seat RestoreSeatStoredGameState)
  local a2 = bootRetailAuthority(saveDir)
  rawset(a2.g, "StoredGameState", nil)
  a2.game:H2TSaveRestoreOnce()
  eq(a2.game.h2tRestore and a2.game.h2tRestore.result, "restored", "Authority 2 restored save")
  a2.Ctx.refresh(a2.s, a2.g, 1, { [2] = a2.heroes[2] }, { [1] = true, [2] = true }, { [1] = "Alice", [2] = "Bob" })
  eq(a2.game:RestoreSeatStoredGameState(2, { applyGlobal = false }), nil, "RestoreSeatStoredGameState(2) returns nil (never inherits Alice's backup)")

  -- Seat 2 MUST stay nil
  a2.AuthSink.withSeat(a2.game, 2, function()
    eq(rawget(a2.g, "StoredGameState"), nil, "Authority 2 seat 2 sees nil StoredGameState")
  end)

  -- Seat 1 restores WeaponAxe cleanly via retail RestorePackagedBountyGameState!
  a2.AuthSink.withSeat(a2.game, 1, function()
    ok(type(rawget(a2.g, "StoredGameState")) == "table", "Authority 2 seat 1 sees restored pre-join StoredGameState")
    eq(a2.g.StoredGameState.PrimaryWeaponName, "WeaponAxe", "Authority 2 seat 1 weapon is WeaponAxe")
    eq(a2.g.StoredGameState.LastAwardTrait, "ForceHermesBoonKeepsake", "Authority 2 seat 1 keepsake preserved")
    eq(a2.g.StoredGameState.ActiveShrineBounty, "Bounty_PreJoinSave", "Authority 2 seat 1 bounty preserved")
    a2.g.RestorePackagedBountyGameState()
    eq(rawget(a2.g, "StoredGameState"), nil, "Authority 2 seat 1 cleared live StoredGameState")
    eq(#a2.equipped, 1, "Authority 2 equipped WeaponAxe for Alice")
    eq(a2.equipped[1].weapon, "WeaponAxe", "Authority 2 restored WeaponAxe")
  end)

  -- Save AGAIN after consumption -> Authority 3 must see nil for BOTH seats (zero resurrection!)
  local saved2, err2 = a2.game:H2TSave("F_Combat01")
  ok(saved2 ~= nil, "post-consume H2TSave succeeded: " .. tostring(err2))
  local doc2 = assert(a2.game:H2TSaveRead())
  eq(doc2.storedGameState, nil, "post-consume saved doc has nil storedGameState")
  a2.Ctx.detach(a2.s, a2.g)
  a2.Hooks.uninstall(a2.reg, a2.g)

  local a3 = bootRetailAuthority(saveDir)
  rawset(a3.g, "StoredGameState", nil)
  a3.game:H2TSaveRestoreOnce()
  a3.Ctx.refresh(a3.s, a3.g, 1, { [2] = a3.heroes[2] }, { [1] = true, [2] = true }, { [1] = "Alice", [2] = "Bob" })
  a3.AuthSink.withSeat(a3.game, 1, function()
    eq(rawget(a3.g, "StoredGameState"), nil, "Authority 3 seat 1 stays nil after consumed save")
  end)
  a3.AuthSink.withSeat(a3.game, 2, function()
    eq(rawget(a3.g, "StoredGameState"), nil, "Authority 3 seat 2 stays nil after consumed save")
  end)
  a3.Ctx.detach(a3.s, a3.g)
  a3.Hooks.uninstall(a3.reg, a3.g)

  os.remove(saveDir .. "\\h2tsave.cur")
  os.remove(saveDir .. "\\h2tsave.prev")
  os.remove(saveDir .. "\\h2tsave.tmp")
  os.execute('rmdir "' .. saveDir .. '" >NUL 2>&1')
end)

-- ============================================================================
-- Test 2c: Astra Major #6 — Placeholder->Named Transfer & Parked Seat-2-First Isolation
-- ============================================================================
runTest("2c. Astra #6: pre-join StoredGameState transfers cleanly from unnamed placeholder seat1 -> Alice, and parked seat-2-first hold never steals seat 1's backup", function()
  ok(hasRetailScripts(scriptsDir), "installed retail Content/Scripts required at " .. scriptsDir)

  -- Part 1: Ctx.refresh runs BEFORE Alice sends hello (placeholder "seat1"), then Alice binds seat 1
  local a1 = bootRetailAuthority(nil)
  a1.g.GameState.PrimaryWeaponName = "WeaponAxe"
  a1.g.StoredGameStateInit(a1.g.GameState)
  a1.Ctx.refresh(a1.s, a1.g, 1, {}, { [1] = true }, {})
  eq(rawget(a1.g, "StoredGameState").PrimaryWeaponName, "WeaponAxe", "placeholder seat1 retains live WeaponAxe before hello")

  -- Now Alice and Bob identify themselves
  a1.Ctx.refresh(a1.s, a1.g, 1, { [2] = a1.heroes[2] }, { [1] = true, [2] = true }, { [1] = "Alice", [2] = "Bob" })
  eq(a1.s.personal.players["seat1"].StoredGameState, nil, "placeholder seat1 relinquished pre-join backup")
  eq(a1.s.personal.players["Alice"].StoredGameState.PrimaryWeaponName, "WeaponAxe", "Alice received transferred pre-join backup")
  a1.AuthSink.withSeat(a1.game, 2, function()
    eq(rawget(a1.g, "StoredGameState"), nil, "Bob still nil after placeholder->Alice transfer")
  end)
  a1.AuthSink.withSeat(a1.game, 1, function()
    eq(rawget(a1.g, "StoredGameState").PrimaryWeaponName, "WeaponAxe", "Alice live WeaponAxe intact")
    a1.g.RestorePackagedBountyGameState()
    eq(a1.equipped[1].weapon, "WeaponAxe", "Alice restored WeaponAxe after placeholder transfer")
  end)
  a1.Ctx.detach(a1.s, a1.g)
  a1.Hooks.uninstall(a1.reg, a1.g)

  -- Part 2: Parked authority where seat 2 holds BEFORE seat 1 ever switches!
  local a2 = bootRetailAuthority(nil)
  a2.g.GameState.PrimaryWeaponName = "WeaponAxe"
  a2.g.StoredGameStateInit(a2.g.GameState)
  a2.Personal.bind(a2.s.personal, a2.g, { [1] = "Alice", [2] = "Bob" }, { [1] = true, [2] = true })
  a2.Personal.park(a2.s.personal, a2.g)
  eq(rawget(a2.g, "StoredGameState"), nil, "parked authority hides live StoredGameState")

  -- Seat 2 (Bob) holds first: MUST NOT steal seat 1's pre-join backup!
  a2.Personal.hold(a2.s.personal, a2.g, 2)
  eq(rawget(a2.g, "StoredGameState"), nil, "seat 2 holding first gets nil (cannot steal seat 1 pre-join backup)")
  a2.Personal.release(a2.s.personal, a2.g)

  -- Seat 1 (Alice) holds next: receives WeaponAxe and restores cleanly!
  a2.Personal.hold(a2.s.personal, a2.g, 1)
  eq(rawget(a2.g, "StoredGameState").PrimaryWeaponName, "WeaponAxe", "seat 1 holding after seat 2 still claims WeaponAxe")
  a2.g.RestorePackagedBountyGameState()
  eq(a2.equipped[1].weapon, "WeaponAxe", "seat 1 restored WeaponAxe while parked-held")
  a2.Personal.release(a2.s.personal, a2.g)

  -- Subsequent seat 1 hold sees nil (no resurrection!)
  a2.Personal.hold(a2.s.personal, a2.g, 1)
  eq(rawget(a2.g, "StoredGameState"), nil, "seat 1 subsequent hold stays nil")
  a2.Personal.release(a2.s.personal, a2.g)

  a2.Ctx.detach(a2.s, a2.g)
  a2.Hooks.uninstall(a2.reg, a2.g)
end)

local elapsed = os.clock() - t0
io.write(("\nd137_w6_audio_save: %d passed, %d failed (%.3fs)\n"):format(passed, failed, elapsed))
if failed > 0 then
  os.exit(1)
end
os.exit(0)
