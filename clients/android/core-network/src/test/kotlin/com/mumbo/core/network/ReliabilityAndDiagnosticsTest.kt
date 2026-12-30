package com.mumbo.core.network

import kotlinx.serialization.json.Json
import kotlinx.serialization.json.boolean
import kotlinx.serialization.json.int
import kotlinx.serialization.json.jsonObject
import kotlinx.serialization.json.jsonPrimitive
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
import java.nio.file.attribute.PosixFilePermission

class ReliabilityAndDiagnosticsTest {

    private lateinit var tempDir: File
    private lateinit var crashDir: File
    private lateinit var authDir: File

    @Before
    fun setUp() {
        tempDir = Files.createTempDirectory("mumbo-reliability-test-").toFile()
        crashDir = File(tempDir, "crash")
        authDir = File(tempDir, "auth").apply { mkdirs() }
    }

    @After
    fun tearDown() {
        tempDir.deleteRecursively()
    }

    @Test
    fun `DiagnosticsRedactor scrubs secrets cookies dm bodies peer ids and urls while preserving safe keys`() {
        val sampleJwt = "eyJhbGciOiJIUzI1NiJ9.eyJzdWIiOiJ1c3JfMSJ9.signature123"
        val raw = buildString {
            append("Authorization: Bearer super_secret_bearer ")
            append("Basic dXNlcjpwYXNz ")
            append("LIVEKIT_API_SECRET=lk_secret_99 ")
            append("MUMBO_MCP_AUTH_TOKEN=mcp_tok_88 ")
            append("MUMBO_ADMIN_BOOTSTRAP_TOKEN=boot_tok_77 ")
            append("password=my_pass secret=my_sec token=tok_11 access_token=acc_22 refresh_token=ref_33 ")
            append("api_key=ak_44 stream_key=sk_55 ")
            append("peer_id=usr_peer_999 dm_body=\"hello private\" message_body=\"hi dm\" ")
            append("\"body\": \"secret chat body\", \"content\": \"secret content\", ")
            append("\"cookie\": \"sid=abc; csrf=xyz\", ")
            append("https://user:pass@voice.example.test/api?token=query_secret#frag ")
            append("jwt=$sampleJwt ")
            append("channel_id=ch_lobby token_count=42 identity=alice")
        }

        val redacted = DiagnosticsRedactor.redact(raw)
        val doubleRedacted = DiagnosticsRedactor.doubleRedact(raw)

        // Idempotent across passes.
        assertEquals(redacted, doubleRedacted)
        assertEquals(doubleRedacted, DiagnosticsRedactor.redact(doubleRedacted))

        val forbidden = listOf(
            "super_secret_bearer",
            "dXNlcjpwYXNz",
            "lk_secret_99",
            "mcp_tok_88",
            "boot_tok_77",
            "my_pass",
            "my_sec",
            "tok_11",
            "acc_22",
            "ref_33",
            "ak_44",
            "sk_55",
            "usr_peer_999",
            "hello private",
            "hi dm",
            "secret chat body",
            "secret content",
            "sid=abc",
            "csrf=xyz",
            "user:pass@",
            "token=query_secret",
            "#frag",
            sampleJwt,
        )
        forbidden.forEach { secret ->
            assertFalse("Expected secret '$secret' to be redacted from: $redacted", redacted.contains(secret))
        }

        // Explicitly preserved non-secret diagnostics keys.
        assertTrue(redacted.contains("channel_id=ch_lobby"))
        assertTrue(redacted.contains("token_count=42"))
        assertTrue(redacted.contains("identity=alice"))
        assertTrue(redacted.contains("https://voice.example.test/api"))
        assertTrue(redacted.contains("Authorization: Bearer <redacted>"))

        // Unquoted Set-Cookie header must scrub trailing attributes as well.
        val cookieHeader = DiagnosticsRedactor.redact("Set-Cookie: sid=secret123; HttpOnly; Path=/")
        assertFalse(cookieHeader.contains("secret123"))
        assertFalse(cookieHeader.contains("HttpOnly"))
        assertTrue(cookieHeader.contains("Set-Cookie: <redacted>"))

        // JSON Authorization with raw value (no scheme) and Bearer scheme.
        val authRaw = DiagnosticsRedactor.redact("""{"authorization": "raw_secret_val"}""")
        assertFalse(authRaw.contains("raw_secret_val"))
        val authBearer = DiagnosticsRedactor.redact("""{"Authorization": "Bearer json_bearer_secret"}""")
        assertFalse(authBearer.contains("json_bearer_secret"))
        assertTrue(authBearer.contains("Bearer <redacted>"))
        assertEquals(authBearer, DiagnosticsRedactor.redact(authBearer))

        // Metadata map redaction.
        val meta = DiagnosticsRedactor.redactMetadata(
            mapOf(
                "peer_id" to "usr_secret_peer",
                "dm_body" to "private hello",
                "channel_id" to "ch_general",
                "token_count" to "3",
                "identity" to "alice",
                "note" to "url=https://u:p@example.invalid/x?token=z",
            ),
        )
        assertEquals("<redacted>", meta["peer_id"])
        assertEquals("<redacted>", meta["dm_body"])
        assertEquals("ch_general", meta["channel_id"])
        assertEquals("3", meta["token_count"])
        assertEquals("alice", meta["identity"])
        assertFalse(meta["note"].orEmpty().contains("token=z"))
        assertFalse(meta["note"].orEmpty().contains("u:p@"))
    }

