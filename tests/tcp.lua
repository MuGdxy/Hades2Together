return function(test, eq)
  local Codec = import("protocol/codec.lua")
  local Messages = import("protocol/messages.lua")
  local Tcp = import("net/tcp.lua")
  local Transport = dofile("tests/lib/transport.lua")

  local function stub()
    local socket = { incoming = "", sent = "", sendLimit = math.huge }
    function socket:settimeout(timeout)
      eq(timeout, 0)
      return true
    end
    function socket:receive(count)
      local bytes = self.incoming:sub(1, count)
      self.incoming = self.incoming:sub(#bytes + 1)
      if #bytes == count then
        return bytes
      end
      return nil, "timeout", bytes
    end
    function socket:send(data)
      local bytes = data:sub(1, math.min(self.sendLimit, #data))
      self.sent = self.sent .. bytes
      if #bytes == #data then
        return #bytes
      end
      return nil, "timeout", #bytes
    end
    function socket:close()
      self.closed = true
    end
    return socket
  end

  -- D079: the connect guard comes from config.connectSeconds (default 10 s, was 2 s).
  test("a background connect is bounded by the configured guard, not by 2 s", function()
    local function api(at)
      local made = {}
      return {
        gettime = function() return at end,
        tcp = function()
          local socket = { settimeouts = {} }
          function socket:settimeout(t) self.settimeouts[#self.settimeouts + 1] = t; return true end
          function socket:connect() return nil, "timeout" end
          function socket:close() self.closed = true end
          function socket:receive() return nil, "timeout", "" end
          function socket:send(data) return #data end
          made[#made + 1] = socket
          return socket
        end,
      }, made
    end
    local a = api(100)
    local stream = assert(Tcp.connect(a, 1, "127.0.0.1", true))
    eq(stream.connectBy, 100 + Tcp.CONNECT_SECONDS, "default guard")
    eq(Tcp.CONNECT_SECONDS >= 10, true)
    local b = api(100)
    eq(assert(Tcp.connect(b, 1, "127.0.0.1", true, 25)).connectBy, 125, "configured guard")
    eq(Tcp.connectSeconds(-1), Tcp.CONNECT_SECONDS); eq(Tcp.connectSeconds(0 / 0), Tcp.CONNECT_SECONDS)
  end)

  test("TCP preserves split headers and bodies and partial writes", function()
    local sender, receiver = stub(), stub()
    local tx, rx = assert(Tcp.attach(sender)), assert(Tcp.attach(receiver))
    eq(#Transport.check(tx), 0)
    sender.sendLimit = 2
    assert(tx:send(Messages.hello("First")))
    assert(tx:send(Messages.hello("Second")))
    local badOk, badErr = tx:send("hello", Messages.hello("Legacy3Arg"))
    eq(badOk, nil, "legacy 3-arg send rejected")
    eq(type(badErr), "string")

    local function transfer(maxBytes)
      sender.sendLimit = maxBytes
      tx:flush()
      receiver.incoming, sender.sent = sender.sent, ""
      return rx:drain()
    end
    eq(#transfer(2), 0) -- first half of the length
    eq(#transfer(5), 0) -- rest of the length and start of the body
    local frames = transfer(1000)
    eq(#frames, 2)
    eq(frames[1].kind, "hello")
    eq(frames[1].msg.name, "First")
    eq(frames[2].msg.name, "Second")
    eq(#rx:drain(), 0)
    rx:close()
    eq(receiver.closed, true)
  end)

  test("TCP bounds message work and rejects a bad length or body", function()
    local socket = stub()
    local stream = assert(Tcp.attach(socket))
    for _ = 1, 17 do
      assert(stream:send(Messages.hello("A")))
    end
    stream:flush()
    socket.incoming = socket.sent
    local frameBytes = #socket.sent / 17
    local saved = Tcp.READ_BYTES
    Tcp.READ_BYTES = 16 * frameBytes -- the read budget is in bytes
    eq(#stream:drain(), 16)
    Tcp.READ_BYTES = saved
    eq(#stream:drain(), 1)
    socket.incoming = string.char(0, 1, 0, 1)
    eq(#stream:drain(), 0)
    eq(stream.closed, "invalid frame length")
    eq(socket.closed, true)

    socket = stub()
    stream = assert(Tcp.attach(socket))
    socket.incoming = string.char(0, 0, 0, 1) .. "!"
    eq(#stream:drain(), 0)
    eq(stream.closed, "invalid encoded message")
  end)

  test("codec rejects malformed decimal lengths, non-finite numbers and deep data", function()
    for _, data in ipairs({
      "s1.5:abc",
      "a1e3;",
      "o2;s1:as1:bs1:az",
      "n1e999;",
      string.rep("a1;", 26) .. "z",
      string.rep("z", Codec.MAX_BYTES + 1),
    }) do
      local value, err = Codec.decode(data)
      eq(value, nil)
      eq(type(err), "string")
    end
  end)

  test("TCP enables tcp-nodelay, coalesces multi-frame flushes and supports sendEncoded", function()
    local sender, receiver = stub(), stub()
    sender.opts, sender.sendCalls = {}, 0
    function sender:setoption(opt, val) self.opts[opt] = val; return true end
    local origSend = sender.send
    function sender:send(data)
      self.sendCalls = self.sendCalls + 1
      return origSend(self, data)
    end
    local tx, rx = assert(Tcp.attach(sender)), assert(Tcp.attach(receiver))
    eq(sender.opts["tcp-nodelay"], true, "Tcp.attach enables tcp-nodelay")
    assert(tx:send(Messages.hello("One")))
    assert(tx:sendEncoded("hello", Codec.encode(Messages.hello("Two"))))
    assert(tx:send(Messages.hello("Three")))
    tx:flush()
    eq(sender.sendCalls, 1, "3 queued frames coalesced into 1 socket:send syscall")
    receiver.incoming = sender.sent
    local frames = rx:drain()
    eq(#frames, 3)
    eq(frames[1].msg.name, "One")
    eq(frames[2].msg.name, "Two")
    eq(frames[3].msg.name, "Three")
  end)

  test("Codec.appendObjectField appends a field without re-encoding the base object", function()
    local base = { t = "snap2", tick = 42, room = "F_Combat10" }
    local encoded = Codec.encode(base)
    local withOwn = Codec.appendObjectField(encoded, "own", { s = 2, v = 5 })
    eq(type(withOwn), "string")
    local decoded, err = Codec.decode(withOwn)
    eq(err, nil)
    eq(decoded.t, "snap2")
    eq(decoded.tick, 42)
    eq(decoded.room, "F_Combat10")
    eq(decoded.own.s, 2)
    eq(decoded.own.v, 5)
    eq(Codec.appendObjectField(Codec.encode({ 1, 2, 3 }), "own", 1), nil, "rejects array")
  end)
end
