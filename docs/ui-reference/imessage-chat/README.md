# iMessage Grouped Bubbles, Spring Motion & Photo Stacks UI Reference

> **Source baseline:** `clients/apple/Sources/MumboUI/{IMessageBubbleShape.swift,IMessagePhotoStackView.swift,MessagesView.swift}` (macOS 14+ / iOS 17+, SwiftUI + Liquid Glass on OS 26+ with `.regularMaterial` / `.ultraThinMaterial` fallback on earlier OSes).  
> **Related Issue:** `#507` (`feat(apple): replicate iMessage grouped bubbles, spring motion, and photo stacks`).  
> **Cross-platform rule:** Android (Jetpack Compose, `#511`), Windows (WinUI 3, `#509`), Linux (GTK4/libadwaita, `#510`), and Web (TypeScript, `#508`) must follow [`docs/UI_DESIGN_RULES.md`](../../UI_DESIGN_RULES.md) and faithfully replicate these layouts, tokens, spring timings, and interactions on their native UI SDKs.

---

## 1. Screenshots (Light & Dark Synthetic Captures, 2× Retina)

| View / State | Light Mode | Dark Mode | Dimensions (pt) |
| --- | :---: | :---: | :---: |
| Full chat timeline (`MessagesView`): centered `Today` time separator positioned **above** the sender header pill, incoming friend pink grouped bubbles (`.first` / `.middle` / `.last` with left curved tail + heart + `Mixer` note pill), outgoing vibrant blue Liquid Glass grouped bubbles (white underlined link + `Delivered` caption), incoming 4-image fanned Photo Stack (`1 / 4` dark-frosted glass badge + Grid toggle), 3-dot wave typing indicator capsule, and floating Liquid Glass composer bar (zero standalone Paste button) | ![Chat Light](screenshots/macos-imessage-chat-light.png) | ![Chat Dark](screenshots/macos-imessage-chat-dark.png) | `620 × 920` |
| Component anatomy benchmark (`IMessageBubbleShape`, `IMessageTypingIndicatorBubble`, `IMessagePhotoStackView`): outgoing & incoming `.single` / `.first` / `.middle` / `.last` corner-radius & tail matrix, typing wave vs. Reduce Motion `Typing…` fallback, semantic friend pink / PM purple / failed red bubbles, 4-layer fanned Photo Stack vs. 2-column Grid mode, and frameless single `2:3` photo (`0.75pt` inner stroke) | ![Components Light](screenshots/macos-imessage-components-light.png) | ![Components Dark](screenshots/macos-imessage-components-dark.png) | `780 × 740` |

> **Synthetic demo data & capture notes (zero real credentials / zero PII):**
> - Rendered directly from real `MumboUI` views inside an offscreen `NSHostingView` window on macOS 27.3 and captured at 2× Retina (`1240 × 1840` and `1560 × 1480` px).
> - All users (`Maya`, `Alex`, `Sam`), channel (`Studio-Lobby`), RFC 2606 links (`https://example.org/studio-notes`), and procedural PNG cards (`Sunset Ridge`, `Ocean Dusk`, `Studio Acoustic`, `Alpine Mist`, `Poster 2:3`) are 100% synthetic.

---

## 2. Bubble Geometry & Corner Tokens (`IMessageBubbleMetrics`)

| Token | Value | Notes |
| --- | :---: | --- |
| `outerCornerRadius` | **`18 pt`** | Standalone bubbles and outer/non-grouped corners (`>= 16pt` compatibility with `MumboChatStyle.bubbleCornerRadius`) |
| `groupedCornerRadius` | **`5 pt`** | Inner sender-edge corners between consecutive grouped bubbles |
| `tailWidth` | **`7 pt`** | Horizontal reach of the curved Bézier bottom tail past the bubble body rect |
| `tailHeight` | **`11 pt`** | Vertical span of the tail measured upward from the bottom edge |
| `timestampGapInterval` | **`900 s`** (`15 min`) | Minimum silence gap that inserts a centered time separator |
| `swipeTimestampRevealMax` | **`56 pt`** | Max horizontal timeline shift revealing per-message timestamps on left-swipe |
| `typingDotDiameter` | **`6.5 pt`** | Diameter of each typing capsule dot |
| `typingDotSpacing` | **`4 pt`** | Gap between adjacent typing dots |
| `typingDotWaveOffset` | **`-3.5 pt`** | Peak upward displacement of oscillating dots |
| `typingDotStaggerSeconds` | **`0.16 s`** | Phase delay between dot `i` and dot `i + 1` |
| `typingDotCycleDuration` | **`0.96 s`** | Full oscillation wave period |
| `scrollToBottomButtonSize` | **`36 pt`** | Circular floating Liquid Glass `arrow.down` button diameter |

