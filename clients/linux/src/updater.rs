//! Headless Linux in-app update checker, HTTPS-only mirror downloader,
//! SHA-256 verifier, tar-slip-safe extractor, atomic portable swapper, and
//! package-manager / Flatpak / read-only fallback logic (`#766`, ADR 0007).
//!
//! Zero new Cargo dependencies:
//! - Wraps [`mumbo_core::update`] for manifest parsing, SemVer 2.0.0
//!   comparison, channel/target selection, HTTPS URL validation, and streaming
//!   constant-time SHA-256 verification.
//! - Uses system `curl` via explicit argument vectors (never `sh -c`) with
//!   `--proto =https --proto-redir =https --tlsv1.2` for HTTPS transport.
//! - Uses system `tar` via explicit argument vectors with strict pre-extract
//!   listing validation (tar-slip, absolute paths, device nodes, hardlinks,
//!   and escaping symlinks rejected) and post-extract bundle verification.

use std::cmp::Ordering;
use std::collections::HashSet;
use std::ffi::CStr;
use std::fmt;
use std::fs::{self, File, OpenOptions};
use std::io::{self, Read, Write};
#[cfg(unix)]
use std::os::unix::fs::{OpenOptionsExt, PermissionsExt};
use std::path::{Component, Path, PathBuf};
use std::process::{Command, ExitStatus, Stdio};
use std::sync::atomic::{AtomicBool, AtomicU64, Ordering as AtomicOrdering};
use std::sync::Arc;
use std::thread;
use std::time::{Duration, SystemTime, UNIX_EPOCH};

use mumbo_core::mcp::VoiceConnectionState;
use mumbo_core::model_registry::is_valid_https_mirror_url;
pub use mumbo_core::update::{
    compare_semver, evaluate_update, is_valid_update_filename,
    parse_and_validate_update_manifest_json, parse_semver, resolve_manifest_url, select_artifact,
    validate_update_manifest, verify_artifact_bytes, verify_artifact_file, SemVer, UpdateArch,
    UpdateArtifact, UpdateChannel, UpdateCheckOutcome, UpdateCheckResult, UpdateFormat,
    UpdateInstallMode, UpdateManifest, UpdateManifestError, UpdatePlatform, MAX_RELEASE_NOTES_LEN,
    MAX_UPDATE_ARTIFACTS, MAX_UPDATE_ARTIFACT_BYTES, MAX_UPDATE_MIRROR_URLS,
    UPDATE_MANIFEST_SCHEMA_VERSION,
};
use serde::{Deserialize, Serialize};

use crate::read_receipts::ReaderLocale;
use crate::voice::ReconnectState;

/// Official rolling stable manifest URL on GitHub Releases (ADR 0007).
pub const DEFAULT_STABLE_MANIFEST_URL: &str =
    "https://github.com/mumbo-org/mumbo/releases/latest/download/update-manifest.json";

/// Official opt-in rolling preview manifest URL on GitHub Releases (ADR 0007).
pub const DEFAULT_PREVIEW_MANIFEST_URL: &str =
    "https://github.com/mumbo-org/mumbo/releases/download/preview/update-manifest.json";

/// Canonical source repository URL shown in About.
pub const DEFAULT_REPOSITORY_URL: &str = "https://github.com/mumbo-org/mumbo";

/// Maximum allowed `update-manifest.json` payload size (1 MiB).
pub const MAX_MANIFEST_BYTES: u64 = 1_048_576;

/// Maximum stderr bytes retained from child processes (`curl`, `tar`).
const MAX_SUBPROCESS_STDERR_BYTES: usize = 64 * 1024;

/// Maximum stdout bytes retained from `tar` listing or `curl --write-out`.
const MAX_SUBPROCESS_STDOUT_BYTES: usize = 16 * 1024 * 1024;

/// Maximum stdout bytes retained specifically for `curl --write-out %{url_effective}`.
const MAX_CURL_WRITEOUT_BYTES: usize = 8 * 1024;

/// Current Linux client version stamped at build time via `MUMBO_BUILD_VERSION`,
/// falling back to `CARGO_PKG_VERSION` when unset or empty.
pub const CURRENT_CLIENT_VERSION: &str = match option_env!("MUMBO_BUILD_VERSION") {
    Some(version) if !version.is_empty() => version,
    _ => env!("CARGO_PKG_VERSION"),
};

/// Resolves a build-stamped version override into a valid SemVer 2.0.0 string
/// (stripping a single optional leading `v`/`V`), falling back to `fallback`.
pub fn resolve_client_version<'a>(build_version: Option<&'a str>, fallback: &'a str) -> &'a str {
    let normalize = |raw: &'a str| -> Option<&'a str> {
        let trimmed = raw.trim();
        let stripped = trimmed
            .strip_prefix('v')
            .or_else(|| trimmed.strip_prefix('V'))
            .unwrap_or(trimmed);
        if !stripped.is_empty() && parse_semver(stripped).is_ok() {
            Some(stripped)
        } else {
            None
        }
    };
    build_version
        .and_then(normalize)
        .or_else(|| normalize(fallback))
        .unwrap_or(fallback)
}

/// Returns the validated runtime Linux client SemVer string.
pub fn current_client_version() -> &'static str {
    resolve_client_version(Some(CURRENT_CLIENT_VERSION), env!("CARGO_PKG_VERSION"))
}

/// Required main binary name inside `mumbo-linux-*.tar.gz`.
pub const REQUIRED_MAIN_BINARY: &str = "mumbo-linux";

/// Required companion shared libraries inside `mumbo-linux-*.tar.gz`
/// (`.github/workflows/rolling-preview.yml:449-460`).
pub const REQUIRED_COMPANION_LIBS: &[&str] = &["libmumbo_core.so", "libmumbo_voice.so"];

/// Default interval between automatic background update checks (4 hours).
pub const DEFAULT_AUTO_CHECK_INTERVAL_SECS: u64 = 14_400;

/// Monotonic counter for unique temp/probe filenames.
static TEMP_SEQ: AtomicU64 = AtomicU64::new(1);

/// Callback invoked during artifact download with `(received_bytes, total_bytes)`.
pub type ProgressCallback<'a> = dyn Fn(u64, Option<u64>) + Send + Sync + 'a;

/// Returns the static `mumbo-core` version string exported by the linked library.
pub fn mumbo_core_version() -> &'static str {
    // SAFETY: `mumbo_core::ffi::mumbo_core_version` returns a `'static`
    // NUL-terminated UTF-8 literal pointer that must not be freed.
    let ptr = mumbo_core::ffi::mumbo_core_version();
    if ptr.is_null() {
        return "unknown";
    }
    unsafe { CStr::from_ptr(ptr) }.to_str().unwrap_or("unknown")
}

/// Returns the compile-time target [`UpdateArch`] for this Linux binary.
pub const fn current_update_arch() -> UpdateArch {
    #[cfg(target_arch = "aarch64")]
    {
        UpdateArch::Arm64
    }
    #[cfg(target_arch = "x86_64")]
    {
        UpdateArch::X64
    }
    #[cfg(not(any(target_arch = "aarch64", target_arch = "x86_64")))]
    {
        UpdateArch::Noarch
    }
}

/// Returns current UNIX timestamp in seconds.
pub fn now_epoch_secs() -> u64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|d| d.as_secs())
        .unwrap_or(0)
}

/// Structured, redacted error returned by the Linux updater.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum UpdateError {
    InvalidUrl(String),
    InsecureRedirect(String),
    Network(String),
    HttpStatus { status: u16, message: String },
    Manifest(UpdateManifestError),
    SizeExceeded { limit: u64 },
    SizeMismatch { expected: u64, actual: u64 },
    ChecksumMismatch,
    ArchiveUnsafe(String),
    ArchiveMissingFile(String),
    UnsupportedInstallMode(String),
    ActiveCallDeferred,
    Cancelled,
    Io(String),
}

impl From<UpdateManifestError> for UpdateError {
    fn from(err: UpdateManifestError) -> Self {
        match err {
            UpdateManifestError::ChecksumMismatch => Self::ChecksumMismatch,
            UpdateManifestError::InvalidUrl(msg) => Self::InvalidUrl(msg.to_string()),
            other => Self::Manifest(other),
        }
    }
}

impl fmt::Display for UpdateError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            Self::InvalidUrl(msg) => write!(f, "Invalid HTTPS update URL: {msg}"),
            Self::InsecureRedirect(msg) => write!(f, "Blocked insecure redirect: {msg}"),
            Self::Network(msg) => write!(f, "Network error: {msg}"),
            Self::HttpStatus { status, message } => {
                write!(f, "HTTP {status}: {message}")
            }
            Self::Manifest(err) => write!(f, "Invalid update manifest: {err}"),
            Self::SizeExceeded { limit } => {
                write!(f, "Download exceeded maximum allowed size ({limit} bytes)")
            }
            Self::SizeMismatch { expected, actual } => {
                write!(
                    f,
                    "Downloaded artifact size mismatch (expected {expected} bytes, got {actual})"
                )
            }
            Self::ChecksumMismatch => {
                write!(
                    f,
                    "SHA-256 verification failed; staged file was deleted immediately"
                )
            }
            Self::ArchiveUnsafe(msg) => write!(f, "Unsafe update archive rejected: {msg}"),
            Self::ArchiveMissingFile(name) => {
                write!(f, "Update archive is missing required file: {name}")
            }
            Self::UnsupportedInstallMode(msg) => {
                write!(f, "In-app replacement unavailable: {msg}")
            }
            Self::ActiveCallDeferred => write!(
                f,
                "Voice call in progress — update will not restart automatically"
            ),
            Self::Cancelled => write!(f, "Update download cancelled"),
            Self::Io(msg) => write!(f, "Update I/O error: {msg}"),
        }
    }
}

impl std::error::Error for UpdateError {}

// ============================================================================
// URL Validation, Mirror Resolution & Error Redaction
// ============================================================================

/// Strictly validates that `raw` is an HTTPS URL with no embedded userinfo,
/// whitespace, control chars, or invalid host/port.
pub fn validate_https_url_strict(raw: &str) -> Result<String, UpdateError> {
    if !is_valid_https_mirror_url(raw) {
        return Err(UpdateError::InvalidUrl(
            "URL must use https:// with a valid hostname and no embedded userinfo or whitespace"
                .to_string(),
        ));
    }
    Ok(raw.to_string())
}

/// Strips embedded userinfo, query strings, and fragments from a URL before
/// showing it in logs or UI errors.
pub fn redact_url_for_display(raw: &str) -> String {
    let trimmed = raw.trim();
    let without_fragment = trimmed.split('#').next().unwrap_or(trimmed);
    let without_query = without_fragment
        .split('?')
        .next()
        .unwrap_or(without_fragment);
    if let Some((scheme, rest)) = without_query.split_once("://") {
        let authority_end = rest.find('/').unwrap_or(rest.len());
        let authority = &rest[..authority_end];
        let path = &rest[authority_end..];
        let sanitized_authority = match authority.rfind('@') {
            Some(idx) => &authority[idx + 1..],
            None => authority,
        };
        format!("{scheme}://{sanitized_authority}{path}")
    } else {
        without_query.to_string()
    }
}

/// Redacts any embedded `http://` / `https://` URLs inside an arbitrary error
/// message (stripping query tokens, fragments, and `user:pass@`).
pub fn sanitize_error_message(raw: &str) -> String {
    let mut out = String::with_capacity(raw.len());
    for (idx, token) in raw.split_whitespace().enumerate() {
        if idx > 0 {
            out.push(' ');
        }
        let lower = token.to_ascii_lowercase();
        if let Some(pos) = lower.find("https://").or_else(|| lower.find("http://")) {
            out.push_str(&token[..pos]);
            let candidate = &token[pos..];
            let trimmed_end = candidate.trim_end_matches([',', ';', ')', ']', '"', '\'']);
            let suffix = &candidate[trimmed_end.len()..];
            out.push_str(&redact_url_for_display(trimmed_end));
            out.push_str(suffix);
        } else {
            out.push_str(token);
        }
    }
    out
}

/// Resolves the manifest URL for `channel`, honoring an optional custom HTTPS
/// manifest URL (ending in `.json`) or custom HTTPS mirror base URL.
pub fn resolve_channel_manifest_url(
    channel: UpdateChannel,
    custom_override: Option<&str>,
) -> Result<String, UpdateError> {
    if let Some(raw) = custom_override {
        let trimmed = raw.trim();
        if !trimmed.is_empty() {
            let validated = validate_https_url_strict(trimmed)?;
            let path_part = validated
                .split(['?', '#'])
                .next()
                .unwrap_or(&validated)
                .to_ascii_lowercase();
            if path_part.ends_with(".json") {
                return resolve_manifest_url(
                    "https://github.com/mumbo-org/mumbo/releases/download",
                    channel,
                    Some(&validated),
                )
                .map_err(UpdateError::from);
            }
            return resolve_manifest_url(&validated, channel, None).map_err(UpdateError::from);
        }
    }

    Ok(match channel {
        UpdateChannel::Stable => DEFAULT_STABLE_MANIFEST_URL.to_string(),
        UpdateChannel::Preview => DEFAULT_PREVIEW_MANIFEST_URL.to_string(),
    })
}

/// Returns ordered, deduplicated HTTPS candidate URLs for downloading `artifact`.
pub fn artifact_candidate_urls(artifact: &UpdateArtifact) -> Result<Vec<String>, UpdateError> {
    let mut urls = Vec::with_capacity(1 + artifact.mirror_urls.len());
    let mut seen = HashSet::new();
    let primary = validate_https_url_strict(&artifact.url)?;
    seen.insert(primary.clone());
    urls.push(primary);
    for mirror in &artifact.mirror_urls {
        let validated = validate_https_url_strict(mirror)?;
        if seen.insert(validated.clone()) {
            urls.push(validated);
        }
    }
    Ok(urls)
}

/// Returns the best matching release-notes HTTPS URL if valid.
pub fn validated_release_notes_url(raw: Option<&str>) -> Option<String> {
    raw.and_then(|s| {
        let trimmed = s.trim();
        if trimmed.is_empty() {
            None
        } else {
            validate_https_url_strict(trimmed).ok()
        }
    })
}

// ============================================================================
// XDG Paths & Persistent Update Settings
// ============================================================================

