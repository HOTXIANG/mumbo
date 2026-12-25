package com.mumbo.core.network

import kotlinx.coroutines.test.runTest
import kotlinx.serialization.json.Json
import okhttp3.mockwebserver.MockResponse
import okhttp3.mockwebserver.MockWebServer
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Assert.fail
import org.junit.Before
import org.junit.Test

class LiveStreamApiTest {

    private lateinit var server: MockWebServer
    private lateinit var client: MumboApiClient
    private val json: Json = MumboApiClient.defaultJson()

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
    fun `listChannelLiveStreams decodes sanitized schema and omits secrets`() = runTest {
        server.enqueue(
            MockResponse()
                .setResponseCode(200)
                .addHeader("Cache-Control", "no-store")
                .setBody(
                    """
                    {
                      "channel_id": "studio-a",
                      "room_name": "mumbo-studio-a",
                      "e2ee_enabled": false,
                      "whip_available": true,
                      "max_concurrent_streams": 2,
                      "active_count": 2,
                      "streams": [
                        {
                          "stream_id": "str_screen_1",
                          "channel_id": "studio-a",
                          "room_name": "mumbo-studio-a",
                          "source": "screen_share",
                          "participant_identity": "bob",
                          "title": "Bob · Ableton Live",
                          "preset": "1080p60",
                          "status": "live",
                          "track_sid": "TR_VS_1",
                          "has_audio": true,
                          "has_video": true,
                          "started_at": "2026-12-25T16:00:00Z",
                          "updated_at": "2026-12-25T16:01:00Z"
                        },
                        {
                          "stream_id": "str_whip_2",
                          "channel_id": "studio-a",
                          "room_name": "mumbo-studio-a",
                          "source": "whip",
                          "ingress_id": "IN_abc123",
                          "participant_identity": "whip-alice",
                          "owner_identity": "alice",
                          "title": "Alice Synth Live (OBS)",
                          "preset": "bypass",
                          "enable_transcoding": false,
                          "status": "buffering",
                          "has_stream_key": true,
                          "has_audio": true,
                          "has_video": true
                        }
                      ]
                    }
                    """.trimIndent(),
                ),
        )

        val response = client.listChannelLiveStreams(channelId = "studio-a", bearerToken = "test-join-token")
        val req = server.takeRequest()
        assertEquals("GET", req.method)
        assertEquals("/api/v1/channels/studio-a/live", req.path)
        assertEquals("Bearer test-join-token", req.getHeader("Authorization"))
        assertEquals("no-store", req.getHeader("Cache-Control"))

        assertEquals("studio-a", response.channelId)
        assertFalse(response.e2eeEnabled)
        assertTrue(response.whipAvailable)
        assertEquals(2, response.maxConcurrentStreams)
        assertEquals(2, response.activeCount)
        assertEquals(2, response.streams.size)
        assertEquals(LiveStreamSource.SCREEN_SHARE, response.streams[0].source)
        assertEquals(LiveStreamPreset.P1080_60, response.streams[0].preset)
        assertEquals(LiveStreamStatus.LIVE, response.streams[0].status)
        assertEquals("TR_VS_1", response.streams[0].trackSid)
        assertEquals(LiveStreamSource.WHIP, response.streams[1].source)
        assertEquals(LiveStreamPreset.BYPASS, response.streams[1].preset)
        assertEquals(LiveStreamStatus.BUFFERING, response.streams[1].status)
        assertEquals(false, response.streams[1].enableTranscoding)

        // Ensure sanitized models never serialize secret stream_key or whip_url fields.
        val reencoded = json.encodeToString(ChannelLiveResponse.serializer(), response)
        assertFalse(reencoded.contains("\"stream_key\""))
        assertFalse(reencoded.contains("\"whip_url\""))
    }

    @Test
    fun `createWhipIngress sends payload and redacts secret in toString`() = runTest {
        val secretKey = "whip_secret_example_do_not_log"
        val whipUrl = "https://whip.demo.local/w"
        server.enqueue(
            MockResponse()
                .setResponseCode(201)
                .addHeader("Cache-Control", "no-store")
                .addHeader("X-Content-Type-Options", "nosniff")
                .setBody(
                    """
                    {
                      "ingress_id": "IN_xyz789",
                      "channel_id": "studio-a",
                      "room_name": "mumbo-studio-a",
                      "participant_identity": "whip-alice",
                      "owner_identity": "alice",
                      "title": "Alice Synth Live",
                      "preset": "bypass",
                      "enable_transcoding": false,
                      "whip_url": "$whipUrl",
                      "stream_key": "$secretKey",
                      "has_stream_key": true,
                      "status": "pending",
                      "created_at": "2026-12-25T16:00:00Z",
                      "idle_expires_at": "2026-12-25T16:15:00Z"
                    }
                    """.trimIndent(),
                ),
        )

        val request = CreateWhipIngressRequest(
            title = "  Alice Synth Live  ",
            preset = LiveStreamPreset.BYPASS,
            password = "channel-password-secret",
        )
        assertFalse(request.toString().contains("channel-password-secret"))

        val response = client.createWhipIngress(
            channelId = "studio-a",
            bearerToken = "join-jwt-placeholder",
            request = request,
        )
        val recorded = server.takeRequest()
        assertEquals("POST", recorded.method)
        assertEquals("/api/v1/channels/studio-a/live/whip", recorded.path)
        assertEquals("Bearer join-jwt-placeholder", recorded.getHeader("Authorization"))
        val sentBody = recorded.body.readUtf8()
        assertTrue(sentBody.contains("\"title\":\"Alice Synth Live\""))
        assertTrue(sentBody.contains("\"preset\":\"bypass\""))

        assertEquals("IN_xyz789", response.ingressId)
        assertEquals(whipUrl, response.whipUrl)
        assertEquals(secretKey, response.streamKey)
        assertFalse(response.toString().contains(secretKey))
        assertFalse(response.toString().contains(whipUrl))
        assertTrue(response.toString().contains("<redacted>"))
    }

