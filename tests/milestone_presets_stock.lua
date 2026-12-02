-- Every name the milestone presets write (text lines, encounters, rooms, enemies,
-- world upgrades, loot) is defined in the installed stock scripts, so a typo
-- in a preset cannot silently describe a state the game never reaches.
--   texlua tests/milestone_presets_stock.lua <Hades II>/Content/Scripts
local scripts = assert(arg[1], "pass the installed Content/Scripts directory")
local State = assert(loadfile("tools/milestone/state.lua"))()

local function listScripts()
  local ok, lfs = pcall(require, "lfs")
  local files = {}
  if ok and lfs then
    for name in lfs.dir(scripts) do if name:match("%.lua$") then files[#files + 1] = name end end
  else
    local pipe = assert(io.popen('dir /b "' .. scripts:gsub("/", "\\") .. '\\*.lua"'))
    for name in pipe:lines() do files[#files + 1] = name end
    pipe:close()
  end
  table.sort(files)
  return files
end

-- Names defined as table keys ("Name =" at the start of a line).
local defined = {}
for _, file in ipairs(listScripts()) do
  local f = assert(io.open(scripts .. "/" .. file, "rb"))
  local text = f:read("*a")
  f:close()
  for name in text:gmatch("\n[ \t]*([%a_][%w_]*)[ \t]*=") do defined[name] = true end
end
assert(defined.ApolloFirstPickUp and defined.BossChronos01, "stock scripts parsed")

local NAMED = { TextLinesRecord = true, EncountersOccurredCache = true, EncountersCompletedCache = true, RoomsEntered = true,
  RoomCountCache = true, EnemyKills = true, WorldUpgrades = true, WorldUpgradesAdded = true, WorldUpgradesViewed = true,
  WorldUpgradesRevealed = true, UseRecord = true, LastBossHealthBarRecord = true, QuestsViewed = true, Resources = true }

local function read(name)
  local f = io.open("tools/milestone/presets/" .. name .. ".lua", "rb")
  if not f then return nil end
  local text = f:read("*a"); f:close(); return text
end

local presets, checked, missing = { "P0", "P1-pre", "P1", "P2a", "P2" }, 0, {}
for _, preset in ipairs(presets) do
  local chain = assert(State.loadPreset(read, preset))
  for _, w in ipairs(chain.writes) do
    -- The family is the table right above the name (also inside RunHistory entries).
    for i = 1, #w.keys - 1 do
      if NAMED[w.keys[i]] and type(w.keys[i + 1]) == "string" then
        local name = w.keys[i + 1]
        checked = checked + 1
        if not defined[name] then missing[#missing + 1] = preset .. ": " .. w.text end
      end
    end
  end
end
assert(#missing == 0, "names not defined in the stock scripts:\n" .. table.concat(missing, "\n"))
assert(checked > 50, "checked " .. checked)
print(("milestone_presets_stock ok (%d names)"):format(checked))
