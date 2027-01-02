//! Pure-Rust audio DSP primitives for the 48 kHz stereo mix-minus engine.
//!
//! All processing functions are deterministic, offline-testable, and free of
//! heap allocations.

use crate::{
    FRAMES_PER_CHANNEL, INTERLEAVED_SAMPLES, MAX_SPEAKER_GAIN, MIN_SPEAKER_GAIN, SAMPLE_RATE_HZ,
};

/// Linear threshold (`|x| <= 0.8`) below which [`soft_clip_limiter`] is the
/// exact identity function.
pub const LIMITER_KNEE: f32 = 0.8;
/// Headroom above [`LIMITER_KNEE`] compressed smoothly toward `1.0` via `tanh`.
pub const LIMITER_HEADROOM: f32 = 0.2;

/// Priority-speaker activation threshold in dBFS (`-40 dBFS`).
pub const DUCKING_THRESHOLD_DBFS: f32 = -40.0;
/// Linear RMS equivalent of [`DUCKING_THRESHOLD_DBFS`] (`10^(-40/20) = 0.01`).
pub const DUCKING_THRESHOLD_RMS: f32 = 0.01;
/// Target linear attenuation applied to non-priority speakers while ducked
/// (`0.25`, approximately `-12 dB`).
pub const DUCKING_TARGET_GAIN: f32 = 0.25;
/// Maximum ducking attack time in milliseconds (reaches `0.25` within 1 tick).
pub const DUCKING_ATTACK_MS: f32 = 20.0;
/// Ducking release time in milliseconds (returns smoothly to `1.0`).
pub const DUCKING_RELEASE_MS: f32 = 250.0;

/// Per-sample downward slew step during ducking attack (`f64` to avoid
/// 960-step `f32` accumulation drift):
/// `(1.0 - 0.25) / (48_000 * 0.020) = 0.75 / 960.0`.
const DUCKING_ATTACK_STEP_PER_SAMPLE: f64 = (1.0 - DUCKING_TARGET_GAIN as f64)
    / ((SAMPLE_RATE_HZ as f64) * (DUCKING_ATTACK_MS as f64 / 1_000.0));

/// Per-sample upward slew step during ducking release (`f64` to avoid
/// 12_000-step `f32` accumulation drift):
/// `(1.0 - 0.25) / (48_000 * 0.250) = 0.75 / 12_000.0`.
const DUCKING_RELEASE_STEP_PER_SAMPLE: f64 = (1.0 - DUCKING_TARGET_GAIN as f64)
    / ((SAMPLE_RATE_HZ as f64) * (DUCKING_RELEASE_MS as f64 / 1_000.0));

/// Shared digital-silence stereo 20 ms frame for the Opus DTX silence fast path.
pub static ZERO_FRAME: [f32; INTERLEAVED_SAMPLES] = [0.0; INTERLEAVED_SAMPLES];

/// Replaces `NaN` and infinite input samples with `0.0`.
#[inline]
pub fn sanitize_sample(sample: f32) -> f32 {
    if sample.is_finite() {
        sample
    } else {
        0.0
    }
}

/// Validates that `gain` is finite and clamps it into
/// `[MIN_SPEAKER_GAIN, MAX_SPEAKER_GAIN]` (`0.0..=3.0`).
#[inline]
pub fn validate_and_clamp_gain(gain: f32) -> Option<f32> {
    if !gain.is_finite() {
        return None;
    }
    Some(gain.clamp(MIN_SPEAKER_GAIN, MAX_SPEAKER_GAIN))
}

