package com.mumbo.feature.channels

import com.mumbo.core.network.AudioMixDescriptor
import com.mumbo.core.network.AudioMixPreferences
import com.mumbo.core.network.AudioMixPreferencesUpdate
import com.mumbo.core.network.AudioMixReason
import com.mumbo.core.network.AudioMixSyncState
import com.mumbo.core.network.Channel
import com.mumbo.core.network.CreateChannelRequest
import com.mumbo.core.network.CreateTokenRequest
import com.mumbo.core.network.DownlinkAudioMode
import com.mumbo.core.network.HealthResponse
import com.mumbo.core.network.JoinTokenResponse
import com.mumbo.core.network.MumboApiException
import com.mumbo.core.network.MumboControlPlaneClient
import com.mumbo.core.network.PresenceParticipant
import com.mumbo.core.network.RefreshTokenRequest
import com.mumbo.core.network.ServerBookmark
import com.mumbo.core.network.ServerCapabilities
import com.mumbo.core.network.ServerInfo
import com.mumbo.core.voice.ChannelSwitchPhase
import com.mumbo.core.voice.DownlinkAudioStatus
import com.mumbo.core.voice.DownlinkAudioTransportEvent
import com.mumbo.core.voice.E2EEConfig
import com.mumbo.core.voice.E2EEKeySize
import com.mumbo.core.voice.FakeVoiceTransport
import com.mumbo.core.voice.TalkingState
import com.mumbo.core.voice.VoiceConnectionState
import com.mumbo.core.voice.VoiceParticipant
import com.mumbo.feature.channels.ui.AudioMixBadgeKind
import com.mumbo.feature.channels.ui.AudioMixStatsFormatter
import com.mumbo.feature.channels.ui.AudioMixUiStyle
import com.mumbo.feature.channels.ui.DownlinkAudioDisabledReason
import com.mumbo.feature.channels.ui.DownlinkAudioPickerState
import com.mumbo.feature.channels.ui.PerUserAudioMixControlState
import com.mumbo.feature.channels.ui.PerUserAudioMixInteractionMode
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.ExperimentalCoroutinesApi
import kotlinx.coroutines.test.StandardTestDispatcher
import kotlinx.coroutines.test.advanceTimeBy
import kotlinx.coroutines.test.advanceUntilIdle
import kotlinx.coroutines.test.resetMain
import kotlinx.coroutines.test.runCurrent
import kotlinx.coroutines.test.runTest
import kotlinx.coroutines.test.setMain
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Before
import org.junit.Test

@OptIn(ExperimentalCoroutinesApi::class)
class AudioMixCoordinatorAndViewModelTest {

    private val testDispatcher = StandardTestDispatcher()
    private val generalChannel = Channel(
        id = "general",
        parentId = "root",
        name = "General",
        roomName = "mumbo-general",
        createdAt = "2027-01-01T00:00:00Z",
    )
    private val loungeChannel = Channel(
        id = "lounge",
        parentId = "root",
        name = "Lounge",
        roomName = "mumbo-lounge",
        createdAt = "2027-01-01T00:00:00Z",
    )
    private val e2eeChannel = Channel(
        id = "secret",
        parentId = "root",
        name = "Secret",
        roomName = "mumbo-secret",
        createdAt = "2027-01-01T00:00:00Z",
        e2eeEnabled = true,
        e2eeMode = "sframe",
    )

