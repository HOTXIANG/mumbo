package com.mumbo.feature.channels

import androidx.compose.ui.geometry.Rect
import androidx.compose.ui.unit.IntOffset
import androidx.compose.ui.unit.IntSize
import com.mumbo.feature.channels.ui.NeoMumbleTokens
import com.mumbo.feature.channels.ui.WelcomeSection
import com.mumbo.feature.channels.ui.resolveInspectorPopupPosition
import com.mumbo.feature.channels.ui.welcomeSidebarWidthDp
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

class ChatLayoutPolicyTest {

    // Links

    private fun urls(text: String): List<String> = ChatLinkPolicy.findLinks(text).map { it.url }

    @Test
    fun linksCoverOnlyAllowlistedSchemes() {
        assertEquals(
            listOf("https://a.example/x?y=1#z", "HTTP://b.example", "mailto:me@c.example", "mumbo://join/general"),
            urls("https://a.example/x?y=1#z HTTP://b.example mailto:me@c.example mumbo://join/general"),
        )
        assertEquals(
            emptyList<String>(),
            urls("javascript:alert(1) data:text/html,x file:///etc/hosts intent://x#Intent;end content://a/b xhttps://a.example"),
        )
        assertEquals(emptyList<String>(), urls("https:// mailto:nobody mailto:@ mumbo:join https://?q"))
    }

    @Test
    fun linkRangesExcludeSurroundingPunctuation() {
        val text = "See (https://a.example/wiki/A_(b)), or https://b.example/c."
        val links = ChatLinkPolicy.findLinks(text)
        assertEquals(listOf("https://a.example/wiki/A_(b)", "https://b.example/c"), links.map { it.url })
        for (link in links) {
            assertEquals(link.url, text.substring(link.start, link.end))
        }
        assertEquals(listOf("https://a.example/路径"), urls("请看https://a.example/路径，谢谢。"))
    }

    @Test
    fun linksStopAtBidiOverrides() {
        assertEquals(listOf("https://a.example/"), urls("https://a.example/\u202Egnp.exe"))
    }

    // Scroll distance

    private fun row(index: Int, offset: Int, size: Int) = ChatScrollPolicy.VisibleRow(index, offset, size)

    @Test
    fun jumpButtonAndBottomLockUseSeparateThresholds() {
        assertFalse(ChatScrollPolicy.shouldShowJumpButton(303, density = 2f, hasMessages = true))
        assertTrue(ChatScrollPolicy.shouldShowJumpButton(304, density = 2f, hasMessages = true))
        assertFalse(ChatScrollPolicy.shouldShowJumpButton(304, density = 2f, hasMessages = false))
        assertTrue(ChatScrollPolicy.isLockedToBottom(48, density = 2f))
        assertFalse(ChatScrollPolicy.isLockedToBottom(49, density = 2f))
    }

