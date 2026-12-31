# Mobile Compact Navigation Reference (Apple Benchmark)

> **Source baseline:** `clients/apple/Sources/MumboUI/MumboRootView.swift`, `clients/apple/Sources/MumboCore/MumboSessionStore.swift`, `clients/apple/Sources/MumboUI/Resources/Localizable.xcstrings`
> **Related Issues:** `#1031` (Apple compact iOS two-tab navigation), `#1032` (downstream Android/Web parity)
> **Companion reference:** [`docs/UI_DESIGN_RULES.md`](../../UI_DESIGN_RULES.md), [`docs/ui-reference/liquid-glass-materials/README.md`](../liquid-glass-materials/README.md)

---

## 1. Visual References (NeoMumble iPhone Light / Dark)

| Tab | Light | Dark |
| --- | --- | --- |
| **Channels** | [`iphone-channels-light.png`](../neomumble/screenshots/iphone-channels-light.png) | [`iphone-channels-dark.png`](../neomumble/screenshots/iphone-channels-dark.png) |
| **Messages** | [`iphone-messages-light.png`](../neomumble/screenshots/iphone-messages-light.png) | [`iphone-messages-dark.png`](../neomumble/screenshots/iphone-messages-dark.png) |

---

## 2. Adaptive Workspace Layout State Machine (`MumboAdaptiveWorkspaceLayout`)

`MumboAdaptiveWorkspaceLayout.root(isConnected:isRegularWidth:activePage:)`:

| `isRegularWidth` | `isConnected` | `activePage` | Result (`Root`) | Behavior |
| :---: | :---: | :---: | :---: | --- |
| `true` (iPad regular) | any | any | `.splitView` | Keeps one persistent `NavigationSplitView` across connect/disconnect and Audio Plugin Mixer. |
| `false` (iPhone compact) | `false` | `.channels` | `.compactWelcome` | Single-column Welcome view. |
| `false` (iPhone compact) | `false` | `.audioMixer` | `.audioMixer` | Standalone `AudioPluginMixerView` wrapped in `NavigationStack` (`.toolbar(.hidden, for: .navigationBar)`), back title `"Back"` returns to `.compactWelcome`. |
| `false` (iPhone compact) | `true` | `.channels` | `.compactConnected` | Native SwiftUI `TabView(selection: $compactTab)` inside `MumboCompactConnectedTabHost`. |
| `false` (iPhone compact) | `true` | `.audioMixer` | `.audioMixer` | Standalone `AudioPluginMixerView` wrapped in `NavigationStack` (`.toolbar(.hidden, for: .navigationBar)`), back title `"Channels"` returns to `.compactConnected` with `compactTab = .channels`. |

`MumboCompactConnectedTabHost` is a concrete `private struct ...: View` (not an inline closure) to stay well within the `8_192`-byte `IOSStackBudgetRegressionTests` budget for `MumboWorkspaceView.Body` and `MessagesView.Body`.

---

## 3. Compact Two-Tab `TabView` Contract

| Property | Tab 1 — `Channels` | Tab 2 — `Messages` |
| --- | --- | --- |
| Enum case (`MumboCompactWorkspaceTab`) | `.channels` | `.messages` |
| Root container | `NavigationStack` wrapping `MumboConnectedSidebarHost` | `NavigationStack` wrapping `MumboWorkspaceDetailHost` |
| Label (`en` / `zh-Hans`) | `"Channels"` / `"频道"` | `"Messages"` / `"消息"` |
| SF Symbol | `person.3.fill` | `bubble.left.fill` |
| Navigation title | `store.serverInfo?.name ?? "Mumbo"` | Active DM peer resolved display title when `directMessageTarget != nil`; otherwise `selectedChannel.map { "# \($0.name)" } ?? ""` |
| Title display mode | `.automatic` | `.inline` |
| Toolbar | Shared `MumboWorkspaceToolbarContent` (`[Deafen \| Mute \| Leave \| More]`) | Shared `MumboWorkspaceToolbarContent` (`[Deafen \| Mute \| Leave \| More]`) |
| Badge | None | `MumboCompactTabRouter.messagesBadgeText(for: store.totalUnreadCount)` |
| Material / Chrome | Native iOS 26 Liquid Glass floating tab bar; automatic native UIKit tab bar fallback on iOS 17–25 (zero custom blur shaders over scrolling content) | Same native `TabView` chrome; `MessagesView` composer uses `.safeAreaInset(edge: .bottom, spacing: 0)`, `.scrollDismissesKeyboard(.interactively)`, and soft scroll-edge effect directly above the tab bar |

---

## 4. Auto-Switch Rules (`MumboCompactTabRouter`)

| Trigger / Entrypoint | State Update | Destination Tab |
| --- | --- | :---: |
| Open direct message (`openDirectMessage` via sidebar conversation, new DM candidate, participant action, profile sheet, inline DM trigger, or notification) | Sets `directMessageTarget` and `store.setFocusedDirectPeer(...)` | `.messages` |
| Tap **"Watch Live"** (`onWatchLive`) | Stops outbound typing if switching from DM, sets `selectedChannelID = channel.id`, clears `directMessageTarget = nil`, sets `store.setFocusedChannel(channel.id)` then `store.setFocusedDirectPeer(nil)`, preserves existing join-or-watch logic | `.messages` |
| Open pending notification destination (`.channel` or `.directMessage`) | Updates selection/DM target and `activePage = .channels` | `.messages` |
| Select or join channel in `Channels` (`onSelectChannel`, `onJoinChannel`) | Updates `selectedChannelID` / starts `joinChannel` | `.channels` (stays put) |
| Disconnect from server (`onDisconnect`) | Clears DM target, resets `activePage = .channels` | `.channels` |
| Back from connected compact Audio Plugin Mixer | Sets `activePage = .channels` | `.channels` (matches Back label `"Channels"`) |

