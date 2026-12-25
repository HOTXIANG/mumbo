//! Deterministic target-speech-probability ($p_{\text{target}}$) driven Post-VAD
//! LUFS/RMS Automatic Gain Control (AGC) paired with a True-Peak Limiter.
//!
//! Designed for the Mumbo 48 kHz / 480-sample (10 ms) capture DSP pipeline
//! (ADR 0006, Issue #430):
//! - Zero external dependencies and zero heap allocations during frame processing.
//! - ITU-R BS.1770-style two-stage K-weighting filter (high-shelf + RLB high-pass).
//! - Loudness integration and gain updates freeze whenever $p_{\text{target}}$ is
//!   below the speech-gate threshold (or when signal energy is below the absolute
//!   silence floor), preventing background noise and silence pumping.
//! - True-Peak Limiter with 4x oversampled cubic (Catmull-Rom) inter-sample peak
//!   estimation, instant attack, smooth release, and strict dBTP ceiling enforcement.
//! - All math sanitizes `NaN` / `±Inf`, flushes subnormals (`< 1e-20` -> `0.0`),
//!   and clamps outputs strictly within `[-1.0, 1.0]`.

use std::f64::consts::PI;

use serde::{Deserialize, Serialize};

use crate::DEFAULT_AUDIO_SAMPLE_RATE_HZ;

/// Hard minimum sample rate fallback when an invalid sample rate is configured.
const MIN_SAMPLE_RATE_HZ: f32 = 8_000.0;
/// Hard maximum sample rate fallback.
const MAX_SAMPLE_RATE_HZ: f32 = 192_000.0;
/// Subnormal flush threshold matching `dsp.rs`.
const DENORMAL_THRESHOLD: f32 = 1.0e-20;
/// Minimum mean-square energy floor (~-120 LUFS) to avoid `log10(0)`.
const MIN_MEAN_SQUARE_FLOOR: f32 = 1.0e-12;
/// Minimum linear ceiling floor (~-120 dBFS).
const MIN_LINEAR_FLOOR: f32 = 1.0e-6;
/// ITU-R BS.1770-4 loudness offset constant (`-0.691` dB).
const BS1770_OFFSET_DB: f32 = -0.691;

/// Default target loudness for voice speech in LUFS (ADR 0006 §5).
pub const DEFAULT_TARGET_LUFS: f32 = -18.0;
/// Default True-Peak Limiter ceiling in dBTP (ADR 0006 §5).
pub const DEFAULT_LIMITER_CEILING_DBTP: f32 = -1.0;

