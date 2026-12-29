# Account Sign-In/Register, Guest DM Access & Operator Token UX Reference (Apple Benchmark)

> **Source baseline:** `clients/apple/` (macOS 14+ / iOS 17+, SwiftUI + Liquid Glass / Material layering, synthetic demo data only).
> **Issue:** `#925` (Apple-first implementation & interaction spec; depends on `#924`).
> **Cross-platform mandate:** Android, Windows, Linux, and optional Web clients MUST replicate these layout proportions, surface materials, semantic colors, and state invariants using their native UI SDKs per [`docs/UI_DESIGN_RULES.md`](../../UI_DESIGN_RULES.md) and [`docs/ui-reference/neomumble/design-tokens.md`](../neomumble/design-tokens.md).

---

## 1. Visual & Screenshot Archive Status

> **Note:** Canonical macOS Light/Dark PNG captures MUST be produced from the real `MumboApp` executable's production scenes inside a focused active-key window (`NSApp.isActive && window.isKeyWindow`) via WindowServer composition (`scripts/capture-macos-ui-reference.sh --scenario <id>`) with 100% synthetic data (`MockVoiceTransport` + in-memory `MumboSessionStore`) per `docs/UI_DESIGN_RULES.md` §2. Synthetic capture scenarios for this feature are queued as a follow-up macOS capture-environment task; all layout metrics, tokens, copy strings, and state rules below are authoritative from the implemented SwiftUI views.

### Synthetic-Data Light/Dark Screenshot Checklist
- [ ] `account-auth-login-light.png` / `account-auth-login-dark.png` — `WindowGroup("Mumbo")` → `.sheet { AccountAuthSheet }` (`local_login`, `allow_local_accounts: true`).
- [ ] `account-auth-register-invite-light.png` / `account-auth-register-invite-dark.png` — `AccountAuthSheet` (`local_register`, `auth_mode: "invite_only"`, showing Invite Code field).
- [ ] `account-auth-register-passphrase-light.png` / `account-auth-register-passphrase-dark.png` — `AccountAuthSheet` (`local_register`, `auth_mode: "passphrase"`, showing Server Passphrase field).
- [ ] `account-auth-local-disabled-light.png` / `account-auth-local-disabled-dark.png` — `AccountAuthSheet` (`allow_local_accounts: false`, local tabs hidden + explanatory notice).
- [ ] `sidebar-footer-guest-signin-light.png` / `sidebar-footer-guest-signin-dark.png` — `MumboWorkspaceView` `sidebarFooter` compact `Sign In` button for Guests.
- [ ] `preferences-account-guest-light.png` / `preferences-account-guest-dark.png` — `Settings { PreferencesView }` Account tab (`Sign In / Create Account`).
- [ ] `preferences-account-signedin-light.png` / `preferences-account-signedin-dark.png` — `Settings { PreferencesView }` Account tab (`Sign Out` + Keychain status).
- [ ] `dm-guest-banner-light.png` / `dm-guest-banner-dark.png` — `MessagesView` DM thread inline banner above composer (`guest_direct_messages: false`).
- [ ] `admin-auth-operator-unavailable-light.png` / `admin-auth-operator-unavailable-dark.png` — `AdminAuthSheet` (`admin_api_available: false`, explanation card replacing `SecureField`).
- [ ] `admin-auth-operator-404-light.png` / `admin-auth-operator-404-dark.png` — `AdminAuthSheet` (`admin_api_available: nil`, after HTTP `404` short-circuit).

---

## 2. Design Tokens & Layout Metrics

