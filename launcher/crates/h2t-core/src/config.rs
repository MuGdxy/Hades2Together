use std::collections::BTreeMap;
use std::fs;
use std::path::{Path, PathBuf};

use serde::{Deserialize, Serialize};

use crate::appearance::{self, AppearanceConfig};
use crate::error::{H2tError, H2tResult};
use crate::room::ConnectionMode;
use crate::voice::{self, PlaybackMode};

pub const CONFIG_SCHEMA_VERSION: u32 = 1;
pub const CONFIG_FILE_NAME: &str = "launcher-config.json";
pub const DEFAULT_MAX_CACHED_VERSIONS: usize = 5;
pub const MIN_CACHED_VERSIONS: usize = 1;
pub const MAX_CACHED_VERSIONS: usize = 20;
pub const DEFAULT_MAX_SESSION_LOGS: usize = 20;
pub const MIN_SESSION_LOGS: usize = 1;

fn default_auto_check() -> bool {
    true
}

fn default_max_cached_versions() -> usize {
    DEFAULT_MAX_CACHED_VERSIONS
}

fn default_max_session_logs() -> usize {
    DEFAULT_MAX_SESSION_LOGS
}

/// Clamps `max_session_logs` to at least `MIN_SESSION_LOGS` (1).
pub fn clamp_max_session_logs(value: usize) -> usize {
    value.max(MIN_SESSION_LOGS)
}

