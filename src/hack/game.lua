-- The authority's (and a play client's) binding to the live stock game. This
-- module assembles the Game class from its parts (audit A section 5): every
-- part returns { methods = {...} } and its methods become Game methods. The
-- state stays on the Game instance, so a hot reload (which imports every part
-- again) keeps it. This file keeps construction, Install, the per-update Step
-- and the map load notification (OnMap).

local SeatContext = import("hack/seat_context.lua")
local HubRoom = import("hack/hub_room.lua")
local WorldNight = import("hack/world_night.lua")
local Down = import("hack/down.lua")
local Session = import("protocol/session.lua")
local MpApi = import("gameplay/mp_api.lua")
local WorldView = import("hack/world_view.lua")
local PresExtract = import("core/pres_extract.lua")
local Util = import("hack/game_util.lua")
local trackRoom = import("hack/room_track.lua").trackRoom
local gameCall = Util.gameCall

assert(HubRoom.name == "Hub_Main" and type(HubRoom.observe) == "function" and type(HubRoom.isMap) == "function",
  "hack/hub_room.lua is incomplete")
assert(type(WorldNight.observe) == "function", "hack/world_night.lua is missing night observation")
for _, method in ipairs({ "active", "seats", "line", "kill", "killHero", "damage", "health",
  "heroSetup", "confirm", "update" }) do
  assert(type(Down[method]) == "function", "hack/down.lua is missing " .. method)
end

local Game = {}
Game.STATE_SCHEMA = 3 -- resident state schema (src/reload.lua): the Game instance and its parts' fields; 2: room reward shares are gameplay/shares.lua records (load.shares; load.boonClaims and its receipt shape gone, D047 P5); 3: down seats are game.downs for every seat (game.seatDowns and the guest states' health records gone, hack/down.lua)

-- The parts of the class, by responsibility.
Game.PARTS = {
  "hack/room_track.lua", -- the loaded room per map load
  "hack/actors.lua", -- authority projection: heroes, enemies, room, snap2 source
  "hack/seat_nav.lua", -- D123: Flood-Fill connected domain, QP scatter, A* pathing & actor avoidance
  "hack/seat_bind.lua", -- guest seat units and seat heroes
  "hack/input_route.lua", -- seat input, input ownership, D044 control mode
  "hack/seat_block.lua", -- retail input blocks per seat (combat-risk M1/R2)
  "hack/seat_world.lua", -- world events on every seat: hero primitives, distance notifications, time scale (D081, M3/M4/M5)
  "hack/reward.lua", -- reward CLI, boon claims, reward observation
  "hack/exit_door.lua", -- cross-room exit vote (D039)
  "hack/hub_mode.lua", -- the Crossroads local mode (D068): hub state for the seats
  "hack/seat_uplink.lua", -- a seat's personal state changes from its guest (H4), the per-seat outbox
  "hack/hub_claim.lua", -- world write requests from the local Crossroads (H5)
  "hack/hub_talk.lua", -- main story dialogue as a sync point in the local Crossroads (H7)
  "hack/world_clock.lua", -- retail's time passage on the authority only, the mailbox per seat
  "hack/aggro.lua", -- enemy target choice among seats (D047 P5)
  "hack/seat_use.lua", -- a seat's use of anything in the room (D047 P5, D062, D061-1)
  "hack/seat_progression.lua", -- Selene spell offers & Path of Stars talent sessions (D137)
  "hack/seat_shops.lua", -- Well/Surface/Store ops & Crossroads hub claims (D137)
  "hack/reward_kinds.lua", -- room reward kinds decided per seat (lead 1B: PerfectClear, challenge switch)
  "hack/dialogue.lua", -- dialogue as state, initiator advance, choice vote, NPC use (D056/D057)
  "hack/room_sync_hook.lua", -- room-entry barrier (D036)
  "hack/seat_context_game.lua", -- seat context (D047), hooks registry and save guard
  "hack/world_purchase.lua", -- world purchases paid by every online seat, team views (perseat, D058-2/D061-6/D061-7)
  "hack/team_gift.lua", -- gifts; main story gifts as team events, records for absent seats (perseat, D064/D066)
  "hack/quest_log.lua", -- the Fated List: view and cash out as world writes, a reward per seat (M0 G11, D060-2, D068-3)
  "hack/flashback.lua", -- the remembrance: the initiator plays Chronos, the others hidden and held (M0 G12, D061-8)
  "hack/credits.lua", -- the end credits as state, every seat hidden, the scroll against its schedule (M0 G13, D078)
  "hack/run_clear.lua", -- per-seat run-clear screen (D061-2, D039 timer) and authority guestUi status
  "hack/cutscene.lua", -- locking cutscene / presentation global barrier (D093)
  "hack/headless_audio.lua", -- D111/M5.2: /DisableAudio=true PlaySpeech semantic stub (config.headlessAudioStub)
  "hack/h2t_save.lua", -- the authority's own save at retail's autosave moments, restore on start (perseat, D083)
  "hack/seat_down.lua", -- down seats and the end of a night (D026, D061-3, D080)
  "hack/closure_link.lua", -- players carry their own closure in and out, clone choice (D088)
  "hack/enemy_scale.lua", -- enemy health/damage by the online count, locked per battle (D058-7, D086)
  "hack/own_config.lua", -- the seat's prediction configuration (export, local rebuild)
  "dev/status.lua", -- status lines
}
local owner = {}
for _, path in ipairs(Game.PARTS) do
  for name, method in pairs(import(path).methods) do
    assert(owner[name] == nil, ("Game.%s is defined by both %s and %s"):format(name, tostring(owner[name]), path))
    owner[name], Game[name] = path, method
  end
