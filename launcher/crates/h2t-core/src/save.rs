//! D135: Per-room co-op world save management (`<config_dir>/saves/<save_id>/`).
//!
//! Stores isolated `h2tsave.cur` / `h2tsave.prev` snapshots and lightweight `save.json`
//! metadata under `<config_dir>/saves/` so each co-op room can create or resume a
//! dedicated multiplayer world without ever touching retail `Saved Games\Hades II`.

use std::collections::{BTreeMap, BTreeSet};
use std::fs::{self, File};
use std::io::{BufRead, BufReader, Read, Write};
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicU64, Ordering};
use std::time::{Duration, SystemTime, UNIX_EPOCH};

use serde::{Deserialize, Serialize};
use zip::write::SimpleFileOptions;
use zip::{CompressionMethod, ZipArchive, ZipWriter};

use crate::config::ensure_not_saved_games;
use crate::error::{H2tError, H2tResult};

pub const SAVES_SUBDIR: &str = "saves";
pub const SAVE_META_FILE_NAME: &str = "save.json";
pub const DEFAULT_NEW_SAVE_NAME: &str = "Co-op World 1";
const MAX_SAVE_ID_LEN: usize = 48;
const MAX_SAVE_NAME_CHARS: usize = 48;
const MAX_SAVE_ZIP_ENTRIES: usize = 64;
const MAX_SAVE_ZIP_UNCOMPRESSED_BYTES: u64 = 128 * 1024 * 1024;
const MAX_AUTH_WEB_BODY_BYTES: u64 = 1024 * 1024;
const AUTH_WEB_TIMEOUT_SECS: u64 = 3;

static SAVE_ID_COUNTER: AtomicU64 = AtomicU64::new(1);

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
pub struct RoomSaveInfo {
    pub id: String,
    pub name: String,
    pub created_at_ms: u64,
    pub updated_at_ms: u64,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub last_map: Option<String>,
    #[serde(default)]
    pub players: Vec<String>,
    pub has_h2t_save: bool,
    pub dir: PathBuf,
}

fn now_ms() -> u64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|d| d.as_millis() as u64)
        .unwrap_or(0)
}

/// Validates a save directory identifier (`1..=48` ASCII `[A-Za-z0-9_-]`, no path traversal).
pub fn validate_save_id(id: &str) -> H2tResult<String> {
    let trimmed = id.trim();
    if trimmed.is_empty()
        || trimmed.len() > MAX_SAVE_ID_LEN
        || !trimmed
            .bytes()
            .all(|b| b.is_ascii_alphanumeric() || b == b'_' || b == b'-')
    {
        return Err(H2tError::validation_field(
            "invalid_save_id",
            "saveId",
            format!(
                "saveId {id:?} must be 1..={MAX_SAVE_ID_LEN} ASCII [A-Za-z0-9_-] characters"
            ),
        ));
    }
    Ok(trimmed.to_string())
}

fn sanitize_save_name(raw: &str) -> H2tResult<String> {
    let cleaned: String = raw
        .chars()
        .map(|c| if c == '\n' || c == '\r' || c == '\t' { ' ' } else { c })
        .filter(|c| !c.is_control())
        .collect::<String>()
        .trim()
        .chars()
        .take(MAX_SAVE_NAME_CHARS)
        .collect();
    if cleaned.is_empty() {
        return Err(H2tError::validation_field(
            "invalid_save_name",
            "name",
            "save name cannot be empty",
        ));
    }
    Ok(cleaned)
}

/// Returns `<config_dir>/saves` after enforcing the retail `Saved Games\Hades II` guard.
pub fn saves_root_dir(config_dir: &Path) -> H2tResult<PathBuf> {
    ensure_not_saved_games(config_dir)?;
    let root = config_dir.join(SAVES_SUBDIR);
    ensure_not_saved_games(&root)?;
    Ok(root)
}

/// Resolves and validates `<config_dir>/saves/<save_id>`.
pub fn room_save_dir(config_dir: &Path, save_id: &str) -> H2tResult<PathBuf> {
    let id = validate_save_id(save_id)?;
    let root = saves_root_dir(config_dir)?;
    let dir = root.join(id);
    ensure_not_saved_games(&dir)?;
    Ok(dir)
}

fn generate_save_id() -> String {
    let seq = SAVE_ID_COUNTER.fetch_add(1, Ordering::Relaxed);
    let secs = now_ms() / 1000;
    format!("save-{secs}-{seq}")
}

fn write_save_meta(save_dir: &Path, info: &RoomSaveInfo) -> H2tResult<()> {
    ensure_not_saved_games(save_dir)?;
    let meta_path = save_dir.join(SAVE_META_FILE_NAME);
    let tmp_path = save_dir.join(format!("{SAVE_META_FILE_NAME}.tmp"));
    let body = serde_json::to_string_pretty(info)
        .map_err(|e| H2tError::Config(format!("failed serializing save metadata: {e}")))?;
    fs::write(&tmp_path, format!("{body}\n"))?;
    if meta_path.exists() {
        let _ = fs::remove_file(&meta_path);
    }
    fs::rename(&tmp_path, &meta_path)?;
    Ok(())
}

