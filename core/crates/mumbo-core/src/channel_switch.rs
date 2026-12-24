//! Validation, replay protection, and strict JWT redaction for server-originated
//! `mumbo.channel.switch` LiveKit PerformRpc payloads.
//!
//! Aligned with `server/internal/livekit/rpc.go` and
//! `clients/apple/Sources/MumboCore/ChannelSwitch.swift`.

use std::collections::{HashSet, VecDeque};
use std::fmt;

use serde::{Deserialize, Serialize};

/// LiveKit `PerformRpc` method name for OSS-safe fast channel switching.
pub const CHANNEL_SWITCH_RPC_METHOD: &str = "mumbo.channel.switch";
/// Maximum allowed token TTL in milliseconds (`60s`).
pub const MAX_CHANNEL_SWITCH_TTL_MS: i64 = 60_000;
/// Default allowed clock skew tolerance in milliseconds (`5s`).
pub const DEFAULT_MAX_CLOCK_SKEW_MS: i64 = 5_000;
/// Default size of the bounded replay-protection cache.
pub const DEFAULT_MAX_REMEMBERED_REQUESTS: usize = 128;

/// JSON payload carried by `PerformRpc("mumbo.channel.switch")`.
///
/// Both [`fmt::Debug`] and [`fmt::Display`] strictly redact `token` as
/// `<redacted>` so raw JWTs can never leak into logs, panic messages, or errors.
#[derive(Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct ChannelSwitchPayload {
    pub request_id: String,
    pub source_room: String,
    pub target_channel_id: String,
    pub target_room_name: String,
    pub url: String,
    pub token: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub reason: Option<String>,
    pub issued_at: String,
    pub expires_at: String,
}

impl fmt::Debug for ChannelSwitchPayload {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.debug_struct("ChannelSwitchPayload")
            .field("request_id", &self.request_id)
            .field("source_room", &self.source_room)
            .field("target_channel_id", &self.target_channel_id)
            .field("target_room_name", &self.target_room_name)
            .field("url", &self.url)
            .field("token", &"<redacted>")
            .field("reason", &self.reason)
            .field("issued_at", &self.issued_at)
            .field("expires_at", &self.expires_at)
            .finish()
    }
}

impl fmt::Display for ChannelSwitchPayload {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        write!(
            f,
            "ChannelSwitchPayload{{request_id={:?} source_room={:?} target_channel_id={:?} target_room_name={:?} url={:?} token=<redacted> expires_at={:?}}}",
            self.request_id,
            self.source_room,
            self.target_channel_id,
            self.target_room_name,
            self.url,
            self.expires_at,
        )
    }
}

/// JSON acknowledgement returned by clients handling `mumbo.channel.switch`.
/// Never contains the raw JWT token.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct ChannelSwitchAck {
    pub accepted: bool,
    pub request_id: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub target_channel_id: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub target_room_name: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub error_code: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub message: Option<String>,
}

impl ChannelSwitchAck {
    /// Builds an accepted acknowledgement for `payload`.
    pub fn accepted(payload: &ChannelSwitchPayload) -> Self {
        Self {
            accepted: true,
            request_id: payload.request_id.clone(),
            target_channel_id: Some(payload.target_channel_id.clone()),
            target_room_name: Some(payload.target_room_name.clone()),
            error_code: None,
            message: None,
        }
    }

    /// Builds a rejected acknowledgement for `request_id` with a redacted error.
    pub fn rejected(request_id: impl Into<String>, error: &ChannelSwitchError) -> Self {
        Self {
            accepted: false,
            request_id: request_id.into(),
            target_channel_id: None,
            target_room_name: None,
            error_code: Some(error.code().to_string()),
            message: Some(error.to_string()),
        }
    }
}

/// Redacted validation error returned when rejecting an invalid, expired,
/// replayed, or untrusted `mumbo.channel.switch` RPC payload.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum ChannelSwitchError {
    InvalidPayload,
    UntrustedCaller,
    MissingRequiredField(&'static str),
    SourceRoomMismatch,
    InvalidUrl,
    UntrustedOrigin,
    InvalidTimestamp,
    Expired,
    TtlTooLong,
    DuplicateRequest,
}

