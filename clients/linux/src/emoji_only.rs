//! Pure, zero-dependency Unicode emoji grapheme cluster classifier for bubbleless
//! chat message rendering (Apple `#834` / `docs/ui-reference/imessage-chat-v2/README.md` parity).
//!
//! - Exactly 1 valid emoji grapheme cluster -> [`EmojiOnlyKind::SingleLarge`] (`56px`).
//! - 2 to 3 valid emoji grapheme clusters -> [`EmojiOnlyKind::MultiMedium`] (`40px`).
//! - Empty, whitespace-only, `>= 4` emoji, mixed text/punctuation, text-presentation
//!   selectors (`U+FE0E`), bare ASCII digits/symbols (`0`–`9`, `#`, `*`), lone regional
//!   indicators, or ineligible message states -> [`EmojiOnlyKind::Standard`].
//!
//! Uses only Rust `std` (zero new Cargo dependencies) so offline headless tests run
//! cleanly with `cargo test --no-default-features`.

/// Font size (px) for a single bubbleless emoji message.
pub const SINGLE_LARGE_PX: i32 = 56;
/// Font size (px) for a 2–3 emoji bubbleless message.
pub const MULTI_MEDIUM_PX: i32 = 40;
/// Vertical padding/spacing (px) above and below bubbleless emoji messages.
pub const VERTICAL_SPACING_PX: i32 = 2;

const VS15: char = '\u{FE0E}';
const VS16: char = '\u{FE0F}';
const ZWJ: char = '\u{200D}';
const COMBINING_ENCLOSING_KEYCAP: char = '\u{20E3}';
const TAG_FLAG_START: char = '\u{1F3F4}';
const TAG_FLAG_END: char = '\u{E007F}';

/// Visual presentation mode for chat messages based on standalone emoji cluster count.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum EmojiOnlyKind {
    /// Standard chat bubble presentation (0, >= 4 emoji, mixed content, or ineligible state).
    Standard,
    /// Exactly 1 valid emoji grapheme cluster rendered bubbleless at 56 px.
    SingleLarge,
    /// 2 to 3 valid emoji grapheme clusters rendered bubbleless at 40 px.
    MultiMedium,
}

impl EmojiOnlyKind {
    /// Returns the GTK CSS class for bubbleless emoji rendering, or `None` for [`Self::Standard`].
    pub fn css_class(self) -> Option<&'static str> {
        match self {
            Self::Standard => None,
            Self::SingleLarge => Some("mumbo-emoji-only-large"),
            Self::MultiMedium => Some("mumbo-emoji-only-medium"),
        }
    }

    /// Returns the font size in logical pixels for bubbleless emoji rendering, or `None` for [`Self::Standard`].
    pub fn font_size_px(self) -> Option<i32> {
        match self {
            Self::Standard => None,
            Self::SingleLarge => Some(SINGLE_LARGE_PX),
            Self::MultiMedium => Some(MULTI_MEDIUM_PX),
        }
    }
}

/// Classifies a chat message body into [`EmojiOnlyKind`] after applying eligibility gates.
///
/// Immediately returns [`EmojiOnlyKind::Standard`] when `is_deleted || has_attachments || is_failed`.
pub fn classify_emoji_only(
    body: &str,
    is_deleted: bool,
    has_attachments: bool,
    is_failed: bool,
) -> EmojiOnlyKind {
    if is_deleted || has_attachments || is_failed {
        return EmojiOnlyKind::Standard;
    }

    // VS15 forces text presentation and disqualifies the message immediately.
    if body.contains(VS15) {
        return EmojiOnlyKind::Standard;
    }

    let chars: Vec<char> = body.chars().collect();
    let mut idx = 0usize;
    let mut cluster_count = 0usize;

    while idx < chars.len() {
        if chars[idx].is_whitespace() {
            idx += 1;
            continue;
        }
        let Some(next_idx) = parse_emoji_cluster(&chars, idx) else {
            return EmojiOnlyKind::Standard;
        };
        cluster_count += 1;
        if cluster_count >= 4 {
            return EmojiOnlyKind::Standard;
        }
        idx = next_idx;
    }

    match cluster_count {
        1 => EmojiOnlyKind::SingleLarge,
        2..=3 => EmojiOnlyKind::MultiMedium,
        _ => EmojiOnlyKind::Standard,
    }
}

