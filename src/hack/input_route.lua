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

-- The stock controls a play client reads from the real device, in action
-- bit order (protocol/actions.lua). Select and Cancel are menu controls.
local LOCAL_CONTROLS = { "Attack1", "Attack2", "Attack3", "Rush", "Use", "Shout" }

-- The controls held now: a button mask and the digital movement.
local function readControls(readControl)
  local buttons = 0
  for _, name in ipairs(LOCAL_CONTROLS) do
    if readControl({ Name = name }) then buttons = buttons + Actions.bit(name) end
  end
  local function held(name) return readControl({ Name = name }) and 1 or 0 end
  return buttons, held("Right") - held("Left"), held("Down") - held("Up")
end

-- Every draw frame on a play client (client/guest.lua): the real device's
-- press edges between two 20 Hz input samples (audit B #2). A press shorter
-- than a sample period is counted here and sent as `taps`.
function Game:SampleLocalControls()
  local game = rom and rom.game
  local readControl = game and game.IsControlDown
  if type(readControl) ~= "function" then return end
  local buttons = readControls(readControl)
  local s = self.localControls or { held = 0 }
  self.localControls = s
  s.taps = Actions.edges(s.held, buttons, s.taps)
  s.held = buttons
  s.frames = (s.frames or 0) + 1
end

-- The real device sample for one input frame: held buttons, digital movement
-- and the press edges since the previous frame (taps). The stock Lua API has
-- no analog stick or aim readback (IsControlDown only), so a real device
-- sends digital movement and no aim; the CLI sends both (docs/input.md).
function Game:ReadLocalInput()
  local game = rom and rom.game
  local readControl = game and game.IsControlDown
  if type(readControl) ~= "function" then
    return nil, "native control readback is unavailable"
  end
  if not self:HeroId() then
    return nil, "local hero is unavailable"
  end
  local buttons, moveX, moveY = readControls(readControl)
  local s = self.localControls or { held = 0 }
  self.localControls = s
  local taps = Actions.edges(s.held, buttons, s.taps)
  s.held, s.taps = buttons, nil
  return { moveX = moveX, moveY = moveY, buttons = buttons, taps = taps }
end

-- The buttons the seat's input route takes (Actions.NATIVE_*), the same for
-- every seat (D049): Attack1 and Attack2 go to the seat's sampler (stock or
-- guest), Use is the seat's interaction (Game:SeatUse) on every channel.
function Game:NativeButtons(seat)
  if not self:InputChannel(seat) then return Actions.NATIVE_SECONDARY end
  return Actions.NATIVE_FIRST
end

-- Play client: the stock controls without a native sampler yet stay off for
-- the local hero, so the prediction never acts on what the authority cannot
-- (docs/input.md support matrix). Stock ToggleCombatControl with its own
-- flag; the map's SessionMapState is new after every load, so it is checked
-- every frame and set again. Returns the names blocked now.
Part.UNSUPPORTED_CONTROLS = { "Attack3", "Rush", "Shout" }
Part.UNSUPPORTED_FLAG = "H2TNativeInput"
function Game:BlockUnsupportedControls()
  local g = rom.game
  local blocks = g.SessionMapState and g.SessionMapState.PlayerControlBlocks
  if type(blocks) ~= "table" or type(g.ToggleCombatControl) ~= "function" then return end
  local missing = false
  for _, name in ipairs(Part.UNSUPPORTED_CONTROLS) do
    if type(blocks[name]) ~= "table" or not blocks[name][Part.UNSUPPORTED_FLAG] then missing = true end
  end
  if missing then
    g.ToggleCombatControl(Part.UNSUPPORTED_CONTROLS, false, Part.UNSUPPORTED_FLAG)
    self.unsupportedBlocks = (self.unsupportedBlocks or 0) + 1
  end
  return true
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
  -- The seat's input block (hack/seat_use.lua Game:SeatInputBlock: a
  -- presentation, D047-3): its input is neutral while blocked.
  local block = self:SeatInputBlock(playerId)
  if block then
    state = { moveX = 0, moveY = 0, buttons = 0, aimX = state and state.aimX, aimY = state and state.aimY }
    local st = self:UseState()
    st.frozenInputs = st.frozenInputs + 1
    st.blockedBy = st.blockedBy or {}
    st.blockedBy[block.first] = (st.blockedBy[block.first] or 0) + 1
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
