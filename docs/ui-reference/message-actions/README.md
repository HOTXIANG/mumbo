# Message Actions (Reply, Edit, Delete, Reactions) — Apple UI Reference

> **Governance mandate:** [`docs/UI_DESIGN_RULES.md`](../../UI_DESIGN_RULES.md) (*Apple-First UI Design Benchmark*)
> **SDK boundary:** [`docs/adr/0002-native-client-sdks.md`](../../adr/0002-native-client-sdks.md)
> **Related specs:**
> - [`docs/ui-reference/apple-native-parity/README.md`](../apple-native-parity/README.md) (shared chat/bubble/composer metrics & contrast-safe self accent)
> - [`docs/ui-reference/liquid-glass-materials/README.md`](../liquid-glass-materials/README.md) (scroll-performance red line: zero per-item live blur shaders on scrolling rows)
>
> **Status:** Apple benchmark implemented for Issue `#695`. Non-Apple platforms (Android, Windows, Linux, Web) must replicate these layouts, tokens, and interaction rules using their native UI SDKs.

---

## 1. Light & Dark Synthetic Reference Screenshots

Recaptured directly from real `MumboApp` production windows (replacing the retired hand-assembled `statesShowcase` `VStack` and detached view harness) via staged `MumboUIReferenceCapture.app` (`host_macos=27.3.1`, `linked_sdk=27.3`, `sdk_build=26C57`, `macOS Version 27.3.1 (Build 26C91)`, arm64) in verified focused active key-window state (`NSApp.isActive == true && window.isKeyWindow == true`) via macOS WindowServer (`/usr/sbin/screencapture -x -o -l <windowNumber>`, zero `cacheDisplay` / `ImageRenderer` fallback, `--backdrop gradient`) with **100% synthetic data**. Stored directly under `docs/ui-reference/message-actions/` (no `screenshots/` subdirectory).

| View / State | Light Mode | Dark Mode | Real `MumboApp` Scene / PNG (`px`, 2×) |
| --- | :---: | :---: | :---: |
| **Message timeline with active Reply banner, quote, `(edited)`, reactions & deleted tombstone** (`message-actions`) | ![Timeline Light](message-actions-timeline-light.png) | ![Timeline Dark](message-actions-timeline-dark.png) | `WindowGroup(Mumbo)/MessagesView/ComposerActionBanner` (`2200 × 1640` px) |
| **Message timeline with active Edit banner, quote, `(edited)`, reactions & deleted tombstone** (`message-actions-states`) | ![States Light](message-actions-states-light.png) | ![States Dark](message-actions-states-dark.png) | `WindowGroup(Mumbo)/MessagesView/ActionStatesBanner` (`2200 × 1640` px) |

### Capture Provenance & Parity Check (`#787`)

- **Reproducible commands:**
  - `scripts/capture-macos-ui-reference.sh --scenario message-actions --scheme both --backdrop gradient --out-dir /tmp/mumbo-real-captures`
  - `scripts/capture-macos-ui-reference.sh --scenario message-actions-states --scheme both --backdrop gradient --out-dir /tmp/mumbo-real-captures`
- **Window & assertion log (`host_macos=27.3.1`, `linked_sdk=27.3`, `sdk_build=26C57`, `method="screencapture -x -o -l"`):**
  - `message-actions`: light `windowNumber=31161`, `appIsActive=true`, `windowIsKey=true`, `857037` B; dark `windowNumber=31176`, `appIsActive=true`, `windowIsKey=true`, `809536` B.
  - `message-actions-states`: light `windowNumber=31191`, `appIsActive=true`, `windowIsKey=true`, `856232` B; dark `windowNumber=31206`, `appIsActive=true`, `windowIsKey=true`, `809594` B.
