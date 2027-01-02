package com.mumbo.core.voice

import com.mumbo.core.mcp.MediaQoSSnapshot
import com.mumbo.core.network.formatSplitNodeBadgeLabel
import com.mumbo.core.network.redactSensitiveMediaText
import kotlinx.serialization.SerialName
import kotlinx.serialization.Serializable
import java.net.URI

/**
 * Sequential phases of a channel switch transition, aligned with
 * `docs/ui-reference/channel-switch-transition/README.md`.
 */
enum class ChannelSwitchPhase(
    val defaultProgress: Float,
    val statusLabel: String,
    val accessibilityLabel: String,
) {
    IDLE(0f, "", ""),
    REQUESTING_TOKEN(0.15f, "Preparing…", "Preparing channel switch"),
    CONNECTING_MEDIA(0.55f, "Connecting…", "Connecting voice audio"),
    FINALIZING(0.90f, "Finalizing…", "Finalizing channel switch"),
    READY(1f, "Ready", "Channel switch complete"),
    FAILED(0f, "Failed", "Channel switch failed"),
}

/**
 * Privacy-safe per-phase latency breakdown (in milliseconds) for server connect
 * and channel join. [toString] emits numeric durations only — zero JWTs,
 * identities, passwords, channel names, or URL query strings.
 */
data class JoinTimingDiagnostics(
    val serverConnectMs: Double? = null,
    val tokenMintMs: Double? = null,
    val serverAclMs: Double? = null,
    val serverConflictMs: Double? = null,
    val serverMintMs: Double? = null,
    val audioPrepMs: Double? = null,
    val roomConnectMs: Double? = null,
    val audioSubscribeMs: Double? = null,
    val micPublishMs: Double? = null,
    val timeToEnterMs: Double? = null,
    val totalReadyMs: Double? = null,
) {
    override fun toString(): String =
        "JoinTimingDiagnostics(" +
            "serverConnectMs=${sanitizeDuration(serverConnectMs)}, " +
            "tokenMintMs=${sanitizeDuration(tokenMintMs)}, " +
            "serverAclMs=${sanitizeDuration(serverAclMs)}, " +
            "serverConflictMs=${sanitizeDuration(serverConflictMs)}, " +
            "serverMintMs=${sanitizeDuration(serverMintMs)}, " +
            "audioPrepMs=${sanitizeDuration(audioPrepMs)}, " +
            "roomConnectMs=${sanitizeDuration(roomConnectMs)}, " +
            "audioSubscribeMs=${sanitizeDuration(audioSubscribeMs)}, " +
            "micPublishMs=${sanitizeDuration(micPublishMs)}, " +
            "timeToEnterMs=${sanitizeDuration(timeToEnterMs)}, " +
            "totalReadyMs=${sanitizeDuration(totalReadyMs)})"

    companion object {
        internal fun sanitizeDuration(value: Double?): Double? =
            value?.takeIf { it.isFinite() && it >= 0.0 }
    }
}

/**
 * Channel switch progress milestones (`docs/ui-reference/apple-native-parity/README.md`).
 * The timed [CONNECT_MILESTONES] stop short of completion so the bar never claims a finished join.
 */
object ChannelSwitchProgress {
    const val TOKEN_RECEIVED: Float = 0.28f
    const val TRANSPORT_READY: Float = 0.40f
    const val CONNECT_STARTED: Float = 0.50f
    const val MEDIA_CONNECTED: Float = 0.96f
    const val CONNECT_TICK_MS: Long = 110L
    val CONNECT_MILESTONES: List<Float> =
        listOf(0.57f, 0.64f, 0.70f, 0.76f, 0.81f, 0.85f, 0.88f, 0.90f, 0.92f, 0.93f)
}

/**
 * Monotonic-generation-guarded channel switch status model.
 * Secrets (JWTs, bearer tokens, E2EE keys, query strings) are strictly redacted in
 * [sanitizeErrorMessage] and [toString].
 */
