//! Headless Linux reliability module: redacted panic hook, bounded `0o600` XDG
//! crash breadcrumb, `2`-in-`15 s` crash-loop Safe Mode guard, and 1-click
//! double-redacted diagnostic bundle exporter (`#992`).
//!
//! Zero new Cargo dependencies and zero GTK imports so all logic is verified
//! offline under `cargo test --no-default-features`.
//!
//! Security & privacy invariants:
//! - Safe Mode never deletes or modifies freedesktop Secret Service entries
//!   (`SECRET_SERVICE_NAME = "mumbo"`).
//! - Crash breadcrumbs and startup guard state files are written atomically
//!   with `0o700` parent directories and `0o600` file permissions on Unix.
//! - Redaction strips URL query strings, fragments, and `user:pass@` userinfo,
//!   and scrubs auth schemes, JWTs, secrets, tokens, cookies, DM bodies, and
//!   peer IDs while preserving `channel_id`, `token_count`, and `identity`.
//! - Zero `.unwrap()`, `.expect()`, `panic!()`, `todo!()`, `unimplemented!()`,
//!   or `unreachable!()` in production code.

use std::backtrace::Backtrace;
use std::fs::{self, OpenOptions};
use std::io::{self, Read, Write};
#[cfg(unix)]
use std::os::unix::fs::{OpenOptionsExt, PermissionsExt};
use std::panic::PanicHookInfo;
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicBool, AtomicU64, Ordering};
use std::sync::{Arc, Mutex};

use serde::{Deserialize, Serialize};
use serde_json::Value;

use crate::updater::{
    current_client_version, mumbo_cache_dir, now_epoch_secs, redact_url_for_display,
    resolve_downloads_dir, UpdateChannel,
};

/// Schema version for persisted crash breadcrumbs and exported bundles.
pub const DIAGNOSTICS_SCHEMA_VERSION: u32 = 1;

/// Canonical filename for the bounded redacted crash breadcrumb.
pub const CRASH_BREADCRUMB_FILE_NAME: &str = "last-crash-breadcrumb.json";

/// Canonical filename for the persistent `StartupCrashGuard` state.
pub const STARTUP_GUARD_FILE_NAME: &str = "startup-guard.json";

/// Default exported filename for the 1-click redacted diagnostic bundle.
pub const DIAGNOSTIC_BUNDLE_FILE_NAME: &str = "mumbo-diagnostics-redacted.json";

/// Hard upper bound on serialized crash breadcrumb UTF-8 JSON bytes.
pub const MAX_CRASH_BREADCRUMB_BYTES: usize = 4_096;

/// Maximum number of backtrace frames retained in a crash breadcrumb.
pub const MAX_CRASH_STACK_FRAMES: usize = 16;

/// Maximum character length allowed for individual crash breadcrumb fields.
pub const MAX_CRASH_FIELD_CHARS: usize = 512;

/// Hard upper bound when reading breadcrumb/guard state files from disk.
const MAX_STATE_READ_BYTES: u64 = 64 * 1024;

/// Hard upper bound on serialized diagnostic bundle UTF-8 JSON bytes.
pub const MAX_DIAGNOSTIC_BUNDLE_BYTES: usize = 64 * 1024;

/// Consecutive unclean exits within [`DEFAULT_STABILITY_WINDOW_SECS`] that trigger Safe Mode.
pub const DEFAULT_UNCLEAN_EXIT_THRESHOLD: u32 = 2;

/// Startup stability window in seconds after which crash-loop state resets.
pub const DEFAULT_STABILITY_WINDOW_SECS: u64 = 15;

/// Cap applied to persisted unclean-exit counters.
const MAX_STORED_UNCLEAN_COUNT: u32 = 1_000;

/// Canonical redaction placeholder matching the Apple benchmark.
pub const REDACTED_VALUE: &str = "<redacted>";

/// Monotonic sequence counter for atomic temp filenames.
static DIAG_TEMP_SEQ: AtomicU64 = AtomicU64::new(1);

/// Prevents double-installing the panic hook.
static PANIC_HOOK_INSTALLED: AtomicBool = AtomicBool::new(false);

/// Re-entrancy guard preventing recursive breadcrumb writes inside panics.
static IN_PANIC_HOOK: AtomicBool = AtomicBool::new(false);

/// Returns `$XDG_STATE_HOME/mumbo/crash`, falling back to
/// `$HOME/.local/state/mumbo/crash` or `mumbo_cache_dir()/crash`.
pub fn default_crash_dir() -> PathBuf {
    if let Some(val) = std::env::var_os("XDG_STATE_HOME") {
        let p = PathBuf::from(val);
        if p.is_absolute() {
            return p.join("mumbo").join("crash");
        }
    }
    if let Some(home) = std::env::var_os("HOME") {
        let p = PathBuf::from(home);
        if p.is_absolute() {
            return p.join(".local").join("state").join("mumbo").join("crash");
        }
    }
    mumbo_cache_dir().join("crash")
}

/// Returns the default save path for 1-click diagnostic bundle export.
pub fn default_diagnostic_export_path() -> PathBuf {
    resolve_downloads_dir().join(DIAGNOSTIC_BUNDLE_FILE_NAME)
}

/// Formats a UNIX epoch timestamp in seconds as UTC ISO-8601 (`YYYY-MM-DDTHH:MM:SSZ`).
///
/// Zero external crate dependency (Howard Hinnant's civil-from-days algorithm).
pub fn format_epoch_secs_utc(epoch_secs: u64) -> String {
    let days = (epoch_secs / 86_400) as i64;
    let secs_of_day = epoch_secs % 86_400;
    let hour = secs_of_day / 3_600;
    let minute = (secs_of_day % 3_600) / 60;
    let second = secs_of_day % 60;

    let z = days + 719_468;
    let era = if z >= 0 { z } else { z - 146_096 } / 146_097;
    let doe = (z - era * 146_097) as u64; // [0, 146096]
    let yoe = (doe - doe / 1_460 + doe / 36_524 - doe / 146_096) / 365; // [0, 399]
    let mut year = (yoe as i64) + era * 400;
    let doy = doe - (365 * yoe + yoe / 4 - yoe / 100); // [0, 365]
    let mp = (5 * doy + 2) / 153; // [0, 11]
    let day = doy - (153 * mp + 2) / 5 + 1; // [1, 31]
    let month = if mp < 10 { mp + 3 } else { mp - 9 }; // [1, 12]
    if month <= 2 {
        year += 1;
    }

    format!("{year:04}-{month:02}-{day:02}T{hour:02}:{minute:02}:{second:02}Z")
}

// ============================================================================
// Private Atomic File I/O (0o700 dir, 0o600 file on Unix)
// ============================================================================

fn create_private_dir_all(path: &Path) -> io::Result<()> {
    fs::create_dir_all(path)?;
    #[cfg(unix)]
    {
        let meta = fs::symlink_metadata(path)?;
        if !meta.file_type().is_dir() {
            return Err(io::Error::new(
                io::ErrorKind::InvalidInput,
                "diagnostics directory path is not a directory",
            ));
        }
        let _ = fs::set_permissions(path, fs::Permissions::from_mode(0o700));
    }
    Ok(())
}

fn write_private_file_atomic(path: &Path, bytes: &[u8]) -> io::Result<()> {
    let parent = path
        .parent()
        .ok_or_else(|| io::Error::new(io::ErrorKind::InvalidInput, "missing parent directory"))?;
    create_private_dir_all(parent)?;

    let file_name = path
        .file_name()
        .and_then(|n| n.to_str())
        .unwrap_or("mumbo-diag");
    let tmp_path = parent.join(format!(
        ".{file_name}.{}.{}.tmp",
        std::process::id(),
        DIAG_TEMP_SEQ.fetch_add(1, Ordering::Relaxed)
    ));

    let write_res = (|| -> io::Result<()> {
        let mut opts = OpenOptions::new();
        opts.write(true).create_new(true);
        #[cfg(unix)]
        opts.mode(0o600);
        let mut file = opts.open(&tmp_path)?;
        #[cfg(unix)]
        {
            let _ = file.set_permissions(fs::Permissions::from_mode(0o600));
        }
        file.write_all(bytes)?;
        file.sync_all()?;
        drop(file);
        fs::rename(&tmp_path, path)?;
        Ok(())
    })();

    if write_res.is_err() {
        let _ = fs::remove_file(&tmp_path);
    }
    write_res
}

