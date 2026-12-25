package com.mumbo.feature.channels

import com.mumbo.core.network.Channel
import com.mumbo.core.network.ChannelLiveResponse
import com.mumbo.core.network.CreateChannelRequest
import com.mumbo.core.network.CreateTokenRequest
import com.mumbo.core.network.CreateWhipIngressRequest
import com.mumbo.core.network.CreateWhipIngressResponse
import com.mumbo.core.network.DeleteWhipIngressResponse
import com.mumbo.core.network.HealthResponse
import com.mumbo.core.network.JoinTokenResponse
import com.mumbo.core.network.LiveStream
import com.mumbo.core.network.LiveStreamPreset
import com.mumbo.core.network.LiveStreamSource
import com.mumbo.core.network.LiveStreamStatus
import com.mumbo.core.network.MumboApiException
import com.mumbo.core.network.MumboControlPlaneClient
import com.mumbo.core.network.PresenceParticipant
import com.mumbo.core.network.PublicEvent
import com.mumbo.core.network.ServerBookmark
import com.mumbo.core.network.ServerInfo
import com.mumbo.core.voice.E2EEConfig
import com.mumbo.core.voice.FakeVoiceTransport
import com.mumbo.core.voice.ScreenShareStateMachine
import com.mumbo.core.voice.ScreenShareStep
import com.mumbo.core.voice.VoiceForegroundService
import androidx.lifecycle.ViewModelStore
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.ExperimentalCoroutinesApi
import kotlinx.coroutines.flow.Flow
import kotlinx.coroutines.flow.MutableSharedFlow
import kotlinx.coroutines.test.StandardTestDispatcher
import kotlinx.coroutines.test.advanceUntilIdle
import kotlinx.coroutines.test.resetMain
import kotlinx.coroutines.test.runTest
import kotlinx.coroutines.test.setMain
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertThrows
import org.junit.Assert.assertTrue
import org.junit.Before
import org.junit.Test

@OptIn(ExperimentalCoroutinesApi::class)
class LiveStageViewModelTest {

    private val testDispatcher = StandardTestDispatcher()
    private lateinit var fakeApi: FakeLiveMumboApiClient
    private lateinit var fakeVoice: FakeVoiceTransport
    private lateinit var viewModel: ChannelSessionViewModel

    @Before
    fun setUp() {
        Dispatchers.setMain(testDispatcher)
        VoiceForegroundService.screenShareGuard.reset()
        fakeApi = FakeLiveMumboApiClient()
        fakeVoice = FakeVoiceTransport()
        viewModel = ChannelSessionViewModel(
            voiceTransport = fakeVoice,
            apiClientFactory = { fakeApi },
        )
    }

    @After
    fun tearDown() {
        VoiceForegroundService.screenShareGuard.reset()
        Dispatchers.resetMain()
    }

    @Test
    fun `screen share state machine enforces strict 3-step sequence`() {
        val guard = ScreenShareStateMachine()
        assertEquals(ScreenShareStep.IDLE, guard.step)
        assertThrows(SecurityException::class.java) { guard.onForegroundServiceStarted(true) }
        assertThrows(SecurityException::class.java) { guard.requireCanStartCapture() }

        guard.onProjectionAuthorized()
        assertEquals(ScreenShareStep.AUTHORIZED, guard.step)
        assertThrows(SecurityException::class.java) { guard.requireCanStartCapture() }

        guard.onForegroundServiceStarted(hasMediaProjectionType = true)
        assertEquals(ScreenShareStep.FOREGROUND_SERVICE_STARTED, guard.step)
        guard.requireCanStartCapture()
        guard.onCaptureStarted()
        assertEquals(ScreenShareStep.SHARING, guard.step)

        guard.reset()
        assertEquals(ScreenShareStep.IDLE, guard.step)
    }

