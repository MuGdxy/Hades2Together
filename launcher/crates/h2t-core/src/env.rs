use std::fs;
use std::path::{Path, PathBuf};

use serde::{Deserialize, Serialize};

use crate::error::H2tResult;
use crate::HADES2_STEAM_APP_ID;

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
pub struct GameDetection {
    pub platform: String,
    pub found: bool,
    pub source: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub game_dir: Option<PathBuf>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub ship_dir: Option<PathBuf>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub executable: Option<PathBuf>,
    pub has_steam_api: bool,
    pub has_mod_loader: bool,
    pub has_h2t_plugin: bool,
    pub searched_paths: Vec<PathBuf>,
    pub steam_app_id: u32,
}

/// Parses Steam `libraryfolders.vdf` (both modern `"path"` format and legacy numeric entries).
pub fn parse_library_folders_vdf(content: &str) -> Vec<PathBuf> {
    let mut results = Vec::new();
    for line in content.lines() {
        let trimmed = line.trim();
        if trimmed.is_empty() || trimmed.starts_with("//") {
            continue;
        }
        let tokens = extract_quoted_tokens(trimmed);
        if tokens.len() >= 2 {
            let key = tokens[0].as_str();
            let val = unescape_vdf(&tokens[1]);
            let is_path_key = key.eq_ignore_ascii_case("path");
            let is_legacy_index =
                !key.is_empty() && key.chars().all(|c| c.is_ascii_digit()) && looks_like_path(&val);
            if is_path_key || is_legacy_index {
                let p = PathBuf::from(val);
                if !results.contains(&p) {
                    results.push(p);
                }
            }
        }
    }
    results
}

fn looks_like_path(s: &str) -> bool {
    s.contains('\\') || s.contains('/') || (s.len() >= 2 && s.as_bytes()[1] == b':')
}

fn extract_quoted_tokens(line: &str) -> Vec<String> {
    let mut out = Vec::new();
    let mut chars = line.chars().peekable();
    while let Some(c) = chars.next() {
        if c == '"' {
            let mut buf = String::new();
            while let Some(inner) = chars.next() {
                if inner == '\\' {
                    if let Some(&next) = chars.peek() {
                        buf.push('\\');
                        buf.push(next);
                        chars.next();
                    } else {
                        buf.push('\\');
                    }
                } else if inner == '"' {
                    break;
                } else {
                    buf.push(inner);
                }
            }
            out.push(buf);
        }
    }
    out
}

fn unescape_vdf(raw: &str) -> String {
    let mut out = String::with_capacity(raw.len());
    let mut chars = raw.chars().peekable();
    while let Some(c) = chars.next() {
        if c == '\\' {
            match chars.peek() {
                Some('\\') => {
                    out.push('\\');
                    chars.next();
                }
                Some('"') => {
                    out.push('"');
                    chars.next();
                }
                _ => out.push('\\'),
            }
        } else {
            out.push(c);
        }
    }
    out
}

/// Inspects a candidate Hades II install folder (either game root or `Ship` folder).
pub fn inspect_game_dir(candidate: &Path) -> Option<GameDetection> {
    let (game_dir, ship_dir, exe) = resolve_game_layout(candidate)?;
    let has_steam_api = ship_dir.join("steam_api64.dll").is_file()
        || game_dir.join("steam_api64.dll").is_file()
        || ship_dir.join("libsteam_api.dylib").is_file();
    let has_mod_loader = ship_dir.join("d3d12.dll").is_file()
        || ship_dir.join("ReturnOfModding").is_dir()
        || game_dir.join("ReturnOfModding").is_dir();
    let has_h2t_plugin = ship_dir
        .join("ReturnOfModding")
        .join("plugins")
        .join("MuGdxy-Hades2Together")
        .is_dir()
        || game_dir
            .join("ReturnOfModding")
            .join("plugins")
            .join("MuGdxy-Hades2Together")
            .is_dir();

    Some(GameDetection {
        platform: current_platform().to_string(),
        found: true,
        source: "inspected".to_string(),
        game_dir: Some(game_dir),
        ship_dir: Some(ship_dir),
        executable: Some(exe),
        has_steam_api,
        has_mod_loader,
        has_h2t_plugin,
        searched_paths: vec![candidate.to_path_buf()],
        steam_app_id: HADES2_STEAM_APP_ID,
    })
}

fn resolve_game_layout(candidate: &Path) -> Option<(PathBuf, PathBuf, PathBuf)> {
    if !candidate.exists() {
        return None;
    }
    let ship_exe = candidate.join("Ship").join("Hades2.exe");
    if ship_exe.is_file() {
        return Some((
            candidate.to_path_buf(),
            candidate.join("Ship"),
            ship_exe,
        ));
    }
    let direct_exe = candidate.join("Hades2.exe");
    if direct_exe.is_file() {
        let game_root = if candidate
            .file_name()
            .and_then(|n| n.to_str())
            .map(|n| n.eq_ignore_ascii_case("Ship"))
            .unwrap_or(false)
        {
            candidate
                .parent()
                .map(Path::to_path_buf)
                .unwrap_or_else(|| candidate.to_path_buf())
        } else {
            candidate.to_path_buf()
        };
        return Some((game_root, candidate.to_path_buf(), direct_exe));
    }
    // macOS bundle or Linux/Proton layout fallback
    let mac_exe = candidate
        .join("Hades2.app")
        .join("Contents")
        .join("MacOS")
        .join("Hades2");
    if mac_exe.is_file() {
        return Some((candidate.to_path_buf(), candidate.to_path_buf(), mac_exe));
    }
    None
}