fn resolve_xdg_base(env_var: &str, home_fallback_suffix: &str) -> PathBuf {
    if let Some(val) = std::env::var_os(env_var) {
        let p = PathBuf::from(val);
        if p.is_absolute() {
            return p;
        }
    }
    if let Some(home) = std::env::var_os("HOME") {
        let p = PathBuf::from(home);
        if p.is_absolute() {
            return p.join(home_fallback_suffix);
        }
    }
    std::env::temp_dir().join(home_fallback_suffix.replace('/', "-"))
}

/// Returns `$XDG_CONFIG_HOME/mumbo` (or `~/.config/mumbo`).
pub fn mumbo_config_dir() -> PathBuf {
    resolve_xdg_base("XDG_CONFIG_HOME", ".config").join("mumbo")
}

/// Returns `$XDG_DATA_HOME/mumbo` (or `~/.local/share/mumbo`).
pub fn mumbo_data_dir() -> PathBuf {
    resolve_xdg_base("XDG_DATA_HOME", ".local/share").join("mumbo")
}

/// Returns `$XDG_CACHE_HOME/mumbo` (or `~/.cache/mumbo`).
pub fn mumbo_cache_dir() -> PathBuf {
    resolve_xdg_base("XDG_CACHE_HOME", ".cache").join("mumbo")
}

/// Returns `$XDG_CONFIG_HOME/mumbo/update-settings.json`.
pub fn update_settings_path() -> PathBuf {
    mumbo_config_dir().join("update-settings.json")
}

/// Returns `$XDG_CACHE_HOME/mumbo/updates/staging`.
pub fn updates_staging_root() -> PathBuf {
    mumbo_cache_dir().join("updates").join("staging")
}

/// Parses `XDG_DOWNLOAD_DIR="..."` from `user-dirs.dirs` safely (no shell exec).
pub fn parse_xdg_download_dir_from_user_dirs(
    content: &str,
    home_dir: Option<&Path>,
) -> Option<PathBuf> {
    for raw_line in content.lines() {
        let line = raw_line.trim();
        if line.is_empty() || line.starts_with('#') {
            continue;
        }
        let Some(rest) = line.strip_prefix("XDG_DOWNLOAD_DIR=") else {
            continue;
        };
        let value = rest.trim().trim_matches('"');
        if value.is_empty() {
            continue;
        }
        if let Some(sub) = value.strip_prefix("$HOME/") {
            let home = home_dir?;
            if sub.split('/').any(|c| c == "..") {
                return None;
            }
            return Some(home.join(sub));
        }
        if value == "$HOME" {
            return home_dir.map(Path::to_path_buf);
        }
        let path = PathBuf::from(value);
        if path.is_absolute() && !path.components().any(|c| matches!(c, Component::ParentDir)) {
            return Some(path);
        }
    }
    None
}

/// Resolves the Downloads folder (`$XDG_DOWNLOAD_DIR`, `user-dirs.dirs`,
/// `~/Downloads`, or `$XDG_CACHE_HOME/mumbo/updates/downloads`).
pub fn resolve_downloads_dir() -> PathBuf {
    if let Some(val) = std::env::var_os("XDG_DOWNLOAD_DIR") {
        let p = PathBuf::from(val);
        if p.is_absolute() {
            return p;
        }
    }
    let home = std::env::var_os("HOME").map(PathBuf::from);
    let user_dirs_path = resolve_xdg_base("XDG_CONFIG_HOME", ".config").join("user-dirs.dirs");
    if let Ok(content) = fs::read_to_string(&user_dirs_path) {
        if let Some(dir) = parse_xdg_download_dir_from_user_dirs(&content, home.as_deref()) {
            return dir;
        }
    }
    if let Some(home) = home {
        if home.is_absolute() {
            return home.join("Downloads");
        }
    }
    mumbo_cache_dir().join("updates").join("downloads")
}

/// Persisted Linux update preferences (`update-settings.json`).
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct UpdateSettings {
    #[serde(default = "default_auto_check")]
    pub auto_check: bool,
    #[serde(default = "default_channel")]
    pub channel: UpdateChannel,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub custom_mirror_url: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub skipped_version: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub last_checked_epoch_secs: Option<u64>,
}

const fn default_auto_check() -> bool {
    true
}

const fn default_channel() -> UpdateChannel {
    UpdateChannel::Stable
}

impl Default for UpdateSettings {
    fn default() -> Self {
        Self {
            auto_check: true,
            channel: UpdateChannel::Stable,
            custom_mirror_url: None,
            skipped_version: None,
            last_checked_epoch_secs: None,
        }
    }
}

impl UpdateSettings {
    /// Sanitizes loaded fields so invalid URLs or SemVer strings are never acted on.
    pub fn sanitize(&mut self) {
        if let Some(url) = self.custom_mirror_url.take() {
            let trimmed = url.trim();
            if !trimmed.is_empty() && validate_https_url_strict(trimmed).is_ok() {
                self.custom_mirror_url = Some(trimmed.to_string());
            }
        }
        if let Some(ver) = self.skipped_version.take() {
            let trimmed = ver.trim();
            if !trimmed.is_empty() && parse_semver(trimmed).is_ok() {
                self.skipped_version = Some(trimmed.to_string());
            }
        }
    }

    /// Loads settings from `path`, returning defaults if missing or unreadable.
    pub fn load_from(path: &Path) -> Self {
        let Ok(raw) = fs::read_to_string(path) else {
            return Self::default();
        };
        let Ok(mut parsed) = serde_json::from_str::<Self>(&raw) else {
            return Self::default();
        };
        parsed.sanitize();
        parsed
    }

    /// Atomically persists settings to `path` with `0700` dir / `0600` file permissions.
    pub fn save_to(&self, path: &Path) -> Result<(), UpdateError> {
        let parent = path
            .parent()
            .ok_or_else(|| UpdateError::Io("settings path has no parent directory".to_string()))?;
        create_private_dir_all(parent)?;
        if let Some(url) = &self.custom_mirror_url {
            validate_https_url_strict(url)?;
        }
        if let Some(ver) = &self.skipped_version {
            parse_semver(ver).map_err(UpdateError::from)?;
        }

        let json = serde_json::to_vec_pretty(self)
            .map_err(|err| UpdateError::Io(format!("failed to serialize settings: {err}")))?;

        let tmp_name = format!(
            ".update-settings.{}.{}.tmp",
            std::process::id(),
            TEMP_SEQ.fetch_add(1, AtomicOrdering::Relaxed)
        );
        let tmp_path = parent.join(tmp_name);
        let write_result = (|| -> io::Result<()> {
            let mut file = create_private_file(&tmp_path)?;
            file.write_all(&json)?;
            file.write_all(b"\n")?;
            file.sync_all()?;
            drop(file);
            fs::rename(&tmp_path, path)?;
            Ok(())
        })();
        if let Err(err) = write_result {
            let _ = fs::remove_file(&tmp_path);
            return Err(UpdateError::Io(format!(
                "failed to save update settings: {err}"
            )));
        }
        Ok(())
    }

    /// Loads settings from the canonical XDG config path.
    pub fn load_default() -> Self {
        Self::load_from(&update_settings_path())
    }

    /// Saves settings to the canonical XDG config path.
    pub fn save_default(&self) -> Result<(), UpdateError> {
        self.save_to(&update_settings_path())
    }
}

fn create_private_dir_all(path: &Path) -> Result<(), UpdateError> {
    fs::create_dir_all(path)
        .map_err(|err| UpdateError::Io(format!("failed to create directory: {err}")))?;
    #[cfg(unix)]
    {
        let _ = fs::set_permissions(path, fs::Permissions::from_mode(0o700));
    }
    Ok(())
}

fn create_private_file(path: &Path) -> io::Result<File> {
    let mut opts = OpenOptions::new();
    opts.write(true).create_new(true);
    #[cfg(unix)]
    opts.mode(0o600);
    opts.open(path)
}

// ============================================================================
// Install-Mode Detection & Package-Manager Hints
// ============================================================================

/// Recognized Linux package-management channels for fallback guidance.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub enum PackageManagerKind {
    Snap,
    AppImage,
    Debian,
    Rpm,
    Arch,
    Distro,
}

/// Classification of the running Mumbo Linux installation.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum InstallMode {
    /// Non-system directory writable by the current user; eligible for atomic swap.
    WritablePortable,
    /// System prefix (`/usr/bin`, `/usr/lib`, etc.) or non-writable directory.
    ReadOnlySystem,
    /// Running inside a Flatpak sandbox (`/.flatpak-info` or `FLATPAK_ID`).
    Flatpak,
    /// Managed by Snap, AppImage, or a distro package manager.
    PackageManaged { kind: PackageManagerKind },
}

impl InstallMode {
    /// Returns `true` when in-app atomic tarball replacement is permitted.
    pub const fn supports_in_app_replace(&self) -> bool {
        matches!(self, Self::WritablePortable)
    }

    /// Short user-facing badge/label for this install mode.
    pub fn label(&self, locale: ReaderLocale) -> &'static str {
        match (self, locale) {
            (Self::WritablePortable, ReaderLocale::ZhHans) => "便携版（可应用内更新）",
            (Self::WritablePortable, ReaderLocale::En) => "Portable (in-app update)",
            (Self::ReadOnlySystem, ReaderLocale::ZhHans) => "只读系统安装",
            (Self::ReadOnlySystem, ReaderLocale::En) => "Read-only system install",
            (Self::Flatpak, ReaderLocale::ZhHans) => "Flatpak 沙盒",
            (Self::Flatpak, ReaderLocale::En) => "Flatpak",
            (
                Self::PackageManaged {
                    kind: PackageManagerKind::Snap,
                },
                _,
            ) => "Snap",
            (
                Self::PackageManaged {
                    kind: PackageManagerKind::AppImage,
                },
                _,
            ) => "AppImage",
            (
                Self::PackageManaged {
                    kind: PackageManagerKind::Debian,
                },
                _,
            ) => "APT / .deb",
            (
                Self::PackageManaged {
                    kind: PackageManagerKind::Rpm,
                },
                _,
            ) => "RPM",
            (
                Self::PackageManaged {
                    kind: PackageManagerKind::Arch,
                },
                _,
            ) => "Pacman / AUR",
            (
                Self::PackageManaged {
                    kind: PackageManagerKind::Distro,
                },
                ReaderLocale::ZhHans,
            ) => "系统包管理器",
            (
                Self::PackageManaged {
                    kind: PackageManagerKind::Distro,
                },
                ReaderLocale::En,
            ) => "Package manager",
        }
    }

    /// Clear fallback hint when in-app replacement must not run.
    pub fn fallback_hint(&self, locale: ReaderLocale, flatpak_id: Option<&str>) -> String {
        match (self, locale) {
            (Self::WritablePortable, _) => String::new(),
            (Self::Flatpak, ReaderLocale::ZhHans) => {
                let id = flatpak_id.filter(|s| !s.is_empty()).unwrap_or("io.github.mumboorg.mumbo.linux");
                format!("此副本通过 Flatpak 安装，不会直接覆盖系统文件。请运行：flatpak update {id}，或下载已校验压缩包。")
            }
            (Self::Flatpak, ReaderLocale::En) => {
                let id = flatpak_id.filter(|s| !s.is_empty()).unwrap_or("io.github.mumboorg.mumbo.linux");
                format!("This copy is managed by Flatpak and will not overwrite itself. Run `flatpak update {id}` or download the verified archive.")
            }
            (Self::PackageManaged { kind: PackageManagerKind::Snap }, ReaderLocale::ZhHans) => {
                "此副本通过 Snap 安装。请使用 `snap refresh mumbo` 更新，或下载已校验压缩包。".to_string()
            }
            (Self::PackageManaged { kind: PackageManagerKind::Snap }, ReaderLocale::En) => {
                "This copy is managed by Snap. Run `snap refresh mumbo` to update, or download the verified archive.".to_string()
            }
            (Self::PackageManaged { kind: PackageManagerKind::AppImage }, ReaderLocale::ZhHans) => {
                "此副本作为 AppImage 运行。请下载已校验的新版本包并替换原文件。".to_string()
            }
            (Self::PackageManaged { kind: PackageManagerKind::AppImage }, ReaderLocale::En) => {
                "This copy is running as an AppImage. Download the verified archive and replace the file manually.".to_string()
            }
            (Self::PackageManaged { kind: PackageManagerKind::Debian }, ReaderLocale::ZhHans) => {
                "此副本由 APT/.deb 包管理器管理。请通过包管理器更新，或下载已校验压缩包。".to_string()
            }
            (Self::PackageManaged { kind: PackageManagerKind::Debian }, ReaderLocale::En) => {
                "This copy is managed by APT/.deb. Update via your package manager or download the verified archive.".to_string()
            }
            (Self::PackageManaged { kind: PackageManagerKind::Rpm }, ReaderLocale::ZhHans) => {
                "此副本由 RPM 包管理器管理。请通过包管理器更新，或下载已校验压缩包。".to_string()
            }
            (Self::PackageManaged { kind: PackageManagerKind::Rpm }, ReaderLocale::En) => {
                "This copy is managed by RPM. Update via your package manager or download the verified archive.".to_string()
            }
            (Self::PackageManaged { kind: PackageManagerKind::Arch }, ReaderLocale::ZhHans) => {
                "此副本由 Pacman/AUR 管理。请通过包管理器更新，或下载已校验压缩包。".to_string()
            }
            (Self::PackageManaged { kind: PackageManagerKind::Arch }, ReaderLocale::En) => {
                "This copy is managed by Pacman/AUR. Update via your package manager or download the verified archive.".to_string()
            }
            (Self::PackageManaged { kind: PackageManagerKind::Distro }, ReaderLocale::ZhHans)
            | (Self::ReadOnlySystem, ReaderLocale::ZhHans) => {
                "安装目录为只读或由系统管理，应用不会请求提权覆盖。请下载已校验压缩包并查看发行说明，或通过包管理器更新。".to_string()
            }
            (Self::PackageManaged { kind: PackageManagerKind::Distro }, ReaderLocale::En)
            | (Self::ReadOnlySystem, ReaderLocale::En) => {
                "The install directory is read-only or system-managed. Mumbo will never elevate privileges to overwrite it — download the verified archive or update via your package manager.".to_string()
            }
        }
    }
}

/// Injectable environment snapshot for deterministic install-mode tests.
#[derive(Debug, Clone)]
pub struct InstallEnvProbe {
    pub exe_path: PathBuf,
    pub has_flatpak_info: bool,
    pub flatpak_id: Option<String>,
    pub snap_env: Option<String>,
    pub appimage_env: Option<String>,
    pub distro_marker: Option<PackageManagerKind>,
    pub is_dir_writable: bool,
}

