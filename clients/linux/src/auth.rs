//! Headless Account Sign-In / Registration policy, validation, copy, and
//! privacy-safe error mappers aligned with Apple `AccountAuthSheet.swift` and
//! `docs/ui-reference/account-auth-and-dm-access/README.md`.

use mumbo_core::channel_switch::parse_rfc3339_millis;
use mumbo_core::credentials::{
    preferred_display_label_parts, preferred_handle_parts, CredentialStoreError,
    ResolvedIdentitySummary,
};
use mumbo_core::AuthSessionRequest;
use serde::{Deserialize, Serialize};

use crate::api::{ApiError, ServerCapabilities};

pub const MIN_USERNAME_LEN: usize = 3;
pub const MAX_USERNAME_LEN: usize = 64;
pub const MIN_PASSWORD_LEN: usize = 8;
pub const MAX_PASSWORD_LEN: usize = 128;
pub const ACCESS_TOKEN_REFRESH_LEEWAY_MS: i64 = 60_000;

pub const KEYRING_FALLBACK_NOTICE: &str =
    "System keyring is unavailable. Login stays in memory for this session only.";
pub const KEYRING_FALLBACK_NO_DBUS_NOTICE: &str =
    "System keyring is unavailable (no D-Bus session). Login stays in memory for this session only.";
pub const KEYRING_FALLBACK_NO_TOOL_NOTICE: &str =
    "System keyring is unavailable (secret-tool not installed). Login stays in memory for this session only.";
pub const SESSION_EXPIRED_REAUTH_NOTICE: &str = "Your session expired. Please sign in again.";

/// Connection auth mode stored as non-secret metadata on a server bookmark.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Default, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum BookmarkAuthMode {
    #[default]
    Guest,
    Account,
}

impl BookmarkAuthMode {
    pub const fn as_str(self) -> &'static str {
        match self {
            Self::Guest => "guest",
            Self::Account => "account",
        }
    }

    pub fn parse(raw: &str) -> Self {
        if raw.trim().eq_ignore_ascii_case("account") {
            Self::Account
        } else {
            Self::Guest
        }
    }
}

/// Visibility policy for the connected sidebar identity footer.
/// Both Guests and Signed-In Accounts keep a dedicated Leave Server button;
/// Guests also display Sign In beside it (never replacing Leave Server).
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct SidebarFooterVisibility {
    pub show_leave_server: bool,
    pub show_sign_in: bool,
}

/// Computes sidebar footer button visibility for Guest, Signed-In, locked, and disconnected states.
pub fn sidebar_footer_visibility(
    is_connected: bool,
    is_signed_in_account: bool,
    is_credential_store_locked: bool,
) -> SidebarFooterVisibility {
    if !is_connected {
        return SidebarFooterVisibility {
            show_leave_server: false,
            show_sign_in: false,
        };
    }
    SidebarFooterVisibility {
        show_leave_server: true,
        show_sign_in: !is_signed_in_account && !is_credential_store_locked,
    }
}

/// Returns `true` when `access_token` is missing, blank, unparseable, expired,
/// or within `<= 60 s` of `access_expires_at` relative to `now_ms`.
pub fn access_token_needs_refresh(
    access_token: Option<&str>,
    access_expires_at: Option<&str>,
    now_ms: i64,
) -> bool {
    let Some(tok) = access_token.map(str::trim).filter(|s| !s.is_empty()) else {
        return true;
    };
    let _ = tok;
    let Some(expires_raw) = access_expires_at.map(str::trim).filter(|s| !s.is_empty()) else {
        return true;
    };
    let Some(expires_ms) = parse_rfc3339_millis(expires_raw) else {
        return true;
    };
    expires_ms.saturating_sub(now_ms) <= ACCESS_TOKEN_REFRESH_LEEWAY_MS
}

