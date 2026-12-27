# Distributed Media Nodes & Split Live-Stream Routing Reference (Apple-First Benchmark)

> **Source Benchmark**: `clients/apple/` (macOS 14+ / iOS 17+, SwiftUI + Liquid Glass / `.regularMaterial` fallback, synthetic demo data only).
> **Linked Issue**: `#771` (`dist-3`; Backend Contract: `#769` / [`ADR 0008`](../../adr/0008-distributed-media-nodes.md), [`protocol/openapi.yaml`](../../../protocol/openapi.yaml)).
> **Cross-Platform Mandate**: Downstream replications — Windows (`dist-5`), Linux (`dist-6`), Android (`dist-7`), and Web (`dist-8`) — MUST faithfully replicate the split-node badge tokens, non-destructive stream-node error banner, and admin channel Voice / Live-Stream node pickers recorded here per [`docs/UI_DESIGN_RULES.md`](../../UI_DESIGN_RULES.md) using their native UI SDKs.

---

## 1. Authoritative Apple Implementation Entrypoints

- **Core DTOs & API Client** (`clients/apple/Sources/MumboCore/`):
  - `Models.swift`: `MumboChannel`, `CreateChannelRequest`, `UpdateChannelRequest` (`voice_node_id`, `stream_node_id`, `diff(...)` emitting `""` to clear to default), `JoinTokenResponse` (`voice_node_id`, `voice_node_region`, `stream_node_id`, `stream_node_region`, `stream_split`, `live_room_name`), `MediaNodeCapability`, `MediaNodeHealthStatus`, `MediaNodeSummary`, `AdminMediaNode` (redacted; zero `api_secret` / raw `api_key`), `CreateMediaNodeRequest` / `UpdateMediaNodeRequest` (redacted descriptions), `MediaNodeProbeResponse`, `DeleteMediaNodeResponse`, `LiveStreamTokenRole`, `LiveStreamTokenRequest`, `LiveStreamTokenResponse`, `mumboRedactedURLString(_:)`.
  - `LiveStageModels.swift`: `ChannelLiveMeta` and `ChannelLiveStateResponse` (`voice_node_id`, `stream_node_id`, `stream_node_region`, `stream_split`, `splitBadgeLabel`).
  - `MumboAPIClient.swift`: `requestLiveJoinToken(channelID:role:bearerToken:)` (`POST /api/v1/channels/{id}/live/token`, `.reloadIgnoringLocalCacheData`, `MumboAPIError.isStreamNotSplit`) and `/api/v1/admin/nodes*` CRUD/probe endpoints.
  - `VoiceTransport.swift`: `SplitStreamRoomState` and default no-op split-stream hooks (`connectSplitStreamRoom`, `disconnectSplitStreamRoom`, `activeVoiceServerURL`, `activeStreamServerURL`), implemented in `MockVoiceTransport`.
  - `MumboSessionStore.swift`: Origin-checked `canUseWarmSwitch`, viewer-first split live-token minting, broadcaster token upgrade before screen share, `409 stream_not_split` fallback, volatile Node B failure isolation, `retrySplitStreamConnection()`, clean teardown on `leaveChannel()` / switch / logout, and cached `adminMediaNodes`.
- **Dual-Room Transport Manager** (`clients/apple/Sources/MumboLiveKit/`):
  - `SplitNodeStreamRoomManager.swift`: Isolated secondary LiveKit `Room` on Node B (`mumbo-live-<id>`) connecting with `autoSubscribe: false`, zero microphone capture (`microphoneCaptureInvocationCount == 0`), auto-subscribing `screenShareAudio` / WHIP audio only, on-demand video subscription, `ScreenShareCaptureController` routing, generation-guarded teardown, and URL/JWT error redaction. Also provides pure `SplitStreamRoutingDecision`.
  - `LiveKitVoiceTransport.swift`: Integrates `SplitNodeStreamRoomManager`, scopes `lastPrewarmedOrigin` to the resolved per-channel voice node URL, keeps `ChannelSwitchTransition.isSameServerOrigin` cold-switch guard, and routes screen-share publish, `videoTrack(for:)`, remote video subscribe, and stream audio volume/mute to the secondary room when `stream_split == true`. (`LiveKitAudioRackProcessor.swift` and `VoiceEnhancementRackSlot.swift` are untouched.)
