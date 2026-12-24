//! Typed HTTP client for the Mumbo control plane (`protocol/openapi.yaml`).
//!
//! Uses a clean [`HttpTransport`] trait so unit tests run fully offline while
//! [`StdHttpTransport`] provides zero-extra-dependency `http://` networking via
//! `std::net::TcpStream` for local development and integration testing.

use std::collections::HashMap;
use std::fmt;
use std::io::{Read, Write};
use std::net::{TcpStream, ToSocketAddrs};
use std::sync::Arc;
use std::time::Duration;

use mumbo_core::{
    ApiErrorEnvelope, Channel, ChannelsResponse, CreateChannelRequest, HealthResponse,
    JoinTokenRequest, JoinTokenResponse, PresenceParticipant, PresenceResponse, ServerInfo,
};
use serde::de::DeserializeOwned;
use serde::{Deserialize, Serialize};

fn default_true() -> bool {
    true
}

/// Optional per-channel E2EE and media-ACL metadata parsed alongside
/// [`Channel`] without modifying `mumbo_core::Channel`.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct ChannelCapabilities {
    #[serde(default)]
    pub e2ee_enabled: bool,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub e2ee_mode: Option<String>,
    #[serde(default = "default_true")]
    pub allow_screen_share: bool,
    #[serde(default = "default_true")]
    pub allow_video: bool,
}

impl Default for ChannelCapabilities {
    fn default() -> Self {
        Self {
            e2ee_enabled: false,
            e2ee_mode: None,
            allow_screen_share: true,
            allow_video: true,
        }
    }
}

const DEFAULT_TIMEOUT: Duration = Duration::from_secs(10);
const MAX_RESPONSE_BYTES: usize = 4 * 1024 * 1024;

/// Errors returned by [`MumboApiClient`].
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum ApiError {
    InvalidBaseUrl(String),
    UnsupportedScheme(String),
    InvalidArgument(String),
    Transport(String),
    Json(String),
    Http {
        status: u16,
        code: String,
        message: String,
    },
}

impl fmt::Display for ApiError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            Self::InvalidBaseUrl(msg) => write!(f, "invalid base URL: {msg}"),
            Self::UnsupportedScheme(scheme) => write!(
                f,
                "unsupported URL scheme '{scheme}': built-in transport supports http:// only; supply a TLS-capable HttpTransport for https://"
            ),
            Self::InvalidArgument(msg) => write!(f, "invalid argument: {msg}"),
            Self::Transport(msg) => write!(f, "HTTP transport error: {msg}"),
            Self::Json(msg) => write!(f, "JSON error: {msg}"),
            Self::Http {
                status,
                code,
                message,
            } => write!(f, "Mumbo API error ({status} {code}): {message}"),
        }
    }
}

impl std::error::Error for ApiError {}

/// Outgoing HTTP request descriptor passed to [`HttpTransport`].
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct HttpRequest {
    pub method: String,
    pub url: String,
    pub body: Option<Vec<u8>>,
}

/// Raw HTTP response returned by [`HttpTransport`].
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct HttpResponse {
    pub status: u16,
    pub body: Vec<u8>,
}

/// Pluggable HTTP transport for [`MumboApiClient`].
pub trait HttpTransport: Send + Sync {
    fn send(&self, request: &HttpRequest) -> Result<HttpResponse, ApiError>;
}

/// Minimal zero-dependency HTTP/1.1 transport supporting `http://` URLs.
#[derive(Debug, Clone)]
pub struct StdHttpTransport {
    timeout: Duration,
}

impl Default for StdHttpTransport {
    fn default() -> Self {
        Self {
            timeout: DEFAULT_TIMEOUT,
        }
    }
}

impl StdHttpTransport {
    pub fn new(timeout: Duration) -> Self {
        Self { timeout }
    }
}

