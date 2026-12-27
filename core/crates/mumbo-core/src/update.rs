//! Shared `update-manifest.json` v1 parser, strict validator, SemVer 2.0.0
//! comparator, HTTPS-only mirror URL resolver, artifact selector, and
//! constant-time byte-length + SHA-256 verifier (ADR 0007).
//!
//! This module intentionally uses zero new Cargo dependencies and reuses the
//! pure-Rust FIPS 180-4 SHA-256 and validation helpers already in
//! [`crate::model_registry`]. Network transport stays native in each client.

use std::cmp::Ordering;
use std::collections::HashSet;
use std::fmt;
use std::fs;
use std::io;
use std::path::Path;

use serde::{Deserialize, Serialize};

use crate::model_registry::{
    is_valid_https_mirror_url, is_valid_rfc3339_datetime, is_valid_semver, is_valid_sha256_hex,
    sha256_hex, verify_sha256_file, verify_sha256_hex, ModelRegistryError,
};

/// Canonical update manifest schema version supported by this module.
pub const UPDATE_MANIFEST_SCHEMA_VERSION: u32 = 1;
/// Hard upper bound for a single downloadable update artifact (1 GiB).
pub const MAX_UPDATE_ARTIFACT_BYTES: u64 = 1024 * 1024 * 1024;
/// Maximum alternative mirror URLs allowed per artifact entry.
pub const MAX_UPDATE_MIRROR_URLS: usize = 16;
/// Maximum artifact entries allowed in a single update manifest.
pub const MAX_UPDATE_ARTIFACTS: usize = 32;
/// Maximum Unicode scalar length allowed for `release_notes_markdown`.
pub const MAX_RELEASE_NOTES_LEN: usize = 16_384;

const MAX_RELEASE_TAG_LEN: usize = 64;
const MAX_MIN_OS_VERSION_LEN: usize = 32;
const MAX_UPDATE_FILENAME_LEN: usize = 128;

/// Release channel identifier aligned 1:1 with `protocol/update-manifest.schema.json`.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum UpdateChannel {
    Stable,
    Preview,
}

impl UpdateChannel {
    /// Returns the canonical wire string for this channel.
    pub const fn as_str(self) -> &'static str {
        match self {
            Self::Stable => "stable",
            Self::Preview => "preview",
        }
    }

    /// Parses a canonical channel wire string.
    pub fn parse(raw: &str) -> Option<Self> {
        match raw {
            "stable" => Some(Self::Stable),
            "preview" => Some(Self::Preview),
            _ => None,
        }
    }
}

/// Target client platform aligned 1:1 with `protocol/update-manifest.schema.json`.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum UpdatePlatform {
    Macos,
    Ios,
    Windows,
    Linux,
    Android,
    Web,
}

impl UpdatePlatform {
    /// Returns the canonical wire string for this platform.
    pub const fn as_str(self) -> &'static str {
        match self {
            Self::Macos => "macos",
            Self::Ios => "ios",
            Self::Windows => "windows",
            Self::Linux => "linux",
            Self::Android => "android",
            Self::Web => "web",
        }
    }

    /// Parses a canonical platform wire string.
    pub fn parse(raw: &str) -> Option<Self> {
        match raw {
            "macos" => Some(Self::Macos),
            "ios" => Some(Self::Ios),
            "windows" => Some(Self::Windows),
            "linux" => Some(Self::Linux),
            "android" => Some(Self::Android),
            "web" => Some(Self::Web),
            _ => None,
        }
    }
}

/// Target CPU architecture or platform-neutral marker aligned 1:1 with
/// `protocol/update-manifest.schema.json`.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum UpdateArch {
    Universal,
    Arm64,
    X64,
    Noarch,
}

impl UpdateArch {
    /// Returns the canonical wire string for this architecture.
    pub const fn as_str(self) -> &'static str {
        match self {
            Self::Universal => "universal",
            Self::Arm64 => "arm64",
            Self::X64 => "x64",
            Self::Noarch => "noarch",
        }
    }

    /// Parses a canonical architecture wire string.
    pub fn parse(raw: &str) -> Option<Self> {
        match raw {
            "universal" => Some(Self::Universal),
            "arm64" => Some(Self::Arm64),
            "x64" => Some(Self::X64),
            "noarch" => Some(Self::Noarch),
            _ => None,
        }
    }
}

