//! Lock-free 48 kHz / 480-sample (10 ms) capture DSP pipeline, `RTF > 0.5`
//! consecutive-frame cascade watchdog, and Hi-Res / `MusicHiFi` auto-bypass.
//!
//! Architecture contract (ADR 0006, Issue #430):
//! - Real-time audio callback entrypoints ([`CaptureAudioHandle`]) are strictly
//!   lock-free and allocation-free, communicating with the DSP worker exclusively
//!   via [`LockFreeSpscRingBuffer`] and atomic control/telemetry registers.
//! - Upstream linear adaptive AEC (WebRTC AEC3 / Apple VoiceProcessingIO /
//!   Android AEC) is preserved and tracked via `linear_aec_active`.
//! - When `audio_profile == AudioProfile::MusicHiFi` or `hi_res_requested == true`,
//!   all neural/BVC/AGC stages automatically bypass with a smooth glitch-free ramp
//!   while preserving the user's configured voice enhancement tier.
//! - [`RtfWatchdog`] measures per-frame DSP wall time relative to frame duration
//!   (`10 ms` at 48 kHz / 480 samples). Sustained `RTF > 0.5` across `N` consecutive
//!   frames (default `5` frames = `50 ms`) steps down one tier in the cascade:
//!   `VoiceIsolationProTse -> VoiceLockBvc -> StudioAi -> Fallback -> Off`.
//! - Voiceprint zero-upload privacy invariant: this module performs zero network
//!   I/O, zero disk persistence, and never logs audio or biometric data.

use std::fmt;
use std::sync::atomic::{AtomicBool, AtomicU32, AtomicU64, AtomicU8, Ordering};
use std::sync::Arc;
use std::thread::{self, JoinHandle};
use std::time::{Duration, Instant};

use serde::{Deserialize, Serialize};

use crate::lufs_agc::{LufsAgc, LufsAgcConfig};
use crate::{AudioProfile, LockFreeSpscRingBuffer, DEFAULT_AUDIO_SAMPLE_RATE_HZ};

/// Canonical capture pipeline sample rate (48 kHz, matching Opus & ADR 0006).
pub const CAPTURE_SAMPLE_RATE_HZ: u32 = DEFAULT_AUDIO_SAMPLE_RATE_HZ;
/// Canonical 10 ms hop size at 48 kHz (`480` mono samples).
pub const CAPTURE_FRAME_SAMPLES: usize = 480;
/// Canonical 10 ms frame duration in microseconds.
pub const CAPTURE_FRAME_DURATION_US: u64 = 10_000;
/// Default Real-Time Factor threshold triggering watchdog degradation (ADR 0006 §6).
pub const DEFAULT_RTF_THRESHOLD: f32 = 0.5;
/// Default consecutive frames exceeding `RTF > 0.5` before stepping down (50 ms).
pub const DEFAULT_RTF_CONSECUTIVE_FRAMES: u32 = 5;
/// Default Real-Time Factor ceiling required for optional headroom recovery.
pub const DEFAULT_RTF_RECOVERY_THRESHOLD: f32 = 0.35;
/// Default consecutive low-RTF frames required before optional auto-recovery (1 s).
pub const DEFAULT_RTF_RECOVERY_COOLDOWN_FRAMES: u32 = 100;
/// Default SPSC ring capacity in 10 ms frames (`8 * 480 = 3840`, rounded to 4096).
pub const DEFAULT_RING_CAPACITY_FRAMES: usize = 8;

const DENORMAL_THRESHOLD: f32 = 1.0e-20;
const WORKER_IDLE_SLEEP: Duration = Duration::from_millis(1);

/// Canonical 5-tier on-device voice enhancement ladder (ADR 0006 §3 & §6).
///
/// Cascade step-down order:
/// `VoiceIsolationProTse -> VoiceLockBvc -> StudioAi -> Fallback -> Off`.
#[repr(u8)]
#[derive(
    Debug, Clone, Copy, PartialEq, Eq, PartialOrd, Ord, Hash, Default, Serialize, Deserialize,
)]
#[serde(rename_all = "snake_case")]
pub enum VoiceEnhancementTier {
    /// Clean bypass / pass-through.
    Off = 0,
    /// Built-in lightweight fallback (`RNNoise` / WebRTC NS; ADR 0006 `standard`).
    #[default]
    #[serde(alias = "standard")]
    Fallback = 1,
    /// 48 kHz `DeepFilterNet3` neural NS (+ optional L1 near-field gate).
    StudioAi = 2,
    /// L2a local voiceprint speaker-locked gate (`CAM++` cosine gate).
    VoiceLockBvc = 3,
    /// L2b streaming conditional TSE + optional neural residual AES.
    VoiceIsolationProTse = 4,
}

impl VoiceEnhancementTier {
    /// Alias matching ADR 0006's client-facing `"standard"` label for the built-in
    /// `RNNoise` / WebRTC NS fallback tier.
    pub const STANDARD: Self = Self::Fallback;

    /// Converts a raw atomic `u8` tag into a tier (unknown tags fail safe to `Off`).
    pub fn from_u8(raw: u8) -> Self {
        match raw {
            0 => Self::Off,
            1 => Self::Fallback,
            2 => Self::StudioAi,
            3 => Self::VoiceLockBvc,
            4 => Self::VoiceIsolationProTse,
            _ => Self::Off,
        }
    }

    /// Parses a wire / config tier name (accepts both `"fallback"` and `"standard"`).
    pub fn parse(raw: &str) -> Option<Self> {
        match raw.trim() {
            "off" => Some(Self::Off),
            "fallback" | "standard" => Some(Self::Fallback),
            "studio_ai" => Some(Self::StudioAi),
            "voice_lock_bvc" => Some(Self::VoiceLockBvc),
            "voice_isolation_pro_tse" => Some(Self::VoiceIsolationProTse),
            _ => None,
        }
    }

    /// Returns the canonical ADR 0006 wire identifier.
    pub fn as_str(self) -> &'static str {
        match self {
            Self::Off => "off",
            Self::Fallback => "standard",
            Self::StudioAi => "studio_ai",
            Self::VoiceLockBvc => "voice_lock_bvc",
            Self::VoiceIsolationProTse => "voice_isolation_pro_tse",
        }
    }

    /// Returns the next lower tier in the graceful degradation cascade, or `None`
    /// if already at [`Self::Off`].
    pub fn step_down(self) -> Option<Self> {
        match self {
            Self::VoiceIsolationProTse => Some(Self::VoiceLockBvc),
            Self::VoiceLockBvc => Some(Self::StudioAi),
            Self::StudioAi => Some(Self::Fallback),
            Self::Fallback => Some(Self::Off),
            Self::Off => None,
        }
    }

    /// Returns the next higher tier in the ladder, or `None` if already at
    /// [`Self::VoiceIsolationProTse`].
    pub fn step_up(self) -> Option<Self> {
        match self {
            Self::Off => Some(Self::Fallback),
            Self::Fallback => Some(Self::StudioAi),
            Self::StudioAi => Some(Self::VoiceLockBvc),
            Self::VoiceLockBvc => Some(Self::VoiceIsolationProTse),
            Self::VoiceIsolationProTse => None,
        }
    }

    /// ADR 0006 OSS self-hosted invariant: all tiers run strictly on-device.
    pub const fn is_cloud_only(self) -> bool {
        false
    }

    /// Returns `true` for tiers that run neural noise suppression (where WebRTC
    /// built-in NS should be disabled to avoid double-suppression artifacts).
    pub const fn uses_neural_ns(self) -> bool {
        matches!(
            self,
            Self::StudioAi | Self::VoiceLockBvc | Self::VoiceIsolationProTse
        )
    }
}

