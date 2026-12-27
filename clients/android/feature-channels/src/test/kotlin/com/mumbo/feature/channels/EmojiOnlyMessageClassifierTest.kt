package com.mumbo.feature.channels

import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import org.junit.Assert.assertEquals
import org.junit.Test

class EmojiOnlyMessageClassifierTest {

    @Test
    fun `all 33 Unicode vectors classify identically to Apple benchmark`() {
        val vectors: List<Triple<String, EmojiOnlyMessageKind, String>> = listOf(
            // 17 SINGLE_LARGE vectors
            Triple("😀", EmojiOnlyMessageKind.SINGLE_LARGE, "Single basic emoji"),
            Triple("🔥", EmojiOnlyMessageKind.SINGLE_LARGE, "Single basic emoji"),
            Triple("❤️", EmojiOnlyMessageKind.SINGLE_LARGE, "U+2764 + VS16"),
            Triple("☀️", EmojiOnlyMessageKind.SINGLE_LARGE, "U+2600 + VS16"),
            Triple("✈️", EmojiOnlyMessageKind.SINGLE_LARGE, "U+2708 + VS16"),
            Triple("👍🏽", EmojiOnlyMessageKind.SINGLE_LARGE, "Base emoji + medium skin tone"),
            Triple("👋🏻", EmojiOnlyMessageKind.SINGLE_LARGE, "Base emoji + light skin tone"),
            Triple("👨‍👩‍👧‍👦", EmojiOnlyMessageKind.SINGLE_LARGE, "Family ZWJ sequence"),
            Triple("👩‍💻", EmojiOnlyMessageKind.SINGLE_LARGE, "Profession ZWJ sequence"),
            Triple("🏳️‍🌈", EmojiOnlyMessageKind.SINGLE_LARGE, "Rainbow flag ZWJ + VS16"),
            Triple("🐻‍❄️", EmojiOnlyMessageKind.SINGLE_LARGE, "Polar bear ZWJ + VS16"),
            Triple("🇺🇸", EmojiOnlyMessageKind.SINGLE_LARGE, "US regional indicator pair"),
            Triple("🇨🇳", EmojiOnlyMessageKind.SINGLE_LARGE, "CN regional indicator pair"),
            Triple("🇯🇵", EmojiOnlyMessageKind.SINGLE_LARGE, "JP regional indicator pair"),
            Triple("1️⃣", EmojiOnlyMessageKind.SINGLE_LARGE, "Keycap 1 + VS16 + U+20E3"),
            Triple("#️⃣", EmojiOnlyMessageKind.SINGLE_LARGE, "Keycap # + VS16 + U+20E3"),
            Triple("🏴󠁧󠁢󠁥󠁮󠁧󠁿", EmojiOnlyMessageKind.SINGLE_LARGE, "England subdivision tag flag"),
            // 2 MULTI_MEDIUM vectors
            Triple(" 😀  🔥 ", EmojiOnlyMessageKind.MULTI_MEDIUM, "2 emoji with outer/inner whitespace"),
            Triple("😀🔥🎉", EmojiOnlyMessageKind.MULTI_MEDIUM, "3 emoji"),
            // 14 STANDARD vectors (13 canonical + empty string)
            Triple("😀🔥🎉🚀", EmojiOnlyMessageKind.STANDARD, "4 emoji falls back to bubble"),
            Triple("1", EmojiOnlyMessageKind.STANDARD, "Plain ASCII digit"),
            Triple("42", EmojiOnlyMessageKind.STANDARD, "Plain ASCII digits"),
            Triple("123", EmojiOnlyMessageKind.STANDARD, "Plain ASCII digits"),
            Triple("#", EmojiOnlyMessageKind.STANDARD, "Plain ASCII hash"),
            Triple("*", EmojiOnlyMessageKind.STANDARD, "Plain ASCII asterisk"),
            Triple("❤︎", EmojiOnlyMessageKind.STANDARD, "VS15 forces text presentation"),
            Triple("🇺", EmojiOnlyMessageKind.STANDARD, "Lone regional indicator"),
            Triple("😀!", EmojiOnlyMessageKind.STANDARD, "Emoji mixed with punctuation"),
            Triple("@maya 😀", EmojiOnlyMessageKind.STANDARD, "Emoji mixed with mention"),
            Triple(":smile:", EmojiOnlyMessageKind.STANDARD, "ASCII shortcode"),
            Triple("   ", EmojiOnlyMessageKind.STANDARD, "Whitespace only"),
            Triple("", EmojiOnlyMessageKind.STANDARD, "Empty string"),
            Triple("https://example.com", EmojiOnlyMessageKind.STANDARD, "URL text"),
        )

        assertEquals("Matrix must contain exactly 33 vectors (32 canonical + empty string)", 33, vectors.size)

        for ((input, expected, rationale) in vectors) {
            val actual = EmojiOnlyMessageClassifier.classify(input)
            assertEquals("Failed for '$input' ($rationale)", expected, actual)
        }
    }

