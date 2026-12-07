-- Status lines of the guest gate (hack/guest_gate.lua) for view-status.txt,
-- written only with config.diagnostics (D060-6; the test packages turn it
-- on): refusal counts per entry list, the follow, spawns, the session flags,
-- the local registries and the gate's event log.

local Gate = import("hack/guest_gate.lua")
local Fallback = import("multiplayer/mp_api.lua").Fallback

local Status = {}

-- Local registries that must hold no unit: no local enemy, no puppet.
function Status.registries(g)
  local result = {}
  for _, name in ipairs({ "ActiveEnemies", "RequiredKillEnemies" }) do
    local ids = {}
    for id in pairs(type(g[name]) == "table" and g[name] or {}) do ids[#ids + 1] = id end
    table.sort(ids)
    result[name] = ids
  end
  local map = g.MapState
  for _, name in ipairs({ "RoomRequiredObjects", "ActiveObstacles" }) do
    local ids = {}
    for id in pairs(type(map) == "table" and type(map[name]) == "table" and map[name] or {}) do ids[#ids + 1] = id end
    table.sort(ids, function(a, b) return tostring(a) < tostring(b) end)
    result[name] = ids
  end
  return result
end

local function counts(state, names, field)
  local out = {}
  for _, name in ipairs(names) do out[#out + 1] = ("%s=%d"):format(name, state[field][name] or 0) end
  return table.concat(out, " ")
end

-- Refusals over a list of entry names (each name counted once).
function Status.total(state, names)
  local n = 0
  for _, name in ipairs(names) do n = n + ((state.rejected or {})[name] or 0) end
  return n
end

function Status.lines(state, g, lines)
  Gate.migrate(state)
  local rejected = {}
  for _, name in ipairs(Gate.REJECT) do rejected[#rejected + 1] = name end
  rejected[#rejected + 1] = "RestoreUnlockRoomExits"
  lines[#lines + 1] = "gate installed=" .. tostring(state.installed) .. " startRoom=" .. state.startRoom
    .. " startRoomInstalledSeq=" .. tostring(state.startRoomInstalledSeq)
    .. " firstStartRoomSeq=" .. tostring(state.firstStartRoomSeq)
    .. " installedBeforeStartRoom=" .. tostring(state.startRoomInstalledSeq ~= nil
      and (state.firstStartRoomSeq == nil or state.startRoomInstalledSeq < state.firstStartRoomSeq))
  lines[#lines + 1] = ("gateHero id=%s hpAtStart=%s"):format(tostring(state.heroId), tostring(state.heroHp))
  -- The Crossroads local mode (D068): entries passed to retail while local.
  lines[#lines + 1] = ("gateMode mode=%s local=%d view=%d localPassed=%d"):format(tostring(state.mode),
    state.modes["local"] or 0, state.modes.view or 0, state.localPassed or 0)
  -- The vow altar's lease (hub H5, §1.3 (b)).
  local sh = state.shrine or {}
  lines[#lines + 1] = ("gateShrine asked=%d granted=%d denied=%d closed=%d refused=%d open=%s acts=%d last=%s observeError=%s"):format(
    sh.asked or 0, sh.granted or 0, sh.denied or 0, sh.closed or 0, sh.refused or 0, tostring(sh.open == true), sh.acts and #sh.acts or 0,
    tostring(sh.last or "none"):gsub("%s", "_"), tostring(state.observeError or "none"):gsub("%s", "_"))
  local ck = state.clock or {}
  lines[#lines + 1] = ("gateClock asked=%d refused=%d last=%s"):format(ck.asked or 0, ck.refused or 0, tostring(ck.last or "none"):gsub("%s", "_"))
  local last = state.lastTimeout
  local rm = state.lastRoomMeta
  lines[#lines + 1] = ("gateFollow follows=%d following=%s already=%d error=%s timeouts=%d lastTimeout=%s lateLoads=%d hubRefused=%d flipped=%s encounter=%s spawns=%d"):format(
    state.follows, tostring(state.following), state.alreadyThere or 0, tostring(state.followError):gsub("%s", "_"),
    state.followTimeouts or 0, last and ("%s@%.3f/%.1fs"):format(tostring(last.name), last.at, last.seconds) or "none",
    state.lateLoads or 0, state.hubRefused or 0,
    tostring(rm and rm.flipped or false),
    tostring(rm and rm.encounterName or "none"):gsub("%s", "_"),
    (rm and rm.spawnCount) or 0)
  lines[#lines + 1] = "gateRejected " .. counts(state, rejected, "rejected")
  local loadPath = { "HubOnLoadEvents", "DeathAreaRoomTransition", "RunEventsGeneric", "SetupObstacle", "LoadMap" }
  for _, name in ipairs(Gate.LOAD_REJECT) do loadPath[#loadPath + 1] = name end
  lines[#lines + 1] = "gateLoadPath " .. counts(state, loadPath, "rejected")
    .. " purged=" .. (state.purged or 0)
    .. " refusedMaps=" .. (#state.refusedLoads > 0 and table.concat(state.refusedLoads, ",") or "none")
  lines[#lines + 1] = "gatePlatform " .. counts(state, Gate.PLATFORM, "rejected")
    .. " total=" .. Status.total(state, Gate.PLATFORM)
  -- D040: attempts refused (the stock body never ran); total must stay 0 in
  -- a guest session that only presents (an attempt is refused, never written).
  lines[#lines + 1] = "gatePersist " .. counts(state, Gate.PERSIST, "rejected")
    .. " total=" .. Status.total(state, Gate.PERSIST)
  local config, refusedConfig = {}, {}
  for name, n in pairs(state.config or {}) do config[#config + 1] = name .. ":" .. n end
  for name, n in pairs(state.configRefused or {}) do refusedConfig[#refusedConfig + 1] = name .. ":" .. n end
  table.sort(config); table.sort(refusedConfig)
  lines[#lines + 1] = ("gateConfig runtime=%s refused=%s"):format(#config > 0 and table.concat(config, ",") or "none",
    #refusedConfig > 0 and table.concat(refusedConfig, ",") or "none")
  local live = {}
  for id, spawn in pairs(state.localSpawned or {}) do live[#live + 1] = id .. ":" .. spawn.name end
  table.sort(live)
  local spawns = state.spawns or {}
  local pending = 0
  for _ in pairs(state.pendingDestroy or {}) do pending = pending + 1 end
  lines[#lines + 1] = ("gateLocal %s view=%d passed=%d hidden=%d destroyed=%d pendingDestroy=%d frame=%d hiddenLive=%s"):format(
    counts(state, Gate.LOCAL_SPAWN, "rejected") .. " " .. counts(state, Gate.SPAWN_WATCH, "rejected"),
    spawns.view or 0, spawns.passed or 0, spawns.hidden or 0, spawns.destroyed or 0, pending, state.frame or 0,
    #live > 0 and table.concat(live, ",") or "none")
  lines[#lines + 1] = ("gateStart failed=%d error=%s migrated=%d spawnSource=%s"):format(state.startFailed or 0,
    state.startError and tostring(state.startError):gsub("%s", "_") or "none", state.migrated or 0,
    tostring(state.lastSpawnSource or "none"))
  lines[#lines + 1] = Fallback.line(state.fallbacks, "gateFallbacks")
  lines[#lines + 1] = "gateInteract " .. counts(state, Gate.INTERACT, "rejected")
  -- D075: the stock narrative passed in this seat's private dialogue task.
  local allowed = state.talkAllowed or {}
  lines[#lines + 1] = ("gateTalk tasks=%d active=%s PlayTextLines=%d PlayTextLine=%d"):format(state.talkTasks or 0,
    tostring(state.talkTask ~= nil), allowed.PlayTextLines or 0, allowed.PlayTextLine or 0)
  local fromDoor = state.exitFromDoor
  lines[#lines + 1] = ("gateExitVote exitVoteFromDoor=%d sent=%d failed=%d last=%s"):format(fromDoor.uses, fromDoor.sent,
    fromDoor.failed, fromDoor.last and (tostring(fromDoor.last):gsub("%s", "_")) or "none")
  -- The Fated List on the local screen (M0 G11): the claims it sent.
  local quest = state.questClaims or { view = 0, cashout = 0, refused = 0 }
  lines[#lines + 1] = ("gateQuest view=%d cashout=%d refused=%d last=%s"):format(quest.view, quest.cashout, quest.refused,
    quest.last and (tostring(quest.last):gsub("%s", "_")) or "none")
  local session = g.SessionState
  lines[#lines + 1] = ("gateSession BlockSpawns=%s BlockHeroDeath=%s"):format(
    tostring(type(session) == "table" and session.BlockSpawns), tostring(type(session) == "table" and session.BlockHeroDeath))
  local registries = Status.registries(g)
  for _, name in ipairs({ "ActiveEnemies", "RequiredKillEnemies", "RoomRequiredObjects", "ActiveObstacles" }) do
    local ids = {}
    for _, id in ipairs(registries[name]) do ids[#ids + 1] = tostring(id) end
    lines[#lines + 1] = ("registry %s count=%d ids=%s"):format(name, #ids, #ids > 0 and table.concat(ids, ",") or "none")
  end
  local failures = {}
  for name, reason in pairs(state.failures) do failures[#failures + 1] = name .. ":" .. reason end
  table.sort(failures)
  if #failures > 0 then lines[#lines + 1] = "gateStepFailures " .. table.concat(failures, " | ") end
  for _, line in ipairs(state.log) do lines[#lines + 1] = "gateLog " .. line end
end

return Status
