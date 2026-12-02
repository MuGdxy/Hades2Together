-- The authority's (and a play client's) binding to the live stock game. This
-- module assembles the Game class from its parts (audit A section 5): every
-- part returns { methods = {...} } and its methods become Game methods. The
-- state stays on the Game instance, so a hot reload (which imports every part
-- again) keeps it. This file keeps construction, Install, the per-update Step
-- and the map load notification (OnMap).

local GuestInput = import("hack/guest_input.lua")
local SeatContext = import("hack/seat_context.lua")
local HostInput = import("hack/host_input.lua")
local HubRoom = import("hack/hub_room.lua")
local WorldNight = import("hack/world_night.lua")
local PrimaryDown = import("hack/primary_down.lua")
local Session = import("protocol/session.lua")
local WorldView = import("hack/world_view.lua")
local Util = import("hack/game_util.lua")
local trackRoom = import("hack/room_track.lua").trackRoom
local gameCall = Util.gameCall

assert(HubRoom.name == "Hub_Main" and type(HubRoom.install) == "function"
  and type(HubRoom.adopt) == "function" and type(HubRoom.observe) == "function"
  and type(HubRoom.isMap) == "function",
  "hack/hub_room.lua is incomplete")
assert(type(WorldNight.observe) == "function", "hack/world_night.lua is missing night observation")
for _, method in ipairs({ "active", "kill", "killHero", "damage", "health", "target",
  "heroSetup", "confirm", "update" }) do
  assert(type(PrimaryDown[method]) == "function", "hack/primary_down.lua is missing " .. method)
end

local Game = { hostSeat = 1 } -- Default for instances retained across plugin reload.

-- The parts of the class, by responsibility.
Game.PARTS = {
  "hack/room_track.lua", -- the loaded room per map load
  "hack/actors.lua", -- authority projection: heroes, enemies, room, snap2 source
  "hack/seat_bind.lua", -- guest seat units and seat heroes
  "hack/input_route.lua", -- seat input, input ownership, D044 control mode
  "hack/reward.lua", -- reward CLI, boon claims, reward observation
  "hack/exit_door.lua", -- cross-room exit vote (D039)
  "hack/dialogue.lua", -- dialogue as state, initiator advance, choice vote, NPC use (D056/D057)
  "hack/room_sync_hook.lua", -- room-entry barrier (D036)
  "hack/seat_context_game.lua", -- seat context (D047) and the seat damage patches
  "hack/seat_down.lua", -- downed primary (D026)
  "client/local_seat.lua", -- a play client's local hero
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

function Game.new(session, hostSeat)
  return setmetatable({
    session = session,
    hostSeat = hostSeat,
    guestBoonSeed = os.time and os.time() or math.floor(os.clock() * 1000000),
    installed = false,
  }, { __index = Game })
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
  if self.worldView then WorldView.adopt(self, rom.game) end
  if self.session and Session.isAuthority(self.session) then
    local ok, err = pcall(self.UpdateExitVote, self)
    if ok then ok, err = pcall(self.UpdateExitPrompt, self) end
    if ok then ok, err = pcall(self.UpdateTalk, self) end
    if not ok and err ~= self.exitVoteError then rom.log.warning("[H2T-exit] " .. tostring(err)) end
    self.exitVoteError = not ok and err or nil
  end
  -- Console commands can drop and replace the slot within a single pump.
  HostInput.checkOwner(self)
  GuestInput.check(self)
  PrimaryDown.update(self, rom.game)
  if self.session and Session.isAuthority(self.session) then self:RefreshSeatContext() end
end

function Game:OnMap(name)
  self:InstallRoomSync()
  self:InstallHubObserver()
  self:InstallPrimaryDown()
  local game = rom.game
  local run, session, mapState = game.CurrentRun, game.SessionState, game.SessionMapState
  local generation = type(session) == "table" and session.MapLoads
  local load = self.roomLoad
  -- A repeated notification cannot replace the world already bound to this load.
  if load and load.generation == generation and load.mapState == mapState then return end
  self.map = name
  self.roomLoad = nil
  if HubRoom.isMap(game, name) then
    self.mapGeneration, self.mapState = generation, mapState
    self:TrackHubRoom()
  else
    self.mapGeneration, self.mapState = nil, nil
    trackRoom(self, name, type(run) == "table" and run.CurrentRoom, generation, mapState, run)
  end
  PrimaryDown.confirm(self, game)
  self:NightStatus()
  local owner = self.hostInput
  if owner and (self:ActiveRoom(game) ~= owner.room or generation ~= owner.load or run.Hero ~= owner.hero) then
    HostInput.revoke(self, "map loaded")
  end
end

function Game:Install()
  self:InstallHubObserver()
  self:InstallPrimaryDown()
  if self.session and Session.isAuthority(self.session) and not self.roomRewardObserver then
    local original = rom.game.SpawnRoomReward
    if type(original) == "function" then
      rom.game.SpawnRoomReward = function(...) return self:ObserveRoomReward(original, ...) end
      self.roomRewardObserver = true
    end
  end
  if self.session and Session.isAuthority(self.session) then
    self:InstallSeatScope()
    local s = self:SeatContext()
    -- Start mode "on" (config): install once the retail scheduler exists.
    if s.mode == "on" and not s.installed and SeatContext.install(s, rom.game) then self:RefreshSeatContext() end
  end
  if self.session and Session.isAuthority(self.session) and not self.guestSplashInstalled then
    local g = rom.game
    local original = g.CheckOnDamagedPowers
    if type(original) == "function" then
      g.CheckOnDamagedPowers = function(victim, attacker, args, ...)
        if not attacker or not attacker.TraitDictionary or self:SeatContextYield("GuestSplash", attacker)
          or attacker == g.CurrentRun.Hero then
          return original(victim, attacker, args, ...)
        end
        local results = table.pack(original(victim, attacker, args, ...))
        local ok, err = pcall(self.ApplyGuestSplash, self, g, victim, attacker, args)
        if not ok and self.guestSplashError ~= err then
          self.guestSplashError = err
          rom.log.warning("[Hades2Together] guest Poseidon splash: " .. tostring(err))
        end
        return table.unpack(results, 1, results.n)
      end
      self.guestSplashInstalled = true
    end
  end
  if self.session and Session.isAuthority(self.session) and not self.boonObserver then
    local g = rom.game
    local original = g.AddTraitData
    if type(original) == "function" then
      -- Reload replaces this instance's methods while the stock callback stays installed.
      g.AddTraitData = function(...) return self:ObserveTraitGrant(g, original, ...) end
      self.boonObserver = true
    end
  end
  self:InstallRoomSync()
  self:InstallExitVote()
  self:InstallDialogue()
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
