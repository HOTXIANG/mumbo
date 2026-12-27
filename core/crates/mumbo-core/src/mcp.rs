//! Canonical Mumbo Client MCP Debug Bridge (MCP `2025-03-26`, JSON-RPC 2.0).
//!
//! Shared across Rust desktop clients (Linux GTK4/libadwaita natively, Windows WinUI 3
//! over C-ABI FFI) and the `mumbo-client-mcp` standalone debugging binary.

use std::collections::{BTreeMap, BTreeSet};
use std::io::{self, BufRead, Write};
use std::time::{SystemTime, UNIX_EPOCH};

use serde::{Deserialize, Serialize};
use serde_json::{json, Value};

use crate::{build_channel_tree, Channel, ChannelNode, ReactionSummary};

/// Supported Model Context Protocol specification version.
pub const MCP_PROTOCOL_VERSION: &str = "2025-03-26";
/// JSON-RPC protocol version required by MCP.
pub const JSONRPC_VERSION: &str = "2.0";

const MAX_EVENT_LOG_CAPACITY: usize = 256;
const MAX_DIAGNOSTICS_LOG_CAPACITY: usize = 512;
const MAX_CHAT_HISTORY: usize = 256;
const MAX_DM_LIST_LIMIT: usize = 200;
const DEFAULT_EVENT_LIMIT: usize = 50;
const DEFAULT_VOICE_AI_DUCK_FACTOR: f64 = 0.35;
const DEFAULT_LOOPBACK_GAIN: f64 = 1.0;
const AUDIO_HEALTH_BUCKET_COUNT: usize = 32;
const DEFAULT_WATCHDOG_STALL_THRESHOLD_MS: u64 = 5_000;
const REDACTED_VALUE: &str = "<redacted>";
const REDACTED_IP: &str = "<redacted-ip>";
const MUMBO_RPC_PREFIX: &str = "mumbo.rpc.";
const RESERVED_LK_RPC_PREFIX: &str = "lk.rpc";

const VOICE_AI_TIERS: &[&str] = &["off", "standard", "enhanced", "ultra"];
const VOICE_AI_BVC_LEVELS: &[&str] = &["off", "low", "medium", "high"];
const VOICE_AI_AEC_MODES: &[&str] = &["software_aec3", "system", "off"];
const LOOPBACK_MODES: &[&str] = &["off", "local", "server"];
const STAGE_LAYOUT_MODES: &[&str] = &["hidden", "grid", "spotlight"];
const LIVE_STAGE_SOURCES: &[&str] = &["screen_share", "whip"];
const LIVE_STAGE_STATUSES: &[&str] = &["live", "pending", "ended"];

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
            | "stream_key"
            | "whip_stream_key"
            | "ingest_url"
            | "whip_ingest_url"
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
        "whip_stream_key",
        "whip-stream-key",
        "whip_ingest_url",
        "whip-ingest-url",
        "stream_key",
        "stream-key",
        "ingest_url",
        "ingest-url",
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
        || event_type.starts_with("voice_ai_")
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

fn default_channel_scope() -> String {
    "channel".to_string()
}

fn default_direct_scope() -> String {
    "direct".to_string()
}

fn default_loopback_mode() -> String {
    "off".to_string()
}

fn default_stage_layout_mode() -> String {
    "hidden".to_string()
}

fn default_voice_ai_tier() -> String {
    "off".to_string()
}

fn default_bvc_level() -> String {
    "off".to_string()
}

fn default_aec_mode() -> String {
    "software_aec3".to_string()
}

fn default_duck_factor() -> f64 {
    DEFAULT_VOICE_AI_DUCK_FACTOR
}

fn default_loopback_gain() -> f64 {
    DEFAULT_LOOPBACK_GAIN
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
    #[serde(default)]
    pub dm_count: usize,
    #[serde(default)]
    pub total_unread_count: usize,
    #[serde(default)]
    pub total_unread_mention_count: usize,
    #[serde(default = "default_loopback_mode")]
    pub loopback_mode: String,
    #[serde(default = "default_stage_layout_mode")]
    pub stage_layout_mode: String,
    #[serde(default = "default_voice_ai_tier")]
    pub voice_ai_tier: String,
}

/// Cached chat message exposed through `client_send_chat`, `client_list_chat`, and `mumbo-client://chat`.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct ClientChatMessage {
    pub id: u64,
    #[serde(default = "default_channel_scope")]
    pub scope: String,
    pub channel_id: String,
    pub sender: String,
    pub text: String,
    pub transport_mode: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub reply_to_id: Option<String>,
    #[serde(default)]
    pub attachment_ids: Vec<String>,
    #[serde(default)]
    pub reactions: Vec<ReactionSummary>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub edited_at_ms: Option<u64>,
    #[serde(default)]
    pub deleted: bool,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub deleted_at_ms: Option<u64>,
    pub timestamp_ms: u64,
}

/// Cached 1:1 direct message exposed through `client_send_dm`, `client_list_dms`, and
/// `mumbo-client://direct-messages`.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct ClientDirectMessage {
    pub id: String,
    #[serde(default = "default_direct_scope")]
    pub scope: String,
    pub peer_identity: String,
    pub sender: String,
    pub text: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub reply_to_id: Option<String>,
    #[serde(default)]
    pub attachment_ids: Vec<String>,
    #[serde(default)]
    pub reactions: Vec<ReactionSummary>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub edited_at_ms: Option<u64>,
    #[serde(default)]
    pub deleted: bool,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub deleted_at_ms: Option<u64>,
    pub timestamp_ms: u64,
}

/// Local social preference entry exposed through `client_set_social_relation` and
/// `mumbo-client://social`.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct SocialRelation {
    pub identity: String,
    #[serde(default)]
    pub is_friend: bool,
    #[serde(default)]
    pub is_ignored: bool,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub alias: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub note: Option<String>,
}

/// Voice AI configuration snapshot exposed through `client_get_voice_ai`,
/// `client_set_voice_ai`, and `mumbo-client://voice-ai`.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct VoiceAiSettings {
    #[serde(default = "default_voice_ai_tier")]
    pub tier: String,
    #[serde(default = "default_bvc_level")]
    pub bvc_level: String,
    #[serde(default = "default_aec_mode")]
    pub aec_mode: String,
    #[serde(default)]
    pub rnnoise_enabled: bool,
    #[serde(default)]
    pub priority_ducking_enabled: bool,
    #[serde(default = "default_duck_factor")]
    pub duck_factor: f64,
    #[serde(default)]
    pub tts_enabled: bool,
    #[serde(default)]
    pub runtime_active: bool,
    pub fallback_reason: Option<String>,
}

impl Default for VoiceAiSettings {
    fn default() -> Self {
        Self {
            tier: default_voice_ai_tier(),
            bvc_level: default_bvc_level(),
            aec_mode: default_aec_mode(),
            rnnoise_enabled: false,
            priority_ducking_enabled: false,
            duck_factor: DEFAULT_VOICE_AI_DUCK_FACTOR,
            tts_enabled: false,
            runtime_active: false,
            fallback_reason: None,
        }
    }
}

/// Loopback diagnostic status exposed through `client_set_loopback` and
/// `mumbo-client://voice-ai`.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct LoopbackStatus {
    #[serde(default = "default_loopback_mode")]
    pub mode: String,
    #[serde(default = "default_loopback_gain")]
    pub gain: f64,
    #[serde(default)]
    pub is_active: bool,
    #[serde(default)]
    pub output_muted: bool,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub latency_ms: Option<f64>,
}

impl Default for LoopbackStatus {
    fn default() -> Self {
        Self {
            mode: default_loopback_mode(),
            gain: DEFAULT_LOOPBACK_GAIN,
            is_active: false,
            output_muted: false,
            latency_ms: None,
        }
    }
}

/// Sanitized Live Stage stream entry (strictly excludes WHIP stream keys and ingest URLs).
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct LiveStageStream {
    pub id: String,
    pub participant_identity: String,
    pub source: String,
    pub title: String,
    pub status: String,
}

