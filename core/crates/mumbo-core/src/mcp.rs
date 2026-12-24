//! Canonical Mumbo Client MCP Debug Bridge (MCP `2025-03-26`, JSON-RPC 2.0).
//!
//! Shared across Rust desktop clients (Linux GTK4/libadwaita natively, Windows WinUI 3
//! over C-ABI FFI) and the `mumbo-client-mcp` standalone debugging binary.

use std::io::{self, BufRead, Write};
use std::time::{SystemTime, UNIX_EPOCH};

use serde::{Deserialize, Serialize};
use serde_json::{json, Value};

use crate::{build_channel_tree, Channel};

/// Supported Model Context Protocol specification version.
pub const MCP_PROTOCOL_VERSION: &str = "2025-03-26";
/// JSON-RPC protocol version required by MCP.
pub const JSONRPC_VERSION: &str = "2.0";

const MAX_EVENT_LOG_CAPACITY: usize = 256;
const MAX_DIAGNOSTICS_LOG_CAPACITY: usize = 512;
const MAX_CHAT_HISTORY: usize = 256;
const DEFAULT_EVENT_LIMIT: usize = 50;
const AUDIO_HEALTH_BUCKET_COUNT: usize = 32;
const DEFAULT_WATCHDOG_STALL_THRESHOLD_MS: u64 = 5_000;
const REDACTED_VALUE: &str = "<redacted>";
const REDACTED_IP: &str = "<redacted-ip>";
const MUMBO_RPC_PREFIX: &str = "mumbo.rpc.";
const RESERVED_LK_RPC_PREFIX: &str = "lk.rpc";

// JSON-RPC 2.0 error codes.
pub const ERR_PARSE_ERROR: i32 = -32700;
pub const ERR_INVALID_REQUEST: i32 = -32600;
pub const ERR_METHOD_NOT_FOUND: i32 = -32601;
pub const ERR_INVALID_PARAMS: i32 = -32602;
pub const ERR_INTERNAL_ERROR: i32 = -32603;

/// Speaking state matching Apple `MumboTalkingState` and `protocol/mcp.yaml`.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize, Default)]
#[serde(rename_all = "lowercase")]
pub enum TalkingState {
    #[default]
    Passive,
    Talking,
}

/// Participant model tracked in client debug state.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct Participant {
    pub id: String,
    pub display_name: String,
    pub channel_id: String,
    #[serde(default)]
    pub is_muted: bool,
    #[serde(default)]
    pub is_deafened: bool,
    #[serde(default)]
    pub talking_state: TalkingState,
}

/// Voice transport connection state matching `clients/apple` `VoiceConnectionState`.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize, Default)]
#[serde(tag = "status", rename_all = "snake_case")]
pub enum VoiceConnectionState {
    #[default]
    Disconnected,
    Connecting {
        room_name: String,
    },
    Connected {
        room_name: String,
    },
    Failed {
        message: String,
    },
}

/// Structured client debug event stored in the ring buffer.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct ClientDebugEvent {
    pub id: u64,
    pub timestamp: String,
    #[serde(rename = "type")]
    pub event_type: String,
    pub summary: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub data: Option<Value>,
}

fn format_utc_rfc3339_millis(time: SystemTime) -> String {
    let dur = time.duration_since(UNIX_EPOCH).unwrap_or_default();
    let total_secs = dur.as_secs() as i64;
    let millis = dur.subsec_millis();
    let days = total_secs.div_euclid(86_400);
    let secs_of_day = total_secs.rem_euclid(86_400);
    let hour = secs_of_day / 3_600;
    let minute = (secs_of_day % 3_600) / 60;
    let second = secs_of_day % 60;

    // Howard Hinnant's civil_from_days algorithm (Gregorian proleptic calendar).
    let z = days + 719_468;
    let era = z.div_euclid(146_097);
    let doe = z.rem_euclid(146_097) as u64;
    let yoe = (doe - doe / 1_460 + doe / 36_524 - doe / 146_096) / 365;
    let y = yoe as i64 + era * 400;
    let doy = doe - (365 * yoe + yoe / 4 - yoe / 100);
    let mp = (5 * doy + 2) / 153;
    let d = doy - (153 * mp + 2) / 5 + 1;
    let m = if mp < 10 { mp + 3 } else { mp - 9 };
    let year = if m <= 2 { y + 1 } else { y };

    format!("{year:04}-{m:02}-{d:02}T{hour:02}:{minute:02}:{second:02}.{millis:03}Z")
}

/// Aggregated client media connection quality aligned with `protocol/openapi.yaml`.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize, Default)]
#[serde(rename_all = "lowercase")]
pub enum MediaConnectionQuality {
    #[default]
    Unknown,
    Excellent,
    Good,
    Poor,
    Lost,
}

/// Coarse media transport type aligned with `protocol/openapi.yaml`.
/// Never exposes raw candidate IPs, ports, TURN URLs, or credentials.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize, Default)]
#[serde(rename_all = "lowercase")]
pub enum MediaTransportType {
    #[default]
    Unknown,
    Udp,
    Tcp,
    Turn,
    Webtransport,
}

/// W3C ICE transport state (or `unknown`) aligned with `protocol/openapi.yaml`.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize, Default)]
#[serde(rename_all = "lowercase")]
pub enum MediaICEState {
    #[default]
    Unknown,
    New,
    Checking,
    Connected,
    Completed,
    Disconnected,
    Failed,
    Closed,
}

/// Standardized cross-platform client media QoS snapshot aligned with `protocol/openapi.yaml`.
/// Contains only aggregated network metrics and coarse transport/ICE state enums.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct MediaQoSSnapshot {
    pub connection_quality: MediaConnectionQuality,
    #[serde(default)]
    pub rtt_ms: Option<f64>,
    #[serde(default)]
    pub jitter_ms: Option<f64>,
    #[serde(default)]
    pub packet_loss_ratio: Option<f64>,
    #[serde(default)]
    pub bitrate_kbps: Option<f64>,
    #[serde(default)]
    pub audio_codec: Option<String>,
    pub transport_type: MediaTransportType,
    pub ice_state: MediaICEState,
    pub updated_at: String,
}

/// 32-bucket logarithmic callback latency histogram snapshot.
/// Contains only aggregate counts and microsecond durations — never audio samples.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct AudioLatencyHistogramSnapshot {
    pub sample_count: u64,
    pub avg_us: f64,
    pub max_us: f64,
    pub p95_us: f64,
    pub p99_us: f64,
    pub buckets: Vec<u64>,
}

impl Default for AudioLatencyHistogramSnapshot {
    fn default() -> Self {
        Self {
            sample_count: 0,
            avg_us: 0.0,
            max_us: 0.0,
            p95_us: 0.0,
            p99_us: 0.0,
            buckets: vec![0; AUDIO_HEALTH_BUCKET_COUNT],
        }
    }
}

/// 5s bidirectional audio callback watchdog snapshot.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct AudioWatchdogSnapshot {
    pub is_active: bool,
    pub is_monitoring: bool,
    pub stall_threshold_ms: u64,
    pub stalled_directions: Vec<String>,
    pub backoff_attempt: u32,
    pub next_recovery_allowed_in_ms: u64,
    pub alert_emitted: bool,
    pub input_ms_since_last_callback: Option<u64>,
    pub output_ms_since_last_callback: Option<u64>,
}

impl Default for AudioWatchdogSnapshot {
    fn default() -> Self {
        Self {
            is_active: false,
            is_monitoring: false,
            stall_threshold_ms: DEFAULT_WATCHDOG_STALL_THRESHOLD_MS,
            stalled_directions: Vec::new(),
            backoff_attempt: 0,
            next_recovery_allowed_in_ms: 0,
            alert_emitted: false,
            input_ms_since_last_callback: None,
            output_ms_since_last_callback: None,
        }
    }
}

/// Strictly redacted audio health snapshot exposed by `get_audio_health` and
/// `mumbo-client://audio-health`.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct AudioHealthSnapshot {
    pub watchdog: AudioWatchdogSnapshot,
    pub input_latency: AudioLatencyHistogramSnapshot,
    pub output_latency: AudioLatencyHistogramSnapshot,
    pub updated_at: String,
}

/// Severity levels for structured diagnostics logs, ordered least-to-most severe.
#[derive(Debug, Clone, Copy, PartialEq, Eq, PartialOrd, Ord, Serialize, Deserialize)]
#[serde(rename_all = "lowercase")]
pub enum DiagnosticsLogLevel {
    Verbose,
    Debug,
    Info,
    Warning,
    Error,
}

impl DiagnosticsLogLevel {
    fn parse(raw: &str) -> Option<Self> {
        match raw.trim().to_ascii_lowercase().as_str() {
            "verbose" => Some(Self::Verbose),
            "debug" => Some(Self::Debug),
            "info" => Some(Self::Info),
            "warning" => Some(Self::Warning),
            "error" => Some(Self::Error),
            _ => None,
        }
    }

    fn as_str(self) -> &'static str {
        match self {
            Self::Verbose => "verbose",
            Self::Debug => "debug",
            Self::Info => "info",
            Self::Warning => "warning",
            Self::Error => "error",
        }
    }
}

/// Functional categories for structured diagnostics logs.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "lowercase")]
pub enum DiagnosticsLogCategory {
    Session,
    Transport,
    Audio,
    Rack,
    Network,
    Ui,
    Mcp,
    Security,
}

impl DiagnosticsLogCategory {
    fn parse(raw: &str) -> Option<Self> {
        match raw.trim().to_ascii_lowercase().as_str() {
            "session" => Some(Self::Session),
            "transport" => Some(Self::Transport),
            "audio" => Some(Self::Audio),
            "rack" => Some(Self::Rack),
            "network" => Some(Self::Network),
            "ui" => Some(Self::Ui),
            "mcp" => Some(Self::Mcp),
            "security" => Some(Self::Security),
            _ => None,
        }
    }

    fn as_str(self) -> &'static str {
        match self {
            Self::Session => "session",
            Self::Transport => "transport",
            Self::Audio => "audio",
            Self::Rack => "rack",
            Self::Network => "network",
            Self::Ui => "ui",
            Self::Mcp => "mcp",
            Self::Security => "security",
        }
    }
}

/// A single structured, strictly redacted diagnostics log record.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct DiagnosticsLogEntry {
    pub sequence_id: u64,
    pub timestamp: String,
    pub level: DiagnosticsLogLevel,
    pub category: DiagnosticsLogCategory,
    pub message: String,
    pub metadata: std::collections::BTreeMap<String, String>,
}

fn sanitize_non_negative_f64(v: f64) -> f64 {
    if v.is_finite() && v >= 0.0 {
        v
    } else {
        0.0
    }
}

fn sanitize_latency_histogram(
    mut h: AudioLatencyHistogramSnapshot,
) -> AudioLatencyHistogramSnapshot {
    h.avg_us = sanitize_non_negative_f64(h.avg_us);
    h.max_us = sanitize_non_negative_f64(h.max_us);
    h.p95_us = sanitize_non_negative_f64(h.p95_us);
    h.p99_us = sanitize_non_negative_f64(h.p99_us).max(h.p95_us);
    h.buckets.truncate(AUDIO_HEALTH_BUCKET_COUNT);
    if h.buckets.len() < AUDIO_HEALTH_BUCKET_COUNT {
        h.buckets.resize(AUDIO_HEALTH_BUCKET_COUNT, 0);
    }
    h
}

fn sanitize_audio_health(mut snapshot: AudioHealthSnapshot) -> AudioHealthSnapshot {
    let mut dirs: Vec<String> = snapshot
        .watchdog
        .stalled_directions
        .into_iter()
        .filter(|d| d == "input" || d == "output")
        .collect();
    dirs.sort();
    dirs.dedup();
    snapshot.watchdog.stalled_directions = dirs;
    if snapshot.watchdog.stall_threshold_ms == 0 {
        snapshot.watchdog.stall_threshold_ms = DEFAULT_WATCHDOG_STALL_THRESHOLD_MS;
    }
    snapshot.input_latency = sanitize_latency_histogram(snapshot.input_latency);
    snapshot.output_latency = sanitize_latency_histogram(snapshot.output_latency);
    if snapshot.updated_at.trim().is_empty() {
        snapshot.updated_at = format_utc_rfc3339_millis(SystemTime::now());
    }
    snapshot
}

fn is_sensitive_diagnostics_key(key: &str) -> bool {
    let normalized = key.trim().to_ascii_lowercase().replace('-', "_");
    matches!(
        normalized.as_str(),
        "token"
            | "jwt"
            | "password"
            | "secret"
            | "authorization"
            | "api_key"
            | "apikey"
            | "access_token"
            | "refresh_token"
            | "livekit_api_secret"
            | "mumbo_mcp_auth_token"
            | "pcm"
            | "audio_samples"
            | "samples"
            | "raw_audio"
            | "ip"
            | "client_ip"
            | "remote_ip"
            | "candidate_ip"
            | "turn_credential"
    )
}

fn is_secret_delim(b: u8) -> bool {
    b.is_ascii_whitespace()
        || matches!(
            b,
            b',' | b';' | b'"' | b'\'' | b'<' | b'>' | b']' | b')' | b'&' | b'}'
        )
}

fn is_word_char(b: u8) -> bool {
    b.is_ascii_alphanumeric() || b == b'_'
}

fn is_jwt_char(b: u8) -> bool {
    b.is_ascii_alphanumeric() || matches!(b, b'-' | b'_' | b'=')
}

