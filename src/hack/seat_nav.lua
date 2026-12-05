-- D123: Narrow authority navigation & scatter adapter layer (part of the Game
-- class, hack/game.lua).
--
-- D122 Necessity Statement:
--   Hades II's closed-source engine assumes a single hero (CurrentRun.Hero);
--   its native MoveHeroToRoomPosition, Move, Teleport and IsLocationBlocked
--   primitives have no concept of multi-hero formation scatter, path-connected
--   walkable domains, or inter-hero dynamic avoidance. To avoid scattering
--   hardcoded ring/grid offsets across gameplay modules, all multi-seat
--   placement, connected-domain probing, scatter solving and A* waypoint
--   navigation are consolidated into this single narrow boundary layer
--   (SeatNavDomain / SeatNavScatter / SeatNavMove / SeatNavResolveOverlap).
--   All geometry, Flood-Fill, SDF, quadratic-energy scatter optimization, A*
--   and avoidance math live in pure offline-testable src/authority/nav_scatter.lua.
--   Exit condition: if a future engine/loader exposes native multi-agent
--   navmesh queries and crowd steering, only this adapter needs replacing.
--
-- 3-Level Room-Scoped Cache (automatically cleared on MapLoads change):
--   L1  Static grid obstacle cache: (cellSize, worldGx, worldGy) -> blocked
--       (bounded cap 2048), eliminating duplicate IsLocationBlocked FFI probes
--       across different anchors in the same room.
--   L2  Local Flood-Fill + SDF connected domain LRU cache (cap 24), keyed by
--       (seedGx, seedGy, cellSize, maxRadius, maxCells, seedRings, hasProbe).
--   L3  Scatter solution LRU cache (cap 32), keyed by
--       (domainId, N, actorSignature, minSep, wallClearance, qAnchorX, qAnchorY).

local Aim = import("hack/aim.lua")
local okCfg, Config = pcall(import, "config.lua")
Config = (okCfg and type(Config) == "table") and Config or nil
local Hooks = import("hack/hooks.lua")
local Input = import("client/input.lua")
local MpApi = import("gameplay/mp_api.lua")
local Fallback = MpApi.Fallback
local NavScatter = import("authority/nav_scatter.lua")
local SeatContext = import("hack/seat_context.lua")
local TeleportAction = import("hack/teleport_action.lua")
local Util = import("hack/game_util.lua")
local finite = Util.finite
local stockId = Util.stockId

local function schemaDefault(key, fallback)
  local spec = Config and type(Config.SCHEMA) == "table" and Config.SCHEMA[key]
  if type(spec) == "table" and finite(spec.default) then return spec.default end
  return fallback
end

local function activeConfig(self, opts)
  if type(opts) == "table" and type(opts.config) == "table" then return opts.config end
  if type(self) == "table" and type(self.config) == "table" then return self.config end
  if type(config) == "table" then return config end
  return Config
end

local function resolveParam(self, opts, schemaKey, overrideVal, fallback)
  local cfgTable = activeConfig(self, opts)
  if Config and type(Config.resolve) == "function" then
    local val = Config.resolve(cfgTable, schemaKey, overrideVal)
    if finite(val) then return val end
  end
  if finite(overrideVal) then return overrideVal end
  if type(cfgTable) == "table" and finite(cfgTable[schemaKey]) then return cfgTable[schemaKey] end
  return schemaDefault(schemaKey, fallback)
end

local Part = {
  methods = {},
  L1_LIMIT = schemaDefault("seatNavL1Limit", 2048),
  L2_LIMIT = schemaDefault("seatNavL2Limit", 24),
  L3_LIMIT = schemaDefault("seatNavL3Limit", 32),
  PROFILE_WINDOW = 64,
  DEFAULT_ARRIVAL_TOL = schemaDefault("seatNavArrivalTol", 96),
  DEFAULT_OVERLAP_RADIUS = schemaDefault("seatNavOverlapRadius", 64),
  DEFAULT_STEER_STEP = schemaDefault("seatNavSteerStepSec", 0.03),
  DEFAULT_STALL_TIMEOUT = schemaDefault("seatNavStallTimeoutSec", 0.75),
  DEFAULT_TIMEOUT = schemaDefault("seatNavDefaultTimeoutSec", 5.0),
  DEFAULT_AUTO_DOOR_CLEARANCE = schemaDefault("seatNavAutoDoorClearance", 48),
  DEFAULT_AUTO_DOOR_RADIUS = schemaDefault("seatNavAutoDoorDefaultRadius", 420),
  DEFAULT_AUTO_DOOR_SEARCH_RINGS = schemaDefault("seatNavAutoDoorSearchRings", 3),
  DEFAULT_AUTO_DOOR_ANGLE_STEPS = schemaDefault("seatNavAutoDoorAngleSteps", 12),
  DEFAULT_RESIDUAL_TURN_TOL = schemaDefault("seatNavResidualTurnTolDeg", 25.0),
  PHASING_FLAG = "H2TSeatNav",
}
local Game = Part.methods

local GRID_BIAS = 32768
local GRID_STRIDE = 65536

local function packGrid(gx, gy)
  return (gx + GRID_BIAS) * GRID_STRIDE + (gy + GRID_BIAS)
end

local function mapLoadOf(g)
  local st = type(g) == "table" and g.SessionState
  return type(st) == "table" and st.MapLoads or 0
end

local function copyTable(t)
  local out = {}
  if type(t) == "table" then
    for k, v in pairs(t) do out[k] = v end
  end
  return out
end

local function destroyMarker(g, markerId)
  if not stockId(markerId) or type(g) ~= "table" or type(g.Destroy) ~= "function" then return end
  if type(g.IdExists) ~= "function" or g.IdExists({ Id = markerId }) == true then
    pcall(g.Destroy, { Id = markerId })
  end
end

local function clockOf(self, opts)
  if type(opts) == "table" and type(opts.clock) == "function" then return opts.clock end
  if type(self.seatNavClock) == "function" then return self.seatNavClock end
  return os.clock
end

local function nowMs(clockFn)
  return (clockFn or os.clock)() * 1000
end

-- Ensures per-room cache state exists and auto-clears L1/L2/L3 whenever
-- SessionState.MapLoads changes (prevents stale obstacle data & memory leaks).
local function ensureState(self, g)
  local load = mapLoadOf(g)
  local st = self.seatNav
  if not st then
    st = {
      load = load,
      nextDomainId = 1,
      activeMoves = {},
      activeSteer = {},
      phasingCounts = {},
      l1 = {},
      l1Count = 0,
      l2Map = {},
      l2Order = {},
      l3Map = {},
      l3Order = {},
      stats = {
        l1Hits = 0, l1Misses = 0,
        l2Hits = 0, l2Misses = 0,
        l3Hits = 0, l3Misses = 0,
        samples = {}, sampleHead = 0, sampleCount = 0,
        last = { floodFillMs = 0, sdfMs = 0, qpSolveMs = 0, astarMs = 0, totalMs = 0 },
        max  = { floodFillMs = 0, sdfMs = 0, qpSolveMs = 0, astarMs = 0, totalMs = 0 },
        calls = { domain = 0, scatter = 0, move = 0, overlap = 0 },
      },
    }
    self.seatNav = st
  elseif st.load ~= load then
    st.load = load
    st.activeMoves = {}
    st.activeSteer = {}
    st.phasingCounts = {}
    st.l1 = {}
    st.l1Count = 0
    st.l2Map = {}
    st.l2Order = {}
    st.l3Map = {}
    st.l3Order = {}
  end
  st.activeMoves = st.activeMoves or {}
  st.activeSteer = st.activeSteer or {}
  st.phasingCounts = st.phasingCounts or {}
  return st
end

-- Room-scoped reference-counted input lock for SeatNavMove (integrated with
-- Part.LOCK_SOURCES in hack/input_route.lua). Automatically cleared on MapLoads
-- transitions so a lock can never leak across rooms.
local function acquireNavLock(self, st, seatNum)
  if type(seatNum) ~= "number" then return nil end
  local load = st.load
  st.activeMoves[seatNum] = (st.activeMoves[seatNum] or 0) + 1
  return { seat = seatNum, load = load, released = false }
end

local function releaseNavLock(self, token)
  if type(token) ~= "table" or token.released then return end
  token.released = true
  local st = self.seatNav
  if not st or st.load ~= token.load or type(st.activeMoves) ~= "table" then return end
  local n = (st.activeMoves[token.seat] or 0) - 1
  if n > 0 then
    st.activeMoves[token.seat] = n
  else
    st.activeMoves[token.seat] = nil
  end
end

-- Narrow query used by hack/input_route.lua Part.LOCK_SOURCES ("seatNav").
function Game:SeatNavBlocks(seat)
  if type(seat) ~= "number" then return false end
  local st = self.seatNav
  if not st or type(st.activeMoves) ~= "table" then return false end
  local g = rom and rom.game
  if st.load ~= mapLoadOf(g) then
    st.activeMoves = {}
    st.activeSteer = {}
    st.phasingCounts = {}
    return false
  end
  return (st.activeMoves[seat] or 0) > 0
end

