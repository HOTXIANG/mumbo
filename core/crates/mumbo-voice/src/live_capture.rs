//! RNNoise on the live microphone path (ADR 0006, Issue #690).
//!
//! WebRTC calls [`LiveCaptureProcessor`] on the audio device's capture thread,
//! after AEC3 and before the Opus encoder. The control side talks to it only
//! through the atomics in [`NoiseSuppressionControl`].
//!
//! RNNoise and WebRTC noise suppression never run together: the processor
//! stays idle while `webrtc_active` is set, and [`NoiseSuppressionControl::sync`]
//! sets that flag before it turns WebRTC suppression on and clears it only
//! after turning it off.

use std::sync::atomic::{AtomicBool, AtomicU32, AtomicU64, AtomicU8, Ordering};
use std::sync::Mutex;
use std::time::{Duration, Instant};

use serde::{Deserialize, Serialize};

use crate::capture_pipeline::{
    CaptureDspStage, RtfWatchdog, RtfWatchdogConfig, VoiceEnhancementTier, WatchdogDecision,
    CAPTURE_FRAME_SAMPLES, CAPTURE_SAMPLE_RATE_HZ,
};
use crate::neural_ns::{
    NeuralNsActiveBackend, NeuralNsConfig, NeuralNsEngine, NeuralNsFallbackPolicy,
};

/// How long after the last microphone frame capture still counts as running.
const CAPTURE_IDLE_AFTER_MS: u64 = 500;
const PCM_SCALE: f32 = 32_768.0;

/// Noise suppressor that is processing microphone audio right now.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum NoiseSuppressionBackend {
    Rnnoise,
    Webrtc,
    None,
}

/// Why RNNoise is not processing microphone audio.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum NoiseSuppressionBypassReason {
    /// RNNoise is running.
    None,
    /// The user turned noise suppression off.
    Disabled,
    /// Hi-Res audio or the music channel profile is active.
    MusicMode,
    /// The microphone is not capturing.
    NotCapturing,
    /// This build does not include RNNoise.
    NotIncluded,
    /// The microphone does not deliver 48 kHz mono audio.
    UnsupportedFormat,
    /// RNNoise repeatedly took more than half of the real-time budget.
    CpuBudgetExceeded,
    /// RNNoise returned an error.
    RuntimeError,
}

/// Snapshot of microphone noise suppression for settings and diagnostics.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct NoiseSuppressionStatus {
    pub active_backend: NoiseSuppressionBackend,
    pub bypass_reason: NoiseSuppressionBypassReason,
    /// Smoothed share of real time spent in RNNoise.
    pub rtf_ema: f32,
    /// Frames RNNoise has processed since the app started.
    pub frames_processed: u64,
    /// Microphone processing rate, or 0 before the first capture.
    pub sample_rate_hz: u32,
}

impl NoiseSuppressionStatus {
    /// Status of a transport that is not capturing audio.
    pub fn idle(enabled: bool) -> Self {
        Self {
            active_backend: NoiseSuppressionBackend::None,
            bypass_reason: if enabled {
                NoiseSuppressionBypassReason::NotCapturing
            } else {
                NoiseSuppressionBypassReason::Disabled
            },
            rtf_ema: 0.0,
            frames_processed: 0,
            sample_rate_hz: 0,
        }
    }
}

/// Whether the processor can run RNNoise, written by the capture thread.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
#[repr(u8)]
enum Readiness {
    Ready,
    NotIncluded,
    UnsupportedFormat,
    CpuBudgetExceeded,
    RuntimeError,
}

impl Readiness {
    fn load(raw: &AtomicU8) -> Self {
        match raw.load(Ordering::Acquire) {
            0 => Self::Ready,
            1 => Self::NotIncluded,
            2 => Self::UnsupportedFormat,
            3 => Self::CpuBudgetExceeded,
            _ => Self::RuntimeError,
        }
    }

    const fn initial() -> Self {
        if cfg!(feature = "neural-ns-rnnoise") {
            Self::Ready
        } else {
            Self::NotIncluded
        }
    }
}

