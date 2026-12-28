package com.mumbo.feature.channels

import androidx.lifecycle.ViewModelStore
import com.mumbo.core.network.Channel
import com.mumbo.core.network.CreateChannelRequest
import com.mumbo.core.network.CreateTokenRequest
import com.mumbo.core.network.HealthResponse
import com.mumbo.core.network.JoinTokenResponse
import com.mumbo.core.network.MumboApiException
import com.mumbo.core.network.MumboControlPlaneClient
import com.mumbo.core.network.PresenceParticipant
import com.mumbo.core.network.PublicStatusResponse
import com.mumbo.core.network.ServerBookmark
import com.mumbo.core.network.ServerInfo
import com.mumbo.core.voice.FakeVoiceTransport
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.ExperimentalCoroutinesApi
import kotlinx.coroutines.NonCancellable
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

@OptIn(ExperimentalCoroutinesApi::class)
class ServerStatusProbeTest {

    private val testDispatcher = StandardTestDispatcher()

    @Before
    fun setUp() {
        Dispatchers.setMain(testDispatcher)
    }

    @After
    fun tearDown() {
        Dispatchers.resetMain()
    }

    private class FakeStatusApiClient(
        private val onStatus: suspend () -> PublicStatusResponse,
    ) : MumboControlPlaneClient {
        var tokenMintCalls = 0
        var listChannelsCalls = 0

        override suspend fun healthz(): HealthResponse = HealthResponse("ok")
        override suspend fun getPublicStatus(): PublicStatusResponse = onStatus()
        override suspend fun getServerInfo(): ServerInfo = ServerInfo(
            name = "Demo Server",
            version = "0.1.0",
            protocolVersion = "1",
            livekitUrl = "wss://live.example.invalid",
            rootChannelId = "root",
            channelCount = 1,
        )
        override suspend fun listChannels(): List<Channel> {
            listChannelsCalls += 1
            return listOf(
                Channel(
                    id = "root",
                    parentId = null,
                    name = "Root",
                    roomName = "mumbo-root",
                    createdAt = "2026-12-28T00:00:00Z",
                ),
            )
        }
        override suspend fun createChannel(request: CreateChannelRequest): Channel =
            throw UnsupportedOperationException()
        override suspend fun deleteChannel(id: String) = Unit
        override suspend fun createChannelToken(
            channelId: String,
            request: CreateTokenRequest,
        ): JoinTokenResponse {
            tokenMintCalls += 1
            throw UnsupportedOperationException()
        }
        override suspend fun listPresence(): List<PresenceParticipant> = emptyList()
    }

    private fun statusResponse(
        activeUsers: Int? = 4,
        maxUsers: Int? = 0,
        status: String = "ok",
    ): PublicStatusResponse = PublicStatusResponse(
        status = status,
        version = "0.1.0",
        channelCount = 3,
        activeUsers = activeUsers,
        maxUsers = maxUsers,
        allowAnonymous = true,
        serverLoopbackEnabled = true,
        serverTime = "2026-12-28T09:00:00Z",
    )