-- Returns the current closed-loop autopilot stick vector (moveX, moveY) for a
-- seat actively driven by SeatNavMove, so SubmitInput preserves autopilot motion
-- while discarding player stick/button input under the unified seatNav lock.
function Game:SeatNavSteer(seat)
  if type(seat) ~= "number" then return nil end
  local st = self.seatNav
  if not st or type(st.activeSteer) ~= "table" then return nil end
  local g = rom and rom.game
  if st.load ~= mapLoadOf(g) then
    st.activeSteer = {}
    return nil
  end
  local v = st.activeSteer[seat]
  if type(v) == "table" and finite(v.x) and finite(v.y) then
    return v.x, v.y
  end
  return nil
end

local function resolveSeatHero(self, g, seat, seatNum, unitId)
  if type(seat) == "table" and stockId(seat.ObjectId) then return seat end
  if type(seatNum) == "number" and type(self.SeatHero) == "function" then
    local h = self:SeatHero(seatNum)
    if type(h) == "table" then return h end
  end
  local run = type(g) == "table" and g.CurrentRun
  local hero = type(run) == "table" and run.Hero
  if type(hero) == "table" and hero.ObjectId == unitId then return hero end
  return nil
end

-- Temporary orthogonal unit phasing (PhasingFlags["H2TSeatNav"]) so heroes
-- dispersing from an overlapping spawn never body-block each other, while
-- preserving unrelated phasing flags such as down.lua's "H2TInert".
local function acquirePhasing(self, g, st, hero, unitId)
  if type(g) ~= "table" or not stockId(unitId) then return nil end
  local load = st.load
  local prev = st.phasingCounts[unitId] or 0
  st.phasingCounts[unitId] = prev + 1
  if prev == 0 then
    if type(hero) == "table" then
      hero.PhasingFlags = hero.PhasingFlags or {}
      local run = g.CurrentRun
      if type(run) == "table" and type(g.SetPlayerPhasing) == "function" and type(self.SeatContext) == "function" then
        pcall(SeatContext.scoped, self:SeatContext(), run, hero, g.SetPlayerPhasing, Part.PHASING_FLAG)
      else
        hero.PhasingFlags[Part.PHASING_FLAG] = true
        if type(g.SetUnitProperty) == "function" then
          pcall(g.SetUnitProperty, { DestinationId = unitId, Property = "CollideWithUnits", Value = false })
        end
      end
    elseif type(g.SetUnitProperty) == "function" then
      pcall(g.SetUnitProperty, { DestinationId = unitId, Property = "CollideWithUnits", Value = false })
    end
  end
  return { hero = hero, unitId = unitId, load = load, released = false }
end

local function releasePhasing(self, g, token)
  if type(token) ~= "table" or token.released then return end
  token.released = true
  local st = self.seatNav
  if not st or st.load ~= token.load or type(st.phasingCounts) ~= "table" then return end
  local n = (st.phasingCounts[token.unitId] or 0) - 1
  if n > 0 then
    st.phasingCounts[token.unitId] = n
    return
  end
  st.phasingCounts[token.unitId] = nil
  if type(g) ~= "table" then return end
  local hero = token.hero
  if type(hero) == "table" then
    hero.PhasingFlags = hero.PhasingFlags or {}
    local run = g.CurrentRun
    local unphaseFn = (type(g.SetPlayerUnphasing) == "function" and g.SetPlayerUnphasing)
      or (type(g.ClearPlayerPhasing) == "function" and g.ClearPlayerPhasing)
      or nil
    if type(run) == "table" and unphaseFn and type(self.SeatContext) == "function" then
      pcall(SeatContext.scoped, self:SeatContext(), run, hero, unphaseFn, Part.PHASING_FLAG)
    else
      hero.PhasingFlags[Part.PHASING_FLAG] = nil
      if next(hero.PhasingFlags) == nil and type(g.SetUnitProperty) == "function" then
        pcall(g.SetUnitProperty, { DestinationId = token.unitId, Property = "CollideWithUnits", Value = true })
      end
    end
  elseif type(g.SetUnitProperty) == "function" then
    pcall(g.SetUnitProperty, { DestinationId = token.unitId, Property = "CollideWithUnits", Value = true })
  end
end

local function recordTiming(st, floodMs, sdfMs, qpMs, astarMs, totalMs)
  local stats = st.stats
  if floodMs ~= nil then
    stats.last.floodFillMs = floodMs
    if floodMs > stats.max.floodFillMs then stats.max.floodFillMs = floodMs end
  end
  if sdfMs ~= nil then
    stats.last.sdfMs = sdfMs
    if sdfMs > stats.max.sdfMs then stats.max.sdfMs = sdfMs end
  end
  if qpMs ~= nil then
    stats.last.qpSolveMs = qpMs
    if qpMs > stats.max.qpSolveMs then stats.max.qpSolveMs = qpMs end
  end
  if astarMs ~= nil then
    stats.last.astarMs = astarMs
    if astarMs > stats.max.astarMs then stats.max.astarMs = astarMs end
  end
  if totalMs ~= nil then
    stats.last.totalMs = totalMs
    if totalMs > stats.max.totalMs then stats.max.totalMs = totalMs end
    local head = (stats.sampleHead % Part.PROFILE_WINDOW) + 1
    stats.sampleHead = head
    stats.samples[head] = totalMs
    if stats.sampleCount < Part.PROFILE_WINDOW then
      stats.sampleCount = stats.sampleCount + 1
    end
  end
end

