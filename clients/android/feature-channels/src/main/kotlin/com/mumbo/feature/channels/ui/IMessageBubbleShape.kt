package com.mumbo.feature.channels.ui

import androidx.compose.ui.geometry.Rect
import androidx.compose.ui.geometry.Size
import androidx.compose.ui.graphics.Matrix
import androidx.compose.ui.graphics.Outline
import androidx.compose.ui.graphics.Path
import androidx.compose.ui.graphics.Shape
import androidx.compose.ui.unit.Density
import androidx.compose.ui.unit.Dp
import androidx.compose.ui.unit.LayoutDirection
import androidx.compose.ui.unit.dp
import com.mumbo.core.network.AttachmentResponse
import com.mumbo.core.network.OriginalDownloadState
import java.io.File
import java.text.SimpleDateFormat
import java.util.Calendar
import java.util.Date
import java.util.Locale
import kotlin.math.abs
import kotlin.math.max
import kotlin.math.min

/**
 * Relative position of a message inside a consecutive same-sender iMessage bubble group.
 * Matches `IMessageBubblePosition` in `docs/ui-reference/imessage-chat/README.md` §2.
 */
enum class IMessageBubblePosition {
    SINGLE,
    FIRST,
    MIDDLE,
    LAST,
}

/**
 * Logical corner radii (in dp) before RTL mirroring.
 * Order matches Apple's `[TL, TR, BL, BR]` matrix in LTR layout.
 */
data class BubbleCornerRadii(
    val topStartDp: Float,
    val topEndDp: Float,
    val bottomStartDp: Float,
    val bottomEndDp: Float,
)

/**
 * Lightweight, Compose-free entry used for pure JVM unit testing of bubble grouping & separators.
 */
data class ChatGroupingEntry(
    val id: String,
    val senderId: String,
    val isSystem: Boolean,
    val timestampEpochMs: Long,
    val hasAttachments: Boolean = false,
    val isLocal: Boolean = false,
    val variant: String = "",
    val recipientId: String = "",
)

/**
 * Pure, Compose-free grouped timeline section emitted inside chat `LazyColumn`.
 * - [SystemSection]: standalone centered system event pill (never pins a sender header).
 * - [MessageGroupSection]: consecutive non-system messages matching
 *   `(senderId, isLocal, variant, recipientId)` within the same local calendar day and `< 15 min`.
 */
sealed interface ChatTimelineSection {
    val id: String

    data class SystemSection(
        override val id: String,
        val messageIndex: Int,
    ) : ChatTimelineSection

    data class MessageGroupSection(
        override val id: String,
        val showTimeSeparator: Boolean,
        val timeSeparatorLabel: String,
        val showSenderHeader: Boolean,
        val headerMessageIndex: Int,
        val messageIndices: List<Int>,
    ) : ChatTimelineSection
}

/**
 * Deterministic `LazyColumn` slot indices accounting for optional banners, centered time
 * separators, sticky sender headers, message rows, typing indicator, and trailing IME spacer.
 */
data class ChatTimelineSlotLayout(
    val totalSlots: Int,
    val bottomIndex: Int,
    val slotIndexByKey: Map<String, Int>,
    val slotIndexByMessageId: Map<String, Int>,
    val typingIndicatorIndex: Int?,
    val imeSpacerIndex: Int,
) {
    fun slotIndexForKey(key: String): Int? = slotIndexByKey[key]

    fun slotIndexForMessageId(messageId: String): Int? = slotIndexByMessageId[messageId]

    fun anchorDelta(
        anchorKey: String,
        previousSlotIndex: Int,
    ): Int? = slotIndexForKey(anchorKey)?.let { newSlot -> newSlot - previousSlotIndex }
}

/**
 * Classification result for rich-content paste/drop items into the chat composer.
 */
enum class PasteClassification {
    ALLOW_IMAGE,
    REJECT_UNSUPPORTED_MIME,
    REJECT_SCHEME,
}

/**
 * Visual overlay badge state for eager `.original` downloads (`docs/ui-reference/imessage-chat/README.md` §6).
 * Strictly distinguishes [OriginalDownloadState.Idle] (NONE — zero perpetual spinner on LRU eviction)
 * from [OriginalDownloadState.Downloading] (DOWNLOADING) and [OriginalDownloadState.Failed] (RETRY).
 */
enum class OriginalBadgeKind {
    NONE,
    DOWNLOADING,
    RETRY,
}

/**
 * Click/tap action decision for an inline photo card, stack front card, or grid tile.
 */
enum class OriginalActionDecision {
    OPEN_GALLERY,
    ENQUEUE_ORIGINAL,
    RETRY_ORIGINAL,
    IGNORE_DOWNLOADING,
    BLOCKED_EXPIRED,
}

/**
 * Pure JVM audio mute-by-default policy for Live Photo companion video playback.
 * Always starts muted during an active voice call, when output is deafened, or during previews.
 */
object LivePhotoAudioPolicy {
    fun shouldStartMuted(
        isInVoiceCall: Boolean,
        isDeafened: Boolean,
        isPreview: Boolean = false,
    ): Boolean = isInVoiceCall || isDeafened || isPreview

    fun resolveEffectiveMuted(
        isInVoiceCall: Boolean,
        isDeafened: Boolean,
        hasExplicitUserOverride: Boolean,
        explicitMutedValue: Boolean,
        isPreview: Boolean = false,
    ): Boolean = if (hasExplicitUserOverride) {
        explicitMutedValue
    } else {
        shouldStartMuted(
            isInVoiceCall = isInVoiceCall,
            isDeafened = isDeafened,
            isPreview = isPreview,
        )
    }
}

