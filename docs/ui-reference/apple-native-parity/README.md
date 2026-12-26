# Apple-Native Parity Tokens, Metrics & Cross-Platform Capability Matrix

> **Governance mandate:** [`docs/UI_DESIGN_RULES.md`](../../UI_DESIGN_RULES.md) (*Apple-Native Capability Replication Mandate*)
> **SDK boundary:** [`docs/adr/0002-native-client-sdks.md`](../../adr/0002-native-client-sdks.md) (native UI SDKs + official LiveKit SDKs only; no Electron, Flutter, React Native, or WebView shells)
> **Related archived visual baselines:**
> - [`docs/ui-reference/imessage-chat-v2/README.md`](../imessage-chat-v2/README.md) (chat v2 Light/Dark screenshots & read-receipt contracts)
> - [`docs/ui-reference/neomumble-chrome-v3/README.md`](../neomumble-chrome-v3/README.md) (chrome v3 Light/Dark screenshots, `#533` scroll-edge policy, & channel move UX)
> - [`docs/ui-reference/read-receipts-who-read/README.md`](../read-receipts-who-read/README.md) (who-read watermark stacks & Reader Inspector)
> - [`docs/ui-reference/mentions-and-direct-messages/README.md`](../mentions-and-direct-messages/README.md) (`@user`/`@all` mentions & dedicated 1:1 DM inbox)
>
> **Status & screenshot note:**
> - Verified tokens below were checked directly against `clients/apple/Sources/MumboUI/` on `origin/main` (`8b48e61`), which includes `#549` (`3b584a7`, native Liquid Glass soft scroll-edge blur) and `#610` / PR `#612` (`e8f9d29`, incorporating the `e5d0147` polish baseline).
> - Follow-up Light/Dark screenshots for the `#612` polish delta and `#590`–`#594` (Live Photo inline playback & HDR fallback) are **not yet archived** in this repository. Until follow-up captures land, use [`imessage-chat-v2`](../imessage-chat-v2/README.md) and [`neomumble-chrome-v3`](../neomumble-chrome-v3/README.md) as the existing visual baselines (no placeholder or fabricated PNG paths).
> - Issues **`#590`–`#594`** remain **open** target parity requirements (Live Photo inline hover/long-press playback & SDR fallback when HDR is unsupported); no unmerged Apple Swift file paths are cited here.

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
| Hangup glyph | **`phone.down.fill`** (`.red`, icon-only) | `17 pt` `.semibold` on macOS (`15 pt` `.semibold` on compact iOS/iPadOS); zero filled red capsule background |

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

### 1.4 Chat Layout, Composer, Sender Header & Auto-Fold (`MessagesView.swift`)

Source: `clients/apple/Sources/MumboUI/MessagesView.swift` (`MumboChatStyle`, `MumboChatHeaderMetrics`)

| Token | Verified Value | Supersedes Earlier Draft? |
| --- | :---: | --- |
| `MumboChatStyle.bubbleCornerRadius` | **`18 pt`** | Matches v2 |
| `MumboChatStyle.composerFieldCornerRadius` | **`18 pt`** | **Yes** — supersedes v2 draft `20 pt` |
| `MumboChatStyle.composerButtonSize` | **`36 pt`** | Updated by `#612` |
| `MumboChatStyle.composerPlusButtonSize` | **`36 pt`** | **Yes** — supersedes v2 draft `34 pt` |
| `MumboChatStyle.composerEmbeddedSendButtonSize` | **`28 pt`** | Matches v2 |
| `MumboChatStyle.composerSendButtonInset` | **`4 pt`** | Matches v2 |
| `MumboChatStyle.headerVerticalPadding` | **`5 pt`** | Updated by `#612` |
| `MumboChatStyle.scrollToBottomRevealThreshold` | **`120.0 pt`** | Floating scroll-to-bottom button reveal threshold |
| `MumboChatStyle.autoFoldMessageWindow` | **`50`** | Active message window size before auto-folding |
| `MumboChatStyle.autoFoldIdleDelaySeconds` | **`15.0 s`** | Idle delay before folding older timeline history |
| `MumboChatHeaderMetrics.defaultAvatarInset` | **`3.0 pt`** | `@ScaledMetric(relativeTo: .callout)` |
| `MumboChatHeaderMetrics.defaultCapsuleHeight` | **`30.0 pt`** | **Yes** — supersedes v3 draft `24.0 pt` (`@ScaledMetric(relativeTo: .callout)`) |
| `MumboChatHeaderMetrics.defaultTrailingPadding` | **`12.0 pt`** | **Yes** — supersedes v3 draft `10.0 pt` |

