package com.mumbo.core.voice

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

class ChannelSwitchValidatorTest {

    private val baseTimeMs = 1_766_577_600_000L // 2025-12-24T12:00:00Z

    private fun payload(
        requestId: String = "550e8400-e29b-41d4-a716-446655440000",
        issuedAt: String = "2025-12-24T12:00:00Z",
        expiresAt: String = "2025-12-24T12:00:45Z",
        token: String = "eyJhbGciOiJIUzI1NiJ9.supersecret.sig",
        targetChannelId: String = "lobby",
        targetRoomName: String = "mumbo-lobby",
    ): String = """
        {
          "request_id": "$requestId",
          "source_room": "mumbo-general",
          "target_channel_id": "$targetChannelId",
          "target_room_name": "$targetRoomName",
          "url": "ws://localhost:7880",
          "token": "$token",
          "reason": "admin_move",
          "issued_at": "$issuedAt",
          "expires_at": "$expiresAt"
        }
    """.trimIndent()

    @Test
    fun `accepts valid command and rejects duplicate request_id replay`() {
        val validator = ChannelSwitchValidator(
            allowedCallers = setOf("mumbo-control-plane"),
            clockMillis = { baseTimeMs + 5_000L },
        )

        val first = validator.validate("mumbo-control-plane", payload())
        assertTrue(first is ChannelSwitchValidator.ValidationResult.Accepted)
        val cmd = (first as ChannelSwitchValidator.ValidationResult.Accepted).command
        assertEquals("lobby", cmd.targetChannelId)
        assertFalse(cmd.toString().contains("supersecret"))
        assertTrue(cmd.toString().contains("<redacted>"))

        val replay = validator.validate("mumbo-control-plane", payload())
        assertTrue(replay is ChannelSwitchValidator.ValidationResult.Rejected)
        assertEquals(
            "duplicate_request",
            (replay as ChannelSwitchValidator.ValidationResult.Rejected).ack.errorCode,
        )
    }

    @Test
    fun `rejects unauthorized caller`() {
        val validator = ChannelSwitchValidator(
            allowedCallers = setOf("mumbo-control-plane"),
            clockMillis = { baseTimeMs + 5_000L },
        )
        val result = validator.validate("mallory", payload())
        assertTrue(result is ChannelSwitchValidator.ValidationResult.Rejected)
        assertEquals(
            "unauthorized_caller",
            (result as ChannelSwitchValidator.ValidationResult.Rejected).ack.errorCode,
        )
    }

    @Test
    fun `rejects TTL exceeding 60 seconds`() {
        val validator = ChannelSwitchValidator(clockMillis = { baseTimeMs + 5_000L })
        val result = validator.validate(
            "server",
            payload(
                issuedAt = "2025-12-24T12:00:00Z",
                expiresAt = "2025-12-24T12:01:30Z",
            ),
        )
        assertTrue(result is ChannelSwitchValidator.ValidationResult.Rejected)
        assertEquals(
            "invalid_ttl",
            (result as ChannelSwitchValidator.ValidationResult.Rejected).ack.errorCode,
        )
    }

    @Test
    fun `rejects expired command`() {
        val validator = ChannelSwitchValidator(clockMillis = { baseTimeMs + 60_000L })
        val result = validator.validate(
            "server",
            payload(
                issuedAt = "2025-12-24T12:00:00Z",
                expiresAt = "2025-12-24T12:00:30Z",
            ),
        )
        assertTrue(result is ChannelSwitchValidator.ValidationResult.Rejected)
        assertEquals(
            "expired",
            (result as ChannelSwitchValidator.ValidationResult.Rejected).ack.errorCode,
        )
    }

    @Test
    fun `rejects non-UUID request_id and malformed json`() {
        val validator = ChannelSwitchValidator(clockMillis = { baseTimeMs + 5_000L })
        val badId = validator.validate("server", payload(requestId = "not-a-uuid"))
        assertEquals(
            "invalid_request_id",
            (badId as ChannelSwitchValidator.ValidationResult.Rejected).ack.errorCode,
        )

        val badJson = validator.validate("server", "{broken")
        assertEquals(
            "invalid_payload",
            (badJson as ChannelSwitchValidator.ValidationResult.Rejected).ack.errorCode,
        )
    }
}
