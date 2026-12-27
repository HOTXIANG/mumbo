//! Pure, headless read-receipt presentation, metadata-merge, localization, and
//! avatar-cache helpers replicating the Apple `#562` benchmark
//! (`docs/ui-reference/read-receipts-who-read/`).
//!
//! Zero GTK dependencies and zero new crates; reuses `mumbo_core` DTOs and
//! reader-resolution helpers directly.

use std::collections::{HashMap, HashSet};
use std::sync::Mutex;

use mumbo_core::channel_switch::parse_rfc3339_millis;
use mumbo_core::{format_read_by_summary, readers_for_message, ChatMessage, ReadCursor};

// ---------------------------------------------------------------------------
// Layout Metrics & Design Tokens (`docs/ui-reference/read-receipts-who-read/`)
// ---------------------------------------------------------------------------

/// Circular diameter (px) of mini-avatars in watermark stacks and DM receipts.
pub const MINI_AVATAR_SIZE: i32 = 16;
/// Horizontal overlap (px) between adjacent mini-avatars in a watermark stack.
pub const MINI_AVATAR_OVERLAP: i32 = -4;
/// Horizontal step (px) between consecutive mini-avatar origins (`16 - 4 = 12`).
pub const MINI_AVATAR_STEP: i32 = MINI_AVATAR_SIZE + MINI_AVATAR_OVERLAP;
/// Width (px) of the separating canvas-colored ring around mini-avatars & `+N`.
pub const MINI_AVATAR_RING_WIDTH: f64 = 1.5;
/// Maximum number of leading visible mini-avatars before overflowing to `+N`.
pub const MAX_VISIBLE_MINI_AVATARS: usize = 5;
/// Overflow capsule height (px).
pub const OVERFLOW_CAPSULE_HEIGHT: i32 = 16;
/// Overflow capsule minimum width (px).
pub const OVERFLOW_CAPSULE_MIN_WIDTH: i32 = 20;
/// Horizontal padding (px) inside the `+N` overflow capsule.
pub const OVERFLOW_CAPSULE_H_PADDING: i32 = 4;
/// Circular avatar diameter (px) inside Reader Inspector rows.
pub const INSPECTOR_AVATAR_SIZE: i32 = 28;
/// Reader Inspector popover width (px).
pub const POPOVER_WIDTH: i32 = 280;
/// Reader Inspector popover maximum height (px).
pub const POPOVER_MAX_HEIGHT: i32 = 340;
/// Horizontal padding (px) inside Reader Inspector content.
pub const INSPECTOR_H_PADDING: i32 = 14;
/// Vertical padding (px) inside Reader Inspector content.
pub const INSPECTOR_V_PADDING: i32 = 12;
/// Vertical row spacing (px) inside Reader Inspector sections.
pub const INSPECTOR_ROW_SPACING: i32 = 8;
/// Vertical spacing (px) between Reader Inspector sections.
pub const INSPECTOR_SECTION_SPACING: i32 = 12;

/// 6-color WCAG AA (`>= 4.5:1` with `#FFFFFF` text) initial-letter avatar palette
/// matching Apple `MumboAvatarView.initialFallbackColor` verbatim at 100% opacity.
pub const READER_AVATAR_PALETTE: [&str; 6] = [
    "#1E62D0", "#2E7D32", "#6A1B9A", "#B7472A", "#00695C", "#455A64",
];

/// Static CSS classes corresponding to [`READER_AVATAR_PALETTE`].
pub const READER_AVATAR_CSS_CLASSES: [&str; 6] = [
    "mumbo-reader-avatar-c0",
    "mumbo-reader-avatar-c1",
    "mumbo-reader-avatar-c2",
    "mumbo-reader-avatar-c3",
    "mumbo-reader-avatar-c4",
    "mumbo-reader-avatar-c5",
];

/// Maximum number of cached user avatars per session cache instance.
pub const MAX_AVATAR_CACHE_ENTRIES: usize = 128;
/// Maximum byte length allowed for a cached or downloaded user avatar image.
pub const MAX_AVATAR_DOWNLOAD_BYTES: usize = 256 * 1024;

/// Deterministic palette index matching Apple `MumboAvatarView.initialFallbackColor`.
///
/// Uses the exact same seed (`1469598103934665603`) and prime (`1099511628211`)
/// as `clients/apple/Sources/MumboUI/UserProfileSupport.swift`.
pub fn initial_fallback_color_index(seed: &str) -> usize {
    let mut hash: u64 = 1_469_598_103_934_665_603;
    for byte in seed.bytes() {
        hash ^= u64::from(byte);
        hash = hash.wrapping_mul(1_099_511_628_211);
    }
    (hash as usize) % READER_AVATAR_PALETTE.len()
}

/// Deterministic hex color from [`READER_AVATAR_PALETTE`] for `seed`.
pub fn initial_fallback_color_hex(seed: &str) -> &'static str {
    READER_AVATAR_PALETTE[initial_fallback_color_index(seed)]
}