impl InstallEnvProbe {
    /// Classifies the installation without touching global state.
    pub fn classify(&self) -> InstallMode {
        if self.has_flatpak_info
            || self
                .flatpak_id
                .as_deref()
                .is_some_and(|s| !s.trim().is_empty())
        {
            return InstallMode::Flatpak;
        }
        if self
            .snap_env
            .as_deref()
            .is_some_and(|s| !s.trim().is_empty())
        {
            return InstallMode::PackageManaged {
                kind: PackageManagerKind::Snap,
            };
        }
        if self
            .appimage_env
            .as_deref()
            .is_some_and(|s| !s.trim().is_empty())
        {
            return InstallMode::PackageManaged {
                kind: PackageManagerKind::AppImage,
            };
        }

        if is_nix_or_snap_path(&self.exe_path) {
            let kind = if self.exe_path.starts_with("/snap") {
                PackageManagerKind::Snap
            } else {
                PackageManagerKind::Distro
            };
            return InstallMode::PackageManaged { kind };
        }

        if is_system_install_prefix(&self.exe_path) {
            return match self.distro_marker {
                Some(kind) => InstallMode::PackageManaged { kind },
                None => InstallMode::ReadOnlySystem,
            };
        }

        if let Some(kind) = self.distro_marker {
            return InstallMode::PackageManaged { kind };
        }

        if self.is_dir_writable {
            InstallMode::WritablePortable
        } else {
            InstallMode::ReadOnlySystem
        }
    }
}

/// Resolved install information for the running executable.
#[derive(Debug, Clone)]
pub struct InstallEnvironment {
    pub exe_path: PathBuf,
    pub install_dir: PathBuf,
    pub mode: InstallMode,
    pub flatpak_id: Option<String>,
}

fn is_nix_or_snap_path(exe_path: &Path) -> bool {
    exe_path.starts_with("/nix/store") || exe_path.starts_with("/snap")
}

fn is_system_install_prefix(exe_path: &Path) -> bool {
    const SYSTEM_PREFIXES: &[&str] = &[
        "/usr/bin",
        "/usr/lib",
        "/usr/lib64",
        "/usr/libexec",
        "/usr/local/bin",
        "/usr/local/lib",
        "/usr/share",
        "/bin",
        "/sbin",
        "/app",
    ];
    SYSTEM_PREFIXES
        .iter()
        .any(|prefix| exe_path.starts_with(prefix))
}

/// Probes whether `dir` is actually writable by creating and immediately
/// deleting a unique temp file.
pub fn probe_dir_writable(dir: &Path) -> bool {
    let probe_name = format!(
        ".mumbo-write-probe-{}-{}",
        std::process::id(),
        TEMP_SEQ.fetch_add(1, AtomicOrdering::Relaxed)
    );
    let probe_path = dir.join(probe_name);
    match create_private_file(&probe_path) {
        Ok(file) => {
            drop(file);
            let _ = fs::remove_file(&probe_path);
            true
        }
        Err(_) => false,
    }
}

/// Detects the current running binary's [`InstallEnvironment`].
pub fn detect_install_environment() -> InstallEnvironment {
    let exe_path = std::env::current_exe().unwrap_or_else(|_| PathBuf::from(REQUIRED_MAIN_BINARY));
    let install_dir = exe_path
        .parent()
        .map(Path::to_path_buf)
        .unwrap_or_else(|| PathBuf::from("."));
    let flatpak_id = std::env::var("FLATPAK_ID").ok();
    let is_dir_writable = if is_system_install_prefix(&exe_path) || is_nix_or_snap_path(&exe_path) {
        false
    } else {
        probe_dir_writable(&install_dir)
    };
    let probe = InstallEnvProbe {
        exe_path: exe_path.clone(),
        has_flatpak_info: Path::new("/.flatpak-info").exists(),
        flatpak_id: flatpak_id.clone(),
        snap_env: std::env::var("SNAP").ok(),
        appimage_env: std::env::var("APPIMAGE").ok(),
        distro_marker: detect_distro_marker(&install_dir),
        is_dir_writable,
    };
    InstallEnvironment {
        exe_path,
        install_dir,
        mode: probe.classify(),
        flatpak_id,
    }
}

fn detect_distro_marker(install_dir: &Path) -> Option<PackageManagerKind> {
    if install_dir.join(".mumbo-deb-managed").exists() {
        return Some(PackageManagerKind::Debian);
    }
    if install_dir.join(".mumbo-rpm-managed").exists() {
        return Some(PackageManagerKind::Rpm);
    }
    if install_dir.join(".mumbo-arch-managed").exists() {
        return Some(PackageManagerKind::Arch);
    }
    if install_dir.join(".mumbo-package-managed").exists() {
        return Some(PackageManagerKind::Distro);
    }
    None
}

// ============================================================================
// Active Voice Call Deferral Helpers
// ============================================================================

/// Returns `true` when `state` indicates an active or connecting/reconnecting call.
pub fn is_voice_active(state: &VoiceConnectionState) -> bool {
    matches!(
        state,
        VoiceConnectionState::Connecting { .. } | VoiceConnectionState::Connected { .. }
    )
}

/// Returns `true` when `state` indicates an active or reconnecting voice session.
pub fn is_reconnect_active(state: &ReconnectState) -> bool {
    matches!(
        state,
        ReconnectState::Connected { .. } | ReconnectState::Reconnecting { .. }
    )
}

/// Returns `true` when quitting/relaunching to apply an update is allowed.
pub fn can_auto_relaunch(state: &VoiceConnectionState, user_confirmed_interrupt: bool) -> bool {
    !is_voice_active(state) || user_confirmed_interrupt
}

// ============================================================================
// Safe Subprocess Pipe Draining (No >64 KiB Pipe Deadlock)
// ============================================================================

struct SubprocessOutput {
    status: ExitStatus,
    stdout: Vec<u8>,
    stderr: Vec<u8>,
    stdout_truncated: bool,
}

fn read_bounded<R: Read>(mut reader: R, limit: usize) -> io::Result<(Vec<u8>, bool)> {
    let mut out = Vec::new();
    let mut buf = [0u8; 8192];
    let mut truncated = false;
    loop {
        let n = reader.read(&mut buf)?;
        if n == 0 {
            break;
        }
        let remaining = limit.saturating_sub(out.len());
        if remaining > 0 {
            let take = remaining.min(n);
            out.extend_from_slice(&buf[..take]);
            if take < n {
                truncated = true;
            }
        } else {
            truncated = true;
        }
    }
    Ok((out, truncated))
}

fn run_command_draining_pipes(
    cmd: &mut Command,
    max_stdout_bytes: usize,
    max_stderr_bytes: usize,
) -> Result<SubprocessOutput, UpdateError> {
    cmd.stdin(Stdio::null())
        .stdout(Stdio::piped())
        .stderr(Stdio::piped());
    let mut child = cmd
        .spawn()
        .map_err(|err| UpdateError::Io(format!("failed to spawn subprocess: {err}")))?;

    let stderr_handle = child.stderr.take().map(|stderr| {
        thread::spawn(move || read_bounded(stderr, max_stderr_bytes).unwrap_or_default())
    });

    let (stdout, stdout_truncated) = match child.stdout.take() {
        Some(stdout) => read_bounded(stdout, max_stdout_bytes).unwrap_or_default(),
        None => (Vec::new(), false),
    };

    let (stderr, _) = stderr_handle
        .and_then(|h| h.join().ok())
        .unwrap_or_default();

    let status = child
        .wait()
        .map_err(|err| UpdateError::Io(format!("failed waiting for subprocess: {err}")))?;

    Ok(SubprocessOutput {
        status,
        stdout,
        stderr,
        stdout_truncated,
    })
}

// ============================================================================
// HTTP Transport Trait & Zero-Dep `curl` Backend
// ============================================================================

/// Injectable HTTPS transport abstraction (mockable offline in unit tests).
pub trait UpdateHttpTransport: Send + Sync {
    /// Fetches an HTTPS resource into memory up to `max_bytes`.
    fn get_bytes(&self, url: &str, max_bytes: u64) -> Result<Vec<u8>, UpdateError>;

    /// Downloads an HTTPS resource to `dest` (max `max_bytes`), reporting
    /// progress and honoring `cancel`. Returns the downloaded byte count.
    fn download_to_file(
        &self,
        url: &str,
        dest: &Path,
        max_bytes: u64,
        progress: Option<&ProgressCallback<'_>>,
        cancel: Option<&AtomicBool>,
    ) -> Result<u64, UpdateError> {
        validate_https_url_strict(url)?;
        if cancel.is_some_and(|flag| flag.load(AtomicOrdering::Relaxed)) {
            return Err(UpdateError::Cancelled);
        }
        let bytes = self.get_bytes(url, max_bytes)?;
        if bytes.len() as u64 > max_bytes {
            return Err(UpdateError::SizeExceeded { limit: max_bytes });
        }
        if cancel.is_some_and(|flag| flag.load(AtomicOrdering::Relaxed)) {
            return Err(UpdateError::Cancelled);
        }
        if let Some(parent) = dest.parent() {
            create_private_dir_all(parent)?;
        }
        let write_res = (|| -> io::Result<()> {
            let _ = fs::remove_file(dest);
            let mut file = create_private_file(dest)?;
            file.write_all(&bytes)?;
            file.sync_all()?;
            Ok(())
        })();
        if let Err(err) = write_res {
            let _ = fs::remove_file(dest);
            return Err(UpdateError::Io(format!(
                "failed writing downloaded file: {err}"
            )));
        }
        let len = bytes.len() as u64;
        if let Some(cb) = progress {
            cb(len, Some(len));
        }
        Ok(len)
    }
}

/// Zero-dependency HTTPS transport backed by system `curl` invoked with
/// explicit argument vectors and strict TLS/redirect flags.
#[derive(Debug, Clone)]
pub struct CurlHttpTransport {
    pub curl_bin: PathBuf,
    pub connect_timeout_secs: u64,
    pub manifest_timeout_secs: u64,
    pub download_timeout_secs: u64,
}

impl Default for CurlHttpTransport {
    fn default() -> Self {
        Self {
            curl_bin: PathBuf::from("curl"),
            connect_timeout_secs: 15,
            manifest_timeout_secs: 30,
            download_timeout_secs: 600,
        }
    }
}

impl CurlHttpTransport {
    /// Builds the exact explicit argument vector for `curl` (no shell).
    pub fn build_args(
        &self,
        url: &str,
        dest: &Path,
        max_bytes: u64,
        max_time_secs: u64,
    ) -> Result<Vec<String>, UpdateError> {
        let validated = validate_https_url_strict(url)?;
        let dest_str = dest
            .to_str()
            .ok_or_else(|| UpdateError::Io("download path is not valid UTF-8".to_string()))?;
        Ok(vec![
            // `-q` MUST be first so curl ignores any ambient ~/.curlrc.
            "-q".to_string(),
            "--proto".to_string(),
            "=https".to_string(),
            "--proto-redir".to_string(),
            "=https".to_string(),
            "--tlsv1.2".to_string(),
            "--fail".to_string(),
            "--silent".to_string(),
            "--show-error".to_string(),
            "--location".to_string(),
            "--max-redirs".to_string(),
            "5".to_string(),
            "--connect-timeout".to_string(),
            self.connect_timeout_secs.to_string(),
            "--max-time".to_string(),
            max_time_secs.to_string(),
            "--max-filesize".to_string(),
            max_bytes.to_string(),
            "--user-agent".to_string(),
            format!("mumbo-linux/{}", current_client_version()),
            "--output".to_string(),
            dest_str.to_string(),
            "--write-out".to_string(),
            "%{url_effective}".to_string(),
            "--".to_string(),
            validated,
        ])
    }

    fn run_download(
        &self,
        url: &str,
        dest: &Path,
        max_bytes: u64,
        max_time_secs: u64,
        progress: Option<&ProgressCallback<'_>>,
        cancel: Option<&AtomicBool>,
    ) -> Result<u64, UpdateError> {
        let args = self.build_args(url, dest, max_bytes, max_time_secs)?;
        if let Some(parent) = dest.parent() {
            create_private_dir_all(parent)?;
        }
        let _ = fs::remove_file(dest);
        // Pre-create with 0600 so curl writes into a private file.
        drop(
            create_private_file(dest)
                .map_err(|err| UpdateError::Io(format!("failed creating temp file: {err}")))?,
        );

        let mut cmd = Command::new(&self.curl_bin);
        cmd.args(&args)
            .stdin(Stdio::null())
            .stdout(Stdio::piped())
            .stderr(Stdio::piped());

        let mut child = match cmd.spawn() {
            Ok(c) => c,
            Err(err) => {
                let _ = fs::remove_file(dest);
                return Err(UpdateError::Network(format!(
                    "failed to launch system curl: {err}"
                )));
            }
        };

        let stdout_handle = child.stdout.take().map(|stdout| {
            thread::spawn(move || read_bounded(stdout, MAX_CURL_WRITEOUT_BYTES).unwrap_or_default())
        });
        let stderr_handle = child.stderr.take().map(|stderr| {
            thread::spawn(move || {
                read_bounded(stderr, MAX_SUBPROCESS_STDERR_BYTES).unwrap_or_default()
            })
        });

        let mut aborted: Option<UpdateError> = None;
        let status = loop {
            if cancel.is_some_and(|flag| flag.load(AtomicOrdering::Relaxed)) {
                let _ = child.kill();
                aborted = Some(UpdateError::Cancelled);
                break child.wait();
            }
            if let Ok(meta) = fs::symlink_metadata(dest) {
                let len = meta.len();
                if len > max_bytes {
                    let _ = child.kill();
                    aborted = Some(UpdateError::SizeExceeded { limit: max_bytes });
                    break child.wait();
                }
                if let Some(cb) = progress {
                    cb(len, None);
                }
            }
            match child.try_wait() {
                Ok(Some(status)) => break Ok(status),
                Ok(None) => thread::sleep(Duration::from_millis(80)),
                Err(err) => {
                    let _ = child.kill();
                    aborted = Some(UpdateError::Network(format!("curl process failed: {err}")));
                    break child.wait();
                }
            }
        };

        let (stdout_bytes, _) = stdout_handle
            .and_then(|h| h.join().ok())
            .unwrap_or_default();
        let (stderr_bytes, _) = stderr_handle
            .and_then(|h| h.join().ok())
            .unwrap_or_default();

        if let Some(err) = aborted {
            let _ = fs::remove_file(dest);
            return Err(err);
        }

        let status = match status {
            Ok(s) => s,
            Err(err) => {
                let _ = fs::remove_file(dest);
                return Err(UpdateError::Network(format!(
                    "failed waiting for curl: {err}"
                )));
            }
        };

        if !status.success() {
            let _ = fs::remove_file(dest);
            let stderr_text = sanitize_error_message(String::from_utf8_lossy(&stderr_bytes).trim());
            return Err(map_curl_exit_error(status.code(), &stderr_text, max_bytes));
        }

        let effective_url = String::from_utf8_lossy(&stdout_bytes).trim().to_string();
        if !effective_url.is_empty() && validate_https_url_strict(&effective_url).is_err() {
            let _ = fs::remove_file(dest);
            return Err(UpdateError::InsecureRedirect(redact_url_for_display(
                &effective_url,
            )));
        }

        let meta = fs::symlink_metadata(dest).map_err(|err| {
            let _ = fs::remove_file(dest);
            UpdateError::Io(format!("failed reading downloaded file metadata: {err}"))
        })?;
        if meta.file_type().is_symlink() || !meta.file_type().is_file() {
            let _ = fs::remove_file(dest);
            return Err(UpdateError::Io(
                "downloaded target is not a regular file".to_string(),
            ));
        }
        let actual_len = meta.len();
        if actual_len > max_bytes {
            let _ = fs::remove_file(dest);
            return Err(UpdateError::SizeExceeded { limit: max_bytes });
        }
        if let Some(cb) = progress {
            cb(actual_len, Some(actual_len));
        }
        Ok(actual_len)
    }
}

