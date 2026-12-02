-- The Crossroads local mode, H2 (D068, docs/research/hub-local.md §2, §6):
-- hubState transfer (authority hack/hub_mode.lua -> guest client/hub_local.lua),
-- snap2 room.mode, the gate's local policy and the mode switch. One test per
-- transition; the stock hub load itself is in tests/hub_stock.lua.
--   texlua tests/hub_local.lua
local env = setmetatable({
  _PLUGIN = { plugins_mod_folder_path = "src" },
  config = {},
  rom = { log = { info = function() end, warning = function() end }, data = {} },
}, { __index = _G })
env._G = env
local modules = {}
function env.import(path)
  if not modules[path] then modules[path] = assert(loadfile("src/" .. path, "t", env))() end
  return modules[path]
end

local Messages = env.import("protocol/messages.lua")
local GraphCodec = env.import("protocol/graph_codec.lua")
local HubLocal = env.import("client/hub_local.lua")
local Gate = env.import("hack/guest_gate.lua")
local HubMode = env.import("hack/hub_mode.lua").methods

local failures, passed = 0, 0
local function test(name, fn)
  local ok, err = pcall(fn)
  if ok then passed = passed + 1; print("ok   " .. name)
  else failures = failures + 1; print("FAIL " .. name .. "\n" .. tostring(err)) end
end
local function eq(actual, expected, label)
  if actual ~= expected then error((label or "assert") .. ": expected " .. tostring(expected) .. ", got " .. tostring(actual), 2) end
end

-- ---- protocol ---------------------------------------------------------------------
test("hubState message: valid parts, bad ids, sizes and extra fields refused", function()
  assert(Messages.validHubState(Messages.hubState(3, 1, 2, "abc")))
  assert(not Messages.validHubState(Messages.hubState(0, 1, 1, "")), "id 0")
  assert(not Messages.validHubState(Messages.hubState(3, 3, 2, "")), "i > n")
  assert(not Messages.validHubState(Messages.hubState(3, 1, Messages.HUB_STATE_PARTS + 1, "")), "too many parts")
  assert(not Messages.validHubState(Messages.hubState(3, 1, 1, string.rep("x", Messages.HUB_STATE_PART + 1))), "part too large")
  local m = Messages.hubState(3, 1, 1, "")
  m.extra = 1
  assert(not Messages.validHubState(m), "extra field")
end)

local function snap2(mode)
  local room = { name = "Hub_Main", inst = 7, exits = false, combat = false, mode = mode }
  return Messages.snap2(10, 1.5, room, {}, {}, { false, false }, nil)
end
test("snap2 room.mode: local accepted, other values refused", function()
  assert(Messages.validSnap2(snap2("local")), "local")
  assert(Messages.validSnap2(snap2(nil)), "absent")
  assert(not Messages.validSnap2(snap2("view")), "view is not a wire value")
end)

-- ---- authority: the state a seat installs -----------------------------------------
local function authority()
  local g = { HubRoomData = { Hub_Main = { Name = "Hub_Main" }, Hub_PreRun = { Name = "Hub_PreRun" } },
    SessionState = { MapLoads = 5 } }
  local shared = { n = 1 }
  g.GameState = { Resources = { MetaCurrency = 12 }, TextLinesRecord = { HecateFirstMeeting = true }, a = shared, b = shared }
  g.CurrentRun = { Hero = { IsDead = true, Traits = {}, ObjectId = 40000 }, CurrentRoom = { Name = "F_Combat05" }, RoomHistory = {} }
  g.CurrentRun.RoomHistory[1] = g.CurrentRun.CurrentRoom
  local game = setmetatable({ session = { slots = { { connected = true }, { connected = true } } } }, { __index = HubMode })
  game.ActiveRoom = function() return g.hubRoom end
  return g, game
end