/// Deterministic GTK CSS class from [`READER_AVATAR_CSS_CLASSES`] for `seed`.
pub fn initial_fallback_css_class(seed: &str) -> &'static str {
    READER_AVATAR_CSS_CLASSES[initial_fallback_color_index(seed)]
}

/// Deterministic uppercase initial character matching Apple `MumboAvatarView.initialCharacter`.
pub fn initial_character(display_name: &str, fallback: &str) -> String {
    let trimmed = display_name.trim();
    if let Some(ch) = trimmed.chars().next() {
        return ch.to_uppercase().to_string();
    }
    let fb = fallback.trim();
    if let Some(ch) = fb.chars().next() {
        return ch.to_uppercase().to_string();
    }
    "?".to_string()
}

/// Computes the WCAG 2.1 contrast ratio between two `#RRGGBB` hex colors.
pub fn wcag_contrast_ratio_hex(fg_hex: &str, bg_hex: &str) -> Option<f64> {
    let l1 = relative_luminance_hex(fg_hex)?;
    let l2 = relative_luminance_hex(bg_hex)?;
    let (hi, lo) = if l1 >= l2 { (l1, l2) } else { (l2, l1) };
    Some((hi + 0.05) / (lo + 0.05))
}

fn relative_luminance_hex(hex: &str) -> Option<f64> {
    let s = hex.trim().strip_prefix('#')?;
    if s.len() != 6 || !s.bytes().all(|b| b.is_ascii_hexdigit()) {
        return None;
    }
    let r = u8::from_str_radix(&s[0..2], 16).ok()?;
    let g = u8::from_str_radix(&s[2..4], 16).ok()?;
    let b = u8::from_str_radix(&s[4..6], 16).ok()?;
    Some(0.2126 * linearize_srgb(r) + 0.7152 * linearize_srgb(g) + 0.0722 * linearize_srgb(b))
}

fn linearize_srgb(channel: u8) -> f64 {
    let c = f64::from(channel) / 255.0;
    if c <= 0.03928 {
        c / 12.92
    } else {
        ((c + 0.055) / 1.055).powf(2.4)
    }
}

// ---------------------------------------------------------------------------
// Localization (`en` / `zh-Hans`)
// ---------------------------------------------------------------------------

/// Supported localization variants for read-receipt strings.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Default)]
pub enum ReaderLocale {
    #[default]
    En,
    ZhHans,
}

impl ReaderLocale {
    /// Parses a POSIX or BCP-47 locale tag (`"zh_CN.UTF-8"`, `"zh-Hans"`, `"en_US"`).
    pub fn from_lang_tag(tag: &str) -> Self {
        let lower = tag.trim().to_ascii_lowercase();
        if lower == "zh"
            || lower.starts_with("zh-")
            || lower.starts_with("zh_")
            || lower.starts_with("zh.")
        {
            Self::ZhHans
        } else {
            Self::En
        }
    }

    /// Detects locale from `LC_ALL`, `LC_MESSAGES`, or `LANG` environment variables.
    pub fn detect_system() -> Self {
        for key in ["LC_ALL", "LC_MESSAGES", "LANG"] {
            if let Ok(val) = std::env::var(key) {
                let trimmed = val.trim();
                if !trimmed.is_empty()
                    && !trimmed.eq_ignore_ascii_case("c")
                    && !trimmed.eq_ignore_ascii_case("posix")
                {
                    return Self::from_lang_tag(trimmed);
                }
            }
        }
        Self::En
    }

    pub fn code(self) -> &'static str {
        match self {
            Self::En => "en",
            Self::ZhHans => "zh-Hans",
        }
    }
}

/// Formats a compact "Read by ..." summary for pre-ordered readers.
///
/// English directly delegates to `mumbo_core::format_read_by_summary`.
/// Simplified Chinese matches `docs/ui-reference/read-receipts-who-read/README.md` §5.
pub fn format_reader_summary_localized(
    readers: &[&ReadCursor],
    max_names: usize,
    locale: ReaderLocale,
) -> Option<String> {
    if readers.is_empty() {
        return None;
    }
    if locale == ReaderLocale::En {
        return format_read_by_summary(readers, max_names);
    }
    if max_names == 0 {
        return Some(format!("{} 人已读", readers.len()));
    }
    let names: Vec<&str> = readers
        .iter()
        .map(|cursor| {
            cursor
                .display_name
                .as_deref()
                .map(str::trim)
                .filter(|n| !n.is_empty())
                .unwrap_or(cursor.identity.as_str())
        })
        .collect();
    if names.len() > max_names {
        return Some(format!(
            "{} 等 {} 人已读",
            names[..max_names].join("、"),
            names.len()
        ));
    }
    match names.as_slice() {
        [only] => Some(format!("{only} 已读")),
        _ => Some(format!("{} 已读", names.join("、"))),
    }
}

