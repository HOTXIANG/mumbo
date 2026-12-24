package com.mumbo.core.voice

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
    val participants: List<VoiceParticipant> = emptyList(),
)
