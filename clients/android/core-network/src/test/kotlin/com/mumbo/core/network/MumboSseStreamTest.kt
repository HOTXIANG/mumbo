package com.mumbo.core.network

import kotlinx.coroutines.flow.take
import kotlinx.coroutines.flow.toList
import kotlinx.coroutines.test.runTest
import okhttp3.mockwebserver.MockResponse
import okhttp3.mockwebserver.MockWebServer
import org.junit.After
import org.junit.Assert.assertEquals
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
}
