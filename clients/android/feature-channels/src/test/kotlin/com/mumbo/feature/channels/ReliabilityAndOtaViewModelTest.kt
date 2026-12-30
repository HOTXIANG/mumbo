package com.mumbo.feature.channels

import androidx.lifecycle.ViewModelStore
import com.mumbo.core.network.AppUpdateDefaults
import com.mumbo.core.network.AppUpdateService
import com.mumbo.core.network.CrashBreadcrumb
import com.mumbo.core.network.JoinTokenResponse
import com.mumbo.core.network.UpdateArch
import com.mumbo.core.network.UpdateArtifact
import com.mumbo.core.network.UpdateArtifactFormat
import com.mumbo.core.network.UpdateChannel
import com.mumbo.core.network.UpdateInstallMode
import com.mumbo.core.network.UpdateManifest
import com.mumbo.core.network.UpdatePlatform
import com.mumbo.core.voice.FakeVoiceTransport
import com.mumbo.core.voice.VoiceConnectionState
import com.mumbo.feature.channels.ui.SafeModeRecoveryCopy
import com.mumbo.feature.channels.ui.UpdateInstallPhase
import com.mumbo.feature.channels.ui.UpdateSheetPolicy
import com.mumbo.feature.channels.ui.UpdateUiState
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.ExperimentalCoroutinesApi
import kotlinx.coroutines.test.StandardTestDispatcher
import kotlinx.coroutines.test.advanceTimeBy
import kotlinx.coroutines.test.resetMain
import kotlinx.coroutines.test.runCurrent
import kotlinx.coroutines.test.runTest
import kotlinx.coroutines.test.setMain
import kotlinx.serialization.json.Json
import okhttp3.Dispatcher
import okhttp3.Interceptor
import okhttp3.MediaType.Companion.toMediaType
import okhttp3.OkHttpClient
import okhttp3.Protocol
import okhttp3.Response
import okhttp3.ResponseBody.Companion.toResponseBody
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Before
import org.junit.Test
import java.util.concurrent.AbstractExecutorService
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicInteger

@OptIn(ExperimentalCoroutinesApi::class)
class ReliabilityAndOtaViewModelTest {

    private val testDispatcher = StandardTestDispatcher()
    private val json = Json {
        encodeDefaults = true
        explicitNulls = false
    }

    @Before
    fun setUp() {
        Dispatchers.setMain(testDispatcher)
    }

    @After
    fun tearDown() {
        Dispatchers.resetMain()
    }

    private fun manifestJson(
        version: String,
        minSupportedVersion: String? = null,
    ): String {
        val manifest = UpdateManifest(
            schemaVersion = 1,
            channel = UpdateChannel.STABLE,
            version = version,
            tag = "v$version",
            generatedAt = "2026-12-30T05:00:00Z",
            minSupportedVersion = minSupportedVersion,
            releaseNotesMarkdown = "Synthetic update $version",
            artifacts = listOf(
                UpdateArtifact(
                    platform = UpdatePlatform.ANDROID,
                    arch = UpdateArch.ARM64,
                    format = UpdateArtifactFormat.APK,
                    installMode = UpdateInstallMode.APK_PACKAGE_INSTALLER,
                    url = "https://example.invalid/releases/v$version/mumbo-android-arm64.apk",
                    filename = "mumbo-android-arm64.apk",
                    sha256 = "a".repeat(64),
                    sizeBytes = 1024L,
                ),
            ),
        )
        return json.encodeToString(UpdateManifest.serializer(), manifest)
    }

    private fun sameThreadDispatcher(): Dispatcher {
        val directExecutor = object : AbstractExecutorService() {
            @Volatile
            private var terminated = false
            override fun shutdown() {
                terminated = true
            }
            override fun shutdownNow(): MutableList<Runnable> {
                terminated = true
                return mutableListOf()
            }
            override fun isShutdown(): Boolean = terminated
            override fun isTerminated(): Boolean = terminated
            override fun awaitTermination(timeout: Long, unit: TimeUnit): Boolean = true
            override fun execute(command: Runnable) {
                command.run()
            }
        }
        return Dispatcher(directExecutor)
    }