data class ChannelSwitchStatus(
    val generation: Long = 0L,
    val targetChannelId: String? = null,
    val targetChannelName: String? = null,
    val phase: ChannelSwitchPhase = ChannelSwitchPhase.IDLE,
    val progress: Float = 0f,
    val errorMessage: String? = null,
    val timing: JoinTimingDiagnostics? = null,
) {
    val isActive: Boolean
        get() = phase == ChannelSwitchPhase.REQUESTING_TOKEN ||
            phase == ChannelSwitchPhase.CONNECTING_MEDIA ||
            phase == ChannelSwitchPhase.FINALIZING

    val isFailed: Boolean
        get() = phase == ChannelSwitchPhase.FAILED

    val isVisible: Boolean
        get() = isActive || isFailed

    val clampedProgress: Float
        get() = if (progress.isFinite()) progress.coerceIn(0f, 1f) else 0f

    /**
     * Moves an active switch forward. Returns this status unchanged for a superseded
     * [generation] or a finished switch, and never lets [progress] go backwards.
     */
    fun advance(
        generation: Long,
        phase: ChannelSwitchPhase,
        progress: Float,
        timing: JoinTimingDiagnostics? = this.timing,
    ): ChannelSwitchStatus {
        if (generation != this.generation || !isActive) return this
        return copy(
            phase = if (phase.ordinal > this.phase.ordinal) phase else this.phase,
            progress = maxOf(clampedProgress, progress.coerceIn(0f, 1f)),
            timing = timing,
        )
    }

    val displayChannelName: String?
        get() = targetChannelName?.trim()?.takeIf { it.isNotEmpty() }

    fun isTargeting(channelId: String): Boolean =
        isActive && targetChannelId == channelId

    val accessibilitySummary: String?
        get() = when {
            isActive -> {
                val target = displayChannelName
                if (target != null) "${phase.accessibilityLabel} to $target" else phase.accessibilityLabel
            }

            isFailed -> {
                val target = displayChannelName?.let { " to $it" }.orEmpty()
                val msg = errorMessage?.takeIf { it.isNotBlank() }
                if (msg != null) "Channel switch$target failed: $msg" else "Channel switch$target failed"
            }

            else -> null
        }

    override fun toString(): String {
        val safeName = displayChannelName?.let { name ->
            if (JWT_REGEX.containsMatchIn(name)) "<redacted>" else name
        }
        return "ChannelSwitchStatus(generation=$generation, targetChannelId=$targetChannelId, " +
            "targetChannelName=$safeName, phase=$phase, " +
            "progress=$clampedProgress, errorMessage=${if (errorMessage != null) "<redacted>" else "null"}, " +
            "timing=$timing)"
    }

    companion object {
        const val MAX_ERROR_MESSAGE_LENGTH = 240
        private val JWT_REGEX = Regex("eyJ[A-Za-z0-9_-]+\\.[A-Za-z0-9_-]+\\.[A-Za-z0-9_-]+")
        private val URL_QUERY_FRAGMENT_REGEX = Regex(
            "(https?|wss?)://([^\\s/?#]+)(/[^\\s?#]*)?[?#][^\\s\"'<>]+",
            RegexOption.IGNORE_CASE,
        )
        private val SECRET_KV_REGEX = Regex(
            "(?i)(bearer\\s+|(?:token|api[_-]?secret|key|passphrase|password|secret)\\s*[=:]\\s*)([^\\s,;\"'&]+)",
        )

        /** Redacts JWTs, bearer/key/secret tokens, URL query strings, collapses newlines, and caps length. */
        fun sanitizeErrorMessage(raw: String?, explicitSecret: String? = null): String {
            var cleaned = raw?.trim().orEmpty()
            if (cleaned.isEmpty()) return "Unable to switch channels."
            // Strip URL query/fragment before inserting `<redacted>` placeholders (which contain `<`/`>`).
            cleaned = URL_QUERY_FRAGMENT_REGEX.replace(cleaned, "$1://$2$3")
            val secret = explicitSecret?.trim()
            if (!secret.isNullOrEmpty()) {
                cleaned = cleaned.replace(secret, "<redacted>")
            }
            cleaned = JWT_REGEX.replace(cleaned, "<redacted>")
            cleaned = SECRET_KV_REGEX.replace(cleaned) { match -> "${match.groupValues[1]}<redacted>" }
            cleaned = cleaned.replace('\r', ' ').replace('\n', ' ').trim()
            if (cleaned.isEmpty()) return "Unable to switch channels."
            return if (cleaned.length <= MAX_ERROR_MESSAGE_LENGTH) {
                cleaned
            } else {
                cleaned.take(MAX_ERROR_MESSAGE_LENGTH - 1) + "…"
            }
        }
    }
}

