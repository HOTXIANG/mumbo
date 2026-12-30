# Reliability, Periodic OTA Checks, Crash-Loop Safe Mode & Diagnostics Reference (Apple-First Benchmark)

> **Source Benchmark**: `clients/apple/` (macOS 14+ / iOS 17+, SwiftUI + Liquid Glass / `.regularMaterial` fallback, 100% synthetic demo data).
> **Linked Issue**: `#990` (extends [`docs/ui-reference/in-app-updates/README.md`](../in-app-updates/README.md)).
> **Cross-Platform Mandate**: Downstream replications — `#991`–`#994` (Windows WinUI 3, Linux GTK4/libadwaita, Android Jetpack Compose, and Web TypeScript) — **MUST** faithfully replicate the periodic `4 h` + wake/resume OTA check cadence, mandatory hotfix banner/sheet UX, `2`-crash-in-`15 s` Safe Mode recovery screen (preserving credentials), redacted crash-summary presentation, and 1-click double-redacted diagnostic bundle export documented here per [`docs/UI_DESIGN_RULES.md`](../../UI_DESIGN_RULES.md) using each platform's native UI SDK.

---

## 1. Authoritative Apple Implementation Entrypoints

- **Periodic `4 h` OTA Checks & Mandatory Notice Policy**: `clients/apple/Sources/MumboCore/AppUpdateService.swift`
  - `AppUpdateDefaults.defaultAutoCheckIntervalSeconds = 14_400` (`4 h`)
  - `AppUpdateCheckScheduler` (injectable interval, enabled predicate, and `nonisolated` sleep operation; cancels cleanly on disable/shutdown)
  - `AppUpdateService.checkForUpdatesIfStale(isVoiceActive:now:)`, `startPeriodicChecks(...)`, `stopPeriodicChecks()`
  - `AppUpdateService.shouldPresentUpdatePrompt(for:isVoiceActive:)` (non-mandatory stays silent during active calls; mandatory surfaces immediately)
  - `MumboMandatoryUpdateNotice` / `AppUpdateService.mandatoryUpdateNotice` / `isCurrentUpdateMandatory`
  - `skipCurrentUpdate()` guards mandatory updates in both `.updateAvailable` and `.readyToInstall`
  - `redactedDiagnosticsSummary()`
- **Startup Crash-Loop Guard**: `clients/apple/Sources/MumboCore/MumboStartupCrashGuard.swift`
  - Pure `Foundation` + `CoreFoundation` (`CFBooleanGetTypeID()` check prevents `NSNumber(1)`/`Bool` bridging confusion); zero `AppKit`/`UIKit` imports
  - Threshold `2` consecutive unclean exits within `15 s` stability window -> Safe Mode
  - Resets on graceful termination or `>= 15 s` stability; handles corrupt/missing `UserDefaults` safely without trapping
  - `MumboSafeModeRecoveryContext` combines `MumboStartupCrashGuardSnapshot` + existing `MumboSafeModeRecoveryStore` (`clients/apple/Sources/MumboCore/AudioPluginPresets.swift`, public API preserved unchanged) + optional redacted `MumboCrashBreadcrumb`
  - Keychain preservation invariant: `preservesKeychainCredentials == true`; Safe Mode never clears `MumboKeychainCredentialStore` or calls `logoutAndClearCredentials()`
- **Bounded Redacted Crash Breadcrumb**: `clients/apple/Sources/MumboCore/MumboCrashBreadcrumb.swift`
  - Pure `Foundation` + `CMumboAtomics` lock-free atomic re-entrancy guard (`mumbo_atomic_u32_exchange_acq_rel` in `clients/apple/Sources/CMumboAtomics/include/mumbo_atomics.h`)
  - Installs `NSSetUncaughtExceptionHandler` on production launch only (skipped in unit tests and `--capture-ui-reference` mode), chaining any prior handler saved from `NSGetUncaughtExceptionHandler()`
  - Hard bounds: `maxPayloadBytes = 4_096`, `maxCallStackFrames = 16`, `maxFieldLength = 512`
  - Atomic private file write (`0700` dir, `0600` temp file + POSIX `rename`) to `Application Support/Mumbo/Diagnostics/last-crash-breadcrumb.json`
  - Defense-in-depth re-redaction on read (`loadLatestRedacted()`) + `clear()`
  - **Scope limitation**: `NSSetUncaughtExceptionHandler` captures Objective-C `NSException` only (best-effort); Swift runtime traps, Mach exceptions, and POSIX signals remain out of scope because capturing Foundation state inside non-async-signal-safe handlers is unsafe.
