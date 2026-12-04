-- Test package (D029; installed by tools/dual/plugin.ps1 as test/own_input.lua,
-- never part of the release mod): the guest's CLI input entry.
--
-- Command file (<USERPROFILE>\Hades2Together\own-input.txt, written by
-- `h2t.ps1 view input|script` and `trio input`): first line `<id>`, then one
-- segment per line `<moveX> <moveY> <buttons> <seconds> [<aimDegrees>]` (the
-- aim: D044, hack/aim.lua, stock angle frame; buttons: any action mask of
-- protocol/actions.lua, e.g. Rush = 8, Attack3 = 4). A segment may be
-- shorter than the 20 Hz sample period: its press edges still go out as
-- `taps` with the next sample (audit B #2). A new id replaces the running
-- script; `<id>` alone (no segments) stops it.
--
-- A scripted sample takes the path of a real pad (D037): Play sends it to the
-- authority with its seq, and Game:SubmitLocalPad gives the same sample to the
-- local stock pad sampler (hack/host_input.lua) that moves the own seat's
-- prediction (client/own_seat.lua).

local Aim = import("hack/aim.lua")
local HostInput = import("hack/host_input.lua")
local Own = import("client/own_seat.lua")
local Actions = import("protocol/actions.lua")

local OwnInput = {}

function OwnInput.parseCommand(text)
  if type(text) ~= "string" then return nil end
  local lines = {}
  for line in text:gmatch("[^\r\n]+") do
    if line:match("%S") then lines[#lines + 1] = line end
  end
  local id = tonumber(lines[1] and lines[1]:match("^%s*(%d+)%s*$"))
  if not id then return nil end
  local segments = {}
  for i = 2, #lines do
    local x, y, b, s, a = lines[i]:match("^%s*(%S+)%s+(%S+)%s+(%S+)%s+(%S+)%s*(%S*)%s*$")
    x, y, b, s = tonumber(x), tonumber(y), tonumber(b), tonumber(s)
    local aimX, aimY = 0, 0
    if a and a ~= "" then aimX, aimY = Aim.axes(tonumber(a)) end
    if not (x and y and b and s and aimX) or math.abs(x) > 1 or math.abs(y) > 1 or s < 0 or s > 600
        or not Actions.validMask(b) then
      return nil, "bad segment line " .. i
    end
    segments[#segments + 1] = { moveX = x, moveY = y, buttons = b, seconds = s, aimX = aimX, aimY = aimY }
  end
  return { id = id, segments = segments }
end

-- Reads the command file at most every 0.1 s; starts a script with a new id.
function OwnInput.poll(own, now, path)
  if now < (own.nextPoll or 0) then return end
  own.nextPoll = now + 0.1
  local file = io.open(path, "rb")
  if not file then return end
  local text = file:read("*a")
  file:close()
  local command, err = OwnInput.parseCommand(text)
  if not command then
    own.commandError = err
    return
  end
  if command.id == own.commandId then return end
  own.commandError = nil
  OwnInput.start(own, command, now)
  return true
end

function OwnInput.start(own, command, now)
  own.commandId = command.id
  own.segments, own.segment, own.segmentAt = command.segments, 1, now
  own.segmentFresh = true
  if #command.segments == 0 then
    own.segments = nil
    own.releasePending = true
  else
    own.releasePending = nil
  end
  Own.resetStats(own, command.id)
  own.lastInputAt, own.scriptStart = now, now
end

-- The scripted sample for now, or nil once the script is over (then once a
-- neutral sample so the authority and the local pad release).
function OwnInput.sample(own, now)
  local segments = own.segments
  if not segments then
    if own.releasePending then
      own.releasePending = nil
      own.scriptEnd, own.scriptHeld = now, 0
      return { moveX = 0, moveY = 0, buttons = 0, aimX = 0, aimY = 0 }, true
    end
    return nil
  end
  local seg = segments[own.segment]
  -- Press edges from the last sample's buttons through every segment passed
  -- since (a segment shorter than the sample period is not lost).
  local held, taps = own.scriptHeld or 0, nil
  if seg and own.segmentFresh then taps = Actions.edges(held, seg.buttons, taps); held = seg.buttons end
  own.segmentFresh = nil
  while seg and now - own.segmentAt >= seg.seconds do
    own.segmentAt = own.segmentAt + seg.seconds
    own.segment = own.segment + 1
    seg = segments[own.segment]
    own.segmentStarted = nil
    if seg then taps = Actions.edges(held, seg.buttons, taps); held = seg.buttons end
  end
  if not seg then
    own.segments, own.scriptEnd, own.scriptHeld = nil, now, 0
    return { moveX = 0, moveY = 0, buttons = 0, taps = taps }, true
  end
  own.scriptHeld = held
  return { moveX = seg.moveX, moveY = seg.moveY, buttons = seg.buttons, seconds = seg.seconds,
    aimX = seg.aimX, aimY = seg.aimY, taps = taps }
end

-- Play:scriptSample (client/play.lua asks for it every step): the CLI script
-- sample for this step, or nil (the local controls).
function OwnInput.playSample(play, now, menuOpen)
  local own = play.own
  OwnInput.poll(own, now, (os.getenv("USERPROFILE") or ".") .. "\\Hades2Together\\own-input.txt")
  local sample = OwnInput.sample(own, now)
  if sample and menuOpen then sample = { moveX = 0, moveY = 0, buttons = 0 } end -- taps dropped too
  return sample
end

-- Game:SubmitLocalPad: the scripted sample to the local stock pad sampler.
function OwnInput.submitLocalPad(game, state, seq)
  if not game.localPad then return false, "no local pad" end
  local frame = { seq = seq, moveX = state.moveX or 0, moveY = state.moveY or 0,
    aimX = state.aimX or 0, aimY = state.aimY or 0, buttons = state.buttons or 0 }
  return HostInput.submit(game, frame)
end

return OwnInput
