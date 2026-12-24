package com.mumbo.core.voice

import com.mumbo.core.mcp.MediaQoSSnapshot
import kotlinx.serialization.SerialName
import kotlinx.serialization.Serializable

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
)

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
    val participants: List<VoiceParticipant> = emptyList(),
)
