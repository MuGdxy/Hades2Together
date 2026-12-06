-- D137 v0.2.0 Source-Agnostic Input Routing & Per-Seat Lock Registry.
-- Part of the Game class (hack/game.lua).
--
-- Purges legacy virtual-gamepad samplers (host_input.lua, guest_input.lua,
-- aim.lua, protocol/actions.lua, client/input.lua, h2t_active_*, h2t_local_device).
-- All peripheral reads stay strictly inside Layer-1 `src/input/phi.lua`;
-- all authority/client boundaries route as validated D137 messages (§2.2).

local Phi = import("input/phi.lua")
local Messages = import("protocol/messages.lua")
local Session = import("protocol/session.lua")

local Part = { methods = {} }
local Game = Part.methods

-- Samples live Leaf-1 peripherals strictly through Layer-1 Phi (client only).
function Game:SampleIntent(adapter, opts)
  local g = rom and rom.game
  if type(g) ~= "table" then return Phi.empty() end
  local heroId = self:HeroId()
  local heroPose = nil
  if heroId and type(self.location) == "function" then
    local hx, hy = self:location(heroId)
    if Phi.finite(hx) and Phi.finite(hy) then
      heroPose = { x = hx, y = hy }
    end
  end
  local callOpts = {}
  if type(opts) == "table" then
    for k, v in pairs(opts) do callOpts[k] = v end
  end
  callOpts.heroId = heroId
  return Phi.sampleHardware(adapter, g, heroPose, callOpts)
end

-- Pure unit facing setter (replaces legacy hack/aim.lua Aim.face without touching UseMouse).
function Game:FaceUnit(id, angle)
  local g = rom and rom.game
  if type(g) ~= "table" or type(id) ~= "number" or not Phi.finite(angle) then return false end
  self.facingState = self.facingState or { faced = 0, faceFailed = 0 }
  local ok = pcall(function()
    if type(g.SetAngle) == "function" then g.SetAngle({ Id = id, Angle = angle }) end
    if type(g.SetGoalAngle) == "function" then g.SetGoalAngle({ Id = id, Angle = angle, CompleteAngle = true }) end
  end)
  if ok then
    self.facingState.faced = self.facingState.faced + 1
    self.facingState.lastAngle, self.facingState.lastId = angle, id
  else
    self.facingState.faceFailed = self.facingState.faceFailed + 1
  end
  return ok
end

-- Pad-less seat channel classification (binding fact only; no virtual gamepad sampler).
function Game:InputChannel(seat)
  if seat ~= nil and seat == self:StockSeat() then return "stock" end
  local native = rom and rom.data
  if type(native) == "table" and type(native.h2t_guest_owner) == "function" and type(native.h2t_guest_capacity) == "function" then
    return "guest"
  end
  return nil
end

function Game:InputStatus(seat)
  local kind = self:InputChannel(seat)
  if kind == "stock" then
    return self:SeatHero(seat) and "ready" or "waiting for room"
  end
  local state = self.guestInputs and self.guestInputs[seat]
  return state and (state.reason or "pending") or (kind and "awaiting room owner" or "unsupported")
end

function Game:UpdateInputOwner()
  if self.session and Session.isAuthority(self.session) then
    self:RefreshSeatContext()
    if type(self.UpdateGuestSeats) == "function" then
      self:UpdateGuestSeats(rom and rom.data or nil)
    end
  end
end

-- Unified seat input lock registry (B13): every authority lock source in
-- priority order (`first` selects the highest-priority active source, else the
-- alphabetically first stock reason). Each entry returns nil when inactive, or
-- { reasons = { [name] = true|tag }, stop = bool?, move = bool?, channels = table? }.
Part.LOCK_SOURCES = {
  {
    name = "talk",
    check = function(self, seat)
      if type(self.TalkBlocks) == "function" and self:TalkBlocks(seat) then
        return { reasons = { talk = true }, stop = true }
      end
    end,
  },
  {
    name = "cutsceneBarrier",
    check = function(self, seat)
      if type(self.CutsceneBarrierBlocks) == "function" and self:CutsceneBarrierBlocks(seat) then
        return { reasons = { cutsceneBarrier = true }, stop = true }
      end
    end,
  },
  {
    name = "flashback",
    check = function(self, seat)
      if type(self.FlashbackHolds) == "function" and self:FlashbackHolds(seat) then
        return { reasons = { flashback = true }, stop = true }
      end
    end,
  },
  {
    name = "cutscene",
    check = function(self)
      if type(self.CutsceneBlock) == "function" then
        local frozen, by = self:CutsceneBlock()
        if frozen then
          return { reasons = { cutscene = by and (by.seat .. ":" .. tostring(by.name)) or true }, stop = true }
        end
      end
    end,
  },
  {
    name = "seatNav",
    check = function(self, seat)
      if type(self.SeatNavBlocks) == "function" and self:SeatNavBlocks(seat) then
        return { reasons = { seatNav = true }, stop = true }
      end
    end,
  },
  {
    name = "stock",
    check = function(self, seat)
      if type(self.SeatStockBlocks) == "function" then
        return self:SeatStockBlocks(seat)
      end
    end,
  },
}

