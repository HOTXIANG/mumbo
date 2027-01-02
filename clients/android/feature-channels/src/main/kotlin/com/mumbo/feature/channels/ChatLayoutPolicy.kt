package com.mumbo.feature.channels

import androidx.compose.runtime.Immutable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.saveable.Saver
import androidx.compose.runtime.setValue
import kotlin.math.roundToInt

/** A safe, clickable link inside a chat body: `[start, end)` character range plus its target. */
@Immutable
data class ChatLink(
    val start: Int,
    val end: Int,
    val url: String,
)

/**
 * Auto-link detection for chat bubbles, limited to Apple's allowlist
 * (`MumboRestrictedMarkdown.allowedLinkSchemes`). Any other scheme stays plain text.
 */
object ChatLinkPolicy {
    val ALLOWED_SCHEMES: Set<String> = setOf("http", "https", "mailto", "mumbo")

    // Stops at whitespace, control and bidi-override characters, ASCII delimiters, and full-width
    // CJK punctuation, which usually follows a URL directly without a space.
    private val CANDIDATE = Regex(
        "(?<![A-Za-z0-9+.-])(?:https?://|mumbo://|mailto:)" +
            "[^\\s<>\"`\\p{Cntrl}\\u200B-\\u200F\\u202A-\\u202E\\u2066-\\u2069" +
            "\\u3000-\\u3002\\u3008-\\u3011\\u201C\\u201D\\uFF01\\uFF08\\uFF09\\uFF0C\\uFF1A\\uFF1B\\uFF1F]+",
        RegexOption.IGNORE_CASE,
    )
    private const val TRAILING_PUNCTUATION = ".,;:!?'*_~"

    fun findLinks(text: String): List<ChatLink> {
        if (text.indexOf(':') < 0) return emptyList()
        return CANDIDATE.findAll(text).mapNotNull { match ->
            val url = trimTrailingPunctuation(match.value)
            if (isSafeUrl(url)) {
                ChatLink(start = match.range.first, end = match.range.first + url.length, url = url)
            } else {
                null
            }
        }.toList()
    }

    fun isSafeUrl(url: String): Boolean {
        val scheme = url.substringBefore(':', missingDelimiterValue = "").lowercase()
        if (scheme !in ALLOWED_SCHEMES) return false
        if (url.any { it.isWhitespace() || it.isISOControl() }) return false
        val rest = url.substring(scheme.length + 1)
        if (scheme == "mailto") {
            val address = rest.substringBefore('?')
            return address.indexOf('@') in 1 until address.lastIndex
        }
        val host = rest.removePrefix("//").takeWhile { it != '/' && it != '?' && it != '#' }.substringAfterLast('@')
        return rest.startsWith("//") && host.any { it.isLetterOrDigit() }
    }

    private fun trimTrailingPunctuation(raw: String): String {
        var url = raw
        while (url.isNotEmpty()) {
            val last = url.last()
            val unbalanced = (last == ')' && url.count { it == ')' } > url.count { it == '(' }) ||
                (last == ']' && url.count { it == ']' } > url.count { it == '[' })
            if (last !in TRAILING_PUNCTUATION && !unbalanced) break
            url = url.dropLast(1)
        }
        return url
    }
}

/**
 * Scroll-to-bottom thresholds (`docs/ui-reference/apple-native-parity/README.md`):
 * the jump button and the bottom lock deliberately use two separate distances.
 */
object ChatScrollPolicy {
    /** `32` newest-row allowance + `120` reveal threshold. */
    const val JUMP_BUTTON_REVEAL_DP: Float = 152f

    /** Explicit hide hysteresis threshold so momentum settle & recycling hide cleanly without flicker. */
    const val JUMP_BUTTON_HIDE_DP: Float = 56f

    const val BOTTOM_LOCK_DP: Float = 24f

    /** One visible timeline row, in the coordinates of `LazyListLayoutInfo`. */
    data class VisibleRow(val index: Int, val offset: Int, val size: Int)

