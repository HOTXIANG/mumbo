package com.mumbo.feature.channels

import com.mumbo.core.network.Channel
import com.mumbo.core.network.ChannelLiveResponse
import com.mumbo.core.network.ChannelReadCursorsResponse
import com.mumbo.core.network.CreateChannelRequest
import com.mumbo.core.network.CreateTokenRequest
import com.mumbo.core.network.DirectConversation
import com.mumbo.core.network.DirectConversationListResponse
import com.mumbo.core.network.HealthResponse
import com.mumbo.core.network.JoinTokenResponse
import com.mumbo.core.network.MessageDto
import com.mumbo.core.network.MessageListResponse
import com.mumbo.core.network.MumboControlPlaneClient
import com.mumbo.core.network.PresenceParticipant
import com.mumbo.core.network.PublicEvent
import com.mumbo.core.network.ReadCursorDto
import com.mumbo.core.network.ServerBookmark
import com.mumbo.core.network.ServerInfo
import com.mumbo.core.network.SetReadCursorRequest
import com.mumbo.core.voice.ChannelSwitchPhase
import com.mumbo.core.voice.ChannelSwitchProgress
import com.mumbo.core.voice.ChannelSwitchStatus
import com.mumbo.core.voice.FakeVoiceTransport
import com.mumbo.core.voice.JoinTimingDiagnostics
import com.mumbo.core.voice.TalkingState
import com.mumbo.core.voice.VoiceParticipant
import com.mumbo.core.voice.VoiceSessionSnapshot
import com.mumbo.core.voice.VoiceTransport
import com.mumbo.feature.channels.ui.IMessageChatPresentation
import com.mumbo.feature.channels.ui.NeoMumbleTokens
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.ExperimentalCoroutinesApi
import kotlinx.coroutines.flow.Flow
import kotlinx.coroutines.flow.MutableSharedFlow
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.launch
import kotlinx.coroutines.test.StandardTestDispatcher
import kotlinx.coroutines.test.UnconfinedTestDispatcher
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
class UiScrollPerfTest {

    private val testDispatcher = StandardTestDispatcher()

    @Before
    fun setUp() {
        Dispatchers.setMain(testDispatcher)
    }

    @After
    fun tearDown() {
        Dispatchers.resetMain()
    }

    private class MinimalFakeApiClient(
        private val channels: List<Channel> = emptyList(),
    ) : MumboControlPlaneClient {
        override suspend fun healthz(): HealthResponse = HealthResponse("ok")
        override suspend fun getServerInfo(): ServerInfo = ServerInfo(
            name = "Perf Server",
            version = "1.0.0",
            protocolVersion = "1",
            livekitUrl = "wss://live.example.invalid",
            rootChannelId = "root",
            channelCount = channels.size,
        )
        override suspend fun listChannels(): List<Channel> = channels
        override suspend fun createChannel(request: CreateChannelRequest): Channel =
            throw UnsupportedOperationException()
        override suspend fun deleteChannel(id: String) = Unit
        override suspend fun createChannelToken(
            channelId: String,
            request: CreateTokenRequest,
        ): JoinTokenResponse = JoinTokenResponse(
            url = "wss://live.example.invalid",
            token = "tok",
            channelId = channelId,
            roomName = "mumbo-$channelId",
            identity = request.identity,
            displayName = request.displayName,
            expiresAt = "2026-12-31T00:00:00Z",
        )
        override suspend fun listPresence(): List<PresenceParticipant> = emptyList()
    }

    @Test
    fun `50 local input monitor ticks emit zero times on uiState and route to localInputMonitor`() = runTest {
        val fakeVoice = FakeVoiceTransport()
        val vm = ChannelSessionViewModel(
            voiceTransport = fakeVoice,
            apiClientFactory = { MinimalFakeApiClient() },
            ioDispatcher = testDispatcher,
        )
        advanceUntilIdle()

        var uiEmissions = 0
        var monitorEmissions = 0
        val collectDispatcher = UnconfinedTestDispatcher(testScheduler)
        val uiJob = launch(collectDispatcher) {
            vm.uiState.collect { uiEmissions += 1 }
        }
        val monitorJob = launch(collectDispatcher) {
            vm.localInputMonitor.collect { monitorEmissions += 1 }
        }
        val baselineUiEmissions = uiEmissions
        val baselineMonitorEmissions = monitorEmissions

        vm.setLocalInputMonitorEnabled(true)
        for (i in 1..50) {
            val level = i.toFloat() / 50f
            val dbfs = -60f + i.toFloat()
            fakeVoice.emitLocalInputMonitorLevel(level, dbfs)
            advanceUntilIdle()
        }

        assertEquals(baselineUiEmissions, uiEmissions)
        assertTrue(monitorEmissions > baselineMonitorEmissions)
        assertEquals(1f, vm.localInputMonitor.value.level, 0.001f)
        assertEquals(-10f, vm.localInputMonitor.value.dbfs, 0.001f)
        assertEquals(0f, vm.uiState.value.localInputMonitorLevel, 0.001f)
        assertEquals(-60f, vm.uiState.value.localInputMonitorDbfs, 0.001f)

        vm.setLocalInputMonitorEnabled(false)
        advanceUntilIdle()
        assertEquals(baselineUiEmissions, uiEmissions)
        assertEquals(0f, vm.localInputMonitor.value.level, 0.001f)
        assertEquals(-60f, vm.localInputMonitor.value.dbfs, 0.001f)

        uiJob.cancel()
        monitorJob.cancel()
    }