- **UI Views & Localization** (`clients/apple/Sources/MumboUI/`):
  - `ChannelEditSheet.swift`: Admin-only **Media Nodes** section with `Voice Node` and `Live-Stream Node` pickers (`Default Node` + region & health icon), split-routing callout, and backward-compatible initializers.
  - `MumboRootView.swift`: Wires `store.adminMediaNodes`, `canEditMediaNodes: store.isAdminAuthenticated`, `refreshMediaNodes()`, `splitNodeBadgeLabel`, `splitStreamErrorMessage`, and `onRetrySplitStream`.
  - `LiveStageView.swift`: `SplitNodeRoutingBadge` capsule and non-destructive `splitStreamErrorBanner` keeping primary Voice connected.
  - `GoLiveSheetView.swift`: Displays `SplitNodeRoutingBadge` in the broadcast sheet header.
  - `Resources/Localizable.xcstrings`: Bilingual `en` + `zh-Hans` strings (valid JSON, zero duplicate keys).
- **Offline Tests**:
  - `clients/apple/Tests/MumboCoreTests/DistributedNodesModelsTests.swift`
  - `clients/apple/Tests/MumboLiveKitTests/SplitNodeStreamRoomTests.swift`
  - `clients/apple/Tests/MumboUITests/DistributedNodesViewTests.swift`

---

## 2. Screenshots (Synthetic Demo Data — Light & Dark)

| Surface / State | Light (`aqua`) | Dark (`darkAqua`) |
| --- | :---: | :---: |
| `ChannelEditSheet` — Admin Voice & Live-Stream Node Pickers (`split` active) | ![Channel Edit Nodes Light](screenshots/channel-edit-nodes-light.png) | ![Channel Edit Nodes Dark](screenshots/channel-edit-nodes-dark.png) |
| `LiveStageView` — On-Demand Watch Shelf with Split-Node Badge (`Stream · eu-central`) | ![Live Stage Split Badge Light](screenshots/live-stage-split-badge-light.png) | ![Live Stage Split Badge Dark](screenshots/live-stage-split-badge-dark.png) |
| `LiveStageView` — Node B Unavailable Banner (Voice Remains Connected + Retry) | ![Live Stage Stream Error Light](screenshots/live-stage-stream-error-light.png) | ![Live Stage Stream Error Dark](screenshots/live-stage-stream-error-dark.png) |

### Capture Provenance

- **macOS Version**: `macOS 27.3.1 (Build 26C91)` (`arm64`)
- **Active / Key Focus Assertion**: Captured via `MacReferenceScreenshotHarness` (`allowUnfocusedState: false`, fail-closed assertion enforcing `NSApp.isActive == true && window.isKeyWindow == true` immediately prior to capture; titled focusable `NSWindow` with `.titled, .closable, .fullSizeContentView`).
- **Capture Method**: `/usr/sbin/screencapture -x -o -l <windowID>` via real WindowServer composition (zero offscreen `cacheDisplay` or `ImageRenderer` fallback).
- **Production Views Captured**: Unmodified production SwiftUI views (`ChannelEditSheet`, `LiveStageView`) from `MumboUI` seeded with 100% synthetic data (`scripts/capture-macos-ui-reference.sh` does not yet exist on `main`).
- **Reproducible Command**:
  ```bash
  cd clients/apple && MUMBO_CAPTURE_DISTRIBUTED_NODES_REFS=1 swift test --filter "DistributedNodesViewTests.testCaptureDistributedMediaNodesReferenceScreenshots"
  ```
- **Files**:
  - `screenshots/channel-edit-nodes-light.png` (`219198 bytes`)
  - `screenshots/channel-edit-nodes-dark.png` (`256237 bytes`)
  - `screenshots/live-stage-split-badge-light.png` (`63899 bytes`)
  - `screenshots/live-stage-split-badge-dark.png` (`210507 bytes`)
  - `screenshots/live-stage-stream-error-light.png` (`89500 bytes`)
  - `screenshots/live-stage-stream-error-dark.png` (`110159 bytes`)
