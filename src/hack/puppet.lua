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
--   proj  a BlankObstacle playing the projectile graphic. Display only: no
--         projectile is ever fired. A snap2 projectile entity (D041) is placed
--         like any entity and swept when it leaves the snapshot; an ev2 proj
--         the snapshots never held (fallback) moves along its angle and speed
--         until its pend.
-- Every spawned puppet is isolated: no unit collision, StopsProjectiles off,
-- out of the gameplay teams, not useable, invulnerable.
-- Puppets are keyed by the authority entity key k. A new room instance
-- destroys them all; a new local map load forgets them (the scene unload
-- already destroyed the Things and their ids may be reused).

local SeatContext = import("hack/seat_context.lua")
local Nameplates = import("hack/nameplates.lua")

local Puppet = {}

Puppet.HERO_SCALE = 0.7 -- same as the nameplate replica of Melinoe_Mesh
Puppet.TEAMS = { "EnemyTeam", "HeroTeam" }

function Puppet.new()
  return { byKey = {}, byId = {}, loaded = {}, inst = nil, mapLoad = nil, mapState = nil,
    spawned = 0, destroyed = 0, rebuilds = 0, failures = {}, refused = {} }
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
  if state.report then state.report(label) end
  if type(fn) ~= "function" then
    state.failures[label] = "missing"
    return false
  end
  local ok, reason = pcall(fn, args)
  if not ok then
    state.failures[label] = tostring(reason):gsub("%c", " "):sub(1, 160)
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
local function spawnObstacle(g, name, x, y)
  return g.SpawnObstacle({ Name = name, Group = "Standing", LocationX = x, LocationY = y, H2TView = true })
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
  if ent.c == "hero" then return placed end
  return placed and type(ent.n) == "string"
end

local function create(state, g, ent, anchor)
  local p = { k = ent.k, c = ent.c, n = ent.n, sub = ent.sub, authorityId = ent.id, animCalls = 0, clips = {} }
  if ent.c == "obj" and nativeObject(state, g, ent) then
    -- A map object: never created or destroyed by the view.
    p.id, p.native = ent.id, true
    try(state, "Activate", g.Activate, { Id = ent.id })
    p.isolation = Puppet.disarm(state, g, ent.id)
    Puppet.nativeBody(state, g, p, ent.st)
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
    local id = spawnObstacle(g, "BlankObstacle", ent.x, ent.y)
    if not present(g, id) then return nil end
    p.id, p.fromSnap, p.o, p.t0 = id, true, ent.o, ent.t0
    state.byId[id] = p
    state.spawned = state.spawned + 1
    p.isolation = Puppet.isolate(state, g, id, false)
    p.graphic = Puppet.projectileGraphic(state, g, ent.n)
    Puppet.anim(state, g, p, p.graphic)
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
    id = spawnObstacle(g, "BlankObstacle", x, y)
    if present(g, id) then
      g.SetThingProperty({ DestinationId = id, Property = "GrannyModel", Value = "Melinoe_Mesh" })
      g.SetScale({ Id = id, Fraction = Puppet.HERO_SCALE })
    end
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
    state.failures["label " .. kind] = tostring(id):gsub("%c", " "):sub(1, 160)
    return nil
  end
  state.labelsMade = (state.labelsMade or 0) + 1
  return { id = id, text = text, attachedTo = target, kind = kind }
end

-- The name label of a peer hero puppet; replaced when the name changes and
-- removed when the seat has no name any more.
function Puppet.label(state, g, p, text)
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

local function destroy(state, g, p)
  dropLabel(g, p.label)
  p.label = nil
  if not p.native and present(g, p.id) then
    g.Destroy({ Id = p.id })
    state.destroyed = state.destroyed + 1
  end
  if p.id then state.byId[p.id] = nil end
  state.byKey[p.k] = nil
end

function Puppet.clear(state, g)
  for _, p in pairs(state.byKey) do destroy(state, g, p) end
  state.byKey, state.byId = {}, {}
end

-- Starts a new generation when the authority room instance or the local map
-- load changes. Returns true when the old puppets were dropped.
function Puppet.room(state, g, inst)
  local load = g.SessionState and g.SessionState.MapLoads
  if state.mapLoad ~= load or state.mapState ~= g.SessionMapState then
    -- The scene unload destroyed the Things; their ids may belong to new ones.
    state.byKey, state.byId, state.loaded, state.own = {}, {}, {}, nil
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
function Puppet.ensure(state, g, ent, anchor)
  local p = state.byKey[ent.k]
  if p and (p.c ~= ent.c or p.n ~= ent.n or not present(g, p.id)) then
    destroy(state, g, p)
    p = nil
  end
  if not p then
    p = create(state, g, ent, anchor)
    if not p then return nil end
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
  local gx, gy = Puppet.location(g, p)
  local moved = gx ~= nil and x ~= nil and (math.abs(gx - x) > 0.5 or math.abs(gy - y) > 0.5)
  local turned = false
  if angle and type(g.GetAngle) == "function" then
    local ok, ga = pcall(g.GetAngle, { Id = p.id })
    turned = ok and type(ga) == "number" and math.abs((ga - angle + 180) % 360 - 180) > 0.5
  end
  return moved, turned
end