    @Test
    fun `speakingState deduplicates unchanged sets and transitions emit zero times on uiState`() = runTest {
        val fakeVoice = FakeVoiceTransport()
        val vm = ChannelSessionViewModel(
            voiceTransport = fakeVoice,
            apiClientFactory = { MinimalFakeApiClient() },
            ioDispatcher = testDispatcher,
        )
        val bookmark = ServerBookmark("srv-1", "Perf", "https://example.invalid", "alice", "Alice")
        vm.connectToServer(bookmark)
        advanceUntilIdle()

        val alicePassive = VoiceParticipant(id = "alice", displayName = "Alice", channelId = "root", talkingState = TalkingState.Passive)
        val bobPassive = VoiceParticipant(id = "bob", displayName = "Bob", channelId = "root", talkingState = TalkingState.Passive)
        fakeVoice.setParticipants(listOf(alicePassive, bobPassive))
        advanceUntilIdle()

        var uiEmissions = 0
        var speakingEmissions = 0
        val collectDispatcher = UnconfinedTestDispatcher(testScheduler)
        val uiJob = launch(collectDispatcher) {
            vm.uiState.collect { uiEmissions += 1 }
        }
        val speakingJob = launch(collectDispatcher) {
            vm.speakingState.collect { speakingEmissions += 1 }
        }
        val baselineUiEmissions = uiEmissions
        val baselineSpeakingEmissions = speakingEmissions

        // Alice starts speaking -> speakingState emits once, uiState emits 0 times.
        val aliceTalking = alicePassive.copy(talkingState = TalkingState.Talking)
        fakeVoice.setParticipants(listOf(aliceTalking, bobPassive))
        advanceUntilIdle()

        assertEquals(baselineUiEmissions, uiEmissions)
        assertEquals(baselineSpeakingEmissions + 1, speakingEmissions)
        assertEquals(setOf("alice"), vm.speakingState.value.activeSpeakerIds)
        assertTrue(vm.speakingState.value.isLocalSpeaking)

        // Same active speaker set (different list order) -> 0 extra speakingState or uiState emissions.
        fakeVoice.setParticipants(listOf(bobPassive, aliceTalking))
        advanceUntilIdle()
        // Wait: list order differs, so normalizedSnapshot differs only by list ordering — speakingState must still emit 0 extra times!
        assertEquals(baselineSpeakingEmissions + 1, speakingEmissions)

        val beforeRepeatUi = uiEmissions
        fakeVoice.setParticipants(listOf(bobPassive, aliceTalking.copy()))
        advanceUntilIdle()
        assertEquals(beforeRepeatUi, uiEmissions)
        assertEquals(baselineSpeakingEmissions + 1, speakingEmissions)

        // Alice stops speaking -> speakingState emits once, uiState emits 0 times.
        fakeVoice.setParticipants(listOf(bobPassive, alicePassive))
        advanceUntilIdle()
        assertEquals(beforeRepeatUi, uiEmissions)
        assertEquals(baselineSpeakingEmissions + 2, speakingEmissions)
        assertTrue(vm.speakingState.value.activeSpeakerIds.isEmpty())
        assertFalse(vm.speakingState.value.isLocalSpeaking)

        uiJob.cancel()
        speakingJob.cancel()
    }

    @Test
    fun `disconnect clears shared bitmap cache registry and resets telemetry flows`() = runTest {
        val fakeVoice = FakeVoiceTransport()
        val vm = ChannelSessionViewModel(
            voiceTransport = fakeVoice,
            apiClientFactory = { MinimalFakeApiClient() },
            ioDispatcher = testDispatcher,
        )
        val cache = BoundedBitmapCache<String, Int>(maxBytes = 100) { it }
        val registryToken = Any()
        SharedBitmapCacheRegistry.register(
            token = registryToken,
            onClear = { cache.evictAll() },
            onTrim = { level -> cache.onTrimMemory(level) },
        )
        val genBefore = SharedBitmapCacheRegistry.generation
        cache.put("dm_secret_img", 40)
        assertEquals(40, cache.sizeBytes)

        vm.setLocalInputMonitorEnabled(true)
        fakeVoice.emitLocalInputMonitorLevel(0.6f, -20f)
        advanceUntilIdle()
        assertEquals(0.6f, vm.localInputMonitor.value.level, 0.001f)

        vm.disconnectFromServer()
        advanceUntilIdle()

        assertTrue(SharedBitmapCacheRegistry.generation > genBefore)
        assertEquals(0, cache.sizeBytes)
        assertEquals(0, cache.entryCount)
        assertEquals(0f, vm.localInputMonitor.value.level, 0.001f)
        assertEquals(-60f, vm.localInputMonitor.value.dbfs, 0.001f)
        assertTrue(vm.speakingState.value.activeSpeakerIds.isEmpty())
        assertFalse(vm.speakingState.value.isLocalSpeaking)
    }

