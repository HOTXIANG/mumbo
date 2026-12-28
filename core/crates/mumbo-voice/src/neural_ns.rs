//! Feature-gated 48 kHz `DeepFilterNet3` neural noise suppression with
//! `RNNoise` and deterministic passthrough fallbacks (ADR 0006, Issue #432).
//!
//! Architecture & safety contract:
//! - Default builds (`default = []`) stay completely free of embedded model
//!   weights, C++ ONNX Runtime, HDF5, and heavy inference crates.
//! - Optional Cargo features:
//!   - `neural-ns`: isolates `DeepFilterNet3` (`libDF` + `tract`, dual-licensed
//!     `MIT OR Apache-2.0`, `default-features = false` inference-only when wired).
//!   - `neural-ns-rnnoise`: isolates lightweight `RNNoise` fallback
//!     (`nnnoiseless`, `BSD-3-Clause`) independently from `DeepFilterNet3`.
//! - Model verification & distribution happen strictly outside this module via
//!   `mumbo_core::model_registry`. This module performs zero network I/O and
//!   never reads or loads files inside [`NeuralNsEngine::process_frame`].
//! - Audio-path invariants: zero locks, zero heap allocations, zero panics,
//!   `NaN`/`±Inf`/subnormal sanitization, `[-1.0, 1.0]` clamping, upstream
//!   linear AEC preserved (`linear_aec_preserved`), and automatic hot-fallback
//!   when sustained `RTF > 0.5` is observed or signaled by [`RtfWatchdog`].
//! - Privacy baseline: voiceprint embeddings are local-only and never uploaded
//!   or logged; this module neither stores nor logs any speaker embeddings or
//!   biometric vectors, and redacted status exposes canonical model IDs only.

use std::fmt;
use std::path::PathBuf;
use std::time::{Duration, Instant};

use mumbo_core::model_registry::{
    is_valid_sha256_hex, ModelRegistry, ModelRegistryError, ModelRuntime, ModelState, ModelTier,
    REQUIRED_CHECKSUM_ALGORITHM,
};
use serde::{Deserialize, Serialize};

use crate::capture_pipeline::{
    CaptureDspStage, CaptureStageError, CaptureStageOutput, RtfWatchdog, RtfWatchdogConfig,
    VoiceEnhancementTier, WatchdogDecision, CAPTURE_FRAME_SAMPLES, CAPTURE_SAMPLE_RATE_HZ,
    DEFAULT_RTF_CONSECUTIVE_FRAMES, DEFAULT_RTF_THRESHOLD,
};

/// Canonical model ID for `DeepFilterNet3` Standard (~8 MB, 960-sample lookahead).
pub const DEEPFILTERNET3_STANDARD_MODEL_ID: &str = "deepfilternet3.standard.48k";
/// Canonical model ID for `DeepFilterNet3` Low-Latency (~35 MB, 480-sample lookahead).
pub const DEEPFILTERNET3_LOW_LATENCY_MODEL_ID: &str = "deepfilternet3.ll.48k";
/// Canonical model ID for built-in `RNNoise` fallback (0-sample lookahead).
pub const RNNOISE_BUILTIN_MODEL_ID: &str = "rnnoise.builtin.v1";

/// Minimum configurable noise attenuation limit in dB (0 dB = no suppression).
pub const MIN_ATTENUATION_LIMIT_DB: f32 = 0.0;
/// Maximum configurable noise attenuation limit in dB.
pub const MAX_ATTENUATION_LIMIT_DB: f32 = 100.0;
/// Default noise attenuation limit in dB.
pub const DEFAULT_ATTENUATION_LIMIT_DB: f32 = 30.0;

/// Minimum configurable `DeepFilterNet3` post-filter beta.
pub const MIN_POST_FILTER_BETA: f32 = 0.0;
/// Maximum configurable `DeepFilterNet3` post-filter beta.
pub const MAX_POST_FILTER_BETA: f32 = 1.0;
/// Default `DeepFilterNet3` post-filter beta.
pub const DEFAULT_POST_FILTER_BETA: f32 = 0.02;

/// Subnormal flushing threshold matching `capture_pipeline.rs`.
const DENORMAL_THRESHOLD: f32 = 1.0e-20;

/// Finite bounds returned by [`compute_snr_db`] for degenerate power ratios.
const SNR_CEILING_DB: f32 = 120.0;
const SNR_FLOOR_DB: f32 = -120.0;

/// Canonical `DeepFilterNet3` model variants from `protocol/voice-models.schema.json`.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Default, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum DeepFilterNet3Variant {
    /// ~8 MB standard model (`deepfilternet3.standard.48k`, 960-sample lookahead).
    #[default]
    Standard,
    /// ~35 MB low-latency model (`deepfilternet3.ll.48k`, 480-sample lookahead).
    LowLatency,
}

impl DeepFilterNet3Variant {
    /// Returns the canonical `mumbo_core::model_registry` model identifier.
    pub const fn model_id(self) -> &'static str {
        match self {
            Self::Standard => DEEPFILTERNET3_STANDARD_MODEL_ID,
            Self::LowLatency => DEEPFILTERNET3_LOW_LATENCY_MODEL_ID,
        }
    }

    /// Returns the expected [`ModelTier`] in `protocol/voice-models.schema.json`.
    pub const fn expected_tier(self) -> ModelTier {
        match self {
            Self::Standard => ModelTier::Standard,
            Self::LowLatency => ModelTier::LowLatency,
        }
    }

    /// Returns the expected 48 kHz algorithmic hop size in samples (10 ms).
    pub const fn hop_samples(self) -> usize {
        CAPTURE_FRAME_SAMPLES
    }

    /// Returns the expected 48 kHz algorithmic lookahead in samples.
    pub const fn lookahead_samples(self) -> usize {
        match self {
            Self::Standard => 960,
            Self::LowLatency => 480,
        }
    }

    /// Returns total algorithmic framing latency (`hop + lookahead`) in samples.
    pub const fn algorithmic_latency_samples(self) -> usize {
        self.hop_samples() + self.lookahead_samples()
    }

    /// Returns total algorithmic framing latency in milliseconds at 48 kHz.
    pub fn algorithmic_latency_ms(self) -> f32 {
        (self.algorithmic_latency_samples() as f32) * 1000.0 / (CAPTURE_SAMPLE_RATE_HZ as f32)
    }

    /// Returns the wire identifier string.
    pub const fn as_str(self) -> &'static str {
        match self {
            Self::Standard => "standard",
            Self::LowLatency => "low_latency",
        }
    }

    /// Parses a wire variant identifier.
    pub fn parse(raw: &str) -> Option<Self> {
        match raw.trim() {
            "standard" => Some(Self::Standard),
            "low_latency" | "ll" => Some(Self::LowLatency),
            _ => None,
        }
    }
}

/// Fallback selection policy controlling how [`NeuralNsEngine`] degrades.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Default, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum NeuralNsFallbackPolicy {
    /// Prefer `DeepFilterNet3`, fall back to `RNNoise`, then clean passthrough.
    #[default]
    Auto,
    /// Skip `DeepFilterNet3` and prefer `RNNoise`, then clean passthrough.
    PreferRnnoise,
    /// Always use clean sanitized passthrough.
    PassthroughOnly,
}

/// Machine-readable reason describing why a primary neural NS engine is not active.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Default, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum NeuralNsFallbackReason {
    /// Primary requested neural backend is active with no degradation.
    #[default]
    None,
    /// Optional `neural-ns` Cargo feature was not enabled at compile time.
    FeatureDisabled,
    /// Requested model artifact is not installed in `mumbo_core::model_registry`.
    ModelNotInstalled,
    /// Model entry is present but not in a verified `Installed` state.
    ModelUnverified,
    /// On-disk model failed SHA-256 verification, byte-size check, or symlink check.
    ModelIntegrityFailed,
    /// Manifest entry metadata violates 48 kHz / 480-hop / tier / runtime contract.
    ModelMetadataMismatch,
    /// Verified artifact failed during off-thread backend initialization.
    ModelLoadFailed,
    /// Sustained `RTF > 0.5` triggered automatic hot-fallback.
    RtfBudgetExceeded,
    /// Active backend returned a runtime error during `process_hop`.
    RuntimeError,
    /// Fallback policy explicitly skipped `DeepFilterNet3`.
    PolicyOverride,
    /// Upstream pipeline tier requested `Fallback` / `standard`.
    TierRequestedFallback,
    /// Upstream pipeline tier requested `Off`.
    TierRequestedOff,
}

impl NeuralNsFallbackReason {
    /// Returns the canonical redacted identifier string.
    pub const fn as_str(self) -> &'static str {
        match self {
            Self::None => "none",
            Self::FeatureDisabled => "feature_disabled",
            Self::ModelNotInstalled => "model_not_installed",
            Self::ModelUnverified => "model_unverified",
            Self::ModelIntegrityFailed => "model_integrity_failed",
            Self::ModelMetadataMismatch => "model_metadata_mismatch",
            Self::ModelLoadFailed => "model_load_failed",
            Self::RtfBudgetExceeded => "rtf_budget_exceeded",
            Self::RuntimeError => "runtime_error",
            Self::PolicyOverride => "policy_override",
            Self::TierRequestedFallback => "tier_requested_fallback",
            Self::TierRequestedOff => "tier_requested_off",
        }
    }
}

/// Identifies which noise-suppression backend is currently executing.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Default, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum NeuralNsActiveBackend {
    DeepFilterNet3(DeepFilterNet3Variant),
    Rnnoise,
    #[default]
    Passthrough,
}

impl NeuralNsActiveBackend {
    /// Returns `true` when full 48 kHz `DeepFilterNet3` inference is active.
    pub const fn is_deep_filter_net(self) -> bool {
        matches!(self, Self::DeepFilterNet3(_))
    }

    /// Returns the corresponding [`VoiceEnhancementTier`] for telemetry reporting.
    pub const fn effective_tier(self) -> VoiceEnhancementTier {
        match self {
            Self::DeepFilterNet3(_) => VoiceEnhancementTier::StudioAi,
            Self::Rnnoise => VoiceEnhancementTier::Fallback,
            Self::Passthrough => VoiceEnhancementTier::Off,
        }
    }
}

/// Configuration for [`NeuralNsEngine`].
#[derive(Debug, Clone, Copy, PartialEq, Serialize, Deserialize)]
pub struct NeuralNsConfig {
    /// Preferred `DeepFilterNet3` variant (`Standard` or `LowLatency`).
    pub variant: DeepFilterNet3Variant,
    /// Maximum noise attenuation in dB (clamped to `[0.0, 100.0]`).
    pub attenuation_limit_db: f32,
    /// Optional post-filter strength (clamped to `[0.0, 1.0]`).
    pub post_filter_beta: f32,
    /// Fallback policy controlling degradation routing.
    pub fallback_policy: NeuralNsFallbackPolicy,
    /// Re-verify full SHA-256 digest on disk before loading on the control path.
    pub verify_sha256_on_load: bool,
    /// Real-Time Factor threshold triggering automatic downgrade (default `0.5`).
    pub rtf_degrade_threshold: f32,
    /// Consecutive over-budget frames required before downgrading (default `5`).
    pub rtf_consecutive_frames: u32,
    /// Expected pipeline sample rate in Hz (default `48_000`).
    pub sample_rate_hz: u32,
    /// Expected processing hop size in samples (default `480`).
    pub hop_samples: usize,
}