Concentric sender pill invariant: `H = max(contentHeight, 2 * p + 12)`, `R = H / 2`, `D = H - 2 * p`, `r = R - p`, avatar center `(R, R)`.

### 1.5 Bubble Shape & Single-Image Tail (`IMessageBubbleShape.swift`, `IMessagePhotoStackView.swift`, `MessagesView.swift`)

Sources: `clients/apple/Sources/MumboUI/IMessageBubbleShape.swift`, `clients/apple/Sources/MumboUI/IMessagePhotoStackView.swift`, `clients/apple/Sources/MumboUI/MessagesView.swift`

| Token / Rule | Verified Value | Notes |
| --- | :---: | --- |
| `IMessageBubbleMetrics.outerCornerRadius` | **`18 pt`** | Uniform across `.single`, `.first`, `.middle`, `.last` (`IMessageCornerRadii.resolve` returns `uniform`) |
| Tailless shape path | `Path(roundedRect:cornerRadius:style:.continuous)` | Native continuous superellipse (squircle) |
| `continuousCornerMaxReach` | **`1.5286649466`** | Smoothly blended `1.0 → 1.5286649466` when straight-edge space tightens (with tail) |
| `tailWidth` / `tailHeight` | **`7 pt` / `11 pt`** | Mirrors automatically in RTL |
| Single-image tail condition | `message.body.isEmpty && position.showsTail` | Verified at `MessagesView.swift:1542` (`showsImageTail`) |
| `IMessagePhotoStackMetrics.singleImageCornerRadius` | **`16 pt`** | Frameless single-image continuous corner radius (stack cards use `18 pt`) |
| `IMessagePhotoStackMetrics.singleImageInnerStrokeWidth` | **`0.75 pt`** | Opacity `0.08` Light / `0.14` Dark |
| `MumboImageCornerColorSampler` | **`min(16, width) × min(16, height)`** | Crops bottom-corner patch (respecting RTL side), splits into top/bottom halves for vertical tail gradient fill; fallback `[secondary.opacity(0.28), secondary.opacity(0.38)]` |

### 1.6 Photo Stack & Context Menu (`IMessagePhotoStackView.swift`)

Source: `clients/apple/Sources/MumboUI/IMessagePhotoStackView.swift` (`IMessagePhotoStackMetrics`, `IMessagePhotoStackGestureLock`)

| Token / Capability | Verified Value | Notes |
| --- | :---: | --- |
| Drag gesture lock | `minimumDistance = 6 pt`, `\|dx\| >= \|dy\| * 0.9` | Locks `.horizontal` (cycle) vs. `.vertical` (yield to scroll) |
| `swipeCommitThreshold` | **`48 pt`** | Horizontal drag threshold to flip top card |
| Stack/grid metrics | `stackCornerRadius = 18 pt`, `gridCornerRadius = 12 pt`, `gridSpacing = 6 pt`, `stackCardMaxWidth = 248 pt`, `stackCardMaxHeight = 212 pt` | Layer scales `[1.0, 0.96, 0.92, 0.88]` |
| Hover chevrons & badge | `chevron.left` / `chevron.right`, `1 / N` capsule | Hover triggers prefetch & shows chevrons |
| Keyboard cycling | `.onKeyPress(.leftArrow)`, `.onKeyPress(.rightArrow)`, `.onKeyPress(.space)` | Space opens Quick Look (respecting eager-cache gate) |
| Desktop wheel/trackpad cycling | *Target parity requirement* | Not separately wired inside `IMessagePhotoStackView.swift` on `8b48e61`; non-Apple desktop/web implementations should support horizontal wheel/trackpad flipping alongside drag, chevrons, and arrows |
| Context menu entries | `Copy Image`, `Open in Quick Look`, `Show as Grid` / `Show as Stack` | Identical order across single image, stack, and grid tiles |

