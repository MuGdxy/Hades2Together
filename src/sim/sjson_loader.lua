-- src/sim/sjson_loader.lua
-- D137 Layer-2 Offline Validation Harness: Lightweight pure-Lua SJSON parser
-- and static data loader for retail Content/Game/**/*.sjson with fixture injection.
-- Zero external dependencies; compatible with Lua 5.2 / 5.3 / 5.4 / LuaJIT / texlua.

local SjsonLoader = {}
SjsonLoader.__index = SjsonLoader

local DEFAULT_FPS = 60

local function deepCopy(val, seen)
  if type(val) ~= "table" then
    return val
  end
  seen = seen or {}
  if seen[val] then
    return seen[val]
  end
  local out = {}
  seen[val] = out
  for k, v in pairs(val) do
    out[deepCopy(k, seen)] = deepCopy(v, seen)
  end
  return out
end

-- Canonical minimal D137 static constants used when retail Content/Game is absent
-- or when callers rely on deterministic offline defaults without Steam assets.
SjsonLoader.BUILTIN_FIXTURES = {
  units = {
    ["1_BasePlayerUnit"] = {
      Name = "1_BasePlayerUnit",
      PlayerControlled = true,
      Thing = {
        StopsProjectiles = true,
        StopsUnits = true,
      },
    },
    ["_PlayerUnit"] = {
      Name = "_PlayerUnit",
      InheritFrom = "1_BasePlayerUnit",
      Speed = 540.0,
      RotationSpeed = 216000.0,
      Thing = {
        Grip = 1000.0,
        StopsProjectiles = true,
        StopsUnits = true,
        Tallness = 200.0,
        Scale = 0.7,
      },
    },
  },
  weapons = {
    ["WeaponBlink"] = {
      Name = "WeaponBlink",
      Type = "BLINK",
      Control = "Rush",
      BlinkDuration = 0.20,
      WeaponRange = 320,
      BlinkMaxRange = 450,
      ClipSize = 1,
      ClipRegenInterval = 0.74,
      Cooldown = 0.05,
      ChargeTimeFrames = 3,
      Effects = {
        {
          Name = "RushWeaponInvulnerable",
          Type = "INVULNERABLE",
          DurationFrames = 16,
          Modifier = 1.0,
          NoUnitCollision = true,
          Active = true,
          CanAffectInvulnerable = true,
          Cancelable = true,
        },
        {
          Name = "RushWeaponImmuneToForce",
          ImmuneToForce = true,
          DurationFrames = 16,
          Active = true,
          CanAffectInvulnerable = true,
          Cancelable = true,
        },
      },
    },
    ["WeaponDagger"] = {
      Name = "WeaponDagger",
      Projectile = "ProjectileDagger",
      Cooldown = 0.14,
    },
    ["WeaponDaggerThrow"] = {
      Name = "WeaponDaggerThrow",
      Projectile = "ProjectileDaggerThrow",
      Cooldown = 0.25,
    },
    ["WeaponLob"] = {
      Name = "WeaponLob",
      Projectile = "ProjectileLob",
      ClipSize = 4,
    },
  },
  projectiles = {
    ["ProjectileBlink"] = {
      Name = "ProjectileBlink",
      Type = "STRAIGHT",
      Range = 250,
      Damage = 0,
      Speed = 0,
    },
    ["ProjectileDagger"] = {
      Name = "ProjectileDagger",
      Damage = 15,
      Speed = 0,
      Range = 220,
    },
    ["ProjectileDaggerThrow"] = {
      Name = "ProjectileDaggerThrow",
      Damage = 25,
      Speed = 3000,
      Range = 830,
      StartDelay = 0.04,
    },
    ["ProjectileLob"] = {
      Name = "ProjectileLob",
      Damage = 50,
      Speed = 1400,
      Range = 750,
    },
  },
  animations = {
    ["PillarRegen"] = {
      Name = "PillarRegen",
      NumFrames = 60,
      PlaySpeed = 60,
      Duration = 1.0,
    },
    ["EnemyAttackWindup"] = {
      Name = "EnemyAttackWindup",
      NumFrames = 30,
      PlaySpeed = 60,
      Duration = 0.5,
    },
    ["MelinoeDash"] = {
      Name = "MelinoeDash",
      DurationFrames = 16,
    },
  },
}

