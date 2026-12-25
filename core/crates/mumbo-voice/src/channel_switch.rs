//! Client-initiated warm channel switch transition state machine.
//!
//! Provides a monotonic `switch_generation` latest-wins coordinator and strict
//! `ws://` / `wss://` origin comparison with zero extra dependencies (`std` +
//! `serde` only).
//!
//! ## Privacy & Redaction Invariants
//!
//! - [`ChannelSwitchTransitionSnapshot`], its `Debug` / `Display` output, and
//!   sanitized error messages NEVER carry JWTs, raw tokens, URL query strings,
//!   credentials, or E2EE key material.
//! - [`is_same_server_origin`] fails closed (`false`) on malformed URLs,
//!   non-WebSocket schemes, port `0`, or embedded userinfo (`@`).

use std::fmt;
use std::time::{SystemTime, UNIX_EPOCH};

use serde::{Deserialize, Serialize};

const MAX_SWITCH_ERROR_LEN: usize = 240;

/// Lifecycle phase for a client-initiated channel switch transition.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Default, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum ChannelSwitchPhase {
    /// No switch transition is in progress.
    #[default]
    Idle,
    /// Waiting for control-plane join credentials for the target channel.
    RequestingToken,
    /// Connecting media transport to the target room.
    ConnectingMedia,
    /// Seeding roster, handlers, and local uplink for the target room.
    Finalizing,
    /// Target channel switch committed successfully.
    Ready,
    /// Latest channel switch failed.
    Failed,
}

impl ChannelSwitchPhase {
    /// Returns `true` when the transition is still active (not terminal/idle).
    #[inline]
    pub fn is_in_flight(self) -> bool {
        matches!(
            self,
            Self::RequestingToken | Self::ConnectingMedia | Self::Finalizing
        )
    }

    /// Returns the stable `snake_case` wire name for this phase.
    pub fn as_str(self) -> &'static str {
        match self {
            Self::Idle => "idle",
            Self::RequestingToken => "requesting_token",
            Self::ConnectingMedia => "connecting_media",
            Self::Finalizing => "finalizing",
            Self::Ready => "ready",
            Self::Failed => "failed",
        }
    }
}

impl fmt::Display for ChannelSwitchPhase {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.write_str(self.as_str())
    }
}

/// Strictly redacted serializable snapshot of the latest channel switch state.
///
/// Never contains JWTs, raw tokens, URLs, query strings, credentials, or E2EE keys.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct ChannelSwitchTransitionSnapshot {
    pub phase: ChannelSwitchPhase,
    pub switch_generation: u64,
    pub progress: f32,
    pub target_channel_id: Option<String>,
    pub target_room_name: Option<String>,
    pub warm_audio_retained: bool,
    pub same_server: bool,
    pub error: Option<String>,
    pub updated_at_ms: u64,
}

impl Default for ChannelSwitchTransitionSnapshot {
    fn default() -> Self {
        Self {
            phase: ChannelSwitchPhase::Idle,
            switch_generation: 0,
            progress: 0.0,
            target_channel_id: None,
            target_room_name: None,
            warm_audio_retained: false,
            same_server: false,
            error: None,
            updated_at_ms: 0,
        }
    }
}

impl fmt::Display for ChannelSwitchTransitionSnapshot {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        write!(
            f,
            "ChannelSwitch(gen={}, phase={}, progress={:.2}, same_server={}, warm_audio={})",
            self.switch_generation,
            self.phase,
            clamp_progress(self.progress),
            self.same_server,
            self.warm_audio_retained
        )
    }
}

/// Monotonic latest-wins coordinator for client-initiated channel switches.
#[derive(Debug, Clone)]
pub struct ChannelSwitchCoordinator {
    next_generation: u64,
    active_generation: u64,
    snapshot: ChannelSwitchTransitionSnapshot,
}

impl Default for ChannelSwitchCoordinator {
    fn default() -> Self {
        Self::new()
    }
}

impl ChannelSwitchCoordinator {
    /// Creates an idle coordinator starting at generation `0`.
    pub fn new() -> Self {
        Self {
            next_generation: 0,
            active_generation: 0,
            snapshot: ChannelSwitchTransitionSnapshot::default(),
        }
    }

