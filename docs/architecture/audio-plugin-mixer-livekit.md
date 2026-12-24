# DAW Audio Plugin Mixer — LiveKit Pipeline Architecture

This document describes how NeoMumble's Audio Unit / AUv3 plugin rack (`MIXER_ARCHITECTURE.md`) maps onto Mumbo's **LiveKit Swift SDK v2** audio pipeline (`clients/apple/Sources/MumboLiveKit/`).

## Signal Flow

```text
Microphone (48 kHz)
  └─→ LiveKit Audio Capture (AEC / NS / AGC)
        └─→ [Insert 1: Input Track] AudioManager.shared.capturePostProcessingDelegate
              └─→ LiveKitAudioRackProcessor ("input")
                    └─→ MumboAudioUnitDSPChain
                          ├─ normalize [-32768, 32767] -> [-1.0, 1.0]
                          ├─ run active AU/AUv3 slots sequentially (stageGain applied)
                          ├─ clamp [-1.0, 1.0] -> [-32768, 32767]
                          └─ atomic RMS / peak meter update
        └─→ Opus Encoder ─→ LiveKit SFU (WebRTC)

LiveKit SFU (WebRTC) ─→ Opus Decoder ─→ Track Mix
  └─→ [Insert 2: Master Bus] AudioManager.shared.renderPreProcessingDelegate
        └─→ LiveKitAudioRackProcessor ("masterBus")
              └─→ MumboAudioUnitDSPChain
                    ├─ normalize [-32768, 32767] -> [-1.0, 1.0]
                    ├─ run active AU/AUv3 slots sequentially (stageGain applied)
                    ├─ clamp [-1.0, 1.0] -> [-32768, 32767]
                    └─ atomic RMS / peak meter update
        └─→ Speaker / Headphones
```

> **Per-user remote tracks**: `MumboTrackKey.remoteUser(identity)` is modeled in `MumboCore/AudioPluginPresets.swift` for future M3 integration once LiveKit exposes per-participant mutable render taps without altering SDK internals.

## Critical `LKAudioBuffer` Normalization Contract

Verified against `client-sdk-swift` `2.21.0` (`Sources/LiveKit/Convenience/AudioProcessing.swift`):

- `LKAudioBuffer.rawBuffer(forChannel: ch)` returns `UnsafeMutablePointer<Float>` containing **non-interleaved Float32 values scaled to the Int16 range `[-32768.0, 32767.0]`**, NOT normalized `[-1.0, 1.0]`.
- `MumboAudioUnitDSPChain` multiplies each incoming sample by `1.0 / 32768.0` into pre-allocated scratch buffers before calling each `AUAudioUnit`'s `renderBlock`.
- After the AU chain finishes and applies each slot's `stageGain`, outputs are clamped to `[-1.0, 1.0]` and multiplied by `32767.0` when written back in place.

Skipping this normalization causes massive clipping/distortion in every Audio Unit (EQ, compressor, limiter, reverb).

## Latency & Real-Time Buffer Characteristics

- **Target sample rate**: 48 kHz (configured dynamically from `audioProcessingInitialize(sampleRate:channels:)`).
- **Callback frame size**: ~480 frames (10 ms @ 48 kHz) from WebRTC's audio processing module.
- **Pre-allocated scratch buffers**: Non-interleaved `dryBuffers`/`wetBuffers` and `AudioBufferList` storage are allocated exclusively in `configure(...)` (minimum capacity 1,024 frames) — zero heap allocations occur inside steady-state `processInPlace(...)`.
- **Non-blocking lock**: Uses `os_unfair_lock_trylock` inside the real-time audio callback so a main-thread chain swap never stalls the audio thread.
- **Host target buffer preference**: `MumboPreferencesStore.pluginHostBufferFrames` defaults to `480` frames (10 ms), selectable between `240` (5 ms), `480` (10 ms), `960` (20 ms), and `1024`.

## Safety & Crash Recovery

1. **Sandbox-Safe Hosting (`MumboAudioUnitHostSecurity`)**: On macOS, only AUv3 (`AudioComponentFlags.isV3AudioUnit`) or `isSandboxSafe` Audio Units are discovered and instantiated (with `.loadOutOfProcess`).
2. **Auto-Bypass on Render Failure**: If any slot's `AURenderBlock` returns `status != noErr`, `MumboAudioUnitDSPChain` immediately marks that slot bypassed, lets dry audio pass through uninterrupted, and notifies `AudioPluginRackManager.handleAutoBypass(trackKey:pluginID:)` asynchronously off the audio thread.
3. **Zero-Latency Empty Bypass**: When a track has no active slots, `processInPlace` computes RMS/peak metering without modifying audio samples.
4. **Safe-Mode Startup Recovery (`MumboSafeModeRecoveryStore`)**: Before loading saved chains on startup, pending verification markers are recorded in `UserDefaults` and cleared once initialization completes. If a previous session terminated unexpectedly while plugins were active in a crash-candidate lifecycle state (`active` / `inactive`), the app prompts the user to start in Safe Mode (bypassing all AU DSP delegates).
5. **Audio Lifecycle & Teardown**:
   - The Welcome screen never activates microphone capture or attaches `capturePostProcessingDelegate` / `renderPreProcessingDelegate`.
   - `LiveKitVoiceTransport.connect(using:)` calls `LiveKitAudioRackBridge.shared.attachProcessors()` (skipped when Safe Mode is active).
   - `LiveKitVoiceTransport.disconnect()` and unexpected disconnects call `LiveKitAudioRackBridge.shared.detachProcessors()`, cleanly clearing both LiveKit delegates.

## Module Decoupling

- `MumboCore`: Pure Swift models (`MumboPluginSource`, `MumboTrackKey`, `MumboTrackPlugin`, `MumboAudioPluginChainPreset`, `MumboTrackChainPresetFile`, `MumboAudioRackMeterSnapshot`, `MumboSafeModeRecoveryStore`, `MumboPreferencesStore`, `MumboConnectionStats`) — zero `LiveKit` or `SwiftUI` imports.
- `MumboUI`: `AudioPluginRackManager`, decomposed `AudioPluginMixerView` / `AudioPluginPickerSheet` / `AudioPluginParameterSheet`, `PreferencesView`, `UserStatsView`, `ServerInfoView` — zero `LiveKit` imports; pushes active `[AVAudioUnit]` chains through closures.
- `MumboLiveKit`: `MumboAudioUnitDSPChain`, `LiveKitAudioRackProcessor`, `LiveKitAudioRackBridge`, `LiveKitVoiceTransport` — isolates all LiveKit v2 SDK types.
- `MumboApp`: Connects `AudioPluginRackManager` ↔ `LiveKitAudioRackBridge.shared`, hosts the macOS `Settings` scene, and presents the Safe Mode startup alert when needed.
