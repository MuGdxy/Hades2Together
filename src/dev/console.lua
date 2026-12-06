local Messages = import("protocol/messages.lua")
local Session = import("protocol/session.lua")
local Appearance = import("client/appearance.lua")

local Console = {}

-- Commands a package adds (the test package's env and enter, D029):
-- head -> function(console, words, handlers) returning the reply line. A
-- reload imports this module again, so the table starts empty each time.
Console.extensions = {}

function Console.extend(head, fn)
  Console.extensions[head] = fn
end

local function tokens(line)
  local out = {}
  for word in line:gmatch("%S+") do
    out[#out + 1] = word
  end
  return out
end

local function freshName(console)
  while true do
    console.fakeSerial = console.fakeSerial + 1
    local name = "Fake" .. tostring(console.fakeSerial)
    if not Session.findSeat(console.session, name) then
      return name
    end
  end
end

local function findSlot(session, token)
  local index = tonumber(token)
  if index and session.slots[index] then
    return index
  end
  return Session.findSeat(session, token)
end

local function roster(session)
  local parts = {}
  local seats = {}
  for index in pairs(session.slots) do
    seats[#seats + 1] = index
  end
  table.sort(seats)
  for _, index in ipairs(seats) do
    local slot = session.slots[index]
    local state = Session.slotOnline(slot) and "up" or "down"
    parts[#parts + 1] = index .. ":" .. slot.name .. ":" .. state
  end
  if #parts == 0 then
    return "none"
  end
  return table.concat(parts, " ")
end

function Console.new(session)
  return {
    session = session,
    fakeSerial = 0,
  }
end

function Console.roster(console)
  return roster(console.session)
end

local function parseIntentSample(words, startIdx)
  local mx = tonumber(words[startIdx] or "")
  local my = tonumber(words[startIdx + 1] or "")
  if type(mx) ~= "number" or type(my) ~= "number" or mx ~= mx or my ~= my then
    return nil, "usage: input <seat> <moveX> <moveY> [channel ...]"
  end
  if mx < -1 then mx = -1 elseif mx > 1 then mx = 1 end
  if my < -1 then my = -1 elseif my > 1 then my = 1 end
  local channels = {}
  for i = startIdx + 2, #words do
    channels[#channels + 1] = words[i]
  end
  return { moveX = mx, moveY = my, channels = channels }
end

local function submitSample(words, submitInput, maxPlayers)
  local seatText = words[2]
  local seat = seatText and seatText:match("^%d+$") and tonumber(seatText)
  if not Session.validSeat(seat, maxPlayers) then
    return "ERR input seat must be 1-" .. maxPlayers
  end
  local sample, errorMessage = parseIntentSample(words, 3)
  if not sample then return "ERR " .. errorMessage end
  if not submitInput then
    return "ERR input submission unavailable"
  end
  local ok, reason = submitInput(seat, sample)
  if not ok then
    return "ERR input " .. reason
  end
  return "OK input " .. seat
end

-- handlers (all optional): input(seat, sample), boon(seat, room, reward,
-- round, choice), command(words) for reward/exit/seatctx, game (the Game the
-- control queue serves, for Console.extensions).
function Console.execute(console, line, handlers)
  handlers = handlers or {}
  if type(line) ~= "string" then
    return "ERR empty"
  end
  if line:find("[\r\n]") then
    return "ERR expected one command per line"
  end
  line = line:gsub("^%s+", ""):gsub("%s+$", "")
  if line == "" then
    return "ERR empty"
  end

  local words = tokens(line)
  local head = words[1]
  local session = console.session

  if head == "help" then
    return "OK commands: help | status | players | player list | player add [name] | player remove <slot|name> | config [key] | enter [map]"
      .. " | env kill-all (test package)"
      .. " | reward list <seat> | reward take <seat> <rewardId> | reward choose <seat> <option>"
      .. " | exit start <seat> [door] | exit confirm <seat> | exit cancel <seat> | exit status"
      .. " | runclear status | runclear close <seat>"
      .. " | cutscene status | cutscene start [kind] [timeout] | cutscene done|skip <seat> [id]"
      .. " | talk use <seat> [npc] | talk advance <seat> | talk vote <seat> <k> | talk status"
      .. " | seatctx on|off|status|clear|integrity [seat] | seatctx representative lowest-live|<seat>"
      .. " | use <seat> [objectId|name] | use list <seat> | aggro status|clear|seed <n> | scale status | clone <name> <seat|identity|random>"
      .. " | wallet [seat] [resource ...] | wallet set <seat> <resource> <n> (test package)"
      .. " | buy start <seat> <WorldUpgrade> | buy confirm|cancel <seat> | buy status | gift <seat> <npc> <resource> [amount] | gift status"
      .. " | h2tsave status | h2tsave digests | h2tsave now [map]"
      .. " | appearance [status] | appearance <seat> <costume> [tint] | appearance <seat> tint <tint> | appearance <seat> clear"
      .. " | boon <seat> <room/reward/round> <option> (scoped form of reward choose) | input <seat> <moveX> <moveY> [channel ...]"
      .. "; player remove marks the seat offline; player add with the same name reconnects it"
  end

  if head == "input" then
    return submitSample(words, handlers.input, Session.capacity(session))
  end

  if head == "reward" then
    if not Session.isAuthority(session) or not handlers.command then return "ERR reward requires local authority" end
    return handlers.command(words)
  end

  -- D039 exit vote: handlers.command dispatches on words[1].
  if head == "exit" then
    if not Session.isAuthority(session) or not handlers.command then return "ERR exit requires local authority" end
    return handlers.command(words)
  end

  -- D061-2 per-seat run-clear screen (Game:RunClearCommand; testpkg may extend `runclear open`).
  if head == "runclear" and not Console.extensions.runclear then
    if not Session.isAuthority(session) or not handlers.command then return "ERR runclear requires local authority" end
    return handlers.command(words)
  end

  -- D093 locking cutscene / presentation global barrier (Game:CutsceneCommand).
  if head == "cutscene" then
    if not Session.isAuthority(session) or not handlers.command then return "ERR cutscene requires local authority" end
    return handlers.command(words)
  end

  -- D056/D057 dialogue: handlers.command dispatches on words[1] (Game:TalkCommand).
  if head == "talk" then
    if not Session.isAuthority(session) or not handlers.command then return "ERR talk requires local authority" end
    return handlers.command(words)
  end

  -- D047 seat context switch and readback (Game:SeatContextCommand).
  if head == "seatctx" then
    if not Session.isAuthority(session) or not handlers.command then return "ERR seatctx requires local authority" end
    return handlers.command(words)
  end

  -- perseat: a world purchase paid by every online seat (Game:WorldBuyCommand),
  -- a gift (a main story tier as a team event, Game:TeamGiftCommand).
  -- The story scenes (M0 G11-G13): questlog <seat> view|cashout <quest> | questlog status
  -- (Game:QuestLogCommand); story status (the remembrance and the end credits rows).
  if head == "questlog" or (head == "story" and not Console.extensions.story) then
    if not Session.isAuthority(session) or not handlers.command then return "ERR " .. head .. " requires local authority" end
    return handlers.command(words)
  end
  if head == "buy" or head == "gift" or head == "h2tsave" then
    if not Session.isAuthority(session) or not handlers.command then return "ERR buy requires local authority" end
    return handlers.command(words)
  end

  -- perseat: each seat's wallet and the world inventory (Game:WalletCommand).
  if head == "wallet" and not Console.extensions.wallet then
    if not Session.isAuthority(session) or not handlers.command then return "ERR wallet requires local authority" end
    return handlers.command(words)
  end

  -- D047 P5 a seat's use of any object (Game:UseCommand; the seat's Use press is the same function).
  if head == "use" then
    if not Session.isAuthority(session) or not handlers.command then return "ERR use requires local authority" end
    return handlers.command(words)
  end

  -- D088-4: whom a brand-new identity clones (Game:CloneCommand).
  if head == "clone" then
    if not Session.isAuthority(session) or not handlers.command then return "ERR clone requires local authority" end
    return handlers.command(words)
  end

  -- D058-7 enemy scale readback (Game:ScaleCommand).
  if head == "scale" then
    if not Session.isAuthority(session) or not handlers.command then return "ERR scale requires local authority" end
    return handlers.command(words)
  end

  -- D047 P5 enemy target choice readback (Game:AggroCommand).
  if head == "aggro" then
    if not Session.isAuthority(session) or not handlers.command then return "ERR aggro requires local authority" end
    return handlers.command(words)
  end

  -- Scoped form of "reward choose": routes through MpApi boonChoice.claim (D136 B1).
  if head == "boon" then
    local hasMp = type(handlers.mpApi) == "table" and type(handlers.mpApi.call) == "function"
    if not Session.isAuthority(session) or (not hasMp and not handlers.boon) then return "ERR boon requires local authority" end
    local seat = tonumber((words[2] or ""):match("^[1-9]%d*$") or "")
    local room, reward, round = Messages.boonScope(words[3])
    if #words ~= 4 or not Session.validSeat(seat, Session.capacity(session)) or not room
      or #words[4] > 128 or not words[4]:match("^[%w_]+$") then
      return "ERR usage: boon <seat> <room/reward/round> <option>"
    end
    local id, reason
    if hasMp then
      id, reason = handlers.mpApi.call("boonChoice", "claim", seat, room, reward, round, words[4])
    else
      id, reason = handlers.boon(seat, room, reward, round, words[4])
    end
    local request = "boon seat=" .. seat .. " opportunity=" .. words[3] .. " option=" .. words[4]
    if not id then return "ERR " .. request .. " " .. tostring(reason) end
    return "OK " .. request .. " instance=" .. id
  end

  -- D120 seat looks: the CLI choice of a seat's costume and outline tint
  -- (session.appearance, read by authority/server.lua into snap2 app).
  if head == "appearance" then
    if not Session.isAuthority(session) then return "ERR appearance requires local authority" end
    return Console.appearance(console, words)
  end

  if head == "status" then
    return string.format(
      "OK role=%s players=%d roster=%s",
      session.role,
      Session.count(session),
      roster(session)
    )
  end

  if head == "players" then
    return "OK " .. roster(session)
  end

  if head == "config" then
    local reqCfg = words[#words] and words[#words]:match("^req=([%w_%-]+)$")
    local n = reqCfg and #words - 1 or #words
    local tailCfg = reqCfg and (" req=" .. reqCfg) or ""
    local cfg = type(handlers.config) == "table" and handlers.config or (type(config) == "table" and config or {})
    local function fmtValue(v)
      if type(v) == "table" then
        local keys = {}
        for k in pairs(v) do keys[#keys + 1] = tostring(k) end
        table.sort(keys)
        local parts = {}
        for _, k in ipairs(keys) do
          local item = v[k]
          if type(item) == "table" then
            local arr = {}
            for i = 1, #item do arr[#arr + 1] = tostring(item[i]) end
            parts[#parts + 1] = k .. "=" .. (#arr > 0 and table.concat(arr, ",") or "{}")
          else
            parts[#parts + 1] = k .. "=" .. tostring(item)
          end
        end
        return table.concat(parts, ";")
      end
      return tostring(v)
    end
    if n == 1 then
      local keys = {}
      for k in pairs(cfg) do keys[#keys + 1] = tostring(k) end
      table.sort(keys)
      local out = { "OK config" .. tailCfg }
      for _, k in ipairs(keys) do
        out[#out + 1] = "  " .. k .. "=" .. fmtValue(cfg[k])
      end
      return table.concat(out, "\n")
    end
    if n == 2 and type(words[2]) == "string" and words[2]:match("^[A-Za-z_][%w_]*$") then
      local val = cfg[words[2]]
      if val == nil then
        return "ERR unknown config key " .. words[2] .. tailCfg
      end
      return "OK config " .. words[2] .. "=" .. fmtValue(val) .. tailCfg
    end
    return "ERR usage: config [key]" .. tailCfg
  end

  -- A trailing req=<id> (a test client's request id, tools/trio) is not part
  -- of the name; the reply carries it back.
  local req = head == "player" and words[#words] and words[#words]:match("^req=([%w_%-]+)$")
  if req then words[#words] = nil end
  local tail = req and (" req=" .. req) or ""

  if head == "player" and words[2] == "list" and #words == 2 then
    return "OK " .. roster(session) .. tail
  end

  if head == "player" and words[2] == "add" then
    local name
    if #words >= 3 then
      name = table.concat(words, " ", 3)
    else
      name = freshName(console)
    end
    local slot, how = Session.join(session, name)
    if not slot then
      return "ERR " .. tostring(how) .. tail
    end
    return string.format("OK %s %d %s", how, slot, name) .. tail
  end

  if head == "player" and words[2] == "remove" then
    if not words[3] then
      return "ERR name required" .. tail
    end
    local token = table.concat(words, " ", 3)
    local slot = findSlot(session, token)
    if not slot then
      return "ERR not found" .. tail
    end
    local name = session.slots[slot].name
    Session.release(session, slot, "offline-msg")
    return string.format("OK offline %d %s", slot, name) .. tail
  end

  local extension = Console.extensions[head]
  if extension then return extension(console, words, handlers) end
  return "ERR unknown command"
end

-- appearance [status]: every seat's resolved look; appearance <seat>
-- <costume> [tint] | <seat> tint <tint> | <seat> clear. costume: a catalog
-- id (default, arachne_a..arachne_h); tint: a name (emerald, ice, ...) or #RRGGBB.
function Console.appearance(console, words)
  local session = console.session
  local capacity = Session.capacity(session)
  local defaults = type(config) == "table" and config.seatAppearance or nil
  session.appearance = type(session.appearance) == "table" and session.appearance or {}
  local overrides = session.appearance
  if #words == 1 or (#words == 2 and words[2] == "status") then
    local parts = {}
    for seat = 1, capacity do
      parts[#parts + 1] = seat .. "=" .. Appearance.describe(Appearance.resolve(seat, { defaults = defaults, override = overrides[seat] }))
        .. (overrides[seat] and ":cli" or "")
    end
    return "OK appearance " .. table.concat(parts, " ")
  end
  local seat = tonumber((words[2] or ""):match("^[1-9]%d*$") or "")
  local usage = "ERR usage: appearance [status] | appearance <seat> <costume> [tint] | appearance <seat> tint <tint> | appearance <seat> clear"
  if not Session.validSeat(seat, capacity) or #words < 3 or #words > 4 then return usage end
  local choice = {}
  if words[3] == "clear" and #words == 3 then
    overrides[seat] = nil
    return "OK appearance " .. seat .. "=" .. Appearance.describe(Appearance.resolve(seat, { defaults = defaults }))
  elseif words[3] == "tint" and #words == 4 then
    choice.costume = overrides[seat] and overrides[seat].costume or nil
    choice.tint = words[4]
  else
    if not Appearance.validCostume(words[3]) then
      return "ERR appearance unknown costume " .. words[3] .. " (" .. table.concat(Appearance.COSTUME_ORDER, ",") .. ")"
    end
    choice.costume, choice.tint = words[3], words[4] or (overrides[seat] and overrides[seat].tint) or nil
  end
  if choice.tint ~= nil and not Appearance.color(choice.tint) then
    return "ERR appearance unknown tint " .. tostring(choice.tint) .. " (" .. table.concat(Appearance.TINT_ORDER, ",") .. " or #RRGGBB)"
  end
  overrides[seat] = choice
  return "OK appearance " .. seat .. "=" .. Appearance.describe(Appearance.resolve(seat, { defaults = defaults, override = choice }))
end

return Console