fn map_curl_exit_error(code: Option<i32>, stderr_redacted: &str, max_bytes: u64) -> UpdateError {
    match code {
        Some(1) => {
            if stderr_redacted.to_ascii_lowercase().contains("protocol") {
                UpdateError::InsecureRedirect("redirect to non-HTTPS protocol rejected".to_string())
            } else {
                UpdateError::Network(stderr_redacted.to_string())
            }
        }
        Some(22) => UpdateError::HttpStatus {
            status: extract_http_status(stderr_redacted).unwrap_or(0),
            message: if stderr_redacted.is_empty() {
                "server returned an error status".to_string()
            } else {
                stderr_redacted.to_string()
            },
        },
        Some(63) => UpdateError::SizeExceeded { limit: max_bytes },
        Some(35 | 51 | 58 | 60) => UpdateError::Network(if stderr_redacted.is_empty() {
            "TLS certificate or handshake verification failed".to_string()
        } else {
            stderr_redacted.to_string()
        }),
        _ => UpdateError::Network(if stderr_redacted.is_empty() {
            format!("curl exited with code {}", code.unwrap_or(-1))
        } else {
            stderr_redacted.to_string()
        }),
    }
}

fn extract_http_status(stderr: &str) -> Option<u16> {
    let lower = stderr.to_ascii_lowercase();
    let idx = lower.find("error:")?;
    let tail = stderr[idx + 6..].trim_start();
    let digits: String = tail.chars().take_while(|c| c.is_ascii_digit()).collect();
    if digits.len() == 3 {
        digits.parse::<u16>().ok()
    } else {
        None
    }
}

struct TempFileGuard {
    path: PathBuf,
}

impl Drop for TempFileGuard {
    fn drop(&mut self) {
        let _ = fs::remove_file(&self.path);
    }
}

impl UpdateHttpTransport for CurlHttpTransport {
    fn get_bytes(&self, url: &str, max_bytes: u64) -> Result<Vec<u8>, UpdateError> {
        let tmp_dir = mumbo_cache_dir().join("updates").join("tmp");
        create_private_dir_all(&tmp_dir)?;
        let tmp_path = tmp_dir.join(format!(
            "manifest-{}-{}.json",
            std::process::id(),
            TEMP_SEQ.fetch_add(1, AtomicOrdering::Relaxed)
        ));
        let _guard = TempFileGuard {
            path: tmp_path.clone(),
        };
        self.run_download(
            url,
            &tmp_path,
            max_bytes,
            self.manifest_timeout_secs,
            None,
            None,
        )?;
        let bytes = fs::read(&tmp_path)
            .map_err(|err| UpdateError::Io(format!("failed reading manifest temp file: {err}")))?;
        if bytes.len() as u64 > max_bytes {
            return Err(UpdateError::SizeExceeded { limit: max_bytes });
        }
        Ok(bytes)
    }

    fn download_to_file(
        &self,
        url: &str,
        dest: &Path,
        max_bytes: u64,
        progress: Option<&ProgressCallback<'_>>,
        cancel: Option<&AtomicBool>,
    ) -> Result<u64, UpdateError> {
        self.run_download(
            url,
            dest,
            max_bytes,
            self.download_timeout_secs,
            progress,
            cancel,
        )
    }
}

// ============================================================================
// Update Checking & Evaluation
// ============================================================================

/// Outcome returned from [`check_for_updates`].
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct UpdateCheckOutcomeReport {
    pub manifest: UpdateManifest,
    pub evaluation: UpdateCheckResult,
    pub is_mandatory: bool,
    pub skipped_by_user: bool,
}

/// Fetches, parses, validates, and evaluates the update manifest for `settings`.
pub fn check_for_updates(
    transport: &dyn UpdateHttpTransport,
    settings: &UpdateSettings,
    current_version: &str,
    manual: bool,
) -> Result<UpdateCheckOutcomeReport, UpdateError> {
    let manifest_url =
        resolve_channel_manifest_url(settings.channel, settings.custom_mirror_url.as_deref())?;
    let bytes = transport.get_bytes(&manifest_url, MAX_MANIFEST_BYTES)?;
    if bytes.len() as u64 > MAX_MANIFEST_BYTES {
        return Err(UpdateError::SizeExceeded {
            limit: MAX_MANIFEST_BYTES,
        });
    }
    let raw = std::str::from_utf8(&bytes)
        .map_err(|_| UpdateError::Manifest(UpdateManifestError::InvalidJson("non-UTF-8 JSON")))?;
    let manifest = parse_and_validate_update_manifest_json(raw).map_err(UpdateError::from)?;
    evaluate_manifest_for_client(manifest, current_version, settings, manual)
}

/// Evaluates an already-parsed manifest against `current_version` and `settings`.
pub fn evaluate_manifest_for_client(
    manifest: UpdateManifest,
    current_version: &str,
    settings: &UpdateSettings,
    manual: bool,
) -> Result<UpdateCheckOutcomeReport, UpdateError> {
    // Allow custom manifest override even if channel differs? Keep strict match
    // against requested channel per `mumbo_core::update::evaluate_update`.
    let evaluation = evaluate_update(
        &manifest,
        current_version,
        settings.channel,
        UpdatePlatform::Linux,
        current_update_arch(),
    )
    .map_err(UpdateError::from)?;

    let is_mandatory = evaluation.below_min_supported;
    let skipped_by_user = !manual
        && !is_mandatory
        && evaluation.outcome == UpdateCheckOutcome::UpdateAvailable
        && settings.skipped_version.as_deref() == Some(manifest.version.as_str());

    Ok(UpdateCheckOutcomeReport {
        manifest,
        evaluation,
        is_mandatory,
        skipped_by_user,
    })
}

/// Convenience helper: formats a SemVer transition `"0.1.0 → 0.2.0"`.
pub fn format_version_transition(current: &str, latest: &str) -> String {
    format!("{current} → {latest}")
}

/// Formats a byte count cleanly (`"14.2 MiB"`, `"840 KiB"`, `"512 B"`).
pub fn format_bytes_human(bytes: u64) -> String {
    const KIB: f64 = 1024.0;
    const MIB: f64 = 1024.0 * 1024.0;
    const GIB: f64 = 1024.0 * 1024.0 * 1024.0;
    let b = bytes as f64;
    if b >= GIB {
        format!("{:.2} GiB", b / GIB)
    } else if b >= MIB {
        format!("{:.1} MiB", b / MIB)
    } else if b >= KIB {
        format!("{:.0} KiB", b / KIB)
    } else {
        format!("{bytes} B")
    }
}

/// Returns `true` if `latest` is strictly newer than `current` under SemVer 2.0.0.
pub fn is_newer_version(current: &str, latest: &str) -> bool {
    compare_semver(latest, current).is_ok_and(|ord| ord == Ordering::Greater)
}

// ============================================================================
// Download, SHA-256 Verification & Tar-Slip-Safe Extraction
// ============================================================================

/// Downloads `artifact` into `staging_dir` trying primary + mirror URLs and
/// strictly verifies byte size and 64-hex lowercase SHA-256 via `mumbo-core`.
///
/// Any failed, cancelled, oversized, mismatched, or missing-digest attempt
/// deletes the staged archive immediately.
pub fn stage_and_verify_artifact(
    transport: &dyn UpdateHttpTransport,
    artifact: &UpdateArtifact,
    staging_dir: &Path,
    progress: Option<&ProgressCallback<'_>>,
    cancel: Option<&AtomicBool>,
) -> Result<PathBuf, UpdateError> {
    if artifact.install_mode != UpdateInstallMode::InAppReplace {
        return Err(UpdateError::UnsupportedInstallMode(
            "artifact install_mode is not in_app_replace".to_string(),
        ));
    }
    if artifact.format != UpdateFormat::TarGz {
        return Err(UpdateError::UnsupportedInstallMode(
            "Linux updater only supports tar_gz archives".to_string(),
        ));
    }
    let filename = artifact.filename.as_deref().ok_or({
        UpdateError::Manifest(UpdateManifestError::InvalidFilename(
            "artifact is missing filename",
        ))
    })?;
    if !is_valid_update_filename(filename) {
        return Err(UpdateError::Manifest(UpdateManifestError::InvalidFilename(
            "artifact filename is not path-traversal-safe",
        )));
    }
    let expected_sha256 = artifact.sha256.as_deref().ok_or({
        UpdateError::Manifest(UpdateManifestError::InvalidChecksum(
            "artifact is missing required sha256 digest",
        ))
    })?;
    let expected_size = artifact.size_bytes.ok_or({
        UpdateError::Manifest(UpdateManifestError::InvalidSize(
            "artifact is missing required size_bytes",
        ))
    })?;
    if expected_size == 0 || expected_size > MAX_UPDATE_ARTIFACT_BYTES {
        return Err(UpdateError::Manifest(UpdateManifestError::InvalidSize(
            "artifact size_bytes out of bounds",
        )));
    }

    let candidates = artifact_candidate_urls(artifact)?;
    create_private_dir_all(staging_dir)?;
    let archive_path = staging_dir.join(filename);
    let _ = fs::remove_file(&archive_path);

    let mut last_err = UpdateError::Network("no HTTPS candidate URLs available".to_string());
    for url in candidates {
        if cancel.is_some_and(|flag| flag.load(AtomicOrdering::Relaxed)) {
            let _ = fs::remove_file(&archive_path);
            return Err(UpdateError::Cancelled);
        }

        let wrapped_progress;
        let progress_ref: Option<&ProgressCallback<'_>> = match progress {
            Some(cb) => {
                wrapped_progress = move |received: u64, total: Option<u64>| {
                    cb(received, total.or(Some(expected_size)));
                };
                Some(&wrapped_progress)
            }
            None => None,
        };

        let actual_size = match transport.download_to_file(
            &url,
            &archive_path,
            expected_size,
            progress_ref,
            cancel,
        ) {
            Ok(n) => n,
            Err(UpdateError::Cancelled) => {
                let _ = fs::remove_file(&archive_path);
                return Err(UpdateError::Cancelled);
            }
            Err(err) => {
                let _ = fs::remove_file(&archive_path);
                last_err = err;
                continue;
            }
        };

        if actual_size != expected_size {
            let _ = fs::remove_file(&archive_path);
            last_err = UpdateError::SizeMismatch {
                expected: expected_size,
                actual: actual_size,
            };
            continue;
        }

        if let Err(err) = verify_artifact_file(&archive_path, expected_size, expected_sha256) {
            let _ = fs::remove_file(&archive_path);
            last_err = UpdateError::from(err);
            continue;
        }

        #[cfg(unix)]
        {
            let _ = fs::set_permissions(&archive_path, fs::Permissions::from_mode(0o600));
        }
        return Ok(archive_path);
    }

    let _ = fs::remove_file(&archive_path);
    Err(last_err)
}

/// Validates a single relative archive member path against tar-slip attacks.
pub fn validate_tar_member_path(raw: &str) -> Result<PathBuf, UpdateError> {
    if raw.is_empty() {
        return Err(UpdateError::ArchiveUnsafe("empty member path".to_string()));
    }
    if raw.contains('\0') || raw.chars().any(char::is_control) {
        return Err(UpdateError::ArchiveUnsafe(
            "member path contains control characters".to_string(),
        ));
    }
    if raw.contains('\\') {
        return Err(UpdateError::ArchiveUnsafe(
            "member path contains backslash".to_string(),
        ));
    }
    if raw.starts_with('/') || raw.starts_with('~') {
        return Err(UpdateError::ArchiveUnsafe(format!(
            "absolute member path rejected: {raw}"
        )));
    }
    let trimmed = raw.trim_end_matches('/');
    if trimmed.is_empty() {
        return Err(UpdateError::ArchiveUnsafe(
            "root directory member path rejected".to_string(),
        ));
    }
    let mut normalized = PathBuf::new();
    for comp in trimmed.split('/') {
        match comp {
            "" | "." => {}
            ".." => {
                return Err(UpdateError::ArchiveUnsafe(format!(
                    "path traversal component rejected: {raw}"
                )));
            }
            segment => normalized.push(segment),
        }
    }
    if normalized.as_os_str().is_empty() {
        return Ok(PathBuf::from("."));
    }
    Ok(normalized)
}

/// Validates a symlink target so it cannot escape the extraction root.
pub fn validate_symlink_target(link_path: &Path, target: &str) -> Result<(), UpdateError> {
    if target.is_empty() || target.contains('\0') || target.chars().any(char::is_control) {
        return Err(UpdateError::ArchiveUnsafe(
            "empty or control-char symlink target".to_string(),
        ));
    }
    if target.starts_with('/') || target.starts_with('~') || target.contains('\\') {
        return Err(UpdateError::ArchiveUnsafe(format!(
            "absolute or backslash symlink target rejected: {target}"
        )));
    }
    let mut depth_parts: Vec<String> = Vec::new();
    if let Some(parent) = link_path.parent() {
        for c in parent.components() {
            if let Component::Normal(seg) = c {
                depth_parts.push(seg.to_string_lossy().into_owned());
            }
        }
    }
    for seg in target.split('/') {
        match seg {
            "" | "." => {}
            ".." => {
                if depth_parts.pop().is_none() {
                    return Err(UpdateError::ArchiveUnsafe(format!(
                        "escaping symlink target rejected: {target}"
                    )));
                }
            }
            other => depth_parts.push(other.to_string()),
        }
    }
    Ok(())
}

