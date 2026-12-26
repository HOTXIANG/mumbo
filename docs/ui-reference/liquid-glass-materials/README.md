# Cross-Platform Native Liquid Glass Materials & Scroll-Performance Spec

> **Governance mandate:** [`docs/UI_DESIGN_RULES.md`](../../UI_DESIGN_RULES.md) (*Cross-Platform Native Liquid Glass Material Strategy & Scroll-Performance Red Line*)
> **SDK boundary:** [`docs/adr/0002-native-client-sdks.md`](../../adr/0002-native-client-sdks.md) (native UI SDKs + official LiveKit SDKs only; zero Electron, Flutter, React Native, or WebView shells)
> **Related canonical specs & archived visual baselines:**
> - [`docs/ui-reference/apple-native-parity/README.md`](../apple-native-parity/README.md) (canonical geometry, gestures, and capability matrix)
> - [`docs/ui-reference/chat-liquid-glass-quicklook/README.md`](../chat-liquid-glass-quicklook/README.md) (existing Light/Dark chat & composer visual baselines)
> - [`docs/ui-reference/neomumble-chrome-v3/README.md`](../neomumble-chrome-v3/README.md) (existing Light/Dark sidebar/chrome visual baselines & `#533` scroll-edge policy)
>
> **Asset note:** This document defines material policy, surface classifications, tokens, and fallback rules only — it introduces **no new screenshot PNGs**. Existing Light/Dark visual baselines remain under [`../chat-liquid-glass-quicklook/`](../chat-liquid-glass-quicklook/README.md) and [`../neomumble-chrome-v3/`](../neomumble-chrome-v3/README.md).
> **Verified baseline:** `origin/main` (`8ccba04`).

---

## 1. Material Surface Tokens (Light & Dark)

This section separates **(A) tokens verified directly in `origin/main` (`8ccba04`)** from **(B) cross-platform material tier policy definitions** derived from them.

### 1.1 Verified `origin/main` Tokens

| Token / Source | Light Mode | Dark Mode | Verified Origin (`8ccba04`) |
| --- | --- | --- | --- |
| Bubble corner radius (`MumboChatStyle.bubbleCornerRadius` / `IMessageBubbleMetrics.outerCornerRadius`) | `18 pt` continuous | `18 pt` continuous | `clients/apple/Sources/MumboUI/MessagesView.swift:17` |
| Composer field corner radius (`MumboChatStyle.composerFieldCornerRadius`) | `18 pt` continuous *(supersedes v2 draft `20 pt`)* | `18 pt` continuous | `clients/apple/Sources/MumboUI/MessagesView.swift:21` |
| Composer outer corner radius (`MumboChatStyle.composerOuterCornerRadius`) | `24 pt` continuous | `24 pt` continuous | `clients/apple/Sources/MumboUI/MessagesView.swift:22` |
| Composer circular button size (`MumboChatStyle.composerButtonSize`) | `36 pt` *(supersedes v2 draft `34 pt`)* | `36 pt` | `clients/apple/Sources/MumboUI/MessagesView.swift:23` |
| Toolbar pill (`MumboMacToolbarLayout`) | `pillHeight = 36 pt`, `pillRadius = 18 pt`, `buttonSlotWidth = 36 pt`, `buttonCenterSpacing = 36 pt` | Same | `clients/apple/Sources/MumboUI/MumboRootView.swift:196-199` |
| Attachment / pending corner radius (`MumboChatStyle`) | `16 pt` / `12 pt` continuous | `16 pt` / `12 pt` continuous | `clients/apple/Sources/MumboUI/MessagesView.swift:19-20` |
| Continuous superellipse max reach (`continuousCornerMaxReach`) | `1.5286649466` (G2 blend `1.0 → 1.5286649466`) | Same | `clients/apple/Sources/MumboUI/IMessageBubbleShape.swift:437` |
| Hairline border stroke (`ChatGlassCapsuleModifier` / `GlassEffectModifier`) | `1 pt`, `black @ 0.08` | `1 pt`, `white @ 0.12` | `docs/ui-reference/chat-liquid-glass-quicklook/README.md`, `clients/apple/Sources/MumboUI/PlatformTypes.swift:367` |
| Top specular / inner highlight stroke (`ChatBubbleGlassModifier` / `IMessagePhotoStackMetrics`) | `0.75 pt` (`white @ 0.32 → white @ 0.08` outgoing gradient; `0.08` Light inner photo stroke) | `0.75 pt` (`0.14` Dark inner photo stroke) | `clients/apple/Sources/MumboUI/MessagesView.swift:3705`, `clients/apple/Sources/MumboUI/MessagesView.swift:3987` |
| Ambient drop shadow (`PlatformTypes.swift` modifiers) | Enabled (Light-mode only: `black @ 0.06–0.10`, `r = 3–8 pt`, `y = 1–3 pt`) | Disabled (`clear`, `r = 0`, `y = 0`) | `clients/apple/Sources/MumboUI/PlatformTypes.swift:349-374` |
| Contrast-safe self-ID accent (`Color.mumboSelfAccent(for:)`) | `rgb(0.0, 0.44, 0.72)` / `#0070B8` | `Color.cyan` (`--self-accent: #64d2ff` on Web) | `clients/apple/Sources/MumboUI/PlatformTypes.swift:54`, `clients/web/src/styles/theme.css:44,176,268,328` |
| Web `--glass-bg` | `rgba(255, 255, 255, 0.76)` | `rgba(44, 44, 46, 0.72)` | `clients/web/src/styles/theme.css:61,156,248` |
| Web `--glass-bg-elevated` | `rgba(255, 255, 255, 0.86)` | `rgba(54, 54, 58, 0.86)` | `clients/web/src/styles/theme.css:62,157,249` |
| Web `--glass-blur` | `blur(22px) saturate(180%)` | `blur(22px) saturate(180%)` | `clients/web/src/styles/theme.css:65` |
| Web `--chat-glass-blur` | `blur(18px) saturate(160%)` | `blur(18px) saturate(160%)` | `clients/web/src/styles/theme.css:127` |