/// Lock-free state shared by the control side and the capture thread.
///
/// WebRTC's audio processing is shared by the whole process, so the LiveKit
/// adapter uses the single instance returned by [`Self::global`].
pub struct NoiseSuppressionControl {
    /// Serializes control-side changes. The capture thread never takes it.
    control_lock: Mutex<()>,
    requested: AtomicBool,
    music_mode: AtomicBool,
    webrtc_active: AtomicBool,
    readiness: AtomicU8,
    /// Incremented to retry RNNoise after it was dropped for CPU use.
    retry_epoch: AtomicU32,
    /// Milliseconds since process start of the last frame, plus one.
    last_frame_ms: AtomicU64,
    frames_processed: AtomicU64,
    rtf_ema_bits: AtomicU32,
    sample_rate_hz: AtomicU32,
}

impl Default for NoiseSuppressionControl {
    fn default() -> Self {
        Self::new()
    }
}

impl NoiseSuppressionControl {
    pub const fn new() -> Self {
        Self {
            control_lock: Mutex::new(()),
            requested: AtomicBool::new(false),
            music_mode: AtomicBool::new(false),
            // WebRTC starts with its own suppression on.
            webrtc_active: AtomicBool::new(true),
            readiness: AtomicU8::new(Readiness::initial() as u8),
            retry_epoch: AtomicU32::new(0),
            last_frame_ms: AtomicU64::new(0),
            frames_processed: AtomicU64::new(0),
            rtf_ema_bits: AtomicU32::new(0),
            sample_rate_hz: AtomicU32::new(0),
        }
    }

    pub fn global() -> &'static Self {
        static CONTROL: NoiseSuppressionControl = NoiseSuppressionControl::new();
        &CONTROL
    }

    /// Lets RNNoise try again after it was dropped for CPU use.
    pub fn retry(&self) {
        self.retry_epoch.fetch_add(1, Ordering::AcqRel);
    }

    /// Applies what the user asked for, then switches WebRTC suppression on or
    /// off so that it covers for RNNoise exactly when RNNoise cannot run.
    ///
    /// Call it again regularly while capturing, because RNNoise can become
    /// unavailable or available at any time.
    pub fn sync(&self, enabled: bool, music_mode: bool, set_webrtc_suppression: impl FnOnce(bool)) {
        let _guard = self
            .control_lock
            .lock()
            .unwrap_or_else(|poisoned| poisoned.into_inner());
        self.music_mode.store(music_mode, Ordering::Release);
        let enabled = enabled && !music_mode;
        if enabled && !self.requested.load(Ordering::Acquire) {
            self.retry();
        }
        self.requested.store(enabled, Ordering::Release);

        let wanted = self.requested.load(Ordering::Acquire)
            && Readiness::load(&self.readiness) != Readiness::Ready;
        if wanted == self.webrtc_active.load(Ordering::Acquire) {
            return;
        }
        if wanted {
            self.webrtc_active.store(true, Ordering::Release);
            set_webrtc_suppression(true);
        } else {
            set_webrtc_suppression(false);
            self.webrtc_active.store(false, Ordering::Release);
        }
    }

    pub fn status(&self) -> NoiseSuppressionStatus {
        self.status_at(now_ms())
    }

    fn status_at(&self, now_ms: u64) -> NoiseSuppressionStatus {
        let last_frame = self.last_frame_ms.load(Ordering::Acquire);
        let capturing =
            last_frame != 0 && now_ms.saturating_sub(last_frame - 1) <= CAPTURE_IDLE_AFTER_MS;
        let webrtc_active = self.webrtc_active.load(Ordering::Acquire);
        let (active_backend, bypass_reason) = if self.music_mode.load(Ordering::Acquire) {
            (
                NoiseSuppressionBackend::None,
                NoiseSuppressionBypassReason::MusicMode,
            )
        } else if !self.requested.load(Ordering::Acquire) {
            (
                NoiseSuppressionBackend::None,
                NoiseSuppressionBypassReason::Disabled,
            )
        } else if !capturing {
            (
                NoiseSuppressionBackend::None,
                NoiseSuppressionBypassReason::NotCapturing,
            )
        } else {
            let running = if webrtc_active {
                NoiseSuppressionBackend::Webrtc
            } else {
                NoiseSuppressionBackend::None
            };
            match Readiness::load(&self.readiness) {
                Readiness::Ready if !webrtc_active => (
                    NoiseSuppressionBackend::Rnnoise,
                    NoiseSuppressionBypassReason::None,
                ),
                // Handover back to RNNoise is still pending.
                Readiness::Ready => (running, NoiseSuppressionBypassReason::NotCapturing),
                Readiness::NotIncluded => (running, NoiseSuppressionBypassReason::NotIncluded),
                Readiness::UnsupportedFormat => {
                    (running, NoiseSuppressionBypassReason::UnsupportedFormat)
                }
                Readiness::CpuBudgetExceeded => {
                    (running, NoiseSuppressionBypassReason::CpuBudgetExceeded)
                }
                Readiness::RuntimeError => (running, NoiseSuppressionBypassReason::RuntimeError),
            }
        };
        NoiseSuppressionStatus {
            active_backend,
            bypass_reason,
            rtf_ema: f32::from_bits(self.rtf_ema_bits.load(Ordering::Acquire)),
            frames_processed: self.frames_processed.load(Ordering::Acquire),
            sample_rate_hz: self.sample_rate_hz.load(Ordering::Acquire),
        }
    }
}