/// Strips outer and inter-emoji Unicode whitespace for display-only layout.
///
/// Never mutates raw `ChannelMessage.body` so Copy/selection always preserves exact raw text.
pub fn normalize_emoji_display(body: &str) -> String {
    body.chars().filter(|c| !c.is_whitespace()).collect()
}

#[inline]
fn is_keycap_base(c: char) -> bool {
    matches!(c, '0'..='9' | '#' | '*')
}

#[inline]
fn is_regional_indicator(c: char) -> bool {
    matches!(c as u32, 0x1F1E6..=0x1F1FF)
}

#[inline]
fn is_skin_tone_modifier(c: char) -> bool {
    matches!(c as u32, 0x1F3FB..=0x1F3FF)
}

#[inline]
fn is_tag_middle(c: char) -> bool {
    matches!(c as u32, 0xE0020..=0xE007E)
}

#[inline]
fn in_sorted_ranges(cp: u32, ranges: &[(u32, u32)]) -> bool {
    ranges
        .binary_search_by(|&(start, end)| {
            if cp < start {
                std::cmp::Ordering::Greater
            } else if cp > end {
                std::cmp::Ordering::Less
            } else {
                std::cmp::Ordering::Equal
            }
        })
        .is_ok()
}

fn parse_emoji_cluster(chars: &[char], start: usize) -> Option<usize> {
    let ch = *chars.get(start)?;

    // 1. Keycap sequence: [0-9#*] + optional U+FE0F + mandatory U+20E3.
    if is_keycap_base(ch) {
        if chars.get(start + 1) == Some(&COMBINING_ENCLOSING_KEYCAP) {
            return Some(start + 2);
        }
        if chars.get(start + 1) == Some(&VS16)
            && chars.get(start + 2) == Some(&COMBINING_ENCLOSING_KEYCAP)
        {
            return Some(start + 3);
        }
        return None;
    }

    // 2. Regional indicator pair: exactly 2 scalars in U+1F1E6..=U+1F1FF.
    if is_regional_indicator(ch) {
        if let Some(&next) = chars.get(start + 1) {
            if is_regional_indicator(next) {
                return Some(start + 2);
            }
        }
        return None;
    }

    // 3. Subdivision tag flag: U+1F3F4 + one or more U+E0020..=U+E007E + U+E007F.
    if ch == TAG_FLAG_START && chars.get(start + 1).is_some_and(|&c| is_tag_middle(c)) {
        let mut idx = start + 1;
        while let Some(&c) = chars.get(idx) {
            if is_tag_middle(c) {
                idx += 1;
            } else {
                break;
            }
        }
        if chars.get(idx) == Some(&TAG_FLAG_END) {
            return Some(idx + 1);
        }
        return None;
    }

    // 4. General emoji base + optional VS16 + optional skin-tone modifier + ZWJ chains.
    let mut idx = parse_emoji_atom(chars, start)?;
    while chars.get(idx) == Some(&ZWJ) {
        idx = parse_emoji_atom(chars, idx + 1)?;
    }
    Some(idx)
}

fn parse_emoji_atom(chars: &[char], start: usize) -> Option<usize> {
    let base = *chars.get(start)?;
    let cp = base as u32;
    let is_default_emoji = in_sorted_ranges(cp, EMOJI_PRESENTATION_RANGES);
    let is_text_emoji = !is_default_emoji && in_sorted_ranges(cp, TEXT_DEFAULT_EMOJI_RANGES);
    if !is_default_emoji && !is_text_emoji {
        return None;
    }

    let mut idx = start + 1;
    let mut has_vs16 = false;
    let mut has_modifier = false;

    if chars.get(idx) == Some(&VS16) {
        has_vs16 = true;
        idx += 1;
    }
    if chars.get(idx).is_some_and(|&c| is_skin_tone_modifier(c)) {
        has_modifier = true;
        idx += 1;
    }

    if is_default_emoji
        || has_vs16
        || (has_modifier && in_sorted_ranges(cp, EMOJI_MODIFIER_BASE_RANGES))
    {
        Some(idx)
    } else {
        None
    }
}

