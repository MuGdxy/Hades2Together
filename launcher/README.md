# Hades2Together Launcher (`v0.1.0`, D116)

Cross-platform Rust + Tauri 2 launcher designed **CLI-First / Agent-Native** with strict MVP separation:

- `crates/h2t-core`: pure cross-platform domain library (Windows / Linux Steam Deck / macOS, zero GUI dependencies).
- `crates/h2t-cli`: standalone POSIX/Unix-style CLI binary **`h2t`** (`--help`, `--json`, deterministic exit codes `0..6`).
- `src-tauri` + `ui`: lightweight Tauri 2 desktop presenter invoking `h2t-core` directly (zero duplicate business logic, zero Node build dependency).

## Quick CLI Examples

```bash
# Inspect all commands & agent-friendly help
h2t --help

# Detect Hades II Steam installation
h2t env detect --json

# Plan headless authority + local client + low-VRAM muted AI teammate (default)
h2t room host --mode steam --with-client --with-ai --dry-run --json

# Switch AI teammate to streamer high-graphics + audio mode
h2t room host --mode steam --with-client --with-ai --ai-high-graphics --ai-audio --dry-run --json

# Parse Steam or h2t join URIs
h2t room parse-uri steam://joinlobby/1145350/109775241000000001/76561198000000001 --json

# Built-in 3 flagship personas (guide-newcomer / guide-veteran / rookie)
h2t agent presets list --json

# On-demand Antigravity runtime check & consent-gated official install
h2t agent runtime check --json
h2t agent runtime install --runtime antigravity --json              # exits 5 (awaiting_confirmation)
h2t agent runtime install --runtime antigravity --yes --dry-run --json

# D120 retail costumes & outline tints
h2t appearance list --json

# D114 open voice prompt packs (h2t-voice-prompt-v1)
h2t voice list --json

# D113 memory workspace & D121 Debug-to-PR bridges
h2t memory status --dry-run --json
h2t debug report --profile player --dry-run --json
```

## Build & Test

```bash
cd launcher
cargo test --workspace
cargo check --workspace
cargo build -p h2t-cli
```