fn read_bounded_utf8(path: &Path, max_bytes: u64) -> Option<String> {
    let meta = fs::symlink_metadata(path).ok()?;
    if !meta.file_type().is_file() || meta.len() > max_bytes {
        return None;
    }
    let file = fs::File::open(path).ok()?;
    let mut buf = Vec::new();
    file.take(max_bytes.saturating_add(1))
        .read_to_end(&mut buf)
        .ok()?;
    if buf.len() as u64 > max_bytes {
        return None;
    }
    String::from_utf8(buf).ok()
}

// ============================================================================
// Shared Redactor (Zero Regex Crate, Idempotent, Preserves Non-Secrets)
// ============================================================================

/// Returns `true` if `key` (case-insensitive, `-`/`_` normalized) holds a
/// secret, credential, cookie, DM body, or peer identifier that must be redacted.
///
/// Explicitly preserves `channel_id`, `token_count`, and `identity`.
pub fn is_sensitive_key(key: &str) -> bool {
    let normalized = key.trim().to_ascii_lowercase().replace('-', "_");
    matches!(
        normalized.as_str(),
        "token"
            | "jwt"
            | "password"
            | "passphrase"
            | "channel_password"
            | "server_password"
            | "secret"
            | "client_secret"
            | "authorization"
            | "bearer"
            | "api_key"
            | "apikey"
            | "x_api_key"
            | "access_token"
            | "refresh_token"
            | "session_token"
            | "auth_token"
            | "id_token"
            | "cookie"
            | "set_cookie"
            | "livekit_api_secret"
            | "mumbo_mcp_auth_token"
            | "mumbo_admin_bootstrap_token"
            | "stream_key"
            | "whip_stream_key"
            | "ingest_url"
            | "peer_id"
            | "dm_body"
            | "message_body"
            | "body"
            | "content"
    )
}

fn is_cookie_key(normalized_key: &str) -> bool {
    matches!(normalized_key, "cookie" | "set_cookie")
}

fn is_multiword_body_key(normalized_key: &str) -> bool {
    matches!(
        normalized_key,
        "dm_body" | "message_body" | "body" | "content"
    )
}

fn is_ident_byte(b: u8) -> bool {
    b.is_ascii_alphanumeric() || matches!(b, b'_' | b'-')
}

fn is_b64url_byte(b: u8) -> bool {
    b.is_ascii_alphanumeric() || matches!(b, b'-' | b'_')
}

fn starts_with_ignore_ascii_case(haystack: &[u8], needle: &[u8]) -> bool {
    haystack.len() >= needle.len() && haystack[..needle.len()].eq_ignore_ascii_case(needle)
}

fn next_char_push(input: &str, out: &mut String, idx: &mut usize) -> bool {
    let Some(ch) = input[*idx..].chars().next() else {
        return false;
    };
    out.push(ch);
    *idx += ch.len_utf8();
    true
}

fn redact_embedded_urls(input: &str) -> String {
    let bytes = input.as_bytes();
    let mut out = String::with_capacity(input.len());
    let mut i = 0;

    while i < bytes.len() {
        let matched_scheme_len = if starts_with_ignore_ascii_case(&bytes[i..], b"https://") {
            Some(8)
        } else if starts_with_ignore_ascii_case(&bytes[i..], b"http://") {
            Some(7)
        } else if starts_with_ignore_ascii_case(&bytes[i..], b"wss://") {
            Some(6)
        } else if starts_with_ignore_ascii_case(&bytes[i..], b"ws://") {
            Some(5)
        } else {
            None
        };

        let valid_boundary = i == 0 || !bytes[i - 1].is_ascii_alphanumeric();
        if let (Some(_), true) = (matched_scheme_len, valid_boundary) {
            let mut end = i;
            while end < bytes.len() {
                let b = bytes[end];
                if b.is_ascii_whitespace()
                    || matches!(b, b'"' | b'\'' | b'<' | b'>' | b')' | b']' | b'}' | b';')
                {
                    break;
                }
                end += 1;
            }
            let raw_candidate = &input[i..end];
            let trimmed_candidate = raw_candidate.trim_end_matches([',', '.']);
            let trailing_len = raw_candidate.len().saturating_sub(trimmed_candidate.len());
            out.push_str(&redact_url_for_display(trimmed_candidate));
            out.push_str(&raw_candidate[raw_candidate.len() - trailing_len..]);
            i = end;
            continue;
        }

        if !next_char_push(input, &mut out, &mut i) {
            break;
        }
    }

    out
}

fn redact_auth_schemes(input: &str) -> String {
    let bytes = input.as_bytes();
    let mut out = String::with_capacity(input.len());
    let mut i = 0;

    while i < bytes.len() {
        let scheme_len = if starts_with_ignore_ascii_case(&bytes[i..], b"bearer") {
            Some(6)
        } else if starts_with_ignore_ascii_case(&bytes[i..], b"basic") {
            Some(5)
        } else {
            None
        };

        let prev_ok = i == 0 || !is_ident_byte(bytes[i - 1]);
        if let (Some(len), true) = (scheme_len, prev_ok) {
            let mut ws_end = i + len;
            while ws_end < bytes.len() && matches!(bytes[ws_end], b' ' | b'\t') {
                ws_end += 1;
            }
            if ws_end > i + len && ws_end < bytes.len() {
                let val_end = if bytes[ws_end..].starts_with(REDACTED_VALUE.as_bytes()) {
                    ws_end + REDACTED_VALUE.len()
                } else {
                    let mut end = ws_end;
                    while end < bytes.len() {
                        let b = bytes[end];
                        if b.is_ascii_whitespace()
                            || matches!(
                                b,
                                b',' | b';' | b'"' | b'\'' | b')' | b']' | b'}' | b'<' | b'>'
                            )
                        {
                            break;
                        }
                        end += 1;
                    }
                    end
                };
                if val_end > ws_end {
                    out.push_str(&input[i..ws_end]);
                    out.push_str(REDACTED_VALUE);
                    i = val_end;
                    continue;
                }
            }
        }

        if !next_char_push(input, &mut out, &mut i) {
            break;
        }
    }

    out
}

fn find_closing_quote(bytes: &[u8], start_after_open: usize, quote: u8) -> Option<usize> {
    let mut i = start_after_open;
    while i < bytes.len() {
        let b = bytes[i];
        if b == b'\\' {
            i = i.saturating_add(2);
            continue;
        }
        if b == quote {
            return Some(i);
        }
        if matches!(b, b'\r' | b'\n') {
            return None;
        }
        i += 1;
    }
    None
}

fn looks_like_next_kv_pair(bytes: &[u8], start: usize) -> bool {
    let mut j = start;
    if j >= bytes.len() || !is_ident_byte(bytes[j]) {
        return false;
    }
    while j < bytes.len() && is_ident_byte(bytes[j]) {
        j += 1;
    }
    if j == start {
        return false;
    }
    while j < bytes.len() && matches!(bytes[j], b' ' | b'\t') {
        j += 1;
    }
    if j >= bytes.len() {
        return false;
    }
    if bytes[j] == b'=' {
        return true;
    }
    if bytes[j] == b':' {
        return j + 1 >= bytes.len() || bytes[j + 1] != b':';
    }
    false
}

