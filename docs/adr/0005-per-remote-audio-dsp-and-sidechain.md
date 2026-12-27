# ADR 0005: Per-Remote-Track Pre-Mix PCM DSP, Sidechain Routing, and WebRTC AEC Alignment

- **Status**: Proposed
- **Date**: 2026-12-25
- **Tracking**: `#215` (Part of `#201`, `#18`; Related: `#29`, `#4`, `#32`, [`ADR 0001`](0001-livekit-backend.md), [`ADR 0002`](0002-native-client-sdks.md), [`ADR 0004`](0004-cross-channel-audio.md))

---

## 1. Context & Problem Statement

In **NeoMumble** (`HOTXIANG/mumble-iphoneos`), the client decodes every remote participant's Opus stream individually inside MumbleKit before mixing (`MKAudioOutputUser` / `MKAudioRemoteTrackRack.swift`, `docs/superpowers/specs/2026-03-23-sidechain-routing-design.md`). This gives NeoMumble two differentiating DAW capabilities:

1. **Per-remote pre-mix PCM DSP (`remoteUser:<userHash>`)**: insert EQ, dynamics, or AU plugins on an individual speaker before summing into the dual Master Buses (`M1` / `M2`).
2. **Pre-fader cross-track sidechain**: feed a lock-free envelope/PCM buffer from any upstream track (e.g., local microphone or another speaker) into a downstream compressor/ducker (e.g., ducking Lee's voice whenever you speak).

In **Mumbo**, media transport moved to **LiveKit SFU** + **LiveKit Swift SDK v2** (`client-sdk-swift` `2.21.0`, wrapping `webrtc-xcframework` `150.7871.10`). Unlike MumbleKit, LiveKit's WebRTC Audio Device Module (ADM) owns Opus decode, jitter buffering, mixing, playout, and WebRTC AEC3 far-end reference alignment internally.

### Verified LiveKit Swift SDK v2.21.0 API Findings

Direct inspection of `client-sdk-swift` `2.21.0` (`revision d7fa66c27009e15b04ccec7807fbd928a2e473ff`) and `webrtc-xcframework` `150.7871.10` (`revision 0aeab84526aa1ab982ecf67378a3b4ef967b8fbe`) establishes four hard facts:

| API Surface | Verified Source Location | Exact Capability & Limitation |
| --- | --- | --- |
| `AudioManager.shared.capturePostProcessingDelegate` | `Sources/LiveKit/Audio/Manager/AudioManager.swift:215` → `RTC.audioProcessingModule.capturePostProcessingDelegate` | **Global mutable hook** for local mic capture post-AEC/NS/AGC, pre-Opus encode. `LKAudioBuffer.rawBuffer(forChannel:)` provides non-interleaved `Float32` in Int16 scale `[-32768, 32767]`. |
| `AudioManager.shared.renderPreProcessingDelegate` | `Sources/LiveKit/Audio/Manager/AudioManager.swift:226` → `RTC.audioProcessingModule.renderPreProcessingDelegate` | **Global mutable hook** on the **already-mixed** WebRTC render stream before speaker playout and AEC reference feed. Cannot isolate individual `RemoteAudioTrack`s. |
| `RemoteAudioTrack.add(audioRenderer:)` / `AudioRenderer.render(pcmBuffer:)` | `Sources/LiveKit/Track/Remote/RemoteAudioTrack.swift:71`, `Sources/LiveKit/Protocols/AudioRenderer.swift:22-27`, `RTCAudioRenderer.h` | **Read-only observer** per remote track. Official SDK docstring explicitly warns: *"AudioRenderer is not suitable for buffer modification. If you need to modify the buffer, use `AudioCustomProcessingDelegate` instead."* |
| `RemoteAudioTrack.volume` | `Sources/LiveKit/Track/Remote/RemoteAudioTrack.swift:36-42` | Only scalar gain `0.0...10.0`. Both getter and setter call `mediaTrack.blocking { ... }`, **blocking the caller thread on WebRTC's signaling thread** — unsafe on audio/UI hot paths. |
| `AudioManager.shared.setManualRenderingMode(_:)` & `mixer.capture(appAudio:)` | `Sources/LiveKit/Audio/Manager/AudioManager.swift:413-418`, `MixerEngineObserver.swift:336` | Controls manual **capture** rendering/injection into WebRTC (`appAudio`), NOT per-remote-track mutable playout or AEC far-end reference injection. |
| `AudioCustomProcessingDelegate` (`RTCAudioCustomProcessingDelegate`) | `Headers/RTCAudioCustomProcessingDelegate.h:25-51` | Only three lifecycle methods: `audioProcessingInitialize(sampleRate:channels:)`, `audioProcessingProcess(audioBuffer:)`, `audioProcessingRelease()`. Scoped to the two global APM hooks only. |

**Conclusion from API audit**: Stock LiveKit Swift SDK `2.21.0` exposes **no** public mutable per-`RemoteAudioTrack` PCM hook before WebRTC's internal mixer.

---

## 2. Offline Prototype Benchmark Results

To separate **pure DSP compute cost** from **SDK/IPC/AEC integration cost**, an offline, zero-lock, zero-`LiveKit`/zero-`SwiftUI`/zero-`AVFoundation` prototype was implemented in [`clients/apple/Tests/MumboCoreTests/PerRemotePreMixDSPBenchmarkTests.swift`](../../clients/apple/Tests/MumboCoreTests/PerRemotePreMixDSPBenchmarkTests.swift).

### Test Harness & Workload

- **Host**: Apple M5 Max (18 cores, 48 GB RAM), macOS 27.3.1 (26C91), Apple Swift 6.4.4 (`arm64-apple-macosx27.3.0`).
- **Block geometry**: 48 kHz, **480 frames / block (10,000 µs real-time budget)**, stereo non-interleaved `Float32`.
- **Iterations**: 200 warmup blocks + 2,000 measured blocks (20 seconds of audio).
- **Concurrency primitives**: Reuses production [`MumboLockFreeAtomics`](../../clients/apple/Sources/MumboCore/LockFreeAudioDSP.swift) and [`MumboLockFreeSnapshotSlot`](../../clients/apple/Sources/MumboCore/LockFreeAudioDSP.swift) hazard-pointer slot reclamation (zero locks, zero heap allocations in callback loop).
- **Option A workload**: 8 concurrent remote stereo tracks, each running:
  1. Pre-fader RMS envelope detection + atomic publish to fixed 9-slot `PrototypeSidechainPool` (slot `0` = local `input`, slots `1..8` = remote tracks).
  2. External pre-fader sidechain detector read (local mic ducking every remote track).
  3. 2-band Direct Form II Transposed biquad EQ (80 Hz HPF + 3 kHz peaking EQ).
  4. Feed-forward sample-smoothed compressor / ducker + click-free attach/detach gain ramp (128 frames).
  5. Stereo summation into Master Bus + `[-1.0, 1.0]` sanitization + Int16 scaling (`[-32768, 32767]`).
- **Option B workload**: Single post-mix stereo Master Bus running the exact same DSP chain with `input -> masterBus` pre-fader sidechain ducking.

### Measured Callback Latency (48 kHz / 480-Frame = 10,000 µs Budget)

| Build Config | Candidate | Mean (µs) | P50 (µs) | P95 (µs) | P99 (µs) | Max (µs) | P99 Budget % |
| --- | --- | ---: | ---: | ---: | ---: | ---: | ---: |
| **Debug** (`-Onone`) | **Option A** (8× remote DSP + sidechain + mix) | 986.68 | 945.21 | 1,255.71 | 1,572.04 | 4,658.79 | **15.72%** |
| **Debug** (`-Onone`) | **Option B** (1× `masterBus` DSP + `input` sidechain) | 122.02 | 116.83 | 147.12 | 176.29 | 327.33 | **1.76%** |
| **Release** (`-O`, quiet) | **Option A** (8× remote DSP + sidechain + mix) | 50.42 | 48.25 | 64.71 | 78.33 | 160.12 | **0.78%** |
| **Release** (`-O`, quiet) | **Option B** (1× `masterBus` DSP + `input` sidechain) | 6.09 | 5.96 | 6.25 | 8.21 | 72.54 | **0.08%** |
| *Release (`-O`, contended run)*\* | *Option A (under parallel build load)* | *373.40* | *56.67* | *1,529.38* | *3,609.62* | *29,759.75* | *36.10%* |
| *Release (`-O`, contended run)*\* | *Option B (under parallel build load)* | *6.20* | *5.83* | *6.08* | *15.21* | *74.54* | *0.15%* |

*\*Recorded during the initial run while parallel background compilation competed for CPU cores. Illustrates real-world OS scheduling jitter on non-real-time threads (without `MACH_TIME_CONSTRAINT_POLICY`).*

### Functional Safety & Determinism Checks (All Passing)

- **Sidechain ducking accuracy**: With quiet key (`0.0`), gain stays at `1.00 ± 0.01`; with active local mic key (`0.5` RMS, threshold `0.05`, ratio `6:1`), attenuation exceeds `10 dB` (theoretical ~16.7 dB); releases cleanly back above `0.90` once key drops to silence.
- **Click-free churn ramping**: Abrupt detach (`targetActive: true -> false`) ramps smoothly across 128 frames with max sample-to-sample step `< 0.02` (eliminates full-scale clicks/pops).
- **Concurrent join/leave/re-subscribe safety**: 300 rapid control-thread `publish()` mutations overlapping continuous `userInteractive` audio-thread reads produce zero crashes, zero NaN/±Inf samples, and `retiredCount == 0` after deferred hazard-pointer reclamation.
- **Added algorithmic buffering delay (pure DSP prototype)**:
  - **Option B**: **0.0 ms** extra buffering (executes strictly in-place inside WebRTC's existing 10 ms render callback).
  - **Option A** (built-in DSP, ideal synchronized pull): **0.0–10.0 ms** (1 jitter/alignment frame to align asynchronous `AudioRenderer` callbacks across $N$ remote tracks; real-world `AVAudioEngine` / `AVAudioPlayerNode` scheduling adds **10–40 ms** extra latency).

### Important Caveat: Pure DSP vs Out-of-Process AUv3 Hosting

The **48.25 µs P50** figure measures **in-process built-in DSP only** (gain, 2 biquads, compressor). In production, hosting **third-party out-of-process AUv3 plugins** (`.loadOutOfProcess` on macOS, mandatory on iOS) adds XPC/Mach IPC context switches per slot per 10 ms callback:
- Typical sandboxed AUv3 overhead: ~100–500 µs/instance (higher under thermal throttling on iOS).
- 8 concurrent speakers × 2–3 AUv3 inserts each = **1.6–12 ms**, rapidly exceeding the 10 ms real-time budget and causing audible dropouts/XRUNs, independent of Mumbo's own DSP code.

---

## 3. Candidate Architecture Evaluation (Options A, B, C)

| Dimension | Option A: Per-`RemoteAudioTrack` `AudioRenderer` + Local Mixer Graph + AEC Re-Feed | Option B: Keep LiveKit Built-in Mixer + 4 Fixed Tracks (`input`/`sidetone`/`masterBus1`/`masterBus2`) + `input -> masterBus` Sidechain | Option C: SDK / WebRTC Fork Hook (`client-sdk-swift` + `webrtc-xcframework`) |
| --- | --- | --- | --- |
| **Per-remote mutable DSP** | Yes (mute built-in playout, mix locally) | **No** (global post-mix `masterBus1`/`masterBus2` only) | Yes (pre-mix mutable hook inside WebRTC `AudioMixer` / `NetEq` output) |
| **Cross-user sidechain** | Arbitrary `remote:X -> remote:Y` & `input -> remote:Y` | `input -> masterBus1/2` ducking & `input -> sidetone` monitor tap | Arbitrary `remote:X -> remote:Y` & `input -> remote:Y` |
| **Pure DSP latency (Release P50 / P99, 8 speakers)** | **48.25 µs / 78.33 µs** (0.78% of 10 ms) | **5.96 µs / 8.21 µs** (0.08% of 10 ms) | ~48 µs / ~78 µs (in-callback, zero extra thread hop) |
| **Extra E2E audio latency** | **+10–40 ms** (ring-buffer alignment across async `AudioRenderer`s + `AVAudioEngine` playout) | **0 ms** (in-place inside WebRTC 10 ms callback) | **0 ms** (in-place inside WebRTC mixer before playout) |
| **WebRTC AEC3 / ERLE echo risk** | **CRITICAL / HIGH** — bypassing built-in ADM playout detaches speaker audio from WebRTC's far-end reference clock (`ProcessReverseStream`). Clock drift, variable `AVAudioPlayerNode` buffer lag, or double-playout destroys ERLE, causing echo leakage, howling, or aggressive double-talk suppression. | **LOW (Preserved)** — `renderPreProcessingDelegate` runs **before** WebRTC's speaker playout & AEC reverse-stream reference, so AEC3 sees the exact processed signal emitted by the speaker. | **MEDIUM** — if hook runs **upstream** of `AudioMixer` → `ProcessReverseStream`, AEC3 remains intact; however, any long stall/AUv3 IPC jitter inside WebRTC's mixer thread risks audio underruns and AEC convergence resets. |
| **LiveKit SDK / Fork maintenance** | Zero fork, high app-layer complexity (custom drift-compensating mixer + mute hacks) | **Zero fork, minimal complexity** (reuses current `LiveKitAudioRackBridge`) | **VERY HIGH** — requires maintaining custom forks of `webrtc-xcframework` **and** `client-sdk-swift`, plus corresponding Android/Rust/Web forks to stay cross-platform. |
| **ADR-0001 compliance** | Compliant (app-layer only) | **Fully compliant** | Requires formal ADR-0001 fork approval (violates minimal-fork preference unless justified) |
| **iOS AUv3 / thermal / background risk** | **HIGH** — strict iOS Jetsam memory limits (~1.5–2 GB total, lower per AUv3 extension process), out-of-process XPC latency, `AVAudioSession` contention with LiveKit's ADM. | **LOW** — capped at 4 fixed tracks, predictable memory & XPC overhead. | **HIGH** — same iOS AUv3 XPC limits inside WebRTC real-time thread; high crash/watchdog risk on slow third-party plugins. |
| **Cross-platform parity (Windows/Linux via `mumbo-voice`, Android, Web)** | **Hard** — Swift `AVAudioEngine` mixer cannot be shared; Windows/Linux (`mumbo-voice` + Rust) would need an independent custom mixer + AEC loop. | **Clean** — 4 fixed tracks (`input`, `sidetone`, `masterBus1`, `masterBus2`) + built-in ducking map uniformly to `AudioProcessorOptions` (Android), WebAudio (`clients/web`), and `mumbo-voice` DSP (Windows/Linux). | **Very Hard** — forces separate WebRTC binary builds on Apple, Android, Rust (`libwebrtc-sys`), and browser WebRTC (impossible for stock browsers on Web!). |

### Detailed WebRTC AEC3 / Speakerphone Risk Analysis

*Honest scope note*: **Hardware speakerphone acoustic ERLE measurements (macOS + iOS physical devices) have NOT yet been executed in this offline Spike PR** because this CI/sandbox run has no acoustic test rig. The risks below are derived from the verified `client-sdk-swift` `2.21.0` / WebRTC `150.7871.10` pipeline structure and must be validated on physical hardware before promoting Option A past prototype:

1. **Option B (Recommended MVP)**: `renderPreProcessingDelegate` executes upstream of WebRTC's `ProcessReverseStream` and OS playout. The AEC3 adaptive filter receives the exact same processed PCM (including EQ, compression, and `input -> masterBus` ducking) that drives the speaker. Provided total callback time stays well under 10 ms (measured **8.21 µs P99** in Release for built-in DSP) and no non-linear/time-varying delay is introduced (no AU delay compensation buffers), **ERLE is preserved**.
2. **Option A (High Risk)**: Setting `RemoteAudioTrack.volume = 0` and playing custom-mixed PCM through a separate `AVAudioEngine` creates two independent audio graphs unless WebRTC's playout is completely bypassed. Without sample-accurate far-end reference injection into WebRTC's AEC3, echo cancellation degenerates to **0 dB ERLE** (full acoustic loopback) on loudspeaker mode. Even Apple's hardware Voice Processing I/O (`VP-IO`) only protects signals routed through the same `AVAudioEngine` VoiceProcessing graph, which LiveKit's ADM already owns.
3. **Option C (Medium Risk)**: Placing the hook pre-mix inside WebRTC's `AudioMixer` preserves AEC3 timing **only** if all per-track DSP finishes deterministically within the shared 10 ms render deadline (no blocking IPC, no unbounded AUv3 plugin count).

---

## 4. Decision & Phased Recommendation

**Decision**: Adopt a **two-phase strategy — Option B for MVP / Production Baseline, with Option A deferred behind an explicit hardware-AEC prototype gate for Pro/Desktop Built-in DSP. Do NOT fork `webrtc-xcframework` / `mumbo-org/livekit` (Option C rejected for now).**

### Phase 1 — MVP (Immediate, Current Branch Baseline) → **Option B**

1. Keep LiveKit's built-in ADM mixing and AEC3 pipeline untouched (`capturePostProcessingDelegate` + `renderPreProcessingDelegate`).
2. Standardize on the **4 fixed DAW tracks** already implemented in `MumboCore` / `MumboLiveKit`:
   - `input` (pre-encode local mic + `MumboInStreamAudioGate`)
   - `sidetone` (`MON`, non-mutating local monitor tap fed by `input` `.audio` send)
   - `masterBus1` (`M1`, post-mix output bus 1)
   - `masterBus2` (`M2`, post-mix output bus 2 chained serially after `M1`)
3. Deliver the highest-value NeoMumble sidechain workflow inside Option B: **pre-fader `input -> masterBus1/2` built-in ducking** (lock-free atomic RMS envelope published from `inputProcessor` to `masterBusProcessor`, **0 ms** extra latency, preserves AEC3, ~6 µs P50 overhead).
4. Enforce **strict zero-lock invariants** (`MumboLockFreeSnapshotSlot` hazard pointers, zero `os_unfair_lock`, zero heap allocation on audio thread) and keep `MumboTrackSendRouter` anti-comb-filter rules (Master Buses never re-mix upstream `.audio` sends).
5. Preserve `MumboTrackKey.remoteUser(identity)` as a **modeled but gated** track type in `MumboCore` so future preset schemas remain forward-compatible without misleading UI promises.

### Phase 2 — Pro / Desktop Built-In DSP (Gated on Hardware AEC Spike) → **Re-Evaluate Option A (macOS/Desktop First) or Upstream LiveKit Hook**

1. **Trigger condition**: User demand confirms per-speaker EQ/ducking beyond global `input -> masterBus` ducking.
2. **Preferred implementation constraint**: Start with **zero-IPC built-in DSP** (gain, HPF, 3-band EQ, sidechain ducker — proven at **48 µs P50 / 0.78% budget** for 8 speakers) rather than 8× out-of-process AUv3/VST3 instances.
3. **Mandatory exit gate before shipping Option A**:
   - Physical **macOS & iOS loudspeaker AEC test** measuring ERLE, double-talk clipping, and howling with `isVoiceProcessingBypassed == false`.
   - Zero-click join/leave/re-subscribe verification against real WebRTC jitter & packet loss.
   - Verify whether upstream `livekit/client-sdk-swift` adds a pre-mix mutable hook or far-end AEC reference API before resorting to Option C.
4. **Hard platform cap (if shipped)**:
   - macOS / Windows / Linux desktop: max **8** active per-remote DSP slots (built-in DSP); out-of-process AUv3/VST3 capped at **2–4** simultaneous remote tracks with automatic CPU-overload bypass.
   - iOS: restrict third-party AUv3 to the **4 fixed tracks** only; per-remote slots limited to lightweight built-in DSP (or disabled when memory pressure / thermal state >= `.serious`).

### Why Option C Is Rejected Now

- Violates the minimal-fork boundary of [`ADR 0001`](0001-livekit-backend.md) and multiplies rebase cost across `webrtc-xcframework`, `client-sdk-swift`, `livekit-ffi`/Rust (`mumbo-voice`), and Android.
- **Cannot work on stock Web browsers** (`clients/web`), guaranteeing permanent feature fragmentation.
- Re-evaluating upstream contribution (an optional pre-mix mutable observer PR to `livekit/client-sdk-swift`) is strictly preferred over maintaining a private fork.

---

## 5. Interface Boundary with Cross-Platform Preset Schema v2 (`#29`)

To keep [`#29`](https://github.com/mumbo-org/mumbo/issues/29) and `clients/apple/Sources/MumboCore/AudioPluginPresets.swift` (`MumboTrackChainPresetFile`, currently `version: 2`) decoupled from this audio-graph decision:

1. **Canonical track keys**: Keep `input`, `sidetone`, `masterBus1`, `masterBus2` (auto-migrating legacy `"masterBus"` → `"masterBus1"`), and reserve `"remote:<identity>"` for optional per-user tracks.
2. **Sidechain descriptor separation**: Store `TrackSendRoute` (`sourceKey`, `destinationKey`, `mode: "audio" | "sidechain"`, `gain`) independently from platform-specific plugin binaries (`au:<type>:<subtype>:<mfr>` / VST3 / CLAP). Built-in DSP nodes (HPF, peaking EQ, ducker) should use platform-agnostic type IDs (`builtin.eq`, `builtin.ducker`) so presets remain portable across Apple, Windows, Linux, Android, and Web.
3. **Graceful degradation contract**: When a preset references `remote:<identity>` plugins or `remote:A -> remote:B` sidechain routes on a runtime operating in Option B mode, the loader **preserves the persisted data intact** (never silently deletes user configs) and marks those routes/slots `inactive_unsupported_pipeline` in UI/MCP diagnostics.
4. **No `userHash` coupling**: Key remote tracks strictly by Mumbo/LiveKit participant `identity` (UTF-8 string), never MumbleKit certificate `userHash` or raw `UInt64` session IDs.

---

## 6. Explicit Non-Goals & Rollback Path

### Non-Goals of This ADR / Spike

- Does **not** refactor `LiveKitVoiceTransport` or replace LiveKit's production audio rendering engine.
- Does **not** implement Windows/Linux VST3/CLAP plugin hosts.
- Does **not** modify `mumbo-org/livekit` SFU or fork `webrtc-xcframework`.
- Does **not** claim acoustic speakerphone ERLE pass/fail without physical macOS/iOS rig measurements.

### Rollback Path

- Option B reuses the existing `LiveKitAudioRackBridge` attach/detach lifecycle and `MumboSafeModeRecoveryStore`. If any future sidechain or DSP update causes glitches or AEC degradation:
  1. Toggle **Safe Mode** (detaches both `capturePostProcessingDelegate` and `renderPreProcessingDelegate`, returning to stock LiveKit ADM audio in one call).
  2. Or disable the `input -> masterBus` sidechain atomic flag (`sendGain = 0`) with zero audio-thread restart or reconnect.

---

## 7. Follow-Up Implementation Issue Breakdown

| # | Suggested Sub-Issue | Phase | Scope & Exit Criteria |
| --- | --- | --- | --- |
| 1 | `feat(apple): wire lock-free pre-fader input->masterBus ducking sidechain` | Phase 1 (MVP) | Publish pre-fader atomic RMS from `inputProcessor` into `LiveKitAudioRackBridge` and drive optional built-in ducker on `masterBus1`/`masterBus2` (Option B). Zero extra latency, unit tests + live loudspeaker AEC check. |
| 2 | `feat(apple,ios): real-device loudspeaker AEC/ERLE verification harness` | Phase 1 / Gate | Run macOS + iOS physical-device double-talk & speakerphone tests comparing stock LiveKit vs Option B (with ducking) vs Option A prototype; attach ERLE / CPU / thermal logs before approving Phase 2. |
| 3 | `feat(protocol,core): cross-platform built-in DSP node schema v2` | Phase 1–2 | Define platform-agnostic `builtin.eq` / `builtin.gate` / `builtin.ducker` schemas in `protocol/` & `core/crates/mumbo-core` for parity with Android, Windows/Linux (`mumbo-voice`), and Web (`#29`). |
| 4 | `spike(livekit): evaluate upstream pre-mix mutable hook RFC on client-sdk-swift` | Phase 2 (Optional) | Investigate upstreaming a minimal pre-mix callback + far-end reference invariant before considering any private Option C fork. |
| 5 | `feat(apple): macOS-only built-in per-remote EQ/ducker rack (gated by #2)` | Phase 2 (Gated) | Only after sub-issue #2 passes AEC/ERLE gate: implement zero-IPC built-in DSP for up to 8 `remote:<identity>` slots on macOS desktop with click-free ramping and Safe Mode fallback. |

---

## 8. References

- Offline prototype & benchmark: [`clients/apple/Tests/MumboCoreTests/PerRemotePreMixDSPBenchmarkTests.swift`](../../clients/apple/Tests/MumboCoreTests/PerRemotePreMixDSPBenchmarkTests.swift)
- Production lock-free primitives: [`clients/apple/Sources/MumboCore/LockFreeAudioDSP.swift`](../../clients/apple/Sources/MumboCore/LockFreeAudioDSP.swift)
- Current 4-track LiveKit bridge: [`clients/apple/Sources/MumboLiveKit/LiveKitAudioRackProcessor.swift`](../../clients/apple/Sources/MumboLiveKit/LiveKitAudioRackProcessor.swift)
- Preset schema v2 & `TrackSendRoute`: [`clients/apple/Sources/MumboCore/AudioPluginPresets.swift`](../../clients/apple/Sources/MumboCore/AudioPluginPresets.swift)
- Architecture overview: [`docs/architecture/audio-plugin-mixer-livekit.md`](../architecture/audio-plugin-mixer-livekit.md)
- LiveKit official roadmap: [`docs/architecture/livekit-official-roadmap.md`](../architecture/livekit-official-roadmap.md)
- Related ADRs: [`0001-livekit-backend.md`](0001-livekit-backend.md), [`0002-native-client-sdks.md`](0002-native-client-sdks.md), [`0004-cross-channel-audio.md`](0004-cross-channel-audio.md)

---

## 9. Phase 2 Verification Gate Report (`#319`)

### Gate Criteria (`MumboCustomAudioIOGate`)

The experimental per-remote custom renderer (Option A) remains **disabled by default** (`MumboCustomAudioIOGate.defaultCustomRendererEnabled == false`) until a real physical-device loudspeaker acoustic rig report satisfies **all** of the following:

1. `hardwareDeviceVerified == true` (physical macOS + iOS dual-device loudspeaker run; offline synthetic tests explicitly cannot unlock the gate).
2. `erleDB >= 15.0 dB` (`10 * log10(P_echo / P_residual)`).
3. `howlingDetected == false` (no runaway trailing block RMS growth).
4. `p99BudgetPercent <= 25.0%` (`<= 2,500 µs` of the 10,000 µs 48 kHz / 480-frame budget).
5. `doubleTalkClipRatio <= 0.01` (`<= 1%` clipped/non-finite samples during double-talk).

### Measured Production Pool Callback Latency (`MumboPerRemoteDSPTrackPool`, 48 kHz / 480 Frames)

Measured via [`clients/apple/Tests/MumboCoreTests/PerRemoteAudioDSPAndChannelMappingTests.swift`](../../clients/apple/Tests/MumboCoreTests/PerRemoteAudioDSPAndChannelMappingTests.swift) (100 warmup + 1,000 measured blocks, 8 concurrent `remote:<identity>` stereo tracks with biquad HPF + peaking EQ + pre-fader sidechain ducker + click-free join/leave ramp + stereo mix, zero locks / zero heap allocation):

| Build Config | Workload | Mean (µs) | P50 (µs) | P95 (µs) | P99 (µs) | Max (µs) | P99 Budget % |
| --- | --- | ---: | ---: | ---: | ---: | ---: | ---: |
| **Release (`-O`)** | `MumboPerRemoteDSPTrackPool` (8× built-in DSP + sidechain + mix) | 32.48 | 31.88 | 36.21 | **40.54** | 69.04 | **0.41%** |
| **Debug (`-Onone`)**\*\* | `MumboPerRemoteDSPTrackPool` (8× built-in DSP + sidechain + mix) | 2,192.48 | 1,256.42 | 4,549.54 | 24,035.79 | 108,999.42 | 240.36% |

*\*\*Recorded during parallel full-suite Debug XCTest execution without `MACH_TIME_CONSTRAINT_POLICY`; included for transparency.*

### Acoustic Loudspeaker ERLE Gate Status

| Check | Result | Notes |
| --- | --- | --- |
| Offline synthetic ERLE harness math (`MumboAECERLEHarness`) | **PASS** | >20 dB cancelled, ~0 dB uncancelled, runaway howling & clipping detected accurately. |
| Production `MumboPerRemoteDSPTrackPool` Release P99 latency | **PASS** | **40.54 µs (0.41%)** vs 25.0% threshold. |
| Physical macOS & iOS loudspeaker acoustic ERLE measurement | **PENDING HARDWARE RIG** | Not executed in headless CI/worktree; `hardwareDeviceVerified` remains `false`. |
| **Overall Gate Verdict** | **LOCKED (OFF BY DEFAULT)** | `LiveKitAudioRackBridge.isCustomRendererEnabled` defaults to `false` and refuses to enable without a passing `MumboCustomAudioIOGateVerdict`. Option B remains the production default. |

### Safe Multichannel & Per-Remote Foundations Landed (Gated)

- **Multichannel soundcard input mapping (`MumboInputChannelMapping`)**: Mono `1..N` and Stereo Pair `L,R` with safe out-of-range clamping (`1...max(1, channelCount)`), CoreAudio channel-count detection on macOS, persistence in `MumboPreferencesStore`, lock-free remapping in `LiveKitAudioRackProcessor`, and macOS controls in `AudioSettingsView`.
- **Built-in per-remote DSP pool (`MumboPerRemoteDSPTrackPool`)**: fixed 8-track cap (`remote:<identity>`), hazard-pointer snapshot hot-swaps (`MumboLockFreeSnapshotSlot`), raw atomic sidechain envelope pool (zero Swift ARC on audio path), click-free join/leave gain ramping (`128` frames), and instantaneous atomic Safe Mode bypass.

### Physical-Device Execution Procedure (To Unlock Gate)

1. Pair one macOS host and one iOS physical device in a quiet room on loudspeaker mode (`isVoiceProcessingBypassed == false`).
2. Capture far-end reference PCM, uncancelled echo baseline, and processed residual PCM during single-talk and double-talk while running both Option B and the gated Option A prototype.
3. Feed captured buffers and real-time callback timings into `MumboAECERLEHarness` and evaluate with `MumboCustomAudioIOGate.evaluate(report:)`.
4. Commit the physical report and change `defaultCustomRendererEnabled` only after all 5 checks pass.
