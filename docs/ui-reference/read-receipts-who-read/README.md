# Who-Read Receipts & Reader Inspector — Apple-First Benchmark Reference

> **Source baseline:** `clients/apple/Sources/MumboCore/{Models.swift,MumboSessionStore.swift}` and `clients/apple/Sources/MumboUI/{MessageReaderInspectorView.swift,MessagesView.swift,IMessageBubbleShape.swift,UserProfileSupport.swift,MumboRootView.swift,Resources/Localizable.xcstrings}` (macOS 14+ / iOS 17+, SwiftUI + Liquid Glass / system materials).
> **Related Issues:** `#562` (Apple benchmark), `#560` (server reader profile metadata enrichment).
> **Cross-platform rule:** Android (Jetpack Compose), Windows (WinUI 3), Linux (GTK4/libadwaita), and Web must follow [`docs/UI_DESIGN_RULES.md`](../../UI_DESIGN_RULES.md) and faithfully replicate these layout metrics, visual hierarchy, avatar-stack math, popover/sheet ergonomics, localization formats, and DM privacy contracts on their native UI SDKs.

---

## 1. Screenshots (Light & Dark Synthetic Captures, 2× Retina)

| View / State | Light Mode | Dark Mode | Dimensions (pt) |
| --- | :---: | :---: | :---: |
| Channel & DM who-read showcase: per-message watermark mini-avatar stacks (`16pt`, `-4pt` overlap, `1.5pt` ring, max `5` + `+N` capsule), outgoing inline reader summary (`Read by Maya, Alex +5` / `Maya、Alex 等 7 人已读`), and DM outgoing peer avatar + `Read · HH:mm` | ![Who-Read Timeline Light](screenshots/macos-who-read-timeline-light.png) | ![Who-Read Timeline Dark](screenshots/macos-who-read-timeline-dark.png) | `620 × 640` |
| Reader Inspector popover & states (`280pt × <=340pt` macOS/iPadOS popover; `.medium`/`.large` sheet on compact iOS): `Read by (4)` with `28pt` avatars, display names, muted `@identity`, timestamps, `Not yet read in channel (2)`, and empty state `No readers yet` | ![Reader Inspector Light](screenshots/macos-who-read-inspector-light.png) | ![Reader Inspector Dark](screenshots/macos-who-read-inspector-dark.png) | `640 × 380` |

> **Synthetic demo data (zero real credentials / zero PII):**
> - Rendered directly from real `MumboUI` views (`MumboReaderAvatarStackView`, `MumboMessageReaderInspectorView`, `MumboAvatarView`, `IMessageBubbleShape`) at 2× Retina on macOS (`ImageRenderer` at `scale = 2.0` for both Light and Dark timelines with identical synthetic fixtures including `PM to Maya`; offscreen `NSHostingView` for both Light and Dark Inspector panels).
> - All identities (`maya`, `alex`, `sam`, `lin`, `noah`, `priya`, `zoe`, `kai`, `omar`), channel (`Studio-Lobby`), and timestamps are 100% synthetic.

---

## 2. Layout Metrics & Design Tokens (`MumboReadReceiptUIStyle`)

| Token | Value | Notes |
| --- | :---: | --- |
| `miniAvatarSize` | **`16 pt`** | Circular avatar diameter in watermark stacks and DM receipt row |
| `miniAvatarOverlap` | **`-4 pt`** | Horizontal overlap spacing (`HStack(spacing: -4)`) |
| `miniAvatarRingWidth` | **`1.5 pt`** | Separating ring colored to match canvas background (`Color.secondarySystemBackground`) |
| `maxVisibleMiniAvatars` | **`5`** | Leading visible mini-avatars before overflow capsule |
| `overflowCapsuleHeight` / `minWidth` | **`16 pt` / `20 pt`** | Horizontal padding `4 pt`; label `+N` in `9 pt` semibold monospaced digits |
| `inspectorAvatarSize` | **`28 pt`** | Circular avatar diameter inside Reader Inspector rows |
| `popoverWidth` / `popoverMaxHeight` | **`280 pt` / `340 pt`** | Scrollable body inside macOS / iPadOS `.regular` popover |
| Compact iOS presentation | **`.sheet`** | `.presentationDetents([.medium, .large])`, `.presentationDragIndicator(.visible)` |
| `inspectorHorizontalPadding` / `vertical` | **`14 pt` / `12 pt`** | Content margins inside scrollable inspector |
| `inspectorRowSpacing` / `sectionSpacing` | **`8 pt` / `12 pt`** | Vertical rhythm between rows and sections |

