//! L2b Streaming Conditional Target Speaker Extraction (`bvc.tse.streaming.v1`)
//! for Mumbo's 48 kHz / 480-sample capture DSP pipeline (ADR 0006, Issue #435).
//!
//! ## Architecture & Safety Invariants
//!
//! - **Conditioned Extraction (`[mic_frame, speaker_embedding] -> enhanced_frame`):**
//!   [`StreamingTseBackend`] isolates the enrolled target talker during overlapping
//!   speech while emitting target-speech probability `p_target` in `[0.0, 1.0]` for
//!   downstream Post-VAD LUFS AGC.
//! - **Zero-Dependency Default CI:** Heavy ONNX weights are never bundled. Optional
//!   ONNX execution wiring is gated behind Cargo feature `bvc-l2b-onnx = []`
//!   (strictly outside `default = []`). [`PassthroughTseFallback`] provides a
//!   zero-allocation offline CI fallback when weights are absent or unverified.
//! - **SHA-256 Verified Model Lookup:** [`resolve_verified_tse_model`] validates
//!   model metadata and re-verifies exact byte size and FIPS 180-4 SHA-256 digest
//!   through [`mumbo_core::model_registry::ModelRegistry`] prior to activation.
//! - **Real-Time & Crossfade Safety:** [`BvcL2bTseStage`] preallocates all scratch
//!   buffers, raised-cosine lookup weights, and hot-degrade crossfade tails at
//!   construction time. Frame processing is strictly lock-free, allocation-free,
//!   and never drops frames when hot-degrading down the cascade
//!   (`VoiceIsolationProTse -> VoiceLockBvc -> StudioAi -> Fallback`).
//! - **Privacy & Math Safety:** Speaker embeddings are held strictly in local
//!   memory, redacted in `Debug` output, zeroized via volatile writes on drop,
//!   and never logged or uploaded. All audio samples are sanitized (`NaN`/`±Inf`
//!   -> `0.0`, subnormals `< 1e-20` flushed to `0.0`, clamped to `[-1.0, 1.0]`).

use std::f32::consts::PI;
use std::fmt;
use std::path::PathBuf;
use std::sync::atomic::{compiler_fence, Ordering};
use std::time::{Duration, Instant};

use mumbo_core::model_registry::{is_valid_model_id, ModelRegistry, ModelRegistryError, ModelTier};
use serde::{Deserialize, Serialize};

use crate::capture_pipeline::{
    CaptureDspStage, CaptureStageError, CaptureStageOutput, RtfWatchdog, RtfWatchdogConfig,
    VoiceEnhancementTier, WatchdogDecision, CAPTURE_FRAME_DURATION_US, CAPTURE_FRAME_SAMPLES,
    CAPTURE_SAMPLE_RATE_HZ, DEFAULT_RTF_CONSECUTIVE_FRAMES, DEFAULT_RTF_RECOVERY_COOLDOWN_FRAMES,
    DEFAULT_RTF_RECOVERY_THRESHOLD, DEFAULT_RTF_THRESHOLD,
};

/// Canonical ADR 0006 model identifier for L2b streaming conditional TSE.
pub const DEFAULT_TSE_MODEL_ID: &str = "bvc.tse.streaming.v1";
/// Canonical 48 kHz sample rate enforced across Mumbo capture DSP stages.
pub const TSE_SAMPLE_RATE_HZ: u32 = CAPTURE_SAMPLE_RATE_HZ;
/// Canonical 10 ms hop size at 48 kHz (`480` mono samples).
pub const TSE_FRAME_SAMPLES: usize = CAPTURE_FRAME_SAMPLES;
/// Default wet/dry blend ratio (`1.0` = 100% extracted target speech).
pub const DEFAULT_TSE_MIX_RATIO: f32 = 1.0;
/// Default preallocated raised-cosine crossfade tail length (`480` samples = 10 ms).
pub const DEFAULT_TSE_CROSSFADE_SAMPLES: usize = CAPTURE_FRAME_SAMPLES;
/// Maximum preallocated crossfade tail length (`1920` samples = 40 ms).
pub const MAX_TSE_CROSSFADE_SAMPLES: usize = CAPTURE_FRAME_SAMPLES * 4;
/// Maximum permitted speaker embedding dimension.
pub const MAX_EMBEDDING_DIM: usize = 2_048;

const DENORMAL_THRESHOLD: f32 = 1.0e-20;

/// Compile-time flag indicating whether the optional `bvc-l2b-onnx` Cargo
/// feature was enabled for this build.
#[cfg(feature = "bvc-l2b-onnx")]
pub const BVC_L2B_ONNX_FEATURE_ENABLED: bool = true;

/// Compile-time flag indicating whether the optional `bvc-l2b-onnx` Cargo
/// feature was enabled for this build.
#[cfg(not(feature = "bvc-l2b-onnx"))]
pub const BVC_L2B_ONNX_FEATURE_ENABLED: bool = false;

/// Sanitizes a single normalized audio sample:
/// - `NaN` / `±Inf` -> `0.0`
/// - subnormals (`|x| < 1e-20`) -> `0.0`
/// - clamps finite values to `[-1.0, 1.0]`
#[inline]
pub fn sanitize_sample(sample: f32) -> f32 {
    if !sample.is_finite() || sample.abs() < DENORMAL_THRESHOLD {
        0.0
    } else {
        sample.clamp(-1.0, 1.0)
    }
}

/// Sanitizes an audio frame slice in place.
#[inline]
pub fn sanitize_frame(frame: &mut [f32]) {
    for sample in frame.iter_mut() {
        *sample = sanitize_sample(*sample);
    }
}

/// Sanitizes a target-speech probability into `[0.0, 1.0]`.
#[inline]
pub fn sanitize_probability(p: f32) -> f32 {
    if !p.is_finite() || p.abs() < DENORMAL_THRESHOLD {
        0.0
    } else {
        p.clamp(0.0, 1.0)
    }
}

/// Deterministically overwrites a float slice with zeros using volatile writes
/// so biometric embeddings cannot linger in freed heap memory (ADR 0006 §7.5).
#[inline]
fn zeroize_f32_slice(buf: &mut [f32]) {
    for slot in buf.iter_mut() {
        // SAFETY: `slot` is a valid, aligned, uniquely borrowed `&mut f32`.
        unsafe {
            std::ptr::write_volatile(slot, 0.0);
        }
    }
    compiler_fence(Ordering::SeqCst);
}

/// Redacted error type for L2b TSE configuration, embedding validation, and
/// model verification. Never includes raw embedding values or user home paths.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum TseError {
    InvalidModelId,
    ModelNotInstalled,
    ModelVerificationFailed(&'static str),
    IncompatibleModelMetadata(&'static str),
    InvalidEmbedding(&'static str),
    BackendInitFailed(&'static str),
}

impl TseError {
    /// Machine-readable redacted error code safe for telemetry and diagnostics.
    pub fn code(&self) -> &'static str {
        match self {
            Self::InvalidModelId => "invalid_model_id",
            Self::ModelNotInstalled => "model_not_installed",
            Self::ModelVerificationFailed(_) => "model_verification_failed",
            Self::IncompatibleModelMetadata(_) => "incompatible_model_metadata",
            Self::InvalidEmbedding(_) => "invalid_embedding",
            Self::BackendInitFailed(_) => "backend_init_failed",
        }
    }
}

impl fmt::Display for TseError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            Self::InvalidModelId => f.write_str("invalid TSE model identifier"),
            Self::ModelNotInstalled => f.write_str("TSE model is not installed in local cache"),
            Self::ModelVerificationFailed(reason) => {
                write!(f, "TSE model SHA-256 verification failed: {reason}")
            }
            Self::IncompatibleModelMetadata(reason) => {
                write!(
                    f,
                    "TSE model metadata incompatible with 48 kHz L2b: {reason}"
                )
            }
            Self::InvalidEmbedding(reason) => {
                write!(f, "invalid speaker embedding: {reason}")
            }
            Self::BackendInitFailed(reason) => {
                write!(f, "TSE backend initialization failed: {reason}")
            }
        }
    }
}

