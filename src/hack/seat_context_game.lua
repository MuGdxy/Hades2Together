-- Seat context (D047, hack/seat_context.lua) on the Game: the retail wrapper
-- registry (hack/hooks.lua) every authority hook goes through, the seat hero
-- accessors (no host seat, D048/D049), the save guard (D060-3), and the
-- older per-symptom seat damage patches the context yields to
-- (hack/seat_scope.lua, hack/guest_splash.lua). Part of the Game class
-- (hack/game.lua).

local GuestInput = import("hack/guest_input.lua")
local GuestSplash = import("hack/guest_splash.lua")
local Hooks = import("hack/hooks.lua")
local SeatScope = import("hack/seat_scope.lua")
local SeatContext = import("hack/seat_context.lua")
local Session = import("protocol/session.lua")
local Personal = import("hack/seat_personal.lua")
local SeatState = import("gameplay/seat_state.lua")
local SeatWallet = import("gameplay/seat_wallet.lua")
local HubRoom = import("hack/hub_room.lua")

local Part = { methods = {} }
local Game = Part.methods

-- Owners that sync their own hooks (installed on demand): the seat context
-- once it is first on, the snapshot recorders at the first snapshot, and the
-- test package's probes (owners "test.<name>", e.g. test.reset in
-- tools/dual/reset.lua): a hot reload of src must not unhook them.
local HOOKED_ELSEWHERE = setmetatable({ seatContext = true, worldView = true }, { __index = function(_, owner)
  return type(owner) == "string" and owner:match("^test%.") ~= nil or nil
end })

-- The registry of every retail global this authority hooks. It lives on the
-- instance, so a hot reload rebuilds the same chains (Game:InstallHooks).
function Game:Hooks()
  self.hooks = self.hooks or Hooks.new()
  return self.hooks
end

-- Every owner's hooks, synced into the registry: at Install and once after
-- each hot reload (Game:Step notices the new class). Each hook calls a Game
-- method (looked up on every call), so it runs the newest code.
function Game:InstallHooks()
  if not self.session or not Session.isAuthority(self.session) then return end
  local g, reg = rom.game, self:Hooks()
  Hooks.syncAll(reg, g, {
    -- The save write itself (retail RequestSave calls only SaveCheckpoint,
    -- RunLogic.lua:2717-2723): every save path ends here, and observers of
    -- RequestSave (the test checkpoint capture) still see the request.
    saveGuard = {
      { "SaveCheckpoint", function(nextFn, ...) return self:GuardSave("SaveCheckpoint", nextFn, ...) end },
    },
    seatScope = {
      { "CalculateDamageMultipliers", function(nextFn, ...) return self:SeatDamageMultipliers(nextFn, ...) end },
    },
    guestSplash = {
      { "CheckOnDamagedPowers", function(nextFn, ...) return self:ObserveDamagedPowers(nextFn, ...) end },
    },
    seatDown = self:SeatDownHooks(),
    roomSync = self:RoomSyncHooks(),
    exitVote = {
      { "AttemptUseDoor", function(nextFn, ...) return self:InterceptDoorUse(nextFn, ...) end },
    },
    reward = self:RewardHooks(),
    -- Reward kinds decided per seat (lead 1B, hack/reward_kinds.lua).
    rewardKind = self:RewardKindHooks(),
    aggro = self:AggroHooks(),
    hubRoom = {
      { "SetupHeroObject", function(nextFn, ...) return self:ObserveHeroSetup(nextFn, ...) end },
    },
    hubLocal = self:HubLocalHooks(),
    -- Dialogue as state, initiator advance, choice vote (D056/D057, hack/dialogue.lua).
    talk = self:TalkHooks(),
    -- Retail input blocks per seat, class C all-seats entries (combat-risk M1, hack/seat_block.lua).
    seatBlock = self:SeatBlockHooks(),
    -- World events on every seat: hero primitives in all-seats entries, world distance notifications (D081, hack/seat_world.lua).
    seatWorld = self:SeatWorldHooks(),
    -- Team views and the world purchase route (perseat, hack/world_purchase.lua).
    perseat = self:PerseatHooks(),
    -- Enemy health/damage by the online count (D058-7, hack/enemy_scale.lua).
    scale = self:EnemyScaleHooks(),
    -- The story scenes (M0 G11-G13): the Fated List's buttons, the remembrance, the end credits.
    questLog = self:QuestLogHooks(),
    flashback = self:FlashbackHooks(),
    credits = self:CreditsHooks(),
    -- Authority presentation slimming (D078/D079, hack/authlean.lua).
    authlean = self:AuthleanHooks(),
  }, HOOKED_ELSEWHERE)
  local s = self:SeatContext()
  if s.installed then SeatContext.install(s, g, reg) end
  self.hooksClass = getmetatable(self) and getmetatable(self).__index
  self.hooksAuthPresentation = config ~= nil and config.authorityPresentation == true
