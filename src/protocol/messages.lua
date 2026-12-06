local Actions = import("protocol/actions.lua")
local Codec = import("protocol/codec.lua")
local NetBudget = import("protocol/net_budget.lua")

local Messages = {}

Messages.PROTOCOL = 1
Messages.VIEW = 2

function Messages.accepts(protocol)
  return protocol == Messages.PROTOCOL
end

-- taps (optional): press edges since the previous frame of the connection,
-- one count per action bit (Actions order, index 1 = Attack1); a press and
-- release between two 20 Hz samples is not lost (audit B #2,
-- docs/input.md "短按").
function Messages.input(tick, playerId, moveX, moveY, buttons, aimX, aimY, seq, taps)
  return {
    t = "in",
    tick = tick,
    playerId = playerId,
    moveX = moveX,
    moveY = moveY,
    buttons = buttons == nil and 0 or buttons,
    aimX = aimX == nil and 0 or aimX,
    aimY = aimY == nil and 0 or aimY,
    seq = seq,
    taps = taps,
  }
end

-- view = 2 (required): the connection receives snap2/ev2. watch = true asks
-- for a seatless read-only connection; the authority accepts it only with allowWatch.
-- bin (optional): L2 binary wire version negotiated with welcome.bin.
function Messages.hello(name, protocol, view, watch, bin)
  return {
    t = "hello",
    name = name,
    protocol = protocol or Messages.PROTOCOL,
    view = view,
    watch = watch,
    bin = bin,
  }
end

function Messages.welcome(playerId, maxPlayers, bin)
  return { t = "welcome", protocol = Messages.PROTOCOL, playerId = playerId, maxPlayers = maxPlayers, bin = bin }
end

function Messages.ping(id)
  return { t = "ping", id = id }
end

function Messages.pong(id)
  return { t = "pong", id = id }
end

function Messages.error(reason)
  return { t = "error", reason = reason }
end

-- D087: the authority holds a new identity's hello unseated while the team is
-- in a night (new players are seated only at the crossroads); the connection
-- stays open and the authority seats it (welcome) when that changes.
Messages.QUEUE_REASONS = { night = true, loading = true }
function Messages.queue(reason)
  return { t = "queue", reason = reason }
end

function Messages.validQueue(msg)
  if type(msg) ~= "table" or msg.t ~= "queue" or not Messages.QUEUE_REASONS[msg.reason] then return false end
  for k in pairs(msg) do if k ~= "t" and k ~= "reason" then return false end end
  return true
end

local function integer(value, min, max)
  return type(value) == "number" and value >= min and value <= max and value % 1 == 0
end

function Messages.validPing(msg)
  if type(msg) ~= "table" or msg.t ~= "ping" then return false end
  for k in pairs(msg) do if k ~= "t" and k ~= "id" then return false end end
  return integer(msg.id, 1, 9007199254740991)
end

function Messages.validPong(msg)
  if type(msg) ~= "table" or msg.t ~= "pong" then return false end
  for k in pairs(msg) do if k ~= "t" and k ~= "id" then return false end end
  return integer(msg.id, 1, 9007199254740991)
end

function Messages.validAxis(value)
  return type(value) == "number" and value >= -1 and value <= 1
end

function Messages.validPlayerName(name)
  return type(name) == "string" and #name <= 64 and name:find("%S") ~= nil and not name:find("[%z\1-\31\127]")
end

function Messages.validHello(msg)
  return Messages.accepts(msg.protocol) and Messages.validPlayerName(msg.name)
    and msg.view == Messages.VIEW
    and (msg.watch == nil or msg.watch == true)
    and (msg.bin == nil or integer(msg.bin, 1, 16))
end

function Messages.validTick(tick)
  return integer(tick, 0, 9007199254740991)
end

function Messages.boonScope(opportunity)
  if type(opportunity) ~= "string" or #opportunity > 50 then return end
  local room, reward, round = opportunity:match("^([1-9]%d*)/([1-9]%d*)/([1-9]%d*)$")
  room, reward, round = tonumber(room), tonumber(reward), tonumber(round)
  if Messages.validTick(room) and Messages.validTick(reward) and Messages.validTick(round) then
    return room, reward, round
  end
end

local inputFields = {
  t = true, tick = true, playerId = true, seq = true,
  moveX = true, moveY = true, aimX = true, aimY = true, buttons = true, taps = true,
}

Messages.MAX_TAPS = 15 -- press edges of one button within one frame

-- taps: nil, or one count 0..MAX_TAPS per action bit (Actions.COUNT entries).
function Messages.validTaps(taps)
  if taps == nil then return true end
  if type(taps) ~= "table" or #taps ~= Actions.COUNT then return false end
  local count = 0
  for k, v in pairs(taps) do
    count = count + 1
    if not integer(k, 1, Actions.COUNT) or not integer(v, 0, Messages.MAX_TAPS) then return false end
  end
  return count == Actions.COUNT
end

function Messages.validInput(msg, maxPlayers)
  if type(msg) ~= "table" or msg.t ~= "in" then
    return false
  end
  for key in pairs(msg) do
    if not inputFields[key] then
      return false
    end
  end
  return integer(msg.playerId, 1, maxPlayers)
    and integer(msg.seq, 1, 9007199254740991)
    and Messages.validTick(msg.tick)
    and Messages.validAxis(msg.moveX) and Messages.validAxis(msg.moveY)
    and Messages.validAxis(msg.aimX) and Messages.validAxis(msg.aimY)
    and Messages.validAim(msg.aimX, msg.aimY)
    and Actions.validMask(msg.buttons)
    and Messages.validTaps(msg.taps)
end

-- aimX/aimY: a world direction in the moveX/moveY frame (hack/aim.lua);
-- both zero means no aim, otherwise the vector is at least AIM_MIN long.
Messages.AIM_MIN = 0.05

function Messages.validAim(aimX, aimY)
  return (aimX == 0 and aimY == 0) or aimX * aimX + aimY * aimY >= Messages.AIM_MIN * Messages.AIM_MIN
end

-- Snapshot v2 and event stream (docs/research/guest-render.md section 9;
-- implementation notes in docs/view-protocol.md).

-- frameEnts: entities of one whole snap2 (all parts together).
local VIEW_LIMITS = { ents = 1024, events = 1024, seats = 16, opts = 8, frameEnts = 4096 }
Messages.VIEW_LIMITS = VIEW_LIMITS

local function finiteNumber(value)
  return type(value) == "number" and value == value and value > -math.huge and value < math.huge
end

-- Resource names are stock identifiers (animations, units, obstacles, boons).
function Messages.validResourceName(name)
  return type(name) == "string" and #name >= 1 and #name <= 64 and name:match("^[%w_]+$") ~= nil
end

-- Stock audio cue path (D041/D065): e.g. "/VO/Melinoe_0001". Never localized text.
function Messages.validCue(cue)
  return type(cue) == "string" and #cue >= 2 and #cue <= 128
    and cue:match("^/[%w_/%- ]+$") ~= nil and not cue:find("[%z\1-\31\127]")
end

-- Stock animation identifier (D099: allows hyphenated SJSON names like "FireFootstepL-Spawner").
function Messages.validAnimName(name)
  return type(name) == "string" and #name >= 1 and #name <= 96
    and name:match("^[%w_%-%.:]+$") ~= nil and not name:find("[%z\1-\31\127]")
end

-- Stock asset/icon path (D099: e.g. "GUI\\Icons\\Currency" or "GUI/Icons/Currency").
function Messages.validAssetPath(path)
  return type(path) == "string" and #path >= 1 and #path <= 128
    and path:match("^[%w_%-%./\\]+$") ~= nil and not path:find("..", 1, true) and not path:find("[%z\1-\31\127]")
end

-- Stock text/localization key (D099: overhead / in-combat text keys, never free prose).
function Messages.validTextKey(text)
  return type(text) == "string" and #text >= 1 and #text <= 128
    and text:match("^[%w_%-%.:/@\\!{}+%% ]+$") ~= nil and not text:find("[%z\1-\31\127]")
end

-- A seat block reason (Game:SeatInputBlock): talk, cutscene, or stock:<retail
-- block name or flag>.
Messages.MAX_BLOCK_REASONS = 16
function Messages.validBlockReason(reason)
  return type(reason) == "string" and #reason >= 1 and #reason <= 80 and reason:match("^[%w_]+:?[%w_]*$") ~= nil
end

function Messages.validEntityKey(key)
  return type(key) == "string" and #key <= 32 and key:match("^%d+:p?%d+$") ~= nil
end

local function optional(value, check)
  return value == nil or check(value)
end

local function onlyKeys(msg, allowed)
  for key in pairs(msg) do
    if not allowed[key] then return false end
  end
  return true
end

local function set(...)
  local out = {}
  for _, key in ipairs({ ... }) do out[key] = true end
  return out
end

-- D088: a player's personal closure (gameplay/closure.lua) in parts, both
-- ways: the window sends the one it brings after its welcome; the authority
-- sends the seat's on `leave`. closureAck: the authority adopted (or refused)
-- the one the window brought.
Messages.CLOSURE_PART_BYTES = 48 * 1024
Messages.CLOSURE_MAX_PARTS = 64
function Messages.closurePart(id, i, n, s) return { t = "closure", id = id, i = i, n = n, s = s } end
function Messages.validClosurePart(msg)
  return type(msg) == "table" and msg.t == "closure" and integer(msg.id, 1, 2^31) and integer(msg.n, 1, Messages.CLOSURE_MAX_PARTS)
    and integer(msg.i, 1, msg.n) and type(msg.s) == "string" and #msg.s <= Messages.CLOSURE_PART_BYTES
    and onlyKeys(msg, set("t", "id", "i", "n", "s"))
end
function Messages.closureAck(id, result, applied, refused, dropped)
  return { t = "closureAck", id = id, result = result, applied = applied, refused = refused, dropped = dropped }
end
function Messages.validClosureAck(msg)
  return type(msg) == "table" and msg.t == "closureAck" and integer(msg.id, 1, 2^31)
    and (msg.result == "adopted" or msg.result == "refused") and integer(msg.applied, 0, 2^31)
    and integer(msg.refused, 0, 2^31) and integer(msg.dropped, 0, 2^31)
    and onlyKeys(msg, set("t", "id", "result", "applied", "refused", "dropped"))
end
function Messages.leave() return { t = "leave" } end
function Messages.validLeave(msg) return type(msg) == "table" and msg.t == "leave" and onlyKeys(msg, set("t")) end

