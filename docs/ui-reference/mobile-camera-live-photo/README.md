# iOS / iPadOS Composer Camera & Live Photo Capture Reference (Apple Benchmark)

> **Source baseline:** `clients/apple/Sources/MumboUI/{MobileCameraCaptureView.swift,MessagesView.swift,ImageAttachmentSupport.swift,Resources/Localizable.xcstrings}` (iOS 17+ / iPadOS 17+, macOS 14+ compile & test cleanliness, zero new third-party dependencies).
> **Related Issue:** `#943` (iMessage-style iOS/iPadOS composer camera with real Live Photo capture, Review keep/strip toggle, VoIP audio-session non-interference, and staged `LIVE` badge).
> **Companion reference:** [`docs/ui-reference/hdr-and-live-photos/README.md`](../hdr-and-live-photos/README.md) (`#590`) and [`docs/UI_DESIGN_RULES.md`](../../UI_DESIGN_RULES.md).
> **Packaging alignment:** `#698` (future installable iOS `.app` bundle). `clients/apple/` is currently SwiftPM-only with no checked-in iOS `Info.plist`.

---

## 1. Screenshot Status (Honest Deferral per `docs/UI_DESIGN_RULES.md`)

- **No live iOS device / Simulator screenshots are committed in this change.**
- `clients/apple/` is currently a SwiftPM package (`macOS(.v14)` / `iOS(.v17)`) without an installable iOS `.app` bundle or checked-in `Info.plist`. Per [`docs/UI_DESIGN_RULES.md`](../../UI_DESIGN_RULES.md), dummy showcase apps and synthetic stand-in screens are forbidden.
- **Follow-up capture owner:** Live Light/Dark iPhone & iPadOS Simulator/device captures of the composer `"Take Photo"` menu, Viewfinder HUD, Review screen (Live active vs stripped), Permission-Denied fallback, Camera-Unavailable Simulator fallback, and staged `LIVE` thumbnail badge are deferred until `#698` produces an installable iOS `.app` bundle.

---

## 2. Design Tokens, Geometry & Measured WCAG AA Contrast

### Color Tokens (`LivePhotoCameraTokens`)

| Token | Value | Usage |
| --- | --- | --- |
| Canvas background | `#000000` | Full-screen viewfinder, review, permission-denied, and camera-unavailable screens (`.fullScreenCover`). |
| Active gold pill fill | `#FFD60A` (`rgb(255, 214, 10)`) | Active `[◉ LIVE]` toggle pill, tail-frame capturing indicator, primary `"Use Photo"` and `"Open Settings"` CTAs, flash-on icon highlight, and `72×72 pt` focus reticle stroke. |
| Active pill ink | `#000000` | Foreground label/icon ink on `#FFD60A` surfaces. |
| Inactive pill scrim | `Color.black.opacity(0.56)` | Inactive `[◉ LIVE]` toggle pill and subtle bottom status banners (`"Audio muted during voice call"`, E2EE/validation notices, `"Hold to preview Live Photo"`). |
| Control button scrim | `Color.black.opacity(0.58)` | Close (`xmark`), Flash, Flip camera (`camera.rotate`), and `"Retake"` capsule surfaces. |
| Shutter stroke / fill | `#FFFFFF` | `72 pt` outer ring (`4 pt` stroke) and `58 pt` inner disc. |

### Measured WCAG AA Contrast Ratios (`>= 4.5:1`)

| Foreground / Background | Hex Pair (Worst Case) | Measured Contrast | Pass AA? |
| --- | --- | :---: | :---: |
| Active `[◉ LIVE]` pill / `"Use Photo"` / `"Open Settings"` | `#000000` on `#FFD60A` | **14.88:1** | Yes |
| Inactive `[◉ LIVE]` pill / banners (white over 56% black scrim on `#FFFFFF`) | `#FFFFFF` on `#707070` | **4.94:1** | Yes |
| HUD buttons / `"Retake"` (white over 58% black scrim on `#FFFFFF`) | `#FFFFFF` on `#6B6B6B` | **5.32:1** | Yes |

### Layout Metrics (iPhone & iPadOS)

