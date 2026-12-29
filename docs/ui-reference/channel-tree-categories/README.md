# Channel Tree Categories & Non-Enterable Node Reference (Apple-First Benchmark)

> **Source Benchmark**: `clients/apple/` (macOS 14+ / iOS 17+, SwiftUI + Liquid Glass with `.regularMaterial` fallback, synthetic demo data only).  
> **Linked Issue**: `#754`  
> **Cross-Platform Mandate**: Windows (`#755`), Linux (`#756`), Android (`#757`), and Web (`#758`) MUST replicate the 4-state visual hierarchy, flat recessed non-enterable styling, expand-on-click category behavior, double-click join gating, and context menu visibility recorded here per [`docs/UI_DESIGN_RULES.md`](../../UI_DESIGN_RULES.md) using their native UI SDKs.

---

## 1. Authoritative Apple Implementation Entrypoints

- **Model Presentation Classification**: `clients/apple/Sources/MumboCore/Models.swift`
  - `MumboChannelPresentationKind` (`.channel`, `.passwordChannel`, `.categoryFolder`, `.restrictedChannel`)
  - `MumboChannel.isEnterable`, `MumboChannel.presentationKind(hasChildren:)`
  - `MumboChannelNode.isEnterable`, `MumboChannelNode.presentationKind`
- **Sidebar Tokens, Tap Gating & Row Rendering**: `clients/apple/Sources/MumboUI/ChannelTreeView.swift`
  - `MumboChannelRowPresentation` (`resolve(for:isCollapsed:)`, `resolveTap(kind:lastTapUptime:now:doubleClickInterval:)`)
  - `MumboChannelRowTapAction` (`.select`, `.selectAndJoin`, `.toggleCollapse`)
  - `ChannelRowSurfaceModifier`, `ChannelRowView`
- **Unit Tests**: `clients/apple/Tests/MumboUITests/ChannelTreeCategoryPresentationTests.swift`

---

## 2. Screenshots (Synthetic Demo Data — Light & Dark)

| Appearance | Focused Active-Key WindowServer Capture (`2200 × 1640` px) |
| --- | :---: |
| Light (`aqua`) | ![Channel Tree Categories Light](screenshots/channel-tree-categories-light.png) |
| Dark (`darkAqua`) | ![Channel Tree Categories Dark](screenshots/channel-tree-categories-dark.png) |

### Capture Provenance & Parity Check (`#787`)

- **Real `MumboApp` Scene**: `WindowGroup(Mumbo)/ChannelTreeView(categories)` (staged `MumboUIReferenceCapture.app`, `host_macos=27.3.1`, `linked_sdk=27.3`, `sdk_build=26C57`, `macOS Version 27.3.1 (Build 26C91)`, arm64).
- **Reproducible Command**: `scripts/capture-macos-ui-reference.sh --scenario sidebar-categories --scheme both --backdrop gradient --out-dir /tmp/mumbo-real-captures`
- **Active / Key Focus Assertion**: Verified `NSApp.isActive == true && window.isKeyWindow == true` immediately before and after capture:
  - Light capture: `windowNumber=31480`, `appIsActive=true`, `windowIsKey=true`, `945369` B
  - Dark capture: `windowNumber=31495`, `appIsActive=true`, `windowIsKey=true`, `908073` B
- **Capture Method**: `/usr/sbin/screencapture -x -o -l <windowNumber>` via real WindowServer composition (`--backdrop gradient`, zero offscreen `cacheDisplay` or `ImageRenderer` fallback).
- **Layout & Control-Placement Parity Check**: Visually inspected Light & Dark PNGs — active full-color red/yellow/green traffic lights, unclipped `Deafen | Mute | Leave` Liquid Glass pill, `Maya` green talking glow and `Leo` muted icon inside `#Lobby` (`2/24`), `#Studio A` orange password lock, flat recessed `Voice Lounges` / `Events` category folders, flat recessed `Mod Log` / `Staff Only` restricted channels (`lock.slash`), and clean connected chat timeline.
- **Data Hygiene**: 100% synthetic demo names (`Mumbo HQ`, `Lobby`, `Maya`, `Leo`, `Studio A`, `Voice Lounges`, `Chill Chat`, `Sam`, `Scrim Room`, `Events`, `Town Hall`, `Mod Log`, `Staff Only`, `Alex`, `Pat`, `Bob`). Zero real hostnames, tokens, credentials, stream keys, local paths, or PII.