fn redact_key_values(input: &str) -> String {
    let bytes = input.as_bytes();
    let mut out = String::with_capacity(input.len());
    let mut i = 0;

    while i < bytes.len() {
        let prev_ok = i == 0 || !is_ident_byte(bytes[i - 1]);
        if prev_ok && (is_ident_byte(bytes[i]) || matches!(bytes[i], b'"' | b'\'')) {
            let open_quote = if matches!(bytes[i], b'"' | b'\'') {
                Some(bytes[i])
            } else {
                None
            };
            let key_start = i + usize::from(open_quote.is_some());
            let mut key_end = key_start;
            while key_end < bytes.len() && is_ident_byte(bytes[key_end]) {
                key_end += 1;
            }
            if key_end > key_start {
                let after_key = match open_quote {
                    Some(q) if key_end < bytes.len() && bytes[key_end] == q => Some(key_end + 1),
                    Some(_) => None,
                    None => Some(key_end),
                };

                if let Some(after_key_idx) = after_key {
                    let mut sep_idx = after_key_idx;
                    while sep_idx < bytes.len() && matches!(bytes[sep_idx], b' ' | b'\t') {
                        sep_idx += 1;
                    }
                    let valid_sep = sep_idx < bytes.len()
                        && (bytes[sep_idx] == b'='
                            || (bytes[sep_idx] == b':'
                                && (sep_idx + 1 >= bytes.len() || bytes[sep_idx + 1] != b':')));

                    if valid_sep {
                        let key_slice = &input[key_start..key_end];
                        let normalized = key_slice.to_ascii_lowercase().replace('-', "_");
                        if is_sensitive_key(&normalized) {
                            let mut val_start = sep_idx + 1;
                            while val_start < bytes.len()
                                && matches!(bytes[val_start], b' ' | b'\t')
                            {
                                val_start += 1;
                            }
                            if val_start < bytes.len() {
                                // Preserve `Authorization: Bearer <redacted>` / `Basic <redacted>`.
                                if normalized == "authorization"
                                    && (starts_with_ignore_ascii_case(
                                        &bytes[val_start..],
                                        b"bearer ",
                                    ) || starts_with_ignore_ascii_case(
                                        &bytes[val_start..],
                                        b"bearer\t",
                                    ) || starts_with_ignore_ascii_case(
                                        &bytes[val_start..],
                                        b"basic ",
                                    ) || starts_with_ignore_ascii_case(
                                        &bytes[val_start..],
                                        b"basic\t",
                                    ))
                                {
                                    out.push_str(&input[i..val_start]);
                                    i = val_start;
                                    continue;
                                }

                                out.push_str(&input[i..val_start]);
                                let first_val_byte = bytes[val_start];
                                if matches!(first_val_byte, b'"' | b'\'') {
                                    let close_idx =
                                        find_closing_quote(bytes, val_start + 1, first_val_byte);
                                    out.push(first_val_byte as char);
                                    out.push_str(REDACTED_VALUE);
                                    if let Some(end_q) = close_idx {
                                        out.push(first_val_byte as char);
                                        i = end_q + 1;
                                    } else {
                                        let mut eol = val_start + 1;
                                        while eol < bytes.len()
                                            && !matches!(bytes[eol], b'\r' | b'\n')
                                        {
                                            eol += 1;
                                        }
                                        i = eol;
                                    }
                                    continue;
                                }

                                if bytes[val_start..].starts_with(REDACTED_VALUE.as_bytes()) {
                                    out.push_str(REDACTED_VALUE);
                                    i = val_start + REDACTED_VALUE.len();
                                    continue;
                                }

                                // Handle Rust Debug `Option` values such as `token: Some("secret")`.
                                if bytes[val_start..].starts_with(b"Some(\"")
                                    || bytes[val_start..].starts_with(b"Some('")
                                {
                                    let quote = bytes[val_start + 5];
                                    let close_q = find_closing_quote(bytes, val_start + 6, quote);
                                    out.push_str("Some(");
                                    out.push(quote as char);
                                    out.push_str(REDACTED_VALUE);
                                    if let Some(end_q) = close_q {
                                        out.push(quote as char);
                                        if end_q + 1 < bytes.len() && bytes[end_q + 1] == b')' {
                                            out.push(')');
                                            i = end_q + 2;
                                        } else {
                                            i = end_q + 1;
                                        }
                                    } else {
                                        let mut eol = val_start + 6;
                                        while eol < bytes.len()
                                            && !matches!(bytes[eol], b'\r' | b'\n')
                                        {
                                            eol += 1;
                                        }
                                        i = eol;
                                    }
                                    continue;
                                }

                                let val_end = if is_cookie_key(&normalized)
                                    || normalized == "authorization"
                                {
                                    let mut end = val_start;
                                    while end < bytes.len() && !matches!(bytes[end], b'\r' | b'\n')
                                    {
                                        end += 1;
                                    }
                                    end
                                } else if is_multiword_body_key(&normalized) {
                                    let mut end = val_start;
                                    while end < bytes.len() {
                                        let b = bytes[end];
                                        if matches!(
                                            b,
                                            b'\r' | b'\n' | b',' | b';' | b')' | b']' | b'}'
                                        ) {
                                            break;
                                        }
                                        if matches!(b, b' ' | b'\t') {
                                            let mut probe = end;
                                            while probe < bytes.len()
                                                && matches!(bytes[probe], b' ' | b'\t')
                                            {
                                                probe += 1;
                                            }
                                            if looks_like_next_kv_pair(bytes, probe) {
                                                break;
                                            }
                                        }
                                        end += 1;
                                    }
                                    end
                                } else {
                                    let mut end = val_start;
                                    while end < bytes.len() {
                                        let b = bytes[end];
                                        if b.is_ascii_whitespace()
                                            || matches!(
                                                b,
                                                b',' | b';'
                                                    | b')'
                                                    | b']'
                                                    | b'}'
                                                    | b'"'
                                                    | b'\''
                                                    | b'&'
                                            )
                                        {
                                            break;
                                        }
                                        end += 1;
                                    }
                                    end
                                };

                                if val_end > val_start {
                                    out.push_str(REDACTED_VALUE);
                                    i = val_end;
                                    continue;
                                }
                            }
                        }
                    }
                }
            }
        }

        if !next_char_push(input, &mut out, &mut i) {
            break;
        }
    }

    out
}

fn is_valid_jwt_segment(seg: &[u8]) -> bool {
    let mut eq_count = 0usize;
    let mut body_len = 0usize;
    let mut seen_eq = false;
    for &b in seg {
        if b == b'=' {
            seen_eq = true;
            eq_count += 1;
            if eq_count > 2 {
                return false;
            }
        } else if !seen_eq && is_b64url_byte(b) {
            body_len += 1;
        } else {
            return false;
        }
    }
    body_len >= 4
}

fn redact_jwt_tokens(input: &str) -> String {
    let bytes = input.as_bytes();
    let mut out = String::with_capacity(input.len());
    let mut i = 0;

    while i < bytes.len() {
        let prev_ok = i == 0 || !is_b64url_byte(bytes[i - 1]);
        if prev_ok && bytes[i..].starts_with(b"eyJ") {
            let mut j = i;
            while j < bytes.len() && (is_b64url_byte(bytes[j]) || matches!(bytes[j], b'.' | b'=')) {
                j += 1;
            }
            let mut jwt_end = j;
            while jwt_end > i && bytes[jwt_end - 1] == b'.' {
                jwt_end -= 1;
            }
            let candidate = &bytes[i..jwt_end];
            let mut parts = candidate.split(|&b| b == b'.');
            let is_jwt = matches!(
                (parts.next(), parts.next(), parts.next(), parts.next()),
                (Some(a), Some(b), Some(c), None)
                    if is_valid_jwt_segment(a)
                        && is_valid_jwt_segment(b)
                        && is_valid_jwt_segment(c)
            );
            if is_jwt {
                out.push_str(REDACTED_VALUE);
                i = jwt_end;
                continue;
            }
        }

        if !next_char_push(input, &mut out, &mut i) {
            break;
        }
    }

    out
}