| Surface / Component | View Type | Dimensions / Corner Radius / Padding | Typography & Semantic Colors |
| --- | --- | --- | --- |
| Account Auth Sheet (`AccountAuthSheet`) | Grouped `Form` in `NavigationStack` | macOS min `440 × 360 pt` (`.formStyle(.grouped)`); iOS/iPadOS `.navigationBarTitleDisplayMode(.inline)` | Segmented mode picker (`Sign In`, `Create Account`, `Invite Code`, `Passphrase`); inline errors `.caption` `.red`; footer `.caption2` `.secondary`; notice `info.circle.fill` `.secondary` |
| Entrypoint 1 — Sidebar Footer (`MumboRootView.sidebarFooter`) | Compact action row in `.ultraThinMaterial` footer | Horizontal padding `10 pt`, vertical `8 pt`, spacing `6 pt`, button `.borderedProminent` `.controlSize(.mini)` | Guest badge `person.crop.circle` `.secondary`; locked Keychain `lock.fill` `.orange`; signed-in `checkmark.shield.fill` `Color.accentColor`; identity `.caption2.monospaced()` |
| Entrypoint 2 — Preferences Account (`PreferencesView.accountTab`) | Grouped `Form` | Standard macOS Settings / iOS NavigationStack `List` | Guest/disconnected: `Sign In / Create Account` (`person.crop.circle.badge.plus`); Signed in: destructive `Sign Out` (`rectangle.portrait.and.arrow.right`) with confirmation `.alert` |
| Entrypoint 3 — Guest DM Banner (`MumboGuestDirectMessageBannerView`) | Static inline banner above composer (never on scrolling rows) | Corner radius `12 pt` (continuous), padding `12 h / 8 v`, border `1 pt` hairline | Light accent `#1D4ED8` (Blue-700): fill `@0.08`, border `@0.24`; Dark accent `#93C5FD` (Blue-300): fill `@0.14`, border `@0.34`; icon `person.crop.circle.badge.exclamationmark` `16 pt .semibold`; text `.caption.weight(.medium)`; `.borderedProminent` `.controlSize(.small)` `Sign In` CTA |
| DM `403 account_required` Toast (`ToastView`) | Static floating glass capsule toast | Corner radius `24 pt` capsule, padding `16 h / 10 v`, max width `620 pt` on macOS/iPad; auto-dismiss `6 s` when actionable | Red `exclamationmark.triangle.fill`, `.subheadline.weight(.medium)`, inline `.borderedProminent` `.controlSize(.small)` `Sign In` button opening `AccountAuthSheet` |
| Operator Auth Sheet (`AdminAuthSheet`) | Grouped `Form` in `NavigationStack` | macOS min `440 × 300 pt` (`.formStyle(.grouped)`); iOS/iPadOS `.inline` | Header `About Operator Tokens` (`shield.lefthalf.filled` `Color.accentColor`); unavailable card `exclamationmark.shield.fill` `.orange` with `.subheadline.weight(.semibold)` title + `.caption` body; role pills `admin` `.red`, `moderator` `.orange`, `viewer` `.blue` (`@0.16`) |

> **Scroll-performance compliance:** `MumboGuestDirectMessageBannerView` and `ToastView` are static floating/composer chrome only. Zero blur/refraction shaders are attached to scrolling chat or channel-tree rows.

---

## 3. Interaction, Capability & Security Invariants

1. **Tri-State Server Capability Decoding (`MumboServerInfo`):**
   - Optional `auth_mode`, `allow_local_accounts`, `guest_direct_messages`, and `admin_api_available` decode via `decodeIfPresent`, preserving `nil` for older servers vs. explicit `false`.
2. **Account Auth Sheet Modes & Validation (`AccountAuthSheet`):**
   - `allow_local_accounts == false`: hides/disables `local_login` and `local_register`; orders `invite` / `passphrase` by `auth_mode` and displays an explanatory notice.
   - `allow_local_accounts == true` or `nil`: exposes all four modes (`local_login`, `local_register`, `invite`, `passphrase`), defaulting to `invite` for `invite_only`, `passphrase` for `passphrase`, else `local_login`.
   - `local_register` enforces client-side validation matching `server/internal/auth/service.go`: username `3–64` chars `[a-z0-9_.-]` (lowercased/trimmed), password `8–128` chars, plus conditional `invite_code` (`invite_only`) or `passphrase` (`passphrase`) fields.
   - All password, passphrase, and invite code `@State` values are cleared immediately on submit (before `await`), tab switch, cancel, and `.onDisappear`.
   - Server auth errors map strictly to static localized keys via `MumboAccountAuthErrorMapper` (never echoing raw server messages or submitted secrets).
3. **Authoritative `effectiveLocalIdentity` & Post-Sign-In Re-Mint (`MumboSessionStore`):**
   - Precedence: server-confirmed `activeJoinTokenIdentity` (bound to `activeJoinToken`) > active-server `activeAuthSession?.user.userID` (or non-guest `resolvedIdentity?.userID`) > Guest `activeBookmark?.identity`.
   - Used across outbound sends, optimistic messages, edits, deletes, reactions, typing, read cursors, mention self-filtering, `isFromSelf`, ignore/suppression, presence lookup, profile updates, and UI callers (`MumboRootView`, `UserProfileSupport`).
   - Signing in while connected to a channel immediately persists tokens to Keychain, bypasses any guest speculative join attempt, re-mints `POST /api/v1/channels/{id}/token` with `Authorization: Bearer <access_token>`, updates `activeJoinToken` + `activeJoinTokenIdentity`, restarts SSE, reconnects the voice session when identity changes, and reloads DM conversations (`GET /api/v1/direct-messages`) plus the active DM thread with zero manual reconnect.
   - Keychain-locked sessions never silently downgrade to Guest; `GET /api/v1/auth/me` and `POST /api/v1/auth/refresh` preserve locked state and persist rotated tokens cleanly.
   - `logoutAndClearCredentials` invokes `POST /api/v1/auth/logout`, wipes Keychain and `activeJoinTokenIdentity`, and either re-mints a Guest token only when `keepConnectedAsGuest == true` on an `optional` server or cleanly disconnects/leaves the channel.
