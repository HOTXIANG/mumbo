// Mumbo local patch: capture post-processing hook. See ../MUMBO_PATCH.md.

//! Lets an application process microphone audio after WebRTC's echo canceller
//! and before the audio is encoded.

use std::sync::OnceLock;

#[cxx::bridge(namespace = "livekit_ffi")]
pub mod ffi {
    unsafe extern "C++" {
        include!("livekit/capture_post_processor.h");

        /// Enables or disables WebRTC's software noise suppression on every
        /// live audio processing module, and on modules created later. Hops to
        /// the WebRTC worker thread, so never call it from an audio callback.
        fn set_noise_suppression(enabled: bool);
    }

    extern "Rust" {
        type CapturePostProcessorWrapper;

        fn new_capture_post_processor() -> Box<CapturePostProcessorWrapper>;
        fn initialize(
            self: &mut CapturePostProcessorWrapper,
            sample_rate_hz: i32,
            num_channels: i32,
        );
        unsafe fn process(
            self: &mut CapturePostProcessorWrapper,
            channel: usize,
            num_channels: usize,
            samples: *mut f32,
            num_frames: usize,
        );
    }
}

/// Processes captured audio in place. WebRTC serializes all calls.
pub trait CapturePostProcessor: Send {
    /// Called before the first frame and again whenever the format changes.
    fn initialize(&mut self, sample_rate_hz: u32, num_channels: usize);

    /// Processes one 10 ms channel of samples in the range `[-32768, 32767]`.
    ///
    /// Runs on the audio device's capture thread: implementations must not
    /// lock, allocate, block, or panic.
    fn process(&mut self, channel: usize, num_channels: usize, samples: &mut [f32]);
}

type Factory = fn() -> Box<dyn CapturePostProcessor>;

static FACTORY: OnceLock<Factory> = OnceLock::new();

/// Registers the constructor used by every audio processing module created from
/// now on. Call it before the first LiveKit room or platform audio object.
/// Returns `false` if a constructor was already registered.
pub fn set_capture_post_processor_factory(factory: Factory) -> bool {
    FACTORY.set(factory).is_ok()
}

pub struct CapturePostProcessorWrapper(Option<Box<dyn CapturePostProcessor>>);

fn new_capture_post_processor() -> Box<CapturePostProcessorWrapper> {
    Box::new(CapturePostProcessorWrapper(FACTORY.get().map(|new| new())))
}

impl CapturePostProcessorWrapper {
    fn initialize(&mut self, sample_rate_hz: i32, num_channels: i32) {
        if let Some(processor) = &mut self.0 {
            processor.initialize(
                u32::try_from(sample_rate_hz).unwrap_or(0),
                usize::try_from(num_channels).unwrap_or(0),
            );
        }
    }

    /// # Safety
    ///
    /// `samples` must be null or valid for reads and writes of `num_frames` samples.
    unsafe fn process(
        &mut self,
        channel: usize,
        num_channels: usize,
        samples: *mut f32,
        num_frames: usize,
    ) {
        let Some(processor) = &mut self.0 else {
            return;
        };
        if samples.is_null() {
            return;
        }
        // SAFETY: guaranteed by the caller; WebRTC does not alias the channel
        // buffer during this call.
        let samples = unsafe { std::slice::from_raw_parts_mut(samples, num_frames) };
        processor.process(channel, num_channels, samples);
    }
}