    private class AudioMixFakeApiClient(
        var supportsServerAudioMix: Boolean = true,
        var channels: List<Channel> = emptyList(),
        var presence: List<PresenceParticipant> = emptyList(),
        var tokenTtlSeconds: Long? = 300L,
        var autoAckImmediately: Boolean = true,
        var legacyAudioMixUnavailable: Boolean = false,
        var failNextPutWith: Throwable? = null,
        var failNextTokenCreateWith: Throwable? = null,
    ) : MumboControlPlaneClient {
        val tokenRequests = mutableListOf<CreateTokenRequest>()
        val refreshRequests = mutableListOf<RefreshTokenRequest>()
        val putUpdates = mutableListOf<Pair<String, AudioMixPreferencesUpdate>>()
        val deleteChannels = mutableListOf<String>()
        var getCalls: Int = 0
        var revisionCounter: Long = 0L
        var appliedRevisionValue: Long = 0L
        var storedMode: DownlinkAudioMode = DownlinkAudioMode.Mixed

        override suspend fun healthz(): HealthResponse = HealthResponse("ok")

        override suspend fun getServerInfo(): ServerInfo = ServerInfo(
            name = "Mix Server",
            version = "0.2.0",
            protocolVersion = "1",
            livekitUrl = "wss://sfu.example.invalid",
            rootChannelId = "root",
            channelCount = channels.size,
            capabilities = if (supportsServerAudioMix) {
                ServerCapabilities(
                    serverAudioMix = true,
                    defaultDownlinkAudioMode = DownlinkAudioMode.Mixed,
                )
            } else {
                null
            },
        )

        override suspend fun listChannels(): List<Channel> = channels
        override suspend fun createChannel(request: CreateChannelRequest): Channel = throw UnsupportedOperationException()
        override suspend fun deleteChannel(id: String) = Unit
        override suspend fun listPresence(): List<PresenceParticipant> = presence

        override suspend fun createChannelToken(
            channelId: String,
            request: CreateTokenRequest,
        ): JoinTokenResponse {
            tokenRequests += request
            failNextTokenCreateWith?.let { err ->
                failNextTokenCreateWith = null
                throw err
            }
            val ch = channels.firstOrNull { it.id == channelId }
            val isE2EE = ch?.isE2EEChannel == true
            val requestedMode = request.preferredAudioMixMode ?: storedMode
            storedMode = requestedMode
            val audioMix = if (!supportsServerAudioMix) {
                null
            } else if (isE2EE) {
                AudioMixDescriptor(
                    mode = DownlinkAudioMode.Direct,
                    reason = AudioMixReason.E2EE,
                    mixerIdentity = "mumbo-mixer",
                    mixTrackName = "mumbo-mix:${request.identity}",
                )
            } else if (requestedMode == DownlinkAudioMode.Direct) {
                AudioMixDescriptor(
                    mode = DownlinkAudioMode.Direct,
                    reason = AudioMixReason.ClientOverride,
                    mixerIdentity = "mumbo-mixer",
                    mixTrackName = "mumbo-mix:${request.identity}",
                )
            } else {
                AudioMixDescriptor(
                    mode = DownlinkAudioMode.Mixed,
                    reason = AudioMixReason.Default,
                    mixerIdentity = "mumbo-mixer",
                    mixTrackName = "mumbo-mix:${request.identity}",
                )
            }
            return JoinTokenResponse(
                url = "wss://sfu.example.invalid",
                token = "eyJhbGciOiJIUzI1NiJ9.eyJzdWIiOiJhbGljZSJ9.TOK_${tokenRequests.size}",
                channelId = channelId,
                roomName = "mumbo-$channelId",
                identity = request.identity,
                displayName = request.displayName,
                expiresAt = "2027-01-01T01:00:00Z",
                e2eeEnabled = isE2EE,
                e2eeMode = if (isE2EE) "sframe" else "none",
                tokenTtlSeconds = tokenTtlSeconds,
                serverTime = "2027-01-01T00:00:00Z",
                audioMix = audioMix,
            )
        }

        override suspend fun refreshChannelToken(
            channelId: String,
            request: RefreshTokenRequest,
            bearerToken: String?,
        ): JoinTokenResponse {
            refreshRequests += request
            val mode = request.preferredAudioMixMode ?: storedMode
            storedMode = mode
            return JoinTokenResponse(
                url = "wss://sfu.example.invalid",
                token = "eyJhbGciOiJIUzI1NiJ9.eyJzdWIiOiJhbGljZSJ9.REFRESH_${refreshRequests.size}",
                channelId = channelId,
                roomName = "mumbo-$channelId",
                identity = request.identity,
                displayName = request.displayName,
                expiresAt = "2027-01-01T02:00:00Z",
                tokenTtlSeconds = tokenTtlSeconds,
                serverTime = "2027-01-01T00:05:00Z",
                audioMix = if (supportsServerAudioMix) {
                    AudioMixDescriptor(
                        mode = mode,
                        reason = if (mode == DownlinkAudioMode.Mixed) {
                            AudioMixReason.Default
                        } else {
                            AudioMixReason.ClientOverride
                        },
                        mixerIdentity = "mumbo-mixer",
                        mixTrackName = "mumbo-mix:${request.identity}",
                    )
                } else {
                    null
                },
            )
        }

        override suspend fun getAudioMixPreferences(
            channelId: String,
            joinToken: String,
        ): AudioMixPreferences? {
            getCalls += 1
            if (legacyAudioMixUnavailable) return null
            return AudioMixPreferences(
                channelId = channelId,
                roomName = "mumbo-$channelId",
                listenerIdentity = "alice",
                mode = storedMode,
                reason = if (storedMode == DownlinkAudioMode.Mixed) {
                    AudioMixReason.Default
                } else {
                    AudioMixReason.ClientOverride
                },
                revision = revisionCounter,
                appliedRevision = appliedRevisionValue,
                syncState = if (appliedRevisionValue >= revisionCounter) {
                    AudioMixSyncState.Applied
                } else {
                    AudioMixSyncState.Pending
                },
            )
        }

        override suspend fun putAudioMixPreferences(
            channelId: String,
            joinToken: String,
            request: AudioMixPreferencesUpdate,
        ): AudioMixPreferences? {
            putUpdates += channelId to request
            failNextPutWith?.let { err ->
                failNextPutWith = null
                throw err
            }
            if (legacyAudioMixUnavailable) return null
            request.mode?.let { storedMode = it }
            revisionCounter += 3L // Non-contiguous monotonic revision jump (ADR-0009 §5)
            if (autoAckImmediately) {
                appliedRevisionValue = revisionCounter
            }
            return AudioMixPreferences(
                channelId = channelId,
                roomName = "mumbo-$channelId",
                listenerIdentity = "alice",
                mode = storedMode,
                reason = if (storedMode == DownlinkAudioMode.Mixed) {
                    AudioMixReason.Default
                } else {
                    AudioMixReason.ClientOverride
                },
                speakers = request.speakers.orEmpty(),
                revision = revisionCounter,
                appliedRevision = appliedRevisionValue,
                syncState = if (appliedRevisionValue >= revisionCounter) {
                    AudioMixSyncState.Applied
                } else {
                    AudioMixSyncState.Pending
                },
            )
        }

        override suspend fun deleteAudioMixPreferences(
            channelId: String,
            joinToken: String,
        ): AudioMixPreferences? {
            deleteChannels += channelId
            if (legacyAudioMixUnavailable) return null
            revisionCounter += 1L
            appliedRevisionValue = revisionCounter
            storedMode = DownlinkAudioMode.Mixed
            return AudioMixPreferences(
                channelId = channelId,
                roomName = "mumbo-$channelId",
                listenerIdentity = "alice",
                mode = DownlinkAudioMode.Mixed,
                reason = AudioMixReason.Default,
                speakers = emptyMap(),
                revision = revisionCounter,
                appliedRevision = appliedRevisionValue,
                syncState = AudioMixSyncState.Applied,
            )
        }
    }

    private fun createViewModel(
        api: AudioMixFakeApiClient,
        voice: FakeVoiceTransport = FakeVoiceTransport(),
        prefsStore: AudioMixPreferencesStore = InMemoryAudioMixPreferencesStore(),
    ): ChannelSessionViewModel = ChannelSessionViewModel(
        voiceTransport = voice,
        apiClientFactory = { api },
        ioDispatcher = testDispatcher,
        audioMixPreferencesStore = prefsStore,
    )

    private val testBookmark = ServerBookmark(
        id = "srv-mix",
        name = "Mix Server",
        baseUrl = "https://mix.example.invalid",
        identity = "alice",
        displayName = "Alice",
    )

    @Before
    fun setUp() {
        Dispatchers.setMain(testDispatcher)
    }

    @After
    fun tearDown() {
        Dispatchers.resetMain()
    }

    @Test
    fun `explicit preferred_audio_mix_mode is sent on token create and dynamically read on scheduled token refresh`() = runTest {
        val api = AudioMixFakeApiClient(
            channels = listOf(generalChannel, loungeChannel),
            tokenTtlSeconds = 60L, // Refresh scheduled at 80% = 48_000 ms
        )
        val voice = FakeVoiceTransport()
        val vm = createViewModel(api, voice)

        vm.connectToServer(testBookmark)
        advanceUntilIdle()
        vm.joinChannel(generalChannel)
        runCurrent()

        // Join sent explicit "mixed".
        assertEquals(DownlinkAudioMode.Mixed, api.tokenRequests.last().preferredAudioMixMode)
        assertEquals(DownlinkAudioMode.Mixed, vm.uiState.value.downlinkAudioStatus.mode)

        // Live hot-switch to Direct BEFORE the scheduled token refresh fires.
        vm.setDownlinkAudioMode(DownlinkAudioMode.Direct)
        runCurrent()
        assertEquals(DownlinkAudioMode.Direct, vm.uiState.value.downlinkAudioStatus.mode)
        assertEquals(1, voice.connectCallCount) // Zero reconnect!

        // Advance time past the 48 s refresh delay -> refresh MUST dynamically send "direct", NOT frozen "mixed"!
        advanceTimeBy(48_100L)
        runCurrent()
        assertEquals(1, api.refreshRequests.size)
        assertEquals(DownlinkAudioMode.Direct, api.refreshRequests.last().preferredAudioMixMode)

        // Clean up active channel to stop periodic timers before runTest exits.
        vm.leaveChannel()
        advanceUntilIdle()
    }

