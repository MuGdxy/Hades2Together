
-- BEGIN tools/dual/guest-probe.lua (test-only; inserted by tools/dual/prepare.ps1
-- into the guest's staged copy of client/play.lua, never into src/).
-- `h2t.ps1 dual input|rtt` writes one command line to
-- <USERPROFILE>\Hades2Together\dual-input.txt:
--   <id> input <moveX> <moveY> <seconds>   hold this move, then release
--   <id> rtt <count>                       timed right/left steps from rest
--   <id> stop                              release now
--   <id> reset                             dual reset: release, then zero the
--                                          view and own seat counters
-- While a command is active, Game:ReadLocalInput on this instance returns the
-- commanded sample instead of the local controls; the stock Play:step sends it.
-- Timing (socket.gettime, the same wall clock as the authority probe):
--   t0 = the step whose ReadLocalInput first returns the new nonzero sample
--   t1 = start of the first later step whose polled snapshot shows this seat's
--        x/y different from the position before t0.
do
  local DualProbe = {}
  local root = (os.getenv("USERPROFILE") or ".") .. "\\Hades2Together\\"
  local stockStep = Play.step
  local zero = { moveX = 0, moveY = 0, buttons = 0 }
  local okBuild, build = pcall(import, "dual_build.lua")
  if not okBuild or type(build) ~= "table" then build = {} end
  -- Bumped when the probe's status format changes (dual reload readback).
  local PROBE_REV = 2 -- 2: schema/refused (src/reload.lua resident state schema)

  -- dual reset: the counters a fresh start begins with. The buffered stream,
  -- puppets and alignment stay (the room change already replaced them); the
  -- gate's counters are compared as deltas by dual.ps1.
  local function clearCounters(play)
    local view = play.view
    if view then
      view.received, view.played, view.eventCounts, view.deviation = 0, 0, {}, { samples = 0 }
      view.dropped, view.presentCalls, view.presentCovered, view.fallbackClips = {}, { derived = 0, fallback = 0 }, 0, {}
    end
    if play.own then Own.resetStats(play.own, play.own.run) end
  end

  local function append(name, line)
    local file = io.open(root .. name, "a")
    if file then file:write(line, "\n"); file:close() end
  end

  -- The seat's hero entity in the newest snap2 (x, y of the authority).
  local function seatHero(play)
    local snaps = play.view and play.view.snaps or {}
    local snapshot = snaps[#snaps]
    for _, ent in ipairs(snapshot and snapshot.ents or {}) do
      if ent.c == "hero" and ent.s == play.seat and type(ent.x) == "number" and type(ent.y) == "number" then
        return ent, snapshot.tick
      end
    end
  end

  local function readCommand(probe, now)
    if now < (probe.nextRead or 0) then return end
    probe.nextRead = now + 0.1
    local file = io.open(root .. "dual-input.txt", "r")
    if not file then return end
    local line = file:read("*l") or ""
    file:close()
    local words = {}
    for word in line:gmatch("%S+") do words[#words + 1] = word end
    local id = tonumber(words[1])
    if not id or id == probe.commandId then return end
    probe.commandId = id
    local verb = words[2]
    if verb == "input" then
      local x, y, seconds = tonumber(words[3]), tonumber(words[4]), tonumber(words[5]) or 0.5
      -- Optional Attack2 (staff swing, the only guest button besides Attack1).
      local buttons = words[6] == "Attack2" and 2 or words[6] == "Attack1" and 1 or 0
      if x and y and math.abs(x) <= 1 and math.abs(y) <= 1 then
        probe.mode = { kind = "input", sample = { moveX = x, moveY = y, buttons = buttons }, untilAt = now + seconds }
        append("dual-probe.tsv", ("command\t%.0f\tinput\t%s\t%s\t%.3f\t%.6f"):format(id, x, y, seconds, now))
      end
    elseif verb == "rtt" then
      local count = math.floor(tonumber(words[3]) or 0)
      if count > 0 then
        probe.mode = { kind = "rtt", count = count, done = 0, failed = 0, phase = "rest", restSince = now }
        append("dual-probe.tsv", ("command\t%.0f\trtt\t%d\t%.6f"):format(id, count, now))
      end
    elseif verb == "stop" then
      probe.mode = nil
    elseif verb == "reset" then
      if probe.mode then probe.release = true end
      probe.mode, probe.lastRtt, probe.resetPending = nil, nil, id
    end
  end

  -- The sample this step should report, or nil for the local controls.
  local function desired(probe, play, now)
    local mode = probe.mode
    if not mode then return nil end
    if mode.kind == "input" then
      if now >= mode.untilAt then probe.mode = nil; probe.release = true; return zero end
      return mode.sample
    end
    local hero = seatHero(play)
    if mode.phase == "rest" then
      -- Wait for a stable position: unchanged for 0.4 s of snapshots.
      if hero and (not mode.restX or hero.x ~= mode.restX or hero.y ~= mode.restY) then
        mode.restX, mode.restY, mode.restSince = hero.x, hero.y, now
      end
      if hero and now - mode.restSince >= 0.4 then
        mode.phase, mode.direction = "arm", (mode.done + mode.failed) % 2 == 0 and 1 or -1
        mode.baseX, mode.baseY = hero.x, hero.y
        return { moveX = mode.direction, moveY = 0, buttons = 0 }
      end
      return zero
    end
    if mode.phase == "hold" then
      if now >= mode.releaseAt then
        mode.phase, mode.restX, mode.restSince = "rest", nil, now
        if mode.done + mode.failed >= mode.count then
          probe.mode = nil
          append("dual-probe.tsv", ("rttdone\t%.0f\t%d\t%d\t%.6f"):format(probe.commandId, mode.done, mode.failed, now))
        end
        return zero
      end
    end
    return { moveX = mode.direction, moveY = 0, buttons = 0 }
  end

  function Play:step(game, menuOpen)
    local now = self.socket.gettime()
    local probe = self.dualProbe
    if not probe then probe = {}; self.dualProbe = probe end
    readCommand(probe, now)
    local sample = self.connection == "joined" and desired(probe, self, now) or nil
    if probe.release then probe.release = nil; sample = sample or zero end
    local readAt
    if sample and game then
      game.ReadLocalInput = function() readAt = self.socket.gettime(); return sample end
    end
    local ok, err = pcall(stockStep, self, game, menuOpen)
    if game then game.ReadLocalInput = nil end
    if not ok then error(err, 0) end
    if probe.resetPending then
      clearCounters(self)
      probe.resetId, probe.resetPending = probe.resetPending, nil
    end
    local mode = probe.mode
    if mode and mode.kind == "rtt" and self.seat then
      if mode.phase == "arm" and readAt then
        mode.phase, mode.t0, mode.seq = "wait", readAt, self.sentSeq
      elseif mode.phase == "wait" then
        local hero, tick = seatHero(self)
        if hero and (hero.x ~= mode.baseX or hero.y ~= mode.baseY) then
          mode.done = mode.done + 1
          mode.phase, mode.releaseAt = "hold", now + 0.25
          probe.lastRtt = (now - mode.t0) * 1000
          append("dual-probe.tsv", ("sample\t%.0f\t%d\t%d\t%.6f\t%.6f\t%.3f\t%d\t%d\t%.1f\t%.1f\t%.1f\t%.1f"):format(
            probe.commandId, mode.done, self.seat, mode.t0, now, probe.lastRtt, mode.seq, tick or -1,
            mode.baseX, mode.baseY, hero.x, hero.y))
        elseif now - mode.t0 > 3 then
          mode.failed = mode.failed + 1
          mode.phase, mode.releaseAt = "hold", now
          append("dual-probe.tsv", ("timeout\t%.0f\t%d\t%.6f"):format(probe.commandId, mode.seq, mode.t0))
        end
      end
    end
    if now >= (probe.nextState or 0) then
      probe.nextState = now + 0.25
      local hero = seatHero(self)
      local file = io.open(root .. "dual-probe-state.txt", "w")
      if file then
        -- Local stock fires of the own seat's hero (read only; the stock
        -- OnWeaponFired handler counts them, CombatLogic.lua:3196) and the
        -- own seat pad receipts, for h2t.ps1 bots (docs/bots.md).
        local fired, run = 0, type(rom) == "table" and rom.game and rom.game.CurrentRun
        local record = type(run) == "table" and run.WeaponsFiredRecord
        for _, count in pairs(type(record) == "table" and record or {}) do
          if type(count) == "number" then fired = fired + count end
        end
        local own = self.own or {}
        local reload = H2TReload or {}
        -- Gate wrappers after a reload: how many sit on top of their stock name.
        local gate, gateTop, gateTotal = reload.gate, 0, 0
        -- The gate's registry (hack/hooks.lua): one dispatcher per hooked name.
        local chains = type(gate) == "table" and type(gate.hooks) == "table" and gate.hooks.chains or {}
        for name, chain in pairs(chains) do
          gateTotal = gateTotal + 1
          if rom.game[name] == chain.dispatcher then gateTop = gateTop + 1 end
        end
        file:write(("connection=%s seat=%s sentSeq=%s lastRttMs=%s command=%s active=%s x=%s y=%s utc=%.3f fired=%d padSeq=%s padApplied=%s ownRun=%s probe=%d build=%s reload=%s reloadAt=%s rebound=%s reset=%s gateTop=%d/%d schema=%s refused=%s shotGuard=%s\n"):format(
          tostring(self.connection), tostring(self.seat), tostring(self.sentSeq),
          probe.lastRtt and ("%.1f"):format(probe.lastRtt) or "none", tostring(probe.commandId),
          probe.mode and probe.mode.kind or "none", hero and ("%.1f"):format(hero.x) or "none",
          hero and ("%.1f"):format(hero.y) or "none", now, fired, tostring(own.padSeq or "none"),
          tostring(own.padApplied or "none"), tostring(own.commandId or "none"), PROBE_REV, tostring(build.commit or "none"),
          tostring(reload.generation or "none"), tostring(reload.at or "none"),
          (reload.rebound or "") ~= "" and reload.rebound or "none", tostring(probe.resetId or "none"), gateTop, gateTotal,
          tostring(reload.schema or "none"), tostring(reload.refused or 0), tostring(reload.shotGuard or "none")))
        file:close()
      end
    end
  end
end

-- Room-entry barrier test switch (D036). `h2t.ps1 dual ready <mode>` writes
-- <USERPROFILE>\Hades2Together\dual-ready-mode.txt:
--   normal           stock behaviour (also when the file is absent)
--   delay <seconds>  send each roomReady that many seconds after it is first due
--   drop             never send roomReady (the authority's timeout path)
-- dual-ready.tsv gets due/sent/dropped <inst> <socket.gettime> <mode>;
-- dual-ready-state.txt the latest instance.
do
  local root = (os.getenv("USERPROFILE") or ".") .. "\\Hades2Together\\"
  local stockSend = Connection.sendRoomReady
  local due, dropped = {}, {}

  local function append(line)
    local file = io.open(root .. "dual-ready.tsv", "a")
    if file then file:write(line, "\n"); file:close() end
  end

  local function mode()
    local file = io.open(root .. "dual-ready-mode.txt", "r")
    local text = file and file:read("*l") or "normal"
    if file then file:close() end
    local seconds = tonumber(text:match("^delay ([%d%.]+)$") or "")
    if seconds then return { kind = "delay", seconds = seconds, text = "delay:" .. seconds } end
    if text:match("^drop") then return { kind = "drop", text = "drop" } end
    return { kind = "normal", text = "normal" }
  end

  local function state(inst, line)
    local file = io.open(root .. "dual-ready-state.txt", "w")
    if file then file:write(("inst=%d %s\n"):format(inst, line)); file:close() end
  end

  function Connection.sendRoomReady(client, inst)
    local now = client.socket.gettime()
    local m = mode()
    if not due[inst] then
      due[inst] = now
      append(("due\t%d\t%.6f\t%s"):format(inst, now, m.text))
      state(inst, ("dueAt=%.6f mode=%s sentAt=none"):format(now, m.text))
    end
    if m.kind == "drop" then
      if not dropped[inst] then
        dropped[inst] = true
        append(("dropped\t%d\t%.6f\t%s"):format(inst, now, m.text))
        state(inst, ("dueAt=%.6f mode=%s sentAt=dropped"):format(due[inst], m.text))
      end
      return nil, "dropped by the test switch"
    end
    if m.kind == "delay" and now - due[inst] < m.seconds then return nil, "delayed by the test switch" end
    local ok, err = stockSend(client, inst)
    if ok then
      append(("sent\t%d\t%.6f\t%s"):format(inst, now, m.text))
      state(inst, ("dueAt=%.6f mode=%s sentAt=%.6f"):format(due[inst], m.text, now))
    end
    return ok, err
  end

  -- The seat alignment after a release (view.lua sets alignedInst in its
  -- frame update; this step runs at 20 Hz, so the time is at most 50 ms late).
  local readyStep = Play.step
  function Play:step(game, menuOpen)
    readyStep(self, game, menuOpen)
    local view = self.view
    if view and view.alignedInst and view.alignedInst ~= self.dualAlignedInst then
      self.dualAlignedInst = view.alignedInst
      append(("aligned\t%d\t%.6f\t%s"):format(view.alignedInst, self.socket.gettime(), tostring(view.alignedTick)))
    end
  end
end
-- Exit vote CLI for this guest seat (D039, D037). `h2t.ps1 exit start|confirm|cancel
-- <guest seat> [door]` writes <USERPROFILE>\Hades2Together\exit-vote.txt:
--   <id> <start|confirm|cancel> [door]
-- The step calls Client:exitVote, the same function as the prompt buttons and
-- the refused local door use, and writes exit-vote-reply.txt:
--   <id> ok|err seat=<n> op=<op> door=<id|none> at=<socket.gettime> [reason=...]
do
  local root = (os.getenv("USERPROFILE") or ".") .. "\\Hades2Together\\"
  local exitStep = Play.step
  function Play:step(game, menuOpen)
    exitStep(self, game, menuOpen)
    local now = self.socket.gettime()
    if now < (self.dualExitNext or 0) then return end
    self.dualExitNext = now + 0.1
    local file = io.open(root .. "exit-vote.txt", "r")
    if not file then return end
    local line = file:read("*l") or ""
    file:close()
    local id, op, door = line:match("^(%d+) (%a+) ?(%d*)$")
    if not id or id == self.dualExitId then return end
    self.dualExitId = id
    local ok, reason
    if self.connection ~= "joined" or not self.client then
      ok, reason = nil, "seat not connected"
    else
      ok, reason = self.client:exitVote(op, tonumber(door))
    end
    local out = io.open(root .. "exit-vote-reply.txt", "w")
    if out then
      out:write(("%s %s seat=%s op=%s door=%s at=%.6f%s\n"):format(id, ok and "ok" or "err", tostring(self.seat), op,
        door ~= "" and door or "none", now, ok and "" or (" reason=" .. tostring(reason):gsub("%s", "_"))))
      out:close()
    end
  end
end
-- The Crossroads sync check injection (test-only, D069-3, docs/research/hub-local.md
-- §3.1): `trio hub corrupt <seat> <path> <value>` writes hub-test.txt:
--   <id> corrupt <GameState path a.b> <value: number | true | false | nil>
--   <id> get <GameState path a.b>   (reads it: reply value=...)
-- The step writes the value into this guest's local GameState (in memory) and
-- hub-test-reply.txt: <id> ok|err path=... before=... after=...
do
  local root = (os.getenv("USERPROFILE") or ".") .. "\\Hades2Together\\"
  local hubStep = Play.step
  function Play:step(game, menuOpen)
    hubStep(self, game, menuOpen)
    local now = self.socket.gettime()
    if now < (self.dualHubNext or 0) then return end
    self.dualHubNext = now + 0.1
    local file = io.open(root .. "hub-test.txt", "r")
    if not file then return end
    local line = file:read("*l") or ""
    file:close()
    local id = line:match("^(%d+) ")
    if not id or id == self.dualHubId then return end
    self.dualHubId = id
    local g = rom.game
    local function reply(text)
      local out = io.open(root .. "hub-test-reply.txt", "w")
      if out then out:write(id .. " " .. text .. "\n"); out:close() end
    end
    -- <id> teleport <x> <y>: this guest's local hero (local mode: its own position is local, D068/D040 exception).
    -- D100: uses the three-stage TeleportAction (disappear -> direct coordinate -> appear) and marks hub presence tp.
    local tx, ty = line:match("^%d+ teleport (%-?[%d%.]+) (%-?[%d%.]+)$")
    if tx then
      local hero = g.CurrentRun and g.CurrentRun.Hero
      if not hero or not hero.ObjectId then return reply("err no local hero") end
      local okMod, TeleportAction = pcall(import, "hack/teleport_action.lua")
      local ok, err
      if okMod and type(TeleportAction) == "table" and type(TeleportAction.run) == "function" then
        ok, err = TeleportAction.run(g, hero.ObjectId, { OffsetX = tonumber(tx), OffsetY = tonumber(ty) })
      else
        ok, err = pcall(g.Teleport, { Id = hero.ObjectId, OffsetX = tonumber(tx), OffsetY = tonumber(ty) })
      end
      if ok and self.view and self.view.hub then
        local okHub, HubLocal = pcall(import, "client/hub_local.lua")
        if okHub and type(HubLocal) == "table" and type(HubLocal.markTeleport) == "function" then
          HubLocal.markTeleport(self.view.hub)
        end
      end
      local p = g.GetLocation({ Id = hero.ObjectId })
      return reply((ok and "ok" or ("err " .. tostring(err))) .. (" x=%s y=%s"):format(tostring(p and p.X), tostring(p and p.Y)))
    end
    -- <id> walk <dx> <dy>: walks this guest's local hero smoothly by (dx, dy) via stock MoveHeroToRoomPosition
    -- so peers in Crossroads local mode observe genuine walking (MelinoeRun -> MelinoeIdle).
    local wx, wy = line:match("^%d+ walk (%-?[%d%.]+) (%-?[%d%.]+)$")
    if wx then
      local hero = g.CurrentRun and g.CurrentRun.Hero
      if not hero or not hero.ObjectId then return reply("err no local hero") end
      local p = g.GetLocation({ Id = hero.ObjectId })
      if not p or type(p.X) ~= "number" or type(p.Y) ~= "number" then return reply("err no location") end
      local tx, ty = p.X + tonumber(wx), p.Y + tonumber(wy)
      local targetId = g.SpawnObstacle({ Name = "InvisibleTarget", Group = "Standing", DestinationId = hero.ObjectId, OffsetX = tonumber(wx), OffsetY = tonumber(wy) })
      if type(targetId) ~= "number" or targetId <= 0 then return reply("err spawn target") end
      local ok, err
      if type(g.thread) == "function" then
        ok, err = pcall(g.thread, function()
          if type(g.GetUnitDataValue) == "function" and type(g.SetUnitProperty) == "function" then
            local okSp, sp = pcall(g.GetUnitDataValue, { Id = hero.ObjectId, Property = "Speed" })
            if not okSp or type(sp) ~= "number" or sp < 100 then
              pcall(g.SetUnitProperty, { Property = "Speed", Value = 540, DestinationId = hero.ObjectId })
            end
          end
          if type(g.MoveHeroToRoomPosition) == "function" then
            pcall(g.MoveHeroToRoomPosition, {
              DestinationId = targetId,
              DisableCollision = true,
              UseDefaultSpeed = true,
              SkipInputBlock = true,
              ContinueToGoal = true,
              SuccessDistance = 24,
              Timeout = 3.5,
            })
          else
            pcall(g.Move, { Id = hero.ObjectId, DestinationId = targetId, SuccessDistance = 24, ContinueToGoal = true })
            if type(g.wait) == "function" then pcall(g.wait, 2.5) end
          end
          if type(g.Destroy) == "function" and (type(g.IdExists) ~= "function" or g.IdExists({ Id = targetId }) == true) then
            pcall(g.Destroy, { Id = targetId })
          end
        end)
      else
        ok, err = pcall(g.Move, { Id = hero.ObjectId, DestinationId = targetId, SuccessDistance = 24, ContinueToGoal = true })
      end
      return reply((ok and "ok" or ("err " .. tostring(err))) .. (" from=%.1f,%.1f to=%.1f,%.1f"):format(p.X, p.Y, tx, ty))
    end
    -- <id> goto escape: this guest's local hero to the departure door (Teleport to it).
    -- <id> depart: the same, then the door's own use as a Use press runs it
    -- (OnUsedFunctionName UseEscapeDoor; the guest gate turns it into the
    -- departure request in local mode, H6).
    local verb = line:match("^%d+ (goto) escape$") or line:match("^%d+ (depart)$")
    if verb then
      local hero = g.CurrentRun and g.CurrentRun.Hero
      local doorId, door
      for objId, obj in pairs(g.MapState and g.MapState.ActiveObstacles or {}) do
        if obj.OnUsedFunctionName == "UseEscapeDoor" then doorId, door = objId, obj end
      end
      if not door then return reply("err no departure door on this map") end
      if not hero or not hero.ObjectId then return reply("err no local hero") end
      local ok, err = pcall(g.Teleport, { Id = hero.ObjectId, DestinationId = doorId })
      if not ok then return reply("err teleport " .. tostring(err)) end
      if verb == "goto" then return reply("ok door=" .. tostring(doorId)) end
      local used, why = pcall(g.thread, g[door.OnUsedFunctionName], door, door.OnUsedFunctionArgs or {})
      return reply((used and "ok" or ("err " .. tostring(why))) .. " door=" .. tostring(doorId))
    end
    -- <id> use <objectId>: this guest's local hero next to that map object, then
    -- its own use as a Use press runs it (OnUsedFunctionName with its args and
    -- the hero; the guest gate decides what a local use becomes, H5).
    local useId = tonumber(line:match("^%d+ use (%d+)$") or "")
    if useId then
      local obj = g.MapState and g.MapState.ActiveObstacles and g.MapState.ActiveObstacles[useId]
      -- A garden plot is its GameState.GardenPlots entry once set up (SetupGardenPlot).
      local plots = g.GameState and g.GameState.GardenPlots
      if (type(obj) ~= "table" or not obj.OnUsedFunctionName) and type(plots) == "table" and type(plots[useId]) == "table"
        and plots[useId].OnUsedFunctionName then obj = plots[useId] end
      local hero = g.CurrentRun and g.CurrentRun.Hero
      if type(obj) ~= "table" or not obj.OnUsedFunctionName then
        local n = 0
        for _ in pairs(g.MapState and g.MapState.ActiveObstacles or {}) do n = n + 1 end
        local p = type(plots) == "table" and plots[useId]
        local fields = {}
        for k, v in pairs(type(p) == "table" and p or {}) do fields[#fields + 1] = tostring(k) .. "=" .. tostring(v) end
        table.sort(fields)
        return reply(("err no usable object %d map=%s activeObstacles=%d garden=%s plot=%s"):format(useId,
          tostring(type(g.CurrentHubRoom) == "table" and g.CurrentHubRoom.Name), n,
          tostring(g.GameState and g.GameState.WorldUpgrades and g.GameState.WorldUpgrades.WorldUpgradeGarden),
          #fields > 0 and table.concat(fields, ","):sub(1, 300) or "none"))
      end
      if not hero or not hero.ObjectId then return reply("err no local hero") end
      pcall(g.Teleport, { Id = hero.ObjectId, DestinationId = useId })
      local fn = g[obj.OnUsedFunctionName]
      if type(fn) ~= "function" then return reply("err no function " .. tostring(obj.OnUsedFunctionName)) end
      local ok, why = pcall(g.thread, fn, obj, obj.OnUsedFunctionArgs or {}, hero)
      return reply((ok and "ok" or ("err " .. tostring(why))) .. " use=" .. useId .. " fn=" .. obj.OnUsedFunctionName)
    end
    -- <id> plant <plotId> <seed>: the seed chosen on the planting screen for that
    -- plot, as the screen's button calls it (retail GardenPlantSeed(screen,
    -- button); the guest gate turns it into a plant claim, H5).
    local plantId, seed = line:match("^%d+ plant (%d+) ([%w_]+)$")
    if plantId then
      plantId = tonumber(plantId)
      local plots = g.GameState and g.GameState.GardenPlots
      local plot = (g.MapState and g.MapState.ActiveObstacles and g.MapState.ActiveObstacles[plantId]) or (type(plots) == "table" and plots[plantId])
      local data = g.ResourceData and g.ResourceData[seed]
      if type(plot) ~= "table" or type(data) ~= "table" then return reply("err no plot or seed") end
      local ok, why = pcall(g.GardenPlantSeed, { Args = { PlantTarget = plot } }, { ResourceData = data }, {})
      return reply((ok and "ok" or ("err " .. tostring(why))) .. " plant=" .. plantId .. " seed=" .. seed)
    end
    -- <id> tick <GardenTimeTick|CookTimeTick|MailboxTimeTick> <n>: the call a hub event's
    -- line function makes when time passes (HubPresentation.lua:1279 TimePassesPresentation),
    -- through the guest gate (a time claim in local mode).
    local tickFn, tickN = line:match("^%d+ tick (%a+TimeTick) (%d+)$")
    if tickFn then
      if type(g[tickFn]) ~= "function" then return reply("err no " .. tickFn) end
      local ok, why = pcall(g.thread, g[tickFn], { Ticks = tonumber(tickN), UpdatePlotPresentation = true, UpdatePresentation = true })
      return reply((ok and "ok" or ("err " .. tostring(why))) .. " tick=" .. tickFn .. ":" .. tickN)
    end
    -- <id> shrine up|down <Vow> | shrine reset | shrine close: the open vow altar screen's
    -- buttons as retail presses them (ShrineLogic.lua: the item under the cursor is
    -- screen.SelectedItem; ShrineScreenRankUp/Down, ShrineLogicResetAll, CloseShrineUpgradeScreen).
    local shOp, shName = line:match("^%d+ shrine (%a+) ?([%w_]*)$")
    if shOp then
      local screen = g.ActiveScreens and g.ActiveScreens.Shrine
      if type(screen) ~= "table" then return reply("err no open vow altar screen") end
      local fn, button
      if shOp == "up" or shOp == "down" then
        for i = 1, screen.NumItems or 0 do
          local b = screen.Components["ItemButton" .. i]
          if b and b.Data and b.Data.Name == shName then button = b end
        end
        if not button then return reply("err no vow " .. shName .. " on the screen") end
        screen.SelectedItem = button
        fn = shOp == "up" and g.ShrineScreenRankUp or g.ShrineScreenRankDown
      elseif shOp == "reset" then fn, button = g.ShrineLogicResetAll, screen.Components.ResetAllButton
      elseif shOp == "close" then fn, button = g.CloseShrineUpgradeScreen, screen.Components.CloseButton
      else return reply("err shrine up|down <Vow> | reset | close") end
      local ok, why = pcall(g.thread, fn, screen, button)
      local rank = shName ~= "" and g.GameState.ShrineUpgrades and g.GameState.ShrineUpgrades[shName] or nil
      return reply((ok and "ok" or ("err " .. tostring(why))) .. " shrine=" .. shOp .. (shName ~= "" and (" " .. shName .. "=" .. tostring(rank)) or ""))
    end
    -- <id> gift <NpcName> <Resource> <TextLines>: the gift menu's choice as retail calls it
    -- (GiveGift(npc, resource, 1, the NPC's GiftTextLineSets entry)); the guest gate turns
    -- a main story tier into a team gift request (H7).
    local giftNpc, giftRes, giftLines = line:match("^%d+ gift ([%w_]+) ([%w_]+) ([%w_]+)$")
    if giftNpc then
      local unit
      for _, u in pairs(g.ActiveEnemies or {}) do if type(u) == "table" and u.Name == giftNpc and u.ObjectId then unit = u end end
      local lines = unit and type(unit.GiftTextLineSets) == "table" and unit.GiftTextLineSets[giftLines]
      if type(lines) ~= "table" then return reply("err no " .. giftNpc .. " GiftTextLineSets." .. giftLines) end
      local ok, why = pcall(g.thread, g.GiveGift, unit, giftRes, 1, lines)
      return reply((ok and "ok" or ("err " .. tostring(why))) .. " gift=" .. giftNpc .. ":" .. giftLines)
    end
    -- <id> buy <WorldUpgrade>: the cauldron screen's purchase button for that item, as
    -- retail's screen calls it (HandleGhostAdminPurchase(screen, button)); the guest
    -- gate turns it into a world purchase start (H7).
    local buyItem = line:match("^%d+ buy ([%w_]+)$")
    if buyItem then
      local data = g.WorldUpgradeData and g.WorldUpgradeData[buyItem]
      if type(data) ~= "table" then return reply("err no WorldUpgradeData." .. buyItem) end
      local ok, why = pcall(g.HandleGhostAdminPurchase, {}, { Data = data })
      return reply((ok and "ok" or ("err " .. tostring(why))) .. " buy=" .. buyItem)
    end
    -- <id> quest open|close|view <Quest>|cashout <Quest>: the guest's own Fated List
    -- (M0 G11) driven through retail's screen functions, the ones its buttons call
    -- (D037): OpenQuestLogScreen (UseQuestLog's screen), MouseOverQuest on an entry
    -- (-> QuestScreenShowDescription), CashOutQuest on an entry, CloseQuestLogScreen.
    -- The guest gate turns the view and the cash out into claims (quest:<name>).
    local questOp, questName = line:match("^%d+ quest (%a+) ?([%w_]*)$")
    if questOp then
      local screen = type(g.ScreenAnchors) == "table" and g.ScreenAnchors.QuestLogScreen or nil
      local open = type(screen) == "table" and type(g.IsScreenOpen) == "function" and g.IsScreenOpen("QuestLog")
      if questOp == "open" then
        if open then return reply("ok quest open=already") end
        local ok, why = pcall(g.thread, g.OpenQuestLogScreen)
        return reply((ok and "ok" or ("err " .. tostring(why))) .. " quest open")
      end
      if not open then return reply("err quest " .. questOp .. ": the Fated List is not open") end
      if questOp == "close" then
        local ok, why = pcall(g.thread, g.CloseQuestLogScreen, screen)
        return reply((ok and "ok" or ("err " .. tostring(why))) .. " quest close")
      end
      local button
      for _, c in pairs(screen.Components or {}) do
        if type(c) == "table" and type(c.Data) == "table" and c.Data.Name == questName and c.Screen == screen then button = c end
      end
      if not button then return reply("err quest " .. questOp .. ": no entry " .. tostring(questName) .. " on the list") end
      local fn = questOp == "view" and g.MouseOverQuest or questOp == "cashout" and g.CashOutQuest or nil
      if not fn then return reply("err quest op " .. questOp) end
      local ok, why
      if questOp == "view" then ok, why = pcall(g.thread, fn, button) else ok, why = pcall(g.thread, fn, screen, button) end
      return reply((ok and "ok" or ("err " .. tostring(why))) .. " quest " .. questOp .. "=" .. questName)
    end
    -- <id> near <UnitName>: this guest's local hero next to that unit (an NPC of this Crossroads).
    -- <id> talk <NpcName> <TextLines>: that NPC's line set played here as retail's UseNPC
    -- would (PlayTextLines(npc, lines)); the guest gate decides what a local play becomes (H7).
    local nearName = line:match("^%d+ near ([%w_]+)$")
    local talkNpc, talkLines = line:match("^%d+ talk ([%w_]+) ([%w_]+)$")
    if nearName or talkNpc then
      local unit
      for _, u in pairs(g.ActiveEnemies or {}) do
        if type(u) == "table" and u.Name == (nearName or talkNpc) and u.ObjectId then unit = u end
      end
      if not unit then return reply("err no unit " .. tostring(nearName or talkNpc)) end
      if nearName then
        local hero = g.CurrentRun and g.CurrentRun.Hero
        if not hero or not hero.ObjectId then return reply("err no local hero") end
        local ok, why = pcall(g.Teleport, { Id = hero.ObjectId, DestinationId = unit.ObjectId })
        return reply((ok and "ok" or ("err " .. tostring(why))) .. " near=" .. unit.ObjectId)
      end
      local sets = unit.InteractTextLineSets
      local lines = type(sets) == "table" and sets[talkLines]
      if type(lines) ~= "table" then return reply("err " .. talkNpc .. " has no InteractTextLineSets." .. talkLines) end
      local ok, why = pcall(g.thread, g.PlayTextLines, unit, lines)
      return reply((ok and "ok" or ("err " .. tostring(why))) .. " talk=" .. talkNpc .. ":" .. talkLines)
    end
    -- <id> next: advance a local retail dialogue line on this guest (the exact
    -- event the player's advance key notifies, NarrativeLogic.lua:985; D037).
    if line:match("^%d+ next$") then
      local playing = g.PlayingTextLines == true
      local waiting = type(g.HasWaitUntil) == "function" and g.HasWaitUntil("NarrativeLineNextInput") == true
      if type(g.notifyExistingWaiters) == "function" then pcall(g.notifyExistingWaiters, "NarrativeLineNextInput") end
      return reply(("ok next playing=%s waiting=%s"):format(tostring(playing), tostring(waiting)))
    end
    -- <id> mainline <TextLines> on|off|clear: this window treats the lines as main story
    -- or not (the test mark the authority's `trio talk mainline` sets there, H7).
    local mlName, mlOp = line:match("^%d+ mainline ([%w_]+) (%a+)$")
    if mlName then
      self.view.hub = self.view.hub or {}
      self.view.hub.mainlineTest = self.view.hub.mainlineTest or {}
      if mlOp == "on" then self.view.hub.mainlineTest[mlName] = true
      elseif mlOp == "off" then self.view.hub.mainlineTest[mlName] = false
      else self.view.hub.mainlineTest[mlName] = nil end
      return reply("ok mainline " .. mlName .. " " .. mlOp)
    end
    -- <id> switch <map>: the local retail hub door to that map (DeathAreaSwitchRoom), as a Use press would run it.
    local map = line:match("^%d+ switch ([%w_]+)$")
    if map then
      for objId, obj in pairs(g.MapState and g.MapState.ActiveObstacles or {}) do
        local args = obj.OnUsedFunctionArgs
        if obj.OnUsedFunctionName == "DeathAreaSwitchRoom" and type(args) == "table" and args.Name == map then
          if obj.BlockedByNarrative == true or (type(obj.OnUsedGameStateRequirements) == "table"
            and type(g.IsGameStateEligible) == "function" and not g.IsGameStateEligible(obj, obj.OnUsedGameStateRequirements)) then
            return reply("err hub door blocked door=" .. tostring(objId) .. " map=" .. map .. " blockedByNarrative=" .. tostring(obj.BlockedByNarrative))
          end
          local ok, err = pcall(g.thread, g.DeathAreaSwitchRoom, obj, args)
          return reply((ok and "ok" or ("err " .. tostring(err))) .. " door=" .. tostring(objId) .. " map=" .. map)
        end
      end
      return reply("err no hub door to " .. map)
    end
    local getPath = line:match("^%d+ get ([%w_%.]+)$")
    if getPath then
      -- GameState paths; a CurrentRun. prefix reads the night's table.
      local t = g.GameState
      if getPath:sub(1, 11) == "CurrentRun." then t = g.CurrentRun; getPath = getPath:sub(12) end
      -- A numeric segment is a number key (GardenPlots.558335 = GardenPlots[558335]).
      for k in getPath:gmatch("[^%.]+") do
        if type(t) ~= "table" then t = nil; break end
        local n = tonumber(k)
        if n ~= nil and t[n] ~= nil then t = t[n] else t = t[k] end
      end
      return reply(("ok path=%s value=%s"):format(getPath, type(t) == "table" and "table" or tostring(t)))
    end
    local _, path, text = line:match("^(%d+) corrupt ([%w_%.]+) (%S+)$")
    if not path then return reply("err usage") end
    local value
    if text == "nil" then value = nil elseif text == "true" then value = true elseif text == "false" then value = false
    else value = tonumber(text) end
    local t = rom.game.GameState
    local keys = {}
    for k in path:gmatch("[^%.]+") do keys[#keys + 1] = k end
    local ok, before = true, nil
    for i = 1, #keys - 1 do
      if type(t) ~= "table" then ok = false; break end
      t = t[keys[i]]
    end
    if ok and type(t) == "table" then before = t[keys[#keys]]; t[keys[#keys]] = value else ok = false end
    local out = io.open(root .. "hub-test-reply.txt", "w")
    if out then
      out:write(("%s %s path=%s before=%s after=%s\n"):format(id, ok and "ok" or "err", path, tostring(before), tostring(value)))
      out:close()
    end
  end
end
-- Dialogue CLI for this guest seat (D056/D057, D037). `h2t.ps1 trio talk <seat>
-- advance|vote <k>|choose <k>` writes <USERPROFILE>\Hades2Together\talk.txt:
--   <id> <op> [k]
-- The step calls Client:talk, the same function as the dialogue buttons (D075:
-- it goes to this seat's private dialogue while one plays here, else to the
-- authority), and writes talk-reply.txt:
--   <id> ok|err seat=<n> op=<op> k=<k|none> to=local|authority at=<socket.gettime> [reason=...]
do
  local root = (os.getenv("USERPROFILE") or ".") .. "\\Hades2Together\\"
  local talkStep = Play.step
  function Play:step(game, menuOpen)
    talkStep(self, game, menuOpen)
    local now = self.socket.gettime()
    if now < (self.dualTalkNext or 0) then return end
    self.dualTalkNext = now + 0.1
    local file = io.open(root .. "talk.txt", "r")
    if not file then return end
    local line = file:read("*l") or ""
    file:close()
    local id, op, k = line:match("^(%d+) (%a+) ?(%d*)$")
    if not id or id == self.dualTalkId then return end
    self.dualTalkId = id
    local ok, reason
    if self.connection ~= "joined" or not self.client then
      ok, reason = nil, "seat not connected"
    else
      ok, reason = self.client:talk(op, tonumber(k))
    end
    local out = io.open(root .. "talk-reply.txt", "w")
    if out then
      local sent = self.client and self.client.talkSent
      out:write(("%s %s seat=%s op=%s k=%s to=%s at=%.6f%s\n"):format(id, ok and "ok" or "err", tostring(self.seat), op,
        k ~= "" and k or "none", sent and sent.local_ and "local" or "authority", now,
        ok and "" or (" reason=" .. tostring(reason):gsub("%s", "_"))))
      out:close()
    end
  end
end
-- Attack direction readback (test-only, docs/bots.md, D044): stock UseMouse,
-- the product aim line, and dual-ownfire.tsv (each local fire of the own
-- seat hero with its local facing). Nothing is set here.
do
  local root = (os.getenv("USERPROFILE") or ".") .. "\\Hades2Together\\"
  local Aim = import("dual_aim.lua")
  local aimStep = Play.step
  local aim = Aim.new()

  function Play:step(game, menuOpen)
    aimStep(self, game, menuOpen)
    pcall(Aim.step, aim, rom.game, root, os.clock(), {
      modeLine = game and game.AimModeLine and game.aimMode and game:AimModeLine() or nil,
      own = self.own, clock = self.socket and self.socket.gettime() or nil })
  end
end
-- Window language (test-only, D065, docs/trio.md): stock SetLanguage / readback
-- through lang-set.txt / lang-status.txt (dual_lang.lua).
do
  local root = (os.getenv("USERPROFILE") or ".") .. "\\Hades2Together\\"
  local Lang = import("dual_lang.lua")
  local okText, Text = pcall(import, "ui/text.lua")
  local langStep = Play.step
  local lang = Lang.new()

  function Play:step(game, menuOpen)
    langStep(self, game, menuOpen)
    pcall(Lang.step, lang, rom.game, root, os.clock(), okText and Text or nil)
  end
end
-- Network test switch (test-only, audit B #3/#4; docs/trio.md "网络健壮性").
-- `h2t.ps1 trio net <seat> drop|pause <seconds>` writes
-- <USERPROFILE>\Hades2Together\net-test.txt:
--   <id> drop             close this guest's connection (Play:step reconnects)
--   <id> pause <seconds>  stop reading the socket that long (inputs still go out)
--   <id> scripterror      one stock script error (test/fault.lua, shotiso)
-- net-test-reply.txt: <id> ok|err ...; net-test-state.txt (every 0.1 s): the
-- connection, the pause, the newest snap2 and the own seat's acks and the
-- error stats of its current input run.
do
  local root = (os.getenv("USERPROFILE") or ".") .. "\\Hades2Together\\"
  local netStep = Play.step

  local function reply(text)
    local file = io.open(root .. "net-test-reply.txt", "w")
    if file then file:write(text, "\n"); file:close() end
  end

  -- Error stats of the own seat's current run (each `trio input` script
  -- starts a run and resets them, client/own_seat.lua Own.resetStats).
  local function runStats(own)
    local out = {}
    for i, v in ipairs(own and own.errors or {}) do out[i] = v end
    table.sort(out)
    local function at(p) return #out > 0 and ("%.2f"):format(out[math.max(1, math.ceil(p * #out))]) or "none" end
    return #out, at(0.5), at(0.95), at(1)
  end

  function Play:step(game, menuOpen)
    local now = self.socket.gettime()
    local probe = self.netProbe
    if not probe then probe = { pausedUntil = 0, drops = 0, pauses = 0 }; self.netProbe = probe end
    if now >= (probe.nextRead or 0) then
      probe.nextRead = now + 0.1
      local file = io.open(root .. "net-test.txt", "r")
      local line = file and file:read("*l") or ""
      if file then file:close() end
      local id, verb, arg = line:match("^(%d+) (%a+) ?([%d%.]*)$")
      if id and id ~= probe.id then
        probe.id = id
        if verb == "drop" and self.client and self.connection == "joined" then
          probe.drops, probe.droppedAt, probe.dropConnects = probe.drops + 1, now, self.connects
          self.client:close()
          reply(("%s ok drop at=%.6f connects=%s"):format(id, now, tostring(self.connects)))
        elseif verb == "leave" and self.client and self.connection == "joined" then
          -- Disconnect and stay away (no reconnect) until "rejoin".
          probe.left, probe.leftAt = true, now
          self.client:close()
          -- Play:step returns before its own bookkeeping while retryAt is in the future.
          self.connection = "left"
          reply(("%s ok leave at=%.6f connects=%s"):format(id, now, tostring(self.connects)))
        elseif verb == "depart" and self.client and self.connection == "joined" then
          -- D088: leave the session the product way (Play:leave, the same function as a
          -- leave button): the authority sends this seat's closure, the window writes it.
          local ok, why = self:leave()
          reply(("%s %s depart at=%.6f%s"):format(id, ok and "ok" or "err", now, ok and "" or (" " .. tostring(why))))
        elseif verb == "rejoin" and (probe.left or self.left) then
          probe.left = false
          if self.left then self:rejoin() end
          self.retryAt, self.connection = 0, "retrying"
          reply(("%s ok rejoin at=%.6f"):format(id, now))
        elseif verb == "scripterror" then
          -- shotiso (D040): one stock script error on this guest (tools/testpkg/fault.lua).
          local ok, why = import("test/fault.lua").scheduleScriptError(rom.game)
          reply(("%s %s scripterror at=%.6f%s"):format(id, ok and "ok" or "err", now, ok and "" or (" " .. tostring(why))))
        elseif verb == "pause" and tonumber(arg) and self.client then
          probe.pauses, probe.pausedAt, probe.pausedUntil, probe.resumedAt = probe.pauses + 1, now, now + tonumber(arg), nil
          reply(("%s ok pause %s at=%.6f"):format(id, arg, now))
        else
          reply(("%s err %s connection=%s"):format(id, tostring(verb), tostring(self.connection)))
        end
      end
    end
    local client = self.client
    local paused = client ~= nil and now < probe.pausedUntil
    if paused then client.transport.drain = function() return {} end end
    if probe.left then self.retryAt = math.huge end
    local ok, err = pcall(netStep, self, game, menuOpen)
    if probe.left then self.retryAt = math.huge end
    if client and rawget(client.transport, "drain") then client.transport.drain = nil end
    if not ok then error(err, 0) end
    if probe.wasPaused and not paused then probe.resumedAt = now end
    probe.wasPaused = paused
    if now >= (probe.nextState or 0) then
      probe.nextState = now + 0.1
      local own, view = self.own or {}, self.view or {}
      local stream = self.client and self.client.transport or {}
      local n, median, p95, max = runStats(self.own)
      local errNow = "none"
      if own.localX and own.authX then
        errNow = ("%.2f"):format(math.sqrt((own.localX - own.authX) ^ 2 + (own.localY - own.authY) ^ 2))
      end
      local file = io.open(root .. "net-test-state.txt", "w")
      if file then
        file:write(("id=%s connection=%s seat=%s connects=%s drops=%d droppedAt=%s pauses=%d paused=%s pausedAt=%s resumedAt=%s now=%.6f readBytes=%s highTick=%s newestAt=%s received=%s highInst=%s alignments=%s ownConnections=%s sentSeq=%s ack=%s lastAck=%s futureAcks=%s lastAction=%s errNow=%s run=%s runSamples=%d errMedian=%s errP95=%s errMax=%s smooth=%s snap=%s skipped=%s\n"):format(
          tostring(probe.id), tostring(self.connection), tostring(self.seat), tostring(self.connects), probe.drops,
          probe.droppedAt and ("%.6f"):format(probe.droppedAt) or "none", probe.pauses, tostring(paused),
          probe.pausedAt and ("%.6f"):format(probe.pausedAt) or "none",
          probe.resumedAt and ("%.6f"):format(probe.resumedAt) or "none", now, tostring(stream.readBytes),
          tostring(view.highTick), view.newestAt and ("%.6f"):format(view.newestAt) or "none", tostring(view.received),
          tostring(view.highInst), tostring(view.alignments), tostring(own.connections), tostring(own.sentSeq),
          tostring(own.ack), tostring(own.lastAck), tostring(own.futureAcks or 0), tostring(own.lastAction),
          errNow, tostring(own.run), n, median, p95, max, tostring(own.smoothed), tostring(own.snapped), tostring(own.skipped)))
        file:close()
      end
    end
  end
end
-- The runtime execution trace on this guest (D076, test/serialtrace.lua):
-- `trio serialtrace guest <seat> <verb ...>` writes serialtrace-test.txt
--   <id> on [run=..] | pause | resume | off | status | dump [<file>] | fault commit|claims on|off
-- and reads serialtrace-reply.txt: <id> OK ...|ERR ...
do
  local root = (os.getenv("USERPROFILE") or ".") .. "\\Hades2Together\\"
  local traceStep = Play.step
  function Play:step(game, menuOpen)
    traceStep(self, game, menuOpen)
    local now = self.socket.gettime()
    if now < (self.serialTraceNext or 0) then return end
    self.serialTraceNext = now + 0.1
    local file = io.open(root .. "serialtrace-test.txt", "r")
    if not file then return end
    local line = file:read("*l") or ""
    file:close()
    local id, rest = line:match("^(%d+) (.+)$")
    if not id or id == self.serialTraceId then return end
    self.serialTraceId = id
    local words = { "serialtrace" }
    for w in rest:gmatch("%S+") do words[#words + 1] = w end
    local ok, text = pcall(function() return import("test/serialtrace.lua").guestCommand(self, words) end)
    local out = io.open(root .. "serialtrace-reply.txt", "w")
    if out then out:write(id, " ", ok and tostring(text) or ("ERR " .. tostring(text)), "\n"); out:close() end
  end
end
-- Guest UI test probe (D037, guestui): `trio guestui <seat> ...` writes
-- <USERPROFILE>\Hades2Together\guestui-cmd.txt:
--   <id> boon <choice> [op]       calls Client:chooseBoon (same as BoonMenu button)
--   <id> runclear close           calls Client:closeRunClear (same as RunClearView button)
--   <id> click exit confirm|cancel
--   <id> click talk advance|vote [k]
--   <id> click boon <index>
--   <id> click runclear
-- and writes guestui-reply.txt: <id> ok|err ...
do
  local root = (os.getenv("USERPROFILE") or ".") .. "\\Hades2Together\\"
  local uiStep = Play.step
  function Play:step(game, menuOpen)
    uiStep(self, game, menuOpen)
    local now = self.socket.gettime()
    if now < (self.guestUiNext or 0) then return end
    self.guestUiNext = now + 0.1
    local file = io.open(root .. "guestui-cmd.txt", "r")
    if not file then return end
    local line = file:read("*l") or ""
    file:close()
    local words = {}
    for w in line:gmatch("%S+") do words[#words + 1] = w end
    local id = words[1]
    if not id or id == self.guestUiId then return end
    self.guestUiId = id
    local function reply(text)
      local out = io.open(root .. "guestui-reply.txt", "w")
      if out then out:write(id, " ", text, "\n"); out:close() end
    end
    if self.connection ~= "joined" or not self.client then return reply("err seat not connected") end
    local verb = words[2]
    local ok, why
    if verb == "boon" and words[3] then
      ok, why = self.client:chooseBoon(words[3], words[4])
    elseif verb == "runclear" and words[3] == "close" then
      ok, why = self.client:closeRunClear()
    elseif verb == "cutscene" and (words[3] == "skip" or words[3] == "done") then
      if words[3] == "skip" and self.view and self.view.cutscenePlay then
        local CutscenePlay = import("client/cutscene_play.lua")
        pcall(CutscenePlay.cancel, self.view.cutscenePlay, rom and rom.game, "skipped")
      end
      if words[4] and tonumber(words[4]) then
        ok, why = self.client:cutscene(tonumber(words[4]), words[3])
      else
        ok, why = self.client:cutscene(words[3])
      end
    elseif verb == "click" then
      local kind = words[3]
      if kind == "exit" and words[4] then
        local ExitPrompt = import("client/exit_prompt.lua")
        ok, why = ExitPrompt.click(self.view.exitPrompt, words[4], self.view.exitVote)
      elseif kind == "talk" and words[4] then
        local DialogueView = import("client/dialogue_view.lua")
        ok, why = DialogueView.click(self.view.talkView, words[4], tonumber(words[5]), self.view.talk)
      elseif kind == "boon" and tonumber(words[4]) then
        local BoonMenu = import("client/boon_menu.lua")
        ok, why = BoonMenu.click(self.view.boonMenu, tonumber(words[4]), self.view.chooseBoon)
      elseif kind == "runclear" then
        local RunClearView = import("client/run_clear_view.lua")
        ok, why = RunClearView.clickClose(self.view.runClear, self.view.closeRunClear)
      elseif kind == "cutscene" then
        local CutsceneView = import("client/cutscene_view.lua")
        if words[4] == "done" then
          ok, why = CutsceneView.reportDone(self.view.cutsceneView, self.view.cutscene)
        else
          ok, why = CutsceneView.clickSkip(self.view.cutsceneView, self.view.cutscene)
        end
      else
        ok, why = nil, "unknown click target"
      end
    else
      ok, why = nil, "unknown guestui verb"
    end
    reply((ok and "ok" or "err") .. (" seat=%s verb=%s"):format(tostring(self.seat), tostring(verb))
      .. (ok and "" or (" reason=" .. tostring(why):gsub("%s", "_"))))
  end
end
-- END tools/dual/guest-probe.lua