/// Sorted inclusive ranges of Unicode scalars with `Emoji_Presentation = Yes`,
/// excluding `Emoji_Modifier` (`U+1F3FB..=U+1F3FF`) and Regional Indicators
/// (`U+1F1E6..=U+1F1FF`, validated strictly as pairs).
const EMOJI_PRESENTATION_RANGES: &[(u32, u32)] = &[
    (0x231A, 0x231B),
    (0x23E9, 0x23EC),
    (0x23F0, 0x23F0),
    (0x23F3, 0x23F3),
    (0x25FD, 0x25FE),
    (0x2614, 0x2615),
    (0x2648, 0x2653),
    (0x267F, 0x267F),
    (0x2693, 0x2693),
    (0x26A1, 0x26A1),
    (0x26AA, 0x26AB),
    (0x26BD, 0x26BE),
    (0x26C4, 0x26C5),
    (0x26CE, 0x26CE),
    (0x26D4, 0x26D4),
    (0x26EA, 0x26EA),
    (0x26F2, 0x26F3),
    (0x26F5, 0x26F5),
    (0x26FA, 0x26FA),
    (0x26FD, 0x26FD),
    (0x2705, 0x2705),
    (0x270A, 0x270B),
    (0x2728, 0x2728),
    (0x274C, 0x274C),
    (0x274E, 0x274E),
    (0x2753, 0x2755),
    (0x2757, 0x2757),
    (0x2795, 0x2797),
    (0x27B0, 0x27B0),
    (0x27BF, 0x27BF),
    (0x2B1B, 0x2B1C),
    (0x2B50, 0x2B50),
    (0x2B55, 0x2B55),
    (0x1F004, 0x1F004),
    (0x1F0CF, 0x1F0CF),
    (0x1F18E, 0x1F18E),
    (0x1F191, 0x1F19A),
    (0x1F201, 0x1F201),
    (0x1F21A, 0x1F21A),
    (0x1F22F, 0x1F22F),
    (0x1F232, 0x1F236),
    (0x1F238, 0x1F23A),
    (0x1F250, 0x1F251),
    (0x1F300, 0x1F320),
    (0x1F32D, 0x1F335),
    (0x1F337, 0x1F37C),
    (0x1F37E, 0x1F393),
    (0x1F3A0, 0x1F3CA),
    (0x1F3CF, 0x1F3D3),
    (0x1F3E0, 0x1F3F0),
    (0x1F3F4, 0x1F3F4),
    (0x1F3F8, 0x1F3FA),
    (0x1F400, 0x1F43E),
    (0x1F440, 0x1F440),
    (0x1F442, 0x1F4FC),
    (0x1F4FF, 0x1F53D),
    (0x1F54B, 0x1F54E),
    (0x1F550, 0x1F567),
    (0x1F57A, 0x1F57A),
    (0x1F595, 0x1F596),
    (0x1F5A4, 0x1F5A4),
    (0x1F5FB, 0x1F64F),
    (0x1F680, 0x1F6C5),
    (0x1F6CC, 0x1F6CC),
    (0x1F6D0, 0x1F6D2),
    (0x1F6D5, 0x1F6D8),
    (0x1F6DC, 0x1F6DF),
    (0x1F6EB, 0x1F6EC),
    (0x1F6F4, 0x1F6FC),
    (0x1F7E0, 0x1F7EB),
    (0x1F7F0, 0x1F7F0),
    (0x1F90C, 0x1F93A),
    (0x1F93C, 0x1F945),
    (0x1F947, 0x1F9FF),
    (0x1FA70, 0x1FA7C),
    (0x1FA80, 0x1FA8A),
    (0x1FA8E, 0x1FAC6),
    (0x1FAC8, 0x1FAC8),
    (0x1FACD, 0x1FADC),
    (0x1FADF, 0x1FAEA),
    (0x1FAEF, 0x1FAF8),
];

