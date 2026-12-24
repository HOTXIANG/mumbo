//! Platform-abstracted secure credential storage and non-downgrade
//! session-scoped resolved-identity cache matching Apple `MumboCore`.

use std::collections::HashMap;
use std::fmt;
use std::sync::Mutex;

use serde::{Deserialize, Serialize};

use crate::{normalize_server_url, AuthIdentityProvider, AuthUser, DeepLinkError};

/// Secret categories stored in platform secure storage, scoped per canonical server URL.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum CredentialKind {
    SessionRecord,
    RefreshToken,
    AccessToken,
    ServerPassphrase,
}

impl CredentialKind {
    pub const ALL: &'static [CredentialKind] = &[
        CredentialKind::SessionRecord,
        CredentialKind::RefreshToken,
        CredentialKind::AccessToken,
        CredentialKind::ServerPassphrase,
    ];

    pub fn as_str(self) -> &'static str {
        match self {
            Self::SessionRecord => "session_record",
            Self::RefreshToken => "refresh_token",
            Self::AccessToken => "access_token",
            Self::ServerPassphrase => "server_passphrase",
        }
    }

    pub fn parse(raw: &str) -> Option<Self> {
        match raw.trim().to_ascii_lowercase().as_str() {
            "session_record" => Some(Self::SessionRecord),
            "refresh_token" => Some(Self::RefreshToken),
            "access_token" => Some(Self::AccessToken),
            "server_passphrase" => Some(Self::ServerPassphrase),
            _ => None,
        }
    }
}

/// Canonical, collision-free secure storage key scoped by `scheme://host[:port][/path]`
/// (never by host alone) and credential kind.
#[derive(Debug, Clone, PartialEq, Eq, Hash)]
pub struct CredentialKey {
    pub canonical_server_url: String,
    pub kind: CredentialKind,
}

impl CredentialKey {
    /// Validates and canonicalizes `raw_server_url` using [`normalize_server_url`].
    pub fn new(raw_server_url: &str, kind: CredentialKind) -> Result<Self, CredentialStoreError> {
        let canonical =
            normalize_server_url(raw_server_url).map_err(CredentialStoreError::InvalidServerUrl)?;
        Ok(Self {
            canonical_server_url: canonical,
            kind,
        })
    }

    /// Deterministic account identifier using `#` as separator (URL fragments are stripped
    /// by [`normalize_server_url`], guaranteeing injectivity).
    pub fn account_string(&self) -> String {
        format!("{}#{}", self.canonical_server_url, self.kind.as_str())
    }
}

/// Redacted errors returned by [`SecureCredentialStore`] implementations.
/// Descriptions never echo secrets or raw server URLs.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum CredentialStoreError {
    /// Transient OS lock (aligned with Apple Keychain `errSecInteractionNotAllowed`).
    InteractionNotAllowed,
    InvalidServerUrl(DeepLinkError),
    SerializationFailed,
    NotSupported,
    StorageFailed {
        code: i32,
    },
}

impl CredentialStoreError {
    pub fn is_transient_lock(&self) -> bool {
        matches!(self, Self::InteractionNotAllowed)
    }

    pub fn code(&self) -> &'static str {
        match self {
            Self::InteractionNotAllowed => "interaction_not_allowed",
            Self::InvalidServerUrl(_) => "invalid_server_url",
            Self::SerializationFailed => "serialization_failed",
            Self::NotSupported => "not_supported",
            Self::StorageFailed { .. } => "storage_failed",
        }
    }
}

impl fmt::Display for CredentialStoreError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            Self::InteractionNotAllowed => {
                f.write_str("Secure credential storage is temporarily locked")
            }
            Self::InvalidServerUrl(err) => {
                write!(f, "Invalid server URL for credential storage: {err}")
            }
            Self::SerializationFailed => f.write_str("Failed to serialize credential payload"),
            Self::NotSupported => {
                f.write_str("Secure credential storage is not supported on this platform")
            }
            Self::StorageFailed { code } => {
                write!(
                    f,
                    "Secure credential storage operation failed (code {code})"
                )
            }
        }
    }
}

impl std::error::Error for CredentialStoreError {}

