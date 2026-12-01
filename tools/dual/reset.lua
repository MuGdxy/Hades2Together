-- Test-only reset and checkpoints for the dual authority (tools/dual,
-- docs/dual-instance.md). prepare.ps1 / dual reload copy this file into the
-- authority's staged plugin as dual_reset.lua; authority-probe.lua drives it.
-- Never part of src/ (D029).
--
-- Both resets end in the stock map load (Main.lua LoadMap -> RoomLogic.lua
-- OnPreThingCreation -> OnAnyLoad -> StartRoom), the same path the game takes
-- at boot and when it resumes a checkpoint:
--   safe     GameState and CurrentRun become nil at the first statement of
--            OnPreThingCreation (RandomInit), so the stock handler runs
--            StartNewGame(map) -> StartNewRun exactly as for /DirectLoad.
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
-- Status: Reset.line; the probe writes it to dual-reset-status.txt.

local Reset = { SAFE = "F_Reprieve01", NAME = "^[%w_]+$" }

function Reset.new()
  return { checkpoints = {}, entry = nil, request = nil, pending = nil, done = 0, captures = 0 }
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
    heroes = seatHeroes(game, g.CurrentRun), serial = state.captures }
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
  else
    local cp = pending.checkpoint
    g.GameState, g.CurrentRun = Reset.copy(cp.gameState), Reset.copy(cp.run)
    if type(seeds) == "table" then seeds[1] = cp.seed end
    local s = type(game) == "table" and game.seatContext
    if type(s) == "table" then
      local byKey = {}
      for key, hero in pairs(cp.heroes or {}) do byKey[key] = Reset.copy(hero) end
      s.heroes = cp.heroes and { run = g.CurrentRun, byKey = byKey, fresh = setmetatable({}, { __mode = "k" }) } or nil
    end
  end
  if state.request then state.request.applied = true end
end

-- Wraps RequestSave and RandomInit once each; a wrapper calls the newest
-- module (state.module), so a reload changes behaviour without a new wrapper.
function Reset.install(state, g, getGame)
  state.module = Reset
  if type(g.RequestSave) == "function" and g.RequestSave ~= state.saveWrapper then
    local original = g.RequestSave
    state.saveWrapper = function(args, ...)
      if type(args) == "table" and args.StartNextMap then
        local ok, err = pcall(state.module.capture, state, g, getGame(), args.StartNextMap)
        if not ok then state.error = tostring(err) end
      end
      return original(args, ...)
    end
    g.RequestSave = state.saveWrapper
  end
  if type(g.RandomInit) == "function" and g.RandomInit ~= state.randomWrapper then
    local original = g.RandomInit
    state.randomWrapper = function(...)
      if state.pending and select("#", ...) == 0 then
        local ok, err = pcall(state.module.apply, state, g, getGame())
        if not ok then state.error = tostring(err) end
      end
      return original(...)
    end
    g.RandomInit = state.randomWrapper
  end
end

local function currentRoom(g)
  local run = g.CurrentRun
  return type(run) == "table" and type(run.CurrentRoom) == "table" and run.CurrentRoom or nil
end

-- Saves the entry checkpoint of the current room under name. Phase cleared
-- when the room's encounter has completed, start otherwise.
function Reset.save(state, g, name)
  if type(name) ~= "string" or not name:match(Reset.NAME) or name == "safe" then return nil, "bad checkpoint name" end
  local room = currentRoom(g)
  local entry = state.entry
  if not room then return nil, "no current room" end
  if not entry or entry.map ~= room.Name then
    return nil, "no entry checkpoint for " .. tostring(room.Name) .. " (enter it with dual enter or a door)"
  end
  local encounter = type(room.Encounter) == "table" and room.Encounter or {}
  local phase = encounter.Completed and "cleared" or "start"
  if room.ExitsUnlocked then return nil, "exits already unlocked; save before the reward is taken" end
  state.checkpoints[name] = { map = entry.map, run = entry.run, gameState = entry.gameState, seed = entry.seed,
    heroes = entry.heroes, phase = phase, serial = entry.serial }
  return phase
end

-- Starts a reset; target is "safe" or a checkpoint name. game: the H2T Game.
function Reset.request(state, g, game, target, id, now)
  if state.request and not state.request.finished then return nil, "reset " .. state.request.id .. " in progress" end
  local checkpoint
  if target ~= "safe" then
    checkpoint = state.checkpoints[target]
    if not checkpoint then return nil, "no checkpoint " .. tostring(target) end
  end
  if type(g.LoadMap) ~= "function" or type(g.thread) ~= "function" then return nil, "stock LoadMap unavailable" end
  local room = currentRoom(g)
  local map = checkpoint and checkpoint.map or Reset.SAFE
  state.pending = checkpoint and { kind = "checkpoint", checkpoint = checkpoint } or { kind = "new" }
  state.request = { id = id, target = target, map = map, phase = checkpoint and checkpoint.phase or "start",
    from = room and room.Name or "none", at = now, stage = "loading" }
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
  if request.stage == "loading" then
    if not request.applied then return end
    -- The stock StartRoom of the new room was held by the room-entry barrier
    -- (D036) after this request and has been released.
    local sync = type(game) == "table" and game.roomSync
    local released = sync and type(sync.startedAt) == "number" and sync.startedAt >= request.at and sync.phase ~= "waiting"
    if room and room.name == request.map and not room.leaving and released then
      request.roomId, request.timedOut = room.id, sync.timedOut == true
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
    r.reason and r.reason:gsub("%s", "_") or "none", base) .. (r.timedOut and " barrierTimedOut=true" or "")
end

return Reset
