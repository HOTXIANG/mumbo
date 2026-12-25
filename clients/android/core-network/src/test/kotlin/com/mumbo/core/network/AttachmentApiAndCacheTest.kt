package com.mumbo.core.network

import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.CoroutineDispatcher
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.asCoroutineDispatcher
import kotlinx.coroutines.test.runTest
import kotlinx.serialization.json.Json
import okhttp3.mockwebserver.MockResponse
import okhttp3.mockwebserver.MockWebServer
import okio.Buffer
import org.junit.After
import org.junit.Assert.assertArrayEquals
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Assert.fail
import org.junit.Before
import org.junit.Test
import java.io.IOException
import java.net.SocketTimeoutException
import java.nio.file.Files
import java.nio.file.attribute.PosixFilePermission
import java.util.Collections
import java.util.concurrent.CountDownLatch
import java.util.concurrent.Executors
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicInteger

class AttachmentApiAndCacheTest {

    private lateinit var server: MockWebServer
    private lateinit var client: MumboApiClient

    private val validId1 = "att_0123456789abcdef0123456789abcdef"
    private val validId2 = "att_fedcba9876543210fedcba9876543210"
    private val sampleToken = "eyJhbGciOiJIUzI1NiJ9.secretpayload.sig"

    @Before
    fun setUp() {
        server = MockWebServer()
        server.start()
        client = MumboApiClient(baseUrl = server.url("/").toString())
    }

    @After
    fun tearDown() {
        server.shutdown()
    }

    @Test
    fun `isValidAttachmentId enforces att prefix and 32 lowercase hex chars`() {
        assertTrue(isValidAttachmentId(validId1))
        assertTrue(isValidAttachmentId("att_00000000000000000000000000000000"))

        assertFalse(isValidAttachmentId(""))
        assertFalse(isValidAttachmentId("att_0123456789ABCDEF0123456789ABCDEF")) // uppercase
        assertFalse(isValidAttachmentId("att_0123456789abcdef")) // too short
        assertFalse(isValidAttachmentId("att_0123456789abcdef0123456789abcdef0")) // too long
        assertFalse(isValidAttachmentId("img_0123456789abcdef0123456789abcdef")) // wrong prefix
        assertFalse(isValidAttachmentId("att_0123456789abcdef0123456789abcdeg")) // non-hex
        assertFalse(isValidAttachmentId("../att_0123456789abcdef0123456789abcdef")) // traversal
    }

