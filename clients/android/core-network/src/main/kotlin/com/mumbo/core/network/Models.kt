package com.mumbo.core.network

import kotlinx.serialization.KSerializer
import kotlinx.serialization.SerialName
import kotlinx.serialization.Serializable
import kotlinx.serialization.descriptors.PrimitiveKind
import kotlinx.serialization.descriptors.PrimitiveSerialDescriptor
import kotlinx.serialization.descriptors.SerialDescriptor
import kotlinx.serialization.encodeToString
import kotlinx.serialization.encoding.Decoder
import kotlinx.serialization.encoding.Encoder
import kotlinx.serialization.json.Json
import kotlinx.serialization.json.JsonArray
import kotlinx.serialization.json.JsonElement
import kotlinx.serialization.json.JsonObject
import java.text.SimpleDateFormat
import java.util.Locale
import java.util.TimeZone
import kotlin.math.abs

// Control plane DTOs aligned with protocol/openapi.yaml.

@Serializable
data class HealthResponse(
    val status: String,
)

@Serializable
data class PublicStatusResponse(
    val status: String,
    val version: String,
    @SerialName("channel_count")
    val channelCount: Int,
    @SerialName("active_users")
    val activeUsers: Int? = null,
    @SerialName("max_users")
    val maxUsers: Int? = null,
    @SerialName("allow_anonymous")
    val allowAnonymous: Boolean,
    @SerialName("server_loopback_enabled")
    val serverLoopbackEnabled: Boolean? = null,
    @SerialName("server_time")
    val serverTime: String,
)

@Serializable
data class RetentionPolicyInfo(
    @SerialName("message_retention_seconds")
    val messageRetentionSeconds: Long,
    @SerialName("attachment_retention_seconds")
    val attachmentRetentionSeconds: Long,
    @SerialName("max_retention_seconds")
    val maxRetentionSeconds: Long,
)

@Serializable
data class ServerCapabilities(
    @SerialName("server_audio_mix")
    val serverAudioMix: Boolean = false,
    @SerialName("default_downlink_audio_mode")
    val defaultDownlinkAudioMode: DownlinkAudioMode = DownlinkAudioMode.Direct,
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
    @SerialName("retention_policy")
    val retentionPolicy: RetentionPolicyInfo? = null,
    @SerialName("auth_mode")
    val authMode: String? = null,
    @SerialName("allow_local_accounts")
    val allowLocalAccounts: Boolean? = null,
    @SerialName("guest_direct_messages")
    val guestDirectMessages: Boolean? = null,
    @SerialName("admin_api_available")
    val adminApiAvailable: Boolean? = null,
    val capabilities: ServerCapabilities? = null,
) {
    val normalizedAuthMode: String?
        get() = authMode?.trim()?.lowercase(java.util.Locale.US)?.takeIf { it.isNotEmpty() }

    val requiresPassphraseForAccountRegistration: Boolean
        get() = normalizedAuthMode == "passphrase"

    val requiresInviteForAccountRegistration: Boolean
        get() = normalizedAuthMode == "invite_only"

    val areLocalAccountsExplicitlyDisabled: Boolean
        get() = allowLocalAccounts == false

    val areGuestDirectMessagesExplicitlyDisabled: Boolean
        get() = guestDirectMessages == false

    val isAdminApiExplicitlyUnavailable: Boolean
        get() = adminApiAvailable == false

    val supportsServerAudioMix: Boolean
        get() = capabilities?.serverAudioMix == true

    val defaultDownlinkAudioMode: DownlinkAudioMode
        get() = if (supportsServerAudioMix) {
            capabilities?.defaultDownlinkAudioMode ?: DownlinkAudioMode.Mixed
        } else {
            DownlinkAudioMode.Direct
        }
}

// ---- Account Authentication & Capabilities (protocol/openapi.yaml) ----

enum class AccountAuthMode(val wireValue: String, val displayTitle: String) {
    LOCAL_LOGIN("local_login", "Sign In"),
    LOCAL_REGISTER("local_register", "Create Account"),
    INVITE("invite", "Invite Code"),
    PASSPHRASE("passphrase", "Passphrase"),
}

/**
 * Client-side input validation matching `server/internal/auth/service.go`
 * (`validateUsername` and password rules).
 */
object AccountAuthValidation {
    const val MIN_USERNAME_LENGTH = 3
    const val MAX_USERNAME_LENGTH = 64
    const val MIN_PASSWORD_LENGTH = 8
    const val MAX_PASSWORD_LENGTH = 128

    fun normalizedUsername(raw: String): String =
        raw.trim().lowercase(java.util.Locale.ROOT)

    fun validateUsername(raw: String): String? {
        val normalized = normalizedUsername(raw)
        if (normalized.length < MIN_USERNAME_LENGTH) {
            return "Username must be at least 3 characters."
        }
        if (normalized.length > MAX_USERNAME_LENGTH) {
            return "Username must be 64 characters or fewer."
        }
        for (ch in normalized) {
            val isLowerAlpha = ch in 'a'..'z'
            val isDigit = ch in '0'..'9'
            val isAllowedPunct = ch == '_' || ch == '-' || ch == '.'
            if (!isLowerAlpha && !isDigit && !isAllowedPunct) {
                return "Username may only contain letters, numbers, '_', '-', and '.'."
            }
        }
        return null
    }

    fun validateRegistrationPassword(raw: String): String? {
        if (raw.length < MIN_PASSWORD_LENGTH) {
            return "Password must be at least 8 characters."
        }
        if (raw.length > MAX_PASSWORD_LENGTH) {
            return "Password must be 128 characters or fewer."
        }
        return null
    }
}

/**
 * Static, privacy-safe copy for account auth and guest DM access denial.
 * Never echoes passwords, passphrases, invite codes, bearer tokens, peer IDs, or message bodies.
 */
object AccountAuthCopy {
    const val DIRECT_MESSAGES_REQUIRE_ACCOUNT = "Direct messages require a signed-in account."
    const val DIRECT_MESSAGE_FAILURE_REASON_SIGN_IN_REQUIRED = "Sign in required"
}

/**
 * Maps `POST /api/v1/auth/session` and auth endpoint errors to static, secret-free messages.
 */
object AccountAuthErrorMapper {
    fun userMessage(error: Throwable): String {
        val httpError = error as? MumboApiException.HttpError
            ?: return "Unable to reach the server. Please check your connection and try again."
        return when (httpError.code.trim().lowercase(java.util.Locale.US)) {
            "invalid_credentials" -> "Invalid username or password."
            "username_taken" -> "That username is already taken."
            "invalid_invite" -> "The invite code is invalid."
            "invite_required" -> "An invite code is required for this server."
            "invite_expired" -> "This invite code has expired."
            "invite_revoked" -> "This invite code has been revoked."
            "invite_exhausted" -> "This invite code has reached its usage limit."
            "local_accounts_disabled" -> "Local accounts are disabled on this server."
            "passphrase_required" -> "A server passphrase is required."
            "invalid_passphrase" -> "The server passphrase is incorrect."
            "invalid_request", "invalid_input" -> "Please check your details and try again."
            "rate_limited" -> "Too many attempts. Please wait and try again."
            "auth_unavailable" -> "Authentication is temporarily unavailable on this server."
            "federation_not_implemented" -> "External sign-in is not supported on this server."
            "refresh_token_reused", "session_revoked", "refresh_token_expired",
            "invalid_refresh_token", "unauthorized",
            -> "Your session has expired. Please sign in again."
            else -> "Authentication failed (HTTP ${httpError.statusCode})."
        }
    }
}

@Serializable
data class AuthUser(
    @SerialName("user_id")
    val userId: String,
    @SerialName("display_name")
    val displayName: String,
    val username: String = "",
    val provider: String = "guest",
    @SerialName("created_at")
    val createdAt: String = "",
    @SerialName("updated_at")
    val updatedAt: String = "",
    @SerialName("last_seen_at")
    val lastSeenAt: String = "",
)

@Serializable
data class AuthSessionRequest(
    val mode: String? = null,
    @SerialName("display_name")
    val displayName: String? = null,
    val passphrase: String? = null,
    @SerialName("invite_code")
    val inviteCode: String? = null,
    val username: String? = null,
    val password: String? = null,
) {
    override fun toString(): String =
        "AuthSessionRequest(mode=$mode, displayName=$displayName, username=$username, " +
            "passphrase=${if (passphrase.isNullOrEmpty()) "null" else "<redacted>"}, " +
            "inviteCode=${if (inviteCode.isNullOrEmpty()) "null" else "<redacted>"}, " +
            "password=${if (password.isNullOrEmpty()) "null" else "<redacted>"})"
}