impl Default for NeuralNsConfig {
    fn default() -> Self {
        Self {
            variant: DeepFilterNet3Variant::Standard,
            attenuation_limit_db: DEFAULT_ATTENUATION_LIMIT_DB,
            post_filter_beta: DEFAULT_POST_FILTER_BETA,
            fallback_policy: NeuralNsFallbackPolicy::Auto,
            verify_sha256_on_load: true,
            rtf_degrade_threshold: DEFAULT_RTF_THRESHOLD,
            rtf_consecutive_frames: DEFAULT_RTF_CONSECUTIVE_FRAMES,
            sample_rate_hz: CAPTURE_SAMPLE_RATE_HZ,
            hop_samples: CAPTURE_FRAME_SAMPLES,
        }
    }
}

impl NeuralNsConfig {
    /// Returns a sanitized copy with all floating-point and framing parameters
    /// clamped to finite, contract-safe bounds.
    pub fn sanitized(&self) -> Self {
        let attenuation_limit_db = if self.attenuation_limit_db.is_finite() {
            self.attenuation_limit_db
                .clamp(MIN_ATTENUATION_LIMIT_DB, MAX_ATTENUATION_LIMIT_DB)
        } else {
            DEFAULT_ATTENUATION_LIMIT_DB
        };
        let post_filter_beta = if self.post_filter_beta.is_finite() {
            self.post_filter_beta
                .clamp(MIN_POST_FILTER_BETA, MAX_POST_FILTER_BETA)
        } else {
            DEFAULT_POST_FILTER_BETA
        };
        let rtf_degrade_threshold =
            if self.rtf_degrade_threshold.is_finite() && self.rtf_degrade_threshold > 0.0 {
                self.rtf_degrade_threshold
            } else {
                DEFAULT_RTF_THRESHOLD
            };
        let rtf_consecutive_frames = self.rtf_consecutive_frames.max(1);
        let sample_rate_hz = if self.sample_rate_hz == 0 {
            CAPTURE_SAMPLE_RATE_HZ
        } else {
            self.sample_rate_hz
        };
        let hop_samples = if self.hop_samples == 0 {
            CAPTURE_FRAME_SAMPLES
        } else {
            self.hop_samples
        };

        Self {
            variant: self.variant,
            attenuation_limit_db,
            post_filter_beta,
            fallback_policy: self.fallback_policy,
            verify_sha256_on_load: self.verify_sha256_on_load,
            rtf_degrade_threshold,
            rtf_consecutive_frames,
            sample_rate_hz,
            hop_samples,
        }
    }

    fn watchdog_config(&self) -> RtfWatchdogConfig {
        let frame_duration_us =
            ((self.hop_samples as u64) * 1_000_000) / (self.sample_rate_hz as u64).max(1);
        RtfWatchdogConfig {
            frame_duration_us: frame_duration_us.max(1),
            rtf_threshold: self.rtf_degrade_threshold,
            consecutive_frames_to_degrade: self.rtf_consecutive_frames,
            ..RtfWatchdogConfig::default()
        }
    }
}

/// Strictly redacted error type for control-path neural NS validation and loading.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum NeuralNsError {
    FeatureDisabled,
    ModelNotInstalled,
    ModelUnverified(&'static str),
    ModelIntegrityFailed(&'static str),
    ModelMetadataMismatch(&'static str),
    BackendLoadFailed(&'static str),
}

impl NeuralNsError {
    /// Maps this error onto the canonical [`NeuralNsFallbackReason`].
    pub const fn fallback_reason(&self) -> NeuralNsFallbackReason {
        match self {
            Self::FeatureDisabled => NeuralNsFallbackReason::FeatureDisabled,
            Self::ModelNotInstalled => NeuralNsFallbackReason::ModelNotInstalled,
            Self::ModelUnverified(_) => NeuralNsFallbackReason::ModelUnverified,
            Self::ModelIntegrityFailed(_) => NeuralNsFallbackReason::ModelIntegrityFailed,
            Self::ModelMetadataMismatch(_) => NeuralNsFallbackReason::ModelMetadataMismatch,
            Self::BackendLoadFailed(_) => NeuralNsFallbackReason::ModelLoadFailed,
        }
    }
}

impl fmt::Display for NeuralNsError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            Self::FeatureDisabled => f.write_str("neural-ns Cargo feature is not enabled"),
            Self::ModelNotInstalled => f.write_str("requested DeepFilterNet3 model is missing"),
            Self::ModelUnverified(reason) => write!(f, "model is not verified: {reason}"),
            Self::ModelIntegrityFailed(reason) => {
                write!(f, "model integrity check failed: {reason}")
            }
            Self::ModelMetadataMismatch(reason) => {
                write!(f, "model metadata mismatch: {reason}")
            }
            Self::BackendLoadFailed(reason) => {
                write!(f, "neural NS backend initialization failed: {reason}")
            }
        }
    }
}

impl std::error::Error for NeuralNsError {}

/// Verified read-only local artifact descriptor returned by
/// [`validate_deepfilternet3_artifact`].
///
/// Only constructed on the control/setup path after validating manifest metadata,
/// `ModelState::Installed`, non-symlink regular file status, exact byte size, and
/// (when enabled) full SHA-256 digest verification via `mumbo_core::model_registry`.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ValidatedModelArtifact {
    pub model_id: String,
    pub variant: DeepFilterNet3Variant,
    pub path: PathBuf,
    pub sha256: String,
    pub size_bytes: u64,
    pub sample_rate_hz: u32,
    pub hop_samples: usize,
    pub lookahead_samples: usize,
}

/// Validates a `DeepFilterNet3` artifact strictly on the control/setup path using
/// `mumbo_core::model_registry` (zero network I/O).
pub fn validate_deepfilternet3_artifact(
    registry: &ModelRegistry,
    variant: DeepFilterNet3Variant,
    verify_sha256: bool,
) -> Result<ValidatedModelArtifact, NeuralNsError> {
    let model_id = variant.model_id();
    let entry = registry
        .get_entry(model_id)
        .ok_or(NeuralNsError::ModelNotInstalled)?;

    if entry.checksum_algorithm != REQUIRED_CHECKSUM_ALGORITHM
        || !is_valid_sha256_hex(&entry.sha256)
    {
        return Err(NeuralNsError::ModelMetadataMismatch(
            "invalid checksum algorithm or digest format",
        ));
    }
    if entry.sample_rate_hz != CAPTURE_SAMPLE_RATE_HZ {
        return Err(NeuralNsError::ModelMetadataMismatch(
            "sample_rate_hz must be 48000",
        ));
    }
    if entry.hop_samples as usize != CAPTURE_FRAME_SAMPLES {
        return Err(NeuralNsError::ModelMetadataMismatch(
            "hop_samples must be 480",
        ));
    }
    if entry.lookahead_samples as usize != variant.lookahead_samples() {
        return Err(NeuralNsError::ModelMetadataMismatch(
            "lookahead_samples does not match DeepFilterNet3 variant",
        ));
    }
    if entry.tier != variant.expected_tier() {
        return Err(NeuralNsError::ModelMetadataMismatch(
            "manifest tier does not match DeepFilterNet3 variant",
        ));
    }
    if entry.runtime != ModelRuntime::Tract {
        return Err(NeuralNsError::ModelMetadataMismatch(
            "DeepFilterNet3 runtime must be 'tract'",
        ));
    }
    if !entry.capabilities.local_only || entry.capabilities.requires_voiceprint {
        return Err(NeuralNsError::ModelMetadataMismatch(
            "DeepFilterNet3 entry must be local_only and must not require voiceprints",
        ));
    }

    let status = registry
        .get_status(model_id)
        .map_err(map_registry_error_to_ns_error)?;
    if status.state != ModelState::Installed {
        return Err(match status.state {
            ModelState::NotInstalled => NeuralNsError::ModelNotInstalled,
            ModelState::Failed => NeuralNsError::ModelIntegrityFailed("model status is failed"),
            _ => NeuralNsError::ModelUnverified("model state is not installed"),
        });
    }
    if status.sha256 != entry.sha256 || status.installed_bytes != entry.size_bytes {
        return Err(NeuralNsError::ModelIntegrityFailed(
            "installed record does not match manifest digest or size",
        ));
    }

    let path = registry
        .resolved_model_path_readonly(model_id, verify_sha256)
        .map_err(map_registry_error_to_ns_error)?;

    Ok(ValidatedModelArtifact {
        model_id: entry.id.clone(),
        variant,
        path,
        sha256: entry.sha256.clone(),
        size_bytes: entry.size_bytes,
        sample_rate_hz: entry.sample_rate_hz,
        hop_samples: entry.hop_samples as usize,
        lookahead_samples: entry.lookahead_samples as usize,
    })
}

fn map_registry_error_to_ns_error(err: ModelRegistryError) -> NeuralNsError {
    match err {
        ModelRegistryError::NotFound => NeuralNsError::ModelNotInstalled,
        ModelRegistryError::ChecksumMismatch => {
            NeuralNsError::ModelIntegrityFailed("SHA-256 checksum mismatch")
        }
        ModelRegistryError::SizeMismatch => {
            NeuralNsError::ModelIntegrityFailed("file byte size mismatch")
        }
        ModelRegistryError::PathTraversal => {
            NeuralNsError::ModelIntegrityFailed("unsafe path or symlink rejected")
        }
        ModelRegistryError::InvalidManifest(_) => {
            NeuralNsError::ModelMetadataMismatch("invalid manifest entry")
        }
        _ => NeuralNsError::ModelUnverified("registry lookup rejected artifact"),
    }
}

/// Redacted runtime status snapshot for UI, diagnostics, or MCP telemetry.
///
/// Contains no filesystem paths, credentials, raw audio, or biometric data.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct NeuralNsStatus {
    pub active_backend: NeuralNsActiveBackend,
    pub requested_variant: DeepFilterNet3Variant,
    pub effective_tier: VoiceEnhancementTier,
    pub fallback_reason: NeuralNsFallbackReason,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub model_id: Option<String>,
    pub sample_rate_hz: u32,
    pub hop_samples: usize,
    pub lookahead_samples: usize,
    pub algorithmic_latency_samples: usize,
    pub linear_aec_preserved: bool,
    pub last_rtf: f32,
    pub rtf_ema: f32,
    pub degrade_count: u64,
    pub sanitized_sample_count: u64,
    pub frames_processed: u64,
}

impl NeuralNsStatus {
    /// Returns `true` when primary `DeepFilterNet3` processing is currently active.
    pub const fn is_neural_active(&self) -> bool {
        self.active_backend.is_deep_filter_net()
    }
}

/// Zero-allocation, lock-free per-hop backend trait implemented by neural NS
/// engines and fallbacks.
///
/// Implementations **MUST NOT** allocate, lock, log, or perform file/network I/O
/// inside [`Self::process_hop`].
pub trait NeuralNsBackend: Send {
    /// Returns the backend classification.
    fn kind(&self) -> NeuralNsActiveBackend;

