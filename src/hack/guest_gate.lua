-- Guest view: default-deny gate for the local simulation of a play client.
--
-- A guest window only presents the authority's world. Its own copy of the
-- stock game must not start encounters, grant rewards, unlock exits, complete
-- prophecies, unlock achievements, touch the platform, change maps on its own
-- or write saves. On every play client this module
--   * routes the whole map load path (RoomLogic.lua OnAnyLoad) to a whitelist:
--     map, local hero host, camera, input and resources (docs/guest-view.md
--     has the keep/refuse tables). StartRoom, RestoreUnlockRoomExits and the
--     Hub entries (hub OnLoadEvents, DeathAreaRoomTransition) all lead to
--     Gate.startRoom; SetupObstacle keeps only its look (no Lua binding, no
--     registry); LoadMap only runs for Gate.follow;
--   * wraps the stock entry points of Gate.REJECT, Gate.LOAD_REJECT,
--     Gate.PLATFORM, Gate.PERSIST, Gate.LOCAL_SPAWN and Gate.INTERACT: while
--     the gate is on each call is refused (the stock body never runs) and
--     counted; SetConfigOption passes only runtime presentation options and
--     the engine spawns are watched (Gate.SPAWN_WATCH);
--   * D040: the acceptance invariants are zero persistence (Gate.PERSIST),
--     zero platform calls (Gate.PLATFORM) and display only from the
--     authority (Gate.LOCAL_SPAWN, Gate.SPAWN_WATCH, view.lua viewLocal).
--     In-memory GameState changes of the local stock code are no failure;
--   * restores every original function and the session flags it set on
--     uninstall (hot reload).
-- Every wrapper is installed as soon as the stock script defines its target
-- (Gate.install is idempotent and also runs after each script import), so the
-- load path is routed before OnAnyLoad first runs. The status lines are in
-- hack/guest_gate_status.lua (config.diagnostics).

local Hooks = import("hack/hooks.lua")
local MpApi = import("multiplayer/mp_api.lua")
local Fallback = MpApi.Fallback
local SeatContext = import("hack/seat_context.lua")
local Migrate = import("migrate.lua")

local Gate = {}
Gate.STATE_SCHEMA = 1 -- resident state schema (src/reload.lua): the guest gate state and the stock originals it holds

-- Gameplay entry points (refused and counted; a normal guest session keeps
-- all of them at 0).
Gate.REJECT = {
  "StartEncounter", -- RoomLogic.lua:1848 encounters in progress, events, exits
  "SetupUnit", -- RoomLogic.lua:3214 ActiveEnemies/RequiredKillEnemies, AI; puppets never call it
  "Kill", -- CombatLogic.lua:3831 drops, money, on-death weapons, RequiredKill bookkeeping
  "SpawnRoomReward", -- RewardLogic.lua:303 boons/consumables, required pickups
  "UnlockRoomExits", -- RoomLogic.lua:3778 ExitsUnlocked, RequestSave, ValidateCheckpoint
  "SetupPreActivatedEnemies", -- RoomLogic.lua:1635 map-placed units would be SetupUnit'ed
  "LeaveRoom", -- RoomLogic.lua:4159 door use: run history, next room, LoadMap
  "DamageHero", -- CombatLogic.lua:1730 the local hero never takes local damage
  -- D075: the stock narrative runs on a guest only in this seat's private
  -- dialogue task (Gate.allowTalk, client/talk_local.lua); a shared dialogue
  -- is drawn from room.dlg (client/dialogue_view.lua).
  "PlayTextLines", -- NarrativeLogic.lua:190
  "PlayTextLine", -- NarrativeLogic.lua:350 TextLinesRecord 356-362
}

-- The Gate.REJECT entries passed in the private dialogue task (counted in
-- state.talkAllowed); every other caller is still refused.
Gate.LOCAL_TALK = { PlayTextLines = true, PlayTextLine = true }

-- The task of this seat's private dialogue (nil: none).
function Gate.allowTalk(state, co)
  state.talkTask = co
  if co then state.talkTasks = (state.talkTasks or 0) + 1 end
end

-- Further load-path entries refused and counted (reachable from the load
-- path or the hub without going through the routes above).
Gate.LOAD_REJECT = {
  "CheckQuestStatus", -- QuestLogLogic.lua:586 (RoomLogic.lua:225)
  "CheckProgressAchievements", -- AchievementLogic.lua:1 (RoomLogic.lua:226)
  "CheckAchievement", -- AchievementLogic.lua:37 UnlockAchievement + GameState.AchievementsUnlocked
  "StartDeathLoop", -- DeathLoopLogic.lua:268 GameState.BiomeVisits.Hub, DeathAreaRoomTransition
  "HubPostBountyLoad", -- DeathLoopLogic.lua:398 RestorePackagedBountyGameState, RichPresence
  "HubPostDreamLoad", -- DeathLoopLogic.lua:453 RichPresence, hub events
}

-- Engine entries that reach Steam (found by listing every call of
-- Content/Scripts, upper or lower case, that no script defines: 320 engine
-- names; docs/guest-view.md "零持久化与零平台副作用").
Gate.PLATFORM = {
  "UnlockAchievement", -- engine; AchievementLogic.lua:23, 50
  "SetRichPresence", -- engine; RoomLogic.lua:1092-1093, DeathLoopLogic.lua:356-357, 413-414, 469-470
  "SendProgressionEvents", -- engine; RunLogic.lua:1969 (run end statistics)
  "ClipEvent", -- engine (Steam timeline); CombatLogic.lua:4097, CombatPresentation.lua:2619, 4690, PresentationBiome*.lua
  "LoadCheckpoint", -- engine; Debug.lua:20
}

-- D040 zero persistence: every save and disk-write entry. The scripts never
-- write a file themselves; these six engine natives and their Lua gateways
-- are all of it (no Lua quit/exit or options-menu handler exists). Refused
-- and counted while the gate is on.
Gate.PERSIST = {
  "RequestSave", -- RunLogic.lua:2717, the gateway of all 9 Lua save requests
  "SaveCheckpoint", -- engine; RunLogic.lua:2722
  "Save", -- SaveLogic.lua:207, the engine calls it to build the save table
  "savebinary", -- engine; SaveLogic.lua:244 (inside Save), the only serialization
  "ValidateCheckpoint", -- engine; RunLogic.lua:2701, RoomLogic.lua:3838, 4404, DeathLoopLogic.lua:599
  "InvalidateCheckpoint", -- RunLogic.lua:2700, 20 callers, ends in ValidateCheckpoint
  "SaveProfile", -- engine; Debug.lua:646
  "SetConfigOption", -- engine; only Gate.CONFIG_RUNTIME names pass (route below)
}

-- SetConfigOption names that only change the running presentation: the stock
-- scripts set them around a screen, a room or a cutscene and set them back
-- (UILogic.lua, RoomPresentation.lua:17, RoomLogic.lua:174 ...), and none of
-- them is a player setting. Every other name is refused and counted: the
-- gameplay ones (EasyModeIncremented in DoPatches/KillHero, SprintAutoHold in
-- CheckAutoSprint), player settings (ShowGameplayTimer, TooltipShowDelay) and
-- the debug ones (Debug.lua, TestPerf.lua).
Gate.CONFIG_RUNTIME = {
  FullscreenEffectGroup = true, UseOcclusion = true, ExclusiveInteractGroup = true, FlipMapThings = true,
  BlockGameplayTimer = true, ScreenEdgeIndicatorOpacity = true, LuaGCStepSize = true,
  GamepadCursorControl = true, ZeroMouseTether = true, SubtitleASubString = true,
}
Gate.CONFIG_RUNTIME_PREFIX = "FreeFormSelect" -- gamepad navigation of menus
-- The stock GamepadNavigationDefaults (UIData.lua:2562, reset on every screen
-- close by OnScreenCloseFinished, UILogic.lua:658) are menu navigation state
-- too, including the stock spelling FreeFormSelecSearchFromId (found live).
function Gate.runtimeDefaults(g)
  return type(g.GamepadNavigationDefaults) == "table" and g.GamepadNavigationDefaults or {}
end

-- D040 display only from the authority: stock functions that create a
-- gameplay object (pickup, loot, money, unit) on the guest's own. Refused and
-- counted; the authority's copy arrives as a puppet. The local hero's lob
-- ammo is the reachable one (WeaponData_Lob.lua:64 OnProjectileDeathFunction).
Gate.LOCAL_SPAWN = {
  "WeaponLobAmmoDrop", -- WeaponLogic.lua:2080 LobAmmoPack with AttachedTable
  "CreateConsumableItem", -- InteractLogic.lua:819
  "CreateConsumableItemFromData", -- InteractLogic.lua:861
  "CreateLoot", -- RoomLogic.lua:2240
  "CreateStackLoot", -- RoomLogic.lua:2075
  "GiveLoot", -- RoomLogic.lua:2059
  "DropMoney", -- RoomLogic.lua:2602
  "SpawnObstacleOnProjectileDeath", -- projectile OnDeath spawns
  "ProjectileSpawnUnitOnDeath",
}

-- Engine spawns watched as a safety net (any other path to a gameplay
-- object). A spawn the view makes for a puppet carries H2TView = true.
-- Otherwise SpawnObstacle of a Lua-bound object (AttachedTable) or of a
-- ConsumableData/LootData name, and every SpawnUnit, is hidden at once
-- (alpha 0, no collision, not usable); an obstacle is destroyed right after.
Gate.SPAWN_WATCH = { "SpawnObstacle", "SpawnUnit" }

-- Local interaction and direct health costs. The stock OnUsed handler
-- (InteractLogic.lua:303-353) only dispatches on a Lua table bound by
-- SetupObstacle/SetupUnit, both refused here; these wrappers refuse the
-- dispatch targets themselves as well.
Gate.INTERACT = {
  -- InteractLogic.lua:292 writes CurrentRun.CurrentRoom.UseRecord, which the
  -- minimal room of a follow does not have (it would raise in OnUsed).
  "RecordUse",
  "UseLoot", -- InteractLogic.lua:621 boon pickup
  "UseConsumableItem", -- InteractLogic.lua:979 consumable, HealthCost (1071)
  "AttemptUseDoor", -- RoomLogic.lua:749 door use, HealthCost (810-812), LeaveRoom
  "UseNPC", -- InteractLogic.lua:61 dialogue, gifts
  "UseHealthFountain", -- InteractLogic.lua:741 heal, traits
  "DeathAreaSwitchRoom", -- DeathLoopLogic.lua:289 RequestSave (310) and LoadMap (328)
  "SacrificeHealth", -- InteractLogic.lua:1267 DeductHealth writes Hero.Health directly (1280-1289)
  "CheckAutoSprint", -- WeaponLogic.lua:118 GameState.SprintAutoHoldDetected, SetConfigOption
}

-- The Crossroads local mode (D068, docs/research/hub-local.md §2.4, §5.1):
-- the guest runs its own Crossroads with the retail scripts. Every target
-- passes to retail except these, which stay refused (or routed) as in puppet
-- mode: zero persistence and zero platform calls (D040 invariants 1 and 2),
-- the runtime-only SetConfigOption filter, and the sync points (D068: they
-- run on the authority; the departure doors become a sync request in H6).
Gate.SYNC_ENTRIES = { "UseEscapeDoor", "UseDreamRunDoor", "ConcludeFlashback" }
-- Main story lines (D066) are the team's: in local mode the seat's retail
-- choice of them becomes a sync request (hub H7, §4) instead of a local play.
local Mainline = import("gameplay/mainline_choices.lua")
function Gate.localMainline(state, textLines)
  local name = type(textLines) == "table" and textLines.Name or nil
  if type(name) ~= "string" then return false end
  if type(state.isMainlineTest) == "function" then
    local marked = state.isMainlineTest(name)
    if marked ~= nil then return marked end
  end
  return Mainline.dialogues[name] == true or Mainline.gifts[name] ~= nil
end

-- Main story gift tiers (perseat team_gift: the gate tiers, the tiers before
-- them, and any mainline dialogue played via GiveGift such as Taverna/Fishing
-- events after the numbered gift tiers, e.g. MorosTaverna02, HecateFishing02).
local mainlineGift = {}
for name, flag in pairs(Mainline.dialogues or {}) do
  if flag == true then mainlineGift[name] = true end
