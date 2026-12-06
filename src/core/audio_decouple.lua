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

local function getRng(ctx)
  if type(ctx) ~= "table" then return nil end
  if ctx.rng ~= nil then return ctx.rng end
  if type(ctx.sim) == "table" and ctx.sim.rng ~= nil then return ctx.sim.rng end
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

local function isRecorded(rec, cue)
  if type(rec) ~= "table" or cue == nil then return false end
  local v = rec[cue]
  return v == true or (type(v) == "number" and v > 0)
end

local function isEmptyTable(v)
  if v == nil then return true end
  if type(v) ~= "table" then return false end
  return next(v) == nil
end

local function tableLength(v)
  if type(v) ~= "table" then return 0 end
  local n = 0
  for _ in pairs(v) do n = n + 1 end
  return n
end

local function getRealRetailFn(ctx, name)
  if type(ctx) ~= "table" then return nil end
  if name == "IsGameStateEligible" and type(ctx.isGameStateEligible) == "function" then
    return ctx.isGameStateEligible
  end
  if name == "RandomChance" and type(ctx.randomChance) == "function" then
    return ctx.randomChance
  end
  if type(ctx.game) == "table" then
    local raw = rawget(ctx.game, name)
    if type(raw) == "function" then return raw end
  end
  return nil
end

-- Deterministic probability gate matching retail AudioLogic.lua:1214-1218 / RandomLogic.lua:120-126.
-- Guarantees chance <= 0 always fails and chance >= 1 always passes; for 0 < chance < 1 prefers
-- injected/retail RandomChance(chance), then deterministic rng/clock streams, then math.random.
local function rollChance(ctx, chance)
  local p = tonumber(chance)
  if p == nil or p <= 0 then return false end
  if p >= 1 then return true end
  local retailChance = getRealRetailFn(ctx, "RandomChance")
  if retailChance then
    return retailChance(p) == true
  end
  local env = getEnv(ctx)
  if env and type(env.RandomChance) == "function" then
    return env.RandomChance(p) == true
  end
  local rng = getRng(ctx)
  if type(rng) == "function" then
    return rng() < p
  elseif type(rng) == "table" then
    if type(rng.randomChance) == "function" then
      return rng:randomChance(p) == true
    end
    if type(rng.nextFloat) == "function" then
      return rng:nextFloat() < p
    end
    if type(rng.Random) == "function" then
      return rng:Random() <= p
    end
    if type(rng.random) == "function" then
      return rng:random() < p
    end
  end
  local clock = getClock(ctx)
  if clock then
    if type(clock.nextFloat) == "function" then
      return clock:nextFloat() < p
    end
    if type(clock.random) == "function" then
      return clock:random() < p
    end
  end
  return math.random() < p
end
AudioDecouple.rollChance = rollChance

local function hasRetailRequirementKeys(reqs)
  if #reqs > 0 then return true end
  return reqs.Skip ~= nil
    or reqs.Force ~= nil
    or reqs.NamedRequirements ~= nil
    or reqs.NamedRequirementsFalse ~= nil
    or reqs.OrRequirements ~= nil
    or reqs.ChanceToPlay ~= nil
end

local function lookupRoot(ctx, state, key)
  if type(state) == "table" and state[key] ~= nil then
    return state[key]
  end
  if type(ctx) == "table" and type(ctx.game) == "table" then
    local v = rawget(ctx.game, key)
    if v ~= nil then return v end
  end
  return nil
end

local function walkPath(ctx, state, path, req, source, args)
  local val
  local startIdx = 1
  if req.PathFromSource then
    val = source
  elseif req.PathFromArgs then
    val = args
  else
    val = lookupRoot(ctx, state, path[1])
    startIdx = 2
  end
  for j = startIdx, #path do
    if type(val) ~= "table" then return nil end
    val = val[path[j]]
    if val == nil then return nil end
  end
  return val
end

local function checkLegacyRequirements(state, reqs)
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
      if not isRecorded(speechRec, reqs.RequiredPlayed[i]) then return false end
    end
  end
  if type(reqs.RequiredFalsePlayed) == "table" then
    for i = 1, #reqs.RequiredFalsePlayed do
      if isRecorded(speechRec, reqs.RequiredFalsePlayed[i]) then return false end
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