/**
 * Resolved fullscreen gallery payload containing only ready local sibling images without blocking
 * on unready siblings, with [initialIndex] remapped to the filtered list.
 */
data class GalleryOpenPayload(
    val attachmentIds: List<String>,
    val initialIndex: Int,
    val readyFilesById: Map<String, File> = emptyMap(),
)

/**
 * Top-half and bottom-half averaged ARGB colors sampled from a single image's bottom corner
 * (`<= 16x16` patch) to paint the `IMessageBubbleShape` tail gradient fill.
 */
data class SampledTailGradientColors(
    val topArgb: Int,
    val bottomArgb: Int,
)

/**
 * Pure Kotlin presentation helpers for iMessage grouped bubbles, time separators,
 * fanned Photo Stack layout, pager index clamping, and clipboard paste MIME/scheme gating.
 *
 * Kept strictly free of Android framework classes so JVM unit tests run fast and offline.
 */
object IMessageChatPresentation {
    const val OUTER_CORNER_RADIUS_DP: Float = 18f
    const val GROUPED_CORNER_RADIUS_DP: Float = 5f
    const val TAIL_WIDTH_DP: Float = 7f
    const val TAIL_HEIGHT_DP: Float = 11f
    const val TIMESTAMP_GAP_MS: Long = 900_000L // 15 minutes
    const val MAX_STACK_LAYERS: Int = 4
    const val MAX_PASTE_BYTES: Int = 20 * 1024 * 1024

    val ALLOWED_PASTE_MIME_TYPES: Set<String> = setOf(
        "image/png",
        "image/jpeg",
        "image/webp",
        "image/gif",
    )

    val STACK_FAN_ANGLES_DEGREES: List<Float> = listOf(0f, -4.5f, 4.8f, -3.2f)
    val STACK_LAYER_OFFSETS_DP: List<Pair<Float, Float>> = listOf(
        0f to 0f,
        -10f to 3f,
        11f to 4f,
        -6f to 6f,
    )
    val STACK_LAYER_SCALES: List<Float> = listOf(1.0f, 0.96f, 0.92f, 0.88f)

    const val SHOW_EARLIER_SLOT_KEY: String = "show-earlier-messages"
    const val DM_EMPTY_SLOT_KEY: String = "dm-empty-state"
    const val TYPING_INDICATOR_SLOT_KEY: String = "imessage-typing-indicator"
    const val IME_SPACER_SLOT_KEY: String = "ime-bottom-spacer"

    fun timeSeparatorSlotKey(groupId: String): String = "sep-$groupId"

    fun senderHeaderSlotKey(groupId: String): String = "hdr-$groupId"

    fun dayKeyForEpochMs(epochMs: Long): Int? {
        if (epochMs <= 0L) return null
        val cal = Calendar.getInstance()
        cal.timeInMillis = epochMs
        return cal.get(Calendar.YEAR) * 1000 + cal.get(Calendar.DAY_OF_YEAR)
    }

    fun shouldBreakGroup(
        prev: ChatGroupingEntry?,
        curr: ChatGroupingEntry,
        gapMs: Long = TIMESTAMP_GAP_MS,
    ): Boolean {
        if (prev == null || prev.isSystem || curr.isSystem) return true
        if (prev.senderId != curr.senderId) return true
        if (prev.isLocal != curr.isLocal) return true
        if (prev.variant != curr.variant) return true
        if (prev.recipientId != curr.recipientId) return true
        if (prev.timestampEpochMs > 0L && curr.timestampEpochMs > 0L) {
            val prevDay = dayKeyForEpochMs(prev.timestampEpochMs)
            val currDay = dayKeyForEpochMs(curr.timestampEpochMs)
            if (prevDay != currDay) return true
            if (abs(curr.timestampEpochMs - prev.timestampEpochMs) >= gapMs) return true
        }
        return false
    }

    fun shouldShowTimeSeparator(
        prev: ChatGroupingEntry?,
        curr: ChatGroupingEntry,
        gapMs: Long = TIMESTAMP_GAP_MS,
    ): Boolean {
        if (curr.isSystem) return false
        if (prev == null || prev.isSystem) return true
        if (prev.timestampEpochMs > 0L && curr.timestampEpochMs > 0L) {
            val prevDay = dayKeyForEpochMs(prev.timestampEpochMs)
            val currDay = dayKeyForEpochMs(curr.timestampEpochMs)
            if (prevDay != currDay) return true
            if (abs(curr.timestampEpochMs - prev.timestampEpochMs) >= gapMs) return true
        }
        return false
    }

    /**
     * Header visibility matching `docs/ui-reference/sticky-sender-headers/README.md` §2:
     * incoming peer groups and legacy inline PM cards in channel view show/pin a sender pill;
     * regular outgoing self bubbles never do.
     */
    fun shouldShowSenderHeader(
        entry: ChatGroupingEntry,
        isDirectChat: Boolean,
    ): Boolean = !entry.isSystem && (!entry.isLocal || (entry.variant == "pm" && !isDirectChat))

