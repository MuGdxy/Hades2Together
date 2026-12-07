-- Closure files for the D088 live checks (test tool, not shipped):
--   texlua tools/trio/closure.lua make <out> <identity> <path>=<value> ...
--       writes a closure document (multiplayer/closure.lua format, digest over its
--       GameState) holding exactly the given GameState paths - personal or not:
--       the pre-state of a player who brings a closure (world keys included on
--       purpose, to show the authority drops them).
--       <path> is a dotted GameState path (Resources.MetaCurrency,
--       TextLinesRecord.HecateBossFirstAppearance, WorldUpgrades.X); <value> is
--       a number, true/false, or text.
--   texlua tools/trio/closure.lua show <file> [<path> ...]
--       one line: closure ok=<b> why=<..> identity=<..> digest=<..> keys=<n>
--       notPersonal=<paths the partition would drop|none> <path>=<value> ...
local script = (arg and arg[0] or "tools/trio/closure.lua"):gsub("\\", "/")
local root = script:match("^(.*)/tools/trio/closure%.lua$") or "."
package.path = root .. "/src/?.lua;" .. package.path
function import(path) return require((path:gsub("%.lua$", ""):gsub("/", "."))) end

local Closure = import("multiplayer/closure.lua")
local SeatState = import("multiplayer/seat_state.lua")

local function value(text)
  if text == "true" then return true elseif text == "false" then return false end
  return tonumber(text) or text
end

local function put(t, path, v)
  local keys = {}
  for k in path:gmatch("[^%.]+") do keys[#keys + 1] = k end
  for i = 1, #keys - 1 do
    t[keys[i]] = type(t[keys[i]]) == "table" and t[keys[i]] or {}
    t = t[keys[i]]
  end
  t[keys[#keys]] = v
end

local function get(t, path)
  for k in path:gmatch("[^%.]+") do
    if type(t) ~= "table" then return nil end
    t = t[k]
  end
  return t
end

local verb = arg[1]
if verb == "make" then
  local out, id = assert(arg[2], "out"), assert(arg[3], "identity")
  local gs = {}
  for i = 4, #arg do
    local path, v = arg[i]:match("^([%w_%.]+)=(.*)$")
    assert(path, "bad pair " .. arg[i])
    put(gs, path, value(v))
  end
  local doc = { kind = Closure.KIND, version = Closure.VERSION, identity = id, savedAt = os.time(), GameState = gs,
    digest = SeatState.digest(gs) }
  local f = assert(io.open(out, "wb"))
  f:write(Closure.encode(doc))
  f:close()
  print(("closure made path=%s identity=%s digest=%s"):format(out, id, doc.digest))
elseif verb == "show" then
  local f = io.open(assert(arg[2], "file"), "rb")
  if not f then print("closure ok=false why=missing"); os.exit(0) end
  local text = f:read("*a")
  f:close()
  local doc, why = Closure.decode(text)
  if not doc then print("closure ok=false why=" .. tostring(why):gsub("%s", "_")); os.exit(0) end
  local keys = 0
  for _ in pairs(doc.GameState) do keys = keys + 1 end
  local _, dropped = Closure.strip(doc.GameState)
  local parts = { ("closure ok=true why=none identity=%s digest=%s keys=%d notPersonal=%s"):format(tostring(doc.identity),
    tostring(doc.digest), keys, #dropped > 0 and table.concat(dropped, ",") or "none") }
  for i = 3, #arg do parts[#parts + 1] = arg[i] .. "=" .. tostring(get(doc.GameState, arg[i])) end
  print(table.concat(parts, " "))
else
  io.stderr:write("usage: closure.lua make <out> <identity> <path>=<value> ... | show <file> [<path> ...]\n")
  os.exit(2)
end
