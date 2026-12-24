# Channel Management, Password Prompt, Info Sheet & Pin/Hide (Issue #296)

> **Stage 1/2 Apple Reference Benchmark** — `clients/apple/` (macOS 14+ / iOS 17+).  
> Per [`docs/UI_DESIGN_RULES.md`](../../UI_DESIGN_RULES.md), Android (Jetpack Compose), Windows (WinUI 3), Linux (GTK4/libadwaita), and Web must replicate these visual layouts, semantic badges, and interaction rules using their native UI SDKs.

---

## 1. Archived Screenshots (Light & Dark, Synthetic Data Only)

| Surface | Light | Dark |
| --- | :---: | :---: |
| Edit / Reparent Channel Sheet | ![Channel Edit Light](screenshots/macos-channel-edit-light.png) | ![Channel Edit Dark](screenshots/macos-channel-edit-dark.png) |
| Channel Info Sheet (Restricted Markdown) | ![Channel Info Light](screenshots/macos-channel-info-light.png) | ![Channel Info Dark](screenshots/macos-channel-info-dark.png) |
| Password Join Prompt Sheet | ![Channel Password Light](screenshots/macos-channel-password-light.png) | ![Channel Password Dark](screenshots/macos-channel-password-dark.png) |

> Note: Offscreen `NSHostingView.cacheDisplay` omits macOS 26 `.glassEffect` backdrop layers used by `ChannelTreeView` rows, so live window Light/Dark captures for the pinned/hidden channel tree require an interactive macOS Screen Recording session (see existing `macos-channels-messages-split-{light,dark}.png` for base channel tree styling).

---

## 2. Layout Metrics & Design Tokens

| Component | Token / Metric | Value |
| --- | --- | --- |
| `ChannelTreeView` Pinned Header | Font / Icon | `.caption2.weight(.semibold)` uppercase `"PINNED"`, `pin.fill` `9pt`, `.secondary` |
| `ChannelTreeView` Section Divider | Spacing | `Divider()` with `vertical: 4pt` padding between pinned section and main hierarchy |
| `ChannelRowView` Hidden Row | Opacity / Icon | `0.55` opacity + `eye.slash` `9pt` `.secondary` (visible only when `Show Hidden Channels` is on) |
| `ChannelRowView` Temporary Badge | Icon | `clock` `9pt` `.secondary`, label `"Temporary channel"` |
| `ChannelRowView` Pinned Badge | Icon | `pin.fill` `9pt` `.accentColor`, label `"Pinned channel"` |
| 3-State Lock Badge — `.open` | Icon | None (no clutter on open channels) |
| 3-State Lock Badge — `.passwordProtected` | Icon / Color | `lock.fill` `10pt` `.orange`, label `"Password required"` |
| 3-State Lock Badge — `.restricted` | Icon / Color | `lock.slash.fill` `10pt` `.red`, label `"Restricted channel"` (`my_permissions.enter == false`, takes precedence over password) |
| E2EE Badge | Icon / Color | `lock.shield.fill` `10pt` `.green`, label `"E2EE Enabled"` (distinct from password lock) |
| `ChannelEditSheet` (macOS) | Minimum Frame | `440 × 380pt`, grouped `Form` |
| `ChannelPasswordPromptSheet` (macOS) | Minimum Frame | `380 × 220pt`, `44 × 44pt` rounded-12 icon well (`.orange.opacity(0.16)`) |
| `ChannelInfoSheet` (macOS) | Minimum Frame | `440 × 360pt`, `.regularMaterial` cards with `cornerRadius: 12`, `padding: 14pt` |
| Hidden Channels Bar | Controls | Compact `HStack` under search bar with count label + mini `Toggle("Show Hidden Channels")` |

---

## 3. Interaction, Ordering & State Logic

