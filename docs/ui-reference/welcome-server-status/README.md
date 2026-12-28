# Welcome Hub Live Pre-Connect Server Online User Counts (Apple-First Benchmark)

> **Source Benchmark**: `clients/apple/` (macOS 14+ / iOS 17+, SwiftUI + Liquid Glass / `.regularMaterial` fallback, 100% synthetic demo data only).
> **Linked Issue**: `#903` (Backend contract: `GET /api/v1/status` in [`protocol/openapi.yaml`](../../../protocol/openapi.yaml)).
> **Parent Layout Baseline**: [`docs/ui-reference/apple-native-parity/README.md`](../apple-native-parity/README.md) (`macos-612-welcome-light.png` / `macos-612-welcome-dark.png`, captured from focused active-key `WelcomeView`). Dedicated pill-state macOS screenshots are outside `#903`'s strict scope and should be captured via the real `MumboApp` `.app` bundle when screenshot baselines are refreshed.
> **Cross-Platform Mandate**: Windows (WinUI 3), Linux (GTK4/libadwaita), Android (Jetpack Compose), and Web (TypeScript) MUST faithfully replicate the online user count pill, visibility rules, `30 s` foreground refresh lifecycle, and `/api/v1/status` + `404` `/healthz` fallback contract using their native UI SDKs per [`docs/UI_DESIGN_RULES.md`](../../UI_DESIGN_RULES.md) and [`ADR-0002`](../../adr/0002-native-client-sdks.md).

---

## 1. Authoritative Apple Entrypoints

- `clients/apple/Sources/MumboCore/Models.swift` — `MumboPublicStatus.formattedOnlineUsersBadge` & `formattedOnlineUsersAccessibilityLabel` (existing `isFull` unchanged).
- `clients/apple/Sources/MumboUI/FavouriteServerListView.swift` — `FavouriteServerProbeViewModel` (non-colliding `bookmark:<uuid>` / `recent:<id>` namespace keys, canonical URL deduplication, monotonic generation guards), `ServerStatusLocalization`, `ServerOnlineUsersPill`, and `FavouriteServerRowView`.
- `clients/apple/Sources/MumboUI/WelcomeView.swift` — `WelcomeHubState` (`quickPublicStatus`, `checkLatency(using:)` with `404` fallback to `GET /healthz`, `30 s` foreground periodic auto-refresh coordinator, `#if os(macOS) && DEBUG` capture stub preserved), `WelcomeSidebarContent.savedBookmarkRow(_:)`, `WelcomeDetailToolbarContent`, `WelcomeDetailContent.bookmarkCard(_:)`, `WelcomeCompactScrollView`, `WelcomeRecentSection.recentRow(_:)`, and `WelcomeQuickConnectCard`.
- `clients/apple/Sources/MumboUI/Resources/Localizable.xcstrings` — `en` / `zh-Hans` strings (`"%lld online"`, `"%lld of %lld online"`, `"Refresh Ping"`, `"Refresh server ping"`).
- `clients/apple/Tests/MumboUITests/WelcomeServerUserCountTests.swift` — Offline unit tests covering formatting, `0` vs `nil` vs full-capacity states, non-colliding keying, URL deduplication, `404` `/healthz` fallback, stale-response isolation, and `30 s` refresh lifecycle gating.

---

## 2. Design Tokens (`ServerOnlineUsersPill`)

The online user count pill is a **scroll-safe flat tinted capsule** (or inline unboxed row badge in `FavouriteServerRowView`). Heavy refractive/blur shaders are **forbidden** on scrolling server rows per [`docs/ui-reference/liquid-glass-materials/README.md`](../liquid-glass-materials/README.md).

| Token | Normal (`isFull == false`) | Full Capacity (`isFull == true`) | Omitted (`activeUsers == nil`) |
| --- | --- | --- | --- |
| Icon | `person.2.fill` | `person.2.fill` | Not rendered |
| Numerals | `.monospacedDigit()`, `.regular` weight | `.monospacedDigit()`, `.semibold` weight | Not rendered |
| Foreground color | `.secondary` | `.red` | Not rendered |
| Pill fill (when `showCapsuleBackground == true`) | `.secondary.opacity(0.10)` (`Capsule`) | `.red.opacity(0.14)` (`Capsule`) | Not rendered |
| Pill padding | `6 pt` H × `2 pt` V | `6 pt` H × `2 pt` V | Not rendered |
| Wrapping | `.fixedSize(horizontal: true, vertical: false)` | `.fixedSize(horizontal: true, vertical: false)` | Not rendered |
| VoiceOver grouping | `.accessibilityElement(children: .ignore)` | `.accessibilityElement(children: .ignore)` | Not rendered |

### Localized Accessibility Labels (`en` / `zh-Hans`)