fn now_ms() -> u64 {
    static ORIGIN: std::sync::OnceLock<Instant> = std::sync::OnceLock::new();
    ORIGIN.get_or_init(Instant::now).elapsed().as_millis() as u64
}

/// Runs RNNoise in place on 10 ms microphone frames.
pub struct LiveCaptureProcessor<'a> {
    control: &'a NoiseSuppressionControl,
    engine: NeuralNsEngine,
    watchdog: RtfWatchdog,
    readiness: Readiness,
    seen_epoch: u32,
    format_supported: bool,
    /// Whether the previous frame went through RNNoise.
    engaged: bool,
}

impl<'a> LiveCaptureProcessor<'a> {
    pub fn new(control: &'a NoiseSuppressionControl) -> Self {
        // Initialize the clock origin off the audio thread.
        let _ = now_ms();
        Self {
            control,
            engine: NeuralNsEngine::new(NeuralNsConfig {
                fallback_policy: NeuralNsFallbackPolicy::PreferRnnoise,
                ..NeuralNsConfig::default()
            }),
            watchdog: new_watchdog(),
            readiness: Readiness::initial(),
            seen_epoch: control.retry_epoch.load(Ordering::Acquire),
            format_supported: true,
            engaged: false,
        }
    }

    /// Records the capture format. Called before the first frame and whenever
    /// the microphone's format changes.
    pub fn initialize(&mut self, sample_rate_hz: u32, num_channels: usize) {
        self.control
            .sample_rate_hz
            .store(sample_rate_hz, Ordering::Release);
        self.format_supported = sample_rate_hz == CAPTURE_SAMPLE_RATE_HZ && num_channels == 1;
        self.engaged = false;
        match self.readiness {
            Readiness::Ready if !self.format_supported => {
                self.set_readiness(Readiness::UnsupportedFormat)
            }
            Readiness::UnsupportedFormat if self.format_supported => {
                self.set_readiness(Readiness::Ready)
            }
            other => self.set_readiness(other),
        }
    }

    /// Processes one 10 ms mono frame of samples in the 16-bit PCM range.
    pub fn process(&mut self, samples: &mut [f32]) {
        self.process_timed(samples, None);
    }

    fn process_timed(&mut self, samples: &mut [f32], simulated: Option<Duration>) {
        self.control
            .last_frame_ms
            .store(now_ms() + 1, Ordering::Release);

        let epoch = self.control.retry_epoch.load(Ordering::Acquire);
        if epoch != self.seen_epoch {
            self.seen_epoch = epoch;
            if self.readiness == Readiness::CpuBudgetExceeded {
                self.watchdog = new_watchdog();
                self.set_readiness(if self.format_supported {
                    Readiness::Ready
                } else {
                    Readiness::UnsupportedFormat
                });
            }
        }

        if self.readiness != Readiness::Ready
            || !self.control.requested.load(Ordering::Acquire)
            || self.control.webrtc_active.load(Ordering::Acquire)
        {
            self.engaged = false;
            return;
        }
        if samples.len() != CAPTURE_FRAME_SAMPLES {
            self.engaged = false;
            self.set_readiness(Readiness::UnsupportedFormat);
            return;
        }

        let started = Instant::now();
        let mut frame = [0.0_f32; CAPTURE_FRAME_SAMPLES];
        for (normalized, sample) in frame.iter_mut().zip(samples.iter()) {
            *normalized = sample / PCM_SCALE;
        }
        let result =
            self.engine
                .process_frame(VoiceEnhancementTier::Fallback, &mut frame, None, true, 1.0);
        if result.is_err() || self.engine.active_backend() != NeuralNsActiveBackend::Rnnoise {
            self.engaged = false;
            self.set_readiness(Readiness::RuntimeError);
            return;
        }
        if self.engaged {
            for (sample, processed) in samples.iter_mut().zip(&frame) {
                *sample = processed * PCM_SCALE;
            }
        } else {
            // RNNoise still holds audio from before the pause, so fade it in.
            let step = 1.0 / CAPTURE_FRAME_SAMPLES as f32;
            for (n, (sample, processed)) in samples.iter_mut().zip(&frame).enumerate() {
                *sample += (processed * PCM_SCALE - *sample) * (n as f32 * step);
            }
            self.engaged = true;
        }
        self.control.frames_processed.fetch_add(1, Ordering::AcqRel);

        let decision = self
            .watchdog
            .observe_frame_duration(simulated.unwrap_or_else(|| started.elapsed()));
        self.control
            .rtf_ema_bits
            .store(self.watchdog.rtf_ema().to_bits(), Ordering::Release);
        if matches!(decision, WatchdogDecision::Degraded { .. }) {
            self.engaged = false;
            self.set_readiness(Readiness::CpuBudgetExceeded);
        }
    }

