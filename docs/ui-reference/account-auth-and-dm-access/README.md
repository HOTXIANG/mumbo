# Account Sign-In/Register, Guest DM Access, Session Persistence & Operator Token UX Reference (Apple Benchmark)

> **Source baseline:** `clients/apple/` (macOS 14+ / iOS 17+, SwiftUI + Liquid Glass / Material layering, synthetic demo data only).
> **Issues:** `#925` (initial account auth, Guest DM access, Operator Token gating), `#961` (restored Leave Server footer action, no raw `usr_...` display leaks, cross-restart persistence + proactive refresh + optional Keychain remembered password, and pre-connect `Guest` / `Account` sign-in).
> **Cross-platform mandate:** Android, Windows, Linux, and optional Web clients MUST replicate these layout proportions, surface materials, semantic colors, and state invariants using their native UI SDKs per [`docs/UI_DESIGN_RULES.md`](../../UI_DESIGN_RULES.md) and [`docs/ui-reference/neomumble/design-tokens.md`](../neomumble/design-tokens.md).

---

## 1. Visual & Screenshot Archive Status

> **Note:** Canonical macOS Light/Dark PNG captures MUST be produced from the real `MumboApp` executable's production scenes inside a focused active-key window (`NSApp.isActive && window.isKeyWindow`) via WindowServer composition (`scripts/capture-macos-ui-reference.sh --scenario <id>`) with 100% synthetic data (`MockVoiceTransport` + in-memory `MumboSessionStore`) per `docs/UI_DESIGN_RULES.md` §2. Synthetic capture scenarios for this feature are queued as a follow-up macOS capture-environment task; all layout metrics, tokens, copy strings, and state rules below are authoritative from the implemented SwiftUI views.

### Synthetic-Data Light/Dark Screenshot Checklist
- [ ] `account-auth-login-light.png` / `account-auth-login-dark.png` — `WindowGroup("Mumbo")` → `.sheet { AccountAuthSheet }` (`local_login`, `allow_local_accounts: true`, opt-in `"Remember account & password"` toggle).
- [ ] `account-auth-register-invite-light.png` / `account-auth-register-invite-dark.png` — `AccountAuthSheet` (`local_register`, `auth_mode: "invite_only"`, showing Invite Code field).
- [ ] `account-auth-register-passphrase-light.png` / `account-auth-register-passphrase-dark.png` — `AccountAuthSheet` (`local_register`, `auth_mode: "passphrase"`, showing Server Passphrase field).
- [ ] `account-auth-local-disabled-light.png` / `account-auth-local-disabled-dark.png` — `AccountAuthSheet` (`allow_local_accounts: false`, local tabs hidden + explanatory notice).
- [ ] `sidebar-footer-guest-signin-leave-light.png` / `sidebar-footer-guest-signin-leave-dark.png` — `MumboWorkspaceView` `sidebarFooter` showing `Guest · <name>` + `Sign In` + dedicated `Leave Server` button.
- [ ] `sidebar-footer-registered-leave-light.png` / `sidebar-footer-registered-leave-dark.png` — `MumboWorkspaceView` `sidebarFooter` showing `Registered · <preferredDisplayLabel>` (no `usr_...`) + dedicated `Leave Server` button (non-destructive).
- [ ] `welcome-quick-connect-account-light.png` / `welcome-quick-connect-account-dark.png` — `WelcomeQuickConnectCard` `Guest` / `Account` segmented picker with Username, Password, optional Display Name, and opt-in `"Remember account & password"` toggle.
- [ ] `bookmark-editor-account-light.png` / `bookmark-editor-account-dark.png` — `ServerBookmarkEditorView` in `Account` mode showing ephemeral `SecureField` Password and `"Remember account & password"` toggle.
- [ ] `preferences-account-guest-light.png` / `preferences-account-guest-dark.png` — `Settings { PreferencesView }` Account tab (`Sign In / Create Account`, `Remembered Password: Not saved`).
- [ ] `preferences-account-signedin-light.png` / `preferences-account-signedin-dark.png` — `Settings { PreferencesView }` Account tab (technical `User ID`, `Display Name`, `Username`, `Remembered Password: Saved in Keychain`, destructive `Sign Out & Clear Credentials`).
- [ ] `keychain-write-failure-toast-light.png` / `keychain-write-failure-toast-dark.png` — `ToastView` warning toast when Keychain save returns non-`errSecSuccess` (e.g. `-34018`).
- [ ] `dm-guest-banner-light.png` / `dm-guest-banner-dark.png` — `MessagesView` DM thread inline banner above composer (`guest_direct_messages: false`).
- [ ] `admin-auth-operator-unavailable-light.png` / `admin-auth-operator-unavailable-dark.png` — `AdminAuthSheet` (`admin_api_available: false`, explanation card replacing `SecureField`).
- [ ] `admin-auth-operator-404-light.png` / `admin-auth-operator-404-dark.png` — `AdminAuthSheet` (`admin_api_available: nil`, after HTTP `404` short-circuit).