- **Unsafe Trap Removal & Extended Redactor + Bundle Exporter**: `clients/apple/Sources/MumboCore/MumboDiagnosticsLog.swift`, `clients/apple/Sources/MumboUI/LivePhotoSupport.swift`
  - `MumboLogRedactor.makeRegex(_:)` is failable (`NSRegularExpression?`, zero `preconditionFailure`); `allBuiltInPatternsCompiled` verified by test
  - `MumboLogRedactor` redacts `peer_id`, `dm_body`, `message_body`, `body`, `content`, `cookie`, and `set_cookie` while preserving `channel_id`, `token_count`, and `identity`
  - `MumboDiagnosticsExporter.stripURLQueryAndFragment(_:)`, `doubleRedactText(_:)`, `makeRedactedBundle(...)`, `exportBundleJSON(...)` (pure `Foundation`, zero external subprocesses)
  - `LiveVideoHostNSView.init?(coder:)` and `LiveVideoHostUIView.init?(coder:)` log a `.ui` warning and return `nil` (zero `fatalError` in `clients/apple/Sources/`)
- **SwiftUI Views**:
  - `clients/apple/Sources/MumboUI/SafeModeRecoveryView.swift` (`SafeModeRecoveryView`, `MumboDiagnosticsBundleExportDocument`, `MumboDiagnosticsBundleBuilder`, `RedactedDiagnosticsExportControls`)
  - `clients/apple/Sources/MumboUI/UpdateSheetView.swift` (`Notification.Name.mumboPresentUpdateSheet`, mandatory hotfix banner in `UpdateSheetView`, `"Remind After Call"` defer button, `MandatoryUpdateBannerView`)
  - `clients/apple/Sources/MumboUI/MumboRootView.swift` (`MandatoryUpdateBannerHost` inside `MumboWorkspaceView`)
  - `clients/apple/Sources/MumboUI/PreferencesView.swift` (`Diagnostics` section in `aboutTab` + shared bundle export controls in `loggingTab`, preserving existing plain-text Save/Share/Copy)
- **App Lifecycle Integration**: `clients/apple/Sources/MumboApp/MumboApp.swift`
  - Startup crash guard + breadcrumb handler install in `MumboApp.init()` (skipped during `--capture-ui-reference`)
  - Repeating `4 h` scheduler + wake/resume triggers (`NSWorkspace.didWakeNotification`, `NSApplication.didBecomeActiveNotification`, `UIApplication.willEnterForegroundNotification`, `scenePhase == .active`)
  - Clean termination hooks stop periodic checks and call `startupCrashGuard.recordCleanTermination()`
  - `15 s` stability timer calls `startupCrashGuard.markLaunchStabilized()`
  - Replaces 2-button Audio Rack alert with modal `SafeModeRecoveryView` sheet (`.interactiveDismissDisabled(true)`)
- **Localization**: `clients/apple/Sources/MumboUI/Resources/Localizable.xcstrings` (`en` + `zh-Hans`, 22 new keys appended cleanly; `"Clear"` reused)
- **Offline Tests**:
  - `clients/apple/Tests/MumboCoreTests/AppUpdateServiceTests.swift`
  - `clients/apple/Tests/MumboCoreTests/MumboStartupCrashGuardTests.swift`
  - `clients/apple/Tests/MumboCoreTests/MumboDiagnosticsLogTests.swift`
  - `clients/apple/Tests/MumboUITests/UpdateSheetViewTests.swift`
  - `clients/apple/Tests/MumboUITests/SafeModeRecoveryViewTests.swift`