    /// Returns a static human-readable name for diagnostics.
    fn name(&self) -> &'static str;

    /// Expected sample rate in Hz (default `48_000`).
    fn sample_rate_hz(&self) -> u32 {
        CAPTURE_SAMPLE_RATE_HZ
    }

    /// Processing hop size in samples (default `480` = 10 ms at 48 kHz).
    fn hop_samples(&self) -> usize {
        CAPTURE_FRAME_SAMPLES
    }

    /// Algorithmic lookahead in samples (0 = strictly causal).
    fn lookahead_samples(&self) -> usize {
        0
    }

    /// Total algorithmic latency (`hop + lookahead`) in samples.
    fn algorithmic_latency_samples(&self) -> usize {
        self.hop_samples() + self.lookahead_samples()
    }

    /// Applies sanitized configuration updates between blocks.
    fn apply_config(&mut self, _config: &NeuralNsConfig) {}

    /// Processes a single mono PCM hop normalized to `[-1.0, 1.0]` in-place.
    ///
    /// Returns estimated target-speech probability `p_target` in `[0.0, 1.0]`.
    fn process_hop(&mut self, frame: &mut [f32]) -> Result<f32, CaptureStageError>;

    /// Resets internal recurrent/filter state cleanly.
    fn reset(&mut self) {}
}

/// Always-available deterministic passthrough fallback backend.
///
/// Guarantees zero allocations, finite outputs, subnormal flushing, and
/// `[-1.0, 1.0]` clamping even when all optional neural features are disabled.
#[derive(Debug, Clone, Copy, Default)]
pub struct PassthroughFallbackBackend {
    sanitized_samples: u64,
}

impl PassthroughFallbackBackend {
    pub const fn new() -> Self {
        Self {
            sanitized_samples: 0,
        }
    }

    pub const fn sanitized_samples(&self) -> u64 {
        self.sanitized_samples
    }
}

impl NeuralNsBackend for PassthroughFallbackBackend {
    fn kind(&self) -> NeuralNsActiveBackend {
        NeuralNsActiveBackend::Passthrough
    }

    fn name(&self) -> &'static str {
        "passthrough"
    }

    fn process_hop(&mut self, frame: &mut [f32]) -> Result<f32, CaptureStageError> {
        self.sanitized_samples = self
            .sanitized_samples
            .saturating_add(sanitize_audio_frame(frame));
        Ok(1.0)
    }

    fn reset(&mut self) {
        self.sanitized_samples = 0;
    }
}

/// `RNNoise` backend (`neural-ns-rnnoise`) running the pure-Rust `nnnoiseless`
/// port (`BSD-3-Clause`) with its built-in model.
///
/// Output lags the input by one hop (10 ms at 48 kHz), the overlap-add window
/// `RNNoise` uses. All buffers and the model are allocated in [`Self::new`].
#[cfg(feature = "neural-ns-rnnoise")]
pub struct RnnoiseFallbackBackend {
    state: Box<nnnoiseless::DenoiseState<'static>>,
    /// Previous input hop, aligned with the output `state` is about to produce.
    dry: [f32; CAPTURE_FRAME_SAMPLES],
    /// Share of the dry signal kept in the output to honor `attenuation_limit_db`.
    dry_mix: f32,
}

#[cfg(feature = "neural-ns-rnnoise")]
impl Default for RnnoiseFallbackBackend {
    fn default() -> Self {
        Self::new()
    }
}

#[cfg(feature = "neural-ns-rnnoise")]
impl RnnoiseFallbackBackend {
    /// `nnnoiseless` works on samples in the 16-bit PCM range.
    const PCM_SCALE: f32 = 32_768.0;

    /// Creates a new 48 kHz / 480-sample `RNNoise` backend.
    pub fn new() -> Self {
        Self {
            state: nnnoiseless::DenoiseState::new(),
            dry: [0.0; CAPTURE_FRAME_SAMPLES],
            dry_mix: attenuation_floor(DEFAULT_ATTENUATION_LIMIT_DB),
        }
    }

    /// Returns the canonical `mumbo_core::model_registry` model identifier.
    pub const fn model_id() -> &'static str {
        RNNOISE_BUILTIN_MODEL_ID
    }
}

#[cfg(feature = "neural-ns-rnnoise")]
fn attenuation_floor(limit_db: f32) -> f32 {
    10.0_f32.powf(-limit_db / 20.0)
}

#[cfg(feature = "neural-ns-rnnoise")]
impl NeuralNsBackend for RnnoiseFallbackBackend {
    fn kind(&self) -> NeuralNsActiveBackend {
        NeuralNsActiveBackend::Rnnoise
    }

    fn name(&self) -> &'static str {
        "rnnoise"
    }

    fn apply_config(&mut self, config: &NeuralNsConfig) {
        self.dry_mix = attenuation_floor(config.sanitized().attenuation_limit_db);
    }

    fn process_hop(&mut self, frame: &mut [f32]) -> Result<f32, CaptureStageError> {
        // Errors carry no message because this runs on the audio thread and
        // must not allocate.
        const FAILED: CaptureStageError = CaptureStageError {
            message: String::new(),
        };
        if frame.len() != CAPTURE_FRAME_SAMPLES {
            return Err(FAILED);
        }
        sanitize_audio_frame(frame);

        let mut input = [0.0_f32; CAPTURE_FRAME_SAMPLES];
        for (scaled, sample) in input.iter_mut().zip(frame.iter()) {
            *scaled = sample * Self::PCM_SCALE;
        }
        let mut wet = [0.0_f32; CAPTURE_FRAME_SAMPLES];
        let speech_probability = self.state.process_frame(&mut wet, &input);
        if !speech_probability.is_finite() || wet.iter().any(|s| !s.is_finite()) {
            return Err(FAILED);
        }

        for ((sample, dry), wet) in frame.iter_mut().zip(&mut self.dry).zip(&wet) {
            let delayed = std::mem::replace(dry, *sample);
            let wet = wet / Self::PCM_SCALE;
            *sample = wet + self.dry_mix * (delayed - wet);
        }
        Ok(speech_probability.clamp(0.0, 1.0))
    }

    fn reset(&mut self) {
        self.state = nnnoiseless::DenoiseState::new();
        self.dry = [0.0; CAPTURE_FRAME_SAMPLES];
    }
}

fn default_rnnoise_backend() -> Option<Box<dyn NeuralNsBackend>> {
    #[cfg(feature = "neural-ns-rnnoise")]
    {
        Some(Box::new(RnnoiseFallbackBackend::new()))
    }
    #[cfg(not(feature = "neural-ns-rnnoise"))]
    {
        None
    }
}

/// Feature-gated `DeepFilterNet3` control-path availability check.
#[cfg(feature = "neural-ns")]
pub const NEURAL_NS_FEATURE_ENABLED: bool = true;
/// Feature-gated `DeepFilterNet3` control-path availability check.
#[cfg(not(feature = "neural-ns"))]
pub const NEURAL_NS_FEATURE_ENABLED: bool = false;

/// Orchestrates `DeepFilterNet3` validation, fallback routing (`RNNoise` ->
/// passthrough), runtime `RTF > 0.5` hot-degradation, and sample sanitization,
/// implementing [`CaptureDspStage`] for `capture_pipeline.rs`.
pub struct NeuralNsEngine {
    config: NeuralNsConfig,
    primary: Option<Box<dyn NeuralNsBackend>>,
    rnnoise: Option<Box<dyn NeuralNsBackend>>,
    rnnoise_disabled: bool,
    passthrough: PassthroughFallbackBackend,
    active_backend: NeuralNsActiveBackend,
    effective_tier: VoiceEnhancementTier,
    fallback_reason: NeuralNsFallbackReason,
    primary_model_id: Option<String>,
    watchdog: RtfWatchdog,
    linear_aec_preserved: bool,
    sanitized_sample_count: u64,
    frames_processed: u64,
}

impl NeuralNsEngine {
    /// Creates a new engine using the compile-time available fallback backend
    /// (`RnnoiseFallbackBackend` when `neural-ns-rnnoise` is enabled, otherwise
    /// [`PassthroughFallbackBackend`]).
    ///
    /// Performs zero disk or network I/O.
    pub fn new(config: NeuralNsConfig) -> Self {
        let cfg = config.sanitized();
        let rnnoise = default_rnnoise_backend();
        let (active_backend, effective_tier, fallback_reason) =
            resolve_initial_fallback_state(&cfg, rnnoise.is_some());
        let watchdog = RtfWatchdog::new(VoiceEnhancementTier::StudioAi, cfg.watchdog_config());

        let mut engine = Self {
            config: cfg,
            primary: None,
            rnnoise,
            rnnoise_disabled: false,
            passthrough: PassthroughFallbackBackend::new(),
            active_backend,
            effective_tier,
            fallback_reason,
            primary_model_id: None,
            watchdog,
            linear_aec_preserved: true,
            sanitized_sample_count: 0,
            frames_processed: 0,
        };
        if let Some(rn) = engine.rnnoise.as_mut() {
            rn.apply_config(&engine.config);
        }
        engine
    }

    /// Creates an engine and validates/loads `DeepFilterNet3` from `registry`
    /// strictly on the control path (zero network I/O).
    ///
    /// If validation or loading fails, `loader` is either skipped (on validation
    /// failure) or its error is recorded, and the engine gracefully falls back to
    /// `RNNoise` (if available) or passthrough with an explicit
    /// [`NeuralNsFallbackReason`].
    pub fn from_registry<F>(registry: &ModelRegistry, config: NeuralNsConfig, loader: F) -> Self
    where
        F: FnOnce(
            &ValidatedModelArtifact,
            &NeuralNsConfig,
        ) -> Result<Box<dyn NeuralNsBackend>, NeuralNsError>,
    {
        let mut engine = Self::new(config);
        let _ = engine.load_primary_from_registry(registry, loader);
        engine
    }

    /// Returns the backend that processed the most recent frame, without the
    /// allocations of [`Self::status`].
    pub fn active_backend(&self) -> NeuralNsActiveBackend {
        self.active_backend
    }

    /// Returns the sanitized engine configuration.
    pub fn config(&self) -> NeuralNsConfig {
        self.config
    }

