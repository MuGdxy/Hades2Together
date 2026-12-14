use std::path::{Path, PathBuf};
use std::time::Duration;

use clap::{Args, Parser, Subcommand};
use serde::Serialize;

use h2t_core::agent::{
    export_preset, find_preset, import_custom_preset_to_dir, list_presets,
    load_custom_prompt_file, ExportFormat,
};
use h2t_core::appearance::{self, SeatAppearanceOverride};
use h2t_core::bridge::{self, DebugReportOptions};
use h2t_core::config::{
    config_file_path, load_config, normalize_game_language, resolve_config_dir, save_config,
    set_config_key, validate_game_language, LauncherConfig,
};
use h2t_core::env::detect_game_installation;
use h2t_core::error::{ExitCode, H2tError, H2tResult};
use h2t_core::ring_log::{
    append_launcher_log, append_launcher_log_with_session, read_launcher_logs, LauncherLogInput,
};
use h2t_core::room::{
    assemble_launch_plan, build_agent_launch_plan, build_invite_bundle, check_launch_readiness,
    default_mod_search_dirs, maybe_build_room_agent_runner_spec,
    maybe_build_room_voice_companion_spec, parse_join_uri, plan_host,
    plan_join, spawn_launch_plan_with_options, ConnectionMode, HostOptions, JoinOptions,
    SpawnSessionOptions, DEFAULT_AUTHORITY_STAGGER_MS,
};
use h2t_core::runtime::{
    check_runtimes, install_runtime_live, RuntimeInstallOptions,
};
use h2t_core::save::{
    clone_room_save, create_room_save, delete_room_save, export_room_save,
    fetch_live_save_digests, fetch_live_save_status, get_room_save_details, import_room_save,
    inspect_save_boot_map, list_room_saves, rename_room_save, resolve_room_save,
    trigger_live_save_now, H2tSaveFileInfo,
};
use h2t_core::session_log::{
    analyze_session, analyze_session_dir, append_session_event, list_session_logs,
    read_session_log_tail,
};
use h2t_core::update::{
    apply_update, apply_update_live, check_for_update, check_for_update_live, list_releases,
    list_releases_live, resolve_rollback_target, resolve_rollback_target_live, ReleaseFeedEntry,
    ReleaseFeedFetcher, ReleaseListOptions, SemVer, UpdateApplyOptions, UpdateCheckOptions,
    DEFAULT_VERSIONS_SUBDIR,
};
use h2t_core::voice::{
    self, fetch_voice_pack, import_voice_source, list_voice_packs, load_pack_file, PlaybackMode,
};
use h2t_core::voice_models::{
    build_voice_model_download_plan_with_env, download_voice_model_sync, probe_voice_models,
    VoiceModelKind, VoiceModelProbeEnv,
};

const ROOT_EXIT_CODES: &str = "\
EXIT CODES:
  0  Success
  1  General runtime or I/O error
  2  Invalid CLI usage / arguments
  3  Validation, schema, or URI parse failure
  4  Security refusal (Zip-Slip, symlink, Saved Games path guard, unsafe URL)
  5  Awaiting explicit user confirmation (e.g. missing --yes on runtime install)
  6  Requested resource not found
  7  External bridge tool or network failure

EXAMPLES:
  h2t env detect --json
  h2t room host --mode steam --with-client --with-ai --dry-run --json
  h2t save list --json
  h2t save create \"My First Co-op\" --json
  h2t save show save-1234-1 --json
  h2t save rename save-1234-1 \"Underworld Run 2\" --json
  h2t save clone save-1234-1 \"Branch Before Boss\" --json
  h2t save export save-1234-1 ./coop-backup.zip --json
  h2t save import ./coop-backup.zip --name \"Restored Run\" --json
  h2t save status --json
  h2t save now --json
  h2t save digests --json
  h2t logs --tail 20 --json
  h2t room parse-uri steam://joinlobby/1145350/109775241000000001/76561198000000001 --json
  h2t agent presets list --json
  h2t agent runtime check --json
  h2t agent runtime install --runtime antigravity --dry-run --json
  h2t appearance list --json
  h2t voice list --json
  h2t debug report --profile player --dry-run --json
  h2t update check --json
  h2t update list --json
  h2t update apply --yes --dry-run --json
  h2t update apply --version 0.1.1 --yes --dry-run --json
  h2t update rollback --yes --dry-run --json
  h2t update pin 0.1.1";

#[derive(Debug, Parser)]
#[command(
    name = "h2t",
    version,
    about = "Hades2Together cross-platform CLI-first launcher (D116)",
    long_about = "Hades2Together (h2t) is a pure POSIX/Unix-style CLI launcher for Hades II co-op.\n\
                  Every resource follows `h2t <resource> <action> [flags]`, supports `--json` for\n\
                  machine-readable agent automation, never touches retail Saved Games, and emits\n\
                  deterministic exit codes.",
    after_long_help = ROOT_EXIT_CODES
)]
pub struct Cli {
    /// Emit machine-readable JSON to stdout (recommended for agents and scripts).
    #[arg(long, global = true)]
    pub json: bool,

    /// Override independent launcher config directory (never inside Saved Games).
    #[arg(long, global = true, value_name = "DIR")]
    pub config_dir: Option<PathBuf>,

    /// Override Hades2Together repository root used for Python tool bridges.
    #[arg(long, global = true, value_name = "DIR")]
    pub repo_dir: Option<PathBuf>,

    #[command(subcommand)]
    pub command: ResourceCommand,
}

#[derive(Debug, Subcommand)]
pub enum ResourceCommand {
    /// Detect Hades II Steam installation and mod loader status.
    #[command(after_long_help = "EXAMPLES:\n  h2t env detect\n  h2t env detect --game-dir \"D:\\SteamLibrary\\steamapps\\common\\Hades II\" --json")]
    Env(EnvCmd),

    /// Inspect or update persistent launcher configuration (stored outside Saved Games).
    #[command(after_long_help = "EXAMPLES:\n  h2t config show --json\n  h2t config set player.name Melinoe\n  h2t config set agent.ai_high_graphics true")]
    Config(ConfigCmd),

    /// Plan hosting, joining, readiness checks, invites, and launching isolated instances.
    #[command(after_long_help = "EXAMPLES:\n  h2t room readiness --json\n  h2t room host --mode steam --with-client --with-ai --dry-run\n  h2t room host --mode lan --with-client --launch --json\n  h2t room join --uri steam://joinlobby/1145350/109775241000000001/76561198000000001 --dry-run\n  h2t room invite --mode steam --lobby-id 109775241000000001 --host-steam-id 76561198000000001\n  h2t room parse-uri h2t://join?mode=cloud&code=H2T-ALPHA-1")]
    Room(RoomCmd),

    /// Manage per-room co-op world saves and live authority h2tSave snapshots (stored under `<config_dir>/saves/`, never Saved Games).
    #[command(after_long_help = "EXAMPLES:\n  h2t save list --json\n  h2t save create \"Underworld Run 1\" --json\n  h2t save show save-1234-1 --json\n  h2t save rename save-1234-1 \"Renamed World\" --json\n  h2t save clone save-1234-1 \"Backup World\" --json\n  h2t save export save-1234-1 ./world-backup.zip --json\n  h2t save import ./world-backup.zip --name \"Imported World\" --json\n  h2t save delete save-1234-1 --json\n  h2t save status --json\n  h2t save now --map F_Combat01 --json\n  h2t save digests --json")]
    Save(SaveCmd),

    /// Inspect launcher ring buffer logs, per-session logs, or run pure-offline diagnostic analysis.
    #[command(after_long_help = "EXAMPLES:\n  h2t logs\n  h2t logs --tail 25 --json\n  h2t logs --sessions --json\n  h2t logs --session latest --role authority --tail 50 --json\n  h2t logs --analyze latest --json\n  h2t logs --analyze --path ./exported-session --json")]
    Logs(LogsCmd),

    /// Manage built-in / custom AI teammate personas, runtime checks, and launch plans.
    #[command(after_long_help = "EXAMPLES:\n  h2t agent presets list --json\n  h2t agent presets show guide-veteran\n  h2t agent presets export rookie --out rookie.md --format md\n  h2t agent runtime check --json\n  h2t agent runtime install --runtime antigravity --yes --dry-run --json\n  h2t agent launch-plan --preset guide-newcomer --ai-high-graphics --ai-audio --json")]
    Agent(AgentCmd),

    /// Browse and configure D120 retail costumes (9 dresses), outline tints, and seat ring.
    #[command(after_long_help = "EXAMPLES:\n  h2t appearance list --json\n  h2t appearance set --costume arachne_b --tint ice --seat-ring true")]
    Appearance(AppearanceCmd),

    /// Manage D114 open voice prompt packs (h2t-voice-prompt-v1), validate, import, fetch, and equip.
    #[command(after_long_help = "EXAMPLES:\n  h2t voice list --json\n  h2t voice validate ./custom.voice.json --json\n  h2t voice import ./pack.zip --dest ./voices --dry-run\n  h2t voice fetch https://github.com/org/repo/blob/main/my.voice.json --dry-run --json\n  h2t voice equip starlight_catgirl --playback-mode agents_only")]
    Voice(VoiceCmd),

    /// Bridge to D113 AgentPlayer long-term memory workspace (status, zip export/import, git push-pr).
    #[command(after_long_help = "EXAMPLES:\n  h2t memory status --dir ./mem --dry-run --json\n  h2t memory export --dir ./mem --out ./backup.zip --dry-run\n  h2t memory import ./backup.zip --dir ./mem --mode merge --dry-run\n  h2t memory push-pr --dir ./mem --base-branch main --dry-run")]
    Memory(MemoryCmd),

    /// Bridge to D121 privileged Debug-to-PR black-box triage & autofix pipeline.
    #[command(after_long_help = "EXAMPLES:\n  h2t debug report --profile player --report \"Boss phase stuck\" --dry-run --json\n  h2t debug report --profile developer --mode autofix-pr --upload yes --dry-run")]
    Debug(DebugCmd),

    /// Check GitHub Releases, list historical versions, switch/rollback, or pin a launcher version.
    #[command(after_long_help = "EXAMPLES:\n  h2t update check --json\n  h2t update list --include-prerelease --json\n  h2t update apply --version 0.1.1 --yes --dry-run --json\n  h2t update rollback --yes --dry-run --json\n  h2t update pin 0.1.1\n  h2t update unpin")]
    Update(UpdateCmd),
}

// ------------------------------------------------------------------ env ---

#[derive(Debug, Args)]
pub struct EnvCmd {
    #[command(subcommand)]
    pub action: EnvAction,
}

#[derive(Debug, Subcommand)]
pub enum EnvAction {
    /// Auto-detect Hades II Steam installation across Windows, Linux/Steam Deck, and macOS.
    #[command(after_long_help = "EXIT CODES: 0 always (check `found` field in JSON), 1 I/O error.\nEXAMPLES:\n  h2t env detect\n  h2t env detect --game-dir \"C:\\Program Files (x86)\\Steam\\steamapps\\common\\Hades II\" --json")]
    Detect {
        /// Explicit Hades II root or Ship directory to inspect instead of auto-detection.
        #[arg(long, short = 'g', value_name = "DIR")]
        game_dir: Option<PathBuf>,
    },
}

// ------------------------------------------------------------------ config ---

#[derive(Debug, Args)]
pub struct ConfigCmd {
    #[command(subcommand)]
    pub action: ConfigAction,
}

#[derive(Debug, Subcommand)]
pub enum ConfigAction {
    /// Print the current launcher configuration.
    #[command(after_long_help = "EXAMPLES:\n  h2t config show\n  h2t config show --json")]
    Show,

    /// Update a dotted config key and persist atomically to launcher-config.json.
    #[command(after_long_help = "SUPPORTED KEYS:\n  game.dir, repo.dir, player.name, room.mode, room.port, room.web_bind, room.web_port,\n  room.max_players, room.cloud_gateway_url, room.lan_host, appearance.costume,\n  appearance.tint, appearance.seat_ring, voice.pack, voice.playback_mode,\n  voice.community_index_url, agent.preset, agent.custom_prompt_path,\n  agent.ai_high_graphics, agent.ai_audio, memory.dir, memory.git_remote,\n  memory.base_branch, debug.profile, debug.upstream_repo, debug.fork_owner,\n  update.auto_check, update.include_prerelease, update.pinned_version,\n  update.max_cached_versions, max_session_logs\n\nEXAMPLES:\n  h2t config set room.mode steam\n  h2t config set update.pinned_version 0.1.1\n  h2t config set update.max_cached_versions 8\n  h2t config set max_session_logs 20")]
    Set {
        /// Dotted configuration key (e.g. `player.name`, `room.port`, `agent.ai_audio`).
        key: String,
        /// New value to assign.
        value: String,
    },

    /// Show the resolved path of the independent config file.
    #[command(after_long_help = "EXAMPLES:\n  h2t config path --json")]
    Path,
}

// ------------------------------------------------------------------ room ---

#[derive(Debug, Args)]
pub struct RoomCmd {
    #[command(subcommand)]
    pub action: RoomAction,
}

#[derive(Debug, Subcommand)]
pub enum RoomAction {
    /// Check whether Hades II, Content, d3d12.dll loader, and H2T Mod files are ready to launch.
    #[command(after_long_help = "EXAMPLES:\n  h2t room readiness --json\n  h2t room readiness --ship-dir \"D:\\SteamLibrary\\steamapps\\common\\Hades II\\Ship\" --json")]
    Readiness {
        /// Override Hades II Ship directory.
        #[arg(long, value_name = "DIR")]
        ship_dir: Option<PathBuf>,
        /// Override isolated runtime working directory (never Saved Games).
        #[arg(long, value_name = "DIR")]
        work_dir: Option<PathBuf>,
    },

    /// Build a launch plan (or assemble & launch with `--launch`) for hosting a room.
    #[command(after_long_help = "AI GUEST DEFAULTS:\n  By default an AI teammate guest starts with low-VRAM graphics and `/DisableAudio=true`.\n  Pass `--ai-high-graphics` and/or `--ai-audio` to switch into streamer high-quality audio mode.\n  Without `--launch`, only prints the launch plan without spawning processes.\n\nEXAMPLES:\n  h2t room host --mode steam --with-client --with-ai --dry-run --json
  h2t save list --json
  h2t save create \"My First Co-op\" --json
  h2t logs --tail 20 --json\n  h2t room host --mode lan --with-client --launch --json\n  h2t room host --mode cloud --join-code H2T-7788 --with-ai --ai-high-graphics --ai-audio --dry-run")]
    Host {
        /// Connection transport mode: steam | cloud | lan.
        #[arg(long, short = 'm')]
        mode: Option<String>,
        /// Also launch local foreground human player client (-WithClient).
        #[arg(long)]
        with_client: bool,
        /// Also launch an AI teammate guest window.
        #[arg(long)]
        with_ai: bool,
        /// Agent persona preset id for the AI guest (default from config: guide-newcomer).
        #[arg(long)]
        ai_preset: Option<String>,
        /// Switch AI guest from low-VRAM mode to high-graphics streamer rendering.
        #[arg(long)]
        ai_high_graphics: bool,
        /// Enable game audio (`/DisableAudio=false`) on the AI guest window.
        #[arg(long)]
        ai_audio: bool,
        /// Override Hades II Ship directory.
        #[arg(long, value_name = "DIR")]
        ship_dir: Option<PathBuf>,
        /// Override isolated runtime working directory (never Saved Games).
        #[arg(long, value_name = "DIR")]
        work_dir: Option<PathBuf>,
        /// Authority player TCP/virtual port (default 27780).
        #[arg(long, short = 'p')]
        port: Option<u16>,
        /// Authority built-in authWeb HTTP port (default 27781).
        #[arg(long)]
        web_port: Option<u16>,
        /// Maximum seats (1..=16, default 4).
        #[arg(long)]
        max_players: Option<u8>,
        /// Steam lobby id (when publishing Steam invite alongside host plan).
        #[arg(long)]
        lobby_id: Option<String>,
        /// Host SteamID64 (optional for steam://joinlobby).
        #[arg(long)]
        host_steam_id: Option<String>,
        /// Cloud headless room join code.
        #[arg(long)]
        join_code: Option<String>,
        /// Existing room save id to resume (`<config_dir>/saves/<id>`).
        #[arg(long, value_name = "ID")]
        save_id: Option<String>,
        /// Create a new room save with this display name before hosting.
        #[arg(long, value_name = "NAME")]
        save_name: Option<String>,
        /// Game UI/text language passed as `/lang=<LANG>` (default from config or zh-CN).
        #[arg(long, value_name = "LANG")]
        lang: Option<String>,
        /// Preview the full launch plan without spawning game processes.
        #[arg(long)]
        dry_run: bool,
        /// Assemble isolated instances and actually launch the game processes.
        #[arg(long)]
        launch: bool,
    },

