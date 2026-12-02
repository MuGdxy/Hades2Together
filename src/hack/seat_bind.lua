-- Guest seat heroes: the native unit bound to each guest seat, its spawn
-- point, staff and the seat hero table of the run. Part of the Game class (hack/game.lua).

local GuestInput = import("hack/guest_input.lua")
local SeatContext = import("hack/seat_context.lua")
local Session = import("protocol/session.lua")
local Util = import("hack/game_util.lua")
local MAIN_HUB = Util.MAIN_HUB
local finite = Util.finite
local stockName = Util.stockName
local stockId = Util.stockId

local Part = { methods = {} }
local Game = Part.methods

-- The binding layer (no host seat, D048/D049). The engine has one retail
-- player unit; stockSeat is the seat it belongs to: the first seat that
-- joined, kept while that seat is in the roster (a disconnect does not move
-- it: the unit is that seat's, like a guest unit is its seat's). Every other
-- seat gets a native guest unit. Above this layer seats are not told apart:
-- callers ask for Game:SeatHero(seat).
function Game:StockSeat()
  local slots = self.session and self.session.slots
  if not slots then return nil end
  if self.stockSeat and slots[self.stockSeat] then return self.stockSeat end
  local first
  for seat, slot in pairs(slots) do
    if Session.slotOnline(slot) and (not first or seat < first) then first = seat end
  end
  self.stockSeat = first
  return first
end

-- The loaded room, the retail player unit's hero and the map load, when the
-- unit is attached in a room that is not being left (what the seat input
-- channels and the guest units bind to).
function Game:SeatWorld()
  if not self.session or not Session.isAuthority(self.session) then return end
  local g = rom.game
  local hero, room = self:StockHero(), self:ActiveRoom(g)
  local load = g.SessionState and g.SessionState.MapLoads
  if room and not room.Leaving and hero and type(hero.ObjectId) == "number" and hero.ObjectId > 0
    and stockId(load) then
    return room, hero, load
  end
end

-- The hero table of `seat` in this room, or nil.
function Game:SeatHero(seat)
  if seat ~= nil and seat == self:StockSeat() then
    local g = rom and rom.game
    if g and (self.map or g.CurrentHubRoom) and not self:ActiveRoom(g) then return end
    return self:StockHero()
  end
  return self:BoundGuestUnit(seat)
end

function Game:BindHero(seat)
  local hero = self:SeatHero(seat)
  return hero and hero.ObjectId
end

-- The native guest unit of a seat that is not the stock seat, if bound here.
function Game:BoundGuestUnit(playerId)
  if playerId == self:StockSeat() then return end
  local state = GuestInput.states(self)[playerId]
  if not state or not state.actor then return end
  local game = rom.game
  local room = self:ActiveRoom(game)
  -- The stock hero table, not the running task's seat (seat context).
  local stock = self:StockHero()
  if not room or room ~= state.room or stock ~= state.hero
      or not game.SessionState or game.SessionState.MapLoads ~= state.load then return end
  local bound = GuestInput.actor(rom.data, playerId)
  if bound and bound.id == state.id and bound.actor == state.actor and bound.load == state.load
    and state.actor.ObjectId == state.id and state.actor ~= stock then
    return state.actor
  end
end

function Game:ReleaseGuestSpawnPoint(state)
  local g, point = rom.game, state.spawnMarker
  state.spawnMarker = nil
  -- Unloading a room destroys its markers; an ID may belong to the next map.
  if point and self:ActiveRoom(g) == state.room and g.SessionState and g.SessionState.MapLoads == state.load
    and g.IdExists({ Id = point }) and g.GetName({ Id = point }) == "InvisibleTarget" then
    g.Destroy({ Id = point })
  end
end

