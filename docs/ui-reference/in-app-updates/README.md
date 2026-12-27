# In-App Client Updates Reference (Apple-First Benchmark)

> **Source Benchmark**: `clients/apple/` (macOS 14+ / iOS 17+, SwiftUI + Liquid Glass / `.regularMaterial` fallback, synthetic demo data only).
> **Linked Issue**: `#763` (Contract: `#762`, [`ADR 0007`](../../adr/0007-in-app-client-updates.md), [`protocol/update-manifest.schema.json`](../../../protocol/update-manifest.schema.json)).
> **Cross-Platform Mandate**: Downstream replications — Windows (`upd-4`), Linux (`upd-5`), Android (`upd-6`), and Web (`upd-7`) — MUST replicate the visual hierarchy, channel badge tokens, bounded scrollable release-notes container, SHA-256 verification states, active-voice deferral banner, and custom HTTPS mirror settings copy recorded here per [`docs/UI_DESIGN_RULES.md`](../../UI_DESIGN_RULES.md) using their native UI SDKs.

---

## 1. Authoritative Apple Implementation Entrypoints

- **Core Service, Validator & macOS Installer**: `clients/apple/Sources/MumboCore/AppUpdateService.swift`
  - `UpdateChannel` (`stable`, `preview`)
  - `SemanticVersion` (strict SemVer 2.0.0 parser & §11 comparator)
  - `UpdateManifest`, `UpdateArtifact`, `UpdateCheckResult`, `UpdateInstallState`
  - `AppUpdateManifestValidator` (reusing `VoiceModelValidation.isValidSHA256Hex` and `VoiceModelValidation.isValidHTTPSMirrorURL`)
  - `URLSessionAppUpdateTransport` (HTTPS-only redirect guard + byte cap)
  - `MacOSUpdateSwapPlanner` / `DefaultMacOSUpdateInstaller` (streaming SHA-256 via `MumboSHA256.hexDigest(ofFileAt:)`, `hdiutil`/`ditto`, `codesign --verify --deep --strict`, detached swap-and-relaunch script with rollback)
  - `AppUpdateService` (`@MainActor ObservableObject`)
- **Persisted Preferences**: `clients/apple/Sources/MumboCore/MumboPreferences.swift`
  - `autoCheckForUpdatesEnabled` (`Bool`, default `true`)
  - `updateChannel` (`UpdateChannel`, default `.stable`)
  - `customUpdateManifestURL` (`String`, default `""`, trimmed)
  - `skippedUpdateVersion` (`String?`, default `nil`)
  - `lastUpdateCheckTimestamp` (`TimeInterval?`, default `nil`)
- **UI Sheet & About Updates Section**: `clients/apple/Sources/MumboUI/UpdateSheetView.swift`
  - `UpdateSheetView` (Tier-2 overlay glass sheet)
  - `AboutUpdatesSettingsSection` (embedded inside `PreferencesView.aboutTab`)
  - `UpdateUIFormatting` & `UpdateChannelBadge`
- **App Integration & Menu Command**: `clients/apple/Sources/MumboApp/MumboApp.swift`
  - `CommandGroup(after: .appInfo)` → `"Check for Updates…"`
  - Deferred launch background check (respects `autoCheckForUpdatesEnabled` and `store.isVoiceActive`)
- **Localization**: `clients/apple/Sources/MumboUI/Resources/Localizable.xcstrings` (`en` + `zh-Hans`)
- **Offline Tests**:
  - `clients/apple/Tests/MumboCoreTests/AppUpdateServiceTests.swift`
  - `clients/apple/Tests/MumboUITests/UpdateSheetViewTests.swift`

---

## 2. Screenshots (Synthetic Demo Data — Light & Dark)

| State | Light (`aqua`) | Dark (`darkAqua`) |
| --- | :---: | :---: |
| Update Available (`0.1.0 → 0.2.0`, `Stable`) | ![Update Available Light](screenshots/update-available-light.png) | ![Update Available Dark](screenshots/update-available-dark.png) |
| Ready to Install (Active Voice Call Deferral) | ![Update Ready Active Call Light](screenshots/update-ready-active-call-light.png) | ![Update Ready Active Call Dark](screenshots/update-ready-active-call-dark.png) |