    @Test
    fun `deleteWhipIngress calls scoped DELETE endpoint`() = runTest {
        server.enqueue(
            MockResponse()
                .setResponseCode(200)
                .setBody(
                    """
                    {
                      "ingress_id": "IN_xyz789",
                      "channel_id": "studio-a",
                      "room_name": "mumbo-studio-a",
                      "deleted": true
                    }
                    """.trimIndent(),
                ),
        )

        val deleted = client.deleteWhipIngress(
            channelId = "studio-a",
            bearerToken = "join-jwt-placeholder",
            ingressId = "IN_xyz789",
        )
        val req = server.takeRequest()
        assertEquals("DELETE", req.method)
        assertEquals("/api/v1/channels/studio-a/live/whip/IN_xyz789", req.path)
        assertEquals("Bearer join-jwt-placeholder", req.getHeader("Authorization"))
        assertTrue(deleted.deleted)
        assertEquals("IN_xyz789", deleted.ingressId)
    }

    @Test
    fun `createWhipIngress maps 409 e2ee_ingress_forbidden and live_stream_limit_reached`() = runTest {
        server.enqueue(
            MockResponse()
                .setResponseCode(409)
                .setBody("""{"error":{"code":"e2ee_ingress_forbidden","message":"WHIP disabled on E2EE channel"}}"""),
        )
        try {
            client.createWhipIngress("e2ee-room", "token-1", CreateWhipIngressRequest())
            fail("Expected HttpError for e2ee_ingress_forbidden")
        } catch (err: MumboApiException.HttpError) {
            assertEquals(409, err.statusCode)
            assertEquals("e2ee_ingress_forbidden", err.code)
        }

        server.enqueue(
            MockResponse()
                .setResponseCode(409)
                .setBody("""{"error":{"code":"live_stream_limit_reached","message":"Limit reached"}}"""),
        )
        try {
            client.createWhipIngress("studio-a", "token-1", CreateWhipIngressRequest())
            fail("Expected HttpError for live_stream_limit_reached")
        } catch (err: MumboApiException.HttpError) {
            assertEquals(409, err.statusCode)
            assertEquals("live_stream_limit_reached", err.code)
        }
    }

    @Test
    fun `PublicEvent decodes live_stream_started updated and ended events`() {
        val types = listOf(
            PublicEvent.TYPE_LIVE_STREAM_STARTED,
            PublicEvent.TYPE_LIVE_STREAM_UPDATED,
            PublicEvent.TYPE_LIVE_STREAM_ENDED,
        )
        for ((index, eventType) in types.withIndex()) {
            val payload = """
                {
                  "id": ${index + 1},
                  "timestamp": "2026-12-25T16:00:00Z",
                  "type": "$eventType",
                  "channel_id": "studio-a",
                  "room_name": "mumbo-studio-a",
                  "identity": "bob",
                  "live_stream": {
                    "stream_id": "str_1",
                    "channel_id": "studio-a",
                    "room_name": "mumbo-studio-a",
                    "source": "screen_share",
                    "participant_identity": "bob",
                    "status": "${if (eventType == PublicEvent.TYPE_LIVE_STREAM_ENDED) "ending" else "live"}",
                    "has_audio": true,
                    "has_video": true
                  }
                }
            """.trimIndent()
            val event = json.decodeFromString(PublicEvent.serializer(), payload)
            assertEquals(eventType, event.type)
            assertNotNull(event.liveStream)
            assertEquals("str_1", event.liveStream?.streamId)
            assertEquals("bob", event.liveStream?.participantIdentity)
        }

        val nullStreamEvent = json.decodeFromString(
            PublicEvent.serializer(),
            """{"id":99,"timestamp":"2026-12-25T16:00:00Z","type":"live_stream_ended"}""",
        )
        assertNull(nullStreamEvent.liveStream)
    }

    @Test
    fun `createWhipIngress rejects title exceeding 128 code points`() = runTest {
        val tooLong = "a".repeat(CreateWhipIngressRequest.MAX_TITLE_CODE_POINTS + 1)
        try {
            client.createWhipIngress(
                channelId = "studio-a",
                bearerToken = "token-1",
                request = CreateWhipIngressRequest(title = tooLong),
            )
            fail("Expected IllegalArgumentException for oversized title")
        } catch (_: IllegalArgumentException) {
            // expected
        }
    }
}
