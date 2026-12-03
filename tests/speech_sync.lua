-- PlaySpeech voice/subtitle ev2 sync (D041/D065/D078):
--   1. Messages.validEv2 / Messages.validCue boundaries & codec round-trip
--   2. Authority WorldView capture + D078 subtitle suppression (shallow copy,
--      speechId preserved, UseSubtitles=false / /EmptyCue skipped)
--   3. Guest View replay (puppet id, ownHero id, global nil id, readback,
--      zero GameState.SpeechRecord / CurrentRun.LineHistory writes)
--   4. DialogueView CreateTextBox & PlaySpeechCue non-regression
--
--   luatex --luaonly tests/speech_sync.lua

local function loader(cfg)
  local env = setmetatable({
    _PLUGIN = { plugins_mod_folder_path = "src" },
    config = cfg,
  }, { __index = _G })
  env._G = env
  local modules = {}
  function env.import(path)
    if not modules[path] then modules[path] = assert(loadfile("src/" .. path, "t", env))() end
    return modules[path]
  end
  return env
end

local failures, passed = 0, 0
local function test(name, fn)
  local ok, err = pcall(fn)
  if ok then
    passed = passed + 1
    print("ok   " .. name)
  else
    failures = failures + 1
    print("FAIL " .. name .. "\n" .. tostring(err))
  end
end

local function eq(actual, expected, label)
  if actual ~= expected then
    error((label or "assert") .. ": expected " .. tostring(expected) .. ", got " .. tostring(actual), 2)
  end
end

local function assertTrue(cond, label)
  if not cond then error(label or "assertion failed", 2) end
end

-- ---------------------------------------------------------------- 1. protocol
test("Messages.validEv2 validates speech events and rejects invalid boundaries", function()
  local env = loader()
  local Messages = env.import("protocol/messages.lua")
  local Codec = env.import("protocol/codec.lua")

  -- Valid full speech event
  local full = {
    k = "speech",
    cue = "/VO/Hecate_0042",
    e = "7:2",
    q = "Interrupt",
    sub = true,
    col = { 210, 120, 255, 255 },
  }
  assertTrue(Messages.validEv2(Messages.ev2(10, { full })), "full speech event valid")

  -- Codec round-trip
  local round = Codec.decode(Codec.encode(Messages.ev2(10, { full })))
  assertTrue(Messages.validEv2(round), "round-tripped speech ev2 valid")
  eq(round.list[1].cue, "/VO/Hecate_0042", "cue round-trip")
  eq(round.list[1].e, "7:2", "entity key round-trip")
  eq(round.list[1].q, "Interrupt", "queue round-trip")
  eq(round.list[1].sub, true, "sub round-trip")
  eq(round.list[1].col[1], 210, "col[1] round-trip")

  -- Valid minimal speech event (global, no source entity, no queue/col)
  local minimal = { k = "speech", cue = "/VO/MelinoeField_0001" }
  assertTrue(Messages.validEv2(Messages.ev2(11, { minimal })), "minimal speech event valid")

  -- Valid cue with spaces/hyphens (stock SFX/VO paths)
  assertTrue(Messages.validCue("/VO/Storyteller_0012-A"), "hyphen cue valid")
  assertTrue(Messages.validCue("/SFX/Menu Sounds/GodBoonInteract"), "space cue valid")

  -- Invalid cues (D065: never localized text, must start with '/', no control chars)
  eq(Messages.validEv2(Messages.ev2(12, { { k = "speech", cue = "Hello world" } })), false, "plain text rejected")
  eq(Messages.validEv2(Messages.ev2(12, { { k = "speech", cue = "/VO/中文字幕" } })), false, "localized UTF-8 text rejected")
  eq(Messages.validEv2(Messages.ev2(12, { { k = "speech", cue = "/" } })), false, "single slash rejected")
  eq(Messages.validEv2(Messages.ev2(12, { { k = "speech", cue = "" } })), false, "empty cue rejected")
  eq(Messages.validEv2(Messages.ev2(12, { { k = "speech", cue = "/VO/Bad\nLine" } })), false, "control char rejected")
  eq(Messages.validEv2(Messages.ev2(12, { { k = "speech", cue = "/VO/" .. string.rep("a", 130) } })), false, "overlong cue rejected")

  -- Invalid optional fields
  eq(Messages.validEv2(Messages.ev2(12, { { k = "speech", cue = "/VO/A_1", e = "bad" } })), false, "bad entity key rejected")
  eq(Messages.validEv2(Messages.ev2(12, { { k = "speech", cue = "/VO/A_1", q = "bad queue!" } })), false, "bad queue rejected")
  eq(Messages.validEv2(Messages.ev2(12, { { k = "speech", cue = "/VO/A_1", sub = "yes" } })), false, "non-bool sub rejected")
  eq(Messages.validEv2(Messages.ev2(12, { { k = "speech", cue = "/VO/A_1", col = { 1, 2, 3 } } })), false, "3-element col rejected")
  eq(Messages.validEv2(Messages.ev2(12, { { k = "speech", cue = "/VO/A_1", text = "leak" } })), false, "unknown field rejected")

  -- Top-level Messages.boon and Messages.runClear intact after dedup cleanup
  assertTrue(Messages.validBoon(Messages.boon("1/1/1", "ZeusWeaponBoon")), "boon valid")
  assertTrue(Messages.validRunClearMsg(Messages.runClear("close")), "runClear valid")
end)