    fn set_readiness(&mut self, readiness: Readiness) {
        self.readiness = readiness;
        self.control
            .readiness
            .store(readiness as u8, Ordering::Release);
    }
}

fn new_watchdog() -> RtfWatchdog {
    RtfWatchdog::new(VoiceEnhancementTier::Fallback, RtfWatchdogConfig::default())
}

#[cfg(feature = "livekit")]
impl webrtc_sys::capture_post_processor::CapturePostProcessor for LiveCaptureProcessor<'static> {
    fn initialize(&mut self, sample_rate_hz: u32, num_channels: usize) {
        LiveCaptureProcessor::initialize(self, sample_rate_hz, num_channels);
    }

    fn process(&mut self, channel: usize, _num_channels: usize, samples: &mut [f32]) {
        // `initialize` rejects multichannel capture, so channel 0 only keeps
        // the status fresh there.
        if channel == 0 {
            LiveCaptureProcessor::process(self, samples);
        }
    }
}

/// Installs [`LiveCaptureProcessor`] into WebRTC. Must run before the first
/// LiveKit room or `PlatformAudio`.
#[cfg(feature = "livekit")]
pub fn install() {
    webrtc_sys::capture_post_processor::set_capture_post_processor_factory(|| {
        Box::new(LiveCaptureProcessor::new(NoiseSuppressionControl::global()))
    });
}

#[cfg(test)]
mod tests {
    use super::*;
    use NoiseSuppressionBackend as Backend;
    use NoiseSuppressionBypassReason as Reason;

    fn noise(seed: &mut u32) -> [f32; CAPTURE_FRAME_SAMPLES] {
        std::array::from_fn(|_| {
            *seed ^= *seed << 13;
            *seed ^= *seed >> 17;
            *seed ^= *seed << 5;
            (*seed as f32 / u32::MAX as f32 - 0.5) * 800.0
        })
    }

    fn state(control: &NoiseSuppressionControl) -> (Backend, Reason) {
        let status = control.status();
        (status.active_backend, status.bypass_reason)
    }

    #[test]
    fn disabled_and_music_mode_leave_audio_untouched() {
        let control = NoiseSuppressionControl::new();
        let mut processor = LiveCaptureProcessor::new(&control);
        processor.initialize(48_000, 1);
        let mut seed = 7;
        for (enabled, music, reason) in [
            (false, false, Reason::Disabled),
            (true, true, Reason::MusicMode),
        ] {
            control.sync(enabled, music, |on| assert!(!on));
            let original = noise(&mut seed);
            let mut frame = original;
            processor.process(&mut frame);
            assert_eq!(frame, original);
            assert_eq!(state(&control), (Backend::None, reason));
        }
    }

    #[cfg(not(feature = "neural-ns-rnnoise"))]
    #[test]
    fn builds_without_rnnoise_report_webrtc() {
        let control = NoiseSuppressionControl::new();
        let mut processor = LiveCaptureProcessor::new(&control);
        processor.initialize(48_000, 1);
        control.sync(true, false, |_| {
            unreachable!("WebRTC suppression starts on")
        });
        let mut frame = noise(&mut 7);
        processor.process(&mut frame);
        assert_eq!(state(&control), (Backend::Webrtc, Reason::NotIncluded));
    }

