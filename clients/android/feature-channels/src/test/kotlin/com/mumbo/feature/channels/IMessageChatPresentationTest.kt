package com.mumbo.feature.channels

import com.mumbo.core.network.OriginalDownloadState
import com.mumbo.feature.channels.ui.BubbleCornerRadii
import com.mumbo.feature.channels.ui.ChatGroupingEntry
import com.mumbo.feature.channels.ui.GalleryOpenPayload
import com.mumbo.feature.channels.ui.IMessageBubblePosition
import com.mumbo.feature.channels.ui.IMessageChatPresentation
import com.mumbo.feature.channels.ui.OriginalActionDecision
import com.mumbo.feature.channels.ui.OriginalBadgeKind
import com.mumbo.feature.channels.ui.PasteClassification
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test
import java.io.File
import java.util.Calendar
import java.util.Locale
import kotlin.math.abs
import kotlin.math.pow

class IMessageChatPresentationTest {

    @Test
    fun bubblePositionGroupsConsecutiveSameSenderMessages() {
        val base = 1_766_600_000_000L
        val entries = listOf(
            ChatGroupingEntry("1", "maya", isSystem = false, timestampEpochMs = base),
            ChatGroupingEntry("2", "maya", isSystem = false, timestampEpochMs = base + 30_000L),
            ChatGroupingEntry("3", "maya", isSystem = false, timestampEpochMs = base + 60_000L),
            ChatGroupingEntry("4", "alex", isSystem = false, timestampEpochMs = base + 90_000L),
            ChatGroupingEntry("5", "sys", isSystem = true, timestampEpochMs = base + 120_000L),
            ChatGroupingEntry("6", "alex", isSystem = false, timestampEpochMs = base + 150_000L),
        )

        assertEquals(IMessageBubblePosition.FIRST, IMessageChatPresentation.computeBubblePosition(0, entries))
        assertEquals(IMessageBubblePosition.MIDDLE, IMessageChatPresentation.computeBubblePosition(1, entries))
        assertEquals(IMessageBubblePosition.LAST, IMessageChatPresentation.computeBubblePosition(2, entries))
        assertEquals(IMessageBubblePosition.SINGLE, IMessageChatPresentation.computeBubblePosition(3, entries))
        assertEquals(IMessageBubblePosition.SINGLE, IMessageChatPresentation.computeBubblePosition(4, entries))
        assertEquals(IMessageBubblePosition.SINGLE, IMessageChatPresentation.computeBubblePosition(5, entries))
    }

    @Test
    fun timeGapAndSystemBreaksBubbleGroupAndShowsSeparator() {
        val base = 1_766_600_000_000L
        val entries = listOf(
            ChatGroupingEntry("1", "maya", isSystem = false, timestampEpochMs = base),
            ChatGroupingEntry(
                "2",
                "maya",
                isSystem = false,
                timestampEpochMs = base + IMessageChatPresentation.TIMESTAMP_GAP_MS,
            ),
        )

        assertTrue(IMessageChatPresentation.shouldShowTimeSeparator(null, entries[0]))
        assertTrue(IMessageChatPresentation.shouldShowTimeSeparator(entries[0], entries[1]))
        assertEquals(IMessageBubblePosition.SINGLE, IMessageChatPresentation.computeBubblePosition(0, entries))
        assertEquals(IMessageBubblePosition.SINGLE, IMessageChatPresentation.computeBubblePosition(1, entries))
    }

    @Test
    fun tailSuppressedWhenMessageHasAttachments() {
        assertTrue(IMessageChatPresentation.effectiveShowsTail(IMessageBubblePosition.SINGLE, false))
        assertTrue(IMessageChatPresentation.effectiveShowsTail(IMessageBubblePosition.LAST, false))
        assertFalse(IMessageChatPresentation.effectiveShowsTail(IMessageBubblePosition.FIRST, false))
        assertFalse(IMessageChatPresentation.effectiveShowsTail(IMessageBubblePosition.MIDDLE, false))
        assertFalse(IMessageChatPresentation.effectiveShowsTail(IMessageBubblePosition.SINGLE, true))
        assertFalse(IMessageChatPresentation.effectiveShowsTail(IMessageBubblePosition.LAST, true))
    }

