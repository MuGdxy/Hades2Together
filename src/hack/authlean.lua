-- Authority presentation slimming via generic visibility sink (B12 / D078 / D079).
-- Part of the Game class (hack/game.lua). Authority only.
--
-- Controlled by config.authorityPresentation (src/config.lua):
--   false (default)  authority sinks pure-visual engine primitives at Hooks
--                    priority 55 (after roomIntro=45, presMirror=48, worldView=50)
--                    so ALL retail *Presentation Lua runs natively (preserving
--                    gameplay writes, callbacks, and real wait() pacing without
--                    any 93KB static fixedWait table), applies the 3 explicit
--                    root WaitEvent policies, and runs retail SpawnCredit inside
--                    AuthSink.runHeadless.
--   true  (debug)    authority runs full retail presentations (authlean hooks
--                    unhook via empty spec list).

local AuthSink = import("hack/auth_sink.lua")
local okCfg, Config = pcall(import, "config.lua")
Config = (okCfg and type(Config) == "table") and Config or nil
local Fallback = import("gameplay/mp_api.lua").Fallback
local PresentationEffects = import("gameplay/presentation_effects.lua")
local Session = import("protocol/session.lua")

local function resolveOverlookTimeout(policy)
  local key = (type(policy) == "table" and policy.timeoutKey) or "authleanOverlookTimeoutSec"
  local cfgTable = (type(config) == "table" and config) or Config
  if Config and type(Config.resolve) == "function" then
    local val = Config.resolve(cfgTable, key, type(policy) == "table" and policy.timeout or nil)
    if type(val) == "number" and val > 0 then return val end
  end
  local spec = Config and type(Config.SCHEMA) == "table" and Config.SCHEMA[key]
  return (type(spec) == "table" and spec.default) or 1.0
end

local Part = { methods = {} }
local Game = Part.methods

local SINKS = PresentationEffects.sinks or {}
local WAIT_POLICIES = PresentationEffects.waitPolicies or {}

