package message

import (
	"errors"
	"strings"
	"testing"
)

func TestValidateReactionEmoji_Valid(t *testing.T) {
	valid := []string{
		"👍",
		"😀",
		"❤",
		"❤️",
		"👍🏻",
		"👍🏿",
		"👋🏽",
		"1️⃣",
		"0️⃣",
		"#️⃣",
		"*️⃣",
		"1⃣",
		"🇺🇸",
		"🇯🇵",
		"🇬🇧",
		"🏴󠁧󠁢󠁥󠁮󠁧󠁿",
		"🏴󠁧󠁢󠁳󠁣󠁴󠁿",
		"🏴󠁧󠁢󠁷󠁬󠁳󠁿",
		"👨‍👩‍👧‍👦",
		"👩🏽‍🚀",
		"🏳️‍🌈",
		"🏳️‍⚧️",
		"🏴‍☠️",
		"🐻‍❄️",
		"❤️‍🔥",
		"👨🏻‍❤️‍💋‍👨🏿",
		"🧑‍🦯‍➡️",
		"🫠",
		"🫩",
		"✅",
		"©️",
		"®️",
		"™️",
		"⭐",
		"🔥",
	}
	for _, emoji := range valid {
		got, err := ValidateReactionEmoji(emoji)
		if err != nil {
			t.Errorf("ValidateReactionEmoji(%q) unexpectedly failed: %v", emoji, err)
		}
		if got != emoji {
			t.Errorf("ValidateReactionEmoji(%q) = %q, want unchanged", emoji, got)
		}
	}
}

func TestValidateReactionEmoji_Invalid(t *testing.T) {
	invalid := []struct {
		name  string
		input string
	}{
		{"empty", ""},
		{"space", " "},
		{"ascii_word", "thumbsup"},
		{"ascii_char", "a"},
		{"ascii_digit_alone", "1"},
		{"ascii_hash_alone", "#"},
		{"ascii_star_alone", "*"},
		{"digit_fe0f_no_keycap", "1\uFE0F"},
		{"multiple_emoji", "👍😀"},
		{"emoji_plus_text", "👍ok"},
		{"leading_space", " 👍"},
		{"trailing_space", "👍 "},
		{"newline", "👍\n"},
		{"control_char", "👍\x00"},
		{"zwsp", "👍\u200B"},
		{"lone_skin_tone", "🏻"},
		{"double_skin_tone", "👍🏻🏼"},
		{"lone_regional_indicator", "🇺"},
		{"three_regional_indicators", "🇺🇸🇯"},
		{"four_regional_indicators", "🇺🇸🇯🇵"},
		{"lone_zwj", "\u200D"},
		{"leading_zwj", "\u200D👍"},
		{"trailing_zwj", "👍\u200D"},
		{"double_zwj", "👨\u200D\u200D👩"},
		{"flag_plus_zwj", "🇺🇸\u200D🔥"},
		{"text_presentation_fe0e", "❤\uFE0E"},
		{"dangling_fe0f", "\uFE0F"},
		{"double_fe0f", "❤\uFE0F\uFE0F"},
		{"unterminated_tag", "🏴\U000E0067\U000E0062"},
		{"empty_tag", "🏴\U000E007F"},
		{"oversized_emoji_repeat", strings.Repeat("👍", 20)},
		{"oversized_zwj", strings.Repeat("👨\u200D", 20) + "👩"},
		{"invalid_utf8", "\xff\xfe"},
		{"slash", "/"},
		{"cjk_text", "赞"},
		{"emoji_plus_cjk", "👍赞"},
	}
	for _, tc := range invalid {
		t.Run(tc.name, func(t *testing.T) {
			if _, err := ValidateReactionEmoji(tc.input); !errors.Is(err, ErrInvalidInput) {
				t.Errorf("ValidateReactionEmoji(%q) err = %v, want ErrInvalidInput", tc.input, err)
			}
		})
	}
}