### 3.1 Diff-Only Channel Edit & Reparent (`ChannelEditSheet`)
- Supports both **Create** (`POST /api/v1/channels`) and **Edit** (`PATCH /api/v1/channels/{id}`) modes.
- **Diff-only payload**: `UpdateChannelRequest.diff(...)` emits only modified fields. When `diff.isEmpty`, the `Save` button is disabled and no network request is sent.
- **Cycle-safe parent picker**: populated exclusively from `MumboChannelNode.eligibleParents(for:in:)`, excluding self and all descendants (guarding against pre-existing cycles).
- **Root protection**: when editing `rootChannelID`, the `Name` field and `Parent` picker are disabled with inline explanation; `MumboSessionStore.updateChannel` also enforces root protection and cycle rejection client-side.
- **Tri-state password control**:
  - Password-protected channel: `Keep Existing` / `Replace Password` / `Clear Password` (`clear_password: true`).
  - Open channel: `None` / `Set Password`.
  - Input uses `SecureField`, is cleared immediately on submit/cancel/`onDisappear`, and is redacted as `set(<redacted>)` in `CustomStringConvertible`/`CustomDebugStringConvertible`. Plaintext passwords are never logged, stored to disk, or exposed via MCP.

### 3.2 Password-Entry Prompt Guard (`ChannelPasswordPromptSheet`)
- Triggered **only** on user-initiated joins (`isUserInitiated: true`) returning:
  - `403 channel_password_required` or `403 invalid_channel_password`, OR
  - `401` when `channel.isPasswordProtected` or error code references password.
- **Non-triggers**:
  - Background/automatic joins (`isUserInitiated: false`, including `autoJoinRoot` on connect) never open the modal sheet.
  - ACL denial `403 permission_denied` displays an error toast and never prompts for a password.
- Retry failures keep the sheet open with a static, non-echoing error banner (`"Incorrect channel password. Please try again."`).

### 3.3 Channel Info Sheet & Restricted Markdown (`ChannelInfoSheet`)
- Native SwiftUI rendering via `MumboRestrictedMarkdown` — **no `WKWebView` and no raw HTML evaluation** (`#24-D3=A`).
- Supported blocks: headings (`#`–`###`), bullet lists (`- ` / `* `), blockquotes (`> `), paragraphs.
- Supported inline runs: `**bold**`, `*italic*`, `` `code` ``, `~~strikethrough~~`, `[label](url)`.
- Security rules:
  - Raw HTML tags (e.g., `<script>`, `<img onerror=...>`) remain literal escaped text.
  - Only `http`, `https`, `mailto`, and `mumbo` URL schemes produce clickable links; all other schemes (`javascript:`, `data:`, `file:`, `vbscript:`) degrade to plain label text.

### 3.4 Server-Scoped Local Channel Pin & Hide
- **Persistence key**: canonical server URL `scheme://host[:non-default-port][/path]` via `MumboServerURLNormalizer.channelPrefsServerKey(baseURLString:)`, fixing NeoMumble's `serverHost`-only collision across distinct ports or reverse-proxy path prefixes.
- **Storage key**: `mumbo.prefs.channelDisplay.v1` (`ChannelDisplayPreferences`: sorted `pinned_channel_ids` and `hidden_channel_ids`); visibility toggle stored under `mumbo.prefs.showHiddenChannels` (default `false`).
- **Mutual exclusion**: pinning a hidden channel unhides it; hiding a pinned channel unpins it. Root channel cannot be hidden.
- **Deterministic cross-platform ordering** (mirrored identically in `MumboCore.MumboChannelNode.orderWithPinAndHide` and `core/crates/mumbo-core::order_channels_with_pin_hide`):
  1. Build full tree sorted by `(position, lower(name).utf8, id.utf8)`.
  2. When `showHidden == false`, omit nodes in `hiddenIDs` and their subtrees.
  3. Extract visible nodes in `pinnedIDs` into the top `pinned` section sorted by `(position, lower(name).utf8, id.utf8)`.
  4. Remove pinned nodes from the main `tree` section (zero duplicate IDs) and promote their visible non-pinned children upward so no visible channel is lost.

---

## 4. Accessibility Labels

- Lock badges: `"Password required"`, `"Restricted channel"`, `"E2EE Enabled"`, `"Temporary channel"`.
- Pin/Hide badges & actions: `"Pinned channel"`, `"Hidden channel"`, `"Pin Channel"` / `"Unpin Channel"`, `"Hide Channel"` / `"Unhide Channel"`, `"Show Hidden Channels"`.
- Header quick actions: `"Channel Info"`, `"Edit Channel"`, `"Pin Channel"` / `"Unpin Channel"`.
- Sheets: `"Parent channel"`, `"Channel Name"`, `"Channel Description"`, `"Temporary channel"`, `"Channel Password"`, `"Channel password"`.
