package com.mumbo.core.voice

import com.mumbo.core.network.JoinTokenResponse
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.flow.update

/**
 * Abstraction boundary between Mumbo's UI/ViewModel layer and the voice media transport.
 * [LiveKitVoiceTransport] implements this contract with the LiveKit Android SDK, while
 * JVM unit tests and Compose previews use [FakeVoiceTransport] offline.
 */
interface VoiceTransport {
    val state: StateFlow<VoiceSessionSnapshot>

    suspend fun connect(joinToken: JoinTokenResponse)
    suspend fun disconnect()
    suspend fun setMuted(muted: Boolean)
    suspend fun setDeafened(deafened: Boolean)
    fun release() {}
}

/**
 * In-memory [VoiceTransport] implementation for offline tests and Compose previews.
 */
class FakeVoiceTransport(
    initialParticipants: List<VoiceParticipant> = emptyList(),
) : VoiceTransport {

    private val _state = MutableStateFlow(
        VoiceSessionSnapshot(participants = initialParticipants),
    )
    override val state: StateFlow<VoiceSessionSnapshot> = _state.asStateFlow()

    var lastJoinToken: JoinTokenResponse? = null
        private set
    var connectCallCount: Int = 0
        private set
    var disconnectCallCount: Int = 0
        private set
    var failNextConnectWith: Throwable? = null

    override suspend fun connect(joinToken: JoinTokenResponse) {
        connectCallCount += 1
        _state.update { it.copy(connectionState = VoiceConnectionState.Connecting(joinToken.roomName)) }

        failNextConnectWith?.let { error ->
            failNextConnectWith = null
            _state.update {
                it.copy(connectionState = VoiceConnectionState.Failed(error.message ?: "Connect failed"))
            }
            throw error
        }

        lastJoinToken = joinToken
        _state.update { current ->
            val localParticipant = VoiceParticipant(
                id = joinToken.identity,
                displayName = joinToken.displayName.ifBlank { joinToken.identity },
                channelId = joinToken.channelId,
                isMuted = current.isMuted,
                isDeafened = current.isDeafened,
            )
            val others = current.participants.filterNot { it.id == localParticipant.id }
            current.copy(
                connectionState = VoiceConnectionState.Connected(joinToken.roomName),
                participants = (listOf(localParticipant) + others).sortedBy { it.displayName.lowercase() },
            )
        }
    }

    override suspend fun disconnect() {
        disconnectCallCount += 1
        lastJoinToken = null
        _state.update {
            it.copy(
                connectionState = VoiceConnectionState.Disconnected,
                participants = emptyList(),
            )
        }
    }

    override suspend fun setMuted(muted: Boolean) {
        _state.update { current ->
            val localId = lastJoinToken?.identity
            current.copy(
                isMuted = muted,
                participants = current.participants.map { p ->
                    if (localId != null && p.id == localId) p.copy(isMuted = muted) else p
                },
            )
        }
    }

    override suspend fun setDeafened(deafened: Boolean) {
        _state.update { current ->
            val effectiveMuted = if (deafened) true else current.isMuted
            val localId = lastJoinToken?.identity
            current.copy(
                isDeafened = deafened,
                isMuted = effectiveMuted,
                participants = current.participants.map { p ->
                    if (localId != null && p.id == localId) {
                        p.copy(isDeafened = deafened, isMuted = effectiveMuted)
                    } else {
                        p
                    }
                },
            )
        }
    }

    fun setParticipants(participants: List<VoiceParticipant>) {
        _state.update { it.copy(participants = participants) }
    }
}