    #[cfg(feature = "neural-ns-rnnoise")]
    mod rnnoise {
        use super::*;

        fn enabled(control: &NoiseSuppressionControl) -> LiveCaptureProcessor<'_> {
            let mut processor = LiveCaptureProcessor::new(control);
            processor.initialize(48_000, 1);
            processor
        }

        #[test]
        fn suppresses_noise_and_reports_active_only_while_processing() {
            let control = NoiseSuppressionControl::new();
            let mut processor = enabled(&control);
            let mut seed = 7;

            // WebRTC suppression is still on, so RNNoise must wait.
            let original = noise(&mut seed);
            let mut frame = original;
            processor.process(&mut frame);
            assert_eq!(frame, original);
            assert_ne!(state(&control).0, Backend::Rnnoise);

            let mut webrtc = None;
            control.sync(true, false, |on| webrtc = Some(on));
            assert_eq!(webrtc, Some(false));

            // Fan-like noise. RNNoise's built-in model is slow to recognize
            // spectrally flat noise when no speech has been heard yet.
            let mut low_pass = 0.0;
            let (mut before, mut after) = (0.0, 0.0);
            for hop in 0..300 {
                let mut frame = noise(&mut seed).map(|sample| {
                    low_pass += 0.05 * (sample - low_pass);
                    4.0 * low_pass
                });
                let input: f32 = frame.iter().map(|s| s * s).sum();
                processor.process_timed(&mut frame, Some(Duration::from_micros(100)));
                if hop >= 200 {
                    before += input;
                    after += frame.iter().map(|s| s * s).sum::<f32>();
                }
            }
            let change_db = 10.0 * (after / before).log10();
            assert!(change_db < -10.0, "noise changed by {change_db:.1} dB");
            assert_eq!(state(&control), (Backend::Rnnoise, Reason::None));
            assert_eq!(control.status().frames_processed, 300);

            let later = now_ms() + CAPTURE_IDLE_AFTER_MS + 2;
            let idle = control.status_at(later);
            assert_eq!(idle.active_backend, Backend::None);
            assert_eq!(idle.bypass_reason, Reason::NotCapturing);
        }

        #[test]
        fn cpu_overload_falls_back_to_webrtc_until_reenabled() {
            let control = NoiseSuppressionControl::new();
            let mut processor = enabled(&control);
            control.sync(true, false, |_| {});
            let mut seed = 7;
            for _ in 0..5 {
                processor.process_timed(&mut noise(&mut seed), Some(Duration::from_millis(6)));
            }
            let mut webrtc = None;
            control.sync(true, false, |on| webrtc = Some(on));
            assert_eq!(webrtc, Some(true));
            let original = noise(&mut seed);
            let mut frame = original;
            processor.process(&mut frame);
            assert_eq!(frame, original);
            assert_eq!(
                state(&control),
                (Backend::Webrtc, Reason::CpuBudgetExceeded)
            );

            control.sync(false, false, |on| assert!(!on));
            control.sync(true, false, |on| assert!(on));
            processor.process(&mut noise(&mut seed));
            control.sync(true, false, |on| assert!(!on));
            processor.process_timed(&mut noise(&mut seed), Some(Duration::from_micros(100)));
            assert_eq!(state(&control), (Backend::Rnnoise, Reason::None));
        }

        #[test]
        fn unsupported_formats_use_webrtc_until_the_format_changes() {
            let control = NoiseSuppressionControl::new();
            let mut processor = enabled(&control);
            control.sync(true, false, |_| {});
            for (rate, channels) in [(16_000, 1), (48_000, 2)] {
                processor.initialize(rate, channels);
                control.sync(true, false, |on| assert!(on));
                let mut frame = vec![100.0; rate as usize / 100];
                processor.process(&mut frame);
                assert!(frame.iter().all(|s| *s == 100.0));
                assert_eq!(
                    state(&control),
                    (Backend::Webrtc, Reason::UnsupportedFormat)
                );
                processor.initialize(48_000, 1);
                control.sync(true, false, |on| assert!(!on));
            }
            processor.process(&mut noise(&mut 7));
            assert_eq!(state(&control).0, Backend::Rnnoise);
        }
    }
}
