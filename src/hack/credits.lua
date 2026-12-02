-- The end credits (片尾, M0 G13; D078, D041, D081-3; docs/story.md §3). Part
-- of the Game class. Authority only.
--
-- Retail (EndCredits01, encounter Story_EndCredits, EncounterData_Story.lua:
-- 2580-2712; PresentationBiomeI.lua:2215-2472):
--   SetupEndingCredits         input block EndingCredits, the scene's effects
--   RoomEntranceEndCredits     camera on the chariot, "the hero" hidden
--   TrueEndingFinale01         a dialogue (skipped when SessionMapState.
--                              SkipCreditsPreamble)
--   EndingCreditsPresentation  the song, EndCreditsExitTimer started, then the
--                              scroll: SpawnCredit for every entry, then
--                              notifyExistingWaiters("CreditsScrollEnded")
--   EndCreditsExitTimer        waits SongDuration, then CreditsScrollEnded,
--                              then CurrentRun.PlayedTrueEnding,
--                              GameState.ReachedTrueEnding, the sculpture
--                              cosmetic, Kill(CurrentRun.Hero) -> Hub
-- Every wait on that path is game time computed from data (CreditsData;
-- gameplay/credits_time.lua): the authority reaches CreditsScrollEnded and the
-- true ending at the same game time whether its window draws or not (D078),
-- so nothing here waits for a window. The scroll's measured length is read
-- back against the schedule (equal = the authority did not depend on
-- drawing).
--
-- Several seats: the scene hides "the hero" (a class C world presentation,
-- D081-3): every seat's hero is hidden, not only the representative's. The
-- night ends by retail Kill (a scripted end of the run, hack/down.lua).
--
-- State (D041): snap2 room.cr = { ph, el, dur } while in EndCredits01:
--   ph   finale (the room's scene before the scroll) | scroll | ended
--        (CreditsScrollEnded) | done (PlayedTrueEnding)
--   el   seconds of game time since the scroll began (after PreSongDelay)
--   dur  the schedule's scroll length
-- Each guest window plays the scroll from this state with retail's own
-- SpawnCredit (client/story_view.lua).
local CreditsTime = import("gameplay/credits_time.lua")
local Session = import("protocol/session.lua")

local Part = { methods = {} }
local Game = Part.methods

Part.ROOM = "EndCredits01"

local function mapLoad()
  local state = rom.game.SessionState
  return type(state) == "table" and state.MapLoads or nil
end

local function now()
  local g = rom.game
  return type(g._worldTime) == "number" and g._worldTime or os.clock()
end

local function authority(self) return self.session and Session.isAuthority(self.session) end

-- The credits state of this map load (nil elsewhere).
function Game:Credits()
  local cr = self.credits
  if cr and cr.load ~= mapLoad() then
    self.creditsLast = cr
    self.credits = nil
    return nil
  end
  if cr and cr.ph ~= "done" then
    local run = rom.game.CurrentRun
    if type(run) == "table" and run.PlayedTrueEnding then
      cr.ph, cr.doneAt = "done", now()
    end
  end
  return cr
end

function Game:CreditsSchedule()
  if not self.creditsSchedule then
    self.creditsSchedule = CreditsTime.schedule(rom.game.CreditsData) or false
  end
  return self.creditsSchedule or nil
end

-- Every seat's hero hidden: the scene's "the hero" is everyone (D081-3).
local function hideSeats(self, cr)
  local g = rom.game
  cr.hidden = {}
  local seats = {}
  for s in pairs(self.session and self.session.slots or {}) do seats[#seats + 1] = s end
  table.sort(seats)
  for _, s in ipairs(seats) do
    local hero = self:SeatHero(s)
    if type(hero) == "table" and hero.ObjectId and type(g.SetAlpha) == "function" then
      pcall(g.SetAlpha, { Id = hero.ObjectId, Fraction = 0, Duration = 0 })
      cr.hidden[#cr.hidden + 1] = s
    end
  end
end

-- The scene of this map load begins (whichever of the encounter's
-- SetupEndingCredits and the room's entrance runs first).
local function begin(self)
  local cr = self:Credits()
  if cr then return cr end
  cr = { ph = "finale", load = mapLoad(), startAt = now(), n = (self.creditsCount or 0) + 1 }
  self.creditsCount = cr.n
  self.credits = cr
  return cr
end

function Game:CreditsSetup(nextFn, ...)
  if authority(self) then begin(self) end
  return nextFn(...)
end

function Game:CreditsEntrance(nextFn, ...)
  local results = table.pack(nextFn(...))
  if authority(self) then hideSeats(self, begin(self)) end
  return table.unpack(results, 1, results.n)
end

-- EndingCreditsPresentation runs the whole scroll in its own task; it
-- returns right after notifyExistingWaiters("CreditsScrollEnded").
function Game:CreditsScroll(nextFn, ...)
  local cr = authority(self) and begin(self)
  if not cr then return nextFn(...) end
  local g = rom.game
  local sched = self:CreditsSchedule()
  cr.ph, cr.scrollAt, cr.scrollWall, cr.spawned = "scroll", now(), os.clock(), 0
  -- the scroll itself starts after retail's PreSongDelay wait
  cr.pre = sched and sched.pre or ((type(g.CreditsData) == "table" and g.CreditsData.PreSongDelay) or 0)
  local results = table.pack(nextFn(...))
  if self.credits == cr then cr.ph, cr.endedAt = "ended", now() end
  return table.unpack(results, 1, results.n)
end

function Game:CreditsHooks()
  return {
    { "SetupEndingCredits", function(nextFn, ...) return self:CreditsSetup(nextFn, ...) end },
    { "RoomEntranceEndCredits", function(nextFn, ...) return self:CreditsEntrance(nextFn, ...) end },
    { "EndingCreditsPresentation", function(nextFn, ...) return self:CreditsScroll(nextFn, ...) end },
    -- progress readback: retail's entries spawned so far (bypasses pure-visual
    -- CreateTextBox work on authority when authlean is enabled, D078/D079)
    { "SpawnCredit", function(nextFn, ...)
      local cr = self.credits
      if cr and cr.spawned then cr.spawned, cr.spawnedAt = cr.spawned + 1, now() end
      if authority(self) and type(self.AuthleanSpawnCredit) == "function" then
        return self:AuthleanSpawnCredit(nextFn, ...)
      end
      return nextFn(...)
    end },
  }
end

-- snap2 room.cr.
function Game:CreditsView()
  local cr = self:Credits()
  if not cr then return nil end
  local sched = self:CreditsSchedule()
  local view = { ph = cr.ph }
  if cr.scrollAt then
    local until_ = cr.endedAt or now()
    view.el = math.max(0, until_ - cr.scrollAt - (cr.pre or 0))
  end
  if sched then view.dur = sched.total - sched.pre end
  return view
end

local function fmt(v) return v and ("%.2f"):format(v) or "-" end

-- Readback: phase, the measured scroll and song against the schedule.
function Game:CreditsLines()
  local g = rom.game
  local cr = self:Credits() or self.creditsLast
  local sched = self:CreditsSchedule()
  local run, gs = type(g.CurrentRun) == "table" and g.CurrentRun or {}, type(g.GameState) == "table" and g.GameState or {}
  local line
  if cr then
    local scroll = cr.scrollAt and cr.endedAt and (cr.endedAt - cr.scrollAt) or nil
    -- progress: game seconds and wall seconds since the scroll began, entries spawned
    -- against the schedule's count at that game time (D078: drawing must not matter)
    local gameEl = cr.scrollAt and ((cr.endedAt or now()) - cr.scrollAt) or nil
    local wallEl = cr.scrollWall and (os.clock() - cr.scrollWall) or nil
    local due
    if sched and gameEl then
      due = 0
      for _, e in ipairs(sched.entries) do if e.start + sched.pre <= gameEl then due = due + 1 end end
    end
    line = ("credits n=%d ph=%s current=%s hidden=%s scrollSeconds=%s expected=%s doneAfterScroll=%s song=%s gameEl=%s wallEl=%s spawned=%s due=%s of=%s"):format(cr.n,
      cr.ph, tostring(cr == self.credits), cr.hidden and #cr.hidden > 0 and table.concat(cr.hidden, ",") or "-",
      fmt(scroll), fmt(sched and sched.total), fmt(cr.doneAt and cr.scrollAt and (cr.doneAt - cr.scrollAt)),
      tostring(sched and sched.song or "-"), fmt(gameEl), fmt(wallEl), tostring(cr.spawned or "-"), tostring(due or "-"),
      tostring(sched and #sched.entries or "-"))
  else
    line = "credits none"
  end
  return { line, ("creditsWorld playedTrueEnding=%s reachedTrueEnding=%s sculpture=%s"):format(tostring(run.PlayedTrueEnding == true),
    tostring(gs.ReachedTrueEnding == true),
    tostring(type(gs.WorldUpgrades) == "table" and gs.WorldUpgrades.Cosmetic_SunMoonTimeSculpture01 == true)) }
end

-- status.txt rows of the story scenes (M0 G11-G13): the Fated List's last
-- request and quest, the remembrance, the end credits.
function Game:StoryLines()
  local lines = {}
  if type(self.QuestLogLine) == "function" then
    for line in (self:QuestLogLine() .. "\n"):gmatch("([^\n]*)\n") do lines[#lines + 1] = (line:gsub("^%s+", "")) end
  end
  if type(self.FlashbackLines) == "function" then
    for _, line in ipairs(self:FlashbackLines()) do lines[#lines + 1] = line end
  end
  for _, line in ipairs(self:CreditsLines()) do lines[#lines + 1] = line end
  return lines
end

-- Console: story status [req=<token>].
function Game:StoryCommand(words)
  local req = words[#words] and words[#words]:match("^req=([%w_%-]+)$")
  local n = req and #words - 1 or #words
  local tail = req and (" req=" .. req) or ""
  if words[2] ~= "status" or n ~= 2 then return "ERR usage: story status" .. tail end
  return "OK story status" .. tail .. "\n  " .. table.concat(self:StoryLines(), "\n  ")
end

return Part