/// Returns `true` when `POST /api/v1/auth/refresh` failed due to auth rejection
/// (`401`/`403` or known expired/revoked code) rather than a transient network/5xx error.
pub fn is_refresh_auth_rejection(err: &ApiError) -> bool {
    match err {
        ApiError::Http {
            status: 401 | 403, ..
        } => true,
        ApiError::Http { code, .. } => matches!(
            code.trim().to_ascii_lowercase().as_str(),
            "refresh_token_reused"
                | "session_revoked"
                | "refresh_token_expired"
                | "invalid_refresh_token"
                | "unauthorized"
                | "invalid_credentials"
        ),
        _ => false,
    }
}

/// Formats a redacted, non-blocking warning when saving credentials fails.
pub fn credential_save_failure_notice(err: &CredentialStoreError) -> String {
    match err {
        CredentialStoreError::InteractionNotAllowed => {
            "Couldn't save login to system keyring (keyring locked). You may need to sign in again next launch.".to_string()
        }
        CredentialStoreError::NotSupported => KEYRING_FALLBACK_NOTICE.to_string(),
        CredentialStoreError::StorageFailed { code } => format!(
            "Couldn't save login to system keyring (status {code}). You may need to sign in again next launch."
        ),
        other => format!(
            "Couldn't save login to system keyring ({}). You may need to sign in again next launch.",
            other.code()
        ),
    }
}

/// Resolves a peer's human-readable label for DM headers/rows/mentions without
/// leaking raw `usr_...` account IDs when a display name is absent.
pub fn resolve_peer_display_label<'a>(
    display_name: Option<&'a str>,
    peer_identity: &'a str,
) -> &'a str {
    let is_guest = !peer_identity.trim().starts_with("usr_");
    preferred_display_label_parts(display_name, None, Some(peer_identity), is_guest)
}

/// Resolves a peer's `@handle` component (without leading `@`), returning `None`
/// for raw `usr_...` identities so user-facing chrome never renders `@usr_...`.
pub fn resolve_peer_handle(peer_identity: &str) -> Option<&str> {
    preferred_handle_parts(None, Some(peer_identity))
}

/// Returns `true` when clicking a saved `Account` bookmark requires an ephemeral
/// password prompt because neither a matching non-guest cached session nor a
/// matching bound remembered password is present. Fails closed on missing/mismatched owner.
pub fn bookmark_needs_password_prompt(
    auth_mode: BookmarkAuthMode,
    expected_username: Option<&str>,
    hydrated_summary: Option<&ResolvedIdentitySummary>,
    has_bound_remembered_password: bool,
    is_credential_store_locked: bool,
) -> bool {
    if auth_mode != BookmarkAuthMode::Account || is_credential_store_locked {
        return false;
    }
    let expected = expected_username
        .map(normalized_username)
        .unwrap_or_default();
    if expected.is_empty() {
        return true;
    }
    let has_matching_session = hydrated_summary.is_some_and(|summary| {
        !summary.is_guest
            && summary
                .username
                .as_deref()
                .map(normalized_username)
                .is_some_and(|u| !u.is_empty() && u == expected)
    });
    !has_matching_session && !has_bound_remembered_password
}

pub const DIRECT_MESSAGES_REQUIRE_ACCOUNT: &str = "Direct messages require a signed-in account.";
pub const DIRECT_MESSAGE_FAILURE_GENERIC: &str = "Direct message could not be sent.";
pub const DIRECT_MESSAGE_FAILURE_REASON_SIGN_IN_REQUIRED: &str = "Sign in required";
pub const LOCAL_ACCOUNTS_DISABLED_INVITE_NOTICE: &str =
    "Local accounts are disabled on this server. Redeem an invite code to sign in.";
pub const LOCAL_ACCOUNTS_DISABLED_PASSPHRASE_NOTICE: &str =
    "Local accounts are disabled on this server. Enter the server passphrase to sign in.";

/// Supported account authentication methods matching `POST /api/v1/auth/session`.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub enum AccountAuthMode {
    LocalLogin,
    LocalRegister,
    Invite,
    Passphrase,
}

