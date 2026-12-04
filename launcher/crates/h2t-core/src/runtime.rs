use std::fs;
use std::io::Read;
use std::path::{Path, PathBuf};

use serde::{Deserialize, Serialize};
use sha2::{Digest, Sha256};

use crate::config::ensure_not_saved_games;
use crate::env::current_platform;
use crate::error::{ExitCode, H2tError, H2tResult};
use crate::voice::validate_https_url;

pub const ANTIGRAVITY_OFFICIAL_DOWNLOAD_URL: &str = "https://antigravity.google/download";
pub const CLAUDE_OFFICIAL_DOWNLOAD_URL: &str = "https://docs.anthropic.com/en/docs/claude-code";
pub const CODEX_OFFICIAL_DOWNLOAD_URL: &str = "https://github.com/openai/codex";

pub const ANTIGRAVITY_PROMPT_ZH: &str =
    "未检测到 Antigravity（现已支持香港等地区），是否由启动器自动下载并安装？";

pub const MAX_INSTALLER_DOWNLOAD_BYTES: u64 = 512 * 1024 * 1024;

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
pub struct OfficialInstallPlan {
    pub runtime: String,
    pub platform: String,
    pub official_download_url: String,
    pub package_manager_command: Vec<String>,
    pub package_manager_preview: String,
    pub notes: String,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
pub struct DetectedRuntime {
    pub id: String,
    pub display_name: String,
    pub primary: bool,
    pub installed: bool,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub executable_path: Option<PathBuf>,
    pub candidates_checked: Vec<String>,
    pub official_download_url: String,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
pub struct RuntimeCheckReport {
    pub platform: String,
    pub antigravity_ready: bool,
    pub any_agent_ready: bool,
    pub recommended_runtime: String,
    pub needs_install_prompt: bool,
    pub prompt_message_zh: String,
    pub runtimes: Vec<DetectedRuntime>,
    pub official_install_plan: OfficialInstallPlan,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
pub struct InstallProgressEvent {
    pub stage: String,
    pub percent: u8,
    pub message: String,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
pub struct RuntimeInstallOptions {
    pub runtime: String,
    /// Explicit user confirmation flag. When false, NEVER downloads or installs silently.
    pub yes: bool,
    pub dry_run: bool,
    pub dest_dir: PathBuf,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub expected_sha256: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub download_url_override: Option<String>,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
pub struct RuntimeInstallResult {
    pub ok: bool,
    /// `awaiting_confirmation` | `planned` | `downloaded` | `fallback_manual_url`
    pub status: String,
    pub exit_code: i32,
    pub runtime: String,
    pub platform: String,
    pub confirmed: bool,
    pub dry_run: bool,
    pub downloaded: bool,
    pub degraded: bool,
    pub prompt_message_zh: String,
    pub official_download_url: String,
    pub next_command: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub downloaded_file: Option<PathBuf>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub sha256: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub bytes_downloaded: Option<u64>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub error: Option<String>,
    pub install_plan: OfficialInstallPlan,
    pub progress_events: Vec<InstallProgressEvent>,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct DownloadOutcome {
    pub status_code: u16,
    pub content_type: String,
    pub bytes: Vec<u8>,
}

/// Pluggable downloader trait so unit tests use deterministic mocks without real internet access.
pub trait RuntimeDownloader {
    fn download(&self, url: &str) -> Result<DownloadOutcome, String>;
}

/// Official HTTPS downloader backed by `ureq` (rustls, bounded timeout and size).
pub struct HttpRuntimeDownloader {
    pub timeout_secs: u64,
}

impl Default for HttpRuntimeDownloader {
    fn default() -> Self {
        Self { timeout_secs: 30 }
    }
}

impl RuntimeDownloader for HttpRuntimeDownloader {
    fn download(&self, url: &str) -> Result<DownloadOutcome, String> {
        let resp = ureq::get(url)
            .timeout(std::time::Duration::from_secs(self.timeout_secs))
            .call()
            .map_err(|e| format!("HTTPS download failed: {e}"))?;
        let status_code = resp.status();
        let content_type = resp.content_type().to_string();
        let mut bytes = Vec::new();
        resp.into_reader()
            .take(MAX_INSTALLER_DOWNLOAD_BYTES + 1)
            .read_to_end(&mut bytes)
            .map_err(|e| format!("failed reading response body: {e}"))?;
        if bytes.len() as u64 > MAX_INSTALLER_DOWNLOAD_BYTES {
            return Err(format!(
                "installer download exceeded maximum limit of {MAX_INSTALLER_DOWNLOAD_BYTES} bytes"
            ));
        }
        Ok(DownloadOutcome {
            status_code,
            content_type,
            bytes,
        })
    }
}

pub fn official_install_plan_for(runtime: &str, platform: &str) -> H2tResult<OfficialInstallPlan> {
    match runtime {
        "antigravity" => {
            let (cmd, notes) = match platform {
                "windows" => (
                    vec![
                        "winget".into(),
                        "install".into(),
                        "--id".into(),
                        "Google.Antigravity".into(),
                        "--source".into(),
                        "winget".into(),
                        "--accept-source-agreements".into(),
                        "--accept-package-agreements".into(),
                    ],
                    "官方渠道：优先使用 Windows Winget 或从 https://antigravity.google/download 获取官方安装包（现已支持香港等地区，绝不做任何绕过或破解）。".into(),
                ),
                "macos" => (
                    vec![
                        "brew".into(),
                        "install".into(),
                        "--cask".into(),
                        "antigravity".into(),
                    ],
                    "官方渠道：使用 Homebrew Cask 或从 https://antigravity.google/download 获取官方 macOS 安装包。".into(),
                ),
                _ => (
                    vec![
                        "xdg-open".into(),
                        ANTIGRAVITY_OFFICIAL_DOWNLOAD_URL.into(),
                    ],
                    "官方渠道：从 https://antigravity.google/download 获取官方 Linux / Steam Deck 安装包。".into(),
                ),
            };
            let preview = cmd.join(" ");
            Ok(OfficialInstallPlan {
                runtime: "antigravity".into(),
                platform: platform.into(),
                official_download_url: ANTIGRAVITY_OFFICIAL_DOWNLOAD_URL.into(),
                package_manager_command: cmd,
                package_manager_preview: preview,
                notes,
            })
        }
        "claude" => Ok(OfficialInstallPlan {
            runtime: "claude".into(),
            platform: platform.into(),
            official_download_url: CLAUDE_OFFICIAL_DOWNLOAD_URL.into(),
            package_manager_command: vec!["npm".into(), "install".into(), "-g".into(), "@anthropic-ai/claude-code".into()],
            package_manager_preview: "npm install -g @anthropic-ai/claude-code".into(),
            notes: "官方渠道：Anthropic Claude Code CLI".into(),
        }),
        "codex" => Ok(OfficialInstallPlan {
            runtime: "codex".into(),
            platform: platform.into(),
            official_download_url: CODEX_OFFICIAL_DOWNLOAD_URL.into(),
            package_manager_command: vec!["npm".into(), "install".into(), "-g".into(), "@openai/codex".into()],
            package_manager_preview: "npm install -g @openai/codex".into(),
            notes: "官方渠道：OpenAI Codex CLI".into(),
        }),
        _ => Err(H2tError::validation_field(
            "unsupported_runtime",
            "runtime",
            format!("unsupported runtime {runtime:?}; expected antigravity | claude | codex"),
        )),
    }
}

fn default_search_dirs() -> Vec<PathBuf> {
    let mut dirs = Vec::new();
    if let Some(path_var) = std::env::var_os("PATH") {
        for p in std::env::split_paths(&path_var) {
            if !p.as_os_str().is_empty() && !dirs.contains(&p) {
                dirs.push(p);
            }
        }
    }

    #[cfg(target_os = "windows")]
    {
        if let Ok(local) = std::env::var("LOCALAPPDATA") {
            let base = PathBuf::from(local);
            dirs.push(base.join("Programs").join("Antigravity"));
            dirs.push(base.join("Programs").join("Antigravity").join("bin"));
            dirs.push(base.join("Antigravity"));
        }
        if let Ok(profile) = std::env::var("USERPROFILE") {
            let base = PathBuf::from(profile);
            dirs.push(base.join(".local").join("bin"));
            dirs.push(base.join(".antigravity").join("bin"));
        }
    }

    #[cfg(not(target_os = "windows"))]
    {
        if let Ok(home) = std::env::var("HOME") {
            let base = PathBuf::from(home);
            dirs.push(base.join(".local/bin"));
            dirs.push(base.join(".antigravity/bin"));
        }
        dirs.push(PathBuf::from("/usr/local/bin"));
        dirs.push(PathBuf::from("/opt/homebrew/bin"));
        dirs.push(PathBuf::from("/Applications/Antigravity.app/Contents/MacOS"));
    }

    dirs
}

fn probe_candidates(search_dirs: &[PathBuf], base_names: &[&str]) -> (Option<PathBuf>, Vec<String>) {
    let mut checked = Vec::new();
    let exts: &[&str] = if cfg!(target_os = "windows") {
        &[".exe", ".cmd", ".bat", ""]
    } else {
        &["", ".sh"]
    };

    for &name in base_names {
        for &ext in exts {
            let fname = format!("{name}{ext}");
            if !checked.contains(&fname) {
                checked.push(fname.clone());
            }
            for dir in search_dirs {
                let candidate = dir.join(&fname);
                if candidate.is_file() {
                    return (Some(candidate), checked);
                }
            }
        }
    }
    (None, checked)
}

/// Probes whether `antigravity`/`agy` (and optional CLIs `claude`, `codex`) are installed
/// using the current process environment and standard OS install paths.
pub fn check_agent_runtime() -> RuntimeCheckReport {
    check_runtimes(None)
}

/// Probes whether `antigravity`/`agy` (and optional CLIs `claude`, `codex`) are installed.
/// Pass `Some(&[...])` for deterministic isolated unit testing.
pub fn check_runtimes(search_dirs_override: Option<&[PathBuf]>) -> RuntimeCheckReport {
    let platform = current_platform();
    let owned_dirs: Vec<PathBuf>;
    let dirs: &[PathBuf] = match search_dirs_override {
        Some(custom) => custom,
        None => {
            owned_dirs = default_search_dirs();
            &owned_dirs
        }
    };

    let specs: &[(&str, &str, bool, &[&str], &str)] = &[
        (
            "antigravity",
            "Google Antigravity (agy)",
            true,
            &["agy", "antigravity"],
            ANTIGRAVITY_OFFICIAL_DOWNLOAD_URL,
        ),
        (
            "claude",
            "Claude Code CLI",
            false,
            &["claude"],
            CLAUDE_OFFICIAL_DOWNLOAD_URL,
        ),
        (
            "codex",
            "OpenAI Codex CLI",
            false,
            &["codex"],
            CODEX_OFFICIAL_DOWNLOAD_URL,
        ),
    ];

    let mut runtimes = Vec::with_capacity(specs.len());
    for &(id, display_name, primary, names, url) in specs {
        let (found_path, candidates_checked) = probe_candidates(dirs, names);
        runtimes.push(DetectedRuntime {
            id: id.into(),
            display_name: display_name.into(),
            primary,
            installed: found_path.is_some(),
            executable_path: found_path,
            candidates_checked,
            official_download_url: url.into(),
        });
    }

    let antigravity_ready = runtimes
        .iter()
        .find(|r| r.id == "antigravity")
        .map(|r| r.installed)
        .unwrap_or(false);
    let any_agent_ready = runtimes.iter().any(|r| r.installed);

    let official_install_plan =
        official_install_plan_for("antigravity", platform).expect("antigravity plan");

    RuntimeCheckReport {
        platform: platform.into(),
        antigravity_ready,
        any_agent_ready,
        recommended_runtime: "antigravity".into(),
        needs_install_prompt: !any_agent_ready,
        prompt_message_zh: ANTIGRAVITY_PROMPT_ZH.into(),
        runtimes,
        official_install_plan,
    }
}

fn validate_sha256_hex(raw: &str) -> H2tResult<String> {
    let norm = raw.trim().to_ascii_lowercase();
    if norm.len() != 64 || !norm.bytes().all(|b| b.is_ascii_hexdigit()) {
        return Err(H2tError::validation_field(
            "invalid_sha256",
            "expectedSha256",
            "expectedSha256 must be 64 hexadecimal characters",
        ));
    }
    Ok(norm)
}

/// Consent-gated official runtime installation flow.
///
/// Hard invariant: when `opts.yes == false`, NEVER downloads or runs any installer; returns
/// `status = "awaiting_confirmation"` and `exit_code = 5` (`ExitCode::AwaitingConfirmation`).
pub fn install_runtime(
    opts: &RuntimeInstallOptions,
    downloader: &dyn RuntimeDownloader,
) -> H2tResult<RuntimeInstallResult> {
    let runtime = opts.runtime.trim().to_ascii_lowercase();
    let platform = current_platform();
    let install_plan = official_install_plan_for(&runtime, platform)?;
    ensure_not_saved_games(&opts.dest_dir)?;

    let expected_sha = match opts.expected_sha256.as_deref() {
        Some(s) if !s.trim().is_empty() => Some(validate_sha256_hex(s)?),
        _ => None,
    };

    let download_url = match opts.download_url_override.as_deref() {
        Some(u) if !u.trim().is_empty() => validate_https_url(u, "downloadUrl")?,
        _ => install_plan.official_download_url.clone(),
    };

    let next_command = format!("h2t agent runtime install --runtime {runtime} --yes");

    // 1. Consent gate: NEVER download silently without `--yes`!
    if !opts.yes {
        return Ok(RuntimeInstallResult {
            ok: false,
            status: "awaiting_confirmation".into(),
            exit_code: ExitCode::AwaitingConfirmation.as_i32(),
            runtime,
            platform: platform.into(),
            confirmed: false,
            dry_run: opts.dry_run,
            downloaded: false,
            degraded: false,
            prompt_message_zh: ANTIGRAVITY_PROMPT_ZH.into(),
            official_download_url: download_url,
            next_command,
            downloaded_file: None,
            sha256: None,
            bytes_downloaded: None,
            error: None,
            install_plan,
            progress_events: vec![InstallProgressEvent {
                stage: "awaiting_confirmation".into(),
                percent: 0,
                message: format!(
                    "{ANTIGRAVITY_PROMPT_ZH} (未传 --yes，已阻止静默下载；确认后请传 --yes)"
                ),
            }],
        });
    }

    // 2. Dry-run preview after consent
    if opts.dry_run {
        return Ok(RuntimeInstallResult {
            ok: true,
            status: "planned".into(),
            exit_code: ExitCode::Ok.as_i32(),
            runtime,
            platform: platform.into(),
            confirmed: true,
            dry_run: true,
            downloaded: false,
            degraded: false,
            prompt_message_zh: ANTIGRAVITY_PROMPT_ZH.into(),
            official_download_url: download_url.clone(),
            next_command,
            downloaded_file: None,
            sha256: expected_sha,
            bytes_downloaded: None,
            error: None,
            install_plan,
            progress_events: vec![
                InstallProgressEvent {
                    stage: "consent_confirmed".into(),
                    percent: 15,
                    message: "已确认用户授权 (--yes)".into(),
                },
                InstallProgressEvent {
                    stage: "download_planned".into(),
                    percent: 60,
                    message: format!("计划从官方渠道获取安装包: {download_url}"),
                },
                InstallProgressEvent {
                    stage: "verify_and_install_planned".into(),
                    percent: 100,
                    message: "计划校验 HTTP 状态与 SHA-256 后引导官方安装流程 (--dry-run 未执行外网请求)".into(),
                },
            ],
        });
    }

    // 3. Confirmed live download via official HTTPS channel with progress + SHA/HTTP verification
    let mut progress_events = vec![
        InstallProgressEvent {
            stage: "consent_confirmed".into(),
            percent: 10,
            message: "已获得用户明确授权 (--yes)，开始连接官方下载渠道".into(),
        },
        InstallProgressEvent {
            stage: "downloading".into(),
            percent: 35,
            message: format!("正在从官方地址下载 {runtime}: {download_url}"),
        },
    ];

    match downloader.download(&download_url) {
        Ok(outcome) => {
            if !(200..300).contains(&outcome.status_code) {
                let reason = format!(
                    "official download returned HTTP status {}",
                    outcome.status_code
                );
                progress_events.push(InstallProgressEvent {
                    stage: "fallback_manual_url".into(),
                    percent: 100,
                    message: format!("下载受限（{reason}），已优雅降级为官方下载页链接"),
                });
                return Ok(RuntimeInstallResult {
                    ok: false,
                    status: "fallback_manual_url".into(),
                    exit_code: ExitCode::Ok.as_i32(),
                    runtime,
                    platform: platform.into(),
                    confirmed: true,
                    dry_run: false,
                    downloaded: false,
                    degraded: true,
                    prompt_message_zh: ANTIGRAVITY_PROMPT_ZH.into(),
                    official_download_url: download_url,
                    next_command,
                    downloaded_file: None,
                    sha256: None,
                    bytes_downloaded: None,
                    error: Some(reason),
                    install_plan,
                    progress_events,
                });
            }

            if outcome.bytes.is_empty() {
                let reason = "official download returned empty payload".to_string();
                progress_events.push(InstallProgressEvent {
                    stage: "fallback_manual_url".into(),
                    percent: 100,
                    message: "官方响应内容为空，已降级为手动打开官方下载页".into(),
                });
                return Ok(RuntimeInstallResult {
                    ok: false,
                    status: "fallback_manual_url".into(),
                    exit_code: ExitCode::Ok.as_i32(),
                    runtime,
                    platform: platform.into(),
                    confirmed: true,
                    dry_run: false,
                    downloaded: false,
                    degraded: true,
                    prompt_message_zh: ANTIGRAVITY_PROMPT_ZH.into(),
                    official_download_url: download_url,
                    next_command,
                    downloaded_file: None,
                    sha256: None,
                    bytes_downloaded: Some(0),
                    error: Some(reason),
                    install_plan,
                    progress_events,
                });
            }

            let actual_sha = hex::encode(Sha256::digest(&outcome.bytes));
            progress_events.push(InstallProgressEvent {
                stage: "verifying_sha256".into(),
                percent: 75,
                message: format!("已计算下载内容 SHA-256: {actual_sha}"),
            });

            if let Some(exp) = &expected_sha {
                if &actual_sha != exp {
                    return Err(H2tError::security(
                        "sha256_mismatch",
                        format!("installer SHA-256 mismatch: expected {exp}, got {actual_sha}"),
                    ));
                }
            }

            fs::create_dir_all(&opts.dest_dir)?;
            let ext = if outcome.content_type.contains("html") {
                "html"
            } else if platform == "windows" {
                "exe"
            } else if platform == "macos" {
                "dmg"
            } else {
                "tar.gz"
            };
            let out_file = opts.dest_dir.join(format!("{runtime}-installer.{ext}"));
            fs::write(&out_file, &outcome.bytes)?;

            progress_events.push(InstallProgressEvent {
                stage: "ready_to_install".into(),
                percent: 100,
                message: format!(
                    "官方安装包已校验并保存至 {} ({} bytes)",
                    out_file.display(),
                    outcome.bytes.len()
                ),
            });

            Ok(RuntimeInstallResult {
                ok: true,
                status: "downloaded".into(),
                exit_code: ExitCode::Ok.as_i32(),
                runtime,
                platform: platform.into(),
                confirmed: true,
                dry_run: false,
                downloaded: true,
                degraded: false,
                prompt_message_zh: ANTIGRAVITY_PROMPT_ZH.into(),
                official_download_url: download_url,
                next_command,
                downloaded_file: Some(out_file),
                sha256: Some(actual_sha),
                bytes_downloaded: Some(outcome.bytes.len() as u64),
                error: None,
                install_plan,
                progress_events,
            })
        }
        Err(reason) => {
            // Graceful degradation: never hang or crash when network is restricted
            progress_events.push(InstallProgressEvent {
                stage: "fallback_manual_url".into(),
                percent: 100,
                message: format!(
                    "网络或下载受限（{reason}），已优雅降级为提供官方下载页链接：{download_url}"
                ),
            });
            Ok(RuntimeInstallResult {
                ok: false,
                status: "fallback_manual_url".into(),
                exit_code: ExitCode::Ok.as_i32(),
                runtime,
                platform: platform.into(),
                confirmed: true,
                dry_run: false,
                downloaded: false,
                degraded: true,
                prompt_message_zh: ANTIGRAVITY_PROMPT_ZH.into(),
                official_download_url: download_url,
                next_command,
                downloaded_file: None,
                sha256: None,
                bytes_downloaded: None,
                error: Some(reason),
                install_plan,
                progress_events,
            })
        }
    }
}

/// Convenience helper for production callers using `HttpRuntimeDownloader`.
pub fn install_runtime_live(opts: &RuntimeInstallOptions) -> H2tResult<RuntimeInstallResult> {
    install_runtime(opts, &HttpRuntimeDownloader::default())
}

/// Checks whether a given destination directory is safe (not inside `Saved Games`).
pub fn validate_install_dest(dest: &Path) -> H2tResult<()> {
    ensure_not_saved_games(dest)
}
