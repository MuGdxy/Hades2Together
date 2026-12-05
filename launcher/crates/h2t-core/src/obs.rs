use std::fs::{self, File};
use std::io::{Read, Write};
use std::path::{Path, PathBuf};
use std::process::{Child, Command, Stdio};
use std::time::{Duration, Instant};

use serde::{Deserialize, Serialize};

use crate::config::{ensure_not_saved_games, RecordingConfig};
use crate::env::{candidate_steam_roots, parse_library_folders_vdf};
use crate::error::{H2tError, H2tResult};
use crate::LAUNCHER_VERSION;

pub const OBS_DOWNLOAD_PAGE_URL: &str = "https://obsproject.com/download";
pub const OBS_RELEASES_API_URL: &str =
    "https://api.github.com/repos/obsproject/obs-studio/releases/latest";
pub const LAUNCHER_OBS_PROFILE: &str = "H2T-Launcher";
pub const LAUNCHER_OBS_COLLECTION: &str = "H2T-Launcher";
pub const LAUNCHER_OBS_SCENE: &str = "H2T-Launcher";

const OBS_EXE_NAME: &str = "obs64.exe";
const MAX_OBS_INSTALLER_BYTES: u64 = 512 * 1024 * 1024;
const DOWNLOAD_CHUNK_BYTES: usize = 64 * 1024;

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
pub struct ObsDetection {
    pub installed: bool,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub obs_exe: Option<PathBuf>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub install_dir: Option<PathBuf>,
    pub winget_available: bool,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
pub struct ObsLaunchSpec {
    pub program: PathBuf,
    pub current_dir: PathBuf,
    pub args: Vec<String>,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
pub struct ObsStatusReport {
    pub installed: bool,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub obs_exe: Option<PathBuf>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub install_dir: Option<PathBuf>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub output_dir: Option<PathBuf>,
    pub download_url: String,
    pub winget_available: bool,
    pub auto_record: bool,
    pub minimize_to_tray: bool,
    pub auto_stop_on_exit: bool,
    pub recording: bool,
    pub installing: bool,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub progress_pct: Option<u8>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub status_message: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub error: Option<String>,
}

#[derive(Debug, Clone, Default)]
pub struct ObsProbeEnv {
    pub env_obs_exe: Option<PathBuf>,
    pub candidate_exes: Vec<PathBuf>,
    pub registry_exes: Vec<PathBuf>,
    pub path_dirs: Vec<PathBuf>,
    pub winget_available: Option<bool>,
}

impl ObsProbeEnv {
    pub fn from_system() -> Self {
        let env_obs_exe = std::env::var("H2T_OBS_EXE")
            .ok()
            .map(|s| s.trim().to_string())
            .filter(|s| !s.is_empty())
            .map(PathBuf::from);

        let mut candidate_exes = Vec::new();
        let mut push_unique = |p: PathBuf| {
            if !p.as_os_str().is_empty() && !candidate_exes.contains(&p) {
                candidate_exes.push(p);
            }
        };

        #[cfg(target_os = "windows")]
        {
            push_unique(PathBuf::from(
                r"C:\Program Files\obs-studio\bin\64bit\obs64.exe",
            ));
            push_unique(PathBuf::from(
                r"C:\Program Files (x86)\obs-studio\bin\64bit\obs64.exe",
            ));
            if let Ok(pf) = std::env::var("PROGRAMFILES") {
                let trimmed = pf.trim();
                if !trimmed.is_empty() {
                    push_unique(
                        PathBuf::from(trimmed)
                            .join("obs-studio")
                            .join("bin")
                            .join("64bit")
                            .join(OBS_EXE_NAME),
                    );
                }
            }
            if let Ok(local) = std::env::var("LOCALAPPDATA") {
                let trimmed = local.trim();
                if !trimmed.is_empty() {
                    push_unique(
                        PathBuf::from(trimmed)
                            .join("Programs")
                            .join("obs-studio")
                            .join("bin")
                            .join("64bit")
                            .join(OBS_EXE_NAME),
                    );
                }
            }
            push_unique(PathBuf::from(
                r"C:\Program Files (x86)\Steam\steamapps\common\OBS Studio\bin\64bit\obs64.exe",
            ));
            drop(push_unique);

            let fast_found = env_obs_exe.as_deref().is_some_and(Path::is_file)
                || candidate_exes.iter().any(|p| p.is_file());
            if !fast_found {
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
                    let p = lib
                        .join("steamapps")
                        .join("common")
                        .join("OBS Studio")
                        .join("bin")
                        .join("64bit")
                        .join(OBS_EXE_NAME);
                    if !p.as_os_str().is_empty() && !candidate_exes.contains(&p) {
                        candidate_exes.push(p);
                    }
                }
            }
        }

        let fast_found = env_obs_exe.as_deref().is_some_and(Path::is_file)
            || candidate_exes.iter().any(|p| p.is_file());
        let registry_exes = if fast_found {
            Vec::new()
        } else {
            query_windows_obs_registry()
        };

        let mut path_dirs = Vec::new();
        if let Some(path_var) = std::env::var_os("PATH") {
            for dir in std::env::split_paths(&path_var) {
                if !dir.as_os_str().is_empty() && !path_dirs.contains(&dir) {
                    path_dirs.push(dir);
                }
            }
        }

