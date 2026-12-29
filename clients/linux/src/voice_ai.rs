//! Headless on-device Voice AI 3A settings model, strict model manifest
//! validator (`protocol/voice-models.schema.json`), Hi-Res / `music_hifi`
//! auto-bypass helper, `RTF > 0.5` degradation state machine, zero-upload
//! voiceprint enrollment state machine, and decoupled [`VoiceAiBackend`] trait
//! aligned with ADR 0006.
//!
//! This module contains zero GTK4/libadwaita, network, or FFI dependencies so
//! all logic and unit tests run offline under `--no-default-features`.
//!
//! Privacy invariant: redacted [`VoiceprintStatus`] and all `Debug` / `Display`
//! implementations never expose embedding vectors, raw enrollment PCM, raw
//! filesystem paths, or URL credentials / query tokens.

use std::collections::{BTreeMap, HashSet};
use std::fmt;
use std::fs;
use std::path::Path;
use std::sync::atomic::{AtomicU64, Ordering};

use mumbo_voice::AudioProfile;
use serde::{Deserialize, Serialize};

/// Supported `protocol/voice-models.schema.json` schema version.
pub const VOICE_MODEL_MANIFEST_SCHEMA_VERSION: u32 = 1;
/// Canonical 48 kHz pipeline interface sample rate required by ADR 0006.
pub const VOICE_AI_SAMPLE_RATE_HZ: u32 = 48_000;
/// Default 10 ms hop size at 48 kHz.
pub const VOICE_AI_HOP_SAMPLES: u32 = 480;
/// Mandatory model checksum algorithm.
pub const REQUIRED_CHECKSUM_ALGORITHM: &str = "sha256";
/// Maximum allowed model artifact size (512 MiB).
pub const MAX_MODEL_BYTES: u64 = 536_870_912;
/// Maximum allowed hop size in 48 kHz samples (100 ms).
pub const MAX_HOP_SAMPLES: u32 = 4_800;
/// Maximum allowed algorithmic lookahead in 48 kHz samples (200 ms).
pub const MAX_LOOKAHEAD_SAMPLES: u32 = 9_600;
/// Maximum mirror URLs permitted per manifest or model entry.
pub const MAX_MIRROR_URLS: usize = 16;
/// Maximum model entries permitted in a single manifest.
pub const MAX_MANIFEST_MODELS: usize = 128;

/// Default real-time factor threshold that triggers overload tracking.
pub const DEFAULT_RTF_DEGRADE_THRESHOLD: f64 = 0.5;
/// Default real-time factor threshold confirming headroom for recovery.
pub const DEFAULT_RTF_RECOVER_THRESHOLD: f64 = 0.35;
/// Default consecutive overloaded 10 ms hops required before downgrading.
pub const DEFAULT_RTF_CONSECUTIVE_HOPS: u32 = 5;
/// Default consecutive low-RTF hops required before offering recovery.
pub const DEFAULT_RTF_RECOVERY_COOLDOWN_HOPS: u32 = 50;
/// Default exponential moving average smoothing factor for RTF telemetry.
pub const DEFAULT_RTF_EMA_ALPHA: f64 = 0.2;

/// Minimum captured speech required to finalize local voiceprint enrollment (5 s).
pub const MIN_ENROLLMENT_SPEECH_MS: u64 = 5_000;
/// Maximum captured speech cap for local voiceprint enrollment (10 s).
pub const MAX_ENROLLMENT_SPEECH_MS: u64 = 10_000;

/// Default L1 near-field Direct-to-Reverberant Ratio threshold (dB).
pub const DEFAULT_L1_DRR_THRESHOLD_DB: f32 = 6.0;
/// Minimum clamped L1 DRR threshold (dB).
pub const MIN_L1_DRR_THRESHOLD_DB: f32 = -12.0;
/// Maximum clamped L1 DRR threshold (dB).
pub const MAX_L1_DRR_THRESHOLD_DB: f32 = 30.0;
/// Default L2a speaker-lock cosine similarity threshold.
pub const DEFAULT_L2A_COSINE_THRESHOLD: f32 = 0.72;

/// Canonical ADR 0006 model identifiers.
pub const MODEL_ID_RNNOISE_BUILTIN: &str = "rnnoise.builtin.v1";
pub const MODEL_ID_DFN3_STANDARD: &str = "deepfilternet3.standard.48k";
pub const MODEL_ID_DFN3_LL: &str = "deepfilternet3.ll.48k";
pub const MODEL_ID_SILERO_VAD: &str = "silero.vad.v5";
pub const MODEL_ID_CAMPPLUS: &str = "bvc.speaker.campplus.v1";
pub const MODEL_ID_TSE_STREAMING: &str = "bvc.tse.streaming.v1";
pub const MODEL_ID_NEURAL_AES: &str = "neural.aes.residual.v1";

static TEMP_FILE_COUNTER: AtomicU64 = AtomicU64::new(1);

fn default_true() -> bool {
    true
}

fn default_schema_version() -> u32 {
    VOICE_MODEL_MANIFEST_SCHEMA_VERSION
}

fn default_l1_drr_threshold_db() -> f32 {
    DEFAULT_L1_DRR_THRESHOLD_DB
}

fn default_l2a_cosine_threshold() -> f32 {
    DEFAULT_L2A_COSINE_THRESHOLD
}

fn default_hop_samples() -> u32 {
    VOICE_AI_HOP_SAMPLES
}

// ============================================================================
// Errors & Redaction Helpers
// ============================================================================

/// Redacts a URL for safe display/debug/logging output.
///
/// Strips any embedded userinfo, path segments, query parameters, and fragments
/// so credentials or bearer tokens can never leak into logs or diagnostics.
pub fn redact_url_for_log(raw: &str) -> String {
    let trimmed = raw.trim();
    if trimmed.is_empty() {
        return "<empty-url>".to_string();
    }
    let Some((scheme, rest)) = trimmed.split_once("://") else {
        return "<redacted-url>".to_string();
    };
    if !scheme
        .bytes()
        .all(|b| b.is_ascii_alphanumeric() || b == b'+' || b == b'-' || b == b'.')
    {
        return "<redacted-url>".to_string();
    }
    let authority_end = rest.find(['/', '?', '#', '\\']).unwrap_or(rest.len());
    let authority = &rest[..authority_end];
    let has_suffix = authority_end < rest.len();
    let (had_userinfo, host_port) = match authority.rsplit_once('@') {
        Some((_, host)) => (true, host),
        None => (false, authority),
    };
    if host_port.is_empty() || host_port.chars().any(char::is_whitespace) {
        return "<redacted-url>".to_string();
    }
    let prefix = if had_userinfo {
        format!("{scheme}://<redacted>@{host_port}")
    } else {
        format!("{scheme}://{host_port}")
    };
    if has_suffix {
        format!("{prefix}/<redacted>")
    } else {
        prefix
    }
}

/// Redacts any local filesystem path so user names, directories, and biometric
/// filenames never leak through logs, errors, or `Debug` output.
pub fn redact_path_for_log(_path: &Path) -> &'static str {
    "<redacted-path>"
}

/// Error returned by Voice AI settings, manifest validation, enrollment, or backend calls.
#[derive(Clone, PartialEq, Eq)]
pub enum VoiceAiError {
    InvalidManifest {
        path: String,
        message: String,
    },
    InvalidPreference {
        field: &'static str,
        message: String,
    },
    UnknownModel(String),
    BuiltinModelProtected(String),
    InvalidState(String),
    ConsentRequired,
    InsufficientEnrollmentSpeech {
        captured_ms: u64,
        required_ms: u64,
    },
    EnrollmentCapReached,
    Io(String),
    Serialization(String),
}

impl fmt::Display for VoiceAiError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            Self::InvalidManifest { path, message } => {
                write!(f, "invalid voice model manifest at {path}: {message}")
            }
            Self::InvalidPreference { field, message } => {
                write!(f, "invalid voice AI preference '{field}': {message}")
            }
            Self::UnknownModel(id) => write!(f, "unknown voice model: {id}"),
            Self::BuiltinModelProtected(id) => {
                write!(f, "built-in fallback model cannot be deleted: {id}")
            }
            Self::InvalidState(msg) => write!(f, "invalid voice AI state: {msg}"),
            Self::ConsentRequired => {
                f.write_str("explicit on-device user consent is required to enroll a voiceprint")
            }
            Self::InsufficientEnrollmentSpeech {
                captured_ms,
                required_ms,
            } => write!(
                f,
                "insufficient speech for enrollment: {captured_ms} ms captured, {required_ms} ms required"
            ),
            Self::EnrollmentCapReached => write!(
                f,
                "voiceprint enrollment cap reached ({MAX_ENROLLMENT_SPEECH_MS} ms)"
            ),
            Self::Io(msg) => write!(f, "voice AI I/O error: {msg}"),
            Self::Serialization(msg) => write!(f, "voice AI serialization error: {msg}"),
        }
    }
}

impl fmt::Debug for VoiceAiError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        fmt::Display::fmt(self, f)
    }
}

impl std::error::Error for VoiceAiError {}

// ============================================================================
// 5-Tier Voice Enhancement Enum (ADR 0006 §3)
// ============================================================================

/// Background Voice Cancellation (BVC) level corresponding to a tier.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Default, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum BvcLevel {
    #[default]
    None,
    L1,
    L2a,
    L2b,
}

/// Canonical 5-tier on-device neural 3A / BVC enhancement enum (ADR 0006).
///
/// All tiers run strictly client-side on OSS self-hosted LiveKit deployments
/// (`is_cloud_only() == false`).
#[derive(
    Debug, Clone, Copy, PartialEq, Eq, PartialOrd, Ord, Hash, Default, Serialize, Deserialize,
)]
#[serde(rename_all = "snake_case")]
pub enum VoiceEnhancementTier {
    /// Clean bypass (also forced temporarily in `music_hifi` / Hi-Res mode).
    Off,
    /// Linear AEC + built-in `RNNoise` / WebRTC NS fallback (zero download).
    #[default]
    Standard,
    /// Linear AEC + 48 kHz `DeepFilterNet3` (+ optional L1 Silero VAD + DRR gate).
    StudioAi,
    /// L2a speaker-locked voiceprint cosine gate + `DeepFilterNet3` + linear AEC.
    VoiceLockBvc,
    /// L2b streaming conditional TSE + optional neural residual AES + `DeepFilterNet3` + linear AEC.
    VoiceIsolationProTse,
}

impl VoiceEnhancementTier {
    /// Returns all 5 canonical tiers in ascending enhancement order.
    pub const ALL: [Self; 5] = [
        Self::Off,
        Self::Standard,
        Self::StudioAi,
        Self::VoiceLockBvc,
        Self::VoiceIsolationProTse,
    ];

    /// Parses a wire identifier into a [`VoiceEnhancementTier`].
    pub fn parse(raw: &str) -> Result<Self, VoiceAiError> {
        match raw.trim() {
            "off" => Ok(Self::Off),
            "standard" => Ok(Self::Standard),
            "studio_ai" => Ok(Self::StudioAi),
            "voice_lock_bvc" => Ok(Self::VoiceLockBvc),
            "voice_isolation_pro_tse" => Ok(Self::VoiceIsolationProTse),
            _ => Err(VoiceAiError::InvalidPreference {
                field: "requested_tier",
                message: "unsupported voice enhancement tier".to_string(),
            }),
        }
    }

    /// Returns the canonical snake_case wire identifier matching ADR 0006.
    pub const fn as_str(self) -> &'static str {
        match self {
            Self::Off => "off",
            Self::Standard => "standard",
            Self::StudioAi => "studio_ai",
            Self::VoiceLockBvc => "voice_lock_bvc",
            Self::VoiceIsolationProTse => "voice_isolation_pro_tse",
        }
    }

    /// Returns a human-readable label for settings UI and alert banners.
    pub const fn display_name(self) -> &'static str {
        match self {
            Self::Off => "Off",
            Self::Standard => "Standard (RNNoise)",
            Self::StudioAi => "Studio AI (DeepFilterNet3)",
            Self::VoiceLockBvc => "Voice Lock BVC (L2a)",
            Self::VoiceIsolationProTse => "Voice Isolation Pro TSE (L2b)",
        }
    }

    /// OSS self-hosted guarantee: no tier requires LiveKit Cloud (ADR 0006).
    pub const fn is_cloud_only(self) -> bool {
        false
    }

    /// Returns the BVC level active in this tier.
    pub const fn bvc_level(self) -> BvcLevel {
        match self {
            Self::Off | Self::Standard => BvcLevel::None,
            Self::StudioAi => BvcLevel::L1,
            Self::VoiceLockBvc => BvcLevel::L2a,
            Self::VoiceIsolationProTse => BvcLevel::L2b,
        }
    }

    /// Maps this tier to the wire-compatible `noise_cancellation_mode` string.
    pub const fn noise_cancellation_mode(self) -> &'static str {
        match self {
            Self::Off => "none",
            Self::Standard => "webrtc_ns",
            Self::StudioAi | Self::VoiceLockBvc | Self::VoiceIsolationProTse => "plugin_optional",
        }
    }

    /// Returns `true` when linear adaptive echo cancellation should be active.
    pub const fn uses_echo_cancellation(self) -> bool {
        !matches!(self, Self::Off)
    }

    /// Returns `true` when built-in WebRTC NS should be enabled.
    ///
    /// Disabled on neural tiers to avoid double-suppression artifacts.
    pub const fn uses_webrtc_ns(self) -> bool {
        matches!(self, Self::Standard)
    }

    /// Returns `true` when this tier requires a locally enrolled voiceprint.
    pub const fn requires_voiceprint(self) -> bool {
        matches!(self, Self::VoiceLockBvc | Self::VoiceIsolationProTse)
    }

    /// Returns the canonical model IDs associated with this tier.
    pub const fn required_model_ids(self) -> &'static [&'static str] {
        match self {
            Self::Off => &[],
            Self::Standard => &[MODEL_ID_RNNOISE_BUILTIN],
            Self::StudioAi => &[MODEL_ID_DFN3_STANDARD],
            Self::VoiceLockBvc => &[MODEL_ID_DFN3_STANDARD, MODEL_ID_CAMPPLUS],
            Self::VoiceIsolationProTse => &[MODEL_ID_DFN3_STANDARD, MODEL_ID_TSE_STREAMING],
        }
    }

    /// Returns the next lower tier in the automatic degradation ladder.
    pub const fn fallback_step(self) -> Option<Self> {
        match self {
            Self::VoiceIsolationProTse => Some(Self::VoiceLockBvc),
            Self::VoiceLockBvc => Some(Self::StudioAi),
            Self::StudioAi => Some(Self::Standard),
            Self::Standard => Some(Self::Off),
            Self::Off => None,
        }
    }
}

