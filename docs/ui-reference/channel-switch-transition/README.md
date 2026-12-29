# Channel Switch Transition UI Reference (Apple-First Benchmark)

> **Source Benchmark**: `clients/apple/` (macOS 14+ / iOS 17+, SwiftUI + Liquid Glass with `.regularMaterial` fallback, synthetic demo data only).  
> **Linked Issue**: `#463`  
> **Cross-Platform Mandate**: Android (Jetpack Compose), Windows (WinUI 3), Linux (GTK4/libadwaita), and optional Web (TypeScript) MUST replicate the layout proportions, material layering, semantic colors, phase wording, and reduced-motion behavior recorded here per [`docs/UI_DESIGN_RULES.md`](../../UI_DESIGN_RULES.md) using their native UI SDKs (no Electron/Flutter/React Native/WebView shells).

---

## 1. Authoritative Apple Implementation Entrypoints

- **State Machine & Tokens**: `clients/apple/Sources/MumboCore/ChannelSwitchTransition.swift`
- **Leaf-Only Switch Store**: `clients/apple/Sources/MumboCore/MumboTelemetryStores.swift` (`MumboChannelSwitchStore`)
- **Transport Warm-Switch Seam**: `clients/apple/Sources/MumboCore/VoiceTransport.swift`, `clients/apple/Sources/MumboLiveKit/LiveKitVoiceTransport.swift`
- **Session Orchestration**: `clients/apple/Sources/MumboCore/MumboSessionStore.swift`
- **UI Components & Leaf Observers**: `clients/apple/Sources/MumboUI/ChannelSwitchTransitionView.swift` (`ChannelSwitchProgressBar`, `LiveChannelSwitchProgressBar`, `LiveChannelSwitchStatusCapsule`, `LiveChannelSwitchHeaderOverlay`, `LiveChannelSwitchRowIndicator`)
- **Sidebar Row Integration**: `clients/apple/Sources/MumboUI/ChannelTreeView.swift`
- **Voice Header Bar Integration**: `clients/apple/Sources/MumboUI/MumboRootView.swift`

---

## 2. Screenshots (Synthetic Demo Data — Light & Dark)

| State | Light Mode | Dark Mode |
| --- | :---: | :---: |
| Desktop Split — Idle | ![Idle Light](screenshots/channel-switch-idle-light.png) | ![Idle Dark](screenshots/channel-switch-idle-dark.png) |
| Desktop Split — `requestingToken` (`15%`, `Preparing…`) | ![Preparing Light](screenshots/channel-switch-requesting-token-light.png) | ![Preparing Dark](screenshots/channel-switch-requesting-token-dark.png) |
| Desktop Split — `connectingMedia` (`55%`, `Connecting…`) | ![Connecting Light](screenshots/channel-switch-connecting-media-light.png) | ![Connecting Dark](screenshots/channel-switch-connecting-media-dark.png) |
| Desktop Split — `finalizing` (`90%`, `Finalizing…`) | ![Finalizing Light](screenshots/channel-switch-finalizing-light.png) | ![Finalizing Dark](screenshots/channel-switch-finalizing-dark.png) |
| Desktop Split — `failed` (Redacted + Retry/Dismiss) | ![Failed Light](screenshots/channel-switch-failed-light.png) | ![Failed Dark](screenshots/channel-switch-failed-dark.png) |
| Compact Header — `connectingMedia` (`55%`) | ![Compact Connecting Light](screenshots/channel-switch-compact-connecting-light.png) | ![Compact Connecting Dark](screenshots/channel-switch-compact-connecting-dark.png) |
| Compact Header — `failed` | ![Compact Failed Light](screenshots/channel-switch-compact-failed-light.png) | ![Compact Failed Dark](screenshots/channel-switch-compact-failed-dark.png) |

> All screenshots are rendered via macOS `NSWindow` + `NSHostingView` and WindowServer-composited `screencapture` (preserving true Liquid Glass translucency) from real `MumboUI` components using strictly synthetic demo names (`Lobby`, `Studio A`, `Voice Lounge`). Zero real hostnames, tokens, credentials, or PII appear in any image.

---

## 3. Layout Metrics & Design Tokens