- **Layout & control-placement parity check:** Visually inspected all 4 Light & Dark PNGs — active full-color red/yellow/green traffic lights, unclipped `Deafen | Mute | Leave` toolbar pill, `Replying to Maya` blue accent banner (`message-actions`) and `Editing message` orange accent banner (`message-actions-states`) docked cleanly above the `18 pt` composer capsule, flat scroll-safe quoted reply / reaction pills / tombstone bubble (zero per-row shaders), and authentic `MumboApp` sidebar & chrome.
- **Synthetic fixture attestation:** 100% synthetic identities (`Alex`, `Maya`, `Sam`, `Pat`, `Bob`), channels (`Mumbo HQ`, `Studio A`, `Lobby (E2EE)`), messages, and procedural PNG artwork. Zero real hosts, credentials, tokens, stream keys, local paths, or PII.

---

## 2. Layout Metrics & Design Tokens (`MumboMessageActionsStyle`)

Source: `clients/apple/Sources/MumboUI/MessageActionsUI.swift`

| Token | Value | Notes |
| --- | :---: | --- |
| `replyBarWidth` | **`2.5 pt`** | Leading vertical accent strip inside quote header and composer banner |
| `replyCornerRadius` | **`8 pt`** | Continuous superellipse quote header card |
| `replyHorizontalPadding` / `replyVerticalPadding` | **`8 pt` / `5 pt`** | Compact single-line quote padding (`replyMaxLines = 1`) |
| `reactionPillMinHeight` | **`24 pt`** | Minimum pill height (also trailing add-reaction button) |
| `reactionPillHorizontalPadding` / `reactionPillVerticalPadding` | **`7 pt` / `3 pt`** | Inner padding around `emoji` (`13 pt`) + count (`11 pt .semibold .monospacedDigit`) |
| `reactionPillSpacing` | **`4 pt`** | Horizontal & vertical gap in `MumboReactionFlowLayout` |
| `reactionRowTopPadding` | **`2 pt`** | Separation between message bubble and reaction row |
| `quickEmojiButtonSize` | **`30 pt`** | Circular hit target for each of the 6 quick emojis (`👍`, `❤️`, `😂`, `🎉`, `😮`, `😢`) |
| `composerBannerCornerRadius` | **`12 pt`** | Continuous corner radius for Reply / Edit banner above composer capsule |
| `composerBannerHorizontalPadding` / `VerticalPadding` | **`12 pt` / `7 pt`** | Padding inside static composer action banner |
| `highlightDurationSeconds` | **`1.5 s`** | Duration of target message accent outline pulse after clicking a quoted reply |

### Light & Dark Semantic Surface Colors (Tier 3 Scroll-Safe — Zero Live Shaders)

| Surface | Light Mode | Dark Mode | Border |
| --- | --- | --- | --- |
| **Active reaction pill (`reacted_by_me == true`)** | `#0070B8 @ 0.14` | `cyan @ 0.22` | `1.0 pt` `#0070B8 @ 0.52` (Light) / `cyan @ 0.58` (Dark) |
| **Active reaction count text** | `#0070B8` (`Color.mumboSelfAccent`) | `cyan` (`Color.mumboSelfAccent`) | — |
| **Inactive reaction pill** | `black @ 0.055` | `white @ 0.09` | `0.75 pt` `black @ 0.09` (Light) / `white @ 0.14` (Dark) |
| **Quoted reply card** | `black @ 0.045` | `white @ 0.06` | `0.75 pt` `black @ 0.08` (Light) / `white @ 0.11` (Dark) |
| **Deleted tombstone bubble** | `black @ 0.04` | `white @ 0.055` | `0.75 pt` `black @ 0.09` (Light) / `white @ 0.12` (Dark) |
| **Composer Reply banner accent** | `#0070B8` (`Color.mumboSelfAccent`) | `cyan` (`Color.mumboSelfAccent`) | `0.75 pt` hairline |
| **Composer Edit banner accent** | `Color.orange` | `Color.orange` | `0.75 pt` hairline |

> **Scroll-performance red line:** Every row-embedded surface (quoted reply header, deleted tombstone bubble, `(edited)` label, reaction pills) uses **flat alpha tints and hairline borders** — zero per-item `backdrop-filter`, `glassEffect`, `RuntimeShader`, Win2D brush, or `gsk::BlurNode`.

