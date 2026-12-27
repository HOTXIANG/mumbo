package com.mumbo.core.voice

import org.junit.Assert.assertEquals
import org.junit.Assert.assertSame
import org.junit.Assert.assertTrue
import org.junit.Test

class ChannelSwitchProgressTest {
    private val connecting = ChannelSwitchStatus(
        generation = 3L,
        targetChannelId = "general",
        phase = ChannelSwitchPhase.CONNECTING_MEDIA,
        progress = 0.70f,
    )

    @Test
    fun `milestones rise steadily and stay below the connected value`() {
        val steps = listOf(ChannelSwitchProgress.CONNECT_STARTED) +
            ChannelSwitchProgress.CONNECT_MILESTONES +
            ChannelSwitchProgress.MEDIA_CONNECTED
        assertTrue(steps.zipWithNext().all { (previous, next) -> previous < next })
        assertTrue(steps.last() < 1f)
    }

    @Test
    fun `advance never moves progress or phase backwards`() {
        val late = connecting.advance(3L, ChannelSwitchPhase.REQUESTING_TOKEN, 0.28f)
        assertEquals(ChannelSwitchPhase.CONNECTING_MEDIA, late.phase)
        assertEquals(0.70f, late.progress, 0f)

        val next = connecting.advance(3L, ChannelSwitchPhase.FINALIZING, 0.96f)
        assertEquals(ChannelSwitchPhase.FINALIZING, next.phase)
        assertEquals(0.96f, next.progress, 0f)
    }

    @Test
    fun `superseded or finished switches ignore progress`() {
        assertSame(connecting, connecting.advance(2L, ChannelSwitchPhase.FINALIZING, 0.96f))
        val failed = connecting.copy(phase = ChannelSwitchPhase.FAILED)
        assertSame(failed, failed.advance(3L, ChannelSwitchPhase.FINALIZING, 0.96f))
    }
}