fn redact_bearer_and_kv(input: &str) -> String {
    const KV_KEYS: &[&str] = &[
        "livekit_api_secret",
        "livekit-api-secret",
        "mumbo_mcp_auth_token",
        "mumbo-mcp-auth-token",
        "access_token",
        "access-token",
        "refresh_token",
        "refresh-token",
        "turn_credential",
        "turn-credential",
        "audio_samples",
        "audio-samples",
        "raw_audio",
        "raw-audio",
        "api_key",
        "api-key",
        "apikey",
        "password",
        "secret",
        "token",
        "jwt",
        "pcm",
    ];

    let bytes = input.as_bytes();
    let lower = input.to_ascii_lowercase();
    let lower_bytes = lower.as_bytes();
    let mut out = String::with_capacity(input.len());
    let mut i = 0;

    while i < bytes.len() {
        // Bearer <token>
        let prev_is_word = i > 0 && is_word_char(bytes[i - 1]);
        if !prev_is_word && lower_bytes[i..].starts_with(b"bearer") {
            let mut j = i + 6;
            if j < bytes.len() && bytes[j].is_ascii_whitespace() {
                while j < bytes.len() && bytes[j].is_ascii_whitespace() {
                    j += 1;
                }
                if j < bytes.len() && !is_secret_delim(bytes[j]) {
                    out.push_str(&input[i..j]);
                    while j < bytes.len() && !is_secret_delim(bytes[j]) {
                        j += 1;
                    }
                    out.push_str(REDACTED_VALUE);
                    i = j;
                    continue;
                }
            }
        }

        // key=value or key: value (optionally quoted key; supports bracketed array values like audio_samples=[...]).
        let mut matched_kv = false;
        if !prev_is_word {
            let (quote_offset, key_quote) = if bytes[i] == b'"' || bytes[i] == b'\'' {
                (1, Some(bytes[i]))
            } else {
                (0, None)
            };
            let key_start = i + quote_offset;
            for key in KV_KEYS {
                if lower_bytes[key_start..].starts_with(key.as_bytes()) {
                    let key_end = key_start + key.len();
                    let sep_start = match key_quote {
                        Some(q) if key_end < bytes.len() && bytes[key_end] == q => key_end + 1,
                        Some(_) => continue,
                        None => key_end,
                    };
                    if sep_start < bytes.len() && is_word_char(bytes[sep_start]) {
                        continue;
                    }
                    let mut p = sep_start;
                    while p < bytes.len() && bytes[p].is_ascii_whitespace() {
                        p += 1;
                    }
                    if p >= bytes.len() || (bytes[p] != b'=' && bytes[p] != b':') {
                        continue;
                    }
                    p += 1;
                    while p < bytes.len() && bytes[p].is_ascii_whitespace() {
                        p += 1;
                    }
                    if p >= bytes.len() {
                        continue;
                    }
                    out.push_str(&input[i..p]);
                    if bytes[p] == b'"' || bytes[p] == b'\'' {
                        let q = bytes[p];
                        let mut end = p + 1;
                        while end < bytes.len() && bytes[end] != q {
                            end += 1;
                        }
                        if end < bytes.len() {
                            end += 1;
                        }
                        out.push(q as char);
                        out.push_str(REDACTED_VALUE);
                        out.push(q as char);
                        i = end;
                    } else if bytes[p] == b'[' {
                        let mut end = p + 1;
                        while end < bytes.len() && bytes[end] != b']' {
                            end += 1;
                        }
                        if end < bytes.len() {
                            end += 1;
                        }
                        out.push_str(REDACTED_VALUE);
                        i = end;
                    } else {
                        let mut end = p;
                        while end < bytes.len() && !is_secret_delim(bytes[end]) {
                            end += 1;
                        }
                        out.push_str(REDACTED_VALUE);
                        i = end;
                    }
                    matched_kv = true;
                    break;
                }
            }
        }
        if matched_kv {
            continue;
        }

        // Preserve UTF-8 character boundaries safely.
        let ch = input[i..].chars().next().unwrap();
        out.push(ch);
        i += ch.len_utf8();
    }

    out
}

fn match_ipv4_prefix(s: &str) -> Option<usize> {
    let bytes = s.as_bytes();
    let mut pos = 0;
    for part in 0..4 {
        let start = pos;
        let mut val: u16 = 0;
        let mut digits = 0;
        while pos < bytes.len() && bytes[pos].is_ascii_digit() && digits < 3 {
            val = val * 10 + (bytes[pos] - b'0') as u16;
            pos += 1;
            digits += 1;
        }
        if digits == 0 || val > 255 {
            return None;
        }
        // Disallow leading zeros like "01" (except "0").
        if digits > 1 && bytes[start] == b'0' {
            return None;
        }
        if part < 3 {
            if pos >= bytes.len() || bytes[pos] != b'.' {
                return None;
            }
            pos += 1;
        }
    }
    if pos < bytes.len() && (bytes[pos].is_ascii_digit() || bytes[pos] == b'.') {
        return None;
    }
    Some(pos)
}

fn match_jwt_prefix(s: &str) -> Option<usize> {
    if !s.starts_with("eyJ") {
        return None;
    }
    let bytes = s.as_bytes();
    let mut pos = 0;
    for seg in 0..3 {
        let start = pos;
        while pos < bytes.len() && is_jwt_char(bytes[pos]) {
            pos += 1;
        }
        if pos == start {
            return None;
        }
        if seg < 2 {
            if pos >= bytes.len() || bytes[pos] != b'.' {
                return None;
            }
            pos += 1;
        }
    }
    if pos < bytes.len() && is_jwt_char(bytes[pos]) {
        return None;
    }
    Some(pos)
}

fn is_valid_ipv6_core(core: &str) -> bool {
    if core.is_empty()
        || core
            .bytes()
            .any(|b| !(b.is_ascii_hexdigit() || b == b':' || b == b'.'))
    {
        return false;
    }
    if core.matches("::").count() > 1 {
        return false;
    }
    let has_double_colon = core.contains("::");
    let has_embedded_ipv4 = core.contains('.');
    if has_embedded_ipv4 {
        let Some((prefix, ipv4_part)) = core.rsplit_once(':') else {
            return false;
        };
        if match_ipv4_prefix(ipv4_part) != Some(ipv4_part.len()) {
            return false;
        }
        let prefix = prefix.strip_suffix(':').unwrap_or(prefix);
        if has_double_colon {
            let trimmed = prefix.trim_matches(':');
            if trimmed.is_empty() {
                return true;
            }
            let groups: Vec<&str> = prefix.split(':').filter(|g| !g.is_empty()).collect();
            groups.len() <= 5
                && groups
                    .iter()
                    .all(|g| g.len() <= 4 && g.bytes().all(|b| b.is_ascii_hexdigit()))
        } else {
            let groups: Vec<&str> = prefix.split(':').collect();
            groups.len() == 6
                && groups.iter().all(|g| {
                    !g.is_empty() && g.len() <= 4 && g.bytes().all(|b| b.is_ascii_hexdigit())
                })
        }
    } else if has_double_colon {
        // Require at least one hex digit so bare "::" is never redacted.
        if !core.bytes().any(|b| b.is_ascii_hexdigit()) {
            return false;
        }
        let parts: Vec<&str> = core.split("::").collect();
        let left: Vec<&str> = if parts[0].is_empty() {
            Vec::new()
        } else {
            parts[0].split(':').collect()
        };
        let right: Vec<&str> = if parts[1].is_empty() {
            Vec::new()
        } else {
            parts[1].split(':').collect()
        };
        left.len() + right.len() <= 7
            && left
                .iter()
                .chain(right.iter())
                .all(|g| !g.is_empty() && g.len() <= 4 && g.bytes().all(|b| b.is_ascii_hexdigit()))
    } else {
        let groups: Vec<&str> = core.split(':').collect();
        groups.len() == 8
            && groups
                .iter()
                .all(|g| !g.is_empty() && g.len() <= 4 && g.bytes().all(|b| b.is_ascii_hexdigit()))
    }
}

fn match_ipv6_prefix(s: &str) -> Option<usize> {
    let bytes = s.as_bytes();
    let mut end = 0;
    while end < bytes.len()
        && (bytes[end].is_ascii_hexdigit() || bytes[end] == b':' || bytes[end] == b'.')
    {
        end += 1;
    }
    if end < 3 {
        return None;
    }
    let mut core_end = end;
    while core_end > 0 && bytes[core_end - 1] == b'.' {
        core_end -= 1;
    }
    let core = &s[..core_end];
    if !is_valid_ipv6_core(core) {
        return None;
    }
    // Check optional RFC 6874/4007 zone ID like `%en0` or `%eth0.1`.
    let mut final_end = core_end;
    if final_end < bytes.len() && bytes[final_end] == b'%' {
        let z_start = final_end + 1;
        let mut z_end = z_start;
        while z_end < bytes.len()
            && (bytes[z_end].is_ascii_alphanumeric() || matches!(bytes[z_end], b'_' | b'-' | b'.'))
        {
            z_end += 1;
        }
        if z_end > z_start {
            final_end = z_end;
        }
    }
    if final_end < bytes.len()
        && (bytes[final_end].is_ascii_alphanumeric() || bytes[final_end] == b':')
    {
        return None;
    }
    Some(final_end)
}

fn redact_jwts_and_ips(input: &str) -> String {
    let bytes = input.as_bytes();
    let mut out = String::with_capacity(input.len());
    let mut i = 0;

    while i < bytes.len() {
        let rest = &input[i..];

        // 1. JWT substring scan (word boundary on left).
        let prev_is_jwt = i > 0 && is_jwt_char(bytes[i - 1]);
        if !prev_is_jwt {
            if let Some(len) = match_jwt_prefix(rest) {
                out.push_str(REDACTED_VALUE);
                i += len;
                continue;
            }
        }

        // 2. IPv6 / IPv4-mapped IPv6 / zone-qualified IPv6 scan (run before IPv4).
        let prev_is_ipv6_char =
            i > 0 && (bytes[i - 1].is_ascii_alphanumeric() || bytes[i - 1] == b':');
        if !prev_is_ipv6_char && (bytes[i].is_ascii_hexdigit() || bytes[i] == b':') {
            if let Some(len) = match_ipv6_prefix(rest) {
                out.push_str(REDACTED_IP);
                i += len;
                continue;
            }
        }

        // 3. IPv4 substring scan (handles URLs, ports, brackets, CIDRs, key:ip).
        let prev_is_ipv4_char = i > 0 && (bytes[i - 1].is_ascii_digit() || bytes[i - 1] == b'.');
        if !prev_is_ipv4_char && bytes[i].is_ascii_digit() {
            if let Some(len) = match_ipv4_prefix(rest) {
                out.push_str(REDACTED_IP);
                i += len;
                continue;
            }
        }

        let ch = rest.chars().next().unwrap();
        out.push(ch);
        i += ch.len_utf8();
    }

    out
}

fn redact_diagnostics_text(input: &str) -> String {
    if input.is_empty() {
        return String::new();
    }
    let stage1 = redact_bearer_and_kv(input);
    redact_jwts_and_ips(&stage1)
}

fn redact_diagnostics_metadata(
    metadata: &std::collections::BTreeMap<String, String>,
) -> std::collections::BTreeMap<String, String> {
    metadata
        .iter()
        .map(|(k, v)| {
            let sanitized = if is_sensitive_diagnostics_key(k) {
                REDACTED_VALUE.to_string()
            } else {
                redact_diagnostics_text(v)
            };
            (k.clone(), sanitized)
        })
        .collect()
}

fn infer_log_category(event_type: &str) -> DiagnosticsLogCategory {
    if event_type.starts_with("audio_")
        || event_type == "transmit_mode_changed"
        || event_type.starts_with("loopback_")
        || event_type == "participant_audio_updated"
    {
        DiagnosticsLogCategory::Audio
    } else if event_type == "connected"
        || event_type == "disconnected"
        || event_type == "rpc_simulated"
    {
        DiagnosticsLogCategory::Transport
    } else if event_type.starts_with("mcp_") || event_type == "session_initialized" {
        DiagnosticsLogCategory::Mcp
    } else {
        DiagnosticsLogCategory::Session
    }
}

/// Snapshot of client session state exposed through `client_get_state` and `mumbo-client://state`.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct ClientDebugState {
    pub platform: String,
    pub server_url: Option<String>,
    pub connection_state: VoiceConnectionState,
    pub selected_channel_id: Option<String>,
    pub identity: Option<String>,
    pub is_muted: bool,
    pub is_deafened: bool,
    pub transmit_mode: String,
    pub is_transmitting: bool,
    pub channel_count: usize,
    pub participant_count: usize,
    pub chat_count: usize,
    pub bookmark_count: usize,
    pub event_count: usize,
}

/// Cached chat message exposed through `client_send_chat`, `client_list_chat`, and `mumbo-client://chat`.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct ClientChatMessage {
    pub id: u64,
    pub channel_id: String,
    pub sender: String,
    pub text: String,
    pub transport_mode: String,
    pub timestamp_ms: u64,
}

/// Per-participant local audio override (local mute & volume 0.0..=2.0).
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct ParticipantAudioOverride {
    pub local_muted: bool,
    pub local_volume: f64,
}

/// Audio device descriptor for debug bridge enumeration.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct AudioDeviceInfo {
    pub id: String,
    pub name: String,
    pub kind: String,
}

/// Saved server bookmark descriptor.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct ClientBookmark {
    pub id: String,
    pub name: String,
    pub base_url: String,
    pub identity: String,
    pub display_name: String,
}

