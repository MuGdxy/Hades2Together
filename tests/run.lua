-- Phase 0 tests. Run from the repository root:
--   lua tests/run.lua

local arg0 = arg and arg[0] or "tests/run.lua"
local root = arg0:match("^(.*)[/\\]tests[/\\]run%.lua$")
if not root or root == "" then
  root = "."
end

package.path = root .. "/src/?.lua;" .. root .. "\\src\\?.lua;" .. package.path

import = function(path)
  local name = path:gsub("%.lua$", ""):gsub("[/\\]", ".")
  return require(name)
end

local failures = 0

local function test(name, fn)
  local ok, err = pcall(fn)
  if ok then
    print("ok   " .. name)
  else
    failures = failures + 1
    print("FAIL " .. name)
    print(tostring(err))
  end
end

local function eq(actual, expected, label)
  if actual ~= expected then
    error((label or "assert") .. ": expected " .. tostring(expected) .. ", got " .. tostring(actual), 2)
  end
end

local function deepEqual(a, b)
  if type(a) ~= type(b) then
    return false
  end
  if type(a) ~= "table" then
    return a == b
  end
  for key, value in pairs(a) do
    if not deepEqual(value, b[key]) then
      return false
    end
  end
  for key in pairs(b) do
    if a[key] == nil then
      return false
    end
  end
  return true
end

local Boon = import("gameplay/boon.lua")
local Session = import("protocol/session.lua")
local Messages = import("protocol/messages.lua")
local Codec = import("protocol/codec.lua")
local Game = import("hack/game.lua").new()
local Loopback = dofile(root .. "/tests/lib/loopback.lua")
local Transport = dofile(root .. "/tests/lib/transport.lua")
local Phi = import("input/phi.lua")
local Console = import("dev/console.lua")
local Bridge = import("dev/bridge.lua")

test("session seats stick to a name", function()
  local session = Session.new("serve")
  eq(Session.isAuthority(session), true)
  eq(Session.loadsClient(session), false)
  eq(Session.isAuthority(Session.new("play")), false)
  eq(Session.loadsClient(Session.new("serve")), false)

  local slot = Session.join(session, "mel")
  eq(slot, 1)
  eq(Session.join(session, "nem"), 2)
  eq(session.slots[2].connectionGeneration, 1)
  Session.release(session, 2)
  eq(session.slots[2].connectionGeneration, 1)
  session.slots[2].connectionGeneration = nil -- A slot retained from before the field was added.
  eq(Session.join(session, "nem"), 2)
  eq(session.slots[2].connectionGeneration, 2)
  eq(Session.join(session, "nem"), 2)
  eq(session.slots[2].connectionGeneration, 2)
  Session.join(session, "hec")
  Session.join(session, "chronos")
  local full, reason = Session.join(session, "typhon")
  eq(full, nil)
  eq(reason, "full")
end)

test("codec roundtrips a snapshot", function()
  local snapshot = Messages.snap2(3, 1.5, { name = "F_Combat01", inst = 2, exits = false, combat = true },
    { 0, 4 }, { { k = "2:9", c = "unit", n = "Guard", hp = 0, x = 1, y = -2 } },
    { false, { hp = 40, mhp = 40, mp = 0, mmp = 0 } }, { false, "a;b=c" })
  eq(Messages.validSnap2(snapshot), true)
  local encoded = Codec.encode(snapshot)
  local decoded, err = Codec.decode(encoded)
  if not decoded then
    error(err)
  end
  if not deepEqual(decoded, snapshot) then
    error("snapshot changed across the codec")
  end
  eq(Messages.accepts(1), true)
  eq(Messages.accepts(2), false)
end)

