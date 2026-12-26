package com.mumbo.core.network

import kotlinx.coroutines.flow.take
import kotlinx.coroutines.flow.toList
import kotlinx.coroutines.test.runTest
import okhttp3.mockwebserver.MockResponse
import okhttp3.mockwebserver.MockWebServer
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Before
import org.junit.Test

class MumboSseStreamTest {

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
    fun `parseSseEventLines ignores comments and joins multi-line data`() {
        val frame = MumboApiClient.parseSseEventLines(
            listOf(
                ": heartbeat",
                "id: 42",
                "event: channel_created",
                "retry: 2500",
                "data: {\"id\":42,",
                "data: \"type\":\"channel_created\"}",
            ),
        )
        assertNotNull(frame)
        assertEquals("42", frame!!.id)
        assertEquals("channel_created", frame.event)
        assertEquals(2500L, frame.retryMillis)
        assertEquals("{\"id\":42,\n\"type\":\"channel_created\"}", frame.data)
    }

    @Test
    fun `parseSseEventLines returns null for comment-only or empty blocks`() {
        assertNull(MumboApiClient.parseSseEventLines(emptyList()))
        assertNull(MumboApiClient.parseSseEventLines(listOf(": keepalive")))
    }

    @Test
    fun `streamEvents sends Last-Event-ID and types query parameter and decodes frames`() = runTest {
        val body = buildString {
            append(": connected\n\n")
            append("id: 10\n")
            append("event: channel_created\n")
            append("data: {\"id\":10,\"timestamp\":\"2026-12-24T12:00:00Z\",\"type\":\"channel_created\",\"channel_id\":\"lobby\",\"channel\":{\"id\":\"lobby\",\"parent_id\":\"root\",\"name\":\"Lobby\",\"room_name\":\"mumbo-lobby\",\"created_at\":\"2026-12-24T12:00:00Z\"}}\n\n")
            append("id: 11\n")
            append("event: presence_updated\n")
            append("data: {\"id\":11,\"timestamp\":\"2026-12-24T12:00:01Z\",\"type\":\"presence_updated\",\"channel_id\":\"lobby\",\"participants\":[{\"identity\":\"alice\",\"display_name\":\"Alice\",\"channel_id\":\"lobby\",\"room_name\":\"mumbo-lobby\",\"is_muted\":false,\"joined_at\":\"2026-12-24T12:00:01Z\"}]}\n\n")
        }
        server.enqueue(
            MockResponse()
                .setResponseCode(200)
                .setHeader("Content-Type", "text/event-stream")
                .setBody(body),
        )

        val events = client.streamEvents(
            lastEventId = "9",
            types = listOf(PublicEvent.TYPE_CHANNEL_CREATED, PublicEvent.TYPE_PRESENCE_UPDATED),
        ).take(2).toList()

        assertEquals(2, events.size)
        assertEquals(10L, events[0].id)
        assertEquals(PublicEvent.TYPE_CHANNEL_CREATED, events[0].type)
        assertEquals("Lobby", events[0].channel?.name)
        assertEquals(11L, events[1].id)
        assertEquals(PublicEvent.TYPE_PRESENCE_UPDATED, events[1].type)
        assertEquals("alice", events[1].participants?.single()?.identity)

        val req = server.takeRequest()
        assertEquals("GET", req.method)
        assertEquals("9", req.getHeader("Last-Event-ID"))
        assertEquals("text/event-stream", req.getHeader("Accept"))
        assertTrue(req.path!!.startsWith("/api/v1/events?"))
        assertTrue(req.path!!.contains("channel_created"))
    }

    @Test(expected = MumboApiException.HttpError::class)
    fun `streamEvents throws HttpError on 404 so caller can fall back to polling`() = runTest {
        server.enqueue(MockResponse().setResponseCode(404).setBody("Not Found"))
        client.streamEvents().take(1).toList()
    }

    @Test
    fun `buildEventStreamRequest sends Bearer token strictly in header and never in query string`() {
        val token = "eyJhbGciOiJIUzI1NiJ9.payload123.sig456"
        val request = client.buildEventStreamRequest(
            lastEventId = "42",
            types = listOf(PublicEvent.TYPE_MESSAGE_CREATED, PublicEvent.TYPE_READ_CURSOR_UPDATED),
            bearerToken = token,
        )
        assertEquals("Bearer $token", request.header("Authorization"))
        assertEquals("42", request.header("Last-Event-ID"))
        assertEquals("text/event-stream", request.header("Accept"))
        assertNull(request.url.queryParameter("token"))
        assertNull(request.url.queryParameter("access_token"))
        assertFalse(request.url.toString().contains(token))
    }