    @Test
    fun `contentType mapping is deterministic across channel and chat timeline variants`() {
        assertEquals(ChannelListContentType.ROOT_CHANNEL, channelRowContentType(depth = 0, hasParticipants = false))
        assertEquals(ChannelListContentType.CHILD_CHANNEL, channelRowContentType(depth = 1, hasParticipants = false))
        assertEquals(ChannelListContentType.EXPANDED_CHANNEL, channelRowContentType(depth = 0, hasParticipants = true))
        assertEquals(ChannelListContentType.EXPANDED_CHANNEL, channelRowContentType(depth = 2, hasParticipants = true))

        val base = ChannelChatMessage(
            id = "m1",
            channelId = "ch-1",
            senderId = "u1",
            senderName = "User 1",
            body = "hello",
            timestampLabel = "12:00",
        )
        assertEquals(ChatTimelineContentType.SYSTEM_PILL, chatMessageContentType(base.copy(isSystem = true)))
        assertEquals(ChatTimelineContentType.TEXT_SELF, chatMessageContentType(base.copy(isLocal = true)))
        assertEquals(ChatTimelineContentType.TEXT_PEER, chatMessageContentType(base.copy(isLocal = false)))
        assertEquals(
            ChatTimelineContentType.PHOTO_SINGLE,
            chatMessageContentType(base.copy(attachmentIds = listOf("a1"))),
        )
        assertEquals(
            ChatTimelineContentType.PHOTO_STACK,
            chatMessageContentType(base.copy(attachmentIds = listOf("a1", "a2"))),
        )

        val allTimelineTypes = listOf(
            ChatTimelineContentType.SHOW_EARLIER,
            ChatTimelineContentType.DM_EMPTY,
            ChatTimelineContentType.SYSTEM_PILL,
            ChatTimelineContentType.TIME_SEPARATOR,
            ChatTimelineContentType.SENDER_HEADER,
            ChatTimelineContentType.TEXT_SELF,
            ChatTimelineContentType.TEXT_PEER,
            ChatTimelineContentType.PHOTO_SINGLE,
            ChatTimelineContentType.PHOTO_STACK,
            ChatTimelineContentType.PENDING_ATTACHMENT,
            ChatTimelineContentType.TYPING_INDICATOR,
            ChatTimelineContentType.IME_SPACER,
        )
        assertTrue(ChatTimelineContentType.SENDER_HEADER.isNotBlank())
        assertTrue(ChatTimelineContentType.TIME_SEPARATOR.isNotBlank())
        assertEquals(allTimelineTypes.size, allTimelineTypes.toSet().size)
    }

    @Test
    fun `precomputeParentChannelIds matches linear scan across nested and orphan channels`() {
        assertTrue(precomputeParentChannelIds(emptyList()).isEmpty())

        val channels = listOf(
            Channel(id = "root", parentId = null, name = "Root", roomName = "r", createdAt = "2026-01-01T00:00:00Z"),
            Channel(id = "lobby", parentId = "root", name = "Lobby", roomName = "l", createdAt = "2026-01-01T00:00:00Z"),
            Channel(id = "sub", parentId = "lobby", name = "Sub", roomName = "s", createdAt = "2026-01-01T00:00:00Z"),
            Channel(id = "leaf", parentId = "lobby", name = "Leaf", roomName = "f", createdAt = "2026-01-01T00:00:00Z"),
            Channel(id = "orphan", parentId = "missing", name = "Orphan", roomName = "o", createdAt = "2026-01-01T00:00:00Z"),
        )
        val precomputed = precomputeParentChannelIds(channels)
        for (channel in channels) {
            val linear = channels.any { it.parentId == channel.id }
            assertEquals("Mismatch for ${channel.id}", linear, channel.id in precomputed)
        }
    }

    @Test
    fun `computeInSampleSize returns exact power of two bounds including zero and negative guards`() {
        assertEquals(1, IMessageChatPresentation.computeInSampleSize(0, 0, 768))
        assertEquals(1, IMessageChatPresentation.computeInSampleSize(-100, 800, 768))
        assertEquals(1, IMessageChatPresentation.computeInSampleSize(800, 600, 0))
        assertEquals(1, IMessageChatPresentation.computeInSampleSize(768, 512, 768))
        assertEquals(2, IMessageChatPresentation.computeInSampleSize(1536, 1024, 768))
        assertEquals(4, IMessageChatPresentation.computeInSampleSize(4000, 3000, 1024))
        assertEquals(4, IMessageChatPresentation.computeInSampleSize(3000, 4000, 1024))
        assertEquals(8, IMessageChatPresentation.computeInSampleSize(8192, 2000, 1024))
    }

