//! Pure-Rust local voiceprint store, `0600` zeroized persistence, 5–10 s
//! enrollment accumulator, and cosine-similarity gate math for BVC L2a/L2b
//! (ADR 0006, Issue #446).
//!
//! # Privacy & Security Invariants
//!
//! - Voiceprint embeddings are strictly **device-local** (zero upload, zero
//!   network or SFU transmission).
//! - On Unix platforms, the storage directory is enforced at mode `0700` and
//!   the voiceprint file is created atomically (temp file + `fsync` + rename)
//!   at mode `0600`.
//! - Symlinks are rejected on the storage directory, target file, and temp
//!   files. Opened files are verified via `(dev, ino)` match and owner-only
//!   permissions (`mode & 0o077 == 0`) on Unix.
//! - Embeddings and raw enrollment PCM buffers are volatile-zeroized via
//!   [`zeroize_bytes`] on `Drop`, `cancel`, and `delete`.
//! - `Debug`, `Display`, error values, and [`VoiceprintStatus`] never expose
//!   embedding vector floats, raw PCM samples, or absolute private paths.
//!
//! # Numerical Safety
//!
//! - [`cosine_similarity`], [`CosineScoreSmoother`], and [`CosineGateState`]
//!   sanitize `NaN` / `±Inf`, handle empty/mismatched/zero-norm vectors safely
//!   by returning `0.0`, and clamp $p_{\text{target}}$ strictly to `[0.0, 1.0]`.

use std::fmt;
use std::fs::{self, File, OpenOptions};
use std::io::{Read, Write};
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicU64, Ordering};

use serde::{Deserialize, Serialize};

use crate::{compute_rms_level_i16, zeroize_bytes, DEFAULT_AUDIO_SAMPLE_RATE_HZ};

/// Magic bytes identifying the versioned binary voiceprint format.
const FILE_MAGIC: &[u8; 4] = b"MBVP";
/// Current binary voiceprint format version.
const FILE_VERSION: u16 = 1;
/// Header size in bytes: magic(4) + version(2) + model(2) + flags(4) +
/// duration_ms(8) + updated_at_ms(8) + dim(4) = 32 bytes.
const FILE_HEADER_LEN: usize = 32;
/// Footer size in bytes: FNV-1a 64-bit corruption checksum.
const FILE_FOOTER_LEN: usize = 8;
/// Header flag indicating the stored embedding is L2-normalized.
const FLAG_L2_NORMALIZED: u32 = 1;
/// Canonical filename inside the voiceprint storage directory.
const VOICEPRINT_FILENAME: &str = "voiceprint.bin";

/// Maximum accepted embedding dimensionality (bounds memory and file size).
pub const MAX_EMBEDDING_DIM: usize = 4096;
/// Hard ceiling for serialized voiceprint file size in bytes.
pub const MAX_VOICEPRINT_FILE_BYTES: usize =
    FILE_HEADER_LEN + (MAX_EMBEDDING_DIM * std::mem::size_of::<f32>()) + FILE_FOOTER_LEN;

/// Minimum allowed L2 norm before a vector is treated as zero-norm.
pub const MIN_VALID_NORM: f64 = 1.0e-12;

/// Native sample rate for voiceprint enrollment PCM16 capture (48 kHz).
pub const ENROLLMENT_SAMPLE_RATE_HZ: u32 = DEFAULT_AUDIO_SAMPLE_RATE_HZ;
/// Minimum required enrollment duration in milliseconds (5 s).
pub const ENROLLMENT_MIN_DURATION_MS: u64 = 5_000;
/// Maximum allowed enrollment buffer duration in milliseconds (10 s).
pub const ENROLLMENT_MAX_DURATION_MS: u64 = 10_000;
/// Minimum buffered sample count at 48 kHz (5 s = 240,000 samples).
pub const ENROLLMENT_MIN_SAMPLES: usize = (ENROLLMENT_SAMPLE_RATE_HZ as usize) * 5;
/// Maximum buffered sample count at 48 kHz (10 s = 480,000 samples).
pub const ENROLLMENT_MAX_SAMPLES: usize = (ENROLLMENT_SAMPLE_RATE_HZ as usize) * 10;
/// Default normalized RMS threshold (`[0.0, 1.0]`) for active speech frames.
pub const ENROLLMENT_DEFAULT_ACTIVE_RMS_THRESHOLD: f32 = 0.015;
/// PCM16 absolute amplitude at or above which a frame is flagged as clipped.
pub const ENROLLMENT_CLIPPING_THRESHOLD_I16: i16 = 32_760;

/// Default sliding-window size (in frames) for cosine score smoothing.
pub const DEFAULT_COSINE_SMOOTHING_WINDOW: usize = 5;
/// Maximum sliding-window size supported by [`CosineScoreSmoother`].
pub const MAX_COSINE_SMOOTHING_WINDOW: usize = 256;
/// Default cosine similarity threshold to open the L2a gate.
pub const DEFAULT_COSINE_OPEN_THRESHOLD: f32 = 0.62;
/// Default cosine similarity threshold below which hold starts before release.
pub const DEFAULT_COSINE_RELEASE_THRESHOLD: f32 = 0.45;
/// Default hold duration in milliseconds before releasing to `Closed`.
pub const DEFAULT_COSINE_HOLD_DURATION_MS: u64 = 250;
/// Default `p_target` floor emitted when the gate is closed.
pub const DEFAULT_COSINE_FLOOR_PROBABILITY: f32 = 0.0;
/// Default exponential attack smoothing coefficient for `p_target`.
pub const DEFAULT_COSINE_ATTACK_ALPHA: f32 = 0.55;
/// Default exponential release smoothing coefficient for `p_target`.
pub const DEFAULT_COSINE_RELEASE_ALPHA: f32 = 0.20;

/// Normative marker confirming voiceprint storage is strictly device-local.
pub const VOICEPRINT_LOCAL_ONLY_INVARIANT: bool = true;

/// Monotonic counter used to generate collision-free atomic temp file names.
static TEMP_FILE_SEQ: AtomicU64 = AtomicU64::new(0);

/// Volatile-zeroizes an `f32` slice by delegating to [`zeroize_bytes`].
fn zeroize_f32_slice(slice: &mut [f32]) {
    if slice.is_empty() {
        return;
    }
    // SAFETY: `f32` accepts all bit patterns (all-zero bytes represent `+0.0_f32`),
    // `slice` is uniquely borrowed, and `size_of_val(slice)` bytes are initialized.
    let bytes = unsafe {
        std::slice::from_raw_parts_mut(
            slice.as_mut_ptr().cast::<u8>(),
            std::mem::size_of_val(slice),
        )
    };
    zeroize_bytes(bytes);
}

/// Volatile-zeroizes an `i16` slice by delegating to [`zeroize_bytes`].
fn zeroize_i16_slice(slice: &mut [i16]) {
    if slice.is_empty() {
        return;
    }
    // SAFETY: `i16` accepts all bit patterns (all-zero bytes represent `0_i16`),
    // `slice` is uniquely borrowed, and `size_of_val(slice)` bytes are initialized.
    let bytes = unsafe {
        std::slice::from_raw_parts_mut(
            slice.as_mut_ptr().cast::<u8>(),
            std::mem::size_of_val(slice),
        )
    };
    zeroize_bytes(bytes);
}

/// Computes a non-cryptographic FNV-1a 64-bit checksum for accidental file
/// corruption and truncation detection.
fn fnv1a_64(bytes: &[u8]) -> u64 {
    let mut hash: u64 = 0xcbf2_9ce4_8422_2325;
    for &byte in bytes {
        hash ^= u64::from(byte);
        hash = hash.wrapping_mul(0x0100_0000_01b3);
    }
    hash
}

/// Errors produced by local voiceprint storage, embedding validation, and
/// enrollment sessions. Messages never contain vector values or private paths.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum VoiceprintError {
    InvalidEmbedding(&'static str),
    InvalidModel(&'static str),
    InvalidFormat(&'static str),
    InvalidDuration(&'static str),
    SymlinkRejected(&'static str),
    InsecurePermissions(&'static str),
    IoError(&'static str),
    EnrollmentCancelled,
    EnrollmentFinalized,
    ZeroNorm,
}

impl fmt::Display for VoiceprintError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            Self::InvalidEmbedding(msg) => write!(f, "invalid voiceprint embedding: {msg}"),
            Self::InvalidModel(msg) => write!(f, "invalid speaker embedding model: {msg}"),
            Self::InvalidFormat(msg) => write!(f, "invalid voiceprint file format: {msg}"),
            Self::InvalidDuration(msg) => write!(f, "invalid enrollment duration: {msg}"),
            Self::SymlinkRejected(msg) => write!(f, "symlink rejected for voiceprint path: {msg}"),
            Self::InsecurePermissions(msg) => {
                write!(f, "insecure voiceprint file permissions: {msg}")
            }
            Self::IoError(msg) => write!(f, "voiceprint I/O error: {msg}"),
            Self::EnrollmentCancelled => write!(f, "voiceprint enrollment session was cancelled"),
            Self::EnrollmentFinalized => write!(f, "voiceprint enrollment session was finalized"),
            Self::ZeroNorm => write!(f, "voiceprint embedding has zero L2 norm"),
        }
    }
}

impl std::error::Error for VoiceprintError {}

/// Supported local speaker-embedding model families for BVC L2a/L2b.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Default, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum SpeakerEmbeddingModelKind {
    #[default]
    CamPlusPlus,
    WeSpeaker,
    EcapaTdnn,
}

impl SpeakerEmbeddingModelKind {
    /// Returns the snake_case identifier.
    pub const fn as_str(self) -> &'static str {
        match self {
            Self::CamPlusPlus => "cam_plus_plus",
            Self::WeSpeaker => "we_speaker",
            Self::EcapaTdnn => "ecapa_tdnn",
        }
    }

    /// Returns the canonical catalog model ID aligned with `protocol/voice-models.schema.json`.
    pub const fn model_id(self) -> &'static str {
        match self {
            Self::CamPlusPlus => "bvc.speaker.campplus.v1",
            Self::WeSpeaker => "bvc.speaker.wespeaker.v1",
            Self::EcapaTdnn => "bvc.speaker.ecapa_tdnn.v1",
        }
    }

    /// Parses either a snake_case kind name or a canonical catalog model ID.
    pub fn parse(raw: &str) -> Result<Self, VoiceprintError> {
        match raw.trim().to_ascii_lowercase().as_str() {
            "cam_plus_plus" | "campplus" | "bvc.speaker.campplus.v1" => Ok(Self::CamPlusPlus),
            "we_speaker" | "wespeaker" | "bvc.speaker.wespeaker.v1" => Ok(Self::WeSpeaker),
            "ecapa_tdnn" | "ecapatdnn" | "bvc.speaker.ecapa_tdnn.v1" => Ok(Self::EcapaTdnn),
            _ => Err(VoiceprintError::InvalidModel(
                "unsupported speaker embedding model identifier",
            )),
        }
    }

    const fn to_tag(self) -> u16 {
        match self {
            Self::CamPlusPlus => 1,
            Self::WeSpeaker => 2,
            Self::EcapaTdnn => 3,
        }
    }

    const fn from_tag(tag: u16) -> Result<Self, VoiceprintError> {
        match tag {
            1 => Ok(Self::CamPlusPlus),
            2 => Ok(Self::WeSpeaker),
            3 => Ok(Self::EcapaTdnn),
            _ => Err(VoiceprintError::InvalidModel("unknown stored model tag")),
        }
    }
}

