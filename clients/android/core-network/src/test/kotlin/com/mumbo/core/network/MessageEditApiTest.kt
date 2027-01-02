package com.mumbo.core.network

import kotlinx.coroutines.flow.take
import kotlinx.coroutines.flow.toList
import kotlinx.coroutines.test.runTest
import kotlinx.serialization.json.Json
import kotlinx.serialization.json.JsonArray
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
import java.io.File

class MessageEditApiTest {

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
    fun `UpdateMessageRequest omits null optional fields and serializes explicit empty mention_identities`() {
        val omitted = UpdateMessageRequest(body = "updated body")
        val omittedObj = json.parseToJsonElement(
            json.encodeToString(UpdateMessageRequest.serializer(), omitted),
        ).jsonObject
        assertEquals("updated body", omittedObj["body"]?.toString()?.trim('"'))
        assertFalse("format must be omitted when null", omittedObj.containsKey("format"))
        assertFalse("mention_identities must be omitted when null", omittedObj.containsKey("mention_identities"))
        assertFalse("mention_all must be omitted when null", omittedObj.containsKey("mention_all"))

        val cleared = UpdateMessageRequest(
            body = "cleared mentions",
            mentionIdentities = emptyList(),
            mentionAll = false,
        )
        val clearedObj = json.parseToJsonElement(
            json.encodeToString(UpdateMessageRequest.serializer(), cleared),
        ).jsonObject
        assertTrue("mention_identities must be serialized when emptyList()", clearedObj["mention_identities"] is JsonArray)
        assertEquals(0, (clearedObj["mention_identities"] as JsonArray).size)
        assertEquals("false", clearedObj["mention_all"]?.toString())
        assertFalse("format must stay omitted when null", clearedObj.containsKey("format"))
    }

    @Test
    fun `UpdateMessageRequest and MessageDto redact sensitive content in toString`() {
        val req = UpdateMessageRequest(
            body = "super-secret-edit-body",
            mentionIdentities = listOf("alex"),
            mentionAll = false,
        )
        assertFalse(req.toString().contains("super-secret-edit-body"))
        assertTrue(req.toString().contains("bodyLength="))

        val dmDto = MessageDto(
            id = "dm_42",
            seq = 42L,
            scope = "direct",
            senderIdentity = "alice",
            recipientIdentity = "bob",
            body = "secret-dm-edit-body",
            editedAt = "2026-12-27T12:00:00Z",
        )
        assertFalse(dmDto.toString().contains("secret-dm-edit-body"))
        assertFalse(dmDto.toString().contains("alice"))
        assertFalse(dmDto.toString().contains("bob"))

        val chDto = MessageDto(
            id = "msg_1",
            seq = 1L,
            scope = "channel",
            channelId = "lobby",
            senderIdentity = "alice",
            body = "hello",
            editedAt = "2026-12-27T12:00:00Z",
            deletedAt = null,
        )
        assertTrue(chDto.toString().contains("editedAt=2026-12-27T12:00:00Z"))
    }