@Serializable
data class AuthSessionResponse(
    val user: AuthUser,
    @SerialName("access_token")
    val accessToken: String,
    @SerialName("access_expires_at")
    val accessExpiresAt: String,
    @SerialName("refresh_token")
    val refreshToken: String,
    @SerialName("refresh_expires_at")
    val refreshExpiresAt: String,
    @SerialName("family_id")
    val familyId: String,
    @SerialName("auth_method")
    val authMethod: String,
) {
    override fun toString(): String =
        "AuthSessionResponse(userId=${user.userId}, provider=${user.provider}, " +
            "authMethod=$authMethod, familyId=$familyId, accessExpiresAt=$accessExpiresAt, " +
            "refreshExpiresAt=$refreshExpiresAt, accessToken=<redacted>, refreshToken=<redacted>)"
}

@Serializable
data class AuthRefreshRequest(
    @SerialName("refresh_token")
    val refreshToken: String,
) {
    override fun toString(): String =
        "AuthRefreshRequest(refreshToken=<redacted>)"
}

@Serializable
data class AuthLogoutRequest(
    @SerialName("refresh_token")
    val refreshToken: String? = null,
) {
    override fun toString(): String =
        "AuthLogoutRequest(refreshToken=${if (refreshToken.isNullOrEmpty()) "null" else "<redacted>"})"
}

@Serializable
data class AuthMeResponse(
    val user: AuthUser,
    @SerialName("family_id")
    val familyId: String,
    @SerialName("access_expires_at")
    val accessExpiresAt: String,
    @SerialName("auth_method")
    val authMethod: String,
)

@Serializable
data class EffectivePermissions(
    val traverse: Boolean = true,
    val enter: Boolean = true,
    val speak: Boolean = true,
    @SerialName("text_message")
    val textMessage: Boolean = true,
    @SerialName("screen_share")
    val screenShare: Boolean = false,
    @SerialName("screen_share_audio")
    val screenShareAudio: Boolean = false,
    val camera: Boolean = false,
    @SerialName("write_acl")
    val writeAcl: Boolean = false,
    val move: Boolean = false,
    @SerialName("create_invite")
    val createInvite: Boolean = false,
    @SerialName("manage_messages")
    val manageMessages: Boolean = false,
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
    @SerialName("has_password")
    val hasPassword: Boolean = false,
    @SerialName("room_name")
    val roomName: String,
    @SerialName("created_at")
    val createdAt: String,
    @SerialName("my_permissions")
    val myPermissions: EffectivePermissions? = null,
    @SerialName("unread_count")
    val unreadCount: Int? = null,
    @SerialName("last_read_message_id")
    val lastReadMessageId: String? = null,
    @SerialName("voice_node_id")
    val voiceNodeId: String? = null,
    @SerialName("stream_node_id")
    val streamNodeId: String? = null,
    @SerialName("e2ee_enabled")
    val e2eeEnabled: Boolean = false,
    @SerialName("e2ee_mode")
    val e2eeMode: String? = null,
) {
    val isE2EEChannel: Boolean
        get() = e2eeEnabled ||
            (e2eeMode?.trim()?.lowercase(Locale.US)?.let { it.isNotEmpty() && it != "none" } == true)

    val normalizedVoiceNodeId: String?
        get() = voiceNodeId?.trim()?.takeIf { it.isNotEmpty() }

    val normalizedStreamNodeId: String?
        get() = streamNodeId?.trim()?.takeIf { it.isNotEmpty() }

    val isExplicitlySplitConfigured: Boolean
        get() {
            val stream = normalizedStreamNodeId ?: return false
            return stream != normalizedVoiceNodeId
        }
}

@Serializable
data class MoveChannelParticipantRequest(
    @SerialName("target_channel_id")
    val targetChannelId: String,
    val reason: String? = null,
    val password: String? = null,
) {
    /** Redacts target channel password from accidental log/exception formatting. */
    override fun toString(): String =
        "MoveChannelParticipantRequest(targetChannelId=$targetChannelId, " +
            "reason=${reason?.let { "<set>" } ?: "null"}, " +
            "password=${if (password != null) "<redacted>" else "null"})"

    companion object {
        const val MAX_IDENTITY_CODE_POINTS: Int = 128
        const val MAX_REASON_CODE_POINTS: Int = 256
    }
}

@Serializable
data class AdminMoveRequest(
    @SerialName("target_channel_id")
    val targetChannelId: String,
    val reason: String? = null,
)

@Serializable
data class MoveChannelParticipantResponse(
    @SerialName("room_name")
    val roomName: String,
    val identity: String,
    val action: String = "move",
    val reason: String? = null,
    val ok: Boolean = true,
    @SerialName("target_channel_id")
    val targetChannelId: String? = null,
    @SerialName("destination_room")
    val destinationRoom: String? = null,
    @SerialName("move_mode")
    val moveMode: String? = null,
    @SerialName("request_id")
    val requestId: String? = null,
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
    @SerialName("voice_node_id")
    val voiceNodeId: String? = null,
    @SerialName("stream_node_id")
    val streamNodeId: String? = null,
)

@Serializable
data class UpdateChannelRequest(
    val name: String? = null,
    val description: String? = null,
    val position: Int? = null,
    @SerialName("max_users")
    val maxUsers: Int? = null,
    @SerialName("parent_id")
    val parentId: String? = null,
    val temporary: Boolean? = null,
    @SerialName("allow_screen_share")
    val allowScreenShare: Boolean? = null,
    @SerialName("allow_video")
    val allowVideo: Boolean? = null,
    @SerialName("e2ee_enabled")
    val e2eeEnabled: Boolean? = null,
    @SerialName("voice_node_id")
    val voiceNodeId: String? = null,
    @SerialName("stream_node_id")
    val streamNodeId: String? = null,
)

// ---- Server-Side Mixed Downlink Audio (ADR-0009, protocol/openapi.yaml) ----

@Serializable(with = DownlinkAudioMode.Serializer::class)
enum class DownlinkAudioMode(val wireValue: String) {
    Mixed("mixed"),
    Direct("direct");

    companion object {
        /** Tolerantly decodes raw wire values; unknown strings degrade safely to [Direct]. */
        fun fromWireValue(raw: String?): DownlinkAudioMode =
            when (raw?.trim()?.lowercase(Locale.US)) {
                "mixed" -> Mixed
                "direct" -> Direct
                else -> Direct
            }
    }

    object Serializer : KSerializer<DownlinkAudioMode> {
        override val descriptor: SerialDescriptor =
            PrimitiveSerialDescriptor("DownlinkAudioMode", PrimitiveKind.STRING)

        override fun serialize(encoder: Encoder, value: DownlinkAudioMode) {
            encoder.encodeString(value.wireValue)
        }

        override fun deserialize(decoder: Decoder): DownlinkAudioMode =
            fromWireValue(decoder.decodeString())
    }
}

@Serializable(with = AudioMixReason.Serializer::class)
sealed class AudioMixReason(val wireValue: String) {
    data object Default : AudioMixReason("default")
    data object E2EE : AudioMixReason("e2ee")
    data object MixerUnavailable : AudioMixReason("mixer_unavailable")
    data object ClientOverride : AudioMixReason("client_override")
    data class Unknown(val rawValue: String) : AudioMixReason(rawValue)

    val isUnknown: Boolean
        get() = this is Unknown

    companion object {
        fun fromWireValue(raw: String?): AudioMixReason {
            val trimmed = raw?.trim().orEmpty()
            return when (trimmed.lowercase(Locale.US)) {
                "default" -> Default
                "e2ee" -> E2EE
                "mixer_unavailable" -> MixerUnavailable
                "client_override" -> ClientOverride
                else -> Unknown(trimmed)
            }
        }
    }

    object Serializer : KSerializer<AudioMixReason> {
        override val descriptor: SerialDescriptor =
            PrimitiveSerialDescriptor("AudioMixReason", PrimitiveKind.STRING)

        override fun serialize(encoder: Encoder, value: AudioMixReason) {
            encoder.encodeString(value.wireValue)
        }

        override fun deserialize(decoder: Decoder): AudioMixReason =
            fromWireValue(decoder.decodeString())
    }
}

@Serializable(with = AudioMixSyncState.Serializer::class)
enum class AudioMixSyncState(val wireValue: String) {
    Applied("applied"),
    Pending("pending"),
    Unavailable("unavailable");

    companion object {
        fun fromWireValue(raw: String?): AudioMixSyncState =
            when (raw?.trim()?.lowercase(Locale.US)) {
                "applied" -> Applied
                "pending" -> Pending
                "unavailable" -> Unavailable
                else -> Unavailable
            }
    }

    object Serializer : KSerializer<AudioMixSyncState> {
        override val descriptor: SerialDescriptor =
            PrimitiveSerialDescriptor("AudioMixSyncState", PrimitiveKind.STRING)

        override fun serialize(encoder: Encoder, value: AudioMixSyncState) {
            encoder.encodeString(value.wireValue)
        }

        override fun deserialize(decoder: Decoder): AudioMixSyncState =
            fromWireValue(decoder.decodeString())
    }
}

