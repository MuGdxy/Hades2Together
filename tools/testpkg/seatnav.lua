-- Test package (D029; installed as test/seatnav.lua, never part of the release
-- mod): deterministic authority console triggers for live D123/D125 SeatNav
-- verification & recording (spawn overlap -> locked A* scatter -> proper scatter).
--   [staging_only] seatnav spawnoverlap             place all online heroes at original room spawn point (0px overlap)
--   [staging_only] seatnav stage-gather [dist]      place overlapping heroes `dist` px from exit door (pre-record only)
--   [legible]      seatnav overlap [minSep] [to]    invoke Game:SeatNavResolveOverlap (async locked A* scatter)
--   [legible]      seatnav gather [timeout] [dist]  invoke Game:GatherAtDoor in a coroutine with allowWalk=true (dist>0 is staging_only)
--   [readback]     seatnav status                   report SeatNavLine, SeatInputBlockLine, hero positions & pair dist
--   [readback]     seatnav actions [class]          list D125/D126 Canonical Action Basis classes (legible | staging_only | readback)
--   [readback]     seatnav invariant                evaluate CanonicalInvariant.check(I) on authority state

local Phi = import("input/phi.lua")
local Session = import("protocol/session.lua")
local TeleportAction = import("hack/teleport_action.lua")
local Legible = import("test/legible_actions.lua")
local CanonicalInvariant = import("test/canonical_invariant.lua")

local function unitFacing(g, id)
  if type(g) ~= "table" or type(id) ~= "number" or type(g.GetAngle) ~= "function" then return nil end
  local ok, a = pcall(g.GetAngle, { Id = id })
  if ok and type(a) == "number" and a == a then return a % 360 end
  return nil
end

local function faceUnit(g, id, angle)
  if type(g) ~= "table" or type(id) ~= "number" or type(angle) ~= "number" or angle ~= angle then return false end
  local a = angle % 360
  if type(g.SetAngle) == "function" then pcall(g.SetAngle, { Id = id, Angle = a, Duration = 0 }) end
  if type(g.SetGoalAngle) == "function" then pcall(g.SetGoalAngle, { Id = id, Angle = a, Duration = 0 }) end
  return true
end

local SeatNavCmd = {
  CLASSIFICATION = {
    spawnoverlap = "staging_only",
    ["stage-gather"] = "staging_only",
    overlap = "legible",
    gather = "legible",
    status = "readback",
    actions = "readback",
    invariant = "readback",
  },
}

