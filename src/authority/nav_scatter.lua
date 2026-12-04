-- D123: Pure Lua local connected-domain Flood-Fill, obstacle clearance SDF,
-- constrained quadratic-energy scatter solver (Bubble Mesh / Active-Set QP +
-- constrained CVT polish), 8-neighbor corner-safe A* pathfinding with
-- supercover LOS string-pulling, and dynamic actor avoidance steering.
--
-- Performance budget: <= 1-2ms cold solve in pure Lua (default cellSize = 64,
-- maxRadius = 320 -> ~80 walkable cells in open space, bounded <= 144 cells).
-- Built-in per-stage timing profile (floodFillMs, sdfMs, qpSolveMs, astarMs).
--
-- Zero engine globals: 100% offline-testable; takes an abstract
-- `isBlocked(x, y)` predicate supplied by the narrow adapter (hack/seat_nav.lua)
-- or by offline unit tests.

local okCfg, Config = pcall(import, "config.lua")
Config = (okCfg and type(Config) == "table") and Config or nil

local function finite(v)
  return type(v) == "number" and v == v and v > -math.huge and v < math.huge
end

local function schemaDefault(key, fallback)
  local spec = Config and type(Config.SCHEMA) == "table" and Config.SCHEMA[key]
  if type(spec) == "table" and finite(spec.default) then return spec.default end
  return fallback
end

local function resolveParam(opts, schemaKey, overrideVal, fallback)
  local cfgTable = (type(opts) == "table" and type(opts.config) == "table" and opts.config) or Config
  if Config and type(Config.resolve) == "function" then
    local val = Config.resolve(cfgTable, schemaKey, overrideVal)
    if finite(val) then return val end
  end
  if finite(overrideVal) then return overrideVal end
  if type(cfgTable) == "table" and finite(cfgTable[schemaKey]) then return cfgTable[schemaKey] end
  return schemaDefault(schemaKey, fallback)
end

local NavScatter = {
  DEFAULT_CELL_SIZE = schemaDefault("scatterCellSize", 64),
  DEFAULT_MAX_RADIUS = schemaDefault("scatterMaxRadius", 320),
  DEFAULT_MAX_CELLS = schemaDefault("scatterMaxCells", 144),
  DEFAULT_MIN_SEP = schemaDefault("scatterMinSep", 104),
  DEFAULT_WALL_CLEARANCE = schemaDefault("scatterWallClearance", 88),
  DEFAULT_AVOID_RADIUS = schemaDefault("scatterAvoidRadius", 84),
  DEFAULT_CONE_DEG = schemaDefault("scatterConeDeg", 160),
  DEFAULT_HEADING_JITTER_DEG = schemaDefault("scatterHeadingJitterDeg", 20),
  DEFAULT_ANCHOR_WEIGHT = schemaDefault("scatterAnchorWeight", 1.0),
  DEFAULT_MOVE_WEIGHT = schemaDefault("scatterMoveWeight", 0.15),
  DEFAULT_SEP_WEIGHT = schemaDefault("scatterSepWeight", 25.0),
  DEFAULT_WALL_WEIGHT = schemaDefault("scatterWallWeight", 6.0),
  DEFAULT_CONE_WEIGHT = schemaDefault("scatterConeWeight", 36.0),
  DEFAULT_APPROACH_DIST = schemaDefault("scatterApproachDist", 75),
  DEFAULT_MIN_CONTRACT = schemaDefault("scatterMinContract", 0.65),
}

local SQRT2 = math.sqrt(2)
local GRID_BIAS = 32768
local GRID_STRIDE = 65536
local EPS = 1e-9

-- 8-neighbor offsets in deterministic order (cardinals first, then diagonals).
local DIRS = {
  {  1,  0, 1.0,   false },
  { -1,  0, 1.0,   false },
  {  0,  1, 1.0,   false },
  {  0, -1, 1.0,   false },
  {  1,  1, SQRT2, true  },
  { -1,  1, SQRT2, true  },
  { -1, -1, SQRT2, true  },
  {  1, -1, SQRT2, true  },
}

local function packKey(gx, gy)
  return (gx + GRID_BIAS) * GRID_STRIDE + (gy + GRID_BIAS)
end

local function nowMs(clockFn)
  return (clockFn or os.clock)() * 1000
end

local function atan2(y, x)
  if x > 0 then return math.atan(y / x) end
  if x < 0 then
    if y >= 0 then return math.atan(y / x) + math.pi end
    return math.atan(y / x) - math.pi
  end
  if y > 0 then return math.pi * 0.5 end
  if y < 0 then return -math.pi * 0.5 end
  return 0
end

local function distPointToSegment(px, py, ax, ay, bx, by)
  local dx, dy = bx - ax, by - ay
  local lenSq = dx * dx + dy * dy
  if lenSq <= EPS then
    local ex, ey = px - ax, py - ay
    return math.sqrt(ex * ex + ey * ey)
  end
  local t = ((px - ax) * dx + (py - ay) * dy) / lenSq
  if t < 0 then t = 0 elseif t > 1 then t = 1 end
  local cx, cy = ax + t * dx, ay + t * dy
  local ex, ey = px - cx, py - cy
  return math.sqrt(ex * ex + ey * ey)
end

-- Deterministic binary min-heap keyed by (pri, seq).
local function heapNew()
  return { n = 0, seq = 0, items = {} }
end

local function heapLess(a, b)
  if a.pri ~= b.pri then return a.pri < b.pri end
  return a.seq < b.seq
end

local function heapPush(h, item, pri)
  h.seq = h.seq + 1
  item.pri = pri
  item.seq = h.seq
  local n = h.n + 1
  h.n = n
  local items = h.items
  items[n] = item
  local i = n
  while i > 1 do
    local p = math.floor(i / 2)
    if not heapLess(items[i], items[p]) then break end
    items[i], items[p] = items[p], items[i]
    i = p
  end
end

local function heapPop(h)
  local n = h.n
  if n == 0 then return nil end
  local items = h.items
  local top = items[1]
  items[1] = items[n]
  items[n] = nil
  n = n - 1
  h.n = n
  local i = 1
  while true do
    local l = i * 2
    if l > n then break end
    local r = l + 1
    local best = (r <= n and heapLess(items[r], items[l])) and r or l
    if not heapLess(items[best], items[i]) then break end
    items[i], items[best] = items[best], items[i]
    i = best
  end
  return top
end

function NavScatter.worldToGrid(domain, x, y)
  local cs = domain.cellSize
  return math.floor((x - domain.anchorX) / cs + 0.5), math.floor((y - domain.anchorY) / cs + 0.5)
end

function NavScatter.gridToWorld(domain, gx, gy)
  local cs = domain.cellSize
  return domain.anchorX + gx * cs, domain.anchorY + gy * cs
end

function NavScatter.cellAt(domain, gx, gy)
  return domain.cellMap[packKey(gx, gy)]
end

function NavScatter.isWalkable(domain, x, y)
  if not domain or domain.empty or not finite(x) or not finite(y) then return false end
  local gx, gy = NavScatter.worldToGrid(domain, x, y)
  if not domain.cellMap[packKey(gx, gy)] then return false end
  if domain.hasObstacles and domain.isBlocked then
    return domain.isBlocked(x, y) ~= true
  end
  return true
end

-- Fast scalar clearance lookup (zero closures, bilinear on domain lattice).
local function clearanceScalar(domain, x, y)
  if not domain or domain.empty then return 0 end
  if not domain.hasObstacles then return domain.maxRadius end
  local cs = domain.cellSize
  local fx = (x - domain.anchorX) / cs
  local fy = (y - domain.anchorY) / cs
  local gx0 = math.floor(fx)
  local gy0 = math.floor(fy)
  local tx = fx - gx0
  local ty = fy - gy0
  local cellMap = domain.cellMap
  local probeCache = domain.probeCache
  local centerCell = cellMap[packKey(math.floor(fx + 0.5), math.floor(fy + 0.5))]
  local fallback = centerCell and centerCell.clearancePx or 0

  local k00 = packKey(gx0, gy0)
  local c = cellMap[k00]
  local c00 = c and c.clearancePx or (probeCache[k00] == true and 0 or fallback)
  local k10 = packKey(gx0 + 1, gy0)
  c = cellMap[k10]
  local c10 = c and c.clearancePx or (probeCache[k10] == true and 0 or fallback)
  local k01 = packKey(gx0, gy0 + 1)
  c = cellMap[k01]
  local c01 = c and c.clearancePx or (probeCache[k01] == true and 0 or fallback)
  local k11 = packKey(gx0 + 1, gy0 + 1)
  c = cellMap[k11]
  local c11 = c and c.clearancePx or (probeCache[k11] == true and 0 or fallback)

  local c0 = c00 + (c10 - c00) * tx
  local c1 = c01 + (c11 - c01) * tx
  return c0 + (c1 - c0) * ty
end