### Corner Radius & Tail Matrix (`IMessageBubblePosition`)

| Position | Incoming (`.leading`, LTR) `[TL, TR, BL, BR]` | Outgoing (`.trailing`, LTR) `[TL, TR, BL, BR]` | Tail Shown |
| --- | --- | --- | :---: |
| `.single` | `[18, 18, 18, 18]` | `[18, 18, 18, 18]` | **Yes** |
| `.first` | `[18, 18, 5, 18]` | `[18, 18, 18, 5]` | No |
| `.middle` | `[5, 18, 5, 18]` | `[18, 5, 18, 5]` | No |
| `.last` | `[5, 18, 18, 18]` | `[18, 5, 18, 18]` | **Yes** |

- **Tail suppression rule:** When a text bubble is immediately followed by one or more image attachments inside the same message, `effectiveShowsTail` evaluates to `false` so the visual endpoint stays crisp on the bottom attachment/stack.
- **Spine alignment:** Reserve `tailWidth` (`7pt`) padding on the sender edge of **every** bubble, Photo Stack, and delivery caption in a message row so grouped bubbles share a razor-straight vertical edge regardless of tail visibility.
- **RTL mirroring:** Mirror logical `.leading` / `.trailing` sides horizontally when `layoutDirection == .rightToLeft`.
- **Bézier tail path (physical right-edge reference, mirrored for left):**
  - Body straight edge descends to `tailStartY = maxY - tailHeight`.
  - Outer sweep curve to tip `(maxX + tailWidth, maxY - 0.5)` with controls `(maxX, maxY - tailHeight * 0.42)` and `(maxX + tailWidth * 0.48, maxY - tailHeight * 0.14)`.
  - Concave inner return to `(maxX - 1.6, maxY - 2.6)` with controls `(maxX + tailWidth * 0.48, maxY + 0.35)` and `(maxX + tailWidth * 0.04, maxY - 0.85)`.
  - Smooth roll onto bottom baseline at `bottomJoinX = max(minX + bl, maxX - max(br, tailWidth + 7))` with controls `(maxX - 4.2, maxY - 0.15)` and `(bottomJoinX + (maxX - bottomJoinX) * 0.45, maxY)`.

### Semantic Surface Tokens

| Style | Light Mode | Dark Mode |
| --- | --- | --- |
| Outgoing (regular) | Blue vertical gradient `#148AFF` → `#0570F5`, white text, **white underlined links**, `0.75pt` top specular stroke (`white@0.32 → 0.08`), shadow `blue@0.26 r=7 y=2` | Same vibrant blue gradient (never dims on unfocused windows), shadow `blue@0.22 r=7 y=2` |
| Incoming (regular) | Liquid Glass neutral / `.regularMaterial` + `black@0.04`, stroke `1pt black@0.07`, shadow `black@0.06 r=4 y=1` | Liquid Glass neutral / `.regularMaterial` + `white@0.05`, stroke `1pt white@0.12`, no drop shadow |
| Friend | Pink tint wash `pink@0.13–0.14`, stroke `1pt pink@0.36` | Pink tint wash `pink@0.20–0.22`, stroke `1pt pink@0.36` |
| Direct Message (PM) | Purple tint wash `purple@0.14`, stroke `1pt purple@0.42` | Purple tint wash `purple@0.22`, stroke `1pt purple@0.42` |
| Failed | Red tint wash `red@0.12`, stroke `1pt red@0.48` + red `Not sent` / `Retry` | Red tint wash `red@0.20`, stroke `1pt red@0.48` + red `Not sent` / `Retry` |

---

## 3. Spring Motion & Reduce Motion Tokens (`IMessageMotionTokens`)

