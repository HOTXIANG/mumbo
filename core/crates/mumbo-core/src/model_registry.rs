//! On-demand 48 kHz voice model registry with pure-Rust FIPS 180-4 SHA-256
//! verification, strict manifest validation (`protocol/voice-models.schema.json`),
//! configurable HTTPS-only mirror fallback, cooperative cancellation, pin/unpin
//! protection, and LRU cache-quota enforcement (ADR 0006).
//!
//! This module intentionally uses zero external HTTP, TLS, or cryptography
//! crates so `mumbo-core` remains dependency-minimal across Linux (`--locked`)
//! and Windows staticlib C ABI builds.
//!
//! Privacy invariant: voiceprint embeddings are strictly local-only and are
//! never stored, parsed, transmitted, or logged by this registry.

use std::collections::{HashMap, HashSet};
use std::fmt;
use std::fs::{self, File, OpenOptions};
use std::io::{self, Read, Write};
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicBool, AtomicU64, Ordering};
use std::sync::Arc;

use serde::{Deserialize, Serialize};

/// Canonical manifest schema version supported by this registry.
pub const MODEL_MANIFEST_SCHEMA_VERSION: u32 = 1;
/// Canonical pipeline sample rate in Hz enforced across all voice models.
pub const REQUIRED_SAMPLE_RATE_HZ: u32 = 48_000;
/// Mandatory checksum algorithm identifier.
pub const REQUIRED_CHECKSUM_ALGORITHM: &str = "sha256";
/// Hard upper bound for a single model artifact (512 MiB).
pub const MAX_MODEL_BYTES: u64 = 512 * 1024 * 1024;
/// Maximum allowed hop size in 48 kHz samples (100 ms).
pub const MAX_HOP_SAMPLES: u32 = 4_800;
/// Maximum allowed algorithmic lookahead in 48 kHz samples (200 ms).
pub const MAX_LOOKAHEAD_SAMPLES: u32 = 9_600;
/// Maximum mirror URLs allowed per manifest or model entry.
pub const MAX_MIRROR_URLS: usize = 16;
/// Maximum model entries allowed in a single manifest.
pub const MAX_MANIFEST_MODELS: usize = 128;
/// Default bounded retry count per mirror before falling back to the next mirror.
pub const DEFAULT_MAX_RETRIES_PER_MIRROR: u32 = 2;

const INDEX_FILE_NAME: &str = "registry_index.json";
const IO_BUFFER_SIZE: usize = 32 * 1024;

static TEMP_FILE_COUNTER: AtomicU64 = AtomicU64::new(1);

fn default_true() -> bool {
    true
}

/// Canonical ADR 0006 model tier aligned 1:1 with `protocol/voice-models.schema.json`.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum ModelTier {
    FallbackBuiltin,
    Standard,
    LowLatency,
    BvcL1,
    BvcL2a,
    BvcL2bTse,
    NeuralAes,
}

/// Execution runtime used to load and execute a voice model.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum ModelRuntime {
    Builtin,
    Tract,
    OnnxRuntime,
    Rnnoise,
}

/// Artifact packaging format verified by SHA-256 prior to loading.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum ModelFormat {
    Builtin,
    TarGz,
    Onnx,
    RawWeights,
}

/// Model capability flags aligned 1:1 with `protocol/voice-models.schema.json`.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct ModelCapabilities {
    pub requires_far_end_ref: bool,
    pub requires_voiceprint: bool,
    pub emits_target_prob: bool,
    #[serde(default = "default_true")]
    pub supports_streaming: bool,
    #[serde(default)]
    pub requires_resampling_adapter: bool,
    #[serde(default = "default_true")]
    pub local_only: bool,
    #[serde(default)]
    pub bundled_builtin: bool,
}

/// Single voice model catalog entry aligned 1:1 with `protocol/voice-models.schema.json`.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct ModelEntry {
    pub id: String,
    pub display_name: String,
    pub family: String,
    pub tier: ModelTier,
    pub runtime: ModelRuntime,
    pub format: ModelFormat,
    pub license: String,
    pub size_bytes: u64,
    pub checksum_algorithm: String,
    pub sha256: String,
    pub mirror_urls: Vec<String>,
    pub sample_rate_hz: u32,
    pub hop_samples: u32,
    pub lookahead_samples: u32,
    pub min_client_version: String,
    pub capabilities: ModelCapabilities,
    #[serde(default)]
    pub deprecated: bool,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub notes: Option<String>,
}

/// Top-level voice model manifest aligned 1:1 with `protocol/voice-models.schema.json`.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct ModelManifest {
    pub schema_version: u32,
    pub generated_at: String,
    pub default_mirror_urls: Vec<String>,
    pub models: Vec<ModelEntry>,
}

/// Lifecycle state for a model tracked by [`ModelRegistry`].
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum ModelState {
    NotInstalled,
    Downloading,
    Verifying,
    Installed,
    Failed,
    Cancelled,
}

/// Progress snapshot emitted while downloading a model artifact.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
pub struct DownloadProgress {
    pub bytes_downloaded: u64,
    pub total_bytes: u64,
    pub attempt: u32,
    pub mirror_index: usize,
    pub mirror_count: usize,
}

/// Public status summary for a cataloged or installed model.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct ModelStatus {
    pub id: String,
    pub display_name: String,
    pub family: String,
    pub tier: ModelTier,
    pub runtime: ModelRuntime,
    pub format: ModelFormat,
    pub size_bytes: u64,
    pub sha256: String,
    pub state: ModelState,
    pub installed_bytes: u64,
    pub pin_count: usize,
    pub deprecated: bool,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub progress: Option<DownloadProgress>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub last_error_code: Option<String>,
}

/// Strictly redacted error type for [`ModelRegistry`] operations.
///
/// Error messages never echo raw URL query strings, embedded credentials,
/// or absolute user home paths.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum ModelRegistryError {
    InvalidManifest(&'static str),
    NotFound,
    ChecksumMismatch,
    SizeMismatch,
    MirrorExhausted,
    CacheQuotaExceeded,
    ModelInUse,
    Cancelled,
    PathTraversal,
    IoError(&'static str),
}

impl ModelRegistryError {
    /// Returns the canonical machine-readable redacted error code.
    pub fn code(&self) -> &'static str {
        match self {
            Self::InvalidManifest(_) => "invalid_manifest",
            Self::NotFound => "not_found",
            Self::ChecksumMismatch => "checksum_mismatch",
            Self::SizeMismatch => "size_mismatch",
            Self::MirrorExhausted => "mirror_exhausted",
            Self::CacheQuotaExceeded => "cache_quota_exceeded",
            Self::ModelInUse => "model_in_use",
            Self::Cancelled => "cancelled",
            Self::PathTraversal => "path_traversal",
            Self::IoError(_) => "io_error",
        }
    }
}

impl fmt::Display for ModelRegistryError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            Self::InvalidManifest(reason) => write!(f, "invalid voice model manifest: {reason}"),
            Self::NotFound => f.write_str("requested voice model was not found"),
            Self::ChecksumMismatch => f.write_str("voice model SHA-256 verification failed"),
            Self::SizeMismatch => f.write_str("voice model byte length did not match manifest"),
            Self::MirrorExhausted => f.write_str("all configured model mirrors failed"),
            Self::CacheQuotaExceeded => f.write_str("voice model cache quota exceeded"),
            Self::ModelInUse => {
                f.write_str("voice model is actively pinned and cannot be uninstalled")
            }
            Self::Cancelled => f.write_str("voice model download was cancelled"),
            Self::PathTraversal => f.write_str("invalid path or identifier rejected"),
            Self::IoError(context) => write!(f, "model registry I/O error: {context}"),
        }
    }
}

impl std::error::Error for ModelRegistryError {}

// ============================================================================
// Pure-Rust FIPS 180-4 Incremental SHA-256
// ============================================================================

const SHA256_H0: [u32; 8] = [
    0x6a09_e667,
    0xbb67_ae85,
    0x3c6e_f372,
    0xa54f_f53a,
    0x510e_527f,
    0x9b05_688c,
    0x1f83_d9ab,
    0x5be0_cd19,
];

const SHA256_K: [u32; 64] = [
    0x428a_2f98,
    0x7137_4491,
    0xb5c0_fbcf,
    0xe9b5_dba5,
    0x3956_c25b,
    0x59f1_11f1,
    0x923f_82a4,
    0xab1c_5ed5,
    0xd807_aa98,
    0x1283_5b01,
    0x2431_85be,
    0x550c_7dc3,
    0x72be_5d74,
    0x80de_b1fe,
    0x9bdc_06a7,
    0xc19b_f174,
    0xe49b_69c1,
    0xefbe_4786,
    0x0fc1_9dc6,
    0x240c_a1cc,
    0x2de9_2c6f,
    0x4a74_84aa,
    0x5cb0_a9dc,
    0x76f9_88da,
    0x983e_5152,
    0xa831_c66d,
    0xb003_27c8,
    0xbf59_7fc7,
    0xc6e0_0bf3,
    0xd5a7_9147,
    0x06ca_6351,
    0x1429_2967,
    0x27b7_0a85,
    0x2e1b_2138,
    0x4d2c_6dfc,
    0x5338_0d13,
    0x650a_7354,
    0x766a_0abb,
    0x81c2_c92e,
    0x9272_2c85,
    0xa2bf_e8a1,
    0xa81a_664b,
    0xc24b_8b70,
    0xc76c_51a3,
    0xd192_e819,
    0xd699_0624,
    0xf40e_3585,
    0x106a_a070,
    0x19a4_c116,
    0x1e37_6c08,
    0x2748_774c,
    0x34b0_bcb5,
    0x391c_0cb3,
    0x4ed8_aa4a,
    0x5b9c_ca4f,
    0x682e_6ff3,
    0x748f_82ee,
    0x78a5_636f,
    0x84c8_7814,
    0x8cc7_0208,
    0x90be_fffa,
    0xa450_6ceb,
    0xbef9_a3f7,
    0xc671_78f2,
];

/// Pure-Rust FIPS 180-4 incremental SHA-256 hasher (zero external crypto crates).
#[derive(Debug, Clone)]
pub struct Sha256 {
    state: [u32; 8],
    buffer: [u8; 64],
    buffer_len: usize,
    total_len_bytes: u64,
}

impl Default for Sha256 {
    fn default() -> Self {
        Self::new()
    }
}

impl Sha256 {
    /// Creates a new SHA-256 hasher initialized to the FIPS 180-4 IV.
    pub fn new() -> Self {
        Self {
            state: SHA256_H0,
            buffer: [0u8; 64],
            buffer_len: 0,
            total_len_bytes: 0,
        }
    }

    /// Feeds `data` into the running SHA-256 state.
    pub fn update(&mut self, mut data: &[u8]) {
        self.total_len_bytes = self.total_len_bytes.wrapping_add(data.len() as u64);

        if self.buffer_len > 0 {
            let take = (64 - self.buffer_len).min(data.len());
            self.buffer[self.buffer_len..self.buffer_len + take].copy_from_slice(&data[..take]);
            self.buffer_len += take;
            data = &data[take..];

            if self.buffer_len == 64 {
                let block = self.buffer;
                Self::compress(&mut self.state, &block);
                self.buffer_len = 0;
            }
        }

        while data.len() >= 64 {
            let mut block = [0u8; 64];
            block.copy_from_slice(&data[..64]);
            Self::compress(&mut self.state, &block);
            data = &data[64..];
        }

        if !data.is_empty() {
            self.buffer[..data.len()].copy_from_slice(data);
            self.buffer_len = data.len();
        }
    }