impl std::error::Error for TseError {}

/// Read-only in-memory speaker embedding conditioned into L2b TSE.
///
/// Privacy invariants (ADR 0006 §7):
/// - Never implements `Serialize` or `Deserialize`.
/// - `Debug` is strictly redacted and never prints vector components.
/// - `Drop` volatile-zeroizes the underlying buffer.
pub struct TseSpeakerEmbedding {
    values: Vec<f32>,
}

impl TseSpeakerEmbedding {
    /// Validates and L2-normalizes a raw speaker embedding slice.
    pub fn from_slice(raw: &[f32]) -> Result<Self, TseError> {
        if raw.is_empty() {
            return Err(TseError::InvalidEmbedding("embedding must not be empty"));
        }
        if raw.len() > MAX_EMBEDDING_DIM {
            return Err(TseError::InvalidEmbedding(
                "embedding exceeds maximum supported dimension",
            ));
        }

        let mut norm_sq = 0.0_f64;
        for &v in raw {
            if !v.is_finite() {
                return Err(TseError::InvalidEmbedding(
                    "embedding contains non-finite values",
                ));
            }
            let vf = v as f64;
            norm_sq += vf * vf;
        }

        let norm = norm_sq.sqrt();
        if !norm.is_finite() || norm <= 1.0e-12 {
            return Err(TseError::InvalidEmbedding(
                "embedding L2 norm must be strictly positive",
            ));
        }

        let mut normalized = Vec::with_capacity(raw.len());
        for &v in raw {
            let scaled = (v as f64 / norm) as f32;
            normalized.push(if scaled.abs() < DENORMAL_THRESHOLD {
                0.0
            } else {
                scaled
            });
        }

        Ok(Self { values: normalized })
    }

    /// Returns the embedding vector dimensionality.
    pub fn dim(&self) -> usize {
        self.values.len()
    }

    /// Returns a read-only view of the L2-normalized speaker embedding.
    pub fn as_slice(&self) -> &[f32] {
        &self.values
    }
}

impl fmt::Debug for TseSpeakerEmbedding {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.debug_struct("TseSpeakerEmbedding")
            .field("dim", &self.values.len())
            .field("redacted", &true)
            .finish()
    }
}

impl Drop for TseSpeakerEmbedding {
    fn drop(&mut self) {
        zeroize_f32_slice(&mut self.values);
    }
}

/// Configuration for [`BvcL2bTseStage`].
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct TseConfig {
    /// Canonical model ID in [`ModelRegistry`] (default `"bvc.tse.streaming.v1"`).
    pub model_id: String,
    /// Capture sample rate in Hz (default `48_000`).
    pub sample_rate_hz: u32,
    /// Hop length in samples (default `480` = 10 ms at 48 kHz).
    pub frame_samples: usize,
    /// Wet/dry blend ratio in `[0.0, 1.0]` (`1.0` = fully extracted target speech).
    pub mix_ratio: f32,
    /// Preallocated raised-cosine crossfade length in samples (default `480` = 10 ms).
    pub crossfade_samples: usize,
    /// Real-Time Factor threshold triggering watchdog step-down (default `0.5`).
    pub rtf_threshold: f32,
    /// Consecutive frames exceeding `rtf_threshold` before hot-degrade (default `5`).
    pub rtf_degrade_window_frames: u32,
    /// Real-Time Factor ceiling required for optional headroom recovery (default `0.35`).
    pub rtf_recovery_threshold: f32,
    /// Consecutive low-RTF frames required before optional auto-recovery (default `100`).
    pub rtf_recovery_cooldown_frames: u32,
    /// Whether to automatically re-promote after `rtf_recovery_cooldown_frames` (default `false`).
    pub auto_recover: bool,
}

impl Default for TseConfig {
    fn default() -> Self {
        Self {
            model_id: DEFAULT_TSE_MODEL_ID.to_string(),
            sample_rate_hz: TSE_SAMPLE_RATE_HZ,
            frame_samples: TSE_FRAME_SAMPLES,
            mix_ratio: DEFAULT_TSE_MIX_RATIO,
            crossfade_samples: DEFAULT_TSE_CROSSFADE_SAMPLES,
            rtf_threshold: DEFAULT_RTF_THRESHOLD,
            rtf_degrade_window_frames: DEFAULT_RTF_CONSECUTIVE_FRAMES,
            rtf_recovery_threshold: DEFAULT_RTF_RECOVERY_THRESHOLD,
            rtf_recovery_cooldown_frames: DEFAULT_RTF_RECOVERY_COOLDOWN_FRAMES,
            auto_recover: false,
        }
    }
}

impl TseConfig {
    /// Returns a sanitized copy with all numeric bounds clamped to safe ranges.
    pub fn sanitized(&self) -> Self {
        let sample_rate_hz = if self.sample_rate_hz == 0 {
            TSE_SAMPLE_RATE_HZ
        } else {
            self.sample_rate_hz
        };
        let frame_samples = self.frame_samples.max(1);
        let mix_ratio = if self.mix_ratio.is_finite() {
            self.mix_ratio.clamp(0.0, 1.0)
        } else {
            DEFAULT_TSE_MIX_RATIO
        };
        let crossfade_samples = self.crossfade_samples.clamp(1, MAX_TSE_CROSSFADE_SAMPLES);
        let rtf_threshold = if self.rtf_threshold.is_finite() && self.rtf_threshold > 0.0 {
            self.rtf_threshold
        } else {
            DEFAULT_RTF_THRESHOLD
        };
        let rtf_recovery_threshold =
            if self.rtf_recovery_threshold.is_finite() && self.rtf_recovery_threshold > 0.0 {
                self.rtf_recovery_threshold.min(rtf_threshold)
            } else {
                DEFAULT_RTF_RECOVERY_THRESHOLD.min(rtf_threshold)
            };

        Self {
            model_id: if is_valid_model_id(&self.model_id) {
                self.model_id.clone()
            } else {
                DEFAULT_TSE_MODEL_ID.to_string()
            },
            sample_rate_hz,
            frame_samples,
            mix_ratio,
            crossfade_samples,
            rtf_threshold,
            rtf_degrade_window_frames: self.rtf_degrade_window_frames.max(1),
            rtf_recovery_threshold,
            rtf_recovery_cooldown_frames: self.rtf_recovery_cooldown_frames.max(1),
            auto_recover: self.auto_recover,
        }
    }

    /// Builds the [`RtfWatchdogConfig`] derived from this TSE configuration.
    pub fn watchdog_config(&self) -> RtfWatchdogConfig {
        let s = self.sanitized();
        let frame_duration_us = ((s.frame_samples as u64).saturating_mul(1_000_000))
            .checked_div(s.sample_rate_hz as u64)
            .filter(|&us| us > 0)
            .unwrap_or(CAPTURE_FRAME_DURATION_US);
        RtfWatchdogConfig {
            frame_duration_us,
            rtf_threshold: s.rtf_threshold,
            consecutive_frames_to_degrade: s.rtf_degrade_window_frames,
            recovery_rtf_threshold: s.rtf_recovery_threshold,
            recovery_cooldown_frames: s.rtf_recovery_cooldown_frames,
            ema_alpha: 0.2,
            auto_recover: s.auto_recover,
        }
    }
}

/// Verified local TSE model artifact resolved via [`ModelRegistry`].
#[derive(Clone, PartialEq, Eq)]
pub struct VerifiedTseModel {
    pub model_id: String,
    pub path: PathBuf,
    pub sha256: String,
    pub hop_samples: u32,
    pub lookahead_samples: u32,
}

