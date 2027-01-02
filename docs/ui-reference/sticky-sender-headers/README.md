# Sticky Floating Sender ID Headers & 15-Minute Message Grouping

> **Apple benchmark Issue:** `#1005` (`feat(apple): unify 15-minute consecutive sender grouping and restore sticky floating sender ID headers in chat`)
> **Verified source baseline:** `origin/main` @ `826c6ea3`
> **Related specs:**
> - [`docs/UI_DESIGN_RULES.md`](../../UI_DESIGN_RULES.md)
> - [`docs/ui-reference/liquid-glass-materials/README.md`](../liquid-glass-materials/README.md)
> - [`docs/ui-reference/apple-native-parity/README.md`](../apple-native-parity/README.md)
> - [`docs/ui-reference/neomumble-chrome-v3/README.md`](../neomumble-chrome-v3/README.md)
> **Cross-platform follow-up Issues:** `#1006` (Windows), `#1007` (Linux), `#1008` (Android), `#1009` (Web)

---

## 1. Unified 15-Minute & Local Calendar-Day Grouping Contract

Consecutive message grouping (`MumboMessageGrouper`) and centered time separators (`IMessageTimeSeparatorHelper.shouldShowSeparator`) share a single canonical boundary:

| Rule | Value / Semantics |
| --- | --- |
| Default window (`MumboMessageGrouper.defaultWindowSeconds`) | `900` seconds (`15 min`), matching `IMessageBubbleMetrics.timestampGapInterval` (`900`) |
| Merge predicate | Non-system message with matching `(senderID, kind, recipientID)`, same local calendar day (`calendar.isDate(lastSentAt, inSameDayAs: message.sentAt)`), and strict `abs(message.sentAt.timeIntervalSince(lastSentAt)) < windowSeconds` |
| Time separator predicate | `!calendar.isDate(previousDate, inSameDayAs: currentDate) \|\| abs(gap) >= 900` |
| `899 s` same day | Merges into **1 group** (no extra centered separator) |
| `900 s` same day (exact) | Splits into **2 groups** (centered separator renders above the new group) |
| `> 900 s` same day | Splits into **2 groups** (centered separator renders above the new group) |
| `23:59 -> 00:01` local midnight crossing | Splits into **2 groups** under the active `Calendar` / `TimeZone` (centered separator renders above the new group) |
| System event pill (`kind == .systemEvent`) | Standalone `.systemEvent` pill breaking surrounding groups |
| `senderID` / `kind` / `recipientID` change | Always starts a new group |
| Group ID | Preserved as `"grp-\(message.clientMsgID)-\(message.senderID)"` |
| Memoizer cache sync | `MumboMessageTimelineMemoizer.resolve(..., calendar: .current)` includes `calendar` in its `Equatable` cache key and forwards it to both `MumboMessageGrouper.group` and `computeTimeSeparatorIDs(for:calendar:)` |

---

## 2. Header Visibility Matrix

Header visibility retains unchanged iMessage semantics:

```swift
let showsGroupHeader = isDedicatedDM ? !isMine : (!isMine || isPM)
```

| Conversation Mode | Message Kind & Sender | Shows / Pins Sender ID Pill? |
| --- | --- | :---: |
| Channel view | Incoming peer channel message (`!isMine`, channel) | **Yes** |
| Channel view | Outgoing self channel message (`isMine`, channel) | **No** (no redundant self pill) |
| Channel view | Legacy inline PM incoming (`!isMine`, `kind == .directMessage`) | **Yes** |
| Channel view | Legacy inline PM outgoing (`isMine`, `kind == .directMessage`) | **Yes** |
| Dedicated DM view | Incoming peer message (`!isMine`) | **Yes** |
| Dedicated DM view | Outgoing self message (`isMine`) | **No** (no redundant self pill) |
| Any | System event pill (`kind == .systemEvent`) | **No** (standalone centered pill) |

