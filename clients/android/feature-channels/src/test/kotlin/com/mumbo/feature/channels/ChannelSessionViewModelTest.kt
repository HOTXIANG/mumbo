package com.mumbo.feature.channels

import com.mumbo.core.mcp.MediaConnectionQuality
import com.mumbo.core.mcp.MediaICEState
import com.mumbo.core.mcp.MediaQoSSnapshot
import com.mumbo.core.mcp.MediaTransportType
import com.mumbo.core.network.AttachmentCache
import com.mumbo.core.network.AttachmentDownloadResult
import com.mumbo.core.network.AttachmentResponse
import com.mumbo.core.network.AttachmentVariant
import com.mumbo.core.network.Channel
import com.mumbo.core.network.CreateChannelRequest
import com.mumbo.core.network.CreateMessageRequest
import com.mumbo.core.network.CreateTokenRequest
import com.mumbo.core.network.HealthResponse
import com.mumbo.core.network.JoinTokenResponse
import com.mumbo.core.network.MessageDto
import com.mumbo.core.network.MessageMutationResponse
import com.mumbo.core.network.MumboControlPlaneClient
import com.mumbo.core.network.PresenceParticipant
import com.mumbo.core.network.PublicEvent
import com.mumbo.core.network.ServerBookmark
import com.mumbo.core.network.ServerInfo
import com.mumbo.core.voice.AudioDeviceKind
import com.mumbo.core.voice.ChannelSwitchPhase
import com.mumbo.core.voice.E2EEConfig
import com.mumbo.core.voice.E2EEKeySize
import com.mumbo.core.voice.FakeVoiceTransport
import com.mumbo.core.voice.VoiceAudioDevice
import com.mumbo.core.voice.VoiceConnectionState
import com.mumbo.feature.channels.ui.NeoMumbleTokens
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.ExperimentalCoroutinesApi
import kotlinx.coroutines.flow.Flow
import kotlinx.coroutines.flow.MutableSharedFlow
import kotlinx.coroutines.flow.flow
import kotlinx.coroutines.test.StandardTestDispatcher
import kotlinx.coroutines.test.advanceUntilIdle
import kotlinx.coroutines.test.resetMain
import kotlinx.coroutines.test.runTest
import kotlinx.coroutines.test.setMain
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Before
import org.junit.Test

@OptIn(ExperimentalCoroutinesApi::class)
class ChannelSessionViewModelTest {

    private val testDispatcher = StandardTestDispatcher()
    private lateinit var fakeApi: FakeMumboApiClient
    private lateinit var fakeVoice: FakeVoiceTransport
    private lateinit var viewModel: ChannelSessionViewModel

    @Before
    fun setUp() {
        Dispatchers.setMain(testDispatcher)
        fakeApi = FakeMumboApiClient()
        fakeVoice = FakeVoiceTransport()
        viewModel = ChannelSessionViewModel(
            voiceTransport = fakeVoice,
            apiClientFactory = { fakeApi },
        )
    }

    @After
    fun tearDown() {
        Dispatchers.resetMain()
    }

    @Test
    fun `connectToServer loads server info channels and presence`() = runTest {
        viewModel.connectToServer(ServerBookmark.LOCAL_DEV_DEFAULT)
        advanceUntilIdle()

        val state = viewModel.uiState.value
        assertEquals("Mumbo", state.serverInfo?.name)
        assertEquals(2, state.channels.size)
        assertEquals("root", state.selectedChannelId)
        assertEquals(1, state.presenceParticipants.size)
        assertFalse(state.isLoading)
    }