-- Pure-Lua SJSON recursive-descent parser.
-- Supports: UTF-8 BOM, // and /* */ comments, quoted and bare keys,
-- '=' and ':' key-value separators, optional commas, nested objects/arrays,
-- numbers, booleans, and null (mapped to nil).
local function parseSjson(text)
  if type(text) ~= "string" then
    return nil, "sjson input must be string"
  end

  -- Strip UTF-8 BOM if present
  local pos = 1
  if text:sub(1, 3) == "\239\187\191" then
    pos = 4
  end
  local len = #text

  local function skipWsAndComments()
    while pos <= len do
      local b = text:byte(pos)
      if b == 32 or b == 9 or b == 10 or b == 13 or b == 44 then
        -- whitespace or comma (optional separator in SJSON)
        pos = pos + 1
      elseif b == 47 then -- '/'
        local nxt = text:byte(pos + 1)
        if nxt == 47 then -- '//'
          local nl = text:find("\n", pos + 2, true)
          if nl then
            pos = nl + 1
          else
            pos = len + 1
          end
        elseif nxt == 42 then -- '/*'
          local closePos = text:find("*/", pos + 2, true)
          if not closePos then
            return false, "unterminated block comment at byte " .. tostring(pos)
          end
          pos = closePos + 2
        else
          break
        end
      else
        break
      end
    end
    return true
  end

  local function parseString()
    -- Assumes text:byte(pos) == 34 ('"')
    pos = pos + 1
    local chunks = {}
    local chunkStart = pos
    while pos <= len do
      local b = text:byte(pos)
      if b == 34 then -- '"'
        if pos > chunkStart then
          chunks[#chunks + 1] = text:sub(chunkStart, pos - 1)
        end
        pos = pos + 1
        return table.concat(chunks)
      elseif b == 92 then -- '\'
        if pos > chunkStart then
          chunks[#chunks + 1] = text:sub(chunkStart, pos - 1)
        end
        pos = pos + 1
        if pos > len then
          return nil, "unterminated escape sequence"
        end
        local esc = text:sub(pos, pos)
        if esc == "\"" then
          chunks[#chunks + 1] = "\""
        elseif esc == "\\" then
          chunks[#chunks + 1] = "\\"
        elseif esc == "/" then
          chunks[#chunks + 1] = "/"
        elseif esc == "n" then
          chunks[#chunks + 1] = "\n"
        elseif esc == "r" then
          chunks[#chunks + 1] = "\r"
        elseif esc == "t" then
          chunks[#chunks + 1] = "\t"
        elseif esc == "b" then
          chunks[#chunks + 1] = "\b"
        elseif esc == "f" then
          chunks[#chunks + 1] = "\f"
        else
          -- Retail Hades II SJSON contains Windows-style relative paths like "Particles\particle_quickflash"
          chunks[#chunks + 1] = "\\" .. esc
        end
        pos = pos + 1
        chunkStart = pos
      else
        pos = pos + 1
      end
    end
    return nil, "unterminated string literal"
  end

  local parseValue

  local function parseBareToken()
    local start = pos
    while pos <= len do
      local b = text:byte(pos)
      if b == 32 or b == 9 or b == 10 or b == 13
        or b == 44 or b == 58 or b == 61
        or b == 123 or b == 125 or b == 91 or b == 93
        or b == 47 then
        break
      end
      pos = pos + 1
    end
    return text:sub(start, pos - 1)
  end

  local function parseObject()
    -- Assumes text:byte(pos) == 123 ('{')
    pos = pos + 1
    local obj = {}
    while true do
      local ok, err = skipWsAndComments()
      if not ok then
        return nil, err
      end
      if pos > len then
        return nil, "unterminated object"
      end
      if text:byte(pos) == 125 then -- '}'
        pos = pos + 1
        return obj
      end

      local key
      if text:byte(pos) == 34 then
        key, err = parseString()
        if not key then
          return nil, err
        end
      else
        key = parseBareToken()
        if key == "" then
          return nil, "expected object key at byte " .. tostring(pos)
        end
      end

      ok, err = skipWsAndComments()
      if not ok then
        return nil, err
      end
      local sep = text:byte(pos)
      if sep ~= 61 and sep ~= 58 then -- '=' or ':'
        return nil, "expected '=' or ':' after key '" .. key .. "' at byte " .. tostring(pos)
      end
      pos = pos + 1

      local val, isNull
      val, err, isNull = parseValue()
      if err then
        return nil, err
      end
      if not isNull then
        obj[key] = val
      end
    end
  end

  local function parseArray()
    -- Assumes text:byte(pos) == 91 ('[')
    pos = pos + 1
    local arr = {}
    local idx = 0
    while true do
      local ok, err = skipWsAndComments()
      if not ok then
        return nil, err
      end
      if pos > len then
        return nil, "unterminated array"
      end
      if text:byte(pos) == 93 then -- ']'
        pos = pos + 1
        return arr
      end
      local val, isNull
      val, err, isNull = parseValue()
      if err then
        return nil, err
      end
      idx = idx + 1
      if not isNull then
        arr[idx] = val
      end
    end
  end

  parseValue = function()
    local ok, err = skipWsAndComments()
    if not ok then
      return nil, err
    end
    if pos > len then
      return nil, "unexpected EOF while parsing value"
    end
    local b = text:byte(pos)
    if b == 123 then -- '{'
      return parseObject()
    elseif b == 91 then -- '['
      return parseArray()
    elseif b == 34 then -- '"'
      return parseString()
    else
      local tok = parseBareToken()
      if tok == "" then
        return nil, "unexpected character '" .. text:sub(pos, pos) .. "' at byte " .. tostring(pos)
      end
      if tok == "true" then
        return true
      elseif tok == "false" then
        return false
      elseif tok == "null" then
        return nil, nil, true
      end
      local num = tonumber(tok)
      if num ~= nil then
        return num
      end
      -- SJSON allows bare unquoted string tokens in rare cases
      return tok
    end
  end

  local ok, err = skipWsAndComments()
  if not ok then
    return nil, err
  end
  if pos > len then
    return {}
  end

  if text:byte(pos) == 123 or text:byte(pos) == 91 then
    return parseValue()
  end

  -- Root-less SJSON object (key = value pairs at top level)
  local root = {}
  while true do
    ok, err = skipWsAndComments()
    if not ok then
      return nil, err
    end
    if pos > len then
      return root
    end
    local key
    if text:byte(pos) == 34 then
      key, err = parseString()
      if not key then
        return nil, err
      end
    else
      key = parseBareToken()
      if key == "" then
        return nil, "expected top-level key at byte " .. tostring(pos)
      end
    end
    ok, err = skipWsAndComments()
    if not ok then
      return nil, err
    end
    local sep = text:byte(pos)
    if sep ~= 61 and sep ~= 58 then
      return nil, "expected '=' or ':' at byte " .. tostring(pos)
    end
    pos = pos + 1
    local val, isNull
    val, err, isNull = parseValue()
    if err then
      return nil, err
    end
    if not isNull then
      root[key] = val
    end
  end
end

SjsonLoader.parse = parseSjson

function SjsonLoader.parseFile(path)
  local fh, openErr = io.open(path, "rb")
  if not fh then
    return nil, openErr or ("cannot open file: " .. tostring(path))
  end
  local text = fh:read("*a")
  fh:close()
  return parseSjson(text)
end

-- Fast targeted block extraction for a named entry `Name = "<targetName>"`
-- inside large SJSON arrays (e.g., 8000-line PlayerProjectiles.sjson),
-- avoiding parsing unrelated entries when only one symbol is queried.
function SjsonLoader.extractNamedEntry(text, targetName)
  if type(text) ~= "string" or type(targetName) ~= "string" then
    return nil, "invalid arguments"
  end
  local needle = 'Name%s*=%s*"' .. targetName:gsub("([%%%^%$%(%)%.%[%]%*%+%-%?])", "%%%1") .. '"'
  local matchStart = text:find(needle)
  if not matchStart then
    return nil, "entry not found: " .. targetName
  end

  -- Walk backwards to the enclosing '{' of this entry
  local openPos
  local depth = 0
  for i = matchStart, 1, -1 do
    local b = text:byte(i)
    if b == 125 then -- '}'
      depth = depth + 1
    elseif b == 123 then -- '{'
      if depth == 0 then
        openPos = i
        break
      end
      depth = depth - 1
    end
  end
  if not openPos then
    return nil, "enclosing '{' not found for: " .. targetName
  end

  -- Walk forwards to matching '}', skipping strings and comments
  local len = #text
  local i = openPos
  depth = 0
  local inString = false
  while i <= len do
    local b = text:byte(i)
    if inString then
      if b == 92 then -- '\'
        i = i + 2
      elseif b == 34 then -- '"'
        inString = false
        i = i + 1
      else
        i = i + 1
      end
    else
      if b == 34 then
        inString = true
        i = i + 1
      elseif b == 47 and text:byte(i + 1) == 47 then
        local nl = text:find("\n", i + 2, true)
        i = nl and (nl + 1) or (len + 1)
      elseif b == 47 and text:byte(i + 1) == 42 then
        local closePos = text:find("*/", i + 2, true)
        if not closePos then
          return nil, "unterminated comment"
        end
        i = closePos + 2
      elseif b == 123 then
        depth = depth + 1
        i = i + 1
      elseif b == 125 then
        depth = depth - 1
        if depth == 0 then
          return parseSjson(text:sub(openPos, i))
        end
        i = i + 1
      else
        i = i + 1
      end
    end
  end
  return nil, "unterminated entry block for: " .. targetName
end

local function mergeInherited(base, child)
  local out = deepCopy(base)
  for k, v in pairs(child) do
    if type(v) == "table" and type(out[k]) == "table" and v[1] == nil and out[k][1] == nil then
      out[k] = mergeInherited(out[k], v)
    else
      out[k] = deepCopy(v)
    end
  end
  return out
end

local function resolveInheritance(map, name, stack)
  local raw = map[name]
  if not raw then
    return nil
  end
  local parentName = raw.InheritFrom
  if not parentName or not map[parentName] then
    return deepCopy(raw)
  end
  stack = stack or {}
  if stack[name] then
    return deepCopy(raw)
  end
  stack[name] = true
  local parentResolved = resolveInheritance(map, parentName, stack)
  stack[name] = nil
  if not parentResolved then
    return deepCopy(raw)
  end
  return mergeInherited(parentResolved, raw)
end

local function indexList(targetMap, list)
  if type(list) ~= "table" then
    return 0
  end
  local count = 0
  for i = 1, #list do
    local entry = list[i]
    if type(entry) == "table" and type(entry.Name) == "string" then
      targetMap[entry.Name] = deepCopy(entry)
      count = count + 1
    end
  end
  return count
end

function SjsonLoader.new(opts)
  opts = opts or {}
  local self = setmetatable({
    contentRoot = opts.contentRoot,
    fps = opts.fps or DEFAULT_FPS,
    weapons = {},
    projectiles = {},
    units = {},
    animations = {},
    fileCache = {},
  }, SjsonLoader)

  if opts.includeDefaults ~= false then
    for cat, entries in pairs(SjsonLoader.BUILTIN_FIXTURES) do
      for name, data in pairs(entries) do
        self[cat][name] = deepCopy(data)
      end
    end
  end

  if type(opts.fixtures) == "table" then
    self:injectFixtures(opts.fixtures)
  end

  return self
end

function SjsonLoader:injectFixtures(fixtures)
  if type(fixtures) ~= "table" then
    return self
  end
  for _, cat in ipairs({ "weapons", "projectiles", "units", "animations" }) do
    local src = fixtures[cat]
    if type(src) == "table" then
      for name, data in pairs(src) do
        if type(name) == "string" and type(data) == "table" then
          local copy = deepCopy(data)
          copy.Name = copy.Name or name
          self[cat][name] = copy
        elseif type(data) == "table" and type(data.Name) == "string" then
          self[cat][data.Name] = deepCopy(data)
        end
      end
    end
  end
  return self
end

function SjsonLoader:_resolvePath(relPath)
  if not self.contentRoot or self.contentRoot == "" then
    return nil, "no contentRoot configured"
  end
  local root = self.contentRoot:gsub("[/\\]+$", "")
  local rel = relPath:gsub("^[/\\]+", "")
  return root .. "/" .. rel
end

function SjsonLoader:loadFile(relPath)
  if self.fileCache[relPath] then
    return self.fileCache[relPath]
  end
  local fullPath, pathErr = self:_resolvePath(relPath)
  if not fullPath then
    return nil, pathErr
  end
  local parsed, parseErr = SjsonLoader.parseFile(fullPath)
  if not parsed then
    return nil, parseErr
  end
  if type(parsed.Weapons) == "table" then
    indexList(self.weapons, parsed.Weapons)
  end
  if type(parsed.Projectiles) == "table" then
    indexList(self.projectiles, parsed.Projectiles)
  end
  if type(parsed.Units) == "table" then
    indexList(self.units, parsed.Units)
  end
  if type(parsed.Animations) == "table" then
    indexList(self.animations, parsed.Animations)
  end
  self.fileCache[relPath] = parsed
  return parsed
end

function SjsonLoader:loadText(sjsonText)
  local parsed, err = parseSjson(sjsonText)
  if not parsed then
    return nil, err
  end
  if type(parsed.Weapons) == "table" then
    indexList(self.weapons, parsed.Weapons)
  end
  if type(parsed.Projectiles) == "table" then
    indexList(self.projectiles, parsed.Projectiles)
  end
  if type(parsed.Units) == "table" then
    indexList(self.units, parsed.Units)
  end
  if type(parsed.Animations) == "table" then
    indexList(self.animations, parsed.Animations)
  end
  return parsed
end

function SjsonLoader:loadNamedFromFile(relPath, category, name)
  local fullPath, pathErr = self:_resolvePath(relPath)
  if not fullPath then
    return nil, pathErr
  end
  local fh, openErr = io.open(fullPath, "rb")
  if not fh then
    return nil, openErr
  end
  local text = fh:read("*a")
  fh:close()
  local entry, err = SjsonLoader.extractNamedEntry(text, name)
  if not entry then
    return nil, err
  end
  if self[category] then
    self[category][name] = entry
  end
  return deepCopy(entry)
end

function SjsonLoader:getWeapon(name)
  return resolveInheritance(self.weapons, name)
end

function SjsonLoader:getProjectile(name)
  return resolveInheritance(self.projectiles, name)
end

function SjsonLoader:getUnit(name)
  return resolveInheritance(self.units, name)
end

function SjsonLoader:getAnimation(name)
  return resolveInheritance(self.animations, name)
end

-- Computes deterministic animation duration in seconds from SJSON animation definition:
-- Priority: explicit Duration -> Slides sum of DurationFrames -> DurationFrames -> NumFrames / PlaySpeed.
function SjsonLoader:getAnimationDurationSec(name, fpsOverride)
  local fps = fpsOverride or self.fps or DEFAULT_FPS
  local anim = self:getAnimation(name)
  if not anim then
    return nil
  end
  if type(anim.Duration) == "number" and anim.Duration > 0 then
    return anim.Duration
  end
  if type(anim.Slides) == "table" and #anim.Slides > 0 then
    local totalFrames = 0
    for i = 1, #anim.Slides do
      local slide = anim.Slides[i]
      if type(slide) == "table" then
        totalFrames = totalFrames + (tonumber(slide.DurationFrames) or 1)
      end
    end
    local playSpeed = tonumber(anim.PlaySpeed) or fps
    if playSpeed <= 0 then
      playSpeed = fps
    end
    return totalFrames / playSpeed
  end
  if type(anim.DurationFrames) == "number" and anim.DurationFrames > 0 then
    return anim.DurationFrames / fps
  end
  local numFrames = tonumber(anim.NumFrames)
  if numFrames and numFrames > 0 then
    local playSpeed = tonumber(anim.PlaySpeed) or fps
    if playSpeed <= 0 then
      playSpeed = fps
    end
    return numFrames / playSpeed
  end
  return nil
end

return SjsonLoader