/// Reason why the capture DSP pipeline is currently bypassed.
#[repr(u8)]
#[derive(Debug, Clone, Copy, PartialEq, Eq, Default, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum BypassReason {
    /// Pipeline is active (not bypassed).
    #[default]
    None = 0,
    /// Channel profile is [`AudioProfile::MusicHiFi`].
    MusicHiFi = 1,
    /// User requested Hi-Res audio mode.
    HiResMode = 2,
    /// Active enhancement tier is [`VoiceEnhancementTier::Off`].
    TierOff = 3,
}

impl BypassReason {
    pub fn from_u8(raw: u8) -> Self {
        match raw {
            0 => Self::None,
            1 => Self::MusicHiFi,
            2 => Self::HiResMode,
            3 => Self::TierOff,
            _ => Self::None,
        }
    }
}

/// Effective runtime state of the capture DSP pipeline.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum EffectivePipelineMode {
    Active(VoiceEnhancementTier),
    Bypassed(BypassReason),
}

fn audio_profile_to_u8(profile: AudioProfile) -> u8 {
    match profile {
        AudioProfile::Voice => 0,
        AudioProfile::LowBandwidth => 1,
        AudioProfile::MusicHiFi => 2,
    }
}

fn audio_profile_from_u8(raw: u8) -> AudioProfile {
    match raw {
        1 => AudioProfile::LowBandwidth,
        2 => AudioProfile::MusicHiFi,
        _ => AudioProfile::Voice,
    }
}

/// Resolves the effective pipeline mode from the current profile, Hi-Res flag,
/// and active tier without mutating the user's persisted tier preference.
pub fn resolve_effective_mode(
    audio_profile: AudioProfile,
    hi_res_requested: bool,
    active_tier: VoiceEnhancementTier,
) -> EffectivePipelineMode {
    if audio_profile == AudioProfile::MusicHiFi {
        EffectivePipelineMode::Bypassed(BypassReason::MusicHiFi)
    } else if hi_res_requested {
        EffectivePipelineMode::Bypassed(BypassReason::HiResMode)
    } else if active_tier == VoiceEnhancementTier::Off {
        EffectivePipelineMode::Bypassed(BypassReason::TierOff)
    } else {
        EffectivePipelineMode::Active(active_tier)
    }
}

/// Configuration for [`RtfWatchdog`].
#[derive(Debug, Clone, Copy, PartialEq, Serialize, Deserialize)]
pub struct RtfWatchdogConfig {
    /// Expected duration of one audio hop in microseconds (default `10_000` us).
    pub frame_duration_us: u64,
    /// Real-Time Factor threshold above which consecutive frames trigger step-down
    /// (default `0.5`).
    pub rtf_threshold: f32,
    /// Consecutive frames exceeding `rtf_threshold` before stepping down
    /// (default `5` frames = `50 ms`).
    pub consecutive_frames_to_degrade: u32,
    /// Real-Time Factor below which frames count toward recovery cooldown
    /// (default `0.35`).
    pub recovery_rtf_threshold: f32,
    /// Consecutive low-RTF frames required before optional auto-recovery
    /// (default `100` frames = `1.0 s`).
    pub recovery_cooldown_frames: u32,
    /// Exponential moving average smoothing factor for `rtf_ema` (default `0.2`).
    pub ema_alpha: f32,
    /// Whether to automatically re-promote after `recovery_cooldown_frames`
    /// below `recovery_rtf_threshold` (default `false`; explicit retry always works).
    pub auto_recover: bool,
}

impl Default for RtfWatchdogConfig {
    fn default() -> Self {
        Self {
            frame_duration_us: CAPTURE_FRAME_DURATION_US,
            rtf_threshold: DEFAULT_RTF_THRESHOLD,
            consecutive_frames_to_degrade: DEFAULT_RTF_CONSECUTIVE_FRAMES,
            recovery_rtf_threshold: DEFAULT_RTF_RECOVERY_THRESHOLD,
            recovery_cooldown_frames: DEFAULT_RTF_RECOVERY_COOLDOWN_FRAMES,
            ema_alpha: 0.2,
            auto_recover: false,
        }
    }
}

/// Result of feeding one frame's processing time into [`RtfWatchdog`].
#[derive(Debug, Clone, Copy, PartialEq)]
pub enum WatchdogDecision {
    Stable {
        tier: VoiceEnhancementTier,
        rtf: f32,
    },
    Degraded {
        from: VoiceEnhancementTier,
        to: VoiceEnhancementTier,
        rtf: f32,
    },
    Recovered {
        from: VoiceEnhancementTier,
        to: VoiceEnhancementTier,
        rtf: f32,
    },
}

/// Deterministic `RTF > 0.5` consecutive-frame watchdog managing graceful cascade
/// degradation across [`VoiceEnhancementTier`].
#[derive(Debug, Clone)]
pub struct RtfWatchdog {
    config: RtfWatchdogConfig,
    requested_tier: VoiceEnhancementTier,
    active_tier: VoiceEnhancementTier,
    consecutive_over_threshold: u32,
    consecutive_under_recovery: u32,
    rtf_ema: f32,
    last_rtf: f32,
    ema_initialized: bool,
    degrade_count: u64,
}

