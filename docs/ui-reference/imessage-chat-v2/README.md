# iMessage Chat v2 — Apple-First Benchmark Reference

> **Source baseline:** `clients/apple/Sources/MumboUI/{IMessageBubbleShape.swift,IMessagePhotoStackView.swift,MessagesView.swift,ChannelTreeView.swift,MumboRootView.swift}` and `clients/apple/Sources/MumboCore/{Models.swift,MumboAPIClient.swift,MumboSessionStore.swift}` (macOS 14+ / iOS 17+, SwiftUI + Liquid Glass on OS 26+ with `.regularMaterial` / `.ultraThinMaterial` fallback on earlier OSes).
> **Supersedes (for v2 layout/interaction):** [`docs/ui-reference/imessage-chat/`](../imessage-chat/README.md) (keeps baseline spring motion & Photo Stack geometry tokens unchanged except where updated below).
> **Related Issues:** `#525` (Apple benchmark), `#523` (server read receipts & 1024px thumbnails), `#521` (Retina `ImageIO` previews & Quick Look preloading).
> **Cross-platform rule:** Windows, Linux, Web, and Android (Wave 18C `#526`–`#529`) must follow [`docs/UI_DESIGN_RULES.md`](../../UI_DESIGN_RULES.md) and faithfully replicate these v2 tokens, corner geometry, gesture locking, composer ergonomics, context menu matrix, and read-receipt contracts on their native UI SDKs.

---

## 1. Screenshots (Light & Dark Synthetic Captures, 2× Retina)

| View / State | Light Mode | Dark Mode | Source / PNG (`px`, 2×) |
| --- | :---: | :---: | :---: |
| **Full-window baseline — Connected chat v2** (`connected-chat`): real `MumboApp` `NavigationSplitView` + `MessagesView` showing uniform `18pt` continuous bubbles, reactions, quoted reply, deleted tombstone, 3-image fanned Photo Stack (`1 / 3` + Grid toggle) stacked above caption, `Maya` DM red `1` badge, `#Lobby (E2EE)` red `3` badge, `18pt` composer capsule with single left `+` button, and concentric `Deafen \| Mute \| Leave` toolbar pill | ![Chat v2 Light](screenshots/macos-imessage-v2-chat-light.png) | ![Chat v2 Dark](screenshots/macos-imessage-v2-chat-dark.png) | `WindowGroup(Mumbo)/ConnectedSplitView/MessagesView` (`2200 × 1640` px) |
| **Isolated micro-state matrix (`*-component-matrix-*` exception — does NOT replace full-window baselines):** uniform `18pt` bubble corners (incoming & outgoing `.single` / `.first` / `.middle` / `.last`), `Read` (DM) & `Read by 2` (channel) captions, empty composer (no `↑`) vs. populated composer (embedded `↑`), consolidated `+` menu items with active Streams badge, and sidebar unread badges (`3`, `99+`) + channel context menu actions | ![Components v2 Light](screenshots/macos-imessage-v2-composer-and-menu-light.png) | ![Components v2 Dark](screenshots/macos-imessage-v2-composer-and-menu-dark.png) | `*-component-matrix-*` exception from `#784` (`f71a7539`, `1560 × 1520` px) |

### Capture Provenance & Parity Check (`#787`)

- **Full-window baseline (`macos-imessage-v2-chat-{light,dark}.png`):**
  - Real `MumboApp` scene: `WindowGroup(Mumbo)/ConnectedSplitView/MessagesView` (staged `MumboUIReferenceCapture.app`, `host_macos=27.3.1`, `linked_sdk=27.3`, `sdk_build=26C57`, `macOS Version 27.3.1 (Build 26C91)`, arm64).
  - Reproducible command: `scripts/capture-macos-ui-reference.sh --scenario connected-chat --scheme both --backdrop gradient --out-dir /tmp/mumbo-real-captures`
  - Capture method: `/usr/sbin/screencapture -x -o -l <windowNumber>` via real WindowServer composition (zero `cacheDisplay` / `ImageRenderer` fallback).
  - Assertions: light `windowNumber=31056`, `appIsActive=true`, `windowIsKey=true`, `888900` B; dark `windowNumber=31072`, `appIsActive=true`, `windowIsKey=true`, `854243` B.
