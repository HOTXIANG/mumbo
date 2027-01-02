//! Layer 1 (L1) enrollment-free near-field Background Voice Cancellation (BVC)
//! combining optional `Silero VAD` (`~1.8 MB`, SHA-256-verified via
//! `mumbo_core::model_registry`) with a causal Direct-to-Reverberant Ratio (DRR)
//! / near-field energy estimator and dual-threshold hysteresis gate.
//!
//! Architecture contract (ADR 0006, Issue #433):
//! - Zero external weights and zero heavy dependencies in default builds;
//!   `default = []` uses [`DeterministicVadFallback`] (pure-Rust energy +
//!   zero-crossing rate + spectral-tilt VAD).
//! - Optional `bvc-l1-onnx` Cargo feature provides the compile-time integration
//!   boundary for an ONNX Runtime `Silero VAD v5` backend without pulling
//!   `libonnxruntime` into default CI builds.
//! - Real-time safety: [`Decimator48To16`], [`NearFieldDrrEstimator`],
//!   [`DeterministicVadFallback`], and [`BvcL1Gate`] perform zero heap
//!   allocations, zero locks, zero disk I/O, and zero network I/O inside
//!   frame processing.
//! - Numerical safety: every input sample and external probability is sanitized
//!   (`NaN`, `±Inf`, and subnormals `< 1e-20` flushed to `0.0`) and clamped so
//!   all audio outputs remain finite in `[-1.0, 1.0]` and `p_target` remains
//!   finite in `[0.0, 1.0]`.
//! - Privacy invariant: **声纹向量仅存本机，绝不上传服务端或写入日志**. L1 is
//!   enrollment-free and stores zero speaker identities, zero biometric
//!   embeddings, and emits zero logs.

use std::f32::consts::PI;
use std::fmt;
use std::path::PathBuf;

use mumbo_core::model_registry::{ModelRegistry, ModelRegistryError};
use mumbo_core::vad::{VadConfig, VadGate, VadGateState};
use serde::{Deserialize, Serialize};

use crate::capture_pipeline::{
    CaptureDspStage, CaptureStageError, CaptureStageOutput, VoiceEnhancementTier,
};
use crate::DEFAULT_AUDIO_SAMPLE_RATE_HZ;

/// Canonical ADR 0006 catalog identifier for optional `Silero VAD v5` (~1.8 MB).
pub const BVC_L1_MODEL_ID: &str = "silero.vad.v5";
/// Canonical Mumbo capture pipeline sample rate (48 kHz).
pub const BVC_L1_INPUT_SAMPLE_RATE_HZ: u32 = DEFAULT_AUDIO_SAMPLE_RATE_HZ;
/// Native `Silero VAD v5` sample rate (16 kHz).
pub const BVC_L1_VAD_SAMPLE_RATE_HZ: u32 = 16_000;
/// Exact integer decimation factor from 48 kHz to 16 kHz.
pub const BVC_L1_DECIMATION_FACTOR: usize = 3;
/// Canonical 10 ms capture hop at 48 kHz.
pub const BVC_L1_CAPTURE_HOP_SAMPLES: usize = 480;
/// Canonical 10 ms decimated hop at 16 kHz.
pub const BVC_L1_DECIMATED_HOP_SAMPLES: usize = 160;
/// Native `Silero VAD v5` window length at 16 kHz (`32 ms`).
pub const BVC_L1_SILERO_WINDOW_SAMPLES: usize = 512;

/// Number of symmetric linear-phase FIR taps for 3:1 anti-aliasing decimation.
/// Group delay is `(31 - 1) / 2 = 15` samples at 48 kHz (`0.3125 ms`).
const DECIMATOR_FIR_TAPS: usize = 31;
/// Subnormal flush threshold aligned with `dsp.rs` and `lufs_agc.rs`.
const DENORMAL_THRESHOLD: f32 = 1.0e-20;
/// Minimum mean-square energy floor (~`-120 dBFS`) to prevent `log10(0)`.
const MIN_MEAN_SQUARE_FLOOR: f32 = 1.0e-12;
/// Minimum linear amplitude floor (~`-120 dBFS`).
const MIN_LINEAR_FLOOR: f32 = 1.0e-6;
/// Minimum finite DRR bound in dB.
const MIN_DRR_DB: f32 = -30.0;
/// Maximum finite DRR bound in dB.
const MAX_DRR_DB: f32 = 30.0;
/// Number of 10 ms frames retained in the causal DRR energy history (`320 ms`).
const DRR_HISTORY_FRAMES: usize = 32;
/// Delay offset in frames (`40 ms`) where the late reverberant tail begins.
const DRR_LATE_START_LAG: usize = 4;
/// Maximum lag in frames (`240 ms`) included in the late reverberant tail.
const DRR_LATE_END_LAG: usize = 24;
/// Number of recent frames scanned for envelope modulation depth (`250 ms`).
const DRR_MODULATION_WINDOW_FRAMES: usize = 25;

#[inline]
fn flush_denormal(value: f32) -> f32 {
    if !value.is_finite() || value.abs() < DENORMAL_THRESHOLD {
        0.0
    } else {
        value
    }
}

#[inline]
fn sanitize_audio_sample(sample: f32) -> f32 {
    if !sample.is_finite() {
        return 0.0;
    }
    let clamped = sample.clamp(-1.0, 1.0);
    if clamped.abs() < DENORMAL_THRESHOLD {
        0.0
    } else {
        clamped
    }
}

#[inline]
fn sanitize_probability(prob: f32) -> f32 {
    if prob.is_finite() {
        prob.clamp(0.0, 1.0)
    } else {
        0.0
    }
}

#[inline]
fn sanitize_finite_param(value: f32, default: f32, min: f32, max: f32) -> f32 {
    if value.is_finite() {
        value.clamp(min, max)
    } else {
        default
    }
}

#[inline]
fn linear_to_db(linear: f32) -> f32 {
    if !linear.is_finite() || linear <= MIN_LINEAR_FLOOR {
        -120.0
    } else {
        (20.0 * linear.log10()).clamp(-120.0, 0.0)
    }
}

#[inline]
fn mean_square_to_db(ms: f32) -> f32 {
    if !ms.is_finite() || ms <= MIN_MEAN_SQUARE_FLOOR {
        -120.0
    } else {
        (10.0 * ms.log10()).clamp(-120.0, 0.0)
    }
}

#[inline]
fn time_ms_to_alpha(time_ms: f32, frame_duration_ms: f32) -> f32 {
    if !time_ms.is_finite() || time_ms <= 0.0 {
        return 1.0;
    }
    let dt = if frame_duration_ms.is_finite() && frame_duration_ms > 0.0 {
        frame_duration_ms
    } else {
        10.0
    };
    (1.0 - (-dt / time_ms.max(0.1)).exp()).clamp(0.0, 1.0)
}

#[inline]
fn smoothstep(t: f32) -> f32 {
    let x = sanitize_probability(t);
    x * x * (3.0 - 2.0 * x)
}

#[inline]
fn sigmoid(x: f32) -> f32 {
    if !x.is_finite() {
        return if x == f32::INFINITY { 1.0 } else { 0.0 };
    }
    let clamped = x.clamp(-16.0, 16.0);
    1.0 / (1.0 + (-clamped).exp())
}

// ============================================================================
// Silero VAD Backend Contract & Verified Model Lookup
// ============================================================================

/// Strictly redacted error returned by [`SileroVadBackend`] and verified model lookup.
///
/// Never embeds filesystem paths, raw weights, or audio/biometric payloads.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum SileroVadError {
    /// Model artifact is missing from the local registry cache.
    ModelNotInstalled,
    /// Model artifact failed SHA-256 or size verification.
    ModelUnverified,
    /// Backend requires the optional `bvc-l1-onnx` feature / ONNX runtime provider.
    RuntimeUnavailable,
    /// Input frame length did not match the backend's expected window size.
    InvalidFrameLength,
    /// Backend emitted a non-finite probability or failed during inference.
    InferenceFailed,
}

impl fmt::Display for SileroVadError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            Self::ModelNotInstalled => f.write_str("silero vad model is not installed"),
            Self::ModelUnverified => f.write_str("silero vad model verification failed"),
            Self::RuntimeUnavailable => {
                f.write_str("optional silero vad onnx runtime backend is unavailable")
            }
            Self::InvalidFrameLength => f.write_str("silero vad input frame length mismatch"),
            Self::InferenceFailed => f.write_str("silero vad inference failed"),
        }
    }
}

impl std::error::Error for SileroVadError {}

/// Verifies an installed `Silero VAD` artifact in [`ModelRegistry`] using full
/// SHA-256 validation without mutating LRU state or logging paths/bytes.
///
/// Missing or tampered artifacts fail closed with [`SileroVadError`] so
/// [`BvcL1Gate`] falls back deterministically to [`DeterministicVadFallback`].
pub fn resolve_verified_silero_model(
    registry: &ModelRegistry,
    model_id: &str,
) -> Result<PathBuf, SileroVadError> {
    match registry.resolved_model_path_readonly(model_id, true) {
        Ok(path) => Ok(path),
        Err(ModelRegistryError::NotFound) => Err(SileroVadError::ModelNotInstalled),
        Err(_) => Err(SileroVadError::ModelUnverified),
    }
}

/// Pluggable 16 kHz speech probability backend for L1 near-field BVC.
///
/// Implementations must be strictly allocation-free, lock-free, and non-blocking
/// inside [`Self::infer_probability`].
pub trait SileroVadBackend: Send {
    /// Estimates speech probability in `[0.0, 1.0]` for a sanitized 16 kHz mono frame.
    fn infer_probability(&mut self, frame_16k: &[f32]) -> Result<f32, SileroVadError>;

    /// Expected 16 kHz window size in samples (default `512`, i.e., `32 ms`).
    fn expected_window_samples(&self) -> usize {
        BVC_L1_SILERO_WINDOW_SAMPLES
    }

