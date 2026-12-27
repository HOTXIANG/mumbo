package com.mumbo.feature.channels

import androidx.compose.ui.unit.Dp
import androidx.compose.ui.unit.TextUnit
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import java.text.BreakIterator
import java.util.Locale

/**
 * Styling constants for bubbleless emoji-only chat messages, aligned with the Apple benchmark
 * (`docs/ui-reference/imessage-chat-v2/README.md` §8).
 *
 * Co-located inside `EmojiOnlyMessageClassifier.kt` to keep `NeoMumbleTokens.kt` untouched.
 */
object EmojiOnlyMessageStyle {
    val SingleLargeFontSize: TextUnit = 56.sp
    val MultiMediumFontSize: TextUnit = 40.sp
    val VerticalSpacing: Dp = 2.dp
}

/**
 * Presentation mode for chat messages based on standalone emoji grapheme cluster count.
 */
enum class EmojiOnlyMessageKind {
    /** Standard chat bubble presentation (0, >= 4 emoji, mixed content, or ineligible state). */
    STANDARD,

    /** Exactly 1 valid emoji grapheme cluster rendered bubbleless at 56.sp. */
    SINGLE_LARGE,

    /** 2 to 3 valid emoji grapheme clusters rendered bubbleless at 40.sp. */
    MULTI_MEDIUM,
}

/**
 * Pure, zero-dependency Unicode grapheme classifier deciding whether a chat message renders
 * bubbleless at 56.sp (1 emoji) or 40.sp (2–3 emoji), matching Apple iMessage parity rules.
 *
 * Compatible with Android API 24–36 and JVM 17+ (does not depend on Java 21 `Character.isEmoji*`
 * APIs). Uses `BreakIterator.getCharacterInstance(Locale.ROOT)` plus explicit continuation
 * re-merging so older ICU versions on API 24–33 never split ZWJ, VS16/VS15, skin-tone modifier,
 * regional-indicator pair, keycap, or subdivision tag-flag sequences.
 */
object EmojiOnlyMessageClassifier {
    private const val VS15_CP = 0xFE0E
    private const val VS16_CP = 0xFE0F
    private const val ZWJ_CP = 0x200D
    private const val COMBINING_ENCLOSING_KEYCAP_CP = 0x20E3
    private const val EMOJI_MODIFIER_START = 0x1F3FB
    private const val EMOJI_MODIFIER_END = 0x1F3FF
    private const val REGIONAL_INDICATOR_START = 0x1F1E6
    private const val REGIONAL_INDICATOR_END = 0x1F1FF
    private const val TAG_FLAG_START_CP = 0x1F3F4
    private const val TAG_MIDDLE_START = 0xE0020
    private const val TAG_MIDDLE_END = 0xE007E
    private const val TAG_FLAG_END_CP = 0xE007F
    private const val NEXT_LINE_CP = 0x0085

    /**
     * Classifies [body] after applying bubbleless eligibility gates:
     * deleted messages, messages with attachments, and failed messages always stay [EmojiOnlyMessageKind.STANDARD].
     */
    fun classify(
        body: String,
        isDeleted: Boolean = false,
        hasAttachments: Boolean = false,
        isFailed: Boolean = false,
    ): EmojiOnlyMessageKind {
        if (isDeleted || hasAttachments || isFailed || body.isEmpty()) {
            return EmojiOnlyMessageKind.STANDARD
        }

        val clusters = segmentGraphemeClusters(body)
        var emojiClusterCount = 0

        for (cluster in clusters) {
            if (isWhitespaceCluster(cluster)) {
                continue
            }
            if (!isValidEmojiCluster(cluster)) {
                return EmojiOnlyMessageKind.STANDARD
            }
            emojiClusterCount += 1
            if (emojiClusterCount >= 4) {
                return EmojiOnlyMessageKind.STANDARD
            }
        }

        return when (emojiClusterCount) {
            1 -> EmojiOnlyMessageKind.SINGLE_LARGE
            2, 3 -> EmojiOnlyMessageKind.MULTI_MEDIUM
            else -> EmojiOnlyMessageKind.STANDARD
        }
    }

