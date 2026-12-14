# Changelog

## 0.2.2 (2026-12-14)

- **Vanilla Night 1 & Direct Save Boot Flow (`src/hack/h2t_save.lua`, `src/hack/guest_gate.lua`, `src/reload.lua`, `launcher/crates/h2t-core/`)**:
  - Brand-new co-op room saves now boot directly into vanilla Night 1 (`F_Opening01`), removing the `Hub_PreRun` jump hack.
  - Existing saves resolve their saved map in `h2t-core` (`H2T_BOOT_MAP`) and launch both authority and guests with `/DirectLoad=<saved_map>` for single-step zero-flash restoration.
- **Full Co-op Save CLI & Live `authWeb` Inspection (`launcher/crates/h2t-core/src/save.rs`, `launcher/crates/h2t-cli/src/main.rs`)**:
  - Added `h2t save show`, `rename`, `clone`, `export`, and `import` with Zip-Slip, foreign-entry, D040 `Saved Games` isolation, and `h2t-graph` snapshot validation, plus live `authWeb` subcommands `h2t save status`, `now`, and `digests`.
- **3-Chapter Co-op Save E2E & OBS Showcase Recorder (`tools/media/record_save_showcase.py`, `tests/test_record_save_showcase.py`)**:
  - Added a CLI-driven 3-chapter save verification and dual-window OBS recording pipeline with `LogOutput.log*` scanning, D040 manifest diffing, and `ffmpeg` title-card stitching into `save-showcase.mp4` + `report.json`.
- **Native Engine AI Pathfinding & Legacy Navigation/Lua Purge (`src/client/own_seat.lua`, `src/client/agent_bridge.lua`, `tools/player/`)**:
  - Routed AI point-to-point and Crossroads hub navigation (`follow_ally`, `goto_target`) through native engine `nav_point` (`Move`), reserving virtual stick inputs strictly for combat maneuvering and fixing combat stick `Move` parameters and `HubLocal` nav handoff.
  - Purged legacy joystick navigation fallbacks, `allow_engine_nav` shims, escape/taboo circling hacks, dead `localPad`/`padDriver` code, and the deprecated `UiHelper.tagCoroutine` no-op shim (net `1,500+` lines removed across Lua & Python).
- **Vanilla Single-Hero Camera Restoration (`src/hack/camera.lua`, `src/client/view.lua`)**:
  - Deleted guest and authority frame-all camera pull hacks, `guestFrameAllCamera`, and `Duration = 0` hold-flicker resets so guest windows run 100% vanilla single-hero follow (`story.only` remembrance focus preserved with smooth `0.4s` restore).
- **Standardized Voice PTT (`V` + `DPAD_DOWN`) & Human `voice_companion` (`tools/player/voice_io.py`, `party_voice_bus.py`, `launcher/`)**:
  - Locked default PTT keys to keyboard `V` and gamepad `DPAD_DOWN`, removed the redundant `ptt_key` compat field, automatically launched standalone `voice_companion` for human-only co-op rooms (`with_client && !with_ai`), and added localized PTT hotkey hints and `voice_companion` role labels in the launcher UI.

## 0.2.1 (2026-12-13)

- **Multiplayer Room Save Reload Crash Fix (`src/hack/h2t_save.lua`)**:
  - Fixed a fatal reload crash (`PatchLogic.lua:1064: attempt to get length of field 'Traits' (a nil value)`) when resuming a co-op room save written naturally by `UseEscapeDoor` (`StartOver -> StartNewRun -> RequestSave`): `Game:H2TSave` now preserves the freshly created `CurrentRun.Hero` when `CurrentRun ~= s.run` before `SeatContext.refresh` runs, instead of swapping in the stale `PrevRun.Hero` whose `Traits` table was stripped by `EndRun -> StripRunHistoryForSave()`.
  - Added regression coverage in `tests/h2t_save.lua` and verified end-to-end across live 3-process natural run departure (`Hub_PreRun -> F_Opening01`), full shutdown, and restart reload with D040 zero-touch `Saved Games` isolation.
- **Launcher Room Save UI Polish (`launcher/ui/styles.css`)**:
  - Added `#simple-new-save-wrap[hidden]` to the `display: none !important` rule so the "New Save Name" input stays cleanly hidden when selecting an existing room save.

## 0.2.0 (2026-12-09)

