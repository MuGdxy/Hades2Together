-- Single authoritative config key lists shared by main.lua (hot-reload) and
-- authority/web.lua (status summary). Exposed via metatable so pairs(config)
-- only iterates real config fields.
local CONFIG_KEYS = {
  reload = {
    "exitVoteSeconds", "runClearSeconds", "worldBuySeconds",
    "roomSyncTimeout", "roomSyncIdleSeconds", "cutsceneTimeout",
    "followTimeout", "presenceSuspectSeconds", "presenceOfflineSeconds",
    "connectSeconds", "welcomeSeconds", "talkAutoTimeout",
    "diagnostics", "scale", "webEnabled", "webBind", "webPort",
    "authorityPresentation", "headlessAudioStub", "headlessUpdatePump",
    "aggroLastAttacker", "seatContextRepresentative",
    "seatAppearance", "seatRing",
    "scatterConeDeg", "scatterHeadingJitterDeg",
    "steamEnabled", "steamVirtualPort", "steamLobbyType",
  },
  summary = {
    "role", "bindAddress", "playerPort", "transport",
    "steamEnabled", "steamVirtualPort", "steamLobbyType", "steamHostId", "steamAutoLobby",
    "webEnabled", "webBind", "webPort",
    "maxPlayers", "exitVoteSeconds", "runClearSeconds", "worldBuySeconds",
    "roomSyncTimeout", "roomSyncIdleSeconds", "cutsceneTimeout",
    "followTimeout", "presenceSuspectSeconds", "presenceOfflineSeconds",
    "connectSeconds", "welcomeSeconds", "talkAutoTimeout",
    "authorityPresentation", "headlessAudioStub", "headlessUpdatePump",
    "h2tSaveEnabled", "h2tSaveRestore",
    "diagnostics", "seatContextRepresentative", "aggroLastAttacker",
    "scatterConeDeg", "scatterHeadingJitterDeg",
  },
}