    /**
     * Strips outer and inter-emoji Unicode whitespace for clean bubbleless layout while
     * never mutating stored `ChannelChatMessage.body` (clipboard `Copy` keeps raw text).
     */
    fun normalizeForDisplay(body: String): String {
        if (body.isEmpty()) return body
        val clusters = segmentGraphemeClusters(body)
        val out = StringBuilder(body.length)
        for (cluster in clusters) {
            if (isWhitespaceCluster(cluster)) continue
            for (cp in cluster) {
                out.appendCodePoint(cp)
            }
        }
        return out.toString()
    }

    private fun segmentGraphemeClusters(text: String): List<IntArray> {
        if (text.isEmpty()) return emptyList()

        val rawSegments = ArrayList<IntArray>()
        val iterator = BreakIterator.getCharacterInstance(Locale.ROOT)
        iterator.setText(text)

        var start = iterator.first()
        var end = iterator.next()
        while (end != BreakIterator.DONE) {
            val cps = toCodePoints(text, start, end)
            if (cps.isNotEmpty()) {
                if (cps.size > 1 && cps.all(::isRegionalIndicator)) {
                    for (cp in cps) {
                        rawSegments.add(intArrayOf(cp))
                    }
                } else {
                    rawSegments.add(cps)
                }
            }
            start = end
            end = iterator.next()
        }

        val merged = ArrayList<MutableList<Int>>(rawSegments.size)
        for (segment in rawSegments) {
            val prev = merged.lastOrNull()
            if (prev != null && shouldMerge(prev, segment)) {
                for (cp in segment) {
                    prev.add(cp)
                }
            } else {
                val list = ArrayList<Int>(segment.size)
                for (cp in segment) {
                    list.add(cp)
                }
                merged.add(list)
            }
        }

        return merged.map { it.toIntArray() }
    }

    private fun shouldMerge(prev: List<Int>, next: IntArray): Boolean {
        if (prev.isEmpty() || next.isEmpty()) return false
        if (isWhitespaceCluster(prev) || isWhitespaceCluster(next)) return false

        val prevLast = prev.last()
        val nextFirst = next[0]

        // Safeguard ZWJ sequences against older ICU BreakIterator splits.
        if (prevLast == ZWJ_CP || nextFirst == ZWJ_CP) return true
        // Safeguard VS15 / VS16 attachment.
        if (nextFirst == VS15_CP || nextFirst == VS16_CP) return true
        // Safeguard skin-tone modifiers (U+1F3FB..U+1F3FF).
        if (isEmojiModifier(nextFirst)) return true
        // Safeguard keycap sequences ([0-9#*] + U+FE0F? + U+20E3).
        if (nextFirst == COMBINING_ENCLOSING_KEYCAP_CP) return true
        // Safeguard subdivision tag sequences (U+1F3F4 + [U+E0020..U+E007E]+ + U+E007F).
        if (isInsideOpenTagSequence(prev) && (isTagMiddle(nextFirst) || nextFirst == TAG_FLAG_END_CP)) {
            return true
        }
        // Safeguard regional indicator flag pairs (U+1F1E6..U+1F1FF).
        if (prev.size == 1 && isRegionalIndicator(prev[0]) && isRegionalIndicator(nextFirst)) {
            return true
        }

        return false
    }

    private fun isInsideOpenTagSequence(cluster: List<Int>): Boolean {
        if (cluster.isEmpty() || cluster[0] != TAG_FLAG_START_CP) return false
        if (cluster.last() == TAG_FLAG_END_CP) return false
        for (i in 1 until cluster.size) {
            if (!isTagMiddle(cluster[i])) return false
        }
        return true
    }

    private fun toCodePoints(text: String, start: Int, end: Int): IntArray {
        val count = text.codePointCount(start, end)
        val out = IntArray(count)
        var offset = start
        var idx = 0
        while (offset < end) {
            val cp = text.codePointAt(offset)
            out[idx++] = cp
            offset += Character.charCount(cp)
        }
        return out
    }

    private fun isWhitespaceCodePoint(cp: Int): Boolean =
        Character.isWhitespace(cp) || Character.isSpaceChar(cp) || cp == NEXT_LINE_CP

    private fun isWhitespaceCluster(cluster: IntArray): Boolean =
        cluster.isNotEmpty() && cluster.all(::isWhitespaceCodePoint)