impl RtfWatchdog {
    pub fn new(requested_tier: VoiceEnhancementTier, config: RtfWatchdogConfig) -> Self {
        let sanitized = RtfWatchdogConfig {
            frame_duration_us: config.frame_duration_us.max(1),
            rtf_threshold: if config.rtf_threshold.is_finite() && config.rtf_threshold > 0.0 {
                config.rtf_threshold
            } else {
                DEFAULT_RTF_THRESHOLD
            },
            consecutive_frames_to_degrade: config.consecutive_frames_to_degrade.max(1),
            recovery_rtf_threshold: if config.recovery_rtf_threshold.is_finite()
                && config.recovery_rtf_threshold > 0.0
            {
                config.recovery_rtf_threshold.min(config.rtf_threshold)
            } else {
                DEFAULT_RTF_RECOVERY_THRESHOLD
            },
            recovery_cooldown_frames: config.recovery_cooldown_frames.max(1),
            ema_alpha: if config.ema_alpha.is_finite() {
                config.ema_alpha.clamp(0.01, 1.0)
            } else {
                0.2
            },
            auto_recover: config.auto_recover,
        };

        Self {
            config: sanitized,
            requested_tier,
            active_tier: requested_tier,
            consecutive_over_threshold: 0,
            consecutive_under_recovery: 0,
            rtf_ema: 0.0,
            last_rtf: 0.0,
            ema_initialized: false,
            degrade_count: 0,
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

    pub fn rtf_ema(&self) -> f32 {
        self.rtf_ema
    }

    pub fn last_rtf(&self) -> f32 {
        self.last_rtf
    }

    pub fn degrade_count(&self) -> u64 {
        self.degrade_count
    }

    /// Updates the user's requested tier and immediately adopts it as active.
    pub fn set_requested_tier(&mut self, tier: VoiceEnhancementTier) {
        self.requested_tier = tier;
        self.active_tier = tier;
        self.consecutive_over_threshold = 0;
        self.consecutive_under_recovery = 0;
    }

    /// Explicitly retries the user's requested tier after a prior degradation.
    pub fn retry_requested_tier(&mut self) {
        self.active_tier = self.requested_tier;
        self.consecutive_over_threshold = 0;
        self.consecutive_under_recovery = 0;
    }

    /// Forces an immediate single-step downgrade (e.g., on stage runtime error).
    pub fn force_degrade(&mut self) -> Option<(VoiceEnhancementTier, VoiceEnhancementTier)> {
        self.consecutive_over_threshold = 0;
        self.consecutive_under_recovery = 0;
        let from = self.active_tier;
        if let Some(to) = from.step_down() {
            self.active_tier = to;
            self.degrade_count += 1;
            Some((from, to))
        } else {
            None
        }
    }

    /// Records the measured processing duration for one frame.
    pub fn observe_frame_duration(&mut self, processing_duration: Duration) -> WatchdogDecision {
        let frame_secs = self.config.frame_duration_us as f64 / 1_000_000.0;
        let rtf = (processing_duration.as_secs_f64() / frame_secs) as f32;
        self.observe_rtf(rtf)
    }

    /// Records a pre-computed Real-Time Factor for one frame (useful for deterministic
    /// offline tests without wall-clock sleeps).
    pub fn observe_rtf(&mut self, raw_rtf: f32) -> WatchdogDecision {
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
            self.rtf_ema = self.rtf_ema + self.config.ema_alpha * (rtf - self.rtf_ema);
        }

        if rtf > self.config.rtf_threshold {
            self.consecutive_over_threshold = self.consecutive_over_threshold.saturating_add(1);
            self.consecutive_under_recovery = 0;

            if self.consecutive_over_threshold >= self.config.consecutive_frames_to_degrade {
                self.consecutive_over_threshold = 0;
                let from = self.active_tier;
                if let Some(to) = from.step_down() {
                    self.active_tier = to;
                    self.degrade_count += 1;
                    return WatchdogDecision::Degraded { from, to, rtf };
                }
            }
        } else {
            self.consecutive_over_threshold = 0;
            if self.active_tier < self.requested_tier && rtf < self.config.recovery_rtf_threshold {
                self.consecutive_under_recovery = self.consecutive_under_recovery.saturating_add(1);
                if self.config.auto_recover
                    && self.consecutive_under_recovery >= self.config.recovery_cooldown_frames
                {
                    self.consecutive_under_recovery = 0;
                    let from = self.active_tier;
                    if let Some(to) = from.step_up() {
                        let clamped_to = to.min(self.requested_tier);
                        self.active_tier = clamped_to;
                        return WatchdogDecision::Recovered {
                            from,
                            to: clamped_to,
                            rtf,
                        };
                    }
                }
            } else {
                self.consecutive_under_recovery = 0;
            }
        }

        WatchdogDecision::Stable {
            tier: self.active_tier,
            rtf,
        }
    }
}

/// Output metadata emitted by a [`CaptureDspStage`] for each processed frame.
#[derive(Debug, Clone, Copy, PartialEq)]
pub struct CaptureStageOutput {
    /// Target-speech probability `p_target` in `[0.0, 1.0]` driving Post-VAD LUFS AGC.
    pub p_target: f32,
}

impl Default for CaptureStageOutput {
    fn default() -> Self {
        Self { p_target: 1.0 }
    }
}

/// Error returned by a [`CaptureDspStage`] (triggers graceful tier fallback).
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct CaptureStageError {
    pub message: String,
}

impl CaptureStageError {
    pub fn new(message: impl Into<String>) -> Self {
        Self {
            message: message.into(),
        }
    }
}

impl fmt::Display for CaptureStageError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.write_str(&self.message)
    }
}

impl std::error::Error for CaptureStageError {}

/// Pluggable DSP stage executed on the off-callback capture worker thread.
///
/// Downstream neural 3A / BVC modules (`DeepFilterNet3`, `RNNoise`, `Silero VAD v5`,
/// L2a voiceprint cosine gate, L2b streaming TSE, neural residual AES) implement
/// this trait.
pub trait CaptureDspStage: Send {
    fn process_frame(
        &mut self,
        tier: VoiceEnhancementTier,
        frame: &mut [f32],
        far_end_ref: Option<&[f32]>,
        linear_aec_active: bool,
        p_target: f32,
    ) -> Result<CaptureStageOutput, CaptureStageError>;

    fn reset(&mut self) {}
}

/// Built-in zero-dependency passthrough stage used when no neural engine is attached.
#[derive(Debug, Clone, Copy, Default)]
pub struct PassthroughCaptureStage;

impl CaptureDspStage for PassthroughCaptureStage {
    fn process_frame(
        &mut self,
        _tier: VoiceEnhancementTier,
        _frame: &mut [f32],
        _far_end_ref: Option<&[f32]>,
        _linear_aec_active: bool,
        p_target: f32,
    ) -> Result<CaptureStageOutput, CaptureStageError> {
        Ok(CaptureStageOutput { p_target })
    }
}

/// Configuration for [`CaptureDspProcessor`] and [`CapturePipelineWorker`].
#[derive(Debug, Clone, Copy, PartialEq, Serialize, Deserialize)]
pub struct CapturePipelineConfig {
    pub sample_rate_hz: u32,
    pub frame_samples: usize,
    pub ring_capacity_frames: usize,
    pub requested_tier: VoiceEnhancementTier,
    pub audio_profile: AudioProfile,
    /// Explicit Hi-Res flag decoupled from `VoiceMediaOptions` (Issue #430).
    pub hi_res_requested: bool,
    /// Tracks whether upstream linear adaptive AEC (WebRTC AEC3 / VP-IO / Android AEC)
    /// ran prior to this capture DSP pipeline.
    pub linear_aec_active: bool,
    /// Enables the Post-VAD LUFS/RMS AGC + True-Peak Limiter stage.
    pub post_vad_agc_enabled: bool,
    pub watchdog: RtfWatchdogConfig,
    pub agc: LufsAgcConfig,
}

impl Default for CapturePipelineConfig {
    fn default() -> Self {
        Self {
            sample_rate_hz: CAPTURE_SAMPLE_RATE_HZ,
            frame_samples: CAPTURE_FRAME_SAMPLES,
            ring_capacity_frames: DEFAULT_RING_CAPACITY_FRAMES,
            requested_tier: VoiceEnhancementTier::Fallback,
            audio_profile: AudioProfile::Voice,
            hi_res_requested: false,
            linear_aec_active: true,
            post_vad_agc_enabled: true,
            watchdog: RtfWatchdogConfig::default(),
            agc: LufsAgcConfig::default(),
        }
    }
}

/// Lock-free atomic telemetry snapshot safe to read from UI, diagnostics, or MCP
/// without ever blocking the audio callback or DSP worker.
#[derive(Debug, Clone, Copy, PartialEq, Serialize, Deserialize)]
pub struct CaptureTelemetrySnapshot {
    pub rtf_ema: f32,
    pub last_rtf: f32,
    pub degrade_count: u64,
    pub active_tier: VoiceEnhancementTier,
    pub requested_tier: VoiceEnhancementTier,
    pub bypass_reason: BypassReason,
    pub linear_aec_active: bool,
    pub overrun_count: u64,
    pub underrun_count: u64,
    pub frames_processed: u64,
    pub stage_error_count: u64,
    pub last_p_target: f32,
    pub last_agc_gain_db: f32,
}