    @Test
    fun `joining channel fetches live streams without auto-subscribing video by default`() = runTest {
        fakeApi.liveResponses["studio"] = ChannelLiveResponse(
            channelId = "studio",
            roomName = "mumbo-studio",
            e2eeEnabled = false,
            whipAvailable = true,
            maxConcurrentStreams = 2,
            activeCount = 2,
            streams = listOf(stream("s1", "TR_1"), stream("s2", "TR_2")),
        )

        joinStudioChannel()

        val state = viewModel.uiState.value
        assertFalse(state.autoWatchLive)
        assertEquals(2, state.currentChannelLiveStreams.size)
        assertEquals(2, state.maxConcurrentLiveStreams)
        assertNull(state.watchedStreamId)
        assertTrue(state.subscribedStreamIds.isEmpty())
        assertTrue(fakeVoice.subscribedVideoTrackSids.isEmpty())

        // Explicit Watch subscribes only the selected track.
        viewModel.watchStream("s1")
        assertEquals("s1", viewModel.uiState.value.watchedStreamId)
        assertEquals(setOf("s1"), viewModel.uiState.value.subscribedStreamIds)
        assertEquals(setOf("TR_1"), fakeVoice.subscribedVideoTrackSids)

        // Watching a second stream keeps both within max_concurrent_streams = 2.
        viewModel.watchStream("s2")
        assertEquals("s2", viewModel.uiState.value.watchedStreamId)
        assertEquals(setOf("s1", "s2"), viewModel.uiState.value.subscribedStreamIds)
        assertEquals(setOf("TR_1", "TR_2"), fakeVoice.subscribedVideoTrackSids)

        // Stop watching unsubscribes track.
        viewModel.stopWatchingStream("s2")
        assertEquals("s1", viewModel.uiState.value.watchedStreamId)
        assertEquals(setOf("TR_1"), fakeVoice.subscribedVideoTrackSids)
    }

    @Test
    fun `E2EE channel blocks WHIP creation locally and surfaces screen share guidance`() = runTest {
        joinStudioChannel()
        viewModel.configureE2EE(E2EEConfig(passphrase = "test-passphrase-123"))
        viewModel.openGoLiveSheet(GoLiveTab.WHIP)
        advanceUntilIdle()

        viewModel.createWhipIngress(title = "Blocked Stream", preset = LiveStreamPreset.BYPASS)
        advanceUntilIdle()

        assertEquals(0, fakeApi.createWhipCallCount)
        assertNull(viewModel.uiState.value.ephemeralWhipSession)
        assertTrue(viewModel.uiState.value.goLiveError?.contains("Screen Share") == true)
    }

    @Test
    fun `WHIP error codes 409 e2ee_ingress_forbidden and live_stream_limit_reached are mapped`() = runTest {
        joinStudioChannel()
        viewModel.openGoLiveSheet(GoLiveTab.WHIP)
        advanceUntilIdle()

        fakeApi.failNextCreateWhipWith = MumboApiException.HttpError(
            statusCode = 409,
            code = "e2ee_ingress_forbidden",
            detailMessage = "forbidden",
        )
        viewModel.createWhipIngress()
        advanceUntilIdle()
        assertTrue(viewModel.uiState.value.goLiveError?.contains("end-to-end encrypted") == true)

        fakeApi.failNextCreateWhipWith = MumboApiException.HttpError(
            statusCode = 409,
            code = "live_stream_limit_reached",
            detailMessage = "limit",
        )
        viewModel.createWhipIngress()
        advanceUntilIdle()
        assertTrue(viewModel.uiState.value.goLiveError?.contains("maximum number of concurrent live streams") == true)
    }