/// Artifact packaging or external link format aligned 1:1 with
/// `protocol/update-manifest.schema.json`.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum UpdateFormat {
    Dmg,
    Zip,
    TarGz,
    Apk,
    AppStoreLink,
    ReleaseLink,
    WebBundle,
}

impl UpdateFormat {
    /// Returns the canonical wire string for this format.
    pub const fn as_str(self) -> &'static str {
        match self {
            Self::Dmg => "dmg",
            Self::Zip => "zip",
            Self::TarGz => "tar_gz",
            Self::Apk => "apk",
            Self::AppStoreLink => "app_store_link",
            Self::ReleaseLink => "release_link",
            Self::WebBundle => "web_bundle",
        }
    }

    /// Parses a canonical format wire string.
    pub fn parse(raw: &str) -> Option<Self> {
        match raw {
            "dmg" => Some(Self::Dmg),
            "zip" => Some(Self::Zip),
            "tar_gz" => Some(Self::TarGz),
            "apk" => Some(Self::Apk),
            "app_store_link" => Some(Self::AppStoreLink),
            "release_link" => Some(Self::ReleaseLink),
            "web_bundle" => Some(Self::WebBundle),
            _ => None,
        }
    }
}

/// Client installation strategy aligned 1:1 with
/// `protocol/update-manifest.schema.json`.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum UpdateInstallMode {
    InAppReplace,
    ApkPackageInstaller,
    ExternalReleaseLink,
    WebReload,
}

impl UpdateInstallMode {
    /// Returns the canonical wire string for this installation mode.
    pub const fn as_str(self) -> &'static str {
        match self {
            Self::InAppReplace => "in_app_replace",
            Self::ApkPackageInstaller => "apk_package_installer",
            Self::ExternalReleaseLink => "external_release_link",
            Self::WebReload => "web_reload",
        }
    }

    /// Parses a canonical installation mode wire string.
    pub fn parse(raw: &str) -> Option<Self> {
        match raw {
            "in_app_replace" => Some(Self::InAppReplace),
            "apk_package_installer" => Some(Self::ApkPackageInstaller),
            "external_release_link" => Some(Self::ExternalReleaseLink),
            "web_reload" => Some(Self::WebReload),
            _ => None,
        }
    }
}

/// Single platform/arch/format update artifact aligned 1:1 with
/// `protocol/update-manifest.schema.json`.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct UpdateArtifact {
    pub platform: UpdatePlatform,
    pub arch: UpdateArch,
    pub format: UpdateFormat,
    pub install_mode: UpdateInstallMode,
    pub url: String,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub mirror_urls: Vec<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub filename: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub sha256: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub size_bytes: Option<u64>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub min_os_version: Option<String>,
}

/// Canonical `update-manifest.json` v1 contract aligned 1:1 with
/// `protocol/update-manifest.schema.json`.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct UpdateManifest {
    pub schema_version: u32,
    pub channel: UpdateChannel,
    pub version: String,
    pub tag: String,
    pub generated_at: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub min_supported_version: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub release_notes_url: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub release_notes_markdown: Option<String>,
    pub artifacts: Vec<UpdateArtifact>,
}

/// High-level outcome of evaluating a manifest against a client installation.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum UpdateCheckOutcome {
    UpToDate,
    UpdateAvailable,
    ChannelMismatch,
    BelowMinSupported,
    NoArtifactForTarget,
}

/// Structured evaluation result returned by [`evaluate_update`].
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct UpdateCheckResult {
    pub outcome: UpdateCheckOutcome,
    pub current_version: String,
    pub latest_version: String,
    pub channel: UpdateChannel,
    pub below_min_supported: bool,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub selected_artifact: Option<UpdateArtifact>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub release_notes_url: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub release_notes_markdown: Option<String>,
}

