-- Authority-only world view: snapshot v2 (snap2) and the Lua-visible event
-- stream (ev2). See docs/research/guest-render.md section 9 and
-- docs/view-protocol.md for the wire format and its implementation notes.
--
-- D122 closed-source engine necessity: Hades II exposes no engine-level
-- replication stream or dirty-entity observer; wrapping stock Lua presentation
-- and spawn functions on the authority is the minimal bridge required to build
-- read-only snapshots and ev2 events without altering retail rules.
--
-- The stock rules are untouched. Wrappers record a call and then run the
-- original with the same arguments and results. Their state lives on the Game
-- instance (game.worldView), which survives a Lua reload; the first call into
-- a newer copy of this module restores every original before it wraps again.

local Codec = import("protocol/codec.lua")
local okCfg, Config = pcall(import, "config.lua")
Config = (okCfg and type(Config) == "table") and Config or nil
local Down = import("hack/down.lua")
local Hooks = import("hack/hooks.lua")
local Messages = import("protocol/messages.lua")
local RoomSync = import("multiplayer/room_sync.lua")
local SeatConfig = import("multiplayer/seat_config.lua")

local WorldView = {}

WorldView.PERIOD = 0.05
WorldView.MAX_EVENTS = 4096
-- Wrapped stock Lua entries. Engine triggers (OnProjectileCreation and
-- OnProjectileDeath) cannot be unregistered; their handlers check the state.
WorldView.WRAPPED = { "SetAnimation", "CreateAnimation", "StopAnimation", "SetAlpha", "SetScale", "SetColor",
  "Damage", "CreateProjectileFromUnit", "PlaySpeech", "CreateAnimationsBetween", "SpawnObstacle", "Teleport" }
-- D100: minimum displacement (px) for a stock Teleport call to increment an
-- entity's monotonic teleport counter `tp` and suppress snapshot velocity.
WorldView.TELEPORT_MIN_DIST = 24
-- Teleport hook runs inside seatWorld (priority 65) so fanned-out guest hero
-- teleports are captured alongside the primary hero's Teleport.
WorldView.TELEPORT_PRIORITY = 68
-- Leave room for the TCP length header and the snap2 envelope fields.
WorldView.FRAME_LIMIT = Codec.MAX_BYTES - 1024
-- One ev2 stays under half of MAX_BYTES (a room load emitted 1216 events, 57 KB).
WorldView.EVENT_LIMIT = 32 * 1024
-- D041 action state (game seconds). A hero's engine weapon reports charge and
-- fire through the stock triggers but no end: the fire phase is held this long.
WorldView.HERO_FIRE_HOLD = 0.5
-- A charge without a fire (released early) ends after this long.
WorldView.CHARGE_MAX = 3
-- Any act older than this is stale (an AI thread that died mid attack).
WorldView.ACT_MAX = 6
-- A dead unit leaves ReadActors at once (alive only); it stays in snap2 with
-- al = false this long (game seconds) while its Thing exists, so the guest
-- sees the death as state (the stock death animation runs about this long).
WorldView.DEATH_HOLD = 1.5
-- A projectile entity without a reported death leaves after this long.
WorldView.PROJ_MAX_AGE = 8
-- D097: temporary visual anchors (reticles / warning markers) safety limits.
WorldView.FX_ANCHOR_MAX_AGE = 15
WorldView.MAX_FX_ANCHORS = 128

local function finite(value)
  return type(value) == "number" and value == value and value > -math.huge and value < math.huge
end

-- Quantize world coordinates/angles to exact binary 0.5 px/deg (qHalf) and
-- velocities / static object coordinates to exact integers (qInt) so IEEE-754
-- encoding emits short 4-6 byte numbers instead of 18-byte repeating fractions.
local function qHalf(v)
  if type(v) ~= "number" or v ~= v or v == math.huge or v == -math.huge then return nil end
  return math.floor(v * 2 + 0.5) * 0.5
end

local function qInt(v)
  if type(v) ~= "number" or v ~= v or v == math.huge or v == -math.huge then return nil end
  return math.floor(v + 0.5)
end

local function stockId(value)
  return finite(value) and value > 0 and value % 1 == 0 and value <= 9007199254740991
end

local function resourceName(value)
  if Messages.validResourceName(value) then return value end
end

local function call(g, name, args)
  local fn = g[name]
  if type(fn) ~= "function" then return nil end
  local ok, result = pcall(fn, args)
  if ok then return result end
end

local function location(g, id)
  local point = call(g, "GetLocation", { Id = id })
  if type(point) == "table" then
    local x, y = point.X or point.x, point.Y or point.y
    if finite(x) and finite(y) then return x, y end
  end
end

-- D101: retail projectile queries require IsProjectile = true / ProjectileExists
-- (PowersLogic.lua:1602-1604); GetLocation({ Id = pid }) returns {} and IdExists
-- returns false for projectile IDs in the retail engine.
local function projectileLocation(g, pid, createArgs)
  local point = call(g, "GetLocation", { Id = pid, IsProjectile = true })
  if type(point) == "table" then
    local x, y = point.X or point.x, point.Y or point.y
    if finite(x) and finite(y) then return x, y end
  end
  if type(createArgs) == "table" and finite(createArgs.LocationX) and finite(createArgs.LocationY) then
    return createArgs.LocationX, createArgs.LocationY
  end
end

local function projectileExists(g, pid)
  if type(g.ProjectileExists) == "function" then
    return call(g, "ProjectileExists", { Id = pid })
  end
  if type(g.IdExists) == "function" then
    return call(g, "IdExists", { Id = pid })
  end
end

function WorldView.state(game)
  local s = game.worldView
  if not s then
    local projs = { serial = 0, ids = {}, live = {}, seqToNative = {}, nativeToSeq = {} }
    s = { events = {}, dropped = 0, rejected = 0, tick = 0,
      keys = { serial = 0, ids = {} }, projectiles = projs,
      projIdToNative = projs.seqToNative, projNativeToId = projs.nativeToSeq,
      present = {}, intact = {}, broken = {}, looks = {}, last = {}, counts = {}, acts = {}, hits = {}, custom = {},
      tempAnchors = {}, fxAnchors = {}, teleports = {}, teleported = {}, teleportCount = 0,
      externalTeleports = {}, externalTeleportSeq = 0 }
    game.worldView = s
  end
  return s
end

local function resetRoom(s, inst)
  s.keys = { inst = inst, serial = 0, ids = {} }
  local projs = { serial = 0, ids = {}, live = {}, seqToNative = {}, nativeToSeq = {} }
  s.projectiles = projs
  s.projIdToNative = projs.seqToNative
  s.projNativeToId = projs.nativeToSeq
  s.present, s.intact, s.broken, s.looks, s.last = {}, {}, {}, {}, {}
  s.acts, s.hits, s.dead, s.dying, s.lastUnits = {}, {}, {}, {}, {}
  s.tempAnchors, s.fxAnchors = {}, {}
  s.teleports, s.teleported = {}, {}
  s.externalTeleports = {}
end

-- Normalize a room projectile key ("<inst>:p<seq>" or u32) to its positive integer seq.
function WorldView.normalizeProjectileKey(projKey)
  if type(projKey) == "number" then
    if finite(projKey) and projKey >= 0 and projKey % 1 == 0 then return projKey end
    return nil
  end
  if type(projKey) == "string" then
    local seq = tonumber(projKey:match(":p(%d+)$")) or tonumber(projKey)
    if seq and finite(seq) and seq >= 0 and seq % 1 == 0 then return seq end
  end
  return nil
end

-- Resolve a room-unique projectile key (u32 seq or "<inst>:p<seq>") to its native engine ObjectId.
function WorldView.resolveNativeProjectileId(game, projKey)
  local s = type(game) == "table" and game.worldView or nil
  if type(s) ~= "table" then return nil end
  local seq = WorldView.normalizeProjectileKey(projKey)
  if seq ~= nil then
    local map = s.projIdToNative or (type(s.projectiles) == "table" and s.projectiles.seqToNative)
    if type(map) == "table" and map[seq] ~= nil then
      return map[seq]
    end
  end
  if type(projKey) == "number" then
    local rev = s.projNativeToId or (type(s.projectiles) == "table" and s.projectiles.nativeToSeq)
    if type(rev) == "table" and rev[projKey] ~= nil then
      return projKey
    end
  end
  return nil
end

-- Latest non-H2TPoseStep authority Teleport / displacement recorded for `id` (used by Server to re-seed Adjudicate).
function WorldView.externalTeleportOf(game, id)
  local s = type(game) == "table" and game.worldView or nil
  if type(s) ~= "table" or type(s.externalTeleports) ~= "table" or id == nil then return nil end
  return s.externalTeleports[id]
end

-- Records an authoritative hero displacement (e.g. SeatNavMove walk, RoomEntranceMaterialize
-- WeaponBlink, or MoveHeroToRoomPosition entrance walk) so Server:syncSeatToAdjudicate re-seeds
-- Adjudicate st.pose + tpEpoch and pushes the post-displacement anchor to the client without
-- synthesizing a visual teleport cut on peer puppets.
function WorldView.recordExternalDisplacement(game, id, x, y)
  if type(game) ~= "table" or not stockId(id) then return nil end
  if not (finite(x) and finite(y)) and type(game.location) == "function" then
    x, y = game:location(id)
  end
  if not (finite(x) and finite(y)) then return nil end
  local s = WorldView.state(game)
  s.externalTeleports = s.externalTeleports or {}
  local prev = s.externalTeleports[id]
  if prev and finite(prev.x) and finite(prev.y) then
    local dx, dy = x - prev.x, y - prev.y
    if dx * dx + dy * dy <= 1.0 then return prev end
  end
  s.externalTeleportSeq = (s.externalTeleportSeq or 0) + 1
  local rec = { seq = s.externalTeleportSeq, x = x, y = y }
  s.externalTeleports[id] = rec
  return rec
end

-- k = "<inst>:<first-seen serial>". A reused native id with a different stock
-- name, or an id that left the snapshot and came back, gets a new key.
function WorldView.key(s, id, name)
  local keys = s.keys
  if not keys.inst or not stockId(id) then return nil end
  local entry = keys.ids[id]
  if entry and (name == nil or entry.n == nil or entry.n == name) then
    entry.n = entry.n or name
    return entry.k
  end
  keys.serial = keys.serial + 1
  entry = { k = keys.inst .. ":" .. keys.serial, n = name }
  keys.ids[id] = entry
  return entry.k
end

local function count(s, name)
  s.counts[name] = (s.counts[name] or 0) + 1
end