impl fmt::Display for VoiceEnhancementTier {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.write_str(self.as_str())
    }
}

// ============================================================================
// Local Voice AI Preferences (JSON persistence + backward-compatible defaults)
// ============================================================================

/// Persisted user preferences for local Voice AI 3A and model downloads.
///
/// Uses field-level defaults without `deny_unknown_fields` so older config
/// files load cleanly and newer fields remain forward-compatible.
#[derive(Clone, PartialEq, Serialize, Deserialize)]
pub struct VoiceAiPreferences {
    #[serde(default = "default_schema_version")]
    pub schema_version: u32,
    #[serde(default)]
    pub mirror_urls: Vec<String>,
    #[serde(default)]
    pub requested_tier: VoiceEnhancementTier,
    #[serde(default = "default_true")]
    pub agc_enabled: bool,
    #[serde(default = "default_l1_drr_threshold_db")]
    pub l1_drr_threshold_db: f32,
    #[serde(default = "default_l2a_cosine_threshold")]
    pub l2a_cosine_threshold: f32,
}

impl Default for VoiceAiPreferences {
    fn default() -> Self {
        Self {
            schema_version: VOICE_MODEL_MANIFEST_SCHEMA_VERSION,
            mirror_urls: Vec::new(),
            requested_tier: VoiceEnhancementTier::Standard,
            agc_enabled: true,
            l1_drr_threshold_db: DEFAULT_L1_DRR_THRESHOLD_DB,
            l2a_cosine_threshold: DEFAULT_L2A_COSINE_THRESHOLD,
        }
    }
}

impl fmt::Debug for VoiceAiPreferences {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        let redacted_mirrors: Vec<String> = self
            .mirror_urls
            .iter()
            .map(|u| redact_url_for_log(u))
            .collect();
        f.debug_struct("VoiceAiPreferences")
            .field("schema_version", &self.schema_version)
            .field("mirror_urls", &redacted_mirrors)
            .field("requested_tier", &self.requested_tier)
            .field("agc_enabled", &self.agc_enabled)
            .field("l1_drr_threshold_db", &self.l1_drr_threshold_db)
            .field("l2a_cosine_threshold", &self.l2a_cosine_threshold)
            .finish()
    }
}

impl VoiceAiPreferences {
    /// Normalizes numeric thresholds and deduplicates mirror URLs while
    /// preserving order.
    pub fn sanitize(&mut self) {
        if self.schema_version == 0 {
            self.schema_version = VOICE_MODEL_MANIFEST_SCHEMA_VERSION;
        }
        if !self.l1_drr_threshold_db.is_finite() {
            self.l1_drr_threshold_db = DEFAULT_L1_DRR_THRESHOLD_DB;
        } else {
            self.l1_drr_threshold_db = self
                .l1_drr_threshold_db
                .clamp(MIN_L1_DRR_THRESHOLD_DB, MAX_L1_DRR_THRESHOLD_DB);
        }
        if !self.l2a_cosine_threshold.is_finite() {
            self.l2a_cosine_threshold = DEFAULT_L2A_COSINE_THRESHOLD;
        } else {
            self.l2a_cosine_threshold = self.l2a_cosine_threshold.clamp(0.0, 1.0);
        }
        let mut seen = HashSet::new();
        let mut deduped = Vec::with_capacity(self.mirror_urls.len());
        for raw in self.mirror_urls.drain(..) {
            let trimmed = raw.trim();
            if !trimmed.is_empty() && seen.insert(trimmed.to_string()) {
                deduped.push(trimmed.to_string());
            }
        }
        self.mirror_urls = deduped;
    }

    /// Validates all fields strictly before persisting or applying preferences.
    pub fn validate(&self) -> Result<(), VoiceAiError> {
        if self.mirror_urls.len() > MAX_MIRROR_URLS {
            return Err(VoiceAiError::InvalidPreference {
                field: "mirror_urls",
                message: format!("must contain at most {MAX_MIRROR_URLS} mirror URLs"),
            });
        }
        let mut seen = HashSet::new();
        for url in &self.mirror_urls {
            if !is_valid_https_mirror_url(url) {
                return Err(VoiceAiError::InvalidPreference {
                    field: "mirror_urls",
                    message: "mirror URL must use https:// without embedded userinfo and port in 1..=65535".to_string(),
                });
            }
            if !seen.insert(url.as_str()) {
                return Err(VoiceAiError::InvalidPreference {
                    field: "mirror_urls",
                    message: "duplicate mirror URL entry".to_string(),
                });
            }
        }
        if !self.l1_drr_threshold_db.is_finite()
            || !(MIN_L1_DRR_THRESHOLD_DB..=MAX_L1_DRR_THRESHOLD_DB)
                .contains(&self.l1_drr_threshold_db)
        {
            return Err(VoiceAiError::InvalidPreference {
                field: "l1_drr_threshold_db",
                message: format!(
                    "must be finite within {MIN_L1_DRR_THRESHOLD_DB}..={MAX_L1_DRR_THRESHOLD_DB} dB"
                ),
            });
        }
        if !self.l2a_cosine_threshold.is_finite()
            || !(0.0..=1.0).contains(&self.l2a_cosine_threshold)
        {
            return Err(VoiceAiError::InvalidPreference {
                field: "l2a_cosine_threshold",
                message: "must be finite within 0.0..=1.0".to_string(),
            });
        }
        Ok(())
    }

    /// Serializes preferences as pretty JSON.
    pub fn to_json_string(&self) -> Result<String, VoiceAiError> {
        serde_json::to_string_pretty(self)
            .map_err(|_| VoiceAiError::Serialization("failed to encode preferences JSON".into()))
    }

    /// Parses preferences from JSON with backward-compatible defaults and sanitization.
    pub fn from_json_str(raw: &str) -> Result<Self, VoiceAiError> {
        let mut prefs: Self = serde_json::from_str(raw)
            .map_err(|_| VoiceAiError::Serialization("failed to decode preferences JSON".into()))?;
        prefs.sanitize();
        Ok(prefs)
    }

    /// Loads preferences from disk, returning defaults if the file does not exist.
    pub fn load_from_path(path: &Path) -> Result<Self, VoiceAiError> {
        let raw = match fs::read_to_string(path) {
            Ok(content) => content,
            Err(err) if err.kind() == std::io::ErrorKind::NotFound => return Ok(Self::default()),
            Err(_) => {
                return Err(VoiceAiError::Io(
                    "failed to read voice AI preferences file".to_string(),
                ));
            }
        };
        let prefs = Self::from_json_str(&raw)?;
        prefs.validate()?;
        Ok(prefs)
    }

    /// Validates and atomically persists preferences to disk without leaking paths.
    pub fn save_to_path(&self, path: &Path) -> Result<(), VoiceAiError> {
        self.validate()?;
        let json = self.to_json_string()?;
        if let Some(parent) = path.parent() {
            if !parent.as_os_str().is_empty() {
                fs::create_dir_all(parent).map_err(|_| {
                    VoiceAiError::Io("failed to create preferences directory".to_string())
                })?;
            }
        }
        let seq = TEMP_FILE_COUNTER.fetch_add(1, Ordering::Relaxed);
        let tmp_name = format!(
            ".{}.tmp-{}-{}",
            path.file_name()
                .and_then(|n| n.to_str())
                .unwrap_or("voice-ai-prefs"),
            std::process::id(),
            seq
        );
        let tmp_path = match path.parent() {
            Some(parent) => parent.join(tmp_name),
            None => Path::new(&tmp_name).to_path_buf(),
        };
        fs::write(&tmp_path, json.as_bytes()).map_err(|_| {
            VoiceAiError::Io("failed to write temporary preferences file".to_string())
        })?;
        #[cfg(unix)]
        {
            use std::os::unix::fs::PermissionsExt;
            let _ = fs::set_permissions(&tmp_path, fs::Permissions::from_mode(0o600));
        }
        if fs::rename(&tmp_path, path).is_err() {
            let _ = fs::remove_file(&tmp_path);
            return Err(VoiceAiError::Io(
                "failed to replace voice AI preferences file".to_string(),
            ));
        }
        Ok(())
    }
}

// ============================================================================
// Voice Model Manifest Schema & Strict Validator (protocol/voice-models.schema.json)
// ============================================================================

/// Canonical ADR 0006 model tier matching `protocol/voice-models.schema.json`.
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

/// Artifact packaging format verified by SHA-256 prior to extraction or loading.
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

/// Single catalog entry aligned 1:1 with `protocol/voice-models.schema.json`.
#[derive(Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct VoiceModelEntry {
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
    #[serde(default = "default_hop_samples")]
    pub hop_samples: u32,
    #[serde(default)]
    pub lookahead_samples: u32,
    pub min_client_version: String,
    pub capabilities: ModelCapabilities,
    #[serde(default)]
    pub deprecated: bool,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub notes: Option<String>,
}

impl fmt::Debug for VoiceModelEntry {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        let redacted_mirrors: Vec<String> = self
            .mirror_urls
            .iter()
            .map(|u| redact_url_for_log(u))
            .collect();
        f.debug_struct("VoiceModelEntry")
            .field("id", &self.id)
            .field("display_name", &self.display_name)
            .field("family", &self.family)
            .field("tier", &self.tier)
            .field("runtime", &self.runtime)
            .field("format", &self.format)
            .field("license", &self.license)
            .field("size_bytes", &self.size_bytes)
            .field("checksum_algorithm", &self.checksum_algorithm)
            .field("sha256", &self.sha256)
            .field("mirror_urls", &redacted_mirrors)
            .field("sample_rate_hz", &self.sample_rate_hz)
            .field("hop_samples", &self.hop_samples)
            .field("lookahead_samples", &self.lookahead_samples)
            .field("min_client_version", &self.min_client_version)
            .field("capabilities", &self.capabilities)
            .field("deprecated", &self.deprecated)
            .finish()
    }
}

/// Top-level voice model manifest aligned 1:1 with `protocol/voice-models.schema.json`.
#[derive(Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct VoiceModelManifest {
    pub schema_version: u32,
    pub generated_at: String,
    pub default_mirror_urls: Vec<String>,
    pub models: Vec<VoiceModelEntry>,
}

impl fmt::Debug for VoiceModelManifest {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        let redacted_mirrors: Vec<String> = self
            .default_mirror_urls
            .iter()
            .map(|u| redact_url_for_log(u))
            .collect();
        f.debug_struct("VoiceModelManifest")
            .field("schema_version", &self.schema_version)
            .field("generated_at", &self.generated_at)
            .field("default_mirror_urls", &redacted_mirrors)
            .field("models", &self.models)
            .finish()
    }
}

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

/// Validates a filesystem-safe model ID (`^[a-z0-9]+(?:[._-][a-z0-9]+)*$`, length 3..=96).
///
/// Rejects path traversal (`..`), slashes, backslashes, NUL bytes, whitespace,
/// uppercase characters, and leading/trailing separators.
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

/// Validates a normalized model family identifier (`^[a-z0-9]+(?:[._-][a-z0-9]+)*$`, 2..=64).
pub fn is_valid_model_family(family: &str) -> bool {
    is_slug_pattern(family, 2, 64)
}

/// Validates an exact 64-character lowercase hexadecimal SHA-256 digest.
pub fn is_valid_sha256_hex(hex: &str) -> bool {
    hex.len() == 64 && hex.bytes().all(|b| matches!(b, b'0'..=b'9' | b'a'..=b'f'))
}

/// Validates an HTTPS-only mirror URL with no embedded userinfo, whitespace,
/// control characters, or invalid port (port must be in `1..=65535`).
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
    if authority.is_empty() || authority.contains('@') || authority.contains('\\') {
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

/// Validates a Semantic Version 2.0.0 string (length 5..=64).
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
    !s.is_empty() && s.bytes().all(|b| b.is_ascii_digit()) && (s.len() == 1 || !s.starts_with('0'))
}