    @Test
    fun `joinChannel fetches token and connects VoiceTransport`() = runTest {
        viewModel.connectToServer(ServerBookmark.LOCAL_DEV_DEFAULT)
        advanceUntilIdle()

        val general = viewModel.uiState.value.channels.first { it.id == "general" }
        viewModel.joinChannel(general)
        advanceUntilIdle()

        val state = viewModel.uiState.value
        assertEquals("general", state.activeChannelId)
        assertEquals(VoiceConnectionState.Connected("mumbo-general"), state.connectionState)
        assertEquals(1, fakeVoice.connectCallCount)
        assertEquals("mumbo-android", fakeVoice.lastJoinToken?.identity)

        viewModel.leaveChannel()
        advanceUntilIdle()
        assertNull(viewModel.uiState.value.activeChannelId)
        assertEquals(VoiceConnectionState.Disconnected, viewModel.uiState.value.connectionState)
    }

    @Test
    fun `PTT mode mutes until pressed and restores on release`() = runTest {
        viewModel.connectToServer(ServerBookmark.LOCAL_DEV_DEFAULT)
        advanceUntilIdle()
        viewModel.joinChannel(viewModel.uiState.value.channels.first { it.id == "general" })
        advanceUntilIdle()

        viewModel.setTransmitMode(TransmitMode.PTT)
        advanceUntilIdle()
        assertTrue(viewModel.uiState.value.isMuted)

        viewModel.setPttPressed(true)
        advanceUntilIdle()
        assertFalse(viewModel.uiState.value.isMuted)

        viewModel.setPttPressed(false)
        advanceUntilIdle()
        assertTrue(viewModel.uiState.value.isMuted)
    }

    @Test
    fun `create and delete channel refreshes channel tree`() = runTest {
        viewModel.connectToServer(ServerBookmark.LOCAL_DEV_DEFAULT)
        advanceUntilIdle()

        viewModel.createChannel(parentId = "root", name = "Gaming")
        advanceUntilIdle()
        assertTrue(viewModel.uiState.value.channels.any { it.name == "Gaming" })

        val createdId = viewModel.uiState.value.channels.first { it.name == "Gaming" }.id
        viewModel.deleteChannel(createdId)
        advanceUntilIdle()
        assertFalse(viewModel.uiState.value.channels.any { it.id == createdId })
    }

    @Test
    fun `SSE events incrementally update channels and presence`() = runTest {
        viewModel.connectToServer(ServerBookmark.LOCAL_DEV_DEFAULT)
        advanceUntilIdle()

        fakeApi.sseEvents.emit(
            PublicEvent(
                id = 1L,
                timestamp = "2026-12-24T12:10:00Z",
                type = PublicEvent.TYPE_CHANNEL_CREATED,
                channelId = "music",
                channel = Channel(
                    id = "music",
                    parentId = "root",
                    name = "Music",
                    position = 2,
                    roomName = "mumbo-music",
                    createdAt = "2026-12-24T12:10:00Z",
                ),
            ),
        )
        advanceUntilIdle()
        assertTrue(viewModel.uiState.value.channels.any { it.id == "music" })

        fakeApi.sseEvents.emit(
            PublicEvent(
                id = 2L,
                timestamp = "2026-12-24T12:10:05Z",
                type = PublicEvent.TYPE_PRESENCE_UPDATED,
                channelId = "music",
                participants = listOf(
                    PresenceParticipant(
                        identity = "bob",
                        displayName = "Bob",
                        channelId = "music",
                        roomName = "mumbo-music",
                        isMuted = true,
                        joinedAt = "2026-12-24T12:10:05Z",
                    ),
                ),
            ),
        )
        advanceUntilIdle()
        assertTrue(viewModel.uiState.value.presenceParticipants.any { it.identity == "bob" })

        fakeApi.sseEvents.emit(
            PublicEvent(
                id = 3L,
                timestamp = "2026-12-24T12:10:10Z",
                type = PublicEvent.TYPE_CHANNEL_DELETED,
                channelId = "music",
            ),
        )
        advanceUntilIdle()
        assertFalse(viewModel.uiState.value.channels.any { it.id == "music" })
        assertFalse(viewModel.uiState.value.presenceParticipants.any { it.channelId == "music" })
    }

