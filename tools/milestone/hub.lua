-- The Crossroads pre-state (test-only, docs/milestone.md §8, M0 G4; staged for
-- the authority as dual_hub.lua). Never part of src/ (D029).
--
-- Retail never cold-boots into the hub: OnPreThingCreation calls
-- StartNewGame(<map>) when GameState is nil (RoomLogic.lua:147-148) and the
-- run's CreateRoom(RoomData[<map>]) has no RoomData for a hub map. The hub is
-- reached at the end of a night: KillHero (DeathLoopLogic.lua:2-215) writes
-- the night's death records, sets CurrentRun.Hero.IsDead and loads the death
-- map; that load's OnPreThingCreation returns early for a dead hero without
-- RoomData (RoomLogic.lua:157-160) and OnAnyLoad runs the hub's OnLoadEvents
-- (StartDeathLoop -> DeathAreaRoomTransition, RoomLogic.lua:248-254,
-- DeathLoopData.lua:24-117). A save written there (KillHero's RequestSave,
-- StartNextMap = the death map) loads the same way.
--
-- reset new Hub_Main|Hub_PreRun is that load: the reset hook (tools/dual/reset.lua)
-- turns the stock StartNewGame(<hub>) of the cold boot into
-- StartNewGame(<night room>) (preset writes and the night walk as for
-- reset new <room>), then Hub.endNight writes what KillHero writes before its
-- LoadMap, and the stock handler goes on exactly as after a death.
--
-- Hub.endNight, in KillHero's order (only the records; no presentation):
--   the night room entered (StartRoom's records, Night.enterRecords);
--   opts.cleared: the stock RecordRunCleared (a won night: the guardian kill
--     ran it, RunLogic.lua:2037; KillHero then skips RecordRunStats);
--   AddTimerBlock HandleDeath, Hero.IsDead, ActiveBiomeTimer, SaveFirstKeepsakeSwapped (43-52);
--   easy mode increment (59-65), RecordRunStats when not cleared (66-68);
--   bounty streak and cause of death with no killer (76-101);
--   EndingHealth, RoomHistory insert + UpdateRunHistoryCache (131-133);
--   Money, rerolls, talent points, disabled shrine upgrades (135-138);
--   game phase countdown (140-147); the hero's health and mana (149-155);
--   boon store pins (157-162); run resources (166-170);
--   the death map choice (171-185); PreDeathTraits (186-189);
--   LastUnderworldRunRecord / LastSurfaceRunRecord (190-205);
--   ClearUpgrades, FlipMapThings off (241-243);
--   then the death map load's own data initializers (Hub.loadInit).
-- Not written (the test's own pre-state, D035 rule 2): DeathPresentation
-- (Moros and death dialogue: T3's subject), InvalidateCheckpoint and the
-- save (RequestSave; trio runs with saves off), audio, UI, ReloadAmmo,
-- UnloadPackages, RandomSetNextInitSeed (the hub load already seeded), dream
-- run stripping (no dream nights here).
--
-- Hub_PreRun: retail enters it from Hub_Main through the PreRunExit door
-- (391697, DeathLoopData.lua:4463-4475: DeathAreaSwitchRoom
-- { Name = "Hub_PreRun", HeroStartPoint = 40009, HeroEndPoint = 40012 }),
-- or dies into it in a bounty or dream night (OnDeathLoadRequirements 5520).
-- Hub.switchedFrom writes what Hub_Main's entry and that door leave before
-- the Hub_PreRun load: StartDeathLoop's visit records (DeathLoopLogic.lua:271-275),
-- DeathAreaRoomTransition's CurrentHubRoom (352-353), DeathAreaSwitchRoom's
-- NextHeroStartPoint/EndPoint (293-294). Hub_PreRun's OnLoadEvents then
-- take the DeathAreaRoomTransition entry (CurrentHubRoom is set), as after the door.
-- Not written: Hub_Main's own room events (NPC placement, its narrative
-- events) and the door's narrative block (BlockHubExitForNarrative): the
-- test's own pre-state.
local Hub = { MAIN = "Hub_Main", PRERUN = "Hub_PreRun", FLASHBACK = "Flashback_Hub_Main", DEFAULT_NIGHT = "F_Opening01" }
-- The PreRunExit door of Hub_Main (DeathLoopData.lua:4463).
Hub.PRERUN_DOOR = 391697

function Hub.isHub(g, map)
  return type(g.HubRoomData) == "table" and type(g.HubRoomData[map]) == "table"
end

-- The hub maps reset new accepts: the death maps (Hub_Main, Flashback_Hub_Main) and the room behind its run door.
function Hub.checkTarget(g, map)
  if map ~= Hub.MAIN and map ~= Hub.PRERUN and map ~= Hub.FLASHBACK then
    return nil, map .. " is not reachable by reset new (hub targets: " .. Hub.MAIN .. ", " .. Hub.PRERUN .. ", " .. Hub.FLASHBACK .. ")"
  end
  if not Hub.isHub(g, map) then return nil, "no HubRoomData for " .. map end
  return true
end

-- KillHero's death map (DeathLoopLogic.lua:171-185).
function Hub.deathMap(g)
  local deathMap = g.GameData.HubMapName
  for name, data in pairs(g.HubRoomData) do
    if data.OnDeathLoadRequirements ~= nil then
      for _, requirements in pairs(data.OnDeathLoadRequirements) do
        if g.IsGameStateEligible(data, requirements) then
          deathMap = name
          break
        end
      end
    end
  end
  return deathMap
end

-- KillHero's records of the night ending in run.CurrentRoom (see the header).
-- Night: tools/dual/night.lua (Night.enterRecords). Returns a status table.
function Hub.endNight(g, run, Night, opts)
  opts = opts or {}
  local status = { result = "ended", night = run.CurrentRoom and run.CurrentRoom.Name }
  local room = run.CurrentRoom
  local state = g.GameState
  if type(room) ~= "table" then return { result = "noroom" } end
  -- The night room was entered (its StartRoom), the night was fought in it.
  if Night then Night.enterRecords(g, run, room) end
  if opts.cleared then g.RecordRunCleared() end

  g.AddTimerBlock(run, "HandleDeath")
  run.Hero.IsDead = true
  run.ActiveBiomeTimer = false
  run.SaveFirstKeepsakeSwapped = false
  if g.ShouldIncrementEasyMode() and not g.EasyModeIsAtCap() then
    state.EasyModeLevel = state.EasyModeLevel + 1
    run.EasyModeIncremented = true
    state.EasyModeHadMaxPresentation = false
    g.SetConfigOption({ Name = "EasyModeIncremented", Value = true })
  end
  if not run.Cleared then g.RecordRunStats() end
  g.InvalidateCheckpoint()
  -- No killer (KillHero 26-30 with no AttackerTable).
  run.KilledByName = nil
  if not run.BountyCleared then
    if run.ActiveBounty ~= nil then
      state.PackagedBountyClearStreak[run.ActiveBounty] = 0
      if g.BountyData[run.ActiveBounty].RandomBountyStreakEligible then state.RandomBountyClearStreak = 0 end
    end
    if not run.Cleared and room.BackupCauseOfDeath ~= nil then
      state.CauseOfDeath = room.BackupCauseOfDeath
      state.CauseOfDeathDisplay = room.BackupCauseOfDeath
      if room.CauseOfDeathDisplayData and g.IsGameStateEligible(room, room.CauseOfDeathDisplayData.GameStateRequirements) then
        state.CauseOfDeathDisplay = room.CauseOfDeathDisplayData.Name
      end
    end
  end

  room.EndingHealth = run.Hero.Health
  table.insert(run.RoomHistory, room)
  g.UpdateRunHistoryCache(run, room)

  state.Resources.Money = 0
  run.NumRerolls = g.GetTotalHeroTraitValue("RerollCount")
  run.NumTalentPoints = g.GetTotalHeroTraitValue("TalentPointCount")
  run.ShrineUpgradesDisabled = {}
  state.GamePhaseRunsRemaining = state.GamePhaseRunsRemaining - 1
  if state.GamePhaseRunsRemaining <= 0 then
    state.GamePhaseRunsRemaining = g.GetRunsUntilNextGamePhase()
    state.GamePhase = state.GamePhase + 1
    if state.GamePhase > #g.GamePhaseData.GamePhases then state.GamePhase = 1 end
  end
  local hero = run.Hero
  hero.Health = hero.MaxHealth
  hero.HealthBuffer = 0
  hero.Mana = hero.MaxMana
  hero.ReserveManaSources = {}
  hero.ReserveHealthSources = {}
  hero.ReserveHealthExtra = 0
  for i = 1, #state.StoreItemPins do
    if state.StoreItemPins[i].StoreName == "TraitData" then state.StoreItemPins[i] = nil end
  end
  state.StoreItemPins = g.CollapseTable(state.StoreItemPins)
  for name, data in pairs(g.ResourceData) do
    if data.RunResource then state.Resources[name] = 0 end
  end
  status.deathMap = Hub.deathMap(g)
  state.LocationName = g.HubRoomData.BaseHub.SaveProfileLocationText
  if hero.PreDeathTraits == nil then hero.PreDeathTraits = hero.Traits end
  if not run.ActiveBounty and not run.IsDreamRun then
    local record = { ResourcesGained = g.DeepCopyTable(run.ResourcesGained), RoomsEntered = g.DeepCopyTable(run.RoomsEntered) }
    if run.BiomesReached.F then state.LastUnderworldRunRecord = record else state.LastSurfaceRunRecord = record end
  end
  -- ClearUpgrades adds the ActiveWhileDead meta upgrade traits (RoomLogic.lua:2661-2713).
  local ok, err = pcall(g.ClearUpgrades)
  if not ok then status.result, status.error = "error", "ClearUpgrades: " .. tostring(err) end
  g.SetConfigOption({ Name = "FlipMapThings", Value = false })
  return status
end

-- The data initializers every map load runs first (OnPreThingCreation,
-- RoomLogic.lua:136-145; ResetUI writes the run's tooltip health). Retail's
-- death map load runs them on the GameState
-- and CurrentRun the night left; here the night was made inside this same
-- load's StartNewGame, after they ran on nothing, so they run again on it.
Hub.LOAD_INIT = { "GameStateInit", "RunStateInit", "DoPatches", "NarrativeInit", "CodexInit", "ResetUI" }
function Hub.loadInit(g)
  for _, name in ipairs(Hub.LOAD_INIT) do g[name]() end
end

-- Hub_Main entered, then left through the PreRunExit door (see the header).
-- Sets the session globals the door leaves for the Hub_PreRun load.
function Hub.switchedFrom(g, run, from, to)
  local data = g.HubRoomData[from]
  local hubBiome = "Hub"
  g.GameState.BiomeVisits[hubBiome] = (g.GameState.BiomeVisits[hubBiome] or 0) + 1
  run.BiomesReached[hubBiome] = true
  run.BlockDeathAreaTransitions = false -- set by StartDeathLoop, cleared by its DeathAreaRoomTransition
  g.PreviousDeathAreaRoom, g.CurrentHubRoom = nil, data
  local door = data.ObstacleData and data.ObstacleData[Hub.PRERUN_DOOR]
  local args = door and door.OnUsedFunctionArgs or {}
  if args.Name ~= to then return nil, "door " .. Hub.PRERUN_DOOR .. " of " .. from .. " does not lead to " .. to end
  run.NextHeroStartPoint = args.HeroStartPoint
  run.NextHeroEndPoint = args.HeroEndPoint
  -- The portrait count of the room left (DeathLoopLogic.lua:318-325): Hub_Main's
  -- NPC units are not placed here (its room events), so none are counted.
  run.HubPortraitCount = math.max(run.HubPortraitCount or 0, 0)
  return true
end

-- One word for status lines: ended:F_Opening01:deathMap=Hub_Main[:switched][:error=...]
function Hub.text(status)
  if type(status) ~= "table" then return "none" end
  local text = status.result .. ":" .. tostring(status.night) .. ":deathMap=" .. tostring(status.deathMap)
  if status.cleared then text = text .. ":cleared" end
  if status.switched then text = text .. ":switched=" .. status.switched end
  if status.error then text = text .. ":error=" .. tostring(status.error):gsub("%s", "_"):sub(1, 160) end
  return text
end

return Hub
