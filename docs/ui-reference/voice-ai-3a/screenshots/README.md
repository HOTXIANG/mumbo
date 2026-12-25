# Voice AI & BVC Reference Screenshots (Pending macOS Runner Capture)

> [!NOTE]
> Issue `#428` was authored on a headless Linux environment where macOS 14+ / iOS 17+ Simulator GUI rendering is unavailable. Per `docs/UI_DESIGN_RULES.md` Stage 2, live Light and Dark PNG screenshots using **synthetic demo data only** are pending capture on a macOS runner.

## Planned Screenshot Matrix (Synthetic Data Only)

| Filename | Platform / Appearance | State Covered |
| --- | --- | --- |
| `macos-voice-ai-settings-light.png` | macOS 14+ Light | `VoiceEnhancementSettingsSection` with 5 tiers, `Studio AI` downloading, mirror URL field |
| `macos-voice-ai-settings-dark.png` | macOS 14+ Dark | `VoiceEnhancementSettingsSection` with `Voice Lock BVC` ready + enrolled local voiceprint |
| `macos-voice-ai-rtf-degraded-dark.png` | macOS 14+ Dark | `RTF > 0.5` auto-degradation banner with `Retry` / `Keep Standard` actions |
| `macos-voice-ai-hires-bypass-light.png` | macOS 14+ Light | Hi-Res / `music_hifi` auto-bypass banner and disabled tier picker |
| `macos-voiceprint-enrollment-dark.png` | macOS 14+ Dark | `VoiceprintEnrollmentSheet` at `6.2s / 10.0s` green ring (`Finish Now` enabled) |
| `ios-voice-ai-settings-dark.png` | iOS 17+ Compact Dark | Compact iPhone form layout for `VoiceEnhancementSettingsSection` |
| `ios-voiceprint-enrollment-light.png` | iOS 17+ Compact Light | Compact iPhone `VoiceprintEnrollmentSheet` with privacy shield card |