function Puppet.place(state, g, p, x, y, angle)
  if p.native then return end
  local moved, turned = drifted(g, p, x, y, angle)
  if moved then p.x = nil; state.corrections = (state.corrections or 0) + 1 end
  if turned then p.a = nil end
  if x and y and (not p.x or math.abs(p.x - x) > 0.01 or math.abs(p.y - y) > 0.01) then
    g.Teleport({ Id = p.id, OffsetX = x, OffsetY = y })
    p.x, p.y = x, y
  end
  if angle and (not p.a or angleDifference(p.a, angle) > 0.01) then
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
function Puppet.anim(state, g, p, clip, speed)
  if p.clip == clip or type(clip) ~= "string" then return false end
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
  g.SetAnimation(args)
  p.clip, p.animCalls = clip, p.animCalls + 1
  p.clips[#p.clips + 1] = clip
  if #p.clips > 8 then table.remove(p.clips, 1) end
  return true
end

-- fx events (docs/view-protocol.md): op create/stop/alpha/scale/color.
function Puppet.effect(state, g, p, ev)
  if p.native then refused(state, "nativeFx"); return end
  local op, fn, args = ev.op or "create", nil, nil
  if op == "create" or op == "stop" then
    -- Only on a view-spawned Thing; counted verified or not (Puppet.dataNames).
    local field = Puppet.verifiedClip(state, g, p, ev.name) and "fxVerified" or "fxUnverified"
    state[field] = (state[field] or 0) + 1
  end
  if op == "create" then fn, args = g.CreateAnimation, { Name = ev.name, DestinationId = p.id, Group = ev.g }
  elseif op == "stop" then fn, args = g.StopAnimation, { Name = ev.name, DestinationId = p.id }
  elseif op == "alpha" then fn, args = g.SetAlpha, { Id = p.id, Fraction = ev.val, Duration = ev.dur }
  elseif op == "scale" then
    -- The hero replica keeps its model scale factor.
    fn, args = g.SetScale, { Id = p.id, Fraction = ev.val * (p.c == "hero" and Puppet.HERO_SCALE or 1), Duration = ev.dur }
  elseif op == "color" then fn, args = g.SetColor, { Id = p.id, Color = ev.color, Duration = ev.dur }
  end
  if type(fn) == "function" then
    local ok = pcall(fn, args)
    state.effects = (state.effects or 0) + (ok and 1 or 0)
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

local function doorHandler(g)
  if g[Puppet.DOOR_HANDLER] then return end
  g[Puppet.DOOR_HANDLER] = function(usee)
    if type(usee) == "table" and type(usee.H2TExitDoor) == "function" then return usee.H2TExitDoor() end
  end
end

function Puppet.unbindDoor(state, g, p)
  if not p.doorTable then return end
  p.doorTable.H2TExitDoor = nil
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
  local tbl = { ObjectId = id, Name = p.n, ManualRecordUse = true, OnUsedFunctionName = Puppet.DOOR_HANDLER }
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
  if st ~= nil then Puppet.exitDoor(state, g, p, st) end
  if st == nil or st == p.st then return end
  local previous = p.st
  p.st = st
  p.stateChanges = (p.stateChanges or 0) + (previous ~= nil and 1 or 0)
  Puppet.nativeBody(state, g, p, st)
  local data = type(g.ObstacleData) == "table" and g.ObstacleData[p.n]
  if st == "unlocked" and type(data) == "table" and data.UnlockedAnimation then
    Puppet.anim(state, g, p, data.UnlockedAnimation)
  end
end

function Puppet.projectile(state, g, ev, time)
  local old = state.byKey[ev.p]
  if old then destroy(state, g, old) end
  local id = spawnObstacle(g, "BlankObstacle", ev.x, ev.y)
  if not present(g, id) then return nil end
  local p = { k = ev.p, c = "proj", n = ev.n, id = id, animCalls = 0, clips = {},
    x0 = ev.x, y0 = ev.y, a0 = ev.a or 0, spd = ev.spd or 0, rng = ev.rng, t0 = time }
  state.byKey[ev.p], state.byId[id] = p, p
  state.spawned = state.spawned + 1
  p.isolation = Puppet.isolate(state, g, id, false)
  p.graphic = Puppet.projectileGraphic(state, g, ev.n)
  Puppet.anim(state, g, p, p.graphic)
  Puppet.place(state, g, p, ev.x, ev.y, ev.a)
  return p
end

-- The projectile's own animation: its data names it (Graphic); without a
-- readable value the projectile name itself is tried as an animation.
function Puppet.projectileGraphic(state, g, name)
  state.graphics = state.graphics or {}
  local known = state.graphics[name]
  if known then return known end
  local graphic
  if type(g.GetProjectileDataValue) == "function" then
    local ok, value = pcall(g.GetProjectileDataValue, { Name = name, Property = "Graphic" })
    if ok and type(value) == "string" and value ~= "" and value ~= "null" then graphic = value end
  end
  state.graphics[name] = graphic or name
  state.graphicSource = state.graphicSource or {}
  state.graphicSource[name] = graphic and "data" or "name"
  -- The fallback (the projectile name as a clip) is unverified; it only plays
  -- on the view's own BlankObstacle.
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
  for _, p in pairs(state.byKey) do
    if p.c == "proj" and not p.fromSnap then
      local x, y = Puppet.projectilePosition(p, time)
      Puppet.place(state, g, p, x, y)
    end
  end
end

function Puppet.endProjectile(state, g, key)
  local p = state.byKey[key]
  if p then destroy(state, g, p) end
end

function Puppet.location(g, p)
  if type(g.GetLocation) ~= "function" then return end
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
      tostring(rec.field or "none"):gsub("[%s=]", "_"), p.c == "proj" and (p.fromSnap and "state" or "event-fallback") or "none")
      .. (p.c == "hero" and (" " .. Puppet.labelFields(g, p.label, p.id)) or "")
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
