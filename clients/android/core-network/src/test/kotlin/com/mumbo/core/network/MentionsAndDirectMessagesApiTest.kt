package com.mumbo.core.network

import kotlinx.coroutines.flow.take
import kotlinx.coroutines.flow.toList
import kotlinx.coroutines.test.runTest
import kotlinx.serialization.json.Json
import kotlinx.serialization.json.jsonObject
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
import java.text.SimpleDateFormat
import java.util.Date
import java.util.Locale
import java.util.TimeZone

class MentionsAndDirectMessagesApiTest {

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
    fun `CreateMessageRequest and MessageDto decode legacy payloads without mention fields`() {
        val nowIso = isoOffset(System.currentTimeMillis(), 0L)
        val rawMessage = """
            {
              "id": "msg_1",
              "seq": 7,
              "client_msg_id": "11111111-1111-1111-1111-111111111111",
              "scope": "channel",
              "channel_id": "lobby",
              "sender_identity": "maya",
              "sender_display_name": "Maya",
              "body": "hello",
              "created_at": "$nowIso"
            }
        """.trimIndent()

        val decoded = json.decodeFromString(MessageDto.serializer(), rawMessage)
        assertTrue(decoded.mentionIdentities.isEmpty())
        assertFalse(decoded.mentionAll)

        val request = CreateMessageRequest(
            clientMsgId = "11111111-1111-1111-1111-111111111111",
            body = "@maya check this",
            mentionIdentities = listOf("maya"),
            mentionAll = false,
        )
        val encoded = json.encodeToString(CreateMessageRequest.serializer(), request)
        val parsedBack = json.decodeFromString(CreateMessageRequest.serializer(), encoded)
        assertEquals(listOf("maya"), parsedBack.mentionIdentities)
        assertFalse(parsedBack.mentionAll)
    }

    @Test
    fun `DirectConversation DTO and direct MessageDto redact sensitive fields in toString`() {
        val nowIso = isoOffset(System.currentTimeMillis(), -60_000L)
        val conv = DirectConversation(
            peerIdentity = "secret-peer-id",
            peerDisplayName = "Secret Peer",
            peerHasAvatar = true,
            peerAvatarEtag = "etag-123",
            lastMessageId = "dm_1",
            lastMessageSeq = 12L,
            lastMessagePreview = "top-secret-preview",
            lastMessageSenderIdentity = "secret-peer-id",
            lastMessageAt = nowIso,
            unreadCount = 3,
        )
        val convStr = conv.toString()
        assertFalse(convStr.contains("secret-peer-id"))
        assertFalse(convStr.contains("Secret Peer"))
        assertFalse(convStr.contains("top-secret-preview"))
        assertFalse(convStr.contains("etag-123"))

        val listResponse = DirectConversationListResponse(conversations = listOf(conv))
        assertFalse(listResponse.toString().contains("secret-peer-id"))
        assertFalse(listResponse.toString().contains("top-secret-preview"))

        val dmDto = MessageDto(
            id = "dm_1",
            seq = 12L,
            scope = "direct",
            senderIdentity = "alice",
            recipientIdentity = "secret-peer-id",
            body = "private-body-marker",
            createdAt = nowIso,
        )
        val dmStr = dmDto.toString()
        assertFalse(dmStr.contains("private-body-marker"))
        assertFalse(dmStr.contains("secret-peer-id"))
        assertFalse(dmStr.contains("alice"))
    }

    @Test
    fun `PeerReadReceipt and ReadCursorUpdatedPayload strictly omit unread_count`() {
        val nowIso = isoOffset(System.currentTimeMillis(), 0L)
        val receipt = PeerReadReceipt(
            identity = "maya",
            lastReadMessageId = "dm_5",
            lastReadSeq = 5L,
            updatedAt = nowIso,
            displayName = "Maya",
        )
        val receiptObj = json.parseToJsonElement(json.encodeToString(PeerReadReceipt.serializer(), receipt)).jsonObject
        assertFalse(receiptObj.containsKey("unread_count"))

        val payload = ReadCursorUpdatedPayload(
            scope = "direct",
            identity = "maya",
            peerIdentity = "jordan",
            lastReadMessageId = "dm_5",
            lastReadSeq = 5L,
            updatedAt = nowIso,
        )
        val payloadObj = json.parseToJsonElement(json.encodeToString(ReadCursorUpdatedPayload.serializer(), payload)).jsonObject
        assertFalse(payloadObj.containsKey("unread_count"))
    }

