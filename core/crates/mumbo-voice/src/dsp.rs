//! Zero-dependency, lock-free, allocation-free-per-block 48 kHz built-in DSP
//! nodes for Mumbo desktop clients (Windows/Linux), aligned with
//! `protocol/preset-v2.schema.json` and `mumbo_core::preset_v2`.
//!
//! Every node sanitizes non-finite inputs (`NaN`, `±Inf`), flushes subnormals,
//! and guarantees strictly bounded finite outputs in `[-1.0, 1.0]`.

use std::f32::consts::PI;

use mumbo_core::preset_v2::{
    BuiltinCompressorParams, BuiltinDuckerParams, BuiltinEqParams, BuiltinGateParams,
    BuiltinLimiterParams, BuiltinNodeSpec, PRESET_MAX_MIX, PRESET_MAX_STAGE_GAIN, PRESET_MIN_MIX,
    PRESET_MIN_STAGE_GAIN,
};

use crate::DEFAULT_AUDIO_SAMPLE_RATE_HZ;

/// Hard minimum sample rate fallback when an invalid sample rate is passed.
const MIN_SAMPLE_RATE_HZ: f32 = 8_000.0;
/// Hard maximum sample rate fallback.
const MAX_SAMPLE_RATE_HZ: f32 = 192_000.0;
/// Minimum linear amplitude floor to prevent `log10(0)` / denormals (~-120 dBFS).
const MIN_LINEAR_FLOOR: f32 = 1.0e-6;
/// Subnormal flush threshold.
const DENORMAL_THRESHOLD: f32 = 1.0e-20;

#[inline]
fn sanitize_sample_rate(sample_rate_hz: f32) -> f32 {
    if sample_rate_hz.is_finite() && sample_rate_hz > 0.0 {
        sample_rate_hz.clamp(MIN_SAMPLE_RATE_HZ, MAX_SAMPLE_RATE_HZ)
    } else {
        DEFAULT_AUDIO_SAMPLE_RATE_HZ as f32
    }
}