impl ChannelSwitchError {
    /// Stable machine-readable error code aligned with `ChannelSwitchValidationError.code`.
    pub fn code(&self) -> &'static str {
        match self {
            Self::InvalidPayload => "invalid_payload",
            Self::UntrustedCaller => "untrusted_caller",
            Self::MissingRequiredField(_) => "missing_field",
            Self::SourceRoomMismatch => "source_room_mismatch",
            Self::InvalidUrl => "invalid_url",
            Self::UntrustedOrigin => "untrusted_origin",
            Self::InvalidTimestamp => "invalid_timestamp",
            Self::Expired => "expired",
            Self::TtlTooLong => "ttl_too_long",
            Self::DuplicateRequest => "duplicate_request",
        }
    }
}

impl fmt::Display for ChannelSwitchError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            Self::InvalidPayload => write!(f, "Channel switch RPC payload is invalid JSON"),
            Self::UntrustedCaller => {
                write!(
                    f,
                    "Channel switch RPC caller is not a trusted server origin"
                )
            }
            Self::MissingRequiredField(field) => {
                write!(f, "Channel switch RPC missing required field: {field}")
            }
            Self::SourceRoomMismatch => {
                write!(
                    f,
                    "Channel switch RPC source room does not match the active room"
                )
            }
            Self::InvalidUrl => {
                write!(
                    f,
                    "Channel switch RPC contains an invalid LiveKit WebSocket URL"
                )
            }
            Self::UntrustedOrigin => {
                write!(
                    f,
                    "Channel switch RPC target server origin does not match active session"
                )
            }
            Self::InvalidTimestamp => {
                write!(
                    f,
                    "Channel switch RPC contains invalid issued_at or expires_at timestamps"
                )
            }
            Self::Expired => write!(f, "Channel switch RPC command has expired"),
            Self::TtlTooLong => {
                write!(f, "Channel switch RPC token TTL exceeds the 60s maximum")
            }
            Self::DuplicateRequest => {
                write!(
                    f,
                    "Channel switch RPC request_id has already been processed"
                )
            }
        }
    }
}

impl std::error::Error for ChannelSwitchError {}

/// Validates incoming `mumbo.channel.switch` payloads against required fields,
/// short TTL `(0, 60s]`, expiry, WebSocket origin matching, optional LiveKit
/// server-originated caller identity checks, and bounded `request_id` replay protection.
#[derive(Debug, Clone)]
pub struct ChannelSwitchValidator {
    max_token_ttl_ms: i64,
    max_clock_skew_ms: i64,
    max_remembered_requests: usize,
    remembered_order: VecDeque<String>,
    remembered_set: HashSet<String>,
}

impl Default for ChannelSwitchValidator {
    fn default() -> Self {
        Self::new(
            MAX_CHANNEL_SWITCH_TTL_MS,
            DEFAULT_MAX_CLOCK_SKEW_MS,
            DEFAULT_MAX_REMEMBERED_REQUESTS,
        )
    }
}

impl ChannelSwitchValidator {
    /// Creates a validator with TTL capped to `(0, 60_000ms]`, non-negative clock
    /// skew, and replay cache capacity of at least `1`.
    pub fn new(
        max_token_ttl_ms: i64,
        max_clock_skew_ms: i64,
        max_remembered_requests: usize,
    ) -> Self {
        Self {
            max_token_ttl_ms: max_token_ttl_ms.clamp(1, MAX_CHANNEL_SWITCH_TTL_MS),
            max_clock_skew_ms: max_clock_skew_ms.max(0),
            max_remembered_requests: max_remembered_requests.max(1),
            remembered_order: VecDeque::new(),
            remembered_set: HashSet::new(),
        }
    }

    /// Clears all remembered `request_id` entries.
    pub fn reset(&mut self) {
        self.remembered_order.clear();
        self.remembered_set.clear();
    }

    /// Seeds the replay cache with previously processed request IDs.
    pub fn remember_request_id(&mut self, request_id: impl Into<String>) {
        let id = request_id.into();
        if id.trim().is_empty() || self.remembered_set.contains(&id) {
            return;
        }
        self.remembered_set.insert(id.clone());
        self.remembered_order.push_back(id);
        while self.remembered_order.len() > self.max_remembered_requests {
            if let Some(evicted) = self.remembered_order.pop_front() {
                self.remembered_set.remove(&evicted);
            }
        }
    }

