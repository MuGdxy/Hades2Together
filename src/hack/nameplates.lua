-- Private to each game viewport. Snapshot object IDs belong to the authority.
local Messages = import("protocol/messages.lua")
local Nameplates = {}
local group = "Combat_UI_World"

local function present(g, id)
  return type(id) == "number" and id > 0 and g.IdExists({ Id = id }) == true
end

local function finite(value)
  return type(value) == "number" and math.abs(value) < math.huge
end

local function erase(g, plate)
  for _, key in ipairs({ "arrow", "label", "replica" }) do
    local id = plate[key]
    if present(g, id) then g.Destroy({ Id = id }) end
    plate[key] = nil
  end
end

-- A native call can fail between spawning a decorative object and finishing
-- its setup. Only publish fully initialized objects and retry on the next draw.
local function spawn(g, args, configure)
  local id = g.SpawnObstacle(args)
  if not present(g, id) then return end
  local ok, reason = pcall(configure, id)
  if not ok then
    if present(g, id) then g.Destroy({ Id = id }) end
    error(reason, 0)
  end
  return id
end

local function addLabel(g, target, name)
  return spawn(g, { Name = "BlankObstacleNoTimeModifier", Group = group, DestinationId = target }, function(id)
    g.Attach({ Id = id, DestinationId = target, OffsetY = -164 })
    g.CreateTextBox({ Id = id, RawText = name, Font = "LatoBold", FontSize = 26,
      Justification = "Center", Color = { 1, 1, 1, 1 }, OutlineThickness = 3,
      OutlineColor = { 0.04, 0.07, 0.08, 1 }, ShadowOffset = { 0, 2 }, ShadowColor = { 0, 0, 0, 1 },
      Group = group, AutoSetDataProperties = false })
  end)
end

local function addArrow(g, target, arrowOnly)
  return spawn(g, { Name = "BlankObstacleNoTimeModifier", Group = group, DestinationId = target }, function(id)
    if arrowOnly then
      -- The host has no text above its head. Use that space for a solid,
      -- high-contrast pointer from the stock UI's selected down button.
      g.Attach({ Id = id, DestinationId = target, OffsetY = -182 })
      g.SetAnimation({ DestinationId = id, Name = "Arrow_DownHighlight" })
      g.SetScale({ Id = id, Fraction = 0.95 })
      g.SetColor({ Id = id, Color = { 255, 212, 64, 255 } })
      g.AddOutline({ Id = id, R = 22, G = 14, B = 6, Opacity = 1, Thickness = 3, Threshold = 0.15 })
    else
      g.Attach({ Id = id, DestinationId = target, OffsetY = -132 })
      g.SetAnimation({ DestinationId = id, Name = "CodexButton_Down" })
      g.SetScale({ Id = id, Fraction = 0.55 })
    end
  end)
end

-- Graphical play clients have one local input hero. The other seats are drawn
-- with stock artwork on decorative obstacles; they never join a gameplay team.
local function placePeer(g, plate, hero, x, y)
  if not present(g, plate.replica) then
    erase(g, plate) -- The engine may have removed the parent before its label.
    plate.replica = spawn(g, { Name = "BlankObstacle", Group = "Standing", LocationX = x, LocationY = y }, function(id)
      g.SetThingProperty({ DestinationId = id, Property = "GrannyModel", Value = "Melinoe_Mesh" })
      g.SetScale({ Id = id, Fraction = 0.7 })
    end)
    if not plate.replica then return end
    plate.x, plate.y, plate.facing, plate.moving = nil, nil, nil, nil
    plate.sample, plate.worldX, plate.worldY = nil, nil, nil
  end
  local moved = plate.x ~= x or plate.y ~= y
  if moved then
    g.Teleport({ Id = plate.replica, OffsetX = x, OffsetY = y })
    plate.x, plate.y = x, y
  end
  if hero ~= plate.sample then
    local moving = plate.worldX ~= nil and (hero.x ~= plate.worldX or hero.y ~= plate.worldY)
    if plate.moving ~= moving then
      g.SetAnimation({ DestinationId = plate.replica, Name = moving and "MelinoeRun" or "MelinoeIdle" })
      plate.moving = moving
    end
    plate.sample, plate.worldX, plate.worldY = hero, hero.x, hero.y
  end
  if finite(hero.facing) and hero.facing ~= plate.facing then
    g.SetAngle({ Id = plate.replica, Angle = hero.facing })
    plate.facing = hero.facing
  end
  return plate.replica
