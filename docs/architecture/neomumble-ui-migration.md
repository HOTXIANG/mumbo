# NeoMumble → Mumbo SwiftUI UI Migration Audit

This document audits the SwiftUI layer of **NeoMumble** (`/Users/hotxiang/Coding/mumble-iphoneos`, ~38,932 lines of Swift under `Source/Classes/SwiftUI/`, targeting iOS 17+ / macOS 14+) and maps each module to its target architecture in **Mumbo** (`clients/apple`), which replaces **MumbleKit (ObjC MRC) + Murmur** with **LiveKit Swift SDK + Mumbo Go Control Plane (`server/`)**.

> Source audit baseline: `CLAUDE.md`, `MIXER_ARCHITECTURE.md`, and `Source/Classes/SwiftUI/**` (read-only audit).
> Visual reference archive (screenshots, Glass logo assets, extracted design tokens, and screen catalog): [`../ui-reference/neomumble/README.md`](../ui-reference/neomumble/README.md).

## Migration Disposition Legend

| Disposition | Meaning |
| --- | --- |
| **Direct Reuse** | Copy/port with minimal renaming (Mumble → Mumbo branding/types), zero MumbleKit/ObjC dependency. |
| **Adapter Refactor** | Preserve SwiftUI views, UX, and state patterns; replace `MK*`/`MU*` calls with `MumboAPIClient` + `VoiceTransport` (backed by LiveKit Swift SDK). |
| **Audio Tap Refactor** | Preserve DAW-style plugin rack UI and Swift AU rack logic; re-attach from `MKAudio*` callbacks to LiveKit Swift SDK custom audio processor / PCM capture & render taps. |
| **Drop (MumbleKit MRC)** | Legacy Objective-C MRC / Mumble-protocol / certificate-trust plumbing superseded by LiveKit WebRTC/HTTPS/JWT. |

---

## 1. Root Shell, App Lifecycle & Platform Primitives

| NeoMumble Module | Size / Key Files | Disposition | Mumbo Target & Notes |
| --- | --- | --- | --- |
| `PlatformTypes.swift` | 468 lines | **Direct Reuse** | `clients/apple/Sources/MumboUI/PlatformTypes.swift`. Preserves `usesTabletLayout` EnvironmentKey, `PlatformImage` (`UIImage`/`NSImage`), cross-platform `Color.systemGray2..5`, `secondarySystemBackground`, and macOS/iOS 26 `#available` scroll-edge / glass modifiers. |
| `PlatformHaptics.swift` | 1 file | **Direct Reuse** | Wrap `UIImpactFeedbackGenerator` on iOS with no-op on macOS (`PlatformImpactFeedback`). |
| `MumbleApp.swift` | 531 lines | **Adapter Refactor** | Replace `@UIApplicationDelegateAdaptor(MUApplicationDelegate.self)` / `MUMacApplicationDelegate` with pure SwiftUI lifecycle. Retain `MacMainWindowConfiguration` (min 480×400, default 1100×820), `FocusedValues`, deep-link `onOpenURL`, and `AudioPluginRackManager` safe-mode recovery prompt. |
| `MumbleContentView.swift` | 23 lines | **Direct Reuse** | Lightweight `NavigationConfigurable` content-view wrapper protocol; rename to `MumboContentView`. |
| `MumbleNavigationView.swift` | 1 file | **Direct Reuse** | Adaptive navigation wrapper (macOS window toolbar vs iOS navigation bar). |
| `MumbleUIComponents.swift` | 1 file | **Direct Reuse** | Shared styling helpers and `#available(iOS 26.0, macOS 26.0, *)` Liquid Glass fallbacks. |
| `WelcomeView.swift` | 1,819 lines | **Adapter Refactor** | Keep responsive `AnyLayout` split (landscape phone ≥600pt side-by-side), recent/favourite server cards, logo glow, and VAD onboarding trigger. Replace `MUFavouriteServer` / `LanDiscoveryModel` / `MKAudio` local test calls with Mumbo server bookmarks (`https://` control-plane URLs) and `VoiceTransport`. |
| `FavouriteServerListView.swift` / `FavouriteServerEditView.swift` | 2 files | **Adapter Refactor** | Drop host/port/Murmur-password fields in favor of Mumbo Control Plane URL, display name, and optional workspace/tenant token. |
| `AppState.swift` | 582 lines | **Adapter Refactor** | Keep `@MainActor` singleton UI state, `AppToast` banner types, and `AppError`. Drop `CertTrustInfo` / `CertTrustBridge` / `MKConnection` / UDP transport notifications (`muConnectionUDPTransportStatus`) — HTTPS/TLS + LiveKit WebRTC handles transport security. |
| `SwiftRootViewController.swift` | 1 file | **Drop (MumbleKit MRC)** | Legacy UIKit hosting bridge for ObjC `MUApplicationDelegate`. Pure SwiftUI `WindowGroup` replaces it. |
| `MUStatusBarController.swift` | 1 file | **Adapter Refactor** | Optional macOS `MenuBarExtra` / status-bar mute/deafen controller wired to `VoiceTransport`. |
| `HandoffManager.swift` | 1 file | **Adapter Refactor** | Keep Apple Handoff `NSUserActivity` flow; serialize Mumbo server URL + `channelId` instead of Murmur host/port/cert. |
| `SystemMuteManager.swift` | 1 file | **Adapter Refactor** | Bind system mute observation directly to `VoiceTransport.setMuted(_:)`. |
| `Mumble-Bridging-Header.h` | 1 file | **Drop (MumbleKit MRC)** | No ObjC bridging header needed in Swift-only `clients/apple` SPM package. |