| Element | Dimensions / Placement | Platform Adaptation |
| --- | --- | --- |
| Presentation | `.fullScreenCover(isPresented: $showingIOSCamera)` | Hidden on macOS (`MacComposerPlusMenuButton` untouched). |
| Composer `+` menu item | `"Take Photo"` (SF Symbol `camera`), below live-stream `Divider()` and directly above `"Photo Library"` | Enabled iff `canAttach` (`onUploadImage != nil && isJoined && !isSending && !attachmentQueue.isFull`); available in both Channel Chat and Direct Messages. |
| Top HUD hit targets | `44 × 44 pt` minimum (`Close`, `Flash`, `[◉ LIVE]` pill) | Top padding `max(8, safeAreaInsets.top)`; horizontal padding `16 pt` (compact / iPhone) or `36 pt` (regular / iPadOS). |
| Tail-frame capturing indicator | Centered capsule (`livephoto.play` + `LIVE`) on `#FFD60A` / `#000000` | Visible strictly while `isCapturingTailFrames == true`. |
| Tap-to-focus reticle | `72 × 72 pt`, `1.5 pt` `#FFD60A` border, `4 pt` continuous corner radius | Auto-hides after `1.1 s`; respects `accessibilityReduceMotion` (opacity-only transition). |
| Shutter button | `72 pt` outer ring (`4 pt` white stroke) + `58 pt` inner disc | Press scales inner disc to `0.88` (disabled when `accessibilityReduceMotion`); triggers `InteractionFeedback.action()`. |
| Bottom bar max width | `.infinity` (iPhone) / `460 pt` viewfinder, `520 pt` review (iPadOS regular width) | Bottom padding `max(20, safeAreaInsets.bottom + 12)`. |
| Staged thumbnail `LIVE` badge | `MumboLiveBadgePill(isPlaying: false, isCompact: true)` at `.topLeading`, `4 pt` inset | Rendered beneath status overlay in `pendingAttachmentTile(_:)`, non-hit-testing, clear of top-right `xmark.circle.fill` (`offset(x: 5, y: -5)`). |

---

## 3. Interaction States, VoIP Audio Rules & Temp Lifecycle

### Camera State Machine (`LivePhotoCameraModel`)

`idle` -> `requestingPermission` -> (`permissionDenied` | `cameraUnavailable` | `viewfinder`) -> `capturing` -> `review` -> (`confirmed` | `viewfinder` on retake | `idle` on dismiss).

- **Flash cycling:** `auto` -> `on` -> `off` -> `auto` (`bolt.badge.automatic.fill` / `bolt.fill` / `bolt.slash.fill`).
- **Lens flip:** `back` <-> `front` (resets `zoomFactor` to `1.0`).
- **Pinch-to-zoom:** Clamped via `LivePhotoCameraModel.clampZoomFactor(_:min:max:upperCap:)` against device min/max zoom factors with a safe upper cap of `10.0` (guards `NaN`, `±infinity`, negative, and zero inputs).
- **Live Photo default & E2EE scoping:**
  - Defaults `ON` when hardware supports Live Photo capture and `!isEffectiveE2EEChannel`.
  - E2EE channels (`isChannelE2EE && !isDirectMessage`) force Live Photo `OFF`, disable the toggle, strip any companion clip with notice `"Live Photo is disabled in end-to-end encrypted channels"`, and keep still-image capture intact.
  - Direct Messages (`isDirectMessage == true`) allow Live Photo capture even when the user is viewing an E2EE channel.
- **Review screen:**
  - Displays captured still (EXIF orientation preserved via `AVCapturePhoto.fileDataRepresentation()`) with `.allowedDynamicRange(.high)`.
  - Tappable `[◉ LIVE]` pill keeps or strips the companion `.mov` before staging.
  - Tap toggles / press-and-hold (`0.25 s`) previews motion via `MumboInlineLiveVideoPlayerView` directly against the `0600` temp `.mov` — requires zero Photos-library write permission (`NSPhotoLibraryAddUsageDescription` not needed).
  - `"Retake"` deletes the temp `.mov` and returns to `.viewfinder`; `"Use Photo"` hands `(stillData, filename, liveVideoData, "video/quicktime")` into `enqueueAndUploadImage(...)` guarded by `channel.id == targetChannelID`, then deletes the temp `.mov`.
- **Staged composer queue (`PendingAttachmentQueueItem.isLivePhoto`):**
  - Preserved across `.compressing`, `.uploading`, `.failed`, and `beginRetry`.
  - Overwritten authoritatively when `.uploaded(attachment)` arrives (`attachment.isLivePhoto`), so degraded still uploads drop the `LIVE` badge cleanly.
  - Users can add captions or shoot additional photos into an iMessage Photo Stack.