    @Test
    fun `formatUserCountLabel and isFull match Apple benchmark rules`() {
        val hidden = ServerStatusProbeSnapshot(rttMs = 12L, activeUsers = null, maxUsers = null)
        assertNull(hidden.formatUserCountLabel())
        assertNull(hidden.formatUserCountAccessibilityLabel())
        assertFalse(hidden.isFull)

        val hiddenWithCap = ServerStatusProbeSnapshot(rttMs = 12L, activeUsers = null, maxUsers = 64)
        assertNull(hiddenWithCap.formatUserCountLabel())
        assertFalse(hiddenWithCap.isFull)

        val zeroUnlimited = ServerStatusProbeSnapshot(rttMs = 18L, activeUsers = 0, maxUsers = 0)
        assertEquals("0", zeroUnlimited.formatUserCountLabel())
        assertEquals("0 online", zeroUnlimited.formatUserCountAccessibilityLabel())
        assertFalse(zeroUnlimited.isFull)

        val zeroNullCap = ServerStatusProbeSnapshot(rttMs = 18L, activeUsers = 0, maxUsers = null)
        assertEquals("0", zeroNullCap.formatUserCountLabel())
        assertFalse(zeroNullCap.isFull)

        val zeroWithCap = ServerStatusProbeSnapshot(rttMs = 18L, activeUsers = 0, maxUsers = 64)
        assertEquals("0/64", zeroWithCap.formatUserCountLabel())
        assertEquals("0 of 64 online", zeroWithCap.formatUserCountAccessibilityLabel())
        assertFalse(zeroWithCap.isFull)

        val unlimited = ServerStatusProbeSnapshot(rttMs = 10L, activeUsers = 3, maxUsers = 0)
        assertEquals("3", unlimited.formatUserCountLabel())
        assertEquals("3 online", unlimited.formatUserCountAccessibilityLabel())
        assertFalse(unlimited.isFull)

        val full = ServerStatusProbeSnapshot(rttMs = 22L, activeUsers = 4, maxUsers = 4)
        assertEquals("4/4", full.formatUserCountLabel())
        assertEquals("4 of 4 online", full.formatUserCountAccessibilityLabel())
        assertTrue(full.isFull)

        val overFull = ServerStatusProbeSnapshot(rttMs = 22L, activeUsers = 5, maxUsers = 4)
        assertEquals("5/4", overFull.formatUserCountLabel())
        assertTrue(overFull.isFull)

        val negativeClamped = ServerStatusProbeSnapshot(rttMs = 10L, activeUsers = -2, maxUsers = null)
        assertEquals("0", negativeClamped.formatUserCountLabel())
        assertFalse(negativeClamped.isFull)
    }

    @Test
    fun `normalizeServerStatusUrl canonicalizes valid URLs and rejects unsafe inputs`() {
        assertEquals("https://example.org/mumbo", normalizeServerStatusUrl("HTTPS://Example.ORG:443/mumbo/?a=1#frag"))
        assertEquals("http://10.0.2.2:8080", normalizeServerStatusUrl("  http://10.0.2.2:8080/  "))
        assertEquals("http://example.com", normalizeServerStatusUrl("http://example.com:80///"))
        assertEquals("http://[::1]:8080", normalizeServerStatusUrl("http://[::1]:8080/"))

        assertNull(normalizeServerStatusUrl(""))
        assertNull(normalizeServerStatusUrl("not-a-url"))
        assertNull(normalizeServerStatusUrl("ws://example.com:8080"))
        assertNull(normalizeServerStatusUrl("https://user:pass@example.com"))
        assertNull(normalizeServerStatusUrl("http://example.com:99999"))
        assertNull(normalizeServerStatusUrl("http://example.com:abc"))
        assertNull(normalizeServerStatusUrl("http://example.com\\evil"))
        assertNull(normalizeServerStatusUrl("http://exam ple.com"))
    }

