# iMessage Chat v2 — Apple-First Benchmark Reference

> **Source baseline:** `clients/apple/Sources/MumboUI/{IMessageBubbleShape.swift,IMessagePhotoStackView.swift,MessagesView.swift,ChannelTreeView.swift,MumboRootView.swift}` and `clients/apple/Sources/MumboCore/{Models.swift,MumboAPIClient.swift,MumboSessionStore.swift}` (macOS 14+ / iOS 17+, SwiftUI + Liquid Glass on OS 26+ with `.regularMaterial` / `.ultraThinMaterial` fallback on earlier OSes).
> **Supersedes (for v2 layout/interaction):** [`docs/ui-reference/imessage-chat/`](../imessage-chat/README.md) (keeps baseline spring motion & Photo Stack geometry tokens unchanged except where updated below).
> **Related Issues:** `#525` (Apple benchmark), `#523` (server read receipts & 1024px thumbnails), `#521` (Retina `ImageIO` previews & Quick Look preloading).
> **Cross-platform rule:** Windows, Linux, Web, and Android (Wave 18C `#526`–`#529`) must follow [`docs/UI_DESIGN_RULES.md`](../../UI_DESIGN_RULES.md) and faithfully replicate these v2 tokens, corner geometry, gesture locking, composer ergonomics, context menu matrix, and read-receipt contracts on their native UI SDKs.

---

## 1. Screenshots (Light & Dark Synthetic Captures, 2× Retina)

| View / State | Light Mode | Dark Mode | Dimensions (pt) |
| --- | :---: | :---: | :---: |
| Full chat timeline v2 (`MessagesView`): uniform `18pt` 4-corner grouped bubbles (`.first` / `.middle` / `.last`, zero `5pt` inner corner pinching), outgoing blue gradient bubble with `Read by 2` caption, 4-image fanned Photo Stack with `1 / 4` badge & Grid toggle, 3-dot wave typing capsule, and empty iMessage composer (single left `+` button, zero external buttons, hidden trailing `↑` button) | ![Chat v2 Light](screenshots/macos-imessage-v2-chat-light.png) | ![Chat v2 Dark](screenshots/macos-imessage-v2-chat-dark.png) | `620 × 920` |
| v2 component matrix & chrome reference: uniform `18pt` bubble corners (incoming & outgoing `.single` / `.first` / `.middle` / `.last`), `Read` (DM) & `Read by 2` (channel) captions, empty composer (no `↑`) vs. populated composer (embedded `↑` inside right edge), consolidated `+` menu items with active Streams badge, and sidebar unread badges (`3`, `99+`) + channel context menu actions | ![Components v2 Light](screenshots/macos-imessage-v2-composer-and-menu-light.png) | ![Components v2 Dark](screenshots/macos-imessage-v2-composer-and-menu-dark.png) | `780 × 760` |

> **Synthetic demo data & capture notes (zero real credentials / zero PII):**
> - Captured directly from real `MumboUI` views on macOS `27.3.1` (`26C91`) in verified focused active key-window state (`NSApp.isActive && window.isKeyWindow`) via macOS WindowServer (`/usr/sbin/screencapture -x -o -l <windowNumber>`) at 2× Retina (`1240 × 1840` and `1560 × 1520` px; zero `cacheDisplay` / unfocused bitmap fallback; losslessly optimized PNGs).
> - All identities (`Maya`, `Alex`, `Sam`), channel (`Studio-Lobby`), RFC 2606 links (`https://example.org/studio-notes`), and procedural PNG cards (`Sunset Ridge`, `Ocean Dusk`, `Studio Acoustic`, `Alpine Mist`) are 100% synthetic.

---

## 2. Uniform Bubble Corner Tokens (`IMessageCornerRadii`)

| Position | Incoming (`.leading`, LTR) `[TL, TR, BL, BR]` | Outgoing (`.trailing`, LTR) `[TL, TR, BL, BR]` | Tail Shown |
| --- | --- | --- | :---: |
| `.single` | `[18, 18, 18, 18]` | `[18, 18, 18, 18]` | **Yes** |
| `.first` | `[18, 18, 18, 18]` | `[18, 18, 18, 18]` | No |
| `.middle` | `[18, 18, 18, 18]` | `[18, 18, 18, 18]` | No |
| `.last` | `[18, 18, 18, 18]` | `[18, 18, 18, 18]` | **Yes** |

- **v2 change:** `IMessageCornerRadii.resolve(...)` now delegates to `IMessageCornerRadii.uniform(radius: outerRadius)` (`18pt` default) so **all four corners** are mathematically identical across `.single`, `.first`, `.middle`, and `.last` on both incoming and outgoing sides (both LTR and RTL).
- `IMessageBubbleMetrics.groupedCornerRadius` remains defined for source compatibility only and is no longer applied to bubble corners.
- Tail suppression before trailing image attachments, `7pt` spine alignment padding, and RTL mirroring remain identical to v1.