local function denseArray(list, maxCount, item)
  if type(list) ~= "table" or #list > maxCount then return false end
  local count = 0
  for key, value in pairs(list) do
    count = count + 1
    if not integer(key, 1, #list) or not item(value) then return false end
  end
  return count == #list
end

-- D137 §9.1 unified canonical entity & object enums (single source of truth shared with protocol/bin_wire.lua).
Messages.ENTITY_CLASS_LIST = { "hero", "unit", "proj", "obj", "fx" }
Messages.OBJECT_STATE_LIST = { "intact", "broken", "locked", "unlocked", "used", "present", "taken", "available" }
Messages.OBJECT_KIND_LIST = { "door", "loot", "pickup", "breakable", "fountain", "other" }

local ENTITY_CLASSES = set("hero", "unit", "obj", "proj", "fx")
local OBJECT_STATES = set("intact", "broken", "locked", "unlocked", "used", "present", "taken", "available")
local OBJECT_KINDS = set("door", "loot", "pickup", "breakable", "fountain", "other")
Messages.ENTITY_CLASSES = ENTITY_CLASSES
Messages.OBJECT_STATES = OBJECT_STATES
Messages.OBJECT_KINDS = OBJECT_KINDS
-- D041: act (current weapon action), hitT (tick of the last hp drop); a
-- projectile entity (c = "proj") carries o (owner key), t0 (spawn tick), spd,
-- rng, optional sc/br/sm/ft/tgt (D097 native projectile params).
local ENTITY_FIELDS = set("k", "id", "c", "n", "s", "x", "y", "a", "vx", "vy", "hp", "mhp", "al", "vis", "sc", "st", "sub",
  "act", "hitT", "tp", "o", "t0", "spd", "rng", "br", "sm", "ft", "tgt")
local ENTITY_NUMBERS = { "x", "y", "a", "vx", "vy", "hp", "mhp", "vis", "sc", "spd", "rng", "br", "sm" }
-- Weapon phases: charge (pre-attack / charge start), fire, recover (post
-- attack); spawn is the unit's own activation (w = the unit name).
local ACT_PHASES = set("charge", "fire", "recover", "spawn")
Messages.ACT_PHASES = ACT_PHASES
local ACT_FIELDS = set("w", "ph", "t0")
-- D137 §9.4 V-06: purged pure visual pres_mirror fields (intro, bnr, bgm) from ROOM_FIELDS.
-- D137 §9.1/§9.3 Bug 2: added M-02 flipped, M-03 encounterName & encounterSpawns, MP-09 buy.
local ROOM_FIELDS = set("name", "inst", "exits", "combat", "sync", "wait", "exit", "dlg", "gat", "mode", "ld", "tm", "fb", "cr", "boss", "clear", "cut", "flipped", "encounterName", "encounterSpawns", "buy")
local BOSS_BAR_FIELDS = set("id", "name", "hp", "mhp", "arm", "marm", "sh", "st", "sts", "ph", "phs", "grp", "inv")
Messages.MAX_BOSS_BARS = 8
local CLEAR_FIELDS = set("id", "kind", "time", "shrine", "msg", "left", "closed")
local CLEAR_KINDS = set("underworld", "surface", "dream")
local CLEAR_SEATS = set("open", "closed", "offline")
Messages.RUN_CLEAR_OPS = set("close")
-- Locking cutscene / presentation global barrier (D093, authority/cutscene.lua)
-- and guest local major-cutscene replay cue (D095, client/cutscene_play.lua).
local CUT_FIELDS = set("id", "kind", "states", "left", "cue")
local CUT_STATES = set("watching", "done", "skipped")
Messages.CUTSCENE_OPS = set("done", "skip")
Messages.CUTSCENE_CUE_OPS = set(
  "interstitial",
  "death",
  "hub_respawn",
  "hub_post_credits",
  "biome_map",
  "restoration_illustration",
  "flashback_memory"
)
local CUT_CUE_TABLES = set("RunIntroData", "GameOutroData", "QuestData", "RoomData", "HubRoomData", "ScreenData")
local CUT_CUE_FIELDS = set(
  "op", "tbl", "key", "idx", "allowSkip", "ignoreFrames",
  "cleared", "trueEnding", "bountyCleared", "activeBounty", "dreamRun",
  "roomSet", "encounter", "firstPlay", "biomeStart", "biomeEnd", "skipWait", "load"
)
local CUT_CUE_BOOLS = { "allowSkip", "ignoreFrames", "cleared", "trueEnding", "bountyCleared", "dreamRun", "firstPlay", "skipWait" }
local CUT_CUE_NAMES = { "key", "activeBounty", "roomSet", "encounter", "biomeStart", "biomeEnd" }
-- The story scenes (M0 G12/G13, docs/story.md): the remembrance (hack/flashback.lua:
-- by = the seat playing the form, ph = on | back) and the end credits
-- (hack/credits.lua: ph, el = scroll seconds so far, dur = the schedule's length).
local FLASHBACK_FIELDS = set("by", "form", "ph")
local FLASHBACK_PHASES = set("on", "back")
local CREDITS_FIELDS = set("ph", "el", "dur")
local CREDITS_PHASES = set("finale", "scroll", "ended", "done")
-- Cross-room exit vote (D039, authority/exit_vote.lua): the prompt is state.
local EXIT_FIELDS = set("id", "door", "to", "reward", "initiator", "t0", "deadline", "left", "votes", "res")
local EXIT_VOTES = set("confirm", "cancel", "pending", "offline")
local EXIT_RESULTS = set("go", "void", "timeout")
Messages.EXIT_OPS = set("start", "confirm", "cancel")
-- Room-entry barrier (D036): "waiting" until every online view = 2 guest sent
-- roomReady for this inst (or the timeout), then "running".
local SYNC_STATES = set("waiting", "running")
local HUD_FIELDS = set("hp", "mhp", "mp", "mmp", "blk", "bmv", "wpn", "ls", "tr")
-- blk: the authority blocks this seat's input (a dialogue, D056; audit B #5):
-- the guest's local hero stands still.
local HUD_NUMBERS = { "hp", "mhp", "mp", "mmp" }
local SNAP2_FIELDS = set("t", "v", "tick", "time", "room", "ack", "ents", "hud", "names", "app", "part", "parts", "own")
-- app (D120, optional): each seat's look (client/appearance.lua), an array
-- indexed by seat like names: false for an empty seat, else costume (a
-- catalog id), color (RGBA 0..255) and model (reserved for same-skeleton
-- GrannyModel packs, V5/V6; absent today). A snapshot without app: every
-- window paints the seat defaults.
local APP_FIELDS = set("costume", "color", "model")
-- own: the receiving seat's prediction configuration (gameplay/seat_config.lua),
-- wallet (gameplay/seat_wallet.lua), open boon choice (D041) and last reward
-- grant (guestui local presentation), only in the snap2 sent to that seat's connection.
local OWN_FIELDS = set("s", "v", "cfg", "wal", "boon", "gr")
local OWN_BOON_FIELDS = set("op", "loot", "stack", "opts")
local OWN_BOON_OPT_FIELDS = set("n", "r", "l", "rep")
local OWN_GRANT_FIELDS = set("seq", "loot", "n")
-- wal: the receiving seat's wallet (gameplay/seat_wallet.lua): v, and r (resource -> amount) when new or due.
local WAL_FIELDS = set("v", "r")
Messages.MAX_WALLET = 256
local CFG_FIELDS = set("w", "tr")
local TRAIT_FIELDS = set("n", "r", "l")
Messages.MAX_OWN_TRAITS = 128
local EV2_FIELDS = set("t", "v", "tick", "list")

-- D137 §9.4 V-06: old pres_mirror / room_intro / banner / bgm visual protocol schemas purged.
-- MP-09 world purchase consensus state in room.buy.
local ROOM_BUY_FIELDS = set("buyId", "item", "confirms", "deadline", "pending")

local function isBoolean(value) return type(value) == "boolean" end
local function isSeat(value) return integer(value, 1, VIEW_LIMITS.seats) end
local function isId(value) return integer(value, 1, 9007199254740991) end
local function validColor(color)
  return denseArray(color, 4, finiteNumber) and #color == 4
end
local function numberRange(min, max, openMin)
  return function(v)
    if not finiteNumber(v) then return false end
    if openMin then return v > min and v <= max end
    return v >= min and v <= max
  end
end

function Messages.validAct(act)
  return type(act) == "table" and onlyKeys(act, ACT_FIELDS) and Messages.validResourceName(act.w)
    and ACT_PHASES[act.ph] == true and Messages.validTick(act.t0)
end

function Messages.validViewEntity(e)
  if type(e) ~= "table" or not onlyKeys(e, ENTITY_FIELDS)
    or not Messages.validEntityKey(e.k) or not ENTITY_CLASSES[e.c]
    or not optional(e.act, Messages.validAct) or not optional(e.hitT, Messages.validTick)
    or not optional(e.tp, isId)
    or not optional(e.o, Messages.validEntityKey) or not optional(e.t0, Messages.validTick)
    or not optional(e.tgt, Messages.validEntityKey) or not optional(e.ft, isBoolean)
    -- A projectile key is "<inst>:p<n>" and only a projectile has one.
    or (e.c == "proj") ~= (e.k:find(":p", 1, true) ~= nil)
    or (e.c ~= "proj" and (e.o ~= nil or e.t0 ~= nil or e.spd ~= nil or e.rng ~= nil
      or e.br ~= nil or e.sm ~= nil or e.ft ~= nil or e.tgt ~= nil))
    or not optional(e.id, isId) or not optional(e.n, Messages.validResourceName)
    or not optional(e.s, isSeat) or not optional(e.al, isBoolean)
    or not optional(e.st, function(v) return OBJECT_STATES[v] == true end)
    or not optional(e.sub, function(v) return OBJECT_KINDS[v] == true end) then return false end
  for _, key in ipairs(ENTITY_NUMBERS) do
    if not optional(e[key], finiteNumber) then return false end
  end
  if (e.br ~= nil and e.br <= 0) or (e.sm ~= nil and e.sm <= 0) then return false end
  return true
end

function Messages.validExit(exit)
  return type(exit) == "table" and onlyKeys(exit, EXIT_FIELDS) and isId(exit.id) and isId(exit.door)
    and optional(exit.to, Messages.validResourceName) and optional(exit.reward, Messages.validResourceName)
    and isSeat(exit.initiator) and finiteNumber(exit.t0) and finiteNumber(exit.deadline) and exit.deadline >= exit.t0
    and finiteNumber(exit.left) and exit.left >= 0
    and denseArray(exit.votes, VIEW_LIMITS.seats, function(v) return EXIT_VOTES[v] == true end) and #exit.votes >= 1
    and optional(exit.res, function(v) return EXIT_RESULTS[v] == true end)
end

-- Dialogue as state (D056/D063, authority/dialogue.lua): the stock dialogue
-- line a talker's window shows and the main story vote (D057). Text is a stock
-- help text key (key) or, for a line without one, the stock raw text (raw).
local DLG_FIELDS = set("id", "name", "by", "src", "n", "sh", "sp", "key", "raw", "pt", "box", "nar", "wait", "ch", "vote", "au", "ad")
local DLG_VOTE_FIELDS = set("left", "votes", "res", "dec")
local DLG_WAITS = set("advance", "choice", "none")
Messages.TALK_OPS = set("advance", "vote", "cancel")
-- D066 gathering for a main story dialogue: why each seat is awaited.
local GATHER_FIELDS = set("id", "by", "npc", "name", "wait")
local GATHER_REASONS = set("ok", "talking", "far", "offline")

function Messages.validGather(gt)
  return type(gt) == "table" and onlyKeys(gt, GATHER_FIELDS) and isId(gt.id) and isSeat(gt.by)
    and Messages.validResourceName(gt.npc) and Messages.validResourceName(gt.name)
    and denseArray(gt.wait, VIEW_LIMITS.seats, function(v) return GATHER_REASONS[v] == true end) and #gt.wait >= 1
end
Messages.MAX_TALK_CHOICES = 8

function Messages.validRawText(text)
  return type(text) == "string" and #text >= 1 and #text <= 1024 and not text:find("[%z\1-\31\127]")
end

function Messages.validDialogue(d)
  if type(d) ~= "table" or not onlyKeys(d, DLG_FIELDS) or not isId(d.id) or not Messages.validResourceName(d.name)
    or not isSeat(d.by) or not integer(d.n, 0, 100000) then return false end
  for _, key in ipairs({ "src", "sp", "key", "pt", "box" }) do
    if not optional(d[key], Messages.validResourceName) then return false end
  end
  if not optional(d.raw, Messages.validRawText) or not optional(d.nar, function(v) return v == true end)
    or not optional(d.sh, function(v) return v == true end)
    or not optional(d.au, function(v) return v == true end) or not optional(d.ad, isSeat)
    or not optional(d.wait, function(v) return DLG_WAITS[v] == true end) then return false end
  if d.ch ~= nil and not (denseArray(d.ch, Messages.MAX_TALK_CHOICES, Messages.validResourceName) and #d.ch >= 1) then
    return false
  end
  if (d.wait == "choice") ~= (d.ch ~= nil) then return false end
  local vote = d.vote
  if vote == nil then return true end
  return d.ch ~= nil and type(vote) == "table" and onlyKeys(vote, DLG_VOTE_FIELDS) and finiteNumber(vote.left) and vote.left >= 0
    and denseArray(vote.votes, VIEW_LIMITS.seats, function(v) return integer(v, -1, #d.ch) end) and #vote.votes >= 1
    and optional(vote.res, function(v) return integer(v, 1, #d.ch) end) and optional(vote.dec, isSeat)
end

function Messages.validFlashback(fb)
  return type(fb) == "table" and onlyKeys(fb, FLASHBACK_FIELDS) and isSeat(fb.by)
    and Messages.validResourceName(fb.form) and FLASHBACK_PHASES[fb.ph] == true
end

function Messages.validCredits(cr)
  return type(cr) == "table" and onlyKeys(cr, CREDITS_FIELDS) and CREDITS_PHASES[cr.ph] == true
    and optional(cr.el, function(v) return finiteNumber(v) and v >= 0 end)
    and optional(cr.dur, function(v) return finiteNumber(v) and v >= 0 end)
end

-- Active guardian/boss health bar state (D041, guestui): stock HealthBarTextId
-- or unit name key, current/max health, optional armor/hit shields/stage/phase.
function Messages.validBossBar(bar)
  return type(bar) == "table" and onlyKeys(bar, BOSS_BAR_FIELDS) and isId(bar.id)
    and Messages.validResourceName(bar.name)
    and finiteNumber(bar.hp) and bar.hp >= 0 and finiteNumber(bar.mhp) and bar.mhp > 0
    and optional(bar.arm, function(v) return finiteNumber(v) and v >= 0 end)
    and optional(bar.marm, function(v) return finiteNumber(v) and v > 0 end)
    and optional(bar.sh, function(v) return integer(v, 0, 99) end)
    and optional(bar.st, function(v) return integer(v, 1, 99) end)
    and optional(bar.sts, function(v) return integer(v, 1, 99) end)
    and optional(bar.ph, function(v) return integer(v, 1, 99) end)
    and optional(bar.phs, function(v) return integer(v, 1, 99) end)
    and optional(bar.grp, function(v) return v == true end)
    and optional(bar.inv, function(v) return v == true end)
end

-- Per-seat run-clear screen state (D061-2, D039 timer once first seat closes).
function Messages.validRunClear(c)
  return type(c) == "table" and onlyKeys(c, CLEAR_FIELDS) and isId(c.id)
    and CLEAR_KINDS[c.kind] == true and finiteNumber(c.time) and c.time >= 0
    and optional(c.shrine, function(v) return integer(v, 0, 999) end)
    and optional(c.msg, Messages.validResourceName)
    and optional(c.left, function(v) return finiteNumber(v) and v >= 0 end)
    and denseArray(c.closed, VIEW_LIMITS.seats, function(v) return CLEAR_SEATS[v] == true end) and #c.closed >= 1
end

-- Major cutscene replay cue (D095): compact table pointing to read-only stock
-- data plus whitelisted scalar flags (never large strings, tables, or functions).
function Messages.validCutsceneCue(cue)
  if type(cue) ~= "table" or not onlyKeys(cue, CUT_CUE_FIELDS)
    or Messages.CUTSCENE_CUE_OPS[cue.op] ~= true
    or not optional(cue.tbl, function(v) return CUT_CUE_TABLES[v] == true end)
    or not optional(cue.idx, function(v) return integer(v, 1, 1000) end)
    or not optional(cue.load, function(v) return integer(v, 0, 2 ^ 31) end) then
    return false
  end
  for _, k in ipairs(CUT_CUE_BOOLS) do
    if not optional(cue[k], isBoolean) then return false end
  end
  for _, k in ipairs(CUT_CUE_NAMES) do
    if not optional(cue[k], Messages.validResourceName) then return false end
  end
  return true
end

-- Locking cutscene / presentation barrier state (D093, authority/cutscene.lua).
function Messages.validCutsceneState(cut)
  if type(cut) ~= "table" or not onlyKeys(cut, CUT_FIELDS) or not isId(cut.id)
    or not Messages.validResourceName(cut.kind)
    or not (finiteNumber(cut.left) and cut.left >= 0)
    or not optional(cut.cue, Messages.validCutsceneCue)
    or type(cut.states) ~= "table" then
    return false
  end
  local count = 0
  for seat, state in pairs(cut.states) do
    count = count + 1
    if not isSeat(seat) or CUT_STATES[state] ~= true or count > VIEW_LIMITS.seats then return false end
  end
  return count >= 1
end

function Messages.validRoomBuy(buy)
  if type(buy) ~= "table" or not onlyKeys(buy, ROOM_BUY_FIELDS) then return false end
  return optional(buy.buyId, isId)
    and optional(buy.item, Messages.validResourceName)
    and optional(buy.pending, isBoolean)
    and optional(buy.deadline, function(v) return finiteNumber(v) and v >= 0 end)
    and optional(buy.confirms, function(v) return denseArray(v, VIEW_LIMITS.seats, isSeat) end)
end

local function validRoom2(room)
  return type(room) == "table" and onlyKeys(room, ROOM_FIELDS) and Messages.validResourceName(room.name)
    and optional(room.fb, Messages.validFlashback)
    and optional(room.cr, Messages.validCredits)
    and optional(room.exit, Messages.validExit)
    and optional(room.gat, Messages.validGather)
    and optional(room.boss, function(v) return denseArray(v, Messages.MAX_BOSS_BARS, Messages.validBossBar) and #v >= 1 end)
    and optional(room.clear, Messages.validRunClear)
    and optional(room.cut, Messages.validCutsceneState)
    and optional(room.flipped, isBoolean)
    and optional(room.encounterName, Messages.validResourceName)
    and optional(room.encounterSpawns, function(v) return denseArray(v, 256, Messages.validResourceName) end)
    and optional(room.buy, Messages.validRoomBuy)
    -- D075: the one shared dialogue (private dialogues play on their seat's guest).
    and optional(room.dlg, Messages.validDialogue)
    and isId(room.inst) and type(room.exits) == "boolean" and type(room.combat) == "boolean"
    and optional(room.sync, function(v) return SYNC_STATES[v] == true end)
    and optional(room.wait, function(v) return denseArray(v, VIEW_LIMITS.seats, isSeat) end)
    and (room.wait == nil or room.sync ~= nil)
    and (room.mode == nil or room.mode == "local")
    and optional(room.ld, function(v) return integer(v, 0, 2 ^ 31) end) and (room.ld == nil or room.mode ~= nil)
    -- bossmp M4: the world time scale of the seats' units (retail player
    -- slows x simulation speed), only while it is below 1.
    and optional(room.tm, function(v) return finiteNumber(v) and v >= 0 and v < 1 end)
end

-- D137 M-02/M-03 standalone room-entry metadata message (delivered on Lane 0 before LoadMap).
local ROOM_MSG_FIELDS = set("t", "name", "inst", "flipped", "encounterName", "encounterSpawns", "exits", "combat", "mode", "ld")
function Messages.room(name, inst, flipped, encounterName, encounterSpawns, opts)
  if type(name) == "table" then
    local spec = name
    return {
      t = "room",
      name = spec.name,
      inst = spec.inst,
      flipped = spec.flipped == true,
      encounterName = spec.encounterName,
      encounterSpawns = spec.encounterSpawns,
      exits = spec.exits,
      combat = spec.combat,
      mode = spec.mode,
      ld = spec.ld,
    }
  end
  local o = type(opts) == "table" and opts or {}
  return {
    t = "room",
    name = name,
    inst = inst,
    flipped = flipped == true,
    encounterName = encounterName,
    encounterSpawns = encounterSpawns,
    exits = o.exits,
    combat = o.combat,
    mode = o.mode,
    ld = o.ld,
  }
end

function Messages.validRoom(msg)
  return type(msg) == "table" and msg.t == "room" and onlyKeys(msg, ROOM_MSG_FIELDS)
    and Messages.validResourceName(msg.name)
    and isId(msg.inst)
    and isBoolean(msg.flipped)
    and Messages.validResourceName(msg.encounterName)
    and denseArray(msg.encounterSpawns, 256, Messages.validResourceName)
    and optional(msg.exits, isBoolean)
    and optional(msg.combat, isBoolean)
    and (msg.mode == nil or msg.mode == "local")
    and optional(msg.ld, function(v) return integer(v, 0, 2 ^ 31) end)
end

local function validHud(value)
  if value == false then return true end
  if type(value) ~= "table" or not onlyKeys(value, HUD_FIELDS) then return false end
  for _, key in ipairs(HUD_NUMBERS) do
    if not finiteNumber(value[key]) then return false end
  end
  if not optional(value.wpn, Messages.validResourceName) then return false end
  if not optional(value.ls, function(v) return integer(v, 0, 20) end) then return false end
  if not optional(value.tr, function(v) return denseArray(v, 16, Messages.validResourceName) end) then return false end
  -- blk: why the authority blocks the seat (Game:SeatInputBlock reasons:
  -- talk, cutscene, stock:<retail name or flag>); bmv: it may still move.
  if value.bmv ~= nil and (value.bmv ~= true or value.blk == nil) then return false end
  return value.blk == nil or (denseArray(value.blk, Messages.MAX_BLOCK_REASONS, Messages.validBlockReason) and #value.blk >= 1)
end

local function validTraitEntry(t)
  return type(t) == "table" and onlyKeys(t, TRAIT_FIELDS) and Messages.validResourceName(t.n)
    and optional(t.r, Messages.validResourceName) and optional(t.l, function(l) return integer(l, 2, 99) end)
end

function Messages.validOwnConfig(cfg)
  return type(cfg) == "table" and onlyKeys(cfg, CFG_FIELDS) and optional(cfg.w, Messages.validResourceName)
    and denseArray(cfg.tr, Messages.MAX_OWN_TRAITS, validTraitEntry)
end

function Messages.validWallet(wal)
  if type(wal) ~= "table" or not onlyKeys(wal, WAL_FIELDS) or not isId(wal.v) then return false end
  if wal.r == nil then return true end
  if type(wal.r) ~= "table" then return false end
  local n = 0
  for name, amount in pairs(wal.r) do
    n = n + 1
    if n > Messages.MAX_WALLET or not Messages.validResourceName(name) or not finiteNumber(amount) then return false end
  end
  return true
end

local function validBoonOption(o)
  return type(o) == "table" and onlyKeys(o, OWN_BOON_OPT_FIELDS) and Messages.validResourceName(o.n)
    and optional(o.r, Messages.validResourceName) and optional(o.l, function(l) return integer(l, 1, 99) end)
    and optional(o.rep, Messages.validResourceName)
end

function Messages.validOwnBoon(b)
  return type(b) == "table" and onlyKeys(b, OWN_BOON_FIELDS) and Messages.boonScope(b.op) ~= nil
    and Messages.validResourceName(b.loot) and optional(b.stack, function(v) return v == true end)
    and denseArray(b.opts, VIEW_LIMITS.opts, validBoonOption) and #b.opts >= 1
end

function Messages.validOwnGrant(gr)
  return type(gr) == "table" and onlyKeys(gr, OWN_GRANT_FIELDS) and isId(gr.seq)
    and Messages.validResourceName(gr.loot) and optional(gr.n, Messages.validResourceName)
end

function Messages.validOwn(own)
  return type(own) == "table" and onlyKeys(own, OWN_FIELDS) and isSeat(own.s) and isId(own.v)
    and optional(own.cfg, Messages.validOwnConfig) and optional(own.wal, Messages.validWallet)
    and optional(own.boon, Messages.validOwnBoon) and optional(own.gr, Messages.validOwnGrant)
end

-- ack, hud and names are arrays indexed by seat (length maxPlayers). An empty
-- seat has ack 0, hud false and name false; the codec has no sparse arrays or
-- number keys. names: the player name of each held seat (the roster, also while
-- its hero is not in the room or the seat is offline; seat labels, the exit prompt).
function Messages.snap2(tick, time, room, ack, ents, hud, names)
  return { t = "snap2", v = Messages.VIEW, tick = tick, time = time, room = room, ack = ack, ents = ents, hud = hud,
    names = names }
end

function Messages.validSnap2(msg)
  if type(msg) ~= "table" or msg.t ~= "snap2" or msg.v ~= Messages.VIEW or not onlyKeys(msg, SNAP2_FIELDS)
    or not Messages.validTick(msg.tick) or not finiteNumber(msg.time) then return false end
  if msg.room ~= nil and not validRoom2(msg.room) then return false end
  if msg.own ~= nil and not Messages.validOwn(msg.own) then return false end
  if msg.parts ~= nil or msg.part ~= nil then
    if not integer(msg.parts, 1, 4096) or not integer(msg.part, 1, msg.parts) then return false end
  end
  return denseArray(msg.ack, VIEW_LIMITS.seats, Messages.validTick)
    and denseArray(msg.hud, VIEW_LIMITS.seats, validHud)
    and (msg.names == nil or denseArray(msg.names, VIEW_LIMITS.seats, function(name)
      return name == false or Messages.validPlayerName(name)
    end))
    and (msg.app == nil or denseArray(msg.app, VIEW_LIMITS.seats, function(entry)
      return entry == false or Messages.validSeatAppearance(entry)
    end))
    and denseArray(msg.ents, VIEW_LIMITS.ents, Messages.validViewEntity)
end

-- One seat's look in snap2 app (D120). model: an asset path without "..".
function Messages.validSeatAppearance(entry)
  return type(entry) == "table" and onlyKeys(entry, APP_FIELDS) and Messages.validResourceName(entry.costume)
    and denseArray(entry.color, 4, function(v) return integer(v, 0, 255) end) and #entry.color == 4
    and optional(entry.model, function(path) return Messages.validAssetPath(path) and not path:find("..", 1, true) end)
end

local FX_OPS = set("create", "stop", "alpha", "scale", "color")
local PROJECTILE_NUMBERS = { "x", "y", "a", "spd", "rng", "sc", "br", "sm" }

local function projectileKey(key)
  return Messages.validEntityKey(key) and key:find(":p", 1, true) ~= nil
end

local EVENTS = {
  anim = { fields = set("k", "e", "clip", "sp", "sr", "g"), check = function(ev)
    return Messages.validEntityKey(ev.e) and Messages.validResourceName(ev.clip)
      and optional(ev.sp, finiteNumber)
      and optional(ev.sr, function(v) return finiteNumber(v) and v > 0 end)
      and optional(ev.g, Messages.validResourceName)
  end },
  fx = { fields = set("k", "e", "x", "y", "op", "name", "g", "val", "dur", "color", "ox", "oy", "sc", "sr", "a"), check = function(ev)
    if not FX_OPS[ev.op] then return false end
    local anchored = Messages.validEntityKey(ev.e) and ev.x == nil and ev.y == nil
    local placed = ev.e == nil and finiteNumber(ev.x) and finiteNumber(ev.y)
    if not anchored and not placed then return false end
    if (ev.op == "create" or ev.op == "stop") and not Messages.validResourceName(ev.name) then return false end
    if (ev.op == "alpha" or ev.op == "scale") and not finiteNumber(ev.val) then return false end
    if ev.op == "color" and not validColor(ev.color) then return false end
    return optional(ev.name, Messages.validResourceName) and optional(ev.g, Messages.validResourceName)
      and optional(ev.val, finiteNumber) and optional(ev.dur, finiteNumber) and optional(ev.color, validColor)
      and optional(ev.ox, finiteNumber) and optional(ev.oy, finiteNumber)
      and optional(ev.sc, function(v) return finiteNumber(v) and v > 0 end)
      and optional(ev.sr, function(v) return finiteNumber(v) and v > 0 end)
      and optional(ev.a, finiteNumber)
  end },
  between = { fields = set("k", "name", "e", "e2", "x", "y", "x2", "y2", "g", "st", "mst", "uz", "sa"), check = function(ev)
    local hasFromPos = finiteNumber(ev.x) and finiteNumber(ev.y)
    local hasToPos = finiteNumber(ev.x2) and finiteNumber(ev.y2)
    if (ev.x ~= nil or ev.y ~= nil) and not hasFromPos then return false end
    if (ev.x2 ~= nil or ev.y2 ~= nil) and not hasToPos then return false end
    local hasFrom = Messages.validEntityKey(ev.e) or hasFromPos
    local hasTo = Messages.validEntityKey(ev.e2) or hasToPos
    return Messages.validResourceName(ev.name) and hasFrom and hasTo
      and optional(ev.e, Messages.validEntityKey) and optional(ev.e2, Messages.validEntityKey)
      and optional(ev.g, Messages.validResourceName)
      and optional(ev.st, isBoolean) and optional(ev.mst, isBoolean)
      and optional(ev.uz, isBoolean) and optional(ev.sa, isBoolean)
  end },
  proj = { fields = set("k", "p", "n", "o", "x", "y", "a", "spd", "rng", "sc", "br", "sm", "ft", "tgt"), check = function(ev)
    if not projectileKey(ev.p) or not Messages.validResourceName(ev.n)
      or not optional(ev.o, Messages.validEntityKey)
      or not optional(ev.tgt, Messages.validEntityKey)
      or not optional(ev.ft, isBoolean) then return false end
    for _, key in ipairs(PROJECTILE_NUMBERS) do
      if not optional(ev[key], finiteNumber) then return false end
    end
    if (ev.sc ~= nil and ev.sc <= 0) or (ev.br ~= nil and ev.br <= 0) or (ev.sm ~= nil and ev.sm <= 0) then return false end
    return true
  end },
  pend = { fields = set("k", "p"), check = function(ev) return projectileKey(ev.p) end },
  -- D041/D065/D078: stock PlaySpeech voice/subtitle cue (never localized text).
  speech = { fields = set("k", "cue", "e", "q", "sub", "col"), check = function(ev)
    return Messages.validCue(ev.cue) and optional(ev.e, Messages.validEntityKey)
      and optional(ev.q, Messages.validResourceName) and optional(ev.sub, isBoolean)
      and optional(ev.col, validColor)
  end },
}

function Messages.validViewEvent(ev)
  local spec = type(ev) == "table" and EVENTS[ev.k]
  return spec and onlyKeys(ev, spec.fields) and spec.check(ev) == true or false
end

function Messages.ev2(tick, list)
  return { t = "ev2", v = Messages.VIEW, tick = tick, list = list }
end

function Messages.validEv2(msg)
  return type(msg) == "table" and msg.t == "ev2" and msg.v == Messages.VIEW and onlyKeys(msg, EV2_FIELDS)
    and Messages.validTick(msg.tick) and denseArray(msg.list, VIEW_LIMITS.events, Messages.validViewEvent)
    and #msg.list >= 1
end

-- Guest -> authority: this seat has loaded and aligned to room instance inst
-- (docs/view-protocol.md, room-entry barrier). The transport supplies the seat.
function Messages.roomReady(inst)
  return { t = "roomReady", inst = inst }
end

function Messages.validRoomReady(msg)
  return type(msg) == "table" and msg.t == "roomReady" and isId(msg.inst) and onlyKeys(msg, set("t", "inst"))
end

-- Guest -> authority (D080/D074): the minimal frame of the upstream stream.
-- A play client sends at least one frame per network step; in a step with no
-- other frame (no input in the Crossroads local mode, ...) it sends this one.
-- tick: the newest snap2 tick the connection received (0 before the first).
-- The authority only counts its arrival (seat presence).
function Messages.up(tick)
  return { t = "up", tick = tick }
end

function Messages.validUp(msg)
  return type(msg) == "table" and msg.t == "up" and integer(msg.tick, 0, 9007199254740991) and onlyKeys(msg, set("t", "tick"))
end

-- Guest -> authority (D039): start an exit vote at a door (door optional:
-- the authority picks the usable door), or confirm/cancel the running one.
-- The transport supplies the seat.
function Messages.exitVote(op, door)
  return { t = "exitVote", op = op, door = door }
end

function Messages.validExitVote(msg)
  return type(msg) == "table" and msg.t == "exitVote" and Messages.EXIT_OPS[msg.op] == true
    and onlyKeys(msg, set("t", "op", "door")) and optional(msg.door, isId)
    and (msg.door == nil or msg.op == "start")
end

-- Guest -> authority (D093): this seat finished or skipped the active cutscene
-- barrier `id` (op = "done" | "skip"). The transport supplies the seat.
function Messages.cutscene(id, op)
  return { t = "cutscene", id = id, op = op }
end

function Messages.validCutscene(msg)
  return type(msg) == "table" and msg.t == "cutscene" and onlyKeys(msg, set("t", "id", "op"))
    and isId(msg.id) and Messages.CUTSCENE_OPS[msg.op] == true
end

-- The Crossroads local mode (D068) state stream (D074, docs/research/hub-local.md
-- §3.2, authority/hub_stream.lua): a seat's state streamed ahead in versions
-- (manifest + chunks of units), made visible only by a small commit marker.
Messages.HUB_CHUNK = 8 * 1024
Messages.HUB_UNITS = 1024

local function unitName(value)
  return type(value) == "string" and #value >= 1 and #value <= 128 and not value:find("[%z\1-\31\127]")
end
local function digestText(value)
  return type(value) == "string" and #value >= 1 and #value <= 64 and value:match("^%x+$") ~= nil
end

-- Authority -> guest: version v = version base plus the units listed (unit ->
-- chunk count); removed: units no longer in the state; digest: the version's.
function Messages.hubVersion(v, base, units, digest, removed)
  return { t = "hubVersion", v = v, base = base, units = units, digest = digest, removed = removed }
end

function Messages.validHubVersion(msg)
  if type(msg) ~= "table" or msg.t ~= "hubVersion" or not onlyKeys(msg, set("t", "v", "base", "units", "digest", "removed"))
    or not isId(msg.v) or not integer(msg.base, 0, msg.v - 1) or not digestText(msg.digest) or type(msg.units) ~= "table" then
    return false
  end
  local n = 0
  for name, count in pairs(msg.units) do
    n = n + 1
    if not unitName(name) or not integer(count, 1, 4096) or n > Messages.HUB_UNITS then return false end
  end
  return msg.removed == nil or denseArray(msg.removed, Messages.HUB_UNITS, unitName)
end

-- Authority -> guest: chunk i of n of a unit's text in version v.
function Messages.hubChunk(v, unit, i, n, part)
  return { t = "hubChunk", v = v, unit = unit, i = i, n = n, part = part }
end

function Messages.validHubChunk(msg)
  return type(msg) == "table" and msg.t == "hubChunk" and onlyKeys(msg, set("t", "v", "unit", "i", "n", "part"))
    and isId(msg.v) and unitName(msg.unit) and integer(msg.n, 1, 4096) and integer(msg.i, 1, msg.n)
    and type(msg.part) == "string" and #msg.part <= Messages.HUB_CHUNK
end

-- Authority -> guest: version v is visible (the sync point). kind: entry (a
-- death load: the guest runs the retail StartDeathLoop) or resume (as after a
-- hub door); map: the hub map to load; current/previous: the hub session.
-- reinstall: the fixed-frame sync check (D069-3) found a partition differing
-- from the authority's: the guest replaces it in memory, no map load.
-- mirror: puppet mode, the seat's state in memory only (no map load; dialog's
-- local private talk judges its lines on it, D075).
Messages.HUB_KINDS = set("entry", "resume", "reinstall", "mirror")
-- part (reinstall only): which partition the guest replaces (world | personal | all).
Messages.HUB_PARTS = set("world", "personal", "all")
-- load: the authority's map load (SessionState.MapLoads) the commit was made
-- in; snap2's local room names the current one (room.ld): a guest installs
-- only a commit of the current load (hub live run 47: a commit of the
-- Crossroads left before a night was installed at the next night's end).
function Messages.hubCommit(v, digest, kind, map, current, previous, part, load)
  return { t = "hubCommit", v = v, digest = digest, kind = kind, map = map, current = current, previous = previous, part = part, load = load }
end

function Messages.validHubCommit(msg)
  return type(msg) == "table" and msg.t == "hubCommit"
    and onlyKeys(msg, set("t", "v", "digest", "kind", "map", "current", "previous", "part", "load"))
    and optional(msg.load, function(v) return integer(v, 0, 2 ^ 31) end)
    and (msg.part == nil or (msg.kind == "reinstall" and Messages.HUB_PARTS[msg.part] == true))
    and isId(msg.v) and digestText(msg.digest) and Messages.HUB_KINDS[msg.kind] == true
    and (Messages.validResourceName(msg.map) or (msg.kind == "mirror" and msg.map == nil))
    and optional(msg.current, Messages.validResourceName)
    and optional(msg.previous, Messages.validResourceName)
end

-- Guest -> authority: version v was made visible (hubAck) or failed its
-- integrity check (hubNack). The transport supplies the seat.
function Messages.hubAck(v) return { t = "hubAck", v = v } end
function Messages.hubNack(v) return { t = "hubNack", v = v } end
-- Guest -> authority (D069-3): the digests of this seat's personal partition
-- and of the world partition of its GameState at version v (the installed
-- commit), at snap2 tick `tick`.
-- keys (optional): per top-level key digests ("P.<root>.<key>" for the personal
-- partition of the saved state and of the run, "W.<key>"), so a mismatch names the keys that differ.
Messages.HUB_CHECK_KEYS = 1024
function Messages.hubCheck(tick, v, personal, world, keys)
  return { t = "hubCheck", tick = tick, v = v, personal = personal, world = world, keys = keys }
end
function Messages.validHubCheck(msg)
  if type(msg) ~= "table" or msg.t ~= "hubCheck" or not onlyKeys(msg, set("t", "tick", "v", "personal", "world", "keys"))
    or not Messages.validTick(msg.tick) or not isId(msg.v) or not digestText(msg.personal) or not digestText(msg.world) then
    return false
  end
  if msg.keys == nil then return true end
  if type(msg.keys) ~= "table" then return false end
  local n = 0
  for k, d in pairs(msg.keys) do
    n = n + 1
    if n > Messages.HUB_CHECK_KEYS or not unitName(k) or not digestText(d) then return false end
  end
  return true
end

-- The Crossroads presence relay (H3; D073: display data, eventually
-- consistent, not part of synchronization). Guest -> authority: where this
-- seat's local hero is. busy: talk | screen (the D066 gathering reads it).
local HUB_BUSY = set("talk", "screen")
local function finitePos(v) return type(v) == "number" and v == v and v > -1e7 and v < 1e7 end
function Messages.hubPos(map, x, y, a, busy, tp, wpn, act, aseq)
  return { t = "hubPos", map = map, x = x, y = y, a = a, busy = busy, tp = tp, wpn = wpn, act = act, aseq = aseq }
end
function Messages.validHubPos(msg)
  return type(msg) == "table" and msg.t == "hubPos" and onlyKeys(msg, set("t", "map", "x", "y", "a", "busy", "tp", "wpn", "act", "aseq"))
    and Messages.validResourceName(msg.map) and finitePos(msg.x) and finitePos(msg.y) and finitePos(msg.a)
    and (msg.busy == nil or HUB_BUSY[msg.busy] == true) and optional(msg.tp, isId)
    and optional(msg.wpn, Messages.validResourceName)
    and optional(msg.act, Messages.validResourceName) and optional(msg.aseq, isId)
end

-- Authority -> guest: every other seat's newest position (any map; the guest
-- draws the ones on its own map). peers: dense array of { s, map, x, y, a, busy, name, tp, wpn, act, aseq }.
local PEER_FIELDS = set("s", "map", "x", "y", "a", "busy", "name", "tp", "wpn", "act", "aseq")
function Messages.hubPeers(peers) return { t = "hubPeers", peers = peers } end
function Messages.validHubPeers(msg)
  return type(msg) == "table" and msg.t == "hubPeers" and onlyKeys(msg, set("t", "peers"))
    and denseArray(msg.peers, VIEW_LIMITS.seats, function(p)
      return type(p) == "table" and onlyKeys(p, PEER_FIELDS) and isSeat(p.s) and Messages.validResourceName(p.map)
        and finitePos(p.x) and finitePos(p.y) and finitePos(p.a) and (p.busy == nil or HUB_BUSY[p.busy] == true)
        and (p.name == nil or Messages.validPlayerName(p.name)) and optional(p.tp, isId)
        and optional(p.wpn, Messages.validResourceName)
        and optional(p.act, Messages.validResourceName) and optional(p.aseq, isId)
    end)
end

-- The merge sync point (D072, hub H3.5): a seat enters a map another seat is
-- on. Authority -> guest: hubMergeReq (send your increments up, hold input);
-- guest -> authority: hubMergeReady (my uplink is at version v); authority ->
-- guest: hubMergeDone (the reduced world is commit v; then release input).
function Messages.hubMergeReq(id, map) return { t = "hubMergeReq", id = id, map = map } end
function Messages.validHubMergeReq(msg)
  return type(msg) == "table" and msg.t == "hubMergeReq" and onlyKeys(msg, set("t", "id", "map")) and isId(msg.id)
    and Messages.validResourceName(msg.map)
end
function Messages.hubMergeReady(id, v) return { t = "hubMergeReady", id = id, v = v } end
function Messages.validHubMergeReady(msg)
  return type(msg) == "table" and msg.t == "hubMergeReady" and onlyKeys(msg, set("t", "id", "v")) and isId(msg.id)
    and integer(msg.v, 0, 9007199254740991)
end
function Messages.hubMergeDone(id, v) return { t = "hubMergeDone", id = id, v = v } end
function Messages.validHubMergeDone(msg)
  return type(msg) == "table" and msg.t == "hubMergeDone" and onlyKeys(msg, set("t", "id", "v")) and isId(msg.id) and isId(msg.v)
end

-- The departure sync point (D068, hub H6): a seat used a departure door in
-- its local Crossroads (stock UseEscapeDoor / UseDreamRunDoor, refused there).
-- kind: escape | dream; door: the door's object id; map, x, y: where it is;
-- reach: its use distance (the seat's InteractDistance or the default).
Messages.HUB_DEPART_KINDS = set("escape", "dream")
function Messages.hubDepart(kind, door, map, x, y, reach)
  return { t = "hubDepart", kind = kind, door = door, map = map, x = x, y = y, reach = reach }
end
function Messages.validHubDepart(msg)
  return type(msg) == "table" and msg.t == "hubDepart" and onlyKeys(msg, set("t", "kind", "door", "map", "x", "y", "reach"))
    and Messages.HUB_DEPART_KINDS[msg.kind] == true and isId(msg.door) and Messages.validResourceName(msg.map)
    and finiteNumber(msg.x) and finiteNumber(msg.y) and finiteNumber(msg.reach) and msg.reach > 0 and msg.reach <= 5000
end

-- A world write request from the local Crossroads (D069-2, hub H5,
-- docs/research/hub-local.md §1.3 (a)): kind names the interaction, target
-- its object (a garden plot id). The authority judges it by retail in the
-- seat's context, runs retail's data part there and answers with the commit
-- that carries the result (v), or denied with why.
-- arg: the kind's argument (plant: the seed's resource name); multi: plant
-- every empty plot too (retail's multi-plant button).
-- shrine: the vow altar's lease (§1.3 (b)); shrineClose: its end, with the
-- holder's screen actions (acts), executed on the authority as one commit.
-- time: a time passage the seat's local retail asked for (hack/world_clock.lua;
-- target = ticks, arg = the retail clock function).
-- quest: the Fated List (M0 G11, hack/quest_log.lua): target the quest's
-- name, arg view | cashout.
-- cook: finished cauldron recipe (UseCauldronCookComplete, target cauldron id).
Messages.HUB_CLAIM_KINDS = set("harvest", "plant", "shrine", "shrineClose", "time", "quest", "cook")
Messages.SHRINE_ACTS = set("up", "down", "reset")
Messages.SHRINE_ACTS_MAX = 64
Messages.QUEST_OPS = set("view", "cashout")
function Messages.validShrineActs(acts)
  if type(acts) ~= "table" or #acts > Messages.SHRINE_ACTS_MAX then return false end
  local n = 0
  for _ in pairs(acts) do n = n + 1 end
  if n ~= #acts then return false end
  for _, a in ipairs(acts) do
    if type(a) ~= "table" or not onlyKeys(a, set("op", "name")) or Messages.SHRINE_ACTS[a.op] ~= true then return false end
    if a.op == "reset" then if a.name ~= nil then return false end
    elseif not Messages.validResourceName(a.name) then return false end
  end
  return true
end
function Messages.hubClaim(id, kind, target, arg, multi, acts)
  return { t = "hubClaim", id = id, kind = kind, target = target, arg = arg, multi = multi or nil, acts = acts }
end
function Messages.validHubClaim(msg)
  return type(msg) == "table" and msg.t == "hubClaim" and onlyKeys(msg, set("t", "id", "kind", "target", "arg", "multi", "acts")) and isId(msg.id)
    and Messages.HUB_CLAIM_KINDS[msg.kind] == true
    and (msg.arg == nil or Messages.validResourceName(msg.arg)) and (msg.multi == nil or msg.multi == true)
    and ((msg.kind ~= "plant" and msg.kind ~= "time") or msg.arg ~= nil)
    and (msg.kind == "quest" and Messages.validResourceName(msg.target) and Messages.QUEST_OPS[msg.arg] == true
      or msg.kind ~= "quest" and isId(msg.target))
    and ((msg.kind == "shrineClose") == (msg.acts ~= nil)) and (msg.acts == nil or Messages.validShrineActs(msg.acts))
end
function Messages.hubClaimResult(id, ok, why, v)
  return { t = "hubClaimResult", id = id, ok = ok, why = why, v = v }
end
function Messages.validHubClaimResult(msg)
  return type(msg) == "table" and msg.t == "hubClaimResult" and onlyKeys(msg, set("t", "id", "ok", "why", "v")) and isId(msg.id)
    and type(msg.ok) == "boolean" and (msg.why == nil or Messages.validRawText(msg.why)) and (msg.v == nil or isId(msg.v))
end

-- A main story dialogue in the local Crossroads (hub H7, D066/D089; §4): the seat's
-- local retail chose main story lines at an NPC; they play as the team's
-- shared dialogue (authority data, every window presents). x, y (optional):
-- where the NPC stands on the initiator's map (for NPCs that move locally,
-- such as Hecate in Flashback_Hub_Main).
function Messages.hubTalk(npc, lines, x, y) return { t = "hubTalk", npc = npc, lines = lines, x = x, y = y } end
function Messages.validHubTalk(msg)
  return type(msg) == "table" and msg.t == "hubTalk" and onlyKeys(msg, set("t", "npc", "lines", "x", "y"))
    and Messages.validResourceName(msg.npc) and Messages.validResourceName(msg.lines)
    and ((msg.x == nil and msg.y == nil) or (finitePos(msg.x) and finitePos(msg.y)))
end

-- A world purchase from the local Crossroads (hub H7, perseat D061-6): the
-- seat's local cauldron purchase starts it, the other seats confirm or cancel.
Messages.HUB_BUY_OPS = set("start", "confirm", "cancel")
function Messages.hubBuy(op, item) return { t = "hubBuy", op = op, item = item } end
function Messages.validHubBuy(msg)
  return type(msg) == "table" and msg.t == "hubBuy" and onlyKeys(msg, set("t", "op", "item")) and Messages.HUB_BUY_OPS[msg.op] == true
    and (msg.item == nil or Messages.validResourceName(msg.item)) and (msg.op ~= "start" or msg.item ~= nil)
end

-- A main story gift in the local Crossroads (hub H7, perseat D064): the
-- seat's local gift chose a main story tier; it is the team's gift.
function Messages.hubGift(npc, resource, amount, lines)
  return { t = "hubGift", npc = npc, resource = resource, amount = amount, lines = lines }
end
function Messages.validHubGift(msg)
  return type(msg) == "table" and msg.t == "hubGift" and onlyKeys(msg, set("t", "npc", "resource", "amount", "lines"))
    and Messages.validResourceName(msg.npc) and Messages.validResourceName(msg.resource) and integer(msg.amount, 1, 999)
    and Messages.validResourceName(msg.lines)
end

function Messages.validHubReceipt(msg)
  return type(msg) == "table" and (msg.t == "hubAck" or msg.t == "hubNack") and onlyKeys(msg, set("t", "v")) and isId(msg.v)

end

-- Guest -> authority (D056/D057): advance the dialogue line (initiator) or
-- vote option k of a choice line. The transport supplies the seat.
function Messages.talk(op, k)
  return { t = "talk", op = op, k = k }
end

function Messages.validTalk(msg)
  return type(msg) == "table" and msg.t == "talk" and Messages.TALK_OPS[msg.op] == true
    and onlyKeys(msg, set("t", "op", "k")) and optional(msg.k, function(k) return integer(k, 1, Messages.MAX_TALK_CHOICES) end)
    and ((msg.op == "vote") == (msg.k ~= nil))
end

-- D075 local private dialogue (docs/research/dialogue-local.md).
-- Authority -> the talker's guest: play TextLines `name` with the NPC (object
-- `npc`, stock name `src`, optional stock NPCVariantData `var`) as the
-- speaker; `pv` is the authority's version of the seat's personal state.
function Messages.talkLocal(id, name, npc, src, var, pv)
  return { t = "talkLocal", id = id, name = name, npc = npc, src = src, var = var, pv = pv }
end

function Messages.validTalkLocal(msg)
  return type(msg) == "table" and msg.t == "talkLocal" and onlyKeys(msg, set("t", "id", "name", "npc", "src", "var", "pv"))
    and isId(msg.id) and Messages.validResourceName(msg.name) and optional(msg.npc, isId)
    and optional(msg.src, Messages.validResourceName) and optional(msg.var, Messages.validResourceName)
    and integer(msg.pv, 0, 9007199254740991)
end

-- Guest -> authority: a line function of call `id` that changes the room,
-- the hero or the world (gameplay/talk_effects.lua A or exit), named and
-- found by its occurrence `occ` (1-based) in the stock TextLines table
-- (deterministic walk, Talk.occurrences). The authority runs it.
function Messages.talkEffect(id, fn, occ)
  return { t = "talkEffect", id = id, fn = fn, occ = occ }
end

function Messages.validTalkEffect(msg)
  return type(msg) == "table" and msg.t == "talkEffect" and onlyKeys(msg, set("t", "id", "fn", "occ"))
    and isId(msg.id) and Messages.validResourceName(msg.fn) and integer(msg.occ, 1, 4096)
end

-- Guest -> authority: call `id` ended on the guest; its records are in the
-- personal state version `v` (seatCommit), `played` false when the guest
-- could not play it (why).
function Messages.talkDone(id, v, played, why)
  return { t = "talkDone", id = id, v = v, played = played, why = why }
end

function Messages.validTalkDone(msg)
  return type(msg) == "table" and msg.t == "talkDone" and onlyKeys(msg, set("t", "id", "v", "played", "why"))
    and isId(msg.id) and integer(msg.v, 0, 9007199254740991) and isBoolean(msg.played)
    and optional(msg.why, Messages.validResourceName)
end

-- A personal state value (perseat gameplay/seat_state.lua ops): plain data,
-- string or number keys, depth and size bounded.
local function validSeatValue(value, depth, budget)
  local t = type(value)
  if t == "boolean" or t == "string" then return t ~= "string" or #value <= 4096 end
  if t == "number" then return finiteNumber(value) end
  if t ~= "table" or depth > 8 then return false end
  for k, v in pairs(value) do
    budget.n = budget.n + 1
    if budget.n > 4096 then return false end
    local kt = type(k)
    if not ((kt == "string" and #k <= 128) or (kt == "number" and finiteNumber(k))) then return false end
    if not validSeatValue(v, depth + 1, budget) then return false end
  end
  return true
end

-- The path's shape only: which root and key belong to the seat is the
-- authority's partition check (gameplay/seat_state.lua classify).
-- Ops: set / del (the seat's personal partition), and the merge operators of
-- a commutative world key (D070 class 2, hub H3.5): add (sum: the seat's
-- increment), max, union / once (set when absent). Which key may take which
-- operator is the authority's check (classify).
local SEAT_OPS = set("set", "del", "add", "max", "union", "once")
Messages.SEAT_MERGE_OPS = set("add", "max", "union", "once")
local function validSeatOp(op)
  if type(op) ~= "table" or not onlyKeys(op, set("op", "path", "value")) then return false end
  if not SEAT_OPS[op.op] then return false end
  if (op.op == "add" or op.op == "max") and not finiteNumber(op.value) then return false end
  local path = op.path
  if type(path) ~= "table" or #path < 2 or #path > 3 or not Messages.validResourceName(path[1]) then return false end
  for i = 2, #path do
    local k = path[i]
    if not ((type(k) == "string" and #k >= 1 and #k <= 128) or (type(k) == "number" and finiteNumber(k))) then return false end
  end
  if op.op == "del" then return op.value == nil end
  return op.value ~= nil and validSeatValue(op.value, 0, { n = 0 })
end

-- Guest -> authority: part i of n of the ops that turn the seat's personal
-- state version `base` into version `v` (SeatState.diff/chunk).
function Messages.seatDelta(v, base, i, n, ops)
  return { t = "seatDelta", v = v, base = base, i = i, n = n, ops = ops }
end

function Messages.validSeatDelta(msg)
  return type(msg) == "table" and msg.t == "seatDelta" and onlyKeys(msg, set("t", "v", "base", "i", "n", "ops"))
    and integer(msg.v, 1, 9007199254740991) and integer(msg.base, 0, 9007199254740991) and msg.v == msg.base + 1
    and integer(msg.n, 1, 256) and integer(msg.i, 1, msg.n) and denseArray(msg.ops, 4096, validSeatOp)
end

-- Guest -> authority: version `v` complete; its digest (SeatState.commit).
function Messages.seatCommit(v, base, digest)
  return { t = "seatCommit", v = v, base = base, digest = digest }
end

function Messages.validSeatCommit(msg)
  return type(msg) == "table" and msg.t == "seatCommit" and onlyKeys(msg, set("t", "v", "base", "digest"))
    and integer(msg.v, 1, 9007199254740991) and integer(msg.base, 0, 9007199254740991) and msg.v == msg.base + 1
    and type(msg.digest) == "string" and msg.digest:match("^%x+$") ~= nil and #msg.digest <= 64
end

-- Authority -> guest: the seat's personal state is at version v (applied);
-- resend: the guest's base was not the authority's version (build again from v).
function Messages.seatAck(v, resend, why)
  return { t = "seatAck", v = v, resend = resend or nil, why = why }
end

function Messages.validSeatAck(msg)
  return type(msg) == "table" and msg.t == "seatAck" and onlyKeys(msg, set("t", "v", "resend", "why"))
    and integer(msg.v, 0, 9007199254740991) and optional(msg.resend, function(v) return v == true end)
    and optional(msg.why, Messages.validResourceName)
end

-- Guest -> authority (D037/D041): choose one option from this seat's open
-- boon/hammer/pom share (same StockReward.choose path as CLI `reward choose`).
function Messages.boon(op, choice)
  return { t = "boon", op = op, choice = choice }
end

function Messages.validBoon(msg)
  return type(msg) == "table" and msg.t == "boon" and onlyKeys(msg, set("t", "op", "choice"))
    and Messages.boonScope(msg.op) ~= nil and Messages.validResourceName(msg.choice)
end

-- Guest -> authority (D061-2): this seat closes its run-clear screen.
function Messages.runClear(op)
  return { t = "runClear", op = op or "close" }
end

function Messages.validRunClearMsg(msg)
  return type(msg) == "table" and msg.t == "runClear" and onlyKeys(msg, set("t", "op"))
    and Messages.RUN_CLEAR_OPS[msg.op] == true
end

-- D114/D128: text-bandwidth party voice frames over existing TCP/Steam SDR/Cloud link.
-- Audio payloads are strictly forbidden at the protocol boundary (hard security red line).
Messages.PARTY_VOICE_VERSION = 1
Messages.PARTY_VOICE_KINDS = set("voice_descriptor", "interim", "final")
Messages.PARTY_VOICE_SOURCES = set("voice", "text", "agent")
Messages.PARTY_VOICE_SPEAKER_KINDS = set("human", "agent")
Messages.PARTY_VOICE_FALLBACK_KEYS = set("kokoro", "edge")
Messages.PARTY_VOICE_FORBIDDEN_KEYS = set("audio", "pcm", "wav", "opus", "mp3", "samples", "audioB64", "audio_b64")
Messages.MAX_PARTY_VOICE_SENDER_BYTES = 64
Messages.MAX_PARTY_VOICE_ID_BYTES = 64
Messages.MAX_PARTY_VOICE_TEXT_BYTES = 500
Messages.MAX_PARTY_VOICE_PROMPT_CHARS = 240
Messages.MAX_PARTY_VOICE_PROMPT_BYTES = 720
Messages.MAX_PARTY_VOICE_PRESET_BYTES = 64
Messages.MAX_PARTY_VOICE_LANG_BYTES = 35
Messages.MAX_PARTY_VOICE_FALLBACK_VAL_BYTES = 64
Messages.MAX_PARTY_VOICE_DEPTH = 8
Messages.MAX_PARTY_VOICE_FRAME_BYTES = 4096

local PARTY_VOICE_FIELDS = set(
  "t", "v", "kind", "seat", "seq", "origin", "senderName", "utteranceId",
  "text", "source", "speakerKind", "voicePreset", "voicePrompt",
  "fallbackVoice", "voiceHash", "language", "replyTo", "depth", "done", "hello", "ts"
)

local function validPartyId(value)
  return type(value) == "string" and #value >= 1 and #value <= Messages.MAX_PARTY_VOICE_ID_BYTES
    and value:match("^[%w_%.:%-]+$") ~= nil
end

local function validPartyHash(value)
  return type(value) == "string" and #value == 12 and value:match("^[0-9a-f]+$") ~= nil
end

local function validPartyPreset(value)
  return type(value) == "string" and #value >= 1 and #value <= Messages.MAX_PARTY_VOICE_PRESET_BYTES
    and value:match("^[a-z0-9][a-z0-9_%-]*$") ~= nil
    and value:sub(-1):match("[a-z0-9]") ~= nil
end

local function validPartyLanguage(value)
  return type(value) == "string" and #value >= 2 and #value <= Messages.MAX_PARTY_VOICE_LANG_BYTES
    and value:match("^[A-Za-z0-9%-]+$") ~= nil
end

local function utf8CharCount(s)
  local n = 0
  for i = 1, #s do
    local b = s:byte(i)
    if b < 0x80 or b >= 0xC0 then n = n + 1 end
  end
  return n
end

local function validPartyText(value, maxBytes, allowEmpty)
  if type(value) ~= "string" or #value > maxBytes or value:find("[%z\1-\31\127]") ~= nil then return false end
  if not allowEmpty and value:find("%S") == nil then return false end
  return true
end

local function validPartyPrompt(value)
  if type(value) ~= "string" or #value == 0 or #value > Messages.MAX_PARTY_VOICE_PROMPT_BYTES
    or value:find("[%z\1-\31\127]") ~= nil or value:find("%S") == nil then
    return false
  end
  return utf8CharCount(value) <= Messages.MAX_PARTY_VOICE_PROMPT_CHARS
end

local function validPartyFallback(fb)
  if type(fb) ~= "table" then return false end
  local count = 0
  for k, v in pairs(fb) do
    if Messages.PARTY_VOICE_FORBIDDEN_KEYS[k] then return false end
    if not Messages.PARTY_VOICE_FALLBACK_KEYS[k] then return false end
    if type(v) ~= "string" or #v < 1 or #v > Messages.MAX_PARTY_VOICE_FALLBACK_VAL_BYTES
      or v:find("[%z\1-\31\127]") ~= nil or v:find("%S") == nil then
      return false
    end
    count = count + 1
  end
  return count >= 1
end

function Messages.hasForbiddenPartyVoiceKey(msg)
  if type(msg) ~= "table" then return false end
  for k in pairs(msg) do
    if Messages.PARTY_VOICE_FORBIDDEN_KEYS[k] then return true, k end
  end
  if type(msg.fallbackVoice) == "table" then
    for k in pairs(msg.fallbackVoice) do
      if Messages.PARTY_VOICE_FORBIDDEN_KEYS[k] then return true, k end
    end
  end
  return false
end

function Messages.partyVoice(payload)
  local out = {}
  if type(payload) == "table" then
    for k, v in pairs(payload) do
      if k == "fallbackVoice" and type(v) == "table" then
        local fb = {}
        for fk, fv in pairs(v) do fb[fk] = fv end
        out[k] = fb
      else
        out[k] = v
      end
    end
  end
  out.t = "partyVoice"
  if out.v == nil then out.v = Messages.PARTY_VOICE_VERSION end
  return out
end

function Messages.validPartyVoice(msg, maxPlayers)
  if type(msg) ~= "table" or msg.t ~= "partyVoice" or msg.v ~= Messages.PARTY_VOICE_VERSION then
    return false
  end
  if Messages.hasForbiddenPartyVoiceKey(msg) then return false end
  if not onlyKeys(msg, PARTY_VOICE_FIELDS) then return false end
  if Messages.PARTY_VOICE_KINDS[msg.kind] ~= true then return false end

  local seatCap = VIEW_LIMITS.seats
  if type(maxPlayers) == "number" and maxPlayers >= 1 and maxPlayers <= VIEW_LIMITS.seats then
    seatCap = math.floor(maxPlayers)
  end
  if not optional(msg.seat, function(v) return integer(v, 1, seatCap) end) then return false end
  if not optional(msg.seq, isId) then return false end
  if not optional(msg.origin, validPartyId) then return false end
  if not validPartyText(msg.senderName, Messages.MAX_PARTY_VOICE_SENDER_BYTES, false) then return false end
  if not optional(msg.ts, function(v) return finiteNumber(v) and v >= 0 end) then return false end

  if msg.kind == "voice_descriptor" then
    if msg.utteranceId ~= nil or msg.text ~= nil or msg.source ~= nil
      or msg.replyTo ~= nil or msg.depth ~= nil or msg.done ~= nil then
      return false
    end
    if not validPartyPreset(msg.voicePreset)
      or not validPartyPrompt(msg.voicePrompt)
      or not validPartyFallback(msg.fallbackVoice)
      or not validPartyHash(msg.voiceHash)
      or not optional(msg.language, validPartyLanguage)
      or not optional(msg.speakerKind, function(v) return Messages.PARTY_VOICE_SPEAKER_KINDS[v] == true end)
      or not optional(msg.hello, isBoolean) then
      return false
    end
  elseif msg.kind == "interim" then
    if msg.source ~= nil or msg.speakerKind ~= nil or msg.voicePreset ~= nil
      or msg.voicePrompt ~= nil or msg.fallbackVoice ~= nil or msg.voiceHash ~= nil
      or msg.language ~= nil or msg.replyTo ~= nil or msg.depth ~= nil or msg.hello ~= nil then
      return false
    end
    if not validPartyId(msg.utteranceId)
      or not optional(msg.done, isBoolean)
      or not validPartyText(msg.text, Messages.MAX_PARTY_VOICE_TEXT_BYTES, msg.done == true) then
      return false
    end
  else -- "final"
    if msg.speakerKind ~= nil or msg.voicePreset ~= nil or msg.voicePrompt ~= nil
      or msg.fallbackVoice ~= nil or msg.language ~= nil or msg.done ~= nil or msg.hello ~= nil then
      return false
    end
    if not validPartyId(msg.utteranceId)
      or not validPartyText(msg.text, Messages.MAX_PARTY_VOICE_TEXT_BYTES, false)
      or Messages.PARTY_VOICE_SOURCES[msg.source] ~= true
      or not validPartyHash(msg.voiceHash)
      or not optional(msg.replyTo, validPartyId)
      or not optional(msg.depth, function(v) return integer(v, 0, Messages.MAX_PARTY_VOICE_DEPTH) end) then
      return false
    end
  end

  local okEnc, encoded = pcall(Codec.encode, msg)
  if not okEnc or type(encoded) ~= "string" or #encoded > Messages.MAX_PARTY_VOICE_FRAME_BYTES then
    return false
  end
  return true
end

-- ============================================================================
-- D137 v0.2.0 Unified Source-Agnostic Boundary Protocol Schema (§2.2)
-- ============================================================================

local MAX_U32 = 4294967295
local function isU32(v)
  return integer(v, 0, MAX_U32)
end

local function isNonNegFinite(v)
  return finiteNumber(v) and v >= 0
end

local function isPosFinite(v)
  return finiteNumber(v) and v > 0
end

local VEC2_FIELDS = set("x", "y")
local VEC3_FIELDS = set("x", "y", "z")
local POSE_FIELDS = set("x", "y", "z", "angle")

local function validVec2(v)
  return type(v) == "table" and onlyKeys(v, VEC2_FIELDS)
    and finiteNumber(v.x) and finiteNumber(v.y)
end

local function validVec3(v)
  return type(v) == "table" and onlyKeys(v, VEC3_FIELDS)
    and finiteNumber(v.x) and finiteNumber(v.y) and optional(v.z, finiteNumber)
end

local function validPose(v)
  return type(v) == "table" and onlyKeys(v, POSE_FIELDS)
    and finiteNumber(v.x) and finiteNumber(v.y) and optional(v.z, finiteNumber)
    and finiteNumber(v.angle)
end

local function validU32List(list, maxLen)
  return denseArray(list, maxLen or 64, isU32)
end

-- Common Uplink Envelope (§2.2):
--   { seat, seatGen, roomInst, tpEpoch, viewTick, clientTime }
local ENV_FIELDS = set("seat", "seatGen", "roomInst", "tpEpoch", "viewTick", "clientTime")

function Messages.env(seat, seatGen, roomInst, tpEpoch, viewTick, clientTime)
  return {
    seat = seat,
    seatGen = seatGen,
    roomInst = roomInst,
    tpEpoch = tpEpoch or 0,
    viewTick = viewTick or 0,
    clientTime = clientTime or 0,
  }
end

function Messages.validateEnv(env)
  return type(env) == "table"
    and onlyKeys(env, ENV_FIELDS)
    and isSeat(env.seat)
    and isId(env.seatGen)
    and isId(env.roomInst)
    and Messages.validTick(env.tpEpoch)
    and Messages.validTick(env.viewTick)
    and isNonNegFinite(env.clientTime)
end
Messages.validEnv = Messages.validateEnv

-- Canonical enums for D137 boundary messages (§2.2)
Messages.LOCOMOTION_MODES = set("idle", "walk", "sprint", "blink", "ram", "leap", "knockback", "downed", "dash")
Messages.EARLY_WINDOW_TRIGGERS = set("blink", "release")
Messages.HOLD_CHANNELS = set("cast", "use", "sprint", "hex", "block", "exorcismL", "exorcismR")
Messages.HOLD_REASONS = set("manual", "auto_continue", "sprint_cancel")
Messages.HURT_PRODUCERS = set("client", "auth")
Messages.INTERACT_KINDS = set("use", "gift", "reroll", "special", "garden_plant", "harvest_start")
Messages.MINIGAME_KINDS = set("mining", "exorcism", "fishing")
Messages.MINIGAME_OUTCOMES = set("too_early", "success", "too_late", "way_late", "timeout", "cancel")
Messages.MARKET_TRADE_MODES = set("buy", "sell_one", "sell_all")
Messages.SHRINE_LEASE_OPS = set("acquire", "release")
Messages.SHOP_KINDS = set("world", "well", "surface", "sell")
Messages.SHOP_OPS = set("buy", "speedup", "sell", "reroll")
Messages.D137_EXIT_OPS = set("propose", "confirm", "cancel")
Messages.D137_TALK_OPS = set("advance", "choose")
Messages.D137_HUB_BUY_OPS = set("propose", "confirm", "cancel")

-- Default 3-Lane routing table for all D137 boundary primitives
Messages.D137_LANE = {
  E_POSE = NetBudget.LANE_SNAPSHOT,
  E_AIM_TARGET = NetBudget.LANE_SNAPSHOT,
  E_ATK_CHARGE_START = NetBudget.LANE_EVENT,
  E_ATK_CHARGE_STAGE = NetBudget.LANE_EVENT,
  E_ATK_FIRE = NetBudget.LANE_EVENT,
  E_ATK_CHARGE_CANCEL = NetBudget.LANE_EVENT,
  E_ATK_RELEASE = NetBudget.LANE_EVENT,
  E_ATK_EARLY_WINDOW = NetBudget.LANE_EVENT,
  E_ATK_LOCOMOTION_END = NetBudget.LANE_EVENT,
  E_HOLD = NetBudget.LANE_EVENT,
  E_HIT = NetBudget.LANE_EVENT,
  E_HURT = NetBudget.LANE_EVENT,
  E_INTERACT = NetBudget.LANE_EVENT,
  E_INTERACT_RESULT = NetBudget.LANE_EVENT,
  E_HUB_CLAIM = NetBudget.LANE_EVENT,
  E_SEAT_UPLINK = NetBudget.LANE_EVENT,
  E_HERO_FORCE = NetBudget.LANE_EVENT,
  E_ROOM_READY = NetBudget.LANE_EVENT,
  E_EXIT_VOTE = NetBudget.LANE_EVENT,
  E_TALK = NetBudget.LANE_EVENT,
  E_BOON_CHOOSE = NetBudget.LANE_EVENT,
  E_SPELL_CHOOSE = NetBudget.LANE_EVENT,
  E_TALENT_INVEST = NetBudget.LANE_EVENT,
  E_SHOP_OP = NetBudget.LANE_EVENT,
  E_CUTSCENE = NetBudget.LANE_EVENT,
  E_RUN_CLEAR_CLOSE = NetBudget.LANE_EVENT,
  E_HUB_BUY = NetBudget.LANE_EVENT,
  E_HUB_GIFT = NetBudget.LANE_EVENT,
  E_HUB_DEPART = NetBudget.LANE_EVENT,
  E_LEAVE = NetBudget.LANE_EVENT,
  room = NetBudget.LANE_EVENT,
}

local function buildD137(tag, env, fields, allowedKeys)
  local msg = { t = tag, env = env }
  if type(fields) == "table" then
    for k, v in pairs(fields) do
      if allowedKeys[k] and k ~= "t" and k ~= "env" then
        msg[k] = v
      end
    end
  end
  return msg
end

-- 1. E_POSE (Lane 1)
local E_POSE_FIELDS = set("t", "env", "x", "y", "z", "vx", "vy", "vz", "aimAngle", "mode", "ackSnapTick")
function Messages.ePose(env, fields)
  local msg = buildD137("E_POSE", env, fields, E_POSE_FIELDS)
  if msg.z == nil then msg.z = 0 end
  if msg.vx == nil then msg.vx = 0 end
  if msg.vy == nil then msg.vy = 0 end
  if msg.vz == nil then msg.vz = 0 end
  if msg.aimAngle == nil then msg.aimAngle = 0 end
  if msg.mode == nil then msg.mode = "idle" end
  if msg.ackSnapTick == nil then msg.ackSnapTick = 0 end
  return msg
end
function Messages.validEPose(msg)
  return type(msg) == "table" and msg.t == "E_POSE" and onlyKeys(msg, E_POSE_FIELDS)
    and Messages.validateEnv(msg.env)
    and finiteNumber(msg.x) and finiteNumber(msg.y) and finiteNumber(msg.z)
    and finiteNumber(msg.vx) and finiteNumber(msg.vy) and finiteNumber(msg.vz)
    and finiteNumber(msg.aimAngle)
    and Messages.LOCOMOTION_MODES[msg.mode] == true
    and Messages.validTick(msg.ackSnapTick)
end

-- 2. E_ATK_CHARGE_START (Lane 0)
local E_ATK_CHARGE_START_FIELDS = set("t", "env", "actionId", "weaponName", "chargeStage", "origin", "aimAngle", "targetPoint", "targetStack", "markedTargetKeys")
function Messages.eAtkChargeStart(env, fields)
  return buildD137("E_ATK_CHARGE_START", env, fields, E_ATK_CHARGE_START_FIELDS)
end
function Messages.validEAtkChargeStart(msg)
  return type(msg) == "table" and msg.t == "E_ATK_CHARGE_START" and onlyKeys(msg, E_ATK_CHARGE_START_FIELDS)
    and Messages.validateEnv(msg.env)
    and isId(msg.actionId) and Messages.validResourceName(msg.weaponName)
    and integer(msg.chargeStage, 0, 16)
    and validVec3(msg.origin) and finiteNumber(msg.aimAngle)
    and optional(msg.targetPoint, validVec2)
    and optional(msg.targetStack, validU32List)
    and optional(msg.markedTargetKeys, validU32List)
end

-- 3. E_ATK_CHARGE_STAGE (Lane 0)
local E_ATK_CHARGE_STAGE_FIELDS = set("t", "env", "actionId", "weaponName", "chargeStage", "chargeValue", "targetPoint", "targetStack", "markedTargetKeys")
function Messages.eAtkChargeStage(env, fields)
  return buildD137("E_ATK_CHARGE_STAGE", env, fields, E_ATK_CHARGE_STAGE_FIELDS)
end
function Messages.validEAtkChargeStage(msg)
  return type(msg) == "table" and msg.t == "E_ATK_CHARGE_STAGE" and onlyKeys(msg, E_ATK_CHARGE_STAGE_FIELDS)
    and Messages.validateEnv(msg.env)
    and isId(msg.actionId) and Messages.validResourceName(msg.weaponName)
    and integer(msg.chargeStage, 0, 16) and isNonNegFinite(msg.chargeValue)
    and optional(msg.targetPoint, validVec2)
    and optional(msg.targetStack, validU32List)
    and optional(msg.markedTargetKeys, validU32List)
end

-- 4. E_ATK_FIRE (Lane 0)
local E_ATK_FIRE_FIELDS = set("t", "env", "actionId", "weaponName", "chargeStage", "chargeValue", "isPerfectCharge", "origin", "aimAngle", "targetPoint", "targetStack", "markedTargetKeys", "blinkLandingPose")
function Messages.eAtkFire(env, fields)
  local msg = buildD137("E_ATK_FIRE", env, fields, E_ATK_FIRE_FIELDS)
  if msg.chargeStage == nil then msg.chargeStage = 0 end
  if msg.chargeValue == nil then msg.chargeValue = 0 end
  if msg.isPerfectCharge == nil then msg.isPerfectCharge = false end
  return msg
end
function Messages.validEAtkFire(msg)
  return type(msg) == "table" and msg.t == "E_ATK_FIRE" and onlyKeys(msg, E_ATK_FIRE_FIELDS)
    and Messages.validateEnv(msg.env)
    and isId(msg.actionId) and Messages.validResourceName(msg.weaponName)
    and integer(msg.chargeStage, 0, 16) and isNonNegFinite(msg.chargeValue)
    and isBoolean(msg.isPerfectCharge)
    and validVec3(msg.origin) and finiteNumber(msg.aimAngle)
    and optional(msg.targetPoint, validVec2)
    and optional(msg.targetStack, validU32List)
    and optional(msg.markedTargetKeys, validU32List)
    and optional(msg.blinkLandingPose, validPose)
end

-- 5. E_ATK_CHARGE_CANCEL (Lane 0)
local E_ATK_SIMPLE_FIELDS = set("t", "env", "actionId", "weaponName")
function Messages.eAtkChargeCancel(env, fields)
  return buildD137("E_ATK_CHARGE_CANCEL", env, fields, E_ATK_SIMPLE_FIELDS)
end
function Messages.validEAtkChargeCancel(msg)
  return type(msg) == "table" and msg.t == "E_ATK_CHARGE_CANCEL" and onlyKeys(msg, E_ATK_SIMPLE_FIELDS)
    and Messages.validateEnv(msg.env) and isId(msg.actionId) and Messages.validResourceName(msg.weaponName)
end

-- 6. E_ATK_RELEASE (Lane 0)
function Messages.eAtkRelease(env, fields)
  return buildD137("E_ATK_RELEASE", env, fields, E_ATK_SIMPLE_FIELDS)
end
function Messages.validEAtkRelease(msg)
  return type(msg) == "table" and msg.t == "E_ATK_RELEASE" and onlyKeys(msg, E_ATK_SIMPLE_FIELDS)
    and Messages.validateEnv(msg.env) and isId(msg.actionId) and Messages.validResourceName(msg.weaponName)
end

-- 7. E_ATK_EARLY_WINDOW (Lane 0)
local E_ATK_EARLY_WINDOW_FIELDS = set("t", "env", "actionId", "weaponName", "triggerKind", "windowStartSec", "windowEndSec")
function Messages.eAtkEarlyWindow(env, fields)
  return buildD137("E_ATK_EARLY_WINDOW", env, fields, E_ATK_EARLY_WINDOW_FIELDS)
end
function Messages.validEAtkEarlyWindow(msg)
  return type(msg) == "table" and msg.t == "E_ATK_EARLY_WINDOW" and onlyKeys(msg, E_ATK_EARLY_WINDOW_FIELDS)
    and Messages.validateEnv(msg.env)
    and isId(msg.actionId) and Messages.validResourceName(msg.weaponName)
    and Messages.EARLY_WINDOW_TRIGGERS[msg.triggerKind] == true
    and isNonNegFinite(msg.windowStartSec) and isNonNegFinite(msg.windowEndSec)
    and msg.windowEndSec >= msg.windowStartSec
end

-- 8. E_ATK_LOCOMOTION_END (Lane 0)
local E_ATK_LOCO_END_FIELDS = set("t", "env", "actionId", "weaponName", "blocked", "continueSprint", "canceled", "endPose")
function Messages.eAtkLocomotionEnd(env, fields)
  local msg = buildD137("E_ATK_LOCOMOTION_END", env, fields, E_ATK_LOCO_END_FIELDS)
  if msg.blocked == nil then msg.blocked = false end
  return msg
end
function Messages.validEAtkLocomotionEnd(msg)
  return type(msg) == "table" and msg.t == "E_ATK_LOCOMOTION_END" and onlyKeys(msg, E_ATK_LOCO_END_FIELDS)
    and Messages.validateEnv(msg.env)
    and isId(msg.actionId) and Messages.validResourceName(msg.weaponName)
    and isBoolean(msg.blocked)
    and optional(msg.continueSprint, isBoolean)
    and optional(msg.canceled, isBoolean)
    and validPose(msg.endPose)
end

-- 9. E_HOLD (Lane 0)
local E_HOLD_FIELDS = set("t", "env", "holdSeq", "channel", "pressed", "reason")
function Messages.eHold(env, fields)
  return buildD137("E_HOLD", env, fields, E_HOLD_FIELDS)
end
function Messages.validEHold(msg)
  return type(msg) == "table" and msg.t == "E_HOLD" and onlyKeys(msg, E_HOLD_FIELDS)
    and Messages.validateEnv(msg.env)
    and optional(msg.holdSeq, Messages.validTick)
    and Messages.HOLD_CHANNELS[msg.channel] == true
    and isBoolean(msg.pressed)
    and optional(msg.reason, function(v) return Messages.HOLD_REASONS[v] == true end)
end

-- 10. E_AIM_TARGET (Lane 1)
local E_AIM_TARGET_FIELDS = set("t", "env", "actionId", "targetPoint", "aimAngle", "markedTargetKeys")
function Messages.eAimTarget(env, fields)
  return buildD137("E_AIM_TARGET", env, fields, E_AIM_TARGET_FIELDS)
end
function Messages.validEAimTarget(msg)
  return type(msg) == "table" and msg.t == "E_AIM_TARGET" and onlyKeys(msg, E_AIM_TARGET_FIELDS)
    and Messages.validateEnv(msg.env)
    and optional(msg.actionId, isId)
    and validVec2(msg.targetPoint)
    and optional(msg.aimAngle, finiteNumber)
    and optional(msg.markedTargetKeys, validU32List)
end

-- 11. E_HIT (Lane 0) — closed EffectHitSpec (§2.2)
local EFFECT_HIT_SPEC_FIELDS = set("effectName", "isVulnerability", "modifier", "durationSec", "backstab")
function Messages.validEffectHitSpec(spec)
  return type(spec) == "table" and onlyKeys(spec, EFFECT_HIT_SPEC_FIELDS)
    and optional(spec.effectName, Messages.validResourceName)
    and optional(spec.isVulnerability, isBoolean)
    and optional(spec.modifier, finiteNumber)
    and optional(spec.durationSec, isNonNegFinite)
    and optional(spec.backstab, isBoolean)
end

local E_HIT_FIELDS = set("t", "env", "attackId", "hitSeq", "targetKey", "targetPos", "weaponName", "sourceProjectile", "projectileVolley", "distanceSquared", "chargeMul", "effectArgs")
function Messages.eHit(env, fields)
  local msg = buildD137("E_HIT", env, fields, E_HIT_FIELDS)
  if msg.projectileVolley == nil then msg.projectileVolley = 0 end
  if msg.distanceSquared == nil then msg.distanceSquared = 0 end
  if msg.chargeMul == nil then msg.chargeMul = 1 end
  return msg
end
function Messages.validEHit(msg)
  return type(msg) == "table" and msg.t == "E_HIT" and onlyKeys(msg, E_HIT_FIELDS)
    and Messages.validateEnv(msg.env)
    and isId(msg.attackId) and isId(msg.hitSeq) and isU32(msg.targetKey)
    and validVec2(msg.targetPos)
    and Messages.validResourceName(msg.weaponName)
    and optional(msg.sourceProjectile, Messages.validResourceName)
    and Messages.validTick(msg.projectileVolley)
    and isNonNegFinite(msg.distanceSquared)
    and isPosFinite(msg.chargeMul)
    and optional(msg.effectArgs, Messages.validEffectHitSpec)
end

-- 12. E_HURT (Lane 0)
local E_HURT_FIELDS = set("t", "env", "hurtId", "producer", "sourceKey", "sourceActionSeq", "projKey", "subHitIdx", "weaponName", "heroPos")
function Messages.eHurt(env, fields)
  local msg = buildD137("E_HURT", env, fields, E_HURT_FIELDS)
  if msg.producer == nil then msg.producer = "client" end
  if msg.subHitIdx == nil then msg.subHitIdx = 0 end
  return msg
end
function Messages.validEHurt(msg)
  return type(msg) == "table" and msg.t == "E_HURT" and onlyKeys(msg, E_HURT_FIELDS)
    and Messages.validateEnv(msg.env)
    and isId(msg.hurtId)
    and Messages.HURT_PRODUCERS[msg.producer] == true
    and isU32(msg.sourceKey)
    and Messages.validTick(msg.sourceActionSeq)
    and optional(msg.projKey, isU32)
    and integer(msg.subHitIdx, 0, 65535)
    and Messages.validResourceName(msg.weaponName)
    and validVec2(msg.heroPos)
end

-- 13. E_INTERACT (Lane 0)
local E_INTERACT_FIELDS = set("t", "env", "opId", "targetObjectId", "interactKind", "heroPos", "itemName", "amount", "multiMode")
function Messages.eInteract(env, fields)
  return buildD137("E_INTERACT", env, fields, E_INTERACT_FIELDS)
end
function Messages.validEInteract(msg)
  return type(msg) == "table" and msg.t == "E_INTERACT" and onlyKeys(msg, E_INTERACT_FIELDS)
    and Messages.validateEnv(msg.env)
    and isId(msg.opId) and isId(msg.targetObjectId)
    and Messages.INTERACT_KINDS[msg.interactKind] == true
    and validVec2(msg.heroPos)
    and optional(msg.itemName, Messages.validResourceName)
    and optional(msg.amount, function(v) return integer(v, 1, 999999) end)
    and optional(msg.multiMode, isBoolean)
end

-- 14. E_INTERACT_RESULT (Lane 0)
local E_INTERACT_RESULT_FIELDS = set("t", "env", "sessionId", "windowSeq", "targetObjectId", "kind", "outcome", "inputTick", "harvestCount")
function Messages.eInteractResult(env, fields)
  local msg = buildD137("E_INTERACT_RESULT", env, fields, E_INTERACT_RESULT_FIELDS)
  if msg.harvestCount == nil then msg.harvestCount = 0 end
  return msg
end
function Messages.validEInteractResult(msg)
  return type(msg) == "table" and msg.t == "E_INTERACT_RESULT" and onlyKeys(msg, E_INTERACT_RESULT_FIELDS)
    and Messages.validateEnv(msg.env)
    and isId(msg.sessionId) and Messages.validTick(msg.windowSeq) and isId(msg.targetObjectId)
    and Messages.MINIGAME_KINDS[msg.kind] == true
    and Messages.MINIGAME_OUTCOMES[msg.outcome] == true
    and optional(msg.inputTick, Messages.validTick)
    and integer(msg.harvestCount, 0, 999)
end

-- 15. E_HUB_CLAIM (Lane 0) — closed discriminated union HubClaimPayload (§2.2)
local HUB_CLAIM_PAYLOAD_SCHEMAS = {
  shrine_lease = {
    fields = set("kind", "op"),
    check = function(p) return Messages.SHRINE_LEASE_OPS[p.op] == true end,
  },
  garden_plant = {
    fields = set("kind", "plotId", "seedName", "multiMode"),
    check = function(p)
      return isId(p.plotId) and Messages.validResourceName(p.seedName) and optional(p.multiMode, isBoolean)
    end,
  },
  cauldron_cook = {
    fields = set("kind", "recipeId"),
    check = function(p) return Messages.validResourceName(p.recipeId) end,
  },
  mailbox_order = {
    fields = set("kind", "orderId"),
    check = function(p) return Messages.validResourceName(p.orderId) end,
  },
  familiar_equip = {
    fields = set("kind", "familiarId"),
    check = function(p) return Messages.validResourceName(p.familiarId) end,
  },
  market_trade = {
    fields = set("kind", "mode", "itemKey", "slotIdx"),
    check = function(p)
      return Messages.MARKET_TRADE_MODES[p.mode] == true
        and Messages.validResourceName(p.itemKey)
        and optional(p.slotIdx, function(v) return integer(v, 1, 256) end)
    end,
  },
}

function Messages.validHubClaimPayload(p)
  local schema = type(p) == "table" and HUB_CLAIM_PAYLOAD_SCHEMAS[p.kind]
  return schema ~= nil and onlyKeys(p, schema.fields) and schema.check(p) == true
end

local E_HUB_CLAIM_FIELDS = set("t", "env", "opToken", "payload")
function Messages.eHubClaim(env, fields)
  return buildD137("E_HUB_CLAIM", env, fields, E_HUB_CLAIM_FIELDS)
end
function Messages.validEHubClaim(msg)
  return type(msg) == "table" and msg.t == "E_HUB_CLAIM" and onlyKeys(msg, E_HUB_CLAIM_FIELDS)
    and Messages.validateEnv(msg.env)
    and isId(msg.opToken)
    and Messages.validHubClaimPayload(msg.payload)
end

-- 16. E_SEAT_UPLINK (Lane 0) — closed discriminated union SeatUplinkPatch (§2.2)
local function validArcanaCardStates(cards)
  if type(cards) ~= "table" then return false end
  local n = 0
  for k, v in pairs(cards) do
    n = n + 1
    if n > 64 or not Messages.validResourceName(k) then return false end
    if not (isBoolean(v) or integer(v, 0, 10)) then return false end
  end
  return true
end

local SEAT_UPLINK_PATCH_SCHEMAS = {
  loadout = {
    fields = set("kind", "weapon", "aspect"),
    check = function(p)
      return Messages.validResourceName(p.weapon) and optional(p.aspect, Messages.validResourceName)
    end,
  },
  arcana = {
    fields = set("kind", "layoutIdx", "cardStates"),
    check = function(p)
      return integer(p.layoutIdx, 1, 16) and validArcanaCardStates(p.cardStates)
    end,
  },
  keepsake = {
    fields = set("kind", "traitId"),
    check = function(p) return Messages.validResourceName(p.traitId) end,
  },
  familiar = {
    fields = set("kind", "familiarId", "costumeId"),
    check = function(p)
      return Messages.validResourceName(p.familiarId) and optional(p.costumeId, Messages.validResourceName)
    end,
  },
  narrative = {
    fields = set("kind", "lineId", "choiceId"),
    check = function(p)
      return Messages.validResourceName(p.lineId) and optional(p.choiceId, Messages.validResourceName)
    end,
  },
}

function Messages.validSeatUplinkPatch(p)
  local schema = type(p) == "table" and SEAT_UPLINK_PATCH_SCHEMAS[p.kind]
  return schema ~= nil and onlyKeys(p, schema.fields) and schema.check(p) == true
end

local E_SEAT_UPLINK_FIELDS = set("t", "env", "version", "patch")
function Messages.eSeatUplink(env, fields)
  return buildD137("E_SEAT_UPLINK", env, fields, E_SEAT_UPLINK_FIELDS)
end
function Messages.validESeatUplink(msg)
  return type(msg) == "table" and msg.t == "E_SEAT_UPLINK" and onlyKeys(msg, E_SEAT_UPLINK_FIELDS)
    and Messages.validateEnv(msg.env)
    and Messages.validTick(msg.version)
    and Messages.validSeatUplinkPatch(msg.patch)
end

-- 17. E_HERO_FORCE (Lane 0, Authority -> Client knockback/impulse envelope grant)
local E_HERO_FORCE_FIELDS = set("t", "env", "forceId", "vx", "vy", "vz", "durationSec", "impulse", "sourceKey")
function Messages.eHeroForce(env, fields)
  local msg = buildD137("E_HERO_FORCE", env, fields, E_HERO_FORCE_FIELDS)
  if msg.vz == nil then msg.vz = 0 end
  return msg
end
function Messages.validEHeroForce(msg)
  return type(msg) == "table" and msg.t == "E_HERO_FORCE" and onlyKeys(msg, E_HERO_FORCE_FIELDS)
    and Messages.validateEnv(msg.env)
    and isId(msg.forceId)
    and finiteNumber(msg.vx) and finiteNumber(msg.vy) and finiteNumber(msg.vz)
    and optional(msg.durationSec, isNonNegFinite)
    and optional(msg.impulse, isNonNegFinite)
    and optional(msg.sourceKey, isU32)
end

-- 18. Additional §2.2 consensus & build primitives (E_ROOM_READY .. E_LEAVE)
local E_ROOM_READY_FIELDS = set("t", "env")
function Messages.eRoomReady(env) return { t = "E_ROOM_READY", env = env } end
function Messages.validERoomReady(msg)
  return type(msg) == "table" and msg.t == "E_ROOM_READY" and onlyKeys(msg, E_ROOM_READY_FIELDS)
    and Messages.validateEnv(msg.env)
end

local E_EXIT_VOTE_FIELDS = set("t", "env", "voteId", "op", "doorId")
function Messages.eExitVote(env, fields) return buildD137("E_EXIT_VOTE", env, fields, E_EXIT_VOTE_FIELDS) end
function Messages.validEExitVote(msg)
  return type(msg) == "table" and msg.t == "E_EXIT_VOTE" and onlyKeys(msg, E_EXIT_VOTE_FIELDS)
    and Messages.validateEnv(msg.env) and isId(msg.voteId)
    and Messages.D137_EXIT_OPS[msg.op] == true and optional(msg.doorId, isId)
end

local E_TALK_FIELDS = set("t", "env", "dlgId", "op", "choiceIdx")
function Messages.eTalk(env, fields) return buildD137("E_TALK", env, fields, E_TALK_FIELDS) end
function Messages.validETalk(msg)
  return type(msg) == "table" and msg.t == "E_TALK" and onlyKeys(msg, E_TALK_FIELDS)
    and Messages.validateEnv(msg.env) and isId(msg.dlgId)
    and Messages.D137_TALK_OPS[msg.op] == true
    and optional(msg.choiceIdx, function(v) return integer(v, 1, Messages.MAX_TALK_CHOICES) end)
end

local E_BOON_CHOOSE_FIELDS = set("t", "env", "opToken", "choiceIdx", "reroll")
function Messages.eBoonChoose(env, fields) return buildD137("E_BOON_CHOOSE", env, fields, E_BOON_CHOOSE_FIELDS) end
function Messages.validEBoonChoose(msg)
  return type(msg) == "table" and msg.t == "E_BOON_CHOOSE" and onlyKeys(msg, E_BOON_CHOOSE_FIELDS)
    and Messages.validateEnv(msg.env) and isId(msg.opToken)
    and integer(msg.choiceIdx, 1, VIEW_LIMITS.opts) and optional(msg.reroll, isBoolean)
end

local E_SPELL_CHOOSE_FIELDS = set("t", "env", "opToken", "spellIdx")
function Messages.eSpellChoose(env, fields) return buildD137("E_SPELL_CHOOSE", env, fields, E_SPELL_CHOOSE_FIELDS) end
function Messages.validESpellChoose(msg)
  return type(msg) == "table" and msg.t == "E_SPELL_CHOOSE" and onlyKeys(msg, E_SPELL_CHOOSE_FIELDS)
    and Messages.validateEnv(msg.env) and isId(msg.opToken) and integer(msg.spellIdx, 1, 16)
end

local E_TALENT_INVEST_FIELDS = set("t", "env", "opToken", "col", "row", "payGold")
function Messages.eTalentInvest(env, fields) return buildD137("E_TALENT_INVEST", env, fields, E_TALENT_INVEST_FIELDS) end
function Messages.validETalentInvest(msg)
  return type(msg) == "table" and msg.t == "E_TALENT_INVEST" and onlyKeys(msg, E_TALENT_INVEST_FIELDS)
    and Messages.validateEnv(msg.env) and isId(msg.opToken)
    and integer(msg.col, 1, 32) and integer(msg.row, 1, 32) and optional(msg.payGold, isBoolean)
end

local E_SHOP_OP_FIELDS = set("t", "env", "opToken", "shopKind", "slotIdx", "op")
function Messages.eShopOp(env, fields) return buildD137("E_SHOP_OP", env, fields, E_SHOP_OP_FIELDS) end
function Messages.validEShopOp(msg)
  return type(msg) == "table" and msg.t == "E_SHOP_OP" and onlyKeys(msg, E_SHOP_OP_FIELDS)
    and Messages.validateEnv(msg.env) and isId(msg.opToken)
    and Messages.SHOP_KINDS[msg.shopKind] == true
    and integer(msg.slotIdx, 1, 64) and Messages.SHOP_OPS[msg.op] == true
end

local E_CUTSCENE_FIELDS = set("t", "env", "cutId", "op")
function Messages.eCutscene(env, fields) return buildD137("E_CUTSCENE", env, fields, E_CUTSCENE_FIELDS) end
function Messages.validECutscene(msg)
  return type(msg) == "table" and msg.t == "E_CUTSCENE" and onlyKeys(msg, E_CUTSCENE_FIELDS)
    and Messages.validateEnv(msg.env) and isId(msg.cutId) and Messages.CUTSCENE_OPS[msg.op] == true
end

local E_RUN_CLEAR_CLOSE_FIELDS = set("t", "env", "clearId")
function Messages.eRunClearClose(env, fields) return buildD137("E_RUN_CLEAR_CLOSE", env, fields, E_RUN_CLEAR_CLOSE_FIELDS) end
function Messages.validERunClearClose(msg)
  return type(msg) == "table" and msg.t == "E_RUN_CLEAR_CLOSE" and onlyKeys(msg, E_RUN_CLEAR_CLOSE_FIELDS)
    and Messages.validateEnv(msg.env) and isId(msg.clearId)
end

local E_HUB_BUY_FIELDS = set("t", "env", "buyId", "op", "itemName")
function Messages.eHubBuy(env, fields) return buildD137("E_HUB_BUY", env, fields, E_HUB_BUY_FIELDS) end
function Messages.validEHubBuy(msg)
  return type(msg) == "table" and msg.t == "E_HUB_BUY" and onlyKeys(msg, E_HUB_BUY_FIELDS)
    and Messages.validateEnv(msg.env) and isId(msg.buyId)
    and Messages.D137_HUB_BUY_OPS[msg.op] == true and Messages.validResourceName(msg.itemName)
end

local E_HUB_GIFT_FIELDS = set("t", "env", "opToken", "npcId", "resourceName", "amount")
function Messages.eHubGift(env, fields) return buildD137("E_HUB_GIFT", env, fields, E_HUB_GIFT_FIELDS) end
function Messages.validEHubGift(msg)
  return type(msg) == "table" and msg.t == "E_HUB_GIFT" and onlyKeys(msg, E_HUB_GIFT_FIELDS)
    and Messages.validateEnv(msg.env) and isId(msg.opToken)
    and Messages.validResourceName(msg.npcId) and Messages.validResourceName(msg.resourceName)
    and integer(msg.amount, 1, 999)
end

local E_HUB_DEPART_FIELDS = set("t", "env", "kind", "doorId")
function Messages.eHubDepart(env, fields) return buildD137("E_HUB_DEPART", env, fields, E_HUB_DEPART_FIELDS) end
function Messages.validEHubDepart(msg)
  return type(msg) == "table" and msg.t == "E_HUB_DEPART" and onlyKeys(msg, E_HUB_DEPART_FIELDS)
    and Messages.validateEnv(msg.env) and Messages.HUB_DEPART_KINDS[msg.kind] == true and isId(msg.doorId)
end

local E_LEAVE_FIELDS = set("t", "env", "reason")
function Messages.eLeave(env, fields) return buildD137("E_LEAVE", env, fields, E_LEAVE_FIELDS) end
function Messages.validELeave(msg)
  return type(msg) == "table" and msg.t == "E_LEAVE" and onlyKeys(msg, E_LEAVE_FIELDS)
    and Messages.validateEnv(msg.env) and Messages.validRawText(msg.reason)
end

-- Unified D137 constructor & validator registry
Messages.D137 = {
  E_POSE = Messages.ePose,
  E_ATK_CHARGE_START = Messages.eAtkChargeStart,
  E_ATK_CHARGE_STAGE = Messages.eAtkChargeStage,
  E_ATK_FIRE = Messages.eAtkFire,
  E_ATK_CHARGE_CANCEL = Messages.eAtkChargeCancel,
  E_ATK_RELEASE = Messages.eAtkRelease,
  E_ATK_EARLY_WINDOW = Messages.eAtkEarlyWindow,
  E_ATK_LOCOMOTION_END = Messages.eAtkLocomotionEnd,
  E_HOLD = Messages.eHold,
  E_AIM_TARGET = Messages.eAimTarget,
  E_HIT = Messages.eHit,
  E_HURT = Messages.eHurt,
  E_INTERACT = Messages.eInteract,
  E_INTERACT_RESULT = Messages.eInteractResult,
  E_HUB_CLAIM = Messages.eHubClaim,
  E_SEAT_UPLINK = Messages.eSeatUplink,
  E_HERO_FORCE = Messages.eHeroForce,
  E_ROOM_READY = Messages.eRoomReady,
  E_EXIT_VOTE = Messages.eExitVote,
  E_TALK = Messages.eTalk,
  E_BOON_CHOOSE = Messages.eBoonChoose,
  E_SPELL_CHOOSE = Messages.eSpellChoose,
  E_TALENT_INVEST = Messages.eTalentInvest,
  E_SHOP_OP = Messages.eShopOp,
  E_CUTSCENE = Messages.eCutscene,
  E_RUN_CLEAR_CLOSE = Messages.eRunClearClose,
  E_HUB_BUY = Messages.eHubBuy,
  E_HUB_GIFT = Messages.eHubGift,
  E_HUB_DEPART = Messages.eHubDepart,
  E_LEAVE = Messages.eLeave,
  room = Messages.room,
}

local D137_VALIDATORS = {
  E_POSE = Messages.validEPose,
  E_ATK_CHARGE_START = Messages.validEAtkChargeStart,
  E_ATK_CHARGE_STAGE = Messages.validEAtkChargeStage,
  E_ATK_FIRE = Messages.validEAtkFire,
  E_ATK_CHARGE_CANCEL = Messages.validEAtkChargeCancel,
  E_ATK_RELEASE = Messages.validEAtkRelease,
  E_ATK_EARLY_WINDOW = Messages.validEAtkEarlyWindow,
  E_ATK_LOCOMOTION_END = Messages.validEAtkLocomotionEnd,
  E_HOLD = Messages.validEHold,
  E_AIM_TARGET = Messages.validEAimTarget,
  E_HIT = Messages.validEHit,
  E_HURT = Messages.validEHurt,
  E_INTERACT = Messages.validEInteract,
  E_INTERACT_RESULT = Messages.validEInteractResult,
  E_HUB_CLAIM = Messages.validEHubClaim,
  E_SEAT_UPLINK = Messages.validESeatUplink,
  E_HERO_FORCE = Messages.validEHeroForce,
  E_ROOM_READY = Messages.validERoomReady,
  E_EXIT_VOTE = Messages.validEExitVote,
  E_TALK = Messages.validETalk,
  E_BOON_CHOOSE = Messages.validEBoonChoose,
  E_SPELL_CHOOSE = Messages.validESpellChoose,
  E_TALENT_INVEST = Messages.validETalentInvest,
  E_SHOP_OP = Messages.validEShopOp,
  E_CUTSCENE = Messages.validECutscene,
  E_RUN_CLEAR_CLOSE = Messages.validERunClearClose,
  E_HUB_BUY = Messages.validEHubBuy,
  E_HUB_GIFT = Messages.validEHubGift,
  E_HUB_DEPART = Messages.validEHubDepart,
  E_LEAVE = Messages.validELeave,
  room = Messages.validRoom,
}

function Messages.validateD137(msg)
  local fn = type(msg) == "table" and D137_VALIDATORS[msg.t]
  return fn ~= nil and fn(msg) == true
end

return Messages