- **Data Hygiene**: 100% synthetic demo data (`*.example.invalid`, `US West Voice`, `EU Central Egress`, `Keynote Feed (OBS)`). Zero real hostnames, tokens, secrets, or PII.

---

## 3. Layout Metrics & Design Tokens

### `SplitNodeRoutingBadge` (Static Chrome / Scroll-Safe Capsule)

| State | Foreground Tint | Fill | Hairline Border | Padding | Icon |
| --- | --- | --- | --- | --- | --- |
| Normal (`Stream · <region>`) | `.blue` | `.blue.opacity(0.14)` | `.blue.opacity(0.28)` (`1pt`) | `7pt` H × `2.5pt` V | `arrow.triangle.branch` (`9pt` semibold) |
| Error (`isError: true`) | `.orange` | `.orange.opacity(0.14)` | `.orange.opacity(0.28)` (`1pt`) | `7pt` H × `2.5pt` V | `exclamationmark.triangle.fill` (`9pt` semibold) |

Zero per-item scrolling blur or refractive shaders are applied; the badge uses flat tinted fills with a `1pt` hairline stroke.

### `LiveStageView` Stream-Node Error Banner

| Token | Value |
| --- | --- |
| Corner radius | `12pt` continuous (`LiveStageVisualTokens.cardCornerRadius`) |
| Padding | `12pt` H × `10pt` V |
| Surface | `.regularMaterial` + `Color.orange.opacity(0.10 Light / 0.14 Dark)` |
| Border | `Color.orange.opacity(0.32)` (`1pt`) |
| Leading icon | `exclamationmark.triangle.fill` (`.orange`) |
| Title | `"Live-Stream node unavailable"` (`.caption.weight(.semibold)`) + error `SplitNodeRoutingBadge` |
| Body copy | `"Voice remains connected. <redacted error>"` (`.caption2`, `.secondary`, max 2 lines) |
| Action | `"Retry"` (`.borderedProminent`, `.tint(.orange)`, `.controlSize(.small)`) |

### `ChannelEditSheet` → **Media Nodes** Section (Admin-Only)

- Hidden for non-admin sessions (`canEditMediaNodes == false`).
- Controls:
  1. `Voice Node` (`Picker`): `Default Node` (`""`) + enabled nodes advertising `voice` (or currently bound node if disabled), showing health SF Symbol + color (`.green` healthy, `.orange` degraded, `.red` unhealthy, `.secondary` unknown) + `name · region`.
  2. `Live-Stream Node` (`Picker`): same pattern filtered to `stream` capability.
  3. Conditional split-routing callout (`arrow.triangle.branch` in `.blue`) when `selectedStreamNodeID` is non-empty and differs from `selectedVoiceNodeID`.
  4. Footer explaining single-node default vs. isolated Live-Stream offloading.

---

## 4. Dual-Room Routing & Safety Invariants

- Cross-node Voice switches (`Node A -> Node B`) **never** take the warm-switch path (`ChannelSwitchTransition.isSameServerOrigin` enforced in both `MumboSessionStore.canUseWarmSwitch` and `LiveKitVoiceTransport`).
- Same-origin Voice switches where `stream_node_id` changes (`Node B -> Node C`) or `stream_split` flips cleanly tear down/reconnect the secondary stream room while preserving primary Voice.
- Secondary `SplitNodeStreamRoomManager` connects with `autoSubscribe: false`, **never** calls `setMicrophone(enabled:)`, and **never** mutates `AudioManager.shared.capturePostProcessingDelegate`, `AudioEngineLifecycleCoordinator`, `.activeCall` lease, or `LiveKitAudioRackBridge.shared`.
- Joining a split channel mints a `viewer` token via `POST /api/v1/channels/{id}/live/token`; enabling screen share upgrades to a `broadcaster` token.
- `409 stream_not_split` clears split state cleanly without surfacing an error banner.
- Node B failure surfaces the non-destructive orange retry banner while keeping Node A Voice connected.
- All logs and UI error strings strip raw JWTs and URL query strings/fragments.