---

## 2. Channel Tree, Messaging & Administration (`Channel/`)

| NeoMumble Module | Files | Disposition | Mumbo Target & Notes |
| --- | --- | --- | --- |
| `ChannelDataModels.swift` | `ChannelDataModels.swift` | **Adapter Refactor** | Replace `MKChannel` / `MKUser` references with pure Swift value types `MumboChannel`, `MumboChannelNode`, and `MumboParticipant` (`clients/apple/Sources/MumboCore/Models.swift`). Keep `TalkingState` (driven by LiveKit active speaker events) and `UserState` mute/deafen flags. |
| `ChannelListView.swift` | 532 lines | **Adapter Refactor** | Preserve macOS toolbar mute/deafen buttons (`MacChannelAudioToolbarButton`) and compact/split channel list layout. Drive state from `VoiceTransport` instead of `serverModel.connectedUser()`. |
| `ChannelView.swift` | 2,697 lines | **Adapter Refactor** | Preserve platform layout metrics (macOS compact row height 24pt / font 13pt / indent 12pt; iOS 27pt / font 16pt / indent 16pt), split-vs-compact threshold switching, and expandable channel tree rows. Re-implement in `MumboUI/ChannelTreeView.swift` against `MumboChannelNode` + `VoiceTransport`. Split into focused subviews (<300 lines each) during migration. |
| `ChannelEditView.swift` | 1 file | **Adapter Refactor** | Wire channel create/edit/delete to `POST /api/v1/channels` and `DELETE /api/v1/channels/{id}` (update endpoint planned in M1). |
| `MessagesView.swift` / `MessageBodyTextView.swift` / `IOSMessageTextView.swift` | 3 files | **Adapter Refactor** | Reuse chat bubble layout & scrolling behavior; back message transport with LiveKit Data Channels (reliable) for ephemeral room chat and Go server history API (M2+) for persistent history. |
| `RichTextEditor*.swift` | 3 files | **Direct Reuse** | `RichTextEditor.swift`, `RichTextEditorShell.swift`, `RichTextEditorImageCompression.swift` can be reused once attached to Mumbo message attachments API instead of inline Murmur HTML blobs. |
| `UserAudioSettingsView.swift` | 1 file | **Adapter Refactor** | Preserve per-user volume slider, local mute, and per-user DSP track shortcut; map to LiveKit `RemoteAudioTrack.volume` / subscription settings. |
| `UserStatsView.swift` | 1 file | **Adapter Refactor** | Show WebRTC RTT, packet loss, jitter, and active codec from LiveKit room stats instead of Mumble UDP ping/CryptState stats. |
| `InfoViews.swift` | 1 file | **Adapter Refactor** | Server & channel info panels mapped to `MumboServerInfo` and `MumboChannel`. |
| `ChannelACL*.swift` | 4 files | **Adapter Refactor** | Keep list/row/editor UX patterns; redefine ACL model against Mumbo Go control plane RBAC/channel permissions (M2+) instead of Murmur `MKChannelACL` bitmasks. |
| `BanListView.swift`, `RegisteredUserListView.swift`, `AccessTokensView.swift` | 3 files | **Adapter Refactor** | Keep SwiftUI table/form UI shells; wire to future Mumbo admin REST endpoints. |
| `ChannelInteropTypes.swift` | 1 file | **Drop (MumbleKit MRC)** | ObjC/MumbleKit bridging types obsolete in pure Swift. |
| `ServerCertificateDetailView.swift` | 1 file | **Drop (MumbleKit MRC)** | Self-signed Murmur X.509 cert pinning is replaced by standard HTTPS/WSS TLS trust. |

---

## 3. Shared Components (`Components/`)

| NeoMumble Module | Size | Disposition | Mumbo Target & Notes |
| --- | --- | --- | --- |
| `PTTButton.swift` | 185 lines | **Adapter Refactor** | Reuse draggable floating circular PTT button, `@AppStorage` gating, scale animation, and haptic feedback. Wire press/release directly to `VoiceTransport.setMuted(false/true)` (or PTT gate). |
| `ToastView.swift` | 97 lines | **Direct Reuse** | Reuse glass-effect banner styling and max-width rules (620pt on macOS/iPad, full width on iPhone). |