/// Live Stage snapshot exposed through `client_set_live_stage` and
/// `mumbo-client://live-stage`.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct LiveStageSnapshot {
    pub layout_mode: String,
    pub focused_stream_id: Option<String>,
    pub streams: Vec<LiveStageStream>,
    pub stream_count: usize,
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
    fn on_send_dm(&mut self, _msg: &ClientDirectMessage) {}
    fn on_edit_message(&mut self, _scope: &str, _target_id: &str, _message_id: &str, _text: &str) {}
    fn on_delete_message(&mut self, _scope: &str, _target_id: &str, _message_id: &str) {}
    fn on_toggle_reaction(
        &mut self,
        _scope: &str,
        _target_id: &str,
        _message_id: &str,
        _emoji: &str,
        _action: &str,
        _actor: &str,
    ) {
    }
    fn on_typing(&mut self, _scope: &str, _target_id: &str, _identity: &str, _is_typing: bool) {}
    fn on_mark_read(&mut self, _scope: &str, _target_id: &str, _last_read_message_id: &str) {}
    fn on_social_relation(&mut self, _relation: &SocialRelation) {}
    fn on_channel_preference(
        &mut self,
        _pinned_channel_ids: &[String],
        _hidden_channel_ids: &[String],
        _show_hidden_channels: bool,
    ) {
    }
    fn on_voice_ai(&mut self, _voice_ai: &VoiceAiSettings) {}
    fn on_loopback(&mut self, _loopback: &LoopbackStatus) {}
    fn on_live_stage(&mut self, _stage: &LiveStageSnapshot) {}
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
    channel_reactions: BTreeMap<u64, BTreeMap<String, BTreeSet<String>>>,
    channel_mentioned_me: BTreeMap<u64, bool>,
    channel_unread_counts: BTreeMap<String, usize>,
    channel_unread_mention_counts: BTreeMap<String, usize>,
    channel_read_cursors: BTreeMap<String, String>,
    channel_typers: BTreeMap<String, BTreeSet<String>>,
    dm_messages_by_peer: BTreeMap<String, Vec<ClientDirectMessage>>,
    dm_reactions: BTreeMap<String, BTreeMap<String, BTreeSet<String>>>,
    dm_unread_counts: BTreeMap<String, usize>,
    dm_read_cursors: BTreeMap<String, String>,
    dm_typers: BTreeMap<String, BTreeSet<String>>,
    pending_notification_destination: Option<String>,
    social_relations: BTreeMap<String, SocialRelation>,
    ignored_identities: BTreeSet<String>,
    pinned_channel_ids: BTreeSet<String>,
    hidden_channel_ids: BTreeSet<String>,
    show_hidden_channels: bool,
    voice_ai: VoiceAiSettings,
    loopback_mode: String,
    loopback_gain: f64,
    loopback_latency_ms: Option<f64>,
    stage_layout_mode: String,
    focused_stream_id: Option<String>,
    live_streams: BTreeMap<String, LiveStageStream>,
    participant_audio: BTreeMap<String, ParticipantAudioOverride>,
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
    next_dm_id: u64,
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
            channel_reactions: BTreeMap::new(),
            channel_mentioned_me: BTreeMap::new(),
            channel_unread_counts: BTreeMap::new(),
            channel_unread_mention_counts: BTreeMap::new(),
            channel_read_cursors: BTreeMap::new(),
            channel_typers: BTreeMap::new(),
            dm_messages_by_peer: BTreeMap::new(),
            dm_reactions: BTreeMap::new(),
            dm_unread_counts: BTreeMap::new(),
            dm_read_cursors: BTreeMap::new(),
            dm_typers: BTreeMap::new(),
            pending_notification_destination: None,
            social_relations: BTreeMap::new(),
            ignored_identities: BTreeSet::new(),
            pinned_channel_ids: BTreeSet::new(),
            hidden_channel_ids: BTreeSet::new(),
            show_hidden_channels: false,
            voice_ai: VoiceAiSettings::default(),
            loopback_mode: default_loopback_mode(),
            loopback_gain: DEFAULT_LOOPBACK_GAIN,
            loopback_latency_ms: None,
            stage_layout_mode: default_stage_layout_mode(),
            focused_stream_id: None,
            live_streams: BTreeMap::new(),
            participant_audio: BTreeMap::new(),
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
            next_dm_id: 1,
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

    /// Returns `true` when `target_identity` is marked ignored in local social preferences.
    pub fn is_sender_ignored(&self, target_identity: &str) -> bool {
        self.ignored_identities.contains(target_identity.trim())
    }

    fn current_actor_identity(&self) -> &str {
        self.identity
            .as_deref()
            .filter(|s| !s.is_empty())
            .unwrap_or("local")
    }

    fn is_self_sender(&self, sender: &str) -> bool {
        match self.identity.as_deref().filter(|s| !s.is_empty()) {
            Some(me) => sender == me,
            None => sender == "local-user" || sender == "local",
        }
    }

    fn total_dm_count(&self) -> usize {
        self.dm_messages_by_peer.values().map(Vec::len).sum()
    }

    fn total_unread_count(&self) -> usize {
        self.channel_unread_counts.values().sum::<usize>()
            + self.dm_unread_counts.values().sum::<usize>()
    }

    fn total_unread_mention_count(&self) -> usize {
        self.channel_unread_mention_counts.values().sum()
    }

    fn loopback_status(&self) -> LoopbackStatus {
        LoopbackStatus {
            mode: self.loopback_mode.clone(),
            gain: self.loopback_gain,
            is_active: self.loopback_mode != "off",
            output_muted: self.is_deafened,
            latency_ms: self.loopback_latency_ms,
        }
    }

    fn live_stage_snapshot(&self) -> LiveStageSnapshot {
        let streams: Vec<LiveStageStream> = self.live_streams.values().cloned().collect();
        let stream_count = streams.len();
        LiveStageSnapshot {
            layout_mode: self.stage_layout_mode.clone(),
            focused_stream_id: self.focused_stream_id.clone(),
            streams,
            stream_count,
        }
    }

    fn compute_reactions(
        &self,
        raw: Option<&BTreeMap<String, BTreeSet<String>>>,
    ) -> Vec<ReactionSummary> {
        let Some(map) = raw else {
            return Vec::new();
        };
        let me = self.current_actor_identity();
        map.iter()
            .filter(|(_, actors)| !actors.is_empty())
            .map(|(emoji, actors)| ReactionSummary {
                emoji: emoji.clone(),
                count: actors.len(),
                reacted_by_me: actors.contains(me),
            })
            .collect()
    }

    fn refresh_channel_message(&self, msg: &ClientChatMessage) -> ClientChatMessage {
        let mut cloned = msg.clone();
        cloned.reactions = self.compute_reactions(self.channel_reactions.get(&msg.id));
        cloned
    }

    fn refresh_dm_message(&self, msg: &ClientDirectMessage) -> ClientDirectMessage {
        let mut cloned = msg.clone();
        cloned.reactions = self.compute_reactions(self.dm_reactions.get(&msg.id));
        cloned
    }

    fn dm_conversations_json(&self) -> Vec<Value> {
        let mut entries: Vec<(&String, &Vec<ClientDirectMessage>)> =
            self.dm_messages_by_peer.iter().collect();
        entries.sort_by(|(peer_a, msgs_a), (peer_b, msgs_b)| {
            let ts_a = msgs_a.last().map(|m| m.timestamp_ms).unwrap_or(0);
            let ts_b = msgs_b.last().map(|m| m.timestamp_ms).unwrap_or(0);
            ts_b.cmp(&ts_a).then_with(|| peer_a.cmp(peer_b))
        });
        entries
            .into_iter()
            .map(|(peer, msgs)| {
                let mut obj = serde_json::Map::new();
                obj.insert("peer_identity".to_string(), json!(peer));
                obj.insert("message_count".to_string(), json!(msgs.len()));
                obj.insert(
                    "unread_count".to_string(),
                    json!(self.dm_unread_counts.get(peer).copied().unwrap_or(0)),
                );
                if let Some(last) = msgs.last() {
                    obj.insert("last_message_id".to_string(), json!(last.id));
                    obj.insert("last_timestamp_ms".to_string(), json!(last.timestamp_ms));
                }
                if let Some(last_read) = self.dm_read_cursors.get(peer) {
                    obj.insert("peer_last_read_id".to_string(), json!(last_read));
                }
                Value::Object(obj)
            })
            .collect()
    }

    fn channel_preferences_json(&self) -> Value {
        json!({
            "pinned_channel_ids": self.pinned_channel_ids.iter().collect::<Vec<_>>(),
            "hidden_channel_ids": self.hidden_channel_ids.iter().collect::<Vec<_>>(),
            "show_hidden_channels": self.show_hidden_channels,
        })
    }

    fn unread_summary_json(&self) -> Value {
        let mut channel_keys: BTreeSet<&String> = BTreeSet::new();
        channel_keys.extend(self.channel_unread_counts.keys());
        channel_keys.extend(self.channel_unread_mention_counts.keys());
        let mut channel_unreads = serde_json::Map::new();
        for cid in channel_keys {
            let uc = self.channel_unread_counts.get(cid).copied().unwrap_or(0);
            let mc = self
                .channel_unread_mention_counts
                .get(cid)
                .copied()
                .unwrap_or(0);
            if uc > 0 || mc > 0 {
                channel_unreads.insert(
                    cid.clone(),
                    json!({
                        "unread_count": uc,
                        "unread_mention_count": mc,
                    }),
                );
            }
        }
        let mut dm_unreads = serde_json::Map::new();
        for (peer, count) in &self.dm_unread_counts {
            if *count > 0 {
                dm_unreads.insert(peer.clone(), json!(count));
            }
        }
        let mut obj = serde_json::Map::new();
        obj.insert(
            "total_unread_count".to_string(),
            json!(self.total_unread_count()),
        );
        obj.insert(
            "total_unread_mention_count".to_string(),
            json!(self.total_unread_mention_count()),
        );
        obj.insert(
            "channel_unreads".to_string(),
            Value::Object(channel_unreads),
        );
        obj.insert("dm_unreads".to_string(), Value::Object(dm_unreads));
        if let Some(ref dest) = self.pending_notification_destination {
            obj.insert("pending_notification_destination".to_string(), json!(dest));
        }
        Value::Object(obj)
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
            dm_count: self.total_dm_count(),
            total_unread_count: self.total_unread_count(),
            total_unread_mention_count: self.total_unread_mention_count(),
            loopback_mode: self.loopback_mode.clone(),
            stage_layout_mode: self.stage_layout_mode.clone(),
            voice_ai_tier: self.voice_ai.tier.clone(),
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
                let tree = channel_tree_to_mcp_json(&build_channel_tree(&self.channels));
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
                if let Some(ch) = self.channels.iter().find(|c| c.id == params.channel_id) {
                    if !is_channel_enterable(ch) {
                        return Ok(tool_error("channel is not enterable"));
                    }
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
                let parsed_channels = match parse_synced_channels(raw_channels) {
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
                    "tree": channel_tree_to_mcp_json(&build_channel_tree(&self.channels)),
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
                let reply_to_id = match parse_optional_trimmed_string(args.get("reply_to_id")) {
                    Ok(v) => v,
                    Err(msg) => return Ok(tool_error(&msg)),
                };
                let attachment_ids = match parse_optional_string_list(args.get("attachment_ids")) {
                    Ok(v) => v,
                    Err(_) => return Ok(tool_error("attachment_ids must be an array of strings")),
                };
                let mention_all = args
                    .get("mention_all")
                    .and_then(Value::as_bool)
                    .unwrap_or(false);
                let mention_identities =
                    match parse_optional_string_list(args.get("mention_identities")) {
                        Ok(v) => v,
                        Err(_) => {
                            return Ok(tool_error(
                                "mention_identities must be an array of strings",
                            ));
                        }
                    };
                let actor_id = self.current_actor_identity().to_string();
                let mentioned_me =
                    mention_all || mention_identities.iter().any(|m| m.trim() == actor_id);
                let timestamp_ms = now_ms();
                let msg = ClientChatMessage {
                    id: self.next_chat_id,
                    scope: default_channel_scope(),
                    channel_id: channel_id.clone(),
                    sender: sender.clone(),
                    text: text.to_string(),
                    transport_mode: transport_mode.to_string(),
                    reply_to_id,
                    attachment_ids,
                    reactions: Vec::new(),
                    edited_at_ms: None,
                    deleted: false,
                    deleted_at_ms: None,
                    timestamp_ms,
                };
                self.next_chat_id += 1;
                if self.chat_messages.len() >= MAX_CHAT_HISTORY {
                    let evicted = self.chat_messages.remove(0);
                    self.channel_reactions.remove(&evicted.id);
                    self.channel_mentioned_me.remove(&evicted.id);
                }
                self.channel_mentioned_me.insert(msg.id, mentioned_me);
                self.chat_messages.push(msg.clone());
                let is_active_channel =
                    self.selected_channel_id.as_deref() == Some(channel_id.as_str());
                if !self.is_self_sender(&sender) && !is_active_channel {
                    *self
                        .channel_unread_counts
                        .entry(channel_id.clone())
                        .or_insert(0) += 1;
                    if mentioned_me {
                        *self
                            .channel_unread_mention_counts
                            .entry(channel_id.clone())
                            .or_insert(0) += 1;
                    }
                }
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
                Ok(serde_json::to_value(self.refresh_channel_message(&msg)).unwrap_or(Value::Null))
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
                let items: Vec<ClientChatMessage> = filtered[start..]
                    .iter()
                    .map(|m| self.refresh_channel_message(m))
                    .collect();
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

            "client_send_dm" => {
                let peer_identity = args
                    .get("peer_identity")
                    .and_then(Value::as_str)
                    .map(str::trim)
                    .unwrap_or("");
                let text = args
                    .get("text")
                    .and_then(Value::as_str)
                    .map(str::trim)
                    .unwrap_or("");
                if peer_identity.is_empty() || text.is_empty() {
                    return Ok(tool_error("peer_identity and text are required"));
                }
                let sender = args
                    .get("sender")
                    .and_then(Value::as_str)
                    .map(str::trim)
                    .filter(|s| !s.is_empty())
                    .map(str::to_string)
                    .unwrap_or_else(|| self.current_actor_identity().to_string());
                let reply_to_id = match parse_optional_trimmed_string(args.get("reply_to_id")) {
                    Ok(v) => v,
                    Err(msg) => return Ok(tool_error(&msg)),
                };
                let attachment_ids = match parse_optional_string_list(args.get("attachment_ids")) {
                    Ok(v) => v,
                    Err(_) => return Ok(tool_error("attachment_ids must be an array of strings")),
                };
                let msg = ClientDirectMessage {
                    id: format!("dm-{}", self.next_dm_id),
                    scope: default_direct_scope(),
                    peer_identity: peer_identity.to_string(),
                    sender: sender.clone(),
                    text: text.to_string(),
                    reply_to_id,
                    attachment_ids,
                    reactions: Vec::new(),
                    edited_at_ms: None,
                    deleted: false,
                    deleted_at_ms: None,
                    timestamp_ms: now_ms(),
                };
                self.next_dm_id += 1;
                let list = self
                    .dm_messages_by_peer
                    .entry(peer_identity.to_string())
                    .or_default();
                if list.len() >= MAX_CHAT_HISTORY {
                    let evicted = list.remove(0);
                    self.dm_reactions.remove(&evicted.id);
                }
                list.push(msg.clone());
                if !self.is_self_sender(&sender) {
                    *self
                        .dm_unread_counts
                        .entry(peer_identity.to_string())
                        .or_insert(0) += 1;
                }
                self.handler.on_send_dm(&msg);
                // Security invariant: never store DM text body or peer identity in events/logs.
                self.record_event(
                    "dm_sent",
                    "direct message sent",
                    Some(json!({
                        "message_id": msg.id,
                        "scope": "direct",
                    })),
                );
                let dm_count = self.total_dm_count();
                Ok(json!({
                    "message": self.refresh_dm_message(&msg),
                    "dm_count": dm_count,
                }))
            }

            "client_list_dms" => {
                let peer_filter = args
                    .get("peer_identity")
                    .and_then(Value::as_str)
                    .map(str::trim)
                    .filter(|s| !s.is_empty());
                let limit = args
                    .get("limit")
                    .and_then(Value::as_u64)
                    .map(|n| n as usize)
                    .unwrap_or(DEFAULT_EVENT_LIMIT)
                    .clamp(1, MAX_DM_LIST_LIMIT);
                if let Some(peer) = peer_filter {
                    let all = self
                        .dm_messages_by_peer
                        .get(peer)
                        .map(Vec::as_slice)
                        .unwrap_or(&[]);
                    let start = all.len().saturating_sub(limit);
                    let messages: Vec<ClientDirectMessage> = all[start..]
                        .iter()
                        .map(|m| self.refresh_dm_message(m))
                        .collect();
                    let unread_count = self.dm_unread_counts.get(peer).copied().unwrap_or(0);
                    let mut obj = serde_json::Map::new();
                    obj.insert("peer_identity".to_string(), json!(peer));
                    obj.insert("count".to_string(), json!(messages.len()));
                    obj.insert("messages".to_string(), json!(messages));
                    obj.insert("unread_count".to_string(), json!(unread_count));
                    if let Some(last_read) = self.dm_read_cursors.get(peer) {
                        obj.insert("peer_last_read_id".to_string(), json!(last_read));
                    }
                    Ok(Value::Object(obj))
                } else {
                    let conversations = self.dm_conversations_json();
                    Ok(json!({
                        "count": conversations.len(),
                        "conversations": conversations,
                    }))
                }
            }

            "client_edit_message" => {
                let scope = args
                    .get("scope")
                    .and_then(Value::as_str)
                    .map(str::trim)
                    .unwrap_or("");
                let message_id = match parse_message_id(args.get("message_id")) {
                    Some(id) => id,
                    None => return Ok(tool_error("message_id is required")),
                };
                let text = args
                    .get("text")
                    .and_then(Value::as_str)
                    .map(str::trim)
                    .unwrap_or("");
                if text.is_empty() {
                    return Ok(tool_error("text is required"));
                }
                let edited_at = now_ms();
                match scope {
                    "channel" => {
                        let channel_id = args
                            .get("channel_id")
                            .and_then(Value::as_str)
                            .map(str::trim)
                            .unwrap_or("");
                        if channel_id.is_empty() {
                            return Ok(tool_error(
                                "channel_id is required when scope is 'channel'",
                            ));
                        }
                        let Some(idx) = self.chat_messages.iter().position(|m| {
                            m.channel_id == channel_id && m.id.to_string() == message_id
                        }) else {
                            return Ok(tool_error("message not found"));
                        };
                        if self.chat_messages[idx].deleted {
                            return Ok(tool_error("cannot edit a deleted message"));
                        }
                        self.chat_messages[idx].text = text.to_string();
                        self.chat_messages[idx].edited_at_ms = Some(edited_at);
                        let canonical_id = self.chat_messages[idx].id.to_string();
                        let updated = self.refresh_channel_message(&self.chat_messages[idx]);
                        self.handler
                            .on_edit_message("channel", channel_id, &canonical_id, text);
                        self.record_event(
                            "message_edited",
                            "message edited",
                            Some(json!({
                                "scope": "channel",
                                "message_id": canonical_id,
                                "channel_id": channel_id,
                            })),
                        );
                        Ok(json!({ "message": updated }))
                    }
                    "direct" => {
                        let peer_identity = args
                            .get("peer_identity")
                            .and_then(Value::as_str)
                            .map(str::trim)
                            .unwrap_or("");
                        if peer_identity.is_empty() {
                            return Ok(tool_error(
                                "peer_identity is required when scope is 'direct'",
                            ));
                        }
                        let Some(list) = self.dm_messages_by_peer.get_mut(peer_identity) else {
                            return Ok(tool_error("message not found"));
                        };
                        let Some(idx) = list.iter().position(|m| m.id == message_id) else {
                            return Ok(tool_error("message not found"));
                        };
                        if list[idx].deleted {
                            return Ok(tool_error("cannot edit a deleted message"));
                        }
                        list[idx].text = text.to_string();
                        list[idx].edited_at_ms = Some(edited_at);
                        let snapshot = list[idx].clone();
                        let updated = self.refresh_dm_message(&snapshot);
                        self.handler
                            .on_edit_message("direct", peer_identity, &snapshot.id, text);
                        self.record_event(
                            "message_edited",
                            "message edited",
                            Some(json!({
                                "scope": "direct",
                                "message_id": snapshot.id,
                            })),
                        );
                        Ok(json!({ "message": updated }))
                    }
                    _ => return Ok(tool_error("scope must be 'channel' or 'direct'")),
                }
            }

            "client_delete_message" => {
                let scope = args
                    .get("scope")
                    .and_then(Value::as_str)
                    .map(str::trim)
                    .unwrap_or("");
                let message_id = match parse_message_id(args.get("message_id")) {
                    Some(id) => id,
                    None => return Ok(tool_error("message_id is required")),
                };
                let deleted_at = now_ms();
                match scope {
                    "channel" => {
                        let channel_id = args
                            .get("channel_id")
                            .and_then(Value::as_str)
                            .map(str::trim)
                            .unwrap_or("");
                        if channel_id.is_empty() {
                            return Ok(tool_error(
                                "channel_id is required when scope is 'channel'",
                            ));
                        }
                        let Some(idx) = self.chat_messages.iter().position(|m| {
                            m.channel_id == channel_id && m.id.to_string() == message_id
                        }) else {
                            return Ok(tool_error("message not found"));
                        };
                        let msg_num_id = self.chat_messages[idx].id;
                        if !self.chat_messages[idx].deleted {
                            self.chat_messages[idx].deleted = true;
                            self.chat_messages[idx].deleted_at_ms = Some(deleted_at);
                            self.chat_messages[idx].text.clear();
                            self.chat_messages[idx].attachment_ids.clear();
                            self.chat_messages[idx].reactions.clear();
                            self.channel_reactions.remove(&msg_num_id);
                        }
                        let canonical_id = msg_num_id.to_string();
                        let updated = self.refresh_channel_message(&self.chat_messages[idx]);
                        self.handler
                            .on_delete_message("channel", channel_id, &canonical_id);
                        self.record_event(
                            "message_deleted",
                            "message deleted",
                            Some(json!({
                                "scope": "channel",
                                "message_id": canonical_id,
                                "channel_id": channel_id,
                            })),
                        );
                        Ok(json!({ "message": updated, "deleted": true }))
                    }
                    "direct" => {
                        let peer_identity = args
                            .get("peer_identity")
                            .and_then(Value::as_str)
                            .map(str::trim)
                            .unwrap_or("");
                        if peer_identity.is_empty() {
                            return Ok(tool_error(
                                "peer_identity is required when scope is 'direct'",
                            ));
                        }
                        let Some(list) = self.dm_messages_by_peer.get_mut(peer_identity) else {
                            return Ok(tool_error("message not found"));
                        };
                        let Some(idx) = list.iter().position(|m| m.id == message_id) else {
                            return Ok(tool_error("message not found"));
                        };
                        let dm_id = list[idx].id.clone();
                        if !list[idx].deleted {
                            list[idx].deleted = true;
                            list[idx].deleted_at_ms = Some(deleted_at);
                            list[idx].text.clear();
                            list[idx].attachment_ids.clear();
                            list[idx].reactions.clear();
                            self.dm_reactions.remove(&dm_id);
                        }
                        let snapshot = list[idx].clone();
                        let updated = self.refresh_dm_message(&snapshot);
                        self.handler
                            .on_delete_message("direct", peer_identity, &dm_id);
                        self.record_event(
                            "message_deleted",
                            "message deleted",
                            Some(json!({
                                "scope": "direct",
                                "message_id": dm_id,
                            })),
                        );
                        Ok(json!({ "message": updated, "deleted": true }))
                    }
                    _ => return Ok(tool_error("scope must be 'channel' or 'direct'")),
                }
            }

            "client_toggle_reaction" => {
                let scope = args
                    .get("scope")
                    .and_then(Value::as_str)
                    .map(str::trim)
                    .unwrap_or("");
                let message_id = match parse_message_id(args.get("message_id")) {
                    Some(id) => id,
                    None => return Ok(tool_error("message_id is required")),
                };
                let emoji = args
                    .get("emoji")
                    .and_then(Value::as_str)
                    .map(str::trim)
                    .unwrap_or("");
                if emoji.is_empty() || emoji.contains('/') || emoji.contains('\\') {
                    return Ok(tool_error(
                        "emoji must be non-empty and must not contain '/' or '\\'",
                    ));
                }
                let action = args
                    .get("action")
                    .and_then(Value::as_str)
                    .map(str::trim)
                    .unwrap_or("");
                if action != "add" && action != "remove" {
                    return Ok(tool_error("action must be 'add' or 'remove'"));
                }
                let actor = args
                    .get("actor")
                    .and_then(Value::as_str)
                    .map(str::trim)
                    .filter(|s| !s.is_empty())
                    .map(str::to_string)
                    .unwrap_or_else(|| self.current_actor_identity().to_string());
                match scope {
                    "channel" => {
                        let channel_id = args
                            .get("channel_id")
                            .and_then(Value::as_str)
                            .map(str::trim)
                            .unwrap_or("");
                        if channel_id.is_empty() {
                            return Ok(tool_error(
                                "channel_id is required when scope is 'channel'",
                            ));
                        }
                        let Some(idx) = self.chat_messages.iter().position(|m| {
                            m.channel_id == channel_id && m.id.to_string() == message_id
                        }) else {
                            return Ok(tool_error("message not found"));
                        };
                        if self.chat_messages[idx].deleted {
                            return Ok(tool_error("cannot react to a deleted message"));
                        }
                        let msg_num_id = self.chat_messages[idx].id;
                        let entry = self.channel_reactions.entry(msg_num_id).or_default();
                        apply_reaction_mutation(entry, emoji, action, &actor);
                        let reactions =
                            self.compute_reactions(self.channel_reactions.get(&msg_num_id));
                        self.chat_messages[idx].reactions = reactions.clone();
                        let canonical_id = msg_num_id.to_string();
                        self.handler.on_toggle_reaction(
                            "channel",
                            channel_id,
                            &canonical_id,
                            emoji,
                            action,
                            &actor,
                        );
                        Ok(json!({
                            "message_id": canonical_id,
                            "scope": "channel",
                            "emoji": emoji,
                            "action": action,
                            "reactions": reactions,
                        }))
                    }
                    "direct" => {
                        let peer_identity = args
                            .get("peer_identity")
                            .and_then(Value::as_str)
                            .map(str::trim)
                            .unwrap_or("");
                        if peer_identity.is_empty() {
                            return Ok(tool_error(
                                "peer_identity is required when scope is 'direct'",
                            ));
                        }
                        let Some(list) = self.dm_messages_by_peer.get(peer_identity) else {
                            return Ok(tool_error("message not found"));
                        };
                        let Some(idx) = list.iter().position(|m| m.id == message_id) else {
                            return Ok(tool_error("message not found"));
                        };
                        if list[idx].deleted {
                            return Ok(tool_error("cannot react to a deleted message"));
                        }
                        let dm_id = list[idx].id.clone();
                        let entry = self.dm_reactions.entry(dm_id.clone()).or_default();
                        apply_reaction_mutation(entry, emoji, action, &actor);
                        let reactions = self.compute_reactions(self.dm_reactions.get(&dm_id));
                        if let Some(list_mut) = self.dm_messages_by_peer.get_mut(peer_identity) {
                            list_mut[idx].reactions = reactions.clone();
                        }
                        self.handler.on_toggle_reaction(
                            "direct",
                            peer_identity,
                            &dm_id,
                            emoji,
                            action,
                            &actor,
                        );
                        Ok(json!({
                            "message_id": dm_id,
                            "scope": "direct",
                            "emoji": emoji,
                            "action": action,
                            "reactions": reactions,
                        }))
                    }
                    _ => return Ok(tool_error("scope must be 'channel' or 'direct'")),
                }
            }

            "client_set_typing" => {
                let scope = args
                    .get("scope")
                    .and_then(Value::as_str)
                    .map(str::trim)
                    .unwrap_or("");
                let target_id = args
                    .get("target_id")
                    .and_then(Value::as_str)
                    .map(str::trim)
                    .unwrap_or("");
                let is_typing = args.get("is_typing").and_then(Value::as_bool);
                if scope != "channel" && scope != "direct" {
                    return Ok(tool_error("scope must be 'channel' or 'direct'"));
                }
                let Some(is_typing) = is_typing else {
                    return Ok(tool_error("target_id and is_typing are required"));
                };
                if target_id.is_empty() {
                    return Ok(tool_error("target_id and is_typing are required"));
                }
                let typer = args
                    .get("identity")
                    .and_then(Value::as_str)
                    .map(str::trim)
                    .filter(|s| !s.is_empty())
                    .map(str::to_string)
                    .unwrap_or_else(|| self.current_actor_identity().to_string());
                let map = if scope == "channel" {
                    &mut self.channel_typers
                } else {
                    &mut self.dm_typers
                };
                if is_typing {
                    map.entry(target_id.to_string())
                        .or_default()
                        .insert(typer.clone());
                } else if let Some(set) = map.get_mut(target_id) {
                    set.remove(&typer);
                    if set.is_empty() {
                        map.remove(target_id);
                    }
                }
                let active_typers: Vec<String> = map
                    .get(target_id)
                    .map(|s| s.iter().cloned().collect())
                    .unwrap_or_default();
                self.handler.on_typing(scope, target_id, &typer, is_typing);
                Ok(json!({
                    "scope": scope,
                    "target_id": target_id,
                    "identity": typer,
                    "is_typing": is_typing,
                    "active_typers": active_typers,
                }))
            }

            "client_mark_read" => {
                let scope = args
                    .get("scope")
                    .and_then(Value::as_str)
                    .map(str::trim)
                    .unwrap_or("");
                let target_id = args
                    .get("target_id")
                    .and_then(Value::as_str)
                    .map(str::trim)
                    .unwrap_or("");
                let last_read_id = match parse_message_id(args.get("last_read_message_id")) {
                    Some(id) => id,
                    None => {
                        return Ok(tool_error(
                            "target_id and last_read_message_id are required",
                        ));
                    }
                };
                if scope != "channel" && scope != "direct" {
                    return Ok(tool_error("scope must be 'channel' or 'direct'"));
                }
                if target_id.is_empty() {
                    return Ok(tool_error(
                        "target_id and last_read_message_id are required",
                    ));
                }
                let (result_cursor, unread_count, unread_mention_count) = match scope {
                    "channel" => {
                        let ids: Vec<String> = self
                            .chat_messages
                            .iter()
                            .filter(|m| m.channel_id == target_id)
                            .map(|m| m.id.to_string())
                            .collect();
                        let msgs: Vec<&ClientChatMessage> = self
                            .chat_messages
                            .iter()
                            .filter(|m| m.channel_id == target_id)
                            .collect();
                        let existing = self.channel_read_cursors.get(target_id).map(String::as_str);
                        let cursor = advance_read_cursor(existing, &last_read_id, &ids);
                        self.channel_read_cursors
                            .insert(target_id.to_string(), cursor.clone());
                        let (uc, mc) = if let Some(idx) = ids.iter().position(|id| id == &cursor) {
                            let mut u = 0usize;
                            let mut m = 0usize;
                            for msg in &msgs[idx + 1..] {
                                if !self.is_self_sender(&msg.sender) {
                                    u += 1;
                                    if self
                                        .channel_mentioned_me
                                        .get(&msg.id)
                                        .copied()
                                        .unwrap_or(false)
                                    {
                                        m += 1;
                                    }
                                }
                            }
                            (u, m)
                        } else {
                            (0, 0)
                        };
                        if uc == 0 {
                            self.channel_unread_counts.remove(target_id);
                            self.channel_unread_mention_counts.remove(target_id);
                        } else {
                            self.channel_unread_counts.insert(target_id.to_string(), uc);
                            if mc == 0 {
                                self.channel_unread_mention_counts.remove(target_id);
                            } else {
                                self.channel_unread_mention_counts
                                    .insert(target_id.to_string(), mc);
                            }
                        }
                        (cursor, uc, mc)
                    }
                    "direct" => {
                        let msgs = self
                            .dm_messages_by_peer
                            .get(target_id)
                            .map(Vec::as_slice)
                            .unwrap_or(&[]);
                        let ids: Vec<String> = msgs.iter().map(|m| m.id.clone()).collect();
                        let existing = self.dm_read_cursors.get(target_id).map(String::as_str);
                        let cursor = advance_read_cursor(existing, &last_read_id, &ids);
                        self.dm_read_cursors
                            .insert(target_id.to_string(), cursor.clone());
                        let uc = if let Some(idx) = ids.iter().position(|id| id == &cursor) {
                            msgs[idx + 1..]
                                .iter()
                                .filter(|msg| !self.is_self_sender(&msg.sender))
                                .count()
                        } else {
                            0
                        };
                        if uc == 0 {
                            self.dm_unread_counts.remove(target_id);
                        } else {
                            self.dm_unread_counts.insert(target_id.to_string(), uc);
                        }
                        (cursor, uc, 0)
                    }
                    _ => unreachable!(),
                };
                self.handler.on_mark_read(scope, target_id, &result_cursor);
                Ok(json!({
                    "scope": scope,
                    "target_id": target_id,
                    "last_read_message_id": result_cursor,
                    "unread_count": unread_count,
                    "unread_mention_count": unread_mention_count,
                }))
            }

            "client_set_social_relation" => {
                let target_identity = args
                    .get("identity")
                    .and_then(Value::as_str)
                    .map(str::trim)
                    .unwrap_or("");
                if target_identity.is_empty() {
                    return Ok(tool_error("identity is required"));
                }
                let current = self
                    .social_relations
                    .get(target_identity)
                    .cloned()
                    .unwrap_or(SocialRelation {
                        identity: target_identity.to_string(),
                        is_friend: false,
                        is_ignored: false,
                        alias: None,
                        note: None,
                    });
                let is_friend = args
                    .get("is_friend")
                    .and_then(Value::as_bool)
                    .unwrap_or(current.is_friend);
                let is_ignored = args
                    .get("is_ignored")
                    .and_then(Value::as_bool)
                    .unwrap_or(current.is_ignored);
                let alias = if args.get("alias").is_some() {
                    match parse_optional_trimmed_string(args.get("alias")) {
                        Ok(v) => v,
                        Err(_) => return Ok(tool_error("alias must be a string or null")),
                    }
                } else {
                    current.alias
                };
                let note = if args.get("note").is_some() {
                    match parse_optional_trimmed_string(args.get("note")) {
                        Ok(v) => v,
                        Err(_) => return Ok(tool_error("note must be a string or null")),
                    }
                } else {
                    current.note
                };
                let updated = SocialRelation {
                    identity: target_identity.to_string(),
                    is_friend,
                    is_ignored,
                    alias,
                    note,
                };
                if updated.is_ignored {
                    self.ignored_identities.insert(target_identity.to_string());
                } else {
                    self.ignored_identities.remove(target_identity);
                }
                self.social_relations
                    .insert(target_identity.to_string(), updated.clone());
                self.handler.on_social_relation(&updated);
                Ok(serde_json::to_value(updated).unwrap_or(Value::Null))
            }

            "client_set_channel_preference" => {
                let pinned_arg = args.get("pinned").and_then(Value::as_bool);
                let hidden_arg = args.get("hidden").and_then(Value::as_bool);
                let show_hidden_arg = args.get("show_hidden_channels").and_then(Value::as_bool);
                let channel_id = args
                    .get("channel_id")
                    .and_then(Value::as_str)
                    .map(str::trim)
                    .filter(|s| !s.is_empty());
                if (pinned_arg.is_some() || hidden_arg.is_some()) && channel_id.is_none() {
                    return Ok(tool_error(
                        "channel_id is required when setting pinned or hidden",
                    ));
                }
                if let Some(cid) = channel_id {
                    if !self.channels.iter().any(|c| c.id == cid) {
                        return Ok(tool_error("unknown channel_id"));
                    }
                    if let Some(pinned) = pinned_arg {
                        if pinned {
                            self.pinned_channel_ids.insert(cid.to_string());
                        } else {
                            self.pinned_channel_ids.remove(cid);
                        }
                    }
                    if let Some(hidden) = hidden_arg {
                        if hidden {
                            self.hidden_channel_ids.insert(cid.to_string());
                        } else {
                            self.hidden_channel_ids.remove(cid);
                        }
                    }
                }
                if let Some(show_hidden) = show_hidden_arg {
                    self.show_hidden_channels = show_hidden;
                }
                let pinned_vec: Vec<String> = self.pinned_channel_ids.iter().cloned().collect();
                let hidden_vec: Vec<String> = self.hidden_channel_ids.iter().cloned().collect();
                self.handler.on_channel_preference(
                    &pinned_vec,
                    &hidden_vec,
                    self.show_hidden_channels,
                );
                Ok(self.channel_preferences_json())
            }

            "client_get_voice_ai" => {
                Ok(serde_json::to_value(&self.voice_ai).unwrap_or(Value::Null))
            }

            "client_set_voice_ai" => {
                let new_tier = match args.get("tier") {
                    None | Some(Value::Null) => None,
                    Some(v) => match v.as_str().map(str::trim) {
                        Some(t) if VOICE_AI_TIERS.contains(&t) => Some(t),
                        _ => {
                            return Ok(tool_error(
                                "tier must be one of: off, standard, enhanced, ultra",
                            ));
                        }
                    },
                };
                let new_bvc = match args.get("bvc_level") {
                    None | Some(Value::Null) => None,
                    Some(v) => match v.as_str().map(str::trim) {
                        Some(b) if VOICE_AI_BVC_LEVELS.contains(&b) => Some(b),
                        _ => {
                            return Ok(tool_error(
                                "bvc_level must be one of: off, low, medium, high",
                            ));
                        }
                    },
                };
                let new_aec = match args.get("aec_mode") {
                    None | Some(Value::Null) => None,
                    Some(v) => match v.as_str().map(str::trim) {
                        Some(a) if VOICE_AI_AEC_MODES.contains(&a) => Some(a),
                        _ => {
                            return Ok(tool_error(
                                "aec_mode must be one of: software_aec3, system, off",
                            ));
                        }
                    },
                };
                if let Some(t) = new_tier {
                    self.voice_ai.tier = t.to_string();
                }
                if let Some(b) = new_bvc {
                    self.voice_ai.bvc_level = b.to_string();
                }
                if let Some(a) = new_aec {
                    self.voice_ai.aec_mode = a.to_string();
                }
                if let Some(r) = args.get("rnnoise_enabled").and_then(Value::as_bool) {
                    self.voice_ai.rnnoise_enabled = r;
                }
                if let Some(p) = args
                    .get("priority_ducking_enabled")
                    .and_then(Value::as_bool)
                {
                    self.voice_ai.priority_ducking_enabled = p;
                }
                if let Some(d) = args
                    .get("duck_factor")
                    .and_then(Value::as_f64)
                    .filter(|v| v.is_finite())
                {
                    self.voice_ai.duck_factor = d.clamp(0.0, 1.0);
                }
                if let Some(t) = args.get("tts_enabled").and_then(Value::as_bool) {
                    self.voice_ai.tts_enabled = t;
                }
                self.voice_ai.runtime_active =
                    self.voice_ai.tier != "off" || self.voice_ai.rnnoise_enabled;
                self.handler.on_voice_ai(&self.voice_ai);
                self.record_event(
                    "voice_ai_updated",
                    "voice ai updated",
                    Some(json!({
                        "tier": self.voice_ai.tier,
                        "bvc_level": self.voice_ai.bvc_level,
                        "aec_mode": self.voice_ai.aec_mode,
                        "rnnoise_enabled": self.voice_ai.rnnoise_enabled,
                        "runtime_active": self.voice_ai.runtime_active,
                    })),
                );
                Ok(serde_json::to_value(&self.voice_ai).unwrap_or(Value::Null))
            }

            "client_set_loopback" => {
                let mode = args
                    .get("mode")
                    .and_then(Value::as_str)
                    .map(str::trim)
                    .unwrap_or("");
                if !LOOPBACK_MODES.contains(&mode) {
                    return Ok(tool_error("mode must be one of: off, local, server"));
                }
                let gain = args
                    .get("gain")
                    .and_then(Value::as_f64)
                    .filter(|v| v.is_finite())
                    .map(|v| v.clamp(0.0, 2.0))
                    .unwrap_or(self.loopback_gain);
                self.loopback_mode = mode.to_string();
                self.loopback_gain = gain;
                let status = self.loopback_status();
                self.handler.on_loopback(&status);
                self.record_event(
                    "loopback_updated",
                    mode,
                    Some(json!({
                        "mode": status.mode,
                        "gain": status.gain,
                        "is_active": status.is_active,
                        "output_muted": status.output_muted,
                    })),
                );
                Ok(serde_json::to_value(status).unwrap_or(Value::Null))
            }

            "client_set_live_stage" => {
                let mut next_layout = self.stage_layout_mode.clone();
                if let Some(raw_layout) = args.get("layout_mode") {
                    let Some(layout_str) = raw_layout
                        .as_str()
                        .map(str::trim)
                        .filter(|l| STAGE_LAYOUT_MODES.contains(l))
                    else {
                        return Ok(tool_error(
                            "layout_mode must be one of: hidden, grid, spotlight",
                        ));
                    };
                    next_layout = layout_str.to_string();
                }
                let mut next_focused = self.focused_stream_id.clone();
                if args.get("focused_stream_id").is_some() {
                    next_focused =
                        match parse_optional_trimmed_string(args.get("focused_stream_id")) {
                            Ok(v) => v,
                            Err(_) => {
                                return Ok(tool_error(
                                    "focused_stream_id must be a string or null",
                                ));
                            }
                        };
                }
                enum StreamOp {
                    None,
                    Remove(String),
                    Upsert(LiveStageStream),
                }
                let mut stream_op = StreamOp::None;
                if let Some(raw_sim) = args.get("simulate_stream") {
                    if !raw_sim.is_null() {
                        let Some(sim) = raw_sim.as_object() else {
                            return Ok(tool_error("simulate_stream must be an object"));
                        };
                        let action = sim
                            .get("action")
                            .and_then(Value::as_str)
                            .map(str::trim)
                            .unwrap_or("");
                        let stream_id = sim
                            .get("id")
                            .and_then(Value::as_str)
                            .map(str::trim)
                            .unwrap_or("");
                        if stream_id.is_empty() {
                            return Ok(tool_error("simulate_stream.id is required"));
                        }
                        match action {
                            "remove" => {
                                stream_op = StreamOp::Remove(stream_id.to_string());
                            }
                            "upsert" => {
                                let existing = self.live_streams.get(stream_id);
                                let source = sim
                                    .get("source")
                                    .and_then(Value::as_str)
                                    .map(str::trim)
                                    .or_else(|| existing.map(|e| e.source.as_str()))
                                    .unwrap_or("screen_share");
                                if !LIVE_STAGE_SOURCES.contains(&source) {
                                    return Ok(tool_error(
                                        "simulate_stream.source must be 'screen_share' or 'whip'",
                                    ));
                                }
                                let status = sim
                                    .get("status")
                                    .and_then(Value::as_str)
                                    .map(str::trim)
                                    .or_else(|| existing.map(|e| e.status.as_str()))
                                    .unwrap_or("live");
                                if !LIVE_STAGE_STATUSES.contains(&status) {
                                    return Ok(tool_error(
                                        "simulate_stream.status must be 'live', 'pending', or 'ended'",
                                    ));
                                }
                                let participant_identity = sim
                                    .get("participant_identity")
                                    .and_then(Value::as_str)
                                    .map(str::trim)
                                    .filter(|s| !s.is_empty())
                                    .or_else(|| existing.map(|e| e.participant_identity.as_str()))
                                    .unwrap_or_else(|| self.current_actor_identity())
                                    .to_string();
                                let title = sim
                                    .get("title")
                                    .and_then(Value::as_str)
                                    .map(str::trim)
                                    .filter(|s| !s.is_empty())
                                    .or_else(|| existing.map(|e| e.title.as_str()))
                                    .unwrap_or(stream_id)
                                    .to_string();
                                // Security invariant: never store or return WHIP stream keys or ingest URLs.
                                stream_op = StreamOp::Upsert(LiveStageStream {
                                    id: stream_id.to_string(),
                                    participant_identity,
                                    source: source.to_string(),
                                    title,
                                    status: status.to_string(),
                                });
                            }
                            _ => {
                                return Ok(tool_error(
                                    "simulate_stream.action must be 'upsert' or 'remove'",
                                ));
                            }
                        }
                    }
                }
                self.stage_layout_mode = next_layout;
                self.focused_stream_id = next_focused;
                match stream_op {
                    StreamOp::None => {}
                    StreamOp::Remove(id) => {
                        self.live_streams.remove(&id);
                        if self.focused_stream_id.as_deref() == Some(id.as_str()) {
                            self.focused_stream_id = None;
                        }
                    }
                    StreamOp::Upsert(stream) => {
                        self.live_streams.insert(stream.id.clone(), stream);
                    }
                }
                let snapshot = self.live_stage_snapshot();
                self.handler.on_live_stage(&snapshot);
                self.record_event(
                    "live_stage_updated",
                    &snapshot.layout_mode,
                    Some(json!({
                        "layout_mode": snapshot.layout_mode,
                        "stream_count": snapshot.stream_count,
                    })),
                );
                Ok(serde_json::to_value(snapshot).unwrap_or(Value::Null))
            }

            "client_get_unread_summary" => Ok(self.unread_summary_json()),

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
                "tree": channel_tree_to_mcp_json(&build_channel_tree(&self.channels)),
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
            "mumbo-client://chat" => {
                let messages: Vec<ClientChatMessage> = self
                    .chat_messages
                    .iter()
                    .map(|m| self.refresh_channel_message(m))
                    .collect();
                json!({
                    "count": messages.len(),
                    "messages": messages,
                })
            }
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
            "mumbo-client://direct-messages" => {
                let mut messages_by_peer = serde_json::Map::new();
                for (peer, msgs) in &self.dm_messages_by_peer {
                    let refreshed: Vec<ClientDirectMessage> =
                        msgs.iter().map(|m| self.refresh_dm_message(m)).collect();
                    messages_by_peer.insert(peer.clone(), json!(refreshed));
                }
                let mut active_dm_typers = serde_json::Map::new();
                for (peer, typers) in &self.dm_typers {
                    active_dm_typers.insert(
                        peer.clone(),
                        json!(typers.iter().cloned().collect::<Vec<_>>()),
                    );
                }
                json!({
                    "conversations": self.dm_conversations_json(),
                    "messages_by_peer": Value::Object(messages_by_peer),
                    "active_dm_typers": Value::Object(active_dm_typers),
                    "total_dm_count": self.total_dm_count(),
                })
            }
            "mumbo-client://social" => json!({
                "relations": self.social_relations.values().collect::<Vec<_>>(),
                "pinned_channel_ids": self.pinned_channel_ids.iter().collect::<Vec<_>>(),
                "hidden_channel_ids": self.hidden_channel_ids.iter().collect::<Vec<_>>(),
                "show_hidden_channels": self.show_hidden_channels,
            }),
            "mumbo-client://voice-ai" => json!({
                "voice_ai": self.voice_ai,
                "loopback": self.loopback_status(),
            }),
            "mumbo-client://live-stage" => {
                serde_json::to_value(self.live_stage_snapshot()).unwrap_or(Value::Null)
            }
            _ => return Err((ERR_INVALID_PARAMS, format!("unknown resource: {uri}"))),
        };
        serde_json::to_string_pretty(&value)
            .map_err(|err| (ERR_INTERNAL_ERROR, format!("serialize resource: {err}")))
    }
}