    /// Returns `true` when backed by a SHA-256-verified neural model artifact.
    fn is_verified_model(&self) -> bool {
        false
    }

    /// Static identifier suitable for redacted diagnostics.
    fn backend_name(&self) -> &'static str;

    /// Resets any recurrent/internal temporal state.
    fn reset(&mut self) {}
}

/// Optional feature-gated ONNX hook for `Silero VAD v5` (~1.8 MB).
///
/// Default builds never link `libonnxruntime`. When `bvc-l1-onnx` is enabled,
/// callers may attach a verified model path or external runtime provider; if the
/// runtime provider or verified weights are absent, calls fail closed with
/// [`SileroVadError`] so [`BvcL1Gate`] seamlessly falls back to
/// [`DeterministicVadFallback`].
#[cfg(feature = "bvc-l1-onnx")]
#[derive(Debug, Clone)]
pub struct SileroOnnxVadHook {
    verified_model_present: bool,
}

#[cfg(feature = "bvc-l1-onnx")]
impl SileroOnnxVadHook {
    /// Verifies `model_id` in `registry` via SHA-256 and records availability
    /// without storing or leaking raw paths or model bytes.
    pub fn from_registry(registry: &ModelRegistry, model_id: &str) -> Result<Self, SileroVadError> {
        let _verified_path = resolve_verified_silero_model(registry, model_id)?;
        Ok(Self {
            verified_model_present: true,
        })
    }

    /// Constructs a hook representing an uninstalled model (fails closed to fallback).
    pub fn unavailable() -> Self {
        Self {
            verified_model_present: false,
        }
    }
}

#[cfg(feature = "bvc-l1-onnx")]
impl SileroVadBackend for SileroOnnxVadHook {
    fn infer_probability(&mut self, _frame_16k: &[f32]) -> Result<f32, SileroVadError> {
        if !self.verified_model_present {
            return Err(SileroVadError::ModelNotInstalled);
        }
        Err(SileroVadError::RuntimeUnavailable)
    }

    fn is_verified_model(&self) -> bool {
        self.verified_model_present
    }

    fn backend_name(&self) -> &'static str {
        "silero_vad_v5_onnx_hook"
    }
}

// ============================================================================
// Pure-Rust Deterministic VAD Fallback
// ============================================================================

/// Pure-Rust, zero-allocation energy + zero-crossing rate + spectral-tilt VAD
/// used in default CI builds and whenever optional `Silero VAD` weights are
/// missing, unverified, or unavailable.
#[derive(Debug, Clone)]
pub struct DeterministicVadFallback {
    noise_floor_ms: f32,
    initialized: bool,
    smoothed_prob: f32,
}

impl Default for DeterministicVadFallback {
    fn default() -> Self {
        Self::new()
    }
}

impl DeterministicVadFallback {
    /// Creates a new deterministic fallback VAD initialized at silence floor.
    pub fn new() -> Self {
        Self {
            noise_floor_ms: 1.0e-7, // ~-70 dBFS
            initialized: false,
            smoothed_prob: 0.0,
        }
    }

    /// Current adaptive noise-floor estimate in dBFS (always finite).
    pub fn noise_floor_dbfs(&self) -> f32 {
        mean_square_to_db(self.noise_floor_ms)
    }

    /// Most recent smoothed speech probability in `[0.0, 1.0]`.
    pub fn last_probability(&self) -> f32 {
        self.smoothed_prob
    }
}

impl SileroVadBackend for DeterministicVadFallback {
    fn infer_probability(&mut self, frame_16k: &[f32]) -> Result<f32, SileroVadError> {
        if frame_16k.is_empty() {
            self.smoothed_prob = 0.0;
            return Ok(0.0);
        }

        let mut sum_sq = 0.0_f64;
        let mut diff_sq = 0.0_f64;
        let mut zcr_count = 0usize;
        let mut prev = sanitize_audio_sample(frame_16k[0]);

        for (idx, &raw) in frame_16k.iter().enumerate() {
            let s = sanitize_audio_sample(raw);
            let sf = s as f64;
            sum_sq += sf * sf;
            if idx > 0 {
                let d = sf - (prev as f64);
                diff_sq += d * d;
                if (s >= 0.0 && prev < 0.0) || (s < 0.0 && prev >= 0.0) {
                    zcr_count += 1;
                }
            }
            prev = s;
        }

        let len = frame_16k.len();
        let frame_ms = ((sum_sq / len as f64) as f32).max(MIN_MEAN_SQUARE_FLOOR);
        let energy_db = mean_square_to_db(frame_ms);

        // Spectral-tilt proxy: ratio of first-difference energy to signal energy.
        // At 16 kHz, voiced speech sits primarily below ~3.5 kHz (low ratio ~0.01..0.9),
        // whereas broadband white hiss approaches ~2.0.
        let hf_ratio = if sum_sq > 1.0e-12 && len > 1 {
            ((diff_sq / (len - 1) as f64) / (sum_sq / len as f64)) as f32
        } else {
            2.0
        };
        let zcr = if len > 1 {
            zcr_count as f32 / (len - 1) as f32
        } else {
            0.0
        };

        // Voiced-band ZCR scoring (peaks across typical 16 kHz speech ZCR ~0.015..0.28).
        let zcr_score = if zcr <= 0.004 {
            // Near-DC / sub-bass rumble.
            0.15
        } else if zcr <= 0.02 {
            0.15 + 0.85 * smoothstep((zcr - 0.004) / 0.016)
        } else if zcr <= 0.28 {
            1.0
        } else if zcr <= 0.50 {
            1.0 - smoothstep((zcr - 0.28) / 0.22)
        } else {
            0.0
        };

        // Spectral-tilt scoring: penalizes broadband high-frequency noise (hf_ratio > 1.2).
        let tilt_score = if hf_ratio <= 0.95 {
            1.0
        } else if hf_ratio <= 1.85 {
            1.0 - smoothstep((hf_ratio - 0.95) / 0.90)
        } else {
            0.0
        };

        let tonal_speech_likelihood = (zcr_score * tilt_score).clamp(0.0, 1.0);

        // Update adaptive noise floor only conservatively so speech never pulls it up
        // quickly, while stationary background noise settles near its true level.
        if !self.initialized {
            self.noise_floor_ms = frame_ms.clamp(1.0e-7, 1.0e-3);
            self.initialized = true;
        } else if frame_ms < self.noise_floor_ms {
            // Fast downward tracking into true quiet floor.
            self.noise_floor_ms = 0.75 * self.noise_floor_ms + 0.25 * frame_ms;
        } else if tonal_speech_likelihood < 0.35 || frame_ms < self.noise_floor_ms * 2.5 {
            // Very slow upward drift only during noise-like or near-floor frames.
            self.noise_floor_ms = 0.985 * self.noise_floor_ms + 0.015 * frame_ms;
        }
        self.noise_floor_ms = self.noise_floor_ms.clamp(1.0e-8, 5.0e-3);

        let floor_db = mean_square_to_db(self.noise_floor_ms);
        let snr_db = (energy_db - floor_db).clamp(-20.0, 60.0);

        // Absolute energy guard: silence below ~-58 dBFS yields near-zero VAD.
        let abs_energy_score = smoothstep((energy_db + 58.0) / 14.0);
        // SNR above adaptive noise floor.
        let snr_score = sigmoid((snr_db - 6.0) / 3.0);

        let raw_prob = sanitize_probability(abs_energy_score * snr_score * tonal_speech_likelihood);

        // Light smoothing (fast attack, moderate release).
        let alpha = if raw_prob > self.smoothed_prob {
            0.65
        } else {
            0.35
        };
        self.smoothed_prob = flush_denormal(sanitize_probability(
            self.smoothed_prob + alpha * (raw_prob - self.smoothed_prob),
        ));

        Ok(self.smoothed_prob)
    }

    fn backend_name(&self) -> &'static str {
        "deterministic_vad_fallback"
    }

    fn reset(&mut self) {
        self.noise_floor_ms = 1.0e-7;
        self.initialized = false;
        self.smoothed_prob = 0.0;
    }
}

// ============================================================================
// Preallocated 48 kHz -> 16 kHz Anti-Aliased Decimator & Frame Accumulator
// ============================================================================

/// Explicit algorithmic latency report for [`Decimator48To16`].
#[derive(Debug, Clone, Copy, PartialEq, Serialize, Deserialize)]
pub struct DecimatorLatencyStats {
    /// Anti-aliasing FIR group delay in 48 kHz input samples (`15`).
    pub fir_group_delay_samples_48k: usize,
    /// Anti-aliasing FIR group delay in milliseconds (`0.3125 ms`).
    pub fir_group_delay_ms: f32,
    /// `Silero VAD v5` inference window size in 16 kHz samples (`512`).
    pub silero_window_samples_16k: usize,
    /// `Silero VAD v5` window duration in milliseconds (`32.0 ms`).
    pub silero_window_ms: f32,
    /// Pipeline hop duration in milliseconds (`10.0 ms` per 480-sample frame).
    pub hop_duration_ms: f32,
    /// Combined algorithmic context latency (`fir_group_delay_ms + silero_window_ms`).
    pub total_algorithmic_latency_ms: f32,
    /// Total 16 kHz decimated samples emitted since creation or last reset.
    pub total_decimated_samples: u64,
    /// Total 512-sample windows handed to the VAD backend.
    pub windows_emitted: u64,
    /// Whether the 512-sample accumulation buffer is filled with real audio.
    pub window_primed: bool,
}