- **Component-matrix exception (`macos-imessage-v2-composer-and-menu-{light,dark}.png`):** Retained with its existing filename strictly under the narrow `*-component-matrix-*` exception (`docs/UI_DESIGN_RULES.md`) to preserve isolated micro-state comparisons (bubble positions, empty vs. populated composer, `+` menu items, and channel context menu) captured in focused active key-window state under `#784` (`f71a7539`, `1560 × 1520` px). It does **not** replace the full-window `MumboApp` baseline above.
- **Layout & control-placement parity check:** Visually inspected Light & Dark `connected-chat` PNGs — active full-color red/yellow/green traffic lights, unclipped `Deafen | Mute | Leave` Liquid Glass pill, uniform `18pt` continuous bubbles, Photo Stack stacked above caption with `1 / 3` counter & Grid toggle, clean composer placeholder (`Message #Studio A`), and accessible red unread badges (`1` on DM, `3` on channel).
- **Synthetic fixture attestation:** 100% synthetic identities (`Alex`, `Maya`, `Sam`, `Pat`, `Bob`), channels (`Mumbo HQ`, `Studio A`, `Lobby (E2EE)`), RFC 2606 links (`https://example.org/studio-notes`), and procedural PNG cards. Zero real hosts, credentials, tokens, stream keys, local paths, or PII.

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

---

## 8. Bubbleless Emoji-Only Chat Messages (Apple-First Benchmark, `#834`)

Source: `clients/apple/Sources/MumboCore/EmojiOnlyMessageClassifier.swift`, `clients/apple/Sources/MumboUI/MessagesView.swift` (`MumboChatStyle`), `clients/apple/Tests/MumboCoreTests/EmojiOnlyMessageClassifierTests.swift`.

### Layout Tokens & Rules

| Token / Rule | Value / Behavior | Notes |
| --- | --- | --- |
| `singleEmojiFontSize` (`.singleLarge`) | **`56 pt`** | Exactly 1 valid emoji grapheme cluster |
| `multiEmojiFontSize` (`.multiMedium`) | **`40 pt`** | 2–3 valid emoji grapheme clusters |
| `emojiOnlyVerticalPadding` | **`2 pt`** | Vertical breathing room above and below emoji |
| Alignment & spine inset | Outgoing `.trailing`, incoming `.leading`, **`7 pt`** (`IMessageBubbleMetrics.tailWidth`) | Aligns vertically with adjacent bubbles, replies, reactions, and delivery rows |
| Bubble chrome | **None** | Zero bubble background, border, shadow, tail, or `ChatBubbleGlassModifier` |
| Scroll-performance red line | **Zero shaders / blur** | Complies strictly with `docs/UI_DESIGN_RULES.md` (no per-row blur/refraction/drop-shadow) |
| Eligibility gate | `kind != .systemEvent && !isDeleted && attachmentIDs.isEmpty && deliveryState != .failed` | Identical across Channel Chat (`.channel`) and 1:1 DMs (`.directMessage`); `.sending` remains eligible |
| Display whitespace vs. raw `Copy` | Display uses `normalizedDisplayText(for:)` (strips outer/inter-emoji whitespace); stored `message.body` is **never mutated** | Message `.contextMenu` `Copy` (`doc.on.doc`) always copies exact raw `message.body` (e.g. `" 😀  🔥 "` keeps spaces). VoiceOver `.accessibilityLabel` uses raw `message.body`. |
| Dynamic edit transitions | Recomputed from current `message.body` on every render | `"hello"` → `"🔥"` → `"🔥 🔥 🔥 🔥"` transitions `.standard` → `.singleLarge` → `.standard` with zero stale state |
| Preserved surrounding chrome | Unchanged | Quoted replies (`replyToID`), `Edited` caption, reaction pills, hover/swipe timestamps, `Read` / `Read by N` & watermark avatars, search/reply jump highlight, and sender-header `Direct Message` context menu continue working unchanged |

### Unicode Grapheme Classification Rules