---

## 2. Screenshots (Synthetic Demo Data — Light & Dark)

| Surface / State | Light (`aqua`) | Dark (`darkAqua`) |
| --- | :---: | :---: |
| Safe Mode Recovery (`2` unclean exits + Audio Rack + redacted crash breadcrumb) | ![Safe Mode Recovery Light](screenshots/safe-mode-recovery-light.png) | ![Safe Mode Recovery Dark](screenshots/safe-mode-recovery-dark.png) |
| Mandatory OTA Hotfix Sheet (Active Voice Call, no Skip button) | ![Mandatory Update Active Call Light](screenshots/mandatory-update-active-call-light.png) | ![Mandatory Update Active Call Dark](screenshots/mandatory-update-active-call-dark.png) |
| Persistent Mandatory Update Banner (shown after sheet dismissed) | ![Mandatory Update Banner Light](screenshots/mandatory-update-banner-light.png) | ![Mandatory Update Banner Dark](screenshots/mandatory-update-banner-dark.png) |
| Preferences → About → Updates & Diagnostics Export | ![Preferences About Diagnostics Light](screenshots/preferences-about-diagnostics-light.png) | ![Preferences About Diagnostics Dark](screenshots/preferences-about-diagnostics-dark.png) |

### Capture Provenance

- **`host_macos`**: `macOS 27.3.1 (Build 26C91)` (`arm64`)
- **`linked_sdk` / `sdk_build`**: `macosx27.3` (`Swift 6.4.4`, `swiftlang-6.4.4.3.6`)
- **`bundle_path` / test host**: `clients/apple/.build/out/Products/Debug/MumboUITests.xctest` (so `CFBundleShortVersionString`/`CFBundleVersion` shown inside the About screenshot reflects the `xctest` host `27.3 (25517)`, not a packaged `Mumbo.app` release version)
- **Active / Key Focus Assertion**: Captured via `MacReferenceScreenshotHarness` (default fail-closed guard asserting `NSApp.isActive == true && window.isKeyWindow == true` immediately prior to capture; titled focusable `NSWindow` with `.titled, .closable, .fullSizeContentView`)
- **Capture Method**: `/usr/sbin/screencapture -x -o -l <windowID>` via real WindowServer composition (zero offscreen `cacheDisplay` or `ImageRenderer` fallback)
- **Production Scene / Component Scope**: Unmodified production SwiftUI views (`SafeModeRecoveryView`, `UpdateSheetView`, `MandatoryUpdateBannerView`, `PreferencesView`) seeded with 100% synthetic data (`0.1.0 → 0.3.0`, `min_supported_version = 0.2.0`, `https://example.invalid/...`, `token=<redacted>`). `scripts/capture-macos-ui-reference.sh` and `MumboReferenceCaptureMode.swift` were left untouched to respect Issue `#990`'s scoped paths; a follow-up full-`MumboApp`-window scenario can be added when expanding `scripts/capture-macos-ui-reference.sh`.
- **Reproducible Command**:
  ```bash
  cd clients/apple && MUMBO_CAPTURE_RELIABILITY_SCREENSHOTS=1 swift test --filter SafeModeRecoveryViewTests/testCaptureReliabilityReferenceScreenshots
  ```
- **Archived PNG Files**:
  - `screenshots/safe-mode-recovery-light.png` (`197564 bytes`)
  - `screenshots/safe-mode-recovery-dark.png` (`699692 bytes`)
  - `screenshots/mandatory-update-active-call-light.png` (`166911 bytes`)
  - `screenshots/mandatory-update-active-call-dark.png` (`586195 bytes`)
  - `screenshots/mandatory-update-banner-light.png` (`39590 bytes`)
  - `screenshots/mandatory-update-banner-dark.png` (`38961 bytes`)
  - `screenshots/preferences-about-diagnostics-light.png` (`235909 bytes`)
  - `screenshots/preferences-about-diagnostics-dark.png` (`250898 bytes`)

---

## 3. Layout Metrics & Design Tokens

