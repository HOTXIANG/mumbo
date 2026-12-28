# ADR 0006: On-Device 48 kHz Neural 3A, Full-Tier BVC (L1/L2a/L2b), and On-Demand Model Distribution

- **Status**: Accepted
- **Date**: 2026-12-25
- **Supersedes**: RFC `#404`
- **Tracking**: `#427` (Unblocks `#428`–`#437`; Related: `#394`, `#395`, `#32`, [`ADR 0001`](0001-livekit-backend.md), [`ADR 0002`](0002-native-client-sdks.md), [`ADR 0003`](0003-ai-native-mcp.md), [`ADR 0005`](0005-per-remote-audio-dsp-and-sidechain.md))

---

## 1. Context & Ratified Owner Decisions

Mumbo runs self-hosted OSS LiveKit SFU (`mumbo-org/livekit`) with native 48 kHz Opus voice pipelines (`DEFAULT_AUDIO_SAMPLE_RATE_HZ = 48_000` in [`core/crates/mumbo-voice/src/lib.rs`](../../core/crates/mumbo-voice/src/lib.rs)). Real-world loudspeaker + microphone calls require both **acoustic echo cancellation (phase cancellation against far-end playout)** and **high-fidelity ambient noise / competing-talker suppression** without depending on LiveKit Cloud-only licensed Krisp NC/BVC, bloating base installers, sacrificing real-time safety, or uploading biometric voice data.

All owner decisions originally raised in RFC `#404` are now **ratified**:

1. **On-Demand Local Model Distribution:** Base client installers remain lightweight and ship only the WebRTC / `RNNoise` fallback path (`rnnoise.builtin.v1`). Neural denoising (`DeepFilterNet3`), VAD (`Silero VAD v5`), BVC (`L2a`/`L2b`), and residual AES weights are downloaded on demand with **mandatory SHA-256 verification** and **configurable HTTPS-only mirror URLs**. Heavy model weights are never committed to Git or bundled into release installers.
2. **Full BVC Tiering (L1 / L2a / L2b):**
   - **L1 (Zero-Enrollment):** Optional `Silero VAD v5` + near-field Direct-to-Reverberant Ratio (DRR) / energy gating.
   - **L2a (Speaker-Locked Gate):** Local 5–10 s voiceprint enrollment + sliding-window cosine similarity gating with strict **Zero-Upload Local Privacy** (§7).
   - **L2b (Streaming Separation & Optional Neural AES):** Streaming conditional Target Speaker Extraction (TSE) for overlapping talkers + optional neural Residual Echo Suppression (AES) placed after linear AEC.
3. **Hybrid 3A Pipeline & Real-Time Guardrails:**
   - Linear adaptive AEC front-end (**WebRTC AEC3** on desktop/Web, **Apple `VoiceProcessingIO`** on macOS/iOS, **Android `AcousticEchoCanceler`** on Android) performs phase cancellation using the far-end playout reference.
   - 48 kHz **`DeepFilterNet3`** neural denoiser cleans ambient noise and residual nonlinear echo, with automatic fallback to **`RNNoise`**.
   - Deterministic **Post-VAD LUFS/RMS AGC + True-Peak Limiter** driven by target-speech probability $p_{\text{target}} \in [0, 1]$. Pre-VAD capture-side AGC remains unconditionally disabled.
   - Audio callbacks **MUST** remain zero-lock and zero-allocation; a watchdog automatically falls back when inference exceeds **`RTF > 0.5`** over consecutive hops; **Hi-Res / Music mode** (`music_hifi` / `hiResAudioEnabled`) automatically bypasses neural 3A, BVC, and Post-VAD AGC.

### Non-Negotiable Architectural Boundaries