/// Preallocated 3:1 anti-aliasing FIR decimator (`48 kHz -> 16 kHz`) with a
/// fixed 512-sample (`32 ms`) `Silero VAD v5` sliding accumulation buffer.
///
/// Latency profile:
/// - 31-tap symmetric Blackman-windowed sinc low-pass filter (`fc = 6.4 kHz`),
///   contributing a deterministic group delay of `15` samples at `48 kHz`
///   (`0.3125 ms`).
/// - 512-sample 16 kHz context window (`32.0 ms`) updated every 10 ms capture
///   hop (`160` decimated samples) with **zero per-frame heap allocation**.
#[derive(Debug, Clone)]
pub struct Decimator48To16 {
    coeffs: [f32; DECIMATOR_FIR_TAPS],
    delay_line: [f32; DECIMATOR_FIR_TAPS],
    delay_pos: usize,
    phase: usize,
    window_buf: [f32; BVC_L1_SILERO_WINDOW_SAMPLES],
    window_fill: usize,
    total_decimated_samples: u64,
    windows_emitted: u64,
}

impl Default for Decimator48To16 {
    fn default() -> Self {
        Self::new()
    }
}

impl Decimator48To16 {
    /// Builds a unit-DC-gain 31-tap Blackman-windowed sinc anti-aliasing filter
    /// with cutoff `6.4 kHz` at `48 kHz` (safely below the `8 kHz` Nyquist limit
    /// of the `16 kHz` output stream).
    pub fn new() -> Self {
        let mut coeffs = [0.0_f32; DECIMATOR_FIR_TAPS];
        let mid = (DECIMATOR_FIR_TAPS - 1) as f32 * 0.5;
        let fc_norm = 6_400.0 / BVC_L1_INPUT_SAMPLE_RATE_HZ as f32;
        let n_minus_1 = (DECIMATOR_FIR_TAPS - 1) as f32;
        let mut sum = 0.0_f32;

        for (i, coeff) in coeffs.iter_mut().enumerate() {
            let x = i as f32 - mid;
            let sinc = if x.abs() < 1.0e-6 {
                2.0 * fc_norm
            } else {
                (2.0 * PI * fc_norm * x).sin() / (PI * x)
            };
            let w_phase = 2.0 * PI * i as f32 / n_minus_1;
            let blackman = 0.42 - 0.5 * w_phase.cos() + 0.08 * (2.0 * w_phase).cos();
            let h = sinc * blackman;
            *coeff = h;
            sum += h;
        }

        if sum.is_finite() && sum.abs() > 1.0e-6 {
            for coeff in &mut coeffs {
                *coeff /= sum;
            }
        }

        Self {
            coeffs,
            delay_line: [0.0; DECIMATOR_FIR_TAPS],
            delay_pos: 0,
            phase: 0,
            window_buf: [0.0; BVC_L1_SILERO_WINDOW_SAMPLES],
            window_fill: 0,
            total_decimated_samples: 0,
            windows_emitted: 0,
        }
    }

    /// Resets the FIR delay line, decimation phase, and 512-sample accumulator.
    pub fn reset(&mut self) {
        self.delay_line = [0.0; DECIMATOR_FIR_TAPS];
        self.delay_pos = 0;
        self.phase = 0;
        self.window_buf = [0.0; BVC_L1_SILERO_WINDOW_SAMPLES];
        self.window_fill = 0;
        self.total_decimated_samples = 0;
        self.windows_emitted = 0;
    }

    /// Returns `true` once at least `512` real 16 kHz samples have been accumulated.
    pub fn is_window_primed(&self) -> bool {
        self.window_fill >= BVC_L1_SILERO_WINDOW_SAMPLES
    }

    /// Returns explicit latency and frame-accumulation statistics.
    pub fn latency_stats(&self) -> DecimatorLatencyStats {
        let fir_group_delay_samples_48k = (DECIMATOR_FIR_TAPS - 1) / 2;
        let fir_group_delay_ms =
            (fir_group_delay_samples_48k as f32 / BVC_L1_INPUT_SAMPLE_RATE_HZ as f32) * 1_000.0;
        let silero_window_ms =
            (BVC_L1_SILERO_WINDOW_SAMPLES as f32 / BVC_L1_VAD_SAMPLE_RATE_HZ as f32) * 1_000.0;
        let hop_duration_ms =
            (BVC_L1_CAPTURE_HOP_SAMPLES as f32 / BVC_L1_INPUT_SAMPLE_RATE_HZ as f32) * 1_000.0;

        DecimatorLatencyStats {
            fir_group_delay_samples_48k,
            fir_group_delay_ms,
            silero_window_samples_16k: BVC_L1_SILERO_WINDOW_SAMPLES,
            silero_window_ms,
            hop_duration_ms,
            total_algorithmic_latency_ms: fir_group_delay_ms + silero_window_ms,
            total_decimated_samples: self.total_decimated_samples,
            windows_emitted: self.windows_emitted,
            window_primed: self.is_window_primed(),
        }
    }

    /// Decimates a 48 kHz mono slice 3:1 into the preallocated 512-sample 16 kHz
    /// sliding window buffer with zero heap allocations.
    ///
    /// Returns the number of newly produced 16 kHz samples.
    pub fn push_48k_frame(&mut self, input_48k: &[f32]) -> usize {
        let mut produced = 0usize;

        for &raw in input_48k {
            let sample = sanitize_audio_sample(raw);
            self.delay_line[self.delay_pos] = sample;

            if self.phase == 0 {
                let mut acc = 0.0_f32;
                let mut idx = self.delay_pos;
                for &coeff in &self.coeffs {
                    acc += coeff * self.delay_line[idx];
                    if idx == 0 {
                        idx = DECIMATOR_FIR_TAPS - 1;
                    } else {
                        idx -= 1;
                    }
                }
                let decimated = sanitize_audio_sample(acc);
                self.push_decimated_sample(decimated);
                produced += 1;
            }

            self.delay_pos += 1;
            if self.delay_pos == DECIMATOR_FIR_TAPS {
                self.delay_pos = 0;
            }

            self.phase += 1;
            if self.phase == BVC_L1_DECIMATION_FACTOR {
                self.phase = 0;
            }
        }

        produced
    }

    /// Decimates a 48 kHz slice into a caller-supplied 16 kHz output buffer.
    /// Returns the number of samples written to `output_16k`.
    pub fn decimate_into(&mut self, input_48k: &[f32], output_16k: &mut [f32]) -> usize {
        let mut written = 0usize;
        for &raw in input_48k {
            let sample = sanitize_audio_sample(raw);
            self.delay_line[self.delay_pos] = sample;

            if self.phase == 0 && written < output_16k.len() {
                let mut acc = 0.0_f32;
                let mut idx = self.delay_pos;
                for &coeff in &self.coeffs {
                    acc += coeff * self.delay_line[idx];
                    if idx == 0 {
                        idx = DECIMATOR_FIR_TAPS - 1;
                    } else {
                        idx -= 1;
                    }
                }
                let decimated = sanitize_audio_sample(acc);
                output_16k[written] = decimated;
                self.push_decimated_sample(decimated);
                written += 1;
            }

            self.delay_pos += 1;
            if self.delay_pos == DECIMATOR_FIR_TAPS {
                self.delay_pos = 0;
            }

            self.phase += 1;
            if self.phase == BVC_L1_DECIMATION_FACTOR {
                self.phase = 0;
            }
        }
        written
    }

    #[inline]
    fn push_decimated_sample(&mut self, sample: f32) {
        self.window_buf.copy_within(1.., 0);
        self.window_buf[BVC_L1_SILERO_WINDOW_SAMPLES - 1] = sample;
        if self.window_fill < BVC_L1_SILERO_WINDOW_SAMPLES {
            self.window_fill += 1;
        }
        self.total_decimated_samples = self.total_decimated_samples.saturating_add(1);
    }

    /// Returns the preallocated 512-sample 16 kHz context window ready for
    /// [`SileroVadBackend::infer_probability`], and increments `windows_emitted`.
    pub fn current_window_and_mark_emitted(&mut self) -> &[f32; BVC_L1_SILERO_WINDOW_SAMPLES] {
        self.windows_emitted = self.windows_emitted.saturating_add(1);
        &self.window_buf
    }

    /// Read-only view of the current 512-sample 16 kHz context window.
    pub fn current_window(&self) -> &[f32; BVC_L1_SILERO_WINDOW_SAMPLES] {
        &self.window_buf
    }
}

// ============================================================================
// Causal Near-Field DRR Estimator
// ============================================================================

/// Frame-level acoustic proximity & reverberation metrics from [`NearFieldDrrEstimator`].
#[derive(Debug, Clone, Copy, PartialEq, Default, Serialize, Deserialize)]
pub struct DrrEstimate {
    /// Smoothed Direct-to-Reverberant Ratio estimate in dB (`[-30.0, 30.0]`).
    pub drr_db: f32,
    /// Frame RMS level in dBFS (`[-120.0, 0.0]`).
    pub rms_dbfs: f32,
    /// Frame crest factor (`20 * log10(peak / rms)`) in dB (`[0.0, 40.0]`).
    pub crest_db: f32,
    /// Envelope modulation depth across the recent causal window in dB (`[0.0, 80.0]`).
    pub modulation_depth_db: f32,
}

/// Causal early-vs-late energy ratio, crest factor, and envelope-decay DRR
/// estimator running strictly in-place with fixed preallocated buffers.
#[derive(Debug, Clone)]
pub struct NearFieldDrrEstimator {
    history_ms: [f32; DRR_HISTORY_FRAMES],
    history_pos: usize,
    history_filled: usize,
    smoothed_drr_db: f32,
    initialized: bool,
    last_estimate: DrrEstimate,
}

impl Default for NearFieldDrrEstimator {
    fn default() -> Self {
        Self::new()
    }
}

