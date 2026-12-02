-- Status lines of the Game for status.txt (hack/menu.lua): the night and
-- the bodies line. Part of the Game class (hack/game.lua).

local GuestInput = import("hack/guest_input.lua")
local Session = import("protocol/session.lua")
local WorldNight = import("hack/world_night.lua")
local Down = import("hack/down.lua")
local ShotGuard = import("hack/shot_guard.lua")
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

-- One field per roster seat, the same for every seat (D049):
-- <seat>:<name>:<input channel status> [id=<unit>:x=..:y=..] [appliedSeq=..]
-- [down] [stock] (stock: the retail player unit is this seat's), then the
-- representative and the save guard.
function Game:BodyReport()
  local parts = { "bodies" }
  local room = self:ActiveRoom(rom.game)
  local map = room and room.Name or self.map
  if map then parts[#parts + 1] = "map=" .. map end
  local slots = self.session and self.session.slots or {}
  local seats = {}
  for seat in pairs(slots) do seats[#seats + 1] = seat end
  table.sort(seats)
  local stockSeat = self:StockSeat()
  for _, seat in ipairs(seats) do
    local slot = slots[seat]
    local hero = self:SeatHero(seat)
    local field = seat .. ":" .. slot.name .. ":" .. tostring(self:InputStatus(seat)):gsub("%s", "_")
    if hero and hero.ObjectId then field = field .. " id=" .. hero.ObjectId .. positionText(self, hero.ObjectId) end
    local applied = self:InputApplied(seat)
    if hero and applied then field = field .. " appliedSeq=" .. applied end
    local guest = GuestInput.states(self)[seat]
    if guest and hero and not Session.slotOnline(slot) and guest.offlineBatch then field = field .. " offlineBatch=" .. guest.offlineBatch end
    if guest and hero and guest.load and guest.publication then
      field = field .. " load=" .. guest.load .. " publication=" .. guest.publication
    end
    if guest and hero and guest.staffStatus then field = field .. " staff=" .. guest.staffStatus end
    if hero and Down.active(self, rom.game, hero) then field = field .. " down" end
    if seat == stockSeat then field = field .. " stock" end
    parts[#parts + 1] = field
  end
  parts[#parts + 1] = "representative=" .. tostring(self:RepresentativeSeat() or "none")
  parts[#parts + 1] = self:SaveGuardLine()
  if type(self.WorldBuyLine) == "function" then parts[#parts + 1] = self:WorldBuyLine():gsub("^worldBuy ", "worldBuy=") end
  if type(self.GiftLine) == "function" then parts[#parts + 1] = self:GiftLine():gsub("^teamGift ", "teamGift=") end
  if type(self.H2TSaveLine) == "function" then parts[#parts + 1] = self:H2TSaveLine():gsub("^h2tSave ", "h2tSave=") end
  return table.concat(parts, " ")
end

function Game:SavedGamesRedirectLine()
  return ShotGuard.savedGamesLine(rom and rom.data)
end


return Part