/// C1-continuous soft-clipping limiter bounded within `[-1.0, 1.0]`.
///
/// - Exact identity for `|x| <= 0.8` ([`LIMITER_KNEE`]).
/// - For `|x| > 0.8`: `sign(x) * (0.8 + 0.2 * tanh((|x| - 0.8) / 0.2))`, which
///   is continuous with first derivative `1.0` at `|x| = 0.8` and monotonically
///   approaches `±1.0`.
/// - Never returns `NaN` or `Inf`: `NaN` maps to `0.0`, `+Inf` maps to `1.0`,
///   and `-Inf` maps to `-1.0`.
#[inline]
pub fn soft_clip_limiter(x: f32) -> f32 {
    if x.is_nan() {
        return 0.0;
    }
    if x.is_infinite() {
        return if x.is_sign_positive() { 1.0 } else { -1.0 };
    }
    let abs = x.abs();
    if abs <= LIMITER_KNEE {
        return x;
    }
    let abs_f64 = f64::from(abs);
    let knee = f64::from(LIMITER_KNEE);
    let headroom = f64::from(LIMITER_HEADROOM);
    let shaped = knee + headroom * ((abs_f64 - knee) / headroom).tanh();
    let signed = if x.is_sign_negative() {
        -shaped
    } else {
        shaped
    };
    (signed as f32).clamp(-1.0, 1.0)
}

/// Computes the RMS amplitude across a slice of sanitized `f32` PCM samples.
///
/// Non-finite samples are treated as `0.0`. Returns `0.0` for an empty slice.
pub fn frame_rms_stereo(samples: &[f32]) -> f32 {
    if samples.is_empty() {
        return 0.0;
    }
    let mut sum_sq = 0.0_f64;
    for &sample in samples {
        let s = f64::from(sanitize_sample(sample));
        sum_sq += s * s;
    }
    (sum_sq / (samples.len() as f64)).sqrt() as f32
}

/// Reports whether every sample in `samples` is digital silence (`0.0` after
/// non-finite sanitization). Any single non-zero finite sample returns `false`.
pub fn is_digital_silence(samples: &[f32]) -> bool {
    samples.iter().all(|&s| sanitize_sample(s) == 0.0)
}

/// Computes the per-sample linear ramp gain at stereo frame index
/// `frame_idx` (`0..FRAMES_PER_CHANNEL`) when ramping smoothly from
/// `start_gain` (last sample of previous frame) to `target_gain` (exact value
/// reached on `frame_idx == FRAMES_PER_CHANNEL - 1`).
#[inline]
pub fn linear_ramp_gain(start_gain: f32, target_gain: f32, frame_idx: usize) -> f32 {
    if start_gain == target_gain {
        return target_gain;
    }
    if frame_idx + 1 >= FRAMES_PER_CHANNEL {
        return target_gain;
    }
    let t = ((frame_idx + 1) as f32) / (FRAMES_PER_CHANNEL as f32);
    start_gain + (target_gain - start_gain) * t
}

/// Per-listener smooth ducking envelope for priority speakers.
#[derive(Debug, Clone, Copy, PartialEq)]
pub struct DuckingEnvelope {
    current_gain: f32,
}

impl Default for DuckingEnvelope {
    fn default() -> Self {
        Self::new()
    }
}

impl DuckingEnvelope {
    /// Creates an unducked (`1.0`) envelope.
    pub const fn new() -> Self {
        Self { current_gain: 1.0 }
    }

    /// Returns the envelope's current linear gain in `[DUCKING_TARGET_GAIN, 1.0]`.
    #[inline]
    pub const fn current_gain(&self) -> f32 {
        self.current_gain
    }

    /// Reports whether the envelope is fully settled at `1.0` with no active
    /// priority speaker.
    #[inline]
    pub fn is_settled_unducked(&self, priority_active: bool) -> bool {
        !priority_active && self.current_gain == 1.0
    }

    /// Advances the envelope by one 20 ms tick (`FRAMES_PER_CHANNEL` samples),
    /// writing the per-sample ducking multiplier into `out`.
    pub fn fill_frame(&mut self, priority_active: bool, out: &mut [f32; FRAMES_PER_CHANNEL]) {
        let mut g = f64::from(self.current_gain);
        let target_floor = f64::from(DUCKING_TARGET_GAIN);
        if priority_active {
            if g <= target_floor {
                out.fill(DUCKING_TARGET_GAIN);
                self.current_gain = DUCKING_TARGET_GAIN;
                return;
            }
            for slot in out.iter_mut() {
                g = (g - DUCKING_ATTACK_STEP_PER_SAMPLE).max(target_floor);
                if (g - target_floor) <= 1e-6 {
                    g = target_floor;
                }
                *slot = g as f32;
            }
        } else {
            if g >= 1.0 {
                out.fill(1.0);
                self.current_gain = 1.0;
                return;
            }
            for slot in out.iter_mut() {
                g = (g + DUCKING_RELEASE_STEP_PER_SAMPLE).min(1.0);
                if (1.0 - g) <= 1e-6 {
                    g = 1.0;
                }
                *slot = g as f32;
            }
        }
        self.current_gain = g as f32;
    }
}

