-- The story scenes in a guest window (src/client/story_view.lua; M0 G12/G13,
-- docs/story.md §2-3): state -> presentation with a recording stand-in game.
--   lua tests/story_view.lua
local calls = {}
local function rec(name) return function(...) calls[#calls + 1] = { name = name, args = { ... } } end end
local hero = { SubtitleColor = "chronos?" }
local g = setmetatable({
  CurrentRun = { Hero = hero },
  HeroData = { SubtitleColor = "mel", NarrativeFadeInColor = "melFade", AnimOffsetZ = 0 },
  SessionMapState = {},
  ScreenHeight = 1080, ScreenCenterNativeOffsetY = 0,
  RoomData = { EndCredits01 = { EntranceFunctionArgs = { ChariotId = 780625, CameraLockId = 780636 },
    StartUnthreadedEvents = { { FunctionName = "HideGameplayTimers" },
      { FunctionName = "HandleEndingCreditsWrapping", Args = { { Ids = { 11, 12 }, AltMoveSpeed = 7 } } } } } },
  EncounterData = { Story_EndCredits = { UnthreadedEvents = { { FunctionName = "EndingCreditsPresentation",
    Args = { CameraPanId = 780638, CameraZoom = 0.75, ChariotId = 780625 } } } } },
  CreditsData = { PreSongDelay = 0.1, SongDuration = 10, Formats = { F = { SpacingY = 10 } }, ScrollingCredits = {
    { Format = "F", Text = "a", SetScrollSpeed = 10 }, { Format = "F", Text = "b" }, { Format = "F", Text = "c" } } },
}, { __index = function(t, k) local f = rec(k); rawset(t, k, f); return f end })
g.thread = function(f, ...) return f(...) end
g.wait = rec("wait")
local spawned = {}
g.SpawnCredit = function(c) spawned[#spawned + 1] = c.Text end
g.SetupFlashbackPlayerUnitChronos = function() hero.SubtitleColor = "chronos"; calls[#calls + 1] = { name = "SetupFlashbackPlayerUnitChronos" } end

local env = setmetatable({ rom = { game = g } }, { __index = _G })
local modules = {}
function env.import(path)
  if not modules[path] then modules[path] = assert(loadfile("src/" .. path, "t", env))() end
  return modules[path]
end
local StoryView = env.import("client/story_view.lua")
local Camera = env.import("hack/camera.lua")

local passed, failed = 0, 0
local function eq(a, b, what) if a ~= b then error(("%s: expected %s, got %s"):format(what, tostring(b), tostring(a)), 2) end end
local function check(name, fn)
  local ok, err = xpcall(fn, debug.traceback)
  if ok then passed = passed + 1; print("ok   " .. name) else failed = failed + 1; print("FAIL " .. name .. "\n" .. tostring(err)) end
end
local function count(name, filter)
  local n = 0
  for _, c in ipairs(calls) do if c.name == name and (not filter or filter(c.args[1] or {})) then n = n + 1 end end
  return n
end
local function reset() for i = #calls, 1, -1 do calls[i] = nil end end

check("the actor's window dresses its own hero with retail's function; back dresses it again", function()
  local sv = StoryView.new()
  reset()
  StoryView.update(sv, g, { inst = 1, name = "I_ChronosFlashback01", fb = { by = 2, form = "Chronos", ph = "on" } }, 2, 500)
  eq(sv.own.state, "form", "own form"); eq(count("SetupFlashbackPlayerUnitChronos"), 1, "retail dressing once")
  StoryView.update(sv, g, { inst = 1, name = "I_ChronosFlashback01", fb = { by = 2, form = "Chronos", ph = "on" } }, 2, 500)
  eq(count("SetupFlashbackPlayerUnitChronos"), 1, "not again")
  StoryView.update(sv, g, { inst = 1, name = "I_ChronosFlashback01", fb = { by = 2, form = "Chronos", ph = "back" } }, 2, 500)
  eq(sv.own.state, "self", "back"); eq(hero.SubtitleColor, "mel", "hero table back")
  eq(count("SetThingProperty", function(a) return a.Property == "GrannyModel" and a.Value == "Default" end), 1, "model back")
  eq(sv.errors, 0, "no errors")
end)

check("a watcher's window hides its own hero and the actor's puppet wears the form", function()
  local sv = StoryView.new()
  reset()
  local room = { inst = 1, name = "I_ChronosFlashback01", fb = { by = 2, form = "Chronos", ph = "on" } }
  StoryView.update(sv, g, room, 1, 400)
  eq(sv.own.state, "hidden", "hidden"); eq(count("SetAlpha", function(a) return a.Id == 400 and a.Fraction == 0 end), 1, "own alpha 0")
  local actor, watcher = { id = 901, k = "1:1" }, { id = 902, k = "1:2" }
  eq(StoryView.puppet(sv, g, actor, { c = "hero", s = 2, vx = 0, vy = 0 }, room), true, "drawn by the story")
  eq(actor.storyLook, "form", "form"); eq(actor.storyClip, "NPC_Chronos_Enlightened_Hover", "hover")
  eq(count("SetThingProperty", function(a) return a.DestinationId == 901 and a.Value == "Chronos_Mesh" end), 1, "model")
  StoryView.puppet(sv, g, actor, { c = "hero", s = 2, vx = 5, vy = 0 }, room)
  eq(actor.storyClip, "NPC_Chronos_Enlightened_Move", "moving")
  eq(StoryView.puppet(sv, g, watcher, { c = "hero", s = 3 }, room), false, "a hidden puppet keeps its clips")
  eq(watcher.storyLook, "hidden", "other watcher hidden")
  eq(StoryView.camera(sv, room, 1).only, 2, "camera on the actor")
  -- the end: no fb
  room = { inst = 1, name = "I_ChronosFlashback01" }
  StoryView.update(sv, g, room, 1, 400)
  StoryView.puppet(sv, g, actor, { c = "hero", s = 2 }, room)
  StoryView.puppet(sv, g, watcher, { c = "hero", s = 3 }, room)
  eq(sv.own.state, "self", "own back"); eq(count("SetAlpha", function(a) return a.Id == 400 and a.Fraction == 1 end), 1, "own alpha 1")
  eq(actor.storyLook, "self", "actor puppet back"); eq(watcher.storyLook, "self", "watcher shown")
  eq(StoryView.camera(sv, room, 1), nil, "camera free")
  local lines = {}
  StoryView.lines(sv, g, lines, { byKey = { a = actor } })
  eq(lines[1]:match("own=(%S+)"), "self", "readback own"); eq(lines[1]:match("last=(%S+)"), "by:2:Chronos:on", "readback last")
end)

check("credits: the room scene once, the scroll from the entry the authority has not passed, ended locally", function()
  local sv = StoryView.new()
  reset()
  for i = #spawned, 1, -1 do spawned[i] = nil end
  local room = { inst = 7, name = "EndCredits01", cr = { ph = "finale" } }
  StoryView.update(sv, g, room, 1, 400)
  eq(count("HandleEndingCreditsWrapping"), 1, "backdrop"); eq(count("AddInputBlock"), 0, "no local input block")
  eq(sv.credits.local_, "room", "room"); eq(sv.credits.ownHidden, true, "own hidden")
  eq(StoryView.camera(sv, room, 1).hold, "credits", "camera held")
  -- the authority is 1.5 s into the scroll: entry 1 (0 s) has begun, entry 2 (1 s) too, entry 3 (2 s) not
  room = { inst = 7, name = "EndCredits01", cr = { ph = "scroll", el = 1.5, dur = 3 } }
  StoryView.update(sv, g, room, 1, 400)
  eq(table.concat(spawned, ","), "c", "from entry 3"); eq(sv.credits.first, 3, "first"); eq(sv.credits.local_, "ended", "ended")
  eq(count("Move", function(a) return a.Id == 11 and a.Speed == 7 end), 1, "faster backdrop")
  -- the map changes: the last record stays for the readback, the hero shown again
  StoryView.update(sv, g, { inst = 8, name = "Hub_Main" }, 1, 400)
  eq(sv.credits, nil, "left"); eq(sv.creditsLast.local_, "ended", "last kept")
  local lines = {}
  StoryView.lines(sv, g, lines, nil)
  eq(lines[3]:match("local=(%S+)"), "ended", "storyCreditsLast")
end)

check("camera: only/hold directives", function()
  local state = env.import("gameplay/camera.lua").new()
  g.IsInputAllowed = function() return true end
  g.AreScreensActive = function() return false end
  g.GetLocation = function(a) return { X = a.Id, Y = 0 } end
  local snap = { room = { inst = 1 }, ents = { { c = "hero", s = 2, k = "1:1" }, { c = "hero", s = 3, k = "1:2" } } }
  local puppets = { byKey = { ["1:1"] = { id = 901 }, ["1:2"] = { id = 902 } } }
  local plan = Camera.guest(state, g, 400, 1, snap, puppets, "X", 0, { only = 2 })
  eq(plan.seats, "2", "only the actor framed")
  plan = Camera.guest(state, g, 400, 1, snap, puppets, "X", 1, { hold = "credits" })
  eq(plan.hold, "credits", "held for the scene")
end)

print(("story_view: %d passed, %d failed"):format(passed, failed))
os.exit(failed == 0 and 0 or 1)
