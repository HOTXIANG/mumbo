# Mumbo Local Patch to `webrtc-sys` 0.4.2

This directory is a vendored copy of `webrtc-sys` `0.4.2` from crates.io
(Apache-2.0, Copyright 2025 LiveKit, Inc.) with a minimal patch for Issue `#690`
(ADR 0006 Option A: real RNNoise suppression on Windows and Linux live
microphone capture).

## Why This Patch Exists

The pinned `livekit` (`0.15.0`) / `libwebrtc` (`0.5.2`) / `webrtc-sys` (`0.4.2`)
crates do not expose:

1. A capture post-processing hook (`webrtc::CustomProcessing`) that runs after
   WebRTC AEC3 and before the Opus encoder.
2. A way to toggle WebRTC's software noise suppression off on desktop `Device`
   audio tracks so RNNoise and WebRTC NS never double-suppress.
3. On Windows (`WEBRTC_WIN`), the built-in ADM echo canceller is a DirectX Media
   Object that captures at 16 kHz mono; RNNoise requires 48 kHz mono.

## Files Added

- `include/livekit/capture_post_processor.h`
- `src/capture_post_processor.cpp`
- `src/capture_post_processor.rs`
- `MUMBO_PATCH.md` (this file)

## Files Modified

- `build.rs`: compile `src/capture_post_processor.rs` and `src/capture_post_processor.cpp`.
- `src/lib.rs`: export `pub mod capture_post_processor;`.
- `include/livekit/peer_connection_factory.h`: retain `webrtc::scoped_refptr<webrtc::AudioProcessing> apm_;`.
- `src/peer_connection_factory.cpp`: install `CreateCaptureHookedApmBuilder`,
  register/unregister `apm_` with `rtc_runtime_->worker_thread()`, and leave
  `audio_options.noise_suppression` unset in `create_device_audio_track`.
- `src/adm_proxy.cpp`: under `#if defined(WEBRTC_WIN)`, return `false` from
  `AdmProxy::BuiltInAECIsAvailable()` so capture stays at the device rate (48 kHz)
  and WebRTC AEC3 handles echo cancellation.

## Files Stripped From the Published Crate

- `.cargo_vcs_info.json`
- `Cargo.toml.orig`
- `Cargo.lock`
- `.cargo-ok`
- `libwebrtc/prefixed-jni/gradlew.bat`

## Lifecycle & Thread-Safety Guarantees

- `RegisterAudioProcessing` / `UnregisterAudioProcessing` / `set_noise_suppression`
  hold `Registry::mutex` across `worker_thread->BlockingCall(...)`.
- `Registry::mutex` is never acquired on the WebRTC worker thread or audio
  capture thread.
- `UnregisterAudioProcessing` runs in `~PeerConnectionFactory()` before
  `peer_factory_` is released and before `rtc_runtime_` can stop its worker
  thread.
- `RustCapturePostProcessing::Process` runs on the capture thread; the Rust
  `CapturePostProcessor` implementation must remain lock-free, allocation-free,
  and non-blocking.

## Rebasing on Future LiveKit Upgrades

When upgrading `livekit` / `webrtc-sys`:

1. Check whether upstream `webrtc-sys` / `livekit` has added a public capture
   post-processing hook and software NS toggle. If so, drop this vendor copy
   and `[patch.crates-io]` entry in `core/Cargo.toml`.
2. Otherwise, replace this directory with the new crates.io `webrtc-sys` release
   (stripping the files listed above) and reapply the changes listed under
   "Files Added" and "Files Modified".