> **Liquid Glass / Scroll-Performance Rule**: All glass materials below (`Tier-2` `.regularMaterial` on macOS, `Color.secondarySystemBackground` on iOS) apply strictly to static modal sheets and static banners. Zero per-item refractive/blur shaders are applied inside scrolling log or release-notes lists.

### `SafeModeRecoveryView`

| Token | Value | Notes |
| --- | --- | --- |
| Sheet width (macOS) | `minWidth: 540pt`, `idealWidth: 580pt` | Fits all 3 utility buttons on one row without truncation |
| Sheet height (macOS) | `minHeight: 390pt`, `maxHeight: 660pt` | Scrollable body with `.mumboScrollEdgeEffect(edges: [.top, .bottom], style: .soft)` |
| iOS compact layout | Full-width sheet, `ViewThatFits` wraps utility & decision rows vertically on narrow viewports | Zero horizontal clipping at `390pt` |
| Outer padding / section gap | `20pt` / `16pt` | Matches `UpdateSheetView` |
| Header icon (`MumboLogoView`) | `52 × 52 pt` | Leading slot |
| `Recovery` badge | `.orange` text, `.orange.opacity(0.14)` fill, `.orange.opacity(0.32)` `1pt` border, `8pt H × 3pt V` padding, `Capsule` | Next to `.title3.weight(.semibold)` title |
| Recovery reason card | Corner radius `12pt` continuous, padding `12pt`, `.orange.opacity(0.09 Light / 0.14 Dark)` fill, `.orange.opacity(0.30)` `1pt` border | Shows crash-loop count/window and/or Audio Rack track keys |
| Keychain safety banner | Corner radius `10pt` continuous, padding `10pt`, `.green.opacity(0.09 Light / 0.14 Dark)` fill, `.green.opacity(0.28)` `1pt` border, `lock.shield.fill` (`.green`) | Always reassuring credentials are preserved |
| Redacted crash summary card | Corner radius `12pt` continuous, padding `12pt`, `Color.primary.opacity(0.035 Light / 0.06 Dark)` fill, `Color.primary.opacity(0.08)` `1pt` border | Optional; monospaced summary + up to 4 preview stack lines + optional `Clear` button |
| Primary CTA | `"Disable Optional Plugins / Safe Mode"` (`.borderedProminent`, default action) | Trailing bottom row |
| Secondary CTA | `"Continue Normally"` (`.bordered`) | Leading bottom row |
| Utility row | `"Export Redacted Diagnostics…"`, `"Share…"`, `"Check for Updates…"` (`.bordered`, single-line `fixedSize`) | Keeps recovery sheet open during export/update check |

### Mandatory OTA Hotfix UX (`UpdateSheetView` & `MandatoryUpdateBannerView`)

| Token | Value | Notes |
| --- | --- | --- |
| `Required` capsule badge | `.red` text, `.red.opacity(0.14)` fill, `7pt H × 2pt V` padding | Shown inline beside `"A new version of Mumbo is available!"` |
| Mandatory hotfix sheet banner | Corner radius `10pt` continuous, padding `10pt`, `.red.opacity(0.10 Light / 0.18 Dark)` fill, `.red.opacity(0.36)` `1pt` border, `exclamationmark.shield.fill` (`.red`) | States installed version `< min_supported_version` |
| Active-call notice banner | Corner radius `10pt` continuous, padding `10pt`, `.orange.opacity(0.12 Light / 0.16 Dark)` fill, `.orange.opacity(0.32)` `1pt` border, `waveform.circle.fill` (`.orange`) | Confirms audio will not be interrupted without user confirmation |
| Footer buttons (mandatory + active call) | **No** `"Skip This Version"`; `"Remind After Call"` (`.bordered`) + `"Download Update"` / `"Open Release Page"` / `"Open in App Store"` (`.borderedProminent`) | Non-destructive deferral |
| Persistent workspace banner (`MandatoryUpdateBannerView`) | Flat `.red.opacity(0.10 Light / 0.18 Dark)` fill, `1pt` bottom border `.red.opacity(0.32)`, padding `14pt H × 9pt V`, red `.borderedProminent` `.small` `"View Update…"` button | Mounted above workspace content in `MumboWorkspaceView` whenever `mandatoryUpdateNotice != nil` |

