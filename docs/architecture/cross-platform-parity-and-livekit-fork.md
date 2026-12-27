# Cross-Platform Parity Matrix, `core/` Boundary, and `mumbo-org/livekit` Sync Governance

- **Status:** Accepted (codifies Owner Decision Record from `#32`)
- **Tracking:** `#311` (part of `#32` / `#18`)
- **Related ADRs & Policies:** [`ADR 0001`](../adr/0001-livekit-backend.md), [`ADR 0002`](../adr/0002-native-client-sdks.md), [`ADR 0003`](../adr/0003-ai-native-mcp.md), [`ADR 0004`](../adr/0004-cross-channel-audio.md), [`ADR 0005`](../adr/0005-per-remote-audio-dsp-and-sidechain.md), [`UI_DESIGN_RULES.md`](../UI_DESIGN_RULES.md), [`ARCHITECTURE.md`](../ARCHITECTURE.md), [`core/README.md`](../../core/README.md), [`deploy/README.md`](../../deploy/README.md)

This document is the single architectural reference for:

1. Cross-platform client capability parity across Apple, Android, Windows, Linux, and Web.
2. OS-level exemptions and platform-native integration boundaries.
3. The lean `core/` Rust workspace boundary (`mumbo-core` + `mumbo-voice`).
4. `mumbo-org/livekit` upstream sync cadence, version pinning, and fork-change review gates.

---

## 1. Owner Decision Record Summary (`#32`)

| Decision ID | Decision | Architectural Implication |
| --- | --- | --- |
| **`#32-D1`** | **Option A — Lean `core/` boundary** | `core/crates/mumbo-core` and `core/crates/mumbo-voice` serve **Windows** and **Linux** only. Apple, Android, and Web do **not** cross-compile Rust or depend on `core/`. |
| **`#32-D2`** | **Option A — Hand-written DTOs + golden JSON contract tests** | Clients keep hand-written OpenAPI DTOs synchronized with `protocol/openapi.yaml` and verified by a cross-platform golden JSON fixture contract suite (`#307`) rather than opaque code generation. |
| **`#32-D3`** | **Option A/B — Staged Web client stack** | Pure TypeScript covers minimal guest join, LiveKit transport, and Client MCP Debug Bridge; full Web client UI reuses `admin/`'s Vite + Preact stack (`#308`). |
| **`#32-D4`** | **Option B — Built-in DSP first (aligned with `#29-D2=B`)** | Zero-dependency built-in DSP nodes (`builtin.eq`, `builtin.gate`, `builtin.ducker`) establish cross-platform baseline (`#303`). Third-party desktop CLAP/VST3 plugin hosting is deferred from M3. |

Baseline invariants confirmed alongside `#32`:

- **Native-first SDKs ([`ADR 0002`](../adr/0002-native-client-sdks.md)):** Electron, Tauri, Flutter, React Native, and WebView shells are prohibited for native clients.
- **Apple-first UI benchmark ([`UI_DESIGN_RULES.md`](../UI_DESIGN_RULES.md)):** Apple (`clients/apple/`) is the sole visual and interaction design benchmark. Non-Apple clients faithfully replicate archived Light/Dark screenshots and layout specs under `docs/ui-reference/` using native SDKs.
- **Minimal LiveKit fork ([`ADR 0001`](../adr/0001-livekit-backend.md)):** `mumbo-org/livekit` stays pinned to upstream OSS (`v1.14.1`) with zero Mumbo-specific SFU patches unless an approved ADR satisfies the Section 5 review gate.

---

## 2. Cross-Platform Capability Parity Matrix

**Legend:**
- **Required** — Minimum cross-platform intersection; must behave consistently against `protocol/openapi.yaml` / `protocol/mcp.yaml`.
- **Replicate** — Must visually and behaviorally replicate the Apple reference in `docs/ui-reference/` using the platform's native UI SDK.
- **Phased / Gated** — Deferred or gated behind an explicit milestone / ADR exit criterion.
- **Platform-Native** — Allowed OS-specific mechanism; see Section 3 exemptions.

