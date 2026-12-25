package com.mumbo.feature.channels

import com.mumbo.feature.channels.ui.BubbleCornerRadii
import com.mumbo.feature.channels.ui.ChatGroupingEntry
import com.mumbo.feature.channels.ui.IMessageBubblePosition
import com.mumbo.feature.channels.ui.IMessageChatPresentation
import com.mumbo.feature.channels.ui.PasteClassification
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test
import java.util.Calendar
import java.util.Locale
import kotlin.math.abs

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
    fun cornerRadiiMatchAppleMatrix() {
        assertEquals(
            BubbleCornerRadii(18f, 18f, 18f, 18f),
            IMessageChatPresentation.computeCornerRadii(IMessageBubblePosition.SINGLE, isOutgoing = true),
        )
        assertEquals(
            BubbleCornerRadii(18f, 18f, 18f, 5f),
            IMessageChatPresentation.computeCornerRadii(IMessageBubblePosition.FIRST, isOutgoing = true),
        )
        assertEquals(
            BubbleCornerRadii(18f, 5f, 18f, 5f),
            IMessageChatPresentation.computeCornerRadii(IMessageBubblePosition.MIDDLE, isOutgoing = true),
        )
        assertEquals(
            BubbleCornerRadii(18f, 5f, 18f, 18f),
            IMessageChatPresentation.computeCornerRadii(IMessageBubblePosition.LAST, isOutgoing = true),
        )
        assertEquals(
            BubbleCornerRadii(18f, 18f, 5f, 18f),
            IMessageChatPresentation.computeCornerRadii(IMessageBubblePosition.FIRST, isOutgoing = false),
        )
        assertEquals(
            BubbleCornerRadii(5f, 18f, 5f, 18f),
            IMessageChatPresentation.computeCornerRadii(IMessageBubblePosition.MIDDLE, isOutgoing = false),
        )
        assertEquals(
            BubbleCornerRadii(5f, 18f, 18f, 18f),
            IMessageChatPresentation.computeCornerRadii(IMessageBubblePosition.LAST, isOutgoing = false),
        )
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
}