| `active_users` | `max_users` | Badge Text | `en` Accessibility Label | `zh-Hans` Accessibility Label |
| --- | --- | --- | --- | --- |
| `nil` | `nil` or `> 0` | *(omitted)* | *(omitted)* | *(omitted)* |
| `0` | `nil` or `0` | `"0"` | `"0 online"` | `"0 人在线"` |
| `1` | `nil` or `0` | `"1"` | `"1 online"` | `"1 人在线"` |
| `8` | `nil` or `0` | `"8"` | `"8 online"` | `"8 人在线"` |
| `0` | `64` | `"0/64"` | `"0 of 64 online"` | `"0/64 人在线"` |
| `64` | `64` | `"64/64"` *(red, semibold)* | `"64 of 64 online"` | `"64/64 人在线"` |

---

## 3. Layout Metrics Across All Surfaces (Synthetic Examples)

| Surface | Placement | RTT + Pill Spacing | Icon / Text Size | Capsule Background | Probing / Offline States |
| --- | --- | --- | --- | --- | --- |
| `WelcomeSidebarContent.savedBookmarkRow(_:)` (macOS & regular iPadOS, `210..290 pt` sidebar) | Second line beneath bookmark name (keeps long names legible in narrow sidebars) | `6 pt` between `12 ms` and pill | `8.5 pt` icon / `10 pt` text | Yes | Status dot reflects probing/online/offline; subtitle omitted when no probe result |
| `WelcomeDetailContent.bookmarkCard(_:)` (macOS & regular iPadOS) | Trailing cluster before `chevron.right` (`[pill] 12 ms >`) | `8 pt` between pill and `12 ms` (green) | `9.5 pt` icon / `11 pt` text | Yes | Small spinner only on initial probe (`isProbing && probe == nil`); `"Offline"` (red) on failure |
| `WelcomeRecentSection.recentRow(_:)` (macOS, regular iPadOS, compact iOS/iPadOS) | Trailing cluster before `chevron.right` (`[pill] 24 ms >`) | `6 pt` between pill and `24 ms` (secondary) | `9 pt` icon / `11 pt` text | Yes | Small spinner only on initial probe (`isProbing && probe == nil`); `"Offline"` (red) on failure; refresh button (`arrow.clockwise`) in section header |
| `WelcomeQuickConnectCard` header (macOS, regular iPadOS, compact iOS/iPadOS) | Trailing header cluster (`[pill] ✓ 12 ms`) | `8 pt` between pill and RTT | `9.5 pt` icon / `11 pt` text | Yes | `"Unreachable"` (red) on failure; pill omitted on `404` `/healthz` fallback or `activeUsers == nil` |
| `FavouriteServerRowView` (sheet / compact list) | Trailing metadata row beneath RTT | Inline (`2 pt` icon-to-text spacing) | `9 pt` icon / `11 pt` (macOS) or `13 pt` (iOS) text | No (inline metadata) | `"…"` while probing, `"Offline"` (red) on failure |

Synthetic demo examples (RFC 2606 only):
- `https://demo.example.org` → `12 ms` + `8/64` (`"8 of 64 online"`)
- `https://lab.example.org` → `24 ms` + `3/64` (`"3 of 64 online"`)
- `https://quiet.example.invalid` → `18 ms` + `0` (`"0 online"`)
- `https://private.example.invalid` → `15 ms` *(count pill omitted because `active_users` is absent)*
- `https://full.example.invalid` → `22 ms` + `16/16` *(red pill, semibold, `"16 of 16 online"`)*

---

## 4. `0` vs `nil` vs Full-Capacity Rules

1. **Never fabricate `"0"`:** When `active_users` is omitted (`nil`, e.g., `MUMBO_STATUS_EXPOSE_COUNTS=false` or `MUMBO_PUBLIC_STATS_ENABLED=false`), `formattedOnlineUsersBadge` and `formattedOnlineUsersAccessibilityLabel` MUST return `nil`, and the pill MUST be omitted entirely.
2. **Display real zero:** When `active_users == 0`, render `"0"` (when `max_users` is `nil` or `0`) or `"0/<max>"` (when `max_users > 0`).
3. **Full capacity (`isFull`):** `true` **only** when `max_users != nil && max_users > 0 && active_users >= max_users`. Unlimited servers (`max_users == 0` or `nil`) are never marked full.
4. **Silent background refresh:** When a server already has a cached probe result during a periodic refresh, keep displaying the existing RTT and count pill instead of replacing them with a spinner (`isProbing && probe == nil`). If the refresh fails, clear the cached status and show `"Offline"`.

---

## 5. Endpoint Contract, Key Isolation & Fallback

1. **Primary probe:** `GET /api/v1/status` (`Cache-Control: no-cache`, `Accept: application/json`, server responds with `Cache-Control: no-store` and `X-Content-Type-Options: nosniff`).
2. **Canonical URL normalization:** Lowercase scheme/host, strip default ports (`80`/`443`), trim trailing slashes, preserve non-default ports and reverse-proxy path prefixes, reject non-`http(s)` schemes / missing host / embedded userinfo, and strip query strings & fragments before probing.
3. **Quick Connect HTTP `404` fallback:** If `GET /api/v1/status` returns HTTP `404`, gracefully fall back to `GET /healthz`, keeping RTT populated and clearing `quickPublicStatus = nil` (count pill omitted). Other HTTP/network errors do NOT fall back to `/healthz`; they clear `quickLatencyMs` and `quickPublicStatus` and show `"Unreachable"`.
4. **Stale-response isolation:**
   - Changing `quickURLString` to a different canonical URL immediately cancels any in-flight Quick Connect probe and clears `quickLatencyMs`, `quickPublicStatus`, and `pingFailed`.
   - Monotonic generation counters discard any late responses arriving after cancellation, URL changes, or newer probes.
