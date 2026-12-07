-- Per-seat run-clear screen (D061-2, D078) and authority guestUi readback.
-- Part of the Game class (hack/game.lua).
--
-- Retail OpenRunClearScreen (RunClearLogic.lua:1-239) records the run clear
-- (RecordRunCleared, victory message, familiar stop), opens ScreenData.RunClear
-- and blocks in HandleScreenInput until CloseRunClearScreen runs. On the
-- authority (D078), the data part runs once and room.clear enters snap2; each
-- guest presents and closes its own screen (D061-2, D039 countdown from first
-- close); the authority task resumes on H2TRunClearDone#<id> once every online
-- seat closed or the countdown expired.

local Messages = import("protocol/messages.lua")
local MpApi = import("multiplayer/mp_api.lua")
local RunClear = import("multiplayer/run_clear.lua")
local Session = import("protocol/session.lua")
local WorldView = import("hack/world_view.lua")
local Util = import("hack/game_util.lua")
local AuthSink = import("hack/auth_sink.lua")
local roomInstance = Util.roomInstance

local Part = { methods = {} }
local Game = Part.methods

function Game:RunClearState()
  self.runClear = self.runClear or RunClear.new()
  return self.runClear
end

local function clearClock(self)
  return self.roomSyncClock and self.roomSyncClock() or os.clock()
end

local function clearTick(self)
  return self.roomSync and self.roomSync.tick or 0
end

local function clearInst(self)
  local room = self:ActiveRoom(rom.game)
  local load = room and self:LoadedRoom(room)
  return load and roomInstance(self, load) or nil
end

local function clearDuration()
  local d = config and (config.runClearSeconds or config.exitVoteSeconds)
  if type(d) == "number" and d == d and d > 0 then return d end
  return RunClear.DURATION
end

local function notifyDone(g, id)
  if id and type(g.notifyExistingWaiters) == "function" then
    pcall(g.notifyExistingWaiters, "H2TRunClearDone#" .. tostring(id))
  end
end

-- B10: execute retail OpenRunClearScreen (RunClearLogic.lua:1-239) directly
-- inside AuthSink.runHeadless so RecordRunCleared, familiar AI stop, and
-- victory message selection (GetRandomEligiblePrioritizedItem + PlayedRunClearMessages)
-- run retail code while all screen UI, waits, and HandleScreenInput are sunk.
local function runClearInfo(self, g, retailFn, kindOverride)
  local run = type(g.CurrentRun) == "table" and g.CurrentRun or {}
  local capturedMsg
  local fn = retailFn or g.OpenRunClearScreen
  if kindOverride == nil and type(fn) == "function"
    and type(g.ScreenData) == "table" and type(g.ScreenData.RunClear) == "table" then
    local savedCfg = g.ConfigOptionCache
    local savedFrame = g.FrameState
    local savedHud = g.HUDScreen
    local savedScreens = g.ActiveScreens
    local savedW = g.ScreenWidth
    local savedOffY = g.ScreenCenterNativeOffsetY
    if savedCfg == nil then g.ConfigOptionCache = {} end
    if savedFrame == nil then g.FrameState = {} end
    if savedHud == nil then g.HUDScreen = { FadeOutDuration = 0, FadeInDuration = 0 } end
    if savedScreens == nil then g.ActiveScreens = {} end
    if savedW == nil then g.ScreenWidth = 1920 end
    if savedOffY == nil then g.ScreenCenterNativeOffsetY = 0 end
    if run.BiomesReached == nil then run.BiomesReached = {} end
    if run.DamageDealtByHeroRecord == nil then run.DamageDealtByHeroRecord = {} end
    if run.DamageDealtByCharmedEnemiesRecord == nil then run.DamageDealtByCharmedEnemiesRecord = {} end
    if run.DamageTakenFromRecord == nil then run.DamageTakenFromRecord = {} end
    if type(g.GameState) == "table" and g.GameState.PlayedRunClearMessages == nil then
      g.GameState.PlayedRunClearMessages = {}
    end
    self.runClearPass = true
    local ok, err = pcall(AuthSink.runHeadless, g, {
      hooks = type(self.Hooks) == "function" and self:Hooks() or nil,
      skipWaits = true,
      extraSinks = {
        AddInputBlock = true,
        RemoveInputBlock = true,
        SetConfigOption = true,
        LoadVoiceBanks = true,
        HideMoneyUI = true,
        HideRerollUI = true,
        HideResourceUIs = true,
        HideObjectivesUI = true,
        TraitTrayScreenClose = true,
        killTaggedThreads = true,
        HandleScreenInput = true,
        thread = true,
      },
      overrides = {
        CreateScreenFromData = function(_, screen)
          if type(screen) == "table" then
            screen.Components = setmetatable({}, {
              __index = function(t, k)
                local c = { Id = 0 }
                t[k] = c
                return c
              end,
            })
          end
        end,
        CreateScreenComponent = function() return { Id = 0 } end,
        OpenTraitTrayScreen = function()
          return { Components = { ScrollLeft = { Id = 0 }, ScrollRight = { Id = 0 } } }
        end,
        RunClearMessagePresentation = function(_, _, msg)
          capturedMsg = msg
        end,
      },
    }, fn)
    self.runClearPass = nil
    if savedCfg == nil then g.ConfigOptionCache = nil end
    if savedFrame == nil then g.FrameState = nil end
    if savedHud == nil then g.HUDScreen = nil end
    if savedScreens == nil then g.ActiveScreens = nil end
    if savedW == nil then g.ScreenWidth = nil end
    if savedOffY == nil then g.ScreenCenterNativeOffsetY = nil end
    if not ok then error(err, 0) end
  else
    -- Offline / minimal mock without ScreenData.RunClear (e.g. CLI pre-state override).
    if type(g.RecordRunCleared) == "function" then pcall(g.RecordRunCleared) end
  end

  local kind = kindOverride
  if kind ~= "underworld" and kind ~= "surface" and kind ~= "dream" then
    if run.IsDreamRun then kind = "dream"
    elseif type(run.BiomesReached) == "table" and run.BiomesReached.Q then kind = "surface"
    else kind = "underworld" end
  end
  local message = capturedMsg
    or (kind == "dream" and "ClearDreamRun")
    or (type(run.ActiveBounty) == "string" and run.ActiveBounty)
    or (type(run.VictoryMessage) == "string" and run.VictoryMessage)
    or nil
  if not Messages.validResourceName(message) then message = nil end
  local time = type(run.GameplayTime) == "number" and run.GameplayTime >= 0 and run.GameplayTime or 0
  local shrine = type(run.ShrinePointsCache) == "number" and run.ShrinePointsCache >= 0 and math.floor(run.ShrinePointsCache) or 0
  return { kind = kind, time = time, shrine = shrine, msg = message }