/// Strictly local speaker embedding vector with redacted `Debug`/`Display`
/// and volatile zeroization on [`Drop`].
#[derive(Clone)]
pub struct VoiceprintEmbedding {
    model: SpeakerEmbeddingModelKind,
    values: Vec<f32>,
    l2_normalized: bool,
}

impl fmt::Debug for VoiceprintEmbedding {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.debug_struct("VoiceprintEmbedding")
            .field("model", &self.model.model_id())
            .field("dim", &self.values.len())
            .field("l2_normalized", &self.l2_normalized)
            .field("values", &"<redacted>")
            .finish()
    }
}

impl fmt::Display for VoiceprintEmbedding {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        write!(
            f,
            "VoiceprintEmbedding(model={}, dim={}, l2_normalized={}, values=<redacted>)",
            self.model.model_id(),
            self.values.len(),
            self.l2_normalized
        )
    }
}

impl Drop for VoiceprintEmbedding {
    fn drop(&mut self) {
        self.zeroize();
    }
}

impl VoiceprintEmbedding {
    /// Creates an embedding after validating dimensionality bounds and finiteness.
    /// If validation fails, the provided buffer is zeroized before returning.
    pub fn new(
        model: SpeakerEmbeddingModelKind,
        mut values: Vec<f32>,
    ) -> Result<Self, VoiceprintError> {
        if values.is_empty() {
            return Err(VoiceprintError::InvalidEmbedding(
                "embedding vector must not be empty",
            ));
        }
        if values.len() > MAX_EMBEDDING_DIM {
            zeroize_f32_slice(&mut values);
            return Err(VoiceprintError::InvalidEmbedding(
                "embedding dimensionality exceeds MAX_EMBEDDING_DIM",
            ));
        }
        if values.iter().any(|v| !v.is_finite()) {
            zeroize_f32_slice(&mut values);
            return Err(VoiceprintError::InvalidEmbedding(
                "embedding contains non-finite values",
            ));
        }
        Ok(Self {
            model,
            values,
            l2_normalized: false,
        })
    }

    /// Creates an L2-normalized embedding, rejecting empty, non-finite, or zero-norm vectors.
    pub fn new_normalized(
        model: SpeakerEmbeddingModelKind,
        values: Vec<f32>,
    ) -> Result<Self, VoiceprintError> {
        let mut embedding = Self::new(model, values)?;
        embedding.normalize_l2()?;
        Ok(embedding)
    }

    pub fn model(&self) -> SpeakerEmbeddingModelKind {
        self.model
    }

    pub fn dim(&self) -> usize {
        self.values.len()
    }

    pub fn is_empty(&self) -> bool {
        self.values.is_empty()
    }

    pub fn is_normalized(&self) -> bool {
        self.l2_normalized
    }

    pub fn as_slice(&self) -> &[f32] {
        &self.values
    }

    /// Computes the L2 norm in `f64` for stability. Returns `0.0` for empty or
    /// non-finite vectors.
    pub fn l2_norm(&self) -> f32 {
        let norm = compute_l2_norm_f64(&self.values);
        if norm.is_finite() {
            norm as f32
        } else {
            0.0
        }
    }

    /// Normalizes the embedding in-place to unit L2 length. Returns the original
    /// norm on success or [`VoiceprintError::ZeroNorm`] if the norm is degenerate.
    pub fn normalize_l2(&mut self) -> Result<f32, VoiceprintError> {
        if self.values.is_empty() {
            return Err(VoiceprintError::InvalidEmbedding(
                "embedding vector must not be empty",
            ));
        }
        if self.values.iter().any(|v| !v.is_finite()) {
            return Err(VoiceprintError::InvalidEmbedding(
                "embedding contains non-finite values",
            ));
        }
        let norm = compute_l2_norm_f64(&self.values);
        if !norm.is_finite() || norm <= MIN_VALID_NORM {
            return Err(VoiceprintError::ZeroNorm);
        }
        for val in &mut self.values {
            let scaled = f64::from(*val) / norm;
            if !scaled.is_finite() {
                return Err(VoiceprintError::InvalidEmbedding(
                    "normalization produced non-finite value",
                ));
            }
            *val = scaled as f32;
        }
        self.l2_normalized = true;
        Ok(norm as f32)
    }

    /// Returns an L2-normalized clone without modifying `self`.
    pub fn to_normalized(&self) -> Result<Self, VoiceprintError> {
        let mut copy = self.clone();
        if !copy.l2_normalized {
            copy.normalize_l2()?;
        } else if compute_l2_norm_f64(&copy.values) <= MIN_VALID_NORM {
            return Err(VoiceprintError::ZeroNorm);
        }
        Ok(copy)
    }

    /// Computes cosine similarity with another embedding. Returns `0.0` if models
    /// or dimensions differ, or if either vector is zero-norm or non-finite.
    pub fn similarity(&self, other: &Self) -> f32 {
        if self.model != other.model || self.values.len() != other.values.len() {
            return 0.0;
        }
        cosine_similarity(&self.values, &other.values)
    }

    /// Volatile-zeroizes and clears the backing embedding vector immediately.
    pub fn zeroize(&mut self) {
        zeroize_f32_slice(&mut self.values);
        self.values.clear();
        self.l2_normalized = false;
    }
}

/// Computes the L2 norm in `f64`, returning `0.0` if any element is non-finite.
fn compute_l2_norm_f64(values: &[f32]) -> f64 {
    let mut sum_sq: f64 = 0.0;
    for &v in values {
        if !v.is_finite() {
            return 0.0;
        }
        let d = f64::from(v);
        sum_sq += d * d;
    }
    if !sum_sq.is_finite() || sum_sq <= 0.0 {
        0.0
    } else {
        sum_sq.sqrt()
    }
}

/// Strictly redacted voiceprint metadata safe for UI display, diagnostics,
/// logs, and MCP responses. Never exposes vector bytes or private file paths.
#[derive(Debug, Clone, PartialEq, Eq, Default, Serialize, Deserialize)]
pub struct VoiceprintStatus {
    pub enrolled: bool,
    pub model_id: Option<String>,
    pub duration_ms: u64,
    pub updated_at_ms: u64,
}

impl VoiceprintStatus {
    /// Returns the canonical status for when no local voiceprint is enrolled.
    pub fn not_enrolled() -> Self {
        Self {
            enrolled: false,
            model_id: None,
            duration_ms: 0,
            updated_at_ms: 0,
        }
    }
}

/// Parsed binary voiceprint header (contains metadata only, no vector bytes).
struct DecodedHeader {
    model: SpeakerEmbeddingModelKind,
    l2_normalized: bool,
    duration_ms: u64,
    updated_at_ms: u64,
    dim: usize,
}

fn encode_voiceprint(
    embedding: &VoiceprintEmbedding,
    duration_ms: u64,
    updated_at_ms: u64,
) -> Result<Vec<u8>, VoiceprintError> {
    let dim = embedding.dim();
    if dim == 0 || dim > MAX_EMBEDDING_DIM {
        return Err(VoiceprintError::InvalidEmbedding(
            "embedding dimensionality out of bounds",
        ));
    }
    let body_len = FILE_HEADER_LEN + dim * std::mem::size_of::<f32>();
    let mut buf = Vec::with_capacity(body_len + FILE_FOOTER_LEN);

    buf.extend_from_slice(FILE_MAGIC);
    buf.extend_from_slice(&FILE_VERSION.to_le_bytes());
    buf.extend_from_slice(&embedding.model().to_tag().to_le_bytes());
    let flags: u32 = if embedding.is_normalized() {
        FLAG_L2_NORMALIZED
    } else {
        0
    };
    buf.extend_from_slice(&flags.to_le_bytes());
    buf.extend_from_slice(&duration_ms.to_le_bytes());
    buf.extend_from_slice(&updated_at_ms.to_le_bytes());
    buf.extend_from_slice(&(dim as u32).to_le_bytes());

    for &val in embedding.as_slice() {
        if !val.is_finite() {
            zeroize_bytes(&mut buf);
            return Err(VoiceprintError::InvalidEmbedding(
                "embedding contains non-finite values",
            ));
        }
        buf.extend_from_slice(&val.to_le_bytes());
    }

    let checksum = fnv1a_64(&buf);
    buf.extend_from_slice(&checksum.to_le_bytes());
    Ok(buf)
}