end

-- A hot reload gives this instance a new class: sync the hooks once more
-- (same registry, same layers, the new code's set of hooks).
function Game:RefreshHooks()
  if not self.session or not Session.isAuthority(self.session) then return end
  local class = getmetatable(self) and getmetatable(self).__index
  local authPres = config ~= nil and config.authorityPresentation == true
  if class ~= self.hooksClass or authPres ~= self.hooksAuthPresentation then self:InstallHooks() end
  Hooks.ensure(self:Hooks(), rom.game)
end

function Game:HookLines()
  return Hooks.lines(self:Hooks(), rom.game)
end

-- Save guard (D060-3, audit A X3). Until every seat's run state has its own
-- save place (perseat), a save made while any seat is online would write the
-- seats' shared run (other seats' grants in GameState.TraitsTaken, their
-- hero tables reachable from CurrentRun) into the save of the world: refused
-- and read back. With nobody online the retail save runs as is.
function Game:GuardSave(name, nextFn, ...)
  local guard = self.saveGuard or { refused = 0, allowed = 0 }
  self.saveGuard = guard
  local online = self:OnlineSeats()
  -- perseat phase 2 item 6: with every player's personal state exported by
  -- identity (GameState.H2TPersonal) and the save's own personal values in
  -- the retail fields, written in the retail player unit's context (its
  -- hero in CurrentRun.Hero, its P4 fields), the save no longer carries the
  -- seats' state in retail fields. config.saveWithSeats turns it on.
  local s = self:SeatContext()
  if #online > 0 and config and config.saveWithSeats == true and SeatContext.active(s) and s.personal and s.stock then
    local g = rom.game
    guard.allowed = guard.allowed + 1
    guard.withSeats = (guard.withSeats or 0) + 1
    guard.last = ("allowed entry=%s reason=perseat seats=%s"):format(name, table.concat(online, ","))
    return SeatContext.scoped(s, g.CurrentRun, s.stock, Personal.saveWith, s.personal, g, nextFn, ...)
  end
  if #online > 0 then
    guard.refused = guard.refused + 1
    guard.last = ("refused entry=%s reason=seats-online seats=%s"):format(name, table.concat(online, ","))
    return nil
  end
  guard.allowed = guard.allowed + 1
  guard.last = "allowed entry=" .. name
  return nextFn(...)
end

function Game:SaveGuardLine()
  local guard = self.saveGuard or { refused = 0, allowed = 0 }
  return ("saveGuard refused=%d allowed=%d last=%s withSeats=%d"):format(guard.refused, guard.allowed,
    guard.last and guard.last:gsub("%s", "_") or "none", guard.withSeats or 0)
end

-- Seat damage patch of the time before the seat context (hack/seat_scope.lua).
function Game:SeatDamageMultipliers(nextFn, attacker, victim, ...)
  local g = rom.game
  local run = SeatContext.heroRun(g)
  if not run then return nextFn(attacker, victim, ...) end
  self.seatScope = self.seatScope or SeatScope.new()
  local hero = SeatScope.pick(attacker, victim, function(unit) return self:SeatOfHero(unit) end)
  if not hero then return nextFn(attacker, victim, ...) end
  -- The seat context (hack/seat_context.lua) owns this seat while it is on.
  if self:SeatContextYield("SeatScope", hero) or hero == SeatContext.taskHero(g) then
    return nextFn(attacker, victim, ...)
  end
  return SeatScope.call(self.seatScope, self:SeatContext(), run, hero, nextFn, attacker, victim, ...)
end

function Game:SeatScopeLine()
  return SeatScope.line(self.seatScope or SeatScope.new())
end

Game.ApplyGuestSplash = GuestSplash.apply