-- ---------------------------------------------------------------- 2. authority
local function stockGame()
  local g = { speechCalls = {}, positions = {}, names = {}, triggers = {}, _worldTime = 20 }
  g.MapState = { OfferedExitDoors = {}, ActiveObstacles = {} }
  g.LootObjects, g.ActiveEnemies = {}, {}
  local env = loader()
  local WorldView = env.import("hack/world_view.lua")
  for _, name in ipairs(WorldView.WRAPPED) do
    g[name] = function(...) return name .. ":ok" end
  end
  g.nextSpeechId = 500
  function g.PlaySpeech(args)
    g.nextSpeechId = g.nextSpeechId + 1
    g.speechCalls[#g.speechCalls + 1] = {
      Name = args.Name,
      Id = args.Id,
      Queue = args.Queue,
      UseSubtitles = args.UseSubtitles,
      SubtitleColor = args.SubtitleColor,
      Actor = args.Actor,
      rawArgs = args,
    }
    return g.nextSpeechId
  end
  function g.GetLocation(args)
    local p = g.positions[args.Id]
    return p and { X = p[1], Y = p[2] }
  end
  function g.IdExists(args) return g.positions[args.Id] ~= nil end
  function g.GetName(args) return g.names[args.Id] end
  function g.OnProjectileCreation(h) g.triggers.created = h[1] end
  function g.OnProjectileDeath(h) g.triggers.ended = h[1] end
  return g
end