    @Test
    fun `ephemeralWhipSession is redacted and wiped on closeGoLiveSheet leave disconnect and onCleared`() = runTest {
        val secretKey = "whip_secret_volatile_key"
        fakeApi.nextWhipSecret = secretKey
        joinStudioChannel()

        // 1. Wipe on closeGoLiveSheet
        viewModel.openGoLiveSheet(GoLiveTab.WHIP)
        viewModel.createWhipIngress(title = "Session 1")
        advanceUntilIdle()
        val session1 = viewModel.uiState.value.ephemeralWhipSession
        assertNotNull(session1)
        assertFalse(session1!!.toString().contains(secretKey))
        assertEquals(secretKey, session1.streamKey)
        viewModel.closeGoLiveSheet()
        assertTrue(session1.isWiped)
        assertEquals("", session1.streamKey)
        assertNull(viewModel.uiState.value.ephemeralWhipSession)

        // 2. Wipe on leaveChannel
        viewModel.openGoLiveSheet(GoLiveTab.WHIP)
        viewModel.createWhipIngress(title = "Session 2")
        advanceUntilIdle()
        val session2 = viewModel.uiState.value.ephemeralWhipSession!!
        viewModel.leaveChannel()
        advanceUntilIdle()
        assertTrue(session2.isWiped)
        assertNull(viewModel.uiState.value.ephemeralWhipSession)

        // 3. Wipe on disconnectFromServer
        val studio = viewModel.uiState.value.channels.first { it.id == "studio" }
        viewModel.joinChannel(studio)
        advanceUntilIdle()
        viewModel.openGoLiveSheet(GoLiveTab.WHIP)
        viewModel.createWhipIngress(title = "Session 3")
        advanceUntilIdle()
        val session3 = viewModel.uiState.value.ephemeralWhipSession!!
        viewModel.disconnectFromServer()
        advanceUntilIdle()
        assertTrue(session3.isWiped)
        assertNull(viewModel.uiState.value.ephemeralWhipSession)

        // 4. Wipe on ViewModel.onCleared()
        val store = ViewModelStore()
        val vm4 = ChannelSessionViewModel(
            voiceTransport = fakeVoice,
            apiClientFactory = { fakeApi },
        )
        store.put("live-test", vm4)
        vm4.connectToServer(ServerBookmark.LOCAL_DEV_DEFAULT)
        advanceUntilIdle()
        vm4.joinChannel(studio)
        advanceUntilIdle()
        vm4.openGoLiveSheet(GoLiveTab.WHIP)
        vm4.createWhipIngress(title = "Session 4")
        advanceUntilIdle()
        val session4 = vm4.uiState.value.ephemeralWhipSession!!
        assertFalse(session4.isWiped)
        store.clear()
        assertTrue(session4.isWiped)
        assertNull(vm4.uiState.value.ephemeralWhipSession)
    }

    @Test
    fun `live_stream SSE events add update and remove streams and unsubscribe ended video`() = runTest {
        joinStudioChannel()
        val s1 = stream("s_sse", "TR_SSE")
        fakeApi.sseEvents.emit(
            PublicEvent(
                id = 10,
                timestamp = "2026-12-25T16:00:00Z",
                type = PublicEvent.TYPE_LIVE_STREAM_STARTED,
                channelId = "studio",
                liveStream = s1,
            ),
        )
        advanceUntilIdle()
        assertEquals(1, viewModel.uiState.value.activeLiveCountForChannel("studio"))

        viewModel.watchStream("s_sse")
        assertEquals(setOf("TR_SSE"), fakeVoice.subscribedVideoTrackSids)

        fakeApi.sseEvents.emit(
            PublicEvent(
                id = 11,
                timestamp = "2026-12-25T16:02:00Z",
                type = PublicEvent.TYPE_LIVE_STREAM_ENDED,
                channelId = "studio",
                liveStream = s1.copy(status = LiveStreamStatus.ENDING),
            ),
        )
        advanceUntilIdle()
        assertEquals(0, viewModel.uiState.value.activeLiveCountForChannel("studio"))
        assertNull(viewModel.uiState.value.watchedStreamId)
        assertTrue(fakeVoice.subscribedVideoTrackSids.isEmpty())
    }

    @Test
    fun `independent stream audio volume and mute forward to VoiceTransport`() = runTest {
        fakeApi.liveResponses["studio"] = ChannelLiveResponse(
            channelId = "studio",
            roomName = "mumbo-studio",
            streams = listOf(stream("s1", "TR_1")),
        )
        joinStudioChannel()
        viewModel.watchStream("s1")
        viewModel.setStreamAudioVolume("s1", 1.5f)
        viewModel.setStreamAudioMuted("s1", true)

        assertEquals(1.5f, viewModel.uiState.value.streamAudioOverride("s1").volume, 0.001f)
        assertTrue(viewModel.uiState.value.streamAudioOverride("s1").isMuted)
        assertEquals(1.5f, fakeVoice.streamAudioVolumes["TR_1"] ?: 0f, 0.001f)
        assertTrue("TR_1" in fakeVoice.streamAudioMutedSids)
    }