    @Test
    fun `propagates recording state audio device selection and E2EE rotation`() = runTest {
        fakeVoice.setAudioDevices(
            listOf(
                VoiceAudioDevice("earpiece", "Earpiece", AudioDeviceKind.EARPIECE, isSelected = true),
                VoiceAudioDevice("speaker", "Speaker", AudioDeviceKind.SPEAKERPHONE, isSelected = false),
            ),
            selectedId = "earpiece",
        )
        fakeVoice.setRecording(true)
        advanceUntilIdle()

        assertTrue(viewModel.uiState.value.isRecording)
        assertEquals("earpiece", viewModel.uiState.value.selectedAudioDeviceId)

        viewModel.selectAudioDevice("speaker")
        advanceUntilIdle()
        assertEquals("speaker", viewModel.uiState.value.selectedAudioDeviceId)

        viewModel.configureE2EE(E2EEConfig(passphrase = "room-secret", keySize = E2EEKeySize.BITS_256))
        advanceUntilIdle()
        assertTrue(viewModel.uiState.value.e2eeEnabled)
        assertEquals(1, viewModel.rotateE2EEKey())
    }

    @Test
    fun `releasePtt immediately releases transmission and is idempotent`() = runTest {
        viewModel.connectToServer(ServerBookmark.LOCAL_DEV_DEFAULT)
        advanceUntilIdle()
        viewModel.joinChannel(viewModel.uiState.value.channels.first { it.id == "general" })
        advanceUntilIdle()

        viewModel.setTransmitMode(TransmitMode.PTT)
        advanceUntilIdle()
        viewModel.setPttPressed(true)
        advanceUntilIdle()
        assertTrue(viewModel.uiState.value.isPttPressed)
        assertFalse(viewModel.uiState.value.isMuted)

        // Simulates Activity onPause / onStop / composable dispose
        viewModel.releasePtt()
        advanceUntilIdle()
        assertFalse(viewModel.uiState.value.isPttPressed)
        assertTrue(viewModel.uiState.value.isMuted)

        // Second call is a safe no-op
        viewModel.releasePtt()
        advanceUntilIdle()
        assertFalse(viewModel.uiState.value.isPttPressed)
        assertTrue(viewModel.uiState.value.isMuted)
    }

    @Test
    fun `disconnectFromServer releases PTT and clears mediaQoS and chat state`() = runTest {
        viewModel.connectToServer(ServerBookmark.LOCAL_DEV_DEFAULT)
        advanceUntilIdle()
        viewModel.joinChannel(viewModel.uiState.value.channels.first { it.id == "general" })
        advanceUntilIdle()
        viewModel.setTransmitMode(TransmitMode.PTT)
        advanceUntilIdle()
        viewModel.setPttPressed(true)
        viewModel.sendChatMessage("hello room")
        fakeVoice.emitMediaQoS(
            MediaQoSSnapshot(
                connectionQuality = MediaConnectionQuality.EXCELLENT,
                rttMs = 32.0,
                jitterMs = 4.2,
                packetLossRatio = 0.0,
                bitrateKbps = 48.0,
                audioCodec = "opus",
                transportType = MediaTransportType.UDP,
                iceState = MediaICEState.CONNECTED,
                updatedAt = "2026-12-24T12:10:00Z",
            ),
        )
        advanceUntilIdle()
        assertEquals(32.0, viewModel.uiState.value.mediaQoS?.rttMs)
        assertTrue(viewModel.uiState.value.currentChatMessages.any { it.body == "hello room" })

        viewModel.disconnectFromServer()
        advanceUntilIdle()
        assertFalse(viewModel.uiState.value.isPttPressed)
        assertNull(viewModel.uiState.value.mediaQoS)
        assertTrue(viewModel.uiState.value.chatMessagesByChannel.isEmpty())
        assertEquals(ChannelTab.CHANNELS, viewModel.uiState.value.activeTab)
    }

