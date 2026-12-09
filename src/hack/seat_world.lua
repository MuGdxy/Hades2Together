-- World events act on every seat (D081; combat-risk M3/M5, bossmp). Part of
-- the Game class (hack/game.lua); authority only; registry owner "seatWorld".
--
-- Retail world code knows one hero ("the hero" of the run). The seat context makes
-- that value per task (hack/seat_context.lua): a task with a seat subject
-- (an engine trigger naming a seat, an enemy AI task aiming at a seat, a
-- seat's use) acts on that seat, which is right. Two kinds of world code are
-- not about one seat and still name "the hero":
--
-- M5  Inside a class C all-seats entry (hack/seat_block.lua Part.ALL_ENTRIES:
--     guardian kill presentations, stage/phase transitions, BossIntro, the
--     last kill, the room change; and every thread started inside one) a
--     primitive whose target is the context hero runs once more for every
--     other online live seat, in that seat's context (D081-3/4):
--       SetPlayerInvulnerable / SetPlayerVulnerable,
--       AddPlayerImmuneToForce / RemovePlayerImmuneToForce   (same flag)
--       ClearEffect({ Id|Ids = hero })                       (that seat's id)
--       ApplyEffect({ DestinationId = hero })                (D081-1: every
--                                                            seat transformed)
--       ReloadAmmo(weaponData)                               (seats holding it)
--       Teleport({ Id = hero })            the other seats scatter onto the
--                                          connected walkable domain around the
--                                          landing point (D123 SeatNavScatter)
--       MoveHeroToRoomPosition(args)       one mover per seat, each in its own
--                                          context; other seats walk along A*
--                                          waypoints to connected scatter goals
--                                          with dynamic avoidance (D123 SeatNav)
--     The input blocks of the entry already reach every seat (P7).
--
-- M3  A world task (no seat subject: Ctx.inWorld; or inside an all-seats
--     entry) that asks the engine to notify when "the hero" comes within or
--     goes outside a distance asks it for every online live seat instead:
--       NotifyWithinDistance / NotifyWithinDistanceAny   -> ...Any  (one seat
--                                                          is enough to come in)
--       NotifyOutsideDistance / NotifyOutsideDistanceAll -> ...All  (every seat
--                                                          must be out)
--     (D081-1/2, D073: a world mechanism that asks "is the hero there" means
--     any seat: the fog emitter, Typhon's capture point, distance triggers,
--     proximity spawns.) An enemy AI task that chose a target (P5 retask) has
--     a seat subject and is left as is.
--
-- M4  World time scale (Chronos' time slow ChronosTimeSlow, EnemyAILogic.lua:6403;
--     retail GameplaySetElapsedTimeMultiplier writes SessionState.PlayerGameplaySlows
--     and sets the engine group HeroTeam, CombatLogic.lua:4657; AddSimSpeedChange,
--     CombatPresentation.lua:2474, slows the whole simulation). The state is
--     the retail one (GetPlayerGameplayElapsedTimeMultiplier, the lowest
--     MapState.SimSpeedChanges fraction): its product goes to snap2 room.tm
--     while below 1, and the guest's own seat runs its local hero at it
--     (client/own_seat.lua). The authority gives every other seat's unit the
--     player multiplier retail gives HeroTeam (Game:UpdateSeatTimeScale): a
--     world rule reaches every seat whatever group the native guest unit is in.
--
-- A seat's own copy (the fan-out of a primitive, a per-seat mover) never
-- fans out or widens again.

local Hooks = import("hack/hooks.lua")
local MpApi = import("multiplayer/mp_api.lua")
local NavScatter = import("multiplayer/nav_scatter.lua")
local SeatContext = import("hack/seat_context.lua")
local Session = import("protocol/session.lua")
local TaskAlias = import("hack/task_alias.lua")
local Util = import("hack/game_util.lua")
local WorldView = import("hack/world_view.lua")
local finite = Util.finite
local atan2 = math.atan2 or math.atan

local function vectorAngleDeg(dx, dy)
  if not finite(dx) or not finite(dy) or (dx == 0 and dy == 0) then return nil end
  return math.deg(atan2(-dy, dx)) % 360
end

local function unitFacingDeg(g, id)
  if type(g) ~= "table" or type(g.GetAngle) ~= "function" or type(id) ~= "number" then return nil end
  local ok, deg = pcall(g.GetAngle, { Id = id })
  return (ok and finite(deg)) and (deg % 360) or nil
end

local Part = { methods = {} }
local Game = Part.methods

-- The flag primitives (CombatLogic.lua:1999-2054): retail writes the flag on
-- the running hero and calls the engine for its unit.
Part.FLAG_PRIMITIVES = { "SetPlayerInvulnerable", "SetPlayerVulnerable", "AddPlayerImmuneToForce", "RemovePlayerImmuneToForce" }
-- Engine notifications: the widened form of each.
Part.NOTIFY = {
  NotifyWithinDistance = "NotifyWithinDistanceAny",
  NotifyWithinDistanceAny = "NotifyWithinDistanceAny",
  NotifyOutsideDistance = "NotifyOutsideDistanceAll",
  NotifyOutsideDistanceAll = "NotifyOutsideDistanceAll",
}

local function bump(st, key) st.n[key] = (st.n[key] or 0) + 1 end

function Game:SeatWorldState()
  local st = self.seatWorld
  if not st then
    st = {
      n = {},
      fanCo = setmetatable({}, { __mode = "k" }),
      fanMain = 0,
      entranceCo = setmetatable({}, { __mode = "k" }),
      entranceMain = 0,
      last = nil,
    }
    self.seatWorld = st
  elseif not st.entranceCo then
    st.entranceCo = setmetatable({}, { __mode = "k" })
    st.entranceMain = st.entranceMain or 0
  end
  return st
end

function Game:EnterRoomEntranceScope(by)
  local st = self:SeatWorldState()
  local co, main = coroutine.running()
  if co == nil or main then
    st.entranceMain = math.max(0, (st.entranceMain or 0) + by)
  else
    local n = (st.entranceCo[co] or 0) + by
    st.entranceCo[co] = n > 0 and n or nil
  end
end

function Game:InRoomEntranceScope()
  local st = self:SeatWorldState()
  local co, main = coroutine.running()
  if co == nil or main then return (st.entranceMain or 0) > 0 end
  return (st.entranceCo[co] or 0) > 0
end

-- A seat's own copy is running (no second fan-out, no widening).
local function inFan(st)
  local co, main = coroutine.running()
  if co == nil or main then return st.fanMain > 0 end
  return (st.fanCo[co] or 0) > 0
end

local function fanMark(st, by)
  local co, main = coroutine.running()
  if co == nil or main then st.fanMain = st.fanMain + by
  else
    local n = (st.fanCo[co] or 0) + by
    st.fanCo[co] = n > 0 and n or nil
  end
end

-- f(...) as a seat's own copy.
local function asFan(st, f, ...)
  fanMark(st, 1)
  local results = table.pack(pcall(f, ...))
  fanMark(st, -1)
  if not results[1] then error(results[2], 0) end
  return table.unpack(results, 2, results.n)
end

-- The online live seats (live hero, seat online), sorted by seat.
function Game:SeatWorldSeats()
  local s = self.seatContext
  local list = {}
  if type(s) ~= "table" then return list end
  for seat, hero in pairs(s.seats or {}) do
    if SeatContext.up(s, hero) and hero.ObjectId ~= nil then list[#list + 1] = { seat = seat, hero = hero } end
  end
  table.sort(list, function(a, b) return a.seat < b.seat end)
  return list
end

-- The context hero, if the context handles it (a seat hero), with the run and state.
function Game:SeatWorldHero()
  if not self.session or not Session.isAuthority(self.session) then return nil end
  local s = self.seatContext
  if not SeatContext.active(s) then return nil end
  local g = rom.game
  local run = SeatContext.heroRun(g)
  local hero = run and run.Hero
  if not hero or run ~= s.run or not (hero == s.stock or s.seatOf[hero] ~= nil) then return nil end
  return hero, run, s
end

-- The other seats a fan-out reaches now, or nil (not inside an all-seats
-- entry, a seat's own copy, no context hero).
function Game:SeatWorldFanTargets()
  local st = self:SeatWorldState()
  local g = rom and rom.game
  local activeRoom = type(g) == "table" and type(self.ActiveRoom) == "function" and self:ActiveRoom(g) or nil
  local roomLeaving = type(activeRoom) == "table" and activeRoom.Leaving == true
  if inFan(st) or not (self:SeatBlockInAll() or self:InRoomEntranceScope() or roomLeaving) then return nil end
  local hero, run, s = self:SeatWorldHero()
  if not hero then return nil end
  local others = {}
  for _, entry in ipairs(self:SeatWorldSeats()) do
    if entry.hero ~= hero then others[#others + 1] = entry end
  end
  return others, hero, run, s, st
end

-- Runs fn(other, k) for every other seat as its own copy, in its context.
local function fanOut(self, name, fn)
  local others, hero, run, s, st = self:SeatWorldFanTargets()
  if not others or #others == 0 then return end
  for k, other in ipairs(others) do
    local ok, err = pcall(asFan, st, SeatContext.scoped, s, run, other.hero, fn, other, k, hero)
    if ok then
      bump(st, "fan:" .. name)
      st.last = name .. "@seat" .. other.seat .. "(" .. tostring(self:SeatBlockEntryName()) .. ")"
    else
      bump(st, "fanError")
      st.last = name .. "@seat" .. other.seat .. ":" .. tostring(err):gsub("%s+", "_"):sub(1, 120)
    end
  end
end

local function copy(t)
  local out = {}
  for k, v in pairs(t) do out[k] = v end
  return out
end

local function contains(list, id)
  if type(list) ~= "table" then return false end
  for _, v in pairs(list) do if v == id then return true end end
  return false
end

-- SetPlayerInvulnerable(flag) and the other flag primitives.
function Game:SeatWorldFlag(name, nextFn, flag, ...)
  local results = table.pack(nextFn(flag, ...))
  local rest = table.pack(...)
  fanOut(self, name, function() nextFn(flag, table.unpack(rest, 1, rest.n)) end)
  return table.unpack(results, 1, results.n)
end

-- ReloadAmmo(weaponData): every seat that holds the weapon (retail checks
-- the hero's Weapons first, PresentationBiomeI.lua:803).
function Game:SeatWorldReload(nextFn, weaponData, ...)
  local results = table.pack(nextFn(weaponData, ...))
  local name = type(weaponData) == "table" and weaponData.Name or nil
  fanOut(self, "ReloadAmmo", function(other)
    local hero = other.hero
    if name and type(hero.Weapons) == "table" and hero.Weapons[name] and type(hero.Ammo) == "table" then
      nextFn(weaponData)
    end
  end)
  return table.unpack(results, 1, results.n)
end

-- ClearEffect({ Id = hero } | { Ids = { ..., hero, ... } }).
function Game:SeatWorldClear(nextFn, args, ...)
  local results = table.pack(nextFn(args, ...))
  local hero = type(args) == "table" and self:SeatWorldHero() or nil
  if hero and (args.Id == hero.ObjectId or contains(args.Ids, hero.ObjectId)) then
    fanOut(self, "ClearEffect", function(other)
      local own = copy(args)
      own.Id, own.Ids = other.hero.ObjectId, nil
      nextFn(own)
    end)
  end
  return table.unpack(results, 1, results.n)
end

-- ApplyEffect({ DestinationId = hero, ... }).
function Game:SeatWorldApply(nextFn, args, ...)
  local results = table.pack(nextFn(args, ...))
  local hero = type(args) == "table" and self:SeatWorldHero() or nil
  if hero and args.DestinationId == hero.ObjectId then
    fanOut(self, "ApplyEffect", function(other)
      local own = copy(args)
      own.DestinationId = other.hero.ObjectId
      nextFn(own)
    end)
  end
  return table.unpack(results, 1, results.n)
end

-- SetAlpha({ Id = hero, Fraction = ... }): hide/reveal all online seats together
-- during room entrance presentations (e.g. RoomEntranceMaterialize pre-blink Alpha=0
-- and HeroAlphaDelay Alpha=1) and all-seats story scenes.
function Game:SeatWorldAlpha(nextFn, args, ...)
  local results = table.pack(nextFn(args, ...))
  local hero = type(args) == "table" and self:SeatWorldHero() or nil
  if hero then
    local matchHero = (args.Id == hero.ObjectId) or contains(args.Ids, hero.ObjectId)
    local matchLight = (hero.AttachedLightId ~= nil)
      and ((args.Id == hero.AttachedLightId) or contains(args.Ids, hero.AttachedLightId))
    if matchHero or matchLight then
      local setAlphaFn = (rom and rom.game and type(rom.game.SetAlpha) == "function") and rom.game.SetAlpha or nextFn
      fanOut(self, "SetAlpha", function(other)
        local own = copy(args)
        own.Ids = nil
        if matchHero then
          own.Id = other.hero.ObjectId
          setAlphaFn(own)
        elseif matchLight and other.hero.AttachedLightId ~= nil then
          own.Id = other.hero.AttachedLightId
          setAlphaFn(own)
        end
      end)
    end
  end
  return table.unpack(results, 1, results.n)
end

-- SetGoalAngle({ Id = hero, Angle = ... }): align all online seats' facing
-- during room entrance presentations (e.g. RoomEntranceMaterialize Angle=315)
-- and all-seats story scenes.
function Game:SeatWorldGoalAngle(nextFn, args, ...)
  local results = table.pack(nextFn(args, ...))
  if type(args) == "table" and self:InRoomEntranceScope() then
    local hero = self:SeatWorldHero()
    if hero and args.Id == hero.ObjectId then
      fanOut(self, "SetGoalAngle", function(other)
        local own = copy(args)
        own.Id = other.hero.ObjectId
        nextFn(own)
      end)
    end
  end
  return table.unpack(results, 1, results.n)
end

-- FireWeaponFromUnit({ Weapon = "WeaponBlink", Id = hero }): during room entrance
-- presentations (e.g. RoomEntranceMaterialize blinking from off-map HeroStartPoint
-- onto CameraEndPoint), blink every online seat into the arena together.
function Game:SeatWorldFireWeapon(nextFn, args, ...)
  local results = table.pack(nextFn(args, ...))
  if type(args) == "table" and args.Weapon == "WeaponBlink" and self:InRoomEntranceScope() then
    local hero = self:SeatWorldHero()
    if hero and args.Id == hero.ObjectId then
      local g = rom and rom.game
      local ang = unitFacingDeg(g, hero.ObjectId)
      fanOut(self, "EntranceBlink", function(other)
        if ang and type(g) == "table" and type(g.SetGoalAngle) == "function" then
          pcall(g.SetGoalAngle, { Id = other.hero.ObjectId, Angle = ang, CompleteAngle = true })
        end
        -- Only fire entrance WeaponBlink on seats still staged off-map (`IsLocationBlocked == true`),
        -- matching MoveHeroToRoomPosition (`peerOnWalkable`). If SeatNav already spawned the guest
        -- hero on walkable playable floor (e.g. F_Opening01), firing an extra 320px WeaponBlink would
        -- shoot the guest deep into the room only for SyncPostEntranceSeats to yank it backward.
        local peerOnWalkable = type(g) == "table" and type(g.IsLocationBlocked) == "function"
          and g.IsLocationBlocked({ Id = other.hero.ObjectId, CheckUnits = false }) == false
        if not peerOnWalkable then
          local own = copy(args)
          own.Id = other.hero.ObjectId
          nextFn(own)
        end
      end)
    end
  end
  return table.unpack(results, 1, results.n)
end

-- Teleport({ Id = hero, DestinationId = ..., OffsetX, OffsetY }): D123 solves
-- optimal connected walkable scatter points around the landing anchor via
-- SeatNavScatter (replacing the old blind 150px four-way ring).
function Game:SeatWorldTeleport(nextFn, args, ...)
  if self._h2tPoseStepActive == true or (type(args) == "table" and args.H2TPoseStep == true) then
    return nextFn(args, ...)
  end
  local results = table.pack(nextFn(args, ...))
  local hero = type(args) == "table" and self:SeatWorldHero() or nil
  if hero and args.Id == hero.ObjectId then
    local others, _, run, s, st = self:SeatWorldFanTargets()
    if others and #others > 0 then
      local baseX, baseY = 0, 0
      local ax, ay = args.OffsetX or 0, args.OffsetY or 0
      local anchorSpec
      if args.DestinationId ~= nil then
        local dx0, dy0 = self:location(args.DestinationId)
        if finite(dx0) and finite(dy0) then
          baseX, baseY = dx0, dy0
          ax, ay = dx0 + (args.OffsetX or 0), dy0 + (args.OffsetY or 0)
          anchorSpec = { id = args.DestinationId, x = ax, y = ay }
        else
          anchorSpec = { id = args.DestinationId, x = ax, y = ay, relative = true }
        end
      elseif finite(args.OffsetX) and finite(args.OffsetY) then
        ax, ay = args.OffsetX, args.OffsetY
        anchorSpec = { x = ax, y = ay }
      else
        local hx, hy = self:location(hero.ObjectId)
        if finite(hx) and finite(hy) then
          ax, ay = hx, hy
          anchorSpec = { id = hero.ObjectId, x = ax, y = ay }
        else
          anchorSpec = { id = hero.ObjectId, x = 0, y = 0, relative = true }
        end
      end

      local otherActors = {}
      for idx, other in ipairs(others) do
        local ox, oy = self:location(other.hero.ObjectId)
        otherActors[idx] = {
          id = other.hero.ObjectId,
          seat = other.seat,
          unitId = other.hero.ObjectId,
          x = finite(ox) and ox or nil,
          y = finite(oy) and oy or nil,
          fixed = false,
        }
      end
      local g = rom and rom.game
      local inEntrance = self:InRoomEntranceScope()
      local room = (inEntrance and type(g) == "table" and type(self.ActiveRoom) == "function")
        and self:ActiveRoom(g) or nil
      -- Retail StartRoomPresentation (RoomPresentation.lua:34) teleports stockHero to
      -- off-mesh room.HeroStartPoint right before walking to room.HeroEndPoint. When
      -- room.HeroEndPoint exists (distinct from HeroStartPoint), guest seats belong on
      -- HeroEndPoint's walkable entrance domain and must never be yanked backward onto
      -- the blocked off-mesh HeroStartPoint.
      if inEntrance and type(room) == "table"
        and type(room.HeroEndPoint) == "number" and room.HeroEndPoint > 0
        and args.DestinationId ~= nil and args.DestinationId == room.HeroStartPoint
        and room.HeroStartPoint ~= room.HeroEndPoint then
        return table.unpack(results, 1, results.n)
      end
      local offMapStaging = inEntrance
        and type(g) == "table" and type(g.IsLocationBlocked) == "function"
        and g.IsLocationBlocked({ Id = hero.ObjectId, CheckUnits = false }) == true
      local solved
      if not offMapStaging then
        solved = MpApi.authorityCall(self, "scatter", "solve", anchorSpec, otherActors, {
          fixedPoints = { { id = hero.ObjectId, x = ax, y = ay } },
          minSep = MpApi.resolveConfig(self, "seatNavFormationMinSepPx"),
        })
      end

      for k, other in ipairs(others) do
        local pt = solved and solved[k]
        if not (pt and pt.blocked) then
        local ok, err = pcall(asFan, st, SeatContext.scoped, s, run, other.hero, function()
          local own = copy(args)
          own.Id = other.hero.ObjectId
          if pt and finite(pt.x) and finite(pt.y) then
            if args.DestinationId ~= nil then
              own.OffsetX = math.floor((pt.x - baseX) + 0.5)
              own.OffsetY = math.floor((pt.y - baseY) + 0.5)
            else
              own.OffsetX = math.floor(pt.x + 0.5)
              own.OffsetY = math.floor(pt.y + 0.5)
            end
          end
          nextFn(own)
        end)
        if ok then
          bump(st, "fan:Teleport")
          st.last = "Teleport@seat" .. other.seat .. "(" .. tostring(self:SeatBlockEntryName()) .. ")"
        else
          bump(st, "fanError")
          st.last = "Teleport@seat" .. other.seat .. ":" .. tostring(err):gsub("%s+", "_"):sub(1, 120)
        end
        end
      end
    end
  end
  return table.unpack(results, 1, results.n)
end

-- SetUnitProperty({ DestinationId = hero, Property = "CollideWithObstacles"|"CollideWithUnits", ... }):
-- keep secondary seat units collision-free alongside stockHero during room exit/entrance walks.
function Game:SeatWorldUnitProperty(nextFn, args, ...)
  local results = table.pack(nextFn(args, ...))
  if type(args) == "table"
    and (args.Property == "CollideWithObstacles" or args.Property == "CollideWithUnits") then
    local hero = self:SeatWorldHero()
    if hero and args.DestinationId == hero.ObjectId then
      fanOut(self, "SetUnitProperty", function(other)
        local own = copy(args)
        own.DestinationId = other.hero.ObjectId
        nextFn(own)
      end)
    end
  end
  return table.unpack(results, 1, results.n)
end

-- MoveHeroToRoomPosition(args) (RoomPresentation.lua:809, it waits): D123
-- computes non-overlapping connected scatter goals around args.DestinationId
-- via SeatNavScatter and walks each other seat concurrently in its own context
-- via SeatNavMove (A* + string-pulling + dynamic avoidance + timeout fallback).
function Game:SeatWorldMove(nextFn, args, ...)
  local others, hero, run, s, st = self:SeatWorldFanTargets()
  if not others or type(args) ~= "table" or (args.MoverId ~= nil and args.MoverId ~= hero.ObjectId) then
    return nextFn(args, ...)
  end
  local g = rom.game
  local activeRoom = type(g) == "table" and type(self.ActiveRoom) == "function" and self:ActiveRoom(g) or nil
  if type(activeRoom) == "table" and activeRoom.Leaving == true and args.DestinationId ~= nil then
    local successDistance = args.SuccessDistance or 32
    local destX, destY = self:location(args.DestinationId)
    local destOffNav = type(g.IsLocationBlocked) == "function"
      and g.IsLocationBlocked({ Id = args.DestinationId, CheckUnits = false, PathfindersPreferAvoid = false }) == true
    for _, other in ipairs(others) do
      local oid = other.hero and other.hero.ObjectId
      if type(oid) == "number" and oid > 0 then
        local exitSpeed = 540
        local ok, err = pcall(asFan, st, SeatContext.scoped, s, run, other.hero, function()
          if type(g.SetUnitProperty) == "function" then
            pcall(g.SetUnitProperty, { DestinationId = oid, Property = "CollideWithObstacles", Value = false })
            pcall(g.SetUnitProperty, { DestinationId = oid, Property = "CollideWithUnits", Value = false })
            local curSp = nil
            if type(g.GetUnitDataValue) == "function" then
              local okSp, sp = pcall(g.GetUnitDataValue, { Id = oid, Property = "Speed" })
              if okSp and finite(sp) then curSp = sp end
            end
            exitSpeed = args.UseDefaultSpeed and 540
              or (finite(args.Speed) and args.Speed)
              or ((curSp and curSp > 0) and curSp or 540)
            pcall(g.SetUnitProperty, { DestinationId = oid, Property = "Speed", Value = exitSpeed })
          end
          if finite(destX) and finite(destY) then
            local ox0, oy0 = self:location(oid)
            if finite(ox0) and finite(oy0) then
              local ang0 = vectorAngleDeg(destX - ox0, destY - oy0)
              if ang0 and type(g.SetGoalAngle) == "function" then
                pcall(g.SetGoalAngle, { Id = oid, Angle = ang0, CompleteAngle = true })
              end
            end
          end
          -- Determine upfront from C++ terrain geometry whether args.DestinationId (e.g. HeroExit)
          -- lies outside the room's walkable NavMesh (`destOffNav == true`). On walkable NavMesh,
          -- run native Unit::Move directly; off-NavMesh, drive collision-free portal motion from
          -- Frame 0 at the unit's live Speed without issuing a NavMesh-clamped Move first.
          if not destOffNav then
            if type(g.Move) == "function" then
              g.Move({
                Id = oid,
                DestinationId = args.DestinationId,
                SuccessDistance = successDistance,
                ContinueToGoal = args.ContinueToGoal ~= false,
              })
            end
          elseif finite(destX) and finite(destY) and type(g.thread) == "function"
            and type(g.wait) == "function" and type(g.Teleport) == "function" then
            if type(g.Stop) == "function" then
              pcall(g.Stop, { Id = oid })
            end
            if type(g.SetAnimation) == "function" then
              pcall(g.SetAnimation, { Name = "MelinoeRun", DestinationId = oid })
            end
            g.thread(function()
              local dt = 0.016
              local maxSteps = math.ceil((tonumber(args.Timeout) or 5.0) / dt)
              for _ = 1, maxSteps do
                g.wait(dt)
                if self:ActiveRoom(g) ~= activeRoom or activeRoom.Leaving ~= true then break end
                local cx, cy = self:location(oid)
                if not (finite(cx) and finite(cy)) then break end
                local rdx, rdy = destX - cx, destY - cy
                local rem = math.sqrt(rdx * rdx + rdy * rdy)
                if rem <= successDistance then break end
                local stepPx = math.min(rem, exitSpeed * dt)
                local nx = cx + (rdx / rem) * stepPx
                local ny = cy + (rdy / rem) * stepPx
                local ang = vectorAngleDeg(rdx, rdy)
                if ang then
                  if type(g.SetAngle) == "function" then
                    pcall(g.SetAngle, { Id = oid, Angle = ang })
                  end
                  if type(g.SetGoalAngle) == "function" then
                    pcall(g.SetGoalAngle, { Id = oid, Angle = ang, CompleteAngle = true })
                  end
                end
                pcall(g.Teleport, { Id = oid, OffsetX = nx, OffsetY = ny, H2TPoseStep = true })
              end
              if type(g.Stop) == "function" then
                pcall(g.Stop, { Id = oid })
              end
            end)
          end
        end)
        bump(st, ok and "fan:MoveHeroToRoomPosition" or "fanError")
        st.last = "MoveHeroToRoomPosition@seat" .. other.seat .. (ok and "(leave)" or (":" .. tostring(err):gsub("%s+", "_"):sub(1, 120)))
      end
    end
    local leaveRes = table.pack(pcall(asFan, st, nextFn, args, ...))
    if hero and hero.ObjectId then
      local fx, fy = self:location(hero.ObjectId)
      if finite(fx) and finite(fy) then
        WorldView.recordExternalDisplacement(self, hero.ObjectId, fx, fy)
      end
    end
    for _, other in ipairs(others) do
      local oid = other.hero and other.hero.ObjectId
      if type(oid) == "number" and oid > 0 then
        local ox, oy = self:location(oid)
        if finite(ox) and finite(oy) then
          WorldView.recordExternalDisplacement(self, oid, ox, oy)
        end
      end
    end
    if not leaveRes[1] then error(leaveRes[2], 0) end
    return table.unpack(leaveRes, 2, leaveRes.n)
  end
  local ax, ay
  if args.DestinationId then ax, ay = self:location(args.DestinationId) end
  local hasDestLoc = finite(ax) and finite(ay)
  local anchorSpec = hasDestLoc and { id = args.DestinationId, x = ax, y = ay }
    or { id = args.DestinationId, x = 0, y = 0, relative = true }

  local otherActors = {}
  for idx, other in ipairs(others) do
    local ox, oy = self:location(other.hero.ObjectId)
    otherActors[idx] = {
      id = other.hero.ObjectId,
      seat = other.seat,
      unitId = other.hero.ObjectId,
      x = finite(ox) and ox or nil,
      y = finite(oy) and oy or nil,
      fixed = false,
    }
  end
  local heroX, heroY = self:location(hero.ObjectId)
  local entranceAngle = finite(args.Angle) and (args.Angle % 360) or nil
  if entranceAngle == nil and hasDestLoc and finite(heroX) and finite(heroY) then
    local edx, edy = ax - heroX, ay - heroY
    if edx * edx + edy * edy > 4 then
      entranceAngle = vectorAngleDeg(edx, edy)
    end
  end
  if entranceAngle == nil then
    entranceAngle = unitFacingDeg(g, hero.ObjectId)
  end

  local solved, diag, domain = MpApi.authorityCall(self, "scatter", "solve", anchorSpec, otherActors, {
    fixedPoints = { { id = hero.ObjectId, x = hasDestLoc and ax or 0, y = hasDestLoc and ay or 0 } },
    minSep = MpApi.resolveConfig(self, "seatNavFormationMinSepPx"),
    coneAngleDeg = NavScatter.DEFAULT_CONE_DEG,
    desiredAngle = entranceAngle,
  })
  local unverifiedAutoDoor = (type(diag) == "table" and diag.autoDoorUnverified == true)
    or (type(domain) == "table" and domain.autoDoorUnverified == true)

  local inEntrance = self:InRoomEntranceScope()
  for k, other in ipairs(others) do
    local pt = solved and solved[k]
    if not unverifiedAutoDoor and not (pt and (pt.blocked or pt.autoDoorUnverified)) then
    local goalX = (hasDestLoc and pt and finite(pt.x)) and pt.x or nil
    local goalY = (hasDestLoc and pt and finite(pt.y)) and pt.y or nil
    local seatFinalAngle = args.Angle
    if seatFinalAngle == nil and args.AngleTowardId == nil and entranceAngle ~= nil then
      seatFinalAngle = NavScatter.jitterHeadingAngle(
        entranceAngle, NavScatter.DEFAULT_HEADING_JITTER_DEG, 0, 0, other.seat or other.hero.ObjectId or k)
    end
    local ok, err = pcall(SeatContext.scoped, s, run, other.hero, g.thread, asFan, st, function()
      local peerOnWalkable = inEntrance and type(g) == "table" and type(g.IsLocationBlocked) == "function"
        and g.IsLocationBlocked({ Id = other.hero.ObjectId, CheckUnits = false }) == false
      local moveArgsForPeer = args
      if peerOnWalkable and type(args) == "table" and args.DisableCollision == true then
        moveArgsForPeer = copy(args)
        moveArgsForPeer.DisableCollision = nil
      end
      MpApi.authorityCall(self, "scatter", "move", other.seat, goalX, goalY, {
        domain = hasDestLoc and domain or nil,
        moveFn = nextFn,
        moveArgs = moveArgsForPeer,
        unitId = other.hero.ObjectId,
        fallbackDestinationId = args.DestinationId,
        fallbackTeleport = inEntrance or (args.DisableCollision ~= true),
        teleportOpts = inEntrance and { silent = true } or nil,
        finalAngle = seatFinalAngle,
        faceTargetId = args.AngleTowardId,
      })
    end)
    bump(st, ok and "fan:MoveHeroToRoomPosition" or "fanError")
    st.last = "MoveHeroToRoomPosition@seat" .. other.seat .. (ok and "" or (":" .. tostring(err):gsub("%s+", "_"):sub(1, 120)))
    end
  end
  local moveRes = table.pack(pcall(asFan, st, nextFn, args, ...))
  if hero and hero.ObjectId then
    local fx, fy = self:location(hero.ObjectId)
    if finite(fx) and finite(fy) then
      WorldView.recordExternalDisplacement(self, hero.ObjectId, fx, fy)
    end
  end
  if not moveRes[1] then error(moveRes[2], 0) end
  return table.unpack(moveRes, 2, moveRes.n)
end

-- The ids of `list` without `id`.
local function without(list, id)
  local out = {}
  if type(list) == "table" then for _, v in pairs(list) do if v ~= id then out[#out + 1] = v end end end
  return out
end

-- The widened arguments: every online live seat instead of the hero. The
-- seats go to the destination side whenever the other side is one id (the
-- engine's list form on that side is the one retail uses, RoomLogic.lua:4628,
-- EnemyAILogic.lua:6050); distance is symmetric (ScaleY scales dy).
function Part.widen(args, heroId, seatIds, target)
  local mover = args.Id == heroId or contains(args.Ids, heroId)
  local dest = args.DestinationId == heroId or contains(args.DestinationIds, heroId)
  if mover == dest then return nil end
  local out = copy(args)
  if mover then
    local others = without(args.Ids, heroId)
    local singleDest = args.DestinationId
    if singleDest == nil and type(args.DestinationIds) == "table" and #args.DestinationIds == 1 then
      singleDest = args.DestinationIds[1]
    end
    if #others == 0 and singleDest ~= nil and args.DestinationNames == nil then
      out.Id, out.Ids = singleDest, nil
      out.DestinationId, out.DestinationIds = nil, seatIds
      return out
    end
    -- Retail CheckOutsideDistanceAll (sgg::ScriptAction::CheckOutsideDistanceAll)
    -- reads a single Id and dereferences null Thing* when Id is nil and only
    -- Ids is set; never strip Id for NotifyOutsideDistanceAll when the
    -- destination side cannot be swapped into Id (group name or multi-id list).
    if target == "NotifyOutsideDistanceAll" then return nil end
    local ids = others
    for _, id in ipairs(seatIds) do ids[#ids + 1] = id end
    out.Id, out.Ids = nil, ids
  else
    local ids = without(args.DestinationIds, heroId)
    for _, id in ipairs(seatIds) do ids[#ids + 1] = id end
    out.DestinationId, out.DestinationIds = nil, ids
  end
  return out
end

-- Notify*Distance*(args) (M3).
function Game:SeatWorldNotify(name, nextFn, args, ...)
  if type(args) ~= "table" then return nextFn(args, ...) end
  local st = self:SeatWorldState()
  if inFan(st) then return nextFn(args, ...) end
  local hero, _, s = self:SeatWorldHero()
  if not hero or not (SeatContext.inWorld(s) or self:SeatBlockInAll()) then return nextFn(args, ...) end
  local seats = self:SeatWorldSeats()
  if #seats < 2 then return nextFn(args, ...) end
  local ids = {}
  for _, entry in ipairs(seats) do ids[#ids + 1] = entry.hero.ObjectId end
  local target = Part.NOTIFY[name]
  local widened = Part.widen(args, hero.ObjectId, ids, target)
  if not widened then return nextFn(args, ...) end
  local g = rom.game
  local fn = target == name and nextFn or (Hooks.original(self:Hooks(), g, target) or g[target])
  if target == "NotifyOutsideDistanceAll" and widened.Id ~= nil then
    if type(g.IdExists) == "function" and g.IdExists({ Id = widened.Id }) == false then return nil end
    if widened.Notify ~= nil then
      st.outsideById = st.outsideById or {}
      local set = st.outsideById[widened.Id]
      if not set then set = {}; st.outsideById[widened.Id] = set end
      set[widened.Notify] = true
    end
  end
  bump(st, target == "NotifyWithinDistanceAny" and "notifyAny" or "notifyAll")
  st.last = name .. ">" .. target .. ":" .. tostring(args.Notify)
  return fn(widened, ...)
end

-- Retail sgg::ScriptAction::CheckOutsideDistanceAll dereferences World::GetThing(Id)
-- without a null check (Thing::GetLocation at +0x29ed1a). When widening turns
-- NotifyOutsideDistance (e.g. FogAI on FogEmitter2) or a single-id distance
-- trigger into NotifyOutsideDistanceAll with a destroyable Id, cancel any
-- pending notify for that Id before Kill/Destroy frees the native Thing.
function Game:SeatWorldCancelOutside(id)
  if id == nil then return end
  local st = self.seatWorld
  local byId = st and st.outsideById
  local set = byId and byId[id]
  if not set then return end
  byId[id] = nil
  local g = rom.game
  if type(g.CancelNotify) == "function" then
    for notifyName in pairs(set) do
      pcall(g.CancelNotify, { Name = notifyName })
      bump(st, "cancelOutside")
    end
  end
end

function Game:SeatWorldDestroy(nextFn, args, ...)
  if type(args) == "table" then
    if args.Id ~= nil then self:SeatWorldCancelOutside(args.Id) end
    if type(args.Ids) == "table" then
      for _, id in pairs(args.Ids) do self:SeatWorldCancelOutside(id) end
    end
  end
  return nextFn(args, ...)
end

function Game:SeatWorldKill(nextFn, victim, ...)
  if type(victim) == "table" and victim.ObjectId ~= nil then
    self:SeatWorldCancelOutside(victim.ObjectId)
  end
  return nextFn(victim, ...)
end

function Game:SeatWorldThread(nextFn, func, ...)
  if type(func) ~= "function" or not self:InRoomEntranceScope() then
    return nextFn(func, ...)
  end
  local st = self:SeatWorldState()
  if inFan(st) then return nextFn(func, ...) end
  local g = rom and rom.game
  if type(g) == "table" and (func == g.SetAI or func == g.StagedAI) then
    return nextFn(func, ...)
  end
  local function wrapped(...)
    self:EnterRoomEntranceScope(1)
    local results = table.pack(pcall(func, ...))
    self:EnterRoomEntranceScope(-1)
    if not results[1] then error(results[2], 0) end
    return table.unpack(results, 2, results.n)
  end
  return nextFn(TaskAlias.wrap(wrapped, func), ...)
end

function Game:SeatWorldHooks()
  local specs = {
    { "ReloadAmmo", function(nextFn, ...) return self:SeatWorldReload(nextFn, ...) end },
    { "ClearEffect", function(nextFn, ...) return self:SeatWorldClear(nextFn, ...) end },
    { "ApplyEffect", function(nextFn, ...) return self:SeatWorldApply(nextFn, ...) end },
    { "SetAlpha", function(nextFn, ...) return self:SeatWorldAlpha(nextFn, ...) end },
    { "SetGoalAngle", function(nextFn, ...) return self:SeatWorldGoalAngle(nextFn, ...) end },
    { "SetUnitProperty", function(nextFn, ...) return self:SeatWorldUnitProperty(nextFn, ...) end },
    { "FireWeaponFromUnit", function(nextFn, ...) return self:SeatWorldFireWeapon(nextFn, ...) end },
    { "Teleport", function(nextFn, ...) return self:SeatWorldTeleport(nextFn, ...) end },
    { "MoveHeroToRoomPosition", function(nextFn, ...) return self:SeatWorldMove(nextFn, ...) end },
    { "Destroy", function(nextFn, ...) return self:SeatWorldDestroy(nextFn, ...) end },
    { "Kill", function(nextFn, ...) return self:SeatWorldKill(nextFn, ...) end },
    { "thread", function(nextFn, ...) return self:SeatWorldThread(nextFn, ...) end },
  }
  for _, name in ipairs(Part.FLAG_PRIMITIVES) do
    specs[#specs + 1] = { name, function(nextFn, ...) return self:SeatWorldFlag(name, nextFn, ...) end }
  end
  for name in pairs(Part.NOTIFY) do
    specs[#specs + 1] = { name, function(nextFn, ...) return self:SeatWorldNotify(name, nextFn, ...) end }
  end
  return specs
end

-- The retail world time scale now: the player multiplier and the simulation speed.
function Game:SeatTimeScale()
  local g = rom.game
  local player = 1
  if type(g.GetPlayerGameplayElapsedTimeMultiplier) == "function" and type(g.SessionState) == "table"
    and type(g.SessionState.PlayerGameplaySlows) == "table" then
    local ok, v = pcall(g.GetPlayerGameplayElapsedTimeMultiplier)
    if ok and type(v) == "number" and v == v then player = v end
  end
  local sim = 1
  local changes = type(g.MapState) == "table" and g.MapState.SimSpeedChanges
  if type(changes) == "table" then
    for _, change in pairs(changes) do
      local f = type(change) == "table" and tonumber(change.Fraction) or nil
      if f and f < sim then sim = f end
    end
  end
  return math.max(0, player), math.max(0, sim)
end

-- snap2 room.tm: the seats' units' time scale while below 1, else nil.
function Game:SeatTimeScaleView()
  local player, sim = self:SeatTimeScale()
  local tm = math.floor(player * sim * 1000 + 0.5) / 1000
  if tm < 1 then return tm end
end

-- Every other seat's unit at the player multiplier retail gives HeroTeam
-- (authority step; applied when it changes, or for a unit not yet at it).
function Game:UpdateSeatTimeScale()
  local s = self.seatContext
  if not self.session or not Session.isAuthority(self.session) or not SeatContext.active(s) then return end
  local st = self:SeatWorldState()
  local player = self:SeatTimeScale()
  st.timeApplied = st.timeApplied or {}
  st.timePlayer = player
  local g = rom.game
  for seat, hero in pairs(s.seats or {}) do
    local id = hero.ObjectId
    if seat ~= s.stockSeat and id ~= nil and (st.timeApplied[id] or 1) ~= player and type(g.SetThingProperty) == "function" then
      local ok = pcall(g.SetThingProperty, { Property = "ElapsedTimeMultiplier", Value = player, ValueChangeType = "Absolute",
        DataValue = false, DestinationId = id })
      if ok then
        st.timeApplied[id] = player
        bump(st, "timeApply")
        st.timeLast = ("seat%d:%s"):format(seat, tostring(player))
      end
    end
  end
end

function Game:SeatWorldLines()
  local st = self:SeatWorldState()
  local keys = {}
  for key in pairs(st.n) do keys[#keys + 1] = key end
  table.sort(keys)
  local counts = {}
  for _, key in ipairs(keys) do counts[#counts + 1] = key .. "=" .. st.n[key] end
  local player, sim = self:SeatTimeScale()
  return { ("seatWorld last=%s %s"):format(st.last and st.last:gsub("%s", "_") or "none",
    #counts > 0 and table.concat(counts, " ") or "none"),
    ("seatTimeScale player=%s sim=%s tm=%s applied=%s"):format(tostring(player), tostring(sim),
      tostring(self:SeatTimeScaleView() or 1), tostring(st.timeLast or "none")) }
end

return Part
