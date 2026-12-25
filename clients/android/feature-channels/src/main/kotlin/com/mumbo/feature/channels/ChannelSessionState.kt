package com.mumbo.feature.channels

import com.mumbo.core.mcp.MediaQoSSnapshot
import com.mumbo.core.network.AttachmentResponse
import com.mumbo.core.network.Channel
import com.mumbo.core.network.ChannelNode
import com.mumbo.core.network.FlatChannelRow
import com.mumbo.core.network.PresenceParticipant
import com.mumbo.core.network.ServerBookmark
import com.mumbo.core.network.ServerInfo
import com.mumbo.core.network.buildChannelTree
import com.mumbo.core.network.filterChannelTree
import com.mumbo.core.network.flattenChannelTree
import com.mumbo.core.voice.ChannelSwitchStatus
import com.mumbo.core.voice.VoiceAudioDevice
import com.mumbo.core.voice.VoiceConnectionState
import com.mumbo.core.voice.VoiceParticipant
import kotlin.math.abs

enum class TransmitMode {
    VAD,
    PTT,
}

enum class VadDetectionMode {
    AMPLITUDE,
    SIGNAL_TO_NOISE,
}

enum class ChannelTab {
    CHANNELS,
    MESSAGES,
}

enum class FeedbackType {
    Info,
    Success,
    Error,
}

data class FeedbackMessage(
    val type: FeedbackType,
    val message: String,
)

/**
 * Audio / VAD settings state replicated from `docs/ui-reference/neomumble/design-tokens.md` §3.3
 * and `screens-catalog.md` §§2, 9.
 */
data class AudioSettingsState(
    val detectionMode: VadDetectionMode = VadDetectionMode.AMPLITUDE,
    val lowerThreshold: Float = 0.30f,
    val upperThreshold: Float = 0.60f,
    val silenceHoldMs: Int = 100,
    val micVolume: Float = 1.0f,
    val stereoInput: Boolean = false,
) {
    fun withClampedThresholds(lower: Float, upper: Float): AudioSettingsState {
        val safeLower = lower.coerceIn(0f, 1f - MIN_THRESHOLD_GAP)
        val safeUpper = upper.coerceIn(safeLower + MIN_THRESHOLD_GAP, 1f)
        return copy(lowerThreshold = safeLower, upperThreshold = safeUpper)
    }

    companion object {
        const val MIN_THRESHOLD_GAP = 0.05f
        const val MIN_SILENCE_HOLD_MS = 0
        const val MAX_SILENCE_HOLD_MS = 300
        const val MIN_MIC_VOLUME = 0f
        const val MAX_MIC_VOLUME = 2f
    }
}

/**
 * Per-user local audio override (`design-tokens.md` §5: `0.0..3.0`, magnetic snap at `1.0 ± 0.025`).
 */
data class UserAudioOverride(
    val volume: Float = DEFAULT_VOLUME,
    val isLocallyMuted: Boolean = false,
) {
    val isDefault: Boolean
        get() = abs(volume - DEFAULT_VOLUME) <= 0.001f && !isLocallyMuted

    companion object {
        const val MIN_VOLUME = 0f
        const val MAX_VOLUME = 3f
        const val DEFAULT_VOLUME = 1f
        const val SNAP_TOLERANCE = 0.025f

        /** Applies range clamping and magnetic snap to `100%` within `±0.025`. */
        fun snapVolume(raw: Float): Float {
            val clamped = raw.coerceIn(MIN_VOLUME, MAX_VOLUME)
            return if (abs(clamped - DEFAULT_VOLUME) <= SNAP_TOLERANCE) {
                DEFAULT_VOLUME
            } else {
                clamped
            }
        }
    }
}

enum class PendingAttachmentStatus {
    Compressing,
    Uploading,
    Ready,
    Failed,
}

data class PendingAttachment(
    val localId: String,
    val displayName: String,
    val status: PendingAttachmentStatus,
    val attachmentId: String? = null,
    val previewBytes: ByteArray? = null,
    val errorMessage: String? = null,
) {
    override fun equals(other: Any?): Boolean {
        if (this === other) return true
        if (other !is PendingAttachment) return false
        return localId == other.localId &&
            displayName == other.displayName &&
            status == other.status &&
            attachmentId == other.attachmentId &&
            errorMessage == other.errorMessage &&
            ((previewBytes == null && other.previewBytes == null) ||
                (previewBytes != null && other.previewBytes != null && previewBytes.contentEquals(other.previewBytes)))
    }

    override fun hashCode(): Int {
        var result = localId.hashCode()
        result = 31 * result + displayName.hashCode()
        result = 31 * result + status.hashCode()
        result = 31 * result + (attachmentId?.hashCode() ?: 0)
        result = 31 * result + (previewBytes?.contentHashCode() ?: 0)
        result = 31 * result + (errorMessage?.hashCode() ?: 0)
        return result
    }

    override fun toString(): String {
        return "PendingAttachment(localId=$localId, displayName=$displayName, status=$status, " +
            "attachmentId=$attachmentId, previewBytes=${previewBytes?.size ?: 0}, errorMessage=$errorMessage)"
    }
}

