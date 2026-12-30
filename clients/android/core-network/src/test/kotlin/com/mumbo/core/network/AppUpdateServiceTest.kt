package com.mumbo.core.network

import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.launch
import kotlinx.coroutines.test.runTest
import kotlinx.serialization.json.Json
import kotlinx.serialization.json.jsonArray
import kotlinx.serialization.json.jsonObject
import kotlinx.serialization.json.jsonPrimitive
import okhttp3.Interceptor
import okhttp3.OkHttpClient
import okhttp3.Protocol
import okhttp3.Request
import okhttp3.Response
import okhttp3.mockwebserver.MockResponse
import okhttp3.mockwebserver.MockWebServer
import okio.Buffer
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Assert.fail
import org.junit.Before
import org.junit.Test
import java.io.File
import java.nio.file.Files
import java.security.MessageDigest

class AppUpdateServiceTest {
    private lateinit var server: MockWebServer
    private lateinit var tempDir: File

    @Before
    fun setUp() {
        server = MockWebServer()
        server.start()
        tempDir = Files.createTempDirectory("mumbo-update-test-").toFile()
    }

    @After
    fun tearDown() {
        server.shutdown()
        tempDir.deleteRecursively()
    }

    private fun loadUpdateFixture(name: String): String {
        var dir: File? = File(System.getProperty("user.dir") ?: ".").canonicalFile
        while (dir != null) {
            val candidate = File(dir, "protocol/fixtures/update-manifest/$name")
            if (candidate.isFile) {
                return candidate.readText(Charsets.UTF_8)
            }
            dir = dir.parentFile
        }
        error("Could not locate protocol/fixtures/update-manifest/$name from ${System.getProperty("user.dir")}")
    }

    /**
     * Routes `https://example.invalid/...` and `https://mirror.example.invalid/...` requests to
     * [server] over loopback so `AppUpdateService` keeps strict HTTPS-only validation enabled
     * end-to-end with zero test backdoors in production code.
     */
    private fun clientRoutingToMockServer(): OkHttpClient {
        val rewriteInterceptor = Interceptor { chain ->
            val original: Request = chain.request()
            if (original.url.host == "example.invalid" ||
                original.url.host == "mirror.example.invalid"
            ) {
                val targetUrl = original.url.newBuilder()
                    .scheme("http")
                    .host(server.hostName)
                    .port(server.port)
                    .build()
                val rewritten = original.newBuilder().url(targetUrl).build()
                val response = chain.proceed(rewritten)
                // Restore original HTTPS request URL on Response so caller error/redirect
                // resolution sees the logical HTTPS URL.
                response.newBuilder().request(original).build()
            } else {
                chain.proceed(original)
            }
        }
        return OkHttpClient.Builder()
            .addInterceptor(rewriteInterceptor)
            .build()
    }

    private fun sha256Hex(bytes: ByteArray): String =
        AppUpdateManifestValidator.bytesToLowerHex(
            MessageDigest.getInstance("SHA-256").digest(bytes),
        )

    private fun validApkArtifact(
        payload: ByteArray,
        filename: String = "mumbo-android-arm64.apk",
        sha256: String = sha256Hex(payload),
        sizeBytes: Long = payload.size.toLong(),
        url: String = "https://example.invalid/mumbo/releases/download/v0.2.0/$filename",
        mirrorUrls: List<String> = emptyList(),
        arch: UpdateArch = UpdateArch.ARM64,
    ): UpdateArtifact = UpdateArtifact(
        platform = UpdatePlatform.ANDROID,
        arch = arch,
        format = UpdateArtifactFormat.APK,
        installMode = UpdateInstallMode.APK_PACKAGE_INSTALLER,
        url = url,
        mirrorUrls = mirrorUrls,
        filename = filename,
        sha256 = sha256,
        sizeBytes = sizeBytes,
        minOsVersion = "24",
    )