/// Validates the output of `tar -tzvf` (GNU tar or BSD tar with `LC_ALL=C`).
///
/// Rejects:
/// - device nodes (`b`, `c`), FIFOs (`p`), sockets (`s`)
/// - hardlinks (`h`)
/// - absolute paths, `..` components, backslashes, control chars
/// - symlinks (`l`) whose target escapes the extraction root
pub fn validate_tar_listing_verbose(output: &str) -> Result<usize, UpdateError> {
    let mut count = 0usize;
    for raw_line in output.lines() {
        let line = raw_line.trim_end_matches('\r');
        if line.trim().is_empty() {
            continue;
        }
        let type_char = line
            .chars()
            .next()
            .ok_or_else(|| UpdateError::ArchiveUnsafe("malformed tar listing line".to_string()))?;
        match type_char {
            '-' | 'd' => {
                let entry_path = extract_verbose_tar_path(line)?;
                let _ = validate_tar_member_path(entry_path)?;
            }
            'l' => {
                let entry_and_target = extract_verbose_tar_path(line)?;
                let (src, target) = entry_and_target.split_once(" -> ").ok_or_else(|| {
                    UpdateError::ArchiveUnsafe("malformed symlink entry in tar listing".to_string())
                })?;
                let normalized_src = validate_tar_member_path(src)?;
                validate_symlink_target(&normalized_src, target)?;
            }
            'h' => {
                return Err(UpdateError::ArchiveUnsafe(
                    "hardlink entry rejected in update archive".to_string(),
                ));
            }
            'b' | 'c' | 'p' | 's' => {
                return Err(UpdateError::ArchiveUnsafe(format!(
                    "special device/FIFO/socket entry ('{type_char}') rejected"
                )));
            }
            other => {
                return Err(UpdateError::ArchiveUnsafe(format!(
                    "unsupported tar member type '{other}'"
                )));
            }
        }
        count += 1;
    }
    if count == 0 {
        return Err(UpdateError::ArchiveUnsafe(
            "update archive is empty".to_string(),
        ));
    }
    Ok(count)
}

/// Extracts the member path portion from a `LC_ALL=C tar -tzvf` line.
///
/// Supports both:
/// - GNU tar: `-rwxr-xr-x user/group 12345 2026-12-27 05:00 mumbo-linux-x64/mumbo-linux`
/// - BSD tar: `-rwxr-xr-x  0 user group 12345 Dec 27 05:00 mumbo-linux-x64/mumbo-linux`
fn extract_verbose_tar_path(line: &str) -> Result<&str, UpdateError> {
    // GNU tar ISO date column pattern: `YYYY-MM-DD HH:MM <path>`
    let bytes = line.as_bytes();
    for i in 0..bytes.len().saturating_sub(17) {
        if bytes[i].is_ascii_digit()
            && bytes[i + 1].is_ascii_digit()
            && bytes[i + 2].is_ascii_digit()
            && bytes[i + 3].is_ascii_digit()
            && bytes[i + 4] == b'-'
            && bytes[i + 5].is_ascii_digit()
            && bytes[i + 6].is_ascii_digit()
            && bytes[i + 7] == b'-'
            && bytes[i + 8].is_ascii_digit()
            && bytes[i + 9].is_ascii_digit()
            && bytes[i + 10] == b' '
            && bytes[i + 11].is_ascii_digit()
            && bytes[i + 12].is_ascii_digit()
            && bytes[i + 13] == b':'
            && bytes[i + 14].is_ascii_digit()
            && bytes[i + 15].is_ascii_digit()
            && bytes[i + 16] == b' '
        {
            return Ok(&line[i + 17..]);
        }
    }

    // BSD tar format fallback: `Mon DD HH:MM <path>` or `Mon DD  YYYY <path>`
    let mut col = 0usize;
    let mut after_size_idx = 0usize;
    let mut search_from = 0usize;
    for tok in line.split_whitespace() {
        let pos = line[search_from..].find(tok).unwrap_or(0) + search_from;
        search_from = pos + tok.len();
        col += 1;
        // BSD tar: perms(1) links(2) owner(3) group(4) size(5) month(6) day(7) time/year(8) path(9+)
        if col == 8 {
            after_size_idx = search_from;
            break;
        }
    }
    if after_size_idx > 0 && after_size_idx < line.len() {
        let rest = line[after_size_idx..].trim_start();
        if !rest.is_empty() {
            return Ok(rest);
        }
    }

    Err(UpdateError::ArchiveUnsafe(
        "could not parse tar verbose listing line".to_string(),
    ))
}

/// Validates plain `tar -tzf` member listing paths (one path per line).
pub fn validate_tar_listing_paths(output: &str) -> Result<usize, UpdateError> {
    let mut count = 0usize;
    for raw_line in output.lines() {
        let line = raw_line.trim_end_matches('\r');
        if line.is_empty() {
            continue;
        }
        let _ = validate_tar_member_path(line)?;
        count += 1;
    }
    if count == 0 {
        return Err(UpdateError::ArchiveUnsafe(
            "update archive is empty".to_string(),
        ));
    }
    Ok(count)
}

/// Safely inspects and extracts `archive_path` into `extract_dir` using system
/// `tar`, then validates the required bundle files (`mumbo-linux`,
/// `libmumbo_core.so`, `libmumbo_voice.so`).
///
/// Returns the resolved payload root directory (e.g.
/// `extract_dir/mumbo-linux-x64` or `extract_dir`).
pub fn extract_and_validate_tarball(
    archive_path: &Path,
    extract_dir: &Path,
) -> Result<PathBuf, UpdateError> {
    // 1. Validate plain member list (`tar -tzf`)
    let mut list_cmd = Command::new("tar");
    list_cmd.env("LC_ALL", "C").arg("-tzf").arg(archive_path);
    let list_out = run_command_draining_pipes(
        &mut list_cmd,
        MAX_SUBPROCESS_STDOUT_BYTES,
        MAX_SUBPROCESS_STDERR_BYTES,
    )?;
    if !list_out.status.success() {
        return Err(UpdateError::ArchiveUnsafe(
            "failed to list update archive entries".to_string(),
        ));
    }
    if list_out.stdout_truncated {
        return Err(UpdateError::ArchiveUnsafe(
            "archive listing exceeded safety cap".to_string(),
        ));
    }
    let list_text = String::from_utf8_lossy(&list_out.stdout);
    validate_tar_listing_paths(&list_text)?;

    // 2. Validate verbose member list (`tar -tzvf`) for types & symlink targets
    let mut verbose_cmd = Command::new("tar");
    verbose_cmd
        .env("LC_ALL", "C")
        .arg("-tzvf")
        .arg(archive_path);
    let verbose_out = run_command_draining_pipes(
        &mut verbose_cmd,
        MAX_SUBPROCESS_STDOUT_BYTES,
        MAX_SUBPROCESS_STDERR_BYTES,
    )?;
    if !verbose_out.status.success() {
        return Err(UpdateError::ArchiveUnsafe(
            "failed to inspect update archive metadata".to_string(),
        ));
    }
    if verbose_out.stdout_truncated {
        return Err(UpdateError::ArchiveUnsafe(
            "archive verbose listing exceeded safety cap".to_string(),
        ));
    }
    let verbose_text = String::from_utf8_lossy(&verbose_out.stdout);
    validate_tar_listing_verbose(&verbose_text)?;

    // 3. Extract into a clean private directory
    if extract_dir.exists() {
        let _ = fs::remove_dir_all(extract_dir);
    }
    create_private_dir_all(extract_dir)?;

    let mut extract_cmd = Command::new("tar");
    extract_cmd
        .env("LC_ALL", "C")
        .arg("-xzf")
        .arg(archive_path)
        .arg("-C")
        .arg(extract_dir)
        .arg("--no-same-owner");
    let extract_out = run_command_draining_pipes(
        &mut extract_cmd,
        MAX_SUBPROCESS_STDOUT_BYTES,
        MAX_SUBPROCESS_STDERR_BYTES,
    )?;
    if !extract_out.status.success() {
        let _ = fs::remove_dir_all(extract_dir);
        let stderr = sanitize_error_message(String::from_utf8_lossy(&extract_out.stderr).trim());
        return Err(UpdateError::ArchiveUnsafe(format!(
            "tar extraction failed: {stderr}"
        )));
    }

    // 4. Verify extracted tree has no escaping symlinks or special nodes
    let canonical_root = fs::canonicalize(extract_dir)
        .map_err(|err| UpdateError::Io(format!("failed to canonicalize extract dir: {err}")))?;
    verify_extracted_tree_safe(&canonical_root, &canonical_root)?;

    // 5. Locate bundle payload root and verify required files
    validate_extracted_bundle(&canonical_root)
}

fn verify_extracted_tree_safe(root: &Path, dir: &Path) -> Result<(), UpdateError> {
    let entries = fs::read_dir(dir)
        .map_err(|err| UpdateError::Io(format!("failed reading extracted directory: {err}")))?;
    for entry in entries {
        let entry = entry
            .map_err(|err| UpdateError::Io(format!("failed reading extracted entry: {err}")))?;
        let path = entry.path();
        let meta = fs::symlink_metadata(&path)
            .map_err(|err| UpdateError::Io(format!("failed stating extracted entry: {err}")))?;
        let ft = meta.file_type();
        if ft.is_symlink() {
            let resolved = fs::canonicalize(&path).map_err(|_| {
                UpdateError::ArchiveUnsafe("dangling symlink in extracted archive".to_string())
            })?;
            if !resolved.starts_with(root) {
                return Err(UpdateError::ArchiveUnsafe(
                    "extracted symlink escapes staging directory".to_string(),
                ));
            }
        } else if ft.is_dir() {
            verify_extracted_tree_safe(root, &path)?;
        } else if !ft.is_file() {
            return Err(UpdateError::ArchiveUnsafe(
                "non-regular file found in extracted archive".to_string(),
            ));
        }
    }
    Ok(())
}

/// Verifies `mumbo-linux` and required companion `.so` files inside `extract_root`
/// (either directly or inside the single top-level `mumbo-linux-*` folder).
pub fn validate_extracted_bundle(extract_root: &Path) -> Result<PathBuf, UpdateError> {
    let payload_dir = if extract_root.join(REQUIRED_MAIN_BINARY).exists() {
        extract_root.to_path_buf()
    } else {
        let mut candidate = None;
        if let Ok(entries) = fs::read_dir(extract_root) {
            for entry in entries.flatten() {
                let p = entry.path();
                if p.is_dir() && p.join(REQUIRED_MAIN_BINARY).exists() {
                    candidate = Some(p);
                    break;
                }
            }
        }
        candidate
            .ok_or_else(|| UpdateError::ArchiveMissingFile(REQUIRED_MAIN_BINARY.to_string()))?
    };

    let main_bin = payload_dir.join(REQUIRED_MAIN_BINARY);
    let main_meta = fs::symlink_metadata(&main_bin)
        .map_err(|_| UpdateError::ArchiveMissingFile(REQUIRED_MAIN_BINARY.to_string()))?;
    if !main_meta.file_type().is_file() || main_meta.len() == 0 {
        return Err(UpdateError::ArchiveMissingFile(
            REQUIRED_MAIN_BINARY.to_string(),
        ));
    }
    #[cfg(unix)]
    {
        let mut perms = main_meta.permissions();
        if perms.mode() & 0o111 == 0 {
            perms.set_mode(perms.mode() | 0o755);
            let _ = fs::set_permissions(&main_bin, perms);
        }
    }

    for lib_name in REQUIRED_COMPANION_LIBS {
        let lib_path = payload_dir.join(lib_name);
        let meta = fs::symlink_metadata(&lib_path)
            .map_err(|_| UpdateError::ArchiveMissingFile((*lib_name).to_string()))?;
        if meta.file_type().is_symlink() {
            let resolved = fs::canonicalize(&lib_path)
                .map_err(|_| UpdateError::ArchiveMissingFile((*lib_name).to_string()))?;
            if !resolved.starts_with(&payload_dir) || !resolved.is_file() {
                return Err(UpdateError::ArchiveUnsafe(format!(
                    "companion library {lib_name} symlink escapes bundle"
                )));
            }
        } else if !meta.file_type().is_file() || meta.len() == 0 {
            return Err(UpdateError::ArchiveMissingFile((*lib_name).to_string()));
        }
    }

    Ok(payload_dir)
}

// ============================================================================
// Download-Folder Fallback (ReadOnlySystem / Flatpak / PackageManaged)
// ============================================================================

/// Copies an already SHA-256 verified archive into `downloads_dir` atomically
/// (never touches system directories or requests privilege escalation).
pub fn copy_verified_archive_to_downloads(
    verified_archive: &Path,
    filename: &str,
    downloads_dir: &Path,
) -> Result<PathBuf, UpdateError> {
    if !is_valid_update_filename(filename) {
        return Err(UpdateError::Manifest(UpdateManifestError::InvalidFilename(
            "invalid archive filename",
        )));
    }
    fs::create_dir_all(downloads_dir)
        .map_err(|err| UpdateError::Io(format!("failed creating Downloads directory: {err}")))?;
    let dest_path = downloads_dir.join(filename);
    let tmp_path = downloads_dir.join(format!(
        ".{filename}.{}.{}.tmp",
        std::process::id(),
        TEMP_SEQ.fetch_add(1, AtomicOrdering::Relaxed)
    ));
    let copy_res = (|| -> io::Result<()> {
        fs::copy(verified_archive, &tmp_path)?;
        let f = OpenOptions::new().read(true).open(&tmp_path)?;
        f.sync_all()?;
        drop(f);
        fs::rename(&tmp_path, &dest_path)?;
        Ok(())
    })();
    if let Err(err) = copy_res {
        let _ = fs::remove_file(&tmp_path);
        return Err(UpdateError::Io(format!(
            "failed copying verified archive to Downloads: {err}"
        )));
    }
    Ok(dest_path)
}

// ============================================================================
// Atomic Portable Swap, Rollback & Detached Relaunch
// ============================================================================

