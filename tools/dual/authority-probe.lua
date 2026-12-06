
-- BEGIN tools/dual/authority-probe.lua (test-only; inserted by tools/dual/prepare.ps1
-- into the authority's staged copy of authority/server.lua, never into src/).
-- Appends to <USERPROFILE>\Hades2Together\dual-authority.tsv, on the same
-- socket.gettime clock as the guest probe:
--   recv  <seat> <seq> <moveX> <moveY> <time> <tick>   a remote input that starts
--         moving from rest arrived in Server:poll (submitted this step)
--   moved <seat> <seq> <snapshotTick> <time>           first snapshot sent after
--         that arrival whose x/y for the seat differs from the last one before it
do
  local root = (os.getenv("USERPROFILE") or ".") .. "\\Hades2Together\\"
  local stockPoll, stockStep = Server.poll, Server.step
  local lastMove, lastPosition, waiting = {}, {}, {}

  local function append(line)
    local file = io.open(root .. "dual-authority.tsv", "a")
    if file then file:write(line, "\n"); file:close() end
  end

  function Server:poll()
    local ok, err = stockPoll(self)
    if ok and self.game then
      for _, peer in ipairs(self.peers) do
        for _, msg in ipairs(peer.pending) do
          if msg.t == "E_POSE" and (peer.playerId or (msg.env and msg.env.seat)) then
            local seat = peer.playerId or msg.env.seat
            local vx, vy = msg.vx or 0, msg.vy or 0
            local moving = vx ~= 0 or vy ~= 0
            if moving and not lastMove[seat] then
              local now = self.clock()
              local seq = (msg.env and msg.env.viewTick) or msg.ackSnapTick or 0
              waiting[seat] = { seq = seq, at = now, position = lastPosition[seat] }
              append(("recv\t%d\t%d\t%.3f\t%.3f\t%.6f\t%d"):format(seat, seq, vx, vy, now, self.tick))
            end
            lastMove[seat] = moving
          end
        end
      end
    end
    return ok, err
  end

  function Server:step(inputTick)
    local result, err = stockStep(self, inputTick)
    local snapshot = result and result.actors
    if snapshot then
      local now = self.clock()
      for _, hero in ipairs(snapshot.heroes or {}) do
        local seat = hero.playerId
        if seat and type(hero.x) == "number" then
          local wait, previous = waiting[seat], lastPosition[seat]
          if wait and wait.position and (hero.x ~= wait.position.x or hero.y ~= wait.position.y) then
            append(("moved\t%d\t%d\t%d\t%.6f"):format(seat, wait.seq, snapshot.tick, now))
            waiting[seat] = nil
          elseif wait and not wait.position then
            waiting[seat] = nil
          end
          if not previous or previous.x ~= hero.x or previous.y ~= hero.y then
            lastPosition[seat] = { x = hero.x, y = hero.y }
          end
        end
      end
    end
    return result, err
  end
end

-- dual enter / dual god / dual reset / dual checkpoint (test-only, D035/D036).
-- tools/dual/dual.ps1 appends lines to dual-control.txt in the authority's
-- control directory:
--   god <seat|all> on|off   stock SetUnitInvulnerable + HP lock (dual_god.lua)
--   god <seat|all> lock     HP lock + CannotDieFromDamage, hits still land
--   hold                    remember god state, god on for every joined seat
--   enter <map>             prepare the room behind one offered exit door of
--                           the current room, then run the stock LeaveRoom
--   release                 restore the god state from before hold
--   reset <safe|name> <id>  dual_reset.lua: stock map load of a new run or of
--                           a saved room-entry checkpoint (memory, else its file)
--   reset new <map> <id> [preset=<name>] [set=<path=value>]...
--                           cold boot into <map> with preset writes (M0 G1/G2);
--                           Hub_Main|Hub_PreRun also [night=<room>] [cleared]:
--                           the hub after that night's death (M0 G4, dual_hub.lua)
--   checkpoint save <name> <id>   also written to milestone\checkpoints\<name>.h2tcp
-- Milestone state (docs/milestone.md, M0 G2): dual-state-control.txt lines
-- "<id> get|set|apply|dump ..." (dual_state.lua State.command) and
-- "<id> forget <checkpoint>"; the reply is dual-state-reply-<id>.txt (first
-- line ok|failed and a summary, then rows indented by two spaces). Presets are
-- read from milestone\presets\ (trio copies tools/milestone/presets there),
-- dumps go to milestone\dumps\. The same channel takes "<id> boss ..." and
-- "<id> screen ..." (dual_boss.lua Boss.command: guardian phases through retail
-- Damage, the run-clear screen; docs/milestone.md §7).
--   door <map>              (D039 test preparation) the room behind every
--                           offered exit door becomes CreateRoom(RoomData[map]),
--                           as enter does; status in dual-door-status.txt
--   enter and door first make the night legal for <map> (dual_night.lua
--   Night.forEnter, status night=<result>:<rooms>): a night without its route
--   opening (reset safe, a fresh start) gets the stock walk in front of its
--   history, so the stock doors after <map> choose rooms and encounters as in
--   a real night (RunLogic.lua:1079 "No encounters available", doorfid)
--   loot <LootName>|none    (D035 pre-state, D047 P2) the next enter/door room
--                           rewards that god's boon (ChosenRewardType Boon,
--                           ForceLootName); status in dual-loot-status.txt
--   challenge perfectclear|none  (lead 1B pre-state) the next enter room forces
--                           its challenge switch to a PerfectClear one: the
--                           retail room flag ForcePerfectClearSwitch
--                           (RoomLogic.lua:4954 IsPerfectClearChallengeForced);
--                           the retail spawn rule still applies (a
--                           ChallengeSwitchBase in the map, BiomeDepth >= 5, the
--                           WorldUpgradeChallengeSwitchesExtra1 unlock);
--                           status in dual-challenge-status.txt
--   hp <seat> <n|max>      (D035 pre-state) write that seat hero's HP (1..max);
--                           status dual-hp-status.txt
--   godkeep on|off          (D035 pre-state) a reset keeps the god state, so a
--                           seat stays protected while the restored room's
--                           enemies act during the reset (default off: a
--                           reset drops god)
--   met <LootName>          (D035 pre-state: "this god was met in this run")
--                           what a retail pickup leaves: RecordUse's
--                           GameState/CurrentRun UseRecord[LootName] and every
--                           PlayOnce pickup dialogue in TextLinesRecord, so the
--                           pickup plays no dialogue (its chats require no
--                           UseRecord this run); status dual-met-status.txt
--                           with the retail-eligible dialogue count
--   strike <seat> <amount> [special]
--                           one stock Damage (what OnHit calls) on the nearest
--                           required-kill enemy from that seat's hero, staff
--                           attack (or special) as weapon and projectile; the
--                           effects and projectiles the seat's unit applied
--                           during the call; status in dual-strike-status.txt
-- A finished or failed enter also releases. Progress: dual-enter-status.txt
-- (requested/leaving/loaded/failed), dual-reset-status.txt (Reset.line),
-- dual-checkpoint-status.txt; seat state: dual-god-status.txt; the readback
-- fingerprint: dual-fingerprint.txt.
-- State lives on the server object (server.dual), so a dual reload that
-- re-imports this file keeps it and installs no second wrapper.
do
  local root = (os.getenv("USERPROFILE") or ".") .. "\\Hades2Together\\"
  local God = import("dual_god.lua")
  local ResetModule = import("dual_reset.lua")
  local okHooks, Hooks = pcall(import, "hack/hooks.lua")
  if not okHooks or type(Hooks) ~= "table" then Hooks = nil end
  local okState, StateModule = pcall(import, "dual_state.lua")
  if not okState or type(StateModule) ~= "table" then StateModule = nil end
  local okPersist, Persist = pcall(import, "dual_persist.lua")
  if not okPersist or type(Persist) ~= "table" then Persist = nil end
  local okBoss, BossModule = pcall(import, "dual_boss.lua")
  if not okBoss or type(BossModule) ~= "table" then BossModule = nil end
  -- The night's room records of a CLI-built night (tools/dual/night.lua, doorfid).
  local okNight, NightModule = pcall(import, "dual_night.lua")
  if not okNight or type(NightModule) ~= "table" then NightModule = nil end
  -- The Crossroads pre-state (tools/milestone/hub.lua, M0 G4): reset new Hub_Main|Hub_PreRun.
  local okHub, HubModule = pcall(import, "dual_hub.lua")
  if not okHub or type(HubModule) ~= "table" then HubModule = nil end
  -- The exit door types of each room's map (generated from Content/Maps/bin, night_doors_gen.lua).
  local okDoors, NightDoors = pcall(import, "dual_night_doors.lua")
  if NightModule and okDoors and type(NightDoors) == "table" then NightModule.DOORS = NightDoors end
  -- Before a test door's room is made (enter, door): a night without its route opening
  -- gets the stock walk in front of its history, so the stock doors after it choose legally.
  local function nightForEnter(g, map, request)
    if not NightModule or type(g.CurrentRun) ~= "table" then return "none" end
    local ok, status = pcall(NightModule.forEnter, g, g.CurrentRun, map)
    -- Traits the walked encounters gave (the surface curse): granted when the room has loaded.
    if ok and request and type(status) == "table" then request.nightTraits = status.traits end
    return ok and NightModule.text(status) or ("error:" .. tostring(status):gsub("%s", "_"):sub(1, 160))
  end
  -- The room behind a test door as the stock door offer makes it (Night.doorRoom:
  -- the stock LeaveRoom chooses its encounter; Fields rooms get their cage rewards).
  local function doorRoom(g, map)
    if NightModule then return NightModule.doorRoom(g, map) end
    return g.CreateRoom(g.RoomData[map])
  end
  local milestone = root .. "milestone\\"

  local function readFile(path)
    local file = io.open(path, "rb")
    if not file then return nil end
    local text = file:read("*a")
    file:close()
    return text
  end

  -- Whole file or nothing: written next to it, then renamed over it.
  local function writeFile(path, text)
    local tmp = path .. ".tmp"
    local file, err = io.open(tmp, "wb")
    if not file then return nil, err end
    file:write(text)
    file:close()
    os.remove(path)
    local ok, rerr = os.rename(tmp, path)
    if not ok then return nil, rerr end
    return true
  end

  local function readPreset(name)
    if type(name) ~= "string" or not name:match("^[%w_%-]+$") then return nil end
    return readFile(milestone .. "presets\\" .. name .. ".lua")
  end

  -- Checkpoint files for dual_reset.lua (M0 G3; only this server writes them, D040).
  local checkpointStore = Persist and {
    encode = Persist.encode, decode = Persist.decode,
    write = function(name, text) return writeFile(milestone .. "checkpoints\\" .. name .. ".h2tcp", text) end,
    read = function(name) return readFile(milestone .. "checkpoints\\" .. name .. ".h2tcp") end,
  } or nil

  local function words(text)
    local out = {}
    for w in tostring(text or ""):gmatch("%S+") do out[#out + 1] = w end
    return out
  end

  -- reset new options: preset=<name> (the cumulative chain), set=<path=value>;
  -- a hub target also night=<room> (the night that ended) and cleared (a won night).
  local function resetWrites(options, hubOpts)
    if not StateModule then return nil, nil, "no dual_state.lua" end
    local writes, preset = {}, nil
    for _, w in ipairs(words(options)) do
      local name, assignment = w:match("^preset=(.+)$"), w:match("^set=(.+)$")
      local night = w:match("^night=([%w_]+)$")
      if night then hubOpts.night = night
      elseif w == "cleared" then hubOpts.cleared = true
      elseif name then
        local chain, err = StateModule.loadPreset(readPreset, name)
        if not chain then return nil, nil, err end
        for _, x in ipairs(chain.writes) do writes[#writes + 1] = x end
        preset = table.concat(chain.names, ">")
      elseif assignment then
        local x, err = StateModule.parseAssignment(assignment)
        if not x then return nil, nil, err end
        writes[#writes + 1] = x
      else
        return nil, nil, "unknown reset option " .. w
      end
    end
    return writes, preset
  end
  local okBuild, build = pcall(import, "dual_build.lua")
  if not okBuild or type(build) ~= "table" then build = {} end
  -- Bumped when the probe's status format changes (dual reload readback).
  local PROBE_REV = 2 -- 2: schema/refused (src/reload.lua resident state schema)
  local probeStep = Server.step

  local function write(name, line)
    local file = io.open(root .. name, "w")
    if file then file:write(line, "\n"); file:close() end
  end

  local function dualState(server)
    local d = server.dual
    if not d then
      d = { god = God.new(), request = nil, nextStatus = 0, reset = ResetModule.new() }
      server.dual = d
    end
    return d
  end

  local function finish(server, line)
    local d = dualState(server)
    write("dual-enter-status.txt", line)
    d.request = nil
    God.pop(d.god, rom.game, server.game)
  end

  -- nil, or why `loot` cannot be the reward of `map` in this save (see advance).
  local function lootFirstRunConflict(g, map, lootName)
    local data = type(g.RoomData) == "table" and g.RoomData[map]
    local forced = type(data) == "table" and data.ForceLootTableFirstRun
    if type(forced) ~= "table" or type(g.GetCompletedRuns) ~= "function" or g.GetCompletedRuns() ~= 0 then return nil end
    local loot = type(g.LootData) == "table" and g.LootData[lootName] or {}
    local own = {}
    for _, key in ipairs({ "PriorityUpgrades", "WeaponUpgrades", "Traits" }) do
      for _, name in ipairs(type(loot[key]) == "table" and loot[key] or {}) do own[name] = true end
    end
    for _, trait in ipairs(forced) do
      if not own[trait] then
        return ("loot_%s_unreachable:%s_offers_its_first-run_table_%s_with_0_completed_runs_(RoomData_ForceLootTableFirstRun)")
          :format(lootName, map, table.concat(forced, ","))
      end
    end
  end

  local function fail(server, reason)
    local request = dualState(server).request
    finish(server, ("failed map=%s requestTick=%d reason=%s"):format(request.map, request.tick, reason))
  end

  local function readControl(server)
    local d = dualState(server)
    local file = io.open(root .. "dual-control.txt", "rb")
    if not file then return end
    local text = file:read("*a") or ""
    file:close()
    os.remove(root .. "dual-control.txt")
    local g = rom.game
    for line in text:gmatch("[^\r\n]+") do
      local seat, mode = line:match("^god (%w+) (%a+)$")
      local map = line:match("^enter ([%w_]+)$")
      local target, resetId = line:match("^reset ([%w_]+) (%d+)$")
      local newMap, newId, newOptions = line:match("^reset new ([%w_]+) (%d+)(.*)$")
      local resetOpts
      if newMap then
        local hubOpts = {}
        local writes, preset, failure = resetWrites(newOptions, hubOpts)
        target, resetId, resetOpts = "new", newId, { map = newMap, writes = writes, preset = preset, failure = failure,
          night = hubOpts.night, cleared = hubOpts.cleared }
      end
      local saveName, saveId = line:match("^checkpoint save ([%w_]+) (%d+)$")
      -- hurt <seat> <n> [<seat> <n> ...]: the hits in order, in this one step (P4: same frame).
      local hurtPairs = line:match("^hurt (%d+ %d+[%d ]*)$")
      local strikeSeat, strikeAmount, strikeKind = line:match("^strike (%d+) (%d+)%s*(%a*)$")
      local lootName = line:match("^loot ([%w_]+)$")
      local challengeKind = line:match("^challenge (perfectclear)$") or line:match("^challenge (none)$")
      local metName = line:match("^met ([%w_]+)$")
      local godKeep = line:match("^godkeep (%a+)$")
      local hpSeat, hpValue = line:match("^hp (%d+) (%w+)$")
      local renameSeat, renameVal = line:match("^rename (%d+) (.+)$")
      if hpSeat then
        -- Test-only pre-state (D035): write a seat hero's HP (a number or max).
        local ok, result = pcall(function()
          local s = tonumber(hpSeat)
          local unit
          unit = server.game:SeatHero(s)
          if type(unit) ~= "table" or type(unit.MaxHealth) ~= "number" then return "failed no unit for seat " .. s end
          local value = hpValue == "max" and unit.MaxHealth or tonumber(hpValue)
          if not value or value < 1 or value > unit.MaxHealth then return "failed hp must be 1..max or max" end
          unit.Health = value
          if g.FrameState then g.FrameState.RequestUpdateHealthUI = true end
          return ("hp seat=%d unit=%d hp=%s/%s tick=%d"):format(s, unit.ObjectId, tostring(unit.Health), tostring(unit.MaxHealth), server.tick)
        end)
        write("dual-hp-status.txt", ok and result or ("failed " .. tostring(result):gsub("%c", " "):sub(1, 200)))
      elseif renameSeat then
        -- Test-only seat display-name override (e.g. showcase personas 星光 / 墨渊; restored to Guest1/Guest2 after).
        local ok, result = pcall(function()
          local s = tonumber(renameSeat)
          local newName = tostring(renameVal or ""):match("^%s*(.-)%s*$")
          local validName = (Messages and type(Messages.validPlayerName) == "function")
            and Messages.validPlayerName(newName)
            or (type(newName) == "string" and #newName <= 64 and newName:find("%S") ~= nil and not newName:find("%c"))
          if not validName then return "failed invalid name" end
          local slots = server.session and server.session.slots
          local slot = slots and slots[s]
          if type(slot) ~= "table" then return "failed no slot for seat " .. tostring(s) end
          for other, oslot in pairs(slots) do
            if other ~= s and type(oslot) == "table" and oslot.name == newName then
              return "failed duplicate name on seat " .. tostring(other)
            end
          end
          local prevName = tostring(slot.name or "")
          slot.name = newName
          -- Immediately re-broadcast hubPeers so standing Crossroads guests refresh teammate nameplates on next tick.
          if server.game and type(server.game.HubLocalState) == "function" then
            local okHub, hubSt = pcall(server.game.HubLocalState, server.game)
            if okHub and type(hubSt) == "table" then
              hubSt.posSerial = (hubSt.posSerial or 0) + 1
              hubSt.peersSent = {}
            end
          end
          return ("rename seat=%d prev=%s name=%s tick=%d"):format(s, prevName, newName, server.tick)
        end)
        write("dual-rename-status.txt", ok and result or ("failed " .. tostring(result):gsub("%c", " "):sub(1, 200)))
      elseif godKeep == "on" or godKeep == "off" then
        d.godKeep = godKeep == "on" or nil
        write("dual-godkeep-status.txt", "godkeep=" .. godKeep .. " " .. God.line(d.god, g, server.game))
      elseif metName then
        local ok, result = pcall(function()
          local loot = type(g.LootData) == "table" and g.LootData[metName]
          if type(loot) ~= "table" then return "failed met=" .. metName .. " reason=unknown" end
          local run, state = g.CurrentRun, g.GameState
          state.TextLinesRecord, run.TextLinesRecord = state.TextLinesRecord or {}, run.TextLinesRecord or {}
          state.UseRecord, run.UseRecord = state.UseRecord or {}, run.UseRecord or {}
          local marked = 0
          for key, set in pairs(loot.InteractTextLineSets or {}) do
            local name = type(set) == "table" and (set.Name or key) or key
            if type(set) == "table" and set.PlayOnce then state.TextLinesRecord[name] = true; marked = marked + 1 end
            if type(set) == "table" and set.PlayOnceThisRun then run.TextLinesRecord[name] = true; marked = marked + 1 end
          end
          state.UseRecord[metName] = math.max(state.UseRecord[metName] or 0, 1)
          run.UseRecord[metName] = math.max(run.UseRecord[metName] or 0, 1)
          local eligible = {}
          for key, set in pairs(loot.InteractTextLineSets or {}) do
            if type(set) == "table" and g.IsTextLineEligible(run, loot, set) then eligible[#eligible + 1] = tostring(set.Name or key) end
          end
          table.sort(eligible)
          return ("met loot=%s marked=%d useRecord=%d eligible=%d names=%s tick=%d"):format(metName, marked,
            run.UseRecord[metName], #eligible, #eligible > 0 and table.concat(eligible, ","):sub(1, 120) or "none", server.tick)
        end)
        write("dual-met-status.txt", ok and result or ("failed " .. tostring(result):gsub("%c", " "):sub(1, 200)))
      elseif lootName then
        -- A god's boon (LootData GodLoot), or any other room reward type the
        -- retail SpawnRoomReward knows (WeaponUpgrade, StackUpgrade, a
        -- ConsumableData drop such as MaxHealthDrop: D062 pre-state).
        local known = lootName == "none" or (type(g.LootData) == "table" and type(g.LootData[lootName]) == "table")
          or (type(g.ConsumableData) == "table" and type(g.ConsumableData[lootName]) == "table")
        d.nextLoot = known and lootName ~= "none" and lootName or nil
        write("dual-loot-status.txt", known and ("loot next=%s tick=%d"):format(lootName, server.tick)
          or ("failed loot=%s reason=unknown"):format(lootName))
      elseif challengeKind then
        d.nextChallenge = challengeKind == "perfectclear" and challengeKind or nil
        write("dual-challenge-status.txt", ("challenge next=%s tick=%d"):format(challengeKind, server.tick))
      elseif strikeSeat then
        local ok, result = pcall(function()
          local s, amount = tonumber(strikeSeat), tonumber(strikeAmount)
          local unit
          unit = server.game:SeatHero(s)
          if type(unit) ~= "table" or type(unit.ObjectId) ~= "number" then return "no unit for seat " .. s end
          local pool = g.RequiredKillEnemies or {} -- a combat enemy, not an obstacle (SafeZone, trees)
          local enemy, best
          for id, e in pairs(pool) do
            if type(e) == "table" and not e.IsDead and type(id) == "number" then
              local dist = g.GetDistance({ Id = unit.ObjectId, DestinationId = id })
              if type(dist) == "number" and (not best or dist < best) then enemy, best = e, dist end
            end
          end
          if not enemy then return "no live enemy" end
          local weapon, projectile = "WeaponStaffSwing", "ProjectileStaffSwing1"
          if strikeKind == "special" then weapon, projectile = "WeaponStaffBall", "ProjectileStaffBall" end
          local effects, shots = {}, {}
          local applyEffect, fromUnit = g.ApplyEffect, g.CreateProjectileFromUnit
          g.ApplyEffect = function(args, ...)
            if type(args) == "table" and args.Id == unit.ObjectId then effects[#effects + 1] = tostring(args.EffectName) end
            return applyEffect(args, ...)
          end
          g.CreateProjectileFromUnit = function(args, ...)
            if type(args) == "table" and args.Id == unit.ObjectId then shots[#shots + 1] = tostring(args.Name) end
            return fromUnit(args, ...)
          end
          d.strikes = (d.strikes or 0) + 1
          local before = enemy.Health
          local okHit, err = pcall(g.Damage, enemy, { AttackerTable = unit, AttackerId = unit.ObjectId, DamageAmount = amount,
            SourceWeapon = weapon, SourceProjectile = projectile, ProjectileId = -d.strikes, ImpactAngle = 0 })
          g.ApplyEffect, g.CreateProjectileFromUnit = applyEffect, fromUnit
          if not okHit then error(err, 0) end
          local dealt = type(before) == "number" and type(enemy.Health) == "number" and before - enemy.Health or nil
          return ("seat=%d unit=%d victim=%d:%s weapon=%s base=%d before=%s after=%s dealt=%s effects=%s projectiles=%s tick=%d"):format(
            s, unit.ObjectId, enemy.ObjectId, tostring(enemy.Name), weapon, amount, tostring(before), tostring(enemy.Health),
            tostring(dealt), #effects > 0 and table.concat(effects, ",") or "none", #shots > 0 and table.concat(shots, ",") or "none",
            server.tick)
        end)
        write("dual-strike-status.txt", (ok and "" or "failed ") .. tostring(result):gsub("%c", " "):sub(1, 300))
      elseif hurtPairs then
        -- Test-only: the stock Damage (CombatLogic.lua:1138, what OnHit calls)
        -- on a seat's hero from the nearest live enemy, so the seat takes a
        -- real hit (the stock AI only targets CurrentRun.Hero). Several
        -- <seat> <n> pairs run one after another in this step; the reply has
        -- one part per hit and, at the end, each seat's per-seat
        -- invulnerability-frame damage sum (recentHeroDamage, D047 P4).
        local function hurtOne(s, amount)
          local unit = server.game:SeatHero(s)
          if type(unit) ~= "table" or type(unit.ObjectId) ~= "number" then return "no unit for seat " .. s end
          -- A combat enemy (required kill) when the room has one: an
          -- ActiveEnemies entry can be a DestructibleTree (p1 run 3: no damage)
          -- or a SafeZone (p2 run 8). None: an attackerless stock Damage.
          local pool = g.RequiredKillEnemies or {}
          local enemy, best
          for id, e in pairs(pool or {}) do
            if type(e) == "table" and not e.IsDead and type(id) == "number" then
              local d = g.GetDistance({ Id = unit.ObjectId, DestinationId = id })
              if type(d) == "number" and (not best or d < best) then enemy, best = e, d end
            end
          end
          local before = unit.Health
          local hitArgs = enemy
            and { AttackerTable = enemy, AttackerId = enemy.ObjectId, DamageAmount = amount, SourceWeapon = enemy.WeaponName }
            or { DamageAmount = amount }
          if type(server.game.ThreadInSeatContext) == "function" and type(g.thread) == "function" then
            server.game:ThreadInSeatContext(s, g.Damage, unit, hitArgs)
          else
            g.Damage(unit, hitArgs)
          end
          local frame = type(unit.InvulnerableFlags) == "table" and unit.InvulnerableFlags.Frame
          return ("seat=%d unit=%d attacker=%s before=%s after=%s frame=%s dead=%s"):format(s, unit.ObjectId,
            enemy and (enemy.ObjectId .. ":" .. tostring(enemy.Name)) or "none", tostring(before), tostring(unit.Health),
            tostring(frame or false), tostring(unit.IsDead == true))
        end
        local ok, result = pcall(function()
          local parts, n = {}, {}
          for w in hurtPairs:gmatch("%d+") do n[#n + 1] = tonumber(w) end
          if #n % 2 ~= 0 then return "usage: hurt <seat> <n> [<seat> <n> ...]" end
          for i = 1, #n, 2 do parts[#parts + 1] = hurtOne(n[i], n[i + 1]) end
          local sums = "-"
          if type(server.game.SeatContextCommand) == "function" then
            local reply = server.game:SeatContextCommand({ "seatctx", "fields", "recentHeroDamage" })
            local rows = {}
            for seat, value in tostring(reply):gmatch("seat(%d+) recentHeroDamage=(%S+)") do rows[#rows + 1] = seat .. ":" .. value end
            sums = #rows > 0 and table.concat(rows, ",") or "-"
          end
          return table.concat(parts, " | ") .. (" recent=%s tick=%d"):format(sums, server.tick)
        end)
        write("dual-hurt-status.txt", (ok and "" or "failed ") .. tostring(result):gsub("%c", " "):sub(1, 600))
      elseif seat and (mode == "on" or mode == "off" or mode == "lock") and (seat == "all" or tonumber(seat)) then
        God.set(d.god, g, server.game, seat == "all" and "all" or tonumber(seat), mode ~= "off", mode == "lock")
      elseif line == "hold" then
        God.push(d.god, g, server.game)
      elseif line == "release" then
        God.pop(d.god, g, server.game)
      elseif line:match("^door [%w_]+$") then
        local doorMap = line:match("^door ([%w_]+)$")
        local ids, night = {}, "none"
        if type(g.RoomData) == "table" and g.RoomData[doorMap] and g.MapState and g.MapState.OfferedExitDoors then
          night = nightForEnter(g, doorMap)
          for id, door in pairs(g.MapState.OfferedExitDoors) do
            if type(door) == "table" and door.ObjectId == id then
              door.Room = doorRoom(g, doorMap)
              ids[#ids + 1] = tostring(id)
            end
          end
        end
        table.sort(ids)
        write("dual-door-status.txt", ("door map=%s doors=%s tick=%d night=%s"):format(doorMap,
          #ids > 0 and table.concat(ids, ",") or "none", server.tick, night))
      elseif map and not d.request then
        d.request = { map = map, tick = server.tick, at = os.clock() }
        write("dual-enter-status.txt", ("requested map=%s requestTick=%d"):format(map, server.tick))
      elseif target then
        -- A reset ends any enter, drops god and zeroes the hit counters.
        if d.request then
          finish(server, ("failed map=%s requestTick=%d reason=reset"):format(d.request.map, d.request.tick))
        end
        if not d.godKeep then
          God.set(d.god, g, server.game, "all", false)
          d.god.saved = nil
        end
        if server.dualHits and server.dualHits.module then server.dualHits.module.clear(server.dualHits) end
        local ok, failure
        if resetOpts and resetOpts.failure then ok, failure = nil, resetOpts.failure
        else ok, failure = ResetModule.request(d.reset, g, server.game, target, resetId, server.clock(), resetOpts) end
        if not ok then
          write("dual-reset-status.txt", ("failed id=%s target=%s reason=%s"):format(resetId, target,
            tostring(failure):gsub("%s", "_")))
        end
      elseif saveName then
        local phase, failure, stored, skipped = ResetModule.save(d.reset, g, saveName)
        write("dual-checkpoint-status.txt", phase
          and ("saved id=%s name=%s phase=%s map=%s stored=%s skipped=%s"):format(saveId, saveName, phase, d.reset.entry.map,
            tostring(stored):gsub("%s", "_"), tostring(skipped or 0))
          or ("failed id=%s name=%s reason=%s"):format(saveId, saveName, tostring(failure):gsub("%s", "_")))
      else
        write("dual-enter-status.txt", "failed reason=bad or overlapping request " .. line:gsub("%c", " "):sub(1, 80))
      end
    end
  end

  -- The milestone state channel. The control file is renamed before it is
  -- read: a writer holding it open makes the rename fail (retried next step),
  -- and a line appended after the rename starts a new file, so none is lost.
  local function stateChannel(server)
    local path = root .. "dual-state-control.txt"
    local taking = path .. ".taking"
    os.remove(taking)
    if not os.rename(path, taking) then return end
    local text = readFile(taking) or ""
    os.remove(taking)
    local d = dualState(server)
    for line in text:gmatch("[^\r\n]+") do
      local id, rest = line:match("^([%w_%-]+) (.+)$")
      if id then
        local ok, summary, rows
        local w = words(rest)
        if w[1] == "forget" and w[2] then
          -- trio checkpoint delete: drop the in-memory copy (the CLI removes the file).
          ok = d.reset.checkpoints[w[2]] ~= nil
          d.reset.checkpoints[w[2]] = nil
          summary, rows = "forget " .. w[2] .. " inMemory=" .. tostring(ok), {}
          ok = true
        elseif w[1] == "boss" or w[1] == "screen" then
          -- Guardian phases and the run-clear screen (M0 G8/G9, dual_boss.lua).
          if not BossModule then ok, summary, rows = false, "no dual_boss.lua", {}
          else
            d.boss = d.boss or {}
            local game = server.game
            local called, a, b, c = pcall(BossModule.command, rom.game, w, { state = d.boss, seatUnit = function(seat)
              return game:SeatHero(seat)
            end })
            if called then ok, summary, rows = a, b, c else ok, summary, rows = false, "error " .. tostring(a), {} end
          end
        elseif not StateModule then
          ok, summary, rows = false, "no dual_state.lua", {}
        else
          -- perseat: personal paths belong to one seat's partition (trio state ... --seat n).
          local partition
          local game = server.game
          if game and type(game.SeatContext) == "function" then
            local okPersonal, Personal = pcall(import, "hack/seat_personal.lua")
            local sc = game:SeatContext()
            if okPersonal and type(Personal) == "table" and type(Personal.stateIO) == "function" and sc and sc.mode == "on"
              and sc.installed and sc.personal and sc.personal.attached then
              partition = Personal.stateIO(sc.personal, rom.game, function(seat, ops) return game:SeatPersonalApply(seat, ops) end)
            end
          end
          local called, a, b, c = pcall(StateModule.command, rom.game, w, {
            partition = partition,
            readPreset = readPreset,
            writeDump = function(name, dump) return writeFile(milestone .. "dumps\\" .. name .. ".lua", dump) end,
            now = function() return os.date("!%Y-%m-%dT%H:%M:%SZ") end,
            fresh = d.reset.fresh,
          })
          if called then ok, summary, rows = a, b, c else ok, summary, rows = false, "error " .. tostring(a), {} end
        end
        local out = { (ok and "ok " or "failed ") .. tostring(summary):gsub("[\r\n]", " ") .. (" tick=%d"):format(server.tick or 0) }
        for _, row in ipairs(rows or {}) do out[#out + 1] = "  " .. tostring(row):gsub("[\r\n]", " ") end
        writeFile(root .. "dual-state-reply-" .. id .. ".txt", table.concat(out, "\n") .. "\n")
      end
    end
  end

  local function advance(server, snapshot)
    local request = dualState(server).request
    local g = rom.game
    local run = g.CurrentRun
    local room = run and run.CurrentRoom
    if request.phase == nil then
      if type(g.RoomData) ~= "table" or not g.RoomData[request.map] then return fail(server, "unknown map") end
      if os.clock() - request.at > 30 then return fail(server, "no offered exit door in " .. tostring(room and room.Name)) end
      if not room or room.Leaving or not snapshot.room then return end
      local doors = g.MapState and g.MapState.OfferedExitDoors or {}
      local pick
      for id, door in pairs(doors) do
        if type(door) == "table" and door.ObjectId == id and (not pick or id < pick.ObjectId) then pick = door end
      end
      if not pick then return end
      -- loot <LootName> must be a pre-state the stock game can reach: a room with a
      -- first-run trait table (RoomDataF.lua:1298 F_Combat01 ForceLootTableFirstRun)
      -- offers that table on a save with no completed run whatever god drops
      -- (TraitLogic.lua:1794 SetTraitsOnLoot). Refuse before anything changes.
      local d0 = dualState(server)
      local conflict = d0.nextLoot and lootFirstRunConflict(g, request.map, d0.nextLoot)
      if conflict then return fail(server, conflict) end
      request.night = nightForEnter(g, request.map, request)
      pick.Room = doorRoom(g, request.map)
      local d = dualState(server)
      if d.nextLoot then
        -- loot <LootName>: the room's reward is that god's boon (RewardLogic reads these).
        local data = type(g.LootData) == "table" and g.LootData[d.nextLoot]
        if type(data) == "table" and data.GodLoot then
          pick.Room.ChosenRewardType, pick.Room.ForceLootName = "Boon", d.nextLoot
        else
          pick.Room.ChosenRewardType, pick.Room.ForceLootName = d.nextLoot, nil
        end
        d.nextLoot = nil
      end
      if d.nextChallenge then
        -- challenge perfectclear: the retail per-room force of a PerfectClear switch
        -- (read by HandleSecretSpawns when the room starts).
        pick.Room.ForcePerfectClearSwitch = true
        d.nextChallenge = nil
      end
      request.phase, request.from, request.door = "leaving", room.Name, pick.ObjectId
      write("dual-enter-status.txt", ("leaving map=%s from=%s door=%d requestTick=%d night=%s"):format(
        request.map, room.Name, pick.ObjectId, request.tick, request.night))
      g.thread(g.LeaveRoom, run, pick)
    elseif request.phase == "leaving" then
      if snapshot.room and snapshot.room.name == request.map then
        if request.nightTraits and NightModule then pcall(NightModule.grantTraits, g, request.nightTraits) end
        finish(server, ("loaded map=%s from=%s door=%d requestTick=%d loadedTick=%d roomId=%d night=%s"):format(
          request.map, request.from, request.door, request.tick, server.tick, snapshot.room.id, tostring(request.night)))
      elseif os.clock() - request.at > 60 then
        fail(server, "room did not load within 60 s")
      end
    end
  end

  local function count(t)
    local n = 0
    for _ in pairs(type(t) == "table" and t or {}) do n = n + 1 end
    return n
  end

  local function num(v)
    if type(v) ~= "number" then return "-" end
    return v == math.floor(v) and ("%d"):format(v) or ("%.1f"):format(v)
  end

  -- The readback compared between a fresh dual start and a dual reset
  -- (docs/dual-instance.md, fingerprint).
  function Server:dualFingerprint(snapshot)
    local g, game = rom.game, self.game
    local run = g.CurrentRun
    local room = type(run) == "table" and run.CurrentRoom or nil
    local encounter = room and type(room.Encounter) == "table" and room.Encounter or nil
    local parts = {}
    local function add(key, value) parts[#parts + 1] = key .. "=" .. tostring(value):gsub("%s", "_") end
    local reload = H2TReload or {}
    add("probe", PROBE_REV)
    add("build", build.commit or "none")
    add("synced", build.synced or "none")
    add("reload", reload.generation or "none")
    add("reloadAt", reload.at or "none")
    add("rebound", (reload.rebound or "") ~= "" and reload.rebound or "none")
    -- Resident state schema id and hot reloads refused for a changed schema (src/reload.lua).
    add("schema", reload.schema or "none")
    add("refused", reload.refused or 0)
    -- D040 screenshot guard (src/hack/shot_guard.lua): armed:<why> | off:<why>.
    add("shotGuard", reload.shotGuard or "none")
    add("room", room and room.Name or "none")
    add("roomId", snapshot and snapshot.room and snapshot.room.id or "none")
    local seats = {}
    for seat in pairs(game.session and game.session.slots or {}) do seats[#seats + 1] = seat end
    table.sort(seats)
    add("seats", #seats)
    for _, seat in ipairs(seats) do
      local ok, bound = pcall(game.SeatHero, game, seat)
      local unit = ok and bound or nil
      add("seat" .. seat, type(unit) == "table" and ("%s/%s/%d"):format(num(unit.Health), num(unit.MaxHealth),
        type(unit.Traits) == "table" and #unit.Traits or 0) or "none")
    end
    add("enemies", count(g.ActiveEnemies))
    local names, list = {}, {}
    for _, enemy in pairs(type(g.ActiveEnemies) == "table" and g.ActiveEnemies or {}) do
      local name = type(enemy) == "table" and tostring(enemy.Name) or "?"
      names[name] = (names[name] or 0) + 1
    end
    for name, n in pairs(names) do list[#list + 1] = name .. ":" .. n end
    table.sort(list)
    add("enemyNames", #list > 0 and table.concat(list, ",") or "none")
    add("requiredKill", count(g.RequiredKillEnemies))
    add("doors", count(g.MapState and g.MapState.OfferedExitDoors))
    add("exitsUnlocked", room and room.ExitsUnlocked == true or false)
    add("encounter", encounter and encounter.Name or "none")
    add("encounterDone", encounter and encounter.Completed == true or false)
    -- Fields rooms: reward cages total/started/done (test package Game:CageProgress).
    local cages = type(game.CageProgress) == "function" and game:CageProgress() or nil
    add("cages", cages and ("%d/%d/%d"):format(cages.total, cages.started, cages.done) or "none")
    -- O ship rooms: the useable ship's wheel the next stage waits for (Game:ShipWheel, D061-1).
    add("wheel", type(game.ShipWheel) == "function" and game:ShipWheel() or "none")
    -- Room-required units outside the encounter (Ephyra's soul pylon): the exits wait for them.
    add("requiredUnits", type(game.RequiredUnits) == "function" and game:RequiredUnits() or "none")
    add("rewards", snapshot and snapshot.room and snapshot.room.rewards and #snapshot.room.rewards or 0)
    add("depth", type(run) == "table" and run.RunDepthCache or "none")
    add("history", type(run) == "table" and type(run.RoomHistory) == "table" and #run.RoomHistory or "none")
    add("money", type(run) == "table" and run.Money or "none")
    add("mapLoads", g.SessionState and g.SessionState.MapLoads or "none")
    local sync = game.roomSync
    add("sync", sync and sync.phase or "none")
    add("syncHolds", sync and sync.holds or 0)
    local hits = self.dualHits
    add("hits", hits and hits.hits or 0)
    add("hurts", hits and hits.hurts or 0)
    add("hitErrors", hits and hits.errors or 0)
    -- Wrappers after a reload: each world_view hook on top of its stock
    -- function (top/hooks), the hit probe's DamageEnemy wrapper on top.
    local wv, top, hooks = game.worldView, 0, 0
    for name, hook in pairs(wv and wv.hooks or {}) do
      hooks = hooks + 1
      if g[name] == hook.wrapper then top = top + 1 end
    end
    add("worldView", ("%d/%d"):format(top, hooks))
    add("hitsTop", hits ~= nil and hits.wrapper ~= nil and g.DamageEnemy == hits.wrapper)
    local ev = game.exitVote
    add("exitVote", ev and ev.phase or "none")
    add("god", count(self.dual and self.dual.god.seats))
    add("resets", self.dual and self.dual.reset.done or 0)
    -- Configurable durations in effect (src/config.lua, refreshed by a reload).
    add("exitVoteSeconds", type(config) == "table" and config.exitVoteSeconds or "default")
    add("roomSyncTimeout", type(config) == "table" and config.roomSyncTimeout or "default")
    add("roomSyncIdleSeconds", type(config) == "table" and config.roomSyncIdleSeconds or "default")
    add("presenceSuspectSeconds", type(config) == "table" and config.presenceSuspectSeconds or "default")
    add("presenceOfflineSeconds", type(config) == "table" and config.presenceOfflineSeconds or "default")
    return "fp " .. table.concat(parts, " ")
  end

  -- Dialogue readback (test-only, D035/D053 waits; D056 takes it into the
  -- snapshot later): retail PlayingTextLines is true while a dialogue plays
  -- (NarrativeLogic.lua:243/302, RoomLogic.lua:743 waits on it), the name is
  -- the textLines.Name passed to PlayTextLines (NarrativeLogic.lua:190).
  -- dual-dialogue.txt: dialogue playing=<true|false> name=<last> since=<tick of the change> count=<started>
  local function dialogue(server)
    local d, g = dualState(server), rom.game
    if type(g.PlayTextLines) == "function" and g.PlayTextLines ~= d.dialogueWrapper then
      local original = g.PlayTextLines
      d.dialogueWrapper = function(source, textLines, ...)
        d.dialogueName = type(textLines) == "table" and tostring(textLines.Name or "?") or "?"
        d.dialogueCount = (d.dialogueCount or 0) + 1
        return original(source, textLines, ...)
      end
      g.PlayTextLines = d.dialogueWrapper
    end
    local playing = g.PlayingTextLines == true
    if playing ~= d.dialoguePlaying or d.dialogueSince == nil then
      d.dialoguePlaying, d.dialogueSince = playing, server.tick
    end
    local line = ("dialogue playing=%s name=%s since=%d count=%d"):format(tostring(playing),
      tostring(d.dialogueName or "none"), d.dialogueSince, d.dialogueCount or 0)
    if line ~= d.dialogueLine then
      d.dialogueLine = line
      write("dual-dialogue.txt", line)
    end
  end

  function Server:step(inputTick)
    local result, err = probeStep(self, inputTick)
    if self.game then
      local d = dualState(self)
      local server = self
      -- The newest state module and checkpoint store (a reload brings new ones).
      d.reset.State, d.reset.store, d.reset.Night, d.reset.Hub = StateModule, checkpointStore, NightModule, HubModule
      -- Seat heroes in checkpoint files are keyed by seat (roster slots are session objects).
      if checkpointStore and not checkpointStore.slots then
        checkpointStore.slots = function() return server.game and server.game.session and server.game.session.slots or {} end
      end
      -- reset's retail hooks go through the authority's hook registry (src/hack/hooks.lua, owner test.reset).
      if Hooks and type(server.game.Hooks) == "function" then
        local okInstall, why = pcall(ResetModule.install, d.reset, rom.game, function() return server.game end,
          { Hooks = Hooks, reg = server.game:Hooks() })
        if not okInstall then d.reset.error = tostring(why) end
      end
      local ok, failure = pcall(readControl, self)
      if not ok then write("dual-enter-status.txt", "failed reason=" .. tostring(failure):gsub("%c", " "):sub(1, 160)) end
      ok, failure = pcall(stateChannel, self)
      if not ok then write("dual-state-error.txt", tostring(failure):gsub("%c", " "):sub(1, 300)) end
      if d.request and result and result.actors then
        ok, failure = pcall(advance, self, result.actors)
        if not ok and d.request then fail(self, tostring(failure):gsub("%c", " "):sub(1, 160)) end
      end
      local snapshot = result and result.actors
      local reset = d.reset.request
      if reset and not reset.reported then
        ok, failure = pcall(ResetModule.update, d.reset, rom.game, self.game, snapshot, self.clock())
        if not ok then reset.finished, reset.stage, reset.reason = true, "failed", tostring(failure) end
        if reset.finished then reset.reported = true end
        write("dual-reset-status.txt", ResetModule.line(d.reset))
      end
      pcall(God.update, d.god, rom.game, self.game)
      pcall(dialogue, self)
      local now = os.clock()
      if now >= d.nextStatus then
        d.nextStatus = now + 0.5
        pcall(function() write("dual-god-status.txt", God.line(d.god, rom.game, self.game)) end)
        local fpOk, line = pcall(self.dualFingerprint, self, snapshot)
        write("dual-fingerprint.txt", fpOk and line or ("fp error=" .. tostring(line):gsub("%s", "_"):sub(1, 160)))
        if not reset then write("dual-reset-status.txt", ResetModule.line(d.reset)) end
      end
    end
    return result, err
  end
end

-- Hit attribution for `h2t.ps1 bots` (test-only, docs/bots.md): the stock
-- DamageEnemy wrapped by dual_hits.lua; one `hit` line per damaging call in
-- dual-hits.tsv (socket.gettime clock), totals in dual-hits-state.txt.
-- The state lives on the server object (server.dualHits) across dual reload.
do
  local root = (os.getenv("USERPROFILE") or ".") .. "\\Hades2Together\\"
  local Hits = import("dual_hits.lua")
  local hitsStep = Server.step

  local function append(line)
    local file = io.open(root .. "dual-hits.tsv", "a")
    if file then file:write(line, "\n"); file:close() end
  end

  function Server:step(inputTick)
    local result, err = hitsStep(self, inputTick)
    if self.game then
      local server = self
      local hits = self.dualHits
      if not hits then hits = Hits.new(); self.dualHits = hits end
      pcall(Hits.install, hits, rom.game, function() return server.game end, function() return server.clock() end, append)
      pcall(Hits.installText, hits, rom.game, function() return server.game end, function() return server.clock() end, append)
      local now = os.clock()
      if now >= (self.dualHitsNext or 0) then
        self.dualHitsNext = now + 0.5
        local file = io.open(root .. "dual-hits-state.txt", "w")
        if file then file:write(Hits.line(hits, self.game), "\n"); file:close() end
      end
    end
    return result, err
  end
end
-- Attack direction readback (test-only, docs/bots.md, D044): stock UseMouse
-- and the product aim line in dual-aim-state.txt. Nothing is set here.
do
  local root = (os.getenv("USERPROFILE") or ".") .. "\\Hades2Together\\"
  local Aim = import("dual_aim.lua")
  local aimStep = Server.step
  local aim = Aim.new()

  function Server:step(inputTick)
    local result, err = aimStep(self, inputTick)
    local game = self.game
    pcall(Aim.step, aim, rom.game, root, os.clock(),
      { modeLine = "aimMode=d137_phi" })
    return result, err
  end
end
-- Window language (test-only, D065, docs/trio.md): stock SetLanguage / readback
-- through lang-set.txt / lang-status.txt (dual_lang.lua).
do
  local root = (os.getenv("USERPROFILE") or ".") .. "\\Hades2Together\\"
  local Lang = import("dual_lang.lua")
  local okText, Text = pcall(import, "ui/text.lua")
  local langStep = Server.step
  local lang = Lang.new()

  function Server:step(inputTick)
    local result, err = langStep(self, inputTick)
    pcall(Lang.step, lang, rom.game, root, os.clock(), okText and Text or nil)
    return result, err
  end
end
-- Seat context probe (test-only, docs/research/seat-context.md): dual_seatctx.lua
-- switches CurrentRun.Hero at the retail dispatch/resume boundaries.
-- Commands: dual-seatctx.txt (one per line, see the module); results appended
-- to dual-seatctx-status.txt, events to dual-seatctx.tsv, counters every
-- 0.5 s in dual-seatctx-state.txt. State lives on the server object.
do
  local root = (os.getenv("USERPROFILE") or ".") .. "\\Hades2Together\\"
  local SeatCtx = import("dual_seatctx.lua")
  local ctxStep = Server.step

  local function append(name, line)
    local file = io.open(root .. name, "a")
    if file then file:write(line, "\n"); file:close() end
  end

  local function bound(game)
    local out = {}
    local host = game:StockSeat()
    for seat in pairs(game.session and game.session.slots or {}) do
      if seat ~= host and type(game.BoundGuestUnit) == "function" then
        local ok, unit = pcall(game.BoundGuestUnit, game, seat)
        if ok and type(unit) == "table" then out[seat] = unit end
      end
    end
    return out, host
  end

  function Server:step(inputTick)
    local result, err = ctxStep(self, inputTick)
    if self.game then
      local s = self.dualSeatCtx
      if not s then
        s = SeatCtx.new()
        -- The product seat context (src/hack/seat_context.lua) supersedes the
        -- probe's own switch when the plugin has it.
        if type(self.game.SeatContext) == "function" then s.product = self.game:SeatContext() end
        self.dualSeatCtx = s
      end
      local server = self
      local g = rom.game
      pcall(SeatCtx.install, s, g, function() return server.clock() end, function(line) append("dual-seatctx.tsv", line) end)
      local guests, host = bound(self.game)
      local ok, failure = pcall(s.module.refresh, s, g, host, guests)
      if not ok then s.last = "refresh: " .. tostring(failure) end
      if self.dualHits and not self.dualHits.onBranch then
        self.dualHits.onBranch = function(branch, victim, args) s.module.onBranch(s, g, branch, victim, args) end
      end
      local file = io.open(root .. "dual-seatctx.txt", "rb")
      if file then
        local text = file:read("*a") or ""
        file:close()
        os.remove(root .. "dual-seatctx.txt")
        for line in text:gmatch("[^\r\n]+") do
          local cmdOk, out = pcall(s.module.command, s, g, self.game, line)
          append("dual-seatctx-status.txt", ("%d\t%s\t%s"):format(self.tick or 0, line,
            tostring(cmdOk and out or ("error " .. tostring(out))):gsub("%c", " ")))
        end
      end
      local now = os.clock()
      if now >= (s.nextState or 0) then
        s.nextState = now + 0.5
        local f = io.open(root .. "dual-seatctx-state.txt", "w")
        if f then f:write(s.module.line(s), "\n"); f:close() end
      end
    end
    return result, err
  end
end
-- Network test switch, server side (test-only, audit B #3; `trio net <seat>
-- pause <s>`). In trio each guest sits behind tools/dual/latency.py, whose
-- buffer is unbounded: a guest that stops reading never pushes back on the
-- server. So the pause also writes <USERPROFILE>\Hades2Together\net-stall.txt
-- here:  <id> <seat> <seconds>
-- and for that long nothing is flushed to the seat's connection (as when the
-- kernel send buffer is full); reads go on. net-stall-state.txt (each step):
-- the stall and the connection's pending/peak/replaced bytes.
do
  local root = (os.getenv("USERPROFILE") or ".") .. "\\Hades2Together\\"
  local stallStep = Server.step
  local function noFlush() end

  local function peerOf(server, seat)
    for _, peer in ipairs(server.peers) do
      if peer.playerId == seat and not peer.watch then return peer end
    end
  end

  function Server:step(inputTick)
    local now = self.clock()
    local stall = self.netStall
    if not stall then stall = { stalls = 0 }; self.netStall = stall end
    if now >= (stall.nextRead or 0) then
      stall.nextRead = now + 0.1
      local file = io.open(root .. "net-stall.txt", "r")
      local line = file and file:read("*l") or ""
      if file then file:close() end
      local id, seat, seconds = line:match("^(%d+) (%d+) ([%d%.]+)$")
      if id and id ~= stall.id then
        stall.id, stall.seat, stall.untilAt, stall.startedAt, stall.endedAt = id, tonumber(seat), now + tonumber(seconds), now, nil
        stall.stalls, stall.peakPending, stall.closedDuring = stall.stalls + 1, 0, nil
        local peer = peerOf(self, stall.seat)
        stall.conn, stall.replacedAtStart = peer and peer.conn, peer and peer.stream.replaced or 0
      end
    end
    local active = stall.untilAt and now < stall.untilAt
    local peer = stall.seat and peerOf(self, stall.seat)
    if active and peer then
      peer.stream.flush = noFlush
    elseif peer and rawget(peer.stream, "flush") == noFlush then
      peer.stream.flush = nil
      stall.endedAt = now
    end
    local result, err = stallStep(self, inputTick)
    peer = stall.seat and peerOf(self, stall.seat)
    if active then
      if not peer or peer.conn ~= stall.conn then stall.closedDuring = true end
      if peer and peer.stream.pending then stall.peakPending = math.max(stall.peakPending, peer.stream:pending()) end
    end
    local stream = peer and peer.stream or {}
    local file = io.open(root .. "net-stall-state.txt", "w")
    if file then
      file:write(("id=%s seat=%s stalls=%d active=%s startedAt=%s untilAt=%s endedAt=%s conn=%s connNow=%s closedDuring=%s peakPending=%d pending=%s replacedAtStart=%s replaced=%s tick=%s now=%.6f\n"):format(
        tostring(stall.id), tostring(stall.seat), stall.stalls, tostring(active == true),
        stall.startedAt and ("%.6f"):format(stall.startedAt) or "none", stall.untilAt and ("%.6f"):format(stall.untilAt) or "none",
        stall.endedAt and ("%.6f"):format(stall.endedAt) or "none", tostring(stall.conn), tostring(peer and peer.conn),
        tostring(stall.closedDuring == true), stall.peakPending or 0, tostring(stream.pending and stream:pending()),
        tostring(stall.replacedAtStart), tostring(stream.replaced), tostring(self.tick), now))
      file:close()
    end
    return result, err
  end
end
-- D111/M5.2 headless authority heartbeat fallback: when H4 skips Present,
-- H2T-DualProbe's add_always_draw_imgui callback does not tick, so Server:step
-- (driven by H3 App::Update) keeps dual-heartbeat.txt fresh every 0.5 s.
do
  local root = (os.getenv("USERPROFILE") or ".") .. "\\Hades2Together\\"
  local prevStep = Server.step
  local hbFrames, hbNext = 0, 0

  local function isHeadlessNullRender()
    local data = type(rom) == "table" and rom.data or nil
    if type(data) == "table" and type(data.h2t_headless_status) == "function" then
      local ok, st = pcall(data.h2t_headless_status)
      if ok and type(st) == "table" and (st.nullRender == true or st.appUpdatePump == true) then
        return true
      end
    end
    return type(H2TReload) == "table" and H2TReload.pumpMode == "app_update"
  end

  local function roomNameOf()
    local g = type(rom) == "table" and rom.game or nil
    if type(g) ~= "table" then return "none" end
    local hub = g.CurrentHubRoom
    if type(hub) == "table" and hub.Name then return hub.Name end
    local run = g.CurrentRun
    local room = type(run) == "table" and run.CurrentRoom
    return type(room) == "table" and room.Name or "none"
  end

  function Server:step(inputTick)
    local result, err = prevStep(self, inputTick)
    if isHeadlessNullRender() then
      hbFrames = hbFrames + 1
      local now = os.clock()
      if now >= hbNext then
        hbNext = now + 0.5
        local g = type(rom) == "table" and rom.game or nil
        local hasWorld, world = pcall(function() return g and g._worldTime end)
        if not hasWorld then world = nil end
        local ok, room = pcall(roomNameOf)
        local line = ("frames=%d worldTime=%s room=%s utc=%d\n"):format(
          hbFrames,
          type(world) == "number" and ("%.3f"):format(world) or "none",
          ok and room or "error",
          os.time()
        )
        local f = io.open(root .. "dual-heartbeat.txt", "w")
        if f then f:write(line); f:close() end
      end
    end
    return result, err
  end
end
-- END tools/dual/authority-probe.lua