### 1.7 Spacebar Quick Look (`NativeQuickLookPresenter.swift`)

Source: `clients/apple/Sources/MumboUI/NativeQuickLookPresenter.swift` (`MacQuickLookPanelController`, `MumboQuickLookStateMachine`)

| Token / Rule | Verified Value | Notes |
| --- | :---: | --- |
| `minPanelContentSize` | **`360 × 280`** logical units | Lower clamp for tiny images |
| `maxPanelScreenFraction` | **`0.78`** | Upper clamp (`floor(visibleScreen * 0.78)` per axis) |
| `defaultTransitionMaxLogicalSize` | **`960 × 720`** | Transition preview clamp |
| `maxTransitionPixelDimension` | **`2048`** px | Prevents excessive transition bitmap allocation |
| Proportional 100%-scale fit | `fitScale = min(1.0, min(maxW / logicalW, maxH / logicalH))` | `logical = pixel / backingScale`; unknown pixel size falls back to `min(640, maxW) × min(480, maxH)` |
| Exact-thumbnail zoom rect | `fittedContentRect` / `fittedScreenRect` | Aspect-fitted inside container frame |
| Zero-flicker close | `orderOutPanel()` (`orderOut(nil)`) before teardown | Panel ordered out / animated back before releasing source frame references |
| Keyboard contract | `Space` open/close toggle (never hijacks focused text input), `Esc` close, `←`/`→` sibling navigation | Guarded by monotonic `requestGeneration` |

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

### 1.10 Live Photo Inline Playback & HDR Fallback (Target Parity: `#590`–`#594`)

> **Status:** Open cross-platform contract requirements (`#590` Apple, `#591` Windows, `#592`–`#593` Linux/Web, `#594` Android). No unmerged Swift file paths are asserted here.

- **Inline playback trigger:** Hover (desktop/web) or long-press (touch) plays Live Photo companion video inline with subtle badge indicator and audio/motion respect for reduced-motion preferences.
- **HDR fallback:** Render HDR gain-map / wide-gamut imagery where display & decoder support it; gracefully fall back to SDR tone-mapped rendering when HDR is unsupported without broken highlights or missing images.
- **Expired media UX:** Render a clear expired-media placeholder when retention removes the underlying asset.

---

## 2. Cross-Platform Apple-Native Capability Parity Matrix

Every row below is **mandatory** across all end-user clients under [`docs/UI_DESIGN_RULES.md`](../../UI_DESIGN_RULES.md). `"OS-only"` excuses are **disallowed**.