local SORTED_WAIT_NAMES = {}
for name in pairs(WAIT_POLICIES) do
  SORTED_WAIT_NAMES[#SORTED_WAIT_NAMES + 1] = name
end
table.sort(SORTED_WAIT_NAMES)

local OVERLOOK_EVENT = "H2TAuthleanOverlookEnd"
Part.OVERLOOK_EVENT = OVERLOOK_EVENT
Part.DEFAULT_OVERLOOK_TIMEOUT = resolveOverlookTimeout(WAIT_POLICIES.WaitForEndOverlookAdvancedInput)

local function notifyOverlookEnd(g)
  if type(g) == "table" and type(g.notifyExistingWaiters) == "function" then
    g.notifyExistingWaiters(OVERLOOK_EVENT)
  end
end

function Game:AuthleanNotifyOverlookEnd()
  notifyOverlookEnd(rom and rom.game)
end

local function stateOf(self)
  local st = self.authlean
  if not st then
    st = { sunkCalls = 0, waitEvents = 0, creditsBypassed = 0 }
    self.authlean = st
  end
  return st
end

function Game:AuthleanEnabled()
  return not (config ~= nil and config.authorityPresentation == true)
end

-- Sink one pure-visual engine primitive on the headless authority.
-- PlaySound returns a unique synthetic handle so upstream pres_mirror (priority
-- 48) can still correlate StopSound({ Id = sid }) for guests without invoking
-- engine audio on the authority.
function Game:AuthleanSinkPrimitive(name, nextFn, ...)
  if not self:AuthleanEnabled() then return nextFn(...) end
  local st = stateOf(self)
  st.sunkCalls = (st.sunkCalls or 0) + 1
  if name == "PlaySound" then
    st.nextSoundId = (st.nextSoundId or 0) + 1
    return st.nextSoundId
  end
  return nil
end

-- Explicit bounded policies for the 3 root WaitEvent presentations that block
-- on local UI/input events without a gameplay signal (D079).
function Game:AuthleanWaitEvent(name, policy, nextFn, ...)
  if not self:AuthleanEnabled() then return nextFn(...) end
  local st = stateOf(self)
  st.waitEvents = (st.waitEvents or 0) + 1
  local g = rom.game

  if policy.kind == "overlook_wait" then
    -- WaitForEndOverlookAdvancedInput(room, overlookData, returnFunction):
    -- D122/D136 S6 closed-source necessity: retail HubPresentation.lua:4824
    -- blocks on local NotifyOnControlPressed before calling returnFunction
    -- (EndOverlookAdvanced clears MapState.InOverlookAdvanced and releases
    -- Overlook input blocks). Headless authority wakes on waitUntil(OVERLOOK_EVENT)
    -- via EndOverlookAdvanced or bounded Config.SCHEMA.authleanOverlookTimeoutSec.
    local room, overlookData, returnFunction = ...
    local timeout = resolveOverlookTimeout(policy)
    if type(g.MapState) == "table" and g.MapState.InOverlookAdvanced then
      if type(g.waitUntil) == "function" and type(g.notifyExistingWaiters) == "function" then
        st.overlookWaitMode = "event"
        local done = false
        if type(g.thread) == "function" and type(g.wait) == "function" then
          g.thread(function()
            g.wait(timeout, "H2TAuthleanOverlookTimeout")
            if not done then
              done = true
              notifyOverlookEnd(g)
            end
          end)
        end
        if not done and type(g.MapState) == "table" and g.MapState.InOverlookAdvanced then
          g.waitUntil(OVERLOOK_EVENT, "H2TAuthleanOverlook")
        end
        done = true
      elseif type(g.wait) == "function" then
        st.overlookWaitMode = "poll_fallback"
        st.fallbacks = st.fallbacks or Fallback.newBucket()
        Fallback.record(st.fallbacks, "authlean_overlook_wait_poll_fallback",
          "timeout=" .. tostring(timeout), rom and rom.log and rom.log.warning)
        g.wait(timeout)
      end
    end
    if returnFunction ~= nil and type(g.CallFunctionName) == "function" then
      if type(g.MapState) ~= "table" or g.MapState.InOverlookAdvanced ~= false then
        return g.CallFunctionName(returnFunction, room, overlookData)
      end
    end
    return nil
  end

  if policy.kind == "noop" then
    return nil
  end

  return nextFn(...)
end

-- Run retail SpawnCredit (PresentationBiomeI.lua:2386) directly under
-- AuthSink.runHeadless: sinks CreateScreenObstacle / CreateTextBox / Move /
-- DestroyOnDelay while retail itself preserves exact CreditsData wait pacing,
-- ScrollSpeed updates, and ThreadedFunctionName invocations (zero hand-copy).
function Game:AuthleanSpawnCredit(nextFn, credit, nextCredit, layoutData)
  if not self:AuthleanEnabled() or type(credit) ~= "table" or type(layoutData) ~= "table" then
    return nextFn(credit, nextCredit, layoutData)
  end
  local g = rom.game
  local st = stateOf(self)
  st.creditsBypassed = (st.creditsBypassed or 0) + 1
  local destroyOnDelay = g.DestroyOnDelay
  return AuthSink.runHeadless(g, {
    hooks = type(self.Hooks) == "function" and self:Hooks() or nil,
    includeVisual = false,
    extraSinks = {
      CreateScreenObstacle = true,
      SpawnScreenObstacle = true,
      CreateTextBox = true,
      Move = true,
      DestroyOnDelay = true,
    },
    overrides = {
      thread = function(origThread, fn, ...)
        if fn == destroyOnDelay or fn == g.DestroyOnDelay then return nil end
        return origThread(fn, ...)
      end,
    },
  }, nextFn, credit, nextCredit, layoutData)
end

function Game:AuthleanHooks()
  if not self.session or not Session.isAuthority(self.session) or not self:AuthleanEnabled() then
    return {}
  end
  local specs = {}
  for _, name in ipairs(SINKS) do
    specs[#specs + 1] = { name, function(nextFn, ...)
      return self:AuthleanSinkPrimitive(name, nextFn, ...)
    end }
  end
  for _, name in ipairs(SORTED_WAIT_NAMES) do
    local policy = WAIT_POLICIES[name]
    specs[#specs + 1] = { name, function(nextFn, ...)
      return self:AuthleanWaitEvent(name, policy, nextFn, ...)
    end }
  end
  specs[#specs + 1] = { "EndOverlookAdvanced", function(nextFn, ...)
    local out = table.pack(nextFn(...))
    notifyOverlookEnd(rom and rom.game)
    return table.unpack(out, 1, out.n)
  end }
  return specs
end

function Game:AuthleanLine()
  local st = stateOf(self)
  return ("authlean enabled=%s sunkCalls=%d waitEvents=%d creditsBypassed=%d"):format(
    tostring(self:AuthleanEnabled()), st.sunkCalls or 0, st.waitEvents or 0, st.creditsBypassed or 0)
end

-- Console: authlean on|off|status|reset [req=<token>].
function Game:AuthleanCommand(words)
  local req = words[#words] and words[#words]:match("^req=([%w_%-]+)$")
  local n = req and #words - 1 or #words
  local tail = req and (" req=" .. req) or ""
  local op = words[2]
  if op == "status" and n == 2 then
    return "OK " .. self:AuthleanLine() .. tail
  end
  if (op == "on" or op == "off") and n == 2 then
    if config ~= nil then
      config.authorityPresentation = (op == "off")
    end
    self:InstallHooks()
    return "OK " .. self:AuthleanLine() .. tail
  end
  if op == "reset" and n == 2 then
    self.authlean = { sunkCalls = 0, waitEvents = 0, creditsBypassed = 0 }
    return "OK " .. self:AuthleanLine() .. tail
  end
  return "ERR usage: authlean on|off|status|reset" .. tail
end

return Part
