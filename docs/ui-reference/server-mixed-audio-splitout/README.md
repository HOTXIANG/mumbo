# Server-Mixed Downlink Audio & Per-User Track Split-Out UI Reference (Apple Benchmark)

> **Source baseline:** `clients/apple/` (macOS 14+ / iOS 17+, SwiftUI + Liquid Glass, 100% synthetic data via `MockVoiceTransport` + in-memory `MumboSessionStore`).
> **Tracking Issue:** `#1038` (ADR-0009: [`docs/adr/0009-server-side-mixed-downlink-audio.md`](../../adr/0009-server-side-mixed-downlink-audio.md)).
> **Cross-platform mandate:** Android (`#1041`), Web (`#1042`), Windows (`#1039`), and Linux (`#1040`) MUST faithfully replicate this Apple visual appearance, design token system, copy, and interaction state machine on their respective native UI SDKs per [`docs/UI_DESIGN_RULES.md`](../../UI_DESIGN_RULES.md), [`docs/adr/0002-native-client-sdks.md`](../../adr/0002-native-client-sdks.md), [`docs/ui-reference/apple-native-parity/README.md`](../apple-native-parity/README.md), and [`docs/ui-reference/liquid-glass-materials/README.md`](../liquid-glass-materials/README.md).

---

## 1. Real `MumboApp` Light / Dark Screenshots & Capture Provenance

All four baseline screenshots below were captured from the real `MumboApp` executable running production SwiftUI scenes seeded with 100% synthetic data (`MockVoiceTransport` + in-memory `MumboSessionStore`) in a focused active-key window (`NSApp.isActive == true && window.isKeyWindow == true`) via WindowServer composition (`/usr/sbin/screencapture -x -o -l <windowNumber>`). Zero dummy showcase apps, zero fake chrome, zero offscreen `cacheDisplay` / `ImageRenderer` fallbacks, and zero personal data or real hostnames are used.

| Surface & Production `MumboApp` Scene | Light Mode | Dark Mode | Dimensions (2×) |
| --- | :---: | :---: | :---: |
| **Preferences → Audio → Downlink Audio**<br>`Settings(PreferencesView.audio)`<br>Shows `Downlink Audio Mode` (`Server Mixed (Default)`), live-switch explanatory footnote, `Priority Speaker Ducking`, and `Sidetone`. | ![Preferences Audio Light](screenshots/preferences-audio-light.png) | ![Preferences Audio Dark](screenshots/preferences-audio-dark.png) | `1800 × 1136` px |
| **Audio Plugin Mixer → Remote Users**<br>`Window(audio-mixer)/AudioPluginMixerView`<br>Shows `Remote Users` sidebar (`Bob` selected with `1` plugin & high-contrast white-on-accent `Split Track · Local FX` badge; `Maya` unselected with neutral `Server Mix` badge), detail `MumboRemoteTrackMixHeaderCard` (`Split Track · Local FX`, disabled `Return to Server Mix` while active FX exists, inline explanation), `Track Sends`, meters, and active synthetic `Reference Vocal De-Esser`. | ![Audio Plugin Mixer Light](screenshots/audio-mixer-light.png) | ![Audio Plugin Mixer Dark](screenshots/audio-mixer-dark.png) | `1680 × 1160` px |

### Capture Provenance

- **Host OS & SDK:** `host_macos=27.3.1` (`macOS Version 27.3.1 (Build 26C91)`), `linked_sdk=27.3`, `sdk_build=26C57`.
- **App Bundle (relative to repo root):** `clients/apple/.build/out/Products/Debug/MumboUIReferenceCapture.app`.
- **Capture Method & Backdrop:** `/usr/sbin/screencapture -x -o -l <windowNumber>` via WindowServer, `--backdrop gradient`.
- **Per-Asset Active/Key Assertions:**
  - `screenshots/preferences-audio-light.png`: `scene="Settings(PreferencesView.audio)"`, `windowNumber=40477`, `appIsActive=true`, `windowIsKey=true`, `bytes=411603`.
  - `screenshots/preferences-audio-dark.png`: `scene="Settings(PreferencesView.audio)"`, `windowNumber=40489`, `appIsActive=true`, `windowIsKey=true`, `bytes=469647`.
  - `screenshots/audio-mixer-light.png`: `scene="Window(audio-mixer)/AudioPluginMixerView"`, `windowNumber=40623`, `appIsActive=true`, `windowIsKey=true`, `bytes=390047`.
  - `screenshots/audio-mixer-dark.png`: `scene="Window(audio-mixer)/AudioPluginMixerView"`, `windowNumber=40633`, `appIsActive=true`, `windowIsKey=true`, `bytes=426114`.
- **Reproducible Commands (run from repository root):**
  ```bash
  scripts/capture-macos-ui-reference.sh --scenario preferences-audio --scheme both --backdrop gradient --out-dir docs/ui-reference/server-mixed-audio-splitout/screenshots
  scripts/capture-macos-ui-reference.sh --scenario audio-mixer --scheme both --backdrop gradient --out-dir docs/ui-reference/server-mixed-audio-splitout/screenshots --no-build
  ```