fn is_valid_semver_identifiers(s: &str) -> bool {
    !s.is_empty()
        && s.split('.')
            .all(|p| !p.is_empty() && p.bytes().all(|b| b.is_ascii_alphanumeric() || b == b'-'))
}

/// Validates an RFC 3339 date-time timestamp.
pub fn is_valid_rfc3339_datetime(ts: &str) -> bool {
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
    let parse_num = |slice: &[u8]| -> Option<u32> {
        if slice.iter().all(u8::is_ascii_digit) {
            std::str::from_utf8(slice).ok()?.parse().ok()
        } else {
            None
        }
    };
    let Some(year) = parse_num(&b[0..4]) else {
        return false;
    };
    let Some(month) = parse_num(&b[5..7]) else {
        return false;
    };
    let Some(day) = parse_num(&b[8..10]) else {
        return false;
    };
    let Some(hour) = parse_num(&b[11..13]) else {
        return false;
    };
    let Some(minute) = parse_num(&b[14..16]) else {
        return false;
    };
    let Some(second) = parse_num(&b[17..19]) else {
        return false;
    };
    let is_leap = (year % 4 == 0 && year % 100 != 0) || year % 400 == 0;
    let max_day = match month {
        1 | 3 | 5 | 7 | 8 | 10 | 12 => 31,
        4 | 6 | 9 | 11 => 30,
        2 if is_leap => 29,
        2 => 28,
        _ => return false,
    };
    if day == 0 || day > max_day || hour > 23 || minute > 59 || second > 60 {
        return false;
    }
    let mut idx = 19;
    if idx < b.len() && b[idx] == b'.' {
        idx += 1;
        let frac_start = idx;
        while idx < b.len() && b[idx].is_ascii_digit() {
            idx += 1;
        }
        if idx == frac_start {
            return false;
        }
    }
    if idx == b.len() {
        return false;
    }
    if matches!(b[idx], b'Z' | b'z') {
        return idx + 1 == b.len();
    }
    if matches!(b[idx], b'+' | b'-') && idx + 6 == b.len() && b[idx + 3] == b':' {
        let Some(tz_h) = parse_num(&b[idx + 1..idx + 3]) else {
            return false;
        };
        let Some(tz_m) = parse_num(&b[idx + 4..idx + 6]) else {
            return false;
        };
        return tz_h <= 23 && tz_m <= 59;
    }
    false
}

fn manifest_err(path: impl Into<String>, message: impl Into<String>) -> VoiceAiError {
    VoiceAiError::InvalidManifest {
        path: path.into(),
        message: message.into(),
    }
}

/// Parses JSON strictly against `protocol/voice-models.schema.json` and runs
/// all semantic and security invariants.
pub fn validate_manifest_json(raw: &str) -> Result<VoiceModelManifest, VoiceAiError> {
    let manifest: VoiceModelManifest = serde_json::from_str(raw).map_err(|err| {
        manifest_err(
            "/",
            format!("JSON schema decode error: {}", sanitize_serde_error(&err)),
        )
    })?;
    validate_manifest(&manifest)?;
    Ok(manifest)
}

fn sanitize_serde_error(err: &serde_json::Error) -> String {
    let raw = err.to_string();
    // Avoid echoing raw URL values or potentially sensitive tokens in error text.
    if raw.contains("https://") || raw.contains("http://") || raw.contains('@') {
        "schema constraint violation in URL or string value".to_string()
    } else {
        raw
    }
}

/// Validates a parsed [`VoiceModelManifest`] against all ADR 0006 and
/// `protocol/voice-models.schema.json` invariants.
pub fn validate_manifest(manifest: &VoiceModelManifest) -> Result<(), VoiceAiError> {
    if manifest.schema_version != VOICE_MODEL_MANIFEST_SCHEMA_VERSION {
        return Err(manifest_err(
            "/schema_version",
            format!("must equal {VOICE_MODEL_MANIFEST_SCHEMA_VERSION}"),
        ));
    }
    if !is_valid_rfc3339_datetime(&manifest.generated_at) {
        return Err(manifest_err(
            "/generated_at",
            "must be a valid RFC 3339 date-time string",
        ));
    }
    if manifest.default_mirror_urls.is_empty()
        || manifest.default_mirror_urls.len() > MAX_MIRROR_URLS
    {
        return Err(manifest_err(
            "/default_mirror_urls",
            format!("must contain 1..={MAX_MIRROR_URLS} unique HTTPS mirror URLs"),
        ));
    }
    let mut seen_default_mirrors = HashSet::new();
    for (idx, url) in manifest.default_mirror_urls.iter().enumerate() {
        if !is_valid_https_mirror_url(url) {
            return Err(manifest_err(
                format!("/default_mirror_urls/{idx}"),
                "must be an HTTPS URL without embedded userinfo and port in 1..=65535",
            ));
        }
        if !seen_default_mirrors.insert(url.as_str()) {
            return Err(manifest_err(
                format!("/default_mirror_urls/{idx}"),
                "duplicate mirror URL",
            ));
        }
    }
    if manifest.models.is_empty() || manifest.models.len() > MAX_MANIFEST_MODELS {
        return Err(manifest_err(
            "/models",
            format!("must contain 1..={MAX_MANIFEST_MODELS} model entries"),
        ));
    }

    let mut seen_ids = HashSet::new();
    for (idx, entry) in manifest.models.iter().enumerate() {
        if !is_valid_model_id(&entry.id) {
            return Err(manifest_err(
                format!("/models/{idx}/id"),
                "must match ^[a-z0-9]+(?:[._-][a-z0-9]+)*$ (3..=96 chars, no path traversal)",
            ));
        }
        if !seen_ids.insert(entry.id.as_str()) {
            return Err(manifest_err(
                format!("/models/{idx}/id"),
                "duplicate model id",
            ));
        }
        if entry.display_name.trim().is_empty()
            || entry.display_name.chars().count() > 128
            || contains_control_chars(&entry.display_name)
        {
            return Err(manifest_err(
                format!("/models/{idx}/display_name"),
                "must be 1..=128 printable characters",
            ));
        }
        if !is_valid_model_family(&entry.family) {
            return Err(manifest_err(
                format!("/models/{idx}/family"),
                "must match ^[a-z0-9]+(?:[._-][a-z0-9]+)*$ (2..=64 chars)",
            ));
        }
        if entry.license.trim().is_empty()
            || entry.license.chars().count() > 64
            || contains_control_chars(&entry.license)
        {
            return Err(manifest_err(
                format!("/models/{idx}/license"),
                "must be 1..=64 printable characters",
            ));
        }
        if entry.size_bytes > MAX_MODEL_BYTES {
            return Err(manifest_err(
                format!("/models/{idx}/size_bytes"),
                format!("must be <= {MAX_MODEL_BYTES} bytes"),
            ));
        }
        if entry.checksum_algorithm != REQUIRED_CHECKSUM_ALGORITHM {
            return Err(manifest_err(
                format!("/models/{idx}/checksum_algorithm"),
                "must equal 'sha256'",
            ));
        }
        if !is_valid_sha256_hex(&entry.sha256) {
            return Err(manifest_err(
                format!("/models/{idx}/sha256"),
                "must be a 64-character lowercase hex SHA-256 digest",
            ));
        }
        if entry.mirror_urls.is_empty() || entry.mirror_urls.len() > MAX_MIRROR_URLS {
            return Err(manifest_err(
                format!("/models/{idx}/mirror_urls"),
                format!("must contain 1..={MAX_MIRROR_URLS} unique HTTPS mirror URLs"),
            ));
        }
        let mut seen_mirrors = HashSet::new();
        for (m_idx, url) in entry.mirror_urls.iter().enumerate() {
            if !is_valid_https_mirror_url(url) {
                return Err(manifest_err(
                    format!("/models/{idx}/mirror_urls/{m_idx}"),
                    "must be an HTTPS URL without embedded userinfo and port in 1..=65535",
                ));
            }
            if !seen_mirrors.insert(url.as_str()) {
                return Err(manifest_err(
                    format!("/models/{idx}/mirror_urls/{m_idx}"),
                    "duplicate mirror URL",
                ));
            }
        }
        if entry.sample_rate_hz != VOICE_AI_SAMPLE_RATE_HZ {
            return Err(manifest_err(
                format!("/models/{idx}/sample_rate_hz"),
                format!("must equal {VOICE_AI_SAMPLE_RATE_HZ}"),
            ));
        }
        if entry.hop_samples == 0 || entry.hop_samples > MAX_HOP_SAMPLES {
            return Err(manifest_err(
                format!("/models/{idx}/hop_samples"),
                format!("must be in 1..={MAX_HOP_SAMPLES}"),
            ));
        }
        if entry.lookahead_samples > MAX_LOOKAHEAD_SAMPLES {
            return Err(manifest_err(
                format!("/models/{idx}/lookahead_samples"),
                format!("must be in 0..={MAX_LOOKAHEAD_SAMPLES}"),
            ));
        }
        if !is_valid_semver(&entry.min_client_version) {
            return Err(manifest_err(
                format!("/models/{idx}/min_client_version"),
                "must be a valid SemVer 2.0.0 string",
            ));
        }
        if let Some(notes) = &entry.notes {
            if notes.chars().count() > 1024 {
                return Err(manifest_err(
                    format!("/models/{idx}/notes"),
                    "must be <= 1024 characters",
                ));
            }
        }
    }
    Ok(())
}

/// Resolves ordered, deduplicated HTTPS mirror URLs for a model entry,
/// preferring valid user-configured mirrors before manifest entry mirrors.
pub fn resolve_mirror_urls(entry: &VoiceModelEntry, user_mirrors: &[String]) -> Vec<String> {
    let mut seen = HashSet::new();
    let mut out = Vec::new();
    for url in user_mirrors.iter().chain(entry.mirror_urls.iter()) {
        let trimmed = url.trim();
        if is_valid_https_mirror_url(trimmed) && seen.insert(trimmed.to_string()) {
            out.push(trimmed.to_string());
        }
    }
    out
}

// ============================================================================
// Hi-Res / `music_hifi` Auto-Bypass Pure Helper (ADR 0006 §2-3)
// ============================================================================

/// Reason why the active enhancement tier is bypassed.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum BypassReason {
    None,
    MusicHiFiProfile,
    HiResAudioPreference,
    BothMusicAndHiRes,
}

/// Resolved runtime 3A configuration after applying Hi-Res / `music_hifi` auto-bypass.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize)]
pub struct EffectiveVoiceAiState {
    pub requested_tier: VoiceEnhancementTier,
    pub effective_tier: VoiceEnhancementTier,
    pub bypassed: bool,
    pub bypass_reason: BypassReason,
    pub effective_post_vad_agc: bool,
    /// Unconditionally `false` per ADR 0006 (pre-VAD capture AGC is disabled).
    pub pre_vad_capture_agc: bool,
    pub effective_echo_cancellation: bool,
    pub effective_webrtc_ns: bool,
    pub noise_cancellation_mode: &'static str,
}

/// Computes effective Voice AI 3A settings without mutating the user's persisted
/// `requested_tier`, automatically bypassing all stages during `music_hifi` or
/// `hi_res_audio_enabled`.
pub fn resolve_effective_tier(
    requested_tier: VoiceEnhancementTier,
    audio_profile: AudioProfile,
    hi_res_audio_enabled: bool,
    requested_post_vad_agc: bool,
) -> EffectiveVoiceAiState {
    let music = audio_profile == AudioProfile::MusicHiFi;
    let bypass_reason = match (music, hi_res_audio_enabled) {
        (true, true) => BypassReason::BothMusicAndHiRes,
        (true, false) => BypassReason::MusicHiFiProfile,
        (false, true) => BypassReason::HiResAudioPreference,
        (false, false) => BypassReason::None,
    };
    if bypass_reason != BypassReason::None {
        return EffectiveVoiceAiState {
            requested_tier,
            effective_tier: VoiceEnhancementTier::Off,
            bypassed: true,
            bypass_reason,
            effective_post_vad_agc: false,
            pre_vad_capture_agc: false,
            effective_echo_cancellation: false,
            effective_webrtc_ns: false,
            noise_cancellation_mode: "none",
        };
    }

    EffectiveVoiceAiState {
        requested_tier,
        effective_tier: requested_tier,
        bypassed: false,
        bypass_reason: BypassReason::None,
        effective_post_vad_agc: requested_post_vad_agc
            && requested_tier != VoiceEnhancementTier::Off,
        pre_vad_capture_agc: false,
        effective_echo_cancellation: requested_tier.uses_echo_cancellation(),
        effective_webrtc_ns: requested_tier.uses_webrtc_ns(),
        noise_cancellation_mode: requested_tier.noise_cancellation_mode(),
    }
}

// ============================================================================
// `RTF > 0.5` Degradation State Machine (ADR 0006 §6)
// ============================================================================

/// Watchdog parameters governing automatic `RTF > 0.5` degradation and recovery.
#[derive(Debug, Clone, Copy, PartialEq)]
pub struct RtfWatchdogConfig {
    pub degrade_threshold: f64,
    pub recover_threshold: f64,
    pub consecutive_hops_to_degrade: u32,
    pub recovery_cooldown_hops: u32,
    pub ema_alpha: f64,
}

