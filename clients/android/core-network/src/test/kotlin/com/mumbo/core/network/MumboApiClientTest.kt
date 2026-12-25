package com.mumbo.core.network

import kotlinx.serialization.descriptors.elementNames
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

    @Test
    fun `listChannels optional bearer header parses unread_count and omits identity spoofing headers`() = runTest {
        val token = "eyJhbGciOiJIUzI1NiJ9.chan.sig"
        server.enqueue(
            MockResponse().setResponseCode(200).setBody(
                """
                {
                  "channels": [
                    {
                      "id": "lobby",
                      "parent_id": "root",
                      "name": "Lobby",
                      "room_name": "mumbo-lobby",
                      "created_at": "2026-12-25T12:00:00Z",
                      "unread_count": 7,
                      "last_read_message_id": "msg_12"
                    }
                  ]
                }
                """.trimIndent(),
            ),
        )

        val channels = client.listChannels(bearerToken = token)
        assertEquals(1, channels.size)
        assertEquals(7, channels[0].unreadCount)
        assertEquals("msg_12", channels[0].lastReadMessageId)

        val req = server.takeRequest()
        assertEquals("Bearer $token", req.getHeader("Authorization"))
        assertNull(req.getHeader("X-Mumbo-Identity"))
        assertNull(req.requestUrl?.queryParameter("identity"))
    }

    @Test
    fun `channel and direct read cursor endpoints match server contract and omit peer unread_count`() = runTest {
        val token = "eyJhbGciOiJIUzI1NiJ9.receipt.sig"
        // 1. GET /api/v1/channels/{id}/read-cursor
        server.enqueue(
            MockResponse().setResponseCode(200).setBody(
                """{"identity":"maya","channel_id":"lobby","last_read_message_id":"msg_5","last_read_seq":5,"unread_count":2,"updated_at":"2026-12-25T12:01:00Z"}""",
            ),
        )
        val channelCursor = client.getChannelReadCursor("lobby", token)
        assertEquals(5L, channelCursor.lastReadSeq)
        assertEquals(2, channelCursor.unreadCount)
        val req1 = server.takeRequest()
        assertEquals("GET", req1.method)
        assertEquals("/api/v1/channels/lobby/read-cursor", req1.path)
        assertEquals("no-store", req1.getHeader("Cache-Control"))
        assertEquals("Bearer $token", req1.getHeader("Authorization"))

        // 2. PUT /api/v1/channels/{id}/read-cursor
        server.enqueue(
            MockResponse().setResponseCode(200).setBody(
                """{"identity":"maya","channel_id":"lobby","last_read_message_id":"msg_7","last_read_seq":7,"unread_count":0,"updated_at":"2026-12-25T12:02:00Z"}""",
            ),
        )
        val updated = client.putChannelReadCursor(
            "lobby",
            SetReadCursorRequest(lastReadMessageId = "msg_7"),
            token,
        )
        assertEquals("msg_7", updated.lastReadMessageId)
        assertEquals(0, updated.unreadCount)
        val req2 = server.takeRequest()
        assertEquals("PUT", req2.method)
        assertEquals("/api/v1/channels/lobby/read-cursor", req2.path)
        assertTrue(req2.body.readUtf8().contains(""""last_read_message_id":"msg_7""""))

        // 3. GET /api/v1/channels/{id}/read-cursors
        server.enqueue(
            MockResponse().setResponseCode(200).setBody(
                """{"channel_id":"lobby","read_cursors":[{"identity":"alex","channel_id":"lobby","last_read_message_id":"msg_7","last_read_seq":7,"unread_count":0,"updated_at":"2026-12-25T12:03:00Z"}],"total_readers":1}""",
            ),
        )
        val readers = client.getChannelReadCursors("lobby", token)
        assertEquals(1, readers.totalReaders)
        assertEquals("alex", readers.readCursors.single().identity)
        val req3 = server.takeRequest()
        assertEquals("GET", req3.method)
        assertEquals("/api/v1/channels/lobby/read-cursors", req3.path)

        // 4. GET /api/v1/direct-messages/{identity}
        server.enqueue(
            MockResponse().setResponseCode(200).setBody(
                """{"messages":[{"id":"dm_3","seq":3,"scope":"direct","sender_identity":"alex","sender_display_name":"Alex","recipient_identity":"maya","body":"Hi","created_at":"2026-12-25T12:04:00Z"}],"has_more":false,"self_cursor":{"identity":"maya","peer_identity":"alex","last_read_message_id":"dm_2","last_read_seq":2,"unread_count":1,"updated_at":"2026-12-25T12:04:00Z"},"peer_cursor":{"identity":"alex","last_read_message_id":"dm_1","last_read_seq":1,"updated_at":"2026-12-25T12:03:00Z"}}""",
            ),
        )
        val dms = client.listDirectMessages(peerIdentity = "alex", limit = 25, bearerToken = token)
        assertEquals(1, dms.messages.size)
        assertEquals(1, dms.selfCursor?.unreadCount)
        assertEquals("dm_1", dms.peerCursor?.lastReadMessageId)
        assertTrue(dms.toString().contains("<redacted>"))
        val req4 = server.takeRequest()
        assertEquals("/api/v1/direct-messages/alex?limit=25", req4.path)
        assertEquals("no-store", req4.getHeader("Cache-Control"))

        // 5. GET & PUT /api/v1/direct-messages/{identity}/read-cursor
        server.enqueue(
            MockResponse().setResponseCode(200).setBody(
                """{"peer_identity":"alex","self_cursor":{"identity":"maya","peer_identity":"alex","last_read_message_id":"dm_3","last_read_seq":3,"unread_count":0},"peer_cursor":{"identity":"alex","last_read_message_id":"dm_3","last_read_seq":3}}""",
            ),
        )
        val dmCursor = client.putDirectReadCursor(
            "alex",
            SetReadCursorRequest(lastReadMessageId = "dm_3"),
            token,
        )
        assertEquals(0, dmCursor.selfCursor.unreadCount)
        assertEquals("dm_3", dmCursor.peerCursor?.lastReadMessageId)
        assertTrue(dmCursor.toString().contains("<redacted>"))
        val req5 = server.takeRequest()
        assertEquals("PUT", req5.method)
        assertEquals("/api/v1/direct-messages/alex/read-cursor", req5.path)
        assertEquals("no-store", req5.getHeader("Cache-Control"))

        // Verify PeerReadReceipt and ReadCursorUpdatedPayload schemas have NO unread_count field.
        assertFalse(PeerReadReceipt.serializer().descriptor.elementNames.contains("unread_count"))
        assertFalse(ReadCursorUpdatedPayload.serializer().descriptor.elementNames.contains("unread_count"))
    }
}
