package com.mumbo.core.voice

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

class VoiceNotificationStateTest {

    @Test
    fun `precedence resolves DEAFENED over MUTED over SPEAKING over IDLE including server flags`() {
        val base = VoiceNotificationInput(roomName = "General", isMuted = false, isDeafened = false)

        assertEquals(VoiceNotificationIconState.IDLE, resolveVoiceNotificationState(base))
        assertEquals(
            VoiceNotificationIconState.SPEAKING,
            resolveVoiceNotificationState(base.copy(isLocalSpeaking = true)),
        )
        assertEquals(
            VoiceNotificationIconState.MUTED,
            resolveVoiceNotificationState(base.copy(isMuted = true, isLocalSpeaking = true)),
        )
        assertEquals(
            VoiceNotificationIconState.MUTED,
            resolveVoiceNotificationState(base.copy(isServerMuted = true, isLocalSpeaking = true)),
        )
        assertEquals(
            VoiceNotificationIconState.DEAFENED,
            resolveVoiceNotificationState(
                base.copy(
                    isMuted = true,
                    isServerMuted = true,
                    isDeafened = true,
                    isLocalSpeaking = true,
                ),
            ),
        )
        assertEquals(
            VoiceNotificationIconState.DEAFENED,
            resolveVoiceNotificationState(
                base.copy(
                    isMuted = false,
                    isServerDeafened = true,
                    isLocalSpeaking = true,
                ),
            ),
        )
    }

    @Test
    fun `semantic accent color mapping matches canonical Apple hex tokens and null for IDLE`() {
        assertEquals(0xFF3B30, resolveVoiceNotificationAccentColorRgb(VoiceNotificationIconState.DEAFENED))
        assertEquals(0xFF9500, resolveVoiceNotificationAccentColorRgb(VoiceNotificationIconState.MUTED))
        assertEquals(0x34C759, resolveVoiceNotificationAccentColorRgb(VoiceNotificationIconState.SPEAKING))
        assertNull(resolveVoiceNotificationAccentColorRgb(VoiceNotificationIconState.IDLE))

        val speaking = buildVoiceNotificationPresentation(
            VoiceNotificationInput(roomName = "Studio", isMuted = false, isDeafened = false, isLocalSpeaking = true),
        )
        assertEquals(0x34C759, speaking.accentColorRgb)
        assertEquals("Mumbo — Speaking", speaking.contentDescription)

        val idle = buildVoiceNotificationPresentation(
            VoiceNotificationInput(roomName = "Studio", isMuted = false, isDeafened = false),
        )
        assertNull(idle.accentColorRgb)
        assertEquals("Mumbo — Connected", idle.contentDescription)
    }

    @Test
    fun `status text formats room state screen share and blank room fallback`() {
        val idle = VoiceNotificationInput(roomName = "Lobby", isMuted = false, isDeafened = false)
        assertEquals("Connected to Lobby", formatVoiceNotificationStatusText(idle, VoiceNotificationIconState.IDLE))
        assertEquals(
            "Connected to Lobby · Speaking",
            formatVoiceNotificationStatusText(
                idle.copy(isLocalSpeaking = true),
                VoiceNotificationIconState.SPEAKING,
            ),
        )
        assertEquals(
            "Connected to Lobby · Muted",
            formatVoiceNotificationStatusText(
                idle.copy(isMuted = true),
                VoiceNotificationIconState.MUTED,
            ),
        )
        assertEquals(
            "Connected to Lobby · Deafened · Sharing screen",
            formatVoiceNotificationStatusText(
                idle.copy(isDeafened = true, isScreenSharing = true),
                VoiceNotificationIconState.DEAFENED,
            ),
        )
        assertEquals(
            "Connected to Voice Channel · Speaking · Sharing screen",
            formatVoiceNotificationStatusText(
                idle.copy(roomName = "   ", isLocalSpeaking = true, isScreenSharing = true),
                VoiceNotificationIconState.SPEAKING,
            ),
        )
    }