- **Source-Symmetric v0.2.0 Co-op Core & 3-Lane Binary Wire (D137)**:
  - Integrated unified Layer-1 input translation (`src/input/phi.lua`), pad-less client seat prediction (`src/client/predictor.lua`), and authoritative bilateral PvE combat & damage/dash-i-frame adjudication (`src/authority/adjudicate.lua`) over 3-lane `BinWire` (`src/protocol/bin_wire.lua`, `src/protocol/net_budget.lua`).
  - Consolidated multiplayer modules under `src/multiplayer/`, upgraded witness-validated hook dispatch (`src/core/hooks.lua`), enforced retail `PlayerWeapons.sjson` cast root/self-slow physics, and added a flicker-free double-buffered latency HUD (`src/client/net_hud.lua`).
- **Native Locomotion, Smooth Portal Transitions & Live HUD HP/Mana Sync**:
  - Drove local and remote heroes via native C++ `Move`, `WeaponBlink`, `HasLineOfSight(StopsUnits)`, and `InvisibleTarget` `IsLocationBlocked` collision probes—eliminating `RoomEntranceStandard` doorway rock twitches, entry drift, and remote ally stop-and-go stutter via 60 Hz sampling and `LocalHeroVelocity` continuity.
  - Restored real-time on-screen `Game:ApplyOwnHud` HP/Mana updates synchronized with authoritative combat damage.
- **Resident AI Companion IPC, Crossroads Prophecies & NPC Dialogues**:
  - Added resident MCP/TCP `player_daemon` IPC (`tools/player/player_daemon.py`, `mcp_stdio.py`), compact 4-line spatial briefings (`briefing.py`), native `QuestLog` prophecy claims and NPC dialogue inspection/actions (`src/client/bridge_ui.lua`), and parameter-free A\* obstacle & tangential flank routing (`navigator.py`, `motor_control.py`).
  - Bundled `agent-tools/player` directly inside the Windows NSIS installer and portable launcher archive.

## 0.1.9 (2026-12-04)

- **Out-of-the-Box Working AI Teammate & Local Loopback Fix (D134)**:
  - Fixed AI teammate `Hades2.exe` getting stuck on the title/login screen by adding `/DirectLoad=F_Reprieve01`, `/DirectLoadShell=false`, `/AutoAdvanceNarration=true`, non-blocking diagnostic flags, and `H2T_HEADLESS_NO_MINIMIZE_PAUSE=1` in `build_ai_client_args`.
  - Fixed Steam-mode local loopback connection in `assemble_launch_plan`: the host's local `client-host` and local `ai-guest` now always connect to the local authority via `transport = "tcp"` (`127.0.0.1:<playerPort>`, `steamEnabled = false`) instead of attempting to Steam-SDR-connect to their own Steam account, while the authority keeps dual TCP + Steam SDR active for remote Steam friends.
  - Added a built-in pure-player AI companion driver (`src/client/ai_companion.lua`) enabled automatically on `ai-guest` instances (`config.aiCompanion = true`): reads only its own synced view snapshot, fights according to the selected AI preset's preferred range & primary skill, dodges close hostile projectiles, collects unclaimed loot, follows the human ally across rooms, and automatically cooperates on door exit votes, boon picks, cutscene barriers, and run-clear modals (yielding cleanly if an external dual-brain controller attaches).
  - Fixed a Windows hardlink sharing violation in `prepare_isolated_instance` when retail `Ship/` already contains an existing `d3d12.dll` or `steam_appid.txt`.

## 0.1.8 (2026-12-04)

- **Steam Persona Display Names & AI Companion Own Names**:
  - Automatically displays your real **Steam persona name** in pre-game rooms (both host and guest) and inside launched *Hades II* sessions whenever Steam is connected, instead of falling back to the placeholder `Melinoe`.
  - AI companions now display their **own configured AI persona name** (built-in or user-imported custom AI preset name) instead of `<host>-AI`, both in the pre-game lobby and in-game `config.lua`, and broadcast `h2t_ai_name` over Steam Lobby metadata so cross-Internet Steam guests see the host's AI companion in the room roster too.

## 0.1.7 (2026-12-04)