    @Test
    fun `non-split volume mute and reset debounce 50ms to PUT and DELETE without touching local playout`() = runTest {
        val api = AudioMixFakeApiClient(channels = listOf(generalChannel), tokenTtlSeconds = null)
        val voice = FakeVoiceTransport()
        val vm = createViewModel(api, voice)

        vm.connectToServer(testBookmark)
        advanceUntilIdle()
        vm.joinChannel(generalChannel)
        advanceUntilIdle()
        api.putUpdates.clear()

        // Rapid slider drag coalesces into ONE debounced PUT at ~50ms.
        vm.setUserVolume("bob", 1.2f)
        vm.setUserVolume("bob", 1.6f)
        vm.setUserVolume("bob", 2.0f)
        vm.setUserLocallyMuted("bob", true)
        advanceTimeBy(49L)
        runCurrent()
        assertTrue("Expected zero PUTs before 50ms debounce elapses", api.putUpdates.isEmpty())
        assertEquals("Non-split Mixed speaker must NEVER trigger local playout writes", 0, voice.localPlayoutUpdateCount)

        advanceTimeBy(2L)
        runCurrent()
        assertEquals(1, api.putUpdates.size)
        val bobPref = api.putUpdates.single().second.speakers?.get("bob")
        assertNotNull(bobPref)
        assertEquals(2.0, bobPref!!.volume, 0.001)
        assertTrue(bobPref.muted)
        assertFalse(bobPref.split)

        // Resetting the sole user audio override debounces to DELETE /audio-mix/preferences.
        vm.resetUserAudio("bob")
        advanceTimeBy(55L)
        runCurrent()
        assertEquals(listOf("general"), api.deleteChannels)

        vm.leaveChannel()
        advanceUntilIdle()
    }

    @Test
    fun `anti-double-audio split-out waits for ACK and re-fold unsubscribes raw BEFORE PUT split false`() = runTest {
        val api = AudioMixFakeApiClient(
            channels = listOf(generalChannel),
            tokenTtlSeconds = null,
            autoAckImmediately = false,
        )
        val voice = FakeVoiceTransport()
        voice.deferFoldUnsubscribeCompletions = true
        val vm = createViewModel(api, voice)

        vm.connectToServer(testBookmark)
        advanceUntilIdle()
        vm.joinChannel(generalChannel)
        advanceUntilIdle()
        api.putUpdates.clear()

        // Split-out step 1: send PUT { split: true }; raw track MUST stay unsubscribed until applied_revision >= revision!
        vm.setUserSplitTrack("bob", true)
        runCurrent()
        assertEquals(1, api.putUpdates.size)
        assertTrue(api.putUpdates.last().second.speakers?.get("bob")?.split == true)
        assertFalse("Raw track must NOT subscribe before server ACK", "bob" in voice.currentDownlinkAudioRouting.subscribedRawIdentities)
        assertEquals(AudioMixSpeakerPhase.SPLIT_REQUESTED, vm.audioMixCoordinator.speakerPhase("bob"))

        // Server acknowledges revision via poll -> raw track now subscribes!
        api.appliedRevisionValue = api.revisionCounter
        advanceTimeBy(AudioMixCoordinator.DEFAULT_ACK_POLL_INTERVAL_MS + 5L)
        runCurrent()
        assertTrue("bob" in voice.currentDownlinkAudioRouting.subscribedRawIdentities)
        assertEquals(AudioMixSpeakerPhase.RAW_SUBSCRIBING, vm.audioMixCoordinator.speakerPhase("bob"))
        voice.emitDownlinkAudioEvent(DownlinkAudioTransportEvent.RawTrackSubscribed("bob"))
        runCurrent()
        assertEquals(AudioMixSpeakerPhase.SPLIT, vm.audioMixCoordinator.speakerPhase("bob"))

        // Now local volume updates on split speaker DO apply locally!
        val playoutBefore = voice.localPlayoutUpdateCount
        vm.setUserVolume("bob", 1.5f)
        runCurrent()
        assertEquals(playoutBefore + 1, voice.localPlayoutUpdateCount)

        // Re-fold step 1: MUST mute & unsubscribe raw track FIRST; PUT { split: false } MUST NOT fire yet!
        api.putUpdates.clear()
        vm.setUserSplitTrack("bob", false)
        runCurrent()
        assertEquals(listOf("bob"), voice.preparedFoldUnsubscribeIdentities)
        assertTrue("bob" in voice.currentDownlinkAudioRouting.locallyMutedForFoldIdentities)
        assertFalse("bob" in voice.currentDownlinkAudioRouting.subscribedRawIdentities)
        assertTrue("PUT { split: false } must wait until raw unsubscribe completes", api.putUpdates.isEmpty())

        // Re-fold step 2: once unsubscribe completes, PUT { split: false } fires!
        voice.completePendingFoldUnsubscribe("bob")
        runCurrent()
        assertEquals(1, api.putUpdates.size)
        assertFalse(api.putUpdates.last().second.speakers?.get("bob")?.split == true)

        vm.leaveChannel()
        advanceUntilIdle()
    }

    @Test
    fun `single-speaker split ACK timeout and API error stay strictly isolated without dropping room to Direct`() = runTest {
        val api = AudioMixFakeApiClient(
            channels = listOf(generalChannel),
            tokenTtlSeconds = null,
            autoAckImmediately = true,
        )
        val voice = FakeVoiceTransport()
        val vm = createViewModel(api, voice)

        vm.connectToServer(testBookmark)
        advanceUntilIdle()
        vm.joinChannel(generalChannel)
        advanceUntilIdle()

        // Split carol successfully first.
        vm.setUserSplitTrack("carol", true)
        runCurrent()
        assertTrue("carol" in vm.uiState.value.downlinkAudioStatus.splitIdentities)

        // Attempt to split bob with NO ACK -> 3 s timeout reverts ONLY bob to Mixed; carol & room stay Mixed!
        api.autoAckImmediately = false
        vm.setUserSplitTrack("bob", true)
        runCurrent()
        assertFalse("bob" in voice.currentDownlinkAudioRouting.subscribedRawIdentities)

        advanceTimeBy(AudioMixCoordinator.DEFAULT_SPEAKER_ACK_TIMEOUT_MS + 50L)
        runCurrent()
        val statusAfterTimeout = vm.uiState.value.downlinkAudioStatus
        assertEquals(DownlinkAudioMode.Mixed, statusAfterTimeout.mode)
        assertTrue("carol" in statusAfterTimeout.splitIdentities)
        assertFalse("bob" in statusAfterTimeout.splitIdentities)
        assertNotNull(statusAfterTimeout.failedSplitIdentities["bob"])

        // Single-speaker API failure on dave also stays strictly scoped to dave!
        api.failNextPutWith = MumboApiException.HttpError(500, "internal_error", "transient")
        vm.setUserSplitTrack("dave", true)
        runCurrent()
        val statusAfterErr = vm.uiState.value.downlinkAudioStatus
        assertEquals(DownlinkAudioMode.Mixed, statusAfterErr.mode)
        assertTrue("carol" in statusAfterErr.splitIdentities)
        assertFalse("dave" in statusAfterErr.splitIdentities)
        assertNotNull(statusAfterErr.failedSplitIdentities["dave"])

        vm.leaveChannel()
        advanceUntilIdle()
    }