    @Test
    fun `parses canonical manifest sample covering all 6 platforms and selects android arm64 apk`() {
        val raw = loadUpdateFixture("manifest.sample.json")
        val manifest = AppUpdateManifestValidator.parseAndValidate(raw)

        assertEquals(1, manifest.schemaVersion)
        assertEquals(UpdateChannel.STABLE, manifest.channel)
        assertEquals("0.2.0", manifest.version)
        assertEquals("v0.2.0", manifest.tag)
        assertEquals("0.1.0", manifest.minSupportedVersion)
        assertEquals(6, manifest.artifacts.size)

        val service = AppUpdateService(clientRoutingToMockServer())
        val selected = service.selectAndroidArtifact(manifest, preferredAbi = "arm64-v8a")
        assertNotNull(selected)
        assertEquals(UpdatePlatform.ANDROID, selected?.platform)
        assertEquals(UpdateArch.ARM64, selected?.arch)
        assertEquals("mumbo-android-arm64.apk", selected?.filename)
        assertEquals(41_943_040L, selected?.sizeBytes)
    }

    @Test
    fun `rejects all 33 invalid vectors from protocol fixtures`() {
        val raw = loadUpdateFixture("invalid-cases.json")
        val root = Json.parseToJsonElement(raw).jsonObject
        val cases = root["cases"]!!.jsonArray
        assertEquals("Expected all 33 negative fixture vectors", 33, cases.size)

        for (entry in cases) {
            val obj = entry.jsonObject
            val name = obj["name"]!!.jsonPrimitive.content
            val manifestJson = obj["manifest"]!!.toString()
            try {
                AppUpdateManifestValidator.parseAndValidate(manifestJson)
                fail("Expected invalid vector '$name' to be rejected")
            } catch (_: AppUpdateException.InvalidManifest) {
                // Expected.
            }
        }
    }

    @Test
    fun `strict semver 2_0_0 parsing and precedence ordering`() {
        assertNull(SemanticVersion.parseOrNull("v0.2.0"))
        assertNull(SemanticVersion.parseOrNull("V1.0.0"))
        assertNull(SemanticVersion.parseOrNull("01.0.0"))
        assertNull(SemanticVersion.parseOrNull("1.02.0"))
        assertNull(SemanticVersion.parseOrNull("1.0.0-01"))
        assertNull(SemanticVersion.parseOrNull("1.0"))
        assertNull(SemanticVersion.parseOrNull("1.0.0+"))
        assertNull(SemanticVersion.parseOrNull("1.0.0-"))

        val ordered = listOf(
            "1.0.0-alpha",
            "1.0.0-alpha.1",
            "1.0.0-alpha.beta",
            "1.0.0-beta",
            "1.0.0-beta.2",
            "1.0.0-beta.11",
            "1.0.0-rc.1",
            "1.0.0",
            "1.0.1",
            "1.1.0",
            "2.0.0",
        ).map { SemanticVersion.parseOrNull(it)!! }

        for (i in 0 until ordered.lastIndex) {
            assertTrue(
                "Expected ${ordered[i]} < ${ordered[i + 1]}",
                ordered[i] < ordered[i + 1],
            )
        }

        // Build metadata ignored in equality and ordering (SemVer §10).
        val a = SemanticVersion.parseOrNull("1.2.3+build.1")!!
        val b = SemanticVersion.parseOrNull("1.2.3+build.2")!!
        assertEquals(a, b)
        assertEquals(0, a.compareTo(b))
    }