fn decode_header(bytes: &[u8]) -> Result<DecodedHeader, VoiceprintError> {
    if bytes.len() < FILE_HEADER_LEN + FILE_FOOTER_LEN {
        return Err(VoiceprintError::InvalidFormat("voiceprint file truncated"));
    }
    if &bytes[0..4] != FILE_MAGIC {
        return Err(VoiceprintError::InvalidFormat("invalid voiceprint magic"));
    }
    let version = u16::from_le_bytes([bytes[4], bytes[5]]);
    if version != FILE_VERSION {
        return Err(VoiceprintError::InvalidFormat(
            "unsupported voiceprint format version",
        ));
    }
    let model = SpeakerEmbeddingModelKind::from_tag(u16::from_le_bytes([bytes[6], bytes[7]]))?;
    let flags = u32::from_le_bytes([bytes[8], bytes[9], bytes[10], bytes[11]]);
    let l2_normalized = (flags & FLAG_L2_NORMALIZED) != 0;
    let duration_ms = u64::from_le_bytes([
        bytes[12], bytes[13], bytes[14], bytes[15], bytes[16], bytes[17], bytes[18], bytes[19],
    ]);
    let updated_at_ms = u64::from_le_bytes([
        bytes[20], bytes[21], bytes[22], bytes[23], bytes[24], bytes[25], bytes[26], bytes[27],
    ]);
    let dim = u32::from_le_bytes([bytes[28], bytes[29], bytes[30], bytes[31]]) as usize;
    if dim == 0 || dim > MAX_EMBEDDING_DIM {
        return Err(VoiceprintError::InvalidFormat(
            "stored embedding dimensionality out of bounds",
        ));
    }
    let expected_len = FILE_HEADER_LEN + dim * std::mem::size_of::<f32>() + FILE_FOOTER_LEN;
    if bytes.len() != expected_len {
        return Err(VoiceprintError::InvalidFormat(
            "voiceprint file length mismatch",
        ));
    }
    let body = &bytes[..bytes.len() - FILE_FOOTER_LEN];
    let stored_checksum = u64::from_le_bytes(
        bytes[bytes.len() - FILE_FOOTER_LEN..]
            .try_into()
            .map_err(|_| VoiceprintError::InvalidFormat("invalid checksum slice"))?,
    );
    if fnv1a_64(body) != stored_checksum {
        return Err(VoiceprintError::InvalidFormat(
            "voiceprint checksum mismatch",
        ));
    }
    Ok(DecodedHeader {
        model,
        l2_normalized,
        duration_ms,
        updated_at_ms,
        dim,
    })
}

fn decode_voiceprint(
    bytes: &[u8],
) -> Result<(VoiceprintEmbedding, VoiceprintStatus), VoiceprintError> {
    let header = decode_header(bytes)?;
    let mut values = Vec::with_capacity(header.dim);
    let data = &bytes[FILE_HEADER_LEN..FILE_HEADER_LEN + header.dim * std::mem::size_of::<f32>()];
    for chunk in data.as_chunks::<4>().0 {
        let val = f32::from_le_bytes(*chunk);
        if !val.is_finite() {
            zeroize_f32_slice(&mut values);
            return Err(VoiceprintError::InvalidEmbedding(
                "stored embedding contains non-finite values",
            ));
        }
        values.push(val);
    }
    let mut embedding = VoiceprintEmbedding::new(header.model, values)?;
    embedding.l2_normalized = header.l2_normalized;
    if compute_l2_norm_f64(embedding.as_slice()) <= MIN_VALID_NORM {
        return Err(VoiceprintError::ZeroNorm);
    }
    let status = VoiceprintStatus {
        enrolled: true,
        model_id: Some(header.model.model_id().to_string()),
        duration_ms: header.duration_ms,
        updated_at_ms: header.updated_at_ms,
    };
    Ok((embedding, status))
}

fn reject_if_symlink(
    path: &Path,
    msg: &'static str,
) -> Result<Option<fs::Metadata>, VoiceprintError> {
    match fs::symlink_metadata(path) {
        Ok(meta) => {
            if meta.file_type().is_symlink() {
                Err(VoiceprintError::SymlinkRejected(msg))
            } else {
                Ok(Some(meta))
            }
        }
        Err(err) if err.kind() == std::io::ErrorKind::NotFound => Ok(None),
        Err(_) => Err(VoiceprintError::IoError(
            "failed inspecting voiceprint path",
        )),
    }
}

fn sync_dir_best_effort(dir: &Path) {
    #[cfg(unix)]
    {
        if let Ok(file) = File::open(dir) {
            let _ = file.sync_all();
        }
    }
    #[cfg(not(unix))]
    {
        let _ = dir;
    }
}

fn set_mode_if_unix(path: &Path, mode: u32) -> Result<(), VoiceprintError> {
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        fs::set_permissions(path, fs::Permissions::from_mode(mode))
            .map_err(|_| VoiceprintError::IoError("failed enforcing voiceprint permissions"))?;
    }
    #[cfg(not(unix))]
    {
        let _ = (path, mode);
    }
    Ok(())
}

/// Pure-Rust local-only voiceprint store with atomic `0600` persistence,
/// `0700` directory enforcement on Unix, symlink rejection, and secure zeroed
/// deletion.
pub struct VoiceprintStore {
    dir: PathBuf,
}

impl fmt::Debug for VoiceprintStore {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.debug_struct("VoiceprintStore")
            .field("configured", &true)
            .field("local_only", &VOICEPRINT_LOCAL_ONLY_INVARIANT)
            .field("path", &"<redacted>")
            .finish()
    }
}

impl VoiceprintStore {
    /// Creates a store handle pointing at `dir` without exposing the path in
    /// `Debug` or status outputs. No filesystem mutation occurs until [`Self::save`].
    pub fn new(dir: impl Into<PathBuf>) -> Result<Self, VoiceprintError> {
        let dir = dir.into();
        if dir.as_os_str().is_empty() {
            return Err(VoiceprintError::InvalidFormat(
                "voiceprint storage directory must not be empty",
            ));
        }
        Ok(Self { dir })
    }

    /// Returns the default POSIX `$XDG_DATA_HOME/mumbo/voiceprints` path when
    /// available on Unix targets.
    #[cfg(unix)]
    pub fn default_posix_dir() -> Option<PathBuf> {
        if let Some(xdg) = std::env::var_os("XDG_DATA_HOME") {
            if !xdg.is_empty() {
                return Some(PathBuf::from(xdg).join("mumbo").join("voiceprints"));
            }
        }
        let home = std::env::var_os("HOME")?;
        if home.is_empty() {
            return None;
        }
        Some(
            PathBuf::from(home)
                .join(".local")
                .join("share")
                .join("mumbo")
                .join("voiceprints"),
        )
    }

    fn file_path(&self) -> PathBuf {
        self.dir.join(VOICEPRINT_FILENAME)
    }

    fn next_temp_path(&self) -> PathBuf {
        let seq = TEMP_FILE_SEQ.fetch_add(1, Ordering::Relaxed);
        self.dir
            .join(format!(".voiceprint.tmp.{}.{seq}", std::process::id()))
    }

    fn ensure_secure_dir(&self) -> Result<(), VoiceprintError> {
        match reject_if_symlink(&self.dir, "voiceprint directory must not be a symlink")? {
            Some(meta) => {
                if !meta.file_type().is_dir() {
                    return Err(VoiceprintError::IoError(
                        "voiceprint storage path is not a directory",
                    ));
                }
            }
            None => {
                let mut builder = fs::DirBuilder::new();
                builder.recursive(true);
                #[cfg(unix)]
                {
                    use std::os::unix::fs::DirBuilderExt;
                    builder.mode(0o700);
                }
                builder.create(&self.dir).map_err(|_| {
                    VoiceprintError::IoError("failed creating voiceprint directory")
                })?;
            }
        }
        set_mode_if_unix(&self.dir, 0o700)?;
        Ok(())
    }

    fn read_verified_bytes(&self) -> Result<Option<Vec<u8>>, VoiceprintError> {
        if let Some(dir_meta) =
            reject_if_symlink(&self.dir, "voiceprint directory must not be a symlink")?
        {
            if !dir_meta.file_type().is_dir() {
                return Err(VoiceprintError::IoError(
                    "voiceprint storage path is not a directory",
                ));
            }
        } else {
            return Ok(None);
        }

        let path = self.file_path();
        let Some(link_meta) = reject_if_symlink(&path, "voiceprint file must not be a symlink")?
        else {
            return Ok(None);
        };
        if !link_meta.file_type().is_file() {
            return Err(VoiceprintError::InvalidFormat(
                "voiceprint path is not a regular file",
            ));
        }
        if link_meta.len() > MAX_VOICEPRINT_FILE_BYTES as u64 {
            return Err(VoiceprintError::InvalidFormat(
                "voiceprint file exceeds maximum allowed size",
            ));
        }

        let file = File::open(&path)
            .map_err(|_| VoiceprintError::IoError("failed opening voiceprint file"))?;
        let file_meta = file
            .metadata()
            .map_err(|_| VoiceprintError::IoError("failed reading voiceprint metadata"))?;
        if !file_meta.file_type().is_file() {
            return Err(VoiceprintError::InvalidFormat(
                "opened voiceprint path is not a regular file",
            ));
        }

        #[cfg(unix)]
        {
            use std::os::unix::fs::MetadataExt;
            if link_meta.dev() != file_meta.dev() || link_meta.ino() != file_meta.ino() {
                return Err(VoiceprintError::SymlinkRejected(
                    "voiceprint file changed during open",
                ));
            }
            if (file_meta.mode() & 0o077) != 0 {
                return Err(VoiceprintError::InsecurePermissions(
                    "voiceprint file must not be accessible by group or others",
                ));
            }
        }

        let capacity = (file_meta.len() as usize).min(MAX_VOICEPRINT_FILE_BYTES);
        let mut buf = Vec::with_capacity(capacity);
        let limit = (MAX_VOICEPRINT_FILE_BYTES as u64) + 1;
        let read_res = file.take(limit).read_to_end(&mut buf);
        if read_res.is_err() {
            zeroize_bytes(&mut buf);
            return Err(VoiceprintError::IoError("failed reading voiceprint file"));
        }
        if buf.len() > MAX_VOICEPRINT_FILE_BYTES {
            zeroize_bytes(&mut buf);
            return Err(VoiceprintError::InvalidFormat(
                "voiceprint file exceeds maximum allowed size",
            ));
        }
        Ok(Some(buf))
    }