    @Test
    fun `listDirectConversations sends Bearer header and Cache-Control no-store`() = runTest {
        val nowIso = isoOffset(System.currentTimeMillis(), -30_000L)
        server.enqueue(
            MockResponse()
                .setResponseCode(200)
                .setHeader("Content-Type", "application/json")
                .setHeader("Cache-Control", "no-store")
                .setBody(
                    """
                    {
                      "conversations": [
                        {
                          "peer_identity": "maya",
                          "peer_display_name": "Maya Lin",
                          "peer_has_avatar": false,
                          "last_message_id": "dm_9",
                          "last_message_seq": 9,
                          "last_message_preview": "[Image]",
                          "last_message_sender_identity": "maya",
                          "last_message_at": "$nowIso",
                          "unread_count": 2
                        }
                      ]
                    }
                    """.trimIndent(),
                ),
        )

        val response = client.listDirectConversations(bearerToken = "jwt-token-abc", limit = 25)
        assertEquals(1, response.conversations.size)
        val conv = response.conversations.single()
        assertEquals("maya", conv.peerIdentity)
        assertEquals("[Image]", conv.lastMessagePreview)
        assertEquals(2, conv.unreadCount)

        val req = server.takeRequest()
        assertEquals("GET", req.method)
        assertEquals("/api/v1/direct-messages?limit=25", req.path)
        assertEquals("Bearer jwt-token-abc", req.getHeader("Authorization"))
        assertEquals("no-store", req.getHeader("Cache-Control"))
    }

    @Test
    fun `sendDirectMessage sends Bearer header and no-store and rejects mention_all client-side`() = runTest {
        val nowIso = isoOffset(System.currentTimeMillis(), 0L)
        try {
            client.sendDirectMessage(
                peerIdentity = "maya",
                request = CreateMessageRequest(
                    clientMsgId = "22222222-2222-2222-2222-222222222222",
                    body = "@all forbidden in dm",
                    mentionAll = true,
                ),
                bearerToken = "jwt-token-abc",
            )
            fail("Expected IllegalArgumentException when mention_all == true on DM")
        } catch (_: IllegalArgumentException) {
            assertEquals(0, server.requestCount)
        }

        server.enqueue(
            MockResponse()
                .setResponseCode(201)
                .setHeader("Content-Type", "application/json")
                .setBody(
                    """
                    {
                      "message": {
                        "id": "dm_10",
                        "seq": 10,
                        "client_msg_id": "33333333-3333-3333-3333-333333333333",
                        "scope": "direct",
                        "sender_identity": "jordan",
                        "sender_display_name": "Jordan",
                        "recipient_identity": "maya",
                        "body": "Hey @maya",
                        "mention_identities": ["maya"],
                        "mention_all": false,
                        "created_at": "$nowIso"
                      },
                      "deduplicated": false
                    }
                    """.trimIndent(),
                ),
        )

        val result = client.sendDirectMessage(
            peerIdentity = "maya",
            request = CreateMessageRequest(
                clientMsgId = "33333333-3333-3333-3333-333333333333",
                senderIdentity = "jordan",
                body = "Hey @maya",
                mentionIdentities = listOf("maya"),
                mentionAll = false,
            ),
            bearerToken = "jwt-token-abc",
        )
        assertEquals("dm_10", result.message.id)
        assertEquals(listOf("maya"), result.message.mentionIdentities)
        assertFalse(result.message.mentionAll)

        val req = server.takeRequest()
        assertEquals("POST", req.method)
        assertEquals("/api/v1/direct-messages/maya", req.path)
        assertEquals("Bearer jwt-token-abc", req.getHeader("Authorization"))
        assertEquals("no-store", req.getHeader("Cache-Control"))
    }