impl fmt::Debug for VerifiedTseModel {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.debug_struct("VerifiedTseModel")
            .field("model_id", &self.model_id)
            .field("sha256", &self.sha256)
            .field("hop_samples", &self.hop_samples)
            .field("lookahead_samples", &self.lookahead_samples)
            .field("path_redacted", &true)
            .finish()
    }
}

/// Resolves and SHA-256-verifies a locally installed L2b TSE model artifact
/// using [`ModelRegistry`].
///
/// Validates:
/// 1. Path-traversal-safe `model_id`.
/// 2. Manifest metadata (when loaded): `tier == ModelTier::BvcL2bTse`,
///    `sample_rate_hz == 48_000`, `requires_voiceprint == true`,
///    `supports_streaming == true`.
/// 3. Exact file size and FIPS 180-4 SHA-256 checksum on disk.
pub fn resolve_verified_tse_model(
    registry: &ModelRegistry,
    model_id: &str,
) -> Result<VerifiedTseModel, TseError> {
    if !is_valid_model_id(model_id) {
        return Err(TseError::InvalidModelId);
    }

    let (sha256, hop_samples, lookahead_samples) = if let Some(entry) = registry.get_entry(model_id)
    {
        if entry.tier != ModelTier::BvcL2bTse {
            return Err(TseError::IncompatibleModelMetadata(
                "model tier must be bvc_l2b_tse",
            ));
        }
        if entry.sample_rate_hz != TSE_SAMPLE_RATE_HZ {
            return Err(TseError::IncompatibleModelMetadata(
                "model sample_rate_hz must be 48000",
            ));
        }
        if !entry.capabilities.requires_voiceprint {
            return Err(TseError::IncompatibleModelMetadata(
                "L2b TSE model must declare requires_voiceprint=true",
            ));
        }
        if !entry.capabilities.supports_streaming {
            return Err(TseError::IncompatibleModelMetadata(
                "L2b TSE model must declare supports_streaming=true",
            ));
        }
        (
            entry.sha256.clone(),
            entry.hop_samples,
            entry.lookahead_samples,
        )
    } else if registry.manifest().is_some() {
        return Err(TseError::ModelNotInstalled);
    } else {
        (String::new(), TSE_FRAME_SAMPLES as u32, 0)
    };

    let path = registry
        .resolved_model_path_readonly(model_id, true)
        .map_err(|err| match err {
            ModelRegistryError::NotFound => TseError::ModelNotInstalled,
            ModelRegistryError::ChecksumMismatch => {
                TseError::ModelVerificationFailed("checksum_mismatch")
            }
            ModelRegistryError::SizeMismatch => TseError::ModelVerificationFailed("size_mismatch"),
            ModelRegistryError::PathTraversal => TseError::InvalidModelId,
            _ => TseError::ModelVerificationFailed(err.code()),
        })?;

    Ok(VerifiedTseModel {
        model_id: model_id.to_string(),
        path,
        sha256,
        hop_samples,
        lookahead_samples,
    })
}

/// Optional ONNX runtime session descriptor compiled only when `--features bvc-l2b-onnx`
/// is enabled. Keeps `default = []` completely free of ONNX runtime hooks.
#[cfg(feature = "bvc-l2b-onnx")]
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct OnnxTseSessionDescriptor {
    pub model: VerifiedTseModel,
    pub intra_op_threads: usize,
}

#[cfg(feature = "bvc-l2b-onnx")]
impl OnnxTseSessionDescriptor {
    pub fn from_verified_model(model: VerifiedTseModel) -> Self {
        Self {
            model,
            intra_op_threads: 1,
        }
    }
}

/// Output metadata emitted by a [`StreamingTseBackend`] for one processed hop.
#[derive(Debug, Clone, Copy, PartialEq)]
pub struct TseFrameOutput {
    /// Target-speech probability `p_target` in `[0.0, 1.0]`.
    pub p_target: f32,
}

impl Default for TseFrameOutput {
    fn default() -> Self {
        Self { p_target: 1.0 }
    }
}

/// Streaming conditional Target Speaker Extraction backend
/// (`[mic_frame, speaker_embedding] -> enhanced_frame`).
///
/// Implementations MUST perform zero heap allocations, zero locks, and zero I/O
/// inside [`Self::extract_frame`].
pub trait StreamingTseBackend: Send {
    /// Static backend name for redacted telemetry (never contains secrets/paths).
    fn backend_name(&self) -> &'static str;

    /// Returns `true` when this backend performs active target speaker extraction
    /// (as opposed to the offline passthrough fallback).
    fn is_neural_active(&self) -> bool {
        true
    }

    /// Processes a single 48 kHz capture hop conditioned on `speaker_embedding`,
    /// writing the extracted target-speaker audio into `out_enhanced`.
    fn extract_frame(
        &mut self,
        mic_frame: &[f32],
        speaker_embedding: &[f32],
        out_enhanced: &mut [f32],
        upstream_p_target: f32,
    ) -> Result<TseFrameOutput, CaptureStageError>;

    /// Resets any internal streaming states (recurrent hidden state / overlap buffers).
    fn reset(&mut self) {}
}

impl<B: StreamingTseBackend + ?Sized> StreamingTseBackend for Box<B> {
    fn backend_name(&self) -> &'static str {
        (**self).backend_name()
    }

    fn is_neural_active(&self) -> bool {
        (**self).is_neural_active()
    }

    fn extract_frame(
        &mut self,
        mic_frame: &[f32],
        speaker_embedding: &[f32],
        out_enhanced: &mut [f32],
        upstream_p_target: f32,
    ) -> Result<TseFrameOutput, CaptureStageError> {
        (**self).extract_frame(
            mic_frame,
            speaker_embedding,
            out_enhanced,
            upstream_p_target,
        )
    }

    fn reset(&mut self) {
        (**self).reset()
    }
}

/// Zero-allocation offline CI fallback backend.
///
/// Copies and sanitizes `mic_frame` directly into `out_enhanced` without
/// external weights, locks, or heap allocations.
#[derive(Debug, Clone, Copy, Default)]
pub struct PassthroughTseFallback;

impl StreamingTseBackend for PassthroughTseFallback {
    fn backend_name(&self) -> &'static str {
        "passthrough_tse_fallback"
    }

    fn is_neural_active(&self) -> bool {
        false
    }

    fn extract_frame(
        &mut self,
        mic_frame: &[f32],
        _speaker_embedding: &[f32],
        out_enhanced: &mut [f32],
        upstream_p_target: f32,
    ) -> Result<TseFrameOutput, CaptureStageError> {
        for (dst, &src) in out_enhanced.iter_mut().zip(mic_frame.iter()) {
            *dst = sanitize_sample(src);
        }
        Ok(TseFrameOutput {
            p_target: sanitize_probability(upstream_p_target),
        })
    }
}

/// Reason why [`BvcL2bTseStage`] is currently degraded or operating in fallback.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum TseFallbackReason {
    /// Model artifact is not installed in the local cache.
    ModelMissing,
    /// Model artifact failed SHA-256, size, or metadata verification.
    ModelUnverified,
    /// Backend failed to initialize from verified weights.
    BackendInitFailed,
    /// Offline passthrough fallback backend is attached.
    PassthroughBackend,
    /// No enrolled local speaker embedding is currently loaded.
    MissingSpeakerEmbedding,
    /// Sustained `RTF > 0.5` triggered automatic watchdog degradation.
    RtfBudgetExceeded,
    /// Backend returned a runtime error during frame processing.
    BackendRuntimeError,
    /// Upstream pipeline tier stepped below `VoiceIsolationProTse`.
    TierDowngraded,
}

/// Strictly redacted telemetry snapshot for [`BvcL2bTseStage`].
/// Never contains speaker embeddings, raw PCM, or local file paths.
#[derive(Debug, Clone, Copy, PartialEq, Serialize, Deserialize)]
pub struct TseTelemetrySnapshot {
    pub active_tier: VoiceEnhancementTier,
    pub tse_active: bool,
    pub crossfade_active: bool,
    pub model_verified: bool,
    pub has_speaker_embedding: bool,
    pub fallback_reason: Option<TseFallbackReason>,
    pub rtf_ema: f32,
    pub last_rtf: f32,
    pub hot_degrade_count: u64,
    pub backend_error_count: u64,
    pub frames_processed: u64,
}

