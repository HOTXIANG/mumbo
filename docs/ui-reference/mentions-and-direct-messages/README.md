# Mentions (`@user` / `@all`) & Unread `@` Badges — Apple-First Benchmark Reference (Part 1)

> **Source baseline:** `clients/apple/Sources/MumboCore/{Models.swift,MumboMentionParser.swift,MumboPreferences.swift,MumboSessionStore.swift}` and `clients/apple/Sources/MumboUI/{MentionAutocompleteView.swift,PasteInterceptingTextInput.swift,MessagesView.swift,ImageAttachmentSupport.swift,ChannelTreeView.swift,PreferencesView.swift,MumboRootView.swift,Resources/Localizable.xcstrings}` (macOS 14+ / iOS 17+, SwiftUI + Liquid Glass / system materials).
> **Related Issues:** `#570` (Apple benchmark — Part 1: mentions), `#572` (Apple benchmark — Part 2: dedicated 1:1 DM inbox & thread view), `#568` (server structured mention metadata & `@all` rate limit), `#569` (server `GET /api/v1/direct-messages` & private `direct_message_created` SSE).
> **Cross-platform rule:** Android (Jetpack Compose), Windows (WinUI 3), Linux (GTK4/libadwaita), and Web must follow [`docs/UI_DESIGN_RULES.md`](../../UI_DESIGN_RULES.md) and faithfully replicate these layout metrics, color tokens, keyboard precedence, pill/bubble highlight states, and privacy invariants on their native UI SDKs.

---

## 1. Screenshots (Light & Dark Synthetic Captures, 2× Retina)

| View / State | Light Mode | Dark Mode | Dimensions (pt) |
| --- | :---: | :---: | :---: |
| Mention timeline + composer `@` autocomplete popover: self-mention & `@all` highlighted bubbles (amber wash + `3 pt` leading accent bar), outgoing pill contrast, floating glass `@` popover above the `#525` single `+` composer (`@all` pinned first, green in-channel dot, keyboard selection highlight), and sidebar `@` unread mention badge | ![Mentions Autocomplete Light](screenshots/macos-mentions-autocomplete-light.png) | ![Mentions Autocomplete Dark](screenshots/macos-mentions-autocomplete-dark.png) | `640 × 680` |
| Tapped `@user` mention pill → `UserProfileInspectorPopover` (`300 pt` wide, `"Message"` / `"私聊"` action) alongside sidebar channel row `@` mention badge (`#B45309` amber capsule + numeric unread count) | ![Mentions Profile Popover Light](screenshots/macos-mentions-profile-popover-light.png) | ![Mentions Profile Popover Dark](screenshots/macos-mentions-profile-popover-dark.png) | `640 × 380` |

> **Synthetic demo data (zero real credentials / zero PII):**
> - Rendered directly from real `MumboUI` views (`MumboMentionAutocompletePopover`, `MumboMentionBadgeView`, `RestrictedMessageBodyView`, `UserProfileInspectorPopover`, `IMessageBubbleShape`, `MumboAvatarView`) at `scale = 2.0` via `ImageRenderer` with identical synthetic fixtures for both Light and Dark modes.
> - All identities (`maya`, `alex`, `sam`, `noah`, `you` / display name `Jordan`), channels (`Studio-Lobby`, `Design-Review`, `Sound-Booth`, `General`), and timestamps are 100% synthetic.

---

## 2. Layout Metrics & Design Tokens (`MumboMentionUIStyle`)

| Token | Value | Notes |
| --- | :---: | --- |
| `popoverCornerRadius` | **`14 pt`** | Continuous rounded rectangle with Liquid Glass / `.regularMaterial` fallback |
| `popoverRowHeight` | **`40 pt`** | Uniform touch/pointer row height (`minHeight: 38 pt` + `2 pt` spacing) |
| `popoverMaxVisibleRows` | **`6`** | Scrollable beyond 6 candidates (`popoverMaxHeight = 252 pt`) |
| `popoverHorizontalPadding` / `vertical` | **`8 pt` / `6 pt`** | Content margins inside popover |
| `popoverRowHorizontalPadding` / `cornerRadius` | **`10 pt` / `9 pt`** | Keyboard selection highlight inset capsule |
| `popoverAvatarSize` | **`24 pt`** | Circular avatar or amber `@` badge icon inside autocomplete rows |
| `popoverBottomSpacing` | **`6 pt`** | Gap above `#525` composer bar (`+` menu & inline `↑` Send button unchanged) |
| `pillCornerRadius` | **`6 pt`** | Inline `@user` / `@all` pill highlight radius |
| `pillHorizontalPadding` / `vertical` | **`4 pt` / `1 pt`** | Subtle horizontal breathing room inside wrapped message text |
| `highlightAccentBarWidth` | **`3 pt`** | Leading amber accent bar on incoming self/`@all` mentioned bubbles |
| `sidebarBadgeMinWidth` / `height` | **`18 pt` / `18 pt`** | Capsule placed immediately left of the numeric channel unread badge |
| `sidebarBadgeFontSize` | **`10 pt`** | Bold `@` glyph in pure white |

