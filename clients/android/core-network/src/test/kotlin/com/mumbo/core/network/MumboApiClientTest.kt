package com.mumbo.core.network

import kotlinx.coroutines.test.runTest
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

class MumboApiClientTest {

    private lateinit var server: MockWebServer
    private lateinit var client: MumboApiClient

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
    fun `healthz returns ok status`() = runTest {
        server.enqueue(MockResponse().setResponseCode(200).setBody("""{"status":"ok"}"""))

        val health = client.healthz()
        assertEquals("ok", health.status)
        val req = server.takeRequest()
        assertEquals("GET", req.method)
        assertEquals("/healthz", req.path)
    }

    @Test
    fun `getServerInfo parses openapi schema and ignores unknown fields`() = runTest {
        server.enqueue(
            MockResponse().setResponseCode(200).setBody(
                """
                {
                  "name": "Mumbo",
                  "version": "0.1.0",
                  "protocol_version": "1",
                  "livekit_url": "ws://localhost:7880",
                  "root_channel_id": "root",
                  "channel_count": 3,
                  "mcp_endpoint": "/mcp",
                  "future_field": true
                }
                """.trimIndent(),
            ),
        )

        val info = client.getServerInfo()
        assertEquals("Mumbo", info.name)
        assertEquals("ws://localhost:7880", info.livekitUrl)
        assertEquals("root", info.rootChannelId)
        assertEquals(3, info.channelCount)
        assertEquals("/mcp", info.mcpEndpoint)
    }

    @Test
    fun `listChannels decodes nullable parent_id`() = runTest {
        server.enqueue(
            MockResponse().setResponseCode(200).setBody(
                """
                {
                  "channels": [
                    {
                      "id": "root",
                      "parent_id": null,
                      "name": "Root",
                      "description": "Default root channel",
                      "position": 0,
                      "max_users": 0,
                      "room_name": "mumbo-root",
                      "created_at": "2026-12-24T12:00:00Z"
                    },
                    {
                      "id": "general",
                      "parent_id": "root",
                      "name": "General",
                      "description": "",
                      "position": 1,
                      "max_users": 10,
                      "room_name": "mumbo-general",
                      "created_at": "2026-12-24T12:01:00Z"
                    }
                  ]
                }
                """.trimIndent(),
            ),
        )

        val channels = client.listChannels()
        assertEquals(2, channels.size)
        assertNull(channels[0].parentId)
        assertEquals("root", channels[1].parentId)
        assertEquals(10, channels[1].maxUsers)
    }

    @Test
    fun `createChannel sends JSON payload and parses created channel`() = runTest {
        server.enqueue(
            MockResponse().setResponseCode(201).setBody(
                """
                {
                  "id": "lobby",
                  "parent_id": "root",
                  "name": "Lobby",
                  "description": "Hangout",
                  "position": 2,
                  "max_users": 5,
                  "room_name": "mumbo-lobby",
                  "created_at": "2026-12-24T12:05:00Z"
                }
                """.trimIndent(),
            ),
        )

        val created = client.createChannel(
            CreateChannelRequest(
                parentId = "root",
                name = "Lobby",
                description = "Hangout",
                position = 2,
                maxUsers = 5,
            ),
        )
        assertEquals("lobby", created.id)
        val req = server.takeRequest()
        assertEquals("POST", req.method)
        assertEquals("/api/v1/channels", req.path)
        assertTrue(req.getHeader("Content-Type")?.startsWith("application/json") == true)
        val body = req.body.readUtf8()
        assertTrue(body.contains(""""parent_id":"root""""))
        assertTrue(body.contains(""""name":"Lobby""""))
        assertTrue(body.contains(""""max_users":5"""))
    }

    @Test
    fun `deleteChannel encodes path segment and handles 204`() = runTest {
        server.enqueue(MockResponse().setResponseCode(204))

        client.deleteChannel("chan/with space")
        val req = server.takeRequest()
        assertEquals("DELETE", req.method)
        assertEquals("/api/v1/channels/chan%2Fwith%20space", req.path)
    }

    @Test
    fun `createChannelToken returns join token and redacts jwt in toString`() = runTest {
        server.enqueue(
            MockResponse().setResponseCode(200).setBody(
                """
                {
                  "url": "ws://localhost:7880",
                  "token": "eyJhbGciOiJIUzI1NiJ9.supersecret.signature",
                  "channel_id": "general",
                  "room_name": "mumbo-general",
                  "identity": "alice",
                  "display_name": "Alice",
                  "expires_at": "2026-12-24T13:00:00Z"
                }
                """.trimIndent(),
            ),
        )

        val token = client.createChannelToken(
            channelId = "general",
            request = CreateTokenRequest(identity = "alice", displayName = "Alice"),
        )
        assertEquals("mumbo-general", token.roomName)
        assertEquals("eyJhbGciOiJIUzI1NiJ9.supersecret.signature", token.token)
        assertFalse(token.toString().contains("supersecret"))
        assertTrue(token.toString().contains("<redacted>"))

        val req = server.takeRequest()
        assertEquals("POST", req.method)
        assertEquals("/api/v1/channels/general/token", req.path)
    }

    @Test
    fun `listPresence handles empty array`() = runTest {
        server.enqueue(MockResponse().setResponseCode(200).setBody("""{"participants":[]}"""))
        val participants = client.listPresence()
        assertTrue(participants.isEmpty())
    }

    @Test
    fun `http error decodes openapi error envelope`() = runTest {
        server.enqueue(
            MockResponse().setResponseCode(409).setBody(
                """{"error":{"code":"channel_full","message":"Channel is at capacity"}}""",
            ),
        )

        try {
            client.createChannelToken("general", CreateTokenRequest(identity = "bob"))
            fail("Expected HttpError")
        } catch (err: MumboApiException.HttpError) {
            assertEquals(409, err.statusCode)
            assertEquals("channel_full", err.code)
            assertEquals("Channel is at capacity", err.detailMessage)
        }
    }

    @Test
    fun `http error falls back when body is plain text`() = runTest {
        server.enqueue(MockResponse().setResponseCode(502).setBody("Bad Gateway"))

        try {
            client.getServerInfo()
            fail("Expected HttpError")
        } catch (err: MumboApiException.HttpError) {
            assertEquals(502, err.statusCode)
            assertEquals("http_error", err.code)
            assertEquals("Bad Gateway", err.detailMessage)
        }
    }

    @Test(expected = MumboApiException.InvalidUrl::class)
    fun `invalid baseUrl throws InvalidUrl`() {
        MumboApiClient(baseUrl = "not a url")
    }
}
