-- src/core/audio_decouple.lua
-- D137 §7.2 Deterministic Audio Narrative Decoupling (Opus F-04 / V-08).
--
-- Replaces retail Content/Scripts/AudioLogic.lua:840-875 conditional writes
-- gated on engine audio handle `if playedSpeechId > 0 then`.
--
-- Layer-2 invariant:
--   Whether a voice cue or TextLines entry is recorded into GameState.SpeechRecord,
--   GameState.SpeechRecordLastRun, CurrentRun.SpeechRecord, CurrentRoom.SpeechRecord,
--   PlayedRandomLines, SpeechRecordContexts, or TextLinesRecord depends ONLY on
--   authoritative state S_auth and static knowledge K — NEVER on audio channel
--   handle `playedSpeechId`.
--   Layer-3 audio playback (env.PlaySpeech) is a read-only projection whose return
--   value (0 in headless/muted mode, >0 in headed mode) never alters Layer-2 state.

local AudioDecouple = {}

AudioDecouple.VERSION = 1

local function ensureTable(parent, key)
  if type(parent[key]) ~= "table" then
    parent[key] = {}
  end
  return parent[key]
end

local function getEnv(ctx)
  if type(ctx) ~= "table" then return nil end
  if type(ctx.env) == "table" then return ctx.env end
  if type(ctx.sim) == "table" and type(ctx.sim.env) == "table" then return ctx.sim.env end
  return nil
end

local function getClock(ctx)
  if type(ctx) ~= "table" then return nil end
  if type(ctx.clock) == "table" then return ctx.clock end
  if type(ctx.sim) == "table" and type(ctx.sim.clock) == "table" then return ctx.sim.clock end
  return nil
end

local function getState(ctx)
  if type(ctx) ~= "table" then return {} end
  ctx.state = type(ctx.state) == "table" and ctx.state or {}
  local s = ctx.state
  s.GameState = type(s.GameState) == "table" and s.GameState or {}
  s.CurrentRun = type(s.CurrentRun) == "table" and s.CurrentRun or {}
  s.CurrentRun.Hero = type(s.CurrentRun.Hero) == "table" and s.CurrentRun.Hero or {}
  s.CurrentRun.CurrentRoom = type(s.CurrentRun.CurrentRoom) == "table" and s.CurrentRun.CurrentRoom or {}
  return s
end

local function checkRequirements(state, reqs)
  if type(reqs) ~= "table" then return true end
  local gs = state.GameState or {}
  local flags = gs.Flags or {}
  local speechRec = gs.SpeechRecord or {}
  local textRec = gs.TextLinesRecord or {}

  if type(reqs.RequiredTrueFlags) == "table" then
    for i = 1, #reqs.RequiredTrueFlags do
      if not flags[reqs.RequiredTrueFlags[i]] then return false end
    end
  end
  if type(reqs.RequiredFalseFlags) == "table" then
    for i = 1, #reqs.RequiredFalseFlags do
      if flags[reqs.RequiredFalseFlags[i]] then return false end
    end
  end
  if type(reqs.RequiredPlayed) == "table" then
    for i = 1, #reqs.RequiredPlayed do
      local c = reqs.RequiredPlayed[i]
      if not (speechRec[c] and speechRec[c] > 0) then return false end
    end
  end
  if type(reqs.RequiredFalsePlayed) == "table" then
    for i = 1, #reqs.RequiredFalsePlayed do
      local c = reqs.RequiredFalsePlayed[i]
      if speechRec[c] and speechRec[c] > 0 then return false end
    end
  end
  if type(reqs.RequiredTextLines) == "table" then
    for i = 1, #reqs.RequiredTextLines do
      if not textRec[reqs.RequiredTextLines[i]] then return false end
    end
  end
  if type(reqs.RequiredFalseTextLines) == "table" then
    for i = 1, #reqs.RequiredFalseTextLines do
      if textRec[reqs.RequiredFalseTextLines[i]] then return false end
    end
  end
  if type(reqs.predicate) == "function" then
    if reqs.predicate(state) ~= true then return false end
  end
  return true