---

## 4. Preferences & DAW-Style Audio Plugin Mixer (`Preferences/`)

| NeoMumble Module | Size / Files | Disposition | Mumbo Target & Notes |
| --- | --- | --- | --- |
| `PreferencesView.swift`, `+iOS.swift`, `+macOS.swift`, `+SharedViews+iOS.swift` | 4 files | **Adapter Refactor** | Preserve macOS `TabView` / `Settings` scene and iOS `NavigationStack` forms, `PTTHotkeyOption`, `AppLanguageOption`, and `MacInputDeviceOption`. Drop `WeakNetwork*` (already removed in NeoMumble) and Murmur codec/CELT-force toggles; expose LiveKit audio presets (music/voice, noise suppression, echo cancellation). |
| `PreferencesModel.swift` | 1 file | **Adapter Refactor** | Replace `NSUserDefaults` keys read by `MKAudio` with typed Swift `@Observable` / `ObservableObject` settings bound to LiveKit `AudioCaptureOptions` and `RoomOptions`. |
| `AudioPluginMixerView.swift` | 4,594 lines | **Audio Tap Refactor** | Preserve DAW-style 3-stage rack UI (**Input Track**, **Per-User Remote Track**, **Master Bus**), `TrackChainPresetDocument` JSON import/export, parameter snapshots, and bypass controls. Decompose into smaller views when porting. |
| `AudioPluginRackManager.swift` | 1 file | **Audio Tap Refactor** | Preserve safe-mode startup recovery and AU plugin lifecycle. Re-target `syncAudioUnitDSPChainForTrackKey(_:)` from `MKAudio.shared()` to Mumbo's LiveKit audio processing bridge. |
| `AudioPluginChainPresets.swift` | 1 file | **Direct Reuse** | Pure Swift `Codable` preset format for AU plugin chains. |
| `AudioBarView.swift` / `AudioMeterModel.swift` | 2 files | **Adapter Refactor** | Keep VU/peak bar rendering; feed RMS/peak values from LiveKit audio processor tap / `Participant.audioLevel`. |
| `HandoffProfilePicker.swift` | 1 file | **Adapter Refactor** | Adapt server/profile selector to Mumbo server profiles. |
| `LogSettingsView.swift` | 1 file | **Direct Reuse** | Uses `OSLog` / file log persistence controls. |
| `AboutView.swift` | 1 file | **Direct Reuse** | Update branding, links, and acknowledgements (`CREDITS` / Apache-2.0). |
| `CertificateModel.swift` / `CertificatePreferencesView.swift` | 2 files | **Drop (MumbleKit MRC)** | Client TLS certificates for Murmur authentication are replaced by account/OIDC/JWT auth on the Go control plane. |

### DAW Audio Rack Integration Strategy with LiveKit

NeoMumble's `MIXER_ARCHITECTURE.md` defines three AudioUnit insertion points, backed by Swift rack files inside `MumbleKit/src/`:
- `MKAudioInputRack.swift` (Input Track, pre-encode PCM) → map to LiveKit Swift SDK `AudioCustomProcessingDelegate` (capture processor).
- `MKAudioRemoteTrackRack.swift` (Per-User Remote Track, post-decode PCM) → map to per-participant audio track renderer / custom mixer tap (M2/M3).
- `MKAudioRemoteBusRack.swift` (Master Bus, post-mix PCM) → map to LiveKit render processor (`AudioCustomProcessingDelegate` / output tap).

**Audio Lifecycle Rule Carried Over**: Never activate microphone capture (`PlayAndRecord` / `VoiceChat`) on the Welcome screen or foreground resume alone. Only start capture when entering: (1) first-run VAD onboarding, (2) Input Settings, (3) Audio Plugin Mixer, or (4) an active channel connection.

---

## 5. Server State Management (`ServerModelManager/`)

All 12 files in `ServerModelManager/` currently wrap ObjC `MKServerModel` delegates and `MUDatabase`:

| File | Disposition | Mumbo Replacement |
| --- | --- | --- |
| `ServerModelManager.swift` | **Adapter Refactor** | Replace with `@MainActor MumboSessionStore` managing `MumboServerInfo`, `[MumboChannel]`, `VoiceTransport` state, and messages. |
| `+Entry.swift` / `+Lifecycle.swift` | **Adapter Refactor** | Fetch `/api/v1/server` + `/api/v1/channels`, request `/api/v1/channels/{id}/token`, then connect `VoiceTransport` to LiveKit `url` + `token`. |
| `+Channels.swift` | **Adapter Refactor** | Channel tree construction (`MumboChannelNode.buildTree`) + REST create/delete/switch room. |
| `+AudioState.swift` / `+Controls.swift` | **Adapter Refactor** | Delegate mute, deafen, PTT, and local audio test to `VoiceTransport`. |
| `+Messaging.swift` | **Adapter Refactor** | LiveKit Data Channel pub/sub + future Go server message history API. |
| `+Notifications.swift` / `ServerModelNotificationManager.swift` | **Adapter Refactor** | Replace `NSNotificationCenter` ObjC fan-out with Swift Observation / `@Published` properties and `AsyncStream` events. |
| `+HandoffLiveActivity.swift` | **Adapter Refactor** | Keep iOS Live Activity & Handoff state; populate from `MumboSessionStore`. |
| `+ModelState.swift` | **Adapter Refactor** | Pure Swift snapshot structs instead of `MKServerModel` delegate callbacks. |
| `+Registration.swift` | **Drop (MumbleKit MRC)** | Murmur certificate user registration is replaced by Mumbo control-plane user identity. |

---

## 6. Models (`Models/`) & Core Infrastructure (`Core/`)

| NeoMumble Module | Disposition | Mumbo Target & Notes |
| --- | --- | --- |
| `ChannelFilterManager.swift` | **Direct Reuse** | Pure Swift search/filter state over channel names & participants. |
| `FriendsManager.swift`, `IgnoreManager.swift` | **Adapter Refactor** | Persist by Mumbo user identity (`identity` string) instead of Murmur cert hash / `session`. |
| `RecentServerManager.swift` | **Adapter Refactor** | Store recent Mumbo control-plane base URLs and display names. |
| `LocalUserPreferences.swift` | **Direct Reuse** | Typed local preference helpers. |
| `TTSManager.swift` | **Direct Reuse** | `AVSpeechSynthesizer` wrapper for chat/join announcements. |
| `LanDiscoveryModel.swift` | **Adapter Refactor** | Optional Bonjour/mDNS discovery for `_mumbo._tcp` instead of `_mumble._tcp`. |
| `ServerPingModel.swift` | **Adapter Refactor** | Replace Mumble UDP ping with HTTP `GET /healthz` latency check. |
| `Core/Constants/*` | **Adapter Refactor** | Keep `UIConstants`; trim ObjC `NotificationConstants` and rebrand `StringConstants`. |
| `Core/Errors/MumbleError*.swift` | **Adapter Refactor** | Replace with `MumboAPIError` and `VoiceTransportError` (`LocalizedError`). |
| `Core/LogCategories.swift` | **Direct Reuse** | `OSLog` categories (`subsystem` updated to Mumbo bundle ID). |
| `Core/AsyncWrappers/{Connection,Certificate,Database}Async.swift` | **Drop (MumbleKit MRC)** | `MumboAPIClient` and LiveKit Swift SDK are natively `async`/`await`. |
| `Core/MumbleLogger.{h,m}` | **Drop (MumbleKit MRC)** | Use Swift `os.Logger` directly. |
| `Core/MUTestServer.swift` / `MUTestCommandRouter.swift` | **Adapter Refactor** | Optional debug-only UI automation server ported without ObjC dependencies. |

---

## 7. MumbleKit (`MumbleKit/src/`) Summary

All **ObjC/C/C++ MRC** files in `MumbleKit/src/` (`MKConnection*`, `MKCryptState*`, `CryptState.*`, `MKAudioDevice*`, `MKAudioInput.{h,m}`, `MKAudioOutput*.{h,m}`, `MKChannel*`, `MKCertificate*`, `MKAccessControl*`, and `3rdparty/{Opus,Speex,OpenSSL,ProtocolBuffers}`) are **Dropped**.

Only the three Swift AU rack helpers (`MKAudioInputRack.swift`, `MKAudioRemoteTrackRack.swift`, `MKAudioRemoteBusRack.swift`) serve as reference implementations for the LiveKit audio processing tap in M2/M3.

---

## 8. Recommended Migration Sequence

1. **M1 (Done in scaffold)**: `clients/apple` Swift Package (`MumboCore` + `MumboUI` + `MumboCoreTests`) compiling and passing `swift test` offline via the `VoiceTransport` protocol boundary.
2. **M2 (LiveKit Integration)**: Add `https://github.com/livekit/client-sdk-swift` to `clients/apple/Package.swift` and implement `LiveKitVoiceTransport: VoiceTransport`.
3. **M2 (Core Views)**: Port `WelcomeView`, `FavouriteServer*`, `PTTButton`, `ToastView`, and decomposed `ChannelView` rows onto `MumboSessionStore`.
4. **M3 (Audio Rack)**: Re-attach `AudioPluginRackManager`, `AudioPluginChainPresets`, and decomposed `AudioPluginMixerView` to LiveKit's capture/render audio processing taps.