---

## 2. Design Tokens & Layout Metrics

| Surface / Component | View Type | Dimensions / Corner Radius / Padding | Typography & Semantic Colors |
| --- | --- | --- | --- |
| Account Auth Sheet (`AccountAuthSheet`) | Grouped `Form` in `NavigationStack` | macOS min `440 × 360 pt` (`.formStyle(.grouped)`); iOS/iPadOS `.navigationBarTitleDisplayMode(.inline)` | Segmented mode picker (`Sign In`, `Create Account`, `Invite Code`, `Passphrase`); opt-in `"Remember account & password"` toggle in `.localLogin`; inline errors `.caption` `.red`; footer `.caption2` `.secondary`; notice `info.circle.fill` `.secondary` |
| Connected Sidebar Footer (`MumboRootView.sidebarFooter`) | Single-line identity & action row in `.ultraThinMaterial` footer | Horizontal padding `10 pt`, vertical `8 pt`, spacing `6 pt`; `Sign In` `.borderedProminent` `.controlSize(.mini)`; `Leave Server` icon button `rectangle.portrait.and.arrow.right` `.borderless` `.controlSize(.mini)` | Guest badge `person.crop.circle` `.secondary`; locked Keychain `lock.fill` `.orange`; signed-in `checkmark.shield.fill` `Color.accentColor`; label `preferredDisplayLabel` `.caption2.monospaced()` truncated `.middle` — NEVER shows raw `usr_...` |
| Welcome Hub Sidebar Footer (`WelcomeSidebarContent.sidebarFooter`) | Compact identity & utility row | Horizontal padding `12 pt`, vertical `9 pt`, spacing `8 pt`; `44 × 44 pt` hit target on iOS/iPadOS | Displays `identity.preferredDisplayLabel` + `identityTypeLabel`; destructive logout icon button triggers `showingLogoutConfirmation` alert |
| Welcome Identity Card (`WelcomeIdentitySummaryCard`) | Static glass card (`GlassEffectModifier`) | Corner radius `18 pt`, padding `16 pt` | Primary title `identity.preferredDisplayLabel` `.subheadline.weight(.semibold)`, optional secondary `@preferredHandle` `.caption.monospaced()` (suppressed for `usr_...`); `"Log Out & Clear Credentials"` destructive bordered `.small` button |
| Welcome Quick Connect (`WelcomeQuickConnectCard`) | Static glass card (`GlassEffectModifier`) | Corner radius `18 pt`, padding `16 pt`, vertical spacing `14 pt` | Segmented `Guest` / `Account` picker; in `Account` mode: Username + `SecureField` Password + optional Display Name + `.caption` `"Remember account & password"` toggle |
| Bookmark Editor (`ServerBookmarkEditorView`) | Grouped `Form` in `NavigationStack` | macOS min `420 × 300 pt` (`Guest`) / `420 × 360 pt` (`Account`) | Segmented `Guest` / `Account` picker; ephemeral `SecureField` Password (never persisted on bookmark); opt-in `"Remember account & password"` toggle; Keychain-only explanatory footer `.caption2` |
| Preferences Account (`PreferencesView.accountTab`) | Grouped `Form` | Standard macOS Settings / iOS NavigationStack `List` | Sole technical `User ID` (`usr_...`) row; `Display Name` & `Username` rows; `Remembered Password` boolean status row (`key.fill` `.green` `"Saved in Keychain"` vs `"Not saved"`); destructive `"Sign Out & Clear Credentials"` button |
| Guest DM Banner (`MumboGuestDirectMessageBannerView`) | Static inline banner above composer (never on scrolling rows) | Corner radius `12 pt` (continuous), padding `12 h / 8 v`, border `1 pt` hairline | Light accent `#1D4ED8` (Blue-700): fill `@0.08`, border `@0.24`; Dark accent `#93C5FD` (Blue-300): fill `@0.14`, border `@0.34`; icon `person.crop.circle.badge.exclamationmark` `16 pt .semibold`; text `.caption.weight(.medium)`; `.borderedProminent` `.controlSize(.small)` `Sign In` CTA |
| DM Row / Header / Picker (`DirectMessagesUI`) | List row / header bar / popover | Standard DM metrics (`MumboDirectMessageUIStyle`) | Title uses `MumboDirectMessageDisplayLogic.resolvedDisplayTitle`; `@handle` subtitle and `"·"` separator are suppressed whenever the identifier starts with `usr_` |
| Actionable & Keychain Failure Toast (`ToastView`) | Static floating glass capsule toast | Corner radius `24 pt` capsule, padding `16 h / 10 v`, max width `620 pt` on macOS/iPad; auto-dismiss `3.5 s` (`6 s` when actionable) | DM `403` uses red `exclamationmark.triangle.fill` + `Sign In` button; Keychain write failure uses non-blocking `info.circle.fill` toast: `"Couldn't save login to Keychain (status ...). You may need to sign in again next launch."` (zero secrets/tokens) |
| Operator Auth Sheet (`AdminAuthSheet`) | Grouped `Form` in `NavigationStack` | macOS min `440 × 300 pt` (`.formStyle(.grouped)`); iOS/iPadOS `.inline` | Header `About Operator Tokens` (`shield.lefthalf.filled` `Color.accentColor`); unavailable card `exclamationmark.shield.fill` `.orange`; role pills `admin` `.red`, `moderator` `.orange`, `viewer` `.blue` (`@0.16`) |