impl CaptureTelemetrySnapshot {
    pub fn effective_mode(&self) -> EffectivePipelineMode {
        if self.bypass_reason != BypassReason::None {
            EffectivePipelineMode::Bypassed(self.bypass_reason)
        } else {
            EffectivePipelineMode::Active(self.active_tier)
        }
    }
}

struct CaptureSharedState {
    frame_samples: usize,
    capture_ring: LockFreeSpscRingBuffer,
    far_end_ring: LockFreeSpscRingBuffer,
    output_ring: LockFreeSpscRingBuffer,

    // Lock-free control registers
    requested_tier: AtomicU8,
    audio_profile: AtomicU8,
    hi_res_requested: AtomicBool,
    linear_aec_active: AtomicBool,
    post_vad_agc_enabled: AtomicBool,
    retry_epoch: AtomicU64,
    shutdown: AtomicBool,

    // Lock-free telemetry registers
    rtf_ema_bits: AtomicU32,
    last_rtf_bits: AtomicU32,
    degrade_count: AtomicU64,
    active_tier: AtomicU8,
    bypass_reason: AtomicU8,
    overrun_count: AtomicU64,
    underrun_count: AtomicU64,
    frames_processed: AtomicU64,
    stage_error_count: AtomicU64,
    last_p_target_bits: AtomicU32,
    last_agc_gain_db_bits: AtomicU32,
}

impl CaptureSharedState {
    fn new(config: &CapturePipelineConfig) -> Self {
        let frame_samples = config.frame_samples.max(1);
        let ring_capacity = frame_samples.saturating_mul(config.ring_capacity_frames.max(2));
        let initial_mode = resolve_effective_mode(
            config.audio_profile,
            config.hi_res_requested,
            config.requested_tier,
        );
        let initial_bypass = match initial_mode {
            EffectivePipelineMode::Active(_) => BypassReason::None,
            EffectivePipelineMode::Bypassed(reason) => reason,
        };

        Self {
            frame_samples,
            capture_ring: LockFreeSpscRingBuffer::new(ring_capacity),
            far_end_ring: LockFreeSpscRingBuffer::new(ring_capacity),
            output_ring: LockFreeSpscRingBuffer::new(ring_capacity),
            requested_tier: AtomicU8::new(config.requested_tier as u8),
            audio_profile: AtomicU8::new(audio_profile_to_u8(config.audio_profile)),
            hi_res_requested: AtomicBool::new(config.hi_res_requested),
            linear_aec_active: AtomicBool::new(config.linear_aec_active),
            post_vad_agc_enabled: AtomicBool::new(config.post_vad_agc_enabled),
            retry_epoch: AtomicU64::new(0),
            shutdown: AtomicBool::new(false),
            rtf_ema_bits: AtomicU32::new(0.0_f32.to_bits()),
            last_rtf_bits: AtomicU32::new(0.0_f32.to_bits()),
            degrade_count: AtomicU64::new(0),
            active_tier: AtomicU8::new(config.requested_tier as u8),
            bypass_reason: AtomicU8::new(initial_bypass as u8),
            overrun_count: AtomicU64::new(0),
            underrun_count: AtomicU64::new(0),
            frames_processed: AtomicU64::new(0),
            stage_error_count: AtomicU64::new(0),
            last_p_target_bits: AtomicU32::new(1.0_f32.to_bits()),
            last_agc_gain_db_bits: AtomicU32::new(0.0_f32.to_bits()),
        }
    }

    fn telemetry(&self) -> CaptureTelemetrySnapshot {
        CaptureTelemetrySnapshot {
            rtf_ema: f32::from_bits(self.rtf_ema_bits.load(Ordering::Relaxed)),
            last_rtf: f32::from_bits(self.last_rtf_bits.load(Ordering::Relaxed)),
            degrade_count: self.degrade_count.load(Ordering::Relaxed),
            active_tier: VoiceEnhancementTier::from_u8(self.active_tier.load(Ordering::Acquire)),
            requested_tier: VoiceEnhancementTier::from_u8(
                self.requested_tier.load(Ordering::Acquire),
            ),
            bypass_reason: BypassReason::from_u8(self.bypass_reason.load(Ordering::Acquire)),
            linear_aec_active: self.linear_aec_active.load(Ordering::Relaxed),
            overrun_count: self.overrun_count.load(Ordering::Relaxed),
            underrun_count: self.underrun_count.load(Ordering::Relaxed),
            frames_processed: self.frames_processed.load(Ordering::Relaxed),
            stage_error_count: self.stage_error_count.load(Ordering::Relaxed),
            last_p_target: f32::from_bits(self.last_p_target_bits.load(Ordering::Relaxed)),
            last_agc_gain_db: f32::from_bits(self.last_agc_gain_db_bits.load(Ordering::Relaxed)),
        }
    }
}

#[inline]
pub fn f32_to_i16_clamped(sample: f32) -> i16 {
    if !sample.is_finite() || sample.abs() < DENORMAL_THRESHOLD {
        return 0;
    }
    let clamped = sample.clamp(-1.0, 1.0);
    (clamped * 32_767.0).round().clamp(-32_768.0, 32_767.0) as i16
}

#[inline]
pub fn i16_to_f32_normalized(sample: i16) -> f32 {
    let v = (sample as f32 / 32_767.0).clamp(-1.0, 1.0);
    if v.abs() < DENORMAL_THRESHOLD {
        0.0
    } else {
        v
    }
}

#[inline]
fn sanitize_f32(sample: f32) -> f32 {
    if !sample.is_finite() || sample.abs() < DENORMAL_THRESHOLD {
        0.0
    } else {
        sample.clamp(-1.0, 1.0)
    }
}

/// Real-time safe handle used by the OS audio callback and UI/control threads.
///
/// All push/pop and telemetry operations are strictly lock-free and perform
/// zero heap allocations.
#[derive(Clone)]
pub struct CaptureAudioHandle {
    shared: Arc<CaptureSharedState>,
}

impl CaptureAudioHandle {
    pub fn frame_samples(&self) -> usize {
        self.shared.frame_samples
    }

    pub fn ring_capacity_samples(&self) -> usize {
        self.shared.capture_ring.capacity()
    }

    /// Pushes raw 16-bit capture PCM into the lock-free SPSC ring buffer.
    /// Increments `overrun_count` if fewer than `samples.len()` fit.
    pub fn push_capture_i16(&self, samples: &[i16]) -> usize {
        let written = self.shared.capture_ring.push(samples);
        if written < samples.len() {
            self.shared.overrun_count.fetch_add(1, Ordering::Relaxed);
        }
        written
    }

    /// Pushes normalized `f32` capture PCM (`[-1.0, 1.0]`) into the lock-free
    /// SPSC ring buffer with zero heap allocations.
    pub fn push_capture_f32(&self, samples: &[f32]) -> usize {
        let mut total_written = 0usize;
        let mut stack_buf = [0_i16; CAPTURE_FRAME_SAMPLES];
        let mut had_overrun = false;

        for chunk in samples.chunks(CAPTURE_FRAME_SAMPLES) {
            for (dst, &src) in stack_buf.iter_mut().zip(chunk.iter()) {
                *dst = f32_to_i16_clamped(src);
            }
            let written = self.shared.capture_ring.push(&stack_buf[..chunk.len()]);
            total_written += written;
            if written < chunk.len() {
                had_overrun = true;
                break;
            }
        }

        if had_overrun {
            self.shared.overrun_count.fetch_add(1, Ordering::Relaxed);
        }
        total_written
    }

