# Desktop Non-Ducking Voice Mode UI & Policy Reference（Apple 基准规范）

> **Source baseline**: `clients/apple/` (macOS 14+ / iOS 17+, SwiftUI grouped `Form`, synthetic demo data).  
> **Issue**: `#738` — Default macOS voice sessions to non-ducking desktop mode with in-app WebRTC software AEC3/NS/HPF while strictly preserving iOS/iPadOS Call Mode (platform `VPIO`).  
> **Cross-platform rule**: Windows, Linux, Android, and Web MUST follow [`docs/UI_DESIGN_RULES.md`](../../UI_DESIGN_RULES.md) and preserve their native UI SDKs (`ADR-0002`).

---

## 1. Cross-Platform Default Policy Matrix

| Platform | Default Mode | Default Value | Primary AEC/NS Backend | System Ducking Behavior | User Override |
| --- | --- | --- | --- | --- | --- |
| **macOS** (benchmark) | Non-Ducking Desktop Voice Mode | `true` | In-app WebRTC software AEC3 / NS / HPF (`AudioManager.shared.setPlatformVoiceProcessingAllowed(false)` + `.software` modes) | Does **not** duck games, music, or browsers | macOS toggle in `Preferences → Audio → Voice Processing` lets users opt into Apple system `VPIO` (with ducking notice) |
| **Windows** (target parity) | Non-Ducking Desktop Voice Mode | `true` | In-app WebRTC software AEC3 / NS / HPF | Does **not** duck desktop apps (`WASAPI` shared mode, comms ducking disabled) | Optional override to OS voice processing |
| **Linux** (target parity) | Non-Ducking Desktop Voice Mode | `true` | In-app WebRTC software AEC3 / NS / HPF | Does **not** duck PulseAudio / PipeWire streams | Optional override to OS voice processing |
| **iOS / iPadOS** | Call Mode (preserved) | `false` | Apple platform `VPIO` (`.automatic` modes, `AVAudioSession` call routing, hardware AEC, `speakerOutputPreferred`) | Standard OS Call Mode | Not exposed (preserves CallKit / `AVAudioSession` ownership) |
| **Android** (target parity) | Call Mode (preserved) | `false` | Platform `MODE_IN_COMMUNICATION` / hardware AEC | Standard OS Call Mode | Not exposed |

**Universal invariants (all platforms):**
- WebRTC pre-VAD capture-side `autoGainControl` remains unconditionally **`false`** in every mode and profile.
- `music_hifi` / Hi-Res Audio bypasses AEC, NS, and post-VAD AGC in both non-ducking and platform `VPIO` modes.
- Disconnected clients **never** touch `AudioManager.shared` or activate audio hardware (Strict Audio Lifecycle Rule `#27`).

---

## 2. Apple UI Placement, Layout Metrics & Design Tokens

Inside `PreferencesView` → **Audio** tab → **Voice Processing** section (immediately below `Echo Cancellation / Noise Suppression`, macOS only):

| Element | Layout / Typography | Light / Dark Semantic Style |
| --- | --- | --- |
| `Toggle("Non-Ducking Desktop Voice Mode")` | Standard grouped `Form` toggle row; disabled when `hiResAudioEnabled == true` or `!voiceProcessingEnabled` | Native grouped row & accent tint |
| Helper caption below toggle | `.caption2`, wraps naturally under the toggle | `.secondary` |
| `LabeledContent("Voice Processing Backend")` | Right-aligned `.caption2` value, `.multilineTextAlignment(.trailing)` | `.secondary` normally; `.orange` **only** when the user prefers non-ducking mode while live readback reports active Apple `VPIO` |

---

## 3. Localized Copy (`en` / `zh-Hans`)