    @Test
    fun `CrashBreadcrumbStore bounds payload redacts on write and read sets 0600 and rejects symlinks`() {
        val store = CrashBreadcrumbStore(crashDir = crashDir)
        val manyFrames = (1..40).map { idx ->
            "com.mumbo.Frame$idx.run(token=frame_secret_$idx&x=1:42)"
        }
        val hugeReason = "Boom password=reason_secret " + "A".repeat(2_000) + " https://u:p@example.invalid/err?jwt=abc"

        val saved = store.save(
            CrashBreadcrumb(
                schemaVersion = 1,
                timestamp = "2026-12-30T05:00:00.000Z",
                appVersion = "0.1.0",
                buildNumber = "1",
                platform = "android",
                osVersion = "Android 15 (API 35, arm64-v8a)",
                exceptionName = "java.lang.IllegalStateException",
                reason = hugeReason,
                callStackSymbols = manyFrames,
                truncated = false,
            ),
        )
        assertTrue(saved)
        val file = store.breadcrumbFile
        assertTrue(file.isFile)
        val bytes = file.readBytes()
        assertTrue("Expected <= 4096 bytes, got ${bytes.size}", bytes.size <= CrashBreadcrumbDefaults.MAX_PAYLOAD_BYTES)

        val diskText = bytes.toString(Charsets.UTF_8)
        assertFalse(diskText.contains("reason_secret"))
        assertFalse(diskText.contains("frame_secret_"))
        assertFalse(diskText.contains("jwt=abc"))
        assertFalse(diskText.contains("u:p@"))

        // Verify POSIX owner-only 0600 / 0700 permissions where supported.
        runCatching {
            val filePerms = Files.getPosixFilePermissions(file.toPath())
            assertEquals(
                setOf(PosixFilePermission.OWNER_READ, PosixFilePermission.OWNER_WRITE),
                filePerms,
            )
            val dirPerms = Files.getPosixFilePermissions(crashDir.toPath())
            assertEquals(
                setOf(
                    PosixFilePermission.OWNER_READ,
                    PosixFilePermission.OWNER_WRITE,
                    PosixFilePermission.OWNER_EXECUTE,
                ),
                dirPerms,
            )
        }

        val loaded = store.loadRedacted()
        assertNotNull(loaded)
        assertTrue(loaded!!.truncated)
        assertTrue(loaded.callStackSymbols.size <= CrashBreadcrumbDefaults.MAX_CALL_STACK_FRAMES)
        assertFalse(loaded.summaryLine().contains("reason_secret"))

        // Defense-in-depth re-redaction on read even if an unredacted file existed on disk.
        val rawDiskJson = """
            {
              "schema_version": 1,
              "timestamp": "2026-12-30T05:00:00.000Z",
              "app_version": "0.1.0",
              "build_number": "1",
              "platform": "android",
              "os_version": "Android 15",
              "exception_name": "RuntimeException",
              "reason": "peer_id=usr_99 dm_body=\"secret text\"",
              "call_stack_symbols": ["token=stack_tok"],
              "truncated": false
            }
        """.trimIndent()
        file.writeText(rawDiskJson, Charsets.UTF_8)
        val reRedacted = store.loadRedacted()
        assertNotNull(reRedacted)
        assertFalse(reRedacted!!.reason.contains("usr_99"))
        assertFalse(reRedacted.reason.contains("secret text"))
        assertFalse(reRedacted.callStackSymbols.first().contains("stack_tok"))

        // Clear removes breadcrumb without affecting sibling auth fixture.
        val authSentinel = File(authDir, "session_abc.enc").apply { writeText("encrypted-sentinel") }
        assertTrue(store.clear())
        assertNull(store.loadRedacted())
        assertTrue(authSentinel.exists())
        assertEquals("encrypted-sentinel", authSentinel.readText())

        // Symlink rejection (live symlink).
        val outsideTarget = File(tempDir, "outside.json").apply { writeText("{\"outside\":true}") }
        val symlinkCreated = runCatching {
            Files.createSymbolicLink(file.toPath(), outsideTarget.toPath())
            true
        }.getOrDefault(false)
        if (symlinkCreated) {
            assertFalse(
                store.save(
                    CrashBreadcrumb(
                        timestamp = "2026-12-30T05:00:00.000Z",
                        appVersion = "0.1.0",
                        buildNumber = "1",
                        osVersion = "Android 15",
                        exceptionName = "Test",
                        reason = "blocked",
                        callStackSymbols = emptyList(),
                    ),
                ),
            )
            assertNull(store.loadRedacted())
            assertFalse(store.clear())
            assertEquals("{\"outside\":true}", outsideTarget.readText())
        }
    }