test("loopback delivers a D137 boundary frame to the authority side", function()
  local client, server = Loopback.pair()
  eq(#Transport.check(client), 0)
  local env = Messages.env(2, 1, 1, 0, 4, 1.0)
  local frame = Messages.ePose(env, { x = -1, y = 1, z = 0, vx = -540, vy = 540, vz = 0, aimAngle = 135, mode = "walk", ackSnapTick = 0 })
  eq(Messages.validateD137(frame), true)
  client:send("E_POSE", frame)
  local inbox = server:drain()
  eq(#inbox, 1)
  eq(inbox[1].kind, "E_POSE")
  eq(inbox[1].msg.env.seat, 2)
  eq(inbox[1].msg.x, -1)
  eq(#client:drain(), 0)
end)

test("a play-side Game binds no seat", function()
  eq(Game:BindHero(2, { name = "Fake1" }), nil)
end)

test("dev console keeps an offline player's seat for their name", function()
  local session = Session.new("serve")
  eq(Session.join(session, "Mel"), 1)
  local console = Console.new(session)
  eq(Console.execute(console, "player add"), "OK joined 2 Fake1")
  eq(Console.execute(console, "player add Second Mel"), "OK joined 3 Second Mel")
  eq(Console.execute(console, "players"), "OK 1:Mel:up 2:Fake1:up 3:Second Mel:up")
  local original = session.slots[2]
  eq(Console.execute(console, "player remove Fake1"), "OK offline 2 Fake1")
  eq(Console.execute(console, "players"), "OK 1:Mel:up 2:Fake1:down 3:Second Mel:up")
  eq(Console.execute(console, "player remove 2"), "OK offline 2 Fake1")
  eq(Console.execute(console, "player add"), "OK joined 4 Fake2")
  eq(Console.execute(console, "player add Other"), "ERR full")
  eq(Console.execute(console, "player add Fake1"), "OK rejoined 2 Fake1")
  eq(session.slots[2], original)
  eq(session.slots[2].connectionGeneration, 2)
  eq(Console.execute(console, "player remove 9"), "ERR not found")
  -- enter is a test package command (D029): unknown to the release console.
  eq(Console.execute(console, "enter"), "ERR unknown command")
  local Authority = dofile(root .. "/tools/testpkg/authority.lua")
  Console.extend("enter", Authority.enter)
  local target = {}
  eq(Console.execute(console, "enter", { game = target }), "OK enter F_Test")
  eq(target.enterMap, "F_Test")
  eq(Console.execute(console, "enter F_Combat01", { game = target }), "OK enter F_Combat01")
  eq(Console.execute(console, "enter Bad-Map"), "ERR bad map; use enter F_Test")
  eq(Console.execute(console, "enter F_Test extra"), "ERR bad map; use enter F_Test")
  Console.extensions.enter = nil
  eq(Console.execute(console, "nope"), "ERR unknown command")
  local status = Console.execute(console, "status")
  eq(status:find("role=serve", 1, true) ~= nil, true)
  eq(status:find("players=4", 1, true) ~= nil, true)
end)

test("queued commands add a fake player", function()
  local session = Session.new("serve")
  Session.join(session, "Mel")
  local console = Console.new(session)
  local results = Bridge.applyLines(console, { "player add Second Mel", "" })
  eq(results[1], "OK joined 2 Second Mel")
  eq(Bridge.statusText(console):find("2:Second Mel:up", 1, true) ~= nil, true)
end)

assert(loadfile(root .. "/tests/tcp.lua"))()(test, eq)

test("two actors select from their own boon options and independently confirm grants without a menu", function()
  local session = Session.new("serve")
  local first, second = Session.join(session, "Mel"), Session.join(session, "Guest")
  local reward = { id = 7, encounterId = 3, kind = "PoseidonUpgrade" }
  local other = { id = 7, encounterId = 3, kind = "PoseidonUpgrade" } -- a different room instance
  assert(Boon.setOptions(session, reward, first, 40000, { "Wave", "Splash" }))
  assert(Boon.setOptions(session, reward, second, 1000002, { "Flood" }))
  assert(not Boon.select(session, reward, first, 40000, "Flood"))
  assert(not Boon.select(session, reward, second, 40000, "Flood"))
  local a = assert(Boon.select(session, reward, first, 40000, "Wave"))
  local b = assert(Boon.select(session, reward, second, 1000002, "Flood"))
  local room = { id = 1, name = "Room", leaving = false, exitsUnlocked = false,
    rewards = { { id = reward.id, encounterId = reward.encounterId, kind = reward.kind } } }
  local function snapshot()
    room.rewards[1].claims = Boon.claims(reward)
    local wire = Codec.decode(Codec.encode({ room = room }))
    return wire.room.rewards[1].claims
  end
  local choosing = snapshot()
  eq(choosing[1].selected, "Wave")
  eq(choosing[2].options[1], "Flood")
  eq(choosing[2].choice, nil)
  assert(not Boon.confirm(session, other, b, 1000002, "Flood", "trait-b"))
  assert(not Boon.confirm(session, reward, b, 40000, "Flood", "trait-b"))
  assert(not Boon.confirm(session, reward, b, 1000002, "Wave", "trait-b"))
  -- Explicit engine-result fixtures exercise the contract, including a
  -- beneficiary the current retail selection adapter cannot target.
  assert(Boon.confirm(session, reward, b, 1000002, "Flood", "trait-b"))
  eq(snapshot()[1].state, "claiming")
  assert(not Boon.confirm(session, reward, b, 1000002, "Flood", "trait-b"))
  assert(not Boon.confirm(session, reward, a, 40000, "Wave", ""))
  assert(not Boon.confirm(session, reward, a, 40000, "Wave", "trait-b"))
  assert(Boon.confirm(session, reward, a, 40000, "Wave", "trait-a"))
  local done = snapshot()
  eq(done[1].choice, "Wave")
  eq(done[2].playerId, second)
  eq(done[2].choice, "Flood")
end)

test("SeatState every row classifies cleanly with valid part, merge/of, and split", function()
  local SeatState = import("gameplay/seat_state.lua")
  local validParts = { personal = true, world = true, derived = true }
  local validMerges = { sum = true, union = true, max = true, once = true, exclusive = true }
  local gameCount, runCount = 0, 0
  for key, row in pairs(SeatState.GAME) do
    gameCount = gameCount + 1
    assert(validParts[row.part], "invalid part for GameState." .. key .. ": " .. tostring(row.part))
    if row.part == "world" then
      assert(validMerges[row.merge], "invalid merge for GameState." .. key .. ": " .. tostring(row.merge))
    elseif row.part == "derived" then
      assert(row.of == "personal" or row.of == "world", "invalid derived of for GameState." .. key .. ": " .. tostring(row.of))
    end
    if row.split ~= nil then
      assert(SeatState.SPLITS[row.split] ~= nil, "invalid split for GameState." .. key .. ": " .. tostring(row.split))
    end
    local part, merge, classified = SeatState.classify("GameState." .. key)
    eq(part, row.part, "classify part GameState." .. key)
    assert(classified == row, "classify row GameState." .. key)
    if row.part == "derived" then eq(merge, row.of, "classify derived GameState." .. key)
    else eq(merge, row.merge, "classify merge GameState." .. key) end
    -- Also test with a non-nil entry key to catch misplaced row.split columns (e.g. PatchLogic.lua regression).
    local ePart, _, eRow = SeatState.classify("GameState." .. key, "SomeEntryKey")
    assert(validParts[ePart], "classify entry part GameState." .. key)
    assert(eRow == row, "classify entry row GameState." .. key)
    local reach = SeatState.reach(row)
    assert(reach == "personal" or reach == "global", "reach GameState." .. key)
  end
  for key, row in pairs(SeatState.RUN) do
    runCount = runCount + 1
    assert(validParts[row.part], "invalid part for CurrentRun." .. key .. ": " .. tostring(row.part))
    if row.split ~= nil then
      assert(SeatState.SPLITS[row.split] ~= nil, "invalid split for CurrentRun." .. key .. ": " .. tostring(row.split))
    end
    local part, _, classified = SeatState.classify("CurrentRun." .. key)
    assert(validParts[part], "classify part CurrentRun." .. key)
    assert(classified == row, "classify row CurrentRun." .. key)
    local ePart = SeatState.classify("CurrentRun." .. key, "SomeEntryKey")
    assert(validParts[ePart], "classify entry part CurrentRun." .. key)
    if row.entries then
      for subKey, entry in pairs(row.entries) do
        local sPart, _, sRow = SeatState.classify("CurrentRun." .. key .. "." .. subKey)
        eq(sPart, entry.part, "classify sub-entry CurrentRun." .. key .. "." .. subKey)
        assert(sRow == entry, "classify sub-entry row CurrentRun." .. key .. "." .. subKey)
      end
    end
  end
  assert(gameCount > 100 and runCount > 40, "scanned full SeatState tables")
  eq(SeatState.REACH, nil, "dead empty REACH table removed")
end)

local nameplates = assert(loadfile(root .. "/tests/nameplates.lua"))()
nameplates.run(test, eq)
assert(loadfile(root .. "/tests/reload.lua"))()(root, test, eq, nameplates.viewport)

test("rules modules do not touch the game", function()
  local allowed = {
    ["hack/game.lua"] = true,
    ["hack/hub_room.lua"] = true,
    ["hack/world_night.lua"] = true,
    ["hack/world_view.lua"] = true,
    ["hack/down.lua"] = true,
    ["hack/hooks.lua"] = true,
    ["hack/stock_boon.lua"] = true,
    ["hack/stock_reward.lua"] = true,
    ["hack/guest_boon.lua"] = true,
    ["hack/seat_context.lua"] = true,
    ["hack/seat_fields.lua"] = true, -- the per-seat world fields swapped with CurrentRun.Hero (D047 P4)
    ["hack/seat_personal.lua"] = true, -- the per-seat personal GameState/CurrentRun keys (perseat)
    ["hack/world_purchase.lua"] = true, -- world purchases paid by every online seat, team views (perseat phase 2)
    ["hack/team_gift.lua"] = true, -- gifts as team events (perseat phase 2)
    ["hack/h2t_save.lua"] = true, -- the authority's own save (perseat, D083)
    -- Pure, but names the retail tables it partitions (GameState/CurrentRun, perseat).
    ["gameplay/seat_state.lua"] = true,
    ["hack/guest_gate.lua"] = true,
    ["hack/puppet.lua"] = true,
    ["main.lua"] = true,
    ["reload.lua"] = true,
    ["client/guest.lua"] = true, -- the guest frame pipeline (moved out of reload.lua)
    -- Parts of the Game class (hack/game.lua, audit A section 5).
    ["hack/game_util.lua"] = true, ["hack/actors.lua"] = true, ["hack/room_track.lua"] = true,
    ["hack/seat_nav.lua"] = true, -- D123: narrow multi-seat navigation & scatter adapter
    ["hack/seat_bind.lua"] = true, ["hack/input_route.lua"] = true, ["hack/reward.lua"] = true,
    ["hack/exit_door.lua"] = true, ["hack/room_sync_hook.lua"] = true, ["hack/seat_context_game.lua"] = true,
    ["hack/run_clear.lua"] = true, ["hack/cutscene.lua"] = true,
    ["hack/seat_down.lua"] = true, ["dev/status.lua"] = true,
    ["hack/own_config.lua"] = true, ["hack/dialogue.lua"] = true, ["hack/seat_block.lua"] = true,
    ["hack/aggro.lua"] = true, ["hack/seat_use.lua"] = true, ["hack/camera.lua"] = true, -- D047 P5
    ["hack/seat_world.lua"] = true, -- world events on every seat (D081, bossmp)
    ["hack/reward_kinds.lua"] = true, -- lead 1B: reward kinds decided per seat
    ["hack/enemy_scale.lua"] = true, -- D058-7: enemy health/damage by the online count
    ["hack/closure_link.lua"] = true, -- D088: players carry their own closure in and out
    -- The story scenes (M0 G11-G13, docs/story.md): Game parts, and the guest window's
    -- presentation of the remembrance and the credits on its own hero (retail functions).
    ["hack/quest_log.lua"] = true, ["hack/flashback.lua"] = true, ["hack/credits.lua"] = true,
    ["hack/auth_sink.lua"] = true, -- B10/B12: authority headless visibility sink & per-seat combinators
    ["hack/headless_audio.lua"] = true, -- D111/M5.2: /DisableAudio=true PlaySpeech semantic stub
    ["client/story_view.lua"] = true,
    -- D095: guest local major-cutscene replay invokes stock presentation functions on g.
    ["client/cutscene_play.lua"] = true,
    -- D098/D137: guest local room entrance read-only visual projection.
    ["client/room_intro.lua"] = true,
    -- D137 Layer-2 offline validation harness (sim/leaf_env.lua models game globals in sandbox).
    ["sim/leaf_env.lua"] = true, ["sim/lens.lua"] = true,
    -- D137 Layer-3 extracted presentation state cores (pure table-injected ctx, references CurrentRun key names).
    ["core/pres_extract.lua"] = true, ["core/audio_decouple.lua"] = true,
    -- D137 Layer-2 missing DOF closures (names CurrentRun/GameState schema fields).
    ["gameplay/d137_closure.lua"] = true,
    -- D102: guest native UI views invoke retail UI/HUD functions on g under coroutine-scoped hooks.
    ["client/boon_menu.lua"] = true, ["client/boss_bar.lua"] = true, ["client/dialogue_view.lua"] = true,
    ["client/run_clear_view.lua"] = true, ["client/wallet_hud.lua"] = true,
    -- D120: the guest's seat appearance reads its local hero's retail costume trait (CurrentRun.Hero.Traits).
    ["client/appearance.lua"] = true,
    -- The guest's local private dialogue (D075) runs the stock narrative in its own process.
    ["client/talk_local.lua"] = true,
    -- The Crossroads local mode (D068): the hub state of the run, sent and installed.
    ["hack/hub_mode.lua"] = true, ["client/hub_local.lua"] = true,
    -- The seat uplink's receiver writes the seat's partition and reduces world increments (H4, H3.5).
    ["hack/seat_uplink.lua"] = true, ["gameplay/world_merge.lua"] = true, ["hack/hub_claim.lua"] = true, ["hack/hub_talk.lua"] = true,
    ["hack/world_clock.lua"] = true,
    -- perseat's partition table names the GameState/CurrentRun keys it classifies.
    ["gameplay/seat_state.lua"] = true, ["hack/seat_personal.lua"] = true,
    -- Layer-1 Phi adapter reads local weapon/hero state when mapping local controls into canonical intent.
    ["input/phi.lua"] = true,
    ["def.lua"] = true,
    ["config.lua"] = true,
  }
  local banned = { "CurrentRun", "Path.Wrap", "Path.Override", "modutil", "rom.game", "rom%.log" }
  local command
  if package.config:sub(1, 1) == "\\" then
    command = 'dir /s /b "' .. root .. '\\src\\*.lua"'
  else
    command = 'find "' .. root .. '/src" -name "*.lua"'
  end
  local pipe = io.popen(command)
  if not pipe then
    error("cannot list src")
  end
  local listed = pipe:read("*a")
  pipe:close()
  local seen = 0
  for path in listed:gmatch("[^\r\n]+") do
    seen = seen + 1
    local relative = path:gsub("\\", "/"):match("src/(.+)$")
    local file = io.open(path, "rb")
    local source = file:read("*a")
    file:close()
    if not allowed[relative] then
      for _, token in ipairs(banned) do
        local plain = token:gsub("%%", "")
        if source:find(plain, 1, true) then
          error(relative .. " contains " .. plain)
        end
      end
    end
  end
  if seen < 10 then
    error("expected to scan the src tree, saw " .. tostring(seen))
  end
end)

-- D029: the release package (src/, thunderstore.toml) carries no test entry
-- point; they live in the test package (tools/testpkg, staged as test/*.lua).
test("the release package has no test package code", function()
  local command
  if package.config:sub(1, 1) == "\\" then
    command = 'dir /s /b "' .. root .. '\\src\\*.lua"'
  else
    command = 'find "' .. root .. '/src" -name "*.lua"'
  end
  local pipe = assert(io.popen(command))
  local listed = pipe:read("*a")
  pipe:close()
  local tokens = { "own-input.txt", "function Game:KillAll", "function Game:Enter", "F_Test", "inputs.txt",
    "function Game:SubmitLocalPad", "observerSnapshots", "stageName" }
  -- D125/D135: own-input.txt (AgentBridge IPC) and Game:SubmitLocalPad (local
  -- virtual-pad submission) are production pure-player AI companion channels
  -- promoted out of tools/testpkg/ into src/.
  local allowedFileTokens = {
    ["client/agent_bridge.lua"] = { ["own-input.txt"] = true },
  }
  for path in listed:gmatch("[^\r\n]+") do
    local relative = path:gsub("\\", "/"):match("src/(.+)$")
    assert(not relative:match("^test/"), relative .. " belongs to the test package")
    local file = assert(io.open(path, "rb"))
    local source = file:read("*a")
    file:close()
    local allowedForFile = allowedFileTokens[relative]
    for _, token in ipairs(tokens) do
      if not (allowedForFile and allowedForFile[token]) and source:find(token, 1, true) then
        error(relative .. " contains " .. token)
      end
    end
  end
end)

if failures > 0 then
  print(failures .. " failed")
  os.exit(1)
end

print("all passed")
