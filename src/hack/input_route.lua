-- Input routing: local device samples, seat input to the seat's channel
-- (hack/host_input.lua, hack/guest_input.lua) and the D044 control mode. Part of the Game class (hack/game.lua).

local GuestInput = import("hack/guest_input.lua")
local HostInput = import("hack/host_input.lua")
local Aim = import("hack/aim.lua")
local Actions = import("protocol/actions.lua")
local Input = import("client/input.lua")
local Messages = import("protocol/messages.lua")
local Session = import("protocol/session.lua")
local SeatContext = import("hack/seat_context.lua")
local Util = import("hack/game_util.lua")
local gameCall = Util.gameCall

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

-- One input route for every seat (no host seat, D048/D049): the seat's
-- channel is the retail player unit's sampler (hack/host_input.lua) for the
-- stock seat and the seat's native guest sampler (hack/guest_input.lua) for
-- every other seat; which one is a binding fact (Game:StockSeat), not a rule.
-- Both channels take the same frame and give the same receipt
-- (Game:InputApplied). A Use press is the seat's interaction (Game:SeatUse)
-- on every channel.
local CHANNELS = { HostInput, GuestInput }

function Game:InputChannel(seat)
  if seat ~= nil and seat == self:StockSeat() then return "stock", HostInput end
  if rom and GuestInput.supports(rom.data, seat) then return "guest", GuestInput end
end

function Game:PushInput(playerId, frame)
  local _, channel = self:InputChannel(playerId)
  if not channel then
    return false, "seat " .. tostring(playerId) .. " has no native player input slot"
  end
  if not rom or not rom.data or not rom.data.h2t_active_submit then
    return false, "the retail Lua API cannot submit native player movement"
  end
  if not self.session or not Messages.validInput(frame, Session.capacity(self.session)) or frame.playerId ~= playerId then
    return false, "invalid input frame for seat"
  end
  local useBit = Actions.bit("Use")
  local use = math.floor(frame.buttons / useBit) % 2 == 1
  self.seatUseHeld = self.seatUseHeld or {}
  local pressed = use and not self.seatUseHeld[playerId]
  self.seatUseHeld[playerId] = use
  -- Use is not a sampler button: the seat's interaction runs in Lua for every seat.
  local sample = frame
  if use then
    sample = {}
    for key, value in pairs(frame) do sample[key] = value end
    sample.buttons = frame.buttons - useBit
  end
  local accepted, reason = channel.submit(self, sample)
  if pressed then
    local ok, used = pcall(self.SeatUse, self, playerId)
    self.seatUseLast = { seat = playerId, result = ok and used or ("error " .. tostring(used)) }
  end
  return accepted, reason
end

-- The last input sequence a seat's channel reported as consumed.
function Game:InputApplied(seat)
  local kind = self:InputChannel(seat)
  if kind == "stock" then
    local state = self.hostInput
    return state and Messages.validTick(state.applied) and state.applied or nil
  end
  local state = self.guestInputs and self.guestInputs[seat]
  return state and Messages.validTick(state.sequence) and state.sequence or nil
end

-- The channel status of a seat (status lines): ready, or why not.
function Game:InputStatus(seat)
  local kind = self:InputChannel(seat)
  if kind == "stock" then
    local state = self.hostInput
    return state and (state.failure or state.phase) or "waiting for room"
  end
  local state = self.guestInputs and self.guestInputs[seat]
  return state and (state.reason or "pending") or (kind and "awaiting room owner" or "unsupported")
end

-- What the retail pad sampler (hack/host_input.lua) binds to: on the
-- authority the stock seat's slot and the retail player unit; on a guest
-- client its local pad and its local hero. No save setting is involved
-- (audit A X3: input works with saves on; the save guard is separate).
function Game:PadOwner()
  local g = rom.game
  if self.localPad then
    local hero, room = SeatContext.taskHero(g), self:ActiveRoom(g)
    local load = g.SessionState and g.SessionState.MapLoads
    if room and not room.Leaving and hero and type(hero.ObjectId) == "number" and hero.ObjectId > 0
      and Messages.validTick(load) and load > 0 then
      return self.localPad.slot, room, hero, load
    end
    return
  end
  local room, hero, load = self:SeatWorld()
  local slot = room and self.session.slots[self:StockSeat()]
  if slot then return slot, room, hero, load end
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
  if self.session and Session.isAuthority(self.session) then
    -- The seat heroes as retail left them (a new run or room since the last
    -- step) before the channels check what they are bound to.
    self:RefreshSeatContext()
    self:EnforceAimMode()
  end
  for _, channel in ipairs(CHANNELS) do channel.update(self, rom.data) end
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