impl Default for RtfWatchdogConfig {
    fn default() -> Self {
        Self {
            degrade_threshold: DEFAULT_RTF_DEGRADE_THRESHOLD,
            recover_threshold: DEFAULT_RTF_RECOVER_THRESHOLD,
            consecutive_hops_to_degrade: DEFAULT_RTF_CONSECUTIVE_HOPS,
            recovery_cooldown_hops: DEFAULT_RTF_RECOVERY_COOLDOWN_HOPS,
            ema_alpha: DEFAULT_RTF_EMA_ALPHA,
        }
    }
}

/// Reason attached to a degradation alert or fallback step.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum DegradationReason {
    None,
    RtfOverload,
    ModelMissing,
    ModelCorrupt,
    RuntimeError,
    VoiceprintUnavailable,
    HiResBypass,
}

/// Transition emitted when the degradation state machine changes active tier.
#[derive(Debug, Clone, Copy, PartialEq)]
pub struct TierTransition {
    pub from: VoiceEnhancementTier,
    pub to: VoiceEnhancementTier,
    pub reason: DegradationReason,
    pub rtf_ema: f64,
}

/// Non-blocking banner state displayed when the active tier differs from requested.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct DegradationAlert {
    pub active: bool,
    pub requested_tier: VoiceEnhancementTier,
    pub active_tier: VoiceEnhancementTier,
    pub reason: DegradationReason,
    pub rtf_ema: f64,
    pub consecutive_overload_hops: u32,
    pub message: String,
}

/// Pure deterministic state machine enforcing ADR 0006's `RTF > 0.5` sustained-window
/// fallback ladder without audio dropouts or rapid flapping.
#[derive(Debug, Clone, PartialEq)]
pub struct RtfDegradationStateMachine {
    config: RtfWatchdogConfig,
    requested_tier: VoiceEnhancementTier,
    active_tier: VoiceEnhancementTier,
    reason: DegradationReason,
    rtf_ema: f64,
    ema_initialized: bool,
    consecutive_overload_hops: u32,
    recovery_ready_hops: u32,
    non_finite_hops: u64,
}

impl RtfDegradationStateMachine {
    /// Creates a new state machine starting at `requested_tier`.
    pub fn new(requested_tier: VoiceEnhancementTier, config: RtfWatchdogConfig) -> Self {
        Self {
            config: RtfWatchdogConfig {
                degrade_threshold: if config.degrade_threshold.is_finite()
                    && config.degrade_threshold > 0.0
                {
                    config.degrade_threshold
                } else {
                    DEFAULT_RTF_DEGRADE_THRESHOLD
                },
                recover_threshold: if config.recover_threshold.is_finite()
                    && config.recover_threshold >= 0.0
                {
                    config.recover_threshold.min(config.degrade_threshold)
                } else {
                    DEFAULT_RTF_RECOVER_THRESHOLD
                },
                consecutive_hops_to_degrade: config.consecutive_hops_to_degrade.max(1),
                recovery_cooldown_hops: config.recovery_cooldown_hops.max(1),
                ema_alpha: if config.ema_alpha.is_finite() {
                    config.ema_alpha.clamp(0.01, 1.0)
                } else {
                    DEFAULT_RTF_EMA_ALPHA
                },
            },
            requested_tier,
            active_tier: requested_tier,
            reason: DegradationReason::None,
            rtf_ema: 0.0,
            ema_initialized: false,
            consecutive_overload_hops: 0,
            recovery_ready_hops: 0,
            non_finite_hops: 0,
        }
    }

    pub fn config(&self) -> RtfWatchdogConfig {
        self.config
    }

    pub fn requested_tier(&self) -> VoiceEnhancementTier {
        self.requested_tier
    }

    pub fn active_tier(&self) -> VoiceEnhancementTier {
        self.active_tier
    }

    pub fn rtf_ema(&self) -> f64 {
        self.rtf_ema
    }

    pub fn non_finite_hops(&self) -> u64 {
        self.non_finite_hops
    }

    pub fn is_degraded(&self) -> bool {
        self.active_tier < self.requested_tier
    }

    /// Returns `true` when degraded and enough consecutive low-RTF hops have
    /// passed to safely allow a user- or policy-triggered step back up.
    pub fn can_recover(&self) -> bool {
        self.is_degraded() && self.recovery_ready_hops >= self.config.recovery_cooldown_hops
    }

    /// Updates the user's desired tier and clears any active degradation alert.
    pub fn set_requested_tier(&mut self, tier: VoiceEnhancementTier) {
        self.requested_tier = tier;
        self.active_tier = tier;
        self.reason = DegradationReason::None;
        self.consecutive_overload_hops = 0;
        self.recovery_ready_hops = 0;
    }

    /// Forces an immediate downward transition (e.g. missing/corrupt model or
    /// deleted voiceprint). Never promotes above `requested_tier`.
    pub fn force_downgrade(
        &mut self,
        target_tier: VoiceEnhancementTier,
        reason: DegradationReason,
    ) -> Option<TierTransition> {
        let clamped = target_tier.min(self.requested_tier);
        if clamped >= self.active_tier {
            return None;
        }
        let from = self.active_tier;
        self.active_tier = clamped;
        self.reason = reason;
        self.consecutive_overload_hops = 0;
        self.recovery_ready_hops = 0;
        Some(TierTransition {
            from,
            to: clamped,
            reason,
            rtf_ema: self.rtf_ema,
        })
    }

    /// Explicitly retries the user's requested tier, clearing alert state.
    pub fn retry_requested_tier(&mut self) -> Option<TierTransition> {
        if self.active_tier == self.requested_tier {
            return None;
        }
        let from = self.active_tier;
        self.active_tier = self.requested_tier;
        self.reason = DegradationReason::None;
        self.consecutive_overload_hops = 0;
        self.recovery_ready_hops = 0;
        Some(TierTransition {
            from,
            to: self.active_tier,
            reason: DegradationReason::None,
            rtf_ema: self.rtf_ema,
        })
    }

    /// Advances the watchdog by one observed processing hop.
    ///
    /// Non-finite or negative timings are treated as overload conditions to
    /// fail safe rather than stalling in a broken neural tier.
    pub fn observe_hop(&mut self, inference_ms: f64, hop_ms: f64) -> Option<TierTransition> {
        let overloaded = if !inference_ms.is_finite()
            || !hop_ms.is_finite()
            || inference_ms < 0.0
            || hop_ms <= 0.0
        {
            self.non_finite_hops = self.non_finite_hops.saturating_add(1);
            true
        } else {
            let rtf = inference_ms / hop_ms;
            if !self.ema_initialized {
                self.rtf_ema = rtf;
                self.ema_initialized = true;
            } else {
                let a = self.config.ema_alpha;
                self.rtf_ema = a * rtf + (1.0 - a) * self.rtf_ema;
            }
            if rtf < self.config.recover_threshold {
                self.recovery_ready_hops = self.recovery_ready_hops.saturating_add(1);
            } else {
                self.recovery_ready_hops = 0;
            }
            rtf > self.config.degrade_threshold
        };

        if overloaded {
            self.recovery_ready_hops = 0;
            self.consecutive_overload_hops = self.consecutive_overload_hops.saturating_add(1);
            if self.consecutive_overload_hops >= self.config.consecutive_hops_to_degrade {
                if let Some(next) = self.active_tier.fallback_step() {
                    let from = self.active_tier;
                    self.active_tier = next;
                    self.reason = DegradationReason::RtfOverload;
                    self.consecutive_overload_hops = 0;
                    self.recovery_ready_hops = 0;
                    return Some(TierTransition {
                        from,
                        to: next,
                        reason: DegradationReason::RtfOverload,
                        rtf_ema: self.rtf_ema,
                    });
                }
            }
        } else {
            self.consecutive_overload_hops = 0;
        }
        None
    }

    /// Steps back up by one tier only after the full recovery cooldown window
    /// has confirmed sustained headroom below `recover_threshold`.
    pub fn try_recover_step(&mut self) -> Option<TierTransition> {
        if !self.can_recover() {
            return None;
        }
        let next = match self.active_tier {
            VoiceEnhancementTier::Off => VoiceEnhancementTier::Standard,
            VoiceEnhancementTier::Standard => VoiceEnhancementTier::StudioAi,
            VoiceEnhancementTier::StudioAi => VoiceEnhancementTier::VoiceLockBvc,
            VoiceEnhancementTier::VoiceLockBvc => VoiceEnhancementTier::VoiceIsolationProTse,
            VoiceEnhancementTier::VoiceIsolationProTse => return None,
        }
        .min(self.requested_tier);
        let from = self.active_tier;
        self.active_tier = next;
        self.recovery_ready_hops = 0;
        if self.active_tier == self.requested_tier {
            self.reason = DegradationReason::None;
        }
        Some(TierTransition {
            from,
            to: next,
            reason: self.reason,
            rtf_ema: self.rtf_ema,
        })
    }

    /// Returns a non-blocking alert snapshot while degraded, or `None` at requested tier.
    pub fn alert(&self) -> Option<DegradationAlert> {
        if !self.is_degraded() {
            return None;
        }
        let reason_text = match self.reason {
            DegradationReason::RtfOverload => "high CPU load (RTF > 0.5)",
            DegradationReason::ModelMissing => "required model not installed",
            DegradationReason::ModelCorrupt => "model verification failed",
            DegradationReason::RuntimeError => "runtime processing error",
            DegradationReason::VoiceprintUnavailable => "local voiceprint not enrolled",
            DegradationReason::HiResBypass => "Hi-Res / Music mode bypass",
            DegradationReason::None => "fallback active",
        };
        Some(DegradationAlert {
            active: true,
            requested_tier: self.requested_tier,
            active_tier: self.active_tier,
            reason: self.reason,
            rtf_ema: self.rtf_ema,
            consecutive_overload_hops: self.consecutive_overload_hops,
            message: format!(
                "Switched from {} to {} due to {}.",
                self.requested_tier.display_name(),
                self.active_tier.display_name(),
                reason_text
            ),
        })
    }
}

// ============================================================================
// Zero-Upload Voiceprint Enrollment State Machine & Redacted Status (ADR 0006 §7)
// ============================================================================

/// Lifecycle state for on-device voiceprint enrollment.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Default, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum VoiceprintEnrollmentState {
    #[default]
    NotEnrolled,
    Recording,
    ReadyToFinalize,
    CapReached,
    Enrolled,
    Cancelled,
    Failed,
}

/// Real-time signal quality feedback emitted during enrollment.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Default, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum EnrollmentQuality {
    #[default]
    Unknown,
    TooQuiet,
    Clipping,
    Good,
}

/// Per-frame acoustic quality metrics passed to enrollment (never raw PCM).
#[derive(Debug, Clone, Copy, PartialEq)]
pub struct EnrollmentFrameMetrics {
    pub duration_ms: u64,
    pub speech_detected: bool,
    pub snr_db: f32,
    pub peak_abs: f32,
}

/// Strictly redacted voiceprint status metadata safe for UI, logs, and MCP.
///
/// Privacy invariant: intentionally contains ZERO embedding vectors, ZERO raw
/// enrollment PCM, ZERO filesystem paths, and ZERO URL tokens.
#[derive(Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct VoiceprintStatus {
    pub enrolled: bool,
    pub enrollment_state: VoiceprintEnrollmentState,
    pub captured_speech_ms: u64,
    pub min_required_speech_ms: u64,
    pub max_speech_ms: u64,
    pub quality_rating: EnrollmentQuality,
    pub last_error: Option<String>,
}

impl Default for VoiceprintStatus {
    fn default() -> Self {
        Self {
            enrolled: false,
            enrollment_state: VoiceprintEnrollmentState::NotEnrolled,
            captured_speech_ms: 0,
            min_required_speech_ms: MIN_ENROLLMENT_SPEECH_MS,
            max_speech_ms: MAX_ENROLLMENT_SPEECH_MS,
            quality_rating: EnrollmentQuality::Unknown,
            last_error: None,
        }
    }
}

impl fmt::Debug for VoiceprintStatus {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.debug_struct("VoiceprintStatus")
            .field("enrolled", &self.enrolled)
            .field("enrollment_state", &self.enrollment_state)
            .field("captured_speech_ms", &self.captured_speech_ms)
            .field("min_required_speech_ms", &self.min_required_speech_ms)
            .field("max_speech_ms", &self.max_speech_ms)
            .field("quality_rating", &self.quality_rating)
            .field("has_error", &self.last_error.is_some())
            .field("embedding", &"<redacted>")
            .finish()
    }
}

impl fmt::Display for VoiceprintStatus {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        write!(
            f,
            "voiceprint(enrolled={}, state={:?}, speech={}ms/{}-{}ms, quality={:?})",
            self.enrolled,
            self.enrollment_state,
            self.captured_speech_ms,
            self.min_required_speech_ms,
            self.max_speech_ms,
            self.quality_rating
        )
    }
}

/// Deterministic zero-upload enrollment state machine (5 s minimum, 10 s cap).
#[derive(Debug, Clone, PartialEq, Eq, Default)]
pub struct VoiceprintEnrollmentMachine {
    enrolled: bool,
    state: VoiceprintEnrollmentState,
    captured_speech_ms: u64,
    quality_rating: EnrollmentQuality,
    last_error: Option<String>,
}

impl VoiceprintEnrollmentMachine {
    pub fn new() -> Self {
        Self::default()
    }