    @Test
    fun `VAD audio settings enforce threshold gap and clamp ranges`() = runTest {
        viewModel.updateVadDetectionMode(VadDetectionMode.SIGNAL_TO_NOISE)
        viewModel.updateVadThresholds(lower = 0.80f, upper = 0.81f)
        viewModel.updateSilenceHoldMs(999)
        viewModel.updateMicVolume(5.0f)
        viewModel.setStereoInput(true)

        val settings = viewModel.uiState.value.audioSettings
        assertEquals(VadDetectionMode.SIGNAL_TO_NOISE, settings.detectionMode)
        assertTrue(settings.upperThreshold - settings.lowerThreshold >= AudioSettingsState.MIN_THRESHOLD_GAP - 0.0001f)
        assertEquals(AudioSettingsState.MAX_SILENCE_HOLD_MS, settings.silenceHoldMs)
        assertEquals(AudioSettingsState.MAX_MIC_VOLUME, settings.micVolume, 0.0001f)
        assertTrue(settings.stereoInput)

        viewModel.updateSilenceHoldMs(-50)
        viewModel.updateMicVolume(-1f)
        assertEquals(AudioSettingsState.MIN_SILENCE_HOLD_MS, viewModel.uiState.value.audioSettings.silenceHoldMs)
        assertEquals(AudioSettingsState.MIN_MIC_VOLUME, viewModel.uiState.value.audioSettings.micVolume, 0.0001f)
    }

    @Test
    fun `per-user audio overrides apply magnetic snap local mute and reset`() = runTest {
        // Within ±0.025 of 1.0 snaps back to 1.0 (default)
        viewModel.setUserVolume("alice", 1.02f)
        assertEquals(1.0f, viewModel.uiState.value.userAudioOverride("alice").volume, 0.0001f)
        assertTrue(viewModel.uiState.value.userAudioOverrides.isEmpty())

        // Outside snap band stores exact value clamped to [0, 3]
        viewModel.setUserVolume("alice", 2.4f)
        assertEquals(2.4f, viewModel.uiState.value.userAudioOverride("alice").volume, 0.0001f)
        viewModel.setUserVolume("alice", 9.0f)
        assertEquals(UserAudioOverride.MAX_VOLUME, viewModel.uiState.value.userAudioOverride("alice").volume, 0.0001f)

        viewModel.setUserLocallyMuted("alice", true)
        assertTrue(viewModel.uiState.value.userAudioOverride("alice").isLocallyMuted)

        viewModel.resetUserAudio("alice")
        assertTrue(viewModel.uiState.value.userAudioOverride("alice").isDefault)
    }

    @Test
    fun `room chat ignores blank input and isolates messages per channel`() = runTest {
        viewModel.connectToServer(ServerBookmark.LOCAL_DEV_DEFAULT)
        advanceUntilIdle()

        viewModel.selectChannel("general")
        viewModel.sendChatMessage("   ")
        assertTrue(viewModel.uiState.value.currentChatMessages.isEmpty())

        viewModel.sendChatMessage("hi general")
        assertEquals(1, viewModel.uiState.value.currentChatMessages.size)
        assertEquals("hi general", viewModel.uiState.value.currentChatMessages.first().body)
        assertTrue(viewModel.uiState.value.currentChatMessages.first().isLocal)

        viewModel.selectChannel("root")
        assertFalse(viewModel.uiState.value.currentChatMessages.any { it.body == "hi general" })
    }

    @Test
    fun `split layout hysteresis and latency color thresholds match NeoMumble tokens`() {
        assertFalse(NeoMumbleTokens.resolveSplitLayout(601f, currentlySplit = true))
        assertTrue(NeoMumbleTokens.resolveSplitLayout(610f, currentlySplit = true))
        assertFalse(NeoMumbleTokens.resolveSplitLayout(610f, currentlySplit = false))
        assertTrue(NeoMumbleTokens.resolveSplitLayout(627f, currentlySplit = false))

        val dark = NeoMumbleTokens.DarkPalette
        assertEquals(dark.activeGreen, NeoMumbleTokens.latencyColor(125.0, dark))
        assertEquals(dark.warningYellow, NeoMumbleTokens.latencyColor(126.0, dark))
        assertEquals(dark.warningYellow, NeoMumbleTokens.latencyColor(250.0, dark))
        assertEquals(dark.dangerRed, NeoMumbleTokens.latencyColor(251.0, dark))
    }

