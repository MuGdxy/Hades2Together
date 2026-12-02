-- Offline negative controls for the gatefix review. From repo root:
-- luatex --luaonly tests/challenge_guest_gate_recheck.lua [Content/Scripts]
--
-- D040 (lead decision after this review): the guest must run the stock local
-- hero for prediction, and stock code writes in-memory GameState on many
-- paths (a shot, the codex). The acceptance invariants are now zero
-- persistence, zero platform side effects, only whitelisted messages to the
-- authority and display only from the authority. The R1, R4, R5 and R10
-- probes are rewritten to those invariants (each block says why); R2, R3 and
-- R6-R9 keep their original expectation.
local scripts = arg[1] or "C:/Program Files (x86)/Steam/steamapps/common/Hades II/Content/Scripts"
local modules = {}
local function importModule(path)
  if not modules[path] then
    local env = setmetatable({ import = function(child) return importModule(child) end }, { __index = _G })
    modules[path] = assert(loadfile("src/" .. path, "t", env))()
  end
  return modules[path]
end
local Gate = importModule("hack/guest_gate.lua")
local Client = importModule("client/connection.lua")
local Puppet = importModule("hack/puppet.lua")
local View = importModule("client/view.lua")
local failures = 0
local function check(label, actual, expected)
  local ok = actual == expected
  print(("%s %s expected=%s actual=%s"):format(ok and "PASS" or "FAIL", label, tostring(expected), tostring(actual)))
  if not ok then failures = failures + 1 end
end
local hero = { ObjectId = 1, Health = 30, InvulnerableFlags = { H2TGuest = true }, WeaponDataOverride = {},
  HeroTraitValuesCache = { OnWeaponFiredFunctions = {} } }
local room = { Name = "F_Combat01" }
local noop = function() end
-- Engine natives as spies: what reached the engine.
local engine = {}
local function spy(name, result)
  return function(args)
    engine[name] = (engine[name] or 0) + 1
    if name == "SetConfigOption" then engine["SetConfigOption:" .. tostring(args and args.Name)] = true end
    return result
  end
end
local nextId = 5000
local g = setmetatable({
  CurrentRun = { Hero = hero, CurrentRoom = room, WeaponsFiredRecord = {} },
  GameState = { WeaponsFiredRecord = {} }, MapState = {},
  StartRoom = noop, RequestSave = noop, UnlockRoomExits = noop, SetupHeroObject = function() error("hero setup failed") end,
  WeaponData = { WeaponStaffSwing = { Name = "WeaponStaffSwing" } },
  CheckPlayerOnFirePowers = noop, CheckDamageOnFire = noop, GetManaCost = function() return 0 end,
  thread = noop, IdExists = function() return true end,
  SaveCheckpoint = spy("SaveCheckpoint"), savebinary = spy("savebinary"), ValidateCheckpoint = spy("ValidateCheckpoint"),
  SaveProfile = spy("SaveProfile"), SetConfigOption = spy("SetConfigOption"),
  UnlockAchievement = spy("UnlockAchievement"), SetRichPresence = spy("SetRichPresence"),
  SendProgressionEvents = spy("SendProgressionEvents"), ClipEvent = spy("ClipEvent"),
  SpawnObstacle = function(args) engine.SpawnObstacle = (engine.SpawnObstacle or 0) + 1; nextId = nextId + 1; return nextId end,
  Destroy = function(args) engine.Destroy = (engine.Destroy or 0) + 1 end,
  SetAlpha = noop, UseableOff = noop, SetThingProperty = noop, AddToGroup = noop,
  ConsumableData = { LobAmmoPack = { Name = "LobAmmoPack" } },
  DeepCopyTable = function(t) local r = {}; for k, v in pairs(t) do r[k] = v end; return r end,
  DecrementTableValue = noop, HeroHasTrait = function() return false end,
  SessionMapState = { LobAmmoInFlight = 1 },
}, { __index = _G })
-- The complete retail WeaponLobAmmoDrop (WeaponLogic.lua), defined before the
-- gate installs as the stock import order does.
do
  local file = assert(io.open(scripts .. "/WeaponLogic.lua", "r"))
  local body = assert(("\n" .. file:read("*a")):match("\n(function WeaponLobAmmoDrop%s*%b().-\nend)%s"))
  file:close()
  assert(load(body, "@WeaponLogic.lua/WeaponLobAmmoDrop", "t", g))()
