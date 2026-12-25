//! L2a local personal voiceprint enrollment, `0600` persistence adapter,
//! SHA-256-verified model registry lookup, and zero-allocation cosine gate
//! implementing [`CaptureDspStage`] (ADR 0006, Issue #434).
//!
//! # Reuse Contract
//!
//! All storage, zeroization, enrollment accumulator, and cosine-gate math
//! primitives are reused directly from [`crate::bvc_voiceprint_store`] (`#446`)
//! without re-implementation.
//!
//! # Privacy & Security Invariants
//!
//! - Voiceprint vectors are strictly **device-local** (zero upload, zero
//!   network or SFU transmission, zero logging).
//! - `Debug`, `Display`, status JSON, runtime status JSON, and error values
//!   never expose embedding floats, raw PCM samples, raw file bytes, or
//!   private absolute paths.
//! - Real-time [`BvcL2aGate::process_frame`] is lock-free, allocation-free,
//!   and performs zero file or network I/O.
//! - All audio samples, similarities, and probabilities sanitize `NaN` / `±Inf`
//!   and flush subnormals (`|x| < 1e-20`) to `0.0`.

use std::f64::consts::PI;
use std::fmt;
use std::path::PathBuf;
use std::time::{SystemTime, UNIX_EPOCH};

use mumbo_core::model_registry::{ModelRegistry, ModelRegistryError, ModelTier};
use serde::{Deserialize, Serialize};

use crate::capture_pipeline::{
    resolve_effective_mode, BypassReason, CaptureDspStage, CaptureStageError, CaptureStageOutput,
    EffectivePipelineMode, VoiceEnhancementTier,
};
use crate::{zeroize_bytes, DEFAULT_AUDIO_SAMPLE_RATE_HZ};

// Re-export all core voiceprint storage, enrollment, and cosine-gate types
// from `#446` (`bvc_voiceprint_store.rs`) so callers share one implementation.
pub use crate::bvc_voiceprint_store::{
    cosine_similarity, sanitize_cosine_similarity, CosineGateConfig, CosineGateOutput,
    CosineGatePhase, CosineGateState, CosineScoreSmoother, EnrollmentAudioBuffer, EnrollmentConfig,
    EnrollmentProgress, EnrollmentState, SpeakerEmbeddingModelKind, VoiceprintEmbedding,
    VoiceprintEnrollmentSession, VoiceprintError, VoiceprintStatus, VoiceprintStore,
    DEFAULT_COSINE_ATTACK_ALPHA, DEFAULT_COSINE_FLOOR_PROBABILITY, DEFAULT_COSINE_HOLD_DURATION_MS,
    DEFAULT_COSINE_OPEN_THRESHOLD, DEFAULT_COSINE_RELEASE_ALPHA, DEFAULT_COSINE_RELEASE_THRESHOLD,
    DEFAULT_COSINE_SMOOTHING_WINDOW, ENROLLMENT_CLIPPING_THRESHOLD_I16,
    ENROLLMENT_DEFAULT_ACTIVE_RMS_THRESHOLD, ENROLLMENT_MAX_DURATION_MS, ENROLLMENT_MAX_SAMPLES,
    ENROLLMENT_MIN_DURATION_MS, ENROLLMENT_MIN_SAMPLES, ENROLLMENT_SAMPLE_RATE_HZ,
    MAX_COSINE_SMOOTHING_WINDOW, MAX_EMBEDDING_DIM, MAX_VOICEPRINT_FILE_BYTES, MIN_VALID_NORM,
    VOICEPRINT_LOCAL_ONLY_INVARIANT,
};

/// Whether the optional `bvc-l2a-onnx` Cargo feature was enabled at compile time.
pub const BVC_L2A_ONNX_FEATURE_ENABLED: bool = cfg!(feature = "bvc-l2a-onnx");

/// Default embedding dimension emitted by [`DeterministicEmbeddingFallback`].
pub const DEFAULT_FALLBACK_EMBEDDING_DIM: usize = 32;

/// Minimum allowed embedding dimension for [`DeterministicEmbeddingFallback`].
pub const MIN_FALLBACK_EMBEDDING_DIM: usize = 4;

/// Default frame duration in milliseconds at 48 kHz / 480 samples.
pub const DEFAULT_L2A_FRAME_DURATION_MS: u64 = 10;

/// Maximum UTF-8 byte length accepted for `mumbo_voice_bvc_set_l2a_config`.
pub const MAX_L2A_CONFIG_JSON_BYTES: usize = 4_096;

/// Maximum UTF-8 byte length accepted for voiceprint storage directory paths.
pub const MAX_VOICEPRINT_DIR_BYTES: usize = 4_096;

/// Maximum PCM16 samples accepted in one C ABI enrollment push (2 s @ 48 kHz).
pub const MAX_ENROLLMENT_PUSH_SAMPLES: usize = (DEFAULT_AUDIO_SAMPLE_RATE_HZ as usize) * 2;

/// Maximum number of spectral windows averaged during multi-second enrollment
/// extraction inside [`DeterministicEmbeddingFallback`].
const MAX_ENROLLMENT_PROBE_WINDOWS: usize = 64;

/// Lowest Goertzel probe frequency in Hz for the deterministic fallback bank.
const FALLBACK_MIN_FREQ_HZ: f64 = 150.0;

/// Highest Goertzel probe frequency in Hz for the deterministic fallback bank.
const FALLBACK_MAX_FREQ_HZ: f64 = 3_800.0;

/// Subnormal flush threshold matching `dsp.rs`, `lufs_agc.rs`, `capture_pipeline.rs`, and `neural_aes.rs`.
const DENORMAL_THRESHOLD: f32 = 1.0e-20;

#[inline]
fn sanitize_audio_sample(sample: f32) -> f32 {
    if !sample.is_finite() || sample.abs() < DENORMAL_THRESHOLD {
        0.0
    } else {
        sample.clamp(-1.0, 1.0)
    }
}

#[inline]
fn sanitize_prob(value: f32) -> f32 {
    if !value.is_finite() || value.abs() < DENORMAL_THRESHOLD {
        0.0
    } else {
        value.clamp(0.0, 1.0)
    }
}

#[inline]
fn zeroize_f32_buf(buf: &mut [f32]) {
    if buf.is_empty() {
        return;
    }
    // SAFETY: `f32` accepts all bit patterns (0 == `+0.0_f32`), `buf` is uniquely
    // borrowed, and `size_of_val(buf)` bytes are initialized.
    let bytes = unsafe {
        std::slice::from_raw_parts_mut(buf.as_mut_ptr().cast::<u8>(), std::mem::size_of_val(buf))
    };
    zeroize_bytes(bytes);
}

/// Strictly redacted errors from speaker model lookup and optional ONNX setup.
/// Never echoes absolute user paths, raw mirror URLs, or model bytes.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum VoiceprintModelLookupError {
    FeatureDisabled,
    NotInstalled,
    ChecksumMismatch,
    SizeMismatch,
    PathTraversal,
    InvalidModelTier,
    BackendUnavailable,
    IoError,
    LookupFailed,
}

impl VoiceprintModelLookupError {
    /// Returns the canonical machine-readable redacted reason string.
    pub const fn code(self) -> &'static str {
        match self {
            Self::FeatureDisabled => "onnx_feature_disabled",
            Self::NotInstalled => "model_not_installed",
            Self::ChecksumMismatch => "checksum_mismatch",
            Self::SizeMismatch => "size_mismatch",
            Self::PathTraversal => "path_traversal",
            Self::InvalidModelTier => "invalid_model_tier",
            Self::BackendUnavailable => "onnx_runtime_unavailable",
            Self::IoError => "io_error",
            Self::LookupFailed => "model_lookup_failed",
        }
    }
}

impl fmt::Display for VoiceprintModelLookupError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.write_str(self.code())
    }
}

impl std::error::Error for VoiceprintModelLookupError {}