---

## 3. Interaction & State Logic

1. **Unified Bubble Context Menu & Text Selection Contract (Native):**
   - **Entry points:** macOS right-click / Ctrl-click (both directly on message text via `MumboSelectableMessageTextView` and on bubble padding, containers, quote headers, reaction rows, or bubbleless 1–3 emoji messages via `MumboUnifiedBubbleContextMenuModifier`); iOS/iPadOS long-press / secondary-click via the same unified SwiftUI `.contextMenu`.
   - **Right-click non-auto-selection & selection preservation (macOS):**
     - `MumboSelectableMessageTextView` (`NSTextView` subclass `MumboMessageNSTextView`, zero blur/shaders) preserves native left-drag, double-click, triple-click, `Cmd+C`, Markdown formatting, auto-links, `mumbo-mention://` click callbacks, and pointing-hand hover cursors.
     - Overriding `rightMouseDown(with:)`, Ctrl-click handling in `mouseDown(with:)`, and `menu(for:)` skips AppKit's default word auto-selection and never shows macOS's generic text menu (`Look Up` / `Services`) in place of the bubble menu.
     - Any existing non-empty user selection (`selectedRange().length > 0`) inside the bubble is preserved across secondary-click. Right-clicking bubble padding or container space reads the active selection inside that same bubble's text view via `MumboMessageSelectionRegistry` (per-row invalidation fires only when selection presence flips empty ↔ non-empty, keeping scrolling unaffected). Focusing another message bubble in the same window clears the prior bubble's stale selection.
   - **iOS/iPadOS gesture deconfliction:**
     - When `RestrictedMessageBodyView` renders inside a bubble with the unified `.contextMenu` (`bubbleMenu != nil`), inner SwiftUI `.textSelection(.enabled)` is disabled so long-press / secondary-click always presents the full unified bubble menu without being hijacked by the generic `Copy` / `Share` bar. Links and `mumbo-mention://` taps stay interactive, and standalone `RestrictedMessageBodyView` instances (`bubbleMenu == nil`) retain `.textSelection(.enabled)`.
   - **Dynamic `Copy` vs `Copy Selected Text` semantics (`MumboMessageCopyAction`):**
     - System events, deleted tombstones, and empty full bodies omit the copy item (`.none`).
     - When the same bubble has a non-empty selection (`selectedText` extracted safely with UTF-16 clamping and surrogate-pair safety), the first item reads `"Copy Selected Text"` / `"复制所选文本"` and copies **only** the selected substring.
     - When nothing is selected in that bubble (including bubbleless 1–3 emoji messages), the first item reads `"Copy"` / `"复制"` and copies the full raw `message.body`.
   - **Canonical unified menu order** (shared descriptor, identical across text `NSMenu` and container `.contextMenu`):
     1. `"Copy Selected Text"` / `"Copy"` (when `MumboMessageCopyAction != .none`, SF Symbol `doc.on.doc`)
     2. `Add Reaction` submenu (`👍`, `❤️`, `😂`, `🎉`, `😮`, `😢`, divider, `More Emoji…`) — when `.sent`, non-system, non-deleted, and `serverMessageID != nil`
     3. `Reply` — when `.sent`, non-system, non-deleted, and `serverMessageID != nil`
     4. `Edit` — author-only (`senderID == localIdentity`)
     5. `Delete` — destructive; author OR channel `manage_messages`, never for another user's DM
     6. Divider
     7. `Read by…` — on `.sent`, non-system, non-deleted messages
   - **Non-Apple parity note:** Android, Windows, Linux, and Web must replicate this exact single unified menu order, right-click/secondary-click non-auto-selection, selection preservation, and dynamic `Copy` vs `Copy Selected Text` label/payload contract using their native UI SDKs.