local function lruTouch(order, key)
  for i = #order, 1, -1 do
    if order[i] == key then
      table.remove(order, i)
      break
    end
  end
  order[#order + 1] = key
end

local function lruPut(map, order, limit, key, value)
  if map[key] ~= nil then
    map[key] = value
    lruTouch(order, key)
    return
  end
  while #order >= limit do
    local oldest = table.remove(order, 1)
    if oldest ~= nil then map[oldest] = nil end
  end
  map[key] = value
  order[#order + 1] = key
end

-- Resolves an anchor (object id or { x, y, id? }) into (ax, ay, anchorId, relative).
local function resolveAnchor(self, anchorIdOrXY)
  if type(anchorIdOrXY) == "number" then
    local ax, ay = self:location(anchorIdOrXY)
    if finite(ax) and finite(ay) then
      return ax, ay, anchorIdOrXY, false
    end
    return 0, 0, anchorIdOrXY, true
  end
  if type(anchorIdOrXY) == "table" then
    local ax = anchorIdOrXY.x or anchorIdOrXY.X
    local ay = anchorIdOrXY.y or anchorIdOrXY.Y
    local aid = anchorIdOrXY.id or anchorIdOrXY.Id
    if finite(ax) and finite(ay) then
      return ax, ay, aid, anchorIdOrXY.relative == true
    end
    if stockId(aid) then
      local lx, ly = self:location(aid)
      if finite(lx) and finite(ly) then
        return lx, ly, aid, false
      end
      return 0, 0, aid, true
    end
  end
  return 0, 0, nil, true
end

-- D136 B2: Models every active AutoActivate DeathAreaSwitchRoom door in the
-- room as an explicit circular exclusion zone in the scatter/navigation
-- feasible domain: center = (doorX + InteractOffsetX, doorY + InteractOffsetY),
-- radius = door trigger radius (InteractDistance / AutoActivateDistance /
-- TriggerDistance / UseDistance) + Config.SCHEMA.seatNavAutoDoorClearance.
-- This mathematically prevents multi-seat scatter from ever placing a hero
-- inside an AutoActivate return door (e.g. Hub_PreRun door 421119 -> Hub_Main)
-- without tampering with retail DeathAreaSwitchRoom args or disabling doors.
local function navLogFn()
  return type(rom) == "table" and type(rom.log) == "table" and rom.log.warning or nil
end

local function recordNavFallback(self, name, detail)
  if type(self) == "table" then
    self.fallbacks = self.fallbacks or Fallback.newBucket()
    return Fallback.record(self.fallbacks, name, detail, navLogFn())
  end
  return Fallback.record(nil, name, detail, navLogFn())
end

local function collectAutoSwitchDoorZones(self, g, clearance, defaultRadius)
  local zones = {}
  local unverifiedCount = 0
  local obstacles = type(g) == "table" and type(g.MapState) == "table" and g.MapState.ActiveObstacles or nil
  if type(obstacles) ~= "table" then return zones, 0 end
  local margin = finite(clearance) and math.max(0, clearance) or Part.DEFAULT_AUTO_DOOR_CLEARANCE
  local fallbackRadius = finite(defaultRadius) and defaultRadius > 0 and defaultRadius or Part.DEFAULT_AUTO_DOOR_RADIUS
  for oid, obj in pairs(obstacles) do
    if type(obj) == "table" and obj.AutoActivate == true and obj.OnUsedFunctionName == "DeathAreaSwitchRoom"
      and obj.ReadyToUse ~= false and obj.UseableOff ~= true then
      local id = stockId(obj.ObjectId) and obj.ObjectId or (stockId(oid) and oid or nil)
      local useable = true
      if id and type(g.IsUseable) == "function" then
        local okU, resU = pcall(g.IsUseable, { Id = id })
        if okU and resU == false then useable = false end
      end
      if useable then
        local dx, dy
        if id and type(self.location) == "function" then
          dx, dy = self:location(id)
        end
        if not (finite(dx) and finite(dy)) then
          dx = finite(obj.LocationX) and obj.LocationX or (finite(obj.X) and obj.X or obj.x)
          dy = finite(obj.LocationY) and obj.LocationY or (finite(obj.Y) and obj.Y or obj.y)
        end
        if finite(dx) and finite(dy) then
          if finite(obj.InteractOffsetX) then dx = dx + obj.InteractOffsetX end
          if finite(obj.InteractOffsetY) then dy = dy + obj.InteractOffsetY end
          local baseR = (finite(obj.InteractDistance) and obj.InteractDistance > 0 and obj.InteractDistance)
            or (finite(obj.AutoActivateDistance) and obj.AutoActivateDistance > 0 and obj.AutoActivateDistance)
            or (finite(obj.TriggerDistance) and obj.TriggerDistance > 0 and obj.TriggerDistance)
            or (finite(obj.UseDistance) and obj.UseDistance > 0 and obj.UseDistance)
            or nil
          if not baseR then
            baseR = fallbackRadius
            recordNavFallback(self, "auto_door_radius_missing",
              ("door=%s defaultRadius=%.0f"):format(tostring(id or oid), baseR))
          end
          local radius = baseR + margin
          if radius > 0 then
            zones[#zones + 1] = {
              id = id or oid,
              x = dx,
              y = dy,
              baseRadius = baseR,
              clearance = margin,
              radius = radius,
              radiusSq = radius * radius,
            }
          end
        else
          -- D136 B2 (Round 6): active AutoActivate DeathAreaSwitchRoom door has no
          -- readable coordinates yet — never silently assume the room is door-free.
          unverifiedCount = unverifiedCount + 1
          recordNavFallback(self, "auto_door_location_missing",
            "door=" .. tostring(id or oid))
        end
      end
    end
  end
  table.sort(zones, function(a, b) return tostring(a.id) < tostring(b.id) end)
  return zones, unverifiedCount
end

local function inAutoDoorZones(zones, x, y)
  for i = 1, #zones do
    local z = zones[i]
    local dx, dy = x - z.x, y - z.y
    if dx * dx + dy * dy <= z.radiusSq then
      return true, z
    end
  end
  return false, nil
end

-- D136 B2 (R2 fix): when a spawn anchor (e.g. retail HeroStartPoint) lies inside
-- an AutoActivate DeathAreaSwitchRoom trigger disk, deterministically project the
-- Flood-Fill seed radially outside the exclusion disk (+ cellSize) and sweep
-- outward angles if static terrain blocks the primary radial point, guaranteeing
-- the connected domain expands strictly outside the return door.
local function projectOutOfAutoDoorZones(self, g, ax, ay, zones, cellSize, probeFn, rawWallFn, opts)
  local inside, zone = inAutoDoorZones(zones, ax, ay)
  if not inside then return ax, ay, false, false, false end

  local ux, uy = ax - zone.x, ay - zone.y
  local d = math.sqrt(ux * ux + uy * uy)
  if d > 1e-3 then
    ux, uy = ux / d, uy / d
  else
    -- Anchor coincides with trigger disk center: prefer direction toward room HeroEndPoint,
    -- else desiredHeading / desiredAngle, else +X.
    local room = type(g) == "table" and (g.CurrentHubRoom or (type(g.CurrentRun) == "table" and g.CurrentRun.CurrentRoom)) or nil
    local endId = type(room) == "table" and room.HeroEndPoint or nil
    local ex, ey
    if stockId(endId) and type(self.location) == "function" then
      ex, ey = self:location(endId)
    end
    if finite(ex) and finite(ey) and ((ex - zone.x) ^ 2 + (ey - zone.y) ^ 2) > 1 then
      local ed = math.sqrt((ex - zone.x) ^ 2 + (ey - zone.y) ^ 2)
      ux, uy = (ex - zone.x) / ed, (ey - zone.y) / ed
    elseif type(opts) == "table" and type(opts.desiredHeading) == "table" and finite(opts.desiredHeading.x) and finite(opts.desiredHeading.y) then
      local hd = math.sqrt(opts.desiredHeading.x ^ 2 + opts.desiredHeading.y ^ 2)
      if hd > 1e-3 then ux, uy = opts.desiredHeading.x / hd, opts.desiredHeading.y / hd else ux, uy = 1, 0 end
    elseif type(opts) == "table" and finite(opts.desiredAngle) then
      local rad = math.rad(opts.desiredAngle)
      ux, uy = math.cos(rad), math.sin(rad)
    else
      ux, uy = 1, 0
    end
  end

  local baseAngle = math.atan2 and math.atan2(uy, ux) or math.atan(uy, ux)
  local step = finite(cellSize) and cellSize > 0 and cellSize or NavScatter.DEFAULT_CELL_SIZE
  local searchRings = resolveParam(self, opts, "seatNavAutoDoorSearchRings", nil, Part.DEFAULT_AUTO_DOOR_SEARCH_RINGS)
  local angleSteps = resolveParam(self, opts, "seatNavAutoDoorAngleSteps", nil, Part.DEFAULT_AUTO_DOOR_ANGLE_STEPS)
  local stepAngle = math.pi / angleSteps
  local wallCheck = type(rawWallFn) == "function" and rawWallFn or probeFn
  local chosenX, chosenY
  for ring = 1, searchRings do
    local targetR = zone.radius + ring * step
    for stepIdx = 0, angleSteps do
      local offsets = stepIdx == 0 and { 0 } or { stepIdx * stepAngle, -stepIdx * stepAngle }
      for _, off in ipairs(offsets) do
        local ang = baseAngle + off
        local cx = zone.x + math.cos(ang) * targetR
        local cy = zone.y + math.sin(ang) * targetR
        if not inAutoDoorZones(zones, cx, cy) and (type(wallCheck) ~= "function" or wallCheck(cx, cy) ~= true) then
          chosenX, chosenY = cx, cy
          break
        end
      end
      if chosenX then break end
    end
    if chosenX then break end
  end
  if not chosenX then
    local fx = zone.x + ux * (zone.radius + step)
    local fy = zone.y + uy * (zone.radius + step)
    if not inAutoDoorZones(zones, fx, fy) and (type(wallCheck) ~= "function" or wallCheck(fx, fy) ~= true) then
      chosenX, chosenY = fx, fy
    else
      -- D136 B2 (R2d): never project/teleport into a blocked wall when every
      -- outside-disk candidate is occluded. Preserve walkable original anchor or
      -- mark rawWallBlocked so callers refuse wall teleports.
      local origWallBlocked = type(rawWallFn) == "function" and rawWallFn(ax, ay) == true
      recordNavFallback(self, "auto_door_projection_blocked",
        ("door=%s anchor=%.0f,%.0f origWallBlocked=%s"):format(tostring(zone.id), ax, ay, tostring(origWallBlocked)))
      return ax, ay, false, true, origWallBlocked
    end
  end
  recordNavFallback(self, "auto_door_seed_projected",
    ("door=%s from=%.0f,%.0f to=%.0f,%.0f r=%.0f"):format(tostring(zone.id), ax, ay, chosenX, chosenY, zone.radius))
  return chosenX, chosenY, true, false, false
end

-- Builds a static-obstacle probe backed by retail IsLocationBlocked({ ..., CheckUnits = false }),
-- augmented with D136 B2 AutoActivate DeathAreaSwitchRoom trigger-disk exclusion zones,
-- wrapped in the room-scoped L1 quantized grid cache so different anchors in the same room
-- never repeat engine FFI calls for the same tile.
local function makeBlockedProbe(self, g, st, cellSize, anchorId, anchorX, anchorY, relative, opts)
  local useL1 = (opts.noCache ~= true) and (opts.checkUnits ~= true) and (not relative)
  local autoDoorClearance = resolveParam(
    self, opts, "seatNavAutoDoorClearance",
    finite(opts.autoDoorClearance) and opts.autoDoorClearance >= 0 and opts.autoDoorClearance or nil,
    Part.DEFAULT_AUTO_DOOR_CLEARANCE
  )
  local autoDoorDefaultRadius = resolveParam(
    self, opts, "seatNavAutoDoorDefaultRadius",
    finite(opts.autoDoorDefaultRadius) and opts.autoDoorDefaultRadius > 0 and opts.autoDoorDefaultRadius or nil,
    Part.DEFAULT_AUTO_DOOR_RADIUS
  )
  local autoDoorZones, unverifiedAutoDoors = {}, 0
  if opts.ignoreAutoDoors ~= true then
    if relative then
      -- D136 B2 (R3 fix): never silently skip AutoActivate door exclusion on relative anchors.
      recordNavFallback(self, "auto_door_relative_anchor", "anchor=" .. tostring(anchorId))
    else
      autoDoorZones, unverifiedAutoDoors = collectAutoSwitchDoorZones(self, g, autoDoorClearance, autoDoorDefaultRadius)
    end
  end
  local hasAutoDoors = #autoDoorZones > 0
  local rawFn, hasProbe

  if type(opts.isBlocked) == "function" then
    rawFn, hasProbe = opts.isBlocked, true
    useL1 = opts.useL1 == true
  elseif relative or type(g) ~= "table" or type(g.IsLocationBlocked) ~= "function" then
    local noWall = function() return false end
    if hasAutoDoors then
      return function(x, y) return inAutoDoorZones(autoDoorZones, x, y) end, true, autoDoorZones, noWall, unverifiedAutoDoors
    end
    return noWall, false, autoDoorZones, noWall, unverifiedAutoDoors
  else
    local refId, refX, refY
    if stockId(anchorId) and finite(anchorX) and finite(anchorY) then
      refId, refX, refY = anchorId, anchorX, anchorY
    elseif stockId(opts.refId) then
      local rx, ry = self:location(opts.refId)
      if finite(rx) and finite(ry) then refId, refX, refY = opts.refId, rx, ry end
    end
    if not refId and type(self.StockHero) == "function" then
      local stockHero = self:StockHero()
      if type(stockHero) == "table" and stockId(stockHero.ObjectId) then
        local rx, ry = self:location(stockHero.ObjectId)
        if finite(rx) and finite(ry) then refId, refX, refY = stockHero.ObjectId, rx, ry end
      end
    end
    if not refId then
      local noWall = function() return false end
      if hasAutoDoors then
        return function(x, y) return inAutoDoorZones(autoDoorZones, x, y) end, true, autoDoorZones, noWall, unverifiedAutoDoors
      end
      return noWall, false, autoDoorZones, noWall, unverifiedAutoDoors
    end

    local checkUnits = opts.checkUnits == true
    local isBlockedFn = g.IsLocationBlocked
    rawFn = function(x, y)
      local ok, blocked = pcall(isBlockedFn, {
        Id = refId,
        OffsetX = x - refX,
        OffsetY = y - refY,
        CheckUnits = checkUnits,
      })
      return ok and blocked == true
    end
    hasProbe = true
  end

  if not useL1 then
    if hasAutoDoors then
      return function(x, y)
        if inAutoDoorZones(autoDoorZones, x, y) then return true end
        return rawFn(x, y) == true
      end, true, autoDoorZones, rawFn, unverifiedAutoDoors
    end
    return rawFn, hasProbe, autoDoorZones, rawFn, unverifiedAutoDoors
  end

  local csBucket = math.floor(cellSize + 0.5)
  local l1Bucket = st.l1[csBucket]
  if not l1Bucket then
    l1Bucket = {}
    st.l1[csBucket] = l1Bucket
  end
  local stats = st.stats
  local l1Limit = resolveParam(self, opts, "seatNavL1Limit", opts.l1Limit, Part.L1_LIMIT)

  return function(x, y)
    if hasAutoDoors and inAutoDoorZones(autoDoorZones, x, y) then
      return true
    end
    local gx = math.floor(x / cellSize + 0.5)
    local gy = math.floor(y / cellSize + 0.5)
    local lx, ly = gx * cellSize, gy * cellSize
    -- Use L1 cache whenever the probe lies on the shared room lattice.
    if math.abs(x - lx) <= 1e-3 and math.abs(y - ly) <= 1e-3 then
      local key = packGrid(gx, gy)
      local cached = l1Bucket[key]
      if cached ~= nil then
        stats.l1Hits = stats.l1Hits + 1
        return cached
      end
      stats.l1Misses = stats.l1Misses + 1
      local res = rawFn(x, y) == true
      if st.l1Count >= l1Limit then
        st.l1 = { [csBucket] = {} }
        l1Bucket = st.l1[csBucket]
        st.l1Count = 0
      end
      l1Bucket[key] = res
      st.l1Count = st.l1Count + 1
      return res
    end
    return rawFn(x, y) == true
  end, hasProbe or hasAutoDoors, autoDoorZones, rawFn, unverifiedAutoDoors
end

function Game:SeatNavResetCache()
  self.seatNav = nil
end

-- Builds (or retrieves from L2 LRU cache) a connected local walkable domain and
-- obstacle clearance SDF around `anchorIdOrXY`.
function Game:SeatNavDomain(anchorIdOrXY, opts)
  opts = type(opts) == "table" and opts or {}
  local clockFn = clockOf(self, opts)
  local tStart = nowMs(clockFn)
  local g = rom and rom.game
  local st = ensureState(self, g)
  st.stats.calls.domain = st.stats.calls.domain + 1

  local ax, ay, anchorId, relative = resolveAnchor(self, anchorIdOrXY)
  local cs = resolveParam(self, opts, "scatterCellSize", finite(opts.cellSize) and opts.cellSize > 0 and opts.cellSize or nil, NavScatter.DEFAULT_CELL_SIZE)
  local maxRadius = resolveParam(self, opts, "scatterMaxRadius", finite(opts.maxRadius) and opts.maxRadius > 0 and opts.maxRadius or nil, NavScatter.DEFAULT_MAX_RADIUS)
  local maxCells = resolveParam(self, opts, "scatterMaxCells", finite(opts.maxCells) and opts.maxCells >= 1 and math.floor(opts.maxCells) or nil, NavScatter.DEFAULT_MAX_CELLS)
  local seedRings = (finite(opts.seedSearchRings) and opts.seedSearchRings >= 0) and math.floor(opts.seedSearchRings) or 2
  local l2Limit = resolveParam(self, opts, "seatNavL2Limit", opts.l2Limit, Part.L2_LIMIT)

  local canCache = opts.noCache ~= true and opts.isBlocked == nil and opts.checkUnits ~= true and not relative
  local probeFn, hasProbe, autoDoorZones, rawWallFn, unverifiedAutoDoors = makeBlockedProbe(self, g, st, cs, anchorId, ax, ay, relative, opts)
  local hasUnverifiedAutoDoors = (unverifiedAutoDoors or 0) > 0
  if hasUnverifiedAutoDoors then canCache = false end
  local seedX, seedY, seedProjected, projectionBlocked, rawWallBlocked = ax, ay, false, false, false
  if #autoDoorZones > 0 and not relative then
    seedX, seedY, seedProjected, projectionBlocked, rawWallBlocked = projectOutOfAutoDoorZones(
      self, g, ax, ay, autoDoorZones, cs, probeFn, rawWallFn, opts)
  end
  local doorSig = "0"
  if #autoDoorZones > 0 then
    local parts = {}
    for i = 1, #autoDoorZones do
      local z = autoDoorZones[i]
      parts[i] = ("%s:%d,%d:%d"):format(tostring(z.id), math.floor(z.x + 0.5), math.floor(z.y + 0.5), math.floor(z.radius + 0.5))
    end
    doorSig = table.concat(parts, ";")
  end

  -- Snap cacheable domain origins to the shared room lattice (qx*cs, qy*cs) so
  -- both L1 tile probes and L2 connected domains reuse across nearby anchors!
  local qx = math.floor(seedX / cs + 0.5)
  local qy = math.floor(seedY / cs + 0.5)
  local originX = canCache and (qx * cs) or seedX
  local originY = canCache and (qy * cs) or seedY
  if seedProjected and inAutoDoorZones(autoDoorZones, originX, originY) then
    originX, originY = seedX, seedY
  end

  local l2Key
  if canCache then
    l2Key = ("%d:%d:%d:%d:%d:%d:%s:%s"):format(qx, qy, math.floor(cs), math.floor(maxRadius), maxCells, seedRings, hasProbe and "1" or "0", doorSig)
    local hit = st.l2Map[l2Key]
    if hit then
      st.stats.l2Hits = st.stats.l2Hits + 1
      lruTouch(st.l2Order, l2Key)
      hit.anchorId = anchorId or hit.anchorId
      local totalMs = math.max(0, nowMs(clockFn) - tStart)
      recordTiming(st, 0, 0, nil, nil, totalMs)
      return hit, true
    end
    st.stats.l2Misses = st.stats.l2Misses + 1
  end

  local domain = NavScatter.buildLocalDomain(originX, originY, probeFn, {
    cellSize = cs,
    maxRadius = maxRadius,
    maxCells = maxCells,
    seedSearchRings = seedRings,
    clock = clockFn,
    config = activeConfig(self, opts),
  })
  domain.id = st.nextDomainId
  st.nextDomainId = st.nextDomainId + 1
  domain.anchorId = anchorId
  domain.relative = relative
  domain.load = st.load
  domain.seedProjected = seedProjected == true
  domain.projectionBlocked = projectionBlocked == true
  domain.rawWallBlocked = rawWallBlocked == true
  domain.autoDoorZones = autoDoorZones
  domain.autoDoorUnverified = hasUnverifiedAutoDoors
  domain.unverifiedAutoDoors = unverifiedAutoDoors or 0

  if canCache and l2Key then
    lruPut(st.l2Map, st.l2Order, l2Limit, l2Key, domain)
  end

  local totalMs = math.max(0, nowMs(clockFn) - tStart)
  recordTiming(st, domain.profile.floodFillMs, domain.profile.sdfMs, nil, nil, totalMs)
  return domain, false
end

local function buildL3Key(domainId, anchorX, anchorY, solveActors, minSep, wallClearance, opts)
  local parts = {
    tostring(domainId),
    tostring(math.floor(anchorX / 4 + 0.5)),
    tostring(math.floor(anchorY / 4 + 0.5)),
    tostring(#solveActors),
    tostring(math.floor(minSep + 0.5)),
    tostring(math.floor(wallClearance + 0.5)),
  }
  if type(opts) == "table" then
    local coneHalf = (finite(opts.coneHalfAngleDeg) and opts.coneHalfAngleDeg)
      or (finite(opts.coneAngleDeg) and opts.coneAngleDeg * 0.5)
      or (NavScatter.DEFAULT_CONE_DEG * 0.5)
    local dh = opts.desiredHeading
    if type(dh) == "table" and finite(dh.x) and finite(dh.y) then
      parts[#parts + 1] = ("H:%d,%d:%d"):format(
        math.floor(dh.x * 100 + 0.5),
        math.floor(dh.y * 100 + 0.5),
        math.floor(coneHalf + 0.5))
    elseif finite(opts.desiredAngle) then
      parts[#parts + 1] = ("A:%d:%d"):format(
        math.floor((opts.desiredAngle % 360) + 0.5),
        math.floor(coneHalf + 0.5))
    end
  end
  for i = 1, #solveActors do
    local a = solveActors[i]
    local fx = a.fixed and "F" or "M"
    local px = finite(a.x) and tostring(math.floor(a.x / 4 + 0.5)) or "n"
    local py = finite(a.y) and tostring(math.floor(a.y / 4 + 0.5)) or "n"
    parts[#parts + 1] = fx .. ":" .. px .. "," .. py
  end
  return table.concat(parts, "|")
end

-- Normalizes a seat list (seat numbers or actor tables) and solves optimal
-- non-overlapping connected scatter destinations around `anchorIdOrXY`, using
-- L2 connected-domain cache and L3 scatter-solution LRU cache.
function Game:SeatNavScatter(anchorIdOrXY, seats, opts)
  opts = type(opts) == "table" and opts or {}
  seats = type(seats) == "table" and seats or {}
  local clockFn = clockOf(self, opts)
  local tStart = nowMs(clockFn)
  local g = rom and rom.game
  local st = ensureState(self, g)
  st.stats.calls.scatter = st.stats.calls.scatter + 1

  local exactAx, exactAy, _, relative = resolveAnchor(self, anchorIdOrXY)
  local domain, l2Hit
  if opts.domain then
    domain, l2Hit = opts.domain, true
  else
    domain, l2Hit = (self.SeatNavDomain or Game.SeatNavDomain)(self, anchorIdOrXY, opts)
  end

  local targetAx = (not relative and not (domain and domain.seedProjected) and finite(exactAx)) and exactAx or domain.anchorX
  local targetAy = (not relative and not (domain and domain.seedProjected) and finite(exactAy)) and exactAy or domain.anchorY

  local solveActors = {}
  local fixedCount = 0
  if type(opts.fixedPoints) == "table" then
    for idx, fp in ipairs(opts.fixedPoints) do
      local fx = fp.x or fp.X or fp[1]
      local fy = fp.y or fp.Y or fp[2]
      if finite(fx) and finite(fy) then
        fixedCount = fixedCount + 1
        solveActors[#solveActors + 1] = {
          id = fp.id or ("fixed_" .. idx),
          x = fx,
          y = fy,
          fixed = true,
        }
      end
    end
  end

  local meta = {}
  for idx, entry in ipairs(seats) do
    local seatNum, unitId, actorId, x, y, fixed
    if type(entry) == "number" then
      seatNum = entry
      unitId = type(self.BindHero) == "function" and self:BindHero(seatNum) or nil
      actorId = seatNum
      if unitId then x, y = self:location(unitId) end
      fixed = false
    elseif type(entry) == "table" then
      seatNum = entry.seat
      unitId = entry.unitId or entry.ObjectId or (seatNum and type(self.BindHero) == "function" and self:BindHero(seatNum)) or nil
      actorId = entry.id or seatNum or unitId or idx
      x = entry.x or entry.X
      y = entry.y or entry.Y
      if (not finite(x) or not finite(y)) and stockId(unitId) then
        x, y = self:location(unitId)
      end
      fixed = entry.fixed == true
    end
    meta[idx] = { seat = seatNum, unitId = unitId, id = actorId }
    solveActors[#solveActors + 1] = {
      id = actorId,
      x = finite(x) and x or nil,
      y = finite(y) and y or nil,
      fixed = fixed,
    }
  end

  local minSep = resolveParam(self, opts, "scatterMinSep", finite(opts.minSep) and opts.minSep >= 0 and opts.minSep or nil, NavScatter.DEFAULT_MIN_SEP)
  local wallClearance = resolveParam(self, opts, "scatterWallClearance", finite(opts.wallClearance) and opts.wallClearance >= 0 and opts.wallClearance or nil, NavScatter.DEFAULT_WALL_CLEARANCE)
  local l3Limit = resolveParam(self, opts, "seatNavL3Limit", opts.l3Limit, Part.L3_LIMIT)
  local canL3 = opts.noCache ~= true and domain and domain.id ~= nil and not domain.relative
    and domain.autoDoorUnverified ~= true
    and opts.anchorWeight == nil and opts.moveWeight == nil and opts.sepWeight == nil and opts.wallWeight == nil
    and opts.coneWeight == nil

  local l3Key
  local solved, diag
  local l3Hit = false
  if canL3 then
    l3Key = buildL3Key(domain.id, targetAx, targetAy, solveActors, minSep, wallClearance, opts)
    local cached = st.l3Map[l3Key]
    if cached then
      st.stats.l3Hits = st.stats.l3Hits + 1
      lruTouch(st.l3Order, l3Key)
      solved = cached.solved
      diag = copyTable(cached.diag)
      diag.cacheHit = "L3"
      diag.qpSolveMs = 0
      l3Hit = true
    else
      st.stats.l3Misses = st.stats.l3Misses + 1
    end
  end

  if not l3Hit then
    local solveOpts = copyTable(opts)
    solveOpts.anchorX = targetAx
    solveOpts.anchorY = targetAy
    solveOpts.clock = clockFn
    solveOpts.config = activeConfig(self, opts)
    solved, diag = NavScatter.solveScatter(domain, solveActors, solveOpts)
    diag.cacheHit = l2Hit and "L2" or "none"
    if diag and diag.degraded == true then
      recordNavFallback(self, "scatter_degraded",
        ("seats=%d empty=%s projected=%s"):format(#seats, tostring(domain and domain.empty == true), tostring(domain and domain.seedProjected == true)))
    end
    if canL3 and l3Key then
      local cachedSolved = {}
      for i = 1, #solved do cachedSolved[i] = copyTable(solved[i]) end
      lruPut(st.l3Map, st.l3Order, l3Limit, l3Key, {
        solved = cachedSolved,
        diag = copyTable(diag),
      })
    end
  end

  local results = {}
  local projBlocked = domain and domain.projectionBlocked == true
  local rawWallBlocked = domain and domain.rawWallBlocked == true
  local autoDoorUnverified = domain and domain.autoDoorUnverified == true
  local doorZones = domain and domain.autoDoorZones or nil
  if projBlocked then
    diag.projectionBlocked = true
  end
  if autoDoorUnverified then
    diag.autoDoorUnverified = true
  end
  for idx = 1, #seats do
    local res = solved[fixedCount + idx]
    local m = meta[idx]
    local insideDoor = (type(doorZones) == "table" and #doorZones > 0)
      and inAutoDoorZones(doorZones, res.x, res.y) or false
    -- D136 B2 (R2d / F-R3-4 / Round 6): mark wall-blocked, inside-door, or
    -- unverified-auto-door points `blocked = true` so callers skip teleporting
    -- or spawning seats until active AutoActivate doors are verified safe.
    local ptBlocked = (autoDoorUnverified or (projBlocked and (rawWallBlocked or insideDoor))) or nil
    results[idx] = {
      id = m.id,
      seat = m.seat,
      unitId = m.unitId,
      x = res.x,
      y = res.y,
      dx = res.x - targetAx,
      dy = res.y - targetAy,
      fixed = res.fixed,
      clearance = res.clearance,
      distToAnchor = res.distToAnchor,
      blocked = ptBlocked,
      insideAutoDoor = (projBlocked and insideDoor) or nil,
      autoDoorUnverified = autoDoorUnverified or nil,
    }
  end

  local totalMs = math.max(0, nowMs(clockFn) - tStart)
  diag.totalMs = totalMs
  diag.floodFillMs = l2Hit and 0 or (domain.profile and domain.profile.floodFillMs or 0)
  diag.sdfMs = l2Hit and 0 or (domain.profile and domain.profile.sdfMs or 0)
  recordTiming(st, nil, nil, diag.qpSolveMs or 0, nil, totalMs)

  return results, diag, domain
end

-- Collects live positions of all other online seat heroes for dynamic avoidance.
local function collectOtherSeatActors(self, excludeUnitId, excludeSeat)
  local others = {}
  if type(self.OnlineSeats) ~= "function" or type(self.SeatHero) ~= "function" then
    return others
  end
  for _, s in ipairs(self:OnlineSeats()) do
    if s ~= excludeSeat then
      local hero = self:SeatHero(s)
      if type(hero) == "table" and stockId(hero.ObjectId) and hero.ObjectId ~= excludeUnitId and not hero.IsDead then
        local ox, oy = self:location(hero.ObjectId)
        if finite(ox) and finite(oy) then
          others[#others + 1] = { id = s, priority = s, x = ox, y = oy, radius = 44 }
        end
      end
    end
  end
  return others
end

local function resolveFinalAngle(self, g, unitId, origAngle, opts)
  if type(opts) == "table" and finite(opts.finalAngle) then
    return opts.finalAngle % 360
  end
  if type(opts) == "table" and stockId(opts.faceTargetId) then
    local ux, uy = self:location(unitId)
    local tx, ty = self:location(opts.faceTargetId)
    if finite(ux) and finite(uy) and finite(tx) and finite(ty) then
      local ang = Aim.angle(tx - ux, ty - uy)
      if finite(ang) then return ang end
    end
  end
  if (type(opts) ~= "table" or opts.restoreFacing ~= false) and finite(origAngle) then
    return origAngle % 360
  end
  return nil
end

local function applyFinalFacing(g, unitId, targetAngle, opts)
  if type(g) ~= "table" or not stockId(unitId) or not finite(targetAngle) then return false end
  opts = type(opts) == "table" and opts or {}
  local dur = finite(opts.turnDuration) and opts.turnDuration >= 0 and opts.turnDuration or 0.12
  local turned = false
  if type(g.SetAngle) == "function" then
    local ok = pcall(g.SetAngle, { Id = unitId, Angle = targetAngle, Duration = dur })
    if ok then turned = true end
  end
  if type(g.SetGoalAngle) == "function" then
    local ok = pcall(g.SetGoalAngle, { Id = unitId, Angle = targetAngle, CompleteAngle = true })
    if ok then turned = true end
  end
  if turned and opts.turnWait ~= false and type(g.wait) == "function" then
    local waitSec = finite(opts.turnWait) and opts.turnWait or dur
    if waitSec > 0 then pcall(g.wait, waitSec) end
  end
  return turned
end

-- Drives `seat`'s unit to (goalX, goalY) along A* + supercover string-pulled
-- waypoints using retail MoveHeroToRoomPosition, acquiring the unified
-- `seatNav` per-seat input lock (and temporary `H2TSeatNav` unit phasing when
-- dispersing overlapping heroes) with guaranteed pcall-finally release so
-- story/cutscene/scatter coroutines never deadlock or leak locks.
function Game:SeatNavMove(seat, goalX, goalY, opts)
  opts = type(opts) == "table" and opts or {}
  local g = rom and rom.game
  if type(g) ~= "table" then return false, "game unavailable" end
  local st = ensureState(self, g)
  st.stats.calls.move = st.stats.calls.move + 1
  local clockFn = clockOf(self, opts)

  local seatNum = type(seat) == "number" and seat or opts.seat
  if seatNum == nil and type(seat) == "table" and type(self.SeatOfHero) == "function" then
    seatNum = self:SeatOfHero(seat)
  end
  local unitId = opts.unitId
    or (type(seat) == "table" and seat.ObjectId)
    or (seatNum and type(self.BindHero) == "function" and self:BindHero(seatNum))
  if not stockId(unitId) then return false, "invalid unit id" end

  local hero = resolveSeatHero(self, g, seat, seatNum, unitId)
  local origAngle = Aim.facing(g, unitId)
  local hooks = type(self.Hooks) == "function" and self:Hooks() or nil
  local moveFn = opts.moveFn or (hooks and Hooks.original(hooks, g, "MoveHeroToRoomPosition")) or g.MoveHeroToRoomPosition
  local fallbackTeleport = opts.fallbackTeleport ~= false
  local arrivalTol = resolveParam(self, opts, "seatNavArrivalTol", finite(opts.arrivalTolerance) and opts.arrivalTolerance > 0 and opts.arrivalTolerance or nil, Part.DEFAULT_ARRIVAL_TOL)
  local overlapRadius = resolveParam(self, opts, "seatNavOverlapRadius", finite(opts.overlapRadius) and opts.overlapRadius > 0 and opts.overlapRadius or nil, Part.DEFAULT_OVERLAP_RADIUS)

  local function doTeleportFallback(reason)
    if not fallbackTeleport then return false, reason end
    local tpArgs
    if type(opts.teleportArgs) == "table" then
      tpArgs = copyTable(opts.teleportArgs)
    elseif finite(goalX) and finite(goalY) then
      tpArgs = { OffsetX = math.floor(goalX + 0.5), OffsetY = math.floor(goalY + 0.5) }
    elseif stockId(opts.fallbackDestinationId) then
      tpArgs = { DestinationId = opts.fallbackDestinationId }
    else
      return false, reason
    end
    local ok, err = TeleportAction.run(g, unitId, tpArgs, opts.teleportOpts)
    if ok then return true, "teleport:" .. tostring(reason) end
    return false, tostring(err or reason)
  end

  local lockToken = acquireNavLock(self, st, seatNum)
  local phasingToken = nil
  local usedNativeSteer = false

  local function pushNativeSteer(mx, my)
    if type(seatNum) ~= "number" or type(self.PushInput) ~= "function" then return false end
    if mx == 0 and my == 0 then
      if st and type(st.activeSteer) == "table" then st.activeSteer[seatNum] = nil end
    else
      if st and type(st.activeSteer) == "table" then st.activeSteer[seatNum] = { x = mx, y = my } end
    end
    self.inputSequences = self.inputSequences or {}
    local seq = (self.inputSequences[seatNum] or 0) + 1
    self.inputSequences[seatNum] = seq
    local frame = Input.frame(0, seatNum, { moveX = mx, moveY = my, buttons = 0 }, seq)
    if not frame then return false end
    local okPush, accepted = pcall(self.PushInput, self, seatNum, frame)
    return okPush and accepted ~= false
  end

  local okRun, resOk, resReason = pcall(function()
    local startX, startY = self:location(unitId)
    local hasCoords = finite(startX) and finite(startY) and finite(goalX) and finite(goalY)

    if not hasCoords then
      if opts.phasing == true then
        phasingToken = acquirePhasing(self, g, st, hero, unitId)
      end
      if type(moveFn) == "function" and stockId(opts.fallbackDestinationId) then
        local own = copyTable(opts.moveArgs)
        own.MoverId = unitId
        own.DestinationId = opts.fallbackDestinationId
        own.SkipInputBlock = true
        local ok, err = pcall(moveFn, own)
        if ok then return true, "direct_move" end
        return false, tostring(err)
      end
      return doTeleportFallback("no_location")
    end

    local initDx, initDy = goalX - startX, goalY - startY
    local initDist = math.sqrt(initDx * initDx + initDy * initDy)
    if initDist <= (opts.successDistance or 32) then
      return true, "already_there"
    end

    local canNativeSteer = opts.moveFn == nil
      and opts.useNativeSteer ~= false
      and type(seatNum) == "number"
      and type(self.InputStatus) == "function"
      and self:InputStatus(seatNum) == "ready"
      and type(self.PushInput) == "function"
      and type(g.wait) == "function"

    if not canNativeSteer and (type(moveFn) ~= "function" or type(g.SpawnObstacle) ~= "function") then
      return doTeleportFallback("move_unavailable")
    end

    local otherActors = collectOtherSeatActors(self, unitId, seatNum)
    local startsOverlapping = false
    for _, oa in ipairs(otherActors) do
      local odx, ody = oa.x - startX, oa.y - startY
      if odx * odx + ody * ody < overlapRadius * overlapRadius then
        startsOverlapping = true
        break
      end
    end
    if opts.phasing ~= false and (opts.phasing == true or startsOverlapping) then
      phasingToken = acquirePhasing(self, g, st, hero, unitId)
    end

    local domain = opts.domain or (self.SeatNavDomain or Game.SeatNavDomain)(self, { x = goalX, y = goalY, id = opts.anchorId }, opts)
    local path = NavScatter.findPath(domain, startX, startY, goalX, goalY, {
      expand = opts.expand ~= false,
      dynamicActors = phasingToken and nil or otherActors,
      maxExpansions = opts.maxExpansions,
      clock = clockFn,
    })
    recordTiming(st, nil, nil, nil, path.astarMs or 0, nil)

    if not path.reachable or #path.waypoints == 0 then
      return doTeleportFallback("unreachable:" .. tostring(path.reason))
    end

    local startedAt = clockFn()
    local rawTimeout = (finite(opts.timeout) and opts.timeout > 0) and opts.timeout
      or (type(opts.moveArgs) == "table" and finite(opts.moveArgs.Timeout) and opts.moveArgs.Timeout)
      or nil
    local totalTimeout = resolveParam(self, opts, "seatNavDefaultTimeoutSec", rawTimeout, Part.DEFAULT_TIMEOUT)
    local baseSuccess = (finite(opts.successDistance) and opts.successDistance > 0) and opts.successDistance
      or (type(opts.moveArgs) == "table" and finite(opts.moveArgs.SuccessDistance) and opts.moveArgs.SuccessDistance)
      or 32

    local waypoints = path.waypoints

    -- Closed-loop native virtual-pad waypoint tracking: drives both stock and
    -- guest PlayerUnits identically with real retail locomotion (MelinoeRun),
    -- avoiding retail Move() vs zero-stick virtual-pad cancellation.
    if canNativeSteer then
      usedNativeSteer = true
      local stepWait = resolveParam(self, opts, "seatNavSteerStepSec", finite(opts.steerStep) and opts.steerStep > 0 and opts.steerStep or nil, Part.DEFAULT_STEER_STEP)
      local stallLimit = resolveParam(self, opts, "seatNavStallTimeoutSec", finite(opts.stallTimeout) and opts.stallTimeout > 0 and opts.stallTimeout or nil, Part.DEFAULT_STALL_TIMEOUT)
      local approachDist = resolveParam(self, opts, "scatterApproachDist", finite(opts.approachDist) and opts.approachDist >= 0 and opts.approachDist or nil, NavScatter.DEFAULT_APPROACH_DIST)
      local minContract = resolveParam(self, opts, "scatterMinContract", finite(opts.minContract) and opts.minContract > 0 and opts.minContract or nil, NavScatter.DEFAULT_MIN_CONTRACT)
      for i = 2, #waypoints do
        local wp = waypoints[i]
        local isFinal = (i == #waypoints)
        local legSuccess = isFinal and math.max(12, math.min(baseSuccess, 18)) or math.max(baseSuccess, 36)
        local bestDist = math.huge
        local lastProgressAt = clockFn()
        while true do
          local nowT = clockFn()
          if (nowT - startedAt) >= totalTimeout then
            return doTeleportFallback("timeout")
          end
          local curX, curY = self:location(unitId)
          if not finite(curX) or not finite(curY) then
            return doTeleportFallback("lost_location")
          end
          local dx, dy = wp.x - curX, wp.y - curY
          local dist = math.sqrt(dx * dx + dy * dy)
          if dist <= legSuccess then
            break
          end
          if dist < bestDist - 3 then
            bestDist = dist
            lastProgressAt = nowT
          elseif (nowT - lastProgressAt) >= stallLimit then
            return doTeleportFallback("stalled")
          end
          local ux, uy = dx / dist, dy / dist
          -- D125: turn-while-walking curved terminal approach on the final leg
          -- (last ~110px) so the hero enters the goal tangent to targetAngle
          -- without a stiff post-stop in-place pivot.
          local curvedApproach = false
          if isFinal and opts.turnWhileWalking ~= false then
            local targetAngle = resolveFinalAngle(self, g, unitId, origAngle, opts)
            if targetAngle ~= nil then
              local app = NavScatter.computeApproachVelocity(curX, curY, wp.x, wp.y, targetAngle, {
                domain = domain,
                approachDist = approachDist,
                minContract = minContract,
                tangentGain = opts.tangentGain,
                config = activeConfig(self, opts),
              })
              if app.curved then
                ux, uy = app.dirX, app.dirY
                curvedApproach = true
              end
            end
          end
          if not phasingToken and not curvedApproach then
            local freshOthers = collectOtherSeatActors(self, unitId, seatNum)
            if #freshOthers > 0 and dist > 48 then
              local avoid = NavScatter.stepAvoidance(
                { id = seatNum or unitId, priority = seatNum or 0, x = curX, y = curY, radius = 44 },
                wp,
                freshOthers,
                { domain = domain, stepDist = math.min(dist * 0.6, 120), config = activeConfig(self, opts) }
              )
              if avoid.adjusted and avoid.speedScale > 0 and (avoid.dirX ~= 0 or avoid.dirY ~= 0) then
                ux, uy = avoid.dirX, avoid.dirY
              end
            end
          end
          local mag = isFinal and math.min(1.0, math.max(0.35, dist / 52)) or 1.0
          if not pushNativeSteer(ux * mag, uy * mag) then
            return doTeleportFallback("steer_refused")
          end
          g.wait(stepWait)
        end
      end
      pushNativeSteer(0, 0)
      local endX, endY = self:location(unitId)
      if finite(endX) and finite(endY) then
        local remDx, remDy = goalX - endX, goalY - endY
        local remDist = math.sqrt(remDx * remDx + remDy * remDy)
        if remDist > arrivalTol then
          return doTeleportFallback("stalled")
        end
      end
      return true, "arrived"
    end

    local function moveLegTo(wx, wy, isFinal, remainingTime)
      local markerOk, marker = pcall(g.SpawnObstacle, {
        Name = "InvisibleTarget",
        Group = "Scripting",
        LocationX = math.floor(wx + 0.5),
        LocationY = math.floor(wy + 0.5),
      })
      if not markerOk or not stockId(marker) then
        return false, "spawn_marker_failed"
      end
      local legArgs = copyTable(opts.moveArgs)
      legArgs.MoverId = unitId
      legArgs.DestinationId = marker
      legArgs.SkipInputBlock = true
      legArgs.SuccessDistance = isFinal and baseSuccess or math.max(baseSuccess, 40)
      legArgs.NotifyDistance = legArgs.SuccessDistance + 8
      legArgs.ContinueToGoal = not isFinal
      legArgs.Timeout = math.max(0.25, remainingTime)
      local ok, err = pcall(moveFn, legArgs)
      destroyMarker(g, marker)
      return ok, err
    end

    for i = 2, #waypoints do
      local elapsed = clockFn() - startedAt
      local remaining = totalTimeout - elapsed
      if remaining <= 0.05 then
        return doTeleportFallback("timeout")
      end

      local wp = waypoints[i]
      local isFinal = (i == #waypoints)
      if not phasingToken then
        local curX, curY = self:location(unitId)
        if finite(curX) and finite(curY) then
          local freshOthers = collectOtherSeatActors(self, unitId, seatNum)
          local distToWp = math.sqrt((wp.x - curX) * (wp.x - curX) + (wp.y - curY) * (wp.y - curY))
          if #freshOthers > 0 and distToWp > 48 then
            local avoid = NavScatter.stepAvoidance(
              { id = seatNum or unitId, priority = seatNum or 0, x = curX, y = curY, radius = 44 },
              wp,
              freshOthers,
              { domain = domain, stepDist = math.min(distToWp * 0.6, 120) }
            )
            if avoid.adjusted and avoid.speedScale > 0 then
              local okAvoid = moveLegTo(avoid.x, avoid.y, false, math.min(remaining * 0.5, 1.0))
              if not okAvoid then
                return doTeleportFallback("avoid_leg_failed")
              end
              remaining = totalTimeout - (clockFn() - startedAt)
              if remaining <= 0.05 then
                return doTeleportFallback("timeout")
              end
            end
          end
        end
      end

      local legsLeft = #waypoints - i + 1
      local legBudget = isFinal and remaining or math.max(0.5, remaining / legsLeft * 1.35)
      local okLeg, errLeg = moveLegTo(wp.x, wp.y, isFinal, math.min(remaining, legBudget))
      if not okLeg then
        return doTeleportFallback("move_error:" .. tostring(errLeg))
      end
    end

    local endX, endY = self:location(unitId)
    if finite(endX) and finite(endY) then
      local remDx, remDy = goalX - endX, goalY - endY
      local remDist = math.sqrt(remDx * remDx + remDy * remDy)
      if remDist > arrivalTol then
        return doTeleportFallback("stalled")
      end
    end

    return true, "arrived"
  end)

  -- Guaranteed finally cleanup: halt steer, restore/align target facing while
  -- seatNav lock is still held so authority snapshots sync final authA to guests,
  -- then release temporary phasing and release seatNav lock.
  if usedNativeSteer then
    pushNativeSteer(0, 0)
    if type(g.Stop) == "function" then pcall(g.Stop, { Id = unitId }) end
  elseif st and type(st.activeSteer) == "table" and type(seatNum) == "number" then
    st.activeSteer[seatNum] = nil
  end
  if okRun and resOk then
    local targetAngle = resolveFinalAngle(self, g, unitId, origAngle, opts)
    if targetAngle ~= nil then
      -- D125: turn-while-walking already aligns facing during the final run arc;
      -- only apply a brief residual SetAngle polish when extreme narrow terrain
      -- prevented curved entry and left > residualTurnTol (default 25 deg) error.
      local curAngle = Aim.facing(g, unitId)
      local residualTol = resolveParam(
        self, opts, "seatNavResidualTurnTolDeg",
        (finite(opts.residualTurnTol) and opts.residualTurnTol >= 0) and opts.residualTurnTol or nil,
        Part.DEFAULT_RESIDUAL_TURN_TOL
      )
      if curAngle == nil or Aim.diff(curAngle, targetAngle) > residualTol then
        applyFinalFacing(g, unitId, targetAngle, opts)
      end
    end
  end
  releasePhasing(self, g, phasingToken)
  releaseNavLock(self, lockToken)

  if not okRun then
    return false, "error:" .. tostring(resOk)
  end
  return resOk, resReason
end

-- Detects overlapping seats around `anchorIdOrXY` and disperses them to
-- optimal connected scatter endpoints via A* waypoints (or teleport).
function Game:SeatNavResolveOverlap(anchorIdOrXY, seats, opts)
  opts = type(opts) == "table" and opts or {}
  local g = rom and rom.game
  local st = ensureState(self, g)
  st.stats.calls.overlap = st.stats.calls.overlap + 1
  local seatList = type(seats) == "table" and seats or (type(self.OnlineSeats) == "function" and self:OnlineSeats() or {})

  local actors = {}
  for _, entry in ipairs(seatList) do
    local s = type(entry) == "table" and entry.seat or entry
    local unitId = type(entry) == "table" and entry.unitId or (s and type(self.BindHero) == "function" and self:BindHero(s))
    if stockId(unitId) then
      local ux, uy = self:location(unitId)
      if finite(ux) and finite(uy) then
        actors[#actors + 1] = {
          id = s or unitId,
          seat = s,
          unitId = unitId,
          x = ux,
          y = uy,
          origAngle = Aim.facing(g, unitId),
          fixed = type(entry) == "table" and entry.fixed == true or false,
        }
      end
    end
  end

  -- D125: capture unified pre-scatter facing from explicit finalAngle, anchor
  -- hero, or first actor so dispersed teammates turn back to face the room
  -- together (with rotation-invariant per-seat +/-jitterDeg randomization)
  -- before unlocking input.
  local anchorX, anchorY, anchorId = resolveAnchor(self, anchorIdOrXY)
  local sharedOrigAngle = (finite(opts.finalAngle) and (opts.finalAngle % 360))
    or (stockId(anchorId) and Aim.facing(g, anchorId))
    or (actors[1] and actors[1].origAngle)
    or nil

  local rawConeDeg = (finite(opts.coneAngleDeg) and opts.coneAngleDeg)
    or (finite(opts.coneHalfAngleDeg) and opts.coneHalfAngleDeg * 2)
    or nil
  local coneAngleDeg = resolveParam(self, opts, "scatterConeDeg", rawConeDeg, NavScatter.DEFAULT_CONE_DEG)
  local headingJitterDeg = resolveParam(self, opts, "scatterHeadingJitterDeg",
    finite(opts.headingJitterDeg) and math.max(0, opts.headingJitterDeg) or nil,
    NavScatter.DEFAULT_HEADING_JITTER_DEG)
  local jitterSeedBase = finite(opts.headingJitterSeed) and opts.headingJitterSeed or (st.load or 0)
  local anchorQuantized = math.floor((anchorX or 0) / 16 + 0.5) * 4096 + math.floor((anchorY or 0) / 16 + 0.5)

  if #actors < 2 and opts.force ~= true then
    return 0, nil, { skipped = true, minPairDist = math.huge }
  end

  local overlapRadius = resolveParam(self, opts, "seatNavOverlapRadius", finite(opts.overlapRadius) and opts.overlapRadius > 0 and opts.overlapRadius or nil, Part.DEFAULT_OVERLAP_RADIUS)
  local curMinDist = math.huge
  for i = 1, #actors do
    for j = i + 1, #actors do
      local dx, dy = actors[i].x - actors[j].x, actors[i].y - actors[j].y
      local d = math.sqrt(dx * dx + dy * dy)
      if d < curMinDist then curMinDist = d end
    end
  end

  if opts.force ~= true and curMinDist >= overlapRadius then
    return 0, nil, { skipped = true, minPairDist = curMinDist }
  end

  local scatterOpts = copyTable(opts)
  scatterOpts.coneAngleDeg = coneAngleDeg
  if scatterOpts.desiredHeading == nil and scatterOpts.desiredAngle == nil and sharedOrigAngle ~= nil and opts.restoreFacing ~= false then
    scatterOpts.desiredAngle = sharedOrigAngle
  end
  local results, diag, domain = (self.SeatNavScatter or Game.SeatNavScatter)(self, anchorIdOrXY, actors, scatterOpts)
  if type(diag) == "table" then
    diag.sharedOrigAngle = sharedOrigAngle
    diag.coneAngleDeg = coneAngleDeg
  end
  -- D136 B2 (Round 7 R6-3): refuse ALL overlap moves/teleports when active
  -- AutoActivate doors have unreadable coordinates (unverified exclusion zone).
  if (type(diag) == "table" and diag.autoDoorUnverified == true)
    or (type(domain) == "table" and domain.autoDoorUnverified == true) then
    recordNavFallback(self, "seat_nav_overlap_unverified_auto_door",
      "seats=" .. tostring(#actors))
    return 0, results, diag
  end
  local moveNavFn = self.SeatNavMove or Game.SeatNavMove
  local moved = 0
  for idx, res in ipairs(results) do
    local a = actors[idx]
    if not res.fixed and not res.blocked and not res.autoDoorUnverified then
      local dx, dy = res.x - a.x, res.y - a.y
      if dx * dx + dy * dy > 64 then
        moved = moved + 1
        local seatFinalAngle = opts.finalAngle
        if seatFinalAngle == nil and opts.restoreFacing ~= false and opts.faceTargetId == nil then
          local baseAng = sharedOrigAngle or a.origAngle
          if finite(baseAng) then
            seatFinalAngle = NavScatter.jitterHeadingAngle(
              baseAng, headingJitterDeg, jitterSeedBase, anchorQuantized, a.seat or a.unitId or idx)
          end
        end
        if opts.teleport == true then
          TeleportAction.run(g, a.unitId, {
            OffsetX = math.floor(res.x + 0.5),
            OffsetY = math.floor(res.y + 0.5),
          }, opts.teleportOpts)
          local targetAngle = resolveFinalAngle(self, g, a.unitId, seatFinalAngle or sharedOrigAngle or a.origAngle, opts)
          if targetAngle ~= nil then
            applyFinalFacing(g, a.unitId, targetAngle, { turnDuration = 0, turnWait = false })
          end
        else
          local moveOpts = {
            domain = domain,
            unitId = a.unitId,
            seat = a.seat,
            timeout = opts.timeout,
            fallbackTeleport = opts.fallbackTeleport ~= false,
            teleportOpts = opts.teleportOpts,
            clock = opts.clock,
            phasing = opts.phasing ~= false,
            overlapRadius = overlapRadius,
            successDistance = opts.successDistance,
            finalAngle = opts.restoreFacing == false and opts.finalAngle or seatFinalAngle,
            faceTargetId = opts.faceTargetId,
            restoreFacing = opts.restoreFacing,
            turnDuration = opts.turnDuration,
            turnWait = opts.turnWait,
            residualTurnTol = opts.residualTurnTol,
            approachDist = opts.approachDist,
            tangentGain = opts.tangentGain,
          }
          local runMove = function()
            moveNavFn(self, a.seat or a.unitId, res.x, res.y, moveOpts)
          end
          local hero = resolveSeatHero(self, g, nil, a.seat, a.unitId)
          local run = type(g) == "table" and g.CurrentRun or nil
          if opts.async ~= false and type(g) == "table" and type(g.thread) == "function" then
            if type(run) == "table" and type(hero) == "table" and type(self.SeatContext) == "function" then
              pcall(SeatContext.scoped, self:SeatContext(), run, hero, g.thread, runMove)
            else
              g.thread(runMove)
            end
          else
            if type(run) == "table" and type(hero) == "table" and type(self.SeatContext) == "function" then
              SeatContext.scoped(self:SeatContext(), run, hero, runMove)
            else
              runMove()
            end
          end
        end
      end
    end
  end

  return moved, results, diag
end

-- Returns structured performance profile, 3-level cache telemetry, and active
-- seatNav lock diagnostics for authority status.txt, /api/status, and RingLog.
function Game:SeatNavStats()
  local curLoad = mapLoadOf(rom and rom.game)
  local st = self.seatNav
  if not st then
    return {
      load = curLoad,
      p50Ms = 0, maxMs = 0, lastMs = 0,
      last = { floodFillMs = 0, sdfMs = 0, qpSolveMs = 0, astarMs = 0, totalMs = 0 },
      max  = { floodFillMs = 0, sdfMs = 0, qpSolveMs = 0, astarMs = 0, totalMs = 0 },
      l1 = { hits = 0, misses = 0, hitRate = 0, entries = 0 },
      l2 = { hits = 0, misses = 0, hitRate = 0, entries = 0 },
      l3 = { hits = 0, misses = 0, hitRate = 0, entries = 0 },
      calls = { domain = 0, scatter = 0, move = 0, overlap = 0 },
      lockedSeats = {},
      lockCount = 0,
    }
  end
  local lockedSeats = {}
  if st.load == curLoad and type(st.activeMoves) == "table" then
    for s, cnt in pairs(st.activeMoves) do
      if type(cnt) == "number" and cnt > 0 then
        lockedSeats[#lockedSeats + 1] = s
      end
    end
    table.sort(lockedSeats)
  end
  local stats = st.stats
  local sorted = {}
  for i = 1, stats.sampleCount do sorted[i] = stats.samples[i] end
  table.sort(sorted)
  local p50 = 0
  if #sorted > 0 then
    local mid = math.floor((#sorted + 1) / 2)
    p50 = (#sorted % 2 == 1) and sorted[mid] or ((sorted[mid] + sorted[mid + 1]) * 0.5)
  end
  local function rate(h, m)
    local total = h + m
    return total > 0 and (h / total) or 0
  end
  return {
    load = st.load,
    p50Ms = p50,
    maxMs = stats.max.totalMs,
    lastMs = stats.last.totalMs,
    last = copyTable(stats.last),
    max = copyTable(stats.max),
    l1 = { hits = stats.l1Hits, misses = stats.l1Misses, hitRate = rate(stats.l1Hits, stats.l1Misses), entries = st.l1Count },
    l2 = { hits = stats.l2Hits, misses = stats.l2Misses, hitRate = rate(stats.l2Hits, stats.l2Misses), entries = #st.l2Order },
    l3 = { hits = stats.l3Hits, misses = stats.l3Misses, hitRate = rate(stats.l3Hits, stats.l3Misses), entries = #st.l3Order },
    calls = copyTable(stats.calls),
    lockedSeats = lockedSeats,
    lockCount = #lockedSeats,
  }
end

function Game:SeatNavLine()
  local s = (self.SeatNavStats or Game.SeatNavStats)(self)
  local function fmtCache(c)
    local total = c.hits + c.misses
    return ("%d/%d(%.0f%%)"):format(c.hits, total, c.hitRate * 100)
  end
  local lockParts = {}
  for _, seat in ipairs(s.lockedSeats or {}) do lockParts[#lockParts + 1] = tostring(seat) end
  local lockStr = #lockParts > 0 and table.concat(lockParts, ",") or "none"
  return ("seatNav p50=%.2fms max=%.2fms last=%.2fms flood=%.2fms sdf=%.2fms qp=%.2fms astar=%.2fms l1=%s l2=%s l3=%s locks=%s(%d)"):format(
    s.p50Ms, s.maxMs, s.lastMs,
    s.last.floodFillMs, s.last.sdfMs, s.last.qpSolveMs, s.last.astarMs,
    fmtCache(s.l1), fmtCache(s.l2), fmtCache(s.l3),
    lockStr, s.lockCount or 0
  )
end

function Game:SeatNavFallbackLine()
  return Fallback.line(self.fallbacks, "seatNavFallbacks")
end

return Part