    /// Pushes far-end playout reference PCM (`i16`) for optional neural residual AES.
    pub fn push_far_end_i16(&self, samples: &[i16]) -> usize {
        self.shared.far_end_ring.push(samples)
    }

    /// Pushes far-end playout reference PCM (`f32`) with zero heap allocations.
    pub fn push_far_end_f32(&self, samples: &[f32]) -> usize {
        let mut total_written = 0usize;
        let mut stack_buf = [0_i16; CAPTURE_FRAME_SAMPLES];
        for chunk in samples.chunks(CAPTURE_FRAME_SAMPLES) {
            for (dst, &src) in stack_buf.iter_mut().zip(chunk.iter()) {
                *dst = f32_to_i16_clamped(src);
            }
            let written = self.shared.far_end_ring.push(&stack_buf[..chunk.len()]);
            total_written += written;
            if written < chunk.len() {
                break;
            }
        }
        total_written
    }

    /// Pops processed 16-bit PCM into `output`. Remaining slots are zero-filled on
    /// underrun and `underrun_count` is incremented atomically.
    pub fn pop_processed_i16(&self, output: &mut [i16]) -> usize {
        let read = self.shared.output_ring.pop_scaled(output, 1.0, false);
        if read < output.len() {
            self.shared.underrun_count.fetch_add(1, Ordering::Relaxed);
        }
        read
    }

    /// Pops processed normalized `f32` PCM into `output` with zero heap allocations.
    /// Remaining slots are zero-filled on underrun and `underrun_count` is incremented.
    pub fn pop_processed_f32(&self, output: &mut [f32]) -> usize {
        let mut total_read = 0usize;
        let mut stack_buf = [0_i16; CAPTURE_FRAME_SAMPLES];
        let mut had_underrun = false;

        for chunk in output.chunks_mut(CAPTURE_FRAME_SAMPLES) {
            let n = chunk.len();
            let read = self
                .shared
                .output_ring
                .pop_scaled(&mut stack_buf[..n], 1.0, false);
            for (dst, &src) in chunk.iter_mut().zip(stack_buf[..n].iter()) {
                *dst = i16_to_f32_normalized(src);
            }
            total_read += read;
            if read < n {
                had_underrun = true;
            }
        }

        if had_underrun {
            self.shared.underrun_count.fetch_add(1, Ordering::Relaxed);
        }
        total_read
    }

    /// Reads an atomic telemetry snapshot without locking.
    pub fn telemetry(&self) -> CaptureTelemetrySnapshot {
        self.shared.telemetry()
    }

    pub fn set_requested_tier(&self, tier: VoiceEnhancementTier) {
        self.shared
            .requested_tier
            .store(tier as u8, Ordering::Release);
    }

    pub fn set_audio_profile(&self, profile: AudioProfile) {
        self.shared
            .audio_profile
            .store(audio_profile_to_u8(profile), Ordering::Release);
    }

    pub fn set_hi_res_requested(&self, enabled: bool) {
        self.shared
            .hi_res_requested
            .store(enabled, Ordering::Release);
    }

    pub fn set_linear_aec_active(&self, active: bool) {
        self.shared
            .linear_aec_active
            .store(active, Ordering::Release);
    }

    pub fn set_post_vad_agc_enabled(&self, enabled: bool) {
        self.shared
            .post_vad_agc_enabled
            .store(enabled, Ordering::Release);
    }

    /// Requests the worker to retry the user's configured tier after a degradation.
    pub fn retry_requested_tier(&self) {
        self.shared.retry_epoch.fetch_add(1, Ordering::Release);
    }

    /// Requests a lock-free logical reset of all capture/output SPSC rings.
    pub fn request_reset(&self) {
        self.shared.capture_ring.request_reset();
        self.shared.far_end_ring.request_reset();
        self.shared.output_ring.request_reset();
    }
}

/// Off-callback capture DSP processor executing fixed-size frames with zero
/// per-frame heap allocations.
///
/// Can be driven synchronously in deterministic offline tests via
/// [`Self::process_next_frame`] / [`Self::process_next_frame_with_duration`], or
/// hosted on a dedicated background thread via [`CapturePipelineWorker`].
pub struct CaptureDspProcessor<S: CaptureDspStage> {
    shared: Arc<CaptureSharedState>,
    frame_samples: usize,
    stage: S,
    agc: LufsAgc,
    watchdog: RtfWatchdog,
    last_requested_tier: VoiceEnhancementTier,
    last_retry_epoch: u64,
    last_bypassed: Option<bool>,
    // Pre-allocated scratch buffers (zero allocations during frame processing).
    pending_capture: Vec<i16>,
    pending_capture_len: usize,
    pending_far_end: Vec<i16>,
    work_f32: Vec<f32>,
    dry_f32: Vec<f32>,
    far_end_f32: Vec<f32>,
    out_i16: Vec<i16>,
}

impl<S: CaptureDspStage> CaptureDspProcessor<S> {
    /// Creates a new processor and its paired lock-free [`CaptureAudioHandle`].
    pub fn new(config: CapturePipelineConfig, stage: S) -> (CaptureAudioHandle, Self) {
        let frame_samples = config.frame_samples.max(1);
        let shared = Arc::new(CaptureSharedState::new(&config));
        let handle = CaptureAudioHandle {
            shared: Arc::clone(&shared),
        };

        let mut agc_cfg = config.agc;
        agc_cfg.sample_rate_hz = if config.sample_rate_hz == 0 {
            CAPTURE_SAMPLE_RATE_HZ
        } else {
            config.sample_rate_hz
        };

        let mut wd_cfg = config.watchdog;
        if wd_cfg.frame_duration_us == 0 {
            wd_cfg.frame_duration_us =
                ((frame_samples as u64) * 1_000_000) / (agc_cfg.sample_rate_hz as u64).max(1);
        }

        let processor = Self {
            shared,
            frame_samples,
            stage,
            agc: LufsAgc::new(agc_cfg),
            watchdog: RtfWatchdog::new(config.requested_tier, wd_cfg),
            last_requested_tier: config.requested_tier,
            last_retry_epoch: 0,
            last_bypassed: None,
            pending_capture: vec![0; frame_samples],
            pending_capture_len: 0,
            pending_far_end: vec![0; frame_samples],
            work_f32: vec![0.0; frame_samples],
            dry_f32: vec![0.0; frame_samples],
            far_end_f32: vec![0.0; frame_samples],
            out_i16: vec![0; frame_samples],
        };

        (handle, processor)
    }

    pub fn stage(&self) -> &S {
        &self.stage
    }

    pub fn stage_mut(&mut self) -> &mut S {
        &mut self.stage
    }

    pub fn watchdog(&self) -> &RtfWatchdog {
        &self.watchdog
    }

    pub fn agc(&self) -> &LufsAgc {
        &self.agc
    }

    /// Processes the next available `frame_samples` capture frame using real
    /// wall-clock timing for [`RtfWatchdog`]. Returns `true` if a full frame was
    /// processed, or `false` if fewer than `frame_samples` are currently queued.
    pub fn process_next_frame(&mut self) -> bool {
        self.process_next_frame_internal(None)
    }