impl From<ModelRegistryError> for VoiceprintModelLookupError {
    fn from(err: ModelRegistryError) -> Self {
        match err {
            ModelRegistryError::NotFound => Self::NotInstalled,
            ModelRegistryError::ChecksumMismatch => Self::ChecksumMismatch,
            ModelRegistryError::SizeMismatch => Self::SizeMismatch,
            ModelRegistryError::PathTraversal => Self::PathTraversal,
            ModelRegistryError::IoError(_) => Self::IoError,
            _ => Self::LookupFailed,
        }
    }
}

/// Performs a read-only, SHA-256-verified lookup for a local speaker embedding
/// model artifact via [`ModelRegistry`] without network I/O or LRU mutation.
///
/// Must be invoked only on control/initialization threads, never on the audio
/// callback path.
pub fn lookup_speaker_model_path(
    registry: &ModelRegistry,
    model: SpeakerEmbeddingModelKind,
    verify_checksum: bool,
) -> Result<PathBuf, VoiceprintModelLookupError> {
    let model_id = model.model_id();
    if let Some(entry) = registry.get_entry(model_id) {
        if entry.tier != ModelTier::BvcL2a || !entry.capabilities.local_only {
            return Err(VoiceprintModelLookupError::InvalidModelTier);
        }
    }
    registry
        .resolved_model_path_readonly(model_id, verify_checksum)
        .map_err(VoiceprintModelLookupError::from)
}

/// On-device speaker-embedding extractor interface supporting `CAM++`,
/// `WeSpeaker`, and `ECAPA-TDNN` models plus the deterministic CI fallback.
///
/// Implementations must execute strictly on-device, never upload or log audio
/// or embeddings, and sanitize degenerate/non-finite outputs.
pub trait SpeakerEmbeddingExtractor: Send {
    /// Model family represented by emitted embeddings.
    fn model(&self) -> SpeakerEmbeddingModelKind;

    /// Redacted static identifier for diagnostics.
    fn backend_id(&self) -> &'static str;

    /// Output embedding dimensionality.
    fn embedding_dim(&self) -> usize;

    /// Returns `true` for deterministic fallback extractors used without ONNX.
    fn is_fallback(&self) -> bool {
        false
    }

    /// Extracts an L2-normalized embedding from normalized mono `f32` audio into
    /// caller-owned `out` with zero heap allocation on the hot path.
    ///
    /// Returns the number of floats written (`self.embedding_dim()`).
    fn extract_f32_into(
        &mut self,
        frame_f32: &[f32],
        sample_rate_hz: u32,
        out: &mut [f32],
    ) -> Result<usize, VoiceprintError>;

    /// Extracts an L2-normalized [`VoiceprintEmbedding`] from mono PCM16 audio.
    fn extract_i16(
        &mut self,
        pcm_i16: &[i16],
        sample_rate_hz: u32,
    ) -> Result<VoiceprintEmbedding, VoiceprintError>;
}

/// Deterministic, zero-dependency pure-Rust speaker-embedding fallback using a
/// log-spaced Goertzel spectral energy bank.
///
/// Suitable for offline CI, unit tests, and graceful fallback when the optional
/// `bvc-l2a-onnx` feature or verified model weights are unavailable. Produces
/// consistent unit-normalized embeddings across both 10 ms frames and 5–10 s
/// enrollment clips while clearly separating distinct synthetic frequency
/// signatures.
#[derive(Clone)]
pub struct DeterministicEmbeddingFallback {
    model: SpeakerEmbeddingModelKind,
    dim: usize,
    cached_sample_rate_hz: u32,
    cached_coeffs: Vec<f64>,
}

impl fmt::Debug for DeterministicEmbeddingFallback {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.debug_struct("DeterministicEmbeddingFallback")
            .field("model", &self.model.model_id())
            .field("dim", &self.dim)
            .field("sample_rate_hz", &self.cached_sample_rate_hz)
            .finish()
    }
}

impl DeterministicEmbeddingFallback {
    /// Creates a fallback extractor with [`DEFAULT_FALLBACK_EMBEDDING_DIM`] bins.
    pub fn new(model: SpeakerEmbeddingModelKind) -> Self {
        Self::with_dim(
            model,
            DEFAULT_FALLBACK_EMBEDDING_DIM,
            DEFAULT_AUDIO_SAMPLE_RATE_HZ,
        )
    }

    /// Creates a fallback extractor with clamped dimension (`4..=MAX_EMBEDDING_DIM`)
    /// and precomputed Goertzel coefficients for `sample_rate_hz`.
    pub fn with_dim(model: SpeakerEmbeddingModelKind, dim: usize, sample_rate_hz: u32) -> Self {
        let dim = dim.clamp(MIN_FALLBACK_EMBEDDING_DIM, MAX_EMBEDDING_DIM);
        let sr = if sample_rate_hz == 0 {
            DEFAULT_AUDIO_SAMPLE_RATE_HZ
        } else {
            sample_rate_hz
        };
        let mut cached_coeffs = Vec::with_capacity(dim);
        for k in 0..dim {
            cached_coeffs.push(goertzel_coeff_for_bin(k, dim, sr));
        }
        Self {
            model,
            dim,
            cached_sample_rate_hz: sr,
            cached_coeffs,
        }
    }

    fn coeff(&self, bin: usize, sample_rate_hz: u32) -> f64 {
        if sample_rate_hz == self.cached_sample_rate_hz {
            if let Some(&c) = self.cached_coeffs.get(bin) {
                return c;
            }
        }
        goertzel_coeff_for_bin(bin, self.dim, sample_rate_hz)
    }

    fn accumulate_goertzel_window<S>(
        &self,
        window_len: usize,
        sample_rate_hz: u32,
        mut sample_at: S,
        accum: &mut [f32],
    ) -> bool
    where
        S: FnMut(usize) -> f32,
    {
        if window_len == 0 {
            return false;
        }
        let mut energy_sum = 0.0_f64;
        for idx in 0..window_len {
            let s = f64::from(sanitize_audio_sample(sample_at(idx)));
            energy_sum += s * s;
        }
        if !energy_sum.is_finite() || energy_sum <= MIN_VALID_NORM {
            return false;
        }

        let inv_n = 1.0_f64 / window_len as f64;
        for (bin, slot) in accum.iter_mut().take(self.dim).enumerate() {
            let coeff = self.coeff(bin, sample_rate_hz);
            let mut s1 = 0.0_f64;
            let mut s2 = 0.0_f64;
            for idx in 0..window_len {
                let x = f64::from(sanitize_audio_sample(sample_at(idx)));
                let s0 = x + coeff * s1 - s2;
                s2 = s1;
                s1 = s0;
            }
            let power = s1 * s1 + s2 * s2 - coeff * s1 * s2;
            let mag = if power.is_finite() && power > 0.0 {
                power.sqrt() * inv_n
            } else {
                0.0
            };
            let mag_f32 = sanitize_audio_sample(mag as f32);
            *slot += mag_f32;
        }
        true
    }

    fn normalize_into(&self, buf: &mut [f32]) -> Result<usize, VoiceprintError> {
        let slice = buf
            .get_mut(..self.dim)
            .ok_or(VoiceprintError::InvalidEmbedding(
                "output embedding buffer too small",
            ))?;
        let mut sum_sq = 0.0_f64;
        for val in slice.iter_mut() {
            if !val.is_finite() || val.abs() < DENORMAL_THRESHOLD {
                *val = 0.0;
            }
            let d = f64::from(*val);
            sum_sq += d * d;
        }
        if !sum_sq.is_finite() || sum_sq <= MIN_VALID_NORM {
            slice.fill(0.0);
            return Err(VoiceprintError::ZeroNorm);
        }
        let inv_norm = 1.0_f64 / sum_sq.sqrt();
        for val in slice.iter_mut() {
            let scaled = f64::from(*val) * inv_norm;
            *val = if scaled.is_finite() {
                let f = scaled as f32;
                if f.abs() < DENORMAL_THRESHOLD {
                    0.0
                } else {
                    f
                }
            } else {
                0.0
            };
        }
        Ok(self.dim)
    }
}