### Semantic Colors & WCAG AA Contrast (`>= 4.5:1` in Light & Dark)

| Role | Light Mode | Dark Mode | Contrast Target |
| --- | --- | --- | --- |
| Sidebar `@` badge & `@all` row icon fill | `#B45309` (amber-700) | `#B45309` (amber-700) | `#FFFFFF` on `#B45309` = **5.02:1** |
| Self/`@all` highlight accent bar | `#D97706` (amber-600) | `#FBBF24` (amber-400) | Visual affordance |
| Self/`@all` bubble wash | `rgba(245, 158, 11, 0.11)` | `rgba(245, 158, 11, 0.16)` | Preserves `.primary` text contrast |
| Self/`@all` bubble border | `rgba(217, 119, 6, 0.42)` | `rgba(251, 191, 36, 0.46)` | Subtle hairline (`1 pt`) |
| Self/`@all` inline pill text | `#92400E` (amber-800) | `#FCD34D` (amber-300) | **> 6:1** Light / **> 8:1** Dark |
| `@user` inline pill text (incoming) | `#1D4ED8` (blue-700) | `#93C5FD` (blue-300) | **> 6:1** Light / **> 8:1** Dark |
| `@user` / `@all` inline pill (outgoing blue bubble) | `#FFFFFF` on `black @ 22–26%` | `#FFFFFF` on `black @ 22–26%` | **5.28:1–7.22:1** across outgoing blue gradient |
| Active selection row in popover | `accentColor @ 14%` | `accentColor @ 28%` | Clear keyboard focus stop |
| In-channel presence dot | `Color.green` (`6 pt`) | `Color.green` (`6 pt`) | Decorative (announced via VoiceOver hint) |

---

## 3. Data Contract & Pure Policy Rules

### OpenAPI Sync (`#568` → `MumboCore`)
- `MumboMessage` and `CreateMessageRequest` carry optional `mention_identities: [String]?` (max `50`, max length `128`, trimmed, deduplicated preserving order, no control chars) and `mention_all: Bool?`.
- `MumboChatMessage` decodes `mention_identities` (`[]` default) and `mention_all` (`false` default) backward-compatibly when omitted from legacy caches or older servers.
- **DM safety invariant:** `mention_all` is **strictly coerced to `false`** on `MumboChatMessage(kind: .directMessage)`, hidden from DM autocomplete, stripped in `extractMentions(..., isDirectMessage: true)`, and sent as `nil` in `dispatchDirectMessage`.

### Parser & Ranking (`MumboMentionParser`)
- **Boundary rules:** Triggers on `@` at start of text, after whitespace/newline, after CJK/ASCII punctuation, or immediately after CJK characters (e.g., `你好@小明`). **Strictly excludes email addresses** (`alice@example.com`, `foo.bar@baz`, `user_1@host`) where `@` is preceded by ASCII alphanumeric, `.`, `_`, `%`, or `+`.
- **UTF-16 safety:** Caret scanning and token replacement operate safely on `String.Index` / UTF-16 ranges so CJK, emoji, and surrogate pairs never slice mid-character.
- **Ranking order:**
  1. `@all` / `@所有人` pinned first in channels (hidden in DM mode).
  2. Active channel participants (`isInActiveChannel == true`).
  3. Online server users (`isOnline == true`).
  4. Recent channel history senders.
  - Matches case-insensitive query against `displayName`, local `alias` / note, or `identity` (prefix matches before substring matches).
- **Phantom-mention prevention:** `extractMentions` only keeps identities whose `@<identity>` token still appears in the submitted text.

### Unread `@` Counter & Notification Gating
- `MumboUnreadTracker.channelMentionCounts` increments on incoming non-history, non-system, non-self, non-ignored messages that mention `localIdentity` or `mention_all == true` while `!isFocused`.
- Cleared automatically on `setFocusedChannel(_:)` and `clearServerScopedState()`.
- `MumboNotificationPreferences.chatMention` defaults to `true`, decodes legacy JSON missing the key as `true`, participates in `hasAnyEnabled`, and is exposed as `"Chat mention"` (`提及我`) in `PreferencesView`.