/// Precomputes a raised-cosine fade-out table of length `len`:
/// `w[i] = 0.5 * (1.0 + cos(pi * (i + 1) / (len + 1)))`, smoothly tapering
/// from `~1.0` down to `~0.0` with zero slope at both ends.
fn build_raised_cosine_fade_out_lut(len: usize) -> Vec<f32> {
    let n = len.max(1);
    let denom = (n + 1) as f32;
    let mut lut = Vec::with_capacity(n);
    for i in 0..n {
        let phase = PI * ((i + 1) as f32) / denom;
        let w = 0.5 * (1.0 + phase.cos());
        lut.push(w.clamp(0.0, 1.0));
    }
    lut
}

/// L2b Streaming Conditional Target Speaker Extraction [`CaptureDspStage`].
///
/// Preallocates all scratch buffers, raised-cosine lookup weights, and
/// hot-degrade crossfade tail buffers during construction so [`CaptureDspStage::process_frame`]
/// performs zero heap allocations and zero locks.
pub struct BvcL2bTseStage<B: StreamingTseBackend = PassthroughTseFallback> {
    config: TseConfig,
    backend: B,
    speaker_embedding: Option<TseSpeakerEmbedding>,
    watchdog: RtfWatchdog,
    model_verified: bool,
    fallback_reason: Option<TseFallbackReason>,
    was_tse_active: bool,

    // Preallocated scratch & crossfade buffers (zero runtime allocations).
    dry_buf: Vec<f32>,
    enhanced_buf: Vec<f32>,
    /// Stores the preallocated wet-minus-dry delta tail anchored at the most
    /// recent active wet sample (`tail[0]` == delta at end of previous wet frame).
    crossfade_tail: Vec<f32>,
    /// Precomputed raised-cosine fade-out envelope in `[0.0, 1.0]`.
    raised_cosine_lut: Vec<f32>,
    /// Current sample cursor into `crossfade_tail` / `raised_cosine_lut`.
    crossfade_pos: usize,
    /// `true` while a raised-cosine hot-degrade tail is actively blending out.
    crossfade_active: bool,

    // Telemetry counters.
    hot_degrade_count: u64,
    backend_error_count: u64,
    frames_processed: u64,
}

impl BvcL2bTseStage<PassthroughTseFallback> {
    /// Constructs an offline zero-allocation passthrough fallback stage.
    pub fn passthrough(config: TseConfig) -> Self {
        let mut stage = Self::new(config, PassthroughTseFallback, false);
        stage.fallback_reason = Some(TseFallbackReason::PassthroughBackend);
        stage
    }
}

impl BvcL2bTseStage<Box<dyn StreamingTseBackend>> {
    /// Resolves and SHA-256-verifies the configured TSE model via [`ModelRegistry`],
    /// constructing the backend with `backend_factory` on success or falling back
    /// cleanly to [`PassthroughTseFallback`] when weights are missing, unverified,
    /// or fail to initialize.
    pub fn from_model_registry<F, B>(
        config: TseConfig,
        registry: &ModelRegistry,
        backend_factory: F,
    ) -> Self
    where
        F: FnOnce(&VerifiedTseModel) -> Result<B, TseError>,
        B: StreamingTseBackend + 'static,
    {
        let sanitized = config.sanitized();
        match resolve_verified_tse_model(registry, &sanitized.model_id) {
            Ok(verified) => match backend_factory(&verified) {
                Ok(backend) => Self::new(sanitized, Box::new(backend), true),
                Err(_) => {
                    let mut stage = Self::new(
                        sanitized,
                        Box::new(PassthroughTseFallback) as Box<dyn StreamingTseBackend>,
                        false,
                    );
                    stage.fallback_reason = Some(TseFallbackReason::BackendInitFailed);
                    let _ = stage.watchdog.force_degrade();
                    stage
                }
            },
            Err(err) => {
                let reason = match err {
                    TseError::ModelNotInstalled => TseFallbackReason::ModelMissing,
                    _ => TseFallbackReason::ModelUnverified,
                };
                let mut stage = Self::new(
                    sanitized,
                    Box::new(PassthroughTseFallback) as Box<dyn StreamingTseBackend>,
                    false,
                );
                stage.fallback_reason = Some(reason);
                let _ = stage.watchdog.force_degrade();
                stage
            }
        }
    }
}

impl<B: StreamingTseBackend> BvcL2bTseStage<B> {
    /// Creates a new L2b TSE stage with preallocated scratch and raised-cosine
    /// crossfade tail buffers.
    pub fn new(config: TseConfig, backend: B, model_verified: bool) -> Self {
        let config = config.sanitized();
        let frame_samples = config.frame_samples;
        let crossfade_samples = config.crossfade_samples;
        let mut watchdog = RtfWatchdog::new(
            VoiceEnhancementTier::VoiceIsolationProTse,
            config.watchdog_config(),
        );

        let fallback_reason = if !backend.is_neural_active() {
            let _ = watchdog.force_degrade();
            Some(TseFallbackReason::PassthroughBackend)
        } else if !model_verified {
            let _ = watchdog.force_degrade();
            Some(TseFallbackReason::ModelUnverified)
        } else {
            None
        };

        Self {
            dry_buf: vec![0.0; frame_samples],
            enhanced_buf: vec![0.0; frame_samples],
            crossfade_tail: vec![0.0; crossfade_samples],
            raised_cosine_lut: build_raised_cosine_fade_out_lut(crossfade_samples),
            crossfade_pos: 0,
            crossfade_active: false,
            config,
            backend,
            speaker_embedding: None,
            watchdog,
            model_verified,
            fallback_reason,
            was_tse_active: false,
            hot_degrade_count: 0,
            backend_error_count: 0,
            frames_processed: 0,
        }
    }

    pub fn config(&self) -> &TseConfig {
        &self.config
    }

    pub fn backend(&self) -> &B {
        &self.backend
    }

    pub fn backend_mut(&mut self) -> &mut B {
        &mut self.backend
    }

    pub fn watchdog(&self) -> &RtfWatchdog {
        &self.watchdog
    }

    pub fn active_tier(&self) -> VoiceEnhancementTier {
        self.watchdog.active_tier()
    }

    pub fn fallback_reason(&self) -> Option<TseFallbackReason> {
        self.fallback_reason
    }

    pub fn is_crossfade_active(&self) -> bool {
        self.crossfade_active
    }

    pub fn has_speaker_embedding(&self) -> bool {
        self.speaker_embedding.is_some()
    }

    /// Sets or clears the local read-only speaker embedding.
    ///
    /// Clearing an active embedding immediately zeroizes it on drop and arms
    /// the preallocated raised-cosine crossfade tail on the next frame.
    pub fn set_speaker_embedding(&mut self, embedding: Option<TseSpeakerEmbedding>) {
        if embedding.is_none() && self.was_tse_active {
            self.arm_crossfade_tail();
            self.was_tse_active = false;
            self.fallback_reason = Some(TseFallbackReason::MissingSpeakerEmbedding);
        } else if embedding.is_some()
            && self.fallback_reason == Some(TseFallbackReason::MissingSpeakerEmbedding)
        {
            self.fallback_reason = None;
        }
        self.speaker_embedding = embedding;
    }

    /// Deterministically deletes and zeroizes the in-memory speaker embedding.
    pub fn clear_speaker_embedding(&mut self) {
        self.set_speaker_embedding(None);
    }