    /// Starts or supersedes a channel switch transition (latest-wins).
    ///
    /// Assigns a strictly increasing `switch_generation` (`>= 1`) and moves the
    /// coordinator into [`ChannelSwitchPhase::RequestingToken`].
    pub fn begin(
        &mut self,
        target_channel_id: &str,
        target_room_name: &str,
        same_server: bool,
    ) -> u64 {
        let gen = self.next_generation.saturating_add(1).max(1);
        self.next_generation = gen;
        self.active_generation = gen;
        self.snapshot = ChannelSwitchTransitionSnapshot {
            phase: ChannelSwitchPhase::RequestingToken,
            switch_generation: gen,
            progress: 0.1,
            target_channel_id: normalize_non_empty(target_channel_id),
            target_room_name: normalize_non_empty(target_room_name),
            warm_audio_retained: false,
            same_server,
            error: None,
            updated_at_ms: current_unix_ms(),
        };
        gen
    }

    /// Returns `true` if `generation` matches the currently active in-flight switch.
    #[inline]
    pub fn is_current(&self, generation: u64) -> bool {
        generation != 0
            && self.active_generation == generation
            && self.snapshot.phase.is_in_flight()
    }

    /// Advances an active transition to a new phase and clamped progress (`0.0..=1.0`).
    ///
    /// Returns `false` as a no-op if `generation` is stale, cancelled, or if
    /// `phase` is [`ChannelSwitchPhase::Idle`].
    pub fn advance(
        &mut self,
        generation: u64,
        phase: ChannelSwitchPhase,
        progress: f32,
        warm_audio_retained: bool,
    ) -> bool {
        if !self.is_current(generation) || phase == ChannelSwitchPhase::Idle {
            return false;
        }
        self.snapshot.phase = phase;
        self.snapshot.progress = clamp_progress(progress);
        self.snapshot.warm_audio_retained = warm_audio_retained;
        if !phase.is_in_flight() {
            self.active_generation = 0;
        }
        if phase != ChannelSwitchPhase::Failed {
            self.snapshot.error = None;
        }
        self.snapshot.updated_at_ms = current_unix_ms();
        true
    }

    /// Marks the active transition as [`ChannelSwitchPhase::Ready`] (`progress = 1.0`).
    ///
    /// Returns `false` if `generation` is stale or cancelled.
    pub fn complete(&mut self, generation: u64, warm_audio_retained: bool) -> bool {
        if !self.is_current(generation) {
            return false;
        }
        self.active_generation = 0;
        self.snapshot.phase = ChannelSwitchPhase::Ready;
        self.snapshot.progress = 1.0;
        self.snapshot.warm_audio_retained = warm_audio_retained;
        self.snapshot.error = None;
        self.snapshot.updated_at_ms = current_unix_ms();
        true
    }

    /// Marks the active transition as [`ChannelSwitchPhase::Failed`] with a
    /// redacted error summary.
    ///
    /// Returns `false` if `generation` is stale or cancelled.
    pub fn fail(&mut self, generation: u64, reason: &str) -> bool {
        if !self.is_current(generation) {
            return false;
        }
        self.active_generation = 0;
        self.snapshot.phase = ChannelSwitchPhase::Failed;
        self.snapshot.warm_audio_retained = false;
        self.snapshot.error = Some(sanitize_switch_error(reason));
        self.snapshot.updated_at_ms = current_unix_ms();
        true
    }

    /// Cancels an active in-flight transition back to [`ChannelSwitchPhase::Idle`].
    ///
    /// Passing `generation == 0` cancels whichever switch is currently active.
    /// Stale or already-terminal generations are safe no-ops returning `false`.
    pub fn cancel(&mut self, generation: u64) -> bool {
        if self.active_generation == 0 || !self.snapshot.phase.is_in_flight() {
            return false;
        }
        if generation != 0 && generation != self.active_generation {
            return false;
        }
        self.reset_to_idle();
        true
    }

    /// Invalidates any active or terminal switch state after a disconnect while
    /// preserving the monotonic `next_generation` counter.
    pub fn invalidate_for_disconnect(&mut self) {
        self.reset_to_idle();
    }

    /// Returns a cloned redacted snapshot of the transition state.
    pub fn snapshot(&self) -> ChannelSwitchTransitionSnapshot {
        self.snapshot.clone()
    }

    fn reset_to_idle(&mut self) {
        self.active_generation = 0;
        self.snapshot.phase = ChannelSwitchPhase::Idle;
        self.snapshot.progress = 0.0;
        self.snapshot.target_channel_id = None;
        self.snapshot.target_room_name = None;
        self.snapshot.warm_audio_retained = false;
        self.snapshot.same_server = false;
        self.snapshot.error = None;
        self.snapshot.updated_at_ms = current_unix_ms();
    }
}