/// Formats a DM peer receipt label (`"Read · HH:mm"` or plain `"Read"` when timestamp absent).
pub fn format_dm_receipt_label(read_time_hhmm: Option<&str>, locale: ReaderLocale) -> String {
    let time = read_time_hhmm.map(str::trim).filter(|s| !s.is_empty());
    match (locale, time) {
        (ReaderLocale::En, Some(t)) => format!("Read · {t}"),
        (ReaderLocale::En, None) => "Read".to_string(),
        (ReaderLocale::ZhHans, Some(t)) => format!("已读 · {t}"),
        (ReaderLocale::ZhHans, None) => "已读".to_string(),
    }
}

pub fn menu_read_by_label(locale: ReaderLocale) -> &'static str {
    match locale {
        ReaderLocale::En => "Read by…",
        ReaderLocale::ZhHans => "查看已读人员",
    }
}

pub fn inspector_title_label(locale: ReaderLocale) -> &'static str {
    match locale {
        ReaderLocale::En => "Read receipts",
        ReaderLocale::ZhHans => "已读回执",
    }
}

pub fn inspector_read_header(count: usize, locale: ReaderLocale) -> String {
    match locale {
        ReaderLocale::En => format!("Read by ({count})"),
        ReaderLocale::ZhHans => format!("已读 ({count})"),
    }
}

pub fn inspector_unread_header(count: usize, locale: ReaderLocale) -> String {
    match locale {
        ReaderLocale::En => format!("Not yet read in channel ({count})"),
        ReaderLocale::ZhHans => format!("频道内未读 ({count})"),
    }
}

pub fn inspector_empty_label(locale: ReaderLocale) -> &'static str {
    match locale {
        ReaderLocale::En => "No readers yet",
        ReaderLocale::ZhHans => "暂无已读人员",
    }
}

pub fn inspector_hint_label(locale: ReaderLocale) -> &'static str {
    match locale {
        ReaderLocale::En => "Shows who has read this message",
        ReaderLocale::ZhHans => "查看已读此消息的人员",
    }
}

pub fn inspector_close_label(locale: ReaderLocale) -> &'static str {
    match locale {
        ReaderLocale::En => "Close",
        ReaderLocale::ZhHans => "关闭",
    }
}

/// Slices a reader list into `(visible, overflow_count)` capped at `max_visible`.
pub fn slice_avatar_stack<T>(readers: &[T], max_visible: usize) -> (&[T], usize) {
    let cap = max_visible.max(1);
    if readers.len() <= cap {
        (readers, 0)
    } else {
        (&readers[..cap], readers.len() - cap)
    }
}

/// Parses an RFC3339 timestamp using `mumbo_core` and formats UTC `HH:mm`.
/// Returns `None` when absent or unparseable.
pub fn format_read_timestamp_utc_hhmm(raw: Option<&str>) -> Option<String> {
    let ms = parse_rfc3339_millis(raw?.trim())?;
    let total_secs = ms.div_euclid(1_000);
    let secs_in_day = total_secs.rem_euclid(86_400);
    let hours = secs_in_day / 3_600;
    let minutes = (secs_in_day % 3_600) / 60;
    Some(format!("{hours:02}:{minutes:02}"))
}

// ---------------------------------------------------------------------------
// 5-Step Display-Name Fallback & Non-Regressive Metadata Merge
// ---------------------------------------------------------------------------

/// Trims an optional string and returns `None` when empty or whitespace-only.
pub fn normalize_optional_string(raw: Option<&str>) -> Option<String> {
    raw.map(str::trim)
        .filter(|s| !s.is_empty())
        .map(str::to_string)
}

/// Normalizes an HTTP or cursor ETag by stripping whitespace, an optional weak
/// indicator (`W/` / `w/`), and surrounding double quotes (`"..."`).
/// Returns `None` when empty after stripping.
pub fn normalize_etag(raw: Option<&str>) -> Option<String> {
    let mut s = raw?.trim();
    if let Some(rest) = s.strip_prefix("W/").or_else(|| s.strip_prefix("w/")) {
        s = rest.trim();
    }
    if let Some(unquoted) = s.strip_prefix('"').and_then(|r| r.strip_suffix('"')) {
        s = unquoted.trim();
    }
    (!s.is_empty()).then(|| s.to_string())
}

/// Returns `true` when both ETags normalize to the same non-empty value.
pub fn etags_match(a: Option<&str>, b: Option<&str>) -> bool {
    match (normalize_etag(a), normalize_etag(b)) {
        (Some(x), Some(y)) => x == y,
        _ => false,
    }
}

/// Resolves a reader's display name using the exact 5-step Apple `#562` fallback chain:
/// 1. Local social alias/note
/// 2. `cursor.display_name`
/// 3. Live presence display name
/// 4. History message sender display name
/// 5. Raw `identity`
pub fn resolve_reader_display_name(
    identity: &str,
    cursor_display_name: Option<&str>,
    social_aliases: &HashMap<String, String>,
    presence_names: &HashMap<String, String>,
    history_sender_names: &HashMap<String, String>,
) -> String {
    let id = identity.trim();
    if let Some(alias) = social_aliases
        .get(id)
        .and_then(|s| normalize_optional_string(Some(s)))
    {
        return alias;
    }
    if let Some(cursor_name) = normalize_optional_string(cursor_display_name) {
        return cursor_name;
    }
    if let Some(pres) = presence_names
        .get(id)
        .and_then(|s| normalize_optional_string(Some(s)))
    {
        return pres;
    }
    if let Some(hist) = history_sender_names
        .get(id)
        .and_then(|s| normalize_optional_string(Some(s)))
    {
        return hist;
    }
    id.to_string()
}