        Self {
            env_obs_exe,
            candidate_exes,
            registry_exes,
            path_dirs,
            winget_available: Some(detect_winget()),
        }
    }
}

#[cfg(target_os = "windows")]
fn query_windows_obs_registry() -> Vec<PathBuf> {
    use std::os::windows::process::CommandExt;
    const CREATE_NO_WINDOW: u32 = 0x0800_0000;

    let mut out = Vec::new();
    let keys = [
        r"HKLM\SOFTWARE\OBS Studio",
        r"HKLM\SOFTWARE\WOW6432Node\OBS Studio",
    ];
    for key in keys {
        let Ok(output) = Command::new("reg")
            .creation_flags(CREATE_NO_WINDOW)
            .args(["query", key, "/ve"])
            .stdin(Stdio::null())
            .stderr(Stdio::null())
            .output()
        else {
            continue;
        };
        if !output.status.success() {
            continue;
        }
        let text = String::from_utf8_lossy(&output.stdout);
        for line in text.lines() {
            if let Some(idx) = line.find("REG_SZ") {
                let raw_val = line[idx + "REG_SZ".len()..].trim();
                if !raw_val.is_empty() {
                    let exe = PathBuf::from(raw_val)
                        .join("bin")
                        .join("64bit")
                        .join(OBS_EXE_NAME);
                    if !out.contains(&exe) {
                        out.push(exe);
                    }
                }
            }
        }
    }
    out
}

#[cfg(not(target_os = "windows"))]
fn query_windows_obs_registry() -> Vec<PathBuf> {
    Vec::new()
}

pub fn detect_winget() -> bool {
    #[cfg(target_os = "windows")]
    {
        if let Some(path_var) = std::env::var_os("PATH") {
            for dir in std::env::split_paths(&path_var) {
                if dir.join("winget.exe").is_file() {
                    return true;
                }
            }
        }
        if let Ok(local) = std::env::var("LOCALAPPDATA") {
            let trimmed = local.trim();
            if !trimmed.is_empty() {
                let app_alias = PathBuf::from(trimmed)
                    .join("Microsoft")
                    .join("WindowsApps")
                    .join("winget.exe");
                if app_alias.is_file() {
                    return true;
                }
            }
        }
        false
    }
    #[cfg(not(target_os = "windows"))]
    {
        false
    }
}

fn resolve_obs_exe_candidate(path: &Path) -> Option<PathBuf> {
    if path.as_os_str().is_empty() {
        return None;
    }
    if path.is_file() {
        return Some(path.to_path_buf());
    }
    let direct = path.join(OBS_EXE_NAME);
    if direct.is_file() {
        return Some(direct);
    }
    let nested = path.join("bin").join("64bit").join(OBS_EXE_NAME);
    if nested.is_file() {
        return Some(nested);
    }
    None
}

fn derive_obs_install_dir(obs_exe: &Path) -> Option<PathBuf> {
    let bin64 = obs_exe.parent()?;
    let is_64bit = bin64
        .file_name()
        .and_then(|n| n.to_str())
        .map(|n| n.eq_ignore_ascii_case("64bit"))
        .unwrap_or(false);
    if is_64bit {
        if let Some(bin_dir) = bin64.parent() {
            let is_bin = bin_dir
                .file_name()
                .and_then(|n| n.to_str())
                .map(|n| n.eq_ignore_ascii_case("bin"))
                .unwrap_or(false);
            if is_bin {
                if let Some(root) = bin_dir.parent() {
                    return Some(root.to_path_buf());
                }
            }
        }
    }
    Some(bin64.to_path_buf())
}

pub fn detect_obs_with_env(cfg: &RecordingConfig, probe: &ObsProbeEnv) -> ObsDetection {
    let winget_available = probe.winget_available.unwrap_or_else(detect_winget);

    let mut found: Option<PathBuf> = None;

    // 1. Explicit config override
    if let Some(cfg_path) = cfg.obs_path.as_deref() {
        found = resolve_obs_exe_candidate(cfg_path);
    }

    // 2. H2T_OBS_EXE environment override
    if found.is_none() {
        if let Some(env_path) = probe.env_obs_exe.as_deref() {
            found = resolve_obs_exe_candidate(env_path);
        }
    }

    // 3. Standard Windows & Steam candidate paths
    if found.is_none() {
        for cand in &probe.candidate_exes {
            if let Some(exe) = resolve_obs_exe_candidate(cand) {
                found = Some(exe);
                break;
            }
        }
    }

    // 4. Windows registry paths
    if found.is_none() {
        for reg_cand in &probe.registry_exes {
            if let Some(exe) = resolve_obs_exe_candidate(reg_cand) {
                found = Some(exe);
                break;
            }
        }
    }

    // 5. PATH lookup
    if found.is_none() {
        for dir in &probe.path_dirs {
            let cand = dir.join(OBS_EXE_NAME);
            if cand.is_file() {
                found = Some(cand);
                break;
            }
        }
    }

    let install_dir = found.as_deref().and_then(derive_obs_install_dir);
    ObsDetection {
        installed: found.is_some(),
        obs_exe: found,
        install_dir,
        winget_available,
    }
}

pub fn detect_obs(cfg: &RecordingConfig) -> ObsDetection {
    detect_obs_with_env(cfg, &ObsProbeEnv::from_system())
}

/// Builds the launch specification for OBS Studio.
///
/// Crucial on Windows: `current_dir` MUST be `obs_exe.parent()` (`...\bin\64bit`),
/// otherwise OBS fails with `Failed to find locale/en-US.ini`.
pub fn build_obs_launch_spec(obs_exe: &Path, cfg: &RecordingConfig) -> H2tResult<ObsLaunchSpec> {
    if obs_exe.as_os_str().is_empty() {
        return Err(H2tError::validation_field(
            "invalid_obs_path",
            "obsPath",
            "OBS executable path cannot be empty",
        ));
    }
    let current_dir = obs_exe
        .parent()
        .filter(|p| !p.as_os_str().is_empty())
        .ok_or_else(|| {
            H2tError::validation_field(
                "invalid_obs_path",
                "obsPath",
                format!(
                    "OBS executable path must have a parent directory (e.g. bin\\64bit): {}",
                    obs_exe.display()
                ),
            )
        })?
        .to_path_buf();

    let mut args = vec![
        "--collection".to_string(),
        LAUNCHER_OBS_COLLECTION.to_string(),
        "--profile".to_string(),
        LAUNCHER_OBS_PROFILE.to_string(),
        "--scene".to_string(),
        LAUNCHER_OBS_SCENE.to_string(),
        "--startrecording".to_string(),
        "--disable-updater".to_string(),
        "--disable-shutdown-check".to_string(),
        "--multi".to_string(),
    ];
    if cfg.minimize_to_tray {
        args.push("--minimize-to-tray".to_string());
    }

    Ok(ObsLaunchSpec {
        program: obs_exe.to_path_buf(),
        current_dir,
        args,
    })
}

fn launcher_obs_mic_device_json() -> serde_json::Value {
    const MIC_UUID: &str = "f0a7e4a1-2b4d-4c8e-9a10-100000000004";
    serde_json::json!({
        "prev_ver": 537001986,
        "name": "Mic/Aux",
        "uuid": MIC_UUID,
        "id": "wasapi_input_capture",
        "versioned_id": "wasapi_input_capture",
        "settings": {
            "device_id": "default"
        },
        "mixers": 255,
        "sync": 0,
        "flags": 0,
        "volume": 1.0,
        "balance": 0.5,
        "enabled": true,
        "muted": false,
        "push-to-mute": false,
        "push-to-mute-delay": 0,
        "push-to-talk": false,
        "push-to-talk-delay": 0,
        "hotkeys": {
            "libobs.mute": [],
            "libobs.unmute": [],
            "libobs.push-to-mute": [],
            "libobs.push-to-talk": []
        },
        "deinterlace_mode": 0,
        "deinterlace_field_order": 0,
        "monitoring_type": 0,
        "private_settings": {}
    })
}

fn launcher_obs_desktop_audio_json() -> serde_json::Value {
    const AUDIO_UUID: &str = "f0a7e4a1-2b4d-4c8e-9a10-100000000003";
    serde_json::json!({
        "prev_ver": 537001986,
        "name": "Desktop Audio",
        "uuid": AUDIO_UUID,
        "id": "wasapi_output_capture",
        "versioned_id": "wasapi_output_capture",
        "settings": {
            "device_id": "default"
        },
        "mixers": 255,
        "sync": 0,
        "flags": 0,
        "volume": 1.0,
        "balance": 0.5,
        "enabled": true,
        "muted": false,
        "push-to-mute": false,
        "push-to-mute-delay": 0,
        "push-to-talk": false,
        "push-to-talk-delay": 0,
        "hotkeys": {
            "libobs.mute": [],
            "libobs.unmute": [],
            "libobs.push-to-mute": [],
            "libobs.push-to-talk": []
        },
        "deinterlace_mode": 0,
        "deinterlace_field_order": 0,
        "monitoring_type": 0,
        "private_settings": {}
    })
}

fn launcher_obs_scene_json() -> serde_json::Value {
    const GAME_UUID: &str = "f0a7e4a1-2b4d-4c8e-9a10-100000000001";
    const SCENE_UUID: &str = "f0a7e4a1-2b4d-4c8e-9a10-100000000002";
    let game_source = serde_json::json!({
        "prev_ver": 537001986,
        "name": "Hades II Game",
        "uuid": GAME_UUID,
        "id": "window_capture",
        "versioned_id": "window_capture",
        "settings": {
            "window": "Hades II:TheForge:Hades2.exe",
            "method": 2,
            "priority": 2,
            "client_area": true,
            "cursor": false,
            "capture_audio": false
        },
        "mixers": 0,
        "sync": 0,
        "flags": 0,
        "volume": 1.0,
        "balance": 0.5,
        "enabled": true,
        "muted": false,
        "push-to-mute": false,
        "push-to-mute-delay": 0,
        "push-to-talk": false,
        "push-to-talk-delay": 0,
        "hotkeys": {},
        "deinterlace_mode": 0,
        "deinterlace_field_order": 0,
        "monitoring_type": 0,
        "private_settings": {}
    });
    let scene_source = serde_json::json!({
        "prev_ver": 537001986,
        "name": LAUNCHER_OBS_SCENE,
        "uuid": SCENE_UUID,
        "id": "scene",
        "versioned_id": "scene",
        "settings": {
            "id_counter": 1,
            "custom_size": false,
            "items": [
                {
                    "name": "Hades II Game",
                    "source_uuid": GAME_UUID,
                    "visible": true,
                    "locked": false,
                    "rot": 0.0,
                    "scale_ref": { "x": 1920.0, "y": 1080.0 },
                    "align": 5,
                    "bounds_type": 2,
                    "bounds_align": 0,
                    "bounds_crop": false,
                    "crop_left": 0,
                    "crop_top": 0,
                    "crop_right": 0,
                    "crop_bottom": 0,
                    "id": 1,
                    "group_item_backup": false,
                    "pos": { "x": 0.0, "y": 0.0 },
                    "scale": { "x": 1.0, "y": 1.0 },
                    "bounds": { "x": 1920.0, "y": 1080.0 },
                    "scale_filter": "disable",
                    "blend_method": "default",
                    "blend_type": "normal",
                    "show_transition": { "duration": 0 },
                    "hide_transition": { "duration": 0 },
                    "private_settings": {}
                }
            ]
        },
        "mixers": 0,
        "sync": 0,
        "flags": 0,
        "volume": 1.0,
        "balance": 0.5,
        "enabled": true,
        "muted": false,
        "push-to-mute": false,
        "push-to-mute-delay": 0,
        "push-to-talk": false,
        "push-to-talk-delay": 0,
        "hotkeys": {
            "OBSBasic.SelectScene": [],
            "libobs.show_scene_item.1": [],
            "libobs.hide_scene_item.1": []
        },
        "deinterlace_mode": 0,
        "deinterlace_field_order": 0,
        "monitoring_type": 0,
        "canvas_uuid": "6c69626f-6273-4c00-9d88-c5136d61696e",
        "private_settings": {}
    });
    serde_json::json!({
        "name": LAUNCHER_OBS_COLLECTION,
        "DesktopAudioDevice1": launcher_obs_desktop_audio_json(),
        "AuxAudioDevice1": launcher_obs_mic_device_json(),
        "sources": [game_source, scene_source],
        "groups": [],
        "scene_order": [
            { "name": LAUNCHER_OBS_SCENE }
        ],
        "current_scene": LAUNCHER_OBS_SCENE,
        "current_program_scene": LAUNCHER_OBS_SCENE,
        "canvases": [],
        "current_transition": "Fade",
        "transition_duration": 300,
        "transitions": [],
        "quick_transitions": [],
        "saved_projectors": [],
        "preview_locked": false,
        "scaling_enabled": false,
        "modules": {},
        "resolution": { "x": 1920, "y": 1080 },
        "version": 2
    })
}

fn scene_json_has_non_empty_scene(text: &str, scene_name: &str) -> bool {
    let Ok(val) = serde_json::from_str::<serde_json::Value>(text) else {
        return false;
    };
    let Some(sources) = val.get("sources").and_then(|s| s.as_array()) else {
        return false;
    };
    sources.iter().any(|src| {
        src.get("id").and_then(|v| v.as_str()) == Some("scene")
            && src.get("name").and_then(|v| v.as_str()) == Some(scene_name)
            && src
                .get("settings")
                .and_then(|s| s.get("items"))
                .and_then(|i| i.as_array())
                .is_some_and(|items| !items.is_empty())
    })
}

fn launcher_obs_profile_ini(output_dir: &Path) -> String {
    let escaped = output_dir.to_string_lossy().replace('\\', "/");
    format!(
        "[General]\n\
Name={LAUNCHER_OBS_PROFILE}\n\
\n\
[Output]\n\
Mode=Simple\n\
FilenameFormatting=Hades2Together-%CCYY-%MM-%DD_%hh-%mm-%ss\n\
\n\
[SimpleOutput]\n\
FilePath={escaped}\n\
RecFormat2=hybrid_mp4\n\
RecQuality=Stream\n\
StreamEncoder=x264\n\
RecEncoder=x264\n\
Preset=veryfast\n\
VBitrate=10000\n\
ABitrate=160\n\
FileNameWithoutSpace=true\n\
\n\
[Video]\n\
BaseCX=1920\n\
BaseCY=1080\n\
OutputCX=1920\n\
OutputCY=1080\n\
FPSType=0\n\
FPSCommon=60\n\
ScaleType=bicubic\n\
ColorFormat=NV12\n\
ColorSpace=709\n\
ColorRange=Partial\n\
\n\
[Audio]\n\
SampleRate=48000\n\
ChannelSetup=Stereo\n\
MonitoringDeviceId=default\n"
    )
}

/// Ensures the dedicated `H2T-Launcher` OBS profile and scene collection exist under
/// `obs_config_root` with a valid Hades II WGC window capture + Desktop Audio source.
/// Preserves existing user customizations in `basic.ini` and any non-empty scene,
/// while automatically repairing missing or empty scenes so auto-recording never
/// captures a black canvas.
pub fn ensure_launcher_obs_config(
    obs_config_root: &Path,
    default_output_dir: &Path,
) -> H2tResult<PathBuf> {
    ensure_not_saved_games(default_output_dir)?;
    fs::create_dir_all(default_output_dir)?;

    let prof_dir = obs_config_root
        .join("basic")
        .join("profiles")
        .join(LAUNCHER_OBS_PROFILE);
    fs::create_dir_all(&prof_dir)?;
    let basic_ini = prof_dir.join("basic.ini");
    let resolved_out = if basic_ini.is_file() {
        fs::read_to_string(&basic_ini)
            .ok()
            .and_then(|txt| parse_obs_basic_ini_output_dir(&txt))
            .unwrap_or_else(|| default_output_dir.to_path_buf())
    } else {
        fs::write(&basic_ini, launcher_obs_profile_ini(default_output_dir))?;
        default_output_dir.to_path_buf()
    };

    let scenes_dir = obs_config_root.join("basic").join("scenes");
    fs::create_dir_all(&scenes_dir)?;
    let scene_path = scenes_dir.join(format!("{LAUNCHER_OBS_COLLECTION}.json"));
    let existing_txt = fs::read_to_string(&scene_path).ok();
    let has_valid_scene = existing_txt
        .as_deref()
        .is_some_and(|txt| scene_json_has_non_empty_scene(txt, LAUNCHER_OBS_SCENE));
    if !has_valid_scene {
        let json = serde_json::to_string_pretty(&launcher_obs_scene_json())
            .map_err(|e| H2tError::Parse(format!("failed serializing OBS scene JSON: {e}")))?;
        fs::write(&scene_path, json)?;
    } else if let Some(txt) = existing_txt.as_deref() {
        // Upgrade older H2T-Launcher scenes created without default Mic/Aux capture
        // while preserving any user edits to video sources.
        if let Ok(mut val) = serde_json::from_str::<serde_json::Value>(txt) {
            if let Some(obj) = val.as_object_mut() {
                if !obj.contains_key("AuxAudioDevice1") {
                    obj.insert("AuxAudioDevice1".to_string(), launcher_obs_mic_device_json());
                    let upgraded = serde_json::to_string_pretty(&val).map_err(|e| {
                        H2tError::Parse(format!("failed serializing upgraded OBS scene JSON: {e}"))
                    })?;
                    fs::write(&scene_path, upgraded)?;
                }
            }
        }
    }

    Ok(resolved_out)
}

fn default_obs_config_root() -> Option<(PathBuf, PathBuf)> {
    let home = std::env::var_os("USERPROFILE")
        .or_else(|| std::env::var_os("HOME"))
        .map(PathBuf::from)?;
    let default_out = home.join("Videos").join("Hades2Together");
    #[cfg(target_os = "windows")]
    let obs_root = std::env::var_os("APPDATA").map(|p| PathBuf::from(p).join("obs-studio"))?;
    #[cfg(target_os = "macos")]
    let obs_root = home.join("Library/Application Support/obs-studio");
    #[cfg(all(not(target_os = "windows"), not(target_os = "macos")))]
    let obs_root = std::env::var_os("XDG_CONFIG_HOME")
        .map(PathBuf::from)
        .unwrap_or_else(|| home.join(".config"))
        .join("obs-studio");
    Some((obs_root, default_out))
}

pub fn ensure_default_launcher_obs_config() -> H2tResult<Option<PathBuf>> {
    let Some((obs_root, default_out)) = default_obs_config_root() else {
        return Ok(None);
    };
    ensure_launcher_obs_config(&obs_root, &default_out).map(Some)
}

#[derive(Debug)]
pub struct ObsRecorder {
    child: Child,
    pid: u32,
    obs_exe: PathBuf,
}

impl ObsRecorder {
    pub fn start(obs_exe: &Path, cfg: &RecordingConfig) -> H2tResult<Self> {
        if !obs_exe.is_file() {
            return Err(H2tError::not_found(
                "obs_not_found",
                format!("OBS executable does not exist: {}", obs_exe.display()),
            ));
        }
        let _ = ensure_default_launcher_obs_config();
        let spec = build_obs_launch_spec(obs_exe, cfg)?;
        let child = Command::new(&spec.program)
            .args(&spec.args)
            .current_dir(&spec.current_dir)
            .stdin(Stdio::null())
            .stdout(Stdio::null())
            .stderr(Stdio::null())
            .spawn()?;
        let pid = child.id();
        Ok(Self {
            child,
            pid,
            obs_exe: spec.program,
        })
    }

