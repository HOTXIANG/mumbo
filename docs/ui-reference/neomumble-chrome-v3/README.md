# NeoMumble Chrome v3 — Apple-First Benchmark Reference

> **Source baseline:** `clients/apple/Sources/MumboUI/{ChannelTreeView.swift,UserProfileSupport.swift,MessagesView.swift,MumboRootView.swift}`, `clients/apple/Sources/MumboCore/{Models.swift,ModerationModels.swift,MumboAPIClient.swift,MumboSessionStore.swift,TrayStatus.swift}`, and `clients/apple/Sources/MumboApp/MumboApp.swift` (macOS 14+ / iOS 17+, SwiftUI + Liquid Glass on OS 26+ with `.regularMaterial` / `.ultraThinMaterial` fallback on earlier OSes).
> **Related Issues:** `#532` (Apple Chrome v3 benchmark), `#531` (server ACL `move` permission & `POST /api/v1/channels/{id}/participants/{identity}/move`), `#525` (iMessage Chat v2 benchmark preserved), `#472` (minimal 3-button titlebar preserved).
> **Cross-platform rule:** Windows, Linux, Web, and Android must follow [`docs/UI_DESIGN_RULES.md`](../../UI_DESIGN_RULES.md) and faithfully replicate these v3 tokens, glow rules, concentric pill geometry, icon-only hangup, drag-and-drop / picker move UX, and pull-to-reveal capsule search bar on their native UI SDKs.

---

## 1. Screenshots (Light & Dark Synthetic Captures, 2× Retina)

| View / State | Light Mode | Dark Mode | Source / PNG (`px`, 2×) |
| --- | :---: | :---: | :---: |
| **Full-window baseline — Sidebar chrome v3** (`sidebar-search-revealed`): real `MumboApp` `NavigationSplitView` with revealed `Capsule()` search bar (`Filter channels or users`), `Maya` DM unread red `1` badge, `#Lobby (E2EE)` unread red `3` badge, `#Studio A` active, and concentric `Deafen \| Mute \| Leave` toolbar pill with icon-only red `phone.down.fill` hangup | ![Sidebar v3 Light](screenshots/macos-chrome-v3-sidebar-light.png) | ![Sidebar v3 Dark](screenshots/macos-chrome-v3-sidebar-dark.png) | `WindowGroup(Mumbo)/SidebarSearchRevealed` (`2200 × 1640` px) |
| **Isolated micro-state matrix (`*-component-matrix-*` exception — does NOT replace full-window baselines):** concentric sender header pills (`D = H - 2p`) across `20pt` / `24pt` / `32pt` / `40pt` heights, talking avatar vs. bare silhouette states (idle & talking), icon-only hangup vs. `#472` toolbar trio, revealed `Capsule()` search bar, and `MoveParticipantChannelPickerSheet` (unmodified production components) | ![Components v3 Light](screenshots/macos-chrome-v3-components-light.png) | ![Components v3 Dark](screenshots/macos-chrome-v3-components-dark.png) | `*-component-matrix-*` exception from `#784` (`f71a7539`, `1520 × 1360` px) |

### Capture Provenance & Parity Check (`#787`)

- **Full-window baseline (`macos-chrome-v3-sidebar-{light,dark}.png`):**
  - Real `MumboApp` scene: `WindowGroup(Mumbo)/SidebarSearchRevealed` (staged `MumboUIReferenceCapture.app`, `host_macos=27.3.1`, `linked_sdk=27.3`, `sdk_build=26C57`, `macOS Version 27.3.1 (Build 26C91)`, arm64).
  - Reproducible command: `scripts/capture-macos-ui-reference.sh --scenario sidebar-search-revealed --scheme both --backdrop gradient --out-dir /tmp/mumbo-real-captures`
  - Capture method: `/usr/sbin/screencapture -x -o -l <windowNumber>` via real WindowServer composition (zero `cacheDisplay` / `ImageRenderer` fallback).
  - Assertions: light `windowNumber=31087`, `appIsActive=true`, `windowIsKey=true`, `883931` B; dark `windowNumber=31107`, `appIsActive=true`, `windowIsKey=true`, `857841` B.
- **Component-matrix exception (`macos-chrome-v3-components-{light,dark}.png`):** Retained with its existing filename strictly under the narrow `*-component-matrix-*` exception (`docs/UI_DESIGN_RULES.md`) to preserve isolated micro-state comparisons (concentric pill heights, talking avatar states, and `MoveParticipantChannelPickerSheet`) rendered from unmodified production components in focused active key-window state under `#784` (`f71a7539`, `1520 × 1360` px). It does **not** replace the full-window `MumboApp` baseline above.
- **Layout & control-placement parity check:** Visually inspected Light & Dark `sidebar-search-revealed` PNGs — active full-color red/yellow/green traffic lights, revealed `Capsule()` search bar aligned cleanly inside the sidebar with no clipping or scrollbar flash, unclipped `Deafen | Mute | Leave` Liquid Glass pill, red unread badges (`1` on DM, `3` on `#Lobby (E2EE)`), and authentic Liquid Glass translucency.
- **Synthetic fixture attestation:** 100% synthetic identities (`Alex`, `Maya`, `Sam`, `Pat`, `Bob`, `Jordan`), channels (`Mumbo HQ`, `Studio A`, `Lobby (E2EE)`, `Lobby`, `Ops`, `Stage`), messages, and procedural PNG artwork. Zero real hosts, credentials, tokens, stream keys, local paths, or PII.