local function checkRequirements(ctx, state, reqs, source, args)
  if type(reqs) ~= "table" or next(reqs) == nil then return true end
  if not checkLegacyRequirements(state, reqs) then return false end

  -- When retail rom.game.IsGameStateEligible is available and reqs carries retail keys,
  -- delegate directly to retail RequirementsLogic.lua:IsGameStateEligible (AudioLogic.lua:1209,1220).
  local retailEligible = getRealRetailFn(ctx, "IsGameStateEligible")
  if retailEligible and hasRetailRequirementKeys(reqs) then
    return retailEligible(source or {}, reqs, args or {}) == true
  end

  if reqs.Skip then return false end
  if reqs.Force then return true end

  local namedData = lookupRoot(ctx, state, "NamedRequirementsData")
  if type(reqs.NamedRequirements) == "table" then
    for i = 1, #reqs.NamedRequirements do
      local subReq = type(namedData) == "table" and namedData[reqs.NamedRequirements[i]] or nil
      if subReq ~= nil and not checkRequirements(ctx, state, subReq, source, args) then
        return false
      end
    end
  end
  if type(reqs.NamedRequirementsFalse) == "table" then
    for i = 1, #reqs.NamedRequirementsFalse do
      local subReq = type(namedData) == "table" and namedData[reqs.NamedRequirementsFalse[i]] or nil
      if subReq ~= nil and checkRequirements(ctx, state, subReq, source, args) then
        return false
      end
    end
  end
  if type(reqs.OrRequirements) == "table" then
    local anyTrue = false
    for i = 1, #reqs.OrRequirements do
      if checkRequirements(ctx, state, reqs.OrRequirements[i], source, args) then
        anyTrue = true
        break
      end
    end
    if not anyTrue then return false end
  end

  -- Retail RequirementsLogic.lua generic requirement list evaluator (PathTrue/PathFalse/PathEmpty/PathNotEmpty/Path)
  for i = 1, #reqs do
    local r = reqs[i]
    if type(r) == "table" then
      if r.FunctionName ~= nil then
        local fn = getRealRetailFn(ctx, r.FunctionName)
        if fn and not fn(source or {}, r.FunctionArgs, args or {}) then
          return false
        end
      elseif type(r.PathFalse) == "table" then
        local v = walkPath(ctx, state, r.PathFalse, r, source, args)
        if v then return false end
      elseif type(r.PathTrue) == "table" then
        local val
        local startIdx = 1
        if r.PathFromSource then
          val = source
        elseif r.PathFromArgs then
          val = args
        else
          val = lookupRoot(ctx, state, r.PathTrue[1])
          startIdx = 2
        end
        if (not val) or val == 0 then return false end
        for j = startIdx, #r.PathTrue do
          if type(val) ~= "table" then return false end
          val = val[r.PathTrue[j]]
          if (not val) or val == 0 then return false end
        end
      elseif type(r.PathEmpty) == "table" then
        local v = walkPath(ctx, state, r.PathEmpty, r, source, args)
        if not isEmptyTable(v) then return false end
      elseif type(r.PathNotEmpty) == "table" then
        local v = walkPath(ctx, state, r.PathNotEmpty, r, source, args)
        if isEmptyTable(v) then return false end
      elseif type(r.Path) == "table" then
        local v = walkPath(ctx, state, r.Path, r, source, args)
        if r.UseLength then
          v = tableLength(v)
        elseif r.Modulo ~= nil and type(v) == "number" then
          v = v % r.Modulo
        elseif type(r.CountOf) == "table" then
          local c = 0
          if type(v) == "table" then
            for j = 1, #r.CountOf do
              if v[r.CountOf[j]] then c = c + 1 end
            end
          end
          v = c
        elseif type(r.SumOf) == "table" then
          local sum = 0
          if type(v) == "table" then
            for j = 1, #r.SumOf do
              sum = sum + (tonumber(v[r.SumOf[j]]) or 0)
            end
          end
          v = sum
        elseif r.MaxOf ~= nil then
          local m = 0
          if type(v) == "table" then
            if r.MaxOf == "All" then
              for _, tv in pairs(v) do
                if type(tv) == "number" and tv > m then m = tv end
              end
            elseif type(r.MaxOf) == "table" then
              for j = 1, #r.MaxOf do
                m = m + (tonumber(v[r.MaxOf[j]]) or 0)
              end
            end
          end
          v = m
        end

        if type(r.HasNone) == "table" then
          if type(v) == "table" then
            for j = 1, #r.HasNone do
              if v[r.HasNone[j]] then return false end
            end
          end
        elseif type(r.HasAny) == "table" then
          if type(v) ~= "table" then return false end
          local any = false
          for j = 1, #r.HasAny do
            if v[r.HasAny[j]] then any = true; break end
          end
          if not any then return false end
        elseif type(r.HasAll) == "table" then
          if type(v) ~= "table" then return false end
          for j = 1, #r.HasAll do
            if not v[r.HasAll[j]] then return false end
          end
        elseif type(r.NotHasAll) == "table" then
          if type(v) == "table" then
            local all = true
            for j = 1, #r.NotHasAll do
              if not v[r.NotHasAll[j]] then all = false; break end
            end
            if all then return false end
          end
        elseif type(r.IsNone) == "table" then
          for j = 1, #r.IsNone do
            if v == r.IsNone[j] then return false end
          end
        elseif type(r.IsAny) == "table" then
          local any = false
          for j = 1, #r.IsAny do
            if v == r.IsAny[j] then any = true; break end
          end
          if not any then return false end
        elseif r.Comparison ~= nil then
          local target = r.Value
          if type(r.ValuePath) == "table" then
            target = walkPath(ctx, state, r.ValuePath, {}, source, args)
            if target == nil then target = 0 end
            if r.ValuePathAddition ~= nil then
              target = target + r.ValuePathAddition
            end
          end
          if v == nil and type(target) == "number" then v = 0 end
          local cmp = r.Comparison
          local lhs = v ~= nil and v or 0
          if cmp == "==" or cmp == "=" then
            if lhs ~= target then return false end
          elseif cmp == "~=" or cmp == "!=" then
            if lhs == target then return false end
          elseif cmp == ">=" then
            if lhs < target then return false end
          elseif cmp == ">" then
            if lhs <= target then return false end
          elseif cmp == "<=" then
            if lhs > target then return false end
          elseif cmp == "<" then
            if lhs >= target then return false end
          end
        end
      end
    end
  end

  if reqs.ChanceToPlay ~= nil and not rollChance(ctx, reqs.ChanceToPlay) then
    return false
  end

  return true