impl AccountAuthMode {
    pub const fn as_str(self) -> &'static str {
        match self {
            Self::LocalLogin => "local_login",
            Self::LocalRegister => "local_register",
            Self::Invite => "invite",
            Self::Passphrase => "passphrase",
        }
    }

    pub const fn title(self) -> &'static str {
        match self {
            Self::LocalLogin => "Sign In",
            Self::LocalRegister => "Create Account",
            Self::Invite => "Invite Code",
            Self::Passphrase => "Passphrase",
        }
    }

    pub const fn submit_label(self) -> &'static str {
        match self {
            Self::LocalLogin => "Sign In",
            Self::LocalRegister => "Create Account",
            Self::Invite => "Redeem Invite",
            Self::Passphrase => "Continue",
        }
    }
}

/// Returns ordered auth modes enabled for the connected server's capabilities.
/// Hides `local_login` and `local_register` when `allow_local_accounts == Some(false)`.
pub fn available_modes(caps: &ServerCapabilities) -> Vec<AccountAuthMode> {
    if caps.are_local_accounts_explicitly_disabled() {
        if caps.normalized_auth_mode().as_deref() == Some("passphrase") {
            return vec![AccountAuthMode::Passphrase, AccountAuthMode::Invite];
        }
        return vec![AccountAuthMode::Invite, AccountAuthMode::Passphrase];
    }
    vec![
        AccountAuthMode::LocalLogin,
        AccountAuthMode::LocalRegister,
        AccountAuthMode::Invite,
        AccountAuthMode::Passphrase,
    ]
}

/// Selects the initial auth mode for `caps`.
pub fn default_mode(caps: &ServerCapabilities) -> AccountAuthMode {
    let available = available_modes(caps);
    let mode = caps.normalized_auth_mode();
    if caps.are_local_accounts_explicitly_disabled() {
        return available
            .first()
            .copied()
            .unwrap_or(AccountAuthMode::Invite);
    }
    if mode.as_deref() == Some("invite_only") && available.contains(&AccountAuthMode::Invite) {
        return AccountAuthMode::Invite;
    }
    if mode.as_deref() == Some("passphrase") && available.contains(&AccountAuthMode::Passphrase) {
        return AccountAuthMode::Passphrase;
    }
    available
        .first()
        .copied()
        .unwrap_or(AccountAuthMode::LocalLogin)
}

/// Returns explanatory notice text when local accounts are explicitly disabled.
pub fn local_accounts_disabled_notice(caps: &ServerCapabilities) -> Option<&'static str> {
    if !caps.are_local_accounts_explicitly_disabled() {
        return None;
    }
    if caps.requires_passphrase_for_registration() {
        Some(LOCAL_ACCOUNTS_DISABLED_PASSPHRASE_NOTICE)
    } else {
        Some(LOCAL_ACCOUNTS_DISABLED_INVITE_NOTICE)
    }
}

/// Trims and lowercases a username matching `server/internal/auth/service.go`.
pub fn normalized_username(raw: &str) -> String {
    raw.trim().to_ascii_lowercase()
}

/// Validates a registration username (`3–64` chars, `[a-z0-9_.-]`).
pub fn validate_username(raw: &str) -> Option<&'static str> {
    let normalized = normalized_username(raw);
    if normalized.len() < MIN_USERNAME_LEN {
        return Some("Username must be at least 3 characters.");
    }
    if normalized.chars().count() > MAX_USERNAME_LEN {
        return Some("Username must be 64 characters or fewer.");
    }
    if !normalized
        .chars()
        .all(|c| c.is_ascii_lowercase() || c.is_ascii_digit() || matches!(c, '_' | '-' | '.'))
    {
        return Some("Username may only contain letters, numbers, '_', '-', and '.'.");
    }
    None
}

/// Validates a registration password (`len >= 8` bytes, `chars <= 128`).
pub fn validate_registration_password(raw: &str) -> Option<&'static str> {
    if raw.len() < MIN_PASSWORD_LEN {
        return Some("Password must be at least 8 characters.");
    }
    if raw.chars().count() > MAX_PASSWORD_LEN {
        return Some("Password must be 128 characters or fewer.");
    }
    None
}

