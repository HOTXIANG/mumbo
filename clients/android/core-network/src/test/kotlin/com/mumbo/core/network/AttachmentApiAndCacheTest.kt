package com.mumbo.core.network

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
}
