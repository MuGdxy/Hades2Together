-- D114/D128 offline tests for partyVoice protocol, authority router, TCP broadcast,
-- late-join descriptor backfill, authWeb GET/POST /api/voice, and client JSONL relay.
-- Run from repo root:
--   texlua tests/party_voice.lua

local arg0 = arg and arg[0] or "tests/party_voice.lua"
local root = arg0:match("^(.*)[/\\]tests[/\\]party_voice%.lua$")
if not root or root == "" then root = "." end

package.path = root .. "/src/?.lua;" .. root .. "\\src\\?.lua;" .. package.path

import = function(path)
  local name = path:gsub("%.lua$", ""):gsub("[/\\]", ".")
  return require(name)
end

local socket = require("socket")
local Messages = import("protocol/messages.lua")
local Codec = import("protocol/codec.lua")
local Session = import("protocol/session.lua")
local PartyVoice = import("authority/party_voice.lua")
local Server = import("authority/server.lua")
local Web = import("authority/web.lua")
local Client = import("client/connection.lua")
local Play = import("client/play.lua")
local View = import("client/view.lua")
local Relay = import("client/party_voice_relay.lua")
local Tcp = import("net/tcp.lua")

local failures = 0
local passed = 0

local function test(name, fn)
  local ok, err = pcall(fn)
  if ok then
    passed = passed + 1
    print("ok   " .. name)
  else
    failures = failures + 1
    print("FAIL " .. name)
    print("  " .. tostring(err))
  end
end

local function eq(actual, expected, label)
  if actual ~= expected then
    error((label or "assert") .. ": expected " .. tostring(expected) .. ", got " .. tostring(actual), 2)
  end
end

local function makeDescriptor(overrides)
  local base = {
    t = "partyVoice",
    v = 1,
    kind = "voice_descriptor",
    seat = 1,
    origin = "ep-1",
    senderName = "Starlight",
    speakerKind = "agent",
    voicePreset = "starlight_catgirl",
    voicePrompt = "甜美活泼的中文少女声线，语速略快，带猫娘尾音",
    fallbackVoice = { kokoro = "zf_001", edge = "zh-CN-XiaoyiNeural" },
    voiceHash = "172b78907684",
    language = "zh-CN",
    hello = true,
    ts = 100.5,
  }
  for k, v in pairs(overrides or {}) do base[k] = v end
  return Messages.partyVoice(base)
end

local function makeFinal(overrides)
  local base = {
    t = "partyVoice",
    v = 1,
    kind = "final",
    seat = 1,
    origin = "ep-1",
    senderName = "Starlight",
    utteranceId = "s1-u001",
    text = "小心左边弹幕，我来控场！",
    source = "agent",
    voiceHash = "172b78907684",
    replyTo = "s2-u000",
    depth = 1,
    ts = 101.25,
  }
  for k, v in pairs(overrides or {}) do base[k] = v end
  return Messages.partyVoice(base)
end

local function makeInterim(overrides)
  local base = {
    t = "partyVoice",
    v = 1,
    kind = "interim",
    seat = 1,
    origin = "ep-1",
    senderName = "Player1",
    utteranceId = "s1-live1",
    text = "先打右边那个",
    ts = 102.0,
  }
  for k, v in pairs(overrides or {}) do base[k] = v end
  return Messages.partyVoice(base)
end

local function makeStubGame(maxPlayers)
  local session = Session.new("serve", maxPlayers or 4)
  return {
    session = session,
    ReadActors = function()
      return { heroes = {}, enemies = {}, room = { id = 1, name = "Hub_Main", exits = true, combat = false } }
    end,
    SubmitInput = function() return true end,
  }
end

local function pump(fns, untilFn, timeoutSec)
  local deadline = socket.gettime() + (timeoutSec or 2.0)
  while socket.gettime() < deadline do
    for _, fn in ipairs(fns) do fn() end
    if untilFn and untilFn() then return true end
    socket.sleep(0.005)
  end
  return untilFn and untilFn() or false