/**
 * Returns a normalized `scheme://host:port` origin key for determining whether a warm
 * same-server channel switch is safe. Fails closed on userinfo (`@`), backslashes,
 * whitespace/control chars, non-HTTP(S)/WS(S) schemes, or invalid ports.
 */
internal fun normalizedServerOriginKey(urlString: String): String? {
    val trimmed = urlString.trim()
    if (trimmed.isEmpty() || trimmed.contains('\\')) return null
    if (trimmed.any { it.isWhitespace() || it.isISOControl() }) return null
    val schemeSep = trimmed.indexOf("://")
    if (schemeSep <= 0) return null
    val afterScheme = trimmed.substring(schemeSep + 3)
    val authorityEnd = afterScheme.indexOfFirst { it == '/' || it == '?' || it == '#' }
        .takeIf { it >= 0 } ?: afterScheme.length
    val authority = afterScheme.substring(0, authorityEnd)
    if (authority.contains('@')) return null
    val uri = runCatching { URI(trimmed) }.getOrNull() ?: return null
    if (uri.rawUserInfo != null) return null
    val scheme = uri.scheme?.lowercase() ?: return null
    if (scheme != "ws" && scheme != "wss" && scheme != "http" && scheme != "https") return null
    val host = uri.host?.lowercase()?.takeIf { it.isNotEmpty() } ?: return null
    val port = when (val explicitPort = uri.port) {
        -1 -> if (scheme == "wss" || scheme == "https") 443 else 80
        in 1..65535 -> explicitPort
        else -> return null
    }
    return "$scheme://$host:$port"
}

internal fun isSameServerOrigin(lhs: String, rhs: String): Boolean {
    val lhsKey = normalizedServerOriginKey(lhs) ?: return false
    val rhsKey = normalizedServerOriginKey(rhs) ?: return false
    return lhsKey == rhsKey
}

/**
 * Connection lifecycle state for a voice room session.
 */
sealed interface VoiceConnectionState {
    data object Disconnected : VoiceConnectionState
    data class Connecting(val roomName: String) : VoiceConnectionState
    data class Connected(val roomName: String) : VoiceConnectionState
    data class Failed(val message: String) : VoiceConnectionState
}

enum class TalkingState {
    Passive,
    Talking,
}

enum class AudioDeviceKind {
    BLUETOOTH,
    WIRED_HEADSET,
    EARPIECE,
    SPEAKERPHONE,
    OTHER,
}

data class VoiceAudioDevice(
    val id: String,
    val name: String,
    val kind: AudioDeviceKind,
    val isSelected: Boolean = false,
)

enum class E2EEKeySize(val bits: Int) {
    BITS_128(128),
    BITS_256(256),
}

/**
 * Cross-SDK key derivation contract for LiveKit SFrame E2EE:
 * - [PASSPHRASE_PBKDF2]: UTF-8 passphrase string (PBKDF2 derivation across JS/Swift/Rust/Android)
 * - [RAW_BYTES_HKDF]: raw key bytes (HKDF derivation across JS/Swift/Rust/Android)
 */
enum class E2EEKeyInputKind {
    PASSPHRASE_PBKDF2,
    RAW_BYTES_HKDF,
}

/**
 * End-to-End Encryption (SFrame) configuration aligned with cross-SDK LiveKit parameters.
 * Secrets are strictly redacted in [toString] and cleared via [zeroize] on disconnect.
 */