    @Test
    fun `cold start ViewModel construction performs no voice connect or mic side effects`() {
        val freshVoice = FakeVoiceTransport()
        val freshVm = ChannelSessionViewModel(
            voiceTransport = freshVoice,
            apiClientFactory = { fakeApi },
        )
        assertEquals(0, freshVoice.connectCallCount)
        assertNull(freshVm.uiState.value.activeBookmark)
        assertNull(freshVm.uiState.value.activeChannelId)
        assertFalse(freshVm.uiState.value.isPttPressed)
    }

    @Test
    fun `pending attachment lifecycle supports upload retry remove and empty-body send`() = runTest {
        val cache = AttachmentCache()
        val vm = ChannelSessionViewModel(
            voiceTransport = fakeVoice,
            apiClientFactory = { fakeApi },
            attachmentCache = cache,
            imageCompressor = { bytes, name, _ ->
                CompressedImageResult(
                    bytes = bytes,
                    mimeType = "image/jpeg",
                    filename = name,
                    width = 100,
                    height = 80,
                    previewBytes = bytes,
                )
            },
        )
        vm.connectToServer(ServerBookmark.LOCAL_DEV_DEFAULT)
        advanceUntilIdle()
        vm.joinChannel(vm.uiState.value.channels.first { it.id == "general" })
        advanceUntilIdle()

        // First upload fails, retry succeeds
        fakeApi.failNextUpload = true
        vm.addPendingImage(byteArrayOf(1, 2, 3), "photo.png", "image/png")
        advanceUntilIdle()
        val failedItem = vm.uiState.value.pendingAttachments.single()
        assertEquals(PendingAttachmentStatus.Failed, failedItem.status)

        vm.retryPendingAttachment(failedItem.localId)
        advanceUntilIdle()
        val readyItem = vm.uiState.value.pendingAttachments.single()
        assertEquals(PendingAttachmentStatus.Ready, readyItem.status)
        val uploadedId = readyItem.attachmentId!!

        // Add and remove second pending item
        vm.addPendingImage(byteArrayOf(4, 5, 6), "remove.png", "image/png")
        advanceUntilIdle()
        assertEquals(2, vm.uiState.value.pendingAttachments.size)
        val secondId = vm.uiState.value.pendingAttachments.last().localId
        vm.removePendingAttachment(secondId)
        assertEquals(1, vm.uiState.value.pendingAttachments.size)

        // Send with empty text body succeeds when a ready attachment exists
        vm.sendChatMessage("   ")
        advanceUntilIdle()
        assertTrue(vm.uiState.value.pendingAttachments.isEmpty())
        val sentLocal = vm.uiState.value.currentChatMessages.last()
        assertEquals("", sentLocal.body)
        assertEquals(listOf(uploadedId), sentLocal.attachmentIds)
        assertEquals(listOf(uploadedId), fakeApi.lastSentMessage?.attachmentIds)

        // Download caches with ETag and handles 304 Not Modified
        val firstBytes = vm.loadAttachmentBytes(uploadedId, AttachmentVariant.THUMB)
        assertEquals(4, firstBytes.size)
        assertEquals(1, cache.entryCount)
        val secondBytes = vm.loadAttachmentBytes(uploadedId, AttachmentVariant.THUMB)
        assertEquals(4, secondBytes.size)
        assertEquals("\"etag-1\"", fakeApi.lastIfNoneMatch)

        // Leaving channel clears token and attachment cache
        vm.leaveChannel()
        advanceUntilIdle()
        assertEquals(0, cache.entryCount)
    }

