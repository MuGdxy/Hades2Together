-- Small helpers shared by the parts of the Game class (hack/game.lua).

local HubRoom = import("hack/hub_room.lua")
local Messages = import("protocol/messages.lua")

local Util = {}

local MAIN_HUB = HubRoom.name

local function gameCall(name, args)
  local fn = rom and rom.game[name]
  if type(fn) ~= "function" then
    return nil
  end
  return pcall(fn, args)
end

local function finite(value)
  return type(value) == "number" and value == value and math.abs(value) < math.huge
end

local function stockName(value)
  return type(value) == "string" and #value > 0 and #value <= 128 and not value:find("[%z\1-\31\127]")
end

local function stockId(value)
  return Messages.validTick(value) and value > 0
end

local function activeEnemy(activeEnemies, id)
  local unit = activeEnemies[id]
  if type(unit) == "table" and unit.ObjectId == id and not unit.IsDead then return unit end
end

local function roomInstance(self, load)
  if not load.id then
    self.roomSerial = (self.roomSerial or 0) + 1
    load.id = self.roomSerial
  end
  return load.id
end

Util.MAIN_HUB, Util.gameCall, Util.finite, Util.stockName, Util.stockId = MAIN_HUB, gameCall, finite, stockName, stockId
Util.activeEnemy, Util.roomInstance = activeEnemy, roomInstance

return Util
