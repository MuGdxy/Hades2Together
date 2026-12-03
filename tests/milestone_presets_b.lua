-- Offline verification of the M0 S6-S11 area presets (P6_base .. P11):
--   1. Every preset loads through tools/milestone/state.lua and passes all stock
--      invariants against the installed retail data tables and RunStateInit.
--   2. Every name written into named stock tables is defined in Content/Scripts.
--   3. Every S6-S11 retail gate (RequirementsData, NPCData, EnemyData,
--      WorldUpgradeData, QuestData, RoomData, DeathLoopData) evaluates as
--      expected via retail IsGameStateEligible / IsTextLineEligible.
--
--   luatex --luaonly tests/milestone_presets_b.lua <Hades II>/Content/Scripts
local scripts = assert(arg[1], "pass the installed Content/Scripts directory")
local State = assert(loadfile("tools/milestone/state.lua"))()
local g = dofile("tests/lib/stock_world.lua")(scripts)

-- 1. Collect defined symbols from retail scripts (same check as milestone_presets_stock).
local defined = {}
do
  local pipe = assert(io.popen('dir /b "' .. scripts:gsub("/", "\\") .. '\\*.lua"'))
  local files = {}
  for name in pipe:lines() do files[#files + 1] = name:gsub("%s+$", "") end
  pipe:close()
  table.sort(files)
  for _, file in ipairs(files) do
    local f = assert(io.open(scripts .. "/" .. file, "rb"))
    local text = f:read("*a")
    f:close()
    for name in text:gmatch("\n[ \t]*([%a_][%w_]*)[ \t]*=") do defined[name] = true end
  end
end
assert(defined.ZagreusPastMeeting06 and defined.QuestRescueFatesTrue, "stock scripts parsed")

local NAMED = {
  TextLinesRecord = true,
  EncountersOccurredCache = true,
  EncountersCompletedCache = true,
  RoomsEntered = true,
  RoomCountCache = true,
  EnemyKills = true,
  WorldUpgrades = true,
  WorldUpgradesAdded = true,
  WorldUpgradesViewed = true,
  WorldUpgradesRevealed = true,
  UseRecord = true,
  LastBossHealthBarRecord = true,
  QuestsViewed = true,
  Resources = true,
  LifetimeResourcesGained = true,
  LifetimeResourcesSpent = true,
  WeaponsUnlocked = true,
  GiftRecord = true,
}

local function readPreset(name)
  local f = io.open("tools/milestone/presets/" .. name .. ".lua", "rb")
  if not f then return nil end
  local text = f:read("*a")
  f:close()
  return text
end

local PRESETS = {
  "P6_base", "P6_02", "P6_02_2", "P6_03", "P6_04", "P6_04_2", "P6_04_3", "P6_05",
  "P7a", "P7b", "P7", "P8a", "P9", "P10", "P11a", "P11b", "P11c", "P11",
}

local function boot(presetName)
  g.GameState = {}
  g.CurrentRun = {}
  g.MapState = { ActiveObstacles = {}, OfferedExitDoors = {} }
  g.SessionState = {}
  g.SessionMapState = { RequirementChecksThisFrame = 0, WeaponsUnlocked = {} }
  g.GameStateInit()
  g.RunStateInit()
  g.CurrentRun.Hero = g.DeepCopyTable(g.HeroData)
  g.CurrentRun.EnteredBiomes = 1
  g.CurrentRun.CurrentRoom = g.DeepCopyTable(g.RoomData.F_Opening01)
  local chain, err = State.loadPreset(readPreset, presetName)
  assert(chain, "loadPreset " .. presetName .. ": " .. tostring(err))
  local env = State.env(g)
  local res, errs = State.apply(env, chain.writes)
  assert(res, "State.apply " .. presetName .. " failed:\n" .. table.concat(errs or {}, "\n"))
  return chain
end

-- Check all 18 presets load, pass invariants, have no Resources, and reference only retail names.
local checkedNames, missing = 0, {}
for _, name in ipairs(PRESETS) do
  local chain = boot(name)
  for _, w in ipairs(chain.writes) do
    assert(not (w.root == "GameState" and w.keys[1] == "Resources"),
      name .. ": presets must not write GameState.Resources (M0 §4.2)")
    if w.root == "GameState" and w.keys[1] == "GiftRecord" then
      assert(#w.keys >= 3, name .. ": GameState.GiftRecord[npc] must be a resource table (GiftLogic.lua:209), got " .. w.text)
    end
    for i = 1, #w.keys - 1 do
      if NAMED[w.keys[i]] and type(w.keys[i + 1]) == "string" then
        local sym = w.keys[i + 1]
        checkedNames = checkedNames + 1
        if not defined[sym] then missing[#missing + 1] = name .. ": " .. w.text end
      end
    end
  end
  for npc, rec in pairs(g.GameState.GiftRecord or {}) do
    assert(type(rec) == "table", name .. ": GameState.GiftRecord." .. tostring(npc) .. " must be a table, got " .. type(rec))
  end
end
assert(#missing == 0, "undefined retail names in S6-S11 presets:\n" .. table.concat(missing, "\n"))

local function eligible(reqs, source)
  return g.IsGameStateEligible(source or {}, reqs) == true
end

local function namedReq(name)
  return eligible({ NamedRequirements = { name } })
end

local function lineEligible(npc, lineSet, lineName)
  local lines = assert(lineSet[lineName], "missing line " .. lineName)
  return g.IsTextLineEligible(g.CurrentRun, npc, lines) == true
end

local function firstPriorityLine(npc, lineSet, priorityList)
  for _, entry in ipairs(priorityList) do
    local names = type(entry) == "table" and entry or { entry }
    for _, name in ipairs(names) do
      local lines = lineSet[name]
      if lines and g.IsTextLineEligible(g.CurrentRun, npc, lines) == true then return name end
    end
  end
  return nil
end

-- ---- S6: Zagreus chain, I_Story01, HadesSpear01, ZeusPalaceMeeting02 ----
boot("P6_base")
assert(g.GameState.CompletedRunsCache == 4, "P6_base CompletedRunsCache=4, got " .. tostring(g.GameState.CompletedRunsCache))
assert(g.GameState.ClearedUnderworldRunsCache == 1, "P6_base ClearedUnderworldRunsCache=1")
assert(g.GameState.ClearedSurfaceRunsCache == 1, "P6_base ClearedSurfaceRunsCache=1")
assert(not namedReq("Flashback01Unlocked"), "P6_base must not redirect deaths to Flashback_Hub_Main")
assert(not namedReq("Flashback02Unlocked"), "P6_base must not redirect deaths to Flashback_DeathArea")

boot("P6_02")
g.MapState.OfferedExitDoors = { [1] = {} }
assert(eligible(g.RoomData.I_Story01.AlwaysForceRequirements, g.RoomData.I_Story01), "6.1 I_Story01 forced on 1 door")
assert(lineEligible(g.EnemyData.NPC_Zagreus_Past_01, g.EnemyData.NPC_Zagreus_Past_01.InteractTextLineSets, "ZagreusPastMeeting02"), "6.2 ZagreusPastMeeting02 eligible")
assert(not lineEligible(g.EnemyData.NPC_Zagreus_Past_01, g.EnemyData.NPC_Zagreus_Past_01.InteractTextLineSets, "ZagreusPastMeeting03"), "6.2 ZagreusPastMeeting03 requires I_Story01")
assert(lineEligible(g.EnemyData.NPC_Zeus_Story_01, g.EnemyData.NPC_Zeus_Story_01.InteractTextLineSets, "ZeusPalaceMeeting02"), "6.4 ZeusPalaceMeeting02 eligible")

boot("P6_02_2")
assert(lineEligible(g.EnemyData.NPC_Zagreus_Past_01, g.EnemyData.NPC_Zagreus_Past_01.InteractTextLineSets, "ZagreusPastMeeting02_2"), "6.2 02_2 eligible")
assert(not lineEligible(g.EnemyData.NPC_Zagreus_Past_01, g.EnemyData.NPC_Zagreus_Past_01.InteractTextLineSets, "ZagreusPastMeeting03"), "6.2 03 still ineligible without I_Story01")

boot("P6_03")
assert(lineEligible(g.EnemyData.NPC_Zagreus_Past_01, g.EnemyData.NPC_Zagreus_Past_01.InteractTextLineSets, "ZagreusPastMeeting03"), "6.2 03 eligible")

boot("P6_04")
assert(lineEligible(g.EnemyData.NPC_Zagreus_Past_01, g.EnemyData.NPC_Zagreus_Past_01.InteractTextLineSets, "ZagreusPastMeeting04"), "6.2 04 eligible")

boot("P6_04_2")
assert(lineEligible(g.EnemyData.NPC_Zagreus_Past_01, g.EnemyData.NPC_Zagreus_Past_01.InteractTextLineSets, "ZagreusPastMeeting04_2"), "6.2 04_2 eligible")

boot("P6_04_3")
assert(lineEligible(g.EnemyData.NPC_Zagreus_Past_01, g.EnemyData.NPC_Zagreus_Past_01.InteractTextLineSets, "ZagreusPastMeeting04_3"), "6.2 04_3 eligible")
assert(not eligible(g.RoomData.I_PostBoss01.ObstacleData[800279].SetupGameStateRequirements), "6.3 spear must not spawn before 04_3")

boot("P6_05")
assert(eligible(g.RoomData.I_PostBoss01.ObstacleData[800279].SetupGameStateRequirements), "6.3 HadesSpear01 spawns in P6_05")
assert(lineEligible(g.EnemyData.NPC_Zagreus_Past_01, g.EnemyData.NPC_Zagreus_Past_01.InteractTextLineSets, "ZagreusPastMeeting05"), "6.3 ZagreusPastMeeting05 eligible")
-- 6.3b negative: mirror blocked while spear active and unused, unblocked once used
g.CurrentRun.UseRecord.DreamBed01 = 1
g.MapState.ActiveObstacles[800279] = { Name = "HadesSpear01" }
assert(not eligible(g.RoomData.I_PostBoss01.ObstacleData[741588].OnUsedGameStateRequirements), "6.3b NightMirror01 blocked while spear unused")
g.CurrentRun.UseRecord.HadesSpear01 = 1
assert(eligible(g.RoomData.I_PostBoss01.ObstacleData[741588].OnUsedGameStateRequirements), "6.3 NightMirror01 unlocked after spear used")

-- ---- S7: StormStop ----
boot("P7a")
g.CurrentRun.RoomsEntered.Q_Boss01 = 1
g.CurrentRun.Cleared = true
g.GameState.Resources.MixerQBoss = 1
assert(lineEligible(g.EnemyData.NPC_Hecate_01, g.EnemyData.NPC_Hecate_01.InteractTextLineSets, "HecateAboutTyphonFight03"), "7.1 HecateAboutTyphonFight03 eligible")
g.GameState.TextLinesRecord.HecateAboutTyphonFight03 = true
assert(lineEligible(g.EnemyData.NPC_Hecate_01, g.EnemyData.NPC_Hecate_01.InteractTextLineSets, "HecateAboutStormStop01"), "7.2 HecateAboutStormStop01 eligible")

boot("P7b")
assert(eligible(g.WorldUpgradeData.WorldUpgradeStormStop.GameStateRequirements), "7.3 WorldUpgradeStormStop eligible")

boot("P7")
assert(g.GameState.WorldUpgradesAdded.WorldUpgradeStormStop == true, "7.4 StormStop added")
assert(not g.GameState.TyphonDefeatedWithStormStop, "7.4 TyphonDefeatedWithStormStop initially false")
assert(not namedReq("SurfaceRouteLockedByTyphonKill"), "7.4 surface door open before StormStop Typhon kill")
assert(eligible(g.HubRoomData.Hub_PreRun.ObstacleData[555784].SetupGameStateRequirements), "7.4 surface door 555784 active")
g.GameState.TyphonDefeatedWithStormStop = true
assert(namedReq("SurfaceRouteLockedByTyphonKill"), "7.6 SurfaceRouteLockedByTyphonKill true after kill")
assert(not eligible(g.HubRoomData.Hub_PreRun.ObstacleData[555784].SetupGameStateRequirements), "7.6 surface door 555784 locked")

-- ---- S8: TimeStop ----
boot("P8a")
assert(lineEligible(g.EnemyData.Chronos, g.EnemyData.Chronos.BossIntroTextLineSets, "ChronosBossWonAgainstHim01") == false, "8.1 ChronosBossWonAgainstHim01 already heard in P8a")
assert(eligible(g.WorldUpgradeData.WorldUpgradeTimeStop.GameStateRequirements), "8.3 WorldUpgradeTimeStop eligible")
assert(namedReq("SurfaceRouteLockedByTyphonKill"), "P8a surface still locked")
-- Also check 8.1 eligibility and priority on P6_base (before ChronosBossWonAgainstHim01)
boot("P6_base")
g.CurrentRun.CurrentRoom = g.DeepCopyTable(g.RoomData.I_Boss01)
assert(lineEligible(g.EnemyData.Chronos, g.EnemyData.Chronos.BossIntroTextLineSets, "ChronosBossWonAgainstHim01"), "8.1 ChronosBossWonAgainstHim01 eligible on P6_base")
local topChronos = firstPriorityLine(g.EnemyData.Chronos, g.EnemyData.Chronos.BossIntroTextLineSets, g.NarrativeData.Chronos.BossIntroTextLinePriorities)
assert(topChronos == "ChronosBossWonAgainstHim01", "8.1 top-priority Chronos BossIntro on P6_base must be ChronosBossWonAgainstHim01, got " .. tostring(topChronos))

-- ---- S9: Finale ----
boot("P9")
assert(namedReq("HecateMissing"), "9.1 HecateMissing true (Chronos Phases=3)")
assert(namedReq("InfiniteChronosDeathDefiance"), "9.1 InfiniteChronosDeathDefiance true")
assert(lineEligible(g.EnemyData.NPC_Zagreus_Past_01, g.EnemyData.NPC_Zagreus_Past_01.InteractTextLineSets, "ZagreusPastMeeting06"), "9.3 ZagreusPastMeeting06 eligible")

-- ---- S10: Post True Ending ----
boot("P10")
assert(not namedReq("HecateMissing"), "10.3 HecateMissing false after true ending")
assert(not namedReq("InfiniteChronosDeathDefiance"), "10.3 InfiniteChronosDeathDefiance false after true ending")
assert(not namedReq("SurfaceRouteLockedByTyphonKill"), "10.3 SurfaceRouteLockedByTyphonKill unlocked after true ending")
assert(eligible(g.HubRoomData.Hub_PreRun.ObstacleData[555784].SetupGameStateRequirements), "10.3 surface door 555784 unlocked")
g.CurrentRun.CurrentRoom = g.DeepCopyTable(g.RoomData.I_PreBoss01)
assert(lineEligible(g.EnemyData.NPC_Chronos_02, g.EnemyData.NPC_Chronos_02.InteractTextLineSets, "NeoChronosAboutTartarus01"), "11.1 NeoChronosAboutTartarus01 eligible in I_PreBoss01")
g.CurrentRun.CurrentRoom = g.DeepCopyTable(g.RoomData.P_PostBoss01)
assert(lineEligible(g.EnemyData.NPC_Chronos_02, g.EnemyData.NPC_Chronos_02.InteractTextLineSets, "NeoChronosAboutOlympus01"), "11.2 NeoChronosAboutOlympus01 eligible in P_PostBoss01")
g.GameState.TextLinesRecord.NeoChronosAboutTartarus01 = true
g.GameState.TextLinesRecord.NeoChronosAboutOlympus01 = true
assert(lineEligible(g.EnemyData.NPC_Moros_01, g.EnemyData.NPC_Moros_01.InteractTextLineSets, "MorosPostTrueEnding02"), "11.3 MorosPostTrueEnding02 eligible")

-- ---- S11: Epilogue ----
boot("P11a")
assert(namedReq("TrueFatesQuestUnlocked"), "11.4 TrueFatesQuestUnlocked true")
assert(namedReq("FatesQuestUnlocked"), "11.4 FatesQuestUnlocked true (RequireRunsSinceTextLines MorosFirstMeeting >= 2)")
assert(eligible(g.WorldUpgradeData.WorldUpgradeTaverna.GameStateRequirements), "11.4 WorldUpgradeTaverna eligible")
assert(eligible(g.WorldUpgradeData.WorldUpgradeBathHouse.GameStateRequirements), "11.4 WorldUpgradeBathHouse eligible")
assert(not eligible(g.WorldUpgradeData.WorldUpgradeFishingPoint.GameStateRequirements), "11.4 WorldUpgradeFishingPoint requires ToolFishingRod")
g.GameState.WeaponsUnlocked.ToolFishingRod = true
assert(eligible(g.WorldUpgradeData.WorldUpgradeFishingPoint.GameStateRequirements), "11.4 WorldUpgradeFishingPoint eligible once ToolFishingRod unlocked")

boot("P11b")
g.GameState.Resources.GiftPointsRare = 1
g.GameState.Resources.SuperGiftPoints = 1
g.GameState.Resources.GiftPointsEpic = 1
assert(lineEligible(g.EnemyData.NPC_Hecate_01, g.EnemyData.NPC_Hecate_01.GiftTextLineSets, "HecateBathHouse02"), "11.6 HecateBathHouse02 eligible")
assert(lineEligible(g.EnemyData.NPC_Moros_01, g.EnemyData.NPC_Moros_01.GiftTextLineSets, "MorosTaverna02"), "11.6 MorosTaverna02 eligible")
assert(lineEligible(g.EnemyData.NPC_Heracles_01, g.EnemyData.NPC_Heracles_01.InteractTextLineSets, "HeraclesFieldAboutFates01"), "11.6 HeraclesFieldAboutFates01 eligible")
assert(lineEligible(g.EnemyData.Prometheus, g.EnemyData.Prometheus.BossIntroTextLineSets, "PrometheusAboutMortals01"), "11.6 PrometheusAboutMortals01 eligible")
assert(lineEligible(g.EnemyData.Prometheus, g.EnemyData.Prometheus.BossIntroTextLineSets, "PrometheusAboutFates02"), "11.6 PrometheusAboutFates02 eligible")
do
  g.CurrentRun.Hero.Traits = g.CurrentRun.Hero.Traits or {}
  g.CurrentRun.Hero.TraitDictionary = g.CurrentRun.Hero.TraitDictionary or {}
  g.CurrentRun.CurrentRoom = g.DeepCopyTable(g.RoomData.P_Boss01)
  local topP1 = firstPriorityLine(g.EnemyData.Prometheus, g.EnemyData.Prometheus.BossIntroTextLineSets, g.NarrativeData.Prometheus.BossIntroTextLinePriorities)
  assert(topP1 == "PrometheusAboutFates02", "11.6 top Prometheus BossIntro on P11b must be PrometheusAboutFates02, got " .. tostring(topP1))
  g.GameState.TextLinesRecord.PrometheusAboutFates02 = true
  local topP2 = firstPriorityLine(g.EnemyData.Prometheus, g.EnemyData.Prometheus.BossIntroTextLineSets, g.NarrativeData.Prometheus.BossIntroTextLinePriorities)
  assert(topP2 == "PrometheusAboutMortals01", "11.6 next Prometheus BossIntro on P11b must be PrometheusAboutMortals01, got " .. tostring(topP2))
  g.GameState.TextLinesRecord.PrometheusAboutFates02 = nil
end
g.CurrentRun.CurrentRoom = g.DeepCopyTable(g.RoomData.Chaos_01)
assert(lineEligible(g.LootData.TrialUpgrade, g.LootData.TrialUpgrade.InteractTextLineSets, "ChaosAboutChronosNightmare01_B"), "11.6 ChaosAboutChronosNightmare01_B eligible")
do
  local pre = {}
  for _, entry in ipairs(g.NarrativeData.TrialUpgrade.InteractTextLinePriorities) do
    local names = type(entry) == "table" and entry or { entry }
    for _, name in ipairs(names) do
      if name == "ChaosAboutChronosNightmare01_B" then break end
      local lines = g.LootData.TrialUpgrade.InteractTextLineSets[name]
      if lines and g.IsTextLineEligible(g.CurrentRun, g.LootData.TrialUpgrade, lines) == true then pre[#pre + 1] = name end
    end
    if entry == "ChaosAboutChronosNightmare01_B" then break end
  end
  assert(#pre == 0, "11.6 TrialUpgrade higher-priority eligible lines before ChaosAboutChronosNightmare01_B: " .. table.concat(pre, ", "))
end
g.GameState.TextLinesRecord.ChaosAboutChronosNightmare01_B = true
g.CurrentRun.CurrentRoom = g.DeepCopyTable(g.RoomData.F_PostBoss01)
assert(lineEligible(g.EnemyData.NPC_Chronos_02, g.EnemyData.NPC_Chronos_02.InteractTextLineSets, "NeoChronosAboutFates01"), "11.6 NeoChronosAboutFates01 eligible in F_PostBoss01 once Chaos line recorded")
g.GameState.TextLinesRecord.HecateBathHouse02 = true
assert(lineEligible(g.EnemyData.NPC_Hecate_01, g.EnemyData.NPC_Hecate_01.GiftTextLineSets, "HecateFishing02"), "11.6 HecateFishing02 eligible once HecateBathHouse02 recorded")

boot("P11c")
assert(lineEligible(g.EnemyData.NPC_Moros_01, g.EnemyData.NPC_Moros_01.InteractTextLineSets, "MorosAboutEpilogueProgress01"), "11.7 MorosAboutEpilogueProgress01 eligible")

boot("P11")
assert(namedReq("TrueFatesQuestCanBeCompleted"), "11.8 TrueFatesQuestCanBeCompleted true")
g.CurrentRun.CurrentRoom = { Name = "G_Combat03", RoomSetName = "G", UsedBlockDeath = true }
g.CurrentRun.RoomHistory = { { Name = "G_Combat01", UsedBlockDeath = true } }
assert(not namedReq("FatesDiscovered"), "11.8 FatesDiscovered false with only 2 rooms UsedBlockDeath")
g.CurrentRun.RoomHistory = { { Name = "G_Combat01", UsedBlockDeath = true }, { Name = "G_Combat02", UsedBlockDeath = true } }
assert(namedReq("FatesDiscovered"), "11.8 FatesDiscovered true with 2 prev rooms + CurrentRoom (SumPrevRooms=3 includes CurrentRoom)")
assert(lineEligible(g.EnemyData.NPC_Moros_01, g.EnemyData.NPC_Moros_01.DeathPresentationTextLineSets, "FatesEpilogue01"), "11.8 FatesEpilogue01 eligible")
local topDeath = firstPriorityLine(g.EnemyData.NPC_Moros_01, g.EnemyData.NPC_Moros_01.DeathPresentationTextLineSets, g.NarrativeData.NPC_Moros_01.DeathPresentationTextLinePriorities)
assert(topDeath == "FatesEpilogue01", "11.8 top-priority Moros death line on P11 must be FatesEpilogue01, got " .. tostring(topDeath))
g.GameState.TextLinesRecord.FatesEpilogue01 = true
assert(namedReq("ReachedEpilogue"), "11.9 ReachedEpilogue true")
assert(eligible(g.QuestData.QuestRescueFatesTrue.UnlockGameStateRequirements, g.QuestData.QuestRescueFatesTrue), "11.9 QuestRescueFatesTrue unlocked")
assert(eligible(g.QuestData.QuestRescueFatesTrue.CompleteGameStateRequirements, g.QuestData.QuestRescueFatesTrue), "11.9 QuestRescueFatesTrue complete")

print(("milestone_presets_b ok (%d presets, %d retail names, all S6-S11 gates matched)"):format(#PRESETS, checkedNames))