    @Test
    fun `updateChannelMessage sends PATCH with Bearer auth and parses edited_at`() = runTest {
        server.enqueue(
            MockResponse()
                .setResponseCode(200)
                .setHeader("Content-Type", "application/json")
                .setBody(
                    """
                    {
                      "message": {
                        "id": "msg-1001",
                        "seq": 42,
                        "client_msg_id": "00000000-0000-4000-8000-000000000001",
                        "scope": "channel",
                        "channel_id": "general",
                        "sender_identity": "alice",
                        "sender_display_name": "Alice",
                        "body": "Hello from Mumbo (edited)!",
                        "format": "plain",
                        "created_at": "2026-12-24T12:07:00Z",
                        "edited_at": "2026-12-24T12:08:00Z"
                      },
                      "deduplicated": false
                    }
                    """.trimIndent(),
                ),
        )

        val response = client.updateChannelMessage(
            channelId = "general",
            messageId = "msg-1001",
            request = UpdateMessageRequest(
                body = "Hello from Mumbo (edited)!",
                mentionIdentities = emptyList(),
            ),
            joinToken = "secret-join-jwt-123",
        )

        val recorded = server.takeRequest()
        assertEquals("PATCH", recorded.method)
        assertEquals("/api/v1/channels/general/messages/msg-1001", recorded.path)
        assertEquals("Bearer secret-join-jwt-123", recorded.getHeader("Authorization"))
        val bodyObj = json.parseToJsonElement(recorded.body.readUtf8()).jsonObject
        assertEquals("Hello from Mumbo (edited)!", bodyObj["body"]?.toString()?.trim('"'))
        assertTrue(bodyObj["mention_identities"] is JsonArray)
        assertFalse(bodyObj.containsKey("format"))
        assertFalse(bodyObj.containsKey("mention_all"))

        assertEquals("msg-1001", response.message.id)
        assertEquals("2026-12-24T12:08:00Z", response.message.editedAt)
        assertNull(response.message.deletedAt)
        assertFalse(response.deduplicated)
    }

    @Test
    fun `updateDirectMessage sets Cache-Control no-store and fails closed on mention_all true`() = runTest {
        try {
            client.updateDirectMessage(
                peerIdentity = "bob",
                messageId = "dm-1",
                request = UpdateMessageRequest(body = "nope", mentionAll = true),
                bearerToken = "tok-123",
            )
            fail("Expected IllegalArgumentException for mention_all=true on DM")
        } catch (_: IllegalArgumentException) {
            assertEquals(0, server.requestCount)
        }

        server.enqueue(
            MockResponse()
                .setResponseCode(200)
                .setHeader("Content-Type", "application/json")
                .setBody(
                    """
                    {
                      "message": {
                        "id": "dm-1",
                        "seq": 9,
                        "scope": "direct",
                        "sender_identity": "alice",
                        "recipient_identity": "bob",
                        "body": "edited dm",
                        "created_at": "2026-12-24T12:07:00Z",
                        "edited_at": "2026-12-24T12:08:00Z"
                      },
                      "deduplicated": false
                    }
                    """.trimIndent(),
                ),
        )

        val response = client.updateDirectMessage(
            peerIdentity = "bob",
            messageId = "dm-1",
            request = UpdateMessageRequest(body = "edited dm"),
            bearerToken = "secret-dm-jwt-999",
        )

        val recorded = server.takeRequest()
        assertEquals("PATCH", recorded.method)
        assertEquals("/api/v1/direct-messages/bob/messages/dm-1", recorded.path)
        assertEquals("no-store", recorded.getHeader("Cache-Control"))
        assertEquals("Bearer secret-dm-jwt-999", recorded.getHeader("Authorization"))
        assertEquals("edited dm", response.message.body)
        assertEquals("2026-12-24T12:08:00Z", response.message.editedAt)
    }

    @Test
    fun `updateChannelMessage maps 400 403 409 413 429 and redacts bearer token`() = runTest {
        val cases = listOf(
            400 to "bad_request",
            403 to "forbidden",
            409 to "message_deleted",
            413 to "payload_too_large",
            429 to "rate_limited",
        )
        for ((status, code) in cases) {
            server.enqueue(
                MockResponse()
                    .setResponseCode(status)
                    .setHeader("Content-Type", "application/json")
                    .setBody("""{"error":{"code":"$code","message":"failed secret-tok"}}"""),
            )
            try {
                client.updateChannelMessage(
                    channelId = "general",
                    messageId = "msg-1",
                    request = UpdateMessageRequest(body = "edit"),
                    joinToken = "secret-tok",
                )
                fail("Expected HttpError $status")
            } catch (err: MumboApiException.HttpError) {
                assertEquals(status, err.statusCode)
                assertEquals(code, err.code)
                assertEquals(status == 409, err.isMessageDeleted)
                assertFalse(err.detailMessage.contains("secret-tok"))
            }
        }
    }