end

-- Hook of retail OpenRunClearScreen (registry owner "runClear").
function Game:RunClearOpen(nextFn, ...)
  if self.runClearPass then
    self.runClearPass = nil
    return nextFn(...)
  end
  local g = rom.game
  if not (self.session and Session.isAuthority(self.session) and self.roomSyncClock) then
    return nextFn(...)
  end
  local rc = self:RunClearState()
  local info = runClearInfo(self, g, nextFn)
  local inst = clearInst(self) or 0
  local cur, res = RunClear.open(rc, inst, info, self:OnlineSeats(), clearClock(self), clearTick(self))
  if res then return end
  -- D079: wait on the per-screen signal (not a fixed sleep) while inside a retail coroutine.
  if type(g.waitUntil) == "function" and coroutine.running() ~= nil then
    g.waitUntil("H2TRunClearDone#" .. tostring(cur.id))
  end
end

-- Opens the authority run-clear state directly (used by CLI pre-state / tests
-- without waiting inside a coroutine). Runs the same state machine as OpenRunClearScreen.
function Game:OpenRunClearState(kindOverride)
  local g = rom.game
  if not (self.session and Session.isAuthority(self.session)) then return nil, "requires local authority" end
  local inst = clearInst(self)
  if not inst then return nil, "no loaded room" end
  local rc = self:RunClearState()
  local info = runClearInfo(self, g, nil, kindOverride)
  local cur, res = RunClear.open(rc, inst, info, self:OnlineSeats(), clearClock(self), clearTick(self))
  return cur, res
end

-- The one authority entry for closing a seat's run-clear screen (D037: both
-- the guest's `runClear` message and the console `runclear close <seat>` call this).
function Game:RunClearClose(seat, source)
  local rc = self:RunClearState()
  local now, tick = clearClock(self), clearTick(self)
  local inst = clearInst(self)
  local openId = rc.current and rc.current.id or nil
  local status, why = RunClear.close(rc, seat, inst, self:OnlineSeats(), now, tick, clearDuration())
  rc.requests = rc.requests or {}
  rc.requests[seat] = { seat = seat, source = source or "cli", status = status, why = why, at = now, tick = tick,
    n = ((rc.requests[seat] and rc.requests[seat].n) or 0) + 1 }
  if openId and not rc.current then notifyDone(rom.game, openId) end
  return status, why