    /// Atomically persists an L2-normalized copy of `embedding` with `0600`
    /// permissions (`0700` directory) on Unix, rejecting symlinks.
    pub fn save(
        &self,
        embedding: &VoiceprintEmbedding,
        duration_ms: u64,
        updated_at_ms: u64,
    ) -> Result<VoiceprintStatus, VoiceprintError> {
        let normalized = embedding.to_normalized()?;
        let mut encoded = encode_voiceprint(&normalized, duration_ms, updated_at_ms)?;
        drop(normalized);

        if let Err(err) = self.ensure_secure_dir() {
            zeroize_bytes(&mut encoded);
            return Err(err);
        }

        let target = self.file_path();
        if let Some(meta) =
            match reject_if_symlink(&target, "voiceprint target must not be a symlink") {
                Ok(m) => m,
                Err(err) => {
                    zeroize_bytes(&mut encoded);
                    return Err(err);
                }
            }
        {
            if !meta.file_type().is_file() {
                zeroize_bytes(&mut encoded);
                return Err(VoiceprintError::InvalidFormat(
                    "voiceprint target is not a regular file",
                ));
            }
        }

        let tmp_path = self.next_temp_path();
        let mut opts = OpenOptions::new();
        opts.write(true).create_new(true);
        #[cfg(unix)]
        {
            use std::os::unix::fs::OpenOptionsExt;
            opts.mode(0o600);
        }
        let mut file = match opts.open(&tmp_path) {
            Ok(f) => f,
            Err(_) => {
                zeroize_bytes(&mut encoded);
                return Err(VoiceprintError::IoError(
                    "failed creating voiceprint temp file",
                ));
            }
        };

        let write_result = (|| -> Result<(), VoiceprintError> {
            file.write_all(&encoded)
                .map_err(|_| VoiceprintError::IoError("failed writing voiceprint temp file"))?;
            #[cfg(unix)]
            {
                use std::os::unix::fs::PermissionsExt;
                file.set_permissions(fs::Permissions::from_mode(0o600))
                    .map_err(|_| {
                        VoiceprintError::IoError("failed setting 0600 voiceprint permissions")
                    })?;
            }
            file.sync_all()
                .map_err(|_| VoiceprintError::IoError("failed syncing voiceprint temp file"))?;
            Ok(())
        })();

        zeroize_bytes(&mut encoded);
        drop(file);

        if let Err(err) = write_result {
            let _ = fs::remove_file(&tmp_path);
            return Err(err);
        }

        if let Err(err) = reject_if_symlink(&target, "voiceprint target became a symlink") {
            let _ = fs::remove_file(&tmp_path);
            return Err(err);
        }

        if fs::rename(&tmp_path, &target).is_err() {
            let _ = fs::remove_file(&tmp_path);
            return Err(VoiceprintError::IoError(
                "failed atomically renaming voiceprint file",
            ));
        }

        sync_dir_best_effort(&self.dir);

        Ok(VoiceprintStatus {
            enrolled: true,
            model_id: Some(embedding.model().model_id().to_string()),
            duration_ms,
            updated_at_ms,
        })
    }

    /// Loads and validates the stored voiceprint embedding, returning `Ok(None)`
    /// if no voiceprint is currently stored.
    pub fn load(&self) -> Result<Option<(VoiceprintEmbedding, VoiceprintStatus)>, VoiceprintError> {
        let Some(mut bytes) = self.read_verified_bytes()? else {
            return Ok(None);
        };
        let decoded = decode_voiceprint(&bytes);
        zeroize_bytes(&mut bytes);
        decoded.map(Some)
    }

    /// Returns strictly redacted enrollment status without exposing embedding
    /// bytes or absolute file paths.
    pub fn status(&self) -> Result<VoiceprintStatus, VoiceprintError> {
        let Some(mut bytes) = self.read_verified_bytes()? else {
            return Ok(VoiceprintStatus::not_enrolled());
        };
        let header = decode_header(&bytes);
        zeroize_bytes(&mut bytes);
        let header = header?;
        Ok(VoiceprintStatus {
            enrolled: true,
            model_id: Some(header.model.model_id().to_string()),
            duration_ms: header.duration_ms,
            updated_at_ms: header.updated_at_ms,
        })
    }

    /// Best-effort zero-overwrites and removes the persisted voiceprint file.
    /// Symlink targets are rejected without following or deleting their target.
    pub fn delete(&self) -> Result<(), VoiceprintError> {
        if let Some(dir_meta) =
            reject_if_symlink(&self.dir, "voiceprint directory must not be a symlink")?
        {
            if !dir_meta.file_type().is_dir() {
                return Err(VoiceprintError::IoError(
                    "voiceprint storage path is not a directory",
                ));
            }
        } else {
            return Ok(());
        }

        let path = self.file_path();
        let Some(meta) = reject_if_symlink(&path, "voiceprint file must not be a symlink")? else {
            return Ok(());
        };
        if !meta.file_type().is_file() {
            return Err(VoiceprintError::InvalidFormat(
                "voiceprint path is not a regular file",
            ));
        }

        let overwrite_len = (meta.len() as usize).min(MAX_VOICEPRINT_FILE_BYTES);
        if overwrite_len > 0 {
            if let Ok(mut file) = OpenOptions::new().write(true).open(&path) {
                let is_same_regular_file = file
                    .metadata()
                    .map(|fm| {
                        let regular = fm.file_type().is_file();
                        #[cfg(unix)]
                        {
                            use std::os::unix::fs::MetadataExt;
                            regular && fm.dev() == meta.dev() && fm.ino() == meta.ino()
                        }
                        #[cfg(not(unix))]
                        {
                            regular
                        }
                    })
                    .unwrap_or(false);
                if is_same_regular_file {
                    let zeros = vec![0u8; overwrite_len];
                    let _ = file.write_all(&zeros);
                    let _ = file.sync_all();
                }
            }
        }

        fs::remove_file(&path)
            .map_err(|_| VoiceprintError::IoError("failed deleting voiceprint file"))?;
        sync_dir_best_effort(&self.dir);
        Ok(())
    }
}

/// Configuration for [`VoiceprintEnrollmentSession`].
#[derive(Debug, Clone, Copy, PartialEq, Serialize, Deserialize)]
pub struct EnrollmentConfig {
    pub model: SpeakerEmbeddingModelKind,
    pub sample_rate_hz: u32,
    pub min_duration_ms: u64,
    pub max_duration_ms: u64,
    pub active_speech_rms_threshold: f32,
}

impl Default for EnrollmentConfig {
    fn default() -> Self {
        Self {
            model: SpeakerEmbeddingModelKind::CamPlusPlus,
            sample_rate_hz: ENROLLMENT_SAMPLE_RATE_HZ,
            min_duration_ms: ENROLLMENT_MIN_DURATION_MS,
            max_duration_ms: ENROLLMENT_MAX_DURATION_MS,
            active_speech_rms_threshold: ENROLLMENT_DEFAULT_ACTIVE_RMS_THRESHOLD,
        }
    }
}

impl EnrollmentConfig {
    fn validate(&self) -> Result<(), VoiceprintError> {
        if self.sample_rate_hz == 0 {
            return Err(VoiceprintError::InvalidDuration(
                "enrollment sample_rate_hz must be non-zero",
            ));
        }
        if self.min_duration_ms < ENROLLMENT_MIN_DURATION_MS {
            return Err(VoiceprintError::InvalidDuration(
                "enrollment min_duration_ms must be at least 5000 ms",
            ));
        }
        if self.max_duration_ms > ENROLLMENT_MAX_DURATION_MS {
            return Err(VoiceprintError::InvalidDuration(
                "enrollment max_duration_ms must not exceed 10000 ms",
            ));
        }
        if self.min_duration_ms > self.max_duration_ms {
            return Err(VoiceprintError::InvalidDuration(
                "enrollment min_duration_ms must not exceed max_duration_ms",
            ));
        }
        Ok(())
    }

    fn ms_to_samples(&self, ms: u64) -> usize {
        ((u128::from(self.sample_rate_hz) * u128::from(ms)) / 1_000) as usize
    }

    fn samples_to_ms(&self, samples: usize) -> u64 {
        if self.sample_rate_hz == 0 {
            return 0;
        }
        ((samples as u128 * 1_000) / u128::from(self.sample_rate_hz)) as u64
    }
}

/// Lifecycle state of a [`VoiceprintEnrollmentSession`].
#[derive(Debug, Clone, Copy, PartialEq, Eq, Default, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum EnrollmentState {
    #[default]
    Collecting,
    Ready,
    Full,
    Finalized,
    Cancelled,
}

/// Redacted progress snapshot emitted while accumulating enrollment PCM16 audio.
#[derive(Debug, Clone, Copy, PartialEq, Serialize, Deserialize)]
pub struct EnrollmentProgress {
    pub state: EnrollmentState,
    pub buffered_samples: usize,
    pub max_samples: usize,
    pub buffered_duration_ms: u64,
    pub active_speech_ms: u64,
    pub min_duration_ms: u64,
    pub max_duration_ms: u64,
    pub progress_fraction: f32,
    pub is_clipped: bool,
    pub last_rms: f32,
    pub can_finalize: bool,
}

/// Owned, zeroizing buffer of validated enrollment PCM16 samples handed off
/// to an on-device speaker-embedding extractor and cleared immediately after use.
pub struct EnrollmentAudioBuffer {
    model: SpeakerEmbeddingModelKind,
    sample_rate_hz: u32,
    active_speech_ms: u64,
    duration_ms: u64,
    samples: Vec<i16>,
}

impl fmt::Debug for EnrollmentAudioBuffer {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.debug_struct("EnrollmentAudioBuffer")
            .field("model", &self.model.model_id())
            .field("sample_rate_hz", &self.sample_rate_hz)
            .field("sample_count", &self.samples.len())
            .field("duration_ms", &self.duration_ms)
            .field("active_speech_ms", &self.active_speech_ms)
            .field("samples", &"<redacted>")
            .finish()
    }
}

impl Drop for EnrollmentAudioBuffer {
    fn drop(&mut self) {
        self.zeroize();
    }
}

impl EnrollmentAudioBuffer {
    pub fn model(&self) -> SpeakerEmbeddingModelKind {
        self.model
    }

    pub fn sample_rate_hz(&self) -> u32 {
        self.sample_rate_hz
    }

    pub fn duration_ms(&self) -> u64 {
        self.duration_ms
    }

    pub fn active_speech_ms(&self) -> u64 {
        self.active_speech_ms
    }

    pub fn as_slice(&self) -> &[i16] {
        &self.samples
    }

    /// Volatile-zeroizes and clears the buffered raw PCM16 audio immediately.
    pub fn zeroize(&mut self) {
        zeroize_i16_slice(&mut self.samples);
        self.samples.clear();
        self.samples.shrink_to_fit();
    }
}

/// Accumulates 5–10 s of 48 kHz mono PCM16 frames for local voiceprint
/// enrollment, bounded by a hard memory cap and zeroized on `cancel` / `Drop`.
pub struct VoiceprintEnrollmentSession {
    config: EnrollmentConfig,
    samples: Vec<i16>,
    min_samples: usize,
    max_samples: usize,
    active_speech_samples: usize,
    state: EnrollmentState,
    last_rms: f32,
    last_frame_clipped: bool,
    clipped_frame_count: u64,
}

impl fmt::Debug for VoiceprintEnrollmentSession {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.debug_struct("VoiceprintEnrollmentSession")
            .field("model", &self.config.model.model_id())
            .field("state", &self.state)
            .field("buffered_samples", &self.samples.len())
            .field("max_samples", &self.max_samples)
            .field("active_speech_samples", &self.active_speech_samples)
            .field("samples", &"<redacted>")
            .finish()
    }
}