    @Test
    fun `live in-room Mixed to Direct to Mixed hot-switch preserves split speakers and handles grace timeout`() = runTest {
        val api = AudioMixFakeApiClient(
            channels = listOf(generalChannel),
            tokenTtlSeconds = null,
            autoAckImmediately = true,
        )
        val voice = FakeVoiceTransport()
        val vm = createViewModel(api, voice)

        vm.connectToServer(testBookmark)
        advanceUntilIdle()
        vm.joinChannel(generalChannel)
        advanceUntilIdle()
        val connectsAfterJoin = voice.connectCallCount

        vm.setUserSplitTrack("bob", true)
        runCurrent()
        assertTrue("bob" in vm.uiState.value.downlinkAudioStatus.splitIdentities)

        // Hot-switch Mixed -> Direct (zero reconnect).
        vm.setDownlinkAudioMode(DownlinkAudioMode.Direct)
        runCurrent()
        assertEquals(connectsAfterJoin, voice.connectCallCount)
        assertEquals(DownlinkAudioMode.Direct, vm.uiState.value.downlinkAudioStatus.mode)
        assertEquals(AudioMixReason.ClientOverride, vm.uiState.value.downlinkAudioStatus.reason)
        assertFalse(voice.currentDownlinkAudioRouting.subscribeMixTrack)

        // Hot-switch Direct -> Mixed: stays Direct with muteMixTrackPlayout=true until MixTrackSubscribed arrives!
        vm.setDownlinkAudioMode(DownlinkAudioMode.Mixed)
        runCurrent()
        assertEquals(DownlinkAudioMode.Direct, vm.uiState.value.downlinkAudioStatus.mode)
        assertTrue(vm.uiState.value.downlinkAudioStatus.isModeSwitchInFlight)
        assertTrue(voice.currentDownlinkAudioRouting.subscribeMixTrack)
        assertTrue(voice.currentDownlinkAudioRouting.muteMixTrackPlayout)

        // Mix track subscribed -> completes atomic switch-over to Mixed preserving bob split!
        voice.emitDownlinkAudioEvent(DownlinkAudioTransportEvent.MixTrackSubscribed("mumbo-mix:alice"))
        runCurrent()
        assertEquals(connectsAfterJoin, voice.connectCallCount)
        assertEquals(DownlinkAudioMode.Mixed, vm.uiState.value.downlinkAudioStatus.mode)
        assertFalse(vm.uiState.value.downlinkAudioStatus.isModeSwitchInFlight)
        assertTrue("bob" in vm.uiState.value.downlinkAudioStatus.splitIdentities)

        // Timeout case: switch to Direct then back to Mixed WITHOUT MixTrackSubscribed -> 3s grace keeps Direct cleanly!
        vm.setDownlinkAudioMode(DownlinkAudioMode.Direct)
        runCurrent()
        vm.setDownlinkAudioMode(DownlinkAudioMode.Mixed)
        runCurrent()
        advanceTimeBy(AudioMixCoordinator.DEFAULT_MODE_SWITCH_TIMEOUT_MS + 50L)
        runCurrent()
        assertEquals(DownlinkAudioMode.Direct, vm.uiState.value.downlinkAudioStatus.mode)
        assertFalse(vm.uiState.value.downlinkAudioStatus.isModeSwitchInFlight)

        vm.leaveChannel()
        advanceUntilIdle()
    }

    @Test
    fun `persisted per-server manual split hydrates on channel join and on late remote join`() = runTest {
        val prefsStore = InMemoryAudioMixPreferencesStore()
        val api = AudioMixFakeApiClient(
            channels = listOf(generalChannel, loungeChannel),
            tokenTtlSeconds = null,
            autoAckImmediately = true,
        )
        val voice1 = FakeVoiceTransport()
        val vm1 = createViewModel(api, voice1, prefsStore)
        vm1.connectToServer(testBookmark)
        advanceUntilIdle()
        vm1.joinChannel(generalChannel)
        advanceUntilIdle()

        // Persist manual splits for bob and zoe and volume for maya on this server.
        vm1.setUserSplitTrack("bob", true)
        vm1.setUserSplitTrack("zoe", true)
        vm1.setUserVolume("maya", 1.8f)
        advanceTimeBy(60L)
        runCurrent()
        vm1.leaveChannel()
        advanceUntilIdle()

        // Brand-new ViewModel session on the same server (reconnect / restart) hydrates persisted split for bob!
        val voice2 = FakeVoiceTransport(
            initialParticipants = listOf(
                VoiceParticipant(id = "bob", displayName = "Bob", channelId = "lounge"),
            ),
        )
        val vm2 = createViewModel(api, voice2, prefsStore)
        vm2.connectToServer(testBookmark)
        advanceUntilIdle()
        api.putUpdates.clear()

        vm2.joinChannel(loungeChannel)
        advanceUntilIdle()
        assertTrue("Persisted split for present participant bob must hydrate on join", "bob" in vm2.uiState.value.downlinkAudioStatus.splitIdentities)
        assertFalse("Absent persisted participant zoe stays unsplit until joining", "zoe" in vm2.uiState.value.downlinkAudioStatus.splitIdentities)
        assertEquals(1.8f, vm2.uiState.value.userAudioOverride("maya").volume, 0.01f)

        // When persisted-split participant zoe joins the room later, late-join hydration auto-splits zoe!
        voice2.emitDownlinkAudioEvent(DownlinkAudioTransportEvent.RemoteParticipantJoined("zoe"))
        runCurrent()
        assertTrue("zoe" in vm2.uiState.value.downlinkAudioStatus.splitIdentities)

        vm2.leaveChannel()
        advanceUntilIdle()
    }

    @Test
    fun `extensible local FX auto-split hook splits automatically and re-folds when cleared`() = runTest {
        val api = AudioMixFakeApiClient(channels = listOf(generalChannel), tokenTtlSeconds = null)
        val voice = FakeVoiceTransport()
        val vm = createViewModel(api, voice)

        vm.connectToServer(testBookmark)
        advanceUntilIdle()
        vm.joinChannel(generalChannel)
        advanceUntilIdle()

        vm.setUserLocalFxActive("bob", true)
        runCurrent()
        assertTrue("bob" in vm.uiState.value.downlinkAudioStatus.splitIdentities)
        assertTrue(vm.uiState.value.userAudioOverride("bob").hasLocalFx)

        // Clearing local FX when manual split is off re-folds bob into Server Mix.
        vm.setUserLocalFxActive("bob", false)
        runCurrent()
        assertFalse("bob" in vm.uiState.value.downlinkAudioStatus.splitIdentities)

        vm.leaveChannel()
        advanceUntilIdle()
    }

