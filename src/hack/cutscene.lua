-- Locking cutscene / presentation global synchronization barrier (D093 + D093
-- addendum), authority wiring. Part of the Game class (hack/game.lua).
--
-- D122 closed-source engine necessity: Hades II exposes no native cutscene
-- synchronization barrier or coroutine pause hook; wrapping stock presentation
-- entries on the authority is the minimal engine bridge required to hold combat
-- until every online seat finishes or skips a full-screen cutscene.
--
-- Whenever a locking cutscene/presentation finishes its authority-side logic
-- (BossIntro, guardian phase transitions, or an explicit `cutscene start`), the
-- authority holds combat until every online seat reports "done" or "skipped"
-- (or offline exemption D080 / timeout guard D079 releases it):
--   - All seats' inputs are blocked via Game:SeatInputBlock ("cutsceneBarrier")
--     and engine AddInputBlock("H2TCutsceneBarrier").
--   - All seat heroes are marked invulnerable ("H2TCutsceneBarrier").
--   - All active enemies, room weapons, summons, and projectiles are frozen
--     (ElapsedTimeMultiplier = 0, Stop/Halt) and SetupAI/DoAttack/AIWait pause
--     on H2TCutsceneBarrierDone until release, then cleanly restored.

local okCfg, Config = pcall(import, "config.lua")
Config = (okCfg and type(Config) == "table") and Config or nil
local Cutscene = import("authority/cutscene.lua")
local Messages = import("protocol/messages.lua")
local Session = import("protocol/session.lua")
local MpApi = import("gameplay/mp_api.lua")
local Fallback = MpApi.Fallback
local Util = import("hack/game_util.lua")
local roomInstance = Util.roomInstance

local Part = { methods = {} }
local Game = Part.methods

local function cutsceneWaitPollSec()
  if type(Config) == "table" and type(Config.resolve) == "function" then
    local val = Config.resolve(type(config) == "table" and config or nil, "cutsceneWaitPollSec")
    if type(val) == "number" and val > 0 then return val end
  end
  local spec = type(Config) == "table" and type(Config.SCHEMA) == "table" and Config.SCHEMA.cutsceneWaitPollSec
  return type(spec) == "table" and spec.default or nil
end

Part.BLOCK_NAME = "H2TCutsceneBarrier"
Part.NOTIFY_DONE = "H2TCutsceneBarrierDone"
Part.WAIT_POLL_SEC = cutsceneWaitPollSec()

-- Fallback Class C locking cutscene entries used when retail EnemyData is
-- absent (stubbed tests). Live game dynamically derives phase transitions
-- from EnemyData via Part.resolveAutoCutscenes(g) (Bucket C).
Part.AUTO_CUTSCENES = {
  BossIntro = "BossIntro",
  ChronosPhaseTransition = "PhaseTransition",
  TyphonFakeDeathTransition = "PhaseTransition",
  TyphonHeadStageTransition = "PhaseTransition",
  TyphonHeadStageTransitionEM = "PhaseTransition",
  ZagreusDeathDefiancePresentation = "PhaseTransition",
}

-- Dynamically derives boss phase transition cutscene hooks from retail
-- EnemyData (AIStages TransitionFunction + StageTransition/StageTransitionEM
-- events), merged with BossIntro and Part.AUTO_CUTSCENES fallback.
function Part.resolveAutoCutscenes(g)
  local out = {}
  for name, kind in pairs(Part.AUTO_CUTSCENES) do out[name] = kind end
  local enemyData = type(g) == "table" and rawget(g, "EnemyData")
  if type(enemyData) ~= "table" or next(enemyData) == nil then
    return out
  end
  local function scanEvents(events)
    if type(events) ~= "table" then return end
    for i = 1, #events do
      local ev = rawget(events, i)
      local fn = type(ev) == "table" and rawget(ev, "FunctionName")
      if type(fn) == "string"
        and (fn:match("StageTransition$") or fn:match("StageTransitionEM$")) then
        out[fn] = out[fn] or "PhaseTransition"
      end
    end
  end
  for _, data in pairs(enemyData) do
    if type(data) == "table" then
      local stages = rawget(data, "AIStages")
      if type(stages) == "table" then
        for i = 1, #stages do
          local stage = rawget(stages, i)
          if type(stage) == "table" then
            local trans = rawget(stage, "TransitionFunction")
            if type(trans) == "string" and trans ~= "" then
              out[trans] = out[trans] or "PhaseTransition"
            end
            scanEvents(rawget(stage, "ThreadedEvents"))
            scanEvents(rawget(stage, "UnthreadedEvents"))
          end
        end
      end
    end
  end
  return out
