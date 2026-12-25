# Chat Liquid Glass Restyle, Aspect-Ratio Images & Native Preview / QuickLook UI Reference

> **Source baseline:** `clients/apple/Sources/MumboUI/{MessagesView.swift,ImageAttachmentSupport.swift}` (macOS 14+ / iOS 17+, SwiftUI + Liquid Glass on OS 26+ with `.regularMaterial` / `.ultraThinMaterial` fallback on earlier OSes).  
> **Related Issue:** `#473` (`feat(apple): open images in native Preview/QuickLook, preserve original image aspect ratio, and restyle chat with NeoMumble rounded Liquid Glass`).  
> **Cross-platform rule:** Android (Jetpack Compose), Windows (WinUI 3), Linux (GTK4/libadwaita), and Web must follow [`docs/UI_DESIGN_RULES.md`](../../UI_DESIGN_RULES.md) when replicating these layouts, tokens, and interaction rules on their native UI SDKs.

---

## 1. Screenshots (Light & Dark Synthetic Captures, 2× Retina)

| View / State | Light Mode | Dark Mode | Dimensions (pt) |
| --- | :---: | :---: | :---: |
| Channel chat (`MessagesView`): floating `Load earlier messages` pill, friend pink tinted glass bubble + heart + note capsule, system event pills, vibrant NeoMumble blue outgoing bubble with white underlined link, incoming glass bubble with escaped `<b>literal</b>`, aspect-ratio-preserving `16:9` / `9:16` / `1:1` image cards, and floating rounded Liquid Glass composer bar | ![Chat Light](screenshots/macos-messages-chat-light.png) | ![Chat Dark](screenshots/macos-messages-chat-dark.png) | `600 × 980` |
| Direct message mode: purple tinted `PM from` / `PM to` cards, aspect-fitted image attachment card, failed `Not sent` bubble with red `Retry` CTA, and purple `PM to Maya` composer banner pill | ![DM Light](screenshots/macos-messages-dm-light.png) | ![DM Dark](screenshots/macos-messages-dm-dark.png) | `600 × 540` |

> **Synthetic demo data & capture notes (zero real credentials / zero PII):**
> - Rendered directly from real `MumboUI` `MessagesView` and `ImageAttachmentCardView` using an offscreen `NSHostingView` window and `screencapture -x -o -l <windowID>` on macOS 27.3.
> - All messages, users (`Maya`, `Alex`, `Sam`, `Pat`), channel (`Studio-Lobby`), RFC 2606 links (`https://example.org/...`), and procedural PNG attachments (`640×360` 16:9 landscape, `300×520` 9:16 portrait, `360×360` 1:1 square, `480×270` DM gain staging curve) are 100% synthetic.

---

## 2. Layout Metrics & Design Tokens (`MumboChatStyle` & `MumboImageAspectSizer`)

| Token / Component | Value / Metrics | Surface / Semantic Styling |
| --- | --- | --- |
| Timeline `LazyVStack` | `groupSpacing: 12pt`, `messageSpacing: 4pt`, `padding: 16h / 12v`, `oppositeBubbleMinSpacer: 48pt` | `pinnedViews: [.sectionHeaders]`; auto-scroll bottom-lock threshold **`24.0pt`** |
| Floating `Load earlier` / `New messages` / System event pill | `Capsule()`, `padding: 12–14h / 5–6v` | `ChatGlassCapsuleModifier`: OS 26+ `.glassEffect(.regular.interactive(), in: Capsule())`, fallback `.ultraThinMaterial` + `1pt` hairline stroke (`black@0.08` Light / `white@0.12` Dark); subtle drop shadow in Light mode only |
| Sticky group header (`stickyGroupHeader`) | `Capsule()`, `padding: 10h / 4v`, avatar `18×18pt` | Same `ChatGlassCapsuleModifier`; friend heart `.pink`, note pill `primary@0.08`, monospaced timestamp |
| Message bubbles (`ChatBubbleGlassModifier`) | `RoundedRectangle(cornerRadius: 18, continuous)`, `padding: 14h / 9v` | **Outgoing (regular):** vibrant blue gradient (`rgb(0.08, 0.54, 1.0)` → `rgb(0.02, 0.44, 0.96)`), crisp white text, white underlined links, `white@0.22` inline code pill, `0.75pt` top specular stroke (remains vibrant blue even in unfocused macOS windows).<br>**Incoming (regular):** translucent Liquid Glass neutral / `.regularMaterial` + hairline border.<br>**Friend:** pink glass wash + `pink@0.36` `1pt` border.<br>**PM:** purple glass wash + `purple@0.42` `1pt` border.<br>**Failed:** red glass wash + `red@0.48` `1pt` border + red `Retry` CTA. |
| Inline image attachment (`ImageAttachmentCardView`) | **`maxWidth: 280pt`, `maxHeight: 240pt`**, `minTapDimension: 44pt`, `cornerRadius: 16pt` (continuous) | `.scaledToFit()` inside exact aspect-preserving dimensions computed from `MumboAttachment.width/height` (zero layout jump) or decoded pixel size; never upscales smaller images past `1×` by default; guards against `0`/negative/`NaN`/`Inf` dimensions; subtle `.ultraThinMaterial` backing + `1pt primary@0.10` stroke + `black@0.08 r=6 y=2` shadow |
| Pending composer attachment tile | **`maxWidth: 84pt`, `maxHeight: 58pt`**, `minTapDimension: 44pt`, `cornerRadius: 12pt` (continuous) | `.scaledToFit()` preserving aspect ratio; `.ultraThinMaterial` progress overlays (`Opt…` / `Up…`); red retry overlay on failure |
| Floating composer bar (`composerArea`) | Attached via `.safeAreaInset(edge: .bottom, spacing: 0)`, `padding: 14h / 10v`, **no hard `Divider()`** | Subtle vertical fade gradient lets messages softly scroll behind translucent glass controls |
| Composer icon buttons (`Photos` iOS / `Attach` / `Paste`) | **`34 × 34pt`** `Circle()` | `ChatCircularGlassButtonModifier`: OS 26+ `.glassEffect(.regular.interactive(), in: Circle())`, fallback `.regularMaterial` + `1pt` hairline stroke (no `.buttonStyle(.bordered)`) |
| Composer text field | `RoundedRectangle(cornerRadius: 20, continuous)`, `minHeight: 34pt`, `padding: 14h / 8v`, `1...5` lines | `.textFieldStyle(.plain)` + `.focusEffectDisabled()` inside `ChatComposerFieldGlassModifier` (accent border highlight `accentColor@0.55` `1.5pt` on focus; no `.roundedBorder`) |
| Send button | **`34 × 34pt`** `Circle()`, `arrow.up` (`15pt`, `.semibold`) | Enabled: vibrant blue gradient + white icon + `blue@0.32 r=6 y=2` glow. Disabled: muted glass circle. |