end
for tier, before in pairs(Mainline.gifts or {}) do
  mainlineGift[tier] = true
  for _, earlier in ipairs(before) do mainlineGift[earlier] = true end
end
function Gate.localMainlineGift(state, textLines)
  local name = type(textLines) == "table" and textLines.Name or nil
  if type(name) ~= "string" then return false end
  if type(state.isMainlineTest) == "function" then
    local marked = state.isMainlineTest(name)
    if marked ~= nil then return marked end
  end
  return mainlineGift[name] == true
end

function Gate.talkSync(state, g, source, textLines)
  state.talkSync = state.talkSync or { sent = 0, failed = 0 }
  local c = state.talkSync
  local send = state.hubTalk
  local npc = type(source) == "table" and source.Name or nil
  if type(send) ~= "function" or type(npc) ~= "string" then c.failed, c.last = c.failed + 1, "no client or npc"; return nil end
  local p = type(g.GetLocation) == "function" and type(source) == "table" and source.ObjectId and g.GetLocation({ Id = source.ObjectId }) or nil
  local x, y = p and (p.X or p.x), p and (p.Y or p.y)
  local ok, why
  if type(x) == "number" and type(y) == "number" then ok, why = send(npc, textLines.Name, x, y)
  else ok, why = send(npc, textLines.Name) end
  if ok then c.sent, c.last = c.sent + 1, npc .. ":" .. textLines.Name else c.failed, c.last = c.failed + 1, tostring(why) end
  return nil
end

-- World write requests (hub H5, §1.3 (a)): retail's data part runs on the
-- authority; in local mode the use becomes a claim (route below).
Gate.LOCAL_CLAIMS = { "UseGardenPlot", "GardenPlantSeed", "HandleGhostAdminPurchase", "UseShrineObject",
  "UseCauldronCookComplete", "GardenTimeTick", "CookTimeTick", "MailboxTimeTick", "CashOutQuest", "QuestScreenShowDescription" }
-- Hooked for the local mode's sync checks only (main story gift tiers, H7);
-- any other call of them passes to retail in local mode.
Gate.LOCAL_SYNC_HOOKS = { "GiveGift", "ShrineScreenRankUp", "ShrineScreenRankDown", "ShrineLogicResetAll", "CloseShrineUpgradeScreen" }
function Gate.localKept(name)
  for _, list in ipairs({ Gate.PERSIST, Gate.PLATFORM, Gate.SYNC_ENTRIES, Gate.LOCAL_CLAIMS }) do
    for _, kept in ipairs(list) do if kept == name then return true end end
  end
  return false
end

-- Routed entries: replaced by a guest version (see route below; SetConfigOption
-- is listed under Gate.PERSIST so each hooked name appears once).
Gate.ROUTED = { "StartRoom", "StartNewGame", "RestoreUnlockRoomExits", "DeathAreaRoomTransition", "RunEventsGeneric",
  "SetupObstacle", "LoadMap", "SpawnObstacle", "SpawnUnit",
  "OnProjectileCreation", "OnProjectileDeath", "resume" }

function Gate.new()
  return { installed = false, hooks = Hooks.new(), rejected = {}, seq = 0,
    startRoom = 0, failures = {}, log = {}, follows = 0, refusedLoads = {},
    config = {}, configRefused = {}, spawns = { view = 0, passed = 0, hidden = 0, destroyed = 0 }, localSpawned = {}, pendingDestroy = {}, frame = 0,
    startFailed = 0, exitFromDoor = { uses = 0, sent = 0, failed = 0 }, followTimeouts = 0,
    mode = "view", modes = { ["local"] = 0, view = 0 }, localPassed = 0,
    viewProjectiles = {}, spawningViewProjectile = false, viewProjTriggersSkipped = 0,
    viewObstacleIds = {}, viewTriggersSkipped = 0,
    nativeHeroIds = {}, nativeHeroTriggersSkipped = 0,
    lastSpawnSource = "none", fallbacks = Fallback.newBucket() }
end

-- A state made by an earlier release (hot reload) lacks the newer fields:
-- every field of Gate.new() that is missing gets its default; counters that
-- exist are kept.
function Gate.migrate(state)
  local migrated = Migrate.fill(state, Gate.new(), 2)
  if migrated > 0 then state.migrated = (state.migrated or 0) + migrated end
  return migrated
end