    @Test
    fun `stale out-of-order probe completion cannot overwrite newer generation result`() = runTest {
        val bookmark = ServerBookmark("srv-1", "Demo", "https://demo.example.org", "alice", "Alice")
        val firstGate = CompletableDeferred<PublicStatusResponse>()
        val secondGate = CompletableDeferred<PublicStatusResponse>()
        var callIndex = 0
        var fakeNano = 1_000_000_000L
        val fakeVoice = FakeVoiceTransport()
        val vm = ChannelSessionViewModel(
            voiceTransport = fakeVoice,
            apiClientFactory = {
                FakeStatusApiClient {
                    val current = ++callIndex
                    if (current == 1) {
                        // Ignore cancellation to simulate an in-flight response racing after gen 2 finishes.
                        withContext(NonCancellable) { firstGate.await() }
                    } else {
                        fakeNano += 18_000_000L
                        secondGate.await()
                    }
                }
            },
            initialBookmarks = listOf(bookmark),
            ioDispatcher = testDispatcher,
            statusNanoClock = { fakeNano },
        )

        vm.refreshServerStatuses(force = true)
        runCurrent()
        assertEquals(1, callIndex)

        vm.refreshServerStatuses(force = true)
        runCurrent()
        assertEquals(2, callIndex)

        secondGate.complete(statusResponse(activeUsers = 7, maxUsers = 16))
        runCurrent()
        val afterSecond = vm.uiState.value.serverStatusForUrl(bookmark.baseUrl)
        assertNotNull(afterSecond)
        assertEquals(7, afterSecond?.activeUsers)
        assertEquals(16, afterSecond?.maxUsers)
        assertEquals(18L, afterSecond?.rttMs)
        assertFalse(afterSecond?.isProbing == true)

        firstGate.complete(statusResponse(activeUsers = 99, maxUsers = 100))
        advanceUntilIdle()
        val finalSnapshot = vm.uiState.value.serverStatusForUrl(bookmark.baseUrl)
        assertEquals(7, finalSnapshot?.activeUsers)
        assertEquals(16, finalSnapshot?.maxUsers)
    }

    @Test
    fun `deduplicates identical normalized URL across bookmarks recents and Quick Connect without auth or voice calls`() = runTest {
        val bookmark = ServerBookmark("srv-1", "Demo", "https://demo.example.org/", "alice", "Alice")
        val seenBookmarks = mutableListOf<ServerBookmark>()
        val clients = mutableListOf<FakeStatusApiClient>()
        var statusCalls = 0
        val fakeVoice = FakeVoiceTransport()
        val vm = ChannelSessionViewModel(
            voiceTransport = fakeVoice,
            apiClientFactory = { target ->
                seenBookmarks += target
                FakeStatusApiClient {
                    statusCalls += 1
                    statusResponse(activeUsers = 3, maxUsers = 10)
                }.also { clients += it }
            },
            initialBookmarks = listOf(bookmark),
            ioDispatcher = testDispatcher,
        )

        // Connect and disconnect once so recentBookmarks holds a differently formatted equivalent URL.
        vm.connectToServer(bookmark.copy(id = "recent-copy", baseUrl = "HTTPS://DEMO.EXAMPLE.ORG:443"))
        advanceUntilIdle()
        vm.disconnectFromServer()
        advanceUntilIdle()
        assertEquals(1, vm.uiState.value.recentBookmarks.size)

        seenBookmarks.clear()
        clients.clear()
        statusCalls = 0
        val voiceCallsBefore = fakeVoice.connectCallCount

        vm.refreshServerStatuses(extraUrls = listOf("https://demo.example.org/?foo=bar#baz"), force = true)
        advanceUntilIdle()

        assertEquals(1, statusCalls)
        assertEquals(1, seenBookmarks.size)
        assertEquals("", seenBookmarks.single().identity)
        assertEquals("", seenBookmarks.single().displayName)
        assertEquals(voiceCallsBefore, fakeVoice.connectCallCount)
        assertTrue(clients.all { it.tokenMintCalls == 0 && it.listChannelsCalls == 0 })
        assertEquals(3, vm.uiState.value.serverStatusForUrl(bookmark.baseUrl)?.activeUsers)
    }