    /// Validates a `mumbo.channel.switch` JSON payload against room, origin,
    /// TTL `(0, 60s]`, expiry, and replay protection rules.
    pub fn validate(
        &mut self,
        payload_json: &str,
        active_room_name: Option<&str>,
        active_server_url: Option<&str>,
        now_unix_ms: i64,
    ) -> Result<ChannelSwitchPayload, ChannelSwitchError> {
        let payload: ChannelSwitchPayload =
            serde_json::from_str(payload_json).map_err(|_| ChannelSwitchError::InvalidPayload)?;

        require_non_empty(&payload.request_id, "request_id")?;
        require_non_empty(&payload.source_room, "source_room")?;
        require_non_empty(&payload.target_channel_id, "target_channel_id")?;
        require_non_empty(&payload.target_room_name, "target_room_name")?;
        require_non_empty(&payload.url, "url")?;
        require_non_empty(&payload.token, "token")?;
        require_non_empty(&payload.issued_at, "issued_at")?;
        require_non_empty(&payload.expires_at, "expires_at")?;

        if let Some(expected_room) = active_room_name {
            if payload.source_room != expected_room {
                return Err(ChannelSwitchError::SourceRoomMismatch);
            }
        }

        let target_origin =
            normalized_ws_origin(&payload.url).ok_or(ChannelSwitchError::InvalidUrl)?;
        if let Some(server_url) = active_server_url {
            if !server_url.trim().is_empty() {
                if let Some(active_origin) = normalized_ws_origin(server_url) {
                    if target_origin != active_origin {
                        return Err(ChannelSwitchError::UntrustedOrigin);
                    }
                }
            }
        }

        let issued_at_ms =
            parse_rfc3339_millis(&payload.issued_at).ok_or(ChannelSwitchError::InvalidTimestamp)?;
        let expires_at_ms = parse_rfc3339_millis(&payload.expires_at)
            .ok_or(ChannelSwitchError::InvalidTimestamp)?;

        let declared_ttl_ms = expires_at_ms
            .checked_sub(issued_at_ms)
            .ok_or(ChannelSwitchError::InvalidTimestamp)?;
        if declared_ttl_ms <= 0 {
            return Err(ChannelSwitchError::InvalidTimestamp);
        }
        if declared_ttl_ms > self.max_token_ttl_ms {
            return Err(ChannelSwitchError::TtlTooLong);
        }

        let issued_delta = issued_at_ms
            .checked_sub(now_unix_ms)
            .ok_or(ChannelSwitchError::InvalidTimestamp)?;
        if issued_delta > self.max_clock_skew_ms {
            return Err(ChannelSwitchError::InvalidTimestamp);
        }

        let expires_delta = expires_at_ms
            .checked_sub(now_unix_ms)
            .ok_or(ChannelSwitchError::Expired)?;
        if expires_delta <= -self.max_clock_skew_ms {
            return Err(ChannelSwitchError::Expired);
        }

        let max_remaining = self.max_token_ttl_ms.saturating_add(self.max_clock_skew_ms);
        if expires_delta > max_remaining {
            return Err(ChannelSwitchError::TtlTooLong);
        }

        if self.remembered_set.contains(&payload.request_id) {
            return Err(ChannelSwitchError::DuplicateRequest);
        }
        self.remember_request_id(payload.request_id.clone());

        Ok(payload)
    }

    /// Validates both LiveKit OSS server-originated RPC caller metadata and the
    /// `mumbo.channel.switch` JSON payload.
    #[allow(clippy::too_many_arguments)]
    pub fn validate_rpc(
        &mut self,
        payload_json: &str,
        caller_identity: &str,
        rpc_request_id: &str,
        active_room_name: &str,
        active_server_url: Option<&str>,
        local_identity: Option<&str>,
        remote_participant_identities: &HashSet<String>,
        now_unix_ms: i64,
    ) -> Result<ChannelSwitchPayload, ChannelSwitchError> {
        let trimmed_caller = caller_identity.trim();
        let trimmed_rpc_id = rpc_request_id.trim();
        if trimmed_caller.is_empty()
            || trimmed_rpc_id.is_empty()
            || trimmed_caller != trimmed_rpc_id
            || !is_valid_uuid(trimmed_rpc_id)
        {
            return Err(ChannelSwitchError::UntrustedCaller);
        }
        if let Some(local_id) = local_identity {
            if !local_id.is_empty() && trimmed_caller == local_id {
                return Err(ChannelSwitchError::UntrustedCaller);
            }
        }
        if remote_participant_identities.contains(trimmed_caller) {
            return Err(ChannelSwitchError::UntrustedCaller);
        }

        self.validate(
            payload_json,
            Some(active_room_name),
            active_server_url,
            now_unix_ms,
        )
    }
}