    /// Build a launch plan (or assemble & launch with `--launch`) to join an existing room.
    #[command(after_long_help = "EXAMPLES:\n  h2t room join --uri steam://joinlobby/1145350/109775241000000001/76561198000000001 --dry-run\n  h2t room join --mode lan --host 192.168.1.25 --port 27780 --launch --json\n  h2t room join --mode cloud --join-code H2T-ROOM-42 --dry-run")]
    Join {
        /// A `steam://joinlobby/1145350/...` or `h2t://join?...` invite URI.
        #[arg(long, short = 'u')]
        uri: Option<String>,
        /// Connection mode: steam | cloud | lan (auto-inferred when --uri is provided).
        #[arg(long, short = 'm')]
        mode: Option<String>,
        /// Steam lobby id (for steam mode).
        #[arg(long)]
        lobby_id: Option<String>,
        /// Host SteamID64 (optional for steam mode).
        #[arg(long)]
        host_steam_id: Option<String>,
        /// Cloud room join code (for cloud mode).
        #[arg(long)]
        join_code: Option<String>,
        /// Cloud gateway HTTPS URL.
        #[arg(long)]
        gateway: Option<String>,
        /// LAN host IP or hostname (for lan mode).
        #[arg(long)]
        host: Option<String>,
        /// Server port (default 27780).
        #[arg(long, short = 'p')]
        port: Option<u16>,
        /// Override Hades II Ship directory.
        #[arg(long, value_name = "DIR")]
        ship_dir: Option<PathBuf>,
        /// Override isolated runtime working directory.
        #[arg(long, value_name = "DIR")]
        work_dir: Option<PathBuf>,
        /// Game UI/text language passed as `/lang=<LANG>` (default from config or zh-CN).
        #[arg(long, value_name = "LANG")]
        lang: Option<String>,
        /// Preview join command line without launching the game.
        #[arg(long)]
        dry_run: bool,
        /// Assemble an isolated guest instance and actually launch Hades II.
        #[arg(long)]
        launch: bool,
    },

    /// Generate shareable `steam://` + `h2t://` invite links and `authWeb` HTTP bridge payloads.
    #[command(after_long_help = "EXAMPLES:\n  h2t room invite --mode steam --lobby-id 109775241000000001 --host-steam-id 76561198000000001 --json\n  h2t room invite --mode cloud --join-code H2T-ABC123 --json\n  h2t room invite --mode lan --host 192.168.1.10 --port 27780")]
    Invite {
        /// Connection mode: steam | cloud | lan.
        #[arg(long, short = 'm')]
        mode: Option<String>,
        /// Steam lobby id (required for steam mode).
        #[arg(long)]
        lobby_id: Option<String>,
        /// Host SteamID64 (optional for steam mode).
        #[arg(long)]
        host_steam_id: Option<String>,
        /// Cloud join code (required for cloud mode).
        #[arg(long)]
        join_code: Option<String>,
        /// Cloud gateway URL.
        #[arg(long)]
        gateway: Option<String>,
        /// LAN host IP/hostname.
        #[arg(long)]
        host: Option<String>,
        /// Server/virtual port (default 27780).
        #[arg(long, short = 'p')]
        port: Option<u16>,
        /// Authority authWeb HTTP port (default 27781).
        #[arg(long)]
        auth_web_port: Option<u16>,
    },

    /// Parse and validate a `steam://joinlobby/1145350/...` or `h2t://join?...` URI.
    #[command(after_long_help = "EXAMPLES:\n  h2t room parse-uri steam://joinlobby/1145350/109775241000000001/76561198000000001 --json\n  h2t room parse-uri \"h2t://join?mode=lan&host=10.0.0.5&port=27780\" --json")]
    ParseUri {
        /// URI string to parse and validate.
        uri: String,
    },
}

// ------------------------------------------------------------------ save ---

#[derive(Debug, Args)]
pub struct SaveCmd {
    #[command(subcommand)]
    pub action: SaveAction,
}

#[derive(Debug, Subcommand)]
pub enum SaveAction {
    /// List all co-op world saves under `<config_dir>/saves/`.
    #[command(after_long_help = "EXAMPLES:\n  h2t save list\n  h2t save list --json")]
    List,

    /// Create a new empty co-op world save under `<config_dir>/saves/`.
    #[command(after_long_help = "EXAMPLES:\n  h2t save create \"Co-op Run 1\"\n  h2t save create \"Co-op Run 1\" --json")]
    Create {
        /// Human-readable display name for the room save.
        name: String,
    },

    /// Show rich metadata, boot map, and h2tsave.cur / h2tsave.prev header details for a save.
    #[command(after_long_help = "EXAMPLES:\n  h2t save show save-1234-1\n  h2t save show save-1234-1 --json")]
    Show {
        /// Save id to inspect.
        id: String,
    },

    /// Rename an existing co-op world save's display name.
    #[command(after_long_help = "EXAMPLES:\n  h2t save rename save-1234-1 \"Tartarus Duo\"\n  h2t save rename save-1234-1 \"Tartarus Duo\" --json")]
    Rename {
        /// Save id to rename.
        id: String,
        /// New display name for the save.
        new_name: String,
    },

    /// Clone an existing co-op world save (including h2tsave.cur / prev) into a new save id.
    #[command(after_long_help = "EXAMPLES:\n  h2t save clone save-1234-1 \"Before Chronos\"\n  h2t save clone save-1234-1 \"Before Chronos\" --json")]
    Clone {
        /// Source save id to duplicate.
        source_id: String,
        /// Display name for the cloned save.
        new_name: String,
    },

    /// Export a co-op world save (`save.json`, `h2tsave.cur`, `h2tsave.prev`) to a `.zip` archive.
    #[command(after_long_help = "EXAMPLES:\n  h2t save export save-1234-1 ./backup.zip\n  h2t save export save-1234-1 ./backup.zip --json")]
    Export {
        /// Save id to export.
        id: String,
        /// Output `.zip` archive path (never under Saved Games).
        out_zip: PathBuf,
    },

    /// Import a co-op world save `.zip` archive into a brand-new save under `<config_dir>/saves/`.
    #[command(after_long_help = "EXAMPLES:\n  h2t save import ./backup.zip\n  h2t save import ./backup.zip --name \"Restored Co-op\" --json")]
    Import {
        /// Path to the `.zip` save archive to import.
        archive_zip: PathBuf,
        /// Optional display name override (defaults to archive metadata or file stem).
        #[arg(long, value_name = "NAME")]
        name: Option<String>,
    },

    /// Delete a co-op world save directory by its id.
    #[command(after_long_help = "EXAMPLES:\n  h2t save delete save-1234-1\n  h2t save delete save-1234-1 --json")]
    Delete {
        /// Save id to remove.
        id: String,
    },

    /// Query live authority `authWeb` `/api/status` for active `h2tSave` and room state.
    #[command(after_long_help = "EXAMPLES:\n  h2t save status\n  h2t save status --web-port 27781 --json\n  h2t save status --web-url http://127.0.0.1:27781 --json")]
    Status {
        /// Override authority `authWeb` base URL (defaults to `http://<web_bind>:<web_port>`).
        #[arg(long, value_name = "URL")]
        web_url: Option<String>,
        /// Override authority `authWeb` HTTP port (defaults to config `room.web_port`).
        #[arg(long, value_name = "PORT")]
        web_port: Option<u16>,
    },

    /// Trigger an immediate `h2tsave now [map]` snapshot on the running authority via `authWeb`.
    #[command(after_long_help = "EXAMPLES:\n  h2t save now\n  h2t save now --map F_Combat01 --json\n  h2t save now --web-url http://127.0.0.1:27781 --json")]
    Now {
        /// Optional room/map override passed to `h2tsave now <map>`.
        #[arg(long, value_name = "MAP")]
        map: Option<String>,
        /// Override authority `authWeb` base URL (defaults to `http://<web_bind>:<web_port>`).
        #[arg(long, value_name = "URL")]
        web_url: Option<String>,
        /// Override authority `authWeb` HTTP port (defaults to config `room.web_port`).
        #[arg(long, value_name = "PORT")]
        web_port: Option<u16>,
    },

    /// Query live world and per-player save digests from the running authority via `authWeb`.
    #[command(after_long_help = "EXAMPLES:\n  h2t save digests\n  h2t save digests --web-port 27781 --json\n  h2t save digests --web-url http://127.0.0.1:27781 --json")]
    Digests {
        /// Override authority `authWeb` base URL (defaults to `http://<web_bind>:<web_port>`).
        #[arg(long, value_name = "URL")]
        web_url: Option<String>,
        /// Override authority `authWeb` HTTP port (defaults to config `room.web_port`).
        #[arg(long, value_name = "PORT")]
        web_port: Option<u16>,
    },
}

// ------------------------------------------------------------------ logs ---

#[derive(Debug, Args)]
pub struct LogsCmd {
    /// Return only the newest N ring-log entries or session log lines.
    #[arg(long, short = 'n', value_name = "N")]
    pub tail: Option<usize>,

    /// List retained per-session commit-tagged log directories (newest first).
    #[arg(long, conflicts_with_all = ["session", "role", "analyze", "path"])]
    pub sessions: bool,

    /// Read a per-session process log by session id (e.g. `20261206-140509_931d8fe`) or `latest`.
    #[arg(long, value_name = "ID|latest", conflicts_with_all = ["analyze", "path"])]
    pub session: Option<String>,

    /// Process role log name to read when `--session` is set (e.g. `authority`, `client`, `ai_client`, `agent_runner`).
    #[arg(long, value_name = "ROLE", conflicts_with_all = ["analyze", "path"])]
    pub role: Option<String>,

    /// Run pure-offline diagnostic analysis on a session bundle (`<id>` or `latest`).
    #[arg(
        long,
        value_name = "ID|latest",
        num_args = 0..=1,
        default_missing_value = "latest",
        conflicts_with_all = ["sessions", "session", "role"]
    )]
    pub analyze: Option<String>,

    /// Run pure-offline diagnostic analysis directly on an exported standalone session directory.
    #[arg(
        long,
        value_name = "DIR",
        conflicts_with_all = ["sessions", "session", "role"]
    )]
    pub path: Option<PathBuf>,
}

// ------------------------------------------------------------------ agent ---

#[derive(Debug, Args)]
pub struct AgentCmd {
    #[command(subcommand)]
    pub action: AgentAction,
}

#[derive(Debug, Subcommand)]
pub enum AgentAction {
    /// Inspect, export, or import AI teammate persona presets.
    #[command(after_long_help = "BUILT-IN PRESETS:\n  guide-newcomer  零基础新手向导 (手把手教操作与世界观，中远程控场掩护)\n  guide-veteran   老玩家联机向导 (直讲跨图投票/合资/倒地拉人/80%仇恨/源起双诅咒)\n  rookie          萌新小白搭档 (零百科注入，近战平A爱发问)\n\nEXAMPLES:\n  h2t agent presets list --json\n  h2t agent presets show guide-newcomer\n  h2t agent presets export rookie --out rookie.md --format md")]
    Presets(AgentPresetsCmd),

    /// Check or install Agent CLI runtimes (Antigravity/agy, Claude, Codex) with explicit consent.
    #[command(after_long_help = "CONSENT POLICY:\n  Never downloads silently. `install` without `--yes` returns `awaiting_confirmation` (exit code 5).\n\nEXAMPLES:\n  h2t agent runtime check --json\n  h2t agent runtime install --runtime antigravity --json\n  h2t agent runtime install --runtime antigravity --yes --dry-run --json")]
    Runtime(AgentRuntimeCmd),

    /// Generate a complete AI teammate launch plan (game client + dual-brain runner).
    #[command(after_long_help = "EXAMPLES:\n  h2t agent launch-plan --preset guide-newcomer --json\n  h2t agent launch-plan --preset rookie --ai-high-graphics --ai-audio --json\n  h2t agent launch-plan --prompt-file ./my-persona.md --voice starlight_catgirl")]
    LaunchPlan {
        /// Persona preset id (guide-newcomer | guide-veteran | rookie | imported custom id).
        #[arg(long)]
        preset: Option<String>,
        /// Optional path to a custom JSON or Markdown prompt file (overrides --preset).
        #[arg(long, value_name = "FILE")]
        prompt_file: Option<PathBuf>,
        /// Override voice pack id (defaults to preset's defaultVoicePack).
        #[arg(long)]
        voice: Option<String>,
        /// Override costume id (default, arachne_a..arachne_h).
        #[arg(long)]
        costume: Option<String>,
        /// Override outline tint name or #RRGGBB.
        #[arg(long)]
        tint: Option<String>,
        /// Optional D113 memory workspace directory.
        #[arg(long, value_name = "DIR")]
        memory_dir: Option<PathBuf>,
        /// Switch AI guest from low-VRAM mode to high-graphics streamer mode.
        #[arg(long)]
        ai_high_graphics: bool,
        /// Enable game audio (`/DisableAudio=false`) on the AI guest window.
        #[arg(long)]
        ai_audio: bool,
        /// Authority host address to connect to (default 127.0.0.1).
        #[arg(long)]
        host: Option<String>,
        /// Authority port (default 27780).
        #[arg(long, short = 'p')]
        port: Option<u16>,
        /// Override Hades II Ship directory.
        #[arg(long, value_name = "DIR")]
        ship_dir: Option<PathBuf>,
        /// Override isolated runtime working directory.
        #[arg(long, value_name = "DIR")]
        work_dir: Option<PathBuf>,
    },
}

#[derive(Debug, Args)]
pub struct AgentPresetsCmd {
    #[command(subcommand)]
    pub action: AgentPresetsAction,
}

#[derive(Debug, Subcommand)]
pub enum AgentPresetsAction {
    /// List all built-in and imported custom persona presets.
    #[command(after_long_help = "EXAMPLES:\n  h2t agent presets list\n  h2t agent presets list --json")]
    List,

