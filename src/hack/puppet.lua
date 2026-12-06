-- Guest view puppets: real engine Things that only show the authority's world.
--
--   unit  SpawnUnit without SetupUnit: the stock model and animations, no Lua
--         combat registration and no AI.
--   hero  BlankObstacle with GrannyModel=Melinoe_Mesh (as the nameplate replica).
--   obj   a map object with the same native id and a readable, equal name is
--         driven in place (made unusable and removed from the local gameplay
--         registries); any other object (a reward) is a SpawnObstacle of its
--         name when the stock data knows it, else a BlankObstacle.
-- Resource names are checked against the stock data before they reach the
-- engine: a unit only spawns when EnemyData or UnitSetData knows its name.
-- Animation names cannot be checked in Lua (SJSON data); they only go to
-- SetAnimation/CreateAnimation of view-owned Things and are counted.
--   proj  D097 harmless native projectile via CreateProjectileFromUnit; when
--         unavailable (offline Lua tests), falls back to a minimal isolated
--         BlankObstacle carrying SJSON Thing.Graphic/Scale/GroupName.
-- Every spawned puppet is isolated: no unit collision, StopsProjectiles off,
-- out of the gameplay teams, not useable, invulnerable.
-- Puppets are keyed by the authority entity key k. A new room instance
-- destroys them all; a new local map load forgets them (the scene unload
-- already destroyed the Things and their ids may be reused).

local SeatContext = import("hack/seat_context.lua")
local Nameplates = import("hack/nameplates.lua")
local NetBudget = import("protocol/net_budget.lua")
local Present = import("client/present.lua")

local Puppet = {}

Puppet.HERO_SCALE = 0.7 -- same as the nameplate replica of Melinoe_Mesh (BlankObstacle fallback)
Puppet.HERO_SNAP_DIST = 180 -- px: native H2TGuest teleports directly above this error or on explicit tp
Puppet.HERO_MOVE_DEADZONE = 10 -- px: below this distance, native H2TGuest releases stick to stop/idle
Puppet.HERO_FULL_STICK_DIST = 28 -- px: above this distance, native H2TGuest runs at full stick magnitude
Puppet.NATIVE_HERO_FALLBACK_FRAMES = 45 -- frames (~0.75s @ 60fps) before pending nativeHero falls back to BlankObstacle
Puppet.EXTRAPOLATE_MAX_MS = NetBudget.EXTRAPOLATE_MAX_MS -- 250 ms: freeze puppet pose past stale timeout (D137 §3.1)
Puppet.OBSTACLE_EXTRAPOLATE_MAX_MS = NetBudget.OBSTACLE_EXTRAPOLATE_MAX_MS -- 35 ms: obstacle-clamped extrapolation cap
Puppet.TEAMS = { "EnemyTeam", "HeroTeam" }
Puppet.TEMP_FX_TTL = 6
local nextNativeToken = 0

-- D097: sanitized DataProperties for guest-side harmless visual native
-- projectiles (CreateProjectileFromUnit). Every damage, collision, knockback,
-- status-effect, defense-interaction, and on-death spawn field is disabled.
Puppet.HARMLESS_PROJECTILE = {
  Damage = 0,
  ArmedExpirationDamage = 0,
  CanHitWithoutDamage = false,
  AffectsEnemies = false,
  AffectsFriends = false,
  AffectsSelf = false,
  CheckUnitImpact = false,
  CheckObstacleImpact = false,
  CheckObstacleImpactOnDetonation = false,
  CheckProjectileImpact = false,
  ImpactVelocity = 0,
  InvulnerableImpactOwnerVelocity = 0,
  SelfImpactVelocityMultiplier = 0,
  CanBeReflected = false,
  CanBeProjectileDefenseDestroyed = false,
  CanBeProjectileDefenseDestroyedByLayer = "null",
  ProjectileDefenseRadius = 0,
  UseDetonationForProjectileDefense = false,
  DeflectProjectiles = false,
  DetonatesProjectilesOnLayer = false,
  SpawnCount = 0,
  FizzleOldSpawnsOnDetonate = false,
  ClearEffects = true,
  ClearOnAttackEffects = true,
  NumJumps = 0,
}

function Puppet.harmlessProjectileData(attachToOwner)
  local copy = {}
  for k, v in pairs(Puppet.HARMLESS_PROJECTILE) do copy[k] = v end
  copy.DieWithOwner = attachToOwner == true
  return copy
end

function Puppet.new()
  return { byKey = {}, byId = {}, loaded = {}, inst = nil, mapLoad = nil, mapState = nil,
    spawned = 0, destroyed = 0, rebuilds = 0, failures = {}, refused = {},
    endedProj = {}, tempFxAnchors = {},
    nativeSlots = {}, nativeHeroesSpawned = 0, nativeHeroesRetired = 0, nativeHeroSubmits = 0,
    nativeHeroFallbacks = 0, puppetsFrozen = 0,
    nativeProjSpawned = 0, nativeProjExpired = 0, nativeProjFallback = 0,
    reticlesSpawned = 0, worldFxPlayed = 0, betweenPlayed = 0 }
end

function Puppet.nativeData(state)
  if type(state) == "table" and type(state.native) == "table" then return state.native end
  if type(rom) == "table" and type(rom.data) == "table" then return rom.data end
  return nil
end

function Puppet.nativeHeroSupported(state)
  local native = Puppet.nativeData(state)
  return type(native) == "table" and type(native.h2t_guest_owner) == "function"
    and type(native.h2t_guest_capacity) == "function"
    and type(native.register_file_redirect) == "function"
end

local function callNative(native, slot, name, ...)
  if not native or type(native[name]) ~= "function" then return nil end
  local args = table.pack(...)
  args[args.n + 1] = slot
  return native[name](table.unpack(args, 1, args.n + 1))
end

local function refused(state, why)
  state.refused = state.refused or {} -- a state from before a hot reload
  state.refused[why] = (state.refused[why] or 0) + 1
end

-- A unit name the stock data defines (EnemyData or a UnitSetData set).
function Puppet.knownUnit(g, name)
  if type(name) ~= "string" then return false end
  if type(g.EnemyData) == "table" and type(g.EnemyData[name]) == "table" then return true end
  if type(g.UnitSetData) == "table" then
    for _, set in pairs(g.UnitSetData) do
      if type(set) == "table" and type(set[name]) == "table" then return true end
    end
  end
  return false
end

-- An obstacle, loot or consumable name the stock data defines.
function Puppet.knownObject(g, name)
  if type(name) ~= "string" then return false end
  for _, data in ipairs({ "ObstacleData", "LootData", "ConsumableData" }) do
    if type(g[data]) == "table" and type(g[data][name]) == "table" then return true end
  end
  return false
end

local function present(g, id)
  return type(id) == "number" and id > 0 and g.IdExists({ Id = id }) == true
end

local function try(state, label, fn, args)
  if type(fn) ~= "function" then
    state.failures[label] = "missing"
    if state.report then state.report(label .. " missing") end
    return false
  end
  local ok, reason = pcall(fn, args)
  if not ok then
    state.failures[label] = tostring(reason):gsub("[%z\1-\31\127]", " "):sub(1, 160)
    if state.report then state.report(label .. " failed: " .. state.failures[label]) end
    return false
  end
  return true
end

-- A map object taken over by the view: not usable, in no local registry.
function Puppet.disarm(state, g, id)
  local done = try(state, "UseableOff", g.UseableOff, { Id = id })
  local map = g.MapState
  if type(map) == "table" then
    for _, name in ipairs({ "ActiveObstacles", "RoomRequiredObjects" }) do
      if type(map[name]) == "table" then map[name][id] = nil end
    end
  end
  if type(g.LootObjects) == "table" then g.LootObjects[id] = nil end
  return { useable = done }
end

-- Applies every isolation switch and records which ones the engine accepted.
function Puppet.isolate(state, g, id, unit)
  local done = {}
  if unit then
    done.collideObstacles = try(state, "SetUnitProperty", g.SetUnitProperty,
      { DestinationId = id, Property = "CollideWithObstacles", Value = false })
    done.collideUnits = try(state, "SetUnitProperty", g.SetUnitProperty,
      { DestinationId = id, Property = "CollideWithUnits", Value = false })
  end
  done.stopsProjectiles = try(state, "SetThingProperty", g.SetThingProperty,
    { DestinationId = id, Property = "StopsProjectiles", Value = false })
  done.teams = try(state, "RemoveFromGroup", g.RemoveFromGroup, { Id = id, Names = Puppet.TEAMS })
  done.useable = try(state, "UseableOff", g.UseableOff, { Id = id })
  -- SetInvulnerable is a unit action: on an obstacle (BlankObstacle) the
  -- retail engine crashes in Thing::RunScriptAction. Obstacles take no damage.
  if unit then done.invulnerable = try(state, "SetInvulnerable", g.SetInvulnerable, { Id = id }) end
  return done
end

local function loadPackages(state, g, name)
  if state.loaded[name] then return end
  state.loaded[name] = true
  try(state, "LoadPackages", g.LoadPackages, { Name = name })
  local data = type(g.EnemyData) == "table" and g.EnemyData[name]
  if type(data) == "table" and data.LoadPackages then
    try(state, "LoadPackages", g.LoadPackages, { Names = data.LoadPackages })
  end
end

-- H2TView marks a view spawn for the guest gate's spawn watch (Gate.SPAWN_WATCH
-- strips it before the engine sees the arguments).
local function spawnObstacle(g, name, x, y, group)
  return g.SpawnObstacle({ Name = name, Group = group or "Standing", LocationX = x, LocationY = y, H2TView = true })
end

