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

// Image attachments & channel messages aligned with protocol/openapi.yaml.

@Serializable
enum class AttachmentVariant(val wireValue: String) {
    @SerialName("original")
    ORIGINAL("original"),

    @SerialName("thumb")
    THUMB("thumb"),
}

object AttachmentUploadLimits {
    const val MAX_UPLOAD_BYTES: Int = 10 * 1024 * 1024 // 10 MiB
    const val MAX_DOWNLOAD_BYTES: Int = 12 * 1024 * 1024 // 12 MiB safety cap
    const val MAX_IMAGE_DIMENSION: Int = 2048
    const val DEFAULT_JPEG_QUALITY: Int = 82
    const val MIN_JPEG_QUALITY: Int = 35
    const val MAX_ATTACHMENTS_PER_MESSAGE: Int = 10

    val ALLOWED_MIME_TYPES: Set<String> = setOf(
        "image/jpeg",
        "image/png",
        "image/gif",
        "image/webp",
    )
}

private val ATTACHMENT_ID_REGEX = Regex("^att_[0-9a-f]{32}$")

/** Validates that [id] matches the server attachment ID pattern `^att_[0-9a-f]{32}$`. */
fun isValidAttachmentId(id: String): Boolean = ATTACHMENT_ID_REGEX.matches(id)

@Serializable
data class AttachmentResponse(
    val id: String,
    @SerialName("mime_type")
    val mimeType: String,
    val width: Int,
    val height: Int,
    @SerialName("size_bytes")
    val sizeBytes: Long,
    val url: String,
    @SerialName("thumb_url")
    val thumbUrl: String,
    @SerialName("created_at")
    val createdAt: String,
    @SerialName("expires_at")
    val expiresAt: String? = null,
)

sealed class AttachmentDownloadResult {
    data class Data(
        val bytes: ByteArray,
        val mimeType: String,
        val eTag: String?,
    ) : AttachmentDownloadResult() {
        override fun equals(other: Any?): Boolean {
            if (this === other) return true
            if (other !is Data) return false
            return mimeType == other.mimeType &&
                eTag == other.eTag &&
                bytes.contentEquals(other.bytes)
        }

        override fun hashCode(): Int {
            var result = bytes.contentHashCode()
            result = 31 * result + mimeType.hashCode()
            result = 31 * result + (eTag?.hashCode() ?: 0)
            return result
        }

        override fun toString(): String {
            return "AttachmentDownloadResult.Data(size=${bytes.size}, mimeType=$mimeType, eTag=$eTag)"
        }
    }

    data object NotModified : AttachmentDownloadResult()
}

@Serializable
data class CreateMessageRequest(
    @SerialName("client_msg_id")
    val clientMsgId: String,
    @SerialName("sender_identity")
    val senderIdentity: String? = null,
    @SerialName("sender_display_name")
    val senderDisplayName: String? = null,
    val body: String = "",
    val format: String = "plain",
    @SerialName("reply_to_id")
    val replyToId: String? = null,
    @SerialName("attachment_ids")
    val attachmentIds: List<String> = emptyList(),
)

@Serializable
data class MessageDto(
    val id: String,
    val seq: Long = 0L,
    @SerialName("client_msg_id")
    val clientMsgId: String = "",
    val scope: String = "channel",
    @SerialName("channel_id")
    val channelId: String = "",
    @SerialName("sender_identity")
    val senderIdentity: String = "",
    @SerialName("sender_display_name")
    val senderDisplayName: String = "",
    @SerialName("recipient_identity")
    val recipientIdentity: String? = null,
    val body: String = "",
    val format: String = "plain",
    @SerialName("reply_to_id")
    val replyToId: String? = null,
    @SerialName("tree_root_id")
    val treeRootId: String? = null,
    @SerialName("attachment_ids")
    val attachmentIds: List<String> = emptyList(),
    @SerialName("created_at")
    val createdAt: String = "",
)

@Serializable
data class MessageMutationResponse(
    val message: MessageDto,
    val deduplicated: Boolean = false,
)

@Serializable
data class ReadCursorDto(
    val identity: String,
    @SerialName("channel_id")
    val channelId: String,
    @SerialName("last_read_message_id")
    val lastReadMessageId: String,
    @SerialName("unread_count")
    val unreadCount: Int = 0,
    @SerialName("updated_at")
    val updatedAt: String = "",
)

@Serializable
data class MessageListResponse(
    val messages: List<MessageDto>,
    @SerialName("next_cursor")
    val nextCursor: String? = null,
    @SerialName("has_more")
    val hasMore: Boolean = false,
    @SerialName("read_cursor")
    val readCursor: ReadCursorDto? = null,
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