/// Recorded participant RPC simulation entry.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct SimulatedRpcEvent {
    pub method: String,
    pub payload: String,
    pub source_identity: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub target_channel_id: Option<String>,
    pub timestamp_ms: u64,
}

/// Join parameters passed to [`ClientActionHandler::on_connect`].
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct ConnectParams {
    pub channel_id: String,
    pub room_name: String,
    pub url: String,
    pub token: String,
    pub identity: String,
    #[serde(default)]
    pub display_name: String,
}

/// Optional host hook allowing native UI shells (Linux GTK4 / Windows WinUI 3)
/// to observe or react to MCP-triggered debug actions.
pub trait ClientActionHandler: Send {
    fn on_select_channel(&mut self, _channel_id: &str) {}
    fn on_connect(&mut self, _params: &ConnectParams) {}
    fn on_disconnect(&mut self) {}
    fn on_audio_state(&mut self, _muted: bool, _deafened: bool) {}
    fn on_transmit_mode(&mut self, _mode: &str, _transmitting: bool) {}
    fn on_send_chat(&mut self, _msg: &ClientChatMessage) {}
    fn on_participant_audio(&mut self, _participant_id: &str, _muted: bool, _volume: f64) {}
    fn on_select_audio_device(&mut self, _kind: &str, _device_id: &str) {}
    fn on_rpc(&mut self, _rpc: &SimulatedRpcEvent) {}
}

/// Default no-op [`ClientActionHandler`] for headless CLI and offline tests.
#[derive(Debug, Default)]
pub struct NoopActionHandler;

impl ClientActionHandler for NoopActionHandler {}

/// Stateful MCP `2025-03-26` server implementing the canonical Mumbo client debug bridge.
pub struct ClientMcpServer {
    platform: String,
    server_url: Option<String>,
    connection_state: VoiceConnectionState,
    selected_channel_id: Option<String>,
    identity: Option<String>,
    is_muted: bool,
    is_deafened: bool,
    transmit_mode: String,
    is_transmitting: bool,
    channels: Vec<Channel>,
    participants: Vec<Participant>,
    chat_messages: Vec<ClientChatMessage>,
    participant_audio: std::collections::BTreeMap<String, ParticipantAudioOverride>,
    input_devices: Vec<AudioDeviceInfo>,
    output_devices: Vec<AudioDeviceInfo>,
    selected_input_device_id: Option<String>,
    selected_output_device_id: Option<String>,
    bookmarks: Vec<ClientBookmark>,
    rpc_history: Vec<SimulatedRpcEvent>,
    events: Vec<ClientDebugEvent>,
    diagnostics_logs: Vec<DiagnosticsLogEntry>,
    media_qos: Option<MediaQoSSnapshot>,
    audio_health: Option<AudioHealthSnapshot>,
    next_event_id: u64,
    next_diagnostics_log_id: u64,
    next_chat_id: u64,
    handler: Box<dyn ClientActionHandler>,
}

impl ClientMcpServer {
    /// Creates a new client MCP server for the given platform label (e.g., `"desktop"`, `"linux"`, `"windows"`).
    pub fn new(platform: impl Into<String>) -> Self {
        Self::with_handler(platform, Box::new(NoopActionHandler))
    }

    /// Creates a new client MCP server with a custom action observer hook.
    pub fn with_handler(
        platform: impl Into<String>,
        handler: Box<dyn ClientActionHandler>,
    ) -> Self {
        let mut s = Self {
            platform: platform.into(),
            server_url: None,
            connection_state: VoiceConnectionState::Disconnected,
            selected_channel_id: None,
            identity: None,
            is_muted: false,
            is_deafened: false,
            transmit_mode: "vad".to_string(),
            is_transmitting: false,
            channels: Vec::new(),
            participants: Vec::new(),
            chat_messages: Vec::new(),
            participant_audio: std::collections::BTreeMap::new(),
            input_devices: vec![
                AudioDeviceInfo {
                    id: "default-input".to_string(),
                    name: "System Default Microphone".to_string(),
                    kind: "input".to_string(),
                },
                AudioDeviceInfo {
                    id: "loopback-input".to_string(),
                    name: "Loopback Virtual Mic".to_string(),
                    kind: "input".to_string(),
                },
            ],
            output_devices: vec![
                AudioDeviceInfo {
                    id: "default-output".to_string(),
                    name: "System Default Speaker".to_string(),
                    kind: "output".to_string(),
                },
                AudioDeviceInfo {
                    id: "loopback-output".to_string(),
                    name: "Loopback Virtual Output".to_string(),
                    kind: "output".to_string(),
                },
            ],
            selected_input_device_id: Some("default-input".to_string()),
            selected_output_device_id: Some("default-output".to_string()),
            bookmarks: Vec::new(),
            rpc_history: Vec::new(),
            events: Vec::new(),
            diagnostics_logs: Vec::new(),
            media_qos: None,
            audio_health: None,
            next_event_id: 1,
            next_diagnostics_log_id: 1,
            next_chat_id: 1,
            handler,
        };
        s.record_event("mcp_initialized", "client MCP debug bridge created", None);
        s
    }

    /// Sets the advertised control-plane server URL for diagnostic state snapshots.
    pub fn set_server_url(&mut self, url: Option<String>) {
        self.server_url = url;
    }

    /// Updates the cached sanitized [`MediaQoSSnapshot`] served by `get_media_qos`
    /// and `mumbo-client://media-qos`.
    pub fn set_media_qos(&mut self, snapshot: Option<MediaQoSSnapshot>) {
        self.media_qos = snapshot;
    }

    /// Returns the currently cached [`MediaQoSSnapshot`], if available.
    pub fn media_qos(&self) -> Option<&MediaQoSSnapshot> {
        self.media_qos.as_ref()
    }

    /// Updates the cached sanitized [`AudioHealthSnapshot`] served by `get_audio_health`
    /// and `mumbo-client://audio-health`.
    pub fn set_audio_health(&mut self, snapshot: Option<AudioHealthSnapshot>) {
        self.audio_health = snapshot.map(sanitize_audio_health);
    }

    /// Returns the currently cached [`AudioHealthSnapshot`], if available.
    pub fn audio_health(&self) -> Option<&AudioHealthSnapshot> {
        self.audio_health.as_ref()
    }

    /// Appends a strictly redacted structured log record to the bounded diagnostics ring buffer.
    pub fn record_diagnostics_log(
        &mut self,
        level: DiagnosticsLogLevel,
        category: DiagnosticsLogCategory,
        message: &str,
        metadata: std::collections::BTreeMap<String, String>,
    ) -> DiagnosticsLogEntry {
        let entry = DiagnosticsLogEntry {
            sequence_id: self.next_diagnostics_log_id,
            timestamp: format_utc_rfc3339_millis(SystemTime::now()),
            level,
            category,
            message: redact_diagnostics_text(message),
            metadata: redact_diagnostics_metadata(&metadata),
        };
        self.next_diagnostics_log_id += 1;
        if self.diagnostics_logs.len() >= MAX_DIAGNOSTICS_LOG_CAPACITY {
            self.diagnostics_logs.remove(0);
        }
        self.diagnostics_logs.push(entry.clone());
        entry
    }

    fn audio_health_payload(&self) -> Value {
        if let Some(ref snap) = self.audio_health {
            json!({
                "available": true,
                "connection_state": self.connection_state,
                "watchdog": snap.watchdog,
                "latency": {
                    "input": snap.input_latency,
                    "output": snap.output_latency,
                },
                "updated_at": snap.updated_at,
            })
        } else {
            json!({
                "available": false,
                "connection_state": self.connection_state,
                "watchdog": AudioWatchdogSnapshot::default(),
                "latency": {
                    "input": AudioLatencyHistogramSnapshot::default(),
                    "output": AudioLatencyHistogramSnapshot::default(),
                },
                "updated_at": format_utc_rfc3339_millis(SystemTime::now()),
            })
        }
    }

    /// Returns a serializable snapshot of the current client debug state.
    pub fn state_snapshot(&self) -> ClientDebugState {
        ClientDebugState {
            platform: self.platform.clone(),
            server_url: self.server_url.clone(),
            connection_state: self.connection_state.clone(),
            selected_channel_id: self.selected_channel_id.clone(),
            identity: self.identity.clone(),
            is_muted: self.is_muted,
            is_deafened: self.is_deafened,
            transmit_mode: self.transmit_mode.clone(),
            is_transmitting: self.is_transmitting,
            channel_count: self.channels.len(),
            participant_count: self.participants.len(),
            chat_count: self.chat_messages.len(),
            bookmark_count: self.bookmarks.len(),
            event_count: self.events.len(),
        }
    }

    /// Appends a diagnostic event to the bounded ring buffer.
    pub fn record_event(&mut self, event_type: &str, summary: &str, data: Option<Value>) {
        let timestamp = format_utc_rfc3339_millis(SystemTime::now());
        let mut metadata = std::collections::BTreeMap::new();
        if let Some(Value::Object(ref map)) = data {
            for (k, v) in map {
                match v {
                    Value::String(s) => {
                        metadata.insert(k.clone(), s.clone());
                    }
                    Value::Number(n) => {
                        metadata.insert(k.clone(), n.to_string());
                    }
                    Value::Bool(b) => {
                        metadata.insert(k.clone(), b.to_string());
                    }
                    _ => {}
                }
            }
        }
        let ev = ClientDebugEvent {
            id: self.next_event_id,
            timestamp,
            event_type: event_type.to_string(),
            summary: summary.to_string(),
            data,
        };
        self.next_event_id += 1;
        if self.events.len() >= MAX_EVENT_LOG_CAPACITY {
            self.events.remove(0);
        }
        self.events.push(ev);
        let _ = self.record_diagnostics_log(
            DiagnosticsLogLevel::Info,
            infer_log_category(event_type),
            &format!("{event_type}: {summary}"),
            metadata,
        );
    }

    /// Processes a single JSON-RPC 2.0 request, notification, or batch JSON string.
    /// Returns `None` when the message is a notification that requires no response.
    pub fn handle_json(&mut self, raw: &str) -> Option<String> {
        let trimmed = raw.trim();
        if trimmed.is_empty() {
            return Some(error_response_json(
                Value::Null,
                ERR_PARSE_ERROR,
                "empty JSON-RPC payload",
            ));
        }

        let parsed: Value = match serde_json::from_str(trimmed) {
            Ok(v) => v,
            Err(err) => {
                return Some(error_response_json(
                    Value::Null,
                    ERR_PARSE_ERROR,
                    &format!("parse error: {err}"),
                ));
            }
        };

        if let Value::Array(batch) = parsed {
            if batch.is_empty() {
                return Some(error_response_json(
                    Value::Null,
                    ERR_INVALID_REQUEST,
                    "empty JSON-RPC batch",
                ));
            }
            let responses: Vec<Value> = batch
                .into_iter()
                .filter_map(|item| self.handle_value(item))
                .collect();
            if responses.is_empty() {
                return None;
            }
            return serde_json::to_string(&Value::Array(responses)).ok();
        }

        self.handle_value(parsed)
            .and_then(|v| serde_json::to_string(&v).ok())
    }

    /// Serves newline-delimited JSON-RPC 2.0 messages over stdio streams.
    pub fn serve_stdio<R: BufRead, W: Write>(
        &mut self,
        reader: R,
        mut writer: W,
    ) -> io::Result<()> {
        for line in reader.lines() {
            let line = line?;
            if line.trim().is_empty() {
                continue;
            }
            if let Some(response) = self.handle_json(&line) {
                writer.write_all(response.as_bytes())?;
                writer.write_all(b"\n")?;
                writer.flush()?;
            }
        }
        Ok(())
    }

    fn handle_value(&mut self, value: Value) -> Option<Value> {
        let Some(obj) = value.as_object() else {
            return Some(error_response_value(
                Value::Null,
                ERR_INVALID_REQUEST,
                "JSON-RPC request must be an object",
            ));
        };

        let id = obj.get("id").cloned();
        let is_notification = id.is_none();
        let reply_id = id.unwrap_or(Value::Null);

        let jsonrpc = obj.get("jsonrpc").and_then(Value::as_str).unwrap_or("");
        let method = obj.get("method").and_then(Value::as_str).unwrap_or("");
        if jsonrpc != JSONRPC_VERSION || method.is_empty() {
            if is_notification {
                return None;
            }
            return Some(error_response_value(
                reply_id,
                ERR_INVALID_REQUEST,
                "invalid JSON-RPC 2.0 request",
            ));
        }

        if method.starts_with("notifications/") || is_notification {
            return None;
        }

        let params = obj.get("params").cloned().unwrap_or(Value::Null);
        match self.dispatch(method, params) {
            Ok(result) => Some(json!({
                "jsonrpc": JSONRPC_VERSION,
                "id": reply_id,
                "result": result,
            })),
            Err((code, message)) => Some(error_response_value(reply_id, code, &message)),
        }
    }

