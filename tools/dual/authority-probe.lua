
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
          if msg.t == "in" and peer.playerId then
            local seat = peer.playerId
            local moving = msg.moveX ~= 0 or msg.moveY ~= 0
            if moving and not lastMove[seat] then
              local now = self.clock()
              waiting[seat] = { seq = msg.seq, at = now, position = lastPosition[seat] }
              append(("recv\t%d\t%d\t%s\t%s\t%.6f\t%d"):format(seat, msg.seq, msg.moveX, msg.moveY, now, self.tick))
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
    local snapshot = result and result.snapshot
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

-- dual enter / dual god (test-only, D035/D036). tools/dual/dual.ps1 appends
-- lines to dual-control.txt in the authority's control directory:
--   god <seat|all> on|off   stock SetUnitInvulnerable + HP lock (dual_god.lua)
--   god <seat|all> lock     HP lock + CannotDieFromDamage, hits still land
--   hold                    remember god state, god on for every joined seat
--   enter <map>             prepare the room behind one offered exit door of
--                           the current room, then run the stock LeaveRoom
--   release                 restore the god state from before hold
--   door <map>              (D039 test preparation) the room behind every
--                           offered exit door becomes CreateRoom(RoomData[map]),
--                           as enter does; status in dual-door-status.txt
-- A finished or failed enter also releases. Progress: dual-enter-status.txt
-- (requested/leaving/loaded/failed); seat state: dual-god-status.txt.
do
  local root = (os.getenv("USERPROFILE") or ".") .. "\\Hades2Together\\"
  local God = import("dual_god.lua")
  local probeStep = Server.step
  local god = God.new()
  local request
  local nextGodStatus = 0

  local function write(name, line)
    local file = io.open(root .. name, "w")
    if file then file:write(line, "\n"); file:close() end
  end

  local function finish(server, line)
    write("dual-enter-status.txt", line)
    request = nil
    God.pop(god, rom.game, server.game)
  end

  local function fail(server, reason)
    finish(server, ("failed map=%s requestTick=%d reason=%s"):format(request.map, request.tick, reason))
  end

  local function readControl(server)
    local file = io.open(root .. "dual-control.txt", "rb")
    if not file then return end
    local text = file:read("*a") or ""
    file:close()
    os.remove(root .. "dual-control.txt")
    local g = rom.game
    for line in text:gmatch("[^\r\n]+") do
      local seat, mode = line:match("^god (%w+) (%a+)$")
      local map = line:match("^enter ([%w_]+)$")
      local hurtSeat, hurtAmount = line:match("^hurt (%d+) (%d+)$")
      if hurtSeat then
        -- Test-only: the stock Damage (CombatLogic.lua:1138, what OnHit calls)
        -- on a seat's hero from the nearest live enemy, so the seat takes a
        -- real hit (the stock AI only targets CurrentRun.Hero).
        local ok, result = pcall(function()
          local s, amount = tonumber(hurtSeat), tonumber(hurtAmount)
          local unit
          if s == (server.game.hostSeat or 1) then unit = g.CurrentRun and g.CurrentRun.Hero
          else unit = server.game:BoundGuestUnit(s) end
          if type(unit) ~= "table" or type(unit.ObjectId) ~= "number" then return "no unit for seat " .. s end
          local enemy, best
          for id, e in pairs(g.ActiveEnemies or {}) do
            if type(e) == "table" and not e.IsDead and type(id) == "number" then
              local d = g.GetDistance({ Id = unit.ObjectId, DestinationId = id })
              if type(d) == "number" and (not best or d < best) then enemy, best = e, d end
            end
          end
          if not enemy then return "no live enemy" end
          local before = unit.Health
          g.Damage(unit, { AttackerTable = enemy, AttackerId = enemy.ObjectId, DamageAmount = amount, SourceWeapon = enemy.WeaponName })
          return ("seat=%d unit=%d attacker=%d:%s before=%s after=%s tick=%d"):format(s, unit.ObjectId, enemy.ObjectId,
            tostring(enemy.Name), tostring(before), tostring(unit.Health), server.tick)
        end)
        write("dual-hurt-status.txt", (ok and "" or "failed ") .. tostring(result):gsub("%c", " "):sub(1, 200))
      elseif seat and (mode == "on" or mode == "off" or mode == "lock") and (seat == "all" or tonumber(seat)) then
        God.set(god, g, server.game, seat == "all" and "all" or tonumber(seat), mode ~= "off", mode == "lock")
      elseif line == "hold" then
        God.push(god, g, server.game)
      elseif line == "release" then
        God.pop(god, g, server.game)
      elseif line:match("^door [%w_]+$") then
        local target = line:match("^door ([%w_]+)$")
        local ids = {}
        if type(g.RoomData) == "table" and g.RoomData[target] and g.MapState and g.MapState.OfferedExitDoors then
          for id, door in pairs(g.MapState.OfferedExitDoors) do
            if type(door) == "table" and door.ObjectId == id then
              door.Room = g.CreateRoom(g.RoomData[target])
              ids[#ids + 1] = tostring(id)
            end
          end
        end
        table.sort(ids)
        write("dual-door-status.txt", ("door map=%s doors=%s tick=%d"):format(target,
          #ids > 0 and table.concat(ids, ",") or "none", server.tick))
      elseif map and not request then
        request = { map = map, tick = server.tick, at = os.clock() }
        write("dual-enter-status.txt", ("requested map=%s requestTick=%d"):format(map, server.tick))
      else
        write("dual-enter-status.txt", "failed reason=bad or overlapping request " .. line:gsub("%c", " "):sub(1, 80))
      end
    end
  end

  local function advance(server, snapshot)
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
      pick.Room = g.CreateRoom(g.RoomData[request.map])
      request.phase, request.from, request.door = "leaving", room.Name, pick.ObjectId
      write("dual-enter-status.txt", ("leaving map=%s from=%s door=%d requestTick=%d"):format(
        request.map, room.Name, pick.ObjectId, request.tick))
      g.thread(g.LeaveRoom, run, pick)
    elseif request.phase == "leaving" then
      if snapshot.room and snapshot.room.name == request.map then
        finish(server, ("loaded map=%s from=%s door=%d requestTick=%d loadedTick=%d roomId=%d"):format(
          request.map, request.from, request.door, request.tick, server.tick, snapshot.room.id))
      elseif os.clock() - request.at > 60 then
        fail(server, "room did not load within 60 s")
      end
    end
  end

  function Server:step(inputTick)
    local result, err = probeStep(self, inputTick)
    if self.game then
      local ok, failure = pcall(readControl, self)
      if not ok then write("dual-enter-status.txt", "failed reason=" .. tostring(failure):gsub("%c", " "):sub(1, 160)) end
      if request and result and result.snapshot then
        ok, failure = pcall(advance, self, result.snapshot)
        if not ok and request then fail(self, tostring(failure):gsub("%c", " "):sub(1, 160)) end
      end
      pcall(God.update, god, rom.game, self.game)
      local now = os.clock()
      if now >= nextGodStatus then
        nextGodStatus = now + 0.5
        pcall(function() write("dual-god-status.txt", God.line(god, rom.game, self.game)) end)
      end
    end
    return result, err
  end
end

-- Hit attribution for `h2t.ps1 bots` (test-only, docs/bots.md): the stock
-- DamageEnemy wrapped by dual_hits.lua; one `hit` line per damaging call in
-- dual-hits.tsv (socket.gettime clock), totals in dual-hits-state.txt.
do
  local root = (os.getenv("USERPROFILE") or ".") .. "\\Hades2Together\\"
  local Hits = import("dual_hits.lua")
  local hitsStep = Server.step
  local hits = Hits.new()
  local server, nextState = nil, 0

  local function append(line)
    local file = io.open(root .. "dual-hits.tsv", "a")
    if file then file:write(line, "\n"); file:close() end
  end

  function Server:step(inputTick)
    local result, err = hitsStep(self, inputTick)
    if self.game then
      server = self
      pcall(Hits.install, hits, rom.game, function() return server.game end, function() return server.clock() end, append)
      pcall(Hits.installText, hits, rom.game, function() return server.game end, function() return server.clock() end, append)
      local now = os.clock()
      if now >= nextState then
        nextState = now + 0.5
        local file = io.open(root .. "dual-hits-state.txt", "w")
        if file then file:write(Hits.line(hits, self.game), "\n"); file:close() end
      end
    end
    return result, err
  end
end
-- Stock aim mode (test-only, docs/bots.md): dual-aim.txt `usemouse on|off`
-- -> stock SetConfigOption UseMouse; readback in dual-aim-state.txt.
do
  local root = (os.getenv("USERPROFILE") or ".") .. "\\Hades2Together\\"
  local Aim = import("dual_aim.lua")
  local aimStep = Server.step
  local aim = Aim.new()

  function Server:step(inputTick)
    local result, err = aimStep(self, inputTick)
    pcall(Aim.step, aim, rom.game, root, os.clock())
    return result, err
  end
end
-- END tools/dual/authority-probe.lua
