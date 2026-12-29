package com.mumbo.feature.channels

import com.mumbo.core.network.Channel
import com.mumbo.core.network.CreateChannelRequest
import com.mumbo.core.network.CreateTokenRequest
import com.mumbo.core.network.HealthResponse
import com.mumbo.core.network.JoinTokenResponse
import com.mumbo.core.network.MumboControlPlaneClient
import com.mumbo.core.network.PresenceParticipant
import com.mumbo.core.network.ServerBookmark
import com.mumbo.core.network.ServerInfo
import com.mumbo.core.voice.FakeVoiceTransport
import com.mumbo.core.voice.TalkingState
import com.mumbo.core.voice.VoiceParticipant
import com.mumbo.feature.channels.ui.IMessageChatPresentation
import com.mumbo.feature.channels.ui.NeoMumbleTokens
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.ExperimentalCoroutinesApi
import kotlinx.coroutines.launch
import kotlinx.coroutines.test.StandardTestDispatcher
import kotlinx.coroutines.test.UnconfinedTestDispatcher
import kotlinx.coroutines.test.advanceUntilIdle
import kotlinx.coroutines.test.resetMain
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
}