| Component / Token | Value | Notes |
| --- | --- | --- |
| `progressBarHeight` | `2.5 pt` | Hairline capsule overlaid along bottom edge of `activeChannelVoiceBar` (`2 pt`–`3 pt` range), fill rendered via GPU-composited `.scaleEffect(x: progress, y: 1.0, anchor: .leading)` (zero `GeometryReader`, zero animated `.frame(width:)`, zero `.mask()`) |
| `progressTrackOpacityLight` | `0.10` | `Color.primary` track behind fill in Light mode |
| `progressTrackOpacityDark` | `0.16` | `Color.primary` track behind fill in Dark mode |
| `shimmerWidthFraction` | `0.32` | Leading gradient highlight span across fill `UnitPoint`s (`0.0` → `1.32`, disabled under Reduce Motion) |
| `shimmerPeakOpacity` | `0.55` | White gradient peak inside clipped fill capsule (disabled under Reduce Motion) |
| `capsuleCornerRadius` | `12 pt` (continuous) | Uses `GlassEffectModifier` (Liquid Glass on OS 26+, `.regularMaterial` + `1 pt` `primary@0.08` border fallback) |
| `capsulePaddingHorizontal` | `10 pt` | Horizontal inset inside `ChannelSwitchStatusCapsule` |
| `capsulePaddingVertical` | `5 pt` | Vertical inset inside `ChannelSwitchStatusCapsule` |
| `capsuleSpacing` | `6 pt` | Spacing between ring/icon, channel display name, phase label, and percentage/actions |
| `rowSpinnerSize` | `13 × 13 pt` | Trailing inline indicator on target `ChannelRowView` and leading icon in status capsule |
| `rowSpinnerLineWidth` | `1.75 pt` | Stroke width with `.round` line cap |
| `rowHighlightCornerRadius` | `12 pt` (macOS) / `13 pt` (iOS) | Matches `TintedGlassRowModifier.defaultCornerRadius` |

### Semantic Colors & Typography

| State | Progress Bar Fill | Row Icon & Name | Status Capsule Accent |
| --- | --- | --- | --- |
| `.idle` | Hidden (`opacity: 0`) | Active: `.green`; Inactive: `.secondary` / `.primary` | Hidden |
| `.switching` | `Color.accentColor` | Target row: `Color.accentColor` + tinted glass row highlight | `ChannelRowSwitchingIndicator` + `.caption.weight(.semibold)` display name + `.caption` `.secondary` phase label + `.caption2.monospacedDigit()` percent |
| `.failed` | `.orange` | Active room retains `.green` | `exclamationmark.triangle.fill` (`.orange`) + `.caption.weight(.medium)` redacted message + `.mini` bordered `Retry` button + `xmark` dismiss button |

---

## 4. Animation Cadence & Reduced Motion Fallback

| Transition | Standard Motion | `@Environment(\.accessibilityReduceMotion) == true` |
| --- | --- | --- |
| Progress fill advance | `.spring(response: 0.42, dampingFraction: 0.92)` (`ChannelSwitchVisualTokens`) | `.easeInOut(duration: 0.16)` deterministic direct fill |
| Leading shimmer sweep | Linear `1.10 s` repeating `UnitPoint` sweep inside clipped GPU-scaled fill | **Disabled** (static solid fill) |
| Status capsule enter/exit | `.move(edge: .top).combined(with: .opacity)` | `.opacity` only |
| Row highlight tint | `.easeInOut(duration: 0.16)` | Instant state swap (`nil` animation) |
| Inline progress ring | Continuous rotation (`0.85 s` linear, `0.72` trim) | **Static** partial arc (`trim: 0...clamp(progress, 0.22, 0.88)`) anchored at `-90°` |

---

## 5. Interaction & State Machine