end
local state = Gate.new()
Gate.install(state, g, "test")
local f = assert(io.open(scripts .. "/CombatLogic.lua", "r"))
local callback = assert(f:read("*a"):match("\nOnWeaponFired{%s*(function%s*%b().-\n\tend)\n}"))
f:close()
local fired = assert(load("return " .. callback, "@CombatLogic.lua/OnWeaponFired", "t", g))()
local baseline = Gate.digest(g)
fired({ name = "WeaponStaffSwing", OwnerTable = hero })
-- R1 rewritten (D040). Was: "one shot: GameState/CurrentRun records = 0".
-- The shot is the stock local hero's own (needed for prediction); its record
-- is an in-memory counter. What must hold: nothing of it reaches a save or
-- the platform, the digest reports the change as a diagnostic, and the lob
-- ammo the stock weapon would drop locally never becomes a visible object.
check("R1 one shot: in-memory record changed (diagnostic, not a failure)", g.GameState.WeaponsFiredRecord.WeaponStaffSwing, 1)
state.hashBaseline = baseline
local shotDiff = table.concat(Gate.audit(state, g), ",")
check("R1 one shot: digest reports the change", shotDiff:find("GameState.WeaponsFiredRecord", 1, true) ~= nil, true)
state.hashBaseline = nil
check("R1 one shot: save natives reached", (engine.SaveCheckpoint or 0) + (engine.savebinary or 0) + (engine.ValidateCheckpoint or 0), 0)
check("R1 one shot: platform natives reached", (engine.UnlockAchievement or 0) + (engine.SetRichPresence or 0)
  + (engine.ClipEvent or 0) + (engine.SendProgressionEvents or 0), 0)
g.WeaponLobAmmoDrop({ LocationX = 10, LocationY = 20, name = "WeaponLob" }, { DropForces = {} })
check("R1 lob ammo drop refused", state.rejected.WeaponLobAmmoDrop, 1)
check("R1 no LobAmmoPack spawned", engine.SpawnObstacle or 0, 0)
-- Safety net: any other stock path spawning a Lua-bound pickup is hidden and destroyed.
local packId = g.SpawnObstacle({ Name = "LobAmmoPack", Group = "Standing", AttachedTable = {} })
check("R1 local gameplay spawn hidden and destroyed", state.spawns.hidden == 1 and engine.Destroy == 1
  and state.localSpawned[packId] == nil, true)
local viewId = g.SpawnObstacle({ Name = "LobAmmoPack", Group = "Standing", H2TView = true })
check("R1 view puppet spawn passes", state.spawns.view == 1 and state.localSpawned[viewId] == nil and engine.Destroy == 1, true)
g.StartRoom(g.CurrentRun, room)
assert(state.failures.SetupHeroObject:find("hero setup failed", 1, true))
local sent
local client = { playerId = 2, view = {}, socket = { gettime = os.clock }, sendRoomReady = function(_, inst) sent = inst; return true end }
client.loadedRoom = { inst = 1, name = room.Name, g = g }
Client.checkRoomReady(client)
check("ready after hero setup error", sent, nil)
-- The second case starts from a genuinely ready old instance.
state.failures.SetupHeroObject = nil
g.SetupHeroObject = noop
g.StartRoom(g.CurrentRun, room)
client.roomReadyInst, sent = 1, nil
client.loadedRoom = { inst = 2, name = room.Name, g = g }
Client.checkRoomReady(client)
check("second instance acknowledged with first room marker", sent, nil)