    @Test
    fun `bounded bitmap cache enforces LRU eviction promotion replacement and onTrimMemory ratios`() {
        val cache = BoundedBitmapCache<String, Int>(maxBytes = 100) { it }

        // Oversized and non-positive entries are ignored.
        assertNull(cache.put("zero", 0))
        assertNull(cache.put("neg", -10))
        assertNull(cache.put("huge", 101))
        assertEquals(0, cache.sizeBytes)
        assertEquals(0, cache.entryCount)

        // Fill to 100 bytes: a(40), b(40), c(20).
        cache.put("a", 40)
        cache.put("b", 40)
        cache.put("c", 20)
        assertEquals(100, cache.sizeBytes)
        assertEquals(3, cache.entryCount)

        // Promote "a" so "b" becomes least-recently-used.
        assertEquals(40, cache.get("a"))
        cache.put("d", 30)
        assertNull(cache.get("b"))
        assertNotNull(cache.get("a"))
        assertNotNull(cache.get("c"))
        assertNotNull(cache.get("d"))
        assertEquals(90, cache.sizeBytes)

        // Replace existing key without leaking byte accounting.
        cache.put("c", 10)
        assertEquals(80, cache.sizeBytes)

        // Trim thresholds.
        val ratioCache = BoundedBitmapCache<String, Int>(maxBytes = 100) { it }
        fun refill() {
            ratioCache.evictAll()
            for (i in 1..10) ratioCache.put("k$i", 10)
        }

        refill()
        ratioCache.onTrimMemory(TrimMemoryLevels.RUNNING_MODERATE)
        assertTrue(ratioCache.sizeBytes <= 75)

        refill()
        ratioCache.onTrimMemory(TrimMemoryLevels.RUNNING_LOW)
        assertTrue(ratioCache.sizeBytes <= 50)

        refill()
        ratioCache.onTrimMemory(TrimMemoryLevels.UI_HIDDEN)
        assertTrue(ratioCache.sizeBytes <= 50)

        refill()
        ratioCache.onTrimMemory(TrimMemoryLevels.RUNNING_CRITICAL)
        assertTrue(ratioCache.sizeBytes <= 12)

        refill()
        ratioCache.onTrimMemory(TrimMemoryLevels.COMPLETE)
        assertEquals(0, ratioCache.sizeBytes)
        assertEquals(0, ratioCache.entryCount)
    }

    @Test
    fun `split layout hysteresis and conversation scroll state keys are deterministic`() {
        // Compact phones stay single-pane.
        assertFalse(NeoMumbleTokens.resolveSplitLayout(widthDp = 390f, currentlySplit = false))
        assertFalse(NeoMumbleTokens.resolveSplitLayout(widthDp = 412f, currentlySplit = true))

        // Hysteresis band [602, 626] preserves previous state.
        assertFalse(NeoMumbleTokens.resolveSplitLayout(widthDp = 615f, currentlySplit = false))
        assertTrue(NeoMumbleTokens.resolveSplitLayout(widthDp = 615f, currentlySplit = true))
        assertFalse(NeoMumbleTokens.resolveSplitLayout(widthDp = 602f, currentlySplit = false))
        assertTrue(NeoMumbleTokens.resolveSplitLayout(widthDp = 626f, currentlySplit = true))

        // Foldable unfold & tablet portrait/landscape activate split immediately on frame 1.
        assertTrue(NeoMumbleTokens.resolveSplitLayout(widthDp = 680f, currentlySplit = false))
        assertTrue(NeoMumbleTokens.resolveSplitLayout(widthDp = 800f, currentlySplit = false))
        assertTrue(NeoMumbleTokens.resolveSplitLayout(widthDp = 1280f, currentlySplit = false))

        // Conversation scroll keys stay stable across compact <-> split transitions.
        val chKey = conversationScrollStateKey(
            isDirectChat = false,
            directPeerIdentity = null,
            channelId = "lobby",
            channelName = "Lobby",
        )
        val dmKey = conversationScrollStateKey(
            isDirectChat = true,
            directPeerIdentity = "alice",
            channelId = "lobby",
            channelName = "Alice",
        )
        assertEquals("ch:lobby", chKey)
        assertEquals("dm:alice", dmKey)
    }

