-- Down seats (D026, hack/down.lua): their registry hooks and the alive check.
-- Part of the Game class (hack/game.lua).

local HubRoom = import("hack/hub_room.lua")
local Down = import("hack/down.lua")
local Hooks = import("hack/hooks.lua")
local Util = import("hack/game_util.lua")
local gameCall = Util.gameCall

local Part = { methods = {} }
local Game = Part.methods

-- True when `hero` stands in `room`: not dead and not held down.
function Game:HeroStands(room, hero)
  -- The stock return to the hub keeps the ended run's IsDead flag.
  if not HubRoom.isMap(rom.game, room.Name) then
    return not hero.IsDead and not Down.active(self, rom.game, hero)
  end
  local ok, alive = gameCall("IsAlive", { Id = hero.ObjectId })
  return ok and alive == true
end

-- The down seat of `seat`'s hero, if any (status, readbacks).
function Game:SeatIsDown(seat)
  local hero = self:SeatHero(seat)
  return hero ~= nil and Down.active(self, rom.game, hero) ~= nil
end

-- Registry hooks (owner "seatDown", Game:InstallHooks).
function Game:SeatDownHooks()
  local specs = {}
  for name, kind in pairs({ Kill = "kill", KillHero = "killHero", Damage = "damage", Heal = "health",
      GetTargetId = "target" }) do
    specs[#specs + 1] = { name, function(nextFn, ...) return Down[kind](self, rom.game, nextFn, ...) end }
  end
  return specs
end

-- Retail Kill under every hook (the wipe after the last seat went down).
function Game:RetailKill(...)
  return Hooks.original(self:Hooks(), rom.game, "Kill")(...)
end


return Part