    /// Finalizes the digest and returns the 32-byte raw SHA-256 output.
    pub fn finalize(mut self) -> [u8; 32] {
        let bit_len = (self.total_len_bytes as u128).wrapping_mul(8);
        self.buffer[self.buffer_len] = 0x80;
        self.buffer_len += 1;

        if self.buffer_len > 56 {
            self.buffer[self.buffer_len..64].fill(0);
            let block = self.buffer;
            Self::compress(&mut self.state, &block);
            self.buffer.fill(0);
        } else {
            self.buffer[self.buffer_len..56].fill(0);
        }

        self.buffer[56..64].copy_from_slice(&(bit_len as u64).to_be_bytes());
        let final_block = self.buffer;
        Self::compress(&mut self.state, &final_block);

        let mut digest = [0u8; 32];
        for (i, word) in self.state.iter().enumerate() {
            digest[i * 4..(i + 1) * 4].copy_from_slice(&word.to_be_bytes());
        }
        digest
    }

    /// Finalizes the digest and formats it as a 64-character lowercase hex string.
    pub fn finalize_hex(self) -> String {
        encode_lower_hex(&self.finalize())
    }

    fn compress(state: &mut [u32; 8], block: &[u8; 64]) {
        let mut w = [0u32; 64];
        for (i, slot) in w.iter_mut().take(16).enumerate() {
            let base = i * 4;
            *slot = u32::from_be_bytes([
                block[base],
                block[base + 1],
                block[base + 2],
                block[base + 3],
            ]);
        }
        for i in 16..64 {
            let s0 = w[i - 15].rotate_right(7) ^ w[i - 15].rotate_right(18) ^ (w[i - 15] >> 3);
            let s1 = w[i - 2].rotate_right(17) ^ w[i - 2].rotate_right(19) ^ (w[i - 2] >> 10);
            w[i] = w[i - 16]
                .wrapping_add(s0)
                .wrapping_add(w[i - 7])
                .wrapping_add(s1);
        }

        let [mut a, mut b, mut c, mut d, mut e, mut f, mut g, mut h] = *state;

        for i in 0..64 {
            let s1 = e.rotate_right(6) ^ e.rotate_right(11) ^ e.rotate_right(25);
            let ch = (e & f) ^ ((!e) & g);
            let temp1 = h
                .wrapping_add(s1)
                .wrapping_add(ch)
                .wrapping_add(SHA256_K[i])
                .wrapping_add(w[i]);
            let s0 = a.rotate_right(2) ^ a.rotate_right(13) ^ a.rotate_right(22);
            let maj = (a & b) ^ (a & c) ^ (b & c);
            let temp2 = s0.wrapping_add(maj);

            h = g;
            g = f;
            f = e;
            e = d.wrapping_add(temp1);
            d = c;
            c = b;
            b = a;
            a = temp1.wrapping_add(temp2);
        }

        state[0] = state[0].wrapping_add(a);
        state[1] = state[1].wrapping_add(b);
        state[2] = state[2].wrapping_add(c);
        state[3] = state[3].wrapping_add(d);
        state[4] = state[4].wrapping_add(e);
        state[5] = state[5].wrapping_add(f);
        state[6] = state[6].wrapping_add(g);
        state[7] = state[7].wrapping_add(h);
    }
}

fn encode_lower_hex(bytes: &[u8]) -> String {
    const HEX: &[u8; 16] = b"0123456789abcdef";
    let mut out = String::with_capacity(bytes.len() * 2);
    for &b in bytes {
        out.push(HEX[(b >> 4) as usize] as char);
        out.push(HEX[(b & 0x0f) as usize] as char);
    }
    out
}

/// Computes the raw 32-byte SHA-256 digest of `data`.
pub fn sha256_bytes(data: &[u8]) -> [u8; 32] {
    let mut hasher = Sha256::new();
    hasher.update(data);
    hasher.finalize()
}

/// Computes the 64-character lowercase hexadecimal SHA-256 digest of `data`.
pub fn sha256_hex(data: &[u8]) -> String {
    let mut hasher = Sha256::new();
    hasher.update(data);
    hasher.finalize_hex()
}

/// Constant-time byte-slice comparison (no early exit on mismatch).
pub fn constant_time_eq(a: &[u8], b: &[u8]) -> bool {
    if a.len() != b.len() {
        return false;
    }
    let mut diff: u8 = 0;
    for (&x, &y) in a.iter().zip(b.iter()) {
        diff |= x ^ y;
    }
    diff == 0
}

/// Validates that both strings are 64-char lowercase hex SHA-256 digests and
/// compares them in constant time.
pub fn verify_sha256_hex(actual_hex: &str, expected_hex: &str) -> bool {
    if !is_valid_sha256_hex(actual_hex) || !is_valid_sha256_hex(expected_hex) {
        return false;
    }
    constant_time_eq(actual_hex.as_bytes(), expected_hex.as_bytes())
}

/// Computes the SHA-256 digest of the file at `path` and verifies it in constant
/// time against `expected_sha256_hex`.
pub fn verify_sha256_file(
    path: &Path,
    expected_sha256_hex: &str,
) -> Result<(), ModelRegistryError> {
    if !is_valid_sha256_hex(expected_sha256_hex) {
        return Err(ModelRegistryError::InvalidManifest(
            "expected sha256 must be 64 lowercase hex characters",
        ));
    }
    let meta = fs::symlink_metadata(path).map_err(map_io_err)?;
    if meta.file_type().is_symlink() {
        return Err(ModelRegistryError::PathTraversal);
    }
    if !meta.file_type().is_file() {
        return Err(ModelRegistryError::IoError("target is not a regular file"));
    }

    let mut file = File::open(path).map_err(map_io_err)?;
    let mut hasher = Sha256::new();
    let mut buf = [0u8; IO_BUFFER_SIZE];
    loop {
        let n = file
            .read(&mut buf)
            .map_err(|_| ModelRegistryError::IoError("failed reading file for SHA-256"))?;
        if n == 0 {
            break;
        }
        hasher.update(&buf[..n]);
    }
    let actual = hasher.finalize_hex();
    if verify_sha256_hex(&actual, expected_sha256_hex) {
        Ok(())
    } else {
        Err(ModelRegistryError::ChecksumMismatch)
    }
}

fn map_io_err(err: io::Error) -> ModelRegistryError {
    match err.kind() {
        io::ErrorKind::NotFound => ModelRegistryError::NotFound,
        _ => ModelRegistryError::IoError("filesystem operation failed"),
    }
}

// ============================================================================
// Manifest & Identifier Validation
// ============================================================================

fn contains_control_chars(s: &str) -> bool {
    s.bytes().any(|b| b <= 0x1F || b == 0x7F)
}

fn is_slug_pattern(s: &str, min_len: usize, max_len: usize) -> bool {
    if s.len() < min_len || s.len() > max_len {
        return false;
    }
    let bytes = s.as_bytes();
    let is_alnum = |b: u8| b.is_ascii_lowercase() || b.is_ascii_digit();
    let is_sep = |b: u8| matches!(b, b'.' | b'_' | b'-');

    if !is_alnum(bytes[0]) || !is_alnum(bytes[bytes.len() - 1]) {
        return false;
    }

    let mut prev_sep = false;
    for &b in bytes {
        if is_alnum(b) {
            prev_sep = false;
        } else if is_sep(b) {
            if prev_sep {
                return false;
            }
            prev_sep = true;
        } else {
            return false;
        }
    }
    true
}

/// Validates a canonical filesystem-safe model ID (`^[a-z0-9]+(?:[._-][a-z0-9]+)*$`,
/// length 3..=96, rejecting path traversal, slashes, backslashes, NUL, and whitespace).
pub fn is_valid_model_id(id: &str) -> bool {
    if id.contains('/')
        || id.contains('\\')
        || id.contains("..")
        || id.contains('\0')
        || id.bytes().any(|b| b.is_ascii_whitespace())
    {
        return false;
    }
    is_slug_pattern(id, 3, 96)
}

/// Validates a normalized model family identifier (`^[a-z0-9]+(?:[._-][a-z0-9]+)*$`,
/// length 2..=64).
pub fn is_valid_model_family(family: &str) -> bool {
    is_slug_pattern(family, 2, 64)
}

/// Validates an exact 64-character lowercase hexadecimal SHA-256 digest.
pub fn is_valid_sha256_hex(hex: &str) -> bool {
    hex.len() == 64 && hex.bytes().all(|b| matches!(b, b'0'..=b'9' | b'a'..=b'f'))
}

/// Validates an HTTPS-only mirror URL with no embedded userinfo, whitespace, or control chars.
pub fn is_valid_https_mirror_url(url: &str) -> bool {
    if url.len() < 10 || url.len() > 2048 || contains_control_chars(url) {
        return false;
    }
    if url.chars().any(char::is_whitespace) {
        return false;
    }
    let Some(rest) = url.strip_prefix("https://") else {
        return false;
    };
    if rest.is_empty() {
        return false;
    }

    let authority_end = rest.find(['/', '?', '#']).unwrap_or(rest.len());
    let authority = &rest[..authority_end];
    if authority.is_empty() || authority.contains('@') {
        return false;
    }

    let (host, port_opt) = match authority.rfind(':') {
        Some(idx) => (&authority[..idx], Some(&authority[idx + 1..])),
        None => (authority, None),
    };

    if let Some(port_str) = port_opt {
        if port_str.is_empty()
            || port_str.len() > 5
            || !port_str.bytes().all(|b| b.is_ascii_digit())
        {
            return false;
        }
        let Ok(port) = port_str.parse::<u16>() else {
            return false;
        };
        if port == 0 {
            return false;
        }
    }

    if host.is_empty() || host.contains(':') {
        return false;
    }

    for label in host.split('.') {
        if label.is_empty() || label.len() > 63 {
            return false;
        }
        let b = label.as_bytes();
        if !b[0].is_ascii_alphanumeric() || !b[b.len() - 1].is_ascii_alphanumeric() {
            return false;
        }
        if !b.iter().all(|c| c.is_ascii_alphanumeric() || *c == b'-') {
            return false;
        }
    }

    true
}

/// Validates a Semantic Version 2.0.0 string (`minLength: 5`, `maxLength: 64`).
pub fn is_valid_semver(version: &str) -> bool {
    if version.len() < 5 || version.len() > 64 || !version.is_ascii() {
        return false;
    }
    let (without_build, build) = match version.split_once('+') {
        Some((l, r)) => (l, Some(r)),
        None => (version, None),
    };
    if let Some(b) = build {
        if !is_valid_semver_identifiers(b) {
            return false;
        }
    }
    let (core, pre) = match without_build.split_once('-') {
        Some((l, r)) => (l, Some(r)),
        None => (without_build, None),
    };
    if let Some(p) = pre {
        if !is_valid_semver_identifiers(p) {
            return false;
        }
    }
    let mut parts = core.split('.');
    let (Some(major), Some(minor), Some(patch), None) =
        (parts.next(), parts.next(), parts.next(), parts.next())
    else {
        return false;
    };
    is_valid_semver_num(major) && is_valid_semver_num(minor) && is_valid_semver_num(patch)
}

fn is_valid_semver_num(s: &str) -> bool {
    if s.is_empty() || !s.bytes().all(|b| b.is_ascii_digit()) {
        return false;
    }
    s.len() == 1 || !s.starts_with('0')
}

fn is_valid_semver_identifiers(s: &str) -> bool {
    if s.is_empty() {
        return false;
    }
    s.split('.').all(|part| {
        !part.is_empty() && part.bytes().all(|b| b.is_ascii_alphanumeric() || b == b'-')
    })
}