    private class PostJoinTrackingApiClient(
        private val channels: List<Channel>,
    ) : MumboControlPlaneClient {
        val sseEvents = MutableSharedFlow<PublicEvent>(extraBufferCapacity = 16)
        val sseTokensSeen = mutableListOf<String?>()
        val historyCalls = mutableListOf<String>()
        val getChannelCursorsCalls = mutableListOf<String>()
        val putChannelCursorCalls = mutableListOf<Pair<String, String>>()
        val liveStreamCalls = mutableListOf<String>()
        var listChannelsCalls: Int = 0
        var directConversationsCalls: Int = 0
        val tokenGates = mutableMapOf<String, CompletableDeferred<Unit>>()
        var directConversationsResponseOverride: DirectConversationListResponse? = null
        var returnHistoryMessages: Boolean = true

        override suspend fun healthz(): HealthResponse = HealthResponse("ok")
        override suspend fun getServerInfo(): ServerInfo = ServerInfo(
            name = "Perf Server",
            version = "1.0.0",
            protocolVersion = "1",
            livekitUrl = "wss://live.example.invalid",
            rootChannelId = "root",
            channelCount = channels.size,
        )

        override suspend fun listChannels(): List<Channel> {
            listChannelsCalls += 1
            return channels
        }

        override suspend fun createChannel(request: CreateChannelRequest): Channel =
            throw UnsupportedOperationException()

        override suspend fun deleteChannel(id: String) = Unit

        override suspend fun createChannelToken(
            channelId: String,
            request: CreateTokenRequest,
        ): JoinTokenResponse {
            tokenGates.remove(channelId)?.await()
            return JoinTokenResponse(
                url = "wss://live.example.invalid",
                token = "tok-$channelId",
                channelId = channelId,
                roomName = "mumbo-$channelId",
                identity = request.identity,
                displayName = request.displayName,
                expiresAt = "2026-12-31T00:00:00Z",
            )
        }

        override suspend fun listPresence(): List<PresenceParticipant> = emptyList()

        override fun streamEvents(
            lastEventId: String?,
            types: List<String>,
            bearerToken: String?,
        ): Flow<PublicEvent> {
            sseTokensSeen += bearerToken
            return sseEvents
        }

        override suspend fun listChannelMessages(
            channelId: String,
            before: String?,
            limit: Int,
            joinToken: String?,
        ): MessageListResponse {
            historyCalls += channelId
            if (!returnHistoryMessages) {
                return MessageListResponse(messages = emptyList())
            }
            return MessageListResponse(
                messages = listOf(
                    MessageDto(
                        id = "msg-$channelId-1",
                        seq = 1L,
                        scope = "channel",
                        channelId = channelId,
                        senderIdentity = "bob",
                        senderDisplayName = "Bob",
                        body = "Hello in $channelId",
                        createdAt = "2026-12-24T12:00:00Z",
                    ),
                ),
            )
        }

        override suspend fun getChannelReadCursors(
            channelId: String,
            bearerToken: String,
        ): ChannelReadCursorsResponse {
            getChannelCursorsCalls += channelId
            return ChannelReadCursorsResponse(channelId = channelId)
        }

        override suspend fun putChannelReadCursor(
            channelId: String,
            request: SetReadCursorRequest,
            bearerToken: String,
        ): ReadCursorDto {
            putChannelCursorCalls += channelId to request.lastReadMessageId
            return ReadCursorDto(
                identity = "alice",
                channelId = channelId,
                lastReadMessageId = request.lastReadMessageId,
                lastReadSeq = 1L,
                unreadCount = 0,
                updatedAt = "2026-12-24T12:00:01Z",
            )
        }

        override suspend fun listDirectConversations(
            bearerToken: String,
            limit: Int?,
        ): DirectConversationListResponse {
            directConversationsCalls += 1
            return directConversationsResponseOverride ?: DirectConversationListResponse()
        }

        override suspend fun listChannelLiveStreams(
            channelId: String,
            bearerToken: String?,
        ): ChannelLiveResponse {
            liveStreamCalls += channelId
            return ChannelLiveResponse(channelId = channelId, roomName = "mumbo-$channelId")
        }
    }