@Serializable
data class AudioMixDescriptor(
    val mode: DownlinkAudioMode = DownlinkAudioMode.Direct,
    val reason: AudioMixReason = AudioMixReason.MixerUnavailable,
    @SerialName("mixer_identity")
    val mixerIdentity: String = DEFAULT_MIXER_IDENTITY,
    @SerialName("mix_track_name")
    val mixTrackName: String = "",
    @SerialName("sample_rate_hz")
    val sampleRateHz: Int = DEFAULT_SAMPLE_RATE_HZ,
    val channels: Int = DEFAULT_CHANNELS,
) {
    val effectiveMixerIdentity: String
        get() = mixerIdentity.trim().ifEmpty { DEFAULT_MIXER_IDENTITY }

    fun resolvedMixTrackName(listenerIdentity: String): String {
        val clean = mixTrackName.trim()
        if (clean.isNotEmpty()) return clean
        return defaultMixTrackName(listenerIdentity)
    }

    companion object {
        const val DEFAULT_MIXER_IDENTITY: String = "mumbo-mixer"
        const val MIX_TRACK_PREFIX: String = "mumbo-mix:"
        const val DEFAULT_SAMPLE_RATE_HZ: Int = 48_000
        const val DEFAULT_CHANNELS: Int = 2

        fun defaultMixTrackName(listenerIdentity: String): String {
            val clean = listenerIdentity.trim()
            return if (clean.isEmpty()) "" else "$MIX_TRACK_PREFIX$clean"
        }
    }
}

@Serializable
data class SpeakerMixPreference(
    val volume: Double = DEFAULT_VOLUME,
    val muted: Boolean = false,
    val split: Boolean = false,
) {
    val isDefault: Boolean
        get() = !muted && !split && abs(clampedVolume(volume) - DEFAULT_VOLUME) <= 0.001

    fun sanitized(): SpeakerMixPreference = SpeakerMixPreference(
        volume = clampedVolume(volume),
        muted = muted,
        split = split,
    )

    companion object {
        const val MIN_VOLUME: Double = 0.0
        const val MAX_VOLUME: Double = 3.0
        const val DEFAULT_VOLUME: Double = 1.0
        const val MAX_SPEAKERS: Int = 128
        const val MAX_SPEAKER_KEY_UTF8_BYTES: Int = 128

        fun clampedVolume(raw: Double): Double =
            if (!raw.isFinite()) DEFAULT_VOLUME else raw.coerceIn(MIN_VOLUME, MAX_VOLUME)

        fun isValidSpeakerKey(
            key: String,
            mixerIdentity: String = AudioMixDescriptor.DEFAULT_MIXER_IDENTITY,
        ): Boolean {
            if (key.isEmpty()) return false
            if (key.first().isWhitespace() || key.last().isWhitespace()) return false
            if (key.any { it.code <= 0x1F || it.code == 0x7F }) return false
            val utf8Bytes = key.toByteArray(Charsets.UTF_8).size
            if (utf8Bytes < 1 || utf8Bytes > MAX_SPEAKER_KEY_UTF8_BYTES) return false
            if (key.equals(AudioMixDescriptor.DEFAULT_MIXER_IDENTITY, ignoreCase = true)) return false
            val cleanMixer = mixerIdentity.trim()
            if (cleanMixer.isNotEmpty() && key.equals(cleanMixer, ignoreCase = true)) return false
            return true
        }

        fun sanitizedSpeakerMap(
            speakers: Map<String, SpeakerMixPreference>,
            mixerIdentity: String = AudioMixDescriptor.DEFAULT_MIXER_IDENTITY,
        ): Map<String, SpeakerMixPreference> {
            val out = LinkedHashMap<String, SpeakerMixPreference>()
            for ((rawKey, pref) in speakers) {
                if (out.size >= MAX_SPEAKERS) break
                if (!isValidSpeakerKey(rawKey, mixerIdentity)) continue
                val clean = pref.sanitized()
                if (!clean.isDefault) {
                    out[rawKey] = clean
                }
            }
            return out
        }
    }
}

@Serializable
data class AudioMixPreferences(
    @SerialName("channel_id")
    val channelId: String,
    @SerialName("room_name")
    val roomName: String = "",
    @SerialName("listener_identity")
    val listenerIdentity: String = "",
    val mode: DownlinkAudioMode = DownlinkAudioMode.Direct,
    val reason: AudioMixReason = AudioMixReason.MixerUnavailable,
    @SerialName("preferred_mode")
    val preferredMode: DownlinkAudioMode? = null,
    @SerialName("mixer_identity")
    val mixerIdentity: String = AudioMixDescriptor.DEFAULT_MIXER_IDENTITY,
    @SerialName("mix_track_name")
    val mixTrackName: String = "",
    @SerialName("sample_rate_hz")
    val sampleRateHz: Int = AudioMixDescriptor.DEFAULT_SAMPLE_RATE_HZ,
    val channels: Int = AudioMixDescriptor.DEFAULT_CHANNELS,
    val speakers: Map<String, SpeakerMixPreference> = emptyMap(),
    val revision: Long = 0L,
    @SerialName("applied_revision")
    val appliedRevision: Long = 0L,
    @SerialName("sync_state")
    val syncState: AudioMixSyncState = AudioMixSyncState.Unavailable,
    @SerialName("updated_at")
    val updatedAt: String? = null,
)

@Serializable
data class AudioMixPreferencesUpdate(
    val identity: String? = null,
    val mode: DownlinkAudioMode? = null,
    val speakers: Map<String, SpeakerMixPreference>? = null,
)

@Serializable
data class CreateTokenRequest(
    val identity: String,
    @SerialName("display_name")
    val displayName: String = "",
    val metadata: String = "",
    @SerialName("preferred_audio_mix_mode")
    val preferredAudioMixMode: DownlinkAudioMode? = null,
)

@Serializable
data class RefreshTokenRequest(
    val identity: String,
    @SerialName("display_name")
    val displayName: String = "",
    val metadata: String = "",
    @SerialName("previous_token")
    val previousToken: String? = null,
    @SerialName("preferred_audio_mix_mode")
    val preferredAudioMixMode: DownlinkAudioMode? = null,
) {
    /** Redacts the previous signed join JWT from accidental log/exception formatting. */
    override fun toString(): String =
        "RefreshTokenRequest(identity=$identity, displayName=$displayName, " +
            "previousToken=${if (previousToken.isNullOrEmpty()) "null" else "<redacted>"}, " +
            "preferredAudioMixMode=$preferredAudioMixMode)"
}

/** Publish policy fields used by the Android microphone. Older servers omit the preset. */
@Serializable
data class AudioProfilePreset(
    val profile: String? = null,
    @SerialName("max_bitrate_bps") val maxBitrateBps: Int? = null,
    val stereo: Boolean = false,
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
    @SerialName("audio_profile") val audioProfile: String? = null,
    @SerialName("audio_preset") val audioPreset: AudioProfilePreset? = null,
    @SerialName("e2ee_enabled")
    val e2eeEnabled: Boolean = false,
    @SerialName("e2ee_mode")
    val e2eeMode: String? = null,
    @SerialName("voice_node_id")
    val voiceNodeId: String? = null,
    @SerialName("voice_node_region")
    val voiceNodeRegion: String? = null,
    @SerialName("stream_node_id")
    val streamNodeId: String? = null,
    @SerialName("stream_node_region")
    val streamNodeRegion: String? = null,
    @SerialName("stream_split")
    val streamSplit: Boolean = false,
    @SerialName("live_room_name")
    val liveRoomName: String? = null,
    @SerialName("token_ttl_seconds")
    val tokenTtlSeconds: Long? = null,
    @SerialName("server_time")
    val serverTime: String? = null,
    @SerialName("audio_mix")
    val audioMix: AudioMixDescriptor? = null,
) {
    val isE2EEChannel: Boolean
        get() = e2eeEnabled ||
            (e2eeMode?.trim()?.lowercase(Locale.US)?.let { it.isNotEmpty() && it != "none" } == true) ||
            audioMix?.reason == AudioMixReason.E2EE

    val isStreamSplit: Boolean
        get() = streamSplit

    val effectiveLiveRoomName: String?
        get() = if (streamSplit) {
            liveRoomName?.trim()?.takeIf { it.isNotEmpty() } ?: "mumbo-live-$channelId"
        } else {
            null
        }

    val splitBadgeLabel: String?
        get() = formatSplitNodeBadgeLabel(
            streamSplit = streamSplit,
            streamNodeRegion = streamNodeRegion,
            streamNodeId = streamNodeId,
        )

    /** Redacts the raw signed JWT and URL query/fragment from accidental log/exception formatting. */
    override fun toString(): String {
        val safeUrl = redactMediaNodeUrl(url)
        return "JoinTokenResponse(url=$safeUrl, token=<redacted>, channelId=$channelId, " +
            "roomName=$roomName, identity=$identity, displayName=$displayName, expiresAt=$expiresAt, " +
            "e2eeEnabled=$e2eeEnabled, e2eeMode=$e2eeMode, " +
            "voiceNodeId=$voiceNodeId, voiceNodeRegion=$voiceNodeRegion, " +
            "streamNodeId=$streamNodeId, streamNodeRegion=$streamNodeRegion, " +
            "streamSplit=$streamSplit, liveRoomName=$liveRoomName, audioMix=$audioMix)"
    }
}

