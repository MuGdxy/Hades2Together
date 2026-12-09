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
local MpApi = import("multiplayer/mp_api.lua")
local WorldView = import("hack/world_view.lua")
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
Game.STATE_SCHEMA = 3 -- resident state schema (src/reload.lua): the Game instance and its parts' fields; 2: room reward shares are multiplayer/shares.lua records (load.shares; load.boonClaims and its receipt shape gone, D047 P5); 3: down seats are game.downs for every seat (game.seatDowns and the guest states' health records gone, hack/down.lua)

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

function Game:LocalHeroVelocity()
  local id = type(self.HeroId) == "function" and self:HeroId() or nil
  if type(id) == "number" and id > 0 then
    local okV, v = gameCall("GetVelocity", { Id = id })
    if okV then
      if type(v) == "table" then
        local vx, vy = tonumber(v.X or v.x), tonumber(v.Y or v.y)
        if vx and vy and vx == vx and vy == vy then
          return vx, vy, math.sqrt(vx * vx + vy * vy)
        end
      elseif type(v) == "number" and v == v and v > 0 then
        local a = self:LocalHeroFacing()
        if type(a) == "number" then
          local rad = math.rad(a)
          return v * math.cos(rad), -v * math.sin(rad), v
        end
      elseif v == 0 then
        return 0, 0, 0
      end
    end
  end
end

-- The local run's stock fire counts by weapon (CombatLogic.lua:3196), for own-seat action readback.
function Game:LocalWeaponFires()
  local g = rom and rom.game
  local run = type(g) == "table" and g.CurrentRun or nil
  return type(run) == "table" and run.WeaponsFiredRecord or nil
end

-- Own seat HUD (client/own_seat.lua): mirrors authority hud[seat] onto the local hero
-- and triggers stock UpdateHealthUI / UpdateManaMeterUI so the on-screen HP & Mana bars
-- always match authoritative combat adjudication (while guest_gate keeps BlockHeroDeath).
function Game:ApplyOwnHud(values)
  local g = rom and rom.game
  if type(g) ~= "table" or type(values) ~= "table" then return nil, 0 end
  local hero = (type(g.CurrentRun) == "table" and type(g.CurrentRun.Hero) == "table" and g.CurrentRun.Hero)
    or SeatContext.taskHero(g)
  if type(hero) ~= "table" then return nil, 0 end
  local hudComps = type(g.HUDScreen) == "table" and type(g.HUDScreen.Components) == "table" and g.HUDScreen.Components or nil
  local hudHealthScreen = (hudComps and type(hudComps.HealthBack) == "table" and type(hudComps.HealthFill) == "table")
    and g.HUDScreen or nil
  local hudManaScreen = (hudComps and type(hudComps.ManaMeterBack) == "table" and type(hudComps.ManaMeterFill) == "table")
    and g.HUDScreen or nil
  local writes = 0

  local hpChanged = (hero.Health ~= values.hp) or (hero.MaxHealth ~= values.mhp)
  local hudHpStale = hudHealthScreen ~= nil and (
    self._appliedHudScreen ~= hudHealthScreen
    or self._appliedHudHp ~= values.hp
    or self._appliedHudMhp ~= values.mhp
  )
  if hpChanged or hudHpStale then
    hero.Health, hero.MaxHealth = values.hp, values.mhp
    if hudHealthScreen ~= nil then
      self._appliedHudScreen = hudHealthScreen
      self._appliedHudHp = values.hp
      self._appliedHudMhp = values.mhp
    end
    if type(g.FrameState) == "table" then
      g.FrameState.RequestUpdateHealthUI = true
    end
    if type(g.UpdateHealthUI) == "function" and (g.HUDScreen == nil or hudHealthScreen ~= nil) then
      if type(g.thread) == "function" then
        pcall(g.thread, function() pcall(g.UpdateHealthUI) end)
      else
        pcall(g.UpdateHealthUI)
      end
    end
    writes = writes + 1
  end

  if type(values.mmp) == "number" and values.mmp > 0 then
    local mpChanged = (hero.Mana ~= values.mp) or (hero.MaxMana ~= values.mmp)
    local hudMpStale = hudManaScreen ~= nil and (
      self._appliedManaScreen ~= hudManaScreen
      or self._appliedHudMp ~= values.mp
      or self._appliedHudMmp ~= values.mmp
    )
    if mpChanged or hudMpStale then
      hero.Mana, hero.MaxMana = values.mp, values.mmp
      if hudManaScreen ~= nil then
        self._appliedManaScreen = hudManaScreen
        self._appliedHudMp = values.mp
        self._appliedHudMmp = values.mmp
      end
      if type(g.UIScriptsDeferred) == "table" then
        g.UIScriptsDeferred.ManaMeterDirty = true
      end
      if type(g.UpdateManaMeterUI) == "function" and (g.HUDScreen == nil or hudManaScreen ~= nil) then
        pcall(g.UpdateManaMeterUI)
      end
      writes = writes + 1
    end
  end

  return {
    hp = hero.Health,
    mhp = hero.MaxHealth,
    mp = hero.Mana,
    mmp = hero.MaxMana,
    tooltip = type(g.CurrentRun) == "table" and g.CurrentRun.TooltipHeroHealth or nil,
  }, writes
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
