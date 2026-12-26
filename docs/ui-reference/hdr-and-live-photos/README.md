# HDR Images, Live Photos & Expired-Media UX Reference (Apple Benchmark)

> **Source baseline:** `clients/apple/Sources/MumboCore/{Models.swift,MumboAPIClient.swift,MumboSessionStore.swift}` and `clients/apple/Sources/MumboUI/{ImageAttachmentSupport.swift,AttachmentPrefetchCache.swift,LivePhotoSupport.swift,IMessagePhotoStackView.swift,MessagesView.swift,MumboRootView.swift}` (macOS 14+ / iOS 17+, zero new third-party dependencies).
> **Related Issue:** `#590` (Wave 23A — Apple-First native HDR image & Live Photo capture, upload, inline playback, Quick Look, and expired-media UX).
> **Contract dependencies:** `protocol/openapi.yaml` (`#587` retention policy / HTTP `410 Gone`, `#589` HDR Gain Map / Live Photo companion video).
> **Cross-platform rule:** Android (Jetpack Compose), Windows (WinUI 3), Linux (GTK4/libadwaita), and Web must follow [`docs/UI_DESIGN_RULES.md`](../../UI_DESIGN_RULES.md) when replicating these layouts, tokens, contrast rules, and interaction semantics on their native UI SDKs.

---

## 1. Screenshots (100% Synthetic Data, 2× Retina Light & Dark)

| View / State | Light Mode | Dark Mode | Dimensions (pt @ 2×) |
| --- | :---: | :---: | :---: |
| Component showcase: Single HDR + Live Photo (`LIVE` top-left, `HDR` top-right), Playing state with `livephoto.play` + explicit muted/unmuted audio toggles, Photo Stack (`1 / 3` + `LIVE` and `HDR` + grid toggle with zero collision), 2-column grid tiles (`LIVE`, `HDR`, compact expired tile), and full Expired-media card (`HTTP 410 Gone`, `Media expired` / `Retention: 7d`) | ![Showcase Light](screenshots/macos-hdr-live-showcase-light.png) | ![Showcase Dark](screenshots/macos-hdr-live-showcase-dark.png) | `620 × 670` |
| Channel timeline (`#Studio-Lobby`) with `Voice Active · Auto-Muted` indicator pill, incoming HDR + Live Photo card, outgoing Photo Stack (`1 / 3` + `LIVE` + `HDR` + grid toggle), and calm expired-media placeholder card (zero Retry button, zero broken image icon) | ![Timeline Light](screenshots/macos-hdr-live-timeline-light.png) | ![Timeline Dark](screenshots/macos-hdr-live-timeline-dark.png) | `600 × 820` |

> **Exact rendered synthetic identities, channels & fixtures (zero PII / zero credentials):**
> - Channel: `#Studio-Lobby` (`studio-lobby`)
> - Synthetic users: `Maya` (`MY`), `Alex` (`AX`, local outgoing sender), `Sam` (`SM`)
> - Retention policy fixture: `message_retention_seconds = 2592000` (30d), `attachment_retention_seconds = 604800` (7d), `max_retention_seconds = 7776000` (90d)
> - Procedural Display P3 landscape gradient cards (`att_live_hdr` 560×360, `att_hdr_2` 520×380, `att_sdr_3` 520×380) and expired fixture (`att_expired`, HTTP `410 Gone`). Identical fixtures are used across Light and Dark captures.

---

## 2. Layout Metrics, Design Tokens & Measured WCAG AA Contrast

### Badge & Overlay Geometry (`LivePhotoSupport.swift` & `IMessagePhotoStackView.swift`)

| Component | Sizing / Placement | Material / Styling |
| --- | --- | --- |
| `MumboLiveBadgePill` | Regular: `padding 7.5h / 3.5v`, `10pt` rounded bold `LIVE` + `livephoto` (or `livephoto.play` while playing), `3.5pt` spacing.<br>Compact (stack/grid): `padding 6h / 2.5v`, `9pt`, `3pt` spacing. | `.ultraThinMaterial` + `Color.black.opacity(0.56)` scrim, `Capsule()`, `0.75pt` `white@0.28` stroke, shadow `black@0.24 r=3 y=1`. |
| `MumboHDRBadgePill` | Regular: `padding 6.5h / 3.5v`, `9.5pt` rounded bold `HDR` (`tracking: 0.4`).<br>Compact (stack/grid): `padding 5.5h / 2.5v`, `8.5pt`. | `.ultraThinMaterial` + `Color.black.opacity(0.56)` scrim, `Capsule()`, `0.75pt` `white@0.28` stroke, shadow `black@0.22 r=3 y=1`. |
| `MumboLiveAudioToggleButton` | Regular: `26 × 26pt` circle, `11pt` semibold SF Symbol (`speaker.slash.fill` / `speaker.wave.2.fill`).<br>Compact (stack/grid): `22 × 22pt` circle, `9.5pt`. | `.ultraThinMaterial` + `Color.black.opacity(0.58)` scrim, `Circle()`, `0.75pt` `white@0.28` stroke, shadow `black@0.26 r=4 y=1`. |
| `MumboExpiredMediaPlaceholderView` | Regular: `padding 14pt`, `22pt` `clock.arrow.circlepath`, `.caption.weight(.semibold)` title (`"Media expired"` / `"图片已过期"`), `.caption2` retention line (`"Retention: 7d"` / `"保留期：7 天"`).<br>Compact: `padding 8pt`, `18pt` icon, `.caption2.weight(.semibold)` title, retention line hidden. | Light bg `#F0F2F5`, Dark bg `#292B30`, continuous corner radius matching parent card (`16pt` single / `18pt` stack / `12pt` grid), `0.75pt` hairline border. Zero broken image icon, zero Retry CTA, zero error toast. |

