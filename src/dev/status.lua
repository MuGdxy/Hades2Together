-- Pure Layer-3 read-only diagnostic projection (V_diag) for status.txt
-- (hack/menu.lua): the night and the bodies line. Part of the Game class (hack/game.lua).
-- D137: strictly read-only Layer-3 diagnostic projection (zero deleted-module deps).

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

-- Pure read-only diagnostic report for every roster seat (V_diag).
function Game:BodyReport()
  local parts = { "bodies" }
  local room = self:ActiveRoom(rom.game)
  local map = room and room.Name or self.map
  if map then parts[#parts + 1] = "map=" .. map end
  local slots = self.session and self.session.slots or {}
  local seats = {}
  for seat in pairs(slots) do seats[#seats + 1] = seat end
  table.sort(seats)
  local stockSeat = type(self.StockSeat) == "function" and self:StockSeat() or nil
  for _, seat in ipairs(seats) do
    local slot = slots[seat]
    local hero = type(self.SeatHero) == "function" and self:SeatHero(seat) or nil
    local statusText = type(self.InputStatus) == "function" and tostring(self:InputStatus(seat)) or "ok"
    local field = seat .. ":" .. slot.name .. ":" .. statusText:gsub("%s", "_")
    if hero and hero.ObjectId then field = field .. " id=" .. hero.ObjectId .. positionText(self, hero.ObjectId) end
    local applied = type(self.InputApplied) == "function" and self:InputApplied(seat) or nil
    if hero and applied then field = field .. " appliedSeq=" .. applied end
    local seatMeta = (type(self.guestInputs) == "table" and self.guestInputs[seat])
      or (type(self.seatDiag) == "table" and self.seatDiag[seat]) or nil
    if seatMeta and hero and seatMeta.load and seatMeta.publication then
      field = field .. " load=" .. seatMeta.load .. " publication=" .. seatMeta.publication
    end
    if hero and Down.active(self, rom.game, hero) then field = field .. " down" end
    if seat == stockSeat then field = field .. " stock" end
    parts[#parts + 1] = field
  end
  local rep = type(self.RepresentativeSeat) == "function" and self:RepresentativeSeat() or nil
  parts[#parts + 1] = "representative=" .. tostring(rep or "none")
  if type(self.SaveGuardLine) == "function" then parts[#parts + 1] = self:SaveGuardLine() end
  if type(self.WorldBuyLine) == "function" then parts[#parts + 1] = self:WorldBuyLine():gsub("^worldBuy ", "worldBuy=") end
  if type(self.GiftLine) == "function" then parts[#parts + 1] = self:GiftLine():gsub("^teamGift ", "teamGift=") end
  if type(self.H2TSaveLine) == "function" then parts[#parts + 1] = self:H2TSaveLine():gsub("^h2tSave ", "h2tSave=") end
  return table.concat(parts, " ")
end

function Game:SavedGamesRedirectLine()
  return ShotGuard.savedGamesLine(rom and rom.data)
end

return Part