fn require_non_empty(value: &str, field: &'static str) -> Result<(), ChannelSwitchError> {
    if value.trim().is_empty() {
        Err(ChannelSwitchError::MissingRequiredField(field))
    } else {
        Ok(())
    }
}

fn is_valid_uuid(raw: &str) -> bool {
    let bytes = raw.as_bytes();
    if bytes.len() != 36 {
        return false;
    }
    for (idx, &b) in bytes.iter().enumerate() {
        if matches!(idx, 8 | 13 | 18 | 23) {
            if b != b'-' {
                return false;
            }
        } else if !b.is_ascii_hexdigit() {
            return false;
        }
    }
    true
}

/// Extracts a normalized `scheme://host:port` origin for `ws://` / `wss://` URLs.
/// Rejects userinfo (`@`), malformed authorities, empty hosts, and invalid ports.
fn normalized_ws_origin(raw: &str) -> Option<String> {
    let trimmed = raw.trim();
    let (scheme_raw, rest) = trimmed.split_once("://")?;
    let scheme = scheme_raw.to_ascii_lowercase();
    if scheme != "ws" && scheme != "wss" {
        return None;
    }

    let authority_end = rest.find(['/', '?', '#']).unwrap_or(rest.len());
    let authority = &rest[..authority_end];
    if authority.is_empty() || authority.contains('@') || authority.contains('\\') {
        return None;
    }
    if authority
        .bytes()
        .any(|b| b.is_ascii_whitespace() || b.is_ascii_control())
    {
        return None;
    }

    let (host, port_opt) = if let Some(after_open) = authority.strip_prefix('[') {
        let (ipv6, tail) = after_open.split_once(']')?;
        if ipv6.is_empty() || ipv6.contains('[') {
            return None;
        }
        let port = if tail.is_empty() {
            None
        } else {
            let port_str = tail.strip_prefix(':')?;
            Some(parse_port(port_str)?)
        };
        (format!("[{}]", ipv6.to_ascii_lowercase()), port)
    } else if let Some((host_str, port_str)) = authority.rsplit_once(':') {
        if host_str.is_empty()
            || host_str.contains(':')
            || host_str.contains('[')
            || host_str.contains(']')
        {
            return None;
        }
        (host_str.to_ascii_lowercase(), Some(parse_port(port_str)?))
    } else {
        if authority.contains('[') || authority.contains(']') {
            return None;
        }
        (authority.to_ascii_lowercase(), None)
    };

    let port = port_opt.unwrap_or(if scheme == "wss" { 443 } else { 80 });
    Some(format!("{scheme}://{host}:{port}"))
}

fn parse_port(raw: &str) -> Option<u16> {
    if raw.is_empty() || !raw.bytes().all(|b| b.is_ascii_digit()) {
        return None;
    }
    let port: u16 = raw.parse().ok()?;
    if port == 0 {
        None
    } else {
        Some(port)
    }
}