test("Authority WorldView captures PlaySpeech, suppresses subtitles when authorityPresentation=false, and preserves speechId", function()
  local cfg = { authorityPresentation = false }
  local env = loader(cfg)
  local WorldView = env.import("hack/world_view.lua")
  local Session = env.import("protocol/session.lua")
  local g = stockGame()
  local game = { session = Session.new("serve", 2) }
  function game:SeatHero() return nil end

  -- Snapshot establishes room inst=5 and tracks hero (101) and enemy (202)
  local actors = {
    room = { id = 5, name = "F_Boss01", exitsUnlocked = false },
    heroes = { { id = 101, kind = "_PlayerUnit", x = 100, y = 200, hp = 50, maxHp = 50, alive = true, playerId = 1, facing = 0 } },
    enemies = { { id = 202, kind = "Hecate", x = 400, y = 300, hp = 1000, maxHp = 1000, alive = true, facing = 180 } },
  }
  local snap = WorldView.snapshot(game, g, actors, 1, 2, { 0, 0 })
  local hecateKey
  for _, ent in ipairs(snap.ents) do
    if ent.id == 202 then hecateKey = ent.k end
  end
  assertTrue(hecateKey ~= nil, "hecate entity key assigned")

  -- 1. Tracked unit speech with UseSubtitles=true -> captured + authority suppressed
  local callerArgs = {
    Name = "/VO/Hecate_0001",
    Id = 202,
    Queue = "Interrupt",
    UseSubtitles = true,
    SubtitleColor = { 200, 100, 255, 255 },
    Actor = "Hecate",
  }
  local sid = g.PlaySpeech(callerArgs)
  eq(sid, 501, "speechId preserved from underlying PlaySpeech")
  eq(callerArgs.UseSubtitles, true, "caller args table not mutated")
  eq(#g.speechCalls, 1, "underlying PlaySpeech called once")
  eq(g.speechCalls[1].UseSubtitles, false, "authority passed UseSubtitles=false under D078")
  eq(g.speechCalls[1].Name, "/VO/Hecate_0001", "underlying cue preserved")
  eq(g.speechCalls[1].Id, 202, "underlying source id preserved")
  eq(g.speechCalls[1].Actor, "Hecate", "underlying Actor preserved")

  -- 2. Untracked id -> e is nil, still captured
  local sid2 = g.PlaySpeech({ Name = "/VO/Storyteller_0001", Id = 99999, UseSubtitles = true })
  eq(sid2, 502, "second speechId preserved")

  -- 3. DisplayTextLine style UseSubtitles=false -> NOT captured, NOT counted as suppressed
  local sid3 = g.PlaySpeech({ Name = "/VO/Hecate_0099", Queue = "Interrupt", UseSubtitles = false })
  eq(sid3, 503, "UseSubtitles=false speechId preserved")
  eq(g.speechCalls[3].UseSubtitles, false, "UseSubtitles=false passed through")

  -- 4. /EmptyCue -> NOT captured
  g.PlaySpeech({ Name = "/EmptyCue", UseSubtitles = true })

  -- Drain ev2 and verify
  local evMsgs = WorldView.drain(game)
  eq(#evMsgs, 1, "one ev2 batch drained")
  eq(#evMsgs[1].list, 2, "exactly 2 speech events captured (UseSubtitles=false and /EmptyCue skipped)")
  local e1, e2 = evMsgs[1].list[1], evMsgs[1].list[2]
  eq(e1.k, "speech", "e1 kind")
  eq(e1.cue, "/VO/Hecate_0001", "e1 cue")
  eq(e1.e, hecateKey, "e1 tracked entity key")
  eq(e1.q, "Interrupt", "e1 queue")
  eq(e1.sub, true, "e1 sub")
  eq(e1.col[1], 200, "e1 col[1]")
  eq(e1.col[4], 255, "e1 col[4]")

  eq(e2.k, "speech", "e2 kind")
  eq(e2.cue, "/VO/Storyteller_0001", "e2 cue")
  eq(e2.e, nil, "e2 untracked id -> nil entity key")
  eq(e2.sub, true, "e2 sub")

  -- Status line readback
  local line = WorldView.speechLine(game.worldView)
  assertTrue(line:find("events=2", 1, true) ~= nil, "speechLine events=2: " .. line)
  assertTrue(line:find("suppressed=3", 1, true) ~= nil, "speechLine suppressed=3 (2 real + EmptyCue): " .. line)
  assertTrue(line:find("lastCue=/VO/Storyteller_0001", 1, true) ~= nil, "speechLine lastCue: " .. line)

  -- 5. Debug switch authorityPresentation=true -> authority keeps UseSubtitles=true
  cfg.authorityPresentation = true
  local dbgArgs = { Name = "/VO/Hecate_0002", Id = 202, UseSubtitles = true }
  local sid5 = g.PlaySpeech(dbgArgs)
  eq(sid5, 505, "debug mode speechId preserved")
  eq(g.speechCalls[5].UseSubtitles, true, "authorityPresentation=true keeps UseSubtitles=true")
  eq(g.speechCalls[5].rawArgs, dbgArgs, "authorityPresentation=true passes original args")
end)

-- ---------------------------------------------------------------- 3. guest
test("Guest View replays ev2 speech with local puppet/hero/nil Id and updates readback without touching save state", function()
  local env = loader()
  local View = env.import("client/view.lua")
  local Messages = env.import("protocol/messages.lua")

  local played = {}
  local nextObj = 700
  local g = {
    GameState = { SpeechRecord = {} },
    CurrentRun = { LineHistory = {} },
    EnemyData = { Hecate = { Name = "Hecate" } },
    ScreenCenterX = 960,
    ScreenCenterY = 540,
  }
  function g.IdExists(args) return type(args.Id) == "number" and args.Id > 0 end
  function g.Teleport() end
  function g.SpawnObstacle() nextObj = nextObj + 1; return nextObj end
  function g.SpawnUnit() nextObj = nextObj + 1; return nextObj end
  function g.SetUnitProperty() end
  function g.SetThingProperty() end
  function g.RemoveFromGroup() end
  function g.UseableOff() end
  function g.SetInvulnerable() end
  function g.LoadPackages() end
  function g.SetAnimation() end
  function g.SetAngle() end
  function g.SetGoalAngle() end
  function g.SetAlpha() end
  function g.SetScale() end
  function g.SetColor() end
  function g.Move() end
  function g.Destroy() end
  function g.GetLocation() return { X = 100, Y = 200 } end
  function g.CreateScreenObstacle() nextObj = nextObj + 1; return nextObj end
  function g.CreateTextBox() end
  function g.DestroyTextBox() end
  function g.PlaySpeech(args)
    played[#played + 1] = args
    return 800 + #played
  end

  local view = View.new()
  local room = { name = "F_Boss01", inst = 5, exits = false, combat = true, sync = "running", wait = {} }
  local ents = {
    { k = "5:1", id = 101, c = "hero", n = "_PlayerUnit", s = 1, x = 100, y = 200, a = 0, hp = 50, mhp = 50, al = true },
    { k = "5:2", id = 202, c = "unit", n = "Hecate", x = 400, y = 300, a = 180, hp = 1000, mhp = 1000, al = true },
  }
  local hud = { { hp = 50, mhp = 50, mp = 30, mmp = 30 }, false }

  -- Feed 4 snapshots so renderTime advances past tick 2
  for t = 1, 4 do
    View.snapshot(view, Messages.snap2(t, 10 + t * 0.05, room, { 0, 0 }, ents, hud, { "P1", false }), 10 + t * 0.05)
  end

  -- Queue 3 speech events at tick 2: puppet enemy, own hero, and global (no entity)
  local ev2 = Messages.ev2(2, {
    { k = "speech", cue = "/VO/Hecate_0001", e = "5:2", q = "Interrupt", sub = true, col = { 200, 100, 255, 255 } },
    { k = "speech", cue = "/VO/MelinoeField_0007", e = "5:1", q = "Always", sub = true, col = { 100, 255, 180, 255 } },
    { k = "speech", cue = "/VO/Storyteller_0003", sub = true },
  })
  assertTrue(View.validEv2(ev2, 2), "View.validEv2 accepts speech")
  View.events(view, ev2)

  -- Run View.update as seat 1 with local heroId = 40001
  View.update(view, g, 10.20, 1, 40001, "F_Boss01")

  eq(#played, 3, "guest played all 3 speech events")
  local hecatePuppet = view.puppets.byKey["5:2"]
  assertTrue(hecatePuppet ~= nil and type(hecatePuppet.id) == "number", "hecate puppet spawned")

  eq(played[1].Name, "/VO/Hecate_0001", "speech 1 cue")
  eq(played[1].Id, hecatePuppet.id, "speech 1 bound to local puppet id")
  eq(played[1].Queue, "Interrupt", "speech 1 queue")
  eq(played[1].UseSubtitles, true, "speech 1 UseSubtitles")
  eq(played[1].SubtitleColor[1], 200, "speech 1 SubtitleColor[1]")

  eq(played[2].Name, "/VO/MelinoeField_0007", "speech 2 cue")
  eq(played[2].Id, 40001, "speech 2 bound to own local heroId")
  eq(played[2].Queue, "Always", "speech 2 queue")
  eq(played[2].UseSubtitles, true, "speech 2 UseSubtitles")

  eq(played[3].Name, "/VO/Storyteller_0003", "speech 3 cue")
  eq(played[3].Id, nil, "speech 3 global nil id")
  eq(played[3].UseSubtitles, true, "speech 3 UseSubtitles")

  -- Readback counters & View.lines
  eq(view.speechPlayed, 3, "view.speechPlayed")
  eq(view.speechLastCue, "/VO/Storyteller_0003", "view.speechLastCue")
  eq(view.eventCounts.speech, 3, "view.eventCounts.speech")
  local lines = {}
  View.lines(view, g, lines)
  local foundSpeechLine = false
  for _, line in ipairs(lines) do
    if line == "speechSync played=3 lastCue=/VO/Storyteller_0003" then foundSpeechLine = true end
  end
  assertTrue(foundSpeechLine, "View.lines emits speechSync readback")

  -- D040 isolation: guest never mutates GameState.SpeechRecord or CurrentRun.LineHistory
  eq(next(g.GameState.SpeechRecord), nil, "GameState.SpeechRecord untouched")
  eq(#g.CurrentRun.LineHistory, 0, "CurrentRun.LineHistory untouched")
end)

-- ---------------------------------------------------------------- 4. dialogue_view
test("DialogueView CreateTextBox and PlaySpeechCue(UseSubtitles=false) have no regression", function()
  local env = loader()
  local DialogueView = env.import("client/dialogue_view.lua")

  local boxes, voiceCalls = {}, {}
  local nextId = 100
  local g = {
    ScreenCenterX = 960,
    ScreenCenterY = 540,
    ScreenData = {
      Dialog = {
        ComponentData = {
          DialogueText = {
            TextArgs = { Font = "LatoMedium", LineSpacingBottom = 8, Justification = "LEFT" },
          },
        },
      },
    },
  }
  function g.IdExists(args) return type(args.Id) == "number" and args.Id > 0 end
  function g.CreateScreenObstacle() nextId = nextId + 1; return nextId end
  function g.SetAnimation() end
  function g.Destroy() end
  function g.DestroyTextBox() end
  function g.CreateTextBox(args) boxes[#boxes + 1] = args end
  function g.PlaySpeechCue(cue, src, anim, queue, useSubtitles)
    voiceCalls[#voiceCalls + 1] = { cue = cue, queue = queue, useSubtitles = useSubtitles }
    return 901
  end
  function g.DeepCopyTable(t)
    local function copy(v) if type(v) ~= "table" then return v end local o = {} for k, x in pairs(v) do o[k] = copy(x) end return o end
    return copy(t)
  end
  function g.thread(fn, ...) local co = coroutine.create(fn); assert(coroutine.resume(co, ...)) end
  function g.waitUntil() coroutine.yield() end
  -- Minimal retail NarrativeLogic.DisplayTextLine contract (NarrativeLogic.lua:652-940).
  function g.DisplayTextLine(screen, source, line)
    screen.BackgroundId = g.CreateScreenObstacle({ Name = "DialogueSpeechBubble" })
    local args = {}
    for k, v in pairs(g.ScreenData.Dialog.ComponentData.DialogueText.TextArgs) do args[k] = v end
    args.Id = screen.BackgroundId
    args.Text = line.Cue and line.Cue:sub(5) or line.Text
    args.Width, args.FontSize = 833, 24
    g.CreateTextBox(args)
    g.PlaySpeechCue(line.Cue, nil, nil, "Interrupt", false)
    g.waitUntil("NarrativeLineNextInput")
  end

  local st = DialogueView.new()
  local dlg = {
    id = 1,
    name = "HecateBossFirstAppearance",
    by = 1,
    n = 1,
    sp = "NPC_Hecate_01",
    key = "Hecate_0010",
    pt = "Portrait_Hecate_Default_01",
    wait = "advance",
  }
  DialogueView.update(st, g, dlg, 2, 1.0, 1.0, { "P1", "P2" })

  assertTrue(st.shown, "DialogueView shown")
  eq(#voiceCalls, 1, "DialogueView called PlaySpeechCue once")
  eq(voiceCalls[1].cue, "/VO/Hecate_0010", "DialogueView voice cue")
  eq(voiceCalls[1].queue, "Interrupt", "DialogueView queue")
  eq(voiceCalls[1].useSubtitles, false, "DialogueView passes UseSubtitles=false (no subtitle bar conflict)")

  local lineBox
  for _, b in ipairs(boxes) do
    if b.Text == "Hecate_0010" then lineBox = b end
  end
  assertTrue(lineBox ~= nil, "DialogueView created text box with stock localization key Text=Hecate_0010")
  eq(lineBox.Id, st.ids.box, "line text attached to dialogue bubble box")
  eq(lineBox.Width, 833, "line text width")
  eq(lineBox.FontSize, 24, "line text font size")
  eq(lineBox.Font, "LatoMedium", "stock ScreenData.Dialog DialogueText Font preserved")
end)

print(("speech_sync: %d passed, %d failed"):format(passed, failures))
if failures > 0 then os.exit(1) end