impl HttpTransport for StdHttpTransport {
    fn send(&self, request: &HttpRequest) -> Result<HttpResponse, ApiError> {
        if !is_valid_http_token(&request.method) {
            return Err(ApiError::InvalidArgument(format!(
                "invalid HTTP method '{}'",
                request.method
            )));
        }
        let parsed = ParsedUrl::parse(&request.url)?;
        let addr_str = format!("{}:{}", parsed.connect_host(), parsed.port);
        let mut addrs = addr_str
            .to_socket_addrs()
            .map_err(|err| ApiError::Transport(format!("resolve {addr_str}: {err}")))?;
        let sock_addr = addrs
            .next()
            .ok_or_else(|| ApiError::Transport(format!("no addresses resolved for {addr_str}")))?;

        let mut stream = TcpStream::connect_timeout(&sock_addr, self.timeout)
            .map_err(|err| ApiError::Transport(format!("connect {addr_str}: {err}")))?;
        let _ = stream.set_read_timeout(Some(self.timeout));
        let _ = stream.set_write_timeout(Some(self.timeout));

        let mut raw = format!(
            "{} {} HTTP/1.1\r\nHost: {}\r\nAccept: application/json\r\nConnection: close\r\n",
            request.method,
            parsed.path_and_query,
            parsed.host_header()
        );
        if let Some(body) = &request.body {
            raw.push_str("Content-Type: application/json\r\n");
            raw.push_str(&format!("Content-Length: {}\r\n", body.len()));
        }
        raw.push_str("\r\n");

        stream
            .write_all(raw.as_bytes())
            .map_err(|err| ApiError::Transport(format!("write request headers: {err}")))?;
        if let Some(body) = &request.body {
            stream
                .write_all(body)
                .map_err(|err| ApiError::Transport(format!("write request body: {err}")))?;
        }
        stream
            .flush()
            .map_err(|err| ApiError::Transport(format!("flush request: {err}")))?;

        let mut buf = Vec::new();
        stream
            .take((MAX_RESPONSE_BYTES + 1) as u64)
            .read_to_end(&mut buf)
            .map_err(|err| ApiError::Transport(format!("read response: {err}")))?;
        if buf.len() > MAX_RESPONSE_BYTES {
            return Err(ApiError::Transport(
                "response exceeded 4 MiB safety limit".to_string(),
            ));
        }

        parse_http_response(&buf)
    }
}

/// Typed client for `protocol/openapi.yaml` endpoints.
#[derive(Clone)]
pub struct MumboApiClient {
    base_url: String,
    transport: Arc<dyn HttpTransport>,
}

impl MumboApiClient {
    /// Creates a client backed by [`StdHttpTransport`].
    pub fn new(base_url: &str) -> Result<Self, ApiError> {
        Self::with_transport(base_url, Arc::new(StdHttpTransport::default()))
    }

    /// Creates a client backed by a custom [`HttpTransport`].
    pub fn with_transport(
        base_url: &str,
        transport: Arc<dyn HttpTransport>,
    ) -> Result<Self, ApiError> {
        let normalized = normalize_base_url(base_url)?;
        Ok(Self {
            base_url: normalized,
            transport,
        })
    }

    /// Returns the normalized base URL (without trailing slash).
    pub fn base_url(&self) -> &str {
        &self.base_url
    }

    /// `GET /healthz`
    pub fn health(&self) -> Result<HealthResponse, ApiError> {
        self.get_json("/healthz")
    }

    /// `GET /api/v1/server`
    pub fn server_info(&self) -> Result<ServerInfo, ApiError> {
        self.get_json("/api/v1/server")
    }

    /// `GET /api/v1/channels`
    pub fn list_channels(&self) -> Result<Vec<Channel>, ApiError> {
        let resp: ChannelsResponse = self.get_json("/api/v1/channels")?;
        Ok(resp.channels)
    }

    /// `GET /api/v1/channels`, also parsing optional E2EE and media-ACL fields
    /// into a per-channel capability map for backward-compatible badge display.
    pub fn list_channels_with_capabilities(
        &self,
    ) -> Result<(Vec<Channel>, HashMap<String, ChannelCapabilities>), ApiError> {
        let raw: serde_json::Value = self.get_json("/api/v1/channels")?;
        let items = raw
            .get("channels")
            .and_then(|v| v.as_array())
            .ok_or_else(|| {
                ApiError::Json("decode response: missing 'channels' array".to_string())
            })?;

        let mut channels = Vec::with_capacity(items.len());
        let mut capabilities = HashMap::with_capacity(items.len());
        for item in items {
            let channel: Channel = serde_json::from_value(item.clone())
                .map_err(|err| ApiError::Json(format!("decode channel: {err}")))?;
            let caps: ChannelCapabilities =
                serde_json::from_value(item.clone()).unwrap_or_default();
            capabilities.insert(channel.id.clone(), caps);
            channels.push(channel);
        }
        Ok((channels, capabilities))
    }