/// Reports whether the submit button should be enabled for the given inputs.
pub fn can_submit(
    mode: AccountAuthMode,
    caps: &ServerCapabilities,
    username: &str,
    password: &str,
    invite_code: &str,
    passphrase: &str,
) -> bool {
    let trimmed_invite = invite_code.trim();
    let trimmed_passphrase = passphrase.trim();
    match mode {
        AccountAuthMode::LocalLogin => {
            if caps.are_local_accounts_explicitly_disabled() {
                return false;
            }
            !normalized_username(username).is_empty() && !password.is_empty()
        }
        AccountAuthMode::LocalRegister => {
            if caps.are_local_accounts_explicitly_disabled() {
                return false;
            }
            if validate_username(username).is_some() {
                return false;
            }
            if validate_registration_password(password).is_some() {
                return false;
            }
            if caps.requires_invite_for_registration() && trimmed_invite.is_empty() {
                return false;
            }
            if caps.requires_passphrase_for_registration() && trimmed_passphrase.is_empty() {
                return false;
            }
            true
        }
        AccountAuthMode::Invite => !trimmed_invite.is_empty(),
        AccountAuthMode::Passphrase => !trimmed_passphrase.is_empty(),
    }
}

fn non_empty_trimmed(raw: &str) -> Option<String> {
    let trimmed = raw.trim();
    if trimmed.is_empty() {
        None
    } else {
        Some(trimmed.to_string())
    }
}

/// Builds the `POST /api/v1/auth/session` request payload for `mode`.
pub fn make_session_request(
    mode: AccountAuthMode,
    caps: &ServerCapabilities,
    username: &str,
    password: &str,
    display_name: &str,
    invite_code: &str,
    passphrase: &str,
) -> AuthSessionRequest {
    let clean_display_name = non_empty_trimmed(display_name);
    let clean_username = non_empty_trimmed(&normalized_username(username));
    let clean_invite = non_empty_trimmed(invite_code);
    let clean_passphrase = non_empty_trimmed(passphrase);
    match mode {
        AccountAuthMode::LocalLogin => AuthSessionRequest {
            mode: Some(AccountAuthMode::LocalLogin.as_str().to_string()),
            display_name: clean_display_name,
            passphrase: None,
            invite_code: None,
            username: clean_username,
            password: Some(password.to_string()),
        },
        AccountAuthMode::LocalRegister => AuthSessionRequest {
            mode: Some(AccountAuthMode::LocalRegister.as_str().to_string()),
            display_name: clean_display_name,
            passphrase: if caps.requires_passphrase_for_registration() {
                clean_passphrase
            } else {
                None
            },
            invite_code: if caps.requires_invite_for_registration() {
                clean_invite
            } else {
                None
            },
            username: clean_username,
            password: Some(password.to_string()),
        },
        AccountAuthMode::Invite => AuthSessionRequest {
            mode: Some(AccountAuthMode::Invite.as_str().to_string()),
            display_name: clean_display_name,
            passphrase: None,
            invite_code: clean_invite,
            username: None,
            password: None,
        },
        AccountAuthMode::Passphrase => AuthSessionRequest {
            mode: Some(AccountAuthMode::Passphrase.as_str().to_string()),
            display_name: clean_display_name,
            passphrase: clean_passphrase,
            invite_code: None,
            username: None,
            password: None,
        },
    }
}

