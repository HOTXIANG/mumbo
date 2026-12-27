# Audio Device Pickers, Standalone Mixer Window & Decluttered macOS Titlebar UI Reference

> **Source baseline:** `clients/apple/` (macOS 14+ / iOS 17+, SwiftUI + native Material / Window scenes).  
> **Related Issue / PR:** `#393` (merged via PR `#401`: `feat(apple): fix blank audio device pickers with System Default option, make macOS Mixer a standalone Window, and declutter titlebar with Leave button`).  
> **Screenshot archive:** `#403` (2× Retina Light/Dark macOS captures rendered from real `MumboUI` views with pure synthetic demo data).  
> **Cross-platform rule:** Android / Windows / Linux / Web must follow [`docs/UI_DESIGN_RULES.md`](../../UI_DESIGN_RULES.md) when replicating these layouts and interactions on their native UI SDKs.

---

## 1. Screenshots (Light & Dark Synthetic Captures, 2× Retina)

| Surface / State | Light Mode | Dark Mode | Dimensions (px, 2×) |
| --- | :---: | :---: | :---: |
| `PreferencesView` → `Audio` tab (`Input (Microphone)` showing `System Default (Studio Reference Mic)`, `Output (Speaker)` showing `System Default (Desk Monitor Speakers)`) | ![macOS Preferences Audio Device Pickers Light](screenshots/macos-preferences-audio-light.png) | ![macOS Preferences Audio Device Pickers Dark](screenshots/macos-preferences-audio-dark.png) | `1520 × 1336` |
| Standalone macOS `Audio Plugin Mixer` window (`showsBackButton: false`, `Local Monitor · Zero network uplink`, 4-track sidebar, live VU meters, 3-plugin chain, preset toolbar) | ![macOS Standalone Audio Plugin Mixer Window Light](screenshots/macos-mixer-window-light.png) | ![macOS Standalone Audio Plugin Mixer Window Dark](screenshots/macos-mixer-window-dark.png) | `1680 × 1216` |
| Connected macOS main window with decluttered titlebar (`Mute`, `Deafen`, red `Leave` capsule, `Audio Mixer`, `Preferences`, `More` menu; channel header `Leave` removed) | ![macOS Decluttered Titlebar Connected Light](screenshots/macos-titlebar-connected-light.png) | ![macOS Decluttered Titlebar Connected Dark](screenshots/macos-titlebar-connected-dark.png) | `2200 × 1744` |

> **Synthetic demo data & capture notes (zero real user data / zero PII):**
> - All 6 PNGs were captured live via macOS `screencapture -x -o -l <windowID>` from real `MumboUI` views (`PreferencesView`, `AudioPluginMixerView`, `MumboWorkspaceView`) backed by `MockVoiceTransport`, `NoOpAudioSessionDriver`, and an in-memory stub `URLProtocol` using RFC 2606 reserved domains (`voice.example.test`, `lk.example.test`).
> - Synthetic entities only: server `Atlas Voice`; channels `Lobby`, `Design Review`, `Engineering`, `AFK`; users `Maya Chen`, `Alex Rivera`, `Jordan Lee`, `Samira Patel`; audio devices `Studio Reference Mic`, `Built-in Microphone`, `Wireless Headset Mic`, `Desk Monitor Speakers`, `Reference Headphones`, `Display Audio`; plugins `Studio Noise Gate`, `Parametric EQ`, `Vocal Compressor`, `Peak Limiter`; meter levels `IN -3 dBFS`, `MON -6 dBFS`, `M1 -5 dBFS`, `M2 -8 dBFS` (`48 kHz · 256f`).
> - Zero real device serial numbers, credentials, bearer tokens, private IPs, or local filesystem paths.
> - **Appearance & focus provenance:** Captured on macOS `27.3.1` (`26C91`) in verified focused active key-window state (`NSApp.isActive && window.isKeyWindow`) via macOS WindowServer (`/usr/sbin/screencapture -x -o -l <windowNumber>`, losslessly optimized 2× PNGs). All titled windows show full-color red/yellow/green traffic lights, vibrant active accent buttons (`+ Add`, active selections), and crisp active toolbar icons.
> - **Platform scope:** `PreferencesView` shares the exact same `MumboAudioDevice.systemDefaultDisplayLabel(devices:)` and `MumboAudioDevice.pickerSelection(selectedID:in:)` `Picker` logic across macOS and iOS (`clients/apple/Sources/MumboUI/PreferencesView.swift`). Captures above show the macOS 27 Aqua / Dark Aqua presentation; iOS compact `NavigationStack` capture is outside this macOS SwiftPM host.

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