---

## 2. Avatar-Only Talking Glow (`MumboTalkingAvatarStyle`)

| Surface | Idle | Talking |
| --- | --- | --- |
| User row background & border (`UserRowView`) | `.clear` (friend pink tint preserved only when `!isTalking`) | **`.clear`** — zero full-row green fill (`0.11` removed) and zero full-row green border (`0.28` removed) |
| Missing avatar (`usesBarePlaceholder: true`) | Bare `person.fill` in `.secondary`, zero circle fill/ring | Bare `person.fill` in `.green`, `.shadow(color: .green.opacity(0.72), radius: 5)`, zero circle fill/ring |
| Loaded circular avatar (`usesBarePlaceholder: true`) | Circular clipped image, zero outer ring/tint | Circular clipped image + `Circle().strokeBorder(Color.green, lineWidth: 1.75)` + `.shadow(color: .green.opacity(0.68), radius: 5)` |
| Inspector / Settings (`usesBarePlaceholder: false`) | Unchanged circular placeholder | Unchanged circular placeholder (`UserProfileInspectorPopover`, `SelfProfilePreferencesSection`) |

- Honors `@Environment(\.accessibilityReduceMotion)` (disables `.easeOut(duration: 0.10)` transition when Reduce Motion is enabled).

---

## 3. Channel Move UX & ACL Contract (`#531`)

- **Authorization rule (`MumboSessionStore.canMoveParticipant`):**
  - Moving **self** is always allowed across different channels (`joinChannel`).
  - Moving **another participant** requires either `canModerateParticipants` (admin fallback) or `move == true` (`EffectivePermissions.move`) on **both** the source and target channels.
  - Older servers omitting `"move"` decode safely as `false`.
- **REST contract (`MumboAPIClient.moveChannelParticipant`):**
  - `POST /api/v1/channels/{id}/participants/{identity}/move`
  - Header-only auth: `Authorization: Bearer <active LiveKit join JWT>` (zero query-string tokens, zero `X-Mumbo-Identity`, zero body identity).
  - Request (`MoveChannelParticipantRequest`, no unknown fields): `{ "target_channel_id", "reason"?, "password"? }`.
  - Success (`200 OK`, `AdminModerationResponse`): supports both `move_mode: "sfu_move"` and `move_mode: "rpc_switch"`.
  - Async stale-scope guard captures and validates `(sessionScopeGeneration, currentServerKey, activeBookmark?.identity, activeJoinToken)` before mutating state.
  - `403 channel_password_required` / `invalid_channel_password` presents `ChannelPasswordPromptSheet` retry without logging or displaying the entered password.
  - All other errors (`400`/`401`/`403`/`404`/`409`/`429`/`501`/`502`/`503`/`504`) map via `MumboSessionStore.describeMoveError` without dropping the active session.
- **Interaction surfaces:**
  - **macOS:** Native `.draggable(MumboDraggedParticipant)` on movable user rows + `.dropDestination(for: MumboDraggedParticipant.self)` on both pinned and tree channel rows, with solid `1.75pt` accent border highlight when targeted and same-channel drop rejection.
  - **iOS / iPadOS:** Context menu `"Move to Channel…"` (shown whenever moving self, holding `move` ACL, or moderating — not gated solely behind `canModerate`) opens `MoveParticipantChannelPickerSheet` (searchable hierarchical list disabling the current channel and unauthorized targets).
  - **Accessibility:** VoiceOver label `"Move <name> to channel"` on move menu items and drag previews.

---

## 4. Concentric Chat Sender Pill (`MumboChatHeaderMetrics`)

```text
H = max(contentHeight, 2 * p + 12)     // Outer capsule height (24pt default, @ScaledMetric)
R = H / 2                              // Outer capsule left semicircle radius
D = H - 2 * p                          // Circular avatar diameter (18pt default)
r = R - p                              // Circular avatar radius
avatarCenter = (R, R)                  // Exact center match with capsule left semicircle
```

- Equal leading, top, and bottom padding `p = 3pt` (`@ScaledMetric(relativeTo: .caption)`) keeps the circular avatar strictly concentric with the outer `Capsule()` across Dynamic Type scales (`20pt`, `24pt`, `28pt`, `36pt`, `44pt`).
- Trailing padding remains `10pt` (`MumboChatStyle.headerHorizontalPadding`).
- PM pills (`PM to …` / `PM from …`) retain symmetric `10pt × 4pt` padding.

---

## 5. Icon-Only Red Hangup & `#472` Minimal Titlebar