    /// Explicitly retries `VoiceIsolationProTse` after a prior RTF or runtime
    /// degradation, provided verified weights and an active backend are loaded.
    pub fn retry_tse(&mut self) -> bool {
        if !self.backend.is_neural_active() || !self.model_verified {
            return false;
        }
        self.watchdog.retry_requested_tier();
        self.fallback_reason = if self.speaker_embedding.is_none() {
            Some(TseFallbackReason::MissingSpeakerEmbedding)
        } else {
            None
        };
        true
    }

    /// Returns a strictly redacted telemetry snapshot (zero embeddings or paths).
    pub fn telemetry(&self) -> TseTelemetrySnapshot {
        TseTelemetrySnapshot {
            active_tier: self.watchdog.active_tier(),
            tse_active: self.was_tse_active,
            crossfade_active: self.crossfade_active,
            model_verified: self.model_verified,
            has_speaker_embedding: self.speaker_embedding.is_some(),
            fallback_reason: self.fallback_reason,
            rtf_ema: self.watchdog.rtf_ema(),
            last_rtf: self.watchdog.last_rtf(),
            hot_degrade_count: self.hot_degrade_count,
            backend_error_count: self.backend_error_count,
            frames_processed: self.frames_processed,
        }
    }

    /// Deterministic offline processing entrypoint that feeds an explicit
    /// `simulated_duration` into [`RtfWatchdog`] without relying on wall-clock
    /// timing jitter.
    pub fn process_frame_with_duration(
        &mut self,
        tier: VoiceEnhancementTier,
        frame: &mut [f32],
        p_target: f32,
        simulated_duration: Duration,
    ) -> Result<CaptureStageOutput, CaptureStageError> {
        self.process_frame_internal(tier, frame, p_target, Some(simulated_duration))
    }

    /// Populates `crossfade_tail` from the latest wet-minus-dry delta so that
    /// `crossfade_tail[0]` equals the exact boundary delta at the final sample
    /// of the frame (guaranteeing click-free continuity at the hot-degrade edge).
    #[inline]
    fn record_delta_tail(&mut self, n: usize) {
        let tail_len = self.crossfade_tail.len();
        if n == 0 || tail_len == 0 {
            return;
        }
        // Store reversed delta anchored at `n - 1` so `tail[0] == delta[n - 1]`.
        // If `tail_len > n`, hold the oldest available delta smoothly attenuated.
        for i in 0..tail_len {
            let src_idx = if i < n { n - 1 - i } else { 0 };
            let delta = self.enhanced_buf[src_idx] - self.dry_buf[src_idx];
            self.crossfade_tail[i] = if delta.is_finite() && delta.abs() >= DENORMAL_THRESHOLD {
                delta.clamp(-2.0, 2.0)
            } else {
                0.0
            };
        }
    }

    #[inline]
    fn arm_crossfade_tail(&mut self) {
        self.crossfade_pos = 0;
        self.crossfade_active = true;
    }

    /// Applies the active raised-cosine crossfade tail onto `frame` (which
    /// currently holds sanitized dry audio), advancing `crossfade_pos`.
    #[inline]
    fn apply_crossfade_tail(&mut self, frame: &mut [f32]) {
        if !self.crossfade_active {
            return;
        }
        let tail_len = self.raised_cosine_lut.len();
        for sample in frame.iter_mut() {
            if self.crossfade_pos >= tail_len {
                self.crossfade_active = false;
                break;
            }
            let w = self.raised_cosine_lut[self.crossfade_pos];
            let delta = self.crossfade_tail[self.crossfade_pos];
            *sample = sanitize_sample(*sample + w * delta);
            self.crossfade_pos += 1;
        }
        if self.crossfade_pos >= tail_len {
            self.crossfade_active = false;
        }
    }

    fn process_frame_internal(
        &mut self,
        tier: VoiceEnhancementTier,
        frame: &mut [f32],
        p_target: f32,
        simulated_duration: Option<Duration>,
    ) -> Result<CaptureStageOutput, CaptureStageError> {
        self.frames_processed = self.frames_processed.saturating_add(1);
        let safe_p = sanitize_probability(p_target);

        if frame.is_empty() {
            return Ok(CaptureStageOutput { p_target: safe_p });
        }

        // Sanitize all incoming samples first so neither dry passthrough nor
        // backend ever observes NaN/Inf/subnormals.
        sanitize_frame(frame);

        // Guard against unexpected frame sizes without allocating or panicking.
        let n = frame.len();
        if n != self.config.frame_samples {
            if self.was_tse_active {
                self.arm_crossfade_tail();
                self.was_tse_active = false;
                self.hot_degrade_count = self.hot_degrade_count.saturating_add(1);
            }
            self.apply_crossfade_tail(frame);
            return Ok(CaptureStageOutput { p_target: safe_p });
        }

        // If upstream pipeline tier stepped below L2b TSE, hot-degrade smoothly.
        if tier != VoiceEnhancementTier::VoiceIsolationProTse {
            if self.was_tse_active {
                self.arm_crossfade_tail();
                self.was_tse_active = false;
                self.hot_degrade_count = self.hot_degrade_count.saturating_add(1);
                if self.fallback_reason.is_none() {
                    self.fallback_reason = Some(TseFallbackReason::TierDowngraded);
                }
            }
            self.apply_crossfade_tail(frame);
            return Ok(CaptureStageOutput { p_target: safe_p });
        }

        // Check internal watchdog tier, verified weights, backend capability, and embedding.
        if self.watchdog.active_tier() != VoiceEnhancementTier::VoiceIsolationProTse
            || !self.backend.is_neural_active()
            || !self.model_verified
        {
            if self.was_tse_active {
                self.arm_crossfade_tail();
                self.was_tse_active = false;
                self.hot_degrade_count = self.hot_degrade_count.saturating_add(1);
            }
            self.apply_crossfade_tail(frame);
            return Ok(CaptureStageOutput { p_target: safe_p });
        }

        let Some(embedding) = self.speaker_embedding.as_ref() else {
            self.fallback_reason = Some(TseFallbackReason::MissingSpeakerEmbedding);
            if self.was_tse_active {
                self.arm_crossfade_tail();
                self.was_tse_active = false;
                self.hot_degrade_count = self.hot_degrade_count.saturating_add(1);
            }
            self.apply_crossfade_tail(frame);
            return Ok(CaptureStageOutput { p_target: safe_p });
        };

        // Snapshot sanitized dry frame into preallocated scratch buffer.
        self.dry_buf[..n].copy_from_slice(frame);
        self.enhanced_buf[..n].fill(0.0);

        let start = Instant::now();
        let extract_res = self.backend.extract_frame(
            &self.dry_buf[..n],
            embedding.as_slice(),
            &mut self.enhanced_buf[..n],
            safe_p,
        );
        let elapsed = simulated_duration.unwrap_or_else(|| start.elapsed());

        match extract_res {
            Ok(out) => {
                let mix = self.config.mix_ratio;
                let dry_mix = 1.0 - mix;
                for i in 0..n {
                    let wet = sanitize_sample(self.enhanced_buf[i]);
                    self.enhanced_buf[i] = sanitize_sample(self.dry_buf[i] * dry_mix + wet * mix);
                }

                let decision = self.watchdog.observe_frame_duration(elapsed);
                match decision {
                    WatchdogDecision::Degraded { .. } => {
                        // Hot-degrade triggered on this frame: we already have
                        // both valid wet (`enhanced_buf`) and dry (`dry_buf`),
                        // so crossfade directly across the raised-cosine window
                        // with zero discontinuity and zero frame drops.
                        self.fallback_reason = Some(TseFallbackReason::RtfBudgetExceeded);
                        self.hot_degrade_count = self.hot_degrade_count.saturating_add(1);
                        self.was_tse_active = false;

                        let tail_len = self.raised_cosine_lut.len();
                        let direct_len = n.min(tail_len);
                        for i in 0..direct_len {
                            let w = self.raised_cosine_lut[i];
                            frame[i] = sanitize_sample(
                                w * self.enhanced_buf[i] + (1.0 - w) * self.dry_buf[i],
                            );
                        }
                        if direct_len < n {
                            frame[direct_len..n].copy_from_slice(&self.dry_buf[direct_len..n]);
                            self.crossfade_active = false;
                            self.crossfade_pos = tail_len;
                        } else if tail_len > n {
                            // Continue remaining tail seamlessly on subsequent frames.
                            self.record_delta_tail(n);
                            self.crossfade_pos = n;
                            self.crossfade_active = true;
                        } else {
                            self.crossfade_active = false;
                            self.crossfade_pos = tail_len;
                        }

                        Ok(CaptureStageOutput { p_target: safe_p })
                    }
                    WatchdogDecision::Stable { .. } | WatchdogDecision::Recovered { .. } => {
                        frame.copy_from_slice(&self.enhanced_buf[..n]);
                        self.record_delta_tail(n);
                        self.was_tse_active = true;
                        self.crossfade_active = false;
                        self.crossfade_pos = 0;
                        self.fallback_reason = None;
                        Ok(CaptureStageOutput {
                            p_target: sanitize_probability(out.p_target),
                        })
                    }
                }
            }
            Err(_) => {
                // Backend runtime error: never drop the frame. Step down one
                // tier in the cascade and blend out using the preallocated
                // raised-cosine tail from the last valid wet frame.
                self.backend_error_count = self.backend_error_count.saturating_add(1);
                self.hot_degrade_count = self.hot_degrade_count.saturating_add(1);
                self.fallback_reason = Some(TseFallbackReason::BackendRuntimeError);
                let _ = self.watchdog.force_degrade();
                if self.was_tse_active {
                    self.arm_crossfade_tail();
                    self.was_tse_active = false;
                }
                self.apply_crossfade_tail(frame);
                Ok(CaptureStageOutput { p_target: safe_p })
            }
        }
    }
}