    /// Updates config parameters between audio blocks (sanitized and clamped).
    pub fn apply_config(&mut self, config: NeuralNsConfig) {
        self.config = config.sanitized();
        self.watchdog = RtfWatchdog::new(
            VoiceEnhancementTier::StudioAi,
            self.config.watchdog_config(),
        );
        if let Some(primary) = self.primary.as_mut() {
            primary.apply_config(&self.config);
        }
        if let Some(rnnoise) = self.rnnoise.as_mut() {
            rnnoise.apply_config(&self.config);
        }
        match self.config.fallback_policy {
            NeuralNsFallbackPolicy::PassthroughOnly => {
                self.switch_to_passthrough(NeuralNsFallbackReason::PolicyOverride);
            }
            NeuralNsFallbackPolicy::PreferRnnoise => {
                self.switch_to_fallback(NeuralNsFallbackReason::PolicyOverride);
            }
            NeuralNsFallbackPolicy::Auto => {
                if self.fallback_reason == NeuralNsFallbackReason::PolicyOverride {
                    if self.primary.is_some() {
                        if let Some(primary) = self.primary.as_mut() {
                            primary.reset();
                        }
                        if let Some(kind) = self.primary.as_ref().map(|p| p.kind()) {
                            self.active_backend = kind;
                            self.effective_tier = kind.effective_tier();
                            self.fallback_reason = NeuralNsFallbackReason::None;
                        }
                    } else if !self.rnnoise_disabled && self.rnnoise.is_some() {
                        self.active_backend = NeuralNsActiveBackend::Rnnoise;
                        self.effective_tier = VoiceEnhancementTier::Fallback;
                        self.fallback_reason = if NEURAL_NS_FEATURE_ENABLED {
                            NeuralNsFallbackReason::ModelNotInstalled
                        } else {
                            NeuralNsFallbackReason::FeatureDisabled
                        };
                    } else {
                        self.active_backend = NeuralNsActiveBackend::Passthrough;
                        self.effective_tier = VoiceEnhancementTier::Off;
                        self.fallback_reason = if NEURAL_NS_FEATURE_ENABLED {
                            NeuralNsFallbackReason::ModelNotInstalled
                        } else {
                            NeuralNsFallbackReason::FeatureDisabled
                        };
                    }
                }
            }
        }
    }

    /// Installs or replaces the lightweight `RNNoise` fallback backend on the
    /// control path (useful for dependency injection and deterministic tests).
    pub fn set_rnnoise_backend(&mut self, mut backend: Box<dyn NeuralNsBackend>) {
        backend.apply_config(&self.config);
        self.rnnoise = Some(backend);
        self.rnnoise_disabled = false;
        if self.active_backend == NeuralNsActiveBackend::Passthrough
            && self.config.fallback_policy != NeuralNsFallbackPolicy::PassthroughOnly
        {
            self.active_backend = NeuralNsActiveBackend::Rnnoise;
            self.effective_tier = VoiceEnhancementTier::Fallback;
        }
    }

    /// Installs a pre-initialized primary `DeepFilterNet3` backend on the control
    /// path (never call inside an OS real-time audio callback).
    pub fn install_primary_backend(
        &mut self,
        mut backend: Box<dyn NeuralNsBackend>,
        model_id: Option<String>,
    ) {
        if self.config.fallback_policy != NeuralNsFallbackPolicy::Auto {
            self.primary = None;
            self.primary_model_id = None;
            self.switch_to_fallback(NeuralNsFallbackReason::PolicyOverride);
            return;
        }
        backend.apply_config(&self.config);
        let kind = backend.kind();
        self.primary = Some(backend);
        self.primary_model_id = model_id;
        self.active_backend = kind;
        self.effective_tier = kind.effective_tier();
        self.fallback_reason = NeuralNsFallbackReason::None;
        self.watchdog.retry_requested_tier();
    }

    /// Validates `config.variant` against `registry` and swaps in the loaded
    /// primary backend on the control path.
    ///
    /// Rejects missing, unverified, corrupted, or metadata-mismatched models
    /// without invoking `loader`, falling back cleanly to `RNNoise` or passthrough.
    pub fn load_primary_from_registry<F>(
        &mut self,
        registry: &ModelRegistry,
        loader: F,
    ) -> Result<(), NeuralNsError>
    where
        F: FnOnce(
            &ValidatedModelArtifact,
            &NeuralNsConfig,
        ) -> Result<Box<dyn NeuralNsBackend>, NeuralNsError>,
    {
        if self.config.fallback_policy != NeuralNsFallbackPolicy::Auto {
            self.primary = None;
            self.primary_model_id = None;
            self.switch_to_fallback(NeuralNsFallbackReason::PolicyOverride);
            return Ok(());
        }

        let artifact = match validate_deepfilternet3_artifact(
            registry,
            self.config.variant,
            self.config.verify_sha256_on_load,
        ) {
            Ok(artifact) => artifact,
            Err(err) => {
                self.primary = None;
                self.primary_model_id = None;
                self.switch_to_fallback(err.fallback_reason());
                return Err(err);
            }
        };

        match loader(&artifact, &self.config) {
            Ok(backend) => {
                self.install_primary_backend(backend, Some(artifact.model_id));
                Ok(())
            }
            Err(err) => {
                self.primary = None;
                self.primary_model_id = None;
                self.switch_to_fallback(err.fallback_reason());
                Err(err)
            }
        }
    }

    /// Retries activating an already-loaded primary `DeepFilterNet3` backend
    /// after a prior `RTF > 0.5` degradation (control path).
    pub fn retry_primary(&mut self) -> bool {
        if self.config.fallback_policy != NeuralNsFallbackPolicy::Auto {
            return false;
        }
        if let Some(primary) = self.primary.as_mut() {
            primary.reset();
            let kind = primary.kind();
            self.active_backend = kind;
            self.effective_tier = kind.effective_tier();
            self.fallback_reason = NeuralNsFallbackReason::None;
            self.watchdog.retry_requested_tier();
            true
        } else {
            false
        }
    }

    /// Returns a redacted status snapshot safe for UI, diagnostics, and MCP.
    pub fn status(&self) -> NeuralNsStatus {
        let (lookahead_samples, hop_samples, sample_rate_hz) = match self.active_backend {
            NeuralNsActiveBackend::DeepFilterNet3(variant) => match self.primary.as_deref() {
                Some(b) => (b.lookahead_samples(), b.hop_samples(), b.sample_rate_hz()),
                None => (
                    variant.lookahead_samples(),
                    variant.hop_samples(),
                    self.config.sample_rate_hz,
                ),
            },
            NeuralNsActiveBackend::Rnnoise => match self.rnnoise.as_deref() {
                Some(b) => (b.lookahead_samples(), b.hop_samples(), b.sample_rate_hz()),
                None => (0, self.config.hop_samples, self.config.sample_rate_hz),
            },
            NeuralNsActiveBackend::Passthrough => {
                (0, self.config.hop_samples, self.config.sample_rate_hz)
            }
        };

        NeuralNsStatus {
            active_backend: self.active_backend,
            requested_variant: self.config.variant,
            effective_tier: self.effective_tier,
            fallback_reason: self.fallback_reason,
            model_id: if self.active_backend.is_deep_filter_net() {
                self.primary_model_id.clone()
            } else if self.active_backend == NeuralNsActiveBackend::Rnnoise {
                Some(RNNOISE_BUILTIN_MODEL_ID.to_string())
            } else {
                None
            },
            sample_rate_hz,
            hop_samples,
            lookahead_samples,
            algorithmic_latency_samples: hop_samples.saturating_add(lookahead_samples),
            linear_aec_preserved: self.linear_aec_preserved,
            last_rtf: self.watchdog.last_rtf(),
            rtf_ema: self.watchdog.rtf_ema(),
            degrade_count: self.watchdog.degrade_count(),
            sanitized_sample_count: self.sanitized_sample_count,
            frames_processed: self.frames_processed,
        }
    }

    /// Feeds an external RTF observation into the internal degradation watchdog
    /// and switches away from `DeepFilterNet3` if `RTF > 0.5` persists.
    pub fn observe_external_rtf(&mut self, rtf: f32) -> WatchdogDecision {
        let decision = self.watchdog.observe_rtf(rtf);
        if matches!(decision, WatchdogDecision::Degraded { .. })
            && self.active_backend.is_deep_filter_net()
        {
            self.switch_to_fallback(NeuralNsFallbackReason::RtfBudgetExceeded);
        }
        decision
    }

    /// Deterministic single-frame entry point for offline unit tests that
    /// injects an explicit processing duration instead of wall-clock timing.
    pub fn process_frame_with_duration(
        &mut self,
        tier: VoiceEnhancementTier,
        frame: &mut [f32],
        far_end_ref: Option<&[f32]>,
        linear_aec_active: bool,
        p_target: f32,
        simulated_duration: Duration,
    ) -> Result<CaptureStageOutput, CaptureStageError> {
        self.process_frame_internal(
            tier,
            frame,
            far_end_ref,
            linear_aec_active,
            p_target,
            Some(simulated_duration),
        )
    }

    fn switch_to_fallback(&mut self, reason: NeuralNsFallbackReason) {
        self.fallback_reason = reason;
        if self.config.fallback_policy == NeuralNsFallbackPolicy::PassthroughOnly {
            self.active_backend = NeuralNsActiveBackend::Passthrough;
            self.effective_tier = VoiceEnhancementTier::Off;
        } else if !self.rnnoise_disabled && self.rnnoise.is_some() {
            self.active_backend = NeuralNsActiveBackend::Rnnoise;
            self.effective_tier = VoiceEnhancementTier::Fallback;
        } else {
            self.active_backend = NeuralNsActiveBackend::Passthrough;
            self.effective_tier = VoiceEnhancementTier::Off;
        }
    }

    fn switch_to_passthrough(&mut self, reason: NeuralNsFallbackReason) {
        self.fallback_reason = reason;
        if reason == NeuralNsFallbackReason::RuntimeError {
            // Latch disabled flag without freeing/dropping on the real-time audio path.
            self.rnnoise_disabled = true;
        }
        self.active_backend = NeuralNsActiveBackend::Passthrough;
        self.effective_tier = VoiceEnhancementTier::Off;
    }