    fn dispatch(&mut self, method: &str, params: Value) -> Result<Value, (i32, String)> {
        match method {
            "initialize" => Ok(json!({
                "protocolVersion": MCP_PROTOCOL_VERSION,
                "capabilities": {
                    "tools": {},
                    "resources": {},
                    "prompts": {}
                },
                "serverInfo": {
                    "name": "mumbo-client-debug-bridge",
                    "version": env!("CARGO_PKG_VERSION")
                },
                "instructions": "Use these tools to inspect and debug the Mumbo client session, channel tree, mock participants, audio mute/deafen state, and diagnostic events."
            })),
            "ping" => Ok(json!({})),
            "tools/list" => Ok(json!({ "tools": tool_definitions() })),
            "tools/call" => {
                let name = params.get("name").and_then(Value::as_str).ok_or_else(|| {
                    (ERR_INVALID_PARAMS, "tools/call requires 'name'".to_string())
                })?;
                let args = params
                    .get("arguments")
                    .cloned()
                    .unwrap_or_else(|| json!({}));
                self.call_tool(name, args)
            }
            "resources/list" => Ok(json!({ "resources": resource_definitions() })),
            "resources/read" => {
                let uri = params.get("uri").and_then(Value::as_str).ok_or_else(|| {
                    (
                        ERR_INVALID_PARAMS,
                        "resources/read requires 'uri'".to_string(),
                    )
                })?;
                let text = self.read_resource(uri)?;
                Ok(json!({
                    "contents": [{
                        "uri": uri,
                        "mimeType": "application/json",
                        "text": text
                    }]
                }))
            }
            "prompts/list" => Ok(json!({ "prompts": prompt_definitions() })),
            "prompts/get" => {
                let name = params.get("name").and_then(Value::as_str).ok_or_else(|| {
                    (
                        ERR_INVALID_PARAMS,
                        "prompts/get requires 'name'".to_string(),
                    )
                })?;
                let args = params
                    .get("arguments")
                    .cloned()
                    .unwrap_or_else(|| json!({}));
                get_prompt(name, &args)
            }
            _ => Err((ERR_METHOD_NOT_FOUND, format!("method not found: {method}"))),
        }
    }

    fn call_tool(&mut self, name: &str, args: Value) -> Result<Value, (i32, String)> {
        let outcome: Result<Value, String> = match name {
            "client_get_state" => {
                Ok(serde_json::to_value(self.state_snapshot()).unwrap_or(Value::Null))
            }

            "client_get_channel_tree" => {
                let tree = build_channel_tree(&self.channels);
                Ok(json!({
                    "channel_count": self.channels.len(),
                    "tree": tree
                }))
            }

            "client_select_channel" => {
                let channel_id = args
                    .get("channel_id")
                    .and_then(Value::as_str)
                    .map(str::trim)
                    .filter(|s| !s.is_empty());
                let Some(channel_id) = channel_id else {
                    return Ok(tool_error("channel_id is required"));
                };
                if !self.channels.is_empty() && !self.channels.iter().any(|c| c.id == channel_id) {
                    return Ok(tool_error(&format!("unknown channel_id: {channel_id}")));
                }
                self.selected_channel_id = Some(channel_id.to_string());
                self.handler.on_select_channel(channel_id);
                self.record_event(
                    "channel_selected",
                    channel_id,
                    Some(json!({ "channel_id": channel_id })),
                );
                Ok(json!({
                    "selected_channel_id": channel_id
                }))
            }

            "client_connect" => {
                let params: ConnectParams = match serde_json::from_value(args) {
                    Ok(p) => p,
                    Err(err) => {
                        return Ok(tool_error(&format!("invalid client_connect params: {err}")))
                    }
                };
                if params.channel_id.trim().is_empty()
                    || params.room_name.trim().is_empty()
                    || params.url.trim().is_empty()
                    || params.token.trim().is_empty()
                    || params.identity.trim().is_empty()
                {
                    return Ok(tool_error(
                        "channel_id, room_name, url, token, and identity must be non-empty",
                    ));
                }
                self.selected_channel_id = Some(params.channel_id.clone());
                self.identity = Some(params.identity.clone());
                self.connection_state = VoiceConnectionState::Connected {
                    room_name: params.room_name.clone(),
                };
                self.handler.on_connect(&params);
                // Never log raw JWT token in event logs.
                self.record_event(
                    "connected",
                    &params.room_name,
                    Some(json!({
                        "channel_id": params.channel_id,
                        "room_name": params.room_name,
                        "identity": params.identity,
                    })),
                );
                Ok(serde_json::to_value(self.state_snapshot()).unwrap_or(Value::Null))
            }

            "client_disconnect" => {
                self.connection_state = VoiceConnectionState::Disconnected;
                self.media_qos = None;
                self.audio_health = None;
                self.handler.on_disconnect();
                self.record_event("disconnected", "voice transport disconnected", None);
                Ok(serde_json::to_value(self.state_snapshot()).unwrap_or(Value::Null))
            }

            "client_set_audio_state" => {
                if let Some(deafened) = args.get("deafened").and_then(Value::as_bool) {
                    self.is_deafened = deafened;
                }
                if let Some(muted) = args.get("muted").and_then(Value::as_bool) {
                    self.is_muted = muted;
                }
                if self.is_deafened {
                    self.is_muted = true;
                }
                self.handler.on_audio_state(self.is_muted, self.is_deafened);
                self.record_event(
                    "audio_state_changed",
                    "updated mute/deafen state",
                    Some(json!({
                        "is_muted": self.is_muted,
                        "is_deafened": self.is_deafened,
                    })),
                );
                Ok(json!({
                    "is_muted": self.is_muted,
                    "is_deafened": self.is_deafened,
                }))
            }

            "client_list_participants" => {
                let filter = args.get("channel_id").and_then(Value::as_str);
                let items: Vec<&Participant> = match filter {
                    Some(cid) if !cid.trim().is_empty() => self
                        .participants
                        .iter()
                        .filter(|p| p.channel_id == cid)
                        .collect(),
                    _ => self.participants.iter().collect(),
                };
                Ok(json!({
                    "count": items.len(),
                    "participants": items,
                }))
            }

            "client_list_events" => {
                let limit = args
                    .get("limit")
                    .and_then(Value::as_u64)
                    .map(|n| n as usize)
                    .unwrap_or(DEFAULT_EVENT_LIMIT)
                    .clamp(1, MAX_EVENT_LOG_CAPACITY);
                let start = self.events.len().saturating_sub(limit);
                let slice = &self.events[start..];
                Ok(json!({
                    "count": slice.len(),
                    "events": slice,
                }))
            }

            "client_sync_channels" => {
                let Some(raw_channels) = args.get("channels") else {
                    return Ok(tool_error("channels array is required"));
                };
                let parsed_channels: Vec<Channel> =
                    match serde_json::from_value(raw_channels.clone()) {
                        Ok(list) => list,
                        Err(err) => {
                            return Ok(tool_error(&format!("invalid channels payload: {err}")));
                        }
                    };
                let count = parsed_channels.len();
                self.channels = parsed_channels;
                self.record_event(
                    "channels_synced",
                    &format!("synced {count} channels"),
                    Some(json!({ "channel_count": count })),
                );
                Ok(json!({
                    "synced": true,
                    "channel_count": count,
                    "tree": build_channel_tree(&self.channels),
                }))
            }

            "client_simulate_participant" => {
                let action = args
                    .get("action")
                    .and_then(Value::as_str)
                    .unwrap_or("")
                    .trim();
                let id = args.get("id").and_then(Value::as_str).unwrap_or("").trim();
                if id.is_empty() {
                    return Ok(tool_error("id is required"));
                }
                match action {
                    "remove" => {
                        let before = self.participants.len();
                        self.participants.retain(|p| p.id != id);
                        let removed = before != self.participants.len();
                        self.record_event(
                            "participant_removed",
                            id,
                            Some(json!({ "id": id, "removed": removed })),
                        );
                        Ok(json!({
                            "action": "remove",
                            "id": id,
                            "removed": removed,
                            "participant_count": self.participants.len(),
                        }))
                    }
                    "upsert" => {
                        let display_name = args
                            .get("display_name")
                            .and_then(Value::as_str)
                            .filter(|s| !s.trim().is_empty())
                            .unwrap_or(id)
                            .to_string();
                        let channel_id = args
                            .get("channel_id")
                            .and_then(Value::as_str)
                            .filter(|s| !s.trim().is_empty())
                            .map(str::to_string)
                            .or_else(|| self.selected_channel_id.clone())
                            .unwrap_or_else(|| "root".to_string());
                        let is_muted = args
                            .get("is_muted")
                            .and_then(Value::as_bool)
                            .unwrap_or(false);
                        let is_deafened = args
                            .get("is_deafened")
                            .and_then(Value::as_bool)
                            .unwrap_or(false);
                        let talking_state = match args.get("talking_state").and_then(Value::as_str)
                        {
                            Some("talking") => TalkingState::Talking,
                            _ => TalkingState::Passive,
                        };
                        let participant = Participant {
                            id: id.to_string(),
                            display_name,
                            channel_id,
                            is_muted: is_muted || is_deafened,
                            is_deafened,
                            talking_state,
                        };
                        if let Some(existing) = self.participants.iter_mut().find(|p| p.id == id) {
                            *existing = participant.clone();
                        } else {
                            self.participants.push(participant.clone());
                        }
                        self.record_event(
                            "participant_upserted",
                            id,
                            Some(json!({ "id": id, "channel_id": participant.channel_id })),
                        );
                        Ok(json!({
                            "action": "upsert",
                            "participant": participant,
                            "participant_count": self.participants.len(),
                        }))
                    }
                    _ => return Ok(tool_error("action must be 'upsert' or 'remove'")),
                }
            }

            "get_media_qos" => Ok(json!({
                "available": self.media_qos.is_some(),
                "connection_state": self.connection_state,
                "qos": self.media_qos,
            })),

            "get_audio_health" => Ok(self.audio_health_payload()),

            "query_diagnostics_logs" => {
                let min_level = match args.get("level").and_then(Value::as_str) {
                    Some(raw) if !raw.trim().is_empty() => match DiagnosticsLogLevel::parse(raw) {
                        Some(l) => Some(l),
                        None => {
                            return Ok(tool_error(
                                "invalid level: expected one of verbose, debug, info, warning, error",
                            ));
                        }
                    },
                    _ => None,
                };
                let category = match args.get("category").and_then(Value::as_str) {
                    Some(raw) if !raw.trim().is_empty() => {
                        match DiagnosticsLogCategory::parse(raw) {
                            Some(c) => Some(c),
                            None => {
                                return Ok(tool_error(
                                    "invalid category: expected one of session, transport, audio, rack, network, ui, mcp, security",
                                ));
                            }
                        }
                    }
                    _ => None,
                };
                let limit = args
                    .get("limit")
                    .and_then(Value::as_u64)
                    .map(|n| n as usize)
                    .unwrap_or(DEFAULT_EVENT_LIMIT)
                    .clamp(1, MAX_EVENT_LOG_CAPACITY);
                let matched: Vec<DiagnosticsLogEntry> = self
                    .diagnostics_logs
                    .iter()
                    .filter(|entry| {
                        if let Some(min) = min_level {
                            if entry.level < min {
                                return false;
                            }
                        }
                        if let Some(cat) = category {
                            if entry.category != cat {
                                return false;
                            }
                        }
                        true
                    })
                    .cloned()
                    .collect();
                let start = matched.len().saturating_sub(limit);
                let entries: Vec<DiagnosticsLogEntry> = matched[start..]
                    .iter()
                    .map(|entry| DiagnosticsLogEntry {
                        sequence_id: entry.sequence_id,
                        timestamp: entry.timestamp.clone(),
                        level: entry.level,
                        category: entry.category,
                        message: redact_diagnostics_text(&entry.message),
                        metadata: redact_diagnostics_metadata(&entry.metadata),
                    })
                    .collect();
                Ok(json!({
                    "count": entries.len(),
                    "total_buffered": self.diagnostics_logs.len(),
                    "filters": {
                        "level": min_level.map(DiagnosticsLogLevel::as_str),
                        "category": category.map(DiagnosticsLogCategory::as_str),
                        "limit": limit,
                    },
                    "entries": entries,
                }))
            }

            "client_set_transmit_mode" => {
                let mode = args
                    .get("transmit_mode")
                    .and_then(Value::as_str)
                    .map(str::trim)
                    .unwrap_or("");
                if mode != "vad" && mode != "ptt" {
                    return Ok(tool_error("transmit_mode must be 'vad' or 'ptt'"));
                }
                self.transmit_mode = mode.to_string();
                if let Some(tx) = args.get("transmitting").and_then(Value::as_bool) {
                    self.is_transmitting = tx;
                } else if mode == "vad" {
                    self.is_transmitting = false;
                }
                self.handler
                    .on_transmit_mode(&self.transmit_mode, self.is_transmitting);
                self.record_event(
                    "transmit_mode_changed",
                    &self.transmit_mode.clone(),
                    Some(json!({
                        "transmit_mode": self.transmit_mode,
                        "is_transmitting": self.is_transmitting,
                    })),
                );
                Ok(json!({
                    "transmit_mode": self.transmit_mode,
                    "is_transmitting": self.is_transmitting,
                }))
            }

            "client_send_chat" => {
                let text = args
                    .get("text")
                    .and_then(Value::as_str)
                    .map(str::trim)
                    .unwrap_or("");
                if text.is_empty() {
                    return Ok(tool_error("text is required"));
                }
                let channel_id = args
                    .get("channel_id")
                    .and_then(Value::as_str)
                    .map(str::trim)
                    .filter(|s| !s.is_empty())
                    .map(str::to_string)
                    .or_else(|| self.selected_channel_id.clone())
                    .unwrap_or_else(|| "root".to_string());
                let sender = args
                    .get("sender")
                    .and_then(Value::as_str)
                    .map(str::trim)
                    .filter(|s| !s.is_empty())
                    .map(str::to_string)
                    .or_else(|| self.identity.clone())
                    .unwrap_or_else(|| "local-user".to_string());
                let transport_mode = args
                    .get("transport_mode")
                    .and_then(Value::as_str)
                    .map(str::trim)
                    .filter(|s| !s.is_empty())
                    .unwrap_or("text_stream");
                if transport_mode != "text_stream" && transport_mode != "legacy" {
                    return Ok(tool_error(
                        "transport_mode must be 'text_stream' or 'legacy'",
                    ));
                }
                let timestamp_ms = SystemTime::now()
                    .duration_since(UNIX_EPOCH)
                    .map(|d| d.as_millis() as u64)
                    .unwrap_or(0);
                let msg = ClientChatMessage {
                    id: self.next_chat_id,
                    channel_id,
                    sender,
                    text: text.to_string(),
                    transport_mode: transport_mode.to_string(),
                    timestamp_ms,
                };
                self.next_chat_id += 1;
                if self.chat_messages.len() >= MAX_CHAT_HISTORY {
                    self.chat_messages.remove(0);
                }
                self.chat_messages.push(msg.clone());
                self.handler.on_send_chat(&msg);
                self.record_event(
                    "chat_sent",
                    &msg.channel_id.clone(),
                    Some(json!({
                        "channel_id": msg.channel_id,
                        "transport_mode": msg.transport_mode,
                        "message_id": msg.id,
                    })),
                );
                Ok(serde_json::to_value(msg).unwrap_or(Value::Null))
            }

            "client_list_chat" => {
                let channel_filter = args
                    .get("channel_id")
                    .and_then(Value::as_str)
                    .map(str::trim)
                    .filter(|s| !s.is_empty());
                let limit = args
                    .get("limit")
                    .and_then(Value::as_u64)
                    .map(|n| n as usize)
                    .unwrap_or(DEFAULT_EVENT_LIMIT)
                    .clamp(1, MAX_CHAT_HISTORY);
                let filtered: Vec<&ClientChatMessage> = match channel_filter {
                    Some(cid) => self
                        .chat_messages
                        .iter()
                        .filter(|m| m.channel_id == cid)
                        .collect(),
                    None => self.chat_messages.iter().collect(),
                };
                let start = filtered.len().saturating_sub(limit);
                let items = &filtered[start..];
                Ok(json!({
                    "count": items.len(),
                    "messages": items,
                }))
            }

            "client_set_participant_audio" => {
                let participant_id = args
                    .get("participant_id")
                    .and_then(Value::as_str)
                    .map(str::trim)
                    .unwrap_or("");
                if participant_id.is_empty() {
                    return Ok(tool_error("participant_id is required"));
                }
                let entry = self
                    .participant_audio
                    .entry(participant_id.to_string())
                    .or_insert(ParticipantAudioOverride {
                        local_muted: false,
                        local_volume: 1.0,
                    });
                if let Some(m) = args.get("local_muted").and_then(Value::as_bool) {
                    entry.local_muted = m;
                }
                if let Some(v) = args.get("local_volume").and_then(Value::as_f64) {
                    entry.local_volume = v.clamp(0.0, 2.0);
                }
                let updated = entry.clone();
                self.handler.on_participant_audio(
                    participant_id,
                    updated.local_muted,
                    updated.local_volume,
                );
                self.record_event(
                    "participant_audio_updated",
                    participant_id,
                    Some(json!({
                        "participant_id": participant_id,
                        "local_muted": updated.local_muted,
                        "local_volume": updated.local_volume,
                    })),
                );
                Ok(json!({
                    "participant_id": participant_id,
                    "local_muted": updated.local_muted,
                    "local_volume": updated.local_volume,
                }))
            }

            "client_list_audio_devices" => Ok(json!({
                "input_devices": self.input_devices,
                "output_devices": self.output_devices,
                "selected_input_device_id": self.selected_input_device_id,
                "selected_output_device_id": self.selected_output_device_id,
            })),

            "client_select_audio_device" => {
                let kind = args
                    .get("kind")
                    .and_then(Value::as_str)
                    .map(str::trim)
                    .unwrap_or("");
                let device_id = args
                    .get("device_id")
                    .and_then(Value::as_str)
                    .map(str::trim)
                    .unwrap_or("");
                if device_id.is_empty() {
                    return Ok(tool_error("device_id is required"));
                }
                match kind {
                    "input" => {
                        if !self.input_devices.iter().any(|d| d.id == device_id) {
                            return Ok(tool_error("unknown input device_id"));
                        }
                        self.selected_input_device_id = Some(device_id.to_string());
                    }
                    "output" => {
                        if !self.output_devices.iter().any(|d| d.id == device_id) {
                            return Ok(tool_error("unknown output device_id"));
                        }
                        self.selected_output_device_id = Some(device_id.to_string());
                    }
                    _ => return Ok(tool_error("kind must be 'input' or 'output'")),
                }
                self.handler.on_select_audio_device(kind, device_id);
                self.record_event(
                    "audio_device_selected",
                    device_id,
                    Some(json!({ "kind": kind, "device_id": device_id })),
                );
                Ok(json!({
                    "kind": kind,
                    "selected_device_id": device_id,
                }))
            }

            "client_manage_bookmarks" => {
                let action = args
                    .get("action")
                    .and_then(Value::as_str)
                    .map(str::trim)
                    .unwrap_or("");
                match action {
                    "list" => Ok(json!({
                        "count": self.bookmarks.len(),
                        "bookmarks": self.bookmarks,
                    })),
                    "add" => {
                        let base_url = args
                            .get("base_url")
                            .and_then(Value::as_str)
                            .map(str::trim)
                            .unwrap_or("");
                        let identity = args
                            .get("identity")
                            .and_then(Value::as_str)
                            .map(str::trim)
                            .unwrap_or("");
                        if base_url.is_empty() || identity.is_empty() {
                            return Ok(tool_error(
                                "base_url and identity are required for action='add'",
                            ));
                        }
                        let id = args
                            .get("id")
                            .and_then(Value::as_str)
                            .map(str::trim)
                            .filter(|s| !s.is_empty())
                            .map(str::to_string)
                            .unwrap_or_else(|| format!("bm-{}", self.bookmarks.len() + 1));
                        let name = args
                            .get("name")
                            .and_then(Value::as_str)
                            .map(str::trim)
                            .filter(|s| !s.is_empty())
                            .unwrap_or(base_url)
                            .to_string();
                        let display_name = args
                            .get("display_name")
                            .and_then(Value::as_str)
                            .map(str::trim)
                            .filter(|s| !s.is_empty())
                            .unwrap_or(identity)
                            .to_string();
                        let bm = ClientBookmark {
                            id: id.clone(),
                            name,
                            base_url: base_url.to_string(),
                            identity: identity.to_string(),
                            display_name,
                        };
                        if let Some(existing) = self.bookmarks.iter_mut().find(|b| b.id == id) {
                            *existing = bm.clone();
                        } else {
                            self.bookmarks.push(bm.clone());
                        }
                        Ok(json!({
                            "bookmark": bm,
                            "count": self.bookmarks.len(),
                        }))
                    }
                    "remove" => {
                        let id = args
                            .get("id")
                            .and_then(Value::as_str)
                            .map(str::trim)
                            .unwrap_or("");
                        if id.is_empty() {
                            return Ok(tool_error("id is required for action='remove'"));
                        }
                        let before = self.bookmarks.len();
                        self.bookmarks.retain(|b| b.id != id);
                        Ok(json!({
                            "removed": self.bookmarks.len() != before,
                            "id": id,
                            "count": self.bookmarks.len(),
                        }))
                    }
                    _ => return Ok(tool_error("action must be 'list', 'add', or 'remove'")),
                }
            }

            "client_simulate_rpc" => {
                let method = args
                    .get("method")
                    .and_then(Value::as_str)
                    .map(str::trim)
                    .unwrap_or("");
                let payload = args.get("payload").and_then(Value::as_str).unwrap_or("");
                if method.starts_with(RESERVED_LK_RPC_PREFIX) {
                    return Ok(tool_error("reserved lk.rpc prefix is forbidden"));
                }
                if !method.starts_with(MUMBO_RPC_PREFIX) || method.len() <= MUMBO_RPC_PREFIX.len() {
                    return Ok(tool_error("method must start with 'mumbo.rpc.'"));
                }
                let source_identity = args
                    .get("source_identity")
                    .and_then(Value::as_str)
                    .map(str::trim)
                    .filter(|s| !s.is_empty())
                    .unwrap_or("server")
                    .to_string();
                let target_channel_id = args
                    .get("target_channel_id")
                    .and_then(Value::as_str)
                    .map(str::trim)
                    .filter(|s| !s.is_empty())
                    .map(str::to_string);
                if let Some(ref target) = target_channel_id {
                    self.selected_channel_id = Some(target.clone());
                }
                let timestamp_ms = SystemTime::now()
                    .duration_since(UNIX_EPOCH)
                    .map(|d| d.as_millis() as u64)
                    .unwrap_or(0);
                let rpc = SimulatedRpcEvent {
                    method: method.to_string(),
                    payload: payload.to_string(),
                    source_identity,
                    target_channel_id,
                    timestamp_ms,
                };
                if self.rpc_history.len() >= MAX_EVENT_LOG_CAPACITY {
                    self.rpc_history.remove(0);
                }
                self.rpc_history.push(rpc.clone());
                self.handler.on_rpc(&rpc);
                self.record_event(
                    "rpc_simulated",
                    method,
                    Some(json!({ "method": method, "source_identity": rpc.source_identity })),
                );
                Ok(json!({
                    "accepted": true,
                    "method": rpc.method,
                    "selected_channel_id": self.selected_channel_id,
                }))
            }

            _ => return Err((ERR_METHOD_NOT_FOUND, format!("unknown tool: {name}"))),
        };

        Ok(match outcome {
            Ok(payload) => tool_json_result(payload),
            Err(msg) => tool_error(&msg),
        })
    }