end

local function validName(v)
  return Messages.validResourceName(v) and v or nil
end

local function findInterstitialCue(g, data, args)
  if type(data) ~= "table" then return nil end
  local cue = {
    op = "interstitial",
    allowSkip = (type(args) == "table" and args.AllowSkip == false) and false or true,
    ignoreFrames = (type(args) == "table" and args.IgnoreAltAspectRatioFrames == true) or nil,
  }
  local kind = "Interstitial"
  if type(g.RunIntroData) == "table" then
    for i, entry in ipairs(g.RunIntroData) do
      if entry == data or (type(entry) == "table" and entry.Header ~= nil and entry.Header == data.Header) then
        cue.tbl, cue.idx = "RunIntroData", i
        cue.key = validName(entry.Header or data.Header)
        kind = "RunIntro"
        break
      end
    end
  end
  if not cue.tbl and type(g.GameOutroData) == "table" then
    local byName = validName(data.Name)
    if byName and g.GameOutroData[byName] ~= nil then
      cue.tbl, cue.key, kind = "GameOutroData", byName, "GameOutro"
    else
      for k, entry in pairs(g.GameOutroData) do
        if entry == data and validName(k) then
          cue.tbl, cue.key, kind = "GameOutroData", k, "GameOutro"
          break
        end
      end
    end
  end
  if not cue.tbl and type(g.QuestData) == "table" then
    for k, entry in pairs(g.QuestData) do
      if type(entry) == "table" and entry.InterstitialData == data and validName(k) then
        cue.tbl, cue.key = "QuestData", k
        break
      end
    end
  end
  local est = (type(data.TextDelay) == "number" and data.TextDelay or 2.2)
    + (type(data.FadeOutWait) == "number" and data.FadeOutWait or 5.0)
    + (type(data.BackgroundAlphaFadeDuration) == "number" and data.BackgroundAlphaFadeDuration or 0.25)
    + 6.0
  return cue, kind, math.ceil(est + 30)
end

local function findDeathCue(g, currentRun)
  local run = type(currentRun) == "table" and currentRun or (type(g.CurrentRun) == "table" and g.CurrentRun or nil)
  local room = run and type(run.CurrentRoom) == "table" and run.CurrentRoom or nil
  local enc = room and type(room.Encounter) == "table" and room.Encounter or nil
  local gs = type(g.GameState) == "table" and g.GameState or nil
  local cue = {
    op = "death",
    allowSkip = true,
    cleared = run and run.Cleared == true or nil,
    trueEnding = gs and gs.ReachedTrueEnding == true or nil,
    bountyCleared = run and run.BountyCleared == true or nil,
    activeBounty = run and validName(run.ActiveBounty) or nil,
    dreamRun = run and run.IsDreamRun == true or nil,
    roomSet = room and validName(room.RoomSetName) or nil,
    encounter = enc and validName(enc.Name) or nil,
  }
  return cue, "DeathPresentation", 60
end

local function findHubRespawnCue(g, op, kind)
  local firstPlay
  if op == "hub_respawn" and type(g.GetCompletedRuns) == "function" then
    local ok, runs = pcall(g.GetCompletedRuns)
    if ok and type(runs) == "number" then firstPlay = runs < 1 end
  end
  local load = type(g.SessionState) == "table" and type(g.SessionState.MapLoads) == "number" and g.SessionState.MapLoads or nil
  return {
    op = op,
    allowSkip = true,
    firstPlay = firstPlay,
    load = load,
  }, kind, 60
end

local function findBiomeMapCue(g, source, args)
  local roomName = validName(type(source) == "table" and source.Name or nil)
    or validName(type(g.CurrentRun) == "table" and type(g.CurrentRun.CurrentRoom) == "table" and g.CurrentRun.CurrentRoom.Name or nil)
  local cue = {
    op = "biome_map",
    allowSkip = true,
    biomeStart = type(args) == "table" and validName(args.BiomeStart) or nil,
    biomeEnd = type(args) == "table" and validName(args.BiomeEnd) or nil,
  }
  if roomName and type(g.RoomData) == "table" and type(g.RoomData[roomName]) == "table" then
    local events = g.RoomData[roomName].LeavePostPresentationEvents
    if type(events) == "table" then
      for i, ev in ipairs(events) do
        if type(ev) == "table" and ev.FunctionName == "BiomeMapPresentation" then
          cue.tbl, cue.key, cue.idx = "RoomData", roomName, i
          break
        end
      end
    end
  end
  return cue, "BiomeMap", 60