    /**
     * Pixels between the end of the timeline and the bottom of the visible content area.
     *
     * Rows below the viewport are not measured by a lazy list. [trailingRowSizesPx] supplies the
     * known heights of the rows after the last message; other rows use the average visible height.
     */
    fun distanceToBottomPx(
        visibleRows: List<VisibleRow>,
        totalRows: Int,
        contentEndPx: Int,
        trailingRowSizesPx: List<Int> = emptyList(),
    ): Int {
        if (totalRows <= 0) return 0
        val last = visibleRows.lastOrNull() ?: return 0
        val belowLast = last.offset + last.size - contentEndPx
        val averageSize = visibleRows.map { it.size }.filter { it > 0 }.average()
            .takeIf { it.isFinite() } ?: 0.0
        var unmeasured = 0.0
        for (index in last.index + 1 until totalRows) {
            val fromEnd = totalRows - 1 - index
            unmeasured += trailingRowSizesPx.getOrNull(trailingRowSizesPx.lastIndex - fromEnd)?.toDouble()
                ?: averageSize
        }
        return (belowLast + unmeasured).coerceIn(0.0, Int.MAX_VALUE.toDouble()).roundToInt()
    }

    fun shouldShowJumpButton(distancePx: Int, density: Float, hasMessages: Boolean): Boolean {
        val safeDensity = if (density.isFinite() && density > 0f) density else 1f
        return hasMessages && distancePx >= JUMP_BUTTON_REVEAL_DP * safeDensity
    }

    /**
     * Hysteresis-hardened visibility resolver for the floating jump-to-bottom button:
     * - Always hidden for empty timelines (`!hasMessages`), short/non-scrollable lists or
     *   settled bottom (`!canScrollForward`), active bottom lock (`isLockedToBottom`), or
     *   in-flight programmatic jumps (`isJumpingToBottom`).
     * - Reveals once scrolled away by `>= JUMP_BUTTON_REVEAL_DP` (`152dp`).
     * - Once visible, hides cleanly once scrolled back within `<= JUMP_BUTTON_HIDE_DP` (`56dp`)
     *   so momentum settle, `LazyColumn` item recycling, and IME/composer height changes never
     *   leave the button stuck visible.
     */
    fun resolveJumpButtonVisibility(
        distancePx: Int,
        density: Float,
        hasMessages: Boolean,
        canScrollForward: Boolean,
        currentlyVisible: Boolean,
        isLockedToBottom: Boolean = false,
        isJumpingToBottom: Boolean = false,
    ): Boolean {
        if (!hasMessages || !canScrollForward || isLockedToBottom || isJumpingToBottom) {
            return false
        }
        val safeDensity = if (density.isFinite() && density > 0f) density else 1f
        val safeDistance = distancePx.coerceAtLeast(0)
        return if (currentlyVisible) {
            safeDistance > JUMP_BUTTON_HIDE_DP * safeDensity
        } else {
            safeDistance >= JUMP_BUTTON_REVEAL_DP * safeDensity
        }
    }

    /**
     * Hardened bottom-lock predicate treating empty or non-scrollable short timelines
     * (`!hasMessages || !canScrollForward`) as locked to bottom regardless of transient
     * IME or composer height changes.
     */
    fun isAtBottom(
        distancePx: Int,
        density: Float,
        canScrollForward: Boolean = true,
        hasMessages: Boolean = true,
    ): Boolean {
        if (!hasMessages || !canScrollForward) return true
        return isLockedToBottom(distancePx, density)
    }

    fun isLockedToBottom(distancePx: Int, density: Float): Boolean {
        val safeDensity = if (density.isFinite() && density > 0f) density else 1f
        return distancePx <= BOTTOM_LOCK_DP * safeDensity
    }
}

/** Loaded-history window: newest [WINDOW_SIZE] messages, extended on demand, folded when settled. */
object ChatHistoryWindowPolicy {
    const val WINDOW_SIZE: Int = 50
    const val AUTO_FOLD_DELAY_MS: Long = 15_000L

    fun foldedHiddenCount(totalMessages: Int): Int = (totalMessages - WINDOW_SIZE).coerceAtLeast(0)

    fun hiddenCountAfterShowEarlier(hiddenCount: Int): Int = (hiddenCount - WINDOW_SIZE).coerceAtLeast(0)