    /// Show full metadata, combat style, and system prompt for a preset.
    #[command(after_long_help = "EXAMPLES:\n  h2t agent presets show guide-newcomer\n  h2t agent presets show guide-veteran --json")]
    Show {
        /// Preset id (`guide-newcomer`, `guide-veteran`, `rookie`, or custom id).
        id: String,
    },

    /// Export a preset to JSON or Markdown with YAML frontmatter for customization.
    #[command(after_long_help = "EXAMPLES:\n  h2t agent presets export guide-newcomer --out ./newcomer.json --format json\n  h2t agent presets export rookie --out ./rookie.md --format md")]
    Export {
        /// Preset id to export.
        id: String,
        /// Output file path.
        #[arg(long, short = 'o', value_name = "FILE")]
        out: PathBuf,
        /// Output format: json | md (default json).
        #[arg(long, short = 'f', default_value = "json")]
        format: String,
    },

    /// Import and register a player-authored JSON or Markdown prompt file into launcher config.
    #[command(after_long_help = "EXAMPLES:\n  h2t agent presets import ./my-catgirl.md --id my-catgirl --name \"我的搭档\" --json")]
    Import {
        /// Path to custom `.json` or `.md` prompt file.
        file: PathBuf,
        /// Override preset id.
        #[arg(long)]
        id: Option<String>,
        /// Override display name.
        #[arg(long)]
        name: Option<String>,
    },
}

#[derive(Debug, Args)]
pub struct AgentRuntimeCmd {
    #[command(subcommand)]
    pub action: AgentRuntimeAction,
}

#[derive(Debug, Subcommand)]
pub enum AgentRuntimeAction {
    /// Probe whether Antigravity (`agy`/`antigravity`) or optional CLIs (`claude`/`codex`) are installed.
    #[command(after_long_help = "EXAMPLES:\n  h2t agent runtime check\n  h2t agent runtime check --json")]
    Check,

    /// Consent-gated official runtime installation flow (never downloads silently without `--yes`).
    #[command(after_long_help = "EXIT CODES:\n  0  Planned (--dry-run), downloaded, or gracefully degraded to manual official URL\n  5  Awaiting user confirmation (--yes was omitted; zero network requests performed)\n  4  Security refusal (SHA-256 mismatch or forbidden Saved Games destination)\n\nEXAMPLES:\n  h2t agent runtime install --runtime antigravity --json\n  h2t agent runtime install --runtime antigravity --yes --dry-run --json")]
    Install {
        /// Runtime to install: antigravity (default) | claude | codex.
        #[arg(long, short = 'r', default_value = "antigravity")]
        runtime: String,
        /// Explicit user consent to download/install from official channels (omitting returns exit 5).
        #[arg(long, short = 'y')]
        yes: bool,
        /// Preview installation plan and progress stages without downloading over the network.
        #[arg(long)]
        dry_run: bool,
        /// Optional download destination directory (defaults to `<config_dir>/downloads`).
        #[arg(long, short = 'd', value_name = "DIR")]
        dest: Option<PathBuf>,
        /// Optional expected 64-hex SHA-256 checksum for downloaded installer verification.
        #[arg(long)]
        expected_sha256: Option<String>,
    },
}

// ------------------------------------------------------------------ appearance ---

#[derive(Debug, Args)]
pub struct AppearanceCmd {
    #[command(subcommand)]
    pub action: AppearanceAction,
}

#[derive(Debug, Subcommand)]
pub enum AppearanceAction {
    /// List all 9 D120 retail costumes, 8 named outline tints, and 8-seat defaults.
    #[command(after_long_help = "EXAMPLES:\n  h2t appearance list\n  h2t appearance list --json")]
    List,

    /// Configure local costume, outline tint (#RRGGBB or named), seat ring, or per-seat override.
    #[command(after_long_help = "EXAMPLES:\n  h2t appearance set --costume arachne_b --tint ice --seat-ring true\n  h2t appearance set --seat 2 --costume arachne_f --tint \"#FF69C8\" --json")]
    Set {
        /// Costume id: default | arachne_a .. arachne_h.
        #[arg(long, short = 'c')]
        costume: Option<String>,
        /// Outline tint name (emerald|ice|violet|crimson|gold|orange|rose|lime) or #RRGGBB hex.
        #[arg(long, short = 't')]
        tint: Option<String>,
        /// Enable or disable the ground seat ring (`true` | `false`).
        #[arg(long)]
        seat_ring: Option<bool>,
        /// Optional 1-based seat number to store a per-seat override.
        #[arg(long, short = 's')]
        seat: Option<u8>,
    },
}

// ------------------------------------------------------------------ voice ---

#[derive(Debug, Args)]
pub struct VoiceCmd {
    #[command(subcommand)]
    pub action: VoiceAction,
}

#[derive(Debug, Subcommand)]
pub enum VoiceAction {
    /// List built-in official voice packs and any installed community packs.
    #[command(after_long_help = "EXAMPLES:\n  h2t voice list\n  h2t voice list --dir ./community_voices --json")]
    List {
        /// Additional directory to scan for `*.voice.json` packs.
        #[arg(long, short = 'd', value_name = "DIR")]
        dir: Vec<PathBuf>,
    },

    /// Strictly validate a `*.voice.json` file against the D114 `h2t-voice-prompt-v1` schema.
    #[command(after_long_help = "EXIT CODES: 0 valid, 3 schema/hash validation error, 4 security refusal, 5 not found.\nEXAMPLES:\n  h2t voice validate ./starlight_catgirl.voice.json --json")]
    Validate {
        /// Path to a `*.voice.json` file.
        file: PathBuf,
    },

    /// Safely import a `*.voice.json` or `.zip` voice pack bundle (Zip-Slip & foreign-file guarded).
    #[command(after_long_help = "EXAMPLES:\n  h2t voice import ./pack.zip --dry-run --json\n  h2t voice import ./pack.zip --dest ./voices --overwrite")]
    Import {
        /// Path to a `.voice.json` file or `.zip` archive.
        source: PathBuf,
        /// Destination folder (defaults to `<config_dir>/voice_packs`).
        #[arg(long, short = 'd', value_name = "DIR")]
        dest: Option<PathBuf>,
        /// Overwrite existing `<id>.voice.json` in destination folder.
        #[arg(long)]
        overwrite: bool,
        /// Validate archive without writing files to disk.
        #[arg(long)]
        dry_run: bool,
    },

    /// Fetch a voice pack or zip bundle from HTTPS / GitHub Release URL (rewrites GitHub blob links).
    #[command(after_long_help = "EXAMPLES:\n  h2t voice fetch https://github.com/org/repo/blob/main/my.voice.json --dry-run --json\n  h2t voice fetch https://example.com/pack.zip --expect-hash 172b78907684 --dest ./voices")]
    Fetch {
        /// HTTPS URL to a `.voice.json` or `.zip` voice pack bundle.
        url: String,
        /// Destination folder (defaults to `<config_dir>/voice_packs`).
        #[arg(long, short = 'd', value_name = "DIR")]
        dest: Option<PathBuf>,
        /// Expected 12-hex `voiceHash` for integrity pinning.
        #[arg(long)]
        expect_hash: Option<String>,
        /// Overwrite existing `<id>.voice.json`.
        #[arg(long)]
        overwrite: bool,
        /// Validate and normalize URL without performing network I/O.
        #[arg(long)]
        dry_run: bool,
    },

    /// Equip a voice pack id and optionally set party TTS `playbackMode`.
    #[command(after_long_help = "EXAMPLES:\n  h2t voice equip moyuan_guide --playback-mode agents_only\n  h2t voice equip starlight_catgirl --playback-mode everyone --json")]
    Equip {
        /// Voice pack id to equip (e.g. bright_companion, calm_tactician, moyuan_guide, starlight_catgirl).
        pack_id: String,
        /// Optional playback policy: agents_only | everyone | off.
        #[arg(long, short = 'p')]
        playback_mode: Option<String>,
    },

    /// Inspect readiness or download local AI voice models (`tts` = Qwen3-TTS, `asr` = SenseVoice).
    Models {
        #[command(subcommand)]
        action: VoiceModelsAction,
    },
}

#[derive(Debug, Subcommand)]
pub enum VoiceModelsAction {
    /// Inspect local readiness and disk size of Qwen3-TTS and SenseVoice ASR models.
    #[command(after_long_help = "EXAMPLES:\n  h2t voice models status\n  h2t voice models status --json")]
    Status,

    /// Download a local voice model (`tts` = Qwen3-TTS, `asr` = SenseVoice) or preview `--dry-run`.
    #[command(after_long_help = "EXAMPLES:\n  h2t voice models download asr --dry-run --json\n  h2t voice models download tts --json")]
    Download {
        /// Model kind: `tts` (Qwen3-TTS) or `asr` (SenseVoice).
        kind: String,
        /// Print target install path and download plan without network I/O.
        #[arg(long)]
        dry_run: bool,
    },
}

// ------------------------------------------------------------------ memory ---

#[derive(Debug, Args)]
pub struct MemoryCmd {
    #[command(subcommand)]
    pub action: MemoryAction,
}

#[derive(Debug, Subcommand)]
pub enum MemoryAction {
    /// Inspect a D113 AgentPlayer memory workspace via `tools/player/memory_workspace.py`.
    #[command(after_long_help = "EXAMPLES:\n  h2t memory status --dir ./memory_ws --dry-run --json")]
    Status {
        /// Memory workspace directory (falls back to config `memory.dir` or `<config_dir>/memory`).
        #[arg(long, short = 'd', value_name = "DIR")]
        dir: Option<PathBuf>,
        /// Print exact bridge command without invoking Python.
        #[arg(long)]
        dry_run: bool,
    },

    /// Export a verified `.zip` snapshot of the AgentPlayer memory workspace.
    #[command(after_long_help = "EXAMPLES:\n  h2t memory export --dir ./memory_ws --out ./mem-backup.zip --dry-run --json")]
    Export {
        /// Output `.zip` archive path.
        #[arg(long, short = 'o', value_name = "ZIP")]
        out: PathBuf,
        /// Memory workspace directory.
        #[arg(long, short = 'd', value_name = "DIR")]
        dir: Option<PathBuf>,
        /// Include archived runs in the export.
        #[arg(long)]
        include_archive: bool,
        /// Preview bridge command without running Python.
        #[arg(long)]
        dry_run: bool,
    },

    /// Import a memory `.zip` archive into the workspace (`merge` or `replace`).
    #[command(after_long_help = "EXAMPLES:\n  h2t memory import ./mem-backup.zip --dir ./memory_ws --mode merge --dry-run --json")]
    Import {
        /// Input `.zip` archive path.
        zip: PathBuf,
        /// Memory workspace directory.
        #[arg(long, short = 'd', value_name = "DIR")]
        dir: Option<PathBuf>,
        /// Import strategy: merge | replace (default merge).
        #[arg(long, short = 'm', default_value = "merge")]
        mode: String,
        /// Preview bridge command without running Python.
        #[arg(long)]
        dry_run: bool,
    },

    /// Push memory edits to a dedicated Git PR branch (never overwriting base branch).
    #[command(after_long_help = "EXAMPLES:\n  h2t memory push-pr --dir ./memory_ws --base-branch main --dry-run --json")]
    PushPr {
        /// Memory workspace directory.
        #[arg(long, short = 'd', value_name = "DIR")]
        dir: Option<PathBuf>,
        /// Optional PR branch name.
        #[arg(long)]
        branch: Option<String>,
        /// Base branch name to keep clean (default from config: main).
        #[arg(long)]
        base_branch: Option<String>,
        /// Optional commit & PR title.
        #[arg(long)]
        title: Option<String>,
        /// Push branch only without opening a GitHub PR via `gh`.
        #[arg(long)]
        no_pr: bool,
        /// Preview bridge command without running Python.
        #[arg(long)]
        dry_run: bool,
    },
}

// ------------------------------------------------------------------ debug ---

#[derive(Debug, Args)]
pub struct DebugCmd {
    #[command(subcommand)]
    pub action: DebugAction,
}

#[derive(Debug, Subcommand)]
pub enum DebugAction {
    /// Invoke D121 Debug-to-PR triage pipeline (`tools/debug_agent/cli.py`).
    #[command(after_long_help = "PROFILES:\n  player     (default) ask before autofix tokens and upload; export anonymous offline bundle if gh missing\n  developer  non-interactive autofix-pr + upload\n\nEXAMPLES:\n  h2t debug report --profile player --report \"Exit vote stuck\" --dry-run --json\n  h2t debug report --profile developer --mode autofix-pr --upload yes --dry-run")]
    Report {
        /// Pipeline profile: player | developer (defaults to config `debug.profile`).
        #[arg(long, short = 'p')]
        profile: Option<String>,
        /// Free-text bug description or voice transcript trigger.
        #[arg(long, short = 'r')]
        report: Option<String>,
        /// Override triage mode: ask | issue-only | autofix-pr.
        #[arg(long, short = 'm')]
        mode: Option<String>,
        /// Override upload policy: ask | yes | no.
        #[arg(long, short = 'u')]
        upload: Option<String>,
        /// Preview exact bridge command without spawning Python.
        #[arg(long)]
        dry_run: bool,
    },
}

// ------------------------------------------------------------------ update ---

#[derive(Debug, Args)]
pub struct UpdateCmd {
    #[command(subcommand)]
    pub action: UpdateAction,
}

#[derive(Debug, Subcommand)]
pub enum UpdateAction {
    /// Query official GitHub Releases for a newer Hades2Together launcher version.
    #[command(after_long_help = "EXIT CODES: 0 check succeeded, 3 invalid version, 7 network failure.\nEXAMPLES:\n  h2t update check --json\n  h2t update check --include-prerelease --json")]
    Check {
        /// Include pre-release tags when evaluating newer versions.
        #[arg(long)]
        include_prerelease: bool,
        /// Override current semantic version for comparison (defaults to compiled launcher version).
        #[arg(long)]
        current_version: Option<String>,
        /// Override local cached versions directory (defaults to `<config_dir>/versions`).
        #[arg(long, value_name = "DIR")]
        versions_dir: Option<PathBuf>,
        /// Optional local JSON file mimicking the GitHub Releases feed (for offline testing).
        #[arg(long, value_name = "FILE")]
        feed_file: Option<PathBuf>,
    },

    /// List available historical versions merged from GitHub Releases and local snapshots (offline-capable).
    #[command(after_long_help = "EXIT CODES: 0 catalog listed (including offline local fallback), 3 invalid version, 7 network failure with no local cache.\nEXAMPLES:\n  h2t update list --json\n  h2t update list --include-prerelease --json\n  h2t update list --versions-dir ./versions --json")]
    List {
        /// Include pre-release tags in the version catalog.
        #[arg(long)]
        include_prerelease: bool,
        /// Override current semantic version for marking `[current]`.
        #[arg(long)]
        current_version: Option<String>,
        /// Override local snapshot cache directory (defaults to `<config_dir>/versions`, never Saved Games).
        #[arg(long, value_name = "DIR")]
        versions_dir: Option<PathBuf>,
        /// Optional local JSON file mimicking the GitHub Releases feed (for offline testing).
        #[arg(long, value_name = "FILE")]
        feed_file: Option<PathBuf>,
    },