    /**
     * Builds ordered [ChatTimelineSection] entries over the visible slice `[hiddenMessageCount, size)`.
     * Preserves grouping continuity and separator detection against the hidden predecessor while
     * ensuring the topmost visible eligible group keeps its sender ID pill.
     */
    fun buildTimelineSections(
        groupingEntries: List<ChatGroupingEntry>,
        hiddenMessageCount: Int = 0,
        isDirectChat: Boolean = false,
        gapMs: Long = TIMESTAMP_GAP_MS,
        nowEpochMs: Long = System.currentTimeMillis(),
        locale: Locale = Locale.getDefault(),
        fallbackTimeLabel: (messageIndex: Int) -> String = { "" },
    ): List<ChatTimelineSection> {
        if (groupingEntries.isEmpty()) return emptyList()
        val startIndex = hiddenMessageCount.coerceIn(0, groupingEntries.size)
        if (startIndex >= groupingEntries.size) return emptyList()

        val sections = ArrayList<ChatTimelineSection>()
        var currentGroupId: String? = null
        var currentShowTimeSeparator = false
        var currentTimeSeparatorLabel = ""
        var currentShowSenderHeader = false
        var currentHeaderIndex = -1
        var currentIndices = ArrayList<Int>()
        var currentPrevInGroup: ChatGroupingEntry? = null

        fun flushCurrentGroup() {
            val groupId = currentGroupId ?: return
            if (currentIndices.isNotEmpty()) {
                sections.add(
                    ChatTimelineSection.MessageGroupSection(
                        id = groupId,
                        showTimeSeparator = currentShowTimeSeparator,
                        timeSeparatorLabel = currentTimeSeparatorLabel,
                        showSenderHeader = currentShowSenderHeader,
                        headerMessageIndex = currentHeaderIndex,
                        messageIndices = currentIndices,
                    ),
                )
            }
            currentGroupId = null
            currentIndices = ArrayList()
            currentPrevInGroup = null
        }

        for (index in startIndex until groupingEntries.size) {
            val curr = groupingEntries[index]
            if (curr.isSystem) {
                flushCurrentGroup()
                sections.add(
                    ChatTimelineSection.SystemSection(
                        id = curr.id,
                        messageIndex = index,
                    ),
                )
                continue
            }

            val prevGlobal = groupingEntries.getOrNull(index - 1)
            val joinsCurrentGroup = currentGroupId != null &&
                !shouldBreakGroup(currentPrevInGroup, curr, gapMs)

            if (joinsCurrentGroup) {
                currentIndices.add(index)
                currentPrevInGroup = curr
            } else {
                flushCurrentGroup()
                val showSeparator = shouldShowTimeSeparator(prevGlobal, curr, gapMs)
                currentGroupId = "grp-${curr.id}-${curr.senderId}"
                currentShowTimeSeparator = showSeparator
                currentTimeSeparatorLabel = if (showSeparator) {
                    formatTimeSeparatorLabel(
                        timestampEpochMs = curr.timestampEpochMs,
                        fallbackTimeLabel = fallbackTimeLabel(index),
                        nowEpochMs = nowEpochMs,
                        locale = locale,
                    )
                } else {
                    ""
                }
                currentShowSenderHeader = shouldShowSenderHeader(curr, isDirectChat = isDirectChat)
                currentHeaderIndex = index
                currentIndices = arrayListOf(index)
                currentPrevInGroup = curr
            }
        }
        flushCurrentGroup()
        return sections
    }

    /**
     * Resolves deterministic `LazyColumn` slot indices matching the exact emission order in
     * `RoomChatPane`.
     */
    fun resolveTimelineSlotLayout(
        sections: List<ChatTimelineSection>,
        groupingEntries: List<ChatGroupingEntry>,
        hasShowEarlierBanner: Boolean,
        hasDmEmptyState: Boolean,
        hasTypingIndicator: Boolean,
    ): ChatTimelineSlotLayout {
        var slot = 0
        val byKey = HashMap<String, Int>()
        val byMessageId = HashMap<String, Int>()

        if (hasShowEarlierBanner) {
            byKey[SHOW_EARLIER_SLOT_KEY] = slot
            slot += 1
        }
        if (hasDmEmptyState) {
            byKey[DM_EMPTY_SLOT_KEY] = slot
            slot += 1
        }
        for (section in sections) {
            when (section) {
                is ChatTimelineSection.SystemSection -> {
                    val msgId = groupingEntries.getOrNull(section.messageIndex)?.id ?: section.id
                    byKey[msgId] = slot
                    byMessageId[msgId] = slot
                    slot += 1
                }
                is ChatTimelineSection.MessageGroupSection -> {
                    if (section.showTimeSeparator) {
                        byKey[timeSeparatorSlotKey(section.id)] = slot
                        slot += 1
                    }
                    if (section.showSenderHeader) {
                        byKey[senderHeaderSlotKey(section.id)] = slot
                        slot += 1
                    }
                    for (msgIndex in section.messageIndices) {
                        val msgId = groupingEntries.getOrNull(msgIndex)?.id ?: continue
                        byKey[msgId] = slot
                        byMessageId[msgId] = slot
                        slot += 1
                    }
                }
            }
        }
        val typingIndex = if (hasTypingIndicator) {
            byKey[TYPING_INDICATOR_SLOT_KEY] = slot
            val idx = slot
            slot += 1
            idx
        } else {
            null
        }
        val imeIndex = slot
        byKey[IME_SPACER_SLOT_KEY] = imeIndex
        slot += 1
        return ChatTimelineSlotLayout(
            totalSlots = slot,
            bottomIndex = imeIndex,
            slotIndexByKey = byKey,
            slotIndexByMessageId = byMessageId,
            typingIndicatorIndex = typingIndex,
            imeSpacerIndex = imeIndex,
        )
    }