    @Test
    fun cornerRadiiAreUniformAcrossAllFourCorners() {
        val expected = BubbleCornerRadii(18f, 18f, 18f, 18f)
        for (position in IMessageBubblePosition.entries) {
            assertEquals(
                "Outgoing $position must have uniform 18dp corners",
                expected,
                IMessageChatPresentation.computeCornerRadii(position, isOutgoing = true),
            )
            assertEquals(
                "Incoming $position must have uniform 18dp corners",
                expected,
                IMessageChatPresentation.computeCornerRadii(position, isOutgoing = false),
            )
        }
    }

    @Test
    fun formatTimeSeparatorHandlesTodayAndYesterday() {
        val nowCal = Calendar.getInstance().apply {
            set(2026, Calendar.DECEMBER, 25, 14, 30, 0)
            set(Calendar.MILLISECOND, 0)
        }
        val todayCal = Calendar.getInstance().apply {
            timeInMillis = nowCal.timeInMillis
            set(Calendar.HOUR_OF_DAY, 9)
            set(Calendar.MINUTE, 15)
        }
        val yesterdayCal = Calendar.getInstance().apply {
            timeInMillis = nowCal.timeInMillis
            add(Calendar.DAY_OF_YEAR, -1)
            set(Calendar.HOUR_OF_DAY, 21)
            set(Calendar.MINUTE, 45)
        }

        assertEquals(
            "Today 09:15",
            IMessageChatPresentation.formatTimeSeparatorLabel(
                timestampEpochMs = todayCal.timeInMillis,
                fallbackTimeLabel = "09:15",
                nowEpochMs = nowCal.timeInMillis,
                locale = Locale.US,
            ),
        )
        assertEquals(
            "Yesterday 21:45",
            IMessageChatPresentation.formatTimeSeparatorLabel(
                timestampEpochMs = yesterdayCal.timeInMillis,
                fallbackTimeLabel = "21:45",
                nowEpochMs = nowCal.timeInMillis,
                locale = Locale.US,
            ),
        )
        assertEquals(
            "01:52",
            IMessageChatPresentation.formatTimeSeparatorLabel(
                timestampEpochMs = 0L,
                fallbackTimeLabel = "01:52",
                nowEpochMs = nowCal.timeInMillis,
                locale = Locale.US,
            ),
        )
    }

    @Test
    fun photoStackAnglesAlternateAndFlattenUnderReducedMotion() {
        assertEquals(0f, IMessageChatPresentation.stackFanAngleDegrees(0, reducedMotion = false), 0.001f)
        val a1 = IMessageChatPresentation.stackFanAngleDegrees(1, reducedMotion = false)
        val a2 = IMessageChatPresentation.stackFanAngleDegrees(2, reducedMotion = false)
        val a3 = IMessageChatPresentation.stackFanAngleDegrees(3, reducedMotion = false)

        assertTrue(abs(a1) in 3f..6f)
        assertTrue(abs(a2) in 3f..6f)
        assertTrue(abs(a3) in 3f..6f)
        assertTrue(a1 * a2 < 0f)
        assertTrue(a2 * a3 < 0f)

        assertEquals(0f, IMessageChatPresentation.stackFanAngleDegrees(1, reducedMotion = true), 0.001f)
        assertEquals(0f, IMessageChatPresentation.stackFanAngleDegrees(2, reducedMotion = true), 0.001f)
        assertEquals(4f to 3f, IMessageChatPresentation.stackLayerOffsetDp(1, reducedMotion = true))
    }

    @Test
    fun photoStackAndPagerClampSafelyOnShrinkingLists() {
        assertEquals(0, IMessageChatPresentation.clampStackIndex(3, count = 0))
        assertEquals(0, IMessageChatPresentation.clampStackIndex(-2, count = 4))
        assertEquals(1, IMessageChatPresentation.clampStackIndex(5, count = 2))
        assertEquals(0, IMessageChatPresentation.clampPagerIndex(4, pageCount = 1))

        assertEquals(0, IMessageChatPresentation.cycleStackIndex(2, delta = 1, count = 3))
        assertEquals(2, IMessageChatPresentation.cycleStackIndex(0, delta = -1, count = 3))
        assertEquals(0, IMessageChatPresentation.cycleStackIndex(1, delta = 1, count = 0))

        // Shrinking from 4 images (active=3) down to 2 clamps active to 1 and orders back-to-front.
        val layers = IMessageChatPresentation.orderedStackLayers(count = 2, activeIndex = 3, maxLayers = 4)
        assertEquals(listOf(1 to 0, 0 to 1), layers)
        assertTrue(IMessageChatPresentation.orderedStackLayers(count = 0, activeIndex = 2).isEmpty())
    }