---

## 3. Photo Stack Gesture Deconfliction & Retina Preview Rules

### Gesture Priority & Direction Lock (`IMessagePhotoStackGestureLock`)
- Deck drag gesture upgraded from `.gesture(DragGesture(minimumDistance: 12))` to **`.highPriorityGesture(DragGesture(minimumDistance: 6))`**.
- Initial drag vector is locked once `max(|dx|, |dy|) >= 6pt`:
  - `|dx| >= |dy| * 0.9` → `.horizontal` (cycles stack cards; commit threshold `48pt`).
  - Otherwise → `.vertical` (yields to scroll without flipping cards).
- Outer timeline left-swipe timestamp reveal (`DragGesture(minimumDistance: 14, coordinateSpace: .named("mumbo-chat-scroll"))`) is **gated on all three conditions**:
  1. `!isPointerInsidePhotoStack` (fired via `onInteractionLockChange(true)` on macOS hover or drag start, cleared on exit/end/disappear);
  2. `!isDraggingPhotoStack`;
  3. `value.startLocation` is **outside** every registered Photo Stack frame (`PhotoStackFramesPreferenceKey`).
- If any guard trips, `swipeRevealOffset` is immediately held/reset to `0`.

### Retina `ImageIO` Decoding & Quick Look Preloading
- `IMessagePhotoStackView` accepts `@Environment(\.displayScale)` and optional `prefetchCache: AttachmentPrefetchCache?`.
- Thumbnails decode via `MumboImageIODecoder.decodeThumbnail(from:maxPixelSize:displayScale:mimeType:)` bounded to `ceil(logicalSize × clamp(displayScale, 1, 4))`.
- When server thumbnail physical pixels fall below `logicalSize × displayScale` (`MumboRetinaDecodeTarget.shouldUpgradeToOriginal`), the view upgrades `.thumb` → `.original` via `prefetchCache.loadOriginal(...)`.
- On macOS hover, single images, top stack cards, and grid tiles call `prefetchCache.prefetchOriginal(...)` (cancelling cleanly on hover exit/disappear when no foreground Quick Look open awaits it).
- Switching servers/identities (`store.sessionScopeGeneration`) invokes `AttachmentPrefetchCache.shared.clearAll()` so cached `.original` files never leak across servers.

---

## 4. Removed `activeChannelVoiceBar`, Titlebar & Context Menu Matrix

- **`activeChannelVoiceBar` removed** from `MumboRootView.detailView` to reclaim vertical timeline space and eliminate duplicated sidebar controls.
- During an active channel switch transition (`!store.channelSwitchTransition.isIdle`), only a compact transient `ChannelSwitchStatusCapsule` + `ChannelSwitchProgressBar` strip is shown.
- **`#472` minimal titlebar preserved unchanged (`MumboMacToolbarLayout`):**
  - macOS: `Mute` / `Deafen` / `Leave` (when in voice).
  - iOS / iPadOS: `Mute` / `Deafen` / `Leave` + `More` overflow menu.
- **Expanded sidebar channel context menu (shared by both pinned and tree rows):**
  1. `Join Channel` / `Rejoin Channel`
  2. `Go Live…` (when joined)
  3. `Watch Live` (when `liveStreamCount > 0`)
  4. `Channel Info…`
  5. `Pin Channel` / `Unpin Channel`
  6. `Hide Channel` / `Unhide Channel`
  7. *(Divider)*
  8. `Edit Channel…` (General tab)
  9. `Roles & ACL…` (opens `ChannelEditSheet` pre-selected to `.roleACL` tab; disabled when `!canManageACL`)
  10. `E2EE Settings…` (presents `E2EESettingsSheet`)
  11. `Create Sub-channel`
  12. `Copy Channel Invite Link`
  13. *(Divider)*
  14. `Delete Channel` (destructive; disabled when `!deletable`)

---

## 5. iMessage-Style Composer (`MumboComposerLayout`)

| Token | Value | Notes |
| --- | :---: | --- |
| `composerPlusButtonSize` | **`34 pt`** | Single circular Liquid Glass `+` button on the **left** of the input capsule |
| `composerFieldCornerRadius` | **`20 pt`** | Continuous capsule field housing text input + embedded trailing `↑` button |
| `composerEmbeddedSendButtonSize` | **`28 pt`** | Circular blue gradient `↑` send button **inside the right edge** of the capsule |
| `composerHorizontalPadding` / `Vertical` | **`14 pt` / `10 pt`** | Preserved outer breathing room |
| Trailing inset (empty vs. populated) | **`14 pt` / `4 pt`** | Text field reclaims full width when `↑` is hidden |
| Show/hide transition | `spring(response: 0.24, dampingFraction: 0.80)` | Scale `0.72 → 1.0` + opacity; Reduce Motion uses `easeOut(0.15s)` opacity fade |