end

local function httpExchange(web, rawRequest, extraStep, timeoutSec)
  local port = assert(web:port(), "web not listening")
  local cli = assert(socket.tcp())
  cli:settimeout(0)
  local ok, err = cli:connect("127.0.0.1", port)
  if not ok and err ~= "timeout" and err ~= "already connected" then
    cli:close()
    error("connect failed: " .. tostring(err))
  end
  local deadline = socket.gettime() + (timeoutSec or 3.0)
  local sent = 0
  local chunks = {}
  while socket.gettime() < deadline do
    web:step()
    if extraStep then extraStep() end
    if sent < #rawRequest then
      local chunk = sent > 0 and rawRequest:sub(sent + 1) or rawRequest
      local s, _, partial = cli:send(chunk)
      sent = sent + (s or partial or 0)
    end
    local data, rerr, partial = cli:receive(8192)
    local got = data or partial or ""
    if #got > 0 then chunks[#chunks + 1] = got end
    if rerr and rerr ~= "timeout" then break end
    socket.sleep(0.002)
  end
  cli:close()
  local raw = table.concat(chunks)
  local sep = raw:find("\r\n\r\n", 1, true)
  assert(sep, "incomplete HTTP response: " .. raw)
  local head = raw:sub(1, sep - 1)
  local body = raw:sub(sep + 4)
  local status = tonumber(head:match("^HTTP/1%.[01] (%d+)"))
  return status, body
end

-- ---------------------------------------------------------------------------
-- 1. Protocol validation & hard audio red line
-- ---------------------------------------------------------------------------

test("1. Messages.validPartyVoice validates descriptor/interim/final and codec roundtrip", function()
  local desc = makeDescriptor()
  local fin = makeFinal()
  local inter = makeInterim()
  local cancel = makeInterim({ text = "", done = true })

  eq(Messages.validPartyVoice(desc, 4), true, "valid descriptor")
  eq(Messages.validPartyVoice(fin, 4), true, "valid final")
  eq(Messages.validPartyVoice(inter, 4), true, "valid interim")
  eq(Messages.validPartyVoice(cancel, 4), true, "valid interim cancel with empty text")

  -- Codec roundtrip preserves exact validity.
  for _, frame in ipairs({ desc, fin, inter, cancel }) do
    local dec = assert(Codec.decode(Codec.encode(frame)))
    eq(Messages.validPartyVoice(dec, 4), true, "codec roundtrip " .. frame.kind)
    eq(dec.kind, frame.kind)
  end

  -- Optional seat omitted is valid (authority fills seat).
  local noSeat = makeFinal()
  noSeat.seat = nil
  eq(Messages.validPartyVoice(noSeat, 4), true, "omitted seat valid")

  -- Unknown field rejected.
  local badField = makeFinal({ sneaky = "x" })
  eq(Messages.validPartyVoice(badField, 4), false, "unknown field rejected")

  -- Wrong version / kind / source / hash / bounds rejected.
  eq(Messages.validPartyVoice(makeFinal({ v = 2 }), 4), false, "bad version")
  eq(Messages.validPartyVoice(makeFinal({ kind = "bogus" }), 4), false, "bad kind")
  eq(Messages.validPartyVoice(makeFinal({ source = "bot" }), 4), false, "bad source")
  eq(Messages.validPartyVoice(makeFinal({ voiceHash = "nothex123456" }), 4), false, "bad voiceHash")
  eq(Messages.validPartyVoice(makeFinal({ depth = 9 }), 4), false, "depth > 8")
  eq(Messages.validPartyVoice(makeFinal({ text = string.rep("a", Messages.MAX_PARTY_VOICE_TEXT_BYTES + 1) }), 4), false, "oversize text")
  eq(Messages.validPartyVoice(makeFinal({ senderName = string.rep("a", Messages.MAX_PARTY_VOICE_SENDER_BYTES + 1) }), 4), false, "oversize senderName")
  eq(Messages.validPartyVoice(makeFinal({ senderName = "bad\nname" }), 4), false, "control char in senderName")
  eq(Messages.validPartyVoice(makeFinal({ text = "line1\nline2" }), 4), false, "control char in text")
  eq(Messages.validPartyVoice(makeDescriptor({ voicePrompt = string.rep("a", Messages.MAX_PARTY_VOICE_PROMPT_CHARS + 1) }), 4), false, "oversize prompt")
  eq(Messages.validPartyVoice(makeDescriptor({ fallbackVoice = { invalidKey = "x" } }), 4), false, "unknown fallbackVoice key")
  eq(Messages.validPartyVoice(makeDescriptor({ speakerKind = "npc" }), 4), false, "bad speakerKind")
  eq(Messages.validPartyVoice(makeInterim({ text = "" }), 4), false, "empty interim without done=true")
end)