    fn read_resource(&self, uri: &str) -> Result<String, (i32, String)> {
        let value = match uri {
            "mumbo-client://state" => {
                serde_json::to_value(self.state_snapshot()).unwrap_or(Value::Null)
            }
            "mumbo-client://channels" => json!({
                "channels": self.channels,
                "tree": build_channel_tree(&self.channels),
            }),
            "mumbo-client://participants" => json!({
                "count": self.participants.len(),
                "participants": self.participants,
            }),
            "mumbo-client://events" => json!({
                "count": self.events.len(),
                "events": self.events,
            }),
            "mumbo-client://media-qos" => json!({
                "available": self.media_qos.is_some(),
                "connection_state": self.connection_state,
                "qos": self.media_qos,
            }),
            "mumbo-client://chat" => json!({
                "count": self.chat_messages.len(),
                "messages": self.chat_messages,
            }),
            "mumbo-client://audio" => json!({
                "transmit_mode": self.transmit_mode,
                "is_transmitting": self.is_transmitting,
                "input_devices": self.input_devices,
                "output_devices": self.output_devices,
                "selected_input_device_id": self.selected_input_device_id,
                "selected_output_device_id": self.selected_output_device_id,
                "participant_audio": self.participant_audio,
            }),
            "mumbo-client://audio-health" => self.audio_health_payload(),
            _ => return Err((ERR_INVALID_PARAMS, format!("unknown resource: {uri}"))),
        };
        serde_json::to_string_pretty(&value)
            .map_err(|err| (ERR_INTERNAL_ERROR, format!("serialize resource: {err}")))
    }
}

fn tool_json_result(payload: Value) -> Value {
    let text = serde_json::to_string_pretty(&payload).unwrap_or_else(|_| payload.to_string());
    json!({
        "content": [{ "type": "text", "text": text }],
        "structuredContent": payload
    })
}

fn tool_error(message: &str) -> Value {
    json!({
        "content": [{ "type": "text", "text": message }],
        "isError": true
    })
}

fn error_response_value(id: Value, code: i32, message: &str) -> Value {
    json!({
        "jsonrpc": JSONRPC_VERSION,
        "id": id,
        "error": {
            "code": code,
            "message": message
        }
    })
}

fn error_response_json(id: Value, code: i32, message: &str) -> String {
    serde_json::to_string(&error_response_value(id, code, message)).unwrap_or_else(|_| {
        r#"{"jsonrpc":"2.0","id":null,"error":{"code":-32603,"message":"internal error"}}"#
            .to_string()
    })
}

