-- D040: no instance of this mod writes into the player's real Saved Games
-- (shotiso). The engine resolves its profile root with the Windows known
-- folder Saved Games (SHGetKnownFolderPath, independent of USERPROFILE) and
-- saves every screenshot there, in <Saved Games>\Hades II\Screenshots.
--
-- Trigger (Steam v1.143476, Hades2.pdb public symbols): a stock script error
-- (Main.lua:169 resume -> assert) reaches the engine's assert handler
-- (Program.cpp:966), which calls App::ReportBug; that queues
-- App::RequestScreenshot (RVA 0x64860) and App::CheckBugReport waits for the
-- capture and logs "CheckBugReporter: screenshot was requested. Screenshot
-- marked ready: <Saved Games>\Hades II\Screenshots\Hades II_<n>.png"
-- (App.cpp:717). The only other caller is the TakeScreenshot key
-- (InputHandler::HandleInput). Every engine screenshot file starts in
-- RequestScreenshot (SaveScreenshot only runs for a queued request).
--
-- The guard patches the first byte of App::RequestScreenshot to `ret` through
-- the loader's own memory API (rom.memory, a VirtualProtect'ed byte patch),
-- after checking the pinned bytes of the function and of both call sites. A
-- refused request leaves nothing queued: CheckBugReport does not wait and
-- logs "CheckBugReporter: screenshot was requested, but no screenshot was
-- captured." (App.cpp:721), the engine's own count of refusals; the rest of
-- the bug report path is unchanged. Any other game build: nothing is patched
-- and the state says why (the trio run guard still compares the real folder).
--
-- The loader restores a patch when its Lua object is collected, so the
-- caller keeps the returned state (src/reload.lua, which no hot reload
-- replaces) for the life of the process.
--
-- D103 audit vs Loader SHGetKnownFolderPath redirect (native/host-input/):
--   native/host-input/loader.patch:35-46 & known-folder-redirect.hpp:91-98 only
--   hook SHELL32!SHGetKnownFolderPath(FOLDERID_SavedGames) when the opt-in
--   H2T_SAVED_GAMES_DIR environment variable is set to an absolute path (trio /
--   isolated test launches). Standard user Steam/Thunderstore launches leave
--   H2T_SAVED_GAMES_DIR unset (status="unset", hooked=false), so this byte
--   patch remains required to guarantee D040 zero-write to real Saved Games on
--   unredirected Steam v1.143476 processes.
local ShotGuard = {}

ShotGuard.TARGET = 0x64860 -- sgg::App::RequestScreenshot
-- Its first 16 bytes: mov [rsp+8],rbx; mov [rsp+10h],rsi; mov [rsp+18h],rdi; mov [rsp+20h],r14 (prefix).
ShotGuard.PROLOGUE = { 0x48, 0x89, 0x5c, 0x24, 0x08, 0x48, 0x89, 0x74, 0x24, 0x10, 0x48, 0x89, 0x7c, 0x24, 0x18, 0x4c }
-- call RequestScreenshot: App::ReportBug+0x4ac and InputHandler::HandleInput+0x92.
ShotGuard.CALLERS = { 0x645ec, 0x136d42 }
ShotGuard.RET = 0xc3

local function rel32(base, at)
  local value = 0
  for i = 4, 1, -1 do value = value * 256 + base:add(at + i):get_byte() end
  if value >= 0x80000000 then value = value - 0x100000000 end
  return value
end

-- The pinned build, or nil and the first mismatch.
local function pinned(base)
  for i, byte in ipairs(ShotGuard.PROLOGUE) do
    local actual = base:add(ShotGuard.TARGET + i - 1):get_byte()
    if i == 1 and actual == ShotGuard.RET then return "patched" end
    if actual ~= byte then return nil, ("prologue+%d=0x%02x"):format(i - 1, actual) end
  end
  for _, at in ipairs(ShotGuard.CALLERS) do
    if base:add(at):get_byte() ~= 0xe8 or at + 5 + rel32(base, at) ~= ShotGuard.TARGET then
      return nil, ("caller 0x%x"):format(at)
    end
  end
  return "stock"
end

-- memory: rom.memory (nil offline). Returns the resident state:
-- { armed = bool, reason = text, patch = <loader patch object> }.
function ShotGuard.arm(memory)
  local state = { armed = false, target = ShotGuard.TARGET }
  if type(memory) ~= "table" and type(memory) ~= "userdata" or not memory.get_module_base_address then
    state.reason = "no rom.memory"
    return state
  end
  local ok, err = pcall(function()
    local base = memory.get_module_base_address()
    if not base or base:is_null() then state.reason = "no main module"; return end
    local found, mismatch = pinned(base)
    if found == "patched" then
      -- Already `ret` (a patch this process holds elsewhere): never patch twice.
      state.armed, state.reason = true, "already patched"
      return
    end
    if not found then state.reason = "unpinned build: " .. mismatch; return end
    local patch = base:add(ShotGuard.TARGET):patch_byte(ShotGuard.RET)
    patch:apply()
    state.patch = patch
    if base:add(ShotGuard.TARGET):get_byte() == ShotGuard.RET then
      state.armed, state.reason = true, "patched"
    else
      state.reason = "patch did not apply"
    end
  end)
  if not ok then state.reason = "error: " .. tostring(err):gsub("[%z\1-\31\127]", " ") end
  return state
end

-- One status token: armed:<reason> or off:<reason> (no spaces).
function ShotGuard.describe(state)
  if type(state) ~= "table" then return "none" end
  local text = ((state.armed and "armed:" or "off:") .. tostring(state.reason or "?")):gsub("%s+", "_")
  return text
end

-- D040 loader-level SHGetKnownFolderPath(FOLDERID_SavedGames) redirect status line.
function ShotGuard.savedGamesLine(data)
  if type(data) ~= "table" or type(data.h2t_saved_games_redirect) ~= "function" then
    return "savedGamesRedirect active=false hooked=false status=unavailable hits=0 passthrough=0 path=none"
  end
  local ok, info = pcall(data.h2t_saved_games_redirect)
  if not ok or type(info) ~= "table" then
    return "savedGamesRedirect active=false hooked=false status=error hits=0 passthrough=0 path=none"
  end
  local path = type(info.path) == "string" and info.path ~= "" and info.path:gsub("%s", "_") or "none"
  return ("savedGamesRedirect active=%s hooked=%s status=%s hits=%d passthrough=%d path=%s"):format(
    tostring(info.active == true), tostring(info.hooked == true),
    tostring(info.status or "unknown"):gsub("%s+", "_"),
    tonumber(info.hits) or 0, tonumber(info.passthrough) or 0, path)
end

return ShotGuard