    /// Download, verify, and stage (or restore from local cache) the latest or a specific launcher version.
    #[command(after_long_help = "SAFETY:\n  Without --yes, refuses to download or stage and exits with code 5 (AwaitingConfirmation).\n  Downgrading automatically pins config `update.pinned_version` unless `--no-pin` or `--dry-run` is passed.\n  Upgrading clears an older `update.pinned_version` automatically (unless `--dry-run`).\n  Staging, versions, and install directories are guarded against Saved Games\\Hades II (exit code 4).\n\nEXAMPLES:\n  h2t update apply --json\n  h2t update apply --yes --dry-run --json\n  h2t update apply --version 0.1.1 --yes --dry-run --json\n  h2t update apply --version 0.1.1 --yes --no-pin")]
    Apply {
        /// Explicit confirmation required before downloading or staging update files.
        #[arg(long, short = 'y')]
        yes: bool,
        /// Preview staging and handoff paths without downloading or writing disk/config.
        #[arg(long)]
        dry_run: bool,
        /// Include pre-release tags.
        #[arg(long)]
        include_prerelease: bool,
        /// Re-stage even if already on the target/latest version.
        #[arg(long)]
        force: bool,
        /// Spawn the detached atomic replacement script immediately after staging.
        #[arg(long)]
        launch_handoff: bool,
        /// Do not relaunch h2t-launcher after replacing binaries.
        #[arg(long)]
        no_relaunch: bool,
        /// Target semantic version to switch to (supports upgrade, downgrade, or reinstall; e.g. `0.1.1` or `v0.1.1`).
        #[arg(long = "version", value_name = "VER")]
        target_version: Option<String>,
        /// Override local snapshot cache directory (defaults to `<config_dir>/versions`).
        #[arg(long, value_name = "DIR")]
        versions_dir: Option<PathBuf>,
        /// Do not reuse local cached snapshots; force fetching from remote release.
        #[arg(long)]
        no_local_cache: bool,
        /// Do not automatically pin `update.pinned_version` after a downgrade.
        #[arg(long)]
        no_pin: bool,
        /// Override staging directory (defaults to `<config_dir>/updates`, never Saved Games).
        #[arg(long, value_name = "DIR")]
        staging_dir: Option<PathBuf>,
        /// Override install directory (defaults to current executable's directory).
        #[arg(long, value_name = "DIR")]
        install_dir: Option<PathBuf>,
        /// Optional expected SHA-256 hex digest to enforce on downloaded package.
        #[arg(long)]
        expect_sha256: Option<String>,
        /// Override current semantic version for testing.
        #[arg(long)]
        current_version: Option<String>,
        /// Optional local JSON file mimicking the GitHub Releases feed (for offline testing).
        #[arg(long, value_name = "FILE")]
        feed_file: Option<PathBuf>,
    },

    /// Roll back to the newest installable version strictly older than the current version (prefers local offline snapshot).
    #[command(after_long_help = "SAFETY:\n  Without --yes, exits with code 5 (AwaitingConfirmation) and writes nothing.\n  Automatically pins `update.pinned_version` to the rolled-back version unless `--no-pin` or `--dry-run` is set.\n  Returns exit code 3 (`no_rollback_target`) when no older version is available.\n\nEXAMPLES:\n  h2t update rollback --json\n  h2t update rollback --yes --dry-run --json\n  h2t update rollback --yes --versions-dir ./versions --json")]
    Rollback {
        /// Explicit confirmation required before staging rollback files.
        #[arg(long, short = 'y')]
        yes: bool,
        /// Preview rollback plan without writing disk or changing config.
        #[arg(long)]
        dry_run: bool,
        /// Spawn the detached atomic replacement script immediately after staging.
        #[arg(long)]
        launch_handoff: bool,
        /// Do not relaunch h2t-launcher after replacing binaries.
        #[arg(long)]
        no_relaunch: bool,
        /// Include pre-release versions when searching for the previous version.
        #[arg(long)]
        include_prerelease: bool,
        /// Override current semantic version for testing.
        #[arg(long)]
        current_version: Option<String>,
        /// Override local snapshot cache directory (defaults to `<config_dir>/versions`).
        #[arg(long, value_name = "DIR")]
        versions_dir: Option<PathBuf>,
        /// Override staging directory (defaults to `<config_dir>/updates`).
        #[arg(long, value_name = "DIR")]
        staging_dir: Option<PathBuf>,
        /// Override install directory (defaults to current executable's directory).
        #[arg(long, value_name = "DIR")]
        install_dir: Option<PathBuf>,
        /// Optional local JSON file mimicking the GitHub Releases feed (for offline testing).
        #[arg(long, value_name = "FILE")]
        feed_file: Option<PathBuf>,
        /// Do not automatically pin `update.pinned_version` after rolling back.
        #[arg(long)]
        no_pin: bool,
    },

    /// Pin the launcher to a specific version (suppresses startup update nags and protects its snapshot).
    #[command(after_long_help = "EXAMPLES:\n  h2t update pin 0.1.1\n  h2t update pin v0.1.1 --json")]
    Pin {
        /// Semantic version to pin (e.g. `0.1.1` or `v0.1.1`).
        version: String,
    },

    /// Clear `update.pinned_version` so normal startup update notifications resume.
    #[command(after_long_help = "EXAMPLES:\n  h2t update unpin\n  h2t update unpin --json")]
    Unpin,
}

struct FileReleaseFeedFetcher {
    path: PathBuf,
}

impl ReleaseFeedFetcher for FileReleaseFeedFetcher {
    fn fetch_releases(&self, _api_url: &str) -> Result<Vec<ReleaseFeedEntry>, String> {
        let text = std::fs::read_to_string(&self.path)
            .map_err(|e| format!("failed reading feed file {}: {e}", self.path.display()))?;
        serde_json::from_str::<Vec<ReleaseFeedEntry>>(&text)
            .map_err(|e| format!("invalid feed JSON in {}: {e}", self.path.display()))
    }
}

// ------------------------------------------------------------------ dispatch ---

fn emit_json<T: Serialize>(value: &T) -> H2tResult<()> {
    let text = serde_json::to_string_pretty(value)
        .map_err(|e| H2tError::Config(format!("JSON serialization failed: {e}")))?;
    println!("{text}");
    Ok(())
}

fn resolve_cli_language(cfg: &LauncherConfig, lang: Option<String>) -> H2tResult<String> {
    if let Some(raw) = lang.as_deref().map(str::trim).filter(|s| !s.is_empty()) {
        return validate_game_language(raw);
    }
    if let Some(raw) = cfg.language.as_deref().map(str::trim).filter(|s| !s.is_empty()) {
        return validate_game_language(raw);
    }
    Ok(normalize_game_language(None))
}

fn default_ship_dir(cfg: &LauncherConfig, override_dir: Option<PathBuf>) -> PathBuf {
    if let Some(d) = override_dir {
        if d.join("Ship").is_dir() && !d.join("Hades2.exe").is_file() {
            return d.join("Ship");
        }
        return d;
    }
    if let Some(g) = &cfg.game_dir {
        if g.join("Ship").is_dir() {
            return g.join("Ship");
        }
        return g.clone();
    }
    if let Ok(det) = detect_game_installation(None, None) {
        if let Some(s) = det.ship_dir {
            return s;
        }
    }
    PathBuf::from(r"C:\Program Files (x86)\Steam\steamapps\common\Hades II\Ship")
}

fn cli_mod_search_dirs(config_dir: &Path, repo_root: &Path, ship_dir: &Path) -> Vec<PathBuf> {
    let exe_dir = std::env::current_exe()
        .ok()
        .and_then(|p| p.parent().map(Path::to_path_buf));
    default_mod_search_dirs(exe_dir.as_deref(), config_dir, Some(repo_root), ship_dir)
}

fn default_work_dir(config_dir: &Path, override_dir: Option<PathBuf>) -> PathBuf {
    override_dir.unwrap_or_else(|| config_dir.join("runtime"))
}

fn default_memory_dir(config_dir: &Path, cfg: &LauncherConfig, override_dir: Option<PathBuf>) -> PathBuf {
    override_dir
        .or_else(|| cfg.memory.workspace_dir.clone())
        .unwrap_or_else(|| config_dir.join("memory"))
}

fn resolve_save_web_url(
    cfg: &LauncherConfig,
    web_url: Option<String>,
    web_port: Option<u16>,
) -> String {
    if let Some(url) = web_url {
        return url;
    }
    let trimmed_bind = cfg.room.web_bind.trim();
    let host = if trimmed_bind.is_empty() || trimmed_bind == "0.0.0.0" {
        "127.0.0.1"
    } else {
        trimmed_bind
    };
    let port = web_port.unwrap_or(cfg.room.web_port);
    format!("http://{host}:{port}")
}

fn format_save_file_summary(label: &str, f: &H2tSaveFileInfo) -> String {
    if !f.exists {
        return format!("  {label}: missing ({})", f.path.display());
    }
    format!(
        "  {label}: {} bytes format={} seq={} map={} world={} ({})",
        f.size_bytes,
        f.format.as_deref().unwrap_or("-"),
        f.seq
            .map(|v| v.to_string())
            .unwrap_or_else(|| "-".to_string()),
        f.map.as_deref().unwrap_or("-"),
        f.world_digest.as_deref().unwrap_or("-"),
        f.path.display()
    )
}