/// Single file replacement operation inside a [`PortableSwapPlan`].
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct SwapEntry {
    pub name: String,
    pub source: PathBuf,
    pub destination: PathBuf,
    pub backup: PathBuf,
    pub existed_before: bool,
}

/// Complete, testable plan for atomically swapping a `WritablePortable` install.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct PortableSwapPlan {
    pub install_dir: PathBuf,
    pub backup_dir: PathBuf,
    pub entries: Vec<SwapEntry>,
}

/// Builds a [`PortableSwapPlan`] from a validated `payload_dir`.
///
/// Strictly refuses to swap into non-writable or system install directories,
/// and never touches `$XDG_CONFIG_HOME/mumbo` or `$XDG_DATA_HOME/mumbo`.
pub fn plan_portable_swap(
    install_dir: &Path,
    payload_dir: &Path,
    backup_dir: &Path,
    mode: &InstallMode,
) -> Result<PortableSwapPlan, UpdateError> {
    if !mode.supports_in_app_replace() {
        return Err(UpdateError::UnsupportedInstallMode(format!(
            "cannot replace binaries for install mode {:?}",
            mode
        )));
    }
    if is_system_install_prefix(install_dir) || is_nix_or_snap_path(install_dir) {
        return Err(UpdateError::UnsupportedInstallMode(
            "refusing to overwrite a system-managed directory".to_string(),
        ));
    }
    if !probe_dir_writable(install_dir) {
        return Err(UpdateError::UnsupportedInstallMode(
            "install directory is not writable".to_string(),
        ));
    }

    let mut entries = Vec::new();
    let dir_entries = fs::read_dir(payload_dir)
        .map_err(|err| UpdateError::Io(format!("failed reading payload dir: {err}")))?;
    for entry in dir_entries {
        let entry =
            entry.map_err(|err| UpdateError::Io(format!("failed reading payload entry: {err}")))?;
        let name_os = entry.file_name();
        let name = name_os.to_string_lossy().into_owned();
        if !is_valid_update_filename(&name) {
            continue;
        }
        let source = entry.path();
        let meta = fs::symlink_metadata(&source)
            .map_err(|err| UpdateError::Io(format!("failed stating payload file: {err}")))?;
        if !meta.file_type().is_file() {
            continue;
        }
        let destination = install_dir.join(&name);
        let backup = backup_dir.join(&name);
        let existed_before = fs::symlink_metadata(&destination).is_ok();
        entries.push(SwapEntry {
            name,
            source,
            destination,
            backup,
            existed_before,
        });
    }

    // Ensure required binary and shared libraries are present in the plan.
    if !entries.iter().any(|e| e.name == REQUIRED_MAIN_BINARY) {
        return Err(UpdateError::ArchiveMissingFile(
            REQUIRED_MAIN_BINARY.to_string(),
        ));
    }
    for req_lib in REQUIRED_COMPANION_LIBS {
        if !entries.iter().any(|e| e.name == *req_lib) {
            return Err(UpdateError::ArchiveMissingFile((*req_lib).to_string()));
        }
    }

    // Sort deterministically (companion libs first, main binary last).
    entries.sort_by(|a, b| {
        let a_main = a.name == REQUIRED_MAIN_BINARY;
        let b_main = b.name == REQUIRED_MAIN_BINARY;
        a_main.cmp(&b_main).then_with(|| a.name.cmp(&b.name))
    });

    Ok(PortableSwapPlan {
        install_dir: install_dir.to_path_buf(),
        backup_dir: backup_dir.to_path_buf(),
        entries,
    })
}

/// Executes `plan` with same-directory atomic temp staging, full backup, and
/// automatic rollback if any file replacement fails.
pub fn apply_portable_swap(plan: &PortableSwapPlan) -> Result<(), UpdateError> {
    if plan.backup_dir.exists() {
        let _ = fs::remove_dir_all(&plan.backup_dir);
    }
    create_private_dir_all(&plan.backup_dir)?;

    // 1. Back up all existing targets before modifying `install_dir`.
    for entry in &plan.entries {
        if entry.existed_before {
            fs::copy(&entry.destination, &entry.backup).map_err(|err| {
                UpdateError::Io(format!("failed backing up {}: {err}", entry.name))
            })?;
        }
    }

    // 2. Stage copies directly inside `install_dir` for same-filesystem atomic rename.
    let mut staged_paths: Vec<PathBuf> = Vec::with_capacity(plan.entries.len());
    let stage_suffix = format!(
        ".mumbo-new.{}.{}",
        std::process::id(),
        TEMP_SEQ.fetch_add(1, AtomicOrdering::Relaxed)
    );
    for entry in &plan.entries {
        let staged = plan
            .install_dir
            .join(format!("{}{}", entry.name, stage_suffix));
        if let Err(err) = fs::copy(&entry.source, &staged).and_then(|_| {
            #[cfg(unix)]
            {
                let src_mode = fs::metadata(&entry.source)?.permissions().mode();
                fs::set_permissions(&staged, fs::Permissions::from_mode(src_mode))?;
            }
            let f = OpenOptions::new().read(true).open(&staged)?;
            f.sync_all()
        }) {
            let _ = fs::remove_file(&staged);
            for p in &staged_paths {
                let _ = fs::remove_file(p);
            }
            return Err(UpdateError::Io(format!(
                "failed staging {} on target filesystem: {err}",
                entry.name
            )));
        }
        staged_paths.push(staged);
    }

    // 3. Rename staged files into place; roll back cleanly on any failure.
    for (idx, entry) in plan.entries.iter().enumerate() {
        if let Err(err) = fs::rename(&staged_paths[idx], &entry.destination) {
            // Clean remaining staged temp files.
            for p in &staged_paths[idx..] {
                let _ = fs::remove_file(p);
            }
            // Roll back already-swapped files.
            rollback_swapped_entries(&plan.entries[..idx]);
            return Err(UpdateError::Io(format!(
                "failed replacing {} (rolled back cleanly): {err}",
                entry.name
            )));
        }
    }

    // 4. Verify swapped targets exist and are non-empty; roll back if corrupt.
    for entry in &plan.entries {
        let ok = fs::metadata(&entry.destination).is_ok_and(|m| m.is_file() && m.len() > 0);
        if !ok {
            rollback_swapped_entries(&plan.entries);
            return Err(UpdateError::Io(format!(
                "post-swap verification failed for {} (rolled back)",
                entry.name
            )));
        }
    }

    Ok(())
}

/// Restores backed-up files and removes newly created entries on swap failure.
pub fn rollback_swapped_entries(entries: &[SwapEntry]) {
    for entry in entries.iter().rev() {
        if entry.existed_before {
            if entry.backup.exists() {
                let _ = fs::copy(&entry.backup, &entry.destination);
            }
        } else {
            let _ = fs::remove_file(&entry.destination);
        }
    }
}

/// Launches a detached POSIX helper that waits for `old_pid` to exit and then
/// executes `exe_path`. Uses positional arguments `$1` / `$2` with zero shell
/// interpolation.
pub fn spawn_detached_relaunch(exe_path: &Path, old_pid: u32) -> Result<(), UpdateError> {
    if !exe_path.is_file() {
        return Err(UpdateError::Io(
            "relaunch executable path does not exist".to_string(),
        ));
    }
    let exe_str = exe_path
        .to_str()
        .ok_or_else(|| UpdateError::Io("relaunch executable path is not UTF-8".to_string()))?;
    let script = r#"old_pid="$1"; exe="$2"; while kill -0 "$old_pid" 2>/dev/null; do sleep 0.2; done; exec "$exe""#;
    Command::new("/bin/sh")
        .arg("-c")
        .arg(script)
        .arg("mumbo-relaunch")
        .arg(old_pid.to_string())
        .arg(exe_str)
        .stdin(Stdio::null())
        .stdout(Stdio::null())
        .stderr(Stdio::null())
        .spawn()
        .map_err(|err| UpdateError::Io(format!("failed spawning relaunch helper: {err}")))?;
    Ok(())
}

// ============================================================================
// High-Level Updater State Machine Snapshot
// ============================================================================

/// Current high-level state rendered by `update_view`.
#[derive(Debug, Clone)]
pub enum UpdateUiState {
    Idle,
    Checking,
    UpToDate {
        current_version: String,
        checked_at_epoch_secs: Option<u64>,
    },
    UpdateAvailable {
        manifest: UpdateManifest,
        artifact: Option<UpdateArtifact>,
        is_mandatory: bool,
        install_mode: InstallMode,
    },
    Downloading {
        manifest: UpdateManifest,
        artifact: UpdateArtifact,
        received_bytes: u64,
        total_bytes: Option<u64>,
    },
    Verifying {
        manifest: UpdateManifest,
    },
    ReadyToInstall {
        manifest: UpdateManifest,
        archive_path: PathBuf,
        payload_dir: PathBuf,
        install_mode: InstallMode,
        deferred_for_voice_call: bool,
    },
    SavedToDownloads {
        manifest: UpdateManifest,
        archive_path: PathBuf,
        downloads_dir: PathBuf,
        install_mode: InstallMode,
    },
    Installing {
        version: String,
    },
    Failed {
        message: String,
        recoverable_manifest: Option<UpdateManifest>,
    },
}

/// Returns `true` when an automatic background OTA check should execute.
///
/// Gated by `settings.auto_check`, runs immediately when never checked before,
/// and uses `saturating_sub` so backward clock skew never triggers a check storm.
pub fn should_auto_check(
    settings: &UpdateSettings,
    now_epoch_secs: u64,
    interval_secs: u64,
) -> bool {
    if !settings.auto_check {
        return false;
    }
    if interval_secs == 0 {
        return true;
    }
    match settings.last_checked_epoch_secs {
        None => true,
        Some(last_checked) => now_epoch_secs.saturating_sub(last_checked) >= interval_secs,
    }
}

/// Returns `true` when `current_version` is strictly below `manifest.min_supported_version`.
pub fn is_manifest_mandatory(manifest: &UpdateManifest, current_version: &str) -> bool {
    manifest
        .min_supported_version
        .as_deref()
        .is_some_and(|min_v| {
            compare_semver(current_version, min_v).is_ok_and(|o| o == Ordering::Less)
        })
}

/// Persistent banner payload surfaced whenever a mandatory update is active.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct MandatoryUpdateNotice {
    pub version: String,
    pub min_supported_version: Option<String>,
    pub is_voice_active_deferred: bool,
}

/// Returns the active [`MandatoryUpdateNotice`] if `state` holds a mandatory update.
pub fn mandatory_update_notice(
    state: &UpdateUiState,
    current_version: &str,
    voice_active: bool,
) -> Option<MandatoryUpdateNotice> {
    match state {
        UpdateUiState::UpdateAvailable {
            manifest,
            is_mandatory,
            ..
        } if *is_mandatory || is_manifest_mandatory(manifest, current_version) => {
            Some(MandatoryUpdateNotice {
                version: manifest.version.clone(),
                min_supported_version: manifest.min_supported_version.clone(),
                is_voice_active_deferred: voice_active,
            })
        }
        UpdateUiState::Downloading { manifest, .. }
        | UpdateUiState::Verifying { manifest }
        | UpdateUiState::SavedToDownloads { manifest, .. }
            if is_manifest_mandatory(manifest, current_version) =>
        {
            Some(MandatoryUpdateNotice {
                version: manifest.version.clone(),
                min_supported_version: manifest.min_supported_version.clone(),
                is_voice_active_deferred: voice_active,
            })
        }
        UpdateUiState::ReadyToInstall {
            manifest,
            deferred_for_voice_call,
            ..
        } if is_manifest_mandatory(manifest, current_version) => Some(MandatoryUpdateNotice {
            version: manifest.version.clone(),
            min_supported_version: manifest.min_supported_version.clone(),
            is_voice_active_deferred: *deferred_for_voice_call || voice_active,
        }),
        _ => None,
    }
}

/// Returns a redacted single-line summary of `state` safe for diagnostic exports.
pub fn redacted_update_state_summary(state: &UpdateUiState, current_version: &str) -> String {
    match state {
        UpdateUiState::Idle => "idle".to_string(),
        UpdateUiState::Checking => "checking".to_string(),
        UpdateUiState::UpToDate { .. } => "up_to_date".to_string(),
        UpdateUiState::UpdateAvailable {
            manifest,
            is_mandatory,
            ..
        } => {
            if *is_mandatory || is_manifest_mandatory(manifest, current_version) {
                format!("update_available_mandatory({})", manifest.version)
            } else {
                format!("update_available({})", manifest.version)
            }
        }
        UpdateUiState::Downloading { manifest, .. } => {
            format!("downloading({})", manifest.version)
        }
        UpdateUiState::Verifying { manifest } => format!("verifying({})", manifest.version),
        UpdateUiState::ReadyToInstall { manifest, .. } => {
            if is_manifest_mandatory(manifest, current_version) {
                format!("ready_to_install_mandatory({})", manifest.version)
            } else {
                format!("ready_to_install({})", manifest.version)
            }
        }
        UpdateUiState::SavedToDownloads { manifest, .. } => {
            format!("saved_to_downloads({})", manifest.version)
        }
        UpdateUiState::Installing { version } => format!("installing({version})"),
        UpdateUiState::Failed { .. } => "failed(<redacted>)".to_string(),
    }
}

/// Shared cancellation token for active downloads.
#[derive(Debug, Clone, Default)]
pub struct DownloadCancelToken {
    inner: Arc<AtomicBool>,
}

impl DownloadCancelToken {
    pub fn new() -> Self {
        Self {
            inner: Arc::new(AtomicBool::new(false)),
        }
    }

    pub fn cancel(&self) {
        self.inner.store(true, AtomicOrdering::Relaxed);
    }

    pub fn is_cancelled(&self) -> bool {
        self.inner.load(AtomicOrdering::Relaxed)
    }

    pub fn flag(&self) -> &AtomicBool {
        &self.inner
    }
}

/// Formats a relative last-checked timestamp summary (EN / ZH).
pub fn format_last_checked(
    last_checked_epoch_secs: Option<u64>,
    now_secs: u64,
    locale: ReaderLocale,
) -> String {
    let Some(ts) = last_checked_epoch_secs else {
        return match locale {
            ReaderLocale::ZhHans => "从未检查".to_string(),
            ReaderLocale::En => "Never checked".to_string(),
        };
    };
    let delta = now_secs.saturating_sub(ts);
    if delta < 60 {
        return match locale {
            ReaderLocale::ZhHans => "刚刚检查".to_string(),
            ReaderLocale::En => "Just now".to_string(),
        };
    }
    if delta < 3600 {
        let mins = delta / 60;
        return match locale {
            ReaderLocale::ZhHans => format!("{mins} 分钟前检查"),
            ReaderLocale::En => format!("{mins} min ago"),
        };
    }
    if delta < 86_400 {
        let hours = delta / 3600;
        return match locale {
            ReaderLocale::ZhHans => format!("{hours} 小时前检查"),
            ReaderLocale::En => format!("{hours} hr ago"),
        };
    }
    let days = delta / 86_400;
    match locale {
        ReaderLocale::ZhHans => format!("{days} 天前检查"),
        ReaderLocale::En => format!("{days} day(s) ago"),
    }
}