    /// `POST /api/v1/channels`
    pub fn create_channel(&self, request: &CreateChannelRequest) -> Result<Channel, ApiError> {
        if request.name.trim().is_empty() {
            return Err(ApiError::InvalidArgument(
                "channel name must not be empty".to_string(),
            ));
        }
        self.post_json("/api/v1/channels", request)
    }

    /// `DELETE /api/v1/channels/{id}`
    pub fn delete_channel(&self, channel_id: &str) -> Result<(), ApiError> {
        let trimmed = channel_id.trim();
        if trimmed.is_empty() {
            return Err(ApiError::InvalidArgument(
                "channel id must not be empty".to_string(),
            ));
        }
        let encoded = percent_encode_path_segment(trimmed);
        let resp = self.transport.send(&HttpRequest {
            method: "DELETE".to_string(),
            url: format!("{}/api/v1/channels/{encoded}", self.base_url),
            body: None,
        })?;
        ensure_success(&resp)
    }

    /// `POST /api/v1/channels/{id}/token`
    pub fn request_join_token(
        &self,
        channel_id: &str,
        request: &JoinTokenRequest,
    ) -> Result<JoinTokenResponse, ApiError> {
        let trimmed = channel_id.trim();
        if trimmed.is_empty() {
            return Err(ApiError::InvalidArgument(
                "channel id must not be empty".to_string(),
            ));
        }
        if request.identity.trim().is_empty() {
            return Err(ApiError::InvalidArgument(
                "identity must not be empty".to_string(),
            ));
        }
        let encoded = percent_encode_path_segment(trimmed);
        self.post_json(&format!("/api/v1/channels/{encoded}/token"), request)
    }

    /// `GET /api/v1/presence`
    pub fn list_presence(&self) -> Result<Vec<PresenceParticipant>, ApiError> {
        let resp: PresenceResponse = self.get_json("/api/v1/presence")?;
        Ok(resp.participants)
    }

    fn get_json<T: DeserializeOwned>(&self, path: &str) -> Result<T, ApiError> {
        let resp = self.transport.send(&HttpRequest {
            method: "GET".to_string(),
            url: format!("{}{path}", self.base_url),
            body: None,
        })?;
        decode_json_response(&resp)
    }

    fn post_json<B: Serialize, T: DeserializeOwned>(
        &self,
        path: &str,
        payload: &B,
    ) -> Result<T, ApiError> {
        let body = serde_json::to_vec(payload)
            .map_err(|err| ApiError::Json(format!("encode request: {err}")))?;
        let resp = self.transport.send(&HttpRequest {
            method: "POST".to_string(),
            url: format!("{}{path}", self.base_url),
            body: Some(body),
        })?;
        decode_json_response(&resp)
    }
}

fn ensure_success(resp: &HttpResponse) -> Result<(), ApiError> {
    if (200..300).contains(&resp.status) {
        return Ok(());
    }
    Err(build_http_error(resp))
}

fn decode_json_response<T: DeserializeOwned>(resp: &HttpResponse) -> Result<T, ApiError> {
    ensure_success(resp)?;
    serde_json::from_slice(&resp.body)
        .map_err(|err| ApiError::Json(format!("decode response: {err}")))
}

fn build_http_error(resp: &HttpResponse) -> ApiError {
    if let Ok(envelope) = serde_json::from_slice::<ApiErrorEnvelope>(&resp.body) {
        return ApiError::Http {
            status: resp.status,
            code: envelope.error.code,
            message: envelope.error.message,
        };
    }
    let fallback = String::from_utf8_lossy(&resp.body).trim().to_string();
    ApiError::Http {
        status: resp.status,
        code: "http_error".to_string(),
        message: if fallback.is_empty() {
            format!("HTTP status {}", resp.status)
        } else {
            fallback
        },
    }
}

fn has_ctl_or_whitespace(s: &str) -> bool {
    s.chars()
        .any(|c| c.is_ascii_control() || c.is_ascii_whitespace())
}

