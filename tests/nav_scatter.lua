-- D123: Offline unit, integration & performance benchmark tests for Flood-Fill
-- connected domain, obstacle clearance SDF, constrained quadratic-energy scatter
-- solver (arbitrary N & adversarial terrains), corner-safe A* + supercover LOS
-- string-pulling, dynamic actor avoidance, L1/L2/L3 caches, per-stage profiling,
-- and all 5 replaced hack sites.
--   texlua tests/nav_scatter.lua

local root = (arg and arg[0] or "tests/nav_scatter.lua"):match("^(.*)[/\\]tests[/\\]nav_scatter%.lua$") or "."
package.path = root .. "/src/?.lua;" .. root .. "\\src\\?.lua;" .. package.path

import = function(path)
  local name = path:gsub("%.lua$", ""):gsub("[/\\]", ".")
  return require(name)
end

local NavScatter = import("authority/nav_scatter.lua")
local Session = import("protocol/session.lua")
local GameMod = import("hack/game.lua")
local SeatBind = import("hack/seat_bind.lua")
local SeatWorld = import("hack/seat_world.lua")
local Flashback = import("hack/flashback.lua")
local SeatContext = import("hack/seat_context.lua")

local hasSocket, socket = pcall(require, "socket")
local hiResClock = (hasSocket and type(socket.gettime) == "function") and socket.gettime or os.clock

local passed, failed = 0, 0

local function eq(a, b, what)
  if a ~= b then
    error(("%s: expected %s, got %s"):format(what or "assert", tostring(b), tostring(a)), 2)
  end
end

local function ok(cond, what)
  if not cond then
    error("expected truthy: " .. tostring(what), 2)
  end
end

local function finite(v)
  return type(v) == "number" and v == v and v > -math.huge and v < math.huge
end

local function dist(ax, ay, bx, by)
  return math.sqrt((ax - bx) * (ax - bx) + (ay - by) * (ay - by))
end

local function distPointToSeg(px, py, ax, ay, bx, by)
  local dx, dy = bx - ax, by - ay
  local l2 = dx * dx + dy * dy
  if l2 <= 1e-9 then return dist(px, py, ax, ay) end
  local t = ((px - ax) * dx + (py - ay) * dy) / l2
  if t < 0 then t = 0 elseif t > 1 then t = 1 end
  return dist(px, py, ax + t * dx, ay + t * dy)
end