end

-- Retail major full-screen / return-to-hub cutscenes (D095): open the D093
-- barrier and emit a compact cue AT START so guests replay the stock cutscene
-- in parallel, then hold until every online seat reports done or skipped.
Part.MAJOR_CUTSCENES = {
  RunInterstitialPresentation = function(_, g, data, args)
    return findInterstitialCue(g, data, args)
  end,
  DeathPresentation = function(_, g, currentRun)
    return findDeathCue(g, currentRun)
  end,
  StartDeathLoopPresentation = function(_, g)
    return findHubRespawnCue(g, "hub_respawn", "HubRespawn")
  end,
  HubPostCreditsStartPresentation = function(_, g)
    return findHubRespawnCue(g, "hub_post_credits", "HubPostCredits")
  end,
  BiomeMapPresentation = function(_, g, source, args)
    return findBiomeMapCue(g, source, args)
  end,
  DeathAreaRestorationIllustrationPresentation = function()
    return { op = "restoration_illustration", allowSkip = true }, "RestorationIllustration", 90
  end,
  Flashback03MemoryPresentation = function()
    return { op = "flashback_memory", allowSkip = true }, "FlashbackMemory", 120
  end,
  ShowMemorySequence = function()
    return { op = "flashback_memory", allowSkip = true }, "FlashbackMemory", 120
  end,
}

local function cutsceneClock(self)
  return self.roomSyncClock and self.roomSyncClock() or os.clock()
end

local function cutsceneTimeout(override, minDefault)
  if type(override) == "number" and override == override and override > 0 and override < math.huge then
    return override
  end
  local cfg = config and config.cutsceneTimeout
  local base = Cutscene.timeout(cfg)
  if type(minDefault) == "number" and minDefault > base and base >= Cutscene.TIMEOUT then
    return minDefault
  end
  return base
end

local function currentInst(self)
  local g = rom and rom.game
  if type(g) ~= "table" then return nil end
  local room = self:ActiveRoom(g)
  local load = room and self:LoadedRoom(room)
  return load and roomInstance(self, load) or nil
end

local function notifyDone(g, id)
  if type(g) ~= "table" or type(g.notifyExistingWaiters) ~= "function" then return end
  pcall(g.notifyExistingWaiters, Part.NOTIFY_DONE)
  if id ~= nil then
    pcall(g.notifyExistingWaiters, Part.NOTIFY_DONE .. "#" .. tostring(id))
  end
end

function Game:CutsceneState()
  self.cutsceneBarrier = self.cutsceneBarrier or Cutscene.new()
  return self.cutsceneBarrier
end

function Game:CutsceneBarrierActive()
  local st = self.cutsceneBarrier
  return st ~= nil and st.active == true
end

-- Used by Game:SeatInputBlock(seat): every seat is stopped while active.
function Game:CutsceneBarrierBlocks(seat)
  if not self:CutsceneBarrierActive() then return false end
  return true
end

local function isEnemyUnit(self, unit)
  if type(unit) ~= "table" or type(unit.ObjectId) ~= "number" or unit.ObjectId <= 0 then return false end
  if unit.IsDead then return false end
  if unit.OnUsedFunctionName == "UseNPC" then return false end
  if type(self.SeatOfHero) == "function" and self:SeatOfHero(unit) ~= nil then return false end
  return true
end