/// Scrubs URL query strings/fragments/userinfo, auth schemes, JWTs, cookies,
/// secrets, tokens, DM bodies, and peer IDs while preserving `channel_id`,
/// `token_count`, and `identity`. Idempotent and panic-free.
pub fn redact_diagnostics_text(input: &str) -> String {
    if input.is_empty() {
        return String::new();
    }
    let step1 = redact_embedded_urls(input);
    let step2 = redact_auth_schemes(&step1);
    let step3 = redact_key_values(&step2);
    redact_jwt_tokens(&step3)
}

/// Applies double-redaction defense-in-depth over arbitrary text.
pub fn double_redact_text(input: &str) -> String {
    let once = redact_diagnostics_text(input);
    redact_diagnostics_text(&once)
}

/// Recursively redacts all sensitive keys and string leaves inside a JSON value.
pub fn redact_json_value(value: &mut Value) {
    match value {
        Value::String(s) => {
            *s = double_redact_text(s);
        }
        Value::Array(items) => {
            for item in items {
                redact_json_value(item);
            }
        }
        Value::Object(map) => {
            for (k, v) in map.iter_mut() {
                if is_sensitive_key(k) {
                    *v = Value::String(REDACTED_VALUE.to_string());
                } else {
                    redact_json_value(v);
                }
            }
        }
        Value::Null | Value::Bool(_) | Value::Number(_) => {}
    }
}

fn truncate_utf8_chars(input: &str, max_chars: usize) -> (String, bool) {
    for (count, (byte_idx, _)) in input.char_indices().enumerate() {
        if count == max_chars {
            return (input[..byte_idx].to_string(), true);
        }
    }
    (input.to_string(), false)
}

// ============================================================================
// Bounded 0o600 Crash Breadcrumb & Panic Hook
// ============================================================================

/// Bounded, double-redacted crash breadcrumb persisted atomically before exit.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct CrashBreadcrumb {
    pub schema_version: u32,
    pub timestamp: String,
    pub app_version: String,
    pub build_number: String,
    pub platform: String,
    pub os_version: String,
    pub exception_name: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub location: Option<String>,
    pub reason: String,
    pub call_stack_symbols: Vec<String>,
    pub truncated: bool,
}

impl CrashBreadcrumb {
    /// Constructs a new breadcrumb from raw panic metadata (redacted immediately).
    pub fn from_panic_details(
        timestamp_epoch_secs: u64,
        location: Option<String>,
        reason: String,
        call_stack_symbols: Vec<String>,
    ) -> Self {
        let version = current_client_version().to_string();
        Self {
            schema_version: DIAGNOSTICS_SCHEMA_VERSION,
            timestamp: format_epoch_secs_utc(timestamp_epoch_secs),
            app_version: version,
            build_number: env!("CARGO_PKG_VERSION").to_string(),
            platform: "linux".to_string(),
            os_version: format!("{} ({})", std::env::consts::OS, std::env::consts::ARCH),
            exception_name: "rust_panic".to_string(),
            location: location.map(|loc| double_redact_text(&loc)),
            reason: double_redact_text(&reason),
            call_stack_symbols: call_stack_symbols
                .into_iter()
                .map(|line| double_redact_text(&line))
                .collect(),
            truncated: false,
        }
    }

    /// Returns a double-redacted copy of this breadcrumb.
    pub fn redacted(&self) -> Self {
        Self {
            schema_version: self.schema_version,
            timestamp: double_redact_text(&self.timestamp),
            app_version: double_redact_text(&self.app_version),
            build_number: double_redact_text(&self.build_number),
            platform: double_redact_text(&self.platform),
            os_version: double_redact_text(&self.os_version),
            exception_name: double_redact_text(&self.exception_name),
            location: self.location.as_deref().map(double_redact_text),
            reason: double_redact_text(&self.reason),
            call_stack_symbols: self
                .call_stack_symbols
                .iter()
                .map(|s| double_redact_text(s))
                .collect(),
            truncated: self.truncated,
        }
    }

    /// One-line redacted summary suitable for the Safe Mode recovery UI.
    pub fn summary_line(&self) -> String {
        let safe_name = double_redact_text(&self.exception_name);
        let safe_reason = double_redact_text(&self.reason);
        match self.location.as_deref().map(double_redact_text) {
            Some(loc) if !loc.is_empty() && !safe_reason.is_empty() => {
                format!("{safe_name} at {loc}: {safe_reason}")
            }
            Some(loc) if !loc.is_empty() => format!("{safe_name} at {loc}"),
            _ if !safe_reason.is_empty() => format!("{safe_name}: {safe_reason}"),
            _ => safe_name,
        }
    }

    /// Encodes a bounded, redacted UTF-8 JSON representation whose length never
    /// exceeds `max_bytes` (when large enough for the minimal envelope).
    pub fn encode_bounded(
        &self,
        max_bytes: usize,
        max_frames: usize,
        max_field_chars: usize,
    ) -> Option<Vec<u8>> {
        let safe_max_bytes = max_bytes.max(256);
        let safe_max_field = max_field_chars.max(16);
        let scrubbed = self.redacted();
        let mut truncated = scrubbed.truncated;

        let (timestamp, t1) = truncate_utf8_chars(&scrubbed.timestamp, 64);
        let (app_version, t2) = truncate_utf8_chars(&scrubbed.app_version, 64);
        let (build_number, t3) = truncate_utf8_chars(&scrubbed.build_number, 64);
        let (platform, t4) = truncate_utf8_chars(&scrubbed.platform, 32);
        let (os_version, t5) = truncate_utf8_chars(&scrubbed.os_version, 96);
        let (exception_name, t6) = truncate_utf8_chars(&scrubbed.exception_name, 128);
        let (mut reason, t7) = truncate_utf8_chars(&scrubbed.reason, safe_max_field);
        let mut location = scrubbed.location.map(|loc| {
            let (trimmed, was_cut) = truncate_utf8_chars(&loc, 256);
            if was_cut {
                truncated = true;
            }
            trimmed
        });
        if t1 || t2 || t3 || t4 || t5 || t6 || t7 {
            truncated = true;
        }

        let mut frames = Vec::new();
        for (idx, frame) in scrubbed.call_stack_symbols.iter().enumerate() {
            if idx >= max_frames {
                truncated = true;
                break;
            }
            let (trimmed, was_cut) = truncate_utf8_chars(frame, 256);
            if was_cut {
                truncated = true;
            }
            frames.push(trimmed);
        }

        loop {
            let candidate = Self {
                schema_version: scrubbed.schema_version,
                timestamp: timestamp.clone(),
                app_version: app_version.clone(),
                build_number: build_number.clone(),
                platform: platform.clone(),
                os_version: os_version.clone(),
                exception_name: exception_name.clone(),
                location: location.clone(),
                reason: reason.clone(),
                call_stack_symbols: frames.clone(),
                truncated,
            };
            let encoded = serde_json::to_vec(&candidate).ok()?;
            if encoded.len() <= safe_max_bytes {
                return Some(encoded);
            }
            truncated = true;
            if !frames.is_empty() {
                frames.pop();
                continue;
            }
            if !reason.is_empty() {
                let target_chars = reason.chars().count() / 2;
                let (shorter, _) = truncate_utf8_chars(&reason, target_chars);
                reason = shorter;
                continue;
            }
            if let Some(loc) = location.take() {
                if !loc.is_empty() {
                    continue;
                }
            }
            return None;
        }
    }
}

/// Atomically writes a bounded, redacted `0o600` crash breadcrumb into `dir`.
pub fn write_crash_breadcrumb(dir: &Path, breadcrumb: &CrashBreadcrumb) -> io::Result<PathBuf> {
    let bytes = breadcrumb
        .encode_bounded(
            MAX_CRASH_BREADCRUMB_BYTES,
            MAX_CRASH_STACK_FRAMES,
            MAX_CRASH_FIELD_CHARS,
        )
        .ok_or_else(|| io::Error::other("failed to encode bounded crash breadcrumb"))?;
    let path = dir.join(CRASH_BREADCRUMB_FILE_NAME);
    write_private_file_atomic(&path, &bytes)?;
    Ok(path)
}