    /**
     * Computes additional `translationY` (always `<= 0f`) for a pinned `LazyColumn` `stickyHeader`
     * so it smoothly pushes out when its own group ends before a headerless self group or system
     * pill, without double-applying push when the next `stickyHeader` already shifts it.
     */
    fun computeStickyHeaderPushOffsetPx(
        headerOffsetPx: Int?,
        headerSizePx: Int,
        viewportStartOffsetPx: Int,
        lastGroupItemBottomPx: Int?,
        firstVisibleItemIndex: Int,
        sectionEndIndex: Int,
    ): Float {
        if (headerSizePx <= 0) return 0f
        if (firstVisibleItemIndex > sectionEndIndex) return -headerSizePx.toFloat()
        val composePushedY = headerOffsetPx ?: return 0f
        if (composePushedY > viewportStartOffsetPx) return 0f
        val groupBottom = lastGroupItemBottomPx ?: return 0f
        val sectionPushY = min(viewportStartOffsetPx, groupBottom - headerSizePx)
        val desiredY = min(composePushedY, sectionPushY)
        val delta = (desiredY - composePushedY).toFloat()
        return if (delta == 0f) 0f else delta
    }

    fun computeBubblePosition(
        index: Int,
        entries: List<ChatGroupingEntry>,
        gapMs: Long = TIMESTAMP_GAP_MS,
    ): IMessageBubblePosition {
        val curr = entries.getOrNull(index) ?: return IMessageBubblePosition.SINGLE
        if (curr.isSystem) return IMessageBubblePosition.SINGLE
        val prev = entries.getOrNull(index - 1)
        val next = entries.getOrNull(index + 1)
        val connectsPrev = !shouldBreakGroup(prev, curr, gapMs)
        val connectsNext = next != null && !shouldBreakGroup(curr, next, gapMs)
        return when {
            connectsPrev && connectsNext -> IMessageBubblePosition.MIDDLE
            connectsPrev -> IMessageBubblePosition.LAST
            connectsNext -> IMessageBubblePosition.FIRST
            else -> IMessageBubblePosition.SINGLE
        }
    }

    /**
     * Text bubble tail. Images render above the text, so the bubble keeps its tail even when the
     * message has attachments; see [effectiveShowsSingleImageTail] for the image.
     */
    fun effectiveShowsTail(position: IMessageBubblePosition): Boolean =
        position == IMessageBubblePosition.SINGLE || position == IMessageBubblePosition.LAST

    /**
     * v2 uniform bubble corner radii (`docs/ui-reference/imessage-chat-v2/README.md` §2):
     * all four corners use `outerRadiusDp` (`18dp` default) across SINGLE, FIRST, MIDDLE, and LAST
     * on both incoming and outgoing sides (zero inner-corner pinching).
     * [groupedRadiusDp] is retained for source compatibility only.
     */
    @Suppress("UNUSED_PARAMETER")
    fun computeCornerRadii(
        position: IMessageBubblePosition,
        isOutgoing: Boolean,
        outerRadiusDp: Float = OUTER_CORNER_RADIUS_DP,
        groupedRadiusDp: Float = GROUPED_CORNER_RADIUS_DP,
    ): BubbleCornerRadii = BubbleCornerRadii(
        topStartDp = outerRadiusDp,
        topEndDp = outerRadiusDp,
        bottomStartDp = outerRadiusDp,
        bottomEndDp = outerRadiusDp,
    )

    fun formatTimeSeparatorLabel(
        timestampEpochMs: Long,
        fallbackTimeLabel: String,
        nowEpochMs: Long = System.currentTimeMillis(),
        locale: Locale = Locale.getDefault(),
    ): String {
        if (timestampEpochMs <= 0L) {
            return fallbackTimeLabel.ifBlank { "Today" }
        }
        val date = Date(timestampEpochMs)
        val timeText = SimpleDateFormat("HH:mm", locale).format(date)

        val msgCal = Calendar.getInstance().apply { timeInMillis = timestampEpochMs }
        val nowCal = Calendar.getInstance().apply { timeInMillis = nowEpochMs }

        val sameYear = msgCal.get(Calendar.YEAR) == nowCal.get(Calendar.YEAR)
        val msgDay = msgCal.get(Calendar.DAY_OF_YEAR)
        val nowDay = nowCal.get(Calendar.DAY_OF_YEAR)

        if (sameYear && msgDay == nowDay) {
            return "Today $timeText"
        }

        val yesterdayCal = Calendar.getInstance().apply {
            timeInMillis = nowEpochMs
            add(Calendar.DAY_OF_YEAR, -1)
        }
        if (msgCal.get(Calendar.YEAR) == yesterdayCal.get(Calendar.YEAR) &&
            msgCal.get(Calendar.DAY_OF_YEAR) == yesterdayCal.get(Calendar.DAY_OF_YEAR)
        ) {
            return "Yesterday $timeText"
        }

        val ageDays = ((nowEpochMs - timestampEpochMs) / 86_400_000L)
        if (ageDays in 0L..6L) {
            val weekday = SimpleDateFormat("EEE", locale).format(date)
            return "$weekday $timeText"
        }

        val monthDay = SimpleDateFormat("MMM d", locale).format(date)
        return "$monthDay, $timeText"
    }

    fun clampPagerIndex(index: Int, pageCount: Int): Int {
        if (pageCount <= 0) return 0
        return index.coerceIn(0, pageCount - 1)
    }

    fun clampStackIndex(index: Int, count: Int): Int = clampPagerIndex(index, count)

    fun cycleStackIndex(currentIndex: Int, delta: Int, count: Int): Int {
        if (count <= 0) return 0
        val clamped = clampStackIndex(currentIndex, count)
        val mod = ((clamped + delta) % count + count) % count
        return mod
    }

