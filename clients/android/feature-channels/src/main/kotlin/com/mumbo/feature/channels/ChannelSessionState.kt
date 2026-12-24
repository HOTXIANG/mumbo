package com.mumbo.feature.channels

import com.mumbo.core.network.Channel
import com.mumbo.core.network.ChannelNode
import com.mumbo.core.network.FlatChannelRow
import com.mumbo.core.network.PresenceParticipant
import com.mumbo.core.network.ServerBookmark
import com.mumbo.core.network.ServerInfo
import com.mumbo.core.network.buildChannelTree
import com.mumbo.core.network.filterChannelTree
import com.mumbo.core.network.flattenChannelTree
import com.mumbo.core.voice.VoiceAudioDevice
import com.mumbo.core.voice.VoiceConnectionState
import com.mumbo.core.voice.VoiceParticipant

enum class TransmitMode {
    VAD,
    PTT,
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
    val isMuted: Boolean = false,
    val isDeafened: Boolean = false,
    val isScreenSharing: Boolean = false,
    val isRecording: Boolean = false,
    val e2eeEnabled: Boolean = false,
    val allowScreenShare: Boolean = true,
    val availableAudioDevices: List<VoiceAudioDevice> = emptyList(),
    val selectedAudioDeviceId: String? = null,
    val transmitMode: TransmitMode = TransmitMode.VAD,
    val isPttPressed: Boolean = false,
    val isLoading: Boolean = false,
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
}
