
-- BEGIN tools/trace/view-probe.lua (test-only; inserted by tools/dual/prepare.ps1
-- -GuestView into the guest's staged copy of client/play.lua, never into src/).
-- `h2t.ps1 view anim <k> <clip> [Key=Value ...]` writes one command line to
-- <USERPROFILE>\Hades2Together\view-probe.txt:
--   <id> anim <k> <clip> [Key=Value ...]   SetAnimation on puppet k with extra
--                                          arguments (seek attempts such as
--                                          StartFrameFraction=0.5)
-- Each executed command appends a line to view-probe.tsv.
do
  local probeRoot = (os.getenv("USERPROFILE") or ".") .. "\\Hades2Together\\"
  local probeStep = Play.step
  local lastCommand, nextRead = nil, 0

  local function probeAppend(line)
    local file = io.open(probeRoot .. "view-probe.tsv", "a")
    if file then file:write(line, "\n"); file:close() end
  end

  local function probeRun(play)
    local file = io.open(probeRoot .. "view-probe.txt", "r")
    if not file then return end
    local line = file:read("*l") or ""
    file:close()
    local words = {}
    for word in line:gmatch("%S+") do words[#words + 1] = word end
    if not words[1] or words[1] == lastCommand then return end
    lastCommand = words[1]
    local g = rom.game
    if words[2] == "anim" and play.view then
      local p = play.view.puppets.byKey[words[3] or ""]
      if not p then probeAppend(("%s\tanim\t%s\tmissing"):format(words[1], tostring(words[3]))); return end
      local args = { DestinationId = p.id, Name = words[4] }
      for i = 5, #words do
        local k, v = words[i]:match("^(%w+)=(.+)$")
        if k then args[k] = tonumber(v) or (v == "true" and true) or (v == "false" and false) or v end
      end
      local ok, err = pcall(g.SetAnimation, args)
      -- Keep the view's record in step so the next anim event still compares.
      p.clip = words[4]
      probeAppend(("%s\tanim\t%s\t%s\t%s\t%s\t%.3f"):format(words[1], words[3], words[4],
        table.concat(words, " ", 5), ok and "ok" or ("error " .. tostring(err)), os.clock()))
    end
  end

  function Play:step(game, menuOpen)
    probeStep(self, game, menuOpen)
    local now = self.socket.gettime()
    if now >= nextRead then
      nextRead = now + 0.1
      local ok, err = pcall(probeRun, self)
      if not ok then probeAppend("error\t" .. tostring(err)) end
    end
  end
end
-- END tools/trace/view-probe.lua
