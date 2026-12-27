package message

import (
	"fmt"
	"unicode/utf8"
)

// MaxReactionEmojiBytes caps the UTF-8 byte length of a single reaction emoji sequence.
// Standard multi-person ZWJ sequences with skin tones and subdivision flag tag sequences
// are well under 64 bytes (e.g. England flag is 28 bytes, couple with skin tones ~43 bytes).
const MaxReactionEmojiBytes = 64

// ValidateReactionEmoji validates that raw contains exactly one valid Unicode emoji
// grapheme sequence (including skin tone modifiers, variation selector FE0F, keycap
// sequences, regional indicator flag pairs, subdivision tag sequences, and ZWJ sequences).
// Plain text, ASCII digits/letters without keycap combining mark, multiple emoji,
// whitespace, control characters, invalid UTF-8, and oversized inputs are rejected
// with ErrInvalidInput.
func ValidateReactionEmoji(raw string) (string, error) {
	if raw == "" {
		return "", fmt.Errorf("%w: emoji must not be empty", ErrInvalidInput)
	}
	if !utf8.ValidString(raw) {
		return "", fmt.Errorf("%w: emoji must be valid UTF-8", ErrInvalidInput)
	}
	if len(raw) > MaxReactionEmojiBytes {
		return "", fmt.Errorf("%w: emoji exceeds maximum length of %d bytes", ErrInvalidInput, MaxReactionEmojiBytes)
	}

	runes := []rune(raw)
	if !isSingleEmojiSequence(runes) {
		return "", fmt.Errorf("%w: emoji must be a single Unicode emoji sequence", ErrInvalidInput)
	}
	return raw, nil
}

func isSingleEmojiSequence(runes []rune) bool {
	n := len(runes)
	if n == 0 {
		return false
	}

	// 1. Keycap sequence: [0-9#*] [FE0F] 20E3
	if isKeycapBase(runes[0]) {
		if n == 2 && runes[1] == 0x20E3 {
			return true
		}
		if n == 3 && runes[1] == 0xFE0F && runes[2] == 0x20E3 {
			return true
		}
		return false
	}

	// 2. Regional indicator flag pair: exactly two runes in U+1F1E6..U+1F1FF
	if isRegionalIndicator(runes[0]) {
		return n == 2 && isRegionalIndicator(runes[1])
	}

	// 3. Tag sequence (subdivision flags): U+1F3F4 (TAG){1..30} U+E007F
	if runes[0] == 0x1F3F4 && n >= 3 && isTagChar(runes[1]) {
		if runes[n-1] != 0xE007F {
			return false
		}
		tagLen := n - 2
		if tagLen < 1 || tagLen > 30 {
			return false
		}
		for i := 1; i < n-1; i++ {
			if !isTagChar(runes[i]) {
				return false
			}
		}
		return true
	}

	// 4. Standard emoji atom optionally joined with ZWJ (U+200D):
	//    atom (ZWJ atom)*
	//    where atom = emoji_base [skin_tone | FE0F | (skin_tone FE0F)?]
	//    Specifically, reject standalone modifiers, dangling FE0F, leading/trailing/double ZWJ.
	idx := 0
	for {
		next, ok := consumeEmojiAtom(runes, idx)
		if !ok {
			return false
		}
		idx = next
		if idx == n {
			return true
		}
		if runes[idx] != 0x200D {
			return false
		}
		idx++
		if idx == n {
			// Trailing ZWJ.
			return false
		}
	}
}

func consumeEmojiAtom(runes []rune, start int) (int, bool) {
	n := len(runes)
	if start >= n {
		return 0, false
	}
	base := runes[start]
	if !isEmojiBase(base) {
		return 0, false
	}
	idx := start + 1
	if idx < n && isSkinToneModifier(runes[idx]) {
		idx++
	} else if idx < n && runes[idx] == 0xFE0F {
		idx++
	}
	return idx, true
}

func isKeycapBase(r rune) bool {
	return (r >= '0' && r <= '9') || r == '#' || r == '*'
}

func isRegionalIndicator(r rune) bool {
	return r >= 0x1F1E6 && r <= 0x1F1FF
}

func isSkinToneModifier(r rune) bool {
	return r >= 0x1F3FB && r <= 0x1F3FF
}

func isTagChar(r rune) bool {
	return r >= 0xE0020 && r <= 0xE007E
}