    @Test
    fun `E2EE mixer disconnect legacy server and hidden mumbo-mixer fallbacks behave safely with live SFU speaking`() = runTest {
        val api = AudioMixFakeApiClient(
            channels = listOf(generalChannel, e2eeChannel),
            presence = listOf(
                PresenceParticipant(
                    identity = "mumbo-mixer",
                    displayName = "Mixer",
                    channelId = "general",
                    roomName = "mumbo-general",
                    joinedAt = "2027-01-01T00:00:00Z",
                ),
                PresenceParticipant(
                    identity = "bob",
                    displayName = "Bob",
                    channelId = "general",
                    roomName = "mumbo-general",
                    joinedAt = "2027-01-01T00:00:00Z",
                ),
            ),
            tokenTtlSeconds = null,
        )
        val voice = FakeVoiceTransport()
        val vm = createViewModel(api, voice)

        vm.connectToServer(testBookmark)
        advanceUntilIdle()
        // mumbo-mixer filtered out of presence.
        assertFalse(vm.uiState.value.presenceParticipants.any { it.identity == "mumbo-mixer" })

        // Join mixed channel; unsubscribed bob's SFU speaking state still drives green indicator.
        vm.joinChannel(generalChannel)
        advanceUntilIdle()
        voice.setParticipants(
            listOf(
                VoiceParticipant(id = "alice", displayName = "Alice", channelId = "general"),
                VoiceParticipant(id = "mumbo-mixer", displayName = "Mixer", channelId = "general"),
                VoiceParticipant(id = "bob", displayName = "Bob", channelId = "general", talkingState = TalkingState.Talking),
            ),
        )
        runCurrent()
        assertFalse(vm.uiState.value.voiceParticipants.any { it.id == "mumbo-mixer" })
        assertTrue("bob" in vm.speakingState.value.activeSpeakerIds)

        // Mixer participant disconnects -> immediate fallback to Direct (MixerUnavailable).
        voice.emitDownlinkAudioEvent(DownlinkAudioTransportEvent.MixerParticipantLeft("mumbo-mixer"))
        runCurrent()
        assertEquals(DownlinkAudioMode.Direct, vm.uiState.value.downlinkAudioStatus.mode)
        assertEquals(AudioMixReason.MixerUnavailable, vm.uiState.value.downlinkAudioStatus.reason)

        // Join E2EE channel -> fail-closed Direct (E2EE).
        vm.joinChannel(e2eeChannel)
        advanceUntilIdle()
        assertEquals(DownlinkAudioMode.Direct, vm.uiState.value.downlinkAudioStatus.mode)
        assertEquals(AudioMixReason.E2EE, vm.uiState.value.downlinkAudioStatus.reason)
        assertTrue(vm.uiState.value.effectiveActiveChannelE2EE)

        // Switching back to non-E2EE channel clears stale E2EE lock cleanly!
        vm.joinChannel(generalChannel)
        advanceUntilIdle()
        assertFalse(vm.uiState.value.effectiveActiveChannelE2EE)
        assertEquals(DownlinkAudioMode.Mixed, vm.uiState.value.downlinkAudioStatus.mode)

        // Runtime E2EE activation fails closed immediately to Direct.
        vm.configureE2EE(E2EEConfig(passphrase = "test-passphrase-1234"))
        runCurrent()
        assertEquals(DownlinkAudioMode.Direct, vm.uiState.value.downlinkAudioStatus.mode)
        assertEquals(AudioMixReason.E2EE, vm.uiState.value.downlinkAudioStatus.reason)

        vm.leaveChannel()
        advanceUntilIdle()
    }

    @Test
    fun `UI state resolvers and stats formatter match Apple ui-reference parity`() {
        assertFalse("Per-row scrolling shaders must stay banned", AudioMixUiStyle.USES_PER_ROW_SCROLLING_SHADER)

        val mixedStatus = DownlinkAudioStatus(
            mode = DownlinkAudioMode.Mixed,
            reason = AudioMixReason.Default,
            mixedTrackCount = 1,
            splitCount = 2,
            splitIdentities = setOf("bob", "carol"),
            isMixerHealthy = true,
            serverSupportsAudioMix = true,
        )
        val mixedEn = AudioMixStatsFormatter.format(mixedStatus, isChinese = false)
        assertEquals("Mixed: 1 track (+2 split)", mixedEn.primaryText)
        assertNull(mixedEn.fallbackReasonText)
        val mixedZh = AudioMixStatsFormatter.format(mixedStatus, isChinese = true)
        assertEquals("混音：1 条音轨（+2 拆轨）", mixedZh.primaryText)

        val directOne = DownlinkAudioStatus(
            mode = DownlinkAudioMode.Direct,
            reason = AudioMixReason.E2EE,
            directTrackCount = 1,
            isE2EEChannel = true,
        )
        val directOneEn = AudioMixStatsFormatter.format(directOne, isChinese = false)
        assertEquals("Direct: 1 track", directOneEn.primaryText)
        assertEquals("E2EE", directOneEn.fallbackReasonText)
        assertFalse(directOneEn.isWarningReason)

        val directFiveUnavailable = DownlinkAudioStatus(
            mode = DownlinkAudioMode.Direct,
            reason = AudioMixReason.MixerUnavailable,
            directTrackCount = 5,
            isMixerHealthy = false,
            serverSupportsAudioMix = true,
        )
        val directFiveEn = AudioMixStatsFormatter.format(directFiveUnavailable, isChinese = false)
        assertEquals("Direct: 5 tracks", directFiveEn.primaryText)
        assertEquals("Mixer Unavailable", directFiveEn.fallbackReasonText)
        assertTrue(directFiveEn.isWarningReason)

        // Non-E2EE Direct Per-User mode keeps per-user choice editable + Switch to Server Mixed CTA!
        val directClientOverrideStatus = DownlinkAudioStatus(
            mode = DownlinkAudioMode.Direct,
            reason = AudioMixReason.ClientOverride,
            directTrackCount = 3,
            isMixerHealthy = true,
            serverSupportsAudioMix = true,
            isE2EEChannel = false,
        )
        val perUserDirect = PerUserAudioMixControlState.resolve(
            userId = "bob",
            override = UserAudioOverride(isSplit = true),
            status = directClientOverrideStatus,
            preferredMode = DownlinkAudioMode.Direct,
            isConnectedToServer = true,
            serverSupportsAudioMix = true,
            isInVoiceChannel = true,
            isE2EEChannel = false,
        )
        assertEquals(PerUserAudioMixInteractionMode.DirectClientOverride, perUserDirect.interactionMode)
        assertEquals(AudioMixBadgeKind.SPLIT_TRACK_LOCAL_FX, perUserDirect.badgeKind)
        assertTrue(perUserDirect.isManualSplitPersisted)

        // Disabled ONLY on E2EE / mixer_unavailable / legacy server.
        val e2eePicker = DownlinkAudioPickerState.resolve(
            preferredMode = DownlinkAudioMode.Mixed,
            status = directOne,
            isConnectedToServer = true,
            serverSupportsAudioMix = true,
            isInVoiceChannel = true,
            isE2EEChannel = true,
        )
        assertFalse(e2eePicker.isEnabled)
        assertEquals(DownlinkAudioDisabledReason.E2EE, e2eePicker.disabledReason)

        val legacyPicker = DownlinkAudioPickerState.resolve(
            preferredMode = DownlinkAudioMode.Mixed,
            status = DownlinkAudioStatus.DEFAULT_DIRECT,
            isConnectedToServer = true,
            serverSupportsAudioMix = false,
            isInVoiceChannel = false,
            isE2EEChannel = false,
        )
        assertFalse(legacyPicker.isEnabled)
        assertEquals(DownlinkAudioDisabledReason.SERVER_UNSUPPORTED, legacyPicker.disabledReason)

        val unavailablePicker = DownlinkAudioPickerState.resolve(
            preferredMode = DownlinkAudioMode.Mixed,
            status = directFiveUnavailable,
            isConnectedToServer = true,
            serverSupportsAudioMix = true,
            isInVoiceChannel = true,
            isE2EEChannel = false,
        )
        assertFalse(unavailablePicker.isEnabled)
        assertEquals(DownlinkAudioDisabledReason.MIXER_UNAVAILABLE, unavailablePicker.disabledReason)

        // Disconnected per-user resolver reflects persisted manual split accurately.
        val disconnectedPersistedSplit = PerUserAudioMixControlState.resolve(
            userId = "bob",
            override = UserAudioOverride(isSplit = true),
            status = mixedStatus.copy(splitIdentities = emptySet(), splitCount = 0),
            preferredMode = DownlinkAudioMode.Mixed,
            isConnectedToServer = true,
            serverSupportsAudioMix = true,
            isInVoiceChannel = false,
            isE2EEChannel = false,
        )
        assertTrue(disconnectedPersistedSplit.isSplitActive)
        assertEquals(AudioMixBadgeKind.SPLIT_TRACK_LOCAL_FX, disconnectedPersistedSplit.badgeKind)
        assertTrue(disconnectedPersistedSplit.isManualSplitPersisted)
        assertFalse(disconnectedPersistedSplit.isPending)

        // Both manual split + local FX active: FX note shows independently of lock hint.
        val manualAndFx = PerUserAudioMixControlState.resolve(
            userId = "bob",
            override = UserAudioOverride(isSplit = true, hasLocalFx = true),
            status = mixedStatus,
            preferredMode = DownlinkAudioMode.Mixed,
            isConnectedToServer = true,
            serverSupportsAudioMix = true,
            isInVoiceChannel = true,
            isE2EEChannel = false,
        )
        assertTrue(manualAndFx.isAutoSplitForFx)
        assertFalse(manualAndFx.isLockedByActiveLocalFx)

        // Auto-split by local FX only (manual split false): both FX note and lock hint apply.
        val autoFxOnly = PerUserAudioMixControlState.resolve(
            userId = "bob",
            override = UserAudioOverride(isSplit = false, hasLocalFx = true),
            status = mixedStatus,
            preferredMode = DownlinkAudioMode.Mixed,
            isConnectedToServer = true,
            serverSupportsAudioMix = true,
            isInVoiceChannel = true,
            isE2EEChannel = false,
        )
        assertTrue(autoFxOnly.isAutoSplitForFx)
        assertTrue(autoFxOnly.isLockedByActiveLocalFx)
    }