local function median(list)
  local copy = {}
  for i = 1, #list do copy[i] = list[i] end
  table.sort(copy)
  if #copy == 0 then return 0 end
  local mid = math.floor((#copy + 1) / 2)
  return (#copy % 2 == 1) and copy[mid] or ((copy[mid] + copy[mid + 1]) * 0.5)
end

local function test(name, fn)
  local ran, err = xpcall(fn, debug.traceback)
  if ran then
    passed = passed + 1
    print("ok   " .. name)
  else
    failed = failed + 1
    print("FAIL " .. name .. "\n" .. tostring(err))
  end
end

-- Verifies that dense samples along a polyline never intersect `isBlocked`.
local function assertPolylineClear(waypoints, isBlocked, stepPx, label)
  stepPx = stepPx or 4
  ok(#waypoints >= 1, (label or "polyline") .. ": empty waypoints")
  for i = 1, #waypoints do
    ok(finite(waypoints[i].x) and finite(waypoints[i].y), (label or "polyline") .. ": finite waypoint")
    ok(not isBlocked(waypoints[i].x, waypoints[i].y),
      ("%s: waypoint %d (%.1f, %.1f) blocked"):format(label or "polyline", i, waypoints[i].x, waypoints[i].y))
  end
  for i = 1, #waypoints - 1 do
    local a, b = waypoints[i], waypoints[i + 1]
    local segLen = dist(a.x, a.y, b.x, b.y)
    local samples = math.max(2, math.ceil(segLen / stepPx))
    for s = 0, samples do
      local u = s / samples
      local px = a.x + (b.x - a.x) * u
      local py = a.y + (b.y - a.y) * u
      if isBlocked(px, py) then
        error(("%s: segment %d->%d crossed obstacle at (%.1f, %.1f)"):format(label or "polyline", i, i + 1, px, py), 2)
      end
    end
  end
end

-- Helper: cell-aligned predicate builder matching default cellSize = 64.
local CS = NavScatter.DEFAULT_CELL_SIZE -- 64
local RMAX = NavScatter.DEFAULT_MAX_RADIUS -- 320
local function cellIndex(v) return math.floor(v / CS + 0.5) end

-- Adversarial terrain definitions (all anchored at 0,0 unless noted).
local TERRAINS = {
  open = {
    name = "open_field",
    isBlocked = function() return false end,
  },
  corridor1 = {
    name = "corridor_1cell",
    -- Horizontal 1-cell corridor: gy == 0 only, gx in [-5, 5].
    isBlocked = function(x, y)
      local gx, gy = cellIndex(x), cellIndex(y)
      return gy ~= 0 or gx < -5 or gx > 5
    end,
  },
  corridor2 = {
    name = "corridor_2cell",
    -- Horizontal 2-cell corridor: gy in {0, 1}, gx in [-5, 5].
    isBlocked = function(x, y)
      local gx, gy = cellIndex(x), cellIndex(y)
      return gy < 0 or gy > 1 or gx < -5 or gx > 5
    end,
  },
  l_corner = {
    name = "L_corner",
    -- L-shaped corridor: arm 1 along gy in {0,1}, gx in [-1, 5]; arm 2 along gx in {-1,0}, gy in [-5, 1].
    isBlocked = function(x, y)
      local gx, gy = cellIndex(x), cellIndex(y)
      local inArm1 = (gy >= 0 and gy <= 1 and gx >= -1 and gx <= 5)
      local inArm2 = (gx >= -1 and gx <= 0 and gy >= -5 and gy <= 1)
      return not (inArm1 or inArm2)
    end,
  },
  thin_wall = {
    name = "thin_wall_double_room",
    -- 1-cell vertical thin wall at gx == 1 separating left room (gx <= 0) from huge open right room (gx >= 2).
    isBlocked = function(x, y)
      local gx = cellIndex(x)
      return gx == 1
    end,
  },
  pillars = {
    name = "pillar_cluster",
    -- Pillars placed symmetrically around origin at (+-2, +-2), (+-2, 0), (0, +-2).
    isBlocked = function(x, y)
      local gx, gy = cellIndex(x), cellIndex(y)
      local ax, ay = math.abs(gx), math.abs(gy)
      return (ax == 2 and ay == 2) or (ax == 2 and ay == 0) or (ax == 0 and ay == 2)
    end,
  },
  alcove = {
    name = "concave_alcove",
    -- U-shaped dead-end pocket: open inside gx in [-2, 2], gy in [-2, 1], mouth at gy >= 2 for gx in [-1, 1].
    isBlocked = function(x, y)
      local gx, gy = cellIndex(x), cellIndex(y)
      if gx >= -2 and gx <= 2 and gy >= -2 and gy <= 1 then return false end
      if gx >= -1 and gx <= 1 and gy >= 2 and gy <= 5 then return false end
      return true
    end,
  },
  cramped = {
    name = "cramped_2cell_pocket",
    -- Extreme crowding: only 2 walkable cells (0,0) and (1,0)!
    isBlocked = function(x, y)
      local gx, gy = cellIndex(x), cellIndex(y)
      return not (gy == 0 and (gx == 0 or gx == 1))
    end,
  },
}

-- ---------------------------------------------------------------------------
-- 1. Flood-Fill Connectivity, Cell Budget & Obstacle Clearance SDF Tests
-- ---------------------------------------------------------------------------

test("1. Flood-Fill defaults (<=100 cells), thin-wall isolation (orthogonal + diagonal), seed snap, and Chamfer SDF", function()
  -- Default scale check: cellSize=64, maxRadius=320 -> ~81 cells (strictly <= 100 cells!)
  local domOpen = NavScatter.buildLocalDomain(0, 0, TERRAINS.open.isBlocked, { clock = hiResClock })
  eq(domOpen.empty, false)
  eq(domOpen.hasObstacles, false)
  ok(#domOpen.cells >= 60 and #domOpen.cells <= 100, "default open cell count=" .. #domOpen.cells)
  eq(domOpen.seed.clearancePx, RMAX, "open terrain clearance equals maxRadius")
  ok(domOpen.profile and finite(domOpen.profile.floodFillMs) and finite(domOpen.profile.sdfMs), "domain profile recorded")

  -- Also verify custom finer cellSize=48 still works cleanly.
  local domFine = NavScatter.buildLocalDomain(0, 0, TERRAINS.open.isBlocked, { cellSize = 48, maxRadius = 240, maxCells = 150 })
  ok(#domFine.cells >= 60 and #domFine.cells <= 150, "custom cellSize=48 cell count=" .. #domFine.cells)

  -- 1-cell vertical thin wall at gx == 1: ZERO cells may leak into gx >= 2!
  local domThin = NavScatter.buildLocalDomain(0, 0, TERRAINS.thin_wall.isBlocked, { clock = hiResClock })
  eq(domThin.empty, false)
  eq(domThin.hasObstacles, true)
  for _, c in ipairs(domThin.cells) do
    ok(c.gx <= 0, ("thin wall leaked to gx=%d, gy=%d"):format(c.gx, c.gy))
  end
  -- SDF verification: cell (0,0) adjacent to wall at (1,0) has clearancePx = 64; (-1,0) has 128; (-2,0) has 192.
  eq(NavScatter.cellAt(domThin, 0, 0).clearancePx, CS, "adjacent wall clearance")
  eq(NavScatter.cellAt(domThin, -1, 0).clearancePx, CS * 2, "2-cell wall clearance")
  eq(NavScatter.cellAt(domThin, -2, 0).clearancePx, CS * 3, "3-cell wall clearance")

  -- 1-cell diagonal thin wall (gx + gy == 1): corner-safe flood fill must NOT leak to gx + gy >= 2!
  local diagWall = function(x, y)
    return cellIndex(x) + cellIndex(y) == 1
  end
  local domDiag = NavScatter.buildLocalDomain(0, 0, diagWall)
  ok(#domDiag.cells > 10, "diagonal wall left side populated")
  for _, c in ipairs(domDiag.cells) do
    ok(c.gx + c.gy <= 0, ("diagonal thin wall leaked to (%d,%d)"):format(c.gx, c.gy))
  end

  -- Slightly blocked anchor (door embedded in north wall gy <= 0 blocked, floor at gy >= 1):
  local northWall = function(_, y) return cellIndex(y) <= 0 end
  local domDoor = NavScatter.buildLocalDomain(0, 0, northWall, { seedSearchRings = 2 })
  eq(domDoor.empty, false)
  ok(domDoor.seed.gy == 1 and domDoor.seed.gx == 0, "seed snapped to (0,1) in front of north wall")
  for _, c in ipairs(domDoor.cells) do
    ok(c.gy >= 1, "all flood-filled cells lie in front of wall")
  end
end)

-- ---------------------------------------------------------------------------
-- 2. Quadratic-Energy Scatter Solver: N in {1,2,3,4,6,8} x 8 Terrains
-- ---------------------------------------------------------------------------

test("2. Scatter solver covers N={1,2,3,4,6,8} across 8 adversarial terrains with strict feasibility & determinism", function()
  local counts = { 1, 2, 3, 4, 6, 8 }
  local order = { "open", "corridor1", "corridor2", "l_corner", "thin_wall", "pillars", "alcove", "cramped" }

  for _, key in ipairs(order) do
    local t = TERRAINS[key]
    local domain = NavScatter.buildLocalDomain(0, 0, t.isBlocked, { clock = hiResClock })
    ok(not domain.empty, t.name .. " domain non-empty")

    for _, n in ipairs(counts) do
      local actors = {}
      for i = 1, n do
        actors[i] = { id = i, x = 0, y = 0, fixed = false }
      end
      local res, diag = NavScatter.solveScatter(domain, actors, { minSep = 104, clock = hiResClock })

      eq(#res, n, t.name .. " N=" .. n .. " result count")
      ok(finite(diag.qpSolveMs), "qpSolveMs recorded")

      -- Every actor must be finite, inside connected domain, and unblocked!
      for i = 1, n do
        local r = res[i]
        ok(finite(r.x) and finite(r.y), t.name .. " N=" .. n .. " finite coords")
        ok(NavScatter.isWalkable(domain, r.x, r.y),
          ("%s N=%d actor %d at (%.1f,%.1f) not walkable in connected domain"):format(t.name, n, i, r.x, r.y))
        ok(not t.isBlocked(r.x, r.y),
          ("%s N=%d actor %d blocked"):format(t.name, n, i))
        if key == "thin_wall" then
          ok(cellIndex(r.x) <= 0, ("thin_wall N=%d actor %d leaked across wall to x=%.1f"):format(n, i, r.x))
        end
      end

      -- Separation quality assertions on roomy terrains.
      if key == "open" and n >= 2 then
        ok(diag.minPairDist >= 94, ("open N=%d minPairDist=%.1f < 94"):format(n, diag.minPairDist))
        eq(diag.degraded, false, "open N=" .. n .. " not degraded")
      elseif (key == "corridor1" or key == "corridor2" or key == "l_corner" or key == "thin_wall" or key == "pillars" or key == "alcove") and n >= 2 and n <= 6 then
        ok(diag.minPairDist >= 80, ("%s N=%d minPairDist=%.1f < 80"):format(t.name, n, diag.minPairDist))
      elseif key == "cramped" and n >= 4 then
        eq(diag.degraded, true, "cramped N=" .. n .. " gracefully marked degraded")
      end

      -- Determinism check: identical second solve produces bit-for-bit identical output.
      if n == 4 or n == 8 then
        local res2 = NavScatter.solveScatter(domain, actors, { minSep = 104 })
        for i = 1, n do
          eq(res2[i].x, res[i].x, t.name .. " deterministic x")
          eq(res2[i].y, res[i].y, t.name .. " deterministic y")
        end
      end
    end
  end
end)

test("3. Scatter solver respects fixed actors while scattering free actors cleanly around them", function()
  local domain = NavScatter.buildLocalDomain(0, 0, TERRAINS.thin_wall.isBlocked)
  local actors = {
    { id = "seat1", x = 0, y = 0, fixed = true },
    { id = "seat2", x = 0, y = 0, fixed = false },
    { id = "seat3", x = 0, y = 0, fixed = false },
    { id = "seat4", x = 0, y = 0, fixed = false },
  }
  local res, diag = NavScatter.solveScatter(domain, actors, { minSep = 104 })
  eq(res[1].x, 0, "fixed seat1 x preserved")
  eq(res[1].y, 0, "fixed seat1 y preserved")
  eq(res[1].fixed, true)
  for i = 2, 4 do
    ok(NavScatter.isWalkable(domain, res[i].x, res[i].y), "free seat walkable")
    ok(cellIndex(res[i].x) <= 0, "free seat stays on left side of thin wall")
    ok(dist(res[i].x, res[i].y, 0, 0) >= 85, "separated from fixed seat1")
  end
  ok(diag.minPairDist >= 85, "all pairs separated: " .. tostring(diag.minPairDist))
end)

-- ---------------------------------------------------------------------------
-- 3. 8-Neighbor Corner-Safe A* + Supercover LOS + Dynamic Actor Avoidance
-- ---------------------------------------------------------------------------

test("4. A* optimality, strict corner-cutting ban, supercover LOS string-pulling, and unreachable detection", function()
  -- 4a. Open field: straight line string-pulled to exactly 2 waypoints.
  local domOpen = NavScatter.buildLocalDomain(0, 0, TERRAINS.open.isBlocked)
  local pOpen = NavScatter.findPath(domOpen, -192, -128, 192, 128, { clock = hiResClock })
  eq(pOpen.reachable, true)
  eq(#pOpen.waypoints, 2, "open field string-pulled to 2 waypoints")
  ok(finite(pOpen.astarMs), "astarMs recorded")
  assertPolylineClear(pOpen.waypoints, TERRAINS.open.isBlocked, 4, "open_path")

  -- 4b. Strict corner-cutting ban: two diagonal wall cells (1,0) and (0,1) block direct diagonal (0,0)->(1,1).
  local cornerBlock = function(x, y)
    local gx, gy = cellIndex(x), cellIndex(y)
    return (gx == 1 and gy == 0) or (gx == 0 and gy == 1)
  end
  local domCorner = NavScatter.buildLocalDomain(0, 0, cornerBlock)
  local pCorner = NavScatter.findPath(domCorner, 0, 0, CS, CS)
  eq(pCorner.reachable, true, "can detour around corner blocks")
  ok(#pCorner.waypoints >= 3, "must NOT cut diagonally through corner: waypoints=" .. #pCorner.waypoints)
  assertPolylineClear(pCorner.waypoints, cornerBlock, 2, "corner_detour")

  -- 4c. Completely sealed corner (4 surrounding walls): diagonal leak impossible -> unreachable!
  local sealed = function(x, y)
    local gx, gy = cellIndex(x), cellIndex(y)
    return (gx == 1 and gy == 0) or (gx == -1 and gy == 0) or (gx == 0 and gy == 1) or (gx == 0 and gy == -1)
  end
  local domSealed = NavScatter.buildLocalDomain(0, 0, sealed)
  local pSealed = NavScatter.findPath(domSealed, 0, 0, CS, CS, { expand = true })
  eq(pSealed.reachable, false, "sealed diagonal corner is unreachable")
  eq(pSealed.reason, "no_path")

  -- 4d. L-corner path + LOS string-pulling reduces grid waypoints and never touches walls.
  local domL = NavScatter.buildLocalDomain(0, 0, TERRAINS.l_corner.isBlocked)
  local pL = NavScatter.findPath(domL, CS * 4, CS, 0, -CS * 4)
  eq(pL.reachable, true, "L-corner reachable")
  ok(#pL.waypoints < #pL.gridPath, ("string-pulling shortened %d -> %d"):format(#pL.gridPath, #pL.waypoints))
  ok(#pL.waypoints >= 3, "L-corner keeps corner bend waypoint")
  assertPolylineClear(pL.waypoints, TERRAINS.l_corner.isBlocked, 3, "L_corner_path")

  -- 4e. Thin wall disconnected goal returns reachable=false (both strict domain and expand=true!).
  local domThin = NavScatter.buildLocalDomain(0, 0, TERRAINS.thin_wall.isBlocked)
  local pThin1 = NavScatter.findPath(domThin, 0, 0, CS * 2, 0)
  eq(pThin1.reachable, false, "thin wall goal unreachable in domain")
  local pThin2 = NavScatter.findPath(domThin, 0, 0, CS * 2, 0, { expand = true, maxExpansions = 400 })
  eq(pThin2.reachable, false, "infinite thin wall goal unreachable even with expand=true")

  -- 4f. Expanded A* from far outside local domain around a finite wall obstacle!
  local finiteWall = function(x, y)
    local gx, gy = cellIndex(x), cellIndex(y)
    return gx == 4 and gy >= -3 and gy <= 3
  end
  local domLocal = NavScatter.buildLocalDomain(0, 0, finiteWall, { maxRadius = 200 })
  local pExp = NavScatter.findPath(domLocal, CS * 7, 0, 0, 0, { expand = true })
  eq(pExp.reachable, true, "expanded A* navigates from outside maxRadius around finite wall")
  ok(#pExp.waypoints >= 3, "expanded path bends around finite wall")
  assertPolylineClear(pExp.waypoints, finiteWall, 3, "expanded_wall_detour")
end)

test("5. A* dynamic actor avoidance detours around teammate and string-pulling preserves clearance", function()
  local domOpen = NavScatter.buildLocalDomain(0, 0, TERRAINS.open.isBlocked)
  local dyn = { { x = 0, y = 0, radius = 96, weight = 8.0 } }
  local pSoft = NavScatter.findPath(domOpen, -256, 0, 256, 0, { dynamicActors = dyn })
  eq(pSoft.reachable, true)
  ok(#pSoft.waypoints >= 3, "soft dynamic actor induces detour: waypoints=" .. #pSoft.waypoints)
  local minActorDist = math.huge
  for i = 1, #pSoft.waypoints - 1 do
    local d = distPointToSeg(0, 0, pSoft.waypoints[i].x, pSoft.waypoints[i].y, pSoft.waypoints[i + 1].x, pSoft.waypoints[i + 1].y)
    if d < minActorDist then minActorDist = d end
  end
  ok(minActorDist >= 80, ("string-pulled detour stays clear of dynamic actor: minDist=%.1f"):format(minActorDist))

  local pHard = NavScatter.findPath(domOpen, -256, 0, 256, 0, {
    dynamicActors = { { x = 0, y = 0, radius = 104, hard = true } },
  })
  eq(pHard.reachable, true)
  local minHardDist = math.huge
  for i = 1, #pHard.waypoints - 1 do
    local d = distPointToSeg(0, 0, pHard.waypoints[i].x, pHard.waypoints[i].y, pHard.waypoints[i + 1].x, pHard.waypoints[i + 1].y)
    if d < minHardDist then minHardDist = d end
  end
  ok(minHardDist >= 85, ("hard dynamic actor clearance=%.1f"):format(minHardDist))
end)

test("6. stepAvoidance breaks head-on symmetry in open space and yields safely in 1-cell corridor", function()
  local p1 = { id = 1, priority = 1, x = -220, y = 0, radius = 40 }
  local p2 = { id = 2, priority = 2, x = 220, y = 0, radius = 40 }
  local g1, g2 = { x = 220, y = 0 }, { x = -220, y = 0 }
  local minSepSeen = math.huge
  for _ = 1, 60 do
    local s1 = NavScatter.stepAvoidance(p1, g1, { p2 }, { stepDist = 20, avoidRadius = 84 })
    local s2 = NavScatter.stepAvoidance(p2, g2, { p1 }, { stepDist = 20, avoidRadius = 84 })
    p1.x, p1.y = s1.x, s1.y
    p2.x, p2.y = s2.x, s2.y
    local d = dist(p1.x, p1.y, p2.x, p2.y)
    if d < minSepSeen then minSepSeen = d end
    if dist(p1.x, p1.y, g1.x, g1.y) < 10 and dist(p2.x, p2.y, g2.x, g2.y) < 10 then break end
  end
  ok(dist(p1.x, p1.y, g1.x, g1.y) < 15, "actor 1 reached goal without deadlock")
  ok(dist(p2.x, p2.y, g2.x, g2.y) < 15, "actor 2 reached goal without deadlock")
  ok(minSepSeen >= 60, ("head-on pass preserved separation: minSep=%.1f"):format(minSepSeen))

  local domCorr = NavScatter.buildLocalDomain(0, 0, TERRAINS.corridor1.isBlocked)
  local low = { id = 2, priority = 2, x = 64, y = 0, radius = 40 }
  local high = { id = 1, priority = 1, x = -10, y = 0, radius = 40 }
  local steer = NavScatter.stepAvoidance(low, { x = -200, y = 0 }, { high }, { domain = domCorr, stepDist = 30 })
  eq(steer.yielding, true, "lower-priority actor yields in 1-cell corridor")
  ok(steer.speedScale <= 0.5, "speedScale reduced while yielding")
  ok(not TERRAINS.corridor1.isBlocked(steer.x, steer.y), "avoidance never steers into wall")
end)

-- ---------------------------------------------------------------------------
-- 4. SeatNav Adapter + 5 Replaced Hack Sites Integration Tests
-- ---------------------------------------------------------------------------

local function makeMockEnv(opts)
  opts = opts or {}
  local locations = opts.locations or {}
  local isBlocked = opts.isBlocked
  local spawnNames = {}
  local activeMarkers = {}
  local nextObstacle = 9000
  local moveCalls = {}
  local teleportCalls = {}
  local destroyedMarkers = 0
  local spawnedMarkers = 0
  local blockedProbeCount = 0

  local g = {
    SessionState = { MapLoads = 1 },
    SessionMapState = {},
    MapState = { ActiveObstacles = {}, OfferedExitDoors = {} },
    CurrentRun = {
      Hero = { ObjectId = 101, Name = "PlayerUnit", Health = 100, MaxHealth = 100 },
      CurrentRoom = { Name = "F_Combat01", HeroStartPoint = 10, HeroEndPoint = 20 },
    },
  }
  g.IdExists = function(args)
    return type(args) == "table" and locations[args.Id] ~= nil
  end
  if not opts.omitGetLocation then
    g.GetLocation = function(args)
      local p = locations[args.Id]
      return p and { X = p.X, Y = p.Y } or nil
    end
  end
  if isBlocked then
    g.IsLocationBlocked = function(args)
      blockedProbeCount = blockedProbeCount + 1
      local base = locations[args.Id]
      if not base then return false end
      local px = base.X + (args.OffsetX or 0)
      local py = base.Y + (args.OffsetY or 0)
      return isBlocked(px, py, args.CheckUnits == true) == true
    end
  end
  g.SpawnObstacle = function(args)
    nextObstacle = nextObstacle + 1
    locations[nextObstacle] = { X = args.LocationX, Y = args.LocationY }
    spawnNames[nextObstacle] = args.Name
    activeMarkers[nextObstacle] = true
    spawnedMarkers = spawnedMarkers + 1
    return nextObstacle
  end
  g.Destroy = function(args)
    if activeMarkers[args.Id] then
      activeMarkers[args.Id] = nil
      destroyedMarkers = destroyedMarkers + 1
    end
    locations[args.Id] = nil
    spawnNames[args.Id] = nil
  end
  g.GetName = function(args) return spawnNames[args.Id] or "Thing" end
  g.Teleport = function(args)
    teleportCalls[#teleportCalls + 1] = args
    if args.DestinationId and locations[args.DestinationId] then
      locations[args.Id] = {
        X = locations[args.DestinationId].X + (args.OffsetX or 0),
        Y = locations[args.DestinationId].Y + (args.OffsetY or 0),
      }
    elseif args.OffsetX and args.OffsetY then
      locations[args.Id] = { X = args.OffsetX, Y = args.OffsetY }
    end
  end
  g.MoveHeroToRoomPosition = function(args)
    moveCalls[#moveCalls + 1] = args
    local dest = locations[args.DestinationId]
    local moverId = args.MoverId or g.CurrentRun.Hero.ObjectId
    if dest and not opts.stallMove then
      locations[moverId] = { X = dest.X, Y = dest.Y }
    end
  end
  g.SetAlpha = function() end
  g.thread = function(fn, ...) fn(...) end
  g.GetClosest = function(args)
    if args.DestinationIds and #args.DestinationIds > 0 then return args.DestinationIds[1] end
    return opts.closestSpawnPoint
  end
  g.GetIds = function(args)
    if args.Name == "SpawnPoints" then return opts.spawnPoints or {} end
    return {}
  end

  _G.rom = { game = g, log = { info = function() end, warning = function() end }, data = {} }
  local session = Session.new("serve", 8)
  local game = GameMod.new(session)
  game.seatNavClock = hiResClock
  local seatHeroes = {}
  local seatCount = opts.seats or 4
  for s = 1, seatCount do
    Session.join(session, "P" .. s)
    if s == 1 then
      seatHeroes[1] = g.CurrentRun.Hero
    else
      seatHeroes[s] = { ObjectId = 100 + s, Name = "PlayerUnit", Health = 100, MaxHealth = 100 }
    end
  end
  function game:StockSeat() return 1 end
  function game:StockHero() return g.CurrentRun.Hero end
  function game:ActiveRoom() return g.CurrentRun.CurrentRoom end
  function game:SeatHero(s) return seatHeroes[s] end
  function game:BindHero(s) return seatHeroes[s] and seatHeroes[s].ObjectId end
  function game:OnlineSeats()
    local out = {}
    for s = 1, seatCount do out[s] = s end
    return out
  end

  return {
    game = game,
    g = g,
    locations = locations,
    seatHeroes = seatHeroes,
    moveCalls = moveCalls,
    teleportCalls = teleportCalls,
    activeMarkers = activeMarkers,
    counts = function() return spawnedMarkers, destroyedMarkers end,
    probes = function() return blockedProbeCount end,
  }
end

test("7. Legacy offset tables removed (World.ring, World.SPREAD, Flashback.BESIDE are nil)", function()
  eq(SeatWorld.ring, nil, "SeatWorld.ring removed")
  eq(SeatWorld.SPREAD, nil, "SeatWorld.SPREAD removed")
  eq(Flashback.BESIDE, nil, "Flashback.BESIDE removed")
end)

test("8. SeatNavDomain caches per MapLoads & SeatNavResolveOverlap disperses overlapping seats cleanly", function()
  local env = makeMockEnv({
    seats = 4,
    locations = {
      [101] = { X = 0, Y = 0 },
      [102] = { X = 4, Y = 0 },
      [103] = { X = 0, Y = 4 },
      [104] = { X = -4, Y = 0 },
    },
    isBlocked = TERRAINS.thin_wall.isBlocked,
  })

  local d1, hit1 = env.game:SeatNavDomain(101)
  local d2, hit2 = env.game:SeatNavDomain(101)
  eq(hit1, false, "first call is L2 miss")
  eq(hit2, true, "second call is L2 hit")
  ok(d1 == d2, "SeatNavDomain cache hit on same MapLoads")
  env.g.SessionState.MapLoads = 2
  local d3, hit3 = env.game:SeatNavDomain(101)
  eq(hit3, false, "MapLoads change invalidates L2")
  ok(d3 ~= d1, "fresh domain built after MapLoads change")

  local moved, _, diag = env.game:SeatNavResolveOverlap(101, { 1, 2, 3, 4 }, { async = false, minSep = 104 })
  ok(moved >= 3, "overlapping seats dispersed: moved=" .. tostring(moved))
  ok(diag.minPairDist >= 85, "resolved minPairDist=" .. tostring(diag.minPairDist))
  for s = 1, 4 do
    local p = env.locations[100 + s]
    ok(cellIndex(p.X) <= 0, ("seat %d stayed on connected side of wall: x=%.1f"):format(s, p.X))
    ok(not TERRAINS.thin_wall.isBlocked(p.X, p.Y), "seat not blocked")
  end
  local spawned, destroyed = env.counts()
  ok(spawned > 0 and spawned == destroyed, ("all waypoint markers cleaned up (%d/%d)"):format(destroyed, spawned))

  local moved2, _, diag2 = env.game:SeatNavResolveOverlap(101, { 1, 2, 3, 4 }, { async = false })
  eq(moved2, 0, "no overlap -> skipped")
  eq(diag2.skipped, true)
end)

test("9. Site 1 & 2 (seat_bind): GuestSpawnPoint never uses SpawnPoints; AlignSeatsToRoomEntrance avoids walls within 220px", function()
  local env = makeMockEnv({
    seats = 4,
    locations = {
      [101] = { X = 0, Y = 0 },
      [102] = { X = 1200, Y = 800 },
      [103] = { X = 1220, Y = 800 },
      [104] = { X = 1240, Y = 800 },
      [20] = { X = 0, Y = 0 },
      [888] = { X = -CS * 2, Y = 0 }, -- connected SpawnPoint must STILL never be used
    },
    closestSpawnPoint = 888,
    spawnPoints = { 888 },
    isBlocked = TERRAINS.thin_wall.isBlocked,
  })

  local joining = { seatId = 2, room = env.g.CurrentRun.CurrentRoom, load = 1 }
  local pt = env.game:GuestSpawnPoint(101, joining)
  ok(pt ~= nil and pt ~= 888 and pt == joining.spawnMarker, "SpawnPoint 888 ignored in favor of NavScatter spawnMarker")
  local mp = env.locations[pt]
  ok(cellIndex(mp.X) <= 0, ("GuestSpawnPoint placed on connected side of wall: x=%.1f"):format(mp.X))
  ok(dist(mp.X, mp.Y, 0, 0) >= 80 and dist(mp.X, mp.Y, 0, 0) <= SeatBind.MAX_SPAWN_POINT_DIST, "valid spawn distance")

  local moved = env.game:AlignSeatsToRoomEntrance(env.g.CurrentRun.CurrentRoom)
  eq(moved, 3, "all 3 far seats aligned")
  for s = 2, 4 do
    local p = env.locations[100 + s]
    ok(cellIndex(p.X) <= 0, ("aligned seat %d stayed on left side of wall: x=%.1f"):format(s, p.X))
    ok(not TERRAINS.thin_wall.isBlocked(p.X, p.Y), "aligned seat unblocked")
    ok(dist(p.X, p.Y, 0, 0) >= 75 and dist(p.X, p.Y, 0, 0) <= SeatBind.ENTRANCE_ALIGN_MAX_DIST, "aligned seat tightly beside seat 1")
  end
  for i = 1, 4 do
    for j = i + 1, 4 do
      local pi, pj = env.locations[100 + i], env.locations[100 + j]
      ok(dist(pi.X, pi.Y, pj.X, pj.Y) >= 75, ("aligned pair (%d,%d) separated"):format(i, j))
    end
  end
end)

test("10. Site 3 & 4 (seat_world): SeatWorldTeleport & SeatWorldMove scatter on connected domain and walk A* waypoints", function()
  local wall = function(x, y)
    local gx, gy = cellIndex(x), cellIndex(y)
    -- Vertical thin wall at gx == 1 with open doorway at gy == 4 for A* walk!
    return gx == 1 and gy <= 3 and gy >= -5
  end
  local env = makeMockEnv({
    seats = 4,
    locations = {
      [101] = { X = 0, Y = 0 },
      [102] = { X = CS * 3, Y = 0 },
      [103] = { X = CS * 4, Y = CS },
      [104] = { X = CS * 3, Y = -CS },
      [500] = { X = 0, Y = 0 },
    },
    isBlocked = wall,
  })
  local sctx = SeatContext.new("on")
  sctx.installed = true
  sctx.run = env.g.CurrentRun
  sctx.stock = env.g.CurrentRun.Hero
  sctx.stockSeat = 1
  sctx.seats = env.seatHeroes
  sctx.seatOf = {}
  sctx.online = { [1] = true, [2] = true, [3] = true, [4] = true }
  for seat, h in pairs(env.seatHeroes) do sctx.seatOf[h] = seat end
  env.game.seatContext = sctx
  function env.game:SeatBlockInAll() return true end
  function env.game:SeatBlockEntryName() return "TestEntry" end
  eq(SeatContext.active(sctx), true, "mock SeatContext active")

  local origTp = env.g.Teleport
  env.game:SeatWorldTeleport(origTp, { Id = 101, DestinationId = 500 })
  for s = 2, 4 do
    local p = env.locations[100 + s]
    ok(not wall(p.X, p.Y), ("SeatWorldTeleport seat %d landed unblocked at (%.1f,%.1f)"):format(s, p.X, p.Y))
    ok(dist(p.X, p.Y, 0, 0) >= 85, ("SeatWorldTeleport seat %d separated from seat 1"):format(s))
  end

  env.locations[102] = { X = CS * 3, Y = 0 }
  env.locations[103] = { X = CS * 4, Y = 0 }
  env.locations[104] = { X = CS * 3, Y = CS }
  local movesBefore = #env.moveCalls
  env.game:SeatWorldMove(env.g.MoveHeroToRoomPosition, { DestinationId = 500, SkipInputBlock = true })
  ok(#env.moveCalls > movesBefore + 3, "SeatWorldMove issued A* waypoint legs around wall: calls=" .. (#env.moveCalls - movesBefore))
  for s = 2, 4 do
    local p = env.locations[100 + s]
    local d0 = dist(p.X, p.Y, 0, 0)
    ok(not wall(p.X, p.Y), "SeatWorldMove seat landed unblocked")
    ok(d0 >= 80 and d0 <= RMAX + CS * 0.6, ("SeatWorldMove seat %d arrived at scattered goal (%.1f,%.1f d=%.1f)"):format(s, p.X, p.Y, d0))
  end
  local spawned, destroyed = env.counts()
  eq(spawned, destroyed, "all SeatWorldMove temporary markers destroyed")
end)

test("11. Site 5 & 6 (exit_door GatherAtDoor & flashback FlashbackEnd): obstacle-safe scatter + minimal stub compatibility", function()
  local northWall = function(_, y) return cellIndex(y) <= 0 end
  local env = makeMockEnv({
    seats = 4,
    locations = {
      [101] = { X = -200, Y = 300 },
      [102] = { X = 200, Y = 300 },
      [103] = { X = -100, Y = 500 },
      [104] = { X = 100, Y = 500 },
      [300] = { X = 0, Y = 0 },
    },
    isBlocked = northWall,
  })
  local readback = env.game:GatherAtDoor({ ObjectId = 300 })
  ok(type(readback) == "string" and readback:find("1:", 1, true) and readback:find("4:", 1, true), "readback formatted: " .. tostring(readback))
  for s = 1, 4 do
    local p = env.locations[100 + s]
    ok(not northWall(p.X, p.Y), ("GatherAtDoor seat %d placed in front of north wall (y=%.1f)"):format(s, p.Y))
    ok(dist(p.X, p.Y, 0, 0) <= 260, ("GatherAtDoor seat %d close to door: d=%.1f"):format(s, dist(p.X, p.Y, 0, 0)))
  end
  for i = 1, 4 do
    for j = i + 1, 4 do
      local pi, pj = env.locations[100 + i], env.locations[100 + j]
      ok(dist(pi.X, pi.Y, pj.X, pj.Y) >= 75, ("GatherAtDoor pair (%d,%d) separated"):format(i, j))
    end
  end

  local envWalk = makeMockEnv({
    seats = 2,
    locations = {
      [101] = { X = -120, Y = 200 },
      [102] = { X = 120, Y = 200 },
      [300] = { X = 0, Y = 0 },
    },
    isBlocked = northWall,
    stallMove = true,
  })
  local co = coroutine.create(function()
    return envWalk.game:GatherAtDoor({ ObjectId = 300 })
  end)
  local coOk, rb = coroutine.resume(co)
  ok(coOk and type(rb) == "string", "coroutine GatherAtDoor completed without deadlock")
  ok(#envWalk.moveCalls >= 2, "attempted A* walk first")
  ok(#envWalk.teleportCalls >= 2, "stalled walk fell back cleanly to TeleportAction")
  for s = 1, 2 do
    ok(not northWall(envWalk.locations[100 + s].X, envWalk.locations[100 + s].Y), "fallback landed in front of wall")
  end

  local envFb = makeMockEnv({
    seats = 5,
    locations = {
      [101] = { X = 0, Y = 0 },
      [102] = { X = 400, Y = 400 },
      [103] = { X = 400, Y = 400 },
      [104] = { X = 400, Y = 400 },
      [105] = { X = 400, Y = 400 },
    },
    isBlocked = TERRAINS.alcove.isBlocked,
  })
  envFb.game.flashback = { by = 1, why = "initiator", form = "Chronos", ph = "back", load = 1, hidden = { 2, 3, 4, 5 }, started = 1 }
  envFb.game:FlashbackEnd("back")
  eq(#envFb.teleportCalls, 4, "all 4 hidden watchers teleported back")
  for idx, call in ipairs(envFb.teleportCalls) do
    eq(call.DestinationId, 101, "FlashbackEnd preserves DestinationId=actorHero.ObjectId")
    local p = envFb.locations[101 + idx]
    ok(not TERRAINS.alcove.isBlocked(p.X, p.Y), ("watcher %d landed unblocked in alcove"):format(idx))
  end

  local envMin = makeMockEnv({
    seats = 3,
    locations = {},
    omitGetLocation = true,
    isBlocked = nil,
  })
  envMin.game.flashback = { by = 1, why = "initiator", form = "Chronos", ph = "back", load = 1, hidden = { 2, 3 }, started = 1 }
  envMin.game:FlashbackEnd("back")
  eq(#envMin.teleportCalls, 2, "minimal stub FlashbackEnd succeeded")
  ok(envMin.teleportCalls[1].OffsetX ~= 0 or envMin.teleportCalls[1].OffsetY ~= 0, "minimal stub still scatters with non-zero offset")
end)

-- ---------------------------------------------------------------------------
-- 5. Multi-Level Cache (L1/L2/L3) + LRU + MapLoads Invalidation + Telemetry
-- ---------------------------------------------------------------------------

test("12. 3-level cache (L1 tile probes, L2 domain LRU, L3 scatter LRU), defensive copy, MapLoads reset & SeatNavLine", function()
  local env = makeMockEnv({
    seats = 4,
    locations = {
      [101] = { X = 0, Y = 0 },
      [102] = { X = 64, Y = 0 },
      [103] = { X = 128, Y = 0 },
      [104] = { X = 0, Y = 64 },
      [201] = { X = 64, Y = 0 }, -- adjacent anchor shifted by 1 lattice cell (shares ~80% L1 tiles!)
    },
    isBlocked = TERRAINS.pillars.isBlocked,
  })
  local game = env.game

  -- 1) Cold scatter at anchor 101 -> L1 misses populate room tile cache, L2 miss, L3 miss.
  local r1, d1 = game:SeatNavScatter(101, { 1, 2, 3, 4 }, { minSep = 104 })
  local probesAfterFirst = env.probes()
  eq(d1.cacheHit, "none", "first scatter is cold miss")
  ok(probesAfterFirst > 60, "cold build probed room tiles: " .. probesAfterFirst)

  -- 2) Exact repeat at anchor 101 -> L2 hit + L3 hit, ZERO new engine probes!
  local r2, d2 = game:SeatNavScatter(101, { 1, 2, 3, 4 }, { minSep = 104 })
  eq(d2.cacheHit, "L3", "repeat query hits L3 scatter cache")
  eq(env.probes(), probesAfterFirst, "L3 hit issued ZERO engine IsLocationBlocked calls")
  for i = 1, 4 do
    eq(r2[i].x, r1[i].x, "L3 cached x matches")
    eq(r2[i].y, r1[i].y, "L3 cached y matches")
  end
  -- Mutating returned result table must NOT corrupt L3 cache!
  r2[1].x = 99999
  local r3 = game:SeatNavScatter(101, { 1, 2, 3, 4 }, { minSep = 104 })
  eq(r3[1].x, r1[1].x, "L3 returns defensive copy unaffected by caller mutation")

  -- 3) Adjacent anchor 201 (shifted 64px) -> L2 miss, BUT high L1 tile cache hit rate!
  local probesBeforeAdj = env.probes()
  local _, dAdj = game:SeatNavScatter(201, { 1, 2, 3, 4 }, { minSep = 104 })
  local extraProbes = env.probes() - probesBeforeAdj
  eq(dAdj.cacheHit, "none", "shifted anchor is L2 miss")
  ok(extraProbes < probesAfterFirst * 0.45,
    ("L1 room tile cache avoided most probes on adjacent anchor (%d vs %d)"):format(extraProbes, probesAfterFirst))

  local stats = game:SeatNavStats()
  ok(stats.l1.hits > 50 and stats.l1.hitRate > 0.3, ("L1 hit rate=%.1f%%"):format(stats.l1.hitRate * 100))
  ok(stats.l2.hits >= 2, "L2 hits recorded: " .. stats.l2.hits)
  ok(stats.l3.hits >= 2, "L3 hits recorded: " .. stats.l3.hits)

  -- 4) SeatNavLine matches status contract (including locks=...).
  local line = game:SeatNavLine()
  ok(line:match("^seatNav p50=[%d%.]+ms max=[%d%.]+ms last=[%d%.]+ms flood=[%d%.]+ms sdf=[%d%.]+ms qp=[%d%.]+ms astar=[%d%.]+ms l1=%d+/%d+%(%d+%%%) l2=%d+/%d+%(%d+%%%) l3=%d+/%d+%(%d+%%%) locks=none%(0%)$") ~= nil,
    "SeatNavLine contract: " .. tostring(line))
  print("     " .. line)

  -- 5) MapLoads change clears L1, L2, L3 cleanly (no memory leak across rooms!).
  env.g.SessionState.MapLoads = 2
  game:SeatNavDomain(101)
  local afterReset = game:SeatNavStats()
  eq(afterReset.load, 2, "cache migrated to new MapLoads")
  eq(afterReset.l2.entries, 1, "old L2 entries cleared on MapLoads change")
  eq(afterReset.l3.entries, 0, "old L3 entries cleared on MapLoads change")
end)

-- ---------------------------------------------------------------------------
-- 6. Explicit Cold vs Warm Performance Benchmark (<= 1-2ms Budget)
-- ---------------------------------------------------------------------------

test("13. Performance Benchmark: Cold vs Warm (L2/L3) across N={2,4,8} and 4 terrains within <= 2ms budget", function()
  local benchTerrains = { "open", "corridor1", "thin_wall", "pillars" }
  local benchCounts = { 2, 4, 8 }
  local TRIALS = 9
  local BATCH = 10
  local BATCH_L3 = 100

  print(("     [D123 Cold vs Warm Performance Profile (ms, median of %d x %d-run batches, cellSize=%d maxRadius=%d)]"):format(
    TRIALS, BATCH, CS, RMAX))
  print("     terrain               | N | cells | floodMs | sdfMs  | qpMs   | astarMs | coldTot | warmL2 | warmL3 | minSep")
  print("     ----------------------+---+-------+---------+--------+--------+---------+---------+--------+--------+-------")

  local worstColdP50 = 0
  local worstWarmL3P50 = 0

  for _, key in ipairs(benchTerrains) do
    local t = TERRAINS[key]
    for _, n in ipairs(benchCounts) do
      local locations = { [101] = { X = 0, Y = 0 } }
      local seatList = {}
      local perturbed = {}
      for s = 1, n do
        locations[100 + s] = { X = 0, Y = 0 }
        seatList[s] = s
        perturbed[s] = { id = s, seat = s, x = s * 16, y = 0, fixed = false }
      end
      local env = makeMockEnv({
        seats = n,
        locations = locations,
        isBlocked = t.isBlocked,
      })
      local game = env.game

      local floods, sdfs, qps, astars, coldTotals, warmL2s, warmL3s = {}, {}, {}, {}, {}, {}, {}
      local lastCells, lastMinSep = 0, 0

      for _ = 1, TRIALS do
        -- Batched cold build + scatter (amortizes 1ms OS clock quantization).
        local sumFlood, sumSdf, sumQp = 0, 0, 0
        local lastRes, lastDom
        local t0 = hiResClock()
        for _ = 1, BATCH do
          game:SeatNavResetCache()
          local res, diag, dom = game:SeatNavScatter(101, seatList, { minSep = 104, clock = hiResClock })
          lastCells = diag.domainCells
          lastMinSep = diag.minPairDist
          sumFlood = sumFlood + diag.floodFillMs
          sumSdf = sumSdf + diag.sdfMs
          sumQp = sumQp + diag.qpSolveMs
          lastRes, lastDom = res, dom
        end
        local coldMs = (hiResClock() - t0) * 1000 / BATCH
        floods[#floods + 1] = sumFlood / BATCH
        sdfs[#sdfs + 1] = sumSdf / BATCH
        qps[#qps + 1] = sumQp / BATCH
        coldTotals[#coldTotals + 1] = coldMs

        -- Batched A* path inside solved domain (seed -> farthest scattered goal).
        local farPt = lastRes[n]
        local BATCH_ASTAR = 50
        local tA = hiResClock()
        for _ = 1, BATCH_ASTAR do
          NavScatter.findPath(lastDom, lastDom.seedX, lastDom.seedY, farPt.x, farPt.y)
        end
        astars[#astars + 1] = (hiResClock() - tA) * 1000 / BATCH_ASTAR

        -- Batched Warm L2 hit (domain reused from L2, QP runs via noCache=false on varied actor sig).
        local tL2 = hiResClock()
        for b = 1, BATCH do
          perturbed[1].x = b * 16
          game:SeatNavScatter(101, perturbed, { minSep = 104, clock = hiResClock })
        end
        warmL2s[#warmL2s + 1] = (hiResClock() - tL2) * 1000 / BATCH

        -- Batched Warm L3 hit (exact repeat -> skips Flood-Fill, SDF, AND QP!).
        local tL3 = hiResClock()
        for _ = 1, BATCH_L3 do
          local _, diagL3 = game:SeatNavScatter(101, seatList, { minSep = 104, clock = hiResClock })
          eq(diagL3.cacheHit, "L3", "benchmark warm repeat must hit L3")
        end
        warmL3s[#warmL3s + 1] = (hiResClock() - tL3) * 1000 / BATCH_L3
      end

      local p50Flood = median(floods)
      local p50Sdf = median(sdfs)
      local p50Qp = median(qps)
      local p50Astar = median(astars)
      local p50Cold = median(coldTotals)
      local p50WarmL2 = median(warmL2s)
      local p50WarmL3 = median(warmL3s)

      if p50Cold > worstColdP50 then worstColdP50 = p50Cold end
      if p50WarmL3 > worstWarmL3P50 then worstWarmL3P50 = p50WarmL3 end

      print(("     %-21s | %d | %5d | %7.3f | %6.3f | %6.3f | %7.3f | %7.3f | %6.3f | %6.3f | %6.1f"):format(
        t.name, n, lastCells, p50Flood, p50Sdf, p50Qp, p50Astar, p50Cold, p50WarmL2, p50WarmL3, lastMinSep))

      -- Hard performance budget assertions (<= 2.0ms cold P50, <= 0.25ms warm L3 P50).
      ok(p50Cold <= 2.0, ("%s N=%d cold P50 %.3fms exceeded 2.0ms budget"):format(t.name, n, p50Cold))
      ok(p50WarmL3 <= 0.25, ("%s N=%d warm L3 P50 %.3fms exceeded 0.25ms budget"):format(t.name, n, p50WarmL3))
    end
  end
  print(("     [Summary] worstColdP50=%.3fms (budget <=2.0ms), worstWarmL3P50=%.3fms (budget <=0.25ms)"):format(
    worstColdP50, worstWarmL3P50))
end)

-- ---------------------------------------------------------------------------
-- 7. v0.1.1 Unified seatNav Input Lock, snap2 hud.blk, Phasing & OwnSeat Pause
-- ---------------------------------------------------------------------------

test("14. SeatNavMove locks seatInputBlock(seatNav), zeroes SubmitInput, and 100% releases on arrival/timeout/error/MapLoads", function()
  local env = makeMockEnv({
    seats = 2,
    locations = {
      [101] = { X = 0, Y = 0 },
      [102] = { X = 300, Y = 0 },
    },
    isBlocked = TERRAINS.open.isBlocked,
  })
  local game = env.game
  local pushedFrames = {}
  function game:PushInput(playerId, frame)
    pushedFrames[#pushedFrames + 1] = frame
    return true
  end

  local sawLocked, sawLineLocked, sawStatsLocked, sawZeroed = false, false, false, false
  env.g.MoveHeroToRoomPosition = function(args)
    env.moveCalls[#env.moveCalls + 1] = args
    -- Verify unified SeatInputBlock + SubmitInput neutralization mid-move!
    local blk = game:SeatInputBlock(1)
    if blk and blk.reasons and blk.reasons.seatNav == true and blk.stop == true then
      sawLocked = true
    end
    local navLine = game:SeatNavLine()
    if navLine:find("locks=1(1)", 1, true) then sawLineLocked = true end
    local navStats = game:SeatNavStats()
    if navStats.lockCount == 1 and navStats.lockedSeats[1] == 1 then sawStatsLocked = true end

    local blkLine = game:SeatInputBlockLine()
    ok(blkLine:find("1:seatNav", 1, true) ~= nil, "SeatInputBlockLine shows 1:seatNav: " .. blkLine)

    local okSub = game:SubmitInput(10, 1, { moveX = 1, moveY = -0.5, buttons = 15 })
    eq(okSub, true, "SubmitInput accepted while locked (neutralized)")
    local lastFrame = pushedFrames[#pushedFrames]
    if lastFrame and lastFrame.moveX == 0 and lastFrame.moveY == 0 and lastFrame.buttons == 0 then
      sawZeroed = true
    end

    local dest = env.locations[args.DestinationId]
    if dest then env.locations[args.MoverId] = { X = dest.X, Y = dest.Y } end
  end

  -- 14a. Normal arrival releases lock cleanly.
  local okMove, reason = game:SeatNavMove(1, 160, 0, { timeout = 2.0 })
  eq(okMove, true, "normal move succeeded")
  eq(reason, "arrived")
  eq(sawLocked, true, "SeatInputBlock active during SeatNavMove")
  eq(sawLineLocked, true, "SeatNavLine exposed locks=1(1) during move")
  eq(sawStatsLocked, true, "SeatNavStats exposed lockedSeats={1} during move")
  eq(sawZeroed, true, "SubmitInput zeroed stick and buttons during move")
  ok((game.seatBlockedInputs or 0) >= 1, "seatBlockedInputs incremented")
  eq(game:SeatNavBlocks(1), false, "lock released after normal arrival")
  eq(game:SeatInputBlock(1), nil, "SeatInputBlock nil after normal arrival")

  -- 14b. Timeout fallback releases lock cleanly.
  env.locations[101] = { X = 0, Y = 0 }
  local fakeT = 100.0
  local fakeClock = function() fakeT = fakeT + 0.5; return fakeT end
  env.g.MoveHeroToRoomPosition = function() end
  local okTo, reasonTo = game:SeatNavMove(1, 160, 0, { timeout = 0.2, clock = fakeClock })
  eq(okTo, true, "timeout fell back to TeleportAction")
  ok(tostring(reasonTo):find("teleport:", 1, true) ~= nil, "reason indicates teleport fallback: " .. tostring(reasonTo))
  eq(game:SeatNavBlocks(1), false, "lock released after timeout fallback")

  -- 14c. Unexpected exception inside MoveHeroToRoomPosition / SpawnObstacle releases lock cleanly.
  env.locations[101] = { X = 0, Y = 0 }
  local savedSpawn = env.g.SpawnObstacle
  env.g.SpawnObstacle = function() error("boom_spawn") end
  local okErr, reasonErr = game:SeatNavMove(1, 160, 0, { fallbackTeleport = false })
  env.g.SpawnObstacle = savedSpawn
  eq(okErr, false, "spawn error returns false")
  ok(tostring(reasonErr):find("spawn_marker_failed", 1, true) ~= nil, "spawn error reported: " .. tostring(reasonErr))
  eq(game:SeatNavBlocks(1), false, "lock released after error")

  -- Even an uncaught error in self:location releases lock via pcall-finally!
  local savedLoc = game.location
  game.location = function() error("boom_location") end
  local okBoom, reasonBoom = game:SeatNavMove(1, 160, 0, { fallbackTeleport = false })
  game.location = savedLoc
  eq(okBoom, false, "uncaught body error returned false safely")
  ok(tostring(reasonBoom):find("boom_location", 1, true) ~= nil, "error propagated cleanly")
  eq(game:SeatNavBlocks(1), false, "lock 100% released via finally even on uncaught error")

  -- 14d. MapLoads transition invalidates any active lock so locks NEVER cross rooms.
  env.locations[101] = { X = 0, Y = 0 }
  local sawClearedOnRoomChange = false
  env.g.MoveHeroToRoomPosition = function(args)
    eq(game:SeatNavBlocks(1), true, "locked before room transition")
    env.g.SessionState.MapLoads = env.g.SessionState.MapLoads + 1
    sawClearedOnRoomChange = (game:SeatNavBlocks(1) == false and game:SeatInputBlock(1) == nil)
    local dest = env.locations[args.DestinationId]
    if dest then env.locations[args.MoverId] = { X = dest.X, Y = dest.Y } end
  end
  game:SeatNavMove(1, 160, 0)
  eq(sawClearedOnRoomChange, true, "MapLoads change auto-clears active seatNav lock")
  eq(game:SeatNavBlocks(1), false, "stays unlocked after room change")
end)

test("15. world_view snap2 propagates seatNav into hud[seat].blk during SeatNavMove and clears after", function()
  local WorldView = import("hack/world_view.lua")
  local Messages = import("protocol/messages.lua")
  eq(Messages.validBlockReason("seatNav"), true, "protocol accepts seatNav block reason")

  local env = makeMockEnv({
    seats = 2,
    locations = {
      [101] = { X = 0, Y = 0 },
      [102] = { X = 250, Y = 0 },
    },
    isBlocked = TERRAINS.open.isBlocked,
  })
  local game = env.game
  local actors = {
    room = { id = 1, name = "F_Combat01", exitsUnlocked = false },
    heroes = {
      { playerId = 1, id = 101, kind = "_PlayerUnit", x = 0, y = 0, hp = 100, maxHp = 100, alive = true, facing = 0, displayName = "P1" },
      { playerId = 2, id = 102, kind = "_PlayerUnit", x = 250, y = 0, hp = 100, maxHp = 100, alive = true, facing = 0, displayName = "P2" },
    },
  }
  local snapDuring = nil
  env.g.MoveHeroToRoomPosition = function(args)
    snapDuring = WorldView.snapshot(game, env.g, actors, 10, 2, { 1, 1 })
    local dest = env.locations[args.DestinationId]
    if dest then env.locations[args.MoverId] = { X = dest.X, Y = dest.Y } end
  end

  local okMove = game:SeatNavMove(1, 160, 0)
  eq(okMove, true, "move completed")
  ok(snapDuring ~= nil and type(snapDuring.hud) == "table", "snap2 captured during move")
  eq(Messages.validSnap2(snapDuring, 2), true, "snap2 with seatNav blk passes protocol validation")
  ok(type(snapDuring.hud[1].blk) == "table" and snapDuring.hud[1].blk[1] == "seatNav",
    "hud[1].blk contains seatNav during SeatNavMove")
  eq(snapDuring.hud[1].bmv, nil, "seatNav is a full input lock (bmv nil)")
  eq(snapDuring.hud[2].blk, nil, "uninvolved seat 2 is not locked")

  local snapAfter = WorldView.snapshot(game, env.g, actors, 11, 2, { 1, 1 })
  eq(snapAfter.hud[1].blk, nil, "hud[1].blk cleared immediately after SeatNavMove finishes")
end)

test("16. SeatNavResolveOverlap applies H2TSeatNav phasing during dispersal and preserves H2TInert", function()
  local env = makeMockEnv({
    seats = 2,
    locations = {
      [101] = { X = 0, Y = 0 },
      [102] = { X = 0, Y = 0 }, -- exact coincident spawn overlap!
    },
    isBlocked = TERRAINS.open.isBlocked,
  })
  local game = env.game
  local collideState = { [101] = true, [102] = true }
  env.seatHeroes[1].PhasingFlags = {}
  env.seatHeroes[2].PhasingFlags = { H2TInert = true } -- simulate downed/inert flag from down.lua!
  collideState[102] = false

  env.g.SetUnitProperty = function(args)
    if args.Property == "CollideWithUnits" then
      collideState[args.DestinationId] = args.Value
    end
  end
  env.g.SetPlayerPhasing = function(flag)
    local h = env.g.CurrentRun.Hero
    h.PhasingFlags[flag] = true
    env.g.SetUnitProperty({ DestinationId = h.ObjectId, Property = "CollideWithUnits", Value = false })
  end
  env.g.SetPlayerUnphasing = function(flag)
    local h = env.g.CurrentRun.Hero
    h.PhasingFlags[flag] = nil
    if next(h.PhasingFlags) == nil then
      env.g.SetUnitProperty({ DestinationId = h.ObjectId, Property = "CollideWithUnits", Value = true })
    end
  end
  local sctx = SeatContext.new("on")
  sctx.installed = true
  sctx.run = env.g.CurrentRun
  sctx.stock = env.seatHeroes[1]
  sctx.stockSeat = 1
  sctx.seats = env.seatHeroes
  sctx.seatOf = { [env.seatHeroes[1]] = 1, [env.seatHeroes[2]] = 2 }
  sctx.online = { [1] = true, [2] = true }
  game.seatContext = sctx

  local sawPhasing = { [101] = false, [102] = false }
  env.g.MoveHeroToRoomPosition = function(args)
    local id = args.MoverId
    local h = (id == 101) and env.seatHeroes[1] or env.seatHeroes[2]
    if h.PhasingFlags and h.PhasingFlags.H2TSeatNav == true and collideState[id] == false then
      sawPhasing[id] = true
    end
    local dest = env.locations[args.DestinationId]
    if dest then env.locations[id] = { X = dest.X, Y = dest.Y } end
  end

  local moved, _, diag = game:SeatNavResolveOverlap(101, { 1, 2 }, { async = false, minSep = 104 })
  ok(moved >= 1, "coincident seats dispersed: moved=" .. tostring(moved))
  ok(diag.minPairDist >= 94, "proper scatter separation achieved: " .. tostring(diag.minPairDist))
  ok(sawPhasing[101] or sawPhasing[102], "H2TSeatNav phasing active during overlap dispersal")
  eq(env.seatHeroes[1].PhasingFlags.H2TSeatNav, nil, "seat 1 H2TSeatNav flag cleaned up")
  eq(collideState[101], true, "seat 1 CollideWithUnits restored to true")
  eq(env.seatHeroes[2].PhasingFlags.H2TSeatNav, nil, "seat 2 H2TSeatNav flag cleaned up")
  eq(env.seatHeroes[2].PhasingFlags.H2TInert, true, "seat 2 down.lua H2TInert flag strictly preserved!")
  eq(collideState[102], false, "seat 2 CollideWithUnits stays false while H2TInert is active")
end)

test("17. own_seat pause drives real engine Move/Stop velocity (zero Teleport slide, clean Stop & unlock)", function()
  local Own = import("client/own_seat.lua")
  local own = Own.new({})
  local pos = { x = 100, y = 100 }
  local facing = 180
  local anims, moves, stops, destroyed = {}, {}, {}, {}
  local heroTeleports = 0
  local markers, nextId = {}, 8000
  local g = {
    GetLocation = function() return { X = pos.x, Y = pos.y } end,
    GetAngle = function() return facing end,
    SetAngle = function(args) facing = args.Angle end,
    SetGoalAngle = function(args) facing = args.Angle end,
    SpawnObstacle = function(args)
      nextId = nextId + 1
      markers[nextId] = { x = args.LocationX, y = args.LocationY, alive = true, h2tView = args.H2TView }
      return nextId
    end,
    IdExists = function(args) return markers[args.Id] and markers[args.Id].alive == true or false end,
    Destroy = function(args)
      if markers[args.Id] then markers[args.Id].alive = false end
      destroyed[#destroyed + 1] = args.Id
    end,
    Teleport = function(args)
      if args.Id == 40000 then
        heroTeleports = heroTeleports + 1
        pos.x, pos.y = args.OffsetX, args.OffsetY
      elseif markers[args.Id] then
        markers[args.Id].x, markers[args.Id].y = args.OffsetX, args.OffsetY
      end
    end,
    Move = function(args) moves[#moves + 1] = args end,
    Stop = function(args) stops[#stops + 1] = args.Id end,
    SetAnimation = function(args) anims[#anims + 1] = args.Name end,
    AddInputBlock = function() end,
    RemoveInputBlock = function() end,
  }
  local function mkSnap(tick, x, y, a, blk)
    return {
      tick = tick, time = tick * 0.05,
      room = { name = "F_Opening01", inst = 1 },
      ack = { 1, 1 },
      hud = { { hp = 50, mhp = 50, mp = 100, mmp = 100, blk = blk }, false },
      ents = { { k = "1:1", c = "hero", s = 1, x = x, y = y, a = a } },
    }
  end

  -- Frame 1: authority starts seatNav walk east (+30px) -> engine Move issued, zero hero Teleport, zero SetAnimation hack
  local s1 = mkSnap(10, 130, 100, 0, { "seatNav" })
  Own.frame(own, g, 1.00, s1, 1, 40000, false, nil, nil)
  eq(own.lastAction, "pause")
  eq(own.blocked, true)
  eq(heroTeleports, 0, "no Teleport slide during pause walk")
  eq(#anims, 0, "no SetAnimation hack during pause walk")
  eq(#moves, 1, "engine Move issued toward H2TView marker")
  eq(markers[moves[1].DestinationId].h2tView, true, "marker tagged H2TView")
  eq(own.pauseMoving, true)

  -- Simulate physical velocity advancing hero into deadzone after authority stops at (130, 100)
  pos.x = 125
  Own.frame(own, g, 1.06, mkSnap(11, 130, 100, 0, { "seatNav" }), 1, 40000, false, nil, nil)
  eq(#stops, 1, "engine Stop called when hero enters deadzone")
  eq(own.pauseMoving, nil)
  eq(facing, 0, "facing aligned to authA once settled")

  -- Unlock snapshot clears block and destroys marker
  Own.frame(own, g, 1.12, mkSnap(12, 130, 100, 0, nil), 1, 40000, false, nil, nil)
  eq(own.blocked, nil, "input block cleared after unlock")
  eq(#destroyed, 1, "pause marker destroyed on unlock")
end)

test("19. D125 FlashbackEnd uses three-stage TeleportAction.run (disappear FX + SFX + Teleport + appear FX)", function()
  local env = makeMockEnv({
    seats = 3,
    locations = {
      [101] = { X = 0, Y = 0 },
      [102] = { X = 300, Y = 300 },
      [103] = { X = 300, Y = 300 },
    },
    isBlocked = TERRAINS.open.isBlocked,
  })
  local fxCalls, soundCalls = {}, {}
  env.g.CreateAnimation = function(args) fxCalls[#fxCalls + 1] = args end
  env.g.PlaySound = function(args) soundCalls[#soundCalls + 1] = args end
  env.game.flashback = { by = 1, why = "initiator", form = "Chronos", ph = "back", load = 1, hidden = { 2, 3 }, started = 1 }
  env.game:FlashbackEnd("back")
  eq(#env.teleportCalls, 2, "both hidden watchers teleported back")
  eq(#soundCalls, 2, "TeleportAction played teleport SFX for each returning watcher")
  local starts, ends = 0, 0
  for _, fx in ipairs(fxCalls) do
    if fx.Name == "TeleportDisappear" then starts = starts + 1 end
    if fx.Name == "ThanatosTeleport" then ends = ends + 1 end
  end
  eq(starts, 2, "origin TeleportDisappear VFX played for each watcher")
  eq(ends, 2, "destination ThanatosTeleport VFX played for each watcher")
end)

test("20. D125 testpkg legible_actions & seatnav classification cleanly separate A/B/R commands", function()
  local Legible = assert(loadfile(root .. "/tools/testpkg/legible_actions.lua"))()
  eq(Legible.classify("input 1 1 0"), "legible")
  eq(Legible.classify("seatnav overlap 240 4.0"), "legible")
  eq(Legible.classify("seatnav gather 5.0"), "legible")
  eq(Legible.classify("seatnav gather 5.0 420"), "staging_only", "gather with approachDist>0 is staging_only")
  eq(Legible.classify("seatnav spawnoverlap"), "staging_only")
  eq(Legible.classify("seatnav stage-gather 420"), "staging_only")
  eq(Legible.classify("god all lock"), "staging_only")
  eq(Legible.classify("env kill-all"), "staging_only")
  eq(Legible.classify("teleport 1 100,200"), "staging_only")
  eq(Legible.classify("npc bring 1 NPC_Hecate_01"), "staging_only")
  eq(Legible.classify("seatnav status"), "readback")
  eq(Legible.classify("seatnav actions"), "readback")
  eq(Legible.isCameraSafe("seatnav overlap 240"), true)
  eq(Legible.isCameraSafe("seatnav spawnoverlap"), false)
  eq(Legible.isCameraSafe("env kill-all"), false)
  eq(Legible.isCameraSafe("seatnav status"), true)
end)

test("18. SeatNavMove closed-loop native steering drives A* waypoints while SubmitInput blocks player stick", function()
  local env = makeMockEnv({
    seats = 2,
    locations = {
      [101] = { X = 0, Y = 0 },
      [102] = { X = 400, Y = 0 },
    },
    isBlocked = TERRAINS.open.isBlocked,
  })
  local game = env.game
  local fakeT = 0.0
  local pushed = {}
  local playerInjected = false
  local stopCalled = false
  function game:InputStatus(seat) return "ready" end
  function game:PushInput(playerId, frame)
    pushed[#pushed + 1] = frame
    if playerId == 1 then
      env.locations[101].X = env.locations[101].X + frame.moveX * 40
      env.locations[101].Y = env.locations[101].Y + frame.moveY * 40
    end
    return true
  end
  env.g.Stop = function(args) if args.Id == 101 then stopCalled = true end end
  env.g.wait = function(dt)
    fakeT = fakeT + dt
    if not playerInjected then
      playerInjected = true
      -- Simulate conflicting player stick + Attack button arriving while seatNav owns seat 1!
      local okSub = game:SubmitInput(10, 1, { moveX = -1, moveY = 1, buttons = 15 })
      eq(okSub, true)
      local f = pushed[#pushed]
      ok(f.moveX > 0.5 and f.buttons == 0, "SubmitInput discarded player stick/buttons and preserved seatNav steer")
    end
  end

  local okMove, reason = game:SeatNavMove(1, 160, 0, { timeout = 3.0, clock = function() return fakeT end })
  eq(okMove, true, "closed-loop native steering arrived cleanly: " .. tostring(reason))
  eq(reason, "arrived")
  ok(dist(env.locations[101].X, env.locations[101].Y, 160, 0) <= 32, "hero walked to goal (160,0)")
  eq(playerInjected, true, "conflicting player input tested mid-walk")
  ok((game.seatBlockedInputs or 0) >= 1, "neutralInputs incremented for blocked player packet")
  eq(game:SeatNavBlocks(1), false, "seatNav lock released on arrival")
  eq(game:SeatNavSteer(1), nil, "seatNav steer cleared on arrival")
  eq(stopCalled, true, "Stop called on arrival")
  local lastPushed = pushed[#pushed]
  eq(lastPushed.moveX, 0, "final neutral frame sent on arrival")
  eq(lastPushed.moveY, 0, "final neutral frame sent on arrival")
end)

test("21. D125 SeatNavMove & SeatNavResolveOverlap restore original facing (or faceTargetId) BEFORE releasing seatNav lock", function()
  local env = makeMockEnv({
    seats = 2,
    locations = {
      [101] = { X = 0, Y = 0 },
      [102] = { X = 0, Y = 0 },
      [300] = { X = 200, Y = 0 },
    },
    isBlocked = TERRAINS.open.isBlocked,
  })
  local game = env.game
  local angles = { [101] = 315, [102] = 315 }
  local turnEvents = {}
  local waitsWhileLocked = 0
  env.g.GetAngle = function(args) return angles[args.Id] end
  env.g.SetAngle = function(args)
    local seatForId = args.Id == 101 and 1 or 2
    turnEvents[#turnEvents + 1] = {
      id = args.Id,
      angle = args.Angle,
      dur = args.Duration,
      lockedAtTurn = game:SeatNavBlocks(seatForId),
    }
    angles[args.Id] = args.Angle
  end
  env.g.SetGoalAngle = function(args) angles[args.Id] = args.Angle end
  local origMove = env.g.MoveHeroToRoomPosition
  env.g.MoveHeroToRoomPosition = function(args)
    -- Simulate walking in another direction changing the hero's facing to 135 deg
    angles[args.MoverId] = 135
    return origMove(args)
  end
  env.g.wait = function(_)
    if game:SeatNavBlocks(1) or game:SeatNavBlocks(2) then
      waitsWhileLocked = waitsWhileLocked + 1
    end
  end

  local moved = game:SeatNavResolveOverlap(101, { 1, 2 }, { async = false, minSep = 120, headingJitterDeg = 0 })
  ok(moved >= 1, "coincident heroes dispersed: moved=" .. tostring(moved))
  ok(#turnEvents >= 1, "final facing turn executed")
  for _, ev in ipairs(turnEvents) do
    eq(ev.lockedAtTurn, true, "facing restored BEFORE seatNav lock was released")
    ok(math.abs(ev.angle - 315) <= 0.5, "restored unified original spawn facing 315 deg: " .. tostring(ev.angle))
    ok(math.abs(ev.dur - 0.12) <= 0.01, "smooth turn duration 0.12s: " .. tostring(ev.dur))
  end
  ok(waitsWhileLocked >= 1, "brief wait executed while seatNav lock held so authA syncs to guests")
  ok(math.abs(angles[101] - 315) <= 0.5, "seat 1 final facing restored")
  ok(math.abs(angles[102] - 315) <= 0.5, "seat 2 final facing restored")
  eq(game:SeatNavBlocks(1), false, "seat 1 unlocked after facing restore")
  eq(game:SeatNavBlocks(2), false, "seat 2 unlocked after facing restore")

  -- Explicit faceTargetId (e.g. GatherAtDoor facing door 300 at (200,0) from (0,0) -> angle 0 deg)
  env.locations[101] = { X = 0, Y = 0 }
  angles[101] = 180
  local okFace = game:SeatNavMove(1, 100, 0, { faceTargetId = 300 })
  eq(okFace, true)
  ok(math.abs(angles[101] - 0) <= 1.0, "faceTargetId turned seat 1 toward door 300 (0 deg): " .. tostring(angles[101]))
end)

test("22. D125 160-deg forward cone convex penalty avoids rear directions and degrades cleanly on dead front wall", function()
  -- Open field: desired heading +x (angle 0 deg), half-angle 80 deg (160 deg cone).
  local openDom = NavScatter.buildLocalDomain(0, 0, TERRAINS.open.isBlocked, { cellSize = CS, maxRadius = RMAX })
  local actors = {}
  for i = 1, 4 do actors[i] = { id = i, x = 0, y = 0, fixed = false } end
  local solved = NavScatter.solveScatter(openDom, actors, {
    minSep = 120,
    desiredAngle = 0, -- +x in world frame
    coneHalfAngleDeg = 80,
  })
  local cos80 = math.cos(math.rad(80))
  for i, p in ipairs(solved) do
    local r = math.sqrt(p.x * p.x + p.y * p.y)
    if r > 15 then
      local dot = p.x / r
      ok(dot >= cos80 - 0.05, ("open-field seat %d inside 160-deg forward cone: cos=%.3f at (%.1f,%.1f)"):format(i, dot, p.x, p.y))
    end
  end

  -- Dead front wall: everything x > 0 is blocked while desired heading is +x!
  -- Feasible domain constraint MUST dominate: zero wall clipping, zero NaN, valid separation behind wall.
  local deadFrontWall = function(x, _) return cellIndex(x) >= 1 end
  local wallDom = NavScatter.buildLocalDomain(0, 0, deadFrontWall, { cellSize = CS, maxRadius = RMAX })
  local solvedWall = NavScatter.solveScatter(wallDom, actors, {
    minSep = 110,
    desiredAngle = 0,
    coneHalfAngleDeg = 80,
  })
  for i, p in ipairs(solvedWall) do
    ok(finite(p.x) and finite(p.y), "dead-wall endpoint finite")
    ok(not deadFrontWall(p.x, p.y), ("dead-wall seat %d strictly unblocked: (%.1f,%.1f)"):format(i, p.x, p.y))
  end
  for i = 1, 4 do
    for j = i + 1, 4 do
      ok(dist(solvedWall[i].x, solvedWall[i].y, solvedWall[j].x, solvedWall[j].y) >= 85, "dead-wall seats still separated")
    end
  end
end)

test("23. D125 computeApproachVelocity enforces strict Lyapunov contraction v.u >= 0.65 (zero orbiting) across all angles", function()
  local Aim = import("hack/aim.lua")
  local openDom = NavScatter.buildLocalDomain(0, 0, TERRAINS.open.isBlocked, { cellSize = CS, maxRadius = RMAX })

  -- Sweep every entry angle from 0 to 355 deg (every 5 deg) and multiple distances inside/outside 75px:
  -- HARD INVARIANT: v . u_hat >= 0.65 ALWAYS (never loops or steers away from goal!).
  for deg = 0, 355, 5 do
    for _, dTest in ipairs({ 20, 35, 55, 74, 90 }) do
      local gx, gy = dTest, 0 -- u_hat = (1, 0), stock angle = 0 deg
      local app = NavScatter.computeApproachVelocity(0, 0, gx, gy, deg, {
        domain = openDom,
        approachDist = 75,
      })
      local dot = app.dirX * 1.0 + app.dirY * 0.0
      ok(dot >= 0.65 - 1e-9, ("deg=%d d=%d violated v.u >= 0.65: got %.4f"):format(deg, dTest, dot))
      local rad = math.rad(deg)
      local align = math.cos(rad)
      if align <= 0.35 or dTest > 75 then
        eq(app.curved, false, ("deg=%d d=%d align=%.2f must walk straight (zero orbiting)"):format(deg, dTest, align))
        ok(math.abs(app.dirX - 1.0) < 1e-6 and math.abs(app.dirY) < 1e-6, "direct unit vector")
      end
    end
  end

  -- Closed-loop simulation across same-hemisphere (45 deg, 60 deg) AND wide/rear (90 deg, 135 deg, 180 deg) entries:
  -- distance MUST decrease strictly monotonically on EVERY SINGLE STEP!
  local cases = {
    { label = "45deg",  sx = 0,   sy = 0,   gx = 120, gy = 0,   wantDeg = 315, expectCurved = true },
    { label = "60deg",  sx = 0,   sy = 0,   gx = 120, gy = 0,   wantDeg = 300, expectCurved = true },
    { label = "90deg",  sx = 0,   sy = 0,   gx = 120, gy = 0,   wantDeg = 270, expectCurved = false },
    { label = "135deg", sx = 0,   sy = 80,  gx = 120, gy = 0,   wantDeg = 270, expectCurved = false },
    { label = "180deg", sx = 120, sy = 110, gx = 120, gy = 0,   wantDeg = 270, expectCurved = false },
  }
  for _, c in ipairs(cases) do
    local x, y = c.sx, c.sy
    local prevD = dist(x, y, c.gx, c.gy)
    local lastAng = nil
    local sawCurved = false
    local steps = 0
    while prevD > 16 and steps < 40 do
      steps = steps + 1
      local app = NavScatter.computeApproachVelocity(x, y, c.gx, c.gy, c.wantDeg, {
        domain = openDom,
        approachDist = 75,
      })
      local ux, uy = (c.gx - x) / prevD, (c.gy - y) / prevD
      local dot = app.dirX * ux + app.dirY * uy
      ok(dot >= 0.65 - 1e-9, ("%s step %d violated v.u >= 0.65 (%.4f)"):format(c.label, steps, dot))
      if app.curved then sawCurved = true end
      x = x + app.dirX * 10
      y = y + app.dirY * 10
      local newD = dist(x, y, c.gx, c.gy)
      ok(newD < prevD - 5.0, ("%s step %d did not strictly contract: %.1f -> %.1f"):format(c.label, steps, prevD, newD))
      prevD = newD
      lastAng = Aim.angle(app.dirX, app.dirY)
    end
    ok(prevD <= 18, c.label .. " arrived cleanly at goal: d=" .. tostring(prevD))
    eq(sawCurved, c.expectCurved, c.label .. " curved expectation")
    if c.expectCurved then
      local straightAng = Aim.angle(c.gx - c.sx, c.gy - c.sy)
      ok(Aim.diff(lastAng, c.wantDeg) < Aim.diff(straightAng, c.wantDeg),
        ("%s gentle blend turned closer to desired heading (%.1f -> %.1f vs want %.1f)"):format(c.label, straightAng, lastAng, c.wantDeg))
    end
  end

  -- End-to-end SeatNavMove with closed-loop native steer (same-hemisphere 40 deg):
  -- hero gently curves in the final 75px and arrives already aligned (<25 deg), skipping post-stop SetAngle!
  local env = makeMockEnv({
    seats = 2,
    locations = { [101] = { X = 0, Y = 0 }, [102] = { X = 400, Y = 400 } },
    isBlocked = TERRAINS.open.isBlocked,
  })
  local game = env.game
  local fakeT = 0.0
  local curAngle = 320 -- originally facing 320 deg (40 deg from +x = 0 deg -> align = 0.766 > 0.35)
  local setAngleCalls = 0
  env.g.GetAngle = function() return curAngle end
  env.g.SetAngle = function(args) setAngleCalls = setAngleCalls + 1; curAngle = args.Angle end
  env.g.SetGoalAngle = function(args) curAngle = args.Angle end
  function game:InputStatus() return "ready" end
  function game:PushInput(playerId, frame)
    if playerId == 1 and (frame.moveX ~= 0 or frame.moveY ~= 0) then
      env.locations[101].X = env.locations[101].X + frame.moveX * 14
      env.locations[101].Y = env.locations[101].Y + frame.moveY * 14
      curAngle = Aim.angle(frame.moveX, frame.moveY) or curAngle
    end
    return true
  end
  env.g.wait = function(dt) fakeT = fakeT + dt end

  local okWalk, whyWalk = game:SeatNavMove(1, 130, 0, { timeout = 4.0, clock = function() return fakeT end })
  eq(okWalk, true, "monotonic curved walk arrived: " .. tostring(whyWalk))
  ok(Aim.diff(curAngle, 320) <= 25, "hero arrived naturally facing original 320 deg while walking: cur=" .. tostring(curAngle))
  eq(setAngleCalls, 0, "ZERO post-stop SetAngle spin needed when gentle approach already aligned facing")

  -- Narrow 1-cell horizontal corridor: curved lookahead hits north/south walls -> backtracks cleanly (no wall hit!).
  local corrDom = NavScatter.buildLocalDomain(0, 0, TERRAINS.corridor1.isBlocked, { cellSize = CS, maxRadius = RMAX })
  local appCorr = NavScatter.computeApproachVelocity(0, 0, 70, 0, 320, { domain = corrDom, approachDist = 75 })
  eq(appCorr.curved, false, "1-cell corridor cleanly suppresses wall-clipping curve")
  ok(math.abs(appCorr.dirX - 1.0) < 1e-6 and math.abs(appCorr.dirY) < 1e-6, "1-cell corridor walks straight down corridor")
end)

test("24. D125 configurable scatterConeDeg (default 160) & rotation-invariant scatterHeadingJitterDeg (default +/-20)", function()
  local Aim = import("hack/aim.lua")
  local Config = import("config.lua")
  eq(Config.scatterConeDeg, 160, "config default scatterConeDeg = 160")
  eq(Config.scatterHeadingJitterDeg, 20, "config default scatterHeadingJitterDeg = 20")
  eq(NavScatter.DEFAULT_CONE_DEG, 160)
  eq(NavScatter.DEFAULT_HEADING_JITTER_DEG, 20)

  -- Rotation invariance: delta at baseAngle=0 and baseAngle=300 must be identical!
  local a0, d0 = NavScatter.jitterHeadingAngle(0, 20, 7, 12345, 2)
  local a300, d300 = NavScatter.jitterHeadingAngle(300, 20, 7, 12345, 2)
  ok(math.abs(d0 - d300) < 1e-9, "jitter delta is strictly rotation-invariant across 0 deg and 300 deg")
  ok(Aim.diff(a0, 0) <= 20.0 + 1e-6, "default +/-20 deg bound at 0 deg")
  ok(Aim.diff(a300, 300) <= 20.0 + 1e-6, "default +/-20 deg bound at 300 deg")

  -- Different seats get distinct natural headings (not clone-like identical alignment), deterministic per seed
  local seatAngles = {}
  for seat = 1, 4 do
    local ang, delta = NavScatter.jitterHeadingAngle(315, 20, 3, 9999, seat)
    ok(math.abs(delta) <= 20.0 + 1e-6, "seat " .. seat .. " within +/-20 deg")
    seatAngles[seat] = ang
  end
  ok(math.abs(seatAngles[1] - seatAngles[2]) > 0.1 or math.abs(seatAngles[2] - seatAngles[3]) > 0.1,
    "multi-seat jitter produces distinct natural headings")
  local repeatAng = NavScatter.jitterHeadingAngle(315, 20, 3, 9999, 2)
  eq(repeatAng, seatAngles[2], "jitter is 100% deterministic for same (load, anchor, seat)")

  -- Jitter = 0 disables randomization cleanly; custom override +/-8 deg respected
  local exactAng, exactDelta = NavScatter.jitterHeadingAngle(315, 0, 3, 9999, 2)
  eq(exactAng, 315); eq(exactDelta, 0)
  local _, customDelta = NavScatter.jitterHeadingAngle(315, 8, 3, 9999, 2)
  ok(math.abs(customDelta) <= 8.0 + 1e-6, "custom jitter override +/-8 deg respected")

  -- Custom coneAngleDeg override (tight 90 deg cone => half-angle +/-45 deg)
  local openDom = NavScatter.buildLocalDomain(0, 0, TERRAINS.open.isBlocked, { cellSize = CS, maxRadius = RMAX })
  local solvedTight = NavScatter.solveScatter(openDom, {
    { id = 1, x = 0, y = 0, fixed = false },
    { id = 2, x = 0, y = 0, fixed = false },
  }, { minSep = 110, desiredAngle = 0, coneAngleDeg = 90 })
  local cos45 = math.cos(math.rad(45))
  for i, p in ipairs(solvedTight) do
    local r = math.sqrt(p.x * p.x + p.y * p.y)
    if r > 15 then
      ok(p.x / r >= cos45 - 0.08, ("custom 90-deg cone seat %d within +/-45 deg: cos=%.3f"):format(i, p.x / r))
    end
  end

  -- End-to-end SeatNavResolveOverlap reads config.scatterHeadingJitterDeg (default +/-20 deg)
  local env = makeMockEnv({
    seats = 3,
    locations = { [101] = { X = 0, Y = 0 }, [102] = { X = 0, Y = 0 }, [103] = { X = 0, Y = 0 } },
    isBlocked = TERRAINS.open.isBlocked,
  })
  env.game.config = { scatterConeDeg = 160, scatterHeadingJitterDeg = 20 }
  local curAngles = { [101] = 315, [102] = 315, [103] = 315 }
  env.g.GetAngle = function(args) return curAngles[args.Id] end
  env.g.SetAngle = function(args) curAngles[args.Id] = args.Angle end
  env.g.SetGoalAngle = function(args) curAngles[args.Id] = args.Angle end
  local origMove = env.g.MoveHeroToRoomPosition
  env.g.MoveHeroToRoomPosition = function(args)
    curAngles[args.MoverId] = 135
    return origMove(args)
  end
  local moved = env.game:SeatNavResolveOverlap(101, { 1, 2, 3 }, { async = false, minSep = 120, headingJitterSeed = 42 })
  ok(moved >= 2, "all seats dispersed")
  for id = 101, 103 do
    ok(Aim.diff(curAngles[id], 315) <= 20.5, ("unit %d final heading within +/-20 deg of 315: %.1f"):format(id, curAngles[id]))
  end
  ok(Aim.diff(curAngles[101], curAngles[102]) > 0.1 or Aim.diff(curAngles[102], curAngles[103]) > 0.1,
    "SeatNavResolveOverlap seats do not align robotically identically")
end)

test("25. SeatWorldMove fans teammates into forward 160-deg cone along entrance direction & seat_fields NIL survives hot-reload", function()
  local Aim = import("hack/aim.lua")
  -- 1. SeatWorldMove passes entrance heading + 160-deg cone to SeatNavScatter so door entry fans forward
  local env = makeMockEnv({
    seats = 2,
    locations = { [101] = { X = 0, Y = 0 }, [102] = { X = 0, Y = 0 }, [500] = { X = 200, Y = 0 } },
    isBlocked = TERRAINS.open.isBlocked,
  })
  local sctx = SeatContext.new("on")
  sctx.installed = true
  sctx.run = env.g.CurrentRun
  sctx.stock = env.g.CurrentRun.Hero
  sctx.stockSeat = 1
  sctx.seats = env.seatHeroes
  sctx.seatOf = {}
  sctx.online = { [1] = true, [2] = true }
  for seat, h in pairs(env.seatHeroes) do sctx.seatOf[h] = seat end
  env.game.seatContext = sctx
  function env.game:SeatBlockInAll() return true end
  function env.game:SeatBlockEntryName() return "StartRoomPresentation" end
  local capturedOpts = nil
  local origScatter = env.game.SeatNavScatter
  env.game.SeatNavScatter = function(self, anchor, actors, opts)
    capturedOpts = opts
    return origScatter(self, anchor, actors, opts)
  end
  env.game:SeatWorldMove(env.g.MoveHeroToRoomPosition, { DestinationId = 500, SkipInputBlock = true })
  ok(capturedOpts ~= nil, "SeatWorldMove invoked SeatNavScatter")
  eq(capturedOpts.coneAngleDeg, NavScatter.DEFAULT_CONE_DEG, "SeatWorldMove uses forward 160-deg fan cone")
  ok(capturedOpts.desiredAngle ~= nil and Aim.diff(capturedOpts.desiredAngle, 0) < 1.0,
    "SeatWorldMove derives entrance heading from hero -> DestinationId: " .. tostring(capturedOpts.desiredAngle))
  local p2 = env.locations[102]
  local dx2, dy2 = p2.X - 200, p2.Y
  local r2 = math.sqrt(dx2 * dx2 + dy2 * dy2)
  ok(r2 >= 80, "seat 2 fanned out from HeroEndPoint: r=" .. tostring(r2))
  ok(dx2 / r2 >= math.cos(math.rad(85)), ("seat 2 landed in forward fan cone (cos=%.3f)"):format(dx2 / r2))

  -- 2. seat_fields.lua NIL sentinel survives hot-reload (never leaks a table into MapState.AttachedStormProjectileId)
  local Fields1 = assert(loadfile("src/hack/seat_fields.lua", "t", _G))()
  local Fields2 = assert(loadfile("src/hack/seat_fields.lua", "t", _G))()
  local F = Fields1.new()
  local h1, h2 = { ObjectId = 101 }, { ObjectId = 102 }
  local run = { Hero = h1 }
  local g = { CurrentRun = run, MapState = {}, SessionMapState = {}, SessionState = {} }
  -- Seat 1 -> Seat 2 stores seat 1's nil AttachedStormProjectileId using Fields1's NIL sentinel
  Fields1.switch(F, g, run, h2)
  run.Hero = h2
  -- Simulate hot-reload: Fields2 has a fresh local NIL table, switch back to seat 1
  Fields2.switch(F, g, run, h1)
  eq(g.MapState.AttachedStormProjectileId, nil, "reloaded Fields2 restores nil (not old NIL table) to MapState.AttachedStormProjectileId")
end)

print(("nav_scatter: %d passed, %d failed"):format(passed, failed))
os.exit(failed == 0 and 0 or 1)
