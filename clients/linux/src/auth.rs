//! Headless Account Sign-In / Registration policy, validation, copy, and
//! privacy-safe error mappers aligned with Apple `AccountAuthSheet.swift` and
//! `docs/ui-reference/account-auth-and-dm-access/README.md`.

use mumbo_core::AuthSessionRequest;

use crate::api::{ApiError, ServerCapabilities};

pub const MIN_USERNAME_LEN: usize = 3;
pub const MAX_USERNAME_LEN: usize = 64;
pub const MIN_PASSWORD_LEN: usize = 8;
pub const MAX_PASSWORD_LEN: usize = 128;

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
}