    @Test
    fun `warm switch from locally-configured E2EE room to non-E2EE room clears E2EE and skips outgoing reconcile`() = runTest {
        val api = AudioMixFakeApiClient(
            channels = listOf(generalChannel, loungeChannel),
            tokenTtlSeconds = null,
        )
        val voice = FakeVoiceTransport()
        val vm = createViewModel(api, voice)

        vm.connectToServer(testBookmark)
        advanceUntilIdle()
        vm.joinChannel(generalChannel)
        advanceUntilIdle()
        assertEquals(DownlinkAudioMode.Mixed, vm.uiState.value.downlinkAudioStatus.mode)

        // Enable local E2EE inside room A -> immediate fail-closed Direct (E2EE).
        vm.configureE2EE(E2EEConfig(passphrase = "room-a-secret-key-1234"))
        runCurrent()
        assertTrue(vm.uiState.value.effectiveActiveChannelE2EE)
        assertEquals(DownlinkAudioMode.Direct, vm.uiState.value.downlinkAudioStatus.mode)
        assertEquals(AudioMixReason.E2EE, vm.uiState.value.downlinkAudioStatus.reason)

        // Warm-switch to non-E2EE room B: must NOT inherit room A's E2EE and must stage routing
        // with reconcileActiveRoom = false so room A subscriptions are untouched before connect().
        voice.appliedDownlinkRoutings.clear()
        voice.appliedDownlinkRoutingReconcileFlags.clear()
        vm.joinChannel(loungeChannel)
        advanceUntilIdle()

        assertTrue(voice.appliedDownlinkRoutingReconcileFlags.isNotEmpty())
        assertFalse(
            "Pre-connect routing staging must pass reconcileActiveRoom = false",
            voice.appliedDownlinkRoutingReconcileFlags.first(),
        )
        assertEquals("lounge", vm.uiState.value.activeChannelId)
        assertFalse(vm.uiState.value.effectiveActiveChannelE2EE)
        assertEquals(DownlinkAudioMode.Mixed, vm.uiState.value.downlinkAudioStatus.mode)
        assertEquals(AudioMixReason.Default, vm.uiState.value.downlinkAudioStatus.reason)

        vm.leaveChannel()
        advanceUntilIdle()
    }

    @Test
    fun `pre-join configureE2EE with deferred transport e2eeEnabled fails closed before connect`() = runTest {
        val api = AudioMixFakeApiClient(
            channels = listOf(generalChannel),
            tokenTtlSeconds = null,
        )
        val voice = FakeVoiceTransport().apply {
            mimicDeferredPreJoinE2EEState = true
        }
        val vm = createViewModel(api, voice)

        vm.connectToServer(testBookmark)
        advanceUntilIdle()

        // Mirrors LiveKitVoiceTransport: configureE2EE while disconnected keeps e2eeEnabled=false
        // until connect() creates the Room, yet joinChannel must still stage Direct (E2EE) upfront!
        vm.configureE2EE(E2EEConfig(passphrase = "pre-join-secret-key-1234"))
        runCurrent()
        assertFalse(voice.state.value.e2eeEnabled)
        assertTrue(voice.hasPendingE2EEConfig)

        voice.appliedDownlinkRoutings.clear()
        voice.appliedDownlinkRoutingReconcileFlags.clear()
        vm.joinChannel(generalChannel)
        advanceUntilIdle()

        assertTrue(voice.appliedDownlinkRoutings.isNotEmpty())
        val stagedRouting = voice.appliedDownlinkRoutings.first()
        assertFalse("Pre-connect staging must pass reconcileActiveRoom = false", voice.appliedDownlinkRoutingReconcileFlags.first())
        assertFalse("Pre-join E2EE must never subscribe mumbo-mix track", stagedRouting.subscribeMixTrack)
        assertEquals(DownlinkAudioMode.Direct, stagedRouting.status.mode)
        assertEquals(AudioMixReason.E2EE, stagedRouting.status.reason)
        assertTrue(vm.uiState.value.effectiveActiveChannelE2EE)
        assertEquals(DownlinkAudioMode.Direct, vm.uiState.value.downlinkAudioStatus.mode)
        assertEquals(AudioMixReason.E2EE, vm.uiState.value.downlinkAudioStatus.reason)

        vm.leaveChannel()
        advanceUntilIdle()
    }