---

## 3. Sticky Positioning & Push-Up Collision Formula

Canonical pure calculation lives in `MumboStickySenderHeaderCalculator` (`clients/apple/Sources/MumboCore/Models.swift`, `Foundation`-only — zero `CoreGraphics`, `AppKit`, or `UIKit` imports, using `Double` metrics):

- **Candidate:** `(groupID: String, minY: Double, maxY: Double, headerHeight: Double, hasHeader: Bool)` measured in the scroll viewport coordinate space (`"mumbo-chat-scroll"`), starting at the sender ID pill **below** any centered `timeSeparatorHeader` and ending at the bottom of that group's message stack.
- **Filtering:** Keep only candidates with `hasHeader == true`, finite `minY`/`maxY`, `minY < topInset`, and `maxY > topInset`.
- **Tie-breaking:** If multiple candidates overlap transiently, pick the candidate with the largest `minY` still `< topInset` (document order top-to-bottom).
- **Default height fallback:** When `headerHeight <= 0` or non-finite, clamp to `defaultHeaderHeight = 32.0` (`MumboChatHeaderMetrics.defaultCapsuleHeight + 2`).
- **Push-up collision:**
  ```text
  pushOffset = min(0.0, candidate.maxY - topInset - effectiveHeight)
  viewportY  = topInset + pushOffset
  ```
  - While `candidate.maxY >= topInset + effectiveHeight`: pill stays flush at `viewportY = topInset` (`pushOffset == 0.0`).
  - As the group's trailing edge enters `(topInset, topInset + effectiveHeight)`: pill slides smoothly upward out of view (`-effectiveHeight < pushOffset < 0.0`), clipped cleanly at `topInset`.
  - Once `candidate.maxY <= topInset`: candidate exits and the overlay clears until the next header-bearing group crosses `minY < topInset`.
- **Rounding & redraw deduplication:** Quantize `roundedPushOffset = (pushOffset / roundingQuantum).rounded() * roundingQuantum` (`defaultRoundingQuantum = 0.5`), normalizing `-0.0` to `+0.0` (and `pushOffset` `-0.0` to `+0.0`). Update view state (`@State`) **only** when `(groupID, roundedPushOffset)` changes.

---

## 4. Platform Mechanics & Interaction Parity (Apple Benchmark)

| Aspect | iOS / iPadOS (`#if os(iOS)`) | macOS (`#else`) |
| --- | --- | --- |
| Scroll container | `LazyVStack(..., spacing: 12, pinnedViews: [.sectionHeaders])` | Bounded non-lazy `VStack` preserved intact (`#610` fixed-length scrollbar guarantee) |
| Time separator behavior | Rendered **outside** `Section`'s `header:` closure (direct sibling before `Section`, `-6 pt` bottom padding to retain `6 pt` gap) so separators scroll away naturally | Rendered **above** the measured sticky group `VStack` so separators scroll away naturally |
| Pinning mechanism | Native SwiftUI `Section` header pinning | Top-clipped floating overlay inside `ZStack(alignment: .topLeading)` sitting **above** `.mumboScrollEdgeEffect`, driven by `MumboStickySenderHeaderCalculator` and non-publishing `ChatTimelineInteractionStore` |
| Inline header while pinned | Single header rendered by `Section` | Inline header set to `opacity(0)` / `accessibilityHidden(true)` while `pinnedHeaderGroupID == group.id` to avoid doubled pills/shadows |
| Coordinate-space alignment | Managed natively by `ScrollView` + `LazyVStack` | Zero-height `StickyHeaderTopInsetKey` anchor at the safe-area-aligned overlay origin in `"mumbo-chat-scroll"`; local `.offset(y: pinnedHeaderRoundedOffset)` equals `topInset + pushOffset` without double-adding top safe area |
| Hit-testing | Native `Section` header pill hit area | Scoped strictly to the pill `Button`; trailing `Spacer` and container omit `contentShape`/`onTapGesture` so clicks, text selection, and scrolling pass straight through |
| Profile inspector popover | `inspectingProfileGroupID` | Dedicated `inspectingPinnedProfileGroupID` on the floating overlay; cleared when the active pinned group changes/exits or the conversation switches |
| Right-click / context menu | `Direct Message` when `!isMine && onStartDirectMessage != nil` | Same (`Direct Message` when `!isMine && onStartDirectMessage != nil`) |