fn tool_definitions() -> Value {
    json!([
        {
            "name": "client_get_state",
            "description": "Return a snapshot of platform, server URL, connection state, selected channel, identity, mute/deafen flags, and counts.",
            "inputSchema": { "type": "object", "additionalProperties": false, "properties": {} }
        },
        {
            "name": "client_get_channel_tree",
            "description": "Return the hierarchical channel tree built from the client's cached channels.",
            "inputSchema": { "type": "object", "additionalProperties": false, "properties": {} }
        },
        {
            "name": "client_select_channel",
            "description": "Select a channel in the client state by channel_id. Returns isError=true when channels are synced and do not contain channel_id; when zero channels are synced, any non-empty channel_id is accepted.",
            "inputSchema": {
                "type": "object",
                "additionalProperties": false,
                "required": ["channel_id"],
                "properties": { "channel_id": { "type": "string", "minLength": 1 } }
            }
        },
        {
            "name": "client_connect",
            "description": "Connect the client's voice transport using explicit join token parameters.",
            "inputSchema": {
                "type": "object",
                "additionalProperties": false,
                "required": ["channel_id", "room_name", "url", "token", "identity"],
                "properties": {
                    "channel_id": { "type": "string", "minLength": 1 },
                    "room_name": { "type": "string", "minLength": 1 },
                    "url": { "type": "string", "minLength": 1 },
                    "token": { "type": "string", "minLength": 1 },
                    "identity": { "type": "string", "minLength": 1 },
                    "display_name": { "type": "string" }
                }
            }
        },
        {
            "name": "client_disconnect",
            "description": "Disconnect the client's active voice transport session.",
            "inputSchema": { "type": "object", "additionalProperties": false, "properties": {} }
        },
        {
            "name": "client_set_audio_state",
            "description": "Update mute and/or deafen state (enforcing deafened=true implies muted=true).",
            "inputSchema": {
                "type": "object",
                "additionalProperties": false,
                "properties": {
                    "muted": { "type": "boolean" },
                    "deafened": { "type": "boolean" }
                }
            }
        },
        {
            "name": "client_list_participants",
            "description": "List participants currently tracked by the client, optionally filtered by channel_id.",
            "inputSchema": {
                "type": "object",
                "additionalProperties": false,
                "properties": { "channel_id": { "type": "string" } }
            }
        },
        {
            "name": "client_list_events",
            "description": "Read recent client debug events.",
            "inputSchema": {
                "type": "object",
                "additionalProperties": false,
                "properties": {
                    "limit": { "type": "integer", "minimum": 1, "maximum": 256, "default": 50 }
                }
            }
        },
        {
            "name": "client_sync_channels",
            "description": "Replace the client's cached channel list for offline UI and tree debugging.",
            "inputSchema": {
                "type": "object",
                "additionalProperties": false,
                "required": ["channels"],
                "properties": {
                    "channels": {
                        "type": "array",
                        "items": {
                            "type": "object",
                            "required": ["id", "name", "room_name"],
                            "properties": {
                                "id": { "type": "string" },
                                "parent_id": { "type": ["string", "null"] },
                                "name": { "type": "string" },
                                "description": { "type": "string" },
                                "position": { "type": "integer" },
                                "max_users": { "type": "integer" },
                                "room_name": { "type": "string" },
                                "created_at": { "type": "string" }
                            }
                        }
                    }
                }
            }
        },
        {
            "name": "client_simulate_participant",
            "description": "Upsert or remove a mock participant for offline UI, speaking indicator, and presence debugging.",
            "inputSchema": {
                "type": "object",
                "additionalProperties": false,
                "required": ["action", "id"],
                "properties": {
                    "action": { "type": "string", "enum": ["upsert", "remove"] },
                    "id": { "type": "string", "minLength": 1 },
                    "display_name": { "type": "string" },
                    "channel_id": { "type": "string" },
                    "is_muted": { "type": "boolean" },
                    "is_deafened": { "type": "boolean" },
                    "talking_state": { "type": "string", "enum": ["passive", "talking"] }
                }
            }
        },
        {
            "name": "get_media_qos",
            "description": "Read the client's standardized MediaQoSSnapshot (connection quality, RTT, jitter, packet loss ratio, bitrate, audio codec, transport type, ICE state, updated_at). Read-only, loopback/debug-only, and strictly redacted: never exposes candidate IPs, TURN credentials, or room JWTs.",
            "inputSchema": { "type": "object", "additionalProperties": false, "properties": {} }
        },
        {
            "name": "client_set_transmit_mode",
            "description": "Set transmit mode ('vad' or 'ptt') and optional PTT transmitting state.",
            "inputSchema": {
                "type": "object",
                "additionalProperties": false,
                "required": ["transmit_mode"],
                "properties": {
                    "transmit_mode": { "type": "string", "enum": ["vad", "ptt"] },
                    "transmitting": { "type": "boolean" }
                }
            }
        },
        {
            "name": "client_send_chat",
            "description": "Send a text chat message over mumbo.text.chat or legacy transport mode.",
            "inputSchema": {
                "type": "object",
                "additionalProperties": false,
                "required": ["text"],
                "properties": {
                    "channel_id": { "type": "string" },
                    "text": { "type": "string" },
                    "sender": { "type": "string" },
                    "transport_mode": { "type": "string", "enum": ["text_stream", "legacy"] }
                }
            }
        },
        {
            "name": "client_list_chat",
            "description": "List cached chat messages optionally filtered by channel_id and limit.",
            "inputSchema": {
                "type": "object",
                "additionalProperties": false,
                "properties": {
                    "channel_id": { "type": "string" },
                    "limit": { "type": "integer", "minimum": 1, "maximum": 256 }
                }
            }
        },
        {
            "name": "client_set_participant_audio",
            "description": "Configure local mute and/or local volume (clamped 0.0..2.0) for a participant.",
            "inputSchema": {
                "type": "object",
                "additionalProperties": false,
                "required": ["participant_id"],
                "properties": {
                    "participant_id": { "type": "string" },
                    "local_muted": { "type": "boolean" },
                    "local_volume": { "type": "number", "minimum": 0.0, "maximum": 2.0 }
                }
            }
        },
        {
            "name": "client_list_audio_devices",
            "description": "List available audio input/output devices and currently selected device IDs.",
            "inputSchema": { "type": "object", "additionalProperties": false, "properties": {} }
        },
        {
            "name": "client_select_audio_device",
            "description": "Select active input or output audio device by device_id.",
            "inputSchema": {
                "type": "object",
                "additionalProperties": false,
                "required": ["kind", "device_id"],
                "properties": {
                    "kind": { "type": "string", "enum": ["input", "output"] },
                    "device_id": { "type": "string" }
                }
            }
        },
        {
            "name": "client_manage_bookmarks",
            "description": "List, add, or remove saved server bookmarks.",
            "inputSchema": {
                "type": "object",
                "additionalProperties": false,
                "required": ["action"],
                "properties": {
                    "action": { "type": "string", "enum": ["list", "add", "remove"] },
                    "id": { "type": "string" },
                    "name": { "type": "string" },
                    "base_url": { "type": "string" },
                    "identity": { "type": "string" },
                    "display_name": { "type": "string" }
                }
            }
        },
        {
            "name": "client_simulate_rpc",
            "description": "Simulate a participant RPC call (requires mumbo.rpc.* prefix; rejects reserved lk.rpc* prefix).",
            "inputSchema": {
                "type": "object",
                "additionalProperties": false,
                "required": ["method", "payload"],
                "properties": {
                    "method": { "type": "string" },
                    "payload": { "type": "string" },
                    "source_identity": { "type": "string" },
                    "target_channel_id": { "type": "string" }
                }
            }
        },
        {
            "name": "get_audio_health",
            "description": "Read the client's strictly redacted audio health snapshot (5s watchdog stall state, recovery backoff status, and bidirectional input/output callback latency histogram with P95/P99 microseconds). Read-only, loopback/debug-only, and strictly redacted: never exposes raw IPs, JWTs, passwords, secrets, or audio samples.",
            "inputSchema": { "type": "object", "additionalProperties": false, "properties": {} }
        },
        {
            "name": "query_diagnostics_logs",
            "description": "Query the client's bounded, strictly redacted structured diagnostics log ring buffer. Supports filtering by minimum level, category, and limit (clamped 1..256, default 50). Never exposes raw IPs, JWTs, passwords, secrets, Bearer tokens, or audio samples.",
            "inputSchema": {
                "type": "object",
                "additionalProperties": false,
                "properties": {
                    "level": { "type": "string", "enum": ["verbose", "debug", "info", "warning", "error"] },
                    "category": { "type": "string", "enum": ["session", "transport", "audio", "rack", "network", "ui", "mcp", "security"] },
                    "limit": { "type": "integer", "minimum": 1, "maximum": 256, "default": 50 }
                }
            }
        }
    ])
}

fn resource_definitions() -> Value {
    json!([
        { "uri": "mumbo-client://state", "name": "Client Session State", "mimeType": "application/json" },
        { "uri": "mumbo-client://channels", "name": "Client Channel Tree", "mimeType": "application/json" },
        { "uri": "mumbo-client://participants", "name": "Client Participants", "mimeType": "application/json" },
        { "uri": "mumbo-client://events", "name": "Client Debug Events", "mimeType": "application/json" },
        {
            "uri": "mumbo-client://media-qos",
            "name": "Client Media QoS",
            "mimeType": "application/json",
            "description": "Aggregated client media QoS snapshot without candidate IPs, TURN credentials, or room JWTs."
        },
        { "uri": "mumbo-client://chat", "name": "Client Chat Messages", "mimeType": "application/json" },
        { "uri": "mumbo-client://audio", "name": "Client Audio Devices & Mode", "mimeType": "application/json" },
        {
            "uri": "mumbo-client://audio-health",
            "name": "Client Audio Health",
            "mimeType": "application/json",
            "description": "Redacted 5s audio watchdog state and bidirectional P95/P99 callback latency histogram without raw IPs, JWTs, passwords, secrets, or audio samples."
        }
    ])
}

fn prompt_definitions() -> Value {
    json!([
        {
            "name": "diagnose_client_session",
            "description": "Inspect client connection state, audio mute/deafen state, participants, and recent events.",
            "arguments": []
        },
        {
            "name": "verify_channel_tree_ui",
            "description": "Validate channel tree hierarchy, sorting, and mock participant rendering offline.",
            "arguments": [
                { "name": "channel_id", "description": "Optional channel ID to focus on.", "required": false }
            ]
        }
    ])
}