/// Loads and double-redacts the persisted crash breadcrumb from `dir`.
pub fn load_redacted_crash_breadcrumb(dir: &Path) -> Option<CrashBreadcrumb> {
    let path = dir.join(CRASH_BREADCRUMB_FILE_NAME);
    let raw = read_bounded_utf8(&path, MAX_STATE_READ_BYTES)?;
    let parsed: CrashBreadcrumb = serde_json::from_str(&raw).ok()?;
    Some(parsed.redacted())
}

/// Removes the persisted crash breadcrumb from `dir` (ignoring missing files).
pub fn clear_crash_breadcrumb(dir: &Path) {
    let path = dir.join(CRASH_BREADCRUMB_FILE_NAME);
    let _ = fs::remove_file(path);
}

/// Loads and double-redacts the default XDG crash breadcrumb, if present.
pub fn load_default_redacted_crash_breadcrumb() -> Option<CrashBreadcrumb> {
    load_redacted_crash_breadcrumb(&default_crash_dir())
}

/// Removes the default XDG crash breadcrumb, if present.
pub fn clear_default_crash_breadcrumb() {
    clear_crash_breadcrumb(&default_crash_dir());
}

fn extract_panic_payload(info: &PanicHookInfo<'_>) -> String {
    if let Some(s) = info.payload().downcast_ref::<&str>() {
        (*s).to_string()
    } else if let Some(s) = info.payload().downcast_ref::<String>() {
        s.clone()
    } else {
        "non-string panic payload".to_string()
    }
}

fn capture_bounded_backtrace_lines() -> Vec<String> {
    let bt = Backtrace::force_capture();
    let text = bt.to_string();
    text.lines()
        .map(str::trim)
        .filter(|line| !line.is_empty())
        .take(MAX_CRASH_STACK_FRAMES)
        .map(ToOwned::to_owned)
        .collect()
}

struct ReentrancyGuard;

impl Drop for ReentrancyGuard {
    fn drop(&mut self) {
        IN_PANIC_HOOK.store(false, Ordering::Release);
    }
}

fn record_panic_breadcrumb(info: &PanicHookInfo<'_>, dir: &Path) {
    if IN_PANIC_HOOK.swap(true, Ordering::AcqRel) {
        return;
    }
    let _guard = ReentrancyGuard;
    let location = info
        .location()
        .map(|loc| format!("{}:{}:{}", loc.file(), loc.line(), loc.column()));
    let reason = extract_panic_payload(info);
    let frames = capture_bounded_backtrace_lines();
    let breadcrumb =
        CrashBreadcrumb::from_panic_details(now_epoch_secs(), location, reason, frames);
    let _ = write_crash_breadcrumb(dir, &breadcrumb);
}

/// Installs a panic hook that writes a bounded, double-redacted `0o600` XDG
/// crash breadcrumb and then chains the previously installed hook.
///
/// Safe to call multiple times (only installs once). Never panics on I/O errors
/// and guards against re-entrancy atomically.
pub fn install_panic_hook() {
    if PANIC_HOOK_INSTALLED.swap(true, Ordering::AcqRel) {
        return;
    }
    let prior_hook = std::panic::take_hook();
    std::panic::set_hook(Box::new(move |info| {
        let dir = default_crash_dir();
        record_panic_breadcrumb(info, &dir);
        prior_hook(info);
    }));
}

// ============================================================================
// 2-in-15s Crash-Loop Safe Mode Guard (Preserves Secret Service Credentials)
// ============================================================================

/// Minimal persisted state for [`StartupCrashGuard`] (zero credentials or PII).
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct StartupGuardState {
    pub schema_version: u32,
    pub unclean_exit_count: u32,
    pub pending_launch: bool,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub last_launch_epoch_secs: Option<u64>,
    pub safe_mode_active: bool,
    pub updated_at_epoch_secs: u64,
}

impl Default for StartupGuardState {
    fn default() -> Self {
        Self {
            schema_version: DIAGNOSTICS_SCHEMA_VERSION,
            unclean_exit_count: 0,
            pending_launch: false,
            last_launch_epoch_secs: None,
            safe_mode_active: false,
            updated_at_epoch_secs: 0,
        }
    }
}

/// Evaluation snapshot returned by [`StartupCrashGuard`].
///
/// Invariant: crash-loop detection and Safe Mode never delete or clear
/// freedesktop Secret Service keyring entries (`SECRET_SERVICE_NAME = "mumbo"`).
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct StartupCrashGuardSnapshot {
    pub should_enter_safe_mode: bool,
    pub unclean_exit_count: u32,
    pub threshold: u32,
    pub stability_window_secs: u64,
    pub last_unclean_launch_age_secs: Option<u64>,
    pub safe_mode_active: bool,
    pub preserves_secret_service_credentials: bool,
}

impl Default for StartupCrashGuardSnapshot {
    fn default() -> Self {
        Self {
            should_enter_safe_mode: false,
            unclean_exit_count: 0,
            threshold: DEFAULT_UNCLEAN_EXIT_THRESHOLD,
            stability_window_secs: DEFAULT_STABILITY_WINDOW_SECS,
            last_unclean_launch_age_secs: None,
            safe_mode_active: false,
            preserves_secret_service_credentials: true,
        }
    }
}

/// Clock callback abstraction for deterministic offline testing.
pub type EpochClock = Arc<dyn Fn() -> u64 + Send + Sync>;

/// Crash-loop detector triggering Safe Mode after `threshold` (default `2`)
/// consecutive unclean exits within `stability_window_secs` (default `15 s`).
pub struct StartupCrashGuard {
    dir: PathBuf,
    threshold: u32,
    stability_window_secs: u64,
    clock: EpochClock,
    last_snapshot: Mutex<StartupCrashGuardSnapshot>,
}

impl StartupCrashGuard {
    /// Creates a guard backed by `dir` with injectable threshold, window, and clock.
    pub fn new(
        dir: PathBuf,
        threshold: u32,
        stability_window_secs: u64,
        clock: EpochClock,
    ) -> Self {
        let threshold = threshold.max(1);
        let stability_window_secs = stability_window_secs.max(1);
        Self {
            dir,
            threshold,
            stability_window_secs,
            clock,
            last_snapshot: Mutex::new(StartupCrashGuardSnapshot {
                threshold,
                stability_window_secs,
                ..StartupCrashGuardSnapshot::default()
            }),
        }
    }

    /// Creates the default production guard under `$XDG_STATE_HOME/mumbo/crash`.
    pub fn default_xdg() -> Self {
        Self::new(
            default_crash_dir(),
            DEFAULT_UNCLEAN_EXIT_THRESHOLD,
            DEFAULT_STABILITY_WINDOW_SECS,
            Arc::new(now_epoch_secs),
        )
    }

    fn state_path(&self) -> PathBuf {
        self.dir.join(STARTUP_GUARD_FILE_NAME)
    }

    fn load_state(&self) -> StartupGuardState {
        let Some(raw) = read_bounded_utf8(&self.state_path(), MAX_STATE_READ_BYTES) else {
            return StartupGuardState::default();
        };
        serde_json::from_str::<StartupGuardState>(&raw).unwrap_or_default()
    }

    fn persist_state(&self, state: &StartupGuardState) {
        if let Ok(bytes) = serde_json::to_vec_pretty(state) {
            let _ = write_private_file_atomic(&self.state_path(), &bytes);
        }
    }

    /// Returns the most recently evaluated [`StartupCrashGuardSnapshot`].
    pub fn current_snapshot(&self) -> StartupCrashGuardSnapshot {
        self.last_snapshot
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .clone()
    }

