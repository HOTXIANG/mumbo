# Apple-Native Parity Tokens, Metrics & Cross-Platform Capability Matrix

> **Governance mandate:** [`docs/UI_DESIGN_RULES.md`](../../UI_DESIGN_RULES.md) (*Apple-Native Capability Replication Mandate*)
> **SDK boundary:** [`docs/adr/0002-native-client-sdks.md`](../../adr/0002-native-client-sdks.md) (native UI SDKs + official LiveKit SDKs only; no Electron, Flutter, React Native, or WebView shells)
> **Related archived visual baselines:**
> - [`docs/ui-reference/imessage-chat-v2/README.md`](../imessage-chat-v2/README.md) (chat v2 Light/Dark screenshots & read-receipt contracts)
> - [`docs/ui-reference/neomumble-chrome-v3/README.md`](../neomumble-chrome-v3/README.md) (chrome v3 Light/Dark screenshots, `#533` scroll-edge policy, & channel move UX)
> - [`docs/ui-reference/read-receipts-who-read/README.md`](../read-receipts-who-read/README.md) (who-read watermark stacks & Reader Inspector)
> - [`docs/ui-reference/mentions-and-direct-messages/README.md`](../mentions-and-direct-messages/README.md) (`@user`/`@all` mentions & dedicated 1:1 DM inbox)
>
> - [`docs/ui-reference/hdr-and-live-photos/README.md`](../hdr-and-live-photos/README.md) (Apple `#625` HDR / Live Photo / expired-media Light/Dark screenshots & contrast ratios)
> - [`docs/ui-reference/liquid-glass-materials/README.md`](../liquid-glass-materials/README.md) (recalibrated active-window Liquid Glass tokens, 8-dimension delta table, & scroll-performance red line)
> - [`docs/ui-reference/focused-apple-visual-audit/README.md`](../focused-apple-visual-audit/README.md) (canonical 9-screen active-vs-inactive cross-platform PASS/FAIL audit matrix)
>
> **Status & screenshot note:**
> - Verified tokens below were checked directly against `clients/apple/Sources/MumboUI/` and `clients/apple/Sources/MumboCore/` on `origin/main` (`af0787d4`, including `#549` / `3b584a7`, `#610` / PR `#612` / `e8f9d29`, `#712` / `e93749b`, and `#746` / `#787` / PR `#942` real-`MumboApp` focused macOS 27.3.1 recaptures).
> - Light/Dark macOS screenshots for the **`#612` polish delta** are archived under [`screenshots/`](screenshots/) with exact filenames preserved (`macos-612-{welcome,chat,quicklook}-{light,dark}.png`, see Section 0 below).
> - Issues **`#591`–`#594`** remain **open** non-Apple target parity requirements (Live Photo inline hover/long-press playback & SDR fallback when HDR is unsupported); the Apple benchmark (`#590` / PR `#625`) is archived in [`docs/ui-reference/hdr-and-live-photos/README.md`](../hdr-and-live-photos/README.md).

---

## 0. Archived `#612` macOS Polish Screenshots (Light & Dark Synthetic Captures)

Captured directly from the real `MumboApp` executable's production scenes via a staged `.app` bundle (`MumboUIReferenceCapture.app`, `host_macos=27.3.1`, `linked_sdk=27.3`, `sdk_build=26C57`, `macOS Version 27.3.1 (Build 26C91)`, arm64) in verified focused active key-window state (`NSApp.isActive == true && window.isKeyWindow == true`) via macOS WindowServer (`/usr/sbin/screencapture -x -o -l <windowNumber>`, zero `cacheDisplay` / `ImageRenderer` fallback, `--backdrop gradient`) with **100% synthetic data** (`MockVoiceTransport` + in-memory `MumboSessionStore`, RFC 2606 domains only; zero real credentials, private hostnames, tokens, local paths, or PII).

| View / State (`#612` Delta) | Light Mode | Dark Mode | Real `MumboApp` Scene / PNG (`px`, 2×) |
| --- | :---: | :---: | :---: |
| **Welcome / Disconnected split hub** (`welcome`): sidebar-first navigation (`Servers`, `Saved`, `Setup` with `7×7 pt` indigo dot), Favourites cards (`Demo Server`, `Acoustic Lab`, `http://demo.example.org:8080`, `http://lab.example.org:8080`), compact footer (`Not signed in` + Settings gear), active red/yellow/green traffic lights, Liquid Glass sidebar toggle & refresh/`+` toolbar pill | ![Welcome Split Hub Light](screenshots/macos-612-welcome-light.png) | ![Welcome Split Hub Dark](screenshots/macos-612-welcome-dark.png) | `WindowGroup(Mumbo)/WelcomeView` (`2200 × 1640` px) |
| **Connected channel chat** (`connected-chat`): `#Studio A` active, `Maya` DM unread red `1` badge, `#Lobby (E2EE)` unread red `3` badge, `Bob` 3-image Photo Stack (`1 / 3` + Grid toggle) stacked above caption text, reactions, quoted reply, deleted tombstone, `18 pt` composer capsule with `+` button, unclipped trailing scrollbar, and concentric `Deafen \| Mute \| Leave` Liquid Glass toolbar pill | ![Connected Chat Light](screenshots/macos-612-chat-light.png) | ![Connected Chat Dark](screenshots/macos-612-chat-dark.png) | `WindowGroup(Mumbo)/ConnectedSplitView/MessagesView` (`2200 × 1640` px) |
| **Quick Look 100%-scale preview panel** (`quicklook`): real `QLPreviewPanel` presented from `WindowGroup("Mumbo")`, rendering synthetic `960×600` RGBA PNG (`orig-att-ref-quicklook-1-b19f756680d83f1b.png`) with `Share` icon and `Open with Preview` pill (readiness gate passed via `#935` / PR `#937` — zero loading spinner) | ![Quick Look Preview Light](screenshots/macos-612-quicklook-light.png) | ![Quick Look Preview Dark](screenshots/macos-612-quicklook-dark.png) | `QLPreviewPanel(MacQuickLookPanelController)` (`1940 × 1286` px) |

### Capture Provenance & Parity Check (`#787`)

- **Reproducible commands:**
  - `scripts/capture-macos-ui-reference.sh --scenario welcome --scheme both --backdrop gradient --out-dir /tmp/mumbo-real-captures`
  - `scripts/capture-macos-ui-reference.sh --scenario connected-chat --scheme both --backdrop gradient --out-dir /tmp/mumbo-real-captures`
  - `scripts/capture-macos-ui-reference.sh --scenario quicklook --scheme both --backdrop gradient --out-dir /tmp/mumbo-ql-final` (post-`#937` readiness gate)