---

## 5. Geometry, Light/Dark Contrast & Liquid Glass Compliance

- **Concentric capsule geometry (unchanged):** `MumboChatHeaderMetrics` (`defaultAvatarInset = 3.0 pt`, `defaultCapsuleHeight = 30.0 pt`, `defaultTrailingPadding = 12.0 pt`).
- **Spacing rhythm (unchanged):** `timelineGroupSpacing = 12 pt`, `6 pt` between separator / header / messages, `timelineMessageSpacing = 4 pt`, `timelineHorizontalPadding = 16 pt`.
- **Timestamp-free sender ID pill (`#1058`, `MumboChatHeaderMetrics.showsPillTimestamp == false`):**
  - The sender ID pill displays **only** sender identity chrome: concentric avatar (or legacy PM envelope icon) + optional friend badge + sender name (or legacy PM label) + optional custom note badge.
  - **Zero inline timestamp** (`group.startedAt` is omitted from the sender ID pill). Timestamps remain exclusively on centered 15-minute time separators and left-swipe / hover per-message timestamps.
- **Borderless elevated pinned pill contrast (`#1058`, `ChatGlassCapsuleModifier`, `MumboChatHeaderMetrics.showsPillBorderStroke == false`):**
  - Aligned with [`docs/ui-reference/liquid-glass-materials/README.md`](../liquid-glass-materials/README.md) Tier 2 elevated surface tokens so pinned sender pills remain crisp over scrolling blue, purple, pink, or neutral bubbles **without any extra `.strokeBorder` outline overlay**:
    - **Light:** `white @ 0.72` backing fill (`white @ 0.45` glass tint on OS 26+), **zero** border stroke overlay, ambient shadow `black @ 0.12` (`r=8, y=3` on OS 26+ / `r=7, y=2` fallback).
    - **Dark:** `#36363A @ 0.78` backing fill (`#2C2C2E @ 0.55` glass tint on OS 26+), **zero** border stroke overlay, **zero** neutral ambient drop shadow.
  - **OS fallback:** OS 26+ uses `.glassEffect(.regular.tint(...).interactive(), in: Capsule())` with zero `.strokeBorder`; OS 14–25 falls back cleanly to `.ultraThinMaterial` + elevated backing fill with zero `.strokeBorder` and Light-mode shadow only.
  - **Scroll-performance red line:** Inline non-elevated headers (`isElevated: false`) remain borderless/scroll-safe, and **zero** new blur/refractive shaders are added to scrolling message rows.

---

## 6. Capture Provenance / Screenshot Status

Real-app WindowServer Light/Dark PNG baselines were **not captured in this automated swarm run** (no foreground GUI takeover or full `.app` bundle staging was performed while disk free space sat at ~90 GiB / 96% utilization). Do **not** substitute synthetic mockups or offscreen `ImageRenderer` captures.

When capturing canonical real-app `MumboApp` baselines in a dedicated macOS GUI run:
- Use `scripts/capture-macos-ui-reference.sh --scenario <id>` with `NSApp.isActive == true && window.isKeyWindow == true`, `/usr/sbin/screencapture -x -o -l <windowNumber>`, staged `.app` bundle (`LC_BUILD_VERSION.sdk >= 26.0` on macOS 26+), and 100% synthetic data (`MockVoiceTransport` + in-memory `MumboSessionStore`).
- Capture Light and Dark shots covering:
  1. Mid-group pinned sender ID pill floating over scrolled blue/purple/pink/neutral bubbles.
  2. Push-up collision transition (`-headerHeight < pushOffset < 0`) with incoming next group below.
  3. Centered time separator scrolled cleanly away above a pinned sender ID pill.
  4. Pinned sender pill profile inspector popover open over scrolled content.