    /**
     * Returns attachment indices ordered **back-to-front** so the active front card draws last.
     * Safely clamps [activeIndex] when [count] shrinks.
     */
    fun orderedStackLayers(
        count: Int,
        activeIndex: Int,
        maxLayers: Int = MAX_STACK_LAYERS,
    ): List<Pair<Int, Int>> {
        if (count <= 0 || maxLayers <= 0) return emptyList()
        val safeActive = clampStackIndex(activeIndex, count)
        val visibleCount = min(count, maxLayers)
        // Return pairs of (layerDepth, attachmentIndex) where layerDepth=0 is the frontmost card.
        return (visibleCount - 1 downTo 0).map { layerDepth ->
            val attachmentIdx = (safeActive + layerDepth) % count
            layerDepth to attachmentIdx
        }
    }

    fun stackFanAngleDegrees(layerIndex: Int, reducedMotion: Boolean): Float {
        if (reducedMotion || layerIndex <= 0) return 0f
        return STACK_FAN_ANGLES_DEGREES.getOrElse(layerIndex) {
            if (layerIndex % 2 == 1) -3.5f else 3.5f
        }
    }

    fun stackLayerOffsetDp(layerIndex: Int, reducedMotion: Boolean): Pair<Float, Float> {
        if (layerIndex <= 0) return 0f to 0f
        if (reducedMotion) {
            return (layerIndex * 4f) to (layerIndex * 3f)
        }
        return STACK_LAYER_OFFSETS_DP.getOrElse(layerIndex) {
            (layerIndex * 4f) to (layerIndex * 3f)
        }
    }

    fun stackLayerScale(layerIndex: Int): Float {
        if (layerIndex <= 0) return 1.0f
        return STACK_LAYER_SCALES.getOrElse(layerIndex) {
            max(0.84f, 1.0f - layerIndex * 0.04f)
        }
    }

    fun normalizeMimeType(rawMime: String?): String? {
        if (rawMime.isNullOrBlank()) return null
        return rawMime.substringBefore(';').trim().lowercase(Locale.US).ifEmpty { null }
    }

    fun isAllowedPasteMimeType(rawMime: String?): Boolean {
        val normalized = normalizeMimeType(rawMime) ?: return false
        return normalized in ALLOWED_PASTE_MIME_TYPES
    }

    /**
     * Validates pasted clipboard URI scheme and MIME type per Issue #511 security rules:
     * - Only `content://` URIs are accepted (rejects `file://`, `http://`, `javascript:`, etc.).
     * - Only raster MIME types (`image/png`, `image/jpeg`, `image/webp`, `image/gif`) are allowed;
     *   SVG, HTML, unknown/null MIME types are rejected.
     */
    fun classifyPasteContent(scheme: String?, rawMime: String?): PasteClassification {
        val normalizedScheme = scheme?.trim()?.lowercase(Locale.US)
        if (normalizedScheme != "content") {
            return PasteClassification.REJECT_SCHEME
        }
        if (!isAllowedPasteMimeType(rawMime)) {
            return PasteClassification.REJECT_UNSUPPORTED_MIME
        }
        return PasteClassification.ALLOW_IMAGE
    }

    /**
     * Maps [OriginalDownloadState] to its visual overlay badge.
     * Critically, [OriginalDownloadState.Idle] (including LRU eviction) and
     * [OriginalDownloadState.Expired] return [OriginalBadgeKind.NONE] so evicted thumbnails never
     * spin and expired cards never display a Retry pill.
     */
    fun resolveOriginalBadge(state: OriginalDownloadState): OriginalBadgeKind = when (state) {
        is OriginalDownloadState.Idle -> OriginalBadgeKind.NONE
        is OriginalDownloadState.Ready -> OriginalBadgeKind.NONE
        is OriginalDownloadState.Downloading -> OriginalBadgeKind.DOWNLOADING
        is OriginalDownloadState.Failed -> OriginalBadgeKind.RETRY
        is OriginalDownloadState.Expired -> OriginalBadgeKind.NONE
    }

    /**
     * Maps tapping an image card/tile to its gated action.
     */
    fun resolveOriginalTapAction(state: OriginalDownloadState): OriginalActionDecision = when (state) {
        is OriginalDownloadState.Ready -> OriginalActionDecision.OPEN_GALLERY
        is OriginalDownloadState.Downloading -> OriginalActionDecision.IGNORE_DOWNLOADING
        is OriginalDownloadState.Idle -> OriginalActionDecision.ENQUEUE_ORIGINAL
        is OriginalDownloadState.Failed -> OriginalActionDecision.RETRY_ORIGINAL
        is OriginalDownloadState.Expired -> OriginalActionDecision.BLOCKED_EXPIRED
    }

    fun canOpenOriginalViewer(state: OriginalDownloadState): Boolean =
        state is OriginalDownloadState.Ready

    /**
     * Builds the fullscreen gallery payload once the active attachment is [OriginalDownloadState.Ready].
     * Already-cached sibling images are included immediately in their original order without
     * blocking on unready (`Idle`, `Downloading`, `Failed`) siblings. Returns `null` when the
     * active attachment itself is not yet ready.
     */
    fun resolveGalleryOpenPayload(
        attachmentIds: List<String>,
        activeIndex: Int,
        statesById: Map<String, OriginalDownloadState>,
    ): GalleryOpenPayload? {
        if (attachmentIds.isEmpty()) return null
        val safeActive = clampStackIndex(activeIndex, attachmentIds.size)
        val activeId = attachmentIds[safeActive]
        val activeState = statesById[activeId] ?: OriginalDownloadState.Idle
        if (activeState !is OriginalDownloadState.Ready) return null

        val readyIds = mutableListOf<String>()
        val readyFiles = LinkedHashMap<String, File>()
        var adjustedIndex = 0
        for (id in attachmentIds) {
            val st = statesById[id]
            if (st is OriginalDownloadState.Ready) {
                if (id == activeId) {
                    adjustedIndex = readyIds.size
                }
                readyIds.add(id)
                readyFiles[id] = st.file
            }
        }
        if (readyIds.isEmpty()) return null
        return GalleryOpenPayload(
            attachmentIds = readyIds,
            initialIndex = adjustedIndex.coerceIn(0, readyIds.lastIndex),
            readyFilesById = readyFiles,
        )
    }

