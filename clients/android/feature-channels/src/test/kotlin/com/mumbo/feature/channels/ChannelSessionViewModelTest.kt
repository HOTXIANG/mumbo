package com.mumbo.feature.channels

import com.mumbo.core.network.Channel
import com.mumbo.core.network.CreateChannelRequest
import com.mumbo.core.network.CreateTokenRequest
import com.mumbo.core.network.HealthResponse
import com.mumbo.core.network.JoinTokenResponse
import com.mumbo.core.network.MumboControlPlaneClient
import com.mumbo.core.network.PresenceParticipant
import com.mumbo.core.network.PublicEvent
import com.mumbo.core.network.ServerBookmark
import com.mumbo.core.network.ServerInfo
import com.mumbo.core.voice.AudioDeviceKind
import com.mumbo.core.voice.E2EEConfig
import com.mumbo.core.voice.E2EEKeySize
import com.mumbo.core.voice.FakeVoiceTransport
import com.mumbo.core.voice.VoiceAudioDevice
import com.mumbo.core.voice.VoiceConnectionState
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

    private class FakeMumboApiClient : MumboControlPlaneClient {
        val sseEvents = MutableSharedFlow<PublicEvent>(extraBufferCapacity = 16)
        var failSseWith: Throwable? = null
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

        override suspend fun listChannels(): List<Channel> = channels.toList()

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
            val channel = channels.first { it.id == channelId }
            return JoinTokenResponse(
                url = "ws://10.0.2.2:7880",
                token = "jwt-test",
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
        ): Flow<PublicEvent> {
            failSseWith?.let { err ->
                return flow { throw err }
            }
            return sseEvents
        }
    }
}