    @Test
    fun `rapid channel switches A B C cancel stale requests and commit only C`() = runTest {
        viewModel.connectToServer(ServerBookmark.LOCAL_DEV_DEFAULT)
        advanceUntilIdle()
        viewModel.createChannel(parentId = "root", name = "Alpha")
        viewModel.createChannel(parentId = "root", name = "Beta")
        viewModel.createChannel(parentId = "root", name = "Gamma")
        advanceUntilIdle()

        val alpha = viewModel.uiState.value.channels.first { it.id == "alpha" }
        val beta = viewModel.uiState.value.channels.first { it.id == "beta" }
        val gamma = viewModel.uiState.value.channels.first { it.id == "gamma" }

        val gateA = CompletableDeferred<Unit>()
        val gateB = CompletableDeferred<Unit>()
        val gateC = CompletableDeferred<Unit>()
        fakeApi.tokenGates["alpha"] = gateA
        fakeApi.tokenGates["beta"] = gateB
        fakeApi.tokenGates["gamma"] = gateC

        viewModel.joinChannel(alpha)
        testScheduler.runCurrent() // Ensure alpha enters createChannelToken and suspends on gateA.
        assertEquals("alpha", viewModel.uiState.value.switchStatus.targetChannelId)
        assertEquals("Alpha", viewModel.uiState.value.switchStatus.targetChannelName)
        assertEquals(ChannelSwitchPhase.REQUESTING_TOKEN, viewModel.uiState.value.switchStatus.phase)
        assertNull(viewModel.uiState.value.activeChannelId)

        viewModel.joinChannel(beta)
        testScheduler.runCurrent() // Ensure beta enters createChannelToken and suspends on gateB.
        assertEquals("beta", viewModel.uiState.value.switchStatus.targetChannelId)
        assertNull(viewModel.uiState.value.activeChannelId)

        viewModel.joinChannel(gamma)
        testScheduler.runCurrent() // Ensure gamma enters createChannelToken and suspends on gateC.
        assertEquals("gamma", viewModel.uiState.value.switchStatus.targetChannelId)
        assertNull(viewModel.uiState.value.activeChannelId)

        // Complete out of order: A -> B -> C
        gateA.complete(Unit)
        gateB.complete(Unit)
        advanceUntilIdle()
        // Neither A nor B may commit activeChannelId.
        assertNull(viewModel.uiState.value.activeChannelId)
        assertEquals(0, fakeVoice.connectCallCount)

        gateC.complete(Unit)
        advanceUntilIdle()
        assertEquals("gamma", viewModel.uiState.value.activeChannelId)
        assertEquals(1, fakeVoice.connectCallCount)
        assertEquals("mumbo-gamma", fakeVoice.lastJoinToken?.roomName)
        assertEquals(ChannelSwitchPhase.IDLE, viewModel.uiState.value.switchStatus.phase)
        assertTrue(viewModel.uiState.value.chatMessagesByChannel["gamma"].orEmpty().any { it.body == "Joined #Gamma" })
        assertTrue(viewModel.uiState.value.chatMessagesByChannel["alpha"].orEmpty().isEmpty())
        assertTrue(viewModel.uiState.value.chatMessagesByChannel["beta"].orEmpty().isEmpty())
    }

    @Test
    fun `refreshChannels uses isRefreshingChannels and does not toggle global isLoading`() = runTest {
        viewModel.connectToServer(ServerBookmark.LOCAL_DEV_DEFAULT)
        advanceUntilIdle()

        val refreshGate = CompletableDeferred<Unit>()
        fakeApi.listChannelsGate = refreshGate

        viewModel.refreshChannels()
        testScheduler.runCurrent()

        assertTrue(viewModel.uiState.value.isRefreshingChannels)
        assertFalse(viewModel.uiState.value.isLoading)

        refreshGate.complete(Unit)
        advanceUntilIdle()

        assertFalse(viewModel.uiState.value.isRefreshingChannels)
        assertFalse(viewModel.uiState.value.isLoading)
    }