### Typography & Contrast (`>= 4.5:1` WCAG AA in Light & Dark)
- **Inline reader summary / DM timestamp:** `.caption2.weight(.medium)` (with `.monospacedDigit()` on DM timestamp), foreground `.secondary`.
- **Overflow capsule `+N`:** `.system(size: 9, weight: .semibold).monospacedDigit()`, foreground `.primary` on `Color.primary.opacity(0.12)` capsule with `1.5 pt` canvas ring.
- **Inspector section headers:** `.caption.weight(.semibold)`, foreground `.secondary`, `.accessibilityAddTraits(.isHeader)`.
- **Inspector display name:** `.subheadline.weight(.medium)`, `.primary`, single line tail truncation.
- **Inspector `@identity`:** `.caption`, `.secondary`, single line middle truncation.
- **Inspector read timestamp:** `.caption2.monospacedDigit()`, `.secondary` (`HH:mm` in local timezone).
- **Initial-letter avatar fallback (`MumboAvatarView.initialFallbackColor`):** 6-color high-contrast palette (`#1E62D0`, `#2E7D32`, `#6A1B9A`, `#B7472A`, `#00695C`, `#455A64`) with pure white bold initial letter (`>= 4.5:1` contrast in both Light and Dark modes).

---

## 3. Data Contract & Pure Policy Rules

### Enriched Optional Read-Cursor Fields (`MumboCore/Models.swift`)
- `MumboReadCursor`, `MumboPeerReadReceipt`, and `MumboReadCursorEventPayload` accept optional `display_name`, `has_avatar`, and `avatar_etag` (all default `nil`, fully backward-compatible with older servers).
- **Privacy invariant:** `unread_count` remains strictly omitted from `MumboPeerReadReceipt`, `MumboReadCursorEventPayload`, and all SSE/UI surfaces.

### 5-Step Display-Name Fallback Chain (`MumboReadReceiptPolicy.resolveReaderDisplayName`)
1. Local social alias/note (`ParticipantSocialPreference.resolvedDisplayLabel(serverDisplayName:)`)
2. `cursor.displayName` (trimmed, non-empty)
3. Live presence display name (`PresenceParticipant` / `MumboParticipant`)
4. History message sender display name (most recent non-system message for `identity`)
5. Raw `identity`

### Sorting, Watermark Placement & Non-Regressive Merging
- **`readersForMessage`:** Distinct non-excluded readers whose cursor covers `(messageID, messageSeq)`, sorted deterministically: `updatedAt` DESC → `displayName` ASC (case-insensitive) → `identity` ASC.
- **`watermarkReadersByMessage`:** Each non-local reader lands on the latest visible non-system, non-DM sent message they did **not** author whose `(serverMessageID, seq)` is covered by their cursor.
- **Non-regressive merge (`mergeChannelReadCursors`, `applyDirectCursorUpdate`, `applyReadCursorUpdatedEvent`):**
  - Never moves a cursor backward or regresses `updatedAt`.
  - Preserves existing non-nil `displayName`, `hasAvatar`, and `avatarETag` when omitted by partial SSE frames.
  - Explicitly clears `avatarETag` when an update sets `hasAvatar: false`.