/// Maps server auth errors to static, secret-free user-facing copy.
/// Never echoes raw server error messages or submitted secrets.
pub fn map_auth_error(err: &ApiError) -> String {
    let ApiError::Http { status, code, .. } = err else {
        return "Unable to reach the server. Please check your connection and try again."
            .to_string();
    };
    let normalized = code.trim().to_ascii_lowercase();
    let static_msg = match normalized.as_str() {
        "invalid_credentials" => "Invalid username or password.",
        "username_taken" => "That username is already taken.",
        "invalid_invite" => "The invite code is invalid.",
        "invite_required" => "An invite code is required for this server.",
        "invite_expired" => "This invite code has expired.",
        "invite_revoked" => "This invite code has been revoked.",
        "invite_exhausted" => "This invite code has reached its usage limit.",
        "local_accounts_disabled" => "Local accounts are disabled on this server.",
        "passphrase_required" => "A server passphrase is required.",
        "invalid_passphrase" => "The server passphrase is incorrect.",
        "invalid_request" | "invalid_input" => "Please check your details and try again.",
        "refresh_token_reused" => "Your session was invalidated. Please sign in again.",
        "session_revoked" | "refresh_token_expired" | "invalid_refresh_token" => {
            "Your session has expired. Please sign in again."
        }
        "rate_limited" => "Too many attempts. Please wait and try again.",
        "auth_unavailable" => "Authentication is temporarily unavailable on this server.",
        "federation_not_implemented" => "External sign-in is not supported on this server.",
        "unauthorized" => "Your session is not authorized. Please sign in again.",
        _ => return format!("Authentication failed (HTTP {status})."),
    };
    static_msg.to_string()
}

/// Returns `true` when `err` is HTTP `403 account_required`.
pub fn is_direct_message_account_required_error(err: &ApiError) -> bool {
    matches!(
        err,
        ApiError::Http {
            status: 403,
            code,
            ..
        } if code.trim().eq_ignore_ascii_case("account_required")
    )
}

/// Maps a DM send error to static, privacy-safe copy and whether a Sign-In CTA should show.
pub fn map_direct_message_send_error(err: &ApiError) -> (&'static str, bool) {
    if is_direct_message_account_required_error(err) {
        (DIRECT_MESSAGES_REQUIRE_ACCOUNT, true)
    } else {
        (DIRECT_MESSAGE_FAILURE_GENERIC, false)
    }
}

/// Returns `true` when the Guest DM inline banner should be shown above the composer.
pub fn should_show_guest_dm_banner(
    is_connected: bool,
    has_direct_target: bool,
    is_signed_in_account: bool,
    is_credential_store_locked: bool,
    guest_direct_messages: Option<bool>,
    dm_requires_account: bool,
) -> bool {
    is_connected
        && has_direct_target
        && !is_signed_in_account
        && !is_credential_store_locked
        && (guest_direct_messages == Some(false) || dm_requires_account)
}

/// Returns `true` when an auth error code indicates the stored session is permanently invalid.
pub fn is_terminal_session_auth_error(err: &ApiError) -> bool {
    matches!(
        err,
        ApiError::Http {
            status: 401,
            code,
            ..
        } if matches!(
            code.trim().to_ascii_lowercase().as_str(),
            "refresh_token_reused"
                | "session_revoked"
                | "refresh_token_expired"
                | "invalid_refresh_token"
                | "unauthorized"
        )
    )
}

#[cfg(test)]
mod tests {
    use super::*;

    fn caps(auth_mode: Option<&str>, allow_local: Option<bool>) -> ServerCapabilities {
        ServerCapabilities {
            auth_mode: auth_mode.map(str::to_string),
            allow_local_accounts: allow_local,
            ..ServerCapabilities::default()
        }
    }