fn goertzel_coeff_for_bin(bin: usize, dim: usize, sample_rate_hz: u32) -> f64 {
    let sr = f64::from(sample_rate_hz.max(1));
    let max_freq = (sr * 0.45).clamp(FALLBACK_MIN_FREQ_HZ + 1.0, FALLBACK_MAX_FREQ_HZ);
    let min_freq = FALLBACK_MIN_FREQ_HZ.min(max_freq * 0.5).max(20.0);
    let ratio = max_freq / min_freq;
    let t = if dim <= 1 {
        0.0
    } else {
        bin as f64 / (dim - 1) as f64
    };
    let freq = min_freq * ratio.powf(t);
    let omega = (2.0 * PI * freq) / sr;
    2.0 * omega.cos()
}

fn probe_window_bounds(total_len: usize, sample_rate_hz: u32) -> (usize, usize) {
    let target_window = (sample_rate_hz as usize / 100).clamp(128, 960);
    let window_len = total_len.min(target_window);
    if window_len == 0 {
        return (0, 1);
    }
    let total_windows = (total_len / window_len).max(1);
    let step_windows = total_windows.div_ceil(MAX_ENROLLMENT_PROBE_WINDOWS);
    let stride = window_len.saturating_mul(step_windows).max(window_len);
    (window_len, stride)
}

impl SpeakerEmbeddingExtractor for DeterministicEmbeddingFallback {
    fn model(&self) -> SpeakerEmbeddingModelKind {
        self.model
    }

    fn backend_id(&self) -> &'static str {
        "deterministic_fallback"
    }

    fn embedding_dim(&self) -> usize {
        self.dim
    }

    fn is_fallback(&self) -> bool {
        true
    }

    fn extract_f32_into(
        &mut self,
        frame_f32: &[f32],
        sample_rate_hz: u32,
        out: &mut [f32],
    ) -> Result<usize, VoiceprintError> {
        if out.len() < self.dim {
            return Err(VoiceprintError::InvalidEmbedding(
                "output embedding buffer too small",
            ));
        }
        let target = &mut out[..self.dim];
        target.fill(0.0);
        if frame_f32.is_empty() || sample_rate_hz == 0 {
            return Err(VoiceprintError::ZeroNorm);
        }

        let (window_len, stride) = probe_window_bounds(frame_f32.len(), sample_rate_hz);
        let mut active_windows = 0usize;
        let mut offset = 0usize;
        while offset + window_len <= frame_f32.len() {
            let window = &frame_f32[offset..offset + window_len];
            if self.accumulate_goertzel_window(window_len, sample_rate_hz, |i| window[i], target) {
                active_windows += 1;
            }
            offset = offset.saturating_add(stride);
        }

        if active_windows == 0 {
            target.fill(0.0);
            return Err(VoiceprintError::ZeroNorm);
        }
        let inv_w = 1.0_f32 / active_windows as f32;
        for val in target.iter_mut() {
            *val *= inv_w;
        }
        self.normalize_into(target)
    }

    fn extract_i16(
        &mut self,
        pcm_i16: &[i16],
        sample_rate_hz: u32,
    ) -> Result<VoiceprintEmbedding, VoiceprintError> {
        if pcm_i16.is_empty() || sample_rate_hz == 0 {
            return Err(VoiceprintError::ZeroNorm);
        }
        let mut out = vec![0.0_f32; self.dim];
        let (window_len, stride) = probe_window_bounds(pcm_i16.len(), sample_rate_hz);
        let mut active_windows = 0usize;
        let mut offset = 0usize;
        while offset + window_len <= pcm_i16.len() {
            let window = &pcm_i16[offset..offset + window_len];
            if self.accumulate_goertzel_window(
                window_len,
                sample_rate_hz,
                |i| f32::from(window[i]) / 32_768.0,
                &mut out,
            ) {
                active_windows += 1;
            }
            offset = offset.saturating_add(stride);
        }

        if active_windows == 0 {
            zeroize_f32_buf(&mut out);
            return Err(VoiceprintError::ZeroNorm);
        }
        let inv_w = 1.0_f32 / active_windows as f32;
        for val in &mut out {
            *val *= inv_w;
        }
        if let Err(err) = self.normalize_into(&mut out) {
            zeroize_f32_buf(&mut out);
            return Err(err);
        }
        VoiceprintEmbedding::new_normalized(self.model, out)
    }
}

/// Optional feature-gated ONNX speaker-embedding extractor hook.
///
/// The `bvc-l2a-onnx = []` feature intentionally ships with zero C++ ONNX
/// Runtime dependency in this crate revision, so initialization verifies the
/// artifact via [`ModelRegistry`] and fails closed with
/// [`VoiceprintModelLookupError::BackendUnavailable`] when no runtime is linked.
#[cfg(feature = "bvc-l2a-onnx")]
pub struct OnnxSpeakerEmbeddingExtractor {
    model: SpeakerEmbeddingModelKind,
    dim: usize,
}

#[cfg(feature = "bvc-l2a-onnx")]
impl fmt::Debug for OnnxSpeakerEmbeddingExtractor {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.debug_struct("OnnxSpeakerEmbeddingExtractor")
            .field("model", &self.model.model_id())
            .field("dim", &self.dim)
            .field("backend", &"onnx_unavailable")
            .finish()
    }
}

#[cfg(feature = "bvc-l2a-onnx")]
impl OnnxSpeakerEmbeddingExtractor {
    /// Verifies the requested speaker model in `registry` via read-only SHA-256
    /// lookup and fails closed because no ONNX Runtime backend is linked yet.
    pub fn try_from_registry(
        registry: &ModelRegistry,
        model: SpeakerEmbeddingModelKind,
        verify_checksum: bool,
    ) -> Result<Self, VoiceprintModelLookupError> {
        let _verified_path = lookup_speaker_model_path(registry, model, verify_checksum)?;
        Err(VoiceprintModelLookupError::BackendUnavailable)
    }
}

#[cfg(feature = "bvc-l2a-onnx")]
impl SpeakerEmbeddingExtractor for OnnxSpeakerEmbeddingExtractor {
    fn model(&self) -> SpeakerEmbeddingModelKind {
        self.model
    }

    fn backend_id(&self) -> &'static str {
        "onnx_runtime"
    }

    fn embedding_dim(&self) -> usize {
        self.dim
    }

    fn extract_f32_into(
        &mut self,
        _frame_f32: &[f32],
        _sample_rate_hz: u32,
        _out: &mut [f32],
    ) -> Result<usize, VoiceprintError> {
        Err(VoiceprintError::InvalidModel("onnx runtime unavailable"))
    }

    fn extract_i16(
        &mut self,
        _pcm_i16: &[i16],
        _sample_rate_hz: u32,
    ) -> Result<VoiceprintEmbedding, VoiceprintError> {
        Err(VoiceprintError::InvalidModel("onnx runtime unavailable"))
    }
}

/// Builds a speaker-embedding extractor for `model`, optionally consulting a
/// [`ModelRegistry`] on control paths. Never panics or blocks on network I/O;
/// returns a redacted `fallback_reason` whenever falling back to
/// [`DeterministicEmbeddingFallback`].
pub fn build_speaker_extractor(
    registry: Option<&ModelRegistry>,
    model: SpeakerEmbeddingModelKind,
    verify_checksum: bool,
) -> (Box<dyn SpeakerEmbeddingExtractor>, Option<&'static str>) {
    #[cfg(feature = "bvc-l2a-onnx")]
    {
        match registry {
            Some(reg) => {
                match OnnxSpeakerEmbeddingExtractor::try_from_registry(reg, model, verify_checksum)
                {
                    Ok(extractor) => (Box::new(extractor), None),
                    Err(err) => (
                        Box::new(DeterministicEmbeddingFallback::new(model)),
                        Some(err.code()),
                    ),
                }
            }
            None => (
                Box::new(DeterministicEmbeddingFallback::new(model)),
                Some(VoiceprintModelLookupError::NotInstalled.code()),
            ),
        }
    }

    #[cfg(not(feature = "bvc-l2a-onnx"))]
    {
        let _ = (registry, verify_checksum);
        (
            Box::new(DeterministicEmbeddingFallback::new(model)),
            Some(VoiceprintModelLookupError::FeatureDisabled.code()),
        )
    }
}

