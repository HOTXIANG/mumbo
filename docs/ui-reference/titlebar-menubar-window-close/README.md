# Simplified Server Titlebar, Native macOS Menu Bar, Sidebar Min Width & Quit-on-Close UI Reference

> **Source baseline:** `clients/apple/` (macOS 14+ / iOS 17+, SwiftUI + native `NavigationSplitView` / `Commands` / `Window` scenes).  
> **Related Issue:** `#472` (`refactor(apple): simplify server titlebar to Mute/Deafen/Leave, move macOS actions to Menu Bar, enforce sidebar min width, and quit app on main window close`).  
> **Supersedes titlebar toolbar section of:** [`docs/ui-reference/apple-device-picker-mixer-window-titlebar/`](../apple-device-picker-mixer-window-titlebar/README.md) (left untouched for `#403` history).  
> **Cross-platform rule:** Android / Windows / Linux / Web must follow [`docs/UI_DESIGN_RULES.md`](../../UI_DESIGN_RULES.md) when replicating these layouts and interactions on their native UI SDKs.

---

## 1. Screenshots (Light & Dark Synthetic Captures, 2× Retina)

| Surface / State | Light Mode | Dark Mode | Dimensions (px, 2×) |
| --- | :---: | :---: | :---: |
| Connected macOS main window (`1100 × 760 pt`) — titlebar holds only `Mute`, `Deafen`, and red `Leave` capsule; `sidebarFooter` shows `#Lobby` status + `4 ms` with duplicate red hangup removed | ![macOS Simplified Titlebar Light](screenshots/macos-titlebar-connected-light.png) | ![macOS Simplified Titlebar Dark](screenshots/macos-titlebar-connected-dark.png) | `2200 × 1624` |
| Narrow macOS main window (`560 × 640 pt`) — sidebar stays clamped at minimum `240 pt` floor with zero clipping across search bar, channel tree rows, user rows, and footer | ![macOS Sidebar Min Width Light](screenshots/macos-sidebar-minwidth-light.png) | ![macOS Sidebar Min Width Dark](screenshots/macos-sidebar-minwidth-dark.png) | `1120 × 1384` |

> **Synthetic demo data & capture notes (zero real user data / zero PII):**
> - All 4 PNGs were captured live via macOS `screencapture -x -o -l <windowID>` from the real `MumboWorkspaceView` backed by `MockVoiceTransport`, `MumboInMemoryCredentialStore`, and an in-memory stub `URLProtocol` using RFC 2606 reserved domains (`voice.example.test`, `lk.example.test`).
> - Synthetic entities only: server `Atlas Voice`; channels `Lobby`, `Design Review`, `Engineering`, `AFK`; users `Maya Chen` (talking, self), `Alex Rivera`, `Jordan Lee` (muted), `Samira Patel`.
> - Note on `560 × 640 pt` capture: the narrow window specifically verifies the sidebar `min: 240 pt` constraint without clipping search bar, channel rows, user rows, or footer. The detail pane header wrapping at `~320 pt` detail width is a pre-existing `activeChannelVoiceBar` trait outside `#472` scope.
> - Appearance note: macOS dims window traffic lights and secondary labels when captured from an unfocused SwiftPM host process; focused app windows render them at full contrast.

---

## 2. Layout Metrics & Design Tokens

| Surface / Component | Layout & Dimensions | Styling / Semantics |
| --- | --- | --- |
| macOS server titlebar `.toolbar` (`mainToolbarContent`) | `ToolbarItemGroup(placement: .primaryAction)` attached to the detail pane. Renders **at most 3 controls**: `Mute`, `Deafen`, and `Leave` (only when `store.isVoiceActive`). No Mixer, Preferences, or `ellipsis.circle` buttons on macOS. | `Mute` (`mic.fill` / `mic.slash.fill`) and `Deafen` (`speaker.wave.2.fill` / `speaker.slash.fill`) are `30 × 24 pt` borderless buttons with `.contentTransition(.symbolEffect(.replace))`. `Leave` is a `28 × 22 pt` `Color.red` `Capsule()` with white `phone.down.fill` (`15 pt`, semibold). |
| iOS / iPadOS server titlebar `.toolbar` (`mainToolbarContent`) | `ToolbarItemGroup(placement: .primaryAction)` attached to the sidebar navigation bar. Renders `Mute`, `Deafen`, `Leave` (when `store.isVoiceActive`), and **one** `ellipsis.circle` overflow `Menu`. | Overflow menu holds all secondary actions: `Audio Plugin Mixer`, `Preferences`, `Connection Stats & Server Info`, `Moderation Console` submenu, `Show/Hide Hidden Channels`, `Create Channel`, `Refresh`, and destructive `Disconnect from Server`. |
| `sidebarFooter` | `VStack(spacing: 6)` with `.padding(.horizontal, 10)` and `.padding(.vertical, 8)`. Duplicate red `phone.down.fill` button removed. | `.ultraThinMaterial` background. Shows active identity summary + logout icon and active voice channel green dot (`7 pt`) + `#<channel>` + latency tier dot (`6 pt`) + `<N> ms` (`monospacedDigit`). |
| `NavigationSplitView` sidebar column | `.navigationSplitViewColumnWidth(min: 240, ideal: 280, max: 400)` | Prevents dragging the sidebar narrower than `240 pt`, keeping search bar, channel pills, avatars/badges, and footer intact. |