fn now_ms() -> u64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|d| d.as_millis() as u64)
        .unwrap_or(0)
}

fn is_channel_enterable(channel: &Channel) -> bool {
    channel.my_permissions.as_ref().is_none_or(|p| p.enter)
}

fn channel_presentation_kind(channel: &Channel, has_children: bool) -> &'static str {
    if !is_channel_enterable(channel) {
        if has_children {
            "category_folder"
        } else {
            "restricted_channel"
        }
    } else if channel.has_password {
        "password_channel"
    } else {
        "channel"
    }
}

fn channel_tree_to_mcp_json(nodes: &[ChannelNode]) -> Value {
    let items: Vec<Value> = nodes
        .iter()
        .map(|node| {
            let enterable = is_channel_enterable(&node.channel);
            let kind = channel_presentation_kind(&node.channel, !node.children.is_empty());
            json!({
                "channel": node.channel,
                "presentation_kind": kind,
                "is_enterable": enterable,
                "children": channel_tree_to_mcp_json(&node.children),
            })
        })
        .collect();
    Value::Array(items)
}

fn parse_synced_channels(raw: &Value) -> Result<Vec<Channel>, serde_json::Error> {
    let mut normalized = raw.clone();
    if let Value::Array(ref mut items) = normalized {
        for item in items.iter_mut() {
            if let Value::Object(ref mut obj) = item {
                if let Some(Value::Object(ref mut perms)) = obj.get_mut("my_permissions") {
                    for key in ["traverse", "enter", "speak", "text_message"] {
                        if perms.get(key).is_none_or(Value::is_null) {
                            perms.insert(key.to_string(), Value::Bool(true));
                        }
                    }
                }
            }
        }
    }
    serde_json::from_value(normalized)
}