impl<B: StreamingTseBackend> CaptureDspStage for BvcL2bTseStage<B> {
    fn process_frame(
        &mut self,
        tier: VoiceEnhancementTier,
        frame: &mut [f32],
        _far_end_ref: Option<&[f32]>,
        _linear_aec_active: bool,
        p_target: f32,
    ) -> Result<CaptureStageOutput, CaptureStageError> {
        self.process_frame_internal(tier, frame, p_target, None)
    }

    fn reset(&mut self) {
        self.backend.reset();
        self.dry_buf.fill(0.0);
        self.enhanced_buf.fill(0.0);
        self.crossfade_tail.fill(0.0);
        self.crossfade_pos = 0;
        self.crossfade_active = false;
        self.was_tse_active = false;
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::capture_pipeline::{
        CaptureDspProcessor, CapturePipelineConfig, CAPTURE_FRAME_SAMPLES,
    };
    use mumbo_core::model_registry::{
        sha256_hex, ModelCapabilities, ModelEntry, ModelFormat, ModelManifest, ModelRuntime,
        ModelTier,
    };
    use std::path::PathBuf;
    use std::sync::atomic::{AtomicU64, Ordering as AtomicOrdering};

    static TEST_DIR_COUNTER: AtomicU64 = AtomicU64::new(1);

    fn unique_temp_dir(label: &str) -> PathBuf {
        let id = TEST_DIR_COUNTER.fetch_add(1, AtomicOrdering::Relaxed);
        let dir = std::env::temp_dir().join(format!(
            "mumbo_bvc_tse_test_{label}_{}_{}",
            std::process::id(),
            id
        ));
        let _ = std::fs::remove_dir_all(&dir);
        std::fs::create_dir_all(&dir).expect("create temp dir");
        dir
    }

    fn sample_tse_manifest(model_id: &str, payload: &[u8], tier: ModelTier) -> ModelManifest {
        ModelManifest {
            schema_version: 1,
            generated_at: "2026-12-25T00:00:00Z".to_string(),
            default_mirror_urls: vec!["https://models.example.invalid/mumbo/voice/v1/".to_string()],
            models: vec![ModelEntry {
                id: model_id.to_string(),
                display_name: "Streaming Conditional TSE (L2b)".to_string(),
                family: "tse".to_string(),
                tier,
                runtime: ModelRuntime::OnnxRuntime,
                format: ModelFormat::Onnx,
                license: "Apache-2.0".to_string(),
                size_bytes: payload.len() as u64,
                checksum_algorithm: "sha256".to_string(),
                sha256: sha256_hex(payload),
                mirror_urls: vec![format!(
                    "https://models.example.invalid/mumbo/voice/v1/{model_id}.onnx"
                )],
                sample_rate_hz: 48_000,
                hop_samples: 480,
                lookahead_samples: 480,
                min_client_version: "0.3.0".to_string(),
                capabilities: ModelCapabilities {
                    requires_far_end_ref: false,
                    requires_voiceprint: true,
                    emits_target_prob: true,
                    supports_streaming: true,
                    requires_resampling_adapter: true,
                    local_only: true,
                    bundled_builtin: false,
                },
                deprecated: false,
                notes: None,
            }],
        }
    }

    /// Deterministic mock TSE backend that scales audio by a gain derived from
    /// the speaker embedding's first component and optionally injects errors or
    /// non-finite samples.
    struct MockTseBackend {
        gain: f32,
        emitted_p_target: f32,
        fail_on_call: Option<u64>,
        inject_nan_and_subnormal: bool,
        calls: u64,
        last_embedding_dim: usize,
    }

    impl MockTseBackend {
        fn new(gain: f32, emitted_p_target: f32) -> Self {
            Self {
                gain,
                emitted_p_target,
                fail_on_call: None,
                inject_nan_and_subnormal: false,
                calls: 0,
                last_embedding_dim: 0,
            }
        }
    }

    impl StreamingTseBackend for MockTseBackend {
        fn backend_name(&self) -> &'static str {
            "mock_tse_backend"
        }

        fn extract_frame(
            &mut self,
            mic_frame: &[f32],
            speaker_embedding: &[f32],
            out_enhanced: &mut [f32],
            _upstream_p_target: f32,
        ) -> Result<TseFrameOutput, CaptureStageError> {
            self.calls += 1;
            self.last_embedding_dim = speaker_embedding.len();
            if self.fail_on_call == Some(self.calls) {
                return Err(CaptureStageError::new("mock TSE runtime failure"));
            }

            // Condition output deterministically on embedding + gain.
            let cond = speaker_embedding[0].abs().max(0.5);
            for (idx, (dst, &src)) in out_enhanced.iter_mut().zip(mic_frame.iter()).enumerate() {
                if self.inject_nan_and_subnormal {
                    *dst = match idx % 4 {
                        0 => f32::NAN,
                        1 => f32::INFINITY,
                        2 => 1.0e-25,
                        _ => 2.5,
                    };
                } else {
                    *dst = src * self.gain * cond;
                }
            }

            Ok(TseFrameOutput {
                p_target: self.emitted_p_target,
            })
        }
    }

    #[test]
    fn speaker_embedding_normalizes_validates_and_redacts_debug() {
        assert_eq!(
            TseSpeakerEmbedding::from_slice(&[]).unwrap_err(),
            TseError::InvalidEmbedding("embedding must not be empty")
        );
        assert_eq!(
            TseSpeakerEmbedding::from_slice(&[0.0, 0.0, 0.0]).unwrap_err(),
            TseError::InvalidEmbedding("embedding L2 norm must be strictly positive")
        );
        assert_eq!(
            TseSpeakerEmbedding::from_slice(&[1.0, f32::NAN]).unwrap_err(),
            TseError::InvalidEmbedding("embedding contains non-finite values")
        );

        let emb = TseSpeakerEmbedding::from_slice(&[3.0, 4.0]).expect("valid embedding");
        assert_eq!(emb.dim(), 2);
        assert!((emb.as_slice()[0] - 0.6).abs() < 1e-6);
        assert!((emb.as_slice()[1] - 0.8).abs() < 1e-6);

        // Privacy invariant: Debug output must never leak vector components.
        let dbg = format!("{emb:?}");
        assert!(dbg.contains("redacted: true"));
        assert!(!dbg.contains("0.6"));
        assert!(!dbg.contains("0.8"));
    }

