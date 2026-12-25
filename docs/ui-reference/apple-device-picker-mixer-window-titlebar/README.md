# Audio Device Pickers, Standalone Mixer Window & Decluttered macOS Titlebar UI Reference

> **Source baseline:** `clients/apple/` (macOS 14+ / iOS 17+, SwiftUI + native Material / Window scenes).  
> **Related Issue:** `#393` (`feat(apple): fix blank audio device pickers with System Default option, make macOS Mixer a standalone Window, and declutter titlebar with Leave button`).  
> **Cross-platform rule:** Android / Windows / Linux / Web must follow [`docs/UI_DESIGN_RULES.md`](../../UI_DESIGN_RULES.md) when replicating these layouts and interactions on their native UI SDKs.

---

## 1. Screenshots Status

GUI screenshot capture (`Light` / `Dark` 2× Retina PNGs) was **not** run in this headless CLI build environment. Per repository policy, no placeholder PNG files were committed. Updated Light/Dark captures should be added in a follow-up GUI verification pass once rendered on a windowed macOS host.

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