/**
 * Privacy-safe numeric durations (in milliseconds) parsed from HTTP `Server-Timing`
 * headers on `POST /api/v1/channels/{id}/token` (and token refresh responses).
 * Retains strictly fixed-stage non-negative numeric durations — never tokens,
 * headers, identities, room names, passwords, or URLs.
 */
data class TokenServerTiming(
    val aclMs: Double? = null,
    val conflictMs: Double? = null,
    val mintMs: Double? = null,
) {
    val hasAny: Boolean
        get() = aclMs != null || conflictMs != null || mintMs != null

    override fun toString(): String =
        "TokenServerTiming(aclMs=$aclMs, conflictMs=$conflictMs, mintMs=$mintMs)"

    companion object {
        /**
         * Parses an HTTP `Server-Timing` header such as
         * `"acl;dur=0.2, conflict;dur=0.4, mint;dur=1.1"`.
         * Unknown metric names, malformed values, negative values, and non-finite
         * numbers are ignored so zero arbitrary header content is ever retained.
         */
        fun parse(headerValue: String?): TokenServerTiming? {
            if (headerValue.isNullOrBlank()) return null
            var aclMs: Double? = null
            var conflictMs: Double? = null
            var mintMs: Double? = null
            for (entry in headerValue.split(',')) {
                val parts = entry.split(';')
                val metricName = parts.firstOrNull()?.trim()?.lowercase(java.util.Locale.US)
                    ?: continue
                if (metricName != "acl" && metricName != "conflict" && metricName != "mint") {
                    continue
                }
                for (i in 1 until parts.size) {
                    val param = parts[i].trim()
                    val eqIdx = param.indexOf('=')
                    if (eqIdx <= 0) continue
                    val key = param.substring(0, eqIdx).trim().lowercase(java.util.Locale.US)
                    if (key != "dur") continue
                    val rawVal = param.substring(eqIdx + 1).trim().trim('"')
                    val parsed = rawVal.toDoubleOrNull()
                    if (parsed != null && parsed.isFinite() && parsed >= 0.0) {
                        when (metricName) {
                            "acl" -> aclMs = parsed
                            "conflict" -> conflictMs = parsed
                            "mint" -> mintMs = parsed
                        }
                    }
                    break
                }
            }
            return if (aclMs != null || conflictMs != null || mintMs != null) {
                TokenServerTiming(aclMs = aclMs, conflictMs = conflictMs, mintMs = mintMs)
            } else {
                null
            }
        }
    }
}

/**
 * Companion result pairing a [JoinTokenResponse] with privacy-safe optional
 * [serverTiming] parsed from `Server-Timing` and client-measured [tokenMintMs].
 * Redacts the token in [toString].
 */
