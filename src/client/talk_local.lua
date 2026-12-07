-- A private dialogue played on this guest (D075; docs/research/dialogue-local.md).
--
-- The authority sends talkLocal when this seat's own action (its NPC use)
-- reaches a non main story dialogue. This window plays it with its own stock
-- narrative: PlayTextLines(source, textLines) (NarrativeLogic.lua 190) in a
-- stock task, the NPC's puppet as the speaker (source.ObjectId = the puppet's
-- local id, the rest the stock NPC data and its NPCVariantData). The stock
-- dialogue screen, choices and records are this window's; nobody else sees it.
--
-- The guest gate refuses PlayTextLines/PlayTextLine everywhere else; it lets
-- them through for this task only (Gate.allowTalk). Saves, platform calls and
-- local gameplay spawns stay refused inside it (D040).
-- Line functions that change the room, the hero or the world
-- (gameplay/talk_effects.lua A and exit) do not run here: their call is sent
-- as talkEffect (named by its occurrence in the stock TextLines,
-- gameplay/talk_lines.lua) and the authority runs it. menu functions (a field
-- NPC's choice screen) are refused and counted (next stage).
-- At the end the seat's personal state change (perseat
-- multiplayer/seat_state.lua: extract before and after, diff) goes up through
-- the seat's one uplink (client/seat_uplink.lua: seatDelta parts and a
-- seatCommit, seatAck back), then talkDone with the version.

local SeatState = import("multiplayer/seat_state.lua")
local Effects = import("gameplay/talk_effects.lua")
local TalkLines = import("gameplay/talk_lines.lua")
local Hooks = import("hack/hooks.lua")
local Messages = import("protocol/messages.lua")
local MpApi = import("multiplayer/mp_api.lua")
local Fallback = MpApi.Fallback
local SeatUplink = import("client/seat_uplink.lua")

local TalkLocal = {
  -- Explicit NarrativeLogic.lua Dialog UI anchor whitelist (D136 A2 & S4):
  -- never wildcard-match *Id keys (which would destroy SpeakerId/SourceId units).
  DIALOG_UI_ID_KEYS = {
    "ContextArtId",
    "PortraitId",
    "BackgroundId",
    "NameplateId",
    "NameplateDescriptionId",
    "PromptId",
    "DialogueGlowBackgroundId",
  },
  DIALOG_UI_LIST_KEYS = {
    "ChoiceIds",
    "LeakedIds",
  },
}

-- uplink: the seat's one uplink (the view's, shared with the Crossroads local play).
function TalkLocal.new(uplink)
  return {
    queue = {}, current = nil, last = nil, counts = {}, hooks = nil, wrapped = false,
    uplink = uplink, fallbacks = Fallback.newBucket(),
  }
end

local function uplinkOf(st)
  st.uplink = st.uplink or SeatUplink.new()
  return st.uplink
end

local function bump(st, key)
  st.counts[key] = (st.counts[key] or 0) + 1
end