    @Test
    fun `StartupCrashGuard triggers safe mode on 2 exits in 15s resets when stable and preserves auth dir`() {
        var now = 1_700_000_000_000L
        val authSentinel = File(authDir, "session_keystore.enc").apply { writeText("aes-gcm-ciphertext") }
        val guard = StartupCrashGuard(
            crashDir = crashDir,
            nowMs = { now },
            uncleanExitThreshold = 2,
            stabilityWindowMs = 15_000L,
        )

        // Launch 1 (clean start) -> crashes at +4s.
        val launch1 = guard.recordLaunch()
        assertFalse(launch1.shouldEnterSafeMode)
        assertEquals(0, launch1.uncleanExitCount)
        assertTrue(launch1.preservesKeychainCredentials)

        // Launch 2 at +4s -> sees 1 unclean exit (< 2), normal start -> crashes at +8s.
        now += 4_000L
        val launch2 = guard.recordLaunch()
        assertFalse(launch2.shouldEnterSafeMode)
        assertEquals(1, launch2.uncleanExitCount)

        // Launch 3 at +8s -> sees 2 consecutive unclean exits in 15s -> Safe Mode!
        now += 4_000L
        val launch3 = guard.recordLaunch()
        assertTrue(launch3.shouldEnterSafeMode)
        assertEquals(2, launch3.uncleanExitCount)
        assertTrue(launch3.preservesKeychainCredentials)

        // User chooses Safe Mode -> persists clean pending flag while keeping count visible for session.
        val safeEntered = guard.markSafeModeEntered()
        assertTrue(safeEntered.safeModeActive)
        assertFalse(safeEntered.shouldEnterSafeMode)
        assertEquals(2, safeEntered.uncleanExitCount)
        assertTrue(authSentinel.exists())
        assertEquals("aes-gcm-ciphertext", authSentinel.readText())

        // Next launch starts cleanly after Safe Mode cleared pending launch.
        now += 5_000L
        val launch4 = guard.recordLaunch()
        assertFalse(launch4.shouldEnterSafeMode)
        assertEquals(0, launch4.uncleanExitCount)

        // Launch survives >= 15s -> markLaunchStabilized resets counter.
        now += 15_000L
        val stabilized = guard.markLaunchStabilized()
        assertFalse(stabilized.shouldEnterSafeMode)
        assertEquals(0, stabilized.uncleanExitCount)

        // Even if killed afterward, Launch 5 starts cleanly.
        now += 2_000L
        val launch5 = guard.recordLaunch()
        assertFalse(launch5.shouldEnterSafeMode)
        assertEquals(0, launch5.uncleanExitCount)

        // Previous launch age >= 15s without markLaunchStabilized also resets cleanly.
        now += 20_000L
        val launch6 = guard.recordLaunch()
        assertFalse(launch6.shouldEnterSafeMode)
        assertEquals(0, launch6.uncleanExitCount)

        // Corrupt JSON state degrades cleanly without throwing.
        guard.stateFile.writeText("{not-valid-json", Charsets.UTF_8)
        val afterCorrupt = guard.recordLaunch()
        assertFalse(afterCorrupt.shouldEnterSafeMode)
        assertEquals(0, afterCorrupt.uncleanExitCount)

        // Clean termination resets cleanly.
        now += 1_000L
        val clean = guard.recordCleanTermination()
        assertFalse(clean.shouldEnterSafeMode)
        assertEquals(0, clean.uncleanExitCount)

        // Auth directory must remain untouched throughout.
        assertTrue(authSentinel.exists())
        assertEquals("aes-gcm-ciphertext", authSentinel.readText())
    }