    fun shouldScheduleAutoFold(
        hiddenCount: Int,
        totalMessages: Int,
        isLockedToBottom: Boolean,
        isGalleryOpen: Boolean,
    ): Boolean = isLockedToBottom && !isGalleryOpen && hiddenCount < foldedHiddenCount(totalMessages)
}

/**
 * How many of the oldest loaded messages one conversation hides. While [pinnedHiddenCount] is null
 * the window follows the newest messages; pinning it keeps rows in place while the user reads
 * history and new messages arrive.
 */
class ChatHistoryWindowState(pinnedHiddenCount: Int? = null) {
    private var pinnedHiddenCount: Int? by mutableStateOf(pinnedHiddenCount)

    fun hiddenCount(totalMessages: Int): Int {
        val folded = ChatHistoryWindowPolicy.foldedHiddenCount(totalMessages)
        return pinnedHiddenCount?.coerceIn(0, folded) ?: folded
    }

    fun pin(totalMessages: Int) {
        pinnedHiddenCount = hiddenCount(totalMessages)
    }

    fun showEarlier(totalMessages: Int) {
        pinnedHiddenCount = ChatHistoryWindowPolicy.hiddenCountAfterShowEarlier(hiddenCount(totalMessages))
    }

    /** Shows enough history for the message at [messageIndex], such as one being edited. */
    fun reveal(messageIndex: Int, totalMessages: Int) {
        while (messageIndex >= 0 && hiddenCount(totalMessages) > messageIndex) {
            showEarlier(totalMessages)
        }
    }

    fun fold() {
        pinnedHiddenCount = null
    }

    companion object {
        private const val NOT_PINNED = -1

        val Saver: Saver<ChatHistoryWindowState, Int> = Saver(
            save = { it.pinnedHiddenCount ?: NOT_PINNED },
            restore = { ChatHistoryWindowState(it.takeIf { count -> count >= 0 }) },
        )
    }
}

/** Concentric composer geometry: the send button inset is equal on its top, end, and bottom. */
object ChatComposerPolicy {
    fun concentricInsetDp(rowHeightDp: Float, buttonSizeDp: Float): Float =
        ((rowHeightDp - buttonSizeDp) / 2f).coerceAtLeast(0f)

    /** Never appends newline or shortcut hints. */
    fun placeholder(
        channelName: String,
        directPeerName: String?,
        isJoined: Boolean,
        isChinese: Boolean,
    ): String = when {
        directPeerName != null -> if (isChinese) "发送私信给 $directPeerName" else "Message $directPeerName"
        !isJoined -> if (isChinese) "加入频道后即可发送消息…" else "Join channel to send messages…"
        else -> "Message #$channelName"
    }
}

/** Pixel size of a decoded or described image. */
@Immutable
data class ImagePixelSize(val width: Int, val height: Int) {
    val isValid: Boolean get() = width > 0 && height > 0
}

/**
 * Remembers decoded image sizes after a row leaves the viewport, so a recycled row reserves its
 * final height on the first layout pass. Cleared together with the bitmap caches.
 */
class ImageSizeMemory(private val maxEntries: Int = 512) {
    private val sizes = object : LinkedHashMap<String, ImagePixelSize>(16, 0.75f, true) {
        override fun removeEldestEntry(eldest: MutableMap.MutableEntry<String, ImagePixelSize>?): Boolean =
            size > maxEntries
    }

    @Synchronized
    fun get(attachmentId: String): ImagePixelSize? = sizes[attachmentId]

    @Synchronized
    fun put(attachmentId: String, size: ImagePixelSize) {
        if (size.isValid) sizes[attachmentId] = size
    }

    @Synchronized
    fun clear() = sizes.clear()

    /** Lookup order: server metadata, then the remembered decoded size. */
    fun resolve(attachmentId: String, metadataWidth: Int, metadataHeight: Int): ImagePixelSize? =
        ImagePixelSize(metadataWidth, metadataHeight).takeIf { it.isValid } ?: get(attachmentId)

    companion object {
        val shared: ImageSizeMemory = ImageSizeMemory().also { memory ->
            SharedBitmapCacheRegistry.register(token = memory, onClear = memory::clear, onTrim = {})
        }
    }
}