    @Test
    fun `message_updated fixture decodes cleanly and direct_message_updated is ephemeral`() = runTest {
        val fixtureCandidates = listOf(
            File("../../protocol/fixtures/sse_message_updated.json"),
            File("../../../protocol/fixtures/sse_message_updated.json"),
            File("protocol/fixtures/sse_message_updated.json"),
        )
        val fixtureFile = fixtureCandidates.firstOrNull { it.isFile }
        val fixtureJson = fixtureFile?.readText(Charsets.UTF_8) ?: """
            {
              "id": 15,
              "timestamp": "2026-12-24T12:08:00Z",
              "type": "message_updated",
              "channel_id": "general",
              "room_name": "mumbo-general",
              "identity": "alice",
              "message": {
                "id": "msg-1001",
                "seq": 42,
                "client_msg_id": "00000000-0000-4000-8000-000000000001",
                "scope": "channel",
                "channel_id": "general",
                "sender_identity": "alice",
                "sender_display_name": "Alice",
                "body": "Hello from Mumbo (edited)!",
                "format": "plain",
                "created_at": "2026-12-24T12:07:00Z",
                "edited_at": "2026-12-24T12:08:00Z"
              }
            }
        """.trimIndent()

        val decoded = json.decodeFromString(PublicEvent.serializer(), fixtureJson)
        assertEquals(PublicEvent.TYPE_MESSAGE_UPDATED, decoded.type)
        assertEquals(15L, decoded.id)
        assertEquals("msg-1001", decoded.message?.id)
        assertEquals("Hello from Mumbo (edited)!", decoded.message?.body)
        assertEquals("2026-12-24T12:08:00Z", decoded.message?.editedAt)
        assertFalse(MumboApiClient.isEphemeralPrivateEvent(decoded))

        val dmUpdated = PublicEvent(
            id = 0L,
            timestamp = "2026-12-24T12:08:00Z",
            type = PublicEvent.TYPE_DIRECT_MESSAGE_UPDATED,
            identity = "alice",
            message = MessageDto(
                id = "dm-1",
                seq = 5L,
                scope = "direct",
                senderIdentity = "alice",
                recipientIdentity = "bob",
                body = "updated",
                editedAt = "2026-12-24T12:08:00Z",
            ),
        )
        assertTrue(MumboApiClient.isEphemeralPrivateEvent(dmUpdated))

        val compact = fixtureJson.replace("\n", "")
        server.enqueue(
            MockResponse()
                .setResponseCode(200)
                .setHeader("Content-Type", "text/event-stream")
                .setBody("id: 15\nevent: message_updated\ndata: $compact\n\n"),
        )
        val received = client.streamEvents(bearerToken = "tok").take(1).toList()
        assertEquals(1, received.size)
        assertEquals(PublicEvent.TYPE_MESSAGE_UPDATED, received[0].type)
        assertEquals("2026-12-24T12:08:00Z", received[0].message?.editedAt)
    }