    @Test
    fun `leaveChannel cancels in-flight switch without error toast`() = runTest {
        viewModel.connectToServer(ServerBookmark.LOCAL_DEV_DEFAULT)
        advanceUntilIdle()

        val general = viewModel.uiState.value.channels.first { it.id == "general" }
        val gate = CompletableDeferred<Unit>()
        fakeApi.tokenGates["general"] = gate

        viewModel.joinChannel(general)
        assertTrue(viewModel.uiState.value.switchStatus.isActive)

        viewModel.leaveChannel()
        assertEquals(ChannelSwitchPhase.IDLE, viewModel.uiState.value.switchStatus.phase)
        assertTrue(fakeVoice.cancelChannelSwitchCallCount >= 1)

        gate.complete(Unit)
        advanceUntilIdle()

        assertNull(viewModel.uiState.value.activeChannelId)
        assertEquals(0, fakeVoice.connectCallCount)
        assertEquals(ChannelSwitchPhase.IDLE, viewModel.uiState.value.switchStatus.phase)
        assertFalse(viewModel.uiState.value.feedback?.type == FeedbackType.Error)
    }

    @Test
    fun `join failure keeps prior activeChannelId and redacts raw JWT`() = runTest {
        viewModel.connectToServer(ServerBookmark.LOCAL_DEV_DEFAULT)
        advanceUntilIdle()
        viewModel.createChannel(parentId = "root", name = "Studio A")
        advanceUntilIdle()

        val general = viewModel.uiState.value.channels.first { it.id == "general" }
        val studio = viewModel.uiState.value.channels.first { it.id == "studio a" }
        viewModel.joinChannel(general)
        advanceUntilIdle()
        assertEquals("general", viewModel.uiState.value.activeChannelId)

        val secretJwt = "eyJhbGciOiJIUzI1NiJ9.eyJzdWIiOiJzdHVkaW8ifQ.secretSig999"
        fakeApi.tokenOverride = secretJwt
        fakeVoice.failNextConnectWith = IllegalStateException("SFU rejected token $secretJwt")

        viewModel.joinChannel(studio)
        advanceUntilIdle()

        val state = viewModel.uiState.value
        assertEquals("general", state.activeChannelId)
        assertEquals(ChannelSwitchPhase.FAILED, state.switchStatus.phase)
        assertEquals("Studio A", state.switchStatus.targetChannelName)
        assertFalse(state.switchStatus.errorMessage.orEmpty().contains(secretJwt))
        assertTrue(state.switchStatus.errorMessage.orEmpty().contains("<redacted>"))
        assertFalse(state.switchStatus.toString().contains(secretJwt))

        viewModel.dismissChannelSwitch()
        assertEquals(ChannelSwitchPhase.IDLE, viewModel.uiState.value.switchStatus.phase)
    }

    private class FakeMumboApiClient : MumboControlPlaneClient {
        val sseEvents = MutableSharedFlow<PublicEvent>(extraBufferCapacity = 16)
        var failSseWith: Throwable? = null
        var failNextUpload: Boolean = false
        var lastSentMessage: CreateMessageRequest? = null
        var lastIfNoneMatch: String? = null
        var listChannelsGate: CompletableDeferred<Unit>? = null
        val tokenGates = mutableMapOf<String, CompletableDeferred<Unit>>()
        var tokenOverride: String? = null
        private val testAttachmentId = "att_0123456789abcdef0123456789abcdef"
        private val channels = mutableListOf(
            Channel(
                id = "root",
                parentId = null,
                name = "Root",
                position = 0,
                roomName = "mumbo-root",
                createdAt = "2026-12-24T12:00:00Z",
            ),
            Channel(
                id = "general",
                parentId = "root",
                name = "General",
                position = 1,
                roomName = "mumbo-general",
                createdAt = "2026-12-24T12:01:00Z",
            ),
        )

        override suspend fun healthz(): HealthResponse = HealthResponse("ok")

        override suspend fun getServerInfo(): ServerInfo = ServerInfo(
            name = "Mumbo",
            version = "0.1.0",
            protocolVersion = "1",
            livekitUrl = "ws://10.0.2.2:7880",
            rootChannelId = "root",
            channelCount = channels.size,
        )

        override suspend fun listChannels(): List<Channel> {
            listChannelsGate?.await()
            return channels.toList()
        }

