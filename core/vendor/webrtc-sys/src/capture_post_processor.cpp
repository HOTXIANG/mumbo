// Mumbo local patch: capture post-processing hook. See ../MUMBO_PATCH.md.
#include "livekit/capture_post_processor.h"

#include <algorithm>
#include <cstddef>
#include <memory>
#include <mutex>
#include <string>
#include <utility>
#include <vector>

#include "api/audio/builtin_audio_processing_builder.h"
#include "modules/audio_processing/audio_buffer.h"
#include "webrtc-sys/src/capture_post_processor.rs.h"

namespace livekit_ffi {
namespace {

class RustCapturePostProcessing final : public webrtc::CustomProcessing {
 public:
  RustCapturePostProcessing() : processor_(new_capture_post_processor()) {}

  void Initialize(int sample_rate_hz, int num_channels) override {
    processor_->initialize(sample_rate_hz, num_channels);
  }

  // Runs on the audio device's capture thread.
  void Process(webrtc::AudioBuffer* audio) override {
    if (!audio) {
      return;
    }
    float* const* channels = audio->channels();
    const std::size_t num_channels = audio->num_channels();
    const std::size_t num_frames = audio->num_frames();
    for (std::size_t i = 0; i < num_channels; ++i) {
      processor_->process(i, num_channels, channels[i], num_frames);
    }
  }

  std::string ToString() const override { return "RustCapturePostProcessing"; }
  void SetRuntimeSetting(webrtc::AudioProcessing::RuntimeSetting) override {}

 private:
  rust::Box<CapturePostProcessorWrapper> processor_;
};

class HookedApmBuilder final : public webrtc::AudioProcessingBuilderInterface {
 public:
  explicit HookedApmBuilder(
      std::shared_ptr<webrtc::scoped_refptr<webrtc::AudioProcessing>> out)
      : out_(std::move(out)) {}

  absl_nullable webrtc::scoped_refptr<webrtc::AudioProcessing> Build(
      const webrtc::Environment& env) override {
    webrtc::BuiltinAudioProcessingBuilder builder;
    builder.SetCapturePostProcessing(
        std::make_unique<RustCapturePostProcessing>());
    auto built = builder.Build(env);
    if (out_) {
      *out_ = built;
    }
    return built;
  }

 private:
  std::shared_ptr<webrtc::scoped_refptr<webrtc::AudioProcessing>> out_;
};

struct LiveApm {
  webrtc::scoped_refptr<webrtc::AudioProcessing> apm;
  webrtc::Thread* worker_thread;
};

struct Registry {
  // Held across the worker-thread hop so a factory cannot stop its worker
  // while a setting is being applied. Never taken on the worker or capture
  // threads.
  std::mutex mutex;
  bool noise_suppression = true;
  std::vector<LiveApm> live;
};

Registry& GetRegistry() {
  static Registry* registry = new Registry();
  return *registry;
}

// Runs on the worker thread because the voice engine also does an unguarded
// GetConfig/ApplyConfig there.
void ApplyNoiseSuppression(const LiveApm& live, bool enabled) {
  if (!live.apm || !live.worker_thread) {
    return;
  }
  live.worker_thread->BlockingCall([&] {
    webrtc::AudioProcessing::Config config = live.apm->GetConfig();
    config.noise_suppression.enabled = enabled;
    live.apm->ApplyConfig(config);
  });
}

}  // namespace

std::unique_ptr<webrtc::AudioProcessingBuilderInterface>
CreateCaptureHookedApmBuilder(
    std::shared_ptr<webrtc::scoped_refptr<webrtc::AudioProcessing>> out) {
  return std::make_unique<HookedApmBuilder>(std::move(out));
}

void RegisterAudioProcessing(webrtc::scoped_refptr<webrtc::AudioProcessing> apm,
                             webrtc::Thread* worker_thread) {
  if (!apm || !worker_thread) {
    return;
  }
  Registry& registry = GetRegistry();
  std::lock_guard<std::mutex> lock(registry.mutex);
  registry.live.push_back({std::move(apm), worker_thread});
  ApplyNoiseSuppression(registry.live.back(), registry.noise_suppression);
}

void UnregisterAudioProcessing(webrtc::AudioProcessing* apm) {
  if (!apm) {
    return;
  }
  Registry& registry = GetRegistry();
  std::lock_guard<std::mutex> lock(registry.mutex);
  registry.live.erase(
      std::remove_if(registry.live.begin(), registry.live.end(),
                     [&](const LiveApm& l) { return l.apm.get() == apm; }),
      registry.live.end());
}

void set_noise_suppression(bool enabled) {
  Registry& registry = GetRegistry();
  std::lock_guard<std::mutex> lock(registry.mutex);
  registry.noise_suppression = enabled;
  for (const LiveApm& live : registry.live) {
    ApplyNoiseSuppression(live, enabled);
  }
}

}  // namespace livekit_ffi