### 1.2 Cross-Platform Material Tier Definitions (Policy)

These 3 tiers standardize surface budgets across all five end-user clients while preserving Light/Dark contrast parity with the verified tokens above:

| Tier | Intent | Shader / Backdrop Budget | Light Surface Recipe | Dark Surface Recipe |
| --- | --- | --- | --- | --- |
| **Tier 1 — Static Refractive Chrome** | Stationary floating chrome anchored outside scrolling lists (toolbar pill, composer capsule & circular controls, scroll-edge soft blur overlays, Photo Stack floating controls). | **Live refractive / blur shader allowed** (within platform fallback rules). | Translucent fill aligned to `--glass-bg` (`white @ ~0.76`), `blur(22px) saturate(180%)` equiv., `1 pt` `black @ 0.08` hairline border, `0.75 pt` top specular highlight, Light-only ambient drop shadow. | Translucent fill aligned to `--glass-bg` (`#2c2c2e @ ~0.72`), `blur(22px) saturate(180%)` equiv., `1 pt` `white @ 0.12` hairline border, `0.75 pt` subtle top specular highlight, **no** ambient drop shadow. |
| **Tier 2 — On-Demand Overlay / Sheet Glass** | Transient panels presented above the canvas (popovers, sheets, dialogs, Quick Look frame chrome, floating timeline jump pills). | **Live refractive / blur shader allowed** (typically `<= 2` active layers simultaneously). | Elevated translucent fill aligned to `--glass-bg-elevated` (`white @ ~0.86`), `blur(18–22px) saturate(160–180%)` equiv., `1 pt` `black @ 0.08` hairline border, Light-only ambient shadow. | Elevated translucent fill aligned to `--glass-bg-elevated` (`#36363a @ ~0.86`), `blur(18–22px) saturate(160–180%)` equiv., `1 pt` `white @ 0.12` hairline border, **no** ambient shadow. |
| **Tier 3 — Scroll-Safe Row Tint** | Any item repeating inside a virtualized scrolling timeline or channel tree (message bubbles, channel-tree rows, user/avatar rows, inline system event pills). | **Live per-item refractive / blur shaders FORBIDDEN.** Flat alpha tint / gradient + hairline border only. | Opaque or softly alpha-tinted neutral/semantic fill (e.g., incoming bubble `white @ ~0.90`, outgoing vibrant blue gradient, friend pink wash, PM purple wash, failed red wash) + `1 pt` hairline (`black @ 0.08`) + optional Light-only subtle shadow. | Opaque or softly alpha-tinted neutral/semantic fill (e.g., incoming `#2c2c2e @ ~0.92`, outgoing vibrant blue gradient, semantic washes) + `1 pt` hairline (`white @ 0.14` / `0.12`) + **no** ambient shadow. |

