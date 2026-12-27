# LiveStage & WHIP Go Live UI Reference (Apple-First Benchmark)

> **Source Benchmark**: `clients/apple/` (macOS 14+ / iOS 17+, SwiftUI + Liquid Glass with `.regularMaterial` fallback, synthetic demo data only).  
> **Linked Issue**: `#486`  
> **Cross-Platform Mandate**: Android (Jetpack Compose), Windows (WinUI 3), Linux (GTK4/libadwaita), and optional Web (TypeScript) MUST replicate the layout proportions, material layering, semantic colors, on-demand subscription model, E2EE fail-closed gating, and reduced-motion behavior recorded here per [`docs/UI_DESIGN_RULES.md`](../../UI_DESIGN_RULES.md) using their native UI SDKs (no Electron/Flutter/React Native/WebView shells).

---

## 1. Authoritative Apple Implementation Entrypoints

- **Models & API Client (`MumboCore`)**:
  - `clients/apple/Sources/MumboCore/LiveStageModels.swift`
  - `clients/apple/Sources/MumboCore/MediaQoS.swift` (`VideoQoSSnapshot`)
  - `clients/apple/Sources/MumboCore/Models.swift` (`MumboServerEvent.liveStream`)
  - `clients/apple/Sources/MumboCore/MumboAPIClient.swift` (`fetchChannelLiveStreams`, `createWhipIngress`, `deleteWhipIngress`)
  - `clients/apple/Sources/MumboCore/MumboPreferences.swift` (`autoWatchLiveStreams`, `defaultScreenSharePreset`)
  - `clients/apple/Sources/MumboCore/MumboSessionStore.swift` (state machine + volatile secret zeroization)
- **Media Transport & Renderer Factory (`MumboLiveKit`)**:
  - `clients/apple/Sources/MumboLiveKit/LiveKitVideoViewFactory.swift`
  - `clients/apple/Sources/MumboLiveKit/ScreenShareCaptureController.swift` (macOS 13+ `excludesCurrentProcessAudio = true`)
  - `clients/apple/Sources/MumboLiveKit/LiveKitVoiceTransport.swift`
- **UI Components (`MumboUI`, zero `LiveKit` import)**:
  - `clients/apple/Sources/MumboUI/LiveVideoViewProviding.swift`
  - `clients/apple/Sources/MumboUI/LiveStageView.swift`
  - `clients/apple/Sources/MumboUI/GoLiveSheetView.swift`
  - `clients/apple/Sources/MumboUI/ChannelTreeView.swift` (`LIVE` badge + context menu)
  - `clients/apple/Sources/MumboUI/MumboRootView.swift` (`activeChannelVoiceBar` + `LiveStageView` + `#472` titlebar preserved)
  - `clients/apple/Sources/MumboUI/PreferencesView.swift` (`autoWatchLiveStreams` + default preset)

---

## 2. Screenshots (Synthetic Demo Data — 2× Retina Light & Dark)

| Surface / State | Light Mode | Dark Mode |
| --- | :---: | :---: |
| On-Demand Watch Cards (default, unsubscribed) | ![On-Demand Light](screenshots/live-stage-ondemand-light.png) | ![On-Demand Dark](screenshots/live-stage-ondemand-dark.png) |
| Active Dual-Stream LiveStage + QoS Stats HUD | ![Active Stage Light](screenshots/live-stage-active-stats-light.png) | ![Active Stage Dark](screenshots/live-stage-active-stats-dark.png) |
| Go Live Sheet — Quick Share Tab (E2EE compatible) | ![Quick Share Light](screenshots/go-live-quick-share-light.png) | ![Quick Share Dark](screenshots/go-live-quick-share-dark.png) |
| Go Live Sheet — WHIP Stream Tab (Masked One-Time Key) | ![WHIP Masked Light](screenshots/go-live-whip-masked-light.png) | ![WHIP Masked Dark](screenshots/go-live-whip-masked-dark.png) |
| Go Live Sheet — WHIP Tab Disabled on E2EE Channel | ![WHIP E2EE Disabled Light](screenshots/go-live-whip-e2ee-disabled-light.png) | ![WHIP E2EE Disabled Dark](screenshots/go-live-whip-e2ee-disabled-dark.png) |

> All captures are produced directly from real `MumboUI` views on macOS `27.3.1` (`26C91`) via `MacReferenceScreenshotHarness` (`MUMBO_CAPTURE_LIVESTAGE_DIR`) in verified focused active key-window state (`NSApp.isActive && window.isKeyWindow`) using WindowServer capture (`/usr/sbin/screencapture -x -o -l <windowNumber>`, zero `cacheDisplay` / unfocused fallback; losslessly optimized 2× PNGs at `1360 × 280`, `1360 × 740`, and `960 × 1080` px) with strictly synthetic demo data (`Demo Server`, `Studio A`, `Lobby`, `Alice`, `Bob`, `whip.demo.local`). Zero real hostnames, tokens, stream keys, or PII appear in any image.

