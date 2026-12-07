//! D137 W5-D: Per-session commit-tagged log directory ring buffer & pure offline diagnostic analyzer.
//!
//! Each launched room session writes a self-contained, offline-analyzable troubleshooting bundle:
//! `<config_dir>/runtime/logs/sessions/<YYYYMMDD-HHMMSS>_<shortCommit>[_<seq>]/`
//!   - `session.json`   : structured metadata (git commit/branch/dirty, sanitized config snapshot,
//!                        process list & exit codes, start/end timestamps, session outcome)
//!   - `events.jsonl`   : cross-process unified timeline (`ts_ms`, `rel_ms`, `role`, `kind`,
//!                        `level`, `summary`, `detail`)
//!   - `<role>.log`     : per-process stdout/stderr logs (`authority.log`, `client.log`,
//!                        `ai_client.log`, `agent_runner.log`, etc.)
//!   - `artifacts/`     : frozen read-only snapshots (`status.txt`, `player-observe.json`, etc.)
//!                        copied on process crash or session stop so subsequent runs never
//!                        overwrite live evidence
//! alongside `<config_dir>/runtime/logs/latest_session.json`.
//!
//! Oldest valid session directories beyond `max_session_logs` (default 20, min 1) are pruned
//! automatically on new session creation, with strict `ensure_not_saved_games` and
//! `sessions_root` containment guards.

use std::collections::BTreeMap;
use std::fs::{self, File, OpenOptions};
use std::io::{BufRead, BufReader, Write};
use std::path::{Path, PathBuf};
use std::process::{Command, Stdio};
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::Mutex;
use std::time::{SystemTime, UNIX_EPOCH};

use serde::{Deserialize, Serialize};

use crate::config::{clamp_max_session_logs, ensure_not_saved_games};
use crate::error::{H2tError, H2tResult};
use crate::LAUNCHER_VERSION;

pub const SESSIONS_SUBDIR: &str = "sessions";
pub const SESSION_META_FILE_NAME: &str = "session.json";
pub const SESSION_EVENTS_FILE_NAME: &str = "events.jsonl";
pub const SESSION_ARTIFACTS_SUBDIR: &str = "artifacts";
pub const LATEST_SESSION_FILE_NAME: &str = "latest_session.json";
pub const FALLBACK_GIT_COMMIT: &str = "nogit";
const MAX_COMMIT_TAG_LEN: usize = 16;
const MAX_ROLE_NAME_LEN: usize = 64;
const MAX_ARTIFACT_FILE_BYTES: u64 = 4 * 1024 * 1024;
const MAX_ANALYSIS_FINDINGS: usize = 500;
const MAX_EXCERPT_CHARS: usize = 420;

static SESSION_LOG_LOCK: Mutex<()> = Mutex::new(());
static ATOMIC_TMP_SEQ: AtomicU64 = AtomicU64::new(0);

#[derive(Debug, Clone, Copy, Serialize, Deserialize, PartialEq, Eq, Default)]
#[serde(rename_all = "snake_case")]
pub enum SessionOutcome {
    #[default]
    Running,
    CleanStop,
    ProcessCrashed,
    StartupFailed,
}

impl SessionOutcome {
    pub fn as_str(self) -> &'static str {
        match self {
            Self::Running => "running",
            Self::CleanStop => "clean_stop",
            Self::ProcessCrashed => "process_crashed",
            Self::StartupFailed => "startup_failed",
        }
    }
}

/// Sanitized room configuration snapshot stored in `session.json` (never contains secrets/tokens).
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq, Default)]
#[serde(rename_all = "camelCase")]
pub struct SessionConfigSnapshot {
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub action: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub mode: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub transport: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub with_client: Option<bool>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub with_ai_client: Option<bool>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub ai_high_graphics: Option<bool>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub ai_audio: Option<bool>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub player_port: Option<u16>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub web_bind: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub web_port: Option<u16>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub max_players: Option<u8>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub save_id: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub ai_preset: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub language: Option<String>,
}

/// Per-process lifecycle record persisted inside `session.json`.
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
pub struct SessionProcessEntry {
    pub role: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub label: Option<String>,
    pub pid: u32,
    pub log_file: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub started_at_ms: Option<u64>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub exited_at_ms: Option<u64>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub exit_code: Option<i32>,
}

/// Complete structured metadata written to `<session_dir>/session.json`.
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
pub struct SessionLogMetadata {
    pub session_id: String,
    pub started_at_ms: u64,
    pub started_at_iso: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub ended_at_ms: Option<u64>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub ended_at_iso: Option<String>,
    pub git_commit: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub git_branch: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub git_dirty: Option<bool>,
    pub launcher_version: String,
    pub mode: String,
    #[serde(default)]
    pub transport: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub config_snapshot: Option<SessionConfigSnapshot>,
    #[serde(default)]
    pub roles: Vec<String>,
    #[serde(default)]
    pub processes: Vec<SessionProcessEntry>,
    #[serde(default)]
    pub outcome: SessionOutcome,
    pub log_dir: PathBuf,
}

