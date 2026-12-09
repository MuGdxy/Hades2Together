-- Guest seat heroes: the native unit bound to each guest seat, its spawn
-- point, staff and the seat hero table of the run. Part of the Game class (hack/game.lua).
-- D122/D123: spatial placement delegates to the narrow SeatNav adapter
-- (hack/seat_nav.lua + multiplayer/nav_scatter.lua) rather than hardcoded rings.

local Hooks = import("hack/hooks.lua")
local MpApi = import("multiplayer/mp_api.lua")
local NavScatter = import("multiplayer/nav_scatter.lua")
local Personal = import("hack/seat_personal.lua")
local SeatContext = import("hack/seat_context.lua")
local Session = import("protocol/session.lua")
local TeleportAction = import("hack/teleport_action.lua")
local WorldView = import("hack/world_view.lua")
local Util = import("hack/game_util.lua")
local MAIN_HUB = Util.MAIN_HUB
local finite = Util.finite
local stockName = Util.stockName
local stockId = Util.stockId

local Part = { methods = {}, MAX_SPAWN_POINT_DIST = 350, ENTRANCE_ALIGN_MAX_DIST = 220 }
local Game = Part.methods

-- Pad-less native secondary-seat helpers (Wave-1C frozen rom.data.* API).
-- Signature: rom.data.h2t_guest_owner(hostId, epoch, pointId, retain, seat, reserve)
-- (no `connection` param, no `h2t_guest_connection`/`h2t_guest_clear`/`h2t_guest_submit`).
local function guestStates(game)
  game.guestInputs = game.guestInputs or {}
  return game.guestInputs
end

local function guestSupports(native)
  return type(native) == "table"
    and type(native.h2t_guest_owner) == "function"
    and type(native.h2t_guest_capacity) == "function"
end

local function guestActor(native, seat)
  if type(native) == "table" and type(native.h2t_guest_actor) == "function" then
    return native.h2t_guest_actor(seat)
  end
end

