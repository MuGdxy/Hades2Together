//! D135: Per-room co-op world save management (`<config_dir>/saves/<save_id>/`).
//!
//! Stores isolated `h2tsave.cur` / `h2tsave.prev` snapshots and lightweight `save.json`
//! metadata under `<config_dir>/saves/` so each co-op room can create or resume a
//! dedicated multiplayer world without ever touching retail `Saved Games\Hades II`.

use std::fs::{self, File};
use std::io::{BufRead, BufReader};
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicU64, Ordering};
use std::time::{SystemTime, UNIX_EPOCH};

use serde::{Deserialize, Serialize};

use crate::config::ensure_not_saved_games;
use crate::error::{H2tError, H2tResult};

pub const SAVES_SUBDIR: &str = "saves";
pub const SAVE_META_FILE_NAME: &str = "save.json";
pub const DEFAULT_NEW_SAVE_NAME: &str = "Co-op World 1";
const MAX_SAVE_ID_LEN: usize = 48;
const MAX_SAVE_NAME_CHARS: usize = 48;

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
