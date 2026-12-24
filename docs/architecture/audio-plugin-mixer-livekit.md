# DAW Audio Plugin Mixer — LiveKit Pipeline Architecture

This document describes how NeoMumble's Audio Unit / AUv3 plugin rack (`MIXER_ARCHITECTURE.md`) maps onto Mumbo's **LiveKit Swift SDK v2** audio pipeline (`clients/apple/Sources/MumboLiveKit/`), including the current 4-fixed-track hook architecture, real-time constraints, and Issue `#215` per-remote pre-mix DSP benchmark results (full decision record: [`ADR 0005`](../adr/0005-per-remote-audio-dsp-and-sidechain.md)).

## Signal Flow (Current 4-Fixed-Track Architecture)

```text
Microphone (48 kHz)
  └─→ LiveKit Audio Capture (WebRTC AEC3 / NS / AGC)
        └─→ [Hook 1: capturePostProcessingDelegate]
              └─→ LiveKitAudioRackProcessor ("input")
                    ├─→ inputChain ("input", MumboAudioUnitDSPChain)
                    │     ├─ normalize [-32768, 32767] -> [-1.0, 1.0]
                    │     ├─ run active AU/AUv3 slots sequentially (mix & stageGain)
                    │     ├─ sanitize NaN/±Inf, clamp [-1.0, 1.0] -> [-32768, 32767]
                    │     └─ hazard-pointer snapshot read (zero locks, zero allocs)
                    ├─→ inputGate (MumboInStreamAudioGate, single-pass RMS/peak)
                    └─→ [Optional non-mutating monitor tap]
                          └─→ sidetoneChain ("sidetone" / MON)
                                └─ processToMonitorScratch (never mutates uplink PCM)
        └─→ Opus Encoder ─→ LiveKit SFU (WebRTC)

LiveKit SFU (WebRTC) ─→ Opus Decoder ─→ WebRTC Internal Track Mix (NON-INTERCEPTABLE*)
  └─→ [Hook 2: renderPreProcessingDelegate]
        └─→ LiveKitAudioRackProcessor ("masterBus1")
              ├─→ masterBus1Chain ("masterBus1" / M1, MumboAudioUnitDSPChain)
              ├─→ masterBus2Chain ("masterBus2" / M2, chained serially after M1)
              └─→ lock-free atomic RMS / peak meter update
        └─→ WebRTC AEC3 Far-End Reference (ProcessReverseStream) ─→ Speaker / Headphones
```

```mermaid
flowchart LR
  Mic["Microphone (48 kHz)"] --> AEC["WebRTC Capture (AEC3/NS/AGC)"]
  AEC --> InHook["capturePostProcessingDelegate<br/>inputChain + inputGate"]
  InHook --> Opus["Opus Encoder → SFU"]
  InHook -. "non-mutating .audio send" .-> Mon["sidetoneChain (MON)<br/>monitor scratch only"]

  SFU["SFU → Opus Decode"] --> WMix["WebRTC Built-in Track Mix<br/>(no public mutable per-track hook)"]
  WMix --> MHook["renderPreProcessingDelegate<br/>masterBus1 (M1) → masterBus2 (M2)"]
  MHook --> Ref["AEC3 Reverse-Stream Ref"] --> Spk["Speaker / Headphones"]

  SFU -. "read-only observer only<br/>RemoteAudioTrack.add(audioRenderer:)" .-> Obs["AudioRenderer (meters/recording)"]
```

## Current Hook Limitations (`input`, `sidetone`, `masterBus1`, `masterBus2`)

Verified against `client-sdk-swift` `2.21.0` (`webrtc-xcframework` `150.7871.10`):

1. **No mutable per-remote-track hook**: `AudioManager.shared` exposes only two mutable `AudioCustomProcessingDelegate` hooks — `capturePostProcessingDelegate` (`input`) and `renderPreProcessingDelegate` (`masterBus1` → `masterBus2`, post-mix).
2. **`RemoteAudioTrack.add(audioRenderer:)` is read-only**: `AudioRenderer.render(pcmBuffer:)` explicitly documents that it is unsuitable for buffer modification and only observes decoded PCM alongside WebRTC's own playout.
3. **`RemoteAudioTrack.volume` blocks on WebRTC's signaling thread**: reading or writing `volume` (`0.0...10.0`) calls `mediaTrack.blocking { ... }`, making it unsafe on real-time audio or low-latency UI paths.
4. **Master Bus anti-comb-filter invariant**: `MumboTrackSendRouter.effectiveMixableAudioSends(for:routes:)` always returns empty for `masterBus1`/`masterBus2` so upstream `.audio` sends are never double-mixed into the already-mixed render output. Sidechain sends (`.sidechain`) are tracked separately without adding audible energy.
5. **Pre-fader cross-track routing**: `MumboTrackKey.remoteUser(identity)` is modeled in `MumboCore/AudioPluginPresets.swift` for future expansion, and `MumboTrackChainPresetFile` defaults to `version: 2` (auto-migrating legacy `"masterBus"` → `"masterBus1"`). However, active production DSP currently executes on the 4 fixed tracks only.