    @Test
    fun `direct connectToServer switch and deleteChannel cleanly reset stale E2EE and audio-mix state`() = runTest {
        val apiA = AudioMixFakeApiClient(
            channels = listOf(e2eeChannel, generalChannel),
            tokenTtlSeconds = 60L,
        )
        val apiB = AudioMixFakeApiClient(
            channels = listOf(loungeChannel),
            tokenTtlSeconds = null,
        )
        val serverBBookmark = ServerBookmark(
            id = "srv-mix-b",
            name = "Mix Server B",
            baseUrl = "https://mix-b.example.invalid",
            identity = "alice",
            displayName = "Alice",
        )
        val voice = FakeVoiceTransport()
        val vm = ChannelSessionViewModel(
            voiceTransport = voice,
            apiClientFactory = { bookmark ->
                if (bookmark.id == serverBBookmark.id) apiB else apiA
            },
            ioDispatcher = testDispatcher,
            audioMixPreferencesStore = InMemoryAudioMixPreferencesStore(),
        )

        // Connect to Server A and enter an E2EE room.
        vm.connectToServer(testBookmark)
        advanceUntilIdle()
        vm.joinChannel(e2eeChannel)
        runCurrent()
        assertTrue(vm.uiState.value.effectiveActiveChannelE2EE)
        assertEquals(DownlinkAudioMode.Direct, vm.uiState.value.downlinkAudioStatus.mode)

        // Directly connect to Server B without disconnectFromServer() -> must clear E2EE & refresh timer!
        vm.connectToServer(serverBBookmark)
        advanceUntilIdle()
        assertNull(vm.uiState.value.activeChannelId)
        assertFalse(vm.uiState.value.effectiveActiveChannelE2EE)
        assertTrue(vm.uiState.value.serverSupportsAudioMix)
        assertTrue("Stale Server A refresh timer must be cancelled on server switch", apiA.refreshRequests.isEmpty())

        // Join Mixed channel on Server B, split bob, then verify local volume tweak on split bob skips server PUT.
        vm.joinChannel(loungeChannel)
        advanceUntilIdle()
        assertEquals(DownlinkAudioMode.Mixed, vm.uiState.value.downlinkAudioStatus.mode)
        vm.setUserSplitTrack("bob", true)
        runCurrent()
        apiB.putUpdates.clear()
        val playoutBefore = voice.localPlayoutUpdateCount
        vm.setUserVolume("bob", 1.75f)
        advanceTimeBy(100L)
        runCurrent()
        assertEquals(playoutBefore + 1, voice.localPlayoutUpdateCount)
        assertTrue("Already-split LOCAL_TRACK speaker volume tweak must not trigger server PUT", apiB.putUpdates.isEmpty())

        // Deleting the active channel resets E2EE / coordinator state cleanly.
        vm.configureE2EE(E2EEConfig(passphrase = "temp-e2ee-before-delete"))
        runCurrent()
        assertTrue(vm.uiState.value.effectiveActiveChannelE2EE)
        vm.deleteChannel("lounge")
        advanceUntilIdle()
        assertNull(vm.uiState.value.activeChannelId)
        assertFalse(vm.uiState.value.effectiveActiveChannelE2EE)
    }

    @Test
    fun `disconnected pre-join E2EE config is zeroized on direct server switch and logout`() = runTest {
        val apiA = AudioMixFakeApiClient(channels = listOf(generalChannel), tokenTtlSeconds = null)
        val apiB = AudioMixFakeApiClient(channels = listOf(loungeChannel), tokenTtlSeconds = null)
        val serverBBookmark = ServerBookmark(
            id = "srv-mix-b2",
            name = "Mix Server B2",
            baseUrl = "https://mix-b2.example.invalid",
            identity = "alice",
            displayName = "Alice",
        )
        val voice = FakeVoiceTransport().apply {
            mimicDeferredPreJoinE2EEState = true
        }
        val vm = ChannelSessionViewModel(
            voiceTransport = voice,
            apiClientFactory = { bookmark ->
                if (bookmark.id == serverBBookmark.id) apiB else apiA
            },
            ioDispatcher = testDispatcher,
            audioMixPreferencesStore = InMemoryAudioMixPreferencesStore(),
        )

        // Connect to Server A without joining any voice channel, then stage pre-join E2EE key.
        vm.connectToServer(testBookmark)
        advanceUntilIdle()
        val serverAKey = ByteArray(16) { 0x5A }
        vm.configureE2EE(E2EEConfig(rawKeyBytes = serverAKey, keySize = E2EEKeySize.BITS_128))
        runCurrent()
        assertTrue(voice.hasPendingE2EEConfig)

        // Switch directly to Server B while still disconnected (hadActiveVoice == false):
        // must zeroize Server A key material and enter Server B's non-E2EE room in Mixed!
        vm.connectToServer(serverBBookmark)
        advanceUntilIdle()
        assertTrue("Server A pre-join E2EE key must be zeroized on server switch", serverAKey.all { it == 0.toByte() })
        assertFalse(voice.hasPendingE2EEConfig)
        assertFalse(vm.uiState.value.effectiveActiveChannelE2EE)

        voice.appliedDownlinkRoutings.clear()
        vm.joinChannel(loungeChannel)
        advanceUntilIdle()
        assertTrue(voice.appliedDownlinkRoutings.first().subscribeMixTrack)
        assertFalse(vm.uiState.value.effectiveActiveChannelE2EE)
        assertEquals(DownlinkAudioMode.Mixed, vm.uiState.value.downlinkAudioStatus.mode)
        assertEquals(AudioMixReason.Default, vm.uiState.value.downlinkAudioStatus.reason)

        // Leave channel, stage pre-join E2EE again while disconnected, then logout -> key must be zeroized.
        vm.leaveChannel()
        advanceUntilIdle()
        val logoutKey = ByteArray(16) { 0x3C }
        vm.configureE2EE(E2EEConfig(rawKeyBytes = logoutKey, keySize = E2EEKeySize.BITS_128))
        runCurrent()
        assertTrue(voice.hasPendingE2EEConfig)

        vm.logoutAuthSession()
        advanceUntilIdle()
        assertTrue("Pre-join E2EE key must be zeroized on disconnected logout", logoutKey.all { it == 0.toByte() })
        assertFalse(voice.hasPendingE2EEConfig)
    }