### Overlay Placement (Zero-Collision Rules)

| Presentation | `.topLeading` | `.topTrailing` | `.bottomLeading` | `.bottomTrailing` |
| --- | --- | --- | --- | --- |
| Single frameless card (`pad: 8pt`) | `LIVE` pill (when Live Photo) | `HDR` pill (when HDR) | Audio toggle (only while playing) | `MumboOriginalDownloadBadge` (downloading / failed only; hidden on expired) |
| Fanned Photo Stack (`margin + 8pt`) | `HStack(spacing: 4)`: `1 / N` badge + compact `LIVE` pill | `HStack(spacing: 4)`: compact `HDR` pill + grid toggle button | Compact audio toggle (top card playing only) | `MumboOriginalDownloadBadge` (top card only) |
| 2-Column Grid tile (`pad: 6pt`) | Compact `LIVE` pill | Compact `HDR` pill | Compact audio toggle (playing only) | Compact `MumboOriginalDownloadBadge` |

### Measured WCAG AA Contrast Ratios (`>= 4.5:1`)

| Pair | Hex Values | Measured Contrast | Pass AA? |
| --- | --- | :---: | :---: |
| Expired card title — Light | `#383D47` on `#F0F2F5` | **9.70:1** | Yes |
| Expired card caption — Light | `#5C616E` on `#F0F2F5` | **5.54:1** | Yes |
| Expired card icon — Light | `#575C69` on `#F0F2F5` | **5.99:1** | Yes |
| Expired card title — Dark | `#DBE0EB` on `#292B30` | **10.70:1** | Yes |
| Expired card caption — Dark | `#ADB5C4` on `#292B30` | **6.86:1** | Yes |
| Expired card icon — Dark | `#BDC4D1` on `#292B30` | **8.07:1** | Yes |
| `LIVE` / `HDR` badge worst case (white over 56% black scrim on `#FFFFFF`) | `#FFFFFF` on `#707070` | **4.94:1** | Yes |
| Audio toggle worst case (white over 58% black scrim on `#FFFFFF`) | `#FFFFFF` on `#6B6B6B` | **5.32:1** | Yes |

---

## 3. Interaction, State Machine & Security Semantics

### HDR Gain-Map Preservation & Decoding
- **Upload compression (`MumboImageCompressor.compressSync`):**
  - Detects embedded Apple (`kCGImageAuxiliaryDataTypeHDRGainMap`) and ISO 21496-1 (`kCGImageAuxiliaryDataTypeISOGainMap`, gated with `#available(macOS 15.0, iOS 18.0, *)`) gain maps.
  - Downscales primary SDR and HDR/gain-map data within `maxDimension` (`2048px`) and steps JPEG quality down (`0.95` → `0.35`) to satisfy `maxBytes` (`10 MiB`).
  - Exports in **Display P3** color space while scrubbing privacy-sensitive `{GPS}`, `{IPTC}`, `{MakerApple}`, `EXIF.UserComment`, `TIFF.Make`, and `TIFF.ImageDescription` metadata (`kCGImageDestinationPreserveGainMap: true` with `kCFNull` clears).
  - Non-HDR images and animated GIFs stay on their existing fast path.
  - **E2EE channels:** `preserveHDRGainMap: false` strips HDR gain maps client-side before upload, and `MumboSessionStore.uploadImageAttachment(..., isHDR: true)` fails closed with `409 e2ee_attachment_plaintext_forbidden`.
- **Decoding & display:**
  - `MumboImageIODecoder.decodeThumbnail(..., decodeHDR: true)` requests `kCGImageSourceDecodeRequest: kCGImageSourceDecodeToHDR` with safe SDR fallback if ImageIO returns `nil`.
  - SwiftUI applies `.allowedDynamicRange(isHDR ? .high : .standard)` (value parameter — zero `_ConditionalContent`) on single, stack, grid, and fullscreen image views so SDR rendering is completely unchanged.