fn default_true() -> bool {
    true
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
pub struct RoomConfig {
    pub default_mode: ConnectionMode,
    pub player_port: u16,
    pub web_bind: String,
    pub web_port: u16,
    pub max_players: u8,
    pub cloud_gateway_url: String,
    pub lan_host: String,
}

impl Default for RoomConfig {
    fn default() -> Self {
        Self {
            default_mode: ConnectionMode::Steam,
            player_port: 27780,
            web_bind: "127.0.0.1".to_string(),
            web_port: 27781,
            max_players: 4,
            cloud_gateway_url: "https://cloud.hades2together.dev".to_string(),
            lan_host: "127.0.0.1".to_string(),
        }
    }
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
pub struct AgentConfig {
    pub default_preset: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub custom_prompt_path: Option<PathBuf>,
    /// Default false: AI guest runs low graphics to save VRAM.
    pub ai_high_graphics: bool,
    /// Default false: AI guest runs `/DisableAudio=true` (muted).
    pub ai_audio: bool,
}

impl Default for AgentConfig {
    fn default() -> Self {
        Self {
            default_preset: "guide-newcomer".to_string(),
            custom_prompt_path: None,
            ai_high_graphics: false,
            ai_audio: false,
        }
    }
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
pub struct VoiceConfig {
    pub equipped_pack_id: String,
    pub playback_mode: PlaybackMode,
    #[serde(default)]
    pub extra_pack_dirs: Vec<PathBuf>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub community_index_url: Option<String>,
}

impl Default for VoiceConfig {
    fn default() -> Self {
        Self {
            equipped_pack_id: "moyuan_guide".to_string(),
            playback_mode: PlaybackMode::AgentsOnly,
            extra_pack_dirs: Vec::new(),
            community_index_url: None,
        }
    }
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
pub struct MemoryConfig {
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub workspace_dir: Option<PathBuf>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub git_remote: Option<String>,
    pub base_branch: String,
}

impl Default for MemoryConfig {
    fn default() -> Self {
        Self {
            workspace_dir: None,
            git_remote: None,
            base_branch: "main".to_string(),
        }
    }
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
pub struct DebugConfig {
    pub default_profile: String,
    pub upstream_repo: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub fork_owner: Option<String>,
}

impl Default for DebugConfig {
    fn default() -> Self {
        Self {
            default_profile: "player".to_string(),
            upstream_repo: "MuGdxy/Hades2Together".to_string(),
            fork_owner: None,
        }
    }
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
pub struct UpdateConfig {
    #[serde(default = "default_auto_check")]
    pub auto_check: bool,
    #[serde(default)]
    pub include_prerelease: bool,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub pinned_version: Option<String>,
    #[serde(default = "default_max_cached_versions")]
    pub max_cached_versions: usize,
}

impl Default for UpdateConfig {
    fn default() -> Self {
        Self {
            auto_check: true,
            include_prerelease: false,
            pinned_version: None,
            max_cached_versions: DEFAULT_MAX_CACHED_VERSIONS,
        }
    }
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
pub struct RecordingConfig {
    #[serde(default)]
    pub auto_record: bool,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub obs_path: Option<PathBuf>,
    #[serde(default = "default_true")]
    pub minimize_to_tray: bool,
    #[serde(default = "default_true")]
    pub auto_stop_on_exit: bool,
}

impl Default for RecordingConfig {
    fn default() -> Self {
        Self {
            auto_record: false,
            obs_path: None,
            minimize_to_tray: true,
            auto_stop_on_exit: true,
        }
    }
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
pub struct LauncherConfig {
    pub schema_version: u32,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub game_dir: Option<PathBuf>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub repo_dir: Option<PathBuf>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub language: Option<String>,
    pub player_name: String,
    pub room: RoomConfig,
    pub appearance: AppearanceConfig,
    pub voice: VoiceConfig,
    pub agent: AgentConfig,
    pub memory: MemoryConfig,
    pub debug: DebugConfig,
    #[serde(default)]
    pub update: UpdateConfig,
    #[serde(default)]
    pub recording: RecordingConfig,
    /// Maximum number of per-session commit-tagged log directories retained (default 20, min 1).
    #[serde(default = "default_max_session_logs")]
    pub max_session_logs: usize,
    #[serde(default, skip_serializing_if = "BTreeMap::is_empty")]
    pub custom_presets: BTreeMap<String, PathBuf>,
}

impl Default for LauncherConfig {
    fn default() -> Self {
        Self {
            schema_version: CONFIG_SCHEMA_VERSION,
            game_dir: None,
            repo_dir: None,
            language: None,
            player_name: "Melinoe".to_string(),
            room: RoomConfig::default(),
            appearance: AppearanceConfig::default(),
            voice: VoiceConfig::default(),
            agent: AgentConfig::default(),
            memory: MemoryConfig::default(),
            debug: DebugConfig::default(),
            update: UpdateConfig::default(),
            recording: RecordingConfig::default(),
            max_session_logs: DEFAULT_MAX_SESSION_LOGS,
            custom_presets: BTreeMap::new(),
        }
    }
}

/// Validates and canonicalizes a game/UI language ID (`[A-Za-z0-9_-]`, 2..=16 chars)
/// for safe `/lang=<id>` CLI passing to `Hades2.exe`.
pub fn validate_game_language(raw: &str) -> H2tResult<String> {
    let trimmed = raw.trim();
    if trimmed.len() < 2
        || trimmed.len() > 16
        || !trimmed
            .bytes()
            .all(|b| b.is_ascii_alphanumeric() || b == b'-' || b == b'_')
    {
        return Err(H2tError::validation_field(
            "invalid_language",
            "language",
            format!(
                "language {raw:?} must be 2..=16 ASCII [A-Za-z0-9_-] characters"
            ),
        ));
    }
    let normalized = match trimmed.to_ascii_lowercase().as_str() {
        "zh" | "zh-cn" | "zh_cn" | "zh-hans" | "zh_hans" => "zh-CN".to_string(),
        "zh-tw" | "zh_tw" | "zh-hk" | "zh_hk" | "zh-hant" | "zh_hant" => "zh-TW".to_string(),
        "en" | "en-us" | "en_us" | "en-gb" | "en_gb" => "en".to_string(),
        "pt-br" | "pt_br" => "pt-BR".to_string(),
        _ => trimmed.to_string(),
    };
    Ok(normalized)
}

/// Normalizes an optional language string to a safe Hades II `/lang=<id>` tag
/// (`"zh-CN"`, `"en"`, `"zh-TW"`, `"ja"`, etc.), defaulting to `"zh-CN"` when empty/invalid.
pub fn normalize_game_language(raw: Option<&str>) -> String {
    raw.and_then(|s| validate_game_language(s).ok())
        .unwrap_or_else(|| "zh-CN".to_string())
}

/// Ensures a launcher config or working directory NEVER points inside retail `Saved Games\Hades II`.
pub fn ensure_not_saved_games(path: &Path) -> H2tResult<()> {
    let normalized = path
        .to_string_lossy()
        .replace('\\', "/")
        .to_ascii_lowercase();
    if normalized.contains("/saved games/hades ii")
        || normalized.ends_with("/saved games/hades ii")
        || normalized.contains("saved games/hades ii")
    {
        return Err(H2tError::security(
            "saved_games_forbidden",
            format!(
                "refusing path inside retail Saved Games\\Hades II: {}",
                path.display()
            ),
        ));
    }
    Ok(())
}

/// Resolves the independent per-user configuration directory (never under `Saved Games`).
pub fn resolve_config_dir(override_dir: Option<&Path>) -> H2tResult<PathBuf> {
    let dir = if let Some(d) = override_dir {
        d.to_path_buf()
    } else if let Ok(env_dir) = std::env::var("H2T_CONFIG_DIR") {
        let trimmed = env_dir.trim();
        if trimmed.is_empty() {
            default_platform_config_dir()
        } else {
            PathBuf::from(trimmed)
        }
    } else {
        default_platform_config_dir()
    };

    ensure_not_saved_games(&dir)?;
    Ok(dir)
}

fn default_platform_config_dir() -> PathBuf {
    #[cfg(target_os = "windows")]
    {
        if let Ok(appdata) = std::env::var("APPDATA") {
            if !appdata.trim().is_empty() {
                return PathBuf::from(appdata).join("Hades2Together");
            }
        }
        if let Ok(profile) = std::env::var("USERPROFILE") {
            if !profile.trim().is_empty() {
                return PathBuf::from(profile)
                    .join("AppData")
                    .join("Roaming")
                    .join("Hades2Together");
            }
        }
        PathBuf::from(".hades2together")
    }

    #[cfg(target_os = "macos")]
    {
        if let Ok(home) = std::env::var("HOME") {
            return PathBuf::from(home)
                .join("Library")
                .join("Application Support")
                .join("Hades2Together");
        }
        PathBuf::from(".hades2together")
    }

    #[cfg(all(not(target_os = "windows"), not(target_os = "macos")))]
    {
        if let Ok(xdg) = std::env::var("XDG_CONFIG_HOME") {
            if !xdg.trim().is_empty() {
                return PathBuf::from(xdg).join("hades2together");
            }
        }
        if let Ok(home) = std::env::var("HOME") {
            return PathBuf::from(home).join(".config").join("hades2together");
        }
        PathBuf::from(".hades2together")
    }
}

pub fn config_file_path(config_dir: &Path) -> H2tResult<PathBuf> {
    ensure_not_saved_games(config_dir)?;
    Ok(config_dir.join(CONFIG_FILE_NAME))
}

pub fn load_config(config_dir: &Path) -> H2tResult<LauncherConfig> {
    let path = config_file_path(config_dir)?;
    if !path.exists() {
        return Ok(LauncherConfig::default());
    }
    let raw = fs::read_to_string(&path)?;
    let trimmed = raw.strip_prefix('\u{feff}').unwrap_or(&raw);
    let mut cfg: LauncherConfig = serde_json::from_str(trimmed)
        .map_err(|e| H2tError::Config(format!("failed to parse {}: {e}", path.display())))?;
    cfg.max_session_logs = clamp_max_session_logs(cfg.max_session_logs);
    Ok(cfg)
}

pub fn save_config(config_dir: &Path, cfg: &LauncherConfig) -> H2tResult<PathBuf> {
    ensure_not_saved_games(config_dir)?;
    fs::create_dir_all(config_dir)?;
    let path = config_file_path(config_dir)?;
    let tmp = config_dir.join(format!("{CONFIG_FILE_NAME}.tmp"));
    let body = serde_json::to_string_pretty(cfg)
        .map_err(|e| H2tError::Config(format!("failed to serialize config: {e}")))?;
    fs::write(&tmp, format!("{body}\n"))?;
    if path.exists() {
        let _ = fs::remove_file(&path);
    }
    fs::rename(&tmp, &path)?;
    Ok(path)
}

fn parse_bool(value: &str, key: &str) -> H2tResult<bool> {
    match value.trim().to_ascii_lowercase().as_str() {
        "true" | "1" | "yes" | "on" => Ok(true),
        "false" | "0" | "no" | "off" => Ok(false),
        _ => Err(H2tError::validation_field(
            "invalid_bool",
            key,
            format!("expected boolean (true|false) for {key}, got {value:?}"),
        )),
    }
}

fn parse_port(value: &str, key: &str) -> H2tResult<u16> {
    let port: u16 = value.trim().parse().map_err(|_| {
        H2tError::validation_field(
            "invalid_port",
            key,
            format!("expected TCP port 1..65535 for {key}, got {value:?}"),
        )
    })?;
    if port == 0 {
        return Err(H2tError::validation_field(
            "invalid_port",
            key,
            format!("port for {key} must be >= 1"),
        ));
    }
    Ok(port)
}

/// Applies a dotted key/value update to `LauncherConfig` with full validation.
pub fn set_config_key(cfg: &mut LauncherConfig, key: &str, value: &str) -> H2tResult<()> {
    let clean_key = key.trim();
    let val = value.trim();
    match clean_key {
        "game.dir" | "gameDir" => {
            if val.is_empty() {
                cfg.game_dir = None;
            } else {
                let p = PathBuf::from(val);
                ensure_not_saved_games(&p)?;
                cfg.game_dir = Some(p);
            }
        }
        "repo.dir" | "repoDir" => {
            if val.is_empty() {
                cfg.repo_dir = None;
            } else {
                let p = PathBuf::from(val);
                ensure_not_saved_games(&p)?;
                cfg.repo_dir = Some(p);
            }
        }
        "language" | "app.language" => {
            if val.is_empty() {
                cfg.language = None;
            } else {
                cfg.language = Some(validate_game_language(val)?);
            }
        }
        "player.name" | "playerName" => {
            if val.is_empty() || val.len() > 64 || val.chars().any(|c| c.is_control()) {
                return Err(H2tError::validation_field(
                    "invalid_player_name",
                    clean_key,
                    "player.name must be 1..64 non-control bytes",
                ));
            }
            cfg.player_name = val.to_string();
        }
        "room.mode" | "room.defaultMode" => {
            cfg.room.default_mode = ConnectionMode::parse_str(val)?;
        }
        "room.port" | "room.playerPort" => {
            cfg.room.player_port = parse_port(val, clean_key)?;
        }
        "room.web_bind" | "room.webBind" => {
            if val.is_empty() || val.chars().any(|c| c.is_whitespace() || c.is_control()) {
                return Err(H2tError::validation_field(
                    "invalid_bind",
                    clean_key,
                    "room.web_bind must be a non-empty host/IP without whitespace",
                ));
            }
            cfg.room.web_bind = val.to_string();
        }
        "room.web_port" | "room.webPort" => {
            cfg.room.web_port = parse_port(val, clean_key)?;
        }
        "room.max_players" | "room.maxPlayers" => {
            let n: u8 = val.parse().map_err(|_| {
                H2tError::validation_field(
                    "invalid_max_players",
                    clean_key,
                    "room.max_players must be an integer 1..=16",
                )
            })?;
            if !(1..=16).contains(&n) {
                return Err(H2tError::validation_field(
                    "invalid_max_players",
                    clean_key,
                    "room.max_players must be between 1 and 16",
                ));
            }
            cfg.room.max_players = n;
        }
        "room.cloud_gateway_url" | "room.cloudGatewayUrl" => {
            voice::validate_https_url(val, clean_key)?;
            cfg.room.cloud_gateway_url = val.to_string();
        }
        "room.lan_host" | "room.lanHost" => {
            if val.is_empty() || val.chars().any(|c| c.is_whitespace() || c.is_control()) {
                return Err(H2tError::validation_field(
                    "invalid_host",
                    clean_key,
                    "room.lan_host must be a valid host or IP",
                ));
            }
            cfg.room.lan_host = val.to_string();
        }
        "appearance.costume" => {
            appearance::validate_costume_id(val)?;
            cfg.appearance.costume = val.to_string();
        }
        "appearance.tint" | "appearance.color" => {
            appearance::parse_color(val)?;
            cfg.appearance.tint = val.to_string();
        }
        "appearance.seat_ring" | "appearance.seatRing" => {
            cfg.appearance.seat_ring = parse_bool(val, clean_key)?;
        }
        "voice.pack" | "voice.equippedPackId" => {
            voice::validate_pack_id(val)?;
            cfg.voice.equipped_pack_id = val.to_string();
        }
        "voice.playback_mode" | "voice.playbackMode" => {
            cfg.voice.playback_mode = PlaybackMode::parse_str(val)?;
        }
        "voice.community_index_url" | "voice.communityIndexUrl" => {
            if val.is_empty() {
                cfg.voice.community_index_url = None;
            } else {
                voice::validate_https_url(val, clean_key)?;
                cfg.voice.community_index_url = Some(val.to_string());
            }
        }
        "agent.preset" | "agent.defaultPreset" => {
            if val.is_empty() || val.chars().any(|c| c.is_control() || c.is_whitespace()) {
                return Err(H2tError::validation_field(
                    "invalid_preset",
                    clean_key,
                    "agent.preset must be a non-empty preset id",
                ));
            }
            cfg.agent.default_preset = val.to_string();
        }
        "agent.custom_prompt_path" | "agent.customPromptPath" => {
            if val.is_empty() {
                cfg.agent.custom_prompt_path = None;
            } else {
                let p = PathBuf::from(val);
                ensure_not_saved_games(&p)?;
                cfg.agent.custom_prompt_path = Some(p);
            }
        }
        "agent.ai_high_graphics" | "agent.aiHighGraphics" => {
            cfg.agent.ai_high_graphics = parse_bool(val, clean_key)?;
        }
        "agent.ai_audio" | "agent.aiAudio" => {
            cfg.agent.ai_audio = parse_bool(val, clean_key)?;
        }
        "memory.dir" | "memory.workspaceDir" => {
            if val.is_empty() {
                cfg.memory.workspace_dir = None;
            } else {
                let p = PathBuf::from(val);
                ensure_not_saved_games(&p)?;
                cfg.memory.workspace_dir = Some(p);
            }
        }
        "memory.git_remote" | "memory.gitRemote" => {
            cfg.memory.git_remote = if val.is_empty() {
                None
            } else {
                Some(val.to_string())
            };
        }
        "memory.base_branch" | "memory.baseBranch" => {
            if val.is_empty() || val.chars().any(|c| c.is_whitespace() || c.is_control()) {
                return Err(H2tError::validation_field(
                    "invalid_branch",
                    clean_key,
                    "memory.base_branch must be a valid branch name",
                ));
            }
            cfg.memory.base_branch = val.to_string();
        }
        "debug.profile" | "debug.defaultProfile" => match val {
            "player" | "developer" => cfg.debug.default_profile = val.to_string(),
            _ => {
                return Err(H2tError::validation_field(
                    "invalid_profile",
                    clean_key,
                    "debug.profile must be 'player' or 'developer'",
                ))
            }
        },
        "debug.upstream_repo" | "debug.upstreamRepo" => {
            if !val.contains('/') || val.chars().any(|c| c.is_whitespace() || c.is_control()) {
                return Err(H2tError::validation_field(
                    "invalid_repo",
                    clean_key,
                    "debug.upstream_repo must look like owner/repo",
                ));
            }
            cfg.debug.upstream_repo = val.to_string();
        }
        "debug.fork_owner" | "debug.forkOwner" => {
            cfg.debug.fork_owner = if val.is_empty() {
                None
            } else {
                Some(val.to_string())
            };
        }
        "update.auto_check" | "update.autoCheck" => {
            cfg.update.auto_check = parse_bool(val, clean_key)?;
        }
        "update.include_prerelease" | "update.includePrerelease" => {
            cfg.update.include_prerelease = parse_bool(val, clean_key)?;
        }
        "update.pinned_version" | "update.pinnedVersion" => {
            if val.is_empty()
                || val.eq_ignore_ascii_case("none")
                || val.eq_ignore_ascii_case("null")
            {
                cfg.update.pinned_version = None;
            } else {
                let parsed = crate::update::SemVer::parse(val).map_err(|_| {
                    H2tError::validation_field(
                        "invalid_semver",
                        clean_key,
                        format!(
                            "update.pinned_version must be a valid semantic version (e.g. 0.1.1) or empty/none/null, got {val:?}"
                        ),
                    )
                })?;
                cfg.update.pinned_version = Some(parsed.normalized());
            }
        }
        "update.max_cached_versions" | "update.maxCachedVersions" => {
            let n: usize = val.parse().map_err(|_| {
                H2tError::validation_field(
                    "invalid_max_cached_versions",
                    clean_key,
                    format!(
                        "update.max_cached_versions must be an integer {MIN_CACHED_VERSIONS}..={MAX_CACHED_VERSIONS}"
                    ),
                )
            })?;
            if !(MIN_CACHED_VERSIONS..=MAX_CACHED_VERSIONS).contains(&n) {
                return Err(H2tError::validation_field(
                    "invalid_max_cached_versions",
                    clean_key,
                    format!(
                        "update.max_cached_versions must be between {MIN_CACHED_VERSIONS} and {MAX_CACHED_VERSIONS}"
                    ),
                ));
            }
            cfg.update.max_cached_versions = n;
        }
        "recording.auto_record" | "recording.autoRecord" => {
            cfg.recording.auto_record = parse_bool(val, clean_key)?;
        }
        "recording.minimize_to_tray" | "recording.minimizeToTray" => {
            cfg.recording.minimize_to_tray = parse_bool(val, clean_key)?;
        }
        "recording.auto_stop_on_exit" | "recording.autoStopOnExit" => {
            cfg.recording.auto_stop_on_exit = parse_bool(val, clean_key)?;
        }
        "recording.obs_path" | "recording.obsPath" => {
            if val.is_empty() || val.eq_ignore_ascii_case("none") || val.eq_ignore_ascii_case("null")
            {
                cfg.recording.obs_path = None;
            } else {
                let p = PathBuf::from(val);
                ensure_not_saved_games(&p)?;
                cfg.recording.obs_path = Some(p);
            }
        }
        "max_session_logs" | "maxSessionLogs" | "logs.max_session_logs" | "logs.maxSessionLogs" => {
            let n: usize = val.parse().map_err(|_| {
                H2tError::validation_field(
                    "invalid_max_session_logs",
                    clean_key,
                    format!(
                        "max_session_logs must be a non-negative integer (clamped to >= {MIN_SESSION_LOGS}), got {val:?}"
                    ),
                )
            })?;
            cfg.max_session_logs = clamp_max_session_logs(n);
        }
        _ => {
            return Err(H2tError::validation_field(
                "unknown_config_key",
                clean_key,
                format!(
                    "unknown config key {clean_key:?}; try game.dir, player.name, room.mode, \
                     room.port, room.web_port, appearance.costume, appearance.tint, \
                     appearance.seat_ring, voice.pack, voice.playback_mode, agent.preset, \
                     agent.ai_high_graphics, agent.ai_audio, memory.dir, debug.profile, \
                     update.auto_check, update.include_prerelease, update.pinned_version, \
                     update.max_cached_versions, recording.auto_record, \
                     recording.minimize_to_tray, recording.auto_stop_on_exit, recording.obs_path, \
                     max_session_logs"
                ),
            ));
        }
    }
    Ok(())
}

/// Reads a dotted configuration key from `LauncherConfig`.
pub fn get_config_key(cfg: &LauncherConfig, key: &str) -> H2tResult<Option<String>> {
    let clean_key = key.trim();
    let val = match clean_key {
        "game.dir" | "gameDir" => cfg.game_dir.as_ref().map(|p| p.to_string_lossy().into_owned()),
        "repo.dir" | "repoDir" => cfg.repo_dir.as_ref().map(|p| p.to_string_lossy().into_owned()),
        "language" | "app.language" => cfg.language.clone(),
        "player.name" | "playerName" => Some(cfg.player_name.clone()),
        "room.mode" | "room.defaultMode" => Some(cfg.room.default_mode.as_str().to_string()),
        "room.port" | "room.playerPort" => Some(cfg.room.player_port.to_string()),
        "room.web_bind" | "room.webBind" => Some(cfg.room.web_bind.clone()),
        "room.web_port" | "room.webPort" => Some(cfg.room.web_port.to_string()),
        "room.max_players" | "room.maxPlayers" => Some(cfg.room.max_players.to_string()),
        "room.cloud_gateway_url" | "room.cloudGatewayUrl" => {
            Some(cfg.room.cloud_gateway_url.clone())
        }
        "room.lan_host" | "room.lanHost" => Some(cfg.room.lan_host.clone()),
        "appearance.costume" => Some(cfg.appearance.costume.clone()),
        "appearance.tint" | "appearance.color" => Some(cfg.appearance.tint.clone()),
        "appearance.seat_ring" | "appearance.seatRing" => Some(cfg.appearance.seat_ring.to_string()),
        "voice.pack" | "voice.equippedPackId" => Some(cfg.voice.equipped_pack_id.clone()),
        "voice.playback_mode" | "voice.playbackMode" => {
            Some(cfg.voice.playback_mode.as_str().to_string())
        }
        "voice.community_index_url" | "voice.communityIndexUrl" => {
            cfg.voice.community_index_url.clone()
        }
        "agent.preset" | "agent.defaultPreset" => Some(cfg.agent.default_preset.clone()),
        "agent.custom_prompt_path" | "agent.customPromptPath" => cfg
            .agent
            .custom_prompt_path
            .as_ref()
            .map(|p| p.to_string_lossy().into_owned()),
        "agent.ai_high_graphics" | "agent.aiHighGraphics" => {
            Some(cfg.agent.ai_high_graphics.to_string())
        }
        "agent.ai_audio" | "agent.aiAudio" => Some(cfg.agent.ai_audio.to_string()),
        "memory.dir" | "memory.workspaceDir" => cfg
            .memory
            .workspace_dir
            .as_ref()
            .map(|p| p.to_string_lossy().into_owned()),
        "memory.git_remote" | "memory.gitRemote" => cfg.memory.git_remote.clone(),
        "memory.base_branch" | "memory.baseBranch" => Some(cfg.memory.base_branch.clone()),
        "debug.profile" | "debug.defaultProfile" => Some(cfg.debug.default_profile.clone()),
        "debug.upstream_repo" | "debug.upstreamRepo" => Some(cfg.debug.upstream_repo.clone()),
        "debug.fork_owner" | "debug.forkOwner" => cfg.debug.fork_owner.clone(),
        "update.auto_check" | "update.autoCheck" => Some(cfg.update.auto_check.to_string()),
        "update.include_prerelease" | "update.includePrerelease" => {
            Some(cfg.update.include_prerelease.to_string())
        }
        "update.pinned_version" | "update.pinnedVersion" => cfg.update.pinned_version.clone(),
        "update.max_cached_versions" | "update.maxCachedVersions" => {
            Some(cfg.update.max_cached_versions.to_string())
        }
        "recording.auto_record" | "recording.autoRecord" => {
            Some(cfg.recording.auto_record.to_string())
        }
        "recording.minimize_to_tray" | "recording.minimizeToTray" => {
            Some(cfg.recording.minimize_to_tray.to_string())
        }
        "recording.auto_stop_on_exit" | "recording.autoStopOnExit" => {
            Some(cfg.recording.auto_stop_on_exit.to_string())
        }
        "recording.obs_path" | "recording.obsPath" => cfg
            .recording
            .obs_path
            .as_ref()
            .map(|p| p.to_string_lossy().into_owned()),
        "max_session_logs" | "maxSessionLogs" | "logs.max_session_logs" | "logs.maxSessionLogs" => {
            Some(cfg.max_session_logs.to_string())
        }
        _ => {
            return Err(H2tError::validation_field(
                "unknown_config_key",
                clean_key,
                format!("unknown config key {clean_key:?}"),
            ));
        }
    };
    Ok(val)
}