#[inline]
fn sanitize_sample_rate(sample_rate_hz: u32) -> f32 {
    if sample_rate_hz == 0 {
        DEFAULT_AUDIO_SAMPLE_RATE_HZ as f32
    } else {
        (sample_rate_hz as f32).clamp(MIN_SAMPLE_RATE_HZ, MAX_SAMPLE_RATE_HZ)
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
fn sanitize_probability(p_target: f32) -> f32 {
    if p_target.is_finite() {
        p_target.clamp(0.0, 1.0)
    } else {
        0.0
    }
}

#[inline]
pub fn db_to_linear(db: f32) -> f32 {
    if !db.is_finite() {
        return 1.0;
    }
    10.0_f32.powf(db.clamp(-120.0, 48.0) / 20.0)
}

#[inline]
pub fn linear_to_db(linear: f32) -> f32 {
    if !linear.is_finite() || linear <= MIN_LINEAR_FLOOR {
        -120.0
    } else {
        20.0 * linear.log10()
    }
}

#[inline]
fn time_ms_to_coeff(time_ms: f32, sample_rate_hz: f32) -> f32 {
    let clamped_ms = if time_ms.is_finite() && time_ms > 0.0 {
        time_ms.max(0.05)
    } else {
        0.05
    };
    (-1.0 / (clamped_ms * 0.001 * sample_rate_hz)).exp()
}

/// Transposed Direct Form II biquad coefficients.
#[derive(Debug, Clone, Copy, PartialEq)]
struct BiquadCoeffs {
    b0: f32,
    b1: f32,
    b2: f32,
    a1: f32,
    a2: f32,
}

impl BiquadCoeffs {
    /// ITU-R BS.1770-4 Stage 1 high-shelf pre-filter (+4 dB above ~1681.97 Hz).
    ///
    /// Uses exact BS.1770-4 coefficients at 48 kHz and bilinear-transform
    /// derivation from the BS.1770 analog prototype for other sample rates.
    fn k_weight_high_shelf(sample_rate_hz: f32) -> Self {
        if (sample_rate_hz - 48_000.0).abs() < 1.0 {
            return Self {
                b0: 1.535_124_9,
                b1: -2.691_696_2,
                b2: 1.198_392_8,
                a1: -1.690_659_3,
                a2: 0.732_480_8,
            };
        }
        let fs = sample_rate_hz as f64;
        let f0 = 1_681.974_450_955_533_f64;
        let g_db = 3.999_843_853_973_347_f64;
        let q = 0.707_175_236_955_419_6_f64;
        let k = (PI * f0 / fs).tan();
        let vh = 10.0_f64.powf(g_db / 20.0);
        let vb = vh.powf(0.499_666_774_154_541_6);
        let a0 = 1.0 + k / q + k * k;
        Self {
            b0: ((vh + vb * k / q + k * k) / a0) as f32,
            b1: ((2.0 * (k * k - vh)) / a0) as f32,
            b2: ((vh - vb * k / q + k * k) / a0) as f32,
            a1: ((2.0 * (k * k - 1.0)) / a0) as f32,
            a2: ((1.0 - k / q + k * k) / a0) as f32,
        }
    }

    /// ITU-R BS.1770-4 Stage 2 RLB high-pass filter (~38.135 Hz).
    fn k_weight_high_pass(sample_rate_hz: f32) -> Self {
        if (sample_rate_hz - 48_000.0).abs() < 1.0 {
            return Self {
                b0: 1.0,
                b1: -2.0,
                b2: 1.0,
                a1: -1.990_047_5,
                a2: 0.990_072_25,
            };
        }
        let fs = sample_rate_hz as f64;
        let f0 = 38.135_470_876_024_44_f64;
        let q = 0.500_327_037_323_877_3_f64;
        let k = (PI * f0 / fs).tan();
        let a0 = 1.0 + k / q + k * k;
        Self {
            b0: (1.0 / a0) as f32,
            b1: (-2.0 / a0) as f32,
            b2: (1.0 / a0) as f32,
            a1: ((2.0 * (k * k - 1.0)) / a0) as f32,
            a2: ((1.0 - k / q + k * k) / a0) as f32,
        }
    }
}

#[derive(Debug, Clone, Copy, Default)]
struct BiquadState {
    z1: f32,
    z2: f32,
}

impl BiquadState {
    #[inline]
    fn reset(&mut self) {
        self.z1 = 0.0;
        self.z2 = 0.0;
    }

    #[inline]
    fn process(&mut self, input: f32, c: BiquadCoeffs) -> f32 {
        let x = if input.is_finite() {
            input.clamp(-4.0, 4.0)
        } else {
            0.0
        };
        let mut y = c.b0 * x + self.z1;
        let mut z1 = c.b1 * x - c.a1 * y + self.z2;
        let mut z2 = c.b2 * x - c.a2 * y;

        if !y.is_finite() || !z1.is_finite() || !z2.is_finite() {
            self.reset();
            return 0.0;
        }
        y = flush_denormal(y);
        z1 = flush_denormal(z1);
        z2 = flush_denormal(z2);
        self.z1 = z1;
        self.z2 = z2;
        y
    }
}

/// Evaluates Catmull-Rom cubic interpolation at fractional position `t` in `[0, 1]`
/// between `p1` and `p2`, using neighbors `p0` and `p3`.
#[inline]
fn catmull_rom(p0: f32, p1: f32, p2: f32, p3: f32, t: f32) -> f32 {
    let t2 = t * t;
    let t3 = t2 * t;
    0.5 * ((2.0 * p1)
        + (-p0 + p2) * t
        + (2.0 * p0 - 5.0 * p1 + 4.0 * p2 - p3) * t2
        + (-p0 + 3.0 * p1 - 3.0 * p2 + p3) * t3)
}

/// Estimates the 4x-oversampled inter-sample true peak (linear amplitude) of `samples`
/// using Catmull-Rom cubic interpolation.
pub fn estimate_true_peak_linear(samples: &[f32]) -> f32 {
    let mut peak = 0.0_f32;
    let mut p0 = 0.0_f32;
    let mut p1 = 0.0_f32;
    let mut p2 = 0.0_f32;

    for &raw in samples {
        let p3 = if raw.is_finite() { raw } else { 0.0 };
        peak = peak.max(p3.abs());
        for &t in &[0.25_f32, 0.5_f32, 0.75_f32] {
            let interp = catmull_rom(p0, p1, p2, p3, t);
            if interp.is_finite() {
                peak = peak.max(interp.abs());
            }
        }
        p0 = p1;
        p1 = p2;
        p2 = p3;
    }

    flush_denormal(peak)
}

/// Configuration for [`TruePeakLimiter`].
#[derive(Debug, Clone, Copy, PartialEq, Serialize, Deserialize)]
pub struct TruePeakLimiterConfig {
    pub sample_rate_hz: u32,
    /// Hard output ceiling in dBTP (default `-1.0` dBTP, clamped `[-24.0, 0.0]`).
    pub ceiling_dbtp: f32,
    /// Gain-recovery release time constant in milliseconds (default `50.0` ms).
    pub release_ms: f32,
}

impl Default for TruePeakLimiterConfig {
    fn default() -> Self {
        Self {
            sample_rate_hz: DEFAULT_AUDIO_SAMPLE_RATE_HZ,
            ceiling_dbtp: DEFAULT_LIMITER_CEILING_DBTP,
            release_ms: 50.0,
        }
    }
}

/// Zero-allocation True-Peak Limiter with 4x cubic inter-sample peak detection,
/// instant attack, smooth release, and strict dBTP ceiling enforcement.
#[derive(Debug, Clone)]
pub struct TruePeakLimiter {
    sample_rate_hz: f32,
    config: TruePeakLimiterConfig,
    ceiling_linear: f32,
    release_coeff: f32,
    gain: f32,
    history: [f32; 3],
    last_detected_true_peak: f32,
}

impl TruePeakLimiter {
    pub fn new(config: TruePeakLimiterConfig) -> Self {
        let sr = sanitize_sample_rate(config.sample_rate_hz);
        let mut limiter = Self {
            sample_rate_hz: sr,
            config: TruePeakLimiterConfig::default(),
            ceiling_linear: db_to_linear(DEFAULT_LIMITER_CEILING_DBTP),
            release_coeff: time_ms_to_coeff(50.0, sr),
            gain: 1.0,
            history: [0.0; 3],
            last_detected_true_peak: 0.0,
        };
        limiter.set_config(config);
        limiter
    }

    pub fn config(&self) -> TruePeakLimiterConfig {
        self.config
    }

    pub fn ceiling_linear(&self) -> f32 {
        self.ceiling_linear
    }

    pub fn current_gain(&self) -> f32 {
        self.gain
    }

    pub fn last_detected_true_peak(&self) -> f32 {
        self.last_detected_true_peak
    }

    pub fn set_config(&mut self, config: TruePeakLimiterConfig) {
        self.sample_rate_hz = sanitize_sample_rate(config.sample_rate_hz);
        let ceiling_dbtp = sanitize_finite_param(
            config.ceiling_dbtp,
            DEFAULT_LIMITER_CEILING_DBTP,
            -24.0,
            0.0,
        );
        let release_ms = sanitize_finite_param(config.release_ms, 50.0, 5.0, 1000.0);
        self.config = TruePeakLimiterConfig {
            sample_rate_hz: self.sample_rate_hz as u32,
            ceiling_dbtp,
            release_ms,
        };
        self.ceiling_linear = db_to_linear(ceiling_dbtp).clamp(MIN_LINEAR_FLOOR, 1.0);
        self.release_coeff = time_ms_to_coeff(release_ms, self.sample_rate_hz);
    }

    pub fn reset(&mut self) {
        self.gain = 1.0;
        self.history = [0.0; 3];
        self.last_detected_true_peak = 0.0;
    }

    /// Processes a single sample, tracking 4x inter-sample true peaks and enforcing
    /// the configured dBTP ceiling without emitting `NaN`, `±Inf`, or subnormals.
    #[inline]
    pub fn process_sample(&mut self, input: f32) -> f32 {
        let x = if input.is_finite() {
            flush_denormal(input.clamp(-256.0, 256.0))
        } else {
            0.0
        };

        let p0 = self.history[0];
        let p1 = self.history[1];
        let p2 = self.history[2];
        let p3 = x;

        let mut true_peak = x.abs().max(p2.abs());
        for &t in &[0.25_f32, 0.5_f32, 0.75_f32] {
            let interp = catmull_rom(p0, p1, p2, p3, t);
            if interp.is_finite() {
                true_peak = true_peak.max(interp.abs());
            }
        }

        self.history[0] = p1;
        self.history[1] = p2;
        self.history[2] = p3;
        self.last_detected_true_peak = flush_denormal(true_peak);

        let target_gain = if true_peak > self.ceiling_linear {
            (self.ceiling_linear / true_peak).clamp(0.0, 1.0)
        } else {
            1.0
        };

        if target_gain < self.gain {
            // Instant attack prevents transient and inter-sample overshoots.
            self.gain = target_gain;
        } else {
            self.gain = (self.release_coeff * self.gain + (1.0 - self.release_coeff) * target_gain)
                .clamp(0.0, 1.0);
        }

        let limited = x * self.gain;
        if !limited.is_finite() || limited.abs() < DENORMAL_THRESHOLD {
            0.0
        } else {
            limited.clamp(-self.ceiling_linear, self.ceiling_linear)
        }
    }

    /// Processes a slice of samples in place with zero allocations.
    pub fn process_frame(&mut self, samples: &mut [f32]) {
        for sample in samples.iter_mut() {
            *sample = self.process_sample(*sample);
        }
    }
}

/// Configuration for [`LufsAgc`].
#[derive(Debug, Clone, Copy, PartialEq, Serialize, Deserialize)]
pub struct LufsAgcConfig {
    pub sample_rate_hz: u32,
    /// Target speech loudness in LUFS (default `-18.0`, clamped `[-36.0, -6.0]`).
    pub target_lufs: f32,
    /// Maximum positive makeup gain in dB (default `15.0`, clamped `[0.0, 30.0]`).
    pub max_boost_db: f32,
    /// Maximum attenuation in dB (default `18.0`, clamped `[0.0, 36.0]`).
    pub max_cut_db: f32,
    /// Target-speech probability threshold below which loudness tracking and gain
    /// updates freeze (default `0.5`, clamped `[0.0, 1.0]`).
    pub speech_prob_threshold: f32,
    /// Attack time constant (gain reduction on loud speech) in ms (default `25.0`).
    pub attack_ms: f32,
    /// Release time constant (gain recovery / boost on quiet speech) in ms (default `250.0`).
    pub release_ms: f32,
    /// Gated short-term K-weighted loudness integration window in ms (default `400.0`).
    pub loudness_integration_ms: f32,
    /// Absolute K-weighted level floor in LUFS below which frames are treated as
    /// silence even if `p_target` is high (default `-55.0`).
    pub min_speech_lufs: f32,
    /// Whether the integrated [`TruePeakLimiter`] stage is active (default `true`).
    pub limiter_enabled: bool,
    /// True-Peak Limiter configuration.
    pub limiter: TruePeakLimiterConfig,
}

impl Default for LufsAgcConfig {
    fn default() -> Self {
        Self {
            sample_rate_hz: DEFAULT_AUDIO_SAMPLE_RATE_HZ,
            target_lufs: DEFAULT_TARGET_LUFS,
            max_boost_db: 15.0,
            max_cut_db: 18.0,
            speech_prob_threshold: 0.5,
            attack_ms: 25.0,
            release_ms: 250.0,
            loudness_integration_ms: 400.0,
            min_speech_lufs: -55.0,
            limiter_enabled: true,
            limiter: TruePeakLimiterConfig::default(),
        }
    }
}

/// Snapshot of the most recent frame processed by [`LufsAgc`].
#[derive(Debug, Clone, Copy, PartialEq, Serialize, Deserialize)]
pub struct LufsAgcFrameStats {
    /// Sanitized target-speech probability used for this frame.
    pub p_target: f32,
    /// Whether loudness/gain adaptation was frozen on this frame.
    pub gate_frozen: bool,
    /// Instantaneous K-weighted frame loudness in LUFS.
    pub frame_lufs: f32,
    /// Current gated integrated speech loudness estimate in LUFS.
    pub integrated_lufs: f32,
    /// Applied AGC gain at the end of the frame in dB.
    pub applied_gain_db: f32,
    /// True-Peak Limiter gain at the end of the frame (linear, in `[0.0, 1.0]`).
    pub limiter_gain: f32,
}

/// Deterministic $p_{\text{target}}$-driven Post-VAD LUFS/RMS AGC with an
/// integrated [`TruePeakLimiter`].
#[derive(Debug, Clone)]
pub struct LufsAgc {
    sample_rate_hz: f32,
    config: LufsAgcConfig,
    shelf_coeffs: BiquadCoeffs,
    hp_coeffs: BiquadCoeffs,
    shelf_state: BiquadState,
    hp_state: BiquadState,
    integrated_ms: f32,
    loudness_initialized: bool,
    current_gain_db: f32,
    limiter: TruePeakLimiter,
    last_stats: LufsAgcFrameStats,
}

impl LufsAgc {
    pub fn new(config: LufsAgcConfig) -> Self {
        let sr = sanitize_sample_rate(config.sample_rate_hz);
        let mut agc = Self {
            sample_rate_hz: sr,
            config: LufsAgcConfig::default(),
            shelf_coeffs: BiquadCoeffs::k_weight_high_shelf(sr),
            hp_coeffs: BiquadCoeffs::k_weight_high_pass(sr),
            shelf_state: BiquadState::default(),
            hp_state: BiquadState::default(),
            integrated_ms: MIN_MEAN_SQUARE_FLOOR,
            loudness_initialized: false,
            current_gain_db: 0.0,
            limiter: TruePeakLimiter::new(config.limiter),
            last_stats: LufsAgcFrameStats {
                p_target: 0.0,
                gate_frozen: true,
                frame_lufs: -120.0,
                integrated_lufs: -120.0,
                applied_gain_db: 0.0,
                limiter_gain: 1.0,
            },
        };
        agc.set_config(config);
        agc
    }

    pub fn config(&self) -> LufsAgcConfig {
        self.config
    }

    pub fn current_gain_db(&self) -> f32 {
        self.current_gain_db
    }

    pub fn last_stats(&self) -> LufsAgcFrameStats {
        self.last_stats
    }

    pub fn limiter(&self) -> &TruePeakLimiter {
        &self.limiter
    }

    pub fn set_config(&mut self, config: LufsAgcConfig) {
        let sr = sanitize_sample_rate(config.sample_rate_hz);
        let mut limiter_cfg = config.limiter;
        limiter_cfg.sample_rate_hz = sr as u32;

        let sanitized = LufsAgcConfig {
            sample_rate_hz: sr as u32,
            target_lufs: sanitize_finite_param(
                config.target_lufs,
                DEFAULT_TARGET_LUFS,
                -36.0,
                -6.0,
            ),
            max_boost_db: sanitize_finite_param(config.max_boost_db, 15.0, 0.0, 30.0),
            max_cut_db: sanitize_finite_param(config.max_cut_db, 18.0, 0.0, 36.0),
            speech_prob_threshold: sanitize_finite_param(
                config.speech_prob_threshold,
                0.5,
                0.0,
                1.0,
            ),
            attack_ms: sanitize_finite_param(config.attack_ms, 25.0, 1.0, 1000.0),
            release_ms: sanitize_finite_param(config.release_ms, 250.0, 10.0, 5000.0),
            loudness_integration_ms: sanitize_finite_param(
                config.loudness_integration_ms,
                400.0,
                20.0,
                3000.0,
            ),
            min_speech_lufs: sanitize_finite_param(config.min_speech_lufs, -55.0, -70.0, -20.0),
            limiter_enabled: config.limiter_enabled,
            limiter: limiter_cfg,
        };

        self.sample_rate_hz = sr;
        self.config = sanitized;
        self.shelf_coeffs = BiquadCoeffs::k_weight_high_shelf(sr);
        self.hp_coeffs = BiquadCoeffs::k_weight_high_pass(sr);
        self.limiter.set_config(limiter_cfg);
        self.current_gain_db = self
            .current_gain_db
            .clamp(-sanitized.max_cut_db, sanitized.max_boost_db);
    }

    pub fn reset(&mut self) {
        self.shelf_state.reset();
        self.hp_state.reset();
        self.integrated_ms = MIN_MEAN_SQUARE_FLOOR;
        self.loudness_initialized = false;
        self.current_gain_db = 0.0;
        self.limiter.reset();
        self.last_stats = LufsAgcFrameStats {
            p_target: 0.0,
            gate_frozen: true,
            frame_lufs: -120.0,
            integrated_lufs: -120.0,
            applied_gain_db: 0.0,
            limiter_gain: 1.0,
        };
    }

    /// Processes one audio frame in place using target-speech probability `p_target`
    /// in `[0.0, 1.0]`.
    ///
    /// When `p_target < config.speech_prob_threshold` or the K-weighted frame level is
    /// below `config.min_speech_lufs`, loudness integration and gain updates are frozen
    /// so background noise and silence are never pumped.
    pub fn process_frame(&mut self, frame: &mut [f32], p_target: f32) -> LufsAgcFrameStats {
        let p = sanitize_probability(p_target);
        if frame.is_empty() {
            self.last_stats.p_target = p;
            self.last_stats.gate_frozen = true;
            return self.last_stats;
        }

        // 1. Sanitize inputs and measure K-weighted mean-square loudness.
        let mut sum_sq = 0.0_f64;
        for sample in frame.iter_mut() {
            let clean = sanitize_audio_sample(*sample);
            *sample = clean;
            let k1 = self.shelf_state.process(clean, self.shelf_coeffs);
            let k2 = self.hp_state.process(k1, self.hp_coeffs);
            sum_sq += (k2 as f64) * (k2 as f64);
        }

        let frame_ms = ((sum_sq / frame.len() as f64) as f32).max(MIN_MEAN_SQUARE_FLOOR);
        let frame_lufs = BS1770_OFFSET_DB + 10.0 * frame_ms.log10();

        let prev_gain_db = self.current_gain_db;
        let speech_gate_open =
            p >= self.config.speech_prob_threshold && frame_lufs >= self.config.min_speech_lufs;

        // 2. Update gated loudness & target gain only when speech gate is open.
        if speech_gate_open {
            let denom = (1.0 - self.config.speech_prob_threshold).max(1.0e-3);
            let confidence_weight =
                ((p - self.config.speech_prob_threshold) / denom).clamp(0.15, 1.0);
            let frame_duration_ms = (frame.len() as f32 / self.sample_rate_hz) * 1000.0;
            let alpha = (1.0 - (-frame_duration_ms / self.config.loudness_integration_ms).exp())
                * confidence_weight;

            if !self.loudness_initialized {
                self.integrated_ms = frame_ms;
                self.loudness_initialized = true;
            } else {
                self.integrated_ms = (self.integrated_ms + alpha * (frame_ms - self.integrated_ms))
                    .max(MIN_MEAN_SQUARE_FLOOR);
            }

            let integrated_lufs = BS1770_OFFSET_DB + 10.0 * self.integrated_ms.log10();
            let desired_gain_db = (self.config.target_lufs - integrated_lufs)
                .clamp(-self.config.max_cut_db, self.config.max_boost_db);

            let time_ms = if desired_gain_db < self.current_gain_db {
                self.config.attack_ms
            } else {
                self.config.release_ms
            };
            let gain_alpha = if desired_gain_db < self.current_gain_db {
                // Full attack responsiveness for cutting loud speech.
                1.0 - (-frame_duration_ms / time_ms).exp()
            } else {
                (1.0 - (-frame_duration_ms / time_ms).exp()) * confidence_weight
            };

            self.current_gain_db = flush_denormal(
                (self.current_gain_db + gain_alpha * (desired_gain_db - self.current_gain_db))
                    .clamp(-self.config.max_cut_db, self.config.max_boost_db),
            );
        }

        // 3. Apply smoothly ramped linear gain across the frame to avoid zipper noise.
        let start_gain = db_to_linear(prev_gain_db);
        let end_gain = db_to_linear(self.current_gain_db);
        let n = frame.len() as f32;
        for (idx, sample) in frame.iter_mut().enumerate() {
            let frac = (idx as f32 + 1.0) / n;
            let gain = start_gain + (end_gain - start_gain) * frac;
            let scaled = *sample * gain;
            if self.config.limiter_enabled {
                *sample = self.limiter.process_sample(scaled);
            } else {
                *sample = sanitize_audio_sample(scaled);
            }
        }

        let integrated_lufs = if self.loudness_initialized {
            BS1770_OFFSET_DB + 10.0 * self.integrated_ms.max(MIN_MEAN_SQUARE_FLOOR).log10()
        } else {
            -120.0
        };

        let stats = LufsAgcFrameStats {
            p_target: p,
            gate_frozen: !speech_gate_open,
            frame_lufs,
            integrated_lufs,
            applied_gain_db: self.current_gain_db,
            limiter_gain: if self.config.limiter_enabled {
                self.limiter.current_gain()
            } else {
                1.0
            },
        };
        self.last_stats = stats;
        stats
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    const SR: u32 = DEFAULT_AUDIO_SAMPLE_RATE_HZ;
    const FRAME_LEN: usize = 480;

    fn sine_frame(freq_hz: f32, amplitude: f32, frame_idx: usize) -> [f32; FRAME_LEN] {
        let mut out = [0.0_f32; FRAME_LEN];
        let base = frame_idx * FRAME_LEN;
        for (i, slot) in out.iter_mut().enumerate() {
            let t = (base + i) as f32 / SR as f32;
            *slot = amplitude * (2.0 * std::f32::consts::PI * freq_hz * t).sin();
        }
        out
    }

    fn prng_noise_frame(seed: &mut u64, amplitude: f32) -> [f32; FRAME_LEN] {
        let mut out = [0.0_f32; FRAME_LEN];
        for slot in out.iter_mut() {
            // Deterministic xorshift64* PRNG
            let mut x = *seed;
            x ^= x >> 12;
            x ^= x << 25;
            x ^= x >> 27;
            *seed = x;
            let u = ((x.wrapping_mul(0x2545_F491_4F6C_DD1D) >> 40) as f32) / ((1u32 << 24) as f32);
            *slot = (u * 2.0 - 1.0) * amplitude;
        }
        out
    }

    fn rms_db(samples: &[f32]) -> f32 {
        let mean_sq = samples
            .iter()
            .map(|&s| (s as f64) * (s as f64))
            .sum::<f64>()
            / samples.len() as f64;
        linear_to_db(mean_sq.sqrt() as f32)
    }

    #[test]
    fn freezes_gain_on_low_probability_background_noise_no_pumping() {
        let mut agc = LufsAgc::new(LufsAgcConfig::default());
        let mut seed = 0xCAFE_BABE_1234_5678_u64;

        // First establish a steady gain on normal speech.
        for i in 0..80 {
            let mut frame = sine_frame(1_000.0, 0.08, i);
            let stats = agc.process_frame(&mut frame, 0.95);
            assert!(!stats.gate_frozen);
        }
        let gain_after_speech = agc.current_gain_db();
        assert!(
            gain_after_speech > 2.0,
            "expected positive boost for quiet speech, got {gain_after_speech} dB"
        );

        // Now feed 2 seconds (200 frames) of low-level background noise with p_target below threshold.
        for _ in 0..200 {
            let mut noise = prng_noise_frame(&mut seed, 0.01);
            let stats = agc.process_frame(&mut noise, 0.12);
            assert!(stats.gate_frozen);
            assert!(
                (stats.applied_gain_db - gain_after_speech).abs() < 1.0e-5,
                "gain must stay frozen during closed VAD gate: before={gain_after_speech}, now={}",
                stats.applied_gain_db
            );
        }
    }

    #[test]
    fn raises_quiet_speech_toward_target_within_max_boost_limit() {
        let cfg = LufsAgcConfig {
            target_lufs: -18.0,
            max_boost_db: 12.0,
            ..Default::default()
        };
        let mut agc = LufsAgc::new(cfg);

        // Very quiet speech (-40 dBFS RMS sine at 1 kHz).
        let input_amp = db_to_linear(-37.0);
        let mut last_out = [0.0_f32; FRAME_LEN];
        for i in 0..250 {
            let mut frame = sine_frame(1_000.0, input_amp, i);
            agc.process_frame(&mut frame, 0.98);
            last_out = frame;
        }

        let gain_db = agc.current_gain_db();
        assert!(
            gain_db > 10.0 && gain_db <= cfg.max_boost_db + 1.0e-4,
            "expected gain near max_boost_db ({}), got {gain_db} dB",
            cfg.max_boost_db
        );

        let input_rms = rms_db(&sine_frame(1_000.0, input_amp, 0));
        let output_rms = rms_db(&last_out);
        assert!(
            output_rms > input_rms + 9.0,
            "expected quiet speech to be boosted significantly: in={input_rms:.2} dB, out={output_rms:.2} dB"
        );
    }

    #[test]
    fn attenuates_loud_speech_smoothly_toward_target_lufs() {
        let cfg = LufsAgcConfig {
            target_lufs: -18.0,
            max_cut_db: 18.0,
            ..Default::default()
        };
        let mut agc = LufsAgc::new(cfg);

        // Loud speech (~-5 dBFS RMS).
        let input_amp = 0.85;
        let mut last_out = [0.0_f32; FRAME_LEN];
        let mut last_stats = agc.last_stats();
        for i in 0..150 {
            let mut frame = sine_frame(1_000.0, input_amp, i);
            last_stats = agc.process_frame(&mut frame, 0.95);
            last_out = frame;
        }

        assert!(
            last_stats.applied_gain_db < -6.0,
            "expected negative attenuation for loud speech, got {} dB",
            last_stats.applied_gain_db
        );
        let out_rms = rms_db(&last_out);
        assert!(
            out_rms < -14.0 && out_rms > -23.0,
            "expected leveled output near target loudness, got {out_rms:.2} dBFS"
        );
    }

    #[test]
    fn true_peak_limiter_enforces_ceiling_on_impulses_and_intersample_overshoots() {
        let ceiling_dbtp = -1.0;
        let ceiling_linear = db_to_linear(ceiling_dbtp);
        let mut limiter = TruePeakLimiter::new(TruePeakLimiterConfig {
            sample_rate_hz: SR,
            ceiling_dbtp,
            release_ms: 50.0,
        });

        // 1. High-amplitude impulse spikes.
        let mut impulse = [0.0_f32; FRAME_LEN];
        impulse[10] = 5.0;
        impulse[20] = -12.0;
        impulse[100] = 100.0;
        limiter.process_frame(&mut impulse);
        for &s in &impulse {
            assert!(s.is_finite());
            assert!(
                s.abs() <= ceiling_linear + 1.0e-5,
                "impulse sample {s} exceeded ceiling {ceiling_linear}"
            );
        }

        // 2. Inter-sample overshoot waveform: 12 kHz sine at 48 kHz sampled at 45 deg
        // phases yields [+0.85, +0.85, -0.85, -0.85] (sample peaks < ceiling, but
        // inter-sample true peak ~1.06 > ceiling).
        limiter.reset();
        let mut wave = [0.0_f32; FRAME_LEN];
        for (i, slot) in wave.iter_mut().enumerate() {
            *slot = match i % 4 {
                0 | 1 => 0.85,
                _ => -0.85,
            };
        }
        let raw_true_peak = estimate_true_peak_linear(&wave);
        assert!(
            raw_true_peak > ceiling_linear + 0.1,
            "test signal should have inter-sample overshoot above ceiling, got {raw_true_peak}"
        );

        limiter.process_frame(&mut wave);
        // After the initial 4-sample cubic window warms up, inter-sample true peak
        // must be constrained to <= ceiling_linear.
        let steady_true_peak = estimate_true_peak_linear(&wave[16..]);
        assert!(
            steady_true_peak <= ceiling_linear + 1.0e-3,
            "limited steady inter-sample true peak {steady_true_peak} exceeded ceiling {ceiling_linear}"
        );
    }

    #[test]
    fn sanitizes_nan_inf_and_denormals_without_panic() {
        let mut agc = LufsAgc::new(LufsAgcConfig::default());
        let mut adversarial = [0.0_f32; FRAME_LEN];
        adversarial[0] = f32::NAN;
        adversarial[1] = f32::INFINITY;
        adversarial[2] = f32::NEG_INFINITY;
        adversarial[3] = 1.0e-30; // subnormal / near-denormal
        adversarial[4] = -1.0e-25;
        adversarial[5] = 1.0e10;

        let stats = agc.process_frame(&mut adversarial, f32::NAN);
        assert!(stats.gate_frozen);
        assert!(stats.applied_gain_db.is_finite());

        let ceiling = agc.limiter().ceiling_linear();
        for &s in &adversarial {
            assert!(s.is_finite(), "non-finite output emitted: {s}");
            assert!(
                s == 0.0 || s.abs() >= DENORMAL_THRESHOLD,
                "denormal output emitted: {s}"
            );
            assert!(
                s.abs() <= ceiling + 1.0e-5,
                "sample {s} exceeded limiter ceiling {ceiling}"
            );
        }

        // Also test with high p_target and adversarial inputs.
        let mut adversarial2 = [f32::NAN; FRAME_LEN];
        adversarial2[10] = f32::INFINITY;
        let stats2 = agc.process_frame(&mut adversarial2, 1.5);
        assert_eq!(stats2.p_target, 1.0);
        for &s in &adversarial2 {
            assert!(s.is_finite());
            assert_eq!(s, 0.0);
        }
    }
}
