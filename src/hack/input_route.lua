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
local HubRoom = import("hack/hub_room.lua")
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

local function unionButtons(a, b)
  if not b or b == 0 then return a end
  local out = a
  for index = 1, #LOCAL_CONTROLS do
    local bit = 2 ^ (index - 1)
    if Actions.has(b, bit) and not Actions.has(out, bit) then out = out + bit end
  end
  return out
end

local function readLocalDevice()
  local data = rom and rom.data
  if type(data) ~= "table" or type(data.h2t_local_device) ~= "function" then return nil end
  local ok, dev = pcall(data.h2t_local_device)
  return ok and type(dev) == "table" and dev or nil
end

-- Every draw frame on a play client (client/guest.lua): the real device's
-- press edges between two 20 Hz input samples (audit B #2). A press shorter
-- than a sample period is counted here and sent as `taps`.
function Game:SampleLocalControls()
  local game = rom and rom.game
  local readControl = game and game.IsControlDown
  if type(readControl) ~= "function" then return end
  local buttons = readControls(readControl)
  local dev = readLocalDevice()
  if dev and dev.padConnected and type(dev.padButtons) == "number" then
    buttons = unionButtons(buttons, dev.padButtons)
  end
  local s = self.localControls or { held = 0 }
  self.localControls = s
  s.taps = Actions.edges(s.held, buttons, s.taps)
  s.held = buttons
  s.frames = (s.frames or 0) + 1
end

-- The real device sample for one input frame: held buttons, movement (analog
-- left stick when a physical controller is tilted, else digital eight-way),
-- aim (right stick or foreground mouse cursor world direction when available),
-- and the press edges since the previous frame (taps).
function Game:ReadLocalInput()
  local game = rom and rom.game
  local readControl = game and game.IsControlDown
  if type(readControl) ~= "function" then
    return nil, "native control readback is unavailable"
  end
  local heroId = self:HeroId()
  if not heroId then
    return nil, "local hero is unavailable"
  end
  local buttons, moveX, moveY = readControls(readControl)
  local dev = readLocalDevice()
  if dev and dev.padConnected then
    if type(dev.padButtons) == "number" then
      buttons = unionButtons(buttons, dev.padButtons)
    end
    if (dev.moveX or 0) ~= 0 or (dev.moveY or 0) ~= 0 then
      moveX, moveY = dev.moveX, dev.moveY
    end
  end
  local s = self.localControls or { held = 0 }
  self.localControls = s
  local taps = Actions.edges(s.held, buttons, s.taps)
  s.held, s.taps = buttons, nil

  local aimX, aimY, aimAngle
  if dev then
    if dev.padConnected and ((dev.aimX or 0) ~= 0 or (dev.aimY or 0) ~= 0) then
      aimAngle = Aim.angle(dev.aimX, dev.aimY)
      if aimAngle then aimX, aimY = Aim.axes(aimAngle) end
    elseif dev.mouseActive and type(dev.cursorWorldX) == "number" and type(dev.cursorWorldY) == "number" then
      local hx, hy = self:location(heroId)
      if hx and hy then
        local dx, dy = dev.cursorWorldX - hx, dev.cursorWorldY - hy
        local d2 = dx * dx + dy * dy
        if d2 >= 1 then
          local len = math.sqrt(d2)
          aimAngle = Aim.angle(dx / len, dy / len)
          if aimAngle then aimX, aimY = Aim.axes(aimAngle) end
        end
      end
    end
  end
  if aimAngle then
    local attackTap = taps and ((taps[1] or 0) + (taps[2] or 0) + (taps[3] or 0) > 0) or false
    if Aim.attacking(buttons) or attackTap then self:FaceUnit(heroId, aimAngle) end
  end
  return { moveX = moveX, moveY = moveY, buttons = buttons, taps = taps, aimX = aimX, aimY = aimY }
end

-- The buttons the seat's input route takes (Actions.NATIVE_*), the same for
-- every seat (D049): Attack1, Attack2, Attack3, Rush and Shout go to the
-- seat's sampler (stock or guest), Use is the seat's interaction (Game:SeatUse)
-- on every channel.
function Game:NativeButtons(seat)
  if not self:InputChannel(seat) then return Actions.NATIVE_SECONDARY end
  return Actions.NATIVE_FIRST
end

-- Play client: any stock control without a native sampler stays off for the
-- local hero so prediction never diverges from authority (docs/input.md).
-- With the nativeinput loader all combat controls (Attack1..3, Rush, Shout)
-- are sampled natively, so UNSUPPORTED_CONTROLS is empty; any legacy block
-- left on SessionMapState across a hot reload is lifted.
Part.UNSUPPORTED_CONTROLS = {}
Part.LEGACY_UNSUPPORTED_CONTROLS = { "Attack3", "Rush", "Shout" }
Part.UNSUPPORTED_FLAG = "H2TNativeInput"
function Game:BlockUnsupportedControls()
  local g = rom.game
  local blocks = g.SessionMapState and g.SessionMapState.PlayerControlBlocks
  if type(blocks) ~= "table" or type(g.ToggleCombatControl) ~= "function" then return end
  local wanted = {}
  local missing = false
  for _, name in ipairs(Part.UNSUPPORTED_CONTROLS) do
    wanted[name] = true
    if type(blocks[name]) ~= "table" or not blocks[name][Part.UNSUPPORTED_FLAG] then missing = true end
  end
  if missing then
    g.ToggleCombatControl(Part.UNSUPPORTED_CONTROLS, false, Part.UNSUPPORTED_FLAG)
    self.unsupportedBlocks = (self.unsupportedBlocks or 0) + 1
  end
  local lift = {}
  for _, name in ipairs(Part.LEGACY_UNSUPPORTED_CONTROLS) do
    if not wanted[name] and type(blocks[name]) == "table" and blocks[name][Part.UNSUPPORTED_FLAG] then
      lift[#lift + 1] = name
    end
  end
  if #lift > 0 then
    g.ToggleCombatControl(lift, true, Part.UNSUPPORTED_FLAG)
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
    -- D101: Crossroads local mode runs retail CurrentHubRoom without Gate.follow
    -- or Game:OnMap; accept CurrentHubRoom once deferred obstacle init finished.
    if not room and type(g.CurrentHubRoom) == "table" and HubRoom.isMap(g, g.CurrentHubRoom.Name) then
      local mapState = g.SessionMapState
      if type(mapState) == "table" and mapState.DeferredObstacleInitializationFinished == true then
        room = g.CurrentHubRoom
      end
    end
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

-- The one per-seat input block state (audit B #5, lead 2026-12-02): nil, or
-- { reasons = { talk = true, ["stock:<name>"] = true, ... }, stop, move,
-- buttons } with every source that blocks the seat now. stop: every input is
-- neutral; move: movement is (stop implies move); buttons: the control names
-- blocked while the seat may still move (retail ToggleCombatControl without
-- Move, e.g. LastStand). SubmitInput applies it; snap2 carries the reasons as
-- hud[seat].blk and bmv when the seat may move (hack/world_view.lua), so the
-- guest's local hero stands. Sources: talk (a dialogue plays, D056,
-- hack/dialogue.lua); stock:<name or flag> (a retail input, move or control
-- block recorded for this seat or for every seat, hack/seat_block.lua);
-- cutscene (D047-3: a seat's use plays a retail presentation that stops or
-- holds that seat, hack/seat_use.lua Game:CutsceneBlock: every seat holds
-- still and watches). `first`: the leading reason (talk, cutscene, else a
-- stock one).
function Game:SeatInputBlock(seat)
  local reasons, stop, move, buttons
  if type(self.TalkBlocks) == "function" and self:TalkBlocks(seat) then
    reasons = reasons or {}
    reasons.talk = true
    stop = true
  end
  local stock = self.SeatStockBlocks and self:SeatStockBlocks(seat)
  if stock then
    reasons = reasons or {}
    for name in pairs(stock.reasons) do reasons[name] = true end
    stop = stop or stock.stop
    move = stock.move
    buttons = stock.buttons
  end
  -- The remembrance (hack/flashback.lua, D061-8): every seat but Chronos holds still.
  if type(self.FlashbackHolds) == "function" and self:FlashbackHolds(seat) then
    reasons = reasons or {}
    reasons.flashback = true
    stop = true
  end
  if type(self.CutsceneBarrierBlocks) == "function" and self:CutsceneBarrierBlocks(seat) then
    reasons = reasons or {}
    reasons.cutsceneBarrier = true
    stop = true
  end
  if type(self.CutsceneBlock) == "function" then
    local frozen, by = self:CutsceneBlock()
    if frozen then
      reasons = reasons or {}
      reasons.cutscene = by and (by.seat .. ":" .. tostring(by.name)) or true
      stop = true
    end
  end
  if not reasons then return nil end
  local first = reasons.talk and "talk" or reasons.cutsceneBarrier and "cutsceneBarrier" or reasons.flashback and "flashback" or reasons.cutscene and "cutscene"
  if not first then
    for name in pairs(reasons) do if not first or name < first then first = name end end
  end
  return { reasons = reasons, stop = stop or nil, move = (stop or move) or nil, buttons = not stop and buttons or nil,
    first = first }
end

-- A seat's input under its block: neutral when stopped; else movement zero
-- when move is blocked and the blocked buttons cleared. Aim is kept.
function Part.blockedState(block, state)
  state = state or {}
  if block.stop then
    return { moveX = 0, moveY = 0, buttons = 0, aimX = state.aimX, aimY = state.aimY }
  end
  local out = {}
  for key, value in pairs(state) do out[key] = value end
  if block.move then out.moveX, out.moveY = 0, 0 end
  local buttons = out.buttons or 0
  for name in pairs(block.buttons or {}) do
    local bit = Actions.bit(name)
    if bit and math.floor(buttons / bit) % 2 == 1 then buttons = buttons - bit end
  end
  out.buttons = buttons
  -- taps: press counts in action order (bit 2^(i-1) is index i)
  if type(out.taps) == "table" and block.buttons then
    local taps = {}
    for index, n in pairs(out.taps) do taps[index] = n end
    for name in pairs(block.buttons) do
      local bit = Actions.bit(name)
      for index = 1, Actions.COUNT do
        if bit == 2 ^ (index - 1) then taps[index] = 0 end
      end
    end
    out.taps = taps
  end
  return out
end

-- Status row: the blocked seats with their reasons and the neutral inputs counted.
function Game:SeatInputBlockLine()
  local parts = {}
  local seats = {}
  for seat in pairs(self.session and self.session.slots or {}) do seats[#seats + 1] = seat end
  table.sort(seats)
  for _, seat in ipairs(seats) do
    local block = self:SeatInputBlock(seat)
    if block then
      local names = {}
      for name in pairs(block.reasons) do names[#names + 1] = name end
      table.sort(names)
      parts[#parts + 1] = seat .. ":" .. table.concat(names, "+")
    end
  end
  return ("seatInputBlock %s neutralInputs=%d"):format(#parts > 0 and table.concat(parts, ",") or "none",
    self.seatBlockedInputs or 0)
end

function Game:SubmitInput(tick, playerId, state)
  local slot = self.session.slots[playerId]
  if not slot or not Session.slotOnline(slot) then
    return false, "seat " .. playerId .. " is disconnected"
  end
  -- Audit B #5: while the authority blocks the seat (Game:SeatInputBlock), its
  -- input is neutral (the stock blocks its one player the same way).
  local block = self:SeatInputBlock(playerId)
  if block then
    state = Part.blockedState(block, state)
    self.seatBlockedInputs = (self.seatBlockedInputs or 0) + 1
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