- **Cross-Internet Steam Guest Pre-Game Lobby & Live Steam Invite Listener (D133)**:
  - Upgraded `h2t-core::steam` (`LauncherSteamSession`) with `ISteamMatchmaking::JoinLobby` (`LobbyEnter_t`), `GetLobbyData`, `SetLobbyMemberData` / `GetLobbyMemberData`, and official Valve `ManualDispatch` (`SteamAPI_ManualDispatch_*`) to capture `GameLobbyJoinRequested_t` (callback `333`) live inside the launcher.
  - Friends with `h2t-launcher.exe` open now listen automatically for incoming Steam chat invites: clicking **Accept Invite** in Steam chat (or pasting `steam://joinlobby/1145350/...` into **Join Room**) joins the host's Steam Lobby directly inside the launcher **across the Internet without launching `Hades2.exe`**.
  - Live member roster, per-member Ready/Waiting badges (`h2t_ready`), and the host's **Start Game** signal (`h2t_phase=in_game` + `h2t_game_join`) all synchronize automatically over Steam servers (zero port forwarding required). Once the host starts the game, guests click **Join Running Game** to launch isolated modded *Hades II* over Steam SDR.
  - Added full two-peer mock integration test (`d133_steam_guest_join_lobby_ready_broadcast_and_invite_callback`).

## 0.1.6 (2026-12-04)

- **Launcher-Native Steamworks Lobby & Direct Steam Friends Invite (D132)**:
  - Dynamically loads the player's local `<Hades II>/Ship/steam_api64.dll` directly inside `h2t-core::steam` (`LauncherSteamSession`, never bundles Valve's DLL and stays strictly D040-compliant) so hosting in Steam mode immediately creates a real Steam Lobby (`steam://joinlobby/1145350/<lobbyId>/<hostSteamId>`) **without launching `Hades2.exe`**.
  - Added an in-launcher **Steam Friends Invite Panel** (`cmd_list_steam_friends`, `cmd_invite_steam_friend`) inside `#simple-lobby`: click **Invite Steam Friends** to browse online/busy/away/offline Steam friends with live search and send direct Steam chat lobby invite cards (`ISteamMatchmaking::InviteUserToLobby`) in one click.
  - Preserves both invite channels simultaneously: `steam://joinlobby/...` as the primary link for Steam friends plus a secondary copyable `h2t://room?...` link so friends without *Hades II* installed or on LAN can join the exact same pre-game room.
  - Cleanly degrades if Steam or `steam_api64.dll` is unavailable (showing a retry button without blocking the native room), leaves the Steam lobby and calls `SteamAPI_Shutdown()` on room close or launcher exit, and adds full deterministic offline mock unit tests (`d132_launcher_steam_session_lobby_friends_sorting_and_invite`).

## 0.1.5 (2026-12-04)

- **Launcher-Native Pre-Game Room & No-Game Guest Support (D131)**:
  - Added an embedded Rust HTTP/JSON room server (`LobbyRoomServer`) and client (`LobbyRoomClient`) directly inside `h2t-core` (`h2t://room?host=<IP>&port=27782&room=H2T-XXXXXX`), with automatic LAN IPv4 detection and port-conflict fallback.
  - Clicking **Create Room** now opens a real pre-game room in **< 10ms** without spawning `Hades2.exe` or requiring Steam. Friends can join and hang out in the room **even without retail *Hades II* installed** (`No Game` badge, live member list, ready-up toggle, room chat, kick, and stale-heartbeat reaping).
  - Clicking **Start Game** launches the isolated game authority & host client on demand and broadcasts the live game join target to all connected room members (members with *Hades II* get a one-click join button; members without *Hades II* stay safely in the room without errors).
  - Added real-socket multi-peer room integration tests (`d131_launcher_native_room_multi_peer_including_no_game_guest`, `d131_room_uri_parse_and_validation`) and wired `rust/launcher_room` into `tests/all.py --tier offline` (**73 PASS, 0 FAIL, 0 SKIP**).