---

## 3. Derived 4-State Presentation Matrix

No new server-side `category` / `folder` schema entity is needed. Every client derives the presentation role from existing channel ACL permissions (`myPermissions?.enter`), password flag (`hasPassword`), and child presence (`!node.children.isEmpty`):

| `MumboChannelPresentationKind` | Condition | Leading SF Symbol | Title Typography & Color | Row Surface (Unselected) | Trailing Lock Badge | Resting Opacity | Top Padding |
| --- | --- | --- | --- | --- | --- | --- | --- |
| `.channel` | `enter != false`, `!hasPassword` | `number` (`#`), `.semibold` | `fontSize` (`13pt` macOS / `16pt` iOS), `.medium`, `.primary` (`.green` if active) | Liquid Glass row pill (`TintedGlassRowModifier`) | None | `1.0` | `0 pt` |
| `.passwordChannel` | `enter != false`, `hasPassword` | `number` (`#`), `.semibold` | `fontSize`, `.medium`, `.primary` (`.green` if active) | Liquid Glass row pill (`TintedGlassRowModifier`) | `lock.fill` (`.orange`, `10pt`) | `1.0` | `0 pt` |
| `.categoryFolder` | `enter == false` AND `hasChildren` | `folder` (expanded) / `folder.fill` (collapsed), `.medium`, `-0.5pt` | `fontSize - 0.5pt` (`12.5pt` macOS / `15.5pt` iOS), `.semibold`, `.secondary` (`.green` if active) | **Flat / transparent** (pill shown only when selected/active/drop-targeted) | **None** (no red `lock.slash.fill`) | `1.0` | `2 pt` |
| `.restrictedChannel` | `enter == false` AND `!hasChildren` | `lock.slash`, `.medium`, `-0.5pt`, `.secondary@0.76` | `fontSize`, `.regular`, `.secondary` (`.green` if active) | **Flat / transparent** (pill shown only when selected/active/drop-targeted) | **None** (single calm leading icon) | `0.78` | `0 pt` |

> **Scroll-Performance Red Line:** Unselected `.categoryFolder` and `.restrictedChannel` rows intentionally omit `TintedGlassRowModifier` so they remain flat, recessed, and zero-shader inside scrolling sidebars, keeping enterable channels visually prominent.

---

## 4. Interaction & Context Menu Contract

| `MumboChannelPresentationKind` | Single Click | Double Click | `Join Channel` / `Rejoin Channel` Context Menu | Other Context Menu Items |
| --- | --- | --- | --- | --- |
| `.channel` | Select (`0ms`) | Select + Join | Shown | Preserved |
| `.passwordChannel` | Select (`0ms`) | Select + Join | Shown | Preserved |
| `.categoryFolder` | **Toggle expand / collapse** | **Toggle expand / collapse** (never joins) | **Hidden** | `Channel Info…`, `Pin`/`Unpin`, `Hide`/`Unhide`, `Edit Channel…`, `Roles & ACL…`, `E2EE Settings…`, `Create Sub-channel`, `Copy Channel Invite Link`, `Delete Channel` preserved |
| `.restrictedChannel` | Select (inspect) | Select only (**never joins**) | **Hidden** | Same viewing & management items preserved |

### Edge Cases

- **Missing permissions (`myPermissions == nil`)**: Treated as enterable (`lockState != .restricted`) to prevent false lockouts.
- **Restricted + password-protected**: `restricted` takes precedence over `passwordProtected` (matching `MumboChannel.lockState`).
- **Hidden rows**: Effective opacity is `min(restingRowOpacity, 0.55)`.
- **Active voice edge case**: If the caller is already connected to a channel whose ACL subsequently revokes `enter`, `.green` active foreground tint and `Go Live…` menu guard remain intact while `Rejoin Channel` is hidden.
- **Drag-and-drop moderation**: Existing `dropDestination` behavior is preserved for moderator move workflows.

---

## 5. Accessibility Contract

- `.categoryFolder`: Collapse chevron keeps `"Expand <name>"` / `"Collapse <name>"`; leading folder icon carries label `"Category folder"`; row help text `"Category folder — click to expand/collapse"`.
- `.restrictedChannel`: Leading `lock.slash` icon carries label `"Restricted channel"` and help text `"Restricted: enter permission denied"`.
- `.channel` / `.passwordChannel`: Existing labels preserved (`"Password required"` on trailing orange lock icon).
