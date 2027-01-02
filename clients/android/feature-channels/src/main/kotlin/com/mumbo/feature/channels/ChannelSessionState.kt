package com.mumbo.feature.channels

import androidx.compose.runtime.Immutable
import com.mumbo.feature.channels.ui.UpdateUiState
import com.mumbo.core.mcp.MediaQoSSnapshot
import com.mumbo.core.network.AttachmentResponse
import com.mumbo.core.network.BookmarkAuthMode
import com.mumbo.core.network.Channel
import com.mumbo.core.network.ChannelLiveResponse
import com.mumbo.core.network.ChannelNode
import com.mumbo.core.network.CreateWhipIngressResponse
import com.mumbo.core.network.DirectConversation
import com.mumbo.core.network.DirectReadCursor
import com.mumbo.core.network.DownlinkAudioMode
import com.mumbo.core.network.FlatChannelRow
import com.mumbo.core.network.LiveStream
import com.mumbo.core.network.LiveStreamPreset
import com.mumbo.core.network.MediaNodeSummary
import com.mumbo.core.network.PeerReadReceipt
import com.mumbo.core.network.PresenceParticipant
import com.mumbo.core.network.ReactionSummary
import com.mumbo.core.network.ReadCursorDto
import com.mumbo.core.network.SavedIdentitySummary
import com.mumbo.core.network.ServerBookmark
import com.mumbo.core.network.ServerInfo
import com.mumbo.core.network.buildChannelTree
import com.mumbo.core.network.canonicalAuthServerUrl
import com.mumbo.core.network.filterChannelTree
import com.mumbo.core.network.flattenChannelTree
import com.mumbo.core.network.formatSplitNodeBadgeLabel
import com.mumbo.core.network.preferredDisplayHandle
import com.mumbo.core.network.preferredDisplayLabel
import com.mumbo.core.voice.ChannelSwitchPhase
import com.mumbo.core.voice.ChannelSwitchStatus
import com.mumbo.core.voice.DownlinkAudioStatus
import com.mumbo.core.voice.JoinTimingDiagnostics
import com.mumbo.core.voice.LiveVideoTrackInfo
import com.mumbo.core.voice.ScreenSharePreset
import com.mumbo.core.voice.SplitStreamRoomState
import com.mumbo.core.voice.SplitStreamStatus
import com.mumbo.core.voice.StreamAudioOverride
import com.mumbo.core.voice.VideoQoSSnapshot
import com.mumbo.core.voice.VoiceAudioDevice
import com.mumbo.core.voice.VoiceConnectionState
import com.mumbo.core.voice.VoiceParticipant
import java.net.URI
import java.net.URISyntaxException
import java.util.Locale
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

enum class GoLiveTab {
    SCREEN_SHARE,
    WHIP,
}

/**
 * High-frequency local microphone monitor telemetry emitted outside monolithic
 * [ChannelSessionUiState] so PCM callbacks never recompose root or scroll panes.
 */
@Immutable
data class LocalInputMonitorState(
    val level: Float = 0f,
    val dbfs: Float = -60f,
)

/**
 * High-frequency active speaker ID set emitted outside monolithic [ChannelSessionUiState]
 * using structural set equality so voice activity pulses only invalidate affected avatars.
 */
@Immutable
data class SpeakingState(
    val activeSpeakerIds: Set<String> = emptySet(),
    val isLocalSpeaking: Boolean = false,
)

/**
 * Isolated channel-switch transition progress state emitted outside monolithic
 * [ChannelSessionUiState] so `CONNECT_MILESTONES` ticks and transport switch updates
 * only invalidate leaf transition chrome and target row indicators.
 */
@Immutable
data class ChannelSwitchUiState(
    val status: ChannelSwitchStatus = ChannelSwitchStatus(),
) {
    val generation: Long
        get() = status.generation

    val targetChannelId: String?
        get() = status.targetChannelId

    val targetChannelName: String?
        get() = status.targetChannelName

    val phase: ChannelSwitchPhase
        get() = status.phase

    val progress: Float
        get() = status.progress

    val clampedProgress: Float
        get() = status.clampedProgress

    val errorMessage: String?
        get() = status.errorMessage

    val timing: JoinTimingDiagnostics?
        get() = status.timing

    val isActive: Boolean
        get() = status.isActive

    val isFailed: Boolean
        get() = status.isFailed

    val isVisible: Boolean
        get() = status.isVisible

    val displayChannelName: String?
        get() = status.displayChannelName

    val accessibilitySummary: String?
        get() = status.accessibilitySummary

    fun isTargeting(channelId: String): Boolean = status.isTargeting(channelId)
}

/**
 * Per-channel LiveStage capability & concurrency metadata derived from `GET /api/v1/channels/{id}/live`.
 */
@Immutable
data class ChannelLiveConfig(
    val channelId: String,
    val roomName: String = "",
    val voiceNodeId: String? = null,
    val streamNodeId: String? = null,
    val streamNodeRegion: String? = null,
    val streamSplit: Boolean = false,
    val e2eeEnabled: Boolean = false,
    val whipAvailable: Boolean = false,
    val maxConcurrentStreams: Int = ChannelLiveResponse.DEFAULT_MAX_CONCURRENT_STREAMS,
    val activeCount: Int = 0,
) {
    val safeMaxConcurrentStreams: Int
        get() = maxConcurrentStreams.coerceAtLeast(1)

    val hasCapacity: Boolean
        get() = activeCount < safeMaxConcurrentStreams

    val canStartWhip: Boolean
        get() = !e2eeEnabled && whipAvailable && hasCapacity

    val splitBadgeLabel: String?
        get() = formatSplitNodeBadgeLabel(
            streamSplit = streamSplit,
            streamNodeRegion = streamNodeRegion,
            streamNodeId = streamNodeId,
        )
}

/**
 * Strictly volatile in-memory WHIP session holding the one-time `stream_key` in a zeroizable
 * [ByteArray]. Never persisted, serialized, placed in `SavedStateHandle`, logged, or exposed via MCP.
 */