/// Converts interleaved `i16` PCM (mono or stereo, up to one 20 ms tick) into
/// a stereo `f32` frame in `[-1.0, 1.0]`. Mono inputs are duplicated to both
/// channels; extra channels beyond stereo are dropped; short frames are
/// zero-padded.
pub fn i16_to_f32_stereo(src: &[i16], src_channels: usize, dst: &mut [f32; INTERLEAVED_SAMPLES]) {
    dst.fill(0.0);
    if src_channels == 0 || src.is_empty() {
        return;
    }
    const SCALE: f32 = 1.0 / 32_768.0;
    let frames = (src.len() / src_channels).min(FRAMES_PER_CHANNEL);
    if src_channels == 1 {
        for i in 0..frames {
            let v = f32::from(src[i]) * SCALE;
            dst[2 * i] = v;
            dst[2 * i + 1] = v;
        }
    } else {
        for i in 0..frames {
            let base = i * src_channels;
            dst[2 * i] = f32::from(src[base]) * SCALE;
            dst[2 * i + 1] = f32::from(src[base + 1]) * SCALE;
        }
    }
}

/// Converts a stereo `f32` frame in `[-1.0, 1.0]` into interleaved `i16` PCM.
/// Non-finite values become `0` and values outside `[-1.0, 1.0]` are clamped.
pub fn f32_to_i16_stereo(src: &[f32; INTERLEAVED_SAMPLES], dst: &mut [i16; INTERLEAVED_SAMPLES]) {
    for (out, &sample) in dst.iter_mut().zip(src.iter()) {
        let clamped = sanitize_sample(sample).clamp(-1.0, 1.0);
        *out = (clamped * 32_767.0).round() as i16;
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn limiter_identity_within_knee_and_bounded_c1_above() {
        // Exact identity for |x| <= 0.8.
        for &x in &[-0.8_f32, -0.5, -0.1, 0.0, 0.1, 0.5, 0.7999, 0.8] {
            assert_eq!(soft_clip_limiter(x), x, "expected exact identity at {x}");
        }

        // Monotonicity and strict [-1.0, 1.0] bounds across a wide sweep.
        let mut prev = -1.0_f32;
        for step in -20_000..=20_000 {
            let x = (step as f32) * 0.001; // -20.0 .. +20.0
            let y = soft_clip_limiter(x);
            assert!(y.is_finite(), "non-finite output at {x}");
            assert!((-1.0..=1.0).contains(&y), "out of bounds at {x}: {y}");
            assert!(
                y >= prev - 1e-7,
                "monotonicity violated at {x}: prev={prev}, y={y}"
            );
            prev = y;
        }

        // Continuity and C1 slope continuity at positive and negative knees.
        let eps = 1e-4_f32;
        for sign in [-1.0_f32, 1.0_f32] {
            let knee = sign * LIMITER_KNEE;
            let at_knee = soft_clip_limiter(knee);
            let left = soft_clip_limiter(knee - eps);
            let right = soft_clip_limiter(knee + eps);
            assert!((at_knee - knee).abs() < 1e-6);
            assert!((right - left).abs() < 3.0 * eps);
            let slope_left = (at_knee - left) / eps;
            let slope_right = (right - at_knee) / eps;
            assert!(
                (slope_left - 1.0).abs() < 1e-2,
                "left slope at {knee}: {slope_left}"
            );
            assert!(
                (slope_right - 1.0).abs() < 1e-2,
                "right slope at {knee}: {slope_right}"
            );
            assert!(
                (slope_right - slope_left).abs() < 1e-2,
                "slope jump at {knee}: left={slope_left}, right={slope_right}"
            );
        }

        // NaN, +Inf, -Inf, and huge finite inputs never produce NaN/Inf.
        for &x in &[
            f32::NAN,
            f32::INFINITY,
            f32::NEG_INFINITY,
            1e30,
            -1e30,
            f32::MAX,
            f32::MIN,
        ] {
            let y = soft_clip_limiter(x);
            assert!(y.is_finite(), "expected finite output for {x}, got {y}");
            assert!(
                (-1.0..=1.0).contains(&y),
                "expected bounded output for {x}, got {y}"
            );
        }
        assert_eq!(soft_clip_limiter(f32::NAN), 0.0);
        assert_eq!(soft_clip_limiter(f32::INFINITY), 1.0);
        assert_eq!(soft_clip_limiter(f32::NEG_INFINITY), -1.0);
    }

    #[test]
    fn gain_validation_and_clamping() {
        assert_eq!(validate_and_clamp_gain(-5.0), Some(0.0));
        assert_eq!(validate_and_clamp_gain(0.0), Some(0.0));
        assert_eq!(validate_and_clamp_gain(1.5), Some(1.5));
        assert_eq!(validate_and_clamp_gain(3.0), Some(3.0));
        assert_eq!(validate_and_clamp_gain(9.5), Some(3.0));
        assert_eq!(validate_and_clamp_gain(f32::NAN), None);
        assert_eq!(validate_and_clamp_gain(f32::INFINITY), None);
        assert_eq!(validate_and_clamp_gain(f32::NEG_INFINITY), None);
    }

    #[test]
    fn ducking_envelope_attack_and_release_timings() {
        let mut env = DuckingEnvelope::new();
        assert!(env.is_settled_unducked(false));
        let mut buf = [0.0_f32; FRAMES_PER_CHANNEL];

        // Attack reaches exact 0.25 within one 20 ms tick with smooth per-sample steps.
        env.fill_frame(true, &mut buf);
        assert!((buf[0] - 1.0).abs() < 0.01);
        for w in buf.windows(2) {
            assert!(w[1] <= w[0]);
            assert!((w[0] - w[1]) <= 0.001);
        }
        assert_eq!(buf[FRAMES_PER_CHANNEL - 1], DUCKING_TARGET_GAIN);
        assert_eq!(env.current_gain(), DUCKING_TARGET_GAIN);

        // Release rises smoothly over ~250 ms (12.5 ticks), not in a single step.
        env.fill_frame(false, &mut buf);
        assert!(buf[FRAMES_PER_CHANNEL - 1] > DUCKING_TARGET_GAIN);
        assert!(buf[FRAMES_PER_CHANNEL - 1] < 0.5);
        for w in buf.windows(2) {
            assert!(w[1] >= w[0]);
            assert!((w[1] - w[0]) <= 0.0005);
        }

        // After 13 total release ticks (260 ms), envelope settles back to exact 1.0.
        for _ in 0..12 {
            env.fill_frame(false, &mut buf);
        }
        assert_eq!(env.current_gain(), 1.0);
        assert!(env.is_settled_unducked(false));
    }

    #[test]
    fn pcm_roundtrip_and_mono_upmix() {
        let mono = [16_384_i16; FRAMES_PER_CHANNEL];
        let mut stereo_f32 = [0.0_f32; INTERLEAVED_SAMPLES];
        i16_to_f32_stereo(&mono, 1, &mut stereo_f32);
        for frame in 0..FRAMES_PER_CHANNEL {
            assert!((stereo_f32[2 * frame] - 0.5).abs() < 1e-4);
            assert!((stereo_f32[2 * frame + 1] - 0.5).abs() < 1e-4);
        }

        let mut stereo_i16 = [0_i16; INTERLEAVED_SAMPLES];
        f32_to_i16_stereo(&stereo_f32, &mut stereo_i16);
        assert!((stereo_i16[0] - 16_384).abs() <= 1);
        assert!((stereo_i16[1] - 16_384).abs() <= 1);
    }
}
