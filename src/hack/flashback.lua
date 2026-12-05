-- The remembrance (回忆房, M0 G12; D061-8, D047-3; docs/story.md §2). Part of
-- the Game class. Authority only.
--
-- Retail: ZagreusPastMeeting06 ends in ChronosSanctumExitPresentation
-- (PresentationBiomeI.lua:1577), which builds I_ChronosFlashback01 and loads
-- it; its entrance RoomEntranceIChronosFlashback runs SetupFlashback03
-- (FlashbackPresentation.lua:357), which dresses "the hero" as Chronos
-- (SetupFlashbackPlayerUnitChronos 720-743: the unit's model, graphics,
-- scale and the hero table's subtitle colour, offsets) and sets
-- SessionState.InFlashback. The player plays Chronos until young Melinoë's
-- dialogue (MelinoeHideAndSeek01) runs Flashback03MemoryPresentation ->
-- MelBackToBedroomPresentation (PresentationBiomeI.lua:1597), which ends the
-- flashback and dresses the hero back (1608-1623).
--
-- Several seats (D061-8): the seat that started it plays Chronos; every
-- other seat is hidden and frozen and watches the same scene; at the end
-- every seat is itself again.
--   actor      the seat whose task ran ChronosSanctumExitPresentation (the
--              dialogue's talker, D047-3: the initiator); none recorded (a
--              room entered by the CLI, the initiator gone): the
--              representative (D047-3: "无发起者时用首席", D049).
--   setup      retail SetupFlashback03 runs in the actor's context, so retail
--              dresses the actor's hero and unit, and its camera, speed and
--              input block are the actor's.
--   the others their units are hidden (retail SetAlpha 0) and their input
--              is held (Game:SeatInputBlock reason "flashback"); a use of
--              theirs is refused (Game:SeatUse): only Chronos acts.
--   end        retail MelBackToBedroomPresentation runs in the actor's
--              context (it dresses the actor back); when it returns the
--              others are shown again next to the actor (D047-3). A map
--              load ends it as well (the room is gone).
-- State, not presentation (D041/D078): snap2 room.fb = { by = actor seat,
-- form = "Chronos", ph = "on" | "back" } while it lasts; each window dresses
-- the actor's hero (its own local hero or the puppet) with retail's own
-- property list and hides the others (client/story_view.lua).
local Config = import("config.lua")
local MpApi = import("gameplay/mp_api.lua")
local SeatContext = import("hack/seat_context.lua")
local Session = import("protocol/session.lua")
local TeleportAction = import("hack/teleport_action.lua")
local Util = import("hack/game_util.lua")
local finite = Util.finite

local function resolveNavCfg(self, key)
  local cfgTable = (type(self) == "table" and type(self.config) == "table" and self.config)
    or (type(config) == "table" and config) or Config
  if type(Config) == "table" and type(Config.resolve) == "function" then
    return Config.resolve(cfgTable, key)
  end
  if type(cfgTable) == "table" and type(cfgTable[key]) == "number" then return cfgTable[key] end
  local spec = type(Config) == "table" and type(Config.SCHEMA) == "table" and Config.SCHEMA[key]
  return type(spec) == "table" and spec.default or nil
end

local Part = { methods = {} }
local Game = Part.methods

Part.ROOM = "I_ChronosFlashback01"
Part.FORM = "Chronos"

local function mapLoad()
  local state = rom.game.SessionState
  return type(state) == "table" and state.MapLoads or nil
end

local function authority(self) return self.session and Session.isAuthority(self.session) end

local function seatsOf(self)
  local out = {}
  for s in pairs(self.session and self.session.slots or {}) do out[#out + 1] = s end
  table.sort(out)
  return out
end

local function setAlpha(g, unit, fraction)
  if type(unit) == "table" and unit.ObjectId and type(g.SetAlpha) == "function" then
    pcall(g.SetAlpha, { Id = unit.ObjectId, Fraction = fraction, Duration = 0 })
    return true
  end
  return false
end

-- The flashback state (nil when none).
function Game:Flashback()
  local fb = self.flashback
  if fb and fb.load ~= mapLoad() then
    self:FlashbackEnd("map")
    return nil
  end
  return fb
end

-- ChronosSanctumExitPresentation: the seat whose task builds the room is the
-- initiator of the flashback it enters.
function Game:FlashbackInitiator(nextFn, ...)
  local g = rom.game
  local seat = self:SeatOfHero(SeatContext.taskHero(g))
  self.flashbackInitiator = seat and { seat = seat, load = mapLoad() } or nil
  return nextFn(...)
end

-- The actor: the recorded initiator if its hero is here, else the representative.
function Game:FlashbackActor()
  local init = self.flashbackInitiator
  local online = {}
  for _, s in ipairs(self:OnlineSeats()) do online[s] = true end
  if init and online[init.seat] and type(self:SeatHero(init.seat)) == "table" then return init.seat, "initiator" end
  return self:RepresentativeSeat(), "representative"
end

-- SetupFlashback03 (the room's entrance): the actor's context, the others hidden.
function Game:FlashbackSetup(nextFn, source, args, ...)
  local g = rom.game
  if not authority(self) then return nextFn(source, args, ...) end
  local actor, why = self:FlashbackActor()
  if not actor or type(self:SeatHero(actor)) ~= "table" then return nextFn(source, args, ...) end
  local fb = { by = actor, why = why, form = Part.FORM, ph = "on", load = mapLoad(), hidden = {}, started = (self.flashbackCount or 0) + 1 }
  self.flashbackCount = fb.started
  self.flashback = fb
  self.flashbackInitiator = nil
  for _, s in ipairs(seatsOf(self)) do
    if s ~= actor and setAlpha(g, self:SeatHero(s), 0) then fb.hidden[#fb.hidden + 1] = s end
  end
  return self:InSeatContext(actor, nextFn, source, args, ...)
end

-- MelBackToBedroomPresentation: retail dresses the actor back (in its
-- context); when it returns the others come back beside the actor.
function Game:FlashbackBack(nextFn, ...)
  local fb = self:Flashback()
  if not fb or not authority(self) then return nextFn(...) end
  fb.ph = "back"
  local g = rom.game
  local results
  if SeatContext.taskHero(g) ~= self:SeatHero(fb.by) and type(self:SeatHero(fb.by)) == "table" then
    results = table.pack(self:InSeatContext(fb.by, nextFn, ...))
  else
    results = table.pack(nextFn(...))
  end
  if self.flashback == fb then self:FlashbackEnd("back") end
  return table.unpack(results, 1, results.n)
end

-- The end: every hidden seat shown again beside the actor (when the room is
-- still there), the state cleared. why: back | map | off.
function Game:FlashbackEnd(why)
  local fb = self.flashback
  if not fb then return end
  self.flashback = nil
  local g = rom.game
  local shown = {}
  if why ~= "map" then
    local actorHero = self:SeatHero(fb.by)
    local shownHeroes = {}
    for _, s in ipairs(fb.hidden) do
      local hero = self:SeatHero(s)
      if setAlpha(g, hero, 1) then
        shown[#shown + 1] = s
        if type(hero) == "table" and hero.ObjectId then
          shownHeroes[#shownHeroes + 1] = { seat = s, hero = hero }
        end
      end
    end
    if #shownHeroes > 0 and type(actorHero) == "table" and actorHero.ObjectId and type(g.Teleport) == "function" then
      -- D123: scatter returning watchers onto the connected walkable domain
      -- around the actor via SeatNavScatter (replacing hardcoded BESIDE table).
      local ax, ay = self:location(actorHero.ObjectId)
      local hiddenActors = {}
      for idx, item in ipairs(shownHeroes) do
        local hx, hy = self:location(item.hero.ObjectId)
        hiddenActors[idx] = {
          id = item.hero.ObjectId,
          seat = item.seat,
          unitId = item.hero.ObjectId,
          x = finite(hx) and hx or nil,
          y = finite(hy) and hy or nil,
          fixed = false,
        }
      end
      local solved = MpApi.authorityCall(self, "scatter", "solve", actorHero.ObjectId, hiddenActors, {
        fixedPoints = { { id = actorHero.ObjectId, x = finite(ax) and ax or 0, y = finite(ay) and ay or 0 } },
        minSep = resolveNavCfg(self, "seatNavFormationMinSepPx"),
      })
      for idx, item in ipairs(shownHeroes) do
        local pt = solved and solved[idx]
        if not (pt and pt.blocked) then
          local ox = (pt and finite(pt.dx)) and math.floor(pt.dx + 0.5) or 0
          local oy = (pt and finite(pt.dy)) and math.floor(pt.dy + 0.5) or 0
          -- D100/D125: returning flashback watchers appear via full three-stage
          -- TeleportAction (disappear VFX + SFX -> Teleport -> appear VFX).
          TeleportAction.run(g, item.hero.ObjectId, {
            DestinationId = actorHero.ObjectId,
            OffsetX = ox,
            OffsetY = oy,
          })
        end
      end
    end
  end
  self.flashbackLast = { by = fb.by, why = fb.why, ended = why, hidden = fb.hidden, shown = shown, n = fb.started }
end

-- Game:SeatInputBlock: every seat but the actor holds still.
function Game:FlashbackHolds(seat)
  local fb = self:Flashback()
  return fb ~= nil and seat ~= fb.by
end

-- Game:SeatUse: only the actor acts during the flashback.
function Game:FlashbackUseRefusal(seat)
  local fb = self:Flashback()
  if fb and seat ~= fb.by then return ("flashback: seat %d plays %s, seat %d watches"):format(fb.by, fb.form, seat) end
end

-- snap2 room.fb.
function Game:FlashbackView()
  local fb = self:Flashback()
  if not fb then return nil end
  return { by = fb.by, form = fb.form, ph = fb.ph }
end

function Game:FlashbackHooks()
  return {
    { "ChronosSanctumExitPresentation", function(nextFn, ...) return self:FlashbackInitiator(nextFn, ...) end },
    { "SetupFlashback03", function(nextFn, ...) return self:FlashbackSetup(nextFn, ...) end },
    { "MelBackToBedroomPresentation", function(nextFn, ...) return self:FlashbackBack(nextFn, ...) end },
  }
end

-- Readback: the state, each seat's hero (the retail hero-table fields
-- SetupFlashbackPlayerUnitChronos writes, the alpha this part set, the
-- input block), the last flashback.
function Game:FlashbackLines()
  local g = rom.game
  local fb = self:Flashback()
  local lines = {}
  local init = self.flashbackInitiator
  lines[1] = fb and ("flashback state=%s by=%d why=%s form=%s hidden=%s inFlashback=%s initiator=%s"):format(fb.ph, fb.by, fb.why,
    fb.form, #fb.hidden > 0 and table.concat(fb.hidden, ",") or "-",
    tostring(type(g.SessionState) == "table" and g.SessionState.InFlashback == true), init and tostring(init.seat) or "-")
    or ("flashback state=none inFlashback=%s initiator=%s"):format(tostring(type(g.SessionState) == "table" and g.SessionState.InFlashback == true),
      init and tostring(init.seat) or "-")
  local chronos = type(g.Color) == "table" and g.Color.ChronosVoice or nil
  for _, s in ipairs(seatsOf(self)) do
    local hero = self:SeatHero(s)
    if type(hero) == "table" then
      local block = type(self.SeatInputBlock) == "function" and self:SeatInputBlock(s)
      local reasons = {}
      for name in pairs(block and block.reasons or {}) do reasons[#reasons + 1] = name end
      table.sort(reasons)
      local role = fb and (s == fb.by and "actor" or "hidden") or "self"
      local x, y = self:location(hero.ObjectId)
      lines[#lines + 1] = ("flashbackSeat seat=%d role=%s id=%s chronosLook=%s animOffsetZ=%s scale=%s blk=%s x=%s y=%s"):format(s, role,
        tostring(hero.ObjectId), tostring(chronos ~= nil and hero.SubtitleColor == chronos), tostring(hero.AnimOffsetZ),
        tostring(self.worldView and self.worldView.looks and self.worldView.looks[hero.ObjectId] and self.worldView.looks[hero.ObjectId].sc or "-"),
        #reasons > 0 and table.concat(reasons, ",") or "-", x and math.floor(x) or "-", y and math.floor(y) or "-")
    end
  end
  local last = self.flashbackLast
  lines[#lines + 1] = last and ("flashbackLast n=%d by=%d why=%s ended=%s hidden=%s shown=%s"):format(last.n, last.by, last.why,
    last.ended, #last.hidden > 0 and table.concat(last.hidden, ",") or "-", #last.shown > 0 and table.concat(last.shown, ",") or "-")
    or "flashbackLast none"
  return lines
end

-- Test package pre-state (docs/story.md §2.3): the initiator a flashback room
-- entered by the CLI uses, as if that seat's dialogue had built the room.
function Game:FlashbackSetInitiator(seat)
  if not authority(self) then return nil, "requires the authority" end
  if seat == nil then self.flashbackInitiator = nil; return true end
  if not (self.session.slots or {})[seat] then return nil, "seat " .. tostring(seat) .. " is not in the roster" end
  self.flashbackInitiator = { seat = seat, load = mapLoad(), cli = true }
  return true
end

return Part
