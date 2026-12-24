# ADR 0002: Native-First Client SDK Strategy

- **Status**: Accepted
- **Date**: 2026-12-24
- **Context**: Choosing UI and media SDK technologies across iOS, macOS, Android, Windows, Linux, and Web.

## Decision

Mumbo builds **native-first clients** on each target platform using official LiveKit SDKs, while sharing non-UI desktop logic (channel tree, protocol types, FFI boundary) in a pure Rust workspace (`core/mumbo-core`):

- **iOS 17+ / macOS 14+ (`clients/apple/`)**: SwiftUI + LiveKit Swift SDK (migrated from NeoMumble).
- **Android (`clients/android/`)**: Kotlin + Jetpack Compose + LiveKit Android SDK.
- **Windows (`clients/windows/`)**: C# WinUI 3 + Rust FFI (`core/mumbo-core`).
- **Linux (`clients/linux/`)**: Rust + GTK4 / libadwaita + LiveKit Rust SDK.
- **Web (`clients/web/`, optional)**: TypeScript + LiveKit JS SDK.

> **Visual Design Benchmark:** Using native UI SDKs per platform is an *implementation* boundary, not a license for divergent visual styles. Per [`docs/UI_DESIGN_RULES.md`](../UI_DESIGN_RULES.md), Apple (`clients/apple/`) is the single UI/UX design benchmark; new UI is designed and built on Apple first, archived with screenshots and layout/interaction specs under `docs/ui-reference/`, and faithfully replicated visually on Android, Windows, Linux, and Web using each platform's native SDK.

## Rationale

1. **Audio & OS Integration**: Low-latency voice apps rely deeply on platform audio sessions (AVAudioEngine/CallKit/AUv3 on Apple, AudioManager/Foreground Service on Android, WASAPI/VST3 on Windows, PipeWire/ALSA on Linux), push-to-talk global hotkeys, and background lifecycle rules.
2. **DAW-Style Audio Rack Preservation**: NeoMumble's Audio Unit plugin mixer depends on native macOS/iOS audio APIs and responsive SwiftUI rendering.
3. **Visual Polish, Ergonomics & Performance**: Native toolkits deliver crisp typography, smooth translucency/animations, accessibility, lower memory footprint, and better battery life than WebView/Electron shells, allowing every platform to faithfully replicate the Apple-benchmark UI.
4. **Testability**: Decoupling UI from media transport (e.g., `VoiceTransport` protocol in `MumboCore`) allows fast offline unit tests without spinning up WebRTC or a live SFU.

## Alternatives Considered

- **Electron / Tauri for desktop**: Shared web UI speeds initial prototyping, but degrades native plugin hosting, accessibility, and idle memory usage.
- **Flutter / React Native for mobile**: Adds an extra abstraction layer over native audio routing, CallKit/ConnectionService, and LiveKit's first-party Swift/Android SDKs.

## Consequences

### Positive
- Best-in-class native audio latency, OS integration, and UI responsiveness on every platform.
- Direct consumption of official LiveKit SDK releases per language ecosystem.
- Shared Rust core (`core/mumbo-core`) eliminates duplicated channel-tree and protocol logic across Windows and Linux.

### Negative / Trade-offs
- Multiple UI codebases to maintain across SwiftUI, Jetpack Compose, WinUI 3, and GTK4.
- Requires disciplined API contract governance via `protocol/openapi.yaml` so all clients stay synchronized with `server/`.
- Faithfully replicating Apple's visual aesthetics across Jetpack Compose, WinUI 3, and GTK4 requires disciplined adherence to `docs/ui-reference/` specs and tokens.