pub(crate) fn is_valid_rfc3339_datetime(ts: &str) -> bool {
    // Minimum: YYYY-MM-DDTHH:MM:SSZ (20 bytes)
    if ts.len() < 20 || !ts.is_ascii() {
        return false;
    }
    let b = ts.as_bytes();
    if b[4] != b'-'
        || b[7] != b'-'
        || !matches!(b[10], b'T' | b't')
        || b[13] != b':'
        || b[16] != b':'
    {
        return false;
    }
    let parse_u8 = |slice: &[u8]| -> Option<u8> {
        if slice.iter().all(u8::is_ascii_digit) {
            std::str::from_utf8(slice).ok()?.parse().ok()
        } else {
            None
        }
    };
    if !b[0..4].iter().all(u8::is_ascii_digit) {
        return false;
    }
    let Some(month) = parse_u8(&b[5..7]) else {
        return false;
    };
    let Some(day) = parse_u8(&b[8..10]) else {
        return false;
    };
    let Some(hour) = parse_u8(&b[11..13]) else {
        return false;
    };
    let Some(min) = parse_u8(&b[14..16]) else {
        return false;
    };
    let Some(sec) = parse_u8(&b[17..19]) else {
        return false;
    };
    if !(1..=12).contains(&month) || !(1..=31).contains(&day) || hour > 23 || min > 59 || sec > 60 {
        return false;
    }
    let mut rest = &b[19..];
    if rest.first() == Some(&b'.') {
        rest = &rest[1..];
        let frac_len = rest.iter().take_while(|c| c.is_ascii_digit()).count();
        if frac_len == 0 {
            return false;
        }
        rest = &rest[frac_len..];
    }
    if rest == b"Z" || rest == b"z" {
        return true;
    }
    if rest.len() == 6 && matches!(rest[0], b'+' | b'-') && rest[3] == b':' {
        let Some(tz_h) = parse_u8(&rest[1..3]) else {
            return false;
        };
        let Some(tz_m) = parse_u8(&rest[4..6]) else {
            return false;
        };
        return tz_h <= 23 && tz_m <= 59;
    }
    false
}

/// Parses and strictly validates a JSON voice model manifest against
/// `protocol/voice-models.schema.json`.
pub fn parse_and_validate_manifest_json(
    raw_json: &str,
) -> Result<ModelManifest, ModelRegistryError> {
    let manifest: ModelManifest = serde_json::from_str(raw_json).map_err(|_| {
        ModelRegistryError::InvalidManifest("malformed JSON or unknown/missing fields")
    })?;
    validate_manifest(&manifest)?;
    Ok(manifest)
}

/// Strictly validates a [`ModelManifest`] against all ADR 0006 & schema invariants.
pub fn validate_manifest(manifest: &ModelManifest) -> Result<(), ModelRegistryError> {
    if manifest.schema_version != MODEL_MANIFEST_SCHEMA_VERSION {
        return Err(ModelRegistryError::InvalidManifest(
            "schema_version must be 1",
        ));
    }
    if !is_valid_rfc3339_datetime(&manifest.generated_at) {
        return Err(ModelRegistryError::InvalidManifest(
            "generated_at must be a valid RFC 3339 timestamp",
        ));
    }
    validate_mirror_url_list(&manifest.default_mirror_urls)?;

    if manifest.models.is_empty() || manifest.models.len() > MAX_MANIFEST_MODELS {
        return Err(ModelRegistryError::InvalidManifest(
            "models array must contain between 1 and 128 entries",
        ));
    }

    let mut seen_ids = HashSet::with_capacity(manifest.models.len());
    for entry in &manifest.models {
        validate_model_entry(entry)?;
        if !seen_ids.insert(entry.id.as_str()) {
            return Err(ModelRegistryError::InvalidManifest(
                "duplicate model id in manifest",
            ));
        }
    }
    Ok(())
}

fn validate_mirror_url_list(urls: &[String]) -> Result<(), ModelRegistryError> {
    if urls.is_empty() || urls.len() > MAX_MIRROR_URLS {
        return Err(ModelRegistryError::InvalidManifest(
            "mirror_urls must contain between 1 and 16 unique HTTPS URLs",
        ));
    }
    let mut seen = HashSet::with_capacity(urls.len());
    for url in urls {
        if !is_valid_https_mirror_url(url) {
            return Err(ModelRegistryError::InvalidManifest(
                "mirror URL must be HTTPS without embedded userinfo or whitespace",
            ));
        }
        if !seen.insert(url.as_str()) {
            return Err(ModelRegistryError::InvalidManifest(
                "mirror_urls must not contain duplicate entries",
            ));
        }
    }
    Ok(())
}

/// Strictly validates a single [`ModelEntry`].
pub fn validate_model_entry(entry: &ModelEntry) -> Result<(), ModelRegistryError> {
    if !is_valid_model_id(&entry.id) {
        return Err(ModelRegistryError::PathTraversal);
    }
    if entry.display_name.trim().is_empty()
        || entry.display_name.len() > 128
        || contains_control_chars(&entry.display_name)
    {
        return Err(ModelRegistryError::InvalidManifest(
            "display_name must be 1..=128 printable characters",
        ));
    }
    if !is_valid_model_family(&entry.family) {
        return Err(ModelRegistryError::InvalidManifest(
            "family must match canonical slug format",
        ));
    }
    if entry.license.trim().is_empty()
        || entry.license.len() > 64
        || contains_control_chars(&entry.license)
    {
        return Err(ModelRegistryError::InvalidManifest(
            "license must be a non-empty SPDX identifier",
        ));
    }
    if entry.size_bytes > MAX_MODEL_BYTES {
        return Err(ModelRegistryError::InvalidManifest(
            "size_bytes exceeds 512 MiB safety ceiling",
        ));
    }
    if entry.format != ModelFormat::Builtin && entry.size_bytes == 0 {
        return Err(ModelRegistryError::InvalidManifest(
            "downloadable model entry must have size_bytes > 0",
        ));
    }
    if entry.checksum_algorithm != REQUIRED_CHECKSUM_ALGORITHM {
        return Err(ModelRegistryError::InvalidManifest(
            "checksum_algorithm must be 'sha256'",
        ));
    }
    if !is_valid_sha256_hex(&entry.sha256) {
        return Err(ModelRegistryError::InvalidManifest(
            "sha256 must be 64 lowercase hexadecimal characters",
        ));
    }
    validate_mirror_url_list(&entry.mirror_urls)?;

    if entry.sample_rate_hz != REQUIRED_SAMPLE_RATE_HZ {
        return Err(ModelRegistryError::InvalidManifest(
            "sample_rate_hz must be 48000",
        ));
    }
    if entry.hop_samples == 0 || entry.hop_samples > MAX_HOP_SAMPLES {
        return Err(ModelRegistryError::InvalidManifest(
            "hop_samples must be in 1..=4800",
        ));
    }
    if entry.lookahead_samples > MAX_LOOKAHEAD_SAMPLES {
        return Err(ModelRegistryError::InvalidManifest(
            "lookahead_samples must be in 0..=9600",
        ));
    }
    if !is_valid_semver(&entry.min_client_version) {
        return Err(ModelRegistryError::InvalidManifest(
            "min_client_version must be valid SemVer 2.0.0",
        ));
    }
    if let Some(notes) = &entry.notes {
        if notes.len() > 1024 || contains_control_chars(notes) {
            return Err(ModelRegistryError::InvalidManifest(
                "notes must be <= 1024 printable characters",
            ));
        }
    }
    Ok(())
}

// ============================================================================
// Pluggable Transport Trait & Bounded Hashing Writer
// ============================================================================

/// Pluggable byte transport for downloading model artifacts from candidate HTTPS
/// mirror URLs without coupling `mumbo-core` to any HTTP/TLS crate.
pub trait ModelByteFetcher {
    /// Streams artifact bytes from `url` into `writer`, polling `cancel`
    /// cooperatively and reporting cumulative downloaded bytes to `on_progress`.
    fn fetch_to_writer(
        &self,
        url: &str,
        writer: &mut dyn Write,
        cancel: &AtomicBool,
        on_progress: &mut dyn FnMut(u64),
    ) -> Result<u64, ModelRegistryError>;
}

struct BoundedHashingWriter<'a, W: Write> {
    inner: W,
    hasher: Sha256,
    written: u64,
    max_bytes: u64,
    cancel: &'a AtomicBool,
    overflowed: bool,
    cancelled: bool,
}

impl<'a, W: Write> BoundedHashingWriter<'a, W> {
    fn new(inner: W, max_bytes: u64, cancel: &'a AtomicBool) -> Self {
        Self {
            inner,
            hasher: Sha256::new(),
            written: 0,
            max_bytes,
            cancel,
            overflowed: false,
            cancelled: false,
        }
    }

    fn finish(self) -> (W, u64, String) {
        (self.inner, self.written, self.hasher.finalize_hex())
    }
}

impl<W: Write> Write for BoundedHashingWriter<'_, W> {
    fn write(&mut self, buf: &[u8]) -> io::Result<usize> {
        if self.cancel.load(Ordering::Relaxed) {
            self.cancelled = true;
            return Err(io::Error::new(io::ErrorKind::Interrupted, "cancelled"));
        }
        let next = self.written.saturating_add(buf.len() as u64);
        if next > self.max_bytes {
            self.overflowed = true;
            return Err(io::Error::new(
                io::ErrorKind::InvalidData,
                "model stream exceeded expected size",
            ));
        }
        self.inner.write_all(buf)?;
        self.hasher.update(buf);
        self.written = next;
        Ok(buf.len())
    }

    fn flush(&mut self) -> io::Result<()> {
        self.inner.flush()
    }
}

/// RAII guard that removes a `.part` temporary file unless explicitly disarmed.
struct TempFileGuard {
    path: Option<PathBuf>,
}

impl TempFileGuard {
    fn new(path: PathBuf) -> Self {
        Self { path: Some(path) }
    }

    fn disarm(&mut self) {
        self.path = None;
    }
}

impl Drop for TempFileGuard {
    fn drop(&mut self) {
        if let Some(path) = self.path.take() {
            let _ = fs::remove_file(path);
        }
    }
}

// ============================================================================
// Persistent Index & Registry Implementation
// ============================================================================

#[derive(Debug, Clone, Serialize, Deserialize)]
struct InstalledRecord {
    model_id: String,
    sha256: String,
    size_bytes: u64,
    relative_path: String,
    last_used_seq: u64,
}

#[derive(Debug, Clone, Default, Serialize, Deserialize)]
struct RegistryIndex {
    schema_version: u32,
    lru_clock: u64,
    installed: Vec<InstalledRecord>,
}

/// Offline-testable, zero-heavy-dependency on-demand voice model registry.
pub struct ModelRegistry {
    cache_dir: PathBuf,
    max_cache_bytes: u64,
    mirror_override_urls: Vec<String>,
    max_retries_per_mirror: u32,
    manifest: Option<ModelManifest>,
    entries_by_id: HashMap<String, ModelEntry>,
    installed: HashMap<String, InstalledRecord>,
    states: HashMap<String, ModelState>,
    progress: HashMap<String, DownloadProgress>,
    last_errors: HashMap<String, String>,
    pins: HashMap<String, usize>,
    lru_clock: u64,
}

impl ModelRegistry {
    /// Creates or opens a [`ModelRegistry`] backed by `cache_dir` with a byte quota
    /// of `max_cache_bytes`.
    pub fn new(
        cache_dir: impl AsRef<Path>,
        max_cache_bytes: u64,
    ) -> Result<Self, ModelRegistryError> {
        let cache_dir = cache_dir.as_ref().to_path_buf();
        validate_cache_dir_path(&cache_dir)?;

        if cache_dir.exists() {
            let meta = fs::symlink_metadata(&cache_dir).map_err(map_io_err)?;
            if meta.file_type().is_symlink() {
                return Err(ModelRegistryError::PathTraversal);
            }
            if !meta.file_type().is_dir() {
                return Err(ModelRegistryError::IoError(
                    "cache directory path is not a directory",
                ));
            }
        } else {
            fs::create_dir_all(&cache_dir)
                .map_err(|_| ModelRegistryError::IoError("failed creating cache directory"))?;
        }

        let mut registry = Self {
            cache_dir,
            max_cache_bytes,
            mirror_override_urls: Vec::new(),
            max_retries_per_mirror: DEFAULT_MAX_RETRIES_PER_MIRROR,
            manifest: None,
            entries_by_id: HashMap::new(),
            installed: HashMap::new(),
            states: HashMap::new(),
            progress: HashMap::new(),
            last_errors: HashMap::new(),
            pins: HashMap::new(),
            lru_clock: 0,
        };
        registry.load_index_if_present()?;
        Ok(registry)
    }