### VoIP Audio-Session Non-Interference

- `captureSession.automaticallyConfiguresApplicationAudioSession = false` and `captureSession.usesApplicationAudioSession = true` are set **before** `beginConfiguration()` and `startRunning()` on a dedicated serial session queue (`mumbo.ios.camera.session`), preventing LiveKit VoIP audio route changes, drops, stalls, or ducking.
- When `isVoiceCallActive == true`:
  - Zero `.audio` `AVCaptureDeviceInput` is attached (video-only Live Photo).
  - Subtle `"Audio muted during voice call"` hint is shown when Live Photo is enabled.
  - Review preview defaults muted via `MumboLivePhotoPlaybackPolicy`.
- When `isVoiceCallActive == false` and microphone authorization is denied/restricted/undetermined:
  - Capture gracefully records video-only without blocking the shutter.

### Pre-Flight Validation & Temporary Storage

- Reuses `MumboAttachmentUploadLimits.maxLiveVideoBytes` (`15 MiB`), `maxLiveVideoDurationMs` (`6_000 ms`), and MIME allowlist (`video/quicktime`, `video/mp4`).
- Failures return `.stripToStill(reason:)` with `"Live Photo could not be saved; still photo kept."` instead of blocking still attachment.
- `LivePhotoCaptureTempStore` allocates unique non-existent `.mov` paths inside a `0700` subdirectory under `FileManager.default.temporaryDirectory`, seals written files to `0600`, and deletes files deterministically via `defer`, retake, cancel, dismissal, `scenePhase == .background`, error, and `deinit`.

### Orientation & Fallbacks

- Uses iOS 17+ `AVCaptureDevice.RotationCoordinator` (KVO on `videoRotationAngleForHorizonLevelPreview` and `videoRotationAngleForHorizonLevelCapture`) for safe iPhone rotation and iPadOS multitasking (Split View, Slide Over, Stage Manager).
- `AVCaptureDevice.authorizationStatus(for: .video)` `.denied`/`.restricted` shows `"Open Settings"` calling `UIApplication.openSettingsURLString`.
- Simulator / missing camera / session failure shows `"Camera unavailable"` with a Close button and never crashes.

---

## 4. `en` / `zh-Hans` Copy Table (`Localizable.xcstrings`)

| Key (`en`) | `zh-Hans` | Status |
| --- | --- | --- |
| `Take Photo` | `拍照` | Added |
| `Retake` | `重拍` | Added |
| `Use Photo` | `使用照片` | Added |
| `Open Settings` | `打开设置` | Added |
| `Camera unavailable` | `相机不可用` | Added |
| `Camera access is disabled. Enable Camera in Settings to take photos.` | `相机权限已关闭，请在系统设置中允许访问相机以拍照。` | Added |
| `Audio muted during voice call` | `语音通话中已静音录制` | Added |
| `Live Photo is disabled in end-to-end encrypted channels` | `端到端加密频道不支持实况照片，仅拍摄静态照片` | Added |
| `Live Photo could not be saved; still photo kept.` | `实况照片视频处理失败，已保留静态照片。` | Added |
| `Flash Auto` | `闪光灯自动` | Added |
| `Flash On` | `闪光灯打开` | Added |
| `Flash Off` | `闪光灯关闭` | Added |
| `Flip camera` | `切换镜头` | Added |
| `Shutter` | `快门` | Added |
| `Live Photo On` | `实况照片已开启` | Added |
| `Live Photo Off` | `实况照片已关闭` | Added |
| `Hold to preview Live Photo` | `长按预览实况照片` | Added |
| `LIVE` | `LIVE` | Reused |
| `Close` | `关闭` | Reused |

---

## 5. `#698` iOS `.app` Bundle `Info.plist` Alignment

No unreferenced iOS `Info.plist` is committed in this SwiftPM-only change. When `#698` creates the installable iOS `.app` bundle, include:

| Key | Requirement | Notes |
| --- | --- | --- |
| `NSCameraUsageDescription` | **Required** | e.g., `"Mumbo uses the camera to take photos and Live Photos to share in chat."` |
| `NSMicrophoneUsageDescription` | Already required for voice | Also enables ambient Live Photo audio when no voice call is active. |
| `NSPhotoLibraryAddUsageDescription` | **Not required** | Captured photos are never saved automatically to the system Photos library. |