    fn process_frame_internal(
        &mut self,
        tier: VoiceEnhancementTier,
        frame: &mut [f32],
        _far_end_ref: Option<&[f32]>,
        linear_aec_active: bool,
        p_target: f32,
        simulated_duration: Option<Duration>,
    ) -> Result<CaptureStageOutput, CaptureStageError> {
        // Track upstream linear AEC status; NS never claims to replace AEC3.
        self.linear_aec_preserved = linear_aec_active;

        // Sanitize input samples unconditionally (zero allocation).
        let input_sanitized = sanitize_audio_frame(frame);
        self.sanitized_sample_count = self.sanitized_sample_count.saturating_add(input_sanitized);

        // Preserve a stack-allocated dry snapshot for zero-allocation error rollback
        // when operating on canonical <= 480-sample hops.
        let mut dry_stack = [0.0_f32; CAPTURE_FRAME_SAMPLES];
        let has_dry_snapshot = frame.len() <= CAPTURE_FRAME_SAMPLES;
        if has_dry_snapshot {
            dry_stack[..frame.len()].copy_from_slice(frame);
        }

        let safe_p_in = if p_target.is_finite() {
            p_target.clamp(0.0, 1.0)
        } else {
            0.0
        };

        // Honor explicit tier bypass / outer RtfWatchdog step-down signals.
        if tier == VoiceEnhancementTier::Off {
            self.effective_tier = VoiceEnhancementTier::Off;
            let _ = self.passthrough.process_hop(frame);
            self.frames_processed = self.frames_processed.saturating_add(1);
            return Ok(CaptureStageOutput {
                p_target: safe_p_in,
            });
        }

        let run_primary = tier.uses_neural_ns()
            && self.active_backend.is_deep_filter_net()
            && self.primary.is_some();

        let start = if run_primary && simulated_duration.is_none() {
            Some(Instant::now())
        } else {
            None
        };
        let emitted_p = if run_primary {
            self.effective_tier = self.active_backend.effective_tier();
            let primary_result = match self.primary.as_mut() {
                Some(primary) => primary.process_hop(frame),
                None => Ok(safe_p_in),
            };
            match primary_result {
                Ok(p) => {
                    let elapsed = simulated_duration
                        .unwrap_or_else(|| start.as_ref().map_or(Duration::ZERO, Instant::elapsed));
                    let decision = self.watchdog.observe_frame_duration(elapsed);
                    if matches!(decision, WatchdogDecision::Degraded { .. }) {
                        self.switch_to_fallback(NeuralNsFallbackReason::RtfBudgetExceeded);
                    }
                    p
                }
                Err(_) => {
                    if has_dry_snapshot {
                        frame.copy_from_slice(&dry_stack[..frame.len()]);
                    } else {
                        let _ = sanitize_audio_frame(frame);
                    }
                    let _ = self.watchdog.force_degrade();
                    self.switch_to_fallback(NeuralNsFallbackReason::RuntimeError);
                    safe_p_in
                }
            }
        } else {
            // If caller stepped down from neural tier to Fallback while primary was
            // active, record degradation cleanly and run fallback backend.
            if tier == VoiceEnhancementTier::Fallback && self.active_backend.is_deep_filter_net() {
                self.switch_to_fallback(NeuralNsFallbackReason::RtfBudgetExceeded);
            }

            let run_rnnoise = !self.rnnoise_disabled
                && self.rnnoise.is_some()
                && self.config.fallback_policy != NeuralNsFallbackPolicy::PassthroughOnly
                && (self.active_backend == NeuralNsActiveBackend::Rnnoise
                    || !self.active_backend.is_deep_filter_net());

            if run_rnnoise {
                self.active_backend = NeuralNsActiveBackend::Rnnoise;
                self.effective_tier = VoiceEnhancementTier::Fallback;
                let rn_result = match self.rnnoise.as_mut() {
                    Some(rn) => rn.process_hop(frame),
                    None => Ok(safe_p_in),
                };
                match rn_result {
                    Ok(p) => p,
                    Err(_) => {
                        if has_dry_snapshot {
                            frame.copy_from_slice(&dry_stack[..frame.len()]);
                        } else {
                            let _ = sanitize_audio_frame(frame);
                        }
                        self.switch_to_passthrough(NeuralNsFallbackReason::RuntimeError);
                        safe_p_in
                    }
                }
            } else {
                self.active_backend = NeuralNsActiveBackend::Passthrough;
                self.effective_tier = VoiceEnhancementTier::Off;
                let _ = self.passthrough.process_hop(frame);
                safe_p_in
            }
        };

        // Unconditionally sanitize output samples (flush subnormals, clamp [-1.0, 1.0]).
        let output_sanitized = sanitize_audio_frame(frame);
        self.sanitized_sample_count = self.sanitized_sample_count.saturating_add(output_sanitized);
        self.frames_processed = self.frames_processed.saturating_add(1);

        let safe_p_out = if emitted_p.is_finite() {
            emitted_p.clamp(0.0, 1.0)
        } else {
            0.0
        };

        Ok(CaptureStageOutput {
            p_target: safe_p_out,
        })
    }
}

impl CaptureDspStage for NeuralNsEngine {
    fn process_frame(
        &mut self,
        tier: VoiceEnhancementTier,
        frame: &mut [f32],
        far_end_ref: Option<&[f32]>,
        linear_aec_active: bool,
        p_target: f32,
    ) -> Result<CaptureStageOutput, CaptureStageError> {
        self.process_frame_internal(tier, frame, far_end_ref, linear_aec_active, p_target, None)
    }

    fn reset(&mut self) {
        if let Some(primary) = self.primary.as_mut() {
            primary.reset();
        }
        if let Some(rnnoise) = self.rnnoise.as_mut() {
            rnnoise.reset();
        }
        self.passthrough.reset();
    }
}

fn resolve_initial_fallback_state(
    config: &NeuralNsConfig,
    has_rnnoise: bool,
) -> (
    NeuralNsActiveBackend,
    VoiceEnhancementTier,
    NeuralNsFallbackReason,
) {
    let reason = if config.fallback_policy != NeuralNsFallbackPolicy::Auto {
        NeuralNsFallbackReason::PolicyOverride
    } else if !NEURAL_NS_FEATURE_ENABLED {
        NeuralNsFallbackReason::FeatureDisabled
    } else {
        NeuralNsFallbackReason::ModelNotInstalled
    };

    if config.fallback_policy != NeuralNsFallbackPolicy::PassthroughOnly && has_rnnoise {
        (
            NeuralNsActiveBackend::Rnnoise,
            VoiceEnhancementTier::Fallback,
            reason,
        )
    } else {
        (
            NeuralNsActiveBackend::Passthrough,
            VoiceEnhancementTier::Off,
            reason,
        )
    }
}

// ============================================================================
// Sample Sanitization, Offline SNR Helpers & RTF Measurement Helpers
// ============================================================================

/// Sanitizes a single audio sample: replaces `NaN`/`±Inf` with `0.0`, flushes
/// subnormals to `0.0`, and clamps to `[-1.0, 1.0]`.
///
/// Returns `(sanitized_value, was_modified)`.
#[inline]
pub fn sanitize_audio_sample(sample: f32) -> (f32, bool) {
    if !sample.is_finite() {
        return (0.0, true);
    }
    if sample != 0.0 && (sample.is_subnormal() || sample.abs() < DENORMAL_THRESHOLD) {
        return (0.0, true);
    }
    let clamped = sample.clamp(-1.0, 1.0);
    (clamped, clamped.to_bits() != sample.to_bits())
}

/// Sanitizes an audio frame in-place and returns the count of modified samples.
#[inline]
pub fn sanitize_audio_frame(frame: &mut [f32]) -> u64 {
    let mut modified = 0_u64;
    for sample in frame.iter_mut() {
        let (clean, changed) = sanitize_audio_sample(*sample);
        if changed {
            *sample = clean;
            modified = modified.saturating_add(1);
        }
    }
    modified
}

/// Computes root-mean-square amplitude over a sanitized slice.
pub fn compute_rms(samples: &[f32]) -> f32 {
    if samples.is_empty() {
        return 0.0;
    }
    let mut sum_sq = 0.0_f64;
    for &s in samples {
        let (clean, _) = sanitize_audio_sample(s);
        let v = clean as f64;
        sum_sq += v * v;
    }
    (sum_sq / (samples.len() as f64)).sqrt() as f32
}

/// Computes finite signal-to-noise ratio in dB comparing `candidate` against
/// reference `clean` signal.
pub fn compute_snr_db(clean: &[f32], candidate: &[f32]) -> f32 {
    let len = clean.len().min(candidate.len());
    if len == 0 {
        return 0.0;
    }

    let mut signal_power = 0.0_f64;
    let mut noise_power = 0.0_f64;
    for i in 0..len {
        let (c, _) = sanitize_audio_sample(clean[i]);
        let (y, _) = sanitize_audio_sample(candidate[i]);
        let cf = c as f64;
        let err = (y as f64) - cf;
        signal_power += cf * cf;
        noise_power += err * err;
    }

    if signal_power <= 1.0e-24 {
        return if noise_power <= 1.0e-24 {
            0.0
        } else {
            SNR_FLOOR_DB
        };
    }
    if noise_power <= 1.0e-24 {
        return SNR_CEILING_DB;
    }

    let db = 10.0 * (signal_power / noise_power).log10();
    (db as f32).clamp(SNR_FLOOR_DB, SNR_CEILING_DB)
}

/// Computes SNR improvement in dB (`SNR(clean, processed) - SNR(clean, noisy)`).
pub fn compute_snr_delta_db(clean: &[f32], noisy: &[f32], processed: &[f32]) -> f32 {
    compute_snr_db(clean, processed) - compute_snr_db(clean, noisy)
}

/// Computes Real-Time Factor (`processing_duration / frame_duration`).
pub fn compute_rtf(
    processing_duration: Duration,
    frame_samples: usize,
    sample_rate_hz: u32,
) -> f32 {
    if frame_samples == 0 || sample_rate_hz == 0 {
        return 0.0;
    }
    let frame_secs = (frame_samples as f64) / (sample_rate_hz as f64);
    let rtf = processing_duration.as_secs_f64() / frame_secs;
    if rtf.is_finite() && rtf >= 0.0 {
        rtf as f32
    } else {
        0.0
    }
}

/// Summary metrics emitted by [`benchmark_backend_rtf`].
#[derive(Debug, Clone, Copy, PartialEq, Serialize, Deserialize)]
pub struct RtfMeasurement {
    pub frame_count: u64,
    pub mean_rtf: f32,
    pub max_rtf: f32,
    pub exceeded_budget_count: u64,
    pub budget_threshold: f32,
}

/// Runs an offline sequence of hops through `backend` and reports measured RTF
/// statistics against `budget_threshold`.
pub fn benchmark_backend_rtf(
    backend: &mut dyn NeuralNsBackend,
    frames: &[&[f32]],
    budget_threshold: f32,
) -> RtfMeasurement {
    let threshold = if budget_threshold.is_finite() && budget_threshold > 0.0 {
        budget_threshold
    } else {
        DEFAULT_RTF_THRESHOLD
    };
    let sample_rate_hz = backend.sample_rate_hz();
    let mut sum_rtf = 0.0_f64;
    let mut max_rtf = 0.0_f32;
    let mut exceeded = 0_u64;
    let mut scratch = Vec::new();

    for src in frames {
        scratch.clear();
        scratch.extend_from_slice(src);
        let start = Instant::now();
        let _ = backend.process_hop(&mut scratch);
        let rtf = compute_rtf(start.elapsed(), scratch.len(), sample_rate_hz);
        sum_rtf += rtf as f64;
        if rtf > max_rtf {
            max_rtf = rtf;
        }
        if rtf > threshold {
            exceeded = exceeded.saturating_add(1);
        }
    }

    let frame_count = frames.len() as u64;
    let mean_rtf = if frame_count == 0 {
        0.0
    } else {
        (sum_rtf / (frame_count as f64)) as f32
    };

    RtfMeasurement {
        frame_count,
        mean_rtf,
        max_rtf,
        exceeded_budget_count: exceeded,
        budget_threshold: threshold,
    }
}

// ============================================================================
// Unit Tests
// ============================================================================

#[cfg(test)]
mod tests {
    use super::*;
    use std::fs;
    use std::sync::atomic::{AtomicU64, Ordering};

    use mumbo_core::model_registry::{
        sha256_hex, ModelCapabilities, ModelEntry, ModelFormat, ModelManifest,
    };

    use crate::capture_pipeline::{CaptureDspProcessor, CapturePipelineConfig};

    static TEST_DIR_SEQ: AtomicU64 = AtomicU64::new(1);

    struct TempDirGuard {
        path: PathBuf,
    }

    impl TempDirGuard {
        fn new(label: &str) -> Self {
            let seq = TEST_DIR_SEQ.fetch_add(1, Ordering::Relaxed);
            let path = std::env::temp_dir().join(format!(
                "mumbo_neural_ns_test_{label}_{}_{seq}",
                std::process::id()
            ));
            let _ = fs::remove_dir_all(&path);
            fs::create_dir_all(&path).expect("create temp dir");
            Self { path }
        }
    }

