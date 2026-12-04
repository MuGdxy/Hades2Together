use std::cmp::Ordering;
use std::collections::{BTreeMap, HashSet};
use std::fs;
use std::io::{Cursor, Read};
use std::path::{Component, Path, PathBuf};
use std::process::{Command, Stdio};
use std::time::{SystemTime, UNIX_EPOCH};

use serde::{Deserialize, Serialize};
use sha2::{Digest, Sha256};
use zip::ZipArchive;

use crate::config::{
    ensure_not_saved_games, DEFAULT_MAX_CACHED_VERSIONS, MAX_CACHED_VERSIONS, MIN_CACHED_VERSIONS,
};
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
pub const OFFICIAL_REPO_URL_PREFIX: &str = "https://github.com/MuGdxy/Hades2Together/";

pub const MAX_UPDATE_DOWNLOAD_BYTES: u64 = 256 * 1024 * 1024;
pub const MAX_EXTRACTED_BYTES: u64 = 512 * 1024 * 1024;
pub const MAX_ARCHIVE_ENTRIES: usize = 2048;
pub const MAX_RELEASES_FEED_BYTES: u64 = 4 * 1024 * 1024;

pub const DEFAULT_HTTP_TIMEOUT_SECS: u64 = 10;
pub const DEFAULT_DOWNLOAD_TIMEOUT_SECS: u64 = 60;

pub const VERSION_MANIFEST_FILE: &str = "manifest.json";
pub const VERSION_DIR_PREFIX: &str = "v";
pub const DEFAULT_VERSIONS_SUBDIR: &str = "versions";
pub const UPDATE_BACKUP_TEMP_DIR: &str = ".h2t-update-backup";

fn default_max_cached_versions() -> usize {
    DEFAULT_MAX_CACHED_VERSIONS
}