impl Drop for VoiceprintEnrollmentSession {
    fn drop(&mut self) {
        self.zeroize_buffer();
    }
}

impl VoiceprintEnrollmentSession {
    /// Creates a default 48 kHz, 5–10 s enrollment session for `model`.
    pub fn new(model: SpeakerEmbeddingModelKind) -> Self {
        let config = EnrollmentConfig {
            model,
            ..EnrollmentConfig::default()
        };
        let min_samples = config.ms_to_samples(config.min_duration_ms);
        let max_samples = config
            .ms_to_samples(config.max_duration_ms)
            .min(ENROLLMENT_MAX_SAMPLES);
        Self {
            config,
            samples: Vec::new(),
            min_samples,
            max_samples,
            active_speech_samples: 0,
            state: EnrollmentState::Collecting,
            last_rms: 0.0,
            last_frame_clipped: false,
            clipped_frame_count: 0,
        }
    }

    /// Creates an enrollment session with validated custom configuration.
    pub fn with_config(mut config: EnrollmentConfig) -> Result<Self, VoiceprintError> {
        config.validate()?;
        config.active_speech_rms_threshold = if config.active_speech_rms_threshold.is_finite() {
            config.active_speech_rms_threshold.clamp(0.0, 1.0)
        } else {
            ENROLLMENT_DEFAULT_ACTIVE_RMS_THRESHOLD
        };
        let min_samples = config.ms_to_samples(config.min_duration_ms);
        let max_samples = config
            .ms_to_samples(config.max_duration_ms)
            .min(ENROLLMENT_MAX_SAMPLES);
        if min_samples == 0 || min_samples > max_samples {
            return Err(VoiceprintError::InvalidDuration(
                "enrollment sample bounds exceed hard cap",
            ));
        }
        Ok(Self {
            config,
            samples: Vec::new(),
            min_samples,
            max_samples,
            active_speech_samples: 0,
            state: EnrollmentState::Collecting,
            last_rms: 0.0,
            last_frame_clipped: false,
            clipped_frame_count: 0,
        })
    }

    fn zeroize_buffer(&mut self) {
        zeroize_i16_slice(&mut self.samples);
        self.samples.clear();
        self.samples.shrink_to_fit();
    }

    pub fn state(&self) -> EnrollmentState {
        self.state
    }

    pub fn model(&self) -> SpeakerEmbeddingModelKind {
        self.config.model
    }

    pub fn buffered_samples(&self) -> usize {
        self.samples.len()
    }

    pub fn buffered_duration_ms(&self) -> u64 {
        self.config.samples_to_ms(self.samples.len())
    }

    pub fn active_speech_ms(&self) -> u64 {
        self.config.samples_to_ms(self.active_speech_samples)
    }

    pub fn clipped_frame_count(&self) -> u64 {
        self.clipped_frame_count
    }

    pub fn is_cancelled(&self) -> bool {
        self.state == EnrollmentState::Cancelled
    }

    pub fn is_finalized(&self) -> bool {
        self.state == EnrollmentState::Finalized
    }

    /// Returns a redacted progress snapshot.
    pub fn progress(&self) -> EnrollmentProgress {
        let active_ms = self.active_speech_ms();
        let buffered_ms = self.buffered_duration_ms();
        let denom = self.config.min_duration_ms.max(1) as f32;
        let fraction = (active_ms as f32 / denom).clamp(0.0, 1.0);
        let can_finalize = matches!(self.state, EnrollmentState::Ready | EnrollmentState::Full)
            && self.samples.len() >= self.min_samples
            && self.active_speech_samples >= self.min_samples;
        EnrollmentProgress {
            state: self.state,
            buffered_samples: self.samples.len(),
            max_samples: self.max_samples,
            buffered_duration_ms: buffered_ms,
            active_speech_ms: active_ms,
            min_duration_ms: self.config.min_duration_ms,
            max_duration_ms: self.config.max_duration_ms,
            progress_fraction: fraction,
            is_clipped: self.last_frame_clipped,
            last_rms: self.last_rms,
            can_finalize,
        }
    }

    /// Appends a mono PCM16 capture frame, strictly capped at `max_duration_ms`.
    pub fn push_frame(&mut self, pcm_i16: &[i16]) -> Result<EnrollmentProgress, VoiceprintError> {
        match self.state {
            EnrollmentState::Cancelled => return Err(VoiceprintError::EnrollmentCancelled),
            EnrollmentState::Finalized => return Err(VoiceprintError::EnrollmentFinalized),
            EnrollmentState::Collecting | EnrollmentState::Ready | EnrollmentState::Full => {}
        }

        let remaining = self.max_samples.saturating_sub(self.samples.len());
        let take = pcm_i16.len().min(remaining);
        if take > 0 {
            let slice = &pcm_i16[..take];
            let rms = compute_rms_level_i16(slice);
            self.last_rms = if rms.is_finite() {
                rms.clamp(0.0, 1.0)
            } else {
                0.0
            };
            let clipped = slice
                .iter()
                .any(|&s| i32::from(s).abs() >= i32::from(ENROLLMENT_CLIPPING_THRESHOLD_I16));
            self.last_frame_clipped = clipped;
            if clipped {
                self.clipped_frame_count = self.clipped_frame_count.saturating_add(1);
            }
            if self.last_rms >= self.config.active_speech_rms_threshold {
                self.active_speech_samples = self
                    .active_speech_samples
                    .saturating_add(take)
                    .min(self.max_samples);
            }
            self.samples.extend_from_slice(slice);
        }

        if self.samples.len() >= self.max_samples {
            self.state = EnrollmentState::Full;
        } else if self.active_speech_samples >= self.min_samples
            && self.samples.len() >= self.min_samples
        {
            self.state = EnrollmentState::Ready;
        } else {
            self.state = EnrollmentState::Collecting;
        }

        Ok(self.progress())
    }

    /// Cancels enrollment and volatile-zeroizes all buffered PCM immediately.
    pub fn cancel(&mut self) {
        self.zeroize_buffer();
        self.active_speech_samples = 0;
        self.last_rms = 0.0;
        self.last_frame_clipped = false;
        self.state = EnrollmentState::Cancelled;
    }

    /// Finalizes enrollment if at least `min_duration_ms` of active speech has
    /// been collected, returning a zeroizing [`EnrollmentAudioBuffer`].
    pub fn finalize(&mut self) -> Result<EnrollmentAudioBuffer, VoiceprintError> {
        match self.state {
            EnrollmentState::Cancelled => return Err(VoiceprintError::EnrollmentCancelled),
            EnrollmentState::Finalized => return Err(VoiceprintError::EnrollmentFinalized),
            EnrollmentState::Collecting | EnrollmentState::Ready | EnrollmentState::Full => {}
        }
        if self.samples.len() < self.min_samples || self.active_speech_samples < self.min_samples {
            return Err(VoiceprintError::InvalidDuration(
                "enrollment requires at least 5 seconds of active speech",
            ));
        }

        let duration_ms = self.buffered_duration_ms();
        let active_speech_ms = self.active_speech_ms();
        let samples = std::mem::take(&mut self.samples);
        self.active_speech_samples = 0;
        self.last_rms = 0.0;
        self.last_frame_clipped = false;
        self.state = EnrollmentState::Finalized;

        Ok(EnrollmentAudioBuffer {
            model: self.config.model,
            sample_rate_hz: self.config.sample_rate_hz,
            active_speech_ms,
            duration_ms,
            samples,
        })
    }

    /// Finalizes enrollment, invokes an on-device embedding extractor, zeroes
    /// the raw PCM buffer unconditionally before returning, and returns the
    /// L2-normalized embedding together with its enrollment duration in ms.
    pub fn finalize_with_extractor<F>(
        &mut self,
        extractor: F,
    ) -> Result<(VoiceprintEmbedding, u64), VoiceprintError>
    where
        F: FnOnce(&[i16], u32, SpeakerEmbeddingModelKind) -> Result<Vec<f32>, VoiceprintError>,
    {
        let mut audio = self.finalize()?;
        let duration_ms = audio.duration_ms();
        let raw_result = extractor(audio.as_slice(), audio.sample_rate_hz(), audio.model());
        audio.zeroize();
        let raw_values = raw_result?;
        let embedding = VoiceprintEmbedding::new_normalized(self.config.model, raw_values)?;
        Ok((embedding, duration_ms))
    }
}

/// Sanitizes a cosine similarity value into `[-1.0, 1.0]`, returning `0.0` for
/// `NaN` or `±Inf`.
#[inline]
pub fn sanitize_cosine_similarity(value: f32) -> f32 {
    if value.is_finite() {
        value.clamp(-1.0, 1.0)
    } else {
        0.0
    }
}

/// Pure-Rust cosine similarity in `[-1.0, 1.0]`.
///
/// Fails closed returning `0.0` on empty slices, length mismatches, any
/// non-finite (`NaN` / `±Inf`) element, or zero-norm vectors.
pub fn cosine_similarity(a: &[f32], b: &[f32]) -> f32 {
    if a.is_empty() || a.len() != b.len() {
        return 0.0;
    }
    let mut dot: f64 = 0.0;
    let mut norm_a_sq: f64 = 0.0;
    let mut norm_b_sq: f64 = 0.0;

    for (&x, &y) in a.iter().zip(b.iter()) {
        if !x.is_finite() || !y.is_finite() {
            return 0.0;
        }
        let xd = f64::from(x);
        let yd = f64::from(y);
        dot += xd * yd;
        norm_a_sq += xd * xd;
        norm_b_sq += yd * yd;
    }

    if !dot.is_finite() || !norm_a_sq.is_finite() || !norm_b_sq.is_finite() {
        return 0.0;
    }
    let denom = norm_a_sq.sqrt() * norm_b_sq.sqrt();
    if !denom.is_finite() || denom <= MIN_VALID_NORM {
        return 0.0;
    }
    sanitize_cosine_similarity((dot / denom) as f32)
}

/// Allocation-free (after construction) sliding-window mean smoother for cosine
/// similarity scores.
#[derive(Debug, Clone)]
pub struct CosineScoreSmoother {
    ring: Vec<f32>,
    cursor: usize,
    filled: usize,
    current: f32,
}

