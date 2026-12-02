-- Status lines of the Game for status.txt (hack/menu.lua): the night and
-- the bodies line. Part of the Game class (hack/game.lua).

local GuestInput = import("hack/guest_input.lua")
local WorldNight = import("hack/world_night.lua")
local PrimaryDown = import("hack/primary_down.lua")
local Util = import("hack/game_util.lua")
local stockId = Util.stockId
local roomInstance = Util.roomInstance

local Part = { methods = {} }
local Game = Part.methods

function Game:NightStatus()
  local game = rom.game
  local room = self:ActiveRoom(game)
  local load = room and stockId(self:HeroId()) and self:LoadedRoom(room)
  local status = WorldNight.observe(self, game, load or nil)
  if load then status.roomId = roomInstance(self, load) end
  return status
end

local function positionText(self, id)
  local x, y = self:location(id)
  if x == nil then
    return ":location=unavailable"
  end
  return string.format(":x=%d:y=%d", math.floor(x), math.floor(y))
end

function Game:BodyReport()
  local heroId = self:BindHero(self.hostSeat)
  local parts = { "bodies hero=" .. (heroId and tostring(heroId) .. positionText(self, heroId) or "absent") }
  if PrimaryDown.active(self, rom.game) then parts[#parts + 1] = "primary=down" end
  if self.hostInput then
    parts[#parts + 1] = "hostInput=" .. (self.hostInput.failure or self.hostInput.phase)
    if heroId and self.hostInput.applied then
      parts[#parts + 1] = "appliedSeq=" .. self.hostInput.applied
    end
  end
  local room = self:ActiveRoom(rom.game)
  local map = room and room.Name or self.map
  if map then
    parts[#parts + 1] = "map=" .. map
  end
  for _, playerId in ipairs(GuestInput.seats(self.hostSeat, self.session and self.session.slots)) do
    local slot = self.session and self.session.slots[playerId]
    local guest = GuestInput.states(self)[playerId]
    if slot and guest then
      local unit = self:BoundGuestUnit(playerId)
      local position = unit and (" id=" .. unit.ObjectId .. positionText(self, unit.ObjectId)) or ""
      local receipt = unit and guest.sequence and (" appliedSeq=" .. guest.sequence) or ""
      local idle = unit and not slot.connected and guest.offlineBatch and (" offlineBatch=" .. guest.offlineBatch) or ""
      local binding = unit and (" load=" .. guest.load .. " publication=" .. guest.publication) or ""
      local staff = unit and guest.staffStatus and (" staff=" .. guest.staffStatus) or ""
      parts[#parts + 1] = playerId .. ":" .. slot.name .. ":" .. (guest.reason or "pending") .. position .. receipt .. idle .. binding .. staff
    elseif slot and slot.connected then
      local pending = GuestInput.supports(rom.data, playerId)
      parts[#parts + 1] = playerId .. ":" .. slot.name .. (pending and ":awaiting room owner" or ":unsupported")
    end
  end
  return table.concat(parts, " ")
end


return Part
