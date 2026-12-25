# Voice AI, Neural 3A & BVC UI Reference (Apple-First Benchmark)

Authoritative Apple-First UI/UX specification for **On-Device Neural 3A, Full-Tier BVC (L1/L2a/L2b), On-Demand Model Distribution, and Local Voiceprint Enrollment** (`docs/UI_DESIGN_RULES.md` Stage 1 & Stage 2, ADR 0006, Issue `#428`).

Windows (WinUI 3), Linux (GTK4/libadwaita), and Android (Jetpack Compose) MUST replicate the layout hierarchy, surface layering, semantic color cues, badge wording, and interaction state machine documented here using each platform's native UI SDK.

---

## 1. Authoritative Apple Implementation Entrypoints

- **Settings Section:** `clients/apple/Sources/MumboUI/VoiceEnhancementSettingsSection.swift` (mounted inside `PreferencesView.swift` -> `audioTab`)
- **Voiceprint Enrollment Sheet:** `clients/apple/Sources/MumboUI/VoiceprintEnrollmentSheet.swift`
- **Core Models & Watchdog:** `clients/apple/Sources/MumboCore/VoiceEnhancementModels.swift`
- **Model Downloader (SHA-256 + Mirrors):** `clients/apple/Sources/MumboCore/ModelDownloadManager.swift`
- **Device-Only Voiceprint Store:** `clients/apple/Sources/MumboCore/VoiceprintStore.swift`
- **Post-VAD Target-Speech AGC:** `clients/apple/Sources/MumboCore/TargetSpeechAGC.swift`
- **LiveKit Lock-Free Rack Slot:** `clients/apple/Sources/MumboLiveKit/VoiceEnhancementRackSlot.swift`

---

## 2. Information Architecture & Screen Inventory

### A. `VoiceEnhancementSettingsSection` (Inside Audio Preferences)

Ordered vertically inside a grouped form section titled **"Voice AI & Background Voice Cancellation"**:

1. **Conditional Hi-Res / Music Hi-Fi Auto-Bypass Banner** (shown when `hiResAudioEnabled == true` or `profile == .musicHiFi`):
   - Indigo translucent card (`12 pt` corner radius), SF Symbol `music.note.list`.
   - Explains that neural 3A, BVC, and Post-VAD AGC are automatically bypassed while preserving the user's persisted voice tier.
   - Disables tier selection controls while active without overwriting persisted `voiceEnhancementTier`.
2. **Conditional `RTF > 0.5` Auto-Degradation Banner** (shown when `runtimeState.isDegraded == true`):
   - Orange translucent card (`12 pt` corner radius), SF Symbol `exclamationmark.triangle.fill`.
   - Headline: `"Switched to Standard Fallback (RTF > 0.5)"` + real-time reason text.
   - Non-blocking actions: primary `"Retry <Tier>"` button and secondary `"Keep Standard"` button.
3. **5-Tier Selector + Status Cards**:
   - Canonical tiers in exact order:
     1. `Off` (`off`) — Badge: `Built-in`
     2. `Standard` (`standard`, default) — Badge: `Built-in`
     3. `Studio AI` (`studio_ai`, L1) — Badge: `Not Downloaded` or `Ready`
     4. `Voice Lock BVC` (`voice_lock_bvc`, L2a) — Badge: `Not Downloaded` -> `Voiceprint Required` -> `Ready`
     5. `Voice Isolation Pro TSE` (`voice_isolation_pro_tse`, L2b) — Badge: `Not Downloaded` -> `Voiceprint Required` -> `Ready`
   - When Hi-Res bypass is active, non-`Off` tiers display `Bypassed (Hi-Res)`.
   - When `RTF > 0.5` degradation is active, the degraded tier displays `Standard Fallback`.
4. **Local Voiceprint Management Row**:
   - Displays enrolled duration and update timestamp (NEVER raw float vectors or embedding hashes).
   - Primary button: `"Enroll Voiceprint (5–10s)"` (or `"Re-Enroll Voiceprint"` when enrolled) -> opens `VoiceprintEnrollmentSheet` via `.inputSettings` -> `.vadOnboarding` preserve-token handoff.
   - Destructive button (when enrolled): `"Clear Local Voiceprint"` with confirmation dialog emphasizing *"Stored on this device only and are never uploaded."*
