//! Optional feature-gated Neural Residual Acoustic Echo Suppressor (AES).
//!
//! Architecture contract (ADR 0006, Issue #447):
//! - Runs strictly downstream of linear adaptive AEC (WebRTC AEC3 / Apple
//!   VoiceProcessingIO / Android AEC) when `linear_aec_active == true`, a
//!   far-end playout reference frame is present, and Hi-Res / music mode is off.
//! - Active only under [`VoiceEnhancementTier::VoiceIsolationProTse`] (L2b/Pro).
//!   Any other tier, missing far-end ref, inactive linear AEC, or Hi-Res mode
//!   cleanly bypasses to dry audio without blocking or allocating.
//! - Resolves model artifacts on demand via [`mumbo_core::model_registry::ModelRegistry`]
//!   with SHA-256 verification and strictly redacted error codes (never echoes
//!   raw home paths or URLs).
//! - Falls back seamlessly to [`PassthroughAesFallback`] when the optional
//!   `neural-aes-onnx` Cargo feature is disabled, weights are absent, the backend
//!   reports an error, or sustained inference exceeds `rtf_degrade_threshold`
//!   over `rtf_degrade_window` consecutive hops.
//! - Hot-degrade transitions apply a preallocated raised-cosine crossfade tail
//!   to avoid audible clicks or frame drops.
//! - All audio inputs and outputs sanitize `NaN` / `±Inf` -> `0.0`, flush
//!   subnormals (`|x| < 1e-20` -> `0.0`), and clamp strictly to `[-1.0, 1.0]`.
//! - The audio callback / `process_frame` path is strictly lock-free,
//!   zero-allocation, and performs zero file or network I/O.

use std::f32::consts::PI;
use std::fmt;
use std::path::{Path, PathBuf};
use std::time::{Duration, Instant};

use mumbo_core::model_registry::{is_valid_model_id, ModelRegistry, ModelRegistryError, ModelTier};
use serde::{Deserialize, Serialize};

use crate::capture_pipeline::{
    CaptureDspStage, CaptureStageError, CaptureStageOutput, VoiceEnhancementTier,
    CAPTURE_FRAME_DURATION_US, CAPTURE_FRAME_SAMPLES, DEFAULT_RTF_CONSECUTIVE_FRAMES,
    DEFAULT_RTF_THRESHOLD,
};
use crate::ActiveAecMode;

/// Derives `linear_aec_active` for [`NeuralAesStage`] from a truthful
/// [`ActiveAecMode`] rather than `PlatformAudio::active_aec_type()`.
///
/// Returns `false` when [`ActiveAecMode::None`] (`music_hifi`, `hi_res_audio`,
/// or user-disabled AEC), and `true` when linear adaptive echo cancellation
/// ([`ActiveAecMode::SoftwareAec3`] or [`ActiveAecMode::Hardware`]) is active.
#[inline]
pub fn is_linear_aec_eligible(active_aec: ActiveAecMode) -> bool {
    active_aec != ActiveAecMode::None
}

/// Canonical ADR 0006 model ID for the optional neural residual AES model.
pub const DEFAULT_NEURAL_AES_MODEL_ID: &str = "neural.aes.residual.v1";
/// Default maximum residual suppression attenuation cap in dB.
pub const DEFAULT_AES_MAX_ATTENUATION_DB: f32 = 24.0;
/// Maximum allowed attenuation cap in dB.
pub const MAX_AES_ATTENUATION_DB: f32 = 60.0;
/// Default wet/dry blend (`1.0` = fully processed output).
pub const DEFAULT_AES_DRY_WET_MIX: f32 = 1.0;
/// Default raised-cosine crossfade length in samples (480 = 10 ms at 48 kHz).
pub const DEFAULT_AES_CROSSFADE_SAMPLES: usize = CAPTURE_FRAME_SAMPLES;
/// Default EMA smoothing factor for stage-local RTF telemetry.
pub const DEFAULT_AES_RTF_EMA_ALPHA: f32 = 0.2;
/// Subnormal flush threshold matching `dsp.rs`, `lufs_agc.rs`, and `capture_pipeline.rs`.
const DENORMAL_THRESHOLD: f32 = 1.0e-20;
/// Trailing window size (in samples) for estimating end-of-frame active gain.
const GAIN_ESTIMATE_WINDOW_SAMPLES: usize = 64;
/// Minimum mean-square energy floor for reliable active-gain ratio estimation.
const MIN_GAIN_ENERGY_FLOOR: f32 = 1.0e-8;
/// Whether the optional `neural-aes-onnx` Cargo feature was enabled at compile time.
pub const NEURAL_AES_ONNX_FEATURE_ENABLED: bool = cfg!(feature = "neural-aes-onnx");

#[inline]
fn sanitize_audio_sample(sample: f32) -> (f32, bool) {
    if !sample.is_finite() {
        return (0.0, true);
    }
    if sample.abs() < DENORMAL_THRESHOLD {
        return (0.0, sample != 0.0);
    }
    let clamped = sample.clamp(-1.0, 1.0);
    (clamped, clamped != sample)
}

#[inline]
fn sanitize_slice_in_place(buf: &mut [f32]) -> u64 {
    let mut sanitized_count = 0_u64;
    for sample in buf.iter_mut() {
        let (clean, changed) = sanitize_audio_sample(*sample);
        *sample = clean;
        if changed {
            sanitized_count += 1;
        }
    }
    sanitized_count
}

#[inline]
fn sanitize_copy(src: &[f32], dst: &mut [f32]) -> u64 {
    let mut sanitized_count = 0_u64;
    for (out, &inp) in dst.iter_mut().zip(src.iter()) {
        let (clean, changed) = sanitize_audio_sample(inp);
        *out = clean;
        if changed {
            sanitized_count += 1;
        }
    }
    sanitized_count
}

#[inline]
fn db_to_linear_attenuation(max_attenuation_db: f32) -> f32 {
    if !max_attenuation_db.is_finite() {
        return 10.0_f32.powf(-DEFAULT_AES_MAX_ATTENUATION_DB / 20.0);
    }
    let clamped = max_attenuation_db.clamp(0.0, MAX_AES_ATTENUATION_DB);
    10.0_f32.powf(-clamped / 20.0)
}

#[inline]
fn sanitize_probability(p_target: f32) -> f32 {
    if p_target.is_finite() {
        p_target.clamp(0.0, 1.0)
    } else {
        0.0
    }
}

fn build_raised_cosine_curve(len: usize) -> Vec<f32> {
    if len == 0 {
        return Vec::new();
    }
    if len == 1 {
        return vec![0.5];
    }
    let denom = (len - 1) as f32;
    (0..len)
        .map(|i| {
            let t = i as f32 / denom;
            0.5 * (1.0 - (PI * t).cos())
        })
        .collect()
}

/// Strictly redacted error type for neural residual AES operations.
///
/// Messages never include raw user home paths, URLs, credentials, or PCM data.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum NeuralAesError {
    InvalidModelId,
    IncompatibleModel,
    ModelUnavailable(&'static str),
    BackendFailed(&'static str),
    InvalidFrameLength { expected: usize, actual: usize },
    FarEndRefMissing,
}

impl NeuralAesError {
    pub fn code(&self) -> &'static str {
        match self {
            Self::InvalidModelId => "invalid_model_id",
            Self::IncompatibleModel => "incompatible_model",
            Self::ModelUnavailable(code) => code,
            Self::BackendFailed(code) => code,
            Self::InvalidFrameLength { .. } => "invalid_frame_length",
            Self::FarEndRefMissing => "far_end_ref_missing",
        }
    }
}