    private fun fakeUpdateService(
        requestCounter: AtomicInteger,
        nowMs: () -> Long,
        bodyProvider: () -> String,
    ): AppUpdateService {
        val client = OkHttpClient.Builder()
            .dispatcher(sameThreadDispatcher())
            .addInterceptor(
                Interceptor { chain ->
                    requestCounter.incrementAndGet()
                    Response.Builder()
                        .request(chain.request())
                        .protocol(Protocol.HTTP_1_1)
                        .code(200)
                        .message("OK")
                        .body(bodyProvider().toResponseBody("application/json".toMediaType()))
                        .build()
                },
            )
            .build()
        return AppUpdateService(
            httpClient = client,
            ioDispatcher = testDispatcher,
            nowMs = nowMs,
        )
    }

    private suspend fun connectFakeVoice(fakeVoice: FakeVoiceTransport) {
        fakeVoice.connect(
            JoinTokenResponse(
                url = "wss://livekit.example.invalid",
                token = "synthetic-test-token",
                channelId = "ch_1",
                roomName = "lobby",
                identity = "alice",
                displayName = "Alice",
                expiresAt = "2027-01-01T00:00:00Z",
            ),
        )
    }

    @Test
    fun `checkForUpdatesIfStale and periodic scheduler honor 4h interval and toggle`() = runTest(testDispatcher) {
        var now = 1_700_000_000_000L
        val requests = AtomicInteger(0)
        val fakeVoice = FakeVoiceTransport()
        val service = fakeUpdateService(
            requestCounter = requests,
            nowMs = { now },
            bodyProvider = { manifestJson(version = "0.1.0") },
        )
        val vm = ChannelSessionViewModel(
            voiceTransport = fakeVoice,
            ioDispatcher = testDispatcher,
            appUpdateService = service,
            currentVersionName = "0.1.0",
            updateAutoCheckIntervalMs = AppUpdateDefaults.DEFAULT_AUTO_CHECK_INTERVAL_MS,
            updateClockMs = { now },
        )
        val store = ViewModelStore().apply { put("vm", vm) }

        // First stale check runs immediately because lastCheckedAtMs is null.
        vm.checkForUpdatesIfStale()
        runCurrent()
        assertEquals(1, requests.get())
        assertEquals(UpdateInstallPhase.UP_TO_DATE, vm.uiState.value.updateState.phase)

        // Too fresh (< 4h) -> skipped.
        now += 3_600_000L
        vm.checkForUpdatesIfStale()
        runCurrent()
        assertEquals(1, requests.get())

        // Disabled toggle -> skipped even when stale (>= 4h).
        now += 14_400_000L
        vm.setAutoCheckUpdatesEnabled(false)
        vm.checkForUpdatesIfStale()
        runCurrent()
        assertEquals(1, requests.get())

        // Re-enable and run periodic foreground scheduler.
        vm.setAutoCheckUpdatesEnabled(true)
        vm.startPeriodicUpdateChecks(initialDelayMs = 0L)
        runCurrent()
        assertEquals(2, requests.get())

        now += AppUpdateDefaults.DEFAULT_AUTO_CHECK_INTERVAL_MS
        advanceTimeBy(AppUpdateDefaults.DEFAULT_AUTO_CHECK_INTERVAL_MS)
        runCurrent()
        assertEquals(3, requests.get())

        // Clearing ViewModel stops periodic checks.
        store.clear()
        now += AppUpdateDefaults.DEFAULT_AUTO_CHECK_INTERVAL_MS
        advanceTimeBy(AppUpdateDefaults.DEFAULT_AUTO_CHECK_INTERVAL_MS)
        runCurrent()
        assertEquals(3, requests.get())
    }