fn is_valid_http_token(s: &str) -> bool {
    !s.is_empty()
        && s.bytes().all(|b| {
            b.is_ascii_alphanumeric()
                || matches!(
                    b,
                    b'!' | b'#'
                        | b'$'
                        | b'%'
                        | b'&'
                        | b'\''
                        | b'*'
                        | b'+'
                        | b'-'
                        | b'.'
                        | b'^'
                        | b'_'
                        | b'`'
                        | b'|'
                        | b'~'
                )
        })
}

fn normalize_base_url(base_url: &str) -> Result<String, ApiError> {
    let trimmed = base_url.trim().trim_end_matches('/');
    if trimmed.is_empty() {
        return Err(ApiError::InvalidBaseUrl(
            "URL must not be empty".to_string(),
        ));
    }
    if has_ctl_or_whitespace(trimmed) {
        return Err(ApiError::InvalidBaseUrl(
            "URL must not contain whitespace or control characters".to_string(),
        ));
    }
    if trimmed.contains(['?', '#']) {
        return Err(ApiError::InvalidBaseUrl(
            "base URL must not contain query string or fragment".to_string(),
        ));
    }
    let (scheme, _) = trimmed.split_once("://").ok_or_else(|| {
        ApiError::InvalidBaseUrl("missing http:// or https:// scheme".to_string())
    })?;
    if !scheme.eq_ignore_ascii_case("http") && !scheme.eq_ignore_ascii_case("https") {
        return Err(ApiError::InvalidBaseUrl(format!(
            "unsupported scheme '{scheme}'"
        )));
    }
    // Validate authority syntax early (allow both http:// and https://).
    let rest = &trimmed[scheme.len() + 3..];
    let authority = rest.split('/').next().unwrap_or("");
    if authority.is_empty() || authority.contains(['\\', '@']) {
        return Err(ApiError::InvalidBaseUrl(format!(
            "invalid authority in '{trimmed}'"
        )));
    }
    Ok(trimmed.to_string())
}

fn percent_encode_path_segment(segment: &str) -> String {
    let mut out = String::with_capacity(segment.len());
    for byte in segment.bytes() {
        let is_unreserved =
            byte.is_ascii_alphanumeric() || matches!(byte, b'-' | b'_' | b'.' | b'~');
        if is_unreserved {
            out.push(byte as char);
        } else {
            out.push('%');
            out.push(hex_upper(byte >> 4));
            out.push(hex_upper(byte & 0x0f));
        }
    }
    out
}

fn hex_upper(nibble: u8) -> char {
    match nibble {
        0..=9 => (b'0' + nibble) as char,
        10..=15 => (b'A' + (nibble - 10)) as char,
        _ => unreachable!(),
    }
}

#[derive(Debug, PartialEq, Eq)]
struct ParsedUrl {
    host: String,
    port: u16,
    is_ipv6: bool,
    path_and_query: String,
}

impl ParsedUrl {
    fn parse(url: &str) -> Result<Self, ApiError> {
        if has_ctl_or_whitespace(url) {
            return Err(ApiError::InvalidBaseUrl(
                "URL must not contain whitespace or control characters".to_string(),
            ));
        }
        if url.contains('#') {
            return Err(ApiError::InvalidBaseUrl(
                "URL must not contain fragment".to_string(),
            ));
        }
        let (scheme, rest) = url
            .split_once("://")
            .ok_or_else(|| ApiError::InvalidBaseUrl(format!("missing scheme in '{url}'")))?;
        if !scheme.eq_ignore_ascii_case("http") {
            return Err(ApiError::UnsupportedScheme(scheme.to_string()));
        }
        let (authority, path_and_query) = match rest.find(['/', '?']) {
            Some(idx) => {
                let path = &rest[idx..];
                let normalized = if path.starts_with('?') {
                    format!("/{path}")
                } else {
                    path.to_string()
                };
                (&rest[..idx], normalized)
            }
            None => (rest, "/".to_string()),
        };
        if authority.is_empty() || authority.contains(['\\', '@']) {
            return Err(ApiError::InvalidBaseUrl(format!(
                "invalid authority in '{url}'"
            )));
        }

        let (host, port, is_ipv6) = if let Some(after_open) = authority.strip_prefix('[') {
            let (addr, tail) = after_open.split_once(']').ok_or_else(|| {
                ApiError::InvalidBaseUrl(format!("unclosed IPv6 host in '{url}'"))
            })?;
            let port = if tail.is_empty() {
                80
            } else if let Some(port_str) = tail.strip_prefix(':') {
                port_str
                    .parse::<u16>()
                    .map_err(|_| ApiError::InvalidBaseUrl(format!("invalid port '{port_str}'")))?
            } else {
                return Err(ApiError::InvalidBaseUrl(format!(
                    "unexpected authority suffix '{tail}'"
                )));
            };
            (addr.to_string(), port, true)
        } else if let Some((h, port_str)) = authority.rsplit_once(':') {
            let port = port_str
                .parse::<u16>()
                .map_err(|_| ApiError::InvalidBaseUrl(format!("invalid port '{port_str}'")))?;
            (h.to_string(), port, false)
        } else {
            (authority.to_string(), 80, false)
        };

        if host.is_empty() {
            return Err(ApiError::InvalidBaseUrl(format!("empty host in '{url}'")));
        }

        Ok(Self {
            host,
            port,
            is_ipv6,
            path_and_query,
        })
    }