- **Non-Blocking Launcher GUI & Headless Authority Boot Fixes**:
  - Converted all 14 blocking network, disk, and process Tauri commands to `async fn` on `tauri::async_runtime::spawn_blocking` and added in-flight poll guards in `launcher/ui/app.js` (also removed hardcoded CJK preset strings so `test_launcher_i18n.py` passes cleanly).
  - Fixed headless authority startup by switching to `/DirectLoad=F_Reprieve01`, `/DirectLoadShell=false`, `/AutoAdvanceNarration=true` (avoiding `RunLogic.lua:562` crash on `Hub_Main`), deferring `ShowWindow(SW_HIDE)` until `GET /api/status` returns `200 OK` with automatic off-screen `SW_SHOWNOACTIVATE` fallback for Optimus drivers, staging `steam_appid.txt` (`1145350`), and adding deferred Steam SDR retry & diagnostic logging in `src/reload.lua`.

## 0.1.4 (2026-12-04)

- **Simple Player Lobby & Advanced Settings Dual-View UI (D130)**:
  - Redesigned the default landing screen into a minimal, clutter-free player lobby focused solely on **Room · Invite · Start Game** (hiding ports, raw JSON consoles, fake sample URLs, and the 6-tab sidebar behind a top-bar **Advanced Settings** toggle).
  - Split room creation into a two-stage **Pre-Game Lobby** flow: clicking **Create Room** launches only a silent background headless authority (`H2T_HEADLESS=1` + automatic `SW_HIDE`, zero visible game window), polls live `authWeb` `/api/status` & `/api/steam` directly inside the launcher to show the real `steam://joinlobby/...` invite link with one-click copy, **Invite Steam Friends** button, and live member count (`X / N`), then launches the foreground *Hades II* window via **Start Game** without restarting the lobby or dropping friends.
- **Multi-Instance Mutex Isolation & Out-of-the-Box Bundled Runtime Fix (D130)**:
  - Fixed `"Please close any other instances of Hades2.exe"` when hosting and playing on the same PC by injecting per-instance `H2T_INSTANCE_ID` (activating unified `d3d12.dll` H6 mutex isolation), `rom_enabled=true` + `rom_modding_root_folder` (guaranteeing ReturnOfModding loads from the isolated `Ship/` directory), explicit `H2T_HEADLESS_NULL_RENDER=0` / `H2T_HEADLESS_NULL_TEXTURE=0` / `H2T_HEADLESS_APP_UPDATE_PUMP=0` matching the 15-chapter verified headless matrix, and post-boot `SW_HIDE` for the authority window.
  - Bundled unified `d3d12.dll` + `ReturnOfModding` (`Hell2Modding-GLOBAL`, `LuaENVY-ENVY`, `config/`) + `MuGdxy-Hades2Together` directly inside `Hades2Together-Setup.exe`, `Hades2Together-Launcher-v0.1.4-win64.zip`, and `Hades2Together-Mod-0.1.4.zip` so fresh installs are immediately ready out of the box.

## 0.1.3 (2026-12-04)