---

## 3. macOS Native Menu Bar (`MumboAppCommands`) & `MumboMacMenuBarLayout`

| Menu | Command | Shortcut | Enabled Condition | Dispatch |
| --- | --- | :---: | --- | --- |
| **Mumbo** (App Menu) | `Settings…` | `⌘,` | Always | Native SwiftUI `Settings` scene (`PreferencesView`) |
| **File** | `Show Mumbo` | `⌘0` | Always | `appDelegate.reopenMainWindow()` |
| **Server** | `Connection Stats & Server Info…` | `⌘I` | `isConnectedToServer` | Reopen main window + `.mumboOpenConnectionStats` |
| **Server** | `Refresh` | `⌘R` | `isConnectedToServer` | `store.refreshChannelsAndPresence()` |
| **Server → Moderation Console** | `Operator Sign In…` / `Operator Session (<role>)` | — | `isConnectedToServer` | Reopen main window + `.mumboOpenAdminAuth` |
| **Server → Moderation Console** | `Ban List…` | — | `isConnectedToServer && isAdminAuthenticated` | Reopen main window + `.mumboOpenBanList` |
| **Server → Moderation Console** | `Registered Users…` | — | `isConnectedToServer && isAdminAuthenticated` | Reopen main window + `.mumboOpenRegisteredUsers` |
| **Server** | `Disconnect from Server` | `⌘⇧K` | `isConnectedToServer` | `store.disconnectFromServer()` |
| **Channel** | `Create Channel…` | `⌘N` | `isConnectedToServer` | Reopen main window + `.mumboCreateChannel` |
| **Channel** | `Show/Hide Hidden Channels` | `⌘⇧H` | `isConnectedToServer` | `store.toggleShowHiddenChannels()` |
| **Voice** | `Mute` / `Unmute` | `⌘⇧M` | `isConnectedToServer && !isServerMuted && !isServerDeafened` | `store.toggleMute()` |
| **Voice** | `Deafen` / `Undeafen` | `⌘⇧D` | `isConnectedToServer && !isServerDeafened` | `store.toggleDeafen()` |
| **Voice** | `Leave Voice Channel` | `⌘⇧L` | `isVoiceActive` | `store.leaveChannel()` |
| **Window** | `Audio Plugin Mixer…` | `⌘⇧E` | Always | `openWindow(id: MumboWindowID.audioMixer)` |

---

## 4. Interaction & Window Lifecycle Logic

1. **Single Leave/Hangup Button:**
   - Exactly **one** `phone.down.fill` button exists in the entire connected UI (`mainToolbarContent`), shown only when `store.isVoiceActive`.
   - The duplicate button previously in `sidebarFooter` is removed; `sidebarFooter` remains status-only for the active channel and latency.
2. **macOS Quit-on-Main-Window-Close (`MumboWindowClosePolicy`):**
   - `shouldTerminateAfterLastWindowClosed = true`.
   - `actionForMainWindowClose(isConnectedToServer:isVoiceConnected:isTerminating:)` always returns `.closeNormally`.
   - `MumboMainWindowDelegateProxy` is attached **only** to the main window; closing secondary windows (`Settings`, standalone `Audio Plugin Mixer`) closes only that window and leaves the app running.
   - Closing the main window dispatches `NSApp.terminate(nil)` on the main queue. `applicationShouldTerminate(_:)` records `.terminating` on `AudioPluginRackManager.shared`, returns `.terminateLater` when connected/in-voice/loopback is active, executes graceful teardown (`store.disconnectFromServer()` or `store.handleApplicationWillTerminate()`) with a 2-second safety timeout so shutdown cannot hang, and replies `true` to complete termination even if secondary windows are open.
3. **Notification Handler Isolation:**
   - The 5 new menu-bar notification observers (`mumboOpenConnectionStats`, `mumboOpenAdminAuth`, `mumboOpenBanList`, `mumboOpenRegisteredUsers`, `mumboCreateChannel`) live in `MumboMenuBarActionModifier` and guard `store.isConnectedToServer` (plus `store.isAdminAuthenticated` for Ban List and Registered Users).
4. **Cross-Platform Replication Notes:**
   - Desktop platforms (Windows WinUI 3, Linux GTK4) should keep the main window header limited to `Mute`, `Deafen`, and `Leave` (when in voice), place secondary server/channel/moderation/utility commands in the native menu bar/command bar, enforce a `>= 240 pt` sidebar minimum width, remove duplicate hangup buttons in the sidebar footer, and quit cleanly (tearing down active voice connections) when closing the primary window.
   - Compact/mobile platforms (Android Jetpack Compose, iOS/iPadOS) retain `Mute`, `Deafen`, `Leave`, and a single overflow menu (`ellipsis.circle` / equivalent) carrying all secondary actions.