    @Test
    fun `action labels reflect local mute and deafen toggles consistently`() {
        val normal = buildVoiceNotificationPresentation(
            VoiceNotificationInput(roomName = "General", isMuted = false, isDeafened = false),
        )
        assertEquals("Mute", normal.muteActionLabel)
        assertEquals("Deafen", normal.deafenActionLabel)

        val muted = buildVoiceNotificationPresentation(
            VoiceNotificationInput(roomName = "General", isMuted = true, isDeafened = false),
        )
        assertEquals("Unmute", muted.muteActionLabel)
        assertEquals("Deafen", muted.deafenActionLabel)

        val deafened = buildVoiceNotificationPresentation(
            VoiceNotificationInput(roomName = "General", isMuted = true, isDeafened = true),
        )
        assertEquals("Unmute", deafened.muteActionLabel)
        assertEquals("Undeafen", deafened.deafenActionLabel)

        val serverMutedOnly = buildVoiceNotificationPresentation(
            VoiceNotificationInput(roomName = "General", isMuted = false, isDeafened = false, isServerMuted = true),
        )
        assertEquals(VoiceNotificationIconState.MUTED, serverMutedOnly.state)
        assertEquals("Mute", serverMutedOnly.muteActionLabel)
        assertEquals("Deafen", serverMutedOnly.deafenActionLabel)
    }

    @Test
    fun `coalescer deduplicates identical inputs and masked speaking flips`() {
        val coalescer = VoiceNotificationUpdateCoalescer(minSpeakingIntervalMs = 250L)
        val idle = VoiceNotificationInput(roomName = "General", isMuted = false, isDeafened = false)

        val first = coalescer.submit(idle, atMs = 1_000L)
        assertTrue(first is VoiceNotificationUpdateDecision.EmitNow)
        assertEquals(VoiceNotificationUpdateDecision.Drop, coalescer.submit(idle, atMs = 1_050L))
        assertEquals(
            VoiceNotificationUpdateDecision.Drop,
            coalescer.submit(
                VoiceNotificationInput(roomName = " General ", isMuted = false, isDeafened = false),
                atMs = 1_100L,
            ),
        )

        val muted = idle.copy(isMuted = true)
        assertTrue(coalescer.submit(muted, atMs = 1_110L) is VoiceNotificationUpdateDecision.EmitNow)
        assertEquals(
            VoiceNotificationUpdateDecision.Drop,
            coalescer.submit(muted.copy(isLocalSpeaking = true), atMs = 1_120L),
        )
        assertFalse(coalescer.hasPendingUpdate())
    }

    @Test
    fun `coalescer emits structural transitions immediately and cancels stale deferred speaking`() {
        val coalescer = VoiceNotificationUpdateCoalescer(minSpeakingIntervalMs = 250L)
        val idle = VoiceNotificationInput(roomName = "General", isMuted = false, isDeafened = false)

        assertTrue(coalescer.submit(idle, atMs = 0L) is VoiceNotificationUpdateDecision.EmitNow)

        // Rapid speaking flip deferred inside 250ms window.
        val deferred = coalescer.submit(idle.copy(isLocalSpeaking = true), atMs = 50L)
        assertEquals(VoiceNotificationUpdateDecision.Defer(200L), deferred)
        assertTrue(coalescer.hasPendingUpdate())

        // Structural transitions emit immediately and discard stale pending speaking update.
        val muted = coalescer.submit(idle.copy(isMuted = true, isLocalSpeaking = true), atMs = 80L)
        assertTrue(muted is VoiceNotificationUpdateDecision.EmitNow)
        assertEquals(VoiceNotificationIconState.MUTED, (muted as VoiceNotificationUpdateDecision.EmitNow).presentation.state)
        assertFalse(coalescer.hasPendingUpdate())
        assertNull(coalescer.flushPending(atMs = 500L))

        // Unmuting while speaking immediately surfaces SPEAKING.
        val unmutedSpeaking = coalescer.submit(idle.copy(isMuted = false, isLocalSpeaking = true), atMs = 100L)
        assertTrue(unmutedSpeaking is VoiceNotificationUpdateDecision.EmitNow)
        assertEquals(
            VoiceNotificationIconState.SPEAKING,
            (unmutedSpeaking as VoiceNotificationUpdateDecision.EmitNow).presentation.state,
        )

        // Server mute, room change, and screen share also emit immediately.
        assertTrue(coalescer.submit(idle.copy(isServerMuted = true), atMs = 110L) is VoiceNotificationUpdateDecision.EmitNow)
        assertTrue(coalescer.submit(idle.copy(roomName = "Stage"), atMs = 115L) is VoiceNotificationUpdateDecision.EmitNow)
        assertTrue(coalescer.submit(idle.copy(roomName = "Stage", isScreenSharing = true), atMs = 120L) is VoiceNotificationUpdateDecision.EmitNow)
        assertTrue(coalescer.submit(idle.copy(roomName = "Stage", isScreenSharing = true, isServerDeafened = true), atMs = 125L) is VoiceNotificationUpdateDecision.EmitNow)
    }