local function guestSeats(stockSeat, slots, retained)
  local ids = {}
  for id in pairs(slots or {}) do
    if id ~= stockSeat then ids[#ids + 1] = id end
  end
  for id in pairs(retained or {}) do
    if not slots or not slots[id] then ids[#ids + 1] = id end
  end
  table.sort(ids)
  return ids
end

local function isActorDown(actor)
  return type(actor) == "table" and (actor.IsDead == true or actor.Health == 0)
end

function Game:GuestStates()
  return guestStates(self)
end

function Game:GuestActor(seat)
  return guestActor(rom and rom.data or nil, seat)
end

function Game:GuestSeatIds()
  local slots = self.session and self.session.slots
  return guestSeats(self:StockSeat(), slots, guestStates(self))
end

local function updatePadLessGuestSeat(game, native, seat)
  if not guestSupports(native) then return end
  local states = guestStates(game)
  local state = states[seat]
  local slot = game.session and game.session.slots[seat]
  local room, hero, load = game:SeatWorld()
  local run = game:GuestCombatRun(room)
  if state and state.betweenRooms and state.session == game.session and state.slot == slot then
    if not load or not game:LoadedRoom(room) then return end
    state = nil
  end
  if state and not state.betweenRooms and not state.run
    and load == state.load and room == state.room and hero == state.hero then
    state.run = run
  end
  if state and (state.retiring or state.session ~= game.session or not slot or slot ~= state.slot or load ~= state.load
    or room ~= state.room or hero ~= state.hero or (run and state.run ~= run)) then
    local keep = state.session == game.session and slot ~= nil and state.slot == slot
    state.retiring = true
    -- Wave-1C frozen 6-argument pad-less signature (no connection arg)
    local result = native.h2t_guest_owner(0, state.load, 0, false, seat, keep)
    state.ready, state.id = false, nil
    state.reason = (type(result) == "table" and result.status) or "retirement pending"
    if type(result) == "table" and result.epoch == 0 then
      if state.spawnMarker then game:ReleaseGuestSpawnPoint(state) end
      if keep then
        if not load or not game:LoadedRoom(room) then
          states[seat] = { betweenRooms = true, seatId = seat, session = game.session,
            slot = slot, load = state.load, room = state.room, run = state.run, reason = "waiting for room" }
          return
        end
        states[seat] = nil
        state = nil
      else
        states[seat] = nil
        return
      end
    else
      return
    end
  end
  if not slot or not load then return end
  if not state then
    state = { seatId = seat, session = game.session, slot = slot, load = load, room = room,
      hero = hero, native = native, run = run }
    states[seat] = state
  end
  local down = isActorDown(state.actor)
  local point = 0
  if not down and not state.sawOwner and game:LoadedRoom(room) then
    if not game.guestResource and type(native.register_file_redirect) == "function" and _PLUGIN then
      native.register_file_redirect("Maps/bin/H2TGuest.thing_bin", _PLUGIN.plugins_mod_folder_path .. "/hack/H2TGuest.bin")
      game.guestResource = true
    end
    point = game:GuestSpawnPoint(hero.ObjectId, state) or 0
  end
  -- Wave-1C frozen 6-argument pad-less signature: h2t_guest_owner(hostId, epoch, pointId, retain, seat, reserve)
  local result = native.h2t_guest_owner(hero.ObjectId, load, point, true, seat, false)
  if down then
    if type(result) ~= "table" or result.id ~= state.id or result.publication ~= state.publication then
      state.id = nil
    end
    state.ready, state.reason = false, "seat down"
    return
  end
  if type(result) ~= "table" or not result.id then
    state.id, state.ready = nil, false
    local status = type(result) == "table" and result.status or "unavailable"
    state.reason = (status == "empty") and (state.sawOwner and "original guest retired" or "waiting for a clear room spawn point") or status
    return
  end
  if state.spawnMarker then game:ReleaseGuestSpawnPoint(state) end
  state.id, state.sawOwner, state.publication = result.id, true, result.publication
  local attached, reason = game:EnsureGuestActor(state)
  if not attached then
    state.ready, state.reason = false, reason or "waiting for original attached hero table"
    return
  end
  if state.staffPublication ~= state.publication or not state.staffStatus then
    local ok, eqRes = pcall(game.EquipGuestWeapon, game, state)
    state.staffStatus = ok and eqRes or ("guest weapon setup failed: " .. tostring(eqRes))
    state.staffPublication = state.publication
  end
  if game.preMaterializeRoom ~= nil and game.preMaterializeRoom == room and state.preMatPub ~= state.publication then
    state.preMatPub = state.publication
    local g = rom and rom.game
    if type(g) == "table" then
      if type(g.SetAlpha) == "function" then
        pcall(g.SetAlpha, { Id = state.id, Fraction = 0 })
        if type(state.actor) == "table" and state.actor.AttachedLightId ~= nil then
          pcall(g.SetAlpha, { Id = state.actor.AttachedLightId, Fraction = 0 })
        end
      end
      if type(g.SetGoalAngle) == "function" and finite(game.preMaterializeAngle) then
        pcall(g.SetGoalAngle, { Id = state.id, Angle = game.preMaterializeAngle, CompleteAngle = true })
      end
    end
  elseif state.spawnFacingPub ~= state.publication and finite(state.spawnFacingAngle) then
    state.spawnFacingPub = state.publication
    local g = rom and rom.game
    if type(g) == "table" and type(g.SetGoalAngle) == "function" then
      pcall(g.SetGoalAngle, { Id = state.id, Angle = state.spawnFacingAngle, CompleteAngle = true })
    end
  end
  if not Session.slotOnline(slot) then
    state.ready, state.reason = false, "offline"
    return
  end
  state.ready, state.reason = true, "ready"
end

function Game:UpdateGuestSeats(native)
  native = native or (rom and rom.data)
  if not guestSupports(native) then return end
  local slots = self.session and self.session.slots
  for _, seat in ipairs(guestSeats(self:StockSeat(), slots, guestStates(self))) do
    updatePadLessGuestSeat(self, native, seat)
  end
end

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

-- The loaded room, the retail player unit's hero and the map load, while the
-- unit remains attached to the active room (including LeaveRoomPresentation,
-- until CurrentRoom switches to nextRoom / LoadMap unloads the scene).
function Game:SeatWorld()
  if not self.session or not Session.isAuthority(self.session) then return end
  local g = rom.game
  local hero, room = self:StockHero(), self:ActiveRoom(g)
  local load = g.SessionState and g.SessionState.MapLoads
  if room and hero and type(hero.ObjectId) == "number" and hero.ObjectId > 0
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
  local state = guestStates(self)[playerId]
  if not state or not state.actor then return end
  local game = rom.game
  local room = self:ActiveRoom(game)
  -- The stock hero table, not the running task's seat (seat context).
  local stock = self:StockHero()
  if not room or room ~= state.room or stock ~= state.hero
      or not game.SessionState or game.SessionState.MapLoads ~= state.load then return end
  local bound = guestActor(rom.data, playerId)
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
  local inEntranceStage = (self.preMaterializeRoom ~= nil and self.preMaterializeRoom == room)
    or (self.roomPendingExits ~= nil and self.roomPendingExits == room)
    or (type(self.InRoomEntranceScope) == "function" and self:InRoomEntranceScope())
    or (type(room) == "table" and stockId(room.HeroEndPoint))
  local heroBlocked = inEntranceStage
    and (not g.CurrentHubRoom)
    and type(g.IsLocationBlocked) == "function"
    and g.IsLocationBlocked({ Id = hero, CheckUnits = false }) == true

  -- Pre-blink off-map staging without a separate HeroEndPoint (e.g. F_Opening01
  -- RoomEntranceMaterialize where stockHero is hidden at Alpha=0 on HeroStartPoint
  -- waiting to WeaponBlink onto playable terrain): defer spawning the guest unit
  -- until stockHero lands on playable terrain so guests never materialize in trees.
  if heroBlocked and (type(room) ~= "table" or not stockId(room.HeroEndPoint)) then
    return nil
  end

  -- When stockHero is staged behind a doorway barrier on HeroStartPoint while
  -- retail GatherRoomPresentationObjects already resolved playable room.HeroEndPoint
  -- (e.g. RoomEntranceStandard in F_Combat01, where HeroStartPoint sits in an
  -- unblocked pocket outside the closed perimeter doorway wall), anchor guest
  -- spawn formation directly around HeroEndPoint.
  local anchorId = hero
  local ax, ay = hx, hy
  local entranceAngle = nil
  if (not g.CurrentHubRoom) and type(room) == "table" and stockId(room.HeroEndPoint)
    and (type(g.IdExists) ~= "function" or g.IdExists({ Id = room.HeroEndPoint }) == true) then
    local ex, ey = self:location(room.HeroEndPoint)
    if finite(ex) and finite(ey) then
      local inRoomEntrance = (self.roomPendingExits == room)
        or (type(self.InRoomEntranceScope) == "function" and self:InRoomEntranceScope())
      local closerToStart = false
      if stockId(room.HeroStartPoint) and room.HeroStartPoint ~= room.HeroEndPoint then
        local sx0, sy0 = self:location(room.HeroStartPoint)
        if finite(sx0) and finite(sy0) then
          local dStart2 = (hx - sx0) * (hx - sx0) + (hy - sy0) * (hy - sy0)
          local dEnd2 = (hx - ex) * (hx - ex) + (hy - ey) * (hy - ey)
          closerToStart = dStart2 < dEnd2
        end
      end
      if heroBlocked or inRoomEntrance or closerToStart then
        anchorId = room.HeroEndPoint
        ax, ay = ex, ey
        occupied[#occupied + 1] = { ex, ey }
        local edx, edy = ex - hx, ey - hy
        if edx * edx + edy * edy > 4 then
          local atan2 = math.atan2 or math.atan
          entranceAngle = math.deg(atan2(-edy, edx)) % 360
        end
      end
    end
  end
  if joining then joining.spawnFacingAngle = entranceAngle end

  local maxDistSq = Part.MAX_SPAWN_POINT_DIST * Part.MAX_SPAWN_POINT_DIST
  local function nearHero(x, y)
    local dx, dy = x - ax, y - ay
    return dx * dx + dy * dy <= maxDistSq
  end
  for _, guest in pairs(guestStates(self)) do
    if guest ~= joining and guest.room == room and guest.load == load then
      -- Include offline actors and joins queued for the same native input return.
      local id = guest.id or guest.pendingSpawn or guest.spawnMarker
      if id and not occupy(id) then return end
    end
  end
  local spawnMargin = MpApi.resolveConfig(self, "seatNavSpawnDomainMarginPx") or 0
  local domain = MpApi.authorityCall(self, "scatter", "domain", anchorId, { maxRadius = Part.MAX_SPAWN_POINT_DIST + spawnMargin })
  -- D136 B2 (Round 6): when an active AutoActivate DeathAreaSwitchRoom door has
  -- unreadable coordinates, refuse to submit any unverified spawn marker (release
  -- any stale marker too) so the binding caller passes 0 until door coords appear.
  if domain and domain.autoDoorUnverified == true then
    if joining and joining.spawnMarker then
      self:ReleaseGuestSpawnPoint(joining)
    end
    self.fallbacks = self.fallbacks or MpApi.Fallback.newBucket()
    MpApi.Fallback.record(self.fallbacks, "guest_spawn_point_unverified_auto_door",
      "unverified=" .. tostring(domain.unverifiedAutoDoors or 1))
    return nil
  end
  local function inAutoDoor(x, y)
    local zones = domain and domain.autoDoorZones
    if type(zones) ~= "table" or #zones == 0 then return false end
    for _, z in ipairs(zones) do
      local dx, dy = x - z.x, y - z.y
      if dx * dx + dy * dy <= z.radius * z.radius then return true end
    end
    return false
  end
  local refAnchorX = (domain and domain.seedProjected and finite(domain.anchorX)) and domain.anchorX or ax
  local refAnchorY = (domain and domain.seedProjected and finite(domain.anchorY)) and domain.anchorY or ay
  local function nearAnchor(x, y)
    if nearHero(x, y) then return true end
    if domain and domain.seedProjected then
      local dx, dy = x - refAnchorX, y - refAnchorY
      return dx * dx + dy * dy <= maxDistSq
    end
    return false
  end
  local function connected(x, y)
    if inAutoDoor(x, y) then return false end
    if not domain or domain.relative then return true end
    if domain.empty then
      return not (domain.projectionBlocked == true or (domain.isBlocked and domain.isBlocked(x, y) == true))
    end
    local gx, gy = NavScatter.worldToGrid(domain, x, y)
    if NavScatter.cellAt(domain, gx, gy) then return true end
    -- Allow points on the exact boundary of the connected cell lattice only if
    -- an adjacent lattice cell within 1 step is in the connected domain and
    -- there is no wall at (x, y).
    if domain.isBlocked and domain.isBlocked(x, y) == true then return false end
    for _, off in ipairs({ { 1, 0 }, { -1, 0 }, { 0, 1 }, { 0, -1 } }) do
      local c = NavScatter.cellAt(domain, gx + off[1], gy + off[2])
      if c and ((c.x - x) ^ 2 + (c.y - y) ^ 2) <= (domain.cellSize * 1.1) ^ 2 then
        return true
      end
    end
    return false
  end
  local function usable(point, requireNear, allowOverlap)
    if not stockId(point) or not g.IdExists({ Id = point }) then return false end
    local x, y = self:location(point)
    return finite(x) and finite(y) and (not inAutoDoor(x, y))
      and (allowOverlap or separated(x, y, 0))
      and (not requireNear or nearAnchor(x, y))
      and connected(x, y)
      and g.IsLocationBlocked({ Id = point, CheckUnits = true }) == false
  end
  -- D123: 100% solved via NavScatter connected walkable domain around `anchorId`
  -- (never queries or falls back to map enemy/room spawn markers).
  if not joining or type(g.SpawnObstacle) ~= "function" or type(g.Destroy) ~= "function"
    or type(g.GetName) ~= "function" then return end
  if joining.spawnMarker then
    if usable(joining.spawnMarker, true) then return joining.spawnMarker end
    self:ReleaseGuestSpawnPoint(joining)
  end

  local function trySpawnAt(tx, ty, minClearance, allowOverlap)
    local ix, iy = math.floor(tx + 0.5), math.floor(ty + 0.5)
    if inAutoDoor(ix, iy) then return nil end
    if not allowOverlap and not separated(ix, iy, minClearance) then return nil end
    if g.IsLocationBlocked({ Id = anchorId, OffsetX = ix - ax, OffsetY = iy - ay, CheckUnits = true }) ~= false then
      return nil
    end
    local marker = g.SpawnObstacle({ Name = "InvisibleTarget", Group = "Scripting",
      LocationX = ix, LocationY = iy })
    if not stockId(marker) then return nil end
    joining.spawnMarker = marker
    local mx, my = self:location(marker)
    if finite(mx) and finite(my) and (not inAutoDoor(mx, my))
      and (allowOverlap or separated(mx, my, minClearance))
      and usable(marker, true, allowOverlap) then
      return marker
    end
    self:ReleaseGuestSpawnPoint(joining)
    return nil
  end

  local solved = MpApi.authorityCall(self, "scatter", "solve", anchorId, {
    { id = joining.seatId or "joining", x = ax, y = ay, fixed = false },
  }, {
    domain = domain,
    fixedPoints = occupied,
    minSep = MpApi.resolveConfig(self, "seatNavFormationMinSepPx"),
    maxRadius = Part.MAX_SPAWN_POINT_DIST,
    desiredAngle = entranceAngle,
    coneAngleDeg = entranceAngle and NavScatter.DEFAULT_CONE_DEG or nil,
  })
  local pt = solved and solved[1]
  if pt and not pt.blocked and not pt.insideAutoDoor and finite(pt.x) and finite(pt.y) then
    local marker = trySpawnAt(pt.x, pt.y, 80) or trySpawnAt(pt.x, pt.y, 40)
    if marker then return marker end
  end

  -- If CheckUnits=true rejected the exact QP point (e.g. a dynamic NPC/enemy
  -- occupies it), scan connected domain cells nearest the solved optimum.
  if domain and not domain.empty and #domain.cells > 0 then
    local refX, refY = (pt and not pt.blocked and pt.x) or refAnchorX, (pt and not pt.blocked and pt.y) or refAnchorY
    local ranked = {}
    for _, cell in ipairs(domain.cells) do
      if not inAutoDoor(cell.x, cell.y) and nearAnchor(cell.x, cell.y) then
        local dx, dy = cell.x - refX, cell.y - refY
        ranked[#ranked + 1] = { cell = cell, d2 = dx * dx + dy * dy }
      end
    end
    table.sort(ranked, function(a, b) return a.d2 < b.d2 end)
    for _, minClear in ipairs({ 80, 40, 0 }) do
      for _, item in ipairs(ranked) do
        local marker = trySpawnAt(item.cell.x, item.cell.y, minClear)
        if marker then return marker end
      end
    end
  end

  -- Extreme single-cell island: fall back to anchor's own position ONLY if it is
  -- outside all AutoActivate door disks and not walled off (D136 B2 / F-R3-4).
  if not (domain and domain.projectionBlocked) and not inAutoDoor(ax, ay) then
    local islandMarker = trySpawnAt(ax, ay, 0, true)
    if islandMarker then return islandMarker end
  end
  if domain and (domain.projectionBlocked or inAutoDoor(ax, ay)) then
    self.fallbacks = self.fallbacks or MpApi.Fallback.newBucket()
    MpApi.Fallback.record(self.fallbacks, "guest_spawn_point_blocked",
      ("hero=%.0f,%.0f projBlocked=%s"):format(ax, ay, tostring(domain.projectionBlocked == true)))
  end
  return nil
end

-- D099/D123: after stock room entrances that teleport seat 1 from HeroStartPoint
-- to HeroEndPoint (e.g. RoomEntrancePortal / RoomEntrancePortalFields in
-- H_Intro), bring other live online seat heroes to optimal connected scatter
-- spots around seat 1 via SeatNavScatter (no blind fallback into walls).
function Game:AlignSeatsToRoomEntrance(room)
  if not self.session or not Session.isAuthority(self.session) then return 0 end
  local g = rom and rom.game
  if type(g) ~= "table" then return 0 end
  room = type(room) == "table" and room or self:ActiveRoom(g)
  local stockSeat = self:StockSeat()
  local stockHero = self:StockHero()
  if not stockSeat or type(stockHero) ~= "table" or not stockId(stockHero.ObjectId) then return 0 end
  local alignMaxDist = math.min(Part.MAX_SPAWN_POINT_DIST, Part.ENTRANCE_ALIGN_MAX_DIST)
  local maxDistSq = alignMaxDist * alignMaxDist
  local alignMinSep = MpApi.resolveConfig(self, "seatNavEntranceAlignMinSepPx")

  local function isConnectedInDomain(dom, x, y)
    if type(dom) ~= "table" or dom.relative then return true end
    if type(dom.autoDoorZones) == "table" then
      for _, z in ipairs(dom.autoDoorZones) do
        local zdx, zdy = x - z.x, y - z.y
        if zdx * zdx + zdy * zdy <= z.radius * z.radius then return false end
      end
    end
    if dom.isBlocked and dom.isBlocked(x, y) == true then return false end
    if dom.empty then return dom.projectionBlocked ~= true end
    local gx, gy = NavScatter.worldToGrid(dom, x, y)
    if NavScatter.cellAt(dom, gx, gy) then return true end
    for _, off in ipairs({ { 1, 0 }, { -1, 0 }, { 0, 1 }, { 0, -1 } }) do
      local c = NavScatter.cellAt(dom, gx + off[1], gy + off[2])
      if c and ((c.x - x) ^ 2 + (c.y - y) ^ 2) <= (dom.cellSize * 1.1) ^ 2 then
        return true
      end
    end
    return false
  end

  local anchorId = stockHero.ObjectId
  local ax, ay = self:location(stockHero.ObjectId)
  local domain = nil
  local stockBlocked = (not g.CurrentHubRoom)
    and type(g.IsLocationBlocked) == "function"
    and g.IsLocationBlocked({ Id = stockHero.ObjectId, CheckUnits = false }) == true
  if (not g.CurrentHubRoom) and type(room) == "table" and stockId(room.HeroEndPoint)
    and (type(g.IdExists) ~= "function" or g.IdExists({ Id = room.HeroEndPoint }) == true) then
    local ex, ey = self:location(room.HeroEndPoint)
    if finite(ex) and finite(ey) then
      local closerToStart = false
      if stockId(room.HeroStartPoint) and room.HeroStartPoint ~= room.HeroEndPoint and finite(ax) and finite(ay) then
        local sx0, sy0 = self:location(room.HeroStartPoint)
        if finite(sx0) and finite(sy0) then
          local dStart2 = (ax - sx0) * (ax - sx0) + (ay - sy0) * (ay - sy0)
          local dEnd2 = (ax - ex) * (ax - ex) + (ay - ey) * (ay - ey)
          closerToStart = dStart2 < dEnd2
        end
      end
      local endDomain = MpApi.authorityCall(self, "scatter", "domain", { id = room.HeroEndPoint, x = ex, y = ey }, {
        maxRadius = alignMaxDist,
      })
      if (not finite(ax) or not finite(ay))
        or stockBlocked
        or self.roomPendingExits == room
        or closerToStart
        or not isConnectedInDomain(endDomain, ax, ay) then
        anchorId = room.HeroEndPoint
        ax, ay = ex, ey
        domain = endDomain
      end
    end
  end
  if not finite(ax) or not finite(ay) then return 0 end
  if type(g.Teleport) ~= "function" then return 0 end

  if domain == nil then
    domain = MpApi.authorityCall(self, "scatter", "domain", { id = anchorId, x = ax, y = ay }, {
      maxRadius = alignMaxDist,
    })
  end
  if type(domain) == "table" and domain.autoDoorUnverified == true then
    return 0
  end
  local function isConnectedInEntranceDomain(x, y)
    return isConnectedInDomain(domain, x, y)
  end

  local fixedPoints = { { id = stockHero.ObjectId, x = ax, y = ay } }
  local seats = self:OnlineSeats()
  local liveSeats = (anchorId == stockHero.ObjectId) and { stockSeat } or {}
  local far = {}
  local farActors = {}
  for _, seat in ipairs(seats) do
    if seat ~= stockSeat then
      local unit = self:SeatHero(seat)
      if type(unit) == "table" and stockId(unit.ObjectId) and not unit.IsDead
        and (type(g.IdExists) ~= "function" or g.IdExists({ Id = unit.ObjectId }) == true) then
        local ux, uy = self:location(unit.ObjectId)
        if finite(ux) and finite(uy) then
          liveSeats[#liveSeats + 1] = seat
          local dx, dy = ux - ax, uy - ay
          if dx * dx + dy * dy > maxDistSq or not isConnectedInEntranceDomain(ux, uy) then
            far[#far + 1] = unit
            farActors[#farActors + 1] = { id = unit.ObjectId, seat = seat, unitId = unit.ObjectId, x = ux, y = uy, fixed = false }
          else
            fixedPoints[#fixedPoints + 1] = { id = unit.ObjectId, x = ux, y = uy }
          end
        end
      end
    end
  end

  local moved = 0
  if #far > 0 then
    local solved, diag = MpApi.authorityCall(self, "scatter", "solve", { id = anchorId, x = ax, y = ay }, farActors, {
      domain = domain,
      fixedPoints = fixedPoints,
      maxRadius = alignMaxDist,
      minSep = alignMinSep,
    })
    if not (type(diag) == "table" and diag.autoDoorUnverified == true) then
      for idx, unit in ipairs(far) do
        local res = solved and solved[idx]
        if res and not res.blocked and not res.autoDoorUnverified and finite(res.x) and finite(res.y) then
          local tx, ty = math.floor(res.x + 0.5), math.floor(res.y + 0.5)
          local ok = TeleportAction.run(g, unit.ObjectId, { OffsetX = tx, OffsetY = ty }, { silent = true })
          if ok then moved = moved + 1 end
        end
      end
    end
  end

  -- D123: if seats still overlap at the room entrance (e.g. spawned/aligned on
  -- HeroStartPoint / HeroEndPoint), disperse them along locked A* paths with
  -- temporary phasing to optimal connected scatter endpoints.
  if #liveSeats >= 2 then
    local dispersed = MpApi.authorityCall(self, "scatter", "resolveOverlap", { id = anchorId, x = ax, y = ay }, liveSeats, {
      domain = domain,
      async = true,
      minSep = alignMinSep,
      maxRadius = alignMaxDist,
    })
    if type(dispersed) == "number" and dispersed > 0 then
      moved = moved + dispersed
    end
  end
  return moved
end

-- Post-entrance authoritative synchronization: ensures all online seats are placed
-- inside the playable entrance domain (handling non-Teleport entrances like
-- RoomEntranceMaterialize's WeaponBlink across F_Opening01's boundary wall) and
-- records external displacements so Server pushes post-entrance anchors to clients.
function Game:SyncPostEntranceSeats(room)
  if not self.session or not Session.isAuthority(self.session) then return 0 end
  local moved = self:AlignSeatsToRoomEntrance(room)
  for _, seat in ipairs(self:OnlineSeats()) do
    local hero = self:SeatHero(seat)
    local id = type(hero) == "table" and hero.ObjectId or nil
    if stockId(id) then
      local hx, hy = self:location(id)
      if finite(hx) and finite(hy) then
        WorldView.recordExternalDisplacement(self, id, hx, hy)
      end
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
  if not native or not native.h2t_guest_equip_weapon then return "guest weapon binding unavailable" end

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
    local guestState = guestStates(self)[seat]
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
  local binding = guestActor(state.native, state.seatId)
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
    binding = guestActor(state.native, state.seatId)
    if not binding or binding.actor ~= actor or binding.id ~= state.id or binding.load ~= state.load then return false end
    state.actor = actor
  end
  return state.actor ~= nil and binding.actor == state.actor and binding.actor.ObjectId == state.id, state.attachError
end

return Part