| Capability Area | Apple (`clients/apple/`) | Android (`clients/android/`) | Windows (`clients/windows/`) | Linux (`clients/linux/`) | Web (`clients/web/`, optional) | Parity Tier & Source |
| --- | --- | --- | --- | --- | --- | --- |
| **UI Stack & Benchmark** | SwiftUI (iOS 17+ / macOS 14+) — **authoritative benchmark** | Kotlin + Jetpack Compose | C# WinUI 3 | Rust + GTK4 / libadwaita | Pure TS (minimal) / Vite + Preact (`#308`) | **Replicate** ([`UI_DESIGN_RULES.md`](../UI_DESIGN_RULES.md)) |
| **Media SDK** | LiveKit Swift SDK (`VoiceTransport` boundary) | LiveKit Android SDK (`core-voice`) | LiveKit Rust SDK via `mumbo-voice` C ABI | LiveKit Rust SDK via `mumbo-voice` (Cargo dep) | LiveKit JS SDK (`livekit-client`) | **Required** ([`ADR 0002`](../adr/0002-native-client-sdks.md)) |
| **Control-Plane API & DTOs** | Hand-written Swift DTOs (`MumboCore`) | Hand-written Kotlin DTOs (`core-network`) | C# DTOs + `mumbo-core` C ABI | Rust DTOs (`mumbo-core`) | TypeScript DTOs | **Required** (`protocol/openapi.yaml`, `#307`) |
| **Channel Tree & Navigation** | Build/sort/filter/flatten, counts, password join, edit/move | Same semantics via `core-network` / `feature-channels` | Same semantics via `mumbo-core` | Same semantics via `mumbo-core` | Same semantics in TS | **Required** (`protocol/openapi.yaml`) |
| **Forced Move / `rpc_switch`** | `mumbo.channel.switch` validation + generation isolation | Same validation contract | Same validation via `mumbo-core` / `mumbo-voice` | Same validation via `mumbo-core` / `mumbo-voice` | Same validation in TS | **Required** (`ARCHITECTURE.md` §7) |
| **Core Voice Controls** | Mute, deafen, VAD/continuous, PTT, device pickers, reconnect | Same (`AudioManager` routing) | Same (`mumbo-voice` + WASAPI) | Same (`mumbo-voice` + PipeWire/ALSA) | Same (browser audio devices) | **Required** (OS hooks exempt, §3) |
| **Audio Profiles (`voice`, `low_bandwidth`, `music_hifi`)** | Full support (`music_hifi` disables DTX, stereo) | Full support | Full support via `mumbo-voice` | Full support via `mumbo-voice` | Browser Opus negotiation | **Required** (`deploy/README.md`) |
| **Noise Cancellation Boundary** | WebRTC NS + pluggable `NoiseCancellationProvider` | WebRTC NS + pluggable provider | WebRTC NS + pluggable provider | WebRTC NS + pluggable provider | Browser NS / WebRTC | **Required** (no Krisp Cloud dependency) |
| **Messaging, DMs, Broadcast & Read Cursors** | Control-plane history, optimistic send, DMs, cursors | Same contract | Same contract | Same contract | Same contract | **Required** (`#279`) |
| **SFrame E2EE Channels** | Implemented (`EncryptionOptions`, key ratcheting, zeroize) | LiveKit Android SDK SFrame contract | LiveKit Rust SDK SFrame contract | LiveKit Rust SDK SFrame contract | Worker Insertable Streams SFrame | **Required** (`ARCHITECTURE.md` §9; same `keyIndex` / salt) |
| **Multi-Channel Listening (M3)** | Secondary subscribe-only `Room`s (iOS cap ≤ 2, macOS 4 soft / 8 hard) | Secondary `Room`s with `NoAudioHandler` (cap ≤ 2) | Secondary `Room`s (4 soft / 8 hard) | Secondary `Room`s (4 soft / 8 hard) | Secondary `Room`s (4 soft / 8 hard) | **Phased (M3)** ([`ADR 0004`](../adr/0004-cross-channel-audio.md)) |
| **Channel Linking & Whisper (M4+)** | Deferred (`whisper` ACL bit reserved) | Deferred | Deferred | Deferred | Deferred | **Phased (M4+)** ([`ADR 0004`](../adr/0004-cross-channel-audio.md)) |
| **DAW Audio Rack — 4 Fixed Tracks** | `input`, `sidetone`, `masterBus1`, `masterBus2` + AUv3 + built-in DSP | Built-in DSP baseline (`builtin.*`), Preset v2 preservation | Built-in DSP baseline (`builtin.*`), Preset v2 preservation | Built-in DSP baseline (`builtin.*`), Preset v2 preservation | Built-in WebAudio DSP (`builtin.*`), Preset v2 preservation | **Phased (M4)** ([`ADR 0005`](../adr/0005-per-remote-audio-dsp-and-sidechain.md), `#303`) |
| **Per-Remote Pre-Mix DSP** | Modeled in Preset v2; gated on hardware AEC/ERLE spike | Gated (Option B baseline) | Gated (Option B baseline) | Gated (Option B baseline) | Gated (Option B baseline) | **Gated** ([`ADR 0005`](../adr/0005-per-remote-audio-dsp-and-sidechain.md)) |
| **Screen Sharing & Video (ACL-Gated)** | macOS ScreenCaptureKit / iOS ReplayKit | MediaProjection (contract) | Native capture (contract) | PipeWire (contract) | `getDisplayMedia` (contract) | **Optional / ACL-Gated** (`deploy/README.md`) |
| **Client MCP Debug Bridge** | `MumboClientMCPServer` + loopback HTTP + `MumboAppleMCP` | `core-mcp` (loopback via `adb forward`) | `mumbo-core` C ABI (`mumbo_core_mcp_*`) | `mumbo-core` (`mcp`, `mcp_http`, `mumbo-client-mcp`) | `MumboWebClientMCPBridge` (`globalThis.__MUMBO_MCP__`) | **Required** (`protocol/mcp.yaml`, [`ADR 0003`](../adr/0003-ai-native-mcp.md)) |
| **System Tray / Menu Bar** | macOS menu bar extra; N/A on iOS | N/A (ongoing notification instead) | Notification area / tray | StatusNotifier / AppIndicator tray | N/A | **Platform-Native** (§3) |
| **Global PTT Hotkeys** | macOS native global shortcut; iOS in-app constraints | Floating PTT overlay / hardware key (`#310`) | Native Win32 global hotkey (`#300`) | Native X11/Wayland global shortcut (`#300`) | Tab-focused shortcut only | **Platform-Native** (§3) |
| **Background Call Surface** | iOS CallKit + Live Activity (ActivityKit) | Foreground Service ongoing notification | Window/tray active-call badge | Window/tray active-call badge | Browser tab title / Notification API | **Platform-Native** (§3) |
| **Hardware Mute & Audio Focus** | `AVAudioSession` / CallKit / headset events | `AudioManager` / `AudioFocus` / BT SCO | WASAPI endpoint mute | PipeWire / ALSA mute | Browser mic permission & track mute | **Platform-Native** (§3) |
| **Text-to-Speech (TTS)** | `AVSpeechSynthesizer` | `android.speech.tts.TextToSpeech` | WinRT `SpeechSynthesizer` | `speech-dispatcher` (optional) | Web Speech API (optional) | **Platform-Native** (§3) |