-- Applies (and refreshes for newly spawned enemies / bound heroes) world lock:
-- enemy freeze, projectile freeze, hero invulnerability, timer & engine input block.
local function applyWorldLock(self)
  local g = rom and rom.game
  if type(g) ~= "table" then return end
  local lock = self.cutsceneLock
  if not lock then
    lock = { active = true, enemies = {}, heroes = {}, groupFrozen = false, inputBlock = false, timerBlock = false }
    self.cutsceneLock = lock
  end

  if not lock.inputBlock and type(g.AddInputBlock) == "function" then
    -- Route through seat_block (B13) as an all-seats entry instead of bypassing
    -- seat_block with raw engine hooks.
    if type(self.SeatBlockNamedEntry) == "function" then
      pcall(self.SeatBlockNamedEntry, self, Part.BLOCK_NAME, g.AddInputBlock, { Name = Part.BLOCK_NAME })
    else
      pcall(g.AddInputBlock, { Name = Part.BLOCK_NAME })
    end
    lock.inputBlock = true
  end

  if not lock.timerBlock and type(g.AddTimerBlock) == "function" and type(g.CurrentRun) == "table" then
    pcall(g.AddTimerBlock, g.CurrentRun, Part.BLOCK_NAME)
    lock.timerBlock = true
  end

  -- Freeze enemy/weapon/summon teams & projectiles once per barrier.
  if not lock.groupFrozen and type(g.SetThingProperty) == "function" then
    pcall(g.SetThingProperty, { Property = "ElapsedTimeMultiplier", Value = 0.0, DataValue = false,
      ValueChangeType = "Absolute", DestinationNames = { "EnemyTeam", "RoomWeapon", "Summons" } })
    pcall(g.SetThingProperty, { Property = "ElapsedTimeMultiplier", Value = 0.0, DataValue = false,
      ValueChangeType = "Absolute", AllProjectiles = true })
    lock.groupFrozen = true
  end

  -- Freeze every active enemy individually and halt ongoing movement.
  for id, enemy in pairs(type(g.ActiveEnemies) == "table" and g.ActiveEnemies or {}) do
    if isEnemyUnit(self, enemy) and not lock.enemies[id] then
      lock.enemies[id] = { unit = enemy, speed = type(enemy.SpeedMultiplier) == "number" and enemy.SpeedMultiplier or 1.0 }
      if type(g.Stop) == "function" then pcall(g.Stop, { Id = id }) end
      if type(g.Halt) == "function" then pcall(g.Halt, { Id = id }) end
      if type(g.SetThingProperty) == "function" then
        pcall(g.SetThingProperty, { Property = "ElapsedTimeMultiplier", Value = 0.0, DataValue = false,
          ValueChangeType = "Absolute", DestinationId = id })
      end
    end
  end

  -- Make every seat hero (stock + guest units) invulnerable while barrier holds.
  local function protect(hero)
    if type(hero) ~= "table" or type(hero.ObjectId) ~= "number" or hero.ObjectId <= 0 then return end
    if lock.heroes[hero.ObjectId] then return end
    hero.InvulnerableFlags = type(hero.InvulnerableFlags) == "table" and hero.InvulnerableFlags or {}
    hero.InvulnerableFlags[Part.BLOCK_NAME] = true
    if type(g.SetInvulnerable) == "function" then pcall(g.SetInvulnerable, { Id = hero.ObjectId }) end
    lock.heroes[hero.ObjectId] = hero
  end
  if type(self.StockHero) == "function" then protect(self:StockHero()) end
  for seat in pairs(self.session and self.session.slots or {}) do
    if type(self.SeatHero) == "function" then protect(self:SeatHero(seat)) end
  end
end

-- Cleanly restores enemies, projectiles, hero vulnerability, timer and input blocks.
local function releaseWorldLock(self, releasedId)
  local g = rom and rom.game
  local lock = self.cutsceneLock
  self.cutsceneLock = nil
  if type(g) == "table" and lock then
    if type(g.SetThingProperty) == "function" then
      for id, entry in pairs(lock.enemies or {}) do
        local exists = type(g.IdExists) ~= "function" or (select(2, pcall(g.IdExists, { Id = id })) == true)
        if exists then
          local mul = entry.speed or 1.0
          if type(g.GetGameplayElapsedTimeMultiplier) == "function" then
            local ok, gm = pcall(g.GetGameplayElapsedTimeMultiplier, id)
            if ok and type(gm) == "number" and gm > 0 then mul = mul * gm end
          end
          pcall(g.SetThingProperty, { Property = "ElapsedTimeMultiplier", Value = mul, DataValue = false,
            ValueChangeType = "Absolute", DestinationId = id })
        end
      end
      if lock.groupFrozen then
        pcall(g.SetThingProperty, { Property = "ElapsedTimeMultiplier", Value = 1.0, DataValue = false,
          ValueChangeType = "Absolute", DestinationNames = { "EnemyTeam", "RoomWeapon", "Summons" } })
        pcall(g.SetThingProperty, { Property = "ElapsedTimeMultiplier", Value = 1.0, DataValue = false,
          ValueChangeType = "Absolute", AllProjectiles = true })
      end
    end

    for id, hero in pairs(lock.heroes or {}) do
      if type(hero.InvulnerableFlags) == "table" then
        hero.InvulnerableFlags[Part.BLOCK_NAME] = nil
        if next(hero.InvulnerableFlags) == nil and type(g.SetVulnerable) == "function" then
          local exists = type(g.IdExists) ~= "function" or (select(2, pcall(g.IdExists, { Id = id })) == true)
          if exists then pcall(g.SetVulnerable, { Id = id }) end
        end
      end
    end

    if lock.timerBlock and type(g.RemoveTimerBlock) == "function" and type(g.CurrentRun) == "table" then
      pcall(g.RemoveTimerBlock, g.CurrentRun, Part.BLOCK_NAME)
    end

    if lock.inputBlock and type(g.RemoveInputBlock) == "function" then
      if type(self.SeatBlockNamedEntry) == "function" then
        pcall(self.SeatBlockNamedEntry, self, Part.BLOCK_NAME, g.RemoveInputBlock, { Name = Part.BLOCK_NAME })
      else
        pcall(g.RemoveInputBlock, { Name = Part.BLOCK_NAME })
      end
    end
  end
  notifyDone(g, releasedId)