- Record `host_macos`, `linked_sdk`, `sdk_build`, `bundle_path`, scene name (`WindowGroup("Mumbo") / MumboWorkspaceView`), and exact reproducible command in this file.

---

## 7. Cross-Platform Native Replication Map

> **Updated contract (`#1058`):** All platforms MUST replicate the **borderless** (zero outer stroke / hairline outline) and **timestamp-free** (no inline `startedAt` timestamp inside the pill) sender ID nameplate while preserving centered 15-minute time separators and per-message swipe/hover timestamps.

| Platform (Tracking Issue) | Native Grouping & Separator Sync | Native Sticky / Push-Up Primitive | Borderless, Timestamp-Free Elevated Pill & Scroll-Perf Red Line | Interaction & Hit-Test Parity |
| --- | --- | --- | --- | --- |
| **Windows / WinUI 3** (`#1006`) | `900 s` strict `<` + same local calendar day; sync time separators | Viewport-pinned floating overlay above `ItemsRepeater`/`ListView` driven by `pushOffset = min(0, groupMaxY - topInset - headerHeight)` quantized to `0.5 px` (or native sticky header if non-virtualized gaps match) | Tier 2 borderless elevated brush (`#FFFFFF @ ~0.72` L / `#36363A @ ~0.78` D, **zero** `1 px` stroke, Light-only shadow, **zero** inline pill timestamp); Acrylic fallback under reduced transparency; zero per-row shaders | Click opens profile flyout (separate pinned flyout state), right-click `Direct Message`; trailing area click-through |
| **Linux / GTK4 + libadwaita** (`#1007`) | `900 s` strict `<` + same local calendar day; sync time separators | Single stationary overlay pinned in a `GtkOverlay` above the scroll container using `pushOffset` math (`GtkListView` / `GtkBox` adjustment); centered separators inside content | Borderless flat/GSK elevated pill surface (`gsk::PathBuilder` continuous corners, **zero** border stroke, **zero** inline pill timestamp); **no `GskGLShader`, no `wgpu`, no per-row `gsk::BlurNode`** | Click opens profile popover, secondary-click `Direct Message`; `can-target=false` outside pill button |
| **Android / Jetpack Compose** (`#1008`) | `900 s` strict `<` + same local calendar day; sync time separators | `LazyColumn` `stickyHeader` (with time separator emitted as a separate `item` outside `stickyHeader` so only the pill pins), or overlay with identical `pushOffset` | Borderless Tier 2 translucent pill (API 33+ `mochi-compose` allowed only on static pinned chrome; flat elevated tint `< API 33`, **zero** outer border stroke, **zero** inline pill timestamp); zero per-item `RuntimeShader` in scrolling rows | Tap opens profile sheet, long-press `Direct Message`; transparent width outside pill passes touch/scroll through |
| **Web / TypeScript** (`#1009`) | `900 s` strict `<` + same local calendar day; sync time separators | CSS `position: sticky; top: 0` on the sender header row inside each group wrapper (keeping centered time separator outside the sticky wrapper so it scrolls away) | Borderless `--glass-bg-elevated` (`rgba(255,255,255,0.86)` L / `rgba(54,54,58,0.86)` D, **zero** border/`--glass-hairline` outline, Light-only shadow, **zero** inline pill timestamp); solid fallback on `prefers-reduced-transparency`; zero per-row `backdrop-filter` | `pointer-events: none` on sticky wrapper row, `pointer-events: auto` strictly on pill button; click opens profile popover, context menu `Direct Message` |