fn unescape_graph_string(raw: &str) -> String {
    let bytes = raw.as_bytes();
    let mut out = Vec::with_capacity(bytes.len());
    let mut i = 0;
    while i < bytes.len() {
        if bytes[i] == b'%' && i + 2 < bytes.len() {
            if let Ok(hex_str) = std::str::from_utf8(&bytes[i + 1..i + 3]) {
                if let Ok(val) = u8::from_str_radix(hex_str, 16) {
                    out.push(val);
                    i += 3;
                    continue;
                }
            }
        }
        out.push(bytes[i]);
        i += 1;
    }
    String::from_utf8_lossy(&out).to_string()
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
pub struct H2tSaveFileInfo {
    pub exists: bool,
    pub path: PathBuf,
    pub size_bytes: u64,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub format: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub kind: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub version: Option<u64>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub seq: Option<u64>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub map: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub saved_at_ms: Option<u64>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub world_digest: Option<String>,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
pub struct RoomSaveDetails {
    #[serde(flatten)]
    pub info: RoomSaveInfo,
    pub boot_map: String,
    pub cur: H2tSaveFileInfo,
    pub prev: H2tSaveFileInfo,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
pub struct SaveExportResult {
    pub ok: bool,
    pub save_id: String,
    pub name: String,
    pub archive_path: PathBuf,
    pub size_bytes: u64,
    pub files: Vec<String>,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
pub struct LiveSaveSnapshot {
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub seq: Option<u64>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub bytes: Option<u64>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub map: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub world: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub players: Option<u64>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub at: Option<u64>,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
pub struct LiveSaveRestoreInfo {
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub result: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub from: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub seq: Option<u64>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub map: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub world: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub reason: Option<String>,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
pub struct LiveSaveStatus {
    pub ok: bool,
    pub web_url: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub room_name: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub room_id: Option<String>,
    pub online_count: u64,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub dir: Option<String>,
    pub saves: u64,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub error: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub last_map: Option<String>,
    #[serde(default)]
    pub players: Vec<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub last: Option<LiveSaveSnapshot>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub restore: Option<LiveSaveRestoreInfo>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub line: Option<String>,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
pub struct LiveSaveCmdResult {
    pub ok: bool,
    #[serde(default)]
    pub lines: Vec<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub seq: Option<u64>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub bytes: Option<u64>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub map: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub world: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub players: Option<u64>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub line: Option<String>,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
pub struct LiveSaveDigests {
    pub ok: bool,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub world: Option<String>,
    #[serde(default)]
    pub players: BTreeMap<String, String>,
    #[serde(default)]
    pub lines: Vec<String>,
}

/// Lightly inspects an `h2tsave.cur` / `h2tsave.prev` (`h2t-graph`) file in a single streaming
/// pass without decoding the full Lua value graph.
pub fn inspect_h2t_save_file(path: &Path) -> H2tSaveFileInfo {
    let mut info = H2tSaveFileInfo {
        exists: path.is_file(),
        path: path.to_path_buf(),
        size_bytes: fs::metadata(path)
            .ok()
            .filter(|m| m.is_file())
            .map(|m| m.len())
            .unwrap_or(0),
        format: None,
        kind: None,
        version: None,
        seq: None,
        map: None,
        saved_at_ms: None,
        world_digest: None,
    };
    if !info.exists {
        return info;
    }

    let Ok(file) = File::open(path) else {
        return info;
    };
    let mut reader = BufReader::new(file);
    let mut line = String::new();
    let mut seen_header = false;
    let mut in_root = false;
    let mut finished_root = false;
    let mut digests_table_id: Option<u64> = None;
    let mut digests_prefix: Option<String> = None;
    let mut digests_header: Option<String> = None;
    let mut in_digests = false;

    loop {
        line.clear();
        let Ok(read_bytes) = reader.read_line(&mut line) else {
            break;
        };
        if read_bytes == 0 {
            break;
        }
        let trimmed = line.trim_end_matches(['\r', '\n']);
        if !seen_header {
            if trimmed == "h2t-graph 1" || trimmed == "h2t-graph 2" {
                seen_header = true;
                info.format = Some(trimmed.to_string());
                continue;
            }
            break;
        }

        if !finished_root {
            if trimmed == "1" {
                in_root = true;
                continue;
            }
            if let Some(rest) = trimmed.strip_prefix("1 ") {
                in_root = true;
                if let Some((key, val)) = rest.split_once(' ') {
                    match key {
                        "s:kind" => {
                            if let Some(raw_kind) = val.strip_prefix("s:") {
                                let decoded = unescape_graph_string(raw_kind);
                                if !decoded.trim().is_empty() {
                                    info.kind = Some(decoded);
                                }
                            }
                        }
                        "s:version" => {
                            if let Some(raw_ver) = val.strip_prefix("n:") {
                                info.version = raw_ver.parse::<u64>().ok();
                            }
                        }
                        "s:seq" => {
                            if let Some(raw_seq) = val.strip_prefix("n:") {
                                info.seq = raw_seq.parse::<u64>().ok();
                            }
                        }
                        "s:map" => {
                            if let Some(raw_map) = val.strip_prefix("s:") {
                                let decoded = unescape_graph_string(raw_map);
                                if !decoded.trim().is_empty() {
                                    info.map = Some(decoded);
                                }
                            }
                        }
                        "s:savedAt" => {
                            if let Some(raw_ts) = val.strip_prefix("n:") {
                                if let Ok(secs) = raw_ts.parse::<u64>() {
                                    info.saved_at_ms = Some(secs.saturating_mul(1000));
                                }
                            }
                        }
                        "s:digests" => {
                            if let Some(raw_tid) = val.strip_prefix("t:") {
                                if let Ok(tid) = raw_tid.parse::<u64>() {
                                    digests_table_id = Some(tid);
                                    digests_header = Some(tid.to_string());
                                    digests_prefix = Some(format!("{tid} "));
                                }
                            }
                        }
                        _ => {}
                    }
                }
                continue;
            } else if in_root || !trimmed.is_empty() {
                finished_root = true;
                if digests_table_id.is_none() {
                    break;
                }
            }
        }

        if finished_root {
            if let (Some(hdr), Some(pfx)) = (digests_header.as_deref(), digests_prefix.as_deref()) {
                if trimmed == hdr {
                    in_digests = true;
                    continue;
                }
                if let Some(rest) = trimmed.strip_prefix(pfx) {
                    in_digests = true;
                    if let Some((key, val)) = rest.split_once(' ') {
                        if key == "s:world" {
                            if let Some(raw_hex) = val.strip_prefix("s:") {
                                let decoded = unescape_graph_string(raw_hex);
                                if !decoded.trim().is_empty() {
                                    info.world_digest = Some(decoded);
                                    break;
                                }
                            }
                        }
                    }
                } else if in_digests {
                    break;
                }
            } else {
                break;
            }
        }
    }

    info
}

/// Lightly reads root `map` and `savedAt` from an `h2tsave.cur` / `h2tsave.prev` (`h2t-graph`)
/// file without decoding the full Lua value graph.
fn inspect_h2t_save_header(path: &Path) -> (Option<String>, Option<u64>) {
    let Ok(file) = File::open(path) else {
        return (None, None);
    };
    let mut reader = BufReader::new(file);
    let mut line = String::new();
    let mut seen_header = false;
    let mut in_root = false;
    let mut map_name: Option<String> = None;
    let mut saved_at_ms: Option<u64> = None;

    for _ in 0..256 {
        line.clear();
        let Ok(read_bytes) = reader.read_line(&mut line) else {
            break;
        };
        if read_bytes == 0 {
            break;
        }
        let trimmed = line.trim_end_matches(['\r', '\n']);
        if !seen_header {
            if trimmed == "h2t-graph 1" || trimmed == "h2t-graph 2" {
                seen_header = true;
                continue;
            }
            break;
        }
        if trimmed == "1" {
            in_root = true;
            continue;
        }
        if let Some(rest) = trimmed.strip_prefix("1 ") {
            in_root = true;
            if let Some((key, val)) = rest.split_once(' ') {
                if key == "s:map" {
                    if let Some(raw_map) = val.strip_prefix("s:") {
                        let decoded = unescape_graph_string(raw_map);
                        if !decoded.trim().is_empty() {
                            map_name = Some(decoded);
                        }
                    }
                } else if key == "s:savedAt" {
                    if let Some(raw_ts) = val.strip_prefix("n:") {
                        if let Ok(secs) = raw_ts.parse::<u64>() {
                            saved_at_ms = Some(secs.saturating_mul(1000));
                        }
                    }
                }
            }
            if map_name.is_some() && saved_at_ms.is_some() {
                break;
            }
        } else if in_root {
            // Persist.encode emits all table-1 root entries contiguously before table 2.
            break;
        }
    }

    (map_name, saved_at_ms)
}

/// Lightly inspects `h2tsave.cur` (falling back to `h2tsave.prev`) in `save_dir`
/// and returns its saved `map` name if present and non-empty.
pub fn inspect_save_boot_map(save_dir: &Path) -> Option<String> {
    for file_name in ["h2tsave.cur", "h2tsave.prev"] {
        let path = save_dir.join(file_name);
        if path.is_file() {
            let (map_opt, _) = inspect_h2t_save_header(&path);
            if let Some(m) = map_opt.map(|s| s.trim().to_string()).filter(|s| !s.is_empty()) {
                return Some(m);
            }
        }
    }
    None
}

fn dir_modified_ms(path: &Path) -> u64 {
    fs::metadata(path)
        .and_then(|m| m.modified())
        .ok()
        .and_then(|t| t.duration_since(UNIX_EPOCH).ok())
        .map(|d| d.as_millis() as u64)
        .unwrap_or_else(now_ms)
}

fn load_room_save_dir(save_dir: &Path, id: &str) -> H2tResult<RoomSaveInfo> {
    let meta_path = save_dir.join(SAVE_META_FILE_NAME);
    let mut info = if meta_path.is_file() {
        let raw = fs::read_to_string(&meta_path)?;
        let trimmed = raw.strip_prefix('\u{feff}').unwrap_or(&raw);
        let mut parsed: RoomSaveInfo = serde_json::from_str(trimmed).map_err(|e| {
            H2tError::Config(format!("failed parsing {}: {e}", meta_path.display()))
        })?;
        parsed.id = id.to_string();
        parsed.dir = save_dir.to_path_buf();
        parsed
    } else {
        let ts = dir_modified_ms(save_dir);
        RoomSaveInfo {
            id: id.to_string(),
            name: id.to_string(),
            created_at_ms: ts,
            updated_at_ms: ts,
            last_map: None,
            players: Vec::new(),
            has_h2t_save: false,
            dir: save_dir.to_path_buf(),
        }
    };

    let cur_path = save_dir.join("h2tsave.cur");
    let prev_path = save_dir.join("h2tsave.prev");
    info.has_h2t_save = cur_path.is_file() || prev_path.is_file();

    if cur_path.is_file() {
        let (map_opt, saved_at_opt) = inspect_h2t_save_header(&cur_path);
        if let Some(m) = map_opt {
            info.last_map = Some(m);
        }
        if let Some(ts) = saved_at_opt {
            info.updated_at_ms = info.updated_at_ms.max(ts);
        }
    } else if prev_path.is_file() {
        let (map_opt, saved_at_opt) = inspect_h2t_save_header(&prev_path);
        if let Some(m) = map_opt {
            info.last_map = Some(m);
        }
        if let Some(ts) = saved_at_opt {
            info.updated_at_ms = info.updated_at_ms.max(ts);
        }
    }

    Ok(info)
}

/// Lists all room saves under `<config_dir>/saves/`, sorted newest-updated first.
pub fn list_room_saves(config_dir: &Path) -> H2tResult<Vec<RoomSaveInfo>> {
    let root = saves_root_dir(config_dir)?;
    if !root.is_dir() {
        return Ok(Vec::new());
    }

    let mut saves = Vec::new();
    for entry in fs::read_dir(&root)? {
        let entry = entry?;
        let path = entry.path();
        let meta = fs::symlink_metadata(&path)?;
        if meta.file_type().is_symlink() || !meta.is_dir() {
            continue;
        }
        let name = entry.file_name();
        let raw_id = name.to_string_lossy();
        if raw_id.starts_with('.') {
            continue;
        }
        let Ok(valid_id) = validate_save_id(&raw_id) else {
            continue;
        };
        if let Ok(info) = load_room_save_dir(&path, &valid_id) {
            saves.push(info);
        }
    }

    saves.sort_by(|a, b| {
        b.updated_at_ms
            .cmp(&a.updated_at_ms)
            .then_with(|| b.created_at_ms.cmp(&a.created_at_ms))
            .then_with(|| a.id.cmp(&b.id))
    });
    Ok(saves)
}

/// Creates a new isolated room save directory under `<config_dir>/saves/<save_id>/`.
pub fn create_room_save(config_dir: &Path, name: &str) -> H2tResult<RoomSaveInfo> {
    let root = saves_root_dir(config_dir)?;
    let clean_name = sanitize_save_name(name)?;
    fs::create_dir_all(&root)?;

    let mut id = generate_save_id();
    while root.join(&id).exists() {
        id = generate_save_id();
    }
    let save_dir = room_save_dir(config_dir, &id)?;
    fs::create_dir_all(&save_dir)?;

    let ts = now_ms();
    let info = RoomSaveInfo {
        id,
        name: clean_name,
        created_at_ms: ts,
        updated_at_ms: ts,
        last_map: None,
        players: Vec::new(),
        has_h2t_save: false,
        dir: save_dir.clone(),
    };
    write_save_meta(&save_dir, &info)?;
    Ok(info)
}

/// Resolves the save to use for a room: loads `save_id` if provided, creates a new save if
/// `new_save_name` is provided, or selects the most recently updated save (creating a default
/// world if none exist yet).
pub fn resolve_room_save(
    config_dir: &Path,
    save_id: Option<&str>,
    new_save_name: Option<&str>,
) -> H2tResult<RoomSaveInfo> {
    if let Some(raw_id) = save_id.map(str::trim).filter(|s| !s.is_empty()) {
        let valid_id = validate_save_id(raw_id)?;
        let dir = room_save_dir(config_dir, &valid_id)?;
        if !dir.is_dir() {
            return Err(H2tError::not_found(
                "save_not_found",
                format!("room save {valid_id:?} was not found"),
            ));
        }
        return load_room_save_dir(&dir, &valid_id);
    }

    if let Some(raw_name) = new_save_name.map(str::trim).filter(|s| !s.is_empty()) {
        return create_room_save(config_dir, raw_name);
    }

    let existing = list_room_saves(config_dir)?;
    if let Some(latest) = existing.into_iter().next() {
        return Ok(latest);
    }

    create_room_save(config_dir, DEFAULT_NEW_SAVE_NAME)
}

/// Deletes a room save directory strictly within `<config_dir>/saves/`.
pub fn delete_room_save(config_dir: &Path, save_id: &str) -> H2tResult<()> {
    let valid_id = validate_save_id(save_id)?;
    let root = saves_root_dir(config_dir)?;
    let save_dir = room_save_dir(config_dir, &valid_id)?;
    if !save_dir.exists() {
        return Err(H2tError::not_found(
            "save_not_found",
            format!("room save {valid_id:?} does not exist"),
        ));
    }
    let meta = fs::symlink_metadata(&save_dir)?;
    if meta.file_type().is_symlink() || !meta.is_dir() {
        return Err(H2tError::security(
            "unsafe_save_dir",
            format!("refusing non-directory or symlink save path: {}", save_dir.display()),
        ));
    }
    if save_dir.parent() != Some(root.as_path()) {
        return Err(H2tError::security(
            "unsafe_save_dir",
            format!("save directory escapes saves root: {}", save_dir.display()),
        ));
    }
    fs::remove_dir_all(&save_dir)?;
    Ok(())
}

/// Updates `save.json` metadata (`updatedAtMs`, `lastMap`, `players`, `hasH2tSave`) for an
/// existing room save.
pub fn touch_room_save_metadata(
    config_dir: &Path,
    save_id: &str,
    last_map: Option<&str>,
    players: Option<&[String]>,
) -> H2tResult<RoomSaveInfo> {
    let valid_id = validate_save_id(save_id)?;
    let save_dir = room_save_dir(config_dir, &valid_id)?;
    if !save_dir.is_dir() {
        return Err(H2tError::not_found(
            "save_not_found",
            format!("room save {valid_id:?} was not found"),
        ));
    }
    let mut info = load_room_save_dir(&save_dir, &valid_id)?;
    info.updated_at_ms = now_ms();
    if let Some(m) = last_map.map(str::trim).filter(|s| !s.is_empty()) {
        info.last_map = Some(m.to_string());
    }
    if let Some(list) = players {
        let mut deduped = Vec::new();
        for p in list {
            let trimmed = p.trim();
            if !trimmed.is_empty() && !deduped.iter().any(|e: &String| e.eq_ignore_ascii_case(trimmed)) {
                deduped.push(trimmed.to_string());
            }
        }
        if !deduped.is_empty() {
            info.players = deduped;
        }
    }
    write_save_meta(&save_dir, &info)?;
    Ok(info)
}

fn require_existing_save_dir(config_dir: &Path, save_id: &str) -> H2tResult<(String, PathBuf)> {
    let valid_id = validate_save_id(save_id)?;
    let save_dir = room_save_dir(config_dir, &valid_id)?;
    if !save_dir.is_dir() {
        return Err(H2tError::not_found(
            "save_not_found",
            format!("room save {valid_id:?} was not found"),
        ));
    }
    let meta = fs::symlink_metadata(&save_dir)?;
    if meta.file_type().is_symlink() || !meta.is_dir() {
        return Err(H2tError::security(
            "unsafe_save_dir",
            format!(
                "refusing non-directory or symlink save path: {}",
                save_dir.display()
            ),
        ));
    }
    Ok((valid_id, save_dir))
}

fn allocate_fresh_save_dir(config_dir: &Path) -> H2tResult<(String, PathBuf)> {
    let root = saves_root_dir(config_dir)?;
    fs::create_dir_all(&root)?;
    let mut id = generate_save_id();
    while root.join(&id).exists() {
        id = generate_save_id();
    }
    let dir = room_save_dir(config_dir, &id)?;
    Ok((id, dir))
}

/// Returns rich inspection details for a single room save (`save.json` + `cur` / `prev` headers).
pub fn get_room_save_details(config_dir: &Path, save_id: &str) -> H2tResult<RoomSaveDetails> {
    let (valid_id, save_dir) = require_existing_save_dir(config_dir, save_id)?;
    let info = load_room_save_dir(&save_dir, &valid_id)?;
    let boot_map = inspect_save_boot_map(&save_dir).unwrap_or_else(|| "F_Opening01".to_string());
    let cur = inspect_h2t_save_file(&save_dir.join("h2tsave.cur"));
    let prev = inspect_h2t_save_file(&save_dir.join("h2tsave.prev"));
    Ok(RoomSaveDetails {
        info,
        boot_map,
        cur,
        prev,
    })
}

/// Renames an existing room save's display name atomically in `save.json`.
pub fn rename_room_save(
    config_dir: &Path,
    save_id: &str,
    new_name: &str,
) -> H2tResult<RoomSaveInfo> {
    let (valid_id, save_dir) = require_existing_save_dir(config_dir, save_id)?;
    let clean_name = sanitize_save_name(new_name)?;
    let mut info = load_room_save_dir(&save_dir, &valid_id)?;
    info.name = clean_name;
    info.updated_at_ms = now_ms();
    write_save_meta(&save_dir, &info)?;
    Ok(info)
}

/// Clones an existing room save (including `h2tsave.cur` / `h2tsave.prev`) into a fresh save id.
pub fn clone_room_save(
    config_dir: &Path,
    source_id: &str,
    new_name: &str,
) -> H2tResult<RoomSaveInfo> {
    let (valid_source_id, src_dir) = require_existing_save_dir(config_dir, source_id)?;
    let clean_name = sanitize_save_name(new_name)?;
    let src_info = load_room_save_dir(&src_dir, &valid_source_id)?;
    let (new_id, dst_dir) = allocate_fresh_save_dir(config_dir)?;
    fs::create_dir_all(&dst_dir)?;

    let copy_res: H2tResult<()> = (|| {
        for file_name in ["h2tsave.cur", "h2tsave.prev"] {
            let src_file = src_dir.join(file_name);
            if src_file.is_file() {
                let dst_file = dst_dir.join(file_name);
                ensure_not_saved_games(&dst_file)?;
                fs::copy(&src_file, &dst_file)?;
            }
        }
        let ts = now_ms();
        let info = RoomSaveInfo {
            id: new_id.clone(),
            name: clean_name,
            created_at_ms: ts,
            updated_at_ms: ts,
            last_map: src_info.last_map,
            players: src_info.players,
            has_h2t_save: dst_dir.join("h2tsave.cur").is_file()
                || dst_dir.join("h2tsave.prev").is_file(),
            dir: dst_dir.clone(),
        };
        write_save_meta(&dst_dir, &info)?;
        Ok(())
    })();

    if let Err(err) = copy_res {
        let _ = fs::remove_dir_all(&dst_dir);
        return Err(err);
    }

    load_room_save_dir(&dst_dir, &new_id)
}

/// Packages `save.json`, `h2tsave.cur` (if present), and `h2tsave.prev` (if present) into a clean
/// `.zip` archive atomically, strictly refusing paths under retail `Saved Games\Hades II`.
pub fn export_room_save(
    config_dir: &Path,
    save_id: &str,
    out_zip_path: &Path,
) -> H2tResult<SaveExportResult> {
    ensure_not_saved_games(out_zip_path)?;
    if out_zip_path.is_dir() {
        return Err(H2tError::validation_field(
            "invalid_archive_path",
            "outZip",
            format!(
                "export destination must be a .zip file path, got directory: {}",
                out_zip_path.display()
            ),
        ));
    }
    let (valid_id, save_dir) = require_existing_save_dir(config_dir, save_id)?;
    let info = load_room_save_dir(&save_dir, &valid_id)?;

    if let Some(parent) = out_zip_path.parent().filter(|p| !p.as_os_str().is_empty()) {
        ensure_not_saved_games(parent)?;
        fs::create_dir_all(parent)?;
    }

    let tmp_name = match out_zip_path.file_name().and_then(|n| n.to_str()) {
        Some(n) if !n.is_empty() => format!("{n}.tmp"),
        _ => {
            return Err(H2tError::validation_field(
                "invalid_archive_path",
                "outZip",
                format!("invalid export zip path: {}", out_zip_path.display()),
            ));
        }
    };
    let tmp_path = out_zip_path.with_file_name(tmp_name);
    ensure_not_saved_games(&tmp_path)?;

    let mut files = Vec::new();
    let write_res: H2tResult<()> = (|| {
        let tmp_file = File::create(&tmp_path)?;
        let mut zw = ZipWriter::new(tmp_file);
        let opts = SimpleFileOptions::default().compression_method(CompressionMethod::Deflated);

        let meta_body = serde_json::to_string_pretty(&info)
            .map_err(|e| H2tError::Config(format!("failed serializing save metadata: {e}")))?;
        zw.start_file(SAVE_META_FILE_NAME, opts)
            .map_err(|e| H2tError::Config(format!("zip write failed: {e}")))?;
        zw.write_all(format!("{meta_body}\n").as_bytes())?;
        files.push(SAVE_META_FILE_NAME.to_string());

        for fname in ["h2tsave.cur", "h2tsave.prev"] {
            let src = save_dir.join(fname);
            if src.is_file() {
                let bytes = fs::read(&src)?;
                zw.start_file(fname, opts)
                    .map_err(|e| H2tError::Config(format!("zip write failed: {e}")))?;
                zw.write_all(&bytes)?;
                files.push(fname.to_string());
            }
        }

        let finished = zw
            .finish()
            .map_err(|e| H2tError::Config(format!("zip finalize failed: {e}")))?;
        finished.sync_all()?;
        Ok(())
    })();

    if let Err(err) = write_res {
        let _ = fs::remove_file(&tmp_path);
        return Err(err);
    }

    if out_zip_path.exists() {
        let _ = fs::remove_file(out_zip_path);
    }
    fs::rename(&tmp_path, out_zip_path)?;
    let size_bytes = fs::metadata(out_zip_path).map(|m| m.len()).unwrap_or(0);

    Ok(SaveExportResult {
        ok: true,
        save_id: info.id,
        name: info.name,
        archive_path: out_zip_path.to_path_buf(),
        size_bytes,
        files,
    })
}

fn validate_save_zip_entry_name(name: &str) -> H2tResult<String> {
    if name.is_empty() || name.contains('\0') {
        return Err(H2tError::security(
            "unsafe_zip_entry",
            format!("invalid empty or NUL zip entry name: {name:?}"),
        ));
    }
    if name.starts_with('/') || name.starts_with('\\') {
        return Err(H2tError::security(
            "zip_slip_forbidden",
            format!("absolute path forbidden in save zip: {name}"),
        ));
    }
    let normalized = name.replace('\\', "/");
    if normalized.len() >= 2 && normalized.as_bytes()[1] == b':' {
        return Err(H2tError::security(
            "zip_slip_forbidden",
            format!("drive-letter path forbidden in save zip: {name}"),
        ));
    }
    for part in normalized.split('/') {
        if part == ".." {
            return Err(H2tError::security(
                "zip_slip_forbidden",
                format!("path traversal '..' forbidden in save zip: {name}"),
            ));
        }
    }
    Ok(normalized)
}

#[derive(Debug, Default, Deserialize)]
#[serde(rename_all = "camelCase", default)]
struct ImportedSaveMeta {
    name: Option<String>,
    created_at_ms: Option<u64>,
    last_map: Option<String>,
    players: Vec<String>,
}

/// Safely imports a room save `.zip` archive into a brand-new `<config_dir>/saves/<new_id>/`
/// directory, rejecting path traversal, symlinks, foreign files, and invalid `h2t-graph` headers.
pub fn import_room_save(
    config_dir: &Path,
    archive_path: &Path,
    override_name: Option<&str>,
) -> H2tResult<RoomSaveInfo> {
    ensure_not_saved_games(archive_path)?;
    ensure_not_saved_games(config_dir)?;

    let validated_override = match override_name {
        Some(raw) => Some(sanitize_save_name(raw)?),
        None => None,
    };

    if !archive_path.is_file() {
        return Err(H2tError::not_found(
            "archive_not_found",
            format!("save archive was not found: {}", archive_path.display()),
        ));
    }

    let file = File::open(archive_path)?;
    let mut archive = ZipArchive::new(file)
        .map_err(|e| H2tError::validation("bad_zip", format!("invalid zip archive: {e}")))?;

    if archive.len() > MAX_SAVE_ZIP_ENTRIES {
        return Err(H2tError::security(
            "zip_too_many_entries",
            format!(
                "save zip has {} entries, limit is {MAX_SAVE_ZIP_ENTRIES}",
                archive.len()
            ),
        ));
    }

    let mut total_uncompressed: u64 = 0;
    let mut seen_files = BTreeSet::new();
    let mut meta_bytes: Option<Vec<u8>> = None;
    let mut cur_bytes: Option<Vec<u8>> = None;
    let mut prev_bytes: Option<Vec<u8>> = None;

    for idx in 0..archive.len() {
        let mut entry = archive
            .by_index(idx)
            .map_err(|e| H2tError::validation("bad_zip", format!("zip entry error: {e}")))?;
        let raw_name = entry.name().to_string();
        let normalized = validate_save_zip_entry_name(&raw_name)?;

        if let Some(mode) = entry.unix_mode() {
            if (mode & 0o170000) == 0o120000 {
                return Err(H2tError::security(
                    "zip_symlink_forbidden",
                    format!("symlink entry forbidden in save zip: {raw_name}"),
                ));
            }
        }
        if entry.is_dir() {
            continue;
        }

        if !matches!(
            normalized.as_str(),
            "save.json" | "h2tsave.cur" | "h2tsave.prev"
        ) {
            return Err(H2tError::security(
                "foreign_file_in_zip",
                format!(
                    "refusing unexpected file in save zip: {raw_name} (allowed: save.json, h2tsave.cur, h2tsave.prev)"
                ),
            ));
        }
        if !seen_files.insert(normalized.clone()) {
            return Err(H2tError::validation(
                "duplicate_zip_entry",
                format!("duplicate {normalized} entry in save zip"),
            ));
        }

        total_uncompressed = total_uncompressed.saturating_add(entry.size());
        if total_uncompressed > MAX_SAVE_ZIP_UNCOMPRESSED_BYTES {
            return Err(H2tError::security(
                "zip_bomb",
                format!(
                    "uncompressed save archive size exceeds limit {MAX_SAVE_ZIP_UNCOMPRESSED_BYTES} bytes"
                ),
            ));
        }

        let mut buf = Vec::with_capacity((entry.size() as usize).min(1024 * 1024));
        entry
            .by_ref()
            .take(MAX_SAVE_ZIP_UNCOMPRESSED_BYTES + 1)
            .read_to_end(&mut buf)?;
        if buf.len() as u64 > MAX_SAVE_ZIP_UNCOMPRESSED_BYTES {
            return Err(H2tError::security(
                "zip_bomb",
                format!(
                    "zip entry {raw_name} exceeds limit {MAX_SAVE_ZIP_UNCOMPRESSED_BYTES} bytes"
                ),
            ));
        }

        match normalized.as_str() {
            "save.json" => meta_bytes = Some(buf),
            "h2tsave.cur" => {
                if !buf.starts_with(b"h2t-graph ") {
                    return Err(H2tError::validation(
                        "invalid_h2t_save",
                        "h2tsave.cur in archive does not start with 'h2t-graph ' header",
                    ));
                }
                cur_bytes = Some(buf);
            }
            "h2tsave.prev" => {
                if !buf.starts_with(b"h2t-graph ") {
                    return Err(H2tError::validation(
                        "invalid_h2t_save",
                        "h2tsave.prev in archive does not start with 'h2t-graph ' header",
                    ));
                }
                prev_bytes = Some(buf);
            }
            _ => unreachable!(),
        }
    }

    if meta_bytes.is_none() && cur_bytes.is_none() && prev_bytes.is_none() {
        return Err(H2tError::validation(
            "empty_save_archive",
            "save zip must contain at least one of save.json, h2tsave.cur, or h2tsave.prev",
        ));
    }

    let parsed_meta = match meta_bytes {
        Some(raw) => {
            let text = std::str::from_utf8(&raw).map_err(|e| {
                H2tError::validation("invalid_save_json", format!("save.json is not UTF-8: {e}"))
            })?;
            let trimmed = text.strip_prefix('\u{feff}').unwrap_or(text);
            serde_json::from_str::<ImportedSaveMeta>(trimmed).map_err(|e| {
                H2tError::validation("invalid_save_json", format!("invalid save.json in zip: {e}"))
            })?
        }
        None => ImportedSaveMeta::default(),
    };

    let resolved_name = if let Some(name) = validated_override {
        name
    } else if let Some(raw) = parsed_meta
        .name
        .as_deref()
        .and_then(|s| sanitize_save_name(s).ok())
    {
        raw
    } else if let Some(stem) = archive_path
        .file_stem()
        .and_then(|s| s.to_str())
        .and_then(|s| sanitize_save_name(s).ok())
    {
        stem
    } else {
        DEFAULT_NEW_SAVE_NAME.to_string()
    };

    let (new_id, save_dir) = allocate_fresh_save_dir(config_dir)?;
    fs::create_dir_all(&save_dir)?;

    let write_res: H2tResult<()> = (|| {
        if let Some(cur) = &cur_bytes {
            let path = save_dir.join("h2tsave.cur");
            ensure_not_saved_games(&path)?;
            fs::write(&path, cur)?;
        }
        if let Some(prev) = &prev_bytes {
            let path = save_dir.join("h2tsave.prev");
            ensure_not_saved_games(&path)?;
            fs::write(&path, prev)?;
        }
        let ts = now_ms();
        let info = RoomSaveInfo {
            id: new_id.clone(),
            name: resolved_name,
            created_at_ms: parsed_meta.created_at_ms.filter(|&v| v > 0).unwrap_or(ts),
            updated_at_ms: ts,
            last_map: parsed_meta
                .last_map
                .map(|m| m.trim().to_string())
                .filter(|m| !m.is_empty()),
            players: parsed_meta.players,
            has_h2t_save: cur_bytes.is_some() || prev_bytes.is_some(),
            dir: save_dir.clone(),
        };
        write_save_meta(&save_dir, &info)?;
        Ok(())
    })();

    if let Err(err) = write_res {
        let _ = fs::remove_dir_all(&save_dir);
        return Err(err);
    }

    load_room_save_dir(&save_dir, &new_id)
}

fn normalize_auth_web_base_url(base_url: &str) -> H2tResult<String> {
    let trimmed = base_url.trim().trim_end_matches('/');
    if (!trimmed.starts_with("http://") && !trimmed.starts_with("https://"))
        || trimmed.chars().any(|c| c.is_whitespace() || c.is_control())
    {
        return Err(H2tError::validation_field(
            "invalid_web_url",
            "webUrl",
            format!("invalid authority authWeb base URL {base_url:?}"),
        ));
    }
    let rest = trimmed
        .strip_prefix("http://")
        .or_else(|| trimmed.strip_prefix("https://"))
        .unwrap_or("");
    if rest.is_empty() {
        return Err(H2tError::validation_field(
            "invalid_web_url",
            "webUrl",
            format!("authority authWeb URL {base_url:?} is missing host"),
        ));
    }
    Ok(trimmed.to_string())
}

fn read_bounded_json(resp: ureq::Response, endpoint: &str) -> H2tResult<serde_json::Value> {
    let mut buf = Vec::new();
    resp.into_reader()
        .take(MAX_AUTH_WEB_BODY_BYTES + 1)
        .read_to_end(&mut buf)?;
    if buf.len() as u64 > MAX_AUTH_WEB_BODY_BYTES {
        return Err(H2tError::Bridge(format!(
            "authority {endpoint} response exceeded {MAX_AUTH_WEB_BODY_BYTES} byte limit"
        )));
    }
    serde_json::from_slice(&buf).map_err(|e| {
        H2tError::Bridge(format!(
            "invalid JSON response from authority {endpoint}: {e}"
        ))
    })
}

fn map_ureq_error(err: ureq::Error, endpoint: &str) -> H2tError {
    match err {
        ureq::Error::Status(code, r) => {
            let mut err_body = String::new();
            let _ = r.into_reader().take(4096).read_to_string(&mut err_body);
            H2tError::Bridge(format!(
                "authority {endpoint} returned HTTP {code}: {}",
                err_body.trim()
            ))
        }
        ureq::Error::Transport(t) => {
            H2tError::Bridge(format!("authority {endpoint} request failed: {t}"))
        }
    }
}

fn non_empty_str(val: Option<&serde_json::Value>) -> Option<String> {
    val.and_then(|v| v.as_str())
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .map(ToString::to_string)
}

fn json_string_or_number(val: Option<&serde_json::Value>) -> Option<String> {
    let v = val?;
    if let Some(s) = v.as_str() {
        let trimmed = s.trim();
        if !trimmed.is_empty() {
            return Some(trimmed.to_string());
        }
    } else if let Some(n) = v.as_u64() {
        return Some(n.to_string());
    } else if let Some(n) = v.as_i64() {
        return Some(n.to_string());
    }
    None
}

fn post_auth_web_cmd(base_url: &str, cmd: &str) -> H2tResult<serde_json::Value> {
    let trimmed_base = normalize_auth_web_base_url(base_url)?;
    let url = format!("{trimmed_base}/api/cmd");
    let body_str = serde_json::to_string(&serde_json::json!({ "cmd": cmd }))
        .map_err(|e| H2tError::Bridge(format!("failed serializing /api/cmd payload: {e}")))?;

    let resp = ureq::post(&url)
        .set("Content-Type", "application/json")
        .set("Origin", &trimmed_base)
        .timeout(Duration::from_secs(AUTH_WEB_TIMEOUT_SECS))
        .send_string(&body_str)
        .map_err(|e| map_ureq_error(e, "/api/cmd"))?;

    read_bounded_json(resp, "/api/cmd")
}

/// Queries `GET {base_url}/api/status` on a running authority's `authWeb` server and extracts
/// `h2tSave` and room presence metadata.
pub fn fetch_live_save_status(base_url: &str) -> H2tResult<LiveSaveStatus> {
    let trimmed_base = normalize_auth_web_base_url(base_url)?;
    let url = format!("{trimmed_base}/api/status");
    let resp = ureq::get(&url)
        .timeout(Duration::from_secs(AUTH_WEB_TIMEOUT_SECS))
        .call()
        .map_err(|e| map_ureq_error(e, "/api/status"))?;
    let json = read_bounded_json(resp, "/api/status")?;

    let h2t_save = json.get("h2tSave").ok_or_else(|| {
        H2tError::Bridge("authority /api/status response is missing 'h2tSave' object".to_string())
    })?;
    if !h2t_save.is_object() {
        return Err(H2tError::Bridge(
            "authority /api/status 'h2tSave' field is not a JSON object".to_string(),
        ));
    }

    let last = h2t_save
        .get("last")
        .filter(|v| v.is_object())
        .and_then(|v| serde_json::from_value::<LiveSaveSnapshot>(v.clone()).ok());
    let restore = h2t_save
        .get("restore")
        .filter(|v| v.is_object())
        .and_then(|v| serde_json::from_value::<LiveSaveRestoreInfo>(v.clone()).ok());
    let players = h2t_save
        .get("players")
        .and_then(|v| v.as_array())
        .map(|arr| {
            arr.iter()
                .filter_map(|item| item.as_str().map(str::trim).filter(|s| !s.is_empty()))
                .map(ToString::to_string)
                .collect()
        })
        .unwrap_or_default();

    Ok(LiveSaveStatus {
        ok: true,
        web_url: trimmed_base,
        room_name: non_empty_str(json.pointer("/room/name")),
        room_id: json_string_or_number(json.pointer("/room/id")),
        online_count: json
            .get("onlineCount")
            .and_then(|v| v.as_u64())
            .unwrap_or(0),
        dir: non_empty_str(h2t_save.get("dir")),
        saves: h2t_save.get("saves").and_then(|v| v.as_u64()).unwrap_or(0),
        error: non_empty_str(h2t_save.get("error")),
        last_map: non_empty_str(h2t_save.get("lastMap")),
        players,
        last,
        restore,
        line: non_empty_str(h2t_save.get("line")),
    })
}

/// Triggers an immediate `h2tsave now [map]` snapshot via `POST {base_url}/api/cmd`.
pub fn trigger_live_save_now(base_url: &str, map: Option<&str>) -> H2tResult<LiveSaveCmdResult> {
    let cmd = match map {
        Some(raw) => {
            if raw.is_empty() || raw.chars().any(|c| c.is_whitespace() || c.is_control()) {
                return Err(H2tError::validation_field(
                    "invalid_map",
                    "map",
                    format!("invalid map name {raw:?}: must be non-empty without whitespace or control characters"),
                ));
            }
            format!("h2tsave now {raw}")
        }
        None => "h2tsave now".to_string(),
    };

    let json = post_auth_web_cmd(base_url, &cmd)?;
    let ok = json.get("ok").and_then(|v| v.as_bool()).unwrap_or(false);
    let lines = json
        .get("lines")
        .and_then(|v| v.as_array())
        .map(|arr| {
            arr.iter()
                .filter_map(|v| v.as_str().map(ToString::to_string))
                .collect()
        })
        .unwrap_or_default();

    let h2t_save = json.pointer("/status/h2tSave");
    let seq = h2t_save
        .and_then(|s| s.pointer("/last/seq").or_else(|| s.get("seq")))
        .and_then(|v| v.as_u64());
    let bytes = h2t_save
        .and_then(|s| s.pointer("/last/bytes").or_else(|| s.get("bytes")))
        .and_then(|v| v.as_u64());
    let saved_map = h2t_save.and_then(|s| {
        non_empty_str(s.pointer("/last/map"))
            .or_else(|| non_empty_str(s.get("map")))
            .or_else(|| non_empty_str(s.get("lastMap")))
    });
    let world = h2t_save
        .and_then(|s| non_empty_str(s.pointer("/last/world")).or_else(|| non_empty_str(s.get("world"))));
    let players = h2t_save
        .and_then(|s| s.pointer("/last/players").or_else(|| s.get("players")))
        .and_then(|v| v.as_u64());
    let line = h2t_save.and_then(|s| non_empty_str(s.get("line")));

    Ok(LiveSaveCmdResult {
        ok,
        lines,
        seq,
        bytes,
        map: saved_map,
        world,
        players,
        line,
    })
}

/// Queries live world and per-player save digests via `POST {base_url}/api/cmd` (`h2tsave digests`).
pub fn fetch_live_save_digests(base_url: &str) -> H2tResult<LiveSaveDigests> {
    let json = post_auth_web_cmd(base_url, "h2tsave digests")?;
    let ok = json.get("ok").and_then(|v| v.as_bool()).unwrap_or(false);
    let lines: Vec<String> = json
        .get("lines")
        .and_then(|v| v.as_array())
        .map(|arr| {
            arr.iter()
                .filter_map(|v| v.as_str().map(ToString::to_string))
                .collect()
        })
        .unwrap_or_default();

    let mut world: Option<String> = None;
    let mut players = BTreeMap::new();
    for line in &lines {
        let trimmed = line.trim();
        if let Some(hex) = trimmed.strip_prefix("world=") {
            let hex = hex.trim();
            if !hex.is_empty() {
                world = Some(hex.to_string());
            }
        } else if let Some(rest) = trimmed.strip_prefix("player ") {
            if let Some((name, hex)) = rest.rsplit_once('=') {
                let clean_name = name.trim();
                let clean_hex = hex.trim();
                if !clean_name.is_empty() && !clean_hex.is_empty() {
                    players.insert(clean_name.to_string(), clean_hex.to_string());
                }
            }
        }
    }

    Ok(LiveSaveDigests {
        ok,
        world,
        players,
        lines,
    })
}