- **Avatar loading reuse:** Reuses `MumboAvatarView` and `loadUserAvatarData(userID:knownETag:)`. When `hasAvatar == false`, skips remote avatar fetches and renders the initial-letter fallback directly.

---

## 4. Interaction, Lifecycle & Edge Cases

- **Triggers opening the Reader Inspector:**
  1. Clicking/tapping any watermark mini-avatar stack.
  2. Clicking/tapping the inline reader summary caption (`Read by Alice, Bob +2` / `Alice、Bob 等 4 人已读`).
  3. Clicking/tapping the DM receipt (`[avatar] Read · 09:42`).
  4. Context menu `"Read by…"` / `"查看已读人员"` on **any** sent message (outgoing or incoming; omitted on system events and unsent/failed messages).
- **Live SSE reactivity:** `MessagesView` stores only `inspectedMessageID: UUID?`. While the popover or sheet is open, incoming `read_cursor_updated` SSE events update `Read by (N)` and `Not yet read in channel (M)` immediately in place.
- **Post-join cursor sync lifecycle:**
  - `MumboSessionStore.performJoinChannel` runs generation-guarded `refreshChannelReadCursors(channelID:)` (plus focused channel if different, and `refreshDirectReadCursor(peerIdentity:)` if a DM peer is focused) after `activeJoinToken` is assigned.
  - `MessagesView` calls `reportLatestReadIfVisible()` on `.onChange(of: isJoined)` when transitioning `false -> true`.
  - All async cursor refreshes guard `(sessionScopeGeneration, currentServerKey, activeBookmark?.identity, activeJoinToken)` before and after every `await`.
- **Edge cases:**
  - **Empty state (`N == 0`):** Displays `checkmark.message` icon + localized `"No readers yet"` / `"暂无已读人员"`.
  - **DM timestamp absent/unparseable:** Renders peer avatar + plain `"Read"` / `"已读"` without stray separator dot.
  - **DM privacy:** `"Not yet read in channel (M)"` section is never shown for DM messages.
  - **Long names:** Single-line tail truncation on display names and inline summaries; middle truncation on `@identity`.
  - **Channel/DM switch:** Clears `inspectedMessageID` immediately so no stale popover persists across rooms.

---

## 5. Localization (`Localizable.xcstrings`)

| English (`en`) | Simplified Chinese (`zh-Hans`) |
| --- | --- |
| `Read by %@` | `%@ 已读` |
| `Read by %@, %@` | `%@、%@ 已读` |
| `Read by Alice, Bob +2` (`formatReaderSummary`) | `Alice、Bob 等 4 人已读` |
| `Read · %@` | `已读 · %@` |
| `Read by…` | `查看已读人员` |
| `Read by (%lld)` | `已读 (%lld)` |
| `Not yet read in channel (%lld)` | `频道内未读 (%lld)` |
| `No readers yet` | `暂无已读人员` |
| `Read receipts` | `已读回执` |
| `Shows who has read this message` | `查看已读此消息的人员` |
| `Close` | `关闭` |

---

## 6. Accessibility (VoiceOver & Motion)

- **Watermark mini-avatar stack:** Combined into a single accessible element (`.accessibilityElement(children: .ignore)`) announcing the formatted reader summary (e.g., `"Read by Maya, Alex +2"`), with hint `"Shows who has read this message"`. Individual stacked avatars and `+N` capsule are hidden from VoiceOver to avoid noisy focus stops.
- **DM receipt button:** Announces `"<PeerDisplayName>, Read · HH:mm"` with hint `"Shows who has read this message"`.
- **Inspector section headers:** Marked with `.accessibilityAddTraits(.isHeader)`.
- **Inspector rows:** Combined (`DisplayName, @identity, read at HH:mm` / `DisplayName, @identity, not yet read`).
- **Dynamic Type & Reduce Motion:** Respects `@Environment(\.accessibilityReduceMotion)` and avoids fixed row heights so Dynamic Type scales cleanly.
