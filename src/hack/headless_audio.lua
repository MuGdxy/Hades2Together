-- Authority headless audio semantic stub for /DisableAudio=true (D111 / M5.2).
-- Part of the Game class (hack/game.lua). Authority only.
--
-- Why this exists (docs/research/headless-authority.md §1.3):
--   When Hades2.exe runs with /DisableAudio=true, sgg::AudioManager::mState is 0
--   so native sgg::ScriptAction::PlaySpeech (0x215870) returns 0. Retail
--   AudioLogic.lua:840 guards `if playedSpeechId > 0 then ... waitUntil(line.Cue) ... end`,
--   meaning returning 0 avoids hanging on waitUntil(line.Cue) BUT silently skips
--   GameState.SpeechRecord[line.Cue], CurrentRun.SpeechRecord, OnLinePlayedSomething,
--   PlayedThreadedFunctionName, PostLineEvents, and PostLineFunctionName!
--
-- Behavior:
--   - Default (config.headlessAudioStub == false and engine DisableAudio ~= true):
--     100% disabled (HeadlessAudioHooks() returns {}, zero hooks installed, zero
--     behavior change for ordinary clients and existing tests).
--   - Enabled (config.headlessAudioStub == true OR engine GetConfigOptionValue("DisableAudio") == true):
--     Wraps PlaySpeech at Hooks priority 56 (after worldView=50 captures ev2 speech
--     for guests and suppresses authority subtitles). Calls nextFn(...); if retail
--     returns a positive speechId, returns it untouched. Only when retail returns
--     0 (or nil) for a real cue (non-empty, not "/EmptyCue"), returns a monotonic
--     synthetic speechId >= 900001 and schedules next-frame notifyExistingWaiters(cue)
--     so AudioLogic.lua:840-905 completes with 100% retail semantics and zero hang.

local Session = import("protocol/session.lua")

local Part = { methods = {} }
local Game = Part.methods

local SYNTHETIC_ID_BASE = 900000
local NEXT_FRAME_WAIT = 0.016

local function stateOf(self)
  local st = self.headlessAudio
  if not st then
    st = {
      nextId = SYNTHETIC_ID_BASE,
      stubbed = 0,
      notified = 0,
      stopped = 0,
      passthrough = 0,
      pending = {},
      byId = {},
    }
    self.headlessAudio = st
  end
  return st
end

-- Probe engine /DisableAudio=true safely (never errors if absent or strict test mock).
local function engineDisableAudio(g)
  if type(g) ~= "table" or type(g.GetConfigOptionValue) ~= "function" then
    return false
  end
  local ok, val = pcall(g.GetConfigOptionValue, { Name = "DisableAudio" })
  return ok and val == true
end

local function isEnabled(self, g, cfg)
  if not self.session or not Session.isAuthority(self.session) then
    return false
  end
  local c = cfg ~= nil and cfg or config
  if type(c) == "table" and c.headlessAudioStub == true then
    return true
  end
  return engineDisableAudio(g)
end

local function finishEntry(g, st, entry)
  if not entry or entry.notified then
    return false
  end
  entry.notified = true
  st.byId[entry.id] = nil
  st.notified = (st.notified or 0) + 1
  if type(g) == "table" and type(g.notifyExistingWaiters) == "function" then
    pcall(g.notifyExistingWaiters, entry.cue)
  end
  return true
end

function Game:HeadlessAudioEnabled()
  return isEnabled(self, rom and rom.game, config)
end

-- Flush any pending synthetic speech cues scheduled before this frame (fallback
-- for environments without retail thread/wait, and safety net for missed wakes).
function Game:FlushHeadlessAudio()
  local st = self.headlessAudio
  if not st or #st.pending == 0 then
    return 0
  end
  local g = rom and rom.game
  local flushed = 0
  local keep = {}
  for i = 1, #st.pending do
    local entry = st.pending[i]
    if not entry.notified then
      if entry.ready then
        if finishEntry(g, st, entry) then
          flushed = flushed + 1
        end
      else
        -- Defer by one Step so PlaySpeech's caller enters waitUntil(line.Cue) first.
        entry.ready = true
        keep[#keep + 1] = entry
      end
    end
  end
  st.pending = keep
  return flushed
end

function Game:HeadlessAudioPlaySpeech(nextFn, args, ...)
  local ret = table.pack(nextFn(args, ...))
  local speechId = ret[1]
  local g = rom and rom.game
  if not isEnabled(self, g, config) then
    return table.unpack(ret, 1, ret.n)
  end
  if type(speechId) == "number" and speechId > 0 then
    local st = stateOf(self)
    st.passthrough = (st.passthrough or 0) + 1
    return table.unpack(ret, 1, ret.n)
  end
  local cue = type(args) == "table" and args.Name or nil
  if type(cue) ~= "string" or cue == "" or cue == "/EmptyCue" then
    return table.unpack(ret, 1, ret.n)
  end

  local st = stateOf(self)
  st.nextId = (st.nextId or SYNTHETIC_ID_BASE) + 1
  local sid = st.nextId
  st.stubbed = (st.stubbed or 0) + 1

  local entry = {
    id = sid,
    cue = cue,
    notified = false,
    ready = false,
  }
  st.byId[sid] = entry
  st.pending[#st.pending + 1] = entry

  -- Preferred next-frame wake on retail scheduler: thread() runs up to wait()
  -- and yields immediately, allowing AudioLogic.lua:883 to enter waitUntil(cue)
  -- before notifyExistingWaiters(cue) fires on the next tick.
  if type(g) == "table" and type(g.thread) == "function" and type(g.wait) == "function" then
    g.thread(function()
      g.wait(NEXT_FRAME_WAIT, "H2THeadlessAudioWake")
      finishEntry(g, st, entry)
    end)
  end

  return sid
end

function Game:HeadlessAudioStopSpeech(nextFn, args, ...)
  local st = self.headlessAudio
  if st and type(args) == "table" and type(args.Id) == "number" then
    local entry = st.byId[args.Id]
    if entry and not entry.notified then
      st.stopped = (st.stopped or 0) + 1
      finishEntry(rom and rom.game, st, entry)
      return nil
    end
  end
  return nextFn(args, ...)
end

function Game:HeadlessAudioHooks()
  if not self:HeadlessAudioEnabled() then
    return {}
  end
  return {
    { "PlaySpeech", function(nextFn, ...)
      return self:HeadlessAudioPlaySpeech(nextFn, ...)
    end },
    { "StopSpeech", function(nextFn, ...)
      return self:HeadlessAudioStopSpeech(nextFn, ...)
    end },
  }
end

function Game:HeadlessAudioLine()
  local st = stateOf(self)
  return ("headlessAudio enabled=%s stubbed=%d notified=%d stopped=%d passthrough=%d pending=%d"):format(
    tostring(self:HeadlessAudioEnabled()),
    st.stubbed or 0,
    st.notified or 0,
    st.stopped or 0,
    st.passthrough or 0,
    #st.pending
  )
end

Part.SYNTHETIC_ID_BASE = SYNTHETIC_ID_BASE
Part.engineDisableAudio = engineDisableAudio

return Part