---

## 4. Interaction, Keyboard Precedence & Preserved Baselines

### Keyboard Precedence (`MumboPasteInspector`)
| Key | IME Marked Text | Quick Look Open | Mention Popover Open | Closed |
| --- | :---: | :---: | :---: | :---: |
| `↑` / `↓` | Pass through | Pass through | Move selection (wrap-around) | Pass through |
| `Tab` | Pass through | — | Accept highlighted candidate | Pass through |
| `Enter` / `Return` | Pass through | — | Accept highlighted candidate | Submit message (`#525`) |
| `Shift`/`Option` + `Return` | Pass through | — | Insert newline | Insert newline |
| `Esc` | Pass through | Pass through | Dismiss mention popover only | Blur composer |

### Inline Pill Interaction
- Tapping any `@user` pill (`mumbo-mention://user/<identity>`) opens `UserProfileInspectorPopover` anchored to the bubble, reusing its `"Message"` / `"私聊"` action to open a 1:1 DM target.
- Clicking a channel or switching DM target clears autocomplete state and any open profile popover.

### Preserved Apple Baselines
- `#472` clean 3-button titlebar untouched.
- `#525` single `+` composer menu & inline trailing `↑` Send button untouched (autocomplete floats above).
- `#532` NeoMumble v3 chrome (`sidebarFooter` RTT, concentric sender pills) untouched.
- `#533` unconditional `.mumboScrollEdgeEffect` preserved on both timelines and overflowing popover scroll view.
- `#554` `PasteInterceptingTextInput` keeps `translatesAutoresizingMaskIntoConstraints == true`, pure `sizeThatFits`, async state dispatch, and full closure/delegate teardown in `dismantleNSView`.
- `#562` who-read watermark avatar stacks, inline names, and Reader Inspector untouched.

---

## 5. Localization (`Localizable.xcstrings`)

| English (`en`) | Simplified Chinese (`zh-Hans`) |
| --- | --- |
| `@all` | `@所有人` |
| `Notify everyone in channel` | `通知频道内所有人` |
| `Chat mention` | `提及我` |
| `1 unread mention` | `1 条提及未读` |
| `%lld unread mentions` | `%lld 条提及未读` |
| `Direct Message` | `私聊` |
| `Message` | `私聊` |
| `Mention suggestions` | `提及建议` |
| `Mention everyone (@all)` | `提及所有人（@所有人）` |
| `In channel` | `当前频道` |

---

## 6. Accessibility (VoiceOver & Motion)

- **Popover container:** Labeled `"Mention suggestions"`.
- **Candidate rows:** Combined single accessible stop (`"DisplayName, @identity"` with hint `"In channel"`, or `"Mention everyone (@all)"`) with `.isSelected` trait on the highlighted keyboard row.
- **Sidebar `@` badge:** Announces `"1 unread mention"` / `"<N> unread mentions"` independently alongside the numeric unread badge.
- **Motion:** Respects `@Environment(\.accessibilityReduceMotion)` for popover entrance/dismissal transitions.

---

# Part 2 — Dedicated 1:1 Direct Messaging Inbox, Private SSE & Thread View (`#572`)

> **Source baseline:** `clients/apple/Sources/MumboCore/{Models.swift,MumboAPIClient.swift,MumboSessionStore.swift}` and `clients/apple/Sources/MumboUI/{DirectMessagesUI.swift,ChannelTreeView.swift,MessagesView.swift,MumboRootView.swift,UserProfileSupport.swift,Resources/Localizable.xcstrings}` (macOS 14+ / iOS 17+, SwiftUI + system materials).
> **Related Issues:** `#572` (Apple DM benchmark), `#569` (server `GET /api/v1/direct-messages` & ephemeral private `direct_message_created` SSE).

---

## 7. Part 2 Screenshots (Light & Dark Synthetic Captures, 2× Retina)

| View / State | Light Mode | Dark Mode | Dimensions (pt) |
| --- | :---: | :---: | :---: |
| Collapsible sidebar **Direct Messages** inbox (expanded with online dots, relative timestamps, `"You: "` prefix, `"[Image]"` fallback, and unread badge — updated to accessible Apple red `#D70015` in `#833`; archived PNGs reflect pre-`#833` capture until next screenshot pass; collapsed strip showing summed unread badge) alongside the `+` **New Direct Message** searchable picker popover (self excluded, ignored user pill) | ![DM Inbox Sidebar Light](screenshots/macos-dm-inbox-sidebar-light.png) | ![DM Inbox Sidebar Dark](screenshots/macos-dm-inbox-sidebar-dark.png) | `640 × 365` |
| Dedicated **1:1 Direct Message** thread view: peer header (`Maya Chen`, `@maya · Online`) with trailing `"← Back to #Studio-Lobby"` capsule, incoming/outgoing bubbles, dark translucent `@maya` mention pill on outgoing blue gradient, `#562` peer read receipt (`Read · 10:42`), privacy footer (`@all` disabled), and `#525` single `+` composer & inline Send button | ![DM Thread Light](screenshots/macos-dm-thread-light.png) | ![DM Thread Dark](screenshots/macos-dm-thread-dark.png) | `640 × 460` |