    #[test]
    fn available_and_default_modes_respect_capabilities() {
        let legacy = ServerCapabilities::default();
        assert_eq!(
            available_modes(&legacy),
            vec![
                AccountAuthMode::LocalLogin,
                AccountAuthMode::LocalRegister,
                AccountAuthMode::Invite,
                AccountAuthMode::Passphrase,
            ]
        );
        assert_eq!(default_mode(&legacy), AccountAuthMode::LocalLogin);

        let invite_no_local = caps(Some("invite_only"), Some(false));
        assert_eq!(
            available_modes(&invite_no_local),
            vec![AccountAuthMode::Invite, AccountAuthMode::Passphrase]
        );
        assert_eq!(default_mode(&invite_no_local), AccountAuthMode::Invite);
        assert_eq!(
            local_accounts_disabled_notice(&invite_no_local),
            Some(LOCAL_ACCOUNTS_DISABLED_INVITE_NOTICE)
        );

        let pass_no_local = caps(Some("passphrase"), Some(false));
        assert_eq!(
            available_modes(&pass_no_local),
            vec![AccountAuthMode::Passphrase, AccountAuthMode::Invite]
        );
        assert_eq!(default_mode(&pass_no_local), AccountAuthMode::Passphrase);
        assert_eq!(
            local_accounts_disabled_notice(&pass_no_local),
            Some(LOCAL_ACCOUNTS_DISABLED_PASSPHRASE_NOTICE)
        );

        let invite_with_local = caps(Some("invite_only"), Some(true));
        assert_eq!(default_mode(&invite_with_local), AccountAuthMode::Invite);
        assert!(available_modes(&invite_with_local).contains(&AccountAuthMode::LocalRegister));
        assert_eq!(local_accounts_disabled_notice(&invite_with_local), None);
    }

    #[test]
    fn validation_and_request_builder_match_server_rules() {
        assert_eq!(normalized_username("  Alice_01.Test "), "alice_01.test");
        assert!(validate_username("ab").is_some());
        assert!(validate_username("alice").is_none());
        assert!(validate_username("alice!bad").is_some());
        assert!(validate_username(&"a".repeat(65)).is_some());
        assert!(validate_username(&"a".repeat(64)).is_none());

        assert!(validate_registration_password("1234567").is_some());
        assert!(validate_registration_password("12345678").is_none());
        assert!(validate_registration_password(&"p".repeat(129)).is_some());
        assert!(validate_registration_password(&"p".repeat(128)).is_none());

        let invite_caps = caps(Some("invite_only"), Some(true));
        assert!(!can_submit(
            AccountAuthMode::LocalRegister,
            &invite_caps,
            "alice",
            "password123",
            "",
            "",
        ));
        assert!(can_submit(
            AccountAuthMode::LocalRegister,
            &invite_caps,
            "alice",
            "password123",
            "INV-123",
            "",
        ));
        let req = make_session_request(
            AccountAuthMode::LocalRegister,
            &invite_caps,
            "  Alice ",
            "password123",
            " Alice Display ",
            " INV-123 ",
            "unused-passphrase",
        );
        assert_eq!(req.mode.as_deref(), Some("local_register"));
        assert_eq!(req.username.as_deref(), Some("alice"));
        assert_eq!(req.display_name.as_deref(), Some("Alice Display"));
        assert_eq!(req.invite_code.as_deref(), Some("INV-123"));
        assert!(req.passphrase.is_none());

        let disabled_caps = caps(Some("optional"), Some(false));
        assert!(!can_submit(
            AccountAuthMode::LocalLogin,
            &disabled_caps,
            "alice",
            "password123",
            "",
            "",
        ));
        assert!(!can_submit(
            AccountAuthMode::LocalRegister,
            &disabled_caps,
            "alice",
            "password123",
            "",
            "",
        ));
    }