-- Bilinearly interpolated obstacle clearance (px) inside the local domain,
-- plus finite-difference gradient pointing away from obstacles (zero closures).
local function clearanceAndGrad(domain, x, y)
  if not domain or domain.empty then return 0, 0, 0 end
  if not domain.hasObstacles then return domain.maxRadius, 0, 0 end
  local cs = domain.cellSize
  local fx = (x - domain.anchorX) / cs
  local fy = (y - domain.anchorY) / cs
  local gx0 = math.floor(fx)
  local gy0 = math.floor(fy)
  local tx = fx - gx0
  local ty = fy - gy0
  local cellMap = domain.cellMap
  local probeCache = domain.probeCache
  local centerCell = cellMap[packKey(math.floor(fx + 0.5), math.floor(fy + 0.5))]
  local fallback = centerCell and centerCell.clearancePx or 0

  local k00 = packKey(gx0, gy0)
  local c = cellMap[k00]
  local c00 = c and c.clearancePx or (probeCache[k00] == true and 0 or fallback)
  local k10 = packKey(gx0 + 1, gy0)
  c = cellMap[k10]
  local c10 = c and c.clearancePx or (probeCache[k10] == true and 0 or fallback)
  local k01 = packKey(gx0, gy0 + 1)
  c = cellMap[k01]
  local c01 = c and c.clearancePx or (probeCache[k01] == true and 0 or fallback)
  local k11 = packKey(gx0 + 1, gy0 + 1)
  c = cellMap[k11]
  local c11 = c and c.clearancePx or (probeCache[k11] == true and 0 or fallback)

  local c0 = c00 + (c10 - c00) * tx
  local c1 = c01 + (c11 - c01) * tx
  local clearance = c0 + (c1 - c0) * ty

  local dcdx = ((c10 - c00) * (1 - ty) + (c11 - c01) * ty) / cs
  local dcdy = ((c01 - c00) * (1 - tx) + (c11 - c10) * tx) / cs
  if math.abs(dcdx) < 1e-6 and math.abs(dcdy) < 1e-6 and centerCell then
    local cx, cy = centerCell.gx, centerCell.gy
    local kr = packKey(cx + 1, cy)
    c = cellMap[kr]
    local cr = c and c.clearancePx or (probeCache[kr] == true and 0 or fallback)
    local kl = packKey(cx - 1, cy)
    c = cellMap[kl]
    local cl = c and c.clearancePx or (probeCache[kl] == true and 0 or fallback)
    local ku = packKey(cx, cy + 1)
    c = cellMap[ku]
    local cu = c and c.clearancePx or (probeCache[ku] == true and 0 or fallback)
    local kd = packKey(cx, cy - 1)
    c = cellMap[kd]
    local cd = c and c.clearancePx or (probeCache[kd] == true and 0 or fallback)
    dcdx = (cr - cl) / (2 * cs)
    dcdy = (cu - cd) / (2 * cs)
  end
  return clearance, dcdx, dcdy
end

function NavScatter.clearanceAt(domain, x, y)
  return clearanceScalar(domain, x, y)
end

-- ---------------------------------------------------------------------------
-- 1. Bounded Flood-Fill Connected Domain + Multi-Source Chamfer Clearance SDF
-- ---------------------------------------------------------------------------