    @Test
    fun `streamEvents decodes message_created and read_cursor_updated and preserves cursor when direct frame omits id`() = runTest {
        val token = "eyJhbGciOiJIUzI1NiJ9.ssejwt.sig"
        val firstBatch = buildString {
            append("id: 50\n")
            append("event: message_created\n")
            append(
                """data: {"id":50,"timestamp":"2026-12-25T12:00:00Z","type":"message_created","channel_id":"lobby","message":{"id":"msg_50","seq":5,"client_msg_id":"cid-50","scope":"channel","channel_id":"lobby","sender_identity":"maya","sender_display_name":"Maya","body":"Hello from macOS","attachment_ids":[],"created_at":"2026-12-25T12:00:00Z"}}"""
            )
            append("\n\n")
            // Ephemeral DM read_cursor_updated frame intentionally omits SSE `id:` line and `unread_count`.
            append("event: read_cursor_updated\n")
            append(
                """data: {"id":0,"timestamp":"2026-12-25T12:00:01Z","type":"read_cursor_updated","identity":"alex","read_cursor":{"scope":"direct","identity":"alex","peer_identity":"maya","last_read_message_id":"dm_9","last_read_seq":9,"updated_at":"2026-12-25T12:00:01Z"}}"""
            )
            append("\n\n")
        }
        val secondBatch = buildString {
            append("id: 51\n")
            append("event: read_cursor_updated\n")
            append(
                """data: {"id":51,"timestamp":"2026-12-25T12:00:02Z","type":"read_cursor_updated","channel_id":"lobby","identity":"alex","read_cursor":{"scope":"channel","identity":"alex","channel_id":"lobby","last_read_message_id":"msg_50","last_read_seq":5,"updated_at":"2026-12-25T12:00:02Z"}}"""
            )
            append("\n\n")
        }
        server.enqueue(
            MockResponse()
                .setResponseCode(200)
                .setHeader("Content-Type", "text/event-stream")
                .setBody(firstBatch),
        )
        server.enqueue(
            MockResponse()
                .setResponseCode(200)
                .setHeader("Content-Type", "text/event-stream")
                .setBody(secondBatch),
        )

        val events = client.streamEvents(
            lastEventId = "49",
            bearerToken = token,
        ).take(3).toList()

        assertEquals(3, events.size)
        assertEquals(PublicEvent.TYPE_MESSAGE_CREATED, events[0].type)
        assertEquals("msg_50", events[0].message?.id)
        assertEquals("Hello from macOS", events[0].message?.body)

        assertEquals(PublicEvent.TYPE_READ_CURSOR_UPDATED, events[1].type)
        assertEquals(0L, events[1].id)
        assertEquals("direct", events[1].readCursor?.scope)
        assertEquals("dm_9", events[1].readCursor?.lastReadMessageId)
        assertTrue(events[1].readCursor.toString().contains("<redacted>"))

        assertEquals(PublicEvent.TYPE_READ_CURSOR_UPDATED, events[2].type)
        assertEquals("channel", events[2].readCursor?.scope)
        assertEquals(5L, events[2].readCursor?.lastReadSeq)

        val req1 = server.takeRequest()
        assertEquals("49", req1.getHeader("Last-Event-ID"))
        assertEquals("Bearer $token", req1.getHeader("Authorization"))
        assertFalse(req1.path!!.contains("token="))

        // Reconnect MUST send Last-Event-ID: 50 (NOT overwritten by omitted id: or 0 from DM frame).
        val req2 = server.takeRequest()
        assertEquals("50", req2.getHeader("Last-Event-ID"))
        assertEquals("Bearer $token", req2.getHeader("Authorization"))
        assertFalse(req2.path!!.contains("token="))
    }

    @Test
    fun `streamEvents redacts bearer token from 401 error detail`() = runTest {
        val token = "eyJhbGciOiJIUzI1NiJ9.secretpayload.sig"
        server.enqueue(MockResponse().setResponseCode(401).setBody("rejected $token"))
        try {
            client.streamEvents(bearerToken = token).take(1).toList()
            throw AssertionError("Expected HttpError")
        } catch (err: MumboApiException.HttpError) {
            assertEquals(401, err.statusCode)
            assertFalse(err.detailMessage.contains(token))
            assertTrue(err.detailMessage.contains("<redacted>"))
        }
    }