    #[test]
    fn sanitize_math_guards_nan_inf_subnormals_and_clamps() {
        assert_eq!(sanitize_sample(f32::NAN), 0.0);
        assert_eq!(sanitize_sample(f32::INFINITY), 0.0);
        assert_eq!(sanitize_sample(f32::NEG_INFINITY), 0.0);
        assert_eq!(sanitize_sample(1.0e-21), 0.0);
        assert_eq!(sanitize_sample(-1.0e-25), 0.0);
        assert_eq!(sanitize_sample(1.5), 1.0);
        assert_eq!(sanitize_sample(-2.25), -1.0);
        assert!((sanitize_sample(0.42) - 0.42).abs() < 1e-7);

        assert_eq!(sanitize_probability(f32::NAN), 0.0);
        assert_eq!(sanitize_probability(-0.5), 0.0);
        assert_eq!(sanitize_probability(1.7), 1.0);
        assert_eq!(sanitize_probability(1.0e-24), 0.0);
    }

    #[test]
    fn passthrough_fallback_is_clean_and_sanitizes_input() {
        let mut stage = BvcL2bTseStage::passthrough(TseConfig::default());
        assert_eq!(
            stage.fallback_reason(),
            Some(TseFallbackReason::PassthroughBackend)
        );
        assert_eq!(stage.active_tier(), VoiceEnhancementTier::VoiceLockBvc);

        let mut frame = vec![0.25_f32; CAPTURE_FRAME_SAMPLES];
        frame[0] = f32::NAN;
        frame[1] = 1.0e-24;
        frame[2] = 2.0;

        let out = stage
            .process_frame(
                VoiceEnhancementTier::VoiceIsolationProTse,
                &mut frame,
                None,
                true,
                0.75,
            )
            .expect("passthrough never errors");

        assert!((out.p_target - 0.75).abs() < 1e-6);
        assert_eq!(frame[0], 0.0);
        assert_eq!(frame[1], 0.0);
        assert_eq!(frame[2], 1.0);
        assert!((frame[3] - 0.25).abs() < 1e-6);
    }

    #[test]
    fn active_tse_conditions_on_embedding_and_applies_mix_ratio() {
        let cfg = TseConfig {
            mix_ratio: 0.5,
            ..TseConfig::default()
        };
        let backend = MockTseBackend::new(0.4, 0.92);
        let mut stage = BvcL2bTseStage::new(cfg, backend, true);

        // Without speaker embedding, falls back cleanly without calling backend.
        let mut frame = vec![0.5_f32; CAPTURE_FRAME_SAMPLES];
        let out = stage
            .process_frame_with_duration(
                VoiceEnhancementTier::VoiceIsolationProTse,
                &mut frame,
                0.6,
                Duration::from_millis(1),
            )
            .expect("missing embedding falls back cleanly");
        assert_eq!(
            stage.fallback_reason(),
            Some(TseFallbackReason::MissingSpeakerEmbedding)
        );
        assert_eq!(stage.backend().calls, 0);
        assert!((out.p_target - 0.6).abs() < 1e-6);

        // Attach embedding (unit vector [1.0, 0.0, ...]) -> backend activates.
        let emb = TseSpeakerEmbedding::from_slice(&[1.0, 0.0, 0.0, 0.0]).unwrap();
        stage.set_speaker_embedding(Some(emb));

        let mut frame = vec![0.5_f32; CAPTURE_FRAME_SAMPLES];
        let out = stage
            .process_frame_with_duration(
                VoiceEnhancementTier::VoiceIsolationProTse,
                &mut frame,
                0.6,
                Duration::from_millis(2),
            )
            .expect("active TSE frame");
        assert_eq!(stage.backend().calls, 1);
        assert_eq!(stage.backend().last_embedding_dim, 4);
        assert_eq!(stage.fallback_reason(), None);
        assert!((out.p_target - 0.92).abs() < 1e-6);

        // Expected mixed sample: dry(0.5) * 0.5 + wet(0.5 * 0.4 * 1.0 = 0.2) * 0.5 = 0.35.
        for &s in &frame {
            assert!((s - 0.35).abs() < 1e-5, "expected 0.35, got {s}");
        }
    }

    #[test]
    fn backend_non_finite_and_subnormal_outputs_are_sanitized() {
        let mut backend = MockTseBackend::new(1.0, f32::NAN);
        backend.inject_nan_and_subnormal = true;
        let mut stage = BvcL2bTseStage::new(TseConfig::default(), backend, true);
        stage.set_speaker_embedding(Some(TseSpeakerEmbedding::from_slice(&[1.0, 0.0]).unwrap()));

        let mut frame = vec![0.3_f32; CAPTURE_FRAME_SAMPLES];
        let out = stage
            .process_frame_with_duration(
                VoiceEnhancementTier::VoiceIsolationProTse,
                &mut frame,
                0.8,
                Duration::from_millis(1),
            )
            .expect("sanitized frame");

        assert_eq!(out.p_target, 0.0);
        for (idx, &s) in frame.iter().enumerate() {
            assert!(s.is_finite());
            match idx % 4 {
                0..=2 => assert_eq!(s, 0.0),
                _ => assert_eq!(s, 1.0),
            }
        }
    }

    #[test]
    fn hot_degrade_on_sustained_rtf_crossfades_smoothly_without_clicks() {
        let cfg = TseConfig {
            rtf_threshold: 0.5,
            rtf_degrade_window_frames: 5,
            crossfade_samples: CAPTURE_FRAME_SAMPLES,
            mix_ratio: 1.0,
            ..TseConfig::default()
        };
        let backend = MockTseBackend::new(0.2, 0.9);
        let mut stage = BvcL2bTseStage::new(cfg, backend, true);
        stage.set_speaker_embedding(Some(TseSpeakerEmbedding::from_slice(&[1.0, 0.0]).unwrap()));

        // 4 consecutive high-RTF frames (6 ms / 10 ms = RTF 0.6 > 0.5): still active.
        for _ in 0..4 {
            let mut frame = vec![0.8_f32; CAPTURE_FRAME_SAMPLES];
            let _ = stage
                .process_frame_with_duration(
                    VoiceEnhancementTier::VoiceIsolationProTse,
                    &mut frame,
                    0.5,
                    Duration::from_millis(6),
                )
                .unwrap();
            assert_eq!(
                stage.active_tier(),
                VoiceEnhancementTier::VoiceIsolationProTse
            );
            // Wet output: 0.8 * 0.2 = 0.16
            assert!((frame[0] - 0.16).abs() < 1e-5);
        }

        // 5th consecutive high-RTF frame triggers hot-degrade -> VoiceLockBvc with
        // raised-cosine crossfade from wet (0.16) to dry (0.8).
        let mut degrade_frame = vec![0.8_f32; CAPTURE_FRAME_SAMPLES];
        let _ = stage
            .process_frame_with_duration(
                VoiceEnhancementTier::VoiceIsolationProTse,
                &mut degrade_frame,
                0.5,
                Duration::from_millis(6),
            )
            .unwrap();

        assert_eq!(stage.active_tier(), VoiceEnhancementTier::VoiceLockBvc);
        assert_eq!(
            stage.fallback_reason(),
            Some(TseFallbackReason::RtfBudgetExceeded)
        );
        assert_eq!(stage.telemetry().hot_degrade_count, 1);

        // Verify smooth monotonic raised-cosine transition from ~0.16 -> ~0.80
        // with no step discontinuity (max sample-to-sample jump is tiny).
        assert!((degrade_frame[0] - 0.16).abs() < 0.01);
        assert!((degrade_frame[CAPTURE_FRAME_SAMPLES - 1] - 0.80).abs() < 0.01);
        for pair in degrade_frame.windows(2) {
            assert!(
                pair[1] >= pair[0] - 1e-6,
                "crossfade must advance monotonically"
            );
            assert!(
                (pair[1] - pair[0]).abs() < 0.01,
                "step discontinuity detected: {} -> {}",
                pair[0],
                pair[1]
            );
        }

        // Subsequent frame stays degraded (backend not called again) and passes dry audio cleanly.
        let calls_before = stage.backend().calls;
        let mut next_frame = vec![0.8_f32; CAPTURE_FRAME_SAMPLES];
        let _ = stage
            .process_frame_with_duration(
                VoiceEnhancementTier::VoiceIsolationProTse,
                &mut next_frame,
                0.5,
                Duration::from_millis(1),
            )
            .unwrap();
        assert_eq!(stage.backend().calls, calls_before);
        assert!((next_frame[0] - 0.8).abs() < 1e-6);
    }