| Interaction | Default Animation | Reduce Motion Fallback |
| --- | --- | --- |
| Outgoing message entrance | `spring(response: 0.34, dampingFraction: 0.78, blendDuration: 0.08)` from offset `(+14, +18)` & scale `0.92` | `easeOut(0.15s)` opacity fade only (offset `0, 0`, scale `1.0`) |
| Incoming message entrance | `spring(response: 0.38, dampingFraction: 0.80, blendDuration: 0.08)` from offset `(-10, +8)` & scale `0.94` | `easeOut(0.15s)` opacity fade only (offset `0, 0`, scale `1.0`) |
| Photo Stack card cycle | `spring(response: 0.32, dampingFraction: 0.82)` | `easeOut(0.15s)` opacity fade |
| Stack ↔ Grid toggle | `spring(response: 0.36, dampingFraction: 0.84)` | `easeOut(0.15s)` opacity fade |
| Scroll-to-bottom jump | `spring(response: 0.35, dampingFraction: 0.88)` | `easeOut(0.15s)` opacity fade |
| Left-swipe timestamp snap-back | `spring(response: 0.30, dampingFraction: 0.82)` | `easeOut(0.15s)` opacity fade |
| Typing indicator dots | 3 dots oscillating `-3.5pt` vertically, `0.16s` stagger, `0.96s` cycle, opacity `0.36 → 0.90` | Static dots (`opacity: 0.45`, offset `0`) + subtle `"Typing…"` caption |

---

## 4. Photo Stack & Single-Image Geometry (`IMessagePhotoStackMetrics`)

| Token | Value | Notes |
| --- | :---: | --- |
| `maxVisibleLayers` | **`4`** | Caps rendered card layers per deck for smooth 60/120 Hz scrolling |
| `fanAnglesDegrees` | **`[0.0, -4.5, 4.8, -3.2]`** | Front card `0°`; background layers strictly alternating within `±3°–6°` (`0°` under Reduce Motion) |
| `layerOffsets` | **`[(0,0), (-10,3), (11,4), (-6,6)]`** | Front-to-back pt displacement (`(layer*4, layer*3)` under Reduce Motion) |
| `layerScales` | **`[1.0, 0.96, 0.92, 0.88]`** | Strictly decreasing front-to-back scale step |
| `swipeCommitThreshold` | **`48 pt`** | Horizontal drag threshold to cycle cards forward (left) / backward (right) |
| `stackCornerRadius` | **`18 pt`** | Continuous corner radius of deck cards |
| `stackCardMaxWidth × MaxHeight` | **`248 × 212 pt`** | Aspect-aware deck frame leaving `18h / 10v` margin for fan bleed |
| `stackShadowRadius / Y` | **`10 pt / 4 pt`** | `black@0.14` (Light) / `black@0.35` (Dark) |
| `gridSpacing` / `gridCornerRadius` | **`6 pt` / `12 pt`** | 2-column grid layout (`136 × 120 pt` tiles) |
| `singleImageCornerRadius` | **`16 pt`** | Frameless edge-to-edge card preserving true aspect ratio (`max 280 × 240`, `minTap 44`) |
| `singleImageInnerStrokeWidth` | **`0.75 pt`** | `black@0.08` (Light) / `white@0.14` (Dark) — zero redundant outer matte box |
| On-photo `1 / N` badge & toggle | Dark frosted pill | `.ultraThinMaterial` + `black@0.42`, `0.75pt white@0.24` border, crisp `.white` monospaced text/icons for WCAG contrast over any photo |

---

## 5. Interaction, Quick Look & Accessibility Rules

