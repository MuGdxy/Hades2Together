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

local NavScatter = import("multiplayer/nav_scatter.lua")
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
  local sctx = SeatContext.new()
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

test("14. SeatNavMove locks seatInputBlock(seatNav), rejects RouteBoundary, and 100% releases on arrival/timeout/error/MapLoads", function()
  local Messages = import("protocol/messages.lua")
  local env = makeMockEnv({
    seats = 2,
    locations = {
      [101] = { X = 0, Y = 0 },
      [102] = { X = 300, Y = 0 },
    },
    isBlocked = TERRAINS.open.isBlocked,
  })
  local game = env.game

  local sawLocked, sawLineLocked, sawStatsLocked, sawRejected = false, false, false, false
  env.g.MoveHeroToRoomPosition = function(args)
    env.moveCalls[#env.moveCalls + 1] = args
    -- Verify unified SeatInputBlock + RouteBoundary rejection mid-move!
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

    local pose = Messages.ePose(Messages.env(1, 1, 1, 1, 10, 0),
      { x = 50, y = -25, z = 0, vx = 100, vy = -50, vz = 0, aimAngle = 0, mode = "walk", ackSnapTick = 0 })
    local okSub, whySub = game:RouteBoundary(1, pose)
    if okSub == false and whySub == "seat_blocked:seatNav" then
      sawRejected = true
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
  eq(sawRejected, true, "RouteBoundary rejected player pose under seatNav lock")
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
  local sctx = SeatContext.new()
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

test("20. D125 kit legible_actions & seatnav classification cleanly separate A/B/R commands", function()
  local Legible = assert(loadfile(root .. "/kit/legible_actions.lua"))()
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

test("18. SeatNavMove drives A* waypoints via MoveHeroToRoomPosition while RouteBoundary blocks player boundaries", function()
  local Messages = import("protocol/messages.lua")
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
  local legs = 0
  local playerInjected = false
  local origMove = env.g.MoveHeroToRoomPosition
  env.g.MoveHeroToRoomPosition = function(args)
    legs = legs + 1
    fakeT = fakeT + 0.1
    if not playerInjected then
      playerInjected = true
      -- Simulate conflicting player pose arriving while seatNav owns seat 1!
      local pose = Messages.ePose(Messages.env(1, 1, 1, 1, 10, 0),
        { x = -40, y = 40, z = 0, vx = -100, vy = 100, vz = 0, aimAngle = 135, mode = "walk", ackSnapTick = 0 })
      local okSub, whySub = game:RouteBoundary(1, pose)
      eq(okSub, false, "RouteBoundary rejected conflicting player pose")
      eq(whySub, "seat_blocked:seatNav")
      eq(game:SeatNavBlocks(1), true, "seatNav lock remains held mid-walk")
    end
    return origMove(args)
  end

  local okMove, reason = game:SeatNavMove(1, 160, 0, { timeout = 3.0, clock = function() return fakeT end })
  eq(okMove, true, "pad-less A* waypoint walk arrived cleanly: " .. tostring(reason))
  eq(reason, "arrived")
  ok(legs >= 1, "MoveHeroToRoomPosition executed at least one leg")
  ok(dist(env.locations[101].X, env.locations[101].Y, 160, 0) <= 32, "hero walked to goal (160,0)")
  eq(playerInjected, true, "conflicting player boundary tested mid-walk")
  ok((game.seatBlockedInputs or 0) >= 1, "seatBlockedInputs incremented for blocked player packet")
  eq(game:SeatNavBlocks(1), false, "seatNav lock released on arrival")
  eq(game:SeatNavSteer(1), nil, "seatNav steer cleared on arrival")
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

local function angleOf(dx, dy)
  if dx == 0 and dy == 0 then return nil end
  return math.deg((math.atan2 or math.atan)(-dy, dx)) % 360
end
local function angleDiff(a, b)
  local d = math.abs((a % 360) - (b % 360))
  return d > 180 and (360 - d) or d
end

test("23. D125 computeApproachVelocity enforces strict Lyapunov contraction v.u >= 0.65 (zero orbiting) across all angles", function()
  local Aim = { angle = angleOf, diff = angleDiff }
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
  local Aim = { angle = angleOf, diff = angleDiff }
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
  local Aim = { angle = angleOf, diff = angleDiff }
  -- 1. SeatWorldMove passes entrance heading + 160-deg cone to SeatNavScatter so door entry fans forward
  local env = makeMockEnv({
    seats = 2,
    locations = { [101] = { X = 0, Y = 0 }, [102] = { X = 0, Y = 0 }, [500] = { X = 200, Y = 0 } },
    isBlocked = TERRAINS.open.isBlocked,
  })
  local sctx = SeatContext.new()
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

test("26. RoomEntrance fan-out without H-17 lock, wall-isolated SyncPostEntranceSeats, cross-room pose guard & windup facing lock", function()
  local WorldView = import("hack/world_view.lua")
  local Adjudicate = import("authority/adjudicate.lua")
  local InputRoute = import("hack/input_route.lua")
  local Messages = import("protocol/messages.lua")
  local Session = import("protocol/session.lua")

  -- (A) StartRoomPresentation scope enables SeatWorldMove fan-out even when SeatBlockInAll() == false
  local env = makeMockEnv({
    seats = 2,
    locations = { [101] = { X = 0, Y = 0 }, [102] = { X = 0, Y = 0 }, [500] = { X = 180, Y = 0 } },
    isBlocked = TERRAINS.open.isBlocked,
  })
  local sctx = SeatContext.new()
  sctx.installed = true
  sctx.run = env.g.CurrentRun
  sctx.stock = env.g.CurrentRun.Hero
  sctx.stockSeat = 1
  sctx.seats = env.seatHeroes
  sctx.seatOf = {}
  sctx.online = { [1] = true, [2] = true }
  for seat, h in pairs(env.seatHeroes) do sctx.seatOf[h] = seat end
  env.game.seatContext = sctx
  function env.game:SeatBlockInAll() return false end

  env.game:EnterRoomEntranceScope(1)
  ok(env.game:InRoomEntranceScope() == true, "InRoomEntranceScope active")
  env.game:SeatWorldMove(env.g.MoveHeroToRoomPosition, { DestinationId = 500, SkipInputBlock = true })
  env.game:EnterRoomEntranceScope(-1)
  ok(env.game:InRoomEntranceScope() == false, "InRoomEntranceScope released")
  ok(dist(env.locations[102].X, env.locations[102].Y, 180, 0) <= 220
    and dist(env.locations[102].X, env.locations[102].Y, 180, 0) >= 75,
    "Seat 2 walked into formation scatter spot during room entrance without H-17 lock")
  local ext2 = WorldView.externalTeleportOf(env.game, 102)
  ok(ext2 ~= nil and math.abs(ext2.x - env.locations[102].X) < 1.5,
    "SeatNavMove records external displacement so Adjudicate never rubber-bands back")

  -- (B) F_Opening01 RoomEntranceMaterialize boundary-wall regression:
  -- Seat 1 blinked 160px (< 220px!) across thin_wall into left arena (x=0), while Seat 2 spawned on right side of wall (x=160)
  local envWall = makeMockEnv({
    seats = 2,
    locations = {
      [101] = { X = 0, Y = 0 },
      [102] = { X = CS * 2, Y = 0 }, -- 128px away (< 220px), but separated by thin_wall at gx==1!
    },
    isBlocked = TERRAINS.thin_wall.isBlocked,
  })
  local movedWall = envWall.game:SyncPostEntranceSeats(envWall.g.CurrentRun.CurrentRoom)
  ok(movedWall >= 1, "SyncPostEntranceSeats rescues wall-isolated seat < 220px away")
  local p2Wall = envWall.locations[102]
  ok(cellIndex(p2Wall.X) <= 0, ("Seat 2 moved across boundary wall into connected arena: x=%.1f"):format(p2Wall.X))
  ok(dist(p2Wall.X, p2Wall.Y, 0, 0) >= 75, "Seat 2 scattered with formation separation from Seat 1")
  ok(WorldView.externalTeleportOf(envWall.game, 101) ~= nil and WorldView.externalTeleportOf(envWall.game, 102) ~= nil,
    "SyncPostEntranceSeats records external displacements for all online seats")

  -- (C) Cross-room awaitingRoomHeroPose guard rejects stale Hub_PreRun E_POSE before guest unit binds
  local adj = Adjudicate.new({ roomInst = 3 })
  local st2 = adj:registerSeat(2, { pose = { x = 2308, y = 4923 }, seatGen = 1, tpEpoch = 0 })
  st2._awaitingRoomHeroPose = true
  local stalePose = Messages.ePose(Messages.env(2, 1, 3, 0, 10, 1.0), {
    x = 2450, y = 5100, z = 0, vx = 0, vy = 0, vz = 0, aimAngle = 0, mode = "walk", ackSnapTick = 0,
  })
  local resStale = adj:handlePose(stalePose, 12)
  eq(resStale.accepted, false, "stale cross-room E_POSE rejected while awaiting new room hero spawn")
  eq(resStale.reason, "awaiting_room_hero_pose")
  eq(st2.pose.x, 2308, "st.pose not overwritten by stale cross-room client coordinates")

  -- (D) Authority RouteBoundary locks facing across weapon windup and clears lock on WeaponBlink
  local clockNow = 10.0
  local facedAngles = {}
  local rGame = {
    session = Session.new("serve", 2),
    clock = function() return clockNow end,
    SeatInputBlock = function() return nil end,
    SeatHero = function(_, s) return s == 1 and { ObjectId = 101 } or nil end,
    location = function() return 500, 500 end,
    FaceUnit = function(_, _, ang) facedAngles[#facedAngles + 1] = ang; return true end,
  }
  Session.join(rGame.session, "S1")
  for k, fn in pairs(InputRoute.methods) do rGame[k] = fn end
  rGame.FaceUnit = function(_, _, ang) facedAngles[#facedAngles + 1] = ang; return true end
  local prevRomGame = rom.game
  rom.game = {
    Teleport = function() return true end,
    Halt = function() return true end,
    FireWeaponFromUnit = function() return true end,
  }
  local okFire = rGame:RouteBoundary(1, Messages.eAtkFire(Messages.env(1, 1, 3, 0, 10, 10.0), {
    actionId = 1, weaponName = "WeaponStaffBall", chargeStage = 0, chargeValue = 0, isPerfectCharge = false,
    origin = { x = 500, y = 500, z = 0 }, aimAngle = 60,
  }))
  eq(okFire, true)
  eq(facedAngles[#facedAngles], 60, "E_ATK_FIRE faces 60 deg")
  clockNow = 10.05 -- 50ms later (inside 220ms windup!)
  rGame:RouteBoundary(1, Messages.ePose(Messages.env(1, 1, 3, 0, 11, 10.05), {
    x = 500, y = 500, z = 0, vx = 0, vy = 0, vz = 0, aimAngle = 210, mode = "idle", ackSnapTick = 0,
  }))
  eq(facedAngles[#facedAngles], 60, "mid-windup E_POSE cannot yank authority hero away from 60 deg fire angle")
  clockNow = 10.08 -- WeaponBlink dash-cancels the lock
  rGame:RouteBoundary(1, Messages.eAtkFire(Messages.env(1, 1, 3, 0, 12, 10.08), {
    actionId = 2, weaponName = "WeaponBlink", chargeStage = 0, chargeValue = 0, isPerfectCharge = false,
    origin = { x = 500, y = 500, z = 0 }, aimAngle = 225,
  }))
  eq(facedAngles[#facedAngles], 225, "WeaponBlink immediately dash-cancels windup facing lock to 225 deg")
  rom.game = prevRomGame
end)

-- ==========================================================================
-- 27. Deterministic Cross-World FireWeaponFromUnit Aiming (rad + AutoLock=false + DestinationId)
--     & HubLocal view.seat -> st.seat Spawn Scatter Near Auto-Doors
-- ==========================================================================
test("27. Deterministic cross-world weapon aiming (radians + AutoLock=false + aimMarker) & Hub_PreRun spawn scatter", function()
  local Own = import("client/own_seat.lua")
  local HubLocal = import("client/hub_local.lua")
  local InputRoute = import("hack/input_route.lua")
  local Messages = import("protocol/messages.lua")
  local Session = import("protocol/session.lua")

  -- (A) Both Authority RouteBoundary and Client Own.driveScriptedLocal pass identical radians,
  --     disable AutoLock across SwapOnFire chains, and bind DestinationId along aimAngle.
  local authFires, authAutoLocks, authMarkers = {}, {}, {}
  local rGame = {
    session = Session.new("serve", 2),
    clock = function() return 20.0 end,
    SeatInputBlock = function() return nil end,
    SeatHero = function(_, s) return s == 2 and { ObjectId = 202 } or nil end,
    location = function() return 1000, 1000 end,
  }
  Session.join(rGame.session, "S1")
  Session.join(rGame.session, "S2")
  for k, fn in pairs(InputRoute.methods) do rGame[k] = fn end
  rGame.FaceUnit = function() return true end
  local prevRomGame = rom.game
  local nextMarkerId = 900
  rom.game = {
    SessionState = { MapLoads = 7 },
    IdExists = function(a) return authMarkers[a.Id] ~= nil end,
    SpawnObstacle = function(a)
      nextMarkerId = nextMarkerId + 1
      authMarkers[nextMarkerId] = { x = a.LocationX, y = a.LocationY, h2t = a.H2TView }
      return nextMarkerId
    end,
    Teleport = function(a)
      if authMarkers[a.Id] then
        authMarkers[a.Id].x, authMarkers[a.Id].y = a.OffsetX, a.OffsetY
      end
      return true
    end,
    SetWeaponProperty = function(a)
      authAutoLocks[a.WeaponName .. ":" .. a.Property] = a.Value
      if a.Property == "AutoLock" then
        authAutoLocks[a.WeaponName] = a.Value
      end
    end,
    GetWeaponDataValue = function(a)
      if a.Property == "SwapOnFire" and a.WeaponName == "WeaponStaffSwing" then return "WeaponStaffSwing2" end
      if a.Property == "SwapOnFire" and a.WeaponName == "WeaponStaffSwing2" then return "WeaponStaffSwing3" end
      return nil
    end,
    FireWeaponFromUnit = function(a)
      authFires[#authFires + 1] = a
      return true
    end,
  }
  local okBall = rGame:RouteBoundary(2, Messages.eAtkFire(Messages.env(2, 1, 3, 0, 15, 20.0), {
    actionId = 5, weaponName = "WeaponStaffBall", chargeStage = 0, chargeValue = 0, isPerfectCharge = false,
    origin = { x = 1000, y = 1000, z = 0 }, aimAngle = 144,
  }))
  eq(okBall, true)
  local af = authFires[#authFires]
  ok(math.abs(af.Angle - math.rad(144)) < 1e-6, "Authority FireWeaponFromUnit receives Angle in radians (math.rad(144))")
  eq(authAutoLocks["WeaponStaffBall"], false, "Authority disables AutoLock on WeaponStaffBall")
  eq(authAutoLocks["WeaponStaffBall:CanUseKeyboardAim"], false, "Authority disables CanUseKeyboardAim on WeaponStaffBall")
  eq(authAutoLocks["WeaponStaffBall:UseTargetAngle"], false, "Authority disables UseTargetAngle cursor override when firing by aimAngle")
  ok(type(af.DestinationId) == "number" and authMarkers[af.DestinationId] ~= nil, "Authority binds H2TView InvisibleTarget DestinationId")
  eq(authMarkers[af.DestinationId].h2t, true)
  local expX = math.floor(1000 + math.cos(math.rad(144)) * 420 + 0.5)
  local expY = math.floor(1000 - math.sin(math.rad(144)) * 420 + 0.5)
  eq(authMarkers[af.DestinationId].x, expX, "Authority aim marker X matches 144 deg ray")
  eq(authMarkers[af.DestinationId].y, expY, "Authority aim marker Y matches 144 deg ray")

  -- Combo chain AutoLock disabling
  rGame:RouteBoundary(2, Messages.eAtkFire(Messages.env(2, 1, 3, 0, 16, 20.3), {
    actionId = 6, weaponName = "WeaponStaffSwing", chargeStage = 0, chargeValue = 0, isPerfectCharge = false,
    origin = { x = 1000, y = 1000, z = 0 }, aimAngle = 45,
  }))
  eq(authAutoLocks["WeaponStaffSwing"], false)
  eq(authAutoLocks["WeaponStaffSwing2"], false)
  eq(authAutoLocks["WeaponStaffSwing3"], false)

  -- Client Own.driveScriptedLocal matches Authority radian angle & marker coordinates 1:1
  local clientFires, clientMarkers, clientAutoLocks = {}, {}, {}
  local cNextId = 700
  local cg = {
    SessionState = { MapLoads = 7 },
    IsInputAllowed = function() return true end,
    GetLocation = function(a)
      if a.Id == 202 then return { X = 1000, Y = 1000 } end
      local m = clientMarkers[a.Id]
      return m and { X = m.x, Y = m.y } or nil
    end,
    IdExists = function(a) return clientMarkers[a.Id] ~= nil end,
    SpawnObstacle = function(a)
      cNextId = cNextId + 1
      clientMarkers[cNextId] = { x = a.LocationX, y = a.LocationY, h2t = a.H2TView }
      return cNextId
    end,
    Teleport = function(a)
      if clientMarkers[a.Id] then
        clientMarkers[a.Id].x, clientMarkers[a.Id].y = a.OffsetX, a.OffsetY
      end
      return true
    end,
    SetAngle = function() end,
    SetGoalAngle = function() end,
    SetWeaponProperty = function(a)
      if a.Property == "AutoLock" then clientAutoLocks[a.WeaponName] = a.Value end
    end,
    FireWeaponFromUnit = function(a)
      clientFires[#clientFires + 1] = a
      return true
    end,
  }
  local own = Own.new()
  own.scriptedDrive = true
  own.scriptedMove = { x = 0, y = 0, aimAngle = 144 }
  own.scriptedFires = { { weaponName = "WeaponStaffBall", aimAngle = 144 } }
  Own.driveScriptedLocal(own, cg, 202, 20.0, { ObjectId = 202 })
  local cf = clientFires[#clientFires]
  ok(math.abs(cf.Angle - math.rad(144)) < 1e-6, "Client FireWeaponFromUnit receives Angle in radians (math.rad(144))")
  eq(clientAutoLocks["WeaponStaffBall"], false, "Client disables AutoLock on WeaponStaffBall")
  eq(clientMarkers[cf.DestinationId].x, expX, "Client aim marker X matches Authority aim marker X 1:1")
  eq(clientMarkers[cf.DestinationId].y, expY, "Client aim marker Y matches Authority aim marker Y 1:1")

  -- (B) HubLocal.frame propagates view.seat -> st.seat and scatters Seat 2 even when an AutoActivate
  --     DeathAreaSwitchRoom door sits 288px behind (2308, 4924) in Hub_PreRun
  local hubHeroX, hubHeroY = 2308, 4924
  local hg = {
    CurrentHubRoom = { Name = "Hub_PreRun" },
    CurrentRun = { Hero = { ObjectId = 55, Weapons = { WeaponStaffSwing = true } }, WeaponsFiredRecord = {} },
    MapState = {
      ActiveObstacles = {
        [420947] = {
          ObjectId = 420947,
          AutoActivate = true,
          OnUsedFunctionName = "DeathAreaSwitchRoom",
          InteractDistance = 250,
          LocationX = 2424,
          LocationY = 4660,
        },
      },
    },
    IsInputAllowed = function() return true end,
    GetLocation = function(a)
      if a.Id == 55 then return { X = hubHeroX, Y = hubHeroY } end
      if a.Id == 420947 then return { X = 2424, Y = 4660 } end
      return nil
    end,
    GetAngle = function() return 315 end,
    IsLocationBlocked = function() return false end,
    Teleport = function(a)
      if a.Id == 55 then hubHeroX, hubHeroY = a.OffsetX, a.OffsetY end
      return true
    end,
  }
  local hubSt = HubLocal.new()
  hubSt.mode = "local"
  hubSt.installedSerial = 1
  local fakeView = {
    seat = 2,
    snaps = { { tick = 1, room = { mode = "local", ld = 1 }, names = { [1] = "星光", [2] = "墨渊" } } },
  }
  HubLocal.frame(hubSt, fakeView, hg, { setMode = function() end }, { installed = true })
  eq(hubSt.seat, 2, "HubLocal.frame propagates view.seat -> st.seat")
  local spawnSep = math.sqrt((hubHeroX - 2308) ^ 2 + (hubHeroY - 4924) ^ 2)
  ok(spawnSep >= 90, ("Seat 2 scattered %.1fpx away from Hub_PreRun origin despite nearby auto-door"):format(spawnSep))
  local doorDistAfter = math.sqrt((hubHeroX - 2424) ^ 2 + (hubHeroY - 4660) ^ 2)
  ok(doorDistAfter >= 280, ("Seat 2 stayed safely outside back auto-door trigger (%.1fpx)"):format(doorDistAfter))

  rom.game = prevRomGame
end)

test("28. RoomEntranceMaterialize off-map vis/alpha/blink fan-out and 20Hz Adjudicate:handlePose sentAt stride", function()
  local Adjudicate = import("authority/adjudicate.lua")
  local Messages = import("protocol/messages.lua")
  local View = import("client/view.lua")

  -- (A) Off-map RoomEntranceMaterialize staging:
  --     1) GuestSpawnPoint & SeatWorldTeleport co-locate on blocked off-map HeroStartPoint instead of scattering deeper into trees
  --     2) SeatWorldAlpha & SeatWorldFireWeapon fan out SetAlpha(0/1) and WeaponBlink across all online seats
  local alphas = {}
  local blinks = {}
  local env = makeMockEnv({
    seats = 2,
    locations = {
      [101] = { X = 5229.5, Y = 8282.0 }, -- off-map HeroStartPoint (x < 5280 is blocked forest)
      [102] = { X = 5350.0, Y = 8400.0 },
      [770] = { X = 5229.5, Y = 8282.0 }, -- room.HeroStartPoint
      [880] = { X = 5328.5, Y = 8381.0 }, -- playable CameraEndPoint inside clearing
    },
    isBlocked = function(x, y) return x < 5280 end,
  })
  local game = env.game
  local rawSetAlpha = function(args)
    alphas[args.Id] = args.Fraction
  end
  local rawFireWeapon = function(args)
    blinks[#blinks + 1] = { id = args.Id, weapon = args.Weapon, dest = args.DestinationId }
    local d = env.locations[args.DestinationId]
    if d and env.locations[args.Id] then
      env.locations[args.Id] = { X = d.X, Y = d.Y }
    end
  end
  env.g.SetAlpha = rawSetAlpha
  env.g.FireWeaponFromUnit = rawFireWeapon
  env.g.CurrentRun.CurrentRoom = { Name = "F_Opening01", EntranceFunctionName = "RoomEntranceMaterialize" }
  local sctx = SeatContext.new()
  sctx.installed = true
  sctx.run = env.g.CurrentRun
  sctx.stock = env.g.CurrentRun.Hero
  sctx.stockSeat = 1
  sctx.seats = env.seatHeroes
  sctx.seatOf = {}
  sctx.online = { [1] = true, [2] = true }
  for seat, h in pairs(env.seatHeroes) do sctx.seatOf[h] = seat end
  game.seatContext = sctx
  function game:SeatBlockInAll() return false end

  game:EnterRoomEntranceScope(1)
  local joining = { seatId = 2, room = env.g.CurrentRun.CurrentRoom, load = env.g.SessionState.MapLoads }
  local stageMarker = game:GuestSpawnPoint(101, joining)
  eq(stageMarker, nil, "GuestSpawnPoint defers spawn (nil) while stockHero is staged on blocked off-map HeroStartPoint")

  game:SeatWorldTeleport(env.g.Teleport, { Id = 101, DestinationId = 770 })
  eq(env.locations[102].X, 5229.5, "SeatWorldTeleport co-locates Seat 2 on blocked staging marker")
  eq(env.locations[102].Y, 8282.0, "SeatWorldTeleport co-locates Seat 2 Y on blocked staging marker")

  game:SeatWorldAlpha(rawSetAlpha, { Id = 101, Fraction = 0, Duration = 0 })
  eq(alphas[101], 0, "Seat 1 hidden during RoomEntranceMaterialize pre-blink")
  eq(alphas[102], 0, "Seat 2 hidden via SeatWorldAlpha fan-out during RoomEntranceMaterialize pre-blink")

  game:SeatWorldFireWeapon(rawFireWeapon, { Id = 101, Weapon = "WeaponBlink", DestinationId = 880 })
  eq(#blinks, 2, "SeatWorldFireWeapon fans out entrance WeaponBlink to both online seats")
  eq(env.locations[102].X, 5328.5, "Seat 2 blinked into playable clearing alongside Seat 1")

  -- Move Seat 2 aside to test GuestSpawnPoint materializing directly inside the playable clearing after blink
  env.locations[102] = { X = 5440.0, Y = 8381.0 }
  local clearMarker = game:GuestSpawnPoint(101, joining)
  ok(type(clearMarker) == "number" and clearMarker > 0, "GuestSpawnPoint spawns marker once stockHero lands in playable clearing")
  local cmx = env.locations[clearMarker] and env.locations[clearMarker].X
  ok(type(cmx) == "number" and cmx >= 5280, "Spawned guest marker is strictly inside playable clearing (not off-map forest)")

  game:SeatWorldAlpha(rawSetAlpha, { Id = 101, Fraction = 1.0, Duration = 0.1 })
  eq(alphas[102], 1.0, "Seat 2 restored to visible via SeatWorldAlpha after blink")
  game:EnterRoomEntranceScope(-1)

  -- (A2) View.update applies snap2 ent.vis = 0 (and hides unmaterialized guest ownHero) & suppresses markers/labels
  local viewAlphas = {}
  local textBoxes = {}
  local vObjs = { [301] = { X = 5229.5, Y = 8282.0 } }
  local nextSpawnId = 900
  local vg = {
    SessionState = { MapLoads = 1 },
    CurrentRun = { Hero = { ObjectId = 301 } },
    MapState = { ActiveObstacles = {} },
    ScreenAnchors = {},
    IdExists = function(a) return vObjs[a.Id] ~= nil end,
    SetAlpha = function(a) viewAlphas[a.Id] = a.Fraction end,
    CreateTextBox = function(a) textBoxes[a.Id] = a.Text end,
    ModifyTextBox = function(a)
      if a.ClearText then textBoxes[a.Id] = nil
      elseif a.Text ~= nil then textBoxes[a.Id] = a.Text end
    end,
    Destroy = function(a)
      if a.Id then textBoxes[a.Id] = nil; vObjs[a.Id] = nil end
      if type(a.Ids) == "table" then
        for _, id in ipairs(a.Ids) do textBoxes[id] = nil; vObjs[id] = nil end
      end
    end,
    SpawnUnit = function(a)
      nextSpawnId = nextSpawnId + 1
      vObjs[nextSpawnId] = { X = a and a.LocationX or 0, Y = a and a.LocationY or 0 }
      return nextSpawnId
    end,
    SpawnObstacle = function(a)
      nextSpawnId = nextSpawnId + 1
      vObjs[nextSpawnId] = { X = a and a.LocationX or 0, Y = a and a.LocationY or 0 }
      return nextSpawnId
    end,
    Teleport = function(a)
      if vObjs[a.Id] then vObjs[a.Id].X, vObjs[a.Id].Y = a.OffsetX or 0, a.OffsetY or 0 end
    end,
    SetAngle = function() end,
    SetGoalAngle = function() end,
    SetAnimation = function() end,
    SetThingProperty = function() end,
    SetUnitProperty = function() end,
    AddToGroup = function() end,
    RemoveFromGroup = function() end,
    UseableOff = function() end,
    SetInvulnerable = function() end,
    Stop = function() end,
    SetScale = function() end,
    SetColor = function() end,
    CreateAnimation = function() end,
    StopAnimation = function() end,
    GetLocation = function(a) return vObjs[a.Id] or { X = 5229.5, Y = 8282.0 } end,
  }
  local vState = View.new()
  local function mkSnap(tick, t, ents)
    return {
      t = "snap2",
      v = 2,
      tick = tick,
      time = t,
      names = { [1] = "星光", [2] = "墨渊" },
      room = { name = "F_Opening01", inst = 1, exits = true, combat = false },
      ack = { 0, 0, 0, 0 },
      hud = { { hp = 100, mhp = 100 }, { hp = 100, mhp = 100 }, false, false },
      ents = ents,
    }
  end
  local hiddenEnts = {
    { k = "1:1", id = 101, c = "hero", s = 1, n = "_PlayerUnit", x = 5229.5, y = 8282.0, a = 0, vis = 0 },
    { k = "1:2", id = 102, c = "hero", s = 2, n = "_PlayerUnit", x = 5229.5, y = 8282.0, a = 0, vis = 0 },
  }
  View.snapshot(vState, mkSnap(10, 1.00, hiddenEnts), 1.00)
  View.snapshot(vState, mkSnap(11, 1.05, hiddenEnts), 1.05)
  View.update(vState, vg, 1.30, 2, 301, "F_Opening01")
  eq(viewAlphas[301], 0, "View.update sets ownHero alpha=0 when snap2 ent.vis == 0")
  local peerPuppet = vState.puppets.byKey["1:1"]
  ok(peerPuppet and viewAlphas[peerPuppet.id] == 0, "View.update sets peer puppet alpha=0 when snap2 ent.vis == 0")
  eq(peerPuppet.labeled, nil, "Peer nameplate suppressed while vis == 0 off-map")
  eq(vState.puppets.ownMarkedName, nil, "Own nameplate/arrow suppressed while vis == 0 off-map")

  -- Also verify when Seat 2 has not materialized yet (only Seat 1 is in ents during pre-blink staging)
  local vStateUnmat = View.new()
  viewAlphas[301] = nil
  local unmatEnts = {
    { k = "1:1", id = 101, c = "hero", s = 1, n = "_PlayerUnit", x = 5229.5, y = 8282.0, a = 0, vis = 0 },
  }
  View.snapshot(vStateUnmat, mkSnap(10, 1.00, unmatEnts), 1.00)
  View.snapshot(vStateUnmat, mkSnap(11, 1.05, unmatEnts), 1.05)
  View.update(vStateUnmat, vg, 1.30, 2, 301, "F_Opening01")
  eq(viewAlphas[301], 0, "View.update hides guest ownHero before Seat 2 materializes in playable clearing")
  eq(vStateUnmat.puppets.ownMarkedName, nil, "Own nameplate/arrow suppressed before Seat 2 materializes")

  -- (B) Adjudicate:handlePose accepts full-speed 540 px/s 20Hz (27px/step) and 2-packet burst via msg.env.sentAt
  --     with ZERO displacement_exceeded rebounds, while still rejecting illegal 400px single-tick teleports
  local adj = Adjudicate.new({ roomInst = 1, isLocationBlocked = function() return false end })
  adj:registerSeat(2, { pose = { x = 5400, y = 8500, z = 0, angle = 0 }, seatGen = 1, tpEpoch = 0 })
  local seq = 0
  local curX = 5400
  local curT = 10.00
  for step = 1, 12 do
    seq = seq + 1
    curX = curX + 27.0 -- 540 px/s * 0.050s = 27.0 px (> old 22.35px 1/60s cap!)
    curT = curT + 0.050
    -- Simulate two packets draining on the same 20Hz Server:step tick on step 6
    local serverTick = (step == 7) and 7 or (step + 1)
    local msg = Messages.ePose(
      Messages.env(2, 1, 1, 0, seq, curT),
      { x = curX, y = 8500, z = 0, vx = 540, vy = 0, vz = 0, aimAngle = 0, mode = "walk", ackSnapTick = 1 }
    )
    local res = adj:handlePose(msg, serverTick)
    eq(res.accepted, true, ("step %d 20Hz 540px/s stride accepted without strobe rebound (got %s/%s)"):format(
      step, tostring(res.accepted), tostring(res.reason)))
  end
  -- Illegal 400px jump in 50ms must still reject & rebound
  seq = seq + 1
  local badMsg = Messages.ePose(
    Messages.env(2, 1, 1, 0, seq, curT + 0.050),
    { x = curX + 400, y = 8500, z = 0, vx = 540, vy = 0, vz = 0, aimAngle = 0, mode = "walk", ackSnapTick = 1 }
  )
  local badRes = adj:handlePose(badMsg, 20)
  eq(badRes.accepted, false, "400px 50ms speedhack jump still rejected with rebound")
  eq(badRes.reason, "displacement_exceeded", "reject reason remains displacement_exceeded")

  -- (D) Play:syncPredictorContext sets own.pendingReboundPose even after Connection already reconciled pred
  local Play = import("client/play.lua")
  local Predictor = import("client/predictor.lua")
  local pred2 = Predictor.new({ seat = 2, seatGen = 1, roomInst = 3, x = 5229.5, y = 8282.0 })
  local rebMsg = Messages.ePose(
    Messages.env(2, 1, 3, 1, 15, 35.0),
    { x = 5456.0, y = 8508.0, z = 0, vx = 0, vy = 0, vz = 0, aimAngle = 315, mode = "idle", ackSnapTick = 12 }
  )
  -- Simulate Connection:onMessage reconciling pred2 first
  local connApplied = pred2:reconcileTeleport(rebMsg, rebMsg.env.tpEpoch)
  eq(connApplied, true, "Connection reconciles predictor on Lane 0 E_POSE rebound")
  local mockPlay = setmetatable({
    seat = 2,
    seatGeneration = 1,
    predictor = pred2,
    own = {},
    view = { lastRebound = rebMsg, lastReboundPred = pred2, snaps = {} },
  }, Play)
  mockPlay:syncPredictorContext({}, { { kind = "rebound", msg = rebMsg } }, {})
  ok(type(mockPlay.own.pendingReboundPose) == "table", "Play:syncPredictorContext sets own.pendingReboundPose after Connection reconcile")
  eq(mockPlay.own.pendingReboundPose.x, 5456.0, "pendingReboundPose.x matches post-entrance scattered X")
  eq(mockPlay.own.pendingReboundPose.y, 8508.0, "pendingReboundPose.y matches post-entrance scattered Y")
  eq(mockPlay.own.pendingReboundPose.roomInst, 3, "pendingReboundPose.roomInst matches roomInst")

  -- (E) Game:HandleInteract normalizes Predictor's generic targetObjectId=1 sentinel to nil (nearest in reach)
  local SeatUse = import("hack/seat_use.lua")
  local capturedSeatUseTarget = "unset"
  local useMock = {
    SeatUse = function(_, _, tgt)
      capturedSeatUseTarget = tgt
      return "share taken"
    end,
  }
  local prevRomG2 = rom.game
  rom.game = { MapState = { ActiveObstacles = {}, OfferedExitDoors = {} }, LootObjects = { [2000280] = { ObjectId = 2000280 } } }
  local genericUseMsg = Messages.eInteract(Messages.env(1, 1, 4, 0, 20, 129.0), {
    opId = 1,
    targetObjectId = 1,
    interactKind = "use",
    heroPos = { x = 7256, y = 8967 },
  })
  local useRes = SeatUse.methods.HandleInteract(useMock, 1, genericUseMsg)
  rom.game = prevRomG2
  eq(useRes, "share taken", "HandleInteract dispatches generic Use (targetObjectId=1) to SeatUse")
  eq(capturedSeatUseTarget, nil, "HandleInteract normalizes sentinel targetObjectId=1 to nil so UseTarget picks nearest reward in reach")
end)

-- ==========================================================================
-- 31. Retail Engine Weapon Cadence / 1-2-3 SwapOnFire Combo / AutoEquip-Once /
--     Room-Agnostic Wall-Clear AiCompanion & Cross-Room Scripted State Purge
-- ==========================================================================
test("31. Retail engine weapon cadence (Cooldown/ClipRegen/CanAttack/1-2-3 SwapOnFire combo), AutoEquip-once & cross-room state purge", function()
  local Play = import("client/play.lua")
  local Predictor = import("client/predictor.lua")
  local Phi = import("input/phi.lua")
  local Own = import("client/own_seat.lua")

  -- (A) 20Hz primary melee spam progresses WeaponStaffSwing -> WeaponStaffSwing2 -> WeaponStaffSwing3
  --     at retail SJSON timing instead of machine-gunning Swing1 every 50ms.
  local pred = Predictor.new({ seat = 1, weaponName = "WeaponStaffSwing", specialWeapon = "WeaponStaffBall" })
  local mockPlay = setmetatable({ predictor = pred }, Play)
  local firedCombo = {}
  for step = 0, 22 do
    local t = 10.0 + step * 0.05
    local rawIntent = Phi.fromCli(nil, { moveX = 0, moveY = 0, tokens = { "attack" }, aimDeg = 35 })
    local gated = mockPlay:gateWeaponActions(rawIntent, t, nil, true)
    if #gated.actions > 0 then
      firedCombo[#firedCombo + 1] = { t = t, wpn = gated.actions[1].weaponName }
    end
  end
  eq(firedCombo[1] and firedCombo[1].wpn, "WeaponStaffSwing", "Combo hit 1 == WeaponStaffSwing")
  eq(firedCombo[2] and firedCombo[2].wpn, "WeaponStaffSwing2", "Combo hit 2 == WeaponStaffSwing2 (SwapOnFire)")
  eq(firedCombo[3] and firedCombo[3].wpn, "WeaponStaffSwing3", "Combo hit 3 == WeaponStaffSwing3 (SwapOnFire)")
  ok(#firedCombo == 3, "20Hz attack spam over 1.1s produces at most 3 combo swings (got " .. tostring(#firedCombo) .. ")")

  -- (B) 20Hz WeaponStaffBall (Special) spam enforces retail 0.10s ChargeTime + 0.70s Cooldown = 0.80s lock
  local mockPlaySpec = setmetatable({ predictor = pred }, Play)
  local firedSpec = {}
  for step = 0, 20 do
    local t = 30.0 + step * 0.05
    local rawIntent = Phi.fromCli(nil, { moveX = 0, moveY = 0, tokens = { "special" }, aimDeg = 90 })
    local gated = mockPlaySpec:gateWeaponActions(rawIntent, t, nil, true)
    if #gated.actions > 0 then
      firedSpec[#firedSpec + 1] = t
    end
  end
  eq(#firedSpec, 2, "20Hz WeaponStaffBall spam over 1.0s fires only twice (0.0s and >=0.80s)")
  ok((firedSpec[2] - firedSpec[1]) >= 0.79, "WeaponStaffBall interval >= 0.80s retail Cooldown+ChargeTime")

  -- (C) Live C++ CanAttack == false blocks non-cancelable primary swing while WeaponCast (IgnoreOwnerAttackDisabled) passes
  local blockedGame = {
    QueryHeroWeaponCadence = function()
      return { canAttack = false, speedMul = 1.0 }
    end,
  }
  local mockPlayLive = setmetatable({ predictor = pred }, Play)
  local gatedBlockedAtk = mockPlayLive:gateWeaponActions(
    Phi.fromCli(nil, { moveX = 0, moveY = 0, tokens = { "attack" }, aimDeg = 0 }),
    50.0, blockedGame, true
  )
  eq(#gatedBlockedAtk.actions, 0, "C++ CanAttack==false blocks non-cancelable primary attack")
  local gatedCast = mockPlayLive:gateWeaponActions(
    Phi.fromCli(nil, { moveX = 0, moveY = 0, tokens = { "cast" }, aimDeg = 0 }),
    50.05, blockedGame, true
  )
  eq(#gatedCast.actions, 1, "WeaponCast (IgnoreOwnerAttackDisabled=true) allowed even when C++ CanAttack==false")

  -- (D) Own.driveScriptedLocal does NOT pass AutoEquip=true when weapon is already in MapState.EquippedWeapons
  local own = Own.new({ diagnostics = false })
  local recordedFireArgs = {}
  local gEquip = {
    SessionState = { MapLoads = 11 },
    MapState = { EquippedWeapons = { WeaponStaffBall = true } },
    IsInputAllowed = function() return true end,
    GetLocation = function() return { X = 400, Y = 400 } end,
    GetAngle = function() return 0 end,
    SetAngle = function() end,
    SetGoalAngle = function() end,
    SpawnObstacle = function() return 888 end,
    IdExists = function() return true end,
    Teleport = function() return true end,
    SetWeaponProperty = function() end,
    FireWeaponFromUnit = function(args) recordedFireArgs[#recordedFireArgs + 1] = args; return true end,
  }
  own.scriptedDrive = true
  own.scriptedMove = { x = 0, y = 0, aimAngle = 45 }
  own.scriptedFires = { { weaponName = "WeaponStaffBall", aimAngle = 45 } }
  Own.driveScriptedLocal(own, gEquip, 101, 60.0, nil)
  eq(#recordedFireArgs, 1, "Own fires equipped WeaponStaffBall")
  eq(recordedFireArgs[1].AutoEquip, nil, "Already-equipped weapon passes AutoEquip=nil so C++ clip/cooldown is never reset")

  -- (E) Room alignment transition in Own.frame purges leftover cross-room scriptedNavGoal/scriptedMove
  own.alignedInst, own.alignments = 2, 2
  own.scriptedNavGoal = { x = 4723, y = 6959, successDist = 62, seq = 9 }
  own.scriptedMove = { x = 1, y = 0, aimAngle = 0 }
  Own.frame(own, gEquip, 61.0, { tick = 10, room = { inst = 3 }, ents = {} }, 1, 101, false, { alignedInst = 3, alignments = 3 }, function() end, nil)
  eq(own.scriptedNavGoal, nil, "Own.frame clears leftover scriptedNavGoal upon room alignment transition")
  eq(own.scriptedMove, nil, "Own.frame clears leftover scriptedMove upon room alignment transition")
end)

test("32. Retail-aligned HeroEndPoint guest spawn, SeatWorldTeleport start-point guard, SeatWorldGoalAngle & Own.frame doorway follow", function()
  local WorldView = import("hack/world_view.lua")
  local Own = import("client/own_seat.lua")

  -- (A) RoomEntranceStandard (HeroStartPoint in an UNBLOCKED pocket at gx=2 outside thin_wall gx=1,
  -- HeroEndPoint inside playable arena at x=0, matching live F_Combat01 (5838.5, 9882) -> (6148.5, 9665.5)):
  -- GuestSpawnPoint anchors on HeroEndPoint from tick 0, SeatWorldTeleport to HeroStartPoint never yanks
  -- Seat 2 back behind the barrier, and SyncPostEntranceSeats keeps Seat 2 inside HeroEndPoint's arena even
  -- before async thread(MoveHeroToRoomPosition) moves stockHero across thin_wall.
  local queuedThreads = {}
  local env = makeMockEnv({
    seats = 2,
    locations = {
      [101] = { X = CS * 2, Y = 0 }, -- stockHero on unblocked outer pocket HeroStartPoint (gx=2)
      [102] = { X = CS * 2, Y = 40 },
      [500] = { X = CS * 2, Y = 0 }, -- HeroStartPoint in unblocked outer pocket (gx=2, outside thin_wall gx=1!)
      [501] = { X = 0, Y = 0 },      -- HeroEndPoint on walkable floor inside arena (gx=0)
    },
    isBlocked = TERRAINS.thin_wall.isBlocked,
  })
  env.g.CurrentRun.CurrentRoom.HeroStartPoint = 500
  env.g.CurrentRun.CurrentRoom.HeroEndPoint = 501

  local joiningState = { seatId = 2, room = env.g.CurrentRun.CurrentRoom, load = 1 }
  local marker = env.game:GuestSpawnPoint(101, joiningState)
  ok(type(marker) == "number" and marker > 0, "GuestSpawnPoint returns valid floor marker when stockHero is on blocked HeroStartPoint")
  local mx, my = env.game:location(marker)
  ok(cellIndex(mx) <= 0, ("GuestSpawnPoint places Seat 2 directly inside playable HeroEndPoint arena (never behind barrier): x=%.1f y=%.1f"):format(mx, my))
  env.locations[102] = { X = mx, Y = my }
  env.game:ReleaseGuestSpawnPoint(joiningState)

  local sctx = SeatContext.new()
  sctx.installed = true
  sctx.run = env.g.CurrentRun
  sctx.stock = env.g.CurrentRun.Hero
  sctx.stockSeat = 1
  sctx.seats = env.seatHeroes
  sctx.seatOf = {}
  sctx.online = { [1] = true, [2] = true }
  for seat, h in pairs(env.seatHeroes) do sctx.seatOf[h] = seat end
  env.game.seatContext = sctx
  function env.game:SeatBlockInAll() return false end

  local rawThread = function(fn, ...)
    local packed = table.pack(...)
    queuedThreads[#queuedThreads + 1] = function()
      return fn(table.unpack(packed, 1, packed.n))
    end
  end
  env.g.thread = function(fn, ...)
    return env.game:SeatWorldThread(rawThread, fn, ...)
  end
  local origTp = env.g.Teleport
  env.g.Teleport = function(args, ...)
    return env.game:SeatWorldTeleport(origTp, args, ...)
  end
  local origMove = env.g.MoveHeroToRoomPosition
  env.g.MoveHeroToRoomPosition = function(args, ...)
    return env.game:SeatWorldMove(origMove, args, ...)
  end
  local goalAngles = {}
  local rawSetGoalAngle = function(args)
    if type(args) == "table" and args.Id then goalAngles[args.Id] = args.Angle end
  end
  env.g.SetGoalAngle = function(args, ...)
    return env.game:SeatWorldGoalAngle(rawSetGoalAngle, args, ...)
  end

  env.g.StartRoomPresentation = function(_run, room)
    -- Like retail StartRoomPresentation:34 + RoomEntranceStandard:347
    env.g.Teleport({ Id = 101, DestinationId = room.HeroStartPoint })
    env.g.SetGoalAngle({ Id = 101, Angle = 180, CompleteAngle = true })
    env.g.thread(env.g.MoveHeroToRoomPosition, {
      DestinationId = room.HeroEndPoint,
      DisableCollision = true,
      SkipInputBlock = true,
    })
  end

  for _, spec in ipairs(env.game:RoomSyncHooks()) do
    if spec[1] == "StartRoomPresentation" then
      spec[2](env.g.StartRoomPresentation, env.g.CurrentRun, env.g.CurrentRun.CurrentRoom)
    end
  end
  ok(cellIndex(env.locations[102].X) <= 0,
    ("SeatWorldTeleport to HeroStartPoint & SyncPostEntranceSeats keep Seat 2 inside playable HeroEndPoint arena: x=%.1f"):format(env.locations[102].X))
  eq(goalAngles[102], 180, "SeatWorldGoalAngle fans out entrance facing to Seat 2")

  while #queuedThreads > 0 do
    local tfn = table.remove(queuedThreads, 1)
    tfn()
  end
  ok(cellIndex(env.locations[101].X) <= 0, "Seat 1 arrived at HeroEndPoint inside playable arena")
  ok(cellIndex(env.locations[102].X) <= 0, "Seat 2 remains inside playable arena on walkable scatter spot")
  local ext1 = WorldView.externalTeleportOf(env.game, 101)
  local ext2 = WorldView.externalTeleportOf(env.game, 102)
  ok(ext1 ~= nil and cellIndex(ext1.x) <= 0, "Seat 1 post-entrance external displacement recorded inside arena")
  ok(ext2 ~= nil and cellIndex(ext2.x) <= 0, "Seat 2 post-entrance external displacement recorded inside arena")

  -- (B) Client Own.frame: pause locomotion disables CollideWithObstacles/CollideWithUnits during authority doorway walk and restores on release
  local propCalls = {}
  local heroPos = { X = 5838, Y = 9882 }
  local gClient = {
    GetLocation = function() return { X = heroPos.X, Y = heroPos.Y } end,
    GetAngle = function() return 35 end,
    IdExists = function() return true end,
    SpawnObstacle = function() return 9001 end,
    Destroy = function() end,
    Teleport = function(args) heroPos.X, heroPos.Y = args.OffsetX or heroPos.X, args.OffsetY or heroPos.Y end,
    Move = function() end,
    Stop = function() end,
    AddInputBlock = function() end,
    RemoveInputBlock = function() end,
    SetUnitProperty = function(args)
      propCalls[#propCalls + 1] = ("%s=%s"):format(tostring(args.Property), tostring(args.Value))
    end,
  }
  local own = Own.new({})
  Own.frame(own, gClient, 10.0, {
    tick = 1,
    room = { inst = 4, name = "F_Combat01" },
    ents = { { k = "4:1", c = "hero", s = 1, x = 5880, y = 9850, a = 35 } },
    hud = { [1] = { hp = 30, mhp = 30, blk = { "input" } } },
  }, 1, 101, false, { alignedInst = 4, alignments = 1 }, function() end, nil)
  ok(propCalls[1] == "CollideWithObstacles=false" and propCalls[2] == "CollideWithUnits=false",
    "Own.frame disables obstacle/unit collision while driving paused hero across doorway barrier")

  heroPos.X, heroPos.Y = 6141, 9670
  Own.frame(own, gClient, 10.8, {
    tick = 25,
    room = { inst = 4, name = "F_Combat01" },
    ents = { { k = "4:1", c = "hero", s = 1, x = 6141, y = 9670, a = 35 } },
    hud = { [1] = { hp = 30, mhp = 30 } },
  }, 1, 101, false, { alignedInst = 4, alignments = 1 }, function() end, nil)
  ok(propCalls[#propCalls - 1] == "CollideWithObstacles=true" and propCalls[#propCalls] == "CollideWithUnits=true",
    "Own.frame restores CollideWithObstacles=true & CollideWithUnits=true as soon as authority entrance block ends")

  -- (C) Dash-strike cancel (WeaponBlink + E_ATK_LOCOMOTION_END canceled=true) and WeaponStaffBall SelfVelocity
  --     recoil (-38px in 1 tick) must both be accepted by Adjudicate:handlePose with 0 rebounds
  local Adjudicate = import("authority/adjudicate.lua")
  local Messages = import("protocol/messages.lua")
  local SjsonLoader = import("core/sjson_loader.lua")
  local adjCombat = Adjudicate.new({
    roomInst = 4,
    sjson = SjsonLoader.new(),
    isLocationBlocked = function() return false end,
  })
  adjCombat:registerSeat(1, { pose = { x = 6000, y = 9000, z = 0, angle = 0 }, seatGen = 1, tpEpoch = 0 })
  adjCombat:registerSeat(2, { pose = { x = 6400, y = 9200, z = 0, angle = 180 }, seatGen = 1, tpEpoch = 0 })

  -- Seat 1 fires WeaponBlink, dash-cancels into WeaponStaffDash, and C++ finishes 130px blink stride with mode="idle"
  local fBlink = adjCombat:handleAtkFire(
    Messages.eAtkFire(Messages.env(1, 1, 4, 0, 1, 20.00), { actionId = 1, weaponName = "WeaponBlink", aimAngle = 0 }),
    100
  )
  eq(fBlink.accepted, true, "WeaponBlink fire accepted")
  adjCombat:handleAtkLocomotionEnd(
    Messages.eAtkLocomotionEnd(Messages.env(1, 1, 4, 0, 2, 20.05), { actionId = 1, weaponName = "WeaponBlink", canceled = true }),
    103
  )
  local pDashStrike = adjCombat:handlePose(
    Messages.ePose(Messages.env(1, 1, 4, 0, 3, 20.12), {
      x = 6130, y = 9000, z = 0, vx = 0, vy = 0, vz = 0, aimAngle = 0, mode = "idle", ackSnapTick = 100,
    }),
    107
  )
  eq(pDashStrike.accepted, true, "post-dash-strike C++ blink tail accepted without rebound")

  -- Seat 2 fires WeaponStaffBall (hasSelfVelocity=true) and recoils -38px in 1 authority tick (16.7ms)
  adjCombat:handlePose(
    Messages.ePose(Messages.env(2, 1, 4, 0, 1, 30.00), {
      x = 6400, y = 9200, z = 0, vx = 0, vy = 0, vz = 0, aimAngle = 180, mode = "idle", ackSnapTick = 100,
    }),
    200
  )
  local fBall = adjCombat:handleAtkFire(
    Messages.eAtkFire(Messages.env(2, 1, 4, 0, 2, 30.01), { actionId = 10, weaponName = "WeaponStaffBall", aimAngle = 180 }),
    201
  )
  eq(fBall.accepted, true, "WeaponStaffBall fire accepted")
  local pRecoil = adjCombat:handlePose(
    Messages.ePose(Messages.env(2, 1, 4, 0, 3, 30.02), {
      x = 6438, y = 9200, z = 0, vx = 0, vy = 0, vz = 0, aimAngle = 180, mode = "idle", ackSnapTick = 200,
    }),
    202
  )
  eq(pRecoil.accepted, true, "WeaponStaffBall 38px 1-tick SelfVelocity recoil accepted without rebound")
  eq(adjCombat.stats.rebounds, 0, "zero rebounds across dash-strike cancel and SelfVelocity recoil")
end)

test("33. Co-op LeaveRoom exit walk without premature guest destruction, nil-room Lane 1 suppression & sticky ownVis non-flashback", function()
  local View = import("client/view.lua")
  local Server = import("authority/server.lua")
  local Messages = import("protocol/messages.lua")
  local Session = import("protocol/session.lua")

  -- (A) room.Leaving == true keeps Game:SeatWorld() alive, engages room_barrier LeaveRoom input block on all seats,
  --     and drives secondary seats directly through exit DestinationId (collision-free, zero SeatNavScatter).
  local env = makeMockEnv({
    seats = 2,
    locations = {
      [101] = { X = 7710, Y = 8520 },
      [102] = { X = 7775, Y = 8590 },
      [601] = { X = 7744.5, Y = 8559 }, -- exit door ObjectId
      [602] = { X = 7960, Y = 8760 },   -- heroExitPointId beyond doorway
    },
    isBlocked = TERRAINS.open.isBlocked,
  })
  local sctx = SeatContext.new()
  sctx.installed = true
  sctx.run = env.g.CurrentRun
  sctx.stock = env.g.CurrentRun.Hero
  sctx.stockSeat = 1
  sctx.seats = env.seatHeroes
  sctx.seatOf = {}
  sctx.online = { [1] = true, [2] = true }
  for seat, h in pairs(env.seatHeroes) do sctx.seatOf[h] = seat end
  env.game.seatContext = sctx
  env.g.CurrentRun.CurrentRoom.Leaving = true

  local swRoom, swHero, swLoad = env.game:SeatWorld()
  ok(swRoom == env.g.CurrentRun.CurrentRoom and swHero ~= nil and swLoad ~= nil,
    "Game:SeatWorld() stays active while room.Leaving == true so guest unit walks out through exit portal")
  local blk2 = env.game:SeatInputBlock(2)
  ok(type(blk2) == "table" and blk2.stop == true and blk2.reasons and blk2.reasons.LeaveRoom == true,
    "Game:SeatInputBlock(2) engages LeaveRoom room_barrier lock as soon as room.Leaving == true")

  local scatterCalls = 0
  local origScatter = env.game.SeatNavScatter
  env.game.SeatNavScatter = function(self, ...)
    scatterCalls = scatterCalls + 1
    return origScatter(self, ...)
  end
  local propLog, guestExitMoves = {}, {}
  env.g.SetUnitProperty = function(args)
    propLog[#propLog + 1] = ("%s:%s=%s"):format(tostring(args.DestinationId), tostring(args.Property), tostring(args.Value))
  end
  env.g.Move = function(args)
    if args.Id == 102 then
      guestExitMoves[#guestExitMoves + 1] = args
      local d = env.locations[args.DestinationId]
      if d then env.locations[102] = { X = d.X, Y = d.Y } end
    end
  end

  env.game:SeatWorldMove(env.g.MoveHeroToRoomPosition, { DestinationId = 601, DisableCollision = true, UseDefaultSpeed = true })
  env.game:SeatWorldMove(env.g.MoveHeroToRoomPosition, { DestinationId = 602, DisableCollision = true, UseDefaultSpeed = true })
  eq(scatterCalls, 0, "SeatWorldMove never runs SeatNavScatter back into old room when room.Leaving == true")
  eq(#guestExitMoves, 2, "SeatWorldMove drives Seat 2 smoothly through door -> heroExitPoint")
  eq(guestExitMoves[1].DestinationId, 601)
  eq(guestExitMoves[1].ContinueToGoal, true)
  eq(guestExitMoves[2].DestinationId, 602)
  ok(propLog[1] == "102:CollideWithObstacles=false" and propLog[2] == "102:CollideWithUnits=false",
    "SeatWorldMove disables obstacle & unit collision on Seat 2 during co-op exit walk")

  -- (B) View.update sticky ownVis == 0 within the same room.inst prevents 0 -> 1 flashback even if anyHeroEnt drops to false
  local alphaLog = {}
  local vg = {
    SessionState = { MapLoads = 2 },
    CurrentRun = { Hero = { ObjectId = 302 } },
    MapState = { ActiveObstacles = {} },
    ScreenAnchors = {},
    IdExists = function() return true end,
    SetAlpha = function(a) alphaLog[a.Id] = a.Fraction end,
    CreateTextBox = function() end,
    ModifyTextBox = function() end,
    Destroy = function() end,
    SpawnUnit = function() return 910 end,
    SpawnObstacle = function() return 911 end,
    Teleport = function() end,
    SetAngle = function() end,
    SetGoalAngle = function() end,
    SetAnimation = function() end,
    SetThingProperty = function() end,
    SetUnitProperty = function() end,
    AddToGroup = function() end,
    RemoveFromGroup = function() end,
    UseableOff = function() end,
    SetInvulnerable = function() end,
    Stop = function() end,
    SetScale = function() end,
    SetColor = function() end,
    CreateAnimation = function() end,
    StopAnimation = function() end,
    GetLocation = function() return { X = 7744.5, Y = 8559 } end,
  }
  local function mkDoorSnap(tick, t, inst, roomName, ents)
    return {
      t = "snap2", v = 2, tick = tick, time = t,
      names = { [1] = "星光", [2] = "墨渊" },
      room = { name = roomName, inst = inst, exits = true, combat = false },
      ack = { 0, 0, 0, 0 },
      hud = { { hp = 30, mhp = 30 }, { hp = 30, mhp = 30 }, false, false },
      ents = ents,
    }
  end
  local vDoor = View.new()
  local sOnlySeat1 = { { k = "3:1", id = 101, c = "hero", s = 1, n = "_PlayerUnit", x = 7800, y = 8600, a = 45 } }
  View.snapshot(vDoor, mkDoorSnap(50, 5.00, 3, "F_Opening01", sOnlySeat1), 5.00)
  View.snapshot(vDoor, mkDoorSnap(51, 5.05, 3, "F_Opening01", sOnlySeat1), 5.05)
  View.update(vDoor, vg, 5.10, 2, 302, "F_Opening01")
  eq(alphaLog[302], 0, "Seat 2 hidden once absent from F_Opening01 ents")

  -- Even if an empty-ents snapshot arrives for room inst=3, ownVis stays 0.0 (zero flashback!)
  View.snapshot(vDoor, mkDoorSnap(52, 5.10, 3, "F_Opening01", {}), 5.10)
  View.snapshot(vDoor, mkDoorSnap(53, 5.15, 3, "F_Opening01", {}), 5.15)
  View.update(vDoor, vg, 5.20, 2, 302, "F_Opening01")
  eq(alphaLog[302], 0, "Seat 2 never flashes back visible at F_Opening01 doorway when ents becomes empty")

  -- Entering new room inst=4 with Seat 2 present immediately restores visibility to 1.0
  local sBothCombat = {
    { k = "4:1", id = 101, c = "hero", s = 1, n = "_PlayerUnit", x = 6148, y = 9665, a = 135 },
    { k = "4:2", id = 102, c = "hero", s = 2, n = "_PlayerUnit", x = 6220, y = 9710, a = 135 },
  }
  View.snapshot(vDoor, mkDoorSnap(54, 5.25, 4, "F_Combat01", sBothCombat), 5.25)
  View.snapshot(vDoor, mkDoorSnap(55, 5.30, 4, "F_Combat01", sBothCombat), 5.30)
  View.update(vDoor, vg, 5.35, 2, 302, "F_Combat01")
  eq(alphaLog[302], 1, "Seat 2 immediately visible in F_Combat01 (inst=4)")

  -- (C) Server:sendView never emits forged TAG_LANE1 packets during LoadMap when snap.room == nil (curRoomInst == nil)
  local encodedKinds = {}
  local srv = setmetatable({
    tick = 100,
    lastRoomInst = 3,
    ownBoons = {},
    ownGrants = {},
    netStats = { bytesOut = 0, msgsOut = 0, byKind = {}, byLane = {} },
  }, Server)
  local peer = {
    id = "p2",
    playerId = 2,
    view = Messages.VIEW,
    binSyncedInst = 3,
    binSyncedMetaVer = 1,
    needsKeyframe = false,
    stream = {
      send = function() return true end,
      sendEncoded = function(_, kind, _bytes)
        encodedKinds[#encodedKinds + 1] = kind
        return true
      end,
    },
  }
  -- Simulate LoadMap room-less view tick: snap.room == nil, roomMeta == nil, even though srv.lastRoomInst == 3
  srv:sendView(peer, {
    tick = 100,
    snap = { t = "snap2", v = 2, tick = 100, room = nil, ents = {}, ack = { 0, 0, 0, 0 } },
    roomMeta = nil,
    binMetaVersion = 1,
    binEvents = {},
  }, 10.0)
  for _, k in ipairs(encodedKinds) do
    ok(k ~= "lane1_snap" and k ~= "snap2_sync", "Server:sendView emitted zero forged snapshot packets during nil-room LoadMap (got " .. tostring(k) .. ")")
  end
end)

print(("nav_scatter: %d passed, %d failed"):format(passed, failed))
os.exit(failed == 0 and 0 or 1)