    @Test
    fun `DiagnosticBundleExporter double redacts every field and enforces schema v1`() {
        val sampleJwt = "eyJhbGciOiJIUzI1NiJ9.eyJzdWIiOiJ1c3JfMiJ9.sig456"
        val jsonText = DiagnosticBundleExporter.exportBundleJson(
            appVersion = "0.1.0",
            buildNumber = "42",
            osVersion = "Android 15 (API 35, arm64-v8a)",
            safeModeActive = true,
            crashLoopCount = 2,
            updateChannel = "stable",
            lastUpdateCheckAtMs = 1_700_000_000_000L,
            updateStateSummary = "failed(https://u:p@example.invalid/manifest.json?token=url_secret)",
            crashBreadcrumb = CrashBreadcrumb(
                timestamp = "2026-12-30T05:00:00.000Z",
                appVersion = "0.1.0",
                buildNumber = "42",
                osVersion = "Android 15",
                exceptionName = "IllegalStateException",
                reason = "Bearer bearer_secret peer_id=usr_peer dm_body=\"top secret\"",
                callStackSymbols = listOf("frame cookie=sid_999"),
            ),
            entries = listOf(
                DiagnosticLogEntry(
                    timestamp = "2026-12-30T05:00:01.000Z",
                    level = "error",
                    category = "network",
                    message = "jwt=$sampleJwt LIVEKIT_API_SECRET=lk_99 channel_id=ch_1 token_count=2 identity=bob",
                ),
            ),
            exportedAtMs = 1_700_000_060_000L,
        )

        val forbidden = listOf(
            "url_secret",
            "u:p@",
            "bearer_secret",
            "usr_peer",
            "top secret",
            "sid_999",
            sampleJwt,
            "lk_99",
        )
        forbidden.forEach { secret ->
            assertFalse("Secret '$secret' leaked in bundle: $jsonText", jsonText.contains(secret))
        }

        val root = Json.parseToJsonElement(jsonText).jsonObject
        assertEquals(1, root["schema_version"]!!.jsonPrimitive.int)
        val meta = root["metadata"]!!.jsonObject
        assertEquals("android", meta["platform"]!!.jsonPrimitive.content)
        assertTrue(meta["safe_mode_active"]!!.jsonPrimitive.boolean)
        assertEquals(2, meta["crash_loop_count"]!!.jsonPrimitive.int)
        assertTrue(meta["has_crash_breadcrumb"]!!.jsonPrimitive.boolean)
        assertEquals(1, meta["entry_count"]!!.jsonPrimitive.int)
        assertTrue(jsonText.contains("channel_id=ch_1"))
        assertTrue(jsonText.contains("token_count=2"))
        assertTrue(jsonText.contains("identity=bob"))
    }
}