    @Test
    fun `additional Unicode edge cases classify safely`() {
        assertEquals(EmojiOnlyMessageKind.SINGLE_LARGE, EmojiOnlyMessageClassifier.classify("1\u20E3"))
        assertEquals(EmojiOnlyMessageKind.SINGLE_LARGE, EmojiOnlyMessageClassifier.classify("*\uFE0F\u20E3"))
        assertEquals(EmojiOnlyMessageKind.MULTI_MEDIUM, EmojiOnlyMessageClassifier.classify("🇺🇸🇨🇳"))
        assertEquals(EmojiOnlyMessageKind.STANDARD, EmojiOnlyMessageClassifier.classify("🇺🇸🇺"))
        assertEquals(EmojiOnlyMessageKind.STANDARD, EmojiOnlyMessageClassifier.classify("\uFE0F"))
        assertEquals(EmojiOnlyMessageKind.STANDARD, EmojiOnlyMessageClassifier.classify("\u200D"))
        assertEquals(EmojiOnlyMessageKind.STANDARD, EmojiOnlyMessageClassifier.classify("🏽"))
        assertEquals(EmojiOnlyMessageKind.STANDARD, EmojiOnlyMessageClassifier.classify("1\uFE0F"))
        assertEquals(EmojiOnlyMessageKind.STANDARD, EmojiOnlyMessageClassifier.classify("1\uFE0E\u20E3"))
        assertEquals(EmojiOnlyMessageKind.STANDARD, EmojiOnlyMessageClassifier.classify("😀\u200D"))
        assertEquals(EmojiOnlyMessageKind.STANDARD, EmojiOnlyMessageClassifier.classify("😀\u200D\u200D🔥"))
    }

    @Test
    fun `eligibility gates force deleted, attached, and failed messages to STANDARD`() {
        assertEquals(
            EmojiOnlyMessageKind.STANDARD,
            EmojiOnlyMessageClassifier.classify(body = "🔥", isDeleted = true),
        )
        assertEquals(
            EmojiOnlyMessageKind.STANDARD,
            EmojiOnlyMessageClassifier.classify(body = "🔥", hasAttachments = true),
        )
        assertEquals(
            EmojiOnlyMessageKind.STANDARD,
            EmojiOnlyMessageClassifier.classify(body = "🔥", isFailed = true),
        )
        assertEquals(
            EmojiOnlyMessageKind.SINGLE_LARGE,
            EmojiOnlyMessageClassifier.classify(
                body = "🔥",
                isDeleted = false,
                hasAttachments = false,
                isFailed = false,
            ),
        )
    }

    @Test
    fun `style constants match Apple benchmark tokens`() {
        assertEquals(56.sp, EmojiOnlyMessageStyle.SingleLargeFontSize)
        assertEquals(40.sp, EmojiOnlyMessageStyle.MultiMediumFontSize)
        assertEquals(2.dp, EmojiOnlyMessageStyle.VerticalSpacing)
    }

    @Test
    fun `normalizeForDisplay strips whitespace while preserving raw message body`() {
        val raw = " 😀  🔥 "
        val message = ChannelChatMessage(
            id = "msg-1",
            channelId = "chan-1",
            senderId = "maya",
            senderName = "Maya",
            body = raw,
            timestampLabel = "12:00",
        )

        assertEquals(EmojiOnlyMessageKind.MULTI_MEDIUM, EmojiOnlyMessageClassifier.classify(message.body))
        assertEquals("😀🔥", EmojiOnlyMessageClassifier.normalizeForDisplay(message.body))
        assertEquals(raw, message.body)

        val unicodeSpaced = "\n\t👍🏽\u00A0\u3000🎉\n"
        assertEquals(EmojiOnlyMessageKind.MULTI_MEDIUM, EmojiOnlyMessageClassifier.classify(unicodeSpaced))
        assertEquals("👍🏽🎉", EmojiOnlyMessageClassifier.normalizeForDisplay(unicodeSpaced))
    }

    @Test
    fun `dynamic edit transitions recompute classification without stale state`() {
        assertEquals(EmojiOnlyMessageKind.STANDARD, EmojiOnlyMessageClassifier.classify("hello"))
        assertEquals(EmojiOnlyMessageKind.SINGLE_LARGE, EmojiOnlyMessageClassifier.classify("🔥"))
        assertEquals(EmojiOnlyMessageKind.MULTI_MEDIUM, EmojiOnlyMessageClassifier.classify("🔥 🎉"))
        assertEquals(EmojiOnlyMessageKind.STANDARD, EmojiOnlyMessageClassifier.classify("🔥 🔥 🔥 🔥"))
    }
}
