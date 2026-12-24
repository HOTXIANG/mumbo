# Mumbo Apple Client (iOS 17+ / macOS 14+)

Native **SwiftUI** client replacing NeoMumble's legacy ObjC/MumbleKit stack with **LiveKit Swift SDK** and the **Mumbo Go Control Plane (`server/`)**.

See [../../docs/architecture/neomumble-ui-migration.md](../../docs/architecture/neomumble-ui-migration.md) for the full file-by-file NeoMumble migration audit.

## Package Structure

- `Sources/MumboCore/`:
  - `Models.swift` — DTOs aligned 1:1 with `protocol/openapi.yaml` (`MumboServerInfo`, `MumboChannel`, `JoinTokenResponse`, `PresenceResponse`, `PresenceParticipant`, `MumboChannelNode.buildTree`, `MumboChannelNode.filter`), plus client models (`MumboServerBookmark`, `MumboToast`, `MumboTransmitMode`).
  - `MumboAPIClient.swift` — `URLSession` `async`/`await` REST client including `fetchPresence()` and structured error envelope decoding.
  - `VoiceTransport.swift` — Protocol abstraction boundary (with `onStateChange`) for `livekit/client-sdk-swift`, plus `MockVoiceTransport` for offline tests & SwiftUI previews.
  - `MumboSessionStore.swift` — `@MainActor ObservableObject` managing server connection, bookmarks persistence, channel CRUD, presence polling + live LiveKit participant merging, mute/deafen/PTT controls, and toast notifications.
  - `MumboSessionController.swift` — `@MainActor` session controller decoupling UI and MCP tooling from concrete voice transports.
  - `MCPProtocol.swift`, `MumboClientMCPServer.swift`, `MCPHTTPBridge.swift` — Native Swift MCP (`2025-03-26`) debug bridge and `Network.framework` loopback-only Streamable HTTP server.
- `Sources/MumboLiveKit/`:
  - `LiveKitVoiceTransport.swift` — `VoiceTransport` implementation backed by `livekit/client-sdk-swift` v2 (`LiveKit.Room` + `RoomDelegate`).
- `Sources/MumboAppleMCP/` — Standalone CLI supporting `--stdio`, `--http <port>`, and `--server-url <url>`.
- `Sources/MumboUI/`:
  - `PlatformTypes.swift` & `PlatformHaptics.swift` — Cross-platform iOS/macOS helpers, haptics, and NeoMumble channel layout metrics.
  - `ToastView.swift` — Glass banner toast (max width 620pt on macOS/iPad).
  - `PTTButton.swift` — Draggable floating Push-to-Talk button and macOS `PTTKeyboardMonitor`.
  - `WelcomeView.swift` & `ServerBookmarkEditorView.swift` — Quick Connect (`http://127.0.0.1:8080`), `/healthz` latency check, and saved bookmarks CRUD. Never activates the microphone on the Welcome screen.
  - `ChannelEditSheet.swift` — Create sub-channel modal.
  - `ChannelTreeView.swift` — Hierarchical channel tree with search/filter, participant counts, green talking indicators, mute/deafen badges, and context menu actions.
  - `MumboRootView.swift` — Adaptive stateless `MumboRootView` plus stateful `MumboWorkspaceView`.
- `Sources/MumboApp/`:
  - `MumboApp.swift` — Pure SwiftUI macOS 14+ / iOS 17+ executable entrypoint wired to `LiveKitVoiceTransport`.
- `Tests/MumboCoreTests/` — Offline unit tests (zero LiveKit import) for JSON decoding, presence API, tree building/filtering, and `MumboSessionStore` lifecycle.

## Commands

```bash
cd clients/apple

# Run offline MumboCore unit tests
swift test

# Build all libraries and the MumboApp executable
swift build

# Launch the interactive macOS client window
swift run MumboApp
```