// ============================================================================
// Offline Unit Tests
// ============================================================================

#[cfg(test)]
mod tests {
    use super::*;
    use mumbo_core::model_registry::sha256_hex;
    use std::collections::HashMap;
    use std::sync::Mutex;

    fn make_temp_dir(label: &str) -> PathBuf {
        let dir = std::env::temp_dir().join(format!(
            "mumbo-linux-updater-test-{label}-{}-{}",
            std::process::id(),
            TEMP_SEQ.fetch_add(1, AtomicOrdering::Relaxed)
        ));
        fs::create_dir_all(&dir).expect("create temp dir");
        dir
    }

    fn make_sample_manifest(channel: UpdateChannel, version: &str, bytes: &[u8]) -> UpdateManifest {
        let sha = sha256_hex(bytes);
        UpdateManifest {
            schema_version: UPDATE_MANIFEST_SCHEMA_VERSION,
            channel,
            version: version.to_string(),
            tag: if channel == UpdateChannel::Preview {
                "preview".to_string()
            } else {
                format!("v{version}")
            },
            generated_at: "2026-12-27T05:00:00Z".to_string(),
            min_supported_version: None,
            release_notes_url: Some("https://example.invalid/releases/v0.2.0".to_string()),
            release_notes_markdown: Some("- Fixed bug\n- Improved speed".to_string()),
            artifacts: vec![UpdateArtifact {
                platform: UpdatePlatform::Linux,
                arch: current_update_arch(),
                format: UpdateFormat::TarGz,
                install_mode: UpdateInstallMode::InAppReplace,
                url: "https://example.invalid/mumbo-linux-x64.tar.gz".to_string(),
                mirror_urls: vec![
                    "https://mirror.example.invalid/mumbo-linux-x64.tar.gz".to_string()
                ],
                filename: Some("mumbo-linux-x64.tar.gz".to_string()),
                sha256: Some(sha),
                size_bytes: Some(bytes.len() as u64),
                min_os_version: None,
            }],
        }
    }

    struct MockTransport {
        responses: HashMap<String, Result<Vec<u8>, UpdateError>>,
        requested: Mutex<Vec<String>>,
    }

    impl MockTransport {
        fn new(responses: HashMap<String, Result<Vec<u8>, UpdateError>>) -> Self {
            Self {
                responses,
                requested: Mutex::new(Vec::new()),
            }
        }
    }

    impl UpdateHttpTransport for MockTransport {
        fn get_bytes(&self, url: &str, max_bytes: u64) -> Result<Vec<u8>, UpdateError> {
            validate_https_url_strict(url)?;
            self.requested.lock().unwrap().push(url.to_string());
            let resp = self
                .responses
                .get(url)
                .cloned()
                .unwrap_or_else(|| Err(UpdateError::Network("unexpected URL".to_string())));
            let bytes = resp?;
            if bytes.len() as u64 > max_bytes {
                return Err(UpdateError::SizeExceeded { limit: max_bytes });
            }
            Ok(bytes)
        }
    }

    #[test]
    fn resolves_default_and_custom_https_manifest_urls() {
        assert_eq!(
            resolve_channel_manifest_url(UpdateChannel::Stable, None).unwrap(),
            DEFAULT_STABLE_MANIFEST_URL
        );
        assert_eq!(
            resolve_channel_manifest_url(UpdateChannel::Preview, Some("   ")).unwrap(),
            DEFAULT_PREVIEW_MANIFEST_URL
        );
        assert_eq!(
            resolve_channel_manifest_url(
                UpdateChannel::Stable,
                Some("https://mirror.example.invalid/custom/update-manifest.json")
            )
            .unwrap(),
            "https://mirror.example.invalid/custom/update-manifest.json"
        );
        assert_eq!(
            resolve_channel_manifest_url(
                UpdateChannel::Preview,
                Some("https://mirror.example.invalid/releases/")
            )
            .unwrap(),
            "https://mirror.example.invalid/releases/preview/update-manifest.json"
        );
        assert!(resolve_channel_manifest_url(
            UpdateChannel::Stable,
            Some("http://mirror.example.invalid/update-manifest.json")
        )
        .is_err());
        assert!(resolve_channel_manifest_url(
            UpdateChannel::Stable,
            Some("https://user:pass@mirror.example.invalid/update-manifest.json")
        )
        .is_err());
        assert!(resolve_channel_manifest_url(
            UpdateChannel::Stable,
            Some("https://mirror.example.invalid/has space.json")
        )
        .is_err());
    }

    #[test]
    fn curl_args_enforce_https_no_downgrade_and_no_curlrc() {
        let transport = CurlHttpTransport::default();
        let args = transport
            .build_args(
                "https://example.invalid/mumbo-linux-x64.tar.gz",
                Path::new("/tmp/out.tar.gz"),
                1024,
                60,
            )
            .unwrap();
        assert_eq!(args[0], "-q");
        assert!(args.windows(2).any(|w| w == ["--proto", "=https"]));
        assert!(args.windows(2).any(|w| w == ["--proto-redir", "=https"]));
        assert!(args.windows(2).any(|w| w == ["--tlsv1.2", "--fail"]));
        assert_eq!(args[args.len() - 2], "--");
        assert_eq!(
            args[args.len() - 1],
            "https://example.invalid/mumbo-linux-x64.tar.gz"
        );
        assert!(transport
            .build_args(
                "http://example.invalid/mumbo.tar.gz",
                Path::new("/tmp/out.tar.gz"),
                1024,
                60,
            )
            .is_err());
    }

    #[test]
    fn redacts_tokens_and_userinfo_from_urls_and_errors() {
        assert_eq!(
            redact_url_for_display("https://user:secret@example.invalid/a/b?token=xyz#frag"),
            "https://example.invalid/a/b"
        );
        let msg = sanitize_error_message(
            "failed fetching https://alice:pw@example.invalid/file?sig=12345&exp=99, retry",
        );
        assert!(!msg.contains("alice"));
        assert!(!msg.contains("pw"));
        assert!(!msg.contains("sig="));
        assert!(msg.contains("https://example.invalid/file"));
    }

    #[test]
    fn check_for_updates_handles_upgrade_skip_mandatory_and_channel_mismatch() {
        let payload = b"fake-tar-payload";
        let mut manifest = make_sample_manifest(UpdateChannel::Stable, "0.2.0", payload);
        let json = serde_json::to_vec(&manifest).unwrap();
        let mut map = HashMap::new();
        map.insert(DEFAULT_STABLE_MANIFEST_URL.to_string(), Ok(json));
        let transport = MockTransport::new(map);

        // Normal upgrade offered.
        let settings = UpdateSettings::default();
        let report = check_for_updates(&transport, &settings, "0.1.0", false).unwrap();
        assert_eq!(
            report.evaluation.outcome,
            UpdateCheckOutcome::UpdateAvailable
        );
        assert!(!report.skipped_by_user);
        assert!(!report.is_mandatory);

        // Skipped version suppressed on auto-check, offered on manual check.
        let mut skipped_settings = UpdateSettings {
            skipped_version: Some("0.2.0".to_string()),
            ..UpdateSettings::default()
        };
        let auto_report = check_for_updates(&transport, &skipped_settings, "0.1.0", false).unwrap();
        assert!(auto_report.skipped_by_user);
        let manual_report =
            check_for_updates(&transport, &skipped_settings, "0.1.0", true).unwrap();
        assert!(!manual_report.skipped_by_user);

        // Mandatory update overrides skip.
        manifest.min_supported_version = Some("0.2.0".to_string());
        let mut map2 = HashMap::new();
        map2.insert(
            DEFAULT_STABLE_MANIFEST_URL.to_string(),
            Ok(serde_json::to_vec(&manifest).unwrap()),
        );
        let mandatory_transport = MockTransport::new(map2);
        let mandatory_report =
            check_for_updates(&mandatory_transport, &skipped_settings, "0.1.0", false).unwrap();
        assert!(mandatory_report.is_mandatory);
        assert!(!mandatory_report.skipped_by_user);

        // Channel mismatch detected by evaluate_manifest_for_client.
        skipped_settings.channel = UpdateChannel::Preview;
        let mismatch_report =
            evaluate_manifest_for_client(manifest, "0.1.0", &skipped_settings, false).unwrap();
        assert_eq!(
            mismatch_report.evaluation.outcome,
            UpdateCheckOutcome::ChannelMismatch
        );
        // Channel mismatch against missing preview manifest URL surfaces transport error.
        let preview_err =
            check_for_updates(&mandatory_transport, &skipped_settings, "0.1.0", false);
        assert!(preview_err.is_err());
    }

    #[test]
    fn stage_and_verify_passes_valid_and_falls_back_to_mirror_and_cleans_on_mismatch() {
        let dir = make_temp_dir("stage-verify");
        let payload = b"verified-linux-archive-content-0123456789";
        let manifest = make_sample_manifest(UpdateChannel::Stable, "0.2.0", payload);
        let artifact = &manifest.artifacts[0];
        let dest = dir.join("mumbo-linux-x64.tar.gz");

        // Primary fails, mirror succeeds.
        let mut map = HashMap::new();
        map.insert(
            artifact.url.clone(),
            Err(UpdateError::Network("primary down".to_string())),
        );
        map.insert(artifact.mirror_urls[0].clone(), Ok(payload.to_vec()));
        let transport = MockTransport::new(map);
        let staged =
            stage_and_verify_artifact(&transport, artifact, &dir, None, None).expect("mirror ok");
        assert_eq!(staged, dest);
        assert_eq!(fs::read(&dest).unwrap(), payload);

        // Corrupt bytes deleted immediately.
        let mut bad_map = HashMap::new();
        let mut corrupt = payload.to_vec();
        corrupt[0] ^= 0xff;
        bad_map.insert(artifact.url.clone(), Ok(corrupt.clone()));
        bad_map.insert(artifact.mirror_urls[0].clone(), Ok(corrupt));
        let bad_transport = MockTransport::new(bad_map);
        let dir2 = make_temp_dir("stage-bad");
        let err = stage_and_verify_artifact(&bad_transport, artifact, &dir2, None, None)
            .expect_err("must reject mismatch");
        assert_eq!(err, UpdateError::ChecksumMismatch);
        assert!(!dir2.join("mumbo-linux-x64.tar.gz").exists());

        // Missing sha256 rejected immediately.
        let mut missing_sha = artifact.clone();
        missing_sha.sha256 = None;
        let err2 = stage_and_verify_artifact(&transport, &missing_sha, &dir2, None, None)
            .expect_err("must reject missing sha256");
        assert!(matches!(err2, UpdateError::Manifest(_)));

        // Cancel stops immediately and cleans up.
        let cancel = DownloadCancelToken::new();
        cancel.cancel();
        let err3 =
            stage_and_verify_artifact(&transport, artifact, &dir2, None, Some(cancel.flag()))
                .expect_err("must cancel");
        assert_eq!(err3, UpdateError::Cancelled);
        assert!(!dir2.join("mumbo-linux-x64.tar.gz").exists());

        let _ = fs::remove_dir_all(&dir);
        let _ = fs::remove_dir_all(&dir2);
    }

    #[test]
    fn tar_validation_rejects_traversal_absolute_devices_hardlinks_and_escaping_symlinks() {
        assert!(validate_tar_member_path("mumbo-linux-x64/mumbo-linux").is_ok());
        assert!(validate_tar_member_path("../evil").is_err());
        assert!(validate_tar_member_path("mumbo-linux-x64/../../etc/passwd").is_err());
        assert!(validate_tar_member_path("/etc/passwd").is_err());
        assert!(validate_tar_member_path("dir\\evil").is_err());

        // GNU tar valid listing
        let gnu_ok = "\
drwxr-xr-x runner/docker 0 2026-12-27 05:00 mumbo-linux-x64/
-rwxr-xr-x runner/docker 100 2026-12-27 05:00 mumbo-linux-x64/mumbo-linux
-rw-r--r-- runner/docker 200 2026-12-27 05:00 mumbo-linux-x64/libmumbo_core.so
lrwxrwxrwx runner/docker 0 2026-12-27 05:00 mumbo-linux-x64/liblink.so -> libmumbo_core.so
";
        assert_eq!(validate_tar_listing_verbose(gnu_ok).unwrap(), 4);

        // BSD tar valid listing
        let bsd_ok = "\
drwxr-xr-x  0 root   wheel       0 Dec 27 05:00 mumbo-linux-x64/
-rwxr-xr-x  0 root   wheel     100 Dec 27 05:00 mumbo-linux-x64/mumbo-linux
";
        assert_eq!(validate_tar_listing_verbose(bsd_ok).unwrap(), 2);

        // Escaping symlink rejected
        let bad_sym =
            "lrwxrwxrwx runner/docker 0 2026-12-27 05:00 mumbo-linux-x64/bad -> ../../etc/passwd\n";
        assert!(validate_tar_listing_verbose(bad_sym).is_err());

        // Absolute symlink rejected
        let abs_sym =
            "lrwxrwxrwx runner/docker 0 2026-12-27 05:00 mumbo-linux-x64/bad -> /etc/passwd\n";
        assert!(validate_tar_listing_verbose(abs_sym).is_err());

        // Hardlink rejected
        let bad_hl =
            "hrw-r--r-- runner/docker 0 2026-12-27 05:00 mumbo-linux-x64/a link to /etc/passwd\n";
        assert!(validate_tar_listing_verbose(bad_hl).is_err());

        // Device node rejected
        let bad_dev = "crw-rw-rw- root/root 1,3 2026-12-27 05:00 mumbo-linux-x64/null\n";
        assert!(validate_tar_listing_verbose(bad_dev).is_err());
    }

