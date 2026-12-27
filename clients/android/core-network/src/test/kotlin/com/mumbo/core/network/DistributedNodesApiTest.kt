package com.mumbo.core.network

import kotlinx.coroutines.test.runTest
import kotlinx.serialization.json.Json
import okhttp3.mockwebserver.MockResponse
import okhttp3.mockwebserver.MockWebServer
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Assert.fail
import org.junit.Before
import org.junit.Test

class DistributedNodesApiTest {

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
    fun `legacy single-node responses decode cleanly with safe defaults`() {
        val channel = json.decodeFromString(
            Channel.serializer(),
            """
            {
              "id": "general",
              "parent_id": "root",
              "name": "General",
              "room_name": "mumbo-general",
              "created_at": "2026-12-27T00:00:00Z"
            }
            """.trimIndent(),
        )
        assertNull(channel.normalizedVoiceNodeId)
        assertNull(channel.normalizedStreamNodeId)
        assertFalse(channel.isExplicitlySplitConfigured)

        val joinToken = json.decodeFromString(
            JoinTokenResponse.serializer(),
            """
            {
              "url": "wss://voice.example.invalid:7880",
              "token": "eyJhbGciOiJIUzI1NiJ9.eyJzdWIiOiJhbGljZSJ9.sig123",
              "channel_id": "general",
              "room_name": "mumbo-general",
              "identity": "alice",
              "display_name": "Alice",
              "expires_at": "2026-12-27T01:00:00Z"
            }
            """.trimIndent(),
        )
        assertFalse(joinToken.isStreamSplit)
        assertNull(joinToken.effectiveLiveRoomName)
        assertNull(joinToken.splitBadgeLabel)

        val live = json.decodeFromString(
            ChannelLiveResponse.serializer(),
            """
            {
              "channel_id": "general",
              "room_name": "mumbo-general"
            }
            """.trimIndent(),
        )
        assertFalse(live.streamSplit)
        assertNull(live.splitBadgeLabel)
    }

    @Test
    fun `split-node JoinTokenResponse and LiveStreamTokenResponse decode and redact JWTs`() = runTest {
        val fakeJwt = "eyJhbGciOiJIUzI1NiIsInR5cCI6IkpXVCJ9.eyJzdWIiOiJhbGljZSJ9.super_secret_sig"
        val joinToken = json.decodeFromString(
            JoinTokenResponse.serializer(),
            """
            {
              "url": "wss://voice-us.example.invalid:7880?access_token=should_strip",
              "token": "$fakeJwt",
              "channel_id": "stage",
              "room_name": "mumbo-stage",
              "identity": "alice",
              "display_name": "Alice",
              "expires_at": "2026-12-27T01:00:00Z",
              "voice_node_id": "us-west-1",
              "voice_node_region": "us-west",
              "stream_node_id": "eu-central-1",
              "stream_node_region": "eu-central",
              "stream_split": true,
              "live_room_name": "mumbo-live-stage"
            }
            """.trimIndent(),
        )
        assertTrue(joinToken.isStreamSplit)
        assertEquals("us-west-1", joinToken.voiceNodeId)
        assertEquals("eu-central-1", joinToken.streamNodeId)
        assertEquals("mumbo-live-stage", joinToken.effectiveLiveRoomName)
        assertEquals("Stream · eu-central", joinToken.splitBadgeLabel)
        assertFalse(joinToken.toString().contains(fakeJwt))
        assertFalse(joinToken.toString().contains("should_strip"))
        assertTrue(joinToken.toString().contains("<redacted>"))

        server.enqueue(
            MockResponse()
                .setResponseCode(200)
                .addHeader("Cache-Control", "no-store")
                .setBody(
                    """
                    {
                      "url": "wss://egress-eu.example.invalid:7880?token=leak_me",
                      "token": "$fakeJwt",
                      "channel_id": "stage",
                      "room_name": "mumbo-live-stage",
                      "stream_node_id": "eu-central-1",
                      "stream_node_region": "eu-central",
                      "role": "broadcaster",
                      "identity": "alice",
                      "display_name": "Alice",
                      "expires_at": "2026-12-27T01:00:00Z",
                      "token_ttl_seconds": 3600
                    }
                    """.trimIndent(),
                ),
        )

        val liveToken = client.requestLiveStreamToken(
            channelId = "stage",
            bearerToken = "voice-bearer-token-1",
            request = LiveStreamTokenRequest(role = LiveStreamTokenRole.BROADCASTER),
        )
        val req = server.takeRequest()
        assertEquals("POST", req.method)
        assertEquals("/api/v1/channels/stage/live/token", req.path)
        assertEquals("Bearer voice-bearer-token-1", req.getHeader("Authorization"))
        assertEquals("no-store", req.getHeader("Cache-Control"))
        assertTrue(req.body.readUtf8().contains("\"role\":\"broadcaster\""))

        assertEquals(LiveStreamTokenRole.BROADCASTER, liveToken.role)
        assertEquals("eu-central-1", liveToken.streamNodeId)
        assertEquals("Stream · eu-central", liveToken.splitBadgeLabel)
        assertFalse(liveToken.toString().contains(fakeJwt))
        assertFalse(liveToken.toString().contains("leak_me"))
    }