-- Poseidon splash patch of the time before the seat context (hack/guest_splash.lua).
function Game:ObserveDamagedPowers(nextFn, victim, attacker, args, ...)
  local g = rom.game
  if not attacker or not attacker.TraitDictionary or self:SeatContextYield("GuestSplash", attacker)
    or attacker == SeatContext.taskHero(g) then
    return nextFn(victim, attacker, args, ...)
  end
  local results = table.pack(nextFn(victim, attacker, args, ...))
  local ok, err = pcall(self.ApplyGuestSplash, self, g, victim, attacker, args)
  if not ok and self.guestSplashError ~= err then
    self.guestSplashError = err
    rom.log.warning("[Hades2Together] guest Poseidon splash: " .. tostring(err))
  end
  return table.unpack(results, 1, results.n)
end

-- Seat context (D047 P1, hack/seat_context.lua). Authority only; the state
-- lives on this instance and survives a reload (the hooks call the newest
-- module). config.seatContext = "off" | "on" is the start mode; the control
-- queue switches it (seatctx on|off|status).
function Game:SeatContext()
  if not self.seatContext then
    self.seatContext = SeatContext.new(config and config.seatContext or "off",
      config and config.seatContextRepresentative or "lowest-live")
  end
  SeatContext.adopt(self.seatContext)
  -- perseat: the dialog task's test marks count as main story lines for the
  -- partition too (a marked line's record is world, D066/D068-1). Registered for
  -- each imported gameplay/seat_state.lua: a hot reload imports a fresh one (no
  -- source) while this seat context lives on (dialog live run 27: a marked
  -- choice's record went into the talker's partition).
  if SeatState.h2tMainlineGame ~= self then
    local game = self
    SeatState.h2tMainlineGame = self
    SeatState.setMainlineMarks(function() return game.talkMainlineTest end)
  end
  self.seatContext.module = SeatContext
  return self.seatContext
end

-- True when the seat context is on and switches for `unit` (the seat hero the
-- patch would serve): the per-symptom patch named `which` (SeatScope,
-- GuestSplash) passes straight through and is counted. A seat the context
-- does not handle (its hero is not retail-ready) keeps the old patch.
function Game:SeatContextYield(which, unit)
  local s = self.seatContext
  if not SeatContext.handles(s, unit) then return false end
  s.n["yield" .. which] = (s.n["yield" .. which] or 0) + 1
  return true
end

-- Once per step, outside every task: the seat heroes of this room, which
-- seats are online, and the representative (whatever the mode: the accessors
-- below answer from it).
function Game:RefreshSeatContext()
  if not self.session or not Session.isAuthority(self.session) then return end
  -- D083: once per authority process, the world and the players from H2T's own save.
  if type(self.H2TSaveRestoreOnce) == "function" then
    local ok, err = pcall(self.H2TSaveRestoreOnce, self)
    if not ok then self.h2tRestore = { result = "error", reason = tostring(err):gsub("%s+", " "):sub(1, 160) } end
  end
  local s = self:SeatContext()
  local bound, online = {}, {}
  for seat in pairs(GuestInput.states(self)) do
    local unit = self:BoundGuestUnit(seat)
    if type(unit) == "table" then bound[seat] = unit end
  end
  for _, seat in ipairs(self:OnlineSeats()) do online[seat] = true end
  -- Player identity of each seat (D058-4, D060-4: the display name until net gives a Steam id).
  local identities = {}
  for seat, slot in pairs(self.session.slots) do
    if type(slot.name) == "string" then identities[seat] = slot.name end
  end
  SeatContext.refresh(s, rom.game, self:StockSeat(), bound, online, identities)
end

-- D087: the facts Session.admit decides a hello by. known: the host world
-- has the identity on record (a player of the D083 restore or of the save,
-- not a placeholder seat); hub: the authority is at the crossroads; fresh: a
-- brand-new world (no H2T restore, no identity imported from the save, no H2T
-- save written by this authority yet: the first arrivals form the team);
-- loading: no world yet.
function Game:JoinFacts(name)
  local g = rom.game
  if type(g.GameState) ~= "table" then return { loading = true } end
  -- The restore is decided once, before anyone is admitted on a world it would replace.
  if type(self.H2TSaveRestoreOnce) == "function" then pcall(self.H2TSaveRestoreOnce, self) end
  local s = self:SeatContext()
  local P = s and s.personal
  local known = P and P.players and P.players[name] ~= nil and not Personal.isPlaceholder(P, name) or false
  local restored = self.h2tRestore and self.h2tRestore.result == "restored"
  local imported = P and P.n and (P.n.imported or 0) > 0
  return { known = known, hub = HubRoom.isMap(g, self.map),
    fresh = not restored and not imported and (self.h2tSaveCount or 0) == 0 }
end

-- Each seated slot's wallet (perseat, hack/seat_personal.lua): its own
-- entries plus the world inventory; { [seat] = { name = amount } }. Empty
-- while the seat context is off (no per-seat wallets then).
function Game:SeatWallets(capacity)
  local s = self:SeatContext()
  local P = s and s.personal
  if not (P and P.attached and SeatContext.active(s)) then return {} end
  local out = {}
  for seat in pairs(self.session and self.session.slots or {}) do
    if not capacity or seat <= capacity then out[seat] = Personal.walletView(P, rom.game, seat) end
  end
  return out
end

-- The one write entry into a seat's personal partition (perseat; dialog's
-- local private talk results, hub's personal deltas): SeatState.diff ops,
-- world paths refused and counted (hack/seat_personal.lua Personal.applyOps).
-- Returns { applied, refused, version, digest }, or nil and why.
function Game:SeatPersonalApply(seat, ops)
  if not self.session or not Session.isAuthority(self.session) then return nil, "requires the authority" end
  if not (self.session.slots and self.session.slots[seat]) then return nil, "seat " .. tostring(seat) .. " is not in the roster" end
  local s = self:SeatContext()
  if not (s and s.personal and SeatContext.active(s)) then return nil, "seat context is off (no per-seat partitions)" end
  return Personal.applyOps(s.personal, rom.game, seat, ops)
end

-- wallet [seat] [resource ...]: each seat's wallet (its own entries and the
-- world inventory), the world inventory row and the seatPersonal line.
function Game:WalletCommand(words)
  local req = words[#words] and words[#words]:match("^req=([%w_%-]+)$")
  local n = req and #words - 1 or #words
  local tail = req and (" req=" .. req) or ""
  if not self.session or not Session.isAuthority(self.session) then return "ERR wallet requires the authority" .. tail end
  local s = self:SeatContext()
  local P = s.personal
  local g = rom.game
  local onlySeat = tonumber(words[2] or "")
  local names
  for i = onlySeat and 3 or 2, n do names = names or {}; names[#names + 1] = words[i] end
  local out = { "OK wallet" .. tail }
  local seats = {}
  for seat in pairs(self.session.slots) do seats[#seats + 1] = seat end
  table.sort(seats)
  local function row(t)
    if names then
      local parts = {}
      for _, name in ipairs(names) do parts[#parts + 1] = name .. "=" .. tostring(t[name] or 0) end
      return table.concat(parts, " ")
    end
    return SeatWallet.text(t)
  end
  for _, seat in ipairs(seats) do
    if not onlySeat or onlySeat == seat then
      if P and P.attached then
        local view = Personal.walletView(P, g, seat)
        -- digest: the seat's whole personal partition; walletDigest: what its window's HUD reports.
        out[#out + 1] = ("  seat%d id=%s owner=%s digest=%s walletDigest=%s %s"):format(seat, Personal.identity(P, seat),
          tostring(P.owner == seat), Personal.digest(P, g, seat), SeatState.digest(SeatWallet.clean(view)), row(view))
      else
        out[#out + 1] = ("  seat%d detached"):format(seat)
      end
    end
  end
  out[#out + 1] = "  inventory " .. SeatWallet.text(P and Personal.inventory(P, g) or {})
  out[#out + 1] = "  " .. Personal.line(P or Personal.new(), g)
  return table.concat(out, "\n")
end

-- The retail player unit's hero table, whatever the running task's seat
-- (the binding layer: input, guest spawn anchor, room tracking).
function Game:StockHero()
  return SeatContext.stockHero(self.seatContext, rom.game)
end

-- The representative seat's hero and seat (D049: the lowest online, live
-- seat), whatever the running task's seat. Class C "the hero".
function Game:Representative()
  return SeatContext.representative(self.seatContext, rom.game)
end

function Game:RepresentativeSeat()
  local s = self.seatContext
  return s and s.repSeat or nil
end

-- The seat whose hero `unit` is in this room, or nil.
function Game:SeatOfHero(unit)
  if type(unit) ~= "table" then return nil end
  local stockSeat = self:StockSeat()
  if stockSeat and unit == self:StockHero() then return stockSeat end
  for seat in pairs(GuestInput.states(self)) do
    if self:BoundGuestUnit(seat) == unit then return seat end
  end
end

function Game:SeatContextLines()
  return SeatContext.lines(self:SeatContext())
end

-- Console: seatctx on|off|status | seatctx representative lowest-live|<seat>
-- | seatctx clear | seatctx integrity [seat] | seatctx fields [seat] [key ...] [req=<token>].
function Game:SeatContextCommand(words)
  local req = words[#words] and words[#words]:match("^req=([%w_%-]+)$")
  local n = req and #words - 1 or #words
  local tail = req and (" req=" .. req) or ""
  local s = self:SeatContext()
  local function reply(head)
    local out = { head .. tail }
    for _, line in ipairs(SeatContext.lines(s)) do out[#out + 1] = "  " .. line end
    return table.concat(out, "\n")
  end
  local verb = words[2]
  if not self.session or not Session.isAuthority(self.session) then return "ERR seatctx requires the authority" .. tail end
  if (verb == "on" or verb == "off") and n == 2 then
    local ok, why = SeatContext.setMode(s, rom.game, verb, self:Hooks())
    if not ok then return reply("ERR seatctx " .. verb .. " " .. tostring(why)) end
    -- the perseat hooks exist only while the context is on (hack/world_purchase.lua PerseatHooks)
    self:InstallHooks()
    self:RefreshSeatContext()
    return reply("OK seatctx " .. verb)
  elseif verb == "status" and n == 2 then
    return reply("OK seatctx status")
  elseif verb == "clear" and n == 2 then
    SeatContext.clear(s)
    return reply("OK seatctx clear")
  elseif verb == "integrity" and (n == 2 or n == 3) then
    -- Key sets of the stock hero table (retail-built) and each other seat hero (P2).
    local g = rom.game
    local run, map = g.CurrentRun, g.SessionMapState
    local stock = self:StockHero()
    local out = { "OK seatctx integrity" .. tail,
      ("  run room=%s handlingDeath=%s hub=%s down=%s representative=%s"):format(
        tostring(type(run) == "table" and run.CurrentRoom and run.CurrentRoom.Name or "none"),
        tostring(type(map) == "table" and map.HandlingDeath == true), tostring(g.CurrentHubRoom and g.CurrentHubRoom.Name or "none"),
        #self:DownSeats() > 0 and table.concat(self:DownSeats(), ",") or "none", tostring(self:RepresentativeSeat() or "-")),
      "  " .. self:DownLine(),
      "  stock seat" .. tostring(self:StockSeat() or "-") .. " " .. SeatContext.heroSummary(stock) }
    local seats = {}
    for seat in pairs(GuestInput.states(self)) do
      if n == 2 or tostring(seat) == words[3] then seats[#seats + 1] = seat end
    end
    table.sort(seats)
    for _, seat in ipairs(seats) do
      local unit = self:BoundGuestUnit(seat)
      out[#out + 1] = "  seat" .. seat .. " " .. (unit and SeatContext.heroSummary(unit) or "unbound")
      for _, row in ipairs(unit and SeatContext.integrityRows(stock, unit) or {}) do
        out[#out + 1] = "    " .. row
      end
    end
    return table.concat(out, "\n")
  elseif verb == "fields" and n >= 2 then
    -- Per-seat world fields (D047 P4): seatctx fields [seat] [key ...]. One row
    -- per seat: the named fields, or every field not at retail's start value.
    local g = rom.game
    local seats, keys = {}, nil
    local onlySeat = tonumber(words[3] or "")
    for i = onlySeat and 4 or 3, n do keys = keys or {}; keys[#keys + 1] = words[i] end
    local stockSeat = self:StockSeat()
    if stockSeat then seats[#seats + 1] = stockSeat end
    for seat in pairs(GuestInput.states(self)) do if seat ~= stockSeat then seats[#seats + 1] = seat end end
    table.sort(seats)
    local out = { "OK seatctx fields" .. tail }
    for _, seat in ipairs(seats) do
      if not onlySeat or onlySeat == seat then
        local hero = self:SeatHero(seat)
        out[#out + 1] = "  seat" .. seat .. " " .. (hero and SeatContext.fieldsOf(s, g, hero, keys) or "unbound")
      end
    end
    out[#out + 1] = "  " .. SeatContext.lines(s)[#SeatContext.lines(s)]
    return table.concat(out, "\n")
  elseif verb == "representative" and n == 3 then
    local ok, why = SeatContext.setRepresentative(s, words[3])
    if not ok then return reply("ERR seatctx representative " .. tostring(why)) end
    self:RefreshSeatContext()
    return reply("OK seatctx representative " .. words[3])
  end
  return "ERR usage: seatctx on | off | status | clear | integrity [seat] | fields [seat] [key ...] | representative lowest-live|<seat>" .. tail
end


return Part