end

-- Pure deterministic eligibility predicate over (S_auth, K) ONLY.
-- Never reads engine audio state or playedSpeechId.
function AudioDecouple.isLineEligible(ctx, line, opts)
  if type(line) ~= "table" or type(line.Cue) ~= "string" or line.Cue == "" then
    return false, "invalid_cue"
  end
  opts = opts or {}
  local s = getState(ctx)
  local clock = getClock(ctx)
  local cue = line.Cue

  local hero = s.CurrentRun and s.CurrentRun.Hero
  if type(hero) == "table" and hero.Mute == true and not opts.ignoreMute and not line.IgnoreMute then
    return false, "hero_muted"
  end

  local gsSpeech = s.GameState.SpeechRecord or {}
  local runSpeech = s.CurrentRun.SpeechRecord or {}
  local ctxMap = s.GameState.SpeechRecordContexts or {}

  if line.PlayOnce and (gsSpeech[cue] or 0) > 0 then
    return false, "play_once"
  end
  if (line.PlayOnceThisRun or line.PlayOnceFromTableThisRun) and (runSpeech[cue] or 0) > 0 then
    return false, "play_once_this_run"
  end
  local playOnceCtx = line.PlayOnceContext or opts.playOnceContext
  if playOnceCtx ~= nil and type(ctxMap[playOnceCtx]) == "table" and ctxMap[playOnceCtx][cue] then
    return false, "play_once_context"
  end

  if line.CooldownName and tonumber(line.CooldownTime) and clock then
    local cooldowns = ensureTable(s.GameState, "GlobalCooldowns")
    if not clock:checkCooldownNoTrigger(cooldowns, line.CooldownName, line.CooldownTime, line.CooldownUnmodified) then
      return false, "cooldown"
    end
  end

  if line.GameStateRequirements and not checkRequirements(s, line.GameStateRequirements) then
    return false, "requirements"
  end

  return true, nil
end