    /// Starts a new local-only enrollment session after explicit user consent.
    pub fn start(&mut self, user_consented: bool) -> Result<VoiceprintStatus, VoiceAiError> {
        if !user_consented {
            self.last_error = Some("explicit user consent required".to_string());
            return Err(VoiceAiError::ConsentRequired);
        }
        self.state = VoiceprintEnrollmentState::Recording;
        self.captured_speech_ms = 0;
        self.quality_rating = EnrollmentQuality::Unknown;
        self.last_error = None;
        Ok(self.status())
    }

    /// Feeds one enrollment frame's quality metrics, enforcing the 10 s cap.
    pub fn push_frame(
        &mut self,
        metrics: EnrollmentFrameMetrics,
    ) -> Result<VoiceprintStatus, VoiceAiError> {
        match self.state {
            VoiceprintEnrollmentState::Recording | VoiceprintEnrollmentState::ReadyToFinalize => {}
            VoiceprintEnrollmentState::CapReached => {
                return Err(VoiceAiError::EnrollmentCapReached)
            }
            _ => {
                return Err(VoiceAiError::InvalidState(
                    "enrollment session is not active".to_string(),
                ));
            }
        }

        if metrics.peak_abs.is_finite() && metrics.peak_abs >= 0.98 {
            self.quality_rating = EnrollmentQuality::Clipping;
        } else if metrics.snr_db.is_finite() && metrics.snr_db < 8.0 {
            self.quality_rating = EnrollmentQuality::TooQuiet;
        } else if metrics.speech_detected {
            self.quality_rating = EnrollmentQuality::Good;
        }

        if metrics.speech_detected && metrics.duration_ms > 0 {
            self.captured_speech_ms = self
                .captured_speech_ms
                .saturating_add(metrics.duration_ms)
                .min(MAX_ENROLLMENT_SPEECH_MS);
        }

        if self.captured_speech_ms >= MAX_ENROLLMENT_SPEECH_MS {
            self.state = VoiceprintEnrollmentState::CapReached;
        } else if self.captured_speech_ms >= MIN_ENROLLMENT_SPEECH_MS {
            self.state = VoiceprintEnrollmentState::ReadyToFinalize;
        }
        Ok(self.status())
    }

    /// Finalizes enrollment once at least 5 s of speech have been captured.
    pub fn finalize(&mut self) -> Result<VoiceprintStatus, VoiceAiError> {
        match self.state {
            VoiceprintEnrollmentState::ReadyToFinalize
            | VoiceprintEnrollmentState::CapReached
            | VoiceprintEnrollmentState::Recording => {}
            _ => {
                return Err(VoiceAiError::InvalidState(
                    "no active enrollment session to finalize".to_string(),
                ));
            }
        }
        if self.captured_speech_ms < MIN_ENROLLMENT_SPEECH_MS {
            self.last_error = Some("insufficient speech captured".to_string());
            self.state = VoiceprintEnrollmentState::Failed;
            return Err(VoiceAiError::InsufficientEnrollmentSpeech {
                captured_ms: self.captured_speech_ms,
                required_ms: MIN_ENROLLMENT_SPEECH_MS,
            });
        }
        self.enrolled = true;
        self.state = VoiceprintEnrollmentState::Enrolled;
        self.last_error = None;
        Ok(self.status())
    }

    /// Cancels an in-progress enrollment and discards captured progress while
    /// preserving any previously finalized enrollment flag.
    pub fn cancel(&mut self) -> VoiceprintStatus {
        self.captured_speech_ms = 0;
        self.quality_rating = EnrollmentQuality::Unknown;
        self.last_error = None;
        self.state = if self.enrolled {
            VoiceprintEnrollmentState::Enrolled
        } else {
            VoiceprintEnrollmentState::Cancelled
        };
        self.status()
    }

    /// Deterministically deletes any enrolled voiceprint and clears all state.
    pub fn delete(&mut self) -> VoiceprintStatus {
        self.enrolled = false;
        self.captured_speech_ms = 0;
        self.quality_rating = EnrollmentQuality::Unknown;
        self.last_error = None;
        self.state = VoiceprintEnrollmentState::NotEnrolled;
        self.status()
    }

    /// Returns a strictly redacted status snapshot.
    pub fn status(&self) -> VoiceprintStatus {
        VoiceprintStatus {
            enrolled: self.enrolled,
            enrollment_state: self.state,
            captured_speech_ms: self.captured_speech_ms,
            min_required_speech_ms: MIN_ENROLLMENT_SPEECH_MS,
            max_speech_ms: MAX_ENROLLMENT_SPEECH_MS,
            quality_rating: self.quality_rating,
            last_error: self.last_error.clone(),
        }
    }
}

// ============================================================================
// Pure `VoiceAiBackend` Trait & Deterministic `MockVoiceAiBackend`
// ============================================================================

/// Download / installation lifecycle state for a cataloged voice model.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum ModelInstallState {
    NotInstalled,
    Downloading,
    Verifying,
    Installed,
    Failed,
    Cancelled,
}

/// Redacted public status summary for a single voice model.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct ModelStatus {
    pub model_id: String,
    pub tier: ModelTier,
    pub state: ModelInstallState,
    pub size_bytes: u64,
    pub bytes_downloaded: u64,
    pub bundled_builtin: bool,
    pub last_error: Option<String>,
}

/// Noise suppressor currently processing microphone audio (`mumbo_voice_noise_suppression_status_json`).
#[derive(Debug, Clone, Copy, PartialEq, Eq, Default, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum NoiseSuppressionBackend {
    Rnnoise,
    Webrtc,
    None,
    #[default]
    Unavailable,
}

/// Reason RNNoise is not actively processing microphone audio.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Default, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum NoiseSuppressionBypassReason {
    None,
    Disabled,
    MusicMode,
    NotCapturing,
    NotIncluded,
    UnsupportedFormat,
    CpuBudgetExceeded,
    RuntimeError,
    #[default]
    Unavailable,
}

/// Redacted live microphone noise-suppression status reported by `mumbo_voice`.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct NoiseSuppressionStatus {
    #[serde(default)]
    pub active_backend: NoiseSuppressionBackend,
    #[serde(default)]
    pub bypass_reason: NoiseSuppressionBypassReason,
    #[serde(default)]
    pub rtf_ema: f32,
    #[serde(default)]
    pub frames_processed: u64,
    #[serde(default)]
    pub sample_rate_hz: u32,
}

impl NoiseSuppressionStatus {
    /// Status used when the native symbols or voice handle are unavailable.
    pub const fn unavailable() -> Self {
        Self {
            active_backend: NoiseSuppressionBackend::Unavailable,
            bypass_reason: NoiseSuppressionBypassReason::Unavailable,
            rtf_ema: 0.0,
            frames_processed: 0,
            sample_rate_hz: 0,
        }
    }

    /// Returns `true` strictly when RNNoise is actively processing microphone audio.
    pub const fn is_rnnoise_active(&self) -> bool {
        matches!(self.active_backend, NoiseSuppressionBackend::Rnnoise)
    }

    /// Parses a JSON payload from `mumbo_voice_noise_suppression_status_json`.
    /// Returns [`Self::unavailable`] on empty, malformed, or unrecognized payloads
    /// and sanitizes non-finite `rtf_ema` values to `0.0`.
    pub fn from_json_str(raw: &str) -> Self {
        let trimmed = raw.trim();
        if trimmed.is_empty() {
            return Self::unavailable();
        }
        let Ok(mut status) = serde_json::from_str::<Self>(trimmed) else {
            return Self::unavailable();
        };
        if !status.rtf_ema.is_finite() || status.rtf_ema < 0.0 {
            status.rtf_ema = 0.0;
        }
        status
    }

    /// Human-readable status label for settings cards and accessibility labels.
    pub const fn describe_for_ui(&self) -> &'static str {
        if self.is_rnnoise_active() {
            return "RNNoise Active";
        }
        match (self.active_backend, self.bypass_reason) {
            (NoiseSuppressionBackend::Webrtc, NoiseSuppressionBypassReason::CpuBudgetExceeded) => {
                "WebRTC Fallback (CPU Budget)"
            }
            (NoiseSuppressionBackend::Webrtc, NoiseSuppressionBypassReason::UnsupportedFormat) => {
                "WebRTC Fallback (Non-48 kHz)"
            }
            (NoiseSuppressionBackend::Webrtc, NoiseSuppressionBypassReason::NotIncluded) => {
                "WebRTC Fallback (Not Bundled)"
            }
            (NoiseSuppressionBackend::Webrtc, NoiseSuppressionBypassReason::RuntimeError) => {
                "WebRTC Fallback (Error)"
            }
            (NoiseSuppressionBackend::Webrtc, _) => "WebRTC Fallback",
            (_, NoiseSuppressionBypassReason::MusicMode) => "Bypassed (Hi-Res)",
            (_, NoiseSuppressionBypassReason::Disabled) => "Disabled",
            (_, NoiseSuppressionBypassReason::NotCapturing) => "Standby",
            (_, NoiseSuppressionBypassReason::NotIncluded) => "Not Bundled",
            (_, NoiseSuppressionBypassReason::UnsupportedFormat) => "Unsupported Format",
            (_, NoiseSuppressionBypassReason::CpuBudgetExceeded) => "CPU Budget Exceeded",
            (_, NoiseSuppressionBypassReason::RuntimeError) => "Runtime Error",
            _ => "Unavailable",
        }
    }
}

/// Optional C-ABI symbol signature for `mumbo_voice_set_noise_suppression`.
pub type SetNoiseSuppressionFn = unsafe extern "C" fn(*mut std::ffi::c_void, bool) -> i32;
/// Optional C-ABI symbol signature for `mumbo_voice_noise_suppression_status_json`.
pub type NoiseSuppressionStatusJsonFn =
    unsafe extern "C" fn(*mut std::ffi::c_void) -> *mut std::os::raw::c_char;
/// Optional C-ABI symbol signature for `mumbo_voice_free_string`.
pub type FreeVoiceStringFn = unsafe extern "C" fn(*mut std::os::raw::c_char);

/// Optionally resolved C-ABI bridge for `mumbo_voice_set_noise_suppression` and
/// `mumbo_voice_noise_suppression_status_json` (Issue #690).
#[derive(Clone, Copy)]
pub struct NoiseSuppressionFfiBridge {
    set_noise_suppression: Option<SetNoiseSuppressionFn>,
    status_json: Option<NoiseSuppressionStatusJsonFn>,
    free_string: Option<FreeVoiceStringFn>,
}

impl fmt::Debug for NoiseSuppressionFfiBridge {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.debug_struct("NoiseSuppressionFfiBridge")
            .field("available", &self.is_available())
            .finish()
    }
}

impl NoiseSuppressionFfiBridge {
    /// Creates an unavailable bridge that gracefully reports [`NoiseSuppressionStatus::unavailable`].
    pub const fn unavailable() -> Self {
        Self {
            set_noise_suppression: None,
            status_json: None,
            free_string: None,
        }
    }

    /// Creates a bridge from explicit optional function pointers (useful for tests).
    pub const fn from_fn_ptrs(
        set_noise_suppression: Option<SetNoiseSuppressionFn>,
        status_json: Option<NoiseSuppressionStatusJsonFn>,
        free_string: Option<FreeVoiceStringFn>,
    ) -> Self {
        Self {
            set_noise_suppression,
            status_json,
            free_string,
        }
    }

    /// Resolves `mumbo_voice_set_noise_suppression`, `mumbo_voice_noise_suppression_status_json`,
    /// and `mumbo_voice_free_string` lazily via POSIX `dlsym(RTLD_DEFAULT, ...)`.
    /// Returns an unavailable bridge when symbols are not exported.
    #[cfg(unix)]
    pub fn resolve_default() -> Self {
        extern "C" {
            fn dlsym(
                handle: *mut std::ffi::c_void,
                symbol: *const std::os::raw::c_char,
            ) -> *mut std::ffi::c_void;
        }
        #[cfg(target_vendor = "apple")]
        let rtld_default: *mut std::ffi::c_void = (-2isize) as *mut std::ffi::c_void;
        #[cfg(not(target_vendor = "apple"))]
        let rtld_default: *mut std::ffi::c_void = std::ptr::null_mut();

        // SAFETY: All symbol names are static NUL-terminated ASCII strings.
        unsafe {
            let set_ptr = dlsym(rtld_default, c"mumbo_voice_set_noise_suppression".as_ptr());
            let status_ptr = dlsym(
                rtld_default,
                c"mumbo_voice_noise_suppression_status_json".as_ptr(),
            );
            let free_ptr = dlsym(rtld_default, c"mumbo_voice_free_string".as_ptr());
            if set_ptr.is_null() || status_ptr.is_null() || free_ptr.is_null() {
                return Self::unavailable();
            }
            Self::from_fn_ptrs(
                Some(std::mem::transmute::<
                    *mut std::ffi::c_void,
                    SetNoiseSuppressionFn,
                >(set_ptr)),
                Some(std::mem::transmute::<
                    *mut std::ffi::c_void,
                    NoiseSuppressionStatusJsonFn,
                >(status_ptr)),
                Some(std::mem::transmute::<
                    *mut std::ffi::c_void,
                    FreeVoiceStringFn,
                >(free_ptr)),
            )
        }
    }

    /// Non-Unix fallback returning an unavailable bridge.
    #[cfg(not(unix))]
    pub const fn resolve_default() -> Self {
        Self::unavailable()
    }