// isEmojiBase reports whether r is a Unicode emoji / extended-pictographic base rune
// (excluding skin tone modifiers, regional indicators, keycap ASCII bases, and ZWJ).
func isEmojiBase(r rune) bool {
	switch {
	// Text-default BMP symbols commonly used with emoji presentation (e.g. ©️, ®️, ™, ℹ).
	case r == 0x00A9 || r == 0x00AE:
		return true
	case r == 0x203C || r == 0x2049:
		return true
	case r == 0x2122 || r == 0x2139:
		return true
	case r >= 0x2194 && r <= 0x2199:
		return true
	case r == 0x21A9 || r == 0x21AA:
		return true
	case r == 0x231A || r == 0x231B || r == 0x2328 || r == 0x23CF:
		return true
	case r >= 0x23E9 && r <= 0x23F3:
		return true
	case r >= 0x23F8 && r <= 0x23FA:
		return true
	case r == 0x24C2:
		return true
	case r == 0x25AA || r == 0x25AB || r == 0x25B6 || r == 0x25C0:
		return true
	case r >= 0x25FB && r <= 0x25FE:
		return true
	// Miscellaneous Symbols (U+2600..U+26FF) emoji code points.
	case r >= 0x2600 && r <= 0x2604,
		r == 0x260E || r == 0x2611 || r == 0x2614 || r == 0x2615 || r == 0x2618 || r == 0x261D,
		r == 0x2620 || r == 0x2622 || r == 0x2623 || r == 0x2626 || r == 0x262A || r == 0x262E || r == 0x262F,
		r >= 0x2638 && r <= 0x263A,
		r == 0x2640 || r == 0x2642,
		r >= 0x2648 && r <= 0x2653,
		r == 0x265F || r == 0x2660 || r == 0x2663 || r == 0x2665 || r == 0x2666 || r == 0x2668,
		r == 0x267B || r == 0x267E || r == 0x267F,
		r >= 0x2692 && r <= 0x2697,
		r == 0x2699 || r == 0x269B || r == 0x269C,
		r == 0x26A0 || r == 0x26A1 || r == 0x26A7,
		r == 0x26AA || r == 0x26AB,
		r == 0x26B0 || r == 0x26B1,
		r == 0x26BD || r == 0x26BE,
		r == 0x26C4 || r == 0x26C5 || r == 0x26C8,
		r == 0x26CE || r == 0x26CF || r == 0x26D1 || r == 0x26D3 || r == 0x26D4,
		r == 0x26E9 || r == 0x26EA,
		r >= 0x26F0 && r <= 0x26F5,
		r >= 0x26F7 && r <= 0x26FA,
		r == 0x26FD:
		return true
	// Dingbats (U+2700..U+27BF) emoji code points.
	case r == 0x2702 || r == 0x2705,
		r >= 0x2708 && r <= 0x270D,
		r == 0x270F || r == 0x2712 || r == 0x2714 || r == 0x2716,
		r == 0x271D || r == 0x2721 || r == 0x2728,
		r == 0x2733 || r == 0x2734 || r == 0x2744 || r == 0x2747,
		r == 0x274C || r == 0x274E,
		r >= 0x2753 && r <= 0x2755,
		r == 0x2757 || r == 0x2763 || r == 0x2764,
		r >= 0x2795 && r <= 0x2797,
		r == 0x27A1 || r == 0x27B0 || r == 0x27BF:
		return true
	// Arrows, squares, stars, CJK emoji symbols.
	case r == 0x2934 || r == 0x2935:
		return true
	case r >= 0x2B05 && r <= 0x2B07:
		return true
	case r == 0x2B1B || r == 0x2B1C || r == 0x2B50 || r == 0x2B55:
		return true
	case r == 0x3030 || r == 0x303D || r == 0x3297 || r == 0x3299:
		return true
	// Non-BMP emoji blocks.
	case r == 0x1F004 || r == 0x1F0CF:
		return true
	case r == 0x1F170 || r == 0x1F171 || r == 0x1F17E || r == 0x1F17F || r == 0x1F18E:
		return true
	case r >= 0x1F191 && r <= 0x1F19A:
		return true
	case r == 0x1F201 || r == 0x1F202 || r == 0x1F21A || r == 0x1F22F:
		return true
	case r >= 0x1F232 && r <= 0x1F23A:
		return true
	case r == 0x1F250 || r == 0x1F251:
		return true
	// Misc Symbols and Pictographs, excluding skin tone modifiers (1F3FB..1F3FF).
	case r >= 0x1F300 && r <= 0x1F3FA:
		return true
	case r >= 0x1F400 && r <= 0x1F5FF:
		return true
	// Emoticons, Transport & Map, Geometric Shapes Extended, Supplemental Pictographs, Extended-A.
	case r >= 0x1F600 && r <= 0x1F64F:
		return true
	case r >= 0x1F680 && r <= 0x1F6FF:
		return true
	case r >= 0x1F7E0 && r <= 0x1F7EB, r == 0x1F7F0:
		return true
	case r >= 0x1F900 && r <= 0x1F9FF:
		return true
	case r >= 0x1FA70 && r <= 0x1FAFF:
		return true
	default:
		return false
	}
}