impl fmt::Display for NeuralAesError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            Self::InvalidModelId => f.write_str("neural AES model ID is invalid"),
            Self::IncompatibleModel => {
                f.write_str("model entry does not match neural_aes tier and far-end requirement")
            }
            Self::ModelUnavailable(code) => write!(f, "neural AES model unavailable: {code}"),
            Self::BackendFailed(code) => write!(f, "neural AES backend error: {code}"),
            Self::InvalidFrameLength { expected, actual } => {
                write!(f, "invalid frame length: expected {expected}, got {actual}")
            }
            Self::FarEndRefMissing => f.write_str("far-end playout reference is missing"),
        }
    }
}

impl std::error::Error for NeuralAesError {}

/// Resolves and optionally SHA-256-verifies a neural AES model artifact via
/// [`ModelRegistry`] without mutating LRU metadata or leaking filesystem paths.
pub fn resolve_verified_aes_model_path(
    registry: &ModelRegistry,
    model_id: &str,
    verify_checksum: bool,
) -> Result<PathBuf, NeuralAesError> {
    if !is_valid_model_id(model_id) {
        return Err(NeuralAesError::InvalidModelId);
    }
    if let Some(entry) = registry.get_entry(model_id) {
        if entry.tier != ModelTier::NeuralAes || !entry.capabilities.requires_far_end_ref {
            return Err(NeuralAesError::IncompatibleModel);
        }
    }
    registry
        .resolved_model_path_readonly(model_id, verify_checksum)
        .map_err(|err| match err {
            ModelRegistryError::PathTraversal => NeuralAesError::InvalidModelId,
            other => NeuralAesError::ModelUnavailable(other.code()),
        })
}

/// Configuration for [`NeuralAesStage`].
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct NeuralAesConfig {
    /// Canonical model identifier looked up in [`ModelRegistry`].
    pub model_id: String,
    /// Processing frame length in 48 kHz mono samples (default `480` = 10 ms).
    pub frame_samples: usize,
    /// Maximum attenuation cap in dB (`0.0..=60.0`, default `24.0`).
    pub max_attenuation_db: f32,
    /// Dry/wet mix (`0.0` = fully dry, `1.0` = fully wet, default `1.0`).
    pub dry_wet_mix: f32,
    /// Real-Time Factor threshold above which consecutive hops count toward
    /// hot-degrade (default `0.5`, matching ADR 0006 §6).
    pub rtf_degrade_threshold: f32,
    /// Consecutive high-RTF hops required before hot-degrading to passthrough
    /// (default `5` hops = 50 ms).
    pub rtf_degrade_window: u32,
    /// Expected duration of one hop in microseconds (default `10_000` us).
    pub frame_duration_us: u64,
    /// Preallocated raised-cosine crossfade tail length in samples
    /// (default `480` = 10 ms at 48 kHz).
    pub crossfade_samples: usize,
    /// Optional Hi-Res / music mode bypass flag (strictly disables neural AES).
    pub hi_res_bypass: bool,
}

impl Default for NeuralAesConfig {
    fn default() -> Self {
        Self {
            model_id: DEFAULT_NEURAL_AES_MODEL_ID.to_string(),
            frame_samples: CAPTURE_FRAME_SAMPLES,
            max_attenuation_db: DEFAULT_AES_MAX_ATTENUATION_DB,
            dry_wet_mix: DEFAULT_AES_DRY_WET_MIX,
            rtf_degrade_threshold: DEFAULT_RTF_THRESHOLD,
            rtf_degrade_window: DEFAULT_RTF_CONSECUTIVE_FRAMES,
            frame_duration_us: CAPTURE_FRAME_DURATION_US,
            crossfade_samples: DEFAULT_AES_CROSSFADE_SAMPLES,
            hi_res_bypass: false,
        }
    }
}

impl NeuralAesConfig {
    /// Returns a sanitized copy with finite, bounded parameters.
    pub fn sanitized(&self) -> Self {
        let model_id = if is_valid_model_id(&self.model_id) {
            self.model_id.clone()
        } else {
            DEFAULT_NEURAL_AES_MODEL_ID.to_string()
        };
        let frame_samples = self.frame_samples.max(1);
        let max_attenuation_db = if self.max_attenuation_db.is_finite() {
            self.max_attenuation_db.clamp(0.0, MAX_AES_ATTENUATION_DB)
        } else {
            DEFAULT_AES_MAX_ATTENUATION_DB
        };
        let dry_wet_mix = if self.dry_wet_mix.is_finite() {
            self.dry_wet_mix.clamp(0.0, 1.0)
        } else {
            DEFAULT_AES_DRY_WET_MIX
        };
        let rtf_degrade_threshold =
            if self.rtf_degrade_threshold.is_finite() && self.rtf_degrade_threshold > 0.0 {
                self.rtf_degrade_threshold
            } else {
                DEFAULT_RTF_THRESHOLD
            };
        let rtf_degrade_window = self.rtf_degrade_window.max(1);
        let frame_duration_us = self.frame_duration_us.max(1);
        let crossfade_samples = self.crossfade_samples;

        Self {
            model_id,
            frame_samples,
            max_attenuation_db,
            dry_wet_mix,
            rtf_degrade_threshold,
            rtf_degrade_window,
            frame_duration_us,
            crossfade_samples,
            hi_res_bypass: self.hi_res_bypass,
        }
    }

    /// Returns the linear minimum gain corresponding to `max_attenuation_db`.
    pub fn min_attenuation_gain(&self) -> f32 {
        db_to_linear_attenuation(self.max_attenuation_db)
    }

    /// Validates whether `model_id` satisfies `mumbo_core::model_registry` rules.
    pub fn is_model_id_valid(&self) -> bool {
        is_valid_model_id(&self.model_id)
    }
}

/// Reason why [`NeuralAesStage`] bypassed neural residual echo suppression.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Default, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum AesBypassReason {
    #[default]
    None,
    LinearAecInactive,
    FarEndRefMissing,
    HiResMode,
    TierInactive,
    ModelUnavailable,
    Degraded,
}

/// Redacted runtime telemetry emitted by [`NeuralAesStage`].
///
/// Contains only scalar counters and status enums — never PCM or paths.
#[derive(Debug, Clone, Copy, PartialEq, Default, Serialize, Deserialize)]
pub struct NeuralAesTelemetry {
    pub frames_processed: u64,
    pub frames_suppressed: u64,
    pub frames_bypassed: u64,
    pub fallback_activations: u64,
    pub degrade_count: u64,
    pub sanitized_input_samples: u64,
    pub sanitized_output_samples: u64,
    pub active_backend_is_fallback: bool,
    pub last_bypass_reason: AesBypassReason,
    pub last_rtf: f32,
    pub rtf_ema: f32,
    pub crossfade_active: bool,
    pub model_verified: bool,
}

/// Pluggable backend interface for residual acoustic echo suppression.
///
/// Implementations run on the off-callback DSP worker and MUST remain
/// lock-free, allocation-free, and free of file or network I/O.
pub trait NeuralAesBackend: Send {
    /// Suppresses nonlinear residual echo using the aligned `(mic_frame, far_end_ref)`
    /// pair and writes the residual-suppressed signal into `out_frame`.
    ///
    /// All three slices are guaranteed to have equal length `frame_samples`.
    fn process_residual(
        &mut self,
        mic_frame: &[f32],
        far_end_ref: &[f32],
        out_frame: &mut [f32],
    ) -> Result<(), NeuralAesError>;

    /// Resets internal recurrent or filter-bank state on bypass or downgrade.
    fn reset(&mut self) {}

    /// Returns `true` when this backend is a zero-cost passthrough fallback.
    fn is_fallback(&self) -> bool {
        false
    }

