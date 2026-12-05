use std::fs::{self, File};
use std::io::{Read, Write};
use std::path::{Path, PathBuf};
use std::process::{Command, Stdio};
use std::time::{Duration, Instant};

use serde::{Deserialize, Serialize};

use crate::config::ensure_not_saved_games;
use crate::error::{H2tError, H2tResult};
use crate::room::find_python_executable;

pub const TTS_REPO_ID: &str = "Qwen/Qwen3-TTS-12Hz-1.7B-VoiceDesign";
pub const ASR_REPO_ID: &str = "csukuangfj/sherpa-onnx-sense-voice-zh-en-ja-ko-yue-2024-07-17";
pub const TTS_CACHE_DIR_NAME: &str = "models--Qwen--Qwen3-TTS-12Hz-1.7B-VoiceDesign";

pub const TTS_ESTIMATED_TOTAL_MB: f64 = 4310.0;
pub const ASR_ESTIMATED_TOTAL_MB: f64 = 228.0;

pub const ASR_REQUIRED_FILES: &[&str] = &["tokens.txt", "model.int8.onnx"];
pub const DEFAULT_HF_ENDPOINT: &str = "https://huggingface.co";

const BYTES_PER_MIB: f64 = 1024.0 * 1024.0;
const DOWNLOAD_CHUNK_BYTES: usize = 64 * 1024;
const PROGRESS_EMIT_MIN_BYTES: u64 = 128 * 1024;

#[derive(Debug, Clone, Copy, Serialize, Deserialize, PartialEq, Eq, Hash)]
#[serde(rename_all = "lowercase")]
pub enum VoiceModelKind {
    Tts,
    Asr,
}

impl VoiceModelKind {
    pub fn as_str(self) -> &'static str {
        match self {
            Self::Tts => "tts",
            Self::Asr => "asr",
        }
    }

    pub fn parse_str(raw: &str) -> H2tResult<Self> {
        match raw.trim().to_ascii_lowercase().as_str() {
            "tts" | "qwen3" | "qwen3-tts" => Ok(Self::Tts),
            "asr" | "sensevoice" | "sense-voice" => Ok(Self::Asr),
            _ => Err(H2tError::validation_field(
                "invalid_voice_model",
                "kind",
                format!("unknown voice model kind {raw:?}; expected \"tts\" or \"asr\""),
            )),
        }
    }

    pub fn repo_id(self) -> &'static str {
        match self {
            Self::Tts => TTS_REPO_ID,
            Self::Asr => ASR_REPO_ID,
        }
    }

    pub fn estimated_total_mb(self) -> f64 {
        match self {
            Self::Tts => TTS_ESTIMATED_TOTAL_MB,
            Self::Asr => ASR_ESTIMATED_TOTAL_MB,
        }
    }
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq)]
#[serde(rename_all = "camelCase")]
pub struct VoiceModelStatus {
    pub id: String,
    pub ready: bool,
    pub downloading: bool,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub progress_pct: Option<u8>,
    pub downloaded_mb: f64,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub total_mb: Option<f64>,
    pub install_dir: PathBuf,
    pub repo_id: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub error: Option<String>,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq)]
