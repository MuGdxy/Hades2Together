---@meta _
-- Set up the mod before the game scripts load, without waiting for ModUtil.

---@diagnostic disable-next-line: undefined-global
local mods = rom.mods

---@module 'LuaENVY-ENVY-auto'
mods['LuaENVY-ENVY'].auto()
---@diagnostic disable: lowercase-global

-- The loader runs this file again in the same environment after clearing
-- loader-owned callbacks. Keep the reload coordinator in ENVY's private table.
if not reloadRuntime then
  rom = rom
  _PLUGIN = _PLUGIN
  game = rom.game
  import_as_fallback(game)
  config = import("config.lua")
  public.config = config
  reloadRuntime = import("reload.lua")
else
  -- A reload rereads the configurable durations (the rest of config, such as
  -- role and ports, stays as the process started).
  local ok, fresh = pcall(import, "config.lua")
  if ok and type(fresh) == "table" then
    for _, key in ipairs({ "exitVoteSeconds", "roomSyncTimeout", "followTimeout", "presenceSuspectSeconds", "presenceOfflineSeconds", "diagnostics", "scale" }) do
      config[key] = fresh[key]
    end
  end
end

reloadRuntime.load()