end

local function finishIfReleased(self, st, wasActive, prevId)
  if wasActive and not st.active then
    releaseWorldLock(self, prevId)
    if rom and rom.log and rom.log.info then
      pcall(rom.log.info, "[H2T-cutscene] " .. Cutscene.line(st))
    end
  end
end

-- Starts a cutscene barrier (non-blocking; engages world lock immediately if active).
-- Optional `cue` (D095) tells guests which stock major cutscene to replay locally.
-- Returns id, active, reason.
function Game:StartCutsceneBarrier(kind, timeout, cue)
  if not self.session or not Session.isAuthority(self.session) then
    return nil, false, "requires local authority"
  end
  kind = kind or "StoryCutscene"
  if not Messages.validResourceName(kind) then
    return nil, false, "invalid cutscene kind"
  end
  if cue ~= nil and not Messages.validCutsceneCue(cue) then
    return nil, false, "invalid cutscene cue"
  end
  local st = self:CutsceneState()
  local wasActive, prevId = st.active, st.id
  if wasActive then
    releaseWorldLock(self, prevId)
  end
  local online = self:OnlineSeats()
  local id, active, reason = Cutscene.start(st, kind, online, cutsceneClock(self), cutsceneTimeout(timeout), currentInst(self), cue)
  if active then
    applyWorldLock(self)
    if rom and rom.log and rom.log.info then
      pcall(rom.log.info, "[H2T-cutscene] " .. Cutscene.line(st))
    end
  else
    notifyDone(rom and rom.game, id)
  end
  return id, active, reason
end

-- Waits inside a retail coroutine until barrier `id` releases.
function Game:WaitCutsceneBarrier(id)
  local g = rom and rom.game
  local co, main = coroutine.running()
  if not id or type(g) ~= "table" or type(g.wait) ~= "function" or not co or main then
    return nil
  end
  local st = self:CutsceneState()
  local useWaitUntil = type(g.waitUntil) == "function"
  st.waitMode = useWaitUntil and "event" or "poll_fallback"
  if not useWaitUntil and st.active and st.id == id then
    self.fallbacks = self.fallbacks or Fallback.newBucket()
    Fallback.record(self.fallbacks, "cutscene_barrier_wait_poll_fallback", "id=" .. tostring(id),
      rom and rom.log and rom.log.warning)
  end
  while st.active and st.id == id do
    if useWaitUntil then
      g.waitUntil(Part.NOTIFY_DONE .. "#" .. tostring(id))
    else
      g.wait(cutsceneWaitPollSec(), Part.BLOCK_NAME)
    end
  end
  return st.reason
end

-- Blocking hold inside a retail coroutine (BossIntro, phase transitions).
-- Solo / no online seats / no live player server: zero blocking.
function Game:HoldCutsceneBarrier(kind, timeout, cue)
  local g = rom and rom.game
  local co, main = coroutine.running()
  if not self.roomSyncClock or not self.session or not Session.isAuthority(self.session)
    or type(g) ~= "table" or type(g.wait) ~= "function" or not co or main then
    return nil
  end
  local id, active = self:StartCutsceneBarrier(kind, timeout, cue)
  if not active then return nil end
  return self:WaitCutsceneBarrier(id)
end