> **Current-state reconciliation note:** On `origin/main` (`8ccba04`), Apple's `TintedGlassRowModifier` (`PlatformTypes.swift:419`) still uses SwiftUI `.glassEffect(...)` on OS 26+, and `ChatBubbleGlassModifier` (`MessagesView.swift:3668`) wraps non-outgoing bubbles in `.glassEffect(...)` on OS 26+. Cross-platform non-Apple clients (and future Apple scroll-perf audits) MUST enforce **Tier 3 (zero per-item live shaders)** on scrolling lists as specified in Section 2.

---

## 2. Static-vs-Scrolling Surface Classification Table

The Scroll-Performance Red Line divides every core Mumbo UI surface into three classes:

- **`Static Floating Chrome (Shader Allowed)`** — Tier 1
- **`On-Demand Overlay (Shader Allowed)`** — Tier 2
- **`Scrolling Row / Item (Shader Forbidden)`** — Tier 3

| Surface | Classification | Allowed Material Tier | Non-Shader Fallback |
| --- | --- | --- | --- |
| Top concentric 3-button toolbar pill (`Deafen \| Mute \| Leave`) | **Static Floating Chrome (Shader Allowed)** | Tier 1 | Flat/acrylic/material capsule (`--glass-bg` equiv.) + `1 pt` hairline border + Light-only shadow |
| Floating composer capsule (`composerArea` input field) | **Static Floating Chrome (Shader Allowed)** | Tier 1 | Translucent material / tinted capsule + `1 pt` hairline border (focus accent `1.5 pt`) |
| Embedded circular composer buttons (`+`, `Attach`/`Paste`, send `↑`) | **Static Floating Chrome (Shader Allowed)** | Tier 1 | Tinted circular fill + `1 pt` hairline border (enabled send retains blue gradient) |
| Scroll-edge soft blur/fade overlays (`mumboScrollEdgeEffect` parity) | **Static Floating Chrome (Shader Allowed)** | Tier 1 *(gated by `hasContent`)* | Alpha-fade gradient mask (or unmodified scroll container on Apple `< 26`) |
| Popovers, sheets & dialogs (profile inspector, channel picker, settings sheet) | **On-Demand Overlay (Shader Allowed)** | Tier 2 | Elevated translucent material / Acrylic / flat elevated surface (`--glass-bg-elevated`) + `1 pt` hairline |
| Quick Look frame chrome (border, toolbar, close/nav controls) | **On-Demand Overlay (Shader Allowed)** | Tier 2 | Translucent elevated chrome + crisp `1 pt` hairline border (never dims/blurs the image content itself) |
| Photo Stack floating badges & controls (`1 / N` counter, `Stack ↔ Grid` pill, hover chevrons) | **Static Floating Chrome (Shader Allowed)** | Tier 1 | High-contrast dark translucent pill (`black @ ~0.56` + `white @ 0.28` hairline border) |
| Floating `Load earlier` / `New messages` timeline jump pills *(anchored overlay)* | **On-Demand Overlay (Shader Allowed)** | Tier 2 | Elevated capsule fill (`--glass-bg-elevated`) + `1 pt` hairline border + Light-only shadow |
| Sticky sender header pill *(when rendered inside a scrolling list / per-group section)* | **Scrolling Row / Item (Shader Forbidden)** | Tier 3 *(Tier 1 only if hoisted to a single stationary overlay outside the list)* | Opaque/alpha-tinted capsule (`--chat-pill-bg`) + `1 pt` hairline border |
| Inline system event pills inside message stream | **Scrolling Row / Item (Shader Forbidden)** | Tier 3 | Flat alpha-tinted capsule (`--bubble-sys-bg`) + `1 pt` hairline border |
| Scrolling chat message bubbles (incoming, outgoing, friend, PM, mentioned, failed) | **Scrolling Row / Item (Shader Forbidden)** | Tier 3 | Flat/tinted bubble or outgoing blue gradient + `1 pt` hairline border / `0.75 pt` specular stroke |
| Scrolling channel-tree rows (including pinned & selected highlights) | **Scrolling Row / Item (Shader Forbidden)** | Tier 3 | Flat translucent highlight tint + optional subtle border (zero live blur per row) |
| Scrolling user / avatar rows | **Scrolling Row / Item (Shader Forbidden)** | Tier 3 | Clear background (idle/talking); talking indicator stays strictly on avatar ring / bare silhouette glow |

