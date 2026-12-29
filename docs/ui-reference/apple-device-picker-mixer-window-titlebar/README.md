# Audio Device Pickers, Standalone Mixer Window & Decluttered macOS Titlebar UI Reference

> **Source baseline:** `clients/apple/` (macOS 14+ / iOS 17+, SwiftUI + native Material / Window scenes).  
> **Related Issue / PR:** `#393` (merged via PR `#401`: `feat(apple): fix blank audio device pickers with System Default option, make macOS Mixer a standalone Window, and declutter titlebar with Leave button`).  
> **Screenshot archive:** `#403` (2× Retina Light/Dark macOS captures rendered from real `MumboUI` views with pure synthetic demo data).  
> **Cross-platform rule:** Android / Windows / Linux / Web must follow [`docs/UI_DESIGN_RULES.md`](../../UI_DESIGN_RULES.md) when replicating these layouts and interactions on their native UI SDKs.

---

## 1. Screenshots (Light & Dark Synthetic Captures, 2× Retina)

| Surface / State | Light Mode | Dark Mode | Real `MumboApp` Scene / PNG (`px`, 2×) |
| --- | :---: | :---: | :---: |
| `PreferencesView` → `Audio` tab (`preferences-audio`, scrolled to `Voice Processing`: `Audio Bitrate`, `Hi-Res Audio`, `Echo Cancellation / Noise Suppression`, `Non-Ducking Desktop Voice Mode`, `Voice Processing Backend`, `Auto Gain Control`; cross-linked by [`desktop-non-ducking-audio`](../desktop-non-ducking-audio/README.md)) | ![macOS Preferences Audio Light](screenshots/macos-preferences-audio-light.png) | ![macOS Preferences Audio Dark](screenshots/macos-preferences-audio-dark.png) | `Settings(PreferencesView.audio)` (`1800 × 1136` px) |
| Standalone macOS `Audio Plugin Mixer` window (`audio-mixer`, `showsBackButton: false`, `Local Monitor · Zero network uplink`, 4-track sidebar, live VU meters, 2-plugin chain, preset toolbar) | ![macOS Standalone Audio Plugin Mixer Window Light](screenshots/macos-mixer-window-light.png) | ![macOS Standalone Audio Plugin Mixer Window Dark](screenshots/macos-mixer-window-dark.png) | `Window(audio-mixer)/AudioPluginMixerView` (`1680 × 1160` px) |
| Connected macOS main window with `#472` concentric 3-button titlebar pill (`Deafen \| Mute \| Leave` when in voice, icon-only red `phone.down.fill` hangup) (`connected-chat`) | ![macOS Decluttered Titlebar Connected Light](screenshots/macos-titlebar-connected-light.png) | ![macOS Decluttered Titlebar Connected Dark](screenshots/macos-titlebar-connected-dark.png) | `WindowGroup(Mumbo)/ConnectedSplitView/MessagesView` (`2200 × 1640` px) |

### Capture Provenance & Parity Check (`#787`)

- **Capture environment:** Real `MumboApp` executable via staged `MumboUIReferenceCapture.app` (`host_macos=27.3.1`, `linked_sdk=27.3`, `sdk_build=26C57`, `macOS Version 27.3.1 (Build 26C91)`, arm64), `/usr/sbin/screencapture -x -o -l <windowNumber>` via WindowServer composition (zero `cacheDisplay` / `ImageRenderer` fallback, `--backdrop gradient`).
- **Reproducible commands:**
  - `scripts/capture-macos-ui-reference.sh --scenario preferences-audio --scheme both --backdrop gradient --out-dir /tmp/mumbo-real-captures`
  - `scripts/capture-macos-ui-reference.sh --scenario audio-mixer --scheme both --backdrop gradient --out-dir /tmp/mumbo-real-captures`
  - `scripts/capture-macos-ui-reference.sh --scenario connected-chat --scheme both --backdrop gradient --out-dir /tmp/mumbo-real-captures`
- **Window & assertion log (`NSApp.isActive == true && window.isKeyWindow == true` for all 6 captures):**
  - `preferences-audio`: light `windowNumber=31416`, `343874` B; dark `windowNumber=31436`, `479755` B.
  - `audio-mixer`: light `windowNumber=31457`, `389533` B; dark `windowNumber=31473`, `415373` B.
  - `connected-chat`: light `windowNumber=31056`, `888900` B; dark `windowNumber=31072`, `854243` B.
- **Layout & control-placement parity check:** Visually inspected all 6 Light & Dark PNGs.
  - `preferences-audio`: active red close button verified (minimize/zoom are disabled per standard macOS `Settings` windows), `Audio` tab selected, `Voice Processing` section rendered crisply with `Non-Ducking Desktop Voice Mode` enabled and `Configured: WebRTC software AEC3 (non-ducking when connected)`. Note: because capture mode scrolls to `#voice-processing` (`MumboReferenceCaptureMode.swift`), the top `Audio Devices` pickers are scrolled above the fold in this view.
  - `audio-mixer`: active full-color red/yellow/green traffic lights, Liquid Glass sidebar toggle, `IN`/`MON`/`M1`/`M2` meters (`48 kHz · 480f`), `Reference Voice EQ` + `Warm Optical Compressor`, active `+ Add` button. Note: `Apply P...` truncates slightly in the bottom toolbar at the default `840pt` window width (real production layout).
  - `connected-chat`: active full-color red/yellow/green traffic lights, unclipped concentric `Deafen | Mute | Leave` Liquid Glass pill, red unread badges (`1` on Maya DM, `3` on `#Lobby (E2EE)`).