    /// Records an app launch, evaluates whether prior unclean exits crossed the
    /// crash-loop threshold, and persists updated state with `0o600` permissions.
    pub fn record_launch(&self) -> StartupCrashGuardSnapshot {
        let now = (self.clock)();
        let previous = self.load_state();

        let (new_count, last_age) = if previous.pending_launch {
            match previous
                .last_launch_epoch_secs
                .and_then(|ts| now.checked_sub(ts))
            {
                Some(elapsed) if elapsed < self.stability_window_secs => (
                    previous
                        .unclean_exit_count
                        .saturating_add(1)
                        .min(MAX_STORED_UNCLEAN_COUNT),
                    Some(elapsed),
                ),
                _ => (0, None),
            }
        } else {
            (0, None)
        };

        let next = StartupGuardState {
            schema_version: DIAGNOSTICS_SCHEMA_VERSION,
            unclean_exit_count: new_count,
            pending_launch: true,
            last_launch_epoch_secs: Some(now),
            safe_mode_active: false,
            updated_at_epoch_secs: now,
        };
        self.persist_state(&next);

        let snapshot = StartupCrashGuardSnapshot {
            should_enter_safe_mode: new_count >= self.threshold,
            unclean_exit_count: new_count,
            threshold: self.threshold,
            stability_window_secs: self.stability_window_secs,
            last_unclean_launch_age_secs: last_age,
            safe_mode_active: false,
            preserves_secret_service_credentials: true,
        };
        *self.last_snapshot.lock().unwrap_or_else(|e| e.into_inner()) = snapshot.clone();
        snapshot
    }

    /// Marks the current launch stable (alive `>= stability_window_secs`) and
    /// resets the consecutive unclean-exit counter.
    pub fn mark_launch_stabilized(&self) {
        self.clear_pending_and_reset();
    }

    /// Records a graceful shutdown, clearing pending launch state and resetting
    /// the crash-loop counter.
    pub fn record_clean_shutdown(&self) {
        self.clear_pending_and_reset();
    }

    /// Records that the user entered Safe Mode without clearing keyring secrets.
    pub fn mark_safe_mode_entered(&self) {
        let now = (self.clock)();
        let mut guard = self.last_snapshot.lock().unwrap_or_else(|e| e.into_inner());
        let count = guard.unclean_exit_count;
        let next = StartupGuardState {
            schema_version: DIAGNOSTICS_SCHEMA_VERSION,
            unclean_exit_count: count,
            pending_launch: false,
            last_launch_epoch_secs: None,
            safe_mode_active: true,
            updated_at_epoch_secs: now,
        };
        self.persist_state(&next);
        guard.safe_mode_active = true;
        guard.preserves_secret_service_credentials = true;
    }

    /// Resets the crash-loop counter and opens a fresh stability window when
    /// the user chooses `"Continue Normally"`.
    pub fn acknowledge_and_reset_for_normal_launch(&self) {
        let now = (self.clock)();
        let next = StartupGuardState {
            schema_version: DIAGNOSTICS_SCHEMA_VERSION,
            unclean_exit_count: 0,
            pending_launch: true,
            last_launch_epoch_secs: Some(now),
            safe_mode_active: false,
            updated_at_epoch_secs: now,
        };
        self.persist_state(&next);
        let mut guard = self.last_snapshot.lock().unwrap_or_else(|e| e.into_inner());
        *guard = StartupCrashGuardSnapshot {
            should_enter_safe_mode: false,
            unclean_exit_count: 0,
            threshold: self.threshold,
            stability_window_secs: self.stability_window_secs,
            last_unclean_launch_age_secs: None,
            safe_mode_active: false,
            preserves_secret_service_credentials: true,
        };
    }

    fn clear_pending_and_reset(&self) {
        let now = (self.clock)();
        let next = StartupGuardState {
            schema_version: DIAGNOSTICS_SCHEMA_VERSION,
            unclean_exit_count: 0,
            pending_launch: false,
            last_launch_epoch_secs: None,
            safe_mode_active: false,
            updated_at_epoch_secs: now,
        };
        self.persist_state(&next);
        let mut guard = self.last_snapshot.lock().unwrap_or_else(|e| e.into_inner());
        *guard = StartupCrashGuardSnapshot {
            should_enter_safe_mode: false,
            unclean_exit_count: 0,
            threshold: self.threshold,
            stability_window_secs: self.stability_window_secs,
            last_unclean_launch_age_secs: None,
            safe_mode_active: false,
            preserves_secret_service_credentials: true,
        };
    }
}

// ============================================================================
// 1-Click Double-Redacted Diagnostic Bundle Exporter
// ============================================================================

/// Non-secret metadata embedded in the exported diagnostic bundle.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct DiagnosticBundleMetadata {
    pub platform: String,
    pub app_version: String,
    pub build_number: String,
    pub os_version: String,
    pub arch: String,
    pub exported_at: String,
    pub safe_mode_active: bool,
    pub crash_loop_count: u32,
    pub update_channel: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub last_update_check_at: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub last_update_check_epoch_secs: Option<u64>,
    pub update_state_summary: String,
    pub entry_count: usize,
    pub has_crash_breadcrumb: bool,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub session_snapshot: Option<Value>,
}

/// Complete double-redacted diagnostic bundle (`schema_version = 1`).
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct RedactedDiagnosticBundle {
    pub schema_version: u32,
    pub metadata: DiagnosticBundleMetadata,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub crash_breadcrumb: Option<CrashBreadcrumb>,
    pub entries: Vec<String>,
}

/// Parameters for building a [`RedactedDiagnosticBundle`].
pub struct DiagnosticBundleInput {
    pub app_version: String,
    pub exported_at_epoch_secs: u64,
    pub safe_mode_active: bool,
    pub crash_loop_count: u32,
    pub update_channel: UpdateChannel,
    pub last_update_check_epoch_secs: Option<u64>,
    pub update_state_summary: String,
    pub crash_breadcrumb: Option<CrashBreadcrumb>,
    pub session_snapshot: Option<Value>,
    pub entries: Vec<String>,
}

/// Builds a double-redacted [`RedactedDiagnosticBundle`] aligned with
/// `docs/ui-reference/reliability-and-ota-diagnostics/README.md` §5.
pub fn export_redacted_diagnostic_bundle(input: DiagnosticBundleInput) -> RedactedDiagnosticBundle {
    let scrubbed_breadcrumb = input.crash_breadcrumb.map(|b| b.redacted());
    let scrubbed_snapshot = input.session_snapshot.map(|mut v| {
        redact_json_value(&mut v);
        v
    });
    let scrubbed_entries: Vec<String> = input
        .entries
        .into_iter()
        .take(200)
        .map(|entry| {
            let (trimmed, _) = truncate_utf8_chars(&double_redact_text(&entry), 512);
            trimmed
        })
        .collect();

    let metadata = DiagnosticBundleMetadata {
        platform: "linux".to_string(),
        app_version: double_redact_text(&input.app_version),
        build_number: double_redact_text(env!("CARGO_PKG_VERSION")),
        os_version: double_redact_text(&format!(
            "{} ({})",
            std::env::consts::OS,
            std::env::consts::ARCH
        )),
        arch: double_redact_text(std::env::consts::ARCH),
        exported_at: format_epoch_secs_utc(input.exported_at_epoch_secs),
        safe_mode_active: input.safe_mode_active,
        crash_loop_count: input.crash_loop_count,
        update_channel: match input.update_channel {
            UpdateChannel::Stable => "stable".to_string(),
            UpdateChannel::Preview => "preview".to_string(),
        },
        last_update_check_at: input
            .last_update_check_epoch_secs
            .map(format_epoch_secs_utc),
        last_update_check_epoch_secs: input.last_update_check_epoch_secs,
        update_state_summary: double_redact_text(&input.update_state_summary),
        entry_count: scrubbed_entries.len(),
        has_crash_breadcrumb: scrubbed_breadcrumb.is_some(),
        session_snapshot: scrubbed_snapshot,
    };

    RedactedDiagnosticBundle {
        schema_version: DIAGNOSTICS_SCHEMA_VERSION,
        metadata,
        crash_breadcrumb: scrubbed_breadcrumb,
        entries: scrubbed_entries,
    }
}