    @Test
    fun pasteContentClassificationEnforcesSchemeAndMimeAllowlist() {
        assertEquals(
            PasteClassification.ALLOW_IMAGE,
            IMessageChatPresentation.classifyPasteContent("content", "image/png"),
        )
        assertEquals(
            PasteClassification.ALLOW_IMAGE,
            IMessageChatPresentation.classifyPasteContent("CONTENT", "IMAGE/JPEG; charset=utf-8"),
        )
        assertEquals(
            PasteClassification.ALLOW_IMAGE,
            IMessageChatPresentation.classifyPasteContent("content", "image/webp"),
        )
        assertEquals(
            PasteClassification.ALLOW_IMAGE,
            IMessageChatPresentation.classifyPasteContent("content", "image/gif"),
        )
        assertEquals(
            PasteClassification.REJECT_UNSUPPORTED_MIME,
            IMessageChatPresentation.classifyPasteContent("content", "image/svg+xml"),
        )
        assertEquals(
            PasteClassification.REJECT_UNSUPPORTED_MIME,
            IMessageChatPresentation.classifyPasteContent("content", "text/html"),
        )
        assertEquals(
            PasteClassification.REJECT_UNSUPPORTED_MIME,
            IMessageChatPresentation.classifyPasteContent("content", null),
        )
        assertEquals(
            PasteClassification.REJECT_SCHEME,
            IMessageChatPresentation.classifyPasteContent("file", "image/png"),
        )
        assertEquals(
            PasteClassification.REJECT_SCHEME,
            IMessageChatPresentation.classifyPasteContent("javascript", "image/png"),
        )
        assertEquals(
            PasteClassification.REJECT_SCHEME,
            IMessageChatPresentation.classifyPasteContent(null, "image/png"),
        )
    }

    @Test
    fun originalBadgeAndTapGatingDistinguishIdleDownloadingReadyAndFailed() {
        val dummyFile = File("/tmp/dummy_ready.jpg")
        val idle = OriginalDownloadState.Idle
        val downloading = OriginalDownloadState.Downloading
        val ready = OriginalDownloadState.Ready(dummyFile)
        val failed = OriginalDownloadState.Failed("Request timed out")

        // Critical: Idle (including LRU eviction) emits NO perpetual spinner!
        assertEquals(OriginalBadgeKind.NONE, IMessageChatPresentation.resolveOriginalBadge(idle))
        assertEquals(OriginalBadgeKind.DOWNLOADING, IMessageChatPresentation.resolveOriginalBadge(downloading))
        assertEquals(OriginalBadgeKind.NONE, IMessageChatPresentation.resolveOriginalBadge(ready))
        assertEquals(OriginalBadgeKind.RETRY, IMessageChatPresentation.resolveOriginalBadge(failed))

        assertEquals(OriginalActionDecision.ENQUEUE_ORIGINAL, IMessageChatPresentation.resolveOriginalTapAction(idle))
        assertEquals(OriginalActionDecision.IGNORE_DOWNLOADING, IMessageChatPresentation.resolveOriginalTapAction(downloading))
        assertEquals(OriginalActionDecision.OPEN_GALLERY, IMessageChatPresentation.resolveOriginalTapAction(ready))
        assertEquals(OriginalActionDecision.RETRY_ORIGINAL, IMessageChatPresentation.resolveOriginalTapAction(failed))

        assertFalse(IMessageChatPresentation.canOpenOriginalViewer(idle))
        assertFalse(IMessageChatPresentation.canOpenOriginalViewer(downloading))
        assertTrue(IMessageChatPresentation.canOpenOriginalViewer(ready))
        assertFalse(IMessageChatPresentation.canOpenOriginalViewer(failed))

        assertTrue(IMessageChatPresentation.originalAccessibilitySuffix(downloading).contains("Downloading"))
        assertTrue(IMessageChatPresentation.originalAccessibilitySuffix(failed).contains("retry"))
    }