end

function AudioDecouple.checkRequirements(ctx, reqs, source, args)
  local s = getState(ctx)
  return checkRequirements(ctx, s, reqs, source, args)
end

-- Retail AudioLogic.lua:618 / :1177 whole-group eligibility check (before iterating child lines/sub-groups).
function AudioDecouple.isGroupEligible(ctx, group, opts)
  if type(group) ~= "table" then return false, "invalid_group" end
  opts = opts or {}
  local s = getState(ctx)
  local clock = getClock(ctx)
  local source = opts.source
  local args = opts.args or {}

  if type(source) == "table" then
    if group.RequiredSourceValue ~= nil and not source[group.RequiredSourceValue] then
      return false, "source_value"
    end
    if group.RequiredSourceValueFalse ~= nil and source[group.RequiredSourceValueFalse] then
      return false, "source_value_false"
    end
  end
  if args.RequiresSourceAlive and (type(source) ~= "table" or source.IsDead) then
    return false, "source_dead"
  end

  if type(opts.parentLine) == "table" and opts.parentLine.GameStateRequirements ~= nil then
    if not checkRequirements(ctx, s, opts.parentLine.GameStateRequirements, source or group, args) then
      return false, "parent_requirements"
    end
  end
  if group.GameStateRequirements ~= nil then
    if not checkRequirements(ctx, s, group.GameStateRequirements, source or group, args) then
      return false, "group_requirements"
    end
  end

  local playOnceCtx = group.PlayOnceContext or opts.playOnceContext or opts.context
  if group.PlayOnceFromTableThisRun or args.PlayOnceFromTableThisRun then
    local runSpeech = s.CurrentRun.SpeechRecord or {}
    local runCtxMap = s.CurrentRun.SpeechRecordContexts or {}
    for i = 1, #group do
      local sub = group[i]
      if type(sub) == "table" and type(sub.Cue) == "string" and sub.Cue ~= "" then
        if playOnceCtx ~= nil then
          if type(runCtxMap[playOnceCtx]) == "table" and runCtxMap[playOnceCtx][sub.Cue] then
            return false, "play_once_table_context"
          end
        elseif isRecorded(runSpeech, sub.Cue) then
          return false, "play_once_table_this_run"
        end
      end
    end
  end

  if group.CooldownName and tonumber(group.CooldownTime) and clock then
    local cooldowns = ensureTable(s.GameState, "GlobalCooldowns")
    if not clock:checkCooldownNoTrigger(cooldowns, group.CooldownName, group.CooldownTime, group.CooldownUnmodified) then
      return false, "cooldown"
    end
  end

  -- Retail AudioLogic.lua:1214-1218, 1243-1267 probability gates (evaluated after deterministic checks)
  if group.ChanceToPlay ~= nil and not rollChance(ctx, group.ChanceToPlay) then
    return false, "chance_to_play"
  end

  if group.SuccessiveChanceToPlay ~= nil then
    local gsSpeech = s.GameState.SpeechRecord or {}
    local anyPlayed = false
    for i = 1, #group do
      local sub = group[i]
      if type(sub) == "table" and type(sub.Cue) == "string" and isRecorded(gsSpeech, sub.Cue) then
        anyPlayed = true
        break
      end
    end
    if anyPlayed and not rollChance(ctx, group.SuccessiveChanceToPlay) then
      return false, "successive_chance_to_play"
    end
  end

  if group.SuccessiveChanceToPlayAll ~= nil then
    local gsSpeech = s.GameState.SpeechRecord or {}
    local hasCue = false
    local allPlayed = true
    for i = 1, #group do
      local sub = group[i]
      if type(sub) == "table" and type(sub.Cue) == "string" and sub.Cue ~= "" then
        hasCue = true
        if not isRecorded(gsSpeech, sub.Cue) then
          allPlayed = false
          break
        end
      end
    end
    if hasCue and allPlayed and not rollChance(ctx, group.SuccessiveChanceToPlayAll) then
      return false, "successive_chance_to_play_all"
    end
  end

  return true, nil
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
  local parent = type(opts.parentLine) == "table" and opts.parentLine or nil
  local source = opts.source
  local args = opts.args or {}

  local hero = s.CurrentRun and s.CurrentRun.Hero
  if type(hero) == "table" and hero.Mute == true and not opts.ignoreMute and not line.IgnoreMute then
    return false, "hero_muted"
  end

  if type(source) == "table" then
    if line.RequiredSourceValue ~= nil and not source[line.RequiredSourceValue] then
      return false, "source_value"
    end
    if line.RequiredSourceValueFalse ~= nil and source[line.RequiredSourceValueFalse] then
      return false, "source_value_false"
    end
  end
  if args.RequiresSourceAlive and (type(source) ~= "table" or source.IsDead) then
    return false, "source_dead"
  end

  local gsSpeech = s.GameState.SpeechRecord or {}
  local runSpeech = s.CurrentRun.SpeechRecord or {}
  local ctxMap = s.GameState.SpeechRecordContexts or {}
  local playOnceCtx = line.PlayOnceContext or opts.playOnceContext or opts.context or (parent and parent.PlayOnceContext)

  if line.PlayOnce or (parent and parent.PlayOnce) then
    if playOnceCtx ~= nil then
      if type(ctxMap[playOnceCtx]) == "table" and ctxMap[playOnceCtx][cue] then
        return false, "play_once_context"
      end
    elseif isRecorded(gsSpeech, cue) then
      return false, "play_once"
    end
  elseif playOnceCtx ~= nil and type(ctxMap[playOnceCtx]) == "table" and ctxMap[playOnceCtx][cue] then
    return false, "play_once_context"
  end

  if line.PlayOnceThisRun or line.PlayOnceFromTableThisRun or (parent and parent.PlayOnceThisRun) then
    if isRecorded(runSpeech, cue) then
      return false, "play_once_this_run"
    end
  end

  if line.CooldownName and tonumber(line.CooldownTime) and clock then
    local cooldowns = ensureTable(s.GameState, "GlobalCooldowns")
    if not clock:checkCooldownNoTrigger(cooldowns, line.CooldownName, line.CooldownTime, line.CooldownUnmodified) then
      return false, "cooldown"
    end
  end

  if parent and parent.GameStateRequirements ~= nil then
    if not checkRequirements(ctx, s, parent.GameStateRequirements, source or line, args) then
      return false, "parent_requirements"
    end
  end

  if line.GameStateRequirements ~= nil and not checkRequirements(ctx, s, line.GameStateRequirements, source or line, args) then
    return false, "requirements"
  end

  -- Retail AudioLogic.lua:1214-1218, 1289-1292 probability gates (evaluated after deterministic checks)
  if line.ChanceToPlay ~= nil and not rollChance(ctx, line.ChanceToPlay) then
    return false, "chance_to_play"
  end

  local chanceAgain = line.ChanceToPlayAgain or (parent and parent.ChanceToPlayAgain)
  if chanceAgain ~= nil and isRecorded(gsSpeech, cue) and not rollChance(ctx, chanceAgain) then
    return false, "chance_to_play_again"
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

  if type(gsSpeech[cue]) == "boolean" then gsSpeech[cue] = gsSpeech[cue] and 1 or 0 end
  if type(runSpeech[cue]) == "boolean" then runSpeech[cue] = runSpeech[cue] and 1 or 0 end
  if type(roomSpeech[cue]) == "boolean" then roomSpeech[cue] = roomSpeech[cue] and 1 or 0 end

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
    return { played = false, committed = 0, cues = {}, audioHandles = {} }
  end
  -- Retail AudioLogic.lua:618 whole-group eligibility check BEFORE checking children
  -- (skip when caller already validated the group to avoid double-sampling ChanceToPlay)
  if opts.skipGroupCheck ~= true then
    local groupOk, groupReason = AudioDecouple.isGroupEligible(ctx, lines, opts)
    if not groupOk then
      return { played = false, committed = 0, reason = groupReason, cues = {}, audioHandles = {} }
    end
  end
  local clock = getClock(ctx)
  local lineOpts = {
    playOnceContext = opts.playOnceContext or opts.context or lines.PlayOnceContext,
    context = opts.context or lines.PlayOnceContext,
    parentLine = lines,
    source = opts.source,
    args = opts.args,
    ignoreMute = opts.ignoreMute,
  }
  local isRandom = (lines.RandomRemaining == true or opts.randomRemaining == true)
  local playFirst = (lines.PlayFirstEligible == true or opts.playFirstEligible == true)
  local eligible = {}
  for i = 1, #lines do
    local line = lines[i]
    if type(line) == "table" and AudioDecouple.isLineEligible(ctx, line, lineOpts) then
      eligible[#eligible + 1] = line
      if not isRandom and (playFirst or lines.BreakIfPlayed or line.BreakIfPlayed) then
        break
      end
    end
  end
  if #eligible == 0 then
    return { played = false, committed = 0, cues = {}, audioHandles = {} }
  end

  local selected = {}
  if lines.RandomRemaining == true or opts.randomRemaining == true then
    local s = getState(ctx)
    local playedRand = s.GameState.PlayedRandomLines or {}
    local gsSpeech = s.GameState.SpeechRecord or {}
    local playFirstLine
    local unplayed = {}
    for i = 1, #eligible do
      if eligible[i].PlayFirst and not isRecorded(gsSpeech, eligible[i].Cue) then
        playFirstLine = eligible[i]
        break
      end
      if not playedRand[eligible[i].Cue] then
        unplayed[#unplayed + 1] = eligible[i]
      end
    end
    if playFirstLine then
      selected[1] = playFirstLine
    else
      local pool = #unplayed > 0 and unplayed or eligible
      local pickIdx = clock and clock:randomint(1, #pool) or 1
      selected[1] = pool[pickIdx]
    end
  elseif lines.PlayFirstEligible == true or opts.playFirstEligible == true then
    selected[1] = eligible[1]
  else
    for i = 1, #eligible do
      selected[i] = eligible[i]
      if lines.BreakIfPlayed or eligible[i].BreakIfPlayed then
        break
      end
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
    committed = #cues,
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
  if spec.GameStateRequirements and not checkRequirements(ctx, s, spec.GameStateRequirements, opts.source or spec, opts.args) then
    return { played = false, reason = "requirements" }
  end
  if spec.ChanceToPlay ~= nil and not rollChance(ctx, spec.ChanceToPlay) then
    return { played = false, reason = "chance_to_play" }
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