    @Test
    fun jumpButtonHysteresisAndAutoHideCoverMomentumShortContentEmptyAndImeResize() {
        val density = 2f // 152dp = 304px reveal, 56dp = 112px hide, 24dp = 48px lock

        // Scrolling away from bottom stays hidden until >= 152dp.
        assertFalse(
            ChatScrollPolicy.resolveJumpButtonVisibility(
                distancePx = 200,
                density = density,
                hasMessages = true,
                canScrollForward = true,
                currentlyVisible = false,
            ),
        )
        assertTrue(
            ChatScrollPolicy.resolveJumpButtonVisibility(
                distancePx = 304,
                density = density,
                hasMessages = true,
                canScrollForward = true,
                currentlyVisible = false,
            ),
        )

        // Once visible, hysteresis keeps it visible inside (56dp, 152dp) during item recycling
        // and hides cleanly once back within <= 56dp.
        assertTrue(
            ChatScrollPolicy.resolveJumpButtonVisibility(
                distancePx = 113,
                density = density,
                hasMessages = true,
                canScrollForward = true,
                currentlyVisible = true,
            ),
        )
        assertFalse(
            ChatScrollPolicy.resolveJumpButtonVisibility(
                distancePx = 112,
                density = density,
                hasMessages = true,
                canScrollForward = true,
                currentlyVisible = true,
            ),
        )

        // Short content / momentum settle at bottom (`canScrollForward == false`) ALWAYS hides
        // even if a transient IME or composer height change inflated `distancePx`.
        assertFalse(
            ChatScrollPolicy.resolveJumpButtonVisibility(
                distancePx = 600,
                density = density,
                hasMessages = true,
                canScrollForward = false,
                currentlyVisible = true,
            ),
        )
        assertTrue(
            ChatScrollPolicy.isAtBottom(
                distancePx = 600,
                density = density,
                canScrollForward = false,
                hasMessages = true,
            ),
        )

        // Empty timeline ALWAYS hides and is considered at bottom.
        assertFalse(
            ChatScrollPolicy.resolveJumpButtonVisibility(
                distancePx = 500,
                density = density,
                hasMessages = false,
                canScrollForward = true,
                currentlyVisible = true,
            ),
        )
        assertTrue(
            ChatScrollPolicy.isAtBottom(
                distancePx = 500,
                density = density,
                canScrollForward = true,
                hasMessages = false,
            ),
        )

        // Active bottom lock (e.g. IME opens while anchored at bottom) or programmatic jump ALWAYS hides.
        assertFalse(
            ChatScrollPolicy.resolveJumpButtonVisibility(
                distancePx = 500,
                density = density,
                hasMessages = true,
                canScrollForward = true,
                currentlyVisible = true,
                isLockedToBottom = true,
            ),
        )
        assertFalse(
            ChatScrollPolicy.resolveJumpButtonVisibility(
                distancePx = 500,
                density = density,
                hasMessages = true,
                canScrollForward = true,
                currentlyVisible = true,
                isJumpingToBottom = true,
            ),
        )

        // Guard against invalid density or negative distances.
        assertFalse(
            ChatScrollPolicy.resolveJumpButtonVisibility(
                distancePx = -20,
                density = Float.NaN,
                hasMessages = true,
                canScrollForward = true,
                currentlyVisible = true,
            ),
        )
        assertTrue(
            ChatScrollPolicy.resolveJumpButtonVisibility(
                distancePx = 200,
                density = 0f,
                hasMessages = true,
                canScrollForward = true,
                currentlyVisible = false,
            ),
        )
    }

    @Test
    fun distanceUsesMeasuredRowsThenKnownTrailingRowsThenAverages() {
        assertEquals(0, ChatScrollPolicy.distanceToBottomPx(emptyList(), 0, 500))
        assertEquals(0, ChatScrollPolicy.distanceToBottomPx(listOf(row(0, 0, 100)), 1, 500))
        assertEquals(
            30,
            ChatScrollPolicy.distanceToBottomPx(listOf(row(8, 400, 130), row(9, 530, 0)), 10, 500, listOf(0)),
        )
        // Row 9 is the unmeasured 200px keyboard spacer; row 8 is measured.
        assertEquals(
            230,
            ChatScrollPolicy.distanceToBottomPx(listOf(row(8, 400, 130)), 10, 500, listOf(200)),
        )
        // Rows 8 and 9 are messages near the visible average of 100px; row 10 is the empty spacer.
        assertEquals(
            200,
            ChatScrollPolicy.distanceToBottomPx(listOf(row(6, 300, 100), row(7, 400, 100)), 11, 500, listOf(0)),
        )
    }

    // History window

    @Test
    fun historyWindowRevealsPinsAndFolds() {
        val window = ChatHistoryWindowState()
        assertEquals(0, window.hiddenCount(50))
        assertEquals(70, window.hiddenCount(120))

        window.pin(120)
        assertEquals("rows stay in place while new messages arrive", 70, window.hiddenCount(125))
        window.showEarlier(125)
        assertEquals(20, window.hiddenCount(125))
        window.showEarlier(125)
        assertEquals(0, window.hiddenCount(125))

        window.fold()
        assertEquals(75, window.hiddenCount(125))
    }

    @Test
    fun historyWindowRevealsAnOldMessageForEditing() {
        val window = ChatHistoryWindowState()
        window.reveal(messageIndex = 100, totalMessages = 180)
        assertEquals("already near enough after one page", 80, window.hiddenCount(180))
        window.reveal(messageIndex = 5, totalMessages = 180)
        assertEquals(0, window.hiddenCount(180))
        window.fold()
        window.reveal(messageIndex = 170, totalMessages = 180)
        assertEquals("visible messages keep the window", 130, window.hiddenCount(180))
    }