/// Configuration for [`BvcL2aGate`], combining L2a sliding-window cosine
/// gating, hysteresis, and soft-attenuation `p_target` refinement.
#[derive(Debug, Clone, Copy, PartialEq, Serialize, Deserialize)]
#[serde(default)]
pub struct VoiceprintGateConfig {
    pub enabled: bool,
    pub model: SpeakerEmbeddingModelKind,
    pub sample_rate_hz: u32,
    pub frame_duration_ms: u64,
    pub open_threshold: f32,
    pub release_threshold: f32,
    pub hold_duration_ms: u64,
    pub smoothing_window_frames: usize,
    pub floor_probability: f32,
    pub attack_alpha: f32,
    pub release_alpha: f32,
    pub soft_attenuation_strength: f32,
    pub attenuate_audio_in_place: bool,
    pub combine_with_l1_p_target: bool,
}

impl Default for VoiceprintGateConfig {
    fn default() -> Self {
        Self {
            enabled: true,
            model: SpeakerEmbeddingModelKind::CamPlusPlus,
            sample_rate_hz: DEFAULT_AUDIO_SAMPLE_RATE_HZ,
            frame_duration_ms: DEFAULT_L2A_FRAME_DURATION_MS,
            open_threshold: DEFAULT_COSINE_OPEN_THRESHOLD,
            release_threshold: DEFAULT_COSINE_RELEASE_THRESHOLD,
            hold_duration_ms: DEFAULT_COSINE_HOLD_DURATION_MS,
            smoothing_window_frames: DEFAULT_COSINE_SMOOTHING_WINDOW,
            floor_probability: DEFAULT_COSINE_FLOOR_PROBABILITY,
            attack_alpha: DEFAULT_COSINE_ATTACK_ALPHA,
            release_alpha: DEFAULT_COSINE_RELEASE_ALPHA,
            soft_attenuation_strength: 1.0,
            attenuate_audio_in_place: false,
            combine_with_l1_p_target: true,
        }
    }
}

impl VoiceprintGateConfig {
    /// Returns a sanitized copy with finite, bounded thresholds and valid ordering.
    pub fn sanitized(self) -> Self {
        let cosine = self.to_cosine_gate_config().sanitized();
        let sample_rate_hz = if self.sample_rate_hz == 0 {
            DEFAULT_AUDIO_SAMPLE_RATE_HZ
        } else {
            self.sample_rate_hz
        };
        let frame_duration_ms = if self.frame_duration_ms == 0 {
            DEFAULT_L2A_FRAME_DURATION_MS
        } else {
            self.frame_duration_ms
        };
        let soft_attenuation_strength = if self.soft_attenuation_strength.is_finite() {
            self.soft_attenuation_strength.clamp(0.0, 1.0)
        } else {
            1.0
        };
        Self {
            enabled: self.enabled,
            model: self.model,
            sample_rate_hz,
            frame_duration_ms,
            open_threshold: cosine.open_threshold,
            release_threshold: cosine.release_threshold,
            hold_duration_ms: cosine.hold_duration_ms,
            smoothing_window_frames: cosine.smoothing_window_frames,
            floor_probability: cosine.floor_probability,
            attack_alpha: cosine.attack_alpha,
            release_alpha: cosine.release_alpha,
            soft_attenuation_strength,
            attenuate_audio_in_place: self.attenuate_audio_in_place,
            combine_with_l1_p_target: self.combine_with_l1_p_target,
        }
    }

    /// Converts gate hysteresis parameters into [`CosineGateConfig`].
    pub fn to_cosine_gate_config(&self) -> CosineGateConfig {
        CosineGateConfig {
            open_threshold: self.open_threshold,
            release_threshold: self.release_threshold,
            hold_duration_ms: self.hold_duration_ms,
            smoothing_window_frames: self.smoothing_window_frames,
            floor_probability: self.floor_probability,
            attack_alpha: self.attack_alpha,
            release_alpha: self.release_alpha,
        }
    }
}

/// Lock-free, zero-allocation-per-frame L2a personal voiceprint gate
/// implementing [`CaptureDspStage`].
///
/// Reuses [`CosineGateState`] and [`VoiceprintEmbedding`] from
/// [`crate::bvc_voiceprint_store`] and refines upstream L1 `p_target`
/// (defaulting to `1.0` when omitted via [`Self::process_with_optional_l1`]).
pub struct BvcL2aGate {
    config: VoiceprintGateConfig,
    extractor: Box<dyn SpeakerEmbeddingExtractor>,
    enrolled: Option<VoiceprintEmbedding>,
    cosine_gate: CosineGateState,
    candidate_buf: Vec<f32>,
    fallback_reason: Option<&'static str>,
    last_output: CosineGateOutput,
    last_p_target: f32,
    smoothed_gain: f32,
}

impl fmt::Debug for BvcL2aGate {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.debug_struct("BvcL2aGate")
            .field("enabled", &self.config.enabled)
            .field("model", &self.config.model.model_id())
            .field("backend", &self.extractor.backend_id())
            .field("fallback_reason", &self.fallback_reason)
            .field("enrolled", &self.enrolled.is_some())
            .field(
                "embedding_dim",
                &self.enrolled.as_ref().map(VoiceprintEmbedding::dim),
            )
            .field("phase", &self.cosine_gate.phase())
            .field("last_p_target", &self.last_p_target)
            .field("embedding_values", &"<redacted>")
            .finish()
    }
}

impl Drop for BvcL2aGate {
    fn drop(&mut self) {
        self.clear_enrollment();
        zeroize_f32_buf(&mut self.candidate_buf);
    }
}

impl BvcL2aGate {
    /// Creates an L2a gate backed by [`DeterministicEmbeddingFallback`].
    pub fn new(config: VoiceprintGateConfig) -> Self {
        let config = config.sanitized();
        let (extractor, fallback_reason) = build_speaker_extractor(None, config.model, false);
        Self::with_extractor(config, extractor, fallback_reason)
    }

    /// Creates an L2a gate backed by a caller-supplied extractor and optional
    /// redacted `fallback_reason`.
    pub fn with_extractor(
        config: VoiceprintGateConfig,
        extractor: Box<dyn SpeakerEmbeddingExtractor>,
        fallback_reason: Option<&'static str>,
    ) -> Self {
        let config = config.sanitized();
        let dim = extractor.embedding_dim().clamp(1, MAX_EMBEDDING_DIM);
        let cosine_gate = CosineGateState::new(config.to_cosine_gate_config());
        Self {
            config,
            extractor,
            enrolled: None,
            cosine_gate,
            candidate_buf: vec![0.0_f32; dim],
            fallback_reason,
            last_output: CosineGateOutput::default(),
            last_p_target: 1.0,
            smoothed_gain: 1.0,
        }
    }

    /// Creates an L2a gate resolving optional model weights via `registry`
    /// without network I/O.
    pub fn from_registry(
        config: VoiceprintGateConfig,
        registry: &ModelRegistry,
        verify_checksum: bool,
    ) -> Self {
        let config = config.sanitized();
        let (extractor, fallback_reason) =
            build_speaker_extractor(Some(registry), config.model, verify_checksum);
        Self::with_extractor(config, extractor, fallback_reason)
    }

    pub fn config(&self) -> VoiceprintGateConfig {
        self.config
    }