    private fun isWhitespaceCluster(cluster: List<Int>): Boolean =
        cluster.isNotEmpty() && cluster.all(::isWhitespaceCodePoint)

    private fun isKeycapBase(cp: Int): Boolean =
        cp in 0x30..0x39 || cp == 0x23 || cp == 0x2A

    private fun isRegionalIndicator(cp: Int): Boolean =
        cp in REGIONAL_INDICATOR_START..REGIONAL_INDICATOR_END

    private fun isEmojiModifier(cp: Int): Boolean =
        cp in EMOJI_MODIFIER_START..EMOJI_MODIFIER_END

    private fun isTagMiddle(cp: Int): Boolean =
        cp in TAG_MIDDLE_START..TAG_MIDDLE_END

    private fun isValidEmojiCluster(cluster: IntArray): Boolean {
        if (cluster.isEmpty()) return false

        // VS15 forces text presentation and disqualifies the cluster.
        for (cp in cluster) {
            if (cp == VS15_CP) return false
        }

        // Keycap sequence: [0-9#*] + optional U+FE0F + U+20E3 (length 2 or 3).
        if (cluster.size == 2 && isKeycapBase(cluster[0]) && cluster[1] == COMBINING_ENCLOSING_KEYCAP_CP) {
            return true
        }
        if (cluster.size == 3 &&
            isKeycapBase(cluster[0]) &&
            cluster[1] == VS16_CP &&
            cluster[2] == COMBINING_ENCLOSING_KEYCAP_CP
        ) {
            return true
        }

        // Regional indicator flag pair: strictly 2 code points in U+1F1E6..U+1F1FF.
        if (cluster.any(::isRegionalIndicator)) {
            return cluster.size == 2 && isRegionalIndicator(cluster[0]) && isRegionalIndicator(cluster[1])
        }

        // Subdivision tag sequence flag: U+1F3F4 + one or more U+E0020..U+E007E + U+E007F.
        if (cluster.size >= 3 &&
            cluster[0] == TAG_FLAG_START_CP &&
            cluster.last() == TAG_FLAG_END_CP
        ) {
            for (i in 1 until cluster.size - 1) {
                if (!isTagMiddle(cluster[i])) return false
            }
            return true
        }

        // Reject dangling leading/trailing or consecutive ZWJ sequences.
        if (cluster[0] == ZWJ_CP || cluster.last() == ZWJ_CP) return false

        // General emoji cluster: require at least one Emoji_Presentation scalar or VS16,
        // at least one actual emoji scalar (excluding ASCII keycap bases, lone VS16/ZWJ,
        // and lone modifiers), and every code point must be a valid emoji component.
        var hasEmojiPresentationOrVs16 = false
        var hasEmojiScalar = false
        var previousWasZwj = false

        for (cp in cluster) {
            if (cp == ZWJ_CP) {
                if (previousWasZwj) return false
                previousWasZwj = true
                continue
            }
            previousWasZwj = false

            if (cp == VS16_CP) {
                hasEmojiPresentationOrVs16 = true
                continue
            }

            if (isEmojiModifier(cp)) {
                continue
            }

            val isPresentation = isEmojiPresentation(cp)
            val isTextEmoji = isTextDefaultEmoji(cp)
            if (!isPresentation && !isTextEmoji) {
                return false
            }

            hasEmojiScalar = true
            if (isPresentation) {
                hasEmojiPresentationOrVs16 = true
            }
        }

        return hasEmojiPresentationOrVs16 && hasEmojiScalar
    }

    private fun isEmojiPresentation(cp: Int): Boolean = inRanges(cp, EMOJI_PRESENTATION_RANGES)

    private fun isTextDefaultEmoji(cp: Int): Boolean = inRanges(cp, EMOJI_TEXT_DEFAULT_RANGES)

    private fun inRanges(cp: Int, ranges: IntArray): Boolean {
        var low = 0
        var high = (ranges.size / 2) - 1
        while (low <= high) {
            val mid = (low + high) ushr 1
            val start = ranges[mid * 2]
            val end = ranges[mid * 2 + 1]
            when {
                cp < start -> high = mid - 1
                cp > end -> low = mid + 1
                else -> return true
            }
        }
        return false
    }