    impl Drop for TempDirGuard {
        fn drop(&mut self) {
            let _ = fs::remove_dir_all(&self.path);
        }
    }

    fn make_dfn_entry(
        variant: DeepFilterNet3Variant,
        bytes: &[u8],
        tier_override: Option<ModelTier>,
        runtime_override: Option<ModelRuntime>,
    ) -> ModelEntry {
        ModelEntry {
            id: variant.model_id().to_string(),
            display_name: format!("DeepFilterNet3 {}", variant.as_str()),
            family: "deepfilternet3".to_string(),
            tier: tier_override.unwrap_or_else(|| variant.expected_tier()),
            runtime: runtime_override.unwrap_or(ModelRuntime::Tract),
            format: ModelFormat::TarGz,
            license: "MIT OR Apache-2.0".to_string(),
            size_bytes: bytes.len() as u64,
            checksum_algorithm: REQUIRED_CHECKSUM_ALGORITHM.to_string(),
            sha256: sha256_hex(bytes),
            mirror_urls: vec![format!(
                "https://models.example.invalid/mumbo/voice/v1/{}.tar.gz",
                variant.model_id()
            )],
            sample_rate_hz: CAPTURE_SAMPLE_RATE_HZ,
            hop_samples: CAPTURE_FRAME_SAMPLES as u32,
            lookahead_samples: variant.lookahead_samples() as u32,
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

    fn make_registry_with_entry(
        cache_dir: &std::path::Path,
        entry: ModelEntry,
        install_bytes: Option<&[u8]>,
    ) -> ModelRegistry {
        let manifest = ModelManifest {
            schema_version: 1,
            generated_at: "2026-12-25T00:00:00Z".to_string(),
            default_mirror_urls: vec!["https://models.example.invalid/mumbo/voice/v1/".to_string()],
            models: vec![entry.clone()],
        };
        let mut registry = ModelRegistry::new(cache_dir, 1024 * 1024).expect("create registry");
        registry.load_manifest(manifest).expect("load manifest");
        if let Some(bytes) = install_bytes {
            registry
                .install_from_bytes(&entry.id, bytes)
                .expect("install synthetic weights");
        }
        registry
    }

    struct MockNsBackend {
        kind: NeuralNsActiveBackend,
        name: &'static str,
        gain: f32,
        lookahead: usize,
        p_target: f32,
        calls: usize,
        fail_next: bool,
        emit_poison: bool,
    }

    impl MockNsBackend {
        fn new(
            kind: NeuralNsActiveBackend,
            name: &'static str,
            gain: f32,
            lookahead: usize,
        ) -> Self {
            Self {
                kind,
                name,
                gain,
                lookahead,
                p_target: 0.92,
                calls: 0,
                fail_next: false,
                emit_poison: false,
            }
        }
    }

    impl NeuralNsBackend for MockNsBackend {
        fn kind(&self) -> NeuralNsActiveBackend {
            self.kind
        }

        fn name(&self) -> &'static str {
            self.name
        }

        fn lookahead_samples(&self) -> usize {
            self.lookahead
        }

        fn process_hop(&mut self, frame: &mut [f32]) -> Result<f32, CaptureStageError> {
            self.calls += 1;
            if self.fail_next {
                self.fail_next = false;
                return Err(CaptureStageError::new("mock neural failure"));
            }
            if self.emit_poison {
                for (i, s) in frame.iter_mut().enumerate() {
                    *s = match i % 5 {
                        0 => f32::NAN,
                        1 => f32::INFINITY,
                        2 => f32::NEG_INFINITY,
                        3 => f32::from_bits(1), // subnormal
                        _ => 2.5,
                    };
                }
                return Ok(f32::NAN);
            }
            for s in frame.iter_mut() {
                *s *= self.gain;
            }
            Ok(self.p_target)
        }
    }

    #[test]
    fn variant_metadata_matches_adr_0006_contract() {
        let std_v = DeepFilterNet3Variant::Standard;
        assert_eq!(std_v.model_id(), "deepfilternet3.standard.48k");
        assert_eq!(std_v.expected_tier(), ModelTier::Standard);
        assert_eq!(std_v.hop_samples(), 480);
        assert_eq!(std_v.lookahead_samples(), 960);
        assert_eq!(std_v.algorithmic_latency_samples(), 1440);
        assert!((std_v.algorithmic_latency_ms() - 30.0).abs() < 0.01);
        assert_eq!(DeepFilterNet3Variant::parse("standard"), Some(std_v));

        let ll_v = DeepFilterNet3Variant::LowLatency;
        assert_eq!(ll_v.model_id(), "deepfilternet3.ll.48k");
        assert_eq!(ll_v.expected_tier(), ModelTier::LowLatency);
        assert_eq!(ll_v.hop_samples(), 480);
        assert_eq!(ll_v.lookahead_samples(), 480);
        assert_eq!(ll_v.algorithmic_latency_samples(), 960);
        assert!((ll_v.algorithmic_latency_ms() - 20.0).abs() < 0.01);
        assert_eq!(DeepFilterNet3Variant::parse("low_latency"), Some(ll_v));
        assert_eq!(DeepFilterNet3Variant::parse("ll"), Some(ll_v));
        assert_eq!(DeepFilterNet3Variant::parse("unknown"), None);
    }

    #[test]
    fn config_sanitizes_attenuation_post_filter_and_watchdog_params() {
        let dirty = NeuralNsConfig {
            variant: DeepFilterNet3Variant::LowLatency,
            attenuation_limit_db: 250.0,
            post_filter_beta: -0.5,
            fallback_policy: NeuralNsFallbackPolicy::Auto,
            verify_sha256_on_load: true,
            rtf_degrade_threshold: f32::NAN,
            rtf_consecutive_frames: 0,
            sample_rate_hz: 0,
            hop_samples: 0,
        };
        let clean = dirty.sanitized();
        assert_eq!(clean.attenuation_limit_db, MAX_ATTENUATION_LIMIT_DB);
        assert_eq!(clean.post_filter_beta, MIN_POST_FILTER_BETA);
        assert_eq!(clean.rtf_degrade_threshold, DEFAULT_RTF_THRESHOLD);
        assert_eq!(clean.rtf_consecutive_frames, 1);
        assert_eq!(clean.sample_rate_hz, CAPTURE_SAMPLE_RATE_HZ);
        assert_eq!(clean.hop_samples, CAPTURE_FRAME_SAMPLES);

        let dirty_nan = NeuralNsConfig {
            attenuation_limit_db: f32::NAN,
            post_filter_beta: f32::INFINITY,
            rtf_degrade_threshold: -1.0,
            ..Default::default()
        };
        let clean_nan = dirty_nan.sanitized();
        assert_eq!(clean_nan.attenuation_limit_db, DEFAULT_ATTENUATION_LIMIT_DB);
        assert_eq!(clean_nan.post_filter_beta, DEFAULT_POST_FILTER_BETA);
        assert_eq!(clean_nan.rtf_degrade_threshold, DEFAULT_RTF_THRESHOLD);
    }

    #[test]
    fn model_registry_rejects_missing_corrupted_and_mismatched_artifacts() {
        let bytes = b"synthetic-deepfilternet3-weights-v1";

        // 1. Missing model -> ModelNotInstalled, loader never called.
        {
            let dir = TempDirGuard::new("missing");
            let entry = make_dfn_entry(DeepFilterNet3Variant::Standard, bytes, None, None);
            let registry = make_registry_with_entry(&dir.path, entry, None);
            let mut loader_called = false;
            let engine =
                NeuralNsEngine::from_registry(&registry, NeuralNsConfig::default(), |_, _| {
                    loader_called = true;
                    Ok(Box::new(MockNsBackend::new(
                        NeuralNsActiveBackend::DeepFilterNet3(DeepFilterNet3Variant::Standard),
                        "mock-dfn3",
                        0.5,
                        960,
                    )))
                });
            assert!(!loader_called);
            let status = engine.status();
            assert!(!status.is_neural_active());
            assert_eq!(
                status.fallback_reason,
                NeuralNsFallbackReason::ModelNotInstalled
            );
        }

        // 2. Corrupted bytes on disk -> SHA-256 mismatch -> ModelIntegrityFailed.
        {
            let dir = TempDirGuard::new("corrupt");
            let entry = make_dfn_entry(DeepFilterNet3Variant::Standard, bytes, None, None);
            let expected_path = dir
                .path
                .join(&entry.id)
                .join(format!("{}.bin", entry.sha256));
            let registry = make_registry_with_entry(&dir.path, entry, Some(bytes));
            let mut corrupted = bytes.to_vec();
            corrupted[0] ^= 0xff;
            fs::write(&expected_path, &corrupted).expect("corrupt model file");

            let mut loader_called = false;
            let engine =
                NeuralNsEngine::from_registry(&registry, NeuralNsConfig::default(), |_, _| {
                    loader_called = true;
                    Ok(Box::new(MockNsBackend::new(
                        NeuralNsActiveBackend::DeepFilterNet3(DeepFilterNet3Variant::Standard),
                        "mock-dfn3",
                        0.5,
                        960,
                    )))
                });
            assert!(!loader_called);
            assert_eq!(
                engine.status().fallback_reason,
                NeuralNsFallbackReason::ModelIntegrityFailed
            );
        }

        // 3. Metadata mismatch (wrong runtime) -> ModelMetadataMismatch.
        {
            let dir = TempDirGuard::new("mismatch");
            let entry = make_dfn_entry(
                DeepFilterNet3Variant::Standard,
                bytes,
                None,
                Some(ModelRuntime::OnnxRuntime),
            );
            let registry = make_registry_with_entry(&dir.path, entry, Some(bytes));
            let mut loader_called = false;
            let engine =
                NeuralNsEngine::from_registry(&registry, NeuralNsConfig::default(), |_, _| {
                    loader_called = true;
                    Ok(Box::new(MockNsBackend::new(
                        NeuralNsActiveBackend::DeepFilterNet3(DeepFilterNet3Variant::Standard),
                        "mock-dfn3",
                        0.5,
                        960,
                    )))
                });
            assert!(!loader_called);
            assert_eq!(
                engine.status().fallback_reason,
                NeuralNsFallbackReason::ModelMetadataMismatch
            );
        }

        // 4. Valid SHA-256-verified artifact -> loader invoked, primary active.
        {
            let dir = TempDirGuard::new("valid");
            let entry = make_dfn_entry(DeepFilterNet3Variant::LowLatency, bytes, None, None);
            let registry = make_registry_with_entry(&dir.path, entry, Some(bytes));
            let cfg = NeuralNsConfig {
                variant: DeepFilterNet3Variant::LowLatency,
                ..Default::default()
            };
            let mut loader_called = false;
            let engine = NeuralNsEngine::from_registry(&registry, cfg, |artifact, _| {
                loader_called = true;
                assert_eq!(artifact.model_id, DEEPFILTERNET3_LOW_LATENCY_MODEL_ID);
                assert_eq!(artifact.lookahead_samples, 480);
                Ok(Box::new(MockNsBackend::new(
                    NeuralNsActiveBackend::DeepFilterNet3(DeepFilterNet3Variant::LowLatency),
                    "mock-dfn3-ll",
                    0.5,
                    480,
                )))
            });
            assert!(loader_called);
            let status = engine.status();
            assert!(status.is_neural_active());
            assert_eq!(
                status.active_backend,
                NeuralNsActiveBackend::DeepFilterNet3(DeepFilterNet3Variant::LowLatency)
            );
            assert_eq!(status.fallback_reason, NeuralNsFallbackReason::None);
            assert_eq!(
                status.model_id.as_deref(),
                Some(DEEPFILTERNET3_LOW_LATENCY_MODEL_ID)
            );
            assert_eq!(status.lookahead_samples, 480);
            assert_eq!(status.algorithmic_latency_samples, 960);
        }
    }

    #[test]
    fn hot_fallback_on_sustained_rtf_and_runtime_error_switches_cleanly() {
        let mut engine = NeuralNsEngine::new(NeuralNsConfig::default());
        engine.set_rnnoise_backend(Box::new(MockNsBackend::new(
            NeuralNsActiveBackend::Rnnoise,
            "mock-rnnoise",
            0.5,
            0,
        )));
        engine.install_primary_backend(
            Box::new(MockNsBackend::new(
                NeuralNsActiveBackend::DeepFilterNet3(DeepFilterNet3Variant::Standard),
                "mock-dfn3",
                0.25,
                960,
            )),
            Some(DEEPFILTERNET3_STANDARD_MODEL_ID.to_string()),
        );
        assert!(engine.status().is_neural_active());

        let mut frame = [0.8_f32; CAPTURE_FRAME_SAMPLES];

        // 4 over-budget frames followed by 1 normal frame must NOT downgrade.
        for _ in 0..4 {
            let out = engine
                .process_frame_with_duration(
                    VoiceEnhancementTier::StudioAi,
                    &mut frame,
                    None,
                    true,
                    1.0,
                    Duration::from_micros(6_500), // RTF = 0.65
                )
                .expect("process frame");
            assert!(out.p_target.is_finite());
            frame.fill(0.8);
        }
        engine
            .process_frame_with_duration(
                VoiceEnhancementTier::StudioAi,
                &mut frame,
                None,
                true,
                1.0,
                Duration::from_micros(2_000), // RTF = 0.20
            )
            .expect("recovery tick");
        assert!(engine.status().is_neural_active());

        // 5 consecutive over-budget frames trigger hot-fallback to RNNoise.
        for _ in 0..DEFAULT_RTF_CONSECUTIVE_FRAMES {
            frame.fill(0.8);
            engine
                .process_frame_with_duration(
                    VoiceEnhancementTier::StudioAi,
                    &mut frame,
                    None,
                    false,
                    1.0,
                    Duration::from_micros(7_000), // RTF = 0.70
                )
                .expect("high rtf frame");
        }
        let status = engine.status();
        assert_eq!(status.active_backend, NeuralNsActiveBackend::Rnnoise);
        assert_eq!(
            status.fallback_reason,
            NeuralNsFallbackReason::RtfBudgetExceeded
        );
        assert!(!status.linear_aec_preserved);
        assert_eq!(status.degrade_count, 1);

        // Next frame runs on RNNoise (gain = 0.5 -> 0.8 * 0.5 = 0.4).
        frame.fill(0.8);
        engine
            .process_frame_with_duration(
                VoiceEnhancementTier::StudioAi,
                &mut frame,
                None,
                true,
                1.0,
                Duration::from_micros(500),
            )
            .expect("rnnoise frame");
        assert!((frame[10] - 0.4).abs() < 1e-5);
        assert!(engine.status().linear_aec_preserved);

        // Runtime failure in RNNoise degrades cleanly to Passthrough and MUST NOT
        // re-invoke the failed RNNoise backend on subsequent frames.
        struct CountingFailingRnnoise {
            calls: std::sync::Arc<std::sync::atomic::AtomicUsize>,
            fail_next: bool,
        }
        impl NeuralNsBackend for CountingFailingRnnoise {
            fn kind(&self) -> NeuralNsActiveBackend {
                NeuralNsActiveBackend::Rnnoise
            }
            fn name(&self) -> &'static str {
                "counting-failing-rnnoise"
            }
            fn process_hop(&mut self, frame: &mut [f32]) -> Result<f32, CaptureStageError> {
                self.calls.fetch_add(1, std::sync::atomic::Ordering::SeqCst);
                if self.fail_next {
                    self.fail_next = false;
                    return Err(CaptureStageError::new("mock rnnoise failure"));
                }
                for s in frame.iter_mut() {
                    *s *= 0.25;
                }
                Ok(0.8)
            }
        }
        let rn_calls = std::sync::Arc::new(std::sync::atomic::AtomicUsize::new(0));
        engine.set_rnnoise_backend(Box::new(CountingFailingRnnoise {
            calls: std::sync::Arc::clone(&rn_calls),
            fail_next: true,
        }));
        frame.fill(0.6);
        engine
            .process_frame_with_duration(
                VoiceEnhancementTier::Fallback,
                &mut frame,
                None,
                true,
                1.0,
                Duration::from_micros(500),
            )
            .expect("failing rnnoise rolls back");
        assert_eq!(rn_calls.load(std::sync::atomic::Ordering::SeqCst), 1);
        let after_err = engine.status();
        assert_eq!(after_err.active_backend, NeuralNsActiveBackend::Passthrough);
        assert_eq!(
            after_err.fallback_reason,
            NeuralNsFallbackReason::RuntimeError
        );
        assert!((frame[10] - 0.6).abs() < 1e-5);

        // Subsequent frames MUST remain on Passthrough without calling failed RNNoise.
        for tier in [
            VoiceEnhancementTier::Fallback,
            VoiceEnhancementTier::StudioAi,
        ] {
            frame.fill(0.6);
            engine
                .process_frame_with_duration(
                    tier,
                    &mut frame,
                    None,
                    true,
                    1.0,
                    Duration::from_micros(500),
                )
                .expect("stays on passthrough");
            assert_eq!(
                engine.status().active_backend,
                NeuralNsActiveBackend::Passthrough
            );
            assert_eq!(engine.status().effective_tier, VoiceEnhancementTier::Off);
            assert_eq!(rn_calls.load(std::sync::atomic::Ordering::SeqCst), 1);
            assert!((frame[10] - 0.6).abs() < 1e-5);
        }

        // Explicitly replacing RNNoise re-enables it cleanly.
        engine.set_rnnoise_backend(Box::new(MockNsBackend::new(
            NeuralNsActiveBackend::Rnnoise,
            "recovered-rnnoise",
            0.5,
            0,
        )));
        frame.fill(0.8);
        engine
            .process_frame_with_duration(
                VoiceEnhancementTier::Fallback,
                &mut frame,
                None,
                true,
                1.0,
                Duration::from_micros(500),
            )
            .expect("replaced rnnoise active");
        assert_eq!(
            engine.status().active_backend,
            NeuralNsActiveBackend::Rnnoise
        );
        assert_eq!(
            engine.status().effective_tier,
            VoiceEnhancementTier::Fallback
        );
        assert!((frame[10] - 0.4).abs() < 1e-5);
    }

