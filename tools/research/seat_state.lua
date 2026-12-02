-- The personal / world partition table against the installed retail scripts
-- (perseat, D058/D070/D071; src/gameplay/seat_state.lua).
--
--   luatex --luaonly tools/research/seat_state.lua <Content/Scripts> [<out.tsv>] [--check]
--
-- Scans every script (Debug*/Test* excluded) for GameState top-level keys:
-- code `GameState.X` and data requirement paths {"GameState", "X"}. Each key
-- must have exactly one row in the partition (personal / world / derived);
-- an unclassified key fails. The retail site of a key is its first
-- assignment (`GameState.X =` or `GameState.X[...] =`), else its first use.
-- Writes tools/research/seat_state.tsv (graphview input): table, key, part,
-- merge, of, where, why. --check: exit 1 when the file on disk differs.
local scripts = assert(arg[1], "usage: seat_state.lua <Content/Scripts> [out.tsv] [--check]")
local out, check = "tools/research/seat_state.tsv", false
for i = 2, #arg do
  if arg[i] == "--check" then check = true else out = arg[i] end
end
local S = dofile("src/gameplay/seat_state.lua")
do
  -- Main story lines (dialog task) when its generated list is present.
  local f = io.open("src/gameplay/mainline_choices.lua", "rb")
  if f then f:close(); S.loadMainline(dofile("src/gameplay/mainline_choices.lua")) end
end

local files = {}
local pipe = assert(io.popen('dir /b "' .. scripts:gsub("/", "\\") .. '\\*.lua"'))
for name in pipe:lines() do
  name = name:gsub("%s+$", "")
  if not name:match("^Debug") and not name:match("^Test") then files[#files + 1] = name end
end
pipe:close()
table.sort(files)

local found = { GameState = {}, CurrentRun = {} } -- key -> { write = site, use = site }
local function note(root, key, site, isWrite)
  local e = found[root][key] or {}
  found[root][key] = e
  if isWrite and not e.write then e.write = site end
  if not e.use then e.use = site end
end
for _, name in ipairs(files) do
  local f = assert(io.open(scripts .. "/" .. name, "rb"))
  local n = 0
  for line in f:lines() do
    n = n + 1
    local code = line:gsub("%-%-.*$", "")
    local site = name .. ":" .. n
    for _, root in ipairs({ "GameState", "CurrentRun" }) do
      for key, rest in code:gmatch(root .. "%.(%u[%w_]*)(.?.?.?.?)") do
        local isWrite = code:match(root .. "%." .. key .. "%s*=[^=]") ~= nil
          or code:match("^%s*" .. root .. "%." .. key .. "%[[^%]]+%]%s*=[^=]") ~= nil
        note(root, key, site, isWrite)
      end
      for key in code:gmatch('"' .. root .. '",%s*"(%u[%w_]*)"') do note(root, key, site, false) end
    end
  end
  f:close()
end

local missing, stale = {}, {}
for key in pairs(found.GameState) do
  if not S.GAME[key] then missing[#missing + 1] = key end
end
for key in pairs(S.GAME) do
  if not found.GameState[key] then stale[#stale + 1] = key end
end
table.sort(missing)
table.sort(stale)

local sites = {}
for root, keys in pairs(found) do
  for key, e in pairs(keys) do sites[root .. "." .. key] = e.write or e.use end
end
local lines = { "table\tkey\tpart\tmerge\tof\twhere\twhy\treach\tlayer" }
local counts = { personal = 0, world = 0, derived = 0 }
for _, row in ipairs(S.rows(sites)) do
  lines[#lines + 1] = table.concat({ row.table, row.key, row.part, row.merge, row.of, row.where, row.why, row.reach, row.layer }, "\t")
  if row.key == "*" and row.table:match("^GameState%.") and counts[row.part] then counts[row.part] = counts[row.part] + 1 end
end
local text = table.concat(lines, "\n") .. "\n"

local nKeys = 0
for _ in pairs(found.GameState) do nKeys = nKeys + 1 end
print(("seatState scripts=%d gameStateKeys=%d rows=%d personal=%d world=%d derived=%d unclassified=%d stale=%d"):format(
  #files, nKeys, #S.ORDER.GameState, counts.personal, counts.world, counts.derived, #missing, #stale))
if #missing > 0 then print("unclassified: " .. table.concat(missing, " ")) end
if #stale > 0 then print("rows without a retail use: " .. table.concat(stale, " ")) end
-- The world split of WeaponsUnlocked moves exactly SeatState.TOOLS: every
-- tool item of the retail weapon shop must be listed (D058-5).
local toolsMissing = {}
do
  local f = io.open(scripts .. "/WeaponShopData.lua", "rb")
  for line in (f and f:read("*a") or ""):gmatch("[^\n]+") do
    local name = line:match("^\t(Tool%u[%w]*) =%s*$")
    if name and not S.TOOL_SET[name] then toolsMissing[#toolsMissing + 1] = name end
  end
  if f then f:close() end
end
if #toolsMissing > 0 then print("tools missing from SeatState.TOOLS: " .. table.concat(toolsMissing, " ")) end
local ok = #missing == 0 and #stale == 0 and #toolsMissing == 0

if check then
  local f = io.open(out, "rb")
  local disk = f and f:read("*a") or ""
  if f then f:close() end
  if disk:gsub("\r", "") ~= text then print("CHECK " .. out .. " differs from the scan; rerun without --check"); ok = false
  else print("CHECK " .. out .. " up to date") end
else
  local f = assert(io.open(out, "wb"))
  f:write(text)
  f:close()
  print("wrote " .. out)
end
os.exit(ok and 0 or 1)