### Diagnostic Export Entrypoints

1. **`Preferences → About → Diagnostics`** (placed right after `Updates`, before `License & Notices`): explanation text + `"Export Redacted Diagnostics…"` (`.fileExporter`, `UTType.json`, default filename `mumbo-diagnostics-redacted.json`) + `"Share…"`.
2. **`Preferences → Logging → Diagnostics Export`**: retains existing plain-text `"Save Redacted Log…"`, `"Share…"`, and `"Copy"` actions, and adds the shared `RedactedDiagnosticsExportControls` JSON bundle row above them.
3. **`SafeModeRecoveryView` utility row**: reuses the exact same `RedactedDiagnosticsExportControls` component (reading live `MumboCrashBreadcrumbRecorder` state so clearing the crash card is reflected in subsequent exports).

---

## 4. State Machine & Interaction Contract

```mermaid
flowchart TD
    Launch["App Launch (recordLaunch)"] --> CheckCrashLoop{"unclean exits >= 2\nwithin 15 s OR\nAudio Rack pending?"}
    CheckCrashLoop -- Yes --> SafeModeSheet["SafeModeRecoveryView\n(Keychain preserved)"]
    CheckCrashLoop -- No --> StabilityTimer["Start 15 s stability timer"]
    StabilityTimer -->|">= 15 s alive"| ResetGuard["markLaunchStabilized()\ncounter = 0"]
    SafeModeSheet -->|"Disable Optional Plugins / Safe Mode"| EnterSafe["markSafeModeEntered()\ninitializeOnStartup(useSafeMode: true)"]
    SafeModeSheet -->|"Export Redacted Diagnostics…"| BundleExport["Double-redacted JSON bundle\n(sheet stays open)"]
    SafeModeSheet -->|"Check for Updates…"| UpdateSheet["UpdateSheetView (nested modal)"]
    SafeModeSheet -->|"Continue Normally"| Normal["acknowledgeAndResetForNormalLaunch()\nstart 15 s stability timer"]
    Launch --> OTASched["4 h Periodic Scheduler +\nWake/Resume Stale Check"]
    OTASched -->|"disabled or busy"| NoOp["Skip silently"]
    OTASched -->|"elapsed >= 4 h"| Fetch["Fetch HTTPS manifest"]
    Fetch -->|"non-mandatory + voice active"| Silent["Stay silent (no modal)"]
    Fetch -->|"non-mandatory + idle"| UpdateSheet
    Fetch -->|"isMandatory (version < min_supported_version)"| MandatoryPrompt["Show UpdateSheetView immediately\n(hide Skip, never kill active call)"]
    MandatoryPrompt -->|"Remind After Call / dismiss"| Banner["Persistent MandatoryUpdateBannerView\nuntil upgraded"]
    GracefulExit["Clean Termination"] --> CleanReset["stopPeriodicChecks()\nrecordCleanTermination()"]
```

---

## 5. Double-Redacted Diagnostic Bundle Schema (`schema_version = 1`)

```json
{
  "schema_version": 1,
  "metadata": {
    "platform": "macos",
    "app_version": "0.1.0",
    "build_number": "100",
    "os_version": "Version 27.3.1 (Build 26C91)",
    "exported_at": "2026-12-30T05:12:00.000Z",
    "safe_mode_active": true,
    "crash_loop_count": 2,
    "update_channel": "stable",
    "last_update_check_at": "2026-12-30T04:00:00.000Z",
    "update_state_summary": "update_available_mandatory(0.3.0)",
    "entry_count": 1,
    "has_crash_breadcrumb": true
  },
  "crash_breadcrumb": {
    "schema_version": 1,
    "timestamp": "2026-12-30T05:12:00.000Z",
    "app_version": "0.1.0",
    "build_number": "100",
    "platform": "macos",
    "os_version": "Version 27.3.1 (Build 26C91)",
    "exception_name": "NSInvalidArgumentException",
    "reason": "Synthetic crash fixture with token=<redacted>",
    "call_stack_symbols": ["0   MumboApp   0x100   MumboSyntheticFrame + 42"],
    "truncated": false
  },
  "entries": []
}
```