    fn connect_host(&self) -> String {
        if self.is_ipv6 {
            format!("[{}]", self.host)
        } else {
            self.host.clone()
        }
    }

    fn host_header(&self) -> String {
        let base = self.connect_host();
        if self.port == 80 {
            base
        } else {
            format!("{base}:{}", self.port)
        }
    }
}

fn parse_http_response(raw: &[u8]) -> Result<HttpResponse, ApiError> {
    let header_end = raw
        .windows(4)
        .position(|w| w == b"\r\n\r\n")
        .ok_or_else(|| ApiError::Transport("malformed HTTP response headers".to_string()))?;
    let header_text = std::str::from_utf8(&raw[..header_end])
        .map_err(|_| ApiError::Transport("non-UTF-8 HTTP response headers".to_string()))?;

    let mut lines = header_text.split("\r\n");
    let status_line = lines
        .next()
        .ok_or_else(|| ApiError::Transport("missing HTTP status line".to_string()))?;
    let mut parts = status_line.split_whitespace();
    let proto = parts
        .next()
        .ok_or_else(|| ApiError::Transport(format!("invalid HTTP status line: {status_line}")))?;
    if proto != "HTTP/1.0" && proto != "HTTP/1.1" {
        return Err(ApiError::Transport(format!(
            "unsupported HTTP protocol version in status line: {status_line}"
        )));
    }
    let status = parts
        .next()
        .and_then(|s| s.parse::<u16>().ok())
        .filter(|code| (100..=599).contains(code))
        .ok_or_else(|| ApiError::Transport(format!("invalid HTTP status line: {status_line}")))?;

    let mut is_chunked = false;
    let mut content_length: Option<usize> = None;
    for line in lines {
        if let Some((k, v)) = line.split_once(':') {
            let key = k.trim();
            let val = v.trim();
            if key.eq_ignore_ascii_case("transfer-encoding")
                && val.to_ascii_lowercase().contains("chunked")
            {
                is_chunked = true;
            } else if key.eq_ignore_ascii_case("content-length") {
                if val.is_empty() || !val.bytes().all(|b| b.is_ascii_digit()) {
                    return Err(ApiError::Transport(format!(
                        "invalid Content-Length header: '{val}'"
                    )));
                }
                let parsed = val.parse::<usize>().map_err(|_| {
                    ApiError::Transport(format!("invalid Content-Length header: '{val}'"))
                })?;
                if let Some(prev) = content_length {
                    if prev != parsed {
                        return Err(ApiError::Transport(
                            "conflicting Content-Length headers".to_string(),
                        ));
                    }
                }
                content_length = Some(parsed);
            }
        }
    }

    let body_slice = &raw[header_end + 4..];
    let body = if is_chunked {
        decode_chunked_body(body_slice)?
    } else if let Some(expected_len) = content_length {
        if expected_len > MAX_RESPONSE_BYTES {
            return Err(ApiError::Transport(
                "Content-Length exceeded 4 MiB safety limit".to_string(),
            ));
        }
        if body_slice.len() < expected_len {
            return Err(ApiError::Transport(format!(
                "truncated HTTP response body: expected {expected_len} bytes, got {}",
                body_slice.len()
            )));
        }
        body_slice[..expected_len].to_vec()
    } else {
        body_slice.to_vec()
    };

    Ok(HttpResponse { status, body })
}