/// Parses an RFC 3339 / ISO 8601 timestamp with optional fractional seconds and
/// explicit timezone (`Z`, `z`, `+HH:MM`, or `-HH:MM`) into Unix epoch milliseconds.
pub fn parse_rfc3339_millis(raw: &str) -> Option<i64> {
    let s = raw.trim();
    let bytes = s.as_bytes();
    if bytes.len() < 20 || !s.is_ascii() {
        return None;
    }

    let year = parse_digits(&s[0..4])? as i64;
    if bytes[4] != b'-' {
        return None;
    }
    let month = parse_digits(&s[5..7])?;
    if bytes[7] != b'-' {
        return None;
    }
    let day = parse_digits(&s[8..10])?;
    if bytes[10] != b'T' && bytes[10] != b't' && bytes[10] != b' ' {
        return None;
    }
    let hour = parse_digits(&s[11..13])? as i64;
    if bytes[13] != b':' {
        return None;
    }
    let minute = parse_digits(&s[14..16])? as i64;
    if bytes[16] != b':' {
        return None;
    }
    let second = parse_digits(&s[17..19])? as i64;

    if !(1..=12).contains(&month)
        || day == 0
        || day > days_in_month(year, month)
        || !(0..=23).contains(&hour)
        || !(0..=59).contains(&minute)
        || !(0..=59).contains(&second)
    {
        return None;
    }

    let mut idx = 19;
    let mut millis: i64 = 0;
    if idx < bytes.len() && bytes[idx] == b'.' {
        idx += 1;
        let frac_start = idx;
        while idx < bytes.len() && bytes[idx].is_ascii_digit() {
            idx += 1;
        }
        if idx == frac_start {
            return None;
        }
        let frac = &s[frac_start..idx];
        let mut scale: i64 = 100;
        for b in frac.bytes().take(3) {
            millis += i64::from(b - b'0') * scale;
            scale /= 10;
        }
    }

    if idx >= bytes.len() {
        return None;
    }

    let tz_offset_secs: i64 = match bytes[idx] {
        b'Z' | b'z' => {
            if idx + 1 != bytes.len() {
                return None;
            }
            0
        }
        b'+' | b'-' => {
            let sign = if bytes[idx] == b'+' { 1_i64 } else { -1_i64 };
            if idx + 6 != bytes.len() || bytes[idx + 3] != b':' {
                return None;
            }
            let tz_hour = parse_digits(&s[idx + 1..idx + 3])? as i64;
            let tz_min = parse_digits(&s[idx + 4..idx + 6])? as i64;
            if !(0..=23).contains(&tz_hour) || !(0..=59).contains(&tz_min) {
                return None;
            }
            sign * (tz_hour * 3_600 + tz_min * 60)
        }
        _ => return None,
    };

    let days = days_from_civil(year, month, day);
    let total_secs = days
        .checked_mul(86_400)?
        .checked_add(hour * 3_600 + minute * 60 + second)?
        .checked_sub(tz_offset_secs)?;
    total_secs.checked_mul(1_000)?.checked_add(millis)
}

fn parse_digits(s: &str) -> Option<u32> {
    if s.is_empty() || !s.bytes().all(|b| b.is_ascii_digit()) {
        return None;
    }
    s.parse().ok()
}

fn is_leap_year(year: i64) -> bool {
    (year % 4 == 0 && year % 100 != 0) || (year % 400 == 0)
}

fn days_in_month(year: i64, month: u32) -> u32 {
    match month {
        1 | 3 | 5 | 7 | 8 | 10 | 12 => 31,
        4 | 6 | 9 | 11 => 30,
        2 => {
            if is_leap_year(year) {
                29
            } else {
                28
            }
        }
        _ => 0,
    }
}

/// Howard Hinnant's civil-date to days-since-Unix-epoch (1970-01-01) conversion.
fn days_from_civil(year: i64, month: u32, day: u32) -> i64 {
    let y = if month <= 2 { year - 1 } else { year };
    let era = if y >= 0 { y } else { y - 399 } / 400;
    let yoe = y - era * 400;
    let m = i64::from(month);
    let d = i64::from(day);
    let doy = (153 * (if m > 2 { m - 3 } else { m + 9 }) + 2) / 5 + d - 1;
    let doe = yoe * 365 + yoe / 4 - yoe / 100 + doy;
    era * 146_097 + doe - 719_468
}

#[cfg(test)]
mod tests {
    use super::*;

    const SENTINEL_JWT: &str = "eyJhbGciOiJIUzI1NiJ9.super-secret-switch-payload.signature";
    const NOW_UNIX_MS: i64 = 1_760_000_000_000; // 2025-10-09T08:53:20Z

    fn make_payload_json(
        request_id: &str,
        source_room: &str,
        url: &str,
        issued_at: &str,
        expires_at: &str,
    ) -> String {
        serde_json::json!({
            "request_id": request_id,
            "source_room": source_room,
            "target_channel_id": "team",
            "target_room_name": "mumbo-team",
            "url": url,
            "token": SENTINEL_JWT,
            "reason": "regroup",
            "issued_at": issued_at,
            "expires_at": expires_at,
        })
        .to_string()
    }