## Critical `LKAudioBuffer` Normalization Contract

Verified against `client-sdk-swift` `2.21.0` (`Sources/LiveKit/Convenience/AudioProcessing.swift`):

- `LKAudioBuffer.rawBuffer(forChannel: ch)` returns `UnsafeMutablePointer<Float>` containing **non-interleaved Float32 values scaled to the Int16 range `[-32768.0, 32767.0]`**, NOT normalized `[-1.0, 1.0]`.
- `MumboAudioUnitDSPChain` multiplies each incoming sample by `1.0 / 32768.0` (`MumboAudioDSPHelpers.int16ToUnit`) into pre-allocated scratch buffers before calling each `AUAudioUnit`'s `renderBlock`.
- After the AU chain finishes, applies dry/wet `mix` and each slot's `stageGain`, sanitizes NaN/±Inf to `0.0`, clamps outputs to `[-1.0, 1.0]`, and multiplies by `32767.0` (`MumboAudioDSPHelpers.unitToInt16`) when writing back in place.

Skipping this normalization causes massive clipping/distortion in every Audio Unit (EQ, compressor, limiter, reverb).

## Latency, Real-Time Guarantees & Offline Benchmark (`#215`)

- **Target sample rate**: 48 kHz (configured dynamically from `audioProcessingInitialize(sampleRate:channels:)`).
- **Callback frame size**: ~480 frames (10 ms @ 48 kHz) from WebRTC's audio processing module.
- **Pre-allocated scratch buffers**: Non-interleaved `dryChannelPtrs`/`wetChannelPtrs` and `AudioBufferList` storage are allocated once (minimum capacity 1,024 frames) — zero heap allocations occur inside steady-state `processInPlace(...)`.
- **Truly lock-free audio thread**: `MumboAudioUnitDSPChain` and `LiveKitAudioRackProcessor` use [`MumboLockFreeSnapshotSlot`](../../clients/apple/Sources/MumboCore/LockFreeAudioDSP.swift) hazard pointers and `MumboLockFreeAtomics` (zero `NSLock`, zero `os_unfair_lock`, zero ObjC messaging on the audio thread). Control-thread `NSLock` is strictly isolated from audio callbacks, and retired snapshots are reclaimed on a 100 ms `.utility` `DispatchSourceTimer`.
- **Host target buffer preference**: `MumboPreferencesStore.pluginHostBufferFrames` defaults to `480` frames (10 ms), selectable between `240` (5 ms), `480` (10 ms), `960` (20 ms), and `1024`.

### Issue `#215` Offline Prototype Benchmark (8 Speakers, 48 kHz / 480-Frame = 10,000 µs Budget)

Reproducible via `clients/apple/Tests/MumboCoreTests/PerRemotePreMixDSPBenchmarkTests.swift` (zero `LiveKit`/`SwiftUI`/`AVFoundation` imports; measured on Apple M5 Max, 18 cores, 48 GB RAM, macOS 27.3.1, Swift 6.4.4, 200 warmup + 2,000 measured blocks):

| Build Config | Pipeline Variant | Mean (µs) | P50 (µs) | P95 (µs) | P99 (µs) | Max (µs) | P99 % of 10 ms |
| --- | --- | ---: | ---: | ---: | ---: | ---: | ---: |
| **Debug** (`-Onone`) | **Option A**: 8× remote DSP (gain + 2-band biquad EQ + sidechain comp) + mix + Int16 pack | 986.68 | 945.21 | 1,255.71 | 1,572.04 | 4,658.79 | **15.72%** |
| **Debug** (`-Onone`) | **Option B**: 1× `masterBus` DSP + `input` sidechain ducking | 122.02 | 116.83 | 147.12 | 176.29 | 327.33 | **1.76%** |
| **Release** (`-O`, quiet) | **Option A**: 8× remote DSP + pre-fader sidechain + mix + Int16 pack | 50.42 | 48.25 | 64.71 | 78.33 | 160.12 | **0.78%** |
| **Release** (`-O`, quiet) | **Option B**: 1× `masterBus` DSP + `input` sidechain ducking | 6.09 | 5.96 | 6.25 | 8.21 | 72.54 | **0.08%** |
| *Release (`-O`, contended)\** | *Option A (during parallel build load)* | *373.40* | *56.67* | *1,529.38* | *3,609.62* | *29,759.75* | *36.10%* |
| *Release (`-O`, contended)\** | *Option B (during parallel build load)* | *6.20* | *5.83* | *6.08* | *15.21* | *74.54* | *0.15%* |

