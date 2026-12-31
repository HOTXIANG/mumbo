package com.mumbo.feature.channels

import androidx.lifecycle.ViewModelStore
import com.mumbo.core.mcp.MediaConnectionQuality
import com.mumbo.core.mcp.MediaICEState
import com.mumbo.core.mcp.MediaQoSSnapshot
import com.mumbo.core.mcp.MediaTransportType
import com.mumbo.core.network.AdminMoveRequest
import com.mumbo.core.network.AttachmentCache
import com.mumbo.core.network.AttachmentDownloadResult
import com.mumbo.core.network.AttachmentResponse
import com.mumbo.core.network.AttachmentUploadLimits
import com.mumbo.core.network.AttachmentVariant
import com.mumbo.core.network.Channel
import com.mumbo.core.network.CreateChannelRequest
import com.mumbo.core.network.CreateMessageRequest
import com.mumbo.core.network.CreateTokenRequest
import com.mumbo.core.network.DirectMessageListResponse
import com.mumbo.core.network.EffectivePermissions
import com.mumbo.core.network.HealthResponse
import com.mumbo.core.network.JoinTokenResponse
import com.mumbo.core.network.JoinTokenResult
import com.mumbo.core.network.MessageDto
import com.mumbo.core.network.MessageMutationResponse
import com.mumbo.core.network.MoveChannelParticipantRequest
import com.mumbo.core.network.MoveChannelParticipantResponse
import com.mumbo.core.network.MumboApiException
import com.mumbo.core.network.MumboControlPlaneClient
import com.mumbo.core.network.PresenceParticipant
import com.mumbo.core.network.PublicEvent
import com.mumbo.core.network.ServerBookmark
import com.mumbo.core.network.ServerInfo
import com.mumbo.core.network.TokenServerTiming
import com.mumbo.core.network.TypingStatusResponse
import com.mumbo.core.network.TypingUpdatedPayload
import com.mumbo.core.voice.AudioDeviceKind
import com.mumbo.core.voice.ChannelSwitchPhase
import com.mumbo.core.voice.E2EEConfig
import com.mumbo.core.voice.E2EEKeySize
import com.mumbo.core.voice.FakeVoiceTransport
import com.mumbo.core.voice.VoiceAudioDevice
import com.mumbo.core.voice.VoiceConnectionState
import com.mumbo.core.voice.VoiceParticipant
import com.mumbo.core.voice.VoiceTransport
import com.mumbo.feature.channels.camera.CameraTempFilePolicy
import com.mumbo.feature.channels.ui.NeoMumbleTokens
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.ExperimentalCoroutinesApi
import kotlinx.coroutines.NonCancellable
import kotlinx.coroutines.delay
import kotlinx.coroutines.flow.Flow
import kotlinx.coroutines.flow.MutableSharedFlow
import kotlinx.coroutines.flow.flow
import kotlinx.coroutines.launch
import kotlinx.coroutines.test.StandardTestDispatcher
import kotlinx.coroutines.test.advanceTimeBy
import kotlinx.coroutines.test.advanceUntilIdle
import kotlinx.coroutines.test.resetMain
import kotlinx.coroutines.test.runCurrent
import kotlinx.coroutines.test.runTest
import kotlinx.coroutines.test.setMain
import kotlinx.coroutines.withContext
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Before
import org.junit.Test
import java.io.File
import java.nio.file.Files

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
            ioDispatcher = testDispatcher,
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
    fun `only manual toggles can request a fresh microphone publication`() = runTest {
        val manualMutes = mutableListOf<Boolean>()
        val transport = object : VoiceTransport by fakeVoice {
            override suspend fun setUserMuted(muted: Boolean) {
                manualMutes += muted
                fakeVoice.setMuted(muted)
            }
        }
        val session = ChannelSessionViewModel(
            voiceTransport = transport,
            apiClientFactory = { fakeApi },
            ioDispatcher = testDispatcher,
        )
        session.toggleMute()
        advanceUntilIdle()
        session.toggleMute()
        advanceUntilIdle()
        session.setTransmitMode(TransmitMode.PTT)
        advanceUntilIdle()
        session.setPttPressed(true)
        advanceUntilIdle()
        session.setPttPressed(false)
        advanceUntilIdle()
        assertEquals(listOf(true, false), manualMutes)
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
    fun `disconnectFromServer resets activeTab from MESSAGES and clears channel and DM unreads`() = runTest {
        viewModel.connectToServer(ServerBookmark.LOCAL_DEV_DEFAULT)
        advanceUntilIdle()
        viewModel.joinChannel(viewModel.uiState.value.channels.first { it.id == "general" })
        advanceUntilIdle()

        // Accumulate a channel unread while on CHANNELS.
        fakeApi.sseEvents.emit(
            PublicEvent(
                id = 70L,
                timestamp = "2026-12-31T12:00:00Z",
                type = PublicEvent.TYPE_MESSAGE_CREATED,
                channelId = "general",
                message = MessageDto(
                    id = "msg_disconnect_ch",
                    seq = 70L,
                    channelId = "general",
                    senderIdentity = "alex",
                    senderDisplayName = "Alex",
                    body = "channel unread before disconnect",
                    createdAt = "2026-12-31T12:00:00Z",
                ),
            ),
        )
        advanceUntilIdle()

        // Open DM and switch back to CHANNELS so an incoming DM builds unread count.
        viewModel.openDirectConversation("alex", "Alex")
        advanceUntilIdle()
        viewModel.setActiveTab(ChannelTab.CHANNELS)
        fakeApi.sseEvents.emit(
            PublicEvent(
                id = 71L,
                timestamp = "2026-12-31T12:00:05Z",
                type = PublicEvent.TYPE_DIRECT_MESSAGE_CREATED,
                message = MessageDto(
                    id = "msg_disconnect_dm",
                    seq = 71L,
                    scope = "direct",
                    senderIdentity = "alex",
                    senderDisplayName = "Alex",
                    recipientIdentity = viewModel.uiState.value.effectiveLocalIdentity,
                    body = "dm unread before disconnect",
                    createdAt = "2026-12-31T12:00:05Z",
                ),
            ),
        )
        advanceUntilIdle()
        viewModel.setActiveTab(ChannelTab.MESSAGES)

        assertEquals(ChannelTab.MESSAGES, viewModel.uiState.value.activeTab)
        assertEquals("alex", viewModel.uiState.value.activeDirectPeer)
        assertEquals("Alex", viewModel.uiState.value.activeDirectPeerDisplayName)
        assertTrue(viewModel.uiState.value.unreadCountForChannel("general") > 0)
        assertTrue(viewModel.uiState.value.unreadCountForDirectPeer("alex") > 0)
        assertTrue(viewModel.uiState.value.totalUnreadCount >= 2)

        viewModel.disconnectFromServer()
        advanceUntilIdle()

        val afterDisconnect = viewModel.uiState.value
        assertEquals(ChannelTab.CHANNELS, afterDisconnect.activeTab)
        assertTrue(afterDisconnect.unreadCountsByChannel.isEmpty())
        assertTrue(afterDisconnect.directUnreadCountsByPeer.isEmpty())
        assertEquals(0, afterDisconnect.totalUnreadCount)
        assertNull(afterDisconnect.activeDirectPeer)
        assertNull(afterDisconnect.activeDirectPeerDisplayName)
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
            ioDispatcher = testDispatcher,
        )
        assertEquals(0, freshVoice.connectCallCount)
        assertNull(freshVm.uiState.value.activeBookmark)
        assertNull(freshVm.uiState.value.activeChannelId)
        assertFalse(freshVm.uiState.value.isPttPressed)
    }

    @Test
    fun `connectToServer fans out control-plane calls concurrently and prewarms SFU`() = runTest {
        val hStart = CompletableDeferred<Unit>()
        val iStart = CompletableDeferred<Unit>()
        val cStart = CompletableDeferred<Unit>()
        val pStart = CompletableDeferred<Unit>()
        val release = CompletableDeferred<Unit>()
        fakeApi.healthzStarted = hStart
        fakeApi.serverInfoStarted = iStart
        fakeApi.listChannelsStarted = cStart
        fakeApi.listPresenceStarted = pStart
        fakeApi.healthzGate = release
        fakeApi.serverInfoGate = release
        fakeApi.listChannelsGate = release
        fakeApi.listPresenceGate = release

        viewModel.connectToServer(ServerBookmark.LOCAL_DEV_DEFAULT)
        testScheduler.runCurrent()

        assertTrue(hStart.isCompleted)
        assertTrue(iStart.isCompleted)
        assertTrue(cStart.isCompleted)
        assertTrue(pStart.isCompleted)
        assertEquals(0, fakeVoice.connectCallCount)
        assertEquals(0, fakeApi.tokenCallCount)

        release.complete(Unit)
        advanceUntilIdle()

        assertEquals(listOf("ws://10.0.2.2:7880"), fakeApi.prewarmCalls)
        assertEquals("Mumbo", viewModel.uiState.value.serverInfo?.name)
        assertEquals(0, fakeVoice.connectCallCount)
        assertNull(viewModel.uiState.value.activeChannelId)
    }

    @Test
    fun `connectToServer tolerates SFU prewarm failure without failing connect`() = runTest {
        fakeApi.failPrewarm = true
        viewModel.connectToServer(ServerBookmark.LOCAL_DEV_DEFAULT)
        advanceUntilIdle()

        assertEquals(listOf("ws://10.0.2.2:7880"), fakeApi.prewarmCalls)
        assertEquals("Mumbo", viewModel.uiState.value.serverInfo?.name)
        assertFalse(viewModel.uiState.value.feedback?.type == FeedbackType.Error)
    }

    @Test
    fun `speculative auto-join token is consumed once and stays mic-free until join`() = runTest {
        fakeApi.serverTimingOverride = TokenServerTiming(aclMs = 0.2, conflictMs = 0.4, mintMs = 1.1)
        viewModel.connectToServer(ServerBookmark.LOCAL_DEV_DEFAULT, autoJoinChannelId = "general")
        advanceUntilIdle()

        // Connect itself must never touch voice transport or microphone.
        assertEquals(1, fakeApi.tokenCallCount)
        assertEquals(0, fakeVoice.connectCallCount)
        assertNull(viewModel.uiState.value.activeChannelId)

        val general = viewModel.uiState.value.channels.first { it.id == "general" }
        viewModel.joinChannel(general)
        advanceUntilIdle()

        // Speculative token reused without issuing a second token RPC.
        assertEquals(1, fakeApi.tokenCallCount)
        assertEquals("general", viewModel.uiState.value.activeChannelId)
        val timing = viewModel.channelSwitchState.value.timing
        assertEquals(0.2, timing?.serverAclMs ?: -1.0, 0.0001)
        assertEquals(0.4, timing?.serverConflictMs ?: -1.0, 0.0001)
        assertEquals(1.1, timing?.serverMintMs ?: -1.0, 0.0001)
        assertEquals(4.2, timing?.tokenMintMs ?: -1.0, 0.0001)
        assertTrue((timing?.serverConnectMs ?: -1.0) >= 0.0)
        assertTrue((timing?.timeToEnterMs ?: -1.0) >= 0.0)
    }

    @Test
    fun `speculative auto-join token failure falls back gracefully without error toast`() = runTest {
        fakeApi.failTokenForChannel = "general"
        viewModel.connectToServer(ServerBookmark.LOCAL_DEV_DEFAULT, autoJoinChannelId = "general")
        advanceUntilIdle()

        assertEquals("Mumbo", viewModel.uiState.value.serverInfo?.name)
        assertEquals(0, fakeVoice.connectCallCount)
        assertFalse(viewModel.uiState.value.feedback?.type == FeedbackType.Error)

        // Subsequent explicit join fetches a fresh token normally.
        fakeApi.failTokenForChannel = null
        val general = viewModel.uiState.value.channels.first { it.id == "general" }
        viewModel.joinChannel(general)
        advanceUntilIdle()

        assertEquals(2, fakeApi.tokenCallCount)
        assertEquals("general", viewModel.uiState.value.activeChannelId)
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
            ioDispatcher = testDispatcher,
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
        assertEquals("alpha", viewModel.channelSwitchState.value.targetChannelId)
        assertEquals("Alpha", viewModel.channelSwitchState.value.targetChannelName)
        assertEquals(ChannelSwitchPhase.REQUESTING_TOKEN, viewModel.channelSwitchState.value.phase)
        assertNull(viewModel.uiState.value.activeChannelId)

        viewModel.joinChannel(beta)
        testScheduler.runCurrent() // Ensure beta enters createChannelToken and suspends on gateB.
        assertEquals("beta", viewModel.channelSwitchState.value.targetChannelId)
        assertNull(viewModel.uiState.value.activeChannelId)

        viewModel.joinChannel(gamma)
        testScheduler.runCurrent() // Ensure gamma enters createChannelToken and suspends on gateC.
        assertEquals("gamma", viewModel.channelSwitchState.value.targetChannelId)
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
        assertEquals(ChannelSwitchPhase.IDLE, viewModel.channelSwitchState.value.phase)
        assertEquals(ChannelSwitchPhase.IDLE, viewModel.uiState.value.switchStatus.phase)
        assertTrue(viewModel.uiState.value.chatMessagesByChannel["gamma"].orEmpty().any { it.body == "Joined #Gamma" })
        assertTrue(viewModel.uiState.value.chatMessagesByChannel["alpha"].orEmpty().isEmpty())
        assertTrue(viewModel.uiState.value.chatMessagesByChannel["beta"].orEmpty().isEmpty())
    }

    @Test
    fun `switch progress glides past the connect step and stops when connect fails`() = runTest {
        val connectGate = CompletableDeferred<Unit>()
        val slowVoice = object : VoiceTransport by fakeVoice {
            override suspend fun connect(joinToken: JoinTokenResponse) = connectGate.await()
        }
        val slowViewModel = ChannelSessionViewModel(
            voiceTransport = slowVoice,
            apiClientFactory = { fakeApi },
            ioDispatcher = testDispatcher,
        )
        slowViewModel.connectToServer(ServerBookmark.LOCAL_DEV_DEFAULT)
        advanceUntilIdle()
        val general = slowViewModel.uiState.value.channels.first { it.id == "general" }
        fun status() = slowViewModel.channelSwitchState.value.status

        slowViewModel.joinChannel(general)
        assertEquals(0.15f, status().progress, 0f)
        testScheduler.runCurrent()
        assertEquals(ChannelSwitchPhase.CONNECTING_MEDIA, status().phase)
        assertEquals(0.50f, status().progress, 0f)

        testScheduler.advanceTimeBy(111)
        assertEquals(0.57f, status().progress, 0f)
        testScheduler.advanceTimeBy(5_000)
        assertEquals("never claims completion", 0.93f, status().progress, 0f)

        connectGate.completeExceptionally(IllegalStateException("media unreachable"))
        advanceUntilIdle()
        assertEquals(ChannelSwitchPhase.FAILED, status().phase)
        assertEquals(0.93f, status().progress, 0f)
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
        assertTrue(viewModel.channelSwitchState.value.isActive)

        viewModel.leaveChannel()
        assertEquals(ChannelSwitchPhase.IDLE, viewModel.channelSwitchState.value.phase)
        assertTrue(fakeVoice.cancelChannelSwitchCallCount >= 1)

        gate.complete(Unit)
        advanceUntilIdle()

        assertNull(viewModel.uiState.value.activeChannelId)
        assertEquals(0, fakeVoice.connectCallCount)
        assertEquals(ChannelSwitchPhase.IDLE, viewModel.channelSwitchState.value.phase)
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
        val switchStatus = viewModel.channelSwitchState.value.status
        assertEquals("general", state.activeChannelId)
        assertEquals(ChannelSwitchPhase.FAILED, switchStatus.phase)
        assertEquals("Studio A", switchStatus.targetChannelName)
        assertFalse(switchStatus.errorMessage.orEmpty().contains(secretJwt))
        assertTrue(switchStatus.errorMessage.orEmpty().contains("<redacted>"))
        assertFalse(switchStatus.toString().contains(secretJwt))
        assertEquals(ChannelSwitchPhase.IDLE, state.switchStatus.phase)

        viewModel.dismissChannelSwitch()
        assertEquals(ChannelSwitchPhase.IDLE, viewModel.channelSwitchState.value.phase)
    }

    @Test
    fun `moveParticipant routes self move through joinChannel without calling move API`() = runTest {
        viewModel.connectToServer(ServerBookmark.LOCAL_DEV_DEFAULT)
        advanceUntilIdle()
        val root = viewModel.uiState.value.channels.first { it.id == "root" }
        val general = viewModel.uiState.value.channels.first { it.id == "general" }
        viewModel.joinChannel(root)
        advanceUntilIdle()

        viewModel.moveParticipant(
            sourceChannelId = root.id,
            targetChannelId = general.id,
            identity = ServerBookmark.LOCAL_DEV_DEFAULT.identity,
        )
        advanceUntilIdle()

        assertEquals(general.id, viewModel.uiState.value.activeChannelId)
        assertEquals(0, fakeApi.moveCallCount)
        assertEquals(0, fakeApi.adminMoveCallCount)
    }

    @Test
    fun `moveParticipant moderator fallback succeeds with no error flash when join token absent`() = runTest {
        viewModel.connectToServer(ServerBookmark.LOCAL_DEV_DEFAULT)
        advanceUntilIdle()
        viewModel.setModeratorCredentials("mod-admin-token-xyz")
        assertTrue(viewModel.uiState.value.canModerateParticipants)

        viewModel.moveParticipant(
            sourceChannelId = "root",
            targetChannelId = "general",
            identity = "alex",
            reason = "rebalance",
        )
        advanceUntilIdle()

        assertEquals(0, fakeApi.moveCallCount)
        assertEquals(1, fakeApi.adminMoveCallCount)
        assertEquals("mumbo-root", fakeApi.lastAdminMoveRoomName)
        assertEquals("alex", fakeApi.lastAdminMoveIdentity)
        assertEquals(FeedbackType.Success, viewModel.uiState.value.feedback?.type)
        assertFalse(viewModel.uiState.value.isMovingParticipant)
    }

    @Test
    fun `moveParticipant falls back to admin move on 403 move_permission_denied when moderator`() = runTest {
        viewModel.connectToServer(ServerBookmark.LOCAL_DEV_DEFAULT)
        advanceUntilIdle()
        val root = viewModel.uiState.value.channels.first { it.id == "root" }
        viewModel.joinChannel(root)
        advanceUntilIdle()
        viewModel.setModeratorCredentials("mod-admin-token-xyz")
        fakeApi.moveError = MumboApiException.HttpError(
            statusCode = 403,
            code = "move_permission_denied",
            detailMessage = "missing move ACL",
        )

        viewModel.moveParticipant(
            sourceChannelId = "root",
            targetChannelId = "general",
            identity = "alex",
        )
        advanceUntilIdle()

        assertEquals(1, fakeApi.moveCallCount)
        assertEquals(1, fakeApi.adminMoveCallCount)
        assertEquals(FeedbackType.Success, viewModel.uiState.value.feedback?.type)
        assertFalse(viewModel.uiState.value.isMovingParticipant)
    }

    @Test
    fun `moveParticipant handles password prompt retry without storing password`() = runTest {
        viewModel.connectToServer(ServerBookmark.LOCAL_DEV_DEFAULT)
        advanceUntilIdle()
        val root = viewModel.uiState.value.channels.first { it.id == "root" }
        viewModel.joinChannel(root)
        advanceUntilIdle()

        fakeApi.moveError = MumboApiException.HttpError(
            statusCode = 403,
            code = "channel_password_required",
            detailMessage = "password required",
        )
        viewModel.moveParticipant(
            sourceChannelId = "root",
            targetChannelId = "general",
            identity = "alex",
        )
        advanceUntilIdle()

        val firstPrompt = viewModel.uiState.value.pendingMovePasswordPrompt
        assertEquals("general", firstPrompt?.targetChannel?.id)
        assertFalse(firstPrompt?.isRetry ?: true)

        fakeApi.moveError = MumboApiException.HttpError(
            statusCode = 403,
            code = "invalid_channel_password",
            detailMessage = "wrong password secret-attempt",
        )
        viewModel.submitMovePassword("secret-attempt")
        advanceUntilIdle()

        val retryPrompt = viewModel.uiState.value.pendingMovePasswordPrompt
        assertTrue(retryPrompt?.isRetry == true)
        assertFalse(retryPrompt.toString().contains("secret-attempt"))

        fakeApi.moveError = null
        viewModel.submitMovePassword("correct-password")
        advanceUntilIdle()

        assertNull(viewModel.uiState.value.pendingMovePasswordPrompt)
        assertEquals("correct-password", fakeApi.lastMoveRequest?.password)
        assertEquals(FeedbackType.Success, viewModel.uiState.value.feedback?.type)
    }

    @Test
    fun `moveParticipant drops stale result when join token changes mid-flight`() = runTest {
        viewModel.connectToServer(ServerBookmark.LOCAL_DEV_DEFAULT)
        advanceUntilIdle()
        val root = viewModel.uiState.value.channels.first { it.id == "root" }
        viewModel.joinChannel(root)
        advanceUntilIdle()

        val gate = CompletableDeferred<Unit>()
        fakeApi.moveGate = gate
        viewModel.moveParticipant(
            sourceChannelId = "root",
            targetChannelId = "general",
            identity = "alex",
        )
        advanceUntilIdle()
        assertTrue(viewModel.uiState.value.isMovingParticipant)

        // Dismiss prior "Joined Root." toast before leaving mid-move so we assert strictly on move output.
        viewModel.dismissFeedback()
        // Leave channel (clears activeJoinToken and resets stale move state) before move finishes.
        viewModel.leaveChannel()
        advanceUntilIdle()
        assertFalse(viewModel.uiState.value.isMovingParticipant)
        assertNull(viewModel.uiState.value.pendingMovePasswordPrompt)

        gate.complete(Unit)
        advanceUntilIdle()

        // Stale move response must be ignored: no move toast, spinner stays false.
        assertFalse(viewModel.uiState.value.isMovingParticipant)
        assertNull(viewModel.uiState.value.feedback)
        assertFalse(viewModel.uiState.value.feedback?.message?.contains("Moved") == true)
    }

    @Test
    fun `canMoveParticipant checks self moderator and dual-channel move ACL`() {
        val permMove = EffectivePermissions(move = true)
        val permNoMove = EffectivePermissions(move = false)
        val chA = Channel(id = "a", name = "A", roomName = "r-a", createdAt = "2026-12-25T00:00:00Z", myPermissions = permMove)
        val chB = Channel(id = "b", name = "B", roomName = "r-b", createdAt = "2026-12-25T00:00:00Z", myPermissions = permMove)
        val chC = Channel(id = "c", name = "C", roomName = "r-c", createdAt = "2026-12-25T00:00:00Z", myPermissions = permNoMove)
        val self = VoiceParticipant(id = "me", displayName = "Me", channelId = "a")
        val peer = VoiceParticipant(id = "alex", displayName = "Alex", channelId = "a")

        val state = ChannelSessionUiState(
            activeBookmark = ServerBookmark.LOCAL_DEV_DEFAULT.copy(identity = "me"),
            channels = listOf(chA, chB, chC),
            canModerateParticipants = false,
        )
        assertFalse(state.canMoveParticipant(self, "a", "a"))
        assertTrue(state.canMoveParticipant(self, "a", "c"))
        assertTrue(state.canMoveParticipant(peer, "a", "b"))
        assertFalse(state.canMoveParticipant(peer, "a", "c"))
        assertFalse(state.canMoveParticipant(peer, "c", "a"))

        val modState = state.copy(canModerateParticipants = true)
        assertTrue(modState.canMoveParticipant(peer, "a", "c"))
        assertFalse(modState.canMoveParticipant(peer, "a", "a"))
    }

    @Test
    fun `describeMoveError maps codes and scrubs secrets`() {
        val secretPw = "hunter2-secret-pw"
        val jwt = "eyJhbGciOiJIUzI1NiJ9.eyJzdWIiOiJtZSJ9.sig999"
        val fullErr = MumboApiException.HttpError(409, "channel_full", "full")
        assertEquals("Target channel is full.", ChannelSessionViewModel.describeMoveError(fullErr))
        val deniedErr = MumboApiException.HttpError(403, "move_permission_denied", "no")
        assertEquals(
            "You need Move permission on both the source and target channels.",
            ChannelSessionViewModel.describeMoveError(deniedErr),
        )
        val leakedErr = MumboApiException.HttpError(500, "internal", "boom $secretPw $jwt")
        val formatted = ChannelSessionViewModel.describeMoveError(
            error = leakedErr,
            explicitSecret = secretPw,
            joinToken = jwt,
        )
        assertFalse(formatted.contains(secretPw))
        assertFalse(formatted.contains(jwt))
        assertTrue(formatted.contains("<redacted>"))
    }

    @Test
    fun `ConcentricPillMetrics keeps avatar strictly concentric across heights`() {
        val heights = listOf(20f, 24f, 28f, 36f, 44f)
        for (h in heights) {
            val metrics = ConcentricPillMetrics.compute(contentHeightDp = h, paddingDp = 3f)
            assertEquals(h, metrics.heightDp, 0.0001f)
            assertEquals(h - 6f, metrics.avatarDiameterDp, 0.0001f)
            assertEquals(metrics.outerRadiusDp, metrics.avatarCenterXDp, 0.0001f)
            assertEquals(metrics.outerRadiusDp, metrics.avatarCenterYDp, 0.0001f)
        }
        val clamped = ConcentricPillMetrics.compute(contentHeightDp = 10f, paddingDp = 3f)
        assertEquals(18f, clamped.heightDp, 0.0001f)
        assertEquals(12f, clamped.avatarDiameterDp, 0.0001f)
    }

    @Test
    fun `SidebarSearchState enforces pull threshold shortcut pinning and collapse`() {
        var s = SidebarSearchState()
        assertFalse(s.shouldShowBar)

        s = s.onPullAtTop(20f)
        assertFalse(s.shouldShowBar)
        s = s.onPullRelease()
        assertEquals(0f, s.pullOffsetDp, 0.0001f)

        s = s.onPullAtTop(28f)
        assertTrue(s.shouldShowBar)
        assertFalse(s.isFocused)

        s = s.onDismissIfEmpty()
        assertFalse(s.shouldShowBar)

        s = s.onFocusShortcut()
        assertTrue(s.shouldShowBar)
        assertTrue(s.isFocused)
        assertEquals(1L, s.focusRequestToken)

        s = s.onQueryChanged("ops")
        s = s.onFocusChanged(false)
        assertTrue(s.shouldShowBar)

        s = s.onQueryChanged("")
        assertFalse(s.shouldShowBar)

        s = s.onFocusShortcut().onClearAndUnfocus()
        assertFalse(s.shouldShowBar)
        assertFalse(s.isFocused)
        assertEquals("", s.query)
    }

    @Test
    fun `typing indicators track channel and DM ignore unauthorized auto-clear expire and wipe on disconnect`() = runTest {
        val nowMs = System.currentTimeMillis()
        val futureIso = java.time.Instant.ofEpochMilli(nowMs + 5_000L).toString()
        val updatedIso = java.time.Instant.ofEpochMilli(nowMs).toString()

        viewModel.connectToServer(ServerBookmark.LOCAL_DEV_DEFAULT)
        advanceUntilIdle()
        viewModel.selectChannel("general")
        advanceUntilIdle()

        // Channel typing_updated appears.
        fakeApi.sseEvents.emit(
            PublicEvent(
                id = 0L,
                timestamp = updatedIso,
                type = PublicEvent.TYPE_TYPING_UPDATED,
                channelId = "general",
                typing = TypingUpdatedPayload(
                    scope = "channel",
                    identity = "alice",
                    channelId = "general",
                    isTyping = true,
                    expiresAt = futureIso,
                    updatedAt = updatedIso,
                    displayName = "Alice",
                ),
            ),
        )
        // Unauthorized third-party DM typing_updated is silently dropped.
        fakeApi.sseEvents.emit(
            PublicEvent(
                id = 0L,
                timestamp = updatedIso,
                type = PublicEvent.TYPE_TYPING_UPDATED,
                typing = TypingUpdatedPayload(
                    scope = "direct",
                    identity = "alice",
                    peerIdentity = "bob",
                    isTyping = true,
                    expiresAt = futureIso,
                    updatedAt = updatedIso,
                ),
            ),
        )
        // Authorized DM typing_updated for self ("mumbo-android") is tracked.
        fakeApi.sseEvents.emit(
            PublicEvent(
                id = 0L,
                timestamp = updatedIso,
                type = PublicEvent.TYPE_TYPING_UPDATED,
                typing = TypingUpdatedPayload(
                    scope = "direct",
                    identity = "alice",
                    peerIdentity = "mumbo-android",
                    isTyping = true,
                    expiresAt = futureIso,
                    updatedAt = updatedIso,
                    displayName = "Alice",
                ),
            ),
        )
        testScheduler.runCurrent()

        val state = viewModel.uiState.value
        assertEquals(1, state.activeTypingEntries(channelId = "general").size)
        assertEquals("Alice", state.activeTypingEntries(channelId = "general")[0].displayName)
        assertEquals(1, state.activeTypingEntries(directPeerIdentity = "alice").size)
        assertTrue(state.typingByDirectPeer.keys.none { it == "bob" })

        // Auto-clear on incoming channel message.
        fakeApi.sseEvents.emit(
            PublicEvent(
                id = 50L,
                timestamp = updatedIso,
                type = PublicEvent.TYPE_MESSAGE_CREATED,
                channelId = "general",
                message = MessageDto(
                    id = "m_50",
                    seq = 50L,
                    channelId = "general",
                    senderIdentity = "alice",
                    senderDisplayName = "Alice",
                    body = "done",
                    createdAt = updatedIso,
                ),
            ),
        )
        testScheduler.runCurrent()
        assertTrue(viewModel.uiState.value.activeTypingEntries(channelId = "general").isEmpty())

        // Disconnect wipes DM typing state immediately.
        viewModel.disconnectFromServer()
        advanceUntilIdle()
        assertTrue(viewModel.uiState.value.typingByChannel.isEmpty())
        assertTrue(viewModel.uiState.value.typingByDirectPeer.isEmpty())
    }

    @Test
    fun `composer typing callbacks emit channel and DM typing updates and stop on switch`() = runTest {
        viewModel.connectToServer(ServerBookmark.LOCAL_DEV_DEFAULT)
        advanceUntilIdle()
        val general = viewModel.uiState.value.channels.first { it.id == "general" }
        viewModel.joinChannel(general)
        advanceUntilIdle()

        viewModel.onComposerTypingChanged("hello", isDirect = false, targetId = "general", isFocused = true)
        testScheduler.runCurrent()
        assertEquals(listOf("general" to true), fakeApi.channelTypingCalls)

        viewModel.openDirectConversation("alice", "Alice")
        testScheduler.runCurrent()
        assertEquals(listOf("general" to true, "general" to false), fakeApi.channelTypingCalls)

        viewModel.onComposerTypingChanged("secret", isDirect = true, targetId = "alice", isFocused = true)
        testScheduler.runCurrent()
        assertEquals(listOf(Triple("alice", true, "mumbo-android")), fakeApi.directTypingCalls)

        viewModel.closeDirectConversation()
        testScheduler.runCurrent()
        assertEquals(
            listOf(
                Triple("alice", true, "mumbo-android"),
                Triple("alice", false, "mumbo-android"),
            ),
            fakeApi.directTypingCalls,
        )
    }

    @Test
    fun `in-channel 1s healthz loop isolates uiState pauses in background and clears on disconnect and onCleared`() = runTest {
        var fakeNano = 1_000_000_000L
        var probeCalls = 0
        var activeProbes = 0
        var maxConcurrentProbes = 0
        var probeDelayMs = 0L
        var nextRttMs = 15L
        var shouldFail = false
        val scopedApi = FakeMumboApiClient().apply {
            healthzProbeHandler = {
                probeCalls += 1
                activeProbes += 1
                if (activeProbes > maxConcurrentProbes) {
                    maxConcurrentProbes = activeProbes
                }
                try {
                    if (probeDelayMs > 0L) {
                        delay(probeDelayMs)
                    }
                    if (shouldFail) {
                        throw MumboApiException.NetworkError("timeout")
                    }
                    fakeNano += nextRttMs * 1_000_000L
                    HealthResponse("ok")
                } finally {
                    activeProbes -= 1
                }
            }
        }
        val store = ViewModelStore()
        val vm = ChannelSessionViewModel(
            voiceTransport = FakeVoiceTransport(),
            apiClientFactory = { scopedApi },
            ioDispatcher = testDispatcher,
            statusNanoClock = { fakeNano },
        )
        store.put("in-channel-rtt", vm)

        vm.setAppForeground(true)
        vm.connectToServer(ServerBookmark.LOCAL_DEV_DEFAULT)
        runCurrent()
        assertEquals(15L, vm.inChannelServerRttMs.value)
        assertEquals(1, probeCalls)

        // Track uiState emissions: 1 Hz RTT updates must never emit into uiState.
        var uiStateEmissions = 0
        val observerJob = launch {
            vm.uiState.collect { uiStateEmissions += 1 }
        }
        runCurrent()
        val baselineEmissions = uiStateEmissions

        nextRttMs = 42L
        advanceTimeBy(ChannelSessionViewModel.SERVER_RTT_REFRESH_INTERVAL_MS)
        runCurrent()
        assertEquals(42L, vm.inChannelServerRttMs.value)
        assertEquals(2, probeCalls)
        assertEquals(baselineEmissions, uiStateEmissions)

        // Serial wait-after-complete: 1500ms probe must not overlap next tick.
        probeDelayMs = 1_500L
        nextRttMs = 28L
        advanceTimeBy(ChannelSessionViewModel.SERVER_RTT_REFRESH_INTERVAL_MS)
        runCurrent()
        assertEquals(3, probeCalls)
        advanceTimeBy(1_500L)
        runCurrent()
        assertEquals(28L, vm.inChannelServerRttMs.value)
        assertEquals(3, probeCalls)
        assertEquals(1, maxConcurrentProbes)
        assertEquals(baselineEmissions, uiStateEmissions)

        // Failure clears RTT to null without emitting into uiState.
        probeDelayMs = 0L
        shouldFail = true
        advanceTimeBy(ChannelSessionViewModel.SERVER_RTT_REFRESH_INTERVAL_MS)
        runCurrent()
        assertNull(vm.inChannelServerRttMs.value)
        assertEquals(baselineEmissions, uiStateEmissions)

        // Pause stops polling immediately; resume triggers an immediate recovery probe.
        shouldFail = false
        nextRttMs = 19L
        vm.setAppForeground(false)
        val callsWhilePaused = probeCalls
        advanceTimeBy(5_000L)
        runCurrent()
        assertEquals(callsWhilePaused, probeCalls)

        vm.setAppForeground(true)
        runCurrent()
        assertEquals(callsWhilePaused + 1, probeCalls)
        assertEquals(19L, vm.inChannelServerRttMs.value)

        // Disconnect clears RTT to null and stops polling.
        vm.disconnectFromServer()
        runCurrent()
        assertNull(vm.inChannelServerRttMs.value)
        val callsAfterDisconnect = probeCalls
        advanceTimeBy(5_000L)
        runCurrent()
        assertEquals(callsAfterDisconnect, probeCalls)

        // Reconnect and verify onCleared() cancels loop and clears RTT to null.
        vm.connectToServer(ServerBookmark.LOCAL_DEV_DEFAULT)
        runCurrent()
        assertEquals(19L, vm.inChannelServerRttMs.value)
        val callsBeforeClear = probeCalls
        store.clear()
        assertNull(vm.inChannelServerRttMs.value)
        advanceTimeBy(5_000L)
        runCurrent()
        assertEquals(callsBeforeClear, probeCalls)
        observerJob.cancel()
    }

    @Test
    fun `stale in-channel healthz response after disconnect or server switch is discarded`() = runTest {
        val lateGateA = CompletableDeferred<HealthResponse>()
        var serverACalls = 0
        val apiA = FakeMumboApiClient().apply {
            healthzProbeHandler = {
                serverACalls += 1
                if (serverACalls == 1) {
                    HealthResponse("ok")
                } else {
                    withContext(NonCancellable) { lateGateA.await() }
                }
            }
        }
        var fakeNano = 1_000_000_000L
        val apiB = FakeMumboApiClient().apply {
            healthzProbeHandler = {
                fakeNano += 11_000_000L
                HealthResponse("ok")
            }
        }
        val serverA = ServerBookmark("srv-a", "A", "https://a.example.org", "alice", "Alice")
        val serverB = ServerBookmark("srv-b", "B", "https://b.example.org", "alice", "Alice")

        val vm = ChannelSessionViewModel(
            voiceTransport = FakeVoiceTransport(),
            apiClientFactory = { target -> if (target.id == "srv-a") apiA else apiB },
            ioDispatcher = testDispatcher,
            statusNanoClock = { fakeNano },
        )

        vm.setAppForeground(true)
        vm.connectToServer(serverA)
        runCurrent()
        assertEquals(0L, vm.inChannelServerRttMs.value)

        // Start in-flight tick #2 on server A.
        advanceTimeBy(ChannelSessionViewModel.SERVER_RTT_REFRESH_INTERVAL_MS)
        runCurrent()
        assertEquals(2, serverACalls)

        // Disconnect clears to null; late server A response must be ignored.
        vm.disconnectFromServer()
        runCurrent()
        assertNull(vm.inChannelServerRttMs.value)
        lateGateA.complete(HealthResponse("ok"))
        runCurrent()
        assertNull(vm.inChannelServerRttMs.value)

        // Switch from A -> B with an in-flight probe on A; late A response must not overwrite B's RTT.
        val switchGateA = CompletableDeferred<HealthResponse>()
        var switchCallsA = 0
        val switchApiA = FakeMumboApiClient().apply {
            healthzProbeHandler = {
                switchCallsA += 1
                if (switchCallsA == 1) {
                    fakeNano += 3_000_000L
                    HealthResponse("ok")
                } else {
                    withContext(NonCancellable) { switchGateA.await() }
                }
            }
        }
        val vmSwitch = ChannelSessionViewModel(
            voiceTransport = FakeVoiceTransport(),
            apiClientFactory = { target -> if (target.id == "srv-a") switchApiA else apiB },
            ioDispatcher = testDispatcher,
            statusNanoClock = { fakeNano },
        )
        vmSwitch.setAppForeground(true)
        vmSwitch.connectToServer(serverA)
        runCurrent()
        advanceTimeBy(ChannelSessionViewModel.SERVER_RTT_REFRESH_INTERVAL_MS)
        runCurrent()
        assertEquals(2, switchCallsA)

        vmSwitch.connectToServer(serverB)
        runCurrent()
        assertEquals(11L, vmSwitch.inChannelServerRttMs.value)

        fakeNano += 999_000_000L
        switchGateA.complete(HealthResponse("ok"))
        runCurrent()
        assertEquals(11L, vmSwitch.inChannelServerRttMs.value)
        vmSwitch.disconnectFromServer()
        vmSwitch.setAppForeground(false)
        runCurrent()
    }

    @Test
    fun `stageCapturedPhoto handles Live Photo upload, partial failure, retry, DM scoping, cap rejection, and cleanup`() = runTest {
        val testRoot = Files.createTempDirectory("mumbo-vm-cam-").toFile()
        try {
            val captureDir = CameraTempFilePolicy.resolveCaptureDirectory(testRoot).apply { mkdirs() }
            val cache = AttachmentCache(diskBaseDir = testRoot, dispatcher = testDispatcher)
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
                ioDispatcher = testDispatcher,
            )
            vm.connectToServer(ServerBookmark.LOCAL_DEV_DEFAULT)
            advanceUntilIdle()
            vm.joinChannel(vm.uiState.value.channels.first { it.id == "general" })
            advanceUntilIdle()

            // 1. Live Photo upload success in Channel Chat (channelId set, recipientIdentity null)
            val liveFile1 = File(captureDir, "live_1.mp4").apply { writeBytes(byteArrayOf(10, 20, 30, 40)) }
            vm.stageCapturedPhoto(
                stillBytes = byteArrayOf(1, 2, 3),
                displayName = "IMG_1.jpg",
                liveVideoFile = liveFile1,
                isLivePhoto = true,
                captureDir = captureDir,
            )
            advanceUntilIdle()
            val stagedLive = vm.uiState.value.pendingAttachments.single()
            assertEquals(PendingAttachmentStatus.Ready, stagedLive.status)
            assertTrue(stagedLive.isLivePhoto)
            assertNull(stagedLive.liveVideoTempPath)
            assertNull(stagedLive.livePhotoWarning)
            assertEquals("general", fakeApi.lastUploadChannelId)
            assertNull(fakeApi.lastUploadRecipientIdentity)
            assertEquals(1, fakeApi.liveVideoUploadCount)
            assertEquals("video/mp4", fakeApi.lastLiveVideoMimeType)
            assertFalse(liveFile1.exists())
            assertTrue(vm.uiState.value.attachmentMetadataById[stagedLive.attachmentId!!]?.isLivePhoto == true)
            assertNotNull(
                cache.cachedLiveVideoFile(
                    attachmentId = stagedLive.attachmentId!!,
                    serverUrl = ServerBookmark.LOCAL_DEV_DEFAULT.baseUrl,
                    identity = ServerBookmark.LOCAL_DEV_DEFAULT.identity,
                ),
            )
            assertFalse(stagedLive.toString().contains("camera-capture"))
            assertFalse(stagedLive.toString().contains("jwt-test"))

            // Send clears staged Live Photo cleanly
            vm.sendChatMessage("hi")
            advanceUntilIdle()
            assertTrue(vm.uiState.value.pendingAttachments.isEmpty())

            // 2. Partial failure: still succeeds, companion MP4 fails -> Ready still + warning + temp deleted
            val liveFile2 = File(captureDir, "live_2.mp4").apply { writeBytes(byteArrayOf(5, 6, 7, 8)) }
            fakeApi.failNextLiveVideoUpload = true
            vm.stageCapturedPhoto(
                stillBytes = byteArrayOf(1, 2, 3),
                displayName = "IMG_2.jpg",
                liveVideoFile = liveFile2,
                isLivePhoto = true,
                captureDir = captureDir,
            )
            advanceUntilIdle()
            val degraded = vm.uiState.value.pendingAttachments.single()
            assertEquals(PendingAttachmentStatus.Ready, degraded.status)
            assertNotNull(degraded.attachmentId)
            assertFalse(degraded.isLivePhoto)
            assertNull(degraded.liveVideoTempPath)
            assertNotNull(degraded.livePhotoWarning)
            assertFalse(liveFile2.exists())
            vm.sendChatMessage("")
            advanceUntilIdle()
            assertEquals(listOf(degraded.attachmentId!!), fakeApi.lastSentMessage?.attachmentIds)

            // 3. Full failure keeps temp file for retry; retry succeeds and deletes temp file
            val liveFile3 = File(captureDir, "live_3.mp4").apply { writeBytes(byteArrayOf(9, 10, 11)) }
            fakeApi.failNextUpload = true
            vm.stageCapturedPhoto(
                stillBytes = byteArrayOf(1, 2, 3),
                displayName = "IMG_3.jpg",
                liveVideoFile = liveFile3,
                isLivePhoto = true,
                captureDir = captureDir,
            )
            advanceUntilIdle()
            val failed = vm.uiState.value.pendingAttachments.single()
            assertEquals(PendingAttachmentStatus.Failed, failed.status)
            assertTrue(liveFile3.exists())
            val liveCountBeforeRetry = fakeApi.liveVideoUploadCount
            vm.retryPendingAttachment(failed.localId)
            advanceUntilIdle()
            val retried = vm.uiState.value.pendingAttachments.single()
            assertEquals(PendingAttachmentStatus.Ready, retried.status)
            assertTrue(retried.isLivePhoto)
            assertEquals(liveCountBeforeRetry + 1, fakeApi.liveVideoUploadCount)
            assertFalse(liveFile3.exists())
            vm.removePendingAttachment(retried.localId)

            // 4. Direct Message upload scoping (channelId == null, recipientIdentity == peer)
            vm.openDirectConversation(peerIdentity = "alice", displayName = "Alice")
            advanceUntilIdle()
            val liveFileDm = File(captureDir, "live_dm.mp4").apply { writeBytes(byteArrayOf(1, 3, 5)) }
            vm.stageCapturedPhoto(
                stillBytes = byteArrayOf(2, 4, 6),
                displayName = "IMG_DM.jpg",
                liveVideoFile = liveFileDm,
                isLivePhoto = true,
                captureDir = captureDir,
            )
            advanceUntilIdle()
            assertNull(fakeApi.lastUploadChannelId)
            assertEquals("alice", fakeApi.lastUploadRecipientIdentity)
            assertFalse(liveFileDm.exists())
            vm.removePendingAttachment(vm.uiState.value.pendingAttachments.single().localId)
            vm.closeDirectConversation()

            // 5. removePendingAttachment deletes temp file on failed item
            val liveFileRemove = File(captureDir, "live_remove.mp4").apply { writeBytes(byteArrayOf(7, 8, 9)) }
            fakeApi.failNextUpload = true
            vm.stageCapturedPhoto(
                stillBytes = byteArrayOf(1, 2, 3),
                displayName = "IMG_RM.jpg",
                liveVideoFile = liveFileRemove,
                isLivePhoto = true,
                captureDir = captureDir,
            )
            advanceUntilIdle()
            assertTrue(liveFileRemove.exists())
            vm.removePendingAttachment(vm.uiState.value.pendingAttachments.single().localId)
            assertFalse(liveFileRemove.exists())

            // 6. Rejection at MAX_ATTACHMENTS_PER_MESSAGE cleans up temp file
            repeat(AttachmentUploadLimits.MAX_ATTACHMENTS_PER_MESSAGE) { idx ->
                vm.addPendingImage(byteArrayOf(1, 2, 3), "img_$idx.jpg", "image/jpeg")
            }
            advanceUntilIdle()
            assertEquals(
                AttachmentUploadLimits.MAX_ATTACHMENTS_PER_MESSAGE,
                vm.uiState.value.pendingAttachments.size,
            )
            val overflowFile = File(captureDir, "live_overflow.mp4").apply { writeBytes(byteArrayOf(4, 4, 4)) }
            vm.stageCapturedPhoto(
                stillBytes = byteArrayOf(1, 2, 3),
                displayName = "IMG_OVER.jpg",
                liveVideoFile = overflowFile,
                isLivePhoto = true,
                captureDir = captureDir,
            )
            assertFalse(overflowFile.exists())

            // 7. disconnectFromServer deletes remaining pending temp files
            val firstLocalId = vm.uiState.value.pendingAttachments.first().localId
            vm.removePendingAttachment(firstLocalId)
            val liveFileDisconnect = File(captureDir, "live_dc.mp4").apply { writeBytes(byteArrayOf(8, 8, 8)) }
            fakeApi.failNextUpload = true
            vm.stageCapturedPhoto(
                stillBytes = byteArrayOf(1, 2, 3),
                displayName = "IMG_DC.jpg",
                liveVideoFile = liveFileDisconnect,
                isLivePhoto = true,
                captureDir = captureDir,
            )
            advanceUntilIdle()
            assertTrue(liveFileDisconnect.exists())
            vm.disconnectFromServer()
            advanceUntilIdle()
            assertFalse(liveFileDisconnect.exists())
            assertTrue(vm.uiState.value.pendingAttachments.isEmpty())
        } finally {
            testRoot.deleteRecursively()
        }
    }

    private class FakeMumboApiClient : MumboControlPlaneClient {
        val sseEvents = MutableSharedFlow<PublicEvent>(extraBufferCapacity = 16)
        var failSseWith: Throwable? = null
        var failNextUpload: Boolean = false
        var failNextLiveVideoUpload: Boolean = false
        var lastUploadChannelId: String? = null
        var lastUploadRecipientIdentity: String? = null
        var liveVideoUploadCount: Int = 0
        var lastLiveVideoMimeType: String? = null
        var lastSentMessage: CreateMessageRequest? = null
        var lastIfNoneMatch: String? = null
        var healthzGate: CompletableDeferred<Unit>? = null
        var serverInfoGate: CompletableDeferred<Unit>? = null
        var listChannelsGate: CompletableDeferred<Unit>? = null
        var listPresenceGate: CompletableDeferred<Unit>? = null
        var prewarmCalls: MutableList<String> = mutableListOf()
        var failPrewarm: Boolean = false
        var tokenCallCount: Int = 0
        var failTokenForChannel: String? = null
        var serverTimingOverride: TokenServerTiming? = null
        var healthzProbeHandler: (suspend () -> HealthResponse)? = null
        var healthzStarted: CompletableDeferred<Unit>? = null
        var serverInfoStarted: CompletableDeferred<Unit>? = null
        var listChannelsStarted: CompletableDeferred<Unit>? = null
        var listPresenceStarted: CompletableDeferred<Unit>? = null
        var moveGate: CompletableDeferred<Unit>? = null
        var moveError: Throwable? = null
        var moveCallCount: Int = 0
        var adminMoveCallCount: Int = 0
        var lastMoveRequest: MoveChannelParticipantRequest? = null
        var lastMoveJoinToken: String? = null
        var lastAdminMoveRoomName: String? = null
        var lastAdminMoveIdentity: String? = null
        val channelTypingCalls = mutableListOf<Pair<String, Boolean>>()
        val directTypingCalls = mutableListOf<Triple<String, Boolean, String?>>()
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

        override suspend fun healthz(): HealthResponse {
            healthzStarted?.complete(Unit)
            healthzGate?.await()
            return HealthResponse("ok")
        }

        override suspend fun healthzProbe(): HealthResponse =
            healthzProbeHandler?.invoke() ?: healthz()

        override suspend fun getServerInfo(): ServerInfo {
            serverInfoStarted?.complete(Unit)
            serverInfoGate?.await()
            return ServerInfo(
                name = "Mumbo",
                version = "0.1.0",
                protocolVersion = "1",
                livekitUrl = "ws://10.0.2.2:7880",
                rootChannelId = "root",
                channelCount = channels.size,
            )
        }

        override suspend fun listChannels(): List<Channel> {
            listChannelsStarted?.complete(Unit)
            listChannelsGate?.await()
            return channels.toList()
        }

        override suspend fun prewarmSfuHost(livekitUrl: String): Boolean {
            prewarmCalls.add(livekitUrl)
            if (failPrewarm) throw RuntimeException("prewarm failed")
            return true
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
            tokenCallCount += 1
            if (failTokenForChannel == channelId) {
                throw MumboApiException.HttpError(403, "channel_password_required", "Password required")
            }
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

        override suspend fun createChannelTokenWithTiming(
            channelId: String,
            request: CreateTokenRequest,
        ): JoinTokenResult {
            val token = createChannelToken(channelId, request)
            return JoinTokenResult(
                token = token,
                serverTiming = serverTimingOverride,
                tokenMintMs = 4.2,
            )
        }

        override suspend fun listPresence(): List<PresenceParticipant> {
            listPresenceStarted?.complete(Unit)
            listPresenceGate?.await()
            return listOf(
                PresenceParticipant(
                    identity = "alice",
                    displayName = "Alice",
                    channelId = "general",
                    roomName = "mumbo-general",
                    isMuted = false,
                    joinedAt = "2026-12-24T12:02:00Z",
                ),
            )
        }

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
            lastUploadChannelId = channelId
            lastUploadRecipientIdentity = recipientIdentity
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

        override suspend fun uploadAttachmentLiveVideo(
            joinToken: String,
            attachmentId: String,
            bytes: ByteArray,
            filename: String,
            mimeType: String,
        ): AttachmentResponse {
            liveVideoUploadCount += 1
            lastLiveVideoMimeType = mimeType
            if (failNextLiveVideoUpload) {
                failNextLiveVideoUpload = false
                throw RuntimeException("simulated live video failure")
            }
            return AttachmentResponse(
                id = attachmentId,
                mimeType = "image/jpeg",
                width = 100,
                height = 80,
                sizeBytes = 3L,
                url = "/api/v1/attachments/$attachmentId?variant=original",
                thumbUrl = "/api/v1/attachments/$attachmentId?variant=thumb",
                createdAt = "2026-12-25T00:00:00Z",
                mediaKind = "live_photo",
                liveVideoMimeType = mimeType,
                liveVideoSizeBytes = bytes.size.toLong(),
                liveVideoEtag = "\"live-etag-1\"",
                liveVideoDurationMs = 2_800L,
                liveVideoUrl = "/api/v1/attachments/$attachmentId?variant=live_video",
            )
        }

        override suspend fun listDirectMessages(
            peerIdentity: String,
            before: String?,
            limit: Int,
            bearerToken: String,
        ): DirectMessageListResponse = DirectMessageListResponse(messages = emptyList())

        override suspend fun sendDirectMessage(
            peerIdentity: String,
            request: CreateMessageRequest,
            bearerToken: String,
        ): MessageMutationResponse = MessageMutationResponse(
            message = MessageDto(
                id = "dm-1",
                seq = 1L,
                clientMsgId = request.clientMsgId,
                scope = "direct",
                senderIdentity = request.senderIdentity ?: "mumbo-android",
                senderDisplayName = request.senderDisplayName ?: "Android User",
                recipientIdentity = peerIdentity,
                body = request.body,
                format = request.format,
                attachmentIds = request.attachmentIds,
                createdAt = "2026-12-25T00:00:00Z",
            ),
            deduplicated = false,
        )

        override suspend fun downloadAttachment(
            joinToken: String,
            attachmentId: String,
            variant: AttachmentVariant,
            ifNoneMatch: String?,
            rangeHeader: String?,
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

        override suspend fun moveChannelParticipant(
            sourceChannelId: String,
            identity: String,
            request: MoveChannelParticipantRequest,
            joinJwt: String,
        ): MoveChannelParticipantResponse {
            moveCallCount += 1
            lastMoveRequest = request
            lastMoveJoinToken = joinJwt
            moveGate?.await()
            moveError?.let { throw it }
            return MoveChannelParticipantResponse(
                roomName = "mumbo-$sourceChannelId",
                identity = identity,
                action = "move",
                reason = request.reason,
                ok = true,
                targetChannelId = request.targetChannelId,
                destinationRoom = "mumbo-${request.targetChannelId}",
                moveMode = "sfu_move",
            )
        }

        override suspend fun adminMoveParticipant(
            roomName: String,
            identity: String,
            request: AdminMoveRequest,
            adminBearerToken: String,
        ): MoveChannelParticipantResponse {
            adminMoveCallCount += 1
            lastAdminMoveRoomName = roomName
            lastAdminMoveIdentity = identity
            return MoveChannelParticipantResponse(
                roomName = roomName,
                identity = identity,
                action = "move",
                reason = request.reason,
                ok = true,
                targetChannelId = request.targetChannelId,
                destinationRoom = "mumbo-${request.targetChannelId}",
                moveMode = "sfu_move",
            )
        }

        override suspend fun setChannelTyping(
            channelId: String,
            isTyping: Boolean,
            bearerToken: String,
        ): TypingStatusResponse {
            channelTypingCalls.add(channelId to isTyping)
            return TypingStatusResponse(
                scope = "channel",
                channelId = channelId,
                identity = "mumbo-android",
                isTyping = isTyping,
            )
        }

        override suspend fun setDirectTyping(
            peerIdentity: String,
            isTyping: Boolean,
            bearerToken: String,
            selfIdentity: String?,
        ): TypingStatusResponse {
            directTypingCalls.add(Triple(peerIdentity, isTyping, selfIdentity))
            return TypingStatusResponse(
                scope = "direct",
                peerIdentity = peerIdentity,
                identity = selfIdentity ?: "mumbo-android",
                isTyping = isTyping,
            )
        }
    }
}