    /**
     * Collects deduplicated attachment IDs ordered newest-first (by descending message timestamp/seq)
     * for eager `.original` pre-downloading.
     */
    fun collectNewestFirstAttachmentIds(
        messagesWithOrderKey: List<Pair<Long, List<String>>>,
    ): List<String> {
        val seen = LinkedHashSet<String>()
        val sorted = messagesWithOrderKey
            .withIndex()
            .sortedWith(
                compareByDescending<IndexedValue<Pair<Long, List<String>>>> { it.value.first }
                    .thenByDescending { it.index },
            )
        for (entry in sorted) {
            for (rawId in entry.value.second) {
                val id = rawId.trim()
                if (id.isNotEmpty()) {
                    seen.add(id)
                }
            }
        }
        return seen.toList()
    }

    fun originalAccessibilitySuffix(state: OriginalDownloadState): String = when (state) {
        is OriginalDownloadState.Downloading -> "Downloading full-resolution image"
        is OriginalDownloadState.Failed -> "Full-resolution download failed. Activate to retry download"
        is OriginalDownloadState.Idle -> "Full-resolution image not yet downloaded. Activate to download"
        is OriginalDownloadState.Ready -> "Double-tap to open fullscreen viewer"
        is OriginalDownloadState.Expired -> "Media expired"
    }

    fun shouldShowHdrBadge(
        metadata: AttachmentResponse?,
        isExpired: Boolean,
    ): Boolean = !isExpired && metadata?.isHdrImage == true

    fun shouldShowLiveBadge(
        metadata: AttachmentResponse?,
        isExpired: Boolean,
    ): Boolean = !isExpired && metadata?.isLivePhoto == true

    fun shouldEnableHdrDisplay(
        sdkInt: Int,
        isHdrAttachment: Boolean,
        hasGainmap: Boolean,
        displaySupportsHdr: Boolean = true,
    ): Boolean = sdkInt >= 34 && isHdrAttachment && hasGainmap && displaySupportsHdr

    fun expiredMediaTitle(isChinese: Boolean): String =
        if (isChinese) "图片已过期" else "Media expired"

    fun formatRetentionLabel(
        attachmentRetentionSeconds: Long?,
        isChinese: Boolean,
    ): String? {
        val seconds = attachmentRetentionSeconds?.takeIf { it >= 3_600L } ?: return null
        val days = seconds / 86_400L
        return if (days >= 1L) {
            if (isChinese) "保留期：$days 天" else "Retention: ${days}d"
        } else {
            val hours = seconds / 3_600L
            if (isChinese) "保留期：$hours 小时" else "Retention: ${hours}h"
        }
    }

    fun liveAudioToggleContentDescription(
        isMuted: Boolean,
        isChinese: Boolean,
    ): String = when {
        isMuted && isChinese -> "取消静音实况照片"
        isMuted -> "Unmute Live Photo"
        isChinese -> "静音实况照片"
        else -> "Mute Live Photo"
    }

    const val STACK_DRAG_CLAMP_PX: Float = 220f
    const val STACK_FLICK_MIN_DISTANCE_RATIO: Float = 0.5f
    const val STACK_FLICK_MIN_VELOCITY_PX_PER_SEC: Float = 600f
    const val QUICK_LOOK_MAX_SCREEN_FRACTION: Float = 0.78f
    const val QUICK_LOOK_MAX_DECODE_DIMENSION_PX: Int = 2048

    /**
     * Synchronously accumulates horizontal Photo Stack drag deltas without async `Animatable` lag.
     */
    fun accumulatePhotoStackDrag(
        currentAccumPx: Float,
        deltaPx: Float,
        maxClampPx: Float = STACK_DRAG_CLAMP_PX,
    ): Float {
        val safeClamp = maxClampPx.coerceAtLeast(1f)
        val safeCurrent = if (currentAccumPx.isFinite()) currentAccumPx else 0f
        if (!deltaPx.isFinite()) return safeCurrent.coerceIn(-safeClamp, safeClamp)
        return (safeCurrent + deltaPx).coerceIn(-safeClamp, safeClamp)
    }

    /**
     * Evaluates card cycle commit from synchronous [accumDxPx] and optional fling velocity:
     * returns `+1` (next / swipe left), `-1` (prev / swipe right), or `0` (snap back).
     */
    fun resolvePhotoStackSwipeDelta(
        accumDxPx: Float,
        thresholdPx: Float,
        velocityXPxPerSec: Float = 0f,
        minFlickVelocityPxPerSec: Float = STACK_FLICK_MIN_VELOCITY_PX_PER_SEC,
    ): Int {
        if (!accumDxPx.isFinite()) return 0
        val safeThreshold = thresholdPx.coerceAtLeast(1f)
        if (abs(accumDxPx) >= safeThreshold) {
            return if (accumDxPx < 0f) 1 else -1
        }
        if (velocityXPxPerSec.isFinite() &&
            abs(velocityXPxPerSec) >= minFlickVelocityPxPerSec &&
            abs(accumDxPx) >= safeThreshold * STACK_FLICK_MIN_DISTANCE_RATIO &&
            accumDxPx * velocityXPxPerSec > 0f
        ) {
            return if (velocityXPxPerSec < 0f) 1 else -1
        }
        return 0
    }