2. **Quoted Reply:**
   - Selecting `Reply` opens `MumboComposerActionBannerView` (`.reply`) above the composer and focuses input.
   - Pressing `Escape` or clicking `×` cancels the reply.
   - Submitting sends `reply_to_id` in `POST /api/v1/channels/{id}/messages` or `POST /api/v1/direct-messages/{peer}`.
   - Clicking a quote resolves against loaded messages:
     - **Found:** expands folded window if necessary, scrolls target to `.center`, and flashes a `2 pt` accent border for `1.5 s`.
     - **Deleted:** displays italic `"Original message was deleted"` / `"原消息已删除"` and shows inline notice on tap.
     - **Unavailable / expired:** displays italic `"Original message unavailable"` / `"原消息不可用"` and shows inline notice on tap.
3. **Edit (Context Menu & Telegram-Style Up-Arrow Quick Edit):**
   - Author-only (`senderID == localIdentity`) in both channels and 1:1 DMs.
   - **Entry points:**
     - Native context menu `Edit` item.
     - **Telegram-style Up-Arrow (`↑`) Quick Edit** inside a focused composer on macOS (`moveUp(_:)`) and iOS/iPadOS hardware keyboards (`UIKeyCommand.inputUpArrow` with `wantsPriorityOverSystemBehavior = true`).
   - **Resolver eligibility (`MumboMessageQuickEditResolver.latestEditableMessage`):** scans `filteredMessages` newest-to-oldest and picks the first message matching all guards:
     - `localIdentity` is non-nil and non-blank, and `message.senderID == localIdentity`.
     - `serverMessageID` is non-nil and non-blank.
     - `deliveryState == .sent` (skips `.sending` / `.failed` local echoes).
     - `deletedAt == nil` and `kind != .systemEvent`.
     - `body.trimmingCharacters(in: .whitespacesAndNewlines)` is non-empty (skips image-only / whitespace-only messages).
   - **Live trigger guards:** quick edit activates **only** when `!hasMarkedText` (`markedTextRange == nil` on UIKit), `!isMentionPopoverOpen`, live native text buffer is strictly empty (`string.isEmpty` / `(text ?? "").isEmpty`), no pending attachments, not already editing, `replyingToMessage == nil`, `onEditMessage != nil`, `isJoined && !isSending`, and an editable own message exists. Preconditions are re-evaluated synchronously on the main actor before entering edit mode.
   - **Key precedence tables:**
     | Key | Strict Precedence (highest → lowest) |
     | --- | --- |
     | **Up Arrow (`↑`)** | `IME (hasMarkedText / markedTextRange)` → `@mention` autocomplete (`.moveSelectionUp`) → Up-Arrow Quick Edit (`.editLastMessage`) → normal caret movement (`.passThrough`) |
     | **Down Arrow (`↓`)** | `IME` → `@mention` autocomplete (`.moveSelectionDown`) → normal caret movement (`.passThrough`; never triggers quick edit) |
     | **Escape (`Esc`)** | `Reaction picker` (in `MessagesView.onKeyPress`) → `IME` → `Quick Look` → `@mention` popover (`.dismissCompletion`) → `Cancel Edit` (`.cancelEdit`, **keeps composer focus**) → `Dismiss Focus` (`.dismissFocus`) |
   - **Edit mode transition:** clears `replyingToMessage`, pre-fills `draftText`, places caret at `message.body.utf16.count`, keeps composer focused, centers/expands/flashes target message (`1.5 s`, respecting `accessibilityReduceMotion`), and presents `MumboComposerActionBannerView` (`.edit`) with a `reduceMotion`-aware transition (`.opacity` when enabled; `.move(edge: .bottom).combined(with: .opacity)` otherwise).
   - **Escape & cancel focus contract:** pressing `Escape` while editing cancels edit mode, clears draft and mention autocomplete state, resets `caretUTF16Offset` and `pendingCaretUTF16Offset` to `0`, and **keeps the composer focused** (`isFirstResponder` / `isComposerFocused == true`) on both macOS (`cancelOperation(_:)` without `makeFirstResponder(nil)`) and iOS/iPadOS hardware keyboards (`UIKeyCommand.inputEscape` without `resignFirstResponder()`). Clicking `×` cancels edit without stealing focus.
   - **Unchanged-edit no-op:** submitting when `draft.trimmingCharacters(in: .whitespacesAndNewlines) == originalBody.trimmingCharacters(in: .whitespacesAndNewlines)` cleanly exits edit mode, clears draft/mention state, keeps composer focus, and sends **zero** `onEditMessage` / `PATCH` calls (no spurious `(edited)` badge).
   - **Changed-edit submit & rollback:** calls `PATCH` (`.../messages/{id}`) optimistically, renders localized `(edited)` / `(已编辑)` indicator when `edited_at != nil`. On failure: restores exact previous message snapshot, restores edit banner & draft text, surfaces error toast + inline notice.
   - **iOS/iPadOS hardware keyboard:** `PasteInterceptingUITextView` registers `UIKeyCommand.inputUpArrow` and `UIKeyCommand.inputEscape` only when `markedTextRange == nil` and only when the corresponding guard applies, leaving soft-keyboard typing, caret navigation, IME composition, and Quick Look dismissal intact.
   - **Reference screenshot note:** PNG baselines under `docs/ui-reference/message-actions/` remain untouched here (non-blocking coordination with `#787`, which recaptures macOS baselines via `MumboApp` production scenes).
   - **Reuse & zero new strings:** reuses existing `MumboComposerActionBannerView` and existing `Localizable.xcstrings` keys (`"Editing message"`, `"Cancel edit"`).