    /// Returns a static redacted backend name for diagnostics.
    fn backend_name(&self) -> &'static str;
}

/// Zero-allocation offline CI fallback used when `neural-aes-onnx` is disabled,
/// model weights are absent, or runtime hot-degrade triggers.
#[derive(Debug, Clone, Copy, Default)]
pub struct PassthroughAesFallback;

impl NeuralAesBackend for PassthroughAesFallback {
    fn process_residual(
        &mut self,
        mic_frame: &[f32],
        _far_end_ref: &[f32],
        out_frame: &mut [f32],
    ) -> Result<(), NeuralAesError> {
        if mic_frame.len() != out_frame.len() {
            return Err(NeuralAesError::InvalidFrameLength {
                expected: mic_frame.len(),
                actual: out_frame.len(),
            });
        }
        let _ = sanitize_copy(mic_frame, out_frame);
        Ok(())
    }

    fn is_fallback(&self) -> bool {
        true
    }

    fn backend_name(&self) -> &'static str {
        "passthrough_aes_fallback"
    }
}

/// Optional feature-gated ONNX adapter seam (`--features neural-aes-onnx`).
///
/// Intentionally zero-C++-dependency until an approved ONNX Runtime loader is
/// packaged: verifies model presence and SHA-256 via [`ModelRegistry`] and
/// fails closed to [`PassthroughAesFallback`] when weights or runtime session
/// bindings are unavailable.
#[cfg(feature = "neural-aes-onnx")]
#[derive(Debug, Clone)]
pub struct OnnxNeuralAesAdapter {
    model_id: String,
    model_verified: bool,
}

#[cfg(feature = "neural-aes-onnx")]
impl OnnxNeuralAesAdapter {
    /// Validates a cataloged `neural_aes` model entry via [`ModelRegistry`].
    pub fn from_registry(
        registry: &ModelRegistry,
        model_id: &str,
        verify_checksum: bool,
    ) -> Result<Self, NeuralAesError> {
        let _verified_path = resolve_verified_aes_model_path(registry, model_id, verify_checksum)?;
        Ok(Self {
            model_id: model_id.to_string(),
            model_verified: true,
        })
    }

    pub fn model_id(&self) -> &str {
        &self.model_id
    }

    pub fn is_model_verified(&self) -> bool {
        self.model_verified
    }
}

#[cfg(feature = "neural-aes-onnx")]
impl NeuralAesBackend for OnnxNeuralAesAdapter {
    fn process_residual(
        &mut self,
        _mic_frame: &[f32],
        _far_end_ref: &[f32],
        _out_frame: &mut [f32],
    ) -> Result<(), NeuralAesError> {
        // Real ONNX Runtime session execution is intentionally excluded from
        // this dependency-free crate; fail closed so NeuralAesStage hot-degrades
        // cleanly to PassthroughAesFallback with crossfade continuity.
        Err(NeuralAesError::BackendFailed("onnx_runtime_unlinked"))
    }

    fn backend_name(&self) -> &'static str {
        "onnx_neural_aes_adapter"
    }
}

/// [`CaptureDspStage`] wrapper applying optional neural residual echo
/// suppression downstream of linear adaptive AEC with strict bypass guards,
/// RTF hot-degrade, and preallocated raised-cosine crossfade continuity.
pub struct NeuralAesStage<B: NeuralAesBackend = PassthroughAesFallback> {
    config: NeuralAesConfig,
    primary: Option<B>,
    fallback: PassthroughAesFallback,
    use_fallback: bool,
    model_verified: bool,

    // Preallocated scratch and crossfade buffers (zero allocations per frame).
    mic_buf: Vec<f32>,
    ref_buf: Vec<f32>,
    wet_buf: Vec<f32>,
    crossfade_curve: Vec<f32>,
    crossfade_tail: Vec<f32>,
    crossfade_pos: usize,
    crossfade_active: bool,
    crossfade_start_gain: f32,
    crossfade_start_offset: f32,

    // Active-frame boundary state for click-free hot-degrade transitions.
    was_active: bool,
    last_active_gain: f32,
    last_offset: f32,

    // Stage-local RTF degrade window state.
    consecutive_over_rtf: u32,
    ema_initialized: bool,
    rtf_ema: f32,
    last_rtf: f32,

    // Redacted telemetry counters.
    frames_processed: u64,
    frames_suppressed: u64,
    frames_bypassed: u64,
    fallback_activations: u64,
    degrade_count: u64,
    sanitized_input_samples: u64,
    sanitized_output_samples: u64,
    last_bypass_reason: AesBypassReason,
}

impl<B: NeuralAesBackend> NeuralAesStage<B> {
    /// Creates a new stage wrapping `backend` with preallocated scratch and
    /// crossfade buffers.
    pub fn new(config: NeuralAesConfig, backend: B) -> Self {
        let cfg = config.sanitized();
        let is_fallback = backend.is_fallback();
        let frame_samples = cfg.frame_samples;
        let crossfade_len = cfg.crossfade_samples;
        Self {
            config: cfg,
            primary: if is_fallback { None } else { Some(backend) },
            fallback: PassthroughAesFallback,
            use_fallback: is_fallback,
            model_verified: false,
            mic_buf: vec![0.0; frame_samples],
            ref_buf: vec![0.0; frame_samples],
            wet_buf: vec![0.0; frame_samples],
            crossfade_curve: build_raised_cosine_curve(crossfade_len),
            crossfade_tail: vec![0.0; crossfade_len],
            crossfade_pos: 0,
            crossfade_active: false,
            crossfade_start_gain: 1.0,
            crossfade_start_offset: 0.0,
            was_active: false,
            last_active_gain: 1.0,
            last_offset: 0.0,
            consecutive_over_rtf: 0,
            ema_initialized: false,
            rtf_ema: 0.0,
            last_rtf: 0.0,
            frames_processed: 0,
            frames_suppressed: 0,
            frames_bypassed: 0,
            fallback_activations: u64::from(is_fallback),
            degrade_count: 0,
            sanitized_input_samples: 0,
            sanitized_output_samples: 0,
            last_bypass_reason: if is_fallback {
                AesBypassReason::ModelUnavailable
            } else {
                AesBypassReason::None
            },
        }
    }

    /// Resolves and optionally SHA-256-verifies `config.model_id` via
    /// [`ModelRegistry`] before constructing the primary backend.
    ///
    /// If the model is absent, invalid, fails checksum verification, or backend
    /// initialization fails, the stage cleanly falls back to
    /// [`PassthroughAesFallback`] with `model_verified == false`.
    pub fn from_registry(
        config: NeuralAesConfig,
        registry: &ModelRegistry,
        verify_checksum: bool,
        build_backend: impl FnOnce(&Path) -> Result<B, NeuralAesError>,
    ) -> Self {
        let cfg = config.sanitized();
        let model_lookup = if !config.is_model_id_valid() {
            Err(NeuralAesError::InvalidModelId)
        } else {
            resolve_verified_aes_model_path(registry, &cfg.model_id, verify_checksum)
        };

        match model_lookup.and_then(|path| build_backend(&path)) {
            Ok(backend) => {
                let mut stage = Self::new(cfg, backend);
                stage.model_verified = !stage.use_fallback;
                stage
            }
            Err(_) => Self::unavailable_fallback(cfg),
        }
    }