function Game:GuestSpawnPoint(hero, joining)
  local g = rom.game
  local occupied = {}
  local room = joining and joining.room or self:ActiveRoom(g)
  local load = joining and joining.load or (g.SessionState and g.SessionState.MapLoads)
  local function occupy(id)
    if not g.IdExists({ Id = id }) then return false end
    local x, y = self:location(id)
    if not finite(x) or not finite(y) then return false end
    occupied[#occupied + 1] = { x, y }
    return true
  end
  local function separated(x, y, clearance)
    for _, xy in ipairs(occupied) do
      if (xy[1] - x)^2 + (xy[2] - y)^2 <= clearance * clearance then return false end
    end
    return true
  end
  if not occupy(hero) then return end
  for _, guest in pairs(GuestInput.states(self)) do
    if guest ~= joining and guest.room == room and guest.load == load then
      -- Include offline actors and joins queued for the same native input return.
      local id = guest.id or guest.pendingSpawn or guest.spawnMarker
      if id and not occupy(id) then return end
    end
  end
  local function usable(point)
    if not stockId(point) or not g.IdExists({ Id = point }) then return false end
    local x, y = self:location(point)
    return finite(x) and finite(y) and separated(x, y, 0)
      and g.IsLocationBlocked({ Id=point, CheckUnits=true }) == false
  end
  local id = g.GetClosest({ Id = hero, DestinationName = "SpawnPoints", RequiredLocationUnblocked = true })
  if usable(id) then return id end
  local available = {}
  for _, point in ipairs(g.GetIds({ Name = "SpawnPoints" }) or {}) do
    if point ~= id and usable(point) then available[#available + 1] = point end
  end
  if #available > 0 then
    local closest = g.GetClosest({ Id = hero, DestinationIds = available })
    for _, point in ipairs(available) do
      if point == closest then return point end
    end
  end
  -- Story rooms may provide fewer original spawn markers than there are
  -- guests. The stock guest owner still needs a real, free world object ID.
  if not joining or type(g.SpawnObstacle) ~= "function" or type(g.Destroy) ~= "function"
    or type(g.GetName) ~= "function" then return end
  if joining.spawnMarker then
    if usable(joining.spawnMarker) then return joining.spawnMarker end
    self:ReleaseGuestSpawnPoint(joining)
  end
  local hx, hy = occupied[1][1], occupied[1][2]
  for _, radius in ipairs({ 128, 224, 320 }) do
    for octant = 0, 7 do
      local angle = octant * math.pi / 4
      local dx, dy = math.floor(radius * math.cos(angle) + 0.5), math.floor(radius * math.sin(angle) + 0.5)
      if separated(hx + dx, hy + dy, 80) and g.IsLocationBlocked({ Id = hero,
        OffsetX = dx, OffsetY = dy, CheckUnits = true }) == false then
        local marker = g.SpawnObstacle({ Name = "InvisibleTarget", Group = "Scripting",
          LocationX = hx + dx, LocationY = hy + dy })
        if not stockId(marker) then return end
        joining.spawnMarker = marker
        local mx, my = self:location(marker)
        if finite(mx) and finite(my) and separated(mx, my, 80) and usable(marker) then return marker end
        self:ReleaseGuestSpawnPoint(joining)
      end
    end
  end
end

function Game:EquipGuestStaff(state)
  local g, native = rom.game, state.native
  if not native or not native.h2t_guest_equip_staff then return "guest weapon binding unavailable" end
  local actor = self:BoundGuestUnit(state.seatId)
  if not actor or not actor.Weapons or not actor.Weapons.WeaponStaffSwing then return "guest has no default staff" end
  local sets = g.WeaponSets and g.WeaponSets.HeroWeaponSets
  if not sets or not sets.WeaponStaffSwing then return "stock staff set unavailable" end
  local function equip()
    return native.h2t_guest_equip_staff(state.seatId, state.load, state.publication, actor.ObjectId, sets.WeaponStaffSwing)
  end
  local status = equip()
  if status == "staff package not loaded" then
    g.LoadPackages({ Name="WeaponStaffSwing", IgnoreAssert=true })
    if self:BoundGuestUnit(state.seatId) ~= actor then return "guest weapon owner changed" end
    status = equip()
  end
  return status
end

function Game:GuestCombatRun(room)
  local stock = rom.game
  local run = stock.CurrentRun
  if not run or not room or room == stock.CurrentHubRoom or room.Name == MAIN_HUB
    or (stock.HubRoomData and stock.HubRoomData[room.Name])
    or (stock.SessionMapState and stock.SessionMapState.HandlingDeath)
    or (self:StockHero() and self:StockHero().IsDead) then return end
  return run
end

-- The original Thing destructor releases its attached Lua registry reference.
-- The seat's hero table lives for the run (hack/seat_context.lua createSeatHero, D047
-- P2): retail keeps CurrentRun.Hero across rooms and binds each room's unit to
-- it (SetupHeroObject). Its traits, health, mana and weapons stay with it; a
-- seat that went down in the room it left comes back with 1 HP (D026,
-- hack/guest_transition.lua). Outside a combat run (hub) the table is a fresh
-- CreateNewHero result, as before.
function Game:EnsureGuestActor(state)
  local binding = GuestInput.actor(state.native, state.seatId)
  if not binding or binding.id ~= state.id or binding.load ~= state.load then return false end
  if binding.empty and not state.attachAttempted then
    local g = rom.game
    if type(g.HeroData) ~= "table" or not stockName(g.HeroData.DefaultWeapon) then return false end
    state.attachAttempted = true
    local run = self:GuestCombatRun(state.room)
    local actor
    if run and state.run == run and state.slot then
      actor = SeatContext.createSeatHero(self:SeatContext(), g, run, state.slot)
    else
      actor = g.CreateNewHero(nil, { WeaponName = g.HeroData.DefaultWeapon })
    end
    if type(actor) ~= "table" or actor == state.hero then return false end
    actor.ObjectId = state.id
    if run and state.run == run and state.health then
      actor.Health = state.health.hp
      -- Old retained death records carried no maximum. In that case keep
      -- the table's maximum.
      actor.MaxHealth = state.health.maxHp or actor.MaxHealth
      if actor.Health and actor.Health > 0 then actor.IsDead = nil end
    end
    g.AttachLua({ Id = state.id, Table = actor })
    binding = GuestInput.actor(state.native, state.seatId)
    if not binding or binding.actor ~= actor or binding.id ~= state.id or binding.load ~= state.load then return false end
    state.actor = actor
  end
  return state.actor ~= nil and binding.actor == state.actor and binding.actor.ObjectId == state.id, state.attachError
end

return Part