end

-- No host seat (D048/D049): the authority process sits nobody; every seat
-- is a remote player. A play client's Game has no session.
function Game.new(session)
  return setmetatable({
    session = session,
    guestBoonSeed = os.time and os.time() or math.floor(os.clock() * 1000000),
    installed = false,
    fallbacks = MpApi.Fallback.newBucket(),
  }, { __index = Game })
end

-- D136 Interface #2: centralized authority Multiplayer API facade.
function Game:MpApi()
  if not self._mpApi then
    self.fallbacks = self.fallbacks or MpApi.Fallback.newBucket()
    self._mpApi = MpApi.newAuthorityGateway(self, self.fallbacks)
  end
  return self._mpApi
end

-- D080: the online seats (online or suspect presence, protocol/presence.lua),
-- sorted. Every consumer (representative, votes, gatherings, the dialogue
-- reporter, the save guard) reads this one state. A play client's Game has
-- no session: nobody.
function Game:OnlineSeats()
  return self.session and Session.onlineSeats(self.session) or {}
end

-- D137 W8-A (Opus Q-1/Q-2): expose live retail Content/ root to authority/server.lua
-- without leaking `rom.paths` into pure authority modules.
function Game:ContentRoot()
  local paths = type(rom) == "table" and type(rom.paths) == "table" and rom.paths or nil
  if paths and type(paths.Content) == "function" then
    local ok, root = pcall(paths.Content)
    if ok and type(root) == "string" and root ~= "" then
      return root
    end
  end
  return nil
end