### Capture Provenance

- **macOS Version**: `macOS 27.3.1 (Build 26C91)` (arm64)
- **Active / Key Focus Assertion**: Captured via `MacReferenceScreenshotHarness` (`allowUnfocusedState: false`, default fail-closed guard enforcing `NSApp.isActive == true && window.isKeyWindow == true` immediately prior to capture; titled focusable `NSWindow` with `.titled, .closable, .fullSizeContentView`).
- **Capture Method**: `/usr/sbin/screencapture -x -o -l <windowID>` via real WindowServer composition (zero offscreen `cacheDisplay` or `ImageRenderer` fallback).
- **Files**:
  - `screenshots/update-available-light.png` (`119686 bytes`)
  - `screenshots/update-available-dark.png` (`429622 bytes`)
  - `screenshots/update-ready-active-call-light.png` (`94752 bytes`)
  - `screenshots/update-ready-active-call-dark.png` (`370510 bytes`)
- **Data Hygiene**: 100% synthetic demo data (`0.1.0 → 0.2.0`, `https://example.invalid/...`, synthetic SHA-256 `3333...`). Zero real hostnames, tokens, credentials, or PII.

---

## 3. Layout Metrics & Design Tokens

### `UpdateSheetView` (Tier-2 Overlay Modal / Sheet)

| Token | Value | Notes |
| --- | --- | --- |
| Sheet width (macOS) | `minWidth: 460pt`, `idealWidth: 480pt` | Native flexible full-width sheet on iOS |
| Sheet height (macOS) | `minHeight: 300pt`, `maxHeight: 560pt` | Content-fitted |
| Outer padding | `20pt` | All 4 sides |
| Vertical section spacing | `16pt` | Header / divider / body / divider / footer |
| Surface material (macOS) | `.regularMaterial` (Tier-2 overlay glass) | Scroll-safe; zero per-item scrolling shaders |
| Surface background (iOS) | `Color.secondarySystemBackground` | Matches native sheet hierarchy |
| Header app icon (`MumboLogoView`) | `52 × 52 pt` | Leading header slot |
| Header title | `.title3.weight(.semibold)` | `"Software Update"` |
| Version transition subtitle | `.caption.monospacedDigit()`, `.secondary` | `"0.1.0 → 0.2.0"` or `"Current version: 0.1.0"` |
| Release notes container | `minHeight: 88pt`, `maxHeight: 200pt`, corner radius `12pt` continuous | Flat tint: `Color.primary.opacity(0.035)` Light / `0.06` Dark; `1pt` hairline border `Color.primary.opacity(0.08)`; soft scroll-edge effect (`.mumboScrollEdgeEffect(edges: [.top, .bottom], style: .soft)`) |
| Active-call deferral banner | Corner radius `10pt` continuous, padding `10pt` | Tint: `Color.orange.opacity(0.12)` Light / `0.16` Dark; border `Color.orange.opacity(0.32)` (`1pt`); leading `waveform.circle.fill` (`.orange`) |

### Channel Badge (`UpdateChannelBadge`)

| Channel | Foreground Tint | Fill | Hairline Border | Padding | Shape |
| --- | --- | --- | --- | --- | --- |
| `Stable` | `.blue` | `.blue.opacity(0.14)` | `.blue.opacity(0.28)` (`1pt`) | `8pt` H × `3pt` V | `Capsule` |
| `Preview` | `.orange` | `.orange.opacity(0.14)` | `.orange.opacity(0.28)` (`1pt`) | `8pt` H × `3pt` V | `Capsule` |

### `PreferencesView.aboutTab` → **Updates** Section