-- From the authority (Client:accept; seatAck routes directly to SeatUplink).
function TalkLocal.receive(st, msg)
  if msg.t == "talkLocal" then
    st.queue[#st.queue + 1] = msg
    bump(st, "received")
    return true
  end
  return false
end

-- The stock TextLines table `name` from the NPC's data (its *TextLineSets),
-- else from any unit or loot data.
function TalkLocal.findLines(g, source, name)
  local function inSets(data)
    for key, sets in pairs(type(data) == "table" and data or {}) do
      if type(key) == "string" and key:match("TextLineSets$") and type(sets) == "table" and type(sets[name]) == "table" then
        return sets[name]
      end
    end
  end
  local found = inSets(source)
  if found then return found end
  for _, list in ipairs({ g.EnemyData, g.LootData, g.NPCVariantData }) do
    for _, data in pairs(type(list) == "table" and list or {}) do
      found = inSets(data)
      if found then return found end
    end
  end
end

-- The speaker: the stock NPC data (and variant) on the puppet of the
-- authority's NPC object.
function TalkLocal.source(g, msg, puppets)
  local data = msg.src and type(g.EnemyData) == "table" and g.EnemyData[msg.src]
  local source = type(data) == "table" and type(g.DeepCopyTable) == "function" and g.DeepCopyTable(data) or { Name = msg.src }
  local variant = msg.var and type(g.NPCVariantData) == "table" and g.NPCVariantData[msg.var]
  if type(variant) == "table" and type(g.OverwriteSelf) == "function" then g.OverwriteSelf(source, variant) end
  source.Name = source.Name or msg.src
  for _, p in pairs(type(puppets) == "table" and puppets.byKey or {}) do
    if p.authorityId == msg.npc and p.id then source.ObjectId = p.id end
  end
  return source
end

-- The line functions this window may not run, wrapped while a private
-- dialogue plays (registry owner talkLocal).
-- The gate's registry when there is one (one chain per global).
local function wrapEffects(st, g, send, reg)
  if st.wrapped then return end
  st.reg = reg or st.reg or Hooks.new()
  st.wrappedNames = {}
  for fn, entry in pairs(Effects) do
    if entry.kind ~= "L" and type(g[fn]) == "function" then
      st.wrappedNames[#st.wrappedNames + 1] = fn
      Hooks.set(st.reg, g, fn, "talkLocal", function(nextFn, source, args, ...)
        local call = st.current
        if not call then return nextFn(source, args, ...) end
        if entry.kind == "menu" then
          bump(st, "menuRefused")
          call.effects[#call.effects + 1] = fn .. ":menu:refused"
          return nil
        end
        local occ = TalkLines.occurrenceOf(call.lines, fn, args, call.sentOcc[fn])
        if not occ then
          bump(st, "effectUnknown")
          call.effects[#call.effects + 1] = fn .. ":" .. entry.kind .. ":unknown"
          return nil
        end
        call.sentOcc[fn] = call.sentOcc[fn] or {}
        call.sentOcc[fn][occ] = true
        local ok = send(Messages.talkEffect(call.id, fn, occ))
        bump(st, "effectSent")
        call.effects[#call.effects + 1] = fn .. ":" .. entry.kind .. ":" .. (ok and "sent" or "unsent")
        return nil
      end)
    end
  end
  st.wrapped = true
end

local function unwrap(st, g)
  for _, fn in ipairs(st.wrappedNames or {}) do Hooks.remove(st.reg, g, fn, "talkLocal") end
  st.wrappedNames, st.wrapped = nil, false
end

-- The records this dialogue left, sent as the seat's next version.
local function sendRecords(st, call, send)
  call.v = SeatUplink.send(uplinkOf(st), call.ops, send, "talk")
  bump(st, "commits")
end

-- Every frame on the guest: starts a queued dialogue, finishes a played one.
-- send(msg) -> ok (Client:sendLocal); gate: the guest gate state.
-- Synchronous atomic close of an interrupted private dialogue (D136 A2 & S4).
--
-- D122 closed-source necessity: retail NarrativeLogic.lua:261-310 inlines
-- dialogue teardown at the tail of the PlayTextLines coroutine with
-- waitUnmodified(0.1)+waitUnmodified(0.2) and exposes no standalone synchronous
-- close entry (UILogic.lua:943 CloseScreen also yields via waitUnmodified, which
-- is unsafe inside non-coroutine TalkLocal.frame). Therefore:
--   1) State layer resets synchronously & immediately (ActiveScreens.Dialog,
--      PlayingTextLines, PlayTextLines input/freeze/invulnerability/untargetable
--      locks, ModifySubtitles({ SuppressLyrics = false }) per NarrativeLogic.lua:286,
--      and ShowCombatUI).
--   2) UI teardown synchronously destroys ONLY screen.Components (via retail
--      GetAllIds) and the explicit NarrativeLogic.lua Dialog UI anchor whitelist
--      (never wildcard-matching *Id so SpeakerId/SourceId are never destroyed),
--      and records any teardown failure via Fallback.record + warning log.
function TalkLocal.closeScreen(st, g)
  local function recordErr(step, err)
    if type(st) == "table" then
      st.fallbacks = st.fallbacks or Fallback.newBucket()
      Fallback.record(st.fallbacks, "talk_local_close_error",
        ("step=%s err=%s"):format(tostring(step), tostring(err)))
      bump(st, "closeErrors")
    end
  end
  local function safeCall(name, ...)
    if type(g[name]) == "function" then
      local ok, err = pcall(g[name], ...)
      if not ok then recordErr(name, err) end
      return ok
    end
    return true
  end

  local screen = type(g.ActiveScreens) == "table" and g.ActiveScreens.Dialog or nil

  -- 1. State layer: release dialogue state, subtitle suppression, and player locks immediately.
  if type(g.ActiveScreens) == "table" and screen ~= nil and g.ActiveScreens.Dialog == screen then
    g.ActiveScreens.Dialog = nil
  end
  g.PlayingTextLines = false
  safeCall("RemoveInputBlock", { Name = "PlayTextLines" })
  safeCall("UnfreezePlayerUnit", "PlayTextLines")
  safeCall("SetPlayerVulnerable", "PlayTextLines")
  if type(g.CurrentRun) == "table" and type(g.CurrentRun.Hero) == "table" and type(g.CurrentRun.Hero.UntargetableFlags) == "table" then
    g.CurrentRun.Hero.UntargetableFlags.PlayTextLines = nil
  end
  safeCall("ModifySubtitles", { SuppressLyrics = false })
  safeCall("ShowCombatUI", "PlayTextLines")

  -- 2. UI teardown: synchronous destruction of explicit Dialog UI anchor ids only.
  if type(screen) == "table" then
    local ids, seen = {}, {}
    local function addId(id)
      if type(id) == "number" and id > 0 and not seen[id] then
        seen[id] = true
        ids[#ids + 1] = id
      end
    end
    if type(screen.Components) == "table" then
      if type(g.GetAllIds) == "function" then
        local okIds, all = pcall(g.GetAllIds, screen.Components)
        if okIds and type(all) == "table" then
          for _, id in ipairs(all) do addId(id) end
        elseif not okIds then
          recordErr("GetAllIds", all)
        end
      else
        for _, comp in pairs(screen.Components) do
          addId(type(comp) == "table" and comp.Id or comp)
        end
      end
    end
    for _, key in ipairs(TalkLocal.DIALOG_UI_ID_KEYS) do
      addId(screen[key])
    end
    for _, key in ipairs(TalkLocal.DIALOG_UI_LIST_KEYS) do
      local list = screen[key]
      if type(list) == "table" then
        for _, id in ipairs(list) do addId(id) end
      end
    end
    safeCall("OnScreenCloseStarted", screen)
    if #ids > 0 then safeCall("Destroy", { Ids = ids }) end
    safeCall("OnScreenCloseFinished", screen)
    safeCall("AltAspectRatioFramesHide")
    if type(st) == "table" then
      st.screenClosed = (st.screenClosed or 0) + 1
    end
  end
end

local function mapLoad(g)
  local state = g.SessionState
  return type(state) == "table" and state.MapLoads or nil
end

function TalkLocal.frame(st, g, send, Gate, gate, puppets)
  -- A map load ends this window's private dialogue (stock drops its task
  -- with the map; its PlayTextLines never returns).
  local playing = st.current
  if playing and playing.state == "playing" and playing.load ~= nil and mapLoad(g) ~= nil and playing.load ~= mapLoad(g) then
    playing.state, playing.played, playing.why = "ended", false, "map"
    bump(st, "mapEnded")
    TalkLocal.closeScreen(st, g)
  end
  local up = uplinkOf(st)
  if up.resendFrom and up.inflight and up.inflight.owner == "talk" and st.last and st.last.state == "sent" then
    st.last.v = SeatUplink.resend(up, send)
    send(Messages.talkDone(st.last.id, st.last.v, true))
  end
  local call = st.current
  -- The records wait for the seat's version in flight (a receipt, not a time).
  if call and call.state == "ended" and SeatUplink.idle(up) then
    unwrap(st, g)
    if gate and Gate then Gate.allowTalk(gate, nil) end
    local after = SeatState.extract(g.GameState or {}, g.CurrentRun or {})
    call.ops = SeatState.diff(call.before, after)
    call.before = nil
    if #call.ops > 0 then sendRecords(st, call, send) else call.v = up.v end
    send(Messages.talkDone(call.id, call.v, call.played, call.why))
    call.state = "sent"
    st.current, st.last = nil, call
    bump(st, "done")
    return
  end
  if call or #st.queue == 0 then return end
  local msg = table.remove(st.queue, 1)
  if type(g.thread) ~= "function" or type(g.PlayTextLines) ~= "function" then
    send(Messages.talkDone(msg.id, up.v, false, "no_stock_narrative"))
    bump(st, "refused")
    return
  end
  if msg.pv > up.v then up.v = msg.pv end
  local source = TalkLocal.source(g, msg, puppets)
  if msg.npc and not source.ObjectId then
    -- The NPC is not drawn here (no puppet yet): the stock narrative needs its speaker's object.
    send(Messages.talkDone(msg.id, up.v, false, "no_npc_puppet"))
    bump(st, "refused")
    return
  end
  local lines = TalkLocal.findLines(g, source, msg.name)
  if not lines then
    send(Messages.talkDone(msg.id, up.v, false, "no_text_lines_" .. msg.name))
    bump(st, "refused")
    return
  end
  -- The records the stock PlayTextLine writes need their tables (356-362).
  for _, root in ipairs({ g.GameState, g.CurrentRun }) do
    if type(root) == "table" then
      for _, key in ipairs({ "TextLinesRecord", "TextLinesChoiceRecord", "SpeechRecord" }) do
        if type(root[key]) ~= "table" then root[key] = {} end
      end
    end
  end
  call = { id = msg.id, name = msg.name, npc = msg.npc, source = source, lines = lines, state = "playing",
    effects = {}, sentOcc = {}, speaker = source.ObjectId, before = SeatState.extract(g.GameState or {}, g.CurrentRun or {}) }
  call.load = mapLoad(g)
  st.current = call
  wrapEffects(st, g, send, gate and gate.hooks)
  bump(st, "started")
  g.thread(function()
    if gate and Gate then Gate.allowTalk(gate, coroutine.running()) end
    -- The authority already verified set eligibility in this seat's context
    -- (stock UseNPC on the seat's authoritative state), so skip redundant
    -- re-evaluation at the start of PlayTextLines (NarrativeLogic.lua:197).
    local ok, err = pcall(g.PlayTextLines, source, lines, { IgnoreRequirements = true })
    call.played, call.why = ok, (not ok) and (tostring(err):gsub("[^%w_]", "_"):sub(1, 60)) or nil
    call.state = "ended"
  end)
end

-- This seat's input to its private dialogue: the one entry of the CLI
-- (Client:talk) while a private dialogue plays here (the stock dialogue
-- screen's own controls do the same). It wakes the stock line the way the
-- stock controls do (DisplayTextLine 985-1000): NarrativeLineNextInput, or
-- NarrativeLineChoiceInput with the chosen component of the open dialogue
-- screen (UILogic.lua OnScreenOpened: ActiveScreens.Dialog) in
-- NotifyResultsTable. op: advance | vote (choose) with option k.
local NEXT, CHOICE = "NarrativeLineNextInput", "NarrativeLineChoiceInput"
function TalkLocal.input(st, op, k)
  local g = rom.game
  local call = st.current
  if not call or call.state ~= "playing" then return nil, "no private dialogue here" end
  call.inputs = call.inputs or {}
  if op == "advance" then
    if type(g.HasWaitUntil) ~= "function" or not g.HasWaitUntil(NEXT) then return nil, "the line is not waiting for advance" end
    call.inputs[#call.inputs + 1] = "advance"
    g.notifyExistingWaiters(NEXT)
    return true
  end
  if op == "vote" or op == "choose" then
    local screen = type(g.ActiveScreens) == "table" and g.ActiveScreens.Dialog
    local ids = type(screen) == "table" and screen.ChoiceIds
    if type(g.HasWaitUntil) ~= "function" or not g.HasWaitUntil(CHOICE) or type(ids) ~= "table" then
      return nil, "the line is not waiting for a choice"
    end
    if type(k) ~= "number" or ids[k] == nil then return nil, "no option " .. tostring(k) end
    call.inputs[#call.inputs + 1] = "choose:" .. k
    g.NotifyResultsTable[CHOICE] = ids[k]
    g.notifyExistingWaiters(CHOICE)
    return true
  end
  return nil, "op " .. tostring(op) .. " is not for a private dialogue"
end

function TalkLocal.lines(st, lines)
  local counts = {}
  for k, n in pairs(st and st.counts or {}) do counts[#counts + 1] = k .. ":" .. n end
  table.sort(counts)
  local call = st and (st.current or st.last)
  local g = rom and rom.game
  local screen = g and type(g.ActiveScreens) == "table" and g.ActiveScreens.Dialog or nil
  lines[#lines + 1] = ("talkLocalScreen open=%s portrait=%s closedAfterInterrupt=%d"):format(tostring(screen ~= nil),
    tostring(screen and screen.CurrentPortrait or "none"), st and st.screenClosed or 0)
  lines[#lines + 1] = ("talkLocalView v=%d acked=%s playing=%s id=%s name=%s npc=%s speaker=%s state=%s played=%s ops=%s commitV=%s effects=%s inputs=%s counts=%s"):format(
    st and st.uplink and st.uplink.v or 0, tostring(st and st.uplink and st.uplink.acked or "none"), tostring(st ~= nil and st.current ~= nil),
    tostring(call and call.id or "none"), tostring(call and call.name or "none"), tostring(call and call.npc or "none"),
    tostring(call and call.speaker or "none"), tostring(call and call.state or "none"), tostring(call and call.played),
    tostring(call and call.ops and #call.ops or "none"), tostring(call and call.v or "none"),
    call and #call.effects > 0 and table.concat(call.effects, ",") or "none",
    call and call.inputs and #call.inputs > 0 and table.concat(call.inputs, ",") or "none",
    #counts > 0 and table.concat(counts, ",") or "none")
  if st and st.fallbacks then
    lines[#lines + 1] = Fallback.line(st.fallbacks, "talkLocalFallbacks")
  end
end

return TalkLocal