    fn unavailable_fallback(cfg: NeuralAesConfig) -> Self {
        let frame_samples = cfg.frame_samples;
        let crossfade_len = cfg.crossfade_samples;
        Self {
            config: cfg,
            primary: None,
            fallback: PassthroughAesFallback,
            use_fallback: true,
            model_verified: false,
            mic_buf: vec![0.0; frame_samples],
            ref_buf: vec![0.0; frame_samples],
            wet_buf: vec![0.0; frame_samples],
            crossfade_curve: build_raised_cosine_curve(crossfade_len),
            crossfade_tail: vec![0.0; crossfade_len],
            crossfade_pos: 0,
            crossfade_active: false,
            crossfade_start_gain: 1.0,
            crossfade_start_offset: 0.0,
            was_active: false,
            last_active_gain: 1.0,
            last_offset: 0.0,
            consecutive_over_rtf: 0,
            ema_initialized: false,
            rtf_ema: 0.0,
            last_rtf: 0.0,
            frames_processed: 0,
            frames_suppressed: 0,
            frames_bypassed: 0,
            fallback_activations: 1,
            degrade_count: 0,
            sanitized_input_samples: 0,
            sanitized_output_samples: 0,
            last_bypass_reason: AesBypassReason::ModelUnavailable,
        }
    }

    pub fn config(&self) -> &NeuralAesConfig {
        &self.config
    }

    /// Enables or disables Hi-Res / music bypass mode without losing backend state.
    pub fn set_hi_res_bypass(&mut self, enabled: bool) {
        self.config.hi_res_bypass = enabled;
    }

    /// Updates dry/wet mix dynamically (`0.0..=1.0`, non-finite falls back to default).
    pub fn set_dry_wet_mix(&mut self, mix: f32) {
        self.config.dry_wet_mix = if mix.is_finite() {
            mix.clamp(0.0, 1.0)
        } else {
            DEFAULT_AES_DRY_WET_MIX
        };
    }

    /// Updates maximum attenuation cap dynamically in dB (`0.0..=60.0`).
    pub fn set_max_attenuation_db(&mut self, db: f32) {
        self.config.max_attenuation_db = if db.is_finite() {
            db.clamp(0.0, MAX_AES_ATTENUATION_DB)
        } else {
            DEFAULT_AES_MAX_ATTENUATION_DB
        };
    }

    /// Returns `true` when the stage is currently using [`PassthroughAesFallback`].
    pub fn is_using_fallback(&self) -> bool {
        self.use_fallback || self.primary.is_none()
    }

