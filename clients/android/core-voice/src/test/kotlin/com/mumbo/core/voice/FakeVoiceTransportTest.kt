package com.mumbo.core.voice

import com.mumbo.core.network.JoinTokenResponse
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.async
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
        assertEquals(ChannelSwitchPhase.FAILED, transport.state.value.switchStatus.phase)
    }

    @Test
    fun `same-server warm switch tracks warm count and drops prior E2EE config`() = runTest {
        val transport = FakeVoiceTransport()
        val rawKey = ByteArray(16) { 0x42 }
        transport.configureE2EE(E2EEConfig(rawKeyBytes = rawKey, keySize = E2EEKeySize.BITS_128))

        transport.connect(sampleToken(roomName = "mumbo-general").copy(url = "wss://voice.example.com/rtc"))
        assertEquals(0, transport.warmSwitchCallCount)
        assertEquals(ChannelSwitchPhase.READY, transport.state.value.switchStatus.phase)
        assertEquals(1f, transport.state.value.switchStatus.progress, 0.0001f)
        assertTrue(transport.state.value.e2eeEnabled)

        transport.connect(
            sampleToken(roomName = "mumbo-studio").copy(
                url = "wss://voice.example.com:443/rtc",
                channelId = "studio",
            ),
        )
        assertEquals(1, transport.warmSwitchCallCount)
        assertNull(transport.currentE2EEConfig)
        assertTrue(rawKey.all { it == 0.toByte() })
        assertFalse(transport.state.value.e2eeEnabled)
        assertEquals("studio", transport.state.value.switchStatus.targetChannelId)

        // Different origin does not count as warm switch.
        transport.connect(
            sampleToken(roomName = "mumbo-other").copy(
                url = "wss://other.example.com/rtc",
                channelId = "other",
            ),
        )
        assertEquals(1, transport.warmSwitchCallCount)

        transport.disconnect()
        assertNull(transport.lastConnectedOrigin)
        assertEquals(ChannelSwitchPhase.IDLE, transport.state.value.switchStatus.phase)
    }

    @Test
    fun `ChannelSwitchStatus redacts JWTs keys query strings and caps length`() {
        val jwt = "eyJhbGciOiJIUzI1NiJ9.eyJzdWIiOiIxMjMifQ.signatureXYZ123"
        val raw = "Failed connecting wss://host.example/rtc?access_token=$jwt Bearer $jwt\nsecret=topsecret " + "x".repeat(300)
        val sanitized = ChannelSwitchStatus.sanitizeErrorMessage(raw, explicitSecret = "topsecret")

        assertFalse(sanitized.contains(jwt))
        assertFalse(sanitized.contains("access_token"))
        assertFalse(sanitized.contains("topsecret"))
        assertFalse(sanitized.contains('\n'))
        assertTrue(sanitized.length <= ChannelSwitchStatus.MAX_ERROR_MESSAGE_LENGTH)

        val status = ChannelSwitchStatus(
            generation = 7L,
            targetChannelId = "studio",
            targetChannelName = "Studio A",
            phase = ChannelSwitchPhase.FAILED,
            progress = 0.55f,
            errorMessage = "leaky $jwt",
        )
        assertFalse(status.toString().contains(jwt))
        assertTrue(status.toString().contains("<redacted>"))
    }

    @Test
    fun `normalizedServerOriginKey fails closed on userinfo and invalid ports`() {
        assertEquals("wss://voice.example.com:443", normalizedServerOriginKey("WSS://Voice.Example.com/rtc"))
        assertEquals("ws://localhost:7880", normalizedServerOriginKey("ws://localhost:7880/path"))
        assertNull(normalizedServerOriginKey("wss://user:pass@voice.example.com/rtc"))
        assertNull(normalizedServerOriginKey("wss://@voice.example.com/rtc"))
        assertNull(normalizedServerOriginKey("wss://voice.example.com:0/rtc"))
        assertNull(normalizedServerOriginKey("ftp://voice.example.com/rtc"))
        assertNull(normalizedServerOriginKey("wss://voice.example.com\\evil"))
        assertTrue(isSameServerOrigin("https://voice.example.com", "https://voice.example.com:443/api"))
        assertFalse(isSameServerOrigin("ws://voice.example.com", "wss://voice.example.com"))
    }

    @Test
    fun `cancelChannelSwitch records generation and advances transport generation`() = runTest {
        val transport = FakeVoiceTransport()
        val before = transport.currentSwitchGeneration
        transport.cancelChannelSwitch(generation = before)
        assertEquals(1, transport.cancelChannelSwitchCallCount)
        assertEquals(before, transport.lastCancelledGeneration)
        assertEquals(before + 1L, transport.currentSwitchGeneration)
    }

    @Test
    fun `local input monitor emits clamped levels while muted and clears on disable and disconnect`() = runTest {
        val transport = FakeVoiceTransport()
        transport.setMuted(true)
        transport.setLocalInputMonitorEnabled(true)
        assertTrue(transport.localInputMonitorEnabled)
        assertTrue(transport.state.value.isMuted)

        transport.emitLocalInputMonitorLevel(0.65f, -18.5f)
        assertEquals(0.65f, transport.state.value.localInputMonitorLevel, 0.001f)
        assertEquals(-18.5f, transport.state.value.localInputMonitorDbfs, 0.001f)

        transport.emitLocalInputMonitorLevel(1.5f, 12f)
        assertEquals(1f, transport.state.value.localInputMonitorLevel, 0.001f)
        assertEquals(0f, transport.state.value.localInputMonitorDbfs, 0.001f)

        transport.setLocalInputMonitorEnabled(false)
        assertFalse(transport.localInputMonitorEnabled)
        assertEquals(0f, transport.state.value.localInputMonitorLevel, 0.001f)
        assertEquals(-60f, transport.state.value.localInputMonitorDbfs, 0.001f)

        transport.setLocalInputMonitorEnabled(true)
        transport.emitLocalInputMonitorLevel(0.4f, -30f)
        transport.disconnect()
        assertFalse(transport.localInputMonitorEnabled)
        assertEquals(0f, transport.state.value.localInputMonitorLevel, 0.001f)
        assertEquals(-60f, transport.state.value.localInputMonitorDbfs, 0.001f)
    }

    @Test
    fun `computeMicRmsLevelAndDbfs handles silence and full scale PCM safely`() {
        val silent = ShortArray(256)
        val (silentLevel, silentDbfs) = computeMicRmsLevelAndDbfs(silent, silent.size)
        assertEquals(0f, silentLevel, 0.001f)
        assertEquals(-60f, silentDbfs, 0.001f)

        val loud = ShortArray(256) { Short.MAX_VALUE }
        val (loudLevel, loudDbfs) = computeMicRmsLevelAndDbfs(loud, loud.size)
        assertTrue(loudLevel > 0.95f)
        assertTrue(loudDbfs > -1f && loudDbfs <= 0f)

        val (emptyLevel, emptyDbfs) = computeMicRmsLevelAndDbfs(ShortArray(0), 0)
        assertEquals(0f, emptyLevel, 0.001f)
        assertEquals(-60f, emptyDbfs, 0.001f)
    }

    @Test
    fun `JoinTimingDiagnostics toString emits numeric durations only`() {
        val timing = JoinTimingDiagnostics(
            serverConnectMs = 12.5,
            tokenMintMs = 8.1,
            serverAclMs = 0.2,
            serverConflictMs = 0.4,
            serverMintMs = 1.1,
            audioPrepMs = 3.0,
            roomConnectMs = 45.2,
            audioSubscribeMs = 2.4,
            micPublishMs = 19.7,
            timeToEnterMs = 68.8,
            totalReadyMs = 88.5,
        )
        val rendered = timing.toString()
        assertTrue(rendered.contains("serverConnectMs=12.5"))
        assertTrue(rendered.contains("serverAclMs=0.2"))
        assertTrue(rendered.contains("serverConflictMs=0.4"))
        assertTrue(rendered.contains("serverMintMs=1.1"))
        assertTrue(rendered.contains("micPublishMs=19.7"))
        assertTrue(rendered.contains("timeToEnterMs=68.8"))
        assertTrue(rendered.contains("totalReadyMs=88.5"))
        assertFalse(rendered.contains("eyJ"))
        assertFalse(rendered.contains("access_token"))
        assertFalse(rendered.contains("password"))
        assertFalse(rendered.contains("identity"))

        val sanitized = JoinTimingDiagnostics(
            serverConnectMs = -5.0,
            tokenMintMs = Double.NaN,
            roomConnectMs = Double.POSITIVE_INFINITY,
        ).toString()
        assertTrue(sanitized.contains("serverConnectMs=null"))
        assertTrue(sanitized.contains("tokenMintMs=null"))
        assertTrue(sanitized.contains("roomConnectMs=null"))
    }

    @Test
    fun `subscribeRemoteTracksInParallel fans out audio and gates unrequested video`() = runTest {
        val firstAudioEntered = CompletableDeferred<Unit>()
        val secondAudioEntered = CompletableDeferred<Unit>()
        val releaseBarrier = CompletableDeferred<Unit>()
        val subscribed = mutableListOf<String>()

        val targets = listOf(
            TrackSubscriptionTarget(sid = "aud-1", isAudio = true),
            TrackSubscriptionTarget(sid = "aud-2", isAudio = true),
            TrackSubscriptionTarget(sid = "vid-unrequested", isAudio = false),
            TrackSubscriptionTarget(sid = "vid-requested", isAudio = false),
            TrackSubscriptionTarget(sid = "aud-fail", isAudio = true),
        )

        val job = async {
            subscribeRemoteTracksInParallel(
                targets = targets,
                requestedVideoTrackSids = setOf("vid-requested"),
            ) { target ->
                when (target.sid) {
                    "aud-1" -> {
                        firstAudioEntered.complete(Unit)
                        releaseBarrier.await()
                    }
                    "aud-2" -> {
                        secondAudioEntered.complete(Unit)
                        releaseBarrier.await()
                    }
                    "aud-fail" -> throw IllegalStateException("transient subscribe error")
                }
                subscribed.add(target.sid)
            }
        }

        // Proves aud-1 and aud-2 execute concurrently before either finishes.
        firstAudioEntered.await()
        secondAudioEntered.await()
        releaseBarrier.complete(Unit)
        job.await()

        assertTrue(subscribed.contains("aud-1"))
        assertTrue(subscribed.contains("aud-2"))
        assertTrue(subscribed.contains("vid-requested"))
        assertFalse(subscribed.contains("vid-unrequested"))
    }

    @Test
    fun `runGenerationGuardedMicPublish guards stale switch and redacts failures`() = runTest {
        var activeGen = 1L
        val secretJwt = "eyJhbGciOiJIUzI1NiJ9.micsecret.sig777"
        val micGate = CompletableDeferred<Unit>()
        var successCount = 0
        var failureMessage: String? = null
        var recordedFailureMs: Double? = null

        // Stale generation completes after switchGeneration advances -> must not call callbacks.
        val staleJob = async {
            runGenerationGuardedMicPublish(
                isCurrentGeneration = { activeGen == 1L },
                publishMic = { micGate.await() },
                onSuccess = { successCount += 1 },
                onFailure = { _, msg -> failureMessage = msg },
                explicitSecretForRedaction = secretJwt,
            )
        }
        testScheduler.runCurrent()
        activeGen = 2L
        micGate.complete(Unit)
        staleJob.await()
        assertEquals(0, successCount)
        assertNull(failureMessage)

        // Current generation failure surfaces sanitized error and duration.
        runGenerationGuardedMicPublish(
            isCurrentGeneration = { activeGen == 2L },
            publishMic = { throw SecurityException("RECORD_AUDIO denied token=$secretJwt") },
            onSuccess = { successCount += 1 },
            onFailure = { ms, msg ->
                recordedFailureMs = ms
                failureMessage = msg
            },
            explicitSecretForRedaction = secretJwt,
        )
        assertEquals(0, successCount)
        assertTrue((recordedFailureMs ?: -1.0) >= 0.0)
        assertFalse(failureMessage.orEmpty().contains(secretJwt))
        assertTrue(failureMessage.orEmpty().contains("<redacted>"))

        // Cancellation propagates instead of triggering onFailure.
        var cancelledTriggeredFailure = false
        val thrown = runCatching {
            runGenerationGuardedMicPublish(
                isCurrentGeneration = { true },
                publishMic = { throw CancellationException("cancelled") },
                onSuccess = {},
                onFailure = { _, _ -> cancelledTriggeredFailure = true },
            )
        }.exceptionOrNull()
        assertTrue(thrown is CancellationException)
        assertFalse(cancelledTriggeredFailure)
    }
}