test("authority: no state outside the hub, entry state before StartDeathLoop, resume after", function()
  local g, game = authority()
  env.rom.game = g
  local parts, why = game:HubStateParts(1)
  assert(parts == nil and why == "not in local mode", tostring(why))
  -- The hub load: the retail StartDeathLoop runs after the entry is captured.
  g.hubRoom = g.HubRoomData.Hub_Main
  g.CurrentHubRoom = nil
  local ran = false
  game:ObserveDeathLoop(function()
    ran = true
    g.GameState.BiomeVisits = { Hub = 1 } -- the retail StartDeathLoop's record
    g.CurrentHubRoom = g.HubRoomData.Hub_Main
  end, g.HubRoomData.Hub_Main, {})
  assert(ran, "retail StartDeathLoop ran")
  eq(game:HubMode(), "local", "mode")
  assert(game:HubStateDue(1, 1), "due for seat 1")
  parts = assert(game:HubStateParts(1))
  game:HubStateSent(1, 1)
  assert(not game:HubStateDue(1, 1), "sent once per load and connection")
  assert(game:HubStateDue(1, 2), "due again on a new connection")
  assert(game:HubStateDue(2, 1), "seat 2 not yet sent")
  local st = HubLocal.new()
  for i = #parts, 1, -1 do assert(HubLocal.part(st, parts[i]), "part " .. i) end
  local ready = assert(st.ready, "assembled")
  eq(ready.head.kind, "entry", "kind")
  eq(ready.head.map, "Hub_Main", "map")
  eq(ready.head.current, nil, "no hub room before StartDeathLoop: the guest runs it too")
  eq(ready.value.GameState.BiomeVisits, nil, "entry state has no StartDeathLoop record yet")
  eq(ready.value.GameState.a, ready.value.GameState.b, "shared tables stay shared")
  eq(ready.value.CurrentRun.RoomHistory[1], ready.value.CurrentRun.CurrentRoom, "references kept")
  -- A later load of the same hub (after a sync point, a reconnect): the current state, as after a hub door.
  g.SessionState.MapLoads = 6
  parts = assert(game:HubStateParts(2))
  st = HubLocal.new()
  for _, p in ipairs(parts) do HubLocal.part(st, p) end
  eq(st.ready.head.kind, "resume", "kind")
  eq(st.ready.head.current, "Hub_Main", "hub session: DeathAreaRoomTransition on the guest")
  eq(st.ready.value.GameState.BiomeVisits.Hub, 1, "current records")
  assert(#game:HubLocalLines()[1] > 0)
end)

test("guest: parts of another id restart, duplicates and broken envelopes refused", function()
  local st = HubLocal.new()
  local text = GraphCodec.encode({ map = "Hub_Main", kind = "entry" }) .. "\0" .. GraphCodec.encode({ GameState = {}, CurrentRun = {} })
  local half = math.floor(#text / 2)
  assert(HubLocal.part(st, Messages.hubState(1, 1, 2, text:sub(1, half))))
  assert(not HubLocal.part(st, Messages.hubState(1, 1, 2, text:sub(1, half))), "duplicate part")
  assert(HubLocal.part(st, Messages.hubState(2, 1, 2, text:sub(1, half))), "a new id restarts")
  assert(HubLocal.part(st, Messages.hubState(2, 2, 2, text:sub(half + 1))))
  eq(st.ready.id, 2, "id 2 assembled")
  eq(HubLocal.part(st, Messages.hubState(3, 1, 1, "garbage")), nil, "no envelope: counted, not a protocol error")
  eq(HubLocal.part(st, { t = "hubState", id = 0 }), false, "malformed message: a protocol error")
  eq(st.errors, 1, "counted")
end)

-- ---- guest gate: local policy -------------------------------------------------------
local function fakeGame()
  local g = { SessionState = { BlockSpawns = false, BlockHeroDeath = false }, calls = {} }
  for _, name in ipairs({ "UseNPC", "UseWeaponKit", "LoadMap", "StartDeathLoop", "DeathAreaRoomTransition", "SetupObstacle",
    "RequestSave", "InvalidateCheckpoint", "UnlockAchievement", "SetRichPresence", "UseEscapeDoor", "UseDreamRunDoor",
    "SetConfigOption", "SpawnObstacle", "CheckQuestStatus", "Kill" }) do
    g[name] = function(args) g.calls[#g.calls + 1] = name; return name == "SpawnObstacle" and 99 or true end
  end
  g.SetPlayerInvulnerable = function() end
  g.thread = function(fn, ...) return fn(...) end
  return g
end

test("gate: puppet mode refuses, local mode passes all but persist/platform/sync entries", function()
  local g = fakeGame()
  local st = Gate.new()
  Gate.install(st, g, "test")
  g.SessionState.BlockSpawns, g.SessionState.BlockHeroDeath = true, true
  st.sessionSaved = { table = g.SessionState, BlockSpawns = false, BlockHeroDeath = false }
  g.UseNPC({})
  eq(#g.calls, 0, "puppet mode: UseNPC refused")
  Gate.setMode(st, g, "local")
  eq(g.SessionState.BlockSpawns, false, "spawn flag given back")
  eq(g.SessionState.BlockHeroDeath, false, "hero death flag given back")
  for _, name in ipairs({ "UseNPC", "UseWeaponKit", "StartDeathLoop", "DeathAreaRoomTransition", "SetupObstacle", "CheckQuestStatus", "Kill" }) do
    g.calls = {}
    g[name]({})
    eq(g.calls[1], name, name .. " passes in local mode")
  end
  g.calls = {}
  g.LoadMap({ Name = "Hub_PreRun" })
  eq(g.calls[1], "LoadMap", "a local hub door's LoadMap passes")
  for _, name in ipairs({ "RequestSave", "InvalidateCheckpoint", "UnlockAchievement", "SetRichPresence", "UseEscapeDoor", "UseDreamRunDoor" }) do
    g.calls = {}
    g[name]({})
    eq(#g.calls, 0, name .. " stays refused in local mode")
  end
  g.calls = {}
  g.SetConfigOption({ Name = "EasyModeIncremented", Value = true })
  eq(#g.calls, 0, "a persistent config option stays refused")
  g.SetConfigOption({ Name = "FlipMapThings", Value = false })
  eq(g.calls[1], "SetConfigOption", "a runtime option passes")
  g.calls = {}
  local args = { Name = "Melinoe", H2TView = true }
  eq(g.SpawnObstacle(args), 99, "a spawn passes")
  eq(args.H2TView, nil, "the view mark is stripped")
  Gate.setMode(st, g, "view")
  g.calls = {}
  g.UseNPC({})
  eq(#g.calls, 0, "back in puppet mode: refused again")
  eq(st.modes["local"], 1, "local count")
  eq(st.modes.view, 1, "view count")
end)

-- ---- guest: the mode switch ---------------------------------------------------------
test("guest: install on a local room, leave when the room is no longer local", function()
  local g = fakeGame()
  g.HubRoomData = { Hub_Main = { Name = "Hub_Main" } }
  local gs = Gate.new()
  Gate.install(gs, g, "test")
  local view = { snaps = {} }
  local st = HubLocal.new()
  local text = GraphCodec.encode({ map = "Hub_Main", kind = "resume", current = "Hub_Main" }) .. "\0"
    .. GraphCodec.encode({ GameState = { x = 1 }, CurrentRun = { Hero = { IsDead = true } } })
  assert(HubLocal.part(st, Messages.hubState(4, 1, 1, text)))
  -- A ready state alone does not switch: the room must be marked local.
  view.snaps[1] = { room = { name = "Hub_Main", inst = 3 } }
  eq(HubLocal.frame(st, view, g, Gate, gs), false, "not local yet")
  view.snaps[2] = { room = { name = "Hub_Main", inst = 3, mode = "local" } }
  g.calls = {}
  eq(HubLocal.frame(st, view, g, Gate, gs), true, "local")
  eq(gs.mode, "local", "gate local")
  eq(g.GameState.x, 1, "GameState installed")
  eq(g.CurrentRun.Hero.IsDead, true, "the hub hero")
  eq(g.CurrentHubRoom, g.HubRoomData.Hub_Main, "hub session")
  eq(g.calls[1], "LoadMap", "the retail LoadMap of the hub")
  eq(st.installedId, 4, "installed")
  g.calls = {}
  eq(HubLocal.frame(st, view, g, Gate, gs), true, "stays local, no second install")
  eq(#g.calls, 0, "no second load")
  view.snaps[3] = { room = { name = "Hub_PreRun", inst = 4 } }
  eq(HubLocal.frame(st, view, g, Gate, gs), false, "left")
  eq(gs.mode, "view", "gate back to default deny")
  eq(st.leaves, 1, "counted")
  local lines = {}
  HubLocal.lines(st, g, lines)
  assert(lines[1]:match("^hubLocal mode=view "), lines[1])
end)

print(("hub_local: %d passed, %d failed"):format(passed, failures))
os.exit(failures == 0 and 0 or 1)