/// Sorted inclusive ranges of Unicode scalars with `Emoji = Yes` and `Emoji_Presentation = No`,
/// excluding keycap ASCII bases (`0`–`9`, `#`, `*`), Regional Indicators, `Emoji_Modifier`,
/// `ZWJ`, `VS16`, and `U+20E3`. These require VS16 (`U+FE0F`) or a valid skin-tone modifier
/// (for `Emoji_Modifier_Base`) to qualify as emoji presentation.
const TEXT_DEFAULT_EMOJI_RANGES: &[(u32, u32)] = &[
    (0x00A9, 0x00A9),
    (0x00AE, 0x00AE),
    (0x203C, 0x203C),
    (0x2049, 0x2049),
    (0x2122, 0x2122),
    (0x2139, 0x2139),
    (0x2194, 0x2199),
    (0x21A9, 0x21AA),
    (0x2328, 0x2328),
    (0x23CF, 0x23CF),
    (0x23ED, 0x23EF),
    (0x23F1, 0x23F2),
    (0x23F8, 0x23FA),
    (0x24C2, 0x24C2),
    (0x25AA, 0x25AB),
    (0x25B6, 0x25B6),
    (0x25C0, 0x25C0),
    (0x25FB, 0x25FC),
    (0x2600, 0x2604),
    (0x260E, 0x260E),
    (0x2611, 0x2611),
    (0x2618, 0x2618),
    (0x261D, 0x261D),
    (0x2620, 0x2620),
    (0x2622, 0x2623),
    (0x2626, 0x2626),
    (0x262A, 0x262A),
    (0x262E, 0x262F),
    (0x2638, 0x263A),
    (0x2640, 0x2640),
    (0x2642, 0x2642),
    (0x265F, 0x2660),
    (0x2663, 0x2663),
    (0x2665, 0x2666),
    (0x2668, 0x2668),
    (0x267B, 0x267B),
    (0x267E, 0x267E),
    (0x2692, 0x2692),
    (0x2694, 0x2697),
    (0x2699, 0x2699),
    (0x269B, 0x269C),
    (0x26A0, 0x26A0),
    (0x26A7, 0x26A7),
    (0x26B0, 0x26B1),
    (0x26C8, 0x26C8),
    (0x26CF, 0x26CF),
    (0x26D1, 0x26D1),
    (0x26D3, 0x26D3),
    (0x26E9, 0x26E9),
    (0x26F0, 0x26F1),
    (0x26F4, 0x26F4),
    (0x26F7, 0x26F9),
    (0x2702, 0x2702),
    (0x2708, 0x2709),
    (0x270C, 0x270D),
    (0x270F, 0x270F),
    (0x2712, 0x2712),
    (0x2714, 0x2714),
    (0x2716, 0x2716),
    (0x271D, 0x271D),
    (0x2721, 0x2721),
    (0x2733, 0x2734),
    (0x2744, 0x2744),
    (0x2747, 0x2747),
    (0x2763, 0x2764),
    (0x27A1, 0x27A1),
    (0x2934, 0x2935),
    (0x2B05, 0x2B07),
    (0x3030, 0x3030),
    (0x303D, 0x303D),
    (0x3297, 0x3297),
    (0x3299, 0x3299),
    (0x1F170, 0x1F171),
    (0x1F17E, 0x1F17F),
    (0x1F202, 0x1F202),
    (0x1F237, 0x1F237),
    (0x1F321, 0x1F321),
    (0x1F324, 0x1F32C),
    (0x1F336, 0x1F336),
    (0x1F37D, 0x1F37D),
    (0x1F396, 0x1F397),
    (0x1F399, 0x1F39B),
    (0x1F39E, 0x1F39F),
    (0x1F3CB, 0x1F3CE),
    (0x1F3D4, 0x1F3DF),
    (0x1F3F3, 0x1F3F3),
    (0x1F3F5, 0x1F3F5),
    (0x1F3F7, 0x1F3F7),
    (0x1F43F, 0x1F43F),
    (0x1F441, 0x1F441),
    (0x1F4FD, 0x1F4FD),
    (0x1F549, 0x1F54A),
    (0x1F56F, 0x1F570),
    (0x1F573, 0x1F579),
    (0x1F587, 0x1F587),
    (0x1F58A, 0x1F58D),
    (0x1F590, 0x1F590),
    (0x1F5A5, 0x1F5A5),
    (0x1F5A8, 0x1F5A8),
    (0x1F5B1, 0x1F5B2),
    (0x1F5BC, 0x1F5BC),
    (0x1F5C2, 0x1F5C4),
    (0x1F5D1, 0x1F5D3),
    (0x1F5DC, 0x1F5DE),
    (0x1F5E1, 0x1F5E1),
    (0x1F5E3, 0x1F5E3),
    (0x1F5E8, 0x1F5E8),
    (0x1F5EF, 0x1F5EF),
    (0x1F5F3, 0x1F5F3),
    (0x1F5FA, 0x1F5FA),
    (0x1F6CB, 0x1F6CB),
    (0x1F6CD, 0x1F6CF),
    (0x1F6E0, 0x1F6E5),
    (0x1F6E9, 0x1F6E9),
    (0x1F6F0, 0x1F6F0),
    (0x1F6F3, 0x1F6F3),
];

