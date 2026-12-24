package com.mumbo.core.mcp

import java.io.File
import kotlinx.serialization.SerializationException
import kotlinx.serialization.decodeFromString
import kotlinx.serialization.encodeToString
import kotlinx.serialization.json.Json
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.jsonObject
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Assert.fail
import org.junit.Test

class MediaQoSFixtureTest {
    private val json = Json { ignoreUnknownKeys = true }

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

    @Test
    fun `media_qos_snapshot fixture round-trips and rejects missing required field`() {
        val raw = loadFixture("media_qos_snapshot.json")
        val decoded = json.decodeFromString<MediaQoSSnapshot>(raw)
        assertEquals(MediaConnectionQuality.EXCELLENT, decoded.connectionQuality)
        assertEquals(MediaTransportType.UDP, decoded.transportType)
        assertEquals(MediaICEState.CONNECTED, decoded.iceState)
        assertEquals("audio/opus", decoded.audioCodec)
        assertEquals(18.5, decoded.rttMs)
        assertEquals(0.004, decoded.packetLossRatio)

        val roundTripped = json.decodeFromString<MediaQoSSnapshot>(json.encodeToString(decoded))
        assertEquals(decoded, roundTripped)

        val obj = json.parseToJsonElement(raw).jsonObject
        assertTrue(obj.containsKey("updated_at"))
        val mutated = JsonObject(obj.filterKeys { it != "updated_at" }).toString()
        try {
            json.decodeFromString<MediaQoSSnapshot>(mutated)
            fail("Expected SerializationException when updated_at is missing")
        } catch (_: SerializationException) {
            // Expected.
        }
    }
}