> **Synthetic demo data (identical fixtures across Light & Dark, zero real credentials / zero PII):**
> - Rendered at `scale = 2.0` via `ImageRenderer` directly from `MumboDirectMessageSectionView`, `MumboDirectMessageHeaderView`, `MumboDirectAvatarWithPresenceView`, and `MumboAvatarView` (for the `+ New DM Picker Popover` preview, `TextField` / `ScrollView` are rendered with identical layout tokens because `ImageRenderer` cannot snapshot AppKit controls).
> - Synthetic identities: `Maya Chen` (`@maya`, online, 3 unread), `Alex Rivera` (`@alex`, online, outgoing preview `"You: Ready for design review!"`), `Sam Patel` (`@sam`, online, `Ignored`), `Noah Park` (`@noah`, offline, attachment-only `"[Image]"`), and local self `Jordan` (`you`, strictly excluded from picker).
> - Synthetic channel: `#Studio-Lobby`.

---

## 8. Part 2 Layout Metrics & Design Tokens (`MumboDirectMessageUIStyle`)

| Token | Value | Notes |
| --- | :---: | --- |
| `sectionHeaderHeight` | **`28 pt`** | Collapsible sidebar header with chevron, title, collapsed unread pill, and `+` button |
| `rowCornerRadius` | **`10 pt`** | Continuous rounded rectangle selection highlight |
| `rowHorizontalPadding` / `vertical` | **`8 pt` / `6 pt`** | Comfortable pointer & touch row inset |
| `rowAvatarSize` | **`32 pt`** | Circular `MumboAvatarView(usesInitialFallback: true)` |
| `headerAvatarSize` | **`30 pt`** | Dedicated 1:1 DM thread header avatar |
| `headerHeight` | **`52 pt`** | Minimum height inside detail pane (leaves `#472` 3-button titlebar untouched) |
| `onlineDotSize` / `borderWidth` | **`8 pt` / `1.5 pt`** | Green presence dot at bottom-trailing with platform surface ring |
| `badgeMinWidth` / `height` | **`18 pt` / `18 pt`** | Unread capsule (`99+` cap), `10 pt` bold monospaced digit; horizontal padding `0 pt` (`1`–`9`, circular) / `5 pt` (`10+` / `99+`, capsule) matching channel unread badges |
| `pickerWidth` / `maxHeight` | **`280 pt` / `340 pt`** | Searchable `+` New Direct Message popover |
| `pickerAvatarSize` / `rowHeight` | **`28 pt` / `44 pt`** | Consistent row target inside picker scroll view |
| `backButtonHeight` / `horizontalPadding` | **`28 pt` / `11 pt`** | Trailing `"Back to #<Channel>"` capsule button |
| `emptyStateAvatarSize` | **`56 pt`** | Centered avatar in `MumboDirectMessageEmptyStateView` |

### Measured WCAG AA Contrast Ratios (`>= 4.5:1` in Light & Dark)

| Role | Light Mode | Dark Mode | Measured Contrast |
| --- | :---: | :---: | :---: |
| DM unread badge fill + text | `#FFFFFF` on `#D70015` | `#FFFFFF` on `#D70015` | **5.38:1** |
| `"Back to #<Channel>"` capsule | `#1D4ED8` on `#DDEAF7` | `#93C5FD` on `#1F354D` | **5.48:1** (Light) / **6.95:1** (Dark) |
| Outgoing blue bubble `@user` pill | `#FFFFFF` on `black @ 24%` | `#FFFFFF` on `black @ 24%` | **5.28:1–7.22:1** |
| `MumboAvatarView` fallback white initials | `#FFFFFF` on `#1E62D0` | same | **5.66:1** |
| `MumboAvatarView` fallback white initials | `#FFFFFF` on `#2E7D32` | same | **5.13:1** |
| `MumboAvatarView` fallback white initials | `#FFFFFF` on `#6A1B9A` | same | **9.39:1** |
| `MumboAvatarView` fallback white initials | `#FFFFFF` on `#B7472A` | same | **5.32:1** |
| `MumboAvatarView` fallback white initials | `#FFFFFF` on `#00695C` | same | **6.61:1** |
| `MumboAvatarView` fallback white initials | `#FFFFFF` on `#455A64` | same | **7.24:1** |
| Selected inbox row highlight | `accentColor @ 14%` | `accentColor @ 28%` | Preserves `.primary` label legibility |