    @Test
    fun `channel switch CONNECT_MILESTONES and transport switchStatus updates emit zero times on uiState`() = runTest {
        val alpha = Channel(id = "alpha", parentId = "root", name = "Alpha", roomName = "r-alpha", createdAt = "2026-12-24T12:00:00Z")
        val fakeApi = PostJoinTrackingApiClient(listOf(alpha))
        val fakeVoice = FakeVoiceTransport()
        val transportState = MutableStateFlow(fakeVoice.state.value)
        val connectGate = CompletableDeferred<Unit>()
        val wrappedVoice = object : VoiceTransport by fakeVoice {
            override val state: StateFlow<VoiceSessionSnapshot> = transportState.asStateFlow()
            override suspend fun connect(joinToken: JoinTokenResponse) {
                connectGate.await()
            }
        }
        val vm = ChannelSessionViewModel(
            voiceTransport = wrappedVoice,
            apiClientFactory = { fakeApi },
            ioDispatcher = testDispatcher,
        )
        val bookmark = ServerBookmark("srv-1", "Perf", "https://example.invalid", "alice", "Alice")
        vm.connectToServer(bookmark)
        advanceUntilIdle()
        // Pre-select alpha with no feedback so optimistic click start is also a no-op on uiState.
        vm.selectChannel(alpha.id)
        advanceUntilIdle()

        var uiEmissions = 0
        var switchEmissions = 0
        val collectDispatcher = UnconfinedTestDispatcher(testScheduler)
        val uiJob = launch(collectDispatcher) {
            vm.uiState.collect { uiEmissions += 1 }
        }
        val switchJob = launch(collectDispatcher) {
            vm.channelSwitchState.collect { switchEmissions += 1 }
        }
        val baselineUiEmissions = uiEmissions
        val baselineSwitchEmissions = switchEmissions

        vm.joinChannel(alpha)
        // Duplicate tap while targeting alpha must be a complete no-op on both flows.
        val switchEmissionsAfterStart = switchEmissions
        vm.joinChannel(alpha)
        assertEquals(switchEmissionsAfterStart, switchEmissions)

        runCurrent()
        assertEquals(baselineUiEmissions, uiEmissions)
        assertEquals(ChannelSwitchPhase.CONNECTING_MEDIA, vm.channelSwitchState.value.phase)
        assertEquals(ChannelSwitchProgress.CONNECT_STARTED, vm.channelSwitchState.value.progress, 0f)
        val switchBeforeTicks = switchEmissions

        // Advance through every CONNECT_MILESTONES tick; uiState must emit 0 times.
        repeat(ChannelSwitchProgress.CONNECT_MILESTONES.size) {
            advanceTimeBy(ChannelSwitchProgress.CONNECT_TICK_MS)
            runCurrent()
        }
        assertEquals(baselineUiEmissions, uiEmissions)
        assertTrue(switchEmissions > switchBeforeTicks)
        assertEquals(ChannelSwitchProgress.CONNECT_MILESTONES.last(), vm.channelSwitchState.value.progress, 0f)
        assertEquals(ChannelSwitchStatus(), vm.uiState.value.switchStatus)

        // Transport switchStatus progress updates must also emit 0 times on uiState
        // (and 0 extra times on channelSwitchState while phase != READY).
        transportState.value = transportState.value.copy(
            switchStatus = ChannelSwitchStatus(
                generation = 1L,
                targetChannelId = alpha.id,
                phase = ChannelSwitchPhase.CONNECTING_MEDIA,
                progress = 0.72f,
            ),
        )
        runCurrent()
        assertEquals(baselineUiEmissions, uiEmissions)
        // A distinct transport switchStatus progress value passes MutableStateFlow conflation
        // and must still emit 0 extra times on both uiState and channelSwitchState.
        val switchBeforeNoOp = switchEmissions
        transportState.value = transportState.value.copy(
            switchStatus = ChannelSwitchStatus(
                generation = 1L,
                targetChannelId = alpha.id,
                phase = ChannelSwitchPhase.CONNECTING_MEDIA,
                progress = 0.75f,
            ),
        )
        runCurrent()
        assertEquals(baselineUiEmissions, uiEmissions)
        assertEquals(switchBeforeNoOp, switchEmissions)
        assertTrue(switchEmissions > baselineSwitchEmissions)

        // Complete join, then emit READY timing update on transport; timing merges into channelSwitchState with 0 uiState emissions.
        connectGate.complete(Unit)
        runCurrent()
        val uiAfterCommit = uiEmissions
        val timingUpdate = JoinTimingDiagnostics(audioPrepMs = 4.0, roomConnectMs = 12.0, micPublishMs = 18.0)
        transportState.value = transportState.value.copy(
            switchStatus = ChannelSwitchStatus(
                generation = 1L,
                targetChannelId = alpha.id,
                phase = ChannelSwitchPhase.READY,
                progress = 1f,
                timing = timingUpdate,
            ),
        )
        runCurrent()
        assertEquals(uiAfterCommit, uiEmissions)
        assertEquals(18.0, vm.channelSwitchState.value.timing?.micPublishMs ?: -1.0, 0.001)
        assertEquals(ChannelSwitchStatus(), vm.uiState.value.switchStatus)

        uiJob.cancel()
        switchJob.cancel()
    }

