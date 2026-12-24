package com.mumbo.core.voice

import kotlinx.serialization.json.Json
import java.text.SimpleDateFormat
import java.util.Locale
import java.util.TimeZone
import java.util.UUID

/**
 * Validates inbound `mumbo.channel.switch` LiveKit RPC commands against caller identity,
 * TTL cap (`<= 60s`), expiration, and bounded UUID replay deduplication.
 *
 * Uses API 24-safe epoch millisecond parsing (no `java.time` desugaring dependency).
 */
class ChannelSwitchValidator(
    private val allowedCallers: Set<String> = emptySet(),
    private val maxSeenIds: Int = DEFAULT_MAX_SEEN_IDS,
    private val clockMillis: () -> Long = System::currentTimeMillis,
    private val json: Json = Json { ignoreUnknownKeys = true },
) {
    private val lock = Any()
    private val seenRequestIds = ArrayDeque<String>()

    sealed interface ValidationResult {
        data class Accepted(val command: ChannelSwitchCommand) : ValidationResult
        data class Rejected(val ack: ChannelSwitchAck) : ValidationResult
    }

    fun validate(callerIdentity: String?, rawPayload: String): ValidationResult {
        val caller = callerIdentity?.trim().orEmpty()
        if (allowedCallers.isNotEmpty() && caller !in allowedCallers) {
            return ValidationResult.Rejected(
                ChannelSwitchAck(
                    accepted = false,
                    requestId = "",
                    errorCode = "unauthorized_caller",
                    message = "Caller is not permitted to invoke $RPC_METHOD",
                ),
            )
        }

        val command = try {
            json.decodeFromString(ChannelSwitchCommand.serializer(), rawPayload)
        } catch (_: Exception) {
            return ValidationResult.Rejected(
                ChannelSwitchAck(
                    accepted = false,
                    requestId = "",
                    errorCode = "invalid_payload",
                    message = "Malformed $RPC_METHOD payload",
                ),
            )
        }

        val reqId = command.requestId.trim()
        if (reqId.isEmpty() || !isValidUuid(reqId)) {
            return reject(reqId, "invalid_request_id", "request_id must be a valid UUID")
        }

        if (command.targetChannelId.isBlank() ||
            command.targetRoomName.isBlank() ||
            command.url.isBlank() ||
            command.token.isBlank()
        ) {
            return reject(
                reqId,
                "missing_fields",
                "target_channel_id, target_room_name, url, and token are required",
            )
        }

        val issuedAtMs = parseIsoUtcMillis(command.issuedAt)
            ?: return reject(reqId, "invalid_timestamp", "issued_at must be valid ISO-8601 UTC")
        val expiresAtMs = parseIsoUtcMillis(command.expiresAt)
            ?: return reject(reqId, "invalid_timestamp", "expires_at must be valid ISO-8601 UTC")

        val ttlMs = expiresAtMs - issuedAtMs
        if (ttlMs <= 0L || ttlMs > MAX_TTL_MS) {
            return reject(reqId, "invalid_ttl", "Token TTL must be positive and <= 60s")
        }

        val nowMs = clockMillis()
        if (expiresAtMs <= nowMs) {
            return reject(reqId, "expired", "Channel switch command has expired")
        }

        synchronized(lock) {
            if (reqId in seenRequestIds) {
                return reject(reqId, "duplicate_request", "Duplicate request_id rejected")
            }
            if (seenRequestIds.size >= maxSeenIds) {
                seenRequestIds.removeFirst()
            }
            seenRequestIds.addLast(reqId)
        }

        return ValidationResult.Accepted(command)
    }

    fun clearHistory() {
        synchronized(lock) {
            seenRequestIds.clear()
        }
    }

    private fun reject(requestId: String, code: String, message: String): ValidationResult.Rejected =
        ValidationResult.Rejected(
            ChannelSwitchAck(
                accepted = false,
                requestId = requestId,
                errorCode = code,
                message = message,
            ),
        )

    private fun parseIsoUtcMillis(raw: String): Long? {
        val trimmed = raw.trim()
        if (trimmed.isEmpty()) return null
        val normalized = trimmed.replace(Regex("(\\.\\d{3})\\d+"), "$1")
        val patterns = arrayOf(
            "yyyy-MM-dd'T'HH:mm:ss.SSS'Z'",
            "yyyy-MM-dd'T'HH:mm:ss'Z'",
            "yyyy-MM-dd'T'HH:mm:ss.SSSXXX",
            "yyyy-MM-dd'T'HH:mm:ssXXX",
        )
        for (pattern in patterns) {
            val parsed = runCatching {
                SimpleDateFormat(pattern, Locale.US).apply {
                    isLenient = false
                    timeZone = TimeZone.getTimeZone("UTC")
                }.parse(normalized)?.time
            }.getOrNull()
            if (parsed != null) return parsed
        }
        return null
    }

    private fun isValidUuid(value: String): Boolean = runCatching { UUID.fromString(value) }.isSuccess

    companion object {
        const val RPC_METHOD = "mumbo.channel.switch"
        const val DEFAULT_MAX_SEEN_IDS = 128
        const val MAX_TTL_MS: Long = 60_000L
    }
}