    @Test
    fun `attachment and message DTOs serialize and deserialize accurately`() {
        val json: Json = MumboApiClient.defaultJson()

        val rawAttachment = """
            {
              "id": "$validId1",
              "mime_type": "image/jpeg",
              "width": 1280,
              "height": 720,
              "size_bytes": 54321,
              "url": "/api/v1/attachments/$validId1?variant=original",
              "thumb_url": "/api/v1/attachments/$validId1?variant=thumb",
              "created_at": "2026-12-25T00:00:00Z",
              "expires_at": "2026-12-26T00:00:00Z",
              "extra_future_field": "ignored"
            }
        """.trimIndent()
        val decoded = json.decodeFromString(AttachmentResponse.serializer(), rawAttachment)
        assertEquals(validId1, decoded.id)
        assertEquals("image/jpeg", decoded.mimeType)
        assertEquals(1280, decoded.width)
        assertEquals(720, decoded.height)
        assertEquals(54321L, decoded.sizeBytes)
        assertEquals("2026-12-26T00:00:00Z", decoded.expiresAt)

        val request = CreateMessageRequest(
            clientMsgId = "11111111-2222-3333-4444-555555555555",
            body = "Hello photo",
            attachmentIds = listOf(validId1),
        )
        val encoded = json.encodeToString(CreateMessageRequest.serializer(), request)
        assertTrue(encoded.contains(""""client_msg_id":"11111111-2222-3333-4444-555555555555""""))
        assertTrue(encoded.contains(""""attachment_ids":["$validId1"]"""))
        assertFalse(encoded.contains(""""reply_to_id":null"""))
        assertFalse(encoded.contains(""""sender_identity":null"""))
    }

    @Test
    fun `uploadAttachment sends multipart form with file field and bearer header`() = runTest {
        server.enqueue(
            MockResponse()
                .setResponseCode(201)
                .setHeader("Content-Type", "application/json")
                .setBody(
                    """
                    {
                      "id": "$validId1",
                      "mime_type": "image/jpeg",
                      "width": 640,
                      "height": 480,
                      "size_bytes": 12,
                      "url": "/api/v1/attachments/$validId1",
                      "thumb_url": "/api/v1/attachments/$validId1?variant=thumb",
                      "created_at": "2026-12-25T00:00:00Z"
                    }
                    """.trimIndent(),
                ),
        )

        val payload = byteArrayOf(0xFF.toByte(), 0xD8.toByte(), 0xFF.toByte(), 0xE0.toByte(), 1, 2, 3, 4)
        val resp = client.uploadAttachment(
            joinToken = sampleToken,
            bytes = payload,
            filename = "../weird\"name.jpg",
            mimeType = "image/jpeg",
            channelId = "general",
            recipientIdentity = null,
        )

        assertEquals(validId1, resp.id)
        val req = server.takeRequest()
        assertEquals("POST", req.method)
        assertEquals("/api/v1/attachments", req.path)
        assertEquals("Bearer $sampleToken", req.getHeader("Authorization"))
        val contentType = req.getHeader("Content-Type").orEmpty()
        assertTrue("Expected multipart/form-data, got $contentType", contentType.startsWith("multipart/form-data"))
        val bodyStr = req.body.readUtf8()
        assertTrue(bodyStr.contains("""name="file""""))
        assertTrue(bodyStr.contains("""filename="weird_name.jpg""""))
        assertTrue(bodyStr.contains("Content-Type: image/jpeg"))
        assertTrue(bodyStr.contains("""name="channel_id""""))
        assertTrue(bodyStr.contains("general"))
        assertFalse(bodyStr.contains("""name="recipient_identity""""))
    }

    @Test
    fun `uploadAttachment decodes 413 415 and 429 error envelopes without leaking bearer token`() = runTest {
        val cases = listOf(
            Triple(413, "payload_too_large", "Attachment exceeds 10 MiB"),
            Triple(415, "unsupported_media_type", "SVG is not permitted"),
            Triple(429, "rate_limited", "Too many uploads"),
        )
        for ((status, code, message) in cases) {
            server.enqueue(
                MockResponse()
                    .setResponseCode(status)
                    .setBody("""{"error":{"code":"$code","message":"$message"}}"""),
            )
            try {
                client.uploadAttachment(
                    joinToken = sampleToken,
                    bytes = byteArrayOf(1, 2, 3),
                    filename = "test.png",
                    mimeType = "image/png",
                )
                fail("Expected HttpError for $status")
            } catch (err: MumboApiException.HttpError) {
                assertEquals(status, err.statusCode)
                assertEquals(code, err.code)
                assertEquals(message, err.detailMessage)
                assertFalse(err.message.orEmpty().contains(sampleToken))
            }
        }
    }

    @Test
    fun `downloadAttachment supports ETag and 304 Not Modified`() = runTest {
        val pngBytes = byteArrayOf(0x89.toByte(), 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A)
        server.enqueue(
            MockResponse()
                .setResponseCode(200)
                .setHeader("Content-Type", "image/png")
                .setHeader("ETag", "\"abc123\"")
                .setBody(Buffer().write(pngBytes)),
        )
        val first = client.downloadAttachment(
            joinToken = sampleToken,
            attachmentId = validId1,
            variant = AttachmentVariant.THUMB,
        )
        assertTrue(first is AttachmentDownloadResult.Data)
        val data = first as AttachmentDownloadResult.Data
        assertArrayEquals(pngBytes, data.bytes)
        assertEquals("image/png", data.mimeType)
        assertEquals("\"abc123\"", data.eTag)
        val req1 = server.takeRequest()
        assertEquals("GET", req1.method)
        assertEquals("/api/v1/attachments/$validId1?variant=thumb", req1.path)
        assertEquals("Bearer $sampleToken", req1.getHeader("Authorization"))
        assertNull(req1.getHeader("If-None-Match"))

        // Second request with If-None-Match returns NotModified on HTTP 304
        server.enqueue(MockResponse().setResponseCode(304))
        val second = client.downloadAttachment(
            joinToken = sampleToken,
            attachmentId = validId1,
            variant = AttachmentVariant.THUMB,
            ifNoneMatch = data.eTag,
        )
        assertEquals(AttachmentDownloadResult.NotModified, second)
        val req2 = server.takeRequest()
        assertEquals("\"abc123\"", req2.getHeader("If-None-Match"))
    }

    @Test
    fun `downloadAttachment rejects unsupported content type such as SVG`() = runTest {
        server.enqueue(
            MockResponse()
                .setResponseCode(200)
                .setHeader("Content-Type", "image/svg+xml")
                .setBody("<svg></svg>"),
        )
        try {
            client.downloadAttachment(
                joinToken = sampleToken,
                attachmentId = validId1,
                variant = AttachmentVariant.ORIGINAL,
            )
            fail("Expected DecodingError for SVG content type")
        } catch (err: MumboApiException.DecodingError) {
            assertTrue(err.message.orEmpty().contains("image/svg+xml"))
        }
    }

    @Test
    fun `downloadAttachment enforces binary download size cap`() = runTest {
        val oversized = ByteArray(AttachmentUploadLimits.MAX_DOWNLOAD_BYTES + 1)
        server.enqueue(
            MockResponse()
                .setResponseCode(200)
                .setHeader("Content-Type", "image/jpeg")
                .setBody(Buffer().write(oversized)),
        )
        try {
            client.downloadAttachment(
                joinToken = sampleToken,
                attachmentId = validId1,
                variant = AttachmentVariant.ORIGINAL,
            )
            fail("Expected NetworkError when attachment exceeds 12 MiB cap")
        } catch (err: MumboApiException.NetworkError) {
            assertTrue(err.message.orEmpty().contains("exceeds"))
        }
    }

    @Test
    fun `downloadAttachment rejects invalid attachment id without hitting network`() = runTest {
        try {
            client.downloadAttachment(
                joinToken = sampleToken,
                attachmentId = "bad-id",
                variant = AttachmentVariant.THUMB,
            )
            fail("Expected IllegalArgumentException")
        } catch (_: IllegalArgumentException) {
            assertEquals(0, server.requestCount)
        }
    }

    @Test
    fun `sendChannelMessage sends attachment_ids and bearer header`() = runTest {
        server.enqueue(
            MockResponse()
                .setResponseCode(201)
                .setHeader("Content-Type", "application/json")
                .setBody(
                    """
                    {
                      "message": {
                        "id": "msg_1",
                        "seq": 42,
                        "client_msg_id": "11111111-2222-3333-4444-555555555555",
                        "scope": "channel",
                        "channel_id": "general",
                        "sender_identity": "alice",
                        "sender_display_name": "Alice",
                        "body": "",
                        "format": "plain",
                        "attachment_ids": ["$validId1", "$validId2"],
                        "created_at": "2026-12-25T00:00:00Z"
                      },
                      "deduplicated": false
                    }
                    """.trimIndent(),
                ),
        )

        val result = client.sendChannelMessage(
            joinToken = sampleToken,
            channelId = "general",
            request = CreateMessageRequest(
                clientMsgId = "11111111-2222-3333-4444-555555555555",
                body = "",
                attachmentIds = listOf(validId1, validId2),
            ),
        )
        assertFalse(result.deduplicated)
        assertEquals(listOf(validId1, validId2), result.message.attachmentIds)
        val req = server.takeRequest()
        assertEquals("POST", req.method)
        assertEquals("/api/v1/channels/general/messages", req.path)
        assertEquals("Bearer $sampleToken", req.getHeader("Authorization"))
        val reqBody = req.body.readUtf8()
        assertTrue(reqBody.contains(validId1))
        assertTrue(reqBody.contains(validId2))
    }

    @Test
    fun `sendChannelMessage rejects more than 10 attachments`() = runTest {
        val ids = List(11) { idx ->
            "att_" + idx.toString(16).padStart(32, '0')
        }
        try {
            client.sendChannelMessage(
                joinToken = sampleToken,
                channelId = "general",
                request = CreateMessageRequest(
                    clientMsgId = "11111111-2222-3333-4444-555555555555",
                    body = "too many",
                    attachmentIds = ids,
                ),
            )
            fail("Expected IllegalArgumentException")
        } catch (_: IllegalArgumentException) {
            assertEquals(0, server.requestCount)
        }
    }

    @Test
    fun `listChannelMessages supports pagination and optional bearer header`() = runTest {
        server.enqueue(
            MockResponse()
                .setResponseCode(200)
                .setBody(
                    """
                    {
                      "messages": [
                        {
                          "id": "msg_2",
                          "seq": 2,
                          "channel_id": "general",
                          "sender_identity": "bob",
                          "sender_display_name": "Bob",
                          "body": "Check this out",
                          "attachment_ids": ["$validId1"],
                          "created_at": "2026-12-25T00:01:00Z"
                        }
                      ],
                      "next_cursor": "1",
                      "has_more": true
                    }
                    """.trimIndent(),
                ),
        )
        val res = client.listChannelMessages(
            channelId = "general",
            before = "10",
            limit = 25,
            joinToken = sampleToken,
        )
        assertEquals(1, res.messages.size)
        assertEquals(listOf(validId1), res.messages[0].attachmentIds)
        assertTrue(res.hasMore)
        assertEquals("1", res.nextCursor)
        val req = server.takeRequest()
        assertEquals("GET", req.method)
        assertEquals("/api/v1/channels/general/messages?limit=25&before=10", req.path)
        assertEquals("Bearer $sampleToken", req.getHeader("Authorization"))
    }

    @Test
    fun `uploadAttachment redacts echoed bearer token and JWT from error responses`() = runTest {
        server.enqueue(
            MockResponse()
                .setResponseCode(401)
                .setBody("""{"error":{"code":"unauthorized","message":"Rejected token $sampleToken"}}"""),
        )
        try {
            client.uploadAttachment(
                joinToken = sampleToken,
                bytes = byteArrayOf(1, 2, 3),
                filename = "test.png",
                mimeType = "image/png",
            )
            fail("Expected HttpError")
        } catch (err: MumboApiException.HttpError) {
            assertFalse(err.detailMessage.contains(sampleToken))
            assertTrue(err.detailMessage.contains("<redacted>"))
        }

        server.enqueue(
            MockResponse()
                .setResponseCode(500)
                .setBody("upstream echoed $sampleToken in plain text"),
        )
        try {
            client.downloadAttachment(
                joinToken = sampleToken,
                attachmentId = validId1,
                variant = AttachmentVariant.THUMB,
            )
            fail("Expected HttpError")
        } catch (err: MumboApiException.HttpError) {
            assertFalse(err.detailMessage.contains(sampleToken))
            assertTrue(err.detailMessage.contains("<redacted>"))
        }
    }

    @Test
    fun `AttachmentCache enforces bounded LRU eviction and variant isolation`() {
        val cache = AttachmentCache(maxBytes = 10L, maxEntries = 3)
        val a = byteArrayOf(1, 2, 3, 4)
        val b = byteArrayOf(5, 6, 7, 8)
        val c = byteArrayOf(9, 10, 11, 12)

        cache.put(validId1, AttachmentVariant.THUMB, a, "image/jpeg", "\"e1\"")
        cache.put(validId1, AttachmentVariant.ORIGINAL, b, "image/jpeg", "\"e2\"")
        assertEquals(2, cache.entryCount)
        assertEquals(8L, cache.totalBytes)

        // Touch thumb so ORIGINAL becomes LRU
        assertNotNull(cache.get(validId1, AttachmentVariant.THUMB))
        cache.put(validId2, AttachmentVariant.THUMB, c, "image/png", "\"e3\"")

        // ORIGINAL should be evicted; THUMB for id1 and id2 remain (total 8 bytes <= 10)
        assertNull(cache.get(validId1, AttachmentVariant.ORIGINAL))
        assertArrayEquals(a, cache.get(validId1, AttachmentVariant.THUMB)?.bytes)
        assertArrayEquals(c, cache.get(validId2, AttachmentVariant.THUMB)?.bytes)
        assertEquals(2, cache.entryCount)
        assertEquals(8L, cache.totalBytes)

        // Mutating caller buffer or returned entry buffer must not corrupt cache
        a[0] = 99
        val fetched = cache.get(validId1, AttachmentVariant.THUMB)
        assertEquals(1.toByte(), fetched?.bytes?.get(0))
        fetched!!.bytes[0] = 77
        assertEquals(1.toByte(), cache.get(validId1, AttachmentVariant.THUMB)?.bytes?.get(0))

        // Entries are isolated by (serverUrl, identity)
        val scoped = AttachmentCache(maxBytes = 100L, maxEntries = 8)
        scoped.put(
            attachmentId = validId1,
            variant = AttachmentVariant.THUMB,
            bytes = byteArrayOf(10, 20),
            mimeType = "image/png",
            eTag = "\"s1\"",
            serverUrl = "https://a.example/",
            identity = "alice",
        )
        assertNotNull(
            scoped.get(validId1, AttachmentVariant.THUMB, "https://a.example", "alice"),
        )
        assertNull(
            scoped.get(validId1, AttachmentVariant.THUMB, "https://b.example", "alice"),
        )
        assertNull(
            scoped.get(validId1, AttachmentVariant.THUMB, "https://a.example", "bob"),
        )

        // Oversized entry is skipped and removes previous entry for same key
        cache.put(validId1, AttachmentVariant.THUMB, ByteArray(11), "image/jpeg", "\"huge\"")
        assertNull(cache.get(validId1, AttachmentVariant.THUMB))
        assertEquals(1, cache.entryCount)
        assertEquals(4L, cache.totalBytes)

        cache.clear()
        assertEquals(0, cache.entryCount)
        assertEquals(0L, cache.totalBytes)
    }

    @Test
    fun `AttachmentCache prefetch dimensions and private file cleanup work deterministically`() = runTest {
        val cache = AttachmentCache(maxBytes = 1024L, maxEntries = 8)
        var loaderCalls = 0
        val first = cache.prefetch(
            attachmentId = validId1,
            variant = AttachmentVariant.ORIGINAL,
            serverUrl = "https://mumbo.example",
            identity = "maya",
        ) {
            loaderCalls += 1
            AttachmentCache.CacheEntry(byteArrayOf(7, 8, 9), "image/jpeg", "\"e-orig\"")
        }
        assertNotNull(first)
        assertEquals(1, loaderCalls)

        // Second prefetch hits warm cache without calling loader.
        val second = cache.prefetch(
            attachmentId = validId1,
            variant = AttachmentVariant.ORIGINAL,
            serverUrl = "https://mumbo.example",
            identity = "maya",
        ) {
            loaderCalls += 1
            null
        }
        assertNotNull(second)
        assertEquals(1, loaderCalls)

        cache.putDimensions(validId1, AttachmentVariant.ORIGINAL, 1280, 720, "https://mumbo.example", "maya")
        assertEquals(1280 to 720, cache.getDimensions(validId1, AttachmentVariant.ORIGINAL, "https://mumbo.example", "maya"))

        val tempDir = kotlin.io.path.createTempDirectory("mumbo-att-cache-test").toFile()
        try {
            val file = cache.putPrivateFile(
                dir = tempDir,
                attachmentId = validId1,
                variant = AttachmentVariant.ORIGINAL,
                bytes = byteArrayOf(1, 2, 3, 4),
                serverUrl = "https://mumbo.example",
                identity = "maya",
            )
            assertNotNull(file)
            assertTrue(file!!.exists())
            cache.clear()
            assertFalse(file.exists())
            assertNull(cache.getDimensions(validId1, AttachmentVariant.ORIGINAL, "https://mumbo.example", "maya"))
        } finally {
            tempDir.deleteRecursively()
        }
    }

    @Test
    fun `eager original downloads deduplicate enforce concurrency cap and ignore unhover cancel`() = runTest {
        val tempDir = kotlin.io.path.createTempDirectory("mumbo-eager-conc-test").toFile()
        val executor = Executors.newFixedThreadPool(8)
        val dispatcher: CoroutineDispatcher = executor.asCoroutineDispatcher()
        val cache = AttachmentCache(
            maxDiskBytes = 1024L * 1024L,
            maxDiskEntries = 16,
            maxConcurrentEagerDownloads = 4,
            diskBaseDir = tempDir,
            dispatcher = dispatcher,
        )
        try {
            val active = AtomicInteger(0)
            val peak = AtomicInteger(0)
            val startedIds = Collections.synchronizedList(mutableListOf<String>())
            val gate = CompletableDeferred<Unit>()
            val fourStarted = CountDownLatch(4)
            val allDone = CountDownLatch(6)
            val callsById = Collections.synchronizedMap(mutableMapOf<String, Int>())

            cache.addOriginalStateListener { change ->
                if (change.state is OriginalDownloadState.Ready) {
                    allDone.countDown()
                }
            }

            val ids = (1..6).map { "att_${it.toString(16).padStart(32, '0')}" }
            // Include duplicate IDs to verify deduplication.
            cache.enqueueEagerOriginals(ids + ids.take(3)) { id ->
                callsById[id] = (callsById[id] ?: 0) + 1
                val cur = active.incrementAndGet()
                peak.updateAndGet { prev -> maxOf(prev, cur) }
                startedIds.add(id)
                fourStarted.countDown()
                gate.await()
                active.decrementAndGet()
                AttachmentCache.CacheEntry(byteArrayOf(1, 2, 3, 4), "image/jpeg", "\"e-$id\"")
            }

            assertTrue("Expected 4 concurrent starts", fourStarted.await(5, TimeUnit.SECONDS))
            assertEquals(4, cache.eagerActiveCount)
            assertEquals(2, cache.eagerQueuedCount)
            assertEquals(ids.take(4).toSet(), startedIds.toSet())
            assertFalse("Downloading item must block open", cache.canOpenOriginal(ids[0]))
            assertEquals(OriginalOpenGate.BlockedDownloading, cache.evaluateOpenGate(ids[0]))

            // Unhover must never cancel eager downloads.
            cache.cancelHoverPrefetch(ids[0])
            assertEquals(4, cache.eagerActiveCount)

            gate.complete(Unit)
            assertTrue("Expected all 6 eager downloads to complete", allDone.await(5, TimeUnit.SECONDS))
            assertTrue("Concurrency peak must be <= 4, was ${peak.get()}", peak.get() <= 4)
            for (id in ids) {
                assertEquals("Duplicate download for $id", 1, callsById[id])
                assertTrue("Expected Ready for $id", cache.canOpenOriginal(id))
            }
            assertEquals(6, cache.readyOriginalFiles(ids).size)
        } finally {
            cache.clear()
            executor.shutdownNow()
            tempDir.deleteRecursively()
        }
    }

    @Test
    fun `stale epoch completion never clobbers new epoch file or state`() = runTest {
        val tempDir = kotlin.io.path.createTempDirectory("mumbo-eager-epoch-test").toFile()
        val executor = Executors.newFixedThreadPool(4)
        val dispatcher: CoroutineDispatcher = executor.asCoroutineDispatcher()
        val cache = AttachmentCache(
            maxDiskBytes = 1024L * 1024L,
            maxDiskEntries = 8,
            maxConcurrentEagerDownloads = 4,
            diskBaseDir = tempDir,
            dispatcher = dispatcher,
        )
        try {
            val oldStarted = CountDownLatch(1)
            val releaseOld = CompletableDeferred<Unit>()
            val newReady = CountDownLatch(1)

            // Epoch 0 download starts and hangs before returning stale bytes.
            cache.enqueueEagerOriginals(listOf(validId1)) { _ ->
                oldStarted.countDown()
                releaseOld.await()
                AttachmentCache.CacheEntry(byteArrayOf(9, 9, 9), "image/jpeg", "\"old\"")
            }
            assertTrue(oldStarted.await(5, TimeUnit.SECONDS))

            // Channel switch advances epoch and resets state to Idle.
            val oldEpoch = cache.currentEpoch
            cache.clearForChannelSwitch()
            assertEquals(oldEpoch + 1L, cache.currentEpoch)
            assertEquals(OriginalDownloadState.Idle, cache.originalState(validId1))

            cache.addOriginalStateListener { change ->
                if (change.attachmentId == validId1 && change.state is OriginalDownloadState.Ready) {
                    newReady.countDown()
                }
            }

            // Epoch 1 starts and completes cleanly with new bytes.
            val newBytes = byteArrayOf(1, 2, 3, 4, 5)
            cache.enqueueEagerOriginals(listOf(validId1)) { _ ->
                AttachmentCache.CacheEntry(newBytes, "image/png", "\"new\"")
            }
            assertTrue(newReady.await(5, TimeUnit.SECONDS))
            val epoch1File = cache.cachedOriginalFile(validId1)
            assertNotNull(epoch1File)
            assertArrayEquals(newBytes, epoch1File!!.readBytes())

            // Release stale Epoch 0 download; it must NOT overwrite or delete Epoch 1's file/state.
            releaseOld.complete(Unit)
            Thread.sleep(150)

            val stillFile = cache.cachedOriginalFile(validId1)
            assertEquals(epoch1File.canonicalPath, stillFile?.canonicalPath)
            assertTrue(epoch1File.exists())
            assertArrayEquals(newBytes, epoch1File.readBytes())
            assertTrue(cache.originalState(validId1) is OriginalDownloadState.Ready)
        } finally {
            cache.clear()
            executor.shutdownNow()
            tempDir.deleteRecursively()
        }
    }

    @Test
    fun `disk LRU eviction resets evicted entry to Idle and preserves 0700 dir and 0600 files`() = runTest {
        val tempDir = kotlin.io.path.createTempDirectory("mumbo-eager-lru-test").toFile()
        val cache = AttachmentCache(
            maxDiskBytes = 10L,
            maxDiskEntries = 4,
            diskBaseDir = tempDir,
        )
        try {
            val changes = Collections.synchronizedList(mutableListOf<OriginalDownloadStateChange>())
            cache.addOriginalStateListener { changes.add(it) }

            val file1 = cache.storeOriginalFile(validId1, byteArrayOf(1, 2, 3, 4, 5, 6), "image/jpeg")
            assertNotNull(file1)
            assertTrue(file1!!.exists())
            assertEquals(OriginalDownloadState.Ready(file1), cache.originalState(validId1))

            val activeDir = cache.currentDiskDirectory
            assertNotNull(activeDir)
            if (runCatching { Files.getPosixFilePermissions(activeDir!!.toPath()) }.isSuccess) {
                val dirPerms = Files.getPosixFilePermissions(activeDir!!.toPath())
                assertEquals(
                    setOf(
                        PosixFilePermission.OWNER_READ,
                        PosixFilePermission.OWNER_WRITE,
                        PosixFilePermission.OWNER_EXECUTE,
                    ),
                    dirPerms,
                )
                val filePerms = Files.getPosixFilePermissions(file1.toPath())
                assertEquals(
                    setOf(PosixFilePermission.OWNER_READ, PosixFilePermission.OWNER_WRITE),
                    filePerms,
                )
            }

            // Storing 6 bytes for validId2 exceeds 10-byte cap, evicting validId1 -> Idle (NOT Downloading).
            val file2 = cache.storeOriginalFile(validId2, byteArrayOf(7, 8, 9, 10, 11, 12), "image/png")
            assertNotNull(file2)
            assertFalse("Evicted file1 should be deleted", file1.exists())
            assertEquals(OriginalDownloadState.Idle, cache.originalState(validId1))
            assertFalse(cache.canOpenOriginal(validId1))
            assertTrue(cache.canOpenOriginal(validId2))
            assertTrue(
                "Expected Idle reset emitted for evicted validId1",
                changes.any { it.attachmentId == validId1 && it.state is OriginalDownloadState.Idle },
            )
            assertNull(cache.originalStatesFlow.value[validId1])

            // Server switch deletes 0700 directory and resets validId2 to Idle.
            cache.clearForServerSwitch()
            assertFalse(file2!!.exists())
            assertFalse(activeDir!!.exists())
            assertEquals(OriginalDownloadState.Idle, cache.originalState(validId2))
        } finally {
            cache.clear()
            tempDir.deleteRecursively()
        }
    }

    @Test
    fun `failed original sanitizes secret error does not auto retry and retryOriginal jumps to front`() = runTest {
        val tempDir = kotlin.io.path.createTempDirectory("mumbo-eager-retry-test").toFile()
        val executor = Executors.newFixedThreadPool(2)
        val dispatcher: CoroutineDispatcher = executor.asCoroutineDispatcher()
        val cache = AttachmentCache(
            maxDiskBytes = 1024L * 1024L,
            maxDiskEntries = 8,
            maxConcurrentEagerDownloads = 1,
            diskBaseDir = tempDir,
            dispatcher = dispatcher,
        )
        try {
            val failLatch = CountDownLatch(1)
            val failCount = AtomicInteger(0)
            cache.addOriginalStateListener { change ->
                if (change.attachmentId == validId1 && change.state is OriginalDownloadState.Failed) {
                    failLatch.countDown()
                }
            }

            cache.enqueueEagerOriginals(listOf(validId1)) { _ ->
                failCount.incrementAndGet()
                throw SocketTimeoutException("secret $sampleToken https://example.org/?token=$sampleToken")
            }
            assertTrue(failLatch.await(5, TimeUnit.SECONDS))
            val failed = cache.originalState(validId1)
            assertTrue(failed is OriginalDownloadState.Failed)
            val message = (failed as OriginalDownloadState.Failed).message
            assertEquals("Request timed out", message)
            assertFalse(message.contains(sampleToken))
            assertTrue(cache.evaluateOpenGate(validId1) is OriginalOpenGate.RetryRequired)

            // Passive re-enqueue must NOT auto-retry Failed entry.
            cache.enqueueEagerOriginals(listOf(validId1)) { _ ->
                failCount.incrementAndGet()
                AttachmentCache.CacheEntry(byteArrayOf(1), "image/jpeg", null)
            }
            Thread.sleep(100)
            assertEquals(1, failCount.get())

            // Block concurrency=1 slot with validId2, queue validId3, then retry validId1 at front.
            val slotStarted = CountDownLatch(1)
            val releaseSlot = CompletableDeferred<Unit>()
            val order = Collections.synchronizedList(mutableListOf<String>())
            val allDone = CountDownLatch(3)
            val id3 = "att_33333333333333333333333333333333"

            cache.addOriginalStateListener { change ->
                if (change.state is OriginalDownloadState.Ready) {
                    allDone.countDown()
                }
            }

            cache.enqueueEagerOriginals(listOf(validId2, id3)) { id ->
                order.add(id)
                if (id == validId2) {
                    slotStarted.countDown()
                    releaseSlot.await()
                }
                AttachmentCache.CacheEntry(byteArrayOf(4, 5, 6), "image/jpeg", "\"ok\"")
            }
            assertTrue(slotStarted.await(5, TimeUnit.SECONDS))

            cache.retryOriginal(validId1) { id ->
                order.add(id)
                AttachmentCache.CacheEntry(byteArrayOf(7, 8, 9), "image/jpeg", "\"retried\"")
            }
            releaseSlot.complete(Unit)
            assertTrue(allDone.await(5, TimeUnit.SECONDS))
            assertEquals("retryOriginal must jump ahead of queued id3", listOf(validId2, validId1, id3), order.toList())
            assertTrue(cache.canOpenOriginal(validId1))

            assertEquals("Network connection lost", AttachmentCache.sanitizedFailureMessage(IOException("leak $sampleToken")))
            assertEquals(
                "Download failed (HTTP 403)",
                AttachmentCache.sanitizedFailureMessage(MumboApiException.HttpError(403, "forbidden", "token $sampleToken")),
            )
        } finally {
            cache.clear()
            executor.shutdownNow()
            tempDir.deleteRecursively()
        }
    }

    @Test
    fun `observer notifications fire outside cache lock including queued disk cache hits`() = runTest {
        val tempDir = kotlin.io.path.createTempDirectory("mumbo-eager-lock-test").toFile()
        val probeExecutor = Executors.newSingleThreadExecutor()
        val cache = AttachmentCache(
            maxDiskBytes = 1024L * 1024L,
            maxDiskEntries = 8,
            diskBaseDir = tempDir,
        )
        try {
            val file = cache.storeOriginalFile(validId1, byteArrayOf(1, 2, 3), "image/jpeg")
            assertNotNull(file)

            var observerInvoked = false
            var otherThreadAcquiredLock = false
            cache.addOriginalStateListener {
                observerInvoked = true
                // A different thread calling a synchronized method on `cache` succeeds immediately
                // ONLY if the observer callback is NOT invoked while holding `cache`'s internal lock.
                val future = probeExecutor.submit<Int> { cache.diskEntryCount }
                otherThreadAcquiredLock = runCatching { future.get(2, TimeUnit.SECONDS) >= 0 }.getOrDefault(false)
            }

            // Force a state mismatch by clearing flow observer check via remove + store + enqueue hit.
            cache.remove(validId1, AttachmentVariant.ORIGINAL)
            assertTrue(observerInvoked)
            assertTrue("Lock must not be held during observer notification on remove", otherThreadAcquiredLock)

            // Also verify queued disk-cache hit notification runs outside lock.
            observerInvoked = false
            otherThreadAcquiredLock = false
            cache.storeOriginalFile(validId1, byteArrayOf(4, 5, 6), "image/jpeg")
            assertTrue(observerInvoked)
            assertTrue("Lock must not be held during observer notification on disk store", otherThreadAcquiredLock)

            // Verify queued disk-cache hit emits Ready strictly outside lock without calling loader.
            val blockerStarted = CountDownLatch(1)
            val releaseBlocker = CompletableDeferred<Unit>()
            val queuedHitNotified = CountDownLatch(1)
            var queuedLoaderCalled = false
            var queuedHitLockFree = false
            val queuedCache = AttachmentCache(
                maxDiskBytes = 1024L * 1024L,
                maxDiskEntries = 8,
                maxConcurrentEagerDownloads = 1,
                diskBaseDir = tempDir,
            )
            try {
                queuedCache.addOriginalStateListener { change ->
                    if (change.attachmentId == validId2 && change.state is OriginalDownloadState.Ready) {
                        val future = probeExecutor.submit<Int> { queuedCache.diskEntryCount }
                        queuedHitLockFree = runCatching { future.get(2, TimeUnit.SECONDS) >= 0 }.getOrDefault(false)
                        queuedHitNotified.countDown()
                    }
                }
                queuedCache.enqueueEagerOriginals(listOf(validId1, validId2)) { id ->
                    if (id == validId1) {
                        blockerStarted.countDown()
                        releaseBlocker.await()
                    } else {
                        queuedLoaderCalled = true
                    }
                    AttachmentCache.CacheEntry(byteArrayOf(9, 8, 7), "image/jpeg", null)
                }
                assertTrue(blockerStarted.await(5, TimeUnit.SECONDS))
                // Populate validId2 on disk while it sits queued.
                assertNotNull(queuedCache.storeOriginalFile(validId2, byteArrayOf(1, 2, 3), "image/png"))
                releaseBlocker.complete(Unit)
                assertTrue(queuedHitNotified.await(5, TimeUnit.SECONDS))
                assertTrue("Lock must not be held during queued disk-cache hit notification", queuedHitLockFree)
                assertFalse("Queued disk-cache hit must skip loader", queuedLoaderCalled)
            } finally {
                queuedCache.clear()
            }

            // Verify clearForChannelSwitch emits Idle outside lock.
            observerInvoked = false
            otherThreadAcquiredLock = false
            cache.clearForChannelSwitch()
            assertTrue(observerInvoked)
            assertTrue("Lock must not be held during observer notification on clear", otherThreadAcquiredLock)
        } finally {
            cache.clear()
            probeExecutor.shutdownNow()
            tempDir.deleteRecursively()
        }
    }
}