class EphemeralWhipSession(
    val ingressId: String,
    val channelId: String,
    val roomName: String,
    val participantIdentity: String,
    val ownerIdentity: String,
    val title: String,
    val preset: LiveStreamPreset,
    val enableTranscoding: Boolean,
    whipUrl: String,
    streamKey: String,
    val status: String,
    val createdAt: String,
    val idleExpiresAt: String? = null,
    val hasCopiedStreamKey: Boolean = false,
) {
    private var whipUrlInternal: String = whipUrl
    private var streamKeyBytes: ByteArray = streamKey.toByteArray(Charsets.UTF_8)

    @Volatile
    var isWiped: Boolean = streamKeyBytes.isEmpty() && whipUrlInternal.isEmpty()
        private set

    val whipUrl: String
        get() = if (isWiped) "" else whipUrlInternal

    val streamKey: String
        get() = if (isWiped || streamKeyBytes.isEmpty()) "" else String(streamKeyBytes, Charsets.UTF_8)

    val hasLiveSecret: Boolean
        get() = !isWiped && streamKeyBytes.isNotEmpty()

    /** Explicitly zeroes the in-memory secret buffer and clears `whipUrl`. */
    fun wipe() {
        streamKeyBytes.fill(0)
        streamKeyBytes = ByteArray(0)
        whipUrlInternal = ""
        isWiped = true
    }

    fun copyWithCopiedFlag(): EphemeralWhipSession = EphemeralWhipSession(
        ingressId = ingressId,
        channelId = channelId,
        roomName = roomName,
        participantIdentity = participantIdentity,
        ownerIdentity = ownerIdentity,
        title = title,
        preset = preset,
        enableTranscoding = enableTranscoding,
        whipUrl = whipUrl,
        streamKey = streamKey,
        status = status,
        createdAt = createdAt,
        idleExpiresAt = idleExpiresAt,
        hasCopiedStreamKey = true,
    )

    override fun toString(): String =
        "EphemeralWhipSession(ingressId=$ingressId, channelId=$channelId, " +
            "preset=${preset.wireValue}, status=$status, " +
            "whipUrl=<redacted>, streamKey=<redacted>, isWiped=$isWiped)"

    override fun equals(other: Any?): Boolean {
        if (this === other) return true
        if (other !is EphemeralWhipSession) return false
        return ingressId == other.ingressId &&
            channelId == other.channelId &&
            roomName == other.roomName &&
            participantIdentity == other.participantIdentity &&
            ownerIdentity == other.ownerIdentity &&
            title == other.title &&
            preset == other.preset &&
            enableTranscoding == other.enableTranscoding &&
            whipUrlInternal == other.whipUrlInternal &&
            streamKeyBytes.contentEquals(other.streamKeyBytes) &&
            status == other.status &&
            createdAt == other.createdAt &&
            idleExpiresAt == other.idleExpiresAt &&
            hasCopiedStreamKey == other.hasCopiedStreamKey &&
            isWiped == other.isWiped
    }

    override fun hashCode(): Int {
        var result = ingressId.hashCode()
        result = 31 * result + channelId.hashCode()
        result = 31 * result + roomName.hashCode()
        result = 31 * result + preset.hashCode()
        result = 31 * result + streamKeyBytes.contentHashCode()
        result = 31 * result + isWiped.hashCode()
        result = 31 * result + hasCopiedStreamKey.hashCode()
        return result
    }

    companion object {
        fun fromResponse(response: CreateWhipIngressResponse): EphemeralWhipSession =
            EphemeralWhipSession(
                ingressId = response.ingressId,
                channelId = response.channelId,
                roomName = response.roomName,
                participantIdentity = response.participantIdentity,
                ownerIdentity = response.ownerIdentity,
                title = response.title,
                preset = response.preset,
                enableTranscoding = response.enableTranscoding,
                whipUrl = response.whipUrl,
                streamKey = response.streamKey,
                status = response.status,
                createdAt = response.createdAt,
                idleExpiresAt = response.idleExpiresAt,
            )
    }
}

enum class FeedbackType {
    Info,
    Success,
    Error,
}

enum class FeedbackAction {
    OPEN_ACCOUNT_AUTH,
}

@Immutable
data class FeedbackMessage(
    val type: FeedbackType,
    val message: String,
    val action: FeedbackAction? = null,
    val actionLabel: String? = null,
)

/**
 * Redacted summary of the signed-in server account held in UI state.
 * Strictly omits raw access/refresh tokens so secrets never enter Compose state, logs, or MCP snapshots.
 */
@Immutable
data class ResolvedAccountSummary(
    val userId: String,
    val displayName: String,
    val username: String = "",
    val provider: String = "guest",
    val authMethod: String = "guest",
    val expiresAt: String = "",
) {
    val isGuest: Boolean
        get() = authMethod.equals("guest", ignoreCase = true) ||
            provider.equals("guest", ignoreCase = true)

    val isSignedInAccount: Boolean
        get() = !isGuest && userId.isNotBlank()

    val preferredDisplayLabel: String
        get() = preferredDisplayLabel(
            displayName = displayName,
            username = username,
            userId = userId,
            isGuest = isGuest,
        )

    val preferredHandle: String?
        get() = preferredDisplayHandle(
            username = username,
            userId = userId,
        )
}

/**
 * Audio / VAD settings state replicated from `docs/ui-reference/neomumble/design-tokens.md` §3.3
 * and `screens-catalog.md` §§2, 9.
 */
