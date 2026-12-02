-- Test-only reset and checkpoints for the dual authority (tools/dual,
-- docs/dual-instance.md). prepare.ps1 / dual reload copy this file into the
-- authority's staged plugin as dual_reset.lua; authority-probe.lua drives it.
-- Never part of src/ (D029).
--
-- Every reset ends in the stock map load (Main.lua LoadMap -> RoomLogic.lua
-- OnPreThingCreation -> OnAnyLoad -> StartRoom), the same path the game takes
-- at boot and when it resumes a checkpoint:
--   safe     GameState and CurrentRun become nil at the first statement of
--            OnPreThingCreation (RandomInit), so the stock handler runs
--            StartNewGame(map) -> StartNewRun exactly as for /DirectLoad; the
--            night is walked to F_Reprieve01 like reset new (below).
--   new <map> [writes]
--            the same cold boot into any RoomData map (M0 G1; safe is new
--            F_Reprieve01). Preset writes (tools/milestone/state.lua, M0 G2)
--            are applied around the stock StartNewRun that StartNewGame calls
--            (RoomLogic.lua:303-322): GameState writes after GameStateInit and
--            before StartNewRun (so CreateRoom's encounter and reward choice
--            and the room's requirements see them), CurrentRun writes right
--            after it, all before OnAnyLoad -> StartRoom. Hub maps are not
--            RoomData; entering the hub is the hub mechanism (M0 G4).
--            Right before the stock CreateRoom of the map (it chooses the
--            encounter) the night's room records on the way to it are written
--            by a stock walk (tools/dual/night.lua Night.forNew: RoomHistory,
--            depth caches, room and encounter counts, EnteredBiomes,
--            BiomesReached), so the stock doors out of it choose as in a real
--            night (the preset's CurrentRun writes come after and still override).
--   new Hub_Main|Hub_PreRun [night=<room>] [cleared] [writes]
--            the hub the way retail reaches it (M0 G4, tools/milestone/hub.lua):
--            the stock StartNewGame(<hub>) of the cold boot becomes
--            StartNewGame(<night room>) (the same preset writes and night walk
--            as reset new <night room>), then Hub.endNight writes KillHero's
--            death records of that night (cleared: a won night, the stock
--            RecordRunCleared first) and the stock handler goes on as after a
--            death: OnPreThingCreation returns for the dead hero, OnAnyLoad runs
--            the hub's OnLoadEvents (StartDeathLoop -> DeathAreaRoomTransition).
--            Hub_PreRun: Hub_Main entered and its PreRunExit door used first
--            (Hub.switchedFrom). No StartRoom runs, so no barrier: the reset is
--            ready once the hub's hero setup has been observed.
--   <name>   GameState, CurrentRun and the RNG seed become copies of the ones
--            the stock LeaveRoom passed to RequestSave (RoomLogic.lua:4403,
--            the retail checkpoint: next room chosen, encounter chosen,
--            RandomSetNextInitSeed done) for the room the checkpoint was saved
--            in. OnAnyLoad then runs the stock StartRoom of that room.
--            A checkpoint saved after the room's encounter completed (phase
--            cleared) is prepared again by the stock Kill of every wave
--            (Game:KillAll) until the encounter completes and its reward is in
--            the room: retail cannot resume a room between clear and pickup
--            (OnAnyLoad either starts the room again or restores it with exits
--            unlocked), so this is the D035 preparation of that pre-state.
-- Checkpoints are also written to disk through state.store (M0 G3; the probe
-- sets it: tools/milestone/persist.lua files in the server profile) and read
-- back by name when they are not in memory, e.g. after a restart.
-- Status: Reset.line; the probe writes it to dual-reset-status.txt.

local Reset = { SAFE = "F_Reprieve01", NAME = "^[%w_]+$" }

function Reset.new()
  return { checkpoints = {}, entry = nil, request = nil, pending = nil, done = 0, captures = 0 }
end

-- A target map of reset new. g: the game globals; Hub: tools/milestone/hub.lua
-- (hub targets are entered the retail way, see the header). Returns true and
-- "hub" for a hub target.
function Reset.checkMap(g, map, Hub)
  if type(map) ~= "string" or not map:match(Reset.NAME) then return nil, "bad map name" end
  if type(g.HubRoomData) == "table" and g.HubRoomData[map] ~= nil then
    if not Hub then return nil, map .. " is a hub map and the hub module (dual_hub.lua) is missing" end
    local ok, err = Hub.checkTarget(g, map)
    if not ok then return nil, err end
    return true, "hub"
  end
  if type(g.RoomData) ~= "table" or g.RoomData[map] == nil then return nil, "no RoomData for " .. map end
  return true
end

-- Deep copy that keeps shared references and cycles (the stock DeepCopyTable
-- duplicates shared tables and does not stop on cycles). Functions and
-- userdata are kept by reference.
function Reset.copy(value, seen)
  if type(value) ~= "table" then return value end
  seen = seen or {}
  if seen[value] then return seen[value] end
  local copy = {}
  seen[value] = copy
  for k, v in next, value do copy[Reset.copy(k, seen)] = Reset.copy(v, seen) end
  return setmetatable(copy, getmetatable(value))
end

local function seed(g)
  local seeds = rawget(g, "NextSeeds") or g.NextSeeds
  return type(seeds) == "table" and seeds[1] or nil
end

-- Guest seat hero tables (hack/seat_context.lua seatHero, D047 P2) live
-- with the run: traits, health, mana and weapons of each guest seat. A copy
-- follows the restored run, keyed by the same roster slot tables.
local function seatHeroes(game, run)
  local s = type(game) == "table" and game.seatContext
  local book = type(s) == "table" and s.heroes
  if type(book) ~= "table" or book.run ~= run then return end
  local copy = {}
  for key, hero in pairs(book.byKey) do copy[key] = Reset.copy(hero) end
  return copy
end

-- The retail checkpoint of the next room (LeaveRoom -> RequestSave).
function Reset.capture(state, g, game, map)
  if type(map) ~= "string" or type(g.CurrentRun) ~= "table" or type(g.GameState) ~= "table" then return end
  state.captures = state.captures + 1
  state.entry = { map = map, run = Reset.copy(g.CurrentRun), gameState = Reset.copy(g.GameState), seed = seed(g),
    heroes = seatHeroes(game, g.CurrentRun), serial = state.captures, hub = Reset.hubSession(g) }
end

-- The hub session globals a hub load reads (CurrentHubRoom decides which of
-- its OnLoadEvents runs: StartDeathLoop after a death, DeathAreaRoomTransition
-- after a hub door; DeathLoopData.lua:24-117, 5533-5570), by name.
function Reset.hubSession(g)
  local current, previous = g.CurrentHubRoom, g.PreviousDeathAreaRoom
  if type(current) ~= "table" and type(previous) ~= "table" then return nil end
  return { current = type(current) == "table" and current.Name or nil,
    previous = type(previous) == "table" and previous.Name or nil }
end

-- Runs first in the stock OnPreThingCreation (RoomLogic.lua:136): swaps the
-- run in before GameStateInit, RunStateInit and the GameState == nil check.
function Reset.apply(state, g, game)
  local pending = state.pending
  if not pending then return end
  state.pending = nil
  -- Session globals of the hub: a cold /DirectLoad boot has no hub room, and
  -- the stock run start from the hub clears them the same way (DeathLoopLogic.lua
  -- StartOver: CurrentHubRoom = nil, PreviousDeathAreaRoom = nil, BlockGameplayTimer
  -- false). Left set after a run ended in the hub, the stock Kill would count into
  -- CurrentHubRoom.Kills (CombatLogic.lua:3854, nil for Hub_Main) and stop the game.
  g.CurrentHubRoom, g.PreviousDeathAreaRoom = nil, nil
  -- Story modes of the session: a cold boot's SessionState (RoomLogic.lua:109)
  -- has neither; a reset that cut off a remembrance or a dream left them set
  -- (story live run: InFlashback still true in Hub_Main after the credits),
  -- and retail reads them for the hub save (DeathLoopLogic.lua:309), the codex
  -- and the dream run. Only these two: H2T keeps its own counters in
  -- SessionState (MapLoads).
  if type(g.SessionState) == "table" then g.SessionState.InFlashback, g.SessionState.InDreamSequence = nil, nil end
  if type(g.SetConfigOption) == "function" then pcall(g.SetConfigOption, { Name = "BlockGameplayTimer", Value = false }) end
  -- Input blocks are engine state and survive a map load; a cold boot has
  -- none. A task cut off by the reset (e.g. a stock UseLoot or dialogue mid
  -- way: AddInputBlock "UseLoot", "PlayTextLines") would keep IsInputAllowed
  -- false, so the first seat's pad is never recognised and no guest seat gets
  -- a spawn point (p2 live run 2). Retail clears them all the same way
  -- (Debug.lua:953); the next StartRoom adds and removes its own.
  if type(g.RemoveInputBlock) == "function" then pcall(g.RemoveInputBlock, { All = true }) end
  local seeds = g.NextSeeds
  if pending.kind == "new" then
    g.GameState, g.CurrentRun = nil, nil
    -- Boot: no next seed yet, RandomInit takes the clock seed.
    if type(seeds) == "table" then seeds[1] = nil end
    -- The stock StartNewGame -> StartNewRun of this load applies the writes.
    state.newRun = ((pending.writes and #pending.writes > 0) or pending.map) and pending or nil
    state.freshPending = true
    -- A hub target: the stock StartNewGame(<hub>) becomes the night's (Reset.startNewGame).
    state.hubNew = pending.hub
  else
    local cp = pending.checkpoint
    g.GameState, g.CurrentRun = Reset.copy(cp.gameState), Reset.copy(cp.run)
    if type(seeds) == "table" then seeds[1] = cp.seed end
    -- A hub checkpoint: the session globals as its save point left them.
    local hubs = type(g.HubRoomData) == "table" and g.HubRoomData or {}
    if cp.hub then g.CurrentHubRoom, g.PreviousDeathAreaRoom = hubs[cp.hub.current], hubs[cp.hub.previous] end
    local s = type(game) == "table" and game.seatContext
    if type(s) == "table" then
      local byKey = {}
      for key, hero in pairs(cp.heroes or {}) do byKey[key] = Reset.copy(hero) end
      s.heroes = cp.heroes and { run = g.CurrentRun, byKey = byKey, fresh = setmetatable({}, { __mode = "k" }) } or nil
    end
  end
  if state.request then state.request.applied = true end
end

-- One phase of the preset writes of a reset new (state.State: the milestone
-- state module). A violation fails the reset with its reasons.
function Reset.applyWrites(state, g, pending, root)
  local StateModule = state.State
  local failure
  if not StateModule then
    failure = "no state module"
  else
    local ok, result, errors = pcall(StateModule.apply, StateModule.env(g), pending.writes, { root = root })
    if not ok then failure = root .. ": " .. tostring(result)
    elseif not result then failure = root .. ": " .. table.concat(errors, "; ")
    else pending.applied = (pending.applied or 0) + result.writes end
  end
  if failure and state.request then state.request.failure = state.request.failure or failure end
  if root == "CurrentRun" and state.request then state.request.written = pending.applied or 0 end
end

-- The stock StartNewRun of a cold boot (inner: the function the hook wraps).
-- Keeps the GameState right after GameStateInit (stock automatic unlocks
-- included, no preset write yet: the base of state dump), then applies the
-- pending preset writes on both sides of it.
function Reset.startNewRun(state, g, inner, ...)
  local pending = state.newRun
  if state.freshPending and type(g.GameState) == "table" then state.fresh = Reset.copy(g.GameState) end
  state.freshPending, state.newRun = nil, nil
  if not pending then return inner(...) end
  if pending.writes and #pending.writes > 0 then Reset.applyWrites(state, g, pending, "GameState") end
  -- The night's records go in right before the stock CreateRoom of the
  -- target room (StartNewRun RunLogic.lua:439-515: RunStateInit, then
  -- CreateRoom(RoomData[args.RoomName])), because CreateRoom already chooses
  -- the encounter from them: I_Boss01's BossChronos02 requires the
  -- BossDifficultyActive named requirement (EncounterData_Boss.lua:736-751,
  -- EnteredBiomes), the stock door chooses the target's encounter after
  -- LeaveRoom recorded the room before it.
  local create, derivedDone, walked = g.CreateRoom, false, false
  local function derive()
    derivedDone = true
    local derived = "none"
    if state.Night and type(g.CurrentRun) == "table" then
      local ok, status = pcall(state.Night.forNew, g, g.CurrentRun, pending.map)
      derived = ok and state.Night.text(status) or ("error:" .. tostring(status))
      walked = ok and type(status) == "table" and #(g.CurrentRun.RoomHistory or {}) > 0
      if ok and type(status) == "table" and state.request then state.request.nightTraits = status.traits end
    end
    if state.request then state.request.derived = derived end
  end
  if pending.map and type(create) == "function" then
    g.CreateRoom = function(...)
      g.CreateRoom = create
      if not derivedDone then derive() end
      -- After a walk the room is made as through the walk's last door (Night.createLikeDoor).
      if walked then return state.Night.createLikeDoor(g, create, ...) end
      return create(...)
    end
  end
  local ok, run = pcall(inner, ...)
  if pending.map and g.CreateRoom ~= create then g.CreateRoom = create end
  if not ok then error(run, 0) end
  -- The target's own map load recomputes the depth caches with it current
  -- (DoPatches, Night.mapLoad); a cold boot ran DoPatches before the run existed.
  if walked and state.Night and type(g.CurrentRun) == "table" and type(g.CurrentRun.CurrentRoom) == "table" then
    state.Night.mapLoad(g, g.CurrentRun, g.CurrentRun.CurrentRoom)
  end
  -- No CreateRoom ran: the room exists already, nothing to walk in front of it.
  if pending.map and not derivedDone and state.request then state.request.derived = "nocreate" end
  if pending.writes and #pending.writes > 0 then Reset.applyWrites(state, g, pending, "CurrentRun") end
  return run
end

-- The stock StartNewGame of a hub target's cold boot (inner: the function the
-- hook wraps; mapName: the hub). Runs the night's StartNewGame instead, then
-- KillHero's records of that night (tools/milestone/hub.lua) and leaves the
-- stock handler with a dead hero: OnPreThingCreation returns, OnAnyLoad runs
-- the hub's OnLoadEvents. The state at this point is what a retail death save
-- (KillHero's RequestSave, StartNextMap = the hub) loads: it is captured as
-- the hub's entry checkpoint.
function Reset.startNewGame(state, g, getGame, inner, mapName, ...)
  local hub = state.hubNew
  if not hub or mapName ~= hub.target then return inner(mapName, ...) end
  state.hubNew = nil
  local request = state.request
  local function fail(why)
    if request then request.failure = request.failure or why end
  end
  local ok, err = pcall(inner, hub.night, ...)
  if not ok then fail("StartNewGame(" .. hub.night .. "): " .. tostring(err)); error(err, 0) end
  local HubModule, run = state.Hub, g.CurrentRun
  local status
  ok, status = pcall(HubModule.endNight, g, run, state.Night, { cleared = hub.cleared })
  if not ok then status = { result = "error", error = tostring(status), night = hub.night } end
  status.cleared = hub.cleared
  if status.result ~= "ended" then
    fail("end of night: " .. HubModule.text(status))
  elseif status.deathMap ~= hub.target then
    if status.deathMap == HubModule.MAIN and hub.target == HubModule.PRERUN then
      local switched, why = HubModule.switchedFrom(g, run, HubModule.MAIN, hub.target)
      if switched then status.switched = HubModule.MAIN else fail(why) end
    else
      fail("the stock death map of this night is " .. tostring(status.deathMap) .. ", not " .. hub.target)
    end
  end
  if request then request.hub = HubModule.text(status) end
  -- The save point (loading it runs the load's initializers again, as here).
  local okCapture, why = pcall(Reset.capture, state, g, getGame(), hub.target)
  if not okCapture then state.error = tostring(why) end
  local okInit, initErr = pcall(HubModule.loadInit, g)
  if not okInit then fail("load initializers: " .. tostring(initErr)) end
end

-- The retail functions reset hooks, through the authority's hook registry
-- (src/hack/hooks.lua, owner "test.reset"): one dispatcher layer per name
-- however often the probe is reloaded. Each hook calls the newest module
-- (state.module), so a reload changes behaviour without touching the chain.
--   StartNewRun  the preset writes and the night walk around the stock run start
--   RequestSave  the retail checkpoint (LeaveRoom's request) is captured first
--   RandomInit   a pending reset swaps the run in before the stock map load
--   StartNewGame a hub target's cold boot starts its night instead (Reset.startNewGame)
Reset.OWNER, Reset.PRIORITY = "test.reset", 5 -- outermost: sees the stock call before any H2T hook
Reset.HOOKED = { "StartNewRun", "RequestSave", "RandomInit", "StartNewGame" }

function Reset.hookSpecs(state, g, getGame)
  return {
    { "StartNewRun", function(nextFn, ...) return state.module.startNewRun(state, g, nextFn, ...) end, Reset.PRIORITY },
    { "RequestSave", function(nextFn, args, ...)
      if type(args) == "table" and args.StartNextMap then
        local ok, err = pcall(state.module.capture, state, g, getGame(), args.StartNextMap)
        if not ok then state.error = tostring(err) end
      end
      return nextFn(args, ...)
    end, Reset.PRIORITY },
    { "RandomInit", function(nextFn, ...)
      if state.pending and select("#", ...) == 0 then
        local ok, err = pcall(state.module.apply, state, g, getGame())
        if not ok then state.error = tostring(err) end
      end
      return nextFn(...)
    end, Reset.PRIORITY },
    { "StartNewGame", function(nextFn, ...)
      return state.module.startNewGame(state, g, getGame, nextFn, ...)
    end, Reset.PRIORITY },
  }
end

-- Wrappers of earlier revisions were plain closures on the globals (state.runHook,
-- state.saveWrapper, state.randomWrapper; state.runWrapper before them): put the
-- function they wrapped back, so the registry hooks the retail function itself.
local function unwrapOld(state, g)
  for _, pair in ipairs({ { "StartNewRun", "runHook" }, { "StartNewRun", "runWrapper" }, { "RequestSave", "saveWrapper" },
      { "RandomInit", "randomWrapper" } }) do
    local name, field = pair[1], pair[2]
    local wrapper = state[field]
    if wrapper ~= nil then
      for _ = 1, 3 do
        if g[name] ~= wrapper or type(debug) ~= "table" or type(debug.getupvalue) ~= "function" then break end
        local inner
        for i = 1, 20 do
          local upName, value = debug.getupvalue(wrapper, i)
          if upName == nil then break end
          if (upName == "inner" or upName == "original") and type(value) == "function" then inner = value end
        end
        if not inner then break end
        g[name] = inner
      end
      state[field] = nil
    end
  end
end

-- hooks = { Hooks = <src/hack/hooks.lua>, reg = <the authority's registry> }.
-- Idempotent: called every server step; sets the hooks once per registry.
function Reset.install(state, g, getGame, hooks)
  state.module = Reset
  assert(type(hooks) == "table" and type(hooks.Hooks) == "table" and type(hooks.reg) == "table",
    "Reset.install needs the hook registry ({ Hooks, reg })")
  unwrapOld(state, g)
  local H, reg = hooks.Hooks, hooks.reg
  local missing = false
  for _, name in ipairs(Reset.HOOKED) do
    if not H.has(reg, name, Reset.OWNER) then missing = true end
  end
  if missing or state.hookReg ~= reg then
    H.sync(reg, g, Reset.OWNER, Reset.hookSpecs(state, g, getGame))
    state.hookReg = reg
  else
    H.ensure(reg, g)
  end
end

local function currentRoom(g)
  local run = g.CurrentRun
  return type(run) == "table" and type(run.CurrentRoom) == "table" and run.CurrentRoom or nil
end

-- Saves the entry checkpoint of the current room under name. Phase cleared
-- when the room's encounter has completed, start otherwise.
function Reset.save(state, g, name)
  if type(name) ~= "string" or not name:match(Reset.NAME) or name == "safe" or name == "new" then return nil, "bad checkpoint name" end
  local entry = state.entry
  -- In the hub: its entry is the save of the death or of the hub door that
  -- loaded it (KillHero / DeathAreaSwitchRoom RequestSave, or reset new).
  local hubRoom = g.CurrentHubRoom
  if type(hubRoom) == "table" then
    if not entry or entry.map ~= hubRoom.Name then
      return nil, "no entry checkpoint for " .. tostring(hubRoom.Name) .. " (enter it by a death, a hub door or reset new)"
    end
    local checkpoint = { map = entry.map, run = entry.run, gameState = entry.gameState, seed = entry.seed,
      heroes = entry.heroes, hub = entry.hub, phase = "hub", serial = entry.serial }
    state.checkpoints[name] = checkpoint
    return "hub", nil, Reset.store(state, name, checkpoint)
  end
  local room = currentRoom(g)
  if not room then return nil, "no current room" end
  if not entry or entry.map ~= room.Name then
    return nil, "no entry checkpoint for " .. tostring(room.Name) .. " (enter it with dual enter or a door)"
  end
  local encounter = type(room.Encounter) == "table" and room.Encounter or {}
  local phase = encounter.Completed and "cleared" or "start"
  if room.ExitsUnlocked then return nil, "exits already unlocked; save before the reward is taken" end
  local checkpoint = { map = entry.map, run = entry.run, gameState = entry.gameState, seed = entry.seed,
    heroes = entry.heroes, phase = phase, serial = entry.serial }
  state.checkpoints[name] = checkpoint
  return phase, nil, Reset.store(state, name, checkpoint)
end

-- Writes a checkpoint through state.store ({ encode, decode, write, read });
-- returns "file", "memory" (no store) or "failed:<why>".
-- Guest seat heroes are keyed by roster slot tables (a session object): in
-- the file they are keyed by seat number and mapped back to the slots of the
-- session that reads the file (store.slots() -> seat -> slot table).
function Reset.store(state, name, checkpoint)
  local store = state.store
  if not store then return "memory" end
  local onDisk = {}
  for k, v in pairs(checkpoint) do if k ~= "heroes" then onDisk[k] = v end end
  if checkpoint.heroes then
    onDisk.heroesBySeat = {}
    for seat, slot in pairs(store.slots and store.slots() or {}) do
      if checkpoint.heroes[slot] then onDisk.heroesBySeat[seat] = checkpoint.heroes[slot] end
    end
  end
  local ok, text, skipped = pcall(store.encode, onDisk)
  if not ok then return "failed:" .. tostring(text) end
  local written, err = store.write(name, text)
  if not written then return "failed:" .. tostring(err) end
  return "file", skipped
end

-- The named checkpoint from memory, else from its file (state.store).
function Reset.lookup(state, name)
  local checkpoint = state.checkpoints[name]
  if checkpoint or not state.store then return checkpoint end
  local text = state.store.read(name)
  if not text then return nil end
  local value, err = state.store.decode(text)
  if type(value) ~= "table" or type(value.run) ~= "table" or type(value.gameState) ~= "table" or type(value.map) ~= "string" then
    return nil, "checkpoint file " .. name .. " unreadable: " .. tostring(err)
  end
  if value.heroesBySeat then
    local slots = state.store.slots and state.store.slots() or {}
    value.heroes = {}
    for seat, hero in pairs(value.heroesBySeat) do
      if slots[seat] then value.heroes[slots[seat]] = hero end
    end
    value.heroesBySeat = nil
  end
  value.loaded = true
  state.checkpoints[name] = value
  return value
end

-- Starts a reset; target is "safe", "new" (opts.map, opts.writes, opts.preset
-- for the status) or a checkpoint name. game: the H2T Game.
function Reset.request(state, g, game, target, id, now, opts)
  opts = opts or {}
  if state.request and not state.request.finished then return nil, "reset " .. state.request.id .. " in progress" end
  local checkpoint, map, writes = nil, Reset.SAFE, nil
  local hub
  if target == "new" then
    local ok, kind = Reset.checkMap(g, opts.map, state.Hub)
    if not ok then return nil, kind end
    map, writes = opts.map, opts.writes
    if kind == "hub" then
      local night = opts.night or state.Hub.DEFAULT_NIGHT
      local okNight, why = Reset.checkMap(g, night)
      if type(g.HubRoomData) == "table" and g.HubRoomData[night] ~= nil then okNight, why = nil, "a night ends in a RoomData room, not a hub map" end
      if not okNight then return nil, "night room " .. tostring(night) .. ": " .. tostring(why) end
      hub = { target = map, night = night, cleared = opts.cleared == true }
    elseif opts.night or opts.cleared then
      return nil, "night= and cleared are options of a hub target (reset new Hub_Main|Hub_PreRun)"
    end
    if writes and #writes > 0 then
      -- Rejected before anything loads: the same transaction on a fresh state.
      if not state.State then return nil, "no state module for preset writes" end
      local valid, errors = state.State.validate(writes, state.State.env(g).data)
      if not valid then return nil, "preset rejected: " .. table.concat(errors, "; ") end
    end
  elseif target ~= "safe" then
    local err
    checkpoint, err = Reset.lookup(state, target)
    if not checkpoint then return nil, err or ("no checkpoint " .. tostring(target)) end
    map = checkpoint.map
  end
  if type(g.LoadMap) ~= "function" or type(g.thread) ~= "function" then return nil, "stock LoadMap unavailable" end
  local room = currentRoom(g)
  -- reset new and reset safe (= reset new F_Reprieve01) walk the night to their map (Night.forNew):
  -- every CLI-built pre-state is a stock night (doorfid part 2).
  state.pending = checkpoint and { kind = "checkpoint", checkpoint = checkpoint }
    or { kind = "new", writes = writes, map = hub and hub.night or map, hub = hub }
  state.request = { id = id, target = target, map = map, phase = checkpoint and checkpoint.phase or "start",
    from = room and room.Name or "none", at = now, stage = "loading", preset = opts.preset,
    writes = writes and #writes or 0, fromFile = checkpoint and checkpoint.loaded or nil,
    night = hub and hub.night or nil, isHub = hub ~= nil or (checkpoint ~= nil and checkpoint.phase == "hub") or nil }
  -- Per-run H2T state that a new run would otherwise inherit.
  if type(game) == "table" then
    game.killAllRequest = nil
    game.roomSync = nil
    -- D039 exit vote: Game:ExitVoteState creates a fresh ExitVote.new() on next use.
    game.exitVote = nil
  end
  g.thread(g.LoadMap, { Name = map })
  return state.request
end

local function encounterDone(g)
  local room = currentRoom(g)
  local encounter = room and type(room.Encounter) == "table" and room.Encounter
  return encounter and encounter.Completed == true or false
end

-- Every authority step: snapshot = the player snapshot of this step, now =
-- the server clock (the room-entry barrier's clock).
function Reset.update(state, g, game, snapshot, now)
  local request = state.request
  if not request or request.finished then return end
  local room = snapshot and snapshot.room
  local function finish(stage, reason)
    request.stage, request.finished, request.reason = stage, true, reason
    request.ms = math.floor((now - request.at) * 1000 + 0.5)
    if stage == "ready" then state.done = state.done + 1 end
  end
  if now - request.at > 120 then return finish("failed", "timeout in " .. request.stage) end
  if request.failure then return finish("failed", request.failure) end
  if request.stage == "loading" then
    if not request.applied then return end
    -- Preset writes: both phases ran in the stock StartNewRun of this load.
    if request.writes > 0 and request.written == nil then return end
    -- A hub has no StartRoom and no barrier: ready once the hub's hero setup
    -- is observed (the snapshot reads the hub room only then, Game:LoadedRoom).
    if request.isHub then
      local hub = g.CurrentHubRoom
      if room and room.name == request.map and type(hub) == "table" and hub.Name == request.map then
        request.roomId = room.id
        return finish("ready")
      end
      return
    end
    -- The stock StartRoom of the new room was held by the room-entry barrier
    -- (D036) after this request and has been released.
    local sync = type(game) == "table" and game.roomSync
    local released = sync and type(sync.startedAt) == "number" and sync.startedAt >= request.at and sync.phase ~= "waiting"
    if room and room.name == request.map and not room.leaving and released then
      request.roomId, request.timedOut = room.id, sync.timedOut == true
      -- Traits the walked night's encounters gave (the surface curse), now that the hero exists.
      if request.nightTraits and state.Night then
        local ok, granted = pcall(state.Night.grantTraits, g, request.nightTraits)
        request.granted = ok and table.concat(granted, "+") or ("error:" .. tostring(granted))
        request.nightTraits = nil
      end
      if request.phase == "cleared" then request.stage = "clearing" else return finish("ready") end
    end
    return
  end
  if request.stage == "clearing" then
    if not room or room.id ~= request.roomId then return finish("failed", "room changed while clearing") end
    if encounterDone(g) and room.rewards and #room.rewards > 0 then
      if room.exitsUnlocked then return finish("failed", "exits unlocked before the reward was taken") end
      return finish("ready")
    end
    -- After the last wave the stock encounter end spawns the reward: wait.
    if not encounterDone(g) and now >= (request.nextKill or 0) and type(game) == "table" and type(game.KillAll) == "function" then
      request.nextKill = now + 0.5
      local receipt = game.KillAllReceipt and game:KillAllReceipt()
      if not receipt or receipt.pending == 0 then
        local ok = pcall(game.KillAll, game)
        if ok then request.kills = (request.kills or 0) + 1 end
      end
    end
  end
end

function Reset.line(state)
  local r = state.request
  local names = {}
  for name, cp in pairs(state.checkpoints) do names[#names + 1] = name .. ":" .. cp.map .. ":" .. cp.phase end
  table.sort(names)
  local base = ("checkpoints=%s entry=%s captures=%d resets=%d error=%s"):format(
    #names > 0 and table.concat(names, ",") or "none", state.entry and state.entry.map or "none",
    state.captures, state.done, state.error and state.error:gsub("%s", "_"):sub(1, 120) or "none")
  if not r then return "idle " .. base end
  return ("%s id=%s target=%s map=%s phase=%s from=%s ms=%s kills=%d reason=%s %s"):format(r.stage, tostring(r.id),
    r.target, r.map, r.phase, r.from, r.ms and tostring(r.ms) or "-", r.kills or 0,
    r.reason and r.reason:gsub("%s", "_"):sub(1, 400) or "none", base) .. (r.timedOut and " barrierTimedOut=true" or "")
    .. (r.preset and (" preset=" .. r.preset) or "") .. (r.writes > 0 and (" writes=" .. r.writes .. " written=" .. tostring(r.written)) or "")
    .. (r.fromFile and " fromFile=true" or "") .. (r.derived and (" derived=" .. r.derived:gsub("%s", ",")) or "")
    .. ((r.granted and r.granted ~= "") and (" granted=" .. r.granted) or "")
    .. (r.night and (" night=" .. r.night) or "") .. (r.hub and (" hub=" .. r.hub) or "")
end

return Reset