    /// Returns the configured cache directory.
    pub fn cache_dir(&self) -> &Path {
        &self.cache_dir
    }

    /// Returns the configured maximum cache size in bytes.
    pub fn max_cache_bytes(&self) -> u64 {
        self.max_cache_bytes
    }

    /// Returns total disk bytes currently occupied by installed models.
    pub fn used_cache_bytes(&self) -> u64 {
        self.installed
            .values()
            .fold(0u64, |acc, rec| acc.saturating_add(rec.size_bytes))
    }

    /// Sets optional user-configured HTTPS mirror override URLs tried before
    /// manifest `mirror_urls`.
    pub fn set_mirror_override_urls(
        &mut self,
        urls: Vec<String>,
    ) -> Result<(), ModelRegistryError> {
        if urls.len() > MAX_MIRROR_URLS {
            return Err(ModelRegistryError::InvalidManifest(
                "too many mirror override URLs",
            ));
        }
        let mut seen = HashSet::with_capacity(urls.len());
        for url in &urls {
            if !is_valid_https_mirror_url(url) {
                return Err(ModelRegistryError::InvalidManifest(
                    "mirror override URL must be HTTPS without embedded userinfo",
                ));
            }
            if !seen.insert(url.as_str()) {
                return Err(ModelRegistryError::InvalidManifest(
                    "duplicate mirror override URL",
                ));
            }
        }
        self.mirror_override_urls = urls;
        Ok(())
    }

    /// Configures bounded retry attempts per mirror (clamped to `>= 1`).
    pub fn set_max_retries_per_mirror(&mut self, retries: u32) {
        self.max_retries_per_mirror = retries.max(1);
    }

    /// Parses, validates, and activates a voice model manifest JSON payload.
    pub fn load_manifest_json(&mut self, raw_json: &str) -> Result<(), ModelRegistryError> {
        let manifest = parse_and_validate_manifest_json(raw_json)?;
        self.load_manifest(manifest)
    }

    /// Validates and activates a [`ModelManifest`].
    pub fn load_manifest(&mut self, manifest: ModelManifest) -> Result<(), ModelRegistryError> {
        validate_manifest(&manifest)?;
        self.entries_by_id.clear();
        for entry in &manifest.models {
            self.entries_by_id.insert(entry.id.clone(), entry.clone());
            let installed_matches = self.installed.get(&entry.id).is_some_and(|rec| {
                rec.sha256 == entry.sha256 && rec.size_bytes == entry.size_bytes
            });
            if installed_matches {
                self.states.insert(entry.id.clone(), ModelState::Installed);
            } else {
                self.states
                    .entry(entry.id.clone())
                    .or_insert(ModelState::NotInstalled);
            }
        }
        self.manifest = Some(manifest);
        Ok(())
    }

    /// Returns the currently loaded manifest, if any.
    pub fn manifest(&self) -> Option<&ModelManifest> {
        self.manifest.as_ref()
    }

    /// Returns the catalog entry for `model_id`, if present.
    pub fn get_entry(&self, model_id: &str) -> Option<&ModelEntry> {
        self.entries_by_id.get(model_id)
    }

    /// Resolves ordered candidate download URLs for `model_id`, prepending any
    /// configured `mirror_override_urls` before the entry's `mirror_urls`.
    pub fn resolve_candidate_urls(
        &self,
        model_id: &str,
    ) -> Result<Vec<String>, ModelRegistryError> {
        if !is_valid_model_id(model_id) {
            return Err(ModelRegistryError::PathTraversal);
        }
        let entry = self
            .entries_by_id
            .get(model_id)
            .ok_or(ModelRegistryError::NotFound)?;

        let artifact_filename = entry
            .mirror_urls
            .first()
            .and_then(|u| extract_url_filename(u));

        let mut candidates =
            Vec::with_capacity(self.mirror_override_urls.len() + entry.mirror_urls.len());
        let mut seen = HashSet::new();

        for override_url in &self.mirror_override_urls {
            let resolved = if override_url.ends_with('/') {
                if let Some(filename) = artifact_filename {
                    format!("{override_url}{filename}")
                } else {
                    override_url.clone()
                }
            } else {
                override_url.clone()
            };
            if is_valid_https_mirror_url(&resolved) && seen.insert(resolved.clone()) {
                candidates.push(resolved);
            }
        }

        for url in &entry.mirror_urls {
            if seen.insert(url.clone()) {
                candidates.push(url.clone());
            }
        }

        Ok(candidates)
    }

    /// Lists status snapshots for all models in the loaded manifest (in manifest order).
    pub fn list_statuses(&self) -> Vec<ModelStatus> {
        let Some(manifest) = &self.manifest else {
            return Vec::new();
        };
        manifest
            .models
            .iter()
            .filter_map(|entry| self.get_status(&entry.id).ok())
            .collect()
    }

    /// Returns the current status snapshot for `model_id`.
    pub fn get_status(&self, model_id: &str) -> Result<ModelStatus, ModelRegistryError> {
        if !is_valid_model_id(model_id) {
            return Err(ModelRegistryError::PathTraversal);
        }
        let entry = self
            .entries_by_id
            .get(model_id)
            .ok_or(ModelRegistryError::NotFound)?;
        let installed_bytes = self
            .installed
            .get(model_id)
            .filter(|rec| rec.sha256 == entry.sha256)
            .map_or(0, |rec| rec.size_bytes);
        let state = self
            .states
            .get(model_id)
            .copied()
            .unwrap_or(if installed_bytes > 0 {
                ModelState::Installed
            } else {
                ModelState::NotInstalled
            });
        Ok(ModelStatus {
            id: entry.id.clone(),
            display_name: entry.display_name.clone(),
            family: entry.family.clone(),
            tier: entry.tier,
            runtime: entry.runtime,
            format: entry.format,
            size_bytes: entry.size_bytes,
            sha256: entry.sha256.clone(),
            state,
            installed_bytes,
            pin_count: self.pin_count(model_id),
            deprecated: entry.deprecated,
            progress: self.progress.get(model_id).copied(),
            last_error_code: self.last_errors.get(model_id).cloned(),
        })
    }

    /// Returns the active pin refcount for `model_id`.
    pub fn pin_count(&self, model_id: &str) -> usize {
        self.pins.get(model_id).copied().unwrap_or(0)
    }

    /// Pins an installed model so active audio sessions cannot have its weights
    /// uninstalled or evicted by cache quota enforcement.
    pub fn pin(&mut self, model_id: &str) -> Result<usize, ModelRegistryError> {
        if !is_valid_model_id(model_id) {
            return Err(ModelRegistryError::PathTraversal);
        }
        if !self.installed.contains_key(model_id) {
            return Err(ModelRegistryError::NotFound);
        }
        self.touch_lru(model_id);
        let count = self.pins.entry(model_id.to_string()).or_insert(0);
        *count = count.saturating_add(1);
        Ok(*count)
    }

    /// Releases one pin reference on `model_id`.
    pub fn unpin(&mut self, model_id: &str) -> Result<usize, ModelRegistryError> {
        if !is_valid_model_id(model_id) {
            return Err(ModelRegistryError::PathTraversal);
        }
        let next = match self.pins.get_mut(model_id) {
            Some(count) if *count > 1 => {
                *count -= 1;
                *count
            }
            Some(_) => {
                self.pins.remove(model_id);
                0
            }
            None => 0,
        };
        Ok(next)
    }

    /// Installs a model atomically from an in-memory byte slice, verifying exact
    /// size, SHA-256 digest, and cache quota before promoting to `<cache_dir>/<id>/<sha256>.bin`.
    pub fn install_from_bytes(
        &mut self,
        model_id: &str,
        bytes: &[u8],
    ) -> Result<PathBuf, ModelRegistryError> {
        if !is_valid_model_id(model_id) {
            return Err(ModelRegistryError::PathTraversal);
        }
        let entry = self
            .entries_by_id
            .get(model_id)
            .cloned()
            .ok_or(ModelRegistryError::NotFound)?;

        self.states
            .insert(model_id.to_string(), ModelState::Verifying);

        if bytes.len() as u64 != entry.size_bytes {
            self.record_failure(model_id, &ModelRegistryError::SizeMismatch);
            return Err(ModelRegistryError::SizeMismatch);
        }

        let actual_hex = sha256_hex(bytes);
        if !verify_sha256_hex(&actual_hex, &entry.sha256) {
            self.record_failure(model_id, &ModelRegistryError::ChecksumMismatch);
            return Err(ModelRegistryError::ChecksumMismatch);
        }

        self.ensure_quota_for_install(model_id, entry.size_bytes)?;

        let (part_path, final_path) = self.prepare_install_paths(&entry)?;
        let mut guard = TempFileGuard::new(part_path.clone());
        let mut file = create_secure_temp_file(&part_path)?;
        file.write_all(bytes)
            .map_err(|_| ModelRegistryError::IoError("failed writing model bytes"))?;
        file.sync_all()
            .map_err(|_| ModelRegistryError::IoError("failed syncing model file"))?;
        drop(file);

        self.finalize_install(&entry, &part_path, &final_path, &mut guard)?;
        Ok(final_path)
    }

    /// Installs a model atomically from a pre-downloaded local file at `source_path`,
    /// streaming through a bounded SHA-256 verifier into a `.part` file before atomic rename.
    pub fn install_from_file(
        &mut self,
        model_id: &str,
        source_path: &Path,
    ) -> Result<PathBuf, ModelRegistryError> {
        if !is_valid_model_id(model_id) {
            return Err(ModelRegistryError::PathTraversal);
        }
        let entry = self
            .entries_by_id
            .get(model_id)
            .cloned()
            .ok_or(ModelRegistryError::NotFound)?;

        let src_meta = fs::symlink_metadata(source_path).map_err(map_io_err)?;
        if src_meta.file_type().is_symlink() {
            return Err(ModelRegistryError::PathTraversal);
        }
        if !src_meta.file_type().is_file() {
            return Err(ModelRegistryError::IoError(
                "source path is not a regular file",
            ));
        }
        if src_meta.len() != entry.size_bytes {
            self.record_failure(model_id, &ModelRegistryError::SizeMismatch);
            return Err(ModelRegistryError::SizeMismatch);
        }

        self.ensure_quota_for_install(model_id, entry.size_bytes)?;
        self.states
            .insert(model_id.to_string(), ModelState::Verifying);

        let (part_path, final_path) = self.prepare_install_paths(&entry)?;
        let mut guard = TempFileGuard::new(part_path.clone());
        let cancel = AtomicBool::new(false);

        let mut src = File::open(source_path).map_err(map_io_err)?;
        let dst = create_secure_temp_file(&part_path)?;
        let mut writer = BoundedHashingWriter::new(dst, entry.size_bytes, &cancel);

        let mut buf = [0u8; IO_BUFFER_SIZE];
        loop {
            let n = src
                .read(&mut buf)
                .map_err(|_| ModelRegistryError::IoError("failed reading source file"))?;
            if n == 0 {
                break;
            }
            if writer.write_all(&buf[..n]).is_err() {
                let err = if writer.overflowed {
                    ModelRegistryError::SizeMismatch
                } else {
                    ModelRegistryError::IoError("failed writing staged model file")
                };
                self.record_failure(model_id, &err);
                return Err(err);
            }
        }

        let (file, written, actual_hex) = writer.finish();
        if written != entry.size_bytes {
            self.record_failure(model_id, &ModelRegistryError::SizeMismatch);
            return Err(ModelRegistryError::SizeMismatch);
        }
        if !verify_sha256_hex(&actual_hex, &entry.sha256) {
            self.record_failure(model_id, &ModelRegistryError::ChecksumMismatch);
            return Err(ModelRegistryError::ChecksumMismatch);
        }
        file.sync_all()
            .map_err(|_| ModelRegistryError::IoError("failed syncing staged model file"))?;
        drop(file);

        self.finalize_install(&entry, &part_path, &final_path, &mut guard)?;
        Ok(final_path)
    }