data class JoinTokenResult(
    val token: JoinTokenResponse,
    val serverTiming: TokenServerTiming? = null,
    val tokenMintMs: Double? = null,
) {
    override fun toString(): String =
        "JoinTokenResult(token=<redacted>, serverTiming=$serverTiming, tokenMintMs=$tokenMintMs)"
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
    val id: Long = 0L,
    val timestamp: String = "",
    val type: String,
    @SerialName("channel_id")
    val channelId: String? = null,
    @SerialName("room_name")
    val roomName: String? = null,
    val identity: String? = null,
    val action: String? = null,
    val channel: Channel? = null,
    val participants: List<PresenceParticipant>? = null,
    @SerialName("live_stream")
    val liveStream: LiveStream? = null,
    val message: MessageDto? = null,
    @SerialName("read_cursor")
    val readCursor: ReadCursorUpdatedPayload? = null,
    val typing: TypingUpdatedPayload? = null,
    val reaction: MessageReactionsUpdatedPayload? = null,
) {
    companion object {
        const val TYPE_CHANNEL_CREATED = "channel_created"
        const val TYPE_CHANNEL_UPDATED = "channel_updated"
        const val TYPE_CHANNEL_DELETED = "channel_deleted"
        const val TYPE_PRESENCE_UPDATED = "presence_updated"
        const val TYPE_MESSAGE_CREATED = "message_created"
        const val TYPE_MESSAGE_UPDATED = "message_updated"
        const val TYPE_MESSAGE_EDITED = "message_edited"
        const val TYPE_MESSAGE_DELETED = "message_deleted"
        const val TYPE_DIRECT_MESSAGE_CREATED = "direct_message_created"
        const val TYPE_DIRECT_MESSAGE_UPDATED = "direct_message_updated"
        const val TYPE_DIRECT_MESSAGE_EDITED = "direct_message_edited"
        const val TYPE_DIRECT_MESSAGE_DELETED = "direct_message_deleted"
        const val TYPE_MESSAGE_REACTIONS_UPDATED = "message_reactions_updated"
        const val TYPE_READ_CURSOR_UPDATED = "read_cursor_updated"
        const val TYPE_TYPING_UPDATED = "typing_updated"
        const val TYPE_LIVE_STREAM_STARTED = "live_stream_started"
        const val TYPE_LIVE_STREAM_UPDATED = "live_stream_updated"
        const val TYPE_LIVE_STREAM_ENDED = "live_stream_ended"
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

// LiveStage & WHIP live streaming DTOs aligned verbatim with protocol/openapi.yaml.

@Serializable
enum class LiveStreamSource(val wireValue: String) {
    @SerialName("screen_share")
    SCREEN_SHARE("screen_share"),

    @SerialName("whip")
    WHIP("whip"),
    ;

    val displayName: String
        get() = when (this) {
            SCREEN_SHARE -> "Screen"
            WHIP -> "WHIP"
        }
}

@Serializable
enum class LiveStreamPreset(val wireValue: String) {
    @SerialName("bypass")
    BYPASS("bypass"),

    @SerialName("720p30")
    P720_30("720p30"),

    @SerialName("1080p60")
    P1080_60("1080p60"),
    ;

    val enableTranscoding: Boolean
        get() = this != BYPASS

    val displayName: String
        get() = when (this) {
            BYPASS -> "Bypass (Passthrough)"
            P720_30 -> "720p 30fps"
            P1080_60 -> "1080p 60fps"
        }

    val shortLabel: String
        get() = when (this) {
            BYPASS -> "Bypass"
            P720_30 -> "720p30"
            P1080_60 -> "1080p60"
        }

    val detailText: String
        get() = when (this) {
            BYPASS -> "Zero transcoding overhead; lowest latency (recommended for OBS 30+)."
            P720_30 -> "Server-side adaptive transcode to 1280×720 @ 30 fps."
            P1080_60 -> "Server-side adaptive transcode to 1920×1080 @ 60 fps."
        }
}

@Serializable
enum class LiveStreamStatus(val wireValue: String) {
    @SerialName("pending")
    PENDING("pending"),

    @SerialName("buffering")
    BUFFERING("buffering"),

    @SerialName("live")
    LIVE("live"),

    @SerialName("ending")
    ENDING("ending"),

    @SerialName("error")
    ERROR("error"),
    ;

    val isActive: Boolean
        get() = this == PENDING || this == BUFFERING || this == LIVE

    val displayName: String
        get() = when (this) {
            PENDING -> "Waiting for signal"
            BUFFERING -> "Buffering…"
            LIVE -> "LIVE"
            ENDING -> "Ending…"
            ERROR -> "Error"
        }
}

/**
 * Sanitized live stream entry aligned verbatim with `protocol/openapi.yaml` (`ChannelLiveStream`).
 * Strictly omits `stream_key` and `whip_url`.
 */
@Serializable
data class LiveStream(
    @SerialName("stream_id")
    val streamId: String,
    @SerialName("channel_id")
    val channelId: String,
    @SerialName("room_name")
    val roomName: String,
    val source: LiveStreamSource,
    @SerialName("ingress_id")
    val ingressId: String? = null,
    @SerialName("participant_identity")
    val participantIdentity: String,
    @SerialName("owner_identity")
    val ownerIdentity: String? = null,
    val title: String? = null,
    val preset: LiveStreamPreset? = null,
    @SerialName("enable_transcoding")
    val enableTranscoding: Boolean? = null,
    val status: LiveStreamStatus,
    @SerialName("has_stream_key")
    val hasStreamKey: Boolean? = null,
    @SerialName("track_sid")
    val trackSid: String? = null,
    @SerialName("has_audio")
    val hasAudio: Boolean = false,
    @SerialName("has_video")
    val hasVideo: Boolean = false,
    @SerialName("started_at")
    val startedAt: String? = null,
    @SerialName("updated_at")
    val updatedAt: String? = null,
) {
    val isActive: Boolean
        get() = status.isActive

    val displayTitle: String
        get() = title?.trim()?.takeIf { it.isNotEmpty() }
            ?: "$participantIdentity · ${source.displayName}"
}

/**
 * Response from `GET /api/v1/channels/{id}/live`.
 * Strictly omits `stream_key` and `whip_url`.
 */
@Serializable
data class ChannelLiveResponse(
    @SerialName("channel_id")
    val channelId: String,
    @SerialName("room_name")
    val roomName: String,
    @SerialName("voice_node_id")
    val voiceNodeId: String? = null,
    @SerialName("stream_node_id")
    val streamNodeId: String? = null,
    @SerialName("stream_node_region")
    val streamNodeRegion: String? = null,
    @SerialName("stream_split")
    val streamSplit: Boolean = false,
    @SerialName("e2ee_enabled")
    val e2eeEnabled: Boolean = false,
    @SerialName("whip_available")
    val whipAvailable: Boolean = false,
    @SerialName("max_concurrent_streams")
    val maxConcurrentStreams: Int = DEFAULT_MAX_CONCURRENT_STREAMS,
    @SerialName("active_count")
    val activeCount: Int = 0,
    val streams: List<LiveStream> = emptyList(),
) {
    val splitBadgeLabel: String?
        get() = formatSplitNodeBadgeLabel(
            streamSplit = streamSplit,
            streamNodeRegion = streamNodeRegion,
            streamNodeId = streamNodeId,
        )

    companion object {
        const val DEFAULT_MAX_CONCURRENT_STREAMS: Int = 2
    }
}

// Distributed Media Nodes & Split Live-Stream Token DTOs (aligned with protocol/openapi.yaml).

@Serializable
enum class MediaNodeCapability(val wireValue: String) {
    @SerialName("voice")
    VOICE("voice"),

    @SerialName("stream")
    STREAM("stream"),
}

@Serializable
enum class MediaNodeHealthStatus(val wireValue: String) {
    @SerialName("unknown")
    UNKNOWN("unknown"),

    @SerialName("healthy")
    HEALTHY("healthy"),

    @SerialName("degraded")
    DEGRADED("degraded"),

    @SerialName("unhealthy")
    UNHEALTHY("unhealthy"),
}

/**
 * Redacted summary of a registered media node returned by `/api/v1/admin/nodes`.
 * Strictly omits `api_secret` and raw `api_key`.
 */
@Serializable
data class MediaNodeSummary(
    val id: String,
    val name: String,
    val region: String? = null,
    @SerialName("ws_url")
    val wsUrl: String = "",
    val capabilities: List<MediaNodeCapability> = emptyList(),
    val enabled: Boolean = true,
    @SerialName("is_default")
    val isDefault: Boolean = false,
    @SerialName("health_status")
    val healthStatus: MediaNodeHealthStatus = MediaNodeHealthStatus.UNKNOWN,
    @SerialName("voice_channel_count")
    val voiceChannelCount: Int = 0,
    @SerialName("stream_channel_count")
    val streamChannelCount: Int = 0,
) {
    val normalizedRegion: String?
        get() = region?.trim()?.takeIf { it.isNotEmpty() }

    val displayLabel: String
        get() = normalizedRegion?.let { "$name · $it" } ?: name

    fun supports(capability: MediaNodeCapability): Boolean = capability in capabilities

    override fun toString(): String =
        "MediaNodeSummary(id=$id, name=$name, region=$region, wsUrl=${redactMediaNodeUrl(wsUrl)}, " +
            "capabilities=$capabilities, enabled=$enabled, isDefault=$isDefault, " +
            "healthStatus=$healthStatus, voiceChannelCount=$voiceChannelCount, " +
            "streamChannelCount=$streamChannelCount)"
}

@Serializable
data class MediaNodeListResponse(
    val items: List<MediaNodeSummary> = emptyList(),
)

@Serializable
enum class LiveStreamTokenRole(val wireValue: String) {
    @SerialName("viewer")
    VIEWER("viewer"),

    @SerialName("broadcaster")
    BROADCASTER("broadcaster"),
}

@Serializable
data class LiveStreamTokenRequest(
    val role: LiveStreamTokenRole = LiveStreamTokenRole.VIEWER,
)

/**
 * Scoped LiveKit join token response for a split channel Live-Stream room
 * (`POST /api/v1/channels/{id}/live/token`). Redacts [token] and URL query/fragment in [toString].
 */
@Serializable
data class LiveStreamTokenResponse(
    val url: String,
    val token: String,
    @SerialName("channel_id")
    val channelId: String,
    @SerialName("room_name")
    val roomName: String,
    @SerialName("stream_node_id")
    val streamNodeId: String,
    @SerialName("stream_node_region")
    val streamNodeRegion: String? = null,
    val role: LiveStreamTokenRole = LiveStreamTokenRole.VIEWER,
    val identity: String,
    @SerialName("display_name")
    val displayName: String = "",
    @SerialName("expires_at")
    val expiresAt: String,
    @SerialName("token_ttl_seconds")
    val tokenTtlSeconds: Long? = null,
    @SerialName("server_time")
    val serverTime: String? = null,
) {
    val splitBadgeLabel: String
        get() = formatSplitNodeBadgeLabel(
            streamSplit = true,
            streamNodeRegion = streamNodeRegion,
            streamNodeId = streamNodeId,
        ) ?: "Stream · Split"

    override fun toString(): String =
        "LiveStreamTokenResponse(url=${redactMediaNodeUrl(url)}, token=<redacted>, " +
            "channelId=$channelId, roomName=$roomName, streamNodeId=$streamNodeId, " +
            "streamNodeRegion=$streamNodeRegion, role=${role.wireValue}, identity=$identity, " +
            "displayName=$displayName, expiresAt=$expiresAt, tokenTtlSeconds=$tokenTtlSeconds)"
}

/**
 * Formats a compact region-aware split badge label matching Apple's
 * `ChannelLiveMeta.splitBadgeLabel` (`docs/ui-reference/distributed-media-nodes/README.md`).
 */
fun formatSplitNodeBadgeLabel(
    streamSplit: Boolean,
    streamNodeRegion: String?,
    streamNodeId: String?,
): String? {
    if (!streamSplit) return null
    val region = streamNodeRegion?.trim()?.takeIf { it.isNotEmpty() }
    if (region != null) return "Stream · $region"
    val nodeId = streamNodeId?.trim()?.takeIf { it.isNotEmpty() }
    if (nodeId != null) return "Stream · $nodeId"
    return "Stream · Split"
}

private val MEDIA_URL_QUERY_FRAGMENT_REGEX = Regex(
    "(https?|wss?)://([^\\s/?#]+)(/[^\\s?#]*)?[?#][^\\s\"'<>)]+",
    RegexOption.IGNORE_CASE,
)

private val MEDIA_JWT_REGEX = Regex("eyJ[A-Za-z0-9_-]+\\.[A-Za-z0-9_-]+\\.[A-Za-z0-9_-]+")

/** Strips query strings, fragments, and userinfo from WS/HTTP media node URLs for safe logs/UI. */
fun redactMediaNodeUrl(raw: String): String {
    val trimmed = raw.trim()
    if (trimmed.isEmpty()) return ""
    val withoutQuery = trimmed.substringBefore('?').substringBefore('#')
    val schemeEnd = withoutQuery.indexOf("://")
    if (schemeEnd <= 0) return withoutQuery
    val afterScheme = withoutQuery.substring(schemeEnd + 3)
    val slashIdx = afterScheme.indexOf('/')
    val authority = if (slashIdx >= 0) afterScheme.substring(0, slashIdx) else afterScheme
    val path = if (slashIdx >= 0) afterScheme.substring(slashIdx) else ""
    val atIdx = authority.lastIndexOf('@')
    return if (atIdx >= 0) {
        withoutQuery.substring(0, schemeEnd + 3) + authority.substring(atIdx + 1) + path
    } else {
        withoutQuery
    }
}

/** Strips raw JWTs, explicit secrets, and WS/HTTP URL query strings/fragments from error strings. */
fun redactSensitiveMediaText(raw: String, explicitSecret: String? = null): String {
    var sanitized = MEDIA_URL_QUERY_FRAGMENT_REGEX.replace(raw, "$1://$2$3")
    val secret = explicitSecret?.trim()
    if (!secret.isNullOrEmpty()) {
        sanitized = sanitized.replace(secret, "<redacted>")
    }
    return MEDIA_JWT_REGEX.replace(sanitized, "<redacted>")
}

/**
 * Request body for `POST /api/v1/channels/{id}/live/whip`.
 * Redacts [password] in [toString].
 */
@Serializable
data class CreateWhipIngressRequest(
    val title: String? = null,
    val preset: LiveStreamPreset? = LiveStreamPreset.BYPASS,
    val password: String? = null,
) {
    override fun toString(): String =
        "CreateWhipIngressRequest(title=${title?.let { "<set>" } ?: "null"}, " +
            "preset=${preset?.wireValue ?: "null"}, " +
            "password=${if (password != null) "<redacted>" else "null"})"

    companion object {
        const val MAX_TITLE_CODE_POINTS: Int = 128
    }
}

/**
 * One-time response from `POST /api/v1/channels/{id}/live/whip`.
 * Redacts [streamKey] and [whipUrl] in [toString] to prevent accidental log exposure.
 */
@Serializable
data class CreateWhipIngressResponse(
    @SerialName("ingress_id")
    val ingressId: String,
    @SerialName("channel_id")
    val channelId: String,
    @SerialName("room_name")
    val roomName: String,
    @SerialName("stream_node_id")
    val streamNodeId: String? = null,
    @SerialName("stream_node_region")
    val streamNodeRegion: String? = null,
    @SerialName("participant_identity")
    val participantIdentity: String,
    @SerialName("owner_identity")
    val ownerIdentity: String,
    val title: String = "",
    val preset: LiveStreamPreset = LiveStreamPreset.BYPASS,
    @SerialName("enable_transcoding")
    val enableTranscoding: Boolean = false,
    @SerialName("whip_url")
    val whipUrl: String,
    @SerialName("stream_key")
    val streamKey: String,
    @SerialName("has_stream_key")
    val hasStreamKey: Boolean = true,
    val status: String = "pending",
    @SerialName("created_at")
    val createdAt: String,
    @SerialName("idle_expires_at")
    val idleExpiresAt: String? = null,
) {
    override fun toString(): String =
        "CreateWhipIngressResponse(ingressId=$ingressId, channelId=$channelId, roomName=$roomName, " +
            "streamNodeId=$streamNodeId, streamNodeRegion=$streamNodeRegion, " +
            "preset=${preset.wireValue}, enableTranscoding=$enableTranscoding, " +
            "whipUrl=<redacted>, streamKey=<redacted>, hasStreamKey=$hasStreamKey, status=$status)"
}

/**
 * Response from `DELETE /api/v1/channels/{id}/live/whip/{ingressID}`.
 */
@Serializable
data class DeleteWhipIngressResponse(
    @SerialName("ingress_id")
    val ingressId: String,
    @SerialName("channel_id")
    val channelId: String,
    @SerialName("room_name")
    val roomName: String,
    val deleted: Boolean = true,
)

// Image attachments & channel messages aligned with protocol/openapi.yaml.

@Serializable
enum class AttachmentVariant(val wireValue: String) {
    @SerialName("original")
    ORIGINAL("original"),

    @SerialName("thumb")
    THUMB("thumb"),

    @SerialName("live_video")
    LIVE_VIDEO("live_video"),
}

object AttachmentUploadLimits {
    const val MAX_UPLOAD_BYTES: Int = 10 * 1024 * 1024 // 10 MiB
    const val MAX_DOWNLOAD_BYTES: Int = 12 * 1024 * 1024 // 12 MiB safety cap
    const val MAX_LIVE_VIDEO_BYTES: Int = 15 * 1024 * 1024 // 15 MiB Live Photo companion video cap
    const val MAX_LIVE_VIDEO_DURATION_MS: Long = 6_000L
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

    val ALLOWED_LIVE_VIDEO_MIME_TYPES: Set<String> = setOf(
        "video/mp4",
        "video/quicktime",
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
    val encrypted: Boolean = false,
    @SerialName("is_hdr")
    val isHdr: Boolean? = null,
    @SerialName("hdr_format")
    val hdrFormat: String? = null,
    @SerialName("media_kind")
    val mediaKind: String? = null,
    @SerialName("live_video_mime_type")
    val liveVideoMimeType: String? = null,
    @SerialName("live_video_size_bytes")
    val liveVideoSizeBytes: Long? = null,
    @SerialName("live_video_etag")
    val liveVideoEtag: String? = null,
    @SerialName("live_video_duration_ms")
    val liveVideoDurationMs: Long? = null,
    @SerialName("live_video_url")
    val liveVideoUrl: String? = null,
) {
    val isHdrImage: Boolean
        get() = !encrypted && isHdr == true

    val isLivePhoto: Boolean
        get() = !encrypted &&
            (mediaKind == "live_photo" || !liveVideoUrl.isNullOrBlank()) &&
            (liveVideoMimeType == null || liveVideoMimeType in AttachmentUploadLimits.ALLOWED_LIVE_VIDEO_MIME_TYPES)
}

sealed class AttachmentDownloadResult {
    data class Data(
        val bytes: ByteArray,
        val mimeType: String,
        val eTag: String?,
        val contentRange: String? = null,
        val acceptRanges: String? = null,
        val isPartial: Boolean = false,
    ) : AttachmentDownloadResult() {
        override fun equals(other: Any?): Boolean {
            if (this === other) return true
            if (other !is Data) return false
            return mimeType == other.mimeType &&
                eTag == other.eTag &&
                contentRange == other.contentRange &&
                acceptRanges == other.acceptRanges &&
                isPartial == other.isPartial &&
                bytes.contentEquals(other.bytes)
        }

        override fun hashCode(): Int {
            var result = bytes.contentHashCode()
            result = 31 * result + mimeType.hashCode()
            result = 31 * result + (eTag?.hashCode() ?: 0)
            result = 31 * result + (contentRange?.hashCode() ?: 0)
            result = 31 * result + (acceptRanges?.hashCode() ?: 0)
            result = 31 * result + isPartial.hashCode()
            return result
        }

        override fun toString(): String {
            return "AttachmentDownloadResult.Data(size=${bytes.size}, mimeType=$mimeType, eTag=$eTag, " +
                "contentRange=$contentRange, acceptRanges=$acceptRanges, isPartial=$isPartial)"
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
    @SerialName("mention_identities")
    val mentionIdentities: List<String> = emptyList(),
    @SerialName("mention_all")
    val mentionAll: Boolean = false,
)

/**
 * Request body for `PATCH /api/v1/channels/{id}/messages/{messageId}` and
 * `PATCH /api/v1/direct-messages/{identity}/messages/{messageId}`.
 * Optional nullable fields are omitted when `null` (`explicitNulls = false`), preserving existing
 * server values; passing an explicit empty list for [mentionIdentities] serializes `[]` to clear.
 * Overrides [toString] so message bodies are never leaked into logs.
 */
@Serializable
data class UpdateMessageRequest(
    val body: String,
    val format: String? = null,
    @SerialName("mention_identities")
    val mentionIdentities: List<String>? = null,
    @SerialName("mention_all")
    val mentionAll: Boolean? = null,
) {
    override fun toString(): String =
        "UpdateMessageRequest(bodyLength=${body.length}, format=${format ?: "<omitted>"}, " +
            "mentionCount=${mentionIdentities?.size ?: -1}, mentionAll=$mentionAll)"
}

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
    @SerialName("mention_identities")
    val mentionIdentities: List<String> = emptyList(),
    @SerialName("mention_all")
    val mentionAll: Boolean = false,
    @SerialName("created_at")
    val createdAt: String = "",
    @SerialName("edited_at")
    val editedAt: String? = null,
    @SerialName("deleted_at")
    val deletedAt: String? = null,
    val reactions: List<ReactionSummary> = emptyList(),
) {
    /** Redacts direct-message bodies and participant identities from accidental log formatting. */
    override fun toString(): String =
        if (scope == "direct" || !recipientIdentity.isNullOrBlank()) {
            "MessageDto(id=$id, seq=$seq, scope=direct, <redacted>)"
        } else {
            "MessageDto(id=$id, seq=$seq, scope=$scope, channelId=$channelId, " +
                "senderIdentity=$senderIdentity, attachmentCount=${attachmentIds.size}, " +
                "mentionCount=${mentionIdentities.size}, mentionAll=$mentionAll, " +
                "createdAt=$createdAt, editedAt=$editedAt, deletedAt=$deletedAt)"
        }
}

/**
 * Summary of a caller's direct-message thread aligned with `protocol/openapi.yaml` (`DirectConversation`).
 * Redacts all peer identity, avatar metadata, and preview text in [toString].
 */
@Serializable
data class DirectConversation(
    @SerialName("peer_identity")
    val peerIdentity: String,
    @SerialName("peer_display_name")
    val peerDisplayName: String? = null,
    @SerialName("peer_has_avatar")
    val peerHasAvatar: Boolean? = null,
    @SerialName("peer_avatar_etag")
    val peerAvatarEtag: String? = null,
    @SerialName("last_message_id")
    val lastMessageId: String,
    @SerialName("last_message_seq")
    val lastMessageSeq: Long,
    @SerialName("last_message_preview")
    val lastMessagePreview: String,
    @SerialName("last_message_sender_identity")
    val lastMessageSenderIdentity: String,
    @SerialName("last_message_at")
    val lastMessageAt: String,
    @SerialName("unread_count")
    val unreadCount: Int = 0,
) {
    /** Redacts DM inbox details from accidental log formatting. */
    override fun toString(): String = "DirectConversation(<redacted>)"
}

/**
 * Response from `GET /api/v1/direct-messages`.
 */
@Serializable
data class DirectConversationListResponse(
    val conversations: List<DirectConversation> = emptyList(),
) {
    override fun toString(): String = "DirectConversationListResponse(count=${conversations.size})"
}

@Serializable
data class MessageMutationResponse(
    val message: MessageDto,
    val deduplicated: Boolean = false,
)

@Serializable
data class MessageDeleteResponse(
    val message: MessageDto,
    val deleted: Boolean = true,
    @SerialName("already_deleted")
    val alreadyDeleted: Boolean = false,
)

@Serializable
data class ReactionSummary(
    val emoji: String,
    val count: Int,
    @SerialName("reacted_by_me")
    val reactedByMe: Boolean = false,
)

@Serializable
data class MessageReactionResponse(
    @SerialName("message_id")
    val messageId: String,
    val scope: String,
    @SerialName("channel_id")
    val channelId: String? = null,
    val emoji: String,
    val count: Int,
    val action: String,
    val changed: Boolean,
    val reactions: List<ReactionSummary> = emptyList(),
) {
    override fun toString(): String =
        if (scope == "direct") {
            "MessageReactionResponse(scope=direct, action=$action, changed=$changed, count=$count, <redacted>)"
        } else {
            "MessageReactionResponse(messageId=$messageId, scope=$scope, channelId=$channelId, " +
                "emoji=$emoji, count=$count, action=$action, changed=$changed, reactionTypes=${reactions.size})"
        }
}

/**
 * Reaction update payload carried on `message_reactions_updated` SSE events.
 * Intentionally omits `reacted_by_me`, which differs per viewer.
 */
@Serializable
data class MessageReactionsUpdatedPayload(
    @SerialName("message_id")
    val messageId: String,
    val scope: String,
    @SerialName("channel_id")
    val channelId: String? = null,
    @SerialName("peer_identity")
    val peerIdentity: String? = null,
    val emoji: String,
    val count: Int,
    val actor: String,
    val action: String,
    @SerialName("updated_at")
    val updatedAt: String = "",
) {
    override fun toString(): String =
        if (scope == "direct") {
            "MessageReactionsUpdatedPayload(scope=direct, action=$action, count=$count, <redacted>)"
        } else {
            "MessageReactionsUpdatedPayload(messageId=$messageId, scope=$scope, channelId=$channelId, " +
                "emoji=$emoji, count=$count, actor=$actor, action=$action, updatedAt=$updatedAt)"
        }
}

/** Public profile returned by `GET /api/v1/users/{id}/profile`. */
@Serializable
data class UserProfile(
    @SerialName("user_id")
    val userId: String,
    @SerialName("display_name")
    val displayName: String? = null,
    val bio: String,
    @SerialName("has_avatar")
    val hasAvatar: Boolean,
    @SerialName("avatar_etag")
    val avatarEtag: String? = null,
)

@Serializable
data class ReadCursorDto(
    val identity: String,
    @SerialName("channel_id")
    val channelId: String,
    @SerialName("last_read_message_id")
    val lastReadMessageId: String,
    @SerialName("last_read_seq")
    val lastReadSeq: Long? = null,
    @SerialName("unread_count")
    val unreadCount: Int = 0,
    @SerialName("updated_at")
    val updatedAt: String = "",
    @SerialName("display_name")
    val displayName: String? = null,
    @SerialName("has_avatar")
    val hasAvatar: Boolean? = null,
    @SerialName("avatar_etag")
    val avatarEtag: String? = null,
)

/** Alias matching `protocol/openapi.yaml` schema name `ReadCursor`. */
typealias ReadCursor = ReadCursorDto

@Serializable
data class SetReadCursorRequest(
    val identity: String? = null,
    @SerialName("last_read_message_id")
    val lastReadMessageId: String,
)

@Serializable
data class ChannelReadCursorsResponse(
    @SerialName("channel_id")
    val channelId: String,
    @SerialName("read_cursors")
    val readCursors: List<ReadCursorDto> = emptyList(),
    @SerialName("total_readers")
    val totalReaders: Int = 0,
)

@Serializable
data class DirectReadCursor(
    val identity: String,
    @SerialName("peer_identity")
    val peerIdentity: String,
    @SerialName("last_read_message_id")
    val lastReadMessageId: String,
    @SerialName("last_read_seq")
    val lastReadSeq: Long? = null,
    @SerialName("unread_count")
    val unreadCount: Int = 0,
    @SerialName("updated_at")
    val updatedAt: String? = null,
) {
    /** Redacts DM read-cursor details from accidental log formatting. */
    override fun toString(): String = "DirectReadCursor(<redacted>)"
}

/**
 * DM peer's read receipt — intentionally omits `unread_count` to match `protocol/openapi.yaml`.
 */
@Serializable
data class PeerReadReceipt(
    val identity: String,
    @SerialName("last_read_message_id")
    val lastReadMessageId: String,
    @SerialName("last_read_seq")
    val lastReadSeq: Long? = null,
    @SerialName("updated_at")
    val updatedAt: String? = null,
    @SerialName("display_name")
    val displayName: String? = null,
    @SerialName("has_avatar")
    val hasAvatar: Boolean? = null,
    @SerialName("avatar_etag")
    val avatarEtag: String? = null,
) {
    /** Redacts DM peer receipt details from accidental log formatting. */
    override fun toString(): String = "PeerReadReceipt(<redacted>)"
}

@Serializable
data class DirectReadCursorResponse(
    @SerialName("peer_identity")
    val peerIdentity: String,
    @SerialName("self_cursor")
    val selfCursor: DirectReadCursor,
    @SerialName("peer_cursor")
    val peerCursor: PeerReadReceipt? = null,
) {
    override fun toString(): String = "DirectReadCursorResponse(<redacted>)"
}

/**
 * SSE `read_cursor_updated` payload — intentionally omits `unread_count`.
 */
@Serializable
data class ReadCursorUpdatedPayload(
    val scope: String,
    val identity: String,
    @SerialName("channel_id")
    val channelId: String? = null,
    @SerialName("peer_identity")
    val peerIdentity: String? = null,
    @SerialName("last_read_message_id")
    val lastReadMessageId: String,
    @SerialName("last_read_seq")
    val lastReadSeq: Long? = null,
    @SerialName("updated_at")
    val updatedAt: String = "",
    @SerialName("display_name")
    val displayName: String? = null,
    @SerialName("has_avatar")
    val hasAvatar: Boolean? = null,
    @SerialName("avatar_etag")
    val avatarEtag: String? = null,
) {
    override fun toString(): String =
        if (scope == "direct") {
            "ReadCursorUpdatedPayload(scope=direct, <redacted>)"
        } else {
            "ReadCursorUpdatedPayload(scope=$scope, identity=$identity, channelId=$channelId, " +
                "lastReadMessageId=$lastReadMessageId, lastReadSeq=$lastReadSeq, updatedAt=$updatedAt)"
        }
}

@Serializable
data class ReadCursorUpdatedEvent(
    val id: Long = 0L,
    val timestamp: String = "",
    val type: String = PublicEvent.TYPE_READ_CURSOR_UPDATED,
    @SerialName("channel_id")
    val channelId: String? = null,
    @SerialName("room_name")
    val roomName: String? = null,
    val identity: String? = null,
    @SerialName("read_cursor")
    val readCursor: ReadCursorUpdatedPayload,
)

/**
 * Request body for `POST /api/v1/channels/{id}/typing` and
 * `POST /api/v1/direct-messages/{identity}/typing`.
 */
@Serializable
data class SetTypingRequest(
    @SerialName("is_typing")
    val isTyping: Boolean? = true,
)

/**
 * Response body from `POST /api/v1/channels/{id}/typing` and
 * `POST /api/v1/direct-messages/{identity}/typing`.
 */
@Serializable
data class TypingStatusResponse(
    val scope: String,
    @SerialName("channel_id")
    val channelId: String? = null,
    @SerialName("peer_identity")
    val peerIdentity: String? = null,
    val identity: String,
    @SerialName("is_typing")
    val isTyping: Boolean,
    @SerialName("expires_at")
    val expiresAt: String? = null,
) {
    override fun toString(): String =
        if (scope == "direct") {
            "TypingStatusResponse(scope=direct, <redacted>)"
        } else {
            "TypingStatusResponse(scope=$scope, channelId=$channelId, identity=$identity, " +
                "isTyping=$isTyping, expiresAt=$expiresAt)"
        }
}

/**
 * Ephemeral SSE `typing_updated` payload (`typ-1`).
 * Redacts all identifying fields in [toString] when `scope == "direct"`.
 */
@Serializable
data class TypingUpdatedPayload(
    val scope: String,
    val identity: String,
    @SerialName("channel_id")
    val channelId: String? = null,
    @SerialName("peer_identity")
    val peerIdentity: String? = null,
    @SerialName("is_typing")
    val isTyping: Boolean,
    @SerialName("expires_at")
    val expiresAt: String? = null,
    @SerialName("updated_at")
    val updatedAt: String = "",
    @SerialName("display_name")
    val displayName: String? = null,
    @SerialName("has_avatar")
    val hasAvatar: Boolean? = null,
    @SerialName("avatar_etag")
    val avatarEtag: String? = null,
) {
    override fun toString(): String =
        if (scope == "direct") {
            "TypingUpdatedPayload(scope=direct, <redacted>)"
        } else {
            "TypingUpdatedPayload(scope=$scope, identity=$identity, channelId=$channelId, " +
                "isTyping=$isTyping, expiresAt=$expiresAt, updatedAt=$updatedAt)"
        }
}

@Serializable
data class MessageListResponse(
    val messages: List<MessageDto>,
    @SerialName("next_cursor")
    val nextCursor: String? = null,
    @SerialName("has_more")
    val hasMore: Boolean = false,
    @SerialName("read_cursor")
    val readCursor: ReadCursorDto? = null,
    @SerialName("read_cursors")
    val readCursors: List<ReadCursorDto>? = null,
)

@Serializable
data class DirectMessageListResponse(
    val messages: List<MessageDto>,
    @SerialName("next_cursor")
    val nextCursor: String? = null,
    @SerialName("has_more")
    val hasMore: Boolean = false,
    @SerialName("self_cursor")
    val selfCursor: DirectReadCursor? = null,
    @SerialName("peer_cursor")
    val peerCursor: PeerReadReceipt? = null,
) {
    override fun toString(): String = "DirectMessageListResponse(count=${messages.size}, hasMore=$hasMore, cursors=<redacted>)"
}

/**
 * Resolves a human-readable display label that never leaks internal `usr_...` account IDs:
 * 1. Trimmed [displayName] if non-empty and not starting with `"usr_"`;
 * 2. Trimmed [username] (stripping leading `@`) if non-empty and not starting with `"usr_"`;
 * 3. Trimmed [userId] strictly for Guests (or `"Guest"` when blank);
 * 4. `"Member"` for non-guest accounts.
 */
fun preferredDisplayLabel(
    displayName: String?,
    username: String?,
    userId: String?,
    isGuest: Boolean,
): String {
    val cleanDisplay = displayName?.trim().orEmpty()
    if (cleanDisplay.isNotEmpty() && !cleanDisplay.startsWith("usr_")) {
        return cleanDisplay
    }
    val cleanUsername = normalizeHandleComponent(username)
    if (cleanUsername != null) {
        return cleanUsername
    }
    val cleanUserId = userId?.trim().orEmpty()
    return if (isGuest) {
        cleanUserId.ifEmpty { "Guest" }
    } else {
        "Member"
    }
}

/**
 * Resolves a human-readable handle (without leading `@`), returning `null` instead of
 * exposing an internal `usr_...` identifier.
 */
fun preferredDisplayHandle(
    username: String?,
    userId: String?,
): String? {
    normalizeHandleComponent(username)?.let { return it }
    val cleanUserId = userId?.trim().orEmpty()
    if (cleanUserId.isEmpty() || cleanUserId.startsWith("usr_")) {
        return null
    }
    return cleanUserId
}

private fun normalizeHandleComponent(raw: String?): String? {
    var trimmed = raw?.trim().orEmpty()
    if (trimmed.isEmpty()) return null
    if (trimmed.startsWith("@")) {
        trimmed = trimmed.drop(1).trim()
    }
    if (trimmed.isEmpty() || trimmed.startsWith("usr_")) return null
    return trimmed
}

private val STRICT_ISO_UTC_REGEX = Regex(
    "^\\d{4}-\\d{2}-\\d{2}T\\d{2}:\\d{2}:\\d{2}(?:\\.\\d+)?(?:Z|[+-]\\d{2}:?\\d{2})$",
)

/**
 * Parses an ISO-8601 timestamp into UTC epoch milliseconds without `java.time` (`minSdk = 24`).
 * Returns `null` when missing, malformed, or unparseable so callers proactively refresh.
 */
fun parseIsoUtcMillis(raw: String?): Long? {
    val cleaned = raw?.trim().orEmpty()
    if (cleaned.isEmpty() || !STRICT_ISO_UTC_REGEX.matches(cleaned)) return null
    return runCatching {
        val normalized = cleaned
            .replace(Regex("\\.\\d+(?=Z|[+-]\\d{2}:?\\d{2}$)"), "")
            .replace(Regex("([+-]\\d{2}):(\\d{2})$"), "$1$2")
        val pattern = if (normalized.endsWith("Z")) {
            "yyyy-MM-dd'T'HH:mm:ss'Z'"
        } else {
            "yyyy-MM-dd'T'HH:mm:ssZ"
        }
        SimpleDateFormat(pattern, Locale.US).apply {
            isLenient = false
            timeZone = TimeZone.getTimeZone("UTC")
        }.parse(normalized)?.time
    }.getOrNull()
}

// Client-side bookmark model for saved Mumbo servers.

@Serializable
enum class BookmarkAuthMode(val wireValue: String, val displayTitle: String) {
    @SerialName("guest")
    GUEST("guest", "Guest"),

    @SerialName("account")
    ACCOUNT("account", "Account"),
}

@Serializable
data class ServerBookmark(
    val id: String,
    val name: String,
    val baseUrl: String,
    val identity: String,
    val displayName: String,
    val authMode: BookmarkAuthMode = BookmarkAuthMode.GUEST,
    val savedUsername: String? = null,
    val rememberPassword: Boolean = false,
) {
    val effectiveRememberPassword: Boolean
        get() = authMode == BookmarkAuthMode.ACCOUNT && rememberPassword

    val normalizedSavedUsername: String?
        get() = savedUsername?.let(AccountAuthValidation::normalizedUsername)?.takeIf { it.isNotEmpty() }

    /**
     * Returns a copy strictly free of passwords/tokens and with [rememberPassword] forced to `false`
     * for safe bookmark JSON export and sharing.
     */
    fun sanitizedForExport(): ServerBookmark = copy(
        savedUsername = savedUsername?.trim()?.takeIf { it.isNotEmpty() },
        rememberPassword = false,
    )

    /**
     * Ensures non-account bookmarks never carry remembered-password flags or stray usernames.
     */
    fun sanitizedForStorage(): ServerBookmark = if (authMode == BookmarkAuthMode.ACCOUNT) {
        copy(
            savedUsername = savedUsername?.let(AccountAuthValidation::normalizedUsername)?.takeIf { it.isNotEmpty() },
            rememberPassword = rememberPassword && !savedUsername.isNullOrBlank(),
        )
    } else {
        copy(
            savedUsername = null,
            rememberPassword = false,
        )
    }

    companion object {
        private val FORBIDDEN_SECRET_KEYS = setOf(
            "password",
            "accountpassword",
            "account_password",
            "passphrase",
            "serverpassphrase",
            "server_passphrase",
            "accesstoken",
            "access_token",
            "refreshtoken",
            "refresh_token",
            "token",
            "secret",
            "invitecode",
            "invite_code",
        )

        /**
         * Exports bookmarks as JSON with zero secrets and `rememberPassword = false` on every row.
         */
        fun exportBookmarksJson(
            bookmarks: List<ServerBookmark>,
            json: Json = MumboApiClient.defaultJson(),
        ): String {
            val sanitized = bookmarks.map { it.sanitizedForExport() }
            return json.encodeToString(sanitized)
        }

        /**
         * Imports bookmarks from JSON, rejecting any payload containing forbidden secret keys
         * and forcing `rememberPassword = false` so imported bookmarks never assume local Keystore consent.
         */
        fun importBookmarksJson(
            rawJson: String,
            json: Json = MumboApiClient.defaultJson(),
        ): List<ServerBookmark> {
            val element = json.parseToJsonElement(rawJson)
            require(element is JsonArray) { "Bookmark import JSON must be an array." }
            rejectForbiddenSecretFields(element)
            val decoded = json.decodeFromJsonElement(
                kotlinx.serialization.builtins.ListSerializer(serializer()),
                element,
            )
            return decoded.map { it.sanitizedForStorage().copy(rememberPassword = false) }
        }

        private fun rejectForbiddenSecretFields(element: JsonElement) {
            when (element) {
                is JsonObject -> {
                    for ((key, value) in element) {
                        val normalizedKey = key.trim().lowercase(Locale.ROOT)
                        if (normalizedKey in FORBIDDEN_SECRET_KEYS) {
                            throw IllegalArgumentException("Bookmark import contains forbidden secret field '$key'.")
                        }
                        rejectForbiddenSecretFields(value)
                    }
                }
                is JsonArray -> element.forEach(::rejectForbiddenSecretFields)
                else -> Unit
            }
        }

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