### Shared Behavioral Invariants (Non-UI)

Regardless of implementation language (`MumboCore` Swift, Kotlin `core-network`, Rust `mumbo-core`, TypeScript `clients/web`), all clients must maintain identical behavior for:

- Channel tree sorting, search filtering, depth flattening, and member-count aggregation.
- Unread badge calculation and read-cursor advancement.
- Control-plane error code handling (e.g., `409 channel_full`, `409 e2ee_*`, `403`, `401`).
- Permission summary evaluation and optimistic message-send state transitions.
- `mumbo.channel.switch` RPC caller/expiry/replay validation and generation isolation.
- Preset v2 JSON decoding with unknown-plugin graceful degradation (`inactive_unsupported_pipeline`, never silently stripping user data).
- Local audio preference keys and SFrame E2EE `keyIndex` / ratchet / disconnect-zeroization semantics.

---

## 3. OS-Level Exemption & Platform-Native Checklist

The following items are explicitly **exempt** from strict cross-platform API/UI uniformity because operating systems mandate distinct integration primitives. When a PR relies on an exemption, it must preserve Apple design tokens/semantics where visible and document the deviation per [`UI_DESIGN_RULES.md`](../UI_DESIGN_RULES.md) §3.

| Exemption Category | Apple Baseline | Non-Apple Equivalent / Permitted Deviation | Graceful Degradation & Constraint |
| --- | --- | --- | --- |
| **1. System Tray / Menu Bar** | macOS menu bar icon & quick mute/deafen/status popover; iOS has no tray | Windows notification-area tray icon; Linux StatusNotifier/AppIndicator tray (`#309`); Android/Web omit tray | Desktop apps remain operable from the main window even if a Linux desktop environment lacks a tray host. |
| **2. Global PTT Hotkeys** | macOS global press-and-release shortcut (Accessibility/permission-aware); iOS cannot capture arbitrary system-wide keys in background | Windows native global press/release hotkey (`#300`); Linux X11/Wayland global-shortcut integration (`#300`); Android floating PTT overlay / hardware media button (`#310`); Web tab-focused keyboard binding only | Must clearly surface OS permission prompts or Wayland compositor limitations; never hang or crash when global grab is denied. |
| **3. Live Activity vs. Foreground Service** | iOS CallKit + ActivityKit Live Activity / Dynamic Island for active call & mute status | Android Foreground Service with ongoing notification (required to survive backgrounding); Desktop tray/window status badge; Web tab-title indicator / optional browser notification | No Apple counterpart for Android ongoing notification; reuse Apple semantic colors and concise copy inside OS notification chrome. |
| **4. Hardware Mute & Audio Route** | `AVAudioSession` coordinator, CallKit mute sync, AirPods/headset controls; strict single-owner rule for secondary `Room`s ([`ADR 0004`](../adr/0004-cross-channel-audio.md)) | Android `AudioSwitchHandler` / `AudioFocus` (`NoAudioHandler` on secondary `Room`s); Windows WASAPI device mute; Linux PipeWire/ALSA; Web browser permission/track mute | Software mute state always stays authoritative and synchronized with the control plane/UI even if hardware mute isn't exposed. |
| **5. Text-to-Speech (TTS)** | Optional `AVSpeechSynthesizer` for channel/message announcements | Android `TextToSpeech`; Windows WinRT `SpeechSynthesizer`; Linux `speech-dispatcher`; Web Speech API | Strictly optional & user-toggled; missing OS speech engine degrades silently to text/sound-cue notifications without blocking voice calls. |
| **6. AUv3 vs. Built-In DSP** | macOS/iOS host out-of-process AUv3 inserts on the 4 fixed tracks (`input`, `sidetone`, `masterBus1`, `masterBus2`) plus built-in DSP | Windows, Linux, Android, and Web ship **zero-dependency built-in DSP nodes** (`builtin.eq`, `builtin.gate`, `builtin.ducker`, `#303`). Third-party CLAP/VST3 hosting on desktop is deferred (`#32-D4=B`). | Preset v2 files round-trip intact on all platforms; platform-specific AU/VST3/CLAP slots load as `inactive_unsupported_pipeline` with clean bypass and zero data loss ([`ADR 0005`](../adr/0005-per-remote-audio-dsp-and-sidechain.md)). |
| **7. OS Chrome & Shell Basics** | SwiftUI window chrome, native permission sheets, `Cmd` shortcut modifiers | Native OS titlebar / min-max-close buttons, OS runtime permission dialogs, `Ctrl`/`Alt` shortcut modifiers | Inside the application canvas, match `docs/ui-reference/` tokens, radii, spacing, glass/translucency hierarchy, and interaction flows. |