    @Test
    fun `validates safe apk filenames and custom manifest urls`() {
        assertTrue(AppUpdateManifestValidator.isSafeApkFilename("mumbo-android-arm64.apk"))
        assertTrue(AppUpdateManifestValidator.isSafeApkFilename("Mumbo_0.2.0.apk"))
        assertFalse(AppUpdateManifestValidator.isSafeApkFilename("../evil.apk"))
        assertFalse(AppUpdateManifestValidator.isSafeApkFilename("evil..apk"))
        assertFalse(AppUpdateManifestValidator.isSafeApkFilename("dir/evil.apk"))
        assertFalse(AppUpdateManifestValidator.isSafeApkFilename("dir\\evil.apk"))
        assertFalse(AppUpdateManifestValidator.isSafeApkFilename(".hidden.apk"))
        assertFalse(AppUpdateManifestValidator.isSafeApkFilename("mumbo.dmg"))
        assertFalse(AppUpdateManifestValidator.isSafeApkFilename("a".repeat(126) + ".apk"))

        assertEquals(
            AppUpdateDefaults.STABLE_MANIFEST_URL,
            AppUpdateManifestValidator.resolveManifestUrl(UpdateChannel.STABLE, null),
        )
        assertEquals(
            AppUpdateDefaults.PREVIEW_MANIFEST_URL,
            AppUpdateManifestValidator.resolveManifestUrl(UpdateChannel.PREVIEW, "   "),
        )
        assertEquals(
            "https://mirror.example.invalid/mumbo/custom.json",
            AppUpdateManifestValidator.resolveManifestUrl(
                UpdateChannel.STABLE,
                "https://mirror.example.invalid/mumbo/custom.json",
            ),
        )
        assertEquals(
            "https://mirror.example.invalid/mumbo/update-manifest.json",
            AppUpdateManifestValidator.resolveManifestUrl(
                UpdateChannel.STABLE,
                "https://mirror.example.invalid/mumbo",
            ),
        )

        listOf(
            "http://example.invalid/update-manifest.json",
            "https://user:pass@example.invalid/update-manifest.json",
            "https://example.invalid/update manifest.json",
            "ftp://example.invalid/update-manifest.json",
        ).forEach { badUrl ->
            try {
                AppUpdateManifestValidator.resolveManifestUrl(UpdateChannel.STABLE, badUrl)
                fail("Expected InvalidUrl for $badUrl")
            } catch (_: AppUpdateException.InvalidUrl) {
                // Expected.
            }
        }

        assertEquals(
            "https://example.invalid/mumbo/update-manifest.json",
            AppUpdateManifestValidator.redactUrlForError(
                "https://user:secret@example.invalid/mumbo/update-manifest.json?token=abc#frag",
            ),
        )
    }

    @Test
    fun `fetchManifest handles valid fetch, https redirect, and blocks http downgrade`() = runTest {
        val sample = loadUpdateFixture("manifest.sample.json")
        val service = AppUpdateService(clientRoutingToMockServer())

        // 1. Valid fetch via HTTPS redirect to HTTPS.
        server.enqueue(
            MockResponse()
                .setResponseCode(302)
                .addHeader("Location", "https://example.invalid/releases/v0.2.0/update-manifest.json"),
        )
        server.enqueue(
            MockResponse()
                .setResponseCode(200)
                .addHeader("Content-Type", "application/json")
                .setBody(sample),
        )
        val manifest = service.fetchManifest(
            channel = UpdateChannel.STABLE,
            customManifestUrl = "https://example.invalid/latest/update-manifest.json",
        )
        assertEquals("0.2.0", manifest.version)

        // 2. HTTP downgrade redirect MUST be rejected.
        server.enqueue(
            MockResponse()
                .setResponseCode(302)
                .addHeader("Location", "http://example.invalid/insecure/update-manifest.json"),
        )
        try {
            service.fetchManifest(
                customManifestUrl = "https://example.invalid/latest/update-manifest.json",
            )
            fail("Expected RedirectBlocked on HTTPS->HTTP downgrade")
        } catch (_: AppUpdateException.RedirectBlocked) {
            // Expected.
        }

        // 3. Redirect with embedded userinfo MUST be rejected.
        server.enqueue(
            MockResponse()
                .setResponseCode(301)
                .addHeader("Location", "https://user:pass@example.invalid/update-manifest.json"),
        )
        try {
            service.fetchManifest(
                customManifestUrl = "https://example.invalid/latest/update-manifest.json",
            )
            fail("Expected RedirectBlocked on userinfo redirect")
        } catch (_: AppUpdateException.RedirectBlocked) {
            // Expected.
        }

        // 4. HTTP error redacts query string/fragment.
        server.enqueue(MockResponse().setResponseCode(404))
        try {
            service.fetchManifest(
                customManifestUrl = "https://example.invalid/update-manifest.json?token=secret#hash",
            )
            fail("Expected HttpError")
        } catch (err: AppUpdateException.HttpError) {
            assertEquals(404, err.statusCode)
            assertFalse(err.message!!.contains("secret"))
            assertFalse(err.message!!.contains("hash"))
        }
    }