---

## 3. Graceful Fallback Matrix

Every client **MUST** degrade cleanly without broken surfaces, invisible text, dropped hit targets, or contrast regressions under all conditions below:

| Environment / Condition | Expected Fallback Behavior | Prohibited Failure Mode |
| --- | --- | --- |
| **Apple `iOS / macOS < 26`** (or Swift `< 6.2`) | Chrome modifiers fall back to `.regularMaterial` / `.ultraThinMaterial` + hairline stroke + Light-only shadow. `MumboScrollEdgeEffectModifier` returns the unmodified native scroll container. | Availability crashes, blank/opaque black boxes, or fake `LinearGradient` blur hacks replacing native scroll-edge behavior on Apple `< 26`. |
| **Android `< API 33`** (`minSdk 24`–`32`) | Skip AGSL `RuntimeShader` (`mochi-compose` shader path); render non-shader translucent tinted surfaces with G2 continuous rounded corners and `1 dp` hairline border. | Crashes on missing `RuntimeShader`, unstyled raw rectangles, or illegible contrast over chat imagery. |
| **Windows reduced transparency / battery saver / low power / unsupported composition** | Bypass Win2D `LiquidGlassBrush` custom effect brush; fall back to native WinUI 3 Acrylic or layered translucent/opaque tinted brush with `1 px` hairline stroke. | Blank transparent holes, GPU device-lost crashes, or ignored Windows accessibility/power settings. |
| **Linux software renderer (`llvmpipe` / Cairo fallback)** | Bypass `gsk::BlurNode` blur passes on software renderers; render flat translucent CSS surfaces with `gsk::PathBuilder` continuous corners (or CSS rounded corners) and `1 px` hairline border. | Enabling deprecated `GskGLShader`, falling back to `wgpu`, or causing severe frame drops under software rendering. |
| **Web `prefers-reduced-motion`** | Disable spring/refraction animations and animated displacement changes; keep static crisp transitions (`<= 120 ms` opacity or instant state change). | Continuous animated refraction or bouncy springs ignoring user motion preferences. |
| **Web `prefers-reduced-transparency`** | Replace translucent glass and SVG/CSS blur layers with high-opacity solid theme surfaces (`--bg-pane` / `--bg-chat` / elevated opaque fill) plus crisp `1 px` borders. | Low-contrast text over noisy scrolled messages or lingering heavy `backdrop-filter` passes. |
| **Web mobile Safari** | Avoid heavy stacked SVG `feDisplacementMap` + multi-layer `backdrop-filter` composites; use lightweight single-layer `-webkit-backdrop-filter` on Tier 1/2 chrome or flat translucent tinted fallback to prevent flickering/frame drops. | Invisible layers, clipped fixed chrome, scroll jank, or Safari compositing glitches. |
| **Web non-Chromium SVG displacement gaps** | Feature-detect / progressively enhance `backdrop-filter: url(#...)` on top of standard CSS `backdrop-filter: blur(...)` (`--glass-blur` / `--chat-glass-blur`) and translucent `--glass-bg` / `--glass-bg-elevated`. | Empty/unpainted background when `url(#...)` displacement is unsupported in Firefox/Safari. |
| **Global reduced-motion accessibility** *(all platforms)* | Replace spring physics and parallax/zoom bounces with instant or short linear/opacity transitions (`<= 120 ms`) across all 5 clients. | Mandatory motion that cannot be suppressed via OS accessibility settings. |
| **Global high-contrast / increased-contrast mode** *(all platforms)* | Raise surface opacity, strengthen hairline border contrast (`>= 1 px` solid/high-alpha stroke), and preserve high-contrast foreground tokens (including self-ID accent Dark cyan / Light `#0070B8`). | Faint borders or washed-out text failing readability requirements. |

---

## 4. Platform Native Implementation Mapping Table