@Immutable
data class AudioSettingsState(
    val detectionMode: VadDetectionMode = VadDetectionMode.AMPLITUDE,
    val lowerThreshold: Float = 0.30f,
    val upperThreshold: Float = 0.60f,
    val silenceHoldMs: Int = 100,
    val micVolume: Float = 1.0f,
    val stereoInput: Boolean = false,
    val downlinkAudioMode: DownlinkAudioMode = DownlinkAudioMode.Mixed,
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
 * Per-user downlink audio routing status (`Server Mix` vs `Split Track · Local FX`).
 */
enum class UserAudioRoutingStatus {
    ServerMix,
    SplitLocalFx,
}

/**
 * Per-user local audio override (`design-tokens.md` §5: `0.0..3.0`, magnetic snap at `1.0 ± 0.025`,
 * plus ADR-0009 per-`(server, remote_user)` split-out preference and local FX hook).
 */
@Immutable
data class UserAudioOverride(
    val volume: Float = DEFAULT_VOLUME,
    val isLocallyMuted: Boolean = false,
    val isSplit: Boolean = false,
    val hasLocalFx: Boolean = false,
    val routingStatus: UserAudioRoutingStatus = UserAudioRoutingStatus.ServerMix,
) {
    val isDefault: Boolean
        get() = abs(volume - DEFAULT_VOLUME) <= 0.001f && !isLocallyMuted && !isSplit && !hasLocalFx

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

@Immutable
data class PendingAttachment(
    val localId: String,
    val displayName: String,
    val status: PendingAttachmentStatus,
    val attachmentId: String? = null,
    val previewBytes: ByteArray? = null,
    val errorMessage: String? = null,
    val isLivePhoto: Boolean = false,
    val liveVideoTempPath: String? = null,
    val livePhotoWarning: String? = null,
) {
    override fun equals(other: Any?): Boolean {
        if (this === other) return true
        if (other !is PendingAttachment) return false
        return localId == other.localId &&
            displayName == other.displayName &&
            status == other.status &&
            attachmentId == other.attachmentId &&
            errorMessage == other.errorMessage &&
            isLivePhoto == other.isLivePhoto &&
            liveVideoTempPath == other.liveVideoTempPath &&
            livePhotoWarning == other.livePhotoWarning &&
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
        result = 31 * result + isLivePhoto.hashCode()
        result = 31 * result + (liveVideoTempPath?.hashCode() ?: 0)
        result = 31 * result + (livePhotoWarning?.hashCode() ?: 0)
        return result
    }

    override fun toString(): String {
        return "PendingAttachment(localId=$localId, displayName=$displayName, status=$status, " +
            "attachmentId=$attachmentId, previewBytes=${previewBytes?.size ?: 0}, " +
            "errorMessage=$errorMessage, isLivePhoto=$isLivePhoto, " +
            "hasLiveVideo=${!liveVideoTempPath.isNullOrBlank()}, " +
            "hasLivePhotoWarning=${!livePhotoWarning.isNullOrBlank()})"
    }
}

enum class MessageDeliveryState {
    SENDING,
    SENT,
    FAILED,
}

/**
 * Local in-channel chat message model for the replicated NeoMumble Messages pane.
 */
@Immutable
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
    val timestampEpochMs: Long = 0L,
    val deliveryState: MessageDeliveryState = MessageDeliveryState.SENT,
    val deliveryError: String? = null,
    val seq: Long = 0L,
    val clientMsgId: String = "",
    val mentionIdentities: List<String> = emptyList(),
    val mentionAll: Boolean = false,
    val editedAt: String? = null,
    val deletedAt: String? = null,
    val replyToId: String? = null,
    val reactions: List<ReactionSummary> = emptyList(),
)

@Immutable
data class MovePasswordPromptState(
    val participant: VoiceParticipant,
    val targetChannel: Channel,
    val reason: String? = null,
    val errorMessage: String? = null,
    val isRetry: Boolean = false,
)

/**
 * Pure geometry metrics for concentric chat sender header pills (`D = H - 2p`),
 * aligned with `docs/ui-reference/neomumble-chrome-v3/README.md` §4.
 */
@Immutable
data class ConcentricPillMetrics(
    val heightDp: Float,
    val paddingDp: Float,
) {
    val outerRadiusDp: Float get() = heightDp / 2f
    val avatarDiameterDp: Float get() = heightDp - 2f * paddingDp
    val avatarRadiusDp: Float get() = avatarDiameterDp / 2f
    val avatarCenterXDp: Float get() = paddingDp + avatarRadiusDp
    val avatarCenterYDp: Float get() = paddingDp + avatarRadiusDp

    companion object {
        const val DEFAULT_PADDING_DP: Float = 3f
        const val DEFAULT_TRAILING_PADDING_DP: Float = 12f
        const val MIN_AVATAR_DIAMETER_DP: Float = 12f
        const val DEFAULT_HEIGHT_DP: Float = 30f

        fun compute(
            contentHeightDp: Float,
            paddingDp: Float = DEFAULT_PADDING_DP,
        ): ConcentricPillMetrics {
            val safePadding = paddingDp.coerceAtLeast(0f)
            val safeHeight = maxOf(
                if (contentHeightDp.isFinite()) contentHeightDp else DEFAULT_HEIGHT_DP,
                2f * safePadding + MIN_AVATAR_DIAMETER_DP,
            )
            return ConcentricPillMetrics(
                heightDp = safeHeight,
                paddingDp = safePadding,
            )
        }
    }
}

/**
 * Canonical slot order for the concentric voice toolbar pill (`#610` / `#618` parity):
 * `[Deafen | Mute | Leave]` (`Leave` shown only while actively connected to a voice channel).
 */
enum class ToolbarControlSlot {
    DEAFEN,
    MUTE,
    LEAVE,
}

fun resolveToolbarControlOrder(isInChannel: Boolean): List<ToolbarControlSlot> =
    if (isInChannel) {
        listOf(ToolbarControlSlot.DEAFEN, ToolbarControlSlot.MUTE, ToolbarControlSlot.LEAVE)
    } else {
        listOf(ToolbarControlSlot.DEAFEN, ToolbarControlSlot.MUTE)
    }

/**
 * Pull-to-reveal / pull-up-to-hide capsule search bar state machine aligned with
 * `docs/ui-reference/apple-native-parity/README.md` §1.3:
 * - Reveal threshold `>= 28.0dp`
 * - Dismiss threshold `>= 18.0dp` pull-up when `query.isBlank() && !isFocused`
 * - Transition cooldown `280ms` preventing open/close oscillation (when clock uptime is supplied).
 */
@Immutable
data class SidebarSearchState(
    val isRevealed: Boolean = false,
    val isFocused: Boolean = false,
    val query: String = "",
    val pullOffsetDp: Float = 0f,
    val pullDismissOffsetDp: Float = 0f,
    val lastTransitionUptimeMs: Long = 0L,
    val focusRequestToken: Long = 0L,
) {
    val shouldShowBar: Boolean
        get() = isRevealed || isFocused || query.isNotBlank()

    private fun canTransition(nowUptimeMs: Long): Boolean {
        if (nowUptimeMs < 0L || lastTransitionUptimeMs <= 0L) return true
        return (nowUptimeMs - lastTransitionUptimeMs) >= TRANSITION_COOLDOWN_MS
    }

    fun onPullAtTop(deltaDp: Float, nowUptimeMs: Long = -1L): SidebarSearchState {
        if (!deltaDp.isFinite() || deltaDp <= 0f) return this
        if (isRevealed) {
            return if (pullOffsetDp != 0f || pullDismissOffsetDp != 0f) {
                copy(pullOffsetDp = 0f, pullDismissOffsetDp = 0f)
            } else {
                this
            }
        }
        if (!canTransition(nowUptimeMs)) return this
        val next = (pullOffsetDp + deltaDp).coerceAtLeast(0f)
        return if (next >= REVEAL_THRESHOLD_DP) {
            copy(
                isRevealed = true,
                pullOffsetDp = 0f,
                pullDismissOffsetDp = 0f,
                lastTransitionUptimeMs = if (nowUptimeMs >= 0L) nowUptimeMs else lastTransitionUptimeMs,
            )
        } else {
            copy(pullOffsetDp = next, pullDismissOffsetDp = 0f)
        }
    }

    /**
     * Feeds a negative scroll delta (`available.y < 0f` converted to dp) to dismiss an empty,
     * unfocused search bar after passing [DISMISS_THRESHOLD_DP] and [TRANSITION_COOLDOWN_MS].
     */
    fun onPullUpToHide(deltaDp: Float, nowUptimeMs: Long = -1L): SidebarSearchState {
        if (!deltaDp.isFinite() || deltaDp >= 0f) return this
        if (!isRevealed || isFocused || query.isNotBlank()) {
            return if (pullDismissOffsetDp == 0f) this else copy(pullDismissOffsetDp = 0f)
        }
        if (!canTransition(nowUptimeMs)) return this
        val next = (pullDismissOffsetDp + (-deltaDp)).coerceAtLeast(0f)
        return if (next >= DISMISS_THRESHOLD_DP) {
            copy(
                isRevealed = false,
                pullOffsetDp = 0f,
                pullDismissOffsetDp = 0f,
                lastTransitionUptimeMs = if (nowUptimeMs >= 0L) nowUptimeMs else lastTransitionUptimeMs,
            )
        } else {
            copy(pullDismissOffsetDp = next, pullOffsetDp = 0f)
        }
    }

    fun onPullRelease(): SidebarSearchState =
        if (pullOffsetDp == 0f && pullDismissOffsetDp == 0f) {
            this
        } else {
            copy(pullOffsetDp = 0f, pullDismissOffsetDp = 0f)
        }

    fun onFocusShortcut(nowUptimeMs: Long = -1L): SidebarSearchState =
        copy(
            isRevealed = true,
            isFocused = true,
            pullOffsetDp = 0f,
            pullDismissOffsetDp = 0f,
            lastTransitionUptimeMs = if (nowUptimeMs >= 0L) nowUptimeMs else lastTransitionUptimeMs,
            focusRequestToken = focusRequestToken + 1L,
        )

    fun onFocusChanged(focused: Boolean, nowUptimeMs: Long = -1L): SidebarSearchState =
        if (focused) {
            copy(
                isFocused = true,
                isRevealed = true,
                pullDismissOffsetDp = 0f,
            )
        } else {
            val nextRevealed = query.isNotBlank()
            copy(
                isFocused = false,
                isRevealed = nextRevealed,
                pullDismissOffsetDp = 0f,
                lastTransitionUptimeMs = if (nowUptimeMs >= 0L && isRevealed && !nextRevealed) {
                    nowUptimeMs
                } else {
                    lastTransitionUptimeMs
                },
            )
        }

    fun onQueryChanged(nextQuery: String): SidebarSearchState =
        if (nextQuery.isNotBlank()) {
            copy(query = nextQuery, isRevealed = true, pullDismissOffsetDp = 0f)
        } else {
            copy(query = nextQuery, isRevealed = isRevealed && isFocused, pullDismissOffsetDp = 0f)
        }

    fun onClearAndUnfocus(nowUptimeMs: Long = -1L): SidebarSearchState =
        copy(
            query = "",
            isFocused = false,
            isRevealed = false,
            pullOffsetDp = 0f,
            pullDismissOffsetDp = 0f,
            lastTransitionUptimeMs = if (nowUptimeMs >= 0L) nowUptimeMs else lastTransitionUptimeMs,
        )

    fun onDismissIfEmpty(nowUptimeMs: Long = -1L): SidebarSearchState =
        if (query.isBlank() && !isFocused && canTransition(nowUptimeMs)) {
            copy(
                isRevealed = false,
                pullOffsetDp = 0f,
                pullDismissOffsetDp = 0f,
                lastTransitionUptimeMs = if (nowUptimeMs >= 0L && isRevealed) {
                    nowUptimeMs
                } else {
                    lastTransitionUptimeMs
                },
            )
        } else {
            this
        }

    companion object {
        const val REVEAL_THRESHOLD_DP: Float = 28f
        const val DISMISS_THRESHOLD_DP: Float = 18f
        const val TRANSITION_COOLDOWN_MS: Long = 280L
    }
}

/**
 * Normalizes an HTTP(S) server base URL for anonymous status probe deduplication and cache keys.
 * Lowercases scheme/host, strips default ports (`80`/`443`), trims trailing slashes, preserves
 * non-default ports and path prefixes, strips query/fragment, and rejects non-`http(s)` schemes,
 * missing hosts, whitespace/control chars, backslashes, invalid ports, and embedded userinfo.
 */
fun normalizeServerStatusUrl(rawUrl: String): String? {
    val trimmed = rawUrl.trim()
    if (trimmed.isEmpty() || trimmed.contains('\\')) return null
    if (trimmed.any { it.isWhitespace() || it.isISOControl() }) return null
    val schemeSep = trimmed.indexOf("://")
    if (schemeSep <= 0) return null
    val afterScheme = trimmed.substring(schemeSep + 3)
    val authorityEnd = afterScheme.indexOfFirst { it == '/' || it == '?' || it == '#' }
        .takeIf { it >= 0 } ?: afterScheme.length
    val authority = afterScheme.substring(0, authorityEnd)
    if (authority.isEmpty() || authority.contains('@')) return null
    val uri = try {
        URI(trimmed).parseServerAuthority()
    } catch (_: IllegalArgumentException) {
        return null
    } catch (_: URISyntaxException) {
        return null
    }
    if (uri.rawUserInfo != null) return null
    val scheme = uri.scheme?.lowercase(Locale.US) ?: return null
    if (scheme != "http" && scheme != "https") return null
    val host = uri.host?.lowercase(Locale.US)?.takeIf { it.isNotEmpty() } ?: return null
    val port = uri.port
    val portSuffix = when {
        port == -1 -> ""
        scheme == "http" && port == 80 -> ""
        scheme == "https" && port == 443 -> ""
        port in 1..65535 -> ":$port"
        else -> return null
    }
    val rawPath = uri.rawPath.orEmpty().trimEnd('/')
    return "$scheme://$host$portSuffix$rawPath"
}

/**
 * Pre-connect public server status snapshot produced by anonymous `GET /api/v1/status`
 * (with HTTP `404` fallback to `GET /healthz`), matching `docs/ui-reference/welcome-server-status/README.md`.
 */
@Immutable
data class ServerStatusProbeSnapshot(
    val rttMs: Long? = null,
    val activeUsers: Int? = null,
    val maxUsers: Int? = null,
    val isProbing: Boolean = false,
    val failed: Boolean = false,
) {
    /** True only when the server enforces a positive capacity and `activeUsers >= maxUsers`. */
    val isFull: Boolean
        get() = maxUsers != null && maxUsers > 0 && activeUsers != null && activeUsers >= maxUsers

    /**
     * Returns `null` when [activeUsers] is absent (pill hidden; never fabricate `"0"`),
     * `"0"` when `activeUsers == 0` (unlimited), `"N"` when `maxUsers <= 0`, and
     * `"N/Max"` when `maxUsers > 0`.
     */
    fun formatUserCountLabel(): String? {
        val users = activeUsers ?: return null
        val safe = users.coerceAtLeast(0)
        val cap = maxUsers
        return if (cap != null && cap > 0) "$safe/$cap" else safe.toString()
    }

    /** Accessibility label matching Apple's `"%lld online"` / `"%lld of %lld online"`. */
    fun formatUserCountAccessibilityLabel(): String? {
        val users = activeUsers ?: return null
        val safe = users.coerceAtLeast(0)
        val cap = maxUsers
        return if (cap != null && cap > 0) "$safe of $cap online" else "$safe online"
    }
}

@Immutable
data class ChannelSessionUiState(
    val bookmarks: List<ServerBookmark> = listOf(ServerBookmark.LOCAL_DEV_DEFAULT),
    // In-memory recent connections and pre-connect server status snapshots (never persisted/authenticated).
    val recentBookmarks: List<ServerBookmark> = emptyList(),
    val serverStatusByUrl: Map<String, ServerStatusProbeSnapshot> = emptyMap(),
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
    // Live ADR-0009 server-mixed downlink audio status & E2EE lock state.
    val downlinkAudioStatus: DownlinkAudioStatus = DownlinkAudioStatus.DEFAULT_DIRECT,
    val isActiveChannelE2EE: Boolean = false,
    val chatMessagesByChannel: Map<String, List<ChannelChatMessage>> = emptyMap(),
    val pendingAttachments: List<PendingAttachment> = emptyList(),
    val attachmentMetadataById: Map<String, AttachmentResponse> = emptyMap(),
    val activeTab: ChannelTab = ChannelTab.CHANNELS,
    val transmitMode: TransmitMode = TransmitMode.VAD,
    val isPttPressed: Boolean = false,
    val isLoading: Boolean = false,
    val isRefreshingChannels: Boolean = false,
    // Frozen legacy compatibility field; live switch progress flows exclusively through
    // `ChannelSessionViewModel.channelSwitchState` so progress ticks never recompose `_uiState`.
    val switchStatus: ChannelSwitchStatus = ChannelSwitchStatus(),
    val feedback: FeedbackMessage? = null,
    // LiveStage & WHIP state (on-demand default: autoWatchLive = false).
    val liveStreamsByChannel: Map<String, List<LiveStream>> = emptyMap(),
    val liveConfigByChannel: Map<String, ChannelLiveConfig> = emptyMap(),
    val watchedStreamId: String? = null,
    val subscribedStreamIds: Set<String> = emptySet(),
    val autoWatchLive: Boolean = false,
    val streamAudioOverrides: Map<String, StreamAudioOverride> = emptyMap(),
    val screenSharePreset: ScreenSharePreset = ScreenSharePreset.P1080_60,
    val showGoLiveSheet: Boolean = false,
    val goLiveTab: GoLiveTab = GoLiveTab.SCREEN_SHARE,
    val isCreatingWhip: Boolean = false,
    val isStoppingWhip: Boolean = false,
    val goLiveError: String? = null,
    val ephemeralWhipSession: EphemeralWhipSession? = null,
    val liveVideoTracks: List<LiveVideoTrackInfo> = emptyList(),
    val videoQoSByTrackSid: Map<String, VideoQoSSnapshot> = emptyMap(),
    // Distributed Media Nodes & split Live-Stream room state (#775).
    val activeVoiceNodeId: String? = null,
    val activeVoiceNodeRegion: String? = null,
    val activeStreamNodeId: String? = null,
    val activeStreamNodeRegion: String? = null,
    val activeLiveRoomName: String? = null,
    val isStreamRoomSplit: Boolean = false,
    val splitStreamState: SplitStreamRoomState = SplitStreamRoomState.DISCONNECTED,
    val splitStreamError: String? = null,
    val mediaNodes: List<MediaNodeSummary> = emptyList(),
    val isLoadingMediaNodes: Boolean = false,
    // Read receipts & unread counts (#523). DM cursors strictly isolated and wiped on disconnect.
    val unreadCountsByChannel: Map<String, Int> = emptyMap(),
    val channelReadCursorsByChannel: Map<String, List<ReadCursorDto>> = emptyMap(),
    val directUnreadCountsByPeer: Map<String, Int> = emptyMap(),
    val directSelfCursorsByPeer: Map<String, DirectReadCursor> = emptyMap(),
    val directPeerReceiptsByPeer: Map<String, PeerReadReceipt> = emptyMap(),
    // Ephemeral typing indicators (channel + 1:1 DM). Wiped on disconnect/server switch.
    val typingByChannel: Map<String, List<TypingIndicatorEntry>> = emptyMap(),
    val typingByDirectPeer: Map<String, List<TypingIndicatorEntry>> = emptyMap(),
    // Mentions (#570) & dedicated 1:1 Direct Messaging (#572).
    // Strictly in-memory; DM inbox/threads/cursors wiped on disconnect/leave/join.
    val directConversations: List<DirectConversation> = emptyList(),
    val directMessagesByPeer: Map<String, List<ChannelChatMessage>> = emptyMap(),
    val activeDirectPeer: String? = null,
    val activeDirectPeerDisplayName: String? = null,
    val mentionUnreadCountsByChannel: Map<String, Int> = emptyMap(),
    val ignoredIdentities: Set<String> = emptySet(),
    val notifyChatMention: Boolean = true,
    val isDmSectionExpanded: Boolean = true,
    // Frozen legacy compatibility fields; live mic telemetry flows exclusively through
    // `ChannelSessionViewModel.localInputMonitor` so PCM ticks never recompose `_uiState`.
    val localInputMonitorLevel: Float = 0f,
    val localInputMonitorDbfs: Float = -60f,
    // NeoMumble v3 participant move & moderator fallback state (never stores plaintext passwords/tokens).
    val canModerateParticipants: Boolean = false,
    val isMovingParticipant: Boolean = false,
    val pendingMovePasswordPrompt: MovePasswordPromptState? = null,
    // In-app APK updater state (`ADR 0007`, `docs/ui-reference/in-app-updates/README.md`).
    val updateState: UpdateUiState = UpdateUiState(),
    // Account Auth & Guest DM access state (zero raw tokens ever stored in UI state).
    val activeAuthAccount: ResolvedAccountSummary? = null,
    val activeJoinTokenIdentity: String? = null,
    val isAuthSessionLocked: Boolean = false,
    val isAccountAuthSheetVisible: Boolean = false,
    val isAuthenticatingAccount: Boolean = false,
    val accountAuthError: String? = null,
    val directMessageRequiresAccount: Boolean = false,
    // Secret-free saved identity badges hydrated on cold start (keyed by canonical server URL).
    val savedIdentitiesByUrl: Map<String, SavedIdentitySummary> = emptyMap(),
    val pendingAccountPasswordPrompt: ServerBookmark? = null,
    val accountPasswordPromptError: String? = null,
) {
    /** True when the user has an authenticated non-guest account on the active server. */
    val isSignedInAccount: Boolean
        get() = activeAuthAccount?.isSignedInAccount == true

    /** Looks up a secret-free hydrated identity badge for [rawUrl]. */
    fun savedIdentityForUrl(rawUrl: String): SavedIdentitySummary? =
        canonicalAuthServerUrl(rawUrl)?.let { savedIdentitiesByUrl[it] }

    /** Primary secret-free saved identity summary shown in the Welcome Hub sidebar footer. */
    val primarySavedIdentity: SavedIdentitySummary?
        get() = savedIdentitiesByUrl.values.firstOrNull { it.isSignedInAccount }
            ?: savedIdentitiesByUrl.values.firstOrNull { it.isCredentialStoreLocked }
            ?: savedIdentitiesByUrl.values.firstOrNull { it.hasRememberedPassword }

    /**
     * True only when the active server has a remembered password bound strictly to the
     * active signed-in account's normalized username (never leaks across accounts).
     */
    val hasMatchingRememberedPassword: Boolean
        get() {
            val key = activeBookmark?.baseUrl?.let(::canonicalAuthServerUrl) ?: return false
            val summary = savedIdentitiesByUrl[key] ?: return false
            val signedIn = activeAuthAccount?.takeIf { it.isSignedInAccount } ?: return false
            return summary.hasRememberedPasswordFor(signedIn.username)
        }

    /** True only when the server explicitly advertises `guest_direct_messages: false`. */
    val isGuestDirectMessagesExplicitlyDisabled: Boolean
        get() = serverInfo?.areGuestDirectMessagesExplicitlyDisabled == true

    /**
     * Shows the static inline banner above the DM composer when viewing a DM thread as a Guest
     * and the server either disables guest DMs or returned `403 account_required`.
     */
    val shouldShowGuestDirectMessageBanner: Boolean
        get() = isViewingDirectMessage &&
            !isSignedInAccount &&
            (isGuestDirectMessagesExplicitlyDisabled || directMessageRequiresAccount)

    /**
     * Authoritative local sender/self identity matching Apple `MumboSessionStore.effectiveLocalIdentity`:
     * 1. Server-confirmed `activeJoinTokenIdentity` (bound strictly to the live join token);
     * 2. Signed-in non-guest account `user.userId` (`usr_...`);
     * 3. Fallback `activeBookmark?.identity` strictly for Guests.
     */
    val effectiveLocalIdentity: String?
        get() = activeJoinTokenIdentity?.trim()?.takeIf { it.isNotEmpty() }
            ?: activeAuthAccount?.takeIf { it.isSignedInAccount }?.userId?.trim()?.takeIf { it.isNotEmpty() }
            ?: activeBookmark?.identity?.trim()?.takeIf { it.isNotEmpty() }

    /** Human-readable display name paired with [effectiveLocalIdentity]; never leaks raw `usr_...`. */
    val effectiveLocalDisplayName: String
        get() {
            val signedIn = activeAuthAccount?.takeIf { it.isSignedInAccount }
            if (signedIn != null) {
                return signedIn.preferredDisplayLabel
            }
            val bookmark = activeBookmark ?: return "You"
            return preferredDisplayLabel(
                displayName = bookmark.displayName,
                username = bookmark.savedUsername,
                userId = bookmark.identity,
                isGuest = bookmark.authMode != BookmarkAuthMode.ACCOUNT,
            )
        }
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

    val canManageCurrentChannelMessages: Boolean
        get() = currentChatChannelId?.let { id ->
            channels.firstOrNull { it.id == id }?.myPermissions?.manageMessages == true
        } == true

    val currentChatMessages: List<ChannelChatMessage>
        get() = currentChatChannelId?.let { chatMessagesByChannel[it] }.orEmpty()

    val currentChannelLiveStreams: List<LiveStream>
        get() = (activeChannelId ?: selectedChannelId)
            ?.let { liveStreamsByChannel[it] }
            .orEmpty()
            .filter { it.isActive }

    val currentChannelLiveConfig: ChannelLiveConfig?
        get() = (activeChannelId ?: selectedChannelId)?.let { liveConfigByChannel[it] }

    val maxConcurrentLiveStreams: Int
        get() = currentChannelLiveConfig?.safeMaxConcurrentStreams
            ?: ChannelLiveResponse.DEFAULT_MAX_CONCURRENT_STREAMS

    val isCurrentChannelE2EE: Boolean
        get() = e2eeEnabled || (currentChannelLiveConfig?.e2eeEnabled == true)

    val activeVoiceNodeBadgeLabel: String?
        get() {
            if (activeChannelId == null) return null
            val region = activeVoiceNodeRegion?.trim()?.takeIf { it.isNotEmpty() }
            if (region != null) return "Voice · $region"
            val id = activeVoiceNodeId?.trim()?.takeIf { it.isNotEmpty() }
            return id?.let { "Voice · $it" }
        }

    val activeSplitNodeBadgeLabel: String?
        get() {
            if (isStreamRoomSplit) {
                return formatSplitNodeBadgeLabel(
                    streamSplit = true,
                    streamNodeRegion = activeStreamNodeRegion ?: currentChannelLiveConfig?.streamNodeRegion,
                    streamNodeId = activeStreamNodeId ?: currentChannelLiveConfig?.streamNodeId,
                )
            }
            return currentChannelLiveConfig?.splitBadgeLabel
        }

    val watchedStream: LiveStream?
        get() = watchedStreamId?.let { id ->
            currentChannelLiveStreams.firstOrNull { it.streamId == id }
        }

    fun activeLiveCountForChannel(channelId: String): Int =
        liveStreamsByChannel[channelId]?.count { it.isActive } ?: 0

    fun streamAudioOverride(streamId: String): StreamAudioOverride =
        streamAudioOverrides[streamId] ?: StreamAudioOverride()

    fun userAudioOverride(userId: String): UserAudioOverride =
        userAudioOverrides[userId] ?: UserAudioOverride()

    val serverSupportsAudioMix: Boolean
        get() = serverInfo?.supportsServerAudioMix == true || downlinkAudioStatus.serverSupportsAudioMix

    val isInVoiceChannel: Boolean
        get() = activeChannelId != null && connectionState is VoiceConnectionState.Connected

    val effectiveActiveChannelE2EE: Boolean
        get() = isActiveChannelE2EE ||
            e2eeEnabled ||
            downlinkAudioStatus.isE2EEChannel ||
            activeChannel?.isE2EEChannel == true

    fun serverStatusForUrl(rawUrl: String): ServerStatusProbeSnapshot? {
        val normalized = normalizeServerStatusUrl(rawUrl) ?: return null
        return serverStatusByUrl[normalized]
    }

    fun unreadCountForChannel(channelId: String): Int =
        unreadCountsByChannel[channelId] ?: 0

    fun unreadCountForDirectPeer(peerIdentity: String): Int =
        directUnreadCountsByPeer[peerIdentity]
            ?: directConversations.firstOrNull { it.peerIdentity == peerIdentity }?.unreadCount
            ?: 0

    fun mentionUnreadCountForChannel(channelId: String): Int =
        mentionUnreadCountsByChannel[channelId] ?: 0

    /**
     * Returns active typing indicator entries for the given channel or 1:1 DM peer,
     * filtering out [ignoredIdentities].
     */
    fun activeTypingEntries(
        channelId: String? = null,
        directPeerIdentity: String? = null,
    ): List<TypingIndicatorEntry> {
        val peer = directPeerIdentity?.trim()?.takeIf { it.isNotEmpty() }
        if (peer != null) {
            return typingByDirectPeer[peer].orEmpty().filter { it.identity !in ignoredIdentities }
        }
        val chId = channelId?.trim()?.takeIf { it.isNotEmpty() } ?: return emptyList()
        return typingByChannel[chId].orEmpty().filter { it.identity !in ignoredIdentities }
    }

    val totalDirectUnreadCount: Int
        get() = directConversations.sumOf { conv ->
            val tracked = directUnreadCountsByPeer[conv.peerIdentity]
            (tracked ?: conv.unreadCount).coerceAtLeast(0)
        }

    /**
     * Combined non-negative unread count across all channels and direct messages, matching Apple
     * `MumboSessionStore.totalUnreadCount` (`docs/ui-reference/mobile-compact-navigation/README.md` §5).
     */
    val totalUnreadCount: Int
        get() = unreadCountsByChannel.values.sumOf { it.coerceAtLeast(0) } +
            directUnreadCountsByPeer.values.sumOf { it.coerceAtLeast(0) }

    val isViewingDirectMessage: Boolean
        get() = !activeDirectPeer.isNullOrBlank()

    /** Messages in the active 1:1 DM thread, filtering out ignored senders. */
    val activeDirectMessages: List<ChannelChatMessage>
        get() {
            val peer = activeDirectPeer?.trim()?.takeIf { it.isNotEmpty() } ?: return emptyList()
            return directMessagesByPeer[peer].orEmpty().filter { msg ->
                msg.isLocal || msg.isSystem || msg.senderId.trim() !in ignoredIdentities
            }
        }

    /** Display name for the currently active DM peer; never leaks raw `usr_...`. */
    fun resolvedDirectPeerDisplayName(peerIdentity: String): String {
        val clean = peerIdentity.trim()
        if (clean.isEmpty()) return ""
        val candidateDisplay = activeDirectPeerDisplayName?.trim()
            ?.takeIf { it.isNotEmpty() && activeDirectPeer == clean && !it.startsWith("usr_") }
            ?: directConversations.firstOrNull { it.peerIdentity == clean }
                ?.peerDisplayName?.trim()?.takeIf { it.isNotEmpty() && !it.startsWith("usr_") }
            ?: presenceParticipants.firstOrNull { it.identity == clean }
                ?.displayName?.trim()?.takeIf { it.isNotEmpty() && !it.startsWith("usr_") }
        return preferredDisplayLabel(
            displayName = candidateDisplay,
            username = null,
            userId = clean,
            isGuest = !clean.startsWith("usr_"),
        )
    }

    /** Whether [peerIdentity] currently appears in live server presence. */
    fun isPeerOnline(peerIdentity: String): Boolean {
        val clean = peerIdentity.trim()
        return clean.isNotEmpty() && (
            presenceParticipants.any { it.identity == clean } ||
                voiceParticipants.any { it.id == clean }
            )
    }

    /** Builds ranked `@` mention candidates for either channel or DM composer. */
    fun buildMentionCandidates(
        isDirectMessage: Boolean,
        channelId: String? = currentChatChannelId,
    ): List<MentionCandidate> {
        val self = effectiveLocalIdentity.orEmpty()
        val byIdentity = LinkedHashMap<String, MentionCandidate>()

        // 1. Active channel participants first.
        if (!isDirectMessage && !channelId.isNullOrBlank()) {
            for (p in participantsByChannel[channelId].orEmpty()) {
                val id = p.id.trim()
                if (id.isEmpty() || (self.isNotEmpty() && id == self)) continue
                byIdentity[id] = MentionCandidate(
                    identity = id,
                    displayName = p.displayName.trim().ifEmpty { id },
                    isInActiveChannel = true,
                    isOnline = true,
                    isIgnored = id in ignoredIdentities,
                )
            }
        }

        // 2. Online server users.
        for (p in presenceParticipants) {
            val id = p.identity.trim()
            if (id.isEmpty() || (self.isNotEmpty() && id == self)) continue
            val existing = byIdentity[id]
            if (existing == null) {
                byIdentity[id] = MentionCandidate(
                    identity = id,
                    displayName = p.displayName.trim().ifEmpty { id },
                    isInActiveChannel = false,
                    isOnline = true,
                    isIgnored = id in ignoredIdentities,
                )
            } else {
                byIdentity[id] = existing.copy(
                    isOnline = true,
                    displayName = existing.displayName.ifBlank { p.displayName.trim().ifEmpty { id } },
                )
            }
        }

        // 3. Recent channel history senders.
        val historyMessages = if (isDirectMessage) {
            activeDirectPeer?.let { directMessagesByPeer[it] }.orEmpty()
        } else {
            channelId?.let { chatMessagesByChannel[it] }.orEmpty()
        }
        for (msg in historyMessages) {
            if (msg.isSystem || msg.isLocal) continue
            val id = msg.senderId.trim()
            if (id.isEmpty() || (self.isNotEmpty() && id == self)) continue
            if (id !in byIdentity) {
                byIdentity[id] = MentionCandidate(
                    identity = id,
                    displayName = msg.senderName.trim().ifEmpty { id },
                    isRecentSender = true,
                    isIgnored = id in ignoredIdentities,
                )
            }
        }

        // Ensure DM peer is always mentionable inside their 1:1 thread.
        if (isDirectMessage) {
            val peer = activeDirectPeer?.trim().orEmpty()
            if (peer.isNotEmpty() && peer != self && peer !in byIdentity) {
                byIdentity[peer] = MentionCandidate(
                    identity = peer,
                    displayName = resolvedDirectPeerDisplayName(peer),
                    isOnline = isPeerOnline(peer),
                    isIgnored = peer in ignoredIdentities,
                )
            }
        }

        return byIdentity.values.toList()
    }

    /** Builds searchable people list for the `+ New Direct Message` picker (self excluded). */
    fun directPickerPeople(query: String): List<DirectPickerPerson> =
        MentionsAndDmPolicy.filterDirectPickerPeople(
            participants = presenceParticipants,
            existingConversations = directConversations,
            query = query,
            selfIdentity = effectiveLocalIdentity,
            ignoredIdentities = ignoredIdentities,
        )

    fun readCountForChannelMessage(channelId: String, message: ChannelChatMessage): Int {
        if (!message.isLocal || message.isSystem) return 0
        val cursors = channelReadCursorsByChannel[channelId].orEmpty()
        return ReadReceiptPolicy.countOtherChannelReaders(
            cursors = cursors,
            localIdentity = effectiveLocalIdentity,
            targetMessageId = message.id,
            targetSeq = message.seq,
        )
    }

    /** Deduplicated present participants in [channelId] (live presence merged with voice state). */
    fun channelParticipantsForReadReceipts(channelId: String): List<VoiceParticipant> =
        participantsByChannel[channelId].orEmpty()

    /** Latest non-system sender display names observed in [channelId] chat history. */
    fun historySenderNamesForChannel(channelId: String): Map<String, String> =
        ReadReceiptPolicy.historySenderNames(chatMessagesByChannel[channelId].orEmpty())

    /**
     * Per-message watermark mini-avatar stacks for [channelId], keyed by message ID.
     * Excludes the local user and each message's own sender.
     */
    fun watermarkReadersByMessage(channelId: String): Map<String, List<MessageReader>> {
        val messages = chatMessagesByChannel[channelId].orEmpty()
        val cursors = channelReadCursorsByChannel[channelId].orEmpty()
        val channelMembers = channelParticipantsForReadReceipts(channelId)
        return ReadReceiptPolicy.watermarkReadersByMessage(
            messages = messages,
            cursors = cursors,
            excludingIdentity = effectiveLocalIdentity,
            presenceParticipants = presenceParticipants,
            channelParticipants = channelMembers,
            historySenderNames = ReadReceiptPolicy.historySenderNames(messages),
        )
    }

    /**
     * Cumulative distinct readers (excluding local user) whose channel read cursor covers [message].
     */
    fun readersForChannelMessage(
        channelId: String,
        message: ChannelChatMessage,
    ): List<MessageReader> {
        if (!message.isLocal || message.isSystem) return emptyList()
        val cursors = channelReadCursorsByChannel[channelId].orEmpty()
        val channelMembers = channelParticipantsForReadReceipts(channelId)
        return ReadReceiptPolicy.readersForMessage(
            cursors = cursors,
            messageId = message.id,
            messageSeq = message.seq,
            excludingIdentity = effectiveLocalIdentity,
            presenceParticipants = presenceParticipants,
            channelParticipants = channelMembers,
            historySenderNames = historySenderNamesForChannel(channelId),
        )
    }

    /**
     * Builds the reactive [ReaderInspectorModel] for [message] from live UI state.
     * Strictly omits `unreadParticipants` for direct messages.
     */
    fun readerInspectorModel(
        channelId: String,
        message: ChannelChatMessage,
        isDirectMessage: Boolean = false,
        directPeerIdentity: String? = null,
        directPeerDisplayName: String? = null,
    ): ReaderInspectorModel {
        val channelMembers = channelParticipantsForReadReceipts(channelId)
        val peerReceipt = if (isDirectMessage) {
            directPeerIdentity?.trim()?.takeIf { it.isNotEmpty() }?.let { directPeerReceiptsByPeer[it] }
        } else {
            null
        }
        return ReadReceiptPolicy.buildReaderInspectorModel(
            message = message,
            channelReadCursors = channelReadCursorsByChannel[channelId].orEmpty(),
            directPeerReceipt = peerReceipt,
            directPeerDisplayName = directPeerDisplayName,
            channelParticipants = channelMembers,
            presenceParticipants = presenceParticipants,
            localIdentity = effectiveLocalIdentity,
            historySenderNames = historySenderNamesForChannel(channelId),
            isDirectMessage = isDirectMessage,
        )
    }

    /**
     * Returns whether the local user can move [participant] from [sourceChannelId]
     * (optionally to a specific [targetChannelId]).
     * - Self moves are always allowed to any other channel via `joinChannel`.
     * - Peer moves require `canModerateParticipants` or `myPermissions.move == true` on
     *   both the source and target channels.
     */
    fun canMoveParticipant(
        participant: VoiceParticipant,
        sourceChannelId: String = participant.channelId,
        targetChannelId: String? = null,
    ): Boolean {
        if (targetChannelId != null && targetChannelId == sourceChannelId) return false
        val localIdentity = effectiveLocalIdentity
        val isSelf = !localIdentity.isNullOrEmpty() && participant.id == localIdentity
        if (isSelf || canModerateParticipants) {
            return if (targetChannelId != null) {
                channels.any { it.id == targetChannelId }
            } else {
                channels.any { it.id != sourceChannelId }
            }
        }
        val sourcePerms = channels.firstOrNull { it.id == sourceChannelId }?.myPermissions
        if (sourcePerms?.move != true) return false
        return if (targetChannelId != null) {
            val targetPerms = channels.firstOrNull { it.id == targetChannelId }?.myPermissions
            targetPerms?.move == true
        } else {
            channels.any { candidate ->
                val perms = candidate.myPermissions
                candidate.id != sourceChannelId && perms?.move == true
            }
        }
    }
}