    @Test
    fun historyWindowNeverHidesTheNewestMessagesAfterAShrink() {
        val window = ChatHistoryWindowState(pinnedHiddenCount = 70)
        assertEquals(0, window.hiddenCount(10))
    }

    @Test
    fun autoFoldWaitsForASettledBottomAndAClosedGallery() {
        fun schedule(hidden: Int = 0, locked: Boolean = true, gallery: Boolean = false) =
            ChatHistoryWindowPolicy.shouldScheduleAutoFold(hidden, 120, locked, gallery)
        assertTrue(schedule())
        assertFalse(schedule(hidden = 70))
        assertFalse(schedule(locked = false))
        assertFalse(schedule(gallery = true))
    }

    // Composer

    @Test
    fun sendButtonInsetIsConcentricWithTheCapsule() {
        val inset = ChatComposerPolicy.concentricInsetDp(
            rowHeightDp = NeoMumbleTokens.ChatComposerControlSize.value,
            buttonSizeDp = NeoMumbleTokens.ChatComposerEmbeddedSendButtonSize.value,
        )
        assertEquals(4f, inset, 0f)
        assertEquals(
            NeoMumbleTokens.ChatComposerFieldCornerRadius.value,
            NeoMumbleTokens.ChatComposerEmbeddedSendButtonSize.value / 2f + inset,
            0f,
        )
    }

    @Test
    fun placeholderHasNoKeyboardHints() {
        assertEquals("Message #general", ChatComposerPolicy.placeholder("general", null, true, false))
        assertEquals("Message Ada", ChatComposerPolicy.placeholder("general", "Ada", false, false))
        assertEquals(
            "Join channel to send messages…",
            ChatComposerPolicy.placeholder("general", null, false, false),
        )
    }

    // Image sizes

    @Test
    fun imageSizesPreferMetadataAndSurviveRecycling() {
        val memory = ImageSizeMemory(maxEntries = 2)
        assertNull(memory.resolve("a", 0, 0))
        memory.put("a", ImagePixelSize(100, 50))
        memory.put("bad", ImagePixelSize(0, 50))
        assertNull(memory.get("bad"))
        assertEquals(ImagePixelSize(100, 50), memory.resolve("a", 0, 0))
        assertEquals(ImagePixelSize(640, 480), memory.resolve("a", 640, 480))

        memory.put("b", ImagePixelSize(1, 1))
        memory.get("a")
        memory.put("c", ImagePixelSize(1, 1))
        assertNull("least recently used size is evicted", memory.get("b"))
        assertNotNull(memory.get("a"))
        memory.clear()
        assertNull(memory.get("a"))
    }

    @Test
    fun sharedImageSizesAreClearedWithTheSessionCaches() {
        ImageSizeMemory.shared.put("session", ImagePixelSize(10, 10))
        SharedBitmapCacheRegistry.clearAll()
        assertNull(ImageSizeMemory.shared.get("session"))
    }

    // Profile popup and welcome hub

    @Test
    fun inspectorPopupStaysInsideTheWindow() {
        val window = IntSize(1000, 800)
        val popup = IntSize(300, 200)
        assertEquals(
            IntOffset(100, 146),
            resolveInspectorPopupPosition(Rect(100f, 100f, 200f, 140f), window, popup, 6),
        )
        assertEquals(
            "flips above and shifts left",
            IntOffset(700, 494),
            resolveInspectorPopupPosition(Rect(900f, 700f, 990f, 740f), window, popup, 6),
        )
    }

    @Test
    fun welcomeHubOpensOnTheUsefulSection() {
        assertEquals(WelcomeSection.FAVOURITES, WelcomeSection.initial(hasBookmarks = true))
        assertEquals(WelcomeSection.QUICK_CONNECT, WelcomeSection.initial(hasBookmarks = false))
        assertEquals(220f, welcomeSidebarWidthDp(600f), 0f)
        assertEquals(360f, welcomeSidebarWidthDp(2000f), 0f)
    }
}