fn parse_message_id(raw: Option<&Value>) -> Option<String> {
    match raw? {
        Value::String(s) => {
            let trimmed = s.trim();
            if trimmed.is_empty() {
                None
            } else {
                Some(trimmed.to_string())
            }
        }
        Value::Number(n) => n.as_u64().map(|v| v.to_string()),
        _ => None,
    }
}

fn parse_optional_trimmed_string(raw: Option<&Value>) -> Result<Option<String>, String> {
    match raw {
        None | Some(Value::Null) => Ok(None),
        Some(Value::String(s)) => {
            let trimmed = s.trim();
            if trimmed.is_empty() {
                Ok(None)
            } else {
                Ok(Some(trimmed.to_string()))
            }
        }
        Some(_) => Err("expected string or null".to_string()),
    }
}

fn parse_optional_string_list(raw: Option<&Value>) -> Result<Vec<String>, ()> {
    match raw {
        None | Some(Value::Null) => Ok(Vec::new()),
        Some(Value::Array(items)) => {
            let mut out = Vec::with_capacity(items.len());
            for item in items {
                let s = item.as_str().ok_or(())?.trim();
                if !s.is_empty() {
                    out.push(s.to_string());
                }
            }
            Ok(out)
        }
        Some(_) => Err(()),
    }
}