data class E2EEConfig(
    val passphrase: String? = null,
    val rawKeyBytes: ByteArray? = null,
    val keySize: E2EEKeySize = E2EEKeySize.BITS_128,
    val ratchetSalt: String = DEFAULT_RATCHET_SALT,
    val ratchetWindowSize: Int = DEFAULT_RATCHET_WINDOW_SIZE,
    val keyRingSize: Int = DEFAULT_KEY_RING_SIZE,
    val failureTolerance: Int = DEFAULT_FAILURE_TOLERANCE,
    val enableSharedKey: Boolean = true,
) {
    val keyInputKind: E2EEKeyInputKind
        get() = when {
            rawKeyBytes != null && rawKeyBytes.isNotEmpty() -> E2EEKeyInputKind.RAW_BYTES_HKDF
            !passphrase.isNullOrEmpty() -> E2EEKeyInputKind.PASSPHRASE_PBKDF2
            else -> throw IllegalArgumentException("E2EEConfig requires either a passphrase or non-empty rawKeyBytes")
        }

    fun validate() {
        require((passphrase?.isNotEmpty() == true) xor (rawKeyBytes?.isNotEmpty() == true)) {
            "Provide exactly one of passphrase (PBKDF2) or rawKeyBytes (HKDF)"
        }
        require(ratchetSalt.isNotBlank()) { "ratchetSalt must not be blank" }
        require(ratchetWindowSize >= 0) { "ratchetWindowSize must be non-negative" }
        require(keyRingSize in 1..255) { "keyRingSize must be in 1..255" }
        if (rawKeyBytes != null) {
            val expectedBytes = keySize.bits / 8
            require(rawKeyBytes.size >= expectedBytes) {
                "rawKeyBytes must be at least $expectedBytes bytes for ${keySize.name}"
            }
        }
    }

    /** Zeroes any mutable raw key material held by this config instance. */
    fun zeroize() {
        rawKeyBytes?.fill(0)
    }

    override fun toString(): String =
        "E2EEConfig(keyInputKind=${if (rawKeyBytes != null) E2EEKeyInputKind.RAW_BYTES_HKDF else E2EEKeyInputKind.PASSPHRASE_PBKDF2}, " +
            "keySize=$keySize, ratchetSalt=<redacted>, ratchetWindowSize=$ratchetWindowSize, " +
            "keyRingSize=$keyRingSize, failureTolerance=$failureTolerance, enableSharedKey=$enableSharedKey, secret=<redacted>)"

    override fun equals(other: Any?): Boolean {
        if (this === other) return true
        if (other !is E2EEConfig) return false
        return passphrase == other.passphrase &&
            rawKeyBytes.contentEquals(other.rawKeyBytes) &&
            keySize == other.keySize &&
            ratchetSalt == other.ratchetSalt &&
            ratchetWindowSize == other.ratchetWindowSize &&
            keyRingSize == other.keyRingSize &&
            failureTolerance == other.failureTolerance &&
            enableSharedKey == other.enableSharedKey
    }

    override fun hashCode(): Int {
        var result = passphrase?.hashCode() ?: 0
        result = 31 * result + (rawKeyBytes?.contentHashCode() ?: 0)
        result = 31 * result + keySize.hashCode()
        result = 31 * result + ratchetSalt.hashCode()
        result = 31 * result + ratchetWindowSize
        result = 31 * result + keyRingSize
        result = 31 * result + failureTolerance
        result = 31 * result + enableSharedKey.hashCode()
        return result
    }

    companion object {
        const val DEFAULT_RATCHET_SALT = "LKFrameEncryptionKey"
        const val DEFAULT_RATCHET_WINDOW_SIZE = 16
        const val DEFAULT_KEY_RING_SIZE = 16
        const val DEFAULT_FAILURE_TOLERANCE = -1
    }
}

enum class ScreenShareStep {
    IDLE,
    AUTHORIZED,
    FOREGROUND_SERVICE_STARTED,
    SHARING,
}

/**
 * Client-side screen capture quality preset for Track 1 (Android MediaProjection screen share).
 */
enum class ScreenSharePreset(
    val wireValue: String,
    val displayName: String,
    val shortLabel: String,
    val detailText: String,
    val targetWidth: Int,
    val targetHeight: Int,
    val targetFps: Int,
) {
    P720_30(
        wireValue = "720p30",
        displayName = "720p · 30 fps",
        shortLabel = "720p30",
        detailText = "Balanced clarity & low battery usage (1280×720 @ 30 fps).",
        targetWidth = 1280,
        targetHeight = 720,
        targetFps = 30,
    ),
    P1080_60(
        wireValue = "1080p60",
        displayName = "1080p · 60 fps",
        shortLabel = "1080p60",
        detailText = "Crisp motion (1920×1080 @ 60 fps, up to 6 Mbps).",
        targetWidth = 1920,
        targetHeight = 1080,
        targetFps = 60,
    ),
    SOURCE(
        wireValue = "source",
        displayName = "Source",
        shortLabel = "Source",
        detailText = "Highest available resolution & frame rate from display capture.",
        targetWidth = 3840,
        targetHeight = 2160,
        targetFps = 60,
    ),
}

