-- The guest's local hero (play client, no session): the stock pad sampler
-- for its own seat, its position and facing, and the own seat HUD
-- (client/own_seat.lua). Part of the Game class (hack/game.lua).

local HostInput = import("hack/host_input.lua")
local Aim = import("hack/aim.lua")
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
  self.localPad = self.localPad or { slot = { connected = true, connectionGeneration = 1 } }
  self:EnforceAimMode()
  HostInput.update(self, rom.data)
  local state = self.hostInput
  return state and (state.failure or state.phase) or "waiting for a started room and hero", state and state.applied
end

function Game:PadRoomReady(room)
  if self.localPad then return type(room) == "table" and room.H2TGuestStarted == true end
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

-- The local hero's weapon fires by weapon name, for the own seat's action
-- readback (Own.localActions): an engine OnWeaponFired trigger of its own,
-- registered once per process (the stock handler, CombatLogic.lua:3142, can
-- stop before it counts WeaponsFiredRecord on a guest). The counts live on
-- the Game instance, which a hot reload keeps.
function Game:LocalWeaponFires()
  local g = rom.game
  self.localFireCounts = self.localFireCounts or {}
  if not self.localFireTrigger and type(g.OnWeaponFired) == "function" then
    self.localFireTrigger = true
    local game = self
    g.OnWeaponFired({ function(args)
      local run = rom.game.CurrentRun
      local hero = type(run) == "table" and run.Hero or nil
      local owner = type(args) == "table" and args.OwnerTable or nil
      if type(hero) == "table" and type(owner) == "table" and (owner == hero or owner.ObjectId == hero.ObjectId)
          and type(args.name) == "string" then
        game.localFireCounts[args.name] = (game.localFireCounts[args.name] or 0) + 1
      end
    end })
  end
  return self.localFireCounts
end

-- Own seat HUD (client/own_seat.lua): shows the authority hud[seat] on the
-- local hero and redraws the stock HUD. Display values only: the local hero
-- stays invulnerable, the gate keeps BlockHeroDeath, and no damage or death
-- path runs. Returns the local readback and the number of writes.
function Game:ApplyOwnHud(values)
  local g = rom.game
  local hero = g.CurrentRun and g.CurrentRun.Hero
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
