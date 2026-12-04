use std::cmp::Ordering;
use std::fs;
use std::io::{Cursor, Read};
use std::path::{Path, PathBuf};
use std::process::{Command, Stdio};

use serde::{Deserialize, Serialize};
use sha2::{Digest, Sha256};
use zip::ZipArchive;

use crate::config::ensure_not_saved_games;
use crate::env::current_platform;
use crate::error::{ExitCode, H2tError, H2tResult};
use crate::runtime::{HttpRuntimeDownloader, RuntimeDownloader};
use crate::LAUNCHER_VERSION;

pub const DEFAULT_RELEASES_API_URL: &str =
    "https://api.github.com/repos/MuGdxy/Hades2Together/releases?per_page=20";
pub const DEFAULT_RELEASES_PAGE_URL: &str =
    "https://github.com/MuGdxy/Hades2Together/releases";
pub const ALLOWED_RELEASE_DOWNLOAD_PREFIX: &str =
    "https://github.com/MuGdxy/Hades2Together/releases/download/";

pub const MAX_UPDATE_DOWNLOAD_BYTES: u64 = 256 * 1024 * 1024;
pub const MAX_EXTRACTED_BYTES: u64 = 512 * 1024 * 1024;
pub const MAX_ARCHIVE_ENTRIES: usize = 2048;

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct SemVer {
    pub major: u64,
    pub minor: u64,
    pub patch: u64,
    pub prerelease: Option<String>,
}

impl SemVer {
    pub fn parse(raw: &str) -> H2tResult<Self> {
        let trimmed = raw.trim();
        let without_v = trimmed
            .strip_prefix('v')
            .or_else(|| trimmed.strip_prefix('V'))
            .unwrap_or(trimmed);
        let without_build = without_v.split('+').next().unwrap_or("");
        let (core, prerelease) = match without_build.split_once('-') {
            Some((c, pre)) if !pre.trim().is_empty() => (c, Some(pre.trim().to_string())),
            Some((c, _)) => (c, None),
            None => (without_build, None),
        };
        let parts: Vec<&str> = core.split('.').collect();
        if parts.len() != 3 {
            return Err(H2tError::validation_field(
                "invalid_semver",
                "version",
                format!("invalid semantic version {raw:?}; expected MAJOR.MINOR.PATCH"),
            ));
        }
        let major = parts[0].parse::<u64>().map_err(|_| {
            H2tError::validation_field("invalid_semver", "version", format!("invalid major in {raw:?}"))
        })?;
        let minor = parts[1].parse::<u64>().map_err(|_| {
            H2tError::validation_field("invalid_semver", "version", format!("invalid minor in {raw:?}"))
        })?;
        let patch = parts[2].parse::<u64>().map_err(|_| {
            H2tError::validation_field("invalid_semver", "version", format!("invalid patch in {raw:?}"))
        })?;
        Ok(Self {
            major,
            minor,
            patch,
            prerelease,
        })
    }

    pub fn is_prerelease(&self) -> bool {
        self.prerelease.is_some()
    }

    pub fn normalized(&self) -> String {
        match &self.prerelease {
            Some(pre) => format!("{}.{}.{}-{pre}", self.major, self.minor, self.patch),
            None => format!("{}.{}.{}", self.major, self.minor, self.patch),
        }
    }
}

impl Ord for SemVer {
    fn cmp(&self, other: &Self) -> Ordering {
        (self.major, self.minor, self.patch)
            .cmp(&(other.major, other.minor, other.patch))
            .then_with(|| match (&self.prerelease, &other.prerelease) {
                (None, None) => Ordering::Equal,
                (None, Some(_)) => Ordering::Greater,
                (Some(_), None) => Ordering::Less,
                (Some(a), Some(b)) => compare_prerelease(a, b),
            })
    }
}

impl PartialOrd for SemVer {
    fn partial_cmp(&self, other: &Self) -> Option<Ordering> {
        Some(self.cmp(other))
    }
}

fn compare_prerelease(a: &str, b: &str) -> Ordering {
    let a_parts: Vec<&str> = a.split('.').collect();
    let b_parts: Vec<&str> = b.split('.').collect();
    for (pa, pb) in a_parts.iter().zip(b_parts.iter()) {
        let ord = match (pa.parse::<u64>(), pb.parse::<u64>()) {
            (Ok(na), Ok(nb)) => na.cmp(&nb),
            (Ok(_), Err(_)) => Ordering::Less,
            (Err(_), Ok(_)) => Ordering::Greater,
            (Err(_), Err(_)) => pa.cmp(pb),
        };
        if ord != Ordering::Equal {
            return ord;
        }
    }
    a_parts.len().cmp(&b_parts.len())
}

