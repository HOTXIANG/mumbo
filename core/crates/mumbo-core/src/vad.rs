//! Deterministic dual-threshold Voice Activity Detection (VAD) hysteresis gate
//! ported from `clients/apple/Sources/MumboCore/AudioTransmitController.swift`.

use serde::{Deserialize, Deserializer, Serialize};

/// Normalized configuration for dual-threshold VAD hysteresis.
#[derive(Debug, Clone, Copy, PartialEq, Serialize)]
pub struct VadConfig {
    pub lower_threshold: f32,
    pub upper_threshold: f32,
    pub hold_duration_ms: f64,
    pub min_attack_frames: u32,
}

impl Default for VadConfig {
    fn default() -> Self {
        Self {
            lower_threshold: Self::DEFAULT_LOWER_THRESHOLD,
            upper_threshold: Self::DEFAULT_UPPER_THRESHOLD,
            hold_duration_ms: Self::DEFAULT_HOLD_DURATION_MS,
            min_attack_frames: Self::DEFAULT_MIN_ATTACK_FRAMES,
        }
    }
}

impl VadConfig {
    pub const DEFAULT_LOWER_THRESHOLD: f32 = 0.08;
    pub const DEFAULT_UPPER_THRESHOLD: f32 = 0.25;
    pub const DEFAULT_HOLD_DURATION_MS: f64 = 350.0;
    pub const DEFAULT_MIN_ATTACK_FRAMES: u32 = 2;

    /// Creates a clamped, invariant-preserving VAD configuration:
    /// - Thresholds are clamped to `[0.0, 1.0]` (`NaN`/`-Inf` -> `0.0`, `+Inf` -> `1.0`),
    ///   and `upper_threshold >= lower_threshold`.
    /// - `hold_duration_ms` must be finite and positive; otherwise clamps to `0.0`.
    /// - `min_attack_frames` clamps to at least `1`.
    pub fn new(
        lower_threshold: f32,
        upper_threshold: f32,
        hold_duration_ms: f64,
        min_attack_frames: u32,
    ) -> Self {
        let clamped_lower = clamp_threshold(lower_threshold);
        let clamped_upper = clamp_threshold(upper_threshold).max(clamped_lower);
        let clamped_hold = if hold_duration_ms.is_finite() && hold_duration_ms > 0.0 {
            hold_duration_ms
        } else {
            0.0
        };
        let clamped_attack = min_attack_frames.max(1);

        Self {
            lower_threshold: clamped_lower,
            upper_threshold: clamped_upper,
            hold_duration_ms: clamped_hold,
            min_attack_frames: clamped_attack,
        }
    }

    /// Returns a sanitized copy of `self`, protecting against struct-literal construction.
    pub fn sanitized(&self) -> Self {
        Self::new(
            self.lower_threshold,
            self.upper_threshold,
            self.hold_duration_ms,
            self.min_attack_frames,
        )
    }
}

impl<'de> Deserialize<'de> for VadConfig {
    fn deserialize<D>(deserializer: D) -> Result<Self, D::Error>
    where
        D: Deserializer<'de>,
    {
        #[derive(Deserialize)]
        struct RawVadConfig {
            #[serde(default = "default_lower")]
            lower_threshold: f32,
            #[serde(default = "default_upper")]
            upper_threshold: f32,
            #[serde(default = "default_hold")]
            hold_duration_ms: f64,
            #[serde(default = "default_attack")]
            min_attack_frames: u32,
        }
        fn default_lower() -> f32 {
            VadConfig::DEFAULT_LOWER_THRESHOLD
        }
        fn default_upper() -> f32 {
            VadConfig::DEFAULT_UPPER_THRESHOLD
        }
        fn default_hold() -> f64 {
            VadConfig::DEFAULT_HOLD_DURATION_MS
        }
        fn default_attack() -> u32 {
            VadConfig::DEFAULT_MIN_ATTACK_FRAMES
        }

        let raw = RawVadConfig::deserialize(deserializer)?;
        Ok(VadConfig::new(
            raw.lower_threshold,
            raw.upper_threshold,
            raw.hold_duration_ms,
            raw.min_attack_frames,
        ))
    }
}