    /**
     * Sorted inclusive `[start, end]` pairs for Unicode 15.1 `Emoji_Presentation=Yes` code points
     * (excluding regional indicators `U+1F1E6..U+1F1FF`, handled separately).
     */
    private val EMOJI_PRESENTATION_RANGES = intArrayOf(
        0x231A, 0x231B,
        0x23E9, 0x23EC,
        0x23F0, 0x23F0,
        0x23F3, 0x23F3,
        0x25FD, 0x25FE,
        0x2614, 0x2615,
        0x2648, 0x2653,
        0x267F, 0x267F,
        0x2693, 0x2693,
        0x26A1, 0x26A1,
        0x26AA, 0x26AB,
        0x26BD, 0x26BE,
        0x26C4, 0x26C5,
        0x26CE, 0x26CE,
        0x26D4, 0x26D4,
        0x26EA, 0x26EA,
        0x26F2, 0x26F3,
        0x26F5, 0x26F5,
        0x26FA, 0x26FA,
        0x26FD, 0x26FD,
        0x2705, 0x2705,
        0x270A, 0x270B,
        0x2728, 0x2728,
        0x274C, 0x274C,
        0x274E, 0x274E,
        0x2753, 0x2755,
        0x2757, 0x2757,
        0x2795, 0x2797,
        0x27B0, 0x27B0,
        0x27BF, 0x27BF,
        0x2B1B, 0x2B1C,
        0x2B50, 0x2B50,
        0x2B55, 0x2B55,
        0x1F004, 0x1F004,
        0x1F0CF, 0x1F0CF,
        0x1F18E, 0x1F18E,
        0x1F191, 0x1F19A,
        0x1F201, 0x1F201,
        0x1F21A, 0x1F21A,
        0x1F22F, 0x1F22F,
        0x1F232, 0x1F236,
        0x1F238, 0x1F23A,
        0x1F250, 0x1F251,
        0x1F300, 0x1F320,
        0x1F32D, 0x1F335,
        0x1F337, 0x1F37C,
        0x1F37E, 0x1F393,
        0x1F3A0, 0x1F3CA,
        0x1F3CF, 0x1F3D3,
        0x1F3E0, 0x1F3F0,
        0x1F3F4, 0x1F3F4,
        0x1F3F8, 0x1F43E,
        0x1F440, 0x1F440,
        0x1F442, 0x1F4FC,
        0x1F4FF, 0x1F53D,
        0x1F54B, 0x1F54E,
        0x1F550, 0x1F567,
        0x1F57A, 0x1F57A,
        0x1F595, 0x1F596,
        0x1F5A4, 0x1F5A4,
        0x1F5FB, 0x1F64F,
        0x1F680, 0x1F6C5,
        0x1F6CC, 0x1F6CC,
        0x1F6D0, 0x1F6D2,
        0x1F6D5, 0x1F6D7,
        0x1F6DC, 0x1F6DF,
        0x1F6EB, 0x1F6EC,
        0x1F6F4, 0x1F6FC,
        0x1F7E0, 0x1F7EB,
        0x1F7F0, 0x1F7F0,
        0x1F90C, 0x1F93A,
        0x1F93C, 0x1F945,
        0x1F947, 0x1F9FF,
        0x1FA70, 0x1FA7C,
        0x1FA80, 0x1FA88,
        0x1FA90, 0x1FABD,
        0x1FABF, 0x1FAC5,
        0x1FACE, 0x1FADB,
        0x1FAE0, 0x1FAE8,
        0x1FAF0, 0x1FAF8,
    )