5. **On-Demand Model Manager Card**:
   - Header showing total cache disk usage + `"Clear Cache"` confirmation action.
   - Per-model rows for canonical ADR 0006 models (`rnnoise.builtin.v1`, `deepfilternet3.standard.48k`, `silero.vad.v5`, `bvc.speaker.campplus.v1`, `bvc.tse.streaming.v1`):
     - Size + status label (`Built-in`, `Not Downloaded`, `Downloading XX%`, `Verifying SHA-256…`, `Ready (SHA-256 Verified)`, `Download Failed`).
     - Linear progress bar + received/total bytes while downloading.
     - Contextual action: `Download` / `Cancel` / `Delete` (trash icon).
   - Configurable HTTPS Mirror URL field (`Apply` + `Reset`), rejecting `http://` or embedded credentials (`user:pass@`).

### B. `VoiceprintEnrollmentSheet` (Modal Sheet, `460 × 540 pt` min on macOS)

1. **Header:** `person.wave.2.fill` (`38 pt`, indigo), rounded bold title `"Local Voiceprint Enrollment"`, subtitle.
2. **Device-Only Biometric Privacy Card:** Green translucent card (`14 pt` radius), `lock.shield.fill`, explicitly stating local Keychain `ThisDeviceOnly` storage, excluded from iCloud Backup, zero raw audio disk persistence, and zero server upload.
3. **Interactive State Machine:**
   - **Intro:** Live microphone meter (`AudioBarView`) + `Cancel` / `Start Enrollment` capsule button (disabled if mic permission denied).
   - **Recording:** `116 × 116 pt` circular progress ring (`0.0s -> 10.0s`, turns green at `>= 5.0s`), guided reading prompt card, live meter + optional ambient noise SNR warning banner, `Cancel` and `Finish Now` (enabled at `>= 5.0s`; auto-completes at `10.0s`).
   - **Processing:** `ProgressView` while computing L2-normalized local embedding; transient RAM buffer is immediately zeroed and released.
   - **Completed:** Green `checkmark.circle.fill`, enrolled speech duration summary, `"Done"` button.
   - **Failed:** Orange error banner (too noisy, insufficient speech, permission denied, storage error) + `Cancel` / `Try Again`.
4. **Audio Lease Lifecycle:** Acquires microphone lease ONLY while sheet is visible (`onAppear`), and ALWAYS cancels recording, zeroes RAM buffers, and releases the audio lease on `onDisappear`.

---

## 3. Interaction & State Machine

```mermaid
stateDiagram-v2
    [*] --> Intro: Open VoiceprintEnrollmentSheet (acquire audio lease)
    Intro --> Recording: Tap "Start Enrollment"
    Recording --> Recording: Ingest speech (level >= 0.08 & noise <= 0.28)
    Recording --> Processing: Tap "Finish Now" (>= 5.0s) or auto-complete (10.0s)
    Processing --> Completed: Local embedding saved & RAM zeroed
    Processing --> Failed: Low energy / store error (RAM zeroed)
    Failed --> Recording: Tap "Try Again"
    Intro --> [*]: Cancel / Dismiss (release lease)
    Recording --> [*]: Cancel / Dismiss (zero RAM & release lease)
    Completed --> [*]: Tap "Done" (release lease)
```

---

## 4. Accessibility & Localization Requirements

- Every tier row exposes combined VoiceOver label: `"<Tier Name>, <Badge Accessibility Summary>"` with `.isSelected` trait when active.
- The enrollment progress ring exposes `accessibilityLabel("Voiceprint capture progress")` and `accessibilityValue("<X.X> of 10 seconds")`.
- All cards and rows use `fixedSize(horizontal: false, vertical: true)` and Dynamic Type semantic fonts (`.title2`, `.headline`, `.subheadline`, `.body`, `.caption`, `.caption2`) with `.monospacedDigit()` for counters and byte sizes.

---

## 5. Screenshots Status

> [!NOTE]
> See [`screenshots/README.md`](./screenshots/README.md). Because this PR was authored on a headless Linux environment without a macOS GUI runner, live Light/Dark macOS 14+ and iOS 17+ Simulator screenshots are tracked for capture on a macOS runner in a follow-up capture pass. All synthetic demo data fixtures, exact design tokens ([`design-tokens.md`](./design-tokens.md)), and layout metrics are finalized here.