1. **Time separators & headers:** Centered `Today <time>` / `Yesterday <time>` / `<Weekday> <time>` / `<MMM d>, <time>` separator renders **above** the sender header pill on the first message, day changes, and gaps `>= 15 min`. Incoming groups and PMs show sticky sender headers (preserving friend heart, note pill, and PM badge); regular outgoing groups omit redundant `"You"` headers.
2. **Hover & left-swipe timestamps:** Desktop pointer hover smoothly fades in a short monospaced timestamp beside the hovered bubble. Touch/trackpad horizontal left-swipe (`dx < 0`, `|dx| > 1.4 × |dy|`) slides rows up to `56pt` left to reveal timestamps simultaneously and snaps back with `swipeSnapBack`. Disabled while dragging a Photo Stack card so gestures never collide.
3. **Delivery subtitles:** Outgoing `.sending` shows mini spinner + `"Sending…"`; latest outgoing `.sent` message shows `"Delivered"`; `.failed` shows red warning icon + reason (`"Not sent"` fallback) + `"Retry"` action.
4. **Floating scroll-to-bottom button:** Circular `36pt` Liquid Glass `arrow.down` button anchored bottom-trailing whenever `hasUnseenBelow && !isLockedToBottom`, displaying an accent unread count capsule when new messages arrive below the viewport.
5. **Photo Stack interactions & Quick Look handoff:**
   - Default mode for `2+` image attachments is `.stack`; one-tap toggle switches smoothly to 2-column `.grid`.
   - Cycle top card via horizontal drag (`>= 48pt`), macOS hover chevrons (`chevron.left` / `chevron.right`), or Left/Right arrow keys when focused.
   - Click top card (stack mode), any tile (grid mode), or press **Spacebar** (composer unfocused) to pass the **entire** `attachmentIDs` group and active card's exact frame into `NativeQuickLookPresenter` (`QLPreviewPanel` / `QLPreviewController`).
   - VoiceOver summarizes `"Photo stack, N images, showing X of N"` with custom actions: `Next photo`, `Previous photo`, `Switch to grid view`, `Open in Quick Look`.
6. **Preserved Wave 17A composer & focus invariants:** No standalone `"Paste image"` button (direct `Cmd+V` / `Ctrl+V` paste into composer), blank-area click blurs composer focus, Escape dismisses Quick Look before composer focus, and IME composition is never interrupted.

---

## 6. Eager `.original` Download, Disabled-Until-Ready & Retry Spec (`#555`)

> **Source baseline:** `clients/apple/Sources/MumboUI/{AttachmentPrefetchCache.swift,IMessagePhotoStackView.swift,ImageAttachmentSupport.swift,NativeQuickLookPresenter.swift,MessagesView.swift}`.
> **Cross-platform rule:** Downstream replication (`#556` — Windows, Linux, Web, Android) must faithfully mirror this lifecycle, visual badge placement, disabled-until-ready gate, and Retry affordance using native platform SDKs.

### Download Lifecycle & State Machine (`MumboOriginalDownloadState`)

| State | Inline Preview | Quick Look Open (Click / Tap / Spacebar) | Visual Badge (`MumboOriginalDownloadBadge`) |
| --- | --- | :---: | --- |
| `.idle` (not yet queued or LRU-evicted) | `.thumb` shown immediately at true aspect ratio; eager `.original` download auto-enqueues on message receipt / timeline load (newest-first, **not** deferred to hover/click) | **Blocked** (tap/click or Spacebar re-enqueues `.original` download; never disabled permanently) | **Hidden** (no perpetual spinner on LRU eviction) |
| `.downloading` | `.thumb` remains crisp and unobstructed (zero full-photo dark veil) | **Blocked / disabled** | Dark-frosted downloading pill |
| `.ready(URL)` | Upgraded to Retina-decoded `.original` from local disk; `MumboQuickLookFrameStore` image refreshed | **Allowed — instant zero-wait open** from local disk with matched source-frame zoom transition (already-cached siblings included immediately without blocking on unready siblings) | **Hidden** (fade `easeOut(0.16s)` / Reduce Motion fade) |
| `.failed(String)` | `.thumb` preserved; passive re-renders do **not** infinitely auto-retry | **Blocked** (tapping card or Retry pill re-attempts `.original` download at front of queue) | Red-tinted frosted Retry pill |

### Concurrency, Security & Cancellation Invariants