    #[test]
    fn debug_and_display_strictly_redact_token() {
        let raw = make_payload_json(
            "sw_redact_1",
            "mumbo-root",
            "ws://localhost:7880",
            "2025-10-09T08:53:20Z",
            "2025-10-09T08:54:05Z",
        );
        let payload: ChannelSwitchPayload =
            serde_json::from_str(&raw).expect("valid ChannelSwitchPayload");

        let debug_str = format!("{payload:?}");
        let display_str = format!("{payload}");
        assert!(!debug_str.contains(SENTINEL_JWT));
        assert!(!display_str.contains(SENTINEL_JWT));
        assert!(debug_str.contains("<redacted>"));
        assert!(display_str.contains("<redacted>"));
    }

    #[test]
    fn parses_rfc3339_timestamps_with_fractional_seconds_and_offsets() {
        assert_eq!(parse_rfc3339_millis("1970-01-01T00:00:00Z"), Some(0));
        assert_eq!(
            parse_rfc3339_millis("2025-10-09T08:53:20Z"),
            Some(NOW_UNIX_MS)
        );
        assert_eq!(
            parse_rfc3339_millis("2025-10-09T08:53:20.25Z"),
            Some(NOW_UNIX_MS + 250)
        );
        assert_eq!(
            parse_rfc3339_millis("2025-10-09T10:53:20+02:00"),
            Some(NOW_UNIX_MS)
        );
        assert_eq!(
            parse_rfc3339_millis("2024-02-29T00:00:00Z"),
            Some(1_709_164_800_000)
        );
        assert_eq!(parse_rfc3339_millis("2025-02-29T00:00:00Z"), None);
        assert_eq!(parse_rfc3339_millis("not-a-timestamp"), None);
        assert_eq!(parse_rfc3339_millis("2025-10-09T08:53:20"), None);
        assert_eq!(parse_rfc3339_millis("202é0-10-09T08:53:20Z"), None);
        assert_eq!(parse_rfc3339_millis("€€00-01-01T00:00:00Z"), None);
    }