4. **Delete:**
   - Always presents a native `.confirmationDialog` (`"Delete Message?"`, destructive `"Delete"`, `"Cancel"`).
   - Author may delete own messages (channel & DM). Users with `manage_messages` may delete others' channel messages (**never** DMs).
   - Optimistically renders localized tombstone (`"This message was deleted"` / `"此消息已删除"`), clearing `body`, `attachmentIDs`, `mentionIdentities`, `mentionAll`, and `reactions`.
   - On failure: restores exact previous snapshot and surfaces error toast + inline notice.
5. **Reactions:**
   - Quick emoji list: `["👍", "❤️", "😂", "🎉", "😮", "😢"]` plus `More Emoji…` popover with system emoji picker trigger (`NSApp.orderFrontCharacterPalette(nil)` on macOS; custom emoji text input on both platforms).
   - Clicking any reaction pill optimistically toggles `PUT` / `DELETE` (`.../reactions/{percent-encoded-emoji}`).
   - Wrapping `MumboReactionFlowLayout` ensures zero horizontal clipping on compact widths.
   - On failure: restores exact previous reaction array and surfaces error toast + inline notice.
6. **Real-Time SSE & Reconnect Sync:**
   - Handles `message_updated` (plus `message_edited` alias), `message_deleted`, `direct_message_updated` (plus `direct_message_edited` alias), `direct_message_deleted`, and `message_reactions_updated` (both `channel` and fail-closed `direct` scopes).
   - For `message_reactions_updated` in DMs, resolves the conversation peer symmetrically relative to `actor` (`actor == local ? peer_identity : actor`) and rejects unrelated events.
   - Preserves viewer's `reacted_by_me` flag when another user reacts (`actor != localIdentity`).
   - Updates only the targeted message in place without duplicating or reordering the timeline.
   - On SSE reconnect or `lag`, refreshes focused channel history and focused DM history so missed edits, deletions, and reactions reconcile cleanly in place.
7. **Accessibility (VoiceOver & Keyboard):**
   - Reaction pills announce `"<emoji>, <count> reactions[, reacted by you]"` with `.isSelected` trait and add/remove hint.
   - Quote headers announce `"Reply to <sender>: <preview>"` with jump/unavailable hint.
   - Tombstones announce `"This message was deleted"`.
   - Composer banners announce `"Cancel reply"` / `"Cancel edit"`.
   - `Escape` dismisses open reaction picker, closes `@mention` popover, cancels edit (**preserving composer focus**), or cancels reply before dismissing composer focus.
8. **Localization:**
   - All strings have both `en` and `zh-Hans` entries in `clients/apple/Sources/MumboUI/Resources/Localizable.xcstrings`.