end

local function identified(hero)
  return hero.playerId and Messages.validTick(hero.id) and hero.id > 0 and hero.connected == true
    and Messages.validPlayerName(hero.displayName) and finite(hero.x) and finite(hero.y)
end

-- The peer positions use the same world-space offset as the local input hero.
-- If our authority actor goes down, retain that offset only in this room/seat.
local function clientOrigin(state, g, room, heroes, viewer, localHeroId)
  local origin = state.origin
  if not origin or origin.instance ~= room.id or origin.viewer ~= viewer or origin.localHeroId ~= localHeroId then
    origin = { instance = room.id, viewer = viewer, localHeroId = localHeroId }
    state.origin = origin
  end
  for _, hero in ipairs(heroes) do
    if hero.playerId == viewer and identified(hero) then
      local point = g.GetLocation({ Id = localHeroId })
      if point and finite(point.X) and finite(point.Y) then
        origin.x, origin.y = point.X - hero.x, point.Y - hero.y
      else
        origin.x, origin.y = nil, nil
      end
      break
    end
  end
  return origin
end

local function draw(g, plate, hero, origin)
  local target = plate.binding or placePeer(g, plate, hero, hero.x + origin.x, hero.y + origin.y)
  if not target then return end
  if not plate.arrowOnly and not present(g, plate.label) then
    plate.label = nil
    plate.label = addLabel(g, target, hero.displayName)
  end
  if plate.own and not present(g, plate.arrow) then
    plate.arrow = nil
    plate.arrow = addArrow(g, target, plate.arrowOnly)
  end
end

function Nameplates.update(state, g, room, heroes, viewer, localHeroId, remoteRoom)
  if type(g.CreateTextBox) ~= "function" or type(g.IdExists) ~= "function" then return end
  local load = g.SessionState and g.SessionState.MapLoads
  -- Scene unload destroys native obstacles. Do not destroy an old numeric ID
  -- after a load: the new scene may already have assigned it to another object.
  if not state.bySeat or state.load ~= load or state.mapState ~= g.SessionMapState then
    state.bySeat, state.load, state.mapState, state.origin = {}, load, g.SessionMapState, nil
  end
  local active = room and not room.Leaving and present(g, localHeroId)
  local origin
  if remoteRoom then active = active and viewer and remoteRoom.name == room.Name and not remoteRoom.leaving end
  if remoteRoom and active then
    origin = clientOrigin(state, g, remoteRoom, heroes, viewer, localHeroId)
    active = origin.x ~= nil
  else
    state.origin = nil
  end
  local seen = {}
  local failure
  for _, h in ipairs(active and heroes or {}) do
    local seat = h.playerId
    if h.alive == true and identified(h) and (remoteRoom or present(g, h.id)) then
      seen[seat] = true
      local own = seat == viewer
      local arrowOnly = own and not remoteRoom
      local binding = h.id
      if remoteRoom then binding = own and localHeroId or nil end
      local instance = remoteRoom and remoteRoom.id
      local p = state.bySeat[seat]
      if not p or p.actor ~= h.id or p.binding ~= binding or p.remoteRoom ~= instance or p.name ~= h.displayName
        or p.own ~= own or (p.arrowOnly == true) ~= arrowOnly then
        if p then erase(g, p) end
        p = { actor = h.id, binding = binding, name = h.displayName, own = own, arrowOnly = arrowOnly, remoteRoom = instance }
        state.bySeat[seat] = p
      end
      local ok, reason = pcall(draw, g, p, h, origin)
      if not ok then failure = failure or reason end
    end
  end
  for seat, p in pairs(state.bySeat) do
    if not seen[seat] then erase(g, p); state.bySeat[seat] = nil end
  end
  if failure then error(failure, 0) end
end

function Nameplates.write(state, heroes, lines)
  if not state or not state.bySeat then return end
  for _, hero in ipairs(heroes or {}) do
    local p = state.bySeat[hero.playerId]
    if p and (p.label or p.arrowOnly and p.arrow) and hero.alive and hero.connected
      and p.name == hero.displayName and p.actor == hero.id then
      lines[#lines + 1] = ("nameplate seat=%d actor=%d target=%d label=%s arrow=%s name=%s"):format(
        hero.playerId, p.actor, p.binding or p.replica, tostring(p.label or "none"), tostring(p.arrow or "none"), p.name)
    end
  end
end

return Nameplates