impl NearFieldDrrEstimator {
    /// Creates a new causal DRR estimator with zeroed preallocated history.
    pub fn new() -> Self {
        Self {
            history_ms: [MIN_MEAN_SQUARE_FLOOR; DRR_HISTORY_FRAMES],
            history_pos: 0,
            history_filled: 0,
            smoothed_drr_db: MIN_DRR_DB,
            initialized: false,
            last_estimate: DrrEstimate {
                drr_db: MIN_DRR_DB,
                rms_dbfs: -120.0,
                crest_db: 0.0,
                modulation_depth_db: 0.0,
            },
        }
    }

    /// Resets causal history and smoothed state.
    pub fn reset(&mut self) {
        self.history_ms = [MIN_MEAN_SQUARE_FLOOR; DRR_HISTORY_FRAMES];
        self.history_pos = 0;
        self.history_filled = 0;
        self.smoothed_drr_db = MIN_DRR_DB;
        self.initialized = false;
        self.last_estimate = DrrEstimate {
            drr_db: MIN_DRR_DB,
            rms_dbfs: -120.0,
            crest_db: 0.0,
            modulation_depth_db: 0.0,
        };
    }

    /// Returns the most recent finite [`DrrEstimate`].
    pub fn last_estimate(&self) -> DrrEstimate {
        self.last_estimate
    }

    /// Sanitizes `frame` in place (`NaN`/`±Inf`/subnormals -> `0.0`, clamped
    /// `[-1.0, 1.0]`) and updates the causal DRR estimate with zero allocations.
    pub fn process_frame(&mut self, frame: &mut [f32]) -> DrrEstimate {
        if frame.is_empty() {
            return self.last_estimate;
        }

        let mut sum_sq = 0.0_f64;
        let mut peak = 0.0_f32;
        for sample in frame.iter_mut() {
            let clean = sanitize_audio_sample(*sample);
            *sample = clean;
            let abs_s = clean.abs();
            if abs_s > peak {
                peak = abs_s;
            }
            sum_sq += (clean as f64) * (clean as f64);
        }

        let frame_ms = ((sum_sq / frame.len() as f64) as f32).max(MIN_MEAN_SQUARE_FLOOR);
        let rms = frame_ms.sqrt();
        let rms_dbfs = linear_to_db(rms);
        let crest_db = if rms > MIN_LINEAR_FLOOR && peak >= rms {
            (20.0 * (peak / rms).log10()).clamp(0.0, 40.0)
        } else {
            0.0
        };

        // Compute causal late reverberant tail energy from lagged history
        // (40 ms..=240 ms ago) before inserting the current frame.
        let mut late_sum = 0.0_f32;
        let mut late_count = 0usize;
        let available_lags = self.history_filled.min(DRR_LATE_END_LAG);
        if available_lags >= DRR_LATE_START_LAG {
            for lag in DRR_LATE_START_LAG..=available_lags {
                let idx = (self.history_pos + DRR_HISTORY_FRAMES - lag) % DRR_HISTORY_FRAMES;
                late_sum += self.history_ms[idx];
                late_count += 1;
            }
        }
        let late_ms = if late_count > 0 {
            (late_sum / late_count as f32).max(MIN_MEAN_SQUARE_FLOOR)
        } else {
            MIN_MEAN_SQUARE_FLOOR
        };

        // Push current frame energy into circular causal history.
        self.history_ms[self.history_pos] = frame_ms;
        self.history_pos = (self.history_pos + 1) % DRR_HISTORY_FRAMES;
        if self.history_filled < DRR_HISTORY_FRAMES {
            self.history_filled += 1;
        }

        // Compute envelope modulation depth and peak-to-mean ratio over the
        // preallocated causal window without sorting or heap allocation.
        let mod_count = self.history_filled.min(DRR_MODULATION_WINDOW_FRAMES);
        let mut hist_max = MIN_MEAN_SQUARE_FLOOR;
        let mut hist_min = f32::MAX;
        let mut hist_sum = 0.0_f32;
        for lag in 1..=mod_count {
            let idx = (self.history_pos + DRR_HISTORY_FRAMES - lag) % DRR_HISTORY_FRAMES;
            let e = self.history_ms[idx].max(MIN_MEAN_SQUARE_FLOOR);
            if e > hist_max {
                hist_max = e;
            }
            if e < hist_min {
                hist_min = e;
            }
            hist_sum += e;
        }
        let hist_mean = if mod_count > 0 {
            (hist_sum / mod_count as f32).max(MIN_MEAN_SQUARE_FLOOR)
        } else {
            MIN_MEAN_SQUARE_FLOOR
        };
        if hist_min == f32::MAX {
            hist_min = MIN_MEAN_SQUARE_FLOOR;
        }

        let modulation_depth_db = (10.0 * (hist_max / hist_min).log10()).clamp(0.0, 80.0);
        let peak_to_mean_db = (10.0 * (hist_max / hist_mean).log10()).clamp(0.0, 30.0);

        // Only update DRR when signal energy is above the silence floor.
        // Inter-syllable silence gaps must NOT be scored as reverberant tails
        // (they are instead captured in `history_ms` for modulation depth, and
        // `level_score` / `vad_prob` naturally suppress silent frames).
        if rms_dbfs > -65.0 {
            // Early-to-late ratio during direct-path energy bursts.
            let early_vs_late_db = if late_count > 0 {
                (10.0 * (frame_ms / late_ms).log10()).clamp(-20.0, 24.0)
            } else {
                // Before the first 40 ms lag window fills, stay neutral/slightly positive.
                4.0
            };

            // Modulation contrast: dry near-field speech drops sharply between
            // syllables (modulation_depth >= 18 dB), whereas delayed decaying
            // echoes and stationary noise smear the envelope (modulation_depth <= 10 dB).
            let mod_contrast_db = (modulation_depth_db - 14.0).clamp(-14.0, 14.0);

            // Peak-to-mean energy ratio further separates crisp direct bursts
            // from sustained diffuse reverberation tails.
            let burst_contrast_db = ((peak_to_mean_db - 3.5) * 1.4).clamp(-6.0, 8.0);

            // Direct speech exhibits healthy transient crest factor.
            let crest_component_db = ((crest_db - 6.0) * 0.45).clamp(-3.0, 4.0);

            let raw_drr_db = (0.28 * early_vs_late_db
                + 0.47 * mod_contrast_db
                + 0.15 * burst_contrast_db
                + 0.10 * crest_component_db)
                .clamp(MIN_DRR_DB, MAX_DRR_DB);

            // Smooth asymmetrically: respond promptly to dry direct bursts while
            // preventing single-frame spikes in diffuse echo tails from flapping.
            if !self.initialized {
                self.smoothed_drr_db = raw_drr_db;
                self.initialized = true;
            } else {
                let alpha = if raw_drr_db > self.smoothed_drr_db {
                    0.35
                } else {
                    0.45
                };
                self.smoothed_drr_db = flush_denormal(
                    (self.smoothed_drr_db + alpha * (raw_drr_db - self.smoothed_drr_db))
                        .clamp(MIN_DRR_DB, MAX_DRR_DB),
                );
            }
        }

        let estimate = DrrEstimate {
            drr_db: if self.smoothed_drr_db.is_finite() {
                self.smoothed_drr_db.clamp(MIN_DRR_DB, MAX_DRR_DB)
            } else {
                MIN_DRR_DB
            },
            rms_dbfs,
            crest_db,
            modulation_depth_db,
        };
        self.last_estimate = estimate;
        estimate
    }
}

// ============================================================================
// L1 Configuration, Output & Hysteresis Gate
// ============================================================================

/// Configuration for [`BvcL1Gate`], reusing `mumbo_core::vad::VadConfig`
/// hysteresis invariants (`0.0 <= lower_threshold <= upper_threshold <= 1.0`,
/// finite non-negative `hold_duration_ms`, `min_attack_frames >= 1`).
#[derive(Debug, Clone, Copy, PartialEq, Serialize, Deserialize)]
pub struct BvcL1Config {
    /// Input capture sample rate in Hz (default `48_000`).
    pub sample_rate_hz: u32,
    /// Expected capture frame hop in samples (default `480`, i.e., `10 ms`).
    pub frame_samples: usize,
    /// Dual-threshold hysteresis configuration aligned with `mumbo_core::vad::VadConfig`.
    pub vad_config: VadConfig,
    /// DRR threshold in dB separating near-field direct speech from far-field reverb.
    pub drr_threshold_db: f32,
    /// Logistic transition width around `drr_threshold_db` in dB (larger = softer slope).
    pub drr_transition_db: f32,
    /// Near-field RMS floor in dBFS below which audio is suppressed as distant/quiet.
    pub near_field_floor_dbfs: f32,
    /// Near-field RMS ceiling in dBFS where proximity score saturates to `1.0`.
    pub near_field_ceil_dbfs: f32,
    /// Gate opening attack smoothing constant in milliseconds.
    pub attack_ms: f32,
    /// Gate closing release smoothing constant in milliseconds.
    pub release_ms: f32,
    /// Soft attenuation gain floor applied when the gate is closed (`[0.0, 1.0]`).
    pub soft_floor_gain: f32,
    /// Relative balance between VAD probability (`1.0`) and near-field/DRR score (`0.0`).
    pub vad_weight: f32,
}

impl Default for BvcL1Config {
    fn default() -> Self {
        Self {
            sample_rate_hz: BVC_L1_INPUT_SAMPLE_RATE_HZ,
            frame_samples: BVC_L1_CAPTURE_HOP_SAMPLES,
            vad_config: VadConfig::new(0.24, 0.45, 250.0, 2),
            drr_threshold_db: 1.5,
            drr_transition_db: 3.5,
            near_field_floor_dbfs: -42.0,
            near_field_ceil_dbfs: -20.0,
            attack_ms: 15.0,
            release_ms: 120.0,
            soft_floor_gain: 0.15,
            vad_weight: 0.5,
        }
    }
}