    @Test
    fun `isEphemeralPrivateEvent returns true for channel and direct typing_updated and preserves cursor`() = runTest {
        val channelTypingEvent = PublicEvent(
            id = 0L,
            timestamp = "2026-12-26T09:00:00Z",
            type = PublicEvent.TYPE_TYPING_UPDATED,
            channelId = "lobby",
            typing = TypingUpdatedPayload(
                scope = "channel",
                identity = "alice",
                channelId = "lobby",
                isTyping = true,
                expiresAt = "2026-12-26T09:00:06Z",
                updatedAt = "2026-12-26T09:00:00Z",
            ),
        )
        val directTypingEvent = PublicEvent(
            id = 0L,
            timestamp = "2026-12-26T09:00:01Z",
            type = PublicEvent.TYPE_TYPING_UPDATED,
            typing = TypingUpdatedPayload(
                scope = "direct",
                identity = "alice",
                peerIdentity = "bob",
                isTyping = true,
                expiresAt = "2026-12-26T09:00:07Z",
                updatedAt = "2026-12-26T09:00:01Z",
            ),
        )
        assertTrue(MumboApiClient.isEphemeralPrivateEvent(channelTypingEvent))
        assertTrue(MumboApiClient.isEphemeralPrivateEvent(directTypingEvent))

        val token = "eyJhbGciOiJIUzI1NiJ9.typingjwt.sig"
        val firstBatch = buildString {
            append("id: 77\n")
            append("event: message_created\n")
            append(
                """data: {"id":77,"timestamp":"2026-12-26T09:00:00Z","type":"message_created","channel_id":"lobby","message":{"id":"msg_77","seq":7,"client_msg_id":"cid-77","scope":"channel","channel_id":"lobby","sender_identity":"maya","sender_display_name":"Maya","body":"Hello","attachment_ids":[],"created_at":"2026-12-26T09:00:00Z"}}"""
            )
            append("\n\n")
            // Channel typing_updated with id: 0 and omitted SSE id: line.
            append("event: typing_updated\n")
            append(
                """data: {"type":"typing_updated","channel_id":"lobby","identity":"maya","typing":{"scope":"channel","identity":"maya","channel_id":"lobby","is_typing":true,"expires_at":"2026-12-26T09:00:06Z","updated_at":"2026-12-26T09:00:01Z","display_name":"Maya","has_avatar":false}}"""
            )
            append("\n\n")
            // Direct typing_updated with spoofed non-zero id should still NEVER advance cursor.
            append("id: 999\n")
            append("event: typing_updated\n")
            append(
                """data: {"id":999,"timestamp":"2026-12-26T09:00:02Z","type":"typing_updated","identity":"maya","typing":{"scope":"direct","identity":"maya","peer_identity":"alex","is_typing":true,"expires_at":"2026-12-26T09:00:08Z","updated_at":"2026-12-26T09:00:02Z"}}"""
            )
            append("\n\n")
        }
        val secondBatch = buildString {
            append("id: 78\n")
            append("event: message_created\n")
            append(
                """data: {"id":78,"timestamp":"2026-12-26T09:00:03Z","type":"message_created","channel_id":"lobby","message":{"id":"msg_78","seq":8,"client_msg_id":"cid-78","scope":"channel","channel_id":"lobby","sender_identity":"maya","sender_display_name":"Maya","body":"After","attachment_ids":[],"created_at":"2026-12-26T09:00:03Z"}}"""
            )
            append("\n\n")
        }
        server.enqueue(
            MockResponse()
                .setResponseCode(200)
                .setHeader("Content-Type", "text/event-stream")
                .setBody(firstBatch),
        )
        server.enqueue(
            MockResponse()
                .setResponseCode(200)
                .setHeader("Content-Type", "text/event-stream")
                .setBody(secondBatch),
        )

        val events = client.streamEvents(lastEventId = "76", bearerToken = token).take(4).toList()
        assertEquals(4, events.size)
        assertEquals(0L, events[1].id)
        assertEquals("channel", events[1].typing?.scope)
        assertEquals(false, events[1].typing?.hasAvatar)
        assertEquals("direct", events[2].typing?.scope)
        assertTrue(events[2].typing.toString().contains("<redacted>"))

        val req1 = server.takeRequest()
        assertEquals("76", req1.getHeader("Last-Event-ID"))
        val req2 = server.takeRequest()
        // MUST stay at 77 (never overwritten by typing_updated).
        assertEquals("77", req2.getHeader("Last-Event-ID"))
    }
}