-- Unconditionally commits narrative state for an eligible line (completely independent of
-- whether env.PlaySpeech returns 0 or a positive channel handle), then emits read-only
-- Layer-3 audio projection.
function AudioDecouple.commitSpeechRecord(ctx, line, opts)
  opts = opts or {}
  local s = getState(ctx)
  local env = getEnv(ctx)
  local clock = getClock(ctx)
  local cue = line.Cue

  -- 1. Layer-2 deterministic narrative writes (unconditional on playedSpeechId!)
  local gsSpeech = ensureTable(s.GameState, "SpeechRecord")
  local runSpeech = ensureTable(s.CurrentRun, "SpeechRecord")
  local roomSpeech = ensureTable(s.CurrentRun.CurrentRoom, "SpeechRecord")

  gsSpeech[cue] = (gsSpeech[cue] or 0) + 1
  runSpeech[cue] = (runSpeech[cue] or 0) + 1
  roomSpeech[cue] = (roomSpeech[cue] or 0) + 1

  if opts.recordLastRun == true or line.RecordLastRun == true then
    local lastRun = ensureTable(s.GameState, "SpeechRecordLastRun")
    lastRun[cue] = (lastRun[cue] or 0) + 1
  end

  if opts.isRandom == true or line.RandomRemaining == true then
    local playedRand = ensureTable(s.GameState, "PlayedRandomLines")
    playedRand[cue] = true
    local lastRand = ensureTable(s.GameState, "LastPlayedRandomLines")
    lastRand[opts.tableKey or "default"] = cue
  end

  local contextKey = line.PlayOnceContext or opts.context
  if contextKey ~= nil then
    local ctxMap = ensureTable(s.GameState, "SpeechRecordContexts")
    local bucket = ensureTable(ctxMap, contextKey)
    bucket[cue] = true
  end

  if line.CooldownName and clock then
    local cooldowns = ensureTable(s.GameState, "GlobalCooldowns")
    clock:triggerCooldown(cooldowns, line.CooldownName, line.CooldownUnmodified)
  end

  -- 2. Deterministic OnLinePlayedSomething / PlayedThreadedFunctionName dispatch
  --    (driven by static duration in XH-03 audio_cue_done, never by audio hardware callbacks).
  local audioDoneTimerId
  local function runCallbacks()
    if type(opts.onLinePlayed) == "function" then
      opts.onLinePlayed(cue, line, ctx)
    end
    if type(line.OnLinePlayedSomething) == "function" then
      line.OnLinePlayedSomething(ctx, line)
    end
    if type(line.PlayedThreadedFunction) == "function" then
      line.PlayedThreadedFunction(ctx, line)
    end
  end

  local staticDur = tonumber(line.DurationSec or opts.durationSec) or 0
  if clock and staticDur > 0 and (type(line.PlayedThreadedFunction) == "function" or type(opts.onAudioCueDone) == "function") then
    -- Immediate OnLinePlayedSomething; deferred callback on static XH-03 timer
    if type(opts.onLinePlayed) == "function" then opts.onLinePlayed(cue, line, ctx) end
    if type(line.OnLinePlayedSomething) == "function" then line.OnLinePlayedSomething(ctx, line) end
    audioDoneTimerId = clock:scheduleTimer({
      kind = "audio_cue_done",
      delaySec = staticDur,
      clockDomain = "unmodified",
      priority = 80,
      payload = { t = "audio", cueId = cue, callbackFn = line.PlayedThreadedFunctionName },
      callback = function()
        if type(line.PlayedThreadedFunction) == "function" then
          line.PlayedThreadedFunction(ctx, line)
        end
        if type(opts.onAudioCueDone) == "function" then
          opts.onAudioCueDone(cue, line, ctx)
        end
      end,
    })
  else
    runCallbacks()
  end

  -- 3. Layer-3 read-only audio projection (return handle is strictly ignored by Layer 2!)
  local audioHandle = 0
  if env and type(env.PlaySpeech) == "function" then
    local h = env.PlaySpeech({
      Name = cue,
      Id = line.ObjectId or opts.sourceId,
      Queue = line.Queue or opts.queue,
      UseSubtitles = line.UseSubtitles,
    })
    if type(h) == "number" then audioHandle = h end
  end

  return {
    cue = cue,
    committed = true,
    audioHandle = audioHandle, -- diagnostic Layer-3 telemetry only, never enters S_auth!
    audioDoneTimerId = audioDoneTimerId,
  }
end

