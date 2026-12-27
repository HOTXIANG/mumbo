package com.mumbo.core.voice

import android.content.Context
import android.content.Intent
import android.view.View
import com.mumbo.core.network.LiveStreamTokenResponse
import com.mumbo.core.network.LiveStreamTokenRole
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.Job
import kotlinx.coroutines.launch
import kotlinx.coroutines.test.advanceUntilIdle
import kotlinx.coroutines.test.runTest
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Assert.fail
import org.junit.Test

class SplitNodeStreamRoomManagerTest {

    private fun sampleToken(
        url: String = "wss://egress-eu.example.invalid:7880",
        nodeId: String = "eu-central-1",
        region: String = "eu-central",
        roomName: String = "mumbo-live-stage",
        token: String = "eyJhbGciOiJIUzI1NiJ9.eyJzdWIiOiJhbGljZSJ9.sig_placeholder",
        role: LiveStreamTokenRole = LiveStreamTokenRole.VIEWER,
    ) = LiveStreamTokenResponse(
        url = url,
        token = token,
        channelId = "stage",
        roomName = roomName,
        streamNodeId = nodeId,
        streamNodeRegion = region,
        role = role,
        identity = "alice",
        displayName = "Alice",
        expiresAt = "2026-12-27T01:00:00Z",
    )

    @Test
    fun `connects with autoSubscribe false, zero mic capture, and zero audio mode changes`() = runTest {
        val createdHandles = mutableListOf<FakeSplitStreamRoomHandle>()
        val manager = SplitNodeStreamRoomManager(
            roomFactory = {
                FakeSplitStreamRoomHandle().also { createdHandles.add(it) }
            },
        )

        manager.connect(sampleToken())

        assertEquals(1, createdHandles.size)
        val handle = createdHandles.single()
        assertEquals(false, handle.lastAutoSubscribe)
        assertEquals(false, manager.lastConnectAutoSubscribe)
        assertEquals(1, handle.autoSubscribeStreamAudioOnlyCalls)
        assertEquals(0, manager.microphoneCaptureInvocationCount)
        assertEquals(0, manager.audioModeMutationCount)
        assertTrue(manager.isConnected)
        assertEquals("Stream · eu-central", manager.state.value.splitBadgeLabel)
    }

    @Test
    fun `selective video subscription and independent stream audio respect parent deafen`() = runTest {
        val handle = FakeSplitStreamRoomHandle()
        val manager = SplitNodeStreamRoomManager(roomFactory = { handle })
        manager.connect(sampleToken())

        manager.setVideoTrackSubscribed("TR_V1", true)
        assertEquals(listOf("TR_V1" to true), handle.subscriptionCalls)

        manager.setStreamAudioVolume("TR_V1", 1.5f)
        manager.setStreamAudioMuted("TR_V1", false)
        assertEquals(false, handle.lastDeafened)
        assertEquals(1.5f, handle.lastOverrides["TR_V1"]?.effectiveVolume)

        manager.setParentDeafened(true)
        assertEquals(true, handle.lastDeafened)

        manager.setVideoTrackSubscribed("TR_V1", false)
        assertEquals("TR_V1" to false, handle.subscriptionCalls.last())
    }

    @Test
    fun `mid-session disconnect propagates FAILED state with redacted error`() = runTest {
        val handle = FakeSplitStreamRoomHandle()
        val manager = SplitNodeStreamRoomManager(roomFactory = { handle })
        manager.connect(sampleToken())

        val fakeJwt = "eyJhbGciOiJIUzI1NiJ9.eyJzdWIiOiJhbGljZSJ9.leaked_secret"
        handle.emitEvent(
            SplitStreamRoomEvent.Disconnected(
                "Lost link to wss://egress-eu.example.invalid/rtc?access_token=abc jwt=$fakeJwt",
            ),
        )

        assertFalse(manager.isConnected)
        assertEquals(SplitStreamStatus.FAILED, manager.state.value.status)
        val err = manager.state.value.errorMessage.orEmpty()
        assertFalse(err.contains("access_token=abc"))
        assertFalse(err.contains(fakeJwt))
        assertTrue(err.contains("<redacted>"))
    }