    @Test
    fun `fetchManifest rejects payload larger than 1 MiB`() = runTest {
        val service = AppUpdateService(clientRoutingToMockServer())
        val oversized = "a".repeat(AppUpdateDefaults.MAX_MANIFEST_SIZE_BYTES.toInt() + 10)
        server.enqueue(MockResponse().setResponseCode(200).setBody(oversized))

        try {
            service.fetchManifest(
                customManifestUrl = "https://example.invalid/update-manifest.json",
            )
            fail("Expected InvalidManifest for oversized manifest")
        } catch (_: AppUpdateException.InvalidManifest) {
            // Expected.
        }
    }

    @Test
    fun `evaluateManifest handles up-to-date, available, mandatory, and abi fallback`() {
        val payload = "apk-content".toByteArray()
        val universalArtifact = validApkArtifact(
            payload = payload,
            filename = "mumbo-android-universal.apk",
            arch = UpdateArch.UNIVERSAL,
        )
        val manifest = UpdateManifest(
            schemaVersion = 1,
            channel = UpdateChannel.STABLE,
            version = "0.2.0",
            tag = "v0.2.0",
            generatedAt = "2026-12-27T00:00:00Z",
            minSupportedVersion = "0.1.5",
            artifacts = listOf(universalArtifact),
        )
        val service = AppUpdateService(clientRoutingToMockServer())

        val availableMandatory = service.evaluateManifest(manifest, currentVersion = "0.1.0")
        assertTrue(availableMandatory is UpdateCheckResult.UpdateAvailable)
        assertTrue((availableMandatory as UpdateCheckResult.UpdateAvailable).isMandatory)
        assertEquals("mumbo-android-universal.apk", availableMandatory.artifact.filename)

        val availableOptional = service.evaluateManifest(manifest, currentVersion = "0.1.9")
        assertTrue(availableOptional is UpdateCheckResult.UpdateAvailable)
        assertFalse((availableOptional as UpdateCheckResult.UpdateAvailable).isMandatory)

        val upToDate = service.evaluateManifest(manifest, currentVersion = "0.2.0")
        assertTrue(upToDate is UpdateCheckResult.UpToDate)
    }

    @Test
    fun `downloadArtifact verifies sha256, tracks progress, and cleans temp files`() = runTest {
        val payload = ByteArray(128 * 1024) { (it % 251).toByte() }
        val artifact = validApkArtifact(payload)
        server.enqueue(
            MockResponse()
                .setResponseCode(200)
                .setBody(Buffer().write(payload)),
        )

        var sawProgress = false
        var sawVerifying = false
        val service = AppUpdateService(clientRoutingToMockServer())
        val downloaded = service.downloadArtifact(
            artifact = artifact,
            targetDir = tempDir,
            onProgress = { received, total ->
                assertEquals(payload.size.toLong(), total)
                if (received > 0L) sawProgress = true
            },
            onVerifying = { sawVerifying = true },
        )

        assertTrue(sawProgress)
        assertTrue(sawVerifying)
        assertTrue(downloaded.isFile)
        assertEquals("mumbo-android-arm64.apk", downloaded.name)
        assertEquals(payload.size.toLong(), downloaded.length())
        assertTrue(AppUpdateService.verifyFileSha256(downloaded, artifact.sha256!!, artifact.sizeBytes))
        // No leftover .part files.
        assertEquals(1, tempDir.listFiles()?.size)
    }