/// Non-regressively merges incoming optional reader profile metadata into existing fields.
///
/// - Preserves existing non-empty `display_name`, `has_avatar`, and `avatar_etag`
///   when omitted by partial SSE frames.
/// - Explicitly clears `avatar_etag` to `None` when `incoming_has_avatar == Some(false)`.
///
/// Returns `true` if any stored field changed.
pub fn merge_reader_profile_metadata(
    display_name: &mut Option<String>,
    has_avatar: &mut Option<bool>,
    avatar_etag: &mut Option<String>,
    incoming_display_name: Option<&str>,
    incoming_has_avatar: Option<bool>,
    incoming_avatar_etag: Option<&str>,
) -> bool {
    let mut changed = false;

    if let Some(new_name) = normalize_optional_string(incoming_display_name) {
        if display_name.as_deref() != Some(new_name.as_str()) {
            *display_name = Some(new_name);
            changed = true;
        }
    }

    let clean_etag = normalize_optional_string(incoming_avatar_etag);
    match incoming_has_avatar {
        Some(false) => {
            if *has_avatar != Some(false) {
                *has_avatar = Some(false);
                changed = true;
            }
            if avatar_etag.is_some() {
                *avatar_etag = None;
                changed = true;
            }
        }
        Some(true) => {
            if *has_avatar != Some(true) {
                *has_avatar = Some(true);
                changed = true;
            }
            if let Some(new_etag) = clean_etag {
                if avatar_etag.as_deref() != Some(new_etag.as_str()) {
                    *avatar_etag = Some(new_etag);
                    changed = true;
                }
            }
        }
        None => {
            if *has_avatar != Some(false) {
                if let Some(new_etag) = clean_etag {
                    if avatar_etag.as_deref() != Some(new_etag.as_str()) {
                        *avatar_etag = Some(new_etag);
                        changed = true;
                    }
                }
            }
        }
    }

    changed
}

// ---------------------------------------------------------------------------
// Reader Inspector Data Model
// ---------------------------------------------------------------------------

/// Single reader row displayed inside the Reader Inspector popover.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ReaderRowModel {
    pub identity: String,
    pub display_name: String,
    pub has_avatar: Option<bool>,
    pub avatar_etag: Option<String>,
    pub read_at: Option<String>,
}

/// Unread participant row displayed under `"Not yet read in channel (M)"`.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct UnreadMemberModel {
    pub identity: String,
    pub display_name: String,
}

/// Pure, offline-testable data model for the native GTK4 Reader Inspector popover.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ReaderInspectorModel {
    pub readers: Vec<ReaderRowModel>,
    pub unread_participants: Vec<UnreadMemberModel>,
    pub is_direct_message: bool,
}

impl ReaderInspectorModel {
    pub fn is_empty(&self) -> bool {
        self.readers.is_empty()
    }
}

/// Builds a [`ReaderInspectorModel`] for a channel message using
/// `mumbo_core::readers_for_message` with deterministic ordering.
pub fn build_channel_reader_inspector_model(
    message: &ChatMessage,
    enriched_cursors: &[ReadCursor],
    channel_member_ids: &[String],
    local_identity: Option<&str>,
    social_aliases: &HashMap<String, String>,
    presence_names: &HashMap<String, String>,
    history_sender_names: &HashMap<String, String>,
) -> ReaderInspectorModel {
    let sender_id = message.sender_identity.trim();
    let local_id = local_identity.map(str::trim).filter(|s| !s.is_empty());

    let core_readers = if message.id.trim().is_empty() {
        Vec::new()
    } else {
        readers_for_message(message, enriched_cursors)
    };

    let mut seen_readers = HashSet::new();
    let mut readers = Vec::with_capacity(core_readers.len());
    for cursor in core_readers {
        let id = cursor.identity.trim();
        if id.is_empty() || !seen_readers.insert(id.to_string()) {
            continue;
        }
        let display_name = resolve_reader_display_name(
            id,
            cursor.display_name.as_deref(),
            social_aliases,
            presence_names,
            history_sender_names,
        );
        readers.push(ReaderRowModel {
            identity: id.to_string(),
            display_name,
            has_avatar: cursor.has_avatar,
            avatar_etag: cursor.avatar_etag.clone(),
            read_at: normalize_optional_string(Some(&cursor.updated_at)),
        });
    }

    let mut seen_unread = HashSet::new();
    let mut unread_participants = Vec::new();
    for raw_pid in channel_member_ids {
        let pid = raw_pid.trim();
        if pid.is_empty() || pid == sender_id {
            continue;
        }
        if Some(sender_id) == local_id && Some(pid) == local_id {
            continue;
        }
        if seen_readers.contains(pid) || !seen_unread.insert(pid.to_string()) {
            continue;
        }
        let display_name = resolve_reader_display_name(
            pid,
            None,
            social_aliases,
            presence_names,
            history_sender_names,
        );
        unread_participants.push(UnreadMemberModel {
            identity: pid.to_string(),
            display_name,
        });
    }

    unread_participants.sort_by(|a, b| {
        a.display_name
            .chars()
            .flat_map(char::to_lowercase)
            .cmp(b.display_name.chars().flat_map(char::to_lowercase))
            .then_with(|| a.display_name.cmp(&b.display_name))
            .then_with(|| a.identity.cmp(&b.identity))
    });

    ReaderInspectorModel {
        readers,
        unread_participants,
        is_direct_message: false,
    }
}