    /// Deterministic single-step API for offline unit tests that injects an
    /// explicit `simulated_duration` into [`RtfWatchdog`] instead of relying on
    /// wall-clock jitter.
    pub fn process_next_frame_with_duration(&mut self, simulated_duration: Duration) -> bool {
        self.process_next_frame_internal(Some(simulated_duration))
    }

    fn process_next_frame_internal(&mut self, simulated_duration: Option<Duration>) -> bool {
        // Accumulate into pre-allocated frame buffer without heap allocation.
        if self.pending_capture_len < self.frame_samples {
            let needed = self.frame_samples - self.pending_capture_len;
            let got = self.shared.capture_ring.pop_scaled(
                &mut self.pending_capture[self.pending_capture_len..self.frame_samples],
                1.0,
                false,
            );
            self.pending_capture_len += got.min(needed);
            if self.pending_capture_len < self.frame_samples {
                return false;
            }
        }
        self.pending_capture_len = 0;

        // Sync lock-free control registers.
        let requested_tier =
            VoiceEnhancementTier::from_u8(self.shared.requested_tier.load(Ordering::Acquire));
        if requested_tier != self.last_requested_tier {
            self.last_requested_tier = requested_tier;
            self.watchdog.set_requested_tier(requested_tier);
        }

        let retry_epoch = self.shared.retry_epoch.load(Ordering::Acquire);
        if retry_epoch != self.last_retry_epoch {
            self.last_retry_epoch = retry_epoch;
            self.watchdog.retry_requested_tier();
        }

        let audio_profile =
            audio_profile_from_u8(self.shared.audio_profile.load(Ordering::Acquire));
        let hi_res_requested = self.shared.hi_res_requested.load(Ordering::Acquire);
        let linear_aec_active = self.shared.linear_aec_active.load(Ordering::Relaxed);
        let post_vad_agc_enabled = self.shared.post_vad_agc_enabled.load(Ordering::Relaxed);

        // Convert capture frame to normalized f32 and retain dry copy for bypass/crossfade.
        for i in 0..self.frame_samples {
            let s = i16_to_f32_normalized(self.pending_capture[i]);
            self.work_f32[i] = s;
            self.dry_f32[i] = s;
        }

        // Optional far-end reference frame.
        let far_end_got =
            self.shared
                .far_end_ring
                .pop_scaled(&mut self.pending_far_end[..], 1.0, false);
        let has_far_end = far_end_got == self.frame_samples;
        if has_far_end {
            for i in 0..self.frame_samples {
                self.far_end_f32[i] = i16_to_f32_normalized(self.pending_far_end[i]);
            }
        }

        let mode =
            resolve_effective_mode(audio_profile, hi_res_requested, self.watchdog.active_tier());

        let (bypass_reason, mut p_target) = match mode {
            EffectivePipelineMode::Bypassed(reason) => {
                // Reset stateful stages when entering bypass from active state.
                if self.last_bypassed == Some(false) {
                    self.stage.reset();
                    self.agc.reset();
                }
                self.last_bypassed = Some(true);
                (reason, 1.0_f32)
            }
            EffectivePipelineMode::Active(active_tier) => {
                let start = Instant::now();
                let far_ref = if has_far_end {
                    Some(&self.far_end_f32[..])
                } else {
                    None
                };

                let stage_result = self.stage.process_frame(
                    active_tier,
                    &mut self.work_f32[..],
                    far_ref,
                    linear_aec_active,
                    1.0,
                );

                let stage_failed = match stage_result {
                    Ok(out) => {
                        let p = if out.p_target.is_finite() {
                            out.p_target.clamp(0.0, 1.0)
                        } else {
                            0.0
                        };
                        if post_vad_agc_enabled {
                            let agc_stats = self.agc.process_frame(&mut self.work_f32[..], p);
                            self.shared
                                .last_agc_gain_db_bits
                                .store(agc_stats.applied_gain_db.to_bits(), Ordering::Relaxed);
                        }
                        Some(p)
                    }
                    Err(_) => {
                        // Fail safe to dry audio and step down one tier immediately.
                        self.work_f32.copy_from_slice(&self.dry_f32);
                        self.shared
                            .stage_error_count
                            .fetch_add(1, Ordering::Relaxed);
                        self.watchdog.force_degrade();
                        None
                    }
                };

                let elapsed = simulated_duration.unwrap_or_else(|| start.elapsed());
                if stage_failed.is_some() {
                    let _ = self.watchdog.observe_frame_duration(elapsed);
                }

                // Smooth 1-frame linear fade-in when leaving bypass to avoid clicks.
                if self.last_bypassed == Some(true) {
                    let n = self.frame_samples as f32;
                    for i in 0..self.frame_samples {
                        let wet = (i as f32 + 1.0) / n;
                        self.work_f32[i] = self.dry_f32[i] * (1.0 - wet) + self.work_f32[i] * wet;
                    }
                }
                self.last_bypassed = Some(false);

                let updated_mode = resolve_effective_mode(
                    audio_profile,
                    hi_res_requested,
                    self.watchdog.active_tier(),
                );
                let updated_bypass = match updated_mode {
                    EffectivePipelineMode::Active(_) => BypassReason::None,
                    EffectivePipelineMode::Bypassed(r) => r,
                };
                (updated_bypass, stage_failed.unwrap_or(0.0))
            }
        };

        if !p_target.is_finite() {
            p_target = 0.0;
        }

        // Sanitize final output and push to lock-free output ring.
        for i in 0..self.frame_samples {
            let clean = sanitize_f32(self.work_f32[i]);
            self.out_i16[i] = f32_to_i16_clamped(clean);
        }

        let written = self.shared.output_ring.push(&self.out_i16[..]);
        if written < self.frame_samples {
            self.shared.overrun_count.fetch_add(1, Ordering::Relaxed);
        }

        // Publish atomic telemetry.
        self.shared
            .rtf_ema_bits
            .store(self.watchdog.rtf_ema().to_bits(), Ordering::Relaxed);
        self.shared
            .last_rtf_bits
            .store(self.watchdog.last_rtf().to_bits(), Ordering::Relaxed);
        self.shared
            .degrade_count
            .store(self.watchdog.degrade_count(), Ordering::Relaxed);
        self.shared
            .active_tier
            .store(self.watchdog.active_tier() as u8, Ordering::Release);
        self.shared
            .bypass_reason
            .store(bypass_reason as u8, Ordering::Release);
        self.shared
            .last_p_target_bits
            .store(p_target.to_bits(), Ordering::Relaxed);
        self.shared.frames_processed.fetch_add(1, Ordering::Relaxed);

        true
    }
}

/// Dedicated background worker thread hosting a [`CaptureDspProcessor`].
pub struct CapturePipelineWorker {
    shared: Arc<CaptureSharedState>,
    handle: CaptureAudioHandle,
    join_handle: Option<JoinHandle<()>>,
}