---

## 5. Unread Badge Semantics

- **`Messages` tab badge source:** `store.totalUnreadCount` (`unreadTracker.totalCount` = all unread channel messages + all unread direct messages).
- **Formatting:** `MumboCompactTabRouter.messagesBadgeText(for:)`:
  - Returns `nil` for `count <= 0` so SwiftUI hides the badge.
  - Delegates `count > 0` to `MumboDirectMessagePolicy.cappedBadgeText(for:)` (`"1"`..`"99"`, `"99+"` for `>= 100`).
  - `MumboDirectMessagePolicy.cappedBadgeText(for: 0)` remains `"0"` unchanged.
- **Distinct from OS app-icon / Dock badge:** `store.totalUnreadBadgeCount` (channel mentions + direct messages only, used by `MumboNotificationPresenter` / `MumboApp`) is **unchanged**.

---

## 6. Unread-Visibility Gating (`isConversationSurfaceVisible`)

`MumboSessionStore.isConversationSurfaceVisible` (default `true`, reset to `true` in session reset) is intentionally separate from `isApplicationActive` so hidden compact tabs never pause server latency polling or foreground lifecycle:

- **Visibility rule (`MumboCompactTabRouter.isConversationSurfaceVisible`):**
  - macOS: always `true`.
  - iPadOS regular width (`horizontalSizeClass == .regular`): `activePage == .channels`.
  - iOS compact width (`horizontalSizeClass == .compact`): `activePage == .channels && compactTab == .messages` while connected.
- **Store helpers gated by `isConversationSurfaceVisible`:**
  - `isChannelFocusedForNotifications(_:)`
  - `isDirectPeerFocusedForNotifications(_:)`
  - `isFocusedChannelEligibleForAutoRead(_:)`
  - `isFocusedDirectPeerEligibleForAutoRead(_:)`
  - `reportLatestReadForFocusedConversationIfEligible(notifyConversationRead:)`
- **Transition behavior:**
  - Switching away from `Messages` (to `Channels` or `AudioPluginMixerView`) calls `store.setConversationSurfaceVisible(false)` and passes `isWindowActive: store.isApplicationActive && isConversationVisible` into `MessagesView` so incoming messages accumulate unreads and keep notification eligibility.
  - Returning to `Messages` calls `store.setConversationSurfaceVisible(true)` and triggers `reportLatestReadForFocusedConversationIfEligible()` for the currently focused conversation only.
  - Redundant calls with the unchanged boolean are no-ops.

---

## 7. Cross-Platform Parity Matrix (Android & Web — Downstream `#1032`)

| Surface / Capability | Apple (`clients/apple`, `#1031`) | Android (`clients/android`) | Web (`clients/web`, compact viewport) |
| --- | --- | --- | --- |
| Navigation shell | Native SwiftUI `TabView` (iOS 26 Liquid Glass pill / iOS 17–25 native tab bar) | Material 3 / custom floating pill `NavigationBar` matching Apple 2-tab geometry | Responsive bottom tab bar matching Apple 2-tab geometry |
| Tabs & labels | `Channels` (`person.3.fill`) / `Messages` (`bubble.left.fill`) | `Channels` (`频道`) / `Messages` (`消息`) with matching group/bubble iconography | `Channels` (`频道`) / `Messages` (`消息`) with matching group/bubble iconography |
| Tab bar badge | `totalUnreadCount` (all channel unreads + DMs), hidden at `0`, capped `"99+"` | Same `totalUnreadCount` rule, hidden at `0`, capped `"99+"` | Same `totalUnreadCount` rule, hidden at `0`, capped `"99+"` |
| Auto-switch triggers | Open DM, Watch Live (clears DM), notification destination → `Messages`; select/join channel & disconnect → `Channels` | Same exact transitions | Same exact transitions |
| Top bar / toolbar | Server name on `Channels`; DM name or `# <channel>` on `Messages`; shared `[Deafen \| Mute \| Leave \| More]` | Mirror titles and `[Deafen \| Mute \| Leave \| More]` actions | Mirror titles and `[Deafen \| Mute \| Leave \| More]` actions |
| Connected Mixer return | `NavigationStack` wrapper + Back `"Channels"` → `.channels` | Equivalent full-screen Mixer route returning to `Channels` | Equivalent route returning to `Channels` |
| Hidden-tab unread guard | `isConversationSurfaceVisible` + `isWindowActive` gating | Suppress read cursor/auto-clear while `Messages` tab or route is hidden; clear active conversation on return | Suppress read cursor/auto-clear while `Messages` tab is hidden; clear active conversation on return |
| Composer bottom inset | `.safeAreaInset(edge: .bottom, spacing: 0)` + interactive keyboard dismiss above tab bar | `imePadding()` + bottom bar inset without double padding | Sticky/flex composer above bottom tab bar with `env(safe-area-inset-bottom)` |