/// Builds a [`ReaderInspectorModel`] for a DM message.
/// Always leaves `unread_participants` empty to preserve DM privacy.
pub fn build_direct_reader_inspector_model(
    peer_reader: Option<ReaderRowModel>,
) -> ReaderInspectorModel {
    ReaderInspectorModel {
        readers: peer_reader.into_iter().collect(),
        unread_participants: Vec::new(),
        is_direct_message: true,
    }
}

// ---------------------------------------------------------------------------
// Session-Scoped, Bounded Avatar Cache (Zero New Dependencies)
// ---------------------------------------------------------------------------

/// Cache key scoped strictly to `(server_key, local_identity, user_id)`.
#[derive(Debug, Clone, PartialEq, Eq, Hash)]
pub struct AvatarCacheKey {
    pub server_key: String,
    pub local_identity: String,
    pub user_id: String,
}

impl AvatarCacheKey {
    pub fn new(server_key: &str, local_identity: &str, user_id: &str) -> Self {
        Self {
            server_key: server_key.trim().to_string(),
            local_identity: local_identity.trim().to_string(),
            user_id: user_id.trim().to_string(),
        }
    }
}

/// Cached avatar payload or negative 404 sentinel.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct CachedAvatarEntry {
    pub etag: Option<String>,
    pub bytes: Option<Vec<u8>>,
    pub mime_type: Option<String>,
    pub not_found: bool,
    access_tick: u64,
}

#[derive(Default)]
struct AvatarCacheInner {
    entries: HashMap<AvatarCacheKey, CachedAvatarEntry>,
    tick: u64,
}

/// Thread-safe, bounded, session-scoped avatar cache.
#[derive(Default)]
pub struct AvatarCache {
    inner: Mutex<AvatarCacheInner>,
}

impl AvatarCache {
    pub fn new() -> Self {
        Self::default()
    }

    pub fn get(&self, key: &AvatarCacheKey) -> Option<CachedAvatarEntry> {
        let mut inner = self.inner.lock().ok()?;
        inner.tick = inner.tick.wrapping_add(1);
        let tick = inner.tick;
        let entry = inner.entries.get_mut(key)?;
        entry.access_tick = tick;
        Some(entry.clone())
    }

    pub fn insert_data(
        &self,
        key: AvatarCacheKey,
        bytes: Vec<u8>,
        mime_type: String,
        etag: Option<String>,
    ) {
        if key.server_key.is_empty()
            || key.user_id.is_empty()
            || bytes.is_empty()
            || bytes.len() > MAX_AVATAR_DOWNLOAD_BYTES
        {
            return;
        }
        let Ok(mut inner) = self.inner.lock() else {
            return;
        };
        inner.tick = inner.tick.wrapping_add(1);
        let tick = inner.tick;
        Self::evict_if_full(&mut inner, &key);
        inner.entries.insert(
            key,
            CachedAvatarEntry {
                etag: normalize_etag(etag.as_deref()),
                bytes: Some(bytes),
                mime_type: Some(mime_type),
                not_found: false,
                access_tick: tick,
            },
        );
    }

    pub fn insert_not_found(&self, key: AvatarCacheKey, etag: Option<String>) {
        if key.server_key.is_empty() || key.user_id.is_empty() {
            return;
        }
        let Ok(mut inner) = self.inner.lock() else {
            return;
        };
        inner.tick = inner.tick.wrapping_add(1);
        let tick = inner.tick;
        Self::evict_if_full(&mut inner, &key);
        inner.entries.insert(
            key,
            CachedAvatarEntry {
                etag: normalize_etag(etag.as_deref()),
                bytes: None,
                mime_type: None,
                not_found: true,
                access_tick: tick,
            },
        );
    }

    pub fn clear_for_disconnect(&self) {
        if let Ok(mut inner) = self.inner.lock() {
            inner.entries.clear();
        }
    }

    pub fn clear_for_server_switch(&self) {
        self.clear_for_disconnect();
    }

    pub fn len(&self) -> usize {
        self.inner.lock().map(|g| g.entries.len()).unwrap_or(0)
    }

    pub fn is_empty(&self) -> bool {
        self.len() == 0
    }

