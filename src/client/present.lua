-- State -> presentation (D041): which clip a guest puppet plays, derived from
-- the snap2 gameplay state and the stock data tables of the running game.
-- Pure logic: no engine call. Data comes from
--   Lua tables the game loaded (g.EnemyData, g.WeaponData, g.HeroData), and
--   SJSON files of the installed game (Lua cannot list them): Units/Enemies.sjson,
--   Units/PlayerUnits.sjson, Weapons/PlayerWeapons.sjson, read through a
--   reader(relativePath) -> text (default: rom.paths.Content(), read only).
--
-- Rules (docs/guest-view.md "动画推导"), newest cause wins:
--   al true -> false      death clip (DeathAnimation) + DeathFx once; a hero has
--                         none (retail heroes have no down clip): a down seat's
--                         puppet is hidden (rec.hidden, cause "down"; D026,
--                         lead A-Q7) until its state is alive again
--   act { w, ph, t0 }     the weapon's clip of that phase
--   hitT                  the hit clip (StunAnimations.Default / HeroData.DamagedAnimation)
--   velocity 0 <-> non-0  StartGraphic (chains to MoveGraphic) / StopGraphic, else Move/idle
-- The cause ticks are act.t0, hitT and the snapshot tick of the last velocity
-- change this view saw. A first snapshot (a join, a reconnect) has no change
-- seen: Move or idle by the velocity, unless an act or hit says otherwise.

local Present = { HERO_UNIT = "_PlayerUnit" }

Present.FILES = { units = "Game/Units/Enemies.sjson", players = "Game/Units/PlayerUnits.sjson",
  weapons = "Game/Weapons/PlayerWeapons.sjson" }

-- D097: SJSON projectile definitions (Thing.Graphic/Scale/GroupName, AttachToOwner,
-- Type, Fuse, DetonateFx/DissipateFx) across all stock projectile files.
Present.PROJECTILE_FILES = {
  "Game/Projectiles/Projectiles.sjson",
  "Game/Projectiles/Enemy_1Base_Projectiles.sjson",
  "Game/Projectiles/Enemy_General_Projectiles.sjson",
  "Game/Projectiles/Enemy_BiomeB_Projectiles.sjson",
  "Game/Projectiles/Enemy_BiomeF_Projectiles.sjson",
  "Game/Projectiles/Enemy_BiomeG_Projectiles.sjson",
  "Game/Projectiles/Enemy_BiomeH_Projectiles.sjson",
  "Game/Projectiles/Enemy_BiomeI_Projectiles.sjson",
  "Game/Projectiles/Enemy_BiomeN_Projectiles.sjson",
  "Game/Projectiles/Enemy_BiomeO_Projectiles.sjson",
  "Game/Projectiles/Enemy_BiomeP_Projectiles.sjson",
  "Game/Projectiles/Enemy_BiomeQ_Projectiles.sjson",
  "Game/Projectiles/Enemy_Traps_Projectiles.sjson",
  "Game/Projectiles/Familiar_Projectiles.sjson",
  "Game/Projectiles/NPC_Projectiles.sjson",
  "Game/Projectiles/PlayerProjectiles.sjson",
}

-- ------------------------------------------------------------------ SJSON ----

