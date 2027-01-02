//! Authenticated HTTP client for `mumbo-server`'s `/api/v1/internal/mixer/*`
//! control plane (ADR-0009 / `protocol/openapi.yaml`).
//!
//! Every request attaches `Authorization: Bearer <MUMBO_MIXER_SHARED_SECRET>`.
//! Neither the shared secret nor minted LiveKit join JWTs are ever logged or
//! embedded in error messages.

use std::fmt;
use std::time::Duration;

use reqwest::header::{AUTHORIZATION, CONTENT_TYPE};
use reqwest::StatusCode;

use crate::control::{
    ApiErrorEnvelope, MixerAckRequest, MixerAckResponse, MixerAssignmentsResponse,
    MixerHeartbeatRequest, MixerHeartbeatResponse, MixerRoomTokenRequest, MixerRoomTokenResponse,
    SecretString,
};

const REQUEST_TIMEOUT_SECS: u64 = 15;
const LONG_POLL_TIMEOUT_PAD_SECS: u64 = 15;

/// Error returned by [`ControlClient`]. Guaranteed never to include the shared
/// secret, `Authorization` header, or raw join JWT.
#[derive(Debug, Clone)]
pub enum ControlError {
    Http {
        status: u16,
        code: Option<String>,
        message: String,
    },
    Transport(String),
}

impl ControlError {
    /// Reports whether `mumbo-server` rejected the room as E2EE (`409 e2ee_room_forbidden`).
    pub fn is_e2ee_forbidden(&self) -> bool {
        matches!(
            self,
            Self::Http {
                status: 409,
                code: Some(code),
                ..
            } if code == "e2ee_room_forbidden"
        )
    }

    /// Reports whether the server indicated this worker has no active heartbeat
    /// (`409 worker_not_registered`).
    pub fn is_worker_not_registered(&self) -> bool {
        matches!(
            self,
            Self::Http {
                status: 409,
                code: Some(code),
                ..
            } if code == "worker_not_registered"
        )
    }

    /// Reports whether `room-token` returned a non-retryable rejection for this
    /// room assignment (`409` other than `worker_not_registered`, `400 invalid_room`,
    /// or `404 channel_not_found`).
    pub fn is_non_retryable_room_error(&self) -> bool {
        match self {
            Self::Http {
                status: 409, code, ..
            } => code.as_deref() != Some("worker_not_registered"),
            Self::Http {
                status: 400 | 404, ..
            } => true,
            _ => false,
        }
    }

    /// Reports whether an `ack` error is permanent (do not retry).
    pub fn is_non_retryable_ack_error(&self) -> bool {
        match self {
            Self::Http {
                status: 400 | 404, ..
            } => true,
            Self::Http {
                status: 409, code, ..
            } => code.as_deref() != Some("worker_not_registered"),
            _ => false,
        }
    }
}

impl fmt::Display for ControlError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            Self::Http {
                status,
                code,
                message,
            } => match code {
                Some(c) => write!(f, "control API HTTP {status} ({c}): {message}"),
                None => write!(f, "control API HTTP {status}: {message}"),
            },
            Self::Transport(msg) => write!(f, "control API transport error: {msg}"),
        }
    }
}

impl std::error::Error for ControlError {}

/// HTTP client for `/api/v1/internal/mixer/*`.
#[derive(Clone)]
pub struct ControlClient {
    http: reqwest::Client,
    base_url: String,
    shared_secret: SecretString,
}

impl fmt::Debug for ControlClient {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.debug_struct("ControlClient")
            .field("base_url", &self.base_url)
            .field("shared_secret", &self.shared_secret)
            .finish()
    }
}

impl ControlClient {
    /// Builds a new internal mixer control client.
    pub fn new(base_url: impl Into<String>, shared_secret: SecretString) -> Result<Self, String> {
        let base_url = base_url.into().trim().trim_end_matches('/').to_string();
        if base_url.is_empty() {
            return Err("MUMBO_MIXER_SERVER_URL must not be empty".to_string());
        }
        if shared_secret.is_empty() {
            return Err("MUMBO_MIXER_SHARED_SECRET must not be empty".to_string());
        }
        let http = reqwest::Client::builder()
            .timeout(Duration::from_secs(REQUEST_TIMEOUT_SECS))
            .build()
            .map_err(|err| format!("failed to build HTTP client: {err}"))?;
        Ok(Self {
            http,
            base_url,
            shared_secret,
        })
    }

    fn bearer_header(&self) -> String {
        format!("Bearer {}", self.shared_secret.expose())
    }

    /// `POST /api/v1/internal/mixer/heartbeat`
    pub async fn heartbeat(
        &self,
        req: &MixerHeartbeatRequest,
    ) -> Result<MixerHeartbeatResponse, ControlError> {
        let url = format!("{}/api/v1/internal/mixer/heartbeat", self.base_url);
        let resp = self
            .http
            .post(url)
            .header(AUTHORIZATION, self.bearer_header())
            .header(CONTENT_TYPE, "application/json")
            .json(req)
            .send()
            .await
            .map_err(sanitize_transport_error)?;
        parse_json_response(resp).await
    }