- **Window & assertion log (`host_macos=27.3.1`, `linked_sdk=27.3`, `sdk_build=26C57`, `method="screencapture -x -o -l"`):**
  - `welcome`: light `windowNumber=30997`, `appIsActive=true`, `windowIsKey=true`, `267180` B; dark `windowNumber=31012`, `appIsActive=true`, `windowIsKey=true`, `268974` B.
  - `connected-chat`: light `windowNumber=31056`, `appIsActive=true`, `windowIsKey=true`, `888900` B; dark `windowNumber=31072`, `appIsActive=true`, `windowIsKey=true`, `854243` B.
  - `quicklook`: light `windowNumber=31999`, `appIsActive=true`, `windowIsKey=true`, `1282241` B (`readinessAttempts=3`, `readinessElapsedSeconds=1.65`, `flatAchromaticCornerCount=0`, `uniqueQuantizedColors=24`); dark `windowNumber=32016`, `appIsActive=true`, `windowIsKey=true`, `1267524` B (`readinessAttempts=9`, `readinessElapsedSeconds=8.53`, `flatAchromaticCornerCount=0`, `uniqueQuantizedColors=40`).
- **Layout & control-placement parity check:** Visually inspected Light & Dark PNGs. `welcome` and `connected-chat` render active full-color red/yellow/green traffic lights, unclipped Liquid Glass toolbar pills (`Deafen | Mute | Leave` with icon-only red hangup), consistent sidebar proportions, focused accent selections, and clean `18 pt` composer/bubbles. `quicklook` renders full synthetic artwork with `Share` and `Open with Preview` controls, zero loading spinner, and zero dark border artifacts.
- **Synthetic fixture attestation:** 100% synthetic entities (`Alex`, `Maya`, `Sam`, `Pat`, `Bob`), channels (`Mumbo HQ`, `Studio A`, `Lobby (E2EE)`), bookmarks (`Demo Server`, `Acoustic Lab`, `http://demo.example.org:8080`, `http://lab.example.org:8080`), messages, and procedural CoreGraphics PNG artwork. Zero real hosts, credentials, tokens, stream keys, local paths, or PII.
- **Active-window visual-fidelity note (`#746` / `#749`):** Measured directly against the `#942` focused active key-window PNGs (`af0787d4`), active macOS 27.3.1 traffic lights restore full saturation (`max_chroma = 182` Light / `245` Dark vs. `2.0` / `0.0` in unfocused `cb564e26`), active `#Studio A` sidebar selection reads `#aed3f4` (`sat 28.7%`, Light) / `#246ba1` (`sat 77.6%`, Dark) with `#c4f3ff` / `#48a0e5` specular rims, and floating Tier 1 capsules (`Deafen | Mute | Leave` pill, composer, Welcome Favourites cards) render `#ffffff` (Light) / `~+45..+50` RGB-lift (Dark) `0.75 pt` top specular highlights with Light-only neutral drop shadows (`Dark` neutral surfaces stay shadow-free while outgoing blue bubbles keep `blue @ 0.22` subtle lift). On `live-stage-active-stats-{light,dark}.png`, the bottom composer visibly refracts scrolled message text underneath (`p95–p5` span `120.0` Light / `65.0` Dark RGB levels), so non-Apple Tier 1 composers must maintain a legible tint floor (`--glass-bg >= 0.76` L / `>= 0.72` D) with strong blur. Full 8-dimension delta table: [`../liquid-glass-materials/README.md`](../liquid-glass-materials/README.md#12-unfocused-legacy-vs-focused-746--942-recalibration-delta-measured-pixels).

---

## 1. Verified Canonical Design Tokens & Metrics (`#549` / `#610`–`#612`)

### 1.1 Liquid Glass Soft Scroll-Edge Blur/Fade (`#549`, `3b584a7`)

Source: `clients/apple/Sources/MumboUI/PlatformTypes.swift`

| Token / API | Value / Behavior |
| --- | --- |
| `MumboScrollEdgeStyle` | `.soft`, `.hard`, `.automatic`, `.hidden` |
| `MumboScrollEdgeEffectModifier` | `edges: Edge.Set = [.top, .bottom]`, `style: MumboScrollEdgeStyle = .soft`, `hasContent: Bool = true` |
| `View.mumboScrollEdgeEffect(edges:style:hasContent:)` | `isHidden = (style == .hidden \|\| !hasContent)` — gates blur off when empty states render |
| `ChannelTopScrollEdgeModifier` | Source-compatible wrapper delegating to `MumboScrollEdgeEffectModifier` on `.top` |
| Scope | Applied across scrollable vertical `ScrollView`/`List` containers (chat timeline, channel sidebar, sheets/dialogs) and horizontal strips (`[.leading, .trailing]`). `Form` containers are excluded (system-managed grouped inset chrome). |
| OS fallback | Swift `>= 6.2` on macOS 26+/iOS 26+ uses native `.scrollEdgeEffectStyle(_:for:).scrollEdgeEffectHidden(_:for:)`. Earlier Apple SDKs/OSes return unmodified content. Non-Apple clients **must** render an equivalent soft edge blur/fade mask natively (see Section 2). |

### 1.2 Concentric 3-Button Toolbar Pill (`MumboRootView.swift`)

Source: `clients/apple/Sources/MumboUI/MumboRootView.swift` (`MumboMacToolbarLayout`)

| Token | Verified Value | Notes |
| --- | :---: | --- |
| `pillHeight` | **`36 pt`** | Outer concentric capsule height |
| `pillRadius` | **`18 pt`** | `pillHeight / 2` |
| `buttonSlotWidth` | **`36 pt`** | `pillRadius * 2` |
| `buttonCenterSpacing` | **`36 pt`** | `pillRadius * 2` |
| Primary item order | **`Deafen \| Mute \| Leave`** | `Leave` visible only when `isVoiceActive == true` |
| Hangup glyph | **`phone.down.fill`** (`.red`, icon-only) | `17 pt` `.semibold` on macOS, iOS and iPadOS; zero filled red capsule background |

### 1.3 Sidebar Pull-to-Reveal Search & Scrollbar Suppression (`MumboRootView.swift`, `ChannelTreeView.swift`)

Sources: `clients/apple/Sources/MumboUI/MumboRootView.swift` (`SidebarSearchState`, `SidebarSearchPullCooldown`), `clients/apple/Sources/MumboUI/ChannelTreeView.swift` (`ChannelPullOffsetObserverModifier`, `ChannelSidebarScrollPullOverlay`, `MacChannelScrollBarSuppressor`)

| Token / Rule | Verified Value | Notes |
| --- | :---: | --- |
| `SidebarSearchState.pullRevealThreshold` | **`28.0 pt`** | Top overscroll pull to reveal `Capsule()` search bar |
| `SidebarSearchState.pullDismissThreshold` | **`18.0 pt`** | Pull-up threshold to dismiss when `query.isEmpty` |
| `SidebarSearchPullCooldown` transition cooldown | **`0.28 s`** | `now - lastTransitionUptime >= 0.28` prevents open/close oscillation |
| Reveal/dismiss animation | `spring(response: 0.28, dampingFraction: 0.86)` | Honors Reduce Motion |
| Desktop wheel/trackpad reveal accumulator | **`>= +24 pt`** (when `isAtTop()`) | Triggers `pullRevealThreshold`; non-precise wheel `scrollingDeltaY` scaled `× 12` |
| Desktop wheel/trackpad dismiss accumulator | **`<= -18 pt`** | Triggers `-pullDismissThreshold` |
| Desktop wheel accumulator idle reset | **`0.18 s`** | Cleared on direction reversal, gesture end/cancel, or idle timeout |
| Scrollbar suppression | `MacChannelScrollBarSuppressor` + `.scrollIndicators(.hidden)` + `.scrollBounceBehavior(.always, axes: .vertical)` | Prevents legacy scrollbars from flashing or compressing channel rows during animation |

### 1.4 Chat Layout, Expandable Composer, Sender Header & Auto-Fold (`MessagesView.swift`)

Source: `clients/apple/Sources/MumboUI/MessagesView.swift` (`MumboChatStyle`, `MumboChatHeaderMetrics`, `MumboComposerLayout`, `composerArea`, `scrollToBottomButton`, `scheduleAutoFoldIfNeeded`)

| Token | Verified Value | Supersedes Earlier Draft? |
| --- | :---: | --- |
| `MumboChatStyle.bubbleCornerRadius` | **`18 pt`** | Matches v2 |
| `MumboChatStyle.composerFieldCornerRadius` | **`18 pt`** | **Yes** — supersedes v2 draft `20 pt` |
| `MumboChatStyle.composerOuterCornerRadius` | **`24 pt`** | Matches v2 |
| `MumboChatStyle.composerButtonSize` | **`36 pt`** | Updated by `#612` (collapsed outer height) |
| `MumboChatStyle.composerPlusButtonSize` | **`36 pt`** | **Yes** — supersedes v2 draft `34 pt` (full `36×36 pt` hit target) |
| `MumboChatStyle.composerEmbeddedSendButtonSize` | **`28 pt`** | Matches v2 (`arrow.up`, `13 pt` `.bold`, white) |
| `MumboChatStyle.composerSendButtonInset` | **`4 pt`** | Concentric equal inset (`4 + 28 + 4 = 36 pt`) |
| `MumboChatStyle.pendingAttachmentCornerRadius` | **`12 pt`** | Inside expandable composer above hairline divider |
| `MumboChatStyle.pendingImageMaxWidth` / `pendingImageMaxHeight` | **`84 pt` / `58 pt`** | Mirrors `MumboImageAspectSizer` |
| `MumboChatStyle.headerVerticalPadding` | **`5 pt`** | Updated by `#612` |
| `MumboChatStyle.bottomLockThreshold` | **`24.0 pt`** | Locks timeline to bottom & triggers auto-fold timer |
| `MumboChatStyle.scrollToBottomRevealThreshold` | **`120.0 pt`** | Floating scroll-to-bottom reveal threshold |
| `MumboChatStyle.autoFoldMessageWindow` | **`50`** | Active message window size before auto-folding |
| `MumboChatStyle.autoFoldIdleDelaySeconds` | **`15.0 s`** | Idle dwell delay before folding older history |
| `IMessageBubbleMetrics.scrollToBottomButtonSize` | **`36 pt`** | Centered floating circular glass button (`IMessageBubbleShape.swift:34`) |
| `MumboChatHeaderMetrics.defaultAvatarInset` | **`3.0 pt`** | `@ScaledMetric(relativeTo: .callout)` |
| `MumboChatHeaderMetrics.defaultCapsuleHeight` | **`30.0 pt`** | **Yes** — supersedes v3 draft `24.0 pt` (`@ScaledMetric(relativeTo: .callout)`) |
| `MumboChatHeaderMetrics.defaultTrailingPadding` | **`12.0 pt`** | **Yes** — supersedes v3 draft `10.0 pt` |

Concentric sender pill invariant: `H = max(contentHeight, 2 * p + 12)`, `R = H / 2`, `D = H - 2 * p`, `r = R - p`, avatar center `(R, R)`.

**Expandable Liquid Glass Composer Capsule (`#612` Contract #2, `MessagesView.swift:2243-2360, 2855-2859`):**
- Pending attachment thumbnails render **inside** the expandable `18 pt` continuous glass composer capsule inside a horizontal `ScrollView` with `.mumboScrollEdgeEffect(edges: [.leading, .trailing], style: .soft, hasContent: !attachmentQueue.items.isEmpty)`, separated from the text input row by a horizontal `Divider().padding(.horizontal, 12)`.
- Outer collapsed minimum height is `36 pt`; the standalone left `+` button keeps a full `36 × 36 pt` circular hit target (`ChatCircularGlassButtonModifier()`).
- The embedded circular `28 × 28 pt` send button (`arrow.up`, `13 pt` `.bold`, white) sits at an exact concentric `4 pt` inset on top, bottom, and trailing edges (`4 + 28 + 4 = 36 pt`), hidden whenever `!canSubmit` (`MumboComposerLayout.showsEmbeddedSendButton(canSubmit:)`) with `.spring(response: 0.24, dampingFraction: 0.80)` (or opacity fade under Reduce Motion).
- Attachment strip expand/collapse animates with `.spring(response: 0.28, dampingFraction: 0.84)` (or `.easeOut(duration: 0.14)` under Reduce Motion).
- Clean placeholder copy **without** newline hints (`MessagesView.swift:2855-2859`): `"Message #<channel.name>"` (channel), `"Message <pm.displayName>"` (DM), `"Join channel to send messages…"` (not joined).

**Bottom-Centered Floating Scroll-to-Bottom Button (`#612` Contract #3, `MessagesView.swift:501-528, 1038-1056, 1643-1667`):**
- Positioned via `.overlay(alignment: .bottom)` with `.padding(.bottom, 12)` — **horizontally centered** above the composer (explicitly **NOT** bottom-right).
- Renders a `36 × 36 pt` circular glass button (`ChatCircularGlassButtonModifier()`) containing `arrow.down` (`14 pt`, `.semibold`).
- Appears whenever `!visibleMessages.isEmpty && !isLatestMessageVisible`, where `latestVisible = visibleMessages.isEmpty || (distanceFromBottom < 32 + 120.0)` (`latestHeight = 32 pt`, `scrollToBottomRevealThreshold = 120.0 pt`, `bottomLockThreshold = 24.0 pt`).
- Hides **immediately** upon tapping (clearing `hasUnseenBelow = false`, `unseenCount = 0`, setting `isLockedToBottom = true`, `isScrolledUpFarEnough = false`, `isLatestMessageVisible = true`, scrolling to `bottomAnchorID`, reporting read cursor, and scheduling auto-fold) or when scrolling back inside the bottom margin.
- Unread badge overlay (`.topTrailing`, `.offset(x: 5, y: -5)`): `10 pt` bold monospaced/tabular white digits, `minWidth/minHeight = 18 pt`, horizontal padding `0 pt` (`< 10`) / `5 pt` (`>= 10`), capped at `99+`. Apple uses SwiftUI semantic `Color.red`; cross-platform hex tokens use **`#D70015`** Light (`5.38:1` vs `#FFFFFF`) and contrast-verified red Dark (`#C62828` Android / `#D70015` Windows & Web; `>= 4.5:1` vs `#FFFFFF`).

**Timeline Height Stability & Delayed Auto-Fold (`#612` Contract #6, `AttachmentPrefetchCache.swift:1824-1878`, `IMessagePhotoStackView.swift:1250-1272`, `MessagesView.swift:475-499, 775-815`):**
- `MumboAttachmentDimensionCache` (bounded LRU, `defaultMaxEntries = 512`, kept on iOS memory warnings, cleared on session change) preserves known/measured attachment pixel dimensions across off-screen scrolling so upward scrolling never teleports or jitters the scrollbar thumb. Precedence order: `attachmentsByID` metadata → `prefetchCache.cachedOriginalPixelSize` → `MumboAttachmentDimensionCache.shared.size` → decoded image `pixelSize`.
- On macOS, `MessagesView` preserves a bounded non-lazy `VStack` (`MessagesView.swift:796`) for a fixed-length, unclipped trailing scrollbar (iOS/iPadOS uses `LazyVStack` for ProMotion 120 Hz recycling).
- After settling at the bottom (`isLockedToBottom == true && !isQuickLookOpen`) with expanded history (`visibleWindowLimit > 50 && filteredMessages.count > 50`), waits `15.0 s` (`autoFoldIdleDelaySeconds`) before folding `visibleWindowLimit` back to `50` (`autoFoldMessageWindow`). Canceled immediately when scrolling up or switching channels/DMs.

### 1.5 Bubble Shape & Single-Image Tail (`IMessageBubbleShape.swift`, `IMessagePhotoStackView.swift`, `MessagesView.swift`)

Sources: `clients/apple/Sources/MumboUI/IMessageBubbleShape.swift`, `clients/apple/Sources/MumboUI/IMessagePhotoStackView.swift`, `clients/apple/Sources/MumboUI/MessagesView.swift`

| Token / Rule | Verified Value | Notes |
| --- | :---: | --- |
| `IMessageBubbleMetrics.outerCornerRadius` | **`18 pt`** | Uniform across `.single`, `.first`, `.middle`, `.last` (`IMessageCornerRadii.resolve` returns `uniform`) |
| Tailless shape path | `Path(roundedRect:cornerRadius:style:.continuous)` | Native continuous superellipse (squircle) |
| `continuousCornerMaxReach` | **`1.5286649466`** | Smoothly blended `1.0 → 1.5286649466` when straight-edge space tightens (with tail) |
| `tailWidth` / `tailHeight` | **`7 pt` / `11 pt`** | Mirrors automatically in RTL |
| **Image-above-text stacking** (`#612` Contract #1) | `showsTextTail = position.showsTail`; `showsImageTail = message.body.isEmpty && position.showsTail` | When a message has both `attachmentIDs` and non-empty `body`, `IMessagePhotoStackView` renders **above** `RestrictedMessageBodyView` (`MessagesView.swift:1691-1692, 1783-1875`) |
| **Single-image uncropped aspect ratio** | `defaultMaxWidth = 280 pt`, `defaultMaxHeight = 240 pt` | `MumboImageAspectSizer` (`ImageAttachmentSupport.swift:759-760`); never crops aspect ratio |
| `IMessagePhotoStackMetrics.singleImageCornerRadius` | **`16 pt`** | Frameless single-image continuous corner radius (stack cards use `18 pt`) |
| `IMessagePhotoStackMetrics.singleImageInnerStrokeWidth` | **`0.75 pt`** | Opacity `0.08` Light / `0.14` Dark |
| `MumboImageCornerColorSampler` | **`min(16, width) × min(16, height)`** | Crops bottom-corner patch (respecting RTL side), splits into top/bottom halves for vertical tail gradient fill; bounded LRU (`defaultMaxEntries = 256`); fallback `[secondary.opacity(0.28), secondary.opacity(0.38)]` |

### 1.6 Photo Stack & Context Menu (`IMessagePhotoStackView.swift`)

Source: `clients/apple/Sources/MumboUI/IMessagePhotoStackView.swift` (`IMessagePhotoStackMetrics`, `IMessagePhotoStackGestureLock`)

| Token / Capability | Verified Value | Notes |
| --- | :---: | --- |
| Drag gesture lock | `minimumDistance = 6 pt`, `\|dx\| >= \|dy\| * 0.9` | Locks `.horizontal` (cycle) vs. `.vertical` (yield to scroll) |
| `swipeCommitThreshold` | **`48 pt`** | Horizontal drag threshold to flip top card |
| Stack/grid metrics | `stackCornerRadius = 18 pt`, `gridCornerRadius = 12 pt`, `gridSpacing = 6 pt`, `stackCardMaxWidth = 248 pt`, `stackCardMaxHeight = 212 pt` | Layer scales `[1.0, 0.96, 0.92, 0.88]` |
| Hover chevrons & badge | `chevron.left` / `chevron.right`, `1 / N` capsule | Hover triggers prefetch & shows chevrons |
| Keyboard cycling | `.onKeyPress(.leftArrow)`, `.onKeyPress(.rightArrow)`, `.onKeyPress(.space)` | Space opens Quick Look (respecting eager-cache gate) |
| Desktop wheel/trackpad cycling | *Target parity requirement* | Not separately wired inside `IMessagePhotoStackView.swift` on `e872654`; non-Apple desktop/web implementations should support horizontal wheel/trackpad flipping alongside drag, chevrons, and arrows |
| Context menu entries | `Copy Image`, `Open in Quick Look`, `Show as Grid` / `Show as Stack` | Identical order across single image, stack, and grid tiles |

### 1.7 Spacebar Quick Look, 100%-Scale Sizing & Origin-Matched Zoom (`#612` Contract #7)

Sources: `clients/apple/Sources/MumboUI/NativeQuickLookPresenter.swift` (`MacQuickLookPanelController`, `MumboQuickLookStateMachine`), `clients/apple/Sources/MumboUI/IMessagePhotoStackView.swift:584, 625, 1135`

| Token / Rule | Verified Value | Notes |
| --- | :---: | --- |
| `minPanelContentSize` | **`360 × 280`** logical units | Lower clamp for tiny images |
| `maxPanelScreenFraction` | **`0.78`** | Upper clamp (`floor(visibleScreen * 0.78)` per axis) |
| `defaultTransitionMaxLogicalSize` | **`960 × 720`** | Transition preview clamp |
| `maxTransitionPixelDimension` | **`2048`** px | Prevents excessive transition bitmap allocation |
| Proportional 100%-scale fit | `fitScale = min(1.0, min(maxW / logicalW, maxH / logicalH))` | `logical = pixel / backingScale`; `target = ceil(logical * fitScale)` clamped to `minPanelContentSize..max`; unknown pixel size falls back to `min(640, maxW) × min(480, maxH)` |
| Origin-matched zoom rect | `sourceFrameOnScreenFor` & `transitionImageFor` (`NativeQuickLookPresenter.swift:1617-1675`) | Uses `entry.rect` directly when `entry.fillsBounds`, otherwise aspect-fitted `fittedScreenRect` inside container frame so open/close zooms smoothly from/back to the clicked thumbnail with zero blank flash or misalignment |
| Zero-flicker close | `orderOutPanel()` (`orderOut(nil)`, line `1495`) before teardown | Panel ordered out / animated back while `frameStore` and delegates stay live (line `1522`), preventing white/black flash |
| Keyboard & context menu | `Space` open/close toggle (never hijacks focused text input), `Esc` close, `←`/`→` sibling navigation; right-click/long-press **`Copy Image`** (`doc.on.doc`, copies original cached bytes / `TIFF` fallback) | Guarded by monotonic `requestGeneration` |

### 1.8 Timestamp Swipe vs. Full-Bubble Text Selection (`MessagesView.swift`, `ImageAttachmentSupport.swift`)

Sources: `clients/apple/Sources/MumboUI/MessagesView.swift` (`ChatTimelineInteractionStore`, `TrackpadHorizontalSwipeOverlay`), `clients/apple/Sources/MumboUI/ImageAttachmentSupport.swift` (`MacSelectableLinkTextView`)

| Component / Rule | Verified Behavior |
| --- | --- |
| `ChatTimelineInteractionStore` | Non-publishing `ObservableObject` avoiding per-pixel SwiftUI re-renders during drag |
| Start-point latch | `activeDragSwipeAllowed: Bool?` latched once per drag gesture |
| `canStartTimelineSwipe()` | `!isDraggingPhotoStack && hoveredPhotoStackIDs.isEmpty && hoveredBubbleIDs.isEmpty` |
| Desktop trackpad swipe | `TrackpadHorizontalSwipeOverlay` (`NSEvent.addLocalMonitorForEvents(matching: .scrollWheel)`) drives `isTrackpadSwipeActive` |
| Max reveal offset | `IMessageBubbleMetrics.swipeTimestampRevealMax = 56 pt` |
| Selectable link text | `MacSelectableLinkTextView` enables full-bubble text selection & clickable links without accidentally triggering timeline swipe |

### 1.9 Unread Badges, Instant Selection, Sender Inspector & Self Accent

Sources: `clients/apple/Sources/MumboUI/ChannelTreeView.swift`, `clients/apple/Sources/MumboUI/PlatformTypes.swift`, `clients/apple/Sources/MumboUI/UserProfileSupport.swift`, `clients/apple/Sources/MumboUI/MessagesView.swift`

| Token / Rule | Verified Value & Source |
| --- | --- |
| Unread count badge | `Color.red` `Capsule()`, `10 pt` bold monospaced digits, white text, `minWidth/minHeight = 18 pt`, horizontal padding `0 pt` for `< 10` / `5 pt` for `>= 10`, capped at `99+` (`ChannelTreeView.swift:964-972`) |
| Single-tap select / double-click join | `0 ms` immediate `onSelect()` on tap; double-click join interval clamped `[0.25 s, 0.60 s]` on macOS (`NSEvent.doubleClickInterval`), `0.35 s` elsewhere (`ChannelTreeView.swift:1023-1031`) |
| Clickable sender pill → inspector | `resolvedParticipant(for:)` (`MessagesView.swift:1281`) opens `UserProfileInspectorPopover` anchored to the header pill |
| `Color.mumboSelfAccent(for:)` | **Dark:** `Color.cyan`; **Light:** `Color(red: 0.0, green: 0.44, blue: 0.72)` (`#0070B8`). Defined at `PlatformTypes.swift:54`; used in `ChannelTreeView.swift:1260` and `UserProfileSupport.swift:675`. |

### 1.10 Live Photo Inline Playback & HDR Fallback (Apple `#625` / Target Parity: `#591`–`#594`)

> **Status:** Apple benchmark (`#590` / PR `#625`) is archived in [`docs/ui-reference/hdr-and-live-photos/README.md`](../hdr-and-live-photos/README.md). Cross-platform replication remains open (`#591` Windows, `#592`–`#593` Linux/Web, `#594` Android).

- **Inline playback trigger:** Hover (desktop/web) or long-press (touch) plays Live Photo companion video inline with subtle badge indicator and audio/motion respect for reduced-motion preferences.
- **HDR fallback:** Render HDR gain-map / wide-gamut imagery where display & decoder support it; gracefully fall back to SDR tone-mapped rendering when HDR is unsupported without broken highlights or missing images.
- **Expired media UX:** Render a clear expired-media placeholder when retention removes the underlying asset.

### 1.11 Sidebar-First Welcome / Disconnected Hub & Native Settings (`#612` Contract #4)

Sources: `clients/apple/Sources/MumboUI/WelcomeView.swift:4-30, 89-120, 186-363, 389-440`, `clients/apple/Sources/MumboUI/MumboRootView.swift:736-770`, `clients/apple/Sources/MumboApp/MumboApp.swift:144-154`

| Token / Rule | Verified Value | Notes |
| --- | :---: | --- |
| Oversized hero logo & window title | **Removed** (`.navigationTitle("")`) | Eliminates wasted vertical chrome and redundant title text |
| Persistent split navigation | Single `macPersistentSplitView` (`NavigationSplitView`) in `MumboRootView.swift:739` | Shared across connected and disconnected states so logout never destroys/recreates `NSSplitViewController` or `NSToolbar` (zero layout collapse) |
| Sidebar column width | `min: 220, ideal: 260, max: 360` (`macPersistentSplitView`); standalone `WelcomeView`: `min: 210, ideal: 240, max: 290` | `.listStyle(.sidebar)` + `.mumboScrollEdgeEffect(edges: [.top, .bottom], style: .soft)` |
| Sidebar sections | `Servers` (`Favourites`, `Quick Connect`, `Recent`), `Saved` (bookmarks when non-empty), `Setup` (`Microphone & Audio`) | Uncompleted VAD onboarding shows a **`7 × 7 pt`** `.indigo` status dot |
| Sidebar footer | `padding: 12 h / 9 v` | Shows keychain-locked warning or signed-in identity (`person.crop.circle.fill` + name + type label), logout button (when signed in), and `gearshape` Preferences button |
| Detail layout | `maxWidth: 720`, `padding: 28 h / 24 v` | Centered inside `ScrollView` with `.mumboScrollEdgeEffect(edges: [.top, .bottom], style: .soft)` and `Color.secondarySystemBackground` |
| Dedicated Settings window/screen | `Settings { PreferencesView(...) }` (`MumboApp.swift:144`) | Opened via `@Environment(\.openSettings)` — native dedicated Settings window/screen (no broken modal wrapper) |

### 1.12 Multi-Stage Smooth Channel Switch Progress (`#612` Contract #5)

Sources: `clients/apple/Sources/MumboCore/ChannelSwitchTransition.swift:4-44`, `clients/apple/Sources/MumboCore/MumboSessionStore.swift:2885-3115`

| Stage | Progress | Phase / Status Label | Notes |
| --- | :---: | --- | --- |
| `begin(...)` | **`0.15`** | `.requestingToken` (`"Preparing…"`) | 0 ms optimistic UI feedback before first async suspension |
| Token received | **`0.28`** | `.requestingToken` | `MumboSessionStore.swift:2949` |
| Pre-media handoff | **`0.40`** | `.requestingToken` | After loopback teardown & disconnect checks (`line 2987`) |
| Enter media connect | **`0.50`** | `.connectingMedia` (`"Connecting…"`) | Before LiveKit room switch (`line 3014`) |
| Timed intermediate milestones | **`0.57 → 0.64 → 0.70 → 0.76 → 0.81 → 0.85 → 0.88 → 0.90 → 0.92 → 0.93`** | `.connectingMedia` | Stepped every **`110 ms`** (`110_000_000 ns`, `line 3022`) so progress advances smoothly instead of stalling flat at `55%` |
| Media connected | **`0.96`** | `.finalizing` (`"Finalizing…"`) | `line 3067` |
| `complete(...)` | **`1.0` → `.idle`** | Complete | Monotonic per `generation`; progress never regresses |

Phase `defaultProgress` fallback values (`ChannelSwitchTransition.swift:11-18`): `.requestingToken = 0.15`, `.connectingMedia = 0.55`, `.finalizing = 0.90`.

### 1.13 Glass Toast Banner (`ToastView.swift`)

Source: `clients/apple/Sources/MumboUI/ToastView.swift`

| Token | Verified Value | Notes |
| --- | :---: | --- |
| Shape / corner radius | `Capsule()` (`cornerRadius = 24`) | `ToastGlassCapsuleModifier`: `.glassEffect(.regular.interactive(), in: Capsule())` on OS 26+, `.regularMaterial` + `1 pt` `primary@0.08` border fallback |
| Max banner width | **`620 pt`** (macOS / iPad), `.infinity` (compact iPhone) | Outer padding `16 h / 8 top`; inner padding `16 h / 10 v`, icon `16 pt` `.semibold`, spacing `10 pt` |
| Shadow | Light: `black@0.14 r=14 y=4`; Dark: `black@0.30 r=14 y=4` | Fallback uses `black@0.14 r=12 y=4` |

### 1.14 iOS / iPadOS Adaptation (`#702`)

Sources: `clients/apple/Sources/MumboUI/MumboRootView.swift` (`MumboAdaptiveWorkspaceLayout`, `adaptiveSplitView`), `WelcomeView.swift`, `MessagesView.swift` (`MessageHoverTimestampPolicy`), `AttachmentPrefetchCache.swift` (`MumboPhotoStackPresentationCache`), `NativeQuickLookPresenter.swift`

| Surface | Regular width (iPad) | Compact width (iPhone, narrow iPad window) |
| --- | --- | --- |
| Workspace | One `NavigationSplitView` stays mounted across login and logout; sidebar `min: 240, ideal: 280, max: 400` | Single-column Welcome screen until connected, then the collapsed split view |
| `Deafen \| Mute \| Leave` pill (section 1.2 geometry) | On the detail column, next to the More menu | On the channel list, next to the More menu |
| Pill material | `.glassEffect(.regular.interactive(), in: Capsule())` on iOS 26+; `.regularMaterial` + `1 pt` `primary@0.08` border on iOS 17–25 | Same |
| Hover timestamp | Trackpad / mouse: `80 ms` dwell, `90%` bubble width | Swipe-to-reveal only (touch never hovers) |
| Row heights | Dimension cache plus the last Stack / Grid mode and active photo of each stack (LRU `128`) survive `LazyVStack` recycling | Same |
| Quick Look | `QLPreviewController` is presented directly, so its zoom starts from and returns to the thumbnail | Same |

---

## 2. Cross-Platform Apple-Native Capability Parity Matrix

Every row below is **mandatory** across all end-user clients under [`docs/UI_DESIGN_RULES.md`](../../UI_DESIGN_RULES.md). `"OS-only"` excuses are **disallowed**. Active-vs-inactive visual PASS/FAIL criteria for every screen are consolidated in [`docs/ui-reference/focused-apple-visual-audit/README.md`](../focused-apple-visual-audit/README.md).

> **Post-`#746` / `#942` reconciliation notes:** Prior unfocused captures masked (1) saturated active selection contrast vs. dimmed behind-sheet rows (`#aed3f4` L / `#246ba1` D vs. `#a7b6c3` L / `#1e3a4f` D behind `.sheet`), (2) live chromatic refraction inside the concentric `36 pt` toolbar pill (`#f2f7ff` L / `#4a4e54` D with `#677185` refracted blue edge), (3) `0.75 pt` Dark-mode top specular rims (`+45..+50` RGB lift on `#3a3a3a`/`#3c3d3c`) and composer scrolled-text refraction (`120.0` L / `65.0` D RGB span), (4) outgoing blue-bubble Dark-mode glow (`blue @ 0.22`) vs. zero neutral card shadows in Dark, and (5) macOS 27 `Color.red` unread badge contrast (`#ef2b2e` L `4.15:1` / `#ff7171` D `2.67:1` vs. `#fff`), confirming non-Apple clients MUST keep hardened `#D70015` (L) / `#C62828` or `#D70015` (D, `>= 4.5:1`).

| Capability | Canonical Token / Spec | Apple (Benchmark) | Windows (WinUI 3) | Linux (GTK4/libadwaita) | Web (TypeScript) | Android (Jetpack Compose) | Allowed OS Exception? |
| --- | --- | --- | --- | --- | --- | --- | :---: |
| **Interactive Photo Stack & Single-Image Tail** | `minDistance = 6`, lock `\|dx\| >= \|dy\|*0.9`, commit `48`, `stackCornerRadius = 18`, `singleImageCornerRadius = 16`, `min(16, w)×min(16, h)` corner-sampled tail gradient, `1 / N` badge, `Stack ↔ Grid`, `Copy Image` / `Open in Quick Look` / `Show as Grid` / `Show as Stack` | `IMessagePhotoStackView` + `IMessageBubbleShape` + `MumboImageCornerColorSampler` (desktop wheel/trackpad cycling pending as parity target) | WinUI 3 `Canvas`/Composition `SpriteVisual` clipped path + `ManipulationDelta` + `PointerWheelChanged` + `MenuFlyout` + pixel corner sampling via `SoftwareBitmap` | `GtkOverlay` + Cairo/GSK rounded-tail path + `GtkGestureDrag` + `GtkEventControllerScroll` + `GtkPopoverMenu` + `GdkPixbuf` corner sampling | CSS/SVG clip-path & continuous corner mask + Pointer Events + `wheel` listener + `<canvas>` corner sampling + custom context menu | Compose `graphicsLayer` + custom `Shape` + `pointerInput` drag lock + `DropdownMenu` + `Bitmap` corner sampling | **No** |
| **Spacebar Quick Look Preview** (`#612` #7) | `Space` toggle (input-safe), `Esc` close, `←`/`→` siblings, `360 × 280` min .. `78%` viewport (`0.78`), 100%-scale proportional fit, origin-matched zoom & order-out before teardown, `Copy Image` | `MacQuickLookPanelController` (`QLPreviewPanel`) / iOS `QLPreviewController` + `MumboQuickLookStateMachine` | Custom frameless overlay window / `Popup` with Composition keyframe zoom transition, `PreviewKeyDown`, DPI-aware `78%` clamp, hide before resource release, `Copy Image` | Custom `GtkWindow` / `GtkOverlay` modal + `AdwSpringAnimation` zoom from allocated widget bounds + `GtkEventControllerKey`, `Copy Image` | Portal modal dialog + Web Animations API / FLIP thumbnail transform + `keydown` listener + `ResizeObserver` `78vw`/`78vh` clamp, `Copy Image` | Full-screen translucent `Dialog` / overlay + Compose `Animatable` bounds morph + hardware keyboard `onPreviewKeyEvent` (tablets/DeX), `Copy Image` | **No** |
| **Liquid Glass Soft Scroll-Edge Blur/Fade** | `MumboScrollEdgeStyle.soft` parity across vertical chat/sidebar/sheets & horizontal strips; `hasContent` empty-state gating | `View.mumboScrollEdgeEffect` (native `scrollEdgeEffectStyle(.soft)` on OS 26+, unmodified container on OS 14–18) | WinUI 3 `ScrollViewer` + `CompositionEffectBrush` / Acrylic edge blur + alpha gradient mask gated by item count | `GtkOverlay` over `GtkScrolledWindow` with CSS `backdrop-filter` / `linear-gradient` fade masks + `pointer-events: none` gated by content | CSS `backdrop-filter: blur(...)` + `mask-image: linear-gradient(...)` overlays on scroll containers gated by `hasContent` | Compose `RenderEffect` / translucent edge fade `Box` layered over `LazyColumn`/`LazyRow`, gated by list emptiness | **No** |
| **Live Photo Inline Playback & HDR Fallback** (`#590`–`#594`) | Hover (desktop/web) or long-press (touch) inline playback; SDR tone-mapped fallback when HDR unsupported; expired-media placeholder | Archived (`#625`): [`hdr-and-live-photos`](../hdr-and-live-photos/README.md) | Open target (`#591`): `MediaPlayerElement` inline layer + DXGI HDR detection with SDR tone-map fallback | Open target (`#592`): `GtkVideo`/`GStreamer` inline playback + SDR fallback | Open target (`#593`): muted inline `<video>` on hover/press + HDR capability check (`dynamic-range: high`) with SDR fallback | Open target (`#594`): inline ExoPlayer/Media3 surface on long-press + Ultra HDR with SDR fallback | **No** |
| **Pull-to-Reveal Sidebar Search & Suppressed Scrollers** | Reveal `28 pt`, dismiss `18 pt`, cooldown `0.28 s`, desktop wheel `+24`/`-18` & `0.18 s` reset, hidden/overlay scrollers | `SidebarSearchState` + `SidebarSearchPullCooldown` + `ChannelSidebarScrollPullOverlay` + `MacChannelScrollBarSuppressor` | `ScrollViewer` `VerticalScrollBarVisibility="Hidden"` + `PointerWheelChanged` accumulator + `0.28 s` cooldown + animated collapsible `TextBox` pill | `GtkScrolledWindow` overlay/hidden scrollbar (`GTK_POLICY_EXTERNAL`) + `GtkEventControllerScroll` accumulator + `GtkRevealer` (`0.28 s` cooldown) | `overflow-y: auto` with hidden scrollbar styling + `wheel` delta accumulator + `0.28 s` cooldown + CSS spring/transition capsule | `LazyColumn` `nestedScroll` connection (`28dp`/`18dp`, `280ms` cooldown) + overlay/no permanent scrollbar + `AnimatedVisibility` pill | **No** |
| **Concentric 3-Button Toolbar Pill** | `pillHeight = 36`, `pillRadius = 18`, `buttonSlotWidth = 36`, `Deafen \| Mute \| Leave`, icon-only red `phone.down.fill` hangup | `MumboMacToolbarLayout` (`MumboRootView.swift`) | WinUI 3 pill `Border` (`CornerRadius="18"`, `Height="36"`) + Acrylic/layered brush + 3 `36px` icon slots | `GtkBox` linked pill CSS (`border-radius: 18px`, `min-height: 36px`) + translucent glass styling + 3 `36px` slots | Flex capsule (`height: 36px`, `border-radius: 18px`, `backdrop-filter`) + 3 `36px` icon buttons | Compose `Row` (`height = 36.dp`, `CircleShape`, translucent glass surface) + 3 `36.dp` icon slots | **No** *(window min/max/close stays OS-native)* |
| **Start-Point-Latched Timestamp Swipe vs. Text Selection** | Latch `activeDragSwipeAllowed` at start; gate on `!draggingStack && !hoveredStack && !hoveredBubble`; max `56 pt`; full-bubble selectable text & links | `ChatTimelineInteractionStore` + `TrackpadHorizontalSwipeOverlay` + `MacSelectableLinkTextView` | `RichTextBlock` (`IsTextSelectionEnabled="True"`) + `PointerPressed` start-point latch + `ManipulationDelta` / horizontal wheel | `GtkLabel` selectable + `GtkLink` + `GtkGestureDrag` start-point latch checking hovered stack/bubble flags | Native text selection + Pointer Events `pointerdown` latch checking hit target outside stack/bubble + horizontal `wheel` | `SelectionContainer` + `pointerInput` start-point latch inside `LazyColumn` gated on Photo Stack & bubble hit bounds | **No** |
| **Red Circular Unread Badges & Instant Selection** | `Color.red` capsule, `minWidth/minHeight = 18`, `paddingX = 0` (`< 10`) / `5` (`>= 10`), cap `99+`; `0 ms` select + `[0.25, 0.60]s` macOS / `0.35s` other double-click join | `ChannelTreeView.swift` | Red pill `Border` (`MinWidth/Height="18"`) + immediate `PointerPressed` selection + `DoubleTapped` join | Red pill `GtkLabel` CSS (`min-width/height: 18px`, `border-radius: 999px`) + single-click select + `n_press == 2` join | Red badge `<span>` (`min-width/height: 18px`, `tabular-nums`) + instant `click` select + `dblclick` join | Red `Box` (`defaultMinSize(18.dp)`, `CircleShape`) + instant `clickable` select + `combinedClickable(onDoubleClick)` join | **No** |
| **Clickable Sender Pill → Profile Inspector** | `H = 30 pt` default concentric pill (`p = 3 pt`, trailing `12 pt`), opens profile popover/sheet | `MumboChatHeaderMetrics` + `resolvedParticipant(for:)` + `UserProfileInspectorPopover` | Concentric `Grid` pill button opening `Flyout` (`300px` wide) / compact drawer | Concentric `GtkButton` pill opening `GtkPopover` (`300px` wide) | Concentric `<button>` pill opening anchored popover / mobile sheet | Concentric `Surface` pill opening `ModalBottomSheet` (compact) or anchored `Popup` (tablet) | **No** |
| **Light/Dark Contrast-Safe Self-ID Accent** | Dark: cyan; Light: `#0070B8` (`rgb(0.0, 0.44, 0.72)`) | `Color.mumboSelfAccent(for:)` (`PlatformTypes.swift`, `ChannelTreeView.swift`, `UserProfileSupport.swift`) | `ResourceDictionary` `ThemeDictionaries` (`Dark`: Cyan, `Light`: `#0070B8`) | CSS `@media (prefers-color-scheme)` / libadwaita dark toggle (`Dark`: cyan, `Light`: `#0070B8`) | CSS custom property `--mumbo-self-accent` (`dark`: cyan, `light`: `#0070B8`) | Material/Compose theme token (`isSystemInDarkTheme()` → `Color.Cyan` vs `Color(0xFF0070B8)`) | **No** |
| **Image-Above-Text Stacking & Tail Rules** (`#612` #1) | Attachments render above body text; `showsTextTail = position.showsTail`, `showsImageTail = body.isEmpty && position.showsTail` | `MessagesView.swift:1691-1692, 1783-1875` | `StackPanel` with image before text bubble; suppress image tail when caption non-empty | `GtkBox` vertical with image above text bubble; tail gated by `body.is_empty()` | Flex column with image above text bubble; CSS tail class gated by empty text | Compose `Column` with image above text bubble; tail gated by `body.isEmpty` | **No** |
| **Expandable Liquid Glass Composer Capsule** (`#612` #2) | `18 pt` continuous radius, pending attachment + hairline divider inside capsule, `36 pt` min height, `36×36 pt` `+`, `28×28 pt` send at `4 pt` inset, clean placeholder (no newline hint) | `MessagesView.swift:2243-2360, 2855-2859` | Expandable `Border` (`CornerRadius="18"`, `LiquidGlassBrush`) + `MenuFlyout` `+` + embedded `28px` send | Expandable CSS capsule (`18px` radius, GTK4 blur chrome) + `Divider` + `36px` `+` + `28px` send | Expandable glass capsule (`18px` radius) + hairline `<hr>` + `36px` `+` + `28px` send | Expandable `Surface` (`18.dp`, G2 corners) + `HorizontalDivider` + `36.dp` `+` + `28.dp` send | **No** |
| **Bottom-Centered Scroll-to-Bottom Button** (`#612` #3) | Horizontally centered `36×36 pt` circular glass button (`12 pt` above composer, NOT bottom-right), `120 pt` reveal / `24 pt` lock, red badge (`#D70015` Light / contrast-verified Dark, `>= 18 pt`, `99+`) | `MessagesView.swift:501-528, 1038-1056, 1643-1667` | Centered `Grid` overlay (`36px` circle, `Margin="0,0,0,12"`) + `#D70015` badge | Centered `GtkOverlay` (`valign=END`, `halign=CENTER`, `36px`) + red badge | Centered `position: absolute; left: 50%; transform: translateX(-50%)` + `--unread-badge-bg` | Centered `Box(Alignment.BottomCenter)` (`36.dp`, `padding(bottom = 12.dp)`) + `#D70015`/`#C62828` badge | **No** |
| **Sidebar-First Welcome Hub & Native Settings** (`#612` #4) | No oversized hero logo, persistent split view across login/logout, `220..360` sidebar (`7 pt` indigo dot), dedicated Settings window/screen | `WelcomeView.swift`, `MumboRootView.swift:739`, `MumboApp.swift:144` | Persistent `NavigationView` / `SplitView` + dedicated Settings window | Persistent `AdwNavigationSplitView` + dedicated `AdwPreferencesWindow` | Persistent 2-column layout + dedicated Settings view/route | Persistent tablet split / compact stack + dedicated Settings screen | **No** |
| **Multi-Stage Channel Switch Progress** (`#612` #5) | `0.15` → `0.28` → `0.40` → `0.50` → `[0.57..0.93]` (`110 ms` steps) → `0.96` → `1.0` monotonic | `ChannelSwitchTransition.swift`, `MumboSessionStore.swift:2885-3115` | Same monotonic stepped milestones during connect handshake | Same monotonic stepped milestones during connect handshake | Same monotonic stepped milestones during connect handshake | Same monotonic stepped milestones during connect handshake | **No** |
| **Timeline Height Stability & Auto-Fold** (`#612` #6) | Bounded LRU image dimension cache (`512` entries), unclipped trailing scrollbar, `50`-msg window auto-fold after `15.0 s` bottom dwell | `MumboAttachmentDimensionCache`, `MessagesView.swift:475-499, 796` | Dimension cache preserving aspect placeholders + `50`-msg / `15 s` dwell fold | Dimension cache preserving allocated height + `50`-msg / `15 s` dwell fold | Dimension cache / `aspect-ratio` reserve + `50`-msg / `15 s` dwell fold | Dimension cache / `Modifier.aspectRatio` reserve + `50`-msg / `15 s` dwell fold | **No** |
| **Bubbleless Emoji-Only Messages** (`#834`) | `1` emoji = `56 pt` (`.singleLarge`), `2–3` emoji = `40 pt` (`.multiMedium`), `0` / `>= 4` / mixed = standard bubble; `2 pt` vertical padding, `7 pt` tail-width alignment inset; eligibility `kind != .systemEvent && !isDeleted && attachmentIDs.isEmpty && deliveryState != .failed` (Channel & DM); 32-vector Unicode grapheme rules (rejects ASCII digits/`#`/`*`, VS15 `U+FE0E`, lone RI); raw `Copy` preservation; dynamic edit transitions; zero per-row shaders/blur | `EmojiOnlyMessageClassifier.swift`, `MessagesView.swift`, [`imessage-chat-v2`](../imessage-chat-v2/README.md#8-bubbleless-emoji-only-chat-messages-apple-first-benchmark-834) | Native grapheme classifier (ICU/`StringInfo`) + bubbleless `56`/`40` `TextBlock` + raw `Copy` + zero row shaders | Native grapheme classifier (Unicode/ICU) + bubbleless `56`/`40` `GtkLabel` + raw `Copy` + zero row blur | `Intl.Segmenter` grapheme classifier + bubbleless `56px`/`40px` text + raw `Copy` + zero row `backdrop-filter` | `BreakIterator`/ICU grapheme classifier + bubbleless `56sp`/`40sp` `Text` + raw `Copy` + zero row shaders | **No** |

---

## 3. Exhaustive List of Allowed OS-Level Chrome Exceptions

Only these **5** system integration boundaries may deviate from the Apple benchmark:

1. **OS window titlebar / min-max-close controls**
2. **System tray / menu bar host**
3. **Android Foreground Service ongoing notification**
4. **OS runtime permission dialogs**
5. **Standard OS shortcut modifiers (`Ctrl` vs `Cmd`)**