fn apply_reaction_mutation(
    reactions: &mut BTreeMap<String, BTreeSet<String>>,
    emoji: &str,
    action: &str,
    actor: &str,
) {
    match action {
        "add" => {
            reactions
                .entry(emoji.to_string())
                .or_default()
                .insert(actor.to_string());
        }
        "remove" => {
            if let Some(actors) = reactions.get_mut(emoji) {
                actors.remove(actor);
                if actors.is_empty() {
                    reactions.remove(emoji);
                }
            }
        }
        _ => {}
    }
}

fn advance_read_cursor(existing: Option<&str>, candidate: &str, ordered_ids: &[String]) -> String {
    let Some(existing) = existing else {
        return candidate.to_string();
    };
    if existing == candidate {
        return candidate.to_string();
    }
    let existing_idx = ordered_ids.iter().position(|id| id == existing);
    let candidate_idx = ordered_ids.iter().position(|id| id == candidate);
    match (existing_idx, candidate_idx) {
        (Some(e), Some(c)) if c < e => existing.to_string(),
        _ => candidate.to_string(),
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
    let mut tools = vec![
        json!({
            "name": "client_get_state",
            "description": "Return a snapshot of platform, server URL, connection state, selected channel, identity, mute/deafen flags, and counts.",
            "inputSchema": { "type": "object", "additionalProperties": false, "properties": {} }
        }),
        json!({
            "name": "client_get_channel_tree",
            "description": "Return the hierarchical channel tree built from the client's cached channels.",
            "inputSchema": { "type": "object", "additionalProperties": false, "properties": {} }
        }),
        json!({
            "name": "client_select_channel",
            "description": "Select a channel in the client state by channel_id. Returns isError=true when channels are synced and do not contain channel_id; when zero channels are synced, any non-empty channel_id is accepted.",
            "inputSchema": {
                "type": "object",
                "additionalProperties": false,
                "required": ["channel_id"],
                "properties": { "channel_id": { "type": "string", "minLength": 1 } }
            }
        }),
        json!({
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
        }),
        json!({
            "name": "client_disconnect",
            "description": "Disconnect the client's active voice transport session.",
            "inputSchema": { "type": "object", "additionalProperties": false, "properties": {} }
        }),
        json!({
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
        }),
        json!({
            "name": "client_list_participants",
            "description": "List participants currently tracked by the client, optionally filtered by channel_id.",
            "inputSchema": {
                "type": "object",
                "additionalProperties": false,
                "properties": { "channel_id": { "type": "string" } }
            }
        }),
        json!({
            "name": "client_list_events",
            "description": "Read recent client debug events.",
            "inputSchema": {
                "type": "object",
                "additionalProperties": false,
                "properties": {
                    "limit": { "type": "integer", "minimum": 1, "maximum": 256, "default": 50 }
                }
            }
        }),
        json!({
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
                                "has_password": { "type": "boolean" },
                                "my_permissions": {
                                    "type": ["object", "null"],
                                    "properties": {
                                        "traverse": { "type": "boolean" },
                                        "enter": { "type": "boolean" },
                                        "speak": { "type": "boolean" },
                                        "text_message": { "type": "boolean" },
                                        "screen_share": { "type": "boolean" },
                                        "screen_share_audio": { "type": "boolean" },
                                        "camera": { "type": "boolean" },
                                        "write_acl": { "type": "boolean" },
                                        "manage_messages": { "type": "boolean" },
                                        "create_invite": { "type": "boolean" }
                                    }
                                },
                                "room_name": { "type": "string" },
                                "created_at": { "type": "string" }
                            }
                        }
                    }
                }
            }
        }),
        json!({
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
        }),
        json!({
            "name": "get_media_qos",
            "description": "Read the client's standardized MediaQoSSnapshot (connection quality, RTT, jitter, packet loss ratio, bitrate, audio codec, transport type, ICE state, updated_at). Read-only, loopback/debug-only, and strictly redacted: never exposes candidate IPs, TURN credentials, or room JWTs.",
            "inputSchema": { "type": "object", "additionalProperties": false, "properties": {} }
        }),
        json!({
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
        }),
        json!({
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
                    "transport_mode": { "type": "string", "enum": ["text_stream", "legacy"] },
                    "reply_to_id": { "type": ["string", "null"] },
                    "attachment_ids": { "type": "array", "items": { "type": "string" } },
                    "mention_all": { "type": "boolean" },
                    "mention_identities": { "type": "array", "items": { "type": "string" } }
                }
            }
        }),
        json!({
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
        }),
        json!({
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
        }),
        json!({
            "name": "client_list_audio_devices",
            "description": "List available audio input/output devices and currently selected device IDs.",
            "inputSchema": { "type": "object", "additionalProperties": false, "properties": {} }
        }),
        json!({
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
        }),
        json!({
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
        }),
        json!({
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
        }),
        json!({
            "name": "get_audio_health",
            "description": "Read the client's strictly redacted audio health snapshot (5s watchdog stall state, recovery backoff status, and bidirectional input/output callback latency histogram with P95/P99 microseconds). Read-only, loopback/debug-only, and strictly redacted: never exposes raw IPs, JWTs, passwords, secrets, or audio samples.",
            "inputSchema": { "type": "object", "additionalProperties": false, "properties": {} }
        }),
        json!({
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
        }),
    ];
    tools.extend(tool_definitions_v2());
    Value::Array(tools)
}