fn default_prefer_local_cache() -> bool {
    true
}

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
            H2tError::validation_field(
                "invalid_semver",
                "version",
                format!("invalid major in {raw:?}"),
            )
        })?;
        let minor = parts[1].parse::<u64>().map_err(|_| {
            H2tError::validation_field(
                "invalid_semver",
                "version",
                format!("invalid minor in {raw:?}"),
            )
        })?;
        let patch = parts[2].parse::<u64>().map_err(|_| {
            H2tError::validation_field(
                "invalid_semver",
                "version",
                format!("invalid patch in {raw:?}"),
            )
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

fn version_direction(current: &SemVer, target: &SemVer) -> &'static str {
    match target.cmp(current) {
        Ordering::Greater => "upgrade",
        Ordering::Less => "downgrade",
        Ordering::Equal => "reinstall",
    }
}

fn now_utc_iso8601() -> String {
    let secs = SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|d| d.as_secs())
        .unwrap_or(0);
    let days = (secs / 86_400) as i64;
    let rem = secs % 86_400;
    let hour = rem / 3_600;
    let min = (rem % 3_600) / 60;
    let sec = rem % 60;

    // Civil date from Unix days (Howard Hinnant's algorithm, pure arithmetic).
    let z = days + 719_468;
    let era = if z >= 0 { z } else { z - 146_096 } / 146_097;
    let doe = (z - era * 146_097) as u64;
    let yoe = (doe - doe / 1_460 + doe / 36_524 - doe / 146_096) / 365;
    let y = (yoe as i64) + era * 400;
    let doy = doe - (365 * yoe + yoe / 4 - yoe / 100);
    let mp = (5 * doy + 2) / 153;
    let d = doy - (153 * mp + 2) / 5 + 1;
    let m = if mp < 10 { mp + 3 } else { mp - 9 };
    let year = if m <= 2 { y + 1 } else { y };
    format!("{year:04}-{m:02}-{d:02}T{hour:02}:{min:02}:{sec:02}Z")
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
pub struct CachedFileDigest {
    pub path: String,
    pub size_bytes: u64,
    pub sha256: String,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
pub struct VersionBackupManifest {
    pub version: String,
    pub backed_up_at: String,
    pub files: Vec<CachedFileDigest>,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
pub struct CachedVersionEntry {
    pub version: String,
    pub dir: PathBuf,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub backed_up_at: Option<String>,
    pub file_count: usize,
    pub total_bytes: u64,
    pub has_manifest: bool,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
pub struct ReleaseListOptions {
    pub current_version: String,
    pub platform: String,
    pub include_prerelease: bool,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub pinned_version: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub versions_dir: Option<PathBuf>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub api_url_override: Option<String>,
}

impl Default for ReleaseListOptions {
    fn default() -> Self {
        Self {
            current_version: LAUNCHER_VERSION.to_string(),
            platform: current_platform().to_string(),
            include_prerelease: false,
            pinned_version: None,
            versions_dir: None,
            api_url_override: None,
        }
    }
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
pub struct ReleaseCatalogEntry {
    pub version: String,
    pub tag_name: String,
    pub name: String,
    pub prerelease: bool,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub published_at: Option<String>,
    pub release_url: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub release_notes: Option<String>,
    pub is_current: bool,
    pub is_latest: bool,
    pub is_pinned: bool,
    pub cached_locally: bool,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub local_backup_dir: Option<PathBuf>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub asset: Option<SelectedUpdateAsset>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub mod_asset: Option<SelectedUpdateAsset>,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
pub struct ReleaseCatalogReport {
    pub ok: bool,
    pub current_version: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub latest_version: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub pinned_version: Option<String>,
    pub platform: String,
    pub include_prerelease: bool,
    pub offline_fallback: bool,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub warning: Option<String>,
    pub entries: Vec<ReleaseCatalogEntry>,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
pub struct RollbackTarget {
    pub version: String,
    /// `local_cache` | `remote_release`
    pub source: String,
    pub cached_locally: bool,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub local_backup_dir: Option<PathBuf>,
    pub release_url: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub asset: Option<SelectedUpdateAsset>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub mod_asset: Option<SelectedUpdateAsset>,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
pub struct UpdateCheckOptions {
    pub current_version: String,
    pub platform: String,
    pub include_prerelease: bool,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub pinned_version: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub versions_dir: Option<PathBuf>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub api_url_override: Option<String>,
}

impl Default for UpdateCheckOptions {
    fn default() -> Self {
        Self {
            current_version: LAUNCHER_VERSION.to_string(),
            platform: current_platform().to_string(),
            include_prerelease: false,
            pinned_version: None,
            versions_dir: None,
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
    pub pinned_version: Option<String>,
    #[serde(default)]
    pub suppressed_by_pin: bool,
    #[serde(default)]
    pub cached_versions: Vec<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub release_name: Option<String>,
    pub release_url: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub published_at: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub release_notes: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub asset: Option<SelectedUpdateAsset>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub mod_asset: Option<SelectedUpdateAsset>,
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
    /// Optional specific version to switch to (upgrade, downgrade, or reinstall). `None` = latest.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub target_version: Option<String>,
    /// Optional local snapshot cache directory. Defaults to sibling `versions` dir of `staging_dir`.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub versions_dir: Option<PathBuf>,
    /// Maximum number of local snapshots retained during pruning.
    #[serde(default = "default_max_cached_versions")]
    pub max_cached_versions: usize,
    /// Prefer local snapshot cache when switching to a cached version (enables offline rollback).
    #[serde(default = "default_prefer_local_cache")]
    pub prefer_local_cache: bool,
    /// Pinned version protected from automatic cache pruning.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub pinned_version: Option<String>,
}

impl Default for UpdateApplyOptions {
    fn default() -> Self {
        Self {
            current_version: LAUNCHER_VERSION.to_string(),
            platform: current_platform().to_string(),
            include_prerelease: false,
            yes: false,
            dry_run: false,
            force: false,
            staging_dir: PathBuf::new(),
            install_dir: PathBuf::new(),
            launch_handoff: false,
            relaunch: true,
            wait_pid: None,
            expected_sha256: None,
            api_url_override: None,
            target_version: None,
            versions_dir: None,
            max_cached_versions: DEFAULT_MAX_CACHED_VERSIONS,
            prefer_local_cache: true,
            pinned_version: None,
        }
    }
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
    #[serde(skip_serializing_if = "Option::is_none")]
    pub target_version: Option<String>,
    /// `upgrade` | `downgrade` | `reinstall` | `noop`
    pub direction: String,
    /// `remote_release` | `local_cache` | `none`
    pub source: String,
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
    pub mod_asset: Option<SelectedUpdateAsset>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub backup_dir: Option<PathBuf>,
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
        Self {
            timeout_secs: DEFAULT_HTTP_TIMEOUT_SECS,
        }
    }
}

impl ReleaseFeedFetcher for HttpReleaseFeedFetcher {
    fn fetch_releases(&self, api_url: &str) -> Result<Vec<ReleaseFeedEntry>, String> {
        let resp = ureq::get(api_url)
            .set("Accept", "application/vnd.github+json")
            .set(
                "User-Agent",
                &format!("Hades2Together-Launcher/{LAUNCHER_VERSION}"),
            )
            .timeout(std::time::Duration::from_secs(self.timeout_secs))
            .call()
            .map_err(|e| format!("GitHub Releases API request failed: {e}"))?;
        let mut body = String::new();
        resp.into_reader()
            .take(MAX_RELEASES_FEED_BYTES)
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
            format!("refusing release download URL outside official repository: {trimmed}"),
        ));
    }
    let expected_suffix = format!("/{asset_name}");
    if !trimmed.ends_with(&expected_suffix) {
        return Err(H2tError::security(
            "release_asset_name_mismatch",
            format!("release URL {trimmed} does not end with expected asset name {asset_name:?}"),
        ));
    }
    Ok(())
}

fn filter_trusted_uploaded_assets(assets: &[ReleaseFeedAsset]) -> Vec<&ReleaseFeedAsset> {
    assets
        .iter()
        .filter(|a| {
            a.state == "uploaded"
                && validate_release_asset_url(&a.browser_download_url, &a.name).is_ok()
        })
        .collect()
}

fn find_asset_sha256_url(uploaded: &[&ReleaseFeedAsset], asset_name: &str) -> Option<String> {
    let exact = format!("{asset_name}.sha256");
    if let Some(a) = uploaded
        .iter()
        .find(|a| a.name.eq_ignore_ascii_case(&exact))
    {
        return Some(a.browser_download_url.clone());
    }
    uploaded
        .iter()
        .find(|a| a.name.eq_ignore_ascii_case("SHA256SUMS.txt"))
        .map(|a| a.browser_download_url.clone())
}

fn trusted_release_html_url(rel: &ReleaseFeedEntry) -> String {
    rel.html_url
        .clone()
        .filter(|u| u.starts_with(OFFICIAL_REPO_URL_PREFIX))
        .unwrap_or_else(|| {
            format!(
                "{OFFICIAL_REPO_URL_PREFIX}releases/tag/{}",
                rel.tag_name
            )
        })
}

pub fn select_launcher_asset(
    assets: &[ReleaseFeedAsset],
    platform: &str,
) -> Option<SelectedUpdateAsset> {
    let uploaded = filter_trusted_uploaded_assets(assets);

    let scored = |a: &ReleaseFeedAsset| -> Option<u8> {
        let lower = a.name.to_ascii_lowercase();
        if lower.ends_with(".sha256") || lower.ends_with(".txt") || lower.ends_with(".mp4") {
            return None;
        }
        match platform {
            "windows" => {
                if lower.starts_with("hades2together-launcher-")
                    && lower.contains("win")
                    && lower.ends_with(".zip")
                {
                    Some(100)
                } else if lower.starts_with("hades2together-launcher-") && lower.ends_with(".zip") {
                    Some(90)
                } else if (lower.starts_with("hades2together-setup")
                    || (lower.starts_with("hades2together") && lower.contains("setup")))
                    && lower.ends_with(".exe")
                {
                    Some(80)
                } else {
                    None
                }
            }
            "macos" => {
                if lower.starts_with("hades2together-launcher-")
                    && (lower.contains("mac") || lower.contains("darwin") || lower.contains("osx"))
                    && (lower.ends_with(".zip")
                        || lower.ends_with(".tar.gz")
                        || lower.ends_with(".dmg"))
                {
                    Some(100)
                } else {
                    None
                }
            }
            _ => {
                if lower.starts_with("hades2together-launcher-")
                    && (lower.contains("linux")
                        || lower.contains("steamos")
                        || lower.contains("deck"))
                    && (lower.ends_with(".zip")
                        || lower.ends_with(".tar.gz")
                        || lower.ends_with(".appimage"))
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
        sha256_url: find_asset_sha256_url(&uploaded, &best.name),
    })
}

/// Identifies the matching `Hades2Together-Mod-*.zip` asset (and its checksum URL) from the same release.
pub fn select_mod_asset(assets: &[ReleaseFeedAsset]) -> Option<SelectedUpdateAsset> {
    let uploaded = filter_trusted_uploaded_assets(assets);
    let best = uploaded.iter().copied().find(|a| {
        let lower = a.name.to_ascii_lowercase();
        lower.starts_with("hades2together-mod-") && lower.ends_with(".zip")
    })?;

    Some(SelectedUpdateAsset {
        name: best.name.clone(),
        download_url: best.browser_download_url.clone(),
        size_bytes: best.size,
        sha256_url: find_asset_sha256_url(&uploaded, &best.name),
    })
}

fn is_hidden_or_temp_name(name: &str) -> bool {
    name.starts_with('.') || name == UPDATE_BACKUP_TEMP_DIR
}

fn collect_payload_files_recursive(
    root: &Path,
    current: &Path,
    out: &mut Vec<(String, PathBuf)>,
) -> H2tResult<()> {
    for entry in fs::read_dir(current)? {
        let entry = entry?;
        let file_name = entry.file_name();
        let name_str = file_name.to_string_lossy();
        if is_hidden_or_temp_name(&name_str) {
            continue;
        }
        let path = entry.path();
        let meta = fs::symlink_metadata(&path)?;
        if meta.file_type().is_symlink() {
            continue;
        }
        if meta.is_dir() {
            collect_payload_files_recursive(root, &path, out)?;
        } else if meta.is_file() {
            if current == root && name_str.eq_ignore_ascii_case(VERSION_MANIFEST_FILE) {
                continue;
            }
            let rel = path
                .strip_prefix(root)
                .map_err(|e| H2tError::Config(format!("failed computing relative path: {e}")))?;
            let rel_norm = rel.to_string_lossy().replace('\\', "/");
            out.push((rel_norm, path));
        }
    }
    Ok(())
}

fn validate_relative_manifest_path(rel: &str) -> H2tResult<PathBuf> {
    let p = Path::new(rel);
    if p.is_absolute() || rel.is_empty() || rel.contains('\\') {
        return Err(H2tError::security(
            "unsafe_cache_manifest_path",
            format!("refusing unsafe path in local snapshot manifest: {rel:?}"),
        ));
    }
    for comp in p.components() {
        match comp {
            Component::Normal(_) => {}
            _ => {
                return Err(H2tError::security(
                    "unsafe_cache_manifest_path",
                    format!("refusing non-normal path component in local snapshot manifest: {rel:?}"),
                ));
            }
        }
    }
    Ok(p.to_path_buf())
}

fn read_manifest_if_present(dir: &Path) -> Option<VersionBackupManifest> {
    let manifest_path = dir.join(VERSION_MANIFEST_FILE);
    if !manifest_path.is_file() {
        return None;
    }
    let raw = fs::read_to_string(&manifest_path).ok()?;
    serde_json::from_str::<VersionBackupManifest>(&raw).ok()
}

fn snapshot_has_usable_payload(dir: &Path) -> bool {
    if !dir.is_dir() {
        return false;
    }
    let mut files = Vec::new();
    if collect_payload_files_recursive(dir, dir, &mut files).is_err() {
        return false;
    }
    !files.is_empty()
}

fn verify_and_stage_local_snapshot(snapshot_dir: &Path, extracted_dir: &Path) -> H2tResult<usize> {
    ensure_not_saved_games(snapshot_dir)?;
    ensure_not_saved_games(extracted_dir)?;

    let manifest_path = snapshot_dir.join(VERSION_MANIFEST_FILE);
    if manifest_path.is_file() {
        let raw = fs::read_to_string(&manifest_path)?;
        let manifest: VersionBackupManifest = serde_json::from_str(&raw).map_err(|e| {
            H2tError::validation(
                "invalid_cache_manifest",
                format!("corrupt local version manifest {}: {e}", manifest_path.display()),
            )
        })?;
        for item in &manifest.files {
            let rel = validate_relative_manifest_path(&item.path)?;
            let src = snapshot_dir.join(&rel);
            if !src.is_file() {
                return Err(H2tError::security(
                    "cached_file_missing",
                    format!("cached file missing for rollback snapshot: {}", item.path),
                ));
            }
            let bytes = fs::read(&src)?;
            let digest = hex::encode(Sha256::digest(&bytes));
            if digest != item.sha256.to_ascii_lowercase() {
                return Err(H2tError::security(
                    "cached_sha256_mismatch",
                    format!(
                        "local snapshot SHA-256 mismatch for {}: expected {}, got {}",
                        item.path, item.sha256, digest
                    ),
                ));
            }
        }
    }

    let mut payload_files = Vec::new();
    collect_payload_files_recursive(snapshot_dir, snapshot_dir, &mut payload_files)?;
    if payload_files.is_empty() {
        return Err(H2tError::validation(
            "empty_local_snapshot",
            format!("local version snapshot has no restorable files: {}", snapshot_dir.display()),
        ));
    }

    if extracted_dir.exists() {
        fs::remove_dir_all(extracted_dir)?;
    }
    fs::create_dir_all(extracted_dir)?;

    for (rel_str, src) in &payload_files {
        let rel = validate_relative_manifest_path(rel_str)?;
        let dst = extracted_dir.join(&rel);
        if let Some(parent) = dst.parent() {
            fs::create_dir_all(parent)?;
        }
        fs::copy(src, &dst)?;
    }

    Ok(payload_files.len())
}

/// Scans `<versions_dir>/v*` snapshots (non-empty dirs containing launcher payload or valid manifest),
/// sorted by SemVer descending.
pub fn scan_cached_versions(versions_dir: &Path) -> H2tResult<Vec<CachedVersionEntry>> {
    ensure_not_saved_games(versions_dir)?;
    if !versions_dir.exists() {
        return Ok(Vec::new());
    }

    let mut parsed_entries: Vec<(SemVer, CachedVersionEntry)> = Vec::new();
    for entry in fs::read_dir(versions_dir)? {
        let entry = entry?;
        let path = entry.path();
        if !path.is_dir() {
            continue;
        }
        let name = entry.file_name();
        let name_str = name.to_string_lossy();
        if is_hidden_or_temp_name(&name_str) {
            continue;
        }
        if !name_str.starts_with(VERSION_DIR_PREFIX) && !name_str.starts_with('V') {
            continue;
        }
        let Ok(ver) = SemVer::parse(&name_str) else {
            continue;
        };

        let mut payload_files = Vec::new();
        collect_payload_files_recursive(&path, &path, &mut payload_files)?;
        let manifest = read_manifest_if_present(&path);
        let has_manifest = manifest.is_some();

        if payload_files.is_empty() && !has_manifest {
            continue;
        }

        let mut total_bytes: u64 = 0;
        for (_, fpath) in &payload_files {
            if let Ok(meta) = fs::metadata(fpath) {
                total_bytes = total_bytes.saturating_add(meta.len());
            }
        }

        let backed_up_at = manifest.as_ref().map(|m| m.backed_up_at.clone());
        let file_count = if !payload_files.is_empty() {
            payload_files.len()
        } else {
            manifest.as_ref().map(|m| m.files.len()).unwrap_or(0)
        };

        parsed_entries.push((
            ver.clone(),
            CachedVersionEntry {
                version: ver.normalized(),
                dir: path,
                backed_up_at,
                file_count,
                total_bytes,
                has_manifest,
            },
        ));
    }

    parsed_entries.sort_by(|(va, _), (vb, _)| vb.cmp(va));
    Ok(parsed_entries.into_iter().map(|(_, e)| e).collect())
}

/// Removes oldest cached versions exceeding `max_cached`, never deleting any version in `protected_versions`.
pub fn prune_cached_versions(
    versions_dir: &Path,
    max_cached: usize,
    protected_versions: &[&str],
) -> H2tResult<Vec<String>> {
    ensure_not_saved_games(versions_dir)?;
    let limit = max_cached.clamp(MIN_CACHED_VERSIONS, MAX_CACHED_VERSIONS);
    let cached = scan_cached_versions(versions_dir)?;
    if cached.len() <= limit {
        return Ok(Vec::new());
    }

    let mut protected: HashSet<String> = HashSet::new();
    for raw in protected_versions {
        if let Ok(v) = SemVer::parse(raw) {
            protected.insert(v.normalized());
        }
    }

    let mut evictable: Vec<(Option<String>, SemVer, CachedVersionEntry)> = cached
        .iter()
        .filter(|e| !protected.contains(&e.version))
        .filter_map(|e| {
            SemVer::parse(&e.version)
                .ok()
                .map(|v| (e.backed_up_at.clone(), v, e.clone()))
        })
        .collect();

    // Evict oldest backup timestamp first; break ties by oldest SemVer.
    evictable.sort_by(|(ts_a, ver_a, _), (ts_b, ver_b, _)| {
        ts_a.cmp(ts_b).then_with(|| ver_a.cmp(ver_b))
    });

    let mut remaining = cached.len();
    let mut removed = Vec::new();
    for (_, _, entry) in evictable {
        if remaining <= limit {
            break;
        }
        if entry.dir.exists() {
            fs::remove_dir_all(&entry.dir)?;
            removed.push(entry.version);
            remaining = remaining.saturating_sub(1);
        }
    }
    Ok(removed)
}

/// Snapshots the currently installed launcher files to `<versions_dir>/v<current_version>/`
/// with a SHA-256 `manifest.json`, then prunes old snapshots while protecting current & pinned versions.
pub fn backup_current_install(
    install_dir: &Path,
    versions_dir: &Path,
    current_version: &str,
    max_cached: usize,
    pinned_version: Option<&str>,
) -> H2tResult<Option<PathBuf>> {
    backup_current_install_with_target(
        install_dir,
        versions_dir,
        current_version,
        max_cached,
        pinned_version,
        None,
    )
}

/// Same as `backup_current_install`, additionally protecting `target_version` from cache eviction.
pub fn backup_current_install_with_target(
    install_dir: &Path,
    versions_dir: &Path,
    current_version: &str,
    max_cached: usize,
    pinned_version: Option<&str>,
    target_version: Option<&str>,
) -> H2tResult<Option<PathBuf>> {
    ensure_not_saved_games(install_dir)?;
    ensure_not_saved_games(versions_dir)?;
    let current = SemVer::parse(current_version)?;
    let current_norm = current.normalized();

    if !install_dir.is_dir() {
        return Ok(None);
    }

    let mut files = Vec::new();
    collect_payload_files_recursive(install_dir, install_dir, &mut files)?;
    if files.is_empty() {
        return Ok(None);
    }
    files.sort_by(|(a, _), (b, _)| a.cmp(b));

    fs::create_dir_all(versions_dir)?;
    let tmp_dir = versions_dir.join(format!(
        ".tmp-backup-v{current_norm}-{}",
        std::process::id()
    ));
    if tmp_dir.exists() {
        fs::remove_dir_all(&tmp_dir)?;
    }
    fs::create_dir_all(&tmp_dir)?;

    let mut digests = Vec::with_capacity(files.len());
    for (rel_str, src) in &files {
        let rel = validate_relative_manifest_path(rel_str)?;
        let dst = tmp_dir.join(&rel);
        if let Some(parent) = dst.parent() {
            fs::create_dir_all(parent)?;
        }
        let bytes = fs::read(src)?;
        let sha256 = hex::encode(Sha256::digest(&bytes));
        fs::write(&dst, &bytes)?;
        digests.push(CachedFileDigest {
            path: rel_str.clone(),
            size_bytes: bytes.len() as u64,
            sha256,
        });
    }

    let manifest = VersionBackupManifest {
        version: current_norm.clone(),
        backed_up_at: now_utc_iso8601(),
        files: digests,
    };
    let manifest_body = serde_json::to_string_pretty(&manifest)
        .map_err(|e| H2tError::Config(format!("failed serializing version manifest: {e}")))?;
    fs::write(tmp_dir.join(VERSION_MANIFEST_FILE), format!("{manifest_body}\n"))?;

    let final_dir = versions_dir.join(format!("{VERSION_DIR_PREFIX}{current_norm}"));
    if final_dir.exists() {
        fs::remove_dir_all(&final_dir)?;
    }
    fs::rename(&tmp_dir, &final_dir)?;

    let mut protected: Vec<&str> = vec![current_norm.as_str()];
    if let Some(pin) = pinned_version {
        protected.push(pin);
    }
    if let Some(target) = target_version {
        protected.push(target);
    }
    let _ = prune_cached_versions(versions_dir, max_cached, &protected)?;

    Ok(Some(final_dir))
}

/// Lists available launcher versions by merging remote GitHub Releases with local snapshots.
/// Falls back cleanly to local snapshots (`offline_fallback = true`) when the network fails
/// and at least one local cached version is available.
pub fn list_releases(
    opts: &ReleaseListOptions,
    fetcher: &dyn ReleaseFeedFetcher,
) -> H2tResult<ReleaseCatalogReport> {
    let current = SemVer::parse(&opts.current_version)?;
    let current_norm = current.normalized();
    let pinned = opts
        .pinned_version
        .as_deref()
        .map(SemVer::parse)
        .transpose()?;
    let pinned_norm = pinned.as_ref().map(SemVer::normalized);

    let local_entries = match &opts.versions_dir {
        Some(dir) => scan_cached_versions(dir)?,
        None => Vec::new(),
    };
    let mut local_map: BTreeMap<SemVer, CachedVersionEntry> = BTreeMap::new();
    for entry in local_entries {
        if let Ok(ver) = SemVer::parse(&entry.version) {
            local_map.insert(ver, entry);
        }
    }

    let api_url = opts
        .api_url_override
        .as_deref()
        .unwrap_or(DEFAULT_RELEASES_API_URL);

    let (remote_releases, offline_fallback, warning) = match fetcher.fetch_releases(api_url) {
        Ok(list) => (list, false, None),
        Err(err) => {
            if !local_map.is_empty() {
                (Vec::new(), true, Some(err))
            } else {
                return Err(H2tError::Network(err));
            }
        }
    };

    let mut merged: BTreeMap<SemVer, ReleaseCatalogEntry> = BTreeMap::new();
    let mut latest_remote_ver: Option<SemVer> = None;

    for rel in &remote_releases {
        if rel.draft {
            continue;
        }
        let Ok(ver) = SemVer::parse(&rel.tag_name) else {
            continue;
        };
        let is_pre = rel.prerelease || ver.is_prerelease();
        if is_pre && !opts.include_prerelease {
            continue;
        }
        match &latest_remote_ver {
            None => latest_remote_ver = Some(ver.clone()),
            Some(best) if ver > *best => latest_remote_ver = Some(ver.clone()),
            _ => {}
        }

        let local = local_map.get(&ver);
        let ver_norm = ver.normalized();
        let entry = ReleaseCatalogEntry {
            version: ver_norm.clone(),
            tag_name: rel.tag_name.clone(),
            name: rel.name.clone().unwrap_or_else(|| rel.tag_name.clone()),
            prerelease: is_pre,
            published_at: rel
                .published_at
                .clone()
                .or_else(|| local.and_then(|l| l.backed_up_at.clone())),
            release_url: trusted_release_html_url(rel),
            release_notes: rel.body.clone(),
            is_current: ver == current,
            is_latest: false,
            is_pinned: pinned.as_ref() == Some(&ver),
            cached_locally: local.is_some(),
            local_backup_dir: local.map(|l| l.dir.clone()),
            asset: select_launcher_asset(&rel.assets, &opts.platform),
            mod_asset: select_mod_asset(&rel.assets),
        };
        merged.insert(ver, entry);
    }

    for (ver, local) in &local_map {
        if merged.contains_key(ver) {
            continue;
        }
        let is_pre = ver.is_prerelease();
        if is_pre
            && !opts.include_prerelease
            && *ver != current
            && pinned.as_ref() != Some(ver)
        {
            continue;
        }
        let ver_norm = ver.normalized();
        let tag_name = format!("{VERSION_DIR_PREFIX}{ver_norm}");
        merged.insert(
            ver.clone(),
            ReleaseCatalogEntry {
                version: ver_norm.clone(),
                tag_name: tag_name.clone(),
                name: tag_name.clone(),
                prerelease: is_pre,
                published_at: local.backed_up_at.clone(),
                release_url: format!("{OFFICIAL_REPO_URL_PREFIX}releases/tag/{tag_name}"),
                release_notes: None,
                is_current: *ver == current,
                is_latest: false,
                is_pinned: pinned.as_ref() == Some(ver),
                cached_locally: true,
                local_backup_dir: Some(local.dir.clone()),
                asset: None,
                mod_asset: None,
            },
        );
    }

    let latest_version = latest_remote_ver
        .as_ref()
        .map(SemVer::normalized)
        .or_else(|| merged.keys().next_back().map(SemVer::normalized));

    let mut entries: Vec<ReleaseCatalogEntry> = merged.into_values().rev().collect();
    for entry in &mut entries {
        entry.is_latest = latest_version.as_deref() == Some(entry.version.as_str());
    }

    Ok(ReleaseCatalogReport {
        ok: true,
        current_version: current_norm,
        latest_version,
        pinned_version: pinned_norm,
        platform: opts.platform.clone(),
        include_prerelease: opts.include_prerelease,
        offline_fallback,
        warning,
        entries,
    })
}

pub fn list_releases_live(opts: &ReleaseListOptions) -> H2tResult<ReleaseCatalogReport> {
    let fetcher = HttpReleaseFeedFetcher::default();
    list_releases(opts, &fetcher)
}

/// Resolves the newest installable version strictly older than `opts.current_version`
/// from local snapshots or remote releases. Returns `no_rollback_target` if none exists.
pub fn resolve_rollback_target(
    opts: &ReleaseListOptions,
    fetcher: &dyn ReleaseFeedFetcher,
) -> H2tResult<RollbackTarget> {
    let current = SemVer::parse(&opts.current_version)?;
    let catalog = list_releases(opts, fetcher)?;

    for entry in catalog.entries {
        let Ok(ver) = SemVer::parse(&entry.version) else {
            continue;
        };
        if ver >= current {
            continue;
        }
        let local_usable = entry
            .local_backup_dir
            .as_deref()
            .map(snapshot_has_usable_payload)
            .unwrap_or(false);
        if local_usable {
            return Ok(RollbackTarget {
                version: entry.version,
                source: "local_cache".into(),
                cached_locally: true,
                local_backup_dir: entry.local_backup_dir,
                release_url: entry.release_url,
                asset: entry.asset,
                mod_asset: entry.mod_asset,
            });
        }
        if entry.asset.is_some() {
            return Ok(RollbackTarget {
                version: entry.version,
                source: "remote_release".into(),
                cached_locally: false,
                local_backup_dir: None,
                release_url: entry.release_url,
                asset: entry.asset,
                mod_asset: entry.mod_asset,
            });
        }
    }

    Err(H2tError::validation(
        "no_rollback_target",
        format!(
            "no previous installable version found older than v{}",
            current.normalized()
        ),
    ))
}

pub fn resolve_rollback_target_live(opts: &ReleaseListOptions) -> H2tResult<RollbackTarget> {
    let fetcher = HttpReleaseFeedFetcher::default();
    resolve_rollback_target(opts, &fetcher)
}

pub fn check_for_update(
    opts: &UpdateCheckOptions,
    fetcher: &dyn ReleaseFeedFetcher,
) -> H2tResult<UpdateCheckReport> {
    let current = SemVer::parse(&opts.current_version)?;
    let pinned_version = opts
        .pinned_version
        .as_deref()
        .map(SemVer::parse)
        .transpose()?
        .map(|v| v.normalized());
    let cached_versions = match &opts.versions_dir {
        Some(dir) => scan_cached_versions(dir)?
            .into_iter()
            .map(|e| e.version)
            .collect(),
        None => Vec::new(),
    };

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
            pinned_version,
            suppressed_by_pin: false,
            cached_versions,
            release_name: None,
            release_url: DEFAULT_RELEASES_PAGE_URL.into(),
            published_at: None,
            release_notes: None,
            asset: None,
            mod_asset: None,
        });
    };

    let update_available = latest_ver > current;
    let suppressed_by_pin = update_available && pinned_version.is_some();
    let release_url = trusted_release_html_url(rel);
    let asset = select_launcher_asset(&rel.assets, &opts.platform);
    let mod_asset = select_mod_asset(&rel.assets);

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
        pinned_version,
        suppressed_by_pin,
        cached_versions,
        release_name: rel.name.clone().or_else(|| Some(rel.tag_name.clone())),
        release_url,
        published_at: rel.published_at.clone(),
        release_notes: rel.body.clone(),
        asset,
        mod_asset,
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
            H2tError::validation(
                "invalid_zip_entry",
                format!("cannot read zip entry #{i}: {e}"),
            )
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
    write_handoff_script_with_version(
        script_dir,
        platform,
        payload_dir,
        install_dir,
        wait_pid,
        relaunch,
        None,
    )
}

/// Same as `write_handoff_script`, additionally syncing the per-user NSIS uninstall registry
/// `DisplayVersion` on Windows when `target_version` is known (silently ignored on portable installs).
pub fn write_handoff_script_with_version(
    script_dir: &Path,
    platform: &str,
    payload_dir: &Path,
    install_dir: &Path,
    wait_pid: Option<u32>,
    relaunch: bool,
    target_version: Option<&str>,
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
        let target_ver_q = ps_single_quote(target_version.unwrap_or("").trim());
        let content = format!(
            "# Hades2Together atomic launcher updater handoff script\r\n\
             $ErrorActionPreference = 'Stop'\r\n\
             $ParentPid = {pid_val}\r\n\
             $PayloadDir = {payload_q}\r\n\
             $InstallDir = {install_q}\r\n\
             $TargetVersion = {target_ver_q}\r\n\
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
             if ($TargetVersion) {{\r\n\
               try {{\r\n\
                 $UninstallKey = 'HKCU:\\Software\\Microsoft\\Windows\\CurrentVersion\\Uninstall\\Hades2Together'\r\n\
                 if (Test-Path $UninstallKey) {{\r\n\
                   Set-ItemProperty -Path $UninstallKey -Name 'DisplayVersion' -Value $TargetVersion -ErrorAction SilentlyContinue\r\n\
                 }}\r\n\
               }} catch {{ }}\r\n\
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

fn resolve_versions_dir(opts: &UpdateApplyOptions) -> H2tResult<PathBuf> {
    let dir = opts.versions_dir.clone().unwrap_or_else(|| {
        opts.staging_dir
            .parent()
            .map(|p| p.join(DEFAULT_VERSIONS_SUBDIR))
            .unwrap_or_else(|| opts.staging_dir.join(DEFAULT_VERSIONS_SUBDIR))
    });
    ensure_not_saved_games(&dir)?;
    Ok(dir)
}

fn find_usable_local_snapshot(versions_dir: &Path, target: &SemVer) -> H2tResult<Option<PathBuf>> {
    let target_norm = target.normalized();
    let cached = scan_cached_versions(versions_dir)?;
    for entry in cached {
        if entry.version == target_norm && snapshot_has_usable_payload(&entry.dir) {
            return Ok(Some(entry.dir));
        }
    }
    Ok(None)
}

fn apply_from_local_snapshot(
    opts: &UpdateApplyOptions,
    current_norm: &str,
    target_norm: &str,
    latest_version: Option<String>,
    direction: &str,
    release_url: String,
    next_cmd: String,
    snapshot_dir: &Path,
    versions_dir: &Path,
    asset: Option<SelectedUpdateAsset>,
    mod_asset: Option<SelectedUpdateAsset>,
) -> H2tResult<UpdateApplyResult> {
    if !opts.yes {
        return Ok(UpdateApplyResult {
            ok: false,
            status: "awaiting_confirmation".into(),
            exit_code: ExitCode::AwaitingConfirmation.as_i32(),
            current_version: current_norm.to_string(),
            latest_version,
            target_version: Some(target_norm.to_string()),
            direction: direction.to_string(),
            source: "local_cache".into(),
            platform: opts.platform.clone(),
            confirmed: false,
            dry_run: opts.dry_run,
            downloaded: false,
            degraded: false,
            release_url,
            next_command: next_cmd,
            asset,
            mod_asset,
            backup_dir: None,
            downloaded_file: None,
            extracted_dir: None,
            handoff_script: None,
            sha256: None,
            bytes_downloaded: None,
            error: None,
            progress_events: vec![UpdateProgressEvent {
                stage: "confirm".into(),
                percent: 0,
                message: format!(
                    "Awaiting explicit user confirmation (--yes) to restore v{target_norm} from local cache"
                ),
            }],
        });
    }

    let version_stage = opts
        .staging_dir
        .join(format!("{VERSION_DIR_PREFIX}{target_norm}"));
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
            current_version: current_norm.to_string(),
            latest_version,
            target_version: Some(target_norm.to_string()),
            direction: direction.to_string(),
            source: "local_cache".into(),
            platform: opts.platform.clone(),
            confirmed: true,
            dry_run: true,
            downloaded: false,
            degraded: false,
            release_url,
            next_command: next_cmd,
            asset,
            mod_asset,
            backup_dir: None,
            downloaded_file: None,
            extracted_dir: Some(extracted_dir),
            handoff_script: Some(script_path),
            sha256: None,
            bytes_downloaded: None,
            error: None,
            progress_events: vec![UpdateProgressEvent {
                stage: "plan".into(),
                percent: 100,
                message: format!(
                    "Dry-run offline plan ready for v{target_norm} from local cache; no files modified"
                ),
            }],
        });
    }

    let mut events = vec![UpdateProgressEvent {
        stage: "cache".into(),
        percent: 25,
        message: format!("Verifying local snapshot v{target_norm}"),
    }];

    let file_count = verify_and_stage_local_snapshot(snapshot_dir, &extracted_dir)?;
    events.push(UpdateProgressEvent {
        stage: "stage".into(),
        percent: 60,
        message: format!("Staged {file_count} files from local snapshot v{target_norm}"),
    });

    let backup_dir = backup_current_install_with_target(
        &opts.install_dir,
        versions_dir,
        current_norm,
        opts.max_cached_versions,
        opts.pinned_version.as_deref(),
        Some(target_norm),
    )?;
    if backup_dir.is_some() {
        events.push(UpdateProgressEvent {
            stage: "backup".into(),
            percent: 80,
            message: format!("Backed up current v{current_norm} snapshot"),
        });
    }

    let handoff = write_handoff_script_with_version(
        &version_stage,
        &opts.platform,
        &extracted_dir,
        &opts.install_dir,
        opts.wait_pid,
        opts.relaunch,
        Some(target_norm),
    )?;

    let status = if opts.launch_handoff {
        spawn_handoff_script(&opts.platform, &handoff)?;
        events.push(UpdateProgressEvent {
            stage: "handoff".into(),
            percent: 100,
            message: "Atomic updater launched from local cache; launcher ready to restart".into(),
        });
        "handoff_spawned".to_string()
    } else {
        events.push(UpdateProgressEvent {
            stage: "staged".into(),
            percent: 100,
            message: "Local snapshot staged and atomic handoff script prepared".into(),
        });
        "staged".to_string()
    };

    Ok(UpdateApplyResult {
        ok: true,
        status,
        exit_code: ExitCode::Ok.as_i32(),
        current_version: current_norm.to_string(),
        latest_version,
        target_version: Some(target_norm.to_string()),
        direction: direction.to_string(),
        source: "local_cache".into(),
        platform: opts.platform.clone(),
        confirmed: true,
        dry_run: false,
        downloaded: false,
        degraded: false,
        release_url,
        next_command: next_cmd,
        asset,
        mod_asset,
        backup_dir,
        downloaded_file: None,
        extracted_dir: Some(extracted_dir),
        handoff_script: Some(handoff),
        sha256: None,
        bytes_downloaded: None,
        error: None,
        progress_events: events,
    })
}

#[allow(clippy::too_many_arguments)]
fn apply_from_remote_release(
    opts: &UpdateApplyOptions,
    current_norm: &str,
    target_norm: &str,
    latest_version: Option<String>,
    direction: &str,
    release_url: String,
    next_cmd: String,
    asset: Option<SelectedUpdateAsset>,
    mod_asset: Option<SelectedUpdateAsset>,
    versions_dir: &Path,
    downloader: &dyn RuntimeDownloader,
) -> H2tResult<UpdateApplyResult> {
    let Some(asset) = asset else {
        return Ok(UpdateApplyResult {
            ok: false,
            status: "fallback_manual_url".into(),
            exit_code: ExitCode::Ok.as_i32(),
            current_version: current_norm.to_string(),
            latest_version,
            target_version: Some(target_norm.to_string()),
            direction: direction.to_string(),
            source: "remote_release".into(),
            platform: opts.platform.clone(),
            confirmed: opts.yes,
            dry_run: opts.dry_run,
            downloaded: false,
            degraded: true,
            release_url: release_url.clone(),
            next_command: next_cmd,
            asset: None,
            mod_asset,
            backup_dir: None,
            downloaded_file: None,
            extracted_dir: None,
            handoff_script: None,
            sha256: None,
            bytes_downloaded: None,
            error: Some(format!(
                "no launcher asset matched platform {}; open {}",
                opts.platform, release_url
            )),
            progress_events: vec![UpdateProgressEvent {
                stage: "fallback".into(),
                percent: 100,
                message: format!("Manual download required: {release_url}"),
            }],
        });
    };

    validate_release_asset_url(&asset.download_url, &asset.name)?;

    if !opts.yes {
        return Ok(UpdateApplyResult {
            ok: false,
            status: "awaiting_confirmation".into(),
            exit_code: ExitCode::AwaitingConfirmation.as_i32(),
            current_version: current_norm.to_string(),
            latest_version,
            target_version: Some(target_norm.to_string()),
            direction: direction.to_string(),
            source: "remote_release".into(),
            platform: opts.platform.clone(),
            confirmed: false,
            dry_run: opts.dry_run,
            downloaded: false,
            degraded: false,
            release_url,
            next_command: next_cmd,
            asset: Some(asset),
            mod_asset,
            backup_dir: None,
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

    let version_stage = opts
        .staging_dir
        .join(format!("{VERSION_DIR_PREFIX}{target_norm}"));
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
            current_version: current_norm.to_string(),
            latest_version,
            target_version: Some(target_norm.to_string()),
            direction: direction.to_string(),
            source: "remote_release".into(),
            platform: opts.platform.clone(),
            confirmed: true,
            dry_run: true,
            downloaded: false,
            degraded: false,
            release_url,
            next_command: next_cmd,
            asset: Some(asset),
            mod_asset,
            backup_dir: None,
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
                message: format!(
                    "Download returned HTTP {}; falling back to manual page",
                    o.status_code
                ),
            });
            return Ok(UpdateApplyResult {
                ok: false,
                status: "fallback_manual_url".into(),
                exit_code: ExitCode::Ok.as_i32(),
                current_version: current_norm.to_string(),
                latest_version,
                target_version: Some(target_norm.to_string()),
                direction: direction.to_string(),
                source: "remote_release".into(),
                platform: opts.platform.clone(),
                confirmed: true,
                dry_run: false,
                downloaded: false,
                degraded: true,
                release_url,
                next_command: next_cmd,
                asset: Some(asset),
                mod_asset,
                backup_dir: None,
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
                current_version: current_norm.to_string(),
                latest_version,
                target_version: Some(target_norm.to_string()),
                direction: direction.to_string(),
                source: "remote_release".into(),
                platform: opts.platform.clone(),
                confirmed: true,
                dry_run: false,
                downloaded: false,
                degraded: true,
                release_url,
                next_command: next_cmd,
                asset: Some(asset),
                mod_asset,
                backup_dir: None,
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
            percent: 75,
            message: "Archive extracted safely".into(),
        });
        extracted_dir.clone()
    } else {
        fs::create_dir_all(&extracted_dir)?;
        fs::copy(&archive_path, extracted_dir.join(&asset.name))?;
        extracted_dir.clone()
    };

    let backup_dir = backup_current_install_with_target(
        &opts.install_dir,
        versions_dir,
        current_norm,
        opts.max_cached_versions,
        opts.pinned_version.as_deref(),
        Some(target_norm),
    )?;
    if backup_dir.is_some() {
        events.push(UpdateProgressEvent {
            stage: "backup".into(),
            percent: 88,
            message: format!("Backed up current v{current_norm} snapshot"),
        });
    }

    let handoff = write_handoff_script_with_version(
        &version_stage,
        &opts.platform,
        &payload_dir,
        &opts.install_dir,
        opts.wait_pid,
        opts.relaunch,
        Some(target_norm),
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
        current_version: current_norm.to_string(),
        latest_version,
        target_version: Some(target_norm.to_string()),
        direction: direction.to_string(),
        source: "remote_release".into(),
        platform: opts.platform.clone(),
        confirmed: true,
        dry_run: false,
        downloaded: true,
        degraded: false,
        release_url,
        next_command: next_cmd,
        asset: Some(asset),
        mod_asset,
        backup_dir,
        downloaded_file: Some(archive_path),
        extracted_dir: Some(extracted_dir),
        handoff_script: Some(handoff),
        sha256: Some(computed_sha256),
        bytes_downloaded: Some(outcome.bytes.len() as u64),
        error: None,
        progress_events: events,
    })
}

pub fn apply_update(
    opts: &UpdateApplyOptions,
    fetcher: &dyn ReleaseFeedFetcher,
    downloader: &dyn RuntimeDownloader,
) -> H2tResult<UpdateApplyResult> {
    ensure_not_saved_games(&opts.staging_dir)?;
    ensure_not_saved_games(&opts.install_dir)?;
    let versions_dir = resolve_versions_dir(opts)?;
    let current = SemVer::parse(&opts.current_version)?;
    let current_norm = current.normalized();

    if let Some(raw_target) = opts
        .target_version
        .as_deref()
        .map(str::trim)
        .filter(|s| !s.is_empty())
    {
        let target = SemVer::parse(raw_target)?;
        let target_norm = target.normalized();
        let next_cmd = format!("h2t update apply --version {target_norm} --yes");

        if target == current && !opts.force {
            return Ok(UpdateApplyResult {
                ok: true,
                status: "up_to_date".into(),
                exit_code: ExitCode::Ok.as_i32(),
                current_version: current_norm,
                latest_version: Some(target_norm.clone()),
                target_version: Some(target_norm.clone()),
                direction: "noop".into(),
                source: "none".into(),
                platform: opts.platform.clone(),
                confirmed: opts.yes,
                dry_run: opts.dry_run,
                downloaded: false,
                degraded: false,
                release_url: format!(
                    "{OFFICIAL_REPO_URL_PREFIX}releases/tag/{VERSION_DIR_PREFIX}{target_norm}"
                ),
                next_command: next_cmd,
                asset: None,
                mod_asset: None,
                backup_dir: None,
                downloaded_file: None,
                extracted_dir: None,
                handoff_script: None,
                sha256: None,
                bytes_downloaded: None,
                error: None,
                progress_events: vec![UpdateProgressEvent {
                    stage: "check".into(),
                    percent: 100,
                    message: format!("already running target version v{target_norm}"),
                }],
            });
        }

        let direction = version_direction(&current, &target);

        if opts.prefer_local_cache && opts.expected_sha256.is_none() {
            if let Some(snapshot_dir) = find_usable_local_snapshot(&versions_dir, &target)? {
                let release_url = format!(
                    "{OFFICIAL_REPO_URL_PREFIX}releases/tag/{VERSION_DIR_PREFIX}{target_norm}"
                );
                return apply_from_local_snapshot(
                    opts,
                    &current_norm,
                    &target_norm,
                    Some(target_norm.clone()),
                    direction,
                    release_url,
                    next_cmd,
                    &snapshot_dir,
                    &versions_dir,
                    None,
                    None,
                );
            }
        }

        let api_url = opts
            .api_url_override
            .as_deref()
            .unwrap_or(DEFAULT_RELEASES_API_URL);
        let releases = fetcher
            .fetch_releases(api_url)
            .map_err(H2tError::Network)?;

        let mut matched: Option<&ReleaseFeedEntry> = None;
        let mut latest_ver: Option<SemVer> = None;
        for rel in &releases {
            if rel.draft {
                continue;
            }
            let Ok(ver) = SemVer::parse(&rel.tag_name) else {
                continue;
            };
            if ver == target {
                matched = Some(rel);
            }
            if !(rel.prerelease || ver.is_prerelease()) || opts.include_prerelease {
                match &latest_ver {
                    None => latest_ver = Some(ver),
                    Some(best) if ver > *best => latest_ver = Some(ver),
                    _ => {}
                }
            }
        }

        let Some(rel) = matched else {
            return Err(H2tError::not_found(
                "release_version_not_found",
                format!(
                    "version v{target_norm} not found in local snapshots or remote releases"
                ),
            ));
        };

        let release_url = trusted_release_html_url(rel);
        let asset = select_launcher_asset(&rel.assets, &opts.platform);
        let mod_asset = select_mod_asset(&rel.assets);

        return apply_from_remote_release(
            opts,
            &current_norm,
            &target_norm,
            latest_ver.map(|v| v.normalized()).or_else(|| Some(target_norm.clone())),
            direction,
            release_url,
            next_cmd,
            asset,
            mod_asset,
            &versions_dir,
            downloader,
        );
    }

    // Default mode: target latest release
    let check = check_for_update(
        &UpdateCheckOptions {
            current_version: opts.current_version.clone(),
            platform: opts.platform.clone(),
            include_prerelease: opts.include_prerelease,
            pinned_version: None,
            versions_dir: Some(versions_dir.clone()),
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
            latest_version: check.latest_version.clone(),
            target_version: check.latest_version,
            direction: "noop".into(),
            source: "none".into(),
            platform: opts.platform.clone(),
            confirmed: opts.yes,
            dry_run: opts.dry_run,
            downloaded: false,
            degraded: false,
            release_url: check.release_url,
            next_command: next_cmd,
            asset: check.asset,
            mod_asset: check.mod_asset,
            backup_dir: None,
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
        .unwrap_or_else(|| current_norm.clone());
    let target_ver = SemVer::parse(&latest_tag)?;
    let direction = version_direction(&current, &target_ver);

    if opts.prefer_local_cache && opts.expected_sha256.is_none() {
        if let Some(snapshot_dir) = find_usable_local_snapshot(&versions_dir, &target_ver)? {
            return apply_from_local_snapshot(
                opts,
                &check.current_version,
                &latest_tag,
                Some(latest_tag.clone()),
                direction,
                check.release_url,
                next_cmd,
                &snapshot_dir,
                &versions_dir,
                check.asset,
                check.mod_asset,
            );
        }
    }

    apply_from_remote_release(
        opts,
        &check.current_version,
        &latest_tag,
        check.latest_version,
        direction,
        check.release_url,
        next_cmd,
        check.asset,
        check.mod_asset,
        &versions_dir,
        downloader,
    )
}

pub fn apply_update_live(opts: &UpdateApplyOptions) -> H2tResult<UpdateApplyResult> {
    let fetcher = HttpReleaseFeedFetcher::default();
    let downloader = HttpRuntimeDownloader {
        timeout_secs: DEFAULT_DOWNLOAD_TIMEOUT_SECS,
    };
    apply_update(opts, &fetcher, &downloader)
}

// ============================================================================
// D129: Official Mod package download into `<config_dir>/mod-cache/v<ver>/`
// ============================================================================

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
pub struct ModInstallOptions {
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub target_version: Option<String>,
    pub include_prerelease: bool,
    pub yes: bool,
    pub mod_cache_dir: PathBuf,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub expected_sha256: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub api_url_override: Option<String>,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
pub struct ModInstallResult {
    pub ok: bool,
    /// `"awaiting_confirmation"` | `"installed"` | `"fallback_manual_url"`
    pub status: String,
    pub exit_code: i32,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub version: Option<String>,
    pub release_url: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub asset: Option<SelectedUpdateAsset>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub installed_dir: Option<PathBuf>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub sha256: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub bytes_downloaded: Option<u64>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub error: Option<String>,
}

/// Downloads the matching official `Hades2Together-Mod-*.zip` release asset, verifies its
/// SHA-256 checksum, and safely extracts it into `<mod_cache_dir>/v<ver>/` (never touching Saved Games).
pub fn install_mod_from_release(
    opts: &ModInstallOptions,
    fetcher: &dyn ReleaseFeedFetcher,
    downloader: &dyn RuntimeDownloader,
) -> H2tResult<ModInstallResult> {
    ensure_not_saved_games(&opts.mod_cache_dir)?;

    let desired_ver = opts
        .target_version
        .as_deref()
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .map(SemVer::parse)
        .transpose()?;

    let api_url = opts
        .api_url_override
        .as_deref()
        .unwrap_or(DEFAULT_RELEASES_API_URL);
    let releases = fetcher
        .fetch_releases(api_url)
        .map_err(H2tError::Network)?;

    let preferred_cur = SemVer::parse(LAUNCHER_VERSION).ok();
    let mut chosen: Option<(SemVer, &ReleaseFeedEntry, SelectedUpdateAsset)> = None;
    let mut exact_current: Option<(SemVer, &ReleaseFeedEntry, SelectedUpdateAsset)> = None;
    for rel in &releases {
        if rel.draft {
            continue;
        }
        let Ok(ver) = SemVer::parse(&rel.tag_name) else {
            continue;
        };
        if let Some(target) = &desired_ver {
            if &ver != target {
                continue;
            }
        } else if (rel.prerelease || ver.is_prerelease()) && !opts.include_prerelease {
            continue;
        }
        let Some(mod_asset) = select_mod_asset(&rel.assets) else {
            continue;
        };
        if desired_ver.is_none() && preferred_cur.as_ref() == Some(&ver) {
            exact_current = Some((ver.clone(), rel, mod_asset.clone()));
        }
        match &chosen {
            None => chosen = Some((ver, rel, mod_asset)),
            Some((best_ver, _, _)) if ver > *best_ver => chosen = Some((ver, rel, mod_asset)),
            _ => {}
        }
    }
    if desired_ver.is_none() && exact_current.is_some() {
        chosen = exact_current;
    }

    let Some((ver, rel, asset)) = chosen else {
        let ver_hint = desired_ver
            .as_ref()
            .map(|v| format!("v{}", v.normalized()))
            .unwrap_or_else(|| "latest".to_string());
        return Ok(ModInstallResult {
            ok: false,
            status: "fallback_manual_url".to_string(),
            exit_code: ExitCode::NotFound.as_i32(),
            version: desired_ver.map(|v| v.normalized()),
            release_url: DEFAULT_RELEASES_PAGE_URL.to_string(),
            asset: None,
            installed_dir: None,
            sha256: None,
            bytes_downloaded: None,
            error: Some(format!(
                "no official Hades2Together-Mod-*.zip asset found for {ver_hint}"
            )),
        });
    };

    let ver_norm = ver.normalized();
    let release_url = trusted_release_html_url(rel);
    validate_release_asset_url(&asset.download_url, &asset.name)?;

    if !opts.yes {
        return Ok(ModInstallResult {
            ok: false,
            status: "awaiting_confirmation".to_string(),
            exit_code: ExitCode::AwaitingConfirmation.as_i32(),
            version: Some(ver_norm),
            release_url,
            asset: Some(asset),
            installed_dir: None,
            sha256: None,
            bytes_downloaded: None,
            error: None,
        });
    }

    let outcome = match downloader.download(&asset.download_url) {
        Ok(o) if (200..300).contains(&o.status_code) && !o.bytes.is_empty() => o,
        Ok(o) => {
            return Ok(ModInstallResult {
                ok: false,
                status: "fallback_manual_url".to_string(),
                exit_code: ExitCode::BridgeError.as_i32(),
                version: Some(ver_norm),
                release_url,
                asset: Some(asset),
                installed_dir: None,
                sha256: None,
                bytes_downloaded: None,
                error: Some(format!("HTTP {} downloading mod package", o.status_code)),
            });
        }
        Err(err) => {
            return Ok(ModInstallResult {
                ok: false,
                status: "fallback_manual_url".to_string(),
                exit_code: ExitCode::BridgeError.as_i32(),
                version: Some(ver_norm),
                release_url,
                asset: Some(asset),
                installed_dir: None,
                sha256: None,
                bytes_downloaded: None,
                error: Some(err),
            });
        }
    };

    if outcome.bytes.len() as u64 > MAX_UPDATE_DOWNLOAD_BYTES {
        return Err(H2tError::security(
            "mod_size_limit_exceeded",
            format!("mod download exceeds max size ({MAX_UPDATE_DOWNLOAD_BYTES} bytes)"),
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
                    "mod package SHA-256 mismatch: expected {expected}, got {computed_sha256}"
                ),
            ));
        }
    }

    let dest_dir = opts
        .mod_cache_dir
        .join(format!("{VERSION_DIR_PREFIX}{ver_norm}"));
    ensure_not_saved_games(&dest_dir)?;
    extract_zip_safely(&outcome.bytes, &dest_dir)?;

    Ok(ModInstallResult {
        ok: true,
        status: "installed".to_string(),
        exit_code: ExitCode::Ok.as_i32(),
        version: Some(ver_norm),
        release_url,
        asset: Some(asset),
        installed_dir: Some(dest_dir),
        sha256: Some(computed_sha256),
        bytes_downloaded: Some(outcome.bytes.len() as u64),
        error: None,
    })
}

pub fn install_mod_from_release_live(opts: &ModInstallOptions) -> H2tResult<ModInstallResult> {
    let fetcher = HttpReleaseFeedFetcher::default();
    let downloader = HttpRuntimeDownloader {
        timeout_secs: DEFAULT_DOWNLOAD_TIMEOUT_SECS,
    };
    install_mod_from_release(opts, &fetcher, &downloader)
}