    @Test
    fun `deleting active channel locally or via SSE wipes WHIP secret and prunes live state`() = runTest {
        // 1. Local deleteChannel on active channel
        fakeApi.liveResponses["studio"] = ChannelLiveResponse(
            channelId = "studio",
            roomName = "mumbo-studio",
            streams = listOf(stream("s_del_1", "TR_DEL_1")),
        )
        fakeApi.nextWhipSecret = "whip_secret_delete_local"
        joinStudioChannel()
        viewModel.watchStream("s_del_1")
        viewModel.openGoLiveSheet(GoLiveTab.WHIP)
        viewModel.createWhipIngress(title = "Before Local Delete")
        advanceUntilIdle()
        val sessionLocal = viewModel.uiState.value.ephemeralWhipSession!!
        assertEquals(setOf("TR_DEL_1"), fakeVoice.subscribedVideoTrackSids)

        viewModel.deleteChannel("studio")
        advanceUntilIdle()
        assertTrue(sessionLocal.isWiped)
        assertNull(viewModel.uiState.value.ephemeralWhipSession)
        assertNull(viewModel.uiState.value.watchedStreamId)
        assertTrue(viewModel.uiState.value.subscribedStreamIds.isEmpty())
        assertTrue(viewModel.uiState.value.streamAudioOverrides.isEmpty())
        assertFalse(viewModel.uiState.value.showGoLiveSheet)
        assertTrue(fakeVoice.subscribedVideoTrackSids.isEmpty())
        assertFalse(viewModel.uiState.value.liveStreamsByChannel.containsKey("studio"))
        assertFalse(viewModel.uiState.value.liveConfigByChannel.containsKey("studio"))

        // 2. Remote PublicEvent.TYPE_CHANNEL_DELETED on active channel
        val studio = Channel(id = "studio", parentId = "root", name = "Studio A", roomName = "mumbo-studio", createdAt = "2026-12-25T00:00:00Z")
        fakeApi.liveResponses["studio"] = ChannelLiveResponse(
            channelId = "studio",
            roomName = "mumbo-studio",
            streams = listOf(stream("s_del_2", "TR_DEL_2")),
        )
        fakeApi.nextWhipSecret = "whip_secret_delete_sse"
        viewModel.joinChannel(studio)
        advanceUntilIdle()
        viewModel.watchStream("s_del_2")
        viewModel.openGoLiveSheet(GoLiveTab.WHIP)
        viewModel.createWhipIngress(title = "Before SSE Delete")
        advanceUntilIdle()
        val sessionSse = viewModel.uiState.value.ephemeralWhipSession!!
        assertEquals(setOf("TR_DEL_2"), fakeVoice.subscribedVideoTrackSids)

        fakeApi.sseEvents.emit(
            PublicEvent(
                id = 20,
                timestamp = "2026-12-25T16:10:00Z",
                type = PublicEvent.TYPE_CHANNEL_DELETED,
                channelId = "studio",
            ),
        )
        advanceUntilIdle()
        assertTrue(sessionSse.isWiped)
        assertNull(viewModel.uiState.value.ephemeralWhipSession)
        assertNull(viewModel.uiState.value.activeChannelId)
        assertNull(viewModel.uiState.value.watchedStreamId)
        assertTrue(viewModel.uiState.value.subscribedStreamIds.isEmpty())
        assertTrue(fakeVoice.subscribedVideoTrackSids.isEmpty())
        assertFalse(viewModel.uiState.value.liveStreamsByChannel.containsKey("studio"))
        assertFalse(viewModel.uiState.value.liveConfigByChannel.containsKey("studio"))
    }

    private suspend fun joinStudioChannel() {
        viewModel.connectToServer(ServerBookmark.LOCAL_DEV_DEFAULT)
        testDispatcher.scheduler.advanceUntilIdle()
        val studio = viewModel.uiState.value.channels.first { it.id == "studio" }
        viewModel.joinChannel(studio)
        testDispatcher.scheduler.advanceUntilIdle()
    }