end

-- Once per update (Game:Step).
function Game:UpdateRunClear()
  local rc = self.runClear
  if not rc or not rc.current then return end
  local openId = rc.current.id
  local res = RunClear.update(rc, clearInst(self), self:OnlineSeats(), clearClock(self), clearTick(self))
  if res then notifyDone(rom.game, openId) end
end

-- snap2 room.clear (hack/world_view.lua).
function Game:RunClearView(inst, maxPlayers)
  local rc = self.runClear
  if not rc then return nil end
  return RunClear.view(rc, inst, clearClock(self), maxPlayers)
end

function Game:RunClearHooks()
  return {
    { "OpenRunClearScreen", function(nextFn, ...) return self:RunClearOpen(nextFn, ...) end },
  }
end

function Game:RunClearLines()
  local cap = self.session and Session.capacity(self.session) or 4
  local lines = RunClear.lines(self.runClear, clearClock(self), cap)
  local requests = self.runClear and self.runClear.requests or {}
  local seats = {}
  for seat in pairs(requests) do seats[#seats + 1] = seat end
  table.sort(seats)
  for _, seat in ipairs(seats) do
    local r = requests[seat]
    lines[#lines + 1] = ("runClearRequest seat=%d n=%d source=%s status=%s why=%s tick=%s at=%.3f"):format(
      seat, r.n, r.source, tostring(r.status or "rejected"),
      r.why and (tostring(r.why):gsub("%s", "_")) or "none", tostring(r.tick), r.at)
  end
  return lines
end

-- Console: runclear status | runclear close <seat> [req=<token>].
function Game:RunClearCommand(words)
  local req = words[#words] and words[#words]:match("^req=([%w_%-]+)$")
  local n = req and #words - 1 or #words
  local tail = req and (" req=" .. req) or ""
  local verb = words[2]
  local function reply(head)
    local out = { head .. tail }
    for _, line in ipairs(self:RunClearLines()) do out[#out + 1] = "  " .. line end
    return table.concat(out, "\n")
  end
  if verb == "status" and n == 2 then return reply("OK runclear status") end
  local seat = tonumber((words[3] or ""):match("^[1-9]%d*$") or "")
  if verb == "close" and n == 3 and seat then
    if not (self.session and self.session.slots[seat]) then
      return "ERR runclear close seat=" .. seat .. " is not in the roster" .. tail
    end
    local status, why = MpApi.authorityCall(self, "runClear", "close", seat, "cli")
    if not status then return reply("ERR runclear close seat=" .. seat .. " " .. tostring(why)) end
    return reply("OK runclear close seat=" .. seat .. " status=" .. status)
  end
  return "ERR usage: runclear status | runclear close <seat>" .. tail
end

-- Authority summary line for guestui live readback (matches guest `guestUi` line).
function Game:GuestUiLine()
  local g = rom.game
  local cap = self.session and Session.capacity(self.session) or 4
  local inst = clearInst(self)
  local exit = inst and type(self.ExitVoteView) == "function" and self:ExitVoteView(inst, cap) or nil
  local dlg = type(self.TalkView) == "function" and self:TalkView(cap) or nil
  local clear = inst and self:RunClearView(inst, cap) or nil
  local boss = WorldView.readBossBars(g)
  local boons = type(self.SeatBoons) == "function" and self:SeatBoons(cap) or {}
  local boonSeats = {}
  for s in pairs(boons) do boonSeats[#boonSeats + 1] = tostring(s) end
  table.sort(boonSeats)
  local downs = type(self.DownSeats) == "function" and self:DownSeats() or {}
  local downStr = {}
  for _, s in ipairs(downs) do downStr[#downStr + 1] = tostring(s) end
  local bossDesc = "none"
  if boss and #boss > 0 then
    local parts = {}
    for _, b in ipairs(boss) do parts[#parts + 1] = ("%s:%d/%d"):format(b.name, math.floor(b.hp + 0.5), math.floor(b.mhp + 0.5)) end
    bossDesc = table.concat(parts, ",")
  end
  return ("guestUi exit=%s dlg=%s clear=%s boss=%s boons=%s down=%s"):format(
    exit and tostring(exit.id) or "none",
    dlg and (tostring(dlg.id) .. ":" .. tostring(dlg.wait or "none")) or "none",
    clear and (tostring(clear.id) .. ":" .. table.concat(clear.closed, ",")) or "none",
    bossDesc,
    #boonSeats > 0 and table.concat(boonSeats, ",") or "none",
    #downStr > 0 and table.concat(downStr, ",") or "none")
end

return Part