    @Test
    fun galleryOpenPayloadIncludesReadySiblingsWithoutBlockingOnUnready() {
        val f1 = File("/tmp/att1.bin")
        val f3 = File("/tmp/att3.bin")
        val f4 = File("/tmp/att4.bin")
        val ids = listOf("att_1", "att_2", "att_3", "att_4")
        val states = mapOf(
            "att_1" to OriginalDownloadState.Ready(f1),
            "att_2" to OriginalDownloadState.Downloading,
            "att_3" to OriginalDownloadState.Ready(f3),
            "att_4" to OriginalDownloadState.Failed("Download failed"),
        )

        // Blocked when active image is Downloading, Failed, or Idle.
        assertNull(IMessageChatPresentation.resolveGalleryOpenPayload(ids, activeIndex = 1, statesById = states))
        assertNull(IMessageChatPresentation.resolveGalleryOpenPayload(ids, activeIndex = 3, statesById = states))
        assertNull(IMessageChatPresentation.resolveGalleryOpenPayload(emptyList(), activeIndex = 0, statesById = states))
        assertNull(
            IMessageChatPresentation.resolveGalleryOpenPayload(
                ids,
                activeIndex = 0,
                statesById = mapOf("att_1" to OriginalDownloadState.Idle),
            ),
        )

        // Active image att_3 is Ready: opens immediately with Ready siblings [att_1, att_3], initialIndex = 1.
        val payload = IMessageChatPresentation.resolveGalleryOpenPayload(ids, activeIndex = 2, statesById = states)
        assertEquals(
            GalleryOpenPayload(
                attachmentIds = listOf("att_1", "att_3"),
                initialIndex = 1,
                readyFilesById = mapOf("att_1" to f1, "att_3" to f3),
            ),
            payload,
        )

        // Adding att_4 Ready shifts nothing ahead of att_3.
        val statesWith4 = states + ("att_4" to OriginalDownloadState.Ready(f4))
        val payload2 = IMessageChatPresentation.resolveGalleryOpenPayload(ids, activeIndex = 3, statesById = statesWith4)
        assertEquals(listOf("att_1", "att_3", "att_4"), payload2?.attachmentIds)
        assertEquals(2, payload2?.initialIndex)
    }

    @Test
    fun collectNewestFirstAttachmentIdsOrdersDescendingAndDeduplicates() {
        val now = System.currentTimeMillis()
        val messages = listOf(
            (now - 60_000L) to listOf("old_1", "shared"),
            now to listOf("new_1", "new_2", "   "),
            (now - 30_000L) to listOf("mid_1", "shared", "new_1"),
        )
        assertEquals(
            listOf("new_1", "new_2", "mid_1", "shared", "old_1"),
            IMessageChatPresentation.collectNewestFirstAttachmentIds(messages),
        )
    }

    @Test
    fun retryBadgeColorMeetsWcagAaContrastAgainstWhiteTextOverLightAndDarkBackdrops() {
        // Matches NeoMumblePalette.imessageRetryBadgeBg: Color(0xFFB71C1C).copy(alpha = 0.88f)
        val fgLum = relativeLuminance(255.0, 255.0, 255.0)
        val overWhite = compositeOver(0xB7, 0x1C, 0x1C, alpha = 0.88, bgR = 255, bgG = 255, bgB = 255)
        val overBlack = compositeOver(0xB7, 0x1C, 0x1C, alpha = 0.88, bgR = 0, bgG = 0, bgB = 0)
        assertTrue(
            "Retry pill contrast over white must be >= 4.5:1, was ${contrastRatio(fgLum, overWhite)}",
            contrastRatio(fgLum, overWhite) >= 4.5,
        )
        assertTrue(
            "Retry pill contrast over black must be >= 4.5:1, was ${contrastRatio(fgLum, overBlack)}",
            contrastRatio(fgLum, overBlack) >= 4.5,
        )
    }

    private fun srgbChannelToLinear(channel: Double): Double {
        val c = (channel / 255.0).coerceIn(0.0, 1.0)
        return if (c <= 0.04045) c / 12.92 else ((c + 0.055) / 1.055).pow(2.4)
    }

    private fun relativeLuminance(r: Double, g: Double, b: Double): Double =
        0.2126 * srgbChannelToLinear(r) +
            0.7152 * srgbChannelToLinear(g) +
            0.0722 * srgbChannelToLinear(b)

    private fun compositeOver(
        fgR: Int,
        fgG: Int,
        fgB: Int,
        alpha: Double,
        bgR: Int,
        bgG: Int,
        bgB: Int,
    ): Double = relativeLuminance(
        fgR * alpha + bgR * (1.0 - alpha),
        fgG * alpha + bgG * (1.0 - alpha),
        fgB * alpha + bgB * (1.0 - alpha),
    )

    private fun contrastRatio(l1: Double, l2: Double): Double {
        val lighter = maxOf(l1, l2)
        val darker = minOf(l1, l2)
        return (lighter + 0.05) / (darker + 0.05)
    }
}