    @Test
    fun `requestLiveStreamToken exposes isStreamNotSplit on 409 stream_not_split`() = runTest {
        server.enqueue(
            MockResponse()
                .setResponseCode(409)
                .setBody("""{"error":{"code":"stream_not_split","message":"channel shares one node"}}"""),
        )
        try {
            client.requestLiveStreamToken(
                channelId = "general",
                bearerToken = "voice-bearer-token",
            )
            fail("Expected HttpError for 409 stream_not_split")
        } catch (err: MumboApiException.HttpError) {
            assertEquals(409, err.statusCode)
            assertEquals("stream_not_split", err.code)
            assertTrue(err.isStreamNotSplit)
        }
    }

    @Test
    fun `listMediaNodes decodes redacted nodes and omits secret fields`() = runTest {
        server.enqueue(
            MockResponse()
                .setResponseCode(200)
                .setBody(
                    """
                    {
                      "items": [
                        {
                          "id": "us-west-1",
                          "name": "US West Voice",
                          "region": "us-west",
                          "ws_url": "wss://voice-us.example.invalid:7880?k=v",
                          "capabilities": ["voice"],
                          "enabled": true,
                          "is_default": true,
                          "health_status": "healthy",
                          "voice_channel_count": 4,
                          "stream_channel_count": 0
                        },
                        {
                          "id": "eu-central-1",
                          "name": "EU Central Egress",
                          "region": "eu-central",
                          "ws_url": "wss://egress-eu.example.invalid:7880",
                          "capabilities": ["stream"],
                          "enabled": true,
                          "is_default": false,
                          "health_status": "degraded",
                          "voice_channel_count": 0,
                          "stream_channel_count": 2
                        }
                      ]
                    }
                    """.trimIndent(),
                ),
        )
        val nodes = client.listMediaNodes(adminBearerToken = "admin-token-placeholder")
        val req = server.takeRequest()
        assertEquals("GET", req.method)
        assertEquals("/api/v1/admin/nodes", req.path)
        assertEquals("Bearer admin-token-placeholder", req.getHeader("Authorization"))
        assertEquals(2, nodes.size)
        assertTrue(nodes[0].supports(MediaNodeCapability.VOICE))
        assertFalse(nodes[0].supports(MediaNodeCapability.STREAM))
        assertEquals(MediaNodeHealthStatus.HEALTHY, nodes[0].healthStatus)
        assertEquals("US West Voice · us-west", nodes[0].displayLabel)
        assertFalse(nodes[0].toString().contains("k=v"))
        assertEquals(MediaNodeHealthStatus.DEGRADED, nodes[1].healthStatus)
    }

    @Test
    fun `updateChannel uses admin route when adminBearerToken provided`() = runTest {
        server.enqueue(
            MockResponse()
                .setResponseCode(200)
                .setBody(
                    """
                    {
                      "id": "stage",
                      "parent_id": "root",
                      "name": "Stage",
                      "room_name": "mumbo-stage",
                      "created_at": "2026-12-27T00:00:00Z",
                      "voice_node_id": "us-west-1",
                      "stream_node_id": "eu-central-1"
                    }
                    """.trimIndent(),
                ),
        )
        val updated = client.updateChannel(
            id = "stage",
            request = UpdateChannelRequest(
                voiceNodeId = "us-west-1",
                streamNodeId = "eu-central-1",
            ),
            adminBearerToken = "admin-tok",
        )
        val req = server.takeRequest()
        assertEquals("PATCH", req.method)
        assertEquals("/api/v1/admin/channels/stage", req.path)
        assertEquals("Bearer admin-tok", req.getHeader("Authorization"))
        val body = req.body.readUtf8()
        assertTrue(body.contains("\"voice_node_id\":\"us-west-1\""))
        assertTrue(body.contains("\"stream_node_id\":\"eu-central-1\""))
        assertTrue(updated.isExplicitlySplitConfigured)
    }

    @Test
    fun `redactMediaNodeUrl and redactSensitiveMediaText scrub userinfo query and JWTs`() {
        assertEquals(
            "wss://node.example.invalid:7880/rtc",
            redactMediaNodeUrl("wss://user:pass@node.example.invalid:7880/rtc?token=abc#frag"),
        )
        val jwt = "eyJhbGciOiJIUzI1NiJ9.eyJzdWIiOiJ1c2VyMSJ9.signature999"
        val cleaned = redactSensitiveMediaText(
            "Failed connecting wss://egress.example.invalid/rtc?access_token=xyz with $jwt",
        )
        assertFalse(cleaned.contains("access_token=xyz"))
        assertFalse(cleaned.contains(jwt))
        assertTrue(cleaned.contains("<redacted>"))
    }
}