    @Test
    fun `failed connect redacts JWT and URL query string`() = runTest {
        val fakeJwt = "eyJhbGciOiJIUzI1NiJ9.eyJzdWIiOiJhbGljZSJ9.secret_fail"
        val handle = FakeSplitStreamRoomHandle().apply {
            failConnectWith = RuntimeException(
                "connect failed wss://egress-eu.example.invalid/rtc?token=boom $fakeJwt",
            )
        }
        val manager = SplitNodeStreamRoomManager(roomFactory = { handle })

        try {
            manager.connect(sampleToken(token = fakeJwt))
            fail("Expected IllegalStateException")
        } catch (err: IllegalStateException) {
            val msg = err.message.orEmpty()
            assertFalse(msg.contains("token=boom"))
            assertFalse(msg.contains(fakeJwt))
            assertTrue(msg.contains("<redacted>"))
        }

        assertEquals(SplitStreamStatus.FAILED, manager.state.value.status)
        assertFalse(manager.isConnected)
        assertEquals(1, handle.disconnectAndReleaseCalls)
    }

    @Test
    fun `stale connect completing after disconnectAndRelease is discarded immediately`() = runTest {
        val gate = CompletableDeferred<Unit>()
        val handle = FakeSplitStreamRoomHandle(connectGate = gate)
        val manager = SplitNodeStreamRoomManager(roomFactory = { handle })

        val job = launch { manager.connect(sampleToken()) }
        advanceUntilIdle()
        manager.disconnectAndRelease()
        gate.complete(Unit)
        job.join()

        assertEquals(SplitStreamStatus.DISCONNECTED, manager.state.value.status)
        assertFalse(manager.isConnected)
        assertNull(manager.activeUrl)
        assertTrue(handle.disconnectAndReleaseCalls >= 1)
    }

    @Test
    fun `disconnectAndRelease is idempotent and clears stale room state`() = runTest {
        val handle = FakeSplitStreamRoomHandle()
        val manager = SplitNodeStreamRoomManager(roomFactory = { handle })
        manager.connect(sampleToken())
        manager.setVideoTrackSubscribed("TR_V1", true)

        manager.disconnectAndRelease()
        assertEquals(SplitStreamStatus.DISCONNECTED, manager.state.value.status)
        assertFalse(manager.isActive)
        assertTrue(manager.remoteVideoTracks.isEmpty())
        assertEquals(1, handle.disconnectAndReleaseCalls)

        manager.disconnectAndRelease()
        assertEquals(1, handle.disconnectAndReleaseCalls)
    }