    /// Returns the static identifier of the currently active backend.
    pub fn active_backend_name(&self) -> &'static str {
        if self.use_fallback {
            self.fallback.backend_name()
        } else if let Some(primary) = &self.primary {
            primary.backend_name()
        } else {
            self.fallback.backend_name()
        }
    }

    /// Explicitly retries the primary backend if one is loaded.
    pub fn retry_primary(&mut self) {
        if self.primary.is_some() {
            self.use_fallback = false;
            self.consecutive_over_rtf = 0;
            self.last_bypass_reason = AesBypassReason::None;
        }
    }

    /// Returns a redacted snapshot of runtime telemetry and counters.
    pub fn telemetry(&self) -> NeuralAesTelemetry {
        NeuralAesTelemetry {
            frames_processed: self.frames_processed,
            frames_suppressed: self.frames_suppressed,
            frames_bypassed: self.frames_bypassed,
            fallback_activations: self.fallback_activations,
            degrade_count: self.degrade_count,
            sanitized_input_samples: self.sanitized_input_samples,
            sanitized_output_samples: self.sanitized_output_samples,
            active_backend_is_fallback: self.is_using_fallback(),
            last_bypass_reason: self.last_bypass_reason,
            last_rtf: self.last_rtf,
            rtf_ema: self.rtf_ema,
            crossfade_active: self.crossfade_active,
            model_verified: self.model_verified,
        }
    }

    /// Deterministic processing entrypoint accepting an explicit `simulated_duration`
    /// so offline unit tests can exercise the `rtf_degrade_window` without sleeps.
    pub fn process_frame_with_duration(
        &mut self,
        tier: VoiceEnhancementTier,
        frame: &mut [f32],
        far_end_ref: Option<&[f32]>,
        linear_aec_active: bool,
        p_target: f32,
        simulated_duration: Option<Duration>,
    ) -> Result<CaptureStageOutput, CaptureStageError> {
        let out_p = sanitize_probability(p_target);
        if frame.is_empty() {
            return Ok(CaptureStageOutput { p_target: out_p });
        }

        let n = frame.len();
        if n != self.config.frame_samples {
            // Still sanitize output slice before surfacing frame-size mismatch.
            self.sanitized_input_samples += sanitize_slice_in_place(frame);
            return Err(CaptureStageError::new(format!(
                "neural AES expected {}-sample frame, got {n}",
                self.config.frame_samples
            )));
        }

        self.frames_processed += 1;

        // Always sanitize incoming capture samples into the preallocated dry buffer.
        let in_sanitized = sanitize_copy(frame, &mut self.mic_buf[..n]);
        self.sanitized_input_samples += in_sanitized;

        // Enforce strict ADR 0006 bypass guardrails in deterministic priority order.
        let bypass_reason = if self.config.hi_res_bypass {
            Some(AesBypassReason::HiResMode)
        } else if tier != VoiceEnhancementTier::VoiceIsolationProTse {
            Some(AesBypassReason::TierInactive)
        } else if !linear_aec_active {
            Some(AesBypassReason::LinearAecInactive)
        } else {
            match far_end_ref {
                Some(ref_slice) if ref_slice.len() >= n => None,
                _ => Some(AesBypassReason::FarEndRefMissing),
            }
        };

        if let Some(reason) = bypass_reason {
            self.enter_bypass(reason, frame, n);
            return Ok(CaptureStageOutput { p_target: out_p });
        }

        // Fallback path (disabled feature, missing model, or previously hot-degraded).
        if self.use_fallback || self.primary.is_none() {
            let reason = if self.degrade_count > 0 {
                AesBypassReason::Degraded
            } else {
                AesBypassReason::ModelUnavailable
            };
            self.enter_bypass(reason, frame, n);
            return Ok(CaptureStageOutput { p_target: out_p });
        }

        // Sanitize aligned far-end playout reference into preallocated scratch buffer.
        let far_slice = far_end_ref.expect("checked far_end_ref length above");
        self.sanitized_input_samples += sanitize_copy(&far_slice[..n], &mut self.ref_buf[..n]);

        let start = Instant::now();
        let backend_res = self
            .primary
            .as_mut()
            .expect("checked primary is_some above")
            .process_residual(
                &self.mic_buf[..n],
                &self.ref_buf[..n],
                &mut self.wet_buf[..n],
            );
        let elapsed = simulated_duration.unwrap_or_else(|| start.elapsed());

        if backend_res.is_err() {
            self.trigger_hot_degrade(frame, n);
            return Ok(CaptureStageOutput { p_target: out_p });
        }

        // Sanitize backend output, enforce attenuation cap, and apply dry/wet mix.
        self.sanitized_output_samples += sanitize_slice_in_place(&mut self.wet_buf[..n]);
        let min_gain = self.config.min_attenuation_gain();
        let wet_mix = self.config.dry_wet_mix;
        let dry_mix = 1.0 - wet_mix;

        for i in 0..n {
            let dry = self.mic_buf[i];
            let wet = self.wet_buf[i];
            // Linear attenuation floor preserves polarity and guarantees exact
            // -max_attenuation_db when wet == 0 and 0 dB transparency when wet == dry.
            let capped_wet = dry * min_gain + wet * (1.0 - min_gain);
            let blended = dry * dry_mix + capped_wet * wet_mix;
            let (clean, changed) = sanitize_audio_sample(blended);
            if changed {
                self.sanitized_output_samples += 1;
            }
            frame[i] = clean;
        }

        self.capture_active_boundary(n, frame);
        self.frames_suppressed += 1;
        self.last_bypass_reason = AesBypassReason::None;

        // Track RTF and hot-degrade on sustained overrun over rtf_degrade_window.
        let rtf = self.observe_duration(elapsed);
        if rtf > self.config.rtf_degrade_threshold {
            self.consecutive_over_rtf = self.consecutive_over_rtf.saturating_add(1);
            if self.consecutive_over_rtf >= self.config.rtf_degrade_window {
                self.consecutive_over_rtf = 0;
                self.use_fallback = true;
                self.degrade_count += 1;
                self.fallback_activations += 1;
                self.last_bypass_reason = AesBypassReason::Degraded;
                if let Some(primary) = self.primary.as_mut() {
                    primary.reset();
                }
                self.fallback.reset();
                self.start_crossfade();
                self.was_active = false;
            }
        } else {
            self.consecutive_over_rtf = 0;
        }

        Ok(CaptureStageOutput { p_target: out_p })
    }

    fn enter_bypass(&mut self, reason: AesBypassReason, frame: &mut [f32], n: usize) {
        if self.was_active {
            if let Some(primary) = self.primary.as_mut() {
                primary.reset();
            }
            self.start_crossfade();
            self.was_active = false;
        }
        self.consecutive_over_rtf = 0;

        // Write clean sanitized dry signal via zero-alloc fallback.
        let _ = self
            .fallback
            .process_residual(&self.mic_buf[..n], &[], frame);

        // Apply any in-progress raised-cosine crossfade tail without allocations.
        self.apply_crossfade_if_active(frame, n);

        self.frames_bypassed += 1;
        self.last_bypass_reason = reason;
    }

    fn trigger_hot_degrade(&mut self, frame: &mut [f32], n: usize) {
        self.use_fallback = true;
        self.degrade_count += 1;
        self.fallback_activations += 1;
        self.consecutive_over_rtf = 0;
        if let Some(primary) = self.primary.as_mut() {
            primary.reset();
        }
        self.fallback.reset();

        if self.was_active {
            self.start_crossfade();
            self.was_active = false;
        }

        let _ = self
            .fallback
            .process_residual(&self.mic_buf[..n], &[], frame);
        self.apply_crossfade_if_active(frame, n);

        self.frames_bypassed += 1;
        self.last_bypass_reason = AesBypassReason::Degraded;
    }

    fn capture_active_boundary(&mut self, n: usize, out_frame: &[f32]) {
        let win = GAIN_ESTIMATE_WINDOW_SAMPLES.min(n);
        let start = n - win;
        let mut dry_sq = 0.0_f32;
        let mut wet_sq = 0.0_f32;
        for i in start..n {
            let d = self.mic_buf[i];
            let w = out_frame[i];
            dry_sq += d * d;
            wet_sq += w * w;
        }

        let active_gain = if dry_sq > MIN_GAIN_ENERGY_FLOOR {
            (wet_sq / dry_sq).sqrt().clamp(0.0, 1.0)
        } else if wet_sq <= MIN_GAIN_ENERGY_FLOOR {
            1.0
        } else {
            0.0
        };

        let last_dry = self.mic_buf[n - 1];
        let last_wet = out_frame[n - 1];
        let (offset, _) = sanitize_audio_sample(last_wet - active_gain * last_dry);

        self.last_active_gain = active_gain;
        self.last_offset = offset;
        self.was_active = true;
        self.crossfade_active = false;
        self.crossfade_pos = 0;

        // Copy trailing active output into the preallocated tail buffer.
        let tail_cap = self.crossfade_tail.len();
        if tail_cap > 0 {
            if n >= tail_cap {
                self.crossfade_tail
                    .copy_from_slice(&out_frame[n - tail_cap..n]);
            } else {
                self.crossfade_tail.copy_within(n..tail_cap, 0);
                self.crossfade_tail[tail_cap - n..tail_cap].copy_from_slice(out_frame);
            }
        }
    }

    fn start_crossfade(&mut self) {
        if self.crossfade_curve.is_empty() {
            self.crossfade_active = false;
            self.crossfade_pos = 0;
            return;
        }
        self.crossfade_active = true;
        self.crossfade_pos = 0;
        self.crossfade_start_gain = self.last_active_gain;
        self.crossfade_start_offset = self.last_offset;
    }

    fn apply_crossfade_if_active(&mut self, frame: &mut [f32], n: usize) {
        if !self.crossfade_active {
            return;
        }
        let curve_len = self.crossfade_curve.len();
        for i in 0..n {
            if self.crossfade_pos >= curve_len {
                self.crossfade_active = false;
                break;
            }
            let alpha = self.crossfade_curve[self.crossfade_pos];
            let dry = self.mic_buf[i];
            let gain = self.crossfade_start_gain + alpha * (1.0 - self.crossfade_start_gain);
            let offset = (1.0 - alpha) * self.crossfade_start_offset;
            let (clean, changed) = sanitize_audio_sample(offset + gain * dry);
            if changed {
                self.sanitized_output_samples += 1;
            }
            frame[i] = clean;
            self.crossfade_pos += 1;
        }
        if self.crossfade_pos >= curve_len {
            self.crossfade_active = false;
        }
    }

    fn observe_duration(&mut self, duration: Duration) -> f32 {
        let frame_secs = self.config.frame_duration_us as f64 / 1_000_000.0;
        let raw_rtf = (duration.as_secs_f64() / frame_secs) as f32;
        let rtf = if raw_rtf.is_finite() && raw_rtf >= 0.0 {
            raw_rtf
        } else {
            0.0
        };
        self.last_rtf = rtf;
        if !self.ema_initialized {
            self.rtf_ema = rtf;
            self.ema_initialized = true;
        } else {
            self.rtf_ema += DEFAULT_AES_RTF_EMA_ALPHA * (rtf - self.rtf_ema);
        }
        rtf
    }

    #[cfg(test)]
    fn buffer_layout(&self) -> [(usize, usize); 5] {
        [
            (self.mic_buf.as_ptr() as usize, self.mic_buf.capacity()),
            (self.ref_buf.as_ptr() as usize, self.ref_buf.capacity()),
            (self.wet_buf.as_ptr() as usize, self.wet_buf.capacity()),
            (
                self.crossfade_curve.as_ptr() as usize,
                self.crossfade_curve.capacity(),
            ),
            (
                self.crossfade_tail.as_ptr() as usize,
                self.crossfade_tail.capacity(),
            ),
        ]
    }
}

impl NeuralAesStage<PassthroughAesFallback> {
    /// Creates a zero-allocation offline passthrough stage.
    pub fn passthrough(config: NeuralAesConfig) -> Self {
        Self::new(config, PassthroughAesFallback)
    }
}

impl<B: NeuralAesBackend> CaptureDspStage for NeuralAesStage<B> {
    fn process_frame(
        &mut self,
        tier: VoiceEnhancementTier,
        frame: &mut [f32],
        far_end_ref: Option<&[f32]>,
        linear_aec_active: bool,
        p_target: f32,
    ) -> Result<CaptureStageOutput, CaptureStageError> {
        self.process_frame_with_duration(
            tier,
            frame,
            far_end_ref,
            linear_aec_active,
            p_target,
            None,
        )
    }

