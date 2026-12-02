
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

  -- Damage numbers (docs/guest-view.md): every call of the stock
  -- DisplayDamageText / DisplayPlayerDamageText in this process, and every
  -- number the view showed (its log, by seq), appended to view-dmgtext.tsv:
  --   call <function> <objectId> <amount> <crit 0|1> <socket time>
  --   view <seq> <key|own> <tick> <amount> <src> <crit 0|1> <objectId>
  local textWrapped, textSeen = {}, 0
  local function textAppend(line)
    local file = io.open(probeRoot .. "view-dmgtext.tsv", "a")
    if file then file:write(line, "\n"); file:close() end
  end
  local function probeText(play)
    local g = rom.game
    for _, name in ipairs({ "DisplayDamageText", "DisplayPlayerDamageText" }) do
      local original = g[name]
      if type(original) == "function" and not textWrapped[original] then
        local wrapper = function(a, b, ...)
          pcall(function()
            local player = name == "DisplayPlayerDamageText"
            local args = player and a or b
            textAppend(("call\t%s\t%s\t%s\t%d\t%.3f"):format(name, tostring(player and a and a.triggeredById or (a and a.ObjectId)),
              tostring(args and args.DamageAmount), args and args.IsCrit and 1 or 0, play.socket.gettime()))
          end)
          return original(a, b, ...)
        end
        textWrapped[wrapper] = true
        g[name] = wrapper
      end
    end
    local text = play.view and play.view.damageText
    for _, e in ipairs(text and text.log or {}) do
      if e.seq > textSeen then
        textSeen = e.seq
        textAppend(("view\t%d\t%s\t%s\t%s\t%s\t%d\t%s"):format(e.seq, e.own and "own" or tostring(e.k), tostring(e.tick),
          tostring(e.amount), tostring(e.src), e.crit and 1 or 0, tostring(e.id)))
      end
    end
  end

  -- Guardians in the view (docs/milestone.md §7, M0 G8): the unit entities of
  -- the newest snapshot whose retail EnemyData is a boss, with their puppet,
  -- written to view-boss.txt every 0.2 s:
  --   viewBoss tick=<t> inst=<i> room=<map> count=<n> screens=<this guest's ActiveScreens>
  --   boss k=<key> id=<authority id> n=<name> hp=<hp> mhp=<max> al=<alive> puppet=<id|none>
  local bossNext, bossLast = 0, nil
  local function probeBoss(play, now)
    if now < bossNext then return end
    bossNext = now + 0.2
    local view = play.view
    local snap = view and view.snaps and view.snaps[#view.snaps]
    local data = rom.game.EnemyData or {}
    local rows = {}
    for _, ent in ipairs(snap and snap.ents or {}) do
      local def = ent.c == "unit" and data[ent.n]
      if type(def) == "table" and def.IsBoss then
        local p = view.puppets and view.puppets.byKey[ent.k]
        rows[#rows + 1] = ("boss k=%s id=%s n=%s hp=%s mhp=%s al=%s puppet=%s"):format(tostring(ent.k), tostring(ent.id), tostring(ent.n), tostring(ent.hp),
          tostring(ent.mhp), tostring(ent.al ~= false), tostring(p and p.id or "none"))
      end
    end
    table.sort(rows)
    -- This guest's own retail screens (a run-clear screen of its own is D061-2).
    local screens = {}
    for name in pairs(type(rom.game.ActiveScreens) == "table" and rom.game.ActiveScreens or {}) do screens[#screens + 1] = tostring(name) end
    table.sort(screens)
    local puppets = 0
    for _ in pairs(view and view.puppets and view.puppets.byKey or {}) do puppets = puppets + 1 end
    local text = ("viewBoss tick=%s inst=%s room=%s count=%d screens=%s puppets=%d errors=%d held=%d\n"):format(tostring(snap and snap.tick),
      tostring(snap and snap.room and snap.room.inst), tostring(snap and snap.room and snap.room.name), #rows,
      #screens > 0 and table.concat(screens, ",") or "none", puppets, view and view.errors or 0, view and view.heldOnError or 0)
      .. (#rows > 0 and (table.concat(rows, "\n") .. "\n") or "")
    if text == bossLast then return end
    bossLast = text
    local file = io.open(probeRoot .. "view-boss.txt", "w")
    if file then file:write(text); file:close() end
  end

  -- Every enemy unit in the view (D058-7 scale readback, docs/scale.md): the
  -- unit entities of the newest snapshot with their health as this guest
  -- holds it and their puppet, written to view-units.txt every 0.2 s:
  --   viewUnits tick=<t> inst=<i> room=<map> count=<n> puppets=<n> errors=<n>
  --   unit k=<key> id=<authority id> n=<name> hp=<hp> mhp=<max> al=<alive> puppet=<id|none>
  local unitsNext, unitsLast = 0, nil
  local function probeUnits(play, now)
    if now < unitsNext then return end
    unitsNext = now + 0.2
    local view = play.view
    local snap = view and view.snaps and view.snaps[#view.snaps]
    local rows = {}
    for _, ent in ipairs(snap and snap.ents or {}) do
      if ent.c == "unit" then
        local p = view.puppets and view.puppets.byKey[ent.k]
        rows[#rows + 1] = ("unit k=%s id=%s n=%s hp=%s mhp=%s al=%s puppet=%s"):format(tostring(ent.k), tostring(ent.id), tostring(ent.n),
          tostring(ent.hp), tostring(ent.mhp), tostring(ent.al ~= false), tostring(p and p.id or "none"))
      end
    end
    table.sort(rows)
    local puppets = 0
    for _ in pairs(view and view.puppets and view.puppets.byKey or {}) do puppets = puppets + 1 end
    local text = ("viewUnits tick=%s inst=%s room=%s count=%d puppets=%d errors=%d\n"):format(tostring(snap and snap.tick),
      tostring(snap and snap.room and snap.room.inst), tostring(snap and snap.room and snap.room.name), #rows, puppets, view and view.errors or 0)
      .. (#rows > 0 and (table.concat(rows, "\n") .. "\n") or "")
    if text == unitsLast then return end
    unitsLast = text
    local file = io.open(probeRoot .. "view-units.txt", "w")
    if file then file:write(text); file:close() end
  end

  function Play:step(game, menuOpen)
    probeStep(self, game, menuOpen)
    local okBoss, errBoss = pcall(probeBoss, self, self.socket.gettime())
    if not okBoss then probeAppend("error	boss " .. tostring(errBoss)) end
    local okUnits, errUnits = pcall(probeUnits, self, self.socket.gettime())
    if not okUnits then probeAppend("error\tunits " .. tostring(errUnits)) end
    local okText, errText = pcall(probeText, self)
    if not okText then probeAppend("error\ttext " .. tostring(errText)) end
    local now = self.socket.gettime()
    if now >= nextRead then
      nextRead = now + 0.1
      local ok, err = pcall(probeRun, self)
      if not ok then probeAppend("error\t" .. tostring(err)) end
    end
  end
end
-- END tools/trace/view-probe.lua