fn get_prompt(name: &str, args: &Value) -> Result<Value, (i32, String)> {
    match name {
        "diagnose_client_session" => Ok(json!({
            "description": "Diagnose the current Mumbo client session.",
            "messages": [{
                "role": "user",
                "content": {
                    "type": "text",
                    "text": "Call client_get_state, client_list_participants, and client_list_events. Summarize connection health, mute/deafen state, active channel, and any unexpected transitions."
                }
            }]
        })),
        "verify_channel_tree_ui" => {
            let channel_id = args
                .get("channel_id")
                .and_then(Value::as_str)
                .filter(|s| !s.trim().is_empty())
                .unwrap_or("root");
            Ok(json!({
                "description": "Verify channel tree hierarchy and participant UI offline.",
                "messages": [{
                    "role": "user",
                    "content": {
                        "type": "text",
                        "text": format!("Call client_get_channel_tree, client_select_channel(channel_id=\"{channel_id}\"), client_simulate_participant to add a talking mock user in \"{channel_id}\", and verify client_list_participants reflects the update cleanly.")
                    }
                }]
            }))
        }
        _ => Err((ERR_INVALID_PARAMS, format!("unknown prompt: {name}"))),
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn rpc(server: &mut ClientMcpServer, body: Value) -> Option<Value> {
        let out = server.handle_json(&body.to_string())?;
        Some(serde_json::from_str(&out).expect("valid JSON-RPC response"))
    }

    #[test]
    fn handles_full_client_mcp_lifecycle() {
        let mut srv = ClientMcpServer::new("desktop");

        let init = rpc(
            &mut srv,
            json!({ "jsonrpc": "2.0", "id": 1, "method": "initialize", "params": {} }),
        )
        .expect("initialize response");
        assert_eq!(init["result"]["protocolVersion"], MCP_PROTOCOL_VERSION);

        // Notifications return no response.
        assert!(rpc(
            &mut srv,
            json!({ "jsonrpc": "2.0", "method": "notifications/initialized" })
        )
        .is_none());

        let tools = rpc(
            &mut srv,
            json!({ "jsonrpc": "2.0", "id": 2, "method": "tools/list" }),
        )
        .expect("tools/list");
        assert_eq!(tools["result"]["tools"].as_array().unwrap().len(), 21);

        // Disconnected get_media_qos reports unavailable with null payload.
        let qos_empty = rpc(
            &mut srv,
            json!({
                "jsonrpc": "2.0",
                "id": 20,
                "method": "tools/call",
                "params": { "name": "get_media_qos", "arguments": {} }
            }),
        )
        .unwrap();
        assert_eq!(qos_empty["result"]["structuredContent"]["available"], false);
        assert!(qos_empty["result"]["structuredContent"]["qos"].is_null());

        // Sync channels and check tree.
        let sync = rpc(
            &mut srv,
            json!({
                "jsonrpc": "2.0",
                "id": 3,
                "method": "tools/call",
                "params": {
                    "name": "client_sync_channels",
                    "arguments": {
                        "channels": [
                            { "id": "root", "parent_id": null, "name": "Root", "room_name": "mumbo-root", "created_at": "2026-01-01T00:00:00Z" },
                            { "id": "gen", "parent_id": "root", "name": "General", "position": 1, "room_name": "mumbo-gen", "created_at": "2026-01-01T00:00:00Z" }
                        ]
                    }
                }
            }),
        )
        .unwrap();
        assert_eq!(sync["result"]["structuredContent"]["channel_count"], 2);

        // Select, connect, deafen (must enforce muted=true), simulate participant, disconnect.
        let _ = rpc(
            &mut srv,
            json!({
                "jsonrpc": "2.0", "id": 4, "method": "tools/call",
                "params": { "name": "client_select_channel", "arguments": { "channel_id": "gen" } }
            }),
        );
        let conn = rpc(
            &mut srv,
            json!({
                "jsonrpc": "2.0", "id": 5, "method": "tools/call",
                "params": {
                    "name": "client_connect",
                    "arguments": {
                        "channel_id": "gen",
                        "room_name": "mumbo-gen",
                        "url": "ws://127.0.0.1:7880",
                        "token": "secret-jwt-should-not-log",
                        "identity": "alice"
                    }
                }
            }),
        )
        .unwrap();
        assert_eq!(
            conn["result"]["structuredContent"]["connection_state"]["status"],
            "connected"
        );

        let audio = rpc(
            &mut srv,
            json!({
                "jsonrpc": "2.0", "id": 6, "method": "tools/call",
                "params": { "name": "client_set_audio_state", "arguments": { "muted": false, "deafened": true } }
            }),
        )
        .unwrap();
        assert_eq!(audio["result"]["structuredContent"]["is_deafened"], true);
        assert_eq!(audio["result"]["structuredContent"]["is_muted"], true);

        let _ = rpc(
            &mut srv,
            json!({
                "jsonrpc": "2.0", "id": 7, "method": "tools/call",
                "params": {
                    "name": "client_simulate_participant",
                    "arguments": {
                        "action": "upsert",
                        "id": "bob",
                        "display_name": "Bob",
                        "channel_id": "gen",
                        "talking_state": "talking"
                    }
                }
            }),
        );
        let parts = rpc(
            &mut srv,
            json!({
                "jsonrpc": "2.0", "id": 8, "method": "tools/call",
                "params": { "name": "client_list_participants", "arguments": { "channel_id": "gen" } }
            }),
        )
        .unwrap();
        assert_eq!(parts["result"]["structuredContent"]["count"], 1);

        let _ = rpc(
            &mut srv,
            json!({
                "jsonrpc": "2.0", "id": 9, "method": "tools/call",
                "params": { "name": "client_simulate_participant", "arguments": { "action": "remove", "id": "bob" } }
            }),
        );
        let events = rpc(
            &mut srv,
            json!({
                "jsonrpc": "2.0", "id": 10, "method": "tools/call",
                "params": { "name": "client_list_events", "arguments": { "limit": 20 } }
            }),
        )
        .unwrap();
        assert!(!events.to_string().contains("secret-jwt-should-not-log"));

        srv.set_media_qos(Some(MediaQoSSnapshot {
            connection_quality: MediaConnectionQuality::Good,
            rtt_ms: Some(24.5),
            jitter_ms: Some(2.1),
            packet_loss_ratio: Some(0.01),
            bitrate_kbps: Some(48.0),
            audio_codec: Some("audio/opus".to_string()),
            transport_type: MediaTransportType::Turn,
            ice_state: MediaICEState::Connected,
            updated_at: "2026-12-24T16:00:00Z".to_string(),
        }));
        let qos_live = rpc(
            &mut srv,
            json!({
                "jsonrpc": "2.0",
                "id": 21,
                "method": "tools/call",
                "params": { "name": "get_media_qos", "arguments": {} }
            }),
        )
        .unwrap();
        let qos_structured = &qos_live["result"]["structuredContent"];
        assert_eq!(qos_structured["available"], true);
        assert_eq!(qos_structured["qos"]["transport_type"], "turn");
        assert_eq!(qos_structured["qos"]["ice_state"], "connected");
        assert_eq!(qos_structured["qos"]["connection_quality"], "good");
        let qos_text = qos_live.to_string();
        assert!(!qos_text.contains("secret-jwt-should-not-log"));
        assert!(!qos_text.contains("127.0.0.1"));

        let disc = rpc(
            &mut srv,
            json!({
                "jsonrpc": "2.0", "id": 11, "method": "tools/call",
                "params": { "name": "client_disconnect", "arguments": {} }
            }),
        )
        .unwrap();
        assert_eq!(
            disc["result"]["structuredContent"]["connection_state"]["status"],
            "disconnected"
        );
        let qos_after_disc = rpc(
            &mut srv,
            json!({
                "jsonrpc": "2.0",
                "id": 22,
                "method": "tools/call",
                "params": { "name": "get_media_qos", "arguments": {} }
            }),
        )
        .unwrap();
        assert_eq!(
            qos_after_disc["result"]["structuredContent"]["available"],
            false
        );

        // Exercise new canonical client tools: PTT, chat, local audio, devices, bookmarks, RPC.
        let ptt = rpc(
            &mut srv,
            json!({
                "jsonrpc": "2.0", "id": 30, "method": "tools/call",
                "params": { "name": "client_set_transmit_mode", "arguments": { "transmit_mode": "ptt", "transmitting": true } }
            }),
        )
        .unwrap();
        assert_eq!(ptt["result"]["structuredContent"]["transmit_mode"], "ptt");
        assert_eq!(ptt["result"]["structuredContent"]["is_transmitting"], true);

        let sent = rpc(
            &mut srv,
            json!({
                "jsonrpc": "2.0", "id": 31, "method": "tools/call",
                "params": { "name": "client_send_chat", "arguments": { "channel_id": "gen", "text": "hello mcp", "transport_mode": "text_stream" } }
            }),
        )
        .unwrap();
        assert_eq!(sent["result"]["structuredContent"]["text"], "hello mcp");
        let chat_list = rpc(
            &mut srv,
            json!({
                "jsonrpc": "2.0", "id": 32, "method": "tools/call",
                "params": { "name": "client_list_chat", "arguments": { "channel_id": "gen" } }
            }),
        )
        .unwrap();
        assert_eq!(chat_list["result"]["structuredContent"]["count"], 1);

        let pa = rpc(
            &mut srv,
            json!({
                "jsonrpc": "2.0", "id": 33, "method": "tools/call",
                "params": { "name": "client_set_participant_audio", "arguments": { "participant_id": "bob", "local_muted": true, "local_volume": 3.5 } }
            }),
        )
        .unwrap();
        assert_eq!(pa["result"]["structuredContent"]["local_volume"], 2.0);
        assert_eq!(pa["result"]["structuredContent"]["local_muted"], true);

        let devs = rpc(
            &mut srv,
            json!({ "jsonrpc": "2.0", "id": 34, "method": "tools/call", "params": { "name": "client_list_audio_devices", "arguments": {} } }),
        )
        .unwrap();
        assert!(!devs["result"]["structuredContent"]["input_devices"]
            .as_array()
            .unwrap()
            .is_empty());

        let sel_dev = rpc(
            &mut srv,
            json!({
                "jsonrpc": "2.0", "id": 35, "method": "tools/call",
                "params": { "name": "client_select_audio_device", "arguments": { "kind": "input", "device_id": "loopback-input" } }
            }),
        )
        .unwrap();
        assert_eq!(
            sel_dev["result"]["structuredContent"]["selected_device_id"],
            "loopback-input"
        );

        let bm_add = rpc(
            &mut srv,
            json!({
                "jsonrpc": "2.0", "id": 36, "method": "tools/call",
                "params": { "name": "client_manage_bookmarks", "arguments": { "action": "add", "id": "b1", "name": "Dev", "base_url": "http://127.0.0.1:8080", "identity": "alice" } }
            }),
        )
        .unwrap();
        assert_eq!(bm_add["result"]["structuredContent"]["count"], 1);
        let bm_rm = rpc(
            &mut srv,
            json!({
                "jsonrpc": "2.0", "id": 37, "method": "tools/call",
                "params": { "name": "client_manage_bookmarks", "arguments": { "action": "remove", "id": "b1" } }
            }),
        )
        .unwrap();
        assert_eq!(bm_rm["result"]["structuredContent"]["removed"], true);

        let bad_rpc = rpc(
            &mut srv,
            json!({
                "jsonrpc": "2.0", "id": 38, "method": "tools/call",
                "params": { "name": "client_simulate_rpc", "arguments": { "method": "lk.rpc.reserved", "payload": "{}" } }
            }),
        )
        .unwrap();
        assert_eq!(bad_rpc["result"]["isError"], true);
        let ok_rpc = rpc(
            &mut srv,
            json!({
                "jsonrpc": "2.0", "id": 39, "method": "tools/call",
                "params": { "name": "client_simulate_rpc", "arguments": { "method": "mumbo.rpc.ping", "payload": "{}", "target_channel_id": "root" } }
            }),
        )
        .unwrap();
        assert_eq!(ok_rpc["result"]["structuredContent"]["accepted"], true);

        // Resources & prompts.
        let res_list = rpc(
            &mut srv,
            json!({ "jsonrpc": "2.0", "id": 12, "method": "resources/list" }),
        )
        .unwrap();
        assert_eq!(res_list["result"]["resources"].as_array().unwrap().len(), 8);
        for uri in [
            "mumbo-client://state",
            "mumbo-client://channels",
            "mumbo-client://participants",
            "mumbo-client://events",
            "mumbo-client://media-qos",
            "mumbo-client://chat",
            "mumbo-client://audio",
            "mumbo-client://audio-health",
        ] {
            let rr = rpc(
                &mut srv,
                json!({ "jsonrpc": "2.0", "id": 13, "method": "resources/read", "params": { "uri": uri } }),
            )
            .unwrap();
            assert!(rr.get("error").is_none());
        }

        let prompt_list = rpc(
            &mut srv,
            json!({ "jsonrpc": "2.0", "id": 14, "method": "prompts/list" }),
        )
        .unwrap();
        assert_eq!(
            prompt_list["result"]["prompts"].as_array().unwrap().len(),
            2
        );
        for name in ["diagnose_client_session", "verify_channel_tree_ui"] {
            let pr = rpc(
                &mut srv,
                json!({ "jsonrpc": "2.0", "id": 15, "method": "prompts/get", "params": { "name": name } }),
            )
            .unwrap();
            assert!(pr.get("error").is_none());
        }
    }

    #[test]
    fn enforces_select_channel_validation_timestamp_and_schema_parity() {
        let mut srv = ClientMcpServer::new("desktop");

        // Zero synced channels allows selecting any non-empty channel_id.
        let initial_sel = rpc(
            &mut srv,
            json!({
                "jsonrpc": "2.0",
                "id": 1,
                "method": "tools/call",
                "params": { "name": "client_select_channel", "arguments": { "channel_id": "bootstrap" } }
            }),
        )
        .unwrap();
        assert!(initial_sel["result"].get("isError").is_none());
        assert_eq!(
            initial_sel["result"]["structuredContent"]["selected_channel_id"],
            "bootstrap"
        );

        // Sync channels, then unknown channel_id must return isError=true without mutating state.
        let sync = rpc(
            &mut srv,
            json!({
                "jsonrpc": "2.0",
                "id": 2,
                "method": "tools/call",
                "params": {
                    "name": "client_sync_channels",
                    "arguments": {
                        "channels": [
                            { "id": "cyc-b", "parent_id": "cyc-a", "name": "Beta", "room_name": "mumbo-cyc-b", "created_at": "2026-01-01T00:00:00Z" },
                            { "id": "cyc-a", "parent_id": "cyc-b", "name": "Alpha", "room_name": "mumbo-cyc-a", "created_at": "2026-01-01T00:00:00Z" }
                        ]
                    }
                }
            }),
        )
        .unwrap();
        assert!(sync["result"].get("isError").is_none());

        let bad_sel = rpc(
            &mut srv,
            json!({
                "jsonrpc": "2.0",
                "id": 3,
                "method": "tools/call",
                "params": { "name": "client_select_channel", "arguments": { "channel_id": "does-not-exist-999" } }
            }),
        )
        .unwrap();
        assert_eq!(bad_sel["result"]["isError"], true);
        let state = rpc(
            &mut srv,
            json!({
                "jsonrpc": "2.0",
                "id": 4,
                "method": "tools/call",
                "params": { "name": "client_get_state", "arguments": {} }
            }),
        )
        .unwrap();
        assert_eq!(
            state["result"]["structuredContent"]["selected_channel_id"],
            "bootstrap"
        );

        // Cyclic channels are promoted deterministically rather than dropped.
        let tree = rpc(
            &mut srv,
            json!({
                "jsonrpc": "2.0",
                "id": 5,
                "method": "tools/call",
                "params": { "name": "client_get_channel_tree", "arguments": {} }
            }),
        )
        .unwrap();
        assert_eq!(tree["result"]["structuredContent"]["channel_count"], 2);
        assert_eq!(
            tree["result"]["structuredContent"]["tree"][0]["channel"]["id"],
            "cyc-a"
        );
        assert_eq!(
            tree["result"]["structuredContent"]["tree"][0]["children"][0]["channel"]["id"],
            "cyc-b"
        );

        // Events emit canonical ISO-8601 UTC "timestamp" instead of "timestamp_ms".
        let events = rpc(
            &mut srv,
            json!({
                "jsonrpc": "2.0",
                "id": 6,
                "method": "tools/call",
                "params": { "name": "client_list_events", "arguments": { "limit": 5 } }
            }),
        )
        .unwrap();
        let ev0 = &events["result"]["structuredContent"]["events"][0];
        let ts = ev0["timestamp"].as_str().expect("timestamp string");
        assert!(ts.ends_with('Z') && ts.contains('T'));
        assert!(ev0.get("timestamp_ms").is_none());

        assert_eq!(
            format_utc_rfc3339_millis(UNIX_EPOCH),
            "1970-01-01T00:00:00.000Z"
        );
        assert_eq!(
            format_utc_rfc3339_millis(
                UNIX_EPOCH + std::time::Duration::from_millis(1_709_210_096_789)
            ),
            "2024-02-29T12:34:56.789Z"
        );

        // tools/list inputSchema parity.
        let tools_resp = rpc(
            &mut srv,
            json!({ "jsonrpc": "2.0", "id": 7, "method": "tools/list" }),
        )
        .unwrap();
        let tools = tools_resp["result"]["tools"].as_array().unwrap();
        for tool in tools {
            assert_eq!(tool["inputSchema"]["additionalProperties"], false);
        }
        let find_tool = |name: &str| tools.iter().find(|t| t["name"] == name).unwrap();
        for field in ["channel_id", "room_name", "url", "token", "identity"] {
            assert_eq!(
                find_tool("client_connect")["inputSchema"]["properties"][field]["minLength"],
                1
            );
        }
        assert_eq!(
            find_tool("client_select_channel")["inputSchema"]["properties"]["channel_id"]
                ["minLength"],
            1
        );
        assert_eq!(
            find_tool("client_simulate_participant")["inputSchema"]["properties"]["id"]
                ["minLength"],
            1
        );
        let limit_schema = &find_tool("client_list_events")["inputSchema"]["properties"]["limit"];
        assert_eq!(limit_schema["minimum"], 1);
        assert_eq!(limit_schema["maximum"], 256);
        assert_eq!(limit_schema["default"], 50);
        let sync_items =
            &find_tool("client_sync_channels")["inputSchema"]["properties"]["channels"]["items"];
        assert_eq!(sync_items["type"], "object");
        assert_eq!(sync_items["required"], json!(["id", "name", "room_name"]));
        assert_eq!(
            sync_items["properties"]["parent_id"]["type"],
            json!(["string", "null"])
        );

        // resources/list includes description on mumbo-client://media-qos and mumbo-client://audio-health.
        let res_resp = rpc(
            &mut srv,
            json!({ "jsonrpc": "2.0", "id": 8, "method": "resources/list" }),
        )
        .unwrap();
        let media_qos_res = res_resp["result"]["resources"]
            .as_array()
            .unwrap()
            .iter()
            .find(|r| r["uri"] == "mumbo-client://media-qos")
            .unwrap();
        assert!(!media_qos_res["description"].as_str().unwrap().is_empty());
        let audio_health_res = res_resp["result"]["resources"]
            .as_array()
            .unwrap()
            .iter()
            .find(|r| r["uri"] == "mumbo-client://audio-health")
            .unwrap();
        assert!(!audio_health_res["description"].as_str().unwrap().is_empty());
    }

    #[test]
    fn audio_health_and_diagnostics_logs_filter_and_redact() {
        let mut srv = ClientMcpServer::new("desktop");

        let empty = rpc(
            &mut srv,
            json!({
                "jsonrpc": "2.0", "id": 1, "method": "tools/call",
                "params": { "name": "get_audio_health", "arguments": {} }
            }),
        )
        .unwrap();
        let empty_sc = &empty["result"]["structuredContent"];
        assert_eq!(empty_sc["available"], false);
        assert_eq!(empty_sc["watchdog"]["stall_threshold_ms"], 5000);
        assert_eq!(
            empty_sc["latency"]["input"]["buckets"]
                .as_array()
                .unwrap()
                .len(),
            32
        );
        assert_eq!(
            empty_sc["latency"]["output"]["buckets"]
                .as_array()
                .unwrap()
                .len(),
            32
        );

        srv.set_audio_health(Some(AudioHealthSnapshot {
            watchdog: AudioWatchdogSnapshot {
                is_active: true,
                is_monitoring: true,
                stall_threshold_ms: 5000,
                stalled_directions: vec![
                    "output".to_string(),
                    "input".to_string(),
                    "input".to_string(),
                ],
                backoff_attempt: 1,
                next_recovery_allowed_in_ms: 1000,
                alert_emitted: true,
                input_ms_since_last_callback: Some(5300),
                output_ms_since_last_callback: Some(5100),
            },
            input_latency: AudioLatencyHistogramSnapshot {
                sample_count: 16,
                avg_us: 100.0,
                max_us: 800.0,
                p95_us: 512.0,
                p99_us: 128.0, // clamped to >= p95
                buckets: vec![0, 2, 14],
            },
            output_latency: AudioLatencyHistogramSnapshot::default(),
            updated_at: "2026-12-24T22:50:00.000Z".to_string(),
        }));

        let live = rpc(
            &mut srv,
            json!({
                "jsonrpc": "2.0", "id": 2, "method": "tools/call",
                "params": { "name": "get_audio_health", "arguments": {} }
            }),
        )
        .unwrap();
        let live_sc = &live["result"]["structuredContent"];
        assert_eq!(live_sc["available"], true);
        assert_eq!(
            live_sc["watchdog"]["stalled_directions"],
            json!(["input", "output"])
        );
        assert_eq!(live_sc["latency"]["input"]["p95_us"], 512.0);
        assert_eq!(live_sc["latency"]["input"]["p99_us"], 512.0);
        assert_eq!(
            live_sc["latency"]["input"]["buckets"]
                .as_array()
                .unwrap()
                .len(),
            32
        );

        let fake_jwt = "eyJhbGciOiJIUzI1NiJ9.eyJzdWIiOiIxMjMifQ.secretSignatureXYZ";
        let mut meta = std::collections::BTreeMap::new();
        meta.insert("token".to_string(), "raw-tok-123".to_string());
        meta.insert("password".to_string(), "raw-pw-456".to_string());
        meta.insert("client_ip".to_string(), "203.0.113.9".to_string());
        meta.insert("audio_samples".to_string(), "[0.1, -0.2]".to_string());
        meta.insert("room".to_string(), "mumbo-lab".to_string());
        srv.record_diagnostics_log(
            DiagnosticsLogLevel::Warning,
            DiagnosticsLogCategory::Audio,
            &format!("stall from ws://192.168.42.99:7880 http://203.0.113.7:8080/rtc ws://[2001:db8::1]:7880 192.168.42.99/32 peer:192.168.42.98 [192.168.42.97] fe80::1%en0 ::ffff:192.0.2.1 Bearer my-bearer-secret password=\"my-pass\" secret=top-secret turn_credential=turn-secret-1 audio_samples=[0.1, -0.2, 0.3] jwt={fake_jwt}"),
            meta,
        );
        srv.record_diagnostics_log(
            DiagnosticsLogLevel::Error,
            DiagnosticsLogCategory::Security,
            "auth failed from 10.20.30.40",
            std::collections::BTreeMap::new(),
        );
        // Ensure non-IP tokens remain intact (timestamps, semver, Rust paths).
        let benign = redact_diagnostics_text(
            "at 2026-12-24T22:50:00.123Z v1.2.3 std::vec::Vec foo::bar 12:34:56",
        );
        assert_eq!(
            benign,
            "at 2026-12-24T22:50:00.123Z v1.2.3 std::vec::Vec foo::bar 12:34:56"
        );
        assert!(!redact_diagnostics_text("::ffff:192.0.2.1").contains("::ffff:"));

        let logs = rpc(
            &mut srv,
            json!({
                "jsonrpc": "2.0", "id": 3, "method": "tools/call",
                "params": { "name": "query_diagnostics_logs", "arguments": { "level": "warning", "category": "audio", "limit": 9999 } }
            }),
        )
        .unwrap();
        let raw_text = logs.to_string();
        for leaked in [
            "192.168.42.99",
            "192.168.42.98",
            "192.168.42.97",
            "2001:db8::1",
            "fe80::1",
            "%en0",
            "::ffff:",
            "192.0.2.1",
            "203.0.113.9",
            "203.0.113.7",
            "10.20.30.40",
            "my-bearer-secret",
            "my-pass",
            "top-secret",
            "turn-secret-1",
            "0.1, -0.2, 0.3",
            fake_jwt,
            "raw-tok-123",
            "raw-pw-456",
            "[0.1, -0.2]",
        ] {
            assert!(
                !raw_text.contains(leaked),
                "leaked sensitive value: {leaked}"
            );
        }
        let sc = &logs["result"]["structuredContent"];
        assert_eq!(sc["count"], 1);
        assert_eq!(sc["filters"]["limit"], 256);
        assert_eq!(sc["entries"][0]["metadata"]["room"], "mumbo-lab");
        assert_eq!(sc["entries"][0]["metadata"]["audio_samples"], "<redacted>");

        let bad_level = rpc(
            &mut srv,
            json!({
                "jsonrpc": "2.0", "id": 4, "method": "tools/call",
                "params": { "name": "query_diagnostics_logs", "arguments": { "level": "panic" } }
            }),
        )
        .unwrap();
        assert_eq!(bad_level["result"]["isError"], true);

        let _ = rpc(
            &mut srv,
            json!({
                "jsonrpc": "2.0", "id": 5, "method": "tools/call",
                "params": { "name": "client_disconnect", "arguments": {} }
            }),
        );
        let after_disc = rpc(
            &mut srv,
            json!({
                "jsonrpc": "2.0", "id": 6, "method": "tools/call",
                "params": { "name": "get_audio_health", "arguments": {} }
            }),
        )
        .unwrap();
        assert_eq!(
            after_disc["result"]["structuredContent"]["available"],
            false
        );
    }

    #[test]
    fn client_set_audio_state_enforces_deafened_implies_muted_across_calls() {
        let mut srv = ClientMcpServer::new("desktop");

        let deafen = rpc(
            &mut srv,
            json!({
                "jsonrpc": "2.0", "id": 1, "method": "tools/call",
                "params": { "name": "client_set_audio_state", "arguments": { "deafened": true } }
            }),
        )
        .unwrap();
        assert_eq!(deafen["result"]["structuredContent"]["is_deafened"], true);
        assert_eq!(deafen["result"]["structuredContent"]["is_muted"], true);

        let unmute_while_deafened = rpc(
            &mut srv,
            json!({
                "jsonrpc": "2.0", "id": 2, "method": "tools/call",
                "params": { "name": "client_set_audio_state", "arguments": { "muted": false } }
            }),
        )
        .unwrap();
        assert_eq!(
            unmute_while_deafened["result"]["structuredContent"]["is_deafened"],
            true
        );
        assert_eq!(
            unmute_while_deafened["result"]["structuredContent"]["is_muted"],
            true
        );

        let both_conflict = rpc(
            &mut srv,
            json!({
                "jsonrpc": "2.0", "id": 3, "method": "tools/call",
                "params": { "name": "client_set_audio_state", "arguments": { "deafened": true, "muted": false } }
            }),
        )
        .unwrap();
        assert_eq!(
            both_conflict["result"]["structuredContent"]["is_deafened"],
            true
        );
        assert_eq!(
            both_conflict["result"]["structuredContent"]["is_muted"],
            true
        );

        let undeafen_only = rpc(
            &mut srv,
            json!({
                "jsonrpc": "2.0", "id": 4, "method": "tools/call",
                "params": { "name": "client_set_audio_state", "arguments": { "deafened": false } }
            }),
        )
        .unwrap();
        assert_eq!(
            undeafen_only["result"]["structuredContent"]["is_deafened"],
            false
        );
        assert_eq!(
            undeafen_only["result"]["structuredContent"]["is_muted"],
            true
        );

        let _ = rpc(
            &mut srv,
            json!({
                "jsonrpc": "2.0", "id": 5, "method": "tools/call",
                "params": { "name": "client_set_audio_state", "arguments": { "deafened": true } }
            }),
        );
        let clear_both = rpc(
            &mut srv,
            json!({
                "jsonrpc": "2.0", "id": 6, "method": "tools/call",
                "params": { "name": "client_set_audio_state", "arguments": { "deafened": false, "muted": false } }
            }),
        )
        .unwrap();
        assert_eq!(
            clear_both["result"]["structuredContent"]["is_deafened"],
            false
        );
        assert_eq!(clear_both["result"]["structuredContent"]["is_muted"], false);
    }

    #[test]
    fn sync_channels_defaults_missing_created_at_over_stdio() {
        let mut srv = ClientMcpServer::new("desktop");
        let req = json!({
            "jsonrpc": "2.0",
            "id": 1,
            "method": "tools/call",
            "params": {
                "name": "client_sync_channels",
                "arguments": {
                    "channels": [
                        { "id": "min", "name": "Min", "room_name": "mumbo-min" },
                        { "id": "null-parent", "parent_id": null, "name": "Null Parent", "room_name": "mumbo-null-parent" },
                        { "id": "full", "parent_id": "min", "name": "Full", "room_name": "mumbo-full", "created_at": "2026-01-01T00:00:00Z" }
                    ]
                }
            }
        });
        let input = format!("{req}\n");
        let mut output = Vec::new();
        srv.serve_stdio(input.as_bytes(), &mut output)
            .expect("serve_stdio");

        let resp: Value =
            serde_json::from_slice(&output).expect("valid JSON-RPC response from stdio");
        assert!(resp["result"]["isError"].is_null(), "got: {resp}");
        let sc = &resp["result"]["structuredContent"];
        assert_eq!(sc["synced"], true);
        assert_eq!(sc["channel_count"], 3);

        let tree = sc["tree"].as_array().expect("tree array");
        let min_node = tree
            .iter()
            .find(|n| n["channel"]["id"] == "min")
            .expect("min node");
        assert_eq!(min_node["channel"]["parent_id"], Value::Null);
        assert_eq!(min_node["channel"]["created_at"], "");
        assert_eq!(min_node["children"][0]["channel"]["id"], "full");
        assert_eq!(
            min_node["children"][0]["channel"]["created_at"],
            "2026-01-01T00:00:00Z"
        );

        let null_parent_node = tree
            .iter()
            .find(|n| n["channel"]["id"] == "null-parent")
            .expect("null-parent node");
        assert_eq!(null_parent_node["channel"]["parent_id"], Value::Null);
        assert_eq!(null_parent_node["channel"]["created_at"], "");
    }
}