    fn evict_if_full(inner: &mut AvatarCacheInner, incoming_key: &AvatarCacheKey) {
        if inner.entries.contains_key(incoming_key) {
            return;
        }
        while inner.entries.len() >= MAX_AVATAR_CACHE_ENTRIES {
            let lru_key = inner
                .entries
                .iter()
                .min_by_key(|(_, v)| v.access_tick)
                .map(|(k, _)| k.clone());
            if let Some(k) = lru_key {
                inner.entries.remove(&k);
            } else {
                break;
            }
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use mumbo_core::{MessageFormat, MessageScope};

    fn make_chat_msg(id: &str, seq: u64, sender: &str) -> ChatMessage {
        ChatMessage {
            id: id.to_string(),
            seq,
            client_msg_id: format!("c-{id}"),
            scope: MessageScope::Channel,
            channel_id: Some("root".to_string()),
            sender_identity: sender.to_string(),
            sender_display_name: Some(sender.to_string()),
            recipient_identity: None,
            body: "hello".to_string(),
            format: MessageFormat::Plain,
            reply_to_id: None,
            tree_root_id: None,
            attachment_ids: Vec::new(),
            mention_identities: Vec::new(),
            mention_all: false,
            created_at: "2026-12-26T09:00:00Z".to_string(),
            edited_at: None,
            deleted_at: None,
            reactions: Vec::new(),
        }
    }

    fn make_cursor(
        identity: &str,
        msg_id: &str,
        seq: u64,
        updated_at: &str,
        display_name: Option<&str>,
    ) -> ReadCursor {
        ReadCursor {
            identity: identity.to_string(),
            channel_id: "root".to_string(),
            last_read_message_id: msg_id.to_string(),
            last_read_seq: Some(seq),
            unread_count: 0,
            updated_at: updated_at.to_string(),
            display_name: display_name.map(str::to_string),
            has_avatar: None,
            avatar_etag: None,
        }
    }

    #[test]
    fn palette_and_css_colors_meet_wcag_aa_contrast() {
        for hex in READER_AVATAR_PALETTE {
            let ratio = wcag_contrast_ratio_hex("#FFFFFF", hex).expect("valid hex");
            assert!(
                ratio >= 4.5,
                "avatar palette color {hex} failed WCAG AA with #FFFFFF: {ratio:.2}"
            );
        }
        // Light & Dark secondary labels, primary text, and overflow capsules.
        assert!(wcag_contrast_ratio_hex("#57575C", "#F5F5F7").unwrap() >= 4.5);
        assert!(wcag_contrast_ratio_hex("#A8A8AD", "#161618").unwrap() >= 4.5);
        assert!(wcag_contrast_ratio_hex("#1C1C1E", "#D8D8DC").unwrap() >= 4.5);
        assert!(wcag_contrast_ratio_hex("#F5F5F7", "#353538").unwrap() >= 4.5);
        assert!(wcag_contrast_ratio_hex("#1C1C1E", "#F2F2F4").unwrap() >= 4.5);
        assert!(wcag_contrast_ratio_hex("#F5F5F7", "#242426").unwrap() >= 4.5);
        assert!(wcag_contrast_ratio_hex("#57575C", "#F2F2F4").unwrap() >= 4.5);
        assert!(wcag_contrast_ratio_hex("#A8A8AD", "#242426").unwrap() >= 4.5);
    }

    #[test]
    fn initial_fallback_hash_is_deterministic_and_bounded() {
        let idx = initial_fallback_color_index("maya");
        assert!(idx < READER_AVATAR_PALETTE.len());
        assert_eq!(idx, initial_fallback_color_index("maya"));
        assert_eq!(
            initial_fallback_css_class("maya"),
            READER_AVATAR_CSS_CLASSES[idx]
        );
        assert_eq!(initial_character("  maya  ", "fallback"), "M");
        assert_eq!(initial_character("   ", "alex"), "A");
        assert_eq!(initial_character("", ""), "?");
    }

    #[test]
    fn five_step_display_name_fallback_chain_respects_priority() {
        let mut aliases = HashMap::new();
        aliases.insert("u1".to_string(), "Bestie".to_string());
        let mut presence = HashMap::new();
        presence.insert("u1".to_string(), "Presence1".to_string());
        presence.insert("u2".to_string(), "Presence2".to_string());
        presence.insert("u3".to_string(), "Presence3".to_string());
        let mut history = HashMap::new();
        history.insert("u1".to_string(), "Hist1".to_string());
        history.insert("u2".to_string(), "Hist2".to_string());
        history.insert("u3".to_string(), "Hist3".to_string());
        history.insert("u4".to_string(), "Hist4".to_string());

        assert_eq!(
            resolve_reader_display_name("u1", Some("Cursor1"), &aliases, &presence, &history),
            "Bestie"
        );
        assert_eq!(
            resolve_reader_display_name("u2", Some("Cursor2"), &aliases, &presence, &history),
            "Cursor2"
        );
        assert_eq!(
            resolve_reader_display_name("u3", Some("   "), &aliases, &presence, &history),
            "Presence3"
        );
        assert_eq!(
            resolve_reader_display_name("u4", None, &aliases, &presence, &history),
            "Hist4"
        );
        assert_eq!(
            resolve_reader_display_name("u5", None, &aliases, &presence, &history),
            "u5"
        );
    }

    #[test]
    fn merge_reader_profile_metadata_is_non_regressive_and_clears_etag_when_has_avatar_false() {
        let mut name = Some("Maya".to_string());
        let mut has_avatar = Some(true);
        let mut etag = Some("abc123".to_string());

        // Partial SSE frame omitting all optional fields must preserve existing metadata.
        assert!(!merge_reader_profile_metadata(
            &mut name,
            &mut has_avatar,
            &mut etag,
            None,
            None,
            None,
        ));
        assert_eq!(name.as_deref(), Some("Maya"));
        assert_eq!(has_avatar, Some(true));
        assert_eq!(etag.as_deref(), Some("abc123"));

        // Blank display name must not wipe existing name.
        assert!(!merge_reader_profile_metadata(
            &mut name,
            &mut has_avatar,
            &mut etag,
            Some("   "),
            None,
            None,
        ));
        assert_eq!(name.as_deref(), Some("Maya"));

        // Explicit `has_avatar: Some(false)` MUST clear `avatar_etag`!
        assert!(merge_reader_profile_metadata(
            &mut name,
            &mut has_avatar,
            &mut etag,
            Some("Maya Lin"),
            Some(false),
            Some("stale-etag"),
        ));
        assert_eq!(name.as_deref(), Some("Maya Lin"));
        assert_eq!(has_avatar, Some(false));
        assert_eq!(etag, None);

        // Partial frame with `has_avatar: None` and a stale etag must not restore etag when false.
        assert!(!merge_reader_profile_metadata(
            &mut name,
            &mut has_avatar,
            &mut etag,
            None,
            None,
            Some("stale-etag"),
        ));
        assert_eq!(etag, None);

        // Re-uploading avatar sets `has_avatar: Some(true)` and new etag.
        assert!(merge_reader_profile_metadata(
            &mut name,
            &mut has_avatar,
            &mut etag,
            None,
            Some(true),
            Some("new-etag"),
        ));
        assert_eq!(has_avatar, Some(true));
        assert_eq!(etag.as_deref(), Some("new-etag"));
    }

    #[test]
    fn localized_summaries_and_dm_receipts_match_apple_benchmark() {
        let r1 = make_cursor("maya", "m1", 1, "2026-12-26T09:05:00Z", Some("Maya"));
        let r2 = make_cursor("alex", "m1", 1, "2026-12-26T09:04:00Z", Some("Alex"));
        let r3 = make_cursor("sam", "m1", 1, "2026-12-26T09:03:00Z", Some("Sam"));
        let r4 = make_cursor("lin", "m1", 1, "2026-12-26T09:02:00Z", Some("Lin"));

        assert_eq!(
            format_reader_summary_localized(&[], 2, ReaderLocale::En),
            None
        );
        assert_eq!(
            format_reader_summary_localized(&[&r1], 2, ReaderLocale::En).as_deref(),
            Some("Read by Maya")
        );
        assert_eq!(
            format_reader_summary_localized(&[&r1, &r2], 2, ReaderLocale::En).as_deref(),
            Some("Read by Maya and Alex")
        );
        assert_eq!(
            format_reader_summary_localized(&[&r1, &r2, &r3, &r4], 2, ReaderLocale::En).as_deref(),
            Some("Read by Maya, Alex +2")
        );

        assert_eq!(
            format_reader_summary_localized(&[&r1], 2, ReaderLocale::ZhHans).as_deref(),
            Some("Maya 已读")
        );
        assert_eq!(
            format_reader_summary_localized(&[&r1, &r2], 2, ReaderLocale::ZhHans).as_deref(),
            Some("Maya、Alex 已读")
        );
        assert_eq!(
            format_reader_summary_localized(&[&r1, &r2, &r3, &r4], 2, ReaderLocale::ZhHans)
                .as_deref(),
            Some("Maya、Alex 等 4 人已读")
        );

        assert_eq!(
            format_dm_receipt_label(Some("17:42"), ReaderLocale::En),
            "Read · 17:42"
        );
        assert_eq!(format_dm_receipt_label(None, ReaderLocale::En), "Read");
        assert_eq!(
            format_dm_receipt_label(Some("17:42"), ReaderLocale::ZhHans),
            "已读 · 17:42"
        );
        assert_eq!(format_dm_receipt_label(None, ReaderLocale::ZhHans), "已读");
        assert_eq!(
            format_read_timestamp_utc_hhmm(Some("2026-12-26T17:42:10Z")).as_deref(),
            Some("17:42")
        );
        assert_eq!(
            format_read_timestamp_utc_hhmm(Some("not-a-timestamp")),
            None
        );
        assert_eq!(format_read_timestamp_utc_hhmm(None), None);
        assert_eq!(
            ReaderLocale::from_lang_tag("zh_CN.UTF-8"),
            ReaderLocale::ZhHans
        );
        assert_eq!(ReaderLocale::from_lang_tag("zh-Hans"), ReaderLocale::ZhHans);
        assert_eq!(ReaderLocale::from_lang_tag("en_US.UTF-8"), ReaderLocale::En);
    }

    #[test]
    fn channel_and_direct_inspector_models_enforce_sort_and_dm_privacy() {
        let msg = make_chat_msg("m2", 2, "alice");
        let cursors = vec![
            make_cursor("bob", "m2", 2, "2026-12-26T09:05:00Z", Some("Bob")),
            make_cursor("carol", "m2", 2, "2026-12-26T09:05:00Z", Some("Carol")),
            make_cursor("zoe", "m3", 3, "2026-12-26T09:06:00Z", Some("Zoe")),
            make_cursor("alice", "m2", 2, "2026-12-26T09:09:00Z", Some("Alice")),
        ];
        let members = vec![
            "alice".to_string(),
            "bob".to_string(),
            "omar".to_string(),
            "kai".to_string(),
        ];
        let model = build_channel_reader_inspector_model(
            &msg,
            &cursors,
            &members,
            Some("alice"),
            &HashMap::new(),
            &HashMap::new(),
            &HashMap::new(),
        );
        let reader_ids: Vec<&str> = model.readers.iter().map(|r| r.identity.as_str()).collect();
        assert_eq!(reader_ids, vec!["zoe", "bob", "carol"]);
        let unread_ids: Vec<&str> = model
            .unread_participants
            .iter()
            .map(|u| u.identity.as_str())
            .collect();
        assert_eq!(unread_ids, vec!["kai", "omar"]);
        assert!(!model.is_direct_message);

        let dm_model = build_direct_reader_inspector_model(Some(ReaderRowModel {
            identity: "maya".to_string(),
            display_name: "Maya".to_string(),
            has_avatar: Some(false),
            avatar_etag: None,
            read_at: Some("2026-12-26T17:42:00Z".to_string()),
        }));
        assert!(dm_model.is_direct_message);
        assert_eq!(dm_model.readers.len(), 1);
        assert!(dm_model.unread_participants.is_empty());
    }

    #[test]
    fn avatar_cache_scopes_by_server_identity_and_clears_on_disconnect() {
        let cache = AvatarCache::new();
        let k1 = AvatarCacheKey::new("http://s1", "alice", "maya");
        let k2 = AvatarCacheKey::new("http://s2", "alice", "maya");
        cache.insert_data(
            k1.clone(),
            vec![1, 2, 3],
            "image/png".to_string(),
            Some("\"etag-1\"".to_string()),
        );
        assert_eq!(cache.get(&k1).unwrap().etag.as_deref(), Some("etag-1"));
        assert!(etags_match(
            cache.get(&k1).unwrap().etag.as_deref(),
            Some("\"etag-1\"")
        ));
        assert!(etags_match(
            cache.get(&k1).unwrap().etag.as_deref(),
            Some("W/\"etag-1\"")
        ));
        assert!(etags_match(
            cache.get(&k1).unwrap().etag.as_deref(),
            Some("etag-1")
        ));
        assert!(!etags_match(
            cache.get(&k1).unwrap().etag.as_deref(),
            Some("etag-2")
        ));
        assert!(cache.get(&k2).is_none());

        cache.insert_not_found(k2.clone(), None);
        assert!(cache.get(&k2).unwrap().not_found);

        // Oversized avatar is rejected.
        let k3 = AvatarCacheKey::new("http://s1", "alice", "huge");
        cache.insert_data(
            k3.clone(),
            vec![0u8; MAX_AVATAR_DOWNLOAD_BYTES + 1],
            "image/png".to_string(),
            None,
        );
        assert!(cache.get(&k3).is_none());

        cache.clear_for_disconnect();
        assert!(cache.is_empty());
    }

    #[test]
    fn normalize_etag_handles_quoted_weak_and_unquoted_forms() {
        assert_eq!(normalize_etag(Some("abc123")).as_deref(), Some("abc123"));
        assert_eq!(
            normalize_etag(Some("\"abc123\"")).as_deref(),
            Some("abc123")
        );
        assert_eq!(
            normalize_etag(Some("W/\"abc123\"")).as_deref(),
            Some("abc123")
        );
        assert_eq!(
            normalize_etag(Some("w/ \"abc123\" ")).as_deref(),
            Some("abc123")
        );
        assert_eq!(normalize_etag(Some("\"\"")), None);
        assert_eq!(normalize_etag(Some("   ")), None);
        assert_eq!(normalize_etag(None), None);
        assert!(!etags_match(None, None));
        assert!(!etags_match(Some("abc"), None));
    }

    #[test]
    fn slice_avatar_stack_bounds_to_five_plus_overflow() {
        let readers = [1, 2, 3, 4, 5, 6, 7];
        let (vis, ov) = slice_avatar_stack(&readers, MAX_VISIBLE_MINI_AVATARS);
        assert_eq!(vis, &[1, 2, 3, 4, 5]);
        assert_eq!(ov, 2);

        let few = [1, 2, 3];
        let (vis2, ov2) = slice_avatar_stack(&few, MAX_VISIBLE_MINI_AVATARS);
        assert_eq!(vis2, &[1, 2, 3]);
        assert_eq!(ov2, 0);
    }
}