    @Test
    fun `coalescer rate limits rapid speaking flaps and flushes final resting state`() {
        val coalescer = VoiceNotificationUpdateCoalescer(minSpeakingIntervalMs = 250L)
        val idle = VoiceNotificationInput(roomName = "General", isMuted = false, isDeafened = false)
        val speaking = idle.copy(isLocalSpeaking = true)

        assertTrue(coalescer.submit(idle, atMs = 0L) is VoiceNotificationUpdateDecision.EmitNow)

        // Once cooldown elapses, speaking emits immediately.
        val started = coalescer.submit(speaking, atMs = 300L)
        assertTrue(started is VoiceNotificationUpdateDecision.EmitNow)
        assertEquals(VoiceNotificationIconState.SPEAKING, (started as VoiceNotificationUpdateDecision.EmitNow).presentation.state)

        // Rapid burst within 250ms: stop -> start -> stop settles on IDLE and flushes at t=550ms.
        assertEquals(VoiceNotificationUpdateDecision.Defer(210L), coalescer.submit(idle, atMs = 340L))
        assertEquals(VoiceNotificationUpdateDecision.Drop, coalescer.submit(speaking, atMs = 380L))
        assertFalse(coalescer.hasPendingUpdate())

        assertEquals(VoiceNotificationUpdateDecision.Defer(140L), coalescer.submit(idle, atMs = 410L))
        assertEquals(140L, coalescer.pendingDelayMs(atMs = 410L))
        assertNull(coalescer.flushPending(atMs = 549L))

        val flushed = coalescer.flushPending(atMs = 550L)
        assertNotNull(flushed)
        assertEquals(VoiceNotificationIconState.IDLE, flushed!!.presentation.state)
        assertEquals("Connected to General", flushed.presentation.statusText)
        assertFalse(coalescer.hasPendingUpdate())
    }

    @Test
    fun `recordEmitted and reset keep coalescer synchronized with foreground service lifecycle`() {
        val coalescer = VoiceNotificationUpdateCoalescer(minSpeakingIntervalMs = 250L)
        val idle = VoiceNotificationInput(roomName = "General", isMuted = false, isDeafened = false)
        val speaking = idle.copy(isLocalSpeaking = true)

        coalescer.submit(idle, atMs = 0L)
        assertEquals(VoiceNotificationUpdateDecision.Defer(200L), coalescer.submit(speaking, atMs = 50L))

        val recorded = coalescer.recordEmitted(idle.copy(isScreenSharing = true), atMs = 100L)
        assertEquals("Connected to General · Sharing screen", recorded.statusText)
        assertFalse(coalescer.hasPendingUpdate())

        coalescer.reset()
        val afterReset = coalescer.submit(speaking, atMs = 110L)
        assertTrue(afterReset is VoiceNotificationUpdateDecision.EmitNow)
        assertEquals(
            VoiceNotificationIconState.SPEAKING,
            (afterReset as VoiceNotificationUpdateDecision.EmitNow).presentation.state,
        )
    }

    @Test
    fun `blank and whitespace-padded room names normalize identically during coalescing`() {
        val coalescer = VoiceNotificationUpdateCoalescer(minSpeakingIntervalMs = 250L)
        assertTrue(
            coalescer.submit(
                VoiceNotificationInput(roomName = "", isMuted = false, isDeafened = false),
                atMs = 0L,
            ) is VoiceNotificationUpdateDecision.EmitNow,
        )
        assertEquals(
            VoiceNotificationUpdateDecision.Drop,
            coalescer.submit(
                VoiceNotificationInput(roomName = "   ", isMuted = false, isDeafened = false),
                atMs = 10L,
            ),
        )
        assertEquals(
            VoiceNotificationUpdateDecision.Drop,
            coalescer.submit(
                VoiceNotificationInput(roomName = DEFAULT_VOICE_ROOM_NAME, isMuted = false, isDeafened = false),
                atMs = 20L,
            ),
        )
    }
}