-- Deterministic voice-line selector & committer (replaces retail PlayVoiceLines / PlaySpeechNow).
function AudioDecouple.playVoiceLines(ctx, lines, opts)
  opts = opts or {}
  if type(lines) ~= "table" then
    return { played = false, cues = {}, audioHandles = {} }
  end
  local clock = getClock(ctx)
  local eligible = {}
  for i = 1, #lines do
    local line = lines[i]
    if type(line) == "table" and AudioDecouple.isLineEligible(ctx, line, opts) then
      eligible[#eligible + 1] = line
    end
  end
  if #eligible == 0 then
    return { played = false, cues = {}, audioHandles = {} }
  end

  local selected = {}
  if lines.RandomRemaining == true or opts.randomRemaining == true then
    local s = getState(ctx)
    local playedRand = s.GameState.PlayedRandomLines or {}
    local unplayed = {}
    for i = 1, #eligible do
      if not playedRand[eligible[i].Cue] then
        unplayed[#unplayed + 1] = eligible[i]
      end
    end
    local pool = #unplayed > 0 and unplayed or eligible
    local pickIdx = clock and clock:randomint(1, #pool) or 1
    selected[1] = pool[pickIdx]
  elseif lines.PlayFirstEligible == true or opts.playFirstEligible == true then
    selected[1] = eligible[1]
  else
    for i = 1, #eligible do
      selected[i] = eligible[i]
    end
  end

  local cues, handles, timerIds = {}, {}, {}
  for i = 1, #selected do
    local res = AudioDecouple.commitSpeechRecord(ctx, selected[i], {
      context = opts.context or lines.PlayOnceContext,
      recordLastRun = opts.recordLastRun,
      isRandom = lines.RandomRemaining == true or opts.randomRemaining == true,
      tableKey = opts.tableKey,
      sourceId = opts.sourceId,
      queue = opts.queue,
      durationSec = opts.durationSec,
      onLinePlayed = opts.onLinePlayed,
      onAudioCueDone = opts.onAudioCueDone,
    })
    cues[#cues + 1] = res.cue
    handles[#handles + 1] = res.audioHandle
    if res.audioDoneTimerId then timerIds[#timerIds + 1] = res.audioDoneTimerId end
  end

  return {
    played = #cues > 0,
    cues = cues,
    audioHandles = handles,
    timerIds = timerIds,
  }
end

-- Deterministic PlayTextLines narrative commit (independent of playedSpeechId > 0).
function AudioDecouple.playTextLines(ctx, lineId, spec, opts)
  opts = opts or {}
  if type(lineId) ~= "string" or lineId == "" then
    return { played = false, err = "invalid_line_id" }
  end
  spec = type(spec) == "table" and spec or {}
  local s = getState(ctx)

  if spec.PlayOnce == true and type(s.GameState.TextLinesRecord) == "table" and s.GameState.TextLinesRecord[lineId] then
    return { played = false, reason = "play_once" }
  end
  if spec.GameStateRequirements and not checkRequirements(s, spec.GameStateRequirements) then
    return { played = false, reason = "requirements" }
  end

  local gsText = ensureTable(s.GameState, "TextLinesRecord")
  local runText = ensureTable(s.CurrentRun, "TextLinesRecord")
  gsText[lineId] = true
  runText[lineId] = true

  if opts.choiceId ~= nil then
    local gsChoice = ensureTable(s.GameState, "TextLinesChoiceRecord")
    local runChoice = ensureTable(s.CurrentRun, "TextLinesChoiceRecord")
    gsChoice[lineId] = opts.choiceId
    runChoice[lineId] = opts.choiceId
  end

  local cues, handles = {}, {}
  if type(spec.Cue) == "string" and spec.Cue ~= "" then
    local res = AudioDecouple.commitSpeechRecord(ctx, spec, opts)
    cues[#cues + 1] = res.cue
    handles[#handles + 1] = res.audioHandle
  elseif type(spec.Lines) == "table" then
    for i = 1, #spec.Lines do
      local entry = spec.Lines[i]
      if type(entry) == "table" and type(entry.Cue) == "string" and entry.Cue ~= "" then
        local res = AudioDecouple.commitSpeechRecord(ctx, entry, opts)
        cues[#cues + 1] = res.cue
        handles[#handles + 1] = res.audioHandle
      end
    end
  end

  return {
    played = true,
    lineId = lineId,
    cues = cues,
    audioHandles = handles,
  }
end

-- Night-end rotation: snapshots CurrentRun.SpeechRecord -> GameState.SpeechRecordLastRun.
function AudioDecouple.rotateSpeechRecordLastRun(state)
  if type(state) ~= "table" then return {} end
  local gs = ensureTable(state, "GameState")
  local run = type(state.CurrentRun) == "table" and state.CurrentRun or {}
  local lastRun = {}
  for cue, count in pairs(type(run.SpeechRecord) == "table" and run.SpeechRecord or {}) do
    lastRun[cue] = count
  end
  gs.SpeechRecordLastRun = lastRun
  return lastRun
end

return AudioDecouple
