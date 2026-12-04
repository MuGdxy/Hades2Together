-- D126: Machine-executable Canonical Action Basis post-condition invariant
-- checker assertInvariant(I) for {I} a {I} closure verification.
--
-- Pure Lua (zero engine globals; 100% offline-testable; also used live by
-- `seatnav invariant` in tools/testpkg/seatnav.lua and Trio live scripts).
--
-- Verifies all 6 clauses of global invariant I:
--   1. locks_clean    - seatInputBlock == "none", seatNav locks == "none(0)",
--                       all online guests inputControl.locked == false and
--                       IsInputAllowed ~= false.
--   2. phasing_clean  - no alive online hero retains PhasingFlags["H2TSeatNav"]
--                       (down/offline seats may retain "H2TInert").
--   3. sync_bounded   - all online guests terminal |local - auth| <= posEps
--                       (default max(ownDeadband * 2, 12) px) and
--                       |angle_local - angle_auth| <= angleEps (default 15 deg).
--   4. rest_stable    - post-settle drift <= driftEps (default 2.0 px) when
--                       two stillness samples or postStillDrift are provided,
--                       and guest pauseMoving ~= true.
--   5. context_clean  - seatContext leak == 0 and foreignWrite == 0.
--   6. save_isolated  - when savedGames verification is supplied, equal == true
--                       and diffCount == 0.

local CanonicalInvariant = {
  RULES = {
    "locks_clean",
    "phasing_clean",
    "sync_bounded",
    "rest_stable",
    "context_clean",
    "save_isolated",
  },
  PHASING_FLAG = "H2TSeatNav",
  DEFAULT_OWN_DEADBAND = 4,
  DEFAULT_MIN_POS_EPS = 12.0,
  DEFAULT_ANGLE_EPS = 15.0,
  DEFAULT_DRIFT_EPS = 2.0,
  DEFAULT_MIN_REST_SEC = 0.5,
}

local function finite(v)
  return type(v) == "number" and v == v and math.abs(v) < math.huge
end

local function angleDiff(a, b)
  local d = math.abs((a - b) % 360)
  return d > 180 and (360 - d) or d
end

local function dist2d(ax, ay, bx, by)
  local dx, dy = ax - bx, ay - by
  return math.sqrt(dx * dx + dy * dy)
end