-- R5 rewritten (D040). Was: "audit sees loss of HP, death or unlocking".
-- The digest is a diagnostic now; the local hero host and the follow record
-- stay listed exceptions (they change on every map load). HP, death and exit
-- state that a guest presents come from the authority (hud, obj records).
-- What must hold: whatever the local copy does with them reaches no save and
-- no platform entry. The stock paths that would persist them (KillHero ->
-- RequestSave, UnlockRoomExits -> RequestSave/ValidateCheckpoint) are refused.
state.hashBaseline = Gate.digest(g)
hero.Health = 0
hero.IsDead = true
room.ExitsUnlocked = true
g.RequestSave()
g.UnlockRoomExits(g.CurrentRun, room)
check("R5 local HP/death/exits: save requests refused", state.rejected.RequestSave == 1 and state.rejected.UnlockRoomExits == 1, true)
check("R5 local HP/death/exits: save natives reached", (engine.SaveCheckpoint or 0) + (engine.savebinary or 0), 0)
local statusLines = {}
Gate.lines(state, g, statusLines)
local statusText = table.concat(statusLines, "\n")
check("R5 digest marked diagnostic", statusText:find("role=diagnostic", 1, true) ~= nil, true)
check("R5 gatePersist line counts the attempt", statusText:match("gatePersist [^\n]* total=(%d+)"), "1")

-- R4 rewritten (D040). Was (report only): the first-room baseline accepts
-- DoPatches' progress writes. The in-memory migration is a diagnostic; its
-- one config write (PatchLogic.lua:373 EasyModeIncremented) must not reach the
-- engine, before or after the baseline. Presentation options still pass.
g.SetConfigOption({ Name = "EasyModeIncremented", Value = true })
g.SetConfigOption({ Name = "FullscreenEffectGroup", Value = "Vignette" })
check("R4 EasyModeIncremented refused", engine["SetConfigOption:EasyModeIncremented"], nil)
check("R4 FullscreenEffectGroup passes", engine["SetConfigOption:FullscreenEffectGroup"], true)
check("R4 refused config counted", state.configRefused.EasyModeIncremented, 1)
-- Menu navigation resets of the stock GamepadNavigationDefaults (found live).
g.GamepadNavigationDefaults = { "FreeFormSelecSearchFromId", "TooltipHideDelay" }
g.SetConfigOption({ Name = "FreeFormSelecSearchFromId", Value = 0 })
g.SetConfigOption({ Name = "TooltipHideDelay", Value = 0 })
check("R4 GamepadNavigationDefaults pass", engine["SetConfigOption:FreeFormSelecSearchFromId"] == true
  and engine["SetConfigOption:TooltipHideDelay"] == true, true)
check("R4 ShowGameplayTimer (player setting) refused", (function()
  g.SetConfigOption({ Name = "ShowGameplayTimer", Value = false })
  return engine["SetConfigOption:ShowGameplayTimer"]
end)(), nil)