    fn reset(&mut self) {
        if let Some(primary) = self.primary.as_mut() {
            primary.reset();
        }
        self.fallback.reset();
        self.crossfade_active = false;
        self.crossfade_pos = 0;
        self.crossfade_start_gain = 1.0;
        self.crossfade_start_offset = 0.0;
        self.was_active = false;
        self.last_active_gain = 1.0;
        self.last_offset = 0.0;
        self.consecutive_over_rtf = 0;
        self.crossfade_tail.fill(0.0);
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use mumbo_core::model_registry::{
        sha256_hex, ModelCapabilities, ModelEntry, ModelFormat, ModelManifest, ModelRuntime,
    };
    use std::fs;
    use std::time::{SystemTime, UNIX_EPOCH};

    const FRAME_LEN: usize = CAPTURE_FRAME_SAMPLES;

    struct SimulatedEchoSuppressor {
        suppression_gain: f32,
        calls: usize,
        resets: usize,
        fail_next: bool,
        inject_non_finite: bool,
    }

    impl SimulatedEchoSuppressor {
        fn new(suppression_gain: f32) -> Self {
            Self {
                suppression_gain,
                calls: 0,
                resets: 0,
                fail_next: false,
                inject_non_finite: false,
            }
        }
    }

    impl NeuralAesBackend for SimulatedEchoSuppressor {
        fn process_residual(
            &mut self,
            mic_frame: &[f32],
            far_end_ref: &[f32],
            out_frame: &mut [f32],
        ) -> Result<(), NeuralAesError> {
            self.calls += 1;
            if self.fail_next {
                self.fail_next = false;
                return Err(NeuralAesError::BackendFailed("simulated_inference_error"));
            }
            if self.inject_non_finite {
                self.inject_non_finite = false;
                for (i, out) in out_frame.iter_mut().enumerate() {
                    *out = match i % 5 {
                        0 => f32::NAN,
                        1 => f32::INFINITY,
                        2 => f32::NEG_INFINITY,
                        3 => 1.0e-30, // subnormal
                        _ => 2.5,     // out-of-range
                    };
                }
                return Ok(());
            }
            for ((out, &mic), &far) in out_frame
                .iter_mut()
                .zip(mic_frame.iter())
                .zip(far_end_ref.iter())
            {
                let far_energy = far.abs();
                let gain = if far_energy > 0.05 {
                    self.suppression_gain
                } else {
                    1.0
                };
                *out = mic * gain;
            }
            Ok(())
        }

        fn reset(&mut self) {
            self.resets += 1;
        }

        fn backend_name(&self) -> &'static str {
            "simulated_echo_suppressor"
        }
    }

    fn rms(samples: &[f32]) -> f32 {
        let sum_sq: f32 = samples.iter().map(|&s| s * s).sum();
        (sum_sq / samples.len().max(1) as f32).sqrt()
    }

    fn make_temp_dir(tag: &str) -> PathBuf {
        let nonce = SystemTime::now()
            .duration_since(UNIX_EPOCH)
            .expect("system time")
            .as_nanos();
        let dir = std::env::temp_dir().join(format!(
            "mumbo-neural-aes-test-{tag}-{}-{nonce}",
            std::process::id()
        ));
        fs::create_dir_all(&dir).expect("create temp dir");
        dir
    }

    fn sample_registry_with_aes_model(cache_dir: &Path, payload: &[u8]) -> ModelRegistry {
        let digest = sha256_hex(payload);
        let manifest = ModelManifest {
            schema_version: 1,
            generated_at: "2026-12-25T00:00:00Z".to_string(),
            default_mirror_urls: vec!["https://models.example.invalid/mumbo/voice/v1/".to_string()],
            models: vec![ModelEntry {
                id: DEFAULT_NEURAL_AES_MODEL_ID.to_string(),
                display_name: "Neural AES Test Model".to_string(),
                family: "neural_aes".to_string(),
                tier: ModelTier::NeuralAes,
                runtime: ModelRuntime::OnnxRuntime,
                format: ModelFormat::Onnx,
                license: "MIT OR Apache-2.0".to_string(),
                size_bytes: payload.len() as u64,
                checksum_algorithm: "sha256".to_string(),
                sha256: digest,
                mirror_urls: vec![
                    "https://models.example.invalid/mumbo/voice/v1/neural.aes.residual.v1.onnx"
                        .to_string(),
                ],
                sample_rate_hz: 48_000,
                hop_samples: 480,
                lookahead_samples: 480,
                min_client_version: "0.3.0".to_string(),
                capabilities: ModelCapabilities {
                    requires_far_end_ref: true,
                    requires_voiceprint: false,
                    emits_target_prob: false,
                    supports_streaming: true,
                    requires_resampling_adapter: false,
                    local_only: true,
                    bundled_builtin: false,
                },
                deprecated: false,
                notes: None,
            }],
        };

        let mut registry =
            ModelRegistry::new(cache_dir, 64 * 1024 * 1024).expect("create model registry");
        registry.load_manifest(manifest).expect("load manifest");
        registry
    }

    #[test]
    fn suppresses_residual_echo_and_enforces_attenuation_cap_and_mix() {
        let cfg = NeuralAesConfig {
            max_attenuation_db: 12.0, // min_gain ~= 0.2512
            dry_wet_mix: 1.0,
            ..Default::default()
        };
        let mut stage = NeuralAesStage::new(cfg, SimulatedEchoSuppressor::new(0.0));
        let far_ref = vec![0.4_f32; FRAME_LEN];
        let mut mic = vec![0.5_f32; FRAME_LEN];
        let input_rms = rms(&mic);

        let out = stage
            .process_frame_with_duration(
                VoiceEnhancementTier::VoiceIsolationProTse,
                &mut mic,
                Some(&far_ref),
                true,
                0.73,
                Some(Duration::from_micros(1_500)),
            )
            .expect("process frame");

        assert!((out.p_target - 0.73).abs() < 1.0e-6);
        let output_rms = rms(&mic);
        let expected_min_gain = 10.0_f32.powf(-12.0 / 20.0);
        assert!(
            (output_rms / input_rms - expected_min_gain).abs() < 0.01,
            "expected attenuation capped at -12 dB, got ratio {}",
            output_rms / input_rms
        );
        assert_eq!(stage.telemetry().frames_suppressed, 1);
        assert_eq!(stage.telemetry().frames_bypassed, 0);

        // Verify dry/wet mix = 0.5 blends midway between dry (0.5) and capped wet (~0.1256).
        stage.set_dry_wet_mix(0.5);
        let mut mic_mixed = vec![0.5_f32; FRAME_LEN];
        stage
            .process_frame_with_duration(
                VoiceEnhancementTier::VoiceIsolationProTse,
                &mut mic_mixed,
                Some(&far_ref),
                true,
                0.5,
                Some(Duration::from_micros(1_500)),
            )
            .expect("process mixed frame");
        let expected_mixed = 0.5 * 0.5 + 0.5 * (0.5 * expected_min_gain);
        assert!((mic_mixed[10] - expected_mixed).abs() < 0.01);
    }

