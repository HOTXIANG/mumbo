package com.mumbo.core.voice

import android.content.Context
import com.mumbo.core.network.JoinTokenResponse
import io.livekit.android.LiveKit
import io.livekit.android.events.RoomEvent
import io.livekit.android.events.collect
import io.livekit.android.room.Room
import io.livekit.android.room.track.RemoteAudioTrack
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.Job
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.cancel
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.flow.update
import kotlinx.coroutines.isActive
import kotlinx.coroutines.launch

/**
 * [VoiceTransport] implementation backed by the LiveKit Android SDK (`io.livekit:livekit-android`).
 *
 * Audio lifecycle rule: the LiveKit [Room] and microphone capture are created only when
 * [connect] is called — never during application startup.
 */
class LiveKitVoiceTransport(
    context: Context,
) : VoiceTransport {

    private val appContext: Context = context.applicationContext
    private var scope: CoroutineScope = newScope()

    private val _state = MutableStateFlow(VoiceSessionSnapshot())
    override val state: StateFlow<VoiceSessionSnapshot> = _state.asStateFlow()

    private var room: Room? = null
    private var eventJob: Job? = null
    private var activeChannelId: String = ""
    private var activeRoomName: String = ""

    override suspend fun connect(joinToken: JoinTokenResponse) {
        if (room != null) {
            disconnect()
        }

        activeChannelId = joinToken.channelId
        activeRoomName = joinToken.roomName
        _state.update { it.copy(connectionState = VoiceConnectionState.Connecting(joinToken.roomName)) }

        val newRoom = LiveKit.create(appContext)
        room = newRoom
        eventJob = ensureScope().launch {
            newRoom.events.collect { event ->
                handleRoomEvent(event, newRoom)
            }
        }

        try {
            newRoom.connect(url = joinToken.url, token = joinToken.token)
            val shouldEnableMic = !_state.value.isMuted && !_state.value.isDeafened
            newRoom.localParticipant.setMicrophoneEnabled(shouldEnableMic)
            applyRemoteAudioVolume(newRoom, deafened = _state.value.isDeafened)
            _state.update { it.copy(connectionState = VoiceConnectionState.Connected(joinToken.roomName)) }
            rebuildParticipants(newRoom)
        } catch (err: Throwable) {
            teardownRoom()
            _state.update {
                it.copy(
                    connectionState = VoiceConnectionState.Failed(
                        err.message ?: "Failed to connect to voice room",
                    ),
                    participants = emptyList(),
                )
            }
            throw err
        }
    }

    override suspend fun disconnect() {
        teardownRoom()
        activeChannelId = ""
        activeRoomName = ""
        _state.update {
            it.copy(
                connectionState = VoiceConnectionState.Disconnected,
                participants = emptyList(),
            )
        }
    }

    override suspend fun setMuted(muted: Boolean) {
        val effectiveMuted = if (_state.value.isDeafened) true else muted
        _state.update { it.copy(isMuted = effectiveMuted) }
        val activeRoom = room
        if (activeRoom != null) {
            activeRoom.localParticipant.setMicrophoneEnabled(!effectiveMuted)
            rebuildParticipants(activeRoom)
        }
    }

    override suspend fun setDeafened(deafened: Boolean) {
        val nextMuted = if (deafened) true else _state.value.isMuted
        _state.update { it.copy(isDeafened = deafened, isMuted = nextMuted) }
        val activeRoom = room
        if (activeRoom != null) {
            if (deafened) {
                activeRoom.localParticipant.setMicrophoneEnabled(false)
            }
            applyRemoteAudioVolume(activeRoom, deafened = deafened)
            rebuildParticipants(activeRoom)
        }
    }

    override fun release() {
        teardownRoom()
        scope.cancel()
    }

    private fun ensureScope(): CoroutineScope {
        if (!scope.isActive) {
            scope = newScope()
        }
        return scope
    }

    private fun newScope(): CoroutineScope =
        CoroutineScope(SupervisorJob() + Dispatchers.Main.immediate)

    private fun teardownRoom() {
        eventJob?.cancel()
        eventJob = null
        room?.let { existing ->
            runCatching { existing.disconnect() }
            runCatching { existing.release() }
        }
        room = null
    }

    private fun handleRoomEvent(event: RoomEvent, sourceRoom: Room) {
        if (room !== sourceRoom) return
        when (event) {
            is RoomEvent.Connected -> {
                _state.update {
                    it.copy(connectionState = VoiceConnectionState.Connected(activeRoomName))
                }
                rebuildParticipants(sourceRoom)
            }

            is RoomEvent.Reconnecting -> {
                _state.update {
                    it.copy(connectionState = VoiceConnectionState.Connecting(activeRoomName))
                }
            }

            is RoomEvent.Reconnected -> {
                _state.update {
                    it.copy(connectionState = VoiceConnectionState.Connected(activeRoomName))
                }
                applyRemoteAudioVolume(sourceRoom, deafened = _state.value.isDeafened)
                rebuildParticipants(sourceRoom)
            }

            is RoomEvent.FailedToConnect -> {
                _state.update {
                    it.copy(
                        connectionState = VoiceConnectionState.Failed(
                            event.error.message ?: "Failed to connect",
                        ),
                        participants = emptyList(),
                    )
                }
            }

            is RoomEvent.Disconnected -> {
                val message = event.error?.message
                val nextState = if (!message.isNullOrBlank()) {
                    VoiceConnectionState.Failed(message)
                } else {
                    VoiceConnectionState.Disconnected
                }
                activeChannelId = ""
                activeRoomName = ""
                _state.update {
                    it.copy(connectionState = nextState, participants = emptyList())
                }
            }

            is RoomEvent.TrackSubscribed -> {
                val track = event.track
                if (track is RemoteAudioTrack) {
                    track.setVolume(if (_state.value.isDeafened) 0.0 else 1.0)
                }
                rebuildParticipants(sourceRoom)
            }

            is RoomEvent.ParticipantConnected,
            is RoomEvent.ParticipantDisconnected,
            is RoomEvent.ActiveSpeakersChanged,
            is RoomEvent.ParticipantNameChanged,
            is RoomEvent.TrackMuted,
            is RoomEvent.TrackUnmuted,
            is RoomEvent.TrackPublished,
            is RoomEvent.TrackUnpublished,
            is RoomEvent.TrackUnsubscribed,
            -> rebuildParticipants(sourceRoom)

            else -> Unit
        }
    }

    private fun applyRemoteAudioVolume(targetRoom: Room, deafened: Boolean) {
        val volume = if (deafened) 0.0 else 1.0
        targetRoom.remoteParticipants.values.forEach { participant ->
            participant.audioTrackPublications.forEach { (_, track) ->
                if (track is RemoteAudioTrack) {
                    track.setVolume(volume)
                }
            }
        }
    }

    private fun rebuildParticipants(targetRoom: Room) {
        val snapshot = _state.value
        val mapped = mutableListOf<VoiceParticipant>()

        val local = targetRoom.localParticipant
        val localId = local.identity?.value
        if (!localId.isNullOrBlank()) {
            mapped.add(
                VoiceParticipant(
                    id = localId,
                    displayName = local.name?.takeIf { it.isNotBlank() } ?: localId,
                    channelId = activeChannelId,
                    isMuted = snapshot.isMuted || !local.isMicrophoneEnabled,
                    isDeafened = snapshot.isDeafened,
                    talkingState = if (local.isSpeaking) TalkingState.Talking else TalkingState.Passive,
                ),
            )
        }

        targetRoom.remoteParticipants.values.forEach { remote ->
            val remoteId = remote.identity?.value ?: return@forEach
            if (remoteId.isBlank()) return@forEach
            mapped.add(
                VoiceParticipant(
                    id = remoteId,
                    displayName = remote.name?.takeIf { it.isNotBlank() } ?: remoteId,
                    channelId = activeChannelId,
                    isMuted = !remote.isMicrophoneEnabled,
                    isDeafened = false,
                    talkingState = if (remote.isSpeaking) TalkingState.Talking else TalkingState.Passive,
                ),
            )
        }

        mapped.sortWith(
            compareBy<VoiceParticipant> { it.displayName.lowercase() }
                .thenBy { it.id },
        )
        _state.update { it.copy(participants = mapped) }
    }
}