pub fn run(cli: Cli) -> H2tResult<ExitCode> {
    let config_dir = resolve_config_dir(cli.config_dir.as_deref())?;
    let mut cfg = load_config(&config_dir)?;
    let repo_root = bridge::resolve_repo_root(cli.repo_dir.as_deref(), cfg.repo_dir.as_deref());

    match cli.command {
        ResourceCommand::Env(env_cmd) => match env_cmd.action {
            EnvAction::Detect { game_dir } => {
                let det = detect_game_installation(game_dir.as_deref(), cfg.game_dir.as_deref())?;
                if cli.json {
                    emit_json(&det)?;
                } else if det.found {
                    println!("Hades II detected ({}, source={})", det.platform, det.source);
                    if let Some(g) = &det.game_dir {
                        println!("  gameDir:     {}", g.display());
                    }
                    if let Some(e) = &det.executable {
                        println!("  executable:  {}", e.display());
                    }
                    println!(
                        "  components:  steam_api={} mod_loader={} h2t_plugin={}",
                        det.has_steam_api, det.has_mod_loader, det.has_h2t_plugin
                    );
                } else {
                    println!(
                        "Hades II not found (platform={}, searched {} locations). Pass --game-dir <DIR> or run `h2t config set game.dir <DIR>`.",
                        det.platform,
                        det.searched_paths.len()
                    );
                }
            }
        },

        ResourceCommand::Config(cfg_cmd) => match cfg_cmd.action {
            ConfigAction::Show => {
                if cli.json {
                    emit_json(&cfg)?;
                } else {
                    let path = config_file_path(&config_dir)?;
                    println!("Config file: {}", path.display());
                    println!("  player.name:            {}", cfg.player_name);
                    println!("  room.mode:              {}", cfg.room.default_mode.as_str());
                    println!("  room.port:              {}", cfg.room.player_port);
                    println!("  room.web_port:          {}", cfg.room.web_port);
                    println!("  appearance.costume:     {}", cfg.appearance.costume);
                    println!("  appearance.tint:        {}", cfg.appearance.tint);
                    println!("  appearance.seat_ring:   {}", cfg.appearance.seat_ring);
                    println!("  voice.pack:             {}", cfg.voice.equipped_pack_id);
                    println!("  voice.playback_mode:    {}", cfg.voice.playback_mode.as_str());
                    println!("  agent.preset:           {}", cfg.agent.default_preset);
                    println!("  agent.ai_high_graphics: {}", cfg.agent.ai_high_graphics);
                    println!("  agent.ai_audio:         {}", cfg.agent.ai_audio);
                    println!("  debug.profile:          {}", cfg.debug.default_profile);
                    println!("  update.auto_check:      {}", cfg.update.auto_check);
                    println!("  update.include_prerelease: {}", cfg.update.include_prerelease);
                    println!(
                        "  update.pinned_version:  {}",
                        cfg.update.pinned_version.as_deref().unwrap_or("none")
                    );
                    println!(
                        "  update.max_cached_versions: {}",
                        cfg.update.max_cached_versions
                    );
                    println!("  max_session_logs:       {}", cfg.max_session_logs);
                }
            }
            ConfigAction::Set { key, value } => {
                set_config_key(&mut cfg, &key, &value)?;
                let saved = save_config(&config_dir, &cfg)?;
                if cli.json {
                    emit_json(&serde_json::json!({
                        "ok": true,
                        "key": key,
                        "value": value,
                        "configPath": saved,
                        "config": cfg,
                    }))?;
                } else {
                    println!("Updated {key} = {value} (saved to {})", saved.display());
                }
            }
            ConfigAction::Path => {
                let path = config_file_path(&config_dir)?;
                if cli.json {
                    emit_json(&serde_json::json!({
                        "configDir": config_dir,
                        "configPath": path,
                        "exists": path.exists(),
                    }))?;
                } else {
                    println!("{}", path.display());
                }
            }
        },

        ResourceCommand::Room(room_cmd) => match room_cmd.action {
            RoomAction::Readiness { ship_dir, work_dir } => {
                let resolved_ship = default_ship_dir(&cfg, ship_dir);
                let resolved_work = default_work_dir(&config_dir, work_dir);
                let search_dirs = cli_mod_search_dirs(&config_dir, &repo_root, &resolved_ship);
                let report = check_launch_readiness(&resolved_ship, &resolved_work, &search_dirs)?;
                if cli.json {
                    emit_json(&report)?;
                } else {
                    println!(
                        "Launch Readiness: {}",
                        if report.ready { "READY" } else { "NOT READY" }
                    );
                    println!("  shipDir:     {}", report.ship_dir.display());
                    println!("  workDir:     {}", report.work_dir.display());
                    println!(
                        "  components:  exe={} content={} loader_dll={} mod={}",
                        report.game_exe_found,
                        report.game_content_found,
                        report.loader_dll_found,
                        report
                            .mod_source
                            .as_ref()
                            .map(|p| p.display().to_string())
                            .unwrap_or_else(|| "missing".to_string())
                    );
                    for issue in &report.issues {
                        println!("  [{}] {}: {}", issue.severity, issue.code, issue.message);
                        println!("    hint: {}", issue.action_hint);
                    }
                }
            }
            RoomAction::Host {
                mode,
                with_client,
                with_ai,
                ai_preset,
                ai_high_graphics,
                ai_audio,
                ship_dir,
                work_dir,
                port,
                web_port,
                max_players,
                lobby_id,
                host_steam_id,
                join_code,
                save_id,
                save_name,
                lang,
                dry_run,
                launch,
            } => {
                if launch && dry_run {
                    return Err(H2tError::validation(
                        "conflicting_flags",
                        "--launch and --dry-run cannot be used together",
                    ));
                }
                let resolved_lang = resolve_cli_language(&cfg, lang)?;
                let resolved_mode = match mode {
                    Some(m) => ConnectionMode::parse_str(&m)?,
                    None => cfg.room.default_mode,
                };
                let resolved_ship = default_ship_dir(&cfg, ship_dir);
                let resolved_work = default_work_dir(&config_dir, work_dir);
                let resolved_port = port.unwrap_or(cfg.room.player_port);
                let resolved_web_port = web_port.unwrap_or(cfg.room.web_port);
                let resolved_max = max_players.unwrap_or(cfg.room.max_players);
                let resolved_save = if launch || save_id.is_some() || save_name.is_some() {
                    Some(resolve_room_save(
                        &config_dir,
                        save_id.as_deref(),
                        save_name.as_deref(),
                    )?)
                } else {
                    None
                };
                let opts = HostOptions {
                    mode: resolved_mode,
                    ship_dir: resolved_ship.clone(),
                    work_dir: resolved_work.clone(),
                    player_port: resolved_port,
                    web_bind: cfg.room.web_bind.clone(),
                    web_port: resolved_web_port,
                    max_players: resolved_max,
                    with_client,
                    with_ai_client: with_ai,
                    ai_preset_id: ai_preset.unwrap_or_else(|| cfg.agent.default_preset.clone()),
                    ai_high_graphics: ai_high_graphics || cfg.agent.ai_high_graphics,
                    ai_audio: ai_audio || cfg.agent.ai_audio,
                    lobby_id,
                    host_steam_id: host_steam_id.clone(),
                    join_code,
                    cloud_gateway_url: cfg.room.cloud_gateway_url.clone(),
                    lan_host: cfg.room.lan_host.clone(),
                    save_id: resolved_save.as_ref().map(|s| s.id.clone()),
                    save_name: resolved_save.as_ref().map(|s| s.name.clone()),
                    h2t_save_dir: resolved_save.as_ref().map(|s| s.dir.clone()),
                    boot_map: resolved_save.as_ref().and_then(|s| s.last_map.clone()),
                    language: Some(resolved_lang.clone()),
                    dry_run: if launch { false } else { dry_run },
                };
                let plan = plan_host(&opts)?;
                if launch {
                    let search_dirs = cli_mod_search_dirs(&config_dir, &repo_root, &resolved_ship);
                    let readiness =
                        check_launch_readiness(&resolved_ship, &resolved_work, &search_dirs)?;
                    let bind_addr = if resolved_mode == ConnectionMode::Lan {
                        "0.0.0.0"
                    } else {
                        "127.0.0.1"
                    };
                    let (mut assembled, prepared) = assemble_launch_plan(
                        &plan,
                        &readiness,
                        &cfg.player_name,
                        resolved_port,
                        bind_addr,
                        "127.0.0.1",
                        &cfg.room.web_bind,
                        resolved_web_port,
                        resolved_max,
                        host_steam_id.as_deref(),
                    )?;
                    let mut agent_runner_status = "ai_disabled".to_string();
                    let mut voice_companion_status = "skipped".to_string();
                    let exe_dir = std::env::current_exe()
                        .ok()
                        .and_then(|p| p.parent().map(Path::to_path_buf));
                    if with_ai {
                        let preset_id = opts.ai_preset_id.clone();
                        if let Ok(preset) = find_preset(&preset_id, &cfg.custom_presets) {
                            let bridge_dir = prepared
                                .iter()
                                .find(|p| p.role_dir_name == "ai-guest")
                                .and_then(|p| p.agent_bridge_dir.clone())
                                .unwrap_or_else(|| {
                                    resolved_work
                                        .join("instances")
                                        .join("ai-guest")
                                        .join("AgentBridge")
                                });
                            let (runner_opt, status) = maybe_build_room_agent_runner_spec(
                                true,
                                &preset,
                                preset.default_character_name(Some(&resolved_lang)),
                                &cfg.voice.equipped_pack_id,
                                &bridge_dir,
                                Some(&repo_root),
                                exe_dir.as_deref(),
                                Some(&cfg.room.web_bind),
                                Some(resolved_web_port),
                                cfg.memory.workspace_dir.as_deref(),
                            )?;
                            agent_runner_status = status;
                            voice_companion_status = "handled_by_agent_runner".to_string();
                            if let Some(runner_spec) = runner_opt {
                                if let Some(ai_idx) =
                                    assembled.processes.iter().position(|p| p.role == "ai_client")
                                {
                                    assembled.processes.insert(ai_idx + 1, runner_spec);
                                } else {
                                    assembled.processes.push(runner_spec);
                                }
                            }
                        } else {
                            agent_runner_status =
                                format!("fallback_builtin_lua: preset {preset_id:?} not found");
                        }
                    } else if with_client {
                        let (vc_opt, vc_status) = maybe_build_room_voice_companion_spec(
                            with_client,
                            with_ai,
                            &cfg.player_name,
                            &cfg.voice.equipped_pack_id,
                            cfg.voice.playback_mode,
                            Some(&repo_root),
                            exe_dir.as_deref(),
                            Some(&cfg.room.web_bind),
                            Some(resolved_web_port),
                        )?;
                        voice_companion_status = vc_status;
                        if let Some(vc_spec) = vc_opt {
                            assembled.processes.push(vc_spec);
                        }
                    } else {
                        voice_companion_status = "no_local_client".to_string();
                    }
                    let mut session = spawn_launch_plan_with_options(
                        &assembled,
                        &resolved_work.join("logs"),
                        &SpawnSessionOptions {
                            authority_stagger: Duration::from_millis(DEFAULT_AUTHORITY_STAGGER_MS),
                            max_session_logs: Some(cfg.max_session_logs),
                            repo_dir: Some(&repo_root),
                            git_commit_override: None,
                        },
                    )?;
                    let status = session.poll_status();
                    if let Some(sdir) = status.session_log_dir.as_deref() {
                        let _ = append_session_event(
                            sdir,
                            "launcher",
                            "launcher_action",
                            "info",
                            &format!(
                                "CLI room host launched (mode={}, running={}, agent_runner={agent_runner_status}, voice_companion={voice_companion_status})",
                                resolved_mode.as_str(),
                                status.running_count
                            ),
                            Some(serde_json::json!({
                                "action": "room_host",
                                "mode": resolved_mode.as_str(),
                                "runningCount": status.running_count,
                                "agentRunnerStatus": agent_runner_status,
                                "voiceCompanionStatus": voice_companion_status,
                            })),
                        );
                    }
                    let _ = append_launcher_log_with_session(
                        &config_dir,
                        LauncherLogInput {
                            source: "cli".to_string(),
                            action: "room_host".to_string(),
                            cli_equiv: format!(
                                "h2t room host --mode {} --lang {} --launch",
                                resolved_mode.as_str(),
                                resolved_lang
                            ),
                            ok: true,
                            summary: format!(
                                "CLI launched host (running={}, agent_runner={agent_runner_status}, voice_companion={voice_companion_status})",
                                status.running_count
                            ),
                            error: None,
                        },
                        status.session_id.clone(),
                        status.git_commit.clone(),
                    );
                    if cli.json {
                        emit_json(&status)?;
                    } else {
                        println!(
                            "Launched Host Session (mode={}, running={}):",
                            resolved_mode.as_str(),
                            status.running_count
                        );
                        if let (Some(sid), Some(sdir)) =
                            (&status.session_id, &status.session_log_dir)
                        {
                            println!("  session: {sid} ({})", sdir.display());
                        }
                        for p in &status.processes {
                            println!(
                                "  [{}] pid={} alive={} log={}",
                                p.role,
                                p.pid,
                                p.alive,
                                p.log_path.display()
                            );
                        }
                    }
                } else if cli.json {
                    emit_json(&plan)?;
                } else {
                    println!(
                        "Host Launch Plan (mode={}, dry_run={}, processes={}):",
                        plan.mode.as_str(),
                        plan.dry_run,
                        plan.processes.len()
                    );
                    for p in &plan.processes {
                        println!("  [{}] {}", p.role, p.label);
                        println!("    cmd: {}", p.command_line_preview);
                    }
                    if let Some(inv) = &plan.invite {
                        println!("  h2t URI:   {}", inv.h2t_uri);
                        if let Some(s) = &inv.steam_uri {
                            println!("  steam URI: {s}");
                        }
                    }
                }
            }
            RoomAction::Join {
                uri,
                mode,
                lobby_id,
                host_steam_id,
                join_code,
                gateway,
                host,
                port,
                ship_dir,
                work_dir,
                lang,
                dry_run,
                launch,
            } => {
                if launch && dry_run {
                    return Err(H2tError::validation(
                        "conflicting_flags",
                        "--launch and --dry-run cannot be used together",
                    ));
                }
                let resolved_lang = resolve_cli_language(&cfg, lang)?;
                let parsed = match uri.as_deref() {
                    Some(u) => Some(parse_join_uri(u)?),
                    None => None,
                };
                let resolved_mode = if let Some(m) = mode {
                    ConnectionMode::parse_str(&m)?
                } else if let Some(p) = &parsed {
                    p.mode
                } else {
                    cfg.room.default_mode
                };
                let resolved_ship = default_ship_dir(&cfg, ship_dir);
                let resolved_work = default_work_dir(&config_dir, work_dir);
                let resolved_host_steam_id = host_steam_id
                    .or_else(|| parsed.as_ref().and_then(|p| p.host_steam_id.clone()));
                let resolved_host = host.or_else(|| parsed.as_ref().and_then(|p| p.host.clone()));
                let resolved_port = port
                    .or_else(|| parsed.as_ref().and_then(|p| p.port))
                    .unwrap_or(cfg.room.player_port);
                let opts = JoinOptions {
                    mode: resolved_mode,
                    ship_dir: resolved_ship.clone(),
                    work_dir: resolved_work.clone(),
                    lobby_id: lobby_id.or_else(|| parsed.as_ref().and_then(|p| p.lobby_id.clone())),
                    host_steam_id: resolved_host_steam_id.clone(),
                    join_code: join_code
                        .or_else(|| parsed.as_ref().and_then(|p| p.join_code.clone())),
                    gateway_url: gateway
                        .or_else(|| parsed.as_ref().and_then(|p| p.gateway_url.clone()))
                        .or_else(|| Some(cfg.room.cloud_gateway_url.clone())),
                    host: resolved_host.clone(),
                    port: resolved_port,
                    language: Some(resolved_lang),
                    dry_run: if launch { false } else { dry_run },
                };
                let plan = plan_join(&opts)?;
                if launch {
                    let search_dirs = cli_mod_search_dirs(&config_dir, &repo_root, &resolved_ship);
                    let readiness =
                        check_launch_readiness(&resolved_ship, &resolved_work, &search_dirs)?;
                    let server_addr = resolved_host.as_deref().unwrap_or("127.0.0.1");
                    let (assembled, _prepared) = assemble_launch_plan(
                        &plan,
                        &readiness,
                        &cfg.player_name,
                        resolved_port,
                        "127.0.0.1",
                        server_addr,
                        &cfg.room.web_bind,
                        cfg.room.web_port,
                        cfg.room.max_players,
                        resolved_host_steam_id.as_deref(),
                    )?;
                    let mut session = spawn_launch_plan_with_options(
                        &assembled,
                        &resolved_work.join("logs"),
                        &SpawnSessionOptions {
                            authority_stagger: Duration::from_millis(DEFAULT_AUTHORITY_STAGGER_MS),
                            max_session_logs: Some(cfg.max_session_logs),
                            repo_dir: Some(&repo_root),
                            git_commit_override: None,
                        },
                    )?;
                    let status = session.poll_status();
                    if let Some(sdir) = status.session_log_dir.as_deref() {
                        let _ = append_session_event(
                            sdir,
                            "launcher",
                            "launcher_action",
                            "info",
                            &format!(
                                "CLI room join launched (mode={}, running={})",
                                resolved_mode.as_str(),
                                status.running_count
                            ),
                            Some(serde_json::json!({
                                "action": "room_join",
                                "mode": resolved_mode.as_str(),
                                "runningCount": status.running_count,
                            })),
                        );
                    }
                    let _ = append_launcher_log_with_session(
                        &config_dir,
                        LauncherLogInput {
                            source: "cli".to_string(),
                            action: "room_join".to_string(),
                            cli_equiv: format!(
                                "h2t room join --mode {} --launch",
                                resolved_mode.as_str()
                            ),
                            ok: true,
                            summary: format!(
                                "CLI launched join client (mode={}, running={})",
                                resolved_mode.as_str(),
                                status.running_count
                            ),
                            error: None,
                        },
                        status.session_id.clone(),
                        status.git_commit.clone(),
                    );
                    if cli.json {
                        emit_json(&status)?;
                    } else {
                        println!(
                            "Launched Join Session (mode={}, running={}):",
                            resolved_mode.as_str(),
                            status.running_count
                        );
                        if let (Some(sid), Some(sdir)) =
                            (&status.session_id, &status.session_log_dir)
                        {
                            println!("  session: {sid} ({})", sdir.display());
                        }
                        for p in &status.processes {
                            println!(
                                "  [{}] pid={} alive={} log={}",
                                p.role,
                                p.pid,
                                p.alive,
                                p.log_path.display()
                            );
                        }
                    }
                } else if cli.json {
                    emit_json(&plan)?;
                } else {
                    println!("Join Launch Plan (mode={}, dry_run={}):", plan.mode.as_str(), plan.dry_run);
                    for p in &plan.processes {
                        println!("  [{}] {}", p.role, p.label);
                        println!("    cmd: {}", p.command_line_preview);
                    }
                }
            }
            RoomAction::Invite {
                mode,
                lobby_id,
                host_steam_id,
                join_code,
                gateway,
                host,
                port,
                auth_web_port,
            } => {
                let resolved_mode = match mode {
                    Some(m) => ConnectionMode::parse_str(&m)?,
                    None => cfg.room.default_mode,
                };
                let bundle = build_invite_bundle(
                    resolved_mode,
                    lobby_id.as_deref(),
                    host_steam_id.as_deref(),
                    join_code.as_deref(),
                    gateway.as_deref().or(Some(&cfg.room.cloud_gateway_url)),
                    host.as_deref().unwrap_or(&cfg.room.lan_host),
                    port.unwrap_or(cfg.room.player_port),
                    &cfg.room.web_bind,
                    auth_web_port.unwrap_or(cfg.room.web_port),
                )?;
                if cli.json {
                    emit_json(&bundle)?;
                } else {
                    println!("Invite Bundle (mode={}):", bundle.mode.as_str());
                    if let Some(s) = &bundle.steam_uri {
                        println!("  steam://   {s}");
                    }
                    println!("  h2t://     {}", bundle.h2t_uri);
                    println!("  args:      {}", bundle.connect_args.join(" "));
                    println!("  authWeb:   POST {}", bundle.auth_web.cmd_url);
                }
            }
            RoomAction::ParseUri { uri } => {
                let parsed = parse_join_uri(&uri)?;
                if cli.json {
                    emit_json(&parsed)?;
                } else {
                    println!("Parsed URI (scheme={}, mode={}):", parsed.scheme, parsed.mode.as_str());
                    if let Some(l) = &parsed.lobby_id {
                        println!("  lobbyId:     {l}");
                    }
                    if let Some(h) = &parsed.host_steam_id {
                        println!("  hostSteamId: {h}");
                    }
                    if let Some(c) = &parsed.join_code {
                        println!("  joinCode:    {c}");
                    }
                    if let Some(h) = &parsed.host {
                        println!("  host:        {h}");
                    }
                    if let Some(p) = parsed.port {
                        println!("  port:        {p}");
                    }
                    println!("  connectArgs: {}", parsed.connect_args.join(" "));
                }
            }
        },

        ResourceCommand::Agent(agent_cmd) => match agent_cmd.action {
            AgentAction::Presets(presets_cmd) => match presets_cmd.action {
                AgentPresetsAction::List => {
                    let presets = list_presets(&cfg.custom_presets);
                    if cli.json {
                        emit_json(&presets)?;
                    } else {
                        println!("Agent Persona Presets ({}):", presets.len());
                        for p in &presets {
                            println!(
                                "  {:<16} {:<16} voice={} costume={} lore={}",
                                p.id, p.name_zh, p.default_voice_pack, p.default_costume, p.inject_world_lore
                            );
                            println!("    {}", p.tagline);
                        }
                    }
                }
                AgentPresetsAction::Show { id } => {
                    let preset = find_preset(&id, &cfg.custom_presets)?;
                    if cli.json {
                        emit_json(&preset)?;
                    } else {
                        println!("{} ({}) [{}]", preset.name_zh, preset.name_en, preset.id);
                        println!("  audience: {}", preset.audience);
                        println!("  voice:    {}", preset.default_voice_pack);
                        println!("  costume:  {} ({})", preset.default_costume, preset.default_tint);
                        println!("  combat:   {}", preset.combat_style.summary);
                        println!("\n{}", preset.system_prompt);
                    }
                }
                AgentPresetsAction::Export { id, out, format } => {
                    let preset = find_preset(&id, &cfg.custom_presets)?;
                    let fmt = ExportFormat::parse_str(&format)?;
                    let written = export_preset(&preset, &out, fmt)?;
                    if cli.json {
                        emit_json(&serde_json::json!({
                            "ok": true,
                            "id": preset.id,
                            "format": format,
                            "path": written,
                        }))?;
                    } else {
                        println!("Exported preset {} to {}", preset.id, written.display());
                    }
                }
                AgentPresetsAction::Import { file, id, name } => {
                    let presets_dir = config_dir.join("presets");
                    let (preset, stored) = import_custom_preset_to_dir(
                        &file,
                        &presets_dir,
                        id.as_deref(),
                        name.as_deref(),
                    )?;
                    cfg.custom_presets.insert(preset.id.clone(), stored.clone());
                    save_config(&config_dir, &cfg)?;
                    if cli.json {
                        emit_json(&serde_json::json!({
                            "ok": true,
                            "preset": preset,
                            "storedPath": stored,
                        }))?;
                    } else {
                        println!("Imported custom preset {} ({}) -> {}", preset.id, preset.name_zh, stored.display());
                    }
                }
            },
            AgentAction::Runtime(rt_cmd) => match rt_cmd.action {
                AgentRuntimeAction::Check => {
                    let report = check_runtimes(None);
                    if cli.json {
                        emit_json(&report)?;
                    } else {
                        println!(
                            "Agent Runtime Check (platform={}, antigravityReady={}, anyAgentReady={}):",
                            report.platform, report.antigravity_ready, report.any_agent_ready
                        );
                        for rt in &report.runtimes {
                            let path_str = rt
                                .executable_path
                                .as_ref()
                                .map(|p| p.display().to_string())
                                .unwrap_or_else(|| "not installed".to_string());
                            println!(
                                "  {:<12} {:<26} installed={:<5} {}",
                                rt.id, rt.display_name, rt.installed, path_str
                            );
                        }
                        if report.needs_install_prompt {
                            println!("\n{}", report.prompt_message_zh);
                            println!(
                                "Official download: {}",
                                report.official_install_plan.official_download_url
                            );
                        }
                    }
                }
                AgentRuntimeAction::Install {
                    runtime,
                    yes,
                    dry_run,
                    dest,
                    expected_sha256,
                } => {
                    let opts = RuntimeInstallOptions {
                        runtime,
                        yes,
                        dry_run,
                        dest_dir: dest.unwrap_or_else(|| config_dir.join("downloads")),
                        expected_sha256,
                        download_url_override: None,
                    };
                    let res = install_runtime_live(&opts)?;
                    if cli.json {
                        emit_json(&res)?;
                    } else {
                        println!(
                            "Runtime Install [{}] status={} confirmed={} dry_run={}",
                            res.runtime, res.status, res.confirmed, res.dry_run
                        );
                        for ev in &res.progress_events {
                            println!("  [{:>3}%] {}: {}", ev.percent, ev.stage, ev.message);
                        }
                        if res.status == "awaiting_confirmation" {
                            println!("Confirm with: {}", res.next_command);
                        } else if res.degraded {
                            println!("Manual official download: {}", res.official_download_url);
                        }
                    }
                    if res.exit_code == ExitCode::AwaitingConfirmation.as_i32() {
                        return Ok(ExitCode::AwaitingConfirmation);
                    }
                }
            },
            AgentAction::LaunchPlan {
                preset,
                prompt_file,
                voice,
                costume,
                tint,
                memory_dir,
                ai_high_graphics,
                ai_audio,
                host,
                port,
                ship_dir,
                work_dir,
            } => {
                let resolved_preset = if let Some(pf) = prompt_file.as_deref() {
                    load_custom_prompt_file(pf, None, None)?
                } else {
                    let pid = preset
                        .as_deref()
                        .unwrap_or(cfg.agent.default_preset.as_str());
                    find_preset(pid, &cfg.custom_presets)?
                };
                let voice_id = voice.unwrap_or_else(|| resolved_preset.default_voice_pack.clone());
                voice::validate_pack_id(&voice_id)?;
                let costume_id = costume.unwrap_or_else(|| resolved_preset.default_costume.clone());
                appearance::validate_costume_id(&costume_id)?;
                let tint_val = tint.unwrap_or_else(|| resolved_preset.default_tint.clone());
                appearance::parse_color(&tint_val)?;

                let plan = build_agent_launch_plan(
                    &resolved_preset,
                    &default_ship_dir(&cfg, ship_dir),
                    &repo_root,
                    &default_work_dir(&config_dir, work_dir),
                    &voice_id,
                    &costume_id,
                    &tint_val,
                    memory_dir.as_ref().or(cfg.memory.workspace_dir.as_ref()),
                    host.as_deref().unwrap_or("127.0.0.1"),
                    port.unwrap_or(cfg.room.player_port),
                    ai_high_graphics || cfg.agent.ai_high_graphics,
                    ai_audio || cfg.agent.ai_audio,
                )?;
                if cli.json {
                    emit_json(&plan)?;
                } else {
                    println!(
                        "Agent Launch Plan: {} ({}) [highGraphics={}, audio={}]",
                        plan.preset_name, plan.preset_id, plan.ai_high_graphics, plan.ai_audio
                    );
                    println!("  [game]   {}", plan.game_client.command_line_preview);
                    println!("  [runner] {}", plan.agent_runner.command_line_preview);
                }
            }
        },

        ResourceCommand::Appearance(app_cmd) => match app_cmd.action {
            AppearanceAction::List => {
                let catalog = appearance::full_catalog();
                if cli.json {
                    emit_json(&serde_json::json!({
                        "current": cfg.appearance,
                        "catalog": catalog,
                    }))?;
                } else {
                    println!(
                        "Current Appearance: costume={} tint={} seatRing={}",
                        cfg.appearance.costume, cfg.appearance.tint, cfg.appearance.seat_ring
                    );
                    println!("\nCostumes (9 retail D120 textures):");
                    for c in &catalog.costumes {
                        println!("  {:<12} {:<16} {}", c.id, c.name_zh, c.texture_path);
                    }
                    println!("\nNamed Tints (8):");
                    for t in &catalog.tints {
                        println!("  {:<10} {:<8} {}", t.id, t.name_zh, t.hex);
                    }
                }
            }
            AppearanceAction::Set {
                costume,
                tint,
                seat_ring,
                seat,
            } => {
                if let Some(c) = costume.as_deref() {
                    appearance::validate_costume_id(c)?;
                }
                if let Some(t) = tint.as_deref() {
                    appearance::parse_color(t)?;
                }
                if let Some(sr) = seat_ring {
                    cfg.appearance.seat_ring = sr;
                }
                if let Some(seat_num) = seat {
                    if seat_num == 0 {
                        return Err(H2tError::validation_field(
                            "invalid_seat",
                            "seat",
                            "seat number must be >= 1",
                        ));
                    }
                    let entry = cfg
                        .appearance
                        .seat_overrides
                        .entry(seat_num)
                        .or_insert(SeatAppearanceOverride {
                            costume: None,
                            tint: None,
                        });
                    if let Some(c) = costume {
                        entry.costume = Some(c);
                    }
                    if let Some(t) = tint {
                        entry.tint = Some(t);
                    }
                } else {
                    if let Some(c) = costume {
                        cfg.appearance.costume = c;
                    }
                    if let Some(t) = tint {
                        cfg.appearance.tint = t;
                    }
                }
                let saved = save_config(&config_dir, &cfg)?;
                let resolved = appearance::resolve_seat_appearance(seat.unwrap_or(1), &cfg.appearance)?;
                if cli.json {
                    emit_json(&serde_json::json!({
                        "ok": true,
                        "resolved": resolved,
                        "appearance": cfg.appearance,
                        "configPath": saved,
                    }))?;
                } else {
                    println!(
                        "Updated appearance (seat {}): costume={} tint={} seatRing={}",
                        resolved.seat, resolved.costume, resolved.tint, resolved.seat_ring
                    );
                }
            }
        },

        ResourceCommand::Voice(voice_cmd) => match voice_cmd.action {
            VoiceAction::List { dir } => {
                let mut dirs = vec![config_dir.join("voice_packs")];
                dirs.extend(cfg.voice.extra_pack_dirs.clone());
                dirs.extend(dir);
                let packs = list_voice_packs(&dirs);
                if cli.json {
                    emit_json(&serde_json::json!({
                        "equippedPackId": cfg.voice.equipped_pack_id,
                        "playbackMode": cfg.voice.playback_mode,
                        "packs": packs,
                    }))?;
                } else {
                    println!(
                        "Voice Packs (equipped={}, playbackMode={}):",
                        cfg.voice.equipped_pack_id,
                        cfg.voice.playback_mode.as_str()
                    );
                    for p in &packs {
                        println!(
                            "  {:<20} {:<16} hash={} lang={} [{}]",
                            p.id, p.name, p.voice_hash, p.language, p.source
                        );
                    }
                }
            }
            VoiceAction::Validate { file } => {
                let pack = load_pack_file(&file)?;
                if cli.json {
                    emit_json(&serde_json::json!({
                        "ok": true,
                        "pack": pack,
                    }))?;
                } else {
                    println!(
                        "VALID h2t-voice-prompt-v1: id={} hash={} lang={}",
                        pack.id, pack.voice_hash, pack.language
                    );
                }
            }
            VoiceAction::Import {
                source,
                dest,
                overwrite,
                dry_run,
            } => {
                let dest_dir = dest.unwrap_or_else(|| config_dir.join("voice_packs"));
                let report = import_voice_source(
                    &source,
                    if dry_run { None } else { Some(dest_dir.as_path()) },
                    overwrite,
                    dry_run,
                )?;
                if cli.json {
                    emit_json(&report)?;
                } else {
                    println!(
                        "Imported {} voice pack(s) (dry_run={})",
                        report.installed.len(),
                        report.dry_run
                    );
                    for p in &report.installed {
                        println!("  {} (hash={})", p.id, p.voice_hash);
                    }
                }
            }
            VoiceAction::Fetch {
                url,
                dest,
                expect_hash,
                overwrite,
                dry_run,
            } => {
                let dest_dir = dest.unwrap_or_else(|| config_dir.join("voice_packs"));
                let report = fetch_voice_pack(
                    &url,
                    if dry_run { None } else { Some(dest_dir.as_path()) },
                    expect_hash.as_deref(),
                    overwrite,
                    dry_run,
                )?;
                if cli.json {
                    emit_json(&report)?;
                } else {
                    println!(
                        "Voice Fetch (dry_run={}): {} -> {}",
                        report.dry_run, report.original_url, report.resolved_url
                    );
                    for p in &report.installed {
                        println!("  installed {} (hash={})", p.id, p.voice_hash);
                    }
                }
            }
            VoiceAction::Equip {
                pack_id,
                playback_mode,
            } => {
                voice::validate_pack_id(&pack_id)?;
                let mut dirs = vec![config_dir.join("voice_packs")];
                dirs.extend(cfg.voice.extra_pack_dirs.clone());
                let packs = list_voice_packs(&dirs);
                let found = packs.into_iter().find(|p| p.id == pack_id).ok_or_else(|| {
                    H2tError::not_found(
                        "voice_pack_not_found",
                        format!("voice pack {pack_id:?} not found; run `h2t voice list`"),
                    )
                })?;
                cfg.voice.equipped_pack_id = found.id.clone();
                if let Some(pm) = playback_mode {
                    cfg.voice.playback_mode = PlaybackMode::parse_str(&pm)?;
                }
                let saved = save_config(&config_dir, &cfg)?;
                if cli.json {
                    emit_json(&serde_json::json!({
                        "ok": true,
                        "equipped": found,
                        "playbackMode": cfg.voice.playback_mode,
                        "configPath": saved,
                    }))?;
                } else {
                    println!(
                        "Equipped voice pack {} (hash={}, playbackMode={})",
                        found.id,
                        found.voice_hash,
                        cfg.voice.playback_mode.as_str()
                    );
                }
            }
            VoiceAction::Models { action } => match action {
                VoiceModelsAction::Status => {
                    let report = probe_voice_models(&config_dir)?;
                    if cli.json {
                        emit_json(&report)?;
                    } else {
                        for m in [&report.tts, &report.asr] {
                            println!(
                                "[{}] ready={} downloaded_mb={:.1} repo={} dir={}",
                                m.id,
                                m.ready,
                                m.downloaded_mb,
                                m.repo_id,
                                m.install_dir.display()
                            );
                        }
                    }
                }
                VoiceModelsAction::Download { kind, dry_run } => {
                    let model_kind = VoiceModelKind::parse_str(&kind)?;
                    if dry_run {
                        let probe = VoiceModelProbeEnv::from_system_env();
                        let plan = build_voice_model_download_plan_with_env(
                            model_kind,
                            &config_dir,
                            &probe,
                            true,
                        )?;
                        if cli.json {
                            emit_json(&plan)?;
                        } else {
                            println!(
                                "Dry-run download plan for [{}] ({}) -> {}",
                                plan.id,
                                plan.repo_id,
                                plan.install_dir.display()
                            );
                            for f in &plan.files {
                                println!("  {} <- {}", f.filename, f.url);
                            }
                        }
                    } else {
                        let mut last_printed_pct: Option<u8> = None;
                        let json_mode = cli.json;
                        let status =
                            download_voice_model_sync(model_kind, &config_dir, |done, total| {
                                if !json_mode {
                                    if let Some(t) = total.filter(|&v| v > 0) {
                                        let pct = ((done as f64 / t as f64) * 100.0).clamp(0.0, 100.0) as u8;
                                        if last_printed_pct != Some(pct) && (pct == 100 || pct % 10 == 0) {
                                            last_printed_pct = Some(pct);
                                            eprintln!(
                                                "downloading [{}]: {}% ({:.1} MB)",
                                                model_kind.as_str(),
                                                pct,
                                                done as f64 / (1024.0 * 1024.0)
                                            );
                                        }
                                    }
                                }
                            })?;
                        let _ = append_launcher_log(
                            &config_dir,
                            LauncherLogInput {
                                source: "cli".to_string(),
                                action: "download_voice_model".to_string(),
                                cli_equiv: format!(
                                    "h2t voice models download {}",
                                    model_kind.as_str()
                                ),
                                ok: true,
                                summary: format!(
                                    "CLI downloaded voice model {} ({:.1} MB, ready={})",
                                    status.id, status.downloaded_mb, status.ready
                                ),
                                error: None,
                            },
                        );
                        if cli.json {
                            emit_json(&status)?;
                        } else {
                            println!(
                                "Voice model [{}] ready={} ({:.1} MB) in {}",
                                status.id,
                                status.ready,
                                status.downloaded_mb,
                                status.install_dir.display()
                            );
                        }
                    }
                }
            },
        },

        ResourceCommand::Memory(mem_cmd) => match mem_cmd.action {
            MemoryAction::Status { dir, dry_run } => {
                let ws = default_memory_dir(&config_dir, &cfg, dir);
                let res = bridge::memory_status(&repo_root, &ws, dry_run)?;
                if cli.json {
                    emit_json(&res)?;
                } else {
                    println!("Memory status bridge (dry_run={}): {}", res.dry_run, res.command_line_preview);
                    if let Some(out) = &res.stdout {
                        print!("{out}");
                    }
                }
            }
            MemoryAction::Export {
                out,
                dir,
                include_archive,
                dry_run,
            } => {
                let ws = default_memory_dir(&config_dir, &cfg, dir);
                let res = bridge::memory_export(&repo_root, &ws, &out, include_archive, dry_run)?;
                if cli.json {
                    emit_json(&res)?;
                } else {
                    println!("Memory export bridge (dry_run={}): {}", res.dry_run, res.command_line_preview);
                }
            }
            MemoryAction::Import {
                zip,
                dir,
                mode,
                dry_run,
            } => {
                let ws = default_memory_dir(&config_dir, &cfg, dir);
                let res = bridge::memory_import(&repo_root, &ws, &zip, &mode, dry_run)?;
                if cli.json {
                    emit_json(&res)?;
                } else {
                    println!("Memory import bridge (dry_run={}): {}", res.dry_run, res.command_line_preview);
                }
            }
            MemoryAction::PushPr {
                dir,
                branch,
                base_branch,
                title,
                no_pr,
                dry_run,
            } => {
                let ws = default_memory_dir(&config_dir, &cfg, dir);
                let base = base_branch.as_deref().unwrap_or(&cfg.memory.base_branch);
                let res = bridge::memory_push_pr(
                    &repo_root,
                    &ws,
                    branch.as_deref(),
                    base,
                    title.as_deref(),
                    no_pr,
                    dry_run,
                )?;
                if cli.json {
                    emit_json(&res)?;
                } else {
                    println!("Memory push-pr bridge (dry_run={}): {}", res.dry_run, res.command_line_preview);
                }
            }
        },

        ResourceCommand::Debug(dbg_cmd) => match dbg_cmd.action {
            DebugAction::Report {
                profile,
                report,
                mode,
                upload,
                dry_run,
            } => {
                let opts = DebugReportOptions {
                    profile: profile.unwrap_or_else(|| cfg.debug.default_profile.clone()),
                    report_text: report,
                    mode,
                    upload,
                    upstream_repo: cfg.debug.upstream_repo.clone(),
                    fork_owner: cfg.debug.fork_owner.clone(),
                    dry_run,
                };
                let res = bridge::debug_report(&repo_root, &opts)?;
                if cli.json {
                    emit_json(&res)?;
                } else {
                    println!(
                        "Debug-to-PR bridge (profile={}, dry_run={}): {}",
                        opts.profile, res.dry_run, res.command_line_preview
                    );
                    if let Some(out) = &res.stdout {
                        print!("{out}");
                    }
                }
            }
        },

        ResourceCommand::Update(upd_cmd) => match upd_cmd.action {
            UpdateAction::Check {
                include_prerelease,
                current_version,
                versions_dir,
                feed_file,
            } => {
                let resolved_versions_dir =
                    versions_dir.unwrap_or_else(|| config_dir.join(DEFAULT_VERSIONS_SUBDIR));
                let opts = UpdateCheckOptions {
                    current_version: current_version
                        .unwrap_or_else(|| h2t_core::LAUNCHER_VERSION.to_string()),
                    platform: h2t_core::env::current_platform().to_string(),
                    include_prerelease: include_prerelease || cfg.update.include_prerelease,
                    pinned_version: cfg.update.pinned_version.clone(),
                    versions_dir: Some(resolved_versions_dir),
                    api_url_override: None,
                };
                let report = match feed_file {
                    Some(path) => {
                        let fetcher = FileReleaseFeedFetcher { path };
                        check_for_update(&opts, &fetcher)?
                    }
                    None => check_for_update_live(&opts)?,
                };
                if cli.json {
                    emit_json(&report)?;
                } else if report.update_available {
                    println!(
                        "Update available: v{} -> v{}\nRelease: {}",
                        report.current_version,
                        report.latest_version.as_deref().unwrap_or("?"),
                        report.release_url
                    );
                    if report.suppressed_by_pin {
                        println!(
                            "Note: startup prompts suppressed because version is pinned to v{}",
                            report.pinned_version.as_deref().unwrap_or("?")
                        );
                    }
                    if let Some(asset) = &report.asset {
                        println!("Asset: {} ({} bytes)", asset.name, asset.size_bytes);
                    }
                    if let Some(mod_asset) = &report.mod_asset {
                        println!("Mod package: {} ({})", mod_asset.name, mod_asset.download_url);
                    }
                    println!("Run: h2t update apply --yes");
                } else {
                    println!(
                        "Launcher is up to date (v{}, status={}, cached={})",
                        report.current_version,
                        report.status,
                        report.cached_versions.len()
                    );
                }
            }
            UpdateAction::List {
                include_prerelease,
                current_version,
                versions_dir,
                feed_file,
            } => {
                let resolved_versions_dir =
                    versions_dir.unwrap_or_else(|| config_dir.join(DEFAULT_VERSIONS_SUBDIR));
                let opts = ReleaseListOptions {
                    current_version: current_version
                        .unwrap_or_else(|| h2t_core::LAUNCHER_VERSION.to_string()),
                    platform: h2t_core::env::current_platform().to_string(),
                    include_prerelease: include_prerelease || cfg.update.include_prerelease,
                    pinned_version: cfg.update.pinned_version.clone(),
                    versions_dir: Some(resolved_versions_dir),
                    api_url_override: None,
                };
                let catalog = match feed_file {
                    Some(path) => {
                        let fetcher = FileReleaseFeedFetcher { path };
                        list_releases(&opts, &fetcher)?
                    }
                    None => list_releases_live(&opts)?,
                };
                if cli.json {
                    emit_json(&catalog)?;
                } else {
                    println!(
                        "Available versions (current=v{}, platform={}, offline_fallback={}):",
                        catalog.current_version, catalog.platform, catalog.offline_fallback
                    );
                    if let Some(warn) = &catalog.warning {
                        println!("  warning: {warn}");
                    }
                    for entry in &catalog.entries {
                        let mut tags = Vec::new();
                        if entry.is_current {
                            tags.push("current");
                        }
                        if entry.is_latest {
                            tags.push("latest");
                        }
                        if entry.is_pinned {
                            tags.push("pinned");
                        }
                        if entry.cached_locally {
                            tags.push("cached");
                        }
                        if entry.prerelease {
                            tags.push("pre");
                        }
                        let tag_str = if tags.is_empty() {
                            String::new()
                        } else {
                            format!(" [{}]", tags.join(", "))
                        };
                        let date = entry
                            .published_at
                            .as_deref()
                            .and_then(|s| s.get(..10))
                            .unwrap_or("-");
                        println!("  v{}{tag_str} ({date})", entry.version);
                    }
                }
            }
            UpdateAction::Apply {
                yes,
                dry_run,
                include_prerelease,
                force,
                launch_handoff,
                no_relaunch,
                target_version,
                versions_dir,
                no_local_cache,
                no_pin,
                staging_dir,
                install_dir,
                expect_sha256,
                current_version,
                feed_file,
            } => {
                let resolved_install = install_dir.unwrap_or_else(|| {
                    std::env::current_exe()
                        .ok()
                        .and_then(|p| p.parent().map(Path::to_path_buf))
                        .unwrap_or_else(|| config_dir.join("bin"))
                });
                let resolved_versions_dir =
                    versions_dir.unwrap_or_else(|| config_dir.join(DEFAULT_VERSIONS_SUBDIR));
                let opts = UpdateApplyOptions {
                    current_version: current_version
                        .unwrap_or_else(|| h2t_core::LAUNCHER_VERSION.to_string()),
                    platform: h2t_core::env::current_platform().to_string(),
                    include_prerelease: include_prerelease || cfg.update.include_prerelease,
                    yes,
                    dry_run,
                    force,
                    staging_dir: staging_dir.unwrap_or_else(|| config_dir.join("updates")),
                    install_dir: resolved_install,
                    launch_handoff,
                    relaunch: !no_relaunch,
                    wait_pid: if launch_handoff {
                        Some(std::process::id())
                    } else {
                        None
                    },
                    expected_sha256: expect_sha256,
                    api_url_override: None,
                    target_version,
                    versions_dir: Some(resolved_versions_dir),
                    max_cached_versions: cfg.update.max_cached_versions,
                    prefer_local_cache: !no_local_cache,
                    pinned_version: cfg.update.pinned_version.clone(),
                };
                let res = match feed_file {
                    Some(path) => {
                        let fetcher = FileReleaseFeedFetcher { path };
                        let downloader = h2t_core::runtime::HttpRuntimeDownloader {
                            timeout_secs: h2t_core::update::DEFAULT_DOWNLOAD_TIMEOUT_SECS,
                        };
                        apply_update(&opts, &fetcher, &downloader)?
                    }
                    None => apply_update_live(&opts)?,
                };
                if yes
                    && !dry_run
                    && (res.status == "staged" || res.status == "handoff_spawned")
                {
                    if res.direction == "downgrade" && !no_pin {
                        cfg.update.pinned_version = res.target_version.clone();
                        save_config(&config_dir, &cfg)?;
                    } else if res.direction == "upgrade" && cfg.update.pinned_version.is_some() {
                        cfg.update.pinned_version = None;
                        save_config(&config_dir, &cfg)?;
                    }
                }
                if cli.json {
                    emit_json(&res)?;
                } else {
                    println!(
                        "Update status: {} (v{} -> v{}, direction={}, source={})",
                        res.status,
                        res.current_version,
                        res.target_version
                            .as_deref()
                            .or(res.latest_version.as_deref())
                            .unwrap_or("none"),
                        res.direction,
                        res.source
                    );
                    if let Some(bak) = &res.backup_dir {
                        println!("Backup snapshot: {}", bak.display());
                    }
                    if let Some(script) = &res.handoff_script {
                        println!("Handoff script: {}", script.display());
                    }
                    if res.status == "awaiting_confirmation" {
                        println!("Run with --yes to confirm: {}", res.next_command);
                    }
                }
                if res.exit_code == ExitCode::AwaitingConfirmation.as_i32() {
                    return Ok(ExitCode::AwaitingConfirmation);
                }
            }
            UpdateAction::Rollback {
                yes,
                dry_run,
                launch_handoff,
                no_relaunch,
                include_prerelease,
                current_version,
                versions_dir,
                staging_dir,
                install_dir,
                feed_file,
                no_pin,
            } => {
                let resolved_current = current_version
                    .unwrap_or_else(|| h2t_core::LAUNCHER_VERSION.to_string());
                let resolved_versions_dir =
                    versions_dir.unwrap_or_else(|| config_dir.join(DEFAULT_VERSIONS_SUBDIR));
                let list_opts = ReleaseListOptions {
                    current_version: resolved_current.clone(),
                    platform: h2t_core::env::current_platform().to_string(),
                    include_prerelease: include_prerelease || cfg.update.include_prerelease,
                    pinned_version: cfg.update.pinned_version.clone(),
                    versions_dir: Some(resolved_versions_dir.clone()),
                    api_url_override: None,
                };
                let target = match &feed_file {
                    Some(path) => {
                        let fetcher = FileReleaseFeedFetcher { path: path.clone() };
                        resolve_rollback_target(&list_opts, &fetcher)?
                    }
                    None => resolve_rollback_target_live(&list_opts)?,
                };
                let resolved_install = install_dir.unwrap_or_else(|| {
                    std::env::current_exe()
                        .ok()
                        .and_then(|p| p.parent().map(Path::to_path_buf))
                        .unwrap_or_else(|| config_dir.join("bin"))
                });
                let opts = UpdateApplyOptions {
                    current_version: resolved_current,
                    platform: h2t_core::env::current_platform().to_string(),
                    include_prerelease: include_prerelease || cfg.update.include_prerelease,
                    yes,
                    dry_run,
                    force: false,
                    staging_dir: staging_dir.unwrap_or_else(|| config_dir.join("updates")),
                    install_dir: resolved_install,
                    launch_handoff,
                    relaunch: !no_relaunch,
                    wait_pid: if launch_handoff {
                        Some(std::process::id())
                    } else {
                        None
                    },
                    expected_sha256: None,
                    api_url_override: None,
                    target_version: Some(target.version),
                    versions_dir: Some(resolved_versions_dir),
                    max_cached_versions: cfg.update.max_cached_versions,
                    prefer_local_cache: true,
                    pinned_version: cfg.update.pinned_version.clone(),
                };
                let res = match feed_file {
                    Some(path) => {
                        let fetcher = FileReleaseFeedFetcher { path };
                        let downloader = h2t_core::runtime::HttpRuntimeDownloader {
                            timeout_secs: h2t_core::update::DEFAULT_DOWNLOAD_TIMEOUT_SECS,
                        };
                        apply_update(&opts, &fetcher, &downloader)?
                    }
                    None => apply_update_live(&opts)?,
                };
                if yes
                    && !dry_run
                    && !no_pin
                    && (res.status == "staged" || res.status == "handoff_spawned")
                {
                    cfg.update.pinned_version = res.target_version.clone();
                    save_config(&config_dir, &cfg)?;
                }
                if cli.json {
                    emit_json(&res)?;
                } else {
                    println!(
                        "Rollback status: {} (v{} -> v{}, source={})",
                        res.status,
                        res.current_version,
                        res.target_version.as_deref().unwrap_or("none"),
                        res.source
                    );
                    if let Some(script) = &res.handoff_script {
                        println!("Handoff script: {}", script.display());
                    }
                    if res.status == "awaiting_confirmation" {
                        println!("Run with --yes to confirm: h2t update rollback --yes");
                    }
                }
                if res.exit_code == ExitCode::AwaitingConfirmation.as_i32() {
                    return Ok(ExitCode::AwaitingConfirmation);
                }
            }
            UpdateAction::Pin { version } => {
                let parsed = SemVer::parse(&version)?;
                let normalized = parsed.normalized();
                cfg.update.pinned_version = Some(normalized.clone());
                let saved = save_config(&config_dir, &cfg)?;
                if cli.json {
                    emit_json(&serde_json::json!({
                        "ok": true,
                        "pinnedVersion": normalized,
                        "configPath": saved,
                    }))?;
                } else {
                    println!("Pinned launcher version to v{normalized} (saved to {})", saved.display());
                }
            }
            UpdateAction::Unpin => {
                cfg.update.pinned_version = None;
                let saved = save_config(&config_dir, &cfg)?;
                if cli.json {
                    emit_json(&serde_json::json!({
                        "ok": true,
                        "pinnedVersion": serde_json::Value::Null,
                        "configPath": saved,
                    }))?;
                } else {
                    println!("Cleared pinned launcher version (saved to {})", saved.display());
                }
            }
        },

        ResourceCommand::Save(save_cmd) => match save_cmd.action {
            SaveAction::List => {
                let saves = list_room_saves(&config_dir)?;
                if cli.json {
                    emit_json(&saves)?;
                } else if saves.is_empty() {
                    println!("No room saves found under {}", config_dir.join("saves").display());
                } else {
                    println!("Room Saves ({}):", saves.len());
                    for s in &saves {
                        let boot_map =
                            inspect_save_boot_map(&s.dir).unwrap_or_else(|| "F_Opening01".into());
                        println!(
                            "  {}  name={:?}  map={}  boot_map={}  has_save={}  dir={}",
                            s.id,
                            s.name,
                            s.last_map.as_deref().unwrap_or("new"),
                            boot_map,
                            s.has_h2t_save,
                            s.dir.display()
                        );
                    }
                }
            }
            SaveAction::Create { name } => {
                let created = create_room_save(&config_dir, &name)?;
                let _ = append_launcher_log(
                    &config_dir,
                    LauncherLogInput {
                        source: "cli".to_string(),
                        action: "create_room_save".to_string(),
                        cli_equiv: format!("h2t save create {:?}", created.name),
                        ok: true,
                        summary: format!("Created room save {} ({})", created.id, created.name),
                        error: None,
                    },
                );
                if cli.json {
                    emit_json(&created)?;
                } else {
                    println!(
                        "Created room save {} ({}) at {}",
                        created.id,
                        created.name,
                        created.dir.display()
                    );
                }
            }
            SaveAction::Show { id } => {
                let details = get_room_save_details(&config_dir, &id)?;
                if cli.json {
                    emit_json(&details)?;
                } else {
                    println!("Room Save: {} ({})", details.info.id, details.info.name);
                    println!("  dir:        {}", details.info.dir.display());
                    println!("  bootMap:    {}", details.boot_map);
                    println!(
                        "  lastMap:    {}",
                        details.info.last_map.as_deref().unwrap_or("new")
                    );
                    println!(
                        "  players:    {}",
                        if details.info.players.is_empty() {
                            "-".to_string()
                        } else {
                            details.info.players.join(", ")
                        }
                    );
                    println!("  hasH2tSave: {}", details.info.has_h2t_save);
                    println!("{}", format_save_file_summary("cur", &details.cur));
                    println!("{}", format_save_file_summary("prev", &details.prev));
                }
            }
            SaveAction::Rename { id, new_name } => {
                let updated = rename_room_save(&config_dir, &id, &new_name)?;
                let _ = append_launcher_log(
                    &config_dir,
                    LauncherLogInput {
                        source: "cli".to_string(),
                        action: "rename_room_save".to_string(),
                        cli_equiv: format!("h2t save rename {} {:?}", updated.id, updated.name),
                        ok: true,
                        summary: format!("Renamed room save {} to {}", updated.id, updated.name),
                        error: None,
                    },
                );
                if cli.json {
                    emit_json(&updated)?;
                } else {
                    println!("Renamed room save {} to {:?}", updated.id, updated.name);
                }
            }
            SaveAction::Clone {
                source_id,
                new_name,
            } => {
                let cloned = clone_room_save(&config_dir, &source_id, &new_name)?;
                let _ = append_launcher_log(
                    &config_dir,
                    LauncherLogInput {
                        source: "cli".to_string(),
                        action: "clone_room_save".to_string(),
                        cli_equiv: format!(
                            "h2t save clone {source_id} {:?}",
                            cloned.name
                        ),
                        ok: true,
                        summary: format!(
                            "Cloned room save {source_id} -> {} ({})",
                            cloned.id, cloned.name
                        ),
                        error: None,
                    },
                );
                if cli.json {
                    emit_json(&cloned)?;
                } else {
                    println!(
                        "Cloned room save {source_id} -> {} ({}) at {}",
                        cloned.id,
                        cloned.name,
                        cloned.dir.display()
                    );
                }
            }
            SaveAction::Export { id, out_zip } => {
                let exported = export_room_save(&config_dir, &id, &out_zip)?;
                let _ = append_launcher_log(
                    &config_dir,
                    LauncherLogInput {
                        source: "cli".to_string(),
                        action: "export_room_save".to_string(),
                        cli_equiv: format!(
                            "h2t save export {} {}",
                            exported.save_id,
                            exported.archive_path.display()
                        ),
                        ok: true,
                        summary: format!(
                            "Exported room save {} to {} ({} bytes)",
                            exported.save_id,
                            exported.archive_path.display(),
                            exported.size_bytes
                        ),
                        error: None,
                    },
                );
                if cli.json {
                    emit_json(&exported)?;
                } else {
                    println!(
                        "Exported room save {} ({}) to {} ({} bytes, files: {})",
                        exported.save_id,
                        exported.name,
                        exported.archive_path.display(),
                        exported.size_bytes,
                        exported.files.join(", ")
                    );
                }
            }
            SaveAction::Import { archive_zip, name } => {
                let imported = import_room_save(&config_dir, &archive_zip, name.as_deref())?;
                let _ = append_launcher_log(
                    &config_dir,
                    LauncherLogInput {
                        source: "cli".to_string(),
                        action: "import_room_save".to_string(),
                        cli_equiv: format!("h2t save import {}", archive_zip.display()),
                        ok: true,
                        summary: format!(
                            "Imported room save {} ({}) from {}",
                            imported.id,
                            imported.name,
                            archive_zip.display()
                        ),
                        error: None,
                    },
                );
                if cli.json {
                    emit_json(&imported)?;
                } else {
                    println!(
                        "Imported room save {} ({}) at {}",
                        imported.id,
                        imported.name,
                        imported.dir.display()
                    );
                }
            }
            SaveAction::Delete { id } => {
                delete_room_save(&config_dir, &id)?;
                let _ = append_launcher_log(
                    &config_dir,
                    LauncherLogInput {
                        source: "cli".to_string(),
                        action: "delete_room_save".to_string(),
                        cli_equiv: format!("h2t save delete {id}"),
                        ok: true,
                        summary: format!("Deleted room save {id}"),
                        error: None,
                    },
                );
                if cli.json {
                    emit_json(&serde_json::json!({
                        "ok": true,
                        "deletedId": id,
                    }))?;
                } else {
                    println!("Deleted room save {id}");
                }
            }
            SaveAction::Status { web_url, web_port } => {
                let base_url = resolve_save_web_url(&cfg, web_url, web_port);
                let status = fetch_live_save_status(&base_url)?;
                if cli.json {
                    emit_json(&status)?;
                } else {
                    println!("Live Authority h2tSave Status ({}):", status.web_url);
                    println!(
                        "  room:        {} (id={}, online={})",
                        status.room_name.as_deref().unwrap_or("-"),
                        status.room_id.as_deref().unwrap_or("-"),
                        status.online_count
                    );
                    println!("  saves:       {}", status.saves);
                    println!(
                        "  lastMap:     {}",
                        status.last_map.as_deref().unwrap_or("-")
                    );
                    println!(
                        "  players:     {}",
                        if status.players.is_empty() {
                            "-".to_string()
                        } else {
                            status.players.join(", ")
                        }
                    );
                    println!("  dir:         {}", status.dir.as_deref().unwrap_or("-"));
                    if let Some(err) = &status.error {
                        println!("  error:       {err}");
                    }
                    if let Some(last) = &status.last {
                        println!(
                            "  last:        seq={} bytes={} map={} world={} players={}",
                            last.seq.map(|v| v.to_string()).unwrap_or_else(|| "-".into()),
                            last.bytes.map(|v| v.to_string()).unwrap_or_else(|| "-".into()),
                            last.map.as_deref().unwrap_or("-"),
                            last.world.as_deref().unwrap_or("-"),
                            last.players.map(|v| v.to_string()).unwrap_or_else(|| "-".into()),
                        );
                    }
                    if let Some(rest) = &status.restore {
                        println!(
                            "  restore:     result={} from={} seq={} map={} world={}",
                            rest.result.as_deref().unwrap_or("-"),
                            rest.from.as_deref().unwrap_or("-"),
                            rest.seq.map(|v| v.to_string()).unwrap_or_else(|| "-".into()),
                            rest.map.as_deref().unwrap_or("-"),
                            rest.world.as_deref().unwrap_or("-"),
                        );
                    }
                    if let Some(line) = &status.line {
                        println!("  line:        {line}");
                    }
                }
            }
            SaveAction::Now {
                map,
                web_url,
                web_port,
            } => {
                let base_url = resolve_save_web_url(&cfg, web_url, web_port);
                let res = trigger_live_save_now(&base_url, map.as_deref())?;
                if cli.json {
                    emit_json(&res)?;
                } else {
                    println!(
                        "Live h2tsave now (ok={}, seq={}, bytes={}, map={}, world={}, players={}):",
                        res.ok,
                        res.seq.map(|v| v.to_string()).unwrap_or_else(|| "-".into()),
                        res.bytes.map(|v| v.to_string()).unwrap_or_else(|| "-".into()),
                        res.map.as_deref().unwrap_or("-"),
                        res.world.as_deref().unwrap_or("-"),
                        res.players.map(|v| v.to_string()).unwrap_or_else(|| "-".into()),
                    );
                    for l in &res.lines {
                        println!("  {l}");
                    }
                    if let Some(line) = &res.line {
                        println!("  {line}");
                    }
                }
                if !res.ok {
                    return Ok(ExitCode::BridgeError);
                }
            }
            SaveAction::Digests { web_url, web_port } => {
                let base_url = resolve_save_web_url(&cfg, web_url, web_port);
                let digests = fetch_live_save_digests(&base_url)?;
                if cli.json {
                    emit_json(&digests)?;
                } else {
                    println!(
                        "Live h2tsave digests (ok={}, world={}):",
                        digests.ok,
                        digests.world.as_deref().unwrap_or("-")
                    );
                    for (player, hex) in &digests.players {
                        println!("  player {player}={hex}");
                    }
                    if digests.players.is_empty() {
                        for l in &digests.lines {
                            println!("  {l}");
                        }
                    }
                }
                if !digests.ok {
                    return Ok(ExitCode::BridgeError);
                }
            }
        },

        ResourceCommand::Logs(logs_cmd) => {
            if logs_cmd.path.is_some() || logs_cmd.analyze.is_some() {
                let report = if let Some(dir) = logs_cmd.path.as_deref() {
                    analyze_session_dir(dir)?
                } else {
                    let target = logs_cmd.analyze.as_deref().unwrap_or("latest");
                    analyze_session(&config_dir, target)?
                };
                if cli.json {
                    emit_json(&report)?;
                } else {
                    println!("{}", report.summary);
                    println!(
                        "  dir:      {}",
                        report.session_dir.display()
                    );
                    println!(
                        "  git:      commit={} branch={} dirty={}",
                        report.git_commit,
                        report.git_branch.as_deref().unwrap_or("-"),
                        report
                            .git_dirty
                            .map(|d| d.to_string())
                            .unwrap_or_else(|| "-".to_string())
                    );
                    println!(
                        "  runtime:  mode={} transport={} outcome={} durationMs={}",
                        report.mode,
                        report.transport,
                        report.outcome,
                        report
                            .duration_ms
                            .map(|d| d.to_string())
                            .unwrap_or_else(|| "-".to_string())
                    );
                    if !report.processes.is_empty() {
                        println!("  processes:");
                        for p in &report.processes {
                            println!(
                                "    - {} pid={} exit={:?} log={}",
                                p.role,
                                p.pid
                                    .map(|v| v.to_string())
                                    .unwrap_or_else(|| "-".to_string()),
                                p.exit_code,
                                p.log_file.as_deref().unwrap_or("-")
                            );
                        }
                    }
                    if !report.findings.is_empty() {
                        println!("  findings ({}):", report.findings.len());
                        for f in &report.findings {
                            println!(
                                "    [{}] ({}/{}) role={} {}:{} | {}",
                                f.severity.to_uppercase(),
                                f.category,
                                f.fingerprint,
                                f.role,
                                f.file,
                                f.line,
                                f.excerpt.replace('\n', " \\n ")
                            );
                        }
                    }
                }
            } else if logs_cmd.sessions {
                let sessions = list_session_logs(&config_dir)?;
                if cli.json {
                    emit_json(&sessions)?;
                } else if sessions.is_empty() {
                    println!(
                        "No per-session log directories yet ({})",
                        h2t_core::session_log::sessions_root_dir(&config_dir)?.display()
                    );
                } else {
                    println!("Session Logs ({}, newest first):", sessions.len());
                    for s in &sessions {
                        let files = if s.log_files.is_empty() {
                            "(no .log files)".to_string()
                        } else {
                            s.log_files.join(", ")
                        };
                        println!(
                            "  {}  commit={}  time={}  mode={}  files=[{}]",
                            s.session_id, s.git_commit, s.started_at_iso, s.mode, files
                        );
                    }
                }
            } else if logs_cmd.session.is_some() || logs_cmd.role.is_some() {
                let session_sel = logs_cmd.session.as_deref().ok_or_else(|| {
                    H2tError::validation_field(
                        "missing_session",
                        "session",
                        "--role requires --session <id|latest>",
                    )
                })?;
                let role_name = logs_cmd.role.as_deref().ok_or_else(|| {
                    H2tError::validation_field(
                        "missing_role",
                        "role",
                        "--session requires --role <role>",
                    )
                })?;
                let report =
                    read_session_log_tail(&config_dir, session_sel, role_name, logs_cmd.tail)?;
                if cli.json {
                    emit_json(&report)?;
                } else {
                    println!(
                        "Session {} [commit={}] role={} ({}/{} lines, {}):",
                        report.session_id,
                        report.git_commit,
                        report.role,
                        report.lines.len(),
                        report.total_lines,
                        report.log_path.display()
                    );
                    for line in &report.lines {
                        println!("{line}");
                    }
                }
            } else {
                let entries = read_launcher_logs(&config_dir, logs_cmd.tail)?;
                if cli.json {
                    emit_json(&entries)?;
                } else if entries.is_empty() {
                    println!(
                        "No launcher ring log entries yet ({})",
                        h2t_core::ring_log::ring_log_path(&config_dir)?.display()
                    );
                } else {
                    for e in &entries {
                        let status = if e.ok { "OK" } else { "ERR" };
                        let mut tag = String::new();
                        if let Some(sid) = &e.session_id {
                            tag.push_str(&format!(" session={sid}"));
                        }
                        if let Some(commit) = &e.git_commit {
                            tag.push_str(&format!(" commit={commit}"));
                        }
                        println!(
                            "#{} [{} {} {}{}] {} | cli: {} | {}",
                            e.seq, e.ts_ms, e.source, status, tag, e.action, e.cli_equiv, e.summary
                        );
                        if let Some(err) = &e.error {
                            println!("    error: {err}");
                        }
                    }
                }
            }
        }
    }

    Ok(ExitCode::Ok)
}

pub fn execute_cli() -> i32 {
    let args: Vec<String> = std::env::args().collect();
    let wants_json = args.iter().any(|a| a == "--json");

    match Cli::try_parse_from(&args) {
        Ok(cli) => match run(cli) {
            Ok(code) => code.as_i32(),
            Err(err) => {
                if wants_json {
                    if let Ok(s) = serde_json::to_string_pretty(&err.to_payload()) {
                        println!("{s}");
                    }
                } else {
                    eprintln!("error: {err}");
                }
                err.exit_code().as_i32()
            }
        },
        Err(clap_err) => {
            let code = clap_err.exit_code();
            let _ = clap_err.print();
            code
        }
    }
}

fn main() {
    std::process::exit(execute_cli());
}