    #[test]
    fn bypasses_when_linear_aec_inactive_far_end_missing_hires_or_lower_tier() {
        let backend = SimulatedEchoSuppressor::new(0.1);
        let mut stage = NeuralAesStage::new(NeuralAesConfig::default(), backend);
        let far_ref = vec![0.5_f32; FRAME_LEN];
        let dry = vec![0.6_f32; FRAME_LEN];

        // 1. linear_aec_active == false
        let mut frame = dry.clone();
        stage
            .process_frame(
                VoiceEnhancementTier::VoiceIsolationProTse,
                &mut frame,
                Some(&far_ref),
                false,
                0.8,
            )
            .expect("linear_aec_active=false bypass");
        assert_eq!(frame, dry);
        assert_eq!(
            stage.telemetry().last_bypass_reason,
            AesBypassReason::LinearAecInactive
        );

        // 2. far_end_ref missing
        let mut frame = dry.clone();
        stage
            .process_frame(
                VoiceEnhancementTier::VoiceIsolationProTse,
                &mut frame,
                None,
                true,
                0.8,
            )
            .expect("missing far_end_ref bypass");
        assert_eq!(frame, dry);
        assert_eq!(
            stage.telemetry().last_bypass_reason,
            AesBypassReason::FarEndRefMissing
        );

        // 3. Hi-Res / music mode bypass
        stage.set_hi_res_bypass(true);
        let mut frame = dry.clone();
        stage
            .process_frame(
                VoiceEnhancementTier::VoiceIsolationProTse,
                &mut frame,
                Some(&far_ref),
                true,
                0.8,
            )
            .expect("hi-res bypass");
        assert_eq!(frame, dry);
        assert_eq!(
            stage.telemetry().last_bypass_reason,
            AesBypassReason::HiResMode
        );
        stage.set_hi_res_bypass(false);

        // 4. Lower tier bypass (StudioAi / VoiceLockBvc / Fallback / Off)
        for tier in [
            VoiceEnhancementTier::Off,
            VoiceEnhancementTier::Fallback,
            VoiceEnhancementTier::StudioAi,
            VoiceEnhancementTier::VoiceLockBvc,
        ] {
            let mut frame = dry.clone();
            stage
                .process_frame(tier, &mut frame, Some(&far_ref), true, 0.8)
                .expect("lower tier bypass");
            assert_eq!(frame, dry);
            assert_eq!(
                stage.telemetry().last_bypass_reason,
                AesBypassReason::TierInactive
            );
        }

        assert_eq!(stage.primary.as_ref().unwrap().calls, 0);
        assert_eq!(stage.telemetry().frames_bypassed, 7);
    }

    #[test]
    fn falls_back_cleanly_when_model_is_missing_or_unverified_and_loads_when_verified() {
        let dir = make_temp_dir("registry");
        let payload = b"synthetic-neural-aes-onnx-weights-placeholder";
        let mut registry = sample_registry_with_aes_model(&dir, payload);

        // Missing model falls back cleanly to PassthroughAesFallback.
        let mut missing_stage =
            NeuralAesStage::from_registry(NeuralAesConfig::default(), &registry, true, |_path| {
                Ok(SimulatedEchoSuppressor::new(0.1))
            });
        assert!(missing_stage.is_using_fallback());
        assert!(!missing_stage.telemetry().model_verified);
        assert_eq!(
            missing_stage.telemetry().last_bypass_reason,
            AesBypassReason::ModelUnavailable
        );

        let far_ref = vec![0.4_f32; FRAME_LEN];
        let mut frame = vec![0.5_f32; FRAME_LEN];
        missing_stage
            .process_frame(
                VoiceEnhancementTier::VoiceIsolationProTse,
                &mut frame,
                Some(&far_ref),
                true,
                0.9,
            )
            .expect("missing model passthrough");
        assert_eq!(frame, vec![0.5_f32; FRAME_LEN]);

        // Install verified synthetic artifact into ModelRegistry and confirm loading succeeds.
        registry
            .install_from_bytes(DEFAULT_NEURAL_AES_MODEL_ID, payload)
            .expect("install synthetic model");
        let mut loaded_stage =
            NeuralAesStage::from_registry(NeuralAesConfig::default(), &registry, true, |_path| {
                Ok(SimulatedEchoSuppressor::new(0.2))
            });
        assert!(!loaded_stage.is_using_fallback());
        assert!(loaded_stage.telemetry().model_verified);

        let mut loaded_frame = vec![0.5_f32; FRAME_LEN];
        loaded_stage
            .process_frame_with_duration(
                VoiceEnhancementTier::VoiceIsolationProTse,
                &mut loaded_frame,
                Some(&far_ref),
                true,
                0.9,
                Some(Duration::from_micros(1_000)),
            )
            .expect("verified model runs");
        assert!(rms(&loaded_frame) < 0.2);

        // Invalid model ID fails closed without panicking.
        let bad_cfg = NeuralAesConfig {
            model_id: "../escape.onnx".to_string(),
            ..Default::default()
        };
        let bad_stage = NeuralAesStage::from_registry(bad_cfg, &registry, true, |_path| {
            Ok(SimulatedEchoSuppressor::new(0.2))
        });
        assert!(bad_stage.is_using_fallback());
        assert!(!bad_stage.telemetry().model_verified);

        let _ = fs::remove_dir_all(&dir);
    }

    #[test]
    fn sanitizes_nan_inf_subnormals_and_out_of_range_inputs_and_outputs() {
        let mut backend = SimulatedEchoSuppressor::new(0.5);
        backend.inject_non_finite = true;
        let mut stage = NeuralAesStage::new(NeuralAesConfig::default(), backend);

        let mut frame = vec![0.25_f32; FRAME_LEN];
        frame[0] = f32::NAN;
        frame[1] = f32::INFINITY;
        frame[2] = f32::NEG_INFINITY;
        frame[3] = 1.0e-25; // subnormal -> 0.0
        frame[4] = 4.2; // clamp -> 1.0
        frame[5] = -3.7; // clamp -> -1.0

        let mut far_ref = vec![0.3_f32; FRAME_LEN];
        far_ref[0] = f32::NAN;
        far_ref[1] = f32::NEG_INFINITY;
        far_ref[2] = 1.0e-30;

        let out = stage
            .process_frame_with_duration(
                VoiceEnhancementTier::VoiceIsolationProTse,
                &mut frame,
                Some(&far_ref),
                true,
                f32::NAN,
                Some(Duration::from_micros(500)),
            )
            .expect("sanitize adversarial frame");

        assert_eq!(out.p_target, 0.0);
        for &s in &frame {
            assert!(s.is_finite(), "non-finite output sample leaked: {s}");
            assert!(s.abs() <= 1.0, "out-of-range sample leaked: {s}");
            assert!(
                s == 0.0 || s.abs() >= DENORMAL_THRESHOLD,
                "subnormal sample leaked: {s}"
            );
        }
        assert!(stage.telemetry().sanitized_input_samples >= 9);
        assert!(stage.telemetry().sanitized_output_samples > 0);
    }

    #[test]
    fn hot_degrade_crossfade_is_continuous_and_zero_allocation() {
        let cfg = NeuralAesConfig {
            max_attenuation_db: 24.0,
            rtf_degrade_threshold: 0.5,
            rtf_degrade_window: 3,
            crossfade_samples: FRAME_LEN,
            ..Default::default()
        };
        let mut stage = NeuralAesStage::new(cfg, SimulatedEchoSuppressor::new(0.15));
        let layout_before = stage.buffer_layout();

        let far_ref = vec![0.5_f32; FRAME_LEN];
        let mut prev_last = 0.0_f32;

        // 3 consecutive frames exceeding RTF > 0.5 trigger hot-degrade after frame 3.
        for hop in 0..3 {
            let mut frame = vec![0.6_f32; FRAME_LEN];
            stage
                .process_frame_with_duration(
                    VoiceEnhancementTier::VoiceIsolationProTse,
                    &mut frame,
                    Some(&far_ref),
                    true,
                    1.0,
                    Some(Duration::from_micros(7_000)), // RTF = 0.70
                )
                .expect("active high-rtf frame");
            prev_last = frame[FRAME_LEN - 1];
            if hop < 2 {
                assert!(!stage.is_using_fallback());
            } else {
                assert!(stage.is_using_fallback());
                assert_eq!(stage.telemetry().degrade_count, 1);
                assert!(stage.telemetry().crossfade_active);
            }
        }

        // Next frame runs on PassthroughAesFallback with preallocated raised-cosine crossfade.
        let mut degraded_frame = vec![0.6_f32; FRAME_LEN];
        stage
            .process_frame_with_duration(
                VoiceEnhancementTier::VoiceIsolationProTse,
                &mut degraded_frame,
                Some(&far_ref),
                true,
                1.0,
                Some(Duration::from_micros(500)),
            )
            .expect("crossfaded degraded frame");

        // Boundary continuity: zero jump from last active sample to first degraded sample.
        assert!(
            (degraded_frame[0] - prev_last).abs() < 1.0e-4,
            "discontinuity across hot-degrade boundary: prev={prev_last}, next={}",
            degraded_frame[0]
        );
        // End of crossfade reaches dry level (0.6) cleanly with bounded step size.
        assert!((degraded_frame[FRAME_LEN - 1] - 0.6).abs() < 1.0e-4);
        let max_step = degraded_frame
            .windows(2)
            .map(|w| (w[1] - w[0]).abs())
            .fold(0.0_f32, f32::max);
        assert!(
            max_step < 0.005,
            "crossfade step too steep (possible click): {max_step}"
        );

        // Verify zero buffer reallocation across the entire lifecycle.
        assert_eq!(stage.buffer_layout(), layout_before);
        assert!(!stage.telemetry().crossfade_active);
    }

