-- Seat labels: a name over another seat's hero, an arrow over the own one.
local Messages = import("protocol/messages.lua")
local Nameplates = {}
local group = "Combat_UI_World"

local function present(g, id)
  return type(id) == "number" and id > 0 and g.IdExists({ Id = id }) == true
end

local function erase(g, plate)
  for _, key in ipairs({ "arrow", "label" }) do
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

local function addArrow(g, target)
  return spawn(g, { Name = "BlankObstacleNoTimeModifier", Group = group, DestinationId = target }, function(id)
    -- Use the stock UI's selected down button for the local player.
    g.Attach({ Id = id, DestinationId = target, OffsetY = -182 })
    g.SetAnimation({ DestinationId = id, Name = "Arrow_DownHighlight" })
    g.SetScale({ Id = id, Fraction = 0.95 })
    g.SetColor({ Id = id, Color = { 255, 212, 64, 255 } })
    g.AddOutline({ Id = id, R = 22, G = 14, B = 6, Opacity = 1, Thickness = 3, Threshold = 0.15 })
  end)
end

local function identified(hero)
  return hero.playerId and Messages.validTick(hero.id) and hero.id > 0 and hero.connected == true
    and Messages.validPlayerName(hero.displayName)
end

local function draw(g, plate, hero)
  local target = plate.binding
  if plate.arrowOnly then
    if not present(g, plate.arrow) then
      plate.arrow = nil
      plate.arrow = addArrow(g, target)
    end
  elseif not present(g, plate.label) then
    plate.label = nil
    plate.label = addLabel(g, target, hero.displayName)
  end
end

-- The authority window: a label over every seat's real hero (viewer nil: it
-- sits nobody) and, given a viewer seat, an arrow over its own. A guest window labels its puppets
-- instead (hack/puppet.lua).
function Nameplates.update(state, g, room, heroes, viewer, localHeroId)
  if type(g.CreateTextBox) ~= "function" or type(g.IdExists) ~= "function" then return end
  local load = g.SessionState and g.SessionState.MapLoads
  -- Scene unload destroys native obstacles. Do not destroy an old numeric ID
  -- after a load: the new scene may already have assigned it to another object.
  if not state.bySeat or state.load ~= load or state.mapState ~= g.SessionMapState then
    state.bySeat, state.load, state.mapState = {}, load, g.SessionMapState
  end
  local active = room and not room.Leaving and present(g, localHeroId)
  local seen = {}
  local failure
  for _, h in ipairs(active and heroes or {}) do
    local seat = h.playerId
    if h.alive == true and identified(h) and present(g, h.id) then
      seen[seat] = true
      local own = seat == viewer
      local p = state.bySeat[seat]
      if not p or p.actor ~= h.id or p.binding ~= h.id or p.name ~= h.displayName or (p.arrowOnly == true) ~= own then
        if p then erase(g, p) end
        p = { actor = h.id, binding = h.id, name = h.displayName, arrowOnly = own }
        state.bySeat[seat] = p
      end
      local ok, reason = pcall(draw, g, p, h)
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
        hero.playerId, p.actor, p.binding, tostring(p.label or "none"), tostring(p.arrow or "none"), p.name)
    end
  end
end

-- The guest view (hack/puppet.lua) attaches the same label and arrow to its
-- hero puppets and the local hero.
Nameplates.addLabel, Nameplates.addArrow = addLabel, addArrow

return Nameplates