-- The one authority entry for a seat reporting cutscene done / skip (D037:
-- called by both Server on Messages.cutscene and CLI `cutscene done|skip`).
function Game:CutsceneReport(seat, id, op, now, source)
  local st = self:CutsceneState()
  local t = now or cutsceneClock(self)
  local wasActive, activeId = st.active, st.id
  local ok, status
  if id ~= nil and st.id ~= nil and id ~= st.id then
    st.counts = st.counts or {}
    st.counts.stale = (st.counts.stale or 0) + 1
    ok, status = false, "stale id"
  else
    ok, status = Cutscene.report(st, seat, op, t)
  end
  st.requests = st.requests or {}
  st.requests[seat] = {
    seat = seat, id = id or activeId, op = op, source = source or "cli",
    ok = ok == true, status = status, at = t,
    n = ((st.requests[seat] and st.requests[seat].n) or 0) + 1,
  }
  finishIfReleased(self, st, wasActive, activeId)
  return ok, status
end

-- Once per frame (Game:Step) and when Server has 0 peers: syncs D080 online
-- seats, enforces D079 timeout guard, refreshes world lock for late spawns.
function Game:UpdateCutsceneBarrier()
  local st = self.cutsceneBarrier
  if not st or not st.active then
    if self.cutsceneLock then releaseWorldLock(self, st and st.id) end
    return
  end
  local now = cutsceneClock(self)
  local activeId = st.id
  local inst = currentInst(self)
  if st.inst ~= nil and inst ~= nil and inst ~= st.inst then
    Cutscene.abandon(st, "abandoned", now)
    finishIfReleased(self, st, true, activeId)
    return
  end
  Cutscene.syncOnline(st, self:OnlineSeats(), now)
  if st.active then
    Cutscene.step(st, now)
  end
  if st.active then
    applyWorldLock(self)
  else
    finishIfReleased(self, st, true, activeId)
  end
end

-- Map load or Server:close releases any active barrier cleanly.
function Game:CutsceneAbandon(reason, now)
  local hadDepth = (self.cutsceneHoldingIntro or 0) > 0 or (self.cutsceneMajorDepth or 0) > 0
  self.cutsceneHoldingIntro = 0
  self.cutsceneIntroThreads = nil
  self.cutsceneMajorDepth = 0
  local st = self.cutsceneBarrier
  if not st or not st.active then
    if self.cutsceneLock then releaseWorldLock(self, st and st.id) end
    if hadDepth then notifyDone(rom and rom.game, st and st.id) end
    return false
  end
  local activeId = st.id
  Cutscene.abandon(st, reason or "abandoned", now or cutsceneClock(self))
  finishIfReleased(self, st, true, activeId)
  return true
end

function Game:CutsceneClosed(now)
  return self:CutsceneAbandon("server_closed", now)
end

-- snap2 room.cut (called from Game:ViewSnapshot in hack/actors.lua).
function Game:CutsceneView(inst)
  local st = self.cutsceneBarrier
  if not st or not st.active then return nil end
  return Cutscene.wire(st, cutsceneClock(self), inst)
end

-- Coroutine helper for SetupAI / DoAttack / AIWait: pauses AI while a locking
-- intro or cutscene barrier is active, wakes instantly on release.
-- Never pause the coroutine that is currently executing CutsceneAutoEntry itself
-- (e.g. TyphonHeadStageTransition calling SetupUnit -> SetupAI synchronously),
-- which would self-deadlock waiting for its own return.
local function waitBarrier(self, g, includeIntro)
  local co, main = coroutine.running()
  if not co or main or type(g) ~= "table" or type(g.wait) ~= "function" then return end
  if self.cutsceneIntroThreads and (self.cutsceneIntroThreads[co] or 0) > 0 then return end
  local useWaitUntil = type(g.waitUntil) == "function"
  local st = self.cutsceneBarrier
  if type(st) == "table" then st.aiWaitMode = useWaitUntil and "event" or "poll_fallback" end
  local recordedFallback = false
  while (includeIntro and (self.cutsceneHoldingIntro or 0) > 0) or self:CutsceneBarrierActive() do
    if useWaitUntil then
      g.waitUntil(Part.NOTIFY_DONE)
    else
      if not recordedFallback then
        recordedFallback = true
        self.fallbacks = self.fallbacks or Fallback.newBucket()
        Fallback.record(self.fallbacks, "cutscene_ai_wait_poll_fallback",
          "intro=" .. tostring(includeIntro == true), rom and rom.log and rom.log.warning)
      end
      g.wait(cutsceneWaitPollSec())
    end
  end
end