    @Test
    fun `post-join non-critical HTTP refreshes defer by POST_JOIN_REFRESH_DELAY_MS while preserving SSE DM row`() = runTest {
        val alpha = Channel(id = "alpha", parentId = "root", name = "Alpha", roomName = "r-alpha", createdAt = "2026-12-24T12:00:00Z")
        val fakeApi = PostJoinTrackingApiClient(listOf(alpha))
        fakeApi.directConversationsResponseOverride = DirectConversationListResponse(
            conversations = listOf(
                DirectConversation(
                    peerIdentity = "maya",
                    peerDisplayName = "Maya",
                    lastMessageId = "dm_stale_old",
                    lastMessageSeq = 5L,
                    lastMessagePreview = "stale old preview",
                    lastMessageSenderIdentity = "maya",
                    lastMessageAt = "2026-12-24T11:50:00Z",
                    unreadCount = 0,
                ),
            ),
        )
        val vm = ChannelSessionViewModel(
            voiceTransport = FakeVoiceTransport(),
            apiClientFactory = { fakeApi },
            ioDispatcher = testDispatcher,
        )
        val bookmark = ServerBookmark("srv-1", "Perf", "https://example.invalid", "alice", "Alice")
        vm.connectToServer(bookmark)
        advanceUntilIdle()
        val listChannelsAfterConnect = fakeApi.listChannelsCalls
        fakeApi.historyCalls.clear()
        fakeApi.sseTokensSeen.clear()

        vm.joinChannel(alpha)
        runCurrent()

        // Critical commit work ran immediately.
        assertEquals("alpha", vm.uiState.value.activeChannelId)
        assertEquals("tok-alpha", fakeApi.sseTokensSeen.last())
        assertEquals(listOf("alpha"), fakeApi.historyCalls)

        // Non-critical refreshes must NOT execute yet.
        assertTrue(fakeApi.getChannelCursorsCalls.isEmpty())
        assertTrue(fakeApi.putChannelCursorCalls.isEmpty())
        assertEquals(0, fakeApi.directConversationsCalls)
        assertEquals(listChannelsAfterConnect, fakeApi.listChannelsCalls)
        assertTrue(fakeApi.liveStreamCalls.isEmpty())

        // A live DM SSE arriving during the deferral window must NOT be overwritten by a stale GET.
        fakeApi.sseEvents.emit(
            PublicEvent(
                id = 0L,
                timestamp = "2026-12-24T12:01:00Z",
                type = PublicEvent.TYPE_DIRECT_MESSAGE_CREATED,
                message = MessageDto(
                    id = "dm_live_newer",
                    seq = 20L,
                    scope = "direct",
                    senderIdentity = "maya",
                    senderDisplayName = "Maya",
                    recipientIdentity = "alice",
                    body = "fresh sse message",
                    createdAt = "2026-12-24T12:01:00Z",
                ),
            ),
        )
        advanceTimeBy(ChannelSessionViewModel.POST_JOIN_REFRESH_DELAY_MS - 1L)
        runCurrent()
        assertTrue(fakeApi.getChannelCursorsCalls.isEmpty())
        assertEquals(0, fakeApi.directConversationsCalls)
        assertEquals(listChannelsAfterConnect, fakeApi.listChannelsCalls)
        assertTrue(fakeApi.liveStreamCalls.isEmpty())

        // Once the deferral window elapses, all non-critical refreshes execute.
        advanceTimeBy(1L)
        runCurrent()
        assertEquals(listOf("alpha"), fakeApi.getChannelCursorsCalls)
        assertEquals(1, fakeApi.directConversationsCalls)
        assertEquals(listChannelsAfterConnect + 1, fakeApi.listChannelsCalls)
        assertEquals(listOf("alpha"), fakeApi.liveStreamCalls)

        // Fresh SSE DM row survived the stale deferred GET.
        val mayaConv = vm.uiState.value.directConversations.firstOrNull { it.peerIdentity == "maya" }
        assertNotNull(mayaConv)
        assertEquals("dm_live_newer", mayaConv!!.lastMessageId)
        assertEquals("fresh sse message", mayaConv.lastMessagePreview)

        // Read cursor PUT executes after debounce window.
        advanceTimeBy(ReadReceiptPolicy.READ_CURSOR_DEBOUNCE_MS)
        runCurrent()
        assertEquals(listOf("alpha" to "msg-alpha-1"), fakeApi.putChannelCursorCalls)
    }