Apple-only frameworks from NeoMumble (`AVAudioEngine`, `AUv3`, `ActivityKit`, `Handoff`, `WKWebView`, `OSLog`) **must never** be pushed into `core/` or assumed available on non-Apple clients.

---

## 4. Lean `core/` Platform Ownership Boundary (`#32-D1=A`)

### Workspace Composition

`core/` is a focused two-crate Rust workspace serving **desktop clients only**:

| Crate | Path | Responsibility | Public Boundary |
| --- | --- | --- | --- |
| **`mumbo-core`** | `core/crates/mumbo-core` | Control-plane DTOs aligned with `protocol/openapi.yaml`, deterministic channel tree build/filter/flatten, reconnect backoff, `mumbo.channel.switch` RPC validation, recovery & VAD models, canonical Client MCP Debug Bridge (`mcp.rs`, `mcp_http.rs`, `mumbo-client-mcp` CLI) | Rust `rlib` + C ABI (`cdylib` / `staticlib`, `mumbo_core_*` exports) |
| **`mumbo-voice`** | `core/crates/mumbo-voice` | Shared desktop voice transport abstraction, reconnection state machine, QoS snapshot, E2EE key lifecycle, device selection, and offline mock; optional `livekit` Cargo feature wires LiveKit Rust SDK (`livekit = "0.15"`) | Rust `rlib` + C ABI (`cdylib` / `staticlib`, `mumbo_voice_*` exports) |