    /// Returns `true` when all required optional C-ABI symbols are resolved.
    pub const fn is_available(&self) -> bool {
        self.set_noise_suppression.is_some()
            && self.status_json.is_some()
            && self.free_string.is_some()
    }

    /// Calls `mumbo_voice_set_noise_suppression` when resolved and `handle` is non-null.
    ///
    /// # Safety
    ///
    /// `handle` must be null or a valid `MumboVoiceHandle*`.
    pub unsafe fn set_enabled(&self, handle: *mut std::ffi::c_void, enabled: bool) -> bool {
        if handle.is_null() {
            return false;
        }
        let Some(func) = self.set_noise_suppression else {
            return false;
        };
        func(handle, enabled) == 0
    }

    /// Queries `mumbo_voice_noise_suppression_status_json` when resolved and `handle` is non-null.
    /// Always releases any non-null string pointer via `mumbo_voice_free_string`.
    ///
    /// # Safety
    ///
    /// `handle` must be null or a valid `MumboVoiceHandle*`.
    pub unsafe fn query_status(&self, handle: *mut std::ffi::c_void) -> NoiseSuppressionStatus {
        if handle.is_null() {
            return NoiseSuppressionStatus::unavailable();
        }
        let (Some(status_fn), Some(free_fn)) = (self.status_json, self.free_string) else {
            return NoiseSuppressionStatus::unavailable();
        };
        let ptr = status_fn(handle);
        if ptr.is_null() {
            return NoiseSuppressionStatus::unavailable();
        }
        let parsed = std::ffi::CStr::from_ptr(ptr)
            .to_str()
            .map(NoiseSuppressionStatus::from_json_str)
            .unwrap_or_else(|_| NoiseSuppressionStatus::unavailable());
        free_fn(ptr);
        parsed
    }
}

/// Redacted runtime telemetry snapshot safe for UI banners, logs, and MCP.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct VoiceAiTelemetry {
    pub requested_tier: VoiceEnhancementTier,
    pub active_tier: VoiceEnhancementTier,
    pub bypassed_for_hi_res: bool,
    pub bypass_reason: BypassReason,
    pub rtf_ema: f64,
    pub inference_dropped_hops: u64,
    pub non_finite_sanitized_hops: u64,
    pub degradation_alert: Option<DegradationAlert>,
    pub voiceprint_enrolled: bool,
    /// Always `false` per ADR 0006 OSS self-hosted guarantee.
    pub is_cloud_only: bool,
    /// Live microphone noise-suppression status when reported by `mumbo_voice`.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub noise_suppression: Option<NoiseSuppressionStatus>,
}

/// Pure backend trait decoupling headless settings/UI logic from model
/// downloads, Rust C ABI calls, and live audio processing.
pub trait VoiceAiBackend: Send {
    fn list_models(&self) -> Vec<ModelStatus>;
    fn model_status(&self, model_id: &str) -> Option<ModelStatus>;
    fn start_model_download(&mut self, model_id: &str) -> Result<ModelStatus, VoiceAiError>;
    fn cancel_model_download(&mut self, model_id: &str) -> Result<ModelStatus, VoiceAiError>;
    fn delete_model(&mut self, model_id: &str) -> Result<ModelStatus, VoiceAiError>;

    fn start_enrollment(&mut self, user_consented: bool) -> Result<VoiceprintStatus, VoiceAiError>;
    fn push_enrollment_frame(
        &mut self,
        metrics: EnrollmentFrameMetrics,
    ) -> Result<VoiceprintStatus, VoiceAiError>;
    fn finalize_enrollment(&mut self) -> Result<VoiceprintStatus, VoiceAiError>;
    fn cancel_enrollment(&mut self) -> VoiceprintStatus;
    fn delete_voiceprint(&mut self) -> VoiceprintStatus;
    fn voiceprint_status(&self) -> VoiceprintStatus;

    fn set_requested_tier(&mut self, tier: VoiceEnhancementTier) -> Result<(), VoiceAiError>;
    fn set_hi_res_bypass(&mut self, audio_profile: AudioProfile, hi_res_enabled: bool);
    fn telemetry(&self) -> VoiceAiTelemetry;
}

/// Deterministic offline [`VoiceAiBackend`] for unit tests and future GTK4 previews.
pub struct MockVoiceAiBackend {
    models: BTreeMap<String, ModelStatus>,
    enrollment: VoiceprintEnrollmentMachine,
    watchdog: RtfDegradationStateMachine,
    audio_profile: AudioProfile,
    hi_res_enabled: bool,
    inference_dropped_hops: u64,
}

impl Default for MockVoiceAiBackend {
    fn default() -> Self {
        Self::new()
    }
}

impl fmt::Debug for MockVoiceAiBackend {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.debug_struct("MockVoiceAiBackend")
            .field("model_count", &self.models.len())
            .field("voiceprint", &self.enrollment.status())
            .field("telemetry", &self.telemetry())
            .finish()
    }
}

impl MockVoiceAiBackend {
    /// Creates a deterministic mock backend pre-seeded with the canonical ADR 0006 models.
    pub fn new() -> Self {
        let mut models = BTreeMap::new();
        let seeds = [
            (
                MODEL_ID_RNNOISE_BUILTIN,
                ModelTier::FallbackBuiltin,
                87_040,
                true,
            ),
            (
                MODEL_ID_DFN3_STANDARD,
                ModelTier::Standard,
                8_388_608,
                false,
            ),
            (MODEL_ID_DFN3_LL, ModelTier::LowLatency, 36_700_160, false),
            (MODEL_ID_SILERO_VAD, ModelTier::BvcL1, 1_887_436, false),
            (MODEL_ID_CAMPPLUS, ModelTier::BvcL2a, 29_360_128, false),
            (
                MODEL_ID_TSE_STREAMING,
                ModelTier::BvcL2bTse,
                41_943_040,
                false,
            ),
            (MODEL_ID_NEURAL_AES, ModelTier::NeuralAes, 12_582_912, false),
        ];
        for (id, tier, size_bytes, bundled) in seeds {
            models.insert(
                id.to_string(),
                ModelStatus {
                    model_id: id.to_string(),
                    tier,
                    state: if bundled {
                        ModelInstallState::Installed
                    } else {
                        ModelInstallState::NotInstalled
                    },
                    size_bytes,
                    bytes_downloaded: if bundled { size_bytes } else { 0 },
                    bundled_builtin: bundled,
                    last_error: None,
                },
            );
        }
        Self {
            models,
            enrollment: VoiceprintEnrollmentMachine::new(),
            watchdog: RtfDegradationStateMachine::new(
                VoiceEnhancementTier::Standard,
                RtfWatchdogConfig::default(),
            ),
            audio_profile: AudioProfile::Voice,
            hi_res_enabled: false,
            inference_dropped_hops: 0,
        }
    }

    /// Creates a mock backend populated from a validated [`VoiceModelManifest`].
    pub fn from_manifest(manifest: &VoiceModelManifest) -> Self {
        let mut models = BTreeMap::new();
        for entry in &manifest.models {
            let bundled = entry.capabilities.bundled_builtin;
            models.insert(
                entry.id.clone(),
                ModelStatus {
                    model_id: entry.id.clone(),
                    tier: entry.tier,
                    state: if bundled {
                        ModelInstallState::Installed
                    } else {
                        ModelInstallState::NotInstalled
                    },
                    size_bytes: entry.size_bytes,
                    bytes_downloaded: if bundled { entry.size_bytes } else { 0 },
                    bundled_builtin: bundled,
                    last_error: None,
                },
            );
        }
        Self {
            models,
            enrollment: VoiceprintEnrollmentMachine::new(),
            watchdog: RtfDegradationStateMachine::new(
                VoiceEnhancementTier::Standard,
                RtfWatchdogConfig::default(),
            ),
            audio_profile: AudioProfile::Voice,
            hi_res_enabled: false,
            inference_dropped_hops: 0,
        }
    }

    /// Deterministically advances an in-flight download to `Installed`.
    pub fn complete_model_download(&mut self, model_id: &str) -> Result<ModelStatus, VoiceAiError> {
        let status = self
            .models
            .get_mut(model_id)
            .ok_or_else(|| VoiceAiError::UnknownModel(model_id.to_string()))?;
        if !matches!(
            status.state,
            ModelInstallState::Downloading | ModelInstallState::Verifying
        ) {
            return Err(VoiceAiError::InvalidState(
                "model is not currently downloading".to_string(),
            ));
        }
        status.bytes_downloaded = status.size_bytes;
        status.state = ModelInstallState::Installed;
        status.last_error = None;
        Ok(status.clone())
    }

    /// Deterministically marks an in-flight download as `Failed` with a safe reason.
    pub fn fail_model_download(
        &mut self,
        model_id: &str,
        reason: impl Into<String>,
    ) -> Result<ModelStatus, VoiceAiError> {
        let status = self
            .models
            .get_mut(model_id)
            .ok_or_else(|| VoiceAiError::UnknownModel(model_id.to_string()))?;
        status.bytes_downloaded = 0;
        status.state = ModelInstallState::Failed;
        status.last_error = Some(reason.into());
        Ok(status.clone())
    }

    /// Feeds a synthetic hop timing into the watchdog state machine.
    pub fn inject_rtf_hop(&mut self, inference_ms: f64, hop_ms: f64) -> Option<TierTransition> {
        let effective = resolve_effective_tier(
            self.watchdog.requested_tier(),
            self.audio_profile,
            self.hi_res_enabled,
            true,
        );
        if effective.bypassed {
            return None;
        }
        if inference_ms > hop_ms {
            self.inference_dropped_hops = self.inference_dropped_hops.saturating_add(1);
        }
        self.watchdog.observe_hop(inference_ms, hop_ms)
    }

    /// Requests recovery from degradation back to the user's requested tier.
    pub fn retry_requested_tier(&mut self) -> Option<TierTransition> {
        self.watchdog.retry_requested_tier()
    }
}

impl VoiceAiBackend for MockVoiceAiBackend {
    fn list_models(&self) -> Vec<ModelStatus> {
        self.models.values().cloned().collect()
    }

    fn model_status(&self, model_id: &str) -> Option<ModelStatus> {
        self.models.get(model_id).cloned()
    }

    fn start_model_download(&mut self, model_id: &str) -> Result<ModelStatus, VoiceAiError> {
        let status = self
            .models
            .get_mut(model_id)
            .ok_or_else(|| VoiceAiError::UnknownModel(model_id.to_string()))?;
        if status.state == ModelInstallState::Installed {
            return Ok(status.clone());
        }
        status.state = ModelInstallState::Downloading;
        status.bytes_downloaded = 0;
        status.last_error = None;
        Ok(status.clone())
    }

    fn cancel_model_download(&mut self, model_id: &str) -> Result<ModelStatus, VoiceAiError> {
        let status = self
            .models
            .get_mut(model_id)
            .ok_or_else(|| VoiceAiError::UnknownModel(model_id.to_string()))?;
        if !matches!(
            status.state,
            ModelInstallState::Downloading | ModelInstallState::Verifying
        ) {
            return Err(VoiceAiError::InvalidState(
                "no active download to cancel".to_string(),
            ));
        }
        status.state = ModelInstallState::Cancelled;
        status.bytes_downloaded = 0;
        status.last_error = None;
        Ok(status.clone())
    }

    fn delete_model(&mut self, model_id: &str) -> Result<ModelStatus, VoiceAiError> {
        let status = self
            .models
            .get_mut(model_id)
            .ok_or_else(|| VoiceAiError::UnknownModel(model_id.to_string()))?;
        if status.bundled_builtin {
            return Err(VoiceAiError::BuiltinModelProtected(model_id.to_string()));
        }
        status.state = ModelInstallState::NotInstalled;
        status.bytes_downloaded = 0;
        status.last_error = None;
        Ok(status.clone())
    }

    fn start_enrollment(&mut self, user_consented: bool) -> Result<VoiceprintStatus, VoiceAiError> {
        self.enrollment.start(user_consented)
    }

    fn push_enrollment_frame(
        &mut self,
        metrics: EnrollmentFrameMetrics,
    ) -> Result<VoiceprintStatus, VoiceAiError> {
        self.enrollment.push_frame(metrics)
    }

    fn finalize_enrollment(&mut self) -> Result<VoiceprintStatus, VoiceAiError> {
        self.enrollment.finalize()
    }

    fn cancel_enrollment(&mut self) -> VoiceprintStatus {
        self.enrollment.cancel()
    }

    fn delete_voiceprint(&mut self) -> VoiceprintStatus {
        let status = self.enrollment.delete();
        // ADR 0006 §7.5: immediately drop L2a/L2b down to L1 (StudioAi).
        if self.watchdog.active_tier().requires_voiceprint() {
            self.watchdog.force_downgrade(
                VoiceEnhancementTier::StudioAi,
                DegradationReason::VoiceprintUnavailable,
            );
        }
        status
    }

    fn voiceprint_status(&self) -> VoiceprintStatus {
        self.enrollment.status()
    }

    fn set_requested_tier(&mut self, tier: VoiceEnhancementTier) -> Result<(), VoiceAiError> {
        self.watchdog.set_requested_tier(tier);
        Ok(())
    }