| Key (`en`) | `zh-Hans` |
| --- | --- |
| `Non-Ducking Desktop Voice Mode` | 非压低桌面语音模式 |
| `Uses in-app WebRTC software AEC3 / noise suppression so other apps keep full volume. Turn off to use Apple system VPIO (ducks other apps).` | 使用应用内 WebRTC 软件 AEC3 与降噪，保持其他应用原始音量。关闭后将使用 Apple 系统 VPIO（会压低其他应用音量）。 |
| `Uses Apple system Voice Processing I/O (VPIO). May duck other apps' audio (games, music, browsers) while in voice chat.` | 使用 Apple 系统语音处理 I/O（VPIO）。语音通话期间可能会压低其他应用（游戏、音乐、浏览器）的音量。 |
| `Voice Processing Backend` | 语音处理后端 |
| `Bypassed (Hi-Res / Music Hi-Fi)` | 已旁路（高解析度 / 音乐 Hi-Fi） |
| `Active backend: WebRTC software AEC3 (non-ducking)` | 当前后端：WebRTC 软件 AEC3（不压低其他应用音量） |
| `Active backend: Apple system VPIO (may duck other apps)` | 当前后端：Apple 系统 VPIO（可能压低其他应用音量） |
| `Active backend: Hybrid (Software + Apple VPIO — may duck other apps)` | 当前后端：混合模式（软件 + Apple VPIO，可能压低其他应用音量） |
| `Active backend: Processing bypassed` | 当前后端：处理已旁路 |
| `Active backend: Waiting for active capture` | 当前后端：等待采集启动 |
| `Configured: WebRTC software AEC3 (non-ducking when connected)` | 已配置：WebRTC 软件 AEC3（连接后不压低其他应用音量） |
| `Configured: Apple system VPIO (may duck other apps when connected)` | 已配置：Apple 系统 VPIO（连接后可能压低其他应用音量） |

---

## 4. Interaction & Truthful Readback Logic

1. **Cold connect:** `AudioEngineLifecycleCoordinator.prepareIfNeeded(...)` invokes `setPlatformVoiceProcessingAllowed(!config.preferNonDuckingVoiceMode)` **before** `setRecordingAlwaysPreparedMode(true, ...)` so macOS never briefly activates `VPIO`.
2. **Warm channel switch:** When `preferNonDuckingVoiceMode` and `AudioProcessingOptions` are unchanged, neither `setPlatformVoiceProcessingAllowed` nor `setRecordingAlwaysPreparedMode` is re-invoked (`.reused`, zero restarts).
3. **Live toggle while connected:** Toggling `Non-Ducking Desktop Voice Mode` forwards `preferences.audioQualityPreferences` to `LiveKitVoiceTransport`, updates `AudioManager.shared.setPlatformVoiceProcessingAllowed(...)` off-main-actor, applies updated `AudioProcessingOptions` to local audio tracks, and refreshes `audioProcessingBackendStatus`.
4. **Truthful UI readback:** `audioProcessingBackendStatus` is populated solely from `AudioManager.shared.audioProcessingState` and `AudioManager.shared.platformVoiceProcessingState` while connected and reset to `nil` on disconnect. If `isPlatformVPIOActive && !isPlatformVPIOBypassed` or either AEC/NS reports `.platform` / `.softwareAndPlatform`, the UI **never** claims software AEC3.
5. **Backward compatibility:** Legacy JSON payloads for `UserAudioQualityPreferences` and `AudioProcessingConfig` missing `preferNonDuckingVoiceMode` decode cleanly via `decodeIfPresent` using the platform default (`true` on macOS, `false` on iOS/iPadOS).

---

## 5. Screenshot Capture Status

Light/Dark synthetic-data screenshots of the macOS `Preferences → Audio → Voice Processing` section are **deferred to interactive macOS GUI verification** when running in a headless/non-interactive agent session (no live Cocoa window capture is required to verify the pure state, policy mapping, and UI formatting tests). Follow-up capture should place optimized 2× PNGs under `docs/ui-reference/desktop-non-ducking-audio/screenshots/` covering Light/Dark modes and active Software AEC3 vs opted-in Apple `VPIO` states.
