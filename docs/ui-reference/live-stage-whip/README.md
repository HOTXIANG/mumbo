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

| Surface / State | Light Mode | Dark Mode | Real `MumboApp` Scene / PNG (`px`, 2×) |
| --- | :---: | :---: | :---: |
| On-Demand Watch Cards (default, unsubscribed) (`live-stage-ondemand`) | ![On-Demand Light](screenshots/live-stage-ondemand-light.png) | ![On-Demand Dark](screenshots/live-stage-ondemand-dark.png) | `WindowGroup(Mumbo)/LiveStageView(onDemand)` (`2200 × 1640` px) |
| Active Dual-Stream LiveStage + QoS Stats HUD (`live-stage-active-stats`) | ![Active Stage Light](screenshots/live-stage-active-stats-light.png) | ![Active Stage Dark](screenshots/live-stage-active-stats-dark.png) | `WindowGroup(Mumbo)/LiveStageView(activeStats)` (`2200 × 1640` px) |
| Go Live Sheet — Quick Share Tab (E2EE compatible) (`go-live-direct`) | ![Quick Share Light](screenshots/go-live-quick-share-light.png) | ![Quick Share Dark](screenshots/go-live-quick-share-dark.png) | `WindowGroup(Mumbo)/Sheet(GoLiveSheetView.quickShare)` (`2200 × 1640` px) |
| Go Live Sheet — WHIP Stream Tab (Masked One-Time Key) (`go-live-whip`) | ![WHIP Masked Light](screenshots/go-live-whip-masked-light.png) | ![WHIP Masked Dark](screenshots/go-live-whip-masked-dark.png) | `WindowGroup(Mumbo)/Sheet(GoLiveSheetView.whipStream)` (`2200 × 1640` px) |
| Go Live Sheet — WHIP Tab Disabled on E2EE Channel (`go-live-whip-e2ee`) | ![WHIP E2EE Disabled Light](screenshots/go-live-whip-e2ee-disabled-light.png) | ![WHIP E2EE Disabled Dark](screenshots/go-live-whip-e2ee-disabled-dark.png) | `WindowGroup(Mumbo)/Sheet(GoLiveSheetView.whipStream.e2ee)` (`2200 × 1640` px) |

### Capture Provenance & Parity Check (`#787`)

- **Capture environment:** Real `MumboApp` executable via staged `MumboUIReferenceCapture.app` (`host_macos=27.3.1`, `linked_sdk=27.3`, `sdk_build=26C57`, `macOS Version 27.3.1 (Build 26C91)`, arm64), `/usr/sbin/screencapture -x -o -l <windowNumber>` via WindowServer composition (zero `cacheDisplay` / `ImageRenderer` fallback, `--backdrop gradient`).
- **Reproducible commands:**
  - `scripts/capture-macos-ui-reference.sh --scenario live-stage-ondemand --scheme both --backdrop gradient --out-dir /tmp/mumbo-real-captures`
  - `scripts/capture-macos-ui-reference.sh --scenario live-stage-active-stats --scheme both --backdrop gradient --out-dir /tmp/mumbo-real-captures`
  - `scripts/capture-macos-ui-reference.sh --scenario go-live-direct --scheme both --backdrop gradient --out-dir /tmp/mumbo-real-captures`
  - `scripts/capture-macos-ui-reference.sh --scenario go-live-whip --scheme both --backdrop gradient --out-dir /tmp/mumbo-real-captures`
  - `scripts/capture-macos-ui-reference.sh --scenario go-live-whip-e2ee --scheme both --backdrop gradient --out-dir /tmp/mumbo-real-captures`
- **Window & assertion log (`NSApp.isActive == true && window.isKeyWindow == true` for all 10 captures):**
  - `live-stage-ondemand`: light `windowNumber=31261`, `814536` B; dark `windowNumber=31267`, `840814` B.
  - `live-stage-active-stats`: light `windowNumber=31281`, `1556159` B; dark `windowNumber=31296`, `1437964` B.
  - `go-live-direct`: light `windowNumber=31320`, `508142` B; dark `windowNumber=31336`, `635618` B.
  - `go-live-whip`: light `windowNumber=31352`, `529768` B; dark `windowNumber=31368`, `659497` B.
  - `go-live-whip-e2ee`: light `windowNumber=31384`, `513487` B; dark `windowNumber=31400`, `642533` B.
- **Layout & control-placement parity check:** Visually inspected all 10 Light & Dark PNGs. `live-stage-ondemand` and `live-stage-active-stats` show active full-color red/yellow/green traffic lights, unclipped `Deafen | Mute | Leave` Liquid Glass pill, `LIVE 2` badge, Watch cards, `STREAM STATS AV1 1920x1080 60 4.8 Mbps` QoS HUD, `100%` volume slider, and live Liquid Glass frosting over scrolled chat under the composer. The three `go-live-*` captures show real attached macOS `.sheet` key windows (`windowIsKey=true`; parent window traffic lights dim behind an attached sheet per standard macOS behavior), clean green E2EE badge, masked one-time WHIP key dots (`https://whip.demo.local/w`), and orange E2EE-disabled warning.
- **Synthetic fixture attestation:** 100% synthetic demo data (`Demo Server`, `Studio A`, `Lobby (E2EE)`, `Alex`, `Maya`, `Bob`, `whip.demo.local`, redacted placeholder key). Zero real hostnames, tokens, stream keys, local paths, or PII.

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