5. **Non-colliding probe keys:**
   - Saved bookmarks use `"bookmark:<uuid>"` (and preserve `UUID`-keyed `resultsByID`).
   - Recent servers use `"recent:<recent.id>"` (never calling `asBookmark()`, which generates random `UUID`s on every call).
   - Shared batch probes deduplicate identical canonical endpoints across saved bookmarks and recent servers into a single HTTP request and fan out results safely to every subscribed target whose generation still matches.

---

## 6. `30 s` Foreground Refresh Cadence & Cancellation

- **Interval:** `30 s` (`2 req/min` per distinct canonical endpoint, far below server `DefaultStatusRateLimitPerMin = 120`).
- **Starts only when ALL hold:**
  1. At least one Welcome Hub surface is visible (`sidebar`, `detail`, or `compact`).
  2. App/scene is active in the foreground (`scenePhase == .active`).
  3. Not currently connecting (`!store.isLoading`).
- **Strictly cancels on:**
  - `.onDisappear` of all mounted Welcome Hub surfaces (e.g., entering connected workspace or closing view).
  - Entering connecting state (`store.isLoading == true`).
  - Leaving foreground (`scenePhase != .active`).
- **Resuming foreground:** When transitioning from inactive back to active while still visible and disconnected, trigger one immediate deduplicated refresh and restart the `30 s` loop.
- **Manual Refresh:** Preserved on `.favourites` toolbar, exposed on `.recent` toolbar, and provided as a compact `arrow.clockwise` button in the `Recent Connections` header (covering compact iOS/iPadOS). Always refreshes both saved bookmarks and recent servers with canonical URL deduplication.
- **Split-view double-mount safety:** On macOS and regular-width iPadOS, `sidebar` and `detail` register distinct surface IDs so appearing together fires only one initial probe, and collapsing the sidebar does not prematurely cancel probes while `detail` remains visible.

---

## 7. Privacy & Audio Lifecycle Invariants

- Pre-connect probes (`GET /api/v1/status` and fallback `GET /healthz`) MUST NEVER:
  - send `Authorization` headers, cookies, embedded URL userinfo, or user identity;
  - mint a join token or open WebSocket/SSE connections;
  - display usernames, participant lists, or channel names;
  - activate microphone capture, audio engines, or LiveKit rooms.

---

## 8. Cross-Platform Native Replication Rules

Only the 5 narrow OS-chrome exceptions in [`docs/UI_DESIGN_RULES.md`](../../UI_DESIGN_RULES.md) apply; all other layout, visibility, refresh, and privacy rules match Apple:

| Platform | Native UI Stack | Pill Surface & Icon | Monospace Numerals | Foreground Lifecycle Gate |
| --- | --- | --- | --- | --- |
| **Windows** | WinUI 3 (`clients/windows/`) | Flat tinted `Border` (`CornerRadius="999"`), Segoe Fluent Icons group glyph (`\uE716` / people), `Opacity` `0.10` / `0.14` (red when full) | `FontFeature` / tabular numerals | Window visible + `Activated` + not connecting |
| **Linux** | GTK4 / libadwaita (`clients/linux/`) | CSS pill (`border-radius: 9999px`), `system-users-symbolic` icon, flat translucent tinted surface (no `gsk::BlurNode` / `GskGLShader` / `wgpu` on rows) | CSS `font-variant-numeric: tabular-nums` | Window mapped + active + not connecting |
| **Android** | Jetpack Compose (`clients/android/`) | `RoundedCornerShape(50)` flat tinted `Surface`, `Icons.Rounded.Group` / `People` (no AGSL `RuntimeShader` on scrolling rows) | `fontFeatureSettings = "tnum"` | `Lifecycle.State.RESUMED` + screen visible + not connecting |
| **Web** | TypeScript (`clients/web/`) | Zero-CDN inline SVG people icon + rounded pill (`border-radius: 9999px`), flat tinted background (no per-row `backdrop-filter`) | `font-variant-numeric: tabular-nums` | `document.visibilityState === "visible"` + view mounted + not connecting |

Every platform must implement:
1. `GET /api/v1/status` with `Cache-Control: no-cache` and graceful HTTP `404` fallback to `GET /healthz`.
2. Strict `active_users == nil` omission (never fabricating `"0"`).
3. Canonical URL deduplication and non-colliding saved vs. recent keys.
4. `30 s` foreground refresh with immediate cancellation on hide/background/connect.
5. Zero auth headers, tokens, identity, or microphone access during pre-connect probing.