    /// Downloads and atomically installs `model_id` using `fetcher`, supporting
    /// mirror overrides, bounded retry per mirror, deterministic mirror fallback,
    /// cooperative cancellation via `cancel`, and progress callbacks.
    pub fn download_and_install(
        &mut self,
        model_id: &str,
        fetcher: &dyn ModelByteFetcher,
        cancel: Arc<AtomicBool>,
        mut on_progress: Option<&mut dyn FnMut(DownloadProgress)>,
    ) -> Result<PathBuf, ModelRegistryError> {
        if !is_valid_model_id(model_id) {
            return Err(ModelRegistryError::PathTraversal);
        }
        let entry = self
            .entries_by_id
            .get(model_id)
            .cloned()
            .ok_or(ModelRegistryError::NotFound)?;

        if !self.can_fit_with_eviction(model_id, entry.size_bytes) {
            self.record_failure(model_id, &ModelRegistryError::CacheQuotaExceeded);
            return Err(ModelRegistryError::CacheQuotaExceeded);
        }

        let candidates = self.resolve_candidate_urls(model_id)?;
        if candidates.is_empty() {
            self.record_failure(model_id, &ModelRegistryError::MirrorExhausted);
            return Err(ModelRegistryError::MirrorExhausted);
        }

        let mirror_count = candidates.len();
        let retries = self.max_retries_per_mirror.max(1);
        let mut last_err = ModelRegistryError::MirrorExhausted;

        for (mirror_index, url) in candidates.iter().enumerate() {
            for attempt in 1..=retries {
                if cancel.load(Ordering::Relaxed) {
                    self.mark_cancelled(model_id);
                    return Err(ModelRegistryError::Cancelled);
                }

                self.states
                    .insert(model_id.to_string(), ModelState::Downloading);
                let initial_progress = DownloadProgress {
                    bytes_downloaded: 0,
                    total_bytes: entry.size_bytes,
                    attempt,
                    mirror_index,
                    mirror_count,
                };
                self.progress.insert(model_id.to_string(), initial_progress);
                if let Some(cb) = on_progress.as_deref_mut() {
                    cb(initial_progress);
                }

                let (part_path, final_path) = self.prepare_install_paths(&entry)?;
                let mut guard = TempFileGuard::new(part_path.clone());
                let dst = create_secure_temp_file(&part_path)?;
                let mut writer = BoundedHashingWriter::new(dst, entry.size_bytes, &cancel);

                let mut last_reported = 0u64;
                let mut forward_progress = |downloaded: u64| {
                    last_reported = downloaded;
                    let snapshot = DownloadProgress {
                        bytes_downloaded: downloaded,
                        total_bytes: entry.size_bytes,
                        attempt,
                        mirror_index,
                        mirror_count,
                    };
                    if let Some(cb) = on_progress.as_deref_mut() {
                        cb(snapshot);
                    }
                };

                let fetch_res =
                    fetcher.fetch_to_writer(url, &mut writer, &cancel, &mut forward_progress);

                if cancel.load(Ordering::Relaxed)
                    || writer.cancelled
                    || matches!(fetch_res, Err(ModelRegistryError::Cancelled))
                {
                    drop(writer);
                    drop(guard);
                    self.mark_cancelled(model_id);
                    return Err(ModelRegistryError::Cancelled);
                }

                if writer.overflowed {
                    drop(writer);
                    drop(guard);
                    last_err = ModelRegistryError::SizeMismatch;
                    self.last_errors
                        .insert(model_id.to_string(), last_err.code().to_string());
                    continue;
                }

                if let Err(err) = fetch_res {
                    drop(writer);
                    drop(guard);
                    last_err = err;
                    self.last_errors
                        .insert(model_id.to_string(), last_err.code().to_string());
                    continue;
                }

                self.states
                    .insert(model_id.to_string(), ModelState::Verifying);

                let (file, written, actual_hex) = writer.finish();
                let final_progress = DownloadProgress {
                    bytes_downloaded: written.max(last_reported),
                    total_bytes: entry.size_bytes,
                    attempt,
                    mirror_index,
                    mirror_count,
                };
                self.progress.insert(model_id.to_string(), final_progress);

                if written != entry.size_bytes {
                    drop(file);
                    drop(guard);
                    last_err = ModelRegistryError::SizeMismatch;
                    self.last_errors
                        .insert(model_id.to_string(), last_err.code().to_string());
                    continue;
                }

                if !verify_sha256_hex(&actual_hex, &entry.sha256) {
                    drop(file);
                    drop(guard);
                    last_err = ModelRegistryError::ChecksumMismatch;
                    self.last_errors
                        .insert(model_id.to_string(), last_err.code().to_string());
                    continue;
                }

                if let Err(err) = self.ensure_quota_for_install(model_id, entry.size_bytes) {
                    drop(file);
                    drop(guard);
                    self.record_failure(model_id, &err);
                    return Err(err);
                }

                file.sync_all()
                    .map_err(|_| ModelRegistryError::IoError("failed syncing downloaded file"))?;
                drop(file);

                self.finalize_install(&entry, &part_path, &final_path, &mut guard)?;
                return Ok(final_path);
            }
        }

        let _ = last_err;
        self.record_failure(model_id, &ModelRegistryError::MirrorExhausted);
        Err(ModelRegistryError::MirrorExhausted)
    }

    /// Uninstalls an installed model if it is not actively pinned.
    pub fn uninstall(&mut self, model_id: &str) -> Result<(), ModelRegistryError> {
        if !is_valid_model_id(model_id) {
            return Err(ModelRegistryError::PathTraversal);
        }
        if self.pin_count(model_id) > 0 {
            return Err(ModelRegistryError::ModelInUse);
        }
        let record = self
            .installed
            .remove(model_id)
            .ok_or(ModelRegistryError::NotFound)?;

        self.remove_installed_files(&record);
        self.states
            .insert(model_id.to_string(), ModelState::NotInstalled);
        self.progress.remove(model_id);
        self.last_errors.remove(model_id);
        self.save_index()?;
        Ok(())
    }

    /// Updates the cache size limit in bytes and evicts unpinned installed models
    /// in LRU order until usage fits within `max_cache_bytes`.
    ///
    /// Fails with [`ModelRegistryError::CacheQuotaExceeded`] without mutating the
    /// current limit if pinned models alone exceed `max_cache_bytes`.
    pub fn set_cache_limit(
        &mut self,
        max_cache_bytes: u64,
    ) -> Result<Vec<String>, ModelRegistryError> {
        let pinned_bytes = self.pinned_cache_bytes();
        if pinned_bytes > max_cache_bytes {
            return Err(ModelRegistryError::CacheQuotaExceeded);
        }
        self.max_cache_bytes = max_cache_bytes;
        let evicted = self.evict_lru_until(max_cache_bytes, None)?;
        Ok(evicted)
    }

    /// Resolves the verified local path for an installed model and updates its
    /// LRU timestamp. Optionally re-verifies the full SHA-256 digest on disk.
    pub fn resolved_model_path(
        &mut self,
        model_id: &str,
        verify_checksum: bool,
    ) -> Result<PathBuf, ModelRegistryError> {
        let path = self.resolved_model_path_readonly(model_id, verify_checksum)?;
        self.touch_lru(model_id);
        Ok(path)
    }

    /// Resolves the verified local path for an installed model without mutating
    /// LRU state (suitable for read-only / `const` C ABI queries).
    pub fn resolved_model_path_readonly(
        &self,
        model_id: &str,
        verify_checksum: bool,
    ) -> Result<PathBuf, ModelRegistryError> {
        if !is_valid_model_id(model_id) {
            return Err(ModelRegistryError::PathTraversal);
        }
        let record = self
            .installed
            .get(model_id)
            .ok_or(ModelRegistryError::NotFound)?;
        let path = self.cache_dir.join(&record.relative_path);
        let meta = fs::symlink_metadata(&path).map_err(map_io_err)?;
        if meta.file_type().is_symlink() {
            return Err(ModelRegistryError::PathTraversal);
        }
        if !meta.file_type().is_file() {
            return Err(ModelRegistryError::NotFound);
        }
        if meta.len() != record.size_bytes {
            return Err(ModelRegistryError::SizeMismatch);
        }
        if verify_checksum {
            verify_sha256_file(&path, &record.sha256)?;
        }
        Ok(path)
    }

    fn pinned_cache_bytes(&self) -> u64 {
        self.installed
            .iter()
            .filter(|(id, _)| self.pin_count(id) > 0)
            .fold(0u64, |acc, (_, rec)| acc.saturating_add(rec.size_bytes))
    }

    fn can_fit_with_eviction(&self, replacing_id: &str, incoming_bytes: u64) -> bool {
        if incoming_bytes > self.max_cache_bytes {
            return false;
        }
        let pinned_other_bytes = self
            .installed
            .iter()
            .filter(|(id, _)| id.as_str() != replacing_id && self.pin_count(id) > 0)
            .fold(0u64, |acc, (_, rec)| acc.saturating_add(rec.size_bytes));
        pinned_other_bytes.saturating_add(incoming_bytes) <= self.max_cache_bytes
    }

    fn ensure_quota_for_install(
        &mut self,
        incoming_id: &str,
        incoming_bytes: u64,
    ) -> Result<(), ModelRegistryError> {
        if !self.can_fit_with_eviction(incoming_id, incoming_bytes) {
            return Err(ModelRegistryError::CacheQuotaExceeded);
        }
        let existing_same_id_bytes = self
            .installed
            .get(incoming_id)
            .map_or(0, |rec| rec.size_bytes);
        let target_other_bytes = self.max_cache_bytes.saturating_sub(incoming_bytes);
        let current_other_bytes = self
            .used_cache_bytes()
            .saturating_sub(existing_same_id_bytes);
        if current_other_bytes > target_other_bytes {
            self.evict_lru_until(
                target_other_bytes.saturating_add(existing_same_id_bytes),
                Some(incoming_id),
            )?;
        }
        Ok(())
    }

    fn evict_lru_until(
        &mut self,
        target_bytes: u64,
        exclude_id: Option<&str>,
    ) -> Result<Vec<String>, ModelRegistryError> {
        let mut evicted = Vec::new();
        while self.used_cache_bytes() > target_bytes {
            let victim = self
                .installed
                .iter()
                .filter(|(id, _)| {
                    exclude_id.is_none_or(|ex| id.as_str() != ex) && self.pin_count(id) == 0
                })
                .min_by(|(id_a, rec_a), (id_b, rec_b)| {
                    rec_a
                        .last_used_seq
                        .cmp(&rec_b.last_used_seq)
                        .then_with(|| id_a.cmp(id_b))
                })
                .map(|(id, _)| id.clone());

            let Some(victim_id) = victim else {
                return Err(ModelRegistryError::CacheQuotaExceeded);
            };
            if let Some(rec) = self.installed.remove(&victim_id) {
                self.remove_installed_files(&rec);
                self.states
                    .insert(victim_id.clone(), ModelState::NotInstalled);
                self.progress.remove(&victim_id);
                evicted.push(victim_id);
            }
        }
        if !evicted.is_empty() {
            self.save_index()?;
        }
        Ok(evicted)
    }

