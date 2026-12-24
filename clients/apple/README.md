# Mumbo Apple Client (iOS 17+ / macOS 14+)

Native **SwiftUI** client replacing NeoMumble's legacy ObjC/MumbleKit stack with **LiveKit Swift SDK** and the **Mumbo Go Control Plane (`server/`)**.

See [../../docs/architecture/neomumble-ui-migration.md](../../docs/architecture/neomumble-ui-migration.md) for the full file-by-file NeoMumble migration audit.

## Package Structure

- `Sources/MumboCore/`:
  - `Models.swift` — DTOs aligned 1:1 with `protocol/openapi.yaml` (`MumboServerInfo`, `MumboChannel`, `JoinTokenResponse`, `MumboChannelNode.buildTree`).
  - `MumboAPIClient.swift` — `URLSession` `async`/`await` REST client with structured error envelope decoding.
  - `VoiceTransport.swift` — Protocol abstraction boundary for `livekit/client-sdk-swift`, plus `MockVoiceTransport` for offline tests & SwiftUI previews.
  - `MumboSessionController.swift` — `@MainActor` session controller decoupling UI and MCP tooling from concrete voice transports.
  - `MCPProtocol.swift`, `MumboClientMCPServer.swift`, `MCPHTTPBridge.swift` — Native Swift MCP (`2025-03-26`) debug bridge and `Network.framework` loopback-only Streamable HTTP server.
- `Sources/MumboAppleMCP/` — Standalone CLI supporting `--stdio`, `--http <port>`, and `--server-url <url>`.
- `Sources/MumboUI/`:
  - `PlatformTypes.swift` — Cross-platform iOS/macOS helpers & NeoMumble channel layout metrics.
  - `ChannelTreeView.swift` — Collapsible hierarchical channel tree with active speaker indicators.
  - `MumboRootView.swift` — Adaptive `NavigationSplitView` shell with mute/deafen controls.
- `Tests/MumboCoreTests/` — Offline unit tests for JSON decoding, tree building, API client behavior, and `VoiceTransport`.

## Quick Verification

```bash
cd clients/apple
swift test
```

## Snapping In LiveKit Swift SDK (M2)

1. Uncomment the dependency in `Package.swift`:
   ```swift
   .package(url: "https://github.com/livekit/client-sdk-swift.git", from: "2.0.0")
   ```
2. Add `LiveKitVoiceTransport: VoiceTransport` wrapping `LiveKit.Room`, mapping `connect(using:)` to `room.connect(url: joinToken.url, token: joinToken.token)` and active speaker events to `participants`.
3. Port remaining NeoMumble views (`WelcomeView`, `PTTButton`, `ToastView`, and the DAW-style `AudioPluginMixerView`) onto `MumboSessionStore`.