-- Normalizes an array-or-seat-keyed map into a deterministically sorted list
-- of { seat = key, item = value }.
local function sortedEntries(tbl)
  if type(tbl) ~= "table" then return {} end
  local out = {}
  local isArray = (#tbl > 0)
  if isArray then
    for i = 1, #tbl do
      local item = tbl[i]
      if type(item) == "table" then
        out[#out + 1] = { seat = item.seat or item.id or i, item = item }
      end
    end
  else
    local keys = {}
    for k in pairs(tbl) do keys[#keys + 1] = k end
    table.sort(keys, function(a, b)
      local na, nb = tonumber(a), tonumber(b)
      if na and nb and na ~= nb then return na < nb end
      return tostring(a) < tostring(b)
    end)
    for _, k in ipairs(keys) do
      local item = tbl[k]
      if type(item) == "table" then
        out[#out + 1] = { seat = item.seat or tonumber(k) or k, item = item }
      end
    end
  end
  return out
end

local function parseKeyNum(str, key)
  if type(str) ~= "string" then return nil end
  local m = str:match("%f[%w]" .. key .. "=([%-%d%.]+)")
  return m and tonumber(m) or nil
end

local function checkLocksClean(snap, violations)
  local ok = true
  local function fail(detail)
    ok = false
    violations[#violations + 1] = { rule = "locks_clean", detail = detail }
  end

  local auth = type(snap.authority) == "table" and snap.authority or snap

  -- 1a. Authority seatInputBlock
  local blk = auth.seatInputBlock
  if blk == nil then blk = snap.seatInputBlock end
  if type(blk) == "string" then
    local trimmed = blk:match("^%s*(.-)%s*$")
    local isClean = trimmed == "none"
      or trimmed == "seatInputBlock none"
      or trimmed:match("^seatInputBlock%s+none%f[%s]") ~= nil
      or trimmed:match("^seatInputBlock%s+none$") ~= nil
    if not isClean then
      fail("authority seatInputBlock not clean: " .. trimmed)
    end
  elseif type(blk) == "table" then
    if blk.active == true or blk.locked == true or (type(blk.count) == "number" and blk.count > 0) then
      fail("authority seatInputBlock active")
    elseif type(blk.seats) == "table" and next(blk.seats) ~= nil then
      fail("authority seatInputBlock has locked seats")
    end
  end

  -- 1b. Authority seatNav locks
  local navLocks = auth.seatNavLocks
  if navLocks == nil then navLocks = snap.seatNavLocks end
  local navLine = auth.seatNavLine or snap.seatNavLine
  local navStats = auth.seatNavStats or snap.seatNavStats
  if type(navLocks) == "string" then
    if navLocks ~= "none(0)" and navLocks ~= "none" then
      fail("authority seatNav locks not clean: " .. navLocks)
    end
  elseif type(navLocks) == "number" and navLocks > 0 then
    fail("authority seatNav lockCount=" .. tostring(navLocks))
  end
  if type(navLine) == "string" and navLine ~= "" then
    local lockField = navLine:match("locks=([^%s]+)")
    if lockField and lockField ~= "none(0)" then
      fail("authority seatNavLine locks=" .. lockField)
    end
  end
  if type(navStats) == "table" then
    if (type(navStats.lockCount) == "number" and navStats.lockCount > 0)
      or (type(navStats.lockedSeats) == "table" and #navStats.lockedSeats > 0) then
      fail("authority seatNavStats lockCount=" .. tostring(navStats.lockCount or #navStats.lockedSeats))
    end
  end

  -- 1c. Online guests inputControl.locked and IsInputAllowed
  for _, entry in ipairs(sortedEntries(snap.guests)) do
    local seat, g = entry.seat, entry.item
    if g.online ~= false and g.offline ~= true then
      local ic = type(g.inputControl) == "table" and g.inputControl or nil
      local locked = (ic and ic.locked == true) or g.locked == true
      if locked then
        local reasons = (ic and type(ic.reasons) == "table" and #ic.reasons > 0)
          and table.concat(ic.reasons, ",") or "locked"
        fail(("guest seat %s inputControl.locked=true (%s)"):format(tostring(seat), reasons))
      end
      if g.isInputAllowed == false or g.IsInputAllowed == false or (ic and ic.isInputAllowed == false) then
        fail(("guest seat %s IsInputAllowed=false"):format(tostring(seat)))
      end
    end
  end

  return ok
end

local function checkPhasingClean(snap, violations)
  local ok = true
  local function fail(detail)
    ok = false
    violations[#violations + 1] = { rule = "phasing_clean", detail = detail }
  end

  local auth = type(snap.authority) == "table" and snap.authority or snap
  local heroes = snap.heroes or auth.heroes
  for _, entry in ipairs(sortedEntries(heroes)) do
    local seat, h = entry.seat, entry.item
    local online = (h.online ~= false and h.offline ~= true)
    local alive = (h.down ~= true and h.isDead ~= true and h.IsDead ~= true)
    if online and alive then
      local flags = h.phasingFlags or h.PhasingFlags
      if type(flags) == "table" and flags[CanonicalInvariant.PHASING_FLAG] then
        fail(("hero seat %s retains PhasingFlags[%s]"):format(tostring(seat), CanonicalInvariant.PHASING_FLAG))
      end
      if type(h.seatNavPhasingCount) == "number" and h.seatNavPhasingCount > 0 then
        fail(("hero seat %s retains seatNav phasing refcount=%d"):format(tostring(seat), h.seatNavPhasingCount))
      end
    end
  end

  local phasingCounts = auth.phasingCounts or snap.phasingCounts
  if type(phasingCounts) == "table" then
    local keys = {}
    for k, cnt in pairs(phasingCounts) do
      if type(cnt) == "number" and cnt > 0 then keys[#keys + 1] = k end
    end
    table.sort(keys, function(a, b) return tostring(a) < tostring(b) end)
    for _, k in ipairs(keys) do
      fail(("authority seatNav phasingCounts[%s]=%d"):format(tostring(k), phasingCounts[k]))
    end
  end

  return ok
end

local function heroBySeat(snap, seat)
  local auth = type(snap.authority) == "table" and snap.authority or snap
  local sources = { snap.heroes, auth.heroes, auth.positions, snap.positions }
  for _, src in ipairs(sources) do
    if type(src) == "table" then
      local direct = src[seat] or src[tostring(seat)]
      if type(direct) == "table" then return direct end
      for _, h in ipairs(src) do
        if type(h) == "table" and (h.seat == seat or tostring(h.seat) == tostring(seat)) then
          return h
        end
      end
    end
  end
  return nil
end

local function checkSyncBounded(snap, opts, violations, metrics)
  local ok = true
  local function fail(detail)
    ok = false
    violations[#violations + 1] = { rule = "sync_bounded", detail = detail }
  end

  local deadband = finite(opts.ownDeadband) and opts.ownDeadband or CanonicalInvariant.DEFAULT_OWN_DEADBAND
  local posEps = finite(opts.posEps) and opts.posEps or math.max(deadband * 2, CanonicalInvariant.DEFAULT_MIN_POS_EPS)
  local angleEps = finite(opts.angleEps) and opts.angleEps or CanonicalInvariant.DEFAULT_ANGLE_EPS
  metrics.posEps = posEps
  metrics.angleEps = angleEps
  metrics.maxPosErr = 0
  metrics.maxAngleErr = 0

  for _, entry in ipairs(sortedEntries(snap.guests)) do
    local seat, g = entry.seat, entry.item
    if g.online ~= false and g.offline ~= true then
      local hero = heroBySeat(snap, seat)
      local posErr = finite(g.posErr) and g.posErr or nil
      if posErr == nil then
        local lx = finite(g.localX) and g.localX or (type(g.localPos) == "table" and g.localPos.x or nil)
        local ly = finite(g.localY) and g.localY or (type(g.localPos) == "table" and g.localPos.y or nil)
        local ax = finite(g.authX) and g.authX or (type(g.authPos) == "table" and g.authPos.x) or (hero and (hero.x or hero.X))
        local ay = finite(g.authY) and g.authY or (type(g.authPos) == "table" and g.authPos.y) or (hero and (hero.y or hero.Y))
        if finite(lx) and finite(ly) and finite(ax) and finite(ay) then
          posErr = dist2d(lx, ly, ax, ay)
        end
      end
      if posErr ~= nil then
        if posErr > metrics.maxPosErr then metrics.maxPosErr = posErr end
        if posErr > posEps + 1e-9 then
          fail(("guest seat %s posErr=%.2fpx > posEps=%.2fpx"):format(tostring(seat), posErr, posEps))
        end
      end

      local angErr = finite(g.angleErr) and math.abs(g.angleErr) or nil
      if angErr == nil then
        local la = finite(g.localA) and g.localA or (finite(g.localFacing) and g.localFacing or nil)
        local aa = finite(g.authA) and g.authA or (finite(g.authFacing) and g.authFacing)
          or (hero and (finite(hero.facing) and hero.facing or (finite(hero.angle) and hero.angle or hero.a)))
        if finite(la) and finite(aa) then
          angErr = angleDiff(la, aa)
        end
      end
      if angErr ~= nil then
        if angErr > metrics.maxAngleErr then metrics.maxAngleErr = angErr end
        if angErr > angleEps + 1e-9 then
          fail(("guest seat %s angleErr=%.2fdeg > angleEps=%.2fdeg"):format(tostring(seat), angErr, angleEps))
        end
      end
    end
  end

  return ok
end

local function checkRestStable(snap, opts, violations, metrics)
  local ok = true
  local function fail(detail)
    ok = false
    violations[#violations + 1] = { rule = "rest_stable", detail = detail }
  end

  local driftEps = finite(opts.driftEps) and opts.driftEps or CanonicalInvariant.DEFAULT_DRIFT_EPS
  local minRestSec = finite(opts.minRestSec) and opts.minRestSec or CanonicalInvariant.DEFAULT_MIN_REST_SEC
  metrics.driftEps = driftEps
  metrics.maxDrift = 0

  -- 4a. No online guest may still be in pauseMoving state at rest.
  for _, entry in ipairs(sortedEntries(snap.guests)) do
    local seat, g = entry.seat, entry.item
    if g.online ~= false and g.offline ~= true then
      if g.pauseMoving == true then
        fail(("guest seat %s pauseMoving=true at rest"):format(tostring(seat)))
      elseif type(g.ownSeatLine) == "string" and g.ownSeatLine:find("pauseMoving=true", 1, true) then
        fail(("guest seat %s ownSeatLine reports pauseMoving=true"):format(tostring(seat)))
      end
    end
  end

  -- 4b. Explicit postStillDrift scalar or per-seat map.
  local drift = snap.postStillDrift
  if finite(drift) then
    if drift > metrics.maxDrift then metrics.maxDrift = drift end
    if drift > driftEps + 1e-9 then
      fail(("postStillDrift=%.2fpx > driftEps=%.2fpx"):format(drift, driftEps))
    end
  elseif type(drift) == "table" then
    local keys = {}
    for k in pairs(drift) do keys[#keys + 1] = k end
    table.sort(keys, function(a, b) return tostring(a) < tostring(b) end)
    for _, k in ipairs(keys) do
      local d = drift[k]
      if finite(d) then
        if d > metrics.maxDrift then metrics.maxDrift = d end
        if d > driftEps + 1e-9 then
          fail(("seat %s postStillDrift=%.2fpx > driftEps=%.2fpx"):format(tostring(k), d, driftEps))
        end
      end
    end
  end

  -- 4c. Two (or more) stillness samples { t, positions = { [seat] = { x, y } } }.
  local samples = snap.restSamples
  if type(samples) == "table" and #samples >= 2 then
    local first, last = samples[1], samples[#samples]
    local dt = (finite(first.t) and finite(last.t)) and (last.t - first.t) or nil
    if dt ~= nil and dt < minRestSec - 1e-9 then
      fail(("restSamples interval %.3fs < minRestSec %.3fs"):format(dt, minRestSec))
    end
    local p1 = type(first.positions) == "table" and first.positions or first
    local p2 = type(last.positions) == "table" and last.positions or last
    local keys = {}
    for k, v in pairs(p1) do
      if type(v) == "table" and finite(v.x) and finite(v.y) then keys[#keys + 1] = k end
    end
    table.sort(keys, function(a, b) return tostring(a) < tostring(b) end)
    for _, k in ipairs(keys) do
      local a, b = p1[k], p2[k]
      if type(b) == "table" and finite(b.x) and finite(b.y) then
        local d = dist2d(a.x, a.y, b.x, b.y)
        if d > metrics.maxDrift then metrics.maxDrift = d end
        if d > driftEps + 1e-9 then
          fail(("seat %s restSamples drift=%.2fpx > driftEps=%.2fpx"):format(tostring(k), d, driftEps))
        end
      end
    end
  end

  return ok
end

local function checkContextClean(snap, violations)
  local ok = true
  local function fail(detail)
    ok = false
    violations[#violations + 1] = { rule = "context_clean", detail = detail }
  end

  local auth = type(snap.authority) == "table" and snap.authority or snap
  local ctx = snap.seatContext
  if ctx == nil then ctx = auth.seatContext end
  if type(ctx) == "table" then
    local leak = ctx.leak
    if leak == nil then leak = ctx.leaks end
    if leak == nil then leak = ctx.contextLeaks end
    local foreign = ctx.foreignWrite
    if foreign == nil then foreign = ctx.foreignWrites end
    if finite(leak) and leak ~= 0 then
      fail("seatContext leak=" .. tostring(leak))
    end
    if finite(foreign) and foreign ~= 0 then
      fail("seatContext foreignWrite=" .. tostring(foreign))
    end
  elseif type(ctx) == "string" and ctx ~= "" then
    local leak = parseKeyNum(ctx, "leak") or parseKeyNum(ctx, "leaks")
    local foreign = parseKeyNum(ctx, "foreignWrite") or parseKeyNum(ctx, "foreignWrites")
    if leak ~= nil and leak ~= 0 then
      fail("seatContext leak=" .. tostring(leak))
    end
    if foreign ~= nil and foreign ~= 0 then
      fail("seatContext foreignWrite=" .. tostring(foreign))
    end
  end

  return ok
end

local function checkSaveIsolated(snap, violations)
  local ok = true
  local function fail(detail)
    ok = false
    violations[#violations + 1] = { rule = "save_isolated", detail = detail }
  end

  local sg = snap.savedGames
  if type(sg) == "table" then
    local diffCount = tonumber(sg.diffCount) or 0
    if sg.equal == false or diffCount ~= 0 then
      fail(("savedGames modified: equal=%s diffCount=%d"):format(tostring(sg.equal), diffCount))
    end
  end

  return ok
end

-- Checks all 6 clauses of global invariant I against a post-action snapshot.
-- Returns { ok, passed, violations, summary, metrics }.
function CanonicalInvariant.check(snapshot, opts)
  snapshot = type(snapshot) == "table" and snapshot or {}
  opts = type(opts) == "table" and opts or {}

  local passed = {}
  local violations = {}
  local metrics = {}

  if checkLocksClean(snapshot, violations) then
    passed[#passed + 1] = "locks_clean"
  end
  if checkPhasingClean(snapshot, violations) then
    passed[#passed + 1] = "phasing_clean"
  end
  if checkSyncBounded(snapshot, opts, violations, metrics) then
    passed[#passed + 1] = "sync_bounded"
  end
  if checkRestStable(snapshot, opts, violations, metrics) then
    passed[#passed + 1] = "rest_stable"
  end
  if checkContextClean(snapshot, violations) then
    passed[#passed + 1] = "context_clean"
  end
  if checkSaveIsolated(snapshot, violations) then
    passed[#passed + 1] = "save_isolated"
  end

  local ok = (#violations == 0)
  local summary
  if ok then
    summary = ("PASS %d/%d (%s)"):format(#passed, #CanonicalInvariant.RULES, table.concat(passed, ","))
  else
    local parts = {}
    for _, v in ipairs(violations) do
      parts[#parts + 1] = v.rule .. ":" .. v.detail
    end
    summary = ("FAIL %d/%d [%s]"):format(#violations, #CanonicalInvariant.RULES, table.concat(parts, "; "))
  end

  return {
    ok = ok,
    passed = passed,
    violations = violations,
    summary = summary,
    metrics = metrics,
  }
end

-- Captures an authority-side snapshot table from a live Game object for
-- `seatnav invariant` (read-only; zero world side effects).
function CanonicalInvariant.captureAuthority(game, g)
  local navStats = type(game.SeatNavStats) == "function" and game:SeatNavStats() or nil
  local navLine = type(game.SeatNavLine) == "function" and game:SeatNavLine() or ""
  local blkLine = type(game.SeatInputBlockLine) == "function" and game:SeatInputBlockLine() or "seatInputBlock none"

  local heroes = {}
  local seats = type(game.OnlineSeats) == "function" and game:OnlineSeats() or {}
  for _, s in ipairs(seats) do
    local hero = type(game.SeatHero) == "function" and game:SeatHero(s) or nil
    local id = (type(hero) == "table" and hero.ObjectId) or (type(game.BindHero) == "function" and game:BindHero(s)) or nil
    local x, y
    if id and type(game.location) == "function" then
      x, y = game:location(id)
    end
    local flagsCopy = {}
    if type(hero) == "table" and type(hero.PhasingFlags) == "table" then
      for k, v in pairs(hero.PhasingFlags) do
        if v then flagsCopy[k] = true end
      end
    end
    local isDown = (type(hero) == "table" and hero.IsDead == true)
      or (type(game.SeatIsDown) == "function" and game:SeatIsDown(s) == true)
    local phasingRef = (type(game.seatNav) == "table" and type(game.seatNav.phasingCounts) == "table" and id)
      and (game.seatNav.phasingCounts[id] or 0) or 0
    heroes[#heroes + 1] = {
      seat = s,
      unitId = id,
      x = x,
      y = y,
      online = true,
      down = isDown,
      phasingFlags = flagsCopy,
      seatNavPhasingCount = phasingRef,
    }
  end

  local seatCtx = { leak = 0, foreignWrite = 0 }
  if type(game.SeatContext) == "function" then
    local ctx = game:SeatContext()
    if type(ctx) == "table" then
      seatCtx.leak = tonumber(ctx.leaks or ctx.leak or 0) or 0
      seatCtx.foreignWrite = tonumber(ctx.foreignWrites or ctx.foreignWrite or 0) or 0
    end
  end

  local phasingCounts = {}
  if type(game.seatNav) == "table" and type(game.seatNav.phasingCounts) == "table" then
    for k, cnt in pairs(game.seatNav.phasingCounts) do
      if type(cnt) == "number" and cnt > 0 then phasingCounts[k] = cnt end
    end
  end

  return {
    authority = {
      seatInputBlock = blkLine,
      seatNavLine = navLine,
      seatNavStats = navStats,
      phasingCounts = phasingCounts,
      seatContext = seatCtx,
    },
    heroes = heroes,
  }
end

return CanonicalInvariant