| Platform | Approved Native-SDK Primitive / Library | Corner Geometry Primitive | Motion Primitive | Explicitly Prohibited APIs / Stacks | Fallback Tier | ADR-0002 Compliant? |
| --- | --- | --- | --- | --- | --- | :---: |
| **Apple** (`clients/apple/`) | SwiftUI `.glassEffect` (OS 26+ / Swift `>= 6.2`) via `PlatformTypes.swift` (`GlassEffectModifier`, `RedGlassCapsuleModifier`, `TintedGlassRowModifier`, `ClearGlassModifier`, `MumboScrollEdgeEffectModifier`) | `RoundedRectangle(cornerRadius:style:.continuous)` / `IMessageBubbleShape` (`continuousCornerMaxReach = 1.5286649466`) | SwiftUI `.spring(response:dampingFraction:)` honoring `accessibilityReduceMotion` | Electron, Flutter, React Native, WebView shells; custom fake blur overlays replacing OS 26+ scroll edge effects | `.regularMaterial` / `.ultraThinMaterial` (macOS 14–25 / iOS 17–25); unmodified scroll container for `mumboScrollEdgeEffect` | **Yes** |
| **Android** (`clients/android/`) | `io.github.feice11:mochi-compose` (Apache-2.0, Maven Central; Kotlin/Compose) using AGSL `RuntimeShader` refractive glass on API 33+ | G2 continuous corners via `mochi-compose` / Compose `Shape` | iOS-matched Compose spring physics (`mochi-compose` / `spring(...)`) honoring animator duration scale | Electron, Flutter, React Native, WebView shells; per-item `RuntimeShader` inside `LazyColumn` / `LazyRow` | Non-shader translucent tinted surfaces (`Android < API 33`, `minSdk 24`–`32`) and reduced-transparency/motion modes | **Yes** |
| **Windows** (`clients/windows/`) | WinUI 3 `XamlCompositionBrushBase` + Win2D `LiquidGlassBrush` custom composition effect brush | Composition rounded geometry / continuous superellipse path | WinUI 3 Composition / `SpringVector3NaturalMotionAnimation` honoring Windows animations setting | Electron, Flutter, React Native, WebView shells; per-item Win2D refractive effect brushes in virtualized `ListView` / `ItemsRepeater` | Native WinUI 3 Acrylic / layered translucent tinted brush under reduced transparency, battery saver, low power, or unsupported composition | **Yes** |
| **Linux** (`clients/linux/`) | GTK4 / GSK `gsk::BlurNode` native scene-graph rendering (Tier 1/2 static chrome only) | `gsk::PathBuilder` G2 continuous squircle | `AdwSpringAnimation` / GTK4 frame-clock animations honoring `gtk-enable-animations` | **Deprecated `GskGLShader`**, **heavy `wgpu` rendering backends** in GTK4 UI layer, per-item `gsk::BlurNode` in scrolling lists, Electron, Flutter, React Native, WebView shells | Flat translucent CSS surfaces + hairline borders on software renderers (`llvmpipe` / Cairo fallback) or reduced-transparency/motion preferences | **Yes** |
| **Web** (`clients/web/`) | Zero-CDN inline SVG `feDisplacementMap` refraction filter layered with CSS `backdrop-filter` / `-webkit-backdrop-filter` (`--glass-bg`, `--glass-bg-elevated`, `--glass-blur`, `--chat-glass-blur`) | CSS `border-radius` + SVG clip-path / superellipse mask where needed | CSS transitions / Web Animations API honoring `prefers-reduced-motion` | External CDN assets/fonts/scripts; per-row/per-bubble live `backdrop-filter` in scrolling timelines/channel lists; stacked heavy SVG displacement filters on mobile Safari | Standard CSS `backdrop-filter: blur(...)` or flat high-opacity solid/translucent surface (`prefers-reduced-transparency`, mobile Safari, non-Chromium SVG displacement gaps) | **Yes** |

---

## 5. Implementation PR Checklist

PRs implementing or changing Liquid Glass materials on any client MUST confirm:

- [ ] Target surfaces match Section 2 classifications (Tier 1/2 shaders only on static floating chrome / on-demand overlays; **zero** per-item live shaders on scrolling rows).
- [ ] Light and Dark appearance tokens preserve `1 pt` hairline borders, `0.75 pt` top specular highlight where applicable, Light-only ambient shadows, and contrast-safe self-ID accent (Dark cyan / Light `#0070B8`).
- [ ] All relevant Section 3 fallbacks (older OS, reduced transparency, reduced motion, low power, software renderer, mobile Safari) are implemented and tested.
- [ ] Approved native-SDK primitives from Section 4 are used with zero prohibited APIs (`GskGLShader`, `wgpu` in GTK4 UI, external Web CDNs, or Electron/Flutter/React Native/WebView shells).
