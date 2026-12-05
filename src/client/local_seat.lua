-- The guest's local hero (play client, no session): the stock pad sampler
-- for its own seat, its position and facing, and the own seat HUD
-- (client/own_seat.lua). Part of the Game class (hack/game.lua).

local SeatContext = import("hack/seat_context.lua")
local HubRoom = import("hack/hub_room.lua")
local HostInput = import("hack/host_input.lua")
local Aim = import("hack/aim.lua")
local Session = import("protocol/session.lua")
local Util = import("hack/game_util.lua")
local finite = Util.finite

local Part = { methods = {} }
local Game = Part.methods

-- Guest view (play client, no session): the local stock hero is this seat's
-- prediction (client/own_seat.lua). The same checked stock pad sampler as the
-- authority's first seat (hack/host_input.lua) drives it from CLI samples, so
-- a CLI sample takes the stock sampling path of a real pad. The owner is the
-- local hero of the room the guest gate started (room.H2TGuestStarted).
function Game:UpdateLocalPad()
  if self.session then return end
  self.localPad = self.localPad or { slot = Session.newSlot("local") }
  self:EnforceAimMode()
  HostInput.update(self, rom.data)
  local state = self.hostInput
  return state and (state.failure or state.phase) or "waiting for a started room and hero", state and state.applied
end

-- D125: production closed-loop local pad driver for authority-paused own-seat
-- tracking (e.g., seatNav), using the exact same native virtual-pad movement
-- pipeline as the authority without depending on testpkg.
function Game:LocalPadReady()
  local state = self.hostInput
  return self.localPad ~= nil and type(state) == "table" and state.phase == "ready" and not state.failure
end

function Game:DriveLocalPad(moveX, moveY, seq)
  if not self.localPad then return false, "no local pad" end
  local frame = {
    seq = seq,
    moveX = moveX or 0,
    moveY = moveY or 0,
    aimX = 0,
    aimY = 0,
    buttons = 0,
  }
  return HostInput.submit(self, frame)
end

-- D125/D135: production local virtual-pad submission for AI companion / scripted
-- guest input (promoted from tools/testpkg/own_input.lua so packaged releases
-- drive the local stock hero without testpkg).
function Game:SubmitLocalPad(state, seq)
  if not self.localPad then return false, "no local pad" end
  local frame = {
    seq = seq,
    moveX = state.moveX or 0,
    moveY = state.moveY or 0,
    aimX = state.aimX or 0,
    aimY = state.aimY or 0,
    buttons = state.buttons or 0,
  }
  return HostInput.submit(self, frame)
end

function Game:PadRoomReady(room)
  if self.localPad then
    if type(room) ~= "table" then return false end
    if room.H2TGuestStarted == true then return true end
    local g = rom and rom.game
    return type(g) == "table" and room == g.CurrentHubRoom and HubRoom.isMap(g, room.Name)
      and type(g.SessionMapState) == "table" and g.SessionMapState.DeferredObstacleInitializationFinished == true
  end
  return self:LoadedRoom(room)
end

function Game:LocalHeroLocation()
  local id = self:HeroId()
  if type(id) ~= "number" then return end
  local ok, p = pcall(rom.game.GetLocation, { Id = id })
  if ok and type(p) == "table" and finite(p.X) and finite(p.Y) then return p.X, p.Y end
end

-- The local hero's stock facing (GetAngle), for own seat reconciliation.
function Game:LocalHeroFacing()
  return Aim.facing(rom.game, self:HeroId())
end

-- The local run's stock fire counts by weapon (CombatLogic.lua:3196, one
-- per fire of the local hero), for the own seat's action readback
-- (Own.localActions).
function Game:LocalWeaponFires()
  local run = rom.game.CurrentRun
  return type(run) == "table" and run.WeaponsFiredRecord or nil
end

-- Own seat HUD (client/own_seat.lua): shows the authority hud[seat] on the
-- local hero and redraws the stock HUD. Display values only: the local hero
-- stays invulnerable, the gate keeps BlockHeroDeath, and no damage or death
-- path runs. Returns the local readback and the number of writes.
function Game:ApplyOwnHud(values)
  local g = rom.game
  local hero = SeatContext.taskHero(g)
  if type(hero) ~= "table" then return nil, 0 end
  local writes = 0
  if hero.Health ~= values.hp or hero.MaxHealth ~= values.mhp then
    hero.Health, hero.MaxHealth = values.hp, values.mhp
    if type(g.UpdateHealthUI) == "function" and type(g.thread) == "function" then pcall(g.thread, g.UpdateHealthUI) end
    writes = writes + 1
  end
  if values.mmp > 0 and (hero.Mana ~= values.mp or hero.MaxMana ~= values.mmp) then
    hero.Mana, hero.MaxMana = values.mp, values.mmp
    if type(g.UpdateManaMeterUI) == "function" then pcall(g.UpdateManaMeterUI) end
    writes = writes + 1
  end
  return { hp = hero.Health, mhp = hero.MaxHealth, mp = hero.Mana, mmp = hero.MaxMana,
    tooltip = g.CurrentRun.TooltipHeroHealth }, writes
end


return Part
