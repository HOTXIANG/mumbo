package com.mumbo.core.network

import kotlinx.serialization.descriptors.elementNames
import kotlinx.coroutines.test.runTest
import okhttp3.Cookie
import okhttp3.CookieJar
import okhttp3.HttpUrl
import okhttp3.OkHttpClient
import okhttp3.mockwebserver.MockResponse
import okhttp3.mockwebserver.MockWebServer
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertSame
import org.junit.Assert.assertTrue
import org.junit.Assert.fail
import org.junit.Before
import org.junit.Test
import java.util.concurrent.TimeUnit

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
    fun `getPublicStatus sends unauthenticated no-store request and parses counts`() = runTest {
        server.enqueue(
            MockResponse().setResponseCode(200).setBody(
                """
                {
                  "status": "ok",
                  "version": "0.1.0",
                  "channel_count": 3,
                  "active_users": 4,
                  "max_users": 16,
                  "allow_anonymous": true,
                  "server_loopback_enabled": true,
                  "server_time": "2026-12-28T09:00:00Z",
                  "future_field": "ignored"
                }
                """.trimIndent(),
            ),
        )

        val status = client.getPublicStatus()
        assertEquals("ok", status.status)
        assertEquals("0.1.0", status.version)
        assertEquals(3, status.channelCount)
        assertEquals(4, status.activeUsers)
        assertEquals(16, status.maxUsers)
        assertTrue(status.allowAnonymous)
        assertEquals(true, status.serverLoopbackEnabled)
        assertEquals("2026-12-28T09:00:00Z", status.serverTime)

        val req = server.takeRequest()
        assertEquals("GET", req.method)
        assertEquals("/api/v1/status", req.path)
        assertEquals("no-store", req.getHeader("Cache-Control"))
        assertNull(req.getHeader("Authorization"))
    }

    @Test
    fun `getPublicStatus distinguishes zero active_users from omitted active_users`() = runTest {
        server.enqueue(
            MockResponse().setResponseCode(200).setBody(
                """
                {
                  "status": "ok",
                  "version": "0.1.0",
                  "channel_count": 1,
                  "active_users": 0,
                  "max_users": 0,
                  "allow_anonymous": true,
                  "server_time": "2026-12-28T09:00:00Z"
                }
                """.trimIndent(),
            ),
        )
        server.enqueue(
            MockResponse().setResponseCode(200).setBody(
                """
                {
                  "status": "ok",
                  "version": "0.1.0",
                  "channel_count": 1,
                  "allow_anonymous": true,
                  "server_time": "2026-12-28T09:00:01Z"
                }
                """.trimIndent(),
            ),
        )

        val zeroStatus = client.getPublicStatus()
        assertEquals(0, zeroStatus.activeUsers)
        assertEquals(0, zeroStatus.maxUsers)

        val omittedStatus = client.getPublicStatus()
        assertNull(omittedStatus.activeUsers)
        assertNull(omittedStatus.maxUsers)
    }

    @Test
    fun `getPublicStatus falls back to healthz on HTTP 404 without fabricating zero`() = runTest {
        server.enqueue(
            MockResponse().setResponseCode(404).setBody(
                """{"error":{"code":"not_found","message":"Not found"}}""",
            ),
        )
        server.enqueue(MockResponse().setResponseCode(200).setBody("""{"status":"ok"}"""))

        val status = client.getPublicStatus()
        assertEquals("ok", status.status)
        assertNull(status.activeUsers)
        assertNull(status.maxUsers)

        val statusReq = server.takeRequest()
        assertEquals("GET", statusReq.method)
        assertEquals("/api/v1/status", statusReq.path)
        assertEquals("no-store", statusReq.getHeader("Cache-Control"))
        assertNull(statusReq.getHeader("Authorization"))

        val healthReq = server.takeRequest()
        assertEquals("GET", healthReq.method)
        assertEquals("/healthz", healthReq.path)
        assertEquals("no-cache", healthReq.getHeader("Cache-Control"))
        assertNull(healthReq.getHeader("Authorization"))
        assertNull(healthReq.getHeader("Cookie"))
    }

    @Test
    fun `sharedHttpClient and healthzClient reuse pooled dispatcher and connection pool`() {
        val shared = MumboApiClient.sharedHttpClient()
        val sharedAgain = MumboApiClient.sharedHttpClient()
        assertSame(shared, sharedAgain)

        val apiA = MumboApiClient(baseUrl = server.url("/").toString(), client = shared)
        val apiB = MumboApiClient(baseUrl = server.url("/alt").toString(), client = shared)
        assertSame(apiA.healthzClient, apiB.healthzClient)
        assertSame(shared.connectionPool, apiA.healthzClient.connectionPool)
        assertSame(shared.dispatcher, apiA.healthzClient.dispatcher)
        assertEquals(MumboApiClient.HEALTHZ_PROBE_TIMEOUT_MS.toInt(), apiA.healthzClient.callTimeoutMillis)
        assertSame(CookieJar.NO_COOKIES, apiA.healthzClient.cookieJar)

        val customPoolClient = OkHttpClient.Builder().build()
        val customApi = MumboApiClient(baseUrl = server.url("/").toString(), client = customPoolClient)
        assertSame(customPoolClient.connectionPool, customApi.healthzClient.connectionPool)
        assertSame(customPoolClient.dispatcher, customApi.healthzClient.dispatcher)
        assertEquals(MumboApiClient.HEALTHZ_PROBE_TIMEOUT_MS.toInt(), customApi.healthzClient.callTimeoutMillis)
        assertSame(CookieJar.NO_COOKIES, customApi.healthzClient.cookieJar)
    }

    @Test
    fun `healthzProbe forces network sends no auth or cookies and enforces bounded timeout`() = runTest {
        val cookieClient = OkHttpClient.Builder()
            .cookieJar(object : CookieJar {
                override fun saveFromResponse(url: HttpUrl, cookies: List<Cookie>) = Unit
                override fun loadForRequest(url: HttpUrl): List<Cookie> = listOf(
                    Cookie.Builder()
                        .name("session")
                        .value("secret-cookie")
                        .domain(url.host)
                        .build(),
                )
            })
            .build()
        val probingClient = MumboApiClient(baseUrl = server.url("/").toString(), client = cookieClient)

        server.enqueue(MockResponse().setResponseCode(200).setBody("""{"status":"ok"}"""))
        val health = probingClient.healthzProbe()
        assertEquals("ok", health.status)

        val req = server.takeRequest()
        assertEquals("GET", req.method)
        assertEquals("/healthz", req.path)
        assertEquals("no-cache", req.getHeader("Cache-Control"))
        assertEquals("application/json", req.getHeader("Accept"))
        assertNull(req.getHeader("Authorization"))
        assertNull(req.getHeader("Cookie"))

        server.enqueue(
            MockResponse()
                .setResponseCode(200)
                .setHeadersDelay(600, TimeUnit.MILLISECONDS)
                .setBody("""{"status":"ok"}"""),
        )
        try {
            probingClient.healthzProbe(timeoutMs = 100L)
            fail("Expected timeout NetworkError")
        } catch (_: MumboApiException.NetworkError) {
            // Expected bounded call timeout failure.
        }
    }

    @Test
    fun `getPublicStatus propagates HTTP 429 without fallback or retry`() = runTest {
        server.enqueue(
            MockResponse()
                .setResponseCode(429)
                .setHeader("Retry-After", "30")
                .setBody("""{"error":{"code":"rate_limited","message":"Too many requests"}}"""),
        )

        try {
            client.getPublicStatus()
            fail("Expected MumboApiException.HttpError for HTTP 429")
        } catch (err: MumboApiException.HttpError) {
            assertEquals(429, err.statusCode)
            assertEquals("rate_limited", err.code)
        }
        assertEquals(1, server.requestCount)
    }

    @Test
    fun `MumboControlPlaneClient default getPublicStatus delegates to healthz with null counts`() = runTest {
        val fake = object : MumboControlPlaneClient {
            override suspend fun healthz(): HealthResponse = HealthResponse("ok")
            override suspend fun getServerInfo(): ServerInfo = throw UnsupportedOperationException()
            override suspend fun listChannels(): List<Channel> = emptyList()
            override suspend fun createChannel(request: CreateChannelRequest): Channel = throw UnsupportedOperationException()
            override suspend fun deleteChannel(id: String) = Unit
            override suspend fun createChannelToken(channelId: String, request: CreateTokenRequest): JoinTokenResponse =
                throw UnsupportedOperationException()
            override suspend fun listPresence(): List<PresenceParticipant> = emptyList()
        }

        val status = fake.getPublicStatus()
        assertEquals("ok", status.status)
        assertNull(status.activeUsers)
        assertNull(status.maxUsers)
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

    @Test
    fun `read cursor DTOs decode optional profile metadata and stay backward compatible`() {
        val json = MumboApiClient.defaultJson()

        val legacyCursor = json.decodeFromString(
            ReadCursorDto.serializer(),
            """{"identity":"alex","channel_id":"lobby","last_read_message_id":"msg_1","last_read_seq":1,"unread_count":0,"updated_at":""}""",
        )
        assertEquals(null, legacyCursor.displayName)
        assertEquals(null, legacyCursor.hasAvatar)
        assertEquals(null, legacyCursor.avatarEtag)

        val enrichedCursor = json.decodeFromString(
            ReadCursorDto.serializer(),
            """{"identity":"alex","channel_id":"lobby","last_read_message_id":"msg_2","last_read_seq":2,"unread_count":0,"updated_at":"","display_name":"Alex Chen","has_avatar":true,"avatar_etag":"abc123"}""",
        )
        assertEquals("Alex Chen", enrichedCursor.displayName)
        assertEquals(true, enrichedCursor.hasAvatar)
        assertEquals("abc123", enrichedCursor.avatarEtag)

        val enrichedPeer = json.decodeFromString(
            PeerReadReceipt.serializer(),
            """{"identity":"alex","last_read_message_id":"dm_2","last_read_seq":2,"display_name":"Alex Chen","has_avatar":true,"avatar_etag":"def456"}""",
        )
        assertEquals("Alex Chen", enrichedPeer.displayName)
        assertEquals(true, enrichedPeer.hasAvatar)
        assertEquals("def456", enrichedPeer.avatarEtag)
        assertEquals("PeerReadReceipt(<redacted>)", enrichedPeer.toString())

        val enrichedDmEvent = json.decodeFromString(
            ReadCursorUpdatedPayload.serializer(),
            """{"scope":"direct","identity":"alex","peer_identity":"maya","last_read_message_id":"dm_2","last_read_seq":2,"updated_at":"","display_name":"Alex Chen","has_avatar":false,"avatar_etag":"should-be-ignored"}""",
        )
        assertEquals("Alex Chen", enrichedDmEvent.displayName)
        assertEquals(false, enrichedDmEvent.hasAvatar)
        assertEquals("ReadCursorUpdatedPayload(scope=direct, <redacted>)", enrichedDmEvent.toString())
        assertFalse(PeerReadReceipt.serializer().descriptor.elementNames.contains("unread_count"))
        assertFalse(ReadCursorUpdatedPayload.serializer().descriptor.elementNames.contains("unread_count"))
    }

    @Test
    fun `EffectivePermissions move defaults to false when omitted`() = runTest {
        server.enqueue(
            MockResponse().setResponseCode(200).setBody(
                """
                {
                  "channels": [
                    {
                      "id": "legacy",
                      "parent_id": null,
                      "name": "Legacy",
                      "position": 0,
                      "max_users": 0,
                      "room_name": "mumbo-legacy",
                      "created_at": "2026-12-25T12:00:00Z",
                      "my_permissions": {
                        "traverse": true,
                        "enter": true,
                        "speak": true,
                        "text_message": true,
                        "screen_share": false,
                        "screen_share_audio": false,
                        "camera": false,
                        "write_acl": false
                      }
                    },
                    {
                      "id": "ops",
                      "parent_id": "legacy",
                      "name": "Ops",
                      "position": 1,
                      "max_users": 8,
                      "has_password": true,
                      "room_name": "mumbo-ops",
                      "created_at": "2026-12-25T12:01:00Z",
                      "my_permissions": {
                        "traverse": true,
                        "enter": true,
                        "speak": true,
                        "text_message": true,
                        "screen_share": true,
                        "screen_share_audio": false,
                        "camera": false,
                        "write_acl": false,
                        "move": true
                      }
                    }
                  ]
                }
                """.trimIndent(),
            ),
        )

        val channels = client.listChannels()
        assertEquals(2, channels.size)
        assertFalse(channels[0].hasPassword)
        assertEquals(false, channels[0].myPermissions?.move)
        assertTrue(channels[1].hasPassword)
        assertEquals(true, channels[1].myPermissions?.move)
    }

    @Test
    fun `moveChannelParticipant sends header-only bearer auth and decodes sfu_move and rpc_switch`() = runTest {
        val joinJwt = "eyJhbGciOiJIUzI1NiJ9.eyJzdWIiOiJtYXlhIn0.signaturevalue123"
        val secretPassword = "top-secret-room-password-xyz"

        server.enqueue(
            MockResponse().setResponseCode(200).setBody(
                """
                {
                  "room_name": "mumbo-lobby",
                  "identity": "alex",
                  "action": "move",
                  "reason": "rebalance",
                  "ok": true,
                  "target_channel_id": "ops",
                  "destination_room": "mumbo-ops",
                  "move_mode": "sfu_move"
                }
                """.trimIndent(),
            ),
        )

        val moveReq = MoveChannelParticipantRequest(
            targetChannelId = "ops",
            reason = "  rebalance  ",
            password = secretPassword,
        )
        assertFalse(moveReq.toString().contains(secretPassword))
        assertTrue(moveReq.toString().contains("<redacted>"))

        val resp1 = client.moveChannelParticipant(
            sourceChannelId = "lobby",
            identity = "alex",
            request = moveReq,
            joinJwt = joinJwt,
        )
        assertTrue(resp1.ok)
        assertEquals("move", resp1.action)
        assertEquals("sfu_move", resp1.moveMode)
        assertEquals("ops", resp1.targetChannelId)
        assertEquals("mumbo-ops", resp1.destinationRoom)

        val http1 = server.takeRequest()
        assertEquals("POST", http1.method)
        assertEquals("/api/v1/channels/lobby/participants/alex/move", http1.path)
        assertFalse(http1.path!!.contains("?"))
        assertEquals("Bearer $joinJwt", http1.getHeader("Authorization"))
        assertNull(http1.getHeader("X-Mumbo-Identity"))
        assertEquals("no-store", http1.getHeader("Cache-Control"))
        val body1 = http1.body.readUtf8()
        assertTrue(body1.contains(""""target_channel_id":"ops""""))
        assertTrue(body1.contains(""""reason":"rebalance""""))
        assertTrue(body1.contains(""""password":"$secretPassword""""))
        assertFalse(body1.contains(""""identity":"""))

        server.enqueue(
            MockResponse().setResponseCode(200).setBody(
                """
                {
                  "room_name": "mumbo-lobby",
                  "identity": "alex",
                  "action": "move",
                  "ok": true,
                  "target_channel_id": "stage",
                  "destination_room": "mumbo-stage",
                  "move_mode": "rpc_switch",
                  "request_id": "req-42"
                }
                """.trimIndent(),
            ),
        )
        val resp2 = client.moveChannelParticipant(
            sourceChannelId = "lobby",
            identity = "alex",
            request = MoveChannelParticipantRequest(targetChannelId = "stage"),
            joinJwt = joinJwt,
        )
        assertEquals("rpc_switch", resp2.moveMode)
        assertEquals("req-42", resp2.requestId)
    }

    @Test
    fun `moveChannelParticipant parses structured error codes and scrubs secrets`() = runTest {
        val joinJwt = "eyJhbGciOiJIUzI1NiJ9.eyJzdWIiOiJtYXlhIn0.secretSig999"
        val secretPassword = "very-secret-channel-pw"

        server.enqueue(
            MockResponse().setResponseCode(403).setBody(
                """{"error":{"code":"invalid_channel_password","message":"bad password $secretPassword with token $joinJwt"}}""",
            ),
        )

        try {
            client.moveChannelParticipant(
                sourceChannelId = "lobby",
                identity = "alex",
                request = MoveChannelParticipantRequest(
                    targetChannelId = "ops",
                    password = secretPassword,
                ),
                joinJwt = joinJwt,
            )
            fail("Expected HttpError")
        } catch (err: MumboApiException.HttpError) {
            assertEquals(403, err.statusCode)
            assertEquals("invalid_channel_password", err.code)
            assertFalse(err.detailMessage.contains(secretPassword))
            assertFalse(err.detailMessage.contains(joinJwt))
            assertTrue(err.detailMessage.contains("<redacted>"))
        }
    }

    @Test
    fun `adminMoveParticipant uses admin endpoint and bearer auth`() = runTest {
        val adminToken = "adm-token-secret-123"
        server.enqueue(
            MockResponse().setResponseCode(200).setBody(
                """
                {
                  "room_name": "mumbo-lobby",
                  "identity": "alex",
                  "action": "move",
                  "ok": true,
                  "target_channel_id": "ops",
                  "destination_room": "mumbo-ops",
                  "move_mode": "sfu_move"
                }
                """.trimIndent(),
            ),
        )
        val resp = client.adminMoveParticipant(
            roomName = "mumbo-lobby",
            identity = "alex",
            request = AdminMoveRequest(targetChannelId = "ops", reason = "mod action"),
            adminBearerToken = adminToken,
        )
        assertTrue(resp.ok)
        val req = server.takeRequest()
        assertEquals("POST", req.method)
        assertEquals("/api/v1/admin/rooms/mumbo-lobby/participants/alex/move", req.path)
        assertEquals("Bearer $adminToken", req.getHeader("Authorization"))
        assertEquals("no-store", req.getHeader("Cache-Control"))
        val body = req.body.readUtf8()
        assertTrue(body.contains(""""target_channel_id":"ops""""))
        assertTrue(body.contains(""""reason":"mod action""""))
    }

    @Test
    fun `getServerInfo handles missing and empty livekit_url for legacy servers`() = runTest {
        server.enqueue(
            MockResponse().setResponseCode(200).setBody(
                """
                {
                  "name": "Legacy",
                  "version": "0.0.1",
                  "protocol_version": "1",
                  "root_channel_id": "root",
                  "channel_count": 1
                }
                """.trimIndent(),
            ),
        )
        val missing = client.getServerInfo()
        assertEquals("", missing.livekitUrl)

        server.enqueue(
            MockResponse().setResponseCode(200).setBody(
                """
                {
                  "name": "Empty",
                  "version": "0.0.1",
                  "protocol_version": "1",
                  "livekit_url": "",
                  "root_channel_id": "root",
                  "channel_count": 1
                }
                """.trimIndent(),
            ),
        )
        val empty = client.getServerInfo()
        assertEquals("", empty.livekitUrl)

        server.enqueue(
            MockResponse().setResponseCode(200).setBody(
                """
                {
                  "name": "NullUrl",
                  "version": "0.0.1",
                  "protocol_version": "1",
                  "livekit_url": null,
                  "root_channel_id": "root",
                  "channel_count": 1
                }
                """.trimIndent(),
            ),
        )
        val nullUrl = client.getServerInfo()
        assertEquals("", nullUrl.livekitUrl)
    }

    @Test
    fun `createChannelTokenWithTiming parses Server-Timing and redacts token in toString`() = runTest {
        val secretJwt = "eyJhbGciOiJIUzI1NiJ9.timingsecret.sig999"
        server.enqueue(
            MockResponse()
                .setResponseCode(200)
                .addHeader("Server-Timing", "acl;dur=0.2, conflict;dur=0.4, mint;dur=1.1, secret;desc=\"$secretJwt\"")
                .setBody(
                    """
                    {
                      "url": "wss://sfu.example.com/rtc",
                      "token": "$secretJwt",
                      "channel_id": "general",
                      "room_name": "mumbo-general",
                      "identity": "alice",
                      "display_name": "Alice",
                      "expires_at": "2026-12-26T13:00:00Z"
                    }
                    """.trimIndent(),
                ),
        )

        val result = client.createChannelTokenWithTiming(
            channelId = "general",
            request = CreateTokenRequest(identity = "alice", displayName = "Alice"),
        )
        assertEquals(secretJwt, result.token.token)
        assertEquals(0.2, result.serverTiming?.aclMs ?: -1.0, 0.0001)
        assertEquals(0.4, result.serverTiming?.conflictMs ?: -1.0, 0.0001)
        assertEquals(1.1, result.serverTiming?.mintMs ?: -1.0, 0.0001)
        assertTrue((result.tokenMintMs ?: -1.0) >= 0.0)
        assertFalse(result.toString().contains(secretJwt))
        assertFalse(result.serverTiming.toString().contains(secretJwt))
        assertTrue(result.toString().contains("<redacted>"))
    }

    @Test
    fun `TokenServerTiming ignores invalid negative NaN and unknown metrics`() {
        assertNull(TokenServerTiming.parse(null))
        assertNull(TokenServerTiming.parse("   "))
        assertNull(TokenServerTiming.parse("acl;dur=-1.0, conflict;dur=NaN, mint;dur=Infinity, other;dur=9.9"))
        assertNull(TokenServerTiming.parse("acl;desc=\"tok=secret\", mint;dur=abc"))

        val partial = TokenServerTiming.parse("acl;dur=0.5, unknown;dur=12.0, mint;dur=\"2.25\"")
        assertEquals(0.5, partial?.aclMs ?: -1.0, 0.0001)
        assertNull(partial?.conflictMs)
        assertEquals(2.25, partial?.mintMs ?: -1.0, 0.0001)
    }

    @Test
    fun `prewarmSfuTarget validation rejects userinfo bad schemes and strips query strings`() {
        val wss = MumboApiClient.parseSfuPrewarmTarget("WSS://SFU.Example.com/rtc?access_token=secret#frag")
        assertEquals(MumboApiClient.Companion.SfuPrewarmTarget("wss", "sfu.example.com", 443, true), wss)

        val ws = MumboApiClient.parseSfuPrewarmTarget("ws://127.0.0.1:7880/rtc")
        assertEquals(MumboApiClient.Companion.SfuPrewarmTarget("ws", "127.0.0.1", 7880, false), ws)

        assertNull(MumboApiClient.parseSfuPrewarmTarget(""))
        assertNull(MumboApiClient.parseSfuPrewarmTarget("wss://user:pass@sfu.example.com/rtc"))
        assertNull(MumboApiClient.parseSfuPrewarmTarget("wss://@sfu.example.com/rtc"))
        assertNull(MumboApiClient.parseSfuPrewarmTarget("ftp://sfu.example.com"))
        assertNull(MumboApiClient.parseSfuPrewarmTarget("wss://sfu.example.com:0/rtc"))
        assertNull(MumboApiClient.parseSfuPrewarmTarget("wss://sfu.example.com:70000/rtc"))
        assertNull(MumboApiClient.parseSfuPrewarmTarget("wss://sfu.example.com\\evil"))
        assertNull(MumboApiClient.parseSfuPrewarmTarget("ws://sfu.example.com/a b"))
    }

    @Test
    fun `prewarmSfuEndpoint connects without sending HTTP data and fails non-fatally`() = runTest {
        assertFalse(MumboApiClient.prewarmSfuEndpoint("wss://user:pass@localhost:7880"))
        assertFalse(MumboApiClient.prewarmSfuEndpoint("ftp://localhost:7880"))

        val beforeCount = server.requestCount
        val localWsUrl = "ws://${server.hostName}:${server.port}/rtc?token=should-never-be-sent"
        val warmed = MumboApiClient.prewarmSfuEndpoint(localWsUrl, timeoutMs = 1000)
        assertTrue(warmed)
        assertEquals(beforeCount, server.requestCount)
    }

    @Test
    fun `setChannelTyping posts to channel typing endpoint with Bearer auth`() = runTest {
        server.enqueue(
            MockResponse()
                .setResponseCode(200)
                .setHeader("Content-Type", "application/json")
                .setBody(
                    """
                    {
                      "scope": "channel",
                      "channel_id": "lobby",
                      "identity": "alice",
                      "is_typing": true,
                      "expires_at": "2026-12-26T09:00:06Z"
                    }
                    """.trimIndent(),
                ),
        )

        val response = client.setChannelTyping(
            channelId = "lobby",
            isTyping = true,
            bearerToken = "jwt-channel-token",
        )
        assertEquals("channel", response.scope)
        assertEquals("lobby", response.channelId)
        assertEquals("alice", response.identity)
        assertTrue(response.isTyping)
        assertEquals("2026-12-26T09:00:06Z", response.expiresAt)

        val req = server.takeRequest()
        assertEquals("POST", req.method)
        assertEquals("/api/v1/channels/lobby/typing", req.path)
        assertEquals("Bearer jwt-channel-token", req.getHeader("Authorization"))
        assertTrue(req.body.readUtf8().contains("\"is_typing\":true"))
    }

    @Test
    fun `setDirectTyping enforces no-store redacts toString and rejects blank or self`() = runTest {
        server.enqueue(
            MockResponse()
                .setResponseCode(200)
                .setHeader("Content-Type", "application/json")
                .setBody(
                    """
                    {
                      "scope": "direct",
                      "peer_identity": "bob",
                      "identity": "alice",
                      "is_typing": false
                    }
                    """.trimIndent(),
                ),
        )

        val response = client.setDirectTyping(
            peerIdentity = "bob",
            isTyping = false,
            bearerToken = "jwt-dm-token",
            selfIdentity = "alice",
        )
        assertEquals("direct", response.scope)
        assertFalse(response.isTyping)
        assertTrue(response.toString().contains("<redacted>"))
        assertFalse(response.toString().contains("bob"))

        val req = server.takeRequest()
        assertEquals("POST", req.method)
        assertEquals("/api/v1/direct-messages/bob/typing", req.path)
        assertEquals("Bearer jwt-dm-token", req.getHeader("Authorization"))
        assertEquals("no-store", req.getHeader("Cache-Control"))
        assertTrue(req.body.readUtf8().contains("\"is_typing\":false"))

        // Explicit self rejection.
        try {
            client.setDirectTyping("alice", true, "jwt-dm-token", selfIdentity = "alice")
            fail("Expected IllegalArgumentException for self direct typing")
        } catch (_: IllegalArgumentException) {
            // expected
        }

        // JWT `sub` claim self rejection when selfIdentity omitted.
        // Payload: {"sub":"alice"} base64url = eyJzdWIiOiJhbGljZSJ9
        val fakeSelfJwt = "eyJhbGciOiJIUzI1NiJ9.eyJzdWIiOiJhbGljZSJ9.sig"
        try {
            client.setDirectTyping("alice", true, fakeSelfJwt)
            fail("Expected IllegalArgumentException for JWT sub self direct typing")
        } catch (_: IllegalArgumentException) {
            // expected
        }

        // Blank peer rejection.
        try {
            client.setDirectTyping("   ", true, "jwt-dm-token")
            fail("Expected IllegalArgumentException for blank peer")
        } catch (_: IllegalArgumentException) {
            // expected
        }
    }

    @Test
    fun `TypingUpdatedPayload redacts direct fields in toString`() {
        val dmPayload = TypingUpdatedPayload(
            scope = "direct",
            identity = "secret-sender",
            peerIdentity = "secret-peer",
            isTyping = true,
            expiresAt = "2026-12-26T09:00:06Z",
            updatedAt = "2026-12-26T09:00:00Z",
            displayName = "Secret Name",
            hasAvatar = true,
            avatarEtag = "etag-123",
        )
        val rendered = dmPayload.toString()
        assertTrue(rendered.contains("<redacted>"))
        assertFalse(rendered.contains("secret-sender"))
        assertFalse(rendered.contains("secret-peer"))
        assertFalse(rendered.contains("Secret Name"))
    }
}