    @Test
    fun `streamEvents preserves public Last-Event-ID when direct_message_created has id 0 or omitted`() = runTest {
        val nowIso = isoOffset(System.currentTimeMillis(), 0L)
        val firstStream = buildString {
            append("id: 42\n")
            append("event: message_created\n")
            append("data: {\"id\":42,\"timestamp\":\"$nowIso\",\"type\":\"message_created\",\"channel_id\":\"lobby\",\"message\":{\"id\":\"m_42\",\"seq\":42,\"scope\":\"channel\",\"channel_id\":\"lobby\",\"sender_identity\":\"maya\",\"body\":\"hi\",\"created_at\":\"$nowIso\"}}\n\n")
            append("id: 0\n")
            append("event: direct_message_created\n")
            append("data: {\"id\":0,\"timestamp\":\"$nowIso\",\"type\":\"direct_message_created\",\"identity\":\"jordan\",\"message\":{\"id\":\"dm_1\",\"seq\":1,\"scope\":\"direct\",\"sender_identity\":\"maya\",\"recipient_identity\":\"jordan\",\"body\":\"secret\",\"created_at\":\"$nowIso\"}}\n\n")
            append("event: direct_message_created\n")
            append("data: {\"id\":0,\"timestamp\":\"$nowIso\",\"type\":\"direct_message_created\",\"identity\":\"jordan\",\"message\":{\"id\":\"dm_2\",\"seq\":2,\"scope\":\"direct\",\"sender_identity\":\"maya\",\"recipient_identity\":\"jordan\",\"body\":\"secret2\",\"created_at\":\"$nowIso\"}}\n\n")
        }
        server.enqueue(
            MockResponse()
                .setResponseCode(200)
                .setHeader("Content-Type", "text/event-stream")
                .setBody(firstStream),
        )
        server.enqueue(
            MockResponse()
                .setResponseCode(200)
                .setHeader("Content-Type", "text/event-stream")
                .setBody(
                    "id: 43\nevent: message_created\ndata: {\"id\":43,\"timestamp\":\"$nowIso\",\"type\":\"message_created\",\"channel_id\":\"lobby\",\"message\":{\"id\":\"m_43\",\"seq\":43,\"scope\":\"channel\",\"channel_id\":\"lobby\",\"sender_identity\":\"maya\",\"body\":\"after\",\"created_at\":\"$nowIso\"}}\n\n",
                ),
        )

        val events = client.streamEvents(
            lastEventId = "41",
            bearerToken = "jwt-token-xyz",
        ).take(4).toList()

        assertEquals(4, events.size)
        assertEquals(PublicEvent.TYPE_MESSAGE_CREATED, events[0].type)
        assertEquals(PublicEvent.TYPE_DIRECT_MESSAGE_CREATED, events[1].type)
        assertEquals(PublicEvent.TYPE_DIRECT_MESSAGE_CREATED, events[2].type)
        assertEquals(PublicEvent.TYPE_MESSAGE_CREATED, events[3].type)

        val req1 = server.takeRequest()
        assertEquals("41", req1.getHeader("Last-Event-ID"))
        assertEquals("Bearer jwt-token-xyz", req1.getHeader("Authorization"))
        assertNull(req1.requestUrl?.queryParameter("token"))

        val req2 = server.takeRequest()
        assertEquals("42", req2.getHeader("Last-Event-ID"))
        assertEquals("Bearer jwt-token-xyz", req2.getHeader("Authorization"))
    }

    companion object {
        private fun isoOffset(baseMs: Long, offsetMs: Long): String {
            val fmt = SimpleDateFormat("yyyy-MM-dd'T'HH:mm:ss'Z'", Locale.US)
            fmt.timeZone = TimeZone.getTimeZone("UTC")
            return fmt.format(Date(baseMs + offsetMs))
        }
    }
}