-- Parses the SJSON subset of the stock data: { Key = value }, [ values ],
-- "strings", numbers, bare words (true/false/null/identifiers), // and /* */
-- comments, optional commas. Returns the value or nil, error.
function Present.parseSjson(text)
  local i, n = 1, #text
  if text:sub(1, 3) == "\239\187\191" then i = 4 end
  local function skip()
    while i <= n do
      local s, e = text:find("^[%s,]+", i)
      if s then i = e + 1 end
      local two = text:sub(i, i + 1)
      if two == "//" then
        local nl = text:find("\n", i, true)
        i = nl and nl + 1 or n + 1
      elseif two == "/*" then
        local close = text:find("*/", i + 2, true)
        i = close and close + 2 or n + 1
      else
        return
      end
    end
  end
  local value
  local function str()
    local j = i + 1
    while true do
      local q = text:find('["\\]', j)
      if not q then error("unterminated string") end
      if text:sub(q, q) == "\\" then j = q + 2 else
        local out = text:sub(i + 1, q - 1)
        i = q + 1
        return out
      end
    end
  end
  local function word()
    local s, e = text:find("^[^%s=,{}%[%]\"]+", i)
    if not s then error("unexpected '" .. text:sub(i, i) .. "' at " .. i) end
    local w = text:sub(s, e)
    i = e + 1
    if w == "true" then return true elseif w == "false" then return false elseif w == "null" then return "null" end
    return tonumber(w) or w
  end
  function value()
    skip()
    local c = text:sub(i, i)
    if c == "{" then
      i = i + 1
      local out = {}
      while true do
        skip()
        local d = text:sub(i, i)
        if d == "}" then i = i + 1; return out end
        if d == "" then error("unterminated object") end
        local key = d == '"' and str() or word()
        skip()
        if text:sub(i, i) ~= "=" then error("expected = after " .. tostring(key)) end
        i = i + 1
        out[key] = value()
      end
    elseif c == "[" then
      i = i + 1
      local out = {}
      while true do
        skip()
        local d = text:sub(i, i)
        if d == "]" then i = i + 1; return out end
        if d == "" then error("unterminated array") end
        out[#out + 1] = value()
      end
    elseif c == '"' then
      return str()
    end
    return word()
  end
  local ok, result = pcall(value)
  if not ok then return nil, result end
  return result
end

-- Name -> record of a list file ({ Units = [...] } or { Weapons = [...] }).
local function index(parsed)
  local byName = {}
  if type(parsed) ~= "table" then return byName end
  for _, list in pairs(parsed) do
    if type(list) == "table" then
      for _, record in ipairs(list) do
        if type(record) == "table" and type(record.Name) == "string" then byName[record.Name] = record end
      end
    end
  end
  return byName
end

-- A field of a record, following InheritFrom (a name or a list of names).
-- "null" and "" mean no value. path is "Field" or "Thing.Field".
local function field(byName, name, path, depth)
  depth = depth or 0
  local record = byName[name]
  if type(record) ~= "table" or depth > 16 then return nil end
  local value = record
  for part in path:gmatch("[^%.]+") do
    value = type(value) == "table" and value[part] or nil
  end
  if value ~= nil then
    if value == "null" or value == "" then return nil end
    return value
  end
  local parents = record.InheritFrom
  if type(parents) == "string" then parents = { parents } end
  for _, parent in ipairs(type(parents) == "table" and parents or {}) do
    local found = field(byName, parent, path, depth + 1)
    if found ~= nil then return found end
  end
  return nil
end
Present.field = field

-- ------------------------------------------------------------------- data ----

function Present.defaultReader(relative)
  local ok, mod = pcall(function() return rom end)
  local rom = ok and mod or nil
  local content = type(rom) == "table" and type(rom.paths) == "table" and type(rom.paths.Content) == "function"
    and rom.paths.Content()
  if type(content) ~= "string" then return nil end
  local file = io.open(content .. "/" .. relative, "rb")
  if not file then return nil end
  local text = file:read("*a")
  file:close()
  return text
end

function Present.new(reader)
  return { reader = reader or Present.defaultReader, files = {}, units = {}, fileErrors = {}, projMeta = {} }
end

local function loadProjectiles(P)
  if P.projectiles then return P.projectiles end
  local byName = {}
  if P.reader then
    for _, rel in ipairs(Present.PROJECTILE_FILES) do
      local text = P.reader(rel)
      if type(text) == "string" then
        local parsed, err = Present.parseSjson(text)
        if err then
          P.fileErrors[rel] = tostring(err):sub(1, 80)
        elseif type(parsed) == "table" and type(parsed.Projectiles) == "table" then
          for _, record in ipairs(parsed.Projectiles) do
            if type(record) == "table" and type(record.Name) == "string" then
              byName[record.Name] = record
            end
          end
        end
      end
    end
  end
  P.projectiles = byName
  return byName
end

local function clipName(value)
  return type(value) == "string" and value ~= "" and value ~= "null" and value:match("^[%w_]+$") and value or nil
end

-- D097: resolves a projectile's SJSON metadata following InheritFrom across all
-- projectile files (Thing.Graphic/Scale, GroupName, AttachToOwner, Type, Fuse).
function Present.projectile(P, name)
  if type(P) ~= "table" or type(name) ~= "string" then return nil end
  P.projMeta = P.projMeta or {}
  local cached = P.projMeta[name]
  if cached ~= nil then return cached ~= false and cached or nil end
  local byName = loadProjectiles(P)
  if not byName[name] then
    P.projMeta[name] = false
    return nil
  end
  local scale = field(byName, name, "Thing.Scale")
  local fuse = field(byName, name, "Fuse")
  local projType = field(byName, name, "Type")
  local meta = {
    known = true,
    graphic = clipName(field(byName, name, "Thing.Graphic")),
    scale = type(scale) == "number" and scale > 0 and scale or nil,
    group = clipName(field(byName, name, "GroupName")),
    attachToOwner = field(byName, name, "AttachToOwner") == true,
    type = type(projType) == "string" and projType or nil,
    fuse = type(fuse) == "number" and fuse >= 0 and fuse or nil,
    detonateFx = clipName(field(byName, name, "DetonateFx")),
    dissipateFx = clipName(field(byName, name, "DissipateFx")),
  }
  P.projMeta[name] = meta
  return meta
end

local function file(P, key)
  local cached = P.files[key]
  if cached then return cached end
  local text = P.reader and P.reader(Present.FILES[key])
  local parsed, err
  if type(text) == "string" then parsed, err = Present.parseSjson(text) else err = "unreadable" end
  if err then P.fileErrors[key] = tostring(err):sub(1, 80) end
  cached = index(parsed)
  P.files[key] = cached
  return cached
end

-- The stock GetWeaponAIData merge without the run-dependent parts
-- (ConditionalData, combos): DefaultAIData, then the weapon's AIData, then the
-- unit's SwapAnimations.
local function aiData(g, unit, weapon)
  local merged = {}
  for k, v in pairs(type(unit.DefaultAIData) == "table" and unit.DefaultAIData or {}) do merged[k] = v end
  local data = type(g.WeaponData) == "table" and g.WeaponData[weapon]
  for k, v in pairs(type(data) == "table" and type(data.AIData) == "table" and data.AIData or {}) do merged[k] = v end
  local swap = type(unit.SwapAnimations) == "table" and unit.SwapAnimations or {}
  for k, v in pairs(merged) do if swap[v] ~= nil then merged[k] = swap[v] end end
  return merged
end

-- What the derivation knows of one entity kind: clips by role and the set of
-- every clip it can produce (clip -> data field).
function Present.unit(P, g, c, n)
  local key = tostring(c) .. ":" .. tostring(n)
  local d = P.units[key]
  if d then return d end
  d = { clips = {}, weapons = {} }
  local function put(role, clip, source)
    clip = clipName(clip)
    if not clip then return end
    d[role] = d[role] or clip
    d.fields = d.fields or {}
    d.fields[role] = d.fields[role] or source
    d.clips[clip] = d.clips[clip] or source
  end
  if c == "hero" then
    local players = file(P, "players")
    local unit = players[n] and n or Present.HERO_UNIT
    for _, f in ipairs({ { "move", "MoveGraphic" }, { "start", "StartGraphic" }, { "stop", "StopGraphic" }, { "idle", "Thing.Graphic" } }) do
      put(f[1], field(players, unit, f[2]), "PlayerUnits.sjson:" .. unit .. "." .. f[2])
    end
    local hero = type(g.HeroData) == "table" and g.HeroData or {}
    put("hit", hero.DamagedAnimation, "HeroData.DamagedAnimation")
    put("death", hero.DeathAnimation, "HeroData.DeathAnimation")
    d.heroWeapons = file(P, "weapons")
  elseif c == "unit" then
    local enemies = file(P, "units")
    for _, f in ipairs({ { "move", "MoveGraphic" }, { "start", "StartGraphic" }, { "stop", "StopGraphic" }, { "idle", "Thing.Graphic" } }) do
      put(f[1], field(enemies, n, f[2]), "Enemies.sjson:" .. tostring(n) .. "." .. f[2])
    end
    local unit = type(g.EnemyData) == "table" and type(g.EnemyData[n]) == "table" and g.EnemyData[n] or {}
    d.data = unit
    local default = type(unit.DefaultAIData) == "table" and unit.DefaultAIData or {}
    if not d.idle then put("idle", default.IdleAnimation, "EnemyData.DefaultAIData.IdleAnimation") end
    put("death", unit.DeathAnimation, "EnemyData.DeathAnimation")
    d.deathFx = clipName(unit.DeathFx)
    local stun = type(unit.StunAnimations) == "table" and unit.StunAnimations or {}
    put("hit", stun.Default, "EnemyData.StunAnimations.Default")
    for kind, clip in pairs(stun) do put("hit:" .. tostring(kind), clip, "EnemyData.StunAnimations." .. tostring(kind)) end
    put("spawn", unit.ActivateAnimation, "EnemyData.ActivateAnimation")
    put("spawn", unit.SpawnAnimation, "EnemyData.SpawnAnimation")
    put("idle:ai", default.IdleAnimation, "EnemyData.DefaultAIData.IdleAnimation")
    for _, weapon in ipairs(type(unit.WeaponOptions) == "table" and unit.WeaponOptions or {}) do
      Present.weapon(P, g, d, weapon)
    end
  end
  P.units[key] = d
  return d
end

-- Clips of one weapon's phases for this entity kind.
function Present.weapon(P, g, d, w)
  local known = d.weapons[w]
  if known then return known end
  known = {}
  local function put(ph, clip, source)
    clip = clipName(clip)
    if clip and not known[ph] then
      known[ph], known[ph .. "Field"] = clip, source
      d.clips[clip] = d.clips[clip] or source
    end
  end
  if d.heroWeapons then
    put("charge", field(d.heroWeapons, w, "ChargeStartAnimation"), "PlayerWeapons.sjson:" .. w .. ".ChargeStartAnimation")
    put("fire", field(d.heroWeapons, w, "FireGraphic"), "PlayerWeapons.sjson:" .. w .. ".FireGraphic")
  elseif d.data then
    local ai = aiData(g, d.data, w)
    put("charge", ai.PreAttackAnimation, "AIData.PreAttackAnimation")
    put("charge", ai.PreFireAnimation, "AIData.PreFireAnimation")
    put("fire", ai.FireAnimation, "AIData.FireAnimation")
    put("recover", ai.PostAttackAnimation, "AIData.PostAttackAnimation")
  end
  d.weapons[w] = known
  return known
end

-- The clip an act asks for, and its data field.
function Present.actClip(P, g, d, act)
  if act.ph == "spawn" then return d.spawn, d.fields and d.fields.spawn end
  local w = Present.weapon(P, g, d, act.w)
  return w[act.ph], w[act.ph .. "Field"]
end

-- True when the derivation of this entity can produce the clip: an anim event
-- with it adds nothing (the state carries it). Other clips are event fallback.
function Present.covers(P, g, ent, clip)
  local d = Present.unit(P, g, ent.c, ent.n)
  return d.clips[clip] ~= nil
end

-- --------------------------------------------------------------- derivation ----

local function moving(ent)
  return (ent.vx or 0) ~= 0 or (ent.vy or 0) ~= 0
end

-- One step of the derivation for entity ent of the snapshot at tick, given the
-- previous record of the same key (nil on its first snapshot). Returns the new
-- record: clip, field (stock data field), cause, and the bookkeeping fields.
function Present.step(P, g, ent, prev, tick)
  local d = Present.unit(P, g, ent.c, ent.n)
  local rec = { moving = moving(ent), al = ent.al ~= false, tick = tick }
  rec.moveT = prev and prev.moveT
  rec.started = prev and prev.started
  if prev and prev.moving ~= rec.moving then rec.moveT, rec.started = tick, true end
  -- Death: the state turned (or is) not alive.
  if not rec.al then
    rec.dying = true
    rec.deathFx = prev and prev.al and d.deathFx or nil
    if d.death then
      rec.clip, rec.field, rec.cause = d.death, d.fields.death, "death"
      return rec
    end
    if ent.c == "hero" then
      rec.hidden, rec.cause = true, "down"
      return rec
    end
  end
  local candidates = {}
  if type(ent.act) == "table" then
    local clip, source = Present.actClip(P, g, d, ent.act)
    if clip then candidates[#candidates + 1] = { t = ent.act.t0, rank = 3, clip = clip, field = source, cause = "act" } end
  end
  if ent.hitT and d.hit then
    candidates[#candidates + 1] = { t = ent.hitT, rank = 2, clip = d.hit, field = d.fields.hit, cause = "hit" }
  end
  local loco, locoField
  if rec.moving then
    if rec.started and d.start then loco, locoField = d.start, d.fields.start
    else loco, locoField = d.move, d.fields and d.fields.move end
  else
    if rec.started and d.stop then loco, locoField = d.stop, d.fields.stop
    else loco, locoField = d.idle, d.fields and d.fields.idle end
  end
  if loco then
    candidates[#candidates + 1] = { t = rec.moveT or -1, rank = 1, clip = loco, field = locoField,
      cause = rec.moving and "move" or "still" }
  end
  local best
  for _, c in ipairs(candidates) do
    if not best or c.t > best.t or (c.t == best.t and c.rank > best.rank) then best = c end
  end
  if best then rec.clip, rec.field, rec.cause = best.clip, best.field, best.cause end
  -- Start/Stop graphics belong to a velocity change right after locomotion;
  -- the end of an attack or a hit goes back to plain Move/idle.
  if best and best.cause ~= "move" and best.cause ~= "still" then rec.started = false end
  return rec
end

return Present