/// Cross-process unified timeline entry written as one JSON line in `<session_dir>/events.jsonl`.
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct SessionTimelineEvent {
    #[serde(alias = "tsMs")]
    pub ts_ms: u64,
    #[serde(alias = "relMs")]
    pub rel_ms: u64,
    pub role: String,
    pub kind: String,
    pub level: String,
    pub summary: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub detail: Option<serde_json::Value>,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
pub struct LatestSessionPointer {
    pub session_id: String,
    pub started_at_ms: u64,
    pub started_at_iso: String,
    pub git_commit: String,
    pub log_dir: PathBuf,
    pub metadata_path: PathBuf,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
pub struct SessionLogSummary {
    pub session_id: String,
    pub started_at_ms: u64,
    pub started_at_iso: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub ended_at_ms: Option<u64>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub ended_at_iso: Option<String>,
    pub git_commit: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub git_branch: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub git_dirty: Option<bool>,
    pub launcher_version: String,
    pub mode: String,
    #[serde(default)]
    pub transport: String,
    #[serde(default)]
    pub outcome: SessionOutcome,
    #[serde(default)]
    pub roles: Vec<String>,
    pub log_dir: PathBuf,
    /// Sorted `<role>.log` filenames present inside `log_dir`.
    pub log_files: Vec<String>,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
pub struct SessionRoleLogTail {
    pub session_id: String,
    pub git_commit: String,
    pub role: String,
    pub log_path: PathBuf,
    pub total_lines: usize,
    pub lines: Vec<String>,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct GitContext {
    pub commit: String,
    pub branch: Option<String>,
    pub dirty: Option<bool>,
}

#[derive(Debug, Clone, Default)]
pub struct SessionCreateOptions<'a> {
    pub mode: &'a str,
    pub transport: Option<&'a str>,
    pub roles: &'a [String],
    pub config_snapshot: Option<SessionConfigSnapshot>,
    pub repo_dir: Option<&'a Path>,
    pub git_commit_override: Option<&'a str>,
    pub git_branch_override: Option<&'a str>,
    pub git_dirty_override: Option<bool>,
    pub started_at_ms_override: Option<u64>,
}

/// Process summary extracted by the offline session analyzer.
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
pub struct AnalyzedProcessSummary {
    pub role: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub pid: Option<u32>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub log_file: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub exit_code: Option<i32>,
}

/// One categorized failure/diagnostic fingerprint discovered during pure offline analysis.
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
pub struct AnalysisFinding {
    /// `"error"` | `"warn"` | `"info"`
    pub severity: String,
    /// `"lua_error"` | `"process_crash"` | `"network"` | `"d137_authority"`
    pub category: String,
    /// Specific rule identifier (e.g. `"lua_stack_traceback"`, `"stale_tp_epoch"`, `"heartbeat_timeout"`).
    pub fingerprint: String,
    /// Originating role (`"authority"`, `"client"`, `"ai_client"`, `"agent_runner"`, `"artifact"`, `"launcher"`).
    pub role: String,
    /// Relative path inside the session directory (`"authority.log"`, `"artifacts/status.txt"`, `"events.jsonl"`, `"session.json"`).
    pub file: String,
    /// 1-based line number in `file` (`0` for metadata-level findings).
    pub line: usize,
    /// Optional event timestamp in ms (populated for `events.jsonl` findings).
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub ts_ms: Option<u64>,
    /// Concise contextual excerpt for human/AI triage.
    pub excerpt: String,
}

/// Complete pure-offline diagnostic analysis report for a per-session log bundle.
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
pub struct SessionAnalysisReport {
    pub session_id: String,
    pub session_dir: PathBuf,
    pub git_commit: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub git_branch: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub git_dirty: Option<bool>,
    pub launcher_version: String,
    pub mode: String,
    pub transport: String,
    pub outcome: String,
    pub started_at_ms: u64,
    pub started_at_iso: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub ended_at_ms: Option<u64>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub ended_at_iso: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub duration_ms: Option<u64>,
    pub processes: Vec<AnalyzedProcessSummary>,
    pub log_files: Vec<String>,
    pub artifact_files: Vec<String>,
    pub event_count: usize,
    pub category_counts: BTreeMap<String, usize>,
    pub severity_counts: BTreeMap<String, usize>,
    pub findings: Vec<AnalysisFinding>,
    pub summary: String,
}

#[derive(Debug, Clone, PartialEq, Eq)]
struct ParsedSessionDirName {
    timestamp: String,
    git_commit: String,
    seq: u32,
}

pub(crate) fn now_ms() -> u64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|d| d.as_millis() as u64)
        .unwrap_or(0)
}

/// Converts Unix epoch milliseconds to UTC civil components `(year, month, day, hour, minute, second, millis)`.
/// Uses Howard Hinnant's exact civil-from-days algorithm (zero external date crates).
fn utc_parts_from_epoch_ms(epoch_ms: u64) -> (i64, u32, u32, u32, u32, u32, u32) {
    let total_secs = epoch_ms / 1000;
    let millis = (epoch_ms % 1000) as u32;
    let days = (total_secs / 86_400) as i64;
    let secs_of_day = (total_secs % 86_400) as u32;

    let hour = secs_of_day / 3600;
    let minute = (secs_of_day % 3600) / 60;
    let second = secs_of_day % 60;

    let z = days + 719_468;
    let era = if z >= 0 { z } else { z - 146_096 } / 146_097;
    let doe = (z - era * 146_097) as u64;
    let yoe = (doe - doe / 1460 + doe / 36524 - doe / 146_096) / 365;
    let y = (yoe as i64) + era * 400;
    let doy = doe - (365 * yoe + yoe / 4 - yoe / 100);
    let mp = (5 * doy + 2) / 153;
    let d = (doy - (153 * mp + 2) / 5 + 1) as u32;
    let m = if mp < 10 { mp + 3 } else { mp - 9 } as u32;
    let year = if m <= 2 { y + 1 } else { y };

    (year, m, d, hour, minute, second, millis)
}

/// Formats epoch milliseconds into a deterministic sortable UTC stamp `YYYYMMDD-HHMMSS`.
pub fn format_utc_compact_stamp(epoch_ms: u64) -> String {
    let (year, month, day, hour, minute, second, _) = utc_parts_from_epoch_ms(epoch_ms);
    format!("{year:04}{month:02}{day:02}-{hour:02}{minute:02}{second:02}")
}

/// Formats epoch milliseconds into UTC ISO-8601 (`YYYY-MM-DDTHH:MM:SS.mmmZ`).
pub fn format_utc_iso(epoch_ms: u64) -> String {
    let (year, month, day, hour, minute, second, millis) = utc_parts_from_epoch_ms(epoch_ms);
    format!("{year:04}-{month:02}-{day:02}T{hour:02}:{minute:02}:{second:02}.{millis:03}Z")
}

/// Keeps only safe ASCII alphanumeric characters for `<shortCommit>` directory naming.
pub fn sanitize_commit_tag(raw: &str) -> Option<String> {
    let cleaned: String = raw
        .trim()
        .chars()
        .filter(|c| c.is_ascii_alphanumeric())
        .take(MAX_COMMIT_TAG_LEN)
        .collect();
    if cleaned.is_empty() {
        None
    } else {
        Some(cleaned)
    }
}

fn sanitize_branch_name(raw: &str) -> Option<String> {
    let cleaned: String = raw
        .trim()
        .chars()
        .filter(|c| !c.is_control() && !c.is_whitespace())
        .take(128)
        .collect();
    if cleaned.is_empty() {
        None
    } else {
        Some(cleaned)
    }
}

fn run_git_in_dir(dir: &Path, args: &[&str]) -> Option<String> {
    if !dir.is_dir() {
        return None;
    }
    let mut cmd = Command::new("git");
    cmd.args(args)
        .current_dir(dir)
        .stdin(Stdio::null())
        .stderr(Stdio::null());
    #[cfg(target_os = "windows")]
    {
        use std::os::windows::process::CommandExt;
        const CREATE_NO_WINDOW: u32 = 0x0800_0000;
        cmd.creation_flags(CREATE_NO_WINDOW);
    }
    let output = cmd.output().ok()?;
    if !output.status.success() {
        return None;
    }
    Some(String::from_utf8_lossy(&output.stdout).into_owned())
}

fn probe_git_info_in_dir(dir: &Path) -> Option<GitContext> {
    let commit = run_git_in_dir(dir, &["rev-parse", "--short", "HEAD"])
        .and_then(|s| sanitize_commit_tag(&s))?;
    let branch = run_git_in_dir(dir, &["rev-parse", "--abbrev-ref", "HEAD"])
        .and_then(|s| sanitize_branch_name(&s));
    let dirty = run_git_in_dir(dir, &["status", "--porcelain"]).map(|s| !s.trim().is_empty());
    Some(GitContext {
        commit,
        branch,
        dirty,
    })
}

/// Detects the current git commit, branch, and working-tree dirty state:
/// 1. Runtime `git` probe in `repo_dir` (if provided) or current working directory;
/// 2. Compile-time `H2T_BUILD_GIT_*` fallback captured by `build.rs`;
/// 3. `("nogit", None, None)`.
pub fn detect_git_info(repo_dir: Option<&Path>) -> GitContext {
    if let Some(dir) = repo_dir {
        if let Some(info) = probe_git_info_in_dir(dir) {
            return info;
        }
    }
    if let Ok(cwd) = std::env::current_dir() {
        if let Some(info) = probe_git_info_in_dir(&cwd) {
            return info;
        }
    }
    let build_commit = option_env!("H2T_BUILD_GIT_COMMIT")
        .and_then(sanitize_commit_tag)
        .filter(|s| !s.eq_ignore_ascii_case(FALLBACK_GIT_COMMIT))
        .unwrap_or_else(|| FALLBACK_GIT_COMMIT.to_string());
    let build_branch = option_env!("H2T_BUILD_GIT_BRANCH").and_then(sanitize_branch_name);
    let build_dirty = option_env!("H2T_BUILD_GIT_DIRTY").and_then(|raw| match raw {
        "true" => Some(true),
        "false" => Some(false),
        _ => None,
    });
    GitContext {
        commit: build_commit,
        branch: build_branch,
        dirty: build_dirty,
    }
}

/// Detects the current short git commit hash (`detect_git_info(repo_dir).commit`).
pub fn detect_git_commit(repo_dir: Option<&Path>) -> String {
    detect_git_info(repo_dir).commit
}

/// Parses and validates a session directory name of the form `<YYYYMMDD-HHMMSS>_<shortCommit>[_<seq>]`.
fn parse_session_dir_name(name: &str) -> Option<ParsedSessionDirName> {
    if name.contains('/') || name.contains('\\') || name.contains("..") {
        return None;
    }
    let bytes = name.as_bytes();
    if bytes.len() < 17 {
        return None;
    }
    if !bytes[0..8].iter().all(|b| b.is_ascii_digit())
        || bytes[8] != b'-'
        || !bytes[9..15].iter().all(|b| b.is_ascii_digit())
        || bytes[15] != b'_'
    {
        return None;
    }
    let timestamp = &name[0..15];
    let rest = &name[16..];
    let parts: Vec<&str> = rest.split('_').collect();
    let (commit_str, seq) = match parts.as_slice() {
        [commit] => (*commit, 0u32),
        [commit, seq_str] => {
            if seq_str.is_empty()
                || seq_str.len() > 6
                || !seq_str.bytes().all(|b| b.is_ascii_digit())
            {
                return None;
            }
            let parsed_seq: u32 = seq_str.parse().ok()?;
            (*commit, parsed_seq)
        }
        _ => return None,
    };

    if commit_str.is_empty()
        || commit_str.len() > 40
        || !commit_str.bytes().all(|b| b.is_ascii_alphanumeric())
    {
        return None;
    }

    Some(ParsedSessionDirName {
        timestamp: timestamp.to_string(),
        git_commit: commit_str.to_string(),
        seq,
    })
}

/// Validates a user-supplied session id (rejects path traversal and invalid characters).
pub fn validate_session_id(session_id: &str) -> H2tResult<String> {
    let trimmed = session_id.trim();
    if trimmed.is_empty()
        || trimmed.contains('/')
        || trimmed.contains('\\')
        || trimmed.contains("..")
    {
        return Err(H2tError::security(
            "invalid_session_id",
            format!("refusing unsafe session id {session_id:?}"),
        ));
    }
    if parse_session_dir_name(trimmed).is_none() {
        return Err(H2tError::validation_field(
            "invalid_session_id",
            "session",
            format!(
                "session id {session_id:?} must match <YYYYMMDD-HHMMSS>_<commit>[_<seq>]"
            ),
        ));
    }
    Ok(trimmed.to_string())
}

/// Validates a role log name (accepts `authority` or `authority.log`, rejects traversal).
pub fn validate_role_name(role: &str) -> H2tResult<String> {
    let trimmed = role.trim();
    let stem = trimmed.strip_suffix(".log").unwrap_or(trimmed);
    if stem.is_empty()
        || stem.len() > MAX_ROLE_NAME_LEN
        || stem.contains('/')
        || stem.contains('\\')
        || stem.contains("..")
    {
        return Err(H2tError::security(
            "invalid_role_name",
            format!("refusing unsafe role name {role:?}"),
        ));
    }
    if !stem
        .bytes()
        .all(|b| b.is_ascii_alphanumeric() || b == b'_' || b == b'-')
    {
        return Err(H2tError::validation_field(
            "invalid_role_name",
            "role",
            format!("role {role:?} must be 1..={MAX_ROLE_NAME_LEN} ASCII [A-Za-z0-9_-]"),
        ));
    }
    Ok(stem.to_string())
}

/// Returns `<config_dir>/runtime/logs` after enforcing `ensure_not_saved_games`.
pub fn logs_root_dir(config_dir: &Path) -> H2tResult<PathBuf> {
    ensure_not_saved_games(config_dir)?;
    let logs_root = config_dir.join("runtime").join("logs");
    ensure_not_saved_games(&logs_root)?;
    Ok(logs_root)
}

/// Returns `<config_dir>/runtime/logs/sessions` after enforcing `ensure_not_saved_games`.
pub fn sessions_root_dir(config_dir: &Path) -> H2tResult<PathBuf> {
    let logs_root = logs_root_dir(config_dir)?;
    let sessions_root = logs_root.join(SESSIONS_SUBDIR);
    ensure_not_saved_games(&sessions_root)?;
    Ok(sessions_root)
}

/// Returns `<config_dir>/runtime/logs/latest_session.json` after enforcing `ensure_not_saved_games`.
pub fn latest_session_file_path(config_dir: &Path) -> H2tResult<PathBuf> {
    let logs_root = logs_root_dir(config_dir)?;
    let path = logs_root.join(LATEST_SESSION_FILE_NAME);
    ensure_not_saved_games(&path)?;
    Ok(path)
}

fn atomic_temp_path(path: &Path) -> PathBuf {
    let seq = ATOMIC_TMP_SEQ.fetch_add(1, Ordering::Relaxed);
    let pid = std::process::id();
    let base = path
        .file_name()
        .and_then(|n| n.to_str())
        .unwrap_or("session.json");
    let tmp_name = format!(".{base}.{pid}.{seq}.tmp");
    match path.parent() {
        Some(parent) if !parent.as_os_str().is_empty() => parent.join(tmp_name),
        _ => PathBuf::from(tmp_name),
    }
}

#[cfg(windows)]
fn replace_file_atomic(src: &Path, dst: &Path) -> std::io::Result<()> {
    use std::os::windows::ffi::OsStrExt;

    const MOVEFILE_REPLACE_EXISTING: u32 = 0x1;
    const MOVEFILE_WRITE_THROUGH: u32 = 0x8;
    const ERROR_ACCESS_DENIED: i32 = 5;
    const ERROR_SHARING_VIOLATION: i32 = 32;
    const MAX_ATTEMPTS: u32 = 8;

    #[link(name = "kernel32")]
    extern "system" {
        fn MoveFileExW(
            lp_existing_file_name: *const u16,
            lp_new_file_name: *const u16,
            dw_flags: u32,
        ) -> i32;
    }

    let src_wide: Vec<u16> = src
        .as_os_str()
        .encode_wide()
        .chain(std::iter::once(0))
        .collect();
    let dst_wide: Vec<u16> = dst
        .as_os_str()
        .encode_wide()
        .chain(std::iter::once(0))
        .collect();

    for attempt in 0..MAX_ATTEMPTS {
        // SAFETY: `src_wide` and `dst_wide` are valid null-terminated UTF-16 buffers
        // alive for the full duration of the FFI call.
        let ok = unsafe {
            MoveFileExW(
                src_wide.as_ptr(),
                dst_wide.as_ptr(),
                MOVEFILE_REPLACE_EXISTING | MOVEFILE_WRITE_THROUGH,
            )
        };
        if ok != 0 {
            return Ok(());
        }
        let err = std::io::Error::last_os_error();
        let is_transient = matches!(
            err.raw_os_error(),
            Some(ERROR_SHARING_VIOLATION) | Some(ERROR_ACCESS_DENIED)
        );
        if is_transient && attempt + 1 < MAX_ATTEMPTS {
            std::thread::sleep(std::time::Duration::from_millis(2));
            continue;
        }
        return Err(err);
    }
    unreachable!("MoveFileExW retry loop always returns on final attempt")
}

#[cfg(not(windows))]
fn replace_file_atomic(src: &Path, dst: &Path) -> std::io::Result<()> {
    fs::rename(src, dst)
}

fn write_json_atomic<T: Serialize>(path: &Path, value: &T) -> H2tResult<()> {
    ensure_not_saved_games(path)?;
    if let Some(parent) = path.parent() {
        ensure_not_saved_games(parent)?;
        fs::create_dir_all(parent)?;
    }
    let tmp = atomic_temp_path(path);
    ensure_not_saved_games(&tmp)?;
    let mut body = serde_json::to_string_pretty(value)
        .map_err(|e| H2tError::Config(format!("failed serializing {}: {e}", path.display())))?;
    body.push('\n');

    let write_res: std::io::Result<()> = (|| {
        let mut file = OpenOptions::new()
            .write(true)
            .create_new(true)
            .open(&tmp)?;
        file.write_all(body.as_bytes())?;
        file.sync_all()?;
        Ok(())
    })();
    if let Err(err) = write_res {
        let _ = fs::remove_file(&tmp);
        return Err(err.into());
    }

    if let Err(err) = replace_file_atomic(&tmp, path) {
        let _ = fs::remove_file(&tmp);
        return Err(err.into());
    }
    Ok(())
}

fn append_event_unlocked(
    session_dir: &Path,
    started_at_ms: u64,
    ts_ms: u64,
    role: &str,
    kind: &str,
    level: &str,
    summary: &str,
    detail: Option<serde_json::Value>,
) -> H2tResult<SessionTimelineEvent> {
    ensure_not_saved_games(session_dir)?;
    let events_path = session_dir.join(SESSION_EVENTS_FILE_NAME);
    ensure_not_saved_games(&events_path)?;
    let event = SessionTimelineEvent {
        ts_ms,
        rel_ms: ts_ms.saturating_sub(started_at_ms),
        role: role.to_string(),
        kind: kind.to_string(),
        level: level.to_string(),
        summary: summary.to_string(),
        detail,
    };
    let line = serde_json::to_string(&event)
        .map_err(|e| H2tError::Config(format!("failed serializing session event: {e}")))?;
    let mut file = OpenOptions::new()
        .create(true)
        .append(true)
        .open(&events_path)?;
    writeln!(file, "{line}")?;
    Ok(event)
}

/// Appends one structured timeline event to `<session_dir>/events.jsonl`.
pub fn append_session_event(
    session_dir: &Path,
    role: &str,
    kind: &str,
    level: &str,
    summary: &str,
    detail: Option<serde_json::Value>,
) -> H2tResult<SessionTimelineEvent> {
    ensure_not_saved_games(session_dir)?;
    let _guard = SESSION_LOG_LOCK.lock().unwrap_or_else(|e| e.into_inner());
    let started_at_ms = fs::read_to_string(session_dir.join(SESSION_META_FILE_NAME))
        .ok()
        .and_then(|raw| serde_json::from_str::<SessionLogMetadata>(&raw).ok())
        .map(|m| m.started_at_ms)
        .unwrap_or(0);
    let ts_ms = now_ms();
    append_event_unlocked(
        session_dir,
        started_at_ms,
        ts_ms,
        role,
        kind,
        level,
        summary,
        detail,
    )
}

/// Reads all valid timeline events from `<session_dir>/events.jsonl`.
pub fn read_session_events(session_dir: &Path) -> H2tResult<Vec<SessionTimelineEvent>> {
    ensure_not_saved_games(session_dir)?;
    let events_path = session_dir.join(SESSION_EVENTS_FILE_NAME);
    ensure_not_saved_games(&events_path)?;
    if !events_path.is_file() {
        return Ok(Vec::new());
    }
    let file = File::open(&events_path)?;
    let reader = BufReader::new(file);
    let mut events = Vec::new();
    for line in reader.lines() {
        let Ok(raw) = line else { continue };
        let trimmed = raw.trim();
        if trimmed.is_empty() {
            continue;
        }
        if let Ok(ev) = serde_json::from_str::<SessionTimelineEvent>(trimmed) {
            events.push(ev);
        }
    }
    Ok(events)
}

/// Scans direct child valid session directories under `sessions_root`, sorted oldest-first
/// by `(timestamp, seq, dir_name)`. Ignores symlinks and non-session entries.
fn scan_valid_session_dirs_oldest_first(
    sessions_root: &Path,
) -> H2tResult<Vec<(ParsedSessionDirName, String, PathBuf)>> {
    if !sessions_root.is_dir() {
        return Ok(Vec::new());
    }
    let mut found = Vec::new();
    for entry in fs::read_dir(sessions_root)? {
        let entry = entry?;
        let path = entry.path();
        let Ok(meta) = fs::symlink_metadata(&path) else {
            continue;
        };
        if meta.file_type().is_symlink() || !meta.is_dir() {
            continue;
        }
        let name = entry.file_name().to_string_lossy().to_string();
        if let Some(parsed) = parse_session_dir_name(&name) {
            found.push((parsed, name, path));
        }
    }
    found.sort_by(|a, b| {
        a.0.timestamp
            .cmp(&b.0.timestamp)
            .then_with(|| a.0.seq.cmp(&b.0.seq))
            .then_with(|| a.1.cmp(&b.1))
    });
    Ok(found)
}

fn verify_contained_in_sessions_root(sessions_root: &Path, candidate: &Path) -> H2tResult<()> {
    ensure_not_saved_games(sessions_root)?;
    ensure_not_saved_games(candidate)?;
    if candidate.parent() != Some(sessions_root) {
        return Err(H2tError::security(
            "session_dir_outside_root",
            format!(
                "refusing session directory outside sessions root: {}",
                candidate.display()
            ),
        ));
    }
    let canon_root = fs::canonicalize(sessions_root)?;
    let canon_cand = fs::canonicalize(candidate)?;
    if !canon_cand.starts_with(&canon_root) || canon_cand == canon_root {
        return Err(H2tError::security(
            "session_dir_traversal",
            format!(
                "refusing path traversal outside {}: {}",
                canon_root.display(),
                canon_cand.display()
            ),
        ));
    }
    Ok(())
}

fn prune_sessions_unlocked(sessions_root: &Path, max_session_logs: usize) -> H2tResult<usize> {
    let keep = clamp_max_session_logs(max_session_logs);
    let dirs = scan_valid_session_dirs_oldest_first(sessions_root)?;
    if dirs.len() <= keep {
        return Ok(0);
    }
    let to_remove = dirs.len() - keep;
    let mut removed = 0usize;
    for (_, _, path) in dirs.into_iter().take(to_remove) {
        verify_contained_in_sessions_root(sessions_root, &path)?;
        fs::remove_dir_all(&path)?;
        removed += 1;
    }
    Ok(removed)
}

fn allocate_unique_session_id_unlocked(
    sessions_root: &Path,
    stamp: &str,
    commit: &str,
) -> H2tResult<String> {
    let existing = scan_valid_session_dirs_oldest_first(sessions_root)?;
    let mut max_seq_for_stamp: Option<u32> = None;
    for (parsed, _, _) in &existing {
        if parsed.timestamp == stamp {
            max_seq_for_stamp = Some(
                max_seq_for_stamp
                    .map(|cur| cur.max(parsed.seq))
                    .unwrap_or(parsed.seq),
            );
        }
    }

    let mut next_seq = match max_seq_for_stamp {
        None => 0u32,
        Some(prev) => prev.saturating_add(1),
    };

    loop {
        let candidate_id = if next_seq == 0 {
            format!("{stamp}_{commit}")
        } else {
            format!("{stamp}_{commit}_{next_seq:02}")
        };
        let candidate_path = sessions_root.join(&candidate_id);
        if !candidate_path.exists() {
            return Ok(candidate_id);
        }
        next_seq = next_seq.saturating_add(1);
    }
}

fn default_transport_for_mode(mode: &str) -> String {
    match mode.trim().to_ascii_lowercase().as_str() {
        "steam" => "steam".to_string(),
        "lan" | "cloud" | "tcp" => "tcp".to_string(),
        other if !other.is_empty() => other.to_string(),
        _ => "unknown".to_string(),
    }
}

/// Creates a new per-session commit-tagged log directory under `<config_dir>/runtime/logs/sessions/`,
/// writes `session.json`, `events.jsonl` (`session_start`), and `<config_dir>/runtime/logs/latest_session.json`,
/// and prunes oldest sessions beyond `max_session_logs.max(1)`.
pub fn create_session_dir(
    config_dir: &Path,
    max_session_logs: usize,
    opts: &SessionCreateOptions<'_>,
) -> H2tResult<SessionLogMetadata> {
    let logs_root = logs_root_dir(config_dir)?;
    create_session_dir_in_logs_root(&logs_root, max_session_logs, opts)
}

/// Core implementation of `create_session_dir` operating directly on an arbitrary `logs_root`
/// (e.g. `<config_dir>/runtime/logs` in production or `<work_dir>/logs` in tests/custom work dirs).
pub fn create_session_dir_in_logs_root(
    logs_root: &Path,
    max_session_logs: usize,
    opts: &SessionCreateOptions<'_>,
) -> H2tResult<SessionLogMetadata> {
    ensure_not_saved_games(logs_root)?;
    let sessions_root = logs_root.join(SESSIONS_SUBDIR);
    ensure_not_saved_games(&sessions_root)?;

    let started_at_ms = opts.started_at_ms_override.unwrap_or_else(now_ms);
    let stamp = format_utc_compact_stamp(started_at_ms);
    let started_at_iso = format_utc_iso(started_at_ms);

    let need_probe = opts.git_commit_override.is_none()
        || opts.git_branch_override.is_none()
        || opts.git_dirty_override.is_none();
    let probed = if need_probe {
        Some(detect_git_info(opts.repo_dir))
    } else {
        None
    };

    let git_commit = opts
        .git_commit_override
        .and_then(sanitize_commit_tag)
        .or_else(|| probed.as_ref().map(|p| p.commit.clone()))
        .unwrap_or_else(|| FALLBACK_GIT_COMMIT.to_string());
    let git_branch = opts
        .git_branch_override
        .and_then(sanitize_branch_name)
        .or_else(|| probed.as_ref().and_then(|p| p.branch.clone()));
    let git_dirty = opts
        .git_dirty_override
        .or_else(|| probed.as_ref().and_then(|p| p.dirty));

    let mode = if opts.mode.trim().is_empty() {
        "unknown".to_string()
    } else {
        opts.mode.trim().to_string()
    };
    let transport = opts
        .transport
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .map(ToString::to_string)
        .unwrap_or_else(|| default_transport_for_mode(&mode));

    let mut roles = Vec::new();
    for r in opts.roles {
        let trimmed = r.trim();
        if !trimmed.is_empty() && !roles.iter().any(|existing: &String| existing == trimmed) {
            roles.push(trimmed.to_string());
        }
    }

    let _guard = SESSION_LOG_LOCK.lock().unwrap_or_else(|e| e.into_inner());
    fs::create_dir_all(&sessions_root)?;

    let session_id = allocate_unique_session_id_unlocked(&sessions_root, &stamp, &git_commit)?;
    let session_dir = sessions_root.join(&session_id);
    ensure_not_saved_games(&session_dir)?;
    fs::create_dir_all(&session_dir)?;

    let meta = SessionLogMetadata {
        session_id: session_id.clone(),
        started_at_ms,
        started_at_iso: started_at_iso.clone(),
        ended_at_ms: None,
        ended_at_iso: None,
        git_commit: git_commit.clone(),
        git_branch: git_branch.clone(),
        git_dirty,
        launcher_version: LAUNCHER_VERSION.to_string(),
        mode: mode.clone(),
        transport: transport.clone(),
        config_snapshot: opts.config_snapshot.clone(),
        roles: roles.clone(),
        processes: Vec::new(),
        outcome: SessionOutcome::Running,
        log_dir: session_dir.clone(),
    };

    let meta_path = session_dir.join(SESSION_META_FILE_NAME);
    write_json_atomic(&meta_path, &meta)?;

    append_event_unlocked(
        &session_dir,
        started_at_ms,
        started_at_ms,
        "launcher",
        "session_start",
        "info",
        &format!("Session {session_id} started (mode={mode}, transport={transport}, commit={git_commit})"),
        Some(serde_json::json!({
            "sessionId": session_id,
            "mode": mode,
            "transport": transport,
            "gitCommit": git_commit,
            "gitBranch": git_branch,
            "gitDirty": git_dirty,
            "roles": roles,
        })),
    )?;

    let latest = LatestSessionPointer {
        session_id: meta.session_id.clone(),
        started_at_ms,
        started_at_iso,
        git_commit: meta.git_commit.clone(),
        log_dir: session_dir,
        metadata_path: meta_path,
    };
    let latest_path = logs_root.join(LATEST_SESSION_FILE_NAME);
    write_json_atomic(&latest_path, &latest)?;

    // Prune oldest sessions after creating & persisting the newest session.
    prune_sessions_unlocked(&sessions_root, max_session_logs)?;

    Ok(meta)
}

fn read_meta_unlocked(session_dir: &Path) -> H2tResult<SessionLogMetadata> {
    let meta_path = session_dir.join(SESSION_META_FILE_NAME);
    let raw = fs::read_to_string(&meta_path)?;
    serde_json::from_str(&raw).map_err(|e| {
        H2tError::Config(format!(
            "failed parsing session metadata {}: {e}",
            meta_path.display()
        ))
    })
}

/// Appends any new launched roles (e.g. from Stage-2 `RunningSession::append_specs`) to `session.json`.
pub fn update_session_roles(
    session_dir: &Path,
    extra_roles: &[String],
) -> H2tResult<SessionLogMetadata> {
    ensure_not_saved_games(session_dir)?;
    let _guard = SESSION_LOG_LOCK.lock().unwrap_or_else(|e| e.into_inner());
    let mut meta = read_meta_unlocked(session_dir)?;
    for role in extra_roles {
        let trimmed = role.trim();
        if !trimmed.is_empty() && !meta.roles.iter().any(|r| r == trimmed) {
            meta.roles.push(trimmed.to_string());
        }
    }
    write_json_atomic(&session_dir.join(SESSION_META_FILE_NAME), &meta)?;
    Ok(meta)
}

/// Records a spawned child process into `session.json` (`processes` + `roles`) and appends
/// a `process_spawn` event to `events.jsonl`.
pub fn record_session_process_spawn(
    session_dir: &Path,
    entry: SessionProcessEntry,
) -> H2tResult<SessionLogMetadata> {
    ensure_not_saved_games(session_dir)?;
    let _guard = SESSION_LOG_LOCK.lock().unwrap_or_else(|e| e.into_inner());
    let mut meta = read_meta_unlocked(session_dir)?;
    if !meta.roles.iter().any(|r| r == &entry.role) {
        meta.roles.push(entry.role.clone());
    }
    let ts_ms = entry.started_at_ms.unwrap_or_else(now_ms);
    let role = entry.role.clone();
    let pid = entry.pid;
    let log_file = entry.log_file.clone();
    let label = entry.label.clone();
    meta.processes.push(entry);
    write_json_atomic(&session_dir.join(SESSION_META_FILE_NAME), &meta)?;
    append_event_unlocked(
        session_dir,
        meta.started_at_ms,
        ts_ms,
        &role,
        "process_spawn",
        "info",
        &format!("Spawned {role} (pid={pid}, log={log_file})"),
        Some(serde_json::json!({
            "pid": pid,
            "logFile": log_file,
            "label": label,
        })),
    )?;
    Ok(meta)
}

/// Records a child process exit (clean exit or abnormal crash) in `session.json` and `events.jsonl`.
pub fn record_session_process_exit(
    session_dir: &Path,
    role: &str,
    pid: u32,
    exit_code: Option<i32>,
    is_crash: bool,
) -> H2tResult<SessionLogMetadata> {
    ensure_not_saved_games(session_dir)?;
    let _guard = SESSION_LOG_LOCK.lock().unwrap_or_else(|e| e.into_inner());
    let mut meta = read_meta_unlocked(session_dir)?;
    let ts_ms = now_ms();
    if let Some(proc_entry) = meta
        .processes
        .iter_mut()
        .rev()
        .find(|p| p.pid == pid && p.role == role)
    {
        proc_entry.exit_code = exit_code;
        proc_entry.exited_at_ms = Some(ts_ms);
    } else {
        meta.processes.push(SessionProcessEntry {
            role: role.to_string(),
            label: None,
            pid,
            log_file: format!("{role}.log"),
            started_at_ms: None,
            exited_at_ms: Some(ts_ms),
            exit_code,
        });
    }
    if is_crash && meta.outcome == SessionOutcome::Running {
        meta.outcome = SessionOutcome::ProcessCrashed;
    }
    write_json_atomic(&session_dir.join(SESSION_META_FILE_NAME), &meta)?;

    let (kind, level, summary) = if is_crash {
        (
            "process_crash",
            "error",
            format!("Process {role} (pid={pid}) exited abnormally (exitCode={exit_code:?})"),
        )
    } else {
        (
            "process_exit",
            "info",
            format!("Process {role} (pid={pid}) exited (exitCode={exit_code:?})"),
        )
    };
    append_event_unlocked(
        session_dir,
        meta.started_at_ms,
        ts_ms,
        role,
        kind,
        level,
        &summary,
        Some(serde_json::json!({
            "pid": pid,
            "exitCode": exit_code,
        })),
    )?;
    Ok(meta)
}

/// Finalizes a session (`endedAtMs`, `endedAtIso`, `outcome`) in `session.json` and emits
/// `session_stop` (or `startup_failed`) in `events.jsonl`.
pub fn finalize_session_metadata(
    session_dir: &Path,
    outcome: SessionOutcome,
    frozen_artifacts: &[String],
    note: Option<&str>,
) -> H2tResult<SessionLogMetadata> {
    ensure_not_saved_games(session_dir)?;
    let _guard = SESSION_LOG_LOCK.lock().unwrap_or_else(|e| e.into_inner());
    let mut meta = read_meta_unlocked(session_dir)?;
    let ended_at_ms = now_ms();
    meta.ended_at_ms = Some(ended_at_ms);
    meta.ended_at_iso = Some(format_utc_iso(ended_at_ms));
    meta.outcome = outcome;
    write_json_atomic(&session_dir.join(SESSION_META_FILE_NAME), &meta)?;

    let (kind, level) = match outcome {
        SessionOutcome::StartupFailed => ("startup_failed", "error"),
        SessionOutcome::ProcessCrashed => ("session_stop", "warn"),
        SessionOutcome::CleanStop | SessionOutcome::Running => ("session_stop", "info"),
    };
    let summary = match note {
        Some(n) if !n.trim().is_empty() => {
            format!("Session finalized (outcome={}): {}", outcome.as_str(), n.trim())
        }
        _ => format!(
            "Session finalized (outcome={}, frozenArtifacts={})",
            outcome.as_str(),
            frozen_artifacts.len()
        ),
    };
    append_event_unlocked(
        session_dir,
        meta.started_at_ms,
        ended_at_ms,
        "launcher",
        kind,
        level,
        &summary,
        Some(serde_json::json!({
            "outcome": outcome.as_str(),
            "endedAtMs": ended_at_ms,
            "frozenArtifacts": frozen_artifacts,
            "note": note,
        })),
    )?;
    Ok(meta)
}

fn is_snapshot_artifact_file_name(name: &str) -> bool {
    let lower = name.to_ascii_lowercase();
    matches!(
        lower.as_str(),
        "status.txt"
            | "room_status.txt"
            | "room-status.txt"
            | "adjudicate.txt"
            | "net_status.txt"
            | "net-status.txt"
            | "debug_status.txt"
            | "debug-status.txt"
            | "state.txt"
            | "status.json"
            | "player-observe.json"
            | "player-thought.txt"
            | "logoutput.log"
    ) || lower.ends_with(".status.txt")
        || lower.ends_with("-status.txt")
        || (lower.starts_with("status-") && lower.ends_with(".txt"))
}

fn sanitize_artifact_tag(tag: &str) -> String {
    tag.trim()
        .chars()
        .map(|c| {
            if c.is_ascii_alphanumeric() || c == '-' || c == '_' {
                c
            } else {
                '_'
            }
        })
        .take(32)
        .collect()
}

/// Copies read-only diagnostic text/JSON status snapshots (such as `status.txt`,
/// `player-observe.json`, `LogOutput.log`) from candidate runtime/control directories into
/// `<session_dir>/artifacts/` so subsequent launches never overwrite live evidence.
///
/// Every source and destination path is strictly checked with `ensure_not_saved_games`,
/// symlinks are skipped, and files larger than 4 MiB are skipped.
pub fn freeze_session_artifacts(
    session_dir: &Path,
    tagged_dirs: &[(String, PathBuf)],
) -> H2tResult<Vec<String>> {
    ensure_not_saved_games(session_dir)?;
    let artifacts_dir = session_dir.join(SESSION_ARTIFACTS_SUBDIR);
    ensure_not_saved_games(&artifacts_dir)?;

    let mut copied = Vec::new();
    let mut created_dir = false;

    for (tag, dir) in tagged_dirs {
        ensure_not_saved_games(dir)?;
        if !dir.is_dir() {
            continue;
        }
        let Ok(entries) = fs::read_dir(dir) else {
            continue;
        };
        let safe_tag = sanitize_artifact_tag(tag);
        for entry in entries.flatten() {
            let src = entry.path();
            if ensure_not_saved_games(&src).is_err() {
                continue;
            }
            let Ok(meta) = fs::symlink_metadata(&src) else {
                continue;
            };
            if meta.file_type().is_symlink() || !meta.is_file() || meta.len() > MAX_ARTIFACT_FILE_BYTES {
                continue;
            }
            let fname = entry.file_name().to_string_lossy().to_string();
            if !is_snapshot_artifact_file_name(&fname) {
                continue;
            }
            if !created_dir {
                fs::create_dir_all(&artifacts_dir)?;
                created_dir = true;
            }
            let dst_name = if safe_tag.is_empty() || safe_tag.eq_ignore_ascii_case("runtime") {
                fname
            } else {
                format!("{safe_tag}__{fname}")
            };
            let dst = artifacts_dir.join(&dst_name);
            ensure_not_saved_games(&dst)?;
            if fs::copy(&src, &dst).is_ok() && !copied.iter().any(|existing| existing == &dst_name) {
                copied.push(dst_name);
            }
        }
    }

    copied.sort();
    Ok(copied)
}

/// Reads `<config_dir>/runtime/logs/latest_session.json` if present.
pub fn read_latest_session_pointer(config_dir: &Path) -> H2tResult<Option<LatestSessionPointer>> {
    let logs_root = logs_root_dir(config_dir)?;
    read_latest_session_pointer_in_logs_root(&logs_root)
}

pub fn read_latest_session_pointer_in_logs_root(
    logs_root: &Path,
) -> H2tResult<Option<LatestSessionPointer>> {
    ensure_not_saved_games(logs_root)?;
    let path = logs_root.join(LATEST_SESSION_FILE_NAME);
    ensure_not_saved_games(&path)?;
    if !path.is_file() {
        return Ok(None);
    }
    let raw = fs::read_to_string(&path)?;
    let ptr: LatestSessionPointer = serde_json::from_str(&raw).map_err(|e| {
        H2tError::Config(format!(
            "failed parsing latest session pointer {}: {e}",
            path.display()
        ))
    })?;
    Ok(Some(ptr))
}

fn list_role_log_files(session_dir: &Path) -> Vec<String> {
    let mut files = Vec::new();
    if let Ok(entries) = fs::read_dir(session_dir) {
        for entry in entries.flatten() {
            let path = entry.path();
            if path.is_file() {
                let name = entry.file_name().to_string_lossy().to_string();
                if name.ends_with(".log") {
                    files.push(name);
                }
            }
        }
    }
    files.sort();
    files
}

fn list_artifact_files(session_dir: &Path) -> Vec<String> {
    let artifacts_dir = session_dir.join(SESSION_ARTIFACTS_SUBDIR);
    let mut files = Vec::new();
    if let Ok(entries) = fs::read_dir(&artifacts_dir) {
        for entry in entries.flatten() {
            let path = entry.path();
            if path.is_file() {
                let name = entry.file_name().to_string_lossy().to_string();
                files.push(name);
            }
        }
    }
    files.sort();
    files
}

fn load_session_summary(
    parsed: &ParsedSessionDirName,
    dir_name: &str,
    dir_path: &Path,
) -> SessionLogSummary {
    let log_files = list_role_log_files(dir_path);
    let meta_path = dir_path.join(SESSION_META_FILE_NAME);
    if let Ok(raw) = fs::read_to_string(&meta_path) {
        if let Ok(meta) = serde_json::from_str::<SessionLogMetadata>(&raw) {
            return SessionLogSummary {
                session_id: meta.session_id,
                started_at_ms: meta.started_at_ms,
                started_at_iso: meta.started_at_iso,
                ended_at_ms: meta.ended_at_ms,
                ended_at_iso: meta.ended_at_iso,
                git_commit: meta.git_commit,
                git_branch: meta.git_branch,
                git_dirty: meta.git_dirty,
                launcher_version: meta.launcher_version,
                mode: meta.mode,
                transport: meta.transport,
                outcome: meta.outcome,
                roles: meta.roles,
                log_dir: dir_path.to_path_buf(),
                log_files,
            };
        }
    }
    let roles = log_files
        .iter()
        .map(|f| f.strip_suffix(".log").unwrap_or(f).to_string())
        .collect();
    SessionLogSummary {
        session_id: dir_name.to_string(),
        started_at_ms: 0,
        started_at_iso: parsed.timestamp.clone(),
        ended_at_ms: None,
        ended_at_iso: None,
        git_commit: parsed.git_commit.clone(),
        git_branch: None,
        git_dirty: None,
        launcher_version: String::new(),
        mode: "unknown".to_string(),
        transport: "unknown".to_string(),
        outcome: SessionOutcome::Running,
        roles,
        log_dir: dir_path.to_path_buf(),
        log_files,
    }
}

/// Lists all retained session log directories under `<config_dir>/runtime/logs/sessions/`,
/// ordered newest-first.
pub fn list_session_logs(config_dir: &Path) -> H2tResult<Vec<SessionLogSummary>> {
    let logs_root = logs_root_dir(config_dir)?;
    list_session_logs_in_logs_root(&logs_root)
}

pub fn list_session_logs_in_logs_root(logs_root: &Path) -> H2tResult<Vec<SessionLogSummary>> {
    ensure_not_saved_games(logs_root)?;
    let sessions_root = logs_root.join(SESSIONS_SUBDIR);
    ensure_not_saved_games(&sessions_root)?;
    let _guard = SESSION_LOG_LOCK.lock().unwrap_or_else(|e| e.into_inner());
    let mut dirs = scan_valid_session_dirs_oldest_first(&sessions_root)?;
    dirs.reverse(); // Newest first
    Ok(dirs
        .into_iter()
        .map(|(parsed, name, path)| load_session_summary(&parsed, &name, &path))
        .collect())
}

fn resolve_session_dir_in_logs_root(
    logs_root: &Path,
    session_id_or_latest: &str,
) -> H2tResult<(String, PathBuf)> {
    ensure_not_saved_games(logs_root)?;
    let sessions_root = logs_root.join(SESSIONS_SUBDIR);
    ensure_not_saved_games(&sessions_root)?;

    let selector = session_id_or_latest.trim();
    if selector.eq_ignore_ascii_case("latest") {
        let mut resolved: Option<(String, PathBuf)> = None;
        if let Ok(Some(ptr)) = read_latest_session_pointer_in_logs_root(logs_root) {
            if let Ok(valid_id) = validate_session_id(&ptr.session_id) {
                let candidate = sessions_root.join(&valid_id);
                if candidate.is_dir()
                    && verify_contained_in_sessions_root(&sessions_root, &candidate).is_ok()
                {
                    resolved = Some((valid_id, candidate));
                }
            }
        }
        if resolved.is_none() {
            let summaries = list_session_logs_in_logs_root(logs_root)?;
            if let Some(first) = summaries.into_iter().next() {
                resolved = Some((first.session_id, first.log_dir));
            }
        }
        resolved.ok_or_else(|| {
            H2tError::not_found(
                "session_not_found",
                format!("no session logs found under {}", sessions_root.display()),
            )
        })
    } else {
        let valid_id = validate_session_id(selector)?;
        let candidate = sessions_root.join(&valid_id);
        if !candidate.is_dir() {
            return Err(H2tError::not_found(
                "session_not_found",
                format!(
                    "session {valid_id:?} was not found under {}",
                    sessions_root.display()
                ),
            ));
        }
        verify_contained_in_sessions_root(&sessions_root, &candidate)?;
        Ok((valid_id, candidate))
    }
}

fn read_lossy_lines(path: &Path) -> H2tResult<Vec<String>> {
    let file = File::open(path)?;
    let mut reader = BufReader::new(file);
    let mut all_lines = Vec::new();
    let mut buf = Vec::new();
    loop {
        buf.clear();
        let n = reader.read_until(b'\n', &mut buf)?;
        if n == 0 {
            break;
        }
        while matches!(buf.last(), Some(b'\n' | b'\r')) {
            buf.pop();
        }
        all_lines.push(String::from_utf8_lossy(&buf).into_owned());
    }
    Ok(all_lines)
}

/// Reads the tail (or full contents when `tail` is `None`) of `<role>.log` inside a specific
/// session (`session_id_or_latest` = `"latest"` or an exact `<YYYYMMDD-HHMMSS>_<commit>[_<seq>]`).
pub fn read_session_log_tail(
    config_dir: &Path,
    session_id_or_latest: &str,
    role: &str,
    tail: Option<usize>,
) -> H2tResult<SessionRoleLogTail> {
    let logs_root = logs_root_dir(config_dir)?;
    read_session_log_tail_in_logs_root(&logs_root, session_id_or_latest, role, tail)
}

pub fn read_session_log_tail_in_logs_root(
    logs_root: &Path,
    session_id_or_latest: &str,
    role: &str,
    tail: Option<usize>,
) -> H2tResult<SessionRoleLogTail> {
    let safe_role = validate_role_name(role)?;
    let (resolved_session_id, session_dir) =
        resolve_session_dir_in_logs_root(logs_root, session_id_or_latest)?;

    let log_path = session_dir.join(format!("{safe_role}.log"));
    ensure_not_saved_games(&log_path)?;
    if !log_path.is_file() {
        return Err(H2tError::not_found(
            "role_log_not_found",
            format!(
                "role log {safe_role}.log not found in session {resolved_session_id:?} ({})",
                log_path.display()
            ),
        ));
    }

    let mut all_lines = read_lossy_lines(&log_path)?;
    let total_lines = all_lines.len();
    let lines = match tail {
        Some(0) => Vec::new(),
        Some(n) if total_lines > n => all_lines.split_off(total_lines - n),
        _ => all_lines,
    };

    let git_commit = fs::read_to_string(session_dir.join(SESSION_META_FILE_NAME))
        .ok()
        .and_then(|raw| serde_json::from_str::<SessionLogMetadata>(&raw).ok())
        .map(|m| m.git_commit)
        .or_else(|| parse_session_dir_name(&resolved_session_id).map(|p| p.git_commit))
        .unwrap_or_else(|| FALLBACK_GIT_COMMIT.to_string());

    Ok(SessionRoleLogTail {
        session_id: resolved_session_id,
        git_commit,
        role: safe_role,
        log_path,
        total_lines,
        lines,
    })
}

// ============================================================================
// Pure Offline Diagnostic Analyzer (D137 W5-D)
// ============================================================================

fn truncate_excerpt(raw: &str) -> String {
    let trimmed = raw.trim();
    if trimmed.chars().count() <= MAX_EXCERPT_CHARS {
        return trimmed.to_string();
    }
    let mut out: String = trimmed.chars().take(MAX_EXCERPT_CHARS.saturating_sub(3)).collect();
    out.push_str("...");
    out
}

struct LineFingerprintHit {
    severity: &'static str,
    category: &'static str,
    fingerprint: &'static str,
    include_traceback_lines: bool,
}

fn match_line_fingerprints(line: &str) -> Vec<LineFingerprintHit> {
    let mut hits = Vec::new();
    let lower = line.to_ascii_lowercase();

    // 1. Lua runtime errors & C++/sol2 binding faults
    if lower.contains("stack traceback:") {
        hits.push(LineFingerprintHit {
            severity: "error",
            category: "lua_error",
            fingerprint: "lua_stack_traceback",
            include_traceback_lines: true,
        });
    }
    if lower.contains("attempt to ") {
        hits.push(LineFingerprintHit {
            severity: "error",
            category: "lua_error",
            fingerprint: "lua_attempt_error",
            include_traceback_lines: false,
        });
    }
    if lower.contains("optional has no value") {
        hits.push(LineFingerprintHit {
            severity: "error",
            category: "lua_error",
            fingerprint: "optional_has_no_value",
            include_traceback_lines: false,
        });
    }

    // 2. Process panic / fatal crash lines
    if lower.contains("panicked at")
        || (lower.contains("thread '") && lower.contains("panicked"))
        || lower.contains("segmentation fault")
        || lower.contains("access violation")
        || lower.contains("unhandled exception")
        || lower.contains("fatal error")
        || lower.contains("stack overflow")
    {
        hits.push(LineFingerprintHit {
            severity: "error",
            category: "process_crash",
            fingerprint: "process_panic",
            include_traceback_lines: false,
        });
    }

    // 3. Network anomalies
    if lower.contains("heartbeat-timeout") || lower.contains("heartbeat_timeout") {
        hits.push(LineFingerprintHit {
            severity: "error",
            category: "network",
            fingerprint: "heartbeat_timeout",
            include_traceback_lines: false,
        });
    }
    if lower.contains("invalid encoded message") {
        hits.push(LineFingerprintHit {
            severity: "error",
            category: "network",
            fingerprint: "invalid_encoded_message",
            include_traceback_lines: false,
        });
    }
    if lower.contains("snap_resync_req") {
        hits.push(LineFingerprintHit {
            severity: "warn",
            category: "network",
            fingerprint: "snap_resync_req",
            include_traceback_lines: false,
        });
    }
    if lower.contains("netclosed") {
        let benign_zero = lower.contains("netclosed=0")
            || lower.contains("netclosed: 0")
            || lower.contains("netclosed=false")
            || lower.contains("netclosed=nil");
        hits.push(LineFingerprintHit {
            severity: if benign_zero { "info" } else { "error" },
            category: "network",
            fingerprint: "net_closed",
            include_traceback_lines: false,
        });
    }
    if lower.contains("lane1")
        && (lower.contains("err")
            || lower.contains("fail")
            || lower.contains("drop")
            || lower.contains("stale")
            || lower.contains("reject")
            || lower.contains("truncat")
            || lower.contains("oversize")
            || lower.contains("resync")
            || lower.contains("timeout")
            || lower.contains("loss")
            || lower.contains("mismatch"))
    {
        let is_err = lower.contains("err") || lower.contains("fail") || lower.contains("reject");
        hits.push(LineFingerprintHit {
            severity: if is_err { "error" } else { "warn" },
            category: "network",
            fingerprint: "lane1_anomaly",
            include_traceback_lines: false,
        });
    }
    if !lower.contains("netclosed")
        && (lower.contains("connection closed")
            || lower.contains("peer closed")
            || lower.contains("socket closed")
            || lower.contains("stream closed")
            || lower.contains("transport closed")
            || lower.contains("reason=closed")
            || lower.contains("err=closed")
            || lower.contains("closed=true")
            || (lower.contains("closed")
                && (lower.contains("tcp")
                    || lower.contains("steam")
                    || lower.contains("sdr")
                    || lower.contains("peer")
                    || lower.contains("net:")
                    || lower.contains("net "))))
    {
        hits.push(LineFingerprintHit {
            severity: "warn",
            category: "network",
            fingerprint: "connection_closed",
            include_traceback_lines: false,
        });
    }

    // 4. D137 authority state machine anomalies & adjudicate status lines
    if lower.contains("stale_room_inst") {
        hits.push(LineFingerprintHit {
            severity: "warn",
            category: "d137_authority",
            fingerprint: "stale_room_inst",
            include_traceback_lines: false,
        });
    }
    if lower.contains("stale_tp_epoch") {
        hits.push(LineFingerprintHit {
            severity: "warn",
            category: "d137_authority",
            fingerprint: "stale_tp_epoch",
            include_traceback_lines: false,
        });
    }
    if lower.contains("stale_seat_gen") {
        hits.push(LineFingerprintHit {
            severity: "warn",
            category: "d137_authority",
            fingerprint: "stale_seat_gen",
            include_traceback_lines: false,
        });
    }
    if lower.contains("displacement_exceeded") {
        hits.push(LineFingerprintHit {
            severity: "warn",
            category: "d137_authority",
            fingerprint: "displacement_exceeded",
            include_traceback_lines: false,
        });
    }
    if lower.contains("unknown_proj") {
        hits.push(LineFingerprintHit {
            severity: "warn",
            category: "d137_authority",
            fingerprint: "unknown_proj",
            include_traceback_lines: false,
        });
    }
    if lower.contains("seat_blocked") {
        hits.push(LineFingerprintHit {
            severity: "warn",
            category: "d137_authority",
            fingerprint: "seat_blocked",
            include_traceback_lines: false,
        });
    }
    if lower.contains("adjudicate") {
        let has_problem = lower.contains("reject")
            || lower.contains("rebound")
            || lower.contains("err")
            || lower.contains("fail")
            || lower.contains("stale")
            || lower.contains("drop");
        let benign_zero_reject = lower.contains("reject=0")
            && !lower.contains("rebound=")
            && !lower.contains("err");
        hits.push(LineFingerprintHit {
            severity: if has_problem && !benign_zero_reject {
                "warn"
            } else {
                "info"
            },
            category: "d137_authority",
            fingerprint: "adjudicate_stat",
            include_traceback_lines: false,
        });
    }

    hits
}

fn scan_text_file_for_findings(
    path: &Path,
    role: &str,
    rel_file: &str,
    findings: &mut Vec<AnalysisFinding>,
    truncated: &mut bool,
) -> H2tResult<()> {
    let lines = read_lossy_lines(path)?;
    for (idx, line) in lines.iter().enumerate() {
        let hits = match_line_fingerprints(line);
        if hits.is_empty() {
            continue;
        }
        for hit in hits {
            if findings.len() >= MAX_ANALYSIS_FINDINGS {
                *truncated = true;
                return Ok(());
            }
            let excerpt = if hit.include_traceback_lines {
                let mut block = vec![line.trim_end().to_string()];
                for next in lines.iter().skip(idx + 1).take(4) {
                    if next.trim().is_empty() {
                        break;
                    }
                    if next.starts_with('\t')
                        || next.starts_with("  ")
                        || next.contains(".lua:")
                        || next.contains("[C]:")
                    {
                        block.push(next.trim_end().to_string());
                    } else {
                        break;
                    }
                }
                truncate_excerpt(&block.join("\n"))
            } else {
                truncate_excerpt(line)
            };
            findings.push(AnalysisFinding {
                severity: hit.severity.to_string(),
                category: hit.category.to_string(),
                fingerprint: hit.fingerprint.to_string(),
                role: role.to_string(),
                file: rel_file.to_string(),
                line: idx + 1,
                ts_ms: None,
                excerpt,
            });
        }
    }
    Ok(())
}

/// Pure offline diagnostic analyzer for a per-session log bundle resolved by `session_id_or_latest`
/// (`"latest"` or an exact `<YYYYMMDD-HHMMSS>_<commit>[_<seq>]`) under `<config_dir>/runtime/logs/sessions/`.
pub fn analyze_session(
    config_dir: &Path,
    session_id_or_latest: &str,
) -> H2tResult<SessionAnalysisReport> {
    let logs_root = logs_root_dir(config_dir)?;
    let (_, session_dir) = resolve_session_dir_in_logs_root(&logs_root, session_id_or_latest)?;
    analyze_session_dir(&session_dir)
}

/// Pure offline diagnostic analyzer operating directly on any standalone session directory
/// (including exported folders passed via `h2t logs --analyze --path <dir>`).
/// Requires zero network access and zero running game processes.
pub fn analyze_session_dir(session_dir: &Path) -> H2tResult<SessionAnalysisReport> {
    ensure_not_saved_games(session_dir)?;
    if !session_dir.is_dir() {
        return Err(H2tError::not_found(
            "session_dir_not_found",
            format!("session directory not found: {}", session_dir.display()),
        ));
    }

    let dir_name = session_dir
        .file_name()
        .map(|n| n.to_string_lossy().into_owned())
        .unwrap_or_else(|| "session".to_string());
    let parsed_dir = parse_session_dir_name(&dir_name);

    let meta_opt: Option<SessionLogMetadata> =
        fs::read_to_string(session_dir.join(SESSION_META_FILE_NAME))
            .ok()
            .and_then(|raw| serde_json::from_str::<SessionLogMetadata>(&raw).ok());

    let log_files = list_role_log_files(session_dir);
    let artifact_files = list_artifact_files(session_dir);
    let events = read_session_events(session_dir)?;
    let event_count = events.len();

    let mut findings: Vec<AnalysisFinding> = Vec::new();
    let mut truncated = false;

    // 1. Metadata & process exit code findings
    let mut processes = Vec::new();
    if let Some(meta) = &meta_opt {
        for p in &meta.processes {
            processes.push(AnalyzedProcessSummary {
                role: p.role.clone(),
                pid: Some(p.pid),
                log_file: Some(p.log_file.clone()),
                exit_code: p.exit_code,
            });
            if let Some(code) = p.exit_code {
                if code != 0 && findings.len() < MAX_ANALYSIS_FINDINGS {
                    findings.push(AnalysisFinding {
                        severity: "error".to_string(),
                        category: "process_crash".to_string(),
                        fingerprint: "nonzero_exit".to_string(),
                        role: p.role.clone(),
                        file: SESSION_META_FILE_NAME.to_string(),
                        line: 0,
                        ts_ms: p.exited_at_ms,
                        excerpt: format!(
                            "Process {} (pid={}) exited with non-zero code {}",
                            p.role, p.pid, code
                        ),
                    });
                }
            }
        }
    } else {
        for lf in &log_files {
            let role = lf.strip_suffix(".log").unwrap_or(lf).to_string();
            processes.push(AnalyzedProcessSummary {
                role,
                pid: None,
                log_file: Some(lf.clone()),
                exit_code: None,
            });
        }
    }

    // 2. Timeline event anomalies from events.jsonl
    for (idx, ev) in events.iter().enumerate() {
        if matches!(ev.kind.as_str(), "process_crash" | "startup_failed")
            || ev.level.eq_ignore_ascii_case("error")
        {
            if findings.len() >= MAX_ANALYSIS_FINDINGS {
                truncated = true;
                break;
            }
            findings.push(AnalysisFinding {
                severity: "error".to_string(),
                category: "process_crash".to_string(),
                fingerprint: ev.kind.clone(),
                role: ev.role.clone(),
                file: SESSION_EVENTS_FILE_NAME.to_string(),
                line: idx + 1,
                ts_ms: Some(ev.ts_ms),
                excerpt: truncate_excerpt(&ev.summary),
            });
        }
    }

    // 3. Scan every `<role>.log`
    for lf in &log_files {
        if truncated {
            break;
        }
        let role = lf.strip_suffix(".log").unwrap_or(lf);
        let path = session_dir.join(lf);
        if path.is_file() {
            scan_text_file_for_findings(&path, role, lf, &mut findings, &mut truncated)?;
        }
    }

    // 4. Scan frozen `artifacts/*.txt` / `artifacts/*.log` / `artifacts/*.json`
    let artifacts_dir = session_dir.join(SESSION_ARTIFACTS_SUBDIR);
    for af in &artifact_files {
        if truncated {
            break;
        }
        let lower = af.to_ascii_lowercase();
        if !(lower.ends_with(".txt") || lower.ends_with(".log") || lower.ends_with(".json")) {
            continue;
        }
        let path = artifacts_dir.join(af);
        if path.is_file() {
            let role = af
                .split_once("__")
                .map(|(prefix, _)| prefix)
                .unwrap_or("artifact");
            let rel_file = format!("{SESSION_ARTIFACTS_SUBDIR}/{af}");
            scan_text_file_for_findings(&path, role, &rel_file, &mut findings, &mut truncated)?;
        }
    }

    let mut category_counts: BTreeMap<String, usize> = BTreeMap::new();
    let mut severity_counts: BTreeMap<String, usize> = BTreeMap::new();
    for f in &findings {
        *category_counts.entry(f.category.clone()).or_insert(0) += 1;
        *severity_counts.entry(f.severity.clone()).or_insert(0) += 1;
    }

    let session_id = meta_opt
        .as_ref()
        .map(|m| m.session_id.clone())
        .unwrap_or(dir_name);
    let git_commit = meta_opt
        .as_ref()
        .map(|m| m.git_commit.clone())
        .or_else(|| parsed_dir.as_ref().map(|p| p.git_commit.clone()))
        .unwrap_or_else(|| FALLBACK_GIT_COMMIT.to_string());
    let git_branch = meta_opt.as_ref().and_then(|m| m.git_branch.clone());
    let git_dirty = meta_opt.as_ref().and_then(|m| m.git_dirty);
    let launcher_version = meta_opt
        .as_ref()
        .map(|m| m.launcher_version.clone())
        .unwrap_or_default();
    let mode = meta_opt
        .as_ref()
        .map(|m| m.mode.clone())
        .unwrap_or_else(|| "unknown".to_string());
    let transport = meta_opt
        .as_ref()
        .map(|m| m.transport.clone())
        .filter(|s| !s.is_empty())
        .unwrap_or_else(|| default_transport_for_mode(&mode));
    let outcome = meta_opt
        .as_ref()
        .map(|m| m.outcome.as_str().to_string())
        .unwrap_or_else(|| "unknown".to_string());
    let started_at_ms = meta_opt.as_ref().map(|m| m.started_at_ms).unwrap_or(0);
    let started_at_iso = meta_opt
        .as_ref()
        .map(|m| m.started_at_iso.clone())
        .or_else(|| parsed_dir.as_ref().map(|p| p.timestamp.clone()))
        .unwrap_or_default();
    let ended_at_ms = meta_opt.as_ref().and_then(|m| m.ended_at_ms);
    let ended_at_iso = meta_opt.as_ref().and_then(|m| m.ended_at_iso.clone());
    let duration_ms = match (started_at_ms, ended_at_ms) {
        (s, Some(e)) if e >= s => Some(e - s),
        _ => None,
    };

    let err_count = *severity_counts.get("error").unwrap_or(&0);
    let warn_count = *severity_counts.get("warn").unwrap_or(&0);
    let info_count = *severity_counts.get("info").unwrap_or(&0);
    let dirty_suffix = match git_dirty {
        Some(true) => " (dirty)",
        Some(false) => " (clean)",
        None => "",
    };
    let branch_part = git_branch
        .as_deref()
        .map(|b| format!("@{b}"))
        .unwrap_or_default();
    let summary = if findings.is_empty() {
        format!(
            "Session {session_id} [{git_commit}{branch_part}{dirty_suffix}, outcome={outcome}]: no anomalies detected across {} log file(s) and {} artifact(s).",
            log_files.len(),
            artifact_files.len()
        )
    } else {
        let cat_parts: Vec<String> = category_counts
            .iter()
            .map(|(k, v)| format!("{k}={v}"))
            .collect();
        let trunc_note = if truncated {
            format!(" (truncated at {MAX_ANALYSIS_FINDINGS} findings)")
        } else {
            String::new()
        };
        format!(
            "Session {session_id} [{git_commit}{branch_part}{dirty_suffix}, outcome={outcome}]: {} finding(s) [error={err_count}, warn={warn_count}, info={info_count}] ({}){trunc_note}.",
            findings.len(),
            cat_parts.join(", ")
        )
    };

    Ok(SessionAnalysisReport {
        session_id,
        session_dir: session_dir.to_path_buf(),
        git_commit,
        git_branch,
        git_dirty,
        launcher_version,
        mode,
        transport,
        outcome,
        started_at_ms,
        started_at_iso,
        ended_at_ms,
        ended_at_iso,
        duration_ms,
        processes,
        log_files,
        artifact_files,
        event_count,
        category_counts,
        severity_counts,
        findings,
        summary,
    })
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::sync::atomic::AtomicBool;
    use std::sync::Arc;
    use tempfile::TempDir;

    #[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
    struct SampleMeta {
        version: u32,
        label: String,
    }

    fn list_tmp_files(dir: &Path) -> Vec<String> {
        fs::read_dir(dir)
            .unwrap()
            .filter_map(|e| e.ok())
            .filter_map(|e| {
                let name = e.file_name().to_string_lossy().into_owned();
                if name.ends_with(".tmp") {
                    Some(name)
                } else {
                    None
                }
            })
            .collect()
    }

    #[test]
    fn write_json_atomic_repeated_overwrite_leaves_no_tmp_and_keeps_valid_json() {
        let tmp = TempDir::new().unwrap();
        let target = tmp.path().join(SESSION_META_FILE_NAME);

        for step in 1..=25u32 {
            let payload = SampleMeta {
                version: step,
                label: format!("revision-{step:03}"),
            };
            write_json_atomic(&target, &payload).unwrap();

            assert!(target.is_file(), "target must exist after step {step}");
            assert!(
                list_tmp_files(tmp.path()).is_empty(),
                "no leftover .tmp files after step {step}"
            );
            let raw = fs::read_to_string(&target).unwrap();
            assert!(raw.ends_with('\n'), "formatted json ends with newline");
            let parsed: SampleMeta = serde_json::from_str(&raw).unwrap();
            assert_eq!(parsed, payload);
        }
    }

    #[test]
    fn write_json_atomic_failed_replace_preserves_original_and_cleans_tmp() {
        let tmp = TempDir::new().unwrap();
        let target = tmp.path().join(SESSION_META_FILE_NAME);

        let initial = SampleMeta {
            version: 1,
            label: "original-intact".to_string(),
        };
        write_json_atomic(&target, &initial).unwrap();

        // Point destination at an existing directory so atomic replace fails cleanly on all OSes,
        // AND verify an existing read-only file on Windows also stays intact on failure.
        let dir_target = tmp.path().join("blocked_target.json");
        fs::create_dir(&dir_target).unwrap();
        let err = write_json_atomic(
            &dir_target,
            &SampleMeta {
                version: 2,
                label: "must-fail".to_string(),
            },
        )
        .unwrap_err();
        assert!(
            matches!(err, H2tError::Io(_)),
            "expected IO error when target is a directory, got {err:?}"
        );
        assert!(dir_target.is_dir(), "directory target must not be deleted");
        assert!(
            list_tmp_files(tmp.path()).is_empty(),
            "failed replace must remove leftover .tmp file"
        );

        #[cfg(windows)]
        {
            let mut perms = fs::metadata(&target).unwrap().permissions();
            perms.set_readonly(true);
            fs::set_permissions(&target, perms).unwrap();

            let err = write_json_atomic(
                &target,
                &SampleMeta {
                    version: 99,
                    label: "blocked-by-readonly".to_string(),
                },
            )
            .unwrap_err();
            assert!(
                matches!(err, H2tError::Io(_)),
                "MoveFileExW on read-only target should return IO error, got {err:?}"
            );

            // Restore write permission for cleanup, then confirm original contents stayed untouched.
            let mut perms = fs::metadata(&target).unwrap().permissions();
            #[allow(clippy::permissions_set_readonly_false)]
            perms.set_readonly(false);
            fs::set_permissions(&target, perms).unwrap();

            let parsed: SampleMeta =
                serde_json::from_str(&fs::read_to_string(&target).unwrap()).unwrap();
            assert_eq!(parsed, initial, "original session.json must stay intact");
            assert!(
                list_tmp_files(tmp.path()).is_empty(),
                "no leftover .tmp file after failed MoveFileExW"
            );
        }
    }

    #[test]
    fn write_json_atomic_concurrent_reader_never_observes_missing_or_corrupt_file() {
        let tmp = TempDir::new().unwrap();
        let target = tmp.path().join(SESSION_META_FILE_NAME);
        write_json_atomic(
            &target,
            &SampleMeta {
                version: 0,
                label: "init".to_string(),
            },
        )
        .unwrap();

        let done = Arc::new(AtomicBool::new(false));
        let done_reader = Arc::clone(&done);
        let reader_path = target.clone();
        let reader = std::thread::spawn(move || {
            let mut reads = 0usize;
            while !done_reader.load(Ordering::Acquire) {
                match fs::read_to_string(&reader_path) {
                    Ok(raw) => {
                        let parsed: SampleMeta = serde_json::from_str(&raw)
                            .expect("concurrent reader must never observe partial/corrupt JSON");
                        assert!(parsed.version <= 40);
                        reads += 1;
                    }
                    Err(e) => {
                        assert_ne!(
                            e.kind(),
                            std::io::ErrorKind::NotFound,
                            "concurrent reader must NEVER observe NotFound deletion window"
                        );
                    }
                }
            }
            reads
        });

        for step in 1..=40u32 {
            write_json_atomic(
                &target,
                &SampleMeta {
                    version: step,
                    label: format!("step-{step}"),
                },
            )
            .unwrap();
        }
        done.store(true, Ordering::Release);
        let reads = reader.join().unwrap();
        assert!(reads > 0, "reader completed at least one read");
        assert!(list_tmp_files(tmp.path()).is_empty());
        let final_meta: SampleMeta =
            serde_json::from_str(&fs::read_to_string(&target).unwrap()).unwrap();
        assert_eq!(final_meta.version, 40);
    }

    #[test]
    fn write_json_atomic_rejects_saved_games_paths() {
        let forbidden = PathBuf::from(r"C:\Users\TestUser\Saved Games\Hades II\session.json");
        let err = write_json_atomic(
            &forbidden,
            &SampleMeta {
                version: 1,
                label: "forbidden".to_string(),
            },
        )
        .unwrap_err();
        assert_eq!(err.exit_code(), crate::error::ExitCode::SecurityRefusal);
    }
}
