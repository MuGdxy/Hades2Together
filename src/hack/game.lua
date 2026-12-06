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

-- D137 M-02/M-03: expose live room geometry & encounter metadata to authority/server.lua
-- without leaking game globals into pure authority modules.
function Game:RoomMeta()
  local g = type(rom) == "table" and rom.game or nil
  local run = g and type(g.CurrentRun) == "table" and g.CurrentRun or nil
  local room = run and type(run.CurrentRoom) == "table" and run.CurrentRoom or nil
  if not room then return nil end
  local enc = type(room.Encounter) == "table" and room.Encounter or nil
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
    flipped = room.Flipped == true,
    encounterName = (enc and type(enc.Name) == "string" and enc.Name) or room.Name,
    encounterSpawns = spawns,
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