/// Sorted inclusive ranges of Unicode scalars with `Emoji_Modifier_Base = Yes`.
const EMOJI_MODIFIER_BASE_RANGES: &[(u32, u32)] = &[
    (0x261D, 0x261D),
    (0x26F9, 0x26F9),
    (0x270A, 0x270D),
    (0x1F385, 0x1F385),
    (0x1F3C2, 0x1F3C4),
    (0x1F3C7, 0x1F3C7),
    (0x1F3CA, 0x1F3CC),
    (0x1F442, 0x1F443),
    (0x1F446, 0x1F450),
    (0x1F466, 0x1F478),
    (0x1F47C, 0x1F47C),
    (0x1F481, 0x1F483),
    (0x1F485, 0x1F487),
    (0x1F48F, 0x1F48F),
    (0x1F491, 0x1F491),
    (0x1F4AA, 0x1F4AA),
    (0x1F574, 0x1F575),
    (0x1F57A, 0x1F57A),
    (0x1F590, 0x1F590),
    (0x1F595, 0x1F596),
    (0x1F645, 0x1F647),
    (0x1F64B, 0x1F64F),
    (0x1F6A3, 0x1F6A3),
    (0x1F6B4, 0x1F6B6),
    (0x1F6C0, 0x1F6C0),
    (0x1F6CC, 0x1F6CC),
    (0x1F90C, 0x1F90C),
    (0x1F90F, 0x1F90F),
    (0x1F918, 0x1F91F),
    (0x1F926, 0x1F926),
    (0x1F930, 0x1F939),
    (0x1F93C, 0x1F93E),
    (0x1F977, 0x1F977),
    (0x1F9B5, 0x1F9B6),
    (0x1F9B8, 0x1F9B9),
    (0x1F9BB, 0x1F9BB),
    (0x1F9CD, 0x1F9CF),
    (0x1F9D1, 0x1F9DD),
    (0x1FAC3, 0x1FAC5),
    (0x1FAF0, 0x1FAF8),
];

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn constants_and_kind_helpers_match_apple_benchmark() {
        assert_eq!(SINGLE_LARGE_PX, 56);
        assert_eq!(MULTI_MEDIUM_PX, 40);
        assert_eq!(VERTICAL_SPACING_PX, 2);

        assert_eq!(EmojiOnlyKind::Standard.css_class(), None);
        assert_eq!(EmojiOnlyKind::Standard.font_size_px(), None);
        assert_eq!(
            EmojiOnlyKind::SingleLarge.css_class(),
            Some("mumbo-emoji-only-large")
        );
        assert_eq!(EmojiOnlyKind::SingleLarge.font_size_px(), Some(56));
        assert_eq!(
            EmojiOnlyKind::MultiMedium.css_class(),
            Some("mumbo-emoji-only-medium")
        );
        assert_eq!(EmojiOnlyKind::MultiMedium.font_size_px(), Some(40));
    }

    #[test]
    fn canonical_33_unicode_vectors() {
        let vectors: [(&str, EmojiOnlyKind, &str); 33] = [
            // SingleLarge (17)
            ("😀", EmojiOnlyKind::SingleLarge, "Single basic emoji"),
            ("🔥", EmojiOnlyKind::SingleLarge, "Single basic emoji"),
            (
                "❤️",
                EmojiOnlyKind::SingleLarge,
                "Text-default U+2764 + VS16",
            ),
            (
                "☀️",
                EmojiOnlyKind::SingleLarge,
                "Text-default U+2600 + VS16",
            ),
            (
                "✈️",
                EmojiOnlyKind::SingleLarge,
                "Text-default U+2708 + VS16",
            ),
            (
                "👍🏽",
                EmojiOnlyKind::SingleLarge,
                "Base + skin tone modifier",
            ),
            ("👋🏻", EmojiOnlyKind::SingleLarge, "Base + light skin tone"),
            ("👨‍👩‍👧‍👦", EmojiOnlyKind::SingleLarge, "Family ZWJ sequence"),
            ("👩‍💻", EmojiOnlyKind::SingleLarge, "Profession ZWJ sequence"),
            ("🏳️‍🌈", EmojiOnlyKind::SingleLarge, "Rainbow flag ZWJ + VS16"),
            ("🐻‍❄️", EmojiOnlyKind::SingleLarge, "Polar bear ZWJ + VS16"),
            ("🇺🇸", EmojiOnlyKind::SingleLarge, "RI pair US flag"),
            ("🇨🇳", EmojiOnlyKind::SingleLarge, "RI pair CN flag"),
            ("🇯🇵", EmojiOnlyKind::SingleLarge, "RI pair JP flag"),
            ("1️⃣", EmojiOnlyKind::SingleLarge, "Keycap 1 + VS16 + U+20E3"),
            ("#️⃣", EmojiOnlyKind::SingleLarge, "Keycap # + VS16 + U+20E3"),
            (
                "🏴󠁧󠁢󠁥󠁮󠁧󠁿",
                EmojiOnlyKind::SingleLarge,
                "Subdivision tag flag (England)",
            ),
            // MultiMedium (2)
            (
                " 😀  🔥 ",
                EmojiOnlyKind::MultiMedium,
                "2 emoji with outer/inter-emoji whitespace",
            ),
            ("😀🔥🎉", EmojiOnlyKind::MultiMedium, "3 emoji"),
            // Standard (14, including "")
            ("😀🔥🎉🚀", EmojiOnlyKind::Standard, "4 emoji falls back"),
            ("1", EmojiOnlyKind::Standard, "Bare ASCII digit"),
            ("42", EmojiOnlyKind::Standard, "Bare ASCII digits"),
            ("123", EmojiOnlyKind::Standard, "Bare ASCII digits"),
            ("#", EmojiOnlyKind::Standard, "Bare ASCII hash"),
            ("*", EmojiOnlyKind::Standard, "Bare ASCII asterisk"),
            (
                "❤︎",
                EmojiOnlyKind::Standard,
                "VS15 forces text presentation",
            ),
            ("🇺", EmojiOnlyKind::Standard, "Lone regional indicator"),
            ("😀!", EmojiOnlyKind::Standard, "Emoji + punctuation"),
            ("@maya 😀", EmojiOnlyKind::Standard, "Emoji + mention text"),
            (":smile:", EmojiOnlyKind::Standard, "ASCII shortcode"),
            ("   ", EmojiOnlyKind::Standard, "Whitespace only"),
            ("", EmojiOnlyKind::Standard, "Empty string"),
            ("https://example.com", EmojiOnlyKind::Standard, "URL text"),
        ];

        assert_eq!(vectors.len(), 33);
        for (input, expected, rationale) in vectors {
            let actual = classify_emoji_only(input, false, false, false);
            assert_eq!(
                actual, expected,
                "Failed for {input:?} ({rationale}): expected {expected:?}, got {actual:?}"
            );
        }
    }

    #[test]
    fn additional_unicode_edge_cases() {
        assert_eq!(
            classify_emoji_only("1\u{20E3}", false, false, false),
            EmojiOnlyKind::SingleLarge
        );
        assert_eq!(
            classify_emoji_only("*\u{FE0F}\u{20E3}", false, false, false),
            EmojiOnlyKind::SingleLarge
        );
        assert_eq!(
            classify_emoji_only("1\u{FE0F}", false, false, false),
            EmojiOnlyKind::Standard
        );
        assert_eq!(
            classify_emoji_only("1\u{FE0E}\u{20E3}", false, false, false),
            EmojiOnlyKind::Standard
        );
        assert_eq!(
            classify_emoji_only("🇺🇸🇨🇳", false, false, false),
            EmojiOnlyKind::MultiMedium
        );
        assert_eq!(
            classify_emoji_only("🇺🇸🇺", false, false, false),
            EmojiOnlyKind::Standard
        );
        assert_eq!(
            classify_emoji_only("\u{FE0F}", false, false, false),
            EmojiOnlyKind::Standard
        );
        assert_eq!(
            classify_emoji_only("\u{200D}", false, false, false),
            EmojiOnlyKind::Standard
        );
        assert_eq!(
            classify_emoji_only("❤", false, false, false),
            EmojiOnlyKind::Standard
        );
        assert_eq!(
            classify_emoji_only("☝🏽", false, false, false),
            EmojiOnlyKind::SingleLarge
        );
        assert_eq!(
            classify_emoji_only("🏴", false, false, false),
            EmojiOnlyKind::SingleLarge
        );
        assert_eq!(
            classify_emoji_only("🏴‍☠️", false, false, false),
            EmojiOnlyKind::SingleLarge
        );
        assert_eq!(
            classify_emoji_only("👨‍ 👩", false, false, false),
            EmojiOnlyKind::Standard
        );
        assert_eq!(
            classify_emoji_only("😀\u{200D}", false, false, false),
            EmojiOnlyKind::Standard
        );
    }

    #[test]
    fn eligibility_gates_reject_deleted_attachments_and_failed() {
        assert_eq!(
            classify_emoji_only("🔥", true, false, false),
            EmojiOnlyKind::Standard
        );
        assert_eq!(
            classify_emoji_only("🔥", false, true, false),
            EmojiOnlyKind::Standard
        );
        assert_eq!(
            classify_emoji_only("🔥", false, false, true),
            EmojiOnlyKind::Standard
        );
        assert_eq!(
            classify_emoji_only("😀🔥", true, false, false),
            EmojiOnlyKind::Standard
        );
        assert_eq!(
            classify_emoji_only("😀🔥", false, true, false),
            EmojiOnlyKind::Standard
        );
        assert_eq!(
            classify_emoji_only("😀🔥", false, false, true),
            EmojiOnlyKind::Standard
        );
    }

    #[test]
    fn normalize_emoji_display_preserves_raw_body() {
        let raw_body = " 😀  🔥 ".to_string();
        assert_eq!(
            classify_emoji_only(&raw_body, false, false, false),
            EmojiOnlyKind::MultiMedium
        );
        assert_eq!(normalize_emoji_display(&raw_body), "😀🔥");
        assert_eq!(raw_body, " 😀  🔥 ");

        let unicode_ws = "\n\t👍🏽\u{00A0}\u{3000}🎉\n";
        assert_eq!(
            classify_emoji_only(unicode_ws, false, false, false),
            EmojiOnlyKind::MultiMedium
        );
        assert_eq!(normalize_emoji_display(unicode_ws), "👍🏽🎉");
    }

    #[test]
    fn dynamic_edit_transitions() {
        assert_eq!(
            classify_emoji_only("hello", false, false, false),
            EmojiOnlyKind::Standard
        );
        assert_eq!(
            classify_emoji_only("🔥", false, false, false),
            EmojiOnlyKind::SingleLarge
        );
        assert_eq!(
            classify_emoji_only("🔥 🎉", false, false, false),
            EmojiOnlyKind::MultiMedium
        );
        assert_eq!(
            classify_emoji_only("🔥 🔥 🔥 🔥", false, false, false),
            EmojiOnlyKind::Standard
        );
    }
}