    pub fn backend_id(&self) -> &'static str {
        self.extractor.backend_id()
    }

    pub fn fallback_reason(&self) -> Option<&'static str> {
        self.fallback_reason
    }

    pub fn is_enrolled(&self) -> bool {
        self.enrolled.is_some()
    }

    pub fn last_output(&self) -> CosineGateOutput {
        self.last_output
    }

    pub fn last_p_target(&self) -> f32 {
        self.last_p_target
    }

    pub fn smoothed_gain(&self) -> f32 {
        self.smoothed_gain
    }

    pub fn set_config(&mut self, config: VoiceprintGateConfig) {
        let sanitized = config.sanitized();
        let model_changed = sanitized.model != self.config.model;
        self.config = sanitized;
        self.cosine_gate = CosineGateState::new(self.config.to_cosine_gate_config());
        if model_changed {
            let (extractor, fallback_reason) =
                build_speaker_extractor(None, self.config.model, false);
            let dim = extractor.embedding_dim().clamp(1, MAX_EMBEDDING_DIM);
            self.extractor = extractor;
            self.fallback_reason = fallback_reason;
            zeroize_f32_buf(&mut self.candidate_buf);
            self.candidate_buf.resize(dim, 0.0);
        }
    }

    /// Replaces the in-memory enrolled voiceprint with an L2-normalized copy,
    /// zeroizing any previously stored embedding first.
    pub fn set_enrollment(
        &mut self,
        embedding: VoiceprintEmbedding,
    ) -> Result<(), VoiceprintError> {
        let normalized = embedding.to_normalized()?;
        if let Some(mut old) = self.enrolled.take() {
            old.zeroize();
        }
        self.enrolled = Some(normalized);
        self.cosine_gate.reset();
        self.last_output = CosineGateOutput::default();
        self.last_p_target = 1.0;
        self.smoothed_gain = 1.0;
        Ok(())
    }

    /// Volatile-zeroizes and removes the in-memory enrolled voiceprint.
    pub fn clear_enrollment(&mut self) {
        if let Some(mut old) = self.enrolled.take() {
            old.zeroize();
        }
        zeroize_f32_buf(&mut self.candidate_buf);
        self.cosine_gate.reset();
        self.last_output = CosineGateOutput::default();
        self.last_p_target = 1.0;
        self.smoothed_gain = 1.0;
    }

    /// Convenience helper accepting an optional upstream L1 `p_target`
    /// (`None` defaults to `1.0`).
    pub fn process_with_optional_l1(
        &mut self,
        tier: VoiceEnhancementTier,
        frame: &mut [f32],
        p_target_l1: Option<f32>,
    ) -> Result<CaptureStageOutput, CaptureStageError> {
        self.process_frame(tier, frame, None, true, p_target_l1.unwrap_or(1.0))
    }

    /// Extracts an L2-normalized embedding from mono PCM16 audio using the
    /// gate's active extractor (control/enrollment path).
    pub fn extract_enrollment_i16(
        &mut self,
        pcm_i16: &[i16],
        sample_rate_hz: u32,
    ) -> Result<VoiceprintEmbedding, VoiceprintError> {
        self.extractor.extract_i16(pcm_i16, sample_rate_hz)
    }

    /// Replaces the active extractor (for example after changing enrollment model).
    pub fn set_extractor(
        &mut self,
        extractor: Box<dyn SpeakerEmbeddingExtractor>,
        fallback_reason: Option<&'static str>,
    ) {
        let dim = extractor.embedding_dim().clamp(1, MAX_EMBEDDING_DIM);
        self.extractor = extractor;
        self.fallback_reason = fallback_reason;
        zeroize_f32_buf(&mut self.candidate_buf);
        self.candidate_buf.resize(dim, 0.0);
    }
}

impl CaptureDspStage for BvcL2aGate {
    fn process_frame(
        &mut self,
        tier: VoiceEnhancementTier,
        frame: &mut [f32],
        _far_end_ref: Option<&[f32]>,
        _linear_aec_active: bool,
        p_target_l1: f32,
    ) -> Result<CaptureStageOutput, CaptureStageError> {
        let l1_p = sanitize_prob(p_target_l1);
        for sample in frame.iter_mut() {
            *sample = sanitize_audio_sample(*sample);
        }

        let tier_active = matches!(
            tier,
            VoiceEnhancementTier::VoiceLockBvc | VoiceEnhancementTier::VoiceIsolationProTse
        );
        if !self.config.enabled || !tier_active {
            self.last_p_target = l1_p;
            self.smoothed_gain = 1.0;
            return Ok(CaptureStageOutput { p_target: l1_p });
        }

        let Some(ref enrolled) = self.enrolled else {
            self.last_p_target = l1_p;
            self.smoothed_gain = 1.0;
            return Ok(CaptureStageOutput { p_target: l1_p });
        };

        if enrolled.model() != self.extractor.model() || enrolled.dim() > self.candidate_buf.len() {
            // Fail-safe passthrough when model/dimension does not match enrolled print.
            self.last_p_target = l1_p;
            self.smoothed_gain = 1.0;
            return Ok(CaptureStageOutput { p_target: l1_p });
        }

        let raw_sim = match self.extractor.extract_f32_into(
            frame,
            self.config.sample_rate_hz,
            &mut self.candidate_buf,
        ) {
            Ok(written) if written == enrolled.dim() => {
                let sim = cosine_similarity(enrolled.as_slice(), &self.candidate_buf[..written]);
                zeroize_f32_buf(&mut self.candidate_buf[..written]);
                sanitize_cosine_similarity(sim)
            }
            Ok(written) => {
                let clear_len = written.min(self.candidate_buf.len());
                zeroize_f32_buf(&mut self.candidate_buf[..clear_len]);
                0.0
            }
            Err(_) => {
                zeroize_f32_buf(&mut self.candidate_buf);
                0.0
            }
        };

        let gate_out = self
            .cosine_gate
            .update(raw_sim, self.config.frame_duration_ms);
        let l2a_p = sanitize_prob(gate_out.p_target);
        let refined = if self.config.combine_with_l1_p_target {
            sanitize_prob(l1_p * l2a_p)
        } else {
            l2a_p
        };

        if self.config.attenuate_audio_in_place && !frame.is_empty() {
            let target_gain =
                sanitize_prob(1.0 - self.config.soft_attenuation_strength * (1.0 - refined));
            let start_gain = self.smoothed_gain;
            let len = frame.len() as f32;
            for (idx, sample) in frame.iter_mut().enumerate() {
                let frac = (idx as f32 + 1.0) / len;
                let gain = sanitize_prob(start_gain + frac * (target_gain - start_gain));
                *sample = sanitize_audio_sample(*sample * gain);
            }
            self.smoothed_gain = target_gain;
        }

        self.last_output = gate_out;
        self.last_p_target = refined;
        Ok(CaptureStageOutput { p_target: refined })
    }

    fn reset(&mut self) {
        zeroize_f32_buf(&mut self.candidate_buf);
        self.cosine_gate.reset();
        self.last_output = CosineGateOutput::default();
        self.last_p_target = 1.0;
        self.smoothed_gain = 1.0;
    }
}

/// Strictly redacted BVC runtime status JSON schema returned by
/// `mumbo_voice_bvc_runtime_status_json`.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct BvcRuntimeStatus {
    pub requested_tier: VoiceEnhancementTier,
    pub active_tier: VoiceEnhancementTier,
    pub degraded: bool,
    pub degrade_count: u64,
    pub rtf_ema: f32,
    pub bypass_reason: BypassReason,
    pub fallback_reason: Option<String>,
    pub enrolled: bool,
}

/// Control-plane coordinator owned by each FFI [`crate::ffi::MumboVoiceHandle`]
/// session. Zeroizes active enrollment buffers and in-memory voiceprints on
/// `Drop` and never leaks paths, PCM samples, or embedding floats in errors or JSON.
pub struct BvcFfiController {
    store: Option<VoiceprintStore>,
    enrollment: Option<VoiceprintEnrollmentSession>,
    gate: BvcL2aGate,
    status: VoiceprintStatus,
    requested_tier: VoiceEnhancementTier,
    active_tier: VoiceEnhancementTier,
    hi_res_bypass: bool,
    bypass_reason: BypassReason,
    degrade_count: u64,
    rtf_ema: f32,
}

impl fmt::Debug for BvcFfiController {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.debug_struct("BvcFfiController")
            .field("store_configured", &self.store.is_some())
            .field("enrolling", &self.enrollment.is_some())
            .field("gate", &self.gate)
            .field("status", &self.status)
            .field("requested_tier", &self.requested_tier)
            .field("active_tier", &self.active_tier)
            .field("hi_res_bypass", &self.hi_res_bypass)
            .field("bypass_reason", &self.bypass_reason)
            .finish()
    }
}

impl Default for BvcFfiController {
    fn default() -> Self {
        Self::new()
    }
}

