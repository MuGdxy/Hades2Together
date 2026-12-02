-- The downed primary (D026, hack/primary_down.lua): its stock wrappers and
-- the alive check. Part of the Game class (hack/game.lua).

local HubRoom = import("hack/hub_room.lua")
local PrimaryDown = import("hack/primary_down.lua")
local Session = import("protocol/session.lua")
local Util = import("hack/game_util.lua")
local gameCall = Util.gameCall

local Part = { methods = {} }
local Game = Part.methods

function Game:PrimaryAlive(room, hero)
  -- The stock return to the hub keeps the ended run's IsDead flag.
  if not HubRoom.isMap(rom.game, room.Name) then
    return not hero.IsDead and not PrimaryDown.active(self, rom.game, hero)
  end
  local ok, alive = gameCall("IsAlive", { Id = hero.ObjectId })
  return ok and alive == true
end

local primaryHooks = { Kill = "kill", KillHero = "killHero", Damage = "damage", Heal = "health", GetTargetId = "target" }

function Game:ObservePrimaryDown(kind, original, ...)
  return PrimaryDown[kind](self, rom.game, original, ...)
end

function Game:InstallPrimaryDown()
  if not self.session or not Session.isAuthority(self.session) then return end
  local stock = rom.game
  self.primaryDownHooks = self.primaryDownHooks or {}
  for name, kind in pairs(primaryHooks) do
    local original = stock[name]
    if not self.primaryDownHooks[name] and type(original) == "function" then
      self.primaryDownHooks[name] = original
      stock[name] = function(...) return self:ObservePrimaryDown(kind, original, ...) end
    end
  end
end


return Part
