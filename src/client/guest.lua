-- The guest's per-frame pipeline (every play client, docs/guest-view.md):
-- network step, follow watchdog, view update and follow, own seat (local pad,
-- reconciliation, HUD) and the diagnostics file. It lives in its own module
-- so a hot reload (dual/trio reload) changes it like any other module; only
-- src/reload.lua, the coordinator that calls it, needs a restart (audit B #8).
--
-- The live states (view, own seat, puppets, exit prompt, gate) outlive a
-- reload. On the first frame of a new load every one of them is migrated to
-- the new modules' fields (src/migrate.lua) before anything reads it.

local Migrate = import("migrate.lua")
local HubLocal = import("client/hub_local.lua")
local TalkLocal = import("client/talk_local.lua")
local CutscenePlay = import("client/cutscene_play.lua")
local CutsceneView = import("client/cutscene_view.lua")
local RoomIntro = import("client/room_intro.lua")
local PresMirror = import("client/pres_mirror.lua")
local BossBar = import("client/boss_bar.lua")
local VoiceSubtitles = import("client/voice_subtitles.lua")
local NetHud = import("client/net_hud.lua")

local Guest = {}
Guest.STATE_SCHEMA = 1 -- resident state schema (src/reload.lua): the guest pipeline state (Guest.migrate)

Guest.NET_PERIOD = 1 / 30 -- seconds between network steps (30.0 Hz: exact harmonic of 60 FPS authority & 30 FPS AI guest)
Guest.STATUS_PERIOD = 0.25 -- seconds between view-status.txt writes (config.diagnostics)

function Guest.new()
  return { nextNet = 0, nextStatus = 0, viewError = nil, ownError = nil, netError = nil, generation = nil,
    migrations = 0, configError = nil, inputError = nil }
end

-- The pipeline state itself and the client's live states, once per load.
function Guest.migrate(state, ctx)
  local added = Migrate.fill(state, Guest.new())
  local play, m = ctx.play, ctx.modules
  if play then
    if play.view and m.View and m.View.migrate then added = added + m.View.migrate(play.view) end
    if play.own and m.Own and m.Own.migrate then added = added + m.Own.migrate(play.own, ctx.config) end
  end
  if ctx.gateState and m.Gate and m.Gate.migrate then added = added + m.Gate.migrate(ctx.gateState) end
  state.generation = ctx.generation
  state.migrations = (state.migrations or 0) + added
  return added
end

local function warn(ctx, state, key, label, ok, err)
  if not ok and err ~= state[key] then ctx.log.warning("[Hades2Together] " .. label .. ": " .. tostring(err)) end
  state[key] = not ok and err or nil
end

local function makePadDriver(game)
  if type(game) ~= "table" or type(game.LocalPadReady) ~= "function" or type(game.DriveLocalPad) ~= "function" then
    return nil
  end
  return {
    ready = function() return game:LocalPadReady() end,
    drive = function(mx, my, seq) return game:DriveLocalPad(mx, my, seq) end,
  }
end

local function updateLocalPad(own, game, needsLocalPad)
  if needsLocalPad then
    local padOk, phase, applied = pcall(game.UpdateLocalPad, game)
    own.padPhase = padOk and phase or ("error: " .. tostring(phase))
    own.padApplied = padOk and applied or nil
  else
    own.padPhase = "human-native"
    own.padApplied = nil
  end
end

local function stepAgentBridge(state, ctx, play, aiLocked, now)
  if not aiLocked or not play then return end
  if type(play.ensureAgentBridge) == "function" then play:ensureAgentBridge() end
  local bridge = play.agentBridge
  if not bridge then return end
  local g = ctx and ctx.g or nil
  local loading = ctx and ctx.gateState and ctx.gateState.following
  if play.view and type(g) == "table" then
    local hubName = type(g.CurrentHubRoom) == "table" and g.CurrentHubRoom.Name or nil
    local runRoom = type(g.CurrentRun) == "table" and g.CurrentRun.CurrentRoom or nil
    play.view.loadedRoomName = (not loading and type(runRoom) == "table" and runRoom.Name) or hubName or nil
  end
  local snaps = play.view and play.view.snaps
  local newest = snaps and snaps[#snaps] or nil
  local ok, err = pcall(bridge.step, bridge, play, play.client, newest, now, g)
  warn(ctx, state, "bridgeError", "agent bridge", ok, err)
end

local function pauseMenuOpen(ctx)
  local data = (ctx and ctx.data) or (type(rom) == "table" and rom.data or nil)
  if type(data) ~= "table" or type(data.h2t_is_pause_menu_open) ~= "function" then
    return false
  end
  local ok, open = pcall(data.h2t_is_pause_menu_open)
  return ok and open == true
end

-- One draw frame. ctx: g (stock game), play (client/play.lua object), game
-- (the play side Game), gateState, modules (the active Gate, GateStatus,
-- View, Own), config, log (rom.log: warnings only), puppetReport (the
-- coordinator's info logger for puppets), gui, data, generation (reload count), now.
function Guest.frame(state, ctx)
  if state.generation ~= ctx.generation then Guest.migrate(state, ctx) end
  local g, play, game, gateState, m, now = ctx.g, ctx.play, ctx.game, ctx.gateState, ctx.modules, ctx.now
  local aiLocked = (ctx.config and ctx.config.aiCompanion == true)
    or (play ~= nil and type(play.isAiLocked) == "function" and play:isAiLocked())
  local needsLocalPad = aiLocked or (play ~= nil and play.scriptSample ~= nil)
    or (ctx.config ~= nil and ctx.config.diagnostics == true)
  local modalOpen = m.GuestUi and m.GuestUi.modalOpen(play.view) or false
  local pauseOpen = pauseMenuOpen(ctx)
  local menuOpen = (not aiLocked) and ((ctx.gui and ctx.gui.is_open and ctx.gui.is_open()) or modalOpen or pauseOpen) or false
  if now >= state.nextNet then
    if state.nextNet == 0 or now - state.nextNet > 0.25 then
      state.nextNet = now + Guest.NET_PERIOD
    else
      state.nextNet = state.nextNet + Guest.NET_PERIOD
    end
    local ok, err = pcall(play.step, play, game, menuOpen)
    warn(ctx, state, "netError", "player network failed", ok, err)
  elseif type(play.pollIncoming) == "function" then
    local ok, err = pcall(play.pollIncoming, play)
    warn(ctx, state, "netError", "player network failed", ok, err)
  end
  -- The puppet log is the coordinator's (ctx.puppetReport, src/reload.lua).
  -- A closure here that only calls an upvalue has no _ENV, and Hell2Modding's
  -- rom.log.* then raises "Optional has no value" (purge-1 regression: every
  -- view frame failed, no puppet drawn). A report from an earlier copy is replaced.
  if play.view.puppets.report ~= ctx.puppetReport then play.view.puppets.report = ctx.puppetReport end
  if gateState and play.view.puppets.gate ~= gateState then play.view.puppets.gate = gateState end
  -- Audit B #9: a follow that loads too long fails, is reported and retried.
  if gateState then
    -- Hidden local spawns of an earlier frame are destroyed now (D079: by frame, not by a wait).
    local framed, frameFailure = pcall(m.Gate.frame, gateState, g)
    if not framed then ctx.log.warning("[Hades2Together] guest gate frame: " .. tostring(frameFailure)) end
    -- D136 S2: pure unidirectional room visual projection Visual = f(State) on the draw pass.
    if ctx.headless ~= true and type(m.Gate.projectRoomVisuals) == "function" then
      local projOk, projErr = pcall(m.Gate.projectRoomVisuals, gateState, g)
      if not projOk then ctx.log.warning("[Hades2Together] guest room visual projection: " .. tostring(projErr)) end
    end
    local watched, failure = pcall(m.Gate.watchFollow, gateState, g, now, ctx.config.followTimeout)
    if not watched then ctx.log.warning("[Hades2Together] guest view follow watch: " .. tostring(failure)) end
  end
  -- D095: attach coroutine-scoped cutscene replay hooks onto the guest gate registry.
  if gateState and gateState.installed and play.view then
    play.view.cutscenePlay = play.view.cutscenePlay or CutscenePlay.new()
    if play.view.cutscenePlay.attachedHooks ~= gateState.hooks or play.view.cutscenePlay.attachedGen ~= ctx.generation then
      local okAttach, errAttach = pcall(CutscenePlay.attach, gateState, g, play.view.cutscenePlay)
      if okAttach then
        play.view.cutscenePlay.attachedGen = ctx.generation
      else
        warn(ctx, state, "cutsceneAttachError", "cutscene play hooks", false, errAttach)
      end
    end
  end
  local loading = gateState and gateState.following
  -- The Crossroads local mode (D068, client/hub_local.lua): while local, the
  -- view neither follows nor draws the authority room and the own seat does
  -- not reconcile (the local Crossroads is this seat's own).
  play.view.hub = play.view.hub or HubLocal.new()
  local hubOk, localMode = pcall(HubLocal.frame, play.view.hub, play.view, g, m.Gate, gateState)
  warn(ctx, state, "hubError", "crossroads local mode", hubOk, localMode)
  if hubOk and localMode then
    -- Release any residual H2TOwnSeat block/pause state when returning to Crossroads local mode (e.g. after death).
    local own = play.own
    if own and (own.blocked or own.blockMode) and m.Own and type(m.Own.release) == "function" then
      local heroId = game and type(game.HeroId) == "function" and game:HeroId() or nil
      pcall(m.Own.release, own, g, makePadDriver(game), heroId, now)
    end
    -- The authority room's events are not played while local.
    play.view.events = {}
    if play.view.roomIntro then RoomIntro.cancel(play.view.roomIntro, g, "hub_local") end
    if play.view.presMirror then PresMirror.cleanup(play.view.presMirror, g, "hub_local") end
    if play.view.bossBar and (play.view.bossBar.shown or next(play.view.bossBar.bars or {}) ~= nil) then
      BossBar.clear(play.view.bossBar, g)
    end
    -- A shared dialogue (a main story sync point, hub H7, §4) and hub-entry
    -- cutscenes (D095: StartDeathLoopPresentation / HubPostCreditsStartPresentation):
    -- this window presents them in its own Crossroads from the newest snap2.
    local newest = play.view.snaps[#play.view.snaps]
    if newest and newest.room then
      local names = m.View.names and m.View.names(newest) or nil
      if m.DialogueView then
        play.view.talkView = play.view.talkView or m.DialogueView.new()
        local okTalk, talkErr = pcall(m.DialogueView.update, play.view.talkView, g, newest.room.dlg, play.seat, now, play.view.newestAt,
          names, play.view.talk)
        if okTalk then pcall(m.DialogueView.updateGather, play.view.talkView, g, newest.room.gat, play.seat, names) end
        warn(ctx, state, "talkLocalError", "shared dialogue in local mode", okTalk, talkErr)
      end
      play.view.cutscenePlay = play.view.cutscenePlay or CutscenePlay.new()
      local okCp, errCp = pcall(CutscenePlay.update, play.view.cutscenePlay, g, newest.room.cut, play.seat, play.view.cutscene,
        newest.room.inst, { localMode = true, hubMode = play.view.hub.mode, loading = loading })
      warn(ctx, state, "cutscenePlayError", "hub cutscene replay", okCp, errCp)
      play.view.cutsceneView = play.view.cutsceneView or CutsceneView.new()
      local okCv, errCv = pcall(CutsceneView.update, play.view.cutsceneView, g, newest.room.cut, play.seat, now, play.view.newestAt,
        names, play.view.cutscene, newest.room.inst, function() CutscenePlay.cancel(play.view.cutscenePlay, g, "skipped") end)
      warn(ctx, state, "cutsceneViewError", "hub cutscene view", okCv, errCv)
    end
    if not loading and play.view then
      play.view.voiceSubtitles = play.view.voiceSubtitles or VoiceSubtitles.new()
      local okSub, subErr = pcall(VoiceSubtitles.update, play.view.voiceSubtitles, g, play.view.partyVoice, now, "hub_local")
      warn(ctx, state, "voiceSubtitlesError", "voice subtitles", okSub, subErr)
      play.view.netHud = play.view.netHud or NetHud.new()
      local okHud, hudErr = pcall(NetHud.update, play.view.netHud, g, play, now, "hub_local", ctx.config.showNetHud ~= false)
      warn(ctx, state, "netHudError", "net hud", okHud, hudErr)
    end
    -- D101: keep the local native gamepad channel alive in Crossroads local
    -- mode (drives local own-input joystick/Use and unlocks native H2TGuest
    -- peer units without running dungeon View.update or Own.reconcile).
    if own and play.view.hub.mode == "local" then
      updateLocalPad(own, game, needsLocalPad)
      if not aiLocked and not pauseOpen and type(game.SampleLocalControls) == "function" then
        local inputOk, inputErr = pcall(game.SampleLocalControls, game)
        warn(ctx, state, "inputError", "own seat input", inputOk, inputErr)
      elseif (aiLocked or pauseOpen) and game.localControls then
        game.localControls.taps = nil
      end
    end
    if not loading and play.view then
    play.view.netHud = play.view.netHud or NetHud.new()
    local hudInst = play.view.snaps[#play.view.snaps] and play.view.snaps[#play.view.snaps].room and play.view.snaps[#play.view.snaps].room.inst or "dungeon"
    local okHud, hudErr = pcall(NetHud.update, play.view.netHud, g, play, now, hudInst, ctx.config.showNetHud ~= false)
    warn(ctx, state, "netHudError", "net hud", okHud, hudErr)
  end
  stepAgentBridge(state, ctx, play, aiLocked, now)
    if ctx.config.diagnostics == true and now >= state.nextStatus then
      state.nextStatus = now + Guest.STATUS_PERIOD
      Guest.publish(state, ctx)
    end
    return
  end
  local room = g.CurrentRun and g.CurrentRun.CurrentRoom
  local updated, reason = pcall(m.View.update, play.view, g, now, play.seat, game:HeroId(),
    not loading and room and room.Name or nil)
  if updated and reason and gateState and not loading then
    local followed, failure = pcall(m.Gate.follow, gateState, g, reason, now, play.view.follow)
    if not followed then ctx.log.warning("[Hades2Together] guest view follow: " .. tostring(failure)) end
  end
  if not updated and reason ~= state.viewError and play.view.errorTrace then
    ctx.log.warning("[Hades2Together] guest view trace: " .. tostring(play.view.errorTrace))
  end
  warn(ctx, state, "viewError", "guest view", updated, reason)
  -- D075: this seat's private dialogue, played here with the stock narrative.
  if play.view.talkLocal and play.client then
    local client = play.client
    -- One uplink per seat (a reload keeps the live objects: link them here).
    play.view.uplink = play.view.uplink or play.view.talkLocal.uplink
    play.view.talkLocal.uplink = play.view.uplink
    local mpApi = play.mpApi or (client and client.mpApi) or (play.view and play.view.mpApi)
    local talkOk, talkErr = pcall(TalkLocal.frame, play.view.talkLocal, g,
      function(msg)
        local t = type(msg) == "table" and msg.t or nil
        if type(mpApi) == "table" then
          if (t == "seatDelta" or t == "seatCommit") and type(mpApi.seatUplink) == "function" then
            return mpApi.seatUplink(msg)
          elseif type(mpApi.talkLocal) == "function" then
            return mpApi.talkLocal(msg)
          end
        end
        return nil, "mp_api_unavailable"
      end, m.Gate, gateState, play.view.puppets)
    warn(ctx, state, "talkError", "private dialogue", talkOk, talkErr)
  end
  local own = play.own
  if own then
    -- The own seat (client/own_seat.lua): the local stock pad sampler, then
    -- reconciliation and HUD against the newest aligned snapshot.
    updateLocalPad(own, game, needsLocalPad)
    local view = play.view
    -- Real device press edges between two input samples (audit B #2) and the
    -- local hero built by the seat's configuration (hack/own_config.lua).
    local ownPauseOpen = pauseMenuOpen(ctx)
    if not aiLocked and not ownPauseOpen and type(game.SampleLocalControls) == "function" then
      local inputOk, inputErr = pcall(game.SampleLocalControls, game)
      warn(ctx, state, "inputError", "own seat input", inputOk, inputErr)
    elseif (aiLocked or ownPauseOpen) and game.localControls then
      game.localControls.taps = nil
    end
    local started = not loading and room and room.H2TGuestStarted == true
    local cfgOk, cfgErr = pcall(game.UpdateOwnConfig, game, view.ownConfig, now, started)
    warn(ctx, state, "configError", "own seat configuration", cfgOk, cfgErr)
    pcall(m.Own.localActions, own, game:LocalWeaponFires())
    local newest = view.snaps[#view.snaps]
    local aligned = newest and not loading and room and newest.room.name == room.Name
      and view.alignedInst == newest.room.inst and newest or nil
    local padDriver = makePadDriver(game)
    -- Re-evaluate modalOpen after m.View.update so BoonMenu/RunClearView opening on
    -- this frame immediately switches Own.frame to combat-only block (never AddInputBlock).
    local ownModalOpen = m.GuestUi and m.GuestUi.modalOpen(play.view) or false
    local ownMenuOpen = (not aiLocked) and ((ctx.gui and ctx.gui.is_open and ctx.gui.is_open()) or ownModalOpen or ownPauseOpen) or false
    local ownOk, ownErr = pcall(m.Own.frame, own, g, now, aligned, play.seat, game:HeroId(),
      ownMenuOpen, view,
      function(values) return game:ApplyOwnHud(values) end, padDriver)
    warn(ctx, state, "ownError", "own seat", ownOk, ownErr)
  end
  if not loading and play.view then
    play.view.netHud = play.view.netHud or NetHud.new()
    local hudInst = play.view.snaps[#play.view.snaps] and play.view.snaps[#play.view.snaps].room and play.view.snaps[#play.view.snaps].room.inst or "dungeon"
    local okHud, hudErr = pcall(NetHud.update, play.view.netHud, g, play, now, hudInst, ctx.config.showNetHud ~= false)
    warn(ctx, state, "netHudError", "net hud", okHud, hudErr)
  end
  stepAgentBridge(state, ctx, play, aiLocked, now)
  if ctx.config.diagnostics == true and now >= state.nextStatus then
    state.nextStatus = now + Guest.STATUS_PERIOD
    Guest.publish(state, ctx)
  end
end

-- view-status.txt (config.diagnostics): the view, own seat and gate lines.
function Guest.publish(state, ctx)
  local play, m = ctx.play, ctx.modules
  local extra = { "connection=" .. tostring(play.connection) .. " seat=" .. tostring(play.seat),
    ("guestPipeline generation=%s migrations=%d"):format(tostring(state.generation), state.migrations or 0) }
  if ctx.game and ctx.game.SavedGamesRedirectLine then
    local okRedir, redirLine = pcall(ctx.game.SavedGamesRedirectLine, ctx.game)
    if okRedir and type(redirLine) == "string" then extra[#extra + 1] = redirLine end
  end
  -- D088: the player's own closure file (client/closure_file.lua, Play:closureStep).
  local c = play.closure
  if c then
    local w, a = c.written, c.ack
    extra[#extra + 1] = ("closureFile state=%s sentId=%s sentBytes=%s sentDigest=%s ack=%s path=%s bytes=%s digest=%s keys=%s dir=%s why=%s"):format(
      tostring(c.state), tostring(c.id or "none"), tostring(c.bytes or "none"), tostring(c.digest or "none"),
      a and ("%s:applied=%d:refused=%d:dropped=%d"):format(a.result, a.applied, a.refused, a.dropped) or "none",
      tostring(w and w.path or "none"):gsub("%s", "_"), tostring(w and w.bytes or "none"), tostring(w and w.digest or "none"),
      tostring(w and w.keys or "none"), tostring(w and w.dir or "none"), tostring(c.why or c.pending or "none"):gsub("%s", "_"))
  end
  if play.view.hub then pcall(HubLocal.lines, play.view.hub, ctx.g, extra) end
  if state.viewError then
    extra[#extra + 1] = "viewError=" .. tostring(state.viewError):gsub("[%z\1-\31\127]", " "):sub(1, 200)
    if play.view.errorTrace then extra[#extra + 1] = "viewErrorTrace=" .. tostring(play.view.errorTrace):gsub("[%z\1-\31\127]+", " | "):sub(1, 600) end
  end
  if play.own then
    pcall(m.Own.lines, play.own, ctx.now, extra)
    local game = ctx.game
    if game and game.OwnConfigLine then
      local ok, line = pcall(game.OwnConfigLine, game)
      extra[#extra + 1] = ok and line or ("ownConfig error=" .. tostring(line):gsub("%s", "_"):sub(1, 160))
    end
    if game and game.GuestHudLine then
      local ok, line = pcall(game.GuestHudLine, game)
      extra[#extra + 1] = ok and line or ("guestHud error=" .. tostring(line):gsub("%s", "_"):sub(1, 160))
    end
    if state.configError then extra[#extra + 1] = "configError=" .. tostring(state.configError):gsub("[%z\1-\31\127]", " "):sub(1, 200) end
    if state.inputError then extra[#extra + 1] = "inputError=" .. tostring(state.inputError):gsub("[%z\1-\31\127]", " "):sub(1, 200) end
    if state.ownError then extra[#extra + 1] = "ownError=" .. tostring(state.ownError):gsub("[%z\1-\31\127]", " "):sub(1, 200) end
  end
  return pcall(m.View.publish, (os.getenv("USERPROFILE") or ".") .. "\\Hades2Together\\view-status.txt",
    play.view, ctx.g, m.GateStatus, ctx.gateState, extra)
end

return Guest