/**
 * Local in-channel chat message model for the replicated NeoMumble Messages pane.
 */
data class ChannelChatMessage(
    val id: String,
    val channelId: String,
    val senderId: String,
    val senderName: String,
    val body: String,
    val timestampLabel: String,
    val isLocal: Boolean = false,
    val isSystem: Boolean = false,
    val attachmentIds: List<String> = emptyList(),
)

data class ChannelSessionUiState(
    val bookmarks: List<ServerBookmark> = listOf(ServerBookmark.LOCAL_DEV_DEFAULT),
    val activeBookmark: ServerBookmark? = null,
    val serverInfo: ServerInfo? = null,
    val channels: List<Channel> = emptyList(),
    val presenceParticipants: List<PresenceParticipant> = emptyList(),
    val voiceParticipants: List<VoiceParticipant> = emptyList(),
    val selectedChannelId: String? = null,
    val activeChannelId: String? = null,
    val searchQuery: String = "",
    val connectionState: VoiceConnectionState = VoiceConnectionState.Disconnected,
    val mediaQoS: MediaQoSSnapshot? = null,
    val isMuted: Boolean = false,
    val isDeafened: Boolean = false,
    val isScreenSharing: Boolean = false,
    val isRecording: Boolean = false,
    val e2eeEnabled: Boolean = false,
    val allowScreenShare: Boolean = true,
    val availableAudioDevices: List<VoiceAudioDevice> = emptyList(),
    val selectedAudioDeviceId: String? = null,
    val audioSettings: AudioSettingsState = AudioSettingsState(),
    val userAudioOverrides: Map<String, UserAudioOverride> = emptyMap(),
    val chatMessagesByChannel: Map<String, List<ChannelChatMessage>> = emptyMap(),
    val pendingAttachments: List<PendingAttachment> = emptyList(),
    val attachmentMetadataById: Map<String, AttachmentResponse> = emptyMap(),
    val activeTab: ChannelTab = ChannelTab.CHANNELS,
    val transmitMode: TransmitMode = TransmitMode.VAD,
    val isPttPressed: Boolean = false,
    val isLoading: Boolean = false,
    val isRefreshingChannels: Boolean = false,
    val switchStatus: ChannelSwitchStatus = ChannelSwitchStatus(),
    val feedback: FeedbackMessage? = null,
) {
    val participantsByChannel: Map<String, List<VoiceParticipant>>
        get() {
            val merged = LinkedHashMap<String, MutableList<VoiceParticipant>>()
            for (presence in presenceParticipants) {
                if (presence.channelId == activeChannelId &&
                    voiceParticipants.any { it.id == presence.identity }
                ) {
                    continue
                }
                merged.getOrPut(presence.channelId) { mutableListOf() }.add(
                    VoiceParticipant(
                        id = presence.identity,
                        displayName = presence.displayName,
                        channelId = presence.channelId,
                        isMuted = presence.isMuted,
                    ),
                )
            }
            for (participant in voiceParticipants) {
                merged.getOrPut(participant.channelId) { mutableListOf() }.add(participant)
            }
            return merged.mapValues { (_, list) ->
                list.sortedWith(
                    compareBy<VoiceParticipant> { it.displayName.lowercase() }
                        .thenBy { it.id },
                )
            }
        }

    val channelTree: List<ChannelNode>
        get() = buildChannelTree(channels)

    val visibleChannelRows: List<FlatChannelRow>
        get() {
            val terms = participantsByChannel.mapValues { (_, list) ->
                list.flatMap { listOf(it.displayName, it.id) }
            }
            val filtered = filterChannelTree(
                nodes = channelTree,
                query = searchQuery,
                participantTermsByChannel = terms,
            )
            return flattenChannelTree(filtered)
        }

    val activeChannel: Channel?
        get() = channels.firstOrNull { it.id == activeChannelId }

    val selectedChannel: Channel?
        get() = channels.firstOrNull { it.id == selectedChannelId }

    val currentChatChannelId: String?
        get() = activeChannelId ?: selectedChannelId ?: serverInfo?.rootChannelId

    val currentChatMessages: List<ChannelChatMessage>
        get() = currentChatChannelId?.let { chatMessagesByChannel[it] }.orEmpty()

    fun userAudioOverride(userId: String): UserAudioOverride =
        userAudioOverrides[userId] ?: UserAudioOverride()
}