    @Test
    fun `non-mandatory auto-check stays silent during active voice call and pops when idle`() = runTest(testDispatcher) {
        var now = 1_700_000_000_000L
        val requests = AtomicInteger(0)
        val fakeVoice = FakeVoiceTransport()
        connectFakeVoice(fakeVoice)
        val service = fakeUpdateService(
            requestCounter = requests,
            nowMs = { now },
            bodyProvider = { manifestJson(version = "0.2.0", minSupportedVersion = "0.1.0") },
        )
        val vm = ChannelSessionViewModel(
            voiceTransport = fakeVoice,
            ioDispatcher = testDispatcher,
            appUpdateService = service,
            currentVersionName = "0.1.0",
            updateClockMs = { now },
        )
        runCurrent()
        assertTrue(vm.uiState.value.connectionState is VoiceConnectionState.Connected)

        vm.checkForUpdates(manual = false)
        runCurrent()
        val afterCallCheck = vm.uiState.value.updateState
        assertEquals(UpdateInstallPhase.UPDATE_AVAILABLE, afterCallCheck.phase)
        assertFalse(afterCallCheck.isMandatory)
        assertFalse(afterCallCheck.isSheetVisible)
        assertTrue(afterCallCheck.deferredForActiveCall)
        assertNull(afterCallCheck.mandatoryNoticeVersion)

        // When idle, non-mandatory auto-check pops the sheet normally.
        fakeVoice.disconnect()
        runCurrent()
        vm.checkForUpdates(manual = false)
        runCurrent()
        assertTrue(vm.uiState.value.updateState.isSheetVisible)
    }

    @Test
    fun `mandatory update surfaces immediately during active voice call hides skip and keeps banner after dismiss`() = runTest(testDispatcher) {
        val now = 1_700_000_000_000L
        val requests = AtomicInteger(0)
        val fakeVoice = FakeVoiceTransport()
        connectFakeVoice(fakeVoice)
        val service = fakeUpdateService(
            requestCounter = requests,
            nowMs = { now },
            bodyProvider = { manifestJson(version = "0.3.0", minSupportedVersion = "0.2.0") },
        )
        val vm = ChannelSessionViewModel(
            voiceTransport = fakeVoice,
            ioDispatcher = testDispatcher,
            appUpdateService = service,
            currentVersionName = "0.1.0",
            updateClockMs = { now },
        )
        runCurrent()

        vm.checkForUpdates(manual = false)
        runCurrent()

        val state = vm.uiState.value
        assertTrue(state.connectionState is VoiceConnectionState.Connected)
        assertEquals(UpdateInstallPhase.UPDATE_AVAILABLE, state.updateState.phase)
        assertTrue(state.updateState.isMandatory)
        assertTrue(state.updateState.isSheetVisible)
        assertFalse(UpdateSheetPolicy.shouldShowSkipButton(state.updateState))
        assertEquals("0.3.0", state.updateState.mandatoryNoticeVersion)
        assertEquals("0.2.0", state.updateState.mandatoryMinSupportedVersion)

        // Dismissing keeps the persistent mandatory banner state active.
        vm.dismissUpdateSheet()
        runCurrent()
        assertFalse(vm.uiState.value.updateState.isSheetVisible)
        assertEquals("0.3.0", vm.uiState.value.updateState.mandatoryNoticeVersion)
    }

    @Test
    fun `SafeModeRecoveryCopy and redactedUpdateStateSummary redact secrets and format locale args`() {
        val en = SafeModeRecoveryCopy.crashLoopReason(uncleanExitCount = 2, stabilityWindowMs = 15_000L, isChinese = false)
        val zh = SafeModeRecoveryCopy.crashLoopReason(uncleanExitCount = 2, stabilityWindowMs = 15_000L, isChinese = true)
        assertEquals("Mumbo exited unexpectedly 2 times within 15 seconds of launch.", en)
        assertEquals("Mumbo 在启动后 15 秒内连续意外退出 2 次。", zh)

        val lines = SafeModeRecoveryCopy.redactedCrashSummaryLines(
            CrashBreadcrumb(
                timestamp = "2026-12-30T05:00:00.000Z",
                appVersion = "0.1.0",
                buildNumber = "1",
                osVersion = "Android 15",
                exceptionName = "IllegalStateException",
                reason = "token=secret_123 peer_id=usr_99",
                callStackSymbols = (1..8).map { "Frame$it dm_body=\"hidden_$it\"" },
            ),
        )
        assertEquals(5, lines.size) // summary + 4 preview frames
        assertTrue(lines.none { it.contains("secret_123") || it.contains("usr_99") || it.contains("hidden_") })

        val failed = UpdateUiState(
            phase = UpdateInstallPhase.FAILED,
            errorMessage = "GET https://u:p@example.invalid/update-manifest.json?token=abc",
        )
        val summary = failed.redactedUpdateStateSummary()
        assertNotNull(summary)
        assertFalse(summary.contains("token=abc"))
        assertFalse(summary.contains("u:p@"))
    }
}