#[inline]
fn sanitize_sample(sample: f32) -> f32 {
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
fn sanitize_envelope(value: f32) -> f32 {
    if !value.is_finite() || value <= DENORMAL_THRESHOLD {
        0.0
    } else {
        value.min(1.0)
    }
}

#[inline]
fn sanitize_param(value: f32, default: f32, min: f32, max: f32) -> f32 {
    if value.is_finite() {
        value.clamp(min, max)
    } else {
        default
    }
}

#[inline]
fn db_to_linear(db: f32) -> f32 {
    if !db.is_finite() {
        return 1.0;
    }
    10.0_f32.powf(db.clamp(-120.0, 48.0) / 20.0)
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

/// Transposed Direct Form II biquad filter coefficients.
#[derive(Debug, Clone, Copy, PartialEq)]
struct BiquadCoeffs {
    b0: f32,
    b1: f32,
    b2: f32,
    a1: f32,
    a2: f32,
}

impl BiquadCoeffs {
    fn high_pass(sample_rate_hz: f32, freq_hz: f32, q: f32) -> Self {
        let nyquist = sample_rate_hz * 0.49;
        let f = freq_hz.clamp(20.0, nyquist);
        let omega = 2.0 * PI * f / sample_rate_hz;
        let (sin_w, cos_w) = omega.sin_cos();
        let alpha = sin_w / (2.0 * q.max(0.1));
        let a0 = 1.0 + alpha;
        Self {
            b0: ((1.0 + cos_w) * 0.5) / a0,
            b1: (-(1.0 + cos_w)) / a0,
            b2: ((1.0 + cos_w) * 0.5) / a0,
            a1: (-2.0 * cos_w) / a0,
            a2: (1.0 - alpha) / a0,
        }
    }

    fn peaking(sample_rate_hz: f32, freq_hz: f32, gain_db: f32, q: f32) -> Self {
        let nyquist = sample_rate_hz * 0.49;
        let f = freq_hz.clamp(20.0, nyquist);
        let amp = 10.0_f32.powf(gain_db.clamp(-18.0, 18.0) / 40.0);
        let omega = 2.0 * PI * f / sample_rate_hz;
        let (sin_w, cos_w) = omega.sin_cos();
        let alpha = sin_w / (2.0 * q.max(0.1));
        let a0 = 1.0 + alpha / amp;
        Self {
            b0: (1.0 + alpha * amp) / a0,
            b1: (-2.0 * cos_w) / a0,
            b2: (1.0 - alpha * amp) / a0,
            a1: (-2.0 * cos_w) / a0,
            a2: (1.0 - alpha / amp) / a0,
        }
    }

    fn high_shelf(sample_rate_hz: f32, freq_hz: f32, gain_db: f32) -> Self {
        let nyquist = sample_rate_hz * 0.49;
        let f = freq_hz.clamp(20.0, nyquist);
        let amp = 10.0_f32.powf(gain_db.clamp(-18.0, 18.0) / 40.0);
        let omega = 2.0 * PI * f / sample_rate_hz;
        let (sin_w, cos_w) = omega.sin_cos();
        let sqrt_amp = amp.sqrt();
        let alpha = sin_w * 0.5 * 2.0_f32.sqrt();
        let two_sqrt_a_alpha = 2.0 * sqrt_amp * alpha;
        let a0 = (amp + 1.0) - (amp - 1.0) * cos_w + two_sqrt_a_alpha;
        Self {
            b0: (amp * ((amp + 1.0) + (amp - 1.0) * cos_w + two_sqrt_a_alpha)) / a0,
            b1: (-2.0 * amp * ((amp - 1.0) + (amp + 1.0) * cos_w)) / a0,
            b2: (amp * ((amp + 1.0) + (amp - 1.0) * cos_w - two_sqrt_a_alpha)) / a0,
            a1: (2.0 * ((amp - 1.0) - (amp + 1.0) * cos_w)) / a0,
            a2: ((amp + 1.0) - (amp - 1.0) * cos_w - two_sqrt_a_alpha) / a0,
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
        if y.abs() < DENORMAL_THRESHOLD {
            y = 0.0;
        }
        if z1.abs() < DENORMAL_THRESHOLD {
            z1 = 0.0;
        }
        if z2.abs() < DENORMAL_THRESHOLD {
            z2 = 0.0;
        }
        self.z1 = z1;
        self.z2 = z2;
        y
    }
}

/// `builtin.eq`: 3-band voice EQ (2nd-order HPF + peaking mid + high shelf).
#[derive(Debug, Clone)]
pub struct BuiltinEqNode {
    sample_rate_hz: f32,
    params: BuiltinEqParams,
    hpf_coeffs: BiquadCoeffs,
    mid_coeffs: BiquadCoeffs,
    shelf_coeffs: BiquadCoeffs,
    hpf_state: BiquadState,
    mid_state: BiquadState,
    shelf_state: BiquadState,
}

impl BuiltinEqNode {
    pub fn new(sample_rate_hz: f32, params: BuiltinEqParams) -> Self {
        let sr = sanitize_sample_rate(sample_rate_hz);
        let sanitized = sanitize_eq_params(params);
        Self {
            sample_rate_hz: sr,
            params: sanitized,
            hpf_coeffs: BiquadCoeffs::high_pass(
                sr,
                sanitized.hpf_hz,
                std::f32::consts::FRAC_1_SQRT_2,
            ),
            mid_coeffs: BiquadCoeffs::peaking(
                sr,
                sanitized.mid_freq_hz,
                sanitized.mid_gain_db,
                sanitized.mid_q,
            ),
            shelf_coeffs: BiquadCoeffs::high_shelf(
                sr,
                sanitized.high_shelf_hz,
                sanitized.high_shelf_gain_db,
            ),
            hpf_state: BiquadState::default(),
            mid_state: BiquadState::default(),
            shelf_state: BiquadState::default(),
        }
    }

    pub fn params(&self) -> BuiltinEqParams {
        self.params
    }

    pub fn set_params(&mut self, params: BuiltinEqParams) {
        let sanitized = sanitize_eq_params(params);
        self.params = sanitized;
        self.hpf_coeffs = BiquadCoeffs::high_pass(
            self.sample_rate_hz,
            sanitized.hpf_hz,
            std::f32::consts::FRAC_1_SQRT_2,
        );
        self.mid_coeffs = BiquadCoeffs::peaking(
            self.sample_rate_hz,
            sanitized.mid_freq_hz,
            sanitized.mid_gain_db,
            sanitized.mid_q,
        );
        self.shelf_coeffs = BiquadCoeffs::high_shelf(
            self.sample_rate_hz,
            sanitized.high_shelf_hz,
            sanitized.high_shelf_gain_db,
        );
    }

    pub fn reset(&mut self) {
        self.hpf_state.reset();
        self.mid_state.reset();
        self.shelf_state.reset();
    }

    #[inline]
    pub fn process_sample(&mut self, input: f32) -> f32 {
        let x = sanitize_sample(input);
        let y1 = self.hpf_state.process(x, self.hpf_coeffs);
        let y2 = self.mid_state.process(y1, self.mid_coeffs);
        let y3 = self.shelf_state.process(y2, self.shelf_coeffs);
        sanitize_sample(y3)
    }

    pub fn process_block(&mut self, samples: &mut [f32]) {
        for sample in samples.iter_mut() {
            *sample = self.process_sample(*sample);
        }
    }
}

fn sanitize_eq_params(p: BuiltinEqParams) -> BuiltinEqParams {
    let d = BuiltinEqParams::default();
    BuiltinEqParams {
        hpf_hz: sanitize_param(p.hpf_hz, d.hpf_hz, 20.0, 500.0),
        mid_freq_hz: sanitize_param(p.mid_freq_hz, d.mid_freq_hz, 200.0, 8000.0),
        mid_gain_db: sanitize_param(p.mid_gain_db, d.mid_gain_db, -18.0, 18.0),
        mid_q: sanitize_param(p.mid_q, d.mid_q, 0.3, 10.0),
        high_shelf_hz: sanitize_param(p.high_shelf_hz, d.high_shelf_hz, 2000.0, 16000.0),
        high_shelf_gain_db: sanitize_param(p.high_shelf_gain_db, d.high_shelf_gain_db, -18.0, 18.0),
    }
}

/// `builtin.gate`: hysteresis noise gate with configurable floor, attack, hold, and release.
#[derive(Debug, Clone)]
pub struct BuiltinGateNode {
    sample_rate_hz: f32,
    params: BuiltinGateParams,
    open_threshold: f32,
    close_threshold: f32,
    floor_gain: f32,
    attack_coeff: f32,
    release_coeff: f32,
    hold_samples: u32,
    env: f32,
    gain: f32,
    is_open: bool,
    hold_remaining: u32,
}

impl BuiltinGateNode {
    pub fn new(sample_rate_hz: f32, params: BuiltinGateParams) -> Self {
        let sr = sanitize_sample_rate(sample_rate_hz);
        let mut node = Self {
            sample_rate_hz: sr,
            params: BuiltinGateParams::default(),
            open_threshold: 0.0,
            close_threshold: 0.0,
            floor_gain: 0.01,
            attack_coeff: 0.0,
            release_coeff: 0.0,
            hold_samples: 0,
            env: 0.0,
            gain: 0.01,
            is_open: false,
            hold_remaining: 0,
        };
        node.set_params(params);
        node.gain = node.floor_gain;
        node
    }

    pub fn params(&self) -> BuiltinGateParams {
        self.params
    }

    pub fn set_params(&mut self, params: BuiltinGateParams) {
        let p = sanitize_gate_params(params);
        self.params = p;
        self.open_threshold = db_to_linear(p.threshold_db).clamp(MIN_LINEAR_FLOOR, 1.0);
        self.close_threshold = db_to_linear((p.threshold_db - p.hysteresis_db).max(-120.0))
            .clamp(MIN_LINEAR_FLOOR, self.open_threshold);
        self.floor_gain = db_to_linear(p.range_db).clamp(0.0, 1.0);
        self.attack_coeff = time_ms_to_coeff(p.attack_ms, self.sample_rate_hz);
        self.release_coeff = time_ms_to_coeff(p.release_ms, self.sample_rate_hz);
        self.hold_samples = ((p.hold_ms * 0.001 * self.sample_rate_hz).round() as u32)
            .min((self.sample_rate_hz * 2.0) as u32);
    }

    pub fn reset(&mut self) {
        self.env = 0.0;
        self.gain = self.floor_gain;
        self.is_open = false;
        self.hold_remaining = 0;
    }

    #[inline]
    pub fn process_sample(&mut self, input: f32) -> f32 {
        let x = sanitize_sample(input);
        let abs_x = x.abs();
        let env_coeff = if abs_x > self.env {
            self.attack_coeff
        } else {
            self.release_coeff
        };
        self.env = sanitize_envelope(env_coeff * self.env + (1.0 - env_coeff) * abs_x);

        if self.env >= self.open_threshold {
            self.is_open = true;
            self.hold_remaining = self.hold_samples;
        } else if self.is_open && self.env < self.close_threshold {
            if self.hold_remaining > 0 {
                self.hold_remaining -= 1;
            } else {
                self.is_open = false;
            }
        }

        let target_gain = if self.is_open { 1.0 } else { self.floor_gain };
        let g_coeff = if target_gain > self.gain {
            self.attack_coeff
        } else {
            self.release_coeff
        };
        self.gain = (g_coeff * self.gain + (1.0 - g_coeff) * target_gain).clamp(0.0, 1.0);
        sanitize_sample(x * self.gain)
    }

    pub fn process_block(&mut self, samples: &mut [f32]) {
        for sample in samples.iter_mut() {
            *sample = self.process_sample(*sample);
        }
    }
}

fn sanitize_gate_params(p: BuiltinGateParams) -> BuiltinGateParams {
    let d = BuiltinGateParams::default();
    BuiltinGateParams {
        threshold_db: sanitize_param(p.threshold_db, d.threshold_db, -80.0, 0.0),
        hysteresis_db: sanitize_param(p.hysteresis_db, d.hysteresis_db, 0.0, 24.0),
        range_db: sanitize_param(p.range_db, d.range_db, -80.0, 0.0),
        attack_ms: sanitize_param(p.attack_ms, d.attack_ms, 0.1, 100.0),
        hold_ms: sanitize_param(p.hold_ms, d.hold_ms, 0.0, 1000.0),
        release_ms: sanitize_param(p.release_ms, d.release_ms, 5.0, 2000.0),
    }
}

/// `builtin.compressor`: feed-forward peak-smoothed compressor with bounded makeup gain.
#[derive(Debug, Clone)]
pub struct BuiltinCompressorNode {
    sample_rate_hz: f32,
    params: BuiltinCompressorParams,
    threshold_linear: f32,
    slope: f32,
    makeup_linear: f32,
    attack_coeff: f32,
    release_coeff: f32,
    env: f32,
}

impl BuiltinCompressorNode {
    pub fn new(sample_rate_hz: f32, params: BuiltinCompressorParams) -> Self {
        let sr = sanitize_sample_rate(sample_rate_hz);
        let mut node = Self {
            sample_rate_hz: sr,
            params: BuiltinCompressorParams::default(),
            threshold_linear: 0.125,
            slope: 0.75,
            makeup_linear: 1.0,
            attack_coeff: 0.0,
            release_coeff: 0.0,
            env: 0.0,
        };
        node.set_params(params);
        node
    }

    pub fn params(&self) -> BuiltinCompressorParams {
        self.params
    }

    pub fn set_params(&mut self, params: BuiltinCompressorParams) {
        let p = sanitize_compressor_params(params);
        self.params = p;
        self.threshold_linear = db_to_linear(p.threshold_db).clamp(MIN_LINEAR_FLOOR, 1.0);
        self.slope = (1.0 - 1.0 / p.ratio).clamp(0.0, 0.95);
        self.makeup_linear = db_to_linear(p.makeup_gain_db).clamp(1.0, 16.0);
        self.attack_coeff = time_ms_to_coeff(p.attack_ms, self.sample_rate_hz);
        self.release_coeff = time_ms_to_coeff(p.release_ms, self.sample_rate_hz);
    }

    pub fn reset(&mut self) {
        self.env = 0.0;
    }

    #[inline]
    pub fn process_sample(&mut self, input: f32) -> f32 {
        let x = sanitize_sample(input);
        let abs_x = x.abs();
        let coeff = if abs_x > self.env {
            self.attack_coeff
        } else {
            self.release_coeff
        };
        self.env = sanitize_envelope(coeff * self.env + (1.0 - coeff) * abs_x);

        let comp_gain = if self.env > self.threshold_linear {
            (self.env / self.threshold_linear).powf(-self.slope)
        } else {
            1.0
        };
        let total_gain = if comp_gain.is_finite() {
            (comp_gain * self.makeup_linear).clamp(0.0, 16.0)
        } else {
            1.0
        };
        sanitize_sample(x * total_gain)
    }

    pub fn process_block(&mut self, samples: &mut [f32]) {
        for sample in samples.iter_mut() {
            *sample = self.process_sample(*sample);
        }
    }
}

fn sanitize_compressor_params(p: BuiltinCompressorParams) -> BuiltinCompressorParams {
    let d = BuiltinCompressorParams::default();
    BuiltinCompressorParams {
        threshold_db: sanitize_param(p.threshold_db, d.threshold_db, -60.0, 0.0),
        ratio: sanitize_param(p.ratio, d.ratio, 1.0, 20.0),
        attack_ms: sanitize_param(p.attack_ms, d.attack_ms, 0.1, 200.0),
        release_ms: sanitize_param(p.release_ms, d.release_ms, 5.0, 2000.0),
        makeup_gain_db: sanitize_param(p.makeup_gain_db, d.makeup_gain_db, 0.0, 24.0),
    }
}

/// `builtin.ducker`: sidechain-capable ducker driven by an external envelope/RMS level.
#[derive(Debug, Clone)]
pub struct BuiltinDuckerNode {
    sample_rate_hz: f32,
    params: BuiltinDuckerParams,
    threshold_linear: f32,
    min_gain: f32,
    slope: f32,
    attack_coeff: f32,
    release_coeff: f32,
    hold_samples: u32,
    env: f32,
    hold_remaining: u32,
    last_gain: f32,
}

impl BuiltinDuckerNode {
    pub fn new(sample_rate_hz: f32, params: BuiltinDuckerParams) -> Self {
        let sr = sanitize_sample_rate(sample_rate_hz);
        let mut node = Self {
            sample_rate_hz: sr,
            params: BuiltinDuckerParams::default(),
            threshold_linear: 0.063,
            min_gain: 0.25,
            slope: 0.833,
            attack_coeff: 0.0,
            release_coeff: 0.0,
            hold_samples: 0,
            env: 0.0,
            hold_remaining: 0,
            last_gain: 1.0,
        };
        node.set_params(params);
        node
    }

    pub fn params(&self) -> BuiltinDuckerParams {
        self.params
    }

    pub fn last_gain(&self) -> f32 {
        self.last_gain
    }

    pub fn set_params(&mut self, params: BuiltinDuckerParams) {
        let p = sanitize_ducker_params(params);
        self.params = p;
        self.threshold_linear = db_to_linear(p.threshold_db).clamp(MIN_LINEAR_FLOOR, 1.0);
        self.min_gain = db_to_linear(p.depth_db).clamp(0.0, 1.0);
        self.slope = (1.0 - 1.0 / p.ratio).clamp(0.0, 0.95);
        self.attack_coeff = time_ms_to_coeff(p.attack_ms, self.sample_rate_hz);
        self.release_coeff = time_ms_to_coeff(p.release_ms, self.sample_rate_hz);
        self.hold_samples = ((p.hold_ms * 0.001 * self.sample_rate_hz).round() as u32)
            .min((self.sample_rate_hz * 3.0) as u32);
    }

    pub fn reset(&mut self) {
        self.env = 0.0;
        self.hold_remaining = 0;
        self.last_gain = 1.0;
    }

    #[inline]
    pub fn process_sample_with_sidechain(&mut self, input: f32, sidechain_level: f32) -> f32 {
        let x = sanitize_sample(input);
        let sc = sanitize_envelope(sidechain_level.abs());

        if sc > self.env {
            self.env =
                sanitize_envelope(self.attack_coeff * self.env + (1.0 - self.attack_coeff) * sc);
            if self.env >= self.threshold_linear {
                self.hold_remaining = self.hold_samples;
            }
        } else if self.hold_remaining > 0 {
            self.hold_remaining -= 1;
        } else {
            self.env =
                sanitize_envelope(self.release_coeff * self.env + (1.0 - self.release_coeff) * sc);
        }

        let gain = if self.env > self.threshold_linear {
            let reduced = (self.env / self.threshold_linear).powf(-self.slope);
            if reduced.is_finite() {
                reduced.clamp(self.min_gain, 1.0)
            } else {
                1.0
            }
        } else {
            1.0
        };
        self.last_gain = gain;
        sanitize_sample(x * gain)
    }

    pub fn process_block_with_sidechain(&mut self, samples: &mut [f32], sidechain_level: f32) {
        for sample in samples.iter_mut() {
            *sample = self.process_sample_with_sidechain(*sample, sidechain_level);
        }
    }
}

fn sanitize_ducker_params(p: BuiltinDuckerParams) -> BuiltinDuckerParams {
    let d = BuiltinDuckerParams::default();
    BuiltinDuckerParams {
        threshold_db: sanitize_param(p.threshold_db, d.threshold_db, -60.0, 0.0),
        depth_db: sanitize_param(p.depth_db, d.depth_db, -48.0, 0.0),
        ratio: sanitize_param(p.ratio, d.ratio, 1.0, 20.0),
        attack_ms: sanitize_param(p.attack_ms, d.attack_ms, 0.1, 200.0),
        hold_ms: sanitize_param(p.hold_ms, d.hold_ms, 0.0, 2000.0),
        release_ms: sanitize_param(p.release_ms, d.release_ms, 10.0, 3000.0),
    }
}

/// `builtin.limiter`: zero-latency brickwall peak limiter with strict ceiling enforcement.
#[derive(Debug, Clone)]
pub struct BuiltinLimiterNode {
    sample_rate_hz: f32,
    params: BuiltinLimiterParams,
    ceiling_linear: f32,
    input_gain_linear: f32,
    release_coeff: f32,
    gain: f32,
}

impl BuiltinLimiterNode {
    pub fn new(sample_rate_hz: f32, params: BuiltinLimiterParams) -> Self {
        let sr = sanitize_sample_rate(sample_rate_hz);
        let mut node = Self {
            sample_rate_hz: sr,
            params: BuiltinLimiterParams::default(),
            ceiling_linear: 0.891,
            input_gain_linear: 1.0,
            release_coeff: 0.0,
            gain: 1.0,
        };
        node.set_params(params);
        node
    }

    pub fn params(&self) -> BuiltinLimiterParams {
        self.params
    }

    pub fn ceiling_linear(&self) -> f32 {
        self.ceiling_linear
    }

    pub fn set_params(&mut self, params: BuiltinLimiterParams) {
        let p = sanitize_limiter_params(params);
        self.params = p;
        self.ceiling_linear = db_to_linear(p.ceiling_db).clamp(MIN_LINEAR_FLOOR, 1.0);
        self.input_gain_linear = db_to_linear(p.input_gain_db).clamp(1.0, 16.0);
        self.release_coeff = time_ms_to_coeff(p.release_ms, self.sample_rate_hz);
    }

    pub fn reset(&mut self) {
        self.gain = 1.0;
    }

    #[inline]
    pub fn process_sample(&mut self, input: f32) -> f32 {
        let x = if input.is_finite() {
            (input.clamp(-16.0, 16.0) * self.input_gain_linear).clamp(-256.0, 256.0)
        } else {
            0.0
        };
        let abs_x = x.abs();
        let target_gain = if abs_x > self.ceiling_linear {
            (self.ceiling_linear / abs_x).clamp(0.0, 1.0)
        } else {
            1.0
        };

        if target_gain < self.gain {
            // Instant attack guarantees brickwall limiting without lookahead delay.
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

    pub fn process_block(&mut self, samples: &mut [f32]) {
        for sample in samples.iter_mut() {
            *sample = self.process_sample(*sample);
        }
    }
}

fn sanitize_limiter_params(p: BuiltinLimiterParams) -> BuiltinLimiterParams {
    let d = BuiltinLimiterParams::default();
    BuiltinLimiterParams {
        ceiling_db: sanitize_param(p.ceiling_db, d.ceiling_db, -24.0, 0.0),
        release_ms: sanitize_param(p.release_ms, d.release_ms, 5.0, 1000.0),
        input_gain_db: sanitize_param(p.input_gain_db, d.input_gain_db, 0.0, 24.0),
    }
}

/// Unified lock-free built-in DSP node constructible directly from a Preset v2
/// [`BuiltinNodeSpec`].
#[derive(Debug, Clone)]
pub enum BuiltinDspNode {
    Eq(BuiltinEqNode),
    Gate(BuiltinGateNode),
    Compressor(BuiltinCompressorNode),
    Ducker(BuiltinDuckerNode),
    Limiter(BuiltinLimiterNode),
}

impl BuiltinDspNode {
    pub fn from_spec(sample_rate_hz: f32, spec: &BuiltinNodeSpec) -> Self {
        match spec {
            BuiltinNodeSpec::Eq(p) => Self::Eq(BuiltinEqNode::new(sample_rate_hz, *p)),
            BuiltinNodeSpec::Gate(p) => Self::Gate(BuiltinGateNode::new(sample_rate_hz, *p)),
            BuiltinNodeSpec::Compressor(p) => {
                Self::Compressor(BuiltinCompressorNode::new(sample_rate_hz, *p))
            }
            BuiltinNodeSpec::Ducker(p) => Self::Ducker(BuiltinDuckerNode::new(sample_rate_hz, *p)),
            BuiltinNodeSpec::Limiter(p) => {
                Self::Limiter(BuiltinLimiterNode::new(sample_rate_hz, *p))
            }
        }
    }

    pub fn type_id(&self) -> &'static str {
        match self {
            Self::Eq(_) => "builtin.eq",
            Self::Gate(_) => "builtin.gate",
            Self::Compressor(_) => "builtin.compressor",
            Self::Ducker(_) => "builtin.ducker",
            Self::Limiter(_) => "builtin.limiter",
        }
    }

    pub fn reset(&mut self) {
        match self {
            Self::Eq(n) => n.reset(),
            Self::Gate(n) => n.reset(),
            Self::Compressor(n) => n.reset(),
            Self::Ducker(n) => n.reset(),
            Self::Limiter(n) => n.reset(),
        }
    }

    /// Processes a block in-place with optional dry/wet mix, stage gain, bypass,
    /// and external sidechain RMS envelope (used by `builtin.ducker`).
    pub fn process_block_with_controls(
        &mut self,
        samples: &mut [f32],
        sidechain_level: Option<f32>,
        bypassed: bool,
        stage_gain: f32,
        mix: f32,
    ) {
        if bypassed {
            for sample in samples.iter_mut() {
                *sample = sanitize_sample(*sample);
            }
            return;
        }
        let gain = sanitize_param(
            stage_gain,
            1.0,
            PRESET_MIN_STAGE_GAIN,
            PRESET_MAX_STAGE_GAIN,
        );
        let wet_mix = sanitize_param(mix, 1.0, PRESET_MIN_MIX, PRESET_MAX_MIX);
        let dry_mix = 1.0 - wet_mix;
        let sc = sidechain_level.unwrap_or(0.0);

        for sample in samples.iter_mut() {
            let dry = sanitize_sample(*sample);
            let wet = match self {
                Self::Eq(n) => n.process_sample(dry),
                Self::Gate(n) => n.process_sample(dry),
                Self::Compressor(n) => n.process_sample(dry),
                Self::Ducker(n) => n.process_sample_with_sidechain(dry, sc),
                Self::Limiter(n) => n.process_sample(dry),
            };
            let blended = (dry * dry_mix + wet * wet_mix) * gain;
            *sample = sanitize_sample(blended);
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    const SR: f32 = 48_000.0;

    fn sine_wave(freq_hz: f32, amp: f32, len: usize) -> Vec<f32> {
        (0..len)
            .map(|i| amp * (2.0 * PI * freq_hz * (i as f32) / SR).sin())
            .collect()
    }

    fn rms(samples: &[f32]) -> f32 {
        if samples.is_empty() {
            return 0.0;
        }
        let sum: f64 = samples.iter().map(|&s| f64::from(s) * f64::from(s)).sum();
        (sum / samples.len() as f64).sqrt() as f32
    }

    fn assert_all_finite_bounded(samples: &[f32], bound: f32, label: &str) {
        for (i, &s) in samples.iter().enumerate() {
            assert!(s.is_finite(), "{label}: non-finite sample at {i}: {s}");
            assert!(
                s.abs() <= bound,
                "{label}: sample at {i} ({s}) exceeded bound {bound}"
            );
        }
    }

    fn extreme_buffer() -> Vec<f32> {
        vec![
            f32::NAN,
            f32::INFINITY,
            f32::NEG_INFINITY,
            1.0e20,
            -1.0e20,
            1.0e-40,
            -1.0e-40,
            100.0,
            -100.0,
            0.0,
            0.5,
            -0.5,
        ]
    }

    #[test]
    fn eq_attenuates_sub_bass_and_passes_voice_band() {
        let mut eq = BuiltinEqNode::new(
            SR,
            BuiltinEqParams {
                hpf_hz: 200.0,
                mid_freq_hz: 1000.0,
                mid_gain_db: 0.0,
                mid_q: 1.0,
                high_shelf_hz: 8000.0,
                high_shelf_gain_db: 0.0,
            },
        );
        let mut low = sine_wave(30.0, 0.5, 4800);
        let low_in_rms = rms(&low);
        eq.process_block(&mut low);
        let low_out_rms = rms(&low[2400..]);
        assert_all_finite_bounded(&low, 1.0, "eq_low");
        assert!(
            low_out_rms < low_in_rms * 0.15,
            "expected HPF to strongly attenuate 30 Hz: in={low_in_rms}, out={low_out_rms}"
        );

        eq.reset();
        let mut mid = sine_wave(1000.0, 0.5, 4800);
        let mid_in_rms = rms(&mid);
        eq.process_block(&mut mid);
        let mid_out_rms = rms(&mid[2400..]);
        assert_all_finite_bounded(&mid, 1.0, "eq_mid");
        assert!(
            mid_out_rms > mid_in_rms * 0.9,
            "expected 1 kHz to pass cleanly: in={mid_in_rms}, out={mid_out_rms}"
        );
    }

    #[test]
    fn gate_attenuates_quiet_floor_and_opens_on_loud_signal() {
        let mut gate = BuiltinGateNode::new(
            SR,
            BuiltinGateParams {
                threshold_db: -24.0,
                hysteresis_db: 4.0,
                range_db: -40.0,
                attack_ms: 1.0,
                hold_ms: 10.0,
                release_ms: 20.0,
            },
        );
        let mut quiet = sine_wave(1000.0, 0.01, 4800); // ~-40 dBFS
        let quiet_in = rms(&quiet);
        gate.process_block(&mut quiet);
        assert_all_finite_bounded(&quiet, 1.0, "gate_quiet");
        assert!(
            rms(&quiet[2400..]) < quiet_in * 0.1,
            "expected quiet floor to stay attenuated"
        );

        let mut loud = sine_wave(1000.0, 0.5, 4800); // ~-6 dBFS
        let loud_in = rms(&loud);
        gate.process_block(&mut loud);
        assert_all_finite_bounded(&loud, 1.0, "gate_loud");
        assert!(
            rms(&loud[2400..]) > loud_in * 0.85,
            "expected gate to open for loud signal"
        );
    }

    #[test]
    fn compressor_reduces_peaks_above_threshold() {
        let mut comp = BuiltinCompressorNode::new(
            SR,
            BuiltinCompressorParams {
                threshold_db: -20.0,
                ratio: 8.0,
                attack_ms: 1.0,
                release_ms: 40.0,
                makeup_gain_db: 0.0,
            },
        );
        let mut loud = sine_wave(1000.0, 0.8, 4800);
        let in_rms = rms(&loud);
        comp.process_block(&mut loud);
        let out_rms = rms(&loud[2400..]);
        assert_all_finite_bounded(&loud, 1.0, "compressor");
        assert!(
            out_rms < in_rms * 0.45,
            "expected significant compression: in={in_rms}, out={out_rms}"
        );
    }

    #[test]
    fn ducker_attenuates_during_sidechain_and_recovers_after_release() {
        let mut ducker = BuiltinDuckerNode::new(
            SR,
            BuiltinDuckerParams {
                threshold_db: -24.0,
                depth_db: -18.0,
                ratio: 8.0,
                attack_ms: 1.0,
                hold_ms: 10.0,
                release_ms: 40.0,
            },
        );
        let mut active = sine_wave(440.0, 0.5, 4800);
        let base_rms = rms(&active);
        ducker.process_block_with_sidechain(&mut active, 0.5);
        let ducked_rms = rms(&active[2400..]);
        assert_all_finite_bounded(&active, 1.0, "ducker_active");
        assert!(
            ducked_rms < base_rms * 0.35,
            "expected ducking under active sidechain: base={base_rms}, ducked={ducked_rms}"
        );

        let mut recovered = sine_wave(440.0, 0.5, 24_000); // 500 ms silence on sidechain
        ducker.process_block_with_sidechain(&mut recovered, 0.0);
        let recovered_rms = rms(&recovered[19_200..]);
        assert_all_finite_bounded(&recovered, 1.0, "ducker_recovered");
        assert!(
            recovered_rms > base_rms * 0.9,
            "expected ducker to recover after hold+release: base={base_rms}, recovered={recovered_rms}"
        );
    }

    #[test]
    fn limiter_enforces_strict_ceiling_even_with_extreme_input_gain() {
        let mut limiter = BuiltinLimiterNode::new(
            SR,
            BuiltinLimiterParams {
                ceiling_db: -3.0,
                release_ms: 20.0,
                input_gain_db: 24.0,
            },
        );
        let ceiling = limiter.ceiling_linear();
        let mut buf = sine_wave(1000.0, 1.0, 4800);
        buf.extend(extreme_buffer());
        limiter.process_block(&mut buf);
        assert_all_finite_bounded(&buf, ceiling + 1.0e-6, "limiter_ceiling");
    }

    #[test]
    fn all_five_nodes_stay_finite_and_bounded_under_extreme_inputs() {
        let specs = vec![
            BuiltinNodeSpec::Eq(BuiltinEqParams::default()),
            BuiltinNodeSpec::Gate(BuiltinGateParams::default()),
            BuiltinNodeSpec::Compressor(BuiltinCompressorParams::default()),
            BuiltinNodeSpec::Ducker(BuiltinDuckerParams::default()),
            BuiltinNodeSpec::Limiter(BuiltinLimiterParams::default()),
        ];

        for spec in specs {
            // Even with invalid sample rates and extreme parameters/signals.
            let mut node = BuiltinDspNode::from_spec(f32::NAN, &spec);
            let mut buf = extreme_buffer();
            node.process_block_with_controls(
                &mut buf,
                Some(f32::NAN),
                false,
                f32::INFINITY,
                f32::NAN,
            );
            assert_all_finite_bounded(&buf, 1.0, node.type_id());

            let mut buf2 = extreme_buffer();
            node.process_block_with_controls(&mut buf2, Some(f32::INFINITY), true, 4.0, 0.5);
            assert_all_finite_bounded(&buf2, 1.0, node.type_id());

            let mut empty: [f32; 0] = [];
            node.process_block_with_controls(&mut empty, Some(0.5), false, 1.0, 1.0);
        }
    }
}
