# Changelog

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