    /**
     * Single-image tail condition matching Apple `MessagesView.swift:1542` (`body.isEmpty && showsTail`).
     */
    fun effectiveShowsSingleImageTail(
        messageBodyIsBlank: Boolean,
        showsTail: Boolean,
    ): Boolean = messageBodyIsBlank && showsTail

    /**
     * Averages the top half and bottom half of an ARGB pixel patch (`<= 16x16`), weighting RGB by
     * alpha so semi-transparent edges blend cleanly. Returns `null` for invalid or fully transparent input.
     */
    fun averageCornerPatchArgb(
        pixelsArgb: IntArray,
        width: Int,
        height: Int,
    ): SampledTailGradientColors? {
        if (width <= 0 || height <= 0 || pixelsArgb.isEmpty()) return null
        val required = width.toLong() * height.toLong()
        if (pixelsArgb.size.toLong() < required) return null
        val splitRow = (height / 2).coerceAtLeast(1)
        val topAvg = averagePixelRows(pixelsArgb, width, startRow = 0, endRowExclusive = splitRow)
        val bottomStart = if (height > 1) splitRow else 0
        val bottomAvg = averagePixelRows(pixelsArgb, width, startRow = bottomStart, endRowExclusive = height)
        return if (topAvg != null && bottomAvg != null) {
            SampledTailGradientColors(topArgb = topAvg, bottomArgb = bottomAvg)
        } else {
            null
        }
    }

    private fun averagePixelRows(
        pixelsArgb: IntArray,
        width: Int,
        startRow: Int,
        endRowExclusive: Int,
    ): Int? {
        var sumR = 0L
        var sumG = 0L
        var sumB = 0L
        var sumA = 0L
        var count = 0L
        for (row in startRow until endRowExclusive) {
            val rowOffset = row * width
            for (col in 0 until width) {
                val argb = pixelsArgb[rowOffset + col]
                val a = (argb ushr 24) and 0xFF
                val r = (argb ushr 16) and 0xFF
                val g = (argb ushr 8) and 0xFF
                val b = argb and 0xFF
                sumA += a
                sumR += r * a
                sumG += g * a
                sumB += b * a
                count += 1L
            }
        }
        if (count == 0L || sumA == 0L) return null
        val avgA = (sumA / count).toInt().coerceIn(0, 255)
        val avgR = (sumR / sumA).toInt().coerceIn(0, 255)
        val avgG = (sumG / sumA).toInt().coerceIn(0, 255)
        val avgB = (sumB / sumA).toInt().coerceIn(0, 255)
        return (avgA shl 24) or (avgR shl 16) or (avgG shl 8) or avgB
    }

    /**
     * Computes scroll-edge blur/fade alpha (`0f..1f`): strictly `0f` when empty or exactly at an edge.
     */
    fun computeScrollEdgeAlpha(
        hasContent: Boolean,
        canScroll: Boolean,
        scrollOffsetPx: Float,
        rampPx: Float = 24f,
    ): Float {
        if (!hasContent || !canScroll) return 0f
        if (!scrollOffsetPx.isFinite() || scrollOffsetPx <= 0f) return 0f
        val safeRamp = rampPx.coerceAtLeast(1f)
        return (scrollOffsetPx / safeRamp).coerceIn(0f, 1f)
    }

    /**
     * Computes power-of-two `BitmapFactory.Options.inSampleSize` capping the longest side at [maxDimensionPx].
     */
    fun computeInSampleSize(
        sourceWidth: Int,
        sourceHeight: Int,
        maxDimensionPx: Int = QUICK_LOOK_MAX_DECODE_DIMENSION_PX,
    ): Int {
        if (sourceWidth <= 0 || sourceHeight <= 0 || maxDimensionPx <= 0) return 1
        var sampleSize = 1
        val maxSource = max(sourceWidth, sourceHeight)
        while (maxSource / sampleSize > maxDimensionPx) {
            sampleSize *= 2
        }
        return sampleSize
    }

    /**
     * Computes proportional aspect-fitted Quick Look display size bounded to `<= maxFraction`
     * (default `0.78`) of viewport width/height without upscaling small images past 1x.
     */
    fun computeQuickLookFitBounds(
        sourceWidthPx: Float,
        sourceHeightPx: Float,
        viewportWidthDp: Float,
        viewportHeightDp: Float,
        density: Float = 1f,
        maxFraction: Float = QUICK_LOOK_MAX_SCREEN_FRACTION,
    ): Pair<Float, Float> {
        val safeDensity = if (density.isFinite()) density.coerceAtLeast(0.5f) else 1f
        val safeFraction = if (maxFraction.isFinite()) maxFraction.coerceIn(0.25f, 1f) else QUICK_LOOK_MAX_SCREEN_FRACTION
        val maxW = (viewportWidthDp * safeFraction).coerceAtLeast(1f)
        val maxH = (viewportHeightDp * safeFraction).coerceAtLeast(1f)
        if (!sourceWidthPx.isFinite() || !sourceHeightPx.isFinite() ||
            sourceWidthPx <= 0f || sourceHeightPx <= 0f
        ) {
            return min(640f, maxW) to min(480f, maxH)
        }
        val logicalW = sourceWidthPx / safeDensity
        val logicalH = sourceHeightPx / safeDensity
        val fitScale = min(1f, min(maxW / logicalW, maxH / logicalH))
        return (logicalW * fitScale) to (logicalH * fitScale)
    }
}

/**
 * Custom Compose [Shape] replicating Apple's `IMessageBubbleShape`
 * (`docs/ui-reference/imessage-chat/README.md` §2):
 * - Dynamic grouped corner radii (`18.dp` outer / `5.dp` grouped sender edge)
 * - Smooth curved Bézier tail (`7.dp × 11.dp`) protruding past the sender edge of the bubble body
 * - Full RTL mirroring when `layoutDirection == LayoutDirection.Rtl`
 */