/// Error type returned by update manifest parsing, validation, URL resolution,
/// and artifact verification helpers.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum UpdateManifestError {
    InvalidJson(&'static str),
    InvalidSchema(&'static str),
    InvalidSemVer(&'static str),
    InvalidUrl(&'static str),
    InvalidFilename(&'static str),
    InvalidChecksum(&'static str),
    InvalidSize(&'static str),
    DuplicateArtifact,
    DuplicateMirrorUrl,
    PathTraversal,
    NotFound,
    SizeMismatch,
    ChecksumMismatch,
    IoError(&'static str),
}

impl UpdateManifestError {
    /// Returns a stable snake_case machine-readable error code.
    pub const fn code(&self) -> &'static str {
        match self {
            Self::InvalidJson(_) => "invalid_json",
            Self::InvalidSchema(_) => "invalid_schema",
            Self::InvalidSemVer(_) => "invalid_semver",
            Self::InvalidUrl(_) => "invalid_url",
            Self::InvalidFilename(_) => "invalid_filename",
            Self::InvalidChecksum(_) => "invalid_checksum",
            Self::InvalidSize(_) => "invalid_size",
            Self::DuplicateArtifact => "duplicate_artifact",
            Self::DuplicateMirrorUrl => "duplicate_mirror_url",
            Self::PathTraversal => "path_traversal",
            Self::NotFound => "not_found",
            Self::SizeMismatch => "size_mismatch",
            Self::ChecksumMismatch => "checksum_mismatch",
            Self::IoError(_) => "io_error",
        }
    }
}

impl fmt::Display for UpdateManifestError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            Self::InvalidJson(msg)
            | Self::InvalidSchema(msg)
            | Self::InvalidSemVer(msg)
            | Self::InvalidUrl(msg)
            | Self::InvalidFilename(msg)
            | Self::InvalidChecksum(msg)
            | Self::InvalidSize(msg)
            | Self::IoError(msg) => f.write_str(msg),
            Self::DuplicateArtifact => {
                f.write_str("duplicate (platform, arch, format) tuple in artifacts")
            }
            Self::DuplicateMirrorUrl => f.write_str("mirror_urls must not contain duplicates"),
            Self::PathTraversal => f.write_str("symlink or path traversal rejected"),
            Self::NotFound => f.write_str("artifact file not found"),
            Self::SizeMismatch => f.write_str("artifact byte size mismatch"),
            Self::ChecksumMismatch => f.write_str("artifact SHA-256 digest mismatch"),
        }
    }
}

impl std::error::Error for UpdateManifestError {}

/// Parsed Semantic Version 2.0.0 value.
///
/// Equality and ordering strictly follow SemVer 2.0.0 precedence rules:
/// build metadata is ignored, normal releases outrank prereleases, numeric
/// prerelease identifiers compare numerically (and outrank non-numeric ones),
/// and non-numeric identifiers compare lexically in ASCII order.
#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct SemVer {
    pub major: u64,
    pub minor: u64,
    pub patch: u64,
    pub pre_release: Vec<String>,
    pub build: Option<String>,
}

impl PartialEq for SemVer {
    fn eq(&self, other: &Self) -> bool {
        self.cmp(other) == Ordering::Equal
    }
}

impl Eq for SemVer {}

impl PartialOrd for SemVer {
    fn partial_cmp(&self, other: &Self) -> Option<Ordering> {
        Some(self.cmp(other))
    }
}

impl Ord for SemVer {
    fn cmp(&self, other: &Self) -> Ordering {
        self.major
            .cmp(&other.major)
            .then_with(|| self.minor.cmp(&other.minor))
            .then_with(|| self.patch.cmp(&other.patch))
            .then_with(|| cmp_prerelease(&self.pre_release, &other.pre_release))
    }
}

impl fmt::Display for SemVer {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        write!(f, "{}.{}.{}", self.major, self.minor, self.patch)?;
        if !self.pre_release.is_empty() {
            write!(f, "-{}", self.pre_release.join("."))?;
        }
        if let Some(build) = &self.build {
            write!(f, "+{build}")?;
        }
        Ok(())
    }
}

fn is_all_ascii_digits(s: &str) -> bool {
    !s.is_empty() && s.bytes().all(|b| b.is_ascii_digit())
}

fn cmp_prerelease_ident(lhs: &str, rhs: &str) -> Ordering {
    match (is_all_ascii_digits(lhs), is_all_ascii_digits(rhs)) {
        // Leading zeros are rejected at parse time, so comparing length first
        // gives exact numeric ordering without overflow.
        (true, true) => lhs.len().cmp(&rhs.len()).then_with(|| lhs.cmp(rhs)),
        (true, false) => Ordering::Less,
        (false, true) => Ordering::Greater,
        (false, false) => lhs.cmp(rhs),
    }
}

fn cmp_prerelease(lhs: &[String], rhs: &[String]) -> Ordering {
    match (lhs.is_empty(), rhs.is_empty()) {
        (true, true) => Ordering::Equal,
        (true, false) => Ordering::Greater,
        (false, true) => Ordering::Less,
        (false, false) => {
            for (l, r) in lhs.iter().zip(rhs.iter()) {
                let ord = cmp_prerelease_ident(l, r);
                if ord != Ordering::Equal {
                    return ord;
                }
            }
            lhs.len().cmp(&rhs.len())
        }
    }
}

/// Strictly parses a SemVer 2.0.0 string without a leading `'v'`.
///
/// Rejects leading zeros in both core version components and numeric-only
/// prerelease identifiers.
pub fn parse_semver(input: &str) -> Result<SemVer, UpdateManifestError> {
    if !is_valid_semver(input) {
        return Err(UpdateManifestError::InvalidSemVer(
            "version must be valid SemVer 2.0.0 without leading 'v'",
        ));
    }

    let (without_build, build) = match input.split_once('+') {
        Some((left, right)) => (left, Some(right.to_string())),
        None => (input, None),
    };
    let (core, pre_raw) = match without_build.split_once('-') {
        Some((left, right)) => (left, Some(right)),
        None => (without_build, None),
    };

    let mut parts = core.split('.');
    let (Some(major_s), Some(minor_s), Some(patch_s), None) =
        (parts.next(), parts.next(), parts.next(), parts.next())
    else {
        return Err(UpdateManifestError::InvalidSemVer(
            "version core must have major.minor.patch",
        ));
    };

    let major = major_s
        .parse::<u64>()
        .map_err(|_| UpdateManifestError::InvalidSemVer("major version out of range"))?;
    let minor = minor_s
        .parse::<u64>()
        .map_err(|_| UpdateManifestError::InvalidSemVer("minor version out of range"))?;
    let patch = patch_s
        .parse::<u64>()
        .map_err(|_| UpdateManifestError::InvalidSemVer("patch version out of range"))?;

    let pre_release = match pre_raw {
        Some(raw) => {
            let mut idents = Vec::new();
            for ident in raw.split('.') {
                if is_all_ascii_digits(ident) && ident.len() > 1 && ident.starts_with('0') {
                    return Err(UpdateManifestError::InvalidSemVer(
                        "numeric prerelease identifier must not have leading zeros",
                    ));
                }
                idents.push(ident.to_string());
            }
            idents
        }
        None => Vec::new(),
    };

    Ok(SemVer {
        major,
        minor,
        patch,
        pre_release,
        build,
    })
}

/// Compares two SemVer 2.0.0 strings according to SemVer 2.0.0 precedence.
pub fn compare_semver(lhs: &str, rhs: &str) -> Result<Ordering, UpdateManifestError> {
    let a = parse_semver(lhs)?;
    let b = parse_semver(rhs)?;
    Ok(a.cmp(&b))
}

/// Validates a path-traversal-safe artifact basename matching
/// `^[A-Za-z0-9][A-Za-z0-9._-]{0,127}$` with no `..` substring.
pub fn is_valid_update_filename(filename: &str) -> bool {
    if filename.is_empty() || filename.len() > MAX_UPDATE_FILENAME_LEN || filename.contains("..") {
        return false;
    }
    let bytes = filename.as_bytes();
    if !bytes[0].is_ascii_alphanumeric() {
        return false;
    }
    bytes
        .iter()
        .all(|&b| b.is_ascii_alphanumeric() || matches!(b, b'.' | b'_' | b'-'))
}

fn is_valid_release_tag(tag: &str) -> bool {
    let char_count = tag.chars().count();
    (1..=MAX_RELEASE_TAG_LEN).contains(&char_count)
        && !tag
            .chars()
            .any(|c| c.is_whitespace() || (c as u32) <= 0x1F || (c as u32) == 0x7F)
}

/// Parses and strictly validates an `update-manifest.json` v1 payload.
pub fn parse_and_validate_update_manifest_json(
    raw: &str,
) -> Result<UpdateManifest, UpdateManifestError> {
    let manifest: UpdateManifest = serde_json::from_str(raw).map_err(|_| {
        UpdateManifestError::InvalidJson("malformed JSON or unknown/invalid update manifest fields")
    })?;
    validate_update_manifest(&manifest)?;
    Ok(manifest)
}

/// Strictly validates a parsed [`UpdateManifest`] against all ADR 0007 and
/// `protocol/update-manifest.schema.json` invariants.
pub fn validate_update_manifest(manifest: &UpdateManifest) -> Result<(), UpdateManifestError> {
    if manifest.schema_version != UPDATE_MANIFEST_SCHEMA_VERSION {
        return Err(UpdateManifestError::InvalidSchema(
            "schema_version must be 1",
        ));
    }
    parse_semver(&manifest.version)?;
    if !is_valid_release_tag(&manifest.tag) {
        return Err(UpdateManifestError::InvalidSchema(
            "tag must be 1..=64 characters without whitespace or control characters",
        ));
    }
    if !is_valid_rfc3339_datetime(&manifest.generated_at) {
        return Err(UpdateManifestError::InvalidSchema(
            "generated_at must be a valid RFC 3339 timestamp",
        ));
    }
    if let Some(min_ver) = &manifest.min_supported_version {
        parse_semver(min_ver)?;
    }
    if let Some(notes_url) = &manifest.release_notes_url {
        if !is_valid_https_mirror_url(notes_url) {
            return Err(UpdateManifestError::InvalidUrl(
                "release_notes_url must be HTTPS without embedded userinfo",
            ));
        }
    }
    if let Some(notes_md) = &manifest.release_notes_markdown {
        if notes_md.chars().count() > MAX_RELEASE_NOTES_LEN {
            return Err(UpdateManifestError::InvalidSchema(
                "release_notes_markdown exceeds maximum length of 16384 characters",
            ));
        }
    }
    if manifest.artifacts.is_empty() || manifest.artifacts.len() > MAX_UPDATE_ARTIFACTS {
        return Err(UpdateManifestError::InvalidSchema(
            "artifacts must contain between 1 and 32 entries",
        ));
    }

    let mut seen_tuples = HashSet::with_capacity(manifest.artifacts.len());
    for artifact in &manifest.artifacts {
        validate_update_artifact(artifact)?;
        if !seen_tuples.insert((artifact.platform, artifact.arch, artifact.format)) {
            return Err(UpdateManifestError::DuplicateArtifact);
        }
    }
    Ok(())
}

fn validate_update_artifact(artifact: &UpdateArtifact) -> Result<(), UpdateManifestError> {
    if !is_valid_https_mirror_url(&artifact.url) {
        return Err(UpdateManifestError::InvalidUrl(
            "artifact url must be HTTPS without embedded userinfo",
        ));
    }
    if artifact.mirror_urls.len() > MAX_UPDATE_MIRROR_URLS {
        return Err(UpdateManifestError::InvalidSchema(
            "mirror_urls must not exceed 16 entries",
        ));
    }
    let mut seen_mirrors = HashSet::with_capacity(artifact.mirror_urls.len());
    for mirror in &artifact.mirror_urls {
        if !is_valid_https_mirror_url(mirror) {
            return Err(UpdateManifestError::InvalidUrl(
                "mirror URL must be HTTPS without embedded userinfo",
            ));
        }
        if !seen_mirrors.insert(mirror.as_str()) {
            return Err(UpdateManifestError::DuplicateMirrorUrl);
        }
    }
    if let Some(min_os) = &artifact.min_os_version {
        let len = min_os.chars().count();
        if len == 0 || len > MAX_MIN_OS_VERSION_LEN {
            return Err(UpdateManifestError::InvalidSchema(
                "min_os_version must be 1..=32 characters",
            ));
        }
    }

    match artifact.install_mode {
        UpdateInstallMode::ExternalReleaseLink => {
            if artifact.filename.is_some()
                || artifact.sha256.is_some()
                || artifact.size_bytes.is_some()
            {
                return Err(UpdateManifestError::InvalidSchema(
                    "external_release_link artifacts must omit filename, sha256, and size_bytes",
                ));
            }
        }
        UpdateInstallMode::InAppReplace
        | UpdateInstallMode::ApkPackageInstaller
        | UpdateInstallMode::WebReload => {
            let filename =
                artifact
                    .filename
                    .as_deref()
                    .ok_or(UpdateManifestError::InvalidFilename(
                        "downloadable artifact requires filename",
                    ))?;
            if !is_valid_update_filename(filename) {
                return Err(UpdateManifestError::InvalidFilename(
                    "filename must be a path-traversal-safe basename",
                ));
            }
            let sha256 = artifact
                .sha256
                .as_deref()
                .ok_or(UpdateManifestError::InvalidChecksum(
                    "downloadable artifact requires sha256",
                ))?;
            if !is_valid_sha256_hex(sha256) {
                return Err(UpdateManifestError::InvalidChecksum(
                    "sha256 must be 64 lowercase hexadecimal characters",
                ));
            }
            let size = artifact.size_bytes.ok_or(UpdateManifestError::InvalidSize(
                "downloadable artifact requires size_bytes",
            ))?;
            if size == 0 || size > MAX_UPDATE_ARTIFACT_BYTES {
                return Err(UpdateManifestError::InvalidSize(
                    "size_bytes must be in 1..=1073741824 (1 GiB)",
                ));
            }
        }
    }

    Ok(())
}

/// Resolves the manifest URL for `channel`.
///
/// If `custom_manifest_override` is non-empty, validates it is HTTPS-only with
/// no embedded userinfo and returns it verbatim. Otherwise validates
/// `default_base_url` (rejecting query/fragment components and normalizing
/// trailing slashes) and joins `<base>/<channel>/update-manifest.json`.
pub fn resolve_manifest_url(
    default_base_url: &str,
    channel: UpdateChannel,
    custom_manifest_override: Option<&str>,
) -> Result<String, UpdateManifestError> {
    if let Some(raw_override) = custom_manifest_override {
        if !raw_override.trim().is_empty() {
            if !is_valid_https_mirror_url(raw_override) {
                return Err(UpdateManifestError::InvalidUrl(
                    "custom manifest URL must be HTTPS without embedded userinfo",
                ));
            }
            return Ok(raw_override.to_string());
        }
    }

    if !is_valid_https_mirror_url(default_base_url) {
        return Err(UpdateManifestError::InvalidUrl(
            "default_base_url must be HTTPS without embedded userinfo",
        ));
    }
    if default_base_url.contains('?') || default_base_url.contains('#') {
        return Err(UpdateManifestError::InvalidUrl(
            "default_base_url must not contain query or fragment components",
        ));
    }

    let trimmed = default_base_url.trim_end_matches('/');
    if !is_valid_https_mirror_url(trimmed) {
        return Err(UpdateManifestError::InvalidUrl(
            "normalized default_base_url is not a valid HTTPS URL",
        ));
    }

    let resolved = format!("{trimmed}/{}/update-manifest.json", channel.as_str());
    if !is_valid_https_mirror_url(&resolved) {
        return Err(UpdateManifestError::InvalidUrl(
            "resolved manifest URL exceeds allowed HTTPS URL bounds",
        ));
    }
    Ok(resolved)
}

/// Selects the best matching artifact for `(platform, arch)`.
///
/// Prefers an exact `(platform, arch)` match, then falls back to
/// [`UpdateArch::Universal`] and [`UpdateArch::Noarch`] for the same platform.
pub fn select_artifact(
    manifest: &UpdateManifest,
    platform: UpdatePlatform,
    arch: UpdateArch,
) -> Option<&UpdateArtifact> {
    if let Some(exact) = manifest
        .artifacts
        .iter()
        .find(|a| a.platform == platform && a.arch == arch)
    {
        return Some(exact);
    }
    if arch != UpdateArch::Universal {
        if let Some(universal) = manifest
            .artifacts
            .iter()
            .find(|a| a.platform == platform && a.arch == UpdateArch::Universal)
        {
            return Some(universal);
        }
    }
    if arch != UpdateArch::Noarch {
        if let Some(noarch) = manifest
            .artifacts
            .iter()
            .find(|a| a.platform == platform && a.arch == UpdateArch::Noarch)
        {
            return Some(noarch);
        }
    }
    None
}

/// Evaluates `manifest` against `current_version`, `current_channel`, and
/// target `(platform, arch)`.
///
/// Never reports a downgrade (`latest <= current`) as
/// [`UpdateCheckOutcome::UpdateAvailable`].
pub fn evaluate_update(
    manifest: &UpdateManifest,
    current_version: &str,
    current_channel: UpdateChannel,
    platform: UpdatePlatform,
    arch: UpdateArch,
) -> Result<UpdateCheckResult, UpdateManifestError> {
    validate_update_manifest(manifest)?;
    let current = parse_semver(current_version)?;
    let latest = parse_semver(&manifest.version)?;
    let below_min_supported = match manifest.min_supported_version.as_deref() {
        Some(min_ver) => current < parse_semver(min_ver)?,
        None => false,
    };

    let candidate = select_artifact(manifest, platform, arch).cloned();
    let (outcome, selected_artifact) = if manifest.channel != current_channel {
        (UpdateCheckOutcome::ChannelMismatch, None)
    } else if below_min_supported {
        (UpdateCheckOutcome::BelowMinSupported, candidate)
    } else if latest <= current {
        (UpdateCheckOutcome::UpToDate, None)
    } else if let Some(artifact) = candidate {
        (UpdateCheckOutcome::UpdateAvailable, Some(artifact))
    } else {
        (UpdateCheckOutcome::NoArtifactForTarget, None)
    };

    Ok(UpdateCheckResult {
        outcome,
        current_version: current_version.to_string(),
        latest_version: manifest.version.clone(),
        channel: manifest.channel,
        below_min_supported,
        selected_artifact,
        release_notes_url: manifest.release_notes_url.clone(),
        release_notes_markdown: manifest.release_notes_markdown.clone(),
    })
}

/// Verifies that `bytes` matches `expected_size_bytes` and `expected_sha256_hex`
/// in constant time.
pub fn verify_artifact_bytes(
    bytes: &[u8],
    expected_size_bytes: u64,
    expected_sha256_hex: &str,
) -> Result<(), UpdateManifestError> {
    if expected_size_bytes == 0 || expected_size_bytes > MAX_UPDATE_ARTIFACT_BYTES {
        return Err(UpdateManifestError::InvalidSize(
            "expected_size_bytes must be in 1..=1073741824 (1 GiB)",
        ));
    }
    if !is_valid_sha256_hex(expected_sha256_hex) {
        return Err(UpdateManifestError::InvalidChecksum(
            "expected sha256 must be 64 lowercase hexadecimal characters",
        ));
    }
    if bytes.len() as u64 != expected_size_bytes {
        return Err(UpdateManifestError::SizeMismatch);
    }
    let actual_hex = sha256_hex(bytes);
    if verify_sha256_hex(&actual_hex, expected_sha256_hex) {
        Ok(())
    } else {
        Err(UpdateManifestError::ChecksumMismatch)
    }
}

/// Verifies that the regular (non-symlink) file at `path` matches
/// `expected_size_bytes` and `expected_sha256_hex` using streaming constant-time
/// SHA-256 verification.
pub fn verify_artifact_file(
    path: &Path,
    expected_size_bytes: u64,
    expected_sha256_hex: &str,
) -> Result<(), UpdateManifestError> {
    if expected_size_bytes == 0 || expected_size_bytes > MAX_UPDATE_ARTIFACT_BYTES {
        return Err(UpdateManifestError::InvalidSize(
            "expected_size_bytes must be in 1..=1073741824 (1 GiB)",
        ));
    }
    if !is_valid_sha256_hex(expected_sha256_hex) {
        return Err(UpdateManifestError::InvalidChecksum(
            "expected sha256 must be 64 lowercase hexadecimal characters",
        ));
    }

    let meta = fs::symlink_metadata(path).map_err(map_io_err)?;
    if meta.file_type().is_symlink() {
        return Err(UpdateManifestError::PathTraversal);
    }
    if !meta.file_type().is_file() {
        return Err(UpdateManifestError::IoError(
            "artifact target is not a regular file",
        ));
    }
    if meta.len() != expected_size_bytes {
        return Err(UpdateManifestError::SizeMismatch);
    }

    verify_sha256_file(path, expected_sha256_hex).map_err(|err| match err {
        ModelRegistryError::PathTraversal => UpdateManifestError::PathTraversal,
        ModelRegistryError::NotFound => UpdateManifestError::NotFound,
        ModelRegistryError::ChecksumMismatch => UpdateManifestError::ChecksumMismatch,
        ModelRegistryError::SizeMismatch => UpdateManifestError::SizeMismatch,
        ModelRegistryError::InvalidManifest(_) => UpdateManifestError::InvalidChecksum(
            "expected sha256 must be 64 lowercase hexadecimal characters",
        ),
        _ => UpdateManifestError::IoError("failed verifying artifact file"),
    })
}

fn map_io_err(err: io::Error) -> UpdateManifestError {
    match err.kind() {
        io::ErrorKind::NotFound => UpdateManifestError::NotFound,
        _ => UpdateManifestError::IoError("filesystem operation failed"),
    }
}
