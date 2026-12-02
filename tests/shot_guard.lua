-- D040 screenshot guard (src/hack/shot_guard.lua, shotiso): the pinned
-- App::RequestScreenshot of Steam v1.143476 gets `ret` as its first byte
-- through the loader's byte patch; any other build is left alone and says
-- why; the patch object is kept (the loader restores the stock byte when it
-- is collected); a second arm never patches twice. Also the coordinator
-- (src/reload.lua) arms it once per process, before the first load, and
-- publishes it in H2TReload.shotGuard (checked in tests/reload.lua).
local function eq(a, b, what) if a ~= b then error(("%s: expected %s, got %s"):format(what, tostring(b), tostring(a)), 2) end end

local ShotGuard = assert(loadfile("src/hack/shot_guard.lua", "t", setmetatable({}, { __index = _G })))()

-- A fake rom.memory over a sparse byte image of Hades2.exe.
local function fakeMemory(image)
  local patches = {}
  local Pointer = {}
  Pointer.__index = Pointer
  local function at(address) return setmetatable({ address = address }, Pointer) end
  function Pointer:add(offset) return at(self.address + offset) end
  function Pointer:is_null() return false end -- the module base (offsets are RVAs here)
  function Pointer:get_byte() return image[self.address] or 0 end
  function Pointer:patch_byte(value)
    local address, original = self.address, image[self.address]
    local patch = { applied = false }
    function patch:apply() image[address] = value; self.applied = true end
    function patch:restore() image[address] = original; self.applied = false end
    patches[#patches + 1] = patch
    return patch
  end
  return { get_module_base_address = function() return at(0) end }, patches
end

local function stockImage()
  local image = {}
  for i, byte in ipairs(ShotGuard.PROLOGUE) do image[ShotGuard.TARGET + i - 1] = byte end
  for _, call in ipairs(ShotGuard.CALLERS) do
    local rel = ShotGuard.TARGET - (call + 5)
    if rel < 0 then rel = rel + 0x100000000 end
    image[call] = 0xe8
    for i = 1, 4 do image[call + i] = rel % 256; rel = math.floor(rel / 256) end
  end
  return image
end

-- 1. The pinned build: patched to ret, one patch, state holds it.
local image = stockImage()
local memory, patches = fakeMemory(image)
local state = ShotGuard.arm(memory)
eq(state.armed, true, "armed")
eq(state.reason, "patched", "reason")
eq(image[ShotGuard.TARGET], 0xc3, "first byte is ret")
eq(image[ShotGuard.TARGET + 1], ShotGuard.PROLOGUE[2], "only one byte changed")
eq(#patches, 1, "one patch")
eq(state.patch, patches[1], "the state keeps the patch object")
eq(ShotGuard.describe(state), "armed:patched", "describe")

-- 2. Arming again in the same process: recognised, never patched twice.
local again = ShotGuard.arm(memory)
eq(again.armed, true, "second arm armed")
eq(again.reason, "already patched", "second arm reason")
eq(#patches, 1, "no second patch")

-- 3. Restoring the patch (what the loader does when the object is collected) brings the stock byte back.
patches[1]:restore()
eq(image[ShotGuard.TARGET], ShotGuard.PROLOGUE[1], "restore")

-- 4. Another build: a different prologue is left alone.
image = stockImage()
image[ShotGuard.TARGET + 3] = 0x90
memory, patches = fakeMemory(image)
state = ShotGuard.arm(memory)
eq(state.armed, false, "unpinned prologue not armed")
eq(#patches, 0, "unpinned prologue not patched")
eq(ShotGuard.describe(state), "off:unpinned_build:_prologue+3=0x90", "unpinned prologue reason")

-- 5. Another build: a caller no longer calls the target.
image = stockImage()
image[ShotGuard.CALLERS[2] + 1] = (image[ShotGuard.CALLERS[2] + 1] + 1) % 256
memory, patches = fakeMemory(image)
state = ShotGuard.arm(memory)
eq(state.armed, false, "moved caller not armed")
eq(#patches, 0, "moved caller not patched")
eq(state.reason, "unpinned build: caller 0x136d42", "moved caller reason")

-- 6. No loader memory API (offline, another loader): off, nothing raised.
state = ShotGuard.arm(nil)
eq(state.armed, false, "no memory api")
eq(ShotGuard.describe(state), "off:no_rom.memory", "no memory api reason")

-- 7. A failing memory API is reported, not raised.
state = ShotGuard.arm({ get_module_base_address = function() error("boom") end })
eq(state.armed, false, "failing api")
assert(state.reason:find("boom", 1, true), state.reason)

-- 8. Loader SHGetKnownFolderPath(FOLDERID_SavedGames) redirect status line.
eq(ShotGuard.savedGamesLine(nil),
  "savedGamesRedirect active=false hooked=false status=unavailable hits=0 passthrough=0 path=none",
  "absent loader redirect api")
eq(ShotGuard.savedGamesLine({ h2t_saved_games_redirect = function()
  return { active = true, hooked = true, status = "active", hits = 2, passthrough = 5, path = "C:\\Instance Dir\\SavedGames" }
end }),
  "savedGamesRedirect active=true hooked=true status=active hits=2 passthrough=5 path=C:\\Instance_Dir\\SavedGames",
  "active loader redirect api")

print("shot_guard: ok")