fn decode_chunked_body(input: &[u8]) -> Result<Vec<u8>, ApiError> {
    let mut out = Vec::new();
    let mut pos = 0;
    loop {
        if pos >= input.len() {
            return Err(ApiError::Transport(
                "unexpected EOF before terminating zero chunk".to_string(),
            ));
        }
        let Some(rel_end) = input[pos..].windows(2).position(|w| w == b"\r\n") else {
            return Err(ApiError::Transport("truncated chunk size line".to_string()));
        };
        let size_line = std::str::from_utf8(&input[pos..pos + rel_end])
            .map_err(|_| ApiError::Transport("invalid UTF-8 chunk size".to_string()))?;
        let hex = size_line.split(';').next().unwrap_or(size_line).trim();
        if hex.is_empty() || !hex.bytes().all(|b| b.is_ascii_hexdigit()) {
            return Err(ApiError::Transport(format!("invalid chunk size '{hex}'")));
        }
        let size = usize::from_str_radix(hex, 16)
            .map_err(|_| ApiError::Transport(format!("invalid chunk size '{hex}'")))?;
        pos += rel_end + 2;
        if size == 0 {
            let rest = &input[pos..];
            if rest.starts_with(b"\r\n") || rest.ends_with(b"\r\n\r\n") {
                return Ok(out);
            }
            return Err(ApiError::Transport(
                "missing trailing CRLF after terminating zero chunk".to_string(),
            ));
        }
        let chunk_end = pos
            .checked_add(size)
            .ok_or_else(|| ApiError::Transport("chunk size overflow".to_string()))?;
        let next_pos = chunk_end
            .checked_add(2)
            .ok_or_else(|| ApiError::Transport("chunk size overflow".to_string()))?;
        if next_pos > input.len() {
            return Err(ApiError::Transport("truncated chunk payload".to_string()));
        }
        out.extend_from_slice(&input[pos..chunk_end]);
        if input.get(chunk_end..next_pos) != Some(b"\r\n") {
            return Err(ApiError::Transport(
                "missing trailing CRLF after chunk payload".to_string(),
            ));
        }
        pos = next_pos;
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::io::BufRead;
    use std::net::TcpListener;
    use std::sync::Mutex;
    use std::thread;

    struct MockTransport {
        requests: Mutex<Vec<HttpRequest>>,
        responses: Mutex<Vec<HttpResponse>>,
    }

    impl MockTransport {
        fn with_responses(responses: Vec<HttpResponse>) -> Self {
            Self {
                requests: Mutex::new(Vec::new()),
                responses: Mutex::new(responses),
            }
        }

        fn recorded(&self) -> Vec<HttpRequest> {
            self.requests.lock().unwrap().clone()
        }
    }

    impl HttpTransport for MockTransport {
        fn send(&self, request: &HttpRequest) -> Result<HttpResponse, ApiError> {
            self.requests.lock().unwrap().push(request.clone());
            let mut list = self.responses.lock().unwrap();
            if list.is_empty() {
                return Err(ApiError::Transport("no mock response queued".to_string()));
            }
            Ok(list.remove(0))
        }
    }

    fn json_response(status: u16, json: &str) -> HttpResponse {
        HttpResponse {
            status,
            body: json.as_bytes().to_vec(),
        }
    }

    #[test]
    fn api_client_calls_all_control_plane_endpoints() {
        let mock = Arc::new(MockTransport::with_responses(vec![
            json_response(200, r#"{"status":"ok"}"#),
            json_response(
                200,
                r#"{"name":"Mumbo","version":"0.1.0","protocol_version":"1","livekit_url":"ws://127.0.0.1:7880","root_channel_id":"root","channel_count":1,"mcp_endpoint":"/mcp"}"#,
            ),
            json_response(
                200,
                r#"{"channels":[{"id":"root","parent_id":null,"name":"Root","description":"","position":0,"max_users":0,"room_name":"mumbo-root","created_at":"2026-12-24T00:00:00Z"}]}"#,
            ),
            json_response(
                201,
                r#"{"id":"gen","parent_id":"root","name":"General","description":"Talk","position":1,"max_users":0,"room_name":"mumbo-gen","created_at":"2026-12-24T00:00:00Z"}"#,
            ),
            json_response(
                200,
                r#"{"url":"ws://127.0.0.1:7880","token":"jwt","channel_id":"gen","room_name":"mumbo-gen","identity":"alice","display_name":"Alice","expires_at":"2026-12-25T00:00:00Z"}"#,
            ),
            json_response(
                200,
                r#"{"participants":[{"identity":"alice","display_name":"Alice","channel_id":"gen","room_name":"mumbo-gen","is_muted":false,"joined_at":"2026-12-24T00:00:00Z"}]}"#,
            ),
            HttpResponse {
                status: 204,
                body: Vec::new(),
            },
        ]));

        let client =
            MumboApiClient::with_transport("http://127.0.0.1:8080/", mock.clone()).expect("client");
        assert_eq!(client.base_url(), "http://127.0.0.1:8080");

        assert_eq!(client.health().unwrap().status, "ok");
        assert_eq!(
            client.server_info().unwrap().mcp_endpoint.as_deref(),
            Some("/mcp")
        );
        assert_eq!(client.list_channels().unwrap().len(), 1);
        let created = client
            .create_channel(&CreateChannelRequest {
                parent_id: "root".to_string(),
                name: "General".to_string(),
                description: "Talk".to_string(),
                position: 1,
                max_users: 0,
                temporary: false,
                password: None,
                allow_screen_share: false,
                allow_video: false,
                e2ee_enabled: false,
                e2ee_mode: "none".to_string(),
            })
            .unwrap();
        assert_eq!(created.id, "gen");

        let token = client
            .request_join_token(
                "gen",
                &JoinTokenRequest {
                    identity: "alice".to_string(),
                    display_name: "Alice".to_string(),
                    metadata: String::new(),
                    password: None,
                },
            )
            .unwrap();
        assert_eq!(token.room_name, "mumbo-gen");

        let presence = client.list_presence().unwrap();
        assert_eq!(presence.len(), 1);
        assert_eq!(presence[0].identity, "alice");

        client.delete_channel("team room/1").unwrap();

        let recorded = mock.recorded();
        assert_eq!(recorded.len(), 7);
        assert_eq!(recorded[6].method, "DELETE");
        assert_eq!(
            recorded[6].url,
            "http://127.0.0.1:8080/api/v1/channels/team%20room%2F1"
        );
    }

    #[test]
    fn api_client_parses_structured_error_envelope() {
        let mock = Arc::new(MockTransport::with_responses(vec![json_response(
            409,
            r#"{"error":{"code":"channel_exists","message":"duplicate sibling name"}}"#,
        )]));
        let client = MumboApiClient::with_transport("http://127.0.0.1:8080", mock).unwrap();
        let err = client
            .create_channel(&CreateChannelRequest {
                parent_id: "root".to_string(),
                name: "General".to_string(),
                description: String::new(),
                position: 0,
                max_users: 0,
                temporary: false,
                password: None,
                allow_screen_share: false,
                allow_video: false,
                e2ee_enabled: false,
                e2ee_mode: "none".to_string(),
            })
            .expect_err("should fail");
        assert_eq!(
            err,
            ApiError::Http {
                status: 409,
                code: "channel_exists".to_string(),
                message: "duplicate sibling name".to_string(),
            }
        );
    }

    #[test]
    fn std_http_transport_talks_to_loopback_server_and_rejects_https() {
        let listener = TcpListener::bind("127.0.0.1:0").expect("bind loopback");
        let addr = listener.local_addr().expect("local addr");

        let server = thread::spawn(move || {
            let (mut stream, _) = listener.accept().expect("accept");
            let mut reader = std::io::BufReader::new(stream.try_clone().unwrap());
            let mut line = String::new();
            reader.read_line(&mut line).unwrap();
            assert!(line.starts_with("GET /healthz HTTP/1.1"));
            let body = r#"{"status":"ok"}"#;
            let resp = format!(
                "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nTransfer-Encoding: chunked\r\nConnection: close\r\n\r\n{:x}\r\n{body}\r\n0\r\n\r\n",
                body.len()
            );
            stream.write_all(resp.as_bytes()).unwrap();
            stream.flush().unwrap();
        });

        let client = MumboApiClient::new(&format!("http://{addr}")).unwrap();
        assert_eq!(client.health().unwrap().status, "ok");
        server.join().unwrap();

        let https_client = MumboApiClient::new("https://mumbo.example.com").unwrap();
        assert!(matches!(
            https_client.health(),
            Err(ApiError::UnsupportedScheme(ref s)) if s == "https"
        ));
    }

    #[test]
    fn parses_ipv6_urls_and_rejects_bad_base_urls() {
        let parsed = ParsedUrl::parse("http://[::1]:8080/api/v1/channels").unwrap();
        assert_eq!(parsed.host, "::1");
        assert_eq!(parsed.port, 8080);
        assert_eq!(parsed.host_header(), "[::1]:8080");
        assert_eq!(parsed.path_and_query, "/api/v1/channels");

        assert!(MumboApiClient::new("").is_err());
        assert!(MumboApiClient::new("ftp://localhost:21").is_err());
        assert!(MumboApiClient::new("http://127.0.0.1:8080/x\r\nX-Evil: 1").is_err());
        assert!(MumboApiClient::new("http://127.0.0.1:8080/api?foo=1").is_err());
        assert!(MumboApiClient::new("http://127.0.0.1:8080/#frag").is_err());
        assert!(MumboApiClient::new("http://127.0.0.1:8080 with space").is_err());
        assert!(ParsedUrl::parse("http://127.0.0.1:8080/a\r\nInjected: 1").is_err());
        assert!(ParsedUrl::parse("http://127.0.0.1:8080/a#frag").is_err());
        assert!(StdHttpTransport::default()
            .send(&HttpRequest {
                method: "GET\r\nX-Evil: 1".to_string(),
                url: "http://127.0.0.1:8080/healthz".to_string(),
                body: None,
            })
            .is_err());
    }

    #[test]
    fn validates_http_status_content_length_and_chunked_framing() {
        // Invalid status line / protocol / code.
        assert!(parse_http_response(b"FOO 200 OK\r\n\r\n").is_err());
        assert!(parse_http_response(b"HTTP/1.foo 200 OK\r\n\r\n").is_err());
        assert!(parse_http_response(b"HTTP/1.1 999 BAD\r\n\r\n").is_err());

        // Exact Content-Length (including 0) succeeds; truncated, signed, and conflicting fail.
        let empty = parse_http_response(b"HTTP/1.1 204 No Content\r\nContent-Length: 0\r\n\r\n")
            .expect("zero content length");
        assert!(empty.body.is_empty());
        let ok = parse_http_response(b"HTTP/1.1 200 OK\r\nContent-Length: 2\r\n\r\n{}extra")
            .expect("exact content length");
        assert_eq!(ok.body, b"{}");
        assert!(parse_http_response(b"HTTP/1.1 200 OK\r\nContent-Length: +2\r\n\r\n{}").is_err());
        assert!(parse_http_response(b"HTTP/1.1 200 OK\r\nContent-Length: 5\r\n\r\n{}").is_err());
        assert!(parse_http_response(
            b"HTTP/1.1 200 OK\r\nContent-Length: 2\r\nContent-Length: 3\r\n\r\n{}"
        )
        .is_err());

        // Strict chunked framing checks (including chunk extensions and signed sizes).
        let chunked_ok = parse_http_response(
            b"HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n2\r\n{}\r\n0\r\n\r\n",
        )
        .expect("valid chunked");
        assert_eq!(chunked_ok.body, b"{}");
        let chunked_ext = parse_http_response(
            b"HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n2;ext=1\r\n{}\r\n0\r\n\r\n",
        )
        .expect("valid chunked with extension");
        assert_eq!(chunked_ext.body, b"{}");
        assert!(parse_http_response(
            b"HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n+2\r\n{}\r\n0\r\n\r\n"
        )
        .is_err());
        assert!(parse_http_response(
            b"HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n2\r\n{}\r\n"
        )
        .is_err());
        assert!(parse_http_response(
            b"HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n2\r\n{}0\r\n\r\n"
        )
        .is_err());
        assert!(parse_http_response(
            b"HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n2\r\n{}\r\n0\r\n"
        )
        .is_err());

        // Integer overflow on chunk_end + 2 must return Err rather than panic.
        let size_line_max = format!("{:x}\r\n", usize::MAX);
        let pos_after_max = size_line_max.len();
        for delta in [0usize, 1usize] {
            let evil_size = usize::MAX - pos_after_max - delta;
            let evil = format!("{evil_size:x}\r\n");
            let err = decode_chunked_body(evil.as_bytes()).expect_err("must reject overflow");
            assert!(matches!(err, ApiError::Transport(_)));
        }
    }
}