    #[test]
    fn backend_error_hot_degrades_with_phase_coherent_crossfade_on_sine() {
        let mut stage = NeuralAesStage::new(
            NeuralAesConfig::default(),
            SimulatedEchoSuppressor::new(0.2),
        );
        let layout_before = stage.buffer_layout();
        let far_ref = vec![0.4_f32; FRAME_LEN];
        let freq_hz = 440.0_f32;
        let sr = 48_000.0_f32;

        let make_sine = |offset: usize| -> Vec<f32> {
            (0..FRAME_LEN)
                .map(|i| 0.5 * (2.0 * PI * freq_hz * ((offset + i) as f32) / sr).sin())
                .collect()
        };

        let mut frame1 = make_sine(0);
        stage
            .process_frame_with_duration(
                VoiceEnhancementTier::VoiceIsolationProTse,
                &mut frame1,
                Some(&far_ref),
                true,
                0.8,
                Some(Duration::from_micros(1_000)),
            )
            .expect("first active sine frame");
        let last_active = frame1[FRAME_LEN - 1];

        // Inject backend error on frame 2: must hot-degrade without returning Err or clicking.
        stage.primary.as_mut().unwrap().fail_next = true;
        let mut frame2 = make_sine(FRAME_LEN);
        stage
            .process_frame_with_duration(
                VoiceEnhancementTier::VoiceIsolationProTse,
                &mut frame2,
                Some(&far_ref),
                true,
                0.8,
                Some(Duration::from_micros(1_000)),
            )
            .expect("error must hot-degrade cleanly");

        assert!(stage.is_using_fallback());
        assert_eq!(stage.telemetry().degrade_count, 1);
        assert_eq!(
            stage.telemetry().last_bypass_reason,
            AesBypassReason::Degraded
        );
        // Natural max step of 0.5 * sin(2*pi*440/48000) is ~0.0288; active was ~0.2x so ~0.006.
        assert!(
            (frame2[0] - last_active).abs() < 0.02,
            "sine boundary click: prev={last_active}, next={}",
            frame2[0]
        );
        assert_eq!(stage.buffer_layout(), layout_before);
    }

    #[test]
    fn passthrough_fallback_is_zero_alloc_and_handles_feature_flag() {
        let mut stage = NeuralAesStage::passthrough(NeuralAesConfig::default());
        assert!(stage.is_using_fallback());
        assert_eq!(stage.active_backend_name(), "passthrough_aes_fallback");
        assert_eq!(
            NEURAL_AES_ONNX_FEATURE_ENABLED,
            cfg!(feature = "neural-aes-onnx")
        );

        let mut frame = vec![0.33_f32; FRAME_LEN];
        let far_ref = vec![0.44_f32; FRAME_LEN];
        stage
            .process_frame(
                VoiceEnhancementTier::VoiceIsolationProTse,
                &mut frame,
                Some(&far_ref),
                true,
                0.6,
            )
            .expect("passthrough frame");
        assert_eq!(frame, vec![0.33_f32; FRAME_LEN]);
    }

    #[test]
    fn active_aec_mode_gates_linear_aec_active_precondition() {
        assert!(!is_linear_aec_eligible(ActiveAecMode::None));
        assert!(is_linear_aec_eligible(ActiveAecMode::SoftwareAec3));
        assert!(is_linear_aec_eligible(ActiveAecMode::Hardware));

        let mut stage = NeuralAesStage::new(
            NeuralAesConfig::default(),
            SimulatedEchoSuppressor::new(0.1),
        );
        let far_ref = vec![0.5_f32; FRAME_LEN];
        let dry = vec![0.6_f32; FRAME_LEN];

        // ActiveAecMode::None bypasses with LinearAecInactive.
        let mut frame = dry.clone();
        stage
            .process_frame_with_duration(
                VoiceEnhancementTier::VoiceIsolationProTse,
                &mut frame,
                Some(&far_ref),
                is_linear_aec_eligible(ActiveAecMode::None),
                0.9,
                Some(Duration::from_micros(500)),
            )
            .expect("ActiveAecMode::None bypass");
        assert_eq!(frame, dry);
        assert_eq!(
            stage.telemetry().last_bypass_reason,
            AesBypassReason::LinearAecInactive
        );

        // ActiveAecMode::SoftwareAec3 satisfies the linear-AEC precondition.
        let mut suppressed = dry.clone();
        stage
            .process_frame_with_duration(
                VoiceEnhancementTier::VoiceIsolationProTse,
                &mut suppressed,
                Some(&far_ref),
                is_linear_aec_eligible(ActiveAecMode::SoftwareAec3),
                0.9,
                Some(Duration::from_micros(500)),
            )
            .expect("SoftwareAec3 active");
        assert!(rms(&suppressed) < rms(&dry));
        assert_eq!(stage.telemetry().frames_suppressed, 1);

        // Still gates on lower tier, missing far-end ref, and hi-res bypass.
        let mut lower_tier = dry.clone();
        stage
            .process_frame_with_duration(
                VoiceEnhancementTier::StudioAi,
                &mut lower_tier,
                Some(&far_ref),
                is_linear_aec_eligible(ActiveAecMode::SoftwareAec3),
                0.9,
                Some(Duration::from_micros(500)),
            )
            .expect("lower tier bypass");
        assert_eq!(
            stage.telemetry().last_bypass_reason,
            AesBypassReason::TierInactive
        );

        let mut no_ref = dry.clone();
        stage
            .process_frame_with_duration(
                VoiceEnhancementTier::VoiceIsolationProTse,
                &mut no_ref,
                None,
                is_linear_aec_eligible(ActiveAecMode::SoftwareAec3),
                0.9,
                Some(Duration::from_micros(500)),
            )
            .expect("no ref bypass");
        assert_eq!(
            stage.telemetry().last_bypass_reason,
            AesBypassReason::FarEndRefMissing
        );

        stage.set_hi_res_bypass(true);
        let mut hi_res = dry.clone();
        stage
            .process_frame_with_duration(
                VoiceEnhancementTier::VoiceIsolationProTse,
                &mut hi_res,
                Some(&far_ref),
                is_linear_aec_eligible(ActiveAecMode::SoftwareAec3),
                0.9,
                Some(Duration::from_micros(500)),
            )
            .expect("hi-res bypass");
        assert_eq!(
            stage.telemetry().last_bypass_reason,
            AesBypassReason::HiResMode
        );
    }
}