    @Test
    fun `downloadArtifact deletes staged file on sha256 mismatch and size mismatch`() = runTest {
        val payload = "verified-apk-bytes".toByteArray()
        val wrongHashArtifact = validApkArtifact(
            payload = payload,
            sha256 = "0".repeat(64),
        )
        server.enqueue(MockResponse().setResponseCode(200).setBody(Buffer().write(payload)))

        val service = AppUpdateService(clientRoutingToMockServer())
        try {
            service.downloadArtifact(wrongHashArtifact, tempDir)
            fail("Expected ChecksumMismatch")
        } catch (_: AppUpdateException.ChecksumMismatch) {
            assertEquals(0, tempDir.listFiles()?.size ?: 0)
        }

        // Oversized response body.
        val oversizedBody = payload + "extra".toByteArray()
        server.enqueue(MockResponse().setResponseCode(200).setBody(Buffer().write(oversizedBody)))
        try {
            service.downloadArtifact(validApkArtifact(payload), tempDir)
            fail("Expected SizeMismatch for oversized APK")
        } catch (_: AppUpdateException.SizeMismatch) {
            assertEquals(0, tempDir.listFiles()?.size ?: 0)
        }

        // Undersized response body.
        val shortBody = payload.copyOf(payload.size - 3)
        server.enqueue(MockResponse().setResponseCode(200).setBody(Buffer().write(shortBody)))
        try {
            service.downloadArtifact(validApkArtifact(payload), tempDir)
            fail("Expected SizeMismatch for truncated APK")
        } catch (_: AppUpdateException.SizeMismatch) {
            assertEquals(0, tempDir.listFiles()?.size ?: 0)
        }
    }

    @Test
    fun `downloadArtifact falls back to mirror url on primary server failure`() = runTest {
        val payload = "mirror-apk-bytes".toByteArray()
        val artifact = validApkArtifact(
            payload = payload,
            mirrorUrls = listOf("https://mirror.example.invalid/mumbo/mumbo-android-arm64.apk"),
        )
        server.enqueue(MockResponse().setResponseCode(503))
        server.enqueue(MockResponse().setResponseCode(200).setBody(Buffer().write(payload)))

        val service = AppUpdateService(clientRoutingToMockServer())
        val file = service.downloadArtifact(artifact, tempDir)
        assertTrue(file.isFile)
        assertEquals(payload.size.toLong(), file.length())
        assertEquals(2, server.requestCount)
    }

    @Test
    fun `downloadArtifact rejects http redirect downgrade and cleans temp file`() = runTest {
        val payload = "downgrade-apk".toByteArray()
        val artifact = validApkArtifact(payload)
        server.enqueue(
            MockResponse()
                .setResponseCode(302)
                .addHeader("Location", "http://example.invalid/mumbo-android-arm64.apk"),
        )

        val service = AppUpdateService(clientRoutingToMockServer())
        try {
            service.downloadArtifact(artifact, tempDir)
            fail("Expected RedirectBlocked")
        } catch (_: AppUpdateException.RedirectBlocked) {
            assertEquals(0, tempDir.listFiles()?.size ?: 0)
        }
    }

    @Test
    fun `downloadArtifact rejects path traversal filename before creating any file`() = runTest {
        val payload = "bad".toByteArray()
        val badArtifact = validApkArtifact(payload, filename = "../escape.apk")
        val service = AppUpdateService(clientRoutingToMockServer())
        try {
            service.downloadArtifact(badArtifact, tempDir)
            fail("Expected InvalidArtifact")
        } catch (_: AppUpdateException.InvalidArtifact) {
            assertEquals(0, tempDir.listFiles()?.size ?: 0)
        }
    }