pub fn current_platform() -> &'static str {
    if cfg!(target_os = "windows") {
        "windows"
    } else if cfg!(target_os = "macos") {
        "macos"
    } else if cfg!(target_os = "linux") {
        "linux"
    } else {
        std::env::consts::OS
    }
}

/// Collects candidate Steam root paths for the current OS (plus optional registry lookup on Windows).
pub fn candidate_steam_roots() -> Vec<PathBuf> {
    let mut roots = Vec::new();
    let mut push_unique = |p: PathBuf| {
        if !p.as_os_str().is_empty() && !roots.contains(&p) {
            roots.push(p);
        }
    };

    if let Ok(env_steam) = std::env::var("STEAM_DIR") {
        push_unique(PathBuf::from(env_steam));
    }

    #[cfg(target_os = "windows")]
    {
        if let Some(reg_path) = query_windows_steam_registry() {
            push_unique(reg_path);
        }
        push_unique(PathBuf::from(r"C:\Program Files (x86)\Steam"));
        push_unique(PathBuf::from(r"C:\Program Files\Steam"));
        push_unique(PathBuf::from(r"D:\Steam"));
        push_unique(PathBuf::from(r"D:\SteamLibrary"));
        push_unique(PathBuf::from(r"E:\SteamLibrary"));
    }

    #[cfg(target_os = "linux")]
    {
        if let Ok(home) = std::env::var("HOME") {
            let h = PathBuf::from(home);
            push_unique(h.join(".local/share/Steam"));
            push_unique(h.join(".steam/steam"));
            push_unique(h.join(".steam/root"));
            push_unique(h.join(".var/app/com.valvesoftware.Steam/.local/share/Steam"));
        }
    }

    #[cfg(target_os = "macos")]
    {
        if let Ok(home) = std::env::var("HOME") {
            let h = PathBuf::from(home);
            push_unique(h.join("Library/Application Support/Steam"));
        }
    }

    roots
}

#[cfg(target_os = "windows")]
fn query_windows_steam_registry() -> Option<PathBuf> {
    use std::os::windows::process::CommandExt;
    use std::process::{Command, Stdio};
    const CREATE_NO_WINDOW: u32 = 0x0800_0000;

    let queries = [
        (r"HKCU\Software\Valve\Steam", "SteamPath"),
        (r"HKLM\SOFTWARE\WOW6432Node\Valve\Steam", "InstallPath"),
    ];
    for (key, value) in queries {
        if let Ok(output) = Command::new("reg")
            .creation_flags(CREATE_NO_WINDOW)
            .args(["query", key, "/v", value])
            .stdin(Stdio::null())
            .stderr(Stdio::null())
            .output()
        {
            if output.status.success() {
                let text = String::from_utf8_lossy(&output.stdout);
                for line in text.lines() {
                    if line.contains(value) && line.contains("REG_SZ") {
                        if let Some(idx) = line.find("REG_SZ") {
                            let path_str = line[idx + "REG_SZ".len()..].trim();
                            if !path_str.is_empty() {
                                return Some(PathBuf::from(path_str.replace('/', "\\")));
                            }
                        }
                    }
                }
            }
        }
    }
    None
}

/// Detects the Hades II installation across Windows, Linux/Steam Deck, and macOS.
pub fn detect_game_installation(
    override_dir: Option<&Path>,
    configured_dir: Option<&Path>,
) -> H2tResult<GameDetection> {
    let mut searched = Vec::new();

    if let Some(ov) = override_dir {
        searched.push(ov.to_path_buf());
        if let Some(mut det) = inspect_game_dir(ov) {
            det.source = "cli-override".to_string();
            det.searched_paths = searched;
            return Ok(det);
        }
        return Ok(GameDetection {
            platform: current_platform().to_string(),
            found: false,
            source: "cli-override".to_string(),
            game_dir: Some(ov.to_path_buf()),
            ship_dir: None,
            executable: None,
            has_steam_api: false,
            has_mod_loader: false,
            has_h2t_plugin: false,
            searched_paths: searched,
            steam_app_id: HADES2_STEAM_APP_ID,
        });
    }

    if let Some(cfg_dir) = configured_dir {
        searched.push(cfg_dir.to_path_buf());
        if let Some(mut det) = inspect_game_dir(cfg_dir) {
            det.source = "config".to_string();
            det.searched_paths = searched;
            return Ok(det);
        }
    }

    let steam_roots = candidate_steam_roots();
    let mut libraries = Vec::new();
    for root in &steam_roots {
        if !libraries.contains(root) {
            libraries.push(root.clone());
        }
        let vdf_path = root.join("steamapps").join("libraryfolders.vdf");
        if let Ok(text) = fs::read_to_string(&vdf_path) {
            for lib in parse_library_folders_vdf(&text) {
                if !libraries.contains(&lib) {
                    libraries.push(lib);
                }
            }
        }
    }

    for lib in libraries {
        let candidate = lib.join("steamapps").join("common").join("Hades II");
        searched.push(candidate.clone());
        if let Some(mut det) = inspect_game_dir(&candidate) {
            det.source = "steam-auto".to_string();
            det.searched_paths = searched;
            return Ok(det);
        }
    }

    Ok(GameDetection {
        platform: current_platform().to_string(),
        found: false,
        source: "not-found".to_string(),
        game_dir: None,
        ship_dir: None,
        executable: None,
        has_steam_api: false,
        has_mod_loader: false,
        has_h2t_plugin: false,
        searched_paths: searched,
        steam_app_id: HADES2_STEAM_APP_ID,
    })
}