- **Windows NSIS Installer (`Hades2Together-Setup.exe`) & Multi-Resolution Brand Icon (D129)**:
  - Shipped a real `currentUser` Windows NSIS installer (`Hades2Together-Setup.exe`) installing both `h2t-launcher.exe` and `h2t.exe` to `%LOCALAPPDATA%\Hades2Together\` with zero UAC prompts, Desktop & Start Menu shortcuts, and Windows Apps & Features uninstaller.
  - Replaced the placeholder icon with an original multi-resolution transparent rounded-square icon kit (`16/24/32/48/64/128/256` `icon.ico`, Tauri PNGs, and in-window brand icon).
  - Kept `Hades2Together-Launcher-v0.1.3-win64.zip` as the seamless in-app atomic update & rollback payload, automatically syncing `DisplayVersion` in `HKCU\Software\Microsoft\Windows\CurrentVersion\Uninstall\Hades2Together` on update.
- **One-Click Launch / Stop Game & Lightweight Isolated Runtime Assembly (D129)**:
  - Upgraded the Room tab into a player-first game launcher with real **Host & Start Game**, **Join & Start Game**, and **Stop Game** controls, live process PID/log monitoring, and collapsible CLI/JSON plan preview.
  - Added launch readiness detection (`h2t room readiness` / GUI readiness banner), one-click official release Mod download with SHA-256 verification, and lightweight isolated per-role runtime staging (`Content/` junction with zero disk bloat, per-role `config.lua` overrides, and strict isolation away from retail `Saved Games\Hades II`).
- **Version Selector, Local Snapshot Rollback & Version Pinning (D127)**:
  - Added full release catalog browsing (`h2t update list` + GUI version dropdown with Current / Latest / Pinned / Local Offline Cache / Pre-release badges and paired Mod asset links).
  - Added arbitrary version upgrade/downgrade (`h2t update apply --version <VER>`) and one-click rollback (`h2t update rollback`), automatically snapshotting the running launcher into `<config_dir>/versions/` with SHA-256 manifests and prune protection for offline rollback.
  - Added version pinning (`update.pinned_version`, `h2t update pin / unpin`) to prevent auto-update prompts from overwriting an intentionally rolled-back version, and removed the legacy hardcoded `0.1.0` frontend fallback version.
- **End-to-End Agent Voice & Cross-Machine D114 Party Voice Relay (D128)**:
  - Added strict text-bandwidth `partyVoice` frames (`voice_descriptor` / `interim` / `final`) in `src/protocol/messages.lua`, authoritative seat-enforced routing & rate-limiting in `src/authority/party_voice.lua` + `server.lua`, `GET/POST /api/voice` in `src/authority/web.lua`, and client `rx/tx` JSONL relay in `src/client/party_voice_relay.lua` (reusing existing TCP / Steam SDR / Cloud connections with zero audio payload keys allowed).
  - Added `AuthorityWebTransport`, `ClientRelayFileTransport`, and the `party_voice_bus.py run` companion CLI, and wired `--voice-pack` / `VoiceOutput` / `PartyVoiceBus` / `voice_io.attach_to_blackboard` (with real-time barge-in) end-to-end inside `tools/player/run_dual_brain.py`.

## 0.1.2 (2026-12-04)

- **60 Hz Closed-Loop Guest Pause Locomotion & Stale InputBlock Fix (D125)**:
  - Replaced zero-velocity `Teleport` gliding and divergent `g.Move()` during authority-driven pauses (`seatNav` scatter, scripted `MoveHeroToRoomPosition`) with 60 Hz closed-loop `localPad` proportional velocity tracking + bounded 1-step velocity feedforward in `src/client/own_seat.lua`, `src/client/local_seat.lua`, and `src/client/guest.lua`, with virtual-stick echo suppression in `src/client/play.lua`. Both local heroes now run with genuine `MelinoeRun` stride, `snap = 0`, and sub-4px steady-state sync (`1.13–3.49 px`) matching remote puppets.
  - Fixed cross-map stale engine `InputBlock` persistence on guest clients in `src/hack/guest_gate.lua` (`Gate.start` now clears stale blocks with `RemoveInputBlock({ All = true })` before handing control to the room).
  - Upgraded `src/hack/flashback.lua` (`FlashbackEnd`) and `tools/testpkg/npc.lua` (`TestNpcBring`) from bare `g.Teleport` to three-stage `TeleportAction.run` (disappear VFX + SFX → coordinate move → appear VFX).
- **160° Forward Scatter Cone, ±20° Heading Jitter & Lyapunov Monotonic Approach (D125)**:
  - Added configurable 160° forward scatter cone (`scatterConeDeg = 160`, convex second-order cone penalty avoiding behind placements with graceful dead-wall degradation) and rotation-invariant deterministic final heading variation (`scatterHeadingJitterDeg = 20`) in `src/authority/nav_scatter.lua` and `src/hack/seat_nav.lua`.
  - Replaced looping rear-detour approach with strict Lyapunov monotonic contraction ($\mathbf{v}\cdot\hat{\mathbf{u}} \ge 0.65$, zero orbiting/U-turns).
- **Canonical Action Basis (`{I} a {I}`) & Zero-Magic-Number Config Schema (D126)**:
  - Consolidated 36 tunable numeric parameters across `nav_scatter` (15), `seat_nav` (8), `own_seat` (10), and `authority_obs` (3) into a single declarative `Config.SCHEMA` in `src/config.lua` with `[min, max]` clamping (`Config.resolve`), documented in `docs/design/parameters.md` with CI zero-doc-drift enforcement (`tests/canonical_basis.lua`).
  - Formalized the Canonical Action Basis (`docs/design/d125-human-legible-actions.md`, `tools/testpkg/legible_actions.lua`) and machine-checked 6-rule post-action invariant gate (`tools/testpkg/canonical_invariant.lua`: `locks_clean`, `phasing_clean`, `sync_bounded`, `rest_stable`, `context_clean`, `save_isolated`), verified live across the composed `Scatter → Free Room Run` video (`v0.1.2-d126-scatter-to-run-demo.mp4`, CP1 6/6 PASS & CP2 6/6 PASS).

## 0.1.1 (2026-12-04)

- **Flood-Fill Connected Domain + Constrained QP Scatter + Corner-Safe A\* & `SeatNav` Input Lock (D123)**:
  - Pure-Lua `src/authority/nav_scatter.lua`: bounded Dijkstra Flood-Fill walkable domain (`<= 80` cells at `cellSize=64, maxRadius=320`) + 8-neighbor Chamfer obstacle clearance SDF + arbitrary-$N$ projected Gauss-Seidel / active-set QP scatter with monotonic energy descent & tangential wall sliding + corner-safe 8-connected A\* + Amanatides-Woo supercover DDA string-pulling + dynamic inter-hero avoidance.
  - Narrow engine adapter `src/hack/seat_nav.lua` with room-scoped 3-level caching (`L1` static tile probes, `L2` domain+SDF LRU, `L3` scatter solution LRU — cold `0.30–0.83ms` for 2–4 players, L3 warm `10–30µs`, auto-cleared on `MapLoads` change), replacing all 5 legacy fixed/ring offsets in `seat_bind.lua`, `seat_world.lua`, `exit_door.lua`, and `flashback.lua`.
  - Registered `seatNav` in unified `Part.LOCK_SOURCES` (`src/hack/input_route.lua`) so taken-over A\* movement locks player input across authority, `snap2` (`hud[seat].blk`), and guest clients; added orthogonal `H2TSeatNav` phasing during overlap dispersion, 30Hz closed-loop native-channel steering, and smooth facing/locomotion interpolation during `own_seat.lua` paused authority walks.
- **AgentPlayer Control Lock/Unlock Notification Split**:
  - Normalized `inputControl` (`operable`, `locked`, `moveAllowed`, `reasons`, `situation`) and edge events (`control_locked`, `control_unlocked`) in `tools/dual/guest-probe.lua`, strictly separating FastBrain (pure binary lock/unlock gating with paused `LocalNavigator` stall learning) from SlowBrain (human-readable situation descriptions).
- **Zero-Hack Cutscene Presentation & Authority Observability (D122)**:
  - Upgraded `PresMirror` (`src/hack/pres_mirror.lua` + `src/client/pres_mirror.lua`) with general narrative camera (`cam_fx`, `cam_clamp`), static map-obstacle visual (`map_obj`), and fullscreen fade primitives—eliminating per-cutscene enumeration hacks and synchronizing `DreamBedPresentation` / `TimeMirrorPresentation` and all similar in-run scenes automatically.
  - Eliminated the 60s Crossroads return stall via `HubStream` `4 MB/s` sync-point burst (`COMMIT`/`SYNC`) decoupled from `64 KB/s` background prewarm, fixed `HubLocal.leave` stale room-name & dimmer cleanup, and filtered non-combat story units from `WorldView.readBossBars`.
  - Added real-time authority bandwidth monitoring (`src/authority/net_traffic.lua`) and bounded O(1) ring-buffer logging (`src/authority/ring_log.lua` + `GET /api/logs`).
- **Engineering Constitution & Contributing Guide (D122 / D124)**:
  - Added bilingual `CONTRIBUTING.md` codifying Mapping-First mathematical modeling, the Zero-Hack Narrow-Adapter Constitution, and the 4-question mathematical PR review bar.

## 0.1.0 (2026-12-04)

- **Cross-Platform Rust + Tauri 2 Launcher (`h2t-launcher.exe` + `h2t.exe`)**:
  - Strict CLI-First architecture (`h2t-core` → `h2t-cli` → thin Tauri 2 desktop GUI) with zero duplicated business logic and deterministic exit codes (`0/2/3/4/5/6/7`).
  - Full English & Simplified Chinese localization with externalized JSON text assets (`launcher/ui/locales/{en,zh-CN}.json`) and top-bar instant language toggle.
  - Built-in **Check for Updates & Atomic Auto-Update** (`h2t update check / apply` + GUI top-bar badge, startup check toggle, confirmation modal, SHA-256 verification, Zip-Slip guard, and rollback-safe handoff script).
  - Three built-in AI companion presets (`guide-newcomer`, `guide-veteran`, `rookie`) and on-demand Antigravity runtime detection with explicit confirmation modal (pure human co-op needs zero AI tools).
- **Steam Friends Invite & Valve SDR Relay (D108)**:
  - Native Steam Lobby + `ISteamNetworkingSockets` SDR bridge compiled into the unified `d3d12.dll` loader (`steam://joinlobby/...` and `h2t://join?...` invite links, zero port forwarding required).