-- Per-seat input block state (audit B #5, B13).
function Game:SeatInputBlock(seat)
  local reasons, stop, move, buttons, first
  for _, src in ipairs(Part.LOCK_SOURCES) do
    local res = src.check(self, seat)
    if type(res) == "table" and type(res.reasons) == "table" then
      reasons = reasons or {}
      for name, value in pairs(res.reasons) do reasons[name] = value end
      if res.stop then stop = true end
      if res.move then move = true end
      if res.buttons then
        buttons = buttons or {}
        for ctrl, flag in pairs(res.buttons) do buttons[ctrl] = flag end
      end
      if not first and src.name ~= "stock" then first = src.name end
    end
  end
  if not reasons then return nil end
  if not first then
    for name in pairs(reasons) do if not first or name < first then first = name end end
  end
  return {
    reasons = reasons,
    stop = stop or nil,
    move = (stop or move) or nil,
    buttons = not stop and buttons or nil,
    first = first,
  }
end

-- Maps stock retail control lock names to semantic D137 hold channels & action kinds.
local BLOCK_TO_CHANNEL = {
  Attack1 = "cast",
  Use = "use",
  Rush = "sprint",
  Shout = "hex",
}

local BLOCK_TO_ACTION_SLOT = {
  Attack1 = "cast",
  Attack2 = "primary",
  Attack3 = "special",
  Shout = "hex",
}

-- Applies a seat block to a canonical Layer-1 Intent without hardware bitmasks.
function Part.blockIntent(block, intent)
  intent = intent or Phi.empty()
  if type(block) ~= "table" then return intent end
  if block.stop then
    local neutral = Phi.empty()
    neutral.aimAngle = intent.aimAngle
    neutral.aimPoint = intent.aimPoint
    return neutral
  end
  local out = {
    move = block.move and { x = 0, y = 0 } or { x = intent.move.x, y = intent.move.y },
    aimAngle = intent.aimAngle,
    aimPoint = intent.aimPoint,
    markedTargetKeys = intent.markedTargetKeys,
    targetStack = intent.targetStack,
    holds = {},
    actions = {},
    sprintTransition = block.move and nil or intent.sprintTransition,
  }
  local blockedChannels = {}
  local blockedSlots = {}
  local dashBlocked = false
  local useBlocked = false
  for ctrl, flag in pairs(block.buttons or {}) do
    if flag then
      if BLOCK_TO_CHANNEL[ctrl] then blockedChannels[BLOCK_TO_CHANNEL[ctrl]] = true end
      if BLOCK_TO_ACTION_SLOT[ctrl] then blockedSlots[BLOCK_TO_ACTION_SLOT[ctrl]] = true end
      if ctrl == "Rush" then dashBlocked = true end
      if ctrl == "Use" then useBlocked = true end
    end
  end
  for _, ch in ipairs(Phi.HOLD_CHANNELS) do
    out.holds[ch] = (not blockedChannels[ch]) and (intent.holds and intent.holds[ch] == true) or false
  end
  for i = 1, #(intent.actions or {}) do
    local act = intent.actions[i]
    local blocked = false
    if act.kind == "dash" and dashBlocked then blocked = true
    elseif act.kind == "interact" and useBlocked then blocked = true
    elseif act.slot and blockedSlots[act.slot] then blocked = true end
    if not blocked then
      out.actions[#out.actions + 1] = act
    end
  end
  return out
end

-- Routes a validated D137 boundary message on the authority side.
function Game:RouteBoundary(seat, msg)
  if not self.session or not Session.isAuthority(self.session) then
    return false, "requires authority"
  end
  local slot = self.session.slots[seat]
  if not slot or not Session.slotOnline(slot) then
    return false, "seat " .. tostring(seat) .. " is disconnected"
  end
  if type(self.SeatIsDown) == "function" and self:SeatIsDown(seat) then
    return false, "seat " .. tostring(seat) .. " is down"
  end
  if not Messages.validateD137(msg) or msg.env.seat ~= seat then
    return false, "invalid D137 boundary"
  end
  local block = self:SeatInputBlock(seat)
  if block and block.stop and (msg.t == "E_POSE" or msg.t == "E_ATK_FIRE" or msg.t == "E_ATK_CHARGE_START" or msg.t == "E_INTERACT") then
    self.seatBlockedInputs = (self.seatBlockedInputs or 0) + 1
    return false, "seat_blocked:" .. tostring(block.first)
  end
  if msg.t == "E_INTERACT" and type(self.HandleInteract) == "function" then
    return self:HandleInteract(seat, msg)
  end
  return true
end

-- Status row: blocked seats and neutral boundary count.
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

return Part
