-- The end credits' scroll schedule (M0 G13, docs/story.md). Pure: reads a
-- CreditsData table (retail CreditsData.lua after RunData.lua:1213 resolved
-- the formats' inheritance), no game calls.
--
-- Retail EndingCreditsPresentation (PresentationBiomeI.lua:2346-2384) waits
-- PreSongDelay, then runs SpawnCredit (2386-2437) for every entry of
-- ScrollingCredits in order and notifies CreditsScrollEnded at the end. Every
-- wait of SpawnCredit is game time computed from the data:
--   Delay                          before the entry
--   SetScrollSpeed                 changes the speed from this entry on
--   a Graphic                      SpacingY / speed
--   a Format (known)               spacing / speed, spacing = SpacingY of the
--                                  entry or its format; a left name column
--                                  not followed by a right one takes
--                                  Formats.ColumnRight.SpacingY; 0: no wait
--   an unknown or missing Format   nothing after the Delay
-- So the scroll's length is a property of the data, not of drawing: the
-- authority reaches CreditsScrollEnded at the same game time whether its
-- window renders or not (D078), and a guest that starts late can tell which
-- entries have already gone by.
local CreditsTime = {}

-- The wait of SpawnCredit after the entry's Delay (seconds) and the speed in
-- effect after it.
local function after(data, credit, nextCredit, speed)
  if credit.SetScrollSpeed ~= nil then speed = credit.SetScrollSpeed end
  if credit.Graphic ~= nil then
    return (credit.SpacingY or 0) / speed, speed
  end
  local formats = type(data.Formats) == "table" and data.Formats or {}
  local format = credit.Format ~= nil and formats[credit.Format] or nil
  if format == nil then return 0, speed end
  local spacing = credit.SpacingY or format.SpacingY or 0
  if nextCredit ~= nil and credit.Format == "CreditName_Left" and nextCredit.Format ~= "CreditName_Right" then
    spacing = (formats.ColumnRight and formats.ColumnRight.SpacingY) or 0
  end
  if spacing == 0 then return 0, speed end
  return spacing / speed, speed
end

-- The schedule: { pre = PreSongDelay, entries = { { start, spawn, finish } },
-- total = seconds from the start of EndingCreditsPresentation's wait to
-- CreditsScrollEnded, song = SongDuration }. start: when SpawnCredit of the
-- entry begins (its Delay included); spawn: when it creates its graphic or
-- text (after the Delay); finish: when it returns. Times are seconds after
-- the PreSongDelay wait. Returns nil and why when the data cannot be read
-- (a credit before any SetScrollSpeed would divide by nil in retail too).
function CreditsTime.schedule(data)
  if type(data) ~= "table" or type(data.ScrollingCredits) ~= "table" then return nil, "no CreditsData.ScrollingCredits" end
  local credits = data.ScrollingCredits
  local t, speed, entries = 0, nil, {}
  for i, credit in ipairs(credits) do
    local start = t
    t = t + (credit.Delay or 0)
    local spawn = t
    local needsSpeed = credit.Graphic ~= nil or (credit.Format ~= nil and type(data.Formats) == "table" and data.Formats[credit.Format] ~= nil)
    local s = credit.SetScrollSpeed or speed
    if needsSpeed and type(s) ~= "number" then return nil, ("credit %d moves before any SetScrollSpeed"):format(i) end
    local wait
    wait, speed = after(data, credit, credits[i + 1], s)
    t = t + wait
    entries[i] = { start = start, spawn = spawn, finish = t }
  end
  return { pre = data.PreSongDelay or 0, entries = entries, total = (data.PreSongDelay or 0) + t, song = data.SongDuration }
end

-- The first entry whose SpawnCredit has not begun `elapsed` seconds after
-- the PreSongDelay wait (a late guest begins there), and how long until it
-- begins. Past the last entry: #entries + 1, 0.
function CreditsTime.resume(sched, elapsed)
  for i, e in ipairs(sched.entries) do
    if e.start >= elapsed then return i, e.start - elapsed end
  end
  return #sched.entries + 1, 0
end

return CreditsTime