- **Background Headless Authority & Idle-Sleep Gateway (D109 / D111 / D112)**:
  - Unified `d3d12.dll` supports `H1(ALLOW_WARP)` + `H2(NO_MINIMIZE_PAUSE)` + hidden `320×180` slim background hosting at steady 60 FPS with zero visible host window, plus idle-sleep gateway hibernation for cloud hosting.
- **Text-Bandwidth Party Voice & Open `h2t-voice-prompt-v1` Packs (D106 / D114)**:
  - Local CPU streaming ASR + local TTS synthesis with 4 built-in voice packs (`bright_companion`, `calm_tactician`, `moyuan_guide`, `starlight_catgirl`), strict schema/Zip-Slip validation, and configurable playback scope (`agents_only` / `everyone` / `off`).
- **9 Built-in Costumes & Per-Seat Outlines (D120)**:
  - Default look + 8 retail Arachne dresses via `GrannyTexture`, 8 preset outline tints or custom `#RRGGBB` hex, and optional under-foot `seatRing`.
- **Long-Term Memory Workspace, Async Web Wiki, Player-Equivalence Tools & Debug-to-PR Agent (D110 / D113 / D118 / D121)**:
  - Cross-run Markdown memory workspace with Zip export/import and Git PR branch sync; async read-only Hades II Wiki lookup; player-equivalent read-only party inspector; and PII-scrubbed bug triage / offline anonymous export.