-- R10 rewritten (D040). Was (report only): opening the codex writes
-- GameState.CodexEntriesViewed. That write is in memory; the requirement is
-- that the codex path calls no save or platform entry itself. Evidence: the
-- retail codex scripts name none of Gate.PERSIST or Gate.PLATFORM.
do
  local named = {}
  for _, file in ipairs({ "CodexLogic.lua", "CodexPresentation.lua" }) do
    local handle = io.open(scripts .. "/" .. file, "r")
    local text = handle and handle:read("*a") or ""
    if handle then handle:close() end
    for _, list in ipairs({ Gate.PERSIST, Gate.PLATFORM, { "RequestSave" } }) do
      for _, name in ipairs(list) do
        if text:find("%f[%w_]" .. name .. "%s*[%({]") then named[#named + 1] = file .. ":" .. name end
      end
    end
  end
  check("R10 codex scripts call no save or platform entry", table.concat(named, ","), "")
end

local plate = { label = { id = 14, text = "Previous", attachedTo = 12 }, id = 12 }
Puppet.label(Puppet.new(), g, plate, nil)
check("absent name cleared", plate.label == nil, true)

-- A coroutine or another installed observer may retain a callable.
local captured = g.RequestSave
Gate.uninstall(state, g)
check("retained wrapper callable after uninstall", pcall(captured), true)
-- Schema of Gate.new at a345142, before the first follow.
local previous = { installed = false, originals = {}, wrappers = {}, rejected = {}, stock = {},
  seq = 0, startRoom = 0, steps = {}, failures = {}, log = {} }
g.RoomData = { B = { Name = "B" } }
g.LoadMap = noop
Gate.install(previous, g, "hot reload")
local before = g.CurrentRun.CurrentRoom
local followed, err = pcall(Gate.follow, previous, g, "B")
check("hot reload from previous release follows", followed, true)
if not followed then
  print("Gate.follow error: " .. tostring(err))
  check("failed migrated follow kept original room", g.CurrentRun.CurrentRoom == before, true)
end
-- R6: a native breakable taken over by the view takes no local hit and, once
-- the authority reports it broken, stops nothing and is hidden (engine readback).
do
  local props = { [30] = { StopsUnits = true, StopsProjectiles = true, TriggerOnHit = true, Alpha = 1 } }
  local calls = {}
  local e = setmetatable({
    IdExists = function(args) return props[args.Id] ~= nil end,
    GetName = function() return "Breakable_Chaos" end,
    Activate = noop, UseableOff = noop,
    SetThingProperty = function(args) props[args.DestinationId][args.Property] = args.Value end,
    SetLifeProperty = function(args) props[args.DestinationId][args.Property] = args.Value end,
    SetAlpha = function(args) props[args.Id].Alpha = args.Fraction end,
    GetThingDataValue = function(args) return props[args.Id][args.Property] end,
    GetLifeDataValue = function(args) return props[args.Id][args.Property] end,
    SetAnimation = function(args) calls[#calls + 1] = args.Name end,
    ObstacleData = { Breakable_Chaos = { Name = "Breakable_Chaos", BrokenAnimation = "BreakableBroken" } },
  }, { __index = _G })
  local puppets = Puppet.new()
  local ent = { k = "1:30", c = "obj", id = 30, n = "Breakable_Chaos", sub = "breakable", st = "intact" }
  local p = Puppet.ensure(puppets, e, ent, nil)
  check("R6 native breakable taken over", p and p.native, true)
  check("R6 intact: no local hit settlement (TriggerOnHit off)", props[30].TriggerOnHit, false)
  check("R6 intact: still blocks like the authority's", props[30].StopsUnits, true)
  Puppet.objectState(puppets, e, p, "broken")
  local fields = Puppet.bodyFields(e, p)
  check("R6 broken: readback", fields:match("gStopsUnits=(%S+) gStopsProjectiles=(%S+) gTriggerOnHit=(%S+)") and
    table.concat({ fields:match("gStopsUnits=(%S+) gStopsProjectiles=(%S+) gTriggerOnHit=(%S+)") }, ","), "false,false,false")
  check("R6 broken: hidden", props[30].Alpha, 0)
  -- R7: a clip its stock data does not name never plays on the native object.
  Puppet.anim(puppets, e, p, "SomeAuthorityClip")
  check("R7 unverified clip on native object refused", #calls == 0 and puppets.refused.nativeClip == 1, true)
  Puppet.anim(puppets, e, p, "BreakableBroken")
  check("R7 clip named by its ObstacleData plays", calls[1], "BreakableBroken")
  Puppet.effect(puppets, e, p, { op = "create", name = "Anything" })
  check("R7 fx on native object refused", puppets.refused.nativeFx, 1)
  local own = { k = "1:99", c = "unit", n = "Brawler", id = 31, animCalls = 0, clips = {} }
  Puppet.anim(puppets, e, own, "UnknownClip")
  check("R7 unverified clip on a view puppet plays and is counted", calls[2] == "UnknownClip" and puppets.clipsUnverified == 1, true)
end

local view = View.new()
view.pendingClip = { ["1:7"] = { k = "anim", e = "1:7", clip = "MelinoeRun" } }
View.reset(view)
check("reconnect clears pending clips of old authority", next(view.pendingClip or {}) == nil, true)
os.exit(failures == 0 and 0 or 1)
