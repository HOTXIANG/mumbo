package com.mumbo.core.network

import kotlinx.serialization.SerialName
import kotlinx.serialization.Serializable

// Control plane DTOs aligned with protocol/openapi.yaml.

@Serializable
data class HealthResponse(
    val status: String,
)

@Serializable
data class ServerInfo(
    val name: String,
    val version: String,
    @SerialName("protocol_version")
    val protocolVersion: String,
    @SerialName("livekit_url")
    val livekitUrl: String,
    @SerialName("root_channel_id")
    val rootChannelId: String,
    @SerialName("channel_count")
    val channelCount: Int,
    @SerialName("mcp_endpoint")
    val mcpEndpoint: String? = null,
)

@Serializable
data class Channel(
    val id: String,
    @SerialName("parent_id")
    val parentId: String? = null,
    val name: String,
    val description: String = "",
    val position: Int = 0,
    @SerialName("max_users")
    val maxUsers: Int = 0,
    @SerialName("room_name")
    val roomName: String,
    @SerialName("created_at")
    val createdAt: String,
)

@Serializable
data class ChannelListResponse(
    val channels: List<Channel>,
)

@Serializable
data class CreateChannelRequest(
    @SerialName("parent_id")
    val parentId: String = "root",
    val name: String,
    val description: String = "",
    val position: Int = 0,
    @SerialName("max_users")
    val maxUsers: Int = 0,
)

@Serializable
data class CreateTokenRequest(
    val identity: String,
    @SerialName("display_name")
    val displayName: String = "",
    val metadata: String = "",
)

@Serializable
data class JoinTokenResponse(
    val url: String,
    val token: String,
    @SerialName("channel_id")
    val channelId: String,
    @SerialName("room_name")
    val roomName: String,
    val identity: String,
    @SerialName("display_name")
    val displayName: String,
    @SerialName("expires_at")
    val expiresAt: String,
) {
    /** Redacts the raw signed JWT from accidental log/exception formatting. */
    override fun toString(): String {
        return "JoinTokenResponse(url=$url, token=<redacted>, channelId=$channelId, " +
            "roomName=$roomName, identity=$identity, displayName=$displayName, expiresAt=$expiresAt)"
    }
}

@Serializable
data class PresenceParticipant(
    val identity: String,
    @SerialName("display_name")
    val displayName: String,
    @SerialName("channel_id")
    val channelId: String,
    @SerialName("room_name")
    val roomName: String,
    @SerialName("is_muted")
    val isMuted: Boolean = false,
    @SerialName("joined_at")
    val joinedAt: String,
)

@Serializable
data class PresenceResponse(
    val participants: List<PresenceParticipant>,
)

/**
 * Public real-time event frame emitted over `GET /api/v1/events` (SSE).
 * Matches `server/internal/api/events_stream.go`. Contains only public channel
 * metadata and participant presence snapshots — never secrets, JWTs, or admin telemetry.
 */
@Serializable
data class PublicEvent(
    val id: Long,
    val timestamp: String,
    val type: String,
    @SerialName("channel_id")
    val channelId: String? = null,
    @SerialName("room_name")
    val roomName: String? = null,
    val identity: String? = null,
    val action: String? = null,
    val channel: Channel? = null,
    val participants: List<PresenceParticipant>? = null,
) {
    companion object {
        const val TYPE_CHANNEL_CREATED = "channel_created"
        const val TYPE_CHANNEL_UPDATED = "channel_updated"
        const val TYPE_CHANNEL_DELETED = "channel_deleted"
        const val TYPE_PRESENCE_UPDATED = "presence_updated"
    }
}

/** Parsed Server-Sent Event frame prior to JSON decoding. */
data class SseEventFrame(
    val id: String? = null,
    val event: String? = null,
    val data: String,
    val retryMillis: Long? = null,
)

@Serializable
data class ErrorDetail(
    val code: String,
    val message: String,
)

@Serializable
data class ErrorResponse(
    val error: ErrorDetail,
)

// Client-side bookmark model for saved Mumbo servers.

@Serializable
data class ServerBookmark(
    val id: String,
    val name: String,
    val baseUrl: String,
    val identity: String,
    val displayName: String,
) {
    companion object {
        /**
         * Default bookmark targeting a local `mumbo-server` instance from the Android emulator
         * (`10.0.2.2` maps to host loopback `127.0.0.1`). For physical devices using
         * `adb reverse tcp:8080 tcp:8080`, change to `http://127.0.0.1:8080`.
         */
        val LOCAL_DEV_DEFAULT = ServerBookmark(
            id = "00000000-0000-0000-0000-000000000001",
            name = "Local Dev",
            baseUrl = "http://10.0.2.2:8080",
            identity = "mumbo-android",
            displayName = "Android User",
        )
    }
}