### Platform Consumption Rules

| Platform | Uses `core/`? | Integration Mechanism | Rationale |
| --- | --- | --- | --- |
| **Linux (`clients/linux/`)** | **Yes** | Native Cargo path dependencies (`mumbo-core`, `mumbo-voice`) | Zero FFI overhead; shares Rust ecosystem directly. |
| **Windows (`clients/windows/`)** | **Yes** | C ABI (`cdylib` / `staticlib`) via P/Invoke from C# WinUI 3 | Reuses LiveKit Rust SDK & protocol/MCP logic without duplicating a C# RTC transport. |
| **Apple (`clients/apple/`)** | **No** | Independent `MumboCore` Swift Package + LiveKit Swift SDK | Avoids forced Rust/XCFramework cross-compilation, preserves native SwiftUI/AVAudioEngine/AUv3 ergonomics. |
| **Android (`clients/android/`)** | **No** | Independent Kotlin modules (`core-network`, `core-voice`, `core-mcp`) + LiveKit Android SDK | Avoids NDK/Rust cross-compilation matrix overhead, uses first-party LiveKit Android SDK directly. |
| **Web (`clients/web/`)** | **No** | Independent TypeScript package (`@mumbo/web`) + LiveKit JS SDK | Zero WASM build burden; aligns with browser runtime and `admin/` Vite + Preact toolchain. |

### Strictly Excluded from `core/`

- Any UI toolkit, view state, layout metrics, or localization strings.
- Platform audio hardware/session APIs (`AVAudioEngine`, `AUv3`, `AudioSwitchHandler`, `WASAPI`, `PipeWire`, `ALSA`).
- OS integration layers (`ActivityKit`, `Handoff`, `WKWebView`, `OSLog`, tray hosts, global hotkey hooks, TTS).
- Server control-plane logic, JWT signing secrets, or LiveKit SFU patches.

### Cross-Platform Contract Synchronization (`#32-D2=A`)

Because `core/` is intentionally **not** compiled into Apple, Android, or Web, cross-platform drift is prevented by:

1. **Single schema source of truth:** `protocol/openapi.yaml` and `protocol/mcp.yaml`.
2. **Golden JSON fixture contract tests (`#307`):** shared fixtures validating serialization/deserialization parity across Go (`server/`), Rust (`core/`), Swift (`MumboCore`), Kotlin (`core-network`), C# (`clients/windows`), and TypeScript (`clients/web`).
3. **CI parity checks:** `make test-mcp-agent` and per-platform native test workflows (`ci-desktop`, `ci-android`, `ci-web`, Apple Swift tests).

---

## 5. `mumbo-org/livekit` Sync Cadence, Version Pinning & Fork-Change Review Gate

### 5.1 Mirror Principle

`mumbo-org/livekit` is a minimal mirror tracking upstream OSS `livekit/livekit`. All product logic—hierarchical channel trees, inherited ACLs, JWT minting, token revocation orchestration, forced-move RPCs, messaging/DMs, and webhook reconciliation—lives exclusively in `server/` (`github.com/mumbo-org/mumbo/server`).

### 5.2 Current Pinned Version Baseline