    #[test]
    fn transient_off_tier_restores_effective_tier_on_resume() {
        let mut engine = NeuralNsEngine::new(NeuralNsConfig::default());
        engine.install_primary_backend(
            Box::new(MockNsBackend::new(
                NeuralNsActiveBackend::DeepFilterNet3(DeepFilterNet3Variant::Standard),
                "mock-dfn3",
                0.5,
                960,
            )),
            Some(DEEPFILTERNET3_STANDARD_MODEL_ID.to_string()),
        );
        let mut frame = [0.4_f32; CAPTURE_FRAME_SAMPLES];

        // Active StudioAi.
        engine
            .process_frame_with_duration(
                VoiceEnhancementTier::StudioAi,
                &mut frame,
                None,
                true,
                1.0,
                Duration::from_micros(500),
            )
            .expect("studio ai active");
        assert_eq!(
            engine.status().effective_tier,
            VoiceEnhancementTier::StudioAi
        );
        assert!(engine.status().is_neural_active());

        // Transient Off bypass.
        frame.fill(0.4);
        engine
            .process_frame_with_duration(
                VoiceEnhancementTier::Off,
                &mut frame,
                None,
                true,
                1.0,
                Duration::from_micros(100),
            )
            .expect("transient off");
        assert_eq!(engine.status().effective_tier, VoiceEnhancementTier::Off);
        assert!(engine.status().is_neural_active());
        assert!((frame[10] - 0.4).abs() < 1e-5);

        // Resume StudioAi -> effective_tier MUST restore from Off back to StudioAi.
        frame.fill(0.4);
        engine
            .process_frame_with_duration(
                VoiceEnhancementTier::StudioAi,
                &mut frame,
                None,
                true,
                1.0,
                Duration::from_micros(500),
            )
            .expect("studio ai resumed");
        assert_eq!(
            engine.status().effective_tier,
            VoiceEnhancementTier::StudioAi
        );
        assert!(engine.status().is_neural_active());
        assert!((frame[10] - 0.2).abs() < 1e-5);
    }

    #[test]
    fn apply_config_policy_change_updates_active_backend_and_lookahead_check() {
        let mut engine = NeuralNsEngine::new(NeuralNsConfig::default());
        engine.set_rnnoise_backend(Box::new(MockNsBackend::new(
            NeuralNsActiveBackend::Rnnoise,
            "mock-rnnoise",
            0.5,
            0,
        )));
        engine.install_primary_backend(
            Box::new(MockNsBackend::new(
                NeuralNsActiveBackend::DeepFilterNet3(DeepFilterNet3Variant::Standard),
                "mock-dfn3",
                0.25,
                960,
            )),
            Some(DEEPFILTERNET3_STANDARD_MODEL_ID.to_string()),
        );
        assert!(engine.status().is_neural_active());

        engine.apply_config(NeuralNsConfig {
            fallback_policy: NeuralNsFallbackPolicy::PassthroughOnly,
            ..Default::default()
        });
        assert_eq!(
            engine.status().active_backend,
            NeuralNsActiveBackend::Passthrough
        );
        assert_eq!(
            engine.status().fallback_reason,
            NeuralNsFallbackReason::PolicyOverride
        );

        engine.apply_config(NeuralNsConfig {
            fallback_policy: NeuralNsFallbackPolicy::PreferRnnoise,
            ..Default::default()
        });
        assert_eq!(
            engine.status().active_backend,
            NeuralNsActiveBackend::Rnnoise
        );

        // Lookahead metadata mismatch rejected in validate_deepfilternet3_artifact.
        let bytes = b"synthetic-weights-lookahead";
        let dir = TempDirGuard::new("lookahead");
        let mut entry = make_dfn_entry(DeepFilterNet3Variant::Standard, bytes, None, None);
        entry.lookahead_samples = 480; // wrong for Standard (expects 960)
        let registry = make_registry_with_entry(&dir.path, entry, Some(bytes));
        assert_eq!(
            validate_deepfilternet3_artifact(&registry, DeepFilterNet3Variant::Standard, true),
            Err(NeuralNsError::ModelMetadataMismatch(
                "lookahead_samples does not match DeepFilterNet3 variant"
            ))
        );
    }

