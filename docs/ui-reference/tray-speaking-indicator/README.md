# Tray Speaking Indicator — Apple-First Benchmark Reference

> **Source baseline:** `clients/apple/Sources/MumboCore/TrayStatus.swift`, `clients/apple/Sources/MumboApp/MumboTrayIconRenderer.swift`, and `clients/apple/Sources/MumboApp/MumboApp.swift` (macOS 14+ `NSStatusItem` / AppKit).
> **Related Issues:** `#999` (Apple macOS menu bar speaking silhouette & live telemetry fix), `#532` (NeoMumble Chrome v3 `MumboTalkingAvatarStyle`), `#698` (iOS/iPadOS installable app with background voice and CallKit — OS-chrome N/A for menu bar tray).
> **Cross-platform rule:** Windows, Linux, Android, and Web replicate this 5-state indicator on their native OS/browser surfaces per [`docs/UI_DESIGN_RULES.md`](../../UI_DESIGN_RULES.md), keeping the same precedence, semantic colors, person silhouette, and color-blind-safe slash badges.

---

## 1. Canonical 5-State Token Table

Strict precedence order: **`deafened` > `muted` > `talking` > `idle` > `disconnected`**.

| Precedence | `MumboTrayIconState` | Base Symbol | Semantic Color (sRGB) | Template Rendering | Glow / Button Alpha | Bottom-Right Badge (`MumboTrayIconBadge`) | VoiceOver `accessibilityLabel` |
| :---: | --- | --- | --- | :---: | --- | --- | --- |
| 1 | `.deafened` (local or server) | `person.fill` | `#FF3B30` (`red`) | `false` | No glow / `alpha = 1.0` | `.deafened` (`speaker.slash.fill`) | `Mumbo — Deafened` |
| 2 | `.muted` (local or server) | `person.fill` | `#FF9500` (`orange`) | `false` | No glow / `alpha = 1.0` | `.muted` (`mic.slash.fill`) | `Mumbo — Muted` |
| 3 | `.talking` (local post-VAD/PTT only) | `person.fill` | `#34C759` (`green`) | `false` | Soft green outer glow / `alpha = 1.0` | `.none` | `Mumbo — Talking` |
| 4 | `.idle` (online, silent) | `person.fill` | Adaptive system foreground (`gray` descriptor) | `true` | No glow / `alpha = 1.0` | `.none` | `Mumbo — Connected` |
| 5 | `.disconnected` (offline) | `person.fill` | Adaptive system foreground (`translucent` descriptor) | `true` | No glow / `alpha = 0.45` | `.none` | `Mumbo — Disconnected` |

---

## 2. Silhouette Geometry & Renderer Metrics (`MumboTrayIconRenderer`)

- **Shared benchmark:** Mirrors the bare `person.fill` silhouette in `ChannelTreeView.swift` (`MumboTalkingAvatarStyle`: `usesBarePlaceholder = true`, `silhouetteGlowOpacity = 0.72`, `glowRadius = 5.0`).
- **Canvas:** `22 × 22 pt` backing-scale-aware `NSImage(size:flipped:drawingHandler:)`, sized for `NSStatusItem.squareLength` so crisp `1×`/`2×`/`3×` rasterization occurs dynamically without downscaling or edge clipping.
- **Silhouette symbol:** `person.fill`, `12.5 pt` (`.semibold` default; `.bold` when Increase Contrast is enabled). Centered for `.talking`, `.idle`, and `.disconnected`; nudged by `(-1.0, +0.5) pt` in bottom-left coordinates for `.muted` and `.deafened` to balance the bottom-right badge.
- **Talking glow:** Drawn with `#34C759` `NSShadow` centered at `.zero`:
  - Outer bloom: `shadowBlurRadius = 3.2 pt` (scaled from `MumboTalkingAvatarStyle.glowRadius = 5.0 pt` so Gaussian decay finishes inside the `22 × 22 pt` canvas margin with zero clipping), `opacity = 0.72` (matches `MumboTalkingAvatarStyle.silhouetteGlowOpacity`; boosted to `0.88` under Increase Contrast).
  - Inner luminous halo: `shadowBlurRadius = 1.4 pt`, `opacity = 0.50` (`0.88` under Increase Contrast).
  - Crisp solid `#34C759` foreground silhouette drawn over both shadows.
- **Bottom-right badge:** `mic.slash.fill` (`.muted`) or `speaker.slash.fill` (`.deafened`), `8.0 pt` (`.bold` default; `.heavy` under Increase Contrast), centered near `(15.6, 6.2) pt` (clamped `>= 1.0 pt` inside canvas edges). Uses a CoreGraphics `.clear` blend-mode circular knockout moat (`1.2 pt` padding; `1.6 pt` under Increase Contrast) so the actual live Light/Dark menu bar wallpaper shows through with zero opaque halo box.
- **Disconnected alpha:** Rendered at full opaque black template pixels with `NSStatusBarButton.alphaValue = 0.45` (reset to `1.0` for all other states), preventing double-multiplied alpha (`0.45 × 0.45`) and ensuring reconnection restores crisp full contrast.

---

## 3. Light/Dark Appearance & Accessibility Rules

- **Light / Dark menu bars:**
  - `.idle` and `.disconnected` use `isTemplate = true` so AppKit adapts foreground ink automatically across Light, Dark, vibrant, and highlighted menu bar states.
  - `.talking`, `.muted`, and `.deafened` use `isTemplate = false` with canonical sRGB colors (`#34C759`, `#FF9500`, `#FF3B30`) and transparent `.clear` knockout separation behind slash badges.