#[serde(rename_all = "camelCase")]
pub struct VoiceModelsReport {
    pub tts: VoiceModelStatus,
    pub asr: VoiceModelStatus,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
pub struct VoiceModelPlannedFile {
    pub filename: String,
    pub url: String,
    pub dest_path: PathBuf,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
pub struct VoiceModelDownloadPlan {
    pub id: String,
    pub repo_id: String,
    pub install_dir: PathBuf,
    pub dry_run: bool,
    pub hf_endpoint: String,
    pub files: Vec<VoiceModelPlannedFile>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub python_exe: Option<PathBuf>,
}

#[derive(Debug, Clone, Default)]
pub struct VoiceModelProbeEnv {
    pub hf_hub_cache: Option<PathBuf>,
    pub hf_home: Option<PathBuf>,
    pub home_dir: Option<PathBuf>,
    pub local_app_data: Option<PathBuf>,
    pub hf_endpoint: Option<String>,
}

impl VoiceModelProbeEnv {
    pub fn from_system_env() -> Self {
        let env_path = |key: &str| {
            std::env::var_os(key)
                .map(PathBuf::from)
                .filter(|p| !p.as_os_str().is_empty())
        };
        let hf_hub_cache = env_path("HF_HUB_CACHE").or_else(|| env_path("HUGGINGFACE_HUB_CACHE"));
        let hf_home = env_path("HF_HOME");
        let home_dir = env_path("USERPROFILE").or_else(|| env_path("HOME"));
        let local_app_data = env_path("LOCALAPPDATA");
        let hf_endpoint = std::env::var("HF_ENDPOINT")
            .ok()
            .map(|s| s.trim().to_string())
            .filter(|s| !s.is_empty());
        Self {
            hf_hub_cache,
            hf_home,
            home_dir,
            local_app_data,
            hf_endpoint,
        }
    }
}

fn round_mb(bytes: u64) -> f64 {
    ((bytes as f64 / BYTES_PER_MIB) * 10.0).round() / 10.0
}

pub fn resolve_hf_endpoint(override_or_env: Option<&str>) -> H2tResult<String> {
    let raw = override_or_env
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .unwrap_or(DEFAULT_HF_ENDPOINT);
    if raw.chars().any(char::is_control) || raw.chars().any(char::is_whitespace) {
        return Err(H2tError::validation_field(
            "invalid_hf_endpoint",
            "hfEndpoint",
            "HF_ENDPOINT must not contain whitespace or control characters",
        ));
    }
    if !raw.starts_with("https://") && !raw.starts_with("http://") {
        return Err(H2tError::validation_field(
            "invalid_hf_endpoint",
            "hfEndpoint",
            format!("HF_ENDPOINT must start with https:// or http://, got {raw:?}"),
        ));
    }
    Ok(raw.trim_end_matches('/').to_string())
}

pub fn build_hf_resolve_url(
    endpoint_override: Option<&str>,
    repo_id: &str,
    filename: &str,
) -> H2tResult<String> {
    let base = resolve_hf_endpoint(endpoint_override)?;
    let clean_repo = repo_id.trim().trim_matches('/');
    let clean_file = filename.trim().trim_start_matches('/');
    Ok(format!("{base}/{clean_repo}/resolve/main/{clean_file}"))
}

pub fn sensevoice_install_dir(config_dir: &Path) -> H2tResult<PathBuf> {
    ensure_not_saved_games(config_dir)?;
    let dir = config_dir.join("models").join("sensevoice");
    ensure_not_saved_games(&dir)?;
    Ok(dir)
}

fn sensevoice_candidate_dirs(config_dir: &Path, probe: &VoiceModelProbeEnv) -> H2tResult<Vec<PathBuf>> {
    let primary = sensevoice_install_dir(config_dir)?;
    let mut dirs = vec![primary.clone()];
    if let Some(lad) = &probe.local_app_data {
        let compat = lad.join("Hades2Together").join("models").join("sensevoice");
        if compat != primary && ensure_not_saved_games(&compat).is_ok() {
            dirs.push(compat);
        }
    }
    Ok(dirs)
}

pub fn resolve_hf_hub_cache_dir(probe: &VoiceModelProbeEnv) -> Option<PathBuf> {
    if let Some(c) = &probe.hf_hub_cache {
        if ensure_not_saved_games(c).is_ok() {
            return Some(c.clone());
        }
    }
    if let Some(home) = &probe.hf_home {
        let candidate = home.join("hub");
        if ensure_not_saved_games(&candidate).is_ok() {
            return Some(candidate);
        }
    }
    if let Some(user_home) = &probe.home_dir {
        let candidate = user_home.join(".cache").join("huggingface").join("hub");
        if ensure_not_saved_games(&candidate).is_ok() {
            return Some(candidate);
        }
    }
    None
}

fn tts_candidate_dirs(config_dir: &Path, probe: &VoiceModelProbeEnv) -> H2tResult<Vec<PathBuf>> {
    ensure_not_saved_games(config_dir)?;
    let mut dirs = Vec::new();
    if let Some(hub) = resolve_hf_hub_cache_dir(probe) {
        let repo_cache = hub.join(TTS_CACHE_DIR_NAME);
        if ensure_not_saved_games(&repo_cache).is_ok() {
            dirs.push(repo_cache);
        }
    }
    let local_dir = config_dir.join("models").join("qwen3-tts");
    ensure_not_saved_games(&local_dir)?;
    dirs.push(local_dir);
    Ok(dirs)
}

fn is_non_empty_file(path: &Path) -> Option<u64> {
    let meta = fs::metadata(path).ok()?;
    if meta.is_file() && meta.len() > 0 {
        Some(meta.len())
    } else {
        None
    }
}

fn inspect_sensevoice_dir(dir: &Path) -> Option<(bool, u64)> {
    if !dir.is_dir() {
        return None;
    }
    let tokens_len = is_non_empty_file(&dir.join("tokens.txt"));
    let model_len = is_non_empty_file(&dir.join("model.int8.onnx"))
        .or_else(|| is_non_empty_file(&dir.join("model.onnx")));
    let ready = tokens_len.is_some() && model_len.is_some();

    let mut file_bytes = 0u64;
    let mut tmp_bytes = 0u64;
    if let Ok(entries) = fs::read_dir(dir) {
        for entry in entries.flatten() {
            let name = entry.file_name().to_string_lossy().to_ascii_lowercase();
            if let Ok(meta) = entry.metadata() {
                if meta.is_file() {
                    if name.ends_with(".tmp") || name.ends_with(".incomplete") {
                        tmp_bytes = tmp_bytes.saturating_add(meta.len());
                    } else {
                        file_bytes = file_bytes.saturating_add(meta.len());
                    }
                }
            }
        }
    }
    let total_bytes = if ready {
        file_bytes
    } else {
        file_bytes.saturating_add(tmp_bytes)
    };
    Some((ready, total_bytes))
}

fn scan_dir_tree(dir: &Path, depth: usize, has_incomplete: &mut bool, weight_bytes: &mut u64, total_bytes: &mut u64, has_weight: &mut bool) {
    if depth > 4 {
        return;
    }
    let Ok(entries) = fs::read_dir(dir) else {
        return;
    };
    for entry in entries.flatten() {
        let path = entry.path();
        let name = entry.file_name().to_string_lossy().to_ascii_lowercase();
        let Ok(meta) = entry.metadata() else {
            continue;
        };
        if meta.is_dir() {
            scan_dir_tree(&path, depth + 1, has_incomplete, weight_bytes, total_bytes, has_weight);
        } else if meta.is_file() {
            let len = meta.len();
            *total_bytes = total_bytes.saturating_add(len);
            if name.ends_with(".incomplete") || name.ends_with(".tmp") || name.contains(".incomplete.") {
                *has_incomplete = true;
            } else if len > 0 && (name.ends_with(".safetensors") || name.ends_with(".bin")) {
                *has_weight = true;
                *weight_bytes = weight_bytes.saturating_add(len);
            }
        }
    }
}

fn inspect_tts_repo_dir(repo_or_local_dir: &Path) -> Option<(bool, u64)> {
    if !repo_or_local_dir.is_dir() {
        return None;
    }
    let snapshots_dir = repo_or_local_dir.join("snapshots");
    if snapshots_dir.is_dir() {
        let mut has_incomplete = false;
        let mut weight_bytes = 0u64;
        let mut snap_total_bytes = 0u64;
        let mut has_weight = false;

        if let Ok(revs) = fs::read_dir(&snapshots_dir) {
            for rev in revs.flatten() {
                if rev.path().is_dir() {
                    scan_dir_tree(
                        &rev.path(),
                        0,
                        &mut has_incomplete,
                        &mut weight_bytes,
                        &mut snap_total_bytes,
                        &mut has_weight,
                    );
                }
            }
        }

        let blobs_dir = repo_or_local_dir.join("blobs");
        let mut blobs_bytes = 0u64;
        if blobs_dir.is_dir() {
            if let Ok(blobs) = fs::read_dir(&blobs_dir) {
                for blob in blobs.flatten() {
                    let name = blob.file_name().to_string_lossy().to_ascii_lowercase();
                    if let Ok(meta) = blob.metadata() {
                        if meta.is_file() {
                            blobs_bytes = blobs_bytes.saturating_add(meta.len());
                            if name.ends_with(".incomplete") || name.ends_with(".tmp") {
                                has_incomplete = true;
                            }
                        }
                    }
                }
            }
        }

        let ready = has_weight && !has_incomplete;
        let disk_bytes = snap_total_bytes.max(blobs_bytes).max(weight_bytes);
        return Some((ready, disk_bytes));
    }

    // Fallback direct local directory (<config_dir>/models/qwen3-tts)
    let mut has_incomplete = false;
    let mut weight_bytes = 0u64;
    let mut total_bytes = 0u64;
    let mut has_weight = false;
    scan_dir_tree(
        repo_or_local_dir,
        0,
        &mut has_incomplete,
        &mut weight_bytes,
        &mut total_bytes,
        &mut has_weight,
    );
    let ready = has_weight && !has_incomplete;
    Some((ready, total_bytes.max(weight_bytes)))
}

pub fn probe_voice_model_status_with_env(
    kind: VoiceModelKind,
    config_dir: &Path,
    probe: &VoiceModelProbeEnv,
) -> H2tResult<VoiceModelStatus> {
    ensure_not_saved_games(config_dir)?;
    match kind {
        VoiceModelKind::Asr => {
            let candidates = sensevoice_candidate_dirs(config_dir, probe)?;
            let primary_dir = candidates[0].clone();
            let mut best_dir = primary_dir.clone();
            let mut ready = false;
            let mut best_bytes = 0u64;

            for dir in candidates {
                if let Some((dir_ready, bytes)) = inspect_sensevoice_dir(&dir) {
                    if dir_ready {
                        ready = true;
                        best_dir = dir;
                        best_bytes = bytes;
                        break;
                    }
                    if bytes > best_bytes {
                        best_dir = dir;
                        best_bytes = bytes;
                    }
                }
            }

            let downloaded_mb = round_mb(best_bytes);
            let total_mb = if ready {
                Some(downloaded_mb.max(0.1))
            } else {
                Some(ASR_ESTIMATED_TOTAL_MB)
            };

            Ok(VoiceModelStatus {
                id: kind.as_str().to_string(),
                ready,
                downloading: false,
                progress_pct: if ready { Some(100) } else { None },
                downloaded_mb,
                total_mb,
                install_dir: best_dir,
                repo_id: kind.repo_id().to_string(),
                error: None,
            })
        }
        VoiceModelKind::Tts => {
            let candidates = tts_candidate_dirs(config_dir, probe)?;
            let default_install = candidates
                .first()
                .cloned()
                .unwrap_or_else(|| config_dir.join("models").join("qwen3-tts"));
            let mut best_dir = default_install;
            let mut ready = false;
            let mut best_bytes = 0u64;

            for dir in candidates {
                if let Some((dir_ready, bytes)) = inspect_tts_repo_dir(&dir) {
                    if dir_ready {
                        ready = true;
                        best_dir = dir;
                        best_bytes = bytes;
                        break;
                    }
                    if bytes > best_bytes {
                        best_dir = dir;
                        best_bytes = bytes;
                    }
                }
            }

            let downloaded_mb = round_mb(best_bytes);
            let total_mb = if ready {
                Some(downloaded_mb.max(0.1))
            } else {
                Some(TTS_ESTIMATED_TOTAL_MB)
            };

            Ok(VoiceModelStatus {
                id: kind.as_str().to_string(),
                ready,
                downloading: false,
                progress_pct: if ready { Some(100) } else { None },
                downloaded_mb,
                total_mb,
                install_dir: best_dir,
                repo_id: kind.repo_id().to_string(),
                error: None,
            })
        }
    }
}

pub fn probe_voice_models_with_env(
    config_dir: &Path,
    probe: &VoiceModelProbeEnv,
) -> H2tResult<VoiceModelsReport> {
    Ok(VoiceModelsReport {
        tts: probe_voice_model_status_with_env(VoiceModelKind::Tts, config_dir, probe)?,
        asr: probe_voice_model_status_with_env(VoiceModelKind::Asr, config_dir, probe)?,
    })
}

pub fn probe_voice_models(config_dir: &Path) -> H2tResult<VoiceModelsReport> {
    let probe = VoiceModelProbeEnv::from_system_env();
    probe_voice_models_with_env(config_dir, &probe)
}

pub fn build_voice_model_download_plan_with_env(
    kind: VoiceModelKind,
    config_dir: &Path,
    probe: &VoiceModelProbeEnv,
    dry_run: bool,
) -> H2tResult<VoiceModelDownloadPlan> {
    ensure_not_saved_games(config_dir)?;
    let hf_endpoint = resolve_hf_endpoint(probe.hf_endpoint.as_deref())?;
    match kind {
        VoiceModelKind::Asr => {
            let install_dir = sensevoice_install_dir(config_dir)?;
            let mut files = Vec::with_capacity(ASR_REQUIRED_FILES.len());
            for name in ASR_REQUIRED_FILES {
                let url = build_hf_resolve_url(Some(&hf_endpoint), ASR_REPO_ID, name)?;
                files.push(VoiceModelPlannedFile {
                    filename: (*name).to_string(),
                    url,
                    dest_path: install_dir.join(name),
                });
            }
            Ok(VoiceModelDownloadPlan {
                id: kind.as_str().to_string(),
                repo_id: ASR_REPO_ID.to_string(),
                install_dir,
                dry_run,
                hf_endpoint,
                files,
                python_exe: None,
            })
        }
        VoiceModelKind::Tts => {
            let candidates = tts_candidate_dirs(config_dir, probe)?;
            let install_dir = candidates
                .into_iter()
                .next()
                .unwrap_or_else(|| config_dir.join("models").join("qwen3-tts"));
            ensure_not_saved_games(&install_dir)?;
            Ok(VoiceModelDownloadPlan {
                id: kind.as_str().to_string(),
                repo_id: TTS_REPO_ID.to_string(),
                install_dir,
                dry_run,
                hf_endpoint,
                files: Vec::new(),
                python_exe: find_python_executable(),
            })
        }
    }
}

pub fn download_asr_model_with_env<F>(
    config_dir: &Path,
    probe: &VoiceModelProbeEnv,
    mut on_progress: F,
) -> H2tResult<VoiceModelStatus>
where
    F: FnMut(u64, Option<u64>),
{
    let plan = build_voice_model_download_plan_with_env(VoiceModelKind::Asr, config_dir, probe, false)?;
    ensure_not_saved_games(&plan.install_dir)?;
    fs::create_dir_all(&plan.install_dir)?;

    let estimated_total_bytes = (ASR_ESTIMATED_TOTAL_MB * BYTES_PER_MIB) as u64;
    let mut completed_bytes = 0u64;
    let mut known_total_bytes = 0u64;

    for file_plan in &plan.files {
        let resp = ureq::get(&file_plan.url)
            .timeout(Duration::from_secs(600))
            .call()
            .map_err(|e| {
                H2tError::Network(format!(
                    "failed downloading {} from {}: {e}",
                    file_plan.filename, file_plan.url
                ))
            })?;

        let content_len = resp
            .header("Content-Length")
            .and_then(|v| v.parse::<u64>().ok())
            .filter(|&n| n > 0);
        if let Some(cl) = content_len {
            known_total_bytes = known_total_bytes.saturating_add(cl);
        }

        let tmp_path = plan
            .install_dir
            .join(format!("{}.tmp", file_plan.filename));
        if tmp_path.exists() {
            let _ = fs::remove_file(&tmp_path);
        }

        let write_res: H2tResult<u64> = (|| {
            let mut reader = resp.into_reader();
            let mut out = File::create(&tmp_path)?;
            let mut buf = vec![0u8; DOWNLOAD_CHUNK_BYTES];
            let mut file_written = 0u64;
            let mut last_emit = 0u64;
            loop {
                let n = reader.read(&mut buf)?;
                if n == 0 {
                    break;
                }
                out.write_all(&buf[..n])?;
                file_written = file_written.saturating_add(n as u64);
                let total_so_far = completed_bytes.saturating_add(file_written);
                if total_so_far.saturating_sub(last_emit) >= PROGRESS_EMIT_MIN_BYTES {
                    last_emit = total_so_far;
                    let total_hint = if file_plan.filename == "model.int8.onnx" && known_total_bytes > 0 {
                        Some(known_total_bytes)
                    } else {
                        Some(estimated_total_bytes.max(total_so_far))
                    };
                    on_progress(total_so_far, total_hint);
                }
            }
            out.flush()?;
            drop(out);
            if file_written == 0 {
                return Err(H2tError::Network(format!(
                    "downloaded empty response for {} from {}",
                    file_plan.filename, file_plan.url
                )));
            }
            Ok(file_written)
        })();

        match write_res {
            Ok(written) => {
                if file_plan.dest_path.exists() {
                    let _ = fs::remove_file(&file_plan.dest_path);
                }
                fs::rename(&tmp_path, &file_plan.dest_path)?;
                completed_bytes = completed_bytes.saturating_add(written);
                let total_hint = if file_plan.filename == "model.int8.onnx" && known_total_bytes > 0 {
                    Some(known_total_bytes.max(completed_bytes))
                } else {
                    Some(estimated_total_bytes.max(completed_bytes))
                };
                on_progress(completed_bytes, total_hint);
            }
            Err(err) => {
                let _ = fs::remove_file(&tmp_path);
                return Err(err);
            }
        }
    }

    probe_voice_model_status_with_env(VoiceModelKind::Asr, config_dir, probe)
}

pub fn download_asr_model<F>(config_dir: &Path, on_progress: F) -> H2tResult<VoiceModelStatus>
where
    F: FnMut(u64, Option<u64>),
{
    let probe = VoiceModelProbeEnv::from_system_env();
    download_asr_model_with_env(config_dir, &probe, on_progress)
}

pub fn download_tts_model_with_env<F>(
    config_dir: &Path,
    probe: &VoiceModelProbeEnv,
    python_override: Option<&Path>,
    mut on_progress: F,
) -> H2tResult<VoiceModelStatus>
where
    F: FnMut(u64, Option<u64>),
{
    ensure_not_saved_games(config_dir)?;
    let hf_endpoint = resolve_hf_endpoint(probe.hf_endpoint.as_deref())?;
    let py_exe = python_override
        .map(Path::to_path_buf)
        .or_else(find_python_executable)
        .ok_or_else(|| {
            H2tError::not_found(
                "python_not_found",
                "Python executable not found on PATH; install Python 3 and `huggingface_hub` to download Qwen3-TTS",
            )
        })?;

    let log_dir = config_dir.join("runtime").join("logs");
    ensure_not_saved_games(&log_dir)?;
    fs::create_dir_all(&log_dir)?;
    let log_path = log_dir.join("voice_model_tts.log");
    let log_file = File::create(&log_path)?;
    let log_err = log_file.try_clone()?;

    let inline_py = r#"import os, sys
from huggingface_hub import snapshot_download
repo_id = sys.argv[1]
path = snapshot_download(repo_id=repo_id)
print("SNAPSHOT_DIR=" + str(path), flush=True)
"#;

    let mut cmd = Command::new(&py_exe);
    cmd.args(["-c", inline_py, TTS_REPO_ID])
        .env("PYTHONUNBUFFERED", "1")
        .env("HF_ENDPOINT", &hf_endpoint)
        .stdout(Stdio::from(log_file))
        .stderr(Stdio::from(log_err));

    if let Some(cache) = &probe.hf_hub_cache {
        ensure_not_saved_games(cache)?;
        fs::create_dir_all(cache)?;
        cmd.env("HF_HUB_CACHE", cache);
        cmd.env("HUGGINGFACE_HUB_CACHE", cache);
    }
    if let Some(hf_home) = &probe.hf_home {
        ensure_not_saved_games(hf_home)?;
        cmd.env("HF_HOME", hf_home);
    }

    #[cfg(target_os = "windows")]
    {
        use std::os::windows::process::CommandExt;
        const CREATE_NO_WINDOW: u32 = 0x0800_0000;
        cmd.creation_flags(CREATE_NO_WINDOW);
    }

    let mut child = cmd.spawn().map_err(|e| {
        H2tError::Io(std::io::Error::new(
            e.kind(),
            format!("failed starting Python {}: {e}", py_exe.display()),
        ))
    })?;

    let est_total_bytes = (TTS_ESTIMATED_TOTAL_MB * BYTES_PER_MIB) as u64;
    let mut last_poll = Instant::now() - Duration::from_secs(1);

    let exit_status = loop {
        if last_poll.elapsed() >= Duration::from_millis(400) {
            last_poll = Instant::now();
            if let Ok(st) = probe_voice_model_status_with_env(VoiceModelKind::Tts, config_dir, probe) {
                let bytes_on_disk = (st.downloaded_mb * BYTES_PER_MIB) as u64;
                on_progress(bytes_on_disk, Some(est_total_bytes.max(bytes_on_disk)));
            }
        }
        match child.try_wait()? {
            Some(status) => break status,
            None => std::thread::sleep(Duration::from_millis(150)),
        }
    };

    if !exit_status.success() {
        let log_tail = fs::read_to_string(&log_path).unwrap_or_default();
        let tail_line = log_tail
            .lines()
            .rev()
            .find(|l| !l.trim().is_empty())
            .unwrap_or("unknown Python error")
            .trim()
            .to_string();
        if log_tail.contains("No module named 'huggingface_hub'") {
            return Err(H2tError::not_found(
                "huggingface_hub_missing",
                format!(
                    "Python package `huggingface_hub` is not installed (`pip install huggingface_hub`). See {}",
                    log_path.display()
                ),
            ));
        }
        return Err(H2tError::Network(format!(
            "Qwen3-TTS snapshot_download failed (exit={:?}): {} (log: {})",
            exit_status.code(),
            tail_line,
            log_path.display()
        )));
    }

    let final_status = probe_voice_model_status_with_env(VoiceModelKind::Tts, config_dir, probe)?;
    let final_bytes = (final_status.downloaded_mb * BYTES_PER_MIB) as u64;
    on_progress(final_bytes, Some(final_bytes.max(1)));
    Ok(final_status)
}

pub fn download_tts_model<F>(config_dir: &Path, on_progress: F) -> H2tResult<VoiceModelStatus>
where
    F: FnMut(u64, Option<u64>),
{
    let probe = VoiceModelProbeEnv::from_system_env();
    download_tts_model_with_env(config_dir, &probe, None, on_progress)
}

pub fn download_voice_model_sync<F>(
    kind: VoiceModelKind,
    config_dir: &Path,
    on_progress: F,
) -> H2tResult<VoiceModelStatus>
where
    F: FnMut(u64, Option<u64>),
{
    match kind {
        VoiceModelKind::Asr => download_asr_model(config_dir, on_progress),
        VoiceModelKind::Tts => download_tts_model(config_dir, on_progress),
    }
}