local function push(s, ev)
  if not s.keys.inst then return end -- No loaded room: nothing to anchor the event to.
  if not Messages.validViewEvent(ev) then
    s.rejected = s.rejected + 1
    count(s, "rejected:" .. tostring(ev.k))
    return
  end
  local events = s.events
  events[#events + 1] = { tick = s.tick + 1, ev = ev }
  count(s, ev.k)
  if #events > WorldView.MAX_EVENTS then
    table.remove(events, 1)
    s.dropped = s.dropped + 1
  end
end

-- Records a validated custom ev2 event from another authority module.
function WorldView.recordEvent(game, ev, inst)
  local s = WorldView.state(game)
  if not s.keys.inst and stockId(inst) then s.keys.inst = inst end
  push(s, ev)
end

-- Resolves an authority world Thing id to its snap2 entity key without ever
-- assigning keys to screen UI widgets. Returns nil for unknown/UI ids.
function WorldView.entityKey(game, g, id)
  local s = game and game.worldView
  if not s or not s.keys or not s.keys.inst or not stockId(id) then return nil end
  local entry = s.keys.ids[id]
  if entry then return entry.k end
  if s.present and s.present[id] then return WorldView.key(s, id) end
  if type(g) == "table" then
    if type(g.ActiveEnemies) == "table" and g.ActiveEnemies[id] ~= nil then return WorldView.key(s, id) end
    if type(g.LootObjects) == "table" and g.LootObjects[id] ~= nil then return WorldView.key(s, id) end
    local run = type(g.CurrentRun) == "table" and g.CurrentRun or nil
    local hero = run and type(run.Hero) == "table" and run.Hero or nil
    if hero and hero.ObjectId == id then return WorldView.key(s, id) end
    local map = type(g.MapState) == "table" and g.MapState or nil
    if map then
      if type(map.OfferedExitDoors) == "table" and map.OfferedExitDoors[id] ~= nil then return WorldView.key(s, id) end
      if type(map.ActiveObstacles) == "table" and map.ActiveObstacles[id] ~= nil then return WorldView.key(s, id) end
    end
  end
  if s.fxAnchors and s.fxAnchors[id] then return WorldView.key(s, id, s.fxAnchors[id].n) end
  return nil
end

-- D100: explicitly marks an authority entity as teleported in the current tick
-- (used when a teleport is requested even over a short distance).
function WorldView.markTeleport(game, id, startX, startY)
  local s = game and game.worldView
  if not s or not s.keys or not s.keys.inst or not stockId(id) then return nil end
  s.teleports = s.teleports or {}
  s.teleported = s.teleported or {}
  local tp = (s.teleports[id] or 0) + 1
  s.teleports[id] = tp
  s.teleported[id] = true
  s.teleportCount = (s.teleportCount or 0) + 1
  s.lastTeleportId, s.lastTeleportTp = id, tp
  count(s, "teleport")
  -- Re-anchor same-tick pre-teleport fx create events (e.g. Boss TeleportStartFx)
  -- to the pre-teleport world coordinate so guests draw start FX at the origin.
  if finite(startX) and finite(startY) then
    local entry = s.keys.ids[id]
    if entry then
      local tick = s.tick + 1
      for i = #s.events, 1, -1 do
        local item = s.events[i]
        if item.tick ~= tick then break end
        local ev = item.ev
        if ev and ev.k == "fx" and ev.op == "create" and ev.e == entry.k then
          ev.e, ev.x, ev.y = nil, startX, startY
        end
      end
    end
  end
  return tp
end

local function teleportTargets(args)
  local ids = {}
  if type(args) ~= "table" then return ids end
  if stockId(args.Id) then ids[#ids + 1] = args.Id end
  if type(args.Ids) == "table" then
    for _, id in ipairs(args.Ids) do
      if stockId(id) then ids[#ids + 1] = id end
    end
  end
  return ids
end

local function recordExternalTeleport(s, g, ids, args)
  s.externalTeleports = s.externalTeleports or {}
  s.externalTeleportSeq = (s.externalTeleportSeq or 0) + 1
  local seq = s.externalTeleportSeq
  for _, id in ipairs(ids) do
    local ax, ay = location(g, id)
    if (not ax or not ay) and type(args) == "table" then
      if args.DestinationId == nil and finite(args.OffsetX) and finite(args.OffsetY) then
        ax, ay = args.OffsetX, args.OffsetY
      elseif stockId(args.DestinationId) then
        ax, ay = location(g, args.DestinationId)
      end
    end
    if finite(ax) and finite(ay) then
      s.externalTeleports[id] = { seq = seq, x = ax, y = ay }
    end
  end
end

local function recordTeleport(s, g, ids, before, explicit)
  if not s.keys.inst then return end
  s.teleports = s.teleports or {}
  s.teleported = s.teleported or {}
  local minDistSq = WorldView.TELEPORT_MIN_DIST * WorldView.TELEPORT_MIN_DIST
  local tick = s.tick + 1
  for _, id in ipairs(ids) do
    local b = before and before[id]
    local ax, ay = location(g, id)
    local moved = false
    if b and ax and ay then
      local dx, dy = ax - b[1], ay - b[2]
      if dx * dx + dy * dy > minDistSq then moved = true end
    elseif explicit then
      moved = true
    end
    if moved or explicit then
      local tp = (s.teleports[id] or 0) + 1
      s.teleports[id] = tp
      s.teleported[id] = true
      s.teleportCount = (s.teleportCount or 0) + 1
      s.lastTeleportId, s.lastTeleportTp = id, tp
      count(s, "teleport")
      if b then
        local entry = s.keys.ids[id]
        if entry then
          for i = #s.events, 1, -1 do
            local item = s.events[i]
            if item.tick ~= tick then break end
            local ev = item.ev
            if ev and ev.k == "fx" and ev.op == "create" and ev.e == entry.k then
              ev.e, ev.x, ev.y = nil, b[1], b[2]
            end
          end
        end
      end
    end
  end
end

local function targets(args)
  local ids = {}
  if type(args) ~= "table" then return ids end
  local one = args.DestinationId or args.Id
  if stockId(one) then ids[#ids + 1] = one end
  local many = args.DestinationIds or args.Ids
  if type(many) == "table" then
    for _, id in ipairs(many) do
      if stockId(id) then ids[#ids + 1] = id end
    end
  end
  return ids
end

local function look(s, id)
  s.looks[id] = s.looks[id] or {}
  return s.looks[id]
end

local recorders = {}

local function gameTime(s, g)
  return finite(g._worldTime) and g._worldTime or s.time or 0
end

-- Which weapon phase of an AI enemy a stock clip is (D041). The aiData is the
-- stock GetWeaponAIData merge (DefaultAIData + the weapon's AIData) for the
-- enemy's current WeaponName. Returns "act", phase, weapon; or a role without
-- an act ("idle", "hit", "death"); or "custom" for a clip no data field names.
function WorldView.classify(g, enemy, clip)
  if type(enemy) ~= "table" or type(clip) ~= "string" then return "custom" end
  if clip == enemy.ActivateAnimation or clip == enemy.SpawnAnimation then return "act", "spawn", enemy.Name end
  if clip == enemy.DeathAnimation then return "death" end
  for _, stun in pairs(type(enemy.StunAnimations) == "table" and enemy.StunAnimations or {}) do
    if stun == clip then return "hit" end
  end
  local aiData = enemy.DefaultAIData
  if type(g.GetWeaponAIData) == "function" and enemy.WeaponName then
    local ok, merged = pcall(g.GetWeaponAIData, enemy)
    if ok and type(merged) == "table" then aiData = merged end
  end
  aiData = type(aiData) == "table" and aiData or {}
  local weapon = resourceName(aiData.WeaponName or enemy.WeaponName)
  if weapon then
    if clip == aiData.PreAttackAnimation or clip == aiData.PreFireAnimation then return "act", "charge", weapon end
    if clip == aiData.FireAnimation then return "act", "fire", weapon end
    if clip == aiData.PostAttackAnimation then return "act", "recover", weapon end
  end
  local default = type(enemy.DefaultAIData) == "table" and enemy.DefaultAIData or {}
  if clip == aiData.IdleAnimation or clip == default.IdleAnimation or clip == aiData.DisabledAnimation then return "idle" end
  return "custom"
end

local function setAct(s, id, w, ph, time)
  s.acts[id] = { w = w, ph = ph, t0 = s.tick + 1, time = time }
  return s.acts[id]
end

local function isUiGroup(group)
  if type(group) ~= "string" then return false end
  return group:match("^Combat_Menu") ~= nil or group:match("^Combat_UI") ~= nil
    or group:match("^HUD") ~= nil or group:match("^Overlay") ~= nil or group:match("^Screen") ~= nil
end

local function isAnchorName(name)
  return name == "BlankObstacle" or name == "InvisibleTarget"
end

local function isGameplayTableId(s, g, id)
  if s.present and s.present[id] then return true end
  if type(g) ~= "table" then return false end
  if type(g.ActiveEnemies) == "table" and g.ActiveEnemies[id] ~= nil then return true end
  if type(g.LootObjects) == "table" and g.LootObjects[id] ~= nil then return true end
  local map = type(g.MapState) == "table" and g.MapState or nil
  if map then
    if type(map.OfferedExitDoors) == "table" and map.OfferedExitDoors[id] ~= nil then return true end
    if type(map.ActiveObstacles) == "table" and map.ActiveObstacles[id] ~= nil then return true end
  end
  return false
end

-- D097/D099: promotes a temporary world-space BlankObstacle/InvisibleTarget
-- (spawned via SpawnObstacle, never CreateScreenObstacle UI widgets) or
-- MapState.Reticles entry into s.fxAnchors when an animation or reticle is
-- attached to it. World-attached anchors (Attach = true, e.g. NPC ChatBubbleId
-- with Group = "Combat_UI") are allowed even in Combat_UI draw groups because
-- they follow a world entity rather than screen space.
local function ensureFxAnchor(s, g, id, groupHint)
  if not s.keys.inst or not stockId(id) then return nil end
  s.fxAnchors = s.fxAnchors or {}
  s.tempAnchors = s.tempAnchors or {}
  local existing = s.fxAnchors[id]
  if existing then return existing end
  local map = type(g) == "table" and type(g.MapState) == "table" and g.MapState or nil
  local reticleAnim = map and type(map.Reticles) == "table" and map.Reticles[id] or nil
  local temp = s.tempAnchors[id]
  local attached = temp and temp.att ~= nil
  if not attached and isUiGroup(groupHint) then return nil end
  if not temp and not reticleAnim then return nil end
  if not reticleAnim and isGameplayTableId(s, g, id) then return nil end
  local anchor = {
    n = (temp and temp.n) or "BlankObstacle",
    g = (temp and temp.g) or resourceName(groupHint) or (reticleAnim and "FX_Terrain_Top" or nil),
    att = temp and temp.att or nil,
    oz = temp and temp.oz or nil,
    mkr = temp and temp.mkr or nil,
    time = gameTime(s, g),
  }
  s.fxAnchors[id] = anchor
  return anchor
end

function recorders.SpawnObstacle(s, args, results, g)
  if type(args) ~= "table" or not s.keys.inst then return end
  if args.UseScreenLocation == true or args.H2TView == true then return end
  local id = results[1]
  if not stockId(id) then return end
  local grp = resourceName(args.Group or args.GroupName)
  local attached = args.Attach == true and stockId(args.DestinationId)
  if isAnchorName(args.Name) and (attached or not isUiGroup(grp)) then
    s.tempAnchors = s.tempAnchors or {}
    s.tempAnchors[id] = {
      n = args.Name,
      g = grp,
      att = attached and args.DestinationId or nil,
      oz = attached and finite(args.OffsetZ) and args.OffsetZ or nil,
      mkr = attached and resourceName(args.AttachToMarkerName) or nil,
      time = gameTime(s, g),
    }
  end
end

function recorders.SetAnimation(s, args, g)
  local clip = type(args) == "table" and args.Name
  local grp = type(args) == "table" and resourceName(args.Group or args.GroupName) or nil
  local sr = type(args) == "table" and finite(args.ScaleRadius) and args.ScaleRadius > 0 and args.ScaleRadius or nil
  local sp = type(args) == "table" and finite(args.SpeedMultiplier) and args.SpeedMultiplier or nil
  for _, id in ipairs(targets(args)) do
    local anchor = ensureFxAnchor(s, g, id, grp)
    local key
    if anchor then
      local validClip = resourceName(clip)
      if validClip then anchor.clip = validClip end
      if sr then anchor.sr = sr end
      if grp then anchor.g = grp end
      if sp then anchor.sp = sp end
      anchor.stopped = nil
      anchor.time = gameTime(s, g)
      key = WorldView.key(s, id, anchor.n)
    else
      key = WorldView.key(s, id)
    end
    push(s, { k = "anim", e = key, clip = clip, sp = sp, sr = sr, g = grp })
    local enemy = g and type(g.ActiveEnemies) == "table" and g.ActiveEnemies[id]
    -- The stock kill removes the unit from ActiveEnemies before its
    -- DeathAnimation plays: match the clip against the last snapshot's unit.
    local last = s.lastUnits and s.lastUnits[id]
    local data = last and g and type(g.EnemyData) == "table" and g.EnemyData[last.n]
    if type(data) == "table" and clip ~= nil and clip == data.DeathAnimation then
      s.dying = s.dying or {}
      s.dying[id] = true
    end
    if type(enemy) == "table" and s.keys.inst then
      local role, ph, w = WorldView.classify(g, enemy, clip)
      count(s, "clip:" .. role)
      if role == "death" then
        s.dying = s.dying or {}
        s.dying[id] = true
      end
      if role == "act" and resourceName(w) then
        setAct(s, id, w, ph, gameTime(s, g))
      elseif role ~= "hit" then
        -- A clip outside every weapon phase ends the act; an unnamed one stays on ev2 anim.
        s.acts[id] = nil
        if role == "custom" and type(clip) == "string" then
          local name = tostring(enemy.Name) .. ":" .. clip
          s.custom[name] = (s.custom[name] or 0) + 1
        end
      end
    end
  end
end

-- Stock OnWeaponCharging/OnWeaponFired (engine weapons: the heroes' staff,
-- cast, dash). Only non-enemies take these acts; AI enemies are classified by clip.
function WorldView.onWeapon(s, g, args, ph)
  if type(args) ~= "table" or not s.keys.inst then return end
  local owner = type(args.OwnerTable) == "table" and args.OwnerTable.ObjectId or args.triggeredById
  local w = resourceName(args.name)
  if not stockId(owner) or not w then return end
  if type(g.ActiveEnemies) == "table" and g.ActiveEnemies[owner] then return end
  setAct(s, owner, w, ph, gameTime(s, g)).hero = true
  count(s, "weapon:" .. ph)
end

local function fx(s, op, args, extra)
  local ids = targets(args)
  if #ids == 0 and type(args) == "table" and finite(args.LocationX) and finite(args.LocationY) then
    local ev = { k = "fx", op = op, x = args.LocationX, y = args.LocationY }
    for key, value in pairs(extra) do ev[key] = value end
    push(s, ev)
  end
  for _, id in ipairs(ids) do
    local ev = { k = "fx", op = op, e = WorldView.key(s, id) }
    for key, value in pairs(extra) do ev[key] = value end
    push(s, ev)
    if op == "alpha" then look(s, id).vis = extra.val end
    if op == "scale" then look(s, id).sc = extra.val end
  end
end

function recorders.CreateAnimation(s, args, g)
  if args.UseScreenLocation == true then return end
  local grp = resourceName(args.Group or args.GroupName)
  if isUiGroup(grp) then return end
  for _, id in ipairs(targets(args)) do
    local anchor = ensureFxAnchor(s, g, id, grp)
    if anchor then
      local validName = resourceName(args.Name)
      if validName then
        anchor.fxNames = anchor.fxNames or {}
        anchor.fxNames[validName] = true
      end
      if grp and not anchor.g then anchor.g = grp end
      anchor.stopped = nil
      anchor.time = gameTime(s, g)
      WorldView.key(s, id, anchor.n)
    end
  end
  fx(s, "create", args, {
    name = args.Name,
    g = grp,
    ox = finite(args.OffsetX) and args.OffsetX ~= 0 and args.OffsetX or nil,
    oy = finite(args.OffsetY) and args.OffsetY ~= 0 and args.OffsetY or nil,
    sc = finite(args.Scale) and args.Scale > 0 and args.Scale ~= 1 and args.Scale or nil,
    sr = finite(args.ScaleRadius) and args.ScaleRadius > 0 and args.ScaleRadius or nil,
    a = finite(args.Angle) and args.Angle or nil,
  })
end

function recorders.StopAnimation(s, args, g)
  local names = {}
  if type(args.Name) == "string" then
    names[1] = args.Name
  elseif type(args.Names) == "table" then
    for _, n in ipairs(args.Names) do
      if type(n) == "string" then names[#names + 1] = n end
    end
  end
  for _, name in ipairs(names) do
    fx(s, "stop", args, { name = name })
  end
  if s.fxAnchors then
    local map = type(g) == "table" and type(g.MapState) == "table" and g.MapState or nil
    local reticles = map and type(map.Reticles) == "table" and map.Reticles or nil
    for _, id in ipairs(targets(args)) do
      local anchor = s.fxAnchors[id]
      if anchor then
        if #names == 0 then
          anchor.clip, anchor.fxNames = nil, nil
        else
          for _, name in ipairs(names) do
            if anchor.clip == name then anchor.clip = nil end
            if anchor.fxNames then anchor.fxNames[name] = nil end
          end
        end
        if not anchor.clip and (not anchor.fxNames or next(anchor.fxNames) == nil)
          and not (reticles and reticles[id]) then
          anchor.stopped = true
        end
      end
    end
  end
end

-- D097: forward CreateAnimationsBetween (tether/beam/line attack telegraphs).
function recorders.CreateAnimationsBetween(s, args, g)
  if type(args) ~= "table" or not s.keys.inst then return end
  local grp = resourceName(args.Group or args.GroupName)
  if isUiGroup(grp) then return end
  local anim = resourceName(args.Animation)
  if not anim then return end
  local fromId, toId = args.Id, args.DestinationId
  local e, x, y
  if stockId(fromId) then
    local entry = s.keys.ids[fromId]
    if entry then e = entry.k else x, y = location(g, fromId) end
  end
  local e2, x2, y2
  if stockId(toId) then
    local entry = s.keys.ids[toId]
    if entry then e2 = entry.k else x2, y2 = location(g, toId) end
  end
  if (not e and not x) or (not e2 and not x2) then return end
  local uz = nil
  if type(args.UseZLocation) == "boolean" then uz = args.UseZLocation end
  push(s, {
    k = "between",
    name = anim,
    e = e, e2 = e2,
    x = x, y = y,
    x2 = x2, y2 = y2,
    g = grp,
    st = args.Stretch == true or nil,
    mst = args.MaintainStretch == true or nil,
    uz = uz,
    sa = args.SetAnimation == true or nil,
  })
end

local function duration(args)
  return finite(args.Duration) and args.Duration or nil
end

function recorders.SetAlpha(s, args)
  fx(s, "alpha", args, { val = args.Fraction, dur = duration(args) })
end

function recorders.SetScale(s, args)
  fx(s, "scale", args, { val = args.Fraction, dur = duration(args) })
end

local function normalizeColor(color)
  if type(color) ~= "table" then return nil end
  local r = color[1] or color.R or color.r
  local g = color[2] or color.G or color.g
  local b = color[3] or color.B or color.b
  local a = color[4] or color.A or color.a or 255
  if finite(r) and finite(g) and finite(b) and finite(a) then
    return { r, g, b, a }
  end
end

function recorders.SetColor(s, args)
  fx(s, "color", args, { color = normalizeColor(args.Color), dur = duration(args) })
end

-- D041/D065/D078: capture stock PlaySpeech cues with subtitles enabled.
-- DisplayTextLine calls PlaySpeechCue(cue, nil, nil, "Interrupt", false) and
-- is synced independently via room.dlg + DialogueView; skip UseSubtitles == false.
function recorders.PlaySpeech(s, args)
  if type(args) ~= "table" then return end
  local cue = args.Name
  if not Messages.validCue(cue) or cue == "/EmptyCue" then return end
  if args.UseSubtitles == false then return end
  local entry = stockId(args.Id) and s.keys and s.keys.ids and s.keys.ids[args.Id] or nil
  local ev = {
    k = "speech",
    cue = cue,
    e = entry and entry.k or nil,
    q = resourceName(args.Queue),
    sub = true,
    col = normalizeColor(args.SubtitleColor),
  }
  local before = s.counts.speech or 0
  push(s, ev)
  if (s.counts.speech or 0) > before then
    s.speechEvents = (s.speechEvents or 0) + 1
    s.speechLastCue = cue
  end
end

local function projectile(s, g, pid, name, ownerId, angle, createArgs)
  local list = s.projectiles
  if not s.keys.inst or not stockId(pid) or list.ids[pid] then return end
  list.serial = list.serial + 1
  local seq = list.serial
  local key = s.keys.inst .. ":p" .. seq
  list.ids[pid] = key
  list.seqToNative = list.seqToNative or {}
  list.nativeToSeq = list.nativeToSeq or {}
  s.projIdToNative = list.seqToNative
  s.projNativeToId = list.nativeToSeq
  list.seqToNative[seq] = pid
  list.nativeToSeq[pid] = seq
  local ft = type(createArgs) == "table" and createArgs.FireFromTarget == true or nil
  -- True launch angle (D101): explicit args.Angle -> angle to destination
  -- (when not FireFromTarget) -> owner facing fallback. Never query
  -- GetAngle({ Id = pid }) on a projectile ID: the retail engine looks up
  -- Things only and returns default 0, locking every player projectile to 0 deg.
  if not finite(angle) and type(createArgs) == "table" and not ft
    and stockId(createArgs.DestinationId) and stockId(ownerId) then
    local ba = call(g, "GetAngleBetween", { Id = ownerId, DestinationId = createArgs.DestinationId })
    if finite(ba) then angle = ba end
  end
  if not finite(angle) and stockId(ownerId) then
    angle = call(g, "GetAngle", { Id = ownerId })
  end
  -- True spawn location (D097/D101): engine GetLocation(pid, IsProjectile=true)
  -- or triggerArgs LocationX/Y first, then exact FireFromTarget/DestinationId/
  -- FireFromId/ownerId+BarrelLength fallback so targeted AoEs (e.g. HecateMeteor)
  -- land at the target, never at boss feet.
  local x, y = projectileLocation(g, pid, createArgs)
  if not x then
    if ft and stockId(createArgs.DestinationId) then
      x, y = location(g, createArgs.DestinationId)
    elseif type(createArgs) == "table" and stockId(createArgs.FireFromId) then
      x, y = location(g, createArgs.FireFromId)
    elseif stockId(ownerId) then
      x, y = location(g, ownerId)
      if x and type(createArgs) == "table" and finite(createArgs.BarrelLength) and createArgs.BarrelLength ~= 0 and finite(angle) then
        local rad = math.rad(angle)
        x = x + math.cos(rad) * createArgs.BarrelLength
        y = y - math.sin(rad) * createArgs.BarrelLength
      end
    end
    if x and type(createArgs) == "table" then
      if finite(createArgs.OffsetX) then x = x + createArgs.OffsetX end
      if finite(createArgs.OffsetY) then y = y + createArgs.OffsetY end
    end
  end
  local speed = call(g, "GetProjectileDataValue", { Id = pid, Property = "Speed" })
  local range = type(createArgs) == "table" and finite(createArgs.Range) and createArgs.Range > 0 and createArgs.Range
    or call(g, "GetProjectileDataValue", { Id = pid, Property = "Range" })
  local sc = type(createArgs) == "table" and finite(createArgs.ScaleMultiplier) and createArgs.ScaleMultiplier > 0
    and createArgs.ScaleMultiplier ~= 1 and createArgs.ScaleMultiplier or nil
  local br = type(createArgs) == "table" and finite(createArgs.BlastRadiusModifier) and createArgs.BlastRadiusModifier > 0
    and createArgs.BlastRadiusModifier ~= 1 and createArgs.BlastRadiusModifier or nil
  local sm = type(createArgs) == "table" and finite(createArgs.SpeedMultiplier) and createArgs.SpeedMultiplier > 0
    and createArgs.SpeedMultiplier ~= 1 and createArgs.SpeedMultiplier or nil
  local tgt
  if type(createArgs) == "table" and not ft and stockId(createArgs.DestinationId) then
    local entry = s.keys.ids[createArgs.DestinationId]
    if entry then tgt = entry.k end
  end
  local ev = { k = "proj", p = key, n = name, o = stockId(ownerId) and WorldView.key(s, ownerId) or nil,
    x = x, y = y, a = finite(angle) and angle or nil,
    spd = finite(speed) and speed or nil, rng = finite(range) and range or nil,
    sc = sc, br = br, sm = sm, ft = ft, tgt = tgt }
  push(s, ev)
  -- D041: the projectile is also an entity of the following snapshots until
  -- its death (OnProjectileDeath), its range or PROJ_MAX_AGE.
  if Messages.validResourceName(name) and finite(x) and finite(y) then
    list.live[pid] = { k = key, seq = seq, nativeId = pid, n = name, o = ev.o, x0 = x, y0 = y, a = ev.a or 0, spd = ev.spd, rng = ev.rng,
      sc = sc, br = br, sm = sm, ft = ft, tgt = tgt, t0 = s.tick + 1, time = gameTime(s, g) }
  end
end

-- AI projectiles come from Lua (AIFireProjectile -> CreateProjectileFromUnit).
function recorders.CreateProjectileFromUnit(s, args, results, g)
  if type(args) ~= "table" then return end
  projectile(s, g, results[1], args.Name, args.Id, args.Angle, args)
end

-- D041 death-as-state tracking: mark victims that hit 0 hp so they remain in
-- snap2 with al = false for DEATH_HOLD. Visual hit flash and combat numbers
-- are derived strictly on the Layer-3 client from snap2 hp deltas.
function recorders.Damage(s, victim)
  if type(victim) ~= "table" or not finite(victim.Health) then return end
  if victim.Health <= 0 and stockId(victim.ObjectId) then
    s.dying = s.dying or {}
    s.dying[victim.ObjectId] = true
  end
end

function WorldView.onProjectileCreated(s, g, args)
  if type(args) ~= "table" then return end
  projectile(s, g, args.ProjectileId, args.name, args.triggeredById, args.Angle, args)
end

function WorldView.onProjectileDeath(s, _, args)
  if type(args) ~= "table" or not stockId(args.ProjectileId) then return end
  local key = s.projectiles.ids[args.ProjectileId]
  if key then
    s.projectiles.ids[args.ProjectileId] = nil
    s.projectiles.live[args.ProjectileId] = nil
    push(s, { k = "pend", p = key })
  end
end

-- The recorder hook of one retail global (registry owner "worldView",
-- hack/hooks.lua): records around the call, never changes it.
local function hookFor(s, g, name)
  local record = recorders[name]
  if name == "Damage" then
    return function(nextFn, victim, triggerArgs, ...)
      local results = table.pack(nextFn(victim, triggerArgs, ...))
      if type(victim) == "table" then pcall(record, s, victim) end
      return table.unpack(results, 1, results.n)
    end
  elseif name == "CreateProjectileFromUnit" or name == "SpawnObstacle" then
    return function(nextFn, args, ...)
      local rawArgs = args
      if type(args) == "table" and args.H2TView ~= nil then
        local copy = {}
        for k, v in pairs(args) do
          if k ~= "H2TView" then copy[k] = v end
        end
        args = copy
      end
      local results = table.pack(nextFn(args, ...))
      pcall(record, s, rawArgs, results, g)
      return table.unpack(results, 1, results.n)
    end
  elseif name == "Teleport" then
    return function(nextFn, args, ...)
      local before, ids, explicit, poseStep
      if type(args) == "table" then
        explicit = args.H2TTeleport == true
        poseStep = args.H2TPoseStep == true
        if explicit or poseStep then
          local copy = {}
          for k, v in pairs(args) do
            if k ~= "H2TTeleport" and k ~= "H2TPoseStep" then copy[k] = v end
          end
          args = copy
        end
        if not poseStep then
          ids = teleportTargets(args)
          if s.keys.inst and #ids > 0 then
            before = {}
            for _, id in ipairs(ids) do
              local bx, by = location(g, id)
              if bx and by then before[id] = { bx, by } end
            end
          end
        end
      end
      local results = table.pack(nextFn(args, ...))
      if ids and #ids > 0 then
        if s.keys.inst then
          pcall(recordTeleport, s, g, ids, before, explicit)
        end
        pcall(recordExternalTeleport, s, g, ids, args)
      end
      return table.unpack(results, 1, results.n)
    end
  elseif name == "PlaySpeech" then
    return function(nextFn, args, ...)
      if type(args) == "table" then pcall(record, s, args, g) end
      -- D078: when authorityPresentation is off (default), suppress subtitle
      -- display on the authority window via a shallow copy without mutating
      -- caller args; nextFn still runs so speechId / waitUntil / SpeechRecord
      -- timing and state remain 100% identical to retail.
      local suppress = not (config ~= nil and config.authorityPresentation == true)
      if suppress and type(args) == "table" and args.UseSubtitles ~= false then
        local copy = {}
        for k, v in pairs(args) do copy[k] = v end
        copy.UseSubtitles = false
        s.speechSuppressed = (s.speechSuppressed or 0) + 1
        count(s, "speechSuppressed")
        return nextFn(copy, ...)
      end
      return nextFn(args, ...)
    end
  end
  return function(nextFn, args, ...)
    if type(args) == "table" then pcall(record, s, args, g) end
    return nextFn(args, ...)
  end
end

-- The authority's registry (Game:Hooks), or this state's own (a bare game).
local function registry(s, game)
  if type(game.Hooks) == "function" then return game:Hooks() end
  s.registry = s.registry or Hooks.new()
  return s.registry
end

local function registerWeaponTriggers(s, g)
  if s.weaponTriggers then return end
  local charging, fired = g.OnWeaponCharging, g.OnWeaponFired
  if type(charging) ~= "function" or type(fired) ~= "function" then return end
  s.weaponTriggers = true
  charging({ function(args)
    local module = s.module
    if module and module.onWeapon then pcall(module.onWeapon, s, g, args, "charge") end
  end })
  fired({ function(args)
    local module = s.module
    if module and module.onWeapon then pcall(module.onWeapon, s, g, args, "fire") end
  end })
end

local function registerTriggers(s, g)
  registerWeaponTriggers(s, g)
  if s.triggers then return end
  local created, ended = g.OnProjectileCreation, g.OnProjectileDeath
  if type(created) ~= "function" or type(ended) ~= "function" then return end
  s.triggers = true
  created({ function(args)
    local module = s.module
    if module then pcall(module.onProjectileCreated, s, g, args) end
  end })
  ended({ function(args)
    local module = s.module
    if module then pcall(module.onProjectileDeath, s, g, args) end
  end })
end

-- Unhook every recorder (the registry puts each original back once no other
-- owner hooks it; a retained dispatcher passes straight through).
function WorldView.restore(s, g)
  if s.registryOf then Hooks.sync(s.registryOf, g, "worldView", {}) end
  s.module = nil
end

-- Hooks this module copy's recorders (one layer per global; a reload's copy
-- replaces them in the same chain).
function WorldView.install(game, g)
  local s = WorldView.state(game)
  if s.module == WorldView then return s end
  s.registryOf = registry(s, game)
  local specs = {}
  for _, name in ipairs(WorldView.WRAPPED) do
    local prio = name == "Teleport" and WorldView.TELEPORT_PRIORITY or nil
    specs[#specs + 1] = { name, hookFor(s, g, name), prio }
  end
  Hooks.sync(s.registryOf, g, "worldView", specs)
  s.module = WorldView
  registerTriggers(s, g)
  return s
end

-- Called every game update. After a reload, swap the old wrappers for this copy.
function WorldView.adopt(game, g)
  local s = game.worldView
  if s and s.module and s.module ~= WorldView then WorldView.install(game, g) end
end

local function velocity(s, e, id, time, actor)
  local last = s.last[id]
  if s.teleported and s.teleported[id] then
    -- D100: a Teleport is a direct coordinate jump, never movement velocity.
    e.vx, e.vy = 0, 0
  elseif last and time > last.time and e.x and e.y then
    local dt = time - last.time
    e.vx, e.vy = qInt((e.x - last.x) / dt), qInt((e.y - last.y) / dt)
    if e.vx == 0 and e.vy == 0 and type(actor) == "table"
      and (finite(actor.authVx) or finite(actor.authVy)) then
      e.vx = qInt(actor.authVx or 0)
      e.vy = qInt(actor.authVy or 0)
    end
  end
  if e.x and e.y then s.next[id] = { x = e.x, y = e.y, time = time } end
end

local function actorEntity(s, actor, class, time)
  local name = resourceName(actor.kind)
  local e = { k = WorldView.key(s, actor.id, name), id = actor.id, c = class, n = name,
    x = qHalf(actor.x), y = qHalf(actor.y), a = qHalf(actor.facing), hp = actor.hp, mhp = actor.maxHp, al = actor.alive }
  if class == "hero" and Messages.validTick(actor.playerId) and actor.playerId >= 1 then e.s = actor.playerId end
  local tp = s.teleports and s.teleports[actor.id]
  if tp and tp > 0 then e.tp = tp end
  local looks = s.looks[actor.id]
  if looks then e.vis, e.sc = looks.vis, looks.sc end
  velocity(s, e, actor.id, time, actor)
  -- hitT: the tick of the last hp drop seen between two snapshots.
  s.acts, s.hits = s.acts or {}, s.hits or {} -- a state from before a reload
  local hit = s.hits[actor.id]
  if not hit then hit = {}; s.hits[actor.id] = hit end
  if finite(actor.hp) and finite(hit.hp) and actor.hp < hit.hp then hit.t = s.tick end
  hit.hp = actor.hp
  e.hitT = hit.t
  e.act = WorldView.act(s, actor.id, e, time)
  return e
end

-- The entity's act, or nil once it is over (D041).
function WorldView.act(s, id, e, time)
  local act = s.acts[id]
  if not act then return nil end
  local age = time - (act.time or time)
  local moving = (e.vx or 0) ~= 0 or (e.vy or 0) ~= 0
  local over = age > WorldView.ACT_MAX or age < 0
    or (act.hero and act.ph == "fire" and age > WorldView.HERO_FIRE_HOLD)
    or (act.ph == "charge" and age > WorldView.CHARGE_MAX)
    -- A unit back on its feet after the recovery: locomotion again.
    or (not act.hero and act.ph == "recover" and moving and act.still)
  if act.ph == "recover" and not moving then act.still = true end
  if over then s.acts[id] = nil; return nil end
  return { w = act.w, ph = act.ph, t0 = act.t0 }
end

-- Live projectiles as entities: live engine position when readable, else launch
-- point + speed along the angle (screen angle, y grows downward), held at range.
local function projectileEntities(s, g, time, add)
  local ids = {}
  for pid in pairs(s.projectiles.live or {}) do ids[#ids + 1] = pid end
  table.sort(ids)
  for _, pid in ipairs(ids) do
    local p = s.projectiles.live[pid]
    local age = math.max(0, time - p.time)
    local distance = age * (p.spd or 0)
    -- D097/D101: prefer engine ProjectileExists(pid) (falling back to IdExists
    -- in mocks) over distance/range heuristic so ARC lasers, HOMING orbs, and
    -- returning rings stay live in snap2 for their full engine lifetime.
    local exists = projectileExists(g, pid)
    if exists == true then p.seenAlive = true end
    local alive = exists == true
    local dead = p.seenAlive == true and exists == false
    if dead or age > WorldView.PROJ_MAX_AGE or (not alive and p.rng and p.spd and p.spd > 0 and distance > p.rng + p.spd * 0.25) then
      s.projectiles.live[pid] = nil
    else
      local lx, ly = projectileLocation(g, pid)
      if not lx then
        if p.rng then distance = math.min(distance, p.rng) end
        local radians = math.rad(p.a)
        lx, ly = p.x0 + math.cos(radians) * distance, p.y0 - math.sin(radians) * distance
      end
      local seq = p.seq or WorldView.normalizeProjectileKey(p.k)
      add({ k = p.k, id = seq, c = "proj", n = p.n, o = p.o, x = qHalf(lx), y = qHalf(ly), a = qHalf(p.a),
        spd = p.spd, rng = p.rng, sc = p.sc, br = p.br, sm = p.sm, ft = p.ft, tgt = p.tgt, t0 = p.t0 })
    end
  end
end

-- D097: Lua-side ground reticles (MapState.Reticles) and temporary BlankObstacle
-- / InvisibleTarget visual anchors carrying active SetAnimation / CreateAnimation.
local function readFxAnchors(s, g, time, seen, add)
  s.fxAnchors = s.fxAnchors or {}
  s.tempAnchors = s.tempAnchors or {}
  local map = type(g.MapState) == "table" and g.MapState or nil
  local reticles = map and type(map.Reticles) == "table" and map.Reticles or nil
  local exists = function(id) return call(g, "IdExists", { Id = id }) == true end
  if reticles then
    for id, anim in pairs(reticles) do
      if stockId(id) and not seen[id] and exists(id) then
        local anchor = s.fxAnchors[id]
        if not anchor then
          local temp = s.tempAnchors[id]
          anchor = { n = (temp and temp.n) or "BlankObstacle", g = (temp and temp.g) or "FX_Terrain_Top", time = time }
          s.fxAnchors[id] = anchor
        end
        if not anchor.clip then anchor.clip = resourceName(anim) end
        anchor.stopped = nil
        anchor.reticle = true
      end
    end
  end
  local ids = {}
  for id in pairs(s.fxAnchors) do
    if stockId(id) then ids[#ids + 1] = id end
  end
  table.sort(ids)
  local emitted = 0
  for _, id in ipairs(ids) do
    local anchor = s.fxAnchors[id]
    local inReticles = reticles ~= nil and reticles[id] ~= nil
    local expired = (not inReticles) and (anchor.stopped == true or (time - (anchor.time or time)) > WorldView.FX_ANCHOR_MAX_AGE)
    if seen[id] or expired or not exists(id) then
      s.fxAnchors[id] = nil
      s.tempAnchors[id] = nil
    elseif emitted < WorldView.MAX_FX_ANCHORS then
      local x, y = location(g, id)
      if x and y then
        local a = call(g, "GetAngle", { Id = id })
        local looks = s.looks and s.looks[id]
        local attKey
        if stockId(anchor.att) and s.keys.ids[anchor.att] then
          attKey = s.keys.ids[anchor.att].k
        end
        local e = {
          k = WorldView.key(s, id, anchor.n or "BlankObstacle"),
          id = id,
          c = "fx",
          n = anchor.n or "BlankObstacle",
          x = qHalf(x), y = qHalf(y),
          a = finite(a) and qHalf(a) or nil,
          vis = looks and looks.vis or nil,
          sc = looks and looks.sc or nil,
          tp = s.teleports and s.teleports[id] or nil,
        }
        add(e, id)
        emitted = emitted + 1
      end
    end
  end
  -- Prune dead temporary anchors that never received an animation.
  for id, temp in pairs(s.tempAnchors) do
    if not s.fxAnchors[id] and ((time - (temp.time or time)) > WorldView.FX_ANCHOR_MAX_AGE or not exists(id)) then
      s.tempAnchors[id] = nil
    end
  end
end

local function sortedIds(map)
  local ids = {}
  for id, value in pairs(type(map) == "table" and map or {}) do
    if stockId(id) and type(value) == "table" then ids[#ids + 1] = id end
  end
  table.sort(ids)
  return ids
end

local function breakable(value)
  return value.GenusName == "Breakable" or value.BreakableValueOptions ~= nil
end

local function zLocation(g, id)
  local z = call(g, "GetZLocation", { Id = id })
  return finite(z) and z or 0
end

local function engineVelocity(g, id)
  local v = call(g, "GetVelocity", { Id = id })
  if type(v) == "table" then
    local vx = finite(v.X or v.x) and (v.X or v.x) or nil
    local vy = finite(v.Y or v.y) and (v.Y or v.y) or nil
    local vz = finite(v.Z or v.z) and (v.Z or v.z) or nil
    if vx or vy or vz then return vx or 0, vy or 0, vz or 0 end
  elseif finite(v) then
    return v, 0, 0
  end
  return nil, nil, nil
end

local function classifyObjectKind(value)
  if type(value) ~= "table" then return "other", "other" end
  local fn = value.OnUsedFunctionName
  if breakable(value) then return "breakable", "breakable" end
  if fn == "UseHealthFountain" or value.HealFraction ~= nil then return "fountain", "fountain" end
  if fn == "UseConsumableItem" then return "pickup", "pickup" end
  if fn == "UseStoreItem" or value.Cost ~= nil and value.ResourceCosts ~= nil then return "shopItem", "other" end
  if fn == "UseHarvestPoint" or fn == "UseFishingPoint" or fn == "UseExorcismPoint" or fn == "UseShovelPoint" then
    return "harvest", "other"
  end
  if fn == "UseChallengeSwitch" or value.ChallengeSwitch ~= nil then return "challengeSwitch", "other" end
  if value.AmmoPack == true or value.Name == "LobAmmoPack" then return "ammoPack", "other" end
  if value.Cover == true or value.IsCover == true then return "cover", "other" end
  if value.HubFacility == true then return "hubFacility", "other" end
  return nil, nil
end

local function objectStateOf(value, kind)
  if type(value) ~= "table" then return "present" end
  if kind == "door" then
    if value.Used == true then return "used" end
    return value.ReadyToUse == true and "unlocked" or "locked"
  elseif kind == "breakable" then
    return value.Broken == true and "broken" or "intact"
  elseif kind == "cover" then
    return value.Raised == false and "used" or "intact"
  elseif kind == "fountain" or kind == "shopItem" or kind == "harvest" or kind == "challengeSwitch" then
    if value.Used == true or value.UseableOn == false then return "used" end
    return "available"
  elseif kind == "loot" or kind == "pickup" or kind == "ammoPack" then
    if value.Taken == true or value.Used == true then return "taken" end
    return "present"
  end
  return "present"
end

-- D137 M-02 (flipped) & M-03 (encounterName, encounterSpawns, challengeEncounterName) reader.
function WorldView.readRoomMeta(g)
  if type(g) ~= "table" then
    return { flipped = false, encounterName = nil, encounterSpawns = {}, challengeEncounterName = nil }
  end
  local run = type(g.CurrentRun) == "table" and g.CurrentRun or nil
  local curRoom = run and type(run.CurrentRoom) == "table" and run.CurrentRoom or nil
  local flipped = curRoom ~= nil and curRoom.Flipped == true
  local enc = curRoom and type(curRoom.Encounter) == "table" and curRoom.Encounter or nil
  local encName = enc and resourceName(enc.Name) or nil
  local chEnc = curRoom and type(curRoom.ChallengeEncounter) == "table" and curRoom.ChallengeEncounter or nil
  local chEncName = (chEnc and resourceName(chEnc.Name))
    or (curRoom and resourceName(curRoom.ChallengeEncounterName)) or nil
  local spawns, seen = {}, {}
  local function addSpawn(name)
    local valid = resourceName(name)
    if valid and not seen[valid] then
      seen[valid] = true
      spawns[#spawns + 1] = valid
    end
  end
  if type(enc) == "table" then
    if type(enc.Spawns) == "table" then
      for _, entry in pairs(enc.Spawns) do
        if type(entry) == "string" then
          addSpawn(entry)
        elseif type(entry) == "table" then
          addSpawn(entry.Name)
        end
      end
    end
    if type(enc.EnemySet) == "table" then
      for _, name in ipairs(enc.EnemySet) do addSpawn(name) end
    end
    if type(enc.SpawnWaves) == "table" then
      for _, wave in ipairs(enc.SpawnWaves) do
        if type(wave) == "table" and type(wave.Spawns) == "table" then
          for _, sp in ipairs(wave.Spawns) do
            if type(sp) == "table" then addSpawn(sp.Name) end
          end
        end
      end
    end
  end
  table.sort(spawns)
  return {
    flipped = flipped,
    encounterName = encName,
    encounterSpawns = spawns,
    challengeEncounterName = chEncName,
  }
end

-- Helper: extract active effects map for E-05 (enemy) or H-11 (hero).
local function readActiveEffects(g, unit, id, isEnemy)
  local out = {}
  local raw = type(unit) == "table" and type(unit.ActiveEffects) == "table" and unit.ActiveEffects or nil
  if raw then
    local names = {}
    for effName in pairs(raw) do names[#names + 1] = effName end
    table.sort(names)
    for _, effName in ipairs(names) do
      local v = raw[effName]
      if type(v) == "table" then
        local entry = {
          stacks = finite(v.stacks or v.Stacks) and math.max(1, math.floor(v.stacks or v.Stacks)) or 1,
          remainingSec = finite(v.remainingSec or v.TimeRemaining) and math.max(0, v.remainingSec or v.TimeRemaining) or 0,
          modifier = finite(v.modifier or v.Modifier) and (v.modifier or v.Modifier) or 1,
        }
        if isEnemy then
          entry.sourceKey = v.sourceKey or v.SourceKey
          entry.isVulnerability = v.isVulnerability == true or v.IsVulnerability == true
          entry.wasBlockedAtApply = v.wasBlockedAtApply == true or v.WasBlockedAtApply == true
        end
        out[effName] = entry
      elseif finite(v) and v > 0 then
        local rem = id and call(g, "GetEffectTimeRemaining", { Id = id, EffectName = effName })
        local entry = {
          stacks = math.max(1, math.floor(v)),
          remainingSec = finite(rem) and math.max(0, rem) or 0,
          modifier = 1,
        }
        if isEnemy then
          entry.isVulnerability = type(unit.VulnerabilityEffects) == "table" and unit.VulnerabilityEffects[effName] == true or false
          entry.wasBlockedAtApply = false
        end
        out[effName] = entry
      elseif v == true then
        local rem = id and call(g, "GetEffectTimeRemaining", { Id = id, EffectName = effName })
        local entry = {
          stacks = 1,
          remainingSec = finite(rem) and math.max(0, rem) or 0,
          modifier = 1,
        }
        if isEnemy then
          entry.isVulnerability = type(unit.VulnerabilityEffects) == "table" and unit.VulnerabilityEffects[effName] == true or false
          entry.wasBlockedAtApply = false
        end
        out[effName] = entry
      end
    end
  end
  return out
end

-- D137 E-02 / E-03 / E-05 observable DOF reader for EVERY enemy (not only bosses!).
function WorldView.readEnemyDofs(s, g, unit, actor, time)
  local id = (type(actor) == "table" and actor.id) or (type(unit) == "table" and unit.ObjectId) or nil
  local x = (type(actor) == "table" and actor.x) or (id and select(1, location(g, id))) or 0
  local y = (type(actor) == "table" and actor.y) or (id and select(2, location(g, id))) or 0
  local z = id and zLocation(g, id) or 0
  local angle = (type(actor) == "table" and actor.facing) or (id and call(g, "GetAngle", { Id = id })) or 0
  local vx, vy, vz = engineVelocity(g, id)
  if vx == nil and type(unit) == "table" then
    vx = finite(unit.Vx) and unit.Vx or 0
    vy = finite(unit.Vy) and unit.Vy or 0
    vz = finite(unit.Vz) and unit.Vz or 0
  end
  if (vx == 0 and vy == 0) and s and id and s.last and s.last[id] and finite(time) and time > s.last[id].time then
    local dt = time - s.last[id].time
    vx = (x - s.last[id].x) / dt
    vy = (y - s.last[id].y) / dt
  end
  local hp = (type(unit) == "table" and finite(unit.Health)) and math.max(0, unit.Health)
    or (type(actor) == "table" and finite(actor.hp) and actor.hp or 0)
  local maxHp = (type(unit) == "table" and finite(unit.MaxHealth)) and unit.MaxHealth
    or (type(actor) == "table" and finite(actor.maxHp) and actor.maxHp or 1)
  local armor = (type(unit) == "table" and finite(unit.HealthBuffer)) and math.max(0, unit.HealthBuffer) or 0
  local maxArmor = (type(unit) == "table" and finite(unit.MaxHealthBuffer)) and math.max(0, unit.MaxHealthBuffer) or armor
  local hitShields = (type(unit) == "table" and finite(unit.HitShields)) and math.max(0, math.floor(unit.HitShields)) or 0
  local alive = (type(unit) == "table" and unit.IsDead == true) and false or (type(actor) == "table" and actor.alive ~= false or hp > 0)
  local grip = (type(unit) == "table" and finite(unit.GripRemainingSec)) and math.max(0, unit.GripRemainingSec) or 0

  return {
    id = id,
    name = (type(unit) == "table" and resourceName(unit.Name)) or (type(actor) == "table" and resourceName(actor.kind)) or nil,
    -- E-02 kinematics
    kinematics = {
      x = qHalf(x) or 0,
      y = qHalf(y) or 0,
      z = qHalf(z) or 0,
      angle = qHalf(angle) or 0,
      vx = qInt(vx or 0) or 0,
      vy = qInt(vy or 0) or 0,
      vz = qInt(vz or 0) or 0,
      gripRemainingSec = grip,
      tpEpoch = (s and s.teleports and id and s.teleports[id]) or 0,
    },
    -- E-03 vitals (all enemies & elites: yellow armor + blue hit shields)
    vitals = {
      health = hp,
      maxHealth = maxHp,
      healthBuffer = armor,
      maxHealthBuffer = maxArmor,
      hitShields = hitShields,
      alive = alive,
    },
    -- E-05 activeEffects
    activeEffects = readActiveEffects(g, unit, id, true),
  }
end

-- D137 H-06 (armor & shields), H-07 (full LastStands stack, Icon stripped),
-- H-08 (3-state lifeState: alive | downed | hub_dead), H-11 (hero activeEffects).
function WorldView.readHeroDofs(game, g, unit, actor, seat)
  local id = (type(actor) == "table" and actor.id) or (type(unit) == "table" and unit.ObjectId) or nil
  local map = type(g) == "table" and type(g.MapState) == "table" and g.MapState or {}

  -- H-06 armorAndShields
  local currentArmor = (type(unit) == "table" and finite(unit.HealthBuffer)) and math.max(0, unit.HealthBuffer) or 0
  local hitShields = (type(unit) == "table" and finite(unit.HitShields)) and math.max(0, math.floor(unit.HitShields)) or 0
  local sourcesByKey, tempSourceFlags = {}, {}
  local rawSources = (type(unit) == "table" and type(unit.HealthBufferSources) == "table" and unit.HealthBufferSources)
    or (type(map.HealthBufferSources) == "table" and map.HealthBufferSources) or nil
  if rawSources then
    for srcKey, amt in pairs(rawSources) do
      if finite(amt) and amt >= 0 then sourcesByKey[tostring(srcKey)] = amt end
    end
  end
  local rawTemp = (type(unit) == "table" and type(unit.TemporaryHealthBufferSources) == "table" and unit.TemporaryHealthBufferSources)
    or (type(map.TemporaryHealthBufferSources) == "table" and map.TemporaryHealthBufferSources) or nil
  if rawTemp then
    for srcKey, active in pairs(rawTemp) do
      if active then
        tempSourceFlags[tostring(srcKey)] = true
        if finite(active) and sourcesByKey[tostring(srcKey)] == nil then
          sourcesByKey[tostring(srcKey)] = active
        end
      end
    end
  end

  -- H-07 lastStands (ordered stack preserving rule fields; pure visual Icon stripped!)
  local stack = {}
  local rawStack = type(unit) == "table" and type(unit.LastStands) == "table" and unit.LastStands or nil
  if rawStack then
    for i = 1, #rawStack do
      local ls = rawStack[i]
      if type(ls) == "table" then
        stack[#stack + 1] = {
          name = tostring(ls.Name or ls.name or "ExtraChance"),
          healFraction = finite(ls.HealFraction or ls.healFraction) and (ls.HealFraction or ls.healFraction) or 0,
          healAmount = finite(ls.HealAmount or ls.healAmount) and (ls.HealAmount or ls.healAmount) or 0,
          manaFraction = finite(ls.ManaFraction or ls.manaFraction) and (ls.ManaFraction or ls.manaFraction) or 0,
          weaponName = resourceName(ls.WeaponName or ls.weaponName),
          expiresKeepsake = resourceName(ls.ExpiresKeepsake or ls.expiresKeepsake),
        }
      end
    end
  end
  local maxLastStands = (type(unit) == "table" and finite(unit.MaxLastStands)) and math.max(0, math.floor(unit.MaxLastStands)) or #stack
  local lastStandsUsed = (type(unit) == "table" and finite(unit.LastStandsUsed)) and math.max(0, math.floor(unit.LastStandsUsed)) or 0

  -- H-08 3-state lifeState: "alive" | "downed" | "hub_dead"
  local downRec = (type(game) == "table" and type(unit) == "table" and Down.active(game, g, unit)) or nil
  local lifeStatus, downMeta
  if downRec then
    lifeStatus = "downed"
    if type(downRec) == "table" then
      local lethal = type(downRec.lethalArgs) == "table" and downRec.lethalArgs or {}
      downMeta = {
        runId = finite(downRec.runId) and downRec.runId or 0,
        roomName = type(downRec.room) == "table" and resourceName(downRec.room.Name) or resourceName(downRec.roomName),
        generation = finite(downRec.generation) and downRec.generation or 0,
        lethalSourceName = resourceName(lethal.AttackerName or downRec.lethalSourceName),
        lethalEffectName = resourceName(lethal.EffectName or downRec.lethalEffectName),
        order = finite(downRec.order) and downRec.order or 0,
      }
    end
  elseif type(unit) == "table" and unit.IsDead == true then
    lifeStatus = "hub_dead"
  else
    lifeStatus = "alive"
  end

  return {
    seat = seat,
    id = id,
    armorAndShields = {
      currentArmor = currentArmor,
      sourcesByKey = sourcesByKey,
      tempSourceFlags = tempSourceFlags,
      hitShields = hitShields,
    },
    lastStands = {
      stack = stack,
      maxLastStands = maxLastStands,
      lastStandsUsed = lastStandsUsed,
    },
    lifeState = {
      status = lifeStatus,
      downMeta = downMeta,
    },
    activeEffects = readActiveEffects(g, unit, id, false),
  }
end

-- D137 O-01..04 unified object enumeration & O-02 3D momentum reader.
function WorldView.readObjectsDofs(s, g, time)
  local map = type(g) == "table" and type(g.MapState) == "table" and g.MapState or {}
  local exists = function(id) return type(g.IdExists) ~= "function" or call(g, "IdExists", { Id = id }) == true end
  local out, seen = {}, {}
  local function emit(id, value, kind, wireKind, st)
    if seen[id] or not exists(id) then return end
    seen[id] = true
    local name = resourceName(value.Name) or resourceName(call(g, "GetName", { Id = id }))
    local x, y = location(g, id)
    local z = zLocation(g, id)
    local vx, vy, vz = engineVelocity(g, id)
    if vx == nil then
      vx = finite(value.Vx) and value.Vx or 0
      vy = finite(value.Vy) and value.Vy or 0
      vz = finite(value.Vz) and value.Vz or 0
    end
    local phase = value.PhysicsPhase
      or ((value.MagnetTargetSeat ~= nil or value.Magnetizing == true) and "magnetizing")
      or ((vz ~= 0 or z > 0) and "ballistic")
      or "static"
    local meta
    if kind == "door" then
      local roomObj = type(value.Room) == "table" and value.Room or {}
      meta = {
        nextRoomName = resourceName(roomObj.Name or value.NextRoomName),
        rewardType = resourceName(roomObj.ChosenRewardType or value.RewardType),
        lootName = resourceName(roomObj.ForceLootName or value.LootName),
        isSecret = value.IsSecret == true or nil,
        cost = finite(value.Cost) and value.Cost or nil,
      }
    elseif kind == "loot" or kind == "pickup" or kind == "shopItem" then
      meta = {
        godName = resourceName(value.GodName or value.LootName),
        lootType = resourceName(value.LootType or value.Name),
        costRes = resourceName(value.CostResource),
        costAmt = finite(value.Cost) and value.Cost or nil,
        shareBySeat = type(value.ShareBySeat) == "table" and value.ShareBySeat or nil,
      }
    elseif kind == "ammoPack" then
      meta = { ownerSeat = value.OwnerSeat }
    end
    out[#out + 1] = {
      identity = {
        entityKey = s and s.keys and s.keys.inst and WorldView.key(s, id, name) or tostring(id),
        isStaticMapObj = id < 1000000,
        mapObjectId = id,
        templateName = name or "UnknownObject",
        kind = kind,
        wireKind = wireKind,
      },
      kinematics = {
        x = qHalf(x or 0) or 0,
        y = qHalf(y or 0) or 0,
        z = qHalf(z or 0) or 0,
        vx = qInt(vx or 0) or 0,
        vy = qInt(vy or 0) or 0,
        vz = qInt(vz or 0) or 0,
        physicsPhase = phase,
        magnetTargetSeat = value.MagnetTargetSeat,
        tpEpoch = (s and s.teleports and s.teleports[id]) or 0,
      },
      lifecycleState = st,
      metadata = meta,
    }
  end

  for _, id in ipairs(sortedIds(map.OfferedExitDoors)) do
    local door = map.OfferedExitDoors[id]
    emit(id, door, "door", "door", objectStateOf(door, "door"))
  end
  for _, id in ipairs(sortedIds(g.LootObjects)) do
    local loot = g.LootObjects[id]
    emit(id, loot, "loot", "loot", objectStateOf(loot, "loot"))
  end
  local function scan(list)
    for _, id in ipairs(sortedIds(list)) do
      local value = list[id]
      local kind, wireKind = classifyObjectKind(value)
      if kind then
        emit(id, value, kind, wireKind, objectStateOf(value, kind))
      end
    end
  end
  scan(map.ActiveObstacles)
  scan(g.ActiveEnemies)
  return out
end

-- Complete D137 observable DOF snapshot S_obs (pure read-only projection).
function WorldView.readObservableDofs(game, g, actors, tick, maxPlayers)
  local s = WorldView.state(game)
  local time = finite(g and g._worldTime) and g._worldTime or s.time or 0
  local meta = WorldView.readRoomMeta(g)
  local room = actors and actors.room or {}
  local enemies = {}
  for _, actor in ipairs(actors and actors.enemies or {}) do
    local unit = type(g) == "table" and type(g.ActiveEnemies) == "table" and g.ActiveEnemies[actor.id] or nil
    enemies[#enemies + 1] = WorldView.readEnemyDofs(s, g, unit, actor, time)
  end
  local heroesBySeat = {}
  for _, actor in ipairs(actors and actors.heroes or {}) do
    if Messages.validTick(actor.playerId) then
      heroesBySeat[actor.playerId] = actor
    end
  end
  local heroes = {}
  local cap = tonumber(maxPlayers) or 4
  for seat = 1, cap do
    local actor = heroesBySeat[seat]
    local unit = type(game.SeatHero) == "function" and select(2, pcall(game.SeatHero, game, seat)) or nil
    if actor or unit then
      heroes[seat] = WorldView.readHeroDofs(game, g, unit, actor, seat)
    end
  end
  return {
    tick = tick or s.tick or 0,
    time = time,
    room = {
      name = room.name,
      inst = room.id,
      flipped = meta.flipped,
      encounterName = meta.encounterName,
      encounterSpawns = meta.encounterSpawns,
      challengeEncounterName = meta.challengeEncounterName,
      exitsUnlocked = room.exitsUnlocked == true,
    },
    heroes = heroes,
    enemies = enemies,
    objects = WorldView.readObjectsDofs(s, g, time),
  }
end

-- Doors, room rewards, pickups, breakables, fountains and other unified objects.
-- Map-placed objects keep their native id; emits canonical Messages.OBJECT_KIND_LIST
-- and Messages.OBJECT_STATE_LIST values plus O-02 horizontal momentum when moving.
local function readObjects(s, g, add)
  local map = type(g.MapState) == "table" and g.MapState or {}
  local exists = function(id) return call(g, "IdExists", { Id = id }) == true end
  local function object(id, value, sub, st)
    if not exists(id) then return end
    local name = resourceName(value.Name) or resourceName(call(g, "GetName", { Id = id }))
    local x, y = location(g, id)
    local vx, vy = engineVelocity(g, id)
    if vx == nil and type(value) == "table" and (finite(value.Vx) or finite(value.Vy)) then
      vx, vy = value.Vx or 0, value.Vy or 0
    end
    local ent = {
      k = WorldView.key(s, id, name),
      id = id,
      c = "obj",
      n = name,
      sub = sub,
      st = st,
      x = qInt(x),
      y = qInt(y),
      tp = s.teleports and s.teleports[id] or nil,
    }
    if finite(vx) and vx ~= 0 then ent.vx = qInt(vx) end
    if finite(vy) and vy ~= 0 then ent.vy = qInt(vy) end
    add(ent, id)
    return true
  end
  for _, id in ipairs(sortedIds(map.OfferedExitDoors)) do
    local door = map.OfferedExitDoors[id]
    object(id, door, "door", objectStateOf(door, "door"))
  end
  for _, id in ipairs(sortedIds(g.LootObjects)) do
    local loot = g.LootObjects[id]
    object(id, loot, "loot", objectStateOf(loot, "loot"))
  end
  local function scan(list)
    for _, id in ipairs(sortedIds(list)) do
      local value = list[id]
      local kind, wireKind = classifyObjectKind(value)
      if kind == "breakable" then
        if object(id, value, "breakable", objectStateOf(value, "breakable")) then s.intact[id] = true end
      elseif kind ~= nil and wireKind ~= nil then
        object(id, value, wireKind, objectStateOf(value, kind))
      end
    end
  end
  scan(map.ActiveObstacles)
  scan(g.ActiveEnemies)
end

local function resolveMaxAllyTraits()
  local cfgTable = type(config) == "table" and config or Config
  local val = Config and type(Config.resolve) == "function" and Config.resolve(cfgTable, "agentMaxAllyTraits")
  if not finite(val) then val = 12 end
  return math.max(1, math.min(16, math.floor(val + 0.5)))
end

local function primaryWeaponOf(g, unit)
  if type(unit) ~= "table" then return nil end
  local primary = type(g) == "table" and type(g.WeaponSets) == "table" and g.WeaponSets.HeroPrimaryWeapons
  local wpn = primary and SeatConfig.primaryWeapon(unit, primary) or nil
  if not wpn and type(unit.Weapons) == "table" then
    local candidates = {}
    for name, equipped in pairs(unit.Weapons) do
      if equipped and Messages.validResourceName(name) and name:match("^Weapon") and name ~= "WeaponBlink" and name ~= "WeaponCast" then
        candidates[#candidates + 1] = name
      end
    end
    table.sort(candidates)
    wpn = candidates[1]
  end
  if not wpn and Messages.validResourceName(unit.WeaponName) then
    wpn = unit.WeaponName
  end
  return resourceName(wpn)
end

local function hudTraits(unit, maxTraits)
  if type(unit) ~= "table" or type(unit.Traits) ~= "table" then return nil end
  local seen, out = {}, {}
  for _, trait in ipairs(unit.Traits) do
    if type(trait) == "table" and trait.Hidden ~= true then
      local name = resourceName(trait.Name)
      if name and not name:match("^DummyWeapon") and not seen[name] then
        seen[name] = true
        out[#out + 1] = name
      end
    end
  end
  if #out == 0 then return nil end
  table.sort(out)
  while #out > maxTraits do out[#out] = nil end
  return out
end

local function hudFor(unit, actor, g, maxTraits)
  if not actor then return false end
  local out = { hp = actor.hp, mhp = actor.maxHp, mp = 0, mmp = 0 }
  if type(unit) == "table" then
    out.mp = finite(unit.Mana) and unit.Mana or 0
    out.mmp = finite(unit.MaxMana) and unit.MaxMana or 0
    local wpn = primaryWeaponOf(g, unit)
    if wpn then out.wpn = wpn end
    if type(unit.LastStands) == "table" then
      out.ls = math.min(20, math.max(0, #unit.LastStands))
    elseif finite(unit.LastStands) then
      out.ls = math.min(20, math.max(0, math.floor(unit.LastStands)))
    end
    local tr = hudTraits(unit, maxTraits)
    if tr then out.tr = tr end
  end
  return out
end

-- Active guardian/boss health bars in the current room (D041, guestui).
-- Reads live stock boss/group health bar fields; returns nil when none active.
function WorldView.readBossBars(g)
  if type(g) ~= "table" then return nil end
  local run = type(g.CurrentRun) == "table" and g.CurrentRun or nil
  local room = type(run) == "table" and type(run.CurrentRoom) == "table" and run.CurrentRoom or nil
  local enc = type(room) == "table" and type(room.Encounter) == "table" and room.Encounter or nil
  local out = {}
  -- Group boss health bar (e.g. Scylla & the Sirens).
  if enc and enc.UseGroupHealthBar and finite(enc.GroupMaxHealth) and enc.GroupMaxHealth > 0 then
    local anyAlive = false
    local owner
    for _, uid in pairs(type(enc.HealthBarUnitIds) == "table" and enc.HealthBarUnitIds or {}) do
      local u = type(g.ActiveEnemies) == "table" and g.ActiveEnemies[uid] or nil
      if type(u) == "table" and not u.IsDead then
        anyAlive = true
        if u.GroupHealthBarOwner or not owner then owner = u end
      end
    end
    if anyAlive then
      local encData = type(g.EncounterData) == "table" and g.EncounterData[enc.Name] or enc
      local name = resourceName(encData and encData.HealthBarTextId) or resourceName(enc.Name)
      if name then
        local hp = finite(enc.GroupHealth) and math.max(0, enc.GroupHealth) or enc.GroupMaxHealth
        local bar = { id = owner and stockId(owner.ObjectId) and owner.ObjectId or 1, name = name,
          hp = hp, mhp = enc.GroupMaxHealth, grp = true }
        if owner and type(owner.AIStageActive) == "number" and owner.AIStageActive >= 1 then
          bar.st = math.floor(owner.AIStageActive)
        end
        if owner and type(owner.AIStages) == "table" and #owner.AIStages >= 1 then bar.sts = #owner.AIStages end
        out[#out + 1] = bar
      end
    end
  end
  if #out == 0 then
    local seen, units = {}, {}
    for _, listName in ipairs({ "ActiveEnemies", "RequiredKillEnemies" }) do
      for id, u in pairs(type(g[listName]) == "table" and g[listName] or {}) do
        if stockId(id) and type(u) == "table" and not u.IsDead and not seen[id]
          and u.UseBossHealthBar == true and u.HideHealthBar ~= true
          and not ((u.EarlyExit == true or u.OnUsedFunctionName == "UseNPC") and u.HasHealthBar ~= true)
          and (type(g.IdExists) ~= "function" or g.IdExists({ Id = id }) == true)
          and finite(u.MaxHealth) and u.MaxHealth > 0 then
          seen[id] = true
          units[#units + 1] = u
        end
      end
    end
    table.sort(units, function(a, b) return (a.ObjectId or 0) < (b.ObjectId or 0) end)
    for _, u in ipairs(units) do
      if #out >= Messages.MAX_BOSS_BARS then break end
      local name = resourceName(u.HealthBarTextId) or resourceName(u.Name)
      if name then
        local hp = finite(u.Health) and math.max(0, u.Health) or u.MaxHealth
        local bar = { id = u.ObjectId, name = name, hp = hp, mhp = u.MaxHealth }
        if finite(u.HealthBuffer) and u.HealthBuffer > 0 then
          bar.arm = u.HealthBuffer
          bar.marm = finite(u.MaxHealthBuffer) and u.MaxHealthBuffer > 0 and u.MaxHealthBuffer or u.HealthBuffer
        end
        if finite(u.HitShields) and u.HitShields > 0 then bar.sh = math.min(99, math.floor(u.HitShields)) end
        if finite(u.AIStageActive) and u.AIStageActive >= 1 then bar.st = math.min(99, math.floor(u.AIStageActive)) end
        if type(u.AIStages) == "table" and #u.AIStages >= 1 then bar.sts = math.min(99, #u.AIStages) end
        if finite(u.CurrentPhase) and u.CurrentPhase >= 1 then bar.ph = math.min(99, math.floor(u.CurrentPhase)) end
        if finite(u.Phases) and u.Phases >= 1 then bar.phs = math.min(99, math.floor(u.Phases)) end
        if type(u.InvulnerableFlags) == "table" and next(u.InvulnerableFlags) ~= nil then bar.inv = true end
        out[#out + 1] = bar
      end
    end
  end
  return #out > 0 and out or nil
end

local function seatUnit(game, g, seat)
  if type(game.SeatHero) == "function" then
    local ok, unit = pcall(game.SeatHero, game, seat)
    if ok then return unit end
  end
end

-- actors is this step's Game:ReadActors() projection.
-- ack is an array indexed by seat. Returns one snap2 message (not yet split).
function WorldView.snapshot(game, g, actors, tick, maxPlayers, ack)
  local s = WorldView.install(game, g)
  s.tick = tick
  local time = finite(g._worldTime) and g._worldTime or os.clock()
  s.time = time
  local room = actors and actors.room
  local view, ents = nil, {}
  if room and stockId(room.id) and resourceName(room.name) then
    if s.keys.inst ~= room.id then resetRoom(s, room.id) end
    local encounter = room.encounter
    local sync, wait = RoomSync.view(game.roomSync, room.id)
    view = { name = room.name, inst = room.id, exits = room.exitsUnlocked == true,
      combat = type(encounter) == "table" and encounter.completed == false, sync = sync, wait = wait }
    -- Cross-room exit vote (D039): the prompt is state (D041).
    if type(game.ExitVoteView) == "function" then view.exit = game:ExitVoteView(room.id, maxPlayers) end
    -- The Crossroads local mode (D068): each seat runs its own Crossroads.
    if type(game.HubMode) == "function" and game:HubMode() == "local" then
      view.mode = "local"
      local ss = rom.game and rom.game.SessionState
      view.ld = type(ss) == "table" and type(ss.MapLoads) == "number" and ss.MapLoads or nil
    end
    -- Dialogue (D056) and its choice vote (D057): state as well.
    if type(game.TalkView) == "function" then view.dlg = game:TalkView(maxPlayers) end
    -- D066: a main story dialogue waiting for the team to gather.
    if type(game.TalkGatherView) == "function" then view.gat = game:TalkGatherView(maxPlayers) end
    -- The story scenes as state (M0 G12/G13): the remembrance and the end credits.
    if type(game.FlashbackView) == "function" then view.fb = game:FlashbackView() end
    if type(game.CreditsView) == "function" then view.cr = game:CreditsView() end
    -- Active guardian/boss health bars and per-seat run-clear screen (D041, D061-2).
    view.boss = WorldView.readBossBars(g)
    if type(game.RunClearView) == "function" then view.clear = game:RunClearView(room.id, maxPlayers) end
    -- bossmp M4: the world time scale the seats' units run at (Chronos' time slow, sim speed).
    if type(game.SeatTimeScaleView) == "function" then view.tm = game:SeatTimeScaleView() end
    -- D137 M-02 (flipped) & M-03 (encounterName, encounterSpawns) — Bug 2 root-cause fix.
    -- D137 V-06: purged pure visual room.intro / room.bnr / room.bgm fields.
    local roomMeta = WorldView.readRoomMeta(g)
    view.flipped = roomMeta.flipped
    if roomMeta.encounterName then view.encounterName = roomMeta.encounterName end
    if #roomMeta.encounterSpawns > 0 then view.encounterSpawns = roomMeta.encounterSpawns end
    if roomMeta.challengeEncounterName then view.challengeEncounterName = roomMeta.challengeEncounterName end
    if type(game.WorldBuyView) == "function" then view.buy = game:WorldBuyView(room.id) end
    local seen = {}
    local function add(e, id)
      ents[#ents + 1] = e
      seen[id] = true
    end
    s.next = {}
    for _, hero in ipairs(actors.heroes or {}) do add(actorEntity(s, hero, "hero", time), hero.id) end
    local units = {}
    for _, enemy in ipairs(actors.enemies or {}) do
      local e = actorEntity(s, enemy, "unit", time)
      add(e, enemy.id)
      units[enemy.id] = e
    end
    -- The room's NPCs (D075): units without health; a guest's private dialogue speaks through the puppet.
    for _, npc in ipairs(actors.npcs or {}) do add(actorEntity(s, npc, "unit", time), npc.id) end
    -- D041 death as state: a unit that died (Damage to 0 hp or its stock
    -- DeathAnimation) and left ReadActors stays with al = false.
    s.dead, s.dying, s.lastUnits = s.dead or {}, s.dying or {}, s.lastUnits or {}
    for id, last in pairs(s.lastUnits) do
      if not units[id] and not s.dead[id] and s.dying[id] then
        s.dead[id] = { e = { k = last.k, id = id, c = "unit", n = last.n, x = last.x, y = last.y, a = last.a, hp = 0,
          mhp = last.mhp, al = false, hitT = last.hitT, vis = last.vis, sc = last.sc }, time = time }
      end
    end
    for _, id in ipairs(sortedIds(s.dead)) do
      local dead = s.dead[id]
      if units[id] or time - dead.time > WorldView.DEATH_HOLD or call(g, "IdExists", { Id = id }) == false then
        s.dead[id] = nil
      else
        add(dead.e, id)
      end
    end
    for id in pairs(s.dying) do if not units[id] and not s.lastUnits[id] then s.dying[id] = nil end end
    s.lastUnits = units
    readObjects(s, g, add)
    for id in pairs(s.intact) do
      if not seen[id] and not s.broken[id] then
        local entry = s.keys.ids[id]
        local last = s.lastObjects and s.lastObjects[id]
        if entry then
          s.broken[id] = { k = entry.k, id = id, c = "obj", n = entry.n, sub = "breakable", st = "broken",
            x = last and last.x, y = last and last.y }
        end
        s.intact[id] = nil
      end
    end
    local brokenIds = sortedIds(s.broken)
    for _, id in ipairs(brokenIds) do ents[#ents + 1] = s.broken[id] end
    readFxAnchors(s, g, time, seen, add)
    projectileEntities(s, g, time, function(e) ents[#ents + 1] = e end)
    s.lastObjects = {}
    for _, e in ipairs(ents) do
      if e.c == "obj" and e.id then s.lastObjects[e.id] = { x = e.x, y = e.y } end
    end
    -- An id that left the snapshot gets a fresh key if it returns.
    for id in pairs(s.present) do
      if not seen[id] and not s.broken[id] then
        s.keys.ids[id] = nil; s.acts[id] = nil; s.hits[id] = nil
        if s.teleports then s.teleports[id] = nil end
      end
    end
    s.present, s.last, s.teleported = seen, s.next, {}
  elseif s.keys.inst then
    resetRoom(s, nil)
  end
  local heroes = {}
  for _, hero in ipairs(actors and actors.heroes or {}) do
    if Messages.validTick(hero.playerId) then heroes[hero.playerId] = hero end
  end
  local hud, acks, names = {}, {}, {}
  -- A seat's name is a roster fact (the player who holds the seat), not a fact of
  -- its hero: it stays while the hero cannot be read (a door transition) or the
  -- seat is offline. Without a session (tests), the hero's display name.
  local slots = type(game.session) == "table" and game.session.slots or {}
  local maxAllyTraits = resolveMaxAllyTraits()
  for seat = 1, maxPlayers do
    hud[seat] = heroes[seat] and hudFor(seatUnit(game, g, seat), heroes[seat], g, maxAllyTraits) or false
    -- Audit B #5: the authority blocks this seat's input (Game:SeatInputBlock): state, so
    -- the guest's local hero stands still instead of being pulled back. blk: every
    -- reason (sorted); bmv: the seat may still move (only its attack controls are blocked).
    local block = hud[seat] and type(game.SeatInputBlock) == "function" and game:SeatInputBlock(seat)
    if block then
      local reasons = {}
      for name in pairs(block.reasons) do reasons[#reasons + 1] = name end
      table.sort(reasons)
      while #reasons > Messages.MAX_BLOCK_REASONS do reasons[#reasons] = nil end
      hud[seat].blk = reasons
      if not block.move then hud[seat].bmv = true end
    end
    acks[seat] = ack and Messages.validTick(ack[seat]) and ack[seat] or 0
    local slot = slots[seat]
    local name = slot and slot.name or (heroes[seat] and heroes[seat].displayName)
    names[seat] = Messages.validPlayerName(name) and name or false
  end
  return Messages.snap2(tick, time, view, acks, ents, hud, names)
end

-- Last input sequence (the authority's SubmitInput numbering) that the stock
-- sampler reported as consumed for a seat, or nil when no receipt exists.
function WorldView.applied(game, seat)
  if type(game.InputApplied) == "function" then return game:InputApplied(seat) end
end

-- Take every event recorded since the last call, one ev2 per tick.
function WorldView.drain(game)
  local s = game.worldView
  if not s or #s.events == 0 then return {} end
  local messages, current = {}, nil
  for _, item in ipairs(s.events) do
    if not current or current.tick ~= item.tick then
      current = Messages.ev2(item.tick, {})
      messages[#messages + 1] = current
    end
    current.list[#current.list + 1] = item.ev
  end
  s.events = {}
  return messages
end

local function fits(msg, limit)
  local items = msg.t == "snap2" and msg.ents or msg.list
  local most = msg.t == "snap2" and Messages.VIEW_LIMITS.ents or Messages.VIEW_LIMITS.events
  if #items > most then return false end
  local encoded = Codec.encode(msg)
  if #encoded <= limit then return true, encoded end
  return false
end

-- Split a message by its array field until each part encodes within limit
-- and holds at most Messages.VIEW_LIMITS items.
-- A snap2 part carries part/parts; every part repeats tick, time, room, ack and hud.
-- Returns (parts, encodedParts) so callers can send pre-encoded bytes without
-- re-running Codec.encode on the same payload.
function WorldView.split(msg, limit)
  limit = limit or (msg.t == "ev2" and WorldView.EVENT_LIMIT or WorldView.FRAME_LIMIT)
  local ok, encoded = fits(msg, limit)
  if ok then return { msg }, { encoded } end
  local field = msg.t == "snap2" and "ents" or "list"
  local items = msg[field]
  local chunks, encodedChunks, pending = {}, {}, { { first = 1, last = #items } }
  while #pending > 0 do
    local span = table.remove(pending, 1)
    local part = {}
    for key, value in pairs(msg) do part[key] = value end
    part[field] = { table.unpack(items, span.first, span.last) }
    local partOk, partEnc = fits(part, limit)
    if partOk then
      chunks[#chunks + 1] = part
      encodedChunks[#encodedChunks + 1] = partEnc
    elseif span.last > span.first then
      local middle = math.floor((span.first + span.last) / 2)
      table.insert(pending, 1, { first = middle + 1, last = span.last })
      table.insert(pending, 1, { first = span.first, last = middle })
    end -- A single item over the limit is dropped.
  end
  if msg.t == "snap2" then
    for index, part in ipairs(chunks) do
      part.part, part.parts = index, #chunks
      encodedChunks[index] = Codec.encode(part)
    end
  end
  return chunks, encodedChunks
end

function WorldView.speechLine(s)
  return ("speechSync events=%d suppressed=%d lastCue=%s"):format(
    s and s.speechEvents or 0,
    s and s.speechSuppressed or 0,
    tostring(s and s.speechLastCue or "none"))
end

function WorldView.teleportLine(s)
  return ("teleportSync count=%d lastId=%s lastTp=%s"):format(
    s and s.teleportCount or 0,
    tostring(s and s.lastTeleportId or "none"),
    tostring(s and s.lastTeleportTp or "none"))
end

return WorldView
