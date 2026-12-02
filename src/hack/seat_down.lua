-- Down seats (D026, D061-3, D080, D084; hack/down.lua): their registry hooks, the
-- alive check and the readback. One rule for every seat. Part of the Game
-- class (hack/game.lua).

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

-- True when `seat`'s hero is held down in this night.
function Game:SeatIsDown(seat)
  local hero = self:SeatHero(seat)
  return hero ~= nil and Down.active(self, rom.game, hero) ~= nil
end

-- The down seats, sorted (readbacks).
function Game:DownSeats()
  return Down.seats(self, rom.game)
end

-- down seats=<seat:standing|unbound|down|down+offline|offline|dead,...>
-- inert=<seat:down|offline,...> downs=<n> revived=<n> lastRevived=<seat>
-- ended=<seat>:<all-down|forced|retail>|none killHero=<n> killHeroAs=<seat>|none
function Game:DownLine()
  return Down.line(self, rom.game)
end

-- Registry hooks (owner "seatDown", Game:InstallHooks).
function Game:SeatDownHooks()
  local specs = {}
  for name, kind in pairs({ Kill = "kill", KillHero = "killHero", Damage = "damage", Heal = "health" }) do
    specs[#specs + 1] = { name, function(nextFn, ...) return Down[kind](self, rom.game, nextFn, ...) end }
  end
  return specs
end

-- Retail Kill under every hook (the night's end: a lethal hit left no seat
-- that is not down, hack/down.lua).
function Game:RetailKill(...)
  return Hooks.original(self:Hooks(), rom.game, "Kill")(...)
end


return Part