        override suspend fun createChannel(request: CreateChannelRequest): Channel {
            val channel = Channel(
                id = request.name.lowercase(),
                parentId = request.parentId,
                name = request.name,
                description = request.description,
                position = request.position,
                maxUsers = request.maxUsers,
                roomName = "mumbo-${request.name.lowercase()}",
                createdAt = "2026-12-24T12:05:00Z",
            )
            channels.add(channel)
            return channel
        }

        override suspend fun deleteChannel(id: String) {
            channels.removeAll { it.id == id }
        }

        override suspend fun createChannelToken(
            channelId: String,
            request: CreateTokenRequest,
        ): JoinTokenResponse {
            tokenGates.remove(channelId)?.await()
            val channel = channels.first { it.id == channelId }
            return JoinTokenResponse(
                url = "ws://10.0.2.2:7880",
                token = tokenOverride ?: "jwt-test",
                channelId = channel.id,
                roomName = channel.roomName,
                identity = request.identity,
                displayName = request.displayName.ifBlank { request.identity },
                expiresAt = "2026-12-24T13:00:00Z",
            )
        }

        override suspend fun listPresence(): List<PresenceParticipant> = listOf(
            PresenceParticipant(
                identity = "alice",
                displayName = "Alice",
                channelId = "general",
                roomName = "mumbo-general",
                isMuted = false,
                joinedAt = "2026-12-24T12:02:00Z",
            ),
        )

        override fun streamEvents(
            lastEventId: String?,
            types: List<String>,
            bearerToken: String?,
        ): Flow<PublicEvent> {
            lastSseBearerToken = bearerToken
            sseTokensSeen.add(bearerToken)
            failSseWith?.let { err ->
                return flow { throw err }
            }
            return sseEvents
        }

        var lastSseBearerToken: String? = null
        val sseTokensSeen: MutableList<String?> = mutableListOf()

        override suspend fun uploadAttachment(
            joinToken: String,
            bytes: ByteArray,
            filename: String,
            mimeType: String,
            channelId: String?,
            recipientIdentity: String?,
        ): AttachmentResponse {
            if (failNextUpload) {
                failNextUpload = false
                throw RuntimeException("simulated upload failure")
            }
            return AttachmentResponse(
                id = testAttachmentId,
                mimeType = mimeType,
                width = 100,
                height = 80,
                sizeBytes = bytes.size.toLong(),
                url = "/api/v1/attachments/$testAttachmentId?variant=original",
                thumbUrl = "/api/v1/attachments/$testAttachmentId?variant=thumb",
                createdAt = "2026-12-25T00:00:00Z",
            )
        }

        override suspend fun downloadAttachment(
            joinToken: String,
            attachmentId: String,
            variant: AttachmentVariant,
            ifNoneMatch: String?,
        ): AttachmentDownloadResult {
            lastIfNoneMatch = ifNoneMatch
            return if (ifNoneMatch == "\"etag-1\"") {
                AttachmentDownloadResult.NotModified
            } else {
                AttachmentDownloadResult.Data(
                    bytes = byteArrayOf(1, 2, 3, 4),
                    mimeType = "image/jpeg",
                    eTag = "\"etag-1\"",
                )
            }
        }

        override suspend fun sendChannelMessage(
            joinToken: String,
            channelId: String,
            request: CreateMessageRequest,
        ): MessageMutationResponse {
            lastSentMessage = request
            return MessageMutationResponse(
                message = MessageDto(
                    id = "msg-1",
                    seq = 1L,
                    clientMsgId = request.clientMsgId,
                    channelId = channelId,
                    senderIdentity = request.senderIdentity ?: "mumbo-android",
                    senderDisplayName = request.senderDisplayName ?: "Android User",
                    body = request.body,
                    format = request.format,
                    attachmentIds = request.attachmentIds,
                    createdAt = java.time.Instant.ofEpochMilli(System.currentTimeMillis() + 1_000L).toString(),
                ),
                deduplicated = false,
            )
        }
    }
}