> **Scroll-performance compliance:** `MumboGuestDirectMessageBannerView`, `ToastView`, `WelcomeQuickConnectCard`, and `WelcomeIdentitySummaryCard` are static floating/composer/hub chrome only. Zero blur/refraction shaders are attached to scrolling chat or channel-tree rows.

---

## 3. Interaction, Capability & Security Invariants

1. **Non-Destructive `Leave Server` vs. Destructive `Sign Out & Clear Credentials`:**
   - `MumboRootView.sidebarFooter` ALWAYS displays a dedicated `Leave Server` (`disconnectFromServer()`) button for both Guests and signed-in accounts (even if Keychain is locked). For Guests, `Sign In` sits beside `Leave Server` rather than replacing it.
   - `Leave Server` disconnects and returns to Welcome Hub **without** revoking server refresh tokens or deleting stored Keychain session / `.accountPassword` entries.
   - Destructive `Sign Out & Clear Credentials` lives strictly in `PreferencesView` Account tab and Welcome Hub identity card/footer row. After confirmation (`showingLogoutConfirmation`), `logoutAndClearCredentials()` calls `POST /api/v1/auth/logout` (best-effort), deletes stored auth session **and** `.accountPassword` (even when `includePassphrase == false`), clears `rememberedPasswordServerURLs`, and resets `rememberPassword = false` on matching bookmarks.
2. **Human-Readable Display Labels & Zero Raw `usr_...` Leaks:**
   - `MumboResolvedIdentitySummary.resolveDisplayLabel(displayName:username:userID:isGuest:)` precedence: trimmed non-`usr_` `displayName` → trimmed `username` (stripping duplicate leading `@`) → trimmed `userID` (Guest only, or `"Guest"` if empty) → `"Member"` (non-guest fallback).
   - `preferredHandle` returns `nil` whenever no non-empty username exists and `userID` starts with `usr_`, suppressing `@usr_...` in Welcome Hub cards, recent rows, DM picker, and DM thread headers.
   - `MumboSessionStore.effectiveLocalDisplayName`, speculative/channel join requests, `MumboRootView.sidebarFooter`, `WelcomeView` footer/card/rows, and DM chrome never leak raw `usr_...` when a display name or username is available. Technical `usr_...` remains visible solely in `PreferencesView` Account's `User ID` row.