- **OSS Self-Hosted Guarantee:** All tiers report `isCloudOnly == false`. LiveKit Cloud-only Krisp NC/BVC semantics in [`clients/apple/Sources/MumboCore/AudioProfile.swift`](../../clients/apple/Sources/MumboCore/AudioProfile.swift) (`NoiseCancellationCapabilities.ossDefault`) remain intact and unbundled.
- **Zero SFU Fork Changes ([`ADR 0001`](0001-livekit-backend.md)):** All 3A/BVC DSP runs strictly client-side. No changes to `mumbo-org/livekit`, `protocol/openapi.yaml`, or `protocol/mcp.yaml` are introduced.
- **Lean `core/` Boundary (`#32-D1=A`):** Per [`cross-platform-parity-and-livekit-fork.md`](../architecture/cross-platform-parity-and-livekit-fork.md), `core/crates/mumbo-core` and `core/crates/mumbo-voice` serve **Windows** and **Linux** only. Apple, Android, and Web consume the same [`voice-models.schema.json`](../../protocol/voice-models.schema.json) contract natively without cross-compiling Rust.

---

## 2. Hybrid 3A Signal-Flow Architecture (48 kHz / 480-Frame 10 ms Hop)

All stages interface at **48,000 Hz**, **480 samples per hop (10 ms)**, mono capture PCM normalized to `[-1.0, 1.0]` inside the DSP pipeline. On LiveKit Swift SDK v2, `LKAudioBuffer.rawBuffer(forChannel:)` carries Int16-scaled `Float32` values (`[-32768.0, 32767.0]`), so capture hooks MUST normalize on entry and restore on exit per [`audio-plugin-mixer-livekit.md`](../architecture/audio-plugin-mixer-livekit.md).

```text
Mic Capture (48 kHz, 480 frames / 10 ms hop)
  │   (WebRTC pre-VAD capture AGC: UNCONDITIONALLY DISABLED)
  ▼
[1] Linear Adaptive AEC Front-End (Phase Cancellation)
    • Desktop / Web: WebRTC AEC3
    • macOS / iOS:   Apple VoiceProcessingIO
    • Android:       Android AcousticEchoCanceler
    ◄── Far-end playout reference signal (reverse stream)
  │
  ▼
[2] Optional Neural Residual Echo Suppressor (neural.aes.residual.v1)
    • Active only in L2b/Pro when far-end reference is available
    • Suppresses nonlinear loudspeaker echo residual left by linear AEC
  │
  ▼
[3] 48 kHz Neural Noise Suppression (NS)
    • Primary:  DeepFilterNet3 (deepfilternet3.standard.48k / deepfilternet3.ll.48k)
    • Fallback: RNNoise (rnnoise.builtin.v1) → WebRTC NS / bypass
  │
  ▼
[4] Background Voice Cancellation (BVC: L1 / L2a / L2b)
    • L1:  Silero VAD v5 (48→16 kHz adapter) + near-field DRR / energy gate
    • L2a: Local voiceprint embedding (bvc.speaker.campplus.v1) + cosine gate
    • L2b: Streaming conditional TSE (bvc.tse.streaming.v1) for overlapping talkers
    • Emits target-speech probability p_target ∈ [0, 1]
  │
  ▼
[5] Deterministic Post-VAD LUFS/RMS AGC (driven by p_target)
    • Integrates loudness/RMS only when p_target is high (no noise pumping)
    • Bounded boost/cut with smoothed attack/hold/release
  │
  ▼
[6] True-Peak Limiter (default ceiling: -1.0 dBTP)
    • Hard safety guard against inter-sample overs and transient spikes
  │
  ▼
[7] Existing DAW Audio Rack (4 fixed tracks: input/sidetone/masterBus1/masterBus2)
  │   (Int16-scale [-32768, 32767] contract preserved on LiveKit hook boundary)
  ▼
Opus Encoder (48 kHz) ──► LiveKit SFU (WebRTC)
```

```mermaid
flowchart LR
  Mic["Mic Capture (48 kHz / 480f)"] --> AEC["1. Linear Adaptive AEC\n(AEC3 / VP-IO / Android AEC)"]
  Ref["Far-End Playout Ref"] -.-> AEC
  Ref -.-> AES
  AEC --> AES["2. Optional Neural AES\n(neural.aes.residual.v1)"]
  AES --> NS["3. Neural NS\n(DeepFilterNet3 / RNNoise)"]
  NS --> BVC["4. BVC (L1 / L2a / L2b)\nEmits p_target ∈ [0, 1]"]
  BVC --> AGC["5. Post-VAD LUFS/RMS AGC\n(pre-VAD AGC disabled)"]
  AGC --> LIM["6. True-Peak Limiter\n(-1.0 dBTP)"]
  LIM --> DAW["7. Existing DAW Rack\n(input / sidetone)"]
  DAW --> Opus["Opus Encoder (48 kHz) → SFU"]
```