1. **Deduplication & bounded queue:** `AttachmentPrefetchCache.enqueueEagerOriginalDownloads(...)` deduplicates per `attachmentID`, caps concurrent background downloads at `defaultMaxConcurrentEagerDownloads = 4`, preserves `0700` temp-directory / `0600` file permissions, enforces bounded memory (`64 MB / 128 items`) & disk (`128 MB / 128 items`) LRU eviction, and emits zero-secret sanitized failure messages (`"Request timed out"`, `"Network connection lost"`, `"Unable to reach server"`, `"Download failed"`).
2. **Unhover non-cancellation:** Moving the pointer off an image card (`cancelPrefetch(attachmentID:)`) **never** cancels an eager `.original` download.
3. **Deterministic session teardown:** Switching channels (`clearForChannelSwitch()`), switching servers/identities (`clearForServerSwitch()`), disconnecting, or quitting (`clearAll()`) advances `epoch`, cancels all active and queued eager downloads, removes temp files, and emits `.idle` resets so late async responses never recreate files.
4. **Responsive multi-image browsing:** While `.original` downloads run in the background, Photo Stack cycling (horizontal drag `>= 48pt`, hover chevrons, Left/Right arrows) and Stack ↔ Grid toggle remain 100% interactive. Background stack cards still cycle forward on click/tap. Each grid tile independently tracks its own `.original` readiness state.
5. **VoiceOver accessibility:**
   - Downloading: appends `"Downloading full-resolution image"` to label and hint; hides `"Open in Quick Look"` custom action.
   - Failed: appends `"Full-resolution download failed"` to label, sets hint `"Activate to retry downloading full-resolution image"`, and exposes `"Retry download"` custom action.
   - Ready: standard label + `"Click or press Space to open in Quick Look"` (macOS) / `"Double-tap to open in Quick Look"` (iOS).

### Badge Visual Tokens (Light & Dark Consistent Over Any Photo)

| Token | Downloading Pill | Failed / Retry Pill |
| --- | --- | --- |
| Shape | `Capsule()` | `Capsule()` |
| Backdrop fill | `.ultraThinMaterial` + `#000000 @ 0.46` | `.ultraThinMaterial` + `systemRed @ 0.72` |
| Inner border | `0.75 pt` `#FFFFFF @ 0.24` | `0.75 pt` `#FFFFFF @ 0.30` |
| Drop shadow | `#000000 @ 0.24`, radius `4 pt`, y `1 pt` | `#000000 @ 0.28`, radius `4 pt`, y `1 pt` |
| Foreground | `#FFFFFF` mini spinner + `"Downloading…"` (`caption2.weight(.semibold)`, 1 line) | `#FFFFFF` `arrow.clockwise` (`10 pt` bold) + `"Retry"` (`caption2.weight(.semibold)`, 1 line) |
| Padding (single / stack top) | `8 pt` horizontal, `4 pt` vertical, `5 pt` spacing | `9 pt` horizontal, `4 pt` vertical, `4 pt` spacing |
| Padding (2-col grid tile) | `7 pt` horizontal, `3.5 pt` vertical, `4 pt` spacing | `7 pt` horizontal, `3.5 pt` vertical, `4 pt` spacing |
| Placement & inset | `.bottomTrailing`, `8 pt` (single / stack top) or `6 pt` (grid tile) | `.bottomTrailing`, `8 pt` (single / stack top) or `6 pt` (grid tile) |

---

## 7. Cross-Platform Replication Checklist (Wave 17C)

- [ ] **Web (`#508`):** Grouped CSS border-radius (`18px` / `5px`) + SVG/CSS Bézier tails, centered time headers, hover/swipe timestamps, `prefers-reduced-motion` fallbacks, 3-dot CSS wave capsule, floating jump button, and fanned Photo Stack with Stack/Grid toggle & keyboard cycling.
- [ ] **Windows (`#509`, WinUI 3):** Custom `Path` bubble geometry with RTL mirroring, Acrylic/Mica translucent incoming/typing surfaces, spring animations via `Composition` / `ImplicitAnimations`, Reduce Motion check (`UISettings.AnimationsEnabled`), fanned Photo Stack with `1 / N` badge & Spacebar viewer handoff.
- [ ] **Linux (`#510`, GTK4/libadwaita):** Custom Cairo/GSK bubble path with `18px`/`5px` radii & curved tails, `gtk-enable-animations` fallback, 3-dot typing indicator, drag/button Photo Stack deck with `1 / N` badge & Grid toggle.
- [ ] **Android (`#511`, Jetpack Compose):** Custom `Shape` bubble path with tail & RTL mirroring, spring `animateOffsetAsState` / `animateFloatAsState` honoring system animator scale, horizontal swipe timestamp reveal, haptic tick on Photo Stack card flip, and native zoom viewer handoff.
