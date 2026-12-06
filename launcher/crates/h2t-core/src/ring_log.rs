//! D135: Fixed-capacity JSONL ring buffer log for Launcher GUI/CLI co-debugging.
//!
//! Stores up to `DEFAULT_RING_CAPACITY` (256) recent action entries in
//! `<config_dir>/runtime/logs/launcher-ring.jsonl` so an agent or terminal can inspect
//! recent GUI operations alongside their CLI equivalents (`h2t logs [--tail N] --json`).

use std::fs::{self, File};
use std::io::{BufRead, BufReader};
use std::path::{Path, PathBuf};
use std::sync::Mutex;
use std::time::{SystemTime, UNIX_EPOCH};

use serde::{Deserialize, Serialize};

use crate::config::ensure_not_saved_games;
use crate::error::{H2tError, H2tResult};

pub const DEFAULT_RING_CAPACITY: usize = 256;
pub const RING_LOG_FILE_NAME: &str = "launcher-ring.jsonl";

static RING_LOG_LOCK: Mutex<()> = Mutex::new(());

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
pub struct LauncherLogEntry {
    pub seq: u64,
    pub ts_ms: u64,
    /// `"gui" | "cli" | "system"`
    pub source: String,
    pub action: String,
    pub cli_equiv: String,
    pub ok: bool,
    pub summary: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub error: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub session_id: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub git_commit: Option<String>,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct LauncherLogInput {
    pub source: String,
    pub action: String,
    pub cli_equiv: String,
    pub ok: bool,
    pub summary: String,
    pub error: Option<String>,
}

fn now_ms() -> u64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|d| d.as_millis() as u64)
        .unwrap_or(0)
}

/// Returns `<config_dir>/runtime/logs/launcher-ring.jsonl` after enforcing the Saved Games guard.
pub fn ring_log_path(config_dir: &Path) -> H2tResult<PathBuf> {
    ensure_not_saved_games(config_dir)?;
    let logs_dir = config_dir.join("runtime").join("logs");
    ensure_not_saved_games(&logs_dir)?;
    let path = logs_dir.join(RING_LOG_FILE_NAME);
    ensure_not_saved_games(&path)?;
    Ok(path)
}

fn read_entries_unlocked(path: &Path) -> H2tResult<Vec<LauncherLogEntry>> {
    if !path.is_file() {
        return Ok(Vec::new());
    }
    let file = File::open(path)?;
    let reader = BufReader::new(file);
    let mut entries = Vec::new();
    for line in reader.lines() {
        let Ok(raw) = line else {
            continue;
        };
        let trimmed = raw.trim();
        if trimmed.is_empty() {
            continue;
        }
        if let Ok(entry) = serde_json::from_str::<LauncherLogEntry>(trimmed) {
            entries.push(entry);
        }
    }
    Ok(entries)
}

/// Appends one entry to `<config_dir>/runtime/logs/launcher-ring.jsonl` with default
/// ring capacity (`DEFAULT_RING_CAPACITY` = 256).
pub fn append_launcher_log(
    config_dir: &Path,
    input: LauncherLogInput,
) -> H2tResult<LauncherLogEntry> {
    append_launcher_log_with_capacity_and_session(
        config_dir,
        input,
        DEFAULT_RING_CAPACITY,
        None,
        None,
    )
}

/// Appends one entry to `<config_dir>/runtime/logs/launcher-ring.jsonl` tagged with optional
/// per-session `session_id` and `git_commit` metadata.
pub fn append_launcher_log_with_session(
    config_dir: &Path,
    input: LauncherLogInput,
    session_id: Option<String>,
    git_commit: Option<String>,
) -> H2tResult<LauncherLogEntry> {
    append_launcher_log_with_capacity_and_session(
        config_dir,
        input,
        DEFAULT_RING_CAPACITY,
        session_id,
        git_commit,
    )
}

/// Appends one entry to the launcher ring log, retaining at most `capacity.max(1)` newest entries
/// and atomically replacing the JSONL file.
pub fn append_launcher_log_with_capacity(
    config_dir: &Path,
    input: LauncherLogInput,
    capacity: usize,
) -> H2tResult<LauncherLogEntry> {
    append_launcher_log_with_capacity_and_session(config_dir, input, capacity, None, None)
}

/// Appends one entry to the launcher ring log with explicit ring `capacity` and optional
/// `session_id` / `git_commit` tags, atomically replacing the JSONL file.
pub fn append_launcher_log_with_capacity_and_session(
    config_dir: &Path,
    input: LauncherLogInput,
    capacity: usize,
    session_id: Option<String>,
    git_commit: Option<String>,
) -> H2tResult<LauncherLogEntry> {
    let path = ring_log_path(config_dir)?;
    let cap = capacity.max(1);
    let _guard = RING_LOG_LOCK.lock().unwrap_or_else(|e| e.into_inner());

    if let Some(parent) = path.parent() {
        ensure_not_saved_games(parent)?;
        fs::create_dir_all(parent)?;
    }

    let mut entries = read_entries_unlocked(&path)?;
    let next_seq = entries.last().map(|e| e.seq.saturating_add(1)).unwrap_or(1);
    let entry = LauncherLogEntry {
        seq: next_seq,
        ts_ms: now_ms(),
        source: input.source,
        action: input.action,
        cli_equiv: input.cli_equiv,
        ok: input.ok,
        summary: input.summary,
        error: input.error.filter(|s| !s.trim().is_empty()),
        session_id: session_id
            .map(|s| s.trim().to_string())
            .filter(|s| !s.is_empty()),
        git_commit: git_commit
            .map(|s| s.trim().to_string())
            .filter(|s| !s.is_empty()),
    };
    entries.push(entry.clone());

    if entries.len() > cap {
        let drop_count = entries.len() - cap;
        entries.drain(0..drop_count);
    }

    let mut out = String::new();
    for item in &entries {
        let line = serde_json::to_string(item)
            .map_err(|e| H2tError::Config(format!("failed serializing ring log entry: {e}")))?;
        out.push_str(&line);
        out.push('\n');
    }

    let tmp_path = path.with_extension("jsonl.tmp");
    fs::write(&tmp_path, out.as_bytes())?;
    if path.exists() {
        let _ = fs::remove_file(&path);
    }
    fs::rename(&tmp_path, &path)?;

    Ok(entry)
}

/// Reads entries from `<config_dir>/runtime/logs/launcher-ring.jsonl`, optionally returning only
/// the newest `tail` entries.
pub fn read_launcher_logs(
    config_dir: &Path,
    tail: Option<usize>,
) -> H2tResult<Vec<LauncherLogEntry>> {
    let path = ring_log_path(config_dir)?;
    let _guard = RING_LOG_LOCK.lock().unwrap_or_else(|e| e.into_inner());
    let mut entries = read_entries_unlocked(&path)?;
    if let Some(n) = tail {
        if n == 0 {
            entries.clear();
        } else if entries.len() > n {
            let start = entries.len() - n;
            entries.drain(0..start);
        }
    }
    Ok(entries)
}