impl BvcL1Config {
    /// Returns a clamped, invariant-preserving copy of `self`, protecting
    /// against struct-literal construction with inverted or non-finite values.
    pub fn sanitized(&self) -> Self {
        let sample_rate_hz = if self.sample_rate_hz == 0 {
            BVC_L1_INPUT_SAMPLE_RATE_HZ
        } else {
            self.sample_rate_hz.clamp(8_000, 192_000)
        };
        let frame_samples = self.frame_samples.clamp(1, 4_800);
        let floor_dbfs = sanitize_finite_param(self.near_field_floor_dbfs, -42.0, -80.0, -6.0);
        let ceil_dbfs = sanitize_finite_param(
            self.near_field_ceil_dbfs,
            -20.0,
            (floor_dbfs + 1.0).min(-1.0),
            0.0,
        )
        .max(floor_dbfs + 1.0);

        Self {
            sample_rate_hz,
            frame_samples,
            vad_config: self.vad_config.sanitized(),
            drr_threshold_db: sanitize_finite_param(
                self.drr_threshold_db,
                1.5,
                MIN_DRR_DB,
                MAX_DRR_DB,
            ),
            drr_transition_db: sanitize_finite_param(self.drr_transition_db, 3.5, 0.5, 24.0),
            near_field_floor_dbfs: floor_dbfs,
            near_field_ceil_dbfs: ceil_dbfs,
            attack_ms: sanitize_finite_param(self.attack_ms, 15.0, 0.5, 500.0),
            release_ms: sanitize_finite_param(self.release_ms, 120.0, 1.0, 2_000.0),
            soft_floor_gain: sanitize_finite_param(self.soft_floor_gain, 0.15, 0.0, 1.0),
            vad_weight: sanitize_finite_param(self.vad_weight, 0.5, 0.0, 1.0),
        }
    }

    /// Convenience accessor returning the configured hysteresis hold duration in ms.
    pub fn hold_ms(&self) -> f64 {
        self.vad_config.sanitized().hold_duration_ms
    }
}

/// Per-frame output emitted by [`BvcL1Gate`].
#[derive(Debug, Clone, Copy, PartialEq, Default, Serialize, Deserialize)]
pub struct BvcL1Output {
    /// Smoothed continuous target-speech probability in `[0.0, 1.0]`, directly
    /// consumable by `lufs_agc.rs` and `capture_pipeline.rs`.
    pub p_target: f32,
    /// Raw VAD speech probability from `SileroVadBackend` or fallback in `[0.0, 1.0]`.
    pub vad_prob: f32,
    /// Estimated Direct-to-Reverberant Ratio in dB (`[-30.0, 30.0]`).
    pub drr_db: f32,
    /// Combined near-field proximity and DRR confidence score in `[0.0, 1.0]`.
    pub near_field_score: f32,
    /// Whether the dual-threshold hysteresis gate is currently open (`Speaking`/`Hold`).
    pub gate_open: bool,
    /// Linear soft-floor attenuation gain applied to the frame in `[soft_floor_gain, 1.0]`.
    pub attenuation_gain: f32,
}

/// Enrollment-free L1 near-field BVC gate implementing [`CaptureDspStage`].
///
/// Combines:
/// 1. Preallocated 3:1 anti-aliasing decimation (`48 kHz -> 16 kHz`) feeding an
///    optional [`SileroVadBackend`] or pure-Rust [`DeterministicVadFallback`].
/// 2. Causal in-place [`NearFieldDrrEstimator`] scoring proximity & reverberation.
/// 3. Dual-threshold hysteresis via `mumbo_core::vad::VadGate` with smooth
///    soft-floor attenuation ramping and bounded `p_target` emission.
pub struct BvcL1Gate {
    config: BvcL1Config,
    optional_backend: Option<Box<dyn SileroVadBackend>>,
    fallback: DeterministicVadFallback,
    decimator: Decimator48To16,
    drr_estimator: NearFieldDrrEstimator,
    vad_gate: VadGate,
    current_gain: f32,
    current_p_target: f32,
    last_output: BvcL1Output,
    using_fallback: bool,
    fallback_activations: u64,
    frames_processed: u64,
}

impl BvcL1Gate {
    /// Creates an L1 gate backed by the pure-Rust [`DeterministicVadFallback`].
    pub fn new(config: BvcL1Config) -> Self {
        let sanitized = config.sanitized();
        let soft_floor = sanitized.soft_floor_gain;
        Self {
            config: sanitized,
            optional_backend: None,
            fallback: DeterministicVadFallback::new(),
            decimator: Decimator48To16::new(),
            drr_estimator: NearFieldDrrEstimator::new(),
            vad_gate: VadGate::new(sanitized.vad_config),
            current_gain: soft_floor,
            current_p_target: 0.0,
            last_output: BvcL1Output {
                p_target: 0.0,
                vad_prob: 0.0,
                drr_db: MIN_DRR_DB,
                near_field_score: 0.0,
                gate_open: false,
                attenuation_gain: soft_floor,
            },
            using_fallback: true,
            fallback_activations: 0,
            frames_processed: 0,
        }
    }

    /// Creates an L1 gate with an optional [`SileroVadBackend`]. Any runtime
    /// error or non-finite output deterministically falls back to
    /// [`DeterministicVadFallback`] without panicking or blocking.
    pub fn with_backend(config: BvcL1Config, backend: Box<dyn SileroVadBackend>) -> Self {
        let mut gate = Self::new(config);
        gate.optional_backend = Some(backend);
        gate.using_fallback = false;
        gate
    }

    /// Attempts to verify `model_id` via `mumbo_core::model_registry` (full
    /// SHA-256 check) and construct the optional backend with `loader`.
    /// Missing, unverified, or failing backends deterministically fall back to
    /// [`DeterministicVadFallback`].
    pub fn with_verified_model<F>(
        config: BvcL1Config,
        registry: &ModelRegistry,
        model_id: &str,
        loader: F,
    ) -> Self
    where
        F: FnOnce(PathBuf) -> Result<Box<dyn SileroVadBackend>, SileroVadError>,
    {
        match resolve_verified_silero_model(registry, model_id).and_then(loader) {
            Ok(backend) => Self::with_backend(config, backend),
            Err(_) => {
                let mut gate = Self::new(config);
                gate.fallback_activations = 1;
                gate
            }
        }
    }

    /// Returns the sanitized configuration currently in effect.
    pub fn config(&self) -> BvcL1Config {
        self.config
    }

    /// Updates configuration while preserving hysteresis and gain invariants.
    pub fn set_config(&mut self, config: BvcL1Config) {
        let sanitized = config.sanitized();
        self.config = sanitized;
        self.vad_gate.update_configuration(sanitized.vad_config);
        self.current_gain = self.current_gain.clamp(sanitized.soft_floor_gain, 1.0);
    }

    /// Returns the most recent [`BvcL1Output`].
    pub fn last_output(&self) -> BvcL1Output {
        self.last_output
    }

    /// Returns the current [`VadGateState`] of the dual-threshold hysteresis gate.
    pub fn vad_gate_state(&self) -> VadGateState {
        self.vad_gate.state()
    }

    /// Returns explicit latency and frame-accumulation statistics for the 48->16 kHz decimator.
    pub fn decimator_latency_stats(&self) -> DecimatorLatencyStats {
        self.decimator.latency_stats()
    }

    /// Returns `true` when running on [`DeterministicVadFallback`].
    pub fn is_using_fallback(&self) -> bool {
        self.using_fallback
    }

    /// Counts how many times missing/unverified/failing optional backends fell
    /// back to [`DeterministicVadFallback`].
    pub fn fallback_activations(&self) -> u64 {
        self.fallback_activations
    }

    /// Total capture frames processed since creation or last reset.
    pub fn frames_processed(&self) -> u64 {
        self.frames_processed
    }

    /// Resets decimator, DRR history, VAD state, fallback VAD, and smoothing gains.
    pub fn reset(&mut self) {
        if let Some(backend) = self.optional_backend.as_mut() {
            backend.reset();
        }
        self.fallback.reset();
        self.decimator.reset();
        self.drr_estimator.reset();
        self.vad_gate.reset();
        self.current_gain = self.config.soft_floor_gain;
        self.current_p_target = 0.0;
        self.last_output = BvcL1Output {
            p_target: 0.0,
            vad_prob: 0.0,
            drr_db: MIN_DRR_DB,
            near_field_score: 0.0,
            gate_open: false,
            attenuation_gain: self.config.soft_floor_gain,
        };
    }