Exact image digests, Go dependency notes, and upgrade commands are maintained in [`deploy/README.md`](../../deploy/README.md#livekit-version-baseline--upgrade-policy). Summary baseline:

| Artifact | Pinned Version | Notes |
| --- | --- | --- |
| `livekit/livekit-server` | `v1.14.1` | OCI digest pinned in `deploy/README.md`; never use `:latest` |
| `livekit/egress` | `v1.15.0` | Optional `media-ext` companion container (`EXT`) |
| `livekit/ingress` | `v1.7.0` | Optional `media-ext` companion container (`EXT`) |
| `github.com/livekit/protocol` | `v1.56.0` | `server/go.mod`; tracks `v1.56.1` once officially tagged |
| `github.com/livekit/psrpc` | `v0.8.2` | `server/go.mod`; tracks `v0.8.3` once officially tagged |

### 5.3 Upstream Sync Cadence

| Event Type | Target Cadence / SLA | Required Actions |
| --- | --- | --- |
| **Routine upstream review** | **Monthly**, and on every upstream minor release | Compare `livekit/livekit` release notes & `config-sample.yaml` against `deploy/livekit.*.yaml`; re-verify Cloud-only stubs; check whether tracked `protocol`/`psrpc` versions are officially tagged. |
| **Security / CVE or critical SFU fix** | **Within 48–72 hours** of upstream advisory/tag | Verify multi-arch manifests (`linux/amd64`, `linux/arm64`), bump pinned tag, validate configs and control-plane integration via PR. |
| **Standard upgrade PR hygiene** | Every version bump | Follow the 5-step upgrade procedure in [`deploy/README.md`](../../deploy/README.md#upgrade-steps); run YAML validation, `cd server && go test -race ./... && golangci-lint run`, and `make test-governance`. Never silent-rebase or force-push mirror branches. |

### 5.4 Verified OSS `v1.14.1` Boundaries (Do Not Fork to Emulate)

Per [`ARCHITECTURE.md`](../ARCHITECTURE.md), [`ADR 0004`](../adr/0004-cross-channel-audio.md), and [`deploy/README.md`](../../deploy/README.md), Mumbo must **not** fork `mumbo-org/livekit` to reimplement LiveKit Cloud-only features:

- `RoomService.MoveParticipant` / `ForwardParticipant` → use `RoomService.PerformRpc("mumbo.channel.switch")` and bounded client subscribe-only secondary `Room`s.
- Krisp NC / BVC → use WebRTC AEC/NS/AGC + pluggable `NoiseCancellationProvider`.
- LiveKit Inference (STT/LLM/TTS gateway) → self-hosted Agent workers connect directly to external/local model APIs.
- Agent Insights → export OpenTelemetry (`OTLP`) traces/logs.
- SIP sensitive-input RPC → not used.

### 5.5 Mandatory Fork-Change Review Gate

No Mumbo-specific patch may be committed to `mumbo-org/livekit` (nor to private forks of `webrtc-xcframework` / official `livekit/client-sdk-*` packages per [`ADR 0005`](../adr/0005-per-remote-audio-dsp-and-sidechain.md)) until a dedicated **Accepted ADR** amending [`ADR 0001`](../adr/0001-livekit-backend.md) passes **all** of the following checks with owner sign-off:

1. **Standard API exhaustion:** Proves with code references and measured data why existing LiveKit APIs, `VideoGrant` claims, `Participant.Attributes`, and signed webhooks cannot satisfy the requirement.
2. **OSS RPC exhaustion:** Proves why `PerformRpc` (`mumbo.channel.switch`), `UpdateSubscriptions`, `SubscriptionPermission`, and `MutePublishedTrack` are insufficient.
3. **Client / companion exhaustion:** Proves why bounded client-side multi-`Room` connections (`ADR 0004`) or external companion services (`egress`, `ingress`, `agents`, relay workers) fail latency, correctness, E2EE, or cost requirements.
4. **Upstream-first check:** Documents an upstream issue/RFC attempt on `livekit/livekit` (or relevant SDK repo) and why waiting for upstream merge is unviable.
5. **Rebase & maintenance plan:** Specifies patch scope (minimal diff surface), automated regression tests, rebase owner, upstream release conflict budget, and rollback trigger/procedure.
6. **Zero secret / E2EE regression:** Confirms fail-closed E2EE rules (`409 e2ee_*`) and zero leakage of tokens, keys, or secrets remain intact.

---

## 6. Related Tracking Issues & References

- Umbrella decomposition & decision record: `#32` (part of `#18`)
- Leaf sibling issues from `#32`:
  - `#300` — Windows/Linux native desktop global PTT press-and-release hotkeys
  - `#303` — Cross-platform Preset v2 schema and zero-dependency built-in DSP nodes
  - `#307` — Cross-platform OpenAPI DTO golden JSON fixture contract suite
  - `#308` — Vite + Preact Apple-reference Web client UI over `livekit-transport`
  - `#309` — Linux GTK4 Apple-reference workspace UI, audio device/VAD controls, and tray
  - `#310` — Android Jetpack Compose Apple-reference UI, audio settings, and floating PTT
  - `#311` — This document
- Companion architecture docs:
  - [`neomumble-livekit-audit.md`](neomumble-livekit-audit.md)
  - [`livekit-official-roadmap.md`](livekit-official-roadmap.md)
  - [`audio-plugin-mixer-livekit.md`](audio-plugin-mixer-livekit.md)
  - [`neomumble-ui-migration.md`](neomumble-ui-migration.md)