impl CosineScoreSmoother {
    /// Creates a smoother retaining up to `window_size` samples (`1..=256`).
    pub fn new(window_size: usize) -> Self {
        let cap = window_size.clamp(1, MAX_COSINE_SMOOTHING_WINDOW);
        Self {
            ring: vec![0.0; cap],
            cursor: 0,
            filled: 0,
            current: 0.0,
        }
    }

    pub fn window_size(&self) -> usize {
        self.ring.len()
    }

    pub fn len(&self) -> usize {
        self.filled
    }

    pub fn is_empty(&self) -> bool {
        self.filled == 0
    }

    pub fn current(&self) -> f32 {
        self.current
    }

    pub fn reset(&mut self) {
        self.ring.fill(0.0);
        self.cursor = 0;
        self.filled = 0;
        self.current = 0.0;
    }

    /// Pushes a raw cosine similarity score (sanitizing `NaN`/`±Inf` to `0.0`)
    /// and returns the updated sliding-window average in `[-1.0, 1.0]`.
    pub fn push(&mut self, score: f32) -> f32 {
        let sanitized = sanitize_cosine_similarity(score);
        self.ring[self.cursor] = sanitized;
        self.cursor = (self.cursor + 1) % self.ring.len();
        if self.filled < self.ring.len() {
            self.filled += 1;
        }
        let sum: f64 = self.ring[..self.filled].iter().map(|&v| f64::from(v)).sum();
        let mean = if self.filled == 0 {
            0.0
        } else {
            (sum / self.filled as f64) as f32
        };
        self.current = sanitize_cosine_similarity(mean);
        self.current
    }
}

/// Hysteresis parameters for [`CosineGateState`].
#[derive(Debug, Clone, Copy, PartialEq, Serialize, Deserialize)]
pub struct CosineGateConfig {
    /// Smoothed cosine similarity at or above which the gate opens.
    pub open_threshold: f32,
    /// Smoothed cosine similarity below which hold countdown begins.
    pub release_threshold: f32,
    /// Hold duration in ms before transitioning from `Hold` to `Closed`.
    pub hold_duration_ms: u64,
    /// Sliding-window length in frames for [`CosineScoreSmoother`].
    pub smoothing_window_frames: usize,
    /// Soft `p_target` floor emitted when `Closed`.
    pub floor_probability: f32,
    /// Smoothing factor in `(0, 1]` when `p_target` is rising.
    pub attack_alpha: f32,
    /// Smoothing factor in `(0, 1]` when `p_target` is falling.
    pub release_alpha: f32,
}

impl Default for CosineGateConfig {
    fn default() -> Self {
        Self {
            open_threshold: DEFAULT_COSINE_OPEN_THRESHOLD,
            release_threshold: DEFAULT_COSINE_RELEASE_THRESHOLD,
            hold_duration_ms: DEFAULT_COSINE_HOLD_DURATION_MS,
            smoothing_window_frames: DEFAULT_COSINE_SMOOTHING_WINDOW,
            floor_probability: DEFAULT_COSINE_FLOOR_PROBABILITY,
            attack_alpha: DEFAULT_COSINE_ATTACK_ALPHA,
            release_alpha: DEFAULT_COSINE_RELEASE_ALPHA,
        }
    }
}

impl CosineGateConfig {
    /// Returns a sanitized copy with finite clamped thresholds and valid ordering.
    pub fn sanitized(self) -> Self {
        let open_threshold = if self.open_threshold.is_finite() {
            self.open_threshold.clamp(-1.0, 1.0)
        } else {
            DEFAULT_COSINE_OPEN_THRESHOLD
        };
        let mut release_threshold = if self.release_threshold.is_finite() {
            self.release_threshold.clamp(-1.0, 1.0)
        } else {
            DEFAULT_COSINE_RELEASE_THRESHOLD
        };
        if release_threshold > open_threshold {
            release_threshold = open_threshold;
        }
        let floor_probability = if self.floor_probability.is_finite() {
            self.floor_probability.clamp(0.0, 1.0)
        } else {
            DEFAULT_COSINE_FLOOR_PROBABILITY
        };
        let attack_alpha = if self.attack_alpha.is_finite() {
            self.attack_alpha.clamp(0.01, 1.0)
        } else {
            DEFAULT_COSINE_ATTACK_ALPHA
        };
        let release_alpha = if self.release_alpha.is_finite() {
            self.release_alpha.clamp(0.01, 1.0)
        } else {
            DEFAULT_COSINE_RELEASE_ALPHA
        };
        Self {
            open_threshold,
            release_threshold,
            hold_duration_ms: self.hold_duration_ms,
            smoothing_window_frames: self
                .smoothing_window_frames
                .clamp(1, MAX_COSINE_SMOOTHING_WINDOW),
            floor_probability,
            attack_alpha,
            release_alpha,
        }
    }
}

/// Hysteresis state machine phase for the L2a cosine speaker gate.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Default, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum CosineGatePhase {
    #[default]
    Closed,
    Open,
    Hold,
}

/// Per-frame output from [`CosineGateState::update`].
#[derive(Debug, Clone, Copy, PartialEq, Default, Serialize, Deserialize)]
pub struct CosineGateOutput {
    pub phase: CosineGatePhase,
    pub raw_similarity: f32,
    pub smoothed_similarity: f32,
    pub p_target: f32,
    pub gate_open: bool,
}

/// Sliding-window cosine similarity gate with open/hold/release hysteresis
/// producing refined target-speech probability $p_{\text{target}} \in [0.0, 1.0]$.
#[derive(Debug, Clone)]
pub struct CosineGateState {
    config: CosineGateConfig,
    smoother: CosineScoreSmoother,
    phase: CosineGatePhase,
    hold_elapsed_ms: u64,
    p_target: f32,
}

impl Default for CosineGateState {
    fn default() -> Self {
        Self::new(CosineGateConfig::default())
    }
}

impl CosineGateState {
    pub fn new(config: CosineGateConfig) -> Self {
        let config = config.sanitized();
        let smoother = CosineScoreSmoother::new(config.smoothing_window_frames);
        Self {
            config,
            smoother,
            phase: CosineGatePhase::Closed,
            hold_elapsed_ms: 0,
            p_target: config.floor_probability,
        }
    }

    pub fn config(&self) -> CosineGateConfig {
        self.config
    }

    pub fn phase(&self) -> CosineGatePhase {
        self.phase
    }

    pub fn p_target(&self) -> f32 {
        self.p_target
    }

    pub fn smoothed_similarity(&self) -> f32 {
        self.smoother.current()
    }

    pub fn is_open(&self) -> bool {
        matches!(self.phase, CosineGatePhase::Open | CosineGatePhase::Hold)
    }

    pub fn reset(&mut self) {
        self.smoother.reset();
        self.phase = CosineGatePhase::Closed;
        self.hold_elapsed_ms = 0;
        self.p_target = self.config.floor_probability;
    }

    /// Advances the gate by one frame using `raw_similarity` and `frame_duration_ms`.
    pub fn update(&mut self, raw_similarity: f32, frame_duration_ms: u64) -> CosineGateOutput {
        let raw = sanitize_cosine_similarity(raw_similarity);
        let smoothed = self.smoother.push(raw);

        match self.phase {
            CosineGatePhase::Closed => {
                if smoothed >= self.config.open_threshold {
                    self.phase = CosineGatePhase::Open;
                    self.hold_elapsed_ms = 0;
                }
            }
            CosineGatePhase::Open => {
                if smoothed < self.config.release_threshold {
                    if self.config.hold_duration_ms == 0
                        || frame_duration_ms >= self.config.hold_duration_ms
                    {
                        self.phase = CosineGatePhase::Closed;
                        self.hold_elapsed_ms = 0;
                    } else {
                        self.phase = CosineGatePhase::Hold;
                        self.hold_elapsed_ms = frame_duration_ms;
                    }
                }
            }
            CosineGatePhase::Hold => {
                if smoothed >= self.config.release_threshold {
                    self.phase = CosineGatePhase::Open;
                    self.hold_elapsed_ms = 0;
                } else {
                    self.hold_elapsed_ms = self.hold_elapsed_ms.saturating_add(frame_duration_ms);
                    if self.hold_elapsed_ms >= self.config.hold_duration_ms {
                        self.phase = CosineGatePhase::Closed;
                        self.hold_elapsed_ms = 0;
                    }
                }
            }
        }

        let target_p = match self.phase {
            CosineGatePhase::Closed => self.config.floor_probability,
            CosineGatePhase::Hold => self.config.floor_probability.max(0.5),
            CosineGatePhase::Open => {
                if smoothed >= self.config.open_threshold {
                    1.0
                } else {
                    let span = self.config.open_threshold - self.config.release_threshold;
                    if span <= 1.0e-6 {
                        1.0
                    } else {
                        let t = ((smoothed - self.config.release_threshold) / span).clamp(0.0, 1.0);
                        (0.5 + 0.5 * t).clamp(self.config.floor_probability, 1.0)
                    }
                }
            }
        };

        let alpha = if target_p >= self.p_target {
            self.config.attack_alpha
        } else {
            self.config.release_alpha
        };
        let next_p = self.p_target + alpha * (target_p - self.p_target);
        self.p_target = if next_p.is_finite() {
            next_p.clamp(0.0, 1.0)
        } else {
            0.0
        };

        CosineGateOutput {
            phase: self.phase,
            raw_similarity: raw,
            smoothed_similarity: smoothed,
            p_target: self.p_target,
            gate_open: self.is_open(),
        }
    }

