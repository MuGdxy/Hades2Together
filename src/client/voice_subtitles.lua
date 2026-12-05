-- Pure-visual in-game partyVoice subtitle overlay (D040, D041, D065, D114/D128).
-- Renders player speech recognition (interim / final) and AI agent reply
-- subtitles from view.partyVoice on Combat_Menu_Overlay so subtitles stay
-- visible even while boon/upgrade screens hide Combat_UI.

local VoiceSubtitles = {
  GROUP = "Combat_Menu_Overlay",
  MAX_LINES = 2,
  LINE_Y = { 930, 972 },
  FONT = "LatoBold",
  FONT_SIZE = 24,
  WIDTH = 1100,
  OUTLINE_THICKNESS = 3,
  OUTLINE_COLOR = { 0.04, 0.04, 0.06, 1 },
  SHADOW_OFFSET = { 0, 2 },
  SHADOW_COLOR = { 0, 0, 0, 1 },
  INTERIM_TTL = 5.0,
  FINAL_TTL = 9.0,
  MAX_TEXT_BYTES = 220,
  COLOR_INTERIM = { 0.72, 0.86, 0.95, 0.92 },
  COLOR_AGENT = { 1.0, 0.90, 0.55, 1.0 },
  COLOR_HUMAN = { 0.78, 0.96, 1.0, 1.0 },
}

function VoiceSubtitles.new()
  return {
    relay = nil,
    lastSeq = 0,
    inst = nil,
    entries = {},
    slots = {},
    shown = false,
    created = 0,
    destroyed = 0,
    errors = 0,
    error = nil,
  }
end

local function present(g, id)
  return type(g) == "table" and type(id) == "number" and id > 0
    and type(g.IdExists) == "function" and g.IdExists({ Id = id }) == true
end

local function centerX(g)
  return type(g) == "table" and type(g.ScreenCenterX) == "number" and g.ScreenCenterX or 960
end

local function sanitizeText(raw)
  if type(raw) ~= "string" then return "" end
  local s = raw:gsub("[\r\n]+", " "):gsub("[%z\1-\31\127]", " "):gsub("^%s+", ""):gsub("%s+$", "")
  return s
end

local function utf8Truncate(s, maxBytes)
  if #s <= maxBytes then return s end
  local cut = maxBytes
  while cut > 0 do
    local b = s:byte(cut + 1)
    if not b or b < 0x80 or b >= 0xC0 then break end
    cut = cut - 1
  end
  return s:sub(1, cut) .. "..."
end

local function colorKey(c)
  return ("%.2f:%.2f:%.2f:%.2f"):format(c[1] or 1, c[2] or 1, c[3] or 1, c[4] or 1)
end

local function formatEntryLine(frame)
  local speaker = sanitizeText(frame.senderName)
  if speaker == "" then speaker = "P" .. tostring(frame.seat or "?") end
  speaker = utf8Truncate(speaker, 40)
  local text = utf8Truncate(sanitizeText(frame.text), VoiceSubtitles.MAX_TEXT_BYTES)
  if text == "" then return "" end
  return ("[%s] %s"):format(speaker, text)
end

local function destroySlot(state, g, slotIndex)
  local slot = state.slots[slotIndex]
  if not slot then return end
  local id = slot.id
  if present(g, id) then
    if type(g.DestroyTextBox) == "function" then pcall(g.DestroyTextBox, { Id = id }) end
    if type(g.Destroy) == "function" then pcall(g.Destroy, { Id = id }) end
    state.destroyed = (state.destroyed or 0) + 1
  end
  state.slots[slotIndex] = nil
end