    fn prepare_install_paths(
        &self,
        entry: &ModelEntry,
    ) -> Result<(PathBuf, PathBuf), ModelRegistryError> {
        if !is_valid_model_id(&entry.id) || !is_valid_sha256_hex(&entry.sha256) {
            return Err(ModelRegistryError::PathTraversal);
        }
        let model_dir = self.cache_dir.join(&entry.id);
        if model_dir.exists() {
            let meta = fs::symlink_metadata(&model_dir).map_err(map_io_err)?;
            if meta.file_type().is_symlink() {
                return Err(ModelRegistryError::PathTraversal);
            }
            if !meta.file_type().is_dir() {
                return Err(ModelRegistryError::IoError(
                    "model directory path is not a directory",
                ));
            }
        } else {
            fs::create_dir_all(&model_dir)
                .map_err(|_| ModelRegistryError::IoError("failed creating model directory"))?;
        }

        let final_path = model_dir.join(format!("{}.bin", entry.sha256));
        if final_path.exists() {
            let meta = fs::symlink_metadata(&final_path).map_err(map_io_err)?;
            if meta.file_type().is_symlink() {
                return Err(ModelRegistryError::PathTraversal);
            }
        }

        let seq = TEMP_FILE_COUNTER.fetch_add(1, Ordering::Relaxed);
        let part_path = model_dir.join(format!(
            "{}.bin.part.{}.{}",
            entry.sha256,
            std::process::id(),
            seq
        ));
        Ok((part_path, final_path))
    }

    fn finalize_install(
        &mut self,
        entry: &ModelEntry,
        part_path: &Path,
        final_path: &Path,
        guard: &mut TempFileGuard,
    ) -> Result<(), ModelRegistryError> {
        if let Some(old_record) = self.installed.get(&entry.id) {
            let old_path = self.cache_dir.join(&old_record.relative_path);
            if old_path != final_path {
                let _ = fs::remove_file(old_path);
            }
        }

        fs::rename(part_path, final_path)
            .map_err(|_| ModelRegistryError::IoError("failed atomically promoting model file"))?;
        guard.disarm();

        self.lru_clock = self.lru_clock.saturating_add(1);
        let record = InstalledRecord {
            model_id: entry.id.clone(),
            sha256: entry.sha256.clone(),
            size_bytes: entry.size_bytes,
            relative_path: format!("{}/{}.bin", entry.id, entry.sha256),
            last_used_seq: self.lru_clock,
        };
        self.installed.insert(entry.id.clone(), record);
        self.states.insert(entry.id.clone(), ModelState::Installed);
        self.last_errors.remove(&entry.id);
        self.save_index()?;
        Ok(())
    }

    fn touch_lru(&mut self, model_id: &str) {
        if let Some(rec) = self.installed.get_mut(model_id) {
            self.lru_clock = self.lru_clock.saturating_add(1);
            rec.last_used_seq = self.lru_clock;
        }
    }

    fn record_failure(&mut self, model_id: &str, err: &ModelRegistryError) {
        self.states.insert(model_id.to_string(), ModelState::Failed);
        self.last_errors
            .insert(model_id.to_string(), err.code().to_string());
    }

    fn mark_cancelled(&mut self, model_id: &str) {
        self.states
            .insert(model_id.to_string(), ModelState::Cancelled);
        self.last_errors.insert(
            model_id.to_string(),
            ModelRegistryError::Cancelled.code().to_string(),
        );
    }

    fn remove_installed_files(&self, record: &InstalledRecord) {
        let full_path = self.cache_dir.join(&record.relative_path);
        let _ = fs::remove_file(&full_path);
        if let Some(parent) = full_path.parent() {
            if parent != self.cache_dir {
                let _ = fs::remove_dir(parent);
            }
        }
    }

    fn load_index_if_present(&mut self) -> Result<(), ModelRegistryError> {
        let index_path = self.cache_dir.join(INDEX_FILE_NAME);
        if !index_path.exists() {
            return Ok(());
        }
        let meta = fs::symlink_metadata(&index_path).map_err(map_io_err)?;
        if meta.file_type().is_symlink() {
            return Err(ModelRegistryError::PathTraversal);
        }
        let raw = fs::read_to_string(&index_path)
            .map_err(|_| ModelRegistryError::IoError("failed reading registry index"))?;
        let index: RegistryIndex = serde_json::from_str(&raw)
            .map_err(|_| ModelRegistryError::IoError("corrupt registry index"))?;
        self.lru_clock = index.lru_clock;
        for rec in index.installed {
            if !is_valid_model_id(&rec.model_id) || !is_valid_sha256_hex(&rec.sha256) {
                continue;
            }
            let expected_rel = format!("{}/{}.bin", rec.model_id, rec.sha256);
            if rec.relative_path != expected_rel {
                continue;
            }
            let path = self.cache_dir.join(&rec.relative_path);
            if let Ok(file_meta) = fs::symlink_metadata(&path) {
                if !file_meta.file_type().is_symlink()
                    && file_meta.file_type().is_file()
                    && file_meta.len() == rec.size_bytes
                {
                    self.states
                        .insert(rec.model_id.clone(), ModelState::Installed);
                    self.installed.insert(rec.model_id.clone(), rec);
                }
            }
        }
        Ok(())
    }

    fn save_index(&self) -> Result<(), ModelRegistryError> {
        let mut records: Vec<InstalledRecord> = self.installed.values().cloned().collect();
        records.sort_by(|a, b| a.model_id.cmp(&b.model_id));
        let index = RegistryIndex {
            schema_version: MODEL_MANIFEST_SCHEMA_VERSION,
            lru_clock: self.lru_clock,
            installed: records,
        };
        let encoded = serde_json::to_vec_pretty(&index)
            .map_err(|_| ModelRegistryError::IoError("failed serializing registry index"))?;

        let seq = TEMP_FILE_COUNTER.fetch_add(1, Ordering::Relaxed);
        let temp_path = self.cache_dir.join(format!(
            "{INDEX_FILE_NAME}.part.{}.{seq}",
            std::process::id()
        ));
        let index_path = self.cache_dir.join(INDEX_FILE_NAME);
        let mut guard = TempFileGuard::new(temp_path.clone());

        let mut file = create_secure_temp_file(&temp_path)?;
        file.write_all(&encoded)
            .map_err(|_| ModelRegistryError::IoError("failed writing registry index"))?;
        file.sync_all()
            .map_err(|_| ModelRegistryError::IoError("failed syncing registry index"))?;
        drop(file);

        fs::rename(&temp_path, &index_path)
            .map_err(|_| ModelRegistryError::IoError("failed renaming registry index"))?;
        guard.disarm();
        Ok(())
    }
}

fn validate_cache_dir_path(path: &Path) -> Result<(), ModelRegistryError> {
    let Some(s) = path.to_str() else {
        return Err(ModelRegistryError::PathTraversal);
    };
    if s.trim().is_empty() || s.contains('\0') {
        return Err(ModelRegistryError::PathTraversal);
    }
    Ok(())
}

fn extract_url_filename(url: &str) -> Option<&str> {
    let without_query = url.split(['?', '#']).next()?;
    let candidate = without_query.rsplit('/').next()?;
    if candidate.is_empty() || candidate.contains("..") || candidate.contains('\\') {
        None
    } else {
        Some(candidate)
    }
}

fn create_secure_temp_file(path: &Path) -> Result<File, ModelRegistryError> {
    let mut opts = OpenOptions::new();
    opts.write(true).create_new(true);
    #[cfg(unix)]
    {
        use std::os::unix::fs::OpenOptionsExt;
        opts.mode(0o600);
    }
    opts.open(path)
        .map_err(|_| ModelRegistryError::IoError("failed creating temporary file"))
}

// ============================================================================
// Unit Tests
// ============================================================================

#[cfg(test)]
mod tests {
    use super::*;
    use std::sync::Mutex;

    fn temp_cache_dir(label: &str) -> PathBuf {
        let seq = TEMP_FILE_COUNTER.fetch_add(1, Ordering::Relaxed);
        let dir = std::env::temp_dir().join(format!(
            "mumbo_model_registry_test_{label}_{}_{seq}",
            std::process::id()
        ));
        let _ = fs::remove_dir_all(&dir);
        fs::create_dir_all(&dir).expect("create temp test dir");
        dir
    }

    fn cleanup_dir(dir: &Path) {
        let _ = fs::remove_dir_all(dir);
    }

    fn make_entry(id: &str, bytes: &[u8], mirrors: Vec<&str>) -> ModelEntry {
        ModelEntry {
            id: id.to_string(),
            display_name: format!("Model {id}"),
            family: "deepfilternet3".to_string(),
            tier: ModelTier::Standard,
            runtime: ModelRuntime::Tract,
            format: ModelFormat::TarGz,
            license: "MIT OR Apache-2.0".to_string(),
            size_bytes: bytes.len() as u64,
            checksum_algorithm: "sha256".to_string(),
            sha256: sha256_hex(bytes),
            mirror_urls: mirrors.into_iter().map(str::to_string).collect(),
            sample_rate_hz: 48_000,
            hop_samples: 480,
            lookahead_samples: 960,
            min_client_version: "0.2.0".to_string(),
            capabilities: ModelCapabilities {
                requires_far_end_ref: false,
                requires_voiceprint: false,
                emits_target_prob: false,
                supports_streaming: true,
                requires_resampling_adapter: false,
                local_only: true,
                bundled_builtin: false,
            },
            deprecated: false,
            notes: None,
        }
    }

    fn make_manifest(models: Vec<ModelEntry>) -> ModelManifest {
        ModelManifest {
            schema_version: 1,
            generated_at: "2026-12-25T00:00:00Z".to_string(),
            default_mirror_urls: vec![
                "https://models.example.invalid/mumbo/voice/v1/".to_string(),
                "https://mirror.example.invalid/mumbo/voice/v1/".to_string(),
            ],
            models,
        }
    }

    struct MockFetcher {
        responses: HashMap<String, Result<Vec<u8>, ModelRegistryError>>,
        chunk_size: usize,
        cancel_after_bytes: Option<u64>,
        requested_urls: Mutex<Vec<String>>,
    }

    impl MockFetcher {
        fn new(responses: HashMap<String, Result<Vec<u8>, ModelRegistryError>>) -> Self {
            Self {
                responses,
                chunk_size: 16,
                cancel_after_bytes: None,
                requested_urls: Mutex::new(Vec::new()),
            }
        }

        fn recorded_urls(&self) -> Vec<String> {
            self.requested_urls.lock().unwrap().clone()
        }
    }

    impl ModelByteFetcher for MockFetcher {
        fn fetch_to_writer(
            &self,
            url: &str,
            writer: &mut dyn Write,
            cancel: &AtomicBool,
            on_progress: &mut dyn FnMut(u64),
        ) -> Result<u64, ModelRegistryError> {
            self.requested_urls.lock().unwrap().push(url.to_string());
            let payload = match self.responses.get(url) {
                Some(Ok(bytes)) => bytes,
                Some(Err(err)) => return Err(err.clone()),
                None => return Err(ModelRegistryError::IoError("mock mirror 404")),
            };

            let mut sent = 0u64;
            for chunk in payload.chunks(self.chunk_size.max(1)) {
                if cancel.load(Ordering::Relaxed) {
                    return Err(ModelRegistryError::Cancelled);
                }
                writer
                    .write_all(chunk)
                    .map_err(|_| ModelRegistryError::IoError("mock write failed"))?;
                sent += chunk.len() as u64;
                on_progress(sent);
                if let Some(limit) = self.cancel_after_bytes {
                    if sent >= limit {
                        cancel.store(true, Ordering::Relaxed);
                    }
                }
            }
            Ok(sent)
        }
    }

