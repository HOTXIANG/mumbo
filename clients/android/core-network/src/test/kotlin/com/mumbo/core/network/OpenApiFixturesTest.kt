package com.mumbo.core.network

import java.io.File
import kotlinx.serialization.SerializationException
import kotlinx.serialization.decodeFromString
import kotlinx.serialization.encodeToString
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.jsonObject
import kotlinx.serialization.json.jsonPrimitive
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertTrue
import org.junit.Assert.fail
import org.junit.Test

class OpenApiFixturesTest {
    private val json = MumboApiClient.defaultJson()

    private fun loadFixture(name: String): String {
        var dir: File? = File(System.getProperty("user.dir") ?: ".").canonicalFile
        while (dir != null) {
            val candidate = File(dir, "protocol/fixtures/$name")
            if (candidate.isFile) {
                return candidate.readText(Charsets.UTF_8)
            }
            dir = dir.parentFile
        }
        error("Could not locate protocol/fixtures/$name from ${System.getProperty("user.dir")}")
    }

    private fun withoutKey(raw: String, key: String): String {
        val obj = json.parseToJsonElement(raw).jsonObject
        assertTrue("expected fixture to contain key '$key'", obj.containsKey(key))
        return JsonObject(obj.filterKeys { it != key }).toString()
    }

    private inline fun <reified T> assertDecodingFails(raw: String) {
        try {
            json.decodeFromString<T>(raw)
            fail("Expected SerializationException when decoding malformed payload")
        } catch (_: SerializationException) {
            // Expected.
        }
    }

    @Test
    fun `server_info fixture round-trips and rejects missing required field`() {
        val raw = loadFixture("server_info.json")
        val decoded = json.decodeFromString<ServerInfo>(raw)
        assertEquals("Mumbo", decoded.name)
        assertEquals("0.1.0", decoded.version)
        assertEquals("1", decoded.protocolVersion)
        assertEquals("ws://localhost:7880", decoded.livekitUrl)
        assertEquals("root", decoded.rootChannelId)
        assertEquals(3, decoded.channelCount)
        assertEquals("/mcp", decoded.mcpEndpoint)

        val roundTripped = json.decodeFromString<ServerInfo>(json.encodeToString(decoded))
        assertEquals(decoded, roundTripped)

        assertDecodingFails<ServerInfo>(withoutKey(raw, "livekit_url"))
    }

    @Test
    fun `channel fixture round-trips and rejects missing required field`() {
        val raw = loadFixture("channel.json")
        val decoded = json.decodeFromString<Channel>(raw)
        assertEquals("general", decoded.id)
        assertEquals("root", decoded.parentId)
        assertEquals("General", decoded.name)
        assertEquals("mumbo-general", decoded.roomName)
        assertEquals("2026-12-24T12:00:00Z", decoded.createdAt)

        val roundTripped = json.decodeFromString<Channel>(json.encodeToString(decoded))
        assertEquals(decoded, roundTripped)

        assertDecodingFails<Channel>(withoutKey(raw, "room_name"))
    }

    @Test
    fun `join_token_response fixture round-trips and rejects missing required field`() {
        val raw = loadFixture("join_token_response.json")
        val decoded = json.decodeFromString<JoinTokenResponse>(raw)
        assertEquals("general", decoded.channelId)
        assertEquals("mumbo-general", decoded.roomName)
        assertEquals("alice", decoded.identity)
        assertEquals("Alice", decoded.displayName)
        assertEquals("synthetic-test-token-not-a-jwt", decoded.token)
        assertEquals("voice", decoded.audioProfile)
        assertEquals(AudioProfilePreset("voice", 128_000), decoded.audioPreset)
        assertFalse(decoded.toString().contains(decoded.token))
        val legacy = json.decodeFromString<JoinTokenResponse>(
            withoutKey(withoutKey(raw, "audio_profile"), "audio_preset"),
        )
        assertEquals(decoded.copy(audioProfile = null, audioPreset = null), legacy)

        val roundTripped = json.decodeFromString<JoinTokenResponse>(json.encodeToString(decoded))
        assertEquals(decoded, roundTripped)

        assertDecodingFails<JoinTokenResponse>(withoutKey(raw, "token"))
    }

    @Test
    fun `presence_response fixture round-trips and rejects missing required field`() {
        val raw = loadFixture("presence_response.json")
        val decoded = json.decodeFromString<PresenceResponse>(raw)
        assertEquals(2, decoded.participants.size)
        assertEquals("alice", decoded.participants[0].identity)
        assertFalse(decoded.participants[0].isMuted)
        assertEquals("bob", decoded.participants[1].identity)
        assertTrue(decoded.participants[1].isMuted)

        val roundTripped = json.decodeFromString<PresenceResponse>(json.encodeToString(decoded))
        assertEquals(decoded, roundTripped)

        assertDecodingFails<PresenceResponse>(withoutKey(raw, "participants"))
    }

    @Test
    fun `error_response fixture round-trips and rejects missing required field`() {
        val raw = loadFixture("error_response.json")
        val decoded = json.decodeFromString<ErrorResponse>(raw)
        assertEquals("channel_not_found", decoded.error.code)
        assertEquals("channel not found", decoded.error.message)

        val roundTripped = json.decodeFromString<ErrorResponse>(json.encodeToString(decoded))
        assertEquals(decoded, roundTripped)

        assertDecodingFails<ErrorResponse>(withoutKey(raw, "error"))
    }

    @Test
    fun `sse event fixtures deserialize and reject missing required field`() {
        val created = json.decodeFromString<PublicEvent>(loadFixture("sse_channel_created.json"))
        assertEquals(10L, created.id)
        assertEquals(PublicEvent.TYPE_CHANNEL_CREATED, created.type)
        assertEquals("mumbo-general", created.channel?.roomName)

        val updated = json.decodeFromString<PublicEvent>(loadFixture("sse_channel_updated.json"))
        assertEquals(11L, updated.id)
        assertEquals(PublicEvent.TYPE_CHANNEL_UPDATED, updated.type)
        assertEquals("General Lounge", updated.channel?.name)

        val deleted = json.decodeFromString<PublicEvent>(loadFixture("sse_channel_deleted.json"))
        assertEquals(12L, deleted.id)
        assertEquals(PublicEvent.TYPE_CHANNEL_DELETED, deleted.type)
        assertEquals("temp-room", deleted.channelId)

        val presenceRaw = loadFixture("sse_presence_updated.json")
        val presence = json.decodeFromString<PublicEvent>(presenceRaw)
        assertEquals(13L, presence.id)
        assertEquals(PublicEvent.TYPE_PRESENCE_UPDATED, presence.type)
        assertEquals(1, presence.participants?.size)
        assertEquals("alice", presence.participants?.first()?.identity)

        val messageObj = json.parseToJsonElement(loadFixture("sse_message_created.json")).jsonObject
        assertEquals("message_created", messageObj["type"]?.jsonPrimitive?.content)
        assertNotNull(messageObj["message"]?.jsonObject?.get("id"))

        assertDecodingFails<PublicEvent>(withoutKey(presenceRaw, "type"))
    }
}