    #[test]
    fn validator_accepts_valid_payload_and_rejects_expired_ttl_replay_origin_and_spoof() {
        let mut validator = ChannelSwitchValidator::default();
        let valid_rpc_id = "11111111-1111-4111-8111-111111111111";
        let remote = HashSet::from(["bob".to_string()]);

        // Valid 60s TTL payload.
        let valid_json = make_payload_json(
            "sw_valid_1",
            "mumbo-root",
            "ws://localhost:7880",
            "2025-10-09T08:53:20Z",
            "2025-10-09T08:54:20Z",
        );
        let cmd = validator
            .validate_rpc(
                &valid_json,
                valid_rpc_id,
                valid_rpc_id,
                "mumbo-root",
                Some("ws://localhost:7880"),
                Some("alice"),
                &remote,
                NOW_UNIX_MS,
            )
            .expect("valid switch payload");
        assert_eq!(cmd.target_channel_id, "team");
        assert_eq!(cmd.target_room_name, "mumbo-team");
        assert!(!format!("{cmd:?}").contains(SENTINEL_JWT));

        // Duplicate request_id rejected.
        let dup_err = validator
            .validate_rpc(
                &valid_json,
                "22222222-2222-4222-8222-222222222222",
                "22222222-2222-4222-8222-222222222222",
                "mumbo-root",
                Some("ws://localhost:7880"),
                Some("alice"),
                &remote,
                NOW_UNIX_MS,
            )
            .expect_err("duplicate must fail");
        assert_eq!(dup_err, ChannelSwitchError::DuplicateRequest);
        assert!(!dup_err.to_string().contains(SENTINEL_JWT));

        // Expired payload rejected.
        let expired_json = make_payload_json(
            "sw_expired",
            "mumbo-root",
            "ws://localhost:7880",
            "2025-10-09T08:51:20Z",
            "2025-10-09T08:52:20Z",
        );
        assert_eq!(
            validator.validate(
                &expired_json,
                Some("mumbo-root"),
                Some("ws://localhost:7880"),
                NOW_UNIX_MS,
            ),
            Err(ChannelSwitchError::Expired)
        );

        // TTL > 60s rejected.
        let ttl_too_long_json = make_payload_json(
            "sw_ttl_long",
            "mumbo-root",
            "ws://localhost:7880",
            "2025-10-09T08:53:20Z",
            "2025-10-09T08:54:21Z",
        );
        assert_eq!(
            validator.validate(
                &ttl_too_long_json,
                Some("mumbo-root"),
                Some("ws://localhost:7880"),
                NOW_UNIX_MS,
            ),
            Err(ChannelSwitchError::TtlTooLong)
        );

        // Zero / negative TTL rejected.
        let zero_ttl_json = make_payload_json(
            "sw_ttl_zero",
            "mumbo-root",
            "ws://localhost:7880",
            "2025-10-09T08:53:20Z",
            "2025-10-09T08:53:20Z",
        );
        assert_eq!(
            validator.validate(
                &zero_ttl_json,
                Some("mumbo-root"),
                Some("ws://localhost:7880"),
                NOW_UNIX_MS,
            ),
            Err(ChannelSwitchError::InvalidTimestamp)
        );

        // Source room mismatch rejected.
        let wrong_room_json = make_payload_json(
            "sw_wrong_room",
            "mumbo-other",
            "ws://localhost:7880",
            "2025-10-09T08:53:20Z",
            "2025-10-09T08:54:00Z",
        );
        assert_eq!(
            validator.validate(
                &wrong_room_json,
                Some("mumbo-root"),
                Some("ws://localhost:7880"),
                NOW_UNIX_MS,
            ),
            Err(ChannelSwitchError::SourceRoomMismatch)
        );

        // Userinfo bypass and mismatched origin rejected.
        let userinfo_json = make_payload_json(
            "sw_userinfo",
            "mumbo-root",
            "ws://localhost:7880@evil.example.com",
            "2025-10-09T08:53:20Z",
            "2025-10-09T08:54:00Z",
        );
        assert_eq!(
            validator.validate(
                &userinfo_json,
                Some("mumbo-root"),
                Some("ws://localhost:7880"),
                NOW_UNIX_MS,
            ),
            Err(ChannelSwitchError::InvalidUrl)
        );

        let evil_origin_json = make_payload_json(
            "sw_evil_origin",
            "mumbo-root",
            "wss://evil.example.com",
            "2025-10-09T08:53:20Z",
            "2025-10-09T08:54:00Z",
        );
        assert_eq!(
            validator.validate(
                &evil_origin_json,
                Some("mumbo-root"),
                Some("ws://localhost:7880"),
                NOW_UNIX_MS,
            ),
            Err(ChannelSwitchError::UntrustedOrigin)
        );

        // Untrusted / empty / non-UUID caller rejected.
        assert_eq!(
            validator.validate_rpc(
                &valid_json,
                "",
                "33333333-3333-4333-8333-333333333333",
                "mumbo-root",
                Some("ws://localhost:7880"),
                Some("alice"),
                &remote,
                NOW_UNIX_MS,
            ),
            Err(ChannelSwitchError::UntrustedCaller)
        );
        assert_eq!(
            validator.validate_rpc(
                &valid_json,
                "bob",
                "bob",
                "mumbo-root",
                Some("ws://localhost:7880"),
                Some("alice"),
                &remote,
                NOW_UNIX_MS,
            ),
            Err(ChannelSwitchError::UntrustedCaller)
        );
    }

    #[test]
    fn validator_evicts_oldest_request_id_at_capacity() {
        let mut validator = ChannelSwitchValidator::new(60_000, 5_000, 2);
        let mk = |id: &str| {
            make_payload_json(
                id,
                "mumbo-root",
                "ws://localhost:7880",
                "2025-10-09T08:53:20Z",
                "2025-10-09T08:54:00Z",
            )
        };
        assert!(validator
            .validate(&mk("r1"), None, None, NOW_UNIX_MS)
            .is_ok());
        assert!(validator
            .validate(&mk("r2"), None, None, NOW_UNIX_MS)
            .is_ok());
        assert_eq!(
            validator.validate(&mk("r1"), None, None, NOW_UNIX_MS),
            Err(ChannelSwitchError::DuplicateRequest)
        );
        // Adding r3 evicts r1.
        assert!(validator
            .validate(&mk("r3"), None, None, NOW_UNIX_MS)
            .is_ok());
        assert!(validator
            .validate(&mk("r1"), None, None, NOW_UNIX_MS)
            .is_ok());
    }
}
