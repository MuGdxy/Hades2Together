-- Offline validation of M0 presets P0-P5 (D059, mrun-a):
--   1. Every preset P0, P1-pre, P1, P2a, P2, P3a, P3, P4a, P4, P5 loads cleanly,
--      forms a cumulative chain rooted at P0, and passes tools/milestone/state.lua
--      stock invariants against the real installed retail data tables.
--   2. Every name written in TextLinesRecord, Encounters*, Rooms*, EnemyKills,
--      WorldUpgrades*, UseRecord, LastBossHealthBarRecord, QuestsViewed exists
--      in the installed Content/Scripts.
--   3. Each preset satisfies the exact retail gating conditions (IsGameStateEligible
--      on RequirementsData, EncounterData, WorldUpgradeData, NPCData, QuestData,
--      HubRoomData) for its milestone region S0-S5.
-- Run:
--   texlua tests/milestone_presets_a.lua "<Hades II>/Content/Scripts"
local scripts = assert(arg[1], "pass the installed Content/Scripts directory")
local State = assert(loadfile("tools/milestone/state.lua"))()
local g = assert(loadfile("tests/lib/stock_world.lua"))()(scripts)

local PRESETS = { "P0", "P1-pre", "P1", "P2a", "P2", "P3a", "P3", "P4a", "P4", "P5" }

local function readPreset(name)
  local f = io.open("tools/milestone/presets/" .. name .. ".lua", "rb")
  if not f then return nil end
  local text = f:read("*a")
  f:close()
  return text
end

-- 1. Check every named key exists in installed retail scripts.
local defined = {}
do
  local pipe = assert(io.popen('dir /b "' .. scripts:gsub("/", "\\") .. '\\*.lua"'))
  for file in pipe:lines() do
    file = file:gsub("%s+$", "")
    local f = assert(io.open(scripts .. "/" .. file, "rb"))
    local text = "\n" .. f:read("*a")
    f:close()
    for name in text:gmatch("\n[ \t]*([%a_][%w_]*)[ \t]*=") do defined[name] = true end
  end
  pipe:close()
end
assert(defined.ApolloFirstPickUp and defined.BossTyphonHead01 and defined.WorldUpgradeSurfacePenaltyCure,
  "retail scripts parsed")

local NAMED = {
  TextLinesRecord = true, EncountersOccurredCache = true, EncountersCompletedCache = true,
  RoomsEntered = true, RoomCountCache = true, EnemyKills = true,
  WorldUpgrades = true, WorldUpgradesAdded = true, WorldUpgradesViewed = true,
  WorldUpgradesRevealed = true, UseRecord = true, LastBossHealthBarRecord = true,
  QuestsViewed = true, Resources = true,
}

local function freshWorld(presetName)
  g.GameState = {}
  g.CurrentRun = {}
  g.GameStateInit()
  g.RunStateInit()
  g.CurrentRun.Hero = g.DeepCopyTable(g.HeroData)
  g.CurrentRun.Hero.TraitDictionary = {}
  g.CurrentRun.CurrentRoom = g.DeepCopyTable(g.RoomData.F_Opening01)
  local chain, cerr = State.loadPreset(readPreset, presetName)
  assert(chain, "loadPreset " .. presetName .. " failed: " .. tostring(cerr))
  assert(chain.names[1] == "P0", presetName .. " must chain from P0, got " .. tostring(chain.names[1]))
  local env = State.env(g)
  local ok, errs = State.apply(env, chain.writes)
  assert(ok, "State.apply " .. presetName .. " failed: " .. table.concat(errs or {}, "; "))
  return chain
end