3. **Zero-Prompt Startup Hydration & Pre-Speculative Session Restore:**
   - Welcome Hub `.onAppear` invokes `store.hydrateSavedIdentities()`, reading secret-free `MumboResolvedIdentitySummary` records and boolean remembered-password flags (`kSecReturnAttributes`, no secret bytes) for known bookmark/recent/indexed canonical URLs with zero auth prompts, zero network calls, and zero microphone/audio initialization.
   - `MumboSessionStore.connect(to:autoJoinRoot:accountPassword:rememberPassword:)` restores stored sessions **before** launching `speculativeAttempt`, eliminating fresh-launch Guest flashes and double-joins.
   - Token freshness check (`nowProvider` injectable): when `accessToken` is missing, empty, unparseable, expired, or within `<= 60 s` of `accessExpiresAt`, `connect` automatically calls `POST /api/v1/auth/refresh` and persists rotated tokens before minting the join token.
   - Transparent re-auth fallback: if `POST /api/v1/auth/refresh` fails as expired/revoked (HTTP `401`/`403` or expired/revoked code) and the bookmark/account opted into `rememberPassword == true` with a stored `.accountPassword` matching the account username, `connect` transparently calls `POST /api/v1/auth/session` (`mode: "local_login"`), persists the rotated session, and proceeds to join. If re-auth fails (or refresh was rejected with no remembered password), `connect` surfaces an error toast and aborts without silently downgrading to Guest.
4. **Pre-Connect `Account` Mode & Ephemeral Secret Hygiene:**
   - `WelcomeQuickConnectCard` and `ServerBookmarkEditorView` support `Guest` vs `Account` mode with optional Display Name and opt-in `"Remember account & password"` toggle.
   - Connecting in `Account` mode completes `local_login` before `speculativeAttempt` and root channel join (zero Guest flash, zero double-join). Clicking a saved `Account` bookmark with neither a cached non-guest session nor a remembered password opens an ephemeral password prompt sheet.
   - All password/passphrase/invite `@State` fields (`quickPassword`, `passwordInput`, `AccountAuthSheet.passwordInput`, `accountConnectPromptPassword`) are cleared immediately on submit (before `await`), mode switch, cancel, and `.onDisappear`.
   - `MumboServerBookmark` stores ONLY non-secret fields (`authMode`, `savedUsername`, `rememberPassword`; key name distinct from forbidden `"password"`). `exportBookmarksJSON()` always emits `rememberPassword: false`; `importBookmarksJSON` resets `rememberPassword: false` and continues rejecting forbidden secret keys via `BookmarkImportError.forbiddenSecretField(name:)`.
   - Unchecking `"Remember account & password"` or deleting the last opt-in bookmark for a canonical URL deletes `.accountPassword` from Keychain immediately.
5. **Keychain Write-Failure Resilience:**
   - If Keychain writes return a non-`errSecSuccess` status (e.g., `-34018` / `errSecMissingEntitlement` on unsigned/ad-hoc dev builds), `MumboSessionStore` keeps the authenticated session alive in memory (`hasStoredCredentials = false`), logs only the redacted status code to `MumboDiagnosticsLogBuffer` (category `.security`), and displays a clear non-blocking warning toast instead of failing silently.
6. **Cross-Platform Secret Storage Matrix (Replication Contract):**

| Platform | Vault / Backing Store | Protection & Non-Sync Requirement | Password/Token Outside Vault |
| --- | --- | --- | --- |
| Apple (`clients/apple/`) | Keychain (`kSecClassGenericPassword`) | `kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly`, `kSecAttrSynchronizable = kCFBooleanFalse` | Forbidden (`UserDefaults`, JSON export, MCP, logs) |
| Android (`clients/android/`) | Android Keystore + encrypted prefs/storage | Hardware-backed where available, excluded from Auto Backup / cloud sync | Forbidden (`SharedPreferences`, export, logs) |
| Windows (`clients/windows/`) | Credential Locker / DPAPI (`CurrentUser`) | Device-local user scope, non-roaming / non-sync | Forbidden (`appsettings`, JSON export, logs) |
| Linux (`clients/linux/`) | Secret Service (`libsecret` / org.freedesktop.secrets) | Locked desktop keyring; graceful locked-state warning when unavailable | Forbidden (plain config files, export, logs) |
| Web (`clients/web/`) | Non-persistent / session-only memory (or browser-managed password autofill only) | Do NOT persist account passwords in `localStorage`, `sessionStorage`, or `IndexedDB`; clear on tab close | Forbidden (storage, exports, URLs, logs) |