    /**
     * Sorted inclusive `[start, end]` pairs for Unicode 15.1 `Emoji=Yes` code points that default
     * to text presentation (requiring VS16 `U+FE0F` or joining a valid emoji-presentation ZWJ
     * sequence). Excludes ASCII keycap bases (`0`–`9`, `#`, `*`), handled exclusively in keycaps.
     */
    private val EMOJI_TEXT_DEFAULT_RANGES = intArrayOf(
        0x00A9, 0x00A9,
        0x00AE, 0x00AE,
        0x203C, 0x203C,
        0x2049, 0x2049,
        0x2122, 0x2122,
        0x2139, 0x2139,
        0x2194, 0x2199,
        0x21A9, 0x21AA,
        0x2328, 0x2328,
        0x23CF, 0x23CF,
        0x23ED, 0x23EF,
        0x23F1, 0x23F2,
        0x23F8, 0x23FA,
        0x24C2, 0x24C2,
        0x25AA, 0x25AB,
        0x25B6, 0x25B6,
        0x25C0, 0x25C0,
        0x25FB, 0x25FC,
        0x2600, 0x2604,
        0x260E, 0x260E,
        0x2611, 0x2611,
        0x2618, 0x2618,
        0x261D, 0x261D,
        0x2620, 0x2620,
        0x2622, 0x2623,
        0x2626, 0x2626,
        0x262A, 0x262A,
        0x262E, 0x262F,
        0x2638, 0x263A,
        0x2640, 0x2640,
        0x2642, 0x2642,
        0x265F, 0x2660,
        0x2663, 0x2663,
        0x2665, 0x2666,
        0x2668, 0x2668,
        0x267B, 0x267B,
        0x267E, 0x267E,
        0x2692, 0x2692,
        0x2694, 0x2697,
        0x2699, 0x2699,
        0x269B, 0x269C,
        0x26A0, 0x26A0,
        0x26A7, 0x26A7,
        0x26B0, 0x26B1,
        0x26C8, 0x26C8,
        0x26CF, 0x26CF,
        0x26D1, 0x26D1,
        0x26D3, 0x26D3,
        0x26E9, 0x26E9,
        0x26F0, 0x26F1,
        0x26F4, 0x26F4,
        0x26F7, 0x26F9,
        0x2702, 0x2702,
        0x2708, 0x2709,
        0x270C, 0x270D,
        0x270F, 0x270F,
        0x2712, 0x2712,
        0x2714, 0x2714,
        0x2716, 0x2716,
        0x271D, 0x271D,
        0x2721, 0x2721,
        0x2733, 0x2734,
        0x2744, 0x2744,
        0x2747, 0x2747,
        0x2763, 0x2764,
        0x27A1, 0x27A1,
        0x2934, 0x2935,
        0x2B05, 0x2B07,
        0x3030, 0x3030,
        0x303D, 0x303D,
        0x3297, 0x3297,
        0x3299, 0x3299,
        0x1F170, 0x1F171,
        0x1F17E, 0x1F17F,
        0x1F202, 0x1F202,
        0x1F237, 0x1F237,
        0x1F321, 0x1F321,
        0x1F324, 0x1F32C,
        0x1F336, 0x1F336,
        0x1F37D, 0x1F37D,
        0x1F396, 0x1F397,
        0x1F399, 0x1F39B,
        0x1F39E, 0x1F39F,
        0x1F3CB, 0x1F3CE,
        0x1F3D4, 0x1F3DF,
        0x1F3F3, 0x1F3F3,
        0x1F3F5, 0x1F3F5,
        0x1F3F7, 0x1F3F7,
        0x1F43F, 0x1F43F,
        0x1F441, 0x1F441,
        0x1F4FD, 0x1F4FD,
        0x1F549, 0x1F54A,
        0x1F56F, 0x1F570,
        0x1F573, 0x1F579,
        0x1F587, 0x1F587,
        0x1F58A, 0x1F58D,
        0x1F590, 0x1F590,
        0x1F5A5, 0x1F5A5,
        0x1F5A8, 0x1F5A8,
        0x1F5B1, 0x1F5B2,
        0x1F5BC, 0x1F5BC,
        0x1F5C2, 0x1F5C4,
        0x1F5D1, 0x1F5D3,
        0x1F5DC, 0x1F5DE,
        0x1F5E1, 0x1F5E1,
        0x1F5E3, 0x1F5E3,
        0x1F5E8, 0x1F5E8,
        0x1F5EF, 0x1F5EF,
        0x1F5F3, 0x1F5F3,
        0x1F5FA, 0x1F5FA,
        0x1F6CB, 0x1F6CB,
        0x1F6CD, 0x1F6CF,
        0x1F6E0, 0x1F6E5,
        0x1F6E9, 0x1F6E9,
        0x1F6F0, 0x1F6F0,
        0x1F6F3, 0x1F6F3,
    )
}