    #[test]
    fn backend_runtime_error_hot_degrades_using_preallocated_tail_without_drops() {
        let mut backend = MockTseBackend::new(0.25, 0.95);
        backend.fail_on_call = Some(2);
        let cfg = TseConfig {
            crossfade_samples: CAPTURE_FRAME_SAMPLES * 2, // multi-frame 20 ms tail
            ..TseConfig::default()
        };
        let mut stage = BvcL2bTseStage::new(cfg, backend, true);
        stage.set_speaker_embedding(Some(TseSpeakerEmbedding::from_slice(&[1.0, 0.0]).unwrap()));

        // Frame 1 succeeds: dry = 0.8, wet = 0.2.
        let mut frame1 = vec![0.8_f32; CAPTURE_FRAME_SAMPLES];
        stage
            .process_frame_with_duration(
                VoiceEnhancementTier::VoiceIsolationProTse,
                &mut frame1,
                0.5,
                Duration::from_millis(1),
            )
            .unwrap();
        assert!((frame1[CAPTURE_FRAME_SAMPLES - 1] - 0.2).abs() < 1e-5);

        // Frame 2 fails inside backend -> immediate hot-degrade using preallocated
        // 2-frame raised-cosine tail (no error returned, no frame dropped).
        let mut frame2 = vec![0.8_f32; CAPTURE_FRAME_SAMPLES];
        stage
            .process_frame_with_duration(
                VoiceEnhancementTier::VoiceIsolationProTse,
                &mut frame2,
                0.5,
                Duration::from_millis(1),
            )
            .unwrap();
        assert_eq!(stage.active_tier(), VoiceEnhancementTier::VoiceLockBvc);
        assert_eq!(
            stage.fallback_reason(),
            Some(TseFallbackReason::BackendRuntimeError)
        );
        assert!(stage.is_crossfade_active());
        // Exact boundary continuity from 0.20 at end of frame 1 to ~0.20 at start of frame 2.
        assert!((frame2[0] - 0.20).abs() < 0.01);
        // Halfway through 2-frame raised-cosine tail -> ~0.50.
        assert!((frame2[CAPTURE_FRAME_SAMPLES - 1] - 0.50).abs() < 0.02);

        // Frame 3 finishes the 2nd half of the preallocated tail -> converges to dry 0.80.
        let mut frame3 = vec![0.8_f32; CAPTURE_FRAME_SAMPLES];
        stage
            .process_frame_with_duration(
                VoiceEnhancementTier::VoiceIsolationProTse,
                &mut frame3,
                0.5,
                Duration::from_millis(1),
            )
            .unwrap();
        assert!(!stage.is_crossfade_active());
        assert!((frame3[CAPTURE_FRAME_SAMPLES - 1] - 0.80).abs() < 0.01);
    }

    #[test]
    fn model_registry_sha256_verification_and_graceful_fallback() {
        let dir = unique_temp_dir("registry_verify");
        let payload = b"synthetic-bvc-tse-onnx-weights-v1";
        let manifest = sample_tse_manifest(DEFAULT_TSE_MODEL_ID, payload, ModelTier::BvcL2bTse);

        let mut registry = ModelRegistry::new(&dir, 1024 * 1024).expect("create registry");
        registry.load_manifest(manifest).expect("load manifest");

        // 1. Model missing -> graceful fallback to PassthroughTseFallback.
        let missing_stage =
            BvcL2bTseStage::from_model_registry(TseConfig::default(), &registry, |_verified| {
                Ok(MockTseBackend::new(0.5, 0.9))
            });
        assert_eq!(
            missing_stage.fallback_reason(),
            Some(TseFallbackReason::ModelMissing)
        );
        assert!(!missing_stage.telemetry().model_verified);

        // 2. Install verified weights -> resolution succeeds and backend activates.
        registry
            .install_from_bytes(DEFAULT_TSE_MODEL_ID, payload)
            .expect("install bytes");
        let verified =
            resolve_verified_tse_model(&registry, DEFAULT_TSE_MODEL_ID).expect("verified model");
        assert_eq!(verified.model_id, DEFAULT_TSE_MODEL_ID);
        assert_eq!(verified.sha256, sha256_hex(payload));
        assert!(format!("{verified:?}").contains("path_redacted: true"));

        let active_stage =
            BvcL2bTseStage::from_model_registry(TseConfig::default(), &registry, |_verified| {
                Ok(MockTseBackend::new(0.5, 0.9))
            });
        assert!(active_stage.telemetry().model_verified);
        assert_eq!(active_stage.fallback_reason(), None);
        assert_eq!(
            active_stage.active_tier(),
            VoiceEnhancementTier::VoiceIsolationProTse
        );

        // 3. Corrupt weights on disk -> SHA-256 verification fails and stage falls back cleanly.
        std::fs::write(&verified.path, b"corrupted-bvc-tse-onnx-weights-v1").expect("corrupt file");
        let corrupt_err = resolve_verified_tse_model(&registry, DEFAULT_TSE_MODEL_ID).unwrap_err();
        assert_eq!(
            corrupt_err,
            TseError::ModelVerificationFailed("checksum_mismatch")
        );

        let corrupt_stage =
            BvcL2bTseStage::from_model_registry(TseConfig::default(), &registry, |_verified| {
                Ok(MockTseBackend::new(0.5, 0.9))
            });
        assert_eq!(
            corrupt_stage.fallback_reason(),
            Some(TseFallbackReason::ModelUnverified)
        );
        assert!(!corrupt_stage.telemetry().model_verified);

        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn integrates_with_capture_dsp_processor_pipeline() {
        let mut stage =
            BvcL2bTseStage::new(TseConfig::default(), MockTseBackend::new(0.5, 0.85), true);
        stage.set_speaker_embedding(Some(
            TseSpeakerEmbedding::from_slice(&[1.0, 0.0, 0.0, 0.0]).unwrap(),
        ));

        let cfg = CapturePipelineConfig {
            requested_tier: VoiceEnhancementTier::VoiceIsolationProTse,
            post_vad_agc_enabled: false,
            ..CapturePipelineConfig::default()
        };
        let (handle, mut processor) = CaptureDspProcessor::new(cfg, stage);

        let input = vec![16_000_i16; CAPTURE_FRAME_SAMPLES];
        assert_eq!(handle.push_capture_i16(&input), CAPTURE_FRAME_SAMPLES);
        assert!(processor.process_next_frame_with_duration(Duration::from_millis(1)));

        let mut output = vec![0_i16; CAPTURE_FRAME_SAMPLES];
        assert_eq!(handle.pop_processed_i16(&mut output), CAPTURE_FRAME_SAMPLES);

        let snap = handle.telemetry();
        assert_eq!(snap.active_tier, VoiceEnhancementTier::VoiceIsolationProTse);
        assert!((snap.last_p_target - 0.85).abs() < 1e-5);
        // 16_000 * 0.5 ≈ 8_000
        assert!((output[100] - 8_000).abs() <= 2);
    }
}