fn clamp_threshold(value: f32) -> f32 {
    if !value.is_finite() {
        return if value == f32::INFINITY { 1.0 } else { 0.0 };
    }
    value.clamp(0.0, 1.0)
}

fn sanitize_sample_level(value: f32) -> f32 {
    if !value.is_finite() {
        return 0.0;
    }
    value.clamp(0.0, 1.0)
}

/// Current state of [`VadGate`].
#[derive(Debug, Clone, Copy, PartialEq)]
pub enum VadGateState {
    Silent,
    Attacking { consecutive_frames: u32 },
    Speaking,
    Hold { elapsed_ms: f64 },
}

/// Deterministic dual-threshold VAD hysteresis state machine with explicit
/// `delta_ms` advancement (no system clock dependency).
#[derive(Debug, Clone, PartialEq)]
pub struct VadGate {
    configuration: VadConfig,
    state: VadGateState,
}

impl Default for VadGate {
    fn default() -> Self {
        Self::new(VadConfig::default())
    }
}

impl VadGate {
    /// Creates a new gate starting in [`VadGateState::Silent`].
    pub fn new(configuration: VadConfig) -> Self {
        Self {
            configuration: configuration.sanitized(),
            state: VadGateState::Silent,
        }
    }

    pub fn configuration(&self) -> VadConfig {
        self.configuration
    }

    pub fn state(&self) -> VadGateState {
        self.state
    }

    /// Returns `true` when the gate is open (transmitting audio).
    pub fn is_open(&self) -> bool {
        matches!(
            self.state,
            VadGateState::Speaking | VadGateState::Hold { .. }
        )
    }

    /// Updates the gate configuration while preserving valid state invariants.
    pub fn update_configuration(&mut self, configuration: VadConfig) {
        self.configuration = configuration.sanitized();
        if let VadGateState::Hold { elapsed_ms } = self.state {
            if elapsed_ms >= self.configuration.hold_duration_ms {
                self.state = VadGateState::Silent;
            }
        }
    }

    /// Resets the gate back to [`VadGateState::Silent`].
    pub fn reset(&mut self) {
        self.state = VadGateState::Silent;
    }

    /// Advances the gate by one audio level sample and explicit elapsed duration
    /// in milliseconds.
    ///
    /// Non-finite (`NaN`, `±Infinity`) audio levels are sanitized fail-safe to `0.0`.
    /// Negative or non-finite `delta_ms` values are sanitized to `0.0`.
    ///
    /// Returns `true` if audio should be transmitted for this frame.
    pub fn update(&mut self, level: f32, delta_ms: f64) -> bool {
        let sanitized_level = sanitize_sample_level(level);
        let sanitized_delta = if delta_ms.is_finite() && delta_ms > 0.0 {
            delta_ms
        } else {
            0.0
        };

        match self.state {
            VadGateState::Silent => {
                if sanitized_level >= self.configuration.upper_threshold {
                    if self.configuration.min_attack_frames <= 1 {
                        self.state = VadGateState::Speaking;
                        return true;
                    }
                    self.state = VadGateState::Attacking {
                        consecutive_frames: 1,
                    };
                }
                false
            }
            VadGateState::Attacking { consecutive_frames } => {
                if sanitized_level >= self.configuration.upper_threshold {
                    let next_frames = consecutive_frames.saturating_add(1);
                    if next_frames >= self.configuration.min_attack_frames {
                        self.state = VadGateState::Speaking;
                        return true;
                    }
                    self.state = VadGateState::Attacking {
                        consecutive_frames: next_frames,
                    };
                } else {
                    self.state = VadGateState::Silent;
                }
                false
            }
            VadGateState::Speaking => {
                if sanitized_level > self.configuration.lower_threshold {
                    return true;
                }
                if self.configuration.hold_duration_ms <= 0.0
                    || sanitized_delta >= self.configuration.hold_duration_ms
                {
                    self.state = VadGateState::Silent;
                    return false;
                }
                self.state = VadGateState::Hold {
                    elapsed_ms: sanitized_delta,
                };
                true
            }
            VadGateState::Hold { elapsed_ms } => {
                if sanitized_level > self.configuration.lower_threshold {
                    self.state = VadGateState::Speaking;
                    return true;
                }
                let next_elapsed = elapsed_ms + sanitized_delta;
                if !next_elapsed.is_finite() || next_elapsed >= self.configuration.hold_duration_ms
                {
                    self.state = VadGateState::Silent;
                    return false;
                }
                self.state = VadGateState::Hold {
                    elapsed_ms: next_elapsed,
                };
                true
            }
        }
    }
}