local function reqTail(words)
  local last = words[#words]
  local req = type(last) == "string" and last:match("^req=([%w_%-]+)$")
  local clean = {}
  for i = 1, req and #words - 1 or #words do clean[i] = words[i] end
  return clean, req and (" req=" .. req) or ""
end

local function heroPositions(game)
  local seats = game:OnlineSeats()
  local out = {}
  for _, s in ipairs(seats) do
    local id = game:BindHero(s)
    if id then
      local x, y = game:location(id)
      if type(x) == "number" and type(y) == "number" then
        out[#out + 1] = { seat = s, id = id, x = x, y = y }
      end
    end
  end
  return out
end

local function minPairDist(list)
  if #list < 2 then return -1 end
  local best = math.huge
  for i = 1, #list do
    for j = i + 1, #list do
      local dx, dy = list[i].x - list[j].x, list[i].y - list[j].y
      local d = math.sqrt(dx * dx + dy * dy)
      if d < best then best = d end
    end
  end
  return best
end

function SeatNavCmd.cmd(_, words, handlers)
  local clean, tail = reqTail(words)
  local game = handlers and handlers.game
  if not game or not game.session or not Session.isAuthority(game.session) then
    return "ERR seatnav requires local authority" .. tail
  end
  local g = rom and rom.game
  if type(g) ~= "table" then return "ERR seatnav game unavailable" .. tail end
  local sub = clean[2] or "status"

  if sub == "spawnoverlap" then
    local room = game:ActiveRoom(g)
    local anchorId = (type(room) == "table" and (room.HeroEndPoint or room.HeroStartPoint)) or nil
    local ax, ay
    if type(anchorId) == "number" and anchorId > 0 then
      ax, ay = game:location(anchorId)
    end
    local pos = heroPositions(game)
    if (type(ax) ~= "number" or type(ay) ~= "number") and pos[1] then
      anchorId, ax, ay = pos[1].id, pos[1].x, pos[1].y
    end
    if type(ax) ~= "number" or type(ay) ~= "number" then
      return "ERR seatnav no_spawn_anchor" .. tail
    end
    local origAngle = pos[1] and unitFacing(g, pos[1].id) or nil
    local moved = 0
    for _, h in ipairs(pos) do
      local ok = TeleportAction.run(g, h.id, { OffsetX = math.floor(ax + 0.5), OffsetY = math.floor(ay + 0.5) })
      if ok then moved = moved + 1 end
      if origAngle ~= nil then
        faceUnit(g, h.id, origAngle)
      end
    end
    local after = heroPositions(game)
    return ("OK seatnav spawnoverlap anchor=%s x=%.1f y=%.1f origAngle=%s moved=%d pairDist=%.1f%s"):format(
      tostring(anchorId or "none"), ax, ay, origAngle and ("%.1f"):format(origAngle) or "none", moved, minPairDist(after), tail)

  elseif sub == "overlap" then
    local minSep = tonumber(clean[3]) or 140
    local timeout = tonumber(clean[4]) or 4.0
    local pos = heroPositions(game)
    if #pos < 2 then return "ERR seatnav need_2_heroes" .. tail end
    local anchor = { id = pos[1].id, x = pos[1].x, y = pos[1].y }
    local seats = {}
    for _, h in ipairs(pos) do seats[#seats + 1] = h.seat end
    local moved, results, diag = game:SeatNavResolveOverlap(anchor, seats, {
      async = true,
      minSep = minSep,
      timeout = timeout,
      maxRadius = math.max(320, minSep * 2),
      force = true,
    })
    local st = game:SeatNavStats()
    local locked = {}
    for _, s in ipairs(st.lockedSeats or {}) do locked[#locked + 1] = tostring(s) end
    local tParts = {}
    for _, r in ipairs(type(results) == "table" and results or {}) do
      tParts[#tParts + 1] = ("%s:%.1f,%.1f"):format(tostring(r.seat or r.id), r.x or 0, r.y or 0)
    end
    local origAng = diag and diag.sharedOrigAngle
    local hx, hy
    if origAng then hx, hy = Phi.vectorFromAngle(origAng) end
    return ("OK seatnav overlap moved=%d targetMinSep=%.1f origAngle=%s heading=%s targets=%s locked=%s%s"):format(
      moved or 0, diag and diag.minPairDist or 0,
      origAng and ("%.1f"):format(origAng) or "none",
      (hx and hy) and ("%.3f,%.3f"):format(hx, hy) or "none",
      #tParts > 0 and table.concat(tParts, ";") or "none",
      #locked > 0 and table.concat(locked, ",") or "none", tail)

  elseif sub == "gather" then
    local timeout = tonumber(clean[3]) or 4.5
    local approachDist = tonumber(clean[4]) or 0
    local doors = type(g.MapState) == "table" and g.MapState.OfferedExitDoors or nil
    local door
    if type(doors) == "table" then
      local ids = {}
      for id, d in pairs(doors) do
        if type(d) == "table" and d.ObjectId == id then ids[#ids + 1] = id end
      end
      table.sort(ids)
      for _, id in ipairs(ids) do
        local cand = doors[id]
        if cand.ReadyToUse then door = cand; break end
      end
      if not door and ids[1] then door = doors[ids[1]] end
    end
    if not door then return "ERR seatnav no_exit_door" .. tail end
    local dx, dy = game:location(door.ObjectId)
    if type(g.thread) ~= "function" then return "ERR seatnav no_thread" .. tail end
    -- Optional approachDist: place overlapping heroes at a clear walkable spot
    -- `approachDist` px from the door first so GatherAtDoor visibly walks them.
    if approachDist > 0 and type(dx) == "number" and type(dy) == "number" then
      local dom = game:SeatNavDomain(door.ObjectId, { maxRadius = math.max(420, approachDist + 160), maxCells = 240 })
      local bestCell, bestErr = nil, math.huge
      for _, c in ipairs(dom and dom.cells or {}) do
        local cd = math.sqrt((c.x - dx) ^ 2 + (c.y - dy) ^ 2)
        local err = math.abs(cd - approachDist) - (c.clearancePx or 0) * 0.15
        if cd >= approachDist * 0.65 and err < bestErr then
          bestErr, bestCell = err, c
        end
      end
      if bestCell then
        for _, h in ipairs(heroPositions(game)) do
          TeleportAction.run(g, h.id, { OffsetX = math.floor(bestCell.x + 0.5), OffsetY = math.floor(bestCell.y + 0.5) })
        end
      end
    end
    g.thread(function()
      game:GatherAtDoor(door, { allowWalk = true, walkMaxDist = 1200, timeout = timeout })
    end)
    return ("OK seatnav gather door=%d x=%.1f y=%.1f%s"):format(
      door.ObjectId, dx or 0, dy or 0, tail)

  elseif sub == "stage-gather" then
    local approachDist = tonumber(clean[3]) or 420
    local doors = type(g.MapState) == "table" and g.MapState.OfferedExitDoors or nil
    local door
    if type(doors) == "table" then
      local ids = {}
      for id, d in pairs(doors) do
        if type(d) == "table" and d.ObjectId == id then ids[#ids + 1] = id end
      end
      table.sort(ids)
      for _, id in ipairs(ids) do
        local cand = doors[id]
        if cand.ReadyToUse then door = cand; break end
      end
      if not door and ids[1] then door = doors[ids[1]] end
    end
    if not door then return "ERR seatnav no_exit_door" .. tail end
    local dx, dy = game:location(door.ObjectId)
    if type(dx) ~= "number" or type(dy) ~= "number" then return "ERR seatnav no_door_location" .. tail end
    local dom = game:SeatNavDomain(door.ObjectId, { maxRadius = math.max(420, approachDist + 160), maxCells = 240 })
    local bestCell, bestErr = nil, math.huge
    for _, c in ipairs(dom and dom.cells or {}) do
      local cd = math.sqrt((c.x - dx) ^ 2 + (c.y - dy) ^ 2)
      local err = math.abs(cd - approachDist) - (c.clearancePx or 0) * 0.15
      if cd >= approachDist * 0.65 and err < bestErr then
        bestErr, bestCell = err, c
      end
    end
    if not bestCell then return "ERR seatnav no_stage_cell" .. tail end
    local moved = 0
    for _, h in ipairs(heroPositions(game)) do
      if TeleportAction.run(g, h.id, { OffsetX = math.floor(bestCell.x + 0.5), OffsetY = math.floor(bestCell.y + 0.5) }) then
        moved = moved + 1
      end
    end
    local after = heroPositions(game)
    return ("OK seatnav stage-gather class=staging_only door=%d x=%.1f y=%.1f moved=%d pairDist=%.1f%s"):format(
      door.ObjectId, bestCell.x, bestCell.y, moved, minPairDist(after), tail)

  elseif sub == "actions" then
    local filter = clean[3]
    if filter and not Legible.CLASSES[filter] then
      return "ERR usage: seatnav actions [legible|staging_only|readback]" .. tail
    end
    local keys = Legible.listByClass(filter)
    return ("OK seatnav actions class=%s count=%d list=%s%s"):format(
      filter or "all", #keys, table.concat(keys, ","), tail)

  elseif sub == "invariant" then
    local snap = CanonicalInvariant.captureAuthority(game, g)
    local res = CanonicalInvariant.check(snap)
    local ctx = snap.authority and snap.authority.seatContext or { leak = 0, foreignWrite = 0 }
    return ("OK seatnav invariant ok=%s passed=%d/%d violations=%d leak=%d foreignWrite=%d summary=%s%s"):format(
      tostring(res.ok), #res.passed, #CanonicalInvariant.RULES, #res.violations,
      ctx.leak or 0, ctx.foreignWrite or 0, res.summary, tail)

  elseif sub == "status" then
    local pos = heroPositions(game)
    local pStr = {}
    for _, h in ipairs(pos) do
      pStr[#pStr + 1] = ("%d:%.1f,%.1f"):format(h.seat, h.x, h.y)
    end
    local navLine = type(game.SeatNavLine) == "function" and game:SeatNavLine() or "seatNav none"
    local blkLine = type(game.SeatInputBlockLine) == "function" and game:SeatInputBlockLine() or "seatInputBlock none"
    return ("OK seatnav pairDist=%.1f pos=%s | %s | %s%s"):format(
      minPairDist(pos), #pStr > 0 and table.concat(pStr, ";") or "none", navLine, blkLine, tail)
  end

  return "ERR usage: seatnav spawnoverlap | stage-gather [dist] | overlap [minSep] [timeout] | gather [timeout] | status | actions [class] | invariant" .. tail
end

return SeatNavCmd