fn tool_definitions_v2() -> Vec<Value> {
    vec![
        json!({
            "name": "client_send_dm",
            "description": "Send a cached 1:1 direct message to peer_identity without logging message text or peer identity in events or diagnostics logs.",
            "inputSchema": {
                "type": "object",
                "additionalProperties": false,
                "required": ["peer_identity", "text"],
                "properties": {
                    "peer_identity": { "type": "string", "minLength": 1 },
                    "text": { "type": "string", "minLength": 1 },
                    "sender": { "type": "string" },
                    "reply_to_id": { "type": ["string", "null"] },
                    "attachment_ids": { "type": "array", "items": { "type": "string" } }
                }
            }
        }),
        json!({
            "name": "client_list_dms",
            "description": "List direct message conversation summaries or cached messages for a specific peer_identity (limit clamped 1..200, default 50).",
            "inputSchema": {
                "type": "object",
                "additionalProperties": false,
                "properties": {
                    "peer_identity": { "type": "string" },
                    "limit": { "type": "integer", "minimum": 1, "maximum": 200, "default": 50 }
                }
            }
        }),
        json!({
            "name": "client_edit_message",
            "description": "Edit a non-deleted cached channel or direct message without logging message text in events.",
            "inputSchema": {
                "type": "object",
                "additionalProperties": false,
                "required": ["scope", "message_id", "text"],
                "properties": {
                    "scope": { "type": "string", "enum": ["channel", "direct"] },
                    "message_id": { "type": ["string", "integer"] },
                    "text": { "type": "string", "minLength": 1 },
                    "channel_id": { "type": "string" },
                    "peer_identity": { "type": "string" }
                }
            }
        }),
        json!({
            "name": "client_delete_message",
            "description": "Idempotently tombstone a cached channel or direct message, clearing text and attachments.",
            "inputSchema": {
                "type": "object",
                "additionalProperties": false,
                "required": ["scope", "message_id"],
                "properties": {
                    "scope": { "type": "string", "enum": ["channel", "direct"] },
                    "message_id": { "type": ["string", "integer"] },
                    "channel_id": { "type": "string" },
                    "peer_identity": { "type": "string" }
                }
            }
        }),
        json!({
            "name": "client_toggle_reaction",
            "description": "Idempotently add or remove an emoji reaction on a non-deleted cached channel or direct message.",
            "inputSchema": {
                "type": "object",
                "additionalProperties": false,
                "required": ["scope", "message_id", "emoji", "action"],
                "properties": {
                    "scope": { "type": "string", "enum": ["channel", "direct"] },
                    "message_id": { "type": ["string", "integer"] },
                    "emoji": { "type": "string", "minLength": 1 },
                    "action": { "type": "string", "enum": ["add", "remove"] },
                    "actor": { "type": "string" },
                    "channel_id": { "type": "string" },
                    "peer_identity": { "type": "string" }
                }
            }
        }),
        json!({
            "name": "client_set_typing",
            "description": "Set or clear typing indicator state for a channel or direct message target.",
            "inputSchema": {
                "type": "object",
                "additionalProperties": false,
                "required": ["scope", "target_id", "is_typing"],
                "properties": {
                    "scope": { "type": "string", "enum": ["channel", "direct"] },
                    "target_id": { "type": "string", "minLength": 1 },
                    "is_typing": { "type": "boolean" },
                    "identity": { "type": "string" }
                }
            }
        }),
        json!({
            "name": "client_mark_read",
            "description": "Monotonically advance the read cursor for a channel or direct conversation and update unread/mention counters.",
            "inputSchema": {
                "type": "object",
                "additionalProperties": false,
                "required": ["scope", "target_id", "last_read_message_id"],
                "properties": {
                    "scope": { "type": "string", "enum": ["channel", "direct"] },
                    "target_id": { "type": "string", "minLength": 1 },
                    "last_read_message_id": { "type": ["string", "integer"] }
                }
            }
        }),
        json!({
            "name": "client_set_social_relation",
            "description": "Upsert local friend, ignore, alias, and note social preferences for an identity.",
            "inputSchema": {
                "type": "object",
                "additionalProperties": false,
                "required": ["identity"],
                "properties": {
                    "identity": { "type": "string", "minLength": 1 },
                    "is_friend": { "type": "boolean" },
                    "is_ignored": { "type": "boolean" },
                    "alias": { "type": ["string", "null"] },
                    "note": { "type": ["string", "null"] }
                }
            }
        }),
        json!({
            "name": "client_set_channel_preference",
            "description": "Update local pinned/hidden channel preferences and show_hidden_channels flag.",
            "inputSchema": {
                "type": "object",
                "additionalProperties": false,
                "properties": {
                    "channel_id": { "type": "string" },
                    "pinned": { "type": "boolean" },
                    "hidden": { "type": "boolean" },
                    "show_hidden_channels": { "type": "boolean" }
                }
            }
        }),
        json!({
            "name": "client_get_voice_ai",
            "description": "Return the current client Voice AI configuration snapshot.",
            "inputSchema": { "type": "object", "additionalProperties": false, "properties": {} }
        }),
        json!({
            "name": "client_set_voice_ai",
            "description": "Update client Voice AI tier, BVC level, AEC mode, RNNoise, priority ducking (duck_factor clamped 0.0..1.0), and TTS settings.",
            "inputSchema": {
                "type": "object",
                "additionalProperties": false,
                "properties": {
                    "tier": { "type": "string", "enum": ["off", "standard", "enhanced", "ultra"] },
                    "bvc_level": { "type": "string", "enum": ["off", "low", "medium", "high"] },
                    "aec_mode": { "type": "string", "enum": ["software_aec3", "system", "off"] },
                    "rnnoise_enabled": { "type": "boolean" },
                    "priority_ducking_enabled": { "type": "boolean" },
                    "duck_factor": { "type": "number", "minimum": 0.0, "maximum": 1.0 },
                    "tts_enabled": { "type": "boolean" }
                }
            }
        }),
        json!({
            "name": "client_set_loopback",
            "description": "Configure local or server loopback mode and gain (clamped 0.0..2.0).",
            "inputSchema": {
                "type": "object",
                "additionalProperties": false,
                "required": ["mode"],
                "properties": {
                    "mode": { "type": "string", "enum": ["off", "local", "server"] },
                    "gain": { "type": "number", "minimum": 0.0, "maximum": 2.0 }
                }
            }
        }),
        json!({
            "name": "client_set_live_stage",
            "description": "Update Live Stage layout mode, focused stream, and simulated streams. Never stores or returns WHIP stream keys or ingest URLs.",
            "inputSchema": {
                "type": "object",
                "additionalProperties": false,
                "properties": {
                    "layout_mode": { "type": "string", "enum": ["hidden", "grid", "spotlight"] },
                    "focused_stream_id": { "type": ["string", "null"] },
                    "simulate_stream": {
                        "type": ["object", "null"],
                        "additionalProperties": false,
                        "required": ["action", "id"],
                        "properties": {
                            "action": { "type": "string", "enum": ["upsert", "remove"] },
                            "id": { "type": "string", "minLength": 1 },
                            "participant_identity": { "type": "string" },
                            "source": { "type": "string", "enum": ["screen_share", "whip"] },
                            "title": { "type": "string" },
                            "status": { "type": "string", "enum": ["live", "pending", "ended"] }
                        }
                    }
                }
            }
        }),
        json!({
            "name": "client_get_unread_summary",
            "description": "Return aggregated unread and @mention counts across channels and direct messages.",
            "inputSchema": { "type": "object", "additionalProperties": false, "properties": {} }
        }),
    ]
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
        },
        {
            "uri": "mumbo-client://direct-messages",
            "name": "Client Direct Messages",
            "mimeType": "application/json",
            "description": "Cached 1:1 direct message conversations, messages by peer, active DM typers, and total DM count."
        },
        {
            "uri": "mumbo-client://social",
            "name": "Client Social Preferences",
            "mimeType": "application/json",
            "description": "Local friend/ignore/alias/note relations and pinned/hidden channel preferences."
        },
        {
            "uri": "mumbo-client://voice-ai",
            "name": "Client Voice AI & Loopback",
            "mimeType": "application/json",
            "description": "Voice AI configuration snapshot and loopback diagnostic status."
        },
        {
            "uri": "mumbo-client://live-stage",
            "name": "Client Live Stage",
            "mimeType": "application/json",
            "description": "Sanitized Live Stage layout and stream metadata strictly excluding WHIP stream keys and ingest URLs."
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
        assert_eq!(tools["result"]["tools"].as_array().unwrap().len(), 35);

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
        assert_eq!(
            res_list["result"]["resources"].as_array().unwrap().len(),
            12
        );
        for uri in [
            "mumbo-client://state",
            "mumbo-client://channels",
            "mumbo-client://participants",
            "mumbo-client://events",
            "mumbo-client://media-qos",
            "mumbo-client://chat",
            "mumbo-client://audio",
            "mumbo-client://audio-health",
            "mumbo-client://direct-messages",
            "mumbo-client://social",
            "mumbo-client://voice-ai",
            "mumbo-client://live-stage",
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

    #[derive(Default)]
    struct V2HookCounts {
        dm_sent: usize,
        edits: usize,
        deletes: usize,
        reactions: usize,
        typings: usize,
        mark_reads: usize,
        social_updates: usize,
        channel_prefs: usize,
        voice_ai_updates: usize,
        loopback_updates: usize,
        live_stage_updates: usize,
    }

    struct V2HookRecorder(std::sync::Arc<std::sync::Mutex<V2HookCounts>>);

    impl ClientActionHandler for V2HookRecorder {
        fn on_send_dm(&mut self, _msg: &ClientDirectMessage) {
            self.0.lock().unwrap().dm_sent += 1;
        }
        fn on_edit_message(&mut self, _s: &str, _t: &str, _m: &str, _text: &str) {
            self.0.lock().unwrap().edits += 1;
        }
        fn on_delete_message(&mut self, _s: &str, _t: &str, _m: &str) {
            self.0.lock().unwrap().deletes += 1;
        }
        fn on_toggle_reaction(
            &mut self,
            _s: &str,
            _t: &str,
            _m: &str,
            _e: &str,
            _a: &str,
            _actor: &str,
        ) {
            self.0.lock().unwrap().reactions += 1;
        }
        fn on_typing(&mut self, _s: &str, _t: &str, _id: &str, _is_typing: bool) {
            self.0.lock().unwrap().typings += 1;
        }
        fn on_mark_read(&mut self, _s: &str, _t: &str, _last_read: &str) {
            self.0.lock().unwrap().mark_reads += 1;
        }
        fn on_social_relation(&mut self, _rel: &SocialRelation) {
            self.0.lock().unwrap().social_updates += 1;
        }
        fn on_channel_preference(&mut self, _p: &[String], _h: &[String], _show: bool) {
            self.0.lock().unwrap().channel_prefs += 1;
        }
        fn on_voice_ai(&mut self, _va: &VoiceAiSettings) {
            self.0.lock().unwrap().voice_ai_updates += 1;
        }
        fn on_loopback(&mut self, _lb: &LoopbackStatus) {
            self.0.lock().unwrap().loopback_updates += 1;
        }
        fn on_live_stage(&mut self, _stage: &LiveStageSnapshot) {
            self.0.lock().unwrap().live_stage_updates += 1;
        }
    }

    struct PartialLegacyHandler;
    impl ClientActionHandler for PartialLegacyHandler {
        fn on_select_channel(&mut self, _channel_id: &str) {}
    }

    #[test]
    fn canonical_v2_covers_all_14_tools_4_resources_and_backward_compat() {
        // Ensure existing partial implementors still compile with default no-op v2 hooks.
        let _legacy = ClientMcpServer::with_handler("desktop", Box::new(PartialLegacyHandler));

        // Ensure legacy JSON deserializes cleanly into extended structs.
        let legacy_state: ClientDebugState = serde_json::from_value(json!({
            "platform": "desktop",
            "server_url": null,
            "connection_state": { "status": "disconnected" },
            "selected_channel_id": null,
            "identity": null,
            "is_muted": false,
            "is_deafened": false,
            "transmit_mode": "vad",
            "is_transmitting": false,
            "channel_count": 0,
            "participant_count": 0,
            "chat_count": 0,
            "bookmark_count": 0,
            "event_count": 1
        }))
        .expect("backward-compatible ClientDebugState");
        assert_eq!(legacy_state.dm_count, 0);
        assert_eq!(legacy_state.loopback_mode, "off");
        assert_eq!(legacy_state.stage_layout_mode, "hidden");
        assert_eq!(legacy_state.voice_ai_tier, "off");

        let legacy_chat: ClientChatMessage = serde_json::from_value(json!({
            "id": 42,
            "channel_id": "gen",
            "sender": "alice",
            "text": "hi",
            "transport_mode": "text_stream",
            "timestamp_ms": 1234
        }))
        .expect("backward-compatible ClientChatMessage");
        assert_eq!(legacy_chat.scope, "channel");
        assert!(legacy_chat.attachment_ids.is_empty());
        assert!(legacy_chat.reactions.is_empty());
        assert!(!legacy_chat.deleted);

        let hooks = std::sync::Arc::new(std::sync::Mutex::new(V2HookCounts::default()));
        let mut srv = ClientMcpServer::with_handler(
            "desktop",
            Box::new(V2HookRecorder(std::sync::Arc::clone(&hooks))),
        );

        // Verify exact counts and unique names/URIs.
        let tools_resp = rpc(
            &mut srv,
            json!({ "jsonrpc": "2.0", "id": 1, "method": "tools/list" }),
        )
        .unwrap();
        let tool_names: BTreeSet<String> = tools_resp["result"]["tools"]
            .as_array()
            .unwrap()
            .iter()
            .map(|t| t["name"].as_str().unwrap().to_string())
            .collect();
        assert_eq!(tool_names.len(), 35);
        for name in [
            "client_send_dm",
            "client_list_dms",
            "client_edit_message",
            "client_delete_message",
            "client_toggle_reaction",
            "client_set_typing",
            "client_mark_read",
            "client_set_social_relation",
            "client_set_channel_preference",
            "client_get_voice_ai",
            "client_set_voice_ai",
            "client_set_loopback",
            "client_set_live_stage",
            "client_get_unread_summary",
        ] {
            assert!(tool_names.contains(name), "missing tool: {name}");
        }

        let res_resp = rpc(
            &mut srv,
            json!({ "jsonrpc": "2.0", "id": 2, "method": "resources/list" }),
        )
        .unwrap();
        let res_uris: BTreeSet<String> = res_resp["result"]["resources"]
            .as_array()
            .unwrap()
            .iter()
            .map(|r| r["uri"].as_str().unwrap().to_string())
            .collect();
        assert_eq!(res_uris.len(), 12);
        for uri in [
            "mumbo-client://direct-messages",
            "mumbo-client://social",
            "mumbo-client://voice-ai",
            "mumbo-client://live-stage",
        ] {
            assert!(res_uris.contains(uri), "missing resource: {uri}");
        }

        // Initial Voice AI defaults.
        let vai0 = rpc(
            &mut srv,
            json!({
                "jsonrpc": "2.0", "id": 3, "method": "tools/call",
                "params": { "name": "client_get_voice_ai", "arguments": {} }
            }),
        )
        .unwrap();
        let vai0_sc = &vai0["result"]["structuredContent"];
        assert_eq!(vai0_sc["tier"], "off");
        assert_eq!(vai0_sc["bvc_level"], "off");
        assert_eq!(vai0_sc["aec_mode"], "software_aec3");
        assert_eq!(vai0_sc["rnnoise_enabled"], false);
        assert_eq!(vai0_sc["priority_ducking_enabled"], false);
        assert_eq!(vai0_sc["duck_factor"], 0.35);
        assert_eq!(vai0_sc["tts_enabled"], false);
        assert_eq!(vai0_sc["runtime_active"], false);
        assert!(vai0_sc["fallback_reason"].is_null());

        // Set Voice AI with clamping and enum validation.
        let bad_vai = rpc(
            &mut srv,
            json!({
                "jsonrpc": "2.0", "id": 4, "method": "tools/call",
                "params": { "name": "client_set_voice_ai", "arguments": { "tier": "turbo" } }
            }),
        )
        .unwrap();
        assert_eq!(bad_vai["result"]["isError"], true);

        let vai1 = rpc(
            &mut srv,
            json!({
                "jsonrpc": "2.0", "id": 5, "method": "tools/call",
                "params": {
                    "name": "client_set_voice_ai",
                    "arguments": {
                        "tier": "enhanced",
                        "bvc_level": "high",
                        "aec_mode": "system",
                        "rnnoise_enabled": true,
                        "priority_ducking_enabled": true,
                        "duck_factor": 2.5,
                        "tts_enabled": true
                    }
                }
            }),
        )
        .unwrap();
        let vai1_sc = &vai1["result"]["structuredContent"];
        assert_eq!(vai1_sc["duck_factor"], 1.0);
        assert_eq!(vai1_sc["runtime_active"], true);

        // Deafened => muted & loopback output_muted.
        let _ = rpc(
            &mut srv,
            json!({
                "jsonrpc": "2.0", "id": 6, "method": "tools/call",
                "params": { "name": "client_set_audio_state", "arguments": { "deafened": true } }
            }),
        );
        let lb = rpc(
            &mut srv,
            json!({
                "jsonrpc": "2.0", "id": 7, "method": "tools/call",
                "params": { "name": "client_set_loopback", "arguments": { "mode": "local", "gain": 9.0 } }
            }),
        )
        .unwrap();
        let lb_sc = &lb["result"]["structuredContent"];
        assert_eq!(lb_sc["mode"], "local");
        assert_eq!(lb_sc["gain"], 2.0);
        assert_eq!(lb_sc["is_active"], true);
        assert_eq!(lb_sc["output_muted"], true);

        // Social relation & ignore helper.
        let rel = rpc(
            &mut srv,
            json!({
                "jsonrpc": "2.0", "id": 8, "method": "tools/call",
                "params": {
                    "name": "client_set_social_relation",
                    "arguments": { "identity": "mallory", "is_ignored": true, "alias": "M", "note": "noisy" }
                }
            }),
        )
        .unwrap();
        assert_eq!(rel["result"]["structuredContent"]["is_ignored"], true);
        assert!(srv.is_sender_ignored("mallory"));
        let rel_clear = rpc(
            &mut srv,
            json!({
                "jsonrpc": "2.0", "id": 9, "method": "tools/call",
                "params": {
                    "name": "client_set_social_relation",
                    "arguments": { "identity": "mallory", "alias": "", "note": null }
                }
            }),
        )
        .unwrap();
        assert!(rel_clear["result"]["structuredContent"]
            .get("alias")
            .is_none());
        assert!(rel_clear["result"]["structuredContent"]
            .get("note")
            .is_none());

        // Channel presentation_kind matrix & connect guard.
        let sync = rpc(
            &mut srv,
            json!({
                "jsonrpc": "2.0", "id": 10, "method": "tools/call",
                "params": {
                    "name": "client_sync_channels",
                    "arguments": {
                        "channels": [
                            { "id": "cat", "name": "Lobby Group", "room_name": "mumbo-cat", "has_password": true, "my_permissions": { "enter": false } },
                            { "id": "sub", "parent_id": "cat", "name": "Secret", "room_name": "mumbo-sub", "has_password": true, "my_permissions": { "speak": false } },
                            { "id": "staff", "name": "Staff Only", "room_name": "mumbo-staff", "my_permissions": { "enter": false } },
                            { "id": "open", "name": "Open", "room_name": "mumbo-open" }
                        ]
                    }
                }
            }),
        )
        .unwrap();
        let tree_val = &sync["result"]["structuredContent"]["tree"];
        assert!(!tree_val.to_string().contains("is_category"));
        let find_node = |id: &str| {
            tree_val
                .as_array()
                .unwrap()
                .iter()
                .find(|n| n["channel"]["id"] == id)
                .unwrap()
        };
        assert_eq!(find_node("cat")["presentation_kind"], "category_folder");
        assert_eq!(find_node("cat")["is_enterable"], false);
        assert_eq!(
            find_node("cat")["children"][0]["presentation_kind"],
            "password_channel"
        );
        assert_eq!(find_node("cat")["children"][0]["is_enterable"], true);
        assert_eq!(
            find_node("staff")["presentation_kind"],
            "restricted_channel"
        );
        assert_eq!(find_node("staff")["is_enterable"], false);
        assert_eq!(find_node("open")["presentation_kind"], "channel");
        assert_eq!(find_node("open")["is_enterable"], true);

        let blocked_conn = rpc(
            &mut srv,
            json!({
                "jsonrpc": "2.0", "id": 11, "method": "tools/call",
                "params": {
                    "name": "client_connect",
                    "arguments": {
                        "channel_id": "cat",
                        "room_name": "mumbo-cat",
                        "url": "ws://127.0.0.1:7880",
                        "token": "jwt-must-not-leak",
                        "identity": "alice"
                    }
                }
            }),
        )
        .unwrap();
        assert_eq!(blocked_conn["result"]["isError"], true);
        assert!(blocked_conn["result"]["content"][0]["text"]
            .as_str()
            .unwrap()
            .contains("not enterable"));

        let ok_conn = rpc(
            &mut srv,
            json!({
                "jsonrpc": "2.0", "id": 12, "method": "tools/call",
                "params": {
                    "name": "client_connect",
                    "arguments": {
                        "channel_id": "open",
                        "room_name": "mumbo-open",
                        "url": "ws://127.0.0.1:7880",
                        "token": "jwt-must-not-leak",
                        "identity": "alice"
                    }
                }
            }),
        )
        .unwrap();
        assert!(ok_conn["result"].get("isError").is_none());

        // Channel preferences.
        let bad_pref = rpc(
            &mut srv,
            json!({
                "jsonrpc": "2.0", "id": 13, "method": "tools/call",
                "params": { "name": "client_set_channel_preference", "arguments": { "pinned": true } }
            }),
        )
        .unwrap();
        assert_eq!(bad_pref["result"]["isError"], true);
        let pref = rpc(
            &mut srv,
            json!({
                "jsonrpc": "2.0", "id": 14, "method": "tools/call",
                "params": {
                    "name": "client_set_channel_preference",
                    "arguments": { "channel_id": "open", "pinned": true, "hidden": true, "show_hidden_channels": true }
                }
            }),
        )
        .unwrap();
        assert_eq!(
            pref["result"]["structuredContent"]["pinned_channel_ids"],
            json!(["open"])
        );
        assert_eq!(
            pref["result"]["structuredContent"]["hidden_channel_ids"],
            json!(["open"])
        );
        assert_eq!(
            pref["result"]["structuredContent"]["show_hidden_channels"],
            true
        );

        // Channel chat unread + mention tracking, reactions, edit, idempotent delete.
        let c1 = rpc(
            &mut srv,
            json!({
                "jsonrpc": "2.0", "id": 15, "method": "tools/call",
                "params": {
                    "name": "client_send_chat",
                    "arguments": {
                        "channel_id": "sub",
                        "sender": "bob",
                        "text": "secret-chat-body-1",
                        "mention_identities": ["alice"],
                        "attachment_ids": ["att-1"]
                    }
                }
            }),
        )
        .unwrap();
        let c1_id = c1["result"]["structuredContent"]["id"].as_u64().unwrap();
        assert_eq!(c1["result"]["structuredContent"]["scope"], "channel");
        assert_eq!(
            c1["result"]["structuredContent"]["attachment_ids"],
            json!(["att-1"])
        );
        assert_eq!(c1["result"]["structuredContent"]["reactions"], json!([]));
        assert_eq!(c1["result"]["structuredContent"]["deleted"], false);

        let _c2 = rpc(
            &mut srv,
            json!({
                "jsonrpc": "2.0", "id": 16, "method": "tools/call",
                "params": {
                    "name": "client_send_chat",
                    "arguments": { "channel_id": "sub", "sender": "bob", "text": "ping all", "mention_all": true }
                }
            }),
        )
        .unwrap();

        // Reactions reject slashes and sort deterministically.
        let bad_emoji = rpc(
            &mut srv,
            json!({
                "jsonrpc": "2.0", "id": 17, "method": "tools/call",
                "params": {
                    "name": "client_toggle_reaction",
                    "arguments": { "scope": "channel", "channel_id": "sub", "message_id": c1_id, "emoji": "bad/emoji", "action": "add" }
                }
            }),
        )
        .unwrap();
        assert_eq!(bad_emoji["result"]["isError"], true);
        let _ = rpc(
            &mut srv,
            json!({
                "jsonrpc": "2.0", "id": 18, "method": "tools/call",
                "params": {
                    "name": "client_toggle_reaction",
                    "arguments": { "scope": "channel", "channel_id": "sub", "message_id": c1_id.to_string(), "emoji": "🔥", "action": "add" }
                }
            }),
        );
        let react_add = rpc(
            &mut srv,
            json!({
                "jsonrpc": "2.0", "id": 19, "method": "tools/call",
                "params": {
                    "name": "client_toggle_reaction",
                    "arguments": { "scope": "channel", "channel_id": "sub", "message_id": c1_id, "emoji": "👍", "action": "add" }
                }
            }),
        )
        .unwrap();
        assert_eq!(
            react_add["result"]["structuredContent"]["reactions"][0]["emoji"],
            "👍"
        );
        assert_eq!(
            react_add["result"]["structuredContent"]["reactions"][0]["reacted_by_me"],
            true
        );
        assert_eq!(
            react_add["result"]["structuredContent"]["reactions"][1]["emoji"],
            "🔥"
        );

        // DM send, list, limit clamp, edit, delete, typing, mark_read.
        let dm1 = rpc(
            &mut srv,
            json!({
                "jsonrpc": "2.0", "id": 20, "method": "tools/call",
                "params": {
                    "name": "client_send_dm",
                    "arguments": { "peer_identity": "secret-peer-bob", "sender": "secret-peer-bob", "text": "top-secret-dm-body", "reply_to_id": "dm-0", "attachment_ids": ["a1"] }
                }
            }),
        )
        .unwrap();
        let dm1_id = dm1["result"]["structuredContent"]["message"]["id"]
            .as_str()
            .unwrap()
            .to_string();
        assert_eq!(dm1["result"]["structuredContent"]["dm_count"], 1);
        assert_eq!(
            dm1["result"]["structuredContent"]["message"]["scope"],
            "direct"
        );

        let dm_list = rpc(
            &mut srv,
            json!({
                "jsonrpc": "2.0", "id": 21, "method": "tools/call",
                "params": { "name": "client_list_dms", "arguments": { "limit": 999 } }
            }),
        )
        .unwrap();
        assert_eq!(dm_list["result"]["structuredContent"]["count"], 1);
        assert_eq!(
            dm_list["result"]["structuredContent"]["conversations"][0]["unread_count"],
            1
        );

        let dm_edit = rpc(
            &mut srv,
            json!({
                "jsonrpc": "2.0", "id": 22, "method": "tools/call",
                "params": {
                    "name": "client_edit_message",
                    "arguments": { "scope": "direct", "peer_identity": "secret-peer-bob", "message_id": dm1_id, "text": "edited-secret-dm" }
                }
            }),
        )
        .unwrap();
        assert_eq!(
            dm_edit["result"]["structuredContent"]["message"]["text"],
            "edited-secret-dm"
        );
        assert!(dm_edit["result"]["structuredContent"]["message"]["edited_at_ms"].is_u64());

        let dm_del1 = rpc(
            &mut srv,
            json!({
                "jsonrpc": "2.0", "id": 23, "method": "tools/call",
                "params": {
                    "name": "client_delete_message",
                    "arguments": { "scope": "direct", "peer_identity": "secret-peer-bob", "message_id": dm1_id }
                }
            }),
        )
        .unwrap();
        assert_eq!(dm_del1["result"]["structuredContent"]["deleted"], true);
        assert_eq!(
            dm_del1["result"]["structuredContent"]["message"]["text"],
            ""
        );
        assert_eq!(
            dm_del1["result"]["structuredContent"]["message"]["attachment_ids"],
            json!([])
        );
        let ts1 = dm_del1["result"]["structuredContent"]["message"]["deleted_at_ms"]
            .as_u64()
            .unwrap();
        let dm_del2 = rpc(
            &mut srv,
            json!({
                "jsonrpc": "2.0", "id": 24, "method": "tools/call",
                "params": {
                    "name": "client_delete_message",
                    "arguments": { "scope": "direct", "peer_identity": "secret-peer-bob", "message_id": dm1_id }
                }
            }),
        )
        .unwrap();
        assert_eq!(
            dm_del2["result"]["structuredContent"]["message"]["deleted_at_ms"]
                .as_u64()
                .unwrap(),
            ts1
        );
        let edit_tombstone = rpc(
            &mut srv,
            json!({
                "jsonrpc": "2.0", "id": 25, "method": "tools/call",
                "params": {
                    "name": "client_edit_message",
                    "arguments": { "scope": "direct", "peer_identity": "secret-peer-bob", "message_id": dm1_id, "text": "nope" }
                }
            }),
        )
        .unwrap();
        assert_eq!(edit_tombstone["result"]["isError"], true);
        let react_tombstone = rpc(
            &mut srv,
            json!({
                "jsonrpc": "2.0", "id": 26, "method": "tools/call",
                "params": {
                    "name": "client_toggle_reaction",
                    "arguments": { "scope": "direct", "peer_identity": "secret-peer-bob", "message_id": dm1_id, "emoji": "👍", "action": "add" }
                }
            }),
        )
        .unwrap();
        assert_eq!(react_tombstone["result"]["isError"], true);

        // Typing indicators.
        let ty_on = rpc(
            &mut srv,
            json!({
                "jsonrpc": "2.0", "id": 27, "method": "tools/call",
                "params": { "name": "client_set_typing", "arguments": { "scope": "direct", "target_id": "secret-peer-bob", "is_typing": true, "identity": "secret-peer-bob" } }
            }),
        )
        .unwrap();
        assert_eq!(
            ty_on["result"]["structuredContent"]["active_typers"],
            json!(["secret-peer-bob"])
        );

        // Unread summary before & after monotonic mark_read.
        let unread_before = rpc(
            &mut srv,
            json!({
                "jsonrpc": "2.0", "id": 28, "method": "tools/call",
                "params": { "name": "client_get_unread_summary", "arguments": {} }
            }),
        )
        .unwrap();
        assert_eq!(
            unread_before["result"]["structuredContent"]["total_unread_count"],
            3
        );
        assert_eq!(
            unread_before["result"]["structuredContent"]["total_unread_mention_count"],
            2
        );
        let mr1 = rpc(
            &mut srv,
            json!({
                "jsonrpc": "2.0", "id": 29, "method": "tools/call",
                "params": { "name": "client_mark_read", "arguments": { "scope": "channel", "target_id": "sub", "last_read_message_id": c1_id.to_string() } }
            }),
        )
        .unwrap();
        assert_eq!(mr1["result"]["structuredContent"]["unread_count"], 1);
        assert_eq!(
            mr1["result"]["structuredContent"]["unread_mention_count"],
            1
        );
        let mr_dm = rpc(
            &mut srv,
            json!({
                "jsonrpc": "2.0", "id": 30, "method": "tools/call",
                "params": { "name": "client_mark_read", "arguments": { "scope": "direct", "target_id": "secret-peer-bob", "last_read_message_id": dm1_id } }
            }),
        )
        .unwrap();
        assert_eq!(mr_dm["result"]["structuredContent"]["unread_count"], 0);

        // Monotonic guard: advancing to an earlier ID does not regress.
        let mr_c2 = rpc(
            &mut srv,
            json!({
                "jsonrpc": "2.0", "id": 31, "method": "tools/call",
                "params": { "name": "client_mark_read", "arguments": { "scope": "channel", "target_id": "sub", "last_read_message_id": (c1_id + 1).to_string() } }
            }),
        )
        .unwrap();
        assert_eq!(mr_c2["result"]["structuredContent"]["unread_count"], 0);
        let mr_regress = rpc(
            &mut srv,
            json!({
                "jsonrpc": "2.0", "id": 32, "method": "tools/call",
                "params": { "name": "client_mark_read", "arguments": { "scope": "channel", "target_id": "sub", "last_read_message_id": c1_id.to_string() } }
            }),
        )
        .unwrap();
        assert_eq!(
            mr_regress["result"]["structuredContent"]["last_read_message_id"],
            (c1_id + 1).to_string()
        );
        assert_eq!(mr_regress["result"]["structuredContent"]["unread_count"], 0);

        // Live stage upsert, focus clear on remove, and WHIP secret rejection/omission.
        let bad_stage = rpc(
            &mut srv,
            json!({
                "jsonrpc": "2.0", "id": 33, "method": "tools/call",
                "params": { "name": "client_set_live_stage", "arguments": { "layout_mode": "theater" } }
            }),
        )
        .unwrap();
        assert_eq!(bad_stage["result"]["isError"], true);
        let stage = rpc(
            &mut srv,
            json!({
                "jsonrpc": "2.0", "id": 34, "method": "tools/call",
                "params": {
                    "name": "client_set_live_stage",
                    "arguments": {
                        "layout_mode": "spotlight",
                        "focused_stream_id": "s1",
                        "simulate_stream": {
                            "action": "upsert",
                            "id": "s1",
                            "participant_identity": "bob",
                            "source": "whip",
                            "title": "Demo",
                            "status": "live",
                            "stream_key": "whip-secret-key-999",
                            "ingest_url": "https://ingest.example.com/whip/secret"
                        }
                    }
                }
            }),
        )
        .unwrap();
        let stage_text = stage.to_string();
        assert!(!stage_text.contains("whip-secret-key-999"));
        assert!(!stage_text.contains("ingest.example.com"));
        assert_eq!(stage["result"]["structuredContent"]["stream_count"], 1);

        // Check client_get_state additive fields.
        let state = rpc(
            &mut srv,
            json!({
                "jsonrpc": "2.0", "id": 35, "method": "tools/call",
                "params": { "name": "client_get_state", "arguments": {} }
            }),
        )
        .unwrap();
        let st = &state["result"]["structuredContent"];
        assert_eq!(st["dm_count"], 1);
        assert_eq!(st["total_unread_count"], 0);
        assert_eq!(st["total_unread_mention_count"], 0);
        assert_eq!(st["loopback_mode"], "local");
        assert_eq!(st["stage_layout_mode"], "spotlight");
        assert_eq!(st["voice_ai_tier"], "enhanced");

        // Read all 4 new v2 resources.
        for uri in [
            "mumbo-client://direct-messages",
            "mumbo-client://social",
            "mumbo-client://voice-ai",
            "mumbo-client://live-stage",
        ] {
            let rr = rpc(
                &mut srv,
                json!({ "jsonrpc": "2.0", "id": 36, "method": "resources/read", "params": { "uri": uri } }),
            )
            .unwrap();
            assert!(rr.get("error").is_none());
            let txt = rr["result"]["contents"][0]["text"].as_str().unwrap();
            assert!(!txt.contains("whip-secret-key-999"));
            assert!(!txt.contains("ingest.example.com"));
            assert!(!txt.contains("jwt-must-not-leak"));
        }

        // Remove focused stream clears focused_stream_id.
        let stage_rm = rpc(
            &mut srv,
            json!({
                "jsonrpc": "2.0", "id": 37, "method": "tools/call",
                "params": { "name": "client_set_live_stage", "arguments": { "simulate_stream": { "action": "remove", "id": "s1" } } }
            }),
        )
        .unwrap();
        assert!(stage_rm["result"]["structuredContent"]["focused_stream_id"].is_null());
        assert_eq!(stage_rm["result"]["structuredContent"]["stream_count"], 0);

        // Zero-leak check across events and diagnostics_logs.
        let events = rpc(
            &mut srv,
            json!({
                "jsonrpc": "2.0", "id": 38, "method": "tools/call",
                "params": { "name": "client_list_events", "arguments": { "limit": 256 } }
            }),
        )
        .unwrap();
        let logs = rpc(
            &mut srv,
            json!({
                "jsonrpc": "2.0", "id": 39, "method": "tools/call",
                "params": { "name": "query_diagnostics_logs", "arguments": { "limit": 256 } }
            }),
        )
        .unwrap();
        let combined = format!("{events}{logs}");
        for forbidden in [
            "jwt-must-not-leak",
            "whip-secret-key-999",
            "ingest.example.com",
            "secret-chat-body-1",
            "top-secret-dm-body",
            "edited-secret-dm",
            "secret-peer-bob",
        ] {
            assert!(
                !combined.contains(forbidden),
                "leaked sensitive string in events/diagnostics_logs: {forbidden}"
            );
        }

        // Manual diagnostics log redaction of stream_key / ingest_url.
        let _ = srv.record_diagnostics_log(
            DiagnosticsLogLevel::Warning,
            DiagnosticsLogCategory::Network,
            "whip failed stream_key=sk_live_abc123 ingest_url=https://ingest.test/app/key",
            BTreeMap::from([
                ("whip_stream_key".to_string(), "sk_meta_xyz".to_string()),
                (
                    "ingest_url".to_string(),
                    "https://ingest.test/meta".to_string(),
                ),
            ]),
        );
        let logs2 = rpc(
            &mut srv,
            json!({
                "jsonrpc": "2.0", "id": 40, "method": "tools/call",
                "params": { "name": "query_diagnostics_logs", "arguments": { "category": "network", "limit": 5 } }
            }),
        )
        .unwrap();
        let l2 = logs2.to_string();
        for forbidden in ["sk_live_abc123", "ingest.test", "sk_meta_xyz"] {
            assert!(!l2.contains(forbidden), "failed to redact: {forbidden}");
        }

        // Verify all 11 new ClientActionHandler hooks fired.
        let c = hooks.lock().unwrap();
        assert_eq!(c.dm_sent, 1);
        assert_eq!(c.edits, 1);
        assert_eq!(c.deletes, 2);
        assert_eq!(c.reactions, 2);
        assert_eq!(c.typings, 1);
        assert_eq!(c.mark_reads, 4);
        assert_eq!(c.social_updates, 2);
        assert_eq!(c.channel_prefs, 1);
        assert_eq!(c.voice_ai_updates, 1);
        assert_eq!(c.loopback_updates, 1);
        assert_eq!(c.live_stage_updates, 2);
    }
}