    @Test
    fun `channel and direct message delete and reaction endpoints encode paths and enforce no-store on DMs`() = runTest {
        server.enqueue(
            MockResponse()
                .setResponseCode(200)
                .setHeader("Content-Type", "application/json")
                .setBody(
                    """
                    {
                      "message": {
                        "id": "msg-42",
                        "seq": 42,
                        "scope": "channel",
                        "channel_id": "general",
                        "sender_identity": "alice",
                        "body": "",
                        "created_at": "2026-12-24T12:00:00Z",
                        "deleted_at": "2026-12-24T12:05:00Z"
                      },
                      "deleted": true,
                      "already_deleted": false
                    }
                    """.trimIndent(),
                ),
        )
        val delCh = client.deleteChannelMessage("general", "msg-42", "ch-tok")
        val delChReq = server.takeRequest()
        assertEquals("DELETE", delChReq.method)
        assertEquals("/api/v1/channels/general/messages/msg-42", delChReq.path)
        assertEquals("Bearer ch-tok", delChReq.getHeader("Authorization"))
        assertTrue(delCh.deleted)
        assertFalse(delCh.alreadyDeleted)
        assertEquals("2026-12-24T12:05:00Z", delCh.message.deletedAt)

        server.enqueue(
            MockResponse()
                .setResponseCode(200)
                .setHeader("Content-Type", "application/json")
                .setBody(
                    """
                    {
                      "message": {
                        "id": "dm-7",
                        "seq": 7,
                        "scope": "direct",
                        "sender_identity": "alice",
                        "recipient_identity": "bob",
                        "body": "",
                        "created_at": "2026-12-24T12:00:00Z",
                        "deleted_at": "2026-12-24T12:06:00Z"
                      },
                      "deleted": true,
                      "already_deleted": false
                    }
                    """.trimIndent(),
                ),
        )
        val delDm = client.deleteDirectMessage("bob", "dm-7", "dm-tok")
        val delDmReq = server.takeRequest()
        assertEquals("DELETE", delDmReq.method)
        assertEquals("/api/v1/direct-messages/bob/messages/dm-7", delDmReq.path)
        assertEquals("no-store", delDmReq.getHeader("Cache-Control"))
        assertEquals("2026-12-24T12:06:00Z", delDm.message.deletedAt)

        val reactionBody = """
            {
              "message_id": "msg-42",
              "scope": "channel",
              "channel_id": "general",
              "emoji": "👍",
              "count": 2,
              "action": "added",
              "changed": true,
              "reactions": [
                {"emoji": "👍", "count": 2, "reacted_by_me": true}
              ]
            }
        """.trimIndent()
        server.enqueue(
            MockResponse()
                .setResponseCode(200)
                .setHeader("Content-Type", "application/json")
                .setBody(reactionBody),
        )
        val addedCh = client.addChannelMessageReaction("general", "msg-42", "👍", "ch-tok")
        val addedChReq = server.takeRequest()
        assertEquals("PUT", addedChReq.method)
        assertEquals("/api/v1/channels/general/messages/msg-42/reactions/%F0%9F%91%8D", addedChReq.path)
        assertEquals(1, addedCh.reactions.size)
        assertTrue(addedCh.reactions[0].reactedByMe)

        server.enqueue(
            MockResponse()
                .setResponseCode(200)
                .setHeader("Content-Type", "application/json")
                .setBody(
                    """
                    {
                      "message_id": "dm-7",
                      "scope": "direct",
                      "emoji": "❤️",
                      "count": 0,
                      "action": "removed",
                      "changed": true,
                      "reactions": []
                    }
                    """.trimIndent(),
                ),
        )
        val removedDm = client.removeDirectMessageReaction("bob", "dm-7", "❤️", "dm-tok")
        val removedDmReq = server.takeRequest()
        assertEquals("DELETE", removedDmReq.method)
        assertEquals("/api/v1/direct-messages/bob/messages/dm-7/reactions/%E2%9D%A4%EF%B8%8F", removedDmReq.path)
        assertEquals("no-store", removedDmReq.getHeader("Cache-Control"))
        assertEquals(0, removedDm.count)
        assertFalse(removedDm.toString().contains("dm-7"))

        val dmReactionEvent = PublicEvent(
            id = 0L,
            type = PublicEvent.TYPE_MESSAGE_REACTIONS_UPDATED,
            reaction = MessageReactionsUpdatedPayload(
                messageId = "dm-7",
                scope = "direct",
                peerIdentity = "bob",
                emoji = "👍",
                count = 1,
                actor = "alice",
                action = "added",
            ),
        )
        assertTrue(MumboApiClient.isEphemeralPrivateEvent(dmReactionEvent))
        assertFalse(dmReactionEvent.reaction.toString().contains("bob"))
        assertFalse(dmReactionEvent.reaction.toString().contains("alice"))

        val chReactionEvent = dmReactionEvent.copy(
            id = 42L,
            reaction = dmReactionEvent.reaction?.copy(scope = "channel", channelId = "general", peerIdentity = null),
        )
        assertFalse(MumboApiClient.isEphemeralPrivateEvent(chReactionEvent))
    }
}