    /// `GET /api/v1/internal/mixer/assignments`
    pub async fn assignments(
        &self,
        worker_id: &str,
        node_id: Option<&str>,
        wait_ms: u32,
        since: Option<u64>,
    ) -> Result<MixerAssignmentsResponse, ControlError> {
        let clamped_wait = wait_ms.min(25_000);
        let url = format!("{}/api/v1/internal/mixer/assignments", self.base_url);
        let mut query: Vec<(&str, String)> = vec![
            ("worker_id", worker_id.to_string()),
            ("wait_ms", clamped_wait.to_string()),
        ];
        if let Some(node) = node_id {
            if !node.trim().is_empty() {
                query.push(("node_id", node.trim().to_string()));
            }
        }
        if let Some(gen_val) = since {
            query.push(("since", gen_val.to_string()));
        }
        let timeout = Duration::from_millis(u64::from(clamped_wait))
            + Duration::from_secs(LONG_POLL_TIMEOUT_PAD_SECS);
        let resp = self
            .http
            .get(url)
            .header(AUTHORIZATION, self.bearer_header())
            .query(&query)
            .timeout(timeout)
            .send()
            .await
            .map_err(sanitize_transport_error)?;
        parse_json_response(resp).await
    }

    /// `POST /api/v1/internal/mixer/room-token`
    pub async fn room_token(
        &self,
        req: &MixerRoomTokenRequest,
    ) -> Result<MixerRoomTokenResponse, ControlError> {
        let url = format!("{}/api/v1/internal/mixer/room-token", self.base_url);
        let resp = self
            .http
            .post(url)
            .header(AUTHORIZATION, self.bearer_header())
            .header(CONTENT_TYPE, "application/json")
            .json(req)
            .send()
            .await
            .map_err(sanitize_transport_error)?;
        parse_json_response(resp).await
    }

    /// `POST /api/v1/internal/mixer/ack`
    pub async fn ack(&self, req: &MixerAckRequest) -> Result<MixerAckResponse, ControlError> {
        let url = format!("{}/api/v1/internal/mixer/ack", self.base_url);
        let resp = self
            .http
            .post(url)
            .header(AUTHORIZATION, self.bearer_header())
            .header(CONTENT_TYPE, "application/json")
            .json(req)
            .send()
            .await
            .map_err(sanitize_transport_error)?;
        parse_json_response(resp).await
    }
}

fn sanitize_transport_error(err: reqwest::Error) -> ControlError {
    // Strip URL details in case an operator configured credentials in a proxy
    // or URL; keep only the high-level transport reason.
    let reason = if err.is_timeout() {
        "request timed out".to_string()
    } else if err.is_connect() {
        "connection failed".to_string()
    } else if err.is_decode() {
        "failed to decode response".to_string()
    } else {
        err.without_url().to_string()
    };
    ControlError::Transport(reason)
}

async fn parse_json_response<T: serde::de::DeserializeOwned>(
    resp: reqwest::Response,
) -> Result<T, ControlError> {
    let status = resp.status();
    if status == StatusCode::OK {
        resp.json::<T>().await.map_err(sanitize_transport_error)
    } else {
        let body = resp.bytes().await.unwrap_or_default();
        let (code, message) = match serde_json::from_slice::<ApiErrorEnvelope>(&body) {
            Ok(env) => (Some(env.error.code), env.error.message),
            Err(_) => (
                None,
                status
                    .canonical_reason()
                    .unwrap_or("request failed")
                    .to_string(),
            ),
        };
        Err(ControlError::Http {
            status: status.as_u16(),
            code,
            message,
        })
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn control_client_debug_redacts_secret() {
        let raw = "very-secret-shared-key-12345";
        let client = ControlClient::new("http://127.0.0.1:8080", SecretString::new(raw)).unwrap();
        let dbg = format!("{client:?}");
        assert!(
            !dbg.contains(raw),
            "ControlClient Debug leaked secret: {dbg}"
        );
        assert!(dbg.contains("[REDACTED]"));
    }

    #[test]
    fn control_error_classifies_e2ee_ownership_and_transient_codes() {
        let mk = |status: u16, code: &str| ControlError::Http {
            status,
            code: Some(code.to_string()),
            message: "msg".to_string(),
        };

        let e2ee = mk(409, "e2ee_room_forbidden");
        assert!(e2ee.is_e2ee_forbidden());
        assert!(e2ee.is_non_retryable_room_error());
        assert!(!e2ee.is_worker_not_registered());

        for code in ["room_not_owned", "node_not_served", "node_disabled"] {
            let err = mk(409, code);
            assert!(!err.is_e2ee_forbidden());
            assert!(err.is_non_retryable_room_error());
            assert!(err.is_non_retryable_ack_error());
            assert!(!err.is_worker_not_registered());
        }

        let unreg = mk(409, "worker_not_registered");
        assert!(unreg.is_worker_not_registered());
        assert!(!unreg.is_non_retryable_room_error());
        assert!(!unreg.is_non_retryable_ack_error());

        let invalid_rev = mk(400, "invalid_revision");
        assert!(invalid_rev.is_non_retryable_ack_error());

        let not_found = mk(404, "channel_not_found");
        assert!(not_found.is_non_retryable_room_error());
        assert!(not_found.is_non_retryable_ack_error());

        let disabled = mk(503, "mixer_disabled");
        assert!(!disabled.is_non_retryable_room_error());
        assert!(!disabled.is_non_retryable_ack_error());

        let transport = ControlError::Transport("connection failed".to_string());
        assert!(!transport.is_non_retryable_room_error());
        assert!(!transport.is_non_retryable_ack_error());
    }
}