    @Test
    fun `probeQuickConnectUrl debounces rapid edits cancels superseded URL and clears unreferenced stale snapshot`() = runTest {
        val probedUrls = mutableListOf<String>()
        val vm = ChannelSessionViewModel(
            voiceTransport = FakeVoiceTransport(),
            apiClientFactory = { target ->
                FakeStatusApiClient {
                    probedUrls += target.baseUrl
                    statusResponse(activeUsers = 2, maxUsers = 8)
                }
            },
            initialBookmarks = emptyList(),
            ioDispatcher = testDispatcher,
        )

        vm.probeQuickConnectUrl("https://a.example.org")
        advanceTimeBy(200L)
        runCurrent()
        assertTrue(probedUrls.isEmpty())

        vm.probeQuickConnectUrl("https://b.example.org")
        advanceTimeBy(350L)
        runCurrent()
        assertEquals(listOf("https://b.example.org"), probedUrls)
        assertEquals(2, vm.uiState.value.serverStatusForUrl("https://b.example.org")?.activeUsers)

        // Switching away removes unreferenced stale snapshot immediately.
        vm.probeQuickConnectUrl("https://c.example.org")
        assertNull(vm.uiState.value.serverStatusForUrl("https://b.example.org"))

        // Invalid / userinfo URL never triggers a network probe.
        vm.probeQuickConnectUrl("https://user:pass@bad.example.org")
        advanceTimeBy(1_000L)
        runCurrent()
        assertEquals(listOf("https://b.example.org"), probedUrls)
    }

    @Test
    fun `30s foreground auto-refresh ticks while disconnected and cancels on connect background and onCleared`() = runTest {
        val bookmark = ServerBookmark("srv-1", "Demo", "https://demo.example.org", "alice", "Alice")
        var statusCalls = 0
        val fakeVoice = FakeVoiceTransport()
        val vm = ChannelSessionViewModel(
            voiceTransport = fakeVoice,
            apiClientFactory = {
                FakeStatusApiClient {
                    statusCalls += 1
                    statusResponse(activeUsers = statusCalls, maxUsers = 0)
                }
            },
            initialBookmarks = listOf(bookmark),
            ioDispatcher = testDispatcher,
        )

        vm.setServerHubForeground(true)
        runCurrent()
        assertEquals(1, statusCalls)

        advanceTimeBy(ChannelSessionViewModel.SERVER_STATUS_REFRESH_INTERVAL_MS - 1L)
        runCurrent()
        assertEquals(1, statusCalls)

        advanceTimeBy(1L)
        runCurrent()
        assertEquals(2, statusCalls)

        vm.setServerHubForeground(false)
        advanceTimeBy(ChannelSessionViewModel.SERVER_STATUS_REFRESH_INTERVAL_MS * 2)
        runCurrent()
        assertEquals(2, statusCalls)

        vm.setServerHubForeground(true)
        runCurrent()
        assertEquals(3, statusCalls)

        vm.connectToServer(bookmark)
        advanceUntilIdle()
        assertEquals(1, vm.uiState.value.recentBookmarks.size)
        advanceTimeBy(ChannelSessionViewModel.SERVER_STATUS_REFRESH_INTERVAL_MS * 2)
        runCurrent()
        assertEquals(3, statusCalls)

        // Verify ViewModel.onCleared() cancels the periodic refresh loop immediately.
        var clearedVmCalls = 0
        val store = ViewModelStore()
        val clearedVm = ChannelSessionViewModel(
            voiceTransport = fakeVoice,
            apiClientFactory = {
                FakeStatusApiClient {
                    clearedVmCalls += 1
                    statusResponse(activeUsers = 1, maxUsers = 0)
                }
            },
            initialBookmarks = listOf(bookmark),
            ioDispatcher = testDispatcher,
        )
        store.put("status-probe-test", clearedVm)
        clearedVm.setServerHubForeground(true)
        runCurrent()
        assertEquals(1, clearedVmCalls)
        store.clear()
        advanceTimeBy(ChannelSessionViewModel.SERVER_STATUS_REFRESH_INTERVAL_MS * 2)
        runCurrent()
        assertEquals(1, clearedVmCalls)
    }