function VoiceSubtitles.clearVisuals(state, g)
  if type(state) ~= "table" or type(state.slots) ~= "table" then return end
  local indices = {}
  for idx in pairs(state.slots) do indices[#indices + 1] = idx end
  table.sort(indices)
  for _, idx in ipairs(indices) do
    destroySlot(state, g, idx)
  end
  state.shown = false
end

function VoiceSubtitles.reset(state, g)
  if type(state) ~= "table" then return end
  VoiceSubtitles.clearVisuals(state, g)
  state.entries = {}
  state.lastSeq = 0
  state.relay = nil
  state.inst = nil
end

local function removeMatchingInterim(entries, utteranceId, seat)
  for i = #entries, 1, -1 do
    local e = entries[i]
    if e.kind == "interim" then
      local sameUid = type(utteranceId) == "string" and utteranceId ~= "" and e.utteranceId == utteranceId
      local sameSeat = seat ~= nil and e.seat == seat
      if sameUid or sameSeat then
        table.remove(entries, i)
      end
    end
  end
end

local function findInterimIndex(entries, utteranceId, seat)
  for i, e in ipairs(entries) do
    if e.kind == "interim" then
      local sameUid = type(utteranceId) == "string" and utteranceId ~= "" and e.utteranceId == utteranceId
      local sameSeat = seat ~= nil and e.seat == seat
      if sameUid or sameSeat then return i end
    end
  end
  return nil
end

local function evictOldest(entries)
  while #entries > VoiceSubtitles.MAX_LINES do
    table.remove(entries, 1)
  end
end

local function ingestFrame(state, frame, now)
  if type(frame) ~= "table" then return end
  local kind = frame.kind
  if kind == "voice_descriptor" then return end
  local uid = type(frame.utteranceId) == "string" and frame.utteranceId ~= "" and frame.utteranceId or nil
  local seat = frame.seat

  if kind == "interim" then
    local rawText = sanitizeText(frame.text)
    if frame.done == true and rawText == "" then
      removeMatchingInterim(state.entries, uid, seat)
      return
    end
    local line = formatEntryLine(frame)
    if line == "" then return end
    local item = {
      kind = "interim",
      utteranceId = uid,
      seat = seat,
      source = frame.source or "voice",
      text = line,
      color = VoiceSubtitles.COLOR_INTERIM,
      sig = colorKey(VoiceSubtitles.COLOR_INTERIM) .. "|" .. line,
      expiresAt = now + VoiceSubtitles.INTERIM_TTL,
    }
    local idx = findInterimIndex(state.entries, uid, seat)
    if idx then
      state.entries[idx] = item
    else
      state.entries[#state.entries + 1] = item
      evictOldest(state.entries)
    end
  elseif kind == "final" then
    removeMatchingInterim(state.entries, uid, seat)
    local line = formatEntryLine(frame)
    if line == "" then return end
    local color = (frame.source == "agent") and VoiceSubtitles.COLOR_AGENT or VoiceSubtitles.COLOR_HUMAN
    state.entries[#state.entries + 1] = {
      kind = "final",
      utteranceId = uid,
      seat = seat,
      source = frame.source or "voice",
      text = line,
      color = color,
      sig = colorKey(color) .. "|" .. line,
      expiresAt = now + VoiceSubtitles.FINAL_TTL,
    }
    evictOldest(state.entries)
  end
end

local function consumePartyVoice(state, partyVoice, now)
  if type(partyVoice) ~= "table" or type(partyVoice.recent) ~= "function" then return end
  if state.relay ~= partyVoice then
    state.relay = partyVoice
    state.lastSeq = 0
  end
  local ringSeq = type(partyVoice.ring) == "table" and tonumber(partyVoice.ring.seq) or nil
  if ringSeq ~= nil and ringSeq < (state.lastSeq or 0) then
    state.lastSeq = 0
  end
  local ok, frames = pcall(partyVoice.recent, partyVoice, state.lastSeq or 0)
  if not ok or type(frames) ~= "table" then return end
  if ringSeq ~= nil then
    if ringSeq > (state.lastSeq or 0) then state.lastSeq = ringSeq end
  else
    for _, f in ipairs(frames) do
      if type(f) == "table" and type(f.seq) == "number" and f.seq > (state.lastSeq or 0) then
        state.lastSeq = f.seq
      end
    end
  end
  for _, f in ipairs(frames) do
    ingestFrame(state, f, now)
  end
end

local function pruneExpired(entries, now)
  for i = #entries, 1, -1 do
    if now >= (entries[i].expiresAt or 0) then
      table.remove(entries, i)
    end
  end
end

local function renderSlot(state, g, slotIndex, entry)
  local slot = state.slots[slotIndex]
  local id = slot and slot.id or nil
  local y = VoiceSubtitles.LINE_Y[slotIndex] or VoiceSubtitles.LINE_Y[#VoiceSubtitles.LINE_Y]
  if not present(g, id) then
    id = g.CreateScreenObstacle({
      Name = "BlankObstacle",
      Group = VoiceSubtitles.GROUP,
      X = centerX(g),
      Y = y,
      H2TView = true,
    })
    if not present(g, id) then
      state.slots[slotIndex] = nil
      return false
    end
    slot = { id = id, sig = nil }
    state.slots[slotIndex] = slot
    state.created = (state.created or 0) + 1
  end
  if slot.sig == entry.sig then return true end
  if slot.sig ~= nil and type(g.DestroyTextBox) == "function" then
    pcall(g.DestroyTextBox, { Id = id })
  end
  g.CreateTextBox({
    Id = id,
    RawText = entry.text,
    Font = VoiceSubtitles.FONT,
    FontSize = VoiceSubtitles.FONT_SIZE,
    Justification = "Center",
    Color = entry.color,
    OutlineThickness = VoiceSubtitles.OUTLINE_THICKNESS,
    OutlineColor = VoiceSubtitles.OUTLINE_COLOR,
    ShadowOffset = VoiceSubtitles.SHADOW_OFFSET,
    ShadowColor = VoiceSubtitles.SHADOW_COLOR,
    Width = VoiceSubtitles.WIDTH,
    Group = VoiceSubtitles.GROUP,
    AutoSetDataProperties = false,
  })
  slot.sig = entry.sig
  return true
end

function VoiceSubtitles.update(state, g, partyVoice, now, inst)
  if type(state) ~= "table" then return end
  now = type(now) == "number" and now or os.clock()

  if state.inst ~= inst then
    VoiceSubtitles.clearVisuals(state, g)
    state.inst = inst
  end

  consumePartyVoice(state, partyVoice, now)
  pruneExpired(state.entries, now)

  if #state.entries == 0 then
    if state.shown or next(state.slots) ~= nil then
      VoiceSubtitles.clearVisuals(state, g)
    end
    return
  end

  if type(g) ~= "table" or type(g.CreateScreenObstacle) ~= "function" or type(g.CreateTextBox) ~= "function" then
    state.shown = false
    return
  end

  local ok, err = pcall(function()
    local anyRendered = false
    for i = 1, VoiceSubtitles.MAX_LINES do
      local entry = state.entries[i]
      if entry then
        if renderSlot(state, g, i, entry) then anyRendered = true end
      else
        destroySlot(state, g, i)
      end
    end
    state.shown = anyRendered
  end)
  if not ok then
    state.errors = (state.errors or 0) + 1
    state.error = tostring(err)
  end
end

return VoiceSubtitles
