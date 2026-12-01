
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
-- END tools/dual/authority-probe.lua