---

## 4. Localization Copy Table (`en` / `zh-Hans`)

| Key (`en`) | `zh-Hans` |
| --- | --- |
| `Leave Server` | 离开服务器 |
| `Disconnect from Server` | 断开服务器连接 |
| `Guest` | 访客 |
| `Account` | 账号 |
| `Connection Mode` | 连接模式 |
| `Remember account & password` | 记住账号与密码 |
| `Remembered Password` | 已记住密码 |
| `Saved in Keychain` | 已保存至钥匙串 |
| `Not saved` | 未保存 |
| `Sign In` | 登录 |
| `Sign In / Create Account` | 登录 / 创建账号 |
| `Create Account` | 创建账号 |
| `Sign Out` | 退出登录 |
| `Sign Out & Clear Credentials` | 退出登录并清除凭据 |
| `Member` | 成员 |
| `Please enter your account password to sign in.` | 请输入账号密码以登录。 |
| `Enter your password to sign in to this account.` | 请输入密码以登录此账号。 |
| `Your session expired. Please sign in again.` | 会话已过期，请重新登录。 |
| `Password (saved in Keychain)` | 密码（已保存至钥匙串） |
| `Passwords are stored only in Keychain (This Device Only) when enabled and are never included in bookmarks or exports.` | 启用后密码仅保存在本机钥匙串中，绝不会写入书签或导出文件。 |
| `Log Out & Clear Credentials?` | 退出登录并清除凭据？ |
| `This revokes your active refresh token on the server and removes all stored Keychain credentials (including any remembered password) for this server.` | 这将在服务器上吊销当前刷新令牌，并清除此服务器在钥匙串中保存的所有凭据（包括已记住的密码）。 |
| `Couldn't save login to Keychain (status %@). You may need to sign in again next launch.` | 无法将登录状态保存到钥匙串（状态 %@）。下次启动时可能需要重新登录。 |
| `Direct messages require a signed-in account.` | 发送私信需要先登录账号。 |
| `Sign in required` | 需要登录 |
| `About Operator Tokens` | 关于运维令牌 |
| `Admin API Unavailable on This Listener` | 此监听地址未启用管理 API |
| `Operator Sign In (Unavailable)…` | 运维登录（不可用）… |
| `Invalid username or password.` | 用户名或密码错误。 |
| `That username is already taken.` | 该用户名已被占用。 |
| `Too many attempts. Please wait and try again.` | 尝试次数过多，请稍后再试。 |

*(All validation and error strings are stored in `clients/apple/Sources/MumboUI/Resources/Localizable.xcstrings`.)*

---

## 5. Accessibility / VoiceOver Labels

- `AccountAuthSheet`: method picker `"Authentication Method"`; inputs `"Username"`, `"Password"`, `"Display Name (Optional)"`, `"Invite Code"`, `"Server Passphrase"`; opt-in toggle `"Remember account & password"`; submit button mirrors active mode title.
- `MumboRootView.sidebarFooter`: `"Sign In"` (Guest only) + `"Leave Server"` (always visible when connected, tooltip `"Disconnect from Server"`).
- `WelcomeSidebarContent.sidebarFooter`: `"Log out and clear credentials"` (destructive confirmation) + `"Preferences"`.
- `WelcomeQuickConnectCard` & `ServerBookmarkEditorView`: mode picker `"Connection Mode"`; inputs `"Username"`, `"Password"`, `"Display Name (Optional)"`; toggle `"Remember account & password"`.
- `PreferencesView.accountTab`: technical `"User ID"` row, boolean `"Remembered Password"` status row, destructive `"Sign Out & Clear Credentials"` button.
- `MumboGuestDirectMessageBannerView`: combined message + `"Sign In"` button.
- `AdminAuthSheet`: unavailable card combines heading + configuration instructions (`accessibilityElement(children: .combine)`); token field `"Operator Token"`.