Order of controls (no new preferences tab added):
1. **Status** (`LabeledContent`) — concise status summary + relative last-checked timestamp; colored `.green` (up to date), `.accentColor` (available/ready), `.red` (failed), `.secondary` (idle/checking).
2. **Primary Action Row** — `"Check for Updates…"` (`.borderedProminent`, disabled while busy with inline spinner) + optional `"View Update…"` (`.bordered`, shown only when an update is available or staged).
3. **Automatically check for updates** (`Toggle`, default `true`).
4. **Update Channel** (`Picker`: `Stable` / `Preview`).
5. **Custom Manifest or Mirror URL (Optional HTTPS)** — rounded-border `TextField`, `"Apply"` button, conditional `"Reset"` button, inline red HTTPS validation feedback when invalid.
6. **Skipped version** (conditional) — shows skipped SemVer string with `"Clear"` button.

---

## 4. State Machine & Interaction Contract

```mermaid
stateDiagram-v2
    [*] --> idle
    idle --> checking: Manual / Auto Check
    checking --> upToDate: Version <= Current or Skipped
    checking --> updateAvailable: Newer Version (or Mandatory)
    checking --> failed: Network / Schema / HTTPS Error
    updateAvailable --> idle: Skip This Version (optional only)
    updateAvailable --> downloading: macOS Update & Restart / Download Update
    updateAvailable --> externalLink: iOS Open Release Page / App Store
    downloading --> verifying: Download Complete
    downloading --> updateAvailable: Cancel
    downloading --> failed: All Mirrors Failed / Size Exceeded
    verifying --> readyToInstall: Size + SHA-256 + Bundle + Codesign OK
    verifying --> failed: Mismatch (staging file deleted)
    readyToInstall --> installing: Confirm Restart (if voice active) or Idle Install
    installing --> [*]: Detached Swap Script + Relaunch
```

### Platform Install Boundaries

- **macOS (`in_app_replace`)**:
  - Artifact selection priority: `universal` > matching CPU arch (`arm64`/`x64`) > other arch; `dmg` > `zip`.
  - Staging directory: private `0700` dir under Caches (`Mumbo/Updates`), temp download file `0600`.
  - Streaming SHA-256 verified via `MumboSHA256.hexDigest(ofFileAt:)`; corrupt/mismatched files are deleted immediately.
  - Bundle `CFBundleIdentifier` and `/usr/bin/codesign --verify --deep --strict` checked before swap.
  - Detached POSIX `/bin/sh` swap helper with POSIX single-quoting, atomic backup, rollback on failure, and `/usr/bin/open -n` relaunch.
- **iOS / iPadOS (`external_release_link`)**:
  - Never downloads binaries or attempts self-replacement.
  - Prefers `app_store_link` over `release_link`.
  - Opens only validated HTTPS URLs without embedded userinfo or whitespace.

### Active-Call Non-Interruption Rule

- While `store.isVoiceActive == true`:
  - Background checks and downloads are allowed.
  - Primary CTA text on macOS changes from `"Update & Restart"` to `"Download Update"`.
  - When ready to install, the orange deferral banner is displayed: *"Voice call in progress — update will not restart automatically."*
  - Unprompted `applyPreparedUpdate(isVoiceActive: true)` throws `AppUpdateError.activeCallBlockingInstall`.
  - Footer defaults to `"Install After Call"`; `"Restart & Interrupt Call"` requires an explicit destructive confirmation dialog.

---

## 5. Security & Error Redaction Rules

- Manifest, artifact, mirror, release-notes, and custom override URLs MUST use `https://` without embedded userinfo or whitespace.
- HTTP redirects downgrading from `https://` to non-HTTPS or introducing userinfo are rejected.
- `sha256` must be exact 64-character lowercase hexadecimal; `size_bytes` capped at `1,073,741,824` bytes (1 GiB).
- Filenames must be path-traversal-safe basenames (no `/`, `\`, or `..`).
- Duplicate `(platform, arch, format)` tuples and unknown JSON properties are rejected.
- UI error messages strip URL query strings and fragments so tokens or credentials never leak into error copy.