/// Sensitive auth session persisted strictly inside platform secure storage.
/// Custom [`fmt::Debug`] redacts `refresh_token` and `access_token`.
#[derive(Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct StoredAuthSession {
    pub canonical_server_url: String,
    pub user: AuthUser,
    pub refresh_token: String,
    pub refresh_expires_at: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub access_token: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub access_expires_at: Option<String>,
    pub family_id: String,
    pub auth_method: String,
    #[serde(default)]
    pub roles: Vec<String>,
    pub updated_at: String,
}

impl fmt::Debug for StoredAuthSession {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.debug_struct("StoredAuthSession")
            .field("canonical_server_url", &self.canonical_server_url)
            .field("user_id", &self.user.user_id)
            .field("provider", &self.user.provider)
            .field("refresh_token", &"<redacted>")
            .field("access_token", &"<redacted>")
            .field("family_id", &self.family_id)
            .field("auth_method", &self.auth_method)
            .field("roles", &self.roles)
            .finish()
    }
}

impl StoredAuthSession {
    pub fn redacted_summary(
        &self,
        has_stored_credentials: bool,
        is_credential_store_locked: bool,
    ) -> ResolvedIdentitySummary {
        ResolvedIdentitySummary {
            canonical_server_url: self.canonical_server_url.clone(),
            user_id: self.user.user_id.clone(),
            display_name: self.user.display_name.clone(),
            username: self.user.username.clone(),
            provider: self.user.provider,
            auth_method: self.auth_method.clone(),
            roles: self.roles.clone(),
            is_guest: self.user.provider == AuthIdentityProvider::Guest,
            has_stored_credentials,
            is_credential_store_locked,
        }
    }
}

/// Strictly secret-free resolved identity summary safe for UI, logs, and MCP snapshots.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct ResolvedIdentitySummary {
    pub canonical_server_url: String,
    pub user_id: String,
    pub display_name: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub username: Option<String>,
    pub provider: AuthIdentityProvider,
    pub auth_method: String,
    #[serde(default)]
    pub roles: Vec<String>,
    pub is_guest: bool,
    #[serde(default)]
    pub has_stored_credentials: bool,
    #[serde(default)]
    pub is_credential_store_locked: bool,
}

impl ResolvedIdentitySummary {
    pub fn with_locked(&self, locked: bool) -> Self {
        let mut copy = self.clone();
        copy.is_credential_store_locked = locked;
        copy
    }
}

/// Outcome of resolving credentials for reconnect without silently downgrading identity.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum IdentityResolutionOutcome {
    Resolved {
        session: Box<StoredAuthSession>,
        summary: ResolvedIdentitySummary,
    },
    DeferredLocked {
        cached_identity: Option<ResolvedIdentitySummary>,
    },
    PreservedCached {
        summary: ResolvedIdentitySummary,
    },
    None,
    Failed {
        error: CredentialStoreError,
        cached_identity: Option<ResolvedIdentitySummary>,
    },
}

/// Platform-abstracted secure credential storage trait.
/// Desktop clients implement this via OS vaults (Windows Credential Manager, Linux Secret Service).
pub trait SecureCredentialStore: Send + Sync {
    fn save_secret(&self, key: &CredentialKey, value: &[u8]) -> Result<(), CredentialStoreError>;
    fn load_secret(&self, key: &CredentialKey) -> Result<Option<Vec<u8>>, CredentialStoreError>;
    fn delete_secret(&self, key: &CredentialKey) -> Result<(), CredentialStoreError>;

    fn delete_all_for_server(&self, server_url: &str) -> Result<(), CredentialStoreError> {
        for kind in CredentialKind::ALL {
            let key = CredentialKey::new(server_url, *kind)?;
            self.delete_secret(&key)?;
        }
        Ok(())
    }

    fn save_auth_session(&self, session: &StoredAuthSession) -> Result<(), CredentialStoreError> {
        let session_key =
            CredentialKey::new(&session.canonical_server_url, CredentialKind::SessionRecord)?;
        let refresh_key =
            CredentialKey::new(&session.canonical_server_url, CredentialKind::RefreshToken)?;
        let access_key =
            CredentialKey::new(&session.canonical_server_url, CredentialKind::AccessToken)?;

        let mut normalized = session.clone();
        normalized.canonical_server_url = session_key.canonical_server_url.clone();

        let bytes = serde_json::to_vec(&normalized)
            .map_err(|_| CredentialStoreError::SerializationFailed)?;
        self.save_secret(&session_key, &bytes)?;
        self.save_secret(&refresh_key, normalized.refresh_token.as_bytes())?;
        if let Some(access) = normalized.access_token.as_deref() {
            if !access.is_empty() {
                self.save_secret(&access_key, access.as_bytes())?;
                return Ok(());
            }
        }
        self.delete_secret(&access_key)?;
        Ok(())
    }