    #[test]
    fn extract_and_validate_real_tarball_roundtrip() {
        let dir = make_temp_dir("real-tar");
        let src = dir.join("mumbo-linux-x64");
        fs::create_dir_all(&src).unwrap();
        fs::write(src.join("mumbo-linux"), b"#!/bin/sh\necho ok\n").unwrap();
        fs::write(src.join("libmumbo_core.so"), b"CORE").unwrap();
        fs::write(src.join("libmumbo_voice.so"), b"VOICE").unwrap();

        let archive = dir.join("mumbo-linux-x64.tar.gz");
        let status = Command::new("tar")
            .arg("-czf")
            .arg(&archive)
            .arg("-C")
            .arg(&dir)
            .arg("mumbo-linux-x64")
            .status()
            .expect("tar create");
        assert!(status.success());

        let extract_dir = dir.join("extracted");
        let payload_dir = extract_and_validate_tarball(&archive, &extract_dir).expect("extract ok");
        assert!(payload_dir.join("mumbo-linux").exists());
        assert!(payload_dir.join("libmumbo_core.so").exists());
        assert!(payload_dir.join("libmumbo_voice.so").exists());

        // Missing companion library fails validation.
        fs::remove_file(payload_dir.join("libmumbo_voice.so")).unwrap();
        assert!(validate_extracted_bundle(&extract_dir).is_err());

        let _ = fs::remove_dir_all(&dir);
    }

    #[test]
    fn install_mode_detection_covers_portable_readonly_flatpak_snap_appimage() {
        let portable = InstallEnvProbe {
            exe_path: PathBuf::from("/home/user/apps/mumbo/mumbo-linux"),
            has_flatpak_info: false,
            flatpak_id: None,
            snap_env: None,
            appimage_env: None,
            distro_marker: None,
            is_dir_writable: true,
        };
        assert_eq!(portable.classify(), InstallMode::WritablePortable);
        assert!(portable.classify().supports_in_app_replace());

        let readonly_usr = InstallEnvProbe {
            exe_path: PathBuf::from("/usr/bin/mumbo-linux"),
            has_flatpak_info: false,
            flatpak_id: None,
            snap_env: None,
            appimage_env: None,
            distro_marker: None,
            is_dir_writable: true, // even if root/writable, system prefix stays ReadOnlySystem
        };
        assert_eq!(readonly_usr.classify(), InstallMode::ReadOnlySystem);
        assert!(!readonly_usr.classify().supports_in_app_replace());

        let flatpak = InstallEnvProbe {
            exe_path: PathBuf::from("/app/bin/mumbo-linux"),
            has_flatpak_info: true,
            flatpak_id: Some("io.github.mumboorg.mumbo.linux".to_string()),
            snap_env: None,
            appimage_env: None,
            distro_marker: None,
            is_dir_writable: false,
        };
        assert_eq!(flatpak.classify(), InstallMode::Flatpak);
        assert!(flatpak
            .classify()
            .fallback_hint(ReaderLocale::En, flatpak.flatpak_id.as_deref())
            .contains("flatpak update"));

        let snap = InstallEnvProbe {
            exe_path: PathBuf::from("/snap/mumbo/current/mumbo-linux"),
            has_flatpak_info: false,
            flatpak_id: None,
            snap_env: Some("/snap/mumbo/current".to_string()),
            appimage_env: None,
            distro_marker: None,
            is_dir_writable: false,
        };
        assert_eq!(
            snap.classify(),
            InstallMode::PackageManaged {
                kind: PackageManagerKind::Snap
            }
        );

        let appimage = InstallEnvProbe {
            exe_path: PathBuf::from("/tmp/.mount_mumbo/usr/bin/mumbo-linux"),
            has_flatpak_info: false,
            flatpak_id: None,
            snap_env: None,
            appimage_env: Some("/home/user/Mumbo.AppImage".to_string()),
            distro_marker: None,
            is_dir_writable: false,
        };
        assert_eq!(
            appimage.classify(),
            InstallMode::PackageManaged {
                kind: PackageManagerKind::AppImage
            }
        );

        let readonly_dir = InstallEnvProbe {
            exe_path: PathBuf::from("/opt/mumbo/mumbo-linux"),
            has_flatpak_info: false,
            flatpak_id: None,
            snap_env: None,
            appimage_env: None,
            distro_marker: None,
            is_dir_writable: false,
        };
        assert_eq!(readonly_dir.classify(), InstallMode::ReadOnlySystem);
    }

    #[test]
    fn portable_swap_and_rollback_preserve_xdg_data() {
        let root = make_temp_dir("swap");
        let install_dir = root.join("install");
        let payload_dir = root.join("payload");
        let backup_dir = root.join("backup");
        let fake_xdg_config = root.join("config");
        fs::create_dir_all(&install_dir).unwrap();
        fs::create_dir_all(&payload_dir).unwrap();
        fs::create_dir_all(&fake_xdg_config).unwrap();

        fs::write(install_dir.join("mumbo-linux"), b"OLD_BIN").unwrap();
        fs::write(install_dir.join("libmumbo_core.so"), b"OLD_CORE").unwrap();
        fs::write(install_dir.join("libmumbo_voice.so"), b"OLD_VOICE").unwrap();
        fs::write(fake_xdg_config.join("update-settings.json"), b"KEEP_ME").unwrap();

        fs::write(payload_dir.join("mumbo-linux"), b"NEW_BIN").unwrap();
        fs::write(payload_dir.join("libmumbo_core.so"), b"NEW_CORE").unwrap();
        fs::write(payload_dir.join("libmumbo_voice.so"), b"NEW_VOICE").unwrap();

        let plan = plan_portable_swap(
            &install_dir,
            &payload_dir,
            &backup_dir,
            &InstallMode::WritablePortable,
        )
        .expect("plan ok");
        apply_portable_swap(&plan).expect("swap ok");

        assert_eq!(
            fs::read(install_dir.join("mumbo-linux")).unwrap(),
            b"NEW_BIN"
        );
        assert_eq!(
            fs::read(install_dir.join("libmumbo_core.so")).unwrap(),
            b"NEW_CORE"
        );
        assert_eq!(
            fs::read(install_dir.join("libmumbo_voice.so")).unwrap(),
            b"NEW_VOICE"
        );
        assert_eq!(
            fs::read(fake_xdg_config.join("update-settings.json")).unwrap(),
            b"KEEP_ME"
        );

        // Explicit rollback restores original files.
        rollback_swapped_entries(&plan.entries);
        assert_eq!(
            fs::read(install_dir.join("mumbo-linux")).unwrap(),
            b"OLD_BIN"
        );
        assert_eq!(
            fs::read(install_dir.join("libmumbo_core.so")).unwrap(),
            b"OLD_CORE"
        );

        // Refuse swap in non-portable mode.
        assert!(plan_portable_swap(
            &install_dir,
            &payload_dir,
            &backup_dir,
            &InstallMode::Flatpak
        )
        .is_err());

        let _ = fs::remove_dir_all(&root);
    }

    #[test]
    fn downloads_fallback_copies_verified_archive_atomically() {
        let root = make_temp_dir("downloads");
        let archive = root.join("verified.tar.gz");
        let downloads = root.join("Downloads");
        fs::write(&archive, b"ARCHIVE_BYTES").unwrap();

        let copied =
            copy_verified_archive_to_downloads(&archive, "mumbo-linux-x64.tar.gz", &downloads)
                .expect("copy ok");
        assert_eq!(fs::read(copied).unwrap(), b"ARCHIVE_BYTES");
        assert!(
            copy_verified_archive_to_downloads(&archive, "../evil.tar.gz", &downloads).is_err()
        );

        let _ = fs::remove_dir_all(&root);
    }

    #[test]
    fn xdg_settings_round_trip_and_sanitization() {
        let root = make_temp_dir("settings");
        let path = root.join("mumbo/update-settings.json");

        let settings = UpdateSettings {
            auto_check: false,
            channel: UpdateChannel::Preview,
            custom_mirror_url: Some("https://mirror.example.invalid/mumbo".to_string()),
            skipped_version: Some("0.2.0".to_string()),
            last_checked_epoch_secs: Some(1_700_000_000),
        };
        settings.save_to(&path).expect("save ok");
        let loaded = UpdateSettings::load_from(&path);
        assert_eq!(loaded, settings);

        // Invalid custom URL and SemVer are sanitized away on load.
        fs::write(
            &path,
            r#"{"auto_check":true,"channel":"stable","custom_mirror_url":"http://bad.example.invalid","skipped_version":"not-semver"}"#,
        )
        .unwrap();
        let sanitized = UpdateSettings::load_from(&path);
        assert_eq!(sanitized.custom_mirror_url, None);
        assert_eq!(sanitized.skipped_version, None);

        // Parse XDG user-dirs.dirs safely.
        let home = Path::new("/home/tester");
        let content = "# comment\nXDG_DOWNLOAD_DIR=\"$HOME/MyDownloads\"\n";
        assert_eq!(
            parse_xdg_download_dir_from_user_dirs(content, Some(home)),
            Some(PathBuf::from("/home/tester/MyDownloads"))
        );
        assert_eq!(
            parse_xdg_download_dir_from_user_dirs("XDG_DOWNLOAD_DIR=\"$HOME/../evil\"", Some(home)),
            None
        );

        let _ = fs::remove_dir_all(&root);
    }

    #[test]
    fn active_call_deferral_blocks_unprompted_restart() {
        let connected = VoiceConnectionState::Connected {
            room_name: "general".to_string(),
        };
        let connecting = VoiceConnectionState::Connecting {
            room_name: "general".to_string(),
        };
        let disconnected = VoiceConnectionState::Disconnected;
        let failed = VoiceConnectionState::Failed {
            message: "lost".to_string(),
        };

        assert!(is_voice_active(&connected));
        assert!(is_voice_active(&connecting));
        assert!(!is_voice_active(&disconnected));
        assert!(!is_voice_active(&failed));

        assert!(!can_auto_relaunch(&connected, false));
        assert!(!can_auto_relaunch(&connecting, false));
        assert!(can_auto_relaunch(&connected, true));
        assert!(can_auto_relaunch(&disconnected, false));
        assert!(can_auto_relaunch(&failed, false));

        assert!(is_reconnect_active(&ReconnectState::Reconnecting {
            room_name: "general".to_string(),
            attempt: 1,
            delay: Duration::from_millis(500),
            reason: "network drop".to_string(),
        }));
        assert!(!is_reconnect_active(&ReconnectState::Idle));
    }

    #[test]
    fn default_auto_check_interval_is_four_hours_and_staleness_gates_correctly() {
        assert_eq!(DEFAULT_AUTO_CHECK_INTERVAL_SECS, 14_400);

        let mut settings = UpdateSettings::default();
        assert!(should_auto_check(
            &settings,
            10_000,
            DEFAULT_AUTO_CHECK_INTERVAL_SECS
        ));

        settings.last_checked_epoch_secs = Some(10_000);
        assert!(!should_auto_check(
            &settings,
            10_000,
            DEFAULT_AUTO_CHECK_INTERVAL_SECS
        ));
        assert!(!should_auto_check(
            &settings,
            24_399,
            DEFAULT_AUTO_CHECK_INTERVAL_SECS
        ));
        assert!(should_auto_check(
            &settings,
            24_400,
            DEFAULT_AUTO_CHECK_INTERVAL_SECS
        ));
        assert!(should_auto_check(
            &settings,
            50_000,
            DEFAULT_AUTO_CHECK_INTERVAL_SECS
        ));

        // Backward clock skew never triggers a check storm.
        assert!(!should_auto_check(
            &settings,
            9_000,
            DEFAULT_AUTO_CHECK_INTERVAL_SECS
        ));

        // Opt-out disables automatic checks even when stale or never checked.
        settings.auto_check = false;
        assert!(!should_auto_check(
            &settings,
            50_000,
            DEFAULT_AUTO_CHECK_INTERVAL_SECS
        ));
        settings.last_checked_epoch_secs = None;
        assert!(!should_auto_check(
            &settings,
            50_000,
            DEFAULT_AUTO_CHECK_INTERVAL_SECS
        ));
    }

    #[test]
    fn resolve_client_version_handles_v_prefix_empty_and_invalid_overrides() {
        assert_eq!(resolve_client_version(None, "0.1.0"), "0.1.0");
        assert_eq!(resolve_client_version(Some(""), "0.1.0"), "0.1.0");
        assert_eq!(resolve_client_version(Some("   "), "0.1.0"), "0.1.0");
        assert_eq!(resolve_client_version(Some("not-semver"), "0.1.0"), "0.1.0");
        assert_eq!(resolve_client_version(Some("0.2.0"), "0.1.0"), "0.2.0");
        assert_eq!(resolve_client_version(Some("v0.2.0"), "0.1.0"), "0.2.0");
        assert_eq!(
            resolve_client_version(Some(" V1.2.3-rc.1 "), "0.1.0"),
            "1.2.3-rc.1"
        );
        assert!(parse_semver(current_client_version()).is_ok());
    }

    #[test]
    fn mandatory_update_notice_and_redacted_summary_behavior() {
        let mut manifest = make_sample_manifest(UpdateChannel::Stable, "0.3.0", b"pkg");
        manifest.min_supported_version = Some("0.2.0".to_string());
        assert!(is_manifest_mandatory(&manifest, "0.1.0"));
        assert!(!is_manifest_mandatory(&manifest, "0.2.0"));

        let state = UpdateUiState::UpdateAvailable {
            manifest: manifest.clone(),
            artifact: None,
            is_mandatory: true,
            install_mode: InstallMode::WritablePortable,
        };
        let notice = mandatory_update_notice(&state, "0.1.0", true).expect("notice");
        assert_eq!(notice.version, "0.3.0");
        assert_eq!(notice.min_supported_version.as_deref(), Some("0.2.0"));
        assert!(notice.is_voice_active_deferred);
        assert_eq!(
            redacted_update_state_summary(&state, "0.1.0"),
            "update_available_mandatory(0.3.0)"
        );

        let failed = UpdateUiState::Failed {
            message: "secret https://u:p@example.com?token=leak".to_string(),
            recoverable_manifest: None,
        };
        assert_eq!(
            redacted_update_state_summary(&failed, "0.1.0"),
            "failed(<redacted>)"
        );

        // Mandatory update overrides skipped_version even on automatic checks.
        let settings = UpdateSettings {
            auto_check: true,
            channel: UpdateChannel::Stable,
            custom_mirror_url: None,
            skipped_version: Some("0.3.0".to_string()),
            last_checked_epoch_secs: None,
        };
        let report =
            evaluate_manifest_for_client(manifest, "0.1.0", &settings, false).expect("eval ok");
        assert!(report.is_mandatory);
        assert!(!report.skipped_by_user);
    }
}