---

## 3. Layout Metrics & Design Tokens

| Token | Value | Notes |
| --- | --- | --- |
| `stageCornerRadius` | `14 pt` (continuous) | Main video stage container & on-demand shelf |
| `cardCornerRadius` | `12 pt` (continuous) | Individual on-demand watch cards |
| `thumbnailCornerRadius` | `10 pt` (continuous) | Multi-stream thumbnail switcher cards |
| `statsHUDCornerRadius` | `10 pt` (continuous) | Toggleable QoS stats HUD (`black@0.66` + `1 pt white@0.14` stroke) |
| `outerPadding` | `12 pt` | Horizontal inset around `LiveStageView` |
| `controlSpacing` | `8 pt` | Spacing between pills, controls, and thumbnails |
| `inlinePlayerHeight` | `240 pt` | Default inline stage height |
| `theatrePlayerHeight` | `400 pt` | Expanded theatre mode stage height |
| `pipWidth × pipHeight` | `280 × 158 pt` | Floating 16:9 PiP mini-player |
| `thumbnailWidth × thumbnailHeight` | `144 × 81 pt` | 16:9 secondary stream switcher card |
| `liveRedColor` | `#EB3845` (`rgb(0.92, 0.22, 0.27)`) | `LIVE` badge, live indicator dot, Stop actions |
| `GoLiveSheetView` (macOS) | `480 × 540 pt` | Segmented tabs (`Quick Share` / `WHIP Stream`), material header/footer |

### Typography & Semantic Accents

- **Channel Tree `LIVE` Badge**: `9 pt` bold tracked (`0.3`), white dot (`5 pt`) + `"LIVE"` / `"LIVE 2"`, capsule fill `#EB3845`. VoiceOver: `"1 live stream active"` / `"N live streams active"`.
- **Stage Header Pill**: `.ultraThinMaterial` + `black@0.45` scrim capsule, `7 pt` live dot, uppercase source tag (`SCREEN` / `WHIP`), `.caption.weight(.semibold)` title, `.caption2.monospacedDigit()` resolution badge.
- **Stream Audio Pill**: Independent `0–200%` slider + mute toggle (`speaker.slash.fill` red when muted), decoupled from voice channel Mute/Deafen and priority speaker ducking.
- **Stats HUD**: Monospaced digits (`RES`, `FPS`, `BITRATE`, `LOSS`, `JITTER`, `RTT`, `LAYER`) + uppercase codec pill (`.cyan`). Strictly omits candidate IPs, ports, TURN URLs, and JWTs.
- **E2EE Badges**:
  - Quick Share: green `lock.shield.fill` badge (`End-to-End Encryption (SFrame) Compatible`).
  - WHIP on E2EE channel: orange `lock.shield.fill` banner (`Disabled in E2EE Channel` + `Switch to Quick Share` button).

---

## 4. Interaction, State & Security Rules

1. **Titlebar Preservation (`#472`)**: macOS titlebar remains strictly `[.mute, .deafen, .leave]`; iOS titlebar adds only `[.more]`. Go Live triggers live in:
   - `activeChannelVoiceBar` (compact `Go Live` / `Live` button when joined),
   - `ChannelTreeView` context menu (`Go Live…`, `Watch Live`),
   - macOS Menu Bar (`Voice → Go Live…`, `⌘⇧G`),
   - iOS `More` overflow menu (`MoreMenuItem.goLive`).
2. **On-Demand Video Default**: Entering a channel fetches `GET /api/v1/channels/{id}/live` and shows watch cards without auto-subscribing video. Users explicitly click **Watch** (or enable `Preferences → Auto-watch live streams`, default `false`, capped at server `max_concurrent_streams`).
3. **Echo Prevention (macOS 13+)**: Direct Screen Share with system audio uses `ScreenCaptureKit` with `SCStreamConfiguration.excludesCurrentProcessAudio = true` AND `includeCurrentApplication = false`.
4. **One-Time WHIP Secret Lifecycle**: `ActiveWhipSession` holds `stream_key` strictly in a volatile `[UInt8]` byte buffer, redacted in `description`/`debugDescription`, and zeroized via `wipeSecret()` on Stop Stream, Reset Key, sheet dismiss (with uncopied-key warning), `leaveChannel()`, `disconnectFromServer()`, server switch, and `handleApplicationWillTerminate()`.
5. **Accessibility & Reduced Motion**:
   - Every control carries an explicit VoiceOver label (`Watch <title>`, `Mute stream audio for <title>`, `Show stream stats`, `Enter Theatre Mode`, `Enter Picture in Picture`, `Open Fullscreen`, `Reveal stream key`, `Copy stream key`).
   - When `accessibilityReduceMotion == true`, stage layout mode and focus transitions disable spring/fade animations cleanly.
