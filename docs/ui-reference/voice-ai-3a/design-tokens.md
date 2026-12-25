# Voice AI & BVC Design Tokens (Apple-First Reference)

Exact layout metrics, radii, spacing, typography, and semantic color tokens implemented in `clients/apple/Sources/MumboUI/VoiceEnhancementSettingsSection.swift` and `VoiceprintEnrollmentSheet.swift`.

---

## 1. Surface & Corner Radius Tokens

| Component | Corner Radius | Fill (Light / Dark Adaptive) | Border Stroke |
| --- | ---: | --- | --- |
| Tier Option Row (Unselected) | `12 pt` (continuous) | `Color.primary.opacity(0.03)` | `Color.primary.opacity(0.06)`, `1 pt` |
| Tier Option Row (Selected) | `12 pt` (continuous) | `Color.accentColor.opacity(0.08)` | `Color.accentColor.opacity(0.35)`, `1 pt` |
| Status Banner (Hi-Res Bypass) | `12 pt` (continuous) | `Color.indigo.opacity(0.12)` | None |
| Status Banner (`RTF > 0.5` Degraded / Error) | `12 pt` (continuous) | `Color.orange.opacity(0.14)` | None |
| Privacy Shield Card | `14 pt` (continuous) | `Color.green.opacity(0.10)` | None |
| Model Manager Card | `14 pt` (continuous) | `Color.primary.opacity(0.035)` | `Color.primary.opacity(0.08)`, `1 pt` |
| Guided Prompt & Live Meter Card | `16 pt` (continuous) | `Color.primary.opacity(0.05)` | None |
| Status Pill Badge | `Capsule()` (`999 pt`) | Semantic color at `14%–20%` opacity | None |
| Primary Action CTA (Sheet) | `Capsule()` (`999 pt`) | System `.borderedProminent` accent | None |

---

## 2. Spacing & Sizing Metrics

| Metric | Value | Usage |
| --- | ---: | --- |
| Sheet Content Max Width | `460 pt` | Centered column in `VoiceprintEnrollmentSheet` |
| macOS Sheet Minimum Size | `460 × 540 pt` | `.frame(minWidth: 460, minHeight: 540)` |
| Sheet Outer Padding | `24 pt` | Outer margin around `ScrollView` content |
| Sheet Section Stack Spacing | `18 pt` | Vertical rhythm between header, privacy card, and phase content |
| Banner / Row Inner Padding | `10–12 pt` | Status banners, tier cards, model manager card |
| Tier Row Vertical Gap | `6 pt` | Gap between consecutive tier cards |
| Badge Horizontal / Vertical Padding | `8 pt` / `3 pt` | Tier status capsule pills |
| Enrollment Progress Ring Diameter | `116 pt` | `10 pt` round-cap stroke, `0.12s` `.easeOut` trim animation |
| Live Audio Meter Height | `20 pt` | `AudioBarView` inside enrollment sheet |

---

## 3. Typography Tokens

| Element | Font Style | Weight / Modifiers |
| --- | --- | --- |
| Sheet Title | `.title2` (`.rounded`) | `.bold` |
| Progress Ring Timer | `.title2` | `.bold`, `.monospacedDigit()` |
| Banner / Card Headline | `.subheadline` | `.semibold` |
| Selected Tier Title | `.subheadline` | `.semibold` |
| Unselected Tier Title | `.subheadline` | `.regular` |
| Guided Reading Prompt | `.body` | `.medium`, centered |
| Model Name / Meter Title | `.caption` | `.semibold` |
| Descriptions, Byte Counts, Timestamps | `.caption` / `.caption2` | `.secondary`, `.monospacedDigit()` for numbers |
| Tier Status Pill | `.caption2` | `.medium` |

---

## 4. Semantic Color Mapping

| State / Badge | Foreground | Background Fill | SF Symbol |
| --- | --- | --- | --- |
| Built-in (`Off`, `Standard`) | `.secondary` | `.secondary` @ `14%` | `checkmark.seal` |
| Ready (Models + Voiceprint Verified) | `.green` | `.green` @ `16%` | `checkmark.circle.fill` |
| Not Downloaded | `.blue` | `.blue` @ `14%` | `arrow.down.circle` |
| Voiceprint Required | `.orange` | `.orange` @ `16%` | `person.wave.2` |
| Bypassed (Hi-Res / `music_hifi`) | `.indigo` | `.indigo` @ `16%` | `music.note` |
| Degraded Fallback (`RTF > 0.5`) | `.orange` | `.orange` @ `20%` | `exclamationmark.triangle.fill` |
| Privacy Shield | `.green` | `.green` @ `10%` | `lock.shield.fill` |
| Ring Progress (`< 5.0s` / `>= 5.0s`) | `.indigo` / `.green` | Track: `.primary` @ `10%` | — |