### Live Photo Capture, Inline Playback & Voice-Call Mute Policy
- **iOS capture:** `.photosPicker` uses `matching: .any(of: [.images, .livePhotos])` with `preferredItemEncoding: .current`; `PHLivePhoto` resources extract paired still + `.mov` video off the main thread via `PHAssetResourceManager`.
- **macOS import:** File importer and drag-and-drop accept `.pvt` Live Photo bundles and same-stem still + `.mov`/`.mp4` pairs (e.g., `IMG_1234.HEIC` + `IMG_1234.MOV`). Standalone unmatched videos remain rejected by `MumboComposerLayout.partitionFileSelection`.
- **Metadata sanitization:** `MumboLivePhotoVideoSanitizer.sanitizeOffMainThread` enforces `<= 6_000 ms` duration and `<= 15 MiB` cap, exports passthrough with `metadata = []` and `metadataItemFilter = .forSharing()` inside a `0700` temp directory with `0600` files, and removes temp dirs immediately via `defer`.
- **E2EE Live Photos:** Plaintext Live Photo video uploads are never sent to E2EE channels (`MumboSessionStore.uploadLivePhotoVideo` fails closed with `409 e2ee_attachment_plaintext_forbidden`); `MessagesView` skips companion video upload, keeps the still upload intact, and displays a non-fatal localized notice.
- **Inline playback state machine (`MumboLivePhotoPlaybackState`):**
  - **macOS:** Pointer hover begins muted playback (`isHoverTriggered: true`), loading `variant=live_video` once into `MumboLiveVideoTempStore` (`0700` dir / `0600` file). Exiting hover stops playback, resets `hasExplicitUserUnmute`, and deletes the temp file.
  - **iOS:** Long-press (`0.35s`) triggers playback with selection haptic feedback; pressing again stops playback.
  - **Voice call / deafened auto-mute:** When `isVoiceCallActive || isAudioOutputMuted`, playback **always** starts muted (`defaultMuted == true`). An explicit user tap on the audio toggle unmutes only for the current playback session and resets to muted on `endPlayback()`.
  - **Audio isolation (`#578`):** Inline video playback uses `AVPlayerLayer` with `player.isMuted` and **never** touches LiveKit `AudioManager` or microphone capture.
  - **Teardown safety (`#554`):** `dismantleNSView` / `dismantleUIView` and `deinit` pause the player, detach `AVPlayerLayer`, clear `replaceCurrentItem(with: nil)`, and remove notification observers.
- **Fullscreen / Quick Look:**
  - SDR and HDR still images continue using native `QLPreviewPanel` (macOS) / `QLPreviewController` (iOS) with `0600` exported files.
  - Live Photo attachments open `MumboLivePhotoFullscreenOverlay` (HDR `.allowedDynamicRange(.high)` + companion video playback, explicit audio toggle, `Escape` / `Space` / Close dismissal, and deterministic `0600` temp file cleanup on dismiss).

### Expired-Media UX (`HTTP 410 Gone` / `attachment_expired`)
- `MumboAPIError.isAttachmentExpired` matches `statusCode == 410`.
- `AttachmentPrefetchCache.markExpired(attachmentID:)` evicts disk and memory entries across all variants, cancels in-flight tasks, transitions state to `.expired` (never `.failed`), and blocks `enqueueEagerOriginalDownloads` and `retryOriginalDownload` from ever retrying.
- `MumboQuickLookOpenGate.evaluate(state: .expired)` returns `.blockedExpired`, preventing Quick Look / Spacebar open.
- `MumboSessionStore.loadAttachmentData` evicts all variants from `MumboAttachmentCache` on `410 Gone` and rethrows without corrupting cached state for other identities or servers.

### Reduce Motion & VoiceOver Semantics
- **Reduce Motion:** Playback entry/exit uses opacity crossfade without spring scale bounce (`accessibilityReduceMotion`).
- **VoiceOver labels & hints:**
  - Single/stack/grid labels announce `"Live Photo"`, `"HDR"`, dimensions/index, and `"Media expired"` (localized in `en` & `zh-Hans`).
  - Hints announce `"Hover to play Live Photo"` (macOS) / `"Hold to play Live Photo"` (iOS) and `""` when expired.
  - Audio toggle exposes `"Mute Live Photo"` / `"Unmute Live Photo"` (`"静音实况照片"` / `"取消静音实况照片"`).
  - Expired placeholder uses `.accessibilityElement(children: .combine)` announcing `"Media expired"` (`"图片已过期"`).

---

## 4. Cross-Platform Replication Checklist (`hlp-3`..`hlp-6`)
- Preserve the translucent `LIVE` + `HDR` badge geometry, `0.56` dark scrim, and corner assignments with zero collision against `1 / N` and grid-toggle controls.
- Default Live Photo playback muted during active voice calls, deafened state, or hover previews, with an explicit per-playback audio toggle that never interrupts voice transport audio.
- Transition HTTP `410 Gone` to a terminal `.expired` state (evicting cached bytes, blocking retries and viewer open) and render the calm muted `"Media expired"` / `"图片已过期"` card with `>= 4.5:1` contrast in both Light and Dark modes.
- Strip GPS/location metadata from uploads and fail closed on plaintext HDR/Live Photo uploads to E2EE channels.
