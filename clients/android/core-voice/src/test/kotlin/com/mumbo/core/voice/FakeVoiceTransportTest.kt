package com.mumbo.core.voice

import com.mumbo.core.network.JoinTokenResponse
import kotlinx.coroutines.test.runTest
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

class FakeVoiceTransportTest {

    private fun sampleToken(roomName: String = "mumbo-general") = JoinTokenResponse(
        url = "ws://localhost:7880",
        token = "jwt-placeholder",
        channelId = "general",
        roomName = roomName,
        identity = "alice",
        displayName = "Alice",
        expiresAt = "2026-12-24T13:00:00Z",
    )

    @Test
    fun `connect and disconnect update connection state and local participant`() = runTest {
        val transport = FakeVoiceTransport()
        assertEquals(VoiceConnectionState.Disconnected, transport.state.value.connectionState)

        transport.connect(sampleToken())
        assertEquals(1, transport.connectCallCount)
        assertEquals(VoiceConnectionState.Connected("mumbo-general"), transport.state.value.connectionState)
        assertEquals(listOf("alice"), transport.state.value.participants.map { it.id })

        transport.disconnect()
        assertEquals(1, transport.disconnectCallCount)
        assertNull(transport.lastJoinToken)
        assertEquals(VoiceConnectionState.Disconnected, transport.state.value.connectionState)
        assertTrue(transport.state.value.participants.isEmpty())
    }

    @Test
    fun `deafen forces mute and undeafen preserves explicit mute state`() = runTest {
        val transport = FakeVoiceTransport()
        transport.connect(sampleToken())

        transport.setDeafened(true)
        assertTrue(transport.state.value.isDeafened)
        assertTrue(transport.state.value.isMuted)
        assertTrue(transport.state.value.participants.single().isDeafened)
        assertTrue(transport.state.value.participants.single().isMuted)

        transport.setDeafened(false)
        assertFalse(transport.state.value.isDeafened)
        assertTrue(transport.state.value.isMuted)

        transport.setMuted(false)
        assertFalse(transport.state.value.isMuted)
    }

    @Test
    fun `connect failure transitions state to Failed`() = runTest {
        val transport = FakeVoiceTransport()
        transport.failNextConnectWith = IllegalStateException("network unreachable")

        val error = runCatching { transport.connect(sampleToken()) }.exceptionOrNull()
        assertEquals("network unreachable", error?.message)
        assertEquals(
            VoiceConnectionState.Failed("network unreachable"),
            transport.state.value.connectionState,
        )
    }
}
