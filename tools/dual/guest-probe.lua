
-- BEGIN tools/dual/guest-probe.lua (test-only; inserted by tools/dual/prepare.ps1
-- into the guest's staged copy of client/play.lua, never into src/).
-- `h2t.ps1 dual input|rtt` writes one command line to
-- <USERPROFILE>\Hades2Together\dual-input.txt:
--   <id> input <moveX> <moveY> <seconds>   hold this move, then release
--   <id> rtt <count>                       timed right/left steps from rest
--   <id> stop                              release now
--   <id> reset                             dual reset: release, then zero the
--                                          view and own seat counters
-- While a command is active, Game:SampleIntent on this instance returns the
-- commanded canonical Layer-1 Intent instead of the local controls.
-- Timing (socket.gettime, the same wall clock as the authority probe):
--   t0 = the step whose SampleIntent first returns the new nonzero Intent
--   t1 = start of the first later step whose polled snapshot shows this seat's
--        x/y different from the position before t0.
do
  local DualProbe = {}
  local Phi = import("input/phi.lua")
  local root = (os.getenv("USERPROFILE") or ".") .. "\\Hades2Together\\"
  local stockStep = Play.step
  local probeAdapter = Phi.newAdapter()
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
      local tok = words[6]
      local tokens = {}
      if tok and Phi.SEMANTIC_TOKENS[tok] then
        tokens[1] = Phi.SEMANTIC_TOKENS[tok]
      end
      if x and y and math.abs(x) <= 1 and math.abs(y) <= 1 then
        probe.mode = { kind = "input", spec = { moveX = x, moveY = y, tokens = tokens }, untilAt = now + seconds }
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

  -- The canonical Intent this step should report, or nil for the local controls.
  local function desired(probe, play, now)
    local mode = probe.mode
    if not mode then return nil end
    if mode.kind == "input" then
      if now >= mode.untilAt then probe.mode = nil; probe.release = true; return Phi.empty() end
      return Phi.fromCli(probeAdapter, mode.spec)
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
        return Phi.fromCli(probeAdapter, { moveX = mode.direction, moveY = 0 })
      end
      return Phi.empty()
    end
    if mode.phase == "hold" then
      if now >= mode.releaseAt then
        mode.phase, mode.restX, mode.restSince = "rest", nil, now
        if mode.done + mode.failed >= mode.count then
          probe.mode = nil
          append("dual-probe.tsv", ("rttdone\t%.0f\t%d\t%d\t%.6f"):format(probe.commandId, mode.done, mode.failed, now))
        end
        return Phi.empty()
      end
    end
    return Phi.fromCli(probeAdapter, { moveX = mode.direction, moveY = 0 })
  end

  function Play:step(game, menuOpen)
    local now = self.socket.gettime()
    local probe = self.dualProbe
    if not probe then probe = {}; self.dualProbe = probe end
    readCommand(probe, now)
    local sample = self.connection == "joined" and desired(probe, self, now) or nil
    if probe.release then probe.release = nil; sample = sample or Phi.empty() end
    local readAt, prevSampleIntent
    if sample and game then
      prevSampleIntent = game.SampleIntent
      game.SampleIntent = function() readAt = self.socket.gettime(); return sample end
    end
    local ok, err = pcall(stockStep, self, game, menuOpen)
    if sample and game then game.SampleIntent = prevSampleIntent end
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
      modeLine = "aimMode=d137_phi",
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
    elseif verb == "cutscene" and words[3] == "skip" then
      if type(self.client.cutsceneSkip) == "function" then
        ok, why = self.client:cutsceneSkip()
      elseif type(self.client.cutscene) == "function" then
        ok, why = self.client:cutscene("skip")
      else
        ok, why = nil, "cutscene_skip_unavailable"
      end
    else
      ok, why = nil, "unknown guestui verb"
    end
    reply((ok and "ok" or "err") .. (" seat=%s verb=%s"):format(tostring(self.seat), tostring(verb))
      .. (ok and "" or (" reason=" .. tostring(why):gsub("%s", "_"))))
  end
end
-- Pure-player read-only observation exporter (D094, tools/player/):
-- Reads ONLY this guest seat's own synced view/own/client state (never peeks
-- authority-only fields, never mutates gameplay/persistence/platform state, D040).
-- Writes <USERPROFILE>\Hades2Together\player-observe.json every 0.1 s.
do
  local root = (os.getenv("USERPROFILE") or ".") .. "\\Hades2Together\\"
  local obsStep = Play.step

  local function isFinite(v)
    return type(v) == "number" and v == v and v > -math.huge and v < math.huge
  end

  local function jsonEscape(s)
    return (tostring(s):gsub('[\\"%c]', function(c)
      local b = c:byte()
      if c == '\\' then return '\\\\'
      elseif c == '"' then return '\\"'
      elseif b == 8 then return '\\b'
      elseif b == 12 then return '\\f'
      elseif b == 10 then return '\\n'
      elseif b == 13 then return '\\r'
      elseif b == 9 then return '\\t'
      else return ("\\u%04x"):format(b) end
    end))
  end

  local function isArray(t)
    local n = #t
    local count = 0
    for k in pairs(t) do
      if type(k) ~= "number" or k < 1 or k > n or k % 1 ~= 0 then return false end
      count = count + 1
    end
    return count == n
  end

  local function encodeJson(v, depth)
    depth = depth or 0
    if depth > 10 then return "null" end
    local tv = type(v)
    if v == nil then return "null"
    elseif tv == "boolean" then return v and "true" or "false"
    elseif tv == "number" then
      if not isFinite(v) then return "null" end
      if v % 1 == 0 and math.abs(v) < 9007199254740992 then
        return ("%.0f"):format(v)
      end
      return ("%.3f"):format(v)
    elseif tv == "string" then
      return '"' .. jsonEscape(v) .. '"'
    elseif tv == "table" then
      if v._jsonEmptyArray then return "[]" end
      if v._jsonEmptyObject then return "{}" end
      if isArray(v) and #v > 0 then
        local out = {}
        for i = 1, #v do out[i] = encodeJson(v[i], depth + 1) end
        return "[" .. table.concat(out, ",") .. "]"
      end
      local keys = {}
      for k in pairs(v) do
        if type(k) == "string" or type(k) == "number" then keys[#keys + 1] = k end
      end
      if #keys == 0 then return "{}" end
      table.sort(keys, function(a, b) return tostring(a) < tostring(b) end)
      local out = {}
      for _, k in ipairs(keys) do
        out[#out + 1] = '"' .. jsonEscape(tostring(k)) .. '":' .. encodeJson(v[k], depth + 1)
      end
      return "{" .. table.concat(out, ",") .. "}"
    end
    return "null"
  end

  local function arr(t)
    if #t == 0 then return { _jsonEmptyArray = true } end
    return t
  end

  local function buildObserve(play, now)
    local view = type(play.view) == "table" and play.view or {}
    local own = type(play.own) == "table" and play.own or {}
    local snaps = type(view.snaps) == "table" and view.snaps or {}
    local snap = snaps[#snaps]
    local seat = play.seat
    local room = type(snap) == "table" and type(snap.room) == "table" and snap.room or nil
    local hud = type(snap) == "table" and type(snap.hud) == "table" and seat and snap.hud[seat] or nil
    if type(hud) ~= "table" then hud = nil end

    local bossById = {}
    local bossBars = {}
    if room and type(room.boss) == "table" then
      for _, b in ipairs(room.boss) do
        if type(b) == "table" then
          if type(b.id) == "number" then bossById[b.id] = b end
          bossBars[#bossBars + 1] = {
            id = b.id, name = b.name, hp = b.hp, maxHp = b.mhp,
            armor = b.arm or 0, maxArmor = b.marm or 0,
            shields = b.sh or 0, stage = b.st, stages = b.sts,
            phase = b.ph, phases = b.phs, group = b.grp == true,
            invulnerable = b.inv == true,
          }
        end
      end
    end

    local hub = type(view.hub) == "table" and view.hub or nil
    local g = type(rom) == "table" and rom.game or nil
    local isLocalHub = (hub and hub.mode == "local") or (room and room.mode == "local") or false
    local localMap = (type(g) == "table" and type(g.CurrentHubRoom) == "table" and type(g.CurrentHubRoom.Name) == "string" and g.CurrentHubRoom.Name)
      or (hub and type(hub.map) == "string" and hub.map) or nil

    local heroEnt, heroKey = nil, nil
    local allies, enemies, npcs, rewards, doors, shopItems, breakables, projectiles = {}, {}, {}, {}, {}, {}, {}, {}
    local ents = type(snap) == "table" and type(snap.ents) == "table" and snap.ents or {}
    if not isLocalHub then
      for _, e in ipairs(ents) do
        if type(e) == "table" then
          if e.c == "hero" and e.s == seat then
            heroEnt, heroKey = e, e.k
          end
        end
      end

      for _, e in ipairs(ents) do
        if type(e) == "table" then
          if e.c == "hero" and e.s ~= seat then
            local ahud = type(snap.hud) == "table" and e.s and snap.hud[e.s] or nil
            if type(ahud) ~= "table" then ahud = nil end
            allies[#allies + 1] = {
              seat = e.s, key = e.k, id = e.id, x = e.x, y = e.y, facing = e.a,
              name = (type(snap.names) == "table" and type(snap.names[e.s]) == "string" and snap.names[e.s]) or nil,
              hp = ahud and ahud.hp or e.hp, maxHp = ahud and ahud.mhp or e.mhp,
              alive = (e.al ~= false) and not (ahud and type(ahud.hp) == "number" and ahud.hp <= 0),
            }
          elseif e.c == "unit" then
            local isEnemy = (type(e.hp) == "number" or type(e.mhp) == "number")
            if isEnemy then
              local bar = type(e.id) == "number" and bossById[e.id] or nil
              local alive = (e.al ~= false) and (type(e.hp) ~= "number" or e.hp > 0)
              enemies[#enemies + 1] = {
                key = e.k, id = e.id, type = e.n or "Unknown",
                x = e.x, y = e.y, vx = e.vx or 0, vy = e.vy or 0, facing = e.a,
                hp = e.hp, maxHp = e.mhp,
                armor = bar and bar.arm or 0, maxArmor = bar and bar.marm or 0,
                shields = bar and bar.sh or 0, invulnerable = bar and bar.inv == true or false,
                alive = alive,
              }
            else
              npcs[#npcs + 1] = {
                key = e.k, id = e.id, type = e.n or "NPC",
                x = e.x, y = e.y, facing = e.a, interactable = true,
              }
            end
          elseif e.c == "obj" then
            if e.sub == "door" then
              doors[#doors + 1] = {
                key = e.k, id = e.id, type = e.n or "Door", sub = e.sub,
                state = e.st, x = e.x, y = e.y, interactable = (e.st == "unlocked"),
              }
            elseif e.sub == "loot" or e.sub == "pickup" then
              rewards[#rewards + 1] = {
                key = e.k, id = e.id, type = e.n or e.sub, sub = e.sub,
                state = e.st, x = e.x, y = e.y, interactable = (e.st == "present"),
              }
            elseif e.sub == "breakable" and e.st == "intact" then
              breakables[#breakables + 1] = {
                key = e.k, id = e.id, type = e.n or "Breakable",
                state = e.st, x = e.x, y = e.y, interactable = false,
              }
            elseif e.sub == "shop" or e.sub == "well" or e.sub == "fountain" or e.st == "available" then
              shopItems[#shopItems + 1] = {
                key = e.k, id = e.id, type = e.n or e.sub or "Interactable", sub = e.sub,
                state = e.st, x = e.x, y = e.y, interactable = (e.st == "present" or e.st == "unlocked" or e.st == "available"),
              }
            end
          elseif e.c == "proj" then
            projectiles[#projectiles + 1] = {
              key = e.k, type = e.n or "Projectile", owner = e.o,
              hostile = (heroKey == nil or e.o ~= heroKey),
              x = e.x, y = e.y, angle = e.a, speed = e.spd, range = e.rng,
            }
          end
        end
      end
    else
      -- Crossroads local mode (D068): read-only local hero, peers on same hub map, and hub doors.
      for _, peer in ipairs(hub and type(hub.peers) == "table" and hub.peers or {}) do
        if type(peer) == "table" and peer.s ~= seat and (not localMap or peer.map == localMap) then
          allies[#allies + 1] = {
            seat = peer.s, key = "peer:" .. tostring(peer.s), id = peer.s,
            name = (type(peer.name) == "string" and peer.name ~= "" and peer.name) or nil,
            x = peer.x, y = peer.y, facing = peer.a,
            map = peer.map, busy = peer.busy, alive = true,
          }
        end
      end
      if type(g) == "table" and type(g.MapState) == "table" and type(g.MapState.ActiveObstacles) == "table" and type(g.GetLocation) == "function" then
        for oid, obj in pairs(g.MapState.ActiveObstacles) do
          if type(obj) == "table" and (obj.OnUsedFunctionName == "DeathAreaSwitchRoom" or obj.OnUsedFunctionName == "UseEscapeDoor") then
            local okLoc, pt = pcall(g.GetLocation, { Id = oid })
            local dx = okLoc and type(pt) == "table" and (pt.X or pt.x) or nil
            local dy = okLoc and type(pt) == "table" and (pt.Y or pt.y) or nil
            if isFinite(dx) and isFinite(dy) then
              local ox = isFinite(obj.InteractOffsetX) and obj.InteractOffsetX or 0
              local oy = isFinite(obj.InteractOffsetY) and obj.InteractOffsetY or 0
              local args = type(obj.OnUsedFunctionArgs) == "table" and obj.OnUsedFunctionArgs or {}
              local blocked = obj.BlockedByNarrative == true
              doors[#doors + 1] = {
                key = "hubdoor:" .. tostring(oid),
                id = oid,
                type = (type(obj.Name) == "string" and obj.Name ~= "" and obj.Name) or obj.OnUsedFunctionName,
                sub = "hub_door",
                func = obj.OnUsedFunctionName,
                targetMap = type(args.Name) == "string" and args.Name or nil,
                startingBiome = type(args.StartingBiome) == "string" and args.StartingBiome or nil,
                state = blocked and "locked" or "unlocked",
                autoActivate = obj.AutoActivate == true,
                x = dx, y = dy,
                useX = dx + ox, useY = dy + oy,
                interactDistance = isFinite(obj.InteractDistance) and obj.InteractDistance or 250,
                interactable = not blocked,
              }
            end
          end
        end
      end
    end

    local traits = {}
    local weapon = nil
    local cfg = type(view.ownConfig) == "table" and type(view.ownConfig.cfg) == "table" and view.ownConfig.cfg or nil
    if cfg then
      weapon = cfg.w
      for _, tr in ipairs(type(cfg.tr) == "table" and cfg.tr or {}) do
        if type(tr) == "table" and type(tr.n) == "string" then
          traits[#traits + 1] = { name = tr.n, rarity = tr.r, level = tr.l }
        end
      end
    end

    local wallet = {}
    local wal = type(view.ownWallet) == "table" and view.ownWallet or nil
    local resMap = wal and (type(wal.resources) == "table" and wal.resources or (type(wal.r) == "table" and wal.r)) or nil
    if type(resMap) == "table" then
      for k, v in pairs(resMap) do
        if type(k) == "string" and isFinite(v) then wallet[k] = v end
      end
    end

    local function displayNameOf(key)
      if type(key) ~= "string" or key == "" then return nil end
      local g = type(rom) == "table" and rom.game or nil
      if type(g) == "table" and type(g.GetDisplayName) == "function" then
        local ok, txt = pcall(g.GetDisplayName, { Text = key })
        if ok and type(txt) == "string" and txt ~= "" and txt ~= key then return txt end
      end
      return nil
    end

    local boonModal = nil
    if type(view.ownBoon) == "table" and type(view.ownBoon.opts) == "table" and #view.ownBoon.opts > 0 then
      local opts = {}
      for i, o in ipairs(view.ownBoon.opts) do
        opts[#opts + 1] = {
          index = i, name = o.n, displayName = displayNameOf(o.n),
          rarity = o.r or "Common", level = o.l or 1, replaces = o.rep,
        }
      end
      boonModal = {
        opportunity = view.ownBoon.op,
        loot = view.ownBoon.loot,
        lootDisplayName = displayNameOf(view.ownBoon.loot),
        stack = view.ownBoon.stack == true,
        options = arr(opts),
      }
    end

    local lastGrant = nil
    if type(view.ownGrant) == "table" then
      lastGrant = { seq = view.ownGrant.seq, loot = view.ownGrant.loot, name = view.ownGrant.n }
    end

    local dlgModal = nil
    if room and type(room.dlg) == "table" then
      dlgModal = { shared = true, data = room.dlg }
    elseif type(view.talkLocal) == "table" and view.talkLocal.active then
      dlgModal = { shared = false, active = true }
    end

    local function normalizeBlockReasons(blk)
      local out, seen = {}, {}
      local function add(r)
        if type(r) == "string" and r ~= "" and not seen[r] then
          seen[r] = true
          out[#out + 1] = r
        end
      end
      if type(blk) == "string" then
        add(blk)
      elseif type(blk) == "table" then
        for _, v in ipairs(blk) do add(v) end
        for k, v in pairs(blk) do
          if type(k) == "string" and v == true then add(k) end
        end
      end
      table.sort(out)
      return out
    end

    local function hasBlockReason(list, target)
      for _, r in ipairs(list) do
        if r == target then return true end
      end
      return false
    end

    local function describeLockReason(r)
      if r == "seatNav" then return "系统正在接管角色走位散开防重叠(seatNav)" end
      if r == "talk" or r == "dialogue" then return "对话锁定(" .. r .. ")" end
      if r == "cutscene" or r == "cutsceneBarrier" or r == "cutscenePlay" then return "过场演出锁定(" .. r .. ")" end
      if r == "flashback" then return "闪回演出锁定(flashback)" end
      if r == "roomIntro" then return "进房演出锁定(roomIntro)" end
      if r == "down" then return "角色倒地(down)" end
      if r == "input_disallowed" then return "原版引擎输入暂不可用(input_disallowed)" end
      if type(r) == "string" and r:sub(1, 6) == "stock:" then return "原版引擎锁定(" .. r .. ")" end
      return tostring(r)
    end

    local function describeLockReasons(list)
      local parts = {}
      for _, r in ipairs(list) do parts[#parts + 1] = describeLockReason(r) end
      return #parts > 0 and table.concat(parts, "、") or "无"
    end

    local exitModal = room and type(room.exit) == "table" and room.exit or nil
    local clearModal = room and type(room.clear) == "table" and room.clear or nil
    local roomIntro = type(view.roomIntro) == "table" and view.roomIntro or nil
    local roomIntroActive = (roomIntro and type(roomIntro.active) == "table" and not roomIntro.active.cancelled) or false
    local cutPlay = type(view.cutscenePlay) == "table" and view.cutscenePlay or nil
    local cutPlayActive = (cutPlay and type(cutPlay.active) == "table" and not cutPlay.active.cancelled) or false
    local hudBlkReasons = normalizeBlockReasons(hud and hud.blk or nil)
    local hudHasCutscene = hasBlockReason(hudBlkReasons, "cutscene") or hasBlockReason(hudBlkReasons, "cutsceneBarrier")
    local cutsceneLock = hudHasCutscene or cutPlayActive or (room and (room.fb ~= nil or room.cr ~= nil or room.cut ~= nil or room.cs ~= nil)) or false

    local heroObj = nil
    if isLocalHub then
      local localHero = type(g) == "table" and type(g.CurrentRun) == "table" and type(g.CurrentRun.Hero) == "table" and g.CurrentRun.Hero or nil
      local hid = localHero and localHero.ObjectId or nil
      local hx, hy, ha = hub and hub.lastLocalX or own.localX, hub and hub.lastLocalY or own.localY, nil
      if hid and type(g.GetLocation) == "function" then
        local okLoc, pt = pcall(g.GetLocation, { Id = hid })
        if okLoc and type(pt) == "table" then
          if isFinite(pt.X or pt.x) then hx = pt.X or pt.x end
          if isFinite(pt.Y or pt.y) then hy = pt.Y or pt.y end
        end
      end
      if hid and type(g.GetAngle) == "function" then
        local okAng, ang = pcall(g.GetAngle, { Id = hid })
        if okAng and isFinite(ang) then ha = ang end
      end
      local localBlk = nil
      if type(g) == "table" and g.PlayingTextLines == true then
        localBlk = "dialogue"
      end
      local inputAllowed = true
      if type(g) == "table" and type(g.IsInputAllowed) == "function" then
        local okIn, allowed = pcall(g.IsInputAllowed, {})
        if okIn and allowed == false then inputAllowed = false end
      end
      local hp = localHero and isFinite(localHero.Health) and localHero.Health or 100
      local mhp = localHero and isFinite(localHero.MaxHealth) and localHero.MaxHealth or 100
      local lastStands = localHero and type(localHero.LastStands) == "table" and #localHero.LastStands or 0
      heroObj = {
        seat = seat,
        key = "local_hero",
        id = hid,
        x = hx, y = hy, localX = hx, localY = hy, facing = ha,
        hp = hp, maxHp = mhp,
        mana = localHero and isFinite(localHero.Mana) and localHero.Mana or 0,
        maxMana = localHero and isFinite(localHero.MaxMana) and localHero.MaxMana or 0,
        lastStands = lastStands,
        weapon = weapon,
        traits = arr(traits),
        alive = true,
        blocked = localBlk,
        inputAllowed = inputAllowed,
        blockMoveOnly = false,
      }
    elseif heroEnt or hud then
      local hp = hud and hud.hp or (heroEnt and heroEnt.hp) or nil
      local mhp = hud and hud.mhp or (heroEnt and heroEnt.mhp) or nil
      local lastStands = (hud and isFinite(hud.ls) and hud.ls) or (hud and isFinite(hud.dd) and hud.dd) or nil
      heroObj = {
        seat = seat,
        key = heroKey,
        id = heroEnt and heroEnt.id or nil,
        x = heroEnt and heroEnt.x or own.authX or own.localX,
        y = heroEnt and heroEnt.y or own.authY or own.localY,
        localX = own.localX,
        localY = own.localY,
        facing = heroEnt and heroEnt.a or own.authA,
        hp = hp, maxHp = mhp,
        mana = hud and hud.mp or 0, maxMana = hud and hud.mmp or 0,
        lastStands = lastStands,
        weapon = weapon,
        traits = arr(traits),
        alive = not (type(hp) == "number" and hp <= 0) and (not heroEnt or heroEnt.al ~= false),
        blocked = hud and hud.blk or nil,
        blockMoveOnly = hud and hud.bmv == true or false,
        act = heroEnt and type(heroEnt.act) == "table" and { weapon = heroEnt.act.w, phase = heroEnt.act.ph, t0 = heroEnt.act.t0 } or nil,
      }
    end

    local encounterActive = (not isLocalHub) and (room and room.combat == true) or false
    local encounterDone = (not isLocalHub) and (room and room.combat == false) or false
    local curRoomName = (isLocalHub and localMap) or (room and room.name) or nil
    local curInst = room and room.inst or nil
    local exitsUnlocked = room and room.exits == true or false

    -- Unified per-seat input control state covering all lock sources (hud.blk
    -- array/string, local Hub dialogue/IsInputAllowed, cutsceneLock, roomIntro, down).
    local controlReasons, controlSeen = {}, {}
    local function addControlReason(r)
      if type(r) == "string" and r ~= "" and not controlSeen[r] then
        controlSeen[r] = true
        controlReasons[#controlReasons + 1] = r
      end
    end
    if isLocalHub then
      if heroObj and type(heroObj.blocked) == "string" then addControlReason(heroObj.blocked) end
      if heroObj and heroObj.inputAllowed == false then addControlReason("input_disallowed") end
    else
      for _, r in ipairs(hudBlkReasons) do addControlReason(r) end
    end
    if cutPlayActive and not controlSeen["cutscene"] and not controlSeen["cutsceneBarrier"] then
      addControlReason("cutscenePlay")
    end
    if roomIntroActive then addControlReason("roomIntro") end
    if cutsceneLock and not controlSeen["cutscene"] and not controlSeen["cutsceneBarrier"] and not controlSeen["cutscenePlay"] then
      addControlReason("cutscene")
    end
    if dlgModal and not controlSeen["talk"] and not controlSeen["dialogue"] then
      addControlReason("talk")
    end
    if heroObj and heroObj.alive == false then addControlReason("down") end
    table.sort(controlReasons)

    local hasFullLockSource = cutsceneLock or roomIntroActive or (dlgModal ~= nil)
      or (heroObj ~= nil and (heroObj.alive == false or heroObj.inputAllowed == false))
    local controlMoveAllowed = (#controlReasons == 0)
      or ((not isLocalHub) and (hud ~= nil and hud.bmv == true) and (not hasFullLockSource))
    local controlLocked = (#controlReasons > 0) and (not controlMoveAllowed)
    local controlOperable = not controlLocked
    local controlPrimary = controlReasons[1] or nil
    local controlSituation = controlLocked and ("操作已锁定：" .. describeLockReasons(controlReasons)) or "已恢复可操作"
    local inputControlObj = {
      operable = controlOperable,
      locked = controlLocked,
      moveAllowed = controlMoveAllowed,
      reasons = arr(controlReasons),
      primaryReason = controlPrimary,
      situation = controlSituation,
    }
    local controlLockKey = controlLocked and table.concat(controlReasons, ",") or ""

    -- D105 player-visible game event stream (monotonic seq, ring-buffered up to 32 entries).
    -- Collects only state visible on this guest's screen/audio (room changes, speech cues,
    -- banners, dialogue/boon modals, grants, rewards, exits, cutscenes, combat/clear/down).
    local evState = play.playerEvents
    if type(evState) ~= "table" then
      evState = { seq = 0, list = {}, prev = {}, init = false }
      play.playerEvents = evState
    end
    local function pushEvent(kind, summary, data)
      evState.seq = (evState.seq or 0) + 1
      local list = evState.list
      list[#list + 1] = {
        seq = evState.seq,
        kind = kind,
        ts = now,
        room = curRoomName,
        summary = summary,
        data = data,
      }
      while #list > 32 do
        table.remove(list, 1)
      end
    end

    local prev = evState.prev
    local rewKeys = {}
    for _, r in ipairs(rewards) do
      if r.interactable and r.key then rewKeys[r.key] = r end
    end
    local function resolveCueText(cue)
      if type(cue) ~= "string" or cue == "" then return nil end
      local stripped = cue:gsub("^/VO/", "")
      return displayNameOf(stripped) or displayNameOf(cue)
    end
    local function resolveSpeakerName(spKey, cue)
      if type(spKey) == "string" and spKey ~= "" then
        return displayNameOf(spKey) or spKey
      end
      if type(cue) == "string" and cue ~= "" then
        local pref = cue:gsub("^/VO/", ""):match("^([A-Za-z]+)_")
        if pref then
          return displayNameOf("NPC_" .. pref .. "_01") or displayNameOf("Char_" .. pref) or displayNameOf(pref) or pref
        end
      end
      return nil
    end

    local dlgKey = nil
    local dlgSpeaker = nil
    local dlgSpeakerName = nil
    local dlgLine = nil
    local dlgText = nil
    local dlgChoices = nil
    local localPlayingDlg = (type(g) == "table" and g.PlayingTextLines == true)
    if dlgModal or localPlayingDlg then
      if dlgModal and dlgModal.shared and type(dlgModal.data) == "table" then
        local d = dlgModal.data
        dlgSpeaker = d.sp
        dlgSpeakerName = resolveSpeakerName(d.sp, d.key)
        dlgLine = d.n
        dlgText = (type(d.key) == "string" and resolveCueText(d.key)) or (type(d.raw) == "string" and d.raw ~= "" and d.raw) or nil
        if type(d.ch) == "table" and #d.ch > 0 then
          dlgChoices = {}
          for ci, ckey in ipairs(d.ch) do
            dlgChoices[#dlgChoices + 1] = {
              index = ci,
              text = (type(ckey) == "string" and (displayNameOf(ckey) or ckey)) or tostring(ckey),
            }
          end
        end
        dlgKey = tostring(d.id or "") .. ":" .. tostring(d.n or "") .. ":" .. tostring(d.key or d.raw or "")
      else
        local tl = (type(view.talkLocal) == "table" and type(view.talkLocal.active) == "table" and view.talkLocal.active) or nil
        local curLine = (type(g) == "table" and type(g.CurrentRun) == "table" and type(g.CurrentRun.CurrentTextLine) == "table" and g.CurrentRun.CurrentTextLine)
          or (type(g) == "table" and type(g.MapState) == "table" and type(g.MapState.CurrentTextLine) == "table" and g.MapState.CurrentTextLine)
          or nil
        dlgSpeaker = (curLine and (curLine.Speaker or curLine.SpeakerNameplateId)) or (tl and tl.npc) or nil
        local curCue = (curLine and curLine.Cue) or nil
        dlgSpeakerName = resolveSpeakerName(dlgSpeaker, curCue)
        dlgLine = tl and tl.played or nil
        dlgText = (curCue and resolveCueText(curCue))
          or (curLine and type(curLine.Text) == "string" and (displayNameOf(curLine.Text) or curLine.Text))
          or nil
        if curLine and type(curLine.Choices) == "table" and #curLine.Choices > 0 then
          dlgChoices = {}
          for ci, ch in ipairs(curLine.Choices) do
            local ck = type(ch) == "table" and (ch.ChoiceText or ch.Text or ch.Name) or ch
            dlgChoices[#dlgChoices + 1] = {
              index = ci,
              text = (type(ck) == "string" and (displayNameOf(ck) or ck)) or tostring(ck),
            }
          end
        end
        dlgKey = "local:" .. tostring(tl and tl.id or "") .. ":" .. tostring(curCue or dlgText or "active")
      end
    end
    local PLACE_ZH = {
      Hub_Main = "三岔路口",
      Location_Hub_Main = "三岔路口",
      Hub_PreRun = "备战区",
      Location_Hub_PreRun = "备战区",
      Location_BiomeF = "厄瑞玻斯",
      BiomeF = "厄瑞玻斯",
      Location_BiomeG = "俄刻阿诺斯",
      BiomeG = "俄刻阿诺斯",
      Location_BiomeH = "哀悼原野",
      BiomeH = "哀悼原野",
      Location_BiomeI = "塔耳塔洛斯",
      BiomeI = "塔耳塔洛斯",
      Location_BiomeN = "艾菲拉城",
      BiomeN = "艾菲拉城",
      Location_BiomeO = "色萨利裂谷",
      BiomeO = "色萨利裂谷",
      Location_BiomeP = "奥林匹斯山",
      BiomeP = "奥林匹斯山",
      Location_BiomeQ = "奥林匹斯之巅",
      BiomeQ = "奥林匹斯之巅",
    }
    local function resolvePlaceName(rawKey)
      if type(rawKey) ~= "string" or rawKey == "" then return nil end
      if PLACE_ZH[rawKey] then return PLACE_ZH[rawKey] end
      local pref = rawKey:match("^([FGHINOPQ])_")
      if pref and PLACE_ZH["Biome" .. pref] then return PLACE_ZH["Biome" .. pref] end
      local loc = displayNameOf(rawKey)
      if type(loc) == "string" and loc ~= "" then return loc end
      return rawKey
    end
    evState.visitedPlaces = evState.visitedPlaces or {}

    local boonKey = boonModal and tostring(boonModal.opportunity or boonModal.loot or "boon") or nil
    local grantSeq = lastGrant and lastGrant.seq or nil
    local speechCount = tonumber(view.speechPlayed) or 0
    local speechCue = type(view.speechLastCue) == "string" and view.speechLastCue ~= "" and view.speechLastCue or nil
    local bannerText = roomIntro and type(roomIntro.lastBanner) == "string" and roomIntro.lastBanner ~= "" and roomIntro.lastBanner or nil
    local exitHudKey = nil
    local exitHudPlace = nil
    local exitHudDoorId = nil
    local exitHudTargetMap = nil
    local exitHudPromptType = nil
    if type(exitModal) == "table" and (exitModal.door ~= nil or exitModal.phase ~= nil) then
      exitHudDoorId = exitModal.door
      exitHudPromptType = "exit_vote"
      exitHudTargetMap = type(exitModal.map) == "string" and exitModal.map or nil
      exitHudPlace = resolvePlaceName(exitHudTargetMap) or resolvePlaceName(curRoomName) or "下一区域"
      exitHudKey = "exit:" .. tostring(exitModal.door or "") .. ":" .. tostring(exitModal.phase or "")
    elseif isLocalHub and heroObj and isFinite(heroObj.x) and isFinite(heroObj.y) then
      for _, d in ipairs(doors) do
        if type(d) == "table" and d.interactable ~= false then
          local dx = isFinite(d.useX) and d.useX or d.x
          local dy = isFinite(d.useY) and d.useY or d.y
          if isFinite(dx) and isFinite(dy) then
            local dist = math.sqrt((dx - heroObj.x) ^ 2 + (dy - heroObj.y) ^ 2)
            local thr = math.max(260, (isFinite(d.interactDistance) and d.interactDistance or 220) + 20)
            if dist <= thr then
              local targetKey = (type(d.startingBiome) == "string" and d.startingBiome ~= "" and ("Biome" .. d.startingBiome))
                or (d.func == "UseEscapeDoor" and "Location_BiomeF")
                or (type(d.targetMap) == "string" and d.targetMap ~= "" and d.targetMap)
                or nil
              if targetKey and targetKey ~= curRoomName then
                exitHudDoorId = d.id
                exitHudTargetMap = targetKey
                exitHudPlace = resolvePlaceName(targetKey) or targetKey
                exitHudPromptType = "door_prompt"
                exitHudKey = "hubdoor:" .. tostring(curRoomName or "") .. ":" .. tostring(d.id or "")
                break
              end
            end
          end
        end
      end
    end
    local inCombatNow = (not isLocalHub) and (encounterActive or #enemies > 0)
    local heroAlive = heroObj and heroObj.alive ~= false

    if curRoomName and (curRoomName ~= prev.roomName or curInst ~= prev.roomInst) then
      pushEvent("room_change", "进入房间 " .. tostring(curRoomName), {
        from = prev.roomName, to = curRoomName, inst = curInst, hubLocal = isLocalHub,
      })
      if isLocalHub and (curRoomName == "Hub_Main" or curRoomName == "Hub_PreRun") then
        local hubPlace = resolvePlaceName(curRoomName) or curRoomName
        local firstV = not evState.visitedPlaces[hubPlace]
        evState.visitedPlaces[hubPlace] = true
        pushEvent("banner", "区域横幅 " .. hubPlace .. (firstV and " (初访)" or " (重游)"), {
          banner = curRoomName,
          placeName = hubPlace,
          firstVisit = firstV,
          source = "hub_banner",
        })
      end
      prev.seenCombatInRoom = false
      prev.roomClearFired = false
      prev.exitsFired = false
      prev.rewardKeys = {}
      prev.doorHudKey = nil
    end
    if evState.init then
      if speechCue and (speechCount ~= prev.speechCount or speechCue ~= prev.speechCue) then
        local spText = resolveCueText(speechCue)
        local spName = resolveSpeakerName(nil, speechCue)
        local spSummary = spText and ((spName and (spName .. ": ") or "") .. spText) or ("语音播报 " .. tostring(speechCue))
        pushEvent("speech", spSummary, {
          cue = speechCue,
          played = speechCount,
          speakerName = spName,
          text = spText,
        })
      end
      if bannerText and bannerText ~= prev.bannerText then
        local placeName = resolvePlaceName(bannerText) or bannerText
        local firstV = not evState.visitedPlaces[placeName]
        evState.visitedPlaces[placeName] = true
        pushEvent("banner", "区域横幅 " .. placeName .. (firstV and " (初访)" or " (重游)"), {
          banner = bannerText,
          placeName = placeName,
          firstVisit = firstV,
          fn = roomIntro and roomIntro.lastFn or nil,
          source = "biome_banner",
        })
      end
      if exitHudKey and exitHudKey ~= prev.doorHudKey then
        local destPlace = exitHudPlace or "下一区域"
        local firstV = not evState.visitedPlaces[destPlace]
        pushEvent("door_hud", "过门提示 前往" .. destPlace .. (firstV and " (初访)" or " (重游)"), {
          placeName = destPlace,
          firstVisit = firstV,
          doorId = exitHudDoorId,
          targetMap = exitHudTargetMap,
          promptType = exitHudPromptType,
        })
      end
      if dlgKey and dlgKey ~= prev.dlgKey then
        local dk = prev.dlgKey == nil and "dialogue_open" or "dialogue_line"
        local who = dlgSpeakerName or dlgSpeaker or "NPC"
        local dSummary = dlgText and (tostring(who) .. ": " .. tostring(dlgText)) or ("对话 " .. tostring(who))
        pushEvent(dk, dSummary, {
          speaker = dlgSpeaker,
          speakerName = dlgSpeakerName or dlgSpeaker,
          text = dlgText,
          choices = dlgChoices and arr(dlgChoices) or nil,
          lineIndex = dlgLine,
          shared = (dlgModal and dlgModal.shared == true) or false,
        })
      end
      if boonKey and boonKey ~= prev.boonKey then
        pushEvent("boon_open", "祝福三选一 " .. tostring(boonModal.lootDisplayName or boonModal.loot or "Boon"), {
          opportunity = boonModal.opportunity,
          loot = boonModal.loot,
          lootDisplayName = boonModal.lootDisplayName,
          optionCount = type(boonModal.options) == "table" and #boonModal.options or 0,
        })
      end
      if grantSeq and prev.grantSeq ~= nil and grantSeq ~= prev.grantSeq then
        pushEvent("boon_granted", "获得祝福 " .. tostring(lastGrant.name or lastGrant.loot or ""), {
          seq = grantSeq, loot = lastGrant.loot, name = lastGrant.name,
        })
      end
      local prevRew = type(prev.rewardKeys) == "table" and prev.rewardKeys or {}
      for rk, rv in pairs(rewKeys) do
        if not prevRew[rk] then
          pushEvent("reward_ready", "掉落奖励就绪 " .. tostring(rv.type or rk), {
            key = rk, id = rv.id, type = rv.type,
          })
        end
      end
      if exitsUnlocked and not prev.exitsFired and not isLocalHub then
        prev.exitsFired = true
        pushEvent("exits_unlocked", "房间出口已解锁", { doorCount = #doors })
      end
      if cutsceneLock ~= prev.cutsceneLock then
        pushEvent(cutsceneLock and "cutscene_start" or "cutscene_end",
          cutsceneLock and "过场演出开始" or "过场演出结束", {
            cutscenePlayActive = cutPlayActive,
          })
      end
      if controlLocked and (not prev.controlLocked or controlLockKey ~= prev.controlLockKey) then
        pushEvent("control_locked", controlSituation, {
          operable = false,
          locked = true,
          moveAllowed = controlMoveAllowed,
          reasons = arr(controlReasons),
          primaryReason = controlPrimary,
          situation = controlSituation,
        })
      elseif prev.controlLocked == true and not controlLocked then
        pushEvent("control_unlocked", "已恢复可操作", {
          operable = true,
          locked = false,
          moveAllowed = true,
          prevReasons = arr(prev.controlReasons or {}),
          situation = "已恢复可操作",
          x = heroObj and heroObj.x or nil,
          y = heroObj and heroObj.y or nil,
        })
      end
      if inCombatNow and not prev.seenCombatInRoom then
        prev.seenCombatInRoom = true
        pushEvent("combat_start", "遭遇战斗 敌人=" .. tostring(#enemies), { enemyCount = #enemies })
      end
      if prev.seenCombatInRoom and not prev.roomClearFired and not isLocalHub and not encounterActive and #enemies == 0 and (encounterDone or #rewards > 0 or exitsUnlocked) then
        prev.roomClearFired = true
        pushEvent("room_clear", "战斗房已清空", { rewardCount = #rewards, exitsUnlocked = exitsUnlocked })
      end
      if prev.heroAlive == true and heroAlive == false then
        pushEvent("hero_down", "角色倒地", { seat = seat })
      end
      -- D107 self & ally health / survival state events pushed into unified events[] stream
      local curHp = heroObj and isFinite(heroObj.hp) and heroObj.hp or nil
      local curMaxHp = heroObj and isFinite(heroObj.maxHp) and heroObj.maxHp or nil
      local curLs = heroObj and isFinite(heroObj.lastStands) and heroObj.lastStands or nil
      if curHp and prev.heroHp and curHp < prev.heroHp and prev.roomName == curRoomName then
        local delta = prev.heroHp - curHp
        if delta >= 1 then
          pushEvent("hp_drop", ("受到伤害 血量 %d->%d (-%d)"):format(math.floor(prev.heroHp), math.floor(curHp), math.floor(delta)), {
            prevHp = prev.heroHp, hp = curHp, maxHp = curMaxHp, delta = delta,
          })
        end
      end
      local isLowHp = (curHp and curMaxHp and curMaxHp > 0 and (curHp / curMaxHp) <= 0.40) or false
      if isLowHp and not prev.lowHp and not isLocalHub then
        pushEvent("low_hp", ("低血量预警 %d/%d"):format(math.floor(curHp), math.floor(curMaxHp)), {
          hp = curHp, maxHp = curMaxHp, hpPct = math.floor((curHp / curMaxHp) * 1000) / 1000,
        })
      end
      if curLs and prev.lastStands and curLs < prev.lastStands and prev.roomName == curRoomName then
        pushEvent("last_stand_used", ("触发死里逃生 剩余=%d"):format(math.floor(curLs)), {
          prevLastStands = prev.lastStands, lastStands = curLs,
        })
      end
      local prevAllies = type(prev.allyAlive) == "table" and prev.allyAlive or {}
      local curAllies = {}
      for _, al in ipairs(allies) do
        if al.seat ~= nil then
          local aAlive = al.alive ~= false
          curAllies[al.seat] = aAlive
          if prevAllies[al.seat] == true and aAlive == false then
            pushEvent("ally_down", "队友席" .. tostring(al.seat) .. "倒地", { seat = al.seat })
          elseif prevAllies[al.seat] == false and aAlive == true then
            pushEvent("ally_revived", "队友席" .. tostring(al.seat) .. "复活", { seat = al.seat })
          end
        end
      end
      prev.allyAlive = curAllies
      prev.lowHp = isLowHp
    else
      local curAllies = {}
      for _, al in ipairs(allies) do
        if al.seat ~= nil then curAllies[al.seat] = (al.alive ~= false) end
      end
      prev.allyAlive = curAllies
      prev.lowHp = false
    end

    evState.init = true
    prev.roomName = curRoomName
    prev.roomInst = curInst
    prev.speechCount = speechCount
    prev.speechCue = speechCue
    prev.bannerText = bannerText
    prev.doorHudKey = exitHudKey or prev.doorHudKey
    prev.dlgKey = dlgKey
    prev.boonKey = boonKey
    prev.grantSeq = grantSeq or prev.grantSeq or 0
    prev.rewardKeys = rewKeys
    prev.cutsceneLock = cutsceneLock
    prev.controlLocked = controlLocked
    prev.controlLockKey = controlLockKey
    prev.controlReasons = controlReasons
    prev.heroAlive = heroAlive
    prev.heroHp = heroObj and isFinite(heroObj.hp) and heroObj.hp or nil
    prev.lastStands = heroObj and isFinite(heroObj.lastStands) and heroObj.lastStands or nil

    -- D107 camera viewport + 8-direction nearby obstacle radar + combat targetProjectileLos.
    -- Exact screen viewport: uses H2T D047 P5 frame-all camera plan (cx, cy, fraction) in coop rooms
    -- and local hero + room ZoomFraction in local Hub, matching the exact 1920x1080 rendered screen.
    -- Strictly D040-clean: reuses 1 collisionless InvisibleTarget (Group="Scripting", H2TView=true),
    -- automatically destroyed on room/MapLoads transition or disconnect; read-only LOS/blocked probes only.
    local zoomFrac = 0.85
    local camX = heroObj and isFinite(heroObj.x) and heroObj.x or nil
    local camY = heroObj and isFinite(heroObj.y) and heroObj.y or nil
    local camPlan = (not isLocalHub and type(view) == "table" and type(view.camera) == "table") and view.camera.plan or nil
    if type(camPlan) == "table" and isFinite(camPlan.cx) and isFinite(camPlan.cy) then
      camX = camPlan.cx
      camY = camPlan.cy
      if isFinite(camPlan.fraction) and camPlan.fraction > 0.2 then
        zoomFrac = camPlan.fraction
      end
    elseif type(g) == "table" then
      local roomZoom = (type(g.CurrentRun) == "table" and type(g.CurrentRun.CurrentRoom) == "table" and g.CurrentRun.CurrentRoom.ZoomFraction)
        or (type(g.RoomData) == "table" and curRoomName and type(g.RoomData[curRoomName]) == "table" and g.RoomData[curRoomName].ZoomFraction)
      if isFinite(roomZoom) and roomZoom > 0.2 then
        zoomFrac = roomZoom
      end
    end
    local halfW = math.floor(960 / zoomFrac + 0.5)
    local halfH = math.floor(540 / zoomFrac + 0.5)
    local viewportObj = (isFinite(camX) and isFinite(camY)) and {
      centerX = camX, centerY = camY, halfW = halfW, halfH = halfH, zoom = zoomFrac,
    } or nil

    local nearbyClearance = nil
    local localHeroId = nil
    if isLocalHub then
      localHeroId = heroObj and heroObj.id or nil
    else
      localHeroId = (view and type(view.puppets) == "table" and view.puppets.ownHero)
        or (type(g) == "table" and type(g.CurrentRun) == "table" and type(g.CurrentRun.Hero) == "table" and g.CurrentRun.Hero.ObjectId)
        or nil
    end
    local curMapLoad = type(g) == "table" and type(g.SessionMapState) == "table" and g.SessionMapState.MapLoads or nil
    local probeKey = tostring(curRoomName or "") .. ":" .. tostring(curInst or 0) .. ":" .. tostring(curMapLoad or 0)
    local rp = play.radarProbe
    local function destroyRadarProbe()
      if type(rp) == "table" and type(rp.id) == "number" and rp.id > 0 and type(g) == "table" then
        if type(g.IdExists) ~= "function" or g.IdExists({ Id = rp.id }) == true then
          pcall(g.Destroy, { Id = rp.id })
        end
      end
      play.radarProbe = nil
      rp = nil
    end

    if play.connection ~= "joined" or not localHeroId or not heroObj or not isFinite(heroObj.x) or not isFinite(heroObj.y) then
      destroyRadarProbe()
    elseif type(g) == "table" and type(g.SpawnObstacle) == "function" and type(g.Teleport) == "function" then
      if type(rp) == "table" and rp.key ~= probeKey then
        destroyRadarProbe()
      end
      local probeId = type(rp) == "table" and rp.id or nil
      local exists = type(probeId) == "number" and probeId > 0 and (type(g.IdExists) ~= "function" or g.IdExists({ Id = probeId }) == true)
      if not exists then
        local okSp, newId = pcall(g.SpawnObstacle, {
          Name = "InvisibleTarget",
          Group = "Scripting",
          LocationX = heroObj.x,
          LocationY = heroObj.y,
          H2TView = true,
        })
        if okSp and type(newId) == "number" and newId > 0 then
          probeId = newId
          play.radarProbe = { id = probeId, key = probeKey }
          rp = play.radarProbe
        else
          probeId = nil
        end
      end
      if type(probeId) == "number" and probeId > 0 then
        local diag = 0.70710678
        local dirs = {
          { "N",  0,    -1    },
          { "NE", diag, -diag },
          { "E",  1,     0    },
          { "SE", diag,  diag },
          { "S",  0,     1    },
          { "SW", -diag, diag },
          { "W",  -1,    0    },
          { "NW", -diag, -diag },
        }
        local blockedDirs, openDirs, freeDistPx = {}, {}, {}
        local hxR, hyR = heroObj.x, heroObj.y
        local hasLosFn = type(g.HasLineOfSight) == "function"
        local isBlkFn = type(g.IsLocationBlocked) == "function"
        local function isPointBlocked(px, py)
          local okTp = pcall(g.Teleport, { Id = probeId, OffsetX = px, OffsetY = py })
          if not okTp then return false end
          if isBlkFn then
            local okB, blk = pcall(g.IsLocationBlocked, { Id = probeId, CheckUnits = false })
            if okB and blk == true then return true end
          end
          if hasLosFn then
            local okL, los = pcall(g.HasLineOfSight, { Id = localHeroId, DestinationId = probeId, StopsUnits = true })
            if okL and los == false then return true end
          end
          return false
        end
        for _, spec in ipairs(dirs) do
          local dname, ux, uy = spec[1], spec[2], spec[3]
          if isPointBlocked(hxR + ux * 100, hyR + uy * 100) then
            freeDistPx[dname] = 0
            blockedDirs[#blockedDirs + 1] = dname
          elseif isPointBlocked(hxR + ux * 220, hyR + uy * 220) then
            freeDistPx[dname] = 100
            blockedDirs[#blockedDirs + 1] = dname
          elseif isPointBlocked(hxR + ux * 340, hyR + uy * 340) then
            freeDistPx[dname] = 220
            openDirs[#openDirs + 1] = dname
          else
            freeDistPx[dname] = 340
            openDirs[#openDirs + 1] = dname
          end
        end
        -- Combat target projectile LOS (nearest alive enemy inside viewport)
        local targetProjLos = nil
        local targetKey = nil
        if hasLosFn and #enemies > 0 then
          local bestE, bestD2 = nil, 1e18
          for _, en in ipairs(enemies) do
            if en.alive and isFinite(en.x) and isFinite(en.y) then
              local inVp = (not isFinite(camX)) or (math.abs(en.x - camX) <= halfW and math.abs(en.y - camY) <= halfH)
              if inVp then
                local d2 = (en.x - hxR) ^ 2 + (en.y - hyR) ^ 2
                if d2 < bestD2 then bestD2, bestE = d2, en end
              end
            end
          end
          if bestE then
            targetKey = bestE.key
            local okTp = pcall(g.Teleport, { Id = probeId, OffsetX = bestE.x, OffsetY = bestE.y })
            if okTp then
              local okP, pLos = pcall(g.HasLineOfSight, { Id = localHeroId, DestinationId = probeId, StopsProjectiles = true })
              if okP and type(pLos) == "boolean" then
                targetProjLos = pLos
              end
            end
          end
        end
        -- D108 MOBA/RTS whole-room static terrain 2D grid scan (once per room name, disk-cached to
        -- <USERPROFILE>\Hades2Together\nav-grid-<room>.json, never touching Saved Games).
        -- Uses ONLY the single reused H2TView=true InvisibleTarget + read-only IsLocationBlocked(CheckUnits=false).
        -- Guarded strictly by loadedMap == curRoomName, inputAllowed ~= false, not roomIntroActive, and blkCount >= 8
        -- so transition frames NEVER poison the cache with a previous map or an unloaded empty map.
        local navGridPath = nil
        local loadedMap = nil
        if type(g.GetMapName) == "function" then
          local okM, mn = pcall(g.GetMapName, {})
          if okM and type(mn) == "string" and mn ~= "" then loadedMap = mn end
        end
        if not loadedMap then
          loadedMap = localMap or (type(g.CurrentRun) == "table" and type(g.CurrentRun.CurrentRoom) == "table" and g.CurrentRun.CurrentRoom.Name) or nil
        end
        local mapReady = (loadedMap == curRoomName) and (heroObj.inputAllowed ~= false) and (not roomIntroActive) and (not cutsceneLock)
        if isBlkFn and mapReady and type(curRoomName) == "string" and curRoomName ~= "" then
          play.navGridCache = play.navGridCache or {}
          local safeRoom = curRoomName:gsub("[^%w_%-]", "_")
          local gridFile = root .. "nav-grid-" .. safeRoom .. ".json"
          local step = 80
          local hGxNow, hGyNow = math.floor(hxR / step), math.floor(hyR / step)
          local function cachedGridValid(path)
            local f = io.open(path, "rb")
            if not f then return false end
            local head = f:read(512) or ""
            f:close()
            local blkN = tonumber(head:match('"blocked":(%d+)'))
            local walkN = tonumber(head:match('"walkable":(%d+)'))
            local minGxC = tonumber(head:match('"minGx":(%-?%d+)'))
            local minGyC = tonumber(head:match('"minGy":(%-?%d+)'))
            local colsC = tonumber(head:match('"cols":(%d+)'))
            local rowsC = tonumber(head:match('"rows":(%d+)'))
            if not blkN or blkN < 8 or not walkN or walkN < 16 then return false end
            if minGxC and minGyC and colsC and rowsC then
              if hGxNow < minGxC - 4 or hGxNow > minGxC + colsC + 4 or hGyNow < minGyC - 4 or hGyNow > minGyC + rowsC + 4 then
                return false
              end
            end
            return true
          end
          if play.navGridCache[safeRoom] then
            navGridPath = play.navGridCache[safeRoom]
          else
            if cachedGridValid(gridFile) then
              play.navGridCache[safeRoom] = gridFile
              navGridPath = gridFile
            end
            if not navGridPath then
              local scanT0 = play.socket and play.socket.gettime and play.socket.gettime() or 0
              local maxVisited = 3600
              local maxRadSq = 7600 * 7600
              local cells = {}
              local qx, qy = {}, {}
              local qHead, qTail = 1, 0
              local visitedCount, walkCount, blkCount = 0, 0, 0
              local minGx, maxGx, minGy, maxGy = 1e9, -1e9, 1e9, -1e9

              local function cellKey(gx, gy)
                return (gx + 50000) * 100000 + (gy + 50000)
              end

              local function enqueue(gx, gy)
                local key = cellKey(gx, gy)
                if cells[key] ~= nil or visitedCount >= maxVisited then return end
                local cx, cy = (gx + 0.5) * step, (gy + 0.5) * step
                local dx, dy = cx - hxR, cy - hyR
                if (dx * dx + dy * dy) > maxRadSq then return end
                cells[key] = "?"
                visitedCount = visitedCount + 1
                qTail = qTail + 1
                qx[qTail], qy[qTail] = gx, gy
              end

              local hGx, hGy = hGxNow, hGyNow
              enqueue(hGx, hGy)
              -- Also seed 1-ring around hero so spawn-pool/doorway lips never trap the BFS
              for ox = -1, 1 do
                for oy = -1, 1 do
                  if ox ~= 0 or oy ~= 0 then enqueue(hGx + ox, hGy + oy) end
                end
              end
              for _, d in ipairs(doors) do
                local dx0 = isFinite(d.useX) and d.useX or d.x
                local dy0 = isFinite(d.useY) and d.useY or d.y
                if isFinite(dx0) and isFinite(dy0) then
                  enqueue(math.floor(dx0 / step), math.floor(dy0 / step))
                end
              end

              while qHead <= qTail do
                local gx, gy = qx[qHead], qy[qHead]
                qHead = qHead + 1
                local key = cellKey(gx, gy)
                local cx, cy = (gx + 0.5) * step, (gy + 0.5) * step
                local okTp = pcall(g.Teleport, { Id = probeId, OffsetX = cx, OffsetY = cy })
                local blk = true
                if okTp then
                  local okB, resB = pcall(g.IsLocationBlocked, { Id = probeId, CheckUnits = false })
                  if okB and resB ~= true then blk = false end
                end
                if gx < minGx then minGx = gx end
                if gx > maxGx then maxGx = gx end
                if gy < minGy then minGy = gy end
                if gy > maxGy then maxGy = gy end
                if blk then
                  cells[key] = "#"
                  blkCount = blkCount + 1
                else
                  cells[key] = "."
                  walkCount = walkCount + 1
                  enqueue(gx + 1, gy)
                  enqueue(gx - 1, gy)
                  enqueue(gx, gy + 1)
                  enqueue(gx, gy - 1)
                end
              end

              local scanMs = (play.socket and play.socket.gettime) and math.floor((play.socket.gettime() - scanT0) * 1000 + 0.5) or 0
              if walkCount >= 16 and blkCount >= 8 and maxGx >= minGx and maxGy >= minGy then
                local cols = maxGx - minGx + 1
                local rows = maxGy - minGy + 1
                local rowBuf = {}
                for ry = minGy, maxGy do
                  local line = {}
                  for rx = minGx, maxGx do
                    local v = cells[cellKey(rx, ry)]
                    line[#line + 1] = (v == "." or v == "#") and v or " "
                  end
                  rowBuf[#rowBuf + 1] = table.concat(line)
                end
                local payload = encodeJson({
                  schema = 1,
                  room = curRoomName,
                  cellSize = step,
                  minGx = minGx,
                  minGy = minGy,
                  cols = cols,
                  rows = rows,
                  walkable = walkCount,
                  blocked = blkCount,
                  scanMs = scanMs,
                  grid = table.concat(rowBuf, "\n"),
                })
                local tmpGrid = gridFile .. ".tmp"
                local fh = io.open(tmpGrid, "wb")
                if fh then
                  fh:write(payload)
                  fh:close()
                  os.remove(gridFile)
                  os.rename(tmpGrid, gridFile)
                  play.navGridCache[safeRoom] = gridFile
                  navGridPath = gridFile
                end
              end
            end
          end
        end

        pcall(g.Teleport, { Id = probeId, OffsetX = hxR, OffsetY = hyR })
        nearbyClearance = {
          blocked = arr(blockedDirs),
          open = arr(openDirs),
          freeDistPx = freeDistPx,
          targetProjectileLos = targetProjLos,
          targetKey = targetKey,
          navGridPath = navGridPath,
        }
      end
    end

    return {
      schema = 1,
      ts = now,
      connection = tostring(play.connection or "none"),
      seat = seat,
      tick = snap and snap.tick or nil,
      time = snap and snap.time or nil,
      room = (room or isLocalHub) and {
        name = curRoomName,
        localHub = localMap,
        inst = curInst,
        encounterActive = encounterActive,
        encounterDone = encounterDone,
        exitsUnlocked = exitsUnlocked,
        hubLocal = isLocalHub,
        sync = room and room.sync or nil,
        timeScale = room and room.tm or 1,
        navGridPath = nearbyClearance and nearbyClearance.navGridPath or nil,
      } or nil,
      viewport = viewportObj,
      hero = heroObj,
      inputControl = inputControlObj,
      nearbyClearance = nearbyClearance,
      wallet = next(wallet) ~= nil and wallet or { _jsonEmptyObject = true },
      allies = arr(allies),
      enemies = arr(enemies),
      npcs = arr(npcs),
      rewards = arr(rewards),
      doors = arr(doors),
      shopItems = arr(shopItems),
      breakables = arr(breakables),
      projectiles = arr(projectiles),
      bossBars = arr(bossBars),
      events = arr(evState.list),
      thought = type(play.playerThought) == "table" and {
        id = play.playerThought.id,
        stance = play.playerThought.stance,
        text = play.playerThought.text,
        active = play.playerThought.active == true,
        obstacleId = play.playerThought.obstacleId,
      } or nil,
      modals = {
        boon = boonModal,
        lastGrant = lastGrant,
        dialogue = dlgModal,
        exitVote = exitModal,
        runClear = clearModal,
        cutsceneLock = cutsceneLock,
        cutscenePlayActive = cutPlayActive,
        roomIntroActive = roomIntroActive,
        roomIntroFn = roomIntro and roomIntro.lastFn or nil,
        roomIntroBanner = roomIntro and roomIntro.lastBanner or nil,
      },
    }
  end

  function Play:step(game, menuOpen)
    obsStep(self, game, menuOpen)
    local now = self.socket.gettime()
    if now < (self.playerObsNext or 0) then return end
    self.playerObsNext = now + 0.1
    local ok, payload = pcall(buildObserve, self, now)
    if not ok or type(payload) ~= "table" then return end
    local okEnc, jsonStr = pcall(encodeJson, payload, 0)
    if not okEnc or type(jsonStr) ~= "string" then return end
    local file = io.open(root .. "player-observe.json", "wb")
    if file then
      file:write(jsonStr, "\n")
      file:close()
    end
  end
end
-- Pure-local top-edge thought & combat-stance subtitle (D094 + Run 11f):
-- Reads <USERPROFILE>\Hades2Together\player-thought.txt every 0.1 s:
--   Line 1: <id> <stance> <ttlSeconds>   (stance: dodge_first|high_dps|balanced|decision|clear)
--   Line 2: <UTF-8 short Chinese thought text>
-- Renders a crisp single-line screen-space CreateScreenObstacle + CreateTextBox in the
-- "Overlay" group (strictly above Combat_Menu / boon_menu.lua / biome banners) pinned at
-- the top edge (Y = 20, FontSize = 19, Width = 1600, Top-aligned), so thoughts stay 100%
-- visible during Boon 3-choose-1 menus without occluding titles/cards or shaking on dash.
-- Strictly local visual only: zero gameplay/persistence/platform mutation (D040).
do
  local root = (os.getenv("USERPROFILE") or ".") .. "\\Hades2Together\\"
  local thoughtStep = Play.step
  local GROUP = "Overlay"
  local TOP_Y = 20
  local FONT_SIZE = 19
  local TEXT_WIDTH = 1600
  local STANCE_COLOR = {
    dodge_first = { 0.55, 0.98, 1.0, 1 },
    high_dps    = { 1.0, 0.80, 0.30, 1 },
    balanced    = { 0.92, 0.96, 1.0, 1 },
    decision    = { 1.0, 0.96, 0.50, 1 },
  }

  local function present(g, id)
    return type(id) == "number" and id > 0 and type(g.IdExists) == "function" and g.IdExists({ Id = id }) == true
  end

  local function destroyBubble(g, st)
    if st.obstacleId and present(g, st.obstacleId) then
      if type(g.DestroyTextBox) == "function" then pcall(g.DestroyTextBox, { Id = st.obstacleId }) end
      pcall(g.Destroy, { Id = st.obstacleId })
    end
    st.obstacleId = nil
    st.attachedTo = nil
    st.active = false
  end

  local function writeThoughtState(st)
    local out = io.open(root .. "player-thought-state.txt", "wb")
    if out then
      out:write(("id=%s stance=%s active=%s heroId=%s obstacleId=%s text=%s\n"):format(
        tostring(st.id or "none"), tostring(st.stance or "none"), tostring(st.active == true),
        tostring(st.attachedTo or "none"), tostring(st.obstacleId or "none"),
        tostring(st.text or ""):gsub("[\r\n]", " ")))
      out:close()
    end
  end

  local function spawnBubble(g, stance, text)
    if type(g.CreateScreenObstacle) ~= "function" or type(g.CreateTextBox) ~= "function" then
      return nil
    end
    local cx = (type(g.ScreenCenterX) == "number" and g.ScreenCenterX > 0) and g.ScreenCenterX or 960
    local id = g.CreateScreenObstacle({
      Name = "BlankObstacle",
      Group = GROUP,
      X = cx,
      Y = TOP_Y,
      H2TView = true,
    })
    if not present(g, id) then return nil end
    local color = STANCE_COLOR[stance] or STANCE_COLOR.balanced
    local ok, err = pcall(function()
      g.CreateTextBox({
        Id = id,
        RawText = text,
        Font = "LatoBold",
        FontSize = FONT_SIZE,
        Width = TEXT_WIDTH,
        Justification = "Center",
        VerticalJustification = "Top",
        Color = color,
        OutlineThickness = 3,
        OutlineColor = { 0.02, 0.04, 0.06, 1 },
        ShadowOffset = { 0, 2 },
        ShadowColor = { 0, 0, 0, 1 },
        Group = GROUP,
        AutoSetDataProperties = false,
      })
    end)
    if not ok then
      if present(g, id) then pcall(g.Destroy, { Id = id }) end
      return nil, err
    end
    return id
  end

  local function updateThought(play, now)
    local g = type(rom) == "table" and rom.game or nil
    if type(g) ~= "table" then return end
    local st = play.playerThought
    if not st then
      st = { id = nil, stance = nil, text = "", ttl = 0, shownAt = 0, obstacleId = nil, attachedTo = nil, active = false }
      play.playerThought = st
    end

    -- Forget old native obstacle id across scene unload (never destroy recycled IDs).
    local load = g.SessionState and g.SessionState.MapLoads
    if st.mapLoad ~= load or st.mapState ~= g.SessionMapState then
      st.obstacleId, st.attachedTo, st.active = nil, nil, false
      st.mapLoad, st.mapState = load, g.SessionMapState
    end

    -- Poll player-thought.txt for new thought / stance updates.
    local file = io.open(root .. "player-thought.txt", "rb")
    if file then
      local raw = file:read("*a") or ""
      file:close()
      local first, rest = raw:match("^([^\r\n]+)\r?\n?(.*)$")
      if first then
        local id, stance, ttl = first:match("^%s*(%S+)%s+(%S+)%s*(%S*)%s*$")
        if id and id ~= st.id then
          st.id = id
          st.stance = stance or "balanced"
          st.ttl = tonumber(ttl) or 20
          st.text = (rest or ""):gsub("[\r\n]+$", "")
          st.shownAt = now
          st.dirty = true
        end
      end
    end

    local expired = st.ttl and st.ttl > 0 and st.shownAt > 0 and (now - st.shownAt) > st.ttl
    local wantShow = (st.stance ~= "clear") and (st.text ~= "") and (not expired)

    local isLocalHub = play.view and play.view.hub and play.view.hub.mode == "local"
    local localHero = g.CurrentRun and g.CurrentRun.Hero
    local localHeroId = localHero and localHero.ObjectId or nil
    local ownPuppetId = play.view and play.view.puppets and play.view.puppets.ownHero
    local heroId = isLocalHub and localHeroId or ownPuppetId
    if not present(g, heroId) then
      heroId = isLocalHub and ownPuppetId or localHeroId
    end
    if not wantShow then
      if st.obstacleId or st.dirty then
        destroyBubble(g, st)
        st.dirty = false
        writeThoughtState(st)
      end
      return
    end

    local needRespawn = st.dirty or (not present(g, st.obstacleId))
    if needRespawn then
      destroyBubble(g, st)
      local id = spawnBubble(g, st.stance, st.text)
      if id then
        st.obstacleId = id
        st.attachedTo = present(g, heroId) and heroId or 0
        st.active = true
      end
      st.dirty = false
      writeThoughtState(st)
    end
  end

  function Play:step(game, menuOpen)
    thoughtStep(self, game, menuOpen)
    local now = self.socket.gettime()
    if now < (self.playerThoughtNext or 0) then return end
    self.playerThoughtNext = now + 0.1
    pcall(updateThought, self, now)
  end
end
-- END tools/dual/guest-probe.lua