- **Reduce Motion (`NSWorkspace.accessibilityDisplayShouldReduceMotion`):** Discrete 5-state icon only — zero pulsing timers, zero 30 Hz meter animations, zero animated icon transitions.
- **Increase Contrast (`NSWorkspace.accessibilityDisplayShouldIncreaseContrast`):** Uses `.bold` silhouette weight, `.heavy` badge weight, `0.88` speaking glow opacity, and `1.6 pt` badge knockout padding.
- **Differentiate Without Color (`accessibilityDisplayShouldDifferentiateWithoutColor`):** `.muted` (`mic.slash.fill`) and `.deafened` (`speaker.slash.fill`) always display distinct geometric slash badges, never relying on color alone.
- **Cache invalidation & lifecycle:** Rendered `NSImage` assets are cached by `(state, reduceMotion, increaseContrast)`. `MumboTrayIconRenderer` observes `NSWorkspace.shared.notificationCenter` for `NSWorkspace.accessibilityDisplayOptionsDidChangeNotification`, invalidates its cache, and triggers a forced icon redraw; the observer is removed in `MumboMacAppDelegate.cleanupUIAndDebugResources()` on termination.

---

## 4. Telemetry Isolation & Open `NSMenu` Interaction Logic

- **Identity resolution (`MumboSessionStore.localTrayParticipantID`):** Trimmed non-empty `liveParticipants.first(where: { $0.isSelf })?.id`, falling back to `effectiveLocalIdentity`, failing closed to `nil`.
- **Speaking gate (`MumboSessionStore.canLocalTraySpeak`):** `isVoiceActive && !isMuted && !isDeafened && !isServerMuted && !isServerDeafened`.
- **Leaf telemetry subscription (`MumboMacAppDelegate.bind`):** Subscribes exclusively to `store.audioTelemetry.$speakingParticipantIDs`, projects strictly to raw local speaking `Bool` (`localID.map { speakingIDs.contains($0) } ?? false`), applies `.removeDuplicates()`, delivers on `DispatchQueue.main`, and checks `store.canLocalTraySpeak` inside `.sink` (not inside `.map`) so unmuting while already speaking cannot leave `.removeDuplicates()` holding a stale `false` that gets stuck green.
- **Zero churn:** Never subscribes to `audioTelemetry.objectWillChange`, `localAudioLevel`, `localInputMonitorLevel`, `loopbackAudioLevel`, or `participantAudioLevels`, and never redraws for remote-only speakers.
- **Persistent `NSMenu` (`NSMenuDelegate`):** One `NSMenu` instance stays assigned to `statusItem.menu` for the lifetime of the status item. Speaking transitions (`idle <-> talking`) update `button.image`, `button.alphaValue`, `button.toolTip`, and the disabled status-line header item title in place without replacing `statusItem.menu`. Structural item changes arriving while the menu is open (`menuWillOpen(_:)`) are deferred until `menuDidClose(_:)`; pending refreshes prior to open are applied in `menuNeedsUpdate(_:)`.

---

## 5. Cross-Platform Native Surface Mapping

| Platform | Native Surface | Replication Notes |
| --- | --- | --- |
| **macOS** *(benchmark)* | `NSStatusItem` / `NSStatusBarButton` + persistent `NSMenu` | Implemented by `#999` (`TrayStatus.swift`, `MumboTrayIconRenderer.swift`, `MumboApp.swift`). |
| **Windows** | WinUI 3 notification area / system tray icon | Replicate the 5-state `person` silhouette, `#34C759` soft outer glow, `#FF9500` mute + `#FF3B30` deafen bottom-right slash badges, Light/Dark adaptive neutral ink, `0.45` disconnected alpha, and in-place menu header updates without tearing down an open tray menu. |
| **Linux** | GTK4 StatusNotifierItem / AppIndicator tray icon | Same 5-state silhouette, colors, glow, badges, and alpha as symbolic/ARGB tray pixbufs; update tooltip/status header in place without recreating an active menu. |
| **Android** | Ongoing call Foreground Service notification / compact status icon | Narrow OS-chrome boundary per `docs/UI_DESIGN_RULES.md`: reflect active state precedence, semantic accent (`#34C759`/`#FF9500`/`#FF3B30`), and accessible status text in the ongoing notification and compact status glyph. |
| **Web** | Favicon / tab speaking indicator & document title / in-app status badge | Generate crisp SVG/canvas favicon variants for all 5 states with matching hex tokens, `0.45` disconnected opacity, slash badges, and `prefers-reduced-motion` / `prefers-contrast` support; never animate at 30 Hz. |
| **iOS / iPadOS** | **OS-chrome N/A** (no persistent menu bar tray surface) | Tracked separately under open Issue `#698` (*`feat(apple): ship an installable iOS app with background voice and CallKit`*). |

---

## 6. Capture Provenance & Follow-Up

- **Status:** No `NSStatusItem` PNG captures are archived in this PR.
- **Reason (per `docs/UI_DESIGN_RULES.md`):** Real macOS menu bar baselines must be cropped from a running `MumboApp` `.app` bundle's live `NSStatusItem` on Light and Dark menu bars via `/usr/sbin/screencapture` (dummy showcase apps, fake chrome, and silent offscreen `cacheDisplay` / `ImageRenderer` substitutes are forbidden). Adding synthetic 5-state menu bar hooks requires extending `clients/apple/Sources/MumboApp/MumboReferenceCaptureMode.swift`, which is outside Issue `#999`'s strict file scope.
- **Follow-up required:** Track a dedicated capture follow-up Issue to add a synthetic 5-state tray scenario to `MumboReferenceCaptureMode.swift` and capture real Light/Dark `NSStatusItem` menu bar crops (with `sw_vers`, linked SDK provenance, and exact `screencapture` command recorded here).