local cfg = {
  enabled = true,
  -- serve: the authority (a dedicated server: it sits nobody, D048/D049/D060-5).
  -- play: a player; sends input and presents the authority's snapshots. The
  -- host runs one serve process and plays in a play process like everyone.
  role = "play",
  playerPort = 27780, -- Shared by play and the live authority. false disables player networking.
  bindAddress = "127.0.0.1", -- Set to the authority's LAN address for remote players.
  serverAddress = "127.0.0.1", -- play connects here.
  -- D108: Steam Lobby + Friends Invite + Valve SDR relay transport.
  -- transport = "tcp" (default) | "steam". When steamEnabled is true and Steam
  -- is logged in, the authority also listens on Steam P2P (steamVirtualPort) so
  -- local loopback clients and remote Steam friends can connect simultaneously.
  -- Degrades 100% transparently to TCP when Steam is absent or offline.
  transport = "tcp",
  steamEnabled = true,
  steamVirtualPort = 0,
  steamLobbyType = "friends_only", -- "friends_only" | "private" | "public"
  steamHostId = nil, -- optional host steamId64 string when transport == "steam"
  steamAutoLobby = false, -- authority creates a Steam lobby automatically on startup when true
  allowWatch = false, -- Test only: accept seatless read-only view connections (tools/trace).
  playerName = "Player",
  maxPlayers = 4,
  -- D039: seconds an exit vote waits for every seat before it times out
  -- (authority; a reload applies it to votes started afterwards).
  exitVoteSeconds = 30,
  -- D061-2: seconds the run-clear screen waits after the first seat closes (nil = exitVoteSeconds).
  runClearSeconds = nil,
  -- perseat: a pending world purchase (buy start) not confirmed by every online seat is cancelled after this (timeout protection, D079).
  worldBuySeconds = 60,
  -- D083: the authority's own save (hack/h2t_save.lua) at every retail autosave moment, and its restore
  -- once per authority start. h2tSaveDir: nil = <USERPROFILE>\Hades2Together (never under Saved Games).
  h2tSaveEnabled = true,
  h2tSaveRestore = true,
  h2tSaveDir = nil,
  -- D036: seconds the room-entry barrier waits for every seat's roomReady.
  roomSyncTimeout = 30,
  -- D093/D079: timeout protection (seconds) for locking cutscene barriers.
  cutsceneTimeout = 60,
  -- D079 guard: seconds without any player server step before a held room start is
  -- released (reason "server idle"). A stalled authority keeps the hold; a closed
  -- player server releases it at once (reason "server closed").
  roomSyncIdleSeconds = 30,
  -- Guest view: seconds a map follow may load before it fails and is retried
  -- (below roomSyncTimeout, so the retry can still make the same room).
  followTimeout = 20,
  -- Authority seat presence (D080, protocol/presence.lua): seconds since the
  -- last frame of a seat's upstream stream (a play client sends one per
  -- network step) before the seat is suspect (still online, readback only)
  -- and offline (it leaves votes, gatherings and barriers; its connection is
  -- closed). Timeout protection only (D079); a closed connection is offline at once.
  -- D079 guard: seconds a player connect may take before it fails (net/tcp.lua); the
  -- connect ends on its own signal, this only bounds a server that never answers.
  connectSeconds = 10,
  -- D079 guard: seconds a connected player waits for the authority's welcome before it reconnects.
  welcomeSeconds = 20,
  presenceSuspectSeconds = 3,
  presenceOfflineSeconds = 10,
  -- D055: built-in non-blocking HTTP status & ops panel on the authority (role == "serve").
  -- play clients never listen. webPort = false disables it; webBind defaults to loopback.
  webEnabled = true,
  webBind = "127.0.0.1",
  webPort = 27781,
  -- Guest diagnostics (view-status.txt: view, own seat, puppet and gate
  -- readbacks, every 0.25 s). Off in the release; the test package plugins
  -- (tools/dual/plugin.ps1) turn it on. A reload rereads it.
  diagnostics = false,
  -- Context of Lua tasks with no subject (D049): "lowest-live" or a seat number.
  seatContextRepresentative = "lowest-live",
  -- D047 P5 enemy targets (hack/aggro.lua): the chance an enemy picks the seat
  -- that last damaged it at a decision; otherwise another live seat, uniformly.
  aggroLastAttacker = 0.8,
  -- D078 (debug switch): the authority shows nothing at run time; true runs the
  -- stock display of a shared dialogue on the authority window too (its
  -- dialogue box, screen, line presentation functions). World state is the
  -- same either way (tests/dialogue_stock.lua runs both).
  authorityPresentation = false,
  -- D111 (M5.2 headless authority): when true (or when engine /DisableAudio=true
  -- is active on the authority), synthesize a non-zero speechId whenever retail
  -- PlaySpeech returns 0 and notify waitUntil(line.Cue) on the next frame so
  -- AudioLogic.lua:840-905 preserves SpeechRecord / PostLineFunctionName semantics.
  -- Default false: 100% zero behavior change for normal clients.
  headlessAudioStub = false,
  -- D111 (M5.2 headless authority): when true (or when native h2t_headless_status()
  -- reports appUpdatePump=true) and rom.data.h2t_headless_on_update is available,
  -- bind the authority frame() pump to App::Update instead of add_always_draw_imgui.
  -- Default false: 100% backward compatible with add_always_draw_imgui.
  headlessUpdatePump = false,
  -- D079: seconds a shared dialogue's auto line waits for its reporting window
  -- (the initiator, else the representative seat) before the authority moves
  -- it on (timeout guard, readback auto-timeout). Not a presentation time.
  talkAutoTimeout = 30,
  -- D058-7 (user): enemy difficulty by the number of online players, a non-retail
  -- rule applied on the authority to the retail data (hack/enemy_scale.lua,
  -- docs/scale.md). Entry n is the factor for n online players (more players than
  -- entries: the last entry). hp multiplies enemy and guardian health and armor;
  -- damage multiplies their hits on heroes. D086: a battle's factor is fixed at its
  -- start (the encounter start) and kept for every enemy of it; joins and leaves
  -- during a battle change nothing. A reload rereads it (next battle).
  -- D120 seat looks (client/appearance.lua): the authority's default per seat, a
  -- list of { costume = "default"|"arachne_a".."arachne_h", tint = name|"#RRGGBB"|{r,g,b[,a]} };
  -- seat n takes entry ((n - 1) % #list) + 1. nil = Appearance.SEAT_DEFAULTS (8 distinct
  -- looks). The CLI `appearance <seat> ...` overrides a seat; a retail costume trait wins.
  seatAppearance = nil,
  -- D120 (each window): the seat's foot ring under every hero; false = outline and texture only.
  seatRing = true,
  -- D125: forward scatter cone total angle (degrees; default 160 => +/-80 deg
  -- half-angle) and rotation-invariant per-seat final heading randomization
  -- (+/-20 deg around original facing; 0 disables jitter).
  scatterConeDeg = 160,
  scatterHeadingJitterDeg = 20,
  scale = {
    enabled = true,
    hp = { 1.0, 1.5, 2.0, 2.5 },
    damage = { 1.0, 1.0, 1.0, 1.0 },
  },
}

return setmetatable(cfg, { __index = { KEYS = CONFIG_KEYS } })