- **Unreachable-Scenario Documentation Policy:** `scripts/` is intentionally unchanged per `#1038`. Surfaces that are modal/ephemeral and not exposed as standalone `MumboUIReferenceScenario` IDs (`UserAudioSettingsPopover` in `ChannelTreeView.swift` and `DownlinkAudioStatsRow` inside `UserStatsView.swift`) are specified below with exact control inventories, layout metrics, state matrices, and concrete SwiftUI symbol references.

---

## 2. Exact Light / Dark Design Tokens

All numeric metrics and alpha tokens below are read directly from `MumboAudioMixStyle`, `MumboAudioMixRouteBadge`, `DownlinkAudioModeSection`, `MumboPerUserAudioMixSection`, `DownlinkAudioStatsRow`, and `MumboRemoteTrackMixHeaderCard` in `clients/apple/Sources/MumboUI/AudioMixUI.swift`.

### 2.1 Route Badge Tokens (`MumboAudioMixRouteBadge`) — Tier 3 Scroll-Safe

> **Liquid Glass Scroll-Performance Red Line (`docs/ui-reference/liquid-glass-materials/README.md`):**
> `MumboAudioMixStyle.usesPerRowScrollingShader == false`. Route badges appear inside scrolling lists (`AudioPluginMixerView` track sidebar, `ChannelTreeView` popovers, compact strips) and **MUST** use flat alpha fills + `0.75 pt` hairline borders only. Mounting live refractive/blur shaders per row or per badge is strictly forbidden on every platform.

| Token / Property | `Server Mix` (Neutral) | `Split Track · Local FX` (Accent) | Selected Accent Row (`isOnAccentBackground: true`) |
| --- | --- | --- | --- |
| **SF Symbol** (`MumboAudioMixStyle`) | `waveform` | `slider.horizontal.3` | Inherits badge kind (`waveform` / `slider.horizontal.3`) |
| **Pending Indicator** (`isPending: true`) | Mini spinner (`ProgressView().controlSize(.mini)`) | Mini spinner (`ProgressView().controlSize(.mini)`) | Mini spinner tinted `Color.white` |
| **Typography** | `.caption2.weight(.semibold)` (single line, `.lineLimit(1)`) | `.caption2.weight(.semibold)` (single line, `.lineLimit(1)`) | `.caption2.weight(.semibold)` (single line, `.lineLimit(1)`) |
| **Shape & Corner Style** | `Capsule` (`.continuous`) | `Capsule` (`.continuous`) | `Capsule` (`.continuous`) |
| **Padding & Spacing** | `8 pt` horizontal, `3 pt` vertical, `4 pt` icon-to-text gap | `8 pt` horizontal, `3 pt` vertical, `4 pt` icon-to-text gap | `8 pt` horizontal, `3 pt` vertical, `4 pt` icon-to-text gap |
| **Hairline Border Width** | `0.75 pt` (`strokeBorder`) | `0.75 pt` (`strokeBorder`) | `0.75 pt` (`strokeBorder`) |
| **Light Foreground** | `Color.secondary` | `Color.accentColor` | `Color.white` (`#FFFFFF`) |
| **Light Fill** | `Color.primary` @ `0.08` alpha | `Color.accentColor` @ `0.14` alpha | `Color.white` @ `0.22` alpha |
| **Light Stroke** | `Color.primary` @ `0.14` alpha | `Color.accentColor` @ `0.32` alpha | `Color.white` @ `0.42` alpha |
| **Dark Foreground** | `Color.secondary` | `Color.accentColor` | `Color.white` (`#FFFFFF`) |
| **Dark Fill** | `Color.white` @ `0.11` alpha | `Color.accentColor` @ `0.22` alpha | `Color.white` @ `0.22` alpha |
| **Dark Stroke** | `Color.white` @ `0.18` alpha | `Color.accentColor` @ `0.42` alpha | `Color.white` @ `0.42` alpha |

### 2.2 Picker, Card, Warning & Footnote Tokens