/// Serializes `bundle` to bounded UTF-8 pretty JSON after a second full redaction pass.
pub fn encode_redacted_diagnostic_bundle_json(
    bundle: &RedactedDiagnosticBundle,
) -> Result<Vec<u8>, String> {
    let mut value = serde_json::to_value(bundle)
        .map_err(|err| format!("failed serializing diagnostic bundle: {err}"))?;
    redact_json_value(&mut value);

    // Ensure bounded size by trimming `entries` from the oldest end first if needed.
    let mut bytes = serde_json::to_vec_pretty(&value)
        .map_err(|err| format!("failed encoding diagnostic bundle JSON: {err}"))?;
    while bytes.len() > MAX_DIAGNOSTIC_BUNDLE_BYTES {
        let trimmed = value
            .get_mut("entries")
            .and_then(Value::as_array_mut)
            .is_some_and(|arr| {
                if arr.is_empty() {
                    false
                } else {
                    arr.remove(0);
                    true
                }
            });
        if trimmed {
            if let Some(count) = value.get("entries").and_then(Value::as_array).map(Vec::len) {
                if let Some(meta) = value.get_mut("metadata").and_then(Value::as_object_mut) {
                    meta.insert("entry_count".to_string(), Value::from(count));
                }
            }
            bytes = serde_json::to_vec_pretty(&value)
                .map_err(|err| format!("failed encoding trimmed diagnostic bundle: {err}"))?;
            continue;
        }
        if let Some(meta) = value.get_mut("metadata").and_then(Value::as_object_mut) {
            if meta.remove("session_snapshot").is_some() {
                bytes = serde_json::to_vec_pretty(&value)
                    .map_err(|err| format!("failed encoding compact diagnostic bundle: {err}"))?;
                continue;
            }
        }
        return Err("diagnostic bundle exceeds maximum allowed size".to_string());
    }
    Ok(bytes)
}