impl Drop for BvcFfiController {
    fn drop(&mut self) {
        if let Some(mut session) = self.enrollment.take() {
            session.cancel();
        }
        self.gate.clear_enrollment();
    }
}

impl BvcFfiController {
    pub fn new() -> Self {
        let requested_tier = VoiceEnhancementTier::Fallback;
        let (active_tier, bypass_reason) = resolve_tier_state(requested_tier, false);
        Self {
            store: None,
            enrollment: None,
            gate: BvcL2aGate::new(VoiceprintGateConfig::default()),
            status: VoiceprintStatus::not_enrolled(),
            requested_tier,
            active_tier,
            hi_res_bypass: false,
            bypass_reason,
            degrade_count: 0,
            rtf_ema: 0.0,
        }
    }

    /// Starts a new 5–10 s local voiceprint enrollment session.
    /// Does not write to disk until [`Self::enrollment_finalize`] succeeds.
    pub fn enrollment_start(
        &mut self,
        model_id: Option<&str>,
        store_dir: Option<&str>,
    ) -> Result<(), VoiceprintError> {
        let model = match model_id.map(str::trim).filter(|s| !s.is_empty()) {
            Some(raw) => SpeakerEmbeddingModelKind::parse(raw)?,
            None => self.gate.config().model,
        };

        if let Some(dir) = store_dir.map(str::trim).filter(|s| !s.is_empty()) {
            if dir.len() > MAX_VOICEPRINT_DIR_BYTES {
                return Err(VoiceprintError::InvalidFormat(
                    "voiceprint directory path exceeds maximum length",
                ));
            }
            self.store = Some(VoiceprintStore::new(dir)?);
        } else if self.store.is_none() {
            #[cfg(unix)]
            {
                if let Some(default_dir) = VoiceprintStore::default_posix_dir() {
                    if let Ok(store) = VoiceprintStore::new(default_dir) {
                        self.store = Some(store);
                    }
                }
            }
        }

        if let Some(mut old) = self.enrollment.take() {
            old.cancel();
        }
        self.enrollment = Some(VoiceprintEnrollmentSession::new(model));
        Ok(())
    }

    /// Appends mono PCM16 capture frames to the active enrollment session.
    pub fn enrollment_push_pcm16(
        &mut self,
        pcm_i16: &[i16],
    ) -> Result<EnrollmentProgress, VoiceprintError> {
        if pcm_i16.len() > MAX_ENROLLMENT_PUSH_SAMPLES {
            return Err(VoiceprintError::InvalidDuration(
                "enrollment push chunk exceeds maximum sample count",
            ));
        }
        let Some(ref mut session) = self.enrollment else {
            return Err(VoiceprintError::EnrollmentCancelled);
        };
        session.push_frame(pcm_i16)
    }

    /// Finalizes enrollment, extracts an L2-normalized embedding while
    /// unconditionally zeroizing raw PCM, persists atomically with `0600` mode
    /// when a store is configured, and updates redacted status metadata.
    pub fn enrollment_finalize(
        &mut self,
        now_unix_ms: u64,
    ) -> Result<VoiceprintStatus, VoiceprintError> {
        let Some(mut session) = self.enrollment.take() else {
            return Err(VoiceprintError::EnrollmentCancelled);
        };
        let model = session.model();
        let (mut extractor, fallback_reason) = build_speaker_extractor(None, model, false);
        let result = session.finalize_with_extractor(|samples, sr, _model_kind| {
            let emb = extractor.extract_i16(samples, sr)?;
            Ok(emb.as_slice().to_vec())
        });
        session.cancel();

        let (embedding, duration_ms) = result?;
        let timestamp_ms = if now_unix_ms == 0 {
            SystemTime::now()
                .duration_since(UNIX_EPOCH)
                .map(|d| d.as_millis() as u64)
                .unwrap_or(0)
        } else {
            now_unix_ms
        };

        let status = match &self.store {
            Some(store) => store.save(&embedding, duration_ms, timestamp_ms)?,
            None => VoiceprintStatus {
                enrolled: true,
                model_id: Some(model.model_id().to_string()),
                duration_ms,
                updated_at_ms: timestamp_ms,
            },
        };

        let mut cfg = self.gate.config();
        cfg.model = model;
        self.gate.set_config(cfg);
        self.gate.set_extractor(extractor, fallback_reason);
        self.gate.set_enrollment(embedding)?;
        self.status = status.clone();
        Ok(status)
    }

    /// Cancels and volatile-zeroizes any active enrollment session.
    pub fn enrollment_cancel(&mut self) {
        if let Some(mut session) = self.enrollment.take() {
            session.cancel();
        }
    }

    /// Returns strictly redacted voiceprint enrollment metadata (`{ enrolled,
    /// model_id, duration_ms, updated_at_ms }`).
    pub fn voiceprint_status(&self) -> VoiceprintStatus {
        self.status.clone()
    }

    /// Cancels active enrollment, volatile-zeroizes in-memory embedding, and
    /// zero-overwrites + deletes the persisted voiceprint file when configured.
    pub fn voiceprint_delete(&mut self) -> Result<(), VoiceprintError> {
        self.enrollment_cancel();
        self.gate.clear_enrollment();
        let store_res = match &self.store {
            Some(store) => store.delete(),
            None => Ok(()),
        };
        self.status = VoiceprintStatus::not_enrolled();
        store_res
    }

    /// Updates sanitized L2a gate configuration without leaking embedding data.
    pub fn set_l2a_config(&mut self, config: VoiceprintGateConfig) {
        let sanitized = config.sanitized();
        self.gate.set_config(sanitized);
    }

    /// Updates requested [`VoiceEnhancementTier`] and optional `hi_res_bypass`.
    pub fn set_tier(&mut self, tier: VoiceEnhancementTier, hi_res_bypass: bool) {
        self.requested_tier = tier;
        self.hi_res_bypass = hi_res_bypass;
        let (active_tier, bypass_reason) = resolve_tier_state(tier, hi_res_bypass);
        self.active_tier = active_tier;
        self.bypass_reason = bypass_reason;
    }

    /// Returns strictly redacted runtime status JSON payload without vectors or paths.
    pub fn runtime_status(&self) -> BvcRuntimeStatus {
        let fallback_reason = if !self.status.enrolled
            && matches!(
                self.requested_tier,
                VoiceEnhancementTier::VoiceLockBvc | VoiceEnhancementTier::VoiceIsolationProTse
            ) {
            Some("voiceprint_not_enrolled".to_string())
        } else {
            self.gate.fallback_reason().map(ToOwned::to_owned)
        };

        BvcRuntimeStatus {
            requested_tier: self.requested_tier,
            active_tier: self.active_tier,
            degraded: self.active_tier < self.requested_tier,
            degrade_count: self.degrade_count,
            rtf_ema: if self.rtf_ema.is_finite() && self.rtf_ema >= 0.0 {
                self.rtf_ema
            } else {
                0.0
            },
            bypass_reason: self.bypass_reason,
            fallback_reason,
            enrolled: self.status.enrolled,
        }
    }

    #[cfg(test)]
    pub(crate) fn gate_mut(&mut self) -> &mut BvcL2aGate {
        &mut self.gate
    }
}