    @Test
    fun `superseded join leave and disconnect cancel deferred post-join refreshes and prior progress ticks`() = runTest {
        val alpha = Channel(id = "alpha", parentId = "root", name = "Alpha", roomName = "r-alpha", createdAt = "2026-12-24T12:00:00Z")
        val beta = Channel(id = "beta", parentId = "root", name = "Beta", roomName = "r-beta", createdAt = "2026-12-24T12:00:00Z")
        val fakeApi = PostJoinTrackingApiClient(listOf(alpha, beta))
        val fakeVoice = FakeVoiceTransport()
        val connectGateBeta = CompletableDeferred<Unit>()
        var blockBetaConnect = false
        val wrappedVoice = object : VoiceTransport by fakeVoice {
            override suspend fun connect(joinToken: JoinTokenResponse) {
                if (blockBetaConnect && joinToken.channelId == "beta") {
                    connectGateBeta.await()
                } else {
                    fakeVoice.connect(joinToken)
                }
            }
        }
        val vm = ChannelSessionViewModel(
            voiceTransport = wrappedVoice,
            apiClientFactory = { fakeApi },
            ioDispatcher = testDispatcher,
        )
        val bookmark = ServerBookmark("srv-1", "Perf", "https://example.invalid", "alice", "Alice")
        vm.connectToServer(bookmark)
        advanceUntilIdle()

        // 1. Superseded joinChannel(beta) cancels alpha's deferred refresh AND prior ticks when superseded back.
        // Disable history messages so immediate loadChannelHistory("alpha") does not schedule a separate
        // source-room read-cursor PUT while beta is still connecting (alpha remains active until beta commits).
        fakeApi.returnHistoryMessages = false
        vm.joinChannel(alpha)
        runCurrent()
        val listChannelsBeforeSupersede = fakeApi.listChannelsCalls
        blockBetaConnect = true
        vm.joinChannel(beta)
        runCurrent()
        // While beta is still connecting, advance past alpha's deferred refresh window -> 0 stale alpha calls.
        advanceTimeBy(ChannelSessionViewModel.POST_JOIN_REFRESH_DELAY_MS + ReadReceiptPolicy.READ_CURSOR_DEBOUNCE_MS)
        runCurrent()
        assertTrue(fakeApi.getChannelCursorsCalls.isEmpty())
        assertTrue(fakeApi.putChannelCursorCalls.isEmpty())
        assertEquals(0, fakeApi.directConversationsCalls)
        assertEquals(listChannelsBeforeSupersede, fakeApi.listChannelsCalls)
        assertTrue(fakeApi.liveStreamCalls.isEmpty())
        // Latest-wins: advance beta through remaining CONNECT_MILESTONES to reach 0.93f,
        // then supersede with alpha to cancel beta's ticks and switch target cleanly.
        advanceTimeBy(ChannelSwitchProgress.CONNECT_MILESTONES.size * ChannelSwitchProgress.CONNECT_TICK_MS)
        runCurrent()
        assertEquals("beta", vm.channelSwitchState.value.targetChannelId)
        assertEquals(ChannelSwitchProgress.CONNECT_MILESTONES.last(), vm.channelSwitchState.value.progress, 0f)
        val gateAlpha2 = CompletableDeferred<Unit>()
        fakeApi.tokenGates["alpha"] = gateAlpha2
        vm.joinChannel(alpha)
        runCurrent()
        assertEquals("alpha", vm.channelSwitchState.value.targetChannelId)
        assertEquals(ChannelSwitchPhase.REQUESTING_TOKEN, vm.channelSwitchState.value.phase)
        assertEquals(ChannelSwitchPhase.REQUESTING_TOKEN.defaultProgress, vm.channelSwitchState.value.progress, 0f)
        // Even if beta's connect finishes later, alpha remains active target (latest-wins).
        connectGateBeta.complete(Unit)
        advanceTimeBy(500L)
        runCurrent()
        assertEquals("alpha", vm.channelSwitchState.value.targetChannelId)
        assertEquals(ChannelSwitchPhase.REQUESTING_TOKEN.defaultProgress, vm.channelSwitchState.value.progress, 0f)
        gateAlpha2.complete(Unit)
        advanceUntilIdle()

        // 2. leaveChannel cancels deferred post-join refresh with 0 stale cursor/DM/live calls.
        fakeApi.returnHistoryMessages = true
        fakeApi.getChannelCursorsCalls.clear()
        fakeApi.putChannelCursorCalls.clear()
        fakeApi.directConversationsCalls = 0
        fakeApi.liveStreamCalls.clear()
        vm.joinChannel(alpha)
        runCurrent()
        vm.leaveChannel()
        runCurrent()
        val listChannelsAfterLeave = fakeApi.listChannelsCalls
        advanceTimeBy(ChannelSessionViewModel.POST_JOIN_REFRESH_DELAY_MS + ReadReceiptPolicy.READ_CURSOR_DEBOUNCE_MS)
        runCurrent()
        assertTrue(fakeApi.getChannelCursorsCalls.isEmpty())
        assertTrue(fakeApi.putChannelCursorCalls.isEmpty())
        assertEquals(0, fakeApi.directConversationsCalls)
        assertEquals(listChannelsAfterLeave, fakeApi.listChannelsCalls)
        assertTrue(fakeApi.liveStreamCalls.isEmpty())

        // 3. disconnectFromServer cancels deferred post-join refresh with 0 stale calls.
        vm.joinChannel(alpha)
        runCurrent()
        val listChannelsBeforeDisconnect = fakeApi.listChannelsCalls
        vm.disconnectFromServer()
        advanceTimeBy(ChannelSessionViewModel.POST_JOIN_REFRESH_DELAY_MS + ReadReceiptPolicy.READ_CURSOR_DEBOUNCE_MS)
        runCurrent()
        assertTrue(fakeApi.getChannelCursorsCalls.isEmpty())
        assertTrue(fakeApi.putChannelCursorCalls.isEmpty())
        assertEquals(0, fakeApi.directConversationsCalls)
        assertEquals(listChannelsBeforeDisconnect, fakeApi.listChannelsCalls)
        assertTrue(fakeApi.liveStreamCalls.isEmpty())
    }
}
