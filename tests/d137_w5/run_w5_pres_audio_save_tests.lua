-- tests/d137_w5/run_w5_pres_audio_save_tests.lua
-- D137 v0.2.0 Wave-5C Retail Presentation Extraction, Silenced Audio Eligibility & Per-Seat StoredGameState Suite.
--
-- Covers all 5 Round-2 audit findings:
--   1. Astra Blocker #3: ChronosPolymorphChallengeEndPresentation retail single-arg (encounter) signature,
--      GetIdsByType / ActiveEnemies lookup, real Kill(chronos), Typhon curse/chain clear & AI wake,
--      and truthful negative result when bosses are absent or hero is dead.
--   2. Astra Blocker #4: EndCreditsExitTimer persistent self.presState token dedup, retail key
--      Cosmetic_SunMoonTimeSculpture01 (zero fake key), real UnlockWorldUpgrade + RemoveInputBlock + Kill(Hero).
--   3. Opus Major N-5: HeraclesExit & AthenaExitPresentation retail guards (SkipIfStillInteractable,
--      CanReceiveGift, CheckRoomExitsReady, HandlePylonObjective, RemoveTimerBlock, no mid-encounter unlock,
--      exact reproduction of Opus r2_heracles_exit.lua).
--   4. Astra Major #10: AudioDecouple + AuthSink.commitSilencedAudio + Dialogue TalkLine retail
--      GameStateRequirements (PathTrue/PathFalse/PathEmpty/PathNotEmpty/HasAll/HasAny/HasNone/NamedRequirements)
--      & parent/group eligibility (both offline evaluator and real installed RequirementsLogic.lua).
--   5. Astra Major #9: Per-seat StoredGameState across seat_personal.lua (switch/hold/release/park/detach)
--      and h2t_save.lua (H2TSave -> clear -> H2TSaveRestoreOnce -> RestoreSeatStoredGameState),
--      driven by real installed retail BountyLogic.lua (StoredGameStateInit & RestorePackagedBountyGameState).
--
-- Run: texlua tests/d137_w5/run_w5_pres_audio_save_tests.lua [Content/Scripts] [scratch_dir]

local t0 = os.clock()
local arg0 = (arg and arg[0]) or "tests/d137_w5/run_w5_pres_audio_save_tests.lua"
local root = arg0:match("^(.*)[/\\]tests[/\\]d137_w5[/\\]run_w5_pres_audio_save_tests%.lua$") or "."
package.path = root .. "/?.lua;" .. root .. "/?/init.lua;" .. package.path

local DEFAULT_SCRIPTS = "C:\\Program Files (x86)\\Steam\\steamapps\\common\\Hades II\\Content\\Scripts"
local scriptsDir = (arg and arg[1] and arg[1] ~= "") and arg[1] or DEFAULT_SCRIPTS
local scratchBase = (arg and arg[2] and arg[2] ~= "") and arg[2]
  or os.getenv("AGENT_SERVER_TMP")
  or (root .. "\\.tmp_w5c")