    @Test
    fun `downloadArtifact deletes temp file on cancellation`() = runTest {
        val payload = ByteArray(256 * 1024) { 7 }
        val artifact = validApkArtifact(payload)
        val slowClient = clientRoutingToMockServer().newBuilder()
            .addNetworkInterceptor { chain ->
                val resp = chain.proceed(chain.request())
                val body = resp.body ?: return@addNetworkInterceptor resp
                // Return a response immediately; coroutine cancellation happens on first progress hook.
                resp.newBuilder()
                    .protocol(Protocol.HTTP_1_1)
                    .body(body)
                    .build()
            }
            .build()
        server.enqueue(MockResponse().setResponseCode(200).setBody(Buffer().write(payload)))

        val service = AppUpdateService(slowClient)
        var cancelled = false
        val job = launch(Dispatchers.IO) {
            try {
                service.downloadArtifact(
                    artifact = artifact,
                    targetDir = tempDir,
                    onProgress = { _, _ ->
                        throw CancellationException("user cancelled")
                    },
                )
            } catch (_: CancellationException) {
                cancelled = true
            }
        }
        job.join()

        assertTrue(cancelled)
        assertEquals(0, tempDir.listFiles()?.size ?: 0)
    }

    @Test
    fun `formattedByteCount and shortSha256 format cleanly`() {
        assertEquals("0 B", AppUpdateService.formattedByteCount(0L))
        assertEquals("512 B", AppUpdateService.formattedByteCount(512L))
        assertEquals("1.0 KB", AppUpdateService.formattedByteCount(1024L))
        assertEquals("40.0 MB", AppUpdateService.formattedByteCount(41_943_040L))
        assertEquals("1.00 GB", AppUpdateService.formattedByteCount(1_073_741_824L))
        assertEquals("111111111111…", AppUpdateManifestValidator.shortSha256("1".repeat(64)))
        assertNull(AppUpdateManifestValidator.shortSha256("bad"))
    }

    @Test
    fun `default auto check interval is 4 hours and shouldRunAutoCheck enforces staleness`() {
        assertEquals(14_400_000L, AppUpdateDefaults.DEFAULT_AUTO_CHECK_INTERVAL_MS)

        val now = 1_700_000_000_000L
        assertFalse(
            AppUpdateService.shouldRunAutoCheck(
                autoCheckEnabled = false,
                lastCheckedAtMs = null,
                nowMs = now,
            ),
        )
        assertTrue(
            AppUpdateService.shouldRunAutoCheck(
                autoCheckEnabled = true,
                lastCheckedAtMs = null,
                nowMs = now,
            ),
        )
        assertTrue(
            AppUpdateService.shouldRunAutoCheck(
                autoCheckEnabled = true,
                lastCheckedAtMs = 0L,
                nowMs = now,
            ),
        )
        assertFalse(
            AppUpdateService.shouldRunAutoCheck(
                autoCheckEnabled = true,
                lastCheckedAtMs = now - 14_399_999L,
                nowMs = now,
            ),
        )
        assertTrue(
            AppUpdateService.shouldRunAutoCheck(
                autoCheckEnabled = true,
                lastCheckedAtMs = now - 14_400_000L,
                nowMs = now,
            ),
        )
        assertTrue(
            AppUpdateService.shouldRunAutoCheck(
                autoCheckEnabled = true,
                lastCheckedAtMs = now + 60_000L,
                nowMs = now,
            ),
        )
        assertFalse(
            AppUpdateService.shouldRunAutoCheck(
                autoCheckEnabled = true,
                lastCheckedAtMs = null,
                nowMs = now,
                intervalMs = 0L,
            ),
        )
    }

    @Test
    fun `serialized UpdateManifest with explicitNulls false passes strict validator`() {
        val strictEncoder = Json {
            encodeDefaults = true
            explicitNulls = false
        }
        val cases = listOf(
            "0.1.0" to null,
            "0.2.0" to "0.1.0",
            "0.3.0" to "0.2.0",
        )
        for ((version, minSupported) in cases) {
            val manifest = UpdateManifest(
                schemaVersion = 1,
                channel = UpdateChannel.STABLE,
                version = version,
                tag = "v$version",
                generatedAt = "2026-12-30T05:00:00Z",
                minSupportedVersion = minSupported,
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
            val encoded = strictEncoder.encodeToString(UpdateManifest.serializer(), manifest)
            val parsed = AppUpdateManifestValidator.parseAndValidate(encoded)
            assertEquals(version, parsed.version)
            assertEquals(minSupported, parsed.minSupportedVersion)
        }
    }
}