    /// Processes a single 48 kHz mono capture frame in place with zero heap
    /// allocations, zero locks, and full `NaN`/`±Inf`/subnormal sanitization.
    pub fn process_l1_frame(&mut self, frame: &mut [f32]) -> BvcL1Output {
        if frame.is_empty() {
            return self.last_output;
        }

        // 1. Sanitize inputs in place and compute causal DRR / proximity metrics.
        let drr_est = self.drr_estimator.process_frame(frame);

        // 2. Anti-aliased 3:1 decimation (48 kHz -> 16 kHz) into preallocated 512-sample buffer.
        self.decimator.push_48k_frame(frame);
        let window_16k = self.decimator.current_window_and_mark_emitted();

        // 3. Evaluate optional Silero VAD backend with deterministic fallback on error/non-finite.
        let vad_prob = if !self.using_fallback {
            match self.optional_backend.as_mut() {
                Some(backend) => match backend.infer_probability(window_16k) {
                    Ok(p) if p.is_finite() => p.clamp(0.0, 1.0),
                    _ => {
                        self.using_fallback = true;
                        self.fallback_activations = self.fallback_activations.saturating_add(1);
                        self.fallback
                            .infer_probability(window_16k)
                            .map(sanitize_probability)
                            .unwrap_or(0.0)
                    }
                },
                None => {
                    self.using_fallback = true;
                    self.fallback
                        .infer_probability(window_16k)
                        .map(sanitize_probability)
                        .unwrap_or(0.0)
                }
            }
        } else {
            self.fallback
                .infer_probability(window_16k)
                .map(sanitize_probability)
                .unwrap_or(0.0)
        };

        // 4. Fuse near-field proximity level and DRR into a bounded near-field score.
        let level_span =
            (self.config.near_field_ceil_dbfs - self.config.near_field_floor_dbfs).max(1.0);
        let level_score =
            smoothstep((drr_est.rms_dbfs - self.config.near_field_floor_dbfs) / level_span);
        let drr_score = sigmoid(
            (drr_est.drr_db - self.config.drr_threshold_db)
                / self.config.drr_transition_db.max(0.5),
        );
        let near_field_score = sanitize_probability(level_score * (0.15 + 0.85 * drr_score));

        // Weighted geometric fusion requires both speech likelihood and near-field
        // confidence to be present (zero on silence, noise, or far-field reverb).
        let vad_exp = 0.5 + self.config.vad_weight;
        let nf_exp = 1.5 - self.config.vad_weight;
        let combined_raw = if vad_prob <= 0.0 || near_field_score <= 0.0 {
            0.0
        } else {
            sanitize_probability(vad_prob.powf(vad_exp) * near_field_score.powf(nf_exp))
        };

        // 5. Dual-threshold hysteresis gate with explicit frame duration.
        let frame_duration_ms = (frame.len() as f64 / self.config.sample_rate_hz as f64) * 1_000.0;
        let gate_open = self.vad_gate.update(combined_raw, frame_duration_ms);

        // 6. Smooth target probability and soft-floor attenuation gain.
        let target_gain = if gate_open {
            1.0
        } else {
            self.config.soft_floor_gain
        };
        let target_p = if gate_open {
            combined_raw
        } else {
            sanitize_probability(combined_raw * self.config.soft_floor_gain)
        };

        let dt_ms = frame_duration_ms as f32;
        let gain_alpha = if target_gain > self.current_gain {
            time_ms_to_alpha(self.config.attack_ms, dt_ms)
        } else {
            time_ms_to_alpha(self.config.release_ms, dt_ms)
        };
        let p_alpha = if target_p > self.current_p_target {
            time_ms_to_alpha(self.config.attack_ms, dt_ms)
        } else {
            time_ms_to_alpha(self.config.release_ms, dt_ms)
        };

        let prev_gain = self.current_gain;
        self.current_gain = flush_denormal(
            (self.current_gain + gain_alpha * (target_gain - self.current_gain))
                .clamp(self.config.soft_floor_gain, 1.0),
        );
        self.current_p_target = flush_denormal(sanitize_probability(
            self.current_p_target + p_alpha * (target_p - self.current_p_target),
        ));

        // 7. Apply click-free linear gain ramp across the frame and clamp output.
        let n = frame.len() as f32;
        for (idx, sample) in frame.iter_mut().enumerate() {
            let frac = (idx as f32 + 1.0) / n;
            let g = (prev_gain + (self.current_gain - prev_gain) * frac).clamp(0.0, 1.0);
            *sample = sanitize_audio_sample(*sample * g);
        }

        let output = BvcL1Output {
            p_target: self.current_p_target,
            vad_prob,
            drr_db: drr_est.drr_db,
            near_field_score,
            gate_open,
            attenuation_gain: self.current_gain,
        };
        self.last_output = output;
        self.frames_processed = self.frames_processed.saturating_add(1);
        output
    }
}

impl CaptureDspStage for BvcL1Gate {
    fn process_frame(
        &mut self,
        tier: VoiceEnhancementTier,
        frame: &mut [f32],
        _far_end_ref: Option<&[f32]>,
        _linear_aec_active: bool,
        p_target: f32,
    ) -> Result<CaptureStageOutput, CaptureStageError> {
        let upstream_p = sanitize_probability(p_target);
        if tier == VoiceEnhancementTier::Off {
            for sample in frame.iter_mut() {
                *sample = sanitize_audio_sample(*sample);
            }
            return Ok(CaptureStageOutput {
                p_target: upstream_p,
            });
        }

        let out = self.process_l1_frame(frame);
        Ok(CaptureStageOutput {
            p_target: sanitize_probability(out.p_target * upstream_p),
        })
    }

    fn reset(&mut self) {
        BvcL1Gate::reset(self);
    }
}

// ============================================================================
// Offline Deterministic Unit Tests
// ============================================================================

#[cfg(test)]
mod tests {
    use super::*;
    use crate::capture_pipeline::{
        CaptureDspProcessor, CapturePipelineConfig, VoiceEnhancementTier,
    };
    use crate::lufs_agc::{LufsAgc, LufsAgcConfig};
    use std::time::Duration;

    const SR: f32 = BVC_L1_INPUT_SAMPLE_RATE_HZ as f32;
    const HOP: usize = BVC_L1_CAPTURE_HOP_SAMPLES;

    /// Deterministic PRNG (xorshift64*) for offline synthetic noise tests.
    fn xorshift_noise(seed: &mut u64, amplitude: f32) -> f32 {
        let mut x = *seed;
        x ^= x >> 12;
        x ^= x << 25;
        x ^= x >> 27;
        *seed = x;
        let u = ((x.wrapping_mul(0x2545_F491_4F6C_DD1D) >> 40) as f32) / ((1u32 << 24) as f32);
        (u * 2.0 - 1.0) * amplitude
    }

    /// Generates synthetic speech-like voiced syllables (harmonic pitch bursts
    /// with crisp attack/decay and inter-syllable silence gaps).
    fn generate_synthetic_speech(total_samples: usize, amplitude: f32) -> Vec<f32> {
        let mut out = vec![0.0_f32; total_samples];
        let f0 = 165.0_f32;
        let syllable_len = (0.20 * SR) as usize; // 200 ms cycle
        let burst_len = (0.08 * SR) as usize; // 80 ms active burst, 120 ms gap

        for (i, slot) in out.iter_mut().enumerate() {
            let pos = i % syllable_len;
            if pos < burst_len {
                let norm = pos as f32 / burst_len as f32;
                let env = (PI * norm).sin().powf(0.6);
                let t = i as f32 / SR;
                let harmonic = 0.55 * (2.0 * PI * f0 * t).sin()
                    + 0.25 * (2.0 * PI * 2.0 * f0 * t).sin()
                    + 0.14 * (2.0 * PI * 3.0 * f0 * t).sin()
                    + 0.06 * (2.0 * PI * 5.0 * f0 * t).sin();
                *slot = (amplitude * env * harmonic).clamp(-1.0, 1.0);
            }
        }
        out
    }

    /// Simulates far-field reverberant speech by convolving dry speech with a
    /// dense multi-tap decaying room impulse response (filling syllable gaps).
    fn apply_room_reverb(dry: &[f32], gain_scale: f32) -> Vec<f32> {
        let taps_ms_and_gain: &[(f32, f32)] = &[
            (0.0, 0.28),
            (18.0, 0.42),
            (37.0, 0.38),
            (59.0, 0.34),
            (83.0, 0.30),
            (112.0, 0.26),
            (143.0, 0.22),
            (179.0, 0.18),
            (215.0, 0.15),
            (256.0, 0.12),
        ];

        let mut wet = vec![0.0_f32; dry.len()];
        for &(delay_ms, tap_gain) in taps_ms_and_gain {
            let delay = ((delay_ms * 0.001) * SR) as usize;
            for i in delay..dry.len() {
                wet[i] += dry[i - delay] * tap_gain * gain_scale;
            }
        }
        for s in &mut wet {
            *s = s.clamp(-1.0, 1.0);
        }
        wet
    }

    fn rms(samples: &[f32]) -> f32 {
        let sum_sq: f64 = samples.iter().map(|&s| (s as f64) * (s as f64)).sum();
        (sum_sq / samples.len().max(1) as f64).sqrt() as f32
    }

    struct FixedProbVad {
        prob: f32,
        fail_after: Option<usize>,
        calls: usize,
        verified: bool,
    }

    impl SileroVadBackend for FixedProbVad {
        fn infer_probability(&mut self, frame_16k: &[f32]) -> Result<f32, SileroVadError> {
            if frame_16k.len() != BVC_L1_SILERO_WINDOW_SAMPLES {
                return Err(SileroVadError::InvalidFrameLength);
            }
            self.calls += 1;
            if let Some(limit) = self.fail_after {
                if self.calls > limit {
                    return Err(SileroVadError::InferenceFailed);
                }
            }
            Ok(self.prob)
        }

        fn is_verified_model(&self) -> bool {
            self.verified
        }