    fn set_hi_res_bypass(&mut self, audio_profile: AudioProfile, hi_res_enabled: bool) {
        self.audio_profile = audio_profile;
        self.hi_res_enabled = hi_res_enabled;
    }

    fn telemetry(&self) -> VoiceAiTelemetry {
        let effective = resolve_effective_tier(
            self.watchdog.active_tier(),
            self.audio_profile,
            self.hi_res_enabled,
            true,
        );
        VoiceAiTelemetry {
            requested_tier: self.watchdog.requested_tier(),
            active_tier: effective.effective_tier,
            bypassed_for_hi_res: effective.bypassed,
            bypass_reason: effective.bypass_reason,
            rtf_ema: self.watchdog.rtf_ema(),
            inference_dropped_hops: self.inference_dropped_hops,
            non_finite_sanitized_hops: self.watchdog.non_finite_hops(),
            degradation_alert: if effective.bypassed {
                None
            } else {
                self.watchdog.alert()
            },
            voiceprint_enrolled: self.enrollment.status().enrolled,
            is_cloud_only: false,
            noise_suppression: None,
        }
    }
}

// ============================================================================
// Offline Unit Tests
// ============================================================================

#[cfg(test)]
mod tests {
    use super::*;

    const SAMPLE_MANIFEST_JSON: &str =
        include_str!("../../../protocol/fixtures/voice-models/manifest.sample.json");
    const INVALID_CASES_JSON: &str =
        include_str!("../../../protocol/fixtures/voice-models/invalid-cases.json");

    #[test]
    fn five_tiers_align_with_adr_0006_and_never_cloud_only() {
        assert_eq!(VoiceEnhancementTier::ALL.len(), 5);
        let expected = [
            (
                VoiceEnhancementTier::Off,
                "off",
                BvcLevel::None,
                "none",
                false,
                false,
            ),
            (
                VoiceEnhancementTier::Standard,
                "standard",
                BvcLevel::None,
                "webrtc_ns",
                true,
                true,
            ),
            (
                VoiceEnhancementTier::StudioAi,
                "studio_ai",
                BvcLevel::L1,
                "plugin_optional",
                true,
                false,
            ),
            (
                VoiceEnhancementTier::VoiceLockBvc,
                "voice_lock_bvc",
                BvcLevel::L2a,
                "plugin_optional",
                true,
                false,
            ),
            (
                VoiceEnhancementTier::VoiceIsolationProTse,
                "voice_isolation_pro_tse",
                BvcLevel::L2b,
                "plugin_optional",
                true,
                false,
            ),
        ];

        for (tier, wire, bvc, nc_mode, aec, webrtc_ns) in expected {
            assert_eq!(tier.as_str(), wire);
            assert_eq!(VoiceEnhancementTier::parse(wire).unwrap(), tier);
            assert!(!tier.is_cloud_only());
            assert_eq!(tier.bvc_level(), bvc);
            assert_eq!(tier.noise_cancellation_mode(), nc_mode);
            assert_eq!(tier.uses_echo_cancellation(), aec);
            assert_eq!(tier.uses_webrtc_ns(), webrtc_ns);
        }

        // Verify fallback ladder steps strictly downward to Off.
        assert_eq!(
            VoiceEnhancementTier::VoiceIsolationProTse.fallback_step(),
            Some(VoiceEnhancementTier::VoiceLockBvc)
        );
        assert_eq!(
            VoiceEnhancementTier::VoiceLockBvc.fallback_step(),
            Some(VoiceEnhancementTier::StudioAi)
        );
        assert_eq!(
            VoiceEnhancementTier::StudioAi.fallback_step(),
            Some(VoiceEnhancementTier::Standard)
        );
        assert_eq!(
            VoiceEnhancementTier::Standard.fallback_step(),
            Some(VoiceEnhancementTier::Off)
        );
        assert_eq!(VoiceEnhancementTier::Off.fallback_step(), None);
        assert!(VoiceEnhancementTier::parse("krisp_cloud").is_err());
    }

    #[test]
    fn preferences_backward_compatible_defaults_validation_and_persistence() {
        // Empty JSON object uses backward-compatible defaults.
        let prefs = VoiceAiPreferences::from_json_str("{}").expect("empty object parses");
        assert_eq!(prefs.requested_tier, VoiceEnhancementTier::Standard);
        assert!(prefs.mirror_urls.is_empty());
        assert!(prefs.agc_enabled);
        assert!((prefs.l1_drr_threshold_db - DEFAULT_L1_DRR_THRESHOLD_DB).abs() < f32::EPSILON);
        assert!((prefs.l2a_cosine_threshold - DEFAULT_L2A_COSINE_THRESHOLD).abs() < f32::EPSILON);

        // Partial JSON with unknown future field remains readable.
        let partial = r#"{"requested_tier":"studio_ai","future_flag":true}"#;
        let prefs = VoiceAiPreferences::from_json_str(partial).expect("partial object parses");
        assert_eq!(prefs.requested_tier, VoiceEnhancementTier::StudioAi);
        assert!(prefs.agc_enabled);

        // Rejects insecure or userinfo-bearing mirrors.
        let mut bad = VoiceAiPreferences {
            mirror_urls: vec!["http://models.example.invalid/".to_string()],
            ..Default::default()
        };
        assert!(bad.validate().is_err());
        bad.mirror_urls =
            vec!["https://user:secret-tok@models.example.invalid/v1?token=XYZ".to_string()];
        let debug_str = format!("{bad:?}");
        assert!(!debug_str.contains("secret-tok"));
        assert!(!debug_str.contains("token=XYZ"));
        assert!(debug_str.contains("<redacted>"));
        assert!(bad.validate().is_err());

        // Atomic disk round-trip.
        let tmp_dir =
            std::env::temp_dir().join(format!("mumbo-voice-ai-prefs-test-{}", std::process::id()));
        let path = tmp_dir.join("voice_ai.json");
        let saved = VoiceAiPreferences {
            schema_version: 1,
            mirror_urls: vec!["https://models.example.invalid:8443/mumbo/v1/".to_string()],
            requested_tier: VoiceEnhancementTier::VoiceLockBvc,
            agc_enabled: false,
            l1_drr_threshold_db: 9.5,
            l2a_cosine_threshold: 0.81,
        };
        saved.save_to_path(&path).expect("save prefs");
        let loaded = VoiceAiPreferences::load_from_path(&path).expect("load prefs");
        assert_eq!(loaded, saved);
        let _ = fs::remove_dir_all(&tmp_dir);

        // Missing file returns defaults.
        let missing = tmp_dir.join("does-not-exist.json");
        assert_eq!(
            VoiceAiPreferences::load_from_path(&missing).unwrap(),
            VoiceAiPreferences::default()
        );
    }

    #[test]
    fn manifest_validator_accepts_canonical_sample_fixture() {
        let manifest = validate_manifest_json(SAMPLE_MANIFEST_JSON)
            .expect("canonical manifest.sample.json must validate");
        assert_eq!(manifest.schema_version, 1);
        assert_eq!(manifest.models.len(), 7);
        assert!(manifest
            .models
            .iter()
            .any(|m| m.id == MODEL_ID_RNNOISE_BUILTIN));
        assert!(manifest
            .models
            .iter()
            .any(|m| m.id == MODEL_ID_DFN3_STANDARD));
    }

    #[test]
    fn manifest_validator_rejects_all_protocol_invalid_cases() {
        let fixture: serde_json::Value =
            serde_json::from_str(INVALID_CASES_JSON).expect("parse invalid-cases.json");
        let cases = fixture["cases"].as_array().expect("cases array");
        assert_eq!(cases.len(), 12);

        for case in cases {
            let name = case["name"].as_str().unwrap();
            let raw = serde_json::to_string(&case["manifest"]).unwrap();
            let res = validate_manifest_json(&raw);
            assert!(
                res.is_err(),
                "invalid manifest fixture case '{name}' unexpectedly succeeded"
            );
            let err_text = format!("{}", res.unwrap_err());
            assert!(
                !err_text.contains("synthetic:placeholder"),
                "error leaked embedded userinfo in case '{name}': {err_text}"
            );
        }
    }

    #[test]
    fn manifest_validator_enforces_ports_duplicate_ids_and_size_bounds() {
        // Port validation boundaries: 1..=65535.
        assert!(is_valid_https_mirror_url(
            "https://models.example.invalid:1/"
        ));
        assert!(is_valid_https_mirror_url(
            "https://models.example.invalid:443/v1"
        ));
        assert!(is_valid_https_mirror_url(
            "https://models.example.invalid:65535/v1"
        ));
        assert!(!is_valid_https_mirror_url(
            "https://models.example.invalid:0/"
        ));
        assert!(!is_valid_https_mirror_url(
            "https://models.example.invalid:65536/"
        ));
        assert!(!is_valid_https_mirror_url(
            "https://models.example.invalid:99999/"
        ));
        assert!(!is_valid_https_mirror_url(
            "https://user:pass@models.example.invalid/"
        ));
        assert!(!is_valid_https_mirror_url("http://models.example.invalid/"));

        // Path traversal guards.
        assert!(is_valid_model_id("deepfilternet3.standard.48k"));
        assert!(!is_valid_model_id("../escape"));
        assert!(!is_valid_model_id("a\\b"));
        assert!(!is_valid_model_id("a/b"));
        assert!(!is_valid_model_id(".hidden"));
        assert!(!is_valid_model_id("UpperCase.v1"));

        // Duplicate model IDs must be rejected.
        let mut manifest = validate_manifest_json(SAMPLE_MANIFEST_JSON).unwrap();
        let dup = manifest.models[0].clone();
        manifest.models.push(dup);
        let err = validate_manifest(&manifest).unwrap_err();
        assert!(err.to_string().contains("duplicate model id"));

        // Oversized artifact (> 512 MiB) must be rejected.
        let mut oversized = validate_manifest_json(SAMPLE_MANIFEST_JSON).unwrap();
        oversized.models[0].size_bytes = MAX_MODEL_BYTES + 1;
        assert!(validate_manifest(&oversized).is_err());

        // Negative size_bytes rejected at JSON decode time.
        let neg_size = SAMPLE_MANIFEST_JSON.replace("87040", "-1");
        assert!(validate_manifest_json(&neg_size).is_err());
    }

    #[test]
    fn hi_res_and_music_hifi_auto_bypass_preserves_requested_tier() {
        let voice = resolve_effective_tier(
            VoiceEnhancementTier::VoiceIsolationProTse,
            AudioProfile::Voice,
            false,
            true,
        );
        assert!(!voice.bypassed);
        assert_eq!(
            voice.effective_tier,
            VoiceEnhancementTier::VoiceIsolationProTse
        );
        assert!(voice.effective_post_vad_agc);
        assert!(!voice.pre_vad_capture_agc);
        assert!(voice.effective_echo_cancellation);
        assert!(!voice.effective_webrtc_ns);

        let music = resolve_effective_tier(
            VoiceEnhancementTier::VoiceLockBvc,
            AudioProfile::MusicHiFi,
            false,
            true,
        );
        assert!(music.bypassed);
        assert_eq!(music.bypass_reason, BypassReason::MusicHiFiProfile);
        assert_eq!(music.requested_tier, VoiceEnhancementTier::VoiceLockBvc);
        assert_eq!(music.effective_tier, VoiceEnhancementTier::Off);
        assert!(!music.effective_post_vad_agc);
        assert!(!music.pre_vad_capture_agc);
        assert!(!music.effective_echo_cancellation);
        assert!(!music.effective_webrtc_ns);
        assert_eq!(music.noise_cancellation_mode, "none");

        let hi_res = resolve_effective_tier(
            VoiceEnhancementTier::StudioAi,
            AudioProfile::Voice,
            true,
            true,
        );
        assert!(hi_res.bypassed);
        assert_eq!(hi_res.bypass_reason, BypassReason::HiResAudioPreference);
        assert_eq!(hi_res.effective_tier, VoiceEnhancementTier::Off);

        let both = resolve_effective_tier(
            VoiceEnhancementTier::Standard,
            AudioProfile::MusicHiFi,
            true,
            true,
        );
        assert_eq!(both.bypass_reason, BypassReason::BothMusicAndHiRes);
    }

