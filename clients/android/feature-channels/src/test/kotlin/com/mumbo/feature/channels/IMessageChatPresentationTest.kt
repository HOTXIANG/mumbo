package com.mumbo.feature.channels

import com.mumbo.core.network.AttachmentResponse
import com.mumbo.core.network.OriginalDownloadState
import com.mumbo.feature.channels.ui.BubbleCornerRadii
import com.mumbo.feature.channels.ui.ChatGroupingEntry
import com.mumbo.feature.channels.ui.GalleryOpenPayload
import com.mumbo.feature.channels.ui.IMessageBubblePosition
import com.mumbo.feature.channels.ui.IMessageChatPresentation
import com.mumbo.feature.channels.ui.LivePhotoAudioPolicy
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
    fun imageAboveTextLeavesTheTailToTheTextBubble() {
        for (position in IMessageBubblePosition.entries) {
            val endsGroup = position == IMessageBubblePosition.SINGLE || position == IMessageBubblePosition.LAST
            val showsTail = IMessageChatPresentation.effectiveShowsTail(position)
            assertEquals(endsGroup, showsTail)
            assertFalse(IMessageChatPresentation.effectiveShowsSingleImageTail(messageBodyIsBlank = false, showsTail))
            assertEquals(
                endsGroup,
                IMessageChatPresentation.effectiveShowsSingleImageTail(messageBodyIsBlank = true, showsTail),
            )
        }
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

    @Test
    fun hdrAndLiveBadgesShowOnlyWhenPresentAndNotExpired() {
        val plain = AttachmentResponse(
            id = "att_0123456789abcdef0123456789abcdef",
            mimeType = "image/jpeg",
            width = 1280,
            height = 960,
            sizeBytes = 1024L,
            url = "/api/v1/attachments/att_0123456789abcdef0123456789abcdef?variant=original",
            thumbUrl = "/api/v1/attachments/att_0123456789abcdef0123456789abcdef?variant=thumb",
            createdAt = "2026-12-25T00:00:00Z",
        )
        val hdrLive = plain.copy(
            isHdr = true,
            hdrFormat = "gain_map_jpeg",
            mediaKind = "live_photo",
            liveVideoUrl = "/api/v1/attachments/att_0123456789abcdef0123456789abcdef?variant=live_video",
        )

        assertFalse(IMessageChatPresentation.shouldShowHdrBadge(null, isExpired = false))
        assertFalse(IMessageChatPresentation.shouldShowHdrBadge(plain, isExpired = false))
        assertTrue(IMessageChatPresentation.shouldShowHdrBadge(hdrLive, isExpired = false))
        assertFalse(IMessageChatPresentation.shouldShowHdrBadge(hdrLive, isExpired = true))

        assertFalse(IMessageChatPresentation.shouldShowLiveBadge(null, isExpired = false))
        assertFalse(IMessageChatPresentation.shouldShowLiveBadge(plain, isExpired = false))
        assertTrue(IMessageChatPresentation.shouldShowLiveBadge(hdrLive, isExpired = false))
        assertFalse(IMessageChatPresentation.shouldShowLiveBadge(hdrLive, isExpired = true))
    }

    @Test
    fun livePhotoAudioPolicyStartsMutedDuringVoiceCallDeafenOrPreviewWithExplicitOverride() {
        // Not in call, not deafened, not preview -> default unmuted.
        assertFalse(LivePhotoAudioPolicy.shouldStartMuted(isInVoiceCall = false, isDeafened = false))
        // Active voice call -> muted.
        assertTrue(LivePhotoAudioPolicy.shouldStartMuted(isInVoiceCall = true, isDeafened = false))
        // Deafened -> muted.
        assertTrue(LivePhotoAudioPolicy.shouldStartMuted(isInVoiceCall = false, isDeafened = true))
        // Preview -> muted.
        assertTrue(LivePhotoAudioPolicy.shouldStartMuted(isInVoiceCall = false, isDeafened = false, isPreview = true))

        // Explicit user override wins for current playback session.
        assertFalse(
            LivePhotoAudioPolicy.resolveEffectiveMuted(
                isInVoiceCall = true,
                isDeafened = true,
                hasExplicitUserOverride = true,
                explicitMutedValue = false,
            ),
        )
        assertTrue(
            LivePhotoAudioPolicy.resolveEffectiveMuted(
                isInVoiceCall = false,
                isDeafened = false,
                hasExplicitUserOverride = true,
                explicitMutedValue = true,
            ),
        )

        assertEquals(
            "Unmute Live Photo",
            IMessageChatPresentation.liveAudioToggleContentDescription(isMuted = true, isChinese = false),
        )
        assertEquals(
            "Mute Live Photo",
            IMessageChatPresentation.liveAudioToggleContentDescription(isMuted = false, isChinese = false),
        )
        assertEquals(
            "取消静音实况照片",
            IMessageChatPresentation.liveAudioToggleContentDescription(isMuted = true, isChinese = true),
        )
        assertEquals(
            "静音实况照片",
            IMessageChatPresentation.liveAudioToggleContentDescription(isMuted = false, isChinese = true),
        )
    }

    @Test
    fun expiredMediaStateBlocksOpenHidesRetryAndLocalizesLabels() {
        assertEquals(OriginalBadgeKind.NONE, IMessageChatPresentation.resolveOriginalBadge(OriginalDownloadState.Expired))
        assertEquals(
            OriginalActionDecision.BLOCKED_EXPIRED,
            IMessageChatPresentation.resolveOriginalTapAction(OriginalDownloadState.Expired),
        )
        assertFalse(IMessageChatPresentation.canOpenOriginalViewer(OriginalDownloadState.Expired))
        assertEquals("Media expired", IMessageChatPresentation.originalAccessibilitySuffix(OriginalDownloadState.Expired))
        assertEquals("Media expired", IMessageChatPresentation.expiredMediaTitle(isChinese = false))
        assertEquals("图片已过期", IMessageChatPresentation.expiredMediaTitle(isChinese = true))
        assertEquals("Retention: 7d", IMessageChatPresentation.formatRetentionLabel(604_800L, isChinese = false))
        assertEquals("保留期：7 天", IMessageChatPresentation.formatRetentionLabel(604_800L, isChinese = true))
        assertEquals("Retention: 12h", IMessageChatPresentation.formatRetentionLabel(43_200L, isChinese = false))
        assertNull(IMessageChatPresentation.formatRetentionLabel(null, isChinese = false))

        val readyFile = File("/tmp/ready.jpg")
        val ids = listOf("a", "expired", "c")
        val states = mapOf(
            "a" to OriginalDownloadState.Ready(readyFile),
            "expired" to OriginalDownloadState.Expired,
            "c" to OriginalDownloadState.Ready(readyFile),
        )
        assertNull(IMessageChatPresentation.resolveGalleryOpenPayload(ids, activeIndex = 1, statesById = states))
        val payload = IMessageChatPresentation.resolveGalleryOpenPayload(ids, activeIndex = 2, statesById = states)
        assertEquals(listOf("a", "c"), payload?.attachmentIds)
        assertEquals(1, payload?.initialIndex)
    }

    @Test
    fun hdrDisplayGatingFallsBackToSdrBelowApi34OrWithoutGainmap() {
        assertFalse(
            IMessageChatPresentation.shouldEnableHdrDisplay(
                sdkInt = 33,
                isHdrAttachment = true,
                hasGainmap = true,
                displaySupportsHdr = true,
            ),
        )
        assertFalse(
            IMessageChatPresentation.shouldEnableHdrDisplay(
                sdkInt = 24,
                isHdrAttachment = true,
                hasGainmap = true,
                displaySupportsHdr = true,
            ),
        )
        assertFalse(
            IMessageChatPresentation.shouldEnableHdrDisplay(
                sdkInt = 34,
                isHdrAttachment = true,
                hasGainmap = false,
                displaySupportsHdr = true,
            ),
        )
        assertFalse(
            IMessageChatPresentation.shouldEnableHdrDisplay(
                sdkInt = 34,
                isHdrAttachment = false,
                hasGainmap = true,
                displaySupportsHdr = true,
            ),
        )
        assertFalse(
            IMessageChatPresentation.shouldEnableHdrDisplay(
                sdkInt = 34,
                isHdrAttachment = true,
                hasGainmap = true,
                displaySupportsHdr = false,
            ),
        )
        assertTrue(
            IMessageChatPresentation.shouldEnableHdrDisplay(
                sdkInt = 34,
                isHdrAttachment = true,
                hasGainmap = true,
                displaySupportsHdr = true,
            ),
        )
    }

    @Test
    fun expiredAndHdrLiveBadgeTokensMeetWcagAaContrast() {
        val whiteLum = relativeLuminance(255.0, 255.0, 255.0)
        // LIVE/HDR scrim: black @ 0.56 over #FFFFFF => #707070
        val badgeBg = compositeOver(0, 0, 0, alpha = 0.56, bgR = 255, bgG = 255, bgB = 255)
        assertTrue(contrastRatio(whiteLum, badgeBg) >= 4.5)

        // Audio toggle scrim: black @ 0.58 over #FFFFFF => #6B6B6B
        val toggleBg = compositeOver(0, 0, 0, alpha = 0.58, bgR = 255, bgG = 255, bgB = 255)
        assertTrue(contrastRatio(whiteLum, toggleBg) >= 4.5)

        // Expired card Light: #383D47 title / #5C616E caption / #575C69 icon on #F0F2F5
        val lightBg = relativeLuminance(0xF0.toDouble(), 0xF2.toDouble(), 0xF5.toDouble())
        assertTrue(contrastRatio(relativeLuminance(0x38.toDouble(), 0x3D.toDouble(), 0x47.toDouble()), lightBg) >= 4.5)
        assertTrue(contrastRatio(relativeLuminance(0x5C.toDouble(), 0x61.toDouble(), 0x6E.toDouble()), lightBg) >= 4.5)
        assertTrue(contrastRatio(relativeLuminance(0x57.toDouble(), 0x5C.toDouble(), 0x69.toDouble()), lightBg) >= 4.5)

        // Expired card Dark: #DBE0EB title / #ADB5C4 caption / #BDC4D1 icon on #292B30
        val darkBg = relativeLuminance(0x29.toDouble(), 0x2B.toDouble(), 0x30.toDouble())
        assertTrue(contrastRatio(relativeLuminance(0xDB.toDouble(), 0xE0.toDouble(), 0xEB.toDouble()), darkBg) >= 4.5)
        assertTrue(contrastRatio(relativeLuminance(0xAD.toDouble(), 0xB5.toDouble(), 0xC4.toDouble()), darkBg) >= 4.5)
        assertTrue(contrastRatio(relativeLuminance(0xBD.toDouble(), 0xC4.toDouble(), 0xD1.toDouble()), darkBg) >= 4.5)
    }

    @Test
    fun photoStackDragAccumulatorAndFlickCommitMath() {
        var accum = 0f
        // Many rapid small deltas must accumulate cleanly without losing increments.
        repeat(10) {
            accum = IMessageChatPresentation.accumulatePhotoStackDrag(accum, deltaPx = -6f)
        }
        assertEquals(-60f, accum, 0.001f)
        assertEquals(1, IMessageChatPresentation.resolvePhotoStackSwipeDelta(accum, thresholdPx = 48f))

        // NaN / Infinity deltas are ignored safely; clamping caps at +/-220px.
        assertEquals(-60f, IMessageChatPresentation.accumulatePhotoStackDrag(accum, Float.NaN), 0.001f)
        assertEquals(-60f, IMessageChatPresentation.accumulatePhotoStackDrag(accum, Float.POSITIVE_INFINITY), 0.001f)
        assertEquals(-220f, IMessageChatPresentation.accumulatePhotoStackDrag(-200f, -80f), 0.001f)
        assertEquals(220f, IMessageChatPresentation.accumulatePhotoStackDrag(200f, 80f), 0.001f)

        // Slow short drag snaps back.
        assertEquals(0, IMessageChatPresentation.resolvePhotoStackSwipeDelta(accumDxPx = -20f, thresholdPx = 48f))
        // Right swipe past threshold cycles previous (-1).
        assertEquals(-1, IMessageChatPresentation.resolvePhotoStackSwipeDelta(accumDxPx = 50f, thresholdPx = 48f))
        // Fast flick commits at >= 50% threshold when velocity matches drag direction.
        assertEquals(
            1,
            IMessageChatPresentation.resolvePhotoStackSwipeDelta(
                accumDxPx = -26f,
                thresholdPx = 48f,
                velocityXPxPerSec = -900f,
            ),
        )
        assertEquals(
            -1,
            IMessageChatPresentation.resolvePhotoStackSwipeDelta(
                accumDxPx = 28f,
                thresholdPx = 48f,
                velocityXPxPerSec = 850f,
            ),
        )
        // Opposing velocity does NOT falsely commit.
        assertEquals(
            0,
            IMessageChatPresentation.resolvePhotoStackSwipeDelta(
                accumDxPx = -26f,
                thresholdPx = 48f,
                velocityXPxPerSec = 900f,
            ),
        )
    }

    @Test
    fun cornerColorSamplerAveragesTopAndBottomHalvesAndHandlesInvalidInputs() {
        val topColor = 0xFF102030.toInt()
        val bottomColor = 0xFF405060.toInt()
        val patch = IntArray(4 * 4) { idx ->
            if (idx < 8) topColor else bottomColor
        }
        val sampled = IMessageChatPresentation.averageCornerPatchArgb(patch, width = 4, height = 4)
        assertEquals(topColor, sampled?.topArgb)
        assertEquals(bottomColor, sampled?.bottomArgb)

        // Mixed opaque red + blue averages cleanly to purple.
        val mixed = intArrayOf(
            0xFFFF0000.toInt(), 0xFF0000FF.toInt(),
            0xFFFF0000.toInt(), 0xFF0000FF.toInt(),
        )
        val mixedAvg = IMessageChatPresentation.averageCornerPatchArgb(mixed, width = 2, height = 2)
        assertEquals(0xFF7F007F.toInt(), mixedAvg?.topArgb)
        assertEquals(0xFF7F007F.toInt(), mixedAvg?.bottomArgb)

        // Invalid dimensions, undersized array, or fully transparent pixels return null.
        assertNull(IMessageChatPresentation.averageCornerPatchArgb(IntArray(0), width = 0, height = 0))
        assertNull(IMessageChatPresentation.averageCornerPatchArgb(intArrayOf(topColor), width = 2, height = 2))
        assertNull(IMessageChatPresentation.averageCornerPatchArgb(IntArray(4) { 0x00000000 }, width = 2, height = 2))
    }

    @Test
    fun scrollEdgeAlphaStrictlyZeroAtExactEdgesAndEmptyList() {
        // Empty list or non-scrollable edge must be strictly 0f.
        assertEquals(0f, IMessageChatPresentation.computeScrollEdgeAlpha(hasContent = false, canScroll = true, scrollOffsetPx = 40f), 0f)
        assertEquals(0f, IMessageChatPresentation.computeScrollEdgeAlpha(hasContent = true, canScroll = false, scrollOffsetPx = 40f), 0f)
        assertEquals(0f, IMessageChatPresentation.computeScrollEdgeAlpha(hasContent = true, canScroll = true, scrollOffsetPx = 0f), 0f)
        assertEquals(0f, IMessageChatPresentation.computeScrollEdgeAlpha(hasContent = true, canScroll = true, scrollOffsetPx = -5f), 0f)
        assertEquals(0f, IMessageChatPresentation.computeScrollEdgeAlpha(hasContent = true, canScroll = true, scrollOffsetPx = Float.NaN), 0f)

        // Smooth ramp from 0f -> 1f over rampPx.
        assertEquals(0.5f, IMessageChatPresentation.computeScrollEdgeAlpha(hasContent = true, canScroll = true, scrollOffsetPx = 12f, rampPx = 24f), 0.001f)
        assertEquals(1f, IMessageChatPresentation.computeScrollEdgeAlpha(hasContent = true, canScroll = true, scrollOffsetPx = 48f, rampPx = 24f), 0.001f)
    }

    @Test
    fun quickLookInSampleSizeAndFitBoundsPreventOomAndKeepAspectRatio() {
        assertEquals(1, IMessageChatPresentation.computeInSampleSize(1200, 900, maxDimensionPx = 2048))
        assertEquals(2, IMessageChatPresentation.computeInSampleSize(4096, 3072, maxDimensionPx = 2048))
        assertEquals(4, IMessageChatPresentation.computeInSampleSize(8192, 6144, maxDimensionPx = 2048))
        assertEquals(1, IMessageChatPresentation.computeInSampleSize(0, -10, maxDimensionPx = 2048))

        // Tablet viewport 1200x800dp @ 2x with 4000x3000px photo -> bounded to 78% height = 624dp keeping 4:3.
        val (fitW, fitH) = IMessageChatPresentation.computeQuickLookFitBounds(
            sourceWidthPx = 4000f,
            sourceHeightPx = 3000f,
            viewportWidthDp = 1200f,
            viewportHeightDp = 800f,
            density = 2f,
            maxFraction = 0.78f,
        )
        assertEquals(832f, fitW, 0.5f)
        assertEquals(624f, fitH, 0.5f)

        // Small image never upscaled past 1x.
        val (smallW, smallH) = IMessageChatPresentation.computeQuickLookFitBounds(
            sourceWidthPx = 200f,
            sourceHeightPx = 150f,
            viewportWidthDp = 1200f,
            viewportHeightDp = 800f,
            density = 2f,
        )
        assertEquals(100f, smallW, 0.01f)
        assertEquals(75f, smallH, 0.01f)

        // Unknown dimensions fall back gracefully within viewport fraction.
        val (fbW, fbH) = IMessageChatPresentation.computeQuickLookFitBounds(
            sourceWidthPx = 0f,
            sourceHeightPx = 0f,
            viewportWidthDp = 400f,
            viewportHeightDp = 800f,
            density = 2f,
        )
        assertEquals(312f, fbW, 0.01f)
        assertEquals(480f, fbH, 0.01f)
    }

    @Test
    fun singleImageTailOnlyWhenBodyIsBlankAndPositionShowsTail() {
        assertTrue(IMessageChatPresentation.effectiveShowsSingleImageTail(messageBodyIsBlank = true, showsTail = true))
        assertFalse(IMessageChatPresentation.effectiveShowsSingleImageTail(messageBodyIsBlank = false, showsTail = true))
        assertFalse(IMessageChatPresentation.effectiveShowsSingleImageTail(messageBodyIsBlank = true, showsTail = false))
    }

    @Test
    fun appleParityPaletteContrastInvariantsMeetWcagAa() {
        val whiteLum = relativeLuminance(255.0, 255.0, 255.0)
        // Red unread badges: Light #D70015 / Dark #C62828 with #FFFFFF text.
        val lightUnreadLum = relativeLuminance(0xD7.toDouble(), 0x00.toDouble(), 0x15.toDouble())
        val darkUnreadLum = relativeLuminance(0xC6.toDouble(), 0x28.toDouble(), 0x28.toDouble())
        assertTrue(contrastRatio(whiteLum, lightUnreadLum) >= 4.5)
        assertTrue(contrastRatio(whiteLum, darkUnreadLum) >= 4.5)

        // Self accent: Light #0070B8 on #FFFFFF and #F2F2F7; Dark #64D2FF on #000000, #1C1C1E, #2C2C2E.
        val lightSelfLum = relativeLuminance(0x00.toDouble(), 0x70.toDouble(), 0xB8.toDouble())
        val lightBg = relativeLuminance(0xF2.toDouble(), 0xF2.toDouble(), 0xF7.toDouble())
        assertTrue(contrastRatio(lightSelfLum, whiteLum) >= 4.5)
        assertTrue(contrastRatio(lightSelfLum, lightBg) >= 4.5)

        val darkSelfLum = relativeLuminance(0x64.toDouble(), 0xD2.toDouble(), 0xFF.toDouble())
        val darkBlack = relativeLuminance(0.0, 0.0, 0.0)
        val darkSurface = relativeLuminance(0x1C.toDouble(), 0x1C.toDouble(), 0x1E.toDouble())
        val darkElevated = relativeLuminance(0x2C.toDouble(), 0x2C.toDouble(), 0x2E.toDouble())
        assertTrue(contrastRatio(darkSelfLum, darkBlack) >= 4.5)
        assertTrue(contrastRatio(darkSelfLum, darkSurface) >= 4.5)
        assertTrue(contrastRatio(darkSelfLum, darkElevated) >= 4.5)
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