-- D137 M-02/M-03 / W7-A (Astra Blocker #1): expose live room geometry & encounter metadata
-- to authority/server.lua without leaking game globals into pure authority modules.
-- Allocates load.id via the shared `Util.roomInstance` allocator as soon as LoadedRoom(room)
-- is ready, and flags `pendingTransition = true` while a map load is still initializing.
function Game:RoomMeta(room)
  local g = type(rom) == "table" and rom.game or nil
  local run = g and type(g.CurrentRun) == "table" and g.CurrentRun or nil
  room = room
    or (g and type(self.ActiveRoom) == "function" and self:ActiveRoom(g))
    or (run and type(run.CurrentRoom) == "table" and run.CurrentRoom)
    or nil
  if type(room) ~= "table" then
    if type(self.IsRoomTransitionPending) == "function" and self:IsRoomTransitionPending(nil) then
      return { name = self.map, inst = nil, pendingTransition = true }
    end
    return nil
  end
  local load = type(self.LoadedRoom) == "function" and self:LoadedRoom(room) or nil
  local inst = nil
  if type(load) == "table" then
    inst = Util.roomInstance(self, load)
  elseif type(room.H2TRoomInst) == "number" then
    inst = room.H2TRoomInst
  end
  local pendingTransition = (inst == nil)
    and type(self.IsRoomTransitionPending) == "function"
    and self:IsRoomTransitionPending(room) == true
  local enc = type(room.Encounter) == "table" and room.Encounter or nil
  local challengeEnc = type(room.ChallengeEncounter) == "table" and room.ChallengeEncounter or nil
  local challengeEncName = (challengeEnc and type(challengeEnc.Name) == "string" and challengeEnc.Name)
    or (enc and type(enc.ChallengeEncounterName) == "string" and enc.ChallengeEncounterName)
    or nil
  local spawns = {}
  if enc and type(enc.Spawns) == "table" then
    local seen = {}
    for _, entry in ipairs(enc.Spawns) do
      local ename = type(entry) == "string" and entry or (type(entry) == "table" and entry.Name or nil)
      if type(ename) == "string" and ename ~= "" and not seen[ename] then
        seen[ename] = true
        spawns[#spawns + 1] = ename
      end
    end
  end
  return {
    name = room.Name,
    inst = inst,
    pendingTransition = pendingTransition or nil,
    flipped = room.Flipped == true,
    encounterName = (enc and type(enc.Name) == "string" and enc.Name) or room.Name,
    encounterSpawns = spawns,
    challengeEncounterName = challengeEncName,
  }
end

local LAYER3_VISUAL_FNS = {
  FocusCamera = true,
  PanCamera = true,
  CreateAnimation = true,
  PlaySound = true,
  FadeOut = true,
  FadeIn = true,
  ShakeScreen = true,
  AdjustRadialBlurStrength = true,
  Flash = true,
  ModifyTextBox = true,
  SetScaleX = true,
  LoadVoiceBank = true,
}

-- D137 W4-B1 / W5-C (Astra #3/#4, Opus N-5): Build a live Layer-2 execution context for
-- PresExtract.execute bound directly to rom.game's authoritative state tables with
-- persistent self.presState (preserving settlement tokens across repeated calls).
function Game:PresExtractContext()
  local g = type(rom) == "table" and rom.game or {}
  g.CurrentRun = type(g.CurrentRun) == "table" and g.CurrentRun or {}
  g.CurrentRun.Hero = type(g.CurrentRun.Hero) == "table" and g.CurrentRun.Hero or {}
  g.CurrentRun.CurrentRoom = type(g.CurrentRun.CurrentRoom) == "table" and g.CurrentRun.CurrentRoom or {}
  g.GameState = type(g.GameState) == "table" and g.GameState or {}
  g.MapState = type(g.MapState) == "table" and g.MapState or {}
  g.SessionMapState = type(g.SessionMapState) == "table" and g.SessionMapState or {}
  g.ActiveEnemies = type(g.ActiveEnemies) == "table" and g.ActiveEnemies or {}

  self.presState = type(self.presState) == "table" and self.presState or {}
  local st = self.presState
  st.CurrentRun = g.CurrentRun
  st.GameState = g.GameState
  st.MapState = g.MapState
  st.SessionMapState = g.SessionMapState
  st.ActiveEnemies = g.ActiveEnemies
  st.ActiveScreens = type(g.ActiveScreens) == "table" and g.ActiveScreens or nil

  local stripVisuals = type(config) == "table" and config.authorityPresentation == false
  local envAdapter = setmetatable({}, {
    __index = function(_, key)
      if stripVisuals and LAYER3_VISUAL_FNS[key] then
        return nil
      end
      local fn = rawget(g, key)
      if type(fn) == "function" then
        return fn
      end
      local inherited = g[key]
      if type(inherited) == "function" then
        return inherited
      end
      return nil
    end,
  })
  return {
    state = st,
    env = envAdapter,
    game = g,
  }
end

-- D137 W4-B1 (Astra #10 / Opus F-5): Production entry point invoking extracted
-- Layer-2 presentation state cores (ChronosPolymorphChallengeEndPresentation,
-- HeraclesExit, UpdatedBossHealthBarRecord, EndCreditsExitTimer, etc.).
function Game:ExecutePresentationCore(name, args)
  local ctx = self:PresExtractContext()
  local res, err = PresExtract.execute(name, ctx, args)
  self.presExtractCount = (self.presExtractCount or 0) + 1
  self.presExtractLast = { name = name, ok = type(res) == "table" and res.ok == true, err = err }
  return res, err
end

local HEADLESS_PRES_CORES = {
  ChronosPolymorphChallengeEndPresentation = function(a1, a2)
    if type(a1) == "table" and (a1.chronos or a1.typhon or a1.chronosId or a1.typhonId) then
      return a1
    end
    local out = {}
    if type(a2) == "table" then
      for k, v in pairs(a2) do out[k] = v end
    end
    if type(a1) == "table" then
      out.encounter = a1
    end
    return out
  end,
  HeraclesExit = function(a1, a2)
    if type(a1) == "table" and (a1.heracles or a1.heraclesId) and a2 == nil then
      return a1
    end
    local out = {}
    if type(a2) == "table" then
      for k, v in pairs(a2) do out[k] = v end
    end
    if type(a1) == "table" then
      out.source = a1
      if out.heracles == nil then out.heracles = a1 end
      if out.heraclesId == nil then out.heraclesId = a1.ObjectId end
    end
    if out.objectiveSet == nil and out.ObjectiveSet ~= nil then
      out.objectiveSet = out.ObjectiveSet
    end
    return out
  end,
  AthenaExitPresentation = function(a1, a2)
    if type(a1) == "table" and (a1.athena or a1.athenaId) and a2 == nil then
      return a1
    end
    local out = {}
    if type(a2) == "table" then
      for k, v in pairs(a2) do out[k] = v end
    end
    if type(a1) == "table" then
      out.source = a1
      if out.athena == nil then out.athena = a1 end
      if out.athenaId == nil then out.athenaId = a1.ObjectId end
    end
    return out
  end,
  UpdatedBossHealthBarRecord = function(a1)
    if type(a1) == "table" and (a1.boss or a1.bossName) then return a1 end
    return { boss = type(a1) == "table" and a1 or nil }
  end,
  EndCreditsExitTimer = function(a1)
    return type(a1) == "table" and a1 or {}
  end,
}

-- Install headless authority presentation-core wrappers on rom.game when
-- authorityPresentation == false, and restore saved original globals when
-- authorityPresentation is re-enabled (Astra R7 Major #6).
function Game:InstallPresentationHooks()
  if not self.session or not Session.isAuthority(self.session) then return end
  local g = type(rom) == "table" and rom.game or nil
  if type(g) ~= "table" then return end
  local headless = type(config) == "table" and config.authorityPresentation == false
  if not headless then
    if type(self._presWrapped) == "table" and type(self._origPresGlobals) == "table" then
      for name, wrapper in pairs(self._presWrapped) do
        local orig = self._origPresGlobals[name]
        if rawget(g, name) == wrapper and orig ~= nil then
          rawset(g, name, orig)
        end
        self._presWrapped[name] = nil
        self._origPresGlobals[name] = nil
      end
    end
    return
  end
  self._presWrapped = self._presWrapped or {}
  self._origPresGlobals = self._origPresGlobals or {}
  for name, argAdapter in pairs(HEADLESS_PRES_CORES) do
    local current = rawget(g, name)
    if type(current) == "function" and current ~= self._presWrapped[name] then
      self._origPresGlobals[name] = current
      local wrapper = function(...)
        return self:ExecutePresentationCore(name, argAdapter(...))
      end
      self._presWrapped[name] = wrapper
      rawset(g, name, wrapper)
    end
  end
end

function Game:StepPresentationCores()
  if not self.session or not Session.isAuthority(self.session) then return end
  local g = type(rom) == "table" and rom.game or nil
  if type(g) == "table" and type(g.ActiveEnemies) == "table" then
    self._bossHealthRatios = self._bossHealthRatios or {}
    for _, unit in pairs(g.ActiveEnemies) do
      if type(unit) == "table" and unit.UseBossHealthBar == true
        and type(unit.Name) == "string" and type(unit.Health) == "number"
        and type(unit.MaxHealth) == "number" and unit.MaxHealth > 0 then
        local ratio = unit.IsDead and 0 or (unit.Health / unit.MaxHealth)
        if self._bossHealthRatios[unit.Name] ~= ratio then
          self._bossHealthRatios[unit.Name] = ratio
          self:ExecutePresentationCore("UpdatedBossHealthBarRecord", { boss = unit })
        end
      end
    end
  end
  if type(self.pendingPresentationCores) == "table" and #self.pendingPresentationCores > 0 then
    local queue = self.pendingPresentationCores
    self.pendingPresentationCores = {}
    for i = 1, #queue do
      local item = queue[i]
      if type(item) == "table" and type(item.name) == "string" then
        self:ExecutePresentationCore(item.name, item.args)
      end
    end
  end
end

function Game:location(id)
  local ok, point = gameCall("GetLocation", { Id = id })
  if ok and type(point) == "table" then
    local x, y = point.X or point.x, point.Y or point.y
    if type(x) == "number" and type(y) == "number" then
      return x, y
    end
  end
end

function Game:LocalHeroLocation()
  local id = type(self.HeroId) == "function" and self:HeroId() or nil
  if type(id) == "number" and id > 0 then
    return self:location(id)
  end
end

function Game:LocalHeroFacing()
  local id = type(self.HeroId) == "function" and self:HeroId() or nil
  if type(id) == "number" and id > 0 then
    local ok, a = gameCall("GetAngle", { Id = id })
    if ok and type(a) == "number" and a == a then
      return a % 360
    end
  end
end


function Game:Step(dt, tick)
  self:RefreshHooks()
  if self.worldView then WorldView.adopt(self, rom.game) end
  if self.session and Session.isAuthority(self.session) then
    local ok, err = pcall(self.UpdateExitVote, self)
    if ok then ok, err = pcall(self.UpdateExitPrompt, self) end
    if ok then ok, err = pcall(self.UpdateTalk, self) end
    if ok then ok, err = pcall(self.UpdateWorldBuy, self) end
    if ok then ok, err = pcall(self.UpdateRunClear, self) end
    if ok then ok, err = pcall(self.UpdateCutsceneBarrier, self) end
    if ok and type(self.FlushHeadlessAudio) == "function" then ok, err = pcall(self.FlushHeadlessAudio, self) end
    if ok then ok, err = pcall(self.InstallPresentationHooks, self) end
    if ok then ok, err = pcall(self.StepPresentationCores, self) end
    if not ok and err ~= self.exitVoteError then rom.log.warning("[H2T-exit] " .. tostring(err)) end
    self.exitVoteError = not ok and err or nil
  end
  Down.update(self, rom.game)
  if self.session and Session.isAuthority(self.session) then
    self:RefreshSeatContext()
    local ok, err = pcall(self.UpdateSeatTimeScale, self)
    if not ok then rom.log.warning("[H2T-time] " .. tostring(err)) end
  end
end

function Game:OnMap(name)
  self:RefreshHooks()
  local game = rom.game
  local run, session, mapState = game.CurrentRun, game.SessionState, game.SessionMapState
  local generation = type(session) == "table" and session.MapLoads
  local load = self.roomLoad
  -- A repeated notification cannot replace the world already bound to this load.
  if load and load.generation == generation and load.mapState == mapState then return end
  self.map = name
  self.roomLoad = nil
  if self.session and Session.isAuthority(self.session) and type(self.CutsceneAbandon) == "function" then
    pcall(self.CutsceneAbandon, self, "abandoned")
  end
  if HubRoom.isMap(game, name) then
    self.mapGeneration, self.mapState = generation, mapState
    self:TrackHubRoom()
  else
    self.mapGeneration, self.mapState = nil, nil
    trackRoom(self, name, type(run) == "table" and run.CurrentRoom, generation, mapState, run)
  end
  Down.confirm(self, game)
  if type(self.PruneStaleRoomProgressionState) == "function" then
    self:PruneStaleRoomProgressionState(game)
  end
  self:NightStatus()
end

-- Hooks every retail global through the registry (hack/hooks.lua,
-- Game:InstallHooks) and registers the map load callback once.
function Game:Install()
  self:InstallHubObserver()
  if self.session and Session.isAuthority(self.session) then
    local s = self:SeatContext()
    -- Start mode "on" (config): install once the retail scheduler exists.
    if s.mode == "on" and not s.installed then SeatContext.install(s, rom.game, self:Hooks()) end
    self:RefreshHooks()
    self:InstallPresentationHooks()
  end
  if self.installed then
    return
  end
  local onAnyLoad = rom.game.OnAnyLoad
  if type(onAnyLoad) ~= "function" then
    return
  end
  self.installed = true
  onAnyLoad({ function(args)
    self:OnMap(args and args.name)
  end })
end

return Game
