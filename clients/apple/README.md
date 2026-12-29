# Mumbo Apple Client (iOS 17+ / macOS 14+)

Native **SwiftUI** client replacing NeoMumble's legacy ObjC/MumbleKit stack with **LiveKit Swift SDK** and the **Mumbo Go Control Plane (`server/`)**.

See [../../docs/architecture/neomumble-ui-migration.md](../../docs/architecture/neomumble-ui-migration.md) for the full file-by-file NeoMumble migration audit.

## Package Structure

- `Sources/MumboCore/`:
  - `Models.swift` — DTOs aligned 1:1 with `protocol/openapi.yaml` (`MumboServerInfo`, `MumboChannel`, `JoinTokenResponse`, `PresenceResponse`, `PresenceParticipant`, `MumboChannelNode.buildTree`, `MumboChannelNode.filter`), plus client models (`MumboServerBookmark`, `MumboRecentServer`, `MumboAudioDevice`, `MumboChatMessage`, `MumboToast`, `MumboTransmitMode`).
  - `MumboAPIClient.swift` — `URLSession` `async`/`await` REST client including `fetchPresence()` and structured error envelope decoding.
  - `VoiceTransport.swift` — Protocol abstraction boundary (audio level metering, input/output devices, per-user volume/local mute, Data Channel chat, `onStateChange`) for `livekit/client-sdk-swift`, plus `MockVoiceTransport` for offline tests & SwiftUI previews.
  - `MumboSessionStore.swift` — `@MainActor ObservableObject` managing server connection (auto-joining root by default), bookmarks & recent servers persistence, channel CRUD, presence polling + live LiveKit participant merging, mute/deafen/PTT controls, device switching, per-user volume/local mute, channel chat, and toast notifications.
  - `MumboSessionController.swift` — `@MainActor` session controller decoupling UI and MCP tooling from concrete voice transports.
  - `MCPProtocol.swift`, `MumboClientMCPServer.swift`, `MCPHTTPBridge.swift` — Native Swift MCP (`2025-03-26`) debug bridge and `Network.framework` loopback-only Streamable HTTP server.
- `Sources/MumboLiveKit/`:
  - `LiveKitVoiceTransport.swift` — `VoiceTransport` implementation backed by `livekit/client-sdk-swift` v2 (`LiveKit.Room` + `RoomDelegate`, `AudioManager.shared` macOS device switching, ~80ms level metering, reliable Data Channel chat on topic `mumbo.chat`).
- `Sources/MumboAppleMCP/` — Standalone CLI supporting `--stdio`, `--http <port>`, and `--server-url <url>`.
- `Sources/MumboUI/`:
  - `Resources/` — Bundled NeoMumble glass logo PNGs loaded via `Bundle.module` (with SF Symbol fallback).
  - `PlatformTypes.swift` & `PlatformHaptics.swift` — Cross-platform helpers, haptics, `MumboLogoView`, NeoMumble channel layout metrics, and cross-SDK safe Liquid Glass / Material modifiers.
  - `ToastView.swift` — Glass banner toast (max width 620pt on macOS/iPad).
  - `PTTButton.swift` — Draggable floating Push-to-Talk button and macOS `PTTKeyboardMonitor`.
  - `AudioBarView.swift` — 3-zone Canvas real-time microphone level meter with VAD markers.
  - `AudioSettingsView.swift` — Input/output device pickers, live mic meter, transmit mode, and quick mute/deafen controls.
  - `MessagesView.swift` — Per-channel live text chat over LiveKit Data Channels.
  - `WelcomeView.swift`, `FavouriteServerListView.swift`, & `ServerBookmarkEditorView.swift` — Glowing glass logo, Favourite Servers list with live `/healthz` latency ping, persisted Recent Connections, and Quick Connect (`http://127.0.0.1:8080`). Never activates the microphone on the Welcome screen.
  - `ChannelEditSheet.swift` — Create sub-channel modal.
  - `ChannelTreeView.swift` — NeoMumble-styled `ChannelRowView`, `UserRowView`, `TalkingAvatarView`, and `UserAudioSettingsPopover` (0%–200% volume + local mute).
  - `MumboRootView.swift` — Adaptive stateless `MumboRootView` plus connected `MumboWorkspaceView` with NeoMumble macOS audio toolbar.
- `Sources/MumboApp/`:
  - `MumboApp.swift` — Pure SwiftUI macOS 14+ / iOS 17+ executable entrypoint wired to `LiveKitVoiceTransport`.
- `iOSApp/` — Xcode project for the installable iOS app (scheme `Mumbo`), with background voice and CallKit. See [iOS signing](../../docs/CLIENT_SIGNING_AND_RELEASE.md).
- `scripts/run-macos-app.sh` — Builds, packages (with `NSMicrophoneUsageDescription`), ad-hoc signs, and launches `.build/Mumbo.app` on macOS.
- `Tests/MumboCoreTests/` — Offline unit tests (zero LiveKit import).

## Commands

```bash
cd clients/apple

# Run offline MumboCore unit tests
swift test

# Build all libraries and the MumboApp executable
swift build

# Package, sign, and launch the macOS .app bundle (requests microphone permission properly)
./scripts/run-macos-app.sh

# Build & sign without launching (CI / verification)
./scripts/run-macos-app.sh --no-open

# Launch a second independent instance for 2-client voice chat testing
./scripts/run-macos-app.sh --new-instance
```
