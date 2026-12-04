# Changelog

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