-- Wrapper for auto-hooked retail Class C cutscenes (BossIntro, phase transitions).
function Game:CutsceneAutoEntry(name, kind, nextFn, ...)
  local g = rom and rom.game
  if not (self.session and Session.isAuthority(self.session) and self.roomSyncClock) then
    return nextFn(...)
  end
  if name == "BossIntro" then
    local enc = type(g) == "table" and type(g.CurrentRun) == "table"
      and type(g.CurrentRun.CurrentRoom) == "table" and g.CurrentRun.CurrentRoom.Encounter
    if type(enc) == "table" and enc.SpawnsSkipped then
      return nextFn(...)
    end
  end
  local co, main = coroutine.running()
  if co and not main then
    self.cutsceneIntroThreads = self.cutsceneIntroThreads or setmetatable({}, { __mode = "k" })
    self.cutsceneIntroThreads[co] = (self.cutsceneIntroThreads[co] or 0) + 1
  end
  self.cutsceneHoldingIntro = (self.cutsceneHoldingIntro or 0) + 1
  local results = table.pack(pcall(nextFn, ...))
  self.cutsceneHoldingIntro = math.max(0, (self.cutsceneHoldingIntro or 1) - 1)
  if co and not main and self.cutsceneIntroThreads then
    local left = (self.cutsceneIntroThreads[co] or 1) - 1
    self.cutsceneIntroThreads[co] = left > 0 and left or nil
  end
  if not results[1] then
    if self.cutsceneHoldingIntro == 0 and not self:CutsceneBarrierActive() then
      notifyDone(g, nil)
    end
    error(results[2], 0)
  end
  if self.cutsceneHoldingIntro == 0 then
    local okHold, holdErr = pcall(self.HoldCutsceneBarrier, self, kind)
    if not okHold and rom and rom.log and rom.log.warning then
      pcall(rom.log.warning, "[H2T-cutscene] hold failed (" .. tostring(kind) .. "): " .. tostring(holdErr))
    end
    if not self:CutsceneBarrierActive() then
      notifyDone(g, nil)
    end
  end
  return table.unpack(results, 2, results.n)
end

-- Wrapper for major full-screen / return-to-hub cutscenes (D095): opens the
-- barrier and broadcasts `cue` BEFORE running the retail cutscene so guests
-- replay it locally in parallel, then waits until all online seats report done
-- or skipped before returning (e.g. before LoadMap / room exit). Nested calls
-- (ShowRunIntro -> RunInterstitialPresentation, Flashback03MemoryPresentation
-- -> ShowMemorySequence, DeathAreaRestorationPresentation -> Illustration) do
-- not open a second barrier.
function Game:CutsceneMajorEntry(name, buildCue, nextFn, ...)
  local g = rom and rom.game
  if not (self.session and Session.isAuthority(self.session) and self.roomSyncClock) then
    return nextFn(...)
  end
  if (self.cutsceneMajorDepth or 0) > 0 or self:CutsceneBarrierActive() then
    return nextFn(...)
  end
  local okCue, cue, kind, minTimeout = pcall(buildCue, self, g, ...)
  if not okCue or type(cue) ~= "table" then
    return nextFn(...)
  end
  local id, active = self:StartCutsceneBarrier(kind or name, cutsceneTimeout(nil, minTimeout), cue)
  self.cutsceneMajorDepth = (self.cutsceneMajorDepth or 0) + 1
  local results = table.pack(pcall(nextFn, ...))
  self.cutsceneMajorDepth = math.max(0, (self.cutsceneMajorDepth or 1) - 1)
  if not results[1] then
    if active and self.cutsceneBarrier and self.cutsceneBarrier.id == id then
      self:CutsceneAbandon("error")
    end
    error(results[2], 0)
  end
  if active then
    local okWait, waitErr = pcall(self.WaitCutsceneBarrier, self, id)
    if not okWait and rom and rom.log and rom.log.warning then
      pcall(rom.log.warning, "[H2T-cutscene] major wait failed (" .. tostring(name) .. "): " .. tostring(waitErr))
    end
  end
  return table.unpack(results, 2, results.n)
end