    @Test
    fun `HTTP 429 applies backoff without tight retry loops and preserves cached snapshot`() = runTest {
        val bookmark = ServerBookmark("srv-1", "Demo", "https://demo.example.org", "alice", "Alice")
        var wallClock = 1_000L
        var callCount = 0
        var shouldRateLimit = true
        var fakeNano = 1_000_000_000L
        val vm = ChannelSessionViewModel(
            voiceTransport = FakeVoiceTransport(),
            apiClientFactory = {
                FakeStatusApiClient {
                    callCount += 1
                    if (shouldRateLimit) {
                        throw MumboApiException.HttpError(429, "rate_limited", "Too many requests")
                    }
                    fakeNano += 15_000_000L
                    statusResponse(activeUsers = 2, maxUsers = 8)
                }
            },
            initialBookmarks = listOf(bookmark),
            ioDispatcher = testDispatcher,
            statusNanoClock = { fakeNano },
            statusWallClockMs = { wallClock },
        )

        vm.setServerHubForeground(true)
        runCurrent()
        assertEquals(1, callCount)
        val initialFailure = vm.uiState.value.serverStatusForUrl(bookmark.baseUrl)
        assertTrue(initialFailure?.failed == true)
        assertNull(initialFailure?.formatUserCountLabel())

        // Immediate manual refresh and 30s tick must stay backed off (zero tight retry loops).
        vm.refreshServerStatuses(force = true)
        advanceTimeBy(ChannelSessionViewModel.SERVER_STATUS_REFRESH_INTERVAL_MS)
        runCurrent()
        assertEquals(1, callCount)

        // After backoff expires, probe succeeds and populates RTT + count.
        wallClock += ChannelSessionViewModel.STATUS_RATE_LIMIT_BACKOFF_MS
        shouldRateLimit = false
        vm.refreshServerStatuses(force = true)
        runCurrent()
        assertEquals(2, callCount)
        val recovered = vm.uiState.value.serverStatusForUrl(bookmark.baseUrl)
        assertEquals(2, recovered?.activeUsers)
        assertEquals(8, recovered?.maxUsers)
        assertEquals(15L, recovered?.rttMs)
        assertFalse(recovered?.failed == true)

        // Subsequent 429 preserves cached snapshot instead of flapping to Offline.
        shouldRateLimit = true
        vm.refreshServerStatuses(force = true)
        runCurrent()
        assertEquals(3, callCount)
        val kept = vm.uiState.value.serverStatusForUrl(bookmark.baseUrl)
        assertEquals(2, kept?.activeUsers)
        assertEquals(15L, kept?.rttMs)
        assertFalse(kept?.failed == true)
        assertFalse(kept?.isProbing == true)

        vm.refreshServerStatuses(force = true)
        runCurrent()
        assertEquals(3, callCount)
        vm.setServerHubForeground(false)
    }

    @Test
    fun `removeBookmark cleans unreferenced status snapshot and keeps shared recent status`() = runTest {
        val unique = ServerBookmark("srv-u", "Unique", "https://unique.example.org", "alice", "Alice")
        val shared = ServerBookmark("srv-s", "Shared", "https://shared.example.org", "alice", "Alice")
        val vm = ChannelSessionViewModel(
            voiceTransport = FakeVoiceTransport(),
            apiClientFactory = { FakeStatusApiClient { statusResponse(activeUsers = 5, maxUsers = 0) } },
            initialBookmarks = listOf(unique, shared),
            ioDispatcher = testDispatcher,
        )

        vm.refreshServerStatuses(force = true)
        advanceUntilIdle()
        assertNotNull(vm.uiState.value.serverStatusForUrl(unique.baseUrl))
        assertNotNull(vm.uiState.value.serverStatusForUrl(shared.baseUrl))

        vm.connectToServer(shared)
        advanceUntilIdle()
        vm.disconnectFromServer()
        advanceUntilIdle()

        vm.removeBookmark(unique.id)
        vm.removeBookmark(shared.id)
        assertNull(vm.uiState.value.serverStatusForUrl(unique.baseUrl))
        assertNotNull(vm.uiState.value.serverStatusForUrl(shared.baseUrl))
    }
}
