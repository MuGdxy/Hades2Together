-- Input routing: local device samples, seat input to the stock samplers
-- (hack/host_input.lua, hack/guest_input.lua), input ownership and the D044
-- control mode. Part of the Game class (hack/game.lua).

local GuestInput = import("hack/guest_input.lua")
local HostInput = import("hack/host_input.lua")
local Aim = import("hack/aim.lua")
local Actions = import("protocol/actions.lua")
local Input = import("client/input.lua")
local Messages = import("protocol/messages.lua")
local Session = import("protocol/session.lua")
local Util = import("hack/game_util.lua")
local gameCall = Util.gameCall
local stockId = Util.stockId

local Part = { methods = {} }
local Game = Part.methods

local function held(readControl, name)
  return readControl({ Name = name }) and 1 or 0
end

function Game:ReadLocalInput()
  local game = rom and rom.game
  local readControl = game and game.IsControlDown
  if type(readControl) ~= "function" then
    return nil, "native control readback is unavailable"
  end
  if not self:HeroId() then
    return nil, "local hero is unavailable"
  end

  return {
    moveX = held(readControl, "Right") - held(readControl, "Left"),
    moveY = held(readControl, "Down") - held(readControl, "Up"),
    buttons = held(readControl, "Attack1") * Actions.bit("Attack1")
      + held(readControl, "Attack2") * Actions.bit("Attack2")
      + held(readControl, "Use") * Actions.bit("Use"),
  }
end

function Game:PushInput(playerId, frame)
  local guest = playerId ~= self.hostSeat and rom and GuestInput.supports(rom.data, playerId)
  if playerId ~= self.hostSeat and not guest then
    return false, "seat " .. tostring(playerId) .. " has no native player input slot"
  end
  if not rom or not rom.data or not rom.data.h2t_active_submit then
    return false, "the retail Lua API cannot submit native player movement"
  end
  if not self.session or not Messages.validInput(frame, Session.capacity(self.session)) or frame.playerId ~= playerId then
    return false, "invalid input frame for host seat"
  end
  if guest then return GuestInput.submit(self, frame) end
  return HostInput.submit(self, frame)
end

function Game:InputOwner()
  local localPad = self.localPad
  if not localPad and (not self.session or not Session.isAuthority(self.session)) then return end
  local g = rom.game
  local run = g.CurrentRun
  local hero, room = run and run.Hero, self:ActiveRoom(g)
  local load = g.SessionState and g.SessionState.MapLoads
  local slot = localPad and localPad.slot or self.session.slots[self.hostSeat]
  if slot and room and not room.Leaving and hero
      and type(hero.ObjectId) == "number" and hero.ObjectId > 0
      and stockId(load) then
    local ok, allowSave = gameCall("GetConfigOptionValue", { Name = "AllowSaveLoad" })
    if ok and allowSave == false then return slot, room, hero, load end
  end
end

function Game:InputAllowed()
  local ok, allowed = gameCall("IsInputAllowed", {})
  return ok and allowed == true
end

-- D044 (hack/aim.lua): an H2T session runs with stock UseMouse false in
-- memory, so stock never aims at the system cursor. Authority: every
-- UpdateInputOwner of a session; guest view: every UpdateLocalPad.
function Game:EnforceAimMode()
  self.aimMode = self.aimMode or Aim.newMode()
  return Aim.enforce(rom.game, self.aimMode)
end

-- Turn a seat's unit to an input frame's aim before its press is sampled
-- (hack/host_input.lua, hack/guest_input.lua). Counts in self.aimState.
function Game:FaceUnit(id, angle)
  self.aimState = self.aimState or {}
  return Aim.face(rom.game, id, angle, self.aimState)
end

function Game:AimModeLine()
  return Aim.modeLine(self.aimMode, self.aimState)
end

function Game:UpdateInputOwner()
  if self.session and Session.isAuthority(self.session) then self:EnforceAimMode() end
  HostInput.update(self, rom.data)
  GuestInput.update(self, rom.data)
end

function Game:SubmitInput(tick, playerId, state)
  local slot = self.session.slots[playerId]
  if not slot or not slot.connected then
    return false, "seat " .. playerId .. " is disconnected"
  end
  self.inputSequences = self.inputSequences or {}
  local seq = (self.inputSequences[playerId] or 0) + 1
  local frame = Input.frame(tick, playerId, state, seq)
  if not Messages.validInput(frame, Session.capacity(self.session)) then
    return false, "invalid sample"
  end
  self.inputSequences[playerId] = seq
  local accepted, reason = self:PushInput(playerId, frame)
  if accepted == false then
    return false, "unsupported " .. reason
  end
  return true
end


return Part
