---@meta _
-- Set up the mod before the game scripts load, without waiting for ModUtil.

---@diagnostic disable-next-line: undefined-global
local mods = rom.mods

---@module 'LuaENVY-ENVY-auto'
mods['LuaENVY-ENVY'].auto()
---@diagnostic disable: lowercase-global

-- The loader runs this file again in the same environment after clearing
-- loader-owned callbacks. Keep the reload coordinator in ENVY's private table.
-- A hot reload while the plugin files are being replaced would load a half-copied
-- package (the loader reruns this file on the first changed file; e.g. hack/game.lua
-- importing a module not written yet). A sync writes sync.hold (its os.time) first,
-- removes it when every file is in place, and then changes one more file, which
-- reruns this file on the complete package. A hold older than two minutes (a sync
-- that died) is ignored; the first load of the process never waits.
if reloadRuntime then
  local folder = _PLUGIN and _PLUGIN.plugins_mod_folder_path
  local hold = folder and io.open(folder .. "/sync.hold", "rb")
  if hold then
    local since = tonumber((hold:read("*a") or ""):match("%d+"))
    hold:close()
    if since and os.time() - since < 120 then
      rom.log.info("[Hades2Together] Lua reload deferred: plugin sync in progress")
      return
    end
  end
end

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
    for _, key in ipairs({ "exitVoteSeconds", "runClearSeconds", "roomSyncTimeout", "roomSyncIdleSeconds", "cutsceneTimeout", "followTimeout", "presenceSuspectSeconds", "presenceOfflineSeconds", "connectSeconds", "welcomeSeconds", "diagnostics", "scale", "webEnabled", "webBind", "webPort", "authorityPresentation" }) do
      config[key] = fresh[key]
    end
  end
end

reloadRuntime.load()
