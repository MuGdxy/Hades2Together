-- The whole installed stock script tree loaded the way the engine does
-- (Main.lua, then RoomLogic.lua which Imports every other script), with the
-- engine's C++ entry points as do-nothing doubles. Only the data and the Lua
-- logic are real: room, encounter, reward and requirement code runs as in the game.
--   local g = dofile("tests/lib/stock_world.lua")(scripts)
-- Engine doubles: a capitalized global that no script defines is an engine
-- function (or engine table) and becomes a callable empty table; names the
-- scripts define (also late, inside functions: `X = X or {}`, `\tX = ...`)
-- stay nil until the scripts set them. The engine RNG (randomseed/randomint/
-- random) is a seeded LCG per stream.
return function(scripts)
  local defined = {}
  local pipe = assert(io.popen('dir /b "' .. scripts:gsub("/", "\\") .. '\\*.lua"'))
  for name in pipe:lines() do
    name = name:gsub("%s+$", "")
    local f = assert(io.open(scripts .. "/" .. name, "rb"))
    local text = "\n" .. f:read("*a"):gsub("^\239\187\191", "")
    f:close()
    for n in text:gmatch("\nfunction%s+([%a_][%w_]*)") do defined[n] = true end
    for n in text:gmatch("\n([%a_][%w_]*)%s*=") do defined[n] = true end
    for n in text:gmatch("\n\t([%u][%w_]*)%s*=%s*[^=]") do defined[n] = true end
    for a, b in text:gmatch("([%a_][%w_]*)%s*=%s*([%a_][%w_]*)%s+or%s") do if a == b then defined[a] = true end end
  end
  pipe:close()

  local g
  g = setmetatable({}, { __index = function(_, key)
    local v = _G[key]
    if v ~= nil then return v end
    if type(key) == "string" and key:match("^%u") and not defined[key] then
      local stub = setmetatable({}, { __call = function() end })
      rawset(g, key, stub)
      return stub
    end
  end })
  g._G = g
  g._istool = function() return false end
  g._isdebug = function() return false end
  g.GetTime = function() return 0 end
  g.GetConfigOptionValue = function(args)
    if type(args.Name) == "string" and args.Name:match("^Debug") then return 0 end
    return false
  end
  local streams = {}
  local function nextFloat(id)
    local s = streams[id] or 1
    s = (s * 1103515245 + 12345) % 2147483648
    streams[id] = s
    return s / 2147483648
  end
  g.randomseed = function(s, id) id = id or 1; streams[id] = math.floor(s) % 2147483648; return id end
  g.random = function(id) return nextFloat(id or 1) end
  g.randomint = function(a, b, id) return a + math.floor(nextFloat(id or 1) * (b - a + 1)) end
  g.randomgaussian = function(id) return nextFloat(id or 1) end

  -- The engine's load callbacks (RoomLogic.lua:126, 181: OnPreThingCreation{ fn },
  -- OnAnyLoad{ fn }) are kept, so a test can run the stock map load handlers.
  g.Handlers = {}
  for _, name in ipairs({ "OnPreThingCreation", "OnAnyLoad" }) do
    g.Handlers[name] = {}
    rawset(g, name, function(list)
      for _, fn in ipairs(list) do table.insert(g.Handlers[name], fn) end
    end)
  end

  local imported, failed = {}, {}
  function g.Import(name)
    if imported[name] then return end
    imported[name] = true
    local chunk, err = loadfile(scripts .. "/" .. name, "t", g)
    if not chunk then failed[#failed + 1] = name .. ": " .. tostring(err); return end
    local ok, e = pcall(chunk)
    if not ok then failed[#failed + 1] = name .. ": " .. tostring(e) end
  end
  g.Import("Main.lua")
  g.Import("RoomLogic.lua")
  assert(#failed == 0, "stock scripts failed to load:\n" .. table.concat(failed, "\n"))

  -- A failed stock DebugAssert stops the game (bug reporter); here it raises.
  g.DebugAssert = function(args)
    if not args.Condition then error("DebugAssert: " .. tostring(args.Text), 2) end
  end
  g.DebugPrint = function() end
  -- Threads run inline; waits return at once.
  g.wait = function() end
  g.thread = function(f, ...)
    -- Door presentation threads wait on the map (distance triggers): not run here.
    if f == g.CheckDistanceTrigger then return end
    return f(...)
  end
  -- Session state a map load (OnPreThingCreation) sets up before StartNewGame.
  g.ConfigOptionCache = {}
  g.SessionMapStateInit()
  -- MapStateInit reads GameState (absent before the first boot) after the tables it creates.
  pcall(g.MapStateInit)
  return g
end