local passed, failed = 0, 0
local failures = {}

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
    failures[#failures + 1] = { name = name, err = tostring(err) }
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

local function makeAuthorityGame(g, cfg)
  local env = makeModEnv(g, cfg)
  local Session = env.import("protocol/session.lua")
  local Game = env.import("hack/game.lua")
  local session = Session.new("serve", 4)
  Session.join(session, "Alice")
  local game = Game.new(session)
  return env, game, session
end

local function hasRetailScripts(dir)
  local f = io.open(dir .. "\\BountyLogic.lua", "rb")
  if f then f:close(); return true end
  return false
end

-- ============================================================================
-- Test 1: Astra Blocker #3 — ChronosPolymorphChallengeEndPresentation
-- ============================================================================
runTest("1a. ChronosPolymorphChallengeEndPresentation retail single-arg (encounter) finds bosses via GetIdsByType & ActiveEnemies, calls real Kill & wakes Typhon", function()
  local killed = {}
  local destroyed = {}
  local objsDone = {}
  local unitVuln = {}
  local threadWaits = {}
  local killedThreads = {}
  local inputBlocksRemoved = {}

  local chronos = {
    ObjectId = 701,
    Name = "Chronos_TyphonFight",
    Health = 100,
    MaxHealth = 100,
    CannotDieFromDamage = true,
    AIThreadName = "ChronosAI",
    AIBehavior = "PolymorphPhase",
    ChainedWeapon = "ChronosScythe",
    ForcedWeaponInterrupt = "ChronosWait",
    InvulnerableFlags = { ChronosPolymorph = true },
  }
  local typhon = {
    ObjectId = 702,
    Name = "TyphonHead",
    Health = 5000,
    MaxHealth = 5000,
    Hiding = true,
    AIThreadName = "TyphonAI",
    ChainedWeapon = "attack",
    ChainedWeaponOptions = { "opt1" },
    ForcedWeaponInterrupt = "TyphonHeadWait",
    InvulnerableFlags = { TyphonHeadChronosCurse = true },
  }

  local g = {
    CurrentRun = {
      Hero = { ObjectId = 40000, IsDead = false, BabyPolymorph = true, ActiveEffects = { ChronosPolymorphStun = true } },
      CurrentRoom = { Name = "Q_Boss01" },
    },
    GameState = {},
    MapState = { HostilePolymorph = true },
    SessionMapState = { ChronosPolymorphChallengeEndPresentation = true },
    ActiveEnemies = { [701] = chronos, [702] = typhon },
  }
  function g.GetIdsByType(args)
    if args.Name == "Chronos_TyphonFight" then return { 701 } end
    if args.Name == "TyphonHead" then return { 702 } end
    return {}
  end
  function g.Kill(victim)
    -- Retail CombatLogic.lua:Kill returns early if victim.IsDead is already true!
    ok(victim.IsDead ~= true, "Kill must be called BEFORE victim.IsDead is pre-marked true")
    killed[#killed + 1] = victim
    victim.Health = 0
    victim.IsDead = true
  end
  function g.Destroy(args) destroyed[#destroyed + 1] = args.Id end
  function g.MarkObjectiveComplete(name) objsDone[#objsDone + 1] = name end
  function g.SetUnitVulnerable(unit, flag) unitVuln[#unitVuln + 1] = { unit = unit, flag = flag } end
  function g.SetThreadWait(name, dt) threadWaits[#threadWaits + 1] = { name = name, dt = dt } end
  function g.killTaggedThreads(name) killedThreads[#killedThreads + 1] = name end
  function g.RemoveInputBlock(args) inputBlocksRemoved[#inputBlocksRemoved + 1] = args.Name end
  function g.ChronosPolymorphChallengeEndPresentation() error("visual presentation must be wrapped") end

  local _, game = makeAuthorityGame(g, { authorityPresentation = false })
  game:InstallPresentationHooks()

  -- Exact retail call signature: single argument `encounter` (no hand-filled chronosId/typhonId!)
  local encounter = { CapturePointId = 9 }
  local res = g.ChronosPolymorphChallengeEndPresentation(encounter)

  eq(res.ok, true, "res.ok")
  eq(res.chronosDead, true, "res.chronosDead")
  eq(res.killCalled, true, "res.killCalled")
  eq(res.typhonCurseCleared, true, "res.typhonCurseCleared")
  eq(res.typhonAiWoken, true, "res.typhonAiWoken")
  eq(#killed, 1, "real g.Kill called once")
  eq(killed[1], chronos, "g.Kill received Chronos")
  eq(chronos.Health, 0, "Chronos Health == 0")
  eq(chronos.IsDead, true, "Chronos IsDead == true")
  eq(chronos.CannotDieFromDamage, false, "Chronos CannotDieFromDamage cleared")
  eq(chronos.AIBehavior, nil, "Chronos AIBehavior cleared")
  eq(chronos.ChainedWeapon, nil, "Chronos ChainedWeapon cleared")
  eq(killedThreads[1], "ChronosAI", "Chronos AI threads killed")
  eq(typhon.ChainedWeapon, nil, "Typhon ChainedWeapon cleared")
  eq(typhon.ChainedWeaponOptions, nil, "Typhon ChainedWeaponOptions cleared")
  eq(typhon.ForcedWeaponInterrupt, nil, "Typhon ForcedWeaponInterrupt cleared")
  eq(typhon.InvulnerableFlags.TyphonHeadChronosCurse, nil, "Typhon curse cleared")
  eq(typhon.AIActive, true, "Typhon AIActive == true")
  eq(#unitVuln, 1, "SetUnitVulnerable invoked")
  eq(unitVuln[1].unit, typhon, "SetUnitVulnerable target is Typhon")
  eq(unitVuln[1].flag, "TyphonHeadChronosCurse", "SetUnitVulnerable flag")
  eq(#threadWaits, 1, "SetThreadWait invoked for Typhon AI")
  eq(threadWaits[1].name, "TyphonAI", "Typhon AI thread woken")
  eq(encounter.CapturePointId, nil, "encounter.CapturePointId cleared")
  eq(destroyed[1], 9, "Destroy called on CapturePointId 9")
  eq(objsDone[1], "CapturePointProgress", "MarkObjectiveComplete called")
  eq(g.CurrentRun.Hero.BabyPolymorph, false, "Hero.BabyPolymorph cleared")
  eq(g.SessionMapState.ChronosPolymorphChallengeEndPresentation, nil, "SessionMapState flag cleared")
  eq(inputBlocksRemoved[1], "ChronosPolymorphChallengeEndPresentation", "InputBlock removed")
end)

runTest("1b. ChronosPolymorphChallengeEndPresentation fallback ActiveEnemies scan (no GetIdsByType) & negative guards (absent bosses / dead hero)", function()
  -- Fallback scan when GetIdsByType is missing and Chronos uses Name='Chronos'
  local chronos = { ObjectId = 711, Name = "Chronos", Health = 100, MaxHealth = 100 }
  local typhon = { ObjectId = 712, Name = "TyphonHead", Health = 2000, ChainedWeapon = "attack", InvulnerableFlags = { TyphonHeadChronosCurse = true } }
  local killCalls = 0
  local g = {
    CurrentRun = { Hero = { ObjectId = 1, IsDead = false }, CurrentRoom = {} },
    GameState = {},
    MapState = {},
    SessionMapState = {},
    ActiveEnemies = { [711] = chronos, [712] = typhon },
    Kill = function(u) killCalls = killCalls + 1; u.Health = 0; u.IsDead = true end,
    ChronosPolymorphChallengeEndPresentation = function() end,
  }
  local _, game = makeAuthorityGame(g, { authorityPresentation = false })
  game:InstallPresentationHooks()
  local res = g.ChronosPolymorphChallengeEndPresentation({ CapturePointId = 12 })
  eq(res.ok, true, "fallback scan ok")
  eq(res.chronosDead, true, "fallback scan killed Chronos")
  eq(chronos.Health, 0, "Chronos HP 0")
  eq(typhon.ChainedWeapon, nil, "Typhon unchained")
  eq(killCalls, 1, "Kill called once")

  -- Negative 1: empty ActiveEnemies -> NEVER fake chronosDead=true
  g.ActiveEnemies = {}
  local resEmpty = g.ChronosPolymorphChallengeEndPresentation({ CapturePointId = 13 })
  eq(resEmpty.ok, false, "empty room reports ok=false")
  eq(resEmpty.chronosDead, false, "empty room does NOT fake chronosDead=true")
  eq(resEmpty.typhonCurseCleared, false, "empty room does NOT fake typhonCurseCleared=true")
  eq(resEmpty.typhonAiWoken, false, "empty room does NOT fake typhonAiWoken=true")
  eq(killCalls, 1, "Kill not called when no Chronos present")

  -- Negative 2: dead hero guard (EncounterPresentation.lua:741-743)
  local c2 = { ObjectId = 721, Name = "Chronos_TyphonFight", Health = 100 }
  local t2 = { ObjectId = 722, Name = "TyphonHead", ChainedWeapon = "attack" }
  g.ActiveEnemies = { [721] = c2, [722] = t2 }
  g.CurrentRun.Hero.IsDead = true
  local resDead = g.ChronosPolymorphChallengeEndPresentation({ CapturePointId = 14 })
  eq(resDead.ok, false, "dead hero aborts early")
  eq(resDead.reason, "hero_dead", "dead hero reason")
  eq(c2.Health, 100, "Chronos untouched when hero dead")
  eq(t2.ChainedWeapon, "attack", "Typhon untouched when hero dead")
end)

-- ============================================================================
-- Test 2: Astra Blocker #4 — EndCreditsExitTimer
-- ============================================================================
runTest("2. EndCreditsExitTimer unlocks retail Cosmetic_SunMoonTimeSculpture01, calls real Kill & RemoveInputBlock, and deduplicates across persistent self.presState", function()
  local unlocks = {}
  local kills = {}
  local removedBlocks = {}
  local g = {
    CurrentRun = {
      Hero = { ObjectId = 40000, IsDead = false },
      CurrentRoom = { Name = "EndCredits01" },
    },
    GameState = {
      WorldUpgrades = {},
      WorldUpgradesAdded = {},
      WorldUpgradesViewed = {},
      WorldUpgradesRevealed = {},
    },
    MapState = {},
    SessionMapState = { InputBlocks = { EndingCredits = true } },
    ActiveEnemies = {},
  }
  function g.UnlockWorldUpgrade(name)
    unlocks[#unlocks + 1] = name
    g.GameState.WorldUpgrades[name] = true
    g.GameState.WorldUpgradesAdded[name] = true
    g.GameState.WorldUpgradesViewed[name] = true
    g.GameState.WorldUpgradesRevealed[name] = true
  end
  function g.RemoveInputBlock(args)
    removedBlocks[#removedBlocks + 1] = args and args.Name
  end
  function g.Kill(victim)
    ok(victim.IsDead ~= true, "EndCreditsExitTimer must invoke Kill BEFORE setting hero.IsDead=true")
    kills[#kills + 1] = victim
    victim.IsDead = true
  end
  function g.EndCreditsExitTimer() error("visual timer must be wrapped") end

  local _, game = makeAuthorityGame(g, { authorityPresentation = false })
  game:InstallPresentationHooks()

  -- First call via wrapped retail global (zero args, exact retail call!)
  local r1 = g.EndCreditsExitTimer()
  eq(r1.ok, true, "first call ok")
  eq(r1.deduplicated, false, "first call not deduplicated")
  eq(r1.killedHero, true, "first call killed hero")
  eq(r1.killCalled, true, "first call invoked real g.Kill")
  eq(g.CurrentRun.PlayedTrueEnding, true, "PlayedTrueEnding set")
  eq(g.GameState.ReachedTrueEnding, true, "ReachedTrueEnding set")
  eq(g.GameState.WorldUpgrades.Cosmetic_SunMoonTimeSculpture01, true, "retail Cosmetic_SunMoonTimeSculpture01 unlocked")
  eq(g.GameState.WorldUpgradesAdded.Cosmetic_SunMoonTimeSculpture01, true, "WorldUpgradesAdded set")
  eq(g.GameState.WorldUpgrades.WorldUpgradeSunMoonStatues, nil, "no fake WorldUpgradeSunMoonStatues key written")
  eq(#unlocks, 1, "UnlockWorldUpgrade called once")
  eq(unlocks[1], "Cosmetic_SunMoonTimeSculpture01", "UnlockWorldUpgrade arg")
  eq(#removedBlocks, 1, "RemoveInputBlock called once")
  eq(removedBlocks[1], "EndingCredits", "RemoveInputBlock Name == EndingCredits")
  eq(g.SessionMapState.InputBlocks.EndingCredits, nil, "EndingCredits block cleared")
  eq(#kills, 1, "g.Kill called once")
  eq(kills[1], g.CurrentRun.Hero, "g.Kill called on CurrentRun.Hero")
  ok(type(game.presState) == "table", "game.presState persisted on Game instance")

  -- Second consecutive call on the SAME Game instance must deduplicate!
  local r2 = g.EndCreditsExitTimer()
  eq(r2.ok, true, "second call ok")
  eq(r2.deduplicated, true, "second call deduplicated via persistent presState")
  eq(r2.killedHero, false, "second call did not kill again")
  eq(#kills, 1, "g.Kill still called only once")
  eq(#unlocks, 1, "UnlockWorldUpgrade still called only once")
  eq(#removedBlocks, 1, "RemoveInputBlock still called only once")
end)

-- ============================================================================
-- Test 3: Opus Major N-5 — HeraclesExit & AthenaExitPresentation Retail Guards
-- ============================================================================
runTest("3a. HeraclesExit passes Opus r2_heracles_exit.lua exact scenario (SkipIfStillInteractable + live required enemy 901)", function()
  local heracles = {
    ObjectId = 900,
    Name = "NPC_Heracles_01",
    CanReceiveGift = true,
    NextInteractLines = { Name = "HeraclesGift01" },
  }
  local foe = { ObjectId = 901, Name = "Screamer", Health = 50, MaxHealth = 50 }
  local retailCalled = false
  local g = {
    CurrentRun = { Hero = { ObjectId = 1 }, CurrentRoom = { Name = "N_Combat01", ExitsUnlocked = false } },
    GameState = { TextLinesRecord = {} },
    MapState = { RoomRequiredObjects = { [900] = true, [901] = true }, OfferedExitDoors = { [555] = { ReadyToUse = false } } },
    SessionMapState = {},
    ActiveEnemies = { [900] = heracles, [901] = foe },
  }
  g.HeraclesExit = function() retailCalled = true end
  -- Exact metatable from Opus r2_heracles_exit.lua!
  g = setmetatable(g, { __index = function(_, _) return function() end end })

  local _, game = makeAuthorityGame(g, { authorityPresentation = false })
  game:InstallPresentationHooks()

  local res = rawget(g, "HeraclesExit")(heracles, { WaitTime = 3.0, SkipIfStillInteractable = true })
  eq(retailCalled, false, "wrapped by PresExtract")
  eq(res.skipped, true, "early-returned due to unplayed NextInteractLines")
  eq(res.reason, "still_interactable", "reason == still_interactable")
  eq(g.ActiveEnemies[900], heracles, "Heracles kept in ActiveEnemies")
  eq(heracles.CanReceiveGift, true, "Heracles remains giftable")
  eq(g.CurrentRun.CurrentRoom.ExitsUnlocked, false, "room exits NOT unlocked mid-encounter")
  eq(g.MapState.OfferedExitDoors[555].ReadyToUse, false, "door NOT ReadyToUse mid-encounter")
  eq(g.MapState.RoomRequiredObjects[900], true, "Heracles still in RoomRequiredObjects")
  eq(g.MapState.RoomRequiredObjects[901], true, "enemy 901 still required")
end)

runTest("3b. HeraclesExit CanReceiveGift branch, CheckRoomExitsReady & HandlePylonObjective guards", function()
  local pylonCalls = 0
  local unlockCalls = 0
  local heracles = {
    ObjectId = 900,
    Name = "NPC_Heracles_01",
    CanReceiveGift = true,
    NextInteractLines = { Name = "HeraclesGift01" },
  }
  local foe = { ObjectId = 901, Name = "Screamer", Health = 50, MaxHealth = 50 }
  local g
  g = {
    CurrentRun = { Hero = { ObjectId = 1, IsDead = false }, CurrentRoom = { Name = "N_Combat01", ExitsUnlocked = false } },
    GameState = { TextLinesRecord = { HeraclesGift01 = true } },
    MapState = { RoomRequiredObjects = { [900] = true, [901] = true }, OfferedExitDoors = { [555] = { ReadyToUse = false } } },
    SessionMapState = {},
    ActiveEnemies = { [900] = heracles, [901] = foe },
    CanReceiveGift = function(u) return u.CanReceiveGift == true end,
    CheckRoomExitsReady = function(_) return next(g.MapState.RoomRequiredObjects) == nil end,
    UnlockRoomExits = function(_, room)
      unlockCalls = unlockCalls + 1
      room.ExitsUnlocked = true
      g.MapState.OfferedExitDoors[555].ReadyToUse = true
    end,
    HandlePylonObjective = function() pylonCalls = pylonCalls + 1 end,
    HeraclesExit = function() end,
  }
  local _, game = makeAuthorityGame(g, { authorityPresentation = false })
  game:InstallPresentationHooks()

  -- Case 1: NextInteractLines already played, CanReceiveGift=true, enemy 901 STILL required
  local rGiftBlocked = g.HeraclesExit(heracles, { SkipIfStillInteractable = true })
  eq(rGiftBlocked.skipped, true, "CanReceiveGift stays without exiting")
  eq(rGiftBlocked.reason, "can_receive_gift", "reason == can_receive_gift")
  eq(rGiftBlocked.exitsUnlocked, false, "exits stay locked while enemy 901 is required")
  eq(g.MapState.RoomRequiredObjects[900], nil, "Heracles removed from RoomRequiredObjects per retail :1319")
  eq(g.CurrentRun.CurrentRoom.ExitsUnlocked, false, "ExitsUnlocked == false")
  eq(heracles.CanReceiveGift, true, "Heracles stays giftable")
  eq(heracles.Exiting, nil, "Heracles did not exit")
  eq(unlockCalls, 0, "UnlockRoomExits not called")

  -- Case 2: enemy 901 killed -> only gifting left -> Heracles stays giftable AND exits unlock!
  g.MapState.RoomRequiredObjects[901] = nil
  local rGiftUnlock = g.HeraclesExit(heracles, { SkipIfStillInteractable = true })
  eq(rGiftUnlock.skipped, true, "Heracles still stays for gift")
  eq(rGiftUnlock.exitsUnlocked, true, "exits unlock once RoomRequiredObjects empty")
  eq(g.CurrentRun.CurrentRoom.ExitsUnlocked, true, "ExitsUnlocked == true")
  eq(heracles.CanReceiveGift, true, "still giftable")
  eq(unlockCalls, 1, "UnlockRoomExits invoked once")

  -- Case 3: Actual Heracles exit when no longer giftable, WITH SkipObjective=false -> calls HandlePylonObjective;
  --         and if another required object is present, does NOT unlock exits!
  g.CurrentRun.CurrentRoom.ExitsUnlocked = false
  g.MapState.OfferedExitDoors[555].ReadyToUse = false
  g.MapState.RoomRequiredObjects = { [900] = true, [901] = true }
  heracles.CanReceiveGift = false
  local rExitBlocked = g.HeraclesExit(heracles, { SkipIfStillInteractable = true, MuteSpeaker = true, AnimationState = "Left" })
  eq(rExitBlocked.ok, true, "exit ok")
  eq(rExitBlocked.exitsUnlocked, false, "exits NOT unlocked while 901 required")
  eq(heracles.Exiting, true, "Heracles marked Exiting")
  eq(heracles.Mute, true, "Heracles muted")
  eq(g.CurrentRun.AnimationState[900], "Left", "AnimationState stored")
  eq(pylonCalls, 1, "HandlePylonObjective invoked when SkipObjective ~= true")
  eq(g.ActiveEnemies[900], heracles, "retail keeps Heracles entry in ActiveEnemies")

  -- Case 4: SkipObjective=true suppresses HandlePylonObjective; empty RoomRequiredObjects unlocks exits
  heracles.Exiting = nil
  g.MapState.RoomRequiredObjects = { [900] = true }
  local rExitOpen = g.HeraclesExit(heracles, { SkipObjective = true })
  eq(rExitOpen.exitsUnlocked, true, "exits unlocked when CheckRoomExitsReady passes")
  eq(pylonCalls, 1, "HandlePylonObjective skipped when SkipObjective=true")
  eq(unlockCalls, 2, "UnlockRoomExits called")
end)

runTest("3c. AthenaExitPresentation clears AthenaPresence timer block & required object WITHOUT unlocking mid-encounter exits", function()
  local timerBlocksRemoved = {}
  local indicatorsRemoved = 0
  local athena = {
    ObjectId = 910,
    Name = "NPC_Athena_01",
    CanReceiveGift = true,
    NextInteractLines = { Name = "AthenaFirst" },
    SpecialInteractFunctionName = "Gift",
  }
  local g = {
    CurrentRun = {
      Hero = { ObjectId = 1 },
      CurrentRoom = { Name = "P_Combat01", ExitsUnlocked = false },
      BlockTimerFlags = { AthenaPresence = true },
    },
    GameState = {},
    MapState = { RoomRequiredObjects = { [910] = true, [911] = true }, OfferedExitDoors = { [556] = { ReadyToUse = false } } },
    SessionMapState = {},
    ActiveEnemies = { [910] = athena, [911] = { ObjectId = 911, Name = "Enemy" } },
    RemoveTimerBlock = function(run, name)
      timerBlocksRemoved[#timerBlocksRemoved + 1] = name
      run.BlockTimerFlags[name] = nil
    end,
    RemoveScreenEdgeIndicator = function() indicatorsRemoved = indicatorsRemoved + 1 end,
    AthenaExitPresentation = function() end,
  }
  local _, game = makeAuthorityGame(g, { authorityPresentation = false })
  game:InstallPresentationHooks()

  local res = g.AthenaExitPresentation(athena, { WaitTime = 0.5 })
  eq(res.ok, true, "AthenaExitPresentation ok")
  eq(res.exitsUnlocked, false, "AthenaExitPresentation never unconditionally unlocks exits")
  eq(g.CurrentRun.CurrentRoom.ExitsUnlocked, false, "ExitsUnlocked untouched")
  eq(g.MapState.OfferedExitDoors[556].ReadyToUse, false, "door untouched")
  eq(g.MapState.RoomRequiredObjects[910], nil, "Athena removed from RoomRequiredObjects")
  eq(g.MapState.RoomRequiredObjects[911], true, "other required object untouched")
  eq(athena.CanReceiveGift, false, "Athena CanReceiveGift cleared")
  eq(athena.NextInteractLines, nil, "Athena NextInteractLines cleared")
  eq(athena.SpecialInteractFunctionName, nil, "Athena SpecialInteractFunctionName cleared")
  eq(athena.Mute, true, "Athena muted")
  eq(g.ActiveEnemies[910], athena, "Athena entry preserved in ActiveEnemies")
  eq(timerBlocksRemoved[1], "AthenaPresence", "RemoveTimerBlock called for AthenaPresence")
  eq(g.CurrentRun.BlockTimerFlags.AthenaPresence, nil, "AthenaPresence cleared")
  eq(indicatorsRemoved, 1, "RemoveScreenEdgeIndicator called")
end)

-- ============================================================================
-- Test 4: Astra Major #10 — Silenced Audio Group/Parent/Line GameStateRequirements
-- ============================================================================
runTest("4a. AuthSink.commitSilencedAudio & AudioDecouple offline evaluator enforce PathTrue/PathFalse/PathEmpty/HasAll/HasAny/HasNone/NamedRequirements & parent groups", function()
  local g = {
    GameState = {
      SpeechRecord = {},
      TextLinesRecord = {},
      WorldUpgrades = { UpgradeA = true },
      Resources = { Money = 50 },
    },
    CurrentRun = {
      Hero = { ObjectId = 1 },
      CurrentRoom = { Name = "F_Combat01", SpeechRecord = {} },
      SpeechRecord = {},
      Cleared = false,
    },
    NamedRequirementsData = {
      HasUpgradeA = {
        { PathTrue = { "GameState", "WorldUpgrades", "UpgradeA" } },
      },
      HasUpgradeB = {
        { PathTrue = { "GameState", "WorldUpgrades", "UpgradeB" } },
      },
    },
  }
  local env = makeModEnv(g, { authorityPresentation = false })
  local AuthSink = env.import("hack/auth_sink.lua")

  -- Astra two-phase PathTrue test on group
  local gatedGroup = {
    GameStateRequirements = {
      { PathTrue = { "GameState", "TextLinesRecord", "HecateIntro01" } },
    },
    { Cue = "/VO/Gated_PathTrue_01", PlayOnce = true },
  }

  -- Phase 1: unmet -> committed == 0, SpeechRecord untouched!
  local r1 = AuthSink.commitSilencedAudio(g, "PlayVoiceLines", gatedGroup)
  eq(r1.committed, 0, "unmet PathTrue group committed == 0")
  eq(g.GameState.SpeechRecord["/VO/Gated_PathTrue_01"], nil, "unmet cue NOT recorded in SpeechRecord")

  -- Phase 2: met -> committed == 1, SpeechRecord recorded!
  g.GameState.TextLinesRecord.HecateIntro01 = true
  local r2 = AuthSink.commitSilencedAudio(g, "PlayVoiceLines", gatedGroup)
  eq(r2.committed, 1, "met PathTrue group committed == 1")
  eq(g.GameState.SpeechRecord["/VO/Gated_PathTrue_01"], 1, "met cue recorded in SpeechRecord")

  -- Phase 3: PlayOnce replay -> committed == 0
  local r3 = AuthSink.commitSilencedAudio(g, "PlayVoiceLines", gatedGroup)
  eq(r3.committed, 0, "PlayOnce cue not committed twice")
  eq(g.GameState.SpeechRecord["/VO/Gated_PathTrue_01"], 1, "SpeechRecord count remains 1")

  -- Nested parent -> child group: unmet parent blocks child even when child has no requirements
  local nestedGroup = {
    GameStateRequirements = {
      NamedRequirements = { "HasUpgradeB" },
    },
    {
      { Cue = "/VO/NestedChild_01" },
    },
  }
  local rNestedFail = AuthSink.commitSilencedAudio(g, "PlayVoiceLines", nestedGroup)
  eq(rNestedFail.committed, 0, "unmet parent NamedRequirements blocks nested child")
  eq(g.GameState.SpeechRecord["/VO/NestedChild_01"], nil, "nested child not committed")

  g.GameState.WorldUpgrades.UpgradeB = true
  local rNestedPass = AuthSink.commitSilencedAudio(g, "PlayVoiceLines", nestedGroup)
  eq(rNestedPass.committed, 1, "met parent NamedRequirements commits nested child")
  eq(g.GameState.SpeechRecord["/VO/NestedChild_01"], 1, "nested child recorded")

  -- HasAll / HasAny / HasNone / PathFalse / PathEmpty / PathNotEmpty / Comparison
  local multiReqGroup = {
    GameStateRequirements = {
      { PathFalse = { "CurrentRun", "Cleared" } },
      { Path = { "GameState", "WorldUpgrades" }, HasAll = { "UpgradeA", "UpgradeB" } },
      { Path = { "GameState", "WorldUpgrades" }, HasNone = { "ForbiddenUpgrade" } },
      { Path = { "GameState", "Resources", "Money" }, Comparison = ">=", Value = 50 },
    },
    { Cue = "/VO/MultiReq_Pass" },
    {
      Cue = "/VO/MultiReq_BlockedChild",
      GameStateRequirements = {
        { PathEmpty = { "GameState", "WorldUpgrades" } },
      },
    },
  }
  local rMulti = AuthSink.commitSilencedAudio(g, "PlayVoiceLines", multiReqGroup)
  eq(rMulti.committed, 1, "only eligible child line committed")
  eq(g.GameState.SpeechRecord["/VO/MultiReq_Pass"], 1, "eligible line recorded")
  eq(g.GameState.SpeechRecord["/VO/MultiReq_BlockedChild"], nil, "child with unmet PathEmpty skipped")
end)

runTest("4b. AuthSink.commitSilencedAudio delegates to real installed retail RequirementsLogic.lua IsGameStateEligible + TalkLine silent parity", function()
  if not hasRetailScripts(scriptsDir) then
    io.write("  (skipping retail RequirementsLogic check: Content/Scripts not found)\n")
    return
  end
  local g = dofile(root .. "/tests/lib/stock_world.lua")(scriptsDir)
  g.GameState = {}
  g.GameStateInit()
  g.CurrentRun = {}
  g.RunStateInit()
  g.MapStateInit()
  g.SessionMapStateInit()
  g.CurrentRun.Hero = g.CreateNewHero(nil, { WeaponName = g.HeroData.DefaultWeapon })
  g.CurrentRun.CurrentRoom = { Name = "F_Combat01", SpeechRecord = {} }

  local env, game = makeAuthorityGame(g, { authorityPresentation = false })
  local AuthSink = env.import("hack/auth_sink.lua")
  local Dialogue = env.import("authority/dialogue.lua")

  ok(type(rawget(g, "IsGameStateEligible")) == "function", "retail IsGameStateEligible loaded")

  local voiceGroup = {
    GameStateRequirements = {
      { PathTrue = { "GameState", "TextLinesRecord", "RetailStoryFlag01" } },
    },
    { Cue = "/VO/RetailGated_01", PlayOnce = true },
  }

  -- Unmet -> retail IsGameStateEligible returns false -> committed == 0
  local before = AuthSink.commitSilencedAudio(g, "PlayVoiceLines", voiceGroup)
  eq(before.committed, 0, "retail unmet PathTrue committed == 0")
  eq(g.GameState.SpeechRecord["/VO/RetailGated_01"], nil, "retail unmet cue absent")

  -- Met -> retail IsGameStateEligible returns true -> committed == 1
  g.GameState.TextLinesRecord.RetailStoryFlag01 = true
  local after = AuthSink.commitSilencedAudio(g, "PlayVoiceLines", voiceGroup)
  eq(after.committed, 1, "retail met PathTrue committed == 1")
  eq(g.GameState.SpeechRecord["/VO/RetailGated_01"], 1, "retail met cue recorded")

  -- Also verify Game:TalkLine silent override enforces the exact same group/line PathTrue gate!
  local hardwareCalls = 0
  g.PlaySpeech = function() hardwareCalls = hardwareCalls + 1; return 99 end
  local talkGroup = {
    GameStateRequirements = {
      { PathTrue = { "GameState", "TextLinesRecord", "TalkLineGateFlag" } },
    },
    { Cue = "/VO/TalkGated_01" },
  }
  local t = game:TalkState()
  Dialogue.start(t, 1, "NPC_Hecate", "HecateTest01", 10, 1, 1, true)
  local co = coroutine.create(function()
    game.talkSharedTasks = { [coroutine.running()] = true }
    local function fakeDisplay()
      g.PlayVoiceLines(talkGroup) -- unmet
      g.GameState.TextLinesRecord.TalkLineGateFlag = true
      g.PlayVoiceLines(talkGroup) -- met
      return true
    end
    game:TalkLine(fakeDisplay, {}, { Name = "NPC_Hecate" }, { Text = "Hi" }, { Name = "HecateTest01" })
  end)
  local okCo, errCo = coroutine.resume(co)
  ok(okCo, "TalkLine coroutine clean: " .. tostring(errCo))
  eq(hardwareCalls, 0, "zero hardware audio calls in silent TalkLine")
  eq(g.GameState.SpeechRecord["/VO/TalkGated_01"], 1, "TalkLine committed exactly once (after gate met)")
end)

-- ============================================================================
-- Test 5: Astra Major #9 — Per-Seat StoredGameState with Real Retail BountyLogic.lua
-- ============================================================================
runTest("5. Two seats run real retail BountyLogic StoredGameStateInit -> H2TSave -> fresh restore -> per-seat RestorePackagedBountyGameState & clear", function()
  if not hasRetailScripts(scriptsDir) then
    io.write("  (skipping retail BountyLogic check: Content/Scripts not found)\n")
    return
  end

  local saveDir = scratchBase .. "\\w5c_bounty_save_" .. tostring(os.time())
  os.execute('mkdir "' .. saveDir .. '" >NUL 2>&1')

  local function noop() end
  local function bootRetailAuthority()
    local g = dofile(root .. "/tests/lib/stock_world.lua")(scriptsDir)
    for _, fn in ipairs({
      "ResourceGainPresentation", "ResourceSpendPresentation", "PlayVoiceLines",
      "CheckQuestStatus", "ShrineUpgradeExtractValues", "GetCurrentMetaUpgradeCost",
      "GetTotalSpentShrinePoints",
    }) do
      g[fn] = noop
    end
    g.LoadMap = nil -- force direct restore without map reload
    local equippedBySeat = {}
    g.EquipPlayerWeapon = function(weaponData, _)
      equippedBySeat[#equippedBySeat + 1] = {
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
    local h2 = g.CreateNewHero(nil, { WeaponName = "WeaponAxe" })
    h1.ObjectId, h2.ObjectId = 40001, 40002
    g.CurrentRun.Hero = h1
    g.CurrentRun.CurrentRoom = { Name = "F_Combat01", Encounter = {} }

    local env = makeModEnv(g, {
      authorityPresentation = false,
      h2tSaveEnabled = true,
      h2tSaveRestore = true,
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
      equipped = equippedBySeat,
    }
  end

  -- 1) Authority 1: Alice (seat 1) & Bob (seat 2) run REAL retail BountyLogic.StoredGameStateInit in their own seat contexts!
  local a1 = bootRetailAuthority()
  a1.Ctx.refresh(a1.s, a1.g, 1, { [2] = a1.heroes[2] }, { [1] = true, [2] = true }, { [1] = "Alice", [2] = "Bob" })
  a1.g.GameState.ShrineUpgrades.EnemyDamageShrineUpgrade = 3
  a1.g.GameState.ActiveShrineBounty = "Bounty_F_ChaosTrial"

  ok(type(rawget(a1.g, "StoredGameStateInit")) == "function", "retail StoredGameStateInit loaded")
  ok(type(rawget(a1.g, "RestorePackagedBountyGameState")) == "function", "retail RestorePackagedBountyGameState loaded")

  -- Seat 1 context: equip WeaponDagger + Zeus keepsake and run retail StoredGameStateInit
  a1.AuthSink.withSeat(a1.game, 1, function()
    a1.g.GameState.PrimaryWeaponName = "WeaponDagger"
    a1.g.GameState.LastAwardTrait = "ForceZeusBoonKeepsake"
    a1.g.StoredGameStateInit(a1.g.GameState)
    eq(a1.g.StoredGameState.PrimaryWeaponName, "WeaponDagger", "seat 1 immediate StoredGameState")
  end)

  -- Seat 2 context: equip WeaponAxe + Poseidon keepsake and run retail StoredGameStateInit
  a1.AuthSink.withSeat(a1.game, 2, function()
    eq(a1.g.StoredGameState, nil, "seat 2 starts with nil StoredGameState (not polluted by seat 1!)")
    a1.g.GameState.PrimaryWeaponName = "WeaponAxe"
    a1.g.GameState.LastAwardTrait = "ForcePoseidonBoonKeepsake"
    a1.g.StoredGameStateInit(a1.g.GameState)
    eq(a1.g.StoredGameState.PrimaryWeaponName, "WeaponAxe", "seat 2 immediate StoredGameState")
  end)

  -- Verify isolation across parked hold/release too!
  a1.Personal.park(a1.s.personal, a1.g)
  eq(rawget(a1.g, "StoredGameState"), nil, "parked authority has nil live StoredGameState")
  a1.Personal.hold(a1.s.personal, a1.g, 1)
  eq(a1.g.StoredGameState.PrimaryWeaponName, "WeaponDagger", "parked hold(1) sees Alice WeaponDagger")
  a1.Personal.hold(a1.s.personal, a1.g, 2)
  eq(a1.g.StoredGameState.PrimaryWeaponName, "WeaponAxe", "nested parked hold(2) sees Bob WeaponAxe")
  a1.Personal.release(a1.s.personal, a1.g)
  eq(a1.g.StoredGameState.PrimaryWeaponName, "WeaponDagger", "release back to hold(1) sees Alice WeaponDagger")
  a1.Personal.release(a1.s.personal, a1.g)
  eq(rawget(a1.g, "StoredGameState"), nil, "released back to park clears live StoredGameState")
  a1.Personal.unpark(a1.s.personal, a1.g, 1)

  -- Save while seat 1 is active and seat 2 is inactive!
  local saved, saveErr = a1.game:H2TSave("F_Combat01")
  ok(saved ~= nil, "H2TSave succeeded: " .. tostring(saveErr))

  a1.Ctx.detach(a1.s, a1.g)
  a1.Hooks.uninstall(a1.reg, a1.g)

  -- 2) Fresh Authority 2: globals cleared, restore save, bind seats (including secondary seat applyGlobal=false like server.lua:581!)
  local a2 = bootRetailAuthority()
  rawset(a2.g, "StoredGameState", nil)
  a2.game:H2TSaveRestoreOnce()
  eq(a2.game.h2tRestore and a2.game.h2tRestore.result, "restored", "H2TSaveRestoreOnce restored save")
  a2.Ctx.refresh(a2.s, a2.g, 1, { [2] = a2.heroes[2] }, { [1] = true, [2] = true }, { [1] = "Alice", [2] = "Bob" })
  -- Secondary seat join calls RestoreSeatStoredGameState(2, { applyGlobal = false })
  a2.game:RestoreSeatStoredGameState(2, { applyGlobal = false })

  -- Seat 1 enters withSeat, reads WeaponDagger, runs REAL retail RestorePackagedBountyGameState() (which clears StoredGameState = nil)
  a2.AuthSink.withSeat(a2.game, 1, function()
    ok(type(a2.g.StoredGameState) == "table", "seat 1 sees restored StoredGameState")
    eq(a2.g.StoredGameState.PrimaryWeaponName, "WeaponDagger", "seat 1 restored WeaponDagger")
    eq(a2.g.StoredGameState.LastAwardTrait, "ForceZeusBoonKeepsake", "seat 1 restored Zeus keepsake")
    eq(a2.g.StoredGameState.ActiveShrineBounty, "Bounty_F_ChaosTrial", "seat 1 restored shared W-14 bounty")
    eq(a2.g.StoredGameState.ShrineUpgrades.EnemyDamageShrineUpgrade, 3, "seat 1 restored shared W-14 ShrineUpgrades")
    a2.g.RestorePackagedBountyGameState()
    eq(rawget(a2.g, "StoredGameState"), nil, "retail RestorePackagedBountyGameState cleared seat 1 StoredGameState")
    eq(a2.g.GameState.PrimaryWeaponName, "WeaponDagger", "seat 1 equipped WeaponDagger")
  end)

  -- Seat 2 enters withSeat: MUST STILL have its independent WeaponAxe StoredGameState even though seat 1 cleared its own!
  a2.AuthSink.withSeat(a2.game, 2, function()
    ok(type(a2.g.StoredGameState) == "table", "seat 2 StoredGameState still intact after seat 1 cleared")
    eq(a2.g.StoredGameState.PrimaryWeaponName, "WeaponAxe", "seat 2 restored WeaponAxe")
    eq(a2.g.StoredGameState.LastAwardTrait, "ForcePoseidonBoonKeepsake", "seat 2 restored Poseidon keepsake")
    eq(a2.g.StoredGameState.ActiveShrineBounty, "Bounty_F_ChaosTrial", "seat 2 restored shared W-14 bounty")
    a2.g.RestorePackagedBountyGameState()
    eq(rawget(a2.g, "StoredGameState"), nil, "retail RestorePackagedBountyGameState cleared seat 2 StoredGameState")
    eq(a2.g.GameState.PrimaryWeaponName, "WeaponAxe", "seat 2 equipped WeaponAxe")
  end)

  -- Re-entering both seats confirms both StoredGameState entries remain nil (persisted clear)
  a2.AuthSink.withSeat(a2.game, 1, function()
    eq(rawget(a2.g, "StoredGameState"), nil, "seat 1 StoredGameState stayed nil")
  end)
  a2.AuthSink.withSeat(a2.game, 2, function()
    eq(rawget(a2.g, "StoredGameState"), nil, "seat 2 StoredGameState stayed nil")
  end)

  a2.Ctx.detach(a2.s, a2.g)
  a2.Hooks.uninstall(a2.reg, a2.g)
  os.remove(saveDir .. "\\h2tsave.cur")
  os.remove(saveDir .. "\\h2tsave.prev")
  os.remove(saveDir .. "\\h2tsave.tmp")
  os.execute('rmdir "' .. saveDir .. '" >NUL 2>&1')
end)

local elapsed = os.clock() - t0
io.write(("\nd137_w5_pres_audio_save: %d passed, %d failed (%.3fs)\n"):format(passed, failed, elapsed))
if failed > 0 then
  os.exit(1)
end
os.exit(0)