    #[test]
    fn sha256_matches_nist_fips_180_4_vectors() {
        // Empty string
        assert_eq!(
            sha256_hex(b""),
            "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855"
        );
        // "abc"
        assert_eq!(
            sha256_hex(b"abc"),
            "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad"
        );
        // 448-bit multi-block NIST vector
        assert_eq!(
            sha256_hex(b"abcdbcdecdefdefgefghfghighijhijkijkljklmklmnlmnomnopnopq"),
            "248d6a61d20638b8e5c026930c3e6039a33ce45964ff2167f6ecedd419db06c1"
        );
        // 1,000,000 'a's NIST multi-block vector
        let mut h = Sha256::new();
        let block = [b'a'; 1000];
        for _ in 0..1000 {
            h.update(&block);
        }
        assert_eq!(
            h.finalize_hex(),
            "cdc76e5c9914fb9281a1c7e284d73e67f1809a48a497200e046d39ccc7112cd0"
        );

        // Incremental chunking invariance
        let data = b"Mumbo 48 kHz neural voice model registry incremental SHA-256 test payload!";
        let expected = sha256_hex(data);
        for chunk_len in [1usize, 3, 7, 17, 63, 64, 65] {
            let mut inc = Sha256::new();
            for chunk in data.chunks(chunk_len) {
                inc.update(chunk);
            }
            assert_eq!(inc.finalize_hex(), expected);
        }

        // Constant-time compare
        assert!(verify_sha256_hex(&expected, &expected));
        let mut flipped = expected.clone();
        let last = flipped.pop().unwrap();
        flipped.push(if last == '0' { '1' } else { '0' });
        assert!(!verify_sha256_hex(&expected, &flipped));
        assert!(!verify_sha256_hex(&expected, &expected.to_uppercase()));
    }

    #[test]
    fn validates_canonical_manifest_and_rejects_all_invalid_schema_cases() {
        // Canonical 7-model manifest matching protocol/fixtures/voice-models/manifest.sample.json
        let sample_manifest_json = r#"{
          "schema_version": 1,
          "generated_at": "2026-12-25T00:00:00Z",
          "default_mirror_urls": [
            "https://models.example.invalid/mumbo/voice/v1/",
            "https://mirror.example.invalid/mumbo/voice/v1/"
          ],
          "models": [
            {
              "id": "rnnoise.builtin.v1",
              "display_name": "RNNoise Built-in Fallback",
              "family": "rnnoise",
              "tier": "fallback_builtin",
              "runtime": "rnnoise",
              "format": "builtin",
              "license": "BSD-3-Clause",
              "size_bytes": 87040,
              "checksum_algorithm": "sha256",
              "sha256": "1111111111111111111111111111111111111111111111111111111111111111",
              "mirror_urls": ["https://models.example.invalid/mumbo/voice/v1/rnnoise.builtin.v1.bin"],
              "sample_rate_hz": 48000,
              "hop_samples": 480,
              "lookahead_samples": 0,
              "min_client_version": "0.1.0",
              "capabilities": {
                "requires_far_end_ref": false,
                "requires_voiceprint": false,
                "emits_target_prob": true,
                "supports_streaming": true,
                "requires_resampling_adapter": false,
                "local_only": true,
                "bundled_builtin": true
              },
              "deprecated": false,
              "notes": "Synthetic fixture."
            },
            {
              "id": "deepfilternet3.standard.48k",
              "display_name": "DeepFilterNet3 Standard (48 kHz)",
              "family": "deepfilternet3",
              "tier": "standard",
              "runtime": "tract",
              "format": "tar_gz",
              "license": "MIT OR Apache-2.0",
              "size_bytes": 8388608,
              "checksum_algorithm": "sha256",
              "sha256": "2222222222222222222222222222222222222222222222222222222222222222",
              "mirror_urls": [
                "https://models.example.invalid/mumbo/voice/v1/deepfilternet3.standard.48k.tar.gz",
                "https://mirror.example.invalid/mumbo/voice/v1/deepfilternet3.standard.48k.tar.gz"
              ],
              "sample_rate_hz": 48000,
              "hop_samples": 480,
              "lookahead_samples": 960,
              "min_client_version": "0.2.0",
              "capabilities": {
                "requires_far_end_ref": false,
                "requires_voiceprint": false,
                "emits_target_prob": false
              }
            },
            {
              "id": "deepfilternet3.ll.48k",
              "display_name": "DeepFilterNet3 Low-Latency (48 kHz)",
              "family": "deepfilternet3",
              "tier": "low_latency",
              "runtime": "tract",
              "format": "tar_gz",
              "license": "MIT OR Apache-2.0",
              "size_bytes": 36700160,
              "checksum_algorithm": "sha256",
              "sha256": "3333333333333333333333333333333333333333333333333333333333333333",
              "mirror_urls": ["https://models.example.invalid/mumbo/voice/v1/deepfilternet3.ll.48k.tar.gz"],
              "sample_rate_hz": 48000,
              "hop_samples": 480,
              "lookahead_samples": 480,
              "min_client_version": "0.2.0",
              "capabilities": {
                "requires_far_end_ref": false,
                "requires_voiceprint": false,
                "emits_target_prob": false
              }
            },
            {
              "id": "silero.vad.v5",
              "display_name": "Silero VAD v5 (48 kHz Adapter)",
              "family": "silero_vad",
              "tier": "bvc_l1",
              "runtime": "onnx_runtime",
              "format": "onnx",
              "license": "MIT",
              "size_bytes": 1887436,
              "checksum_algorithm": "sha256",
              "sha256": "4444444444444444444444444444444444444444444444444444444444444444",
              "mirror_urls": ["https://models.example.invalid/mumbo/voice/v1/silero.vad.v5.onnx"],
              "sample_rate_hz": 48000,
              "hop_samples": 480,
              "lookahead_samples": 0,
              "min_client_version": "0.2.0",
              "capabilities": {
                "requires_far_end_ref": false,
                "requires_voiceprint": false,
                "emits_target_prob": true,
                "requires_resampling_adapter": true
              }
            },
            {
              "id": "bvc.speaker.campplus.v1",
              "display_name": "CAM++ Speaker Embedding Extractor (L2a)",
              "family": "campplus",
              "tier": "bvc_l2a",
              "runtime": "onnx_runtime",
              "format": "onnx",
              "license": "Apache-2.0",
              "size_bytes": 29360128,
              "checksum_algorithm": "sha256",
              "sha256": "5555555555555555555555555555555555555555555555555555555555555555",
              "mirror_urls": ["https://models.example.invalid/mumbo/voice/v1/bvc.speaker.campplus.v1.onnx"],
              "sample_rate_hz": 48000,
              "hop_samples": 480,
              "lookahead_samples": 480,
              "min_client_version": "0.3.0",
              "capabilities": {
                "requires_far_end_ref": false,
                "requires_voiceprint": true,
                "emits_target_prob": true
              }
            },
            {
              "id": "bvc.tse.streaming.v1",
              "display_name": "Streaming Conditional TSE (L2b)",
              "family": "tse",
              "tier": "bvc_l2b_tse",
              "runtime": "onnx_runtime",
              "format": "onnx",
              "license": "Apache-2.0",
              "size_bytes": 41943040,
              "checksum_algorithm": "sha256",
              "sha256": "6666666666666666666666666666666666666666666666666666666666666666",
              "mirror_urls": ["https://models.example.invalid/mumbo/voice/v1/bvc.tse.streaming.v1.onnx"],
              "sample_rate_hz": 48000,
              "hop_samples": 480,
              "lookahead_samples": 480,
              "min_client_version": "0.3.0",
              "capabilities": {
                "requires_far_end_ref": false,
                "requires_voiceprint": true,
                "emits_target_prob": true
              }
            },
            {
              "id": "neural.aes.residual.v1",
              "display_name": "Neural Residual Echo Suppressor (AES)",
              "family": "neural_aes",
              "tier": "neural_aes",
              "runtime": "onnx_runtime",
              "format": "onnx",
              "license": "MIT OR Apache-2.0",
              "size_bytes": 12582912,
              "checksum_algorithm": "sha256",
              "sha256": "7777777777777777777777777777777777777777777777777777777777777777",
              "mirror_urls": ["https://models.example.invalid/mumbo/voice/v1/neural.aes.residual.v1.onnx"],
              "sample_rate_hz": 48000,
              "hop_samples": 480,
              "lookahead_samples": 480,
              "min_client_version": "0.3.0",
              "capabilities": {
                "requires_far_end_ref": true,
                "requires_voiceprint": false,
                "emits_target_prob": false
              }
            }
          ]
        }"#;
        let parsed = parse_and_validate_manifest_json(sample_manifest_json)
            .expect("canonical 7-model manifest must validate");
        assert_eq!(parsed.models.len(), 7);
        assert!(parsed.models[1].capabilities.supports_streaming);
        assert!(parsed.models[1].capabilities.local_only);
        assert!(!parsed.models[1].capabilities.bundled_builtin);

        // If protocol/fixtures/voice-models/* are present on disk (after #427 merges), validate them directly too.
        let fixture_dir =
            Path::new(env!("CARGO_MANIFEST_DIR")).join("../../../protocol/fixtures/voice-models");
        let sample_path = fixture_dir.join("manifest.sample.json");
        if sample_path.exists() {
            let raw = fs::read_to_string(&sample_path).expect("read manifest.sample.json");
            let from_disk =
                parse_and_validate_manifest_json(&raw).expect("manifest.sample.json must validate");
            assert!(!from_disk.models.is_empty());
        }
        let invalid_path = fixture_dir.join("invalid-cases.json");
        if invalid_path.exists() {
            let raw = fs::read_to_string(&invalid_path).expect("read invalid-cases.json");
            let doc: serde_json::Value =
                serde_json::from_str(&raw).expect("parse invalid-cases.json");
            let cases = doc["cases"].as_array().expect("cases array");
            for case in cases {
                let name = case["name"].as_str().unwrap_or("<unnamed>");
                let manifest_str = serde_json::to_string(&case["manifest"]).unwrap();
                assert!(
                    parse_and_validate_manifest_json(&manifest_str).is_err(),
                    "invalid fixture case '{name}' must be rejected"
                );
            }
        }

        // Negative validation vectors mirroring protocol/fixtures/voice-models/invalid-cases.json
        let base_entry = serde_json::json!({
            "id": "deepfilternet3.standard.48k",
            "display_name": "DeepFilterNet3 Standard (48 kHz)",
            "family": "deepfilternet3",
            "tier": "standard",
            "runtime": "tract",
            "format": "tar_gz",
            "license": "MIT OR Apache-2.0",
            "size_bytes": 8388608,
            "checksum_algorithm": "sha256",
            "sha256": "2222222222222222222222222222222222222222222222222222222222222222",
            "mirror_urls": ["https://models.example.invalid/mumbo/voice/v1/deepfilternet3.standard.48k.tar.gz"],
            "sample_rate_hz": 48000,
            "hop_samples": 480,
            "lookahead_samples": 960,
            "min_client_version": "0.2.0",
            "capabilities": {
                "requires_far_end_ref": false,
                "requires_voiceprint": false,
                "emits_target_prob": false
            }
        });

        let make_doc = |entry: serde_json::Value| {
            serde_json::json!({
                "schema_version": 1,
                "generated_at": "2026-12-25T00:00:00Z",
                "default_mirror_urls": ["https://models.example.invalid/mumbo/voice/v1/"],
                "models": [entry]
            })
        };

        // 1. missing sha256
        let mut e = base_entry.clone();
        e.as_object_mut().unwrap().remove("sha256");
        assert!(parse_and_validate_manifest_json(&make_doc(e).to_string()).is_err());

        // 2. uppercase sha256
        let mut e = base_entry.clone();
        e["sha256"] = serde_json::json!("A".repeat(64));
        assert!(parse_and_validate_manifest_json(&make_doc(e).to_string()).is_err());

        // 3. short sha256
        let mut e = base_entry.clone();
        e["sha256"] = serde_json::json!("deadbeef");
        assert!(parse_and_validate_manifest_json(&make_doc(e).to_string()).is_err());

        // 4. non-48k sample rate
        let mut e = base_entry.clone();
        e["sample_rate_hz"] = serde_json::json!(16000);
        assert!(parse_and_validate_manifest_json(&make_doc(e).to_string()).is_err());

        // 5. insecure http mirror
        let mut e = base_entry.clone();
        e["mirror_urls"] =
            serde_json::json!(["http://models.example.invalid/mumbo/voice/v1/model.tar.gz"]);
        assert!(parse_and_validate_manifest_json(&make_doc(e).to_string()).is_err());