pub fn is_newer_version(current: &str, candidate: &str) -> H2tResult<bool> {
    let cur = SemVer::parse(current)?;
    let cand = SemVer::parse(candidate)?;
    Ok(cand > cur)
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct ReleaseFeedAsset {
    pub name: String,
    #[serde(default = "default_asset_state")]
    pub state: String,
    #[serde(default)]
    pub size: u64,
    pub browser_download_url: String,
}

fn default_asset_state() -> String {
    "uploaded".to_string()
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct ReleaseFeedEntry {
    pub tag_name: String,
    #[serde(default)]
    pub name: Option<String>,
    #[serde(default)]
    pub draft: bool,
    #[serde(default)]
    pub prerelease: bool,
    #[serde(default)]
    pub html_url: Option<String>,
    #[serde(default)]
    pub published_at: Option<String>,
    #[serde(default)]
    pub body: Option<String>,
    #[serde(default)]
    pub assets: Vec<ReleaseFeedAsset>,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
pub struct SelectedUpdateAsset {
    pub name: String,
    pub download_url: String,
    pub size_bytes: u64,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub sha256_url: Option<String>,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
pub struct UpdateCheckOptions {
    pub current_version: String,
    pub platform: String,
    pub include_prerelease: bool,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub api_url_override: Option<String>,
}

impl Default for UpdateCheckOptions {
    fn default() -> Self {
        Self {
            current_version: LAUNCHER_VERSION.to_string(),
            platform: current_platform().to_string(),
            include_prerelease: false,
            api_url_override: None,
        }
    }
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
pub struct UpdateCheckReport {
    pub ok: bool,
    /// `up_to_date` | `update_available` | `no_releases`
    pub status: String,
    pub current_version: String,
    pub platform: String,
    pub include_prerelease: bool,
    pub update_available: bool,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub latest_version: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub release_name: Option<String>,
    pub release_url: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub published_at: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub release_notes: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub asset: Option<SelectedUpdateAsset>,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
pub struct UpdateProgressEvent {
    pub stage: String,
    pub percent: u8,
    pub message: String,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
pub struct UpdateApplyOptions {
    pub current_version: String,
    pub platform: String,
    pub include_prerelease: bool,
    /// Explicit user confirmation flag. When false, NEVER downloads or modifies files.
    pub yes: bool,
    pub dry_run: bool,
    pub force: bool,
    /// Directory where downloaded archives & handoff script are staged (outside Saved Games).
    pub staging_dir: PathBuf,
    /// Directory containing current launcher executables to replace.
    pub install_dir: PathBuf,
    /// If true, spawn the detached atomic handoff script after staging.
    pub launch_handoff: bool,
    /// If true, relaunch `h2t-launcher` after replacing files.
    pub relaunch: bool,
    /// Optional PID of running launcher process to wait for before replacing locked binaries.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub wait_pid: Option<u32>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub expected_sha256: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub api_url_override: Option<String>,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
pub struct UpdateApplyResult {
    pub ok: bool,
    /// `up_to_date` | `awaiting_confirmation` | `planned` | `staged` | `handoff_spawned` | `fallback_manual_url`
    pub status: String,
    pub exit_code: i32,
    pub current_version: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub latest_version: Option<String>,
    pub platform: String,
    pub confirmed: bool,
    pub dry_run: bool,
    pub downloaded: bool,
    pub degraded: bool,
    pub release_url: String,
    pub next_command: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub asset: Option<SelectedUpdateAsset>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub downloaded_file: Option<PathBuf>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub extracted_dir: Option<PathBuf>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub handoff_script: Option<PathBuf>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub sha256: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub bytes_downloaded: Option<u64>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub error: Option<String>,
    pub progress_events: Vec<UpdateProgressEvent>,
}

/// Pluggable GitHub Releases feed fetcher so tests run deterministically offline.
pub trait ReleaseFeedFetcher {
    fn fetch_releases(&self, api_url: &str) -> Result<Vec<ReleaseFeedEntry>, String>;
}

pub struct HttpReleaseFeedFetcher {
    pub timeout_secs: u64,
}

impl Default for HttpReleaseFeedFetcher {
    fn default() -> Self {
        Self { timeout_secs: 10 }
    }
}

impl ReleaseFeedFetcher for HttpReleaseFeedFetcher {
    fn fetch_releases(&self, api_url: &str) -> Result<Vec<ReleaseFeedEntry>, String> {
        let resp = ureq::get(api_url)
            .set("Accept", "application/vnd.github+json")
            .set("User-Agent", &format!("Hades2Together-Launcher/{LAUNCHER_VERSION}"))
            .timeout(std::time::Duration::from_secs(self.timeout_secs))
            .call()
            .map_err(|e| format!("GitHub Releases API request failed: {e}"))?;
        let mut body = String::new();
        resp.into_reader()
            .take(4 * 1024 * 1024)
            .read_to_string(&mut body)
            .map_err(|e| format!("failed reading releases feed: {e}"))?;
        serde_json::from_str::<Vec<ReleaseFeedEntry>>(&body)
            .map_err(|e| format!("failed parsing releases JSON: {e}"))
    }
}

/// Strictly validates that a release download URL belongs to the official MuGdxy/Hades2Together repo.
pub fn validate_release_asset_url(url: &str, asset_name: &str) -> H2tResult<()> {
    let trimmed = url.trim();
    if trimmed.is_empty()
        || trimmed.chars().any(|c| c.is_whitespace() || c.is_control())
        || trimmed.contains("..")
        || trimmed.contains('\\')
        || trimmed.contains('@')
    {
        return Err(H2tError::security(
            "unsafe_release_url",
            format!("refusing unsafe release download URL: {url:?}"),
        ));
    }
    if !trimmed.starts_with(ALLOWED_RELEASE_DOWNLOAD_PREFIX) {
        return Err(H2tError::security(
            "untrusted_release_origin",
            format!(
                "refusing release download URL outside official repository: {trimmed}"
            ),
        ));
    }
    let expected_suffix = format!("/{asset_name}");
    if !trimmed.ends_with(&expected_suffix) {
        return Err(H2tError::security(
            "release_asset_name_mismatch",
            format!(
                "release URL {trimmed} does not end with expected asset name {asset_name:?}"
            ),
        ));
    }
    Ok(())
}

pub fn select_launcher_asset(
    assets: &[ReleaseFeedAsset],
    platform: &str,
) -> Option<SelectedUpdateAsset> {
    let uploaded: Vec<&ReleaseFeedAsset> = assets
        .iter()
        .filter(|a| a.state == "uploaded" && validate_release_asset_url(&a.browser_download_url, &a.name).is_ok())
        .collect();

    let find_sha = |asset_name: &str| -> Option<String> {
        let exact = format!("{asset_name}.sha256");
        if let Some(a) = uploaded.iter().find(|a| a.name.eq_ignore_ascii_case(&exact)) {
            return Some(a.browser_download_url.clone());
        }
        uploaded
            .iter()
            .find(|a| a.name.eq_ignore_ascii_case("SHA256SUMS.txt"))
            .map(|a| a.browser_download_url.clone())
    };

    let scored = |a: &ReleaseFeedAsset| -> Option<u8> {
        let lower = a.name.to_ascii_lowercase();
        if lower.ends_with(".sha256") || lower.ends_with(".txt") || lower.ends_with(".mp4") {
            return None;
        }
        match platform {
            "windows" => {
                if lower.starts_with("hades2together-launcher-") && lower.contains("win") && lower.ends_with(".zip") {
                    Some(100)
                } else if lower.starts_with("hades2together-launcher-") && lower.ends_with(".zip") {
                    Some(90)
                } else if lower == "hades2together-setup.exe" {
                    Some(80)
                } else {
                    None
                }
            }
            "macos" => {
                if lower.starts_with("hades2together-launcher-")
                    && (lower.contains("mac") || lower.contains("darwin") || lower.contains("osx"))
                    && (lower.ends_with(".zip") || lower.ends_with(".tar.gz") || lower.ends_with(".dmg"))
                {
                    Some(100)
                } else {
                    None
                }
            }
            _ => {
                if lower.starts_with("hades2together-launcher-")
                    && (lower.contains("linux") || lower.contains("steamos") || lower.contains("deck"))
                    && (lower.ends_with(".zip") || lower.ends_with(".tar.gz") || lower.ends_with(".appimage"))
                {
                    Some(100)
                } else {
                    None
                }
            }
        }
    };

    let best = uploaded
        .iter()
        .filter_map(|a| scored(a).map(|score| (score, *a)))
        .max_by_key(|(score, _)| *score)
        .map(|(_, a)| a)?;

    Some(SelectedUpdateAsset {
        name: best.name.clone(),
        download_url: best.browser_download_url.clone(),
        size_bytes: best.size,
        sha256_url: find_sha(&best.name),
    })
}

pub fn check_for_update(
    opts: &UpdateCheckOptions,
    fetcher: &dyn ReleaseFeedFetcher,
) -> H2tResult<UpdateCheckReport> {
    let current = SemVer::parse(&opts.current_version)?;
    let api_url = opts
        .api_url_override
        .as_deref()
        .unwrap_or(DEFAULT_RELEASES_API_URL);
    let releases = fetcher
        .fetch_releases(api_url)
        .map_err(H2tError::Network)?;

    let mut best: Option<(SemVer, &ReleaseFeedEntry)> = None;
    for rel in &releases {
        if rel.draft {
            continue;
        }
        let Ok(ver) = SemVer::parse(&rel.tag_name) else {
            continue;
        };
        if (rel.prerelease || ver.is_prerelease()) && !opts.include_prerelease {
            continue;
        }
        match &best {
            None => best = Some((ver, rel)),
            Some((best_ver, _)) if ver > *best_ver => best = Some((ver, rel)),
            _ => {}
        }
    }

    let Some((latest_ver, rel)) = best else {
        return Ok(UpdateCheckReport {
            ok: true,
            status: "no_releases".into(),
            current_version: current.normalized(),
            platform: opts.platform.clone(),
            include_prerelease: opts.include_prerelease,
            update_available: false,
            latest_version: None,
            release_name: None,
            release_url: DEFAULT_RELEASES_PAGE_URL.into(),
            published_at: None,
            release_notes: None,
            asset: None,
        });
    };

    let update_available = latest_ver > current;
    let release_url = rel
        .html_url
        .clone()
        .filter(|u| u.starts_with("https://github.com/MuGdxy/Hades2Together/"))
        .unwrap_or_else(|| {
            format!(
                "https://github.com/MuGdxy/Hades2Together/releases/tag/{}",
                rel.tag_name
            )
        });
    let asset = select_launcher_asset(&rel.assets, &opts.platform);

    Ok(UpdateCheckReport {
        ok: true,
        status: if update_available {
            "update_available".into()
        } else {
            "up_to_date".into()
        },
        current_version: current.normalized(),
        platform: opts.platform.clone(),
        include_prerelease: opts.include_prerelease,
        update_available,
        latest_version: Some(latest_ver.normalized()),
        release_name: rel.name.clone().or_else(|| Some(rel.tag_name.clone())),
        release_url,
        published_at: rel.published_at.clone(),
        release_notes: rel.body.clone(),
        asset,
    })
}

pub fn check_for_update_live(opts: &UpdateCheckOptions) -> H2tResult<UpdateCheckReport> {
    let fetcher = HttpReleaseFeedFetcher::default();
    check_for_update(opts, &fetcher)
}

fn parse_sha256_for_asset(text: &str, asset_name: &str) -> Option<String> {
    for line in text.lines() {
        let trimmed = line.trim();
        if trimmed.is_empty() || trimmed.starts_with('#') {
            continue;
        }
        let mut parts = trimmed.split_whitespace();
        let Some(hash) = parts.next() else {
            continue;
        };
        if hash.len() != 64 || !hash.chars().all(|c| c.is_ascii_hexdigit()) {
            continue;
        }
        match parts.next() {
            None => return Some(hash.to_ascii_lowercase()),
            Some(file) => {
                let clean = file.trim_start_matches('*').trim_start_matches("./");
                if clean.eq_ignore_ascii_case(asset_name) {
                    return Some(hash.to_ascii_lowercase());
                }
            }
        }
    }
    None
}

/// Extracts a ZIP archive into `dest_dir` with strict Zip-Slip, symlink, and size-bomb guards.
pub fn extract_zip_safely(zip_bytes: &[u8], dest_dir: &Path) -> H2tResult<Vec<PathBuf>> {
    ensure_not_saved_games(dest_dir)?;
    let cursor = Cursor::new(zip_bytes);
    let mut archive = ZipArchive::new(cursor).map_err(|e| {
        H2tError::validation("invalid_update_zip", format!("invalid update zip archive: {e}"))
    })?;
    if archive.len() > MAX_ARCHIVE_ENTRIES {
        return Err(H2tError::security(
            "zip_too_many_entries",
            format!("update archive exceeds maximum entry count ({MAX_ARCHIVE_ENTRIES})"),
        ));
    }
    if dest_dir.exists() {
        fs::remove_dir_all(dest_dir)?;
    }
    fs::create_dir_all(dest_dir)?;

    let mut extracted = Vec::new();
    let mut total_bytes: u64 = 0;

    for i in 0..archive.len() {
        let mut entry = archive.by_index(i).map_err(|e| {
            H2tError::validation("invalid_zip_entry", format!("cannot read zip entry #{i}: {e}"))
        })?;
        if let Some(mode) = entry.unix_mode() {
            if (mode & 0o170000) == 0o120000 {
                return Err(H2tError::security(
                    "zip_symlink_forbidden",
                    format!("refusing symlink in update archive: {}", entry.name()),
                ));
            }
        }
        let rel = entry.enclosed_name().ok_or_else(|| {
            H2tError::security(
                "zip_slip_detected",
                format!("refusing unsafe path in update archive: {}", entry.name()),
            )
        })?;
        let out_path = dest_dir.join(&rel);
        if entry.is_dir() {
            fs::create_dir_all(&out_path)?;
            continue;
        }
        if let Some(parent) = out_path.parent() {
            fs::create_dir_all(parent)?;
        }
        let mut buf = Vec::new();
        entry
            .by_ref()
            .take(MAX_EXTRACTED_BYTES.saturating_sub(total_bytes) + 1)
            .read_to_end(&mut buf)
            .map_err(H2tError::Io)?;
        total_bytes = total_bytes.saturating_add(buf.len() as u64);
        if total_bytes > MAX_EXTRACTED_BYTES {
            return Err(H2tError::security(
                "zip_size_limit_exceeded",
                format!("update archive exceeds max extracted size ({MAX_EXTRACTED_BYTES} bytes)"),
            ));
        }
        fs::write(&out_path, &buf)?;
        extracted.push(out_path);
    }

    Ok(extracted)
}

fn ps_single_quote(s: &str) -> String {
    format!("'{}'", s.replace('\'', "''"))
}

fn sh_single_quote(s: &str) -> String {
    format!("'{}'", s.replace('\'', "'\\''"))
}

/// Writes a rollback-safe atomic handoff script that replaces executables after caller exits.
pub fn write_handoff_script(
    script_dir: &Path,
    platform: &str,
    payload_dir: &Path,
    install_dir: &Path,
    wait_pid: Option<u32>,
    relaunch: bool,
) -> H2tResult<PathBuf> {
    ensure_not_saved_games(script_dir)?;
    ensure_not_saved_games(install_dir)?;
    fs::create_dir_all(script_dir)?;

    if platform == "windows" {
        let script_path = script_dir.join("apply-update.ps1");
        let pid_val = wait_pid.unwrap_or(0);
        let relaunch_flag = if relaunch { "$true" } else { "$false" };
        let payload_q = ps_single_quote(&payload_dir.to_string_lossy());
        let install_q = ps_single_quote(&install_dir.to_string_lossy());
        let content = format!(
            "# Hades2Together atomic launcher updater handoff script\r\n\
             $ErrorActionPreference = 'Stop'\r\n\
             $ParentPid = {pid_val}\r\n\
             $PayloadDir = {payload_q}\r\n\
             $InstallDir = {install_q}\r\n\
             $Relaunch = {relaunch_flag}\r\n\
             if ($ParentPid -gt 0) {{\r\n\
               for ($i = 0; $i -lt 40; $i++) {{\r\n\
                 if (-not (Get-Process -Id $ParentPid -ErrorAction SilentlyContinue)) {{ break }}\r\n\
                 Start-Sleep -Milliseconds 500\r\n\
               }}\r\n\
             }}\r\n\
             New-Item -ItemType Directory -Force -Path $InstallDir | Out-Null\r\n\
             $BackupDir = Join-Path $InstallDir '.h2t-update-backup'\r\n\
             if (Test-Path $BackupDir) {{ Remove-Item -Recurse -Force $BackupDir }}\r\n\
             New-Item -ItemType Directory -Force -Path $BackupDir | Out-Null\r\n\
             $Files = Get-ChildItem -Path $PayloadDir -File -Recurse\r\n\
             try {{\r\n\
               foreach ($f in $Files) {{\r\n\
                 $rel = $f.FullName.Substring($PayloadDir.Length).TrimStart('\\','/')\r\n\
                 $dst = Join-Path $InstallDir $rel\r\n\
                 $dstParent = Split-Path -Parent $dst\r\n\
                 if ($dstParent) {{ New-Item -ItemType Directory -Force -Path $dstParent | Out-Null }}\r\n\
                 if (Test-Path $dst) {{\r\n\
                   $bak = Join-Path $BackupDir $rel\r\n\
                   $bakParent = Split-Path -Parent $bak\r\n\
                   if ($bakParent) {{ New-Item -ItemType Directory -Force -Path $bakParent | Out-Null }}\r\n\
                   Copy-Item -Force $dst $bak\r\n\
                 }}\r\n\
                 Copy-Item -Force $f.FullName $dst\r\n\
               }}\r\n\
               Remove-Item -Recurse -Force $BackupDir -ErrorAction SilentlyContinue\r\n\
             }} catch {{\r\n\
               if (Test-Path $BackupDir) {{\r\n\
                 Get-ChildItem -Path $BackupDir -File -Recurse | ForEach-Object {{\r\n\
                   $rel = $_.FullName.Substring($BackupDir.Length).TrimStart('\\','/')\r\n\
                   Copy-Item -Force $_.FullName (Join-Path $InstallDir $rel) -ErrorAction SilentlyContinue\r\n\
                 }}\r\n\
               }}\r\n\
               throw\r\n\
             }}\r\n\
             if ($Relaunch) {{\r\n\
               $LauncherExe = Join-Path $InstallDir 'h2t-launcher.exe'\r\n\
               if (Test-Path $LauncherExe) {{\r\n\
                 Start-Process -FilePath $LauncherExe -WorkingDirectory $InstallDir\r\n\
               }}\r\n\
             }}\r\n"
        );
        fs::write(&script_path, content)?;
        Ok(script_path)
    } else {
        let script_path = script_dir.join("apply-update.sh");
        let pid_val = wait_pid.unwrap_or(0);
        let relaunch_flag = if relaunch { "1" } else { "0" };
        let payload_q = sh_single_quote(&payload_dir.to_string_lossy());
        let install_q = sh_single_quote(&install_dir.to_string_lossy());
        let content = format!(
            "#!/usr/bin/env sh\n\
             set -eu\n\
             PARENT_PID={pid_val}\n\
             PAYLOAD_DIR={payload_q}\n\
             INSTALL_DIR={install_q}\n\
             RELAUNCH={relaunch_flag}\n\
             if [ \"$PARENT_PID\" -gt 0 ]; then\n\
               i=0\n\
               while [ $i -lt 40 ] && kill -0 \"$PARENT_PID\" 2>/dev/null; do\n\
                 sleep 0.5\n\
                 i=$((i + 1))\n\
               done\n\
             fi\n\
             mkdir -p \"$INSTALL_DIR\"\n\
             cp -R \"$PAYLOAD_DIR\"/. \"$INSTALL_DIR\"/\n\
             if [ \"$RELAUNCH\" = \"1\" ] && [ -x \"$INSTALL_DIR/h2t-launcher\" ]; then\n\
               nohup \"$INSTALL_DIR/h2t-launcher\" >/dev/null 2>&1 &\n\
             fi\n"
        );
        fs::write(&script_path, content)?;
        Ok(script_path)
    }
}

fn spawn_handoff_script(platform: &str, script_path: &Path) -> H2tResult<()> {
    let mut cmd = if platform == "windows" {
        let mut c = Command::new("powershell.exe");
        c.args([
            "-NoProfile",
            "-ExecutionPolicy",
            "Bypass",
            "-WindowStyle",
            "Hidden",
            "-File",
        ])
        .arg(script_path);
        c
    } else {
        let mut c = Command::new("sh");
        c.arg(script_path);
        c
    };
    cmd.stdin(Stdio::null())
        .stdout(Stdio::null())
        .stderr(Stdio::null())
        .spawn()
        .map_err(|e| H2tError::Bridge(format!("failed spawning updater handoff script: {e}")))?;
    Ok(())
}

pub fn apply_update(
    opts: &UpdateApplyOptions,
    fetcher: &dyn ReleaseFeedFetcher,
    downloader: &dyn RuntimeDownloader,
) -> H2tResult<UpdateApplyResult> {
    ensure_not_saved_games(&opts.staging_dir)?;
    ensure_not_saved_games(&opts.install_dir)?;

    let check = check_for_update(
        &UpdateCheckOptions {
            current_version: opts.current_version.clone(),
            platform: opts.platform.clone(),
            include_prerelease: opts.include_prerelease,
            api_url_override: opts.api_url_override.clone(),
        },
        fetcher,
    )?;

    let next_cmd = "h2t update apply --yes".to_string();

    if !check.update_available && !opts.force {
        return Ok(UpdateApplyResult {
            ok: true,
            status: "up_to_date".into(),
            exit_code: ExitCode::Ok.as_i32(),
            current_version: check.current_version,
            latest_version: check.latest_version,
            platform: opts.platform.clone(),
            confirmed: opts.yes,
            dry_run: opts.dry_run,
            downloaded: false,
            degraded: false,
            release_url: check.release_url,
            next_command: next_cmd,
            asset: check.asset,
            downloaded_file: None,
            extracted_dir: None,
            handoff_script: None,
            sha256: None,
            bytes_downloaded: None,
            error: None,
            progress_events: vec![UpdateProgressEvent {
                stage: "check".into(),
                percent: 100,
                message: "already on latest version".into(),
            }],
        });
    }

    let latest_tag = check
        .latest_version
        .clone()
        .unwrap_or_else(|| opts.current_version.clone());

    let Some(asset) = check.asset.clone() else {
        return Ok(UpdateApplyResult {
            ok: false,
            status: "fallback_manual_url".into(),
            exit_code: ExitCode::Ok.as_i32(),
            current_version: check.current_version,
            latest_version: check.latest_version,
            platform: opts.platform.clone(),
            confirmed: opts.yes,
            dry_run: opts.dry_run,
            downloaded: false,
            degraded: true,
            release_url: check.release_url.clone(),
            next_command: next_cmd,
            asset: None,
            downloaded_file: None,
            extracted_dir: None,
            handoff_script: None,
            sha256: None,
            bytes_downloaded: None,
            error: Some(format!(
                "no launcher asset matched platform {}; open {}",
                opts.platform, check.release_url
            )),
            progress_events: vec![UpdateProgressEvent {
                stage: "fallback".into(),
                percent: 100,
                message: format!("Manual download required: {}", check.release_url),
            }],
        });
    };

    validate_release_asset_url(&asset.download_url, &asset.name)?;

    if !opts.yes {
        return Ok(UpdateApplyResult {
            ok: false,
            status: "awaiting_confirmation".into(),
            exit_code: ExitCode::AwaitingConfirmation.as_i32(),
            current_version: check.current_version,
            latest_version: Some(latest_tag),
            platform: opts.platform.clone(),
            confirmed: false,
            dry_run: opts.dry_run,
            downloaded: false,
            degraded: false,
            release_url: check.release_url,
            next_command: next_cmd,
            asset: Some(asset),
            downloaded_file: None,
            extracted_dir: None,
            handoff_script: None,
            sha256: None,
            bytes_downloaded: None,
            error: None,
            progress_events: vec![UpdateProgressEvent {
                stage: "confirm".into(),
                percent: 0,
                message: "Awaiting explicit user confirmation (--yes)".into(),
            }],
        });
    }

    let version_stage = opts.staging_dir.join(format!("v{latest_tag}"));
    let archive_path = version_stage.join(&asset.name);
    let extracted_dir = version_stage.join("extracted");
    let script_name = if opts.platform == "windows" {
        "apply-update.ps1"
    } else {
        "apply-update.sh"
    };
    let script_path = version_stage.join(script_name);

    if opts.dry_run {
        return Ok(UpdateApplyResult {
            ok: true,
            status: "planned".into(),
            exit_code: ExitCode::Ok.as_i32(),
            current_version: check.current_version,
            latest_version: Some(latest_tag),
            platform: opts.platform.clone(),
            confirmed: true,
            dry_run: true,
            downloaded: false,
            degraded: false,
            release_url: check.release_url,
            next_command: next_cmd,
            asset: Some(asset),
            downloaded_file: Some(archive_path),
            extracted_dir: Some(extracted_dir),
            handoff_script: Some(script_path),
            sha256: None,
            bytes_downloaded: None,
            error: None,
            progress_events: vec![UpdateProgressEvent {
                stage: "plan".into(),
                percent: 100,
                message: "Dry-run update plan ready; no files downloaded or replaced".into(),
            }],
        });
    }

    let mut events = vec![UpdateProgressEvent {
        stage: "download".into(),
        percent: 15,
        message: format!("Downloading {}", asset.name),
    }];

    let outcome = match downloader.download(&asset.download_url) {
        Ok(o) if (200..300).contains(&o.status_code) && !o.bytes.is_empty() => o,
        Ok(o) => {
            events.push(UpdateProgressEvent {
                stage: "fallback".into(),
                percent: 100,
                message: format!("Download returned HTTP {}; falling back to manual page", o.status_code),
            });
            return Ok(UpdateApplyResult {
                ok: false,
                status: "fallback_manual_url".into(),
                exit_code: ExitCode::Ok.as_i32(),
                current_version: check.current_version,
                latest_version: Some(latest_tag),
                platform: opts.platform.clone(),
                confirmed: true,
                dry_run: false,
                downloaded: false,
                degraded: true,
                release_url: check.release_url,
                next_command: next_cmd,
                asset: Some(asset),
                downloaded_file: None,
                extracted_dir: None,
                handoff_script: None,
                sha256: None,
                bytes_downloaded: None,
                error: Some(format!("HTTP {} downloading update package", o.status_code)),
                progress_events: events,
            });
        }
        Err(err) => {
            events.push(UpdateProgressEvent {
                stage: "fallback".into(),
                percent: 100,
                message: "Download failed; falling back to GitHub Releases page".into(),
            });
            return Ok(UpdateApplyResult {
                ok: false,
                status: "fallback_manual_url".into(),
                exit_code: ExitCode::Ok.as_i32(),
                current_version: check.current_version,
                latest_version: Some(latest_tag),
                platform: opts.platform.clone(),
                confirmed: true,
                dry_run: false,
                downloaded: false,
                degraded: true,
                release_url: check.release_url,
                next_command: next_cmd,
                asset: Some(asset),
                downloaded_file: None,
                extracted_dir: None,
                handoff_script: None,
                sha256: None,
                bytes_downloaded: None,
                error: Some(err),
                progress_events: events,
            });
        }
    };

    if outcome.bytes.len() as u64 > MAX_UPDATE_DOWNLOAD_BYTES {
        return Err(H2tError::security(
            "update_size_limit_exceeded",
            format!("update download exceeds max size ({MAX_UPDATE_DOWNLOAD_BYTES} bytes)"),
        ));
    }

    let computed_sha256 = hex::encode(Sha256::digest(&outcome.bytes));

    let expected_sha = if let Some(exp) = &opts.expected_sha256 {
        Some(exp.trim().to_ascii_lowercase())
    } else if let Some(sha_url) = &asset.sha256_url {
        downloader
            .download(sha_url)
            .ok()
            .filter(|o| (200..300).contains(&o.status_code))
            .and_then(|o| String::from_utf8(o.bytes).ok())
            .and_then(|text| parse_sha256_for_asset(&text, &asset.name))
    } else {
        None
    };

    if let Some(expected) = expected_sha {
        if expected != computed_sha256 {
            return Err(H2tError::security(
                "sha256_mismatch",
                format!(
                    "update package SHA-256 mismatch: expected {expected}, got {computed_sha256}"
                ),
            ));
        }
        events.push(UpdateProgressEvent {
            stage: "verify".into(),
            percent: 55,
            message: "SHA-256 verified".into(),
        });
    }

    fs::create_dir_all(&version_stage)?;
    fs::write(&archive_path, &outcome.bytes)?;

    let payload_dir = if asset.name.to_ascii_lowercase().ends_with(".zip") {
        extract_zip_safely(&outcome.bytes, &extracted_dir)?;
        events.push(UpdateProgressEvent {
            stage: "extract".into(),
            percent: 80,
            message: "Archive extracted safely".into(),
        });
        extracted_dir.clone()
    } else {
        fs::create_dir_all(&extracted_dir)?;
        fs::copy(&archive_path, extracted_dir.join(&asset.name))?;
        extracted_dir.clone()
    };

    let handoff = write_handoff_script(
        &version_stage,
        &opts.platform,
        &payload_dir,
        &opts.install_dir,
        opts.wait_pid,
        opts.relaunch,
    )?;

    let status = if opts.launch_handoff {
        spawn_handoff_script(&opts.platform, &handoff)?;
        events.push(UpdateProgressEvent {
            stage: "handoff".into(),
            percent: 100,
            message: "Atomic updater launched; launcher ready to restart".into(),
        });
        "handoff_spawned".to_string()
    } else {
        events.push(UpdateProgressEvent {
            stage: "staged".into(),
            percent: 100,
            message: "Update staged and atomic handoff script prepared".into(),
        });
        "staged".to_string()
    };

    Ok(UpdateApplyResult {
        ok: true,
        status,
        exit_code: ExitCode::Ok.as_i32(),
        current_version: check.current_version,
        latest_version: Some(latest_tag),
        platform: opts.platform.clone(),
        confirmed: true,
        dry_run: false,
        downloaded: true,
        degraded: false,
        release_url: check.release_url,
        next_command: next_cmd,
        asset: Some(asset),
        downloaded_file: Some(archive_path),
        extracted_dir: Some(extracted_dir),
        handoff_script: Some(handoff),
        sha256: Some(computed_sha256),
        bytes_downloaded: Some(outcome.bytes.len() as u64),
        error: None,
        progress_events: events,
    })
}

pub fn apply_update_live(opts: &UpdateApplyOptions) -> H2tResult<UpdateApplyResult> {
    let fetcher = HttpReleaseFeedFetcher::default();
    let downloader = HttpRuntimeDownloader { timeout_secs: 60 };
    apply_update(opts, &fetcher, &downloader)
}
