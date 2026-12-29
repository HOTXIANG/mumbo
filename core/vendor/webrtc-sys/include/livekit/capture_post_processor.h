// Mumbo local patch: capture post-processing hook. See ../../MUMBO_PATCH.md.
#pragma once

#include <memory>

#include "api/audio/audio_processing.h"
#include "api/environment/environment.h"
#include "api/scoped_refptr.h"
#include "rtc_base/thread.h"

namespace livekit_ffi {

/// Builds the peer connection factory's audio processing module with the Rust
/// capture post-processor installed after AEC3 and WebRTC noise suppression.
/// The module is written to `*out` so its owner can reconfigure it later.
std::unique_ptr<webrtc::AudioProcessingBuilderInterface>
CreateCaptureHookedApmBuilder(
    std::shared_ptr<webrtc::scoped_refptr<webrtc::AudioProcessing>> out);

/// Tracks a factory's audio processing module for `set_noise_suppression`.
/// Registration applies the most recently requested setting.
void RegisterAudioProcessing(webrtc::scoped_refptr<webrtc::AudioProcessing> apm,
                             webrtc::Thread* worker_thread);
/// Must be called before `worker_thread` stops.
void UnregisterAudioProcessing(webrtc::AudioProcessing* apm);

/// Enables or disables WebRTC's software noise suppression on every live
/// audio processing module, and on modules created later. Not real-time safe.
void set_noise_suppression(bool enabled);

}  // namespace livekit_ffi
