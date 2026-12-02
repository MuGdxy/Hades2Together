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

-- The buttons the seat's native stock sampler accepts (Actions.NATIVE_*).
function Game:NativeButtons(seat)
  return seat == self.hostSeat and Actions.NATIVE_FIRST or Actions.NATIVE_SECONDARY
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
  -- Audit B #5: while the authority blocks the seat (a dialogue, D056), its
  -- input is neutral (the stock blocks its one player the same way).
  if self:TalkBlocks(playerId) then
    state = { moveX = 0, moveY = 0, buttons = 0, aimX = state and state.aimX, aimY = state and state.aimY }
    self.talkBlockedInputs = (self.talkBlockedInputs or 0) + 1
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