class IMessageBubbleShape(
    val position: IMessageBubblePosition,
    val isOutgoing: Boolean,
    val showsTail: Boolean,
    val outerRadius: Dp = NeoMumbleTokens.IMessageOuterCornerRadius,
    val groupedRadius: Dp = NeoMumbleTokens.IMessageGroupedCornerRadius,
    val tailWidth: Dp = NeoMumbleTokens.IMessageTailWidth,
    val tailHeight: Dp = NeoMumbleTokens.IMessageTailHeight,
) : Shape {
    override fun createOutline(
        size: Size,
        layoutDirection: LayoutDirection,
        density: Density,
    ): Outline {
        val width = size.width.coerceAtLeast(1f)
        val height = size.height.coerceAtLeast(1f)
        val tailW = with(density) { tailWidth.toPx() }.coerceAtMost(width * 0.25f)
        val tailH = with(density) { tailHeight.toPx() }.coerceAtMost(height * 0.7f)
        val outerPx = with(density) { outerRadius.toPx() }
        val groupedPx = with(density) { groupedRadius.toPx() }

        // Reserve tail slot on the sender edge so body edges stay razor-straight across groups.
        val bodyWidth = (width - tailW).coerceAtLeast(1f)
        val maxRadius = min(bodyWidth, height) / 2f

        val logical = IMessageChatPresentation.computeCornerRadii(
            position = position,
            isOutgoing = isOutgoing,
            outerRadiusDp = outerPx,
            groupedRadiusDp = groupedPx,
        )

        // Build physical right-edge (outgoing LTR) bubble first, then mirror if on the left edge.
        val tl = (if (isOutgoing) logical.topStartDp else logical.topEndDp).coerceIn(0f, maxRadius)
        val tr = (if (isOutgoing) logical.topEndDp else logical.topStartDp).coerceIn(0f, maxRadius)
        val bl = (if (isOutgoing) logical.bottomStartDp else logical.bottomEndDp).coerceIn(0f, maxRadius)
        val br = (if (isOutgoing) logical.bottomEndDp else logical.bottomStartDp).coerceIn(0f, maxRadius)

        val minX = 0f
        val maxX = bodyWidth
        val minY = 0f
        val maxY = height

        val path = Path().apply {
            // Start at top edge after top-left corner.
            moveTo(minX + tl, minY)
            // Top edge to top-right corner.
            lineTo(maxX - tr, minY)
            if (tr > 0f) {
                arcTo(
                    rect = Rect(maxX - 2f * tr, minY, maxX, minY + 2f * tr),
                    startAngleDegrees = -90f,
                    sweepAngleDegrees = 90f,
                    forceMoveTo = false,
                )
            }

            if (showsTail) {
                val tailStartY = (maxY - tailH).coerceAtLeast(minY + tr)
                val bottomJoinX = max(minX + bl, maxX - max(br, tailW + with(density) { 7.dp.toPx() }))
                lineTo(maxX, tailStartY)
                // Outer sweep curve to tip.
                cubicTo(
                    maxX, maxY - tailH * 0.42f,
                    maxX + tailW * 0.48f, maxY - tailH * 0.14f,
                    maxX + tailW, maxY - with(density) { 0.5.dp.toPx() },
                )
                // Concave inner return.
                cubicTo(
                    maxX + tailW * 0.48f, maxY + with(density) { 0.35.dp.toPx() },
                    maxX + tailW * 0.04f, maxY - with(density) { 0.85.dp.toPx() },
                    maxX - with(density) { 1.6.dp.toPx() }, maxY - with(density) { 2.6.dp.toPx() },
                )
                // Smooth roll onto bottom baseline.
                cubicTo(
                    maxX - with(density) { 4.2.dp.toPx() }, maxY - with(density) { 0.15.dp.toPx() },
                    bottomJoinX + (maxX - bottomJoinX) * 0.45f, maxY,
                    bottomJoinX, maxY,
                )
            } else {
                lineTo(maxX, maxY - br)
                if (br > 0f) {
                    arcTo(
                        rect = Rect(maxX - 2f * br, maxY - 2f * br, maxX, maxY),
                        startAngleDegrees = 0f,
                        sweepAngleDegrees = 90f,
                        forceMoveTo = false,
                    )
                }
            }

            // Bottom edge to bottom-left corner.
            lineTo(minX + bl, maxY)
            if (bl > 0f) {
                arcTo(
                    rect = Rect(minX, maxY - 2f * bl, minX + 2f * bl, maxY),
                    startAngleDegrees = 90f,
                    sweepAngleDegrees = 90f,
                    forceMoveTo = false,
                )
            }

            // Left edge to top-left corner.
            lineTo(minX, minY + tl)
            if (tl > 0f) {
                arcTo(
                    rect = Rect(minX, minY, minX + 2f * tl, minY + 2f * tl),
                    startAngleDegrees = 180f,
                    sweepAngleDegrees = 90f,
                    forceMoveTo = false,
                )
            }
            close()
        }

        // Physical side of tail: right for outgoing in LTR (and incoming in RTL); left otherwise.
        val tailOnRight = if (layoutDirection == LayoutDirection.Rtl) !isOutgoing else isOutgoing
        if (!tailOnRight) {
            val mirror = Matrix().apply {
                translate(x = width, y = 0f)
                scale(x = -1f, y = 1f)
            }
            path.transform(mirror)
        }

        return Outline.Generic(path)
    }
}