### Redaction & Preservation Contract

- **Always redacted (`<redacted>`) or stripped**:
  - Auth headers (`Bearer`, `Basic`), URL userinfo passwords, HTTP(S)/WS(S) query strings and `#fragments`, JWTs (`eyJ...`)
  - Keys (case-insensitive, `-` / `_` normalized, both metadata dictionary and inline `key=value` / `"key": "value"`): `token`, `jwt`, `password`, `passphrase`, `channel_password`, `server_password`, `secret`, `client_secret`, `authorization`, `bearer`, `api_key`, `apikey`, `x_api_key`, `access_token`, `refresh_token`, `session_token`, `auth_token`, `id_token`, `cookie`, `set_cookie`, `livekit_api_secret`, `mumbo_mcp_auth_token`, `peer_id`, `dm_body`, `message_body`, `body`, `content`
- **Explicitly preserved (non-secret diagnostics)**: `channel_id`, `token_count`, `identity`
- **Defense-in-depth**: ring-buffer entries are redacted before storage AND double-redacted (query stripping + `MumboLogRedactor`) on bundle export; crash breadcrumbs are scrubbed on write AND on read AND on bundle export.

---

## 6. Localized Copy (`en` / `zh-Hans`)

| `en` | `zh-Hans` |
| --- | --- |
| `Safe Mode Recovery` | `安全模式恢复` |
| `Recovery` | `恢复` |
| `Mumbo detected an unexpected startup interruption.` | `Mumbo 检测到启动过程发生意外中断。` |
| `Mumbo exited unexpectedly %d times within %d seconds of launch.` | `Mumbo 在启动后 %2$d 秒内连续意外退出 %1$d 次。` |
| `Audio Units were active during the previous interruption on` | `上次异常中断时以下轨道正在运行 Audio Unit 插件` |
| `Starting in Safe Mode disables optional Audio Unit plugins while preserving your saved racks, presets, and preferences.` | `以安全模式启动将禁用可选的 Audio Unit 插件，同时保留您已保存的音轨机架、预设与偏好设置。` |
| `Your saved account credentials in Keychain are preserved and will not be cleared.` | `您在钥匙串中保存的账号凭据将被完整保留，不会被清除。` |
| `Last Crash Summary (Redacted)` | `上次崩溃摘要（已脱敏）` |
| `Clear` | `清除` |
| `Disable Optional Plugins / Safe Mode` | `禁用可选插件 / 安全模式` |
| `Export Redacted Diagnostics…` | `导出脱敏诊断包…` |
| `Continue Normally` | `正常继续` |
| `Required Security or Compatibility Update` | `必需的安全或兼容性更新` |
| `Your installed version is below the minimum supported version` | `您当前安装的版本低于最低支持版本` |
| `Please update as soon as possible.` | `请尽快更新。` |
| `This update is required and cannot be skipped.` | `此更新为必需更新，无法跳过。` |
| `Minimum supported version` | `最低支持版本` |
| `Remind After Call` | `通话后提醒` |
| `Voice call in progress — you can download now. Your call will not be interrupted without your confirmation.` | `语音通话进行中 — 您可以立即下载；未经您确认，通话不会被中断。` |
| `Active call will not be interrupted without confirmation.` | `当前语音通话在您确认前不会被中断。` |
| `Diagnostics` | `诊断` |
| `Mumbo Redacted Diagnostics` | `Mumbo 脱敏诊断包` |
| `Export a double-redacted diagnostic bundle containing version, safe-mode state, update status, optional crash summary, and recent logs. Secrets, tokens, query strings, DM bodies, and peer IDs are removed.` | `导出双重脱敏诊断包，包含版本、安全模式状态、更新状态、可选崩溃摘要和近期日志。密钥、令牌、查询参数、私信正文与对端 ID 均已移除。` |