    fn load_auth_session(
        &self,
        server_url: &str,
    ) -> Result<Option<StoredAuthSession>, CredentialStoreError> {
        let session_key = CredentialKey::new(server_url, CredentialKind::SessionRecord)?;
        let Some(bytes) = self.load_secret(&session_key)? else {
            return Ok(None);
        };
        let session = serde_json::from_slice::<StoredAuthSession>(&bytes)
            .map_err(|_| CredentialStoreError::SerializationFailed)?;
        Ok(Some(session))
    }

    fn delete_auth_session(&self, server_url: &str) -> Result<(), CredentialStoreError> {
        for kind in [
            CredentialKind::SessionRecord,
            CredentialKind::RefreshToken,
            CredentialKind::AccessToken,
        ] {
            let key = CredentialKey::new(server_url, kind)?;
            self.delete_secret(&key)?;
        }
        Ok(())
    }

    fn save_server_passphrase(
        &self,
        server_url: &str,
        passphrase: &str,
    ) -> Result<(), CredentialStoreError> {
        let key = CredentialKey::new(server_url, CredentialKind::ServerPassphrase)?;
        self.save_secret(&key, passphrase.as_bytes())
    }

    fn load_server_passphrase(
        &self,
        server_url: &str,
    ) -> Result<Option<String>, CredentialStoreError> {
        let key = CredentialKey::new(server_url, CredentialKind::ServerPassphrase)?;
        let Some(bytes) = self.load_secret(&key)? else {
            return Ok(None);
        };
        String::from_utf8(bytes)
            .map(Some)
            .map_err(|_| CredentialStoreError::SerializationFailed)
    }
}

/// Thread-safe in-memory credential store with fault injection for offline unit tests.
#[derive(Default)]
pub struct InMemoryCredentialStore {
    inner: Mutex<InMemoryCredentialState>,
}

#[derive(Default)]
struct InMemoryCredentialState {
    entries: HashMap<String, Vec<u8>>,
    simulated_read_error: Option<CredentialStoreError>,
    simulated_write_error: Option<CredentialStoreError>,
    simulated_delete_error: Option<CredentialStoreError>,
}

impl InMemoryCredentialStore {
    pub fn new() -> Self {
        Self::default()
    }

    pub fn set_simulated_read_error(&self, err: Option<CredentialStoreError>) {
        if let Ok(mut guard) = self.inner.lock() {
            guard.simulated_read_error = err;
        }
    }

    pub fn set_simulated_write_error(&self, err: Option<CredentialStoreError>) {
        if let Ok(mut guard) = self.inner.lock() {
            guard.simulated_write_error = err;
        }
    }

    pub fn set_simulated_delete_error(&self, err: Option<CredentialStoreError>) {
        if let Ok(mut guard) = self.inner.lock() {
            guard.simulated_delete_error = err;
        }
    }

    pub fn account_keys(&self) -> Vec<String> {
        let mut keys: Vec<String> = self
            .inner
            .lock()
            .map(|g| g.entries.keys().cloned().collect())
            .unwrap_or_default();
        keys.sort();
        keys
    }
}

impl SecureCredentialStore for InMemoryCredentialStore {
    fn save_secret(&self, key: &CredentialKey, value: &[u8]) -> Result<(), CredentialStoreError> {
        let mut guard = self
            .inner
            .lock()
            .map_err(|_| CredentialStoreError::StorageFailed { code: -1 })?;
        if let Some(err) = guard.simulated_write_error.clone() {
            return Err(err);
        }
        guard.entries.insert(key.account_string(), value.to_vec());
        Ok(())
    }

    fn load_secret(&self, key: &CredentialKey) -> Result<Option<Vec<u8>>, CredentialStoreError> {
        let guard = self
            .inner
            .lock()
            .map_err(|_| CredentialStoreError::StorageFailed { code: -1 })?;
        if let Some(err) = guard.simulated_read_error.clone() {
            return Err(err);
        }
        Ok(guard.entries.get(&key.account_string()).cloned())
    }