    private fun stream(id: String, trackSid: String) = LiveStream(
        streamId = id,
        channelId = "studio",
        roomName = "mumbo-studio",
        source = LiveStreamSource.SCREEN_SHARE,
        participantIdentity = "bob-$id",
        title = "Stream $id",
        preset = LiveStreamPreset.P1080_60,
        status = LiveStreamStatus.LIVE,
        trackSid = trackSid,
        hasAudio = true,
        hasVideo = true,
    )
}

private class FakeLiveMumboApiClient : MumboControlPlaneClient {
    val sseEvents = MutableSharedFlow<PublicEvent>(extraBufferCapacity = 16)
    val liveResponses = mutableMapOf<String, ChannelLiveResponse>()
    var createWhipCallCount = 0
    var failNextCreateWhipWith: Throwable? = null
    var nextWhipSecret = "whip_secret_placeholder"

    private val channels = listOf(
        Channel(id = "root", parentId = null, name = "Root", roomName = "mumbo-root", createdAt = "2026-12-25T00:00:00Z"),
        Channel(id = "studio", parentId = "root", name = "Studio A", roomName = "mumbo-studio", createdAt = "2026-12-25T00:00:00Z"),
    )

    override suspend fun healthz(): HealthResponse = HealthResponse("ok")

    override suspend fun getServerInfo(): ServerInfo = ServerInfo(
        name = "Demo Server",
        version = "0.1.0",
        protocolVersion = "1",
        livekitUrl = "ws://localhost:7880",
        rootChannelId = "root",
        channelCount = channels.size,
    )

    override suspend fun listChannels(): List<Channel> = channels

    override suspend fun createChannel(request: CreateChannelRequest): Channel =
        throw UnsupportedOperationException()

    override suspend fun deleteChannel(id: String) = Unit

    override suspend fun createChannelToken(channelId: String, request: CreateTokenRequest): JoinTokenResponse =
        JoinTokenResponse(
            url = "ws://localhost:7880",
            token = "join-jwt-placeholder",
            channelId = channelId,
            roomName = "mumbo-$channelId",
            identity = request.identity,
            displayName = request.displayName,
            expiresAt = "2026-12-25T23:00:00Z",
        )

    override suspend fun listPresence(): List<PresenceParticipant> = emptyList()

    override fun streamEvents(
        lastEventId: String?,
        types: List<String>,
        bearerToken: String?,
    ): Flow<PublicEvent> = sseEvents

    override suspend fun listChannelLiveStreams(
        channelId: String,
        bearerToken: String?,
    ): ChannelLiveResponse = liveResponses[channelId] ?: ChannelLiveResponse(
        channelId = channelId,
        roomName = "mumbo-$channelId",
        e2eeEnabled = false,
        whipAvailable = true,
        maxConcurrentStreams = 2,
        activeCount = 0,
        streams = emptyList(),
    )

    override suspend fun createWhipIngress(
        channelId: String,
        bearerToken: String,
        request: CreateWhipIngressRequest,
    ): CreateWhipIngressResponse {
        createWhipCallCount += 1
        failNextCreateWhipWith?.let {
            failNextCreateWhipWith = null
            throw it
        }
        return CreateWhipIngressResponse(
            ingressId = "IN_$createWhipCallCount",
            channelId = channelId,
            roomName = "mumbo-$channelId",
            participantIdentity = "whip-user",
            ownerIdentity = "mumbo-android",
            title = request.title.orEmpty(),
            preset = request.preset ?: LiveStreamPreset.BYPASS,
            enableTranscoding = (request.preset ?: LiveStreamPreset.BYPASS).enableTranscoding,
            whipUrl = "https://whip.demo.local/w",
            streamKey = nextWhipSecret,
            hasStreamKey = true,
            status = "pending",
            createdAt = "2026-12-25T16:00:00Z",
        )
    }

    override suspend fun deleteWhipIngress(
        channelId: String,
        bearerToken: String,
        ingressId: String,
    ): DeleteWhipIngressResponse = DeleteWhipIngressResponse(
        ingressId = ingressId,
        channelId = channelId,
        roomName = "mumbo-$channelId",
        deleted = true,
    )
}