- **Synthetic fixture attestation:** 100% synthetic entities (`Demo Server`, `Mumbo HQ`, `Studio A`, `Lobby (E2EE)`, `Alex`, `Maya`, `Sam`, `Pat`, `Bob`, `Studio Reference Mic`, `Desk Monitor Speakers`, `Reference Voice EQ`, `Warm Optical Compressor`, `Broadcast Peak Limiter`), RFC 2606 domains (`demo.example.org`, `voice.example.test`). Zero real hosts, device serials, credentials, tokens, local paths, or PII.
- **Platform scope:** `PreferencesView` shares the exact same `MumboAudioDevice.systemDefaultDisplayLabel(devices:)` and `MumboAudioDevice.pickerSelection(selectedID:in:)` logic across macOS and iOS (`clients/apple/Sources/MumboUI/PreferencesView.swift`). Captures show the macOS 27 Aqua / Dark Aqua presentation.

---

## 2. Layout Metrics & Design Tokens

| Surface / Component | Layout & Dimensions | Styling / Semantics |
| --- | --- | --- |
| `PreferencesView` → `Audio Devices` | Always renders `Input (Microphone)` and `Output (Speaker)` `Picker` controls (even while disconnected from voice channels). First row is `System Default` (or `System Default (<active OS default name>)`), followed by `Divider()` when hardware devices exist, then enumerated devices (`<name> (Default)` on the current OS default device). | Tag sentinel `MumboAudioDevice.systemDefaultID` (`"__mumbo_system_default__"`). Selection binding uses `MumboAudioDevice.pickerSelection(selectedID:in:)` so closed pickers never render blank. |
| Standalone macOS `Audio Plugin Mixer` window | Dedicated singleton SwiftUI `Window("Audio Plugin Mixer", id: MumboWindowID.audioMixer)` scene (`defaultSize: 840 × 580`, `minWidth: 760, minHeight: 500`, `.windowResizability(.contentMinSize)`). Respects `preferences.colorSchemeOption.preferredColorScheme`. | `AudioPluginMixerView(..., showsBackButton: false)` omits redundant `< Channels` / `< Back` modal chrome. Keeps `.regularMaterial` header with mode dot (`Local Monitor · Zero network uplink` / `In Call` / `Mic Idle`) and `Add Plugin` CTA. |
| Decluttered macOS titlebar `.toolbar` | Attached to the `NavigationSplitView` detail pane with `ToolbarItemGroup(placement: .primaryAction)` so items span full window width with zero overflow at default `1100pt` width. Contains at most 6 controls: `Mute`, `Deafen`, `Leave` (only when `store.isVoiceActive`), `Audio Mixer`, `Preferences`, and `More` (`ellipsis.circle`). | `Leave` uses a red capsule (`Color.red`, white `phone.down.fill`, `28 × 22pt`). `More` menu houses: `Connection Stats & Server Info`, `Moderation Console` submenu, `Show/Hide Hidden Channels`, `Create Channel`, `Refresh`, and destructive `Disconnect from Server`. |
| `activeChannelVoiceBar` (channel header) | Retains channel icon/title/status, `Info`, `Edit`, `Pin`, active media toggles (`Share` / `Camera` / `Streams` when joined), and `Join Voice` (when not joined). | Red `Leave` button removed from the channel header and relocated to the window titlebar. |

---

## 3. Interaction & State Logic

1. **System Default Audio Route Tracking:**
   - `LiveKitVoiceTransport` tracks `followsSystemDefaultInput` and `followsSystemDefaultOutput` (both `true` by default).
   - While following System Default, `selectedInputDeviceID` / `selectedOutputDeviceID` stay `nil` and CoreAudio default changes dynamically update `inputDevices` / `outputDevices`, the `System Default (<name>)` label, `AudioManager.shared.inputDevice` / `outputDevice`, and `LocalMonitorAudioEngineDriver`.
   - Selecting a specific hardware device pins its UID. If that device is later unplugged, refresh and route-change handlers fall back cleanly to System Default (`nil`), and `MumboAudioDevice.pickerSelection` guarantees non-blank rendering.
   - `PreferencesView.onAppear` and `audioTab.onAppear` call `store.refreshAudioDevices()`, which enumerates macOS CoreAudio devices immediately even before joining a voice channel or granting microphone capture permission.
2. **Standalone Mixer Window Routing & Lease Lifecycle:**
   - **macOS:** Toolbar Mixer button, participant context menu `"Audio Mixer"`, `Preferences` → `Audio Rack` → `"Open Audio Plugin Mixer…"`, `.mumboOpenAudioMixer`, and `Voice` → `"Audio Plugin Mixer…"` (`⌘⇧E`) all invoke `openWindow(id: MumboWindowID.audioMixer)` without replacing the main channel detail pane and without dismissing Preferences/Settings.
   - Opening the Mixer window acquires `.audioMixer` local monitor lease; closing it releases `.audioMixer` cleanly on both `NSWindow.willCloseNotification` (matching the hosting window) and `.onDisappear` without closing the main window or Preferences.
   - **iOS / iPadOS:** Retains `MumboWorkspacePage.audioMixer` in-window navigation with the `< Channels` / `< Back` button (`showsBackButton: true`).