/**
 * Per-stream independent audio override (decoupled from participant microphone volume/ducking;
 * global deafen still silences stream audio output).
 */
data class StreamAudioOverride(
    val volume: Float = DEFAULT_VOLUME,
    val isMuted: Boolean = false,
) {
    val effectiveVolume: Float
        get() = if (isMuted) 0f else volume.coerceIn(MIN_VOLUME, MAX_VOLUME)

    companion object {
        const val MIN_VOLUME = 0f
        const val MAX_VOLUME = 2f
        const val DEFAULT_VOLUME = 1f
    }
}

/**
 * Read-only metadata for a published remote video track in the active LiveKit room.
 */
data class LiveVideoTrackInfo(
    val trackSid: String,
    val participantIdentity: String,
    val source: String = "screen_share",
    val isSubscribed: Boolean = false,
    val isMuted: Boolean = false,
    val width: Int? = null,
    val height: Int? = null,
    val hasAudio: Boolean = false,
    val audioTrackSid: String? = null,
)

/**
 * Redacted inbound video QoS metrics for the LiveStage stats HUD.
 * Strictly omits candidate IPs, ports, TURN URLs, and JWTs.
 */
data class VideoQoSSnapshot(
    val width: Int? = null,
    val height: Int? = null,
    val fps: Int? = null,
    val bitrateKbps: Double? = null,
    val packetLossRatio: Double? = null,
    val jitterMs: Double? = null,
    val rttMs: Double? = null,
    val codec: String? = null,
    val layer: String? = null,
)

/**
 * JSON payload carried by `PerformRpc("mumbo.channel.switch")`, aligned with
 * `server/internal/livekit/rpc.go` and `clients/apple/Sources/MumboCore/ChannelSwitch.swift`.
 * Raw [token] is strictly redacted in [toString].
 */
@Serializable
data class ChannelSwitchCommand(
    @SerialName("request_id")
    val requestId: String,
    @SerialName("source_room")
    val sourceRoom: String = "",
    @SerialName("target_channel_id")
    val targetChannelId: String,
    @SerialName("target_room_name")
    val targetRoomName: String,
    val url: String,
    val token: String,
    val reason: String? = null,
    @SerialName("issued_at")
    val issuedAt: String,
    @SerialName("expires_at")
    val expiresAt: String,
) {
    override fun toString(): String =
        "ChannelSwitchCommand(requestId=$requestId, sourceRoom=$sourceRoom, " +
            "targetChannelId=$targetChannelId, targetRoomName=$targetRoomName, " +
            "url=$url, token=<redacted>, expiresAt=$expiresAt)"
}

/** JSON acknowledgement returned from the `mumbo.channel.switch` RPC handler. */
@Serializable
data class ChannelSwitchAck(
    val accepted: Boolean,
    @SerialName("request_id")
    val requestId: String,
    @SerialName("target_channel_id")
    val targetChannelId: String? = null,
    @SerialName("target_room_name")
    val targetRoomName: String? = null,
    @SerialName("error_code")
    val errorCode: String? = null,
    val message: String? = null,
)

data class VoiceParticipant(
    val id: String,
    val displayName: String,
    val channelId: String,
    val isMuted: Boolean = false,
    val isDeafened: Boolean = false,
    val talkingState: TalkingState = TalkingState.Passive,
    val avatarUrl: String? = null,
)

/**
 * Lifecycle state of the isolated secondary Live-Stream room on Node B (`stream_split == true`).
 */
enum class SplitStreamStatus {
    DISCONNECTED,
    CONNECTING,
    CONNECTED,
    FAILED,
}