- `MumboMacToolbarLayout` remains strictly **3 buttons on macOS** (`Mute`, `Deafen`, `Leave` when in voice) and `Mute`, `Deafen`, `Leave`, `More` on iOS/iPadOS.
- Leave Voice button renders only `Image(systemName: "phone.down.fill")` tinted `.red` (`16pt`, `.semibold`) inside a `28 × 24pt` `.contentShape(Rectangle())` hit target — zero red capsule background fill.
- VoiceOver label and tooltip remain `"Leave Voice Channel"`.

---

## 6. Hidden-by-Default Pull-to-Reveal `Capsule()` Search Bar (`SidebarSearchState`)

| Transition | Trigger | `shouldShowBar` | Focus |
| --- | --- | :---: | :---: |
| Initial / Disconnected | Default state | `false` (`0pt` height) | `false` |
| Sub-threshold pull | `offset < 28pt` | `false` | `false` |
| Top pull / overscroll | `offset >= 28pt` | `true` | `false` |
| Keyboard shortcut | `Cmd+F` (`Channel → Filter Channels…`, `.mumboFocusSidebarSearch`) | `true` | `true` |
| Typing query | `!query.isEmpty` | `true` (pinned even when unfocused) | either |
| Clear & unfocus / `Esc` / blank-area tap | `query.isEmpty && !isFocused` | `false` (`0pt` height) | `false` |

- Uses `Capsule()` shape with `.glassEffect(.regular.interactive(), in: Capsule())` on OS 26+ and `Color.systemGray5` capsule fallback on earlier OSes.
- Honors `@Environment(\.accessibilityReduceMotion)` (opacity fade `0.12s` vs. spring `response: 0.28, dampingFraction: 0.86`).

---

## 7. Native Liquid Glass Scroll Edge Blur Policy (`#533`)

- **Shared modifier:** `MumboScrollEdgeEffectModifier` / `View.mumboScrollEdgeEffect(edges:style:hasContent:)` in `clients/apple/Sources/MumboUI/PlatformTypes.swift` (`MumboScrollEdgeStyle`: `.soft`, `.hard`, `.automatic`, `.hidden`).
- **Legacy wrapper:** `ChannelTopScrollEdgeModifier` remains source-compatible and delegates to `MumboScrollEdgeEffectModifier(edges: .top, style: alwaysTransparent ? .hidden : (hasContent ? .soft : .automatic), hasContent: alwaysTransparent ? false : hasContent)`.
- **Axis & empty-state mapping across all 24 `MumboUI` `ScrollView` / `List` containers:**
  - Vertical `ScrollView` / `List` containers (20 total, including `MoveParticipantChannelPickerSheet`): `.mumboScrollEdgeEffect(edges: [.top, .bottom], style: .soft, hasContent: ...)`.
  - Horizontal `ScrollView(.horizontal, showsIndicators: false)` strips (4 total: `AudioPluginMixerView.compactTrackStrip`, `AudioPluginPickerSheet.categoryFilterBar`, `LiveStageView.onDemandWatchShelf`, `MessagesView.composerArea` attachment strip): `.mumboScrollEdgeEffect(edges: [.leading, .trailing], style: .soft, hasContent: ...)`.
  - SwiftUI `Form` containers are intentionally excluded (system-managed grouped inset chrome).
  - `hasContent` gating hides scroll edge blur when empty-state branches are rendered so empty lists/timelines remain clean in both Light and Dark appearances.
- **OS & toolchain fallback matrix (zero fake `LinearGradient` / `VisualEffectView` overlays):**

| Compiler / OS | Behavior |
| --- | --- |
| Swift `>= 6.2` on macOS 26+ / iOS 26+ | Unconditional native `.scrollEdgeEffectStyle(nativeStyle, for: edges).scrollEdgeEffectHidden(isHidden, for: edges)` (preserves SwiftUI view identity when `hasContent` or `style` changes; maps `.soft/.hard/.automatic` directly and `.hidden` to `nil`). Reduce Transparency is handled natively by SwiftUI Liquid Glass. |
| macOS 14–15 / iOS 17–18, or Swift `< 6.2` | Safe no-op returning `content` unchanged — unmodified native scroll container, zero custom blur hacks, zero availability crashes. |

- **Chrome preservation:** Applied directly to each `ScrollView` / `List` so `ChannelTreeView`'s sibling pull-to-reveal `Capsule()` search bar (`Cmd+F` / overscroll) and `MessagesView`'s `.safeAreaInset(edge: .bottom, spacing: 0)` composer and overlaid `scrollToBottomButton` remain crisp and fully interactive.

---

## 8. Preserved v2 / Prior Benchmarks

- `#472` minimal titlebar (`MumboMacToolbarLayout`)
- `#506` Quick Look / `Cmd+V` paste
- `#520` muted local mic meter
- `#521` Retina `ImageIO` previews & Quick Look preloading
- `#525` uniform `18pt` 4-corner bubbles, Photo Stack gesture lock, authoritative read receipts, and iMessage composer (`+` menu & conditional embedded `↑` button)