    #[test]
    fn outer_capture_pipeline_watchdog_downgrades_neural_ns_engine() {
        let mut engine = NeuralNsEngine::new(NeuralNsConfig::default());
        engine.set_rnnoise_backend(Box::new(MockNsBackend::new(
            NeuralNsActiveBackend::Rnnoise,
            "mock-rnnoise",
            0.5,
            0,
        )));
        engine.install_primary_backend(
            Box::new(MockNsBackend::new(
                NeuralNsActiveBackend::DeepFilterNet3(DeepFilterNet3Variant::Standard),
                "mock-dfn3",
                0.25,
                960,
            )),
            Some(DEEPFILTERNET3_STANDARD_MODEL_ID.to_string()),
        );

        let cfg = CapturePipelineConfig {
            requested_tier: VoiceEnhancementTier::StudioAi,
            post_vad_agc_enabled: false,
            linear_aec_active: true,
            ..Default::default()
        };
        let (handle, mut processor) = CaptureDspProcessor::new(cfg, engine);
        let input = [0.8_f32; CAPTURE_FRAME_SAMPLES];
        let mut output = [0.0_f32; CAPTURE_FRAME_SAMPLES];

        for _ in 0..DEFAULT_RTF_CONSECUTIVE_FRAMES {
            assert_eq!(handle.push_capture_f32(&input), CAPTURE_FRAME_SAMPLES);
            assert!(processor.process_next_frame_with_duration(Duration::from_micros(6_500)));
            assert_eq!(handle.pop_processed_f32(&mut output), CAPTURE_FRAME_SAMPLES);
        }

        // Outer watchdog stepped down StudioAi -> Fallback.
        assert_eq!(
            handle.telemetry().active_tier,
            VoiceEnhancementTier::Fallback
        );

        // Next frame passes Fallback to NeuralNsEngine, switching to RNNoise.
        assert_eq!(handle.push_capture_f32(&input), CAPTURE_FRAME_SAMPLES);
        assert!(processor.process_next_frame_with_duration(Duration::from_micros(1_000)));
        assert_eq!(handle.pop_processed_f32(&mut output), CAPTURE_FRAME_SAMPLES);

        assert_eq!(
            processor.stage().status().active_backend,
            NeuralNsActiveBackend::Rnnoise
        );
        assert!((output[100] - 0.4).abs() < 0.01);
    }

    #[test]
    fn adversarial_nan_inf_subnormal_and_clamp_sanitization() {
        let mut engine = NeuralNsEngine::new(NeuralNsConfig::default());
        let mut poison_primary = MockNsBackend::new(
            NeuralNsActiveBackend::DeepFilterNet3(DeepFilterNet3Variant::Standard),
            "poison-dfn3",
            1.0,
            960,
        );
        poison_primary.emit_poison = true;
        engine.install_primary_backend(
            Box::new(poison_primary),
            Some(DEEPFILTERNET3_STANDARD_MODEL_ID.to_string()),
        );

        let mut frame = [0.2_f32; CAPTURE_FRAME_SAMPLES];
        frame[0] = f32::NAN;
        frame[1] = f32::INFINITY;
        frame[2] = f32::NEG_INFINITY;
        frame[3] = f32::from_bits(1);
        frame[4] = 3.5;
        frame[5] = -3.5;

        let out = engine
            .process_frame_with_duration(
                VoiceEnhancementTier::StudioAi,
                &mut frame,
                None,
                true,
                f32::INFINITY,
                Duration::from_micros(1_000),
            )
            .expect("poisoned frame sanitized");

        assert_eq!(out.p_target, 0.0);
        assert!(frame
            .iter()
            .all(|&s| s.is_finite() && !s.is_subnormal() && s.abs() <= 1.0));
        assert_eq!(frame[0], 0.0);
        assert_eq!(frame[1], 0.0);
        assert_eq!(frame[2], 0.0);
        assert_eq!(frame[3], 0.0);
        assert_eq!(frame[4], 1.0);
        assert!(engine.status().sanitized_sample_count >= 6);
    }

    #[test]
    fn snr_delta_and_rtf_helper_math_is_accurate() {
        let n = CAPTURE_FRAME_SAMPLES;
        let clean: Vec<f32> = (0..n)
            .map(|i| 0.5 * (2.0 * std::f32::consts::PI * (i as f32) / 48.0).sin())
            .collect();
        let noisy: Vec<f32> = clean
            .iter()
            .enumerate()
            .map(|(i, &s)| s + if i % 2 == 0 { 0.15 } else { -0.15 })
            .collect();
        let processed: Vec<f32> = clean
            .iter()
            .enumerate()
            .map(|(i, &s)| s + if i % 2 == 0 { 0.03 } else { -0.03 })
            .collect();

        let snr_noisy = compute_snr_db(&clean, &noisy);
        let snr_proc = compute_snr_db(&clean, &processed);
        let delta = compute_snr_delta_db(&clean, &noisy, &processed);
        assert!(snr_proc > snr_noisy + 10.0);
        assert!((delta - (snr_proc - snr_noisy)).abs() < 1e-4);

        // Edge cases stay finite.
        assert_eq!(compute_snr_db(&[], &[]), 0.0);
        assert_eq!(compute_snr_db(&clean, &clean), SNR_CEILING_DB);
        assert_eq!(compute_rms(&[f32::NAN, f32::INFINITY]), 0.0);

        let rtf = compute_rtf(Duration::from_micros(2_500), 480, 48_000);
        assert!((rtf - 0.25).abs() < 1e-4);
        assert_eq!(compute_rtf(Duration::from_millis(5), 0, 48_000), 0.0);

        let mut backend = PassthroughFallbackBackend::new();
        let frame_refs = [&clean[..], &noisy[..]];
        let report = benchmark_backend_rtf(&mut backend, &frame_refs, DEFAULT_RTF_THRESHOLD);
        assert_eq!(report.frame_count, 2);
        assert!(report.mean_rtf.is_finite() && report.mean_rtf >= 0.0);
        assert!(report.max_rtf >= report.mean_rtf);
    }

    #[cfg(feature = "neural-ns-rnnoise")]
    #[test]
    fn rnnoise_feature_backend_processes_cleanly() {
        let engine = NeuralNsEngine::new(NeuralNsConfig::default());
        assert_eq!(
            engine.status().active_backend,
            NeuralNsActiveBackend::Rnnoise
        );
        assert_eq!(
            engine.status().model_id.as_deref(),
            Some(RNNOISE_BUILTIN_MODEL_ID)
        );
    }

    /// Speech-like signal: a glottal pulse train through three formant
    /// resonators, in 400 ms syllables separated by 400 ms pauses.
    #[cfg(feature = "neural-ns-rnnoise")]
    fn synthetic_speech(samples: usize) -> Vec<f32> {
        let rate = CAPTURE_SAMPLE_RATE_HZ as f32;
        let mut phase = 0.0_f32;
        let mut formants = [(700.0, 80.0), (1_220.0, 90.0), (2_600.0, 120.0)].map(|(f, bw)| {
            let r = (-std::f32::consts::PI * bw / rate).exp();
            let a1 = 2.0 * r * (std::f32::consts::TAU * f / rate).cos();
            (a1, -r * r, 1.0 - r, 0.0_f32, 0.0_f32)
        });
        (0..samples)
            .map(|n| {
                let t = n as f32 / rate;
                phase += (125.0 + 20.0 * (std::f32::consts::TAU * 2.1 * t).sin()) / rate;
                let pulse = if phase >= 1.0 {
                    phase -= 1.0;
                    1.0
                } else {
                    0.0
                };
                let voiced: f32 = formants
                    .iter_mut()
                    .map(|(a1, a2, gain, y1, y2)| {
                        let y = *gain * pulse + *a1 * *y1 + *a2 * *y2;
                        (*y2, *y1) = (*y1, y);
                        y
                    })
                    .sum();
                let syllable = t % 0.8;
                if syllable < 0.4 {
                    3.0 * voiced * (std::f32::consts::PI * syllable / 0.4).sin().sqrt()
                } else {
                    0.0
                }
            })
            .collect()
    }

    #[cfg(feature = "neural-ns-rnnoise")]
    #[test]
    fn rnnoise_reduces_stationary_noise_and_preserves_speech_level() {
        let rate = CAPTURE_SAMPLE_RATE_HZ as usize;
        let speech = synthetic_speech(rate * 8);
        let mut seed = 0x1234_5678_u32;
        let noisy: Vec<f32> = speech
            .iter()
            .map(|s| {
                seed ^= seed << 13;
                seed ^= seed >> 17;
                seed ^= seed << 5;
                s + 0.01 * (seed as f32 / u32::MAX as f32 * 2.0 - 1.0)
            })
            .collect();

        let mut backend = RnnoiseFallbackBackend::new();
        let mut output = noisy.clone();
        for hop in output.chunks_mut(CAPTURE_FRAME_SAMPLES) {
            backend.process_hop(hop).expect("rnnoise hop");
        }

        // Compare the output with the input one hop earlier, after a two-second
        // warm-up. Pauses skip the 100 ms where RNNoise lets speech ring out.
        let (mut pause, mut voiced) = ((Vec::new(), Vec::new()), (Vec::new(), Vec::new()));
        for (n, &processed) in output.iter().enumerate().skip(rate * 2) {
            let source = n - CAPTURE_FRAME_SAMPLES;
            let syllable_ms = (source * 1_000 / rate) % 800;
            let bucket = match syllable_ms {
                50..=350 => &mut voiced,
                500..=780 => &mut pause,
                _ => continue,
            };
            bucket.0.push(noisy[source]);
            bucket.1.push(processed);
        }
        let change_db = |(before, after): &(Vec<f32>, Vec<f32>)| {
            20.0 * (compute_rms(after) / compute_rms(before)).log10()
        };
        let (noise_db, speech_db) = (change_db(&pause), change_db(&voiced));
        println!("noise {noise_db:.1} dB, speech {speech_db:.1} dB");
        assert!(noise_db <= -10.0, "noise changed by {noise_db:.1} dB");
        assert!(speech_db.abs() < 3.0, "speech changed by {speech_db:.1} dB");
    }

    #[cfg(feature = "neural-ns-rnnoise")]
    #[test]
    fn rnnoise_attenuation_limit_of_zero_returns_the_input_one_hop_later() {
        let mut backend = RnnoiseFallbackBackend::new();
        backend.apply_config(&NeuralNsConfig {
            attenuation_limit_db: 0.0,
            ..NeuralNsConfig::default()
        });
        let input = synthetic_speech(CAPTURE_FRAME_SAMPLES * 20);
        let mut output = input.clone();
        for hop in output.chunks_mut(CAPTURE_FRAME_SAMPLES) {
            backend.process_hop(hop).expect("rnnoise hop");
        }
        for (out, source) in output[CAPTURE_FRAME_SAMPLES..].iter().zip(&input) {
            assert!((out - source).abs() < 1.0e-4);
        }
    }
}