-- Registry hooks (owner "cutscene", priority 35 in hack/hooks.lua).
function Game:CutsceneHooks()
  local specs = {
    { "SetupAI", function(nextFn, enemy, ...)
      waitBarrier(self, rom and rom.game, true)
      return nextFn(enemy, ...)
    end },
    { "DoAttack", function(nextFn, enemy, ...)
      waitBarrier(self, rom and rom.game, false)
      return nextFn(enemy, ...)
    end },
    { "AIWait", function(nextFn, ...)
      local results = table.pack(nextFn(...))
      waitBarrier(self, rom and rom.game, false)
      return table.unpack(results, 1, results.n)
    end },
  }
  local autoCutscenes = Part.resolveAutoCutscenes(rom and rom.game)
  local names = {}
  for name in pairs(autoCutscenes) do names[#names + 1] = name end
  table.sort(names)
  for _, name in ipairs(names) do
    local kind = autoCutscenes[name]
    specs[#specs + 1] = { name, function(nextFn, ...)
      return self:CutsceneAutoEntry(name, kind, nextFn, ...)
    end }
  end
  local majorNames = {}
  for name in pairs(Part.MAJOR_CUTSCENES) do majorNames[#majorNames + 1] = name end
  table.sort(majorNames)
  for _, name in ipairs(majorNames) do
    local buildCue = Part.MAJOR_CUTSCENES[name]
    specs[#specs + 1] = { name, function(nextFn, ...)
      return self:CutsceneMajorEntry(name, buildCue, nextFn, ...)
    end }
  end
  return specs
end

function Game:CutsceneLines()
  local st = self.cutsceneBarrier
  local lock = self.cutsceneLock
  local frozen = 0
  for _ in pairs(lock and lock.enemies or {}) do frozen = frozen + 1 end
  local invuln = 0
  for _ in pairs(lock and lock.heroes or {}) do invuln = invuln + 1 end
  local lines = {
    Cutscene.line(st) .. (" locked=%s frozenEnemies=%d invulnHeroes=%d"):format(
      tostring(lock ~= nil and lock.active == true), frozen, invuln),
  }
  local requests = st and st.requests or {}
  local seats = {}
  for seat in pairs(requests) do seats[#seats + 1] = seat end
  table.sort(seats)
  for _, seat in ipairs(seats) do
    local r = requests[seat]
    lines[#lines + 1] = ("cutsceneRequest seat=%d n=%d id=%s op=%s source=%s ok=%s status=%s at=%.3f"):format(
      seat, r.n, tostring(r.id or "none"), tostring(r.op), tostring(r.source),
      tostring(r.ok), tostring(r.status or "none"):gsub("%s", "_"), r.at or 0)
  end
  return lines
end

-- Console: cutscene status | cutscene start [kind] [timeout] | cutscene done|skip <seat> [id] [req=<token>].
function Game:CutsceneCommand(words)
  local req = words[#words] and words[#words]:match("^req=([%w_%-]+)$")
  local n = req and #words - 1 or #words
  local tail = req and (" req=" .. req) or ""
  local verb = words[2]
  local function reply(head)
    local out = { head .. tail }
    for _, line in ipairs(self:CutsceneLines()) do out[#out + 1] = "  " .. line end
    return table.concat(out, "\n")
  end
  if verb == "status" and n == 2 then
    return reply("OK cutscene status")
  end
  if verb == "start" and n >= 2 and n <= 4 then
    local kind = n >= 3 and words[3] or "StoryCutscene"
    local timeout = n == 4 and tonumber(words[4]) or nil
    if n == 4 and (not timeout or timeout <= 0) then
      return "ERR cutscene start invalid timeout" .. tail
    end
    local id, active, reason = self:StartCutsceneBarrier(kind, timeout)
    if not id then return "ERR cutscene start " .. tostring(reason) .. tail end
    return reply(("OK cutscene start id=%d kind=%s active=%s"):format(id, kind, tostring(active)))
  end
  if (verb == "done" or verb == "skip") and (n == 3 or n == 4) then
    local seat = tonumber((words[3] or ""):match("^[1-9]%d*$") or "")
    local id = n == 4 and tonumber((words[4] or ""):match("^[1-9]%d*$") or "") or nil
    if not seat or (n == 4 and not id) then
      return "ERR usage: cutscene done|skip <seat> [id]" .. tail
    end
    if not (self.session and self.session.slots[seat]) then
      return "ERR cutscene " .. verb .. " seat=" .. seat .. " is not in the roster" .. tail
    end
    local ok, status = MpApi.authorityCall(self, "cutsceneBarrier", "report", seat, id, verb, nil, "cli")
    if not ok then
      return reply("ERR cutscene " .. verb .. " seat=" .. seat .. " " .. tostring(status))
    end
    return reply("OK cutscene " .. verb .. " seat=" .. seat .. " status=" .. tostring(status))
  end
  return "ERR usage: cutscene status | cutscene start [kind] [timeout] | cutscene done|skip <seat> [id]" .. tail
end

return Part