/// Writes `bundle` atomically to `path` with `0o600` permissions on Unix.
pub fn write_redacted_diagnostic_bundle(
    path: &Path,
    bundle: &RedactedDiagnosticBundle,
) -> Result<(), String> {
    let bytes = encode_redacted_diagnostic_bundle_json(bundle)?;
    write_private_file_atomic(path, &bytes)
        .map_err(|err| format!("failed writing diagnostic bundle: {err}"))
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::sync::atomic::AtomicU64;

    fn make_temp_dir(label: &str) -> PathBuf {
        let dir = std::env::temp_dir().join(format!(
            "mumbo-linux-diag-test-{label}-{}-{}",
            std::process::id(),
            DIAG_TEMP_SEQ.fetch_add(1, Ordering::Relaxed)
        ));
        fs::create_dir_all(&dir).unwrap();
        dir
    }

    #[test]
    fn redacts_secrets_tokens_cookies_dm_bodies_peer_ids_and_urls_idempotently() {
        let jwt =
            "eyJhbGciOiJIUzI1NiIsInR5cCI6IkpXVCJ9.eyJzdWIiOiIxMjM0NTY3ODkwIn0.signature_abc123";
        let raw = format!(
            "GET https://admin:superpw@voice.example.com/room?token=qtok&foo=bar#frag \
             wss://u:p@sfu.example.com/rtc?access_token=wssecret \
             Authorization: Bearer bearer-tok-123 \
             Basic dXNlcjpwYXNz \
             LIVEKIT_API_SECRET=lk-secret-val \
             MUMBO_MCP_AUTH_TOKEN=mcp-tok-val \
             MUMBO_ADMIN_BOOTSTRAP_TOKEN=boot-tok-val \
             password=my-pass secret=my-sec token=my-tok access_token=at-val refresh_token=rt-val \
             api_key=ak-val stream_key=sk-val peer_id=peer-999 \
             \"dm_body\": \"private hello world\" \
             message_body=another secret, body=raw body content=more private \
             jwt={jwt} standalone={jwt} \
             channel_id=chan-42 token_count=7 identity=alice"
        );
        let once = redact_diagnostics_text(&raw);
        let twice = redact_diagnostics_text(&once);
        assert_eq!(once, twice, "redaction must be idempotent");

        for leaked in [
            "superpw",
            "qtok",
            "foo=bar",
            "#frag",
            "wssecret",
            "bearer-tok-123",
            "dXNlcjpwYXNz",
            "lk-secret-val",
            "mcp-tok-val",
            "boot-tok-val",
            "my-pass",
            "my-sec",
            "my-tok",
            "at-val",
            "rt-val",
            "ak-val",
            "sk-val",
            "peer-999",
            "private hello world",
            "another secret",
            "raw body",
            "more private",
            "signature_abc123",
        ] {
            assert!(!once.contains(leaked), "leaked `{leaked}` in `{once}`");
        }

        // Non-secret diagnostics stay intact.
        assert!(once.contains("channel_id=chan-42"));
        assert!(once.contains("token_count=7"));
        assert!(once.contains("identity=alice"));
        assert!(once.contains("https://voice.example.com/room"));
        assert!(once.contains("wss://sfu.example.com/rtc"));
        assert!(once.contains("Authorization: Bearer <redacted>"));
        assert!(once.contains("Basic <redacted>"));
        assert!(once.contains("\"dm_body\": \"<redacted>\""));
    }

    #[test]
    fn redacts_cookie_and_set_cookie_headers_to_eol() {
        let header = "Set-Cookie: sid=topsecret123; Path=/; HttpOnly\nCookie: a=secretA; b=secretB\nchannel_id=general";
        let scrubbed = redact_diagnostics_text(header);
        assert!(!scrubbed.contains("topsecret123"));
        assert!(!scrubbed.contains("secretA"));
        assert!(!scrubbed.contains("secretB"));
        assert!(scrubbed.contains("Set-Cookie: <redacted>"));
        assert!(scrubbed.contains("Cookie: <redacted>"));
        assert!(scrubbed.contains("channel_id=general"));
        assert_eq!(redact_diagnostics_text(&scrubbed), scrubbed);
    }

    #[test]
    fn redacts_sentence_final_jwt_non_bearer_auth_and_rust_debug_option_secrets() {
        let jwt = "eyJhbGciOiJIUzI1NiJ9.eyJzdWIiOiIxMjM0NTY3ODkwIn0.sig_sentence_end";
        let raw = format!(
            "Rejected token {jwt}.\n\
             Authorization: NTLM TlRMTVNTUAADAAAAGAAYA\n\
             Authorization: Digest username=\"alice\", response=\"deadbeefdigest\"\n\
             DebugState {{ token: Some(\"opt-tok-secret\"), password: Some('opt-pw-secret'), dm_body: Some(\"private opt dm\"), channel_id: Some(\"chan-7\") }}"
        );
        let once = redact_diagnostics_text(&raw);
        let twice = redact_diagnostics_text(&once);
        assert_eq!(once, twice, "redaction must be idempotent");

        for leaked in [
            "sig_sentence_end",
            "TlRMTVNTUAADAAAAGAAYA",
            "deadbeefdigest",
            "username=\"alice\"",
            "opt-tok-secret",
            "opt-pw-secret",
            "private opt dm",
        ] {
            assert!(!once.contains(leaked), "leaked `{leaked}` in `{once}`");
        }
        assert!(once.contains("Rejected token <redacted>."));
        assert!(once.contains("Authorization: <redacted>\nAuthorization: <redacted>"));
        assert!(once.contains("token: Some(\"<redacted>\")"));
        assert!(once.contains("password: Some('<redacted>')"));
        assert!(once.contains("dm_body: Some(\"<redacted>\")"));
        assert!(once.contains("channel_id: Some(\"chan-7\")"));
    }

    #[test]
    fn crash_breadcrumb_writes_private_bounded_file_and_clears() {
        let dir = make_temp_dir("breadcrumb");
        let frames: Vec<String> = (0..30)
            .map(|i| format!("frame {i} token=frame-secret-{i}"))
            .collect();
        let breadcrumb = CrashBreadcrumb::from_panic_details(
            1_700_000_000,
            Some("clients/linux/src/api.rs:42:7".to_string()),
            format!(
                "boom {} https://u:p@example.com/a?tok=z dm_body=hi",
                "x".repeat(6_000)
            ),
            frames,
        );
        let path = write_crash_breadcrumb(&dir, &breadcrumb).expect("write breadcrumb");
        let raw_bytes = fs::read(&path).unwrap();
        assert!(raw_bytes.len() <= MAX_CRASH_BREADCRUMB_BYTES);

        #[cfg(unix)]
        {
            use std::os::unix::fs::PermissionsExt;
            let file_mode = fs::metadata(&path).unwrap().permissions().mode() & 0o777;
            let dir_mode = fs::metadata(&dir).unwrap().permissions().mode() & 0o777;
            assert_eq!(file_mode, 0o600);
            assert_eq!(dir_mode, 0o700);
        }

        let loaded = load_redacted_crash_breadcrumb(&dir).expect("load breadcrumb");
        assert!(loaded.truncated);
        assert!(loaded.call_stack_symbols.len() <= MAX_CRASH_STACK_FRAMES);
        let encoded = String::from_utf8(raw_bytes).unwrap();
        assert!(!encoded.contains("frame-secret-"));
        assert!(!encoded.contains("tok=z"));
        assert!(!encoded.contains("u:p@"));

        clear_crash_breadcrumb(&dir);
        assert!(load_redacted_crash_breadcrumb(&dir).is_none());
        let _ = fs::remove_dir_all(&dir);
    }

    #[test]
    fn startup_crash_guard_triggers_after_two_unclean_exits_and_resets_safely() {
        let dir = make_temp_dir("guard");
        let clock_val = Arc::new(AtomicU64::new(1_000));
        let clock_ref = Arc::clone(&clock_val);
        let guard = StartupCrashGuard::new(
            dir.clone(),
            DEFAULT_UNCLEAN_EXIT_THRESHOLD,
            DEFAULT_STABILITY_WINDOW_SECS,
            Arc::new(move || clock_ref.load(Ordering::Relaxed)),
        );

        // Launch 1 (fresh) -> count 0, no Safe Mode.
        let s1 = guard.record_launch();
        assert!(!s1.should_enter_safe_mode);
        assert_eq!(s1.unclean_exit_count, 0);
        assert!(s1.preserves_secret_service_credentials);

        #[cfg(unix)]
        {
            use std::os::unix::fs::PermissionsExt;
            let mode = fs::metadata(dir.join(STARTUP_GUARD_FILE_NAME))
                .unwrap()
                .permissions()
                .mode()
                & 0o777;
            assert_eq!(mode, 0o600);
        }

        // Launch 2 within 15s (after crash #1) -> count 1, still below threshold 2.
        clock_val.store(1_005, Ordering::Relaxed);
        let s2 = guard.record_launch();
        assert!(!s2.should_enter_safe_mode);
        assert_eq!(s2.unclean_exit_count, 1);

        // Launch 3 within 15s (after crash #2) -> count 2, triggers Safe Mode!
        clock_val.store(1_010, Ordering::Relaxed);
        let s3 = guard.record_launch();
        assert!(s3.should_enter_safe_mode);
        assert_eq!(s3.unclean_exit_count, 2);
        assert!(s3.preserves_secret_service_credentials);

        // Marking Safe Mode entered does not clear credentials or panic.
        guard.mark_safe_mode_entered();
        assert!(guard.current_snapshot().safe_mode_active);
        assert!(
            guard
                .current_snapshot()
                .preserves_secret_service_credentials
        );

        // Stability reset clears counter.
        guard.acknowledge_and_reset_for_normal_launch();
        assert_eq!(guard.current_snapshot().unclean_exit_count, 0);
        guard.mark_launch_stabilized();
        clock_val.store(1_012, Ordering::Relaxed);
        let s4 = guard.record_launch();
        assert!(!s4.should_enter_safe_mode);
        assert_eq!(s4.unclean_exit_count, 0);

        // Clean shutdown clears pending state.
        guard.record_clean_shutdown();
        clock_val.store(1_014, Ordering::Relaxed);
        let s5 = guard.record_launch();
        assert!(!s5.should_enter_safe_mode);
        assert_eq!(s5.unclean_exit_count, 0);

        // Elapsed >= 15s resets automatically even without timer firing.
        clock_val.store(1_030, Ordering::Relaxed);
        let s6 = guard.record_launch();
        assert!(!s6.should_enter_safe_mode);
        assert_eq!(s6.unclean_exit_count, 0);

        // Corrupt JSON is tolerated without panicking.
        fs::write(dir.join(STARTUP_GUARD_FILE_NAME), b"{corrupt json").unwrap();
        let s7 = guard.record_launch();
        assert!(!s7.should_enter_safe_mode);
        assert_eq!(s7.unclean_exit_count, 0);

        let _ = fs::remove_dir_all(&dir);
    }

    #[test]
    fn diagnostic_bundle_double_redacts_all_fields_and_writes_0600() {
        let dir = make_temp_dir("bundle");
        let jwt = "eyJhbGciOiJIUzI1NiJ9.eyJzdWIiOiJ1c2VyMSJ9.deadbeefsig1234";
        let snapshot = serde_json::json!({
            "platform": "linux",
            "selected_channel_id": "chan-9",
            "token_count": 3,
            "identity": "alice",
            "peer_id": "secret-peer-777",
            "dm_body": "top secret dm",
            "token": "secret-json-token",
            "note": format!("https://u:p@voice.example.com/x?api_key=leakme jwt={jwt}")
        });
        let breadcrumb = CrashBreadcrumb::from_panic_details(
            1_700_000_000,
            Some("src/main.rs:10:1".to_string()),
            "panic with LIVEKIT_API_SECRET=lk-boom".to_string(),
            vec!["0: mumbo_linux::main password=pw123".to_string()],
        );
        let bundle = export_redacted_diagnostic_bundle(DiagnosticBundleInput {
            app_version: "0.2.0".to_string(),
            exported_at_epoch_secs: 1_700_000_050,
            safe_mode_active: true,
            crash_loop_count: 2,
            update_channel: UpdateChannel::Stable,
            last_update_check_epoch_secs: Some(1_700_000_000),
            update_state_summary: "update_available_mandatory(0.3.0)".to_string(),
            crash_breadcrumb: Some(breadcrumb),
            session_snapshot: Some(snapshot),
            entries: vec!["Cookie: session=ck-secret\nchannel_id=chan-9".to_string()],
        });

        let out_path = dir.join(DIAGNOSTIC_BUNDLE_FILE_NAME);
        write_redacted_diagnostic_bundle(&out_path, &bundle).expect("write bundle");
        let text = fs::read_to_string(&out_path).unwrap();

        #[cfg(unix)]
        {
            use std::os::unix::fs::PermissionsExt;
            let mode = fs::metadata(&out_path).unwrap().permissions().mode() & 0o777;
            assert_eq!(mode, 0o600);
        }

        for forbidden in [
            "secret-peer-777",
            "top secret dm",
            "secret-json-token",
            "api_key=leakme",
            "deadbeefsig1234",
            "lk-boom",
            "pw123",
            "ck-secret",
            "u:p@",
        ] {
            assert!(!text.contains(forbidden), "leaked `{forbidden}` in bundle");
        }
        assert!(text.contains("\"selected_channel_id\": \"chan-9\""));
        assert!(text.contains("\"token_count\": 3"));
        assert!(text.contains("\"identity\": \"alice\""));
        assert!(text.contains("\"safe_mode_active\": true"));
        assert!(text.contains("\"crash_loop_count\": 2"));
        let _ = fs::remove_dir_all(&dir);
    }
}