/// Returns `true` iff both URLs are valid `ws://` or `wss://` endpoints sharing
/// the same normalized `(scheme, host, effective_port)` origin.
///
/// Path, query string, and fragment are ignored. Default ports (`80` for
/// `ws://`, `443` for `wss://`) and ASCII casing of scheme/host are normalized.
/// Invalid URLs, non-WebSocket schemes, port `0`, and embedded userinfo (`@`)
/// fail closed to `false`.
pub fn is_same_server_origin(current_url: &str, target_url: &str) -> bool {
    matches!(
        (
            normalized_ws_origin(current_url),
            normalized_ws_origin(target_url)
        ),
        (Some(a), Some(b)) if a == b
    )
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

/// Sanitizes an error string before surfacing it through transition snapshots or
/// C ABI error strings: strips URL query strings/fragments, redacts JWT-like
/// values and credential query parameters, and bounds length.
pub fn sanitize_switch_error(raw: &str) -> String {
    let mut out = String::with_capacity(raw.len().min(MAX_SWITCH_ERROR_LEN));
    for (idx, token) in raw.split_whitespace().enumerate() {
        if idx > 0 {
            out.push(' ');
        }
        let lower = token.to_ascii_lowercase();
        if lower.contains("://") {
            let base = token
                .split(['?', '#'])
                .next()
                .unwrap_or(token)
                .trim_end_matches([',', ';', ')']);
            // Strip embedded userinfo if present.
            if let Some((scheme, rest)) = base.split_once("://") {
                if let Some((authority, tail)) = rest.split_once('/') {
                    let host_part = authority
                        .rsplit_once('@')
                        .map(|(_, h)| h)
                        .unwrap_or(authority);
                    out.push_str(scheme);
                    out.push_str("://");
                    out.push_str(host_part);
                    out.push('/');
                    out.push_str(tail);
                } else {
                    let host_part = rest.rsplit_once('@').map(|(_, h)| h).unwrap_or(rest);
                    out.push_str(scheme);
                    out.push_str("://");
                    out.push_str(host_part);
                }
            } else {
                out.push_str("[redacted-url]");
            }
        } else if looks_like_secret_token(token) {
            out.push_str("[redacted]");
        } else if lower.starts_with("token=")
            || lower.starts_with("access_token=")
            || lower.starts_with("authorization=")
            || lower.starts_with("secret=")
            || lower.starts_with("key=")
            || lower.starts_with("password=")
        {
            if let Some((k, _)) = token.split_once('=') {
                out.push_str(k);
                out.push_str("=[redacted]");
            } else {
                out.push_str("[redacted]");
            }
        } else {
            out.push_str(token);
        }
        if out.len() >= MAX_SWITCH_ERROR_LEN {
            break;
        }
    }
    if out.len() > MAX_SWITCH_ERROR_LEN {
        let mut end = MAX_SWITCH_ERROR_LEN;
        while !out.is_char_boundary(end) {
            end -= 1;
        }
        out.truncate(end);
    }
    let trimmed = out.trim();
    if trimmed.is_empty() {
        "channel switch failed".to_string()
    } else {
        trimmed.to_string()
    }
}

fn looks_like_secret_token(token: &str) -> bool {
    let stripped = token.trim_matches(|c: char| matches!(c, '"' | '\'' | ',' | ';' | ')' | '('));
    if stripped.starts_with("eyJ") && stripped.matches('.').count() >= 2 {
        return true;
    }
    let mut parts = stripped.split('.');
    if let (Some(h), Some(p), Some(s), None) =
        (parts.next(), parts.next(), parts.next(), parts.next())
    {
        if h.len() >= 10
            && p.len() >= 10
            && s.len() >= 10
            && [h, p, s].iter().all(|seg| {
                seg.bytes()
                    .all(|b| b.is_ascii_alphanumeric() || b == b'-' || b == b'_')
            })
        {
            return true;
        }
    }
    false
}

#[inline]
fn clamp_progress(raw: f32) -> f32 {
    if !raw.is_finite() {
        0.0
    } else {
        raw.clamp(0.0, 1.0)
    }
}

fn normalize_non_empty(raw: &str) -> Option<String> {
    let trimmed = raw.trim();
    if trimmed.is_empty() {
        None
    } else {
        Some(trimmed.to_string())
    }
}

fn current_unix_ms() -> u64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|d| d.as_millis() as u64)
        .unwrap_or(0)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn coordinator_monotonic_generations_and_latest_wins() {
        let mut coord = ChannelSwitchCoordinator::new();
        let initial = coord.snapshot();
        assert_eq!(initial.phase, ChannelSwitchPhase::Idle);
        assert_eq!(initial.switch_generation, 0);
        assert_eq!(initial.progress, 0.0);

        let gen_a = coord.begin("ch-a", "room-a", true);
        let gen_b = coord.begin("ch-b", "room-b", true);
        let gen_c = coord.begin("ch-c", "room-c", false);
        assert_eq!(gen_a, 1);
        assert_eq!(gen_b, 2);
        assert_eq!(gen_c, 3);
        assert!(!coord.is_current(gen_a));
        assert!(!coord.is_current(gen_b));
        assert!(coord.is_current(gen_c));

        // Stale generations are safe no-ops across every transition method.
        assert!(!coord.advance(gen_a, ChannelSwitchPhase::ConnectingMedia, 0.5, true));
        assert!(!coord.complete(gen_a, true));
        assert!(!coord.fail(gen_b, "stale failure"));
        assert!(!coord.cancel(gen_b));

        // Latest generation progresses and completes cleanly.
        assert!(coord.advance(gen_c, ChannelSwitchPhase::ConnectingMedia, 0.5, false));
        assert!(coord.advance(gen_c, ChannelSwitchPhase::Finalizing, 0.85, false));
        assert!(coord.complete(gen_c, false));
        assert!(!coord.is_current(gen_c));

        let snap = coord.snapshot();
        assert_eq!(snap.phase, ChannelSwitchPhase::Ready);
        assert_eq!(snap.switch_generation, gen_c);
        assert_eq!(snap.progress, 1.0);
        assert_eq!(snap.target_channel_id.as_deref(), Some("ch-c"));
        assert_eq!(snap.target_room_name.as_deref(), Some("room-c"));
        assert!(!snap.same_server);
        assert!(!snap.warm_audio_retained);
        assert!(snap.error.is_none());

        // Subsequent begin never reuses earlier generation numbers.
        let gen_d = coord.begin("ch-d", "room-d", true);
        assert_eq!(gen_d, 4);
    }

    #[test]
    fn coordinator_cancel_zero_and_disconnect_invalidation() {
        let mut coord = ChannelSwitchCoordinator::new();
        assert!(!coord.cancel(0));
        assert!(!coord.cancel(99));

        let gen1 = coord.begin("ch-1", "room-1", true);
        assert!(coord.cancel(0));
        assert!(!coord.is_current(gen1));
        assert!(!coord.advance(gen1, ChannelSwitchPhase::ConnectingMedia, 0.4, true));
        assert!(!coord.complete(gen1, true));
        assert_eq!(coord.snapshot().phase, ChannelSwitchPhase::Idle);
        assert_eq!(coord.snapshot().switch_generation, gen1);
        assert!(coord.snapshot().target_channel_id.is_none());
        assert!(coord.snapshot().target_room_name.is_none());

        // cancel(0) does not affect terminal Ready state.
        let gen2 = coord.begin("ch-2", "room-2", true);
        assert!(coord.complete(gen2, true));
        assert!(!coord.cancel(0));
        assert_eq!(coord.snapshot().phase, ChannelSwitchPhase::Ready);

        // invalidate_for_disconnect resets even active/terminal state and keeps counter monotonic.
        let gen3 = coord.begin("ch-3", "room-3", true);
        assert!(coord.is_current(gen3));
        coord.invalidate_for_disconnect();
        assert!(!coord.is_current(gen3));
        let after = coord.snapshot();
        assert_eq!(after.phase, ChannelSwitchPhase::Idle);
        assert_eq!(after.switch_generation, gen3);
        assert_eq!(after.progress, 0.0);
        assert!(!after.warm_audio_retained);
        assert!(!after.same_server);
        assert!(after.target_channel_id.is_none());
        assert!(after.error.is_none());

        let gen4 = coord.begin("ch-4", "room-4", true);
        assert_eq!(gen4, gen3 + 1);
    }

    #[test]
    fn coordinator_clamps_progress_and_rejects_idle_advance() {
        let mut coord = ChannelSwitchCoordinator::new();
        let gen = coord.begin("ch-p", "room-p", true);

        assert!(!coord.advance(gen, ChannelSwitchPhase::Idle, 0.5, true));

        assert!(coord.advance(gen, ChannelSwitchPhase::ConnectingMedia, -1.5, true));
        assert_eq!(coord.snapshot().progress, 0.0);

        assert!(coord.advance(gen, ChannelSwitchPhase::ConnectingMedia, 2.5, true));
        assert_eq!(coord.snapshot().progress, 1.0);

        assert!(coord.advance(gen, ChannelSwitchPhase::Finalizing, f32::NAN, true));
        assert_eq!(coord.snapshot().progress, 0.0);

        assert!(coord.advance(gen, ChannelSwitchPhase::Finalizing, f32::INFINITY, true));
        assert_eq!(coord.snapshot().progress, 0.0);

        assert!(coord.advance(gen, ChannelSwitchPhase::Finalizing, f32::NEG_INFINITY, true));
        assert_eq!(coord.snapshot().progress, 0.0);
    }

    #[test]
    fn same_server_origin_normalization_and_fail_closed_rules() {
        // Default port and casing normalization.
        assert!(is_same_server_origin(
            "wss://Voice.Example.COM/rtc?access_token=abc#frag",
            "WSS://voice.example.com:443/other?x=1"
        ));
        assert!(is_same_server_origin(
            "ws://localhost/rtc",
            "WS://LOCALHOST:80/stream"
        ));
        assert!(is_same_server_origin(
            "wss://[::1]:7880/rtc",
            "wss://[::1]:7880/alt?foo=bar"
        ));
        assert!(is_same_server_origin(
            "wss://[2001:DB8::1]/rtc",
            "wss://[2001:db8::1]:443/rtc"
        ));

        // Mismatches return false.
        assert!(!is_same_server_origin(
            "ws://voice.example.com:80",
            "wss://voice.example.com:443"
        ));
        assert!(!is_same_server_origin(
            "wss://voice.example.com:7880",
            "wss://voice.example.com:7881"
        ));
        assert!(!is_same_server_origin(
            "wss://a.example.com",
            "wss://b.example.com"
        ));

        // Invalid URLs, non-WS schemes, port 0, and userinfo fail closed.
        assert!(!is_same_server_origin("", "wss://voice.example.com"));
        assert!(!is_same_server_origin(
            "https://voice.example.com",
            "wss://voice.example.com"
        ));
        assert!(!is_same_server_origin(
            "wss://user:pass@voice.example.com",
            "wss://voice.example.com"
        ));
        assert!(!is_same_server_origin(
            "wss://user:pass@voice.example.com",
            "wss://user:pass@voice.example.com"
        ));
        assert!(!is_same_server_origin(
            "wss://voice.example.com:0",
            "wss://voice.example.com:0"
        ));
        assert!(!is_same_server_origin(
            "wss://voice.example.com:99999",
            "wss://voice.example.com:99999"
        ));
        assert!(!is_same_server_origin(
            "wss://voice.example.com\\evil",
            "wss://voice.example.com"
        ));
        assert!(!is_same_server_origin("wss://[::1", "wss://[::1"));
    }

    #[test]
    fn snapshot_json_and_errors_are_strictly_redacted() {
        let mut coord = ChannelSwitchCoordinator::new();
        let gen = coord.begin("ch-sec", "room-sec", true);
        let fake_jwt = "eyJhbGciOiJIUzI1NiIsInR5cCI6IkpXVCJ9.eyJzdWIiOiJ1c2VyMSIsInJvb20iOiJyb29tLXNlYyJ9.c2lnbmF0dXJlMTIzNDU2";
        assert!(coord.fail(
            gen,
            &format!(
                "connect wss://user:secret@lk.example.com/rtc?access_token={fake_jwt} token={fake_jwt} bearer {fake_jwt}"
            )
        ));

        let snap = coord.snapshot();
        let json = serde_json::to_string(&snap).expect("serialize snapshot");
        let debug = format!("{snap:?}");
        let display = format!("{snap}");

        for rendered in [&json, &debug, &display] {
            assert!(!rendered.contains(fake_jwt), "leaked JWT in {rendered}");
            assert!(
                !rendered.contains("user:secret"),
                "leaked userinfo in {rendered}"
            );
            assert!(
                !rendered.contains("access_token="),
                "leaked query in {rendered}"
            );
        }

        let value: serde_json::Value = serde_json::from_str(&json).expect("valid json");
        let obj = value.as_object().expect("json object");
        let mut keys: Vec<&str> = obj.keys().map(String::as_str).collect();
        keys.sort_unstable();
        assert_eq!(
            keys,
            vec![
                "error",
                "phase",
                "progress",
                "same_server",
                "switch_generation",
                "target_channel_id",
                "target_room_name",
                "updated_at_ms",
                "warm_audio_retained",
            ]
        );
        assert_eq!(value["phase"], "failed");
        assert_eq!(value["switch_generation"], gen);
        assert_eq!(value["warm_audio_retained"], false);
    }
}