local function event(state, text)
  state.seq = state.seq + 1
  local log = state.log
  log[#log + 1] = ("%d %s"):format(state.seq, text)
  if #log > 40 then table.remove(log, 1) end
  if state.report then pcall(state.report, text) end
  return state.seq
end

-- Calls a stock helper when this build defines it. A missing or failing helper
-- is recorded and the remaining steps still run. state.stepErrors collects
-- the failures of the GuestStartRoom in progress.
local function call(state, g, name, ...)
  local fn = g[name]
  if type(fn) ~= "function" then
    state.failures[name] = "missing"
    if state.stepErrors then state.stepErrors[name] = "missing" end
    return
  end
  local ok, result = pcall(fn, ...)
  if not ok then
    state.failures[name] = tostring(result):gsub("[%z\1-\31\127]", " "):sub(1, 160)
    if state.stepErrors then state.stepErrors[name] = state.failures[name] end
    return
  end
  return result
end

-- GuestStartRoom steps without which the local room is not ready: D036
-- roomReady is withheld and the error reported (the local hero host and the
-- input routed to it).
Gate.CRITICAL = { "SetupHeroObject", "SwitchActiveUnit" }

local SESSION_FLAGS = { "BlockSpawns", "BlockHeroDeath" }

local function heroGuard(state, g, record)
  -- Local damage can never reach the hero: DamageHero is refused as well.
  call(state, g, "SetPlayerInvulnerable", "H2TGuest")
  local session = g.SessionState
  if type(session) == "table" then
    -- The values before the first guard, restored on uninstall.
    if not state.sessionSaved then
      state.sessionSaved = { table = session }
      for _, flag in ipairs(SESSION_FLAGS) do state.sessionSaved[flag] = session[flag] end
    end
    session.BlockSpawns = true -- HandleEnemySpawns waits on this
    session.BlockHeroDeath = true
  end
  local hero = SeatContext.taskHero(g)
  if hero and record then state.heroHp, state.heroId = hero.Health, hero.ObjectId end
end

-- Phase 1 (State): deterministic hero entrance placement with explicit spawnSource
-- tracking and D136 F3 fallback recording whenever own_hero coords are absent.
local function placeHeroAtEntrance(state, g, hero, room, hub)
  local spawn = state.followSpawn
  state.followSpawn = nil
  state.fallbacks = state.fallbacks or Fallback.newBucket()
  local reportFn = state.report
  if type(spawn) == "table" and type(spawn.x) == "number" and type(spawn.y) == "number" then
    local source = type(spawn.source) == "string" and spawn.source or "own_hero"
    state.lastSpawnSource = source
    if source ~= "own_hero" then
      Fallback.record(state.fallbacks, "guest_start_spawn_" .. source,
        ("room=%s x=%.1f y=%.1f"):format(tostring(room and room.Name), spawn.x, spawn.y), reportFn)
    end
    call(state, g, "Teleport", { Id = hero.ObjectId, OffsetX = spawn.x, OffsetY = spawn.y })
    if type(spawn.a) == "number" then
      local ang = spawn.a % 360
      if type(g.SetAngle) == "function" then
        call(state, g, "SetAngle", { Id = hero.ObjectId, Angle = ang })
      end
      if type(g.SetGoalAngle) == "function" then
        call(state, g, "SetGoalAngle", { Id = hero.ObjectId, Angle = ang, CompleteAngle = true })
      end
    end
    if type(spawn.vis) == "number" and spawn.vis <= 0.05 then
      call(state, g, "SetAlpha", { Id = hero.ObjectId, Fraction = spawn.vis, Duration = 0 })
      if hero.AttachedLightId ~= nil then
        call(state, g, "SetAlpha", { Id = hero.AttachedLightId, Fraction = spawn.vis, Duration = 0 })
      end
    end
    return source
  end
  if not hub and room.HeroStartPoint ~= nil then
    state.lastSpawnSource = "room_hero_start_point"
    Fallback.record(state.fallbacks, "guest_start_spawn_room_hero_start_point",
      ("room=%s point=%s"):format(tostring(room.Name), tostring(room.HeroStartPoint)), reportFn)
    call(state, g, "Teleport", { Id = hero.ObjectId, DestinationId = room.HeroStartPoint, OnlyIfDestinationExits = true })
    return "room_hero_start_point"
  end
  state.lastSpawnSource = "none"
  if not hub then
    Fallback.record(state.fallbacks, "guest_start_spawn_missing",
      "room=" .. tostring(room and room.Name), reportFn)
  end
  return "none"
end

-- Phase 2 (Pure Visual Projection = f(State), D136 A1 & S2):
-- Standalone, idempotent, read-only visual projection driven strictly by
-- `state.pendingVisualRoom` (populated only after Phase 1 room state init
-- marks `room.H2TGuestStarted == true`). Zero gameplay state writes, zero
-- FadeOut(0) sandwich, atomic FadeIn(0). Skipped cleanly in headless / skipVisuals.
function Gate.projectRoomVisuals(state, g)
  if type(state) ~= "table" or type(g) ~= "table" then return false end
  if state.skipVisuals == true then return false end
  local req = state.pendingVisualRoom
  if type(req) ~= "table" or req.seq == state.projectedVisualSeq then return false end
  local room = req.room
  if type(room) == "table" and room.H2TGuestStarted == false then return false end
  state.projectedVisualSeq = req.seq
  local roomData = req.roomData or {}
  local hub = req.hub
  if not hub then call(state, g, "SetupRoomArt", req.run, room) end
  call(state, g, "SetConfigOption", { Name = "FullscreenEffectGroup", Value = roomData.FullscreenEffectGroup or "Vignette" })
  if not roomData.IgnoreClamps then
    local clamps = roomData.CameraClamps or call(state, g, "GetDefaultClampIds")
    if clamps then call(state, g, "SetCameraClamp", { Ids = clamps, SoftClamp = roomData.SoftClamp }) end
  end
  local heroId = req.heroId
  if heroId ~= nil then
    call(state, g, "LockCamera", { Id = heroId, Duration = 0 })
  end
  call(state, g, "AdjustZoom", { Fraction = roomData.ZoomFraction or 1.0 })
  call(state, g, "ShowCombatUI", nil, {})
  call(state, g, "FadeIn", { Duration = 0.0 })
  state.visualProjections = (state.visualProjections or 0) + 1
  return true
end

-- Removes an object from the local gameplay registries and makes it unusable.
function Gate.disarm(g, id)
  if type(id) ~= "number" then return end
  if type(g.UseableOff) == "function" then pcall(g.UseableOff, { Id = id }) end
  local map = g.MapState
  if type(map) == "table" then
    for _, name in ipairs({ "ActiveObstacles", "RoomRequiredObjects" }) do
      if type(map[name]) == "table" then map[name][id] = nil end
    end
  end
  if type(g.LootObjects) == "table" then g.LootObjects[id] = nil end
end

local TRAIT_UI_ANCHORS = {
  "AnchorId", "TraitIconOverlay", "TraitInfoCardId", "TraitInfoUsesId",
  "TraitInfoChargeId", "TraitActiveOverlay", "AdditionalDataAnchorId",
  "AdvancedTooltipFrame", "AdvancedTooltipIcon", "Ordered",
}

local function clearTraitUiAnchors(traits)
  for _, trait in ipairs(type(traits) == "table" and traits or {}) do
    if type(trait) == "table" then
      for _, key in ipairs(TRAIT_UI_ANCHORS) do trait[key] = nil end
    end
  end
end

-- D096: stash sanitized local traits (H2TLocalSafe) across LoadMap so retail
-- DoPatches() (PatchLogic.lua:1175-1180) never treats stripped fields as
-- missing and re-adds unfiltered stock copies on room transitions.
local function stashSafeTraits(g)
  local hero = SeatContext.taskHero(g)
  if type(hero) ~= "table" or type(hero.Traits) ~= "table" or #hero.Traits == 0 then return nil, nil end
  local kept = {}
  for _, trait in ipairs(hero.Traits) do
    if type(trait) == "table" and trait.H2TLocalSafe == true then
      kept[#kept + 1] = trait
    end
  end
  local previous = hero.Traits
  hero.Traits = {}
  if type(hero.TraitDictionary) == "table" then hero.TraitDictionary = {} end
  if #kept > 0 then clearTraitUiAnchors(kept) end
  return previous, #kept > 0 and kept or nil
end

local NOOP = function() end

local function copyShallow(t)
  if type(t) ~= "table" then return nil end
  local out = {}
  for k, v in pairs(t) do out[k] = v end
  return out
end

local function restoreShallow(target, snap)
  if type(target) ~= "table" or type(snap) ~= "table" then return end
  for k in pairs(target) do target[k] = nil end
  for k, v in pairs(snap) do target[k] = v end
end

local function withSandbox(g, overrides, fn)
  local saved = {}
  for k, v in pairs(overrides) do
    saved[k] = rawget(g, k)
    rawset(g, k, v == false and NOOP or v)
  end
  local ok, res = pcall(fn)
  for k in pairs(overrides) do
    rawset(g, k, saved[k])
  end
  return ok, res
end

local function deepCopyIsolated(val, seen)
  if type(val) ~= "table" then return val end
  if seen[val] then return seen[val] end
  local copy = {}
  seen[val] = copy
  for k, v in pairs(val) do
    copy[deepCopyIsolated(k, seen)] = deepCopyIsolated(v, seen)
  end
  return copy
end

-- D136 A1 (F-2 / F-R3-2): Concrete cycle-safe deep copy for sandboxed retail
-- StartRoom (zero empty-proxy metatable traps under Lua 5.2 next()/IsEmpty()/
-- pairs()/ipairs()/#/table.insert/false!). Shares ONLY explicit `sharedKeys`
-- (live Hero & CurrentRoom); every other field & nested table is a real Lua
-- table isolated from the caller's live CurrentRun / GameState.
local function cloneIsolated(base, sharedKeys, defaults)
  if type(base) ~= "table" then return base end
  local seen = {}
  local out = {}
  seen[base] = out
  for k, v in pairs(base) do
    if sharedKeys and sharedKeys[k] then
      out[k] = v
      if type(v) == "table" then seen[v] = v end
    else
      out[k] = deepCopyIsolated(v, seen)
    end
  end
  if type(defaults) == "table" then
    for k, v in pairs(defaults) do
      if out[k] == nil then
        out[k] = type(v) == "table" and deepCopyIsolated(v, {}) or v
      end
    end
  end
  return out
end

local function retailStartRoomFn(state, g)
  local chain = state and state.hooks and state.hooks.chains and state.hooks.chains.StartRoom
  if type(chain) == "table" and type(chain.original) == "function" then return chain.original end
  local raw = type(g) == "table" and rawget(g, "StartRoom") or nil
  if type(raw) == "function" then return raw end
  return nil
end

-- Phase 1 (Room State Initialization only; zero visual projection calls, D136 A1 & S2).
--
-- D136 A1 (Return to Retail Native Interface):
--   When retail StartRoom (RoomLogic.lua:1067) is available on a non-hub guest
--   load, execute retail StartRoom directly inside a strict D040 sandbox that
--   sinks only forbidden gameplay/spawn/reward/persistence/visual sub-calls
--   (so retail itself runs CreateCameraWalls, AddInputBlock, SetupHeroObject,
--   ValidateMaxHealth/Mana, SwitchActiveUnit, DisableRoomTraps, LoadSpawnPackages,
--   CheckDashOverride, etc.). Only when retail StartRoom is absent (stubbed
--   offline test doubles) or on the hub load path does Gate run the minimal
--   explicit fallback (recorded via Fallback.record when retail StartRoom is
--   missing).
--
-- D136 S2 (State -> Visual Unidirectional Separation):
--   Phase 1 performs ZERO visual calls (no SetupRoomArt, no FadeOut/FadeIn, no
--   camera/HUD presentation). Once state init completes, it publishes
--   `state.pendingVisualRoom` for the independent pure-visual projection pass
--   `Gate.projectRoomVisuals(state, g)` invoked from the draw/render pipeline.
-- hub: the HubRoomData record when the load took the hub path.
function Gate.startRoom(state, g, run, room, hub)
  state.startRoom = state.startRoom + 1
  state.stepErrors = {}
  state.fallbacks = state.fallbacks or Fallback.newBucket()
  local name = hub and (hub.Name or state.following or (room and room.Name)) or (room and room.Name)
  local seq = event(state, ("GuestStartRoom room=%s%s"):format(tostring(name), hub and " hub" or ""))
  if not state.firstStartRoomSeq then state.firstStartRoomSeq = seq end
  room = room or {}
  local roomData = hub or (g.RoomData and g.RoomData[room.Name]) or room

  -- ---- Phase 1: Room State Initialization (zero visual calls) ----
  if not hub then
    -- D096: guests skip retail StartOver (DeathLoopLogic.lua:570-571), so
    -- clear any leftover hub room, stale CombatUIHide flags, and dead-hero flag.
    g.CurrentHubRoom = nil
    g.PreviousDeathAreaRoom = nil
    if type(g.MapState) == "table" and type(g.MapState.CombatUIHide) == "table" then
      for k in pairs(g.MapState.CombatUIHide) do g.MapState.CombatUIHide[k] = nil end
    end
    if type(run) == "table" and run.SpellCharge == nil then run.SpellCharge = 0 end
    local preHero = SeatContext.taskHero(g)
    if type(preHero) == "table" then
      if preHero.IsDead then preHero.IsDead = false end
      if type(state.followTraits) == "table" then
        clearTraitUiAnchors(state.followTraits)
        preHero.Traits = state.followTraits
        state.followTraits = nil
        if type(g.UpdateHeroTraitDictionary) == "function" then
          pcall(g.UpdateHeroTraitDictionary)
        end
      end
    end
  end

  local retailFn = (not hub) and retailStartRoomFn(state, g) or nil
  if retailFn then
    state.lastStartPath = "retail_start_room"
    -- D136 A1 (F-2 / F-R3-2): Structurally isolate ALL direct writes retail
    -- StartRoom makes to CurrentRun, CurrentRoom (including Encounters[*]), and
    -- GameState via concrete cycle-safe deep copies; share ONLY live Hero.
    local roomShadow = cloneIsolated(room, nil, { Encounter = {} })
    local runShadow = type(run) == "table" and cloneIsolated(run, { Hero = true, CurrentRoom = true }, {
      RoomsEntered = {},
      BiomesReached = {},
      BiomeVisitOrder = {},
    }) or run
    if type(runShadow) == "table" then
      runShadow.CurrentRoom = roomShadow
    end
    local gsShadow = type(g.GameState) == "table" and cloneIsolated(g.GameState, nil, {
      RoomsEntered = {},
      BiomeVisits = {},
    }) or nil
    local prevForceNextRoom = rawget(g, "ForceNextRoom")
    local prevForceNextEncounter = rawget(g, "ForceNextEncounter")
    local prevEncounterData = g.EncounterData
    local sandboxEncData = {}
    local encByName = {}
    if type(roomShadow) == "table" then
      if type(roomShadow.Encounter) == "table" and type(roomShadow.Encounter.Name) == "string" then
        encByName[roomShadow.Encounter.Name] = roomShadow.Encounter
      end
      if type(roomShadow.ChallengeEncounter) == "table" and type(roomShadow.ChallengeEncounter.Name) == "string" then
        encByName[roomShadow.ChallengeEncounter.Name] = roomShadow.ChallengeEncounter
      end
      if type(roomShadow.Encounters) == "table" then
        for _, enc in ipairs(roomShadow.Encounters) do
          if type(enc) == "table" and type(enc.Name) == "string" and encByName[enc.Name] == nil then
            encByName[enc.Name] = enc
          end
        end
      end
    end
    setmetatable(sandboxEncData, {
      __index = function(_, key)
        if type(prevEncounterData) == "table" and prevEncounterData[key] ~= nil then
          return prevEncounterData[key]
        end
        return encByName[key]
      end,
    })
    g.EncounterData = sandboxEncData
    local prevRoomData = g.RoomData
    if g.RoomData == nil then g.RoomData = {} end
    local prevRoomEventData = g.RoomEventData
    if g.RoomEventData == nil then g.RoomEventData = {} end
    local prevGameData = g.GameData
    if g.GameData == nil then g.GameData = { LogExpireOnBiomeStartKeepsakes = {} } end
    local origSetupHero = g.SetupHeroObject
    local origSwitchUnit = g.SwitchActiveUnit
    local origDisableTraps = g.DisableRoomTraps
    -- D136 A1 (F-1): Preserve true retail helpers for nested SetupHeroObject
    -- (RoomLogic.lua:1647-1750) so HeroHasTrait("GodModeTrait"),
    -- ApplyTraitSetupFunctions(hero), RunEventsGeneric(HeroData.SetupEvents, hero)
    -- (still protected by Gate's D040 route.RunEventsGeneric), and thread run
    -- intact while remaining blocked everywhere else in outer StartRoom.
    local origHeroHasTrait = g.HeroHasTrait
    local origApplyTraitSetup = g.ApplyTraitSetupFunctions
    local origRunEventsGeneric = g.RunEventsGeneric
    local origThread = g.thread
    local overrides
    overrides = {
      CurrentRun = runShadow,
      GameState = gsShadow,
      -- Capture critical steps via Gate.call semantics so Gate.CRITICAL stays authoritative.
      SetupHeroObject = function(...)
        if type(origSetupHero) ~= "function" then return nil end
        local sandHeroHasTrait = rawget(g, "HeroHasTrait")
        local sandApplyTrait = rawget(g, "ApplyTraitSetupFunctions")
        local sandRunEvents = rawget(g, "RunEventsGeneric")
        local sandThread = rawget(g, "thread")
        rawset(g, "HeroHasTrait", origHeroHasTrait)
        rawset(g, "ApplyTraitSetupFunctions", origApplyTraitSetup)
        rawset(g, "RunEventsGeneric", origRunEventsGeneric)
        rawset(g, "thread", origThread)
        local okH, resH = pcall(origSetupHero, ...)
        rawset(g, "HeroHasTrait", sandHeroHasTrait)
        rawset(g, "ApplyTraitSetupFunctions", sandApplyTrait)
        rawset(g, "RunEventsGeneric", sandRunEvents)
        rawset(g, "thread", sandThread)
        if not okH then
          local msg = tostring(resH):gsub("[%z\1-\31\127]", " "):sub(1, 160)
          state.failures.SetupHeroObject = msg
          if state.stepErrors then state.stepErrors.SetupHeroObject = msg end
          return nil
        end
        local h = SeatContext.taskHero(g)
        if type(h) == "table" and h.Weapons == nil then h.Weapons = {} end
        return resH
      end,
      SwitchActiveUnit = function(...)
        if type(origSwitchUnit) ~= "function" then return nil end
        local okS, resS = pcall(origSwitchUnit, ...)
        if not okS then
          local msg = tostring(resS):gsub("[%z\1-\31\127]", " "):sub(1, 160)
          state.failures.SwitchActiveUnit = msg
          if state.stepErrors then state.stepErrors.SwitchActiveUnit = msg end
          return nil
        end
        return resS
      end,
      -- Ensure DisableRoomTraps always runs on guest view (SessionState.BlockSpawns).
      DisableRoomTraps = function(...)
        if type(origDisableTraps) == "function" then return pcall(origDisableTraps, ...) end
      end,
      -- D040 gameplay / spawn / reward / platform / persistence blocks inside retail StartRoom.
      DebugAssert = false,
      DebugPrint = false,
      SetRichPresence = false,
      AddTimerBlock = false,
      RemoveTimerBlock = false,
      UpdateWeaponHistory = false,
      IncrementTableValue = false,
      CheckAutoObjectiveSets = false,
      CheckInspectPoints = false,
      SetupInspectPoint = false,
      ReduceTraitUses = false,
      SetupPreActivatedEnemies = false,
      AssignObstacles = false,
      LoadBountyPackages = false,
      HandleSecretSpawns = false,
      CheckChallengeSwitchItemValidity = false,
      StartRoomPreLoadBinks = false,
      RestoreObjectStates = false,
      GatherRoomPresentationObjects = false,
      GetInactiveIds = function() return {} end,
      ChooseNextRewardStore = false,
      PickRoomEliteAttributes = false,
      RunEventsGeneric = false,
      RunThreadedEvents = false,
      RunEvents = false,
      RunTraitThreads = false,
      StartTriggers = false,
      NotifyWithinDistanceAny = false,
      ApplyTraitSetupFunctions = false,
      GetNumShrineUpgrades = function() return 0 end,
      HeroHasTrait = function() return false end,
      StartRoomPresentation = false,
      StartEncounter = false,
      SpawnRoomReward = false,
      UnlockRoomExits = false,
      CheckRoomExitsReady = false,
      DoUnlockRoomExits = false,
      EndEncounterEffects = false,
      HandleNextRoomLoad = false,
      RequestSave = false,
      SaveCheckpoint = false,
      InvalidateCheckpoint = false,
      thread = false,
      wait = false,
      waitUnmodified = false,
      waitUntil = false,
      -- D136 S2: sink ALL visual calls inside StartRoom; Phase 2 projects visuals separately.
      FadeOut = false,
      FadeIn = false,
      SetupRoomArt = false,
      ShowCombatUI = false,
      SetCameraClamp = false,
      LockCamera = false,
      AdjustZoom = false,
      -- D136 S2 / D137 M-02: sink visual SetConfigOption calls inside StartRoom,
      -- while ALWAYS permitting FlipMapThings so mirrored rooms flip collision geometry (Bug 2 fix).
      SetConfigOption = function(args, ...)
        if type(args) == "table" and args.Name == "FlipMapThings" then
          local origSetCfg = original(state, g, "SetConfigOption")
          if type(origSetCfg) == "function" then
            return origSetCfg(args, ...)
          end
        end
        return nil
      end,
    }
    local prevBlockSpawns = type(g.SessionState) == "table" and g.SessionState.BlockSpawns or nil
    if type(g.SessionState) == "table" then g.SessionState.BlockSpawns = true end
    local okRun, runErr = withSandbox(g, overrides, function()
      retailFn(runShadow, roomShadow)
    end)
    if type(run) == "table" and type(runShadow) == "table" and runShadow.Hero ~= nil then
      run.Hero = runShadow.Hero
    end
    if type(g.SessionState) == "table" and prevBlockSpawns == nil then
      g.SessionState.BlockSpawns = nil
    end
    rawset(g, "ForceNextRoom", prevForceNextRoom)
    rawset(g, "ForceNextEncounter", prevForceNextEncounter)
    g.EncounterData = prevEncounterData
    g.RoomData = prevRoomData
    g.RoomEventData = prevRoomEventData
    g.GameData = prevGameData
    if okRun and type(roomShadow) == "table" and type(room.EncounterSpecificDataOverwrites) == "table" then
      local mainEncName = type(room.Encounter) == "table" and room.Encounter.Name or nil
      local ov = mainEncName and room.EncounterSpecificDataOverwrites[mainEncName] or nil
      if type(ov) == "table" then
        for k in pairs(ov) do
          if k ~= "Encounter" and k ~= "Encounters" and k ~= "ChallengeEncounter" and k ~= "Flipped" then
            room[k] = deepCopyIsolated(roomShadow[k], {})
          end
        end
      end
    end
    if not okRun then
      local msg = tostring(runErr):gsub("[%z\1-\31\127]", " "):sub(1, 160)
      state.failures.StartRoom = msg
      Fallback.record(state.fallbacks, "guest_start_room_retail_error",
        ("room=%s err=%s"):format(tostring(name), msg), state.report)
    end
  else
    if hub then
      state.lastStartPath = "hub_transition"
      -- D122 closed-source necessity (docs/architecture-target.md §2, PatchLogic.lua:738):
      -- Crossroads hub loads bypass retail StartRoom (DeathAreaRoomTransition /
      -- HubRoomData.OnLoadEvents) where retail StartDeathLoop crashes on minimal
      -- guest hub rooms; record this bounded hub subset explicitly.
      Fallback.record(state.fallbacks, "guest_start_room_hub_subset",
        "hub=" .. tostring(name), state.report)
    else
      state.lastStartPath = "fallback_minimal"
      Fallback.record(state.fallbacks, "guest_start_room_retail_missing",
        "room=" .. tostring(name), state.report)
    end
    if room.CameraWalls and not hub then call(state, g, "CreateCameraWalls", {}) end
    call(state, g, "AddInputBlock", { Name = "StartRoom" })
    local history = type(run) == "table" and run.RoomHistory or nil
    local first = type(history) ~= "table" or next(history) == nil
    if hub then
      -- SetupHeroObject reads CurrentHubRoom (RoomLogic.lua:1657); a saved
      -- global, so only for the duration of the call.
      local previous = g.CurrentHubRoom
      g.CurrentHubRoom = hub
      call(state, g, "SetupHeroObject", hub)
      g.CurrentHubRoom = previous
      if type(hub.LoadPackages) == "table" then call(state, g, "LoadPackages", { Names = hub.LoadPackages }) end
    else
      call(state, g, "SetupHeroObject", room, first)
      if first then
        call(state, g, "ValidateMaxHealth")
        call(state, g, "ValidateMaxMana")
      end
    end
    local preUnitHero = SeatContext.taskHero(g)
    if preUnitHero then call(state, g, "SwitchActiveUnit", { Id = preUnitHero.ObjectId }) end
    call(state, g, "DisableRoomTraps")
    if not hub then
      for _, encounter in ipairs(room.Encounters or { room.Encounter }) do
        call(state, g, "LoadSpawnPackages", encounter)
      end
    end
    if not hub then call(state, g, "CheckDashOverride", room) end
  end

  local hero = SeatContext.taskHero(g)
  heroGuard(state, g, true)
  if type(g.SessionMapState) == "table" then
    g.SessionMapState.DeferredUnitInitialization = nil
    if not hub then
      g.SessionMapState.BlockSpellCharge = true
      g.SessionMapState.HUDTraitsShown = g.SessionMapState.HUDTraitsShown or {}
      if not roomData.BlockCombat then g.SessionMapState.WeaponsDisabled = nil end
    end
  end
  if hero then
    placeHeroAtEntrance(state, g, hero, hub and {} or room, hub)
  end
  -- Engine input blocks survive LoadMap (reset.lua:145); clear any stale
  -- block from a previous room/hub/presentation before handing control to Own.
  call(state, g, "RemoveInputBlock", { All = true })
  call(state, g, "RemoveInputBlock", { Name = "StartRoom" })
  call(state, g, "UpdateWeaponMana")
  call(state, g, "RefillMana")
  call(state, g, "ToggleCombatControl", g.CombatControlsDefaults, true, roomData.Name or name)
  -- Nothing local stays registered (set up before the gate, or by a stock
  -- helper above).
  local map = g.MapState
  local heroId = hero and hero.ObjectId or nil
  for _, registry in ipairs({ "ActiveObstacles", "RoomRequiredObjects" }) do
    for id in pairs(type(map) == "table" and type(map[registry]) == "table" and map[registry] or {}) do
      if id ~= heroId then
        Gate.disarm(g, id)
        state.purged = (state.purged or 0) + 1
      end
    end
  end
  heroGuard(state, g) -- again: stock helpers above may reset hero flags
  state.roomName = name
  -- client/connection.lua sends roomReady (D036) only for a room record that
  -- got here with every Gate.CRITICAL step done, and only for the authority
  -- room instance the record was loaded for (Gate.started).
  local errors = {}
  for _, step in ipairs(Gate.CRITICAL) do
    if state.stepErrors[step] then errors[#errors + 1] = step .. ":" .. state.stepErrors[step] end
  end
  state.stepErrors = nil
  if #errors > 0 then
    room.H2TGuestStarted = false
    state.startFailed = (state.startFailed or 0) + 1
    state.startError = table.concat(errors, " | ")
    state.pendingVisualRoom = nil
    event(state, "GuestStartRoom failed " .. state.startError)
  else
    room.H2TGuestStarted = true
    state.startError = nil
    -- Publish room state snapshot for the independent pure-visual projection pass
    -- Gate.projectRoomVisuals(state, g) (D136 S2: zero visual calls inside startRoom).
    state.pendingVisualRoom = {
      seq = state.startRoom,
      run = run,
      room = hub and {} or room,
      roomData = roomData,
      heroId = heroId,
      hub = hub,
    }
    event(state, "GuestStartRoom done")
  end
end

local function count(state, name)
  state.rejected[name] = (state.rejected[name] or 0) + 1
  if not state.firstReject or not state.firstReject[name] then
    state.firstReject = state.firstReject or {}
    state.firstReject[name] = event(state, "rejected " .. name)
  end
end

-- The retail function under the gate's hook.
local function original(state, g, name)
  return Hooks.original(state.hooks, g, name)
end
Gate.original = original

-- Puppet mode ("view", default deny) or the Crossroads local mode ("local",
-- Gate.localKept). Entering local mode gives the session back the spawn and
-- hero-death flags the guest guard set (the retail Crossroads runs its own
-- NPCs and spawns); the next puppet room sets them again (heroGuard).
function Gate.setMode(state, g, mode)
  Gate.migrate(state)
  if state.mode == mode then return end
  state.mode = mode
  state.modes[mode] = (state.modes[mode] or 0) + 1
  event(state, "mode " .. mode)
  local saved = state.sessionSaved
  if mode == "local" and saved and saved.table == g.SessionState then
    for _, flag in ipairs(SESSION_FLAGS) do g.SessionState[flag] = saved[flag] end
  end
end


local function hubRecord(g, source)
  if type(source) ~= "table" or type(g.HubRoomData) ~= "table" then return nil end
  for key, data in pairs(g.HubRoomData) do
    if data == source then return key end
  end
end

-- Presentation part of SetupObstacle (RunLogic.lua:2289-2336): the object
-- looks as in the stock game, but is not bound to Lua, not registered and
-- not usable.
local function obstacleLook(state, g, obstacle)
  if type(obstacle) ~= "table" or type(obstacle.ObjectId) ~= "number" then return end
  local id = obstacle.ObjectId
  if obstacle.SetupGameStateRequirements ~= nil and type(g.IsGameStateEligible) == "function" then
    local ok, eligible = pcall(g.IsGameStateEligible, obstacle, obstacle.SetupGameStateRequirements)
    if ok and not eligible then
      if obstacle.DestroyIfNotSetup then call(state, g, "Destroy", { Id = id }) end
      return
    end
  end
  if obstacle.Activate then call(state, g, "Activate", { Id = id, TriggerOnSpawn = false }) end
  if obstacle.ActivateIds ~= nil then call(state, g, "Activate", { Ids = obstacle.ActivateIds }) end
  if obstacle.GrannyTexture ~= nil then
    call(state, g, "SetThingProperty", { Property = "GrannyTexture", Value = obstacle.GrannyTexture, DestinationId = id })
  end
  if obstacle.Animation ~= nil then call(state, g, "SetAnimation", { DestinationId = id, Name = obstacle.Animation }) end
  Gate.disarm(g, id)
end

local route = {}

function route.StartRoom(state, g, run, room)
  return Gate.startRoom(state, g, run, room)
end

function route.StartNewGame(state, g, mapName, ...)
  if type(mapName) == "string" and type(g.HubRoomData) == "table" and g.HubRoomData[mapName] ~= nil
    and (type(g.RoomData) ~= "table" or g.RoomData[mapName] == nil) then
    local results = table.pack(original(state, g, "StartNewGame")(nil))
    if type(g.CurrentRun) == "table" and type(g.CurrentRun.Hero) == "table" then
      g.CurrentRun.Hero.IsDead = true
    end
    return table.unpack(results, 1, results.n)
  end
  return original(state, g, "StartNewGame")(mapName, ...)
end

function route.RestoreUnlockRoomExits(state, g, run, room)
  count(state, "RestoreUnlockRoomExits")
  return Gate.startRoom(state, g, run, room)
end

function route.DeathAreaRoomTransition(state, g, source)
  count(state, "DeathAreaRoomTransition")
  local hub = setmetatable({ Name = hubRecord(g, source) }, { __index = type(source) == "table" and source or {} })
  return Gate.startRoom(state, g, g.CurrentRun, nil, hub)
end

function route.RunEventsGeneric(state, g, events, source, ...)
  -- EventLogic.lua:23-25: no events, nothing runs (the D039 door table's OnUsed).
  if events == nil then return end
  local run = g.CurrentRun
  if type(g.HeroData) == "table" and events ~= nil and events == g.HeroData.SetupEvents
    and source ~= nil and source == SeatContext.taskHero(g) then
    return original(state, g, "RunEventsGeneric")(events, source, ...)
  end
  local hub = hubRecord(g, source)
  if hub and events ~= nil and events == source.OnLoadEvents then
    -- The hub load path (RoomLogic.lua:250-251): StartDeathLoop and the other
    -- hub entries are refused as a whole; the guest sets the hub up instead.
    local names = {}
    for _, item in ipairs(events) do names[#names + 1] = tostring(item.FunctionName) end
    count(state, "HubOnLoadEvents")
    event(state, ("refused hub OnLoadEvents %s: %s"):format(hub, table.concat(names, ",")))
    local hubData = setmetatable({ Name = hub }, { __index = source })
    return Gate.startRoom(state, g, run, nil, hubData)
  end
  count(state, "RunEventsGeneric")
end

function route.SetupObstacle(state, g, obstacle)
  count(state, "SetupObstacle")
  obstacleLook(state, g, obstacle)
end

-- The departure doors (D068 sync point, hub H6). In local mode the guest's
-- own Crossroads reaches them; the stock function (StartOver, a new night)
-- runs on the authority only, so the use becomes a departure request through
-- state.hubDepart (Client:sendLocal). Elsewhere they stay refused.
Gate.DEPART_REACH = 200
function Gate.departFromDoor(state, g, usee, kind)
  state.depart = state.depart or { uses = 0, sent = 0, failed = 0 }
  local counts = state.depart
  counts.uses = counts.uses + 1
  local send, id = state.hubDepart, type(usee) == "table" and usee.ObjectId or nil
  local map = type(g.CurrentHubRoom) == "table" and g.CurrentHubRoom.Name or nil
  local p = id and type(g.GetLocation) == "function" and g.GetLocation({ Id = id }) or nil
  local x, y = p and (p.X or p.x), p and (p.Y or p.y)
  if type(x) == "number" and type(usee.InteractOffsetX) == "number" then x = x + usee.InteractOffsetX end
  if type(y) == "number" and type(usee.InteractOffsetY) == "number" then y = y + usee.InteractOffsetY end
  if state.mode ~= "local" or type(send) ~= "function" or not id or not map or type(x) ~= "number" or type(y) ~= "number" then
    counts.failed, counts.last = counts.failed + 1, state.mode ~= "local" and "not local" or (type(send) ~= "function" and "no client" or "no door")
    return nil, counts.last
  end
  local reach = type(usee.InteractDistance) == "number" and usee.InteractDistance or Gate.DEPART_REACH
  local ok, why = send(kind, id, map, x, y, reach)
  if ok then counts.sent, counts.last = counts.sent + 1, ("%s door=%d map=%s"):format(kind, id, map)
  else counts.failed, counts.last = counts.failed + 1, tostring(why) end
  return ok, why
end

function route.UseEscapeDoor(state, g, usee)
  count(state, "UseEscapeDoor")
  return Gate.departFromDoor(state, g, usee, "escape")
end

function route.UseDreamRunDoor(state, g, usee)
  count(state, "UseDreamRunDoor")
  return Gate.departFromDoor(state, g, usee, "dream")
end

-- A garden plot use (GardenLogic.lua:15). In local mode: a plot ready for
-- harvest becomes a harvest claim (retail's press debounce CheckCooldown
-- first, as retail does); planting stays refused until its claim exists
-- (counted); any other plot state does nothing in retail either. Puppet mode:
-- refused (D040).
function route.UseGardenPlot(state, g, plot, args, user)
  count(state, "UseGardenPlot")
  state.claimsFromUse = state.claimsFromUse or { harvest = 0, refused = 0 }
  local c = state.claimsFromUse
  if state.mode ~= "local" or type(plot) ~= "table" then c.refused = c.refused + 1; return nil end
  -- An empty plot: retail opens the inventory screen (local UI); the seed
  -- chosen there becomes a plant claim (route.GardenPlantSeed).
  if plot.SeedName == nil then return original(state, g, "UseGardenPlot")(plot, args, user) end
  if not plot.ReadyForHarvest then return nil end
  if type(g.CheckCooldown) == "function" and not g.CheckCooldown("UsedGardenPlot", 0.75) then return nil end
  local send = state.hubClaim
  if type(send) ~= "function" or type(plot.ObjectId) ~= "number" then c.refused, c.last = c.refused + 1, "no client"; return nil end
  local ok, why = send("harvest", plot.ObjectId)
  if ok then c.harvest, c.last = c.harvest + 1, "harvest plot=" .. plot.ObjectId else c.refused, c.last = c.refused + 1, tostring(why) end
  return nil
end

-- The seed chosen on the local inventory screen (GardenLogic.lua:74
-- GardenPlantSeed: plot writes, seed spent). In local mode it becomes a plant
-- claim; the local screen closes as retail would (local UI); the plot and the
-- wallet come with the answer's commit. Puppet mode: refused (D040).
function route.GardenPlantSeed(state, g, screen, button, args)
  count(state, "GardenPlantSeed")
  state.claimsFromUse = state.claimsFromUse or { harvest = 0, refused = 0 }
  local c = state.claimsFromUse
  local plot = type(screen) == "table" and type(screen.Args) == "table" and screen.Args.PlantTarget or nil
  local seed = type(button) == "table" and type(button.ResourceData) == "table" and button.ResourceData.Name or nil
  if state.mode ~= "local" or type(plot) ~= "table" or type(seed) ~= "string" then c.refused = c.refused + 1; return nil end
  local send = state.hubClaim
  if type(send) ~= "function" or type(plot.ObjectId) ~= "number" then c.refused, c.last = c.refused + 1, "no client"; return nil end
  local ok, why = send("plant", plot.ObjectId, seed, type(args) == "table" and args.MultiPlant == true or nil)
  if ok then c.plant, c.last = (c.plant or 0) + 1, "plant plot=" .. plot.ObjectId .. " seed=" .. seed
  else c.refused, c.last = c.refused + 1, tostring(why) end
  if type(g.CloseInventoryScreen) == "function" then pcall(g.CloseInventoryScreen, screen, button) end
  return nil
end

-- The vow altar (ShrineLogic.lua:1 UseShrineObject; §1.3 (b), D068 rule 2):
-- one writer at a time. In local mode the use asks for the lease; once it is
-- granted retail's own UseShrineObject opens the screen here, and the
-- screen's rank actions are recorded (Gate.LOCAL_OBSERVE) until it closes;
-- the close sends them, the authority runs their data steps. Denied (another
-- seat holds it): nothing opens. Puppet mode: refused (D040).
function route.UseShrineObject(state, g, usee, args)
  count(state, "UseShrineObject")
  state.shrine = state.shrine or { asked = 0, granted = 0, denied = 0, closed = 0, refused = 0 }
  local c = state.shrine
  if state.mode ~= "local" or type(usee) ~= "table" or type(usee.ObjectId) ~= "number" then c.refused = c.refused + 1; return nil end
  if c.open or c.asking then return nil end
  local send = state.hubClaim
  if type(send) ~= "function" then c.refused, c.last = c.refused + 1, "no client"; return nil end
  local use = original(state, g, "UseShrineObject")
  local ok, why = send("shrine", usee.ObjectId, nil, nil, nil, function(msg)
    c.asking = nil
    if not msg.ok then c.denied, c.last = c.denied + 1, "denied:" .. tostring(msg.why); return end
    c.granted, c.open, c.acts, c.target, c.last = c.granted + 1, true, {}, usee.ObjectId, "granted"
    g.thread(use, usee, args)
  end)
  if ok then c.asked, c.asking, c.last = c.asked + 1, true, "asked" else c.refused, c.last = c.refused + 1, tostring(why) end
  return nil
end

-- The world clock (hack/world_clock.lua): time passes once for the team, on
-- the authority. A local hub event that passes time (its line function calls
-- retail's clock functions) asks for the ticks; the plots, the cauldron and
-- the mailboxes come back with the answer's commit. Never a local write.
-- Puppet mode: refused (the authority runs the night).
local function clock(name)
  return function(state, g, args)
    count(state, name)
    state.clock = state.clock or { asked = 0, refused = 0 }
    local c = state.clock
    local ticks = type(args) == "table" and tonumber(args.Ticks) or 1
    if state.mode ~= "local" then c.refused = c.refused + 1; return nil end
    local send = state.hubClaim
    if type(send) ~= "function" or not ticks or ticks < 1 then c.refused, c.last = c.refused + 1, "no client or ticks"; return nil end
    local ok, why = send("time", math.floor(ticks), name)
    if ok then c.asked, c.last = c.asked + 1, name .. ":" .. math.floor(ticks) else c.refused, c.last = c.refused + 1, tostring(why) end
    return nil
  end
end
route.GardenTimeTick = clock("GardenTimeTick")
route.CookTimeTick = clock("CookTimeTick")
route.MailboxTimeTick = clock("MailboxTimeTick")

-- Observed in local mode before retail runs (they pass on): the lease's actions.
Gate.LOCAL_OBSERVE = {}
local function shrineAct(op)
  return function(state, g, screen)
    local c = state.shrine
    if not (c and c.open) then return end
    if op == "reset" then c.acts[#c.acts + 1] = { op = "reset" }; return end
    local item = type(screen) == "table" and screen.SelectedItem
    local name = type(item) == "table" and type(item.Data) == "table" and item.Data.Name or nil
    if type(name) == "string" and #c.acts < 64 then c.acts[#c.acts + 1] = { op = op, name = name } end
  end
end
Gate.LOCAL_OBSERVE.ShrineScreenRankUp = shrineAct("up")
Gate.LOCAL_OBSERVE.ShrineScreenRankDown = shrineAct("down")
Gate.LOCAL_OBSERVE.ShrineLogicResetAll = shrineAct("reset")
function Gate.LOCAL_OBSERVE.CloseShrineUpgradeScreen(state, g)
  local c = state.shrine
  if not (c and c.open) then return end
  c.open = nil
  local send = state.hubClaim
  local acts = c.acts or {}
  c.acts = nil
  local ok, why = type(send) == "function" and send("shrineClose", c.target, nil, nil, acts, function(msg)
    c.last = (msg.ok and "closed:" or "close denied:") .. tostring(msg.why or #acts)
  end)
  if ok then c.closed, c.last = c.closed + 1, "closing:" .. #acts else c.last = "close not sent: " .. tostring(why) end
end

-- The Fated List on the local screen (M0 G11; the authority's Game:QuestLog,
-- hack/quest_log.lua). Selecting an entry (retail QuestScreenShowDescription,
-- QuestPresentation.lua:43-113) shows it as retail does and, the first time,
-- asks the authority to record the view (QuestsViewed is world; the local
-- write is replaced by the answer's commit). Cashing out (retail
-- CashOutQuest, QuestLogLogic.lua:211) is the authority's: the status once
-- and a reward for every seat (D060-2); here only the button's own retail
-- reaction (no second press, the flash stops), the reward and the status
-- arrive with the answer's commit. Puppet mode: refused (D040).
local function questClaim(state, op, name)
  state.questClaims = state.questClaims or { view = 0, cashout = 0, refused = 0 }
  local c = state.questClaims
  local send = state.hubClaim
  if type(send) ~= "function" or type(name) ~= "string" then c.refused, c.last = c.refused + 1, "no client"; return nil end
  local ok, why = send("quest", name, op)
  if ok then c[op], c.last = c[op] + 1, op .. " " .. name else c.refused, c.last = c.refused + 1, tostring(why) end
  return ok
end

function route.QuestScreenShowDescription(state, g, button, ...)
  count(state, "QuestScreenShowDescription")
  if state.mode ~= "local" then return nil end
  local data = type(button) == "table" and button.Data or nil
  local first = type(data) == "table" and type(g.GameState) == "table" and not (g.GameState.QuestsViewed or {})[data.Name]
  local results = table.pack(original(state, g, "QuestScreenShowDescription")(button, ...))
  if first then questClaim(state, "view", data.Name) end
  return table.unpack(results, 1, results.n)
end

function route.CashOutQuest(state, g, screen, button)
  count(state, "CashOutQuest")
  if state.mode ~= "local" then return nil end
  local data = type(button) == "table" and button.Data or nil
  if type(data) ~= "table" then return nil end
  -- retail's own guard (QuestLogLogic.lua:214-216), on this window's world
  if data.CompleteGameStateRequirements ~= nil and not g.IsGameStateEligible(data, data.CompleteGameStateRequirements) then return nil end
  if (g.GameState.QuestStatus or {})[data.Name] == "CashedOut" then return nil end
  if questClaim(state, "cashout", data.Name) then
    button.OnPressedFunctionName = nil
    if type(g.StopFlashing) == "function" then pcall(g.StopFlashing, { Id = button.Id }) end
  end
  return nil
end
-- A cauldron purchase on the local screen (retail HandleGhostAdminPurchase,
-- GhostAdminLogic.lua): a world purchase is the team's (perseat D061-6, hub
-- H7): in local mode it becomes a purchase start; every online seat
-- confirms and pays its own price on the authority. Puppet mode: refused.
function route.HandleGhostAdminPurchase(state, g, screen, button)
  count(state, "HandleGhostAdminPurchase")
  state.buys = state.buys or { sent = 0, refused = 0 }
  local c = state.buys
  local item = type(button) == "table" and type(button.Data) == "table" and button.Data.Name or nil
  if state.mode ~= "local" or type(item) ~= "string" then c.refused = c.refused + 1; return nil end
  local send = state.hubBuy
  if type(send) ~= "function" then c.refused, c.last = c.refused + 1, "no client"; return nil end
  local ok, why = send("start", item)
  if ok then c.sent, c.last = c.sent + 1, "start " .. item else c.refused, c.last = c.refused + 1, tostring(why) end
  return nil
end

-- Collecting a finished cauldron recipe (GhostAdminLogic.lua:677
-- UseCauldronCookComplete): world write (GameState.CookStatus cleared, product
-- granted once for world resources or to every payer for personal resources).
-- In local mode it becomes a cook claim; puppet mode stays refused (D040).
function route.UseCauldronCookComplete(state, g, source, args)
  count(state, "UseCauldronCookComplete")
  state.claimsFromUse = state.claimsFromUse or { harvest = 0, refused = 0 }
  local c = state.claimsFromUse
  local id = type(source) == "table" and source.ObjectId or nil
  if state.mode ~= "local" or type(id) ~= "number" then c.refused = c.refused + 1; return nil end
  local status = type(g.GameState) == "table" and type(g.GameState.CookStatus) == "table" and g.GameState.CookStatus[id]
  if type(status) ~= "table" or (status.TimeRemaining or 0) > 0 then return nil end
  local send = state.hubClaim
  if type(send) ~= "function" then c.refused, c.last = c.refused + 1, "no client"; return nil end
  local ok, why = send("cook", id)
  if ok then c.cook, c.last = (c.cook or 0) + 1, "cook id=" .. id
  else c.refused, c.last = c.refused + 1, tostring(why) end
  return nil
end

-- SetConfigOption: only Gate.CONFIG_RUNTIME names reach the engine.
function Gate.runtimeOption(name, g)
  if type(name) ~= "string" then return false end
  if Gate.CONFIG_RUNTIME[name] == true or name:sub(1, #Gate.CONFIG_RUNTIME_PREFIX) == Gate.CONFIG_RUNTIME_PREFIX then
    return true
  end
  for _, default in ipairs(type(g) == "table" and Gate.runtimeDefaults(g) or {}) do
    if default == name then return true end
  end
  return false
end

-- D137 §6.2/§9.4 V-07: peripheral preference keys (UseMouse / SprintAutoHold)
-- belong exclusively to Layer-1 Φ and are never forced via SetConfigOption.
function Gate.runtimeValue(name, value)
  return false
end

function route.SetConfigOption(state, g, args, ...)
  local name = type(args) == "table" and args.Name or nil
  if Gate.runtimeOption(name, g) or Gate.runtimeValue(name, type(args) == "table" and args.Value) then
    state.config[name] = (state.config[name] or 0) + 1
    return original(state, g, "SetConfigOption")(args, ...)
  end
  count(state, "SetConfigOption")
  local key = tostring(name):gsub("[%s=,]", "_"):sub(1, 40)
  state.configRefused[key] = (state.configRefused[key] or 0) + 1
end

local function gameplayObject(g, args)
  if type(args) ~= "table" then return false end
  if args.AttachedTable ~= nil then return true end
  for _, data in ipairs({ "ConsumableData", "LootData" }) do
    if type(g[data]) == "table" and type(args.Name) == "string" and type(g[data][args.Name]) == "table" then return true end
  end
  return false
end

-- Destroys the hidden obstacle id (if it still exists) and forgets it.
local function destroyLocal(state, g, id)
  if type(g.IdExists) ~= "function" or g.IdExists({ Id = id }) then pcall(g.Destroy, { Id = id }) end
  state.localSpawned[id] = nil
  if state.pendingDestroy then state.pendingDestroy[id] = nil end
  state.spawns.destroyed = state.spawns.destroyed + 1
end

-- Hides a local gameplay Thing at once; an obstacle is destroyed on the next
-- guest frame (Gate.frame: the stock caller still uses the id in the code that
-- spawned it, which has yielded or ended by then). A unit (a stock summon)
-- stays hidden: its Lua threads may still address it. D079: the destroy waits
-- for that frame, not for a duration (it was a wait(0.02) thread).
-- Convention (lead, flaky): a stock caller that waits in the same task and
-- uses the id after that wait is not safe here (the obstacle may be gone by
-- then, as it could after the old 0.02 s). No such stock path is known; one
-- found later needs its own signal (the task's end), not a longer wait.
local function hideLocal(state, g, id, name, unit)
  if type(id) ~= "number" or id <= 0 then return end
  state.localSpawned[id] = { name = tostring(name), unit = unit }
  pcall(g.SetAlpha, { Id = id, Fraction = 0, Duration = 0 })
  pcall(g.UseableOff, { Id = id })
  pcall(g.SetThingProperty, { DestinationId = id, Property = "StopsUnits", Value = false })
  pcall(g.SetThingProperty, { DestinationId = id, Property = "StopsProjectiles", Value = false })
  state.spawns.hidden = state.spawns.hidden + 1
  if unit or type(g.Destroy) ~= "function" then return end
  -- No stock scheduler (a plain call, offline harnesses): nothing can still be using the id.
  if type(g.thread) ~= "function" then return destroyLocal(state, g, id) end
  state.pendingDestroy = state.pendingDestroy or {}
  state.pendingDestroy[id] = state.frame or 0
end

-- Per guest frame (client/guest.lua, before the view update): the frame count
-- moves on and every obstacle hidden in an earlier frame is destroyed.
function Gate.frame(state, g)
  state.frame = (state.frame or 0) + 1
  local due = {}
  for id, frame in pairs(state.pendingDestroy or {}) do
    if frame < state.frame then due[#due + 1] = id end
  end
  table.sort(due)
  for _, id in ipairs(due) do destroyLocal(state, g, id) end
  return #due
end

-- Gate.SPAWN_WATCH: a view spawn (H2TView) and a presentation spawn pass;
-- a local gameplay spawn is counted and hidden.
local function watchSpawn(state, g, name, args, ...)
  local retail = original(state, g, name)
  if type(args) == "table" and args.H2TView then
    args.H2TView = nil
    state.spawns.view = state.spawns.view + 1
    local id = retail(args, ...)
    if type(id) == "number" and id > 0 then
      state.viewObstacleIds = state.viewObstacleIds or {}
      state.viewObstacleIds[id] = true
    end
    return id
  end
  local unit = name == "SpawnUnit"
  if not unit and not gameplayObject(g, args) then
    state.spawns.passed = state.spawns.passed + 1
    return retail(args, ...)
  end
  local id = retail(args, ...)
  count(state, name)
  hideLocal(state, g, id, type(args) == "table" and args.Name, unit)
  return id
end

function route.SpawnObstacle(state, g, ...) return watchSpawn(state, g, "SpawnObstacle", ...) end
function route.SpawnUnit(state, g, ...) return watchSpawn(state, g, "SpawnUnit", ...) end

-- D097: wrap stock OnProjectileCreation / OnProjectileDeath trigger handlers
-- so guest-view native visual projectiles (registered in state.viewProjectiles)
-- never execute retail Lua gameplay callbacks (OnDeathFunctionName, OnDeathEvents,
-- CarriesSpawns, OnProjectileDeathFunction, etc.).
local function guardProjectileTrigger(state, kind, fn)
  return function(triggerArgs, ...)
    if state.installed and state.mode ~= "local" and type(triggerArgs) == "table" then
      local pid = triggerArgs.ProjectileId
      local vp = state.viewProjectiles
      if state.spawningViewProjectile then
        if type(pid) == "number" and pid > 0 and vp then vp[pid] = true end
        state.viewProjTriggersSkipped = (state.viewProjTriggersSkipped or 0) + 1
        return
      end
      if type(pid) == "number" and vp and vp[pid] then
        state.viewProjTriggersSkipped = (state.viewProjTriggersSkipped or 0) + 1
        if kind == "death" then vp[pid] = nil end
        return
      end
      -- D137 W8-A (Astra Major #2): Bind local hero ProjectileId -> predicted fire actionId
      -- when a non-view projectile is created so overlapping/delayed shots stay attributed 1:1.
      if kind == "create" and type(pid) == "number" and pid > 0 then
        if type(state.onLocalProjectileCreate) == "function" then
          pcall(state.onLocalProjectileCreate, triggerArgs)
        elseif type(state._combatBoundPlay) == "table"
          and type(state._combatBoundPlay.onLocalProjectileCreate) == "function" then
          pcall(state._combatBoundPlay.onLocalProjectileCreate, state._combatBoundPlay, triggerArgs)
        end
      end
    end
    return fn(triggerArgs, ...)
  end
end

local function wrapProjectileRegister(state, g, name, kind, spec, ...)
  local retail = original(state, g, name)
  if type(spec) ~= "table" then return retail(spec, ...) end
  local copy = {}
  for k, v in pairs(spec) do
    if type(v) == "function" then
      copy[k] = guardProjectileTrigger(state, kind, v)
    else
      copy[k] = v
    end
  end
  return retail(copy, ...)
end

function route.OnProjectileCreation(state, g, ...)
  return wrapProjectileRegister(state, g, "OnProjectileCreation", "create", ...)
end

function route.OnProjectileDeath(state, g, ...)
  return wrapProjectileRegister(state, g, "OnProjectileDeath", "death", ...)
end

-- D101: isolated peer H2TGuest PlayerUnits on a guest (both Dungeon View and
-- Crossroads HubLocal) must never fire retail engine triggers such as
-- AutoActivate room-switch doors (e.g. Hub_PreRun door 421119 -> Hub_Main) or
-- collision/use handlers. The engine's cached Main.lua dispatch calls global
-- `resume(co, _threads, func, triggerArgs)` dynamically on every trigger;
-- local CurrentRun.Hero always carries UserTable, whereas unattached peer
-- H2TGuest units have UserTable == nil even on the exact C++ spawn frame
-- before Puppet.ensure records their id in nativeHeroIds.
function route.resume(state, g, co, threads, func, triggerArgs, ...)
  if state.installed and func ~= nil and type(triggerArgs) == "table" then
    local nh = state.nativeHeroIds
    local hero = type(g.CurrentRun) == "table" and g.CurrentRun.Hero or nil
    local usee = type(triggerArgs.TriggeredByTable) == "table" and triggerArgs.TriggeredByTable or nil
    if triggerArgs.DidAutoActivate == true or (usee ~= nil and usee.AutoActivate == true) then
      local userNil = triggerArgs.UserTable == nil
      local foreignUser = userNil or (hero ~= nil and triggerArgs.UserTable ~= hero)
      state.lastAutoActivate = ("%s:userNil=%s:foreign=%s"):format(
        tostring(usee and usee.ObjectId or triggerArgs.triggeredById or "none"),
        tostring(userNil), tostring(foreignUser))
      if foreignUser then
        state.nativeHeroTriggersSkipped = (state.nativeHeroTriggersSkipped or 0) + 1
        return
      end
    end
    local vo = state.viewObstacleIds
    local trigTbl = triggerArgs.TriggeredByTable
    local vicTbl = triggerArgs.Victim
    local isViewPuppetTable = (type(trigTbl) == "table" and trigTbl.H2TViewPuppet == true)
      or (type(vicTbl) == "table" and vicTbl.H2TViewPuppet == true)
    if (trigTbl == nil or isViewPuppetTable) and (isViewPuppetTable or (type(vo) == "table" and next(vo) ~= nil)) then
      local vid = (type(vicTbl) == "table" and vicTbl.ObjectId)
        or (type(trigTbl) == "table" and trigTbl.ObjectId)
        or triggerArgs.triggeredById or triggerArgs.TriggeredById or triggerArgs.VictimId or triggerArgs.CollideeId
      if isViewPuppetTable
        or (type(vo) == "table" and (vo[triggerArgs.triggeredById] or vo[triggerArgs.TriggeredById] or vo[triggerArgs.CollideeId] or (vid and vo[vid]))) then
        local attackerId = triggerArgs.AttackerId
        local foreignAttacker = (attackerId ~= nil) and (
          (type(nh) == "table" and nh[attackerId] == true)
          or (type(vo) == "table" and vo[attackerId] == true)
          or (hero ~= nil and hero.ObjectId ~= nil and attackerId ~= hero.ObjectId)
        )
        if not foreignAttacker
          and type(state.onLocalHit) == "function"
          and (triggerArgs.SourceProjectile ~= nil or triggerArgs.SourceWeapon ~= nil
            or triggerArgs.WeaponName ~= nil or triggerArgs.AttackerId ~= nil
            or triggerArgs.ProjectileId ~= nil) then
          pcall(state.onLocalHit, triggerArgs)
        end
        state.viewTriggersSkipped = (state.viewTriggersSkipped or 0) + 1
        return
      end
    end
    if type(nh) == "table" and next(nh) ~= nil then
      if nh[triggerArgs.UserId] or nh[triggerArgs.triggeredById]
        or nh[triggerArgs.AttackerId] or nh[triggerArgs.CollideeId] then
        state.nativeHeroTriggersSkipped = (state.nativeHeroTriggersSkipped or 0) + 1
        return
      end
    end
  end
  return original(state, g, "resume")(co, threads, func, triggerArgs, ...)
end

function route.LoadMap(state, g, args)
  -- Map changes come from Gate.follow only (it calls the stock body itself).
  count(state, "LoadMap")
  local name = type(args) == "table" and tostring(args.Name) or "?"
  state.refusedLoads[#state.refusedLoads + 1] = name
  if #state.refusedLoads > 8 then table.remove(state.refusedLoads, 1) end
end

-- Entries refused with a side step: the unit or object stays inert.
local refuse = {
  SetupUnit = function(state, g, unit)
    if type(unit) == "table" then Gate.disarm(g, unit.ObjectId) end
  end,
  -- D039: the local door use stays refused (no local LeaveRoom); the door id
  -- becomes an exit vote start sent to the authority through the same
  -- function as the CLI and the prompt (Client:exitVote, set by reload.lua as
  -- state.exitVoteFromDoor). The gateInteract count above is unchanged.
  AttemptUseDoor = function(state, g, door)
    Gate.exitVoteFromDoor(state, type(door) == "table" and door.ObjectId or nil)
  end,
  -- D137 §3.3: local DamageHero stays refused (zero local HP mutation), while
  -- forwarding victim/triggerArgs to client/guest.lua's E_HURT producer callback.
  DamageHero = function(state, g, victim, triggerArgs)
    if type(state.onLocalHurt) == "function" then
      pcall(state.onLocalHurt, victim, triggerArgs)
    end
  end,
}

-- D039: a local door use (the refused AttemptUseDoor above, or the door
-- table hack/puppet.lua binds to an unlocked exit) becomes an exit vote start
-- through state.exitVoteFromDoor (Client:exitVote, the CLI's function).
function Gate.exitVoteFromDoor(state, id)
  Gate.migrate(state)
  local counts = state.exitFromDoor
  counts.uses = counts.uses + 1
  local send = state.exitVoteFromDoor
  if type(id) ~= "number" or type(send) ~= "function" then
    counts.failed, counts.last = counts.failed + 1, type(send) ~= "function" and "no client" or "no door id"
    return nil, counts.last
  end
  local sent, reason = send("start", id)
  if sent then counts.sent, counts.last = counts.sent + 1, "start door=" .. id
  else counts.failed, counts.last = counts.failed + 1, tostring(reason) end
  return sent, reason
end

-- The gate's hook of one retail global (registry owner "gate",
-- hack/hooks.lua): off, it passes straight through; on, a routed entry runs
-- its guest version, any other target is refused and counted.
local function hookFor(state, g, name)
  local routed = route[name]
  local extra = refuse[name]
  local narrative = Gate.LOCAL_TALK[name]
  return function(nextFn, ...)
    if not state.installed then
      local args = ...
      if type(args) == "table" and (name == "SpawnObstacle" or name == "SpawnUnit") then args.H2TView = nil end
      return nextFn(...)
    end
    -- A main story gift tier is the team's (retail GiveGift(target, resource, amount, lines)).
    if state.mode == "local" and name == "GiveGift" then
      local target, resource, amount, textLines = ...
      if Gate.localMainlineGift(state, textLines) then
        count(state, "GiveGift")
        state.giftSync = state.giftSync or { sent = 0, failed = 0 }
        local c, send = state.giftSync, state.hubGift
        if type(send) == "function" and type(target) == "table" and type(target.Name) == "string" and type(resource) == "string" then
          local ok, why = send(target.Name, resource, tonumber(amount) or 1, textLines.Name)
          if ok then c.sent, c.last = c.sent + 1, target.Name .. ":" .. textLines.Name else c.failed, c.last = c.failed + 1, tostring(why) end
        else
          c.failed, c.last = c.failed + 1, "no client or target"
        end
        return nil
      end
    end
    if state.mode == "local" and name == "PlayTextLines" then
      local source, textLines = ...
      if Gate.localMainline(state, textLines) then
        count(state, "PlayTextLines")
        return Gate.talkSync(state, g, source, textLines)
      end
    end
    if state.mode == "local" and Gate.LOCAL_OBSERVE[name] then
      local ok, err = pcall(Gate.LOCAL_OBSERVE[name], state, g, ...)
      if not ok then state.observeError = name .. ": " .. tostring(err) end
    end
    if state.mode == "local" and not Gate.localKept(name) and name ~= "SetConfigOption" and name ~= "resume" then
      local args = ...
      if type(args) == "table" and (name == "SpawnObstacle" or name == "SpawnUnit") then args.H2TView = nil end
      state.localPassed = (state.localPassed or 0) + 1
      return nextFn(...)
    end
    -- D075: this seat's private dialogue task (client/talk_local.lua) runs the stock narrative.
    if narrative and state.talkTask ~= nil and coroutine.running() == state.talkTask then
      state.talkAllowed = state.talkAllowed or {}
      state.talkAllowed[name] = (state.talkAllowed[name] or 0) + 1
      return nextFn(...)
    end
    if routed then return routed(state, g, ...) end
    count(state, name)
    if extra then pcall(extra, state, g, ...) end
    return nil
  end
end

local function targets()
  local names, seen = {}, {}
  for _, list in ipairs({ Gate.ROUTED, Gate.REJECT, Gate.LOAD_REJECT, Gate.PLATFORM, Gate.INTERACT, Gate.PERSIST,
    Gate.LOCAL_SPAWN, Gate.SYNC_ENTRIES, Gate.LOCAL_CLAIMS, Gate.LOCAL_SYNC_HOOKS }) do
    for _, name in ipairs(list) do
      if not seen[name] then names[#names + 1], seen[name] = name, true end
    end
  end
  return names
end

-- Idempotent: hooks every target the game defines, one layer each (the
-- registry); a stock script that defines (or redefines) a target later is
-- hooked on the next call. `where` names the import or caller for the order
-- evidence.
function Gate.install(state, g, where)
  Gate.migrate(state)
  state.installed = true
  local reg = state.hooks
  for _, name in ipairs(targets()) do
    local chain = reg.chains[name]
    local was = chain and chain.original
    Hooks.set(reg, g, name, "gate", hookFor(state, g, name))
    local now = reg.chains[name] and reg.chains[name].original
    if now and now ~= was then
      local seq = event(state, ("installed %s via %s"):format(name, tostring(where)))
      -- The first installation is the audit point; a hot reload reinstalls.
      if name == "StartRoom" and not state.startRoomInstalledSeq then state.startRoomInstalledSeq = seq end
    end
  end
  -- A reinstall (hot reload) after a guest room started keeps the hero guarded.
  local hero = SeatContext.taskHero(g)
  if state.startRoom > 0 and hero and hero.InvulnerableFlags then heroGuard(state, g) end
end

-- Restores every original this state hooked and the session flags the gate
-- set. A dispatcher someone retained passes straight through.
function Gate.uninstall(state, g)
  state.installed = false
  Hooks.uninstall(state.hooks, g)
  if state.heroId and type(g.SetPlayerVulnerable) == "function" then pcall(g.SetPlayerVulnerable, "H2TGuest") end
  local saved = state.sessionSaved
  if saved and saved.table == g.SessionState then
    for _, flag in ipairs(SESSION_FLAGS) do saved.table[flag] = saved[flag] end
  end
  state.sessionSaved = nil
  event(state, "uninstalled")
end

local function normalizeEncounterSpawns(rawSpawns)
  local spawns = {}
  if type(rawSpawns) ~= "table" then return spawns end
  for i = 1, #rawSpawns do
    local entry = rawSpawns[i]
    if type(entry) == "string" and entry ~= "" then
      spawns[#spawns + 1] = { Name = entry }
    elseif type(entry) == "table" and type(entry.Name) == "string" and entry.Name ~= "" then
      spawns[#spawns + 1] = deepCopyIsolated(entry, {})
    end
  end
  return spawns
end

-- D137 M-02 / M-03: store authoritative room-entry metadata received on Lane 0
-- prior to LoadMap so Gate.follow injects real Flipped / Encounter.Name / Encounter.Spawns.
function Gate.setRoomMeta(state, meta)
  if type(state) ~= "table" or type(meta) ~= "table" or type(meta.name) ~= "string" then
    return nil
  end
  state.pendingRoomMeta = state.pendingRoomMeta or {}
  local rec = {
    name = meta.name,
    inst = meta.inst,
    flipped = meta.flipped == true,
    encounterName = meta.encounterName,
    encounterSpawns = normalizeEncounterSpawns(meta.encounterSpawns),
    challengeEncounterName = meta.challengeEncounterName,
  }
  state.pendingRoomMeta[meta.name] = rec
  state.lastRoomMeta = rec
  return rec
end

-- The minimal room record of a followed map (D137 Bug 2 root-cause fix):
-- Deep-copies the full retail RoomData[name] template (RoomSetName,
-- EncounterSpecificDataOverwrites, LegalEncounters, LoadPackages,
-- ForceFlipHorizontal/FlipHorizontalChance, ZoomFraction, EntranceFunctionName,
-- CameraWalls, HeroUnitName, HeroStartPoint, etc.) into an isolated record, then
-- overrides with authoritative M-02 `Flipped`, M-03 `Encounter` (Name + Spawns),
-- and optional `ChallengeEncounter` (`challengeEncounterName`) so retail
-- RoomLogic.lua:StartRoom runs cleanly through EncounterSpecificDataOverwrites,
-- RoomSetName indexing, FlipMapThings, and LoadSpawnPackages for both main and
-- challenge encounters.
function Gate.minimalRoom(g, name, meta)
  local data = type(g.RoomData) == "table" and g.RoomData[name]
  local hub = type(g.HubRoomData) == "table" and g.HubRoomData[name]
  if type(data) ~= "table" and type(hub) ~= "table" then return nil end
  meta = type(meta) == "table" and meta or {}

  local template = type(data) == "table" and data or hub
  local room = deepCopyIsolated(template, {})

  -- Ensure RoomSetName is always populated for retail StartRoom (RoomLogic.lua:1082-1085).
  if type(room.RoomSetName) ~= "string" or room.RoomSetName == "" then
    room.RoomSetName = (type(name) == "string" and name:match("^([^_]+)_")) or name
  end

  local flipped = meta.flipped == true
  local encounterName = (type(meta.encounterName) == "string" and meta.encounterName ~= "") and meta.encounterName or nil
  if not encounterName and type(data) == "table" and type(data.LegalEncounters) == "table" and type(data.LegalEncounters[1]) == "string" then
    encounterName = data.LegalEncounters[1]
  end
  encounterName = encounterName or name

  local function buildEncounter(encName, rawSpawns)
    local enc = {
      Name = encName,
      Spawns = normalizeEncounterSpawns(rawSpawns),
    }
    local encTemplate = type(g.EncounterData) == "table" and g.EncounterData[encName] or nil
    if type(encTemplate) == "table" then
      if encTemplate.LoadPackages ~= nil then
        enc.LoadPackages = deepCopyIsolated(encTemplate.LoadPackages, {})
      end
      if encTemplate.SpeakerNames ~= nil then
        enc.SpeakerNames = deepCopyIsolated(encTemplate.SpeakerNames, {})
      end
      if encTemplate.EncounterType ~= nil then
        enc.EncounterType = encTemplate.EncounterType
      end
    end
    return enc
  end

  local encounter = buildEncounter(encounterName, meta.encounterSpawns)
  local challengeName = (type(meta.challengeEncounterName) == "string" and meta.challengeEncounterName ~= "")
    and meta.challengeEncounterName or nil

  room.Name = name
  room.Flipped = flipped
  room.H2TGuestView = true
  room.Encounter = encounter
  room.Encounters = { encounter }
  room.ChallengeEncounter = nil
  if challengeName then
    local chEnc = buildEncounter(challengeName, meta.challengeEncounterSpawns)
    room.ChallengeEncounter = chEnc
    room.Encounters[#room.Encounters + 1] = chEnc
  end
  room.H2TRoomMeta = {
    flipped = flipped,
    encounterName = encounterName,
    challengeEncounterName = challengeName,
    spawnCount = #encounter.Spawns,
  }
  return room
end

-- Seconds a follow may load before it counts as failed (audit B #9). Below
-- the room-entry barrier's 30 s, so a retry can still make the same room.
-- config.followTimeout.
Gate.FOLLOW_TIMEOUT = 20

function Gate.followTimeout(value)
  if type(value) == "number" and value == value and value > 0 and value < math.huge then return value end
  return Gate.FOLLOW_TIMEOUT
end

-- Follows the authority to another map: injects authoritative M-02 Flipped (via
-- FlipMapThings before LoadMap) and M-03 Encounter.Name / Encounter.Spawns,
-- then runs stock LoadMap; OnAnyLoad leads to Gate.startRoom as usual.
-- now: the caller's clock (seconds), for the follow timeout (Gate.watchFollow).
function Gate.follow(state, g, name, now, spawnPos, roomMeta)
  if state.following then return "loading" end
  if not state.installed then return "gate off" end
  -- A hub map is never followed as a puppet room (D068: the Crossroads runs in
  -- local mode, client/hub_local.lua). The minimal room record would become
  -- CurrentRun.CurrentRoom with a hub name, and the retail DoPatches of the
  -- load indexes RoomData[CurrentRoom.Name] (PatchLogic.lua:738): a script
  -- error that stops the game thread (live run 3 of the hub task).
  if type(g.HubRoomData) == "table" and g.HubRoomData[name] ~= nil then
    state.hubRefused = (state.hubRefused or 0) + 1
    return "hub map"
  end
  Gate.migrate(state) -- a state from an earlier release (hot reload)
  local run = g.CurrentRun
  -- Already there: the record of this gate's own follow, not yet bound to an
  -- authority room instance (the view binds it, Gate.bind). A bound record
  -- or a stock one is loaded again: a new instance of the same map needs a
  -- fresh local load and GuestStartRoom (D036, R2).
  if type(run) == "table" and state.roomName == name and type(run.CurrentRoom) == "table"
    and run.CurrentRoom.Name == name and run.CurrentRoom.H2TGuestView == true and run.CurrentRoom.H2TGuestInst == nil
    and not run.CurrentRoom.H2TFollowTimedOut then
    state.alreadyThere = (state.alreadyThere or 0) + 1
    return "already"
  end
  local meta = roomMeta
  if type(meta) ~= "table" and type(spawnPos) == "table" then
    if type(spawnPos.roomMeta) == "table" then
      meta = spawnPos.roomMeta
    elseif spawnPos.flipped ~= nil or spawnPos.encounterName ~= nil or spawnPos.encounterSpawns ~= nil or spawnPos.challengeEncounterName ~= nil then
      meta = {
        flipped = spawnPos.flipped,
        encounterName = spawnPos.encounterName,
        encounterSpawns = spawnPos.encounterSpawns,
        challengeEncounterName = spawnPos.challengeEncounterName,
      }
    end
  end
  if type(meta) ~= "table" and type(state.pendingRoomMeta) == "table" then
    meta = state.pendingRoomMeta[name]
  end
  local room = Gate.minimalRoom(g, name, meta)
  local load = original(state, g, "LoadMap")
  if not room or type(run) ~= "table" or type(load) ~= "function" or type(g.thread) ~= "function" then
    state.followError = "cannot follow to " .. tostring(name)
    return state.followError
  end
  local previous = run.CurrentRoom
  local previousHub, previousDeath = g.CurrentHubRoom, g.PreviousDeathAreaRoom
  local previousTraits, keptTraits = stashSafeTraits(g)
  state.following, state.follows = name, state.follows + 1
  -- This follow's token: a load that returns after its timeout (a newer
  -- follow may be running) changes nothing.
  local token = state.follows
  state.followToken, state.followRoom, state.followTraits = token, room, keptTraits
  state.lastRoomMeta = room.H2TRoomMeta
  state.followSpawn = (type(spawnPos) == "table" and type(spawnPos.x) == "number" and type(spawnPos.y) == "number")
    and {
      x = spawnPos.x,
      y = spawnPos.y,
      a = type(spawnPos.a) == "number" and spawnPos.a or nil,
      vis = type(spawnPos.vis) == "number" and spawnPos.vis or nil,
      source = type(spawnPos.source) == "string" and spawnPos.source or "own_hero",
    } or nil
  state.followStartedAt = type(now) == "number" and now or nil
  event(state, ("follow LoadMap %s flipped=%s enc=%s spawns=%d"):format(
    name, tostring(room.Flipped), tostring(room.Encounter and room.Encounter.Name),
    type(room.Encounter and room.Encounter.Spawns) == "table" and #room.Encounter.Spawns or 0))
  run.CurrentRoom = room
  -- D096: clear leftover hub globals before loading a non-hub dungeon map.
  g.CurrentHubRoom, g.PreviousDeathAreaRoom = nil, nil
  -- D137 Bug 2 fix: inject FlipMapThings BEFORE LoadMap so collision geometry mirrors identically!
  local setCfg = original(state, g, "SetConfigOption") or g.SetConfigOption
  if type(setCfg) == "function" then
    pcall(setCfg, { Name = "FlipMapThings", Value = room.Flipped == true })
  end
  local started, err = pcall(g.thread, function()
    local ok, err = pcall(load, { Name = name })
    if state.followToken ~= token then
      state.lateLoads = (state.lateLoads or 0) + 1
      return
    end
    if not ok then
      state.followError = tostring(err)
      if run.CurrentRoom == room then
        run.CurrentRoom = previous
        g.CurrentHubRoom, g.PreviousDeathAreaRoom = previousHub, previousDeath
        local h = SeatContext.taskHero(g)
        if type(h) == "table" and previousTraits then h.Traits = previousTraits end
      end
      state.followTraits = nil
      pcall(g.RemoveInputBlock, { Name = "LoadMap" })
    end
    state.following, state.followToken, state.followRoom = nil, nil, nil
  end)
  if not started then
    state.followError, state.following, state.followToken, state.followRoom, state.followTraits = tostring(err), nil, nil, nil, nil
    if run.CurrentRoom == room then
      run.CurrentRoom = previous
      g.CurrentHubRoom, g.PreviousDeathAreaRoom = previousHub, previousDeath
      local h = SeatContext.taskHero(g)
      if type(h) == "table" and previousTraits then h.Traits = previousTraits end
    end
    return state.followError
  end
  return "loading"
end

-- Per frame before the view update (audit B #9): a follow still loading after
-- timeout seconds failed. It is counted and reported (gateFollow timeouts=,
-- lastTimeout=, the event log), `following` ends, and its room record counts
-- as stale (Gate.stale), so the view asks for a fresh follow of the newest
-- authority room on its next update. Returns true when it timed out now.
function Gate.watchFollow(state, g, now, timeout)
  if not state.following or type(now) ~= "number" then return false end
  if not state.followStartedAt then state.followStartedAt = now end -- a follow from an earlier release
  local limit = Gate.followTimeout(timeout)
  if now - state.followStartedAt < limit then return false end
  local name, room = state.following, state.followRoom
  state.followTimeouts = (state.followTimeouts or 0) + 1
  state.followError = ("timeout %s after %.1fs"):format(tostring(name), now - state.followStartedAt)
  state.lastTimeout = { name = name, at = now, seconds = now - state.followStartedAt }
  state.following, state.followToken, state.followRoom, state.followTraits = nil, nil, nil, nil
  if type(room) == "table" then room.H2TFollowTimedOut = true end
  pcall(g.RemoveInputBlock, { Name = "LoadMap" })
  event(state, "follow timeout " .. tostring(name))
  if state.report then pcall(state.report, "follow timeout " .. tostring(name) .. " after " .. limit .. "s") end
  return true
end

-- The view binds the record of a follow it asked for to the authority room
-- instance (and stream) it asked for. Only a record of Gate.follow that is
-- not bound yet.
function Gate.bind(g, name, inst, stream)
  local run = type(g) == "table" and g.CurrentRun
  local room = type(run) == "table" and run.CurrentRoom
  if type(room) ~= "table" or room.Name ~= name or room.H2TGuestView ~= true or room.H2TGuestInst ~= nil then return false end
  room.H2TGuestInst, room.H2TGuestStream = inst, stream
  return true
end

-- True once the local current room record is map `name`, was loaded for the
-- authority room instance `inst` of stream `stream` (Gate.bind) and its
-- GuestStartRoom finished with every Gate.CRITICAL step (the room-entry
-- barrier's roomReady waits for this).
function Gate.started(g, name, inst, stream)
  local run = type(g) == "table" and g.CurrentRun
  local room = type(run) == "table" and run.CurrentRoom
  return type(room) == "table" and room.Name == name and room.H2TGuestStarted == true
    and room.H2TGuestInst ~= nil and room.H2TGuestInst == inst and room.H2TGuestStream == stream
end

-- The local record no longer fits the authority room `inst` of `stream`: a
-- record the gate started (H2TGuestStarted set, so the gate is on) that is
-- not bound to it. The view then asks for a follow of the same map.
function Gate.stale(g, name, inst, stream)
  local run = type(g) == "table" and g.CurrentRun
  local room = type(run) == "table" and run.CurrentRoom
  -- A follow that timed out before its GuestStartRoom finished: load again.
  if type(room) == "table" and room.Name == name and room.H2TFollowTimedOut and room.H2TGuestStarted ~= true then
    return true
  end
  if type(room) ~= "table" or room.Name ~= name or room.H2TGuestStarted == nil then return false end
  if room.H2TGuestView == true and room.H2TGuestInst == nil then return false end -- the view binds it
  return room.H2TGuestInst ~= inst or room.H2TGuestStream ~= stream
end

return Gate