### Consolidated Left `+` Menu Order (`MumboComposerLayout.plusMenuItems`)
1. **Go Live** (shows `Live` when broadcasting; red icon tint when live)
2. **Share Screen** / **Stop Share** (ACL-gated)
3. **WHIP Stream**
4. **Camera** / **Cam Off** (ACL-gated)
5. *(Divider)*
6. **Photo Library** (iOS `PhotosPicker`), **Send Image**, **Send File**
7. *(Divider)*
8. **Streams** (shows `(N)` suffix + badge on `+` button when `streamCount > 0`)

- Direct `Cmd+V` / `Ctrl+V` image paste and drag-and-drop remain intact (no standalone `"Paste image"` button).

---

## 6. Authoritative Read-Receipt UI & Server Contract Alignment (`#523`)

| Surface | Behavior / Route |
| --- | --- |
| Channel list unread badges | `GET /api/v1/channels` with optional `Authorization: Bearer <join JWT>` header → `unread_count?`, `last_read_message_id?` (sidebar capsule capped at `99+`, VoiceOver `"N unread messages"`) |
| Channel history cursors | `GET /api/v1/channels/{id}/messages` → `read_cursor?`, `read_cursors?` |
| Channel reader cursors | `GET /api/v1/channels/{id}/read-cursors` → `{ "channel_id", "read_cursors": ReadCursor[], "total_readers" }` |
| Channel read-cursor update | `PUT /api/v1/channels/{id}/read-cursor` (`350ms` debounce, monotonic non-regressing, skips duplicate PUTs) |
| DM history cursors | `GET /api/v1/direct-messages/{identity}` → `DirectMessageListResponse` (`messages`, `next_cursor?`, `has_more`, `self_cursor?`, `peer_cursor?`) |
| DM read-cursor GET/PUT | `GET/PUT /api/v1/direct-messages/{identity}/read-cursor` → `{ "peer_identity", "self_cursor", "peer_cursor"? }` (`peer_cursor` **omits `unread_count`**) |
| Real-time SSE | `GET /api/v1/events` with **`Authorization: Bearer <join JWT>` header ONLY** (zero query-string tokens); restarts SSE when join token rotates |
| SSE `read_cursor_updated` | `{ "id"?, "timestamp", "type": "read_cursor_updated", "channel_id"?, "identity", "read_cursor": { "scope": "channel"\|"direct", "identity", "channel_id"?, "peer_identity"?, "last_read_message_id", "last_read_seq"?, "updated_at" } }` (**omits `unread_count`**; DM omits `id:` line) |
| Outgoing caption (`IMessageDeliveryCaption`) | Latest read outgoing DM shows **`Read`** (`已读`); latest read outgoing channel message shows **`Read by N`** (`已读 · N`, excluding self); otherwise falls back to **`Delivered`** / **`Sending…`** / **`Not sent`** |
| Security & Privacy | Fail-closed DM SSE check (`localIdentity` must match `identity` or `peer_identity`); zero logging of DM cursors/tokens; all read-receipt caches, debounce tasks, and `AttachmentPrefetchCache` cleared on disconnect, server switch, or identity switch |

---

## 7. Cross-Platform Replication Checklist (Wave 18C)

- [ ] **Windows (`#526`, WinUI 3):** Uniform `18px` 4-corner bubbles, Photo Stack gesture lock, exact `#523` routes & header-only SSE `read_cursor_updated`, remove redundant channel bar, `+` menu + embedded conditional `↑` button, `Read` / `Read by N` captions.
- [ ] **Linux (`#527`, GTK4/libadwaita):** Uniform `18px` bubble corners, gesture deconfliction, `#523` read receipts & sidebar badges, expanded channel context menu, `+` menu popover + embedded conditional `↑` button.
- [ ] **Web (`#528`, TypeScript):** Uniform `18px` CSS `border-radius`, Photo Stack pointer capture lock, fetch-stream Bearer-header SSE (never `EventSource` query token!), `+` menu + embedded conditional `↑` button, `Read` / `Read by N` captions.
- [ ] **Android (`#529`, Jetpack Compose):** Uniform `18dp` `RoundedCornerShape`, nested scroll/pointer lock on Photo Stack, `#523` read receipts with fail-closed DM isolation, `+` sheet/menu + embedded conditional `↑` button, `Read` / `Read by N` captions.