function NavScatter.buildLocalDomain(anchorX, anchorY, isBlocked, opts)
  opts = type(opts) == "table" and opts or {}
  local clockFn = type(opts.clock) == "function" and opts.clock or os.clock
  local tFloodStart = nowMs(clockFn)

  anchorX = finite(anchorX) and anchorX or 0
  anchorY = finite(anchorY) and anchorY or 0
  local cellSize = resolveParam(opts, "scatterCellSize", finite(opts.cellSize) and opts.cellSize > 0 and opts.cellSize or nil, NavScatter.DEFAULT_CELL_SIZE)
  local maxRadius = resolveParam(opts, "scatterMaxRadius", finite(opts.maxRadius) and opts.maxRadius > 0 and opts.maxRadius or nil, NavScatter.DEFAULT_MAX_RADIUS)
  local maxCells = resolveParam(opts, "scatterMaxCells", finite(opts.maxCells) and opts.maxCells >= 1 and math.floor(opts.maxCells) or nil, NavScatter.DEFAULT_MAX_CELLS)
  local seedSearchRings = (finite(opts.seedSearchRings) and opts.seedSearchRings >= 0) and math.floor(opts.seedSearchRings) or 2
  local blockedFn = type(isBlocked) == "function" and isBlocked or function() return false end

  local probeCache = {}
  local probeCount = 0

  local function probe(gx, gy)
    local k = packKey(gx, gy)
    local cached = probeCache[k]
    if cached ~= nil then return cached end
    probeCount = probeCount + 1
    local wx = anchorX + gx * cellSize
    local wy = anchorY + gy * cellSize
    local res = blockedFn(wx, wy) == true
    probeCache[k] = res
    return res
  end

  local domain = {
    anchorX = anchorX,
    anchorY = anchorY,
    cellSize = cellSize,
    maxRadius = maxRadius,
    maxCells = maxCells,
    cells = {},
    cellMap = {},
    probeCache = probeCache,
    isBlocked = blockedFn,
    probes = 0,
    empty = true,
    hasObstacles = false,
    profile = { floodFillMs = 0, sdfMs = 0, totalMs = 0 },
  }

  -- Step A: locate a walkable BFS seed at (0,0) or within seedSearchRings.
  local seedGx, seedGy
  if not probe(0, 0) then
    seedGx, seedGy = 0, 0
  elseif seedSearchRings > 0 then
    local candidates = {}
    for gx = -seedSearchRings, seedSearchRings do
      for gy = -seedSearchRings, seedSearchRings do
        if gx ~= 0 or gy ~= 0 then
          local r2 = gx * gx + gy * gy
          local worldDist = math.sqrt(r2) * cellSize
          if worldDist <= maxRadius + 1e-6 then
            candidates[#candidates + 1] = {
              gx = gx,
              gy = gy,
              r2 = r2,
              ang = atan2(gy, gx),
            }
          end
        end
      end
    end
    table.sort(candidates, function(a, b)
      if a.r2 ~= b.r2 then return a.r2 < b.r2 end
      if math.abs(a.ang - b.ang) > 1e-9 then return a.ang < b.ang end
      if a.gx ~= b.gx then return a.gx < b.gx end
      return a.gy < b.gy
    end)
    for _, cand in ipairs(candidates) do
      if not probe(cand.gx, cand.gy) then
        seedGx, seedGy = cand.gx, cand.gy
        break
      end
    end
  end

  if seedGx == nil then
    local floodMs = math.max(0, nowMs(clockFn) - tFloodStart)
    domain.probes = probeCount
    domain.profile = { floodFillMs = floodMs, sdfMs = 0, totalMs = floodMs }
    return domain
  end

  -- Step B: bounded 8-neighbor Dijkstra Flood-Fill (no diagonal corner cutting).
  local maxRadiusSq = maxRadius * maxRadius + 1e-6
  local cells = domain.cells
  local cellMap = domain.cellMap
  local bestDist = {}
  local pq = heapNew()

  local seedKey = packKey(seedGx, seedGy)
  local seedWorldDist = math.sqrt(seedGx * seedGx + seedGy * seedGy) * cellSize
  bestDist[seedKey] = seedWorldDist
  heapPush(pq, { gx = seedGx, gy = seedGy, key = seedKey, dist = seedWorldDist }, seedWorldDist)

  while pq.n > 0 and #cells < maxCells do
    local cur = heapPop(pq)
    if cur.dist <= (bestDist[cur.key] or math.huge) + 1e-9 and not cellMap[cur.key] then
      local wx = anchorX + cur.gx * cellSize
      local wy = anchorY + cur.gy * cellSize
      local cell = {
        idx = #cells + 1,
        gx = cur.gx,
        gy = cur.gy,
        x = wx,
        y = wy,
        key = cur.key,
        dist = cur.dist,
        clearance = maxRadius / cellSize,
        clearancePx = maxRadius,
      }
      cells[cell.idx] = cell
      cellMap[cur.key] = cell

      for i = 1, 8 do
        local d = DIRS[i]
        local dx, dy, stepMult, isDiag = d[1], d[2], d[3], d[4]
        local nx, ny = cur.gx + dx, cur.gy + dy
        local nKey = packKey(nx, ny)
        if not cellMap[nKey] then
          local nwx = anchorX + nx * cellSize
          local nwy = anchorY + ny * cellSize
          local rSq = (nwx - anchorX) * (nwx - anchorX) + (nwy - anchorY) * (nwy - anchorY)
          if rSq <= maxRadiusSq then
            if not probe(nx, ny) then
              local cornerOk = true
              if isDiag then
                if probe(cur.gx + dx, cur.gy) or probe(cur.gx, cur.gy + dy) then
                  cornerOk = false
                end
              end
              if cornerOk then
                local nd = cur.dist + stepMult * cellSize
                if nd < (bestDist[nKey] or math.huge) - 1e-9 then
                  bestDist[nKey] = nd
                  heapPush(pq, { gx = nx, gy = ny, key = nKey, dist = nd }, nd)
                end
              end
            end
          end
        end
      end
    end
  end

  domain.empty = (#cells == 0)
  domain.seed = cells[1]
  domain.seedX = cells[1] and cells[1].x or anchorX
  domain.seedY = cells[1] and cells[1].y or anchorY

  local tSdfStart = nowMs(clockFn)
  local floodFillMs = math.max(0, tSdfStart - tFloodStart)

  -- Step C: Multi-source Chamfer/Dijkstra obstacle clearance SDF.
  -- Boundary layer: walkable cells with at least one blocked 8-neighbor.
  local sdfHeap = heapNew()
  local sdfDist = {}
  local hasObs = false
  for cIdx = 1, #cells do
    local cell = cells[cIdx]
    local minWall = math.huge
    for i = 1, 8 do
      local d = DIRS[i]
      if probe(cell.gx + d[1], cell.gy + d[2]) then
        local wDist = d[3] * cellSize
        if wDist < minWall then minWall = wDist end
      end
    end
    if minWall < math.huge then
      hasObs = true
      sdfDist[cell.key] = minWall
      cell.clearancePx = minWall
      cell.clearance = minWall / cellSize
      heapPush(sdfHeap, { cell = cell, dist = minWall }, minWall)
    end
  end

  domain.hasObstacles = hasObs
  if hasObs then
    while sdfHeap.n > 0 do
      local cur = heapPop(sdfHeap)
      local cell = cur.cell
      if cur.dist <= (sdfDist[cell.key] or math.huge) + 1e-9 then
        for i = 1, 8 do
          local d = DIRS[i]
          local dx, dy, stepMult, isDiag = d[1], d[2], d[3], d[4]
          local nCell = cellMap[packKey(cell.gx + dx, cell.gy + dy)]
          if nCell then
            local cornerOk = true
            if isDiag then
              if probe(cell.gx + dx, cell.gy) or probe(cell.gx, cell.gy + dy) then
                cornerOk = false
              end
            end
            if cornerOk then
              local nd = cur.dist + stepMult * cellSize
              if nd < (sdfDist[nCell.key] or math.huge) - 1e-9 then
                sdfDist[nCell.key] = nd
                nCell.clearancePx = nd
                nCell.clearance = nd / cellSize
                heapPush(sdfHeap, { cell = nCell, dist = nd }, nd)
              end
            end
          end
        end
      end
    end
  end

  local sdfMs = math.max(0, nowMs(clockFn) - tSdfStart)
  domain.probes = probeCount
  domain.profile = {
    floodFillMs = floodFillMs,
    sdfMs = sdfMs,
    totalMs = floodFillMs + sdfMs,
  }
  return domain
end

-- ---------------------------------------------------------------------------
-- Supercover DDA Line-of-Sight helper (zero corner-cutting, zero thin-wall leak)
-- ---------------------------------------------------------------------------

local function supercoverLOS(domain, x1, y1, x2, y2, isCellWalkable, dynamicActors, checkContinuous)
  local cs = domain.cellSize
  local ax, ay = domain.anchorX, domain.anchorY
  local fx1 = (x1 - ax) / cs + 0.5
  local fy1 = (y1 - ay) / cs + 0.5
  local fx2 = (x2 - ax) / cs + 0.5
  local fy2 = (y2 - ay) / cs + 0.5

  local gx = math.floor(fx1)
  local gy = math.floor(fy1)
  local endGx = math.floor(fx2)
  local endGy = math.floor(fy2)

  if not isCellWalkable(gx, gy) or not isCellWalkable(endGx, endGy) then
    return false
  end

  if gx ~= endGx or gy ~= endGy then
    local dx = fx2 - fx1
    local dy = fy2 - fy1
    local stepX = dx > 0 and 1 or (dx < 0 and -1 or 0)
    local stepY = dy > 0 and 1 or (dy < 0 and -1 or 0)

    local tDeltaX = stepX ~= 0 and math.abs(1 / dx) or math.huge
    local tDeltaY = stepY ~= 0 and math.abs(1 / dy) or math.huge

    local tMaxX
    if stepX > 0 then
      tMaxX = (gx + 1 - fx1) * tDeltaX
    elseif stepX < 0 then
      tMaxX = (fx1 - gx) * tDeltaX
    else
      tMaxX = math.huge
    end

    local tMaxY
    if stepY > 0 then
      tMaxY = (gy + 1 - fy1) * tDeltaY
    elseif stepY < 0 then
      tMaxY = (fy1 - gy) * tDeltaY
    else
      tMaxY = math.huge
    end

    local maxSteps = math.abs(endGx - gx) + math.abs(endGy - gy) + 4
    local steps = 0
    while gx ~= endGx or gy ~= endGy do
      steps = steps + 1
      if steps > maxSteps then return false end
      if math.abs(tMaxX - tMaxY) <= 1e-9 then
        -- Exact grid corner crossing: both orthogonal neighbors must be walkable.
        if not isCellWalkable(gx + stepX, gy) or not isCellWalkable(gx, gy + stepY) then
          return false
        end
        gx = gx + stepX
        gy = gy + stepY
        tMaxX = tMaxX + tDeltaX
        tMaxY = tMaxY + tDeltaY
      elseif tMaxX < tMaxY then
        gx = gx + stepX
        tMaxX = tMaxX + tDeltaX
      else
        gy = gy + stepY
        tMaxY = tMaxY + tDeltaY
      end
      if not isCellWalkable(gx, gy) then
        return false
      end
    end
  end

  -- Continuous obstacle sampling for sub-cell obstacles (if any).
  if checkContinuous and domain.hasObstacles and domain.isBlocked then
    local segLen = math.sqrt((x2 - x1) * (x2 - x1) + (y2 - y1) * (y2 - y1))
    local samples = math.max(1, math.ceil(segLen / (cs * 0.5)))
    for s = 1, samples do
      local u = s / samples
      local px = x1 + (x2 - x1) * u
      local py = y1 + (y2 - y1) * u
      if domain.isBlocked(px, py) == true then
        return false
      end
    end
  end

  -- Dynamic actor clearance check so string-pulling never pulls a detour back
  -- through another hero.
  if type(dynamicActors) == "table" and #dynamicActors > 0 then
    for _, actor in ipairs(dynamicActors) do
      local rx, ry = actor.x, actor.y
      if finite(rx) and finite(ry) then
        local rad = (finite(actor.radius) and actor.radius > 0) and actor.radius or (cs * 1.35)
        local w = actor.weight == nil and 4.0 or actor.weight
        if actor.hard == true or w > 0 then
          local dStart = math.sqrt((rx - x1) * (rx - x1) + (ry - y1) * (ry - y1))
          local dEnd = math.sqrt((rx - x2) * (rx - x2) + (ry - y2) * (ry - y2))
          if dStart >= rad * 0.85 and dEnd >= rad * 0.85 then
            if distPointToSegment(rx, ry, x1, y1, x2, y2) < rad * 0.9 then
              return false
            end
          end
        end
      end
    end
  end

  return true
end

-- ---------------------------------------------------------------------------
-- 2. Constrained Quadratic-Energy Scatter Solver (Bubble Mesh / Active-Set QP)
-- ---------------------------------------------------------------------------

function NavScatter.solveScatter(domain, actors, opts)
  opts = type(opts) == "table" and opts or {}
  local clockFn = type(opts.clock) == "function" and opts.clock or os.clock
  local tStart = nowMs(clockFn)
  actors = type(actors) == "table" and actors or {}
  local n = #actors

  if n == 0 then
    local elapsed = math.max(0, nowMs(clockFn) - tStart)
    return {}, {
      minPairDist = math.huge,
      iterations = 0,
      domainCells = domain and #domain.cells or 0,
      degraded = (not domain) or domain.empty == true,
      energy = 0,
      probes = domain and domain.probes or 0,
      qpSolveMs = elapsed,
      profile = { qpSolveMs = elapsed },
    }
  end

  -- Allow solving around an exact continuous anchor (opts.anchorX/Y) even when
  -- `domain` was snapped to a shared world lattice for L1/L2 cache reuse.
  local anchorX = finite(opts.anchorX) and opts.anchorX or (domain and domain.anchorX or 0)
  local anchorY = finite(opts.anchorY) and opts.anchorY or (domain and domain.anchorY or 0)

  if not domain or domain.empty or #domain.cells == 0 then
    local out = {}
    for i = 1, n do
      local a = actors[i]
      local px = finite(a.x) and a.x or anchorX
      local py = finite(a.y) and a.y or anchorY
      local dx, dy = px - anchorX, py - anchorY
      out[i] = {
        id = a.id,
        x = px,
        y = py,
        fixed = a.fixed == true,
        clearance = 0,
        distToAnchor = math.sqrt(dx * dx + dy * dy),
      }
    end
    local minD = math.huge
    for i = 1, n do
      for j = i + 1, n do
        local dx, dy = out[i].x - out[j].x, out[i].y - out[j].y
        local d = math.sqrt(dx * dx + dy * dy)
        if d < minD then minD = d end
      end
    end
    local elapsed = math.max(0, nowMs(clockFn) - tStart)
    return out, {
      minPairDist = minD,
      iterations = 0,
      domainCells = 0,
      degraded = true,
      energy = 0,
      probes = domain and domain.probes or 0,
      qpSolveMs = elapsed,
      profile = { qpSolveMs = elapsed },
    }
  end

  local cs = domain.cellSize
  local maxRadius = domain.maxRadius
  local cells = domain.cells
  local cellMap = domain.cellMap
  local hasObstacles = domain.hasObstacles == true
  local domAx, domAy = domain.anchorX, domain.anchorY
  local minSep = resolveParam(opts, "scatterMinSep", finite(opts.minSep) and opts.minSep >= 0 and opts.minSep or nil, NavScatter.DEFAULT_MIN_SEP)
  local minSepSq = minSep * minSep
  local wallClearance = resolveParam(opts, "scatterWallClearance", finite(opts.wallClearance) and opts.wallClearance >= 0 and opts.wallClearance or nil, NavScatter.DEFAULT_WALL_CLEARANCE)
  local wA = resolveParam(opts, "scatterAnchorWeight", finite(opts.anchorWeight) and opts.anchorWeight >= 0 and opts.anchorWeight or nil, NavScatter.DEFAULT_ANCHOR_WEIGHT)
  local wM = resolveParam(opts, "scatterMoveWeight", finite(opts.moveWeight) and opts.moveWeight >= 0 and opts.moveWeight or nil, NavScatter.DEFAULT_MOVE_WEIGHT)
  local wS = resolveParam(opts, "scatterSepWeight", finite(opts.sepWeight) and opts.sepWeight >= 0 and opts.sepWeight or nil, NavScatter.DEFAULT_SEP_WEIGHT)
  local wB = resolveParam(opts, "scatterWallWeight", finite(opts.wallWeight) and opts.wallWeight >= 0 and opts.wallWeight or nil, NavScatter.DEFAULT_WALL_WEIGHT)
  local wCone = resolveParam(opts, "scatterConeWeight", finite(opts.coneWeight) and opts.coneWeight >= 0 and opts.coneWeight or nil, NavScatter.DEFAULT_CONE_WEIGHT)
  local maxIters = (finite(opts.maxIters) and opts.maxIters >= 0) and math.floor(opts.maxIters) or 20
  local stepAlpha = (finite(opts.stepAlpha) and opts.stepAlpha > 0 and opts.stepAlpha <= 1) and opts.stepAlpha or 0.70
  local lloydIters = (finite(opts.lloydIters) and opts.lloydIters >= 0) and math.floor(opts.lloydIters) or 1
  local allowContinuous = opts.continuous ~= false

  -- D125: optional forward-cone convex hinge penalty (default 160 deg cone, half-angle +/-80 deg).
  -- E_cone(p_i) = wCone * max(0, cos(coneHalf) * ||p_i - x_0|| - (p_i - x_0) . d_hat)^2.
  local hasCone = false
  local dhx, dhy = 0, 0
  if type(opts.desiredHeading) == "table" and finite(opts.desiredHeading.x) and finite(opts.desiredHeading.y) then
    local hl = math.sqrt(opts.desiredHeading.x * opts.desiredHeading.x + opts.desiredHeading.y * opts.desiredHeading.y)
    if hl > 1e-6 then
      dhx, dhy = opts.desiredHeading.x / hl, opts.desiredHeading.y / hl
      hasCone = true
    end
  elseif finite(opts.desiredAngle) then
    local rad = math.rad(opts.desiredAngle)
    dhx, dhy = math.cos(rad), -math.sin(rad)
    hasCone = true
  end
  local rawConeDeg
  if finite(opts.coneHalfAngleDeg) and opts.coneHalfAngleDeg > 0 and opts.coneHalfAngleDeg <= 180 then
    rawConeDeg = opts.coneHalfAngleDeg * 2
  elseif finite(opts.coneAngleDeg) and opts.coneAngleDeg > 0 and opts.coneAngleDeg <= 360 then
    rawConeDeg = opts.coneAngleDeg
  end
  local coneHalfDeg = resolveParam(opts, "scatterConeDeg", rawConeDeg, NavScatter.DEFAULT_CONE_DEG) * 0.5
  local coneCos = math.cos(math.rad(coneHalfDeg))
  local coneBaseAngle = hasCone and (math.atan2 and math.atan2(dhy, dhx) or math.atan(dhy, dhx)) or 0
  local coneHalfRad = math.rad(coneHalfDeg)
  if wCone <= 0 then hasCone = false end

  local maxBoundSq = (maxRadius + cs * 0.5) * (maxRadius + cs * 0.5)
  local blockedFn = domain.isBlocked

  local function inDomainCell(gx, gy)
    return cellMap[packKey(gx, gy)] ~= nil
  end

  -- Inner QP feasibility uses the verified connected domain lattice (O(1),
  -- zero engine FFI calls during iterative optimization). Phase 4 performs the
  -- exact continuous `isBlocked` verification once per final actor endpoint.
  local function pointInDomain(x, y)
    if not finite(x) or not finite(y) then return false end
    local dx, dy = x - domAx, y - domAy
    if dx * dx + dy * dy > maxBoundSq then return false end
    local gx = math.floor(dx / cs + 0.5)
    local gy = math.floor(dy / cs + 0.5)
    return cellMap[packKey(gx, gy)] ~= nil
  end

  local function pointValidFinal(x, y)
    if not pointInDomain(x, y) then return false end
    if hasObstacles and blockedFn and blockedFn(x, y) == true then return false end
    return true
  end

  local function segmentValid(x1, y1, x2, y2)
    if not pointInDomain(x2, y2) then return false end
    local gx1 = math.floor((x1 - domAx) / cs + 0.5)
    local gy1 = math.floor((y1 - domAy) / cs + 0.5)
    local gx2 = math.floor((x2 - domAx) / cs + 0.5)
    local gy2 = math.floor((y2 - domAy) / cs + 0.5)
    if gx1 == gx2 and gy1 == gy2 then
      return true
    end
    return supercoverLOS(domain, x1, y1, x2, y2, inDomainCell, nil, false)
  end

  -- Prepare state for each actor (clamping distant current positions onto the
  -- domain rim so direction preference is preserved without overpowering wA/wS).
  local state = {}
  local freeIndices = {}
  for i = 1, n do
    local a = actors[i]
    local isFixed = a.fixed == true
    local hasCur = finite(a.x) and finite(a.y)
    local curX, curY = anchorX, anchorY
    if hasCur then
      if isFixed then
        curX, curY = a.x, a.y
      else
        local vx, vy = a.x - anchorX, a.y - anchorY
        local d = math.sqrt(vx * vx + vy * vy)
        if d > maxRadius then
          curX = anchorX + vx * (maxRadius / d)
          curY = anchorY + vy * (maxRadius / d)
        else
          curX, curY = a.x, a.y
        end
      end
    end
    state[i] = {
      id = a.id,
      fixed = isFixed,
      hasCur = hasCur and not isFixed,
      curX = curX,
      curY = curY,
      x = isFixed and curX or domain.seedX,
      y = isFixed and curY or domain.seedY,
      placed = isFixed,
      prefAngle = hasCone
        and (coneBaseAngle + (((i - (n + 1) * 0.5) / math.max(1, n)) * (coneHalfRad * 1.4)))
        or (((i - 1) * 2 * math.pi) / math.max(1, n)),
    }
    if not isFixed then
      freeIndices[#freeIndices + 1] = i
    end
  end

  local freeCount = #freeIndices
  local cellCount = #cells

  -- Phase 1: Deterministic energy-aware greedy seeding on connected domain cells.
  for fi = 1, freeCount do
    local idx = freeIndices[fi]
    local st = state[idx]
    local bestCell = cells[1]
    local bestScore = math.huge
    local prefCos, prefSin = math.cos(st.prefAngle), math.sin(st.prefAngle)

    for cIdx = 1, cellCount do
      local c = cells[cIdx]
      local cx, cy = c.x, c.y
      local adx, ady = cx - anchorX, cy - anchorY
      local anchorDistSq = adx * adx + ady * ady
      local score = wA * (anchorDistSq + 0.25 * c.dist * c.dist)

      if st.hasCur then
        local mdx, mdy = cx - st.curX, cy - st.curY
        score = score + wM * (mdx * mdx + mdy * mdy)
      end

      for j = 1, n do
        local other = state[j]
        if other.placed then
          local sx, sy = cx - other.x, cy - other.y
          local dSq = sx * sx + sy * sy
          if dSq < minSepSq then
            local gap = minSep - math.sqrt(dSq)
            score = score + wS * gap * gap
          end
        end
      end

      if hasObstacles and c.clearancePx < wallClearance then
        local wGap = wallClearance - c.clearancePx
        score = score + wB * wGap * wGap
      end

      local r = math.sqrt(anchorDistSq)
      if hasCone and r > 1e-6 then
        local hCone = coneCos * r - (adx * dhx + ady * dhy)
        if hCone > 0 then
          score = score + wCone * hCone * hCone
        end
      end

      -- Deterministic symmetry breaker favoring each actor's azimuthal slot.
      local align = r > 1e-6 and ((adx * prefCos + ady * prefSin) / r) or 0
      score = score - 1e-4 * align + 1e-7 * cIdx

      if score < bestScore then
        bestScore = score
        bestCell = c
      end
    end

    st.x = bestCell.x
    st.y = bestCell.y
    st.placed = true
  end

  -- Local energy of actor `i` at candidate position (px, py).
  local function actorEnergy(i, px, py)
    local st = state[i]
    local adx, ady = px - anchorX, py - anchorY
    local e = wA * (adx * adx + ady * ady)
    if st.hasCur then
      local mdx, mdy = px - st.curX, py - st.curY
      e = e + wM * (mdx * mdx + mdy * mdy)
    end
    for j = 1, n do
      if j ~= i then
        local other = state[j]
        local sx, sy = px - other.x, py - other.y
        local dSq = sx * sx + sy * sy
        if dSq < minSepSq then
          local gap = minSep - math.sqrt(dSq)
          e = e + wS * gap * gap
        end
      end
    end
    if hasObstacles then
      local clr = clearanceScalar(domain, px, py)
      if clr < wallClearance then
        local wGap = wallClearance - clr
        e = e + wB * wGap * wGap
      end
    end
    if hasCone then
      local r = math.sqrt(adx * adx + ady * ady)
      if r > 1e-6 then
        local hCone = coneCos * r - (adx * dhx + ady * dhy)
        if hCone > 0 then
          e = e + wCone * hCone * hCone
        end
      end
    end
    return e
  end

  -- Global quadratic objective E(p_1, ..., p_N).
  local function totalEnergy()
    local e = 0
    for i = 1, n do
      local st = state[i]
      if not st.fixed then
        local adx, ady = st.x - anchorX, st.y - anchorY
        e = e + wA * (adx * adx + ady * ady)
        if st.hasCur then
          local mdx, mdy = st.x - st.curX, st.y - st.curY
          e = e + wM * (mdx * mdx + mdy * mdy)
        end
        if hasObstacles then
          local clr = clearanceScalar(domain, st.x, st.y)
          if clr < wallClearance then
            local wGap = wallClearance - clr
            e = e + wB * wGap * wGap
          end
        end
        if hasCone then
          local r = math.sqrt(adx * adx + ady * ady)
          if r > 1e-6 then
            local hCone = coneCos * r - (adx * dhx + ady * dhy)
            if hCone > 0 then
              e = e + wCone * hCone * hCone
            end
          end
        end
      end
      for j = i + 1, n do
        local sx, sy = st.x - state[j].x, st.y - state[j].y
        local dSq = sx * sx + sy * sy
        if dSq < minSepSq then
          local gap = minSep - math.sqrt(dSq)
          e = e + wS * gap * gap
        end
      end
    end
    return e
  end

  -- Phase 2: Projected Gauss-Seidel / Active-Set QP continuous refinement.
  local iterations = 0
  if allowContinuous and freeCount > 0 and maxIters > 0 then
    local maxStep = cs * 0.65
    for iter = 1, maxIters do
      iterations = iter
      local maxMove = 0

      for fi = 1, freeCount do
        local i = freeIndices[fi]
        local st = state[i]
        local px, py = st.x, st.y
        local gx = 2 * wA * (px - anchorX)
        local gy = 2 * wA * (py - anchorY)
        local H = 2 * wA

        if st.hasCur then
          gx = gx + 2 * wM * (px - st.curX)
          gy = gy + 2 * wM * (py - st.curY)
          H = H + 2 * wM
        end

        -- Active pairwise separation constraints.
        for j = 1, n do
          if j ~= i then
            local other = state[j]
            local dx = px - other.x
            local dy = py - other.y
            local rSq = dx * dx + dy * dy
            if rSq < minSepSq then
              local r = math.sqrt(rSq)
              local ux, uy
              if r > 1e-6 then
                ux, uy = dx / r, dy / r
              else
                local ang = (i - 1) * 2.399963229728653 + j * 0.7853981633974483
                ux, uy = math.cos(ang), math.sin(ang)
              end
              local gap = minSep - r
              gx = gx - 2 * wS * gap * ux
              gy = gy - 2 * wS * gap * uy
              H = H + 2 * wS
            end
          end
        end

        -- Active wall-clearance barrier.
        if hasObstacles then
          local clr, dcdx, dcdy = clearanceAndGrad(domain, px, py)
          if clr < wallClearance then
            local gNorm = math.sqrt(dcdx * dcdx + dcdy * dcdy)
            if gNorm > 1e-6 then
              local wGap = wallClearance - clr
              gx = gx - 2 * wB * wGap * (dcdx / gNorm)
              gy = gy - 2 * wB * wGap * (dcdy / gNorm)
              H = H + 2 * wB
            end
          end
        end

        -- Active 160-deg forward-cone convex hinge penalty.
        if hasCone then
          local adx, ady = px - anchorX, py - anchorY
          local r = math.sqrt(adx * adx + ady * ady)
          if r > 1e-6 then
            local dot = adx * dhx + ady * dhy
            local hCone = coneCos * r - dot
            if hCone > 0 then
              local dhdx = coneCos * (adx / r) - dhx
              local dhdy = coneCos * (ady / r) - dhy
              local gradNormSq = dhdx * dhdx + dhdy * dhdy
              gx = gx + 2 * wCone * hCone * dhdx
              gy = gy + 2 * wCone * hCone * dhdy
              H = H + 2 * wCone * math.max(0.25, gradNormSq)
            end
          end
        end

        if H > EPS then
          local stepX = -stepAlpha * (gx / H)
          local stepY = -stepAlpha * (gy / H)
          local stepLen = math.sqrt(stepX * stepX + stepY * stepY)
          if stepLen > maxStep then
            local scale = maxStep / stepLen
            stepX, stepY = stepX * scale, stepY * scale
          end

          if stepLen > 1e-4 then
            local baseE = actorEnergy(i, px, py)
            local bestX, bestY, bestE = px, py, baseE
            local accepted = false

            -- Try full Newton/PGS step first.
            local cx, cy = px + stepX, py + stepY
            if segmentValid(px, py, cx, cy) then
              local ce = actorEnergy(i, cx, cy)
              if ce < bestE - 1e-6 then
                bestX, bestY, bestE = cx, cy, ce
                accepted = true
              end
            end

            -- If blocked or overshot, try tangential wall slides & half-step
            -- (zero inner closure allocations).
            if not accepted then
              if math.abs(stepX) > 1e-4 then
                local sx = px + stepX
                if segmentValid(px, py, sx, py) then
                  local ce = actorEnergy(i, sx, py)
                  if ce < bestE - 1e-6 then bestX, bestY, bestE = sx, py, ce; accepted = true end
                end
              end
              if math.abs(stepY) > 1e-4 then
                local sy = py + stepY
                if segmentValid(px, py, px, sy) then
                  local ce = actorEnergy(i, px, sy)
                  if ce < bestE - 1e-6 then bestX, bestY, bestE = px, sy, ce; accepted = true end
                end
              end
              if not accepted then
                local hx, hy = px + stepX * 0.5, py + stepY * 0.5
                if segmentValid(px, py, hx, hy) then
                  local ce = actorEnergy(i, hx, hy)
                  if ce < bestE - 1e-6 then bestX, bestY, bestE = hx, hy, ce end
                end
              end
            end

            local moved = math.sqrt((bestX - px) * (bestX - px) + (bestY - py) * (bestY - py))
            if moved > maxMove then maxMove = moved end
            st.x, st.y = bestX, bestY
          end
        end
      end

      if maxMove < 1.0 then break end
    end
  end

  -- Phase 3: Monotone-energy constrained CVT / Lloyd polish.
  if allowContinuous and freeCount >= 2 and cellCount >= freeCount and lloydIters > 0 then
    local sigma = math.max(minSep, maxRadius * 0.6)
    local invTwoSigmaSq = 1 / (2 * sigma * sigma)
    for _ = 1, lloydIters do
      local sumX, sumY, sumW = {}, {}, {}
      for fi = 1, freeCount do
        local i = freeIndices[fi]
        sumX[i], sumY[i], sumW[i] = 0, 0, 0
      end
      for cIdx = 1, cellCount do
        local c = cells[cIdx]
        local cx, cy = c.x, c.y
        local nearest, nearestD2 = nil, math.huge
        for i = 1, n do
          local dx, dy = cx - state[i].x, cy - state[i].y
          local d2 = dx * dx + dy * dy
          if d2 < nearestD2 then
            nearestD2 = d2
            nearest = i
          end
        end
        if nearest and not state[nearest].fixed then
          local adx, ady = cx - anchorX, cy - anchorY
          local w = math.exp(-(adx * adx + ady * ady) * invTwoSigmaSq)
          if hasObstacles and wallClearance > 0 and c.clearancePx < wallClearance then
            w = w * (0.25 + 0.75 * (c.clearancePx / wallClearance))
          end
          if hasCone then
            local cr = math.sqrt(adx * adx + ady * ady)
            if cr > 1e-6 and (coneCos * cr - (adx * dhx + ady * dhy)) > 0 then
              w = w * 0.15
            end
          end
          sumX[nearest] = sumX[nearest] + cx * w
          sumY[nearest] = sumY[nearest] + cy * w
          sumW[nearest] = sumW[nearest] + w
        end
      end

      local improvedAny = false
      for fi = 1, freeCount do
        local i = freeIndices[fi]
        if sumW[i] > EPS then
          local st = state[i]
          local candX = st.x * 0.7 + (sumX[i] / sumW[i]) * 0.3
          local candY = st.y * 0.7 + (sumY[i] / sumW[i]) * 0.3
          if segmentValid(st.x, st.y, candX, candY) then
            local beforeE = actorEnergy(i, st.x, st.y)
            local afterE = actorEnergy(i, candX, candY)
            if afterE < beforeE - 1e-4 then
              st.x, st.y = candX, candY
              improvedAny = true
            end
          end
        end
      end
      if not improvedAny then break end
    end
  end

  -- Phase 4: Strict feasibility verification & diagnostic metrics.
  for fi = 1, freeCount do
    local i = freeIndices[fi]
    local st = state[i]
    if not pointValidFinal(st.x, st.y) then
      local bestCell = cells[1]
      local bestE = math.huge
      for cIdx = 1, cellCount do
        local c = cells[cIdx]
        local e = actorEnergy(i, c.x, c.y)
        if e < bestE then
          bestE = e
          bestCell = c
        end
      end
      st.x, st.y = bestCell.x, bestCell.y
    end
  end

  local results = {}
  local minPairDist = math.huge
  for i = 1, n do
    local st = state[i]
    local clr = hasObstacles and clearanceAndGrad(domain, st.x, st.y) or maxRadius
    local adx, ady = st.x - anchorX, st.y - anchorY
    results[i] = {
      id = st.id,
      x = st.x,
      y = st.y,
      fixed = st.fixed,
      clearance = clr,
      distToAnchor = math.sqrt(adx * adx + ady * ady),
    }
    for j = i + 1, n do
      local dx, dy = st.x - state[j].x, st.y - state[j].y
      local d = math.sqrt(dx * dx + dy * dy)
      if d < minPairDist then minPairDist = d end
    end
  end

  local degraded = (cellCount < freeCount) or (n >= 2 and minPairDist < minSep * 0.85)
  local qpSolveMs = math.max(0, nowMs(clockFn) - tStart)
  return results, {
    minPairDist = minPairDist,
    iterations = iterations,
    domainCells = cellCount,
    degraded = degraded,
    energy = totalEnergy(),
    probes = domain.probes,
    qpSolveMs = qpSolveMs,
    profile = { qpSolveMs = qpSolveMs },
  }
end

-- ---------------------------------------------------------------------------
-- 3. 8-Neighbor Corner-Safe A* + Dynamic Actor Cost + Supercover String-Pulling
-- ---------------------------------------------------------------------------

function NavScatter.findPath(domain, startX, startY, goalX, goalY, opts)
  opts = type(opts) == "table" and opts or {}
  local clockFn = type(opts.clock) == "function" and opts.clock or os.clock
  local tStart = nowMs(clockFn)

  if not domain or not finite(startX) or not finite(startY) or not finite(goalX) or not finite(goalY) then
    return {
      reachable = false, reason = "invalid_input", waypoints = {}, gridPath = {},
      cost = math.huge, expansions = 0, astarMs = math.max(0, nowMs(clockFn) - tStart),
    }
  end
  if domain.empty and opts.expand ~= true then
    return {
      reachable = false, reason = "empty_domain", waypoints = {}, gridPath = {},
      cost = math.huge, expansions = 0, astarMs = math.max(0, nowMs(clockFn) - tStart),
    }
  end

  local cs = domain.cellSize
  local ax, ay = domain.anchorX, domain.anchorY
  local expand = opts.expand == true
  local maxExpansions = (finite(opts.maxExpansions) and opts.maxExpansions >= 1) and math.floor(opts.maxExpansions) or 1200
  local dynamicActors = type(opts.dynamicActors) == "table" and opts.dynamicActors or {}
  local wallPenaltyWeight = (finite(opts.wallPenaltyWeight) and opts.wallPenaltyWeight >= 0) and opts.wallPenaltyWeight or 0.08
  local probeCache = domain.probeCache
  local cellMap = domain.cellMap
  local blockedFn = domain.isBlocked or function() return false end

  local startGx, startGy = NavScatter.worldToGrid(domain, startX, startY)
  local goalGx, goalGy = NavScatter.worldToGrid(domain, goalX, goalY)

  local marginCells = math.max(5, math.ceil((opts.expandMargin or domain.maxRadius) / cs))
  local minGx = math.min(startGx, goalGx) - marginCells
  local maxGx = math.max(startGx, goalGx) + marginCells
  local minGy = math.min(startGy, goalGy) - marginCells
  local maxGy = math.max(startGy, goalGy) + marginCells

  local function isCellWalkable(gx, gy)
    local k = packKey(gx, gy)
    if cellMap[k] ~= nil then return true end
    if not expand then return false end
    if gx < minGx or gx > maxGx or gy < minGy or gy > maxGy then return false end
    local cached = probeCache[k]
    if cached ~= nil then return not cached end
    domain.probes = (domain.probes or 0) + 1
    local res = blockedFn(ax + gx * cs, ay + gy * cs) == true
    probeCache[k] = res
    if res then domain.hasObstacles = true end
    return not res
  end

  local function snapToWalkable(gx, gy, wx, wy)
    if isCellWalkable(gx, gy) then return gx, gy end
    if opts.snapBlocked == false then return nil end
    local bestGx, bestGy, bestD2 = nil, nil, math.huge
    for i = 1, 8 do
      local nx, ny = gx + DIRS[i][1], gy + DIRS[i][2]
      if isCellWalkable(nx, ny) then
        local cwx, cwy = ax + nx * cs, ay + ny * cs
        local d2 = (cwx - wx) * (cwx - wx) + (cwy - wy) * (cwy - wy)
        if d2 <= (cs * 0.95) * (cs * 0.95) and d2 < bestD2 then
          bestD2 = d2
          bestGx, bestGy = nx, ny
        end
      end
    end
    return bestGx, bestGy
  end

  local sGx, sGy = snapToWalkable(startGx, startGy, startX, startY)
  if sGx == nil then
    return {
      reachable = false, reason = "start_outside_domain", waypoints = {}, gridPath = {},
      cost = math.huge, expansions = 0, astarMs = math.max(0, nowMs(clockFn) - tStart),
    }
  end
  local gGx, gGy = snapToWalkable(goalGx, goalGy, goalX, goalY)
  if gGx == nil then
    return {
      reachable = false, reason = "goal_outside_domain", waypoints = {}, gridPath = {},
      cost = math.huge, expansions = 0, astarMs = math.max(0, nowMs(clockFn) - tStart),
    }
  end

  local startKey = packKey(sGx, sGy)
  local goalKey = packKey(gGx, gGy)

  if startKey == goalKey then
    local wp = { { x = startX, y = startY } }
    if (goalX - startX) * (goalX - startX) + (goalY - startY) * (goalY - startY) > 1e-4 then
      wp[2] = { x = goalX, y = goalY }
    end
    return {
      reachable = true,
      waypoints = wp,
      gridPath = { { x = ax + sGx * cs, y = ay + sGy * cs } },
      cost = math.sqrt((goalX - startX) * (goalX - startX) + (goalY - startY) * (goalY - startY)),
      expansions = 1,
      astarMs = math.max(0, nowMs(clockFn) - tStart),
    }
  end

  local function dynamicPenalty(nx, ny, nKey)
    if #dynamicActors == 0 or nKey == startKey or nKey == goalKey then return 0, false end
    local wx = ax + nx * cs
    local wy = ay + ny * cs
    local extra = 0
    for _, actor in ipairs(dynamicActors) do
      local rx, ry = actor.x, actor.y
      if finite(rx) and finite(ry) then
        local rad = (finite(actor.radius) and actor.radius > 0) and actor.radius or (cs * 1.5)
        local dx, dy = wx - rx, wy - ry
        local dSq = dx * dx + dy * dy
        if dSq < rad * rad then
          if actor.hard == true then return math.huge, true end
          local w = (finite(actor.weight) and actor.weight >= 0) and actor.weight or 4.0
          local ratio = (rad - math.sqrt(dSq)) / rad
          extra = extra + w * cs * ratio * ratio
        end
      end
    end
    return extra, false
  end

  local open = heapNew()
  local gScore = { [startKey] = 0 }
  local cameFrom = {}
  local closed = {}
  local coords = { [startKey] = { sGx, sGy } }

  local function heuristic(gx, gy)
    local dx, dy = gx - gGx, gy - gGy
    return math.sqrt(dx * dx + dy * dy) * cs
  end

  heapPush(open, { gx = sGx, gy = sGy, key = startKey, g = 0 }, heuristic(sGx, sGy))

  local found = false
  local expansions = 0
  while open.n > 0 and expansions < maxExpansions do
    local cur = heapPop(open)
    if not closed[cur.key] then
      closed[cur.key] = true
      expansions = expansions + 1
      if cur.key == goalKey then
        found = true
        break
      end

      for i = 1, 8 do
        local d = DIRS[i]
        local dx, dy, stepMult, isDiag = d[1], d[2], d[3], d[4]
        local nx, ny = cur.gx + dx, cur.gy + dy
        local nKey = packKey(nx, ny)
        if not closed[nKey] and isCellWalkable(nx, ny) then
          local cornerOk = true
          if isDiag then
            if not isCellWalkable(cur.gx + dx, cur.gy) or not isCellWalkable(cur.gx, cur.gy + dy) then
              cornerOk = false
            end
          end
          if cornerOk then
            local dynCost, hardBlocked = dynamicPenalty(nx, ny, nKey)
            if not hardBlocked then
              local stepCost = stepMult * cs + dynCost
              local cell = cellMap[nKey]
              if cell and cell.clearancePx < cs * 1.1 and wallPenaltyWeight > 0 then
                stepCost = stepCost + wallPenaltyWeight * cs
              end
              local tentativeG = cur.g + stepCost
              if tentativeG < (gScore[nKey] or math.huge) - 1e-9 then
                gScore[nKey] = tentativeG
                cameFrom[nKey] = cur.key
                coords[nKey] = { nx, ny }
                heapPush(open, { gx = nx, gy = ny, key = nKey, g = tentativeG }, tentativeG + heuristic(nx, ny))
              end
            end
          end
        end
      end
    end
  end

  if not found then
    return {
      reachable = false,
      reason = expansions >= maxExpansions and "expansion_limit" or "no_path",
      waypoints = {},
      gridPath = {},
      cost = math.huge,
      expansions = expansions,
      astarMs = math.max(0, nowMs(clockFn) - tStart),
    }
  end

  local rev = {}
  local k = goalKey
  while k ~= nil do
    rev[#rev + 1] = coords[k]
    k = cameFrom[k]
  end

  local gridPath = {}
  for i = #rev, 1, -1 do
    local c = rev[i]
    gridPath[#gridPath + 1] = { x = ax + c[1] * cs, y = ay + c[2] * cs }
  end

  local rawPts = {}
  local useExactStart = (not domain.hasObstacles or not domain.isBlocked or domain.isBlocked(startX, startY) ~= true)
    and supercoverLOS(domain, startX, startY, gridPath[1].x, gridPath[1].y, isCellWalkable, nil, true)
  local useExactGoal = (not domain.hasObstacles or not domain.isBlocked or domain.isBlocked(goalX, goalY) ~= true)
    and supercoverLOS(domain, gridPath[#gridPath].x, gridPath[#gridPath].y, goalX, goalY, isCellWalkable, nil, true)

  rawPts[1] = useExactStart and { x = startX, y = startY } or { x = gridPath[1].x, y = gridPath[1].y }
  for i = 2, #gridPath - 1 do
    rawPts[#rawPts + 1] = gridPath[i]
  end
  rawPts[#rawPts + 1] = useExactGoal and { x = goalX, y = goalY } or { x = gridPath[#gridPath].x, y = gridPath[#gridPath].y }

  -- Greedy farthest-visible Supercover LOS string-pulling.
  local waypoints = { rawPts[1] }
  local curIdx = 1
  local lastIdx = #rawPts
  while curIdx < lastIdx do
    local bestJ = curIdx + 1
    for j = lastIdx, curIdx + 2, -1 do
      if supercoverLOS(domain, rawPts[curIdx].x, rawPts[curIdx].y, rawPts[j].x, rawPts[j].y, isCellWalkable, dynamicActors, true) then
        bestJ = j
        break
      end
    end
    waypoints[#waypoints + 1] = rawPts[bestJ]
    curIdx = bestJ
  end

  return {
    reachable = true,
    waypoints = waypoints,
    gridPath = gridPath,
    cost = gScore[goalKey],
    expansions = expansions,
    astarMs = math.max(0, nowMs(clockFn) - tStart),
  }
end

-- ---------------------------------------------------------------------------
-- 4. Dynamic Actor Avoidance Steering (Priority-Yield + Tangential Sliding)
-- ---------------------------------------------------------------------------

function NavScatter.stepAvoidance(selfPos, waypoint, otherActors, opts)
  opts = type(opts) == "table" and opts or {}
  local sx = selfPos and selfPos.x or 0
  local sy = selfPos and selfPos.y or 0
  local wx = waypoint and waypoint.x or sx
  local wy = waypoint and waypoint.y or sy

  local dx, dy = wx - sx, wy - sy
  local distToGoal = math.sqrt(dx * dx + dy * dy)
  if distToGoal < 1e-3 then
    return { x = sx, y = sy, dirX = 0, dirY = 0, speedScale = 0, yielding = false, adjusted = false }
  end

  local desX, desY = dx / distToGoal, dy / distToGoal
  local avoidRadius = resolveParam(opts, "scatterAvoidRadius", finite(opts.avoidRadius) and opts.avoidRadius > 0 and opts.avoidRadius or nil, NavScatter.DEFAULT_AVOID_RADIUS)
  local stepDist = (finite(opts.stepDist) and opts.stepDist > 0) and opts.stepDist or math.min(distToGoal, 96)
  local domain = opts.domain
  local blockedFn = opts.isBlocked or (domain and domain.isBlocked)
  local selfId = selfPos and selfPos.id
  local selfPri = (selfPos and finite(selfPos.priority) and selfPos.priority) or (finite(selfId) and selfId) or 0
  local selfRad = (selfPos and finite(selfPos.radius) and selfPos.radius > 0) and selfPos.radius or (avoidRadius * 0.5)

  local function localFree(px, py)
    if domain and not domain.empty then
      local gx, gy = NavScatter.worldToGrid(domain, px, py)
      if not domain.cellMap[packKey(gx, gy)] then return false end
    end
    if blockedFn and blockedFn(px, py) == true then return false end
    return true
  end

  -- Right-hand tangent relative to desired travel direction (deterministic traffic rule).
  local rightX, rightY = -desY, desX
  local steerX, steerY = desX, desY
  local speedScale = 1.0
  local yielding = false
  local adjusted = false

  for _, other in ipairs(type(otherActors) == "table" and otherActors or {}) do
    if other.id == nil or other.id ~= selfId then
      local ox, oy = other.x, other.y
      if finite(ox) and finite(oy) then
        local rx, ry = ox - sx, oy - sy
        local d = math.sqrt(rx * rx + ry * ry)
        local otherRad = (finite(other.radius) and other.radius > 0) and other.radius or (avoidRadius * 0.5)
        local minClear = math.max(avoidRadius, selfRad + otherRad)
        local horizon = minClear * 2.15

        if d < horizon then
          local forward = rx * desX + ry * desY
          if forward > -minClear * 0.25 or d < minClear then
            local otherPri = (finite(other.priority) and other.priority) or (finite(other.id) and other.id) or 0
            local lowerPriority = selfPri > otherPri
            local yieldMul = lowerPriority and 1.35 or 0.70
            local urgency = (horizon - d) / horizon

            -- Radial push away from overlapping / close neighbor.
            if d < minClear then
              local ux, uy
              if d > 1e-6 then
                ux, uy = -rx / d, -ry / d
              else
                ux, uy = rightX, rightY
              end
              local push = ((minClear - d) / minClear) * 2.0 * yieldMul
              steerX = steerX + ux * push
              steerY = steerY + uy * push
              adjusted = true
            end

            -- Tangential slide: pick lateral side away from neighbor, defaulting to
            -- right-hand rule when head-on, flipping if wall blocks that side.
            local lateral = rx * rightX + ry * rightY
            local side = lateral > 1e-3 and -1 or 1
            local probeLen = math.min(stepDist, minClear * 0.75)
            local tx, ty = rightX * side, rightY * side
            local sideOk = localFree(sx + (desX * 0.5 + tx * 0.85) * probeLen, sy + (desY * 0.5 + ty * 0.85) * probeLen)
            if not sideOk then
              local altOk = localFree(sx + (desX * 0.5 - tx * 0.85) * probeLen, sy + (desY * 0.5 - ty * 0.85) * probeLen)
              if altOk then
                tx, ty = -tx, -ty
                sideOk = true
              end
            end

            if sideOk then
              local slideMag = urgency * 1.65 * yieldMul
              steerX = steerX + tx * slideMag
              steerY = steerY + ty * slideMag
              adjusted = true
            else
              if lowerPriority then
                yielding = true
                speedScale = math.min(speedScale, 0.25)
                adjusted = true
              end
            end

            if lowerPriority and d < minClear * 0.9 and forward > 0 then
              yielding = true
              speedScale = math.min(speedScale, 0.5)
            end
          end
        end
      end
    end
  end

  local norm = math.sqrt(steerX * steerX + steerY * steerY)
  local ux, uy
  if norm > 1e-6 then
    ux, uy = steerX / norm, steerY / norm
  else
    ux, uy = desX, desY
  end

  local moveLen = math.min(distToGoal, stepDist) * speedScale
  local qx, qy = sx + ux * moveLen, sy + uy * moveLen

  if not localFree(qx, qy) then
    if localFree(sx + desX * moveLen, sy + desY * moveLen) then
      ux, uy = desX, desY
      qx, qy = sx + desX * moveLen, sy + desY * moveLen
    else
      qx, qy = sx, sy
      ux, uy = 0, 0
      speedScale = 0
      yielding = true
    end
  end

  return {
    x = qx,
    y = qy,
    dirX = ux,
    dirY = uy,
    speedScale = speedScale,
    yielding = yielding,
    adjusted = adjusted,
  }
end

-- ---------------------------------------------------------------------------
-- 5. Turn-While-Walking Terminal Approach Steering (Monotonic Contraction Blend)
-- ---------------------------------------------------------------------------
-- Given current position (curX, curY), final goal (goalX, goalY), and desired
-- terminal heading `desiredHeading` ({ x, y } unit vector or stock angle deg),
-- computes an obstacle-checked unit velocity vector (dirX, dirY) that obeys a
-- strict Lyapunov monotonic contraction invariant:
--   v . u_hat >= 0.65   (strictly decreasing distance to goal; NEVER loops or
--                        steers behind/away from the goal).
--
-- * When align = u_hat . d_hat > 0.35 (same hemisphere) and within the final
--   `approachDist` px (default 75 px), gently deflects along -d_perp:
--     v = norm(u_hat - w * (d_hat - align * u_hat))
--   with w analytically capped so v . u_hat >= 0.76 > 0.65 and verified by
--   `steerClear` obstacle probing (backtracking w -> 0.5*w -> 0.25*w -> 0).
-- * When align <= 0.35 (side/rear/180-deg entry), walks straight along A*
--   (curved = false, v = u_hat) so the actor never orbits or detours; a brief
--   post-arrival residual facing turn handles alignment cleanly.
function NavScatter.computeApproachVelocity(curX, curY, goalX, goalY, desiredHeading, opts)
  opts = type(opts) == "table" and opts or {}
  local dx, dy = goalX - curX, goalY - curY
  local d = math.sqrt(dx * dx + dy * dy)
  if d < 1e-3 then
    return { dirX = 0, dirY = 0, dist = d, curved = false, k = 0, align = 1 }
  end
  local ux, uy = dx / d, dy / d

  local hx, hy = 0, 0
  local hasHeading = false
  if type(desiredHeading) == "table" and finite(desiredHeading.x) and finite(desiredHeading.y) then
    local hl = math.sqrt(desiredHeading.x * desiredHeading.x + desiredHeading.y * desiredHeading.y)
    if hl > 1e-6 then
      hx, hy = desiredHeading.x / hl, desiredHeading.y / hl
      hasHeading = true
    end
  elseif finite(desiredHeading) then
    local rad = math.rad(desiredHeading)
    hx, hy = math.cos(rad), -math.sin(rad)
    hasHeading = true
  end
  if not hasHeading then
    return { dirX = ux, dirY = uy, dist = d, curved = false, k = 0, align = 1 }
  end

  local align = ux * hx + uy * hy
  local approachDist = resolveParam(opts, "scatterApproachDist", finite(opts.approachDist) and opts.approachDist >= 0 and opts.approachDist or nil, NavScatter.DEFAULT_APPROACH_DIST)
  local minContract = resolveParam(opts, "scatterMinContract", finite(opts.minContract) and opts.minContract > 0 and opts.minContract or nil, NavScatter.DEFAULT_MIN_CONTRACT)
  local minTurnDist = (finite(opts.minTurnDist) and opts.minTurnDist >= 0) and opts.minTurnDist or 14.0
  local maxW = (finite(opts.tangentGain) and opts.tangentGain > 0 and opts.tangentGain < 0.85) and opts.tangentGain or 0.72
  local domain = opts.domain
  local blockedFn = opts.isBlocked or (domain and domain.isBlocked)

  -- Outside the approach zone, too close to pivot, already aligned (< ~10 deg),
  -- or entry angle too wide (align <= 0.35): direct A* straight line (zero orbiting).
  if d > approachDist or d <= minTurnDist or align >= 0.985 or align <= 0.35 then
    return { dirX = ux, dirY = uy, dist = d, curved = false, k = 0, align = align }
  end

  local function inDomain(gx, gy)
    return domain.cellMap[packKey(gx, gy)] ~= nil
  end

  local function pointFree(px, py)
    if domain and not domain.empty then
      local gx, gy = NavScatter.worldToGrid(domain, px, py)
      if not domain.cellMap[packKey(gx, gy)] then return false end
    end
    if blockedFn and blockedFn(px, py) == true then return false end
    return true
  end

  local function steerClear(vx, vy, probeLen)
    local px, py = curX + vx * probeLen, curY + vy * probeLen
    if not pointFree(px, py) then return false end
    if domain and not domain.empty then
      if not supercoverLOS(domain, curX, curY, px, py, inDomain, nil, false) then
        return false
      end
    end
    -- Hero body + turn clearance margin (0.5 * cellSize = 32 px) along the
    -- curved direction so a curved approach never brushes 1-cell corridor walls.
    local margin = (domain and domain.cellSize or NavScatter.DEFAULT_CELL_SIZE) * 0.5
    if not pointFree(px + vx * margin, py + vy * margin) then return false end
    local lx, ly = -vy, vx
    if not pointFree(px + lx * margin, py + ly * margin) or not pointFree(px - lx * margin, py - ly * margin) then
      return false
    end
    return true
  end

  -- Gentle monotonic tangent approach: v = norm(u - w * d_perp) where
  -- d_perp = h - align * u is the component of desiredHeading orthogonal to u.
  -- Deflecting gently toward -d_perp shifts the actor slightly onto the -h
  -- approach side so align = u . h increases monotonically toward 1 while
  -- v . u = 1 / sqrt(1 + (w * sinTheta)^2) >= MIN_DOT (0.76 > 0.65) EVERYWHERE:
  -- distance d contracts strictly monotonically on every step (zero orbiting!).
  local MIN_DOT = math.max(0.76, math.min(0.99, minContract))
  local sinTheta = math.sqrt(math.max(0, 1 - align * align))
  local maxPerpMag = math.sqrt(1 - MIN_DOT * MIN_DOT) / MIN_DOT -- ~0.855
  local wCap = maxW
  if sinTheta > 1e-6 then
    wCap = math.min(maxW, maxPerpMag / sinTheta)
  end

  local progress = math.min(1.0, math.max(0.0, (approachDist - d) / math.max(1.0, approachDist - minTurnDist)))
  local targetW = wCap * (0.45 + 0.55 * (1.0 - progress * 0.35))
  local dPerpX = hx - align * ux
  local dPerpY = hy - align * uy

  local probeLen = math.min(d * 0.75, 48.0)
  local blends = { 1.0, 0.5, 0.25 }
  for _, bl in ipairs(blends) do
    local w = targetW * bl
    local vx = ux - w * dPerpX
    local vy = uy - w * dPerpY
    local vn = math.sqrt(vx * vx + vy * vy)
    if vn > 1e-6 then
      vx, vy = vx / vn, vy / vn
      if (vx * ux + vy * uy) >= minContract and steerClear(vx, vy, probeLen) then
        return {
          dirX = vx,
          dirY = vy,
          dist = d,
          curved = true,
          k = w,
          align = align,
        }
      end
    end
  end

  -- Narrow corridor fallback: straight towards goal (zero wall collision).
  return { dirX = ux, dirY = uy, dist = d, curved = false, k = 0, align = align }
end

-- Rotation-invariant deterministic heading jitter around `baseAngle`:
-- returns `(baseAngle + delta) % 360, delta` with `delta in [-jitterDeg, +jitterDeg]`.
-- Hash uses pure double-safe modular arithmetic (identical across Lua 5.2/5.3/LuaJIT).
function NavScatter.jitterHeadingAngle(baseAngle, jitterDeg, seedA, seedB, seedC)
  if not finite(baseAngle) then return nil, 0 end
  local amp = resolveParam(nil, "scatterHeadingJitterDeg", finite(jitterDeg) and math.max(0, jitterDeg) or nil, NavScatter.DEFAULT_HEADING_JITTER_DEG)
  if amp <= 0 then
    return baseAngle % 360, 0
  end
  local a = math.floor(tonumber(seedA) or 0)
  local b = math.floor(tonumber(seedB) or 0)
  local c = math.floor(tonumber(seedC) or 0)
  local M = 2147483647
  local h = (a * 1103515245 + 12345) % M
  h = ((h + b * 2654435) * 48271 + 1013904223) % M
  h = ((h + c * 22468225) * 48271 + 1664525) % M
  local u = (h / M) * 2.0 - 1.0 -- in [-1, 1)
  local delta = u * amp
  return (baseAngle + delta) % 360, delta
end

return NavScatter