impl CapturePipelineWorker {
    /// Spawns a dedicated off-callback DSP worker thread.
    pub fn spawn<S: CaptureDspStage + 'static>(
        config: CapturePipelineConfig,
        stage: S,
    ) -> Result<Self, std::io::Error> {
        let (handle, mut processor) = CaptureDspProcessor::new(config, stage);
        let shared = Arc::clone(&handle.shared);
        let worker_shared = Arc::clone(&shared);

        let join_handle = thread::Builder::new()
            .name("mumbo-capture-dsp".to_string())
            .spawn(move || {
                while !worker_shared.shutdown.load(Ordering::Acquire) {
                    if !processor.process_next_frame() {
                        thread::sleep(WORKER_IDLE_SLEEP);
                    }
                }
            })?;

        Ok(Self {
            shared,
            handle,
            join_handle: Some(join_handle),
        })
    }

    pub fn audio_handle(&self) -> CaptureAudioHandle {
        self.handle.clone()
    }

    pub fn telemetry(&self) -> CaptureTelemetrySnapshot {
        self.shared.telemetry()
    }

    /// Signals the worker thread to exit and joins it cleanly.
    pub fn stop(mut self) {
        self.stop_inner();
    }

    fn stop_inner(&mut self) {
        self.shared.shutdown.store(true, Ordering::Release);
        if let Some(jh) = self.join_handle.take() {
            let _ = jh.join();
        }
    }
}