fn resolve_tier_state(
    requested_tier: VoiceEnhancementTier,
    hi_res_bypass: bool,
) -> (VoiceEnhancementTier, BypassReason) {
    match resolve_effective_mode(crate::AudioProfile::Voice, hi_res_bypass, requested_tier) {
        EffectivePipelineMode::Active(tier) => (tier, BypassReason::None),
        EffectivePipelineMode::Bypassed(reason) => (requested_tier, reason),
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::fs;
    use std::path::Path;
    use std::sync::atomic::{AtomicU64, Ordering};

    static TEST_DIR_SEQ: AtomicU64 = AtomicU64::new(0);

    fn temp_dir(label: &str) -> PathBuf {
        let seq = TEST_DIR_SEQ.fetch_add(1, Ordering::Relaxed);
        std::env::temp_dir().join(format!(
            "mumbo_bvc_voiceprint_test_{label}_{}_{seq}",
            std::process::id()
        ))
    }

    fn cleanup_dir(dir: &Path) {
        let _ = fs::remove_dir_all(dir);
    }

    fn synth_speaker_f32(freq_a: f32, freq_b: f32, len: usize, sr: u32) -> Vec<f32> {
        let mut out = Vec::with_capacity(len);
        for i in 0..len {
            let t = i as f32 / sr as f32;
            let s = 0.45 * (2.0 * std::f32::consts::PI * freq_a * t).sin()
                + 0.35 * (2.0 * std::f32::consts::PI * freq_b * t).sin();
            out.push(s);
        }
        out
    }

    fn synth_speaker_i16(freq_a: f32, freq_b: f32, len: usize, sr: u32) -> Vec<i16> {
        synth_speaker_f32(freq_a, freq_b, len, sr)
            .into_iter()
            .map(|s| (s * 20_000.0).clamp(f32::from(i16::MIN), f32::from(i16::MAX)) as i16)
            .collect()
    }

    #[test]
    fn deterministic_fallback_separates_synthetic_speakers_and_sanitizes() {
        let mut extractor =
            DeterministicEmbeddingFallback::new(SpeakerEmbeddingModelKind::CamPlusPlus);
        let sr = DEFAULT_AUDIO_SAMPLE_RATE_HZ;

        let alice_enroll = synth_speaker_i16(220.0, 440.0, ENROLLMENT_MIN_SAMPLES, sr);
        let alice_frame = synth_speaker_f32(220.0, 440.0, 480, sr);
        let bob_frame = synth_speaker_f32(680.0, 1_360.0, 480, sr);

        let enrolled = extractor
            .extract_i16(&alice_enroll, sr)
            .expect("alice enrollment");
        assert!(enrolled.is_normalized());
        assert_eq!(enrolled.dim(), DEFAULT_FALLBACK_EMBEDDING_DIM);

        let mut cand = vec![0.0_f32; extractor.embedding_dim()];
        let n_a = extractor
            .extract_f32_into(&alice_frame, sr, &mut cand)
            .expect("alice frame");
        let sim_alice = cosine_similarity(enrolled.as_slice(), &cand[..n_a]);

        let n_b = extractor
            .extract_f32_into(&bob_frame, sr, &mut cand)
            .expect("bob frame");
        let sim_bob = cosine_similarity(enrolled.as_slice(), &cand[..n_b]);

        assert!(
            sim_alice > 0.85,
            "expected high same-speaker similarity, got {sim_alice}"
        );
        assert!(
            sim_bob < 0.35,
            "expected low different-speaker similarity, got {sim_bob}"
        );

        // Silence and non-finite buffers fail closed with ZeroNorm.
        let silence = vec![0.0_f32; 480];
        assert_eq!(
            extractor.extract_f32_into(&silence, sr, &mut cand),
            Err(VoiceprintError::ZeroNorm)
        );
        let non_finite = vec![f32::NAN, f32::INFINITY, f32::NEG_INFINITY, 1.0e-30];
        assert_eq!(
            extractor.extract_f32_into(&non_finite, sr, &mut cand),
            Err(VoiceprintError::ZeroNorm)
        );
    }

    #[test]
    fn model_registry_readonly_lookup_verifies_sha256_and_redacts_paths() {
        use mumbo_core::model_registry::{sha256_hex, ModelRegistry};

        let cache_dir = temp_dir("registry_secret_sentinel");
        cleanup_dir(&cache_dir);

        let payload = b"fake-onnx-campplus-weights-v1";
        let digest = sha256_hex(payload);
        let manifest_json = serde_json::json!({
            "schema_version": 1,
            "generated_at": "2026-12-25T00:00:00Z",
            "default_mirror_urls": ["https://models.example.invalid/mumbo/voice/v1/"],
            "models": [{
                "id": "bvc.speaker.campplus.v1",
                "display_name": "CAM++ Speaker Embedding",
                "family": "campplus",
                "tier": "bvc_l2a",
                "runtime": "onnx_runtime",
                "format": "onnx",
                "license": "Apache-2.0",
                "size_bytes": payload.len(),
                "checksum_algorithm": "sha256",
                "sha256": digest,
                "mirror_urls": ["https://models.example.invalid/mumbo/voice/v1/bvc.speaker.campplus.v1.onnx"],
                "sample_rate_hz": 48000,
                "hop_samples": 480,
                "lookahead_samples": 480,
                "min_client_version": "0.1.0",
                "capabilities": {
                    "requires_far_end_ref": false,
                    "requires_voiceprint": true,
                    "emits_target_prob": false,
                    "supports_streaming": true,
                    "requires_resampling_adapter": false,
                    "local_only": true,
                    "bundled_builtin": false
                }
            }]
        })
        .to_string();

        let mut registry = ModelRegistry::new(&cache_dir, 64 * 1024 * 1024).expect("registry");
        registry
            .load_manifest_json(&manifest_json)
            .expect("manifest");

        // Not yet installed -> redacted NotInstalled error (no path leakage).
        let missing_err =
            lookup_speaker_model_path(&registry, SpeakerEmbeddingModelKind::CamPlusPlus, true)
                .expect_err("not installed");
        assert_eq!(missing_err, VoiceprintModelLookupError::NotInstalled);
        assert!(!missing_err.to_string().contains("registry_secret_sentinel"));

        // Install valid artifact -> verified lookup succeeds.
        registry
            .install_from_bytes("bvc.speaker.campplus.v1", payload)
            .expect("install");
        let resolved =
            lookup_speaker_model_path(&registry, SpeakerEmbeddingModelKind::CamPlusPlus, true)
                .expect("verified path");
        assert!(resolved.exists());

        // Tamper on disk -> ChecksumMismatch without leaking private path.
        let mut tampered = payload.to_vec();
        tampered[0] ^= 0xFF;
        fs::write(&resolved, &tampered).expect("tamper");
        let tamper_err =
            lookup_speaker_model_path(&registry, SpeakerEmbeddingModelKind::CamPlusPlus, true)
                .expect_err("checksum mismatch");
        assert_eq!(tamper_err, VoiceprintModelLookupError::ChecksumMismatch);
        assert!(!tamper_err.to_string().contains("registry_secret_sentinel"));

        #[cfg(feature = "bvc-l2a-onnx")]
        {
            fs::write(&resolved, payload).expect("restore valid");
            let onnx_err = OnnxSpeakerEmbeddingExtractor::try_from_registry(
                &registry,
                SpeakerEmbeddingModelKind::CamPlusPlus,
                true,
            )
            .expect_err("onnx runtime unavailable");
            assert_eq!(onnx_err, VoiceprintModelLookupError::BackendUnavailable);
        }

        cleanup_dir(&cache_dir);
    }

    #[test]
    fn l2a_gate_refines_p_target_smoothly_and_handles_edge_values() {
        let sr = DEFAULT_AUDIO_SAMPLE_RATE_HZ;
        let cfg = VoiceprintGateConfig {
            enabled: true,
            model: SpeakerEmbeddingModelKind::CamPlusPlus,
            sample_rate_hz: sr,
            frame_duration_ms: 10,
            open_threshold: 0.65,
            release_threshold: 0.45,
            hold_duration_ms: 30,
            smoothing_window_frames: 2,
            floor_probability: 0.05,
            attack_alpha: 0.5,
            release_alpha: 0.25,
            soft_attenuation_strength: 1.0,
            attenuate_audio_in_place: true,
            combine_with_l1_p_target: true,
        };
        let mut gate = BvcL2aGate::new(cfg);
        let mut extractor =
            DeterministicEmbeddingFallback::new(SpeakerEmbeddingModelKind::CamPlusPlus);

        let alice_enroll = synth_speaker_i16(220.0, 440.0, ENROLLMENT_MIN_SAMPLES, sr);
        let enrolled = extractor.extract_i16(&alice_enroll, sr).expect("enroll");
        gate.set_enrollment(enrolled).expect("set enrollment");

        // Non-L2a tier passes through untouched with default L1 = 1.0.
        let mut passthrough_frame = synth_speaker_f32(680.0, 1_360.0, 480, sr);
        let orig_first = passthrough_frame[0];
        let pt_out = gate
            .process_with_optional_l1(VoiceEnhancementTier::StudioAi, &mut passthrough_frame, None)
            .expect("passthrough");
        assert_eq!(pt_out.p_target, 1.0);
        assert_eq!(passthrough_frame[0], orig_first);

        // Matching speaker on VoiceLockBvc opens gate smoothly.
        let mut last_match_p = 0.0;
        for _ in 0..6 {
            let mut frame = synth_speaker_f32(220.0, 440.0, 480, sr);
            let out = gate
                .process_with_optional_l1(VoiceEnhancementTier::VoiceLockBvc, &mut frame, None)
                .expect("alice frame");
            assert!(out.p_target.is_finite());
            assert!((0.0..=1.0).contains(&out.p_target));
            last_match_p = out.p_target;
        }
        assert!(
            last_match_p > 0.9,
            "expected open p_target near 1.0, got {last_match_p}"
        );
        assert!(gate.last_output().gate_open);

        // Upstream L1 probability combines multiplicatively.
        let mut frame_l1 = synth_speaker_f32(220.0, 440.0, 480, sr);
        let out_l1 = gate
            .process_frame(
                VoiceEnhancementTier::VoiceLockBvc,
                &mut frame_l1,
                None,
                true,
                0.4,
            )
            .expect("combined l1");
        assert!(out_l1.p_target <= 0.400_1);

        // Non-matching speaker triggers hold then smooth soft attenuation (no NaN/hard clip).
        let mut last_mismatch_p = 1.0;
        for _ in 0..16 {
            let mut frame = synth_speaker_f32(680.0, 1_360.0, 480, sr);
            let out = gate
                .process_frame(
                    VoiceEnhancementTier::VoiceLockBvc,
                    &mut frame,
                    None,
                    true,
                    1.0,
                )
                .expect("bob frame");
            assert!(out.p_target.is_finite());
            assert!(frame
                .iter()
                .all(|s| s.is_finite() && (-1.0..=1.0).contains(s)));
            last_mismatch_p = out.p_target;
        }
        assert!(
            last_mismatch_p < 0.25,
            "expected attenuated p_target for non-matching speaker, got {last_mismatch_p}"
        );
        assert!(!gate.last_output().gate_open);

        // NaN / ±Inf / subnormal frame & L1 probability sanitize cleanly.
        let mut dirty_frame = vec![
            f32::NAN,
            f32::INFINITY,
            f32::NEG_INFINITY,
            1.0e-30,
            0.2,
            -0.2,
        ];
        let dirty_out = gate
            .process_frame(
                VoiceEnhancementTier::VoiceLockBvc,
                &mut dirty_frame,
                None,
                true,
                f32::NAN,
            )
            .expect("dirty frame");
        assert_eq!(dirty_out.p_target, 0.0);
        assert_eq!(dirty_frame[0], 0.0);
        assert_eq!(dirty_frame[1], 0.0);
        assert_eq!(dirty_frame[2], 0.0);
        assert_eq!(dirty_frame[3], 0.0);
        assert!(dirty_frame.iter().all(|s| s.is_finite()));
    }

    #[test]
    fn privacy_redaction_and_controller_0600_lifecycle() {
        let secret_dir = temp_dir("private_path_sentinel");
        cleanup_dir(&secret_dir);
        let secret_dir_str = secret_dir.to_str().expect("utf8 path");

        let mut ctrl = BvcFfiController::new();
        ctrl.enrollment_start(Some("bvc.speaker.campplus.v1"), Some(secret_dir_str))
            .expect("start");

        let speech = synth_speaker_i16(240.0, 480.0, 480, DEFAULT_AUDIO_SAMPLE_RATE_HZ);
        for _ in 0..500 {
            ctrl.enrollment_push_pcm16(&speech).expect("push");
        }
        let status = ctrl
            .enrollment_finalize(1_766_000_000_000)
            .expect("finalize");
        assert!(status.enrolled);
        assert_eq!(status.model_id.as_deref(), Some("bvc.speaker.campplus.v1"));
        assert_eq!(status.duration_ms, 5_000);
        assert_eq!(status.updated_at_ms, 1_766_000_000_000);

        // Verify persisted file permissions and raw bytes do not leak anywhere.
        let file_path = secret_dir.join("voiceprint.bin");
        assert!(file_path.exists());
        #[cfg(unix)]
        {
            use std::os::unix::fs::PermissionsExt;
            let mode = fs::metadata(&file_path).expect("meta").permissions().mode() & 0o777;
            assert_eq!(mode, 0o600);
        }

        ctrl.set_tier(VoiceEnhancementTier::VoiceLockBvc, false);
        let status_json = serde_json::to_string(&ctrl.voiceprint_status()).expect("status json");
        let runtime_json = serde_json::to_string(&ctrl.runtime_status()).expect("runtime json");
        let ctrl_dbg = format!("{ctrl:?}");
        let gate_dbg = format!("{:?}", ctrl.gate_mut());

        // Strict key checks on redacted JSON outputs.
        let status_val: serde_json::Value = serde_json::from_str(&status_json).expect("val");
        let status_keys: Vec<_> = status_val
            .as_object()
            .expect("obj")
            .keys()
            .map(String::as_str)
            .collect();
        assert_eq!(
            status_keys,
            vec!["duration_ms", "enrolled", "model_id", "updated_at_ms"]
        );

        let rt_val: serde_json::Value = serde_json::from_str(&runtime_json).expect("rt val");
        let rt_keys: Vec<_> = rt_val
            .as_object()
            .expect("obj")
            .keys()
            .map(String::as_str)
            .collect();
        assert_eq!(
            rt_keys,
            vec![
                "active_tier",
                "bypass_reason",
                "degrade_count",
                "degraded",
                "enrolled",
                "fallback_reason",
                "requested_tier",
                "rtf_ema",
            ]
        );

        // Ensure zero path or embedding float leakage.
        let embedding_sample_repr = ctrl
            .gate_mut()
            .enrolled
            .as_ref()
            .expect("enrolled")
            .as_slice()
            .iter()
            .find(|v| v.abs() > 0.05)
            .map(|v| format!("{v:.4}"))
            .expect("non-zero float");
        for surface in [&status_json, &runtime_json, &ctrl_dbg, &gate_dbg] {
            assert!(!surface.contains("private_path_sentinel"));
            assert!(!surface.contains("voiceprint.bin"));
            assert!(!surface.contains(&embedding_sample_repr));
            assert!(!surface.contains("MBVP"));
        }

        // Delete removes file and clears in-memory state.
        ctrl.voiceprint_delete().expect("delete");
        assert!(!file_path.exists());
        assert!(!ctrl.voiceprint_status().enrolled);
        assert!(!ctrl.runtime_status().enrolled);

        cleanup_dir(&secret_dir);
    }

    #[test]
    fn config_sanitizes_non_finite_and_inverted_thresholds() {
        let dirty = VoiceprintGateConfig {
            open_threshold: 0.3,
            release_threshold: 0.9,
            hold_duration_ms: 50,
            smoothing_window_frames: 0,
            floor_probability: f32::NAN,
            attack_alpha: f32::INFINITY,
            release_alpha: -1.0,
            soft_attenuation_strength: 5.0,
            sample_rate_hz: 0,
            frame_duration_ms: 0,
            ..VoiceprintGateConfig::default()
        }
        .sanitized();

        assert_eq!(dirty.open_threshold, 0.3);
        assert_eq!(dirty.release_threshold, 0.3);
        assert_eq!(dirty.smoothing_window_frames, 1);
        assert_eq!(dirty.floor_probability, DEFAULT_COSINE_FLOOR_PROBABILITY);
        assert_eq!(dirty.attack_alpha, DEFAULT_COSINE_ATTACK_ALPHA);
        assert_eq!(dirty.release_alpha, 0.01);
        assert_eq!(dirty.soft_attenuation_strength, 1.0);
        assert_eq!(dirty.sample_rate_hz, DEFAULT_AUDIO_SAMPLE_RATE_HZ);
        assert_eq!(dirty.frame_duration_ms, DEFAULT_L2A_FRAME_DURATION_MS);
    }
}