*\*Demonstrates non-real-time thread scheduling jitter under heavy CPU contention.*

**Key takeaway**: Pure built-in DSP math for 8 remote tracks consumes **< 0.8% of the 10 ms budget** in Release. The real blockers for full per-remote-track AUv3 processing are **(1)** lack of a mutable pre-mix hook in LiveKit Swift SDK v2.21.0, **(2)** WebRTC AEC3 far-end reference misalignment if bypassing built-in ADM playout, and **(3)** out-of-process AUv3 XPC/IPC latency scaling across 8×N slots. See [`ADR 0005`](../adr/0005-per-remote-audio-dsp-and-sidechain.md) for the phased Option B (MVP) → Option A (gated pro/desktop built-in DSP) decision.

## Safety & Crash Recovery

1. **Sandbox-Safe Hosting (`MumboAudioUnitHostSecurity`)**: On macOS, only AUv3 (`AudioComponentFlags.isV3AudioUnit`) or `isSandboxSafe` Audio Units are discovered and instantiated (with `.loadOutOfProcess`).
2. **Auto-Bypass on Render Failure & Non-Finite Output**: If any slot's `AURenderBlock` returns `status != noErr` or produces repeated non-finite (`NaN`/`±Inf`) samples, `MumboAudioUnitDSPChain` atomically marks that slot bypassed, lets dry audio pass through uninterrupted, and drains notifications off the audio thread.
3. **Zero-Latency Empty Bypass**: When a track has no active slots, `processInPlace` computes RMS/peak metering without modifying audio samples.
4. **Safe-Mode Startup Recovery (`MumboSafeModeRecoveryStore`)**: Before loading saved chains on startup, pending verification markers are recorded in `UserDefaults` and cleared once initialization completes. If a previous session terminated unexpectedly while plugins were active in a crash-candidate lifecycle state (`active` / `inactive`), the app prompts the user to start in Safe Mode (bypassing all AU DSP delegates).
5. **Audio Lifecycle & Teardown**:
   - The Welcome screen never activates microphone capture or attaches `capturePostProcessingDelegate` / `renderPreProcessingDelegate`.
   - `LiveKitVoiceTransport.connect(using:)` calls `LiveKitAudioRackBridge.shared.attachProcessors()` (skipped when Safe Mode is active).
   - `LiveKitVoiceTransport.disconnect()` and unexpected disconnects call `LiveKitAudioRackBridge.shared.detachProcessors()`, cleanly clearing both LiveKit delegates and resetting cached meters.

## Module Decoupling

- `MumboCore`: Pure Swift models & lock-free primitives (`MumboPluginSource`, `MumboTrackKey`, `TrackSendRoute`, `MumboTrackSendRouter`, `MumboTrackPlugin`, `MumboAudioPluginChainPreset`, `MumboTrackChainPresetFile` v2, `MumboAudioRackMeterSnapshot`, `MumboSafeModeRecoveryStore`, `MumboLockFreeAtomics`, `MumboLockFreeSnapshotSlot`, `MumboAudioDSPHelpers`) — zero `LiveKit` or `SwiftUI` imports.
- `MumboUI`: `AudioPluginRackManager`, decomposed `AudioPluginMixerView` / `AudioPluginPickerSheet` / `AudioPluginParameterSheet`, `PreferencesView`, `UserStatsView`, `ServerInfoView` — zero `LiveKit` imports; pushes active `[AVAudioUnit]` chains through closures.
- `MumboLiveKit`: `MumboAudioUnitDSPChain`, `LiveKitAudioRackProcessor`, `LiveKitAudioRackBridge`, `LiveKitVoiceTransport` — isolates all LiveKit v2 SDK types.
- `MumboApp`: Connects `AudioPluginRackManager` ↔ `LiveKitAudioRackBridge.shared`, hosts the macOS `Settings` scene, and presents the Safe Mode startup alert when needed.