        fn backend_name(&self) -> &'static str {
            "mock_fixed_vad"
        }
    }

    #[test]
    fn decimator_3_to_1_suppresses_aliases_and_reports_latency() {
        let mut decimator = Decimator48To16::new();
        let num_frames = 10; // 4800 input samples -> 1600 output samples
        let total_48k = num_frames * HOP;

        // 1 kHz in-band tone (passes cleanly).
        let mut out_1k = vec![0.0_f32; total_48k / BVC_L1_DECIMATION_FACTOR];
        let in_1k: Vec<f32> = (0..total_48k)
            .map(|i| 0.5 * (2.0 * PI * 1_000.0 * i as f32 / SR).sin())
            .collect();
        let n_1k = decimator.decimate_into(&in_1k, &mut out_1k);
        assert_eq!(n_1k, total_48k / BVC_L1_DECIMATION_FACTOR);
        assert!(decimator.is_window_primed());

        let stats = decimator.latency_stats();
        assert_eq!(stats.fir_group_delay_samples_48k, 15);
        assert_eq!(stats.silero_window_samples_16k, 512);
        assert!((stats.silero_window_ms - 32.0).abs() < 1.0e-4);
        assert!((stats.hop_duration_ms - 10.0).abs() < 1.0e-4);
        assert!(stats.total_algorithmic_latency_ms > 32.0);
        assert_eq!(stats.total_decimated_samples, n_1k as u64);

        let rms_1k = rms(&out_1k[200..]);

        // 12 kHz above 16 kHz Nyquist (8 kHz) must be heavily attenuated.
        decimator.reset();
        let mut out_12k = vec![0.0_f32; total_48k / BVC_L1_DECIMATION_FACTOR];
        let in_12k: Vec<f32> = (0..total_48k)
            .map(|i| 0.5 * (2.0 * PI * 12_000.0 * i as f32 / SR).sin())
            .collect();
        let n_12k = decimator.decimate_into(&in_12k, &mut out_12k);
        assert_eq!(n_12k, total_48k / BVC_L1_DECIMATION_FACTOR);
        let rms_12k = rms(&out_12k[200..]);

        assert!(
            rms_1k > 0.30,
            "expected passband 1 kHz RMS > 0.30, got {rms_1k}"
        );
        let attenuation_db = 20.0 * (rms_1k / rms_12k.max(1.0e-6)).log10();
        assert!(
            attenuation_db > 40.0,
            "expected >40 dB stopband attenuation at 12 kHz, got {attenuation_db:.1} dB (rms_12k={rms_12k})"
        );
    }

    #[test]
    fn distinguishes_near_field_speech_from_far_field_reverb_and_noise() {
        let total_samples = 120 * HOP; // 1.2 seconds
        let near_speech = generate_synthetic_speech(total_samples, 0.45);
        let far_reverb = apply_room_reverb(&near_speech, 0.40);
        let mut seed = 0x1234_5678_9ABC_DEF0_u64;
        let bg_noise: Vec<f32> = (0..total_samples)
            .map(|_| xorshift_noise(&mut seed, 0.015))
            .collect();

        let mut gate_near = BvcL1Gate::new(BvcL1Config::default());
        let mut gate_far = BvcL1Gate::new(BvcL1Config::default());
        let mut gate_noise = BvcL1Gate::new(BvcL1Config::default());

        let mut near_p_sum = 0.0_f32;
        let mut far_p_sum = 0.0_f32;
        let mut noise_p_sum = 0.0_f32;
        let mut near_drr_sum = 0.0_f32;
        let mut far_drr_sum = 0.0_f32;
        let mut near_open_frames = 0usize;
        let mut eval_count = 0usize;

        // Compare steady-state window after initial 400 ms warmup.
        for frame_idx in 0..120 {
            let start = frame_idx * HOP;
            let end = start + HOP;

            let mut f_near = near_speech[start..end].to_vec();
            let mut f_far = far_reverb[start..end].to_vec();
            let mut f_noise = bg_noise[start..end].to_vec();

            let o_near = gate_near.process_l1_frame(&mut f_near);
            let o_far = gate_far.process_l1_frame(&mut f_far);
            let o_noise = gate_noise.process_l1_frame(&mut f_noise);

            for s in f_near.iter().chain(f_far.iter()).chain(f_noise.iter()) {
                assert!(s.is_finite() && (-1.0..=1.0).contains(s));
            }
            assert!(o_near.p_target.is_finite() && (0.0..=1.0).contains(&o_near.p_target));
            assert!(o_far.p_target.is_finite() && (0.0..=1.0).contains(&o_far.p_target));
            assert!(o_noise.p_target.is_finite() && (0.0..=1.0).contains(&o_noise.p_target));

            if frame_idx >= 40 {
                near_p_sum += o_near.p_target;
                far_p_sum += o_far.p_target;
                noise_p_sum += o_noise.p_target;
                near_drr_sum += o_near.drr_db;
                far_drr_sum += o_far.drr_db;
                if o_near.gate_open {
                    near_open_frames += 1;
                }
                eval_count += 1;
            }
        }

        let avg_near_p = near_p_sum / eval_count as f32;
        let avg_far_p = far_p_sum / eval_count as f32;
        let avg_noise_p = noise_p_sum / eval_count as f32;
        let avg_near_drr = near_drr_sum / eval_count as f32;
        let avg_far_drr = far_drr_sum / eval_count as f32;

        assert!(
            avg_near_drr > avg_far_drr + 4.0,
            "expected near-field DRR ({avg_near_drr:.2} dB) > far-field reverb DRR ({avg_far_drr:.2} dB) + 4 dB"
        );
        assert!(
            near_open_frames >= eval_count / 2,
            "expected near-field gate open for majority of speech window, got {near_open_frames}/{eval_count}"
        );
        assert!(
            avg_near_p > avg_far_p + 0.25,
            "expected near-field p_target ({avg_near_p:.3}) clearly above far-field ({avg_far_p:.3})"
        );
        assert!(
            avg_noise_p < 0.08,
            "expected background noise p_target near zero, got {avg_noise_p:.3}"
        );
    }

    #[test]
    fn hold_and_release_hysteresis_prevents_chattering_and_applies_soft_floor() {
        let cfg = BvcL1Config {
            vad_config: VadConfig::new(0.25, 0.50, 100.0, 2),
            drr_threshold_db: 0.0,
            near_field_floor_dbfs: -45.0,
            near_field_ceil_dbfs: -20.0,
            soft_floor_gain: 0.20,
            attack_ms: 10.0,
            release_ms: 60.0,
            ..Default::default()
        };
        let mut gate = BvcL1Gate::with_backend(
            cfg,
            Box::new(FixedProbVad {
                prob: 0.95,
                fail_after: None,
                calls: 0,
                verified: false,
            }),
        );

        let speech = generate_synthetic_speech(30 * HOP, 0.45);
        for i in 0..25 {
            let mut frame = speech[i * HOP..(i + 1) * HOP].to_vec();
            let _ = gate.process_l1_frame(&mut frame);
        }
        assert!(
            gate.last_output().gate_open,
            "gate should open on near-field speech"
        );
        assert!(gate.last_output().attenuation_gain > 0.7);

        // Brief 50 ms silence (< 100 ms hold) keeps gate open without chattering.
        for _ in 0..5 {
            let mut silence = vec![0.0_f32; HOP];
            let out = gate.process_l1_frame(&mut silence);
            assert!(
                out.gate_open,
                "hold should prevent closing during 50 ms gap"
            );
            assert!(matches!(
                gate.vad_gate_state(),
                VadGateState::Hold { .. } | VadGateState::Speaking
            ));
        }

        // Prolonged silence exhausts hold and releases smoothly toward soft_floor_gain.
        let mut last = gate.last_output();
        for _ in 0..40 {
            let mut silence = vec![0.0_f32; HOP];
            last = gate.process_l1_frame(&mut silence);
        }
        assert!(!last.gate_open, "gate must close after hold expires");
        assert_eq!(gate.vad_gate_state(), VadGateState::Silent);
        assert!(
            (last.attenuation_gain - cfg.soft_floor_gain).abs() < 0.05,
            "expected smooth release to soft floor {}, got {}",
            cfg.soft_floor_gain,
            last.attenuation_gain
        );
    }

    #[test]
    fn sanitizes_nan_inf_and_subnormal_samples_and_non_finite_config() {
        let bad_cfg = BvcL1Config {
            sample_rate_hz: 0,
            frame_samples: 0,
            vad_config: VadConfig::new(f32::NAN, 0.1, f64::NEG_INFINITY, 0),
            drr_threshold_db: f32::INFINITY,
            drr_transition_db: -5.0,
            near_field_floor_dbfs: f32::NAN,
            near_field_ceil_dbfs: -90.0,
            attack_ms: f32::NAN,
            release_ms: f32::NEG_INFINITY,
            soft_floor_gain: 5.0,
            vad_weight: f32::INFINITY,
        };
        let mut gate = BvcL1Gate::new(bad_cfg);
        let sanitized = gate.config();
        assert!(sanitized.vad_config.upper_threshold >= sanitized.vad_config.lower_threshold);
        assert!((0.0..=1.0).contains(&sanitized.soft_floor_gain));
        assert!(sanitized.drr_threshold_db.is_finite());

        let mut poison = vec![0.0_f32; HOP];
        for (i, s) in poison.iter_mut().enumerate() {
            *s = match i % 5 {
                0 => f32::NAN,
                1 => f32::INFINITY,
                2 => f32::NEG_INFINITY,
                3 => 1.0e-30_f32, // subnormal
                _ => 42.0,
            };
        }

        let out = gate.process_l1_frame(&mut poison);
        assert!(out.p_target.is_finite() && (0.0..=1.0).contains(&out.p_target));
        assert!(out.vad_prob.is_finite() && (0.0..=1.0).contains(&out.vad_prob));
        assert!(out.drr_db.is_finite());
        assert!(out.near_field_score.is_finite() && (0.0..=1.0).contains(&out.near_field_score));
        assert!(out.attenuation_gain.is_finite() && (0.0..=1.0).contains(&out.attenuation_gain));

        for &s in &poison {
            assert!(s.is_finite() && (-1.0..=1.0).contains(&s));
            assert!(s == 0.0 || s.abs() >= DENORMAL_THRESHOLD);
        }
    }

    #[test]
    fn falls_back_deterministically_on_missing_or_failing_silero_backend() {
        // 1. Missing model in empty registry falls back without panicking.
        let temp_dir =
            std::env::temp_dir().join(format!("mumbo_bvc_l1_test_{}", std::process::id()));
        let _ = std::fs::create_dir_all(&temp_dir);
        let registry = ModelRegistry::new(&temp_dir, 1024 * 1024).expect("create temp registry");
        let mut gate_missing = BvcL1Gate::with_verified_model(
            BvcL1Config::default(),
            &registry,
            BVC_L1_MODEL_ID,
            |_path| Err(SileroVadError::RuntimeUnavailable),
        );
        assert!(gate_missing.is_using_fallback());
        assert_eq!(gate_missing.fallback_activations(), 1);
        let mut frame = vec![0.0_f32; HOP];
        let out = gate_missing.process_l1_frame(&mut frame);
        assert!(out.p_target.is_finite());
        let _ = std::fs::remove_dir_all(&temp_dir);

        // 2. Runtime inference failure switches cleanly to DeterministicVadFallback.
        let mut gate_err = BvcL1Gate::with_backend(
            BvcL1Config::default(),
            Box::new(FixedProbVad {
                prob: 0.8,
                fail_after: Some(2),
                calls: 0,
                verified: true,
            }),
        );
        assert!(!gate_err.is_using_fallback());

        let speech = generate_synthetic_speech(5 * HOP, 0.4);
        for i in 0..5 {
            let mut f = speech[i * HOP..(i + 1) * HOP].to_vec();
            let o = gate_err.process_l1_frame(&mut f);
            assert!(o.p_target.is_finite());
        }
        assert!(gate_err.is_using_fallback());
        assert_eq!(gate_err.fallback_activations(), 1);
    }

    #[test]
    fn integrates_with_capture_dsp_processor_and_lufs_agc_end_to_end() {
        let cfg = CapturePipelineConfig {
            requested_tier: VoiceEnhancementTier::StudioAi,
            post_vad_agc_enabled: true,
            ..CapturePipelineConfig::default()
        };

        let (handle, mut processor) =
            CaptureDspProcessor::new(cfg, BvcL1Gate::new(BvcL1Config::default()));
        let mut standalone_agc = LufsAgc::new(LufsAgcConfig::default());

        let total_frames = 100; // 1.0 second @ 48 kHz / 480 samples
        let speech = generate_synthetic_speech(total_frames * HOP, 0.35);

        for i in 0..total_frames {
            let chunk = &speech[i * HOP..(i + 1) * HOP];
            assert_eq!(handle.push_capture_f32(chunk), HOP);
            assert!(
                processor.process_next_frame_with_duration(Duration::from_micros(250)),
                "expected frame {i} to be processed"
            );

            let mut out = vec![0.0_f32; HOP];
            assert_eq!(handle.pop_processed_f32(&mut out), HOP);
            for &s in &out {
                assert!(s.is_finite() && (-1.0..=1.0).contains(&s));
            }

            // Verify continuous p_target feeds standalone LufsAgc seamlessly.
            let p_target = handle.telemetry().last_p_target;
            assert!(p_target.is_finite() && (0.0..=1.0).contains(&p_target));
            let stats = standalone_agc.process_frame(&mut out, p_target);
            assert!(stats.applied_gain_db.is_finite());
            assert!(stats.limiter_gain.is_finite() && (0.0..=1.0).contains(&stats.limiter_gain));
        }

        let telemetry = handle.telemetry();
        assert_eq!(telemetry.frames_processed, total_frames as u64);
        assert_eq!(telemetry.stage_error_count, 0);
        assert_eq!(telemetry.degrade_count, 0);
        assert_eq!(processor.stage().frames_processed(), total_frames as u64);
    }

    #[cfg(feature = "bvc-l1-onnx")]
    #[test]
    fn onnx_hook_fails_closed_without_verified_weights() {
        let mut hook = SileroOnnxVadHook::unavailable();
        assert!(!hook.is_verified_model());
        let res = hook.infer_probability(&[0.0_f32; BVC_L1_SILERO_WINDOW_SAMPLES]);
        assert_eq!(res, Err(SileroVadError::ModelNotInstalled));
    }

    #[test]
    fn equal_rms_far_field_reverb_still_scores_below_near_field_dry_speech() {
        let total_samples = 120 * HOP;
        let near_speech = generate_synthetic_speech(total_samples, 0.35);
        let mut far_reverb = apply_room_reverb(&near_speech, 1.0);
        // Normalize far-field reverb to match exact RMS of dry near-field speech.
        let near_rms = rms(&near_speech);
        let far_rms = rms(&far_reverb).max(1.0e-6);
        let scale = (near_rms / far_rms).min(1.5);
        for s in &mut far_reverb {
            *s = (*s * scale).clamp(-1.0, 1.0);
        }

        let mut gate_near = BvcL1Gate::new(BvcL1Config::default());
        let mut gate_far = BvcL1Gate::new(BvcL1Config::default());

        let mut near_drr_sum = 0.0_f32;
        let mut far_drr_sum = 0.0_f32;
        let mut near_p_sum = 0.0_f32;
        let mut far_p_sum = 0.0_f32;
        let mut count = 0usize;

        for frame_idx in 0..120 {
            let start = frame_idx * HOP;
            let end = start + HOP;
            let mut fn_buf = near_speech[start..end].to_vec();
            let mut ff_buf = far_reverb[start..end].to_vec();
            let o_near = gate_near.process_l1_frame(&mut fn_buf);
            let o_far = gate_far.process_l1_frame(&mut ff_buf);

            if frame_idx >= 40 {
                near_drr_sum += o_near.drr_db;
                far_drr_sum += o_far.drr_db;
                near_p_sum += o_near.p_target;
                far_p_sum += o_far.p_target;
                count += 1;
            }
        }

        let avg_near_drr = near_drr_sum / count as f32;
        let avg_far_drr = far_drr_sum / count as f32;
        let avg_near_p = near_p_sum / count as f32;
        let avg_far_p = far_p_sum / count as f32;

        assert!(
            avg_near_drr > avg_far_drr + 4.0,
            "equal-RMS near DRR ({avg_near_drr:.2} dB) should beat far reverb DRR ({avg_far_drr:.2} dB) by >4 dB"
        );
        assert!(
            avg_near_p > avg_far_p + 0.15,
            "equal-RMS near p_target ({avg_near_p:.3}) should beat far reverb ({avg_far_p:.3})"
        );
    }

    #[test]
    fn non_finite_backend_probability_falls_back_and_off_tier_bypasses() {
        let mut gate = BvcL1Gate::with_backend(
            BvcL1Config::default(),
            Box::new(FixedProbVad {
                prob: f32::NAN,
                fail_after: None,
                calls: 0,
                verified: true,
            }),
        );
        let mut frame = vec![0.1_f32; HOP];
        let out = gate.process_l1_frame(&mut frame);
        assert!(gate.is_using_fallback());
        assert_eq!(gate.fallback_activations(), 1);
        assert!(out.p_target.is_finite() && (0.0..=1.0).contains(&out.p_target));

        // CaptureDspStage bypass when VoiceEnhancementTier::Off
        let mut bypass_frame = vec![0.25_f32; HOP];
        bypass_frame[0] = f32::NAN;
        let stage_out = gate
            .process_frame(
                VoiceEnhancementTier::Off,
                &mut bypass_frame,
                None,
                true,
                0.75,
            )
            .expect("off tier bypass succeeds");
        assert_eq!(stage_out.p_target, 0.75);
        assert_eq!(bypass_frame[0], 0.0);
        assert_eq!(bypass_frame[1], 0.25);

        // Pure silence keeps gate closed with zero p_target
        gate.reset();
        for _ in 0..20 {
            let mut silence = vec![0.0_f32; HOP];
            let s_out = gate.process_l1_frame(&mut silence);
            assert!(!s_out.gate_open);
            assert_eq!(s_out.p_target, 0.0);
        }
    }

    #[test]
    fn sustained_stream_stability_across_mixed_conditions() {
        let cfg = CapturePipelineConfig {
            requested_tier: VoiceEnhancementTier::StudioAi,
            post_vad_agc_enabled: true,
            ..Default::default()
        };
        let (handle, mut processor) =
            CaptureDspProcessor::new(cfg, BvcL1Gate::new(BvcL1Config::default()));
        let mut agc = LufsAgc::new(LufsAgcConfig::default());

        let speech = generate_synthetic_speech(200 * HOP, 0.40);
        let reverb = apply_room_reverb(&speech, 0.35);
        let mut seed = 0xDEAD_BEEF_CAFE_BABE_u64;
        let mut out_buf = vec![0.0_f32; HOP];
        let mut max_frame_us = 0u128;

        for frame_idx in 0..1_000 {
            let seg = frame_idx % 200;
            let start = seg * HOP;
            let frame_data: Vec<f32> = match (frame_idx / 200) % 5 {
                0 => speech[start..start + HOP].to_vec(),
                1 => reverb[start..start + HOP].to_vec(),
                2 => (0..HOP).map(|_| xorshift_noise(&mut seed, 0.02)).collect(),
                3 => vec![0.0_f32; HOP],
                _ => (0..HOP)
                    .map(|i| match i % 7 {
                        0 => f32::NAN,
                        1 => f32::INFINITY,
                        2 => f32::NEG_INFINITY,
                        3 => 1.0e-32,
                        _ => speech[start + i],
                    })
                    .collect(),
            };

            let t0 = std::time::Instant::now();
            assert_eq!(handle.push_capture_f32(&frame_data), HOP);
            assert!(processor.process_next_frame_with_duration(Duration::from_micros(200)));
            assert_eq!(handle.pop_processed_f32(&mut out_buf), HOP);
            let p_target = handle.telemetry().last_p_target;
            let stats = agc.process_frame(&mut out_buf, p_target);
            let elapsed_us = t0.elapsed().as_micros();
            if elapsed_us > max_frame_us {
                max_frame_us = elapsed_us;
            }

            assert!(p_target.is_finite() && (0.0..=1.0).contains(&p_target));
            assert!(stats.applied_gain_db.is_finite());
            assert!(stats.limiter_gain.is_finite());
            for &s in &out_buf {
                assert!(s.is_finite() && (-1.0..=1.0).contains(&s));
            }
        }

        let telemetry = handle.telemetry();
        assert_eq!(telemetry.frames_processed, 1_000);
        assert_eq!(telemetry.stage_error_count, 0);
        assert_eq!(telemetry.degrade_count, 0);
        assert_eq!(telemetry.overrun_count, 0);
        assert_eq!(telemetry.underrun_count, 0);
        assert!(max_frame_us < 10_000 || cfg!(debug_assertions));
    }
}