---

## 9. Interaction, Data Separation, Privacy & Unified Entrypoints

- **Strict timeline separation:** `MumboSessionStore.timelineMessages(for:)` returns **only** channel messages (`chatMessages(for:)`). 1:1 DMs live exclusively in `directMessages(for:)` (filtering ignored senders).
- **Canonical API & zero cache:** `listDirectConversations`, `listDirectMessages`, `sendDirectMessage`, `getDirectReadCursor`, and `setDirectReadCursor` all target `/api/v1/direct-messages*` (never `/api/v1/dm/`) with header-only `Authorization: Bearer <join JWT>`, `cachePolicy: .reloadIgnoringLocalCacheData`, and `Cache-Control: no-store`.
- **Fail-closed real-time private SSE:** `direct_message_created` frames require `scope == .direct`, non-empty `localIdentity`/`senderIdentity`/`recipientIdentity`, and `localIdentity == senderIdentity || localIdentity == recipientIdentity`. Ephemeral private frames (`id: 0` or omitted) never advance public `Last-Event-ID`.
- **In-flight refresh race safety:** `refreshDirectConversations()` tracks `directConversationsMutationGeneration` so an in-flight GET never overwrites a newer live SSE or optimistic DM row received while the request was pending.
- **Session scope & zero leakage:** Full 4-field scope checks `(sessionScopeGeneration, currentServerKey, activeBookmark?.identity, activeJoinToken)` guard async awaits and catches. Zero DM bodies, peer identities, cursors, or JWTs are ever written to `MumboDiagnosticsLogBuffer`, `os.Logger`, `print`, or error toasts (`"Direct message could not be sent."`).
- **4 unified DM entrypoints (all route to `openDirectMessage(identity:displayName:)`):**
  1. Sidebar participant context menu `"Direct Message"` (`ChannelTreeView.swift`)
  2. `UserProfileInspectorPopover` `"Message"` button (`UserProfileSupport.swift`)
  3. Chat sender pill/avatar right-click `"Direct Message"` (`MessagesView.swift`)
  4. `@mention` chip tap → `UserProfileInspectorPopover` `"Message"` button (`MessagesView.swift`)
- **Voice continuity:** Clicking `"Back to #<Channel>"` clears `directMessageTarget` and `focusedDirectPeerID` without touching LiveKit voice transport.
- **Preserved baselines:** `#472` 3-button titlebar, `#525` single `+` composer & inline Send button, `#532` NeoMumble v3 chrome, `#533` unconditional `.mumboScrollEdgeEffect`, `#554` composer delegate teardown, `#555` eager `.original` guards, `#562` who-read receipts, and `#570` mentions (`@all` strictly disabled in DM mode).

---

## 10. Part 2 Localization & VoiceOver

| English (`en`) | Simplified Chinese (`zh-Hans`) |
| --- | --- |
| `Direct Messages` | `私信` |
| `New Direct Message` | `发起私信` |
| `Search people…` | `搜索成员…` |
| `No direct messages yet` | `暂无私信会话` |
| `No matching people` | `未找到匹配的成员` |
| `Back to #%@` | `返回 #%@` |
| `Back to channel` | `返回频道` |
| `Start a conversation with %@` | `开始与 %@ 对话` |
| `Messages are private between you and %@.` | `仅你与 %@ 可见此私信会话。` |
| `You: %@` | `你：%@` |
| `Online` / `Offline` | `在线` / `离线` |
| `Ignored` | `已忽略` |
| `1 unread direct message` | `1 条未读私信` |
| `%lld unread direct messages` | `%lld 条未读私信` |
| `Open direct messages` / `Collapse direct messages` | `展开私信` / `收起私信` |

- **Section header:** Announces `"Direct Messages"` with hint `"Open direct messages"` / `"Collapse direct messages"`, and independent badge count (`"1 unread direct message"` / `"<N> unread direct messages"`) when collapsed.
- **Conversation rows:** Combined single accessible stop: `"<Name>, <Online/Offline>, <preview>, <unread count>"` with `.isSelected` trait when active.
- **Thread header back button:** Announces `"Back to #<Channel>"` with hint `"Back to channel"`.
- **Avatar dots:** Online presence dot is marked `.accessibilityHidden(true)` because online/offline status is already included in the row and header labels.