    #[test]
    fn error_mapping_is_static_and_never_echoes_secrets() {
        let secret = "super-secret-password-999";
        let cases = [
            (401, "invalid_credentials", "Invalid username or password."),
            (409, "username_taken", "That username is already taken."),
            (403, "invalid_invite", "The invite code is invalid."),
            (
                403,
                "invite_required",
                "An invite code is required for this server.",
            ),
            (403, "invite_expired", "This invite code has expired."),
            (403, "invite_revoked", "This invite code has been revoked."),
            (
                403,
                "invite_exhausted",
                "This invite code has reached its usage limit.",
            ),
            (
                403,
                "local_accounts_disabled",
                "Local accounts are disabled on this server.",
            ),
            (
                403,
                "passphrase_required",
                "A server passphrase is required.",
            ),
            (
                403,
                "invalid_passphrase",
                "The server passphrase is incorrect.",
            ),
            (
                400,
                "invalid_input",
                "Please check your details and try again.",
            ),
            (
                400,
                "invalid_request",
                "Please check your details and try again.",
            ),
            (
                401,
                "refresh_token_reused",
                "Your session was invalidated. Please sign in again.",
            ),
            (
                401,
                "session_revoked",
                "Your session has expired. Please sign in again.",
            ),
            (
                429,
                "rate_limited",
                "Too many attempts. Please wait and try again.",
            ),
        ];
        for (status, code, expected) in cases {
            let err = ApiError::Http {
                status,
                code: code.to_string(),
                message: format!("server echoed {secret}"),
            };
            let mapped = map_auth_error(&err);
            assert_eq!(mapped, expected);
            assert!(!mapped.contains(secret));
        }

        let unknown = ApiError::Http {
            status: 502,
            code: "mystery".to_string(),
            message: format!("internal {secret}"),
        };
        let mapped_unknown = map_auth_error(&unknown);
        assert_eq!(mapped_unknown, "Authentication failed (HTTP 502).");
        assert!(!mapped_unknown.contains(secret));

        let dm_403 = ApiError::Http {
            status: 403,
            code: "account_required".to_string(),
            message: "peer=secret-peer body=hello".to_string(),
        };
        assert_eq!(
            map_direct_message_send_error(&dm_403),
            (DIRECT_MESSAGES_REQUIRE_ACCOUNT, true)
        );
        let dm_500 = ApiError::Http {
            status: 500,
            code: "internal_error".to_string(),
            message: "peer=secret-peer".to_string(),
        };
        assert_eq!(
            map_direct_message_send_error(&dm_500),
            (DIRECT_MESSAGE_FAILURE_GENERIC, false)
        );
    }

    #[test]
    fn guest_dm_banner_gating_respects_account_lock_and_capability() {
        assert!(!should_show_guest_dm_banner(
            true,
            true,
            false,
            false,
            Some(true),
            false
        ));
        assert!(!should_show_guest_dm_banner(
            true, true, false, false, None, false
        ));
        assert!(should_show_guest_dm_banner(
            true,
            true,
            false,
            false,
            Some(false),
            false
        ));
        assert!(should_show_guest_dm_banner(
            true,
            true,
            false,
            false,
            Some(true),
            true
        ));
        assert!(!should_show_guest_dm_banner(
            true,
            true,
            true,
            false,
            Some(false),
            true
        ));
        assert!(!should_show_guest_dm_banner(
            true,
            true,
            false,
            true,
            Some(false),
            true
        ));
        assert!(!should_show_guest_dm_banner(
            true,
            false,
            false,
            false,
            Some(false),
            true
        ));
    }

    #[test]
    fn sidebar_footer_visibility_always_shows_leave_when_connected() {
        assert_eq!(
            sidebar_footer_visibility(false, false, false),
            SidebarFooterVisibility {
                show_leave_server: false,
                show_sign_in: false,
            }
        );
        // Guest sees both Sign In and Leave Server.
        assert_eq!(
            sidebar_footer_visibility(true, false, false),
            SidebarFooterVisibility {
                show_leave_server: true,
                show_sign_in: true,
            }
        );
        // Signed-in account sees Leave Server without Sign In.
        assert_eq!(
            sidebar_footer_visibility(true, true, false),
            SidebarFooterVisibility {
                show_leave_server: true,
                show_sign_in: false,
            }
        );
        // Locked credential store keeps Leave Server accessible without Sign In.
        assert_eq!(
            sidebar_footer_visibility(true, false, true),
            SidebarFooterVisibility {
                show_leave_server: true,
                show_sign_in: false,
            }
        );
    }