    pub fn obs_exe(&self) -> &Path {
        &self.obs_exe
    }

    pub fn pid(&self) -> u32 {
        self.pid
    }

    pub fn is_running(&mut self) -> bool {
        matches!(self.child.try_wait(), Ok(None))
    }

    /// Gracefully closes OBS by posting `WM_CLOSE` to all top-level windows belonging to `self.pid`
    /// (including hidden tray-minimized windows), then polling until OBS exits and finishes writing
    /// the video container trailer. Never calls `TerminateProcess` on timeout so recordings are not
    /// corrupted.
    pub fn stop_gracefully(&mut self, timeout: Duration) -> bool {
        if !self.is_running() {
            return true;
        }

        #[cfg(windows)]
        {
            post_wm_close_to_pid(self.pid);
        }
        #[cfg(not(windows))]
        {
            let _ = self.child.kill();
        }

        let deadline = Instant::now() + timeout;
        loop {
            if !self.is_running() {
                return true;
            }
            let now = Instant::now();
            if now >= deadline {
                return false;
            }
            let sleep_for = Duration::from_millis(100).min(deadline.saturating_duration_since(now));
            std::thread::sleep(sleep_for);
        }
    }
}

#[cfg(windows)]
fn post_wm_close_to_pid(pid: u32) -> usize {
    type Hwnd = *mut std::ffi::c_void;
    type Bool = i32;
    type Lparam = isize;
    type Wparam = usize;
    const WM_CLOSE: u32 = 0x0010;

    #[link(name = "user32")]
    extern "system" {
        fn EnumWindows(
            cb: unsafe extern "system" fn(Hwnd, Lparam) -> Bool,
            lparam: Lparam,
        ) -> Bool;
        fn GetWindowThreadProcessId(hwnd: Hwnd, lpdw_process_id: *mut u32) -> u32;
        fn PostMessageW(hwnd: Hwnd, msg: u32, wparam: Wparam, lparam: Lparam) -> Bool;
    }

    struct CloseCtx {
        target_pid: u32,
        posted_count: usize,
    }

    // Important: do NOT filter with IsWindowVisible because OBS launched with
    // `--minimize-to-tray` owns a hidden top-level main window that handles WM_CLOSE.
    unsafe extern "system" fn enum_close_cb(hwnd: Hwnd, lparam: Lparam) -> Bool {
        let ctx = &mut *(lparam as *mut CloseCtx);
        let mut win_pid: u32 = 0;
        GetWindowThreadProcessId(hwnd, &mut win_pid);
        if win_pid == ctx.target_pid {
            if PostMessageW(hwnd, WM_CLOSE, 0, 0) != 0 {
                ctx.posted_count += 1;
            }
        }
        1
    }

    let mut ctx = CloseCtx {
        target_pid: pid,
        posted_count: 0,
    };
    unsafe {
        EnumWindows(enum_close_cb, (&mut ctx as *mut CloseCtx) as Lparam);
    }
    ctx.posted_count
}

fn is_valid_https_asset_url(url: &str) -> bool {
    let trimmed = url.trim();
    trimmed.starts_with("https://")
        && !trimmed.chars().any(|c| c.is_whitespace() || c.is_control())
}

/// Picks the official Windows x64 installer asset `(name, browser_download_url)` from a
/// GitHub Releases API JSON object.
pub fn pick_windows_installer_asset(release_json: &serde_json::Value) -> Option<(String, String)> {
    let assets = release_json.get("assets")?.as_array()?;
    let mut candidates: Vec<(&str, &str)> = Vec::new();
    for asset in assets {
        let Some(name) = asset.get("name").and_then(|v| v.as_str()) else {
            continue;
        };
        let Some(url) = asset.get("browser_download_url").and_then(|v| v.as_str()) else {
            continue;
        };
        if !is_valid_https_asset_url(url) {
            continue;
        }
        let low = name.to_ascii_lowercase();
        if !low.ends_with(".exe") {
            continue;
        }
        if low.contains("arm64")
            || low.contains("x86")
            || low.contains("32bit")
            || low.contains("32-bit")
            || low.contains("pdb")
            || low.contains("zip")
        {
            continue;
        }
        candidates.push((name, url));
    }

    if let Some((name, url)) = candidates.iter().find(|(name, _)| {
        let low = name.to_ascii_lowercase();
        low.ends_with("-windows-x64-installer.exe") || low.ends_with("-full-installer-x64.exe")
    }) {
        return Some(((*name).to_string(), (*url).to_string()));
    }

    if let Some((name, url)) = candidates.iter().find(|(name, _)| {
        let low = name.to_ascii_lowercase();
        low.contains("windows") && (low.contains("x64") || low.contains("64"))
    }) {
        return Some(((*name).to_string(), (*url).to_string()));
    }

    None
}

fn default_downloads_dir() -> H2tResult<PathBuf> {
    let dir = if let Ok(local) = std::env::var("LOCALAPPDATA") {
        let trimmed = local.trim();
        if !trimmed.is_empty() {
            PathBuf::from(trimmed)
                .join("Hades2Together")
                .join("downloads")
        } else {
            std::env::temp_dir()
                .join("Hades2Together")
                .join("downloads")
        }
    } else {
        std::env::temp_dir()
            .join("Hades2Together")
            .join("downloads")
    };
    ensure_not_saved_games(&dir)?;
    Ok(dir)
}

fn sanitize_installer_filename(name: &str) -> H2tResult<String> {
    let trimmed = name.trim();
    if trimmed.is_empty()
        || trimmed.contains('/')
        || trimmed.contains('\\')
        || trimmed.contains("..")
        || trimmed.chars().any(|c| c.is_control())
    {
        return Err(H2tError::security(
            "unsafe_installer_filename",
            format!("refusing unsafe OBS installer filename: {name:?}"),
        ));
    }
    Ok(trimmed.to_string())
}

#[cfg(target_os = "windows")]
fn try_winget_install_obs() -> Result<(), String> {
    use std::os::windows::process::CommandExt;
    const CREATE_NO_WINDOW: u32 = 0x0800_0000;

    let status = Command::new("winget")
        .creation_flags(CREATE_NO_WINDOW)
        .args([
            "install",
            "--id",
            "OBSProject.OBSStudio",
            "--exact",
            "--accept-package-agreements",
            "--accept-source-agreements",
            "--silent",
        ])
        .stdin(Stdio::null())
        .stdout(Stdio::null())
        .stderr(Stdio::null())
        .status()
        .map_err(|e| format!("failed to start winget: {e}"))?;
    if status.success() {
        Ok(())
    } else {
        Err(format!("winget exited with status {status}"))
    }
}

#[cfg(not(target_os = "windows"))]
fn try_winget_install_obs() -> Result<(), String> {
    Err("winget is only available on Windows".to_string())
}

pub fn install_obs_sync<F>(mut on_progress: F) -> H2tResult<ObsDetection>
where
    F: FnMut(Option<u8>, &str),
{
    let default_cfg = RecordingConfig::default();

    if detect_winget() {
        on_progress(Some(10), "Installing OBS Studio via winget...");
        if try_winget_install_obs().is_ok() {
            let det = detect_obs(&default_cfg);
            if det.installed {
                on_progress(Some(100), "OBS Studio installed via winget.");
                return Ok(det);
            }
        }
    }

    on_progress(Some(15), "Fetching latest OBS Studio release metadata...");
    let resp = ureq::get(OBS_RELEASES_API_URL)
        .set("Accept", "application/vnd.github+json")
        .set(
            "User-Agent",
            &format!("Hades2Together-Launcher/{LAUNCHER_VERSION}"),
        )
        .timeout(Duration::from_secs(30))
        .call()
        .map_err(|e| H2tError::Network(format!("failed querying OBS GitHub release: {e}")))?;

    let mut body = String::new();
    resp.into_reader()
        .take(2 * 1024 * 1024)
        .read_to_string(&mut body)
        .map_err(|e| H2tError::Network(format!("failed reading OBS release JSON: {e}")))?;
    let json: serde_json::Value = serde_json::from_str(&body)
        .map_err(|e| H2tError::Parse(format!("failed parsing OBS release JSON: {e}")))?;

    let (asset_name, download_url) = pick_windows_installer_asset(&json).ok_or_else(|| {
        H2tError::not_found(
            "obs_installer_not_found",
            "no official Windows x64 OBS installer found in latest GitHub release",
        )
    })?;
    let safe_name = sanitize_installer_filename(&asset_name)?;

    let downloads_dir = default_downloads_dir()?;
    fs::create_dir_all(&downloads_dir)?;
    let dest_path = downloads_dir.join(&safe_name);
    let tmp_path = downloads_dir.join(format!("{safe_name}.tmp"));
    if tmp_path.exists() {
        let _ = fs::remove_file(&tmp_path);
    }

    on_progress(Some(20), &format!("Downloading {safe_name}..."));
    let dl_resp = ureq::get(&download_url)
        .set(
            "User-Agent",
            &format!("Hades2Together-Launcher/{LAUNCHER_VERSION}"),
        )
        .timeout(Duration::from_secs(600))
        .call()
        .map_err(|e| H2tError::Network(format!("failed downloading OBS installer: {e}")))?;

    let total_len = dl_resp
        .header("Content-Length")
        .and_then(|v| v.parse::<u64>().ok())
        .filter(|&n| n > 0);

    let write_res: H2tResult<u64> = (|| {
        let mut reader = dl_resp.into_reader();
        let mut out = File::create(&tmp_path)?;
        let mut buf = vec![0u8; DOWNLOAD_CHUNK_BYTES];
        let mut written: u64 = 0;
        let mut last_pct: u8 = 20;
        loop {
            let n = reader.read(&mut buf)?;
            if n == 0 {
                break;
            }
            written = written.saturating_add(n as u64);
            if written > MAX_OBS_INSTALLER_BYTES {
                return Err(H2tError::Network(format!(
                    "OBS installer exceeded maximum size of {MAX_OBS_INSTALLER_BYTES} bytes"
                )));
            }
            out.write_all(&buf[..n])?;
            if let Some(total) = total_len {
                let pct = 20 + ((written.saturating_mul(70)) / total.max(1)).min(70) as u8;
                if pct != last_pct {
                    last_pct = pct;
                    on_progress(Some(pct), &format!("Downloading {safe_name}..."));
                }
            }
        }
        out.flush()?;
        drop(out);
        if written == 0 {
            return Err(H2tError::Network(
                "downloaded OBS installer file was empty".to_string(),
            ));
        }
        Ok(written)
    })();

    if let Err(err) = write_res {
        let _ = fs::remove_file(&tmp_path);
        return Err(err);
    }
    if dest_path.exists() {
        let _ = fs::remove_file(&dest_path);
    }
    fs::rename(&tmp_path, &dest_path)?;

    on_progress(
        Some(95),
        "Launching OBS Studio installer. Complete setup then click Re-detect.",
    );
    Command::new(&dest_path)
        .stdin(Stdio::null())
        .stdout(Stdio::null())
        .stderr(Stdio::null())
        .spawn()?;

    on_progress(
        Some(100),
        "OBS installer launched. Finish installation and click Re-detect.",
    );
    Ok(detect_obs(&default_cfg))
}

pub fn open_obs_download_page() -> H2tResult<()> {
    #[cfg(target_os = "windows")]
    {
        use std::os::windows::process::CommandExt;
        const CREATE_NO_WINDOW: u32 = 0x0800_0000;
        Command::new("cmd")
            .creation_flags(CREATE_NO_WINDOW)
            .args(["/C", "start", "", OBS_DOWNLOAD_PAGE_URL])
            .stdin(Stdio::null())
            .stdout(Stdio::null())
            .stderr(Stdio::null())
            .spawn()?;
        Ok(())
    }
    #[cfg(target_os = "macos")]
    {
        Command::new("open").arg(OBS_DOWNLOAD_PAGE_URL).spawn()?;
        Ok(())
    }
    #[cfg(all(not(target_os = "windows"), not(target_os = "macos")))]
    {
        Command::new("xdg-open")
            .arg(OBS_DOWNLOAD_PAGE_URL)
            .spawn()?;
        Ok(())
    }
}

fn parse_ini_key(text: &str, section_filter: Option<&str>, key: &str) -> Option<String> {
    let mut current_section: Option<String> = None;
    for raw_line in text.lines() {
        let line = raw_line.trim();
        if line.is_empty() || line.starts_with('#') || line.starts_with(';') {
            continue;
        }
        if line.starts_with('[') && line.ends_with(']') && line.len() >= 2 {
            current_section = Some(line[1..line.len() - 1].trim().to_string());
            continue;
        }
        if let Some(want_sec) = section_filter {
            if current_section.as_deref() != Some(want_sec) {
                continue;
            }
        }
        if let Some((k, v)) = line.split_once('=') {
            if k.trim().eq_ignore_ascii_case(key) {
                let val = v.trim();
                if !val.is_empty() {
                    return Some(val.to_string());
                }
            }
        }
    }
    None
}

fn normalize_ini_path(raw: &str) -> PathBuf {
    let unescaped = raw.trim().replace("\\\\", "\\");
    #[cfg(target_os = "windows")]
    let unescaped = unescaped.replace('/', "\\");
    PathBuf::from(unescaped)
}

/// Parses an OBS `basic.ini` file to extract the active recording output directory.
pub fn parse_obs_basic_ini_output_dir(basic_ini_text: &str) -> Option<PathBuf> {
    let mode = parse_ini_key(basic_ini_text, Some("Output"), "Mode")
        .unwrap_or_else(|| "Simple".to_string());
    let simple_path = parse_ini_key(basic_ini_text, Some("SimpleOutput"), "FilePath")
        .map(|s| normalize_ini_path(&s));
    let adv_rec_type = parse_ini_key(basic_ini_text, Some("AdvOut"), "RecType");
    let adv_path = if adv_rec_type
        .as_deref()
        .is_some_and(|t| t.eq_ignore_ascii_case("FFmpeg"))
    {
        parse_ini_key(basic_ini_text, Some("AdvOut"), "FFFilePath")
            .or_else(|| parse_ini_key(basic_ini_text, Some("AdvOut"), "RecFilePath"))
            .map(|s| normalize_ini_path(&s))
    } else {
        parse_ini_key(basic_ini_text, Some("AdvOut"), "RecFilePath")
            .or_else(|| parse_ini_key(basic_ini_text, Some("AdvOut"), "FFFilePath"))
            .map(|s| normalize_ini_path(&s))
    };
    if mode.eq_ignore_ascii_case("Advanced") {
        adv_path.or(simple_path)
    } else {
        simple_path.or(adv_path)
    }
}

/// Detects the active OBS recording output directory from an OBS config root (e.g. `%APPDATA%\obs-studio`).
pub fn detect_obs_output_dir_from_root(obs_config_root: &Path, fallback_videos: Option<&Path>) -> Option<PathBuf> {
    let profiles_dir = obs_config_root.join("basic").join("profiles");
    // Prefer the launcher's dedicated H2T-Launcher profile when provisioned so
    // "Open Recordings Folder" always matches where auto-recording writes files.
    let launcher_ini = profiles_dir.join(LAUNCHER_OBS_PROFILE).join("basic.ini");
    if let Ok(text) = fs::read_to_string(&launcher_ini) {
        if let Some(dir) = parse_obs_basic_ini_output_dir(&text) {
            return Some(dir);
        }
    }
    let mut active_profile: Option<String> = None;
    for ini_name in ["user.ini", "global.ini"] {
        let p = obs_config_root.join(ini_name);
        if let Ok(text) = fs::read_to_string(&p) {
            if let Some(dir) = parse_ini_key(&text, Some("Basic"), "ProfileDir")
                .or_else(|| parse_ini_key(&text, Some("Basic"), "Profile"))
            {
                active_profile = Some(dir);
                break;
            }
        }
    }

    if let Some(prof) = active_profile {
        let basic_ini = profiles_dir.join(&prof).join("basic.ini");
        if let Ok(text) = fs::read_to_string(&basic_ini) {
            if let Some(dir) = parse_obs_basic_ini_output_dir(&text) {
                return Some(dir);
            }
        }
    }

    if let Ok(entries) = fs::read_dir(&profiles_dir) {
        let mut candidates: Vec<(std::time::SystemTime, PathBuf)> = Vec::new();
        for entry in entries.flatten() {
            let basic_ini = entry.path().join("basic.ini");
            if basic_ini.is_file() {
                let mtime = fs::metadata(&basic_ini)
                    .and_then(|m| m.modified())
                    .unwrap_or(std::time::UNIX_EPOCH);
                candidates.push((mtime, basic_ini));
            }
        }
        candidates.sort_by(|a, b| b.0.cmp(&a.0));
        for (_, ini_path) in candidates {
            if let Ok(text) = fs::read_to_string(&ini_path) {
                if let Some(dir) = parse_obs_basic_ini_output_dir(&text) {
                    return Some(dir);
                }
            }
        }
    }

    fallback_videos.map(Path::to_path_buf)
}

/// Resolves the current machine's OBS recording output directory (falling back to the user's Videos directory).
pub fn detect_obs_output_dir() -> Option<PathBuf> {
    let home = std::env::var_os("USERPROFILE")
        .or_else(|| std::env::var_os("HOME"))
        .map(PathBuf::from);
    let fallback_videos = home.as_ref().map(|h| h.join("Videos"));
    #[cfg(target_os = "windows")]
    let obs_root = std::env::var_os("APPDATA").map(|p| PathBuf::from(p).join("obs-studio"));
    #[cfg(target_os = "macos")]
    let obs_root = home.as_ref().map(|h| h.join("Library/Application Support/obs-studio"));
    #[cfg(all(not(target_os = "windows"), not(target_os = "macos")))]
    let obs_root = std::env::var_os("XDG_CONFIG_HOME")
        .map(PathBuf::from)
        .or_else(|| home.as_ref().map(|h| h.join(".config")))
        .map(|c| c.join("obs-studio"));

    if let Some(root) = obs_root {
        return detect_obs_output_dir_from_root(&root, fallback_videos.as_deref());
    }
    fallback_videos
}

/// Opens the resolved OBS recording output directory in the OS file explorer.
pub fn open_obs_output_dir() -> H2tResult<PathBuf> {
    let dir = detect_obs_output_dir().ok_or_else(|| {
        H2tError::not_found(
            "obs_output_dir_not_found",
            "Could not resolve OBS recording output directory",
        )
    })?;
    if !dir.exists() {
        fs::create_dir_all(&dir)?;
    }
    #[cfg(target_os = "windows")]
    {
        Command::new("explorer")
            .arg(&dir)
            .stdin(Stdio::null())
            .stdout(Stdio::null())
            .stderr(Stdio::null())
            .spawn()?;
        Ok(dir)
    }
    #[cfg(target_os = "macos")]
    {
        Command::new("open").arg(&dir).spawn()?;
        Ok(dir)
    }
    #[cfg(all(not(target_os = "windows"), not(target_os = "macos")))]
    {
        Command::new("xdg-open").arg(&dir).spawn()?;
        Ok(dir)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn obs_output_dir_reads_active_profile_and_normalizes_path() {
        let tmp = tempfile::tempdir().expect("tempdir");
        let root = tmp.path();
        let prof_dir = root.join("basic").join("profiles").join("H2T");
        fs::create_dir_all(&prof_dir).expect("mkdir");
        fs::write(
            root.join("user.ini"),
            "[Basic]\nProfile=H2T\nProfileDir=H2T\n",
        )
        .expect("write user.ini");
        fs::write(
            prof_dir.join("basic.ini"),
            "[Output]\nMode=Simple\n[SimpleOutput]\nFilePath=C:\\\\Users\\\\alice\\\\Hades2Together\\\\media\\\\recordings\n[AdvOut]\nRecFilePath=D:\\\\AdvVideos\n",
        )
        .expect("write basic.ini");

        let fallback = tmp.path().join("Videos");
        let resolved = detect_obs_output_dir_from_root(root, Some(&fallback));
        assert_eq!(
            resolved,
            Some(PathBuf::from(
                r"C:\Users\alice\Hades2Together\media\recordings"
            ))
        );

        // Advanced mode picks AdvOut.RecFilePath.
        let adv = parse_obs_basic_ini_output_dir(
            "[Output]\nMode=Advanced\n[SimpleOutput]\nFilePath=C:\\\\Simple\n[AdvOut]\nRecFilePath=D:\\\\AdvOut\n",
        );
        assert_eq!(adv, Some(PathBuf::from(r"D:\AdvOut")));
    }

    #[test]
    fn ensure_launcher_obs_config_creates_and_heals_empty_scene() {
        let tmp = tempfile::tempdir().expect("tempdir");
        let root = tmp.path().join("obs-studio");
        let out_dir = tmp.path().join("Videos").join("Hades2Together");

        let resolved = ensure_launcher_obs_config(&root, &out_dir).expect("provision");
        assert_eq!(resolved, out_dir);
        assert!(out_dir.is_dir());

        let scene_path = root
            .join("basic")
            .join("scenes")
            .join(format!("{LAUNCHER_OBS_COLLECTION}.json"));
        let scene_txt = fs::read_to_string(&scene_path).expect("scene json");
        assert!(scene_json_has_non_empty_scene(&scene_txt, LAUNCHER_OBS_SCENE));
        assert!(scene_txt.contains("Hades2.exe"));
        assert!(scene_txt.contains("wasapi_output_capture"));
        assert!(scene_txt.contains("AuxAudioDevice1"));
        assert!(scene_txt.contains("wasapi_input_capture"));

        // Older valid scene without AuxAudioDevice1 is upgraded in-place without losing sources.
        let mut legacy: serde_json::Value = serde_json::from_str(&scene_txt).expect("parse");
        legacy.as_object_mut().unwrap().remove("AuxAudioDevice1");
        fs::write(&scene_path, serde_json::to_string_pretty(&legacy).unwrap()).expect("legacy");
        ensure_launcher_obs_config(&root, &out_dir).expect("upgrade mic");
        let upgraded = fs::read_to_string(&scene_path).expect("upgraded");
        assert!(upgraded.contains("AuxAudioDevice1"));
        assert!(upgraded.contains("wasapi_input_capture"));
        assert!(upgraded.contains("Hades2.exe"));

        // Detect output dir prefers H2T-Launcher once provisioned, with native separators (so Windows explorer.exe opens the exact folder, not Documents).
        let detected = detect_obs_output_dir_from_root(&root, None);
        assert_eq!(detected, Some(out_dir.clone()));
        #[cfg(target_os = "windows")]
        assert!(!detected.as_ref().unwrap().to_string_lossy().contains('/'));

        // An empty scene (like leftover `items: []`) is automatically repaired.
        fs::write(
            &scene_path,
            r#"{"name":"H2T-Launcher","sources":[{"id":"scene","name":"H2T-Launcher","settings":{"items":[]}}]}"#,
        )
        .expect("empty scene");
        ensure_launcher_obs_config(&root, &out_dir).expect("heal empty scene");
        let healed = fs::read_to_string(&scene_path).expect("healed scene");
        assert!(scene_json_has_non_empty_scene(&healed, LAUNCHER_OBS_SCENE));
    }
}