| Capability | Canonical Token / Spec | Apple (Benchmark) | Windows (WinUI 3) | Linux (GTK4/libadwaita) | Web (TypeScript) | Android (Jetpack Compose) | Allowed OS Exception? |
| --- | --- | --- | --- | --- | --- | --- | :---: |
| **Interactive Photo Stack & Single-Image Tail** | `minDistance = 6`, lock `\|dx\| >= \|dy\|*0.9`, commit `48`, `stackCornerRadius = 18`, `singleImageCornerRadius = 16`, `min(16, w)×min(16, h)` corner-sampled tail gradient, `1 / N` badge, `Stack ↔ Grid`, `Copy Image` / `Open in Quick Look` / `Show as Grid` / `Show as Stack` | `IMessagePhotoStackView` + `IMessageBubbleShape` + `MumboImageCornerColorSampler` (desktop wheel/trackpad cycling pending as parity target) | WinUI 3 `Canvas`/Composition `SpriteVisual` clipped path + `ManipulationDelta` + `PointerWheelChanged` + `MenuFlyout` + pixel corner sampling via `SoftwareBitmap` | `GtkOverlay` + Cairo/GSK rounded-tail path + `GtkGestureDrag` + `GtkEventControllerScroll` + `GtkPopoverMenu` + `GdkPixbuf` corner sampling | CSS/SVG clip-path & continuous corner mask + Pointer Events + `wheel` listener + `<canvas>` corner sampling + custom context menu | Compose `graphicsLayer` + custom `Shape` + `pointerInput` drag lock + `DropdownMenu` + `Bitmap` corner sampling | **No** |
| **Spacebar Quick Look Preview** | `Space` toggle (input-safe), `Esc` close, `←`/`→` siblings, `360 × 280` min .. `78%` viewport (`0.78`), 100%-scale proportional fit, exact-thumbnail zoom & order-out before teardown | `MacQuickLookPanelController` (`QLPreviewPanel`) / iOS `QLPreviewController` + `MumboQuickLookStateMachine` | Custom frameless overlay window / `Popup` with Composition keyframe zoom transition, `PreviewKeyDown`, DPI-aware `78%` clamp, hide before resource release | Custom `GtkWindow` / `GtkOverlay` modal + `AdwSpringAnimation` zoom from allocated widget bounds + `GtkEventControllerKey` | Portal modal dialog + Web Animations API / FLIP thumbnail transform + `keydown` listener + `ResizeObserver` `78vw`/`78vh` clamp | Full-screen translucent `Dialog` / overlay + Compose `Animatable` bounds morph + hardware keyboard `onPreviewKeyEvent` (tablets/DeX) | **No** |
| **Liquid Glass Soft Scroll-Edge Blur/Fade** | `MumboScrollEdgeStyle.soft` parity across vertical chat/sidebar/sheets & horizontal strips; `hasContent` empty-state gating | `View.mumboScrollEdgeEffect` (native `scrollEdgeEffectStyle(.soft)` on OS 26+, unmodified container on OS 14–18) | WinUI 3 `ScrollViewer` + `CompositionEffectBrush` / Acrylic edge blur + alpha gradient mask gated by item count | `GtkOverlay` over `GtkScrolledWindow` with CSS `backdrop-filter` / `linear-gradient` fade masks + `pointer-events: none` gated by content | CSS `backdrop-filter: blur(...)` + `mask-image: linear-gradient(...)` overlays on scroll containers gated by `hasContent` | Compose `RenderEffect` / translucent edge fade `Box` layered over `LazyColumn`/`LazyRow`, gated by list emptiness | **No** |
| **Live Photo Inline Playback & HDR Fallback** (`#590`–`#594`) | Hover (desktop/web) or long-press (touch) inline playback; SDR tone-mapped fallback when HDR unsupported; expired-media placeholder | Open target (`#590`) | Open target (`#591`): `MediaPlayerElement` inline layer + DXGI HDR detection with SDR tone-map fallback | Open target (`#592`): `GtkVideo`/`GStreamer` inline playback + SDR fallback | Open target (`#593`): muted inline `<video>` on hover/press + HDR capability check (`dynamic-range: high`) with SDR fallback | Open target (`#594`): inline ExoPlayer/Media3 surface on long-press + Ultra HDR with SDR fallback | **No** |
| **Pull-to-Reveal Sidebar Search & Suppressed Scrollers** | Reveal `28 pt`, dismiss `18 pt`, cooldown `0.28 s`, desktop wheel `+24`/`-18` & `0.18 s` reset, hidden/overlay scrollers | `SidebarSearchState` + `SidebarSearchPullCooldown` + `ChannelSidebarScrollPullOverlay` + `MacChannelScrollBarSuppressor` | `ScrollViewer` `VerticalScrollBarVisibility="Hidden"` + `PointerWheelChanged` accumulator + `0.28 s` cooldown + animated collapsible `TextBox` pill | `GtkScrolledWindow` overlay/hidden scrollbar (`GTK_POLICY_EXTERNAL`) + `GtkEventControllerScroll` accumulator + `GtkRevealer` (`0.28 s` cooldown) | `overflow-y: auto` with hidden scrollbar styling + `wheel` delta accumulator + `0.28 s` cooldown + CSS spring/transition capsule | `LazyColumn` `nestedScroll` connection (`28dp`/`18dp`, `280ms` cooldown) + overlay/no permanent scrollbar + `AnimatedVisibility` pill | **No** |
| **Concentric 3-Button Toolbar Pill** | `pillHeight = 36`, `pillRadius = 18`, `buttonSlotWidth = 36`, `Deafen \| Mute \| Leave`, icon-only red `phone.down.fill` hangup | `MumboMacToolbarLayout` (`MumboRootView.swift`) | WinUI 3 pill `Border` (`CornerRadius="18"`, `Height="36"`) + Acrylic/layered brush + 3 `36px` icon slots | `GtkBox` linked pill CSS (`border-radius: 18px`, `min-height: 36px`) + translucent glass styling + 3 `36px` slots | Flex capsule (`height: 36px`, `border-radius: 18px`, `backdrop-filter`) + 3 `36px` icon buttons | Compose `Row` (`height = 36.dp`, `CircleShape`, translucent glass surface) + 3 `36.dp` icon slots | **No** *(window min/max/close stays OS-native)* |
| **Start-Point-Latched Timestamp Swipe vs. Text Selection** | Latch `activeDragSwipeAllowed` at start; gate on `!draggingStack && !hoveredStack && !hoveredBubble`; max `56 pt`; full-bubble selectable text & links | `ChatTimelineInteractionStore` + `TrackpadHorizontalSwipeOverlay` + `MacSelectableLinkTextView` | `RichTextBlock` (`IsTextSelectionEnabled="True"`) + `PointerPressed` start-point latch + `ManipulationDelta` / horizontal wheel | `GtkLabel` selectable + `GtkLink` + `GtkGestureDrag` start-point latch checking hovered stack/bubble flags | Native text selection + Pointer Events `pointerdown` latch checking hit target outside stack/bubble + horizontal `wheel` | `SelectionContainer` + `pointerInput` start-point latch inside `LazyColumn` gated on Photo Stack & bubble hit bounds | **No** |
| **Red Circular Unread Badges & Instant Selection** | `Color.red` capsule, `minWidth/minHeight = 18`, `paddingX = 0` (`< 10`) / `5` (`>= 10`), cap `99+`; `0 ms` select + `[0.25, 0.60]s` macOS / `0.35s` other double-click join | `ChannelTreeView.swift` | Red pill `Border` (`MinWidth/Height="18"`) + immediate `PointerPressed` selection + `DoubleTapped` join | Red pill `GtkLabel` CSS (`min-width/height: 18px`, `border-radius: 999px`) + single-click select + `n_press == 2` join | Red badge `<span>` (`min-width/height: 18px`, `tabular-nums`) + instant `click` select + `dblclick` join | Red `Box` (`defaultMinSize(18.dp)`, `CircleShape`) + instant `clickable` select + `combinedClickable(onDoubleClick)` join | **No** |
| **Clickable Sender Pill → Profile Inspector** | `H = 30 pt` default concentric pill (`p = 3 pt`, trailing `12 pt`), opens profile popover/sheet | `MumboChatHeaderMetrics` + `resolvedParticipant(for:)` + `UserProfileInspectorPopover` | Concentric `Grid` pill button opening `Flyout` (`300px` wide) / compact drawer | Concentric `GtkButton` pill opening `GtkPopover` (`300px` wide) | Concentric `<button>` pill opening anchored popover / mobile sheet | Concentric `Surface` pill opening `ModalBottomSheet` (compact) or anchored `Popup` (tablet) | **No** |
| **Light/Dark Contrast-Safe Self-ID Accent** | Dark: cyan; Light: `#0070B8` (`rgb(0.0, 0.44, 0.72)`) | `Color.mumboSelfAccent(for:)` (`PlatformTypes.swift`, `ChannelTreeView.swift`, `UserProfileSupport.swift`) | `ResourceDictionary` `ThemeDictionaries` (`Dark`: Cyan, `Light`: `#0070B8`) | CSS `@media (prefers-color-scheme)` / libadwaita dark toggle (`Dark`: cyan, `Light`: `#0070B8`) | CSS custom property `--mumbo-self-accent` (`dark`: cyan, `light`: `#0070B8`) | Material/Compose theme token (`isSystemInDarkTheme()` → `Color.Cyan` vs `Color(0xFF0070B8)`) | **No** |

---

## 3. Exhaustive List of Allowed OS-Level Chrome Exceptions

Only these **5** system integration boundaries may deviate from the Apple benchmark:

1. **OS window titlebar / min-max-close controls**
2. **System tray / menu bar host**
3. **Android Foreground Service ongoing notification**
4. **OS runtime permission dialogs**
5. **Standard OS shortcut modifiers (`Ctrl` vs `Cmd`)**