    fn delete_secret(&self, key: &CredentialKey) -> Result<(), CredentialStoreError> {
        let mut guard = self
            .inner
            .lock()
            .map_err(|_| CredentialStoreError::StorageFailed { code: -1 })?;
        if let Some(err) = guard.simulated_delete_error.clone() {
            return Err(err);
        }
        guard.entries.remove(&key.account_string());
        Ok(())
    }
}

/// Session-scoped in-memory cache of secret-free resolved identities keyed by canonical server URL.
/// Prevents background reconnects from silently downgrading to anonymous when secure storage is locked.
#[derive(Debug, Default, Clone, PartialEq, Eq)]
pub struct ResolvedIdentityCache {
    entries: HashMap<String, ResolvedIdentitySummary>,
}

impl ResolvedIdentityCache {
    pub fn new() -> Self {
        Self::default()
    }

    /// Stores a secret-free summary keyed by canonical server URL.
    /// Returns `false` and discards the entry if the URL fails canonicalization.
    pub fn store(&mut self, summary: ResolvedIdentitySummary) -> bool {
        let Ok(key) = normalize_server_url(&summary.canonical_server_url) else {
            return false;
        };
        let mut stored = summary;
        stored.canonical_server_url = key.clone();
        self.entries.insert(key, stored);
        true
    }

    pub fn get(&self, server_url: &str) -> Option<&ResolvedIdentitySummary> {
        let key = normalize_server_url(server_url).ok()?;
        self.entries.get(&key)
    }

    pub fn set_locked(&mut self, server_url: &str, locked: bool) -> bool {
        let Ok(key) = normalize_server_url(server_url) else {
            return false;
        };
        let Some(existing) = self.entries.get_mut(&key) else {
            return false;
        };
        existing.is_credential_store_locked = locked;
        true
    }

    pub fn remove(&mut self, server_url: &str) -> bool {
        let Ok(key) = normalize_server_url(server_url) else {
            return false;
        };
        self.entries.remove(&key).is_some()
    }

    pub fn clear(&mut self) {
        self.entries.clear();
    }