1. Ignore outer and inter-emoji Unicode whitespace (`Character.isWhitespace` / `Unicode.Scalar.Properties.isWhitespace`) when counting. Empty or whitespace-only text returns `.standard`.
2. Reject any cluster containing VS15 text-presentation selector `U+FE0E` (e.g., `"❤︎"` → `.standard`).
3. **Keycap sequence:** `[0-9#*]` + optional `U+FE0F` + `U+20E3` (length `2` or `3`) → valid single emoji cluster.
4. **Regional indicator flag pair:** exactly `2` scalars in `U+1F1E6...U+1F1FF` → valid single emoji cluster. Lone regional indicators or odd trailing indicators are rejected (`.standard`).
5. **Tag sequence flag:** starts with `U+1F3F4`, ends with `U+E007F`, all middle scalars (at least one) in `U+E0020...U+E007E` → valid single emoji cluster.
6. **General emoji cluster:** must contain at least one scalar with `isEmojiPresentation == true` or VS16 (`U+FE0F`), at least one actual emoji scalar (rejecting lone `U+FE0F` / `U+200D`), and every scalar must be a valid emoji component (`isEmoji`, `isEmojiPresentation`, `isEmojiModifier`, `U+200D`, or `U+FE0F`). This prevents plain ASCII digits `0`–`9`, `#`, and `*` (where Unicode `isEmoji == true`) from falsely qualifying.
7. Cluster count mapping: `1` → `.singleLarge`, `2...3` → `.multiMedium`, `0` or `>= 4` → `.standard`.

### Canonical 32-Case Unicode Test Vector Matrix

Cross-platform implementations on Android, Windows, Linux, and Web must pass all 32 vectors identically:

| Input | Expected Mode | Rationale |
| --- | --- | --- |
| `"😀"` | `.singleLarge` | Single basic emoji (`isEmojiPresentation`) |
| `"🔥"` | `.singleLarge` | Single basic emoji (`isEmojiPresentation`) |
| `"❤️"` | `.singleLarge` | Text-default `U+2764` + VS16 (`U+FE0F`) |
| `"☀️"` | `.singleLarge` | Text-default `U+2600` + VS16 (`U+FE0F`) |
| `"✈️"` | `.singleLarge` | Text-default `U+2708` + VS16 (`U+FE0F`) |
| `"👍🏽"` | `.singleLarge` | Base emoji + skin tone modifier |
| `"👋🏻"` | `.singleLarge` | Base emoji + light skin tone modifier |
| `"👨‍👩‍👧‍👦"` | `.singleLarge` | Family ZWJ sequence (1 grapheme) |
| `"👩‍💻"` | `.singleLarge` | Profession ZWJ sequence (1 grapheme) |
| `"🏳️‍🌈"` | `.singleLarge` | Rainbow flag ZWJ + VS16 sequence |
| `"🐻‍❄️"` | `.singleLarge` | Polar bear ZWJ + VS16 sequence |
| `"🇺🇸"` | `.singleLarge` | Regional indicator pair (US flag) |
| `"🇨🇳"` | `.singleLarge` | Regional indicator pair (CN flag) |
| `"🇯🇵"` | `.singleLarge` | Regional indicator pair (JP flag) |
| `"1️⃣"` | `.singleLarge` | Keycap sequence (`1` + `U+FE0F` + `U+20E3`) |
| `"#️⃣"` | `.singleLarge` | Keycap sequence (`#` + `U+FE0F` + `U+20E3`) |
| `"🏴󠁧󠁢󠁥󠁮󠁧󠁿"` | `.singleLarge` | Tag sequence flag (England) |
| `" 😀  🔥 "` | `.multiMedium` | 2 emoji ignoring outer/inter-emoji whitespace |
| `"😀🔥🎉"` | `.multiMedium` | 3 emoji |
| `"😀🔥🎉🚀"` | `.standard` | 4 emoji (`>= 4` falls back to bubble) |
| `"1"` | `.standard` | Plain ASCII digit (`isEmoji == true`, not emoji presentation) |
| `"42"` | `.standard` | Plain ASCII digits |
| `"123"` | `.standard` | Plain ASCII digits |
| `"#"` | `.standard` | Plain ASCII hash |
| `"*"` | `.standard` | Plain ASCII asterisk |
| `"❤︎"` | `.standard` | VS15 (`U+FE0E`) forces text presentation |
| `"🇺"` | `.standard` | Lone regional indicator |
| `"😀!"` | `.standard` | Emoji mixed with punctuation |
| `"@maya 😀"` | `.standard` | Emoji mixed with mention text |
| `":smile:"` | `.standard` | Unconverted ASCII shortcode |
| `"   "` | `.standard` | Whitespace only |
| `"https://example.com"` | `.standard` | URL text |