    #[test]
    fn rtf_watchdog_downgrades_after_sustained_overload_and_prevents_flapping() {
        let mut sm = RtfDegradationStateMachine::new(
            VoiceEnhancementTier::VoiceIsolationProTse,
            RtfWatchdogConfig {
                consecutive_hops_to_degrade: 5,
                recovery_cooldown_hops: 10,
                ..Default::default()
            },
        );

        // Single spikes below 5 consecutive hops do not downgrade.
        for _ in 0..4 {
            assert!(sm.observe_hop(6.0, 10.0).is_none());
        }
        // One healthy hop resets the consecutive counter.
        assert!(sm.observe_hop(2.0, 10.0).is_none());
        assert_eq!(sm.active_tier(), VoiceEnhancementTier::VoiceIsolationProTse);

        // 5 consecutive RTF > 0.5 hops downgrade L2b -> L2a with non-blocking alert.
        let mut transition = None;
        for _ in 0..5 {
            transition = sm.observe_hop(6.5, 10.0);
        }
        let t = transition.expect("downgrade transition");
        assert_eq!(t.from, VoiceEnhancementTier::VoiceIsolationProTse);
        assert_eq!(t.to, VoiceEnhancementTier::VoiceLockBvc);
        assert_eq!(t.reason, DegradationReason::RtfOverload);
        let alert = sm.alert().expect("non-blocking alert active");
        assert!(alert.active);
        assert_eq!(
            alert.requested_tier,
            VoiceEnhancementTier::VoiceIsolationProTse
        );
        assert_eq!(alert.active_tier, VoiceEnhancementTier::VoiceLockBvc);

        // Non-finite hop timings count as overload (fail safe).
        for _ in 0..5 {
            sm.observe_hop(f64::NAN, 10.0);
        }
        assert_eq!(sm.active_tier(), VoiceEnhancementTier::StudioAi);
        assert_eq!(sm.non_finite_hops(), 5);

        // Anti-flapping: fewer than cooldown hops cannot recover.
        for _ in 0..9 {
            sm.observe_hop(1.0, 10.0);
        }
        assert!(!sm.can_recover());
        assert!(sm.try_recover_step().is_none());

        // Reaching cooldown allows one controlled step up.
        sm.observe_hop(1.0, 10.0);
        assert!(sm.can_recover());
        let up = sm.try_recover_step().expect("single recovery step");
        assert_eq!(up.from, VoiceEnhancementTier::StudioAi);
        assert_eq!(up.to, VoiceEnhancementTier::VoiceLockBvc);

        // Explicit retry restores requested tier and clears banner.
        let retry = sm.retry_requested_tier().expect("retry restores requested");
        assert_eq!(retry.to, VoiceEnhancementTier::VoiceIsolationProTse);
        assert!(sm.alert().is_none());
    }

    #[test]
    fn voiceprint_enrollment_enforces_consent_bounds_and_redaction() {
        let mut machine = VoiceprintEnrollmentMachine::new();
        assert_eq!(machine.start(false), Err(VoiceAiError::ConsentRequired));

        machine.start(true).expect("start with consent");
        // Silence does not accumulate speech time.
        let st = machine
            .push_frame(EnrollmentFrameMetrics {
                duration_ms: 3_000,
                speech_detected: false,
                snr_db: 2.0,
                peak_abs: 0.1,
            })
            .unwrap();
        assert_eq!(st.captured_speech_ms, 0);
        assert_eq!(st.quality_rating, EnrollmentQuality::TooQuiet);

        // Less than 5 s cannot finalize.
        machine
            .push_frame(EnrollmentFrameMetrics {
                duration_ms: 4_000,
                speech_detected: true,
                snr_db: 18.0,
                peak_abs: 0.6,
            })
            .unwrap();
        assert!(matches!(
            machine.finalize(),
            Err(VoiceAiError::InsufficientEnrollmentSpeech {
                captured_ms: 4_000,
                required_ms: 5_000
            })
        ));

        // Restart, feed 6 s -> ready & finalize, then verify 10 s cap.
        machine.start(true).unwrap();
        let st = machine
            .push_frame(EnrollmentFrameMetrics {
                duration_ms: 6_000,
                speech_detected: true,
                snr_db: 20.0,
                peak_abs: 0.5,
            })
            .unwrap();
        assert_eq!(
            st.enrollment_state,
            VoiceprintEnrollmentState::ReadyToFinalize
        );
        let st = machine
            .push_frame(EnrollmentFrameMetrics {
                duration_ms: 8_000,
                speech_detected: true,
                snr_db: 20.0,
                peak_abs: 0.99,
            })
            .unwrap();
        assert_eq!(st.captured_speech_ms, MAX_ENROLLMENT_SPEECH_MS);
        assert_eq!(st.enrollment_state, VoiceprintEnrollmentState::CapReached);
        assert_eq!(st.quality_rating, EnrollmentQuality::Clipping);
        assert!(matches!(
            machine.push_frame(EnrollmentFrameMetrics {
                duration_ms: 500,
                speech_detected: true,
                snr_db: 20.0,
                peak_abs: 0.5,
            }),
            Err(VoiceAiError::EnrollmentCapReached)
        ));

        let enrolled = machine.finalize().expect("finalize succeeds at cap");
        assert!(enrolled.enrolled);
        assert_eq!(
            enrolled.enrollment_state,
            VoiceprintEnrollmentState::Enrolled
        );

        // Privacy redaction check on Debug & Display.
        let dbg = format!("{enrolled:?}");
        let disp = format!("{enrolled}");
        assert!(dbg.contains("<redacted>"));
        assert!(!dbg.contains("/home/"));
        assert!(!dbg.contains("token"));
        assert!(disp.contains("enrolled=true"));

        // Cancel during re-enrollment preserves existing enrollment.
        machine.start(true).unwrap();
        let after_cancel = machine.cancel();
        assert!(after_cancel.enrolled);
        assert_eq!(after_cancel.captured_speech_ms, 0);

        // Delete wipes everything deterministically.
        let cleared = machine.delete();
        assert!(!cleared.enrolled);
        assert_eq!(
            cleared.enrollment_state,
            VoiceprintEnrollmentState::NotEnrolled
        );
        assert_eq!(cleared.captured_speech_ms, 0);
    }

    #[test]
    fn mock_backend_covers_models_enrollment_degradation_and_telemetry() {
        let manifest = validate_manifest_json(SAMPLE_MANIFEST_JSON).unwrap();
        let mut backend = MockVoiceAiBackend::from_manifest(&manifest);

        // Builtin model starts installed and cannot be deleted.
        let builtin = backend.model_status(MODEL_ID_RNNOISE_BUILTIN).unwrap();
        assert_eq!(builtin.state, ModelInstallState::Installed);
        assert!(matches!(
            backend.delete_model(MODEL_ID_RNNOISE_BUILTIN),
            Err(VoiceAiError::BuiltinModelProtected(_))
        ));

        // Download -> cancel -> download -> complete -> delete lifecycle.
        let dl = backend
            .start_model_download(MODEL_ID_DFN3_STANDARD)
            .unwrap();
        assert_eq!(dl.state, ModelInstallState::Downloading);
        let cancelled = backend
            .cancel_model_download(MODEL_ID_DFN3_STANDARD)
            .unwrap();
        assert_eq!(cancelled.state, ModelInstallState::Cancelled);
        backend
            .start_model_download(MODEL_ID_DFN3_STANDARD)
            .unwrap();
        let installed = backend
            .complete_model_download(MODEL_ID_DFN3_STANDARD)
            .unwrap();
        assert_eq!(installed.state, ModelInstallState::Installed);
        assert_eq!(installed.bytes_downloaded, installed.size_bytes);
        let deleted = backend.delete_model(MODEL_ID_DFN3_STANDARD).unwrap();
        assert_eq!(deleted.state, ModelInstallState::NotInstalled);

        // Enroll voiceprint, activate L2b, then deleting voiceprint drops to StudioAi.
        backend.start_enrollment(true).unwrap();
        backend
            .push_enrollment_frame(EnrollmentFrameMetrics {
                duration_ms: 5_500,
                speech_detected: true,
                snr_db: 22.0,
                peak_abs: 0.4,
            })
            .unwrap();
        backend.finalize_enrollment().unwrap();
        backend
            .set_requested_tier(VoiceEnhancementTier::VoiceIsolationProTse)
            .unwrap();
        assert_eq!(
            backend.telemetry().active_tier,
            VoiceEnhancementTier::VoiceIsolationProTse
        );

        let cleared = backend.delete_voiceprint();
        assert!(!cleared.enrolled);
        let tel = backend.telemetry();
        assert!(!tel.voiceprint_enrolled);
        assert!(!tel.is_cloud_only);
        assert_eq!(tel.active_tier, VoiceEnhancementTier::StudioAi);
        assert!(tel.degradation_alert.is_some());

        // Hi-Res bypass overrides active tier cleanly in telemetry.
        backend.set_hi_res_bypass(AudioProfile::MusicHiFi, false);
        let bypassed = backend.telemetry();
        assert!(bypassed.bypassed_for_hi_res);
        assert_eq!(bypassed.active_tier, VoiceEnhancementTier::Off);

        // Leaving Hi-Res restores the active tier without losing fallback state.
        backend.set_hi_res_bypass(AudioProfile::Voice, false);
        let restored = backend.telemetry();
        assert!(!restored.bypassed_for_hi_res);
        assert_eq!(restored.active_tier, VoiceEnhancementTier::StudioAi);

        // Injecting 5 sustained RTF > 0.5 hops downgrades StudioAi -> Standard.
        for _ in 0..5 {
            backend.inject_rtf_hop(6.0, 10.0);
        }
        assert_eq!(
            backend.telemetry().active_tier,
            VoiceEnhancementTier::Standard
        );

        // Verify Debug redaction on manifest and backend never leaks URL tokens/paths.
        let mut leaky = manifest;
        leaky.default_mirror_urls[0] =
            "https://user:super-secret@models.example.invalid/private?tok=abc123".to_string();
        let manifest_dbg = format!("{leaky:?}");
        assert!(!manifest_dbg.contains("super-secret"));
        assert!(!manifest_dbg.contains("tok=abc123"));
        assert!(manifest_dbg.contains("<redacted>"));
        let backend_dbg = format!("{backend:?}");
        assert!(!backend_dbg.contains("/home/"));
        assert!(backend_dbg.contains("<redacted>"));
    }

    #[test]
    fn noise_suppression_status_and_optional_ffi_bridge_work_offline() {
        use std::ffi::{c_char, c_void, CString};
        use std::sync::atomic::{AtomicBool, AtomicUsize, Ordering};

        static LAST_ENABLED: AtomicBool = AtomicBool::new(false);
        static FREED_COUNT: AtomicUsize = AtomicUsize::new(0);
        static STATUS_CASE: AtomicUsize = AtomicUsize::new(0);

        unsafe extern "C" fn mock_set(handle: *mut c_void, enabled: bool) -> i32 {
            if handle.is_null() {
                return -1;
            }
            LAST_ENABLED.store(enabled, Ordering::SeqCst);
            0
        }

        unsafe extern "C" fn mock_status(handle: *mut c_void) -> *mut c_char {
            if handle.is_null() {
                return std::ptr::null_mut();
            }
            let json = match STATUS_CASE.load(Ordering::SeqCst) {
                0 => {
                    r#"{"active_backend":"rnnoise","bypass_reason":"none","rtf_ema":0.006,"frames_processed":42,"sample_rate_hz":48000}"#
                }
                1 => {
                    r#"{"active_backend":"webrtc","bypass_reason":"cpu_budget_exceeded","rtf_ema":0.7,"frames_processed":45,"sample_rate_hz":48000}"#
                }
                2 => {
                    r#"{"active_backend":"none","bypass_reason":"music_mode","rtf_ema":0.0,"frames_processed":45,"sample_rate_hz":48000}"#
                }
                _ => {
                    r#"{"active_backend":"webrtc","bypass_reason":"unsupported_format","rtf_ema":-1.0,"frames_processed":0,"sample_rate_hz":16000}"#
                }
            };
            CString::new(json).unwrap().into_raw()
        }

        unsafe extern "C" fn mock_free(ptr: *mut c_char) {
            if !ptr.is_null() {
                FREED_COUNT.fetch_add(1, Ordering::SeqCst);
                drop(CString::from_raw(ptr));
            }
        }

        let unavailable = NoiseSuppressionFfiBridge::unavailable();
        assert!(!unavailable.is_available());
        let dummy = std::ptr::dangling_mut::<c_void>();
        unsafe {
            assert!(!unavailable.set_enabled(dummy, true));
            assert_eq!(
                unavailable.query_status(dummy),
                NoiseSuppressionStatus::unavailable()
            );
        }

        let bridge = NoiseSuppressionFfiBridge::from_fn_ptrs(
            Some(mock_set),
            Some(mock_status),
            Some(mock_free),
        );
        assert!(bridge.is_available());
        unsafe {
            assert!(!bridge.set_enabled(std::ptr::null_mut(), true));
            assert!(bridge.set_enabled(dummy, true));
            assert!(LAST_ENABLED.load(Ordering::SeqCst));

            STATUS_CASE.store(0, Ordering::SeqCst);
            let active = bridge.query_status(dummy);
            assert!(active.is_rnnoise_active());
            assert_eq!(active.describe_for_ui(), "RNNoise Active");
            assert_eq!(active.frames_processed, 42);

            STATUS_CASE.store(1, Ordering::SeqCst);
            let cpu = bridge.query_status(dummy);
            assert!(!cpu.is_rnnoise_active());
            assert_eq!(cpu.describe_for_ui(), "WebRTC Fallback (CPU Budget)");

            STATUS_CASE.store(2, Ordering::SeqCst);
            let music = bridge.query_status(dummy);
            assert!(!music.is_rnnoise_active());
            assert_eq!(music.describe_for_ui(), "Bypassed (Hi-Res)");

            STATUS_CASE.store(3, Ordering::SeqCst);
            let fmt_fallback = bridge.query_status(dummy);
            assert!(!fmt_fallback.is_rnnoise_active());
            assert_eq!(fmt_fallback.rtf_ema, 0.0);
            assert_eq!(
                fmt_fallback.describe_for_ui(),
                "WebRTC Fallback (Non-48 kHz)"
            );
        }
        assert_eq!(FREED_COUNT.load(Ordering::SeqCst), 4);
        assert_eq!(
            NoiseSuppressionStatus::from_json_str("{bad-json"),
            NoiseSuppressionStatus::unavailable()
        );
    }
}