4. **Guest DM Access (`403 account_required`):**
   - `dispatchDirectMessage` maps HTTP `403 account_required` strictly to `"Direct messages require a signed-in account."` with `failureReason = "Sign in required"`, sets `directMessageRequiresAccount = true`, and attaches `.openAccountAuth` (`"Sign In"`) on the toast — zero echo of peer ID, message body, or server internals.
   - `MessagesView` displays `MumboGuestDirectMessageBannerView` only when viewing a DM thread (`directMessageTarget != nil`), not signed into a server account, and either `guest_direct_messages == false` or a DM in the thread failed with `"Sign in required"`.
5. **Operator Token Capability Gating & `404` Short-Circuit:**
   - `Moderation Console` menu remains clickable when `admin_api_available == false` (labeled `Operator Sign In (Unavailable)…`) so users can read the explanation in `AdminAuthSheet`.
   - `authenticateAdmin(token:)` short-circuits immediately with zero network I/O when `serverInfo?.adminAPIAvailable == false`, and short-circuits HTTP `404` on `POST /api/v1/admin/auth/login` without falling back to `GET /api/v1/admin/auth/me`.
   - `serverInfo?.adminAPIAvailable == nil` (older server) remains compatible while still short-circuiting HTTP `404`.
   - Operator Tokens are strictly in memory (never written to Keychain, `UserDefaults`, disk, logs, or error banners).

---

## 4. Localization Copy Table (`en` / `zh-Hans`)

| Key (`en`) | `zh-Hans` |
| --- | --- |
| `Sign In` | 登录 |
| `Sign In / Create Account` | 登录 / 创建账号 |
| `Create Account` | 创建账号 |
| `Invite Code` | 邀请码 |
| `Passphrase` | 口令 |
| `Redeem Invite` | 兑换邀请码 |
| `Sign Out` | 退出登录 |
| `Direct messages require a signed-in account.` | 发送私信需要先登录账号。 |
| `Sign in required` | 需要登录 |
| `About Operator Tokens` | 关于运维令牌 |
| `An Operator Token (MUMBO_ADMIN_BOOTSTRAP_TOKEN) is for server administration and is separate from a normal user account password.` | 运维令牌（MUMBO_ADMIN_BOOTSTRAP_TOKEN）仅用于服务器管理，与普通用户账号密码相互独立。 |
| `Admin API Unavailable on This Listener` | 此监听地址未启用管理 API |
| `Operator Sign In (Unavailable)…` | 运维登录（不可用）… |
| `Admin API endpoint was not found (HTTP 404). It may be disabled or bound to a dedicated loopback listener (MUMBO_ADMIN_LISTEN_ADDR).` | 未找到管理 API 端点（HTTP 404）。它可能已禁用，或仅绑定在独立的本地回环监听地址（MUMBO_ADMIN_LISTEN_ADDR）。 |
| `Local accounts are disabled on this server. Redeem an invite code to sign in.` | 此服务器已禁用本地账号，请兑换邀请码以登录。 |
| `Local accounts are disabled on this server. Enter the server passphrase to sign in.` | 此服务器已禁用本地账号，请输入服务器口令以登录。 |
| `Invalid username or password.` | 用户名或密码错误。 |
| `That username is already taken.` | 该用户名已被占用。 |
| `Too many attempts. Please wait and try again.` | 尝试次数过多，请稍后再试。 |

*(All validation and error strings are stored in `clients/apple/Sources/MumboUI/Resources/Localizable.xcstrings`.)*

---

## 5. Accessibility / VoiceOver Labels

- `AccountAuthSheet`: method picker `"Authentication Method"`; inputs `"Username"`, `"Password"`, `"Display Name (Optional)"`, `"Invite Code"`, `"Server Passphrase"`; submit button mirrors active mode title (`"Sign In"`, `"Create Account"`, `"Redeem Invite"`, `"Continue"`).
- `sidebarFooter`: `"Sign In"` (Guest) or `"Log out and clear stored credentials"` (signed in).
- `MumboGuestDirectMessageBannerView`: combined message + `"Sign In"` button.
- `AdminAuthSheet`: unavailable card combines heading + configuration instructions (`accessibilityElement(children: .combine)`); token field `"Operator Token"`.