local function spawnTempFxAnchor(state, g, x, y, group, time)
  local id = spawnObstacle(g, "BlankObstacle", x, y, group or "Standing")
  if not present(g, id) then return nil end
  Puppet.isolate(state, g, id, false)
  state.tempFxAnchors = state.tempFxAnchors or {}
  local rec = { id = id, born = type(time) == "number" and time or 0 }
  state.tempFxAnchors[#state.tempFxAnchors + 1] = rec
  state.byId[id] = rec
  return id
end

function Puppet.sweepTempAnchors(state, g, time, tick)
  if type(time) == "number" then state.lastUpdateTime = time end
  local list = state.tempFxAnchors
  if not list or #list == 0 then return end
  if tick ~= nil and state._lastSweepTick == tick then return end
  state._lastSweepTick = tick
  local keep = {}
  for _, rec in ipairs(list) do
    local expired = type(time) == "number" and (time - rec.born) > Puppet.TEMP_FX_TTL
    if expired or not present(g, rec.id) then
      if present(g, rec.id) and type(g.Destroy) == "function" then pcall(g.Destroy, { Id = rec.id }) end
      state.byId[rec.id] = nil
    else
      keep[#keep + 1] = rec
    end
  end
  state.tempFxAnchors = keep
end

-- Only an existing local id whose name reads back equal to the authority's.
local function nativeObject(state, g, ent)
  if not present(g, ent.id) or state.byId[ent.id] then return false end
  if type(g.GetName) ~= "function" or type(ent.n) ~= "string" then return false end
  local ok, name = pcall(g.GetName, { Id = ent.id })
  return ok and name == ent.n
end

-- What an entity needs before it can be shown: a unit its stock name, a
-- spawned object its name and place; a map object only its native id.
function Puppet.drawable(ent)
  if ent.c == "obj" and ent.id then return true end
  local placed = type(ent.x) == "number" and type(ent.y) == "number"
  if ent.c == "hero" or ent.c == "fx" then return placed end
  return placed and type(ent.n) == "string"
end

local spawnProjectile

local function nativeCapacity(native)
  if type(native) == "table" and type(native.h2t_guest_capacity) == "function" then
    local ok, cap = pcall(native.h2t_guest_capacity)
    if ok and type(cap) == "number" and cap >= 2 then return math.floor(cap) end
  end
  return 2
end

-- Local native slot allocation on a guest process: slot 1 is always reserved
-- for the local hero (lane 0 / h2t_local_pad); peer H2TGuest hero units take
-- slots 2..capacity (lanes 1..3) so they never touch local input.
local function allocateNativeSlot(state, native, key)
  state.nativeSlots = state.nativeSlots or {}
  local cap = nativeCapacity(native)
  for slot = 2, cap do
    if state.nativeSlots[slot] == key then return slot end
  end
  for slot = 2, cap do
    if state.nativeSlots[slot] == nil then
      state.nativeSlots[slot] = key
      return slot
    end
  end
end

local function releaseSpawnMarker(state, g, p)
  local marker = p and p.spawnMarker
  if not marker then return end
  p.spawnMarker = nil
  if state.byId and state.byId[marker] == p then state.byId[marker] = nil end
  if present(g, marker) and type(g.Destroy) == "function" then
    pcall(g.Destroy, { Id = marker })
  end
end

local function findNativeHeroSpawnPoint(state, g, p, hostId, x, y)
  local function tryAt(px, py)
    if type(px) ~= "number" or type(py) ~= "number" then return nil end
    local marker = spawnObstacle(g, "InvisibleTarget", px, py, "Scripting")
    if not present(g, marker) then return nil end
    local blocked = false
    if type(g.IsLocationBlocked) == "function" then
      local ok, res = pcall(g.IsLocationBlocked, { Id = marker, CheckUnits = true })
      if ok and res == true then blocked = true end
    end
    if blocked then
      if type(g.Destroy) == "function" then pcall(g.Destroy, { Id = marker }) end
      return nil
    end
    state.byId[marker] = p
    return marker
  end
  local id = tryAt(x, y)
  if id then return id end
  local anchors = {}
  if type(x) == "number" and type(y) == "number" then anchors[#anchors + 1] = { x, y, { 80, 144, 224 } } end
  if present(g, hostId) and type(g.GetLocation) == "function" then
    local ok, pt = pcall(g.GetLocation, { Id = hostId })
    if ok and type(pt) == "table" and type(pt.X) == "number" and type(pt.Y) == "number" then
      anchors[#anchors + 1] = { pt.X, pt.Y, { 112, 192, 272 } }
    end
  end
  for _, anchorInfo in ipairs(anchors) do
    local ax, ay, radii = anchorInfo[1], anchorInfo[2], anchorInfo[3]
    for _, r in ipairs(radii) do
      for oct = 0, 7 do
        local ang = oct * math.pi / 4
        id = tryAt(math.floor(ax + r * math.cos(ang) + 0.5), math.floor(ay + r * math.sin(ang) + 0.5))
        if id then return id end
      end
    end
  end
end

local function ensureGuestResource(state, native)
  if state.guestResource then return true end
  local modPath = (type(state.modPath) == "string" and state.modPath)
    or (type(_PLUGIN) == "table" and _PLUGIN.plugins_mod_folder_path)
    or nil
  if not modPath then return false end
  local ok = pcall(native.register_file_redirect, "Maps/bin/H2TGuest.thing_bin", modPath .. "/hack/H2TGuest.bin")
  if ok then state.guestResource = true end
  return ok
end

local function retireNativeHero(state, g, p)
  releaseSpawnMarker(state, g, p)
  local native = Puppet.nativeData(state)
  if native then
    if p.nativeToken and p.publication and p.nativeLoad and type(native.h2t_guest_connection) == "function" then
      pcall(callNative, native, p.nativeSlot, "h2t_guest_connection", p.nativeLoad, p.publication, p.nativeToken, false)
    end
    if type(native.h2t_guest_owner) == "function" and p.nativeLoad then
      pcall(native.h2t_guest_owner, 0, p.nativeLoad, 0, false, 0, p.nativeSlot, false)
    end
  end
  if state.nativeSlots and p.nativeSlot and state.nativeSlots[p.nativeSlot] == p.k then
    state.nativeSlots[p.nativeSlot] = nil
  end
  if p.id and state.byId[p.id] == p then state.byId[p.id] = nil end
  if p.id and state.gate and type(state.gate.nativeHeroIds) == "table" then
    state.gate.nativeHeroIds[p.id] = nil
  end
  p.nativeToken, p.nativeReady, p.driving = nil, false, false
  state.nativeHeroesRetired = (state.nativeHeroesRetired or 0) + 1
end

local function submitNativeHeroMove(state, p, mx, my)
  if not p.nativeHero or p.pending or not p.nativeReady or not p.nativeToken then return false end
  local native = Puppet.nativeData(state)
  if not native or type(native.h2t_guest_submit) ~= "function" then return false end
  local len = math.sqrt(mx * mx + my * my)
  if len > 1 then mx, my = mx / len, my / len end
  p.nativeSeq = (p.nativeSeq or 0) + 1
  local ok, accepted = pcall(callNative, native, p.nativeSlot, "h2t_guest_submit",
    p.nativeLoad, p.publication, p.nativeToken, p.nativeSeq, mx, my, 0, 0, 0)
  if ok and accepted then
    state.nativeHeroSubmits = (state.nativeHeroSubmits or 0) + 1
    p.lastMoveX, p.lastMoveY = mx, my
    return true
  end
  return false
end

local TERMINAL_NATIVE_STATUS = {
  ["requires stock AllowControlHotSwap=false"] = true,
  ["guest resource unavailable"] = true,
  ["owner call failed"] = true,
  ["stock Player table already initialized without reserve"] = true,
  ["all native playable controller lanes reserved"] = true,
  ["guest SDL device unavailable"] = true,
  ["host seat uses original owner"] = true,
}

local function spawnFallbackHero(state, g, p, x, y)
  local id = spawnObstacle(g, "BlankObstacle", x or 0, y or 0)
  if not present(g, id) then return false end
  g.SetThingProperty({ DestinationId = id, Property = "GrannyModel", Value = "Melinoe_Mesh" })
  g.SetScale({ Id = id, Fraction = Puppet.HERO_SCALE })
  p.id = id
  p.x, p.y, p.a = nil, nil, nil
  p.clip, p.sr = nil, nil
  state.byId[id] = p
  state.spawned = state.spawned + 1
  p.isolation = Puppet.isolate(state, g, id, false)
  if state.report then state.report(("spawned k=%s id=%d"):format(p.k, id)) end
  Puppet.anim(state, g, p, "MelinoeIdle")
  return true
end

local function fallbackNativeHero(state, g, p, ent)
  local reason = p.nativeStatus or "pending timeout"
  local sx = p.x or (ent and ent.x) or 0
  local sy = p.y or (ent and ent.y) or 0
  releaseSpawnMarker(state, g, p)
  local native = Puppet.nativeData(state)
  if native and type(native.h2t_guest_owner) == "function" and p.nativeLoad then
    pcall(native.h2t_guest_owner, 0, p.nativeLoad, 0, false, 0, p.nativeSlot, false)
  end
  if state.nativeSlots and p.nativeSlot and state.nativeSlots[p.nativeSlot] == p.k then
    state.nativeSlots[p.nativeSlot] = nil
  end
  if p.id and state.byId[p.id] == p then state.byId[p.id] = nil end
  if p.id and state.gate and type(state.gate.nativeHeroIds) == "table" then
    state.gate.nativeHeroIds[p.id] = nil
  end
  p.id = nil
  p.nativeHero = false
  p.pending = false
  p.nativeFallback = true
  p.nativeFallbackReason = reason
  p.nativeSlot = nil
  p.nativeLoad = nil
  p.nativeHost = nil
  p.nativePendingFrames = nil
  p.nativeToken, p.nativeReady, p.driving = nil, false, false
  state.nativeHeroFallbacks = (state.nativeHeroFallbacks or 0) + 1
  if state.report then
    state.report(("fallback nativeHero k=%s reason=%s count=%d"):format(
      tostring(p.k), tostring(reason):gsub("%s+", "_"), state.nativeHeroFallbacks))
  end
  return spawnFallbackHero(state, g, p, sx, sy)
end

local function stepNativeHero(state, g, p, ent)
  local native = Puppet.nativeData(state)
  if not native or type(native.h2t_guest_owner) ~= "function" then return false end
  local load = g.SessionState and g.SessionState.MapLoads
  if type(load) ~= "number" or load ~= p.nativeLoad or not present(g, p.nativeHost) then
    return false
  end
  local result
  if p.pending then
    p.nativePendingFrames = (p.nativePendingFrames or 0) + 1
    local limit = (type(state.nativeHeroFallbackFrames) == "number" and state.nativeHeroFallbackFrames)
      or Puppet.NATIVE_HERO_FALLBACK_FRAMES
    local function maybeFallback()
      if TERMINAL_NATIVE_STATUS[p.nativeStatus] or p.nativePendingFrames > limit then
        return fallbackNativeHero(state, g, p, ent)
      end
      return true
    end
    if not ensureGuestResource(state, native) then
      p.nativeStatus = "guest resource unavailable"
      return maybeFallback()
    end
    if not p.spawnMarker or not present(g, p.spawnMarker) or p.nativeStatus == "stock spawn point blocked" then
      releaseSpawnMarker(state, g, p)
      p.spawnMarker = findNativeHeroSpawnPoint(state, g, p, p.nativeHost, p.x or ent.x, p.y or ent.y)
    end
    if not p.spawnMarker then
      p.nativeStatus = "waiting for unblocked spawn point"
      return maybeFallback()
    end
    local okCall, res = pcall(callNative, native, p.nativeSlot, "h2t_guest_owner", p.nativeHost, p.nativeLoad, p.spawnMarker, true, 1)
    if not okCall or type(res) ~= "table" then
      p.nativeStatus = "owner call failed"
      return maybeFallback()
    end
    result = res
    p.nativeStatus = result.status or "none"
    if type(result.id) == "number" and result.id > 0 then
      releaseSpawnMarker(state, g, p)
      p.id, p.publication, p.pending = result.id, result.publication, false
      p.nativePendingFrames = nil
      p.nativeSeq, p.nativeToken, p.nativeReady, p.driving = 0, nil, false, false
      state.byId[p.id] = p
      if state.gate then
        state.gate.nativeHeroIds = state.gate.nativeHeroIds or {}
        state.gate.nativeHeroIds[p.id] = true
      end
      state.spawned = state.spawned + 1
      state.nativeHeroesSpawned = (state.nativeHeroesSpawned or 0) + 1
      p.isolation = Puppet.isolate(state, g, p.id, true)
      if state.report then state.report(("spawned nativeHero k=%s slot=%d id=%d"):format(p.k, p.nativeSlot, p.id)) end
      local tx, ty, ta = p.x or ent.x, p.y or ent.y, p.a or ent.a
      if type(tx) == "number" and type(ty) == "number" and type(g.Teleport) == "function" then
        pcall(g.Teleport, { Id = p.id, OffsetX = tx, OffsetY = ty })
      end
      if type(ta) == "number" and type(g.SetGoalAngle) == "function" then
        pcall(g.SetGoalAngle, { Id = p.id, Angle = ta, CompleteAngle = true })
      end
    else
      return maybeFallback()
    end
  else
    if not present(g, p.id) then return false end
    local okCall, res = pcall(callNative, native, p.nativeSlot, "h2t_guest_owner", p.nativeHost, p.nativeLoad, 0, true, 1)
    if not okCall or type(res) ~= "table" then return false end
    result = res
    p.nativeStatus = result.status or "none"
    if result.id ~= p.id or (result.publication and result.publication ~= p.publication) then
      return false
    end
  end
  if result.inputBound then
    if not p.nativeToken and type(native.h2t_guest_connection) == "function" then
      nextNativeToken = nextNativeToken + 1
      local token = nextNativeToken
      local okConn, connected = pcall(callNative, native, p.nativeSlot, "h2t_guest_connection",
        p.nativeLoad, p.publication, token, true)
      if okConn and connected then
        p.nativeToken, p.nativeReady = token, false
      end
    end
    if p.nativeToken and not p.nativeReady and type(native.h2t_guest_clear) == "function" then
      local okClr, cleared = pcall(callNative, native, p.nativeSlot, "h2t_guest_clear", p.publication, p.nativeToken)
      if okClr and cleared == true then p.nativeReady = true end
    end
  else
    p.nativeToken, p.nativeReady, p.driving = nil, false, false
  end
  return true
end

local function create(state, g, ent, anchor, time)
  local p = { k = ent.k, c = ent.c, n = ent.n, sub = ent.sub, authorityId = ent.id, animCalls = 0, clips = {} }
  if ent.c == "obj" and nativeObject(state, g, ent) then
    -- A map object: never created or destroyed by the view.
    p.id, p.native = ent.id, true
    try(state, "Activate", g.Activate, { Id = ent.id })
    p.isolation = Puppet.disarm(state, g, ent.id)
    Puppet.nativeBody(state, g, p, ent.st)
    Puppet.interactPrompt(state, g, p, ent.st)
    return p
  end
  if ent.c == "obj" and not (ent.n and ent.x and ent.y) then
    refused(state, "objNotNative")
    return nil
  end
  if ent.c == "unit" and not Puppet.knownUnit(g, ent.n) then
    refused(state, "unknownUnit")
    return nil
  end
  if ent.c == "proj" then
    return spawnProjectile(state, g, ent.k, ent, true, time)
  end
  if ent.c == "fx" then
    local grp = type(ent.g) == "string" and ent.g or "FX_Terrain_Top"
    local id = spawnObstacle(g, "BlankObstacle", ent.x, ent.y, grp)
    if not present(g, id) then return nil end
    p.id, p.group = id, grp
    state.byId[id] = p
    state.spawned = state.spawned + 1
    state.reticlesSpawned = (state.reticlesSpawned or 0) + 1
    p.isolation = Puppet.isolate(state, g, id, false)
    return p
  end
  local x, y = ent.x or 0, ent.y or 0
  local id
  -- Creation is rare; the log line orders native calls before any engine fault.
  if state.report then state.report(("spawn k=%s c=%s n=%s"):format(ent.k, ent.c, tostring(ent.n))) end
  if ent.c == "unit" then
    loadPackages(state, g, ent.n)
    id = g.SpawnUnit({ Name = ent.n, Group = "Standing", DestinationId = anchor, H2TView = true })
  elseif ent.c == "hero" then
    -- D101: spawn peer heroes as real isolated H2TGuest PlayerUnits whenever
    -- the native DLL is present (identical to authority seats 2..4, differing
    -- from the local hero only in taking no local input). Offline Lua tests
    -- without the native DLL gracefully fall back to BlankObstacle.
    if Puppet.nativeHeroSupported(state) then
      local native = Puppet.nativeData(state)
      local taskHero = SeatContext.taskHero(g)
      local hostId = (present(g, state.ownHero) and state.ownHero)
        or (present(g, anchor) and anchor)
        or (type(taskHero) == "table" and present(g, taskHero.ObjectId) and taskHero.ObjectId)
        or nil
      local load = g.SessionState and g.SessionState.MapLoads
      local slot = hostId and type(load) == "number" and load > 0 and allocateNativeSlot(state, native, ent.k) or nil
      if slot then
        p.nativeHero = true
        p.nativeSlot = slot
        p.nativeLoad = load
        p.nativeHost = hostId
        p.pending = true
        p.x, p.y, p.a = x, y, ent.a
        if not stepNativeHero(state, g, p, ent) then return nil end
        return p
      end
    end
    if not spawnFallbackHero(state, g, p, x, y) then return nil end
    return p
  else
    local ok
    if Puppet.knownObject(g, ent.n) then
      ok, id = pcall(spawnObstacle, g, ent.n, x, y)
    else
      refused(state, "unknownObject")
    end
    if not ok or not present(g, id) then id = spawnObstacle(g, "BlankObstacle", x, y) end
  end
  if not present(g, id) then return nil end
  p.id = id
  state.byId[id] = p
  state.spawned = state.spawned + 1
  p.isolation = Puppet.isolate(state, g, id, ent.c == "unit")
  if ent.c == "obj" then Puppet.interactPrompt(state, g, p, ent.st) end
  if state.report then state.report(("spawned k=%s id=%d"):format(ent.k, id)) end
  if ent.c == "hero" then Puppet.anim(state, g, p, "MelinoeIdle") end
  return p
end

-- Seat labels (docs/guest-view.md): a peer hero puppet carries the seat's
-- name label, the local hero the seat arrow, both made by hack/nameplates.lua
-- and attached to that Thing. A label goes with its Thing.
local function dropLabel(g, label)
  if label and present(g, label.id) and type(g.Destroy) == "function" then pcall(g.Destroy, { Id = label.id }) end
end

local function makeLabel(state, g, target, text, kind)
  local add = kind == "arrow" and Nameplates.addArrow or Nameplates.addLabel
  local ok, id = pcall(add, g, target, text)
  if not ok or not present(g, id) then
    state.failures["label " .. kind] = tostring(id):gsub("[%z\1-\31\127]", " "):sub(1, 160)
    return nil
  end
  state.labelsMade = (state.labelsMade or 0) + 1
  return { id = id, text = text, attachedTo = target, kind = kind }
end

-- The name label of a peer hero puppet; replaced when the name changes and
-- removed when the seat has no name any more.
function Puppet.label(state, g, p, text)
  if not p or not present(g, p.id) then return end
  if type(text) ~= "string" then
    if p.label then
      dropLabel(g, p.label)
      p.label = nil
      state.labelsDropped = (state.labelsDropped or 0) + 1
    end
    return
  end
  local label = p.label
  if label and (label.text ~= text or label.attachedTo ~= p.id or not present(g, label.id)) then
    dropLabel(g, label)
    p.label, label = nil, nil
  end
  if not label then p.label = makeLabel(state, g, p.id, text, "label") end
  return p.label
end

-- The seat arrow on the local hero (as the stock nameplates' arrowOnly).
function Puppet.ownMarker(state, g, heroId, text)
  if type(text) ~= "string" and state.own then
    -- The seat lost its name: its arrow goes too (R9).
    dropLabel(g, state.own)
    state.own = nil
    state.labelsDropped = (state.labelsDropped or 0) + 1
  end
  if type(text) ~= "string" or not present(g, heroId) then return end
  local own = state.own
  if own and (own.attachedTo ~= heroId or not present(g, own.id)) then
    dropLabel(g, own)
    state.own, own = nil, nil
  end
  if not own then state.own = makeLabel(state, g, heroId, text, "arrow") end
  if state.own then state.own.text = text end
  return state.own
end

local function destroy(state, g, p, silent)
  dropLabel(g, p.label)
  p.label = nil
  if p.nativeHero then
    retireNativeHero(state, g, p)
    if p.id then state.destroyed = state.destroyed + 1 end
    state.byKey[p.k] = nil
    return
  end
  if p.nativeProj then
    local sameFrame = type(p.bornTime) == "number" and state.lastUpdateTime == p.bornTime
    local instantDetonate = not silent and sameFrame and p.projMeta and (p.projMeta.type == "INSTANT" or p.projMeta.fuse == 0)
    if type(p.pid) == "number" and p.pid > 0 and type(g.ExpireProjectiles) == "function" then
      if not instantDetonate then
        local args = { ProjectileId = p.pid, BlockSpawns = true }
        if silent then args.Silent = true end
        pcall(g.ExpireProjectiles, args)
      end
      state.nativeProjExpired = (state.nativeProjExpired or 0) + 1
    end
    if p.anchorId then
      if present(g, p.anchorId) and type(g.Destroy) == "function" then pcall(g.Destroy, { Id = p.anchorId }) end
      state.byId[p.anchorId] = nil
    end
    if not instantDetonate and state.gate and state.gate.viewProjectiles and p.pid then
      state.gate.viewProjectiles[p.pid] = nil
    end
    if state.gate and state.gate.viewObstacleIds and p.id then
      state.gate.viewObstacleIds[p.id] = nil
    end
    state.destroyed = state.destroyed + 1
    if p.id then state.byId[p.id] = nil end
    state.byKey[p.k] = nil
    return
  end
  if not p.native and present(g, p.id) then
    g.Destroy({ Id = p.id })
    state.destroyed = state.destroyed + 1
  end
  if p.id then state.byId[p.id] = nil end
  state.byKey[p.k] = nil
end

function Puppet.clear(state, g)
  for _, p in pairs(state.byKey) do destroy(state, g, p, true) end
  for _, rec in ipairs(state.tempFxAnchors or {}) do
    if present(g, rec.id) and type(g.Destroy) == "function" then pcall(g.Destroy, { Id = rec.id }) end
    state.byId[rec.id] = nil
  end
  state.byKey, state.byId, state.tempFxAnchors, state.endedProj = {}, {}, {}, {}
end

-- Starts a new generation when the authority room instance or the local map
-- load changes. Returns true when the old puppets were dropped.
function Puppet.room(state, g, inst)
  local load = g.SessionState and g.SessionState.MapLoads
  if state.mapLoad ~= load or state.mapState ~= g.SessionMapState then
    -- The scene unload destroyed the Things; their ids may belong to new ones.
    state.byKey, state.byId, state.loaded, state.own = {}, {}, {}, nil
    state.tempFxAnchors, state.endedProj, state.nativeSlots = {}, {}, {}
    if state.gate then
      state.gate.viewProjectiles = {}
      state.gate.viewObstacleIds = {}
      state.gate.nativeHeroIds = {}
    end
    state.mapLoad, state.mapState, state.inst = load, g.SessionMapState, inst
    return true
  end
  if state.inst ~= inst then
    for _, p in pairs(state.byKey) do Puppet.unbindDoor(state, g, p) end
    Puppet.clear(state, g)
    dropLabel(g, state.own)
    state.own = nil
    state.inst = inst
    state.rebuilds = state.rebuilds + 1
    return true
  end
  return false
end

-- Returns the puppet of an entity, creating it when missing or lost.
function Puppet.ensure(state, g, ent, anchor, time, tick)
  if ent.c == "proj" and state.endedProj and state.endedProj[ent.k] then return nil end
  local p = state.byKey[ent.k]
  if p and p.nativeProj then
    if p.c ~= ent.c or p.n ~= ent.n then
      destroy(state, g, p)
      p = nil
    else
      p.fromSnap = true
      p.seen = true
      return p
    end
  end
  if p and p.nativeHero then
    if p.c ~= ent.c or p.n ~= ent.n then
      destroy(state, g, p)
      p = nil
    else
      if stepNativeHero(state, g, p, ent) then
        p.seen = true
        return p
      end
      destroy(state, g, p)
      p = nil
    end
  end
  if p then
    local needCheck = (tick == nil or p.checkedTick ~= tick)
    if p.c ~= ent.c or p.n ~= ent.n or (needCheck and not present(g, p.id)) then
      destroy(state, g, p)
      p = nil
    elseif needCheck then
      p.checkedTick = tick
    end
  end
  if not p then
    p = create(state, g, ent, anchor, time)
    if not p then return nil end
    p.checkedTick = tick
    state.byKey[ent.k] = p
  end
  p.seen = true
  return p
end

-- Removes every puppet not marked seen since the last call (event-only
-- projectiles excluded: their pend ends them).
function Puppet.sweep(state, g)
  for k, p in pairs(state.byKey) do
    if p.c ~= "proj" or p.fromSnap then
      if not p.seen then destroy(state, g, p) end
      p.seen = nil
    end
  end
end

local function angleDifference(a, b)
  return math.abs((a - b + 180) % 360 - 180)
end

-- A unit's own animation can move or turn its Thing (root motion of an
-- attack, a turn in a clip). Units are therefore compared with the engine.
local function drifted(g, p, x, y, angle)
  if p.c ~= "unit" or not p.x then return false, false end
  local moved = false
  if x ~= nil and y ~= nil then
    local gx, gy = Puppet.location(g, p)
    moved = gx ~= nil and (math.abs(gx - x) > 0.5 or math.abs(gy - y) > 0.5)
  end
  local turned = false
  if angle and type(g.GetAngle) == "function" then
    local ok, ga = pcall(g.GetAngle, { Id = p.id })
    turned = ok and type(ga) == "number" and math.abs((ga - angle + 180) % 360 - 180) > 0.5
  end
  return moved, turned
end

-- D137 §3.1/§3.5 bounded puppet extrapolation & 250 ms stale freeze.
--   * staleMs > 250 ms (NetBudget.EXTRAPOLATE_MAX_MS): freeze puppet pose immediately,
--     zero further displacement until a fresh snapshot arrives.
--   * 0 < staleMs <= 250 ms: extrapolate at most 35 ms (OBSTACLE_EXTRAPOLATE_MAX_MS)
--     with static obstacle collision clamping via g.IsLocationBlocked when available.
function Puppet.extrapolatePose(g, p, vx, vy, extrapSec, staleMs)
  if type(p) ~= "table" then return nil, nil, nil, false end
  local x, y, a = p.x, p.y, p.a
  if type(staleMs) == "number" and staleMs > Puppet.EXTRAPOLATE_MAX_MS then
    p.frozen = true
    return x, y, a, true
  end
  p.frozen = false
  if type(x) ~= "number" or type(y) ~= "number" then
    return x, y, a, false
  end
  local dt = type(extrapSec) == "number" and extrapSec or 0
  if dt <= 0 then return x, y, a, false end
  local maxDt = Puppet.OBSTACLE_EXTRAPOLATE_MAX_MS / 1000
  if dt > maxDt then dt = maxDt end
  local nx = x + (type(vx) == "number" and vx or 0) * dt
  local ny = y + (type(vy) == "number" and vy or 0) * dt
  if type(g) == "table" and type(g.IsLocationBlocked) == "function" then
    local ok, blocked = pcall(g.IsLocationBlocked, { X = nx, Y = ny })
    if ok and blocked == true then
      return x, y, a, false
    end
  end
  return nx, ny, a, false
end

function Puppet.freezeIfStale(state, g, p, nowMs, lastFreshMs)
  if type(p) ~= "table" then return false end
  local staleMs = (type(nowMs) == "number" and type(lastFreshMs) == "number")
    and math.max(0, nowMs - lastFreshMs) or 0
  if staleMs > Puppet.EXTRAPOLATE_MAX_MS then
    if not p.frozen then
      p.frozen = true
      if type(state) == "table" then
        state.puppetsFrozen = (state.puppetsFrozen or 0) + 1
      end
      if not p.native and not p.nativeProj and present(g, p.id) and type(g.Stop) == "function" then
        pcall(g.Stop, { Id = p.id })
      end
    end
    return true
  end
  p.frozen = false
  return false
end

function Puppet.place(state, g, p, x, y, angle, stepped)
  if p.native or p.nativeProj then return end
  if p.frozen and stepped ~= true then return end
  if p.nativeHero then
    if p.pending or not present(g, p.id) then
      p.x, p.y, p.a = x, y, angle
      return
    end
    local gx, gy = Puppet.location(g, p)
    local dx = (x and gx) and (x - gx) or nil
    local dy = (y and gy) and (y - gy) or nil
    local dist = (dx and dy) and math.sqrt(dx * dx + dy * dy) or nil
    if stepped == true or not p.nativeReady or not gx or (dist and dist > Puppet.HERO_SNAP_DIST) then
      if p.driving then
        submitNativeHeroMove(state, p, 0, 0)
        p.driving = false
      end
      if x and y and (not gx or (dist and dist > 0.5)) then
        g.Teleport({ Id = p.id, OffsetX = x, OffsetY = y })
      end
      if angle and type(g.SetGoalAngle) == "function" then
        g.SetGoalAngle({ Id = p.id, Angle = angle, CompleteAngle = true })
      end
      p.x, p.y, p.a = x, y, angle
    elseif dist and dist > Puppet.HERO_MOVE_DEADZONE then
      local mag = math.min(1.0, dist / Puppet.HERO_FULL_STICK_DIST)
      submitNativeHeroMove(state, p, (dx / dist) * mag, (dy / dist) * mag)
      p.driving = true
      p.x, p.y, p.a = x, y, angle
    else
      if p.driving then
        submitNativeHeroMove(state, p, 0, 0)
        p.driving = false
      end
      if angle and type(g.SetGoalAngle) == "function" then
        local ga = type(g.GetAngle) == "function" and select(2, pcall(g.GetAngle, { Id = p.id })) or nil
        if type(ga) ~= "number" or angleDifference(ga, angle) > 2.0 then
          g.SetGoalAngle({ Id = p.id, Angle = angle, CompleteAngle = true })
        end
      end
      p.x, p.y, p.a = x, y, angle
    end
    return
  end
  -- D099: attached fx anchors (e.g. NPC ChatBubbleId) follow their host via
  -- native engine Attach once bound; skip overriding their position with Teleport.
  if p.c == "fx" and p.attachedTo and present(g, p.attachedTo) then return end
  local needMove = x ~= nil and y ~= nil and (not p.x or math.abs(p.x - x) > 0.01 or math.abs(p.y - y) > 0.01)
  local needTurn = angle ~= nil and (not p.a or angleDifference(p.a, angle) > 0.01)
  -- Only query engine GetLocation/GetAngle for root-motion drift when the
  -- puppet would otherwise skip Teleport or SetGoalAngle (stationary unit).
  if p.c == "unit" and p.x and (not needMove or not needTurn) then
    local moved, turned = drifted(g, p, not needMove and x or nil, not needMove and y or nil, not needTurn and angle or nil)
    if moved then needMove = true; p.x = nil; state.corrections = (state.corrections or 0) + 1 end
    if turned then needTurn = true; p.a = nil end
  end
  if needMove then
    g.Teleport({ Id = p.id, OffsetX = x, OffsetY = y })
    p.x, p.y = x, y
  end
  if needTurn then
    if p.c == "unit" then
      -- A unit turns toward its goal angle; SetAngle alone is overridden.
      g.SetGoalAngle({ Id = p.id, Angle = angle, CompleteAngle = true })
    else
      g.SetAngle({ Id = p.id, Angle = angle })
    end
    p.a = angle
  end
end

-- Resource names a loaded stock data record of this entity names: every
-- string value of its record (two levels deep). Lua cannot list the SJSON
-- animations; a clip its own stock data names is the check available.
local DATA = { unit = { "EnemyData" }, obj = { "ObstacleData", "ConsumableData", "LootData" } }
function Puppet.dataNames(state, g, p)
  state.dataNames = state.dataNames or {}
  local key = tostring(p.c) .. ":" .. tostring(p.n)
  local names = state.dataNames[key]
  if names then return names end
  names = {}
  local function collect(value, depth)
    if type(value) == "string" then names[value] = true
    elseif type(value) == "table" and depth > 0 then
      for _, child in pairs(value) do collect(child, depth - 1) end
    end
  end
  for _, tableName in ipairs(DATA[p.c] or {}) do
    local data = type(g[tableName]) == "table" and type(p.n) == "string" and g[tableName][p.n]
    if type(data) == "table" then collect(data, 2) end
  end
  state.dataNames[key] = names
  return names
end

-- Verified: named by the entity's stock data (Puppet.dataNames). An unverified
-- clip only plays on a Thing the view spawned itself; a native map object
-- taken over by the view never gets one (refused nativeClip).
function Puppet.verifiedClip(state, g, p, clip)
  return type(clip) == "string" and Puppet.dataNames(state, g, p)[clip] == true
end

-- Animations restart on SetAnimation, so only a clip change calls it.
function Puppet.anim(state, g, p, clip, speed, scaleRadius)
  if not p or not p.id then return false end
  if (p.clip == clip and p.sr == scaleRadius) or type(clip) ~= "string" then return false end
  local verified = Puppet.verifiedClip(state, g, p, clip)
  if not verified and p.native then
    refused(state, "nativeClip")
    return false
  end
  if verified then
    state.clipsVerified = (state.clipsVerified or 0) + 1
  else
    state.clipsUnverified = (state.clipsUnverified or 0) + 1
  end
  local args = { DestinationId = p.id, Name = clip }
  if speed and speed ~= 1 then args.SpeedMultiplier = speed end
  if type(scaleRadius) == "number" and scaleRadius > 0 then args.ScaleRadius = scaleRadius end
  g.SetAnimation(args)
  p.clip, p.sr, p.animCalls = clip, scaleRadius, p.animCalls + 1
  p.clips[#p.clips + 1] = clip
  if #p.clips > 8 then table.remove(p.clips, 1) end
  return true
end

-- D097/D099: drives a visual anchor puppet (MapState.Reticles / temporary
-- warning BlankObstacle / attached NPC ChatBubbleId) from snap2 state.
function Puppet.fxState(state, g, p, ent)
  if type(ent.att) == "string" and type(g.Attach) == "function" then
    local hostId
    if state.ownKey ~= nil and ent.att == state.ownKey and present(g, state.ownHero) then
      hostId = state.ownHero
    else
      local hp = state.byKey[ent.att]
      if hp and present(g, hp.id) then hostId = hp.id end
    end
    if hostId and (p.attachedTo ~= hostId or p.attachedMkr ~= ent.mkr or p.attachedOz ~= ent.oz) then
      local ok = pcall(g.Attach, {
        Id = p.id,
        DestinationId = hostId,
        OffsetZ = ent.oz,
        AttachToMarkerName = ent.mkr,
      })
      if ok then
        p.attachedTo, p.attachedMkr, p.attachedOz = hostId, ent.mkr, ent.oz
      end
    end
  end
  if type(ent.clip) == "string" and (p.clip ~= ent.clip or p.sr ~= ent.sr or p.sp ~= ent.sp) then
    local args = { DestinationId = p.id, Name = ent.clip }
    if type(ent.sr) == "number" and ent.sr > 0 then args.ScaleRadius = ent.sr end
    if type(ent.sp) == "number" and ent.sp ~= 1 then args.SpeedMultiplier = ent.sp end
    if type(g.SetAnimation) == "function" then
      pcall(g.SetAnimation, args)
      p.clip, p.sr, p.sp, p.animCalls = ent.clip, ent.sr, ent.sp, p.animCalls + 1
      p.clips[#p.clips + 1] = ent.clip
      if #p.clips > 8 then table.remove(p.clips, 1) end
    end
  end
  if type(ent.sc) == "number" and p.sc ~= ent.sc and type(g.SetScale) == "function" then
    pcall(g.SetScale, { Id = p.id, Fraction = ent.sc, Duration = 0 })
    p.sc = ent.sc
  end
  if type(ent.vis) == "number" and p.vis ~= ent.vis and type(g.SetAlpha) == "function" then
    pcall(g.SetAlpha, { Id = p.id, Fraction = ent.vis, Duration = 0 })
    p.vis = ent.vis
  end
end

local function createAnimArgs(targetId, ev)
  return {
    Name = ev.name,
    DestinationId = targetId,
    Group = ev.g,
    OffsetX = ev.ox,
    OffsetY = ev.oy,
    Scale = ev.sc,
    ScaleRadius = ev.sr,
    Angle = ev.a,
  }
end

-- fx events (docs/view-protocol.md): op create/stop/alpha/scale/color.
function Puppet.effect(state, g, p, ev)
  if p.native then refused(state, "nativeFx"); return end
  if not p.id then return end
  local op, fn, args = ev.op or "create", nil, nil
  if op == "create" or op == "stop" then
    -- Only on a view-spawned Thing; counted verified or not (Puppet.dataNames).
    local field = Puppet.verifiedClip(state, g, p, ev.name) and "fxVerified" or "fxUnverified"
    state[field] = (state[field] or 0) + 1
  end
  if op == "create" then fn, args = g.CreateAnimation, createAnimArgs(p.id, ev)
  elseif op == "stop" then fn, args = g.StopAnimation, { Name = ev.name, DestinationId = p.id }
  elseif op == "alpha" then fn, args = g.SetAlpha, { Id = p.id, Fraction = ev.val, Duration = ev.dur }
  elseif op == "scale" then
    -- The BlankObstacle hero replica keeps its model scale factor; a real
    -- H2TGuest PlayerUnit already has retail Melinoe scale.
    local mul = (p.c == "hero" and not p.nativeHero) and Puppet.HERO_SCALE or 1
    fn, args = g.SetScale, { Id = p.id, Fraction = ev.val * mul, Duration = ev.dur }
  elseif op == "color" then fn, args = g.SetColor, { Id = p.id, Color = ev.color, Duration = ev.dur }
  end
  if type(fn) == "function" then
    local ok = pcall(fn, args)
    state.effects = (state.effects or 0) + (ok and 1 or 0)
  end
end

-- D097: plays CreateAnimation / StopAnimation on the local hero (e.g. boss
-- PreAttackFxAtTarget warning marker aimed at this seat).
function Puppet.effectOnId(state, g, targetId, ev)
  if not present(g, targetId) then return end
  local op = ev.op or "create"
  local fn, args
  if op == "create" then fn, args = g.CreateAnimation, createAnimArgs(targetId, ev)
  elseif op == "stop" then fn, args = g.StopAnimation, { Name = ev.name, DestinationId = targetId }
  else return end
  if type(fn) == "function" then
    local ok = pcall(fn, args)
    state.effects = (state.effects or 0) + (ok and 1 or 0)
  end
end

-- D097: plays a world-coordinate fx(x, y) (ev.e == nil) using a temporary
-- isolated H2TView BlankObstacle anchor that auto-sweeps after TEMP_FX_TTL.
function Puppet.effectAt(state, g, ev, time)
  if (ev.op or "create") ~= "create" or type(ev.x) ~= "number" or type(ev.y) ~= "number" then return end
  if type(g.CreateAnimation) ~= "function" then return end
  local anchorId = spawnTempFxAnchor(state, g, ev.x, ev.y, ev.g or "Standing", time)
  if not anchorId then return end
  local ok = pcall(g.CreateAnimation, createAnimArgs(anchorId, ev))
  if ok then
    state.effects = (state.effects or 0) + 1
    state.worldFxPlayed = (state.worldFxPlayed or 0) + 1
  end
end

-- D097: natively forwards CreateAnimationsBetween between puppets, the own
-- local hero, or temporary world-coordinate anchors.
function Puppet.between(state, g, ev, ownKey, time)
  if type(g.CreateAnimationsBetween) ~= "function" then return end
  local function resolveEndpoint(key, x, y)
    if key ~= nil then
      if ownKey ~= nil and key == ownKey and present(g, state.ownHero) then return state.ownHero end
      local p = state.byKey[key]
      if p and present(g, p.id) then return p.id end
    end
    if type(x) == "number" and type(y) == "number" then
      return spawnTempFxAnchor(state, g, x, y, ev.g or "Standing", time)
    end
  end
  local fromId = resolveEndpoint(ev.e, ev.x, ev.y)
  local toId = resolveEndpoint(ev.e2, ev.x2, ev.y2)
  if not present(g, fromId) or not present(g, toId) then return end
  local ok = pcall(g.CreateAnimationsBetween, {
    Animation = ev.name,
    Id = fromId,
    DestinationId = toId,
    Group = ev.g,
    Stretch = ev.st,
    MaintainStretch = ev.mst,
    UseZLocation = ev.uz,
    SetAnimation = ev.sa,
  })
  if ok then
    state.betweenPlayed = (state.betweenPlayed or 0) + 1
    state.effects = (state.effects or 0) + 1
  end
end

-- Object state such as an exit door's lock. The unlocked look is the stock
-- UnlockedAnimation of that obstacle.
-- R6: a native map object taken over by the view takes no local hit (the
-- authority settles hits: TriggerOnHit off on a breakable, the one kind with
-- a Life block, 1_BaseVulnerableObstacle) and once the authority reports it
-- broken it is hidden and stops neither units nor projectiles.
function Puppet.nativeBody(state, g, p, st)
  if not p.native then return end
  local body = p.body or {}
  p.body = body
  if p.sub == "breakable" and body.triggerOnHit == nil then
    if state.report then state.report(("native body k=%s id=%s TriggerOnHit off"):format(p.k, tostring(p.id))) end
    local done = try(state, "SetLifeProperty", g.SetLifeProperty,
      { DestinationId = p.id, Property = "TriggerOnHit", Value = false, DataValue = true })
    body.triggerOnHit = not done
  end
  if st == "broken" and not body.broken then
    body.broken = true
    body.stopsUnits = not try(state, "SetThingProperty", g.SetThingProperty,
      { DestinationId = p.id, Property = "StopsUnits", Value = false })
    body.stopsProjectiles = not try(state, "SetThingProperty", g.SetThingProperty,
      { DestinationId = p.id, Property = "StopsProjectiles", Value = false })
    body.hidden = try(state, "SetAlpha", g.SetAlpha, { Id = p.id, Fraction = 0, Duration = 0 })
  end
end

-- D039: a native exit door the authority reports unlocked becomes usable
-- for the local hero. The stock SetupObstacle binding stays refused; the door
-- gets a minimal interaction table instead: the stock OnUsed handler
-- (InteractLogic.lua:303-353) skips RecordUse (ManualRecordUse), runs no
-- OnUseEvents and calls OnUsedFunctionName = Puppet.DOOR_HANDLER, which hands
-- the door id to state.doorUse (Client:exitVote("start", id), the CLI's
-- function, counted by the gate). No stock AttemptUseDoor/LeaveRoom runs.
-- Locked again, or the room changed: UseableOff and an inert table.
Puppet.DOOR_HANDLER = "H2TGuestExitDoor"
-- Pure visual-only prompt handler (D040): lets the engine render UseText
-- prompts on rewards/pickups/fountains/wells/shops while running zero local logic.
Puppet.INERT_USE_HANDLER = "H2TGuestPromptOnly"

local function lookupData(tableData, name, field, depth)
  if type(tableData) ~= "table" or type(name) ~= "string" then return nil end
  depth = depth or 0
  if depth > 6 then return nil end
  local entry = tableData[name]
  if type(entry) ~= "table" then return nil end
  if entry[field] ~= nil then return entry[field] end
  local parent = entry.InheritFrom
  if type(parent) == "string" then
    return lookupData(tableData, parent, field, depth + 1)
  elseif type(parent) == "table" then
    for _, pname in ipairs(parent) do
      local v = lookupData(tableData, pname, field, depth + 1)
      if v ~= nil then return v end
    end
  end
  return nil
end

local function firstDataField(g, tables, name, fields)
  if type(g) ~= "table" or type(name) ~= "string" then return nil end
  for _, tname in ipairs(tables) do
    local tbl = g[tname]
    for _, field in ipairs(fields) do
      local v = lookupData(tbl, name, field)
      if v ~= nil then return v end
    end
  end
  return nil
end

local function doorHandler(g)
  if g[Puppet.DOOR_HANDLER] then return end
  g[Puppet.DOOR_HANDLER] = function(usee)
    if type(usee) == "table" and type(usee.H2TExitDoor) == "function" then return usee.H2TExitDoor() end
  end
end

local function inertUseHandler(g)
  if type(g) == "table" and not g[Puppet.INERT_USE_HANDLER] then
    g[Puppet.INERT_USE_HANDLER] = function() end
  end
end

local function applyInteractMeta(state, g, id, tbl, tables, name)
  local dist = firstDataField(g, tables, name, { "InteractDistance" })
  local ox = firstDataField(g, tables, name, { "UsePromptOffsetX" })
  local oy = firstDataField(g, tables, name, { "UsePromptOffsetY" })
  if type(dist) == "number" then
    tbl.InteractDistance = dist
    if type(g.SetInteractProperty) == "function" then
      try(state, "SetInteractProperty", g.SetInteractProperty,
        { DestinationId = id, Property = "Distance", Value = dist })
    end
  end
  if type(ox) == "number" then tbl.UsePromptOffsetX = ox end
  if type(oy) == "number" then tbl.UsePromptOffsetY = oy end
end

local function resolveInteractPrompt(g, p, st)
  if type(p) ~= "table" or p.c ~= "obj" then return nil, nil end
  if p.sub == "door" or p.sub == "breakable" then return nil, nil end
  if st == "used" or st == "locked" or st == "broken" or st == "taken" then return nil, nil end
  if p.sub == "loot" then
    local useText = firstDataField(g, { "LootData", "ConsumableData", "ObstacleData" }, p.n, { "UseText" }) or "UseLoot"
    return useText, { "LootData", "ConsumableData", "ObstacleData" }
  elseif p.sub == "pickup" then
    local useText = firstDataField(g, { "ConsumableData", "LootData", "ObstacleData" }, p.n, { "UseText" }) or "UseResourcePickup"
    return useText, { "ConsumableData", "LootData", "ObstacleData" }
  elseif (p.sub == "shop" or p.sub == "well" or p.sub == "fountain") and st == "available" then
    local fallback = p.sub == "shop" and "UseStoreItem" or (p.sub == "well" and "UseWellShop" or "UseFountain")
    local useText = firstDataField(g, { "ObstacleData", "ConsumableData", "LootData" }, p.n, { "AvailableUseText", "UseText" }) or fallback
    return useText, { "ObstacleData", "ConsumableData", "LootData" }
  elseif st == "available" then
    local useText = firstDataField(g, { "ObstacleData", "ConsumableData", "LootData" }, p.n, { "AvailableUseText", "UseText" })
    if type(useText) == "string" and useText ~= "" then
      return useText, { "ObstacleData", "ConsumableData", "LootData" }
    end
  end
  return nil, nil
end

function Puppet.interactPrompt(state, g, p, st)
  if type(p) ~= "table" or p.c ~= "obj" or p.sub == "door" then return end
  local useText, tables = resolveInteractPrompt(g, p, st)
  local id = p.id
  if not id then return end
  if type(useText) == "string" and useText ~= "" then
    if p.promptActive and p.promptUseText == useText then return end
    inertUseHandler(g)
    local tbl = {
      ObjectId = id,
      Name = p.n,
      ManualRecordUse = true,
      UseText = useText,
      OnUsedFunctionName = Puppet.INERT_USE_HANDLER,
    }
    applyInteractMeta(state, g, id, tbl, tables, p.n)
    if try(state, "AttachLua", g.AttachLua, { Id = id, Table = tbl }) then
      p.promptTable = tbl
      p.promptUseText = useText
      p.promptActive = try(state, "UseableOn", g.UseableOn, { Id = id })
      state.promptsBound = (state.promptsBound or 0) + 1
    end
  elseif p.promptActive then
    if p.promptTable then p.promptTable.UseText = nil end
    try(state, "UseableOff", g.UseableOff, { Id = id })
    try(state, "AttachLua", g.AttachLua, { Id = id, Table = { ObjectId = id, ManualRecordUse = true } })
    p.promptTable, p.promptUseText, p.promptActive = nil, nil, false
    state.promptsUnbound = (state.promptsUnbound or 0) + 1
  end
end

function Puppet.unbindDoor(state, g, p)
  if not p.doorTable then return end
  p.doorTable.H2TExitDoor = nil
  p.doorTable.UseText = nil
  try(state, "UseableOff", g.UseableOff, { Id = p.id })
  try(state, "AttachLua", g.AttachLua, { Id = p.id, Table = { ObjectId = p.id, ManualRecordUse = true } })
  p.doorTable, p.doorUseable = nil, false
  state.doorsUnbound = (state.doorsUnbound or 0) + 1
end

function Puppet.exitDoor(state, g, p, st)
  if not p.native or p.sub ~= "door" then return end
  if st ~= "unlocked" then return Puppet.unbindDoor(state, g, p) end
  if p.doorTable or type(state.doorUse) ~= "function" then return end
  doorHandler(g)
  local id = p.id
  local useText = firstDataField(g, { "ObstacleData" }, p.n, { "UnlockedUseText", "UseText" }) or "UseLeaveRoom"
  local tbl = {
    ObjectId = id,
    Name = p.n,
    ManualRecordUse = true,
    UseText = useText,
    OnUsedFunctionName = Puppet.DOOR_HANDLER,
  }
  applyInteractMeta(state, g, id, tbl, { "ObstacleData" }, p.n)
  tbl.H2TExitDoor = function()
    state.doorUses = (state.doorUses or 0) + 1
    if type(state.doorUse) == "function" then return state.doorUse(id) end
  end
  if try(state, "AttachLua", g.AttachLua, { Id = id, Table = tbl }) then
    p.doorTable = tbl
    p.doorUseable = try(state, "UseableOn", g.UseableOn, { Id = id })
    state.doorsBound = (state.doorsBound or 0) + 1
  end
end

function Puppet.doorLines(state, lines)
  local bound = {}
  for _, p in pairs(state.byKey) do
    if p.doorTable then bound[#bound + 1] = tostring(p.id) .. (p.doorUseable and ":useable" or ":notUseable") end
  end
  table.sort(bound)
  lines[#lines + 1] = ("exitDoors bound=%s binds=%d unbinds=%d uses=%d"):format(
    #bound > 0 and table.concat(bound, ",") or "none", state.doorsBound or 0, state.doorsUnbound or 0, state.doorUses or 0)
end

function Puppet.objectState(state, g, p, st)
  if st == nil then
    if not p._promptChecked then
      p._promptChecked = true
      Puppet.interactPrompt(state, g, p, nil)
    end
    return
  end
  if st == p.st and p._stateSynced then return end
  p._stateSynced = true
  Puppet.exitDoor(state, g, p, st)
  Puppet.interactPrompt(state, g, p, st)
  if st == p.st then return end
  local previous = p.st
  p.st = st
  p.stateChanges = (p.stateChanges or 0) + (previous ~= nil and 1 or 0)
  Puppet.nativeBody(state, g, p, st)
  local data = type(g.ObstacleData) == "table" and g.ObstacleData[p.n]
  if st == "unlocked" and type(data) == "table" and data.UnlockedAnimation then
    Puppet.anim(state, g, p, data.UnlockedAnimation)
  end
end

local function projectileMeta(state, g, name)
  local meta = state.present and Present.projectile(state.present, name) or nil
  if meta then return meta end
  if type(g.GetBaseDataValue) == "function" then
    local ok, attach = pcall(g.GetBaseDataValue, { Type = "Projectile", Name = name, Property = "AttachToOwner" })
    if ok and attach == true then return { attachToOwner = true } end
  end
  return nil
end

local function spawnFallbackProjectile(state, g, key, info, fromSnap, time, meta)
  state.nativeProjFallback = (state.nativeProjFallback or 0) + 1
  local grp = meta and meta.group or "Standing"
  local id = spawnObstacle(g, "BlankObstacle", info.x or 0, info.y or 0, grp)
  if not present(g, id) then return nil end
  local p = { k = key, c = "proj", n = info.n, id = id, fromSnap = fromSnap and true or nil, o = info.o,
    animCalls = 0, clips = {}, x0 = info.x or 0, y0 = info.y or 0, a0 = info.a or 0,
    spd = info.spd or 0, rng = info.rng, t0 = fromSnap and info.t0 or (time or 0) }
  state.byKey[key], state.byId[id] = p, p
  state.spawned = state.spawned + 1
  p.isolation = Puppet.isolate(state, g, id, false)
  local scale = meta and meta.scale or nil
  if scale and type(info.sc) == "number" and info.sc > 0 then scale = scale * info.sc
  elseif not scale and type(info.sc) == "number" and info.sc > 0 then scale = info.sc end
  if scale and scale ~= 1 and type(g.SetScale) == "function" then
    pcall(g.SetScale, { Id = id, Fraction = scale, Duration = 0 })
  end
  p.graphic = Puppet.projectileGraphic(state, g, info.n, meta)
  Puppet.anim(state, g, p, p.graphic)
  Puppet.place(state, g, p, info.x, info.y, info.a)
  return p
end

-- D097: spawns a remote projectile as a harmless native engine projectile via
-- CreateProjectileFromUnit so Thing.Graphic, GroupName, Scale, ARC/HOMING,
-- DetonateFx/DissipateFx and sounds render 1:1 with zero gameplay side effects.
-- Falls back cleanly to SJSON Thing.Graphic/Scale/GroupName BlankObstacle when
-- CreateProjectileFromUnit is unavailable or fails.
spawnProjectile = function(state, g, key, info, fromSnap, time)
  local meta = projectileMeta(state, g, info.n)
  if type(g.CreateProjectileFromUnit) ~= "function" or type(info.n) ~= "string" then
    return spawnFallbackProjectile(state, g, key, info, fromSnap, time, meta)
  end
  local attachToOwner = meta and meta.attachToOwner == true
  local ownerPuppet = info.o and state.byKey[info.o] or nil
  local ownerId = ownerPuppet and present(g, ownerPuppet.id) and ownerPuppet.id or nil
  local ownerUnitId = (ownerPuppet and (ownerPuppet.c == "unit" or ownerPuppet.nativeHero) and ownerId) or nil
  local fallbackUnitId = ownerUnitId or (present(g, state.ownHero) and state.ownHero) or nil
  local targetId
  if info.tgt then
    if state.ownKey ~= nil and info.tgt == state.ownKey and present(g, state.ownHero) then
      targetId = state.ownHero
    else
      local tp = state.byKey[info.tgt]
      if tp and present(g, tp.id) then targetId = tp.id end
    end
  end
  local anchorId
  local callArgs = {
    Name = info.n,
    Angle = info.a,
    Range = info.rng,
    ScaleMultiplier = info.sc,
    BlastRadiusModifier = info.br,
    SpeedMultiplier = info.sm,
    DataProperties = Puppet.harmlessProjectileData(attachToOwner),
  }
  if attachToOwner then
    -- AttachToOwner requires a real engine Unit (e.g. a boss SpawnUnit puppet);
    -- if the owner is not a live unit (e.g. peer hero BlankObstacle), fall back
    -- rather than attaching to the local hero or passing an obstacle as Id.
    if ownerUnitId then
      callArgs.Id = ownerUnitId
    else
      return spawnFallbackProjectile(state, g, key, info, fromSnap, time, meta)
    end
  elseif meta and meta.type == "HOMING" and not info.ft and ownerUnitId and targetId then
    callArgs.Id = ownerUnitId
    callArgs.DestinationId = targetId
  else
    anchorId = spawnObstacle(g, "BlankObstacle", info.x or 0, info.y or 0, "Scripting")
    if not present(g, anchorId) then
      return spawnFallbackProjectile(state, g, key, info, fromSnap, time, meta)
    end
    Puppet.isolate(state, g, anchorId, false)
    if type(info.a) == "number" and type(g.SetAngle) == "function" then
      pcall(g.SetAngle, { Id = anchorId, Angle = info.a })
    end
    callArgs.Id = fallbackUnitId or ownerId or anchorId
    callArgs.DestinationId = anchorId
    callArgs.FireFromTarget = true
  end
  local gate = state.gate
  if gate then
    gate.viewProjectiles = gate.viewProjectiles or {}
    gate.spawningViewProjectile = true
  end
  local ok, pid = pcall(g.CreateProjectileFromUnit, callArgs)
  if gate then
    gate.spawningViewProjectile = false
    if ok and type(pid) == "number" and pid > 0 then
      gate.viewProjectiles[pid] = true
    end
  end
  if type(time) == "number" then state.lastUpdateTime = time end
  if ok and type(pid) == "number" and pid > 0 then
    local p = { k = key, c = "proj", n = info.n, id = pid, pid = pid, nativeProj = true,
      anchorId = anchorId, fromSnap = fromSnap and true or nil, o = info.o, t0 = fromSnap and info.t0 or (time or 0),
      bornTime = type(time) == "number" and time or nil,
      x = info.x, y = info.y, a = info.a, projMeta = meta, animCalls = 0, clips = {} }
    state.byKey[key], state.byId[pid] = p, p
    if anchorId then state.byId[anchorId] = p end
    state.spawned = state.spawned + 1
    state.nativeProjSpawned = (state.nativeProjSpawned or 0) + 1
    state.lastNativeProj = { n = info.n, a = info.a, o = info.o, seq = state.nativeProjSpawned }
    return p
  end
  if anchorId and present(g, anchorId) and type(g.Destroy) == "function" then
    pcall(g.Destroy, { Id = anchorId })
  end
  if not ok then
    state.failures["nativeProj:" .. tostring(info.n)] = tostring(pid):gsub("[%z\1-\31\127]", " "):sub(1, 160)
  end
  return spawnFallbackProjectile(state, g, key, info, fromSnap, time, meta)
end

function Puppet.projectile(state, g, ev, time)
  if state.endedProj and state.endedProj[ev.p] then return nil end
  local old = state.byKey[ev.p]
  if old then
    if old.nativeProj then return old end
    destroy(state, g, old)
  end
  return spawnProjectile(state, g, ev.p, ev, false, time)
end

-- Fallback projectile graphic: prefers SJSON Thing.Graphic (never mis-queries
-- GetProjectileDataValue("Graphic") when SJSON metadata is available).
function Puppet.projectileGraphic(state, g, name, meta)
  state.graphics = state.graphics or {}
  state.graphicSource = state.graphicSource or {}
  local known = state.graphics[name]
  if known then return known end
  meta = meta or (state.present and Present.projectile(state.present, name))
  local graphic, source
  if meta and type(meta.graphic) == "string" then
    graphic, source = meta.graphic, "sjson"
  elseif not meta and type(g.GetProjectileDataValue) == "function" then
    local ok, value = pcall(g.GetProjectileDataValue, { Name = name, Property = "Graphic" })
    if ok and type(value) == "string" and value ~= "" and value ~= "null" then
      graphic, source = value, "data"
    end
  end
  state.graphics[name] = graphic or name
  state.graphicSource[name] = source or "name"
  if not graphic then state.graphicsUnverified = (state.graphicsUnverified or 0) + 1 end
  return state.graphics[name]
end

-- Screen angle: 0 points right, 90 up (world y grows downward).
function Puppet.projectilePosition(p, time)
  local distance = math.max(0, time - p.t0) * p.spd
  if p.rng then distance = math.min(distance, p.rng) end
  local radians = math.rad(p.a0)
  return p.x0 + math.cos(radians) * distance, p.y0 - math.sin(radians) * distance
end

function Puppet.moveProjectiles(state, g, time)
  if (state.nativeProjFallback or 0) == 0 then return end
  for _, p in pairs(state.byKey) do
    if p.c == "proj" and not p.fromSnap and not p.nativeProj then
      local x, y = Puppet.projectilePosition(p, time)
      Puppet.place(state, g, p, x, y)
    end
  end
end

function Puppet.endProjectile(state, g, key)
  state.endedProj = state.endedProj or {}
  state.endedProj[key] = true
  local p = state.byKey[key]
  if p then destroy(state, g, p) end
end

function Puppet.location(g, p)
  if not p or type(p.id) ~= "number" or type(g.GetLocation) ~= "function" then return end
  local ok, point = pcall(g.GetLocation, { Id = p.id })
  if ok and type(point) == "table" then return point.X, point.Y end
end

local function read(g, name, args)
  if type(g[name]) ~= "function" then return nil end
  local ok, value = pcall(g[name], args)
  if ok then return value end
end

-- Engine readback of one puppet Thing (D038: acceptance reads the engine).
function Puppet.readback(g, p)
  if not p or type(p.id) ~= "number" then return { exists = false } end
  local x, y = Puppet.location(g, p)
  return { x = x, y = y, exists = read(g, "IdExists", { Id = p.id }) == true,
    angle = read(g, "GetAngle", { Id = p.id }),
    graphic = read(g, "GetThingDataValue", { Id = p.id, Property = "Graphic" }),
    scale = read(g, "GetThingDataValue", { Id = p.id, Property = "Scale" }) }
end

-- Engine readback of a native object's collision and hit switches (R6).
function Puppet.bodyFields(g, p)
  local stopsUnits = read(g, "GetThingDataValue", { Id = p.id, Property = "StopsUnits" })
  local stopsProjectiles = read(g, "GetThingDataValue", { Id = p.id, Property = "StopsProjectiles" })
  local triggerOnHit = "none"
  if p.sub == "breakable" then triggerOnHit = tostring(read(g, "GetLifeDataValue", { Id = p.id, Property = "TriggerOnHit" })) end
  local body = p.body or {}
  return ("sub=%s gStopsUnits=%s gStopsProjectiles=%s gTriggerOnHit=%s bodyBroken=%s bodyHidden=%s"):format(
    tostring(p.sub), tostring(stopsUnits), tostring(stopsProjectiles), triggerOnHit, tostring(body.broken == true),
    tostring(body.hidden == true))
end

-- Label text in a status line: spaces, '%' and '=' are percent-encoded.
local function encode(text)
  return (tostring(text):gsub("[%%%s=]", function(c) return ("%%%02X"):format(c:byte()) end))
end

-- Readback of a seat label: its own Thing, the Thing it was attached to, the
-- text, and the engine position of the label relative to that Thing.
function Puppet.labelFields(g, label, target)
  if not label then return "labelId=none labelAttachedTo=none labelText=none labelKind=none labelExists=false labelDx=none labelDy=none" end
  local exists = present(g, label.id)
  local lx, ly = Puppet.location(g, { id = label.id })
  local tx, ty = Puppet.location(g, { id = target })
  local dx = lx and tx and ("%.2f"):format(lx - tx) or "none"
  local dy = ly and ty and ("%.2f"):format(ly - ty) or "none"
  return ("labelId=%s labelAttachedTo=%s labelText=%s labelKind=%s labelExists=%s labelDx=%s labelDy=%s"):format(
    tostring(label.id), tostring(label.attachedTo), encode(label.text), label.kind, tostring(exists), dx, dy)
end

function Puppet.lines(state, g, lines)
  local keys = {}
  for k in pairs(state.byKey) do keys[#keys + 1] = k end
  table.sort(keys)
  local refusals = {}
  for why, n in pairs(state.refused or {}) do refusals[#refusals + 1] = why .. ":" .. n end
  table.sort(refusals)
  lines[#lines + 1] = ("puppets count=%d spawned=%d destroyed=%d rebuilds=%d inst=%s corrections=%d refused=%s clipsUnverified=%d clipsVerified=%d fxVerified=%d fxUnverified=%d graphicsUnverified=%d labelsDropped=%d"):format(
    #keys, state.spawned, state.destroyed, state.rebuilds, tostring(state.inst), state.corrections or 0,
    #refusals > 0 and table.concat(refusals, ",") or "none", state.clipsUnverified or 0, state.clipsVerified or 0,
    state.fxVerified or 0, state.fxUnverified or 0, state.graphicsUnverified or 0, state.labelsDropped or 0)
  local projActive, reticleActive, heroNativeActive = 0, 0, 0
  for _, p in pairs(state.byKey) do
    if p.c == "proj" and p.nativeProj then projActive = projActive + 1
    elseif p.c == "fx" then reticleActive = reticleActive + 1
    elseif p.nativeHero and not p.pending then heroNativeActive = heroNativeActive + 1 end
  end
  local skippedHeroTriggers = state.gate and state.gate.nativeHeroTriggersSkipped or 0
  lines[#lines + 1] = ("nativeHeroes spawned=%d retired=%d active=%d submits=%d skippedTriggers=%d fallbacks=%d"):format(
    state.nativeHeroesSpawned or 0, state.nativeHeroesRetired or 0, heroNativeActive, state.nativeHeroSubmits or 0, skippedHeroTriggers,
    state.nativeHeroFallbacks or 0)
  local lp = state.lastNativeProj
  local lpText = lp and ("%s@%s#%d"):format(tostring(lp.n), type(lp.a) == "number" and ("%.1f"):format(lp.a) or "nil", lp.seq or 0) or "none"
  lines[#lines + 1] = ("nativeFx nativeProjSpawned=%d nativeProjExpired=%d nativeProjFallback=%d projActive=%d projSkippedTriggers=%d reticles=%d reticleActive=%d worldFx=%d between=%d tempAnchors=%d lastProj=%s"):format(
    state.nativeProjSpawned or 0, state.nativeProjExpired or 0, state.nativeProjFallback or 0,
    projActive, state.gate and state.gate.viewProjTriggersSkipped or 0,
    state.reticlesSpawned or 0, reticleActive, state.worldFxPlayed or 0,
    state.betweenPlayed or 0, state.tempFxAnchors and #state.tempFxAnchors or 0, lpText)
  for _, k in ipairs(keys) do
    local p = state.byKey[k]
    local r = Puppet.readback(g, p)
    local gx, gy = r.x, r.y
    local isolation = {}
    for name, ok in pairs(p.isolation or {}) do isolation[#isolation + 1] = name .. "=" .. tostring(ok) end
    table.sort(isolation)
    local num = function(v, f) return type(v) == "number" and (f or "%.2f"):format(v) or tostring(v) end
    local act = type(p.act) == "table" and (tostring(p.act.w) .. "/" .. tostring(p.act.ph) .. "/" .. tostring(p.act.t0)) or "none"
    local rec = p.rec or {}
    lines[#lines + 1] = ("puppet k=%s c=%s n=%s id=%s authorityId=%s native=%s x=%s y=%s a=%s gx=%s gy=%s ga=%s gexists=%s ggraphic=%s gscale=%s clip=%s animCalls=%d st=%s graphic=%s isolation=%s act=%s derived=%s src=%s cause=%s field=%s proj=%s"):format(
      k, p.c, tostring(p.n), tostring(p.id), tostring(p.authorityId), tostring(p.native == true),
      p.x and ("%.2f"):format(p.x) or "none", p.y and ("%.2f"):format(p.y) or "none",
      p.a and ("%.1f"):format(p.a) or "none", gx and ("%.2f"):format(gx) or "none", gy and ("%.2f"):format(gy) or "none",
      num(r.angle, "%.1f"), tostring(r.exists), tostring(r.graphic), num(r.scale, "%.3f"),
      tostring(p.clip), p.animCalls, tostring(p.st), tostring(p.graphic and (p.graphic .. "/" .. state.graphicSource[p.n])), #isolation > 0 and table.concat(isolation, ",") or "none",
      act, tostring(rec.clip or "none"), tostring(p.source or "none"), tostring(rec.cause or "none"),
      tostring(rec.field or "none"):gsub("[%s=]", "_"),
      p.c == "proj" and (p.nativeProj and "native" or (p.fromSnap and "state" or "event-fallback")) or "none")
      .. (p.c == "hero" and (" " .. Puppet.labelFields(g, p.label, p.id)) or "")
      .. (p.nativeHero and (" nativeHero=true slot=" .. tostring(p.nativeSlot) .. " ready=" .. tostring(p.nativeReady == true)
        .. " driving=" .. tostring(p.driving == true) .. " status=" .. tostring(p.nativeStatus or "none"):gsub("%s", "_")) or "")
      .. (p.nativeFallback and (" nativeFallback=true status=" .. tostring(p.nativeFallbackReason or "none"):gsub("%s", "_")) or "")
      .. (p.native and (" " .. Puppet.bodyFields(g, p)) or "")
  end
  if state.ownHero then
    lines[#lines + 1] = ("ownHero id=%s %s"):format(tostring(state.ownHero), Puppet.labelFields(g, state.own, state.ownHero))
  end
  local failures = {}
  for name, reason in pairs(state.failures) do failures[#failures + 1] = name .. ":" .. reason end
  table.sort(failures)
  if #failures > 0 then lines[#lines + 1] = "puppetFailures " .. table.concat(failures, " | ") end
end

local function location(g, id)
  if type(g.GetLocation) ~= "function" then return end
  local ok, point = pcall(g.GetLocation, { Id = id })
  if ok and type(point) == "table" and type(point.X) == "number" then return point.X, point.Y end
end

-- Local map objects a trace or a tester needs: the exit doors (active or not).
function Puppet.mapLines(g, lines)
  local room = g.CurrentRun and g.CurrentRun.CurrentRoom
  lines[#lines + 1] = "localRoom=" .. tostring(room and room.Name) .. " mapLoads="
    .. tostring(g.SessionState and g.SessionState.MapLoads)
  for _, query in ipairs({ { "GetIds", "active" }, { "GetInactiveIds", "inactive" } }) do
    local fn = g[query[1]]
    local ok, ids = false, nil
    if type(fn) == "function" then ok, ids = pcall(fn, { Name = "ExitDoors" }) end
    for _, id in ipairs(ok and type(ids) == "table" and ids or {}) do
      local x, y = location(g, id)
      local named, label = false, nil
      if type(g.GetName) == "function" then named, label = pcall(g.GetName, { Id = id }) end
      lines[#lines + 1] = ("door id=%s state=%s name=%s x=%s y=%s"):format(tostring(id), query[2],
        tostring(named and label), x and ("%.1f"):format(x) or "none", y and ("%.1f"):format(y) or "none")
    end
  end
end

-- The local stock hero (this seat's own character) and the local map.
function Puppet.localLines(g, lines)
  local hero = SeatContext.taskHero(g)
  if hero then
    local x, y = location(g, hero.ObjectId)
    lines[#lines + 1] = ("localHero id=%s hp=%s maxHp=%s x=%s y=%s"):format(tostring(hero.ObjectId),
      tostring(hero.Health), tostring(hero.MaxHealth), x and ("%.2f"):format(x) or "none", y and ("%.2f"):format(y) or "none")
  end
  Puppet.mapLines(g, lines)
end

return Puppet