- **Vertical 2-Window (`960×1080`) Story Showcase Suite**:
  - Reusable per-version recording script (`tools/milestone/record-release-suite.ps1`) and refreshed 15-chapter `guests-stack` vertical gameplay videos.

## 0.0.3 (2026-12-04)

- **M0 Full-Run Co-op Milestone**: Verified all 15 main-story chapters (Crossroads through Underworld & Surface guardians, ending, credits, epilogue, speech sync, and cutscene barrier) across 3 live game instances (dedicated Authority + 2 peer Guests) with D040 zero-persistence / zero-platform-side-effect isolation (`13/13` real Saved Games unchanged).
- **Zero-Hack Core Architecture (D101–D104b)**:
  - Native guest local-pad input (`UpdateLocalPad`) and own-seat prediction with absolute-target facing reconciliation (`src/client/own_seat.lua`, fixing 1-frame phase-lag turn overshoot).
  - Clean guest room-entrance replay cleanup (`src/client/room_intro.lua`, restoring `MelinoeIdle` on `RoomEntranceMaterialize` completion and `hero_moved` cancel).
  - Unified `Barrier` / `Consensus` primitives across room sync, exit voting, dialogue voting, cutscene barriers, and speech sync; slimmed authority presentation (`AuthSink`) and state-derived guest presentation (`PresMirror`).
- **Dual-Brain AgentPlayer (D094 / D105 / D107 / D117)**:
  - Pure-player Fast/Slow dual-brain architecture with event-driven Steer preemption, whole-room static terrain 2D grid A* + string-pulling, viewport-only dynamic sensing, 8-direction obstacle radar, and zero cheats (`god=OFF`).
  - Asymmetric customizable companion personas (e.g. melee rookie × ranged cast-control veteran guide), top-edge `Overlay` thought subtitle (persistent over Boon modals), Chinese partner nameplates, and `1920×540` dual-guest recording layout.
- **Licensing**: Switched project license to **GNU GPLv3** with a **Section 7 Linking Exception** (`LICENSE` + `LICENSE-EXCEPTION.md`) for *Hades II*, Steamworks/EOS, and Hell2Modding.

## 0.0.2 (2026-11-29)

- Windows preview installer (`Hades2Together-Setup.exe`) and four-player staged campaign verification tools (`milestone-media-13-r2`).

## 0.0.1 (2026-11-28)

- Phase 0–1: module boundaries, shared-world authority protocol, and initial Windows preview (`v0.0.1-preview.1`).
