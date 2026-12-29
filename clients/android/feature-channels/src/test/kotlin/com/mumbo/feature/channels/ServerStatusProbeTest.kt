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
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.ExperimentalCoroutinesApi
import kotlinx.coroutines.NonCancellable
import kotlinx.coroutines.delay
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
        private val onHealthz: suspend () -> HealthResponse = { HealthResponse("ok") },
        private val onStatus: suspend () -> PublicStatusResponse,
    ) : MumboControlPlaneClient {
        var tokenMintCalls = 0
        var listChannelsCalls = 0

        override suspend fun healthz(): HealthResponse = onHealthz()
        override suspend fun healthzProbe(): HealthResponse = onHealthz()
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

    @Test
    fun `1s healthz RTT loop runs serially wait-after-complete preserves user counts and deduplicates URLs`() = runTest {
        val bookmark = ServerBookmark("srv-1", "Demo", "https://demo.example.org/", "alice", "Alice")
        var statusCalls = 0
        var healthzCalls = 0
        var activeHealthz = 0
        var maxConcurrentHealthz = 0
        var healthzDelayMs = 0L
        var fakeNano = 1_000_000_000L
        var nextHealthRttMs = 14L
        val seenHealthBookmarks = mutableListOf<ServerBookmark>()

        val vm = ChannelSessionViewModel(
            voiceTransport = FakeVoiceTransport(),
            apiClientFactory = { target ->
                FakeStatusApiClient(
                    onStatus = {
                        statusCalls += 1
                        fakeNano += 22_000_000L
                        statusResponse(activeUsers = 6, maxUsers = 16)
                    },
                    onHealthz = {
                        seenHealthBookmarks += target
                        healthzCalls += 1
                        activeHealthz += 1
                        if (activeHealthz > maxConcurrentHealthz) {
                            maxConcurrentHealthz = activeHealthz
                        }
                        try {
                            if (healthzDelayMs > 0L) {
                                delay(healthzDelayMs)
                            }
                            fakeNano += nextHealthRttMs * 1_000_000L
                            HealthResponse("ok")
                        } finally {
                            activeHealthz -= 1
                        }
                    },
                )
            },
            initialBookmarks = listOf(bookmark),
            ioDispatcher = testDispatcher,
            statusNanoClock = { fakeNano },
        )

        // Add equivalent recent entry and Quick Connect URL to prove single /healthz per tick.
        vm.connectToServer(bookmark.copy(id = "recent-dup", baseUrl = "HTTPS://DEMO.EXAMPLE.ORG:443"))
        advanceUntilIdle()
        vm.disconnectFromServer()
        advanceUntilIdle()
        seenHealthBookmarks.clear()
        healthzCalls = 0
        statusCalls = 0

        vm.probeQuickConnectUrl("https://demo.example.org/?foo=bar#frag")
        advanceTimeBy(ChannelSessionViewModel.QUICK_CONNECT_DEBOUNCE_MS)
        runCurrent()
        seenHealthBookmarks.clear()
        healthzCalls = 0
        statusCalls = 0

        vm.setServerHubForeground(true)
        runCurrent()
        assertEquals(1, statusCalls)
        assertEquals(0, healthzCalls)
        assertEquals(6, vm.uiState.value.serverStatusForUrl(bookmark.baseUrl)?.activeUsers)
        assertEquals(16, vm.uiState.value.serverStatusForUrl(bookmark.baseUrl)?.maxUsers)
        assertEquals(22L, vm.uiState.value.serverStatusForUrl(bookmark.baseUrl)?.rttMs)

        // First 1s healthz tick fires at t=1000, updates RTT, and preserves cached user counts.
        nextHealthRttMs = 17L
        advanceTimeBy(ChannelSessionViewModel.SERVER_RTT_REFRESH_INTERVAL_MS - 1L)
        runCurrent()
        assertEquals(0, healthzCalls)
        advanceTimeBy(1L)
        runCurrent()
        assertEquals(1, healthzCalls)
        assertEquals(1, statusCalls)
        assertEquals("", seenHealthBookmarks.single().identity)
        val afterHealth = vm.uiState.value.serverStatusForUrl(bookmark.baseUrl)
        assertEquals(17L, afterHealth?.rttMs)
        assertEquals(6, afterHealth?.activeUsers)
        assertEquals(16, afterHealth?.maxUsers)
        assertFalse(afterHealth?.isProbing == true)

        // Slow probe (1500 ms) must not overlap next tick; next tick waits 1000 ms after completion.
        healthzDelayMs = 1_500L
        nextHealthRttMs = 31L
        advanceTimeBy(ChannelSessionViewModel.SERVER_RTT_REFRESH_INTERVAL_MS)
        runCurrent()
        assertEquals(2, healthzCalls)
        assertEquals(1, activeHealthz)
        advanceTimeBy(1_499L)
        runCurrent()
        assertEquals(2, healthzCalls)
        advanceTimeBy(1L)
        runCurrent()
        assertEquals(2, healthzCalls)
        assertEquals(0, activeHealthz)
        assertEquals(31L, vm.uiState.value.serverStatusForUrl(bookmark.baseUrl)?.rttMs)
        assertEquals(6, vm.uiState.value.serverStatusForUrl(bookmark.baseUrl)?.activeUsers)

        advanceTimeBy(ChannelSessionViewModel.SERVER_RTT_REFRESH_INTERVAL_MS - 1L)
        runCurrent()
        assertEquals(2, healthzCalls)
        advanceTimeBy(1L)
        runCurrent()
        assertEquals(3, healthzCalls)
        assertEquals(1, maxConcurrentHealthz)
        assertEquals(1, statusCalls)

        vm.setServerHubForeground(false)
        advanceTimeBy(10_000L)
        runCurrent()
        assertEquals(3, healthzCalls)
    }

    @Test
    fun `silent refresh ticks never flicker isProbing when prior RTT or failure exists`() = runTest {
        val bookmark = ServerBookmark("srv-1", "Demo", "https://demo.example.org", "alice", "Alice")
        val statusGate = CompletableDeferred<PublicStatusResponse>()
        var failStatus = false
        var useGate = false
        var statusCalls = 0
        var healthzCalls = 0
        val observedProbingStates = mutableListOf<Boolean>()
        var fakeNano = 1_000_000_000L

        val vm = ChannelSessionViewModel(
            voiceTransport = FakeVoiceTransport(),
            apiClientFactory = {
                FakeStatusApiClient(
                    onStatus = {
                        statusCalls += 1
                        if (useGate) {
                            statusGate.await()
                        }
                        if (failStatus) {
                            throw MumboApiException.NetworkError("offline")
                        }
                        fakeNano += 11_000_000L
                        statusResponse(activeUsers = 4, maxUsers = 10)
                    },
                    onHealthz = {
                        healthzCalls += 1
                        fakeNano += 9_000_000L
                        HealthResponse("ok")
                    },
                )
            },
            initialBookmarks = listOf(bookmark),
            ioDispatcher = testDispatcher,
            statusNanoClock = { fakeNano },
        )

        // Cold initial probe sets isProbing = true.
        useGate = true
        vm.setServerHubForeground(true)
        runCurrent()
        assertEquals(true, vm.uiState.value.serverStatusForUrl(bookmark.baseUrl)?.isProbing)
        statusGate.complete(statusResponse(activeUsers = 4, maxUsers = 10))
        runCurrent()
        assertEquals(false, vm.uiState.value.serverStatusForUrl(bookmark.baseUrl)?.isProbing)

        // Record every isProbing state emitted during silent 1s /healthz and 30s /status ticks.
        useGate = false
        observedProbingStates.clear()
        val probingObserver = launch {
            vm.uiState.collect { st ->
                st.serverStatusForUrl(bookmark.baseUrl)?.let { observedProbingStates += it.isProbing }
            }
        }
        runCurrent()
        observedProbingStates.clear()
        val original = vm.uiState.value.serverStatusForUrl(bookmark.baseUrl)
        assertNotNull(original?.rttMs)
        advanceTimeBy(ChannelSessionViewModel.SERVER_STATUS_REFRESH_INTERVAL_MS)
        runCurrent()
        assertTrue(healthzCalls >= 1)
        assertEquals(2, statusCalls)
        assertTrue(observedProbingStates.none { it })
        assertFalse(vm.uiState.value.serverStatusForUrl(bookmark.baseUrl)?.isProbing == true)
        probingObserver.cancel()

        // Also when offline (failed == true), silent status tick must not flip isProbing = true.
        failStatus = true
        vm.refreshServerStatuses(force = true)
        runCurrent()
        assertTrue(vm.uiState.value.serverStatusForUrl(bookmark.baseUrl)?.failed == true)
        vm.setServerHubForeground(false)

        val offlineGate = CompletableDeferred<PublicStatusResponse>()
        var offlineCalls = 0
        val offlineVm = ChannelSessionViewModel(
            voiceTransport = FakeVoiceTransport(),
            apiClientFactory = {
                FakeStatusApiClient(
                    onStatus = {
                        offlineCalls += 1
                        if (offlineCalls == 1) {
                            throw MumboApiException.NetworkError("down")
                        }
                        offlineGate.await()
                    },
                    onHealthz = {
                        throw MumboApiException.NetworkError("down")
                    },
                )
            },
            initialBookmarks = listOf(bookmark),
            ioDispatcher = testDispatcher,
        )
        offlineVm.setServerHubForeground(true)
        runCurrent()
        assertEquals(1, offlineCalls)
        assertTrue(offlineVm.uiState.value.serverStatusForUrl(bookmark.baseUrl)?.failed == true)

        val offlineObservedProbing = mutableListOf<Boolean>()
        val offlineObserver = launch {
            offlineVm.uiState.collect { st ->
                st.serverStatusForUrl(bookmark.baseUrl)?.let { offlineObservedProbing += it.isProbing }
            }
        }
        runCurrent()
        offlineObservedProbing.clear()

        advanceTimeBy(ChannelSessionViewModel.SERVER_STATUS_REFRESH_INTERVAL_MS)
        runCurrent()
        assertEquals(2, offlineCalls)
        assertTrue(offlineObservedProbing.none { it })
        assertFalse(offlineVm.uiState.value.serverStatusForUrl(bookmark.baseUrl)?.isProbing == true)
        assertTrue(offlineVm.uiState.value.serverStatusForUrl(bookmark.baseUrl)?.failed == true)
        offlineGate.complete(statusResponse(activeUsers = 1, maxUsers = 4))
        runCurrent()
        offlineObserver.cancel()
        offlineVm.setServerHubForeground(false)
    }

    @Test
    fun `offline to online healthz recovery enforces 5s cooldown and respects HTTP 429 backoff`() = runTest {
        val bookmark = ServerBookmark("srv-1", "Demo", "https://demo.example.org", "alice", "Alice")
        var wallClock = 1_000L
        var statusCalls = 0
        var healthzUp = false
        var statusThrows429 = false
        var fakeNano = 1_000_000_000L

        val vm = ChannelSessionViewModel(
            voiceTransport = FakeVoiceTransport(),
            apiClientFactory = {
                FakeStatusApiClient(
                    onStatus = {
                        statusCalls += 1
                        if (statusThrows429) {
                            throw MumboApiException.HttpError(429, "rate_limited", "Too many requests")
                        }
                        if (!healthzUp) {
                            throw MumboApiException.NetworkError("offline")
                        }
                        fakeNano += 12_000_000L
                        statusResponse(activeUsers = statusCalls, maxUsers = 20)
                    },
                    onHealthz = {
                        if (!healthzUp) {
                            throw MumboApiException.NetworkError("offline")
                        }
                        fakeNano += 8_000_000L
                        HealthResponse("ok")
                    },
                )
            },
            initialBookmarks = listOf(bookmark),
            ioDispatcher = testDispatcher,
            statusNanoClock = { fakeNano },
            statusWallClockMs = { wallClock },
        )

        // Start offline.
        vm.setServerHubForeground(true)
        runCurrent()
        assertEquals(1, statusCalls)
        assertTrue(vm.uiState.value.serverStatusForUrl(bookmark.baseUrl)?.failed == true)

        // Recovery #1 at wall=2000ms triggers immediate /api/v1/status refresh.
        healthzUp = true
        wallClock = 2_000L
        advanceTimeBy(ChannelSessionViewModel.SERVER_RTT_REFRESH_INTERVAL_MS)
        runCurrent()
        assertEquals(2, statusCalls)
        assertEquals(2, vm.uiState.value.serverStatusForUrl(bookmark.baseUrl)?.activeUsers)

        // Drop offline again at wall=3000ms, then recover at wall=4000ms (< 5s cooldown): deferred!
        healthzUp = false
        wallClock = 3_000L
        advanceTimeBy(ChannelSessionViewModel.SERVER_RTT_REFRESH_INTERVAL_MS)
        runCurrent()
        assertTrue(vm.uiState.value.serverStatusForUrl(bookmark.baseUrl)?.failed == true)

        healthzUp = true
        wallClock = 4_000L
        advanceTimeBy(ChannelSessionViewModel.SERVER_RTT_REFRESH_INTERVAL_MS)
        runCurrent()
        assertEquals(2, statusCalls)
        assertNull(vm.uiState.value.serverStatusForUrl(bookmark.baseUrl)?.activeUsers)

        // Once 5s cooldown elapses (wall=7000ms), next healthy tick fires the deferred recovery refresh.
        wallClock = 7_000L
        advanceTimeBy(ChannelSessionViewModel.SERVER_RTT_REFRESH_INTERVAL_MS)
        runCurrent()
        assertEquals(3, statusCalls)
        assertEquals(3, vm.uiState.value.serverStatusForUrl(bookmark.baseUrl)?.activeUsers)

        // HTTP 429 backoff suppresses recovery refresh until backoff window expires.
        statusThrows429 = true
        wallClock = 8_000L
        vm.refreshServerStatuses(force = true)
        runCurrent()
        assertEquals(4, statusCalls)

        healthzUp = false
        wallClock = 9_000L
        advanceTimeBy(ChannelSessionViewModel.SERVER_RTT_REFRESH_INTERVAL_MS)
        runCurrent()
        assertTrue(vm.uiState.value.serverStatusForUrl(bookmark.baseUrl)?.failed == true)

        healthzUp = true
        statusThrows429 = false
        wallClock = 15_000L // past 5s recovery cooldown, still inside 60s 429 backoff (until 68_000ms)
        advanceTimeBy(ChannelSessionViewModel.SERVER_RTT_REFRESH_INTERVAL_MS)
        runCurrent()
        assertEquals(4, statusCalls)

        wallClock = 68_000L
        advanceTimeBy(ChannelSessionViewModel.SERVER_RTT_REFRESH_INTERVAL_MS)
        runCurrent()
        assertEquals(5, statusCalls)
        assertEquals(5, vm.uiState.value.serverStatusForUrl(bookmark.baseUrl)?.activeUsers)
        vm.setServerHubForeground(false)
    }

    @Test
    fun `cancelling in-flight healthz probe via removeBookmark or Quick Connect edit keeps remaining URLs polling`() = runTest {
        val bookmarkA = ServerBookmark("srv-a", "A", "https://a.example.org", "alice", "Alice")
        val bookmarkB = ServerBookmark("srv-b", "B", "https://b.example.org", "alice", "Alice")
        val gateA = CompletableDeferred<HealthResponse>()
        val gateQcOld = CompletableDeferred<HealthResponse>()
        val healthzCalls = mutableMapOf<String, Int>()
        val cancelledUrls = mutableListOf<String>()
        var fakeNano = 1_000_000_000L

        val vm = ChannelSessionViewModel(
            voiceTransport = FakeVoiceTransport(),
            apiClientFactory = { target ->
                FakeStatusApiClient(
                    onStatus = {
                        fakeNano += 10_000_000L
                        statusResponse(activeUsers = 2, maxUsers = 10)
                    },
                    onHealthz = {
                        val url = target.baseUrl
                        healthzCalls[url] = (healthzCalls[url] ?: 0) + 1
                        when (url) {
                            "https://a.example.org" -> try {
                                gateA.await()
                            } catch (cancel: CancellationException) {
                                cancelledUrls += url
                                throw cancel
                            }
                            "https://qc-old.example.org" -> try {
                                gateQcOld.await()
                            } catch (cancel: CancellationException) {
                                cancelledUrls += url
                                throw cancel
                            }
                            else -> {
                                fakeNano += 12_000_000L
                                HealthResponse("ok")
                            }
                        }
                    },
                )
            },
            initialBookmarks = listOf(bookmarkA, bookmarkB),
            ioDispatcher = testDispatcher,
            statusNanoClock = { fakeNano },
        )

        vm.setServerHubForeground(true)
        runCurrent()
        assertEquals(0, healthzCalls["https://a.example.org"] ?: 0)
        assertEquals(0, healthzCalls["https://b.example.org"] ?: 0)

        // First 1s /healthz tick: A hangs in-flight while B succeeds.
        advanceTimeBy(ChannelSessionViewModel.SERVER_RTT_REFRESH_INTERVAL_MS)
        runCurrent()
        assertEquals(1, healthzCalls["https://a.example.org"])
        assertEquals(1, healthzCalls["https://b.example.org"])

        // Removing bookmark A cancels only A's child probe; the 1s loop stays alive for B.
        vm.removeBookmark(bookmarkA.id)
        runCurrent()
        assertTrue("https://a.example.org" in cancelledUrls)
        assertNull(vm.uiState.value.serverStatusForUrl(bookmarkA.baseUrl))

        advanceTimeBy(ChannelSessionViewModel.SERVER_RTT_REFRESH_INTERVAL_MS)
        runCurrent()
        assertEquals(2, healthzCalls["https://b.example.org"])
        assertEquals(1, healthzCalls["https://a.example.org"])

        // Quick Connect URL edit mid-flight cancels qc-old while B and qc-new continue polling.
        vm.probeQuickConnectUrl("https://qc-old.example.org")
        advanceTimeBy(ChannelSessionViewModel.QUICK_CONNECT_DEBOUNCE_MS)
        runCurrent()

        advanceTimeBy(ChannelSessionViewModel.SERVER_RTT_REFRESH_INTERVAL_MS)
        runCurrent()
        val bCallsBeforeQcEdit = healthzCalls["https://b.example.org"] ?: 0
        assertEquals(1, healthzCalls["https://qc-old.example.org"])

        vm.probeQuickConnectUrl("https://qc-new.example.org")
        runCurrent()
        assertTrue("https://qc-old.example.org" in cancelledUrls)
        assertNull(vm.uiState.value.serverStatusForUrl("https://qc-old.example.org"))

        advanceTimeBy(ChannelSessionViewModel.SERVER_RTT_REFRESH_INTERVAL_MS)
        runCurrent()
        assertTrue((healthzCalls["https://b.example.org"] ?: 0) > bCallsBeforeQcEdit)
        assertTrue((healthzCalls["https://qc-new.example.org"] ?: 0) >= 1)
        assertEquals(1, healthzCalls["https://qc-old.example.org"])

        vm.setServerHubForeground(false)
    }
}