data class SplitStreamRoomState(
    val status: SplitStreamStatus = SplitStreamStatus.DISCONNECTED,
    val streamNodeId: String? = null,
    val streamNodeRegion: String? = null,
    val liveRoomName: String? = null,
    val errorMessage: String? = null,
) {
    val isConnected: Boolean
        get() = status == SplitStreamStatus.CONNECTED

    val isActive: Boolean
        get() = status != SplitStreamStatus.DISCONNECTED

    val splitBadgeLabel: String?
        get() = formatSplitNodeBadgeLabel(
            streamSplit = isActive || !streamNodeId.isNullOrBlank() || !streamNodeRegion.isNullOrBlank(),
            streamNodeRegion = streamNodeRegion,
            streamNodeId = streamNodeId,
        )

    override fun toString(): String =
        "SplitStreamRoomState(status=$status, streamNodeId=$streamNodeId, " +
            "streamNodeRegion=$streamNodeRegion, liveRoomName=$liveRoomName, " +
            "errorMessage=${if (errorMessage != null) "<redacted>" else "null"})"

    companion object {
        val DISCONNECTED = SplitStreamRoomState()

        fun sanitizeError(raw: String?, explicitSecret: String? = null): String {
            val cleaned = redactSensitiveMediaText(raw?.trim().orEmpty(), explicitSecret)
                .replace('\r', ' ')
                .replace('\n', ' ')
                .trim()
            return if (cleaned.isEmpty()) "Live-Stream node unavailable." else cleaned
        }
    }
}

/**
 * Pure routing helper determining whether a primary Voice channel switch can reuse the
 * existing audio session or whether the secondary Live-Stream room must be torn down/reconnected.
 */
data class SplitStreamRoutingDecision(
    val isSameVoiceOriginWarmEligible: Boolean,
    val shouldConnectSecondaryStreamRoom: Boolean,
    val shouldDisconnectSecondaryStreamRoom: Boolean,
) {
    companion object {
        fun evaluate(
            activeVoiceUrl: String?,
            nextVoiceUrl: String,
            previousStreamSplit: Boolean,
            previousStreamNodeId: String?,
            previousLiveRoomName: String?,
            previousStreamConnected: Boolean,
            nextStreamSplit: Boolean,
            nextStreamNodeId: String?,
            nextLiveRoomName: String?,
        ): SplitStreamRoutingDecision {
            val sameOrigin = activeVoiceUrl?.let { isSameServerOrigin(it, nextVoiceUrl) } ?: false
            if (!nextStreamSplit) {
                return SplitStreamRoutingDecision(
                    isSameVoiceOriginWarmEligible = sameOrigin,
                    shouldConnectSecondaryStreamRoom = false,
                    shouldDisconnectSecondaryStreamRoom = previousStreamSplit || previousStreamConnected,
                )
            }
            val streamChanged = !previousStreamSplit ||
                !previousStreamConnected ||
                previousStreamNodeId != nextStreamNodeId ||
                previousLiveRoomName != nextLiveRoomName
            return SplitStreamRoutingDecision(
                isSameVoiceOriginWarmEligible = sameOrigin,
                shouldConnectSecondaryStreamRoom = streamChanged,
                shouldDisconnectSecondaryStreamRoom = streamChanged && (previousStreamSplit || previousStreamConnected),
            )
        }
    }
}

data class VoiceSessionSnapshot(
    val connectionState: VoiceConnectionState = VoiceConnectionState.Disconnected,
    val isMuted: Boolean = false,
    val isDeafened: Boolean = false,
    val isScreenSharing: Boolean = false,
    val isRecording: Boolean = false,
    val e2eeEnabled: Boolean = false,
    val availableAudioDevices: List<VoiceAudioDevice> = emptyList(),
    val selectedAudioDeviceId: String? = null,
    val mediaQoS: MediaQoSSnapshot? = null,
    val liveVideoTracks: List<LiveVideoTrackInfo> = emptyList(),
    val videoQoSByTrackSid: Map<String, VideoQoSSnapshot> = emptyMap(),
    val screenSharePreset: ScreenSharePreset = ScreenSharePreset.P1080_60,
    val participants: List<VoiceParticipant> = emptyList(),
    val switchStatus: ChannelSwitchStatus = ChannelSwitchStatus(),
    val splitStreamState: SplitStreamRoomState = SplitStreamRoomState.DISCONNECTED,
    val micPublishError: String? = null,
    val localInputMonitorLevel: Float = 0f,
    val localInputMonitorDbfs: Float = -60f,
    val downlinkAudioStatus: DownlinkAudioStatus = DownlinkAudioStatus.DEFAULT_DIRECT,
)