    /// Convenience helper computing cosine similarity against an enrolled
    /// [`VoiceprintEmbedding`] before advancing the gate.
    pub fn update_from_embedding(
        &mut self,
        enrolled: &VoiceprintEmbedding,
        candidate: &[f32],
        frame_duration_ms: u64,
    ) -> CosineGateOutput {
        let sim = cosine_similarity(enrolled.as_slice(), candidate);
        self.update(sim, frame_duration_ms)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn temp_store_dir(label: &str) -> PathBuf {
        let seq = TEMP_FILE_SEQ.fetch_add(1, Ordering::Relaxed);
        std::env::temp_dir().join(format!(
            "mumbo_voiceprint_test_{label}_{}_{seq}",
            std::process::id()
        ))
    }

    fn cleanup_dir(dir: &Path) {
        let _ = fs::remove_dir_all(dir);
    }

    fn sample_embedding(model: SpeakerEmbeddingModelKind) -> VoiceprintEmbedding {
        VoiceprintEmbedding::new(model, vec![3.0, 4.0, -0.5, 1.25]).expect("valid embedding")
    }

    #[test]
    fn model_kind_parse_and_ids() {
        assert_eq!(
            SpeakerEmbeddingModelKind::parse("bvc.speaker.campplus.v1"),
            Ok(SpeakerEmbeddingModelKind::CamPlusPlus)
        );
        assert_eq!(
            SpeakerEmbeddingModelKind::parse("we_speaker"),
            Ok(SpeakerEmbeddingModelKind::WeSpeaker)
        );
        assert_eq!(
            SpeakerEmbeddingModelKind::parse("ECAPA_TDNN"),
            Ok(SpeakerEmbeddingModelKind::EcapaTdnn)
        );
        assert!(SpeakerEmbeddingModelKind::parse("unknown_model").is_err());
    }

    #[test]
    fn embedding_normalize_and_zero_norm_rejected() {
        let mut emb =
            VoiceprintEmbedding::new(SpeakerEmbeddingModelKind::CamPlusPlus, vec![3.0, 4.0])
                .expect("valid");
        assert!(!emb.is_normalized());
        let orig_norm = emb.normalize_l2().expect("normalize");
        assert!((orig_norm - 5.0).abs() < 1e-5);
        assert!(emb.is_normalized());
        assert!((emb.l2_norm() - 1.0).abs() < 1e-5);
        assert!((emb.as_slice()[0] - 0.6).abs() < 1e-5);
        assert!((emb.as_slice()[1] - 0.8).abs() < 1e-5);

        let mut zero =
            VoiceprintEmbedding::new(SpeakerEmbeddingModelKind::WeSpeaker, vec![0.0, 0.0])
                .expect("finite zero");
        assert_eq!(zero.normalize_l2(), Err(VoiceprintError::ZeroNorm));
        assert!(VoiceprintEmbedding::new_normalized(
            SpeakerEmbeddingModelKind::EcapaTdnn,
            vec![0.0, 0.0]
        )
        .is_err());
        assert!(
            VoiceprintEmbedding::new(SpeakerEmbeddingModelKind::CamPlusPlus, vec![f32::NAN])
                .is_err()
        );
        assert!(VoiceprintEmbedding::new(
            SpeakerEmbeddingModelKind::CamPlusPlus,
            vec![f32::INFINITY]
        )
        .is_err());
        assert!(VoiceprintEmbedding::new(SpeakerEmbeddingModelKind::CamPlusPlus, vec![]).is_err());
    }

    #[test]
    fn embedding_zeroization_clears_backing_slices_and_drop_runs() {
        let mut floats = vec![1.2345_f32, -9.8765_f32, f32::NAN, -0.0];
        zeroize_f32_slice(&mut floats);
        assert!(floats.iter().all(|v| v.to_bits() == 0));

        let mut pcm = vec![i16::MAX, i16::MIN, 42, -1];
        zeroize_i16_slice(&mut pcm);
        assert!(pcm.iter().all(|&s| s == 0));

        let mut emb = sample_embedding(SpeakerEmbeddingModelKind::CamPlusPlus);
        assert_eq!(emb.dim(), 4);
        emb.zeroize();
        assert!(emb.is_empty());
        assert_eq!(emb.dim(), 0);
        assert!(!emb.is_normalized());
    }

    #[test]
    fn redacted_debug_display_and_status_json() {
        let emb = VoiceprintEmbedding::new(
            SpeakerEmbeddingModelKind::CamPlusPlus,
            vec![0.123456, -0.987654, 0.424242],
        )
        .expect("valid");
        let dbg = format!("{emb:?}");
        let disp = format!("{emb}");
        assert!(dbg.contains("<redacted>"));
        assert!(disp.contains("<redacted>"));
        assert!(!dbg.contains("0.123456"));
        assert!(!dbg.contains("987654"));
        assert!(!disp.contains("424242"));

        let secret_dir = temp_store_dir("redacted_path_sentinel");
        let store = VoiceprintStore::new(&secret_dir).expect("store");
        let store_dbg = format!("{store:?}");
        assert!(store_dbg.contains("<redacted>"));
        assert!(!store_dbg.contains("redacted_path_sentinel"));

        let status = VoiceprintStatus {
            enrolled: true,
            model_id: Some(
                SpeakerEmbeddingModelKind::CamPlusPlus
                    .model_id()
                    .to_string(),
            ),
            duration_ms: 6_500,
            updated_at_ms: 1_700_000_000_000,
        };
        let json = serde_json::to_string(&status).expect("serialize status");
        assert!(json.contains("\"enrolled\":true"));
        assert!(json.contains("\"model_id\":\"bvc.speaker.campplus.v1\""));
        assert!(json.contains("\"duration_ms\":6500"));
        assert!(json.contains("\"updated_at_ms\":1700000000000"));
        assert!(!json.contains("values"));
        assert!(!json.contains("redacted_path_sentinel"));
        cleanup_dir(&secret_dir);
    }

    #[test]
    fn store_atomic_save_load_status_delete_and_unix_permissions() {
        let dir = temp_store_dir("crud");
        cleanup_dir(&dir);

        let store = VoiceprintStore::new(&dir).expect("store");
        assert_eq!(
            store.status().expect("status"),
            VoiceprintStatus::not_enrolled()
        );
        assert!(store.load().expect("load empty").is_none());

        let emb = sample_embedding(SpeakerEmbeddingModelKind::WeSpeaker);
        let saved_status = store.save(&emb, 7_200, 1_765_000_000_000).expect("save");
        assert!(saved_status.enrolled);
        assert_eq!(
            saved_status.model_id.as_deref(),
            Some("bvc.speaker.wespeaker.v1")
        );
        assert_eq!(saved_status.duration_ms, 7_200);
        assert_eq!(saved_status.updated_at_ms, 1_765_000_000_000);

        #[cfg(unix)]
        {
            use std::os::unix::fs::PermissionsExt;
            let dir_mode = fs::metadata(&dir).expect("dir meta").permissions().mode() & 0o777;
            assert_eq!(dir_mode, 0o700);
            let file_mode = fs::metadata(dir.join(VOICEPRINT_FILENAME))
                .expect("file meta")
                .permissions()
                .mode()
                & 0o777;
            assert_eq!(file_mode, 0o600);
        }

        // No stray temp files remain after atomic rename.
        let entries: Vec<_> = fs::read_dir(&dir)
            .expect("read dir")
            .filter_map(Result::ok)
            .collect();
        assert_eq!(entries.len(), 1);

        let status = store.status().expect("status after save");
        assert_eq!(status, saved_status);

        let (loaded, loaded_status) = store.load().expect("load").expect("present");
        assert_eq!(loaded_status, saved_status);
        assert_eq!(loaded.model(), SpeakerEmbeddingModelKind::WeSpeaker);
        assert!(loaded.is_normalized());
        assert!((loaded.l2_norm() - 1.0).abs() < 1e-5);
        assert!((loaded.similarity(&emb) - 1.0).abs() < 1e-5);

        // Overwrite with a different model atomically.
        let emb2 = VoiceprintEmbedding::new(
            SpeakerEmbeddingModelKind::EcapaTdnn,
            vec![1.0, 0.0, 0.0, 0.0],
        )
        .expect("emb2");
        let status2 = store
            .save(&emb2, 8_000, 1_765_000_001_000)
            .expect("overwrite");
        assert_eq!(
            status2.model_id.as_deref(),
            Some("bvc.speaker.ecapa_tdnn.v1")
        );
        assert_eq!(store.status().expect("status2"), status2);

        store.delete().expect("delete");
        assert!(!dir.join(VOICEPRINT_FILENAME).exists());
        assert_eq!(
            store.status().expect("after delete"),
            VoiceprintStatus::not_enrolled()
        );
        assert!(store.load().expect("load after delete").is_none());

        // Idempotent second delete.
        store.delete().expect("second delete");
        cleanup_dir(&dir);
    }

    #[cfg(unix)]
    #[test]
    fn store_rejects_symlink_targets_and_insecure_permissions() {
        use std::os::unix::fs::{symlink, PermissionsExt};

        let base = temp_store_dir("symlink");
        cleanup_dir(&base);
        fs::create_dir_all(&base).expect("base");

        // Case 1: symlinked voiceprint file.
        let target_secret = base.join("outside.bin");
        fs::write(&target_secret, b"do-not-touch").expect("write outside");
        let dir_with_link = base.join("store_file_link");
        fs::create_dir_all(&dir_with_link).expect("dir_with_link");
        fs::set_permissions(&dir_with_link, fs::Permissions::from_mode(0o700)).expect("chmod dir");
        symlink(&target_secret, dir_with_link.join(VOICEPRINT_FILENAME)).expect("symlink file");

        let store = VoiceprintStore::new(&dir_with_link).expect("store");
        let emb = sample_embedding(SpeakerEmbeddingModelKind::CamPlusPlus);
        assert!(matches!(
            store.save(&emb, 6_000, 1),
            Err(VoiceprintError::SymlinkRejected(_))
        ));
        assert!(matches!(
            store.load(),
            Err(VoiceprintError::SymlinkRejected(_))
        ));
        assert!(matches!(
            store.status(),
            Err(VoiceprintError::SymlinkRejected(_))
        ));
        assert!(matches!(
            store.delete(),
            Err(VoiceprintError::SymlinkRejected(_))
        ));
        assert_eq!(
            fs::read(&target_secret).expect("outside intact"),
            b"do-not-touch"
        );

        // Case 2: symlinked storage directory.
        let real_dir = base.join("real_dir");
        fs::create_dir_all(&real_dir).expect("real_dir");
        let linked_dir = base.join("linked_dir");
        symlink(&real_dir, &linked_dir).expect("symlink dir");
        let linked_store = VoiceprintStore::new(&linked_dir).expect("linked_store");
        assert!(matches!(
            linked_store.save(&emb, 6_000, 1),
            Err(VoiceprintError::SymlinkRejected(_))
        ));
        assert!(matches!(
            linked_store.load(),
            Err(VoiceprintError::SymlinkRejected(_))
        ));
        assert!(matches!(
            linked_store.delete(),
            Err(VoiceprintError::SymlinkRejected(_))
        ));

        // Case 3: insecure 0644 file permissions rejected on load and status.
        let insecure_dir = base.join("insecure");
        let insecure_store = VoiceprintStore::new(&insecure_dir).expect("insecure_store");
        insecure_store.save(&emb, 6_000, 2).expect("save");
        fs::set_permissions(
            insecure_dir.join(VOICEPRINT_FILENAME),
            fs::Permissions::from_mode(0o644),
        )
        .expect("chmod 0644");
        assert!(matches!(
            insecure_store.load(),
            Err(VoiceprintError::InsecurePermissions(_))
        ));
        assert!(matches!(
            insecure_store.status(),
            Err(VoiceprintError::InsecurePermissions(_))
        ));

        cleanup_dir(&base);
    }

    #[test]
    fn store_rejects_corrupt_checksum() {
        let dir = temp_store_dir("corrupt");
        cleanup_dir(&dir);
        let store = VoiceprintStore::new(&dir).expect("store");
        let emb = sample_embedding(SpeakerEmbeddingModelKind::CamPlusPlus);
        store.save(&emb, 6_000, 10).expect("save");

        let path = dir.join(VOICEPRINT_FILENAME);
        let mut raw = fs::read(&path).expect("read");
        let last = raw.len() - 1;
        raw[last] ^= 0xAA;
        fs::write(&path, &raw).expect("corrupt write");
        assert!(matches!(
            store.load(),
            Err(VoiceprintError::InvalidFormat(_))
        ));
        assert!(matches!(
            store.status(),
            Err(VoiceprintError::InvalidFormat(_))
        ));
        cleanup_dir(&dir);
    }

    #[test]
    fn enrollment_bounds_cap_cancel_and_finalize() {
        let mut session = VoiceprintEnrollmentSession::new(SpeakerEmbeddingModelKind::CamPlusPlus);
        let speech_frame = vec![6_000_i16; 480]; // 10 ms at 48 kHz, well above active RMS threshold.
        let silence_frame = vec![0_i16; 480];

        // 4.9 s is too short -> finalize rejected.
        for _ in 0..490 {
            let p = session.push_frame(&speech_frame).expect("push");
            assert!(!p.can_finalize);
        }
        assert_eq!(session.buffered_duration_ms(), 4_900);
        assert!(matches!(
            session.finalize(),
            Err(VoiceprintError::InvalidDuration(_))
        ));

        // 10 more active frames reach 5.0 s -> ready to finalize.
        for _ in 0..10 {
            session.push_frame(&speech_frame).expect("push");
        }
        let p = session.progress();
        assert_eq!(p.state, EnrollmentState::Ready);
        assert!(p.can_finalize);
        assert_eq!(p.buffered_duration_ms, 5_000);
        assert_eq!(p.active_speech_ms, 5_000);

        // Push well beyond 10 s (e.g. 12 s total) -> strictly capped at 10 s.
        for _ in 0..700 {
            session.push_frame(&speech_frame).expect("push cap");
        }
        let full = session.progress();
        assert_eq!(full.state, EnrollmentState::Full);
        assert_eq!(full.buffered_samples, ENROLLMENT_MAX_SAMPLES);
        assert_eq!(full.buffered_duration_ms, ENROLLMENT_MAX_DURATION_MS);

        // Finalize via extractor zeroizes audio buffer and returns normalized embedding.
        let (emb, dur_ms) = session
            .finalize_with_extractor(|samples, sr, model| {
                assert_eq!(samples.len(), ENROLLMENT_MAX_SAMPLES);
                assert_eq!(sr, ENROLLMENT_SAMPLE_RATE_HZ);
                assert_eq!(model, SpeakerEmbeddingModelKind::CamPlusPlus);
                Ok(vec![3.0, 4.0])
            })
            .expect("finalize_with_extractor");
        assert_eq!(dur_ms, ENROLLMENT_MAX_DURATION_MS);
        assert!(emb.is_normalized());
        assert!(session.is_finalized());
        assert_eq!(session.buffered_samples(), 0);
        assert!(matches!(
            session.push_frame(&speech_frame),
            Err(VoiceprintError::EnrollmentFinalized)
        ));

        // Silence-only 6 s session must be rejected (insufficient active speech).
        let mut silent_session =
            VoiceprintEnrollmentSession::new(SpeakerEmbeddingModelKind::CamPlusPlus);
        for _ in 0..600 {
            silent_session
                .push_frame(&silence_frame)
                .expect("push silence");
        }
        assert_eq!(silent_session.buffered_duration_ms(), 6_000);
        assert_eq!(silent_session.active_speech_ms(), 0);
        assert!(matches!(
            silent_session.finalize(),
            Err(VoiceprintError::InvalidDuration(_))
        ));

        // Cancel immediately clears buffered PCM and prevents further pushes.
        let mut cancel_session =
            VoiceprintEnrollmentSession::new(SpeakerEmbeddingModelKind::WeSpeaker);
        let clipped_frame = vec![i16::MAX; 480];
        let clip_progress = cancel_session
            .push_frame(&clipped_frame)
            .expect("push clipped");
        assert!(clip_progress.is_clipped);
        assert!(cancel_session.buffered_samples() == 480);
        let dbg = format!("{cancel_session:?}");
        assert!(dbg.contains("<redacted>"));
        assert!(!dbg.contains("32767"));

        cancel_session.cancel();
        assert!(cancel_session.is_cancelled());
        assert_eq!(cancel_session.buffered_samples(), 0);
        assert_eq!(cancel_session.active_speech_ms(), 0);
        assert!(matches!(
            cancel_session.push_frame(&speech_frame),
            Err(VoiceprintError::EnrollmentCancelled)
        ));
        assert!(matches!(
            cancel_session.finalize(),
            Err(VoiceprintError::EnrollmentCancelled)
        ));
    }

    #[test]
    fn cosine_similarity_math_and_edge_cases() {
        assert!((cosine_similarity(&[1.0, 0.0], &[1.0, 0.0]) - 1.0).abs() < 1e-6);
        assert!((cosine_similarity(&[1.0, 0.0], &[0.0, 1.0])).abs() < 1e-6);
        assert!((cosine_similarity(&[1.0, 0.0], &[-1.0, 0.0]) + 1.0).abs() < 1e-6);
        assert!((cosine_similarity(&[2.0, 2.0], &[5.0, 5.0]) - 1.0).abs() < 1e-6);

        // Zero, empty, mismatched length, NaN, and ±Inf must safely return 0.0.
        assert_eq!(cosine_similarity(&[0.0, 0.0], &[1.0, 0.0]), 0.0);
        assert_eq!(cosine_similarity(&[], &[]), 0.0);
        assert_eq!(cosine_similarity(&[1.0, 2.0], &[1.0]), 0.0);
        assert_eq!(cosine_similarity(&[f32::NAN, 1.0], &[1.0, 1.0]), 0.0);
        assert_eq!(cosine_similarity(&[f32::INFINITY, 0.0], &[1.0, 0.0]), 0.0);
        assert_eq!(
            cosine_similarity(&[f32::NEG_INFINITY, 0.0], &[1.0, 0.0]),
            0.0
        );
    }

    #[test]
    fn cosine_smoother_and_hysteresis_gate_transitions() {
        let mut smoother = CosineScoreSmoother::new(3);
        assert!((smoother.push(0.9) - 0.9).abs() < 1e-6);
        assert!((smoother.push(0.6) - 0.75).abs() < 1e-6);
        assert!((smoother.push(0.3) - 0.6).abs() < 1e-6);
        // Non-finite sanitizes to 0.0, pushing out 0.9 -> mean(0.6, 0.3, 0.0) = 0.3
        assert!((smoother.push(f32::NAN) - 0.3).abs() < 1e-6);
        // +Inf sanitizes to 0.0, pushing out 0.6 -> mean(0.3, 0.0, 0.0) = 0.1
        assert!((smoother.push(f32::INFINITY) - 0.1).abs() < 1e-6);

        let mut gate = CosineGateState::new(CosineGateConfig {
            open_threshold: 0.60,
            release_threshold: 0.40,
            hold_duration_ms: 30,
            smoothing_window_frames: 1,
            floor_probability: 0.0,
            attack_alpha: 1.0,
            release_alpha: 1.0,
        });
        assert_eq!(gate.phase(), CosineGatePhase::Closed);

        // Below open threshold stays closed.
        let out = gate.update(0.55, 10);
        assert_eq!(out.phase, CosineGatePhase::Closed);
        assert!(!out.gate_open);
        assert_eq!(out.p_target, 0.0);

        // Meets open threshold -> Open, p_target = 1.0.
        let out = gate.update(0.65, 10);
        assert_eq!(out.phase, CosineGatePhase::Open);
        assert!(out.gate_open);
        assert_eq!(out.p_target, 1.0);

        // In hysteresis deadband [0.40, 0.60) -> stays Open.
        let out = gate.update(0.45, 10);
        assert_eq!(out.phase, CosineGatePhase::Open);
        assert!(out.gate_open);
        assert!((0.0..=1.0).contains(&out.p_target));

        // Drops below release threshold -> enters Hold (10 ms / 30 ms).
        let out = gate.update(0.20, 10);
        assert_eq!(out.phase, CosineGatePhase::Hold);
        assert!(out.gate_open);
        assert!((0.0..=1.0).contains(&out.p_target));

        // Recovery above release threshold during Hold -> returns to Open.
        let out = gate.update(0.45, 10);
        assert_eq!(out.phase, CosineGatePhase::Open);
        assert!(out.gate_open);

        // Non-finite input sanitizes to 0.0 (< 0.40) -> enters Hold for 30 ms.
        let out1 = gate.update(f32::NEG_INFINITY, 10);
        assert_eq!(out1.phase, CosineGatePhase::Hold);
        assert_eq!(out1.raw_similarity, 0.0);
        let out2 = gate.update(f32::NAN, 10);
        assert_eq!(out2.phase, CosineGatePhase::Hold);
        let out3 = gate.update(0.0, 10);
        assert_eq!(out3.phase, CosineGatePhase::Closed);
        assert!(!out3.gate_open);
        assert_eq!(out3.p_target, 0.0);
    }

    #[test]
    fn embedding_similarity_checks_model_and_dim() {
        let a = VoiceprintEmbedding::new_normalized(
            SpeakerEmbeddingModelKind::CamPlusPlus,
            vec![1.0, 0.0],
        )
        .expect("a");
        let b = VoiceprintEmbedding::new_normalized(
            SpeakerEmbeddingModelKind::WeSpeaker,
            vec![1.0, 0.0],
        )
        .expect("b");
        let c = VoiceprintEmbedding::new_normalized(
            SpeakerEmbeddingModelKind::CamPlusPlus,
            vec![1.0, 0.0, 0.0],
        )
        .expect("c");
        assert_eq!(a.similarity(&b), 0.0);
        assert_eq!(a.similarity(&c), 0.0);
        assert!((a.similarity(&a) - 1.0).abs() < 1e-6);
    }
}