    /// Resolves credentials for reconnect without ever downgrading identity on transient lock.
    pub fn resolve_for_reconnect(
        &mut self,
        server_url: &str,
        store: &dyn SecureCredentialStore,
    ) -> IdentityResolutionOutcome {
        let canonical = match normalize_server_url(server_url) {
            Ok(key) => key,
            Err(err) => {
                return IdentityResolutionOutcome::Failed {
                    error: CredentialStoreError::InvalidServerUrl(err),
                    cached_identity: None,
                };
            }
        };

        let cached = self.entries.get(&canonical).cloned();
        match store.load_auth_session(&canonical) {
            Ok(Some(session)) => {
                let summary = session.redacted_summary(true, false);
                self.entries.insert(canonical, summary.clone());
                IdentityResolutionOutcome::Resolved {
                    session: Box::new(session),
                    summary,
                }
            }
            Ok(None) => {
                if let Some(prev) = cached {
                    if prev.has_stored_credentials || !prev.is_guest {
                        return IdentityResolutionOutcome::PreservedCached { summary: prev };
                    }
                }
                IdentityResolutionOutcome::None
            }
            Err(CredentialStoreError::InteractionNotAllowed) => {
                let locked = cached.map(|c| c.with_locked(true));
                if let Some(ref updated) = locked {
                    self.entries.insert(canonical, updated.clone());
                }
                IdentityResolutionOutcome::DeferredLocked {
                    cached_identity: locked,
                }
            }
            Err(error) => IdentityResolutionOutcome::Failed {
                error,
                cached_identity: cached,
            },
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn sample_session(
        url: &str,
        user_id: &str,
        provider: AuthIdentityProvider,
    ) -> StoredAuthSession {
        StoredAuthSession {
            canonical_server_url: url.to_string(),
            user: AuthUser {
                user_id: user_id.to_string(),
                display_name: "Alice".to_string(),
                username: Some("alice".to_string()),
                provider,
                external_identities: Vec::new(),
                created_at: "2026-12-25T00:00:00Z".to_string(),
                updated_at: "2026-12-25T00:00:00Z".to_string(),
                last_seen_at: "2026-12-25T00:00:00Z".to_string(),
            },
            refresh_token: "mbr_secret_refresh_token_123".to_string(),
            refresh_expires_at: "2027-01-24T00:00:00Z".to_string(),
            access_token: Some("mbs_secret_access_token_456".to_string()),
            access_expires_at: Some("2026-12-25T00:15:00Z".to_string()),
            family_id: "fam_0123".to_string(),
            auth_method: "local_login".to_string(),
            roles: vec!["member".to_string()],
            updated_at: "2026-12-25T00:00:00Z".to_string(),
        }
    }

    #[test]
    fn credential_keys_scope_by_canonical_url_not_host() {
        let k1 = CredentialKey::new(
            "HTTPS://Voice.Example.COM:443/team/",
            CredentialKind::RefreshToken,
        )
        .unwrap();
        let k2 = CredentialKey::new(
            "https://voice.example.com/team",
            CredentialKind::RefreshToken,
        )
        .unwrap();
        let k3 = CredentialKey::new(
            "https://voice.example.com:8443/team",
            CredentialKind::RefreshToken,
        )
        .unwrap();
        let k4 = CredentialKey::new(
            "https://voice.example.com/other",
            CredentialKind::RefreshToken,
        )
        .unwrap();

        assert_eq!(k1.account_string(), k2.account_string());
        assert_ne!(k1.account_string(), k3.account_string());
        assert_ne!(k1.account_string(), k4.account_string());
        assert_eq!(
            k1.account_string(),
            "https://voice.example.com/team#refresh_token"
        );
    }

    #[test]
    fn debug_and_summary_redact_tokens() {
        let session = sample_session(
            "https://voice.example.com",
            "usr_alice",
            AuthIdentityProvider::Local,
        );
        let debug = format!("{session:?}");
        assert!(!debug.contains("mbr_secret_refresh_token_123"));
        assert!(!debug.contains("mbs_secret_access_token_456"));
        assert!(debug.contains("<redacted>"));

        let summary_json = serde_json::to_string(&session.redacted_summary(true, false)).unwrap();
        assert!(!summary_json.contains("mbr_secret_refresh_token_123"));
        assert!(!summary_json.contains("mbs_secret_access_token_456"));
        assert!(summary_json.contains("usr_alice"));
        assert!(summary_json.contains("member"));
    }

    #[test]
    fn transient_lock_preserves_cached_identity_without_downgrading() {
        let store = InMemoryCredentialStore::new();
        let mut cache = ResolvedIdentityCache::new();
        let session = sample_session(
            "https://voice.example.com:8443/alpha",
            "usr_alpha",
            AuthIdentityProvider::Local,
        );
        store.save_auth_session(&session).unwrap();

        let initial = cache.resolve_for_reconnect("https://voice.example.com:8443/alpha/", &store);
        assert!(matches!(
            initial,
            IdentityResolutionOutcome::Resolved { .. }
        ));

        store.set_simulated_read_error(Some(CredentialStoreError::InteractionNotAllowed));
        let locked = cache.resolve_for_reconnect("https://voice.example.com:8443/alpha", &store);
        match locked {
            IdentityResolutionOutcome::DeferredLocked {
                cached_identity: Some(summary),
            } => {
                assert_eq!(summary.user_id, "usr_alpha");
                assert!(!summary.is_guest);
                assert!(summary.is_credential_store_locked);
            }
            other => panic!("expected DeferredLocked with cached identity, got {other:?}"),
        }

        // Clearing lock resumes resolution with the same identity.
        store.set_simulated_read_error(None);
        let unlocked = cache.resolve_for_reconnect("https://voice.example.com:8443/alpha", &store);
        match unlocked {
            IdentityResolutionOutcome::Resolved { summary, .. } => {
                assert_eq!(summary.user_id, "usr_alpha");
                assert!(!summary.is_credential_store_locked);
            }
            other => panic!("expected Resolved after unlock, got {other:?}"),
        }

        // Deleting all secrets wipes every entry for that canonical URL only.
        let other = sample_session(
            "https://voice.example.com:8443/beta",
            "usr_beta",
            AuthIdentityProvider::Invite,
        );
        store.save_auth_session(&other).unwrap();
        store
            .delete_all_for_server("https://voice.example.com:8443/alpha")
            .unwrap();
        assert!(store
            .load_auth_session("https://voice.example.com:8443/alpha")
            .unwrap()
            .is_none());
        assert!(store
            .load_auth_session("https://voice.example.com:8443/beta")
            .unwrap()
            .is_some());
    }
}