local checkedNames = 0
local missingNames = {}
for _, name in ipairs(PRESETS) do
  local chain = freshWorld(name)
  -- Dry-run validate against fresh empty state with retail data tables.
  local env = State.env(g)
  local vok, verrs = State.validate(chain.writes, env.data, env.runStateInit)
  assert(vok, "State.validate " .. name .. " failed: " .. table.concat(verrs or {}, "; "))
  for _, w in ipairs(chain.writes) do
    for i = 1, #w.keys - 1 do
      if NAMED[w.keys[i]] and type(w.keys[i + 1]) == "string" then
        local sym = w.keys[i + 1]
        checkedNames = checkedNames + 1
        if not defined[sym] then missingNames[#missingNames + 1] = name .. ": " .. w.text end
      end
    end
  end
end
assert(#missingNames == 0, "undefined retail names in P0-P5:\n" .. table.concat(missingNames, "\n"))

local function eligible(source, reqs)
  return g.IsGameStateEligible(source or {}, reqs or {}) == true
end

local function namedEligible(reqName)
  local reqs = assert(g.NamedRequirementsData[reqName], "missing NamedRequirementsData." .. reqName)
  return eligible({}, reqs)
end

-- 2. Verify retail gating conditions on each preset P0-P5.
-- P0: new save
freshWorld("P0")
assert(g.GetCompletedRuns() == 0, "P0 CompletedRuns == 0")
assert(eligible(g.EncounterData.OpeningEmpty, g.EncounterData.OpeningEmpty.GameStateRequirements),
  "P0 OpeningEmpty eligible")
assert(not namedEligible("AlchemyUnlocked"), "P0 AlchemyUnlocked false")

-- P1-pre: first hub after opening night
freshWorld("P1-pre")
assert(g.GetCompletedRuns() == 0, "P1-pre CompletedRuns == 0 (cauldron locked)")
assert(not eligible(g.EncounterData.OpeningEmpty, g.EncounterData.OpeningEmpty.GameStateRequirements),
  "P1-pre OpeningEmpty no longer eligible after ApolloUpgrade")
assert(eligible(g.EncounterData.FCastTutorialFight, g.EncounterData.FCastTutorialFight.GameStateRequirements),
  "P1-pre FCastTutorialFight eligible for second night")

-- P1: second night onwards
freshWorld("P1")
assert(g.GameState.CompletedRunsCache == 1, "P1 CompletedRunsCache == 1")
assert(g.GameState.ClearedRunsCache == 0, "P1 ClearedRunsCache == 0")

-- P2a: first underworld clear before HecateAboutChronosBossW01
freshWorld("P2a")
assert(g.GameState.CompletedRunsCache == 2, "P2a CompletedRunsCache == 2")
assert(g.GameState.ClearedRunsCache == 1 and g.GameState.ClearedUnderworldRunsCache == 1,
  "P2a ClearedUnderworldRunsCache == 1")
assert(not g.GameState.TextLinesRecord.HecateAboutChronosBossW01, "P2a before HecateAboutChronosBossW01")

-- P2: first underworld clear after HecateAboutChronosBossW01
freshWorld("P2")
assert(g.GameState.TextLinesRecord.HecateAboutChronosBossW01 == true, "P2 HecateAboutChronosBossW01 recorded")
assert(not namedEligible("AlchemyUnlocked"), "P2 AlchemyUnlocked still false")
assert(not eligible(g.WorldUpgradeData.WorldUpgradeAltRunDoor, g.WorldUpgradeData.WorldUpgradeAltRunDoor.GameStateRequirements),
  "P2 WorldUpgradeAltRunDoor not yet eligible")

-- P3a: alchemy unlocked, shadow & AltRunDoor revealed/viewed, not yet bought
freshWorld("P3a")
assert(namedEligible("AlchemyUnlocked"), "P3a AlchemyUnlocked true")
assert(eligible(g.WorldUpgradeData.WorldUpgradeMixerShadow, g.WorldUpgradeData.WorldUpgradeMixerShadow.GameStateRequirements),
  "P3a WorldUpgradeMixerShadow eligible")
assert(eligible(g.WorldUpgradeData.WorldUpgradeAltRunDoor, g.WorldUpgradeData.WorldUpgradeAltRunDoor.GameStateRequirements),
  "P3a WorldUpgradeAltRunDoor eligible")
assert(g.GameState.WorldUpgradesViewed.WorldUpgradeMixerShadow == true
  and g.GameState.WorldUpgradesViewed.WorldUpgradeAltRunDoor == true,
  "P3a shadow and AltRunDoor viewed")
assert(not g.GameState.WorldUpgrades.WorldUpgradeAltRunDoor, "P3a AltRunDoor not yet bought")
local lockedDoor = g.HubRoomData.Hub_PreRun.ObstacleData[558268]
local surfaceDoor = g.HubRoomData.Hub_PreRun.ObstacleData[555784]
assert(eligible(lockedDoor, lockedDoor.SetupGameStateRequirements), "P3a surface door 558268 still locked")
assert(not eligible(surfaceDoor, surfaceDoor.SetupGameStateRequirements), "P3a surface door 555784 not open yet")

-- P3: surface route open, curse not yet cured
freshWorld("P3")
assert(g.GameState.WorldUpgrades.WorldUpgradeAltRunDoor == true, "P3 AltRunDoor bought")
assert(eligible(surfaceDoor, surfaceDoor.SetupGameStateRequirements), "P3 surface door 555784 open")
assert(not g.GameState.WorldUpgrades.WorldUpgradeSurfacePenaltyCure, "P3 SurfacePenaltyCure not yet bought")
assert(eligible(g.WorldUpgradeData.WorldUpgradeQuestLog, g.WorldUpgradeData.WorldUpgradeQuestLog.GameStateRequirements),
  "P3 WorldUpgradeQuestLog eligible")
assert(not namedEligible("QuestLogUnlocked"), "P3 QuestLogUnlocked still false")

-- P4a: Moros unlocked, ready for MorosGrantsSurfacePenaltyCure01 once cursed
freshWorld("P4a")
assert(namedEligible("QuestLogUnlocked"), "P4a QuestLogUnlocked true")
assert(eligible(g.WorldUpgradeData.WorldUpgradeMorosUnlock, g.WorldUpgradeData.WorldUpgradeMorosUnlock.GameStateRequirements),
  "P4a WorldUpgradeMorosUnlock eligible")
assert(g.GameState.WorldUpgrades.WorldUpgradeMorosUnlock == true, "P4a MorosUnlock bought")
assert(g.GameState.TextLinesRecord.MorosSecondAppearance == true, "P4a MorosSecondAppearance recorded")
assert(not namedEligible("MorosFirstSurfaceAppearance"), "P4a MorosFirstSurfaceAppearance false without curse")
g.CurrentRun.Hero.TraitDictionary.SurfacePenalty = { { Name = "SurfacePenalty" } }
assert(namedEligible("MorosFirstSurfaceAppearance"), "P4a MorosFirstSurfaceAppearance true with SurfacePenalty")
local morosCureLine = g.EnemyData.NPC_Moros_01.DeathPresentationTextLineSets.MorosGrantsSurfacePenaltyCure01
assert(eligible(morosCureLine, morosCureLine.GameStateRequirements),
  "P4a MorosGrantsSurfacePenaltyCure01 eligible with SurfacePenalty")
assert(not g.GameState.WorldUpgrades.WorldUpgradeSurfacePenaltyCure, "P4a SurfacePenaltyCure not yet bought")

-- P4: surface curse cured
freshWorld("P4")
assert(eligible(g.WorldUpgradeData.WorldUpgradeSurfacePenaltyCure, g.WorldUpgradeData.WorldUpgradeSurfacePenaltyCure.GameStateRequirements),
  "P4 WorldUpgradeSurfacePenaltyCure eligible")
assert(g.GameState.WorldUpgrades.WorldUpgradeSurfacePenaltyCure == true, "P4 SurfacePenaltyCure bought")
-- Verify N_Opening01 curse grant event is now ineligible
local curseEvent
for _, ev in ipairs(g.EncounterData.OpeningGeneratedN.StartRoomUnthreadedEvents or {}) do
  if ev.Args and ev.Args.TraitName == "SurfacePenalty" then curseEvent = ev; break end
end
if curseEvent and curseEvent.GameStateRequirements then
  assert(not eligible({}, curseEvent.GameStateRequirements), "P4 N_Opening01 no longer grants SurfacePenalty")
end

-- P5: one surface clear
freshWorld("P5")
assert(g.GameState.CompletedRunsCache == 3, "P5 CompletedRunsCache == 3")
assert(g.GameState.ClearedRunsCache == 2, "P5 ClearedRunsCache == 2")
assert(g.GameState.ClearedUnderworldRunsCache == 1, "P5 ClearedUnderworldRunsCache == 1")
assert(g.GameState.ClearedSurfaceRunsCache == 1, "P5 ClearedSurfaceRunsCache == 1")
assert(eligible(g.QuestData.QuestFirstSurfaceClear, g.QuestData.QuestFirstSurfaceClear.UnlockGameStateRequirements),
  "P5 QuestFirstSurfaceClear unlocked")
assert(eligible(g.QuestData.QuestFirstSurfaceClear, g.QuestData.QuestFirstSurfaceClear.CompleteGameStateRequirements),
  "P5 QuestFirstSurfaceClear completed")
assert(g.GameState.TextLinesRecord.ZeusPalaceFirstMeeting == true
  and g.GameState.TextLinesRecord.PalaceBoonExit01 == true,
  "P5 Olympus palace records present")
local zeusSecond = g.EnemyData.NPC_Zeus_Story_01.InteractTextLineSets.ZeusPalaceMeeting02
assert(eligible(zeusSecond, zeusSecond.GameStateRequirements), "P5 ZeusPalaceMeeting02 eligible")

print(("milestone_presets_a ok (%d presets, %d retail names verified)"):format(#PRESETS, checkedNames))
