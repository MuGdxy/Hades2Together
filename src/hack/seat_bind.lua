-- Guest seat heroes: the native unit bound to each guest seat, its spawn
-- point, staff and the seat hero table of the run. Part of the Game class (hack/game.lua).

local GuestInput = import("hack/guest_input.lua")
local Hooks = import("hack/hooks.lua")
local Personal = import("hack/seat_personal.lua")
local SeatContext = import("hack/seat_context.lua")
local Session = import("protocol/session.lua")
local Util = import("hack/game_util.lua")
local MAIN_HUB = Util.MAIN_HUB
local finite = Util.finite
local stockName = Util.stockName
local stockId = Util.stockId

local Part = { methods = {}, MAX_SPAWN_POINT_DIST = 350 }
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
  local hx, hy = occupied[1][1], occupied[1][2]
  local maxDistSq = Part.MAX_SPAWN_POINT_DIST * Part.MAX_SPAWN_POINT_DIST
  local function nearHero(x, y)
    local dx, dy = x - hx, y - hy
    return dx * dx + dy * dy <= maxDistSq
  end
  for _, guest in pairs(GuestInput.states(self)) do
    if guest ~= joining and guest.room == room and guest.load == load then
      -- Include offline actors and joins queued for the same native input return.
      local id = guest.id or guest.pendingSpawn or guest.spawnMarker
      if id and not occupy(id) then return end
    end
  end
  local function usable(point, requireNear)
    if not stockId(point) or not g.IdExists({ Id = point }) then return false end
    local x, y = self:location(point)
    return finite(x) and finite(y) and separated(x, y, 0)
      and (not requireNear or nearHero(x, y))
      and g.IsLocationBlocked({ Id=point, CheckUnits=true }) == false
  end
  -- D099: only accept map SpawnPoints within MAX_SPAWN_POINT_DIST of seat 1
  -- (prevents Crossroads Hub_Main respawn from placing seat 2 far off-screen
  -- instead of beside the respawn pool).
  local id = g.GetClosest({ Id = hero, DestinationName = "SpawnPoints", RequiredLocationUnblocked = true })
  if usable(id, true) then return id end
  local available = {}
  for _, point in ipairs(g.GetIds({ Name = "SpawnPoints" }) or {}) do
    if point ~= id and usable(point, true) then available[#available + 1] = point end
  end
  if #available > 0 then
    local closest = g.GetClosest({ Id = hero, DestinationIds = available })
    for _, point in ipairs(available) do
      if point == closest then return point end
    end
  end
  -- Story rooms (or Crossroads respawn pool) may provide no nearby original
  -- spawn markers. Spawn an isolated ring marker beside seat 1.
  if not joining or type(g.SpawnObstacle) ~= "function" or type(g.Destroy) ~= "function"
    or type(g.GetName) ~= "function" then return end
  if joining.spawnMarker then
    if usable(joining.spawnMarker, true) then return joining.spawnMarker end
    self:ReleaseGuestSpawnPoint(joining)
  end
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
        if finite(mx) and finite(my) and separated(mx, my, 80) and usable(marker, true) then return marker end
        self:ReleaseGuestSpawnPoint(joining)
      end
    end
  end
end

-- D099: after stock room entrances that teleport seat 1 from HeroStartPoint
-- to HeroEndPoint (e.g. RoomEntrancePortal / RoomEntrancePortalFields in
-- H_Intro), bring other live online seat heroes to nearby unblocked spots
-- around seat 1 so the party stands together cleanly.
function Game:AlignSeatsToRoomEntrance(room)
  if not self.session or not Session.isAuthority(self.session) then return 0 end
  local g = rom and rom.game
  if type(g) ~= "table" then return 0 end
  room = type(room) == "table" and room or self:ActiveRoom(g)
  if type(room) ~= "table" or not stockId(room.HeroEndPoint) then return 0 end
  local stockSeat = self:StockSeat()
  local stockHero = self:StockHero()
  if not stockSeat or type(stockHero) ~= "table" or not stockId(stockHero.ObjectId) then return 0 end
  local ax, ay = self:location(stockHero.ObjectId)
  if not finite(ax) or not finite(ay) then
    ax, ay = self:location(room.HeroEndPoint)
  end
  if not finite(ax) or not finite(ay) then return 0 end
  local teleport = (type(self.Hooks) == "function" and Hooks.original(self:Hooks(), g, "Teleport")) or g.Teleport
  if type(teleport) ~= "function" then return 0 end

  local maxDistSq = Part.MAX_SPAWN_POINT_DIST * Part.MAX_SPAWN_POINT_DIST
  local occupied = { { ax, ay } }
  local function separated(x, y, clearance)
    for _, xy in ipairs(occupied) do
      local dx, dy = xy[1] - x, xy[2] - y
      if dx * dx + dy * dy <= clearance * clearance then return false end
    end
    return true
  end

  local seats = self:OnlineSeats()
  local far = {}
  for _, seat in ipairs(seats) do
    if seat ~= stockSeat then
      local unit = self:SeatHero(seat)
      if type(unit) == "table" and stockId(unit.ObjectId) and not unit.IsDead
        and (type(g.IdExists) ~= "function" or g.IdExists({ Id = unit.ObjectId }) == true) then
        local ux, uy = self:location(unit.ObjectId)
        if finite(ux) and finite(uy) then
          local dx, dy = ux - ax, uy - ay
          if dx * dx + dy * dy > maxDistSq then
            far[#far + 1] = unit
          else
            occupied[#occupied + 1] = { ux, uy }
          end
        end
      end
    end
  end

  local moved = 0
  for _, unit in ipairs(far) do
    local tx, ty
    for _, radius in ipairs({ 112, 176, 240 }) do
      for octant = 0, 7 do
        local angle = octant * math.pi / 4
        local dx = math.floor(radius * math.cos(angle) + 0.5)
        local dy = math.floor(radius * math.sin(angle) + 0.5)
        local cx, cy = ax + dx, ay + dy
        local unblocked = type(g.IsLocationBlocked) ~= "function"
          or g.IsLocationBlocked({ Id = stockHero.ObjectId, OffsetX = dx, OffsetY = dy, CheckUnits = true }) == false
        if separated(cx, cy, 72) and unblocked then
          tx, ty = cx, cy
          break
        end
      end
      if tx then break end
    end
    if not tx then
      local angle = moved * math.pi / 2
      tx = math.floor(ax + 112 * math.cos(angle) + 0.5)
      ty = math.floor(ay + 112 * math.sin(angle) + 0.5)
    end
    local ok = pcall(teleport, { Id = unit.ObjectId, OffsetX = tx, OffsetY = ty })
    if ok then
      occupied[#occupied + 1] = { tx, ty }
      moved = moved + 1
    end
  end
  return moved
end

local function validPrimaryWeapon(g, name)
  if not stockName(name) or type(g.WeaponData) ~= "table" or type(g.WeaponData[name]) ~= "table" then return false end
  for _, weapon in ipairs(g.WeaponSets and g.WeaponSets.HeroPrimaryWeapons or {}) do
    if weapon == name then return true end
  end
  return false
end

local function applyPrimaryToHeroWeapons(g, hero, primary)
  local wdata = g.WeaponData or {}
  for _, other in ipairs(g.WeaponSets and g.WeaponSets.HeroPrimaryWeapons or {}) do
    if other ~= primary then
      hero.Weapons[other] = nil
      local otherData = wdata[other]
      if type(otherData) == "table" and otherData.SecondaryWeapon then
        hero.Weapons[otherData.SecondaryWeapon] = nil
      end
    end
  end
  hero.Weapons[primary] = true
  local pdata = wdata[primary]
  if type(pdata) == "table" and pdata.SecondaryWeapon then
    hero.Weapons[pdata.SecondaryWeapon] = true
  end
end

function Game:EquipGuestWeapon(state, preferredPrimary)
  local g = rom.game
  local native = state and state.native
  if not native then return "guest weapon binding unavailable" end
  if not native.h2t_guest_equip_weapon then
    if not native.h2t_guest_equip_staff then return "guest weapon binding unavailable" end
    local actor = self:BoundGuestUnit(state.seatId)
    if not actor or not actor.Weapons or not actor.Weapons.WeaponStaffSwing then return "guest has no default staff" end
    local sets = g.WeaponSets and g.WeaponSets.HeroWeaponSets
    if not sets or not sets.WeaponStaffSwing then return "stock staff set unavailable" end
    local function equip()
      return native.h2t_guest_equip_staff(state.seatId, state.load, state.publication, actor.ObjectId, sets.WeaponStaffSwing)
    end
    local status = equip()
    if status == "staff package not loaded" then
      g.LoadPackages({ Name = "WeaponStaffSwing", IgnoreAssert = true })
      if self:BoundGuestUnit(state.seatId) ~= actor then return "guest weapon owner changed" end
      status = equip()
    end
    return status
  end

  local actor = self:BoundGuestUnit(state.seatId)
  if not actor or type(actor.Weapons) ~= "table" then return "guest has no weapons table" end
  local primaries = g.WeaponSets and g.WeaponSets.HeroPrimaryWeapons or {}
  local sets = g.WeaponSets and g.WeaponSets.HeroWeaponSets
  local wdata = g.WeaponData
  if type(sets) ~= "table" or type(wdata) ~= "table" then return "stock weapon sets unavailable" end

  local primary = preferredPrimary
  if not primary then
    for _, candidate in ipairs(primaries) do
      if actor.Weapons[candidate] then primary = candidate; break end
    end
  end
  if not primary then primary = g.HeroData and g.HeroData.DefaultWeapon end
  if not stockName(primary) or type(wdata[primary]) ~= "table" then return "guest has no valid primary weapon" end
  if preferredPrimary then applyPrimaryToHeroWeapons(g, actor, primary) end

  local equipList, seenEquip = {}, {}
  local function addEquip(name)
    if stockName(name) and not seenEquip[name] then
      seenEquip[name] = true
      equipList[#equipList + 1] = name
    end
  end
  for _, name in ipairs(g.GameData and g.GameData.WeaponEquipOrder or { "WeaponBlink", "WeaponCast", "WeaponCastArm" }) do
    addEquip(name)
    for _, linked in ipairs(sets[name] or {}) do addEquip(linked) end
  end
  local extraNames = {}
  for name, enabled in pairs(actor.Weapons) do
    if enabled and stockName(name) then extraNames[#extraNames + 1] = name end
  end
  table.sort(extraNames)
  for _, name in ipairs(extraNames) do
    addEquip(name)
    for _, linked in ipairs(sets[name] or {}) do addEquip(linked) end
  end
  addEquip(primary)
  for _, linked in ipairs(sets[primary] or {}) do addEquip(linked) end

  local unequipList, seenUnequip = {}, {}
  local function addUnequip(name)
    if stockName(name) and not seenEquip[name] and not seenUnequip[name] then
      seenUnequip[name] = true
      unequipList[#unequipList + 1] = name
    end
  end
  for _, other in ipairs(primaries) do
    if other ~= primary then
      addUnequip(other)
      local otherData = wdata[other]
      if type(otherData) == "table" and otherData.SecondaryWeapon then addUnequip(otherData.SecondaryWeapon) end
      for _, linked in ipairs(sets[other] or {}) do addUnequip(linked) end
    end
  end

  local missingPackages = g.GameData and g.GameData.MissingPackages or {}
  local pkg = not missingPackages[primary] and primary or nil
  local function equip()
    return native.h2t_guest_equip_weapon(state.seatId, state.load, state.publication, actor.ObjectId, equipList, unequipList, pkg)
  end
  local status = equip()
  if status == "weapon package not loaded" and pkg and type(g.LoadPackages) == "function" then
    g.LoadPackages({ Name = pkg, IgnoreAssert = true })
    if self:BoundGuestUnit(state.seatId) ~= actor then return "guest weapon owner changed" end
    status = equip()
  end
  if status == "equipped" then
    state.equippedWeapon = primary
    local run = g.CurrentRun
    if type(run) == "table" and type(g.MapState) == "table" then
      SeatContext.scoped(self:SeatContext(), run, actor, function()
        g.MapState.EquippedWeapons = g.MapState.EquippedWeapons or {}
        for _, name in ipairs(unequipList) do g.MapState.EquippedWeapons[name] = nil end
        for _, name in ipairs(equipList) do g.MapState.EquippedWeapons[name] = true end
        local pdata = wdata[primary]
        if type(pdata) == "table" then
          if pdata.SprintDisableEffectName and type(g.SetWeaponProperty) == "function" then
            g.SetWeaponProperty({ WeaponName = "WeaponSprint", DestinationId = actor.ObjectId,
              Property = "DisableFireWithEffect2", Value = pdata.SprintDisableEffectName })
          end
          if pdata.MaxAmmo and type(g.ReloadAmmo) == "function" then
            pcall(g.ReloadAmmo, pdata)
          end
          local seqArgs = pdata.OnFiredFunctionArgs
          if type(seqArgs) == "table" and type(seqArgs.SequencedAnimations) == "table" and seqArgs.SequencedAnimations[1]
            and type(g.SetWeaponProperty) == "function" then
            local initSeq = seqArgs.StartingAnimation or seqArgs.SequencedAnimations[1]
            if type(initSeq) == "table" then
              for propName, propVal in pairs(initSeq) do
                g.SetWeaponProperty({ WeaponName = primary, DestinationId = actor.ObjectId,
                  Property = propName, Value = propVal })
              end
            end
          end
        end
        if type(g.OrderAndApplyPropertyChanges) == "function" then
          local lookup = {}
          for _, name in ipairs(equipList) do lookup[name] = true end
          pcall(g.OrderAndApplyPropertyChanges, lookup)
        end
      end)
    end
  end
  return status
end

function Game:EquipGuestStaff(state)
  return self:EquipGuestWeapon(state)
end

-- Equip a stock primary weapon on any bound seat hero (stock or guest) in its
-- own seat context (D058-4: per-seat weapon choice).
function Game:EquipSeatPrimaryWeapon(seat, name)
  local g = rom.game
  local channel = self:InputChannel(seat)
  if not channel then return nil, "seat has no native input channel" end
  if not validPrimaryWeapon(g, name) then return nil, "not a stock primary weapon" end
  local hero = self:SeatHero(seat)
  if type(hero) ~= "table" or type(g.CurrentRun) ~= "table" then return nil, "the seat has no hero" end
  if channel == "guest" then
    local guestState = GuestInput.states(self)[seat]
    if not guestState then return nil, "guest state unavailable" end
    local status = self:EquipGuestWeapon(guestState, name)
    guestState.staffStatus = status
    guestState.staffPublication = guestState.publication
    if status ~= "equipped" then return nil, status end
    if type(g.EquipPlayerWeapon) == "function" then
      SeatContext.scoped(self:SeatContext(), g.CurrentRun, hero, g.EquipPlayerWeapon, g.WeaponData[name],
        { SkipPresentation = true, LoadPackages = false, SkipAnimSwap = true })
    end
  else
    SeatContext.scoped(self:SeatContext(), g.CurrentRun, hero, g.EquipPlayerWeapon, g.WeaponData[name],
      { SkipPresentation = true, LoadPackages = true })
  end
  return true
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
-- hack/down.lua). Outside a combat run (hub) the table is a fresh
-- CreateNewHero result, as before.
function Game:EnsureGuestActor(state)
  local binding = GuestInput.actor(state.native, state.seatId)
  if not binding or binding.id ~= state.id or binding.load ~= state.load then return false end
  if binding.empty and not state.attachAttempted then
    local g = rom.game
    if type(g.HeroData) ~= "table" or not stockName(g.HeroData.DefaultWeapon) then return false end
    state.attachAttempted = true
    local run = self:GuestCombatRun(state.room)
    local actor, fresh
    if run and state.run == run and state.slot then
      local s = self:SeatContext()
      actor, fresh = SeatContext.createSeatHero(s, g, run, state.slot)
      if fresh and type(actor) == "table" and type(actor.Weapons) == "table" and s and s.personal and s.personal.attached then
        local chosen = Personal.value(s.personal, g, state.seatId, "GameState", "PrimaryWeaponName")
        if validPrimaryWeapon(g, chosen) and not actor.Weapons[chosen] then
          applyPrimaryToHeroWeapons(g, actor, chosen)
          if type(g.UpdateHeroTraitDictionary) == "function" then
            SeatContext.scoped(s, run, actor, g.UpdateHeroTraitDictionary)
          end
        end
      end
    else
      actor = g.CreateNewHero(nil, { WeaponName = g.HeroData.DefaultWeapon })
    end
    if type(actor) ~= "table" or actor == state.hero then return false end
    actor.ObjectId = state.id
    g.AttachLua({ Id = state.id, Table = actor })
    binding = GuestInput.actor(state.native, state.seatId)
    if not binding or binding.actor ~= actor or binding.id ~= state.id or binding.load ~= state.load then return false end
    state.actor = actor
  end
  return state.actor ~= nil and binding.actor == state.actor and binding.actor.ObjectId == state.id, state.attachError
end

return Part