/// Computes normalized RMS energy in `[0.0, 1.0]` for a slice of PCM16 samples
/// without allocating on the heap.
pub fn compute_rms_level_i16(samples: &[i16]) -> f32 {
    if samples.is_empty() {
        return 0.0;
    }
    let scale = 1.0_f64 / 32_768.0_f64;
    let sum_sq: f64 = samples
        .iter()
        .map(|&s| {
            let norm = f64::from(s) * scale;
            norm * norm
        })
        .sum();
    let rms = (sum_sq / samples.len() as f64).sqrt();
    if !rms.is_finite() {
        return 0.0;
    }
    (rms as f32).clamp(0.0, 1.0)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn vad_config_clamps_out_of_range_and_non_finite_values() {
        let inverted = VadConfig::new(0.7, 0.3, -200.0, 0);
        assert_eq!(inverted.lower_threshold, 0.7);
        assert_eq!(inverted.upper_threshold, 0.7);
        assert_eq!(inverted.hold_duration_ms, 0.0);
        assert_eq!(inverted.min_attack_frames, 1);

        let extreme = VadConfig::new(-0.5, 2.5, f64::INFINITY, 0);
        assert_eq!(extreme.lower_threshold, 0.0);
        assert_eq!(extreme.upper_threshold, 1.0);
        assert_eq!(extreme.hold_duration_ms, 0.0);
        assert_eq!(extreme.min_attack_frames, 1);

        let non_finite = VadConfig::new(f32::NAN, f32::NEG_INFINITY, f64::NAN, 3);
        assert_eq!(non_finite.lower_threshold, 0.0);
        assert_eq!(non_finite.upper_threshold, 0.0);
        assert_eq!(non_finite.hold_duration_ms, 0.0);
        assert_eq!(non_finite.min_attack_frames, 3);

        let decoded: VadConfig = serde_json::from_str(
            r#"{
                "lower_threshold": 0.9,
                "upper_threshold": 0.4,
                "hold_duration_ms": -10.0,
                "min_attack_frames": 0
            }"#,
        )
        .expect("deserialize VadConfig");
        assert_eq!(decoded.lower_threshold, 0.9);
        assert_eq!(decoded.upper_threshold, 0.9);
        assert_eq!(decoded.hold_duration_ms, 0.0);
        assert_eq!(decoded.min_attack_frames, 1);
    }

    #[test]
    fn vad_gate_hysteresis_silent_attacking_speaking_hold_silent() {
        let mut gate = VadGate::new(VadConfig::new(0.10, 0.30, 200.0, 3));
        assert_eq!(gate.state(), VadGateState::Silent);
        assert!(!gate.is_open());

        // Between lower and upper while Silent remains Silent.
        assert!(!gate.update(0.20, 50.0));
        assert_eq!(gate.state(), VadGateState::Silent);

        // Two frames >= upper are not enough (min_attack_frames == 3).
        assert!(!gate.update(0.30, 50.0));
        assert_eq!(
            gate.state(),
            VadGateState::Attacking {
                consecutive_frames: 1
            }
        );
        assert!(!gate.update(0.40, 50.0));
        assert_eq!(
            gate.state(),
            VadGateState::Attacking {
                consecutive_frames: 2
            }
        );

        // Dropping below upper resets attack counter to Silent.
        assert!(!gate.update(0.25, 50.0));
        assert_eq!(gate.state(), VadGateState::Silent);

        // Three consecutive frames >= upper open the gate into Speaking.
        assert!(!gate.update(0.30, 50.0));
        assert!(!gate.update(0.31, 50.0));
        assert!(gate.update(0.35, 50.0));
        assert_eq!(gate.state(), VadGateState::Speaking);
        assert!(gate.is_open());

        // Stays Speaking while strictly above lower threshold.
        assert!(gate.update(0.15, 50.0));
        assert_eq!(gate.state(), VadGateState::Speaking);

        // Drops to/below lower -> enters Hold and remains open.
        assert!(gate.update(0.10, 50.0));
        assert_eq!(gate.state(), VadGateState::Hold { elapsed_ms: 50.0 });
        assert!(gate.update(0.02, 100.0));
        assert_eq!(gate.state(), VadGateState::Hold { elapsed_ms: 150.0 });

        // Rising above lower during Hold returns to Speaking.
        assert!(gate.update(0.12, 50.0));
        assert_eq!(gate.state(), VadGateState::Speaking);

        // Exhausting Hold returns to Silent and closes gate.
        assert!(gate.update(0.0, 100.0));
        assert_eq!(gate.state(), VadGateState::Hold { elapsed_ms: 100.0 });
        assert!(!gate.update(0.0, 100.0));
        assert_eq!(gate.state(), VadGateState::Silent);
        assert!(!gate.is_open());
    }

    #[test]
    fn vad_gate_sanitizes_non_finite_levels_and_negative_deltas() {
        let mut gate = VadGate::new(VadConfig::new(0.10, 0.25, 200.0, 1));

        assert!(!gate.update(f32::NAN, 50.0));
        assert!(!gate.update(f32::INFINITY, 50.0));
        assert!(!gate.update(f32::NEG_INFINITY, 50.0));
        assert!(!gate.update(-0.9, -100.0));
        assert_eq!(gate.state(), VadGateState::Silent);

        assert!(gate.update(0.5, 20.0));
        assert_eq!(gate.state(), VadGateState::Speaking);

        // NaN level enters Hold with sanitized 0.0 delta.
        assert!(gate.update(f32::NAN, -50.0));
        assert_eq!(gate.state(), VadGateState::Hold { elapsed_ms: 0.0 });
        assert!(gate.update(f32::INFINITY, f64::NAN));
        assert_eq!(gate.state(), VadGateState::Hold { elapsed_ms: 0.0 });
        assert!(gate.update(f32::NEG_INFINITY, f64::INFINITY));
        assert_eq!(gate.state(), VadGateState::Hold { elapsed_ms: 0.0 });

        // Shrinking hold duration to 0 closes immediately from Hold.
        gate.update_configuration(VadConfig::new(0.10, 0.25, 0.0, 1));
        assert_eq!(gate.state(), VadGateState::Silent);
        assert!(!gate.is_open());

        // Reset from Speaking returns to Silent.
        assert!(gate.update(0.9, 10.0));
        assert_eq!(gate.state(), VadGateState::Speaking);
        gate.reset();
        assert_eq!(gate.state(), VadGateState::Silent);
    }

    #[test]
    fn compute_rms_level_matches_expected_bounds() {
        assert_eq!(compute_rms_level_i16(&[]), 0.0);
        assert_eq!(compute_rms_level_i16(&[0; 160]), 0.0);
        let half = compute_rms_level_i16(&[16_384; 160]);
        assert!((half - 0.5).abs() < 1e-4, "expected ~0.5, got {half}");
        let peak = compute_rms_level_i16(&[i16::MIN; 160]);
        assert!((peak - 1.0).abs() < 1e-4, "expected ~1.0, got {peak}");
    }
}