---

## 3. Interaction & Security Logic

### Native Image Viewing (Replaces Custom In-App Gallery Sheet)
- **macOS:** Clicking an image card displays an inline loading spinner overlay while fetching full-resolution (`.original`) bytes, exports them through `MumboPreviewFileExporter`, and opens the file via `NSWorkspace.shared.open(fileURL)` (Preview.app / user's default system image viewer). If opening fails, surfaces a dismissible inline red capsule notice.
- **iOS / iPadOS:** Clicking an image card fetches the tapped full-resolution image (plus sibling attachments in the same message for swipe navigation), exports them via `MumboPreviewFileExporter`, and presents native `QLPreviewController` (`QuickLook`) inside `.fullScreenCover` with native pinch/zoom, Share, and Markup. Dismissing QuickLook immediately cleans up exported files.
- **Legacy symbol compatibility:** `FullScreenImageGalleryView` remains exported in `ImageAttachmentSupport.swift` to avoid breaking external API callers, though `MessagesView` routes image taps strictly to native Preview / QuickLook.

### Scoped Temporary File Exporter (`MumboPreviewFileExporter`)
1. Creates an isolated directory under `FileManager.default.temporaryDirectory` (`mumbo-preview-<uuid>/`) with POSIX permissions **`0700`**.
2. Sanitizes untrusted filenames via `MumboImageCompressor.sanitizedSaveFilename` plus strict character allowlist (`[A-Za-z0-9_-]`), strips path traversal (`..`, `/`, `\`), null bytes, colons, and quotes, caps stem length at `80` characters, and enforces MIME-matched extensions (`.png`, `.jpg`, `.gif`, `.webp`, `.heic`, `.tiff`, fallback `.jpg`).
3. Verifies resolved file path stays strictly inside the scoped directory (`isURLInsideDirectory`), deduplicates collisions, and creates files directly with POSIX permissions **`0600`**.
4. Automatically cleans up exported files on iOS QuickLook dismissal (`onDismiss` / `onDisappear` only when no cover is active), `deinit` for scoped exporters, `NSApplication`/`UIApplication.willTerminateNotification` (macOS uses process-scoped `MumboPreviewFileExporter.shared` so Preview.app can finish opening and reading files across view disappear/channel switches), plus a best-effort stale-directory sweep for abandoned `mumbo-preview-*` dirs older than 1 hour.

---

## 4. Cross-Platform Replication Checklist
- Use each platform's native image viewer / previewer instead of reimplementing a custom lightbox where supported (Windows default Photos / shell open, Linux `xdg-open`, Android Photo Picker / Intent `ACTION_VIEW` via `FileProvider` with read-only grant, Web native modal/download fallback).
- Enforce aspect-ratio-preserving `.scaledToFit()` bounds (`280×240` equivalent dp/px, min tap target `44pt/dp`) with zero cropping or distortion.
- Recreate continuous rounded `18pt` glass bubbles, vibrant blue outgoing bubbles with crisp white underlined links, floating capsule sender/system pills, borderless rounded composer pill, circular `34pt` icon buttons, and soft bottom fade without hard horizontal dividers.