test("2. Hard security red line: all forbidden audio payload keys rejected", function()
  local forbidden = { "audio", "pcm", "wav", "opus", "mp3", "samples", "audioB64", "audio_b64" }
  for _, key in ipairs(forbidden) do
    local f1 = makeFinal({ [key] = "AAAA" })
    eq(Messages.hasForbiddenPartyVoiceKey(f1), true, "detect top-level " .. key)
    eq(Messages.validPartyVoice(f1, 4), false, "reject top-level " .. key)

    local d1 = makeDescriptor({ fallbackVoice = { edge = "zh-CN-XiaoyiNeural", [key] = "AAAA" } })
    eq(Messages.hasForbiddenPartyVoiceKey(d1), true, "detect nested " .. key)
    eq(Messages.validPartyVoice(d1, 4), false, "reject nested " .. key)
  end
end)

-- ---------------------------------------------------------------------------
-- 2. Authority PartyVoice router: anti-spoofing, throttling, ring log
-- ---------------------------------------------------------------------------

test("3. PartyVoice router enforces seat overwrite, interim throttling, and RingLog incremental snapshot", function()
  local pv = PartyVoice.new({ capacity = 16, maxPlayers = 4, interimIntervalSec = 0.15 })

  -- Client on seat 1 tries to spoof seat 2 -> overwritten to seat 1.
  local d1 = assert(pv:accept(1, makeDescriptor({ seat = 2 }), 10.0))
  eq(d1.seat, 1, "spoofed seat forced to authenticated seat 1")
  eq(d1.seq, 1, "monotonic seq=1")

  -- Interim rate limit (0.15s)
  local i1 = assert(pv:accept(1, makeInterim({ text = "第一句" }), 10.10))
  eq(i1.seq, 2)
  local i2, why2 = pv:accept(1, makeInterim({ text = "第一句变长" }), 10.20)
  eq(i2, nil, "rapid interim throttled")
  eq(why2, "throttled")
  -- Cancel (done=true) bypasses throttle
  local iCancel = assert(pv:accept(1, makeInterim({ text = "", done = true }), 10.21))
  eq(iCancel.seq, 3)
  -- After 0.15s passes, interim allowed again
  local i3 = assert(pv:accept(1, makeInterim({ text = "第二句" }), 10.30))
  eq(i3.seq, 4)

  -- Out-of-range seat & audio payload rejected
  local badSeat, seatErr = pv:accept(9, makeFinal(), 10.40)
  eq(badSeat, nil)
  assert(seatErr:find("seat", 1, true))
  local badAudio, audioErr = pv:accept(1, makeFinal({ pcm = "0000" }), 10.45)
  eq(badAudio, nil)
  assert(audioErr:find("audio", 1, true))

  -- Incremental snapshot
  local snapAll = pv:snapshot(0)
  eq(snapAll.seq, 4)
  eq(#snapAll.descriptors, 1)
  eq(snapAll.descriptors[1].seat, 1)
  eq(#snapAll.events, 4)

  local snapDelta = pv:snapshot(2)
  eq(snapDelta.seq, 4)
  eq(#snapDelta.events, 2)
  eq(snapDelta.events[1].seq, 3)
  eq(snapDelta.events[2].seq, 4)

  -- RingLog eviction stays bounded at capacity=16
  for k = 1, 25 do
    assert(pv:accept(1, makeFinal({ utteranceId = "s1-ring-" .. k, text = "msg " .. k }), 20.0 + k))
  end
  local snapCap = pv:snapshot(0)
  eq(#snapCap.events, 16, "bounded to RingLog capacity")
  eq(snapCap.events[1].seq, snapCap.seq - 15)
end)

-- ---------------------------------------------------------------------------
-- 3. Authority TCP Server broadcast + late-joiner descriptor backfill + watcher
-- ---------------------------------------------------------------------------

test("4. Server broadcasts partyVoice to peers/watchers, blocks spoofing & backfills descriptors on join", function()
  local game = makeStubGame(4)
  local server = assert(Server.live(socket, 0, game, "127.0.0.1"))
  server.allowWatch = true
  local port = assert(server:port())

  local c1 = assert(Client.connect(socket, port, "Alice", "127.0.0.1", true, View.new(), 2))
  local c2 = assert(Client.connect(socket, port, "Bob", "127.0.0.1", true, View.new(), 2))
  local watchStream = assert(Tcp.connect(socket, port, "127.0.0.1", true, 2))
  watchStream:send("hello", Messages.hello("Watcher", 1, Messages.VIEW, true))
  local watchReceived = {}
  local function pollWatch()
    watchStream:flush()
    for _, item in ipairs(watchStream:drain()) do
      watchReceived[#watchReceived + 1] = item.msg
    end
  end

  assert(pump({
    function() server:poll() end,
    function() c1:poll() end,
    function() c2:poll() end,
    pollWatch,
  }, function() return c1.playerId == 1 and c2.playerId == 2 and #watchReceived >= 1 end, 2.0), "initial join")

  -- Seat 1 sends descriptor with spoofed seat=2 -> authority forces seat=1 and broadcasts everywhere.
  assert(c1:sendPartyVoice(makeDescriptor({ seat = 2, senderName = "Alice" })))
  assert(c1:sendPartyVoice(makeFinal({ seat = 2, senderName = "Alice", text = "准备进门啦" })))

  assert(pump({
    function() server:poll() end,
    function() c1:poll() end,
    function() c2:poll() end,
    pollWatch,
  }, function()
    return c2.partyVoice and c2.partyVoice.rxCount >= 2 and #watchReceived >= 3
  end, 2.0), "broadcast reached seat 2 and watcher")

  local c2Events = c2.partyVoice:recent(0)
  eq(#c2Events, 2)
  eq(c2Events[1].kind, "voice_descriptor")
  eq(c2Events[1].seat, 1, "authority overwrote spoofed seat")
  eq(c2Events[2].kind, "final")
  eq(c2Events[2].seat, 1)
  eq(c2Events[2].text, "准备进门啦")
  eq(c2.partyVoice.descriptors[1].voicePreset, "starlight_catgirl")

  -- Verify watcher received the partyVoice broadcasts too
  local watchVoiceCount = 0
  for _, m in ipairs(watchReceived) do
    if m.t == "partyVoice" then watchVoiceCount = watchVoiceCount + 1 end
  end
  eq(watchVoiceCount, 2, "watcher received both partyVoice frames")

  -- Late-joining Seat 3 automatically receives Seat 1's cached voice_descriptor after welcome!
  local c3 = assert(Client.connect(socket, port, "Carol", "127.0.0.1", true, View.new(), 2))
  assert(pump({
    function() server:poll() end,
    function() c3:poll() end,
  }, function()
    return c3.playerId == 3 and c3.partyVoice and c3.partyVoice.descriptors[1] ~= nil
  end, 2.0), "late joiner received cached descriptor backfill")
  eq(c3.partyVoice.descriptors[1].senderName, "Alice")
  eq(c3.partyVoice.descriptors[1].seat, 1)

  -- Invalid audio frame sent directly on raw stream is rejected with error and NOT broadcast.
  local beforeCount = c2.partyVoice.rxCount
  local okSend = c1.transport:send("partyVoice", { t = "partyVoice", v = 1, kind = "final", senderName = "Alice", utteranceId = "s1-bad", text = "hi", source = "voice", voiceHash = "172b78907684", audioB64 = "AAAA" })
  eq(okSend, true)
  c1.transport:flush()
  local c1SawError = false
  assert(pump({
    function() server:poll() end,
    function()
      local items = c1:poll()
      for _, it in ipairs(items or {}) do
        if it.kind == "error" and it.msg.reason:find("audio", 1, true) then c1SawError = true end
      end
    end,
    function() c2:poll() end,
  }, function() return c1SawError end, 2.0), "authority rejected audio payload with error")
  eq(c2.partyVoice.rxCount, beforeCount, "malicious audio frame was never broadcast")

  c1:close(); c2:close(); c3:close(); watchStream:close(); server:close()
end)

-- ---------------------------------------------------------------------------
-- 4. authWeb GET /api/voice and POST /api/voice bridged to TCP broadcast
-- ---------------------------------------------------------------------------

test("5. authWeb GET/POST /api/voice validates, broadcasts to TCP clients, and supports ?since= polling", function()
  local game = makeStubGame(4)
  local server = assert(Server.live(socket, 0, game, "127.0.0.1"))
  local tcpPort = assert(server:port())
  local now = 500.0
  local web = Web.listen(socket, {
    game = game,
    server = server,
    config = { role = "serve", webEnabled = true, webBind = "127.0.0.1", webPort = 0, maxPlayers = 4 },
    clock = function() return now end,
  })
  eq(web.state, "listening")
  local webPort = assert(web:port())

  local c1 = assert(Client.connect(socket, tcpPort, "Listener", "127.0.0.1", true, View.new(), 2))
  assert(pump({
    function() server:poll() end,
    function() c1:poll() end,
  }, function() return c1.playerId == 1 end, 2.0), "client connected")

  -- POST valid descriptor via authWeb
  local descJson = Web.jsonEncode(makeDescriptor({ seat = 2, senderName = "Moyuan" }))
  local req1 = ("POST /api/voice HTTP/1.1\r\nHost: 127.0.0.1:%d\r\nContent-Type: application/json\r\nContent-Length: %d\r\n\r\n%s")
    :format(webPort, #descJson, descJson)
  local st1, body1 = httpExchange(web, req1, function() server:poll(); c1:poll() end)
  eq(st1, 200, "POST descriptor 200: " .. tostring(body1))
  local r1 = assert(Web.jsonDecode(body1))
  eq(r1.ok, true)
  eq(r1.seq, 1)
  eq(r1.event.seat, 2)

  -- POST valid final via authWeb
  local finJson = Web.jsonEncode(makeFinal({ seat = 2, senderName = "Moyuan", utteranceId = "s2-web1", text = "HTTP桥接语音测试" }))
  local req2 = ("POST /api/voice HTTP/1.1\r\nHost: 127.0.0.1:%d\r\nContent-Type: application/json\r\nContent-Length: %d\r\n\r\n%s")
    :format(webPort, #finJson, finJson)
  local st2, body2 = httpExchange(web, req2, function() server:poll(); c1:poll() end)
  eq(st2, 200, "POST final 200: " .. tostring(body2))
  local r2 = assert(Web.jsonDecode(body2))
  eq(r2.ok, true)
  eq(r2.seq, 2)

  -- Confirm TCP client received both frames broadcast by POST /api/voice!
  assert(pump({
    function() server:poll() end,
    function() c1:poll() end,
  }, function() return c1.partyVoice and c1.partyVoice.rxCount >= 2 end, 2.0), "TCP client received HTTP-published voice")
  eq(c1.partyVoice:recent(0)[2].text, "HTTP桥接语音测试")

  -- GET /api/voice?since=0 and ?since=1
  local stG0, bodyG0 = httpExchange(web, ("GET /api/voice?since=0 HTTP/1.1\r\nHost: 127.0.0.1:%d\r\n\r\n"):format(webPort))
  eq(stG0, 200)
  local g0 = assert(Web.jsonDecode(bodyG0))
  eq(g0.ok, true)
  eq(g0.seq, 2)
  eq(#g0.descriptors, 1)
  eq(#g0.events, 2)

  local stG1, bodyG1 = httpExchange(web, ("GET /api/voice?since=1 HTTP/1.1\r\nHost: 127.0.0.1:%d\r\n\r\n"):format(webPort))
  eq(stG1, 200)
  local g1 = assert(Web.jsonDecode(bodyG1))
  eq(g1.ok, true)
  eq(g1.seq, 2)
  eq(#g1.events, 1)
  eq(g1.events[1].seq, 2)
  eq(g1.events[1].text, "HTTP桥接语音测试")

  -- POST forbidden audio payload -> 400
  local badAudioJson = Web.jsonEncode({ t = "partyVoice", v = 1, kind = "final", seat = 2, senderName = "Bad", utteranceId = "s2-bad", text = "hi", source = "voice", voiceHash = "172b78907684", audio = "RAWPCM" })
  local reqBad = ("POST /api/voice HTTP/1.1\r\nHost: 127.0.0.1:%d\r\nContent-Type: application/json\r\nContent-Length: %d\r\n\r\n%s")
    :format(webPort, #badAudioJson, badAudioJson)
  local stBad, bodyBad = httpExchange(web, reqBad)
  eq(stBad, 400, "audio payload rejected 400")
  local rBad = assert(Web.jsonDecode(bodyBad))
  eq(rBad.ok, false)

  -- POST missing seat -> 400
  local noSeatMsg = makeFinal()
  noSeatMsg.seat = nil
  local noSeatJson = Web.jsonEncode(noSeatMsg)
  local reqNoSeat = ("POST /api/voice HTTP/1.1\r\nHost: 127.0.0.1:%d\r\nContent-Type: application/json\r\nContent-Length: %d\r\n\r\n%s")
    :format(webPort, #noSeatJson, noSeatJson)
  local stNoSeat = httpExchange(web, reqNoSeat)
  eq(stNoSeat, 400, "missing seat rejected 400")

  -- POST rapid interim -> 200 then 429 throttled
  local int1 = Web.jsonEncode(makeInterim({ seat = 2, text = "正在说..." }))
  local reqInt1 = ("POST /api/voice HTTP/1.1\r\nHost: 127.0.0.1:%d\r\nContent-Type: application/json\r\nContent-Length: %d\r\n\r\n%s")
    :format(webPort, #int1, int1)
  eq((httpExchange(web, reqInt1)), 200)
  now = now + 0.05
  eq((httpExchange(web, reqInt1)), 429, "throttled interim returns 429")

  -- Wrong HTTP method -> 405
  eq((httpExchange(web, ("DELETE /api/voice HTTP/1.1\r\nHost: 127.0.0.1:%d\r\n\r\n"):format(webPort))), 405)

  c1:close(); web:close(); server:close()
end)

-- ---------------------------------------------------------------------------
-- 5. Client Play JSONL tx/rx relay + Saved Games path guard
-- ---------------------------------------------------------------------------

test("6. Client partyVoice relay guards Saved Games and bridges txPath -> authority -> rxPath", function()
  -- Saved Games path guard
  eq(Relay.pathAllowed("C:\\Users\\player\\Saved Games\\Hades II\\voice.jsonl"), false, "Saved Games refused")
  eq(Relay.pathAllowed("C:/Users/player/saved games/Hades II/voice.jsonl"), false, "lowercase slash Saved Games refused")
  eq(Relay.pathAllowed("Saved Games\\voice.jsonl"), false, "relative Saved Games refused")
  eq(Relay.pathAllowed("C:\\H2T\\tmp\\party_rx.jsonl"), true, "isolated path allowed")

  -- D040 Client.SEND whitelist includes partyVoice
  eq(Client.SEND.partyVoice, "voice")

  local tmpPrefix = (os.getenv("AGENT_SERVER_TMP") or os.getenv("TEMP") or ".") .. "\\h2t_pv_test_" .. tostring(math.floor(socket.gettime() * 1000))
  local txPath = tmpPrefix .. "_tx.jsonl"
  local rxPath = tmpPrefix .. "_rx.jsonl"
  os.remove(txPath); os.remove(rxPath)

  local game = makeStubGame(4)
  local server = assert(Server.live(socket, 0, game, "127.0.0.1"))
  local port = assert(server:port())

  local playGame = { ReadLocalInput = function() return { moveX = 0, moveY = 0, buttons = 0 } end }
  local p1 = Play.new(socket, {
    playerPort = port, serverAddress = "127.0.0.1", playerName = "Sender",
    connectSeconds = 2, welcomeSeconds = 2, partyVoiceTxPath = txPath,
  })
  local p2 = Play.new(socket, {
    playerPort = port, serverAddress = "127.0.0.1", playerName = "Receiver",
    connectSeconds = 2, welcomeSeconds = 2, partyVoiceRxPath = rxPath,
  })

  assert(pump({
    function() server:poll() end,
    function() p1:step(playGame, false) end,
    function() p2:step(playGame, false) end,
  }, function() return p1.seat == 1 and p2.seat == 2 end, 2.0), "both Play clients joined")

  -- Companion writes valid descriptor, malicious audio line (must be dropped), and valid final to txPath.
  local fh = assert(io.open(txPath, "wb"))
  fh:write(Relay.jsonEncode(makeDescriptor({ seat = 1, senderName = "Sender" })) .. "\n")
  fh:write(Relay.jsonEncode({ t = "partyVoice", v = 1, kind = "final", seat = 1, senderName = "Sender", utteranceId = "s1-evil", text = "bad", source = "voice", voiceHash = "172b78907684", wav = "RIFF" }) .. "\n")
  fh:write(Relay.jsonEncode(makeFinal({ seat = 1, senderName = "Sender", utteranceId = "s1-ok", text = "跨机客户端中继成功" })) .. "\n")
  fh:close()

  assert(pump({
    function() server:poll() end,
    function() p1:step(playGame, false) end,
    function() p2:step(playGame, false) end,
  }, function()
    return p2.partyVoice and p2.partyVoice.rxWritten >= 2
  end, 2.0), "txPath relayed through authority to rxPath")

  eq(p1.partyVoice.txCount, 2, "two valid lines sent")
  eq(p1.partyVoice.txRejected, 1, "malicious wav line rejected locally")

  local rfh = assert(io.open(rxPath, "rb"))
  local content = rfh:read("*a")
  rfh:close()
  local lines = {}
  for line in content:gmatch("[^\r\n]+") do
    lines[#lines + 1] = assert(Relay.jsonDecode(line))
  end
  eq(#lines, 2, "rxPath has 2 valid JSONL lines")
  eq(lines[1].kind, "voice_descriptor")
  eq(lines[1].seat, 1)
  eq(lines[2].kind, "final")
  eq(lines[2].text, "跨机客户端中继成功")
  eq(lines[2].seat, 1)

  if p1.client then p1.client:close() end
  if p2.client then p2.client:close() end
  server:close()
  os.remove(txPath); os.remove(rxPath)
end)

if failures > 0 then
  print(failures .. " failed (" .. passed .. " passed)")
  os.exit(1)
end

print(("all %d passed"):format(passed))