impl Drop for CapturePipelineWorker {
    fn drop(&mut self) {
        self.stop_inner();
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    struct GainTagStage {
        gain: f32,
        p_target: f32,
        last_seen_tier: Option<VoiceEnhancementTier>,
        last_linear_aec: Option<bool>,
        last_had_far_end: bool,
        fail_next: bool,
        calls: usize,
    }

    impl GainTagStage {
        fn new(gain: f32, p_target: f32) -> Self {
            Self {
                gain,
                p_target,
                last_seen_tier: None,
                last_linear_aec: None,
                last_had_far_end: false,
                fail_next: false,
                calls: 0,
            }
        }
    }

    impl CaptureDspStage for GainTagStage {
        fn process_frame(
            &mut self,
            tier: VoiceEnhancementTier,
            frame: &mut [f32],
            far_end_ref: Option<&[f32]>,
            linear_aec_active: bool,
            _p_target: f32,
        ) -> Result<CaptureStageOutput, CaptureStageError> {
            self.calls += 1;
            self.last_seen_tier = Some(tier);
            self.last_linear_aec = Some(linear_aec_active);
            self.last_had_far_end = far_end_ref.is_some();
            if self.fail_next {
                self.fail_next = false;
                return Err(CaptureStageError::new("simulated runtime failure"));
            }
            for sample in frame.iter_mut() {
                *sample *= self.gain;
            }
            Ok(CaptureStageOutput {
                p_target: self.p_target,
            })
        }
    }

    #[test]
    fn rtf_watchdog_ignores_transient_spikes_and_cascades_in_exact_order() {
        let mut wd = RtfWatchdog::new(
            VoiceEnhancementTier::VoiceIsolationProTse,
            RtfWatchdogConfig::default(),
        );
        assert_eq!(wd.active_tier(), VoiceEnhancementTier::VoiceIsolationProTse);

        // 4 consecutive high-RTF frames followed by 1 normal frame must NOT degrade.
        for _ in 0..4 {
            let d = wd.observe_frame_duration(Duration::from_micros(6_500)); // RTF = 0.65
            assert!(matches!(d, WatchdogDecision::Stable { .. }));
        }
        let recovery_tick = wd.observe_frame_duration(Duration::from_micros(2_000)); // RTF = 0.20
        assert!(matches!(recovery_tick, WatchdogDecision::Stable { .. }));
        assert_eq!(wd.active_tier(), VoiceEnhancementTier::VoiceIsolationProTse);
        assert_eq!(wd.degrade_count(), 0);

        // Exact cascade order: VoiceIsolationProTse -> VoiceLockBvc -> StudioAi -> Fallback -> Off
        let expected = [
            VoiceEnhancementTier::VoiceLockBvc,
            VoiceEnhancementTier::StudioAi,
            VoiceEnhancementTier::Fallback,
            VoiceEnhancementTier::Off,
        ];

        for (step_idx, expected_tier) in expected.iter().enumerate() {
            for frame in 0..DEFAULT_RTF_CONSECUTIVE_FRAMES {
                let d = wd.observe_frame_duration(Duration::from_micros(6_000)); // RTF = 0.60
                if frame + 1 < DEFAULT_RTF_CONSECUTIVE_FRAMES {
                    assert!(matches!(d, WatchdogDecision::Stable { .. }));
                } else {
                    match d {
                        WatchdogDecision::Degraded { to, .. } => assert_eq!(to, *expected_tier),
                        other => panic!("expected Degraded to {expected_tier:?}, got {other:?}"),
                    }
                }
            }
            assert_eq!(wd.active_tier(), *expected_tier);
            assert_eq!(wd.degrade_count(), (step_idx + 1) as u64);
        }

        // Additional sustained RTF > 0.5 at Off stays at Off without incrementing degrade_count.
        for _ in 0..10 {
            let d = wd.observe_frame_duration(Duration::from_micros(9_000));
            assert!(matches!(
                d,
                WatchdogDecision::Stable {
                    tier: VoiceEnhancementTier::Off,
                    ..
                }
            ));
        }
        assert_eq!(wd.degrade_count(), 4);
    }

    #[test]
    fn rtf_watchdog_auto_recovery_and_explicit_retry() {
        let cfg = RtfWatchdogConfig {
            auto_recover: true,
            recovery_cooldown_frames: 4,
            ..Default::default()
        };
        let mut wd = RtfWatchdog::new(VoiceEnhancementTier::VoiceLockBvc, cfg);

        // Trigger one downgrade: VoiceLockBvc -> StudioAi.
        for _ in 0..DEFAULT_RTF_CONSECUTIVE_FRAMES {
            wd.observe_rtf(0.75);
        }
        assert_eq!(wd.active_tier(), VoiceEnhancementTier::StudioAi);

        // 3 low-RTF frames are not enough; 4th recovers back to VoiceLockBvc.
        for _ in 0..3 {
            assert!(matches!(
                wd.observe_rtf(0.2),
                WatchdogDecision::Stable { .. }
            ));
        }
        assert!(matches!(
            wd.observe_rtf(0.2),
            WatchdogDecision::Recovered {
                from: VoiceEnhancementTier::StudioAi,
                to: VoiceEnhancementTier::VoiceLockBvc,
                ..
            }
        ));
        assert_eq!(wd.active_tier(), VoiceEnhancementTier::VoiceLockBvc);

        // Explicit retry restores requested tier immediately.
        wd.force_degrade();
        assert_eq!(wd.active_tier(), VoiceEnhancementTier::StudioAi);
        wd.retry_requested_tier();
        assert_eq!(wd.active_tier(), VoiceEnhancementTier::VoiceLockBvc);
    }

    #[test]
    fn ring_buffer_tracks_overrun_and_underrun_counters_without_blocking() {
        let cfg = CapturePipelineConfig {
            ring_capacity_frames: 2, // 960 -> next_power_of_two = 1024 samples
            ..Default::default()
        };
        let (handle, _proc) = CaptureDspProcessor::new(cfg, PassthroughCaptureStage);

        // Popping from empty output ring increments underrun_count and zero-fills.
        let mut out = [999_i16; CAPTURE_FRAME_SAMPLES];
        let read = handle.pop_processed_i16(&mut out);
        assert_eq!(read, 0);
        assert!(out.iter().all(|&s| s == 0));
        assert_eq!(handle.telemetry().underrun_count, 1);

        // Pushing beyond ring capacity increments overrun_count without blocking.
        let big = vec![1000_i16; handle.ring_capacity_samples() + 200];
        let written = handle.push_capture_i16(&big);
        assert_eq!(written, handle.ring_capacity_samples());
        assert_eq!(handle.telemetry().overrun_count, 1);
    }

    #[test]
    fn music_hifi_and_hi_res_automatically_bypass_stages_and_preserve_tier() {
        let cfg = CapturePipelineConfig {
            requested_tier: VoiceEnhancementTier::StudioAi,
            post_vad_agc_enabled: false,
            ..Default::default()
        };
        let (handle, mut proc) = CaptureDspProcessor::new(cfg, GainTagStage::new(0.25, 0.9));

        let input = [0.6_f32; CAPTURE_FRAME_SAMPLES];
        let mut output = [0.0_f32; CAPTURE_FRAME_SAMPLES];

        // 1. Active StudioAi: stage runs and attenuates by 0.25x.
        assert_eq!(handle.push_capture_f32(&input), CAPTURE_FRAME_SAMPLES);
        assert!(proc.process_next_frame_with_duration(Duration::from_micros(1_000)));
        assert_eq!(handle.pop_processed_f32(&mut output), CAPTURE_FRAME_SAMPLES);
        assert_eq!(proc.stage().calls, 1);
        assert!((output[100] - 0.15).abs() < 0.01);
        assert_eq!(handle.telemetry().bypass_reason, BypassReason::None);

        // 2. Switch to MusicHiFi: stage is bypassed cleanly, dry signal passes through.
        handle.set_audio_profile(AudioProfile::MusicHiFi);
        assert_eq!(handle.push_capture_f32(&input), CAPTURE_FRAME_SAMPLES);
        assert!(proc.process_next_frame_with_duration(Duration::from_micros(1_000)));
        assert_eq!(handle.pop_processed_f32(&mut output), CAPTURE_FRAME_SAMPLES);
        assert_eq!(
            proc.stage().calls,
            1,
            "stage must not run in MusicHiFi mode"
        );
        assert!((output[100] - 0.6).abs() < 0.01);
        assert_eq!(handle.telemetry().bypass_reason, BypassReason::MusicHiFi);
        assert_eq!(
            handle.telemetry().requested_tier,
            VoiceEnhancementTier::StudioAi
        );

        // 3. Return to Voice + enable Hi-Res mode: bypassed with BypassReason::HiResMode.
        handle.set_audio_profile(AudioProfile::Voice);
        handle.set_hi_res_requested(true);
        assert_eq!(handle.push_capture_f32(&input), CAPTURE_FRAME_SAMPLES);
        assert!(proc.process_next_frame_with_duration(Duration::from_micros(1_000)));
        assert_eq!(handle.pop_processed_f32(&mut output), CAPTURE_FRAME_SAMPLES);
        assert_eq!(proc.stage().calls, 1, "stage must not run in Hi-Res mode");
        assert_eq!(handle.telemetry().bypass_reason, BypassReason::HiResMode);

        // 4. Disable Hi-Res: automatically restores StudioAi without losing tier pref.
        handle.set_hi_res_requested(false);
        assert_eq!(handle.push_capture_f32(&input), CAPTURE_FRAME_SAMPLES);
        assert!(proc.process_next_frame_with_duration(Duration::from_micros(1_000)));
        assert_eq!(handle.pop_processed_f32(&mut output), CAPTURE_FRAME_SAMPLES);
        assert_eq!(proc.stage().calls, 2);
        assert_eq!(handle.telemetry().bypass_reason, BypassReason::None);
        assert_eq!(
            handle.telemetry().active_tier,
            VoiceEnhancementTier::StudioAi
        );
    }

    #[test]
    fn processor_steps_down_on_sustained_rtf_and_stage_errors() {
        let cfg = CapturePipelineConfig {
            requested_tier: VoiceEnhancementTier::VoiceIsolationProTse,
            linear_aec_active: true,
            ..Default::default()
        };
        let (handle, mut proc) = CaptureDspProcessor::new(cfg, GainTagStage::new(1.0, 0.9));

        let input = [0.1_f32; CAPTURE_FRAME_SAMPLES];
        let far_end = [0.05_f32; CAPTURE_FRAME_SAMPLES];
        let mut output = [0.0_f32; CAPTURE_FRAME_SAMPLES];

        // 5 consecutive frames at RTF = 0.65 -> VoiceIsolationProTse -> VoiceLockBvc.
        for _ in 0..DEFAULT_RTF_CONSECUTIVE_FRAMES {
            assert_eq!(handle.push_capture_f32(&input), CAPTURE_FRAME_SAMPLES);
            assert_eq!(handle.push_far_end_f32(&far_end), CAPTURE_FRAME_SAMPLES);
            assert!(proc.process_next_frame_with_duration(Duration::from_micros(6_500)));
            assert_eq!(handle.pop_processed_f32(&mut output), CAPTURE_FRAME_SAMPLES);
        }

        let snap = handle.telemetry();
        assert_eq!(snap.active_tier, VoiceEnhancementTier::VoiceLockBvc);
        assert_eq!(snap.degrade_count, 1);
        assert!(snap.linear_aec_active);
        assert!(proc.stage().last_had_far_end);
        assert_eq!(proc.stage().last_linear_aec, Some(true));

        // Stage runtime error immediately falls back to dry audio and steps down again.
        proc.stage_mut().fail_next = true;
        assert_eq!(handle.push_capture_f32(&input), CAPTURE_FRAME_SAMPLES);
        assert!(proc.process_next_frame_with_duration(Duration::from_micros(1_000)));
        assert_eq!(handle.pop_processed_f32(&mut output), CAPTURE_FRAME_SAMPLES);
        let snap2 = handle.telemetry();
        assert_eq!(snap2.active_tier, VoiceEnhancementTier::StudioAi);
        assert_eq!(snap2.degrade_count, 2);
        assert_eq!(snap2.stage_error_count, 1);
        assert!((output[10] - 0.1).abs() < 0.01);
    }

    #[test]
    fn worker_thread_processes_frames_end_to_end_with_finite_outputs() {
        let cfg = CapturePipelineConfig {
            requested_tier: VoiceEnhancementTier::Fallback,
            ..Default::default()
        };
        let worker = CapturePipelineWorker::spawn(cfg, PassthroughCaptureStage)
            .expect("spawn capture DSP worker");
        let handle = worker.audio_handle();

        // Feed 3 frames including adversarial non-finite samples.
        let mut frame = [0.25_f32; CAPTURE_FRAME_SAMPLES];
        frame[0] = f32::NAN;
        frame[1] = f32::INFINITY;
        frame[2] = f32::NEG_INFINITY;

        for _ in 0..3 {
            assert_eq!(handle.push_capture_f32(&frame), CAPTURE_FRAME_SAMPLES);
        }

        let deadline = Instant::now() + Duration::from_secs(2);
        let mut received = 0usize;
        let mut out = [0.0_f32; CAPTURE_FRAME_SAMPLES];
        while received < 3 * CAPTURE_FRAME_SAMPLES && Instant::now() < deadline {
            let n = handle.pop_processed_f32(&mut out);
            for &s in &out[..n] {
                assert!(s.is_finite());
                assert!(s.abs() <= 1.0);
            }
            received += n;
            if n == 0 {
                thread::sleep(Duration::from_millis(2));
            }
        }

        assert_eq!(received, 3 * CAPTURE_FRAME_SAMPLES);
        assert!(worker.telemetry().frames_processed >= 3);
        worker.stop();
    }
}