    @Test
    fun `unexpected disconnect from E2EE room zeroizes key and does not lock subsequent non-E2EE cold join`() = runTest {
        val api = AudioMixFakeApiClient(
            channels = listOf(generalChannel, loungeChannel),
            tokenTtlSeconds = null,
        )
        val voice = FakeVoiceTransport().apply {
            mimicDeferredPreJoinE2EEState = true
        }
        val vm = createViewModel(api, voice)

        vm.connectToServer(testBookmark)
        advanceUntilIdle()
        vm.joinChannel(generalChannel)
        advanceUntilIdle()
        assertEquals(DownlinkAudioMode.Mixed, vm.uiState.value.downlinkAudioStatus.mode)

        // Enable local E2EE inside room A.
        val roomAKey = ByteArray(16) { 0x7E }
        vm.configureE2EE(E2EEConfig(rawKeyBytes = roomAKey, keySize = E2EEKeySize.BITS_128))
        runCurrent()
        assertTrue(voice.hasPendingE2EEConfig)
        assertTrue(vm.uiState.value.effectiveActiveChannelE2EE)
        assertEquals(DownlinkAudioMode.Direct, vm.uiState.value.downlinkAudioStatus.mode)
        assertEquals(AudioMixReason.E2EE, vm.uiState.value.downlinkAudioStatus.reason)

        // Unexpected room disconnect (mimicking LiveKit RoomEvent.Disconnected) must zeroize E2EE key!
        voice.simulateUnexpectedRoomDisconnected("network dropped")
        advanceUntilIdle()
        assertTrue("Room A E2EE key must be zeroized on unexpected disconnect", roomAKey.all { it == 0.toByte() })
        assertFalse(voice.hasPendingE2EEConfig)
        assertNull(vm.uiState.value.activeChannelId)
        assertFalse(vm.uiState.value.effectiveActiveChannelE2EE)

        // Cold-joining non-E2EE room B afterward must enter Mixed cleanly (not locked in Direct E2EE).
        voice.appliedDownlinkRoutings.clear()
        vm.joinChannel(loungeChannel)
        advanceUntilIdle()
        assertTrue(voice.appliedDownlinkRoutings.first().subscribeMixTrack)
        assertFalse(vm.uiState.value.effectiveActiveChannelE2EE)
        assertEquals(DownlinkAudioMode.Mixed, vm.uiState.value.downlinkAudioStatus.mode)
        assertEquals(AudioMixReason.Default, vm.uiState.value.downlinkAudioStatus.reason)

        vm.leaveChannel()
        advanceUntilIdle()
    }

    @Test
    fun `pre-join E2EE key survives token fetch failure so retryChannelSwitch stays Direct E2EE`() = runTest {
        val api = AudioMixFakeApiClient(
            channels = listOf(generalChannel),
            tokenTtlSeconds = null,
        )
        val voice = FakeVoiceTransport().apply {
            mimicDeferredPreJoinE2EEState = true
        }
        val vm = createViewModel(api, voice)

        vm.connectToServer(testBookmark)
        advanceUntilIdle()

        val preJoinKey = ByteArray(16) { 0x6B }
        vm.configureE2EE(E2EEConfig(rawKeyBytes = preJoinKey, keySize = E2EEKeySize.BITS_128))
        runCurrent()
        assertTrue(voice.hasPendingE2EEConfig)

        // First join attempt fails while minting join token (before voiceTransport.connect).
        api.failNextTokenCreateWith = MumboApiException.HttpError(503, "unavailable", "transient")
        vm.joinChannel(generalChannel)
        advanceUntilIdle()

        assertEquals(ChannelSwitchPhase.FAILED, vm.channelSwitchState.value.status.phase)
        assertNull(vm.uiState.value.activeChannelId)
        assertTrue("Pre-join E2EE key must NOT be zeroized on token fetch failure", preJoinKey.all { it == 0x6B.toByte() })
        assertTrue(voice.hasPendingE2EEConfig)

        // Retrying the channel switch must still stage and enter Direct (E2EE), never plaintext Mixed!
        voice.appliedDownlinkRoutings.clear()
        vm.retryChannelSwitch()
        advanceUntilIdle()

        assertEquals("general", vm.uiState.value.activeChannelId)
        assertFalse("Retry with pre-join E2EE must not subscribe mumbo-mix", voice.appliedDownlinkRoutings.first().subscribeMixTrack)
        assertTrue(vm.uiState.value.effectiveActiveChannelE2EE)
        assertEquals(DownlinkAudioMode.Direct, vm.uiState.value.downlinkAudioStatus.mode)
        assertEquals(AudioMixReason.E2EE, vm.uiState.value.downlinkAudioStatus.reason)
        assertTrue(preJoinKey.all { it == 0x6B.toByte() })

        vm.leaveChannel()
        advanceUntilIdle()
    }

    @Test
    fun `failed switch token fetch while active E2EE room is reconnecting preserves live E2EE key`() = runTest {
        val api = AudioMixFakeApiClient(
            channels = listOf(generalChannel, loungeChannel),
            tokenTtlSeconds = null,
        )
        val voice = FakeVoiceTransport()
        val vm = createViewModel(api, voice)

        vm.connectToServer(testBookmark)
        advanceUntilIdle()
        vm.joinChannel(generalChannel)
        advanceUntilIdle()

        // Enable local E2EE inside room A.
        val roomAKey = ByteArray(16) { 0x4D }
        vm.configureE2EE(E2EEConfig(rawKeyBytes = roomAKey, keySize = E2EEKeySize.BITS_128))
        runCurrent()
        assertTrue(vm.uiState.value.isActiveChannelE2EE)
        assertEquals(DownlinkAudioMode.Direct, vm.uiState.value.downlinkAudioStatus.mode)
        assertEquals(AudioMixReason.E2EE, vm.uiState.value.downlinkAudioStatus.reason)

        // Simulate transient LiveKit RoomEvent.Reconnecting (Connecting state while room A stays alive).
        voice.simulateReconnecting("mumbo-general")
        runCurrent()
        assertTrue(vm.uiState.value.connectionState is VoiceConnectionState.Connecting)

        // Attempt switching to room B, but token mint fails (403) before connect() is touched.
        api.failNextTokenCreateWith = MumboApiException.HttpError(403, "forbidden", "denied")
        vm.joinChannel(loungeChannel)
        advanceUntilIdle()

        assertEquals(ChannelSwitchPhase.FAILED, vm.channelSwitchState.value.status.phase)
        assertEquals("general", vm.uiState.value.activeChannelId)
        assertTrue("Active reconnecting room E2EE key must NOT be zeroized on failed switch", roomAKey.all { it == 0x4D.toByte() })
        assertTrue(voice.hasPendingE2EEConfig)
        assertTrue(vm.uiState.value.isActiveChannelE2EE)
        assertTrue(vm.uiState.value.effectiveActiveChannelE2EE)
        assertEquals(DownlinkAudioMode.Direct, vm.uiState.value.downlinkAudioStatus.mode)
        assertEquals(AudioMixReason.E2EE, vm.uiState.value.downlinkAudioStatus.reason)
        assertEquals(1, vm.rotateE2EEKey())

        vm.leaveChannel()
        advanceUntilIdle()
    }
}