    @Test
    fun `SplitStreamRoutingDecision enforces cold cross-node switch and stream-only reconnect`() {
        val crossNode = SplitStreamRoutingDecision.evaluate(
            activeVoiceUrl = "wss://voice-us.example.invalid:7880",
            nextVoiceUrl = "wss://voice-ap.example.invalid:7880",
            previousStreamSplit = true,
            previousStreamNodeId = "eu-central-1",
            previousLiveRoomName = "mumbo-live-a",
            previousStreamConnected = true,
            nextStreamSplit = true,
            nextStreamNodeId = "eu-central-1",
            nextLiveRoomName = "mumbo-live-b",
        )
        assertFalse(crossNode.isSameVoiceOriginWarmEligible)
        assertTrue(crossNode.shouldDisconnectSecondaryStreamRoom)
        assertTrue(crossNode.shouldConnectSecondaryStreamRoom)

        val sameVoiceSameStream = SplitStreamRoutingDecision.evaluate(
            activeVoiceUrl = "wss://voice-us.example.invalid:7880",
            nextVoiceUrl = "wss://voice-us.example.invalid:7880",
            previousStreamSplit = true,
            previousStreamNodeId = "eu-central-1",
            previousLiveRoomName = "mumbo-live-stage",
            previousStreamConnected = true,
            nextStreamSplit = true,
            nextStreamNodeId = "eu-central-1",
            nextLiveRoomName = "mumbo-live-stage",
        )
        assertTrue(sameVoiceSameStream.isSameVoiceOriginWarmEligible)
        assertFalse(sameVoiceSameStream.shouldDisconnectSecondaryStreamRoom)
        assertFalse(sameVoiceSameStream.shouldConnectSecondaryStreamRoom)

        val toUnsplit = SplitStreamRoutingDecision.evaluate(
            activeVoiceUrl = "wss://voice-us.example.invalid:7880",
            nextVoiceUrl = "wss://voice-us.example.invalid:7880",
            previousStreamSplit = true,
            previousStreamNodeId = "eu-central-1",
            previousLiveRoomName = "mumbo-live-stage",
            previousStreamConnected = true,
            nextStreamSplit = false,
            nextStreamNodeId = null,
            nextLiveRoomName = null,
        )
        assertTrue(toUnsplit.isSameVoiceOriginWarmEligible)
        assertTrue(toUnsplit.shouldDisconnectSecondaryStreamRoom)
        assertFalse(toUnsplit.shouldConnectSecondaryStreamRoom)
    }

    private class FakeSplitStreamRoomHandle(
        private val connectGate: CompletableDeferred<Unit>? = null,
    ) : SplitStreamRoomHandle {
        var lastAutoSubscribe: Boolean? = null
        var failConnectWith: Throwable? = null
        var autoSubscribeStreamAudioOnlyCalls = 0
        var disconnectAndReleaseCalls = 0
        var lastDeafened: Boolean? = null
        var lastOverrides: Map<String, StreamAudioOverride> = emptyMap()
        val subscriptionCalls = mutableListOf<Pair<String, Boolean>>()
        private var eventListener: ((SplitStreamRoomEvent) -> Unit)? = null

        override suspend fun connect(url: String, token: String, autoSubscribe: Boolean) {
            lastAutoSubscribe = autoSubscribe
            connectGate?.await()
            failConnectWith?.let {
                failConnectWith = null
                throw it
            }
        }

        override fun disconnectAndRelease() {
            disconnectAndReleaseCalls += 1
        }

        override fun observeEvents(onEvent: (SplitStreamRoomEvent) -> Unit): Job? {
            eventListener = onEvent
            return null
        }

        fun emitEvent(event: SplitStreamRoomEvent) {
            eventListener?.invoke(event)
        }

        override fun setTrackSubscribed(trackSid: String, subscribed: Boolean) {
            subscriptionCalls.add(trackSid to subscribed)
        }

        override fun autoSubscribeStreamAudioOnly() {
            autoSubscribeStreamAudioOnlyCalls += 1
        }

        override fun applyStreamAudioVolumes(
            deafened: Boolean,
            overrides: Map<String, StreamAudioOverride>,
        ) {
            lastDeafened = deafened
            lastOverrides = overrides.toMap()
        }

        override fun snapshotVideoTracks(): List<LiveVideoTrackInfo> = emptyList()

        override suspend fun collectVideoQoS(
            prevBytesBySid: MutableMap<String, Pair<Long, Long>>,
            nowMs: Long,
        ): Map<String, VideoQoSSnapshot> = emptyMap()

        override suspend fun startScreenShare(
            permissionResultData: Intent,
            notificationId: Int,
            preset: ScreenSharePreset,
            onStop: () -> Unit,
        ): Boolean = true

        override suspend fun stopScreenShare() = Unit

        override fun createRendererView(context: Context): View? = null

        override fun bindRenderer(trackSid: String, rendererView: View): (() -> Unit)? = null

        override fun releaseRendererView(rendererView: View) = Unit
    }
}