**Hi-Res / Music Auto-Bypass:** When `ChannelAudioProfile == music_hifi` or `UserAudioQualityPreferences.hiResAudioEnabled == true`, stages `[1]`–`[6]` are **automatically bypassed** (neural worker idles, stereo dynamic range and DAW transparency are preserved), matching `AudioProcessingConfig.effectivePostVADAGC` and `applyingUserPreferences(...)` in [`AudioProfile.swift`](../../clients/apple/Sources/MumboCore/AudioProfile.swift).

---

## 3. Cross-Platform Enhancement Tiers & Contract Mapping

Five canonical client-facing enhancement tiers govern behavior uniformly across Apple, Android, Windows, Linux, and Web:

| Enhancement Tier | BVC Level | Active Models / Engines | `AudioProfile` / `NoiseCancellationMode` Mapping | `echoCancellation` / `noiseSuppression` / `Post-VAD AGC` | `isCloudOnly` |
| --- | --- | --- | --- | --- | --- |
| `off` | None | Bypass (pass-through; forced in `music_hifi` / `hiResAudioEnabled`) | `music_hifi` → `.none`; `voice` → `.none` | `false` / `false` / `false` (music) or user pref (voice) | `false` |
| `standard` | None | Linear AEC + `rnnoise.builtin.v1` (or WebRTC NS fallback) | `voice` / `low_bandwidth` → `.webrtcNS` (default built-in path) | `true` / `true` / `true` (pre-VAD AGC disabled) | `false` |
| `studio_ai` | L1 (optional) | Linear AEC + `deepfilternet3.standard.48k` or `deepfilternet3.ll.48k` (+ optional `silero.vad.v5` DRR gate) | `voice` / `low_bandwidth` → `.pluginOptional` | `true` / `false` (WebRTC NS off; neural NS active) / `true` | `false` |
| `voice_lock_bvc` | L2a | Linear AEC + `DeepFilterNet3` + `bvc.speaker.campplus.v1` (+ optional `silero.vad.v5`) | `voice` / `low_bandwidth` → `.pluginOptional` | `true` / `false` / `true` (driven by L2a `p_target`) | `false` |
| `voice_isolation_pro_tse` | L2b | Linear AEC + optional `neural.aes.residual.v1` + `DeepFilterNet3` + `bvc.tse.streaming.v1` | `voice` / `low_bandwidth` → `.pluginOptional` | `true` / `false` / `true` (driven by L2b `p_target`) | `false` |

### Desktop `mumbo-voice` & Wire Mapping Notes