| Element | Geometry / Typography | Light / Dark Semantic Style |
| --- | --- | --- |
| `DownlinkAudioModeSection` (`PreferencesView` → Audio) | Grouped `Form` `Section("Downlink Audio")`; native menu `Picker` row + optional inline `Switching downlink mode…` row (`spacing: 6 pt`, mini spinner) + footnote row (`spacing: 6 pt`, `.caption`, wraps vertically) | Native grouped section surface; disabled picker uses system disabled dimming; footnote text `Color.secondary` |
| Disabled Reason Leading Icon (`MumboDownlinkAudioPickerState.DisabledReason`) | `.caption` (Preferences) / `.caption2` (Popover & Mixer), `alignment: .top`, `spacing: 6 pt` / `4 pt`, `.accessibilityHidden(true)` | `.e2ee` → `lock.shield.fill` (`Color.secondary`); `.serverUnsupported` & `.mixerUnavailable` → `exclamationmark.triangle.fill` (`Color.orange`) |
| Scoped Single-Speaker Error Note (`MumboPerUserAudioMixSection`) | `HStack(alignment: .top, spacing: 4)`, icon `exclamationmark.triangle.fill` (`.caption2`) + error text (`.caption2`, multiline wrap) | `Color.orange` (strictly scoped to the affected user's section; never replaces room-wide controls) |
| `MumboRemoteTrackMixHeaderCard` (`AudioPluginMixerView` detail header) | `RoundedRectangle(cornerRadius: 14, style: .continuous)`, `14 pt` inner padding, `10 pt` vertical spacing, `person.wave.2.fill` (`Color.accentColor`) + `.headline` display name | Fill `Color.primary.opacity(0.045)`, `1 pt` `strokeBorder` `Color.primary.opacity(0.09)` (zero scrolling shaders) |
| Action Buttons (`Split Track`, `Return to Server Mix`, `Switch to Server Mixed`) | Full-width (`maxWidth: .infinity`), `.controlSize(.small)` on macOS; `minHeight: 44 pt` (`MumboAudioMixStyle.iosMinimumTouchTargetHeight`) on iOS | `Split Track` / `Return to Server Mix` → `.buttonStyle(.bordered)`; `Switch to Server Mixed` quick-switch → `.buttonStyle(.borderedProminent)` |
| Non-E2EE `Direct Per-User` Per-User Choice Control | Segmented `Picker` (`Server Mix` / `Independent Track`), `.pickerStyle(.segmented)` | Native segmented control; stays interactive even while user's default mode is `Direct Per-User` |
| `DownlinkAudioStatsRow` (`UserStatsView` → `Section("Media")`) | `LabeledContent("Downlink Audio")` with trailing `VStack(alignment: .trailing, spacing: 2)`; primary readout uses `.monospacedDigit()`; optional reason uses `.caption2` | Primary text `Color.primary`; reason text `Color.orange` when `reason == .mixerUnavailable`, else `Color.secondary` |

---

## 3. Control Inventory & Layout-Metric Tables (All Four Surfaces)

### 3.1 Surface A — `PreferencesView` → Audio Tab (`DownlinkAudioModeSection`)

- **Placement:** Immediately below `Section("Output")` and above `Section("Priority Speaker Ducking")` in `clients/apple/Sources/MumboUI/PreferencesView.swift`.
- **Scene:** `Settings(PreferencesView.audio)` (macOS grouped `Form`, `900 × 568` pt / `1800 × 1136` px @ 2×) / `NavigationStack` Audio detail (iOS).
- **Live Switching:** Changing the `Picker` calls `store.setDownlinkAudioMode(nextMode)` and triggers a live in-room `PUT /api/v1/channels/{id}/audio-mix/preferences` hot-switch with **zero reconnect and zero token re-mint**.

#### Picker Disabled & Footnote Matrix (`MumboDownlinkAudioPickerState.resolve`)

| Condition (evaluated in priority order) | Picker State | Displayed Selection | Leading Icon | Footnote Copy (`en`) |
| --- | --- | --- | --- | --- |
| 1. `isE2EEChannel \|\| status.isE2EEChannel \|\| status.reason == .e2ee` | Disabled | `Direct Per-User` | `lock.shield.fill` (secondary) | `End-to-end encrypted channels always use Direct Per-User audio.` |
| 2. `isConnectedToServer && !serverSupportsAudioMix && !status.serverSupportsAudioMix` | Disabled | `Direct Per-User` | `exclamationmark.triangle.fill` (orange) | `This server does not advertise server-side audio mixing.` |
| 3. `isInVoiceChannel && (!status.isMixerHealthy \|\| status.reason == .mixerUnavailable)` | Disabled | `Direct Per-User` | `exclamationmark.triangle.fill` (orange) | `Server mixer is currently unavailable. Falling back to Direct Per-User audio.` |
| 4. Enabled & `preferredMode == .mixed` | **Enabled** | `Server Mixed (Default)` | None | `Receives a single 48 kHz stereo server mix to reduce bandwidth and CPU. Per-user FX automatically splits that speaker out.` |
| 5. Enabled & `preferredMode == .direct` (including live `client_override` in a non-E2EE room) | **Enabled** | `Direct Per-User` | None | `Subscribes to each remote speaker independently. Switches live in-room without reconnecting.` |

When `status.isModeSwitchInFlight == true`, an inline progress row (`ProgressView` + `Switching downlink mode…`) renders directly between the `Picker` and the footnote.

### 3.2 Surface B — `ChannelTreeView` → `UserAudioSettingsPopover` (Layout-Metric Spec)

- **Scenario / State Anchor:** Opens from any remote participant row in `ChannelTreeView` (`activePopoverKind = .audio` in `clients/apple/Sources/MumboUI/ChannelTreeView.swift`, concrete section `MumboPerUserAudioMixSection`). Not captured as a standalone `MumboUIReferenceScenario` ID because `scripts/` is untouched; layout metrics below match the exact production view hierarchy.
- **Container Layout:** `VStack(alignment: .leading, spacing: 12)`, popover width `280 pt`, inner padding `14 pt`:
  1. Participant header row (`person.fill` + display name + optional `Friend`/`Priority` capsules).
  2. `Divider()`.
  3. **Volume Slider** (`ParticipantAudioPreference.volumeRange = 0.0...3.0`, unity snap at `1.0 ± 0.025`, `.monospacedDigit()` percentage readout, orange above `100%`) + **Local Mute Toggle**. Both stay live in `Server Mix` and `Split Track · Local FX` modes; in `Server Mix`, mutations are coalesced via the `~50 ms` debounced server sync and never write `RemoteAudioTrack.volume`.
  4. `Divider()`.
  5. **`MumboPerUserAudioMixSection`** (`VStack(alignment: .leading, spacing: 8)`):
     - Header row: `Text("Downlink Audio")` (`.caption.weight(.medium)`, `.secondary`) + `Spacer(minLength: 4)` + `MumboAudioMixRouteBadge`.
     - Body varies strictly by `MumboPerUserAudioMixControlState.InteractionMode`:

| Interaction Mode | Trigger Condition | Badge Shown | Controls Rendered | Non-E2EE / Disabled Semantics |
| --- | --- | --- | --- | --- |
| **`.activeMixed`** | Effective room mode is `.mixed` | `Server Mix` (when not split) or `Split Track · Local FX` (when split; spinner while pending) | Full-width `.bordered` button: `Split Track` (icon `slider.horizontal.3`) or `Return to Server Mix` (icon `waveform`). Disabled while `isPending` OR while auto-split exclusively by enabled local FX (tooltip/footnote: `Disable or remove local effects to return to Server Mix.`). Shows optional `Split from server mix to apply local effects` caption and optional orange scoped error row. | Per-speaker only; single-speaker failures show inline orange warning without affecting other speakers or the room mode. |
| **`.directClientOverride`** | Non-E2EE, mixer-capable, healthy channel where user's own mode is `Direct Per-User` (`reason == .clientOverride \|\| userPreferredMode == .direct`) | `Split Track · Local FX` (spinner while mode switch in flight) | 1. **Editable Segmented Picker** (`Per-User Audio Routing`: `Server Mix` vs `Independent Track`) updating persisted per-`(serverKey, remoteUserIdentity)` choice immediately.<br>2. Inline `.caption2` `.secondary` note: `"Your default mode is Direct Per-User (all tracks independent). Switch default to Server Mixed to mix non-split users."`<br>3. Full-width `.borderedProminent` one-click button **`Switch to Server Mixed`** (`waveform` icon, disabled only while switch in flight). | **NEVER renders a dead disabled toggle** on non-E2EE mixer-capable channels. Clicking `Switch to Server Mixed` performs a live in-room `direct -> mixed` hot-switch (preserving all persisted `Independent Track` and FX-enabled speakers). |
| **`.disabled(reason)`** | `e2ee`, `serverUnsupported` (legacy server), or `mixerUnavailable` | `Split Track · Local FX` | Disabled full-width `.bordered` `Split Track` button with tooltip (`reason.footnoteKey`) + icon + `.caption2` explanatory note below. | Controls are disabled **only** in these three hard-unavailable conditions. |

### 3.3 Surface C — `AudioPluginMixerView` (`Remote Users` Sidebar + Detail Header + Plugin Rows)

- **Scene:** `Window(audio-mixer)/AudioPluginMixerView` (`840 × 580` pt / `1680 × 1160` px @ 2× on macOS; responsive `< 680 pt` horizontal `compactTrackStrip` on iOS/compact width).
- **Sidebar (`width: 228 pt` on wide layout):**
  - Fixed tracks (`Input Track`, `Sidetone Track`, `Master Bus 1`, `Master Bus 2`) followed by `Divider()` and section label `Remote Users` (`.caption.weight(.semibold)`, `.secondary`).
  - Each remote human participant (`mumbo-mixer` strictly excluded!) renders `trackSidebarRow`: `USR` monospaced badge (`34 × 24 pt`, `6 pt` radius), display name + optional plugin count capsule (`isSelected ? white @ 0.24 : primary @ 0.14`), and `MumboAudioMixRouteBadge(kind:isPending:isOnAccentBackground: isSelected)`.
  - Compact horizontal strip (`< 680 pt` / iOS): each remote user chip shows `USR`, display name, and route SF Symbol (`waveform` or `slider.horizontal.3`) with `minHeight: 44 pt` on iOS and VoiceOver `accessibilityLabel(displayName)` + `accessibilityValue(badgeKind.accessibilityValue)`.
- **Detail Toolbar & Header:**
  - macOS detail toolbar title resolves `selectedTrackDisplayTitle` → participant's human display name (e.g., `"Bob"`), never raw `"User: bob"`.
  - Top of detail scroll view renders `MumboRemoteTrackMixHeaderCard` embedding `MumboPerUserAudioMixSection` (identical `.activeMixed` / `.directClientOverride` / `.disabled` rules as `UserAudioSettingsPopover`).
- **Auto-Split & Non-Misleading Plugin State:**
  - Enabling the first plugin on `MumboTrackKey.remoteUser(identity:)` notifies `MumboRemotePluginObserver` → `MumboAudioMixCoordinator` automatically splits that user out via the anti-double-audio handshake and displays the inline note `"Split from server mix to apply local effects"`.
  - Removing or bypassing the last enabled plugin automatically re-folds that user into `Server Mix` unless manual split is turned on.
  - While a remote track's user is still in `Server Mix` (before split ACK completes or with only bypassed plugins), the detail view explicitly states `"Track is in Server Mix — local effects apply once split out."` and dims/annotates plugin rows so the UI never implies audible DSP processing when no raw track is active.

### 3.4 Surface D — `UserStatsView` → `Section("Media")` (`DownlinkAudioStatsRow`)

- **Scenario / State Anchor:** Opens from Connection Stats sheet/window (`UserStatsView.swift`, `Section("Media")`, line `79`, above `Codec` / `Bitrate` / `Sample Rate`, updating live from `store.downlinkAudioStatus`).
- **Row Layout:** Standard grouped `Form` `LabeledContent("Downlink Audio")` with right-aligned `VStack(alignment: .trailing, spacing: 2)`.

#### Stats Readout Grammar (`MumboAudioMixStatsFormatter`)

| Effective Mode | Primary Readout (`en`) | Primary Readout (`zh-Hans`) | Secondary Fallback Reason Line (when `mode == .direct`) |
| --- | --- | --- | --- |
| `.mixed` (`splitCount = N`, `N ≥ 0`) | `Mixed: 1 track (+N split)` (e.g. `Mixed: 1 track (+0 split)`, `Mixed: 1 track (+2 split)`) | `混音：1 条音轨（+N 拆轨）` | None (`nil`) |
| `.direct` (`directTrackCount = 1`) | `Direct: 1 track` (plural `.one` variation) | `直连：1 条音轨` | Optional reason label below |
| `.direct` (`directTrackCount = M`, `M ≠ 1`) | `Direct: M tracks` (e.g. `Direct: 0 tracks`, `Direct: 5 tracks`) | `直连：M 条音轨` | Optional reason label below |

- **Fallback Reason Labels (`mode == .direct` only):**
  - `.e2ee` → `E2EE` / `端到端加密` (`.secondary`)
  - `.mixerUnavailable` → `Mixer Unavailable` / `混音器不可用` (`.orange`)
  - `.clientOverride` → `Client Override` / `客户端覆盖` (`.secondary`)
  - `.default` → omitted (`nil`)
  - `.unknown(raw)` → raw string if non-empty (`.secondary`), else omitted (`nil`).

---

## 4. Exact Localized Copy Table (`en` & `zh-Hans`)

Every key below is verified against `clients/apple/Sources/MumboUI/Resources/Localizable.xcstrings` by `AudioMixUITests.testLocalizableXCStringsContainsAllAudioMixKeysInEnglishAndSimplifiedChinese`.

| Key (`en`) | English (`en`) | Simplified Chinese (`zh-Hans`) |
| --- | --- | --- |
| `Downlink Audio` | Downlink Audio | 下行音频 |
| `Downlink Audio Mode` | Downlink Audio Mode | 下行音频模式 |
| `Server Mixed (Default)` | Server Mixed (Default) | 服务端混音（默认） |
| `Direct Per-User` | Direct Per-User | 逐人直连 |
| `Server Mix` | Server Mix | 服务端混音 |
| `Split Track · Local FX` | Split Track · Local FX | 独立轨 · 本地音效 |
| `Independent Track` | Independent Track | 独立音轨 |
| `Split Track` | Split Track | 拆出独立轨 |
| `Return to Server Mix` | Return to Server Mix | 回到服务端混音 |
| `Switch to Server Mixed` | Switch to Server Mixed | 切换至服务端混音 |
| `Per-User Audio Routing` | Per-User Audio Routing | 单用户音频路由 |
| `Split from server mix to apply local effects` | Split from server mix to apply local effects | 已从服务端混音拆出以应用本地音效 |
| `Your default mode is Direct Per-User (all tracks independent). Switch default to Server Mixed to mix non-split users.` | Your default mode is Direct Per-User (all tracks independent). Switch default to Server Mixed to mix non-split users. | 你当前的默认模式为逐人直连（全部独立音轨）。将默认模式切换为服务端混音后，未拆轨用户将合并混音。 |
| `End-to-end encrypted channels always use Direct Per-User audio.` | End-to-end encrypted channels always use Direct Per-User audio. | 端到端加密频道始终使用逐人直连音频。 |
| `This server does not advertise server-side audio mixing.` | This server does not advertise server-side audio mixing. | 此服务器未启用服务端混音能力。 |
| `Server mixer is currently unavailable. Falling back to Direct Per-User audio.` | Server mixer is currently unavailable. Falling back to Direct Per-User audio. | 服务端混音器当前不可用，已回退至逐人直连音频。 |
| `Receives a single 48 kHz stereo server mix to reduce bandwidth and CPU. Per-user FX automatically splits that speaker out.` | Receives a single 48 kHz stereo server mix to reduce bandwidth and CPU. Per-user FX automatically splits that speaker out. | 接收单条 48 kHz 立体声服务端混音以降低带宽与 CPU 占用；启用单用户音效时会自动拆轨。 |
| `Subscribes to each remote speaker independently. Switches live in-room without reconnecting.` | Subscribes to each remote speaker independently. Switches live in-room without reconnecting. | 独立订阅每位远端发言者音轨；房内实时切换无需重连。 |
| `Disable or remove local effects to return to Server Mix.` | Disable or remove local effects to return to Server Mix. | 停用或移除本地音效后即可回到服务端混音。 |
| `Track is in Server Mix — local effects apply once split out.` | Track is in Server Mix — local effects apply once split out. | 当前处于服务端混音——拆轨后本地音效才会生效。 |
| `Switching downlink mode…` | Switching downlink mode… | 正在切换下行模式… |
| `Mixed: %lld track (+%lld split)` | Mixed: %lld track (+%lld split) | 混音：%lld 条音轨（+%lld 拆轨） |
| `Direct: %lld tracks` | `one`: `Direct: %lld track` / `other`: `Direct: %lld tracks` | 直连：%lld 条音轨 |
| `E2EE` | E2EE | 端到端加密 |
| `Mixer Unavailable` | Mixer Unavailable | 混音器不可用 |
| `Client Override` | Client Override | 客户端覆盖 |
| `Remote Users` | Remote Users | 远端用户 |

---

## 5. Behavioral Contracts, Protocols & State Machines

### 5.1 Explicit `preferred_audio_mix_mode` Token Contract

- `JoinTokenRequest` encodes `preferred_audio_mix_mode` only when non-`nil` at the model layer, **and every client join / token-refresh call site MUST ALWAYS pass the user's explicit persisted preference** (`"mixed"` or `"direct"`).
- **Why:** Per ADR-0009 §3, omitting `preferred_audio_mix_mode` when the user wants `"mixed"` causes the server to retain a previously stored `"direct"` preference for that listener. Always passing the explicit mode guarantees client preference and server state never diverge across reconnects or token refreshes.
- Legacy servers lacking `capabilities.server_audio_mix`, returning `404`/`501`/feature-disabled on `/api/v1/channels/{id}/audio-mix/preferences`, or returning `audio_mix == nil` silently degrade to `.direct` without showing a hard user error. Unknown `mode` or `reason` strings decode tolerantly (unknown `mode` ⇒ `.direct`; unknown `reason` ⇒ `.unknown(raw)`).

### 5.2 Per-`(serverKey, remoteUserIdentity)` Persisted Split & Hydration

- Manual per-user routing (`Independent Track` vs `Server Mix`) is persisted per `(serverKey, remoteUserIdentity)` in `MumboPreferencesStore` alongside `ParticipantAudioPreference` (`volume`, `isLocalMuted`), using tolerant decoding so downgrades never crash.
- **Join Hydration:** Upon joining any non-E2EE channel in effective `.mixed` mode, `MumboAudioMixCoordinator` immediately hydrates all persisted per-`(serverKey, remoteUserIdentity)` preferences (`volume`, `muted`, `manualSplit`, plus active enabled `MumboTrackKey.remoteUser(identity:)` plugins) and syncs them via `PUT /api/v1/channels/{id}/audio-mix/preferences`, waiting for `applied_revision >= revision` before subscribing raw tracks for split speakers.
- **Late-Join Hydration:** If a remote participant whose identity has a persisted manual split (or enabled local plugin) joins the channel later, `onRemoteParticipantJoined` immediately triggers the anti-double-audio split handshake for that speaker without requiring user re-interaction.

### 5.3 Per-Speaker Anti-Double-Audio State Machine & Scoped Failure Isolation

Every remote speaker moves through `MumboAudioMixSpeakerPhase` independently. A speaker is audible from **at most one source** at every step, and revision numbers are compared monotonically (`applied_revision >= targetRevision`, allowing non-contiguous jumps per ADR-0009 §5).

```mermaid
stateDiagram-v2
    [*] --> mixed : "Channel joined in Mixed mode"
    mixed --> splitRequested : "Enabled plugin added OR manualSplit = true / Send PUT {split:true}"
    splitRequested --> rawSubscribing : "Server ACK (applied_revision >= targetRevision) / Subscribe raw track"
    splitRequested --> mixed : "Scoped ACK timeout (3.0s) OR API error / Keep speaker in Server Mix + inline warning"
    rawSubscribing --> split : "Raw SFU audio track subscribed / Local volume & FX active"
    split --> foldRequested : "No enabled plugins AND manualSplit = false / Mute local playout & unsubscribe raw track FIRST"
    foldRequested --> foldSyncing : "Raw unsubscribe confirmed / Send PUT {split:false}"
    foldSyncing --> mixed : "Server ACK (applied_revision >= targetRevision)"
    foldSyncing --> mixed : "Scoped fold API error / Raw already unsubscribed (zero double audio); next sync reconciles"
```

- **Strict Anti-Double-Audio Ordering:**
  - **Split-Out (`mixed → split`):** Raw SFU audio track MUST remain unsubscribed while in `splitRequested`. Only after `applied_revision >= targetRevision` does the coordinator transition to `rawSubscribing` and instruct `VoiceTransport` to subscribe the speaker's raw microphone track.
  - **Re-Fold (`split → mixed`):** Transport MUST mute local playout and unsubscribe the speaker's raw track (`prepareLocalFoldUnsubscribe`) **before** `PUT { split: false }` is dispatched (`foldRequested → foldSyncing`).
- **Scoped Single-Speaker Failure Isolation:**
  - If a single speaker's split ACK times out (`defaultSpeakerAckTimeoutSeconds = 3.0 s`) or a speaker-scoped `PUT` fails transiently, the failure is recorded **exclusively** in `failedSplitIdentities[speakerID]` and surfaced inline inside that speaker's popover/mixer section.
  - It **NEVER** subscribes the raw track prematurely (zero double audio) and **NEVER** triggers a room-wide fallback to `direct`.

### 5.4 Live In-Room `Mixed <-> Direct` Hot-Switching & Room-Wide Fallbacks

```mermaid
stateDiagram-v2
    [*] --> Direct : "Legacy server / E2EE / mixer_unavailable / preferred=direct"
    [*] --> Mixed : "Token audio_mix.mode = mixed"

    state Mixed {
        [*] --> MixedSteady
        MixedSteady --> MixedSteady : "Per-speaker split/fold & 50ms debounced volume/mute PUT"
    }

    Mixed --> SwitchingToDirect : "User picks Direct Per-User (zero reconnect)"
    SwitchingToDirect --> Direct : "Unsubscribe mumbo-mix:<self>, subscribe all raw tracks w/ local gains, PUT {mode:direct}"

    Direct --> SwitchingToMixed : "User picks Server Mixed / Switch to Server Mixed (non-E2EE & healthy mixer)"
    SwitchingToMixed --> Mixed : "PUT {mode:mixed, speakers} ACK (applied_revision >= rev) AND mumbo-mix:<self> subscribed / Unsubscribe non-split raw tracks"
    SwitchingToMixed --> Direct : "Grace timeout (3.0s) OR API/E2EE error / Stay cleanly in Direct (zero audio drop)"

    Mixed --> Direct : "Room-wide fallback: E2EE activated OR mixer_unavailable OR mumbo-mixer left OR mix track missing > 3.0s / Subscribe all raw tracks & restore local gains"
```

- **Zero Reconnect & Zero Audio Drop:** Switching between `Server Mixed (Default)` and `Direct Per-User` in Preferences (or via one-click `Switch to Server Mixed` in Popover/Mixer) never reconnects the LiveKit room and never re-mints the join token. During `SwitchingToMixed`, `mumbo-mix:<self>` playout stays muted (`muteMixTrackPlayout = true`) until non-split raw tracks are unsubscribed, preventing double audio during the crossover.
- **Room-Wide Fallbacks:** Activating E2EE, receiving `reason == .mixerUnavailable`, `mumbo-mixer` disconnecting/leaving, losing `mumbo-mix:<self>` for longer than `defaultMixTrackMissingGraceSeconds = 3.0 s`, or reconnecting without `audio_mix` immediately falls back to `.direct`, subscribes all remote raw mic tracks, and restores local `participantVolumes` / `locallyMutedParticipantIDs`.

### 5.5 Debounce (`~50 ms`), Non-Blocking Guarantees & Hidden `mumbo-mixer` Rules

- **Server Volume/Mute Debounce:** Slider drags and mute toggles for `.server`-routed speakers coalesce on a `50 ms` trailing debounce (`defaultVolumeDebounceSeconds = 0.050 s`, last write wins). Calls return synchronously and **never** `await` network I/O on the UI or audio render thread.
- **Volume/Mute Isolation:** For speakers routed `.server`, `VoiceTransport` **MUST NOT** write `RemoteAudioTrack.volume`. `mumbo-mix:<self>` playout gain remains unity × global output gain (or `0.0` when deafened or `muteMixTrackPlayout == true`). Priority-speaker ducking is performed server-side for mixed speakers and locally only for split/direct tracks.
- **Hidden Service Participant (`mumbo-mixer`) & Identity-First Routing:**
  - `LiveKitAudioMixPolicy.isMixerServiceParticipant` matches `audio_mix.mixer_identity` (default `"mumbo-mixer"`, exact case-sensitive match).
  - `mumbo-mixer` MUST NEVER appear in `participants`, participant counts, speaking indicators, priority ducking, WHIP detection, notifications, or UI track lists.
  - **Identity-First Subscription Ordering:** Because `mumbo-mixer` publishes `mumbo-mix:<listener_identity>` with `TrackSource::Microphone`, subscription policy MUST check `isMixerServiceParticipant(participantIdentity)` **FIRST** before checking `TrackSource` / human microphone / stream audio:
    - If `participantIdentity == mixerIdentity`: subscribe **only** when `mode == .mixed` (or `switchingToMixed`) and `publication.name == mixTrackName` (`mumbo-mix:<self>`). **NEVER** subscribe another listener's `mumbo-mix:*` track.
    - Else if stream audio (`screenShareAudio` / WHIP / ingress): preserve existing stream subscription behavior.
    - Else (human remote microphone): in `.direct`, subscribe all (unchanged); in `.mixed`, subscribe **only** if identity is in `subscribedRawIdentities`.
- **Speaking Indicators Without Raw Tracks:** Unsubscribed speakers in `.mixed` mode keep live green speaking avatars driven strictly by SFU `remote.isSpeaking` / `didUpdateSpeakingParticipants` — never by `remote.audioLevel` or mix-track energy fusion (`shouldUseLocalAudioLevelFusion == false` for unsubscribed speakers).

---

## 6. Accessibility & Ergonomics Contract

| Component | VoiceOver / Screen-Reader Label | VoiceOver Value / Hint | Interaction & Visual Compliance |
| --- | --- | --- | --- |
| `MumboAudioMixRouteBadge` (`Server Mix`) | `Downlink Audio` | `"Server mix"` (`.accessibilityElement(children: .ignore)`) | Icon (`waveform`) + text + border + fill — zero color-only signaling; `0.75 pt` stroke maintains contrast on both neutral and selected accent rows. |
| `MumboAudioMixRouteBadge` (`Split Track · Local FX`) | `Downlink Audio` | `"Split track, local effects"` (`.accessibilityElement(children: .ignore)`) | Icon (`slider.horizontal.3`) + text + accent fill/stroke (or white-on-accent when selected). |
| `DownlinkAudioModeSection` `Picker` | `Downlink Audio Mode` | Selected option title (`Server Mixed (Default)` / `Direct Per-User`) | Disabled state pairs dim control with semantic icon (`lock.shield.fill` / `exclamationmark.triangle.fill`) + full-sentence footnote that wraps under Dynamic Type. |
| `Split Track` / `Return to Server Mix` Button | Button title (`Split Track` / `Return to Server Mix`) | Current badge value (`"Server mix"` / `"Split track, local effects"`); disabled hint = explanatory reason | Posts `UIAccessibility.post(notification: .announcement, ...)` on iOS when toggled; `minHeight >= 44 pt` on iOS (`MumboAudioMixStyle.iosMinimumTouchTargetHeight`). |
| Non-E2EE `Direct Per-User` Segmented Picker + `Switch to Server Mixed` | `Per-User Audio Routing` / `Switch to Server Mixed` | `"Server mix"` or `"Split track, local effects"` | Touch target `>= 44 pt` on iOS; posts VoiceOver announcement on state change. |
| `DownlinkAudioStatsRow` | `Downlink Audio` | `"Mixed: 1 track (+N split)"` or `"Direct: M tracks, <Reason>"` (`.accessibilityElement(children: .combine)`) | Uses `.monospacedDigit()` for jitter-free live updates; never color-only. |

---

## 7. Cross-Platform Native Replication Matrix

Each downstream platform issue MUST replicate Apple's visual appearance, exact copy (`en` / `zh-Hans`), state machine, and accessibility semantics using its own native UI SDK per `docs/adr/0002-native-client-sdks.md` and `docs/UI_DESIGN_RULES.md`.

| Platform (Issue) | Native UI Stack & Liquid Glass Tier | Route Badge (`Server Mix` vs `Split Track · Local FX`) | Preferences Picker, Popover/Mixer & Stats Placement | Scroll-Performance & SDK Guardrails |
| --- | --- | --- | --- | --- |
| **Apple** (`#1038`, benchmark) | SwiftUI (`macOS 14+` / `iOS 17+`), Liquid Glass Tier 1 floating chrome, Tier 3 flat badges | `MumboAudioMixRouteBadge` (`Capsule`, `8×3 pt`, `0.75 pt` stroke, `waveform` / `slider.horizontal.3`, `isOnAccentBackground`) | `PreferencesView` Audio tab, `UserAudioSettingsPopover`, `AudioPluginMixerView`, `UserStatsView` Media section | `MumboWorkspaceView.Body < 8_192 B`, `MessagesView.Body < 8_192 B`, zero per-row shaders (`usesPerRowScrollingShader == false`). |
| **Android** (`#1041`) | Kotlin + Jetpack Compose + Material 3 / `mochi-compose` (static chrome only) | Composable pill (`RoundedCornerShape(50)`, `8.dp × 3.dp`, `0.75.dp` border, flat alpha tints matching Section 2.1, white-on-accent on selected row) | Audio settings screen (`Downlink Audio Mode`), participant audio bottom sheet (editable `Server Mix` / `Independent Track` + `Switch to Server Mixed` in non-E2EE Direct mode), Audio Mixer track list, Connection Stats Media section | Touch targets `>= 48.dp` (`>= 44 pt` parity); **zero** `RuntimeShader` / `RenderEffect` blur modifiers inside `LazyColumn` / `LazyRow` items; LiveKit Android SDK. |
| **Windows** (`#1039`) | C# WinUI 3 + `core/crates/mumbo-voice` C-ABI (`mumbo_voice_audio_mix_*`) | XAML `Border` pill (`CornerRadius="999"`, `Padding="8,3"`, `BorderThickness="0.75"`, flat `SolidColorBrush` alpha tints, `Segoe Fluent Icons` / vector paths matching `waveform` & sliders) | Settings → Audio (`ComboBox`), Participant Audio `Flyout`, Audio Mixer `ListView` + detail header card, Connection Stats Media section | **Zero** `LiquidGlassBrush` / `BackdropBrush` / `CompositionEffectBrush` inside `ListView` / `ItemsRepeater` rows; use `mumbo_voice_audio_mix_*` FFI coordinator. |
| **Linux** (`#1040`) | Rust + GTK4 / `libadwaita` + `core/crates/mumbo-voice` (`AudioMixCoordinator`) | CSS pill `.mumbo-audio-mix-badge` (`border-radius: 999px; padding: 3px 8px; border: 0.75px solid ...`), `.accent` / `.on-accent` classes, symbolic icons | `AdwPreferencesGroup` (`AdwComboRow` for `Downlink Audio Mode`), participant audio `GtkPopover`, Audio Mixer `GtkListBox` rows + detail card, Stats `AdwActionRow` | **STRICT BAN** on `GskGLShader` and `wgpu` in GTK4; pure flat CSS alpha tints in `GtkListBox`/`GtkListView`; no per-row backdrop blur. |
| **Web** (`#1042`) | Zero-CDN TypeScript + LiveKit JS SDK | Inline CSS/SVG pill (`border-radius: 9999px; padding: 3px 8px; border: 0.75px solid ...`, `prefers-color-scheme` CSS custom properties matching Section 2.1, inline `<svg>` icons) | Audio settings modal (`<select>` / segmented control), participant audio popover (with non-E2EE `Direct Per-User` segmented toggle + `Switch to Server Mixed` CTA), Mixer track rows, Connection Stats panel | **Zero external CDNs**; **zero** `backdrop-filter: blur(...)` on scrolling list rows or badges (flat `rgba` / `color-mix()` fills only); `aria-label` / `aria-live="polite"` parity. |