    #[test]
    fn access_token_refresh_window_and_rejection_policy() {
        let now = parse_rfc3339_millis("2026-12-29T12:00:00Z").unwrap();
        // Missing / empty / unparseable tokens require refresh.
        assert!(access_token_needs_refresh(
            None,
            Some("2026-12-29T13:00:00Z"),
            now
        ));
        assert!(access_token_needs_refresh(
            Some("  "),
            Some("2026-12-29T13:00:00Z"),
            now
        ));
        assert!(access_token_needs_refresh(
            Some("tok"),
            Some("not-a-timestamp"),
            now
        ));
        // Exactly 60s remaining and < 60s trigger proactive refresh.
        assert!(access_token_needs_refresh(
            Some("tok"),
            Some("2026-12-29T12:01:00Z"),
            now
        ));
        assert!(access_token_needs_refresh(
            Some("tok"),
            Some("2026-12-29T11:59:59Z"),
            now
        ));
        // 61s remaining stays fresh.
        assert!(!access_token_needs_refresh(
            Some("tok"),
            Some("2026-12-29T12:01:01Z"),
            now
        ));

        assert!(is_refresh_auth_rejection(&ApiError::Http {
            status: 401,
            code: "unauthorized".to_string(),
            message: String::new(),
        }));
        assert!(is_refresh_auth_rejection(&ApiError::Http {
            status: 403,
            code: "session_revoked".to_string(),
            message: String::new(),
        }));
        assert!(!is_refresh_auth_rejection(&ApiError::Http {
            status: 503,
            code: "unavailable".to_string(),
            message: String::new(),
        }));
        assert!(!is_refresh_auth_rejection(&ApiError::Transport(
            "timeout".to_string()
        )));
    }

    #[test]
    fn peer_label_and_password_prompt_policies() {
        assert_eq!(resolve_peer_display_label(None, "usr_123"), "Member");
        assert_eq!(
            resolve_peer_display_label(Some("usr_123"), "usr_123"),
            "Member"
        );
        assert_eq!(
            resolve_peer_display_label(Some("Alice"), "usr_123"),
            "Alice"
        );
        assert_eq!(resolve_peer_display_label(None, "guest-bob"), "guest-bob");
        assert_eq!(resolve_peer_handle("usr_123"), None);
        assert_eq!(resolve_peer_handle("guest-bob"), Some("guest-bob"));

        assert_eq!(
            BookmarkAuthMode::parse("account"),
            BookmarkAuthMode::Account
        );
        assert_eq!(BookmarkAuthMode::parse("guest"), BookmarkAuthMode::Guest);
        assert_eq!(BookmarkAuthMode::parse(""), BookmarkAuthMode::Guest);

        let alice_summary = ResolvedIdentitySummary {
            canonical_server_url: "https://voice.example.com".to_string(),
            user_id: "usr_alice".to_string(),
            display_name: "Alice".to_string(),
            username: Some("alice".to_string()),
            provider: mumbo_core::AuthIdentityProvider::Local,
            auth_method: "local_login".to_string(),
            roles: Vec::new(),
            is_guest: false,
            has_stored_credentials: true,
            is_credential_store_locked: false,
        };
        assert!(!bookmark_needs_password_prompt(
            BookmarkAuthMode::Account,
            Some("alice"),
            Some(&alice_summary),
            false,
            false,
        ));
        // Wrong user session must NOT satisfy bob's bookmark — fail closed & prompt!
        assert!(bookmark_needs_password_prompt(
            BookmarkAuthMode::Account,
            Some("bob"),
            Some(&alice_summary),
            false,
            false,
        ));
        // Bound remembered password skips prompt.
        assert!(!bookmark_needs_password_prompt(
            BookmarkAuthMode::Account,
            Some("bob"),
            None,
            true,
            false,
        ));
        // Locked store must not prompt over locked credentials.
        assert!(!bookmark_needs_password_prompt(
            BookmarkAuthMode::Account,
            Some("alice"),
            None,
            false,
            true,
        ));
        // Empty expected username fails closed.
        assert!(bookmark_needs_password_prompt(
            BookmarkAuthMode::Account,
            Some(" "),
            Some(&alice_summary),
            true,
            false,
        ));
    }
}