- Existing `NoiseCancellationMode` values (`none`, `webrtc_ns`, `plugin_optional`) in [`AudioProfile.swift`](../../clients/apple/Sources/MumboCore/AudioProfile.swift) and `noise_cancellation_mode` in [`core/crates/mumbo-voice/src/lib.rs`](../../core/crates/mumbo-voice/src/lib.rs) remain **wire-compatible** without breaking `protocol/openapi.yaml`.
- All neural tiers (`studio_ai`, `voice_lock_bvc`, `voice_isolation_pro_tse`) operate behind `.pluginOptional` on Apple and the local capture DSP pipeline in `mumbo-voice` on Windows/Linux, with **built-in WebRTC NS** disabled whenever a neural NS stage is active to avoid double-suppression artifacts.
- **Pre-VAD WebRTC capture AGC** remains unconditionally disabled across all profiles; `autoGainControl` / `recommended_agc` continues to govern Mumbo's deterministic Post-VAD AGC stage.
- Selecting `music_hifi` or enabling `hiResAudioEnabled` **MUST** temporarily override the active tier to effective `off` (without erasing the user's persisted voice-mode preference) and restore the user's chosen tier when leaving Hi-Res/Music mode.

---

## 4. Canonical Model Catalog & Manifest Contract

The authoritative machine-readable manifest contract is defined in [`../../protocol/voice-models.schema.json`](../../protocol/voice-models.schema.json) (JSON Schema Draft 2020-12, `additionalProperties: false`), with synthetic verification fixtures in:

- Valid catalog fixture: [`../../protocol/fixtures/voice-models/manifest.sample.json`](../../protocol/fixtures/voice-models/manifest.sample.json)
- Negative validation vectors: [`../../protocol/fixtures/voice-models/invalid-cases.json`](../../protocol/fixtures/voice-models/invalid-cases.json)

> **Fixture Note:** `manifest.sample.json` uses RFC 2606 non-routable `https://models.example.invalid/...` URLs and clearly synthetic placeholder SHA-256 digests. Real production mirror URLs and artifact digests are published independently during model release packaging, never committed as binary weights to Git.

### Canonical Model IDs

| Canonical Model ID | Tier | Approx. Size | Runtime / Format | License (SPDX) | Framing (48 kHz interface) | Notes & Adapter Semantics |
| --- | --- | ---: | --- | --- | --- | --- |
| `rnnoise.builtin.v1` | `fallback_builtin` | ~85 KB | `rnnoise` / `builtin` | `BSD-3-Clause` | 480 hop / 0 lookahead | Compiled into base installers; zero-download fallback path; emits speech probability. |
| `deepfilternet3.standard.48k` | `standard` | ~8 MB | `tract` / `tar_gz` | `MIT OR Apache-2.0` | 480 hop / 960 lookahead | Primary 48 kHz neural denoiser (~40 ms total algorithmic delay); pure Rust `libDF` + `tract`. |
| `deepfilternet3.ll.48k` | `low_latency` | ~35 MB | `tract` / `tar_gz` | `MIT OR Apache-2.0` | 480 hop / 480 lookahead | Low-latency 48 kHz DeepFilterNet3 variant (~20 ms total algorithmic delay). |
| `silero.vad.v5` | `bvc_l1` | ~1.8 MB | `onnx_runtime` / `onnx` | `MIT` | 480 hop / 0 lookahead | **48 kHz adapter required:** manifest declares `sample_rate_hz: 48000` and `requires_resampling_adapter: true`; worker deterministically low-pass downsamples `48 kHz → 16 kHz` (512-sample internal window). |
| `bvc.speaker.campplus.v1` | `bvc_l2a` | ~28 MB | `onnx_runtime` / `onnx` | `Apache-2.0` | 480 hop / 480 lookahead | Local-only speaker embedding extractor for L2a enrollment and sliding-window cosine similarity gate (`requires_voiceprint: true`). |
| `bvc.tse.streaming.v1` | `bvc_l2b_tse` | ~40 MB | `onnx_runtime` / `onnx` | `Apache-2.0` | 480 hop / 480 lookahead | Streaming conditional Target Speaker Extraction for L2b overlapping-talker separation (`requires_voiceprint: true`, `emits_target_prob: true`). |
| `neural.aes.residual.v1` | `neural_aes` | ~12 MB | `onnx_runtime` / `onnx` | `MIT OR Apache-2.0` | 480 hop / 480 lookahead | Optional neural residual echo suppressor placed after linear AEC3 (`requires_far_end_ref: true`). |

### Mandatory Manifest & Download Verification Invariants

1. **HTTPS-Only Mirrors, No Userinfo:** Every URL in `default_mirror_urls` and `mirror_urls` **MUST** use `https://`, **MUST NOT** embed URL userinfo (`user:pass@`), and downloaders **MUST** reject redirects that downgrade to `http://` or introduce userinfo.
2. **Exact Integrity & Size Bounds:** `checksum_algorithm` **MUST** be `"sha256"`, `sha256` **MUST** match `^[0-9a-f]{64}$`, and `size_bytes` is bounded to `<= 536_870_912` (512 MiB). Downloaders **MUST** stream to a temporary file, abort if byte count exceeds `size_bytes`, verify both exact `size_bytes` and SHA-256 before atomic rename into the local model cache, and delete corrupt temp files immediately on failure.
3. **Path-Traversal Prevention:** Model `id` **MUST** match `^[a-z0-9]+(?:[._-][a-z0-9]+)*$` (no `/`, `\`, `..`, leading dots, or uppercase). Archive extraction (`tar_gz`) **MUST** reject absolute paths, `..` entries, symlinks/hardlinks escaping the target directory, and excessive uncompressed size (zip-bomb guard).
4. **Strict Schema Validation:** Unknown properties are rejected (`additionalProperties: false`) at root, model entry, and `capabilities` levels so unauthorized fields (e.g., remote voiceprint upload URLs) cannot be smuggled into manifests.

---

## 5. Full-Tier BVC Specification (L1 / L2a / L2b) & Post-VAD AGC

### L1 — Zero-Enrollment Near-Field Gate
- Optional `silero.vad.v5` speech probability combined with near-field energy / Direct-to-Reverberant Ratio (DRR) heuristics.
- Suppresses distant room chatter, TV audio, and diffuse reverb without requiring user enrollment.
- Emits soft $p_{\text{target}} \in [0, 1]$ with hysteresis attack/hold/release smoothing.

### L2a — Speaker-Locked Voiceprint Gate
- Guided local **5–10 s enrollment** with real-time SNR and clipping quality feedback.
- Computes a fixed-dimension speaker embedding via `bvc.speaker.campplus.v1` strictly on-device and discards the raw enrollment PCM buffer immediately after extraction.
- During calls, computes sliding-window cosine similarity against the enrolled embedding, mapped via calibrated threshold + hysteresis into $p_{\text{target}} \in [0, 1]$.

### L2b — Streaming Conditional TSE & Optional Neural AES
- Runs streaming conditional Target Speaker Extraction (`bvc.tse.streaming.v1`) conditioned on the local enrolled embedding to preserve the target speaker even during **overlapping background talkers**.
- Optionally enables `neural.aes.residual.v1` immediately after linear adaptive AEC3 using the far-end playout reference to suppress nonlinear loudspeaker echo residual during double-talk.

### Deterministic Post-VAD LUFS/RMS AGC + True-Peak Limiter
- **Driven strictly by $p_{\text{target}} \in [0, 1]$:** loudness/RMS estimation pauses or heavily weights down frames when $p_{\text{target}}$ is low, preventing background noise pumping during silence or competing speech.
- Targets a predictable speech-gated loudness setpoint (default `-18 LUFS` / `-18 dBFS` RMS) with bounded max boost/cut and smooth attack/release coefficients.
- Terminates in a deterministic **True-Peak Limiter** (default ceiling `-1.0 dBTP`) to eliminate clipping and inter-sample overs before entering the DAW rack and Opus encoder.

---

## 6. Real-Time Safety Contract & `RTF > 0.5` Watchdog Fallback Ladder

### Worker Isolation & Audio Callback Invariants
- **MUST** isolate all neural inference on a dedicated worker thread connected to the real-time OS audio callback via bounded, **single-producer single-consumer (SPSC) lock-free ring buffers**.
- Inside any real-time audio callback (CoreAudio, WASAPI, PipeWire/ALSA, Android AudioTrack/AAudio), implementations **MUST NOT**:
  - Acquire mutexes, `NSLock`, `os_unfair_lock`, or blocking condition variables.
  - Perform heap allocations or frees.
  - Perform file/network I/O, logging syscalls, or actor/main-thread hops.
- On worker underrun/overrun or non-finite output (`NaN` / `±Inf`), the callback **MUST** sanitize samples to `0.0` (or clean dry bypass) and increment a lock-free atomic drop/error counter.

### `RTF > 0.5` Watchdog & Fallback Ladder

Each 10 ms hop ($t_{\text{hop}} = 10\,\text{ms}$) measures worker wall-clock inference time $t_{\text{infer}}$, computing Real-Time Factor $\text{RTF} = t_{\text{infer}} / t_{\text{hop}}$. When **$\text{RTF} > 0.5$** persists across consecutive hops (default hysteresis: `5` consecutive hops), or when model load / integrity / runtime execution fails, the pipeline **automatically hot-downgrades** down the ladder without audio dropouts, WebRTC disconnects, or crashes:

```text
L2b TSE / Neural AES
  └──► L2a Voiceprint Gate (bvc.speaker.campplus.v1)
         └──► L1 Near-Field Gate (silero.vad.v5 + DRR)
                └──► DeepFilterNet3 (ll → standard)
                       └──► RNNoise (rnnoise.builtin.v1)
                              └──► WebRTC NS / Clean Bypass
```

- **Anti-flapping:** After an automatic downgrade, re-promotion requires explicit user retry or a cooldown window confirming headroom below recovery threshold (e.g., $\text{RTF} < 0.35$).
- **User visibility:** Clients display a non-blocking degradation banner naming the active fallback tier and reason (e.g., thermal/CPU load, missing/corrupt model, Hi-Res bypass), plus allow one-click retry or permanent tier change.

### Desktop RNNoise Integration (Issue `#690`)

On Windows and Linux, `mumbo-voice` runs RNNoise as a WebRTC capture post-processor: after WebRTC's echo canceller (AEC3) and before the Opus encoder, on 48 kHz mono audio in 10 ms hops.

- **How it attaches:** The LiveKit Rust SDK has no public hook at that point, so Mumbo carries a small patch to `webrtc-sys` in [`core/vendor/webrtc-sys`](../../core/vendor/webrtc-sys/MUMBO_PATCH.md). Feeding processed audio in through `NativeAudioSource` was rejected: it skips WebRTC's echo canceller and would need a second capture stack with its own device switching.
- **No worker thread:** RNNoise is the one engine that runs directly on WebRTC's capture thread, next to AEC3, instead of on the worker described above. It is small enough to fit there, and a worker would add delay. The other callback rules still apply: no locks, no allocation, no I/O. DeepFilterNet3 and larger models still need the worker.
- **One suppressor at a time:** WebRTC NS is off while RNNoise runs. It turns on when RNNoise is missing from the build, returns an error, stays above `RTF > 0.5`, or gets audio that is not 48 kHz mono.
- **Windows echo canceller:** WebRTC's Windows audio device module offers the system voice-capture DSP (a DirectX Media Object), which captures 16 kHz mono. Mumbo reports it as unavailable so that capture stays at 48 kHz and AEC3 cancels the echo.
- **Hi-Res and music mode:** Neither suppressor runs.

---

## 7. Voiceprint Zero-Upload Privacy Contract (Normative `MUST` Invariants)

Voiceprint embeddings are sensitive local biometric data. Every client platform **MUST** enforce all of the following invariants:

1. **Platform-Specific Encrypted/Restricted Local Storage:**
   - **POSIX / Linux:** **MUST** store voiceprint files inside `$XDG_DATA_HOME/mumbo/voiceprints/` with directory mode **`0700`** and file mode **`0600`** (owner read/write only; verify/enforce permissions on read and write).
   - **Apple (macOS / iOS):** **MUST** store embeddings in the **OS Keychain** as non-synced, device-only items (`kSecAttrSynchronizable = false`, `kSecAttrAccessibleWhenUnlockedThisDeviceOnly` or `kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly`) — excluded from iCloud Keychain and encrypted device backups.
   - **Windows:** **MUST** protect embeddings using **DPAPI** (`CryptProtectData` / `ProtectedData` scoped to `CurrentUser`) or **Credential Locker**.
   - **Android:** **MUST** store embeddings in **`Context.noBackupFilesDir`** encrypted with an **Android Keystore**-backed key (AES-256-GCM envelope), explicitly excluded from Auto Backup and cloud device transfer.
2. **Zero Server / SFU / Network Upload:** Voiceprint embeddings, raw enrollment audio, and intermediate speaker-feature tensors **MUST NEVER** be uploaded to `mumbo-server`, sent over LiveKit SFU tracks/data channels/RPC, shared with peer participants, or transmitted to any analytics/crash/cloud endpoint. `protocol/openapi.yaml` and `protocol/mcp.yaml` intentionally define **zero** voiceprint transfer APIs.
3. **Zero Log, Diagnostics, Crash-Dump, or MCP Leakage:** Voiceprint embeddings, raw enrollment PCM, and user-identifying enrollment paths **MUST NEVER** be written to application logs, diagnostic event ring buffers, crash dumps, exported support bundles, or MCP tool/resource responses. Diagnostics and MCP bridges may expose **only** redacted metadata (`voiceprint_enrolled: bool`, `active_tier`, `fallback_reason`, `rtf_ema`).
4. **Explicit Cloud-Backup Exclusion:** Voiceprint storage paths and OS credential entries **MUST** be excluded from iCloud Backup, Android Auto Backup, and roaming OS user profiles.
5. **Deterministic Deletion & Zeroization:** Invoking "Delete Voiceprint" (or wiping local app data / removing the local profile) **MUST**:
   - Overwrite in-memory embedding buffers using volatile zeroization (`zeroize` / `memset_s`).
   - Atomically delete persisted OS storage entries / `0600` files.
   - Immediately discard raw enrollment PCM once embedding extraction finishes (never persisted across app restarts).
   - Drop the active runtime tier from `L2a`/`L2b` down to `L1` or `standard` immediately.
6. **Explicit On-Device Consent:** Voiceprint enrollment **MUST** be initiated strictly by an explicit user action with clear local-only privacy disclosure; silent or automatic background enrollment during calls is forbidden.

---

## 8. Build, CI & Dependency Policy

- **Optional Cargo Feature Gating:** In `core/crates/mumbo-voice`, neural engines are gated behind optional Cargo features (e.g., `neural-ns`, `bvc-l1`, `bvc-l2a`, `bvc-l2b`) so default `cargo test` builds remain fast, offline, and free of heavy weights or external C++ runtime toolchains.
- **Runtime & Apache-2.0 Compatibility Trade-offs:**
  - **`libDF` + `tract` (`DeepFilterNet3`):** Pure Rust, dual `MIT OR Apache-2.0`, static-link friendly with Windows `+crt-static` and Linux without external C++ ONNX Runtime dependencies.
  - **ONNX Runtime (`Silero VAD v5`, `CAM++`, `TSE`, `Neural AES`):** Apache-2.0 licensed, supports broad ONNX operator coverage and optional hardware execution providers (CoreML / DirectML / NNAPI), but requires careful ABI/packaging management (dynamic vs. static linking, binary size impact, and optional feature gating so default builds do not pull native runtimes unnecessarily).
- **Default-CI Offline Guarantee:** Zero binary weights (`.onnx`, `.tar.gz`, `.bin`, `.gguf`) may be committed to Git. CI exercises schema validation, download/SHA-256 verification against synthetic fixtures, ring-buffer/watchdog invariants via mock DSP engines, and fallback behavior without network access or model downloads.
- **Zero-New-Dependency MCP:** Client and server MCP bridges keep their existing zero-new-dependency invariant and expose only redacted audio/3A health metadata.

---

## 9. Apple-First UI Alignment & Cross-Platform Implementation Split

Per [`../UI_DESIGN_RULES.md`](../UI_DESIGN_RULES.md), **Apple (`clients/apple/`) is the sole UI/UX benchmark** for neural 3A / BVC controls:
- Tier selector (`off`, `standard`, `studio_ai`, `voice_lock_bvc`, `voice_isolation_pro_tse`) with OSS self-hosted badge and Hi-Res auto-bypass indicator.
- On-demand model manager sheet (size, license, download progress, SHA-256 verification state, mirror configuration, cancel, and delete cache).
- Local-only 5–10 s voiceprint enrollment sheet (explicit consent copy, live SNR/clipping gauge, test/re-enroll, instant delete/wipe).
- Non-blocking degradation banner showing active fallback tier and reason.
- Light/Dark synthetic-data screenshots and layout/interaction specs archived under `docs/ui-reference/voice-ai-3a/` **before** Windows, Linux, and Android UI replication.

### Downstream Execution Plan (Supersedes RFC `#404`)

| Issue | Module / Scope | Depends On |
| --- | --- | --- |
| **`#427`** | `docs` / `protocol`: ADR 0006, `protocol/voice-models.schema.json`, and synthetic fixtures *(this ADR)* | None |
| **`#428`** | `clients/apple`: Apple-first neural 3A, BVC tiers, model downloader, voiceprint sheet, and `docs/ui-reference/voice-ai-3a/` | `#427` |
| **`#429`** | `core/crates/mumbo-core`: On-demand voice model registry with SHA-256 verification and C ABI | `#427` |
| **`#430`** | `core/crates/mumbo-voice`: Lock-free capture DSP pipeline and probability-driven Post-VAD LUFS AGC | `#427` |
| **`#431`** | `clients/android`: Mobile neural 3A, L1/L2a BVC, `noBackupFilesDir` model manager, and Compose UI | `#427`, `#428` |
| **`#432`** | `core/crates/mumbo-voice`: Feature-gated `DeepFilterNet3` neural NS with `RNNoise` fallback | `#429`, `#430` |
| **`#433`** | `core/crates/mumbo-voice`: L1 near-field BVC with optional `Silero VAD v5` and DRR gating | `#429`, `#430` |
| **`#434`** | `core/crates/mumbo-voice`: L2a local voiceprint enrollment, `0600` storage, and cosine gate C ABI | `#429`, `#430`, `#433` |
| **`#435`** | `core/crates/mumbo-voice`: L2b streaming conditional TSE and optional neural residual AES | `#430`, `#434` |
| **`#436`** | `clients/linux`: GTK4/libadwaita replica of voice AI 3A settings, model downloader, and voiceprint dialog | `#428`, `#429`, `#434` |
| **`#437`** | `clients/windows`: WinUI 3 replica of voice AI 3A settings, model downloader, and voiceprint dialog | `#428`, `#429`, `#434` |

---

## 10. Consequences & Alternatives Considered

### Consequences
- **Positive:** Lightweight base installers; 48 kHz native fidelity; OSS self-hosted parity with zero LiveKit Cloud dependency; strict biometric privacy; predictable real-time safety with graceful degradation; single schema contract shared by all platforms.
- **Trade-offs:** Users opting into Studio AI / BVC / TSE experience a one-time on-demand model download; clients must maintain platform-native secure voiceprint storage and OS-specific AEC/resampling adapters; optional ONNX Runtime features add packaging complexity when enabled.

### Alternatives Rejected
- **`NativeAudioSource` as the desktop RNNoise entry point:** Rejected; see "Desktop RNNoise Integration" in §6.
- **LiveKit Cloud Krisp NC/BVC:** Rejected — requires proprietary Cloud license, incompatible with OSS self-hosted deployments.
- **Bundling all neural weights in base installers / Git:** Rejected — inflates installer size by ~100+ MB and slows clones/CI unnecessarily.
- **16 kHz-only primary denoiser (e.g., GTCRN):** Rejected as primary NS — forces lossy downsampling/upsampling across the 48 kHz Opus voice pipeline; `DeepFilterNet3` operates natively at 48 kHz.
- **Joint end-to-end neural AEC (e.g., DTLN-aec) replacing WebRTC AEC3 / VP-IO:** Rejected as baseline — higher compute, lower maturity for 48 kHz static builds; linear adaptive AEC + optional neural residual AES achieves better stability and fallback ergonomics.
- **Server-side / cloud voiceprint storage or BVC:** Rejected — violates Mumbo's privacy boundary and E2EE relay-transparent architecture.

---

## 11. References

- [`protocol/voice-models.schema.json`](../../protocol/voice-models.schema.json)
- [`protocol/fixtures/voice-models/manifest.sample.json`](../../protocol/fixtures/voice-models/manifest.sample.json)
- [`protocol/fixtures/voice-models/invalid-cases.json`](../../protocol/fixtures/voice-models/invalid-cases.json)
- [`docs/ARCHITECTURE.md`](../ARCHITECTURE.md)
- [`docs/UI_DESIGN_RULES.md`](../UI_DESIGN_RULES.md)
- [`docs/architecture/audio-plugin-mixer-livekit.md`](../architecture/audio-plugin-mixer-livekit.md)
- [`docs/architecture/cross-platform-parity-and-livekit-fork.md`](../architecture/cross-platform-parity-and-livekit-fork.md)
- [`clients/apple/Sources/MumboCore/AudioProfile.swift`](../../clients/apple/Sources/MumboCore/AudioProfile.swift)
- [`core/crates/mumbo-voice/src/lib.rs`](../../core/crates/mumbo-voice/src/lib.rs)
- [`ADR 0001: LiveKit Backend`](0001-livekit-backend.md)
- [`ADR 0002: Native Client SDKs`](0002-native-client-sdks.md)
- [`ADR 0003: AI-Native MCP`](0003-ai-native-mcp.md)
- [`ADR 0005: Per-Remote Audio DSP and Sidechain`](0005-per-remote-audio-dsp-and-sidechain.md)
- RFC `#404` (superseded by this ADR)