```mermaid
stateDiagram-v2
    [*] --> Idle
    Idle --> RequestingToken: Click / Join channel (gen += 1, 0ms optimistic highlight)
    RequestingToken --> ConnectingMedia: Join token received (progress 0.15 → 0.35 → 0.55, optional 0.78 midpoint)
    ConnectingMedia --> Finalizing: Warm switchChannel() succeeded (progress → 0.95)
    Finalizing --> Idle: Commit activeChannelID, settle 1.0 → idle, defer background refresh (~275 ms)
    RequestingToken --> RequestingToken: Superseding click B→C (cancel B, gen += 1, latest-wins)
    ConnectingMedia --> RequestingToken: Superseding click B→C (cancel B, gen += 1, latest-wins)
    Finalizing --> RequestingToken: Superseding click B→C (cancel B, gen += 1, latest-wins)
    RequestingToken --> Failed: Network / 409 E2EE conflict (redacted)
    ConnectingMedia --> Failed: Media / transport failure (source room preserved if connected)
    RequestingToken --> Idle: User password prompt (403/401) or Leave/Disconnect
    Failed --> RequestingToken: Retry button
    Failed --> Idle: Dismiss (xmark)
```

### Key UX & Safety Rules

1. **0ms Optimistic Feedback & Leaf Store Isolation**: Clicking a channel immediately updates `MumboChannelSwitchStore.transition` (exposed via `store.channelSwitchStore` and read-only `store.channelSwitchTransition`) to `.switching(.requestingToken, progress: 0.15)` before `requestJoinToken` suspends. Switch milestones emit **0** `MumboSessionStore.objectWillChange` notifications; only leaf `@ObservedObject` views (`LiveChannelSwitchHeaderOverlay`, `LiveChannelSwitchProgressBar`, `LiveChannelSwitchStatusCapsule`, `LiveChannelSwitchRowIndicator`) and a scroll-safe flat target-row tint re-evaluate.
2. **Coarse Phase Milestones**: Media handoff replaces the former 10× `110 ms` tick storm with coarse phase milestones (`0.15` → `0.35` on token receipt → `0.55` on media connect → optional single `0.78` midpoint after `250 ms` if still in flight → `0.95` finalizing → `1.0` / `.idle`).
3. **Never Expose Raw `roomName`**: Status capsule, VoiceOver labels, and `MumboConnectionBadge` always display the human-readable channel `name` (e.g., `Studio A`), never raw LiveKit room slugs (`mumbo-studio-a`).
4. **Latest-Wins Superseding Clicks**: Channel rows remain tappable and `Join Voice` stays enabled for *other* channels during an in-flight switch (disabled only when targeting the exact channel already switching or when coarse `isLoading` is active).
5. **Continuity on Warm Switch & Failure**: During a warm same-server switch, `activeChannelID` remains on the source channel until the destination connects; transient `.disconnected` callbacks do not clear it, and failures leave the user connected to the source room.
6. **Security & Redaction**: `failureMessage` and accessibility strings pass through `MumboClientError.redactSecrets` + JWT pattern scrubbing and are capped at `240` characters (single line). Same-server warm switches synchronously zeroize the prior room's E2EE keys before connecting the new room unless a distinct key was staged.
7. **Deferred Generation-Guarded Refresh**: Post-connect HTTP refreshes (`refreshChannelsAndPresence(silent: true)`, `refreshChannelLiveStreams`, `refreshChannelReadCursors`, `refreshDirectReadCursor`, `refreshDirectConversations`) wait for `postJoinBackgroundRefreshDelay` (default `275 ms`, configurable `250–300 ms`) so secondary requests never contend with the first post-join render frame or chat history mount. Superseded switches or `disconnectFromServer()` cancel the pending task before any HTTP request is issued.
8. **Equality-Guarded State Writes**: `performJoinChannel`, `refreshChannelsAndPresence`, `syncE2EEFromTransport`, `syncMediaFromTransport`, and `updateServerParticipants` skip redundant `@Published` assignments when incoming values equal current state.

---

## 6. Accessibility / VoiceOver Contract

- `ChannelSwitchProgressBar`: `accessibilityLabel("Channel switch progress")`, `accessibilityValue("<N> percent")`, hidden from VoiceOver while `.idle`.
- `ChannelSwitchStatusCapsule`: combined summary `"<Phase label> to <Channel Display Name>"` or `"Channel switch to <Channel Display Name> failed: <redacted reason>"`; Retry button `"Retry switching channel"`; Dismiss button `"Dismiss channel switch error"`.
- `ChannelRowSwitchingIndicator`: `accessibilityLabel("Switching channel")`, `accessibilityValue("<N> percent")`.