        // 6. embedded userinfo in mirror URL
        let mut e = base_entry.clone();
        e["mirror_urls"] = serde_json::json!([
            "https://synthetic:placeholder@models.example.invalid/mumbo/voice/v1/model.tar.gz"
        ]);
        assert!(parse_and_validate_manifest_json(&make_doc(e).to_string()).is_err());

        // 7. path traversal '..' and '/' and '\\' and NUL
        for bad_id in [
            "..escape.model.v1",
            "models/../../evil",
            "models\\evil",
            "bad\0id",
            "bad id",
            "/etc/passwd",
        ] {
            let mut e = base_entry.clone();
            e["id"] = serde_json::json!(bad_id);
            assert!(
                parse_and_validate_manifest_json(&make_doc(e).to_string()).is_err(),
                "must reject bad id: {bad_id:?}"
            );
        }

        // 8. negative lookahead_samples
        let mut e = base_entry.clone();
        e["lookahead_samples"] = serde_json::json!(-480);
        assert!(parse_and_validate_manifest_json(&make_doc(e).to_string()).is_err());

        // 9. unknown top-level property
        let mut doc = make_doc(base_entry.clone());
        doc["unexpected_field"] = serde_json::json!(true);
        assert!(parse_and_validate_manifest_json(&doc.to_string()).is_err());

        // 10. unknown model property
        let mut e = base_entry.clone();
        e["upload_voiceprint_url"] = serde_json::json!("https://models.example.invalid/forbidden");
        assert!(parse_and_validate_manifest_json(&make_doc(e).to_string()).is_err());

        // 11. unsupported checksum algorithm
        let mut e = base_entry.clone();
        e["checksum_algorithm"] = serde_json::json!("md5");
        assert!(parse_and_validate_manifest_json(&make_doc(e).to_string()).is_err());

        // 12. size_bytes == 0 for downloadable format & > MAX_MODEL_BYTES
        let mut e = base_entry.clone();
        e["size_bytes"] = serde_json::json!(0);
        assert!(parse_and_validate_manifest_json(&make_doc(e).to_string()).is_err());
        let mut e = base_entry.clone();
        e["size_bytes"] = serde_json::json!(MAX_MODEL_BYTES + 1);
        assert!(parse_and_validate_manifest_json(&make_doc(e).to_string()).is_err());

        // 13. duplicate model IDs
        let dup_doc = serde_json::json!({
            "schema_version": 1,
            "generated_at": "2026-12-25T00:00:00Z",
            "default_mirror_urls": ["https://models.example.invalid/mumbo/voice/v1/"],
            "models": [base_entry.clone(), base_entry]
        });
        assert!(parse_and_validate_manifest_json(&dup_doc.to_string()).is_err());
    }

    #[test]
    fn atomic_install_rejects_tampered_bytes_and_cleans_part_files() {
        let dir = temp_cache_dir("tamper");
        let payload = b"authentic-48khz-model-weights-v1".to_vec();
        let entry = make_entry(
            "deepfilternet3.standard.48k",
            &payload,
            vec!["https://models.example.invalid/v1/df3.tar.gz"],
        );
        let mut reg = ModelRegistry::new(&dir, 1024 * 1024).unwrap();
        reg.load_manifest(make_manifest(vec![entry])).unwrap();

        // Single-bit flip rejected via install_from_bytes
        let mut tampered = payload.clone();
        tampered[5] ^= 0x01;
        assert_eq!(
            reg.install_from_bytes("deepfilternet3.standard.48k", &tampered),
            Err(ModelRegistryError::ChecksumMismatch)
        );
        assert_eq!(
            reg.get_status("deepfilternet3.standard.48k").unwrap().state,
            ModelState::Failed
        );

        // Size mismatch rejected
        assert_eq!(
            reg.install_from_bytes("deepfilternet3.standard.48k", &payload[..5]),
            Err(ModelRegistryError::SizeMismatch)
        );

        // Tampered file rejected via install_from_file and no .part files left behind
        let bad_file = dir.join("bad_source.bin");
        fs::write(&bad_file, &tampered).unwrap();
        assert_eq!(
            reg.install_from_file("deepfilternet3.standard.48k", &bad_file),
            Err(ModelRegistryError::ChecksumMismatch)
        );
        let model_subdir = dir.join("deepfilternet3.standard.48k");
        if model_subdir.exists() {
            let leftover: Vec<_> = fs::read_dir(&model_subdir)
                .unwrap()
                .filter_map(Result::ok)
                .collect();
            assert!(
                leftover.is_empty(),
                "expected no leftover .part files, found {leftover:?}"
            );
        }

        // Valid install succeeds and survives reload from disk index
        let installed_path = reg
            .install_from_bytes("deepfilternet3.standard.48k", &payload)
            .unwrap();
        assert!(installed_path.exists());
        assert_eq!(
            reg.resolved_model_path("deepfilternet3.standard.48k", true)
                .unwrap(),
            installed_path
        );

        let reloaded = ModelRegistry::new(&dir, 1024 * 1024).unwrap();
        assert_eq!(
            reloaded
                .resolved_model_path_readonly("deepfilternet3.standard.48k", true)
                .unwrap(),
            installed_path
        );

        cleanup_dir(&dir);
    }

    #[test]
    fn mirror_fallback_override_retry_and_exhaustion() {
        let dir = temp_cache_dir("mirrors");
        let payload = b"mirror-fallback-verified-weights-payload".to_vec();
        let m1 = "https://primary.example.invalid/v1/df3.tar.gz";
        let m2 = "https://secondary.example.invalid/v1/df3.tar.gz";
        let override_base = "https://override.example.invalid/mirror/";
        let override_resolved = "https://override.example.invalid/mirror/df3.tar.gz";

        let entry = make_entry("deepfilternet3.standard.48k", &payload, vec![m1, m2]);
        let mut reg = ModelRegistry::new(&dir, 1024 * 1024).unwrap();
        reg.load_manifest(make_manifest(vec![entry])).unwrap();
        reg.set_max_retries_per_mirror(2);
        reg.set_mirror_override_urls(vec![override_base.to_string()])
            .unwrap();

        // Override fails, primary returns tampered bytes, secondary succeeds
        let mut tampered = payload.clone();
        tampered[0] ^= 0xff;
        let mut responses = HashMap::new();
        responses.insert(
            override_resolved.to_string(),
            Err(ModelRegistryError::IoError("override offline")),
        );
        responses.insert(m1.to_string(), Ok(tampered));
        responses.insert(m2.to_string(), Ok(payload.clone()));
        let fetcher = MockFetcher::new(responses);

        let mut progress_events = Vec::new();
        let cancel = Arc::new(AtomicBool::new(false));
        let path = reg
            .download_and_install(
                "deepfilternet3.standard.48k",
                &fetcher,
                cancel,
                Some(&mut |p| progress_events.push(p)),
            )
            .expect("should fall back to secondary mirror");
        assert!(path.exists());
        assert!(!progress_events.is_empty());

        // Verify deterministic attempt order: 2 retries on override, 2 on m1, 1 on m2
        assert_eq!(
            fetcher.recorded_urls(),
            vec![override_resolved, override_resolved, m1, m1, m2]
        );

        // Uninstall and test all mirrors exhausted
        reg.uninstall("deepfilternet3.standard.48k").unwrap();
        let failing_fetcher = MockFetcher::new(HashMap::new());
        let res = reg.download_and_install(
            "deepfilternet3.standard.48k",
            &failing_fetcher,
            Arc::new(AtomicBool::new(false)),
            None,
        );
        assert_eq!(res, Err(ModelRegistryError::MirrorExhausted));
        assert_eq!(
            reg.get_status("deepfilternet3.standard.48k").unwrap().state,
            ModelState::Failed
        );

        cleanup_dir(&dir);
    }

    #[test]
    fn cooperative_cancel_mid_stream_leaves_no_partial_file() {
        let dir = temp_cache_dir("cancel");
        let payload = vec![0x42u8; 4096];
        let m1 = "https://primary.example.invalid/v1/silero.onnx";
        let entry = make_entry("silero.vad.v5", &payload, vec![m1]);

        let mut reg = ModelRegistry::new(&dir, 1024 * 1024).unwrap();
        reg.load_manifest(make_manifest(vec![entry])).unwrap();

        let mut responses = HashMap::new();
        responses.insert(m1.to_string(), Ok(payload));
        let mut fetcher = MockFetcher::new(responses);
        fetcher.chunk_size = 256;
        fetcher.cancel_after_bytes = Some(512);

        let cancel = Arc::new(AtomicBool::new(false));
        let res = reg.download_and_install("silero.vad.v5", &fetcher, cancel, None);
        assert_eq!(res, Err(ModelRegistryError::Cancelled));
        assert_eq!(
            reg.get_status("silero.vad.v5").unwrap().state,
            ModelState::Cancelled
        );

        let subdir = dir.join("silero.vad.v5");
        if subdir.exists() {
            let leftover: Vec<_> = fs::read_dir(&subdir)
                .unwrap()
                .filter_map(Result::ok)
                .collect();
            assert!(leftover.is_empty(), "leftover .part files after cancel");
        }

        cleanup_dir(&dir);
    }

    #[test]
    fn pin_unpin_uninstall_and_lru_cache_quota_eviction() {
        let dir = temp_cache_dir("quota");
        let b1 = vec![1u8; 100];
        let b2 = vec![2u8; 100];
        let b3 = vec![3u8; 100];
        let e1 = make_entry("model.one.v1", &b1, vec!["https://m.example.invalid/1.bin"]);
        let e2 = make_entry("model.two.v1", &b2, vec!["https://m.example.invalid/2.bin"]);
        let e3 = make_entry(
            "model.three.v1",
            &b3,
            vec!["https://m.example.invalid/3.bin"],
        );

        let mut reg = ModelRegistry::new(&dir, 200).unwrap();
        reg.load_manifest(make_manifest(vec![e1, e2, e3])).unwrap();

        reg.install_from_bytes("model.one.v1", &b1).unwrap();
        reg.install_from_bytes("model.two.v1", &b2).unwrap();
        assert_eq!(reg.used_cache_bytes(), 200);

        // Pin model.one.v1 so uninstall refuses and LRU evicts model.two.v1 instead
        assert_eq!(reg.pin("model.one.v1").unwrap(), 1);
        assert_eq!(
            reg.uninstall("model.one.v1"),
            Err(ModelRegistryError::ModelInUse)
        );

        // Installing model.three.v1 (100 bytes) under 200-byte limit evicts unpinned model.two.v1
        reg.install_from_bytes("model.three.v1", &b3).unwrap();
        assert_eq!(reg.used_cache_bytes(), 200);
        assert_eq!(
            reg.get_status("model.one.v1").unwrap().state,
            ModelState::Installed
        );
        assert_eq!(
            reg.get_status("model.two.v1").unwrap().state,
            ModelState::NotInstalled
        );
        assert_eq!(
            reg.get_status("model.three.v1").unwrap().state,
            ModelState::Installed
        );

        // Pin model.three.v1 as well -> now 200 bytes pinned, shrinking quota to 150 fails cleanly
        assert_eq!(reg.pin("model.three.v1").unwrap(), 1);
        assert_eq!(
            reg.set_cache_limit(150),
            Err(ModelRegistryError::CacheQuotaExceeded)
        );
        assert_eq!(reg.max_cache_bytes(), 200);

        // Unpin model.three.v1 -> shrinking quota to 100 evicts model.three.v1 and keeps pinned model.one.v1
        assert_eq!(reg.unpin("model.three.v1").unwrap(), 0);
        let evicted = reg.set_cache_limit(100).unwrap();
        assert_eq!(evicted, vec!["model.three.v1".to_string()]);
        assert_eq!(reg.used_cache_bytes(), 100);

        // Unpin model.one.v1 -> uninstall now succeeds
        assert_eq!(reg.unpin("model.one.v1").unwrap(), 0);
        reg.uninstall("model.one.v1").unwrap();
        assert_eq!(reg.used_cache_bytes(), 0);

        cleanup_dir(&dir);
    }
}
