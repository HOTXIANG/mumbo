package com.mumbo.core.voice

import com.mumbo.core.mcp.MediaQoSSnapshot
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
    fun cancelChannelSwitch(generation: Long? = null) {}
    suspend fun setMuted(muted: Boolean)
    suspend fun setDeafened(deafened: Boolean)
    fun setForceHandleAudioRouting(enabled: Boolean) {}
    fun selectAudioDevice(deviceId: String) {}
    suspend fun stopScreenShare() {}
    fun configureE2EE(config: E2EEConfig?) {}
    fun rotateE2EEKey(): Int? = null
    fun setMediaQoSSink(sink: ((MediaQoSSnapshot?) -> Unit)?) {}
    fun setChannelSwitchHandler(handler: ((ChannelSwitchCommand) -> ChannelSwitchAck)?) {}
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
    var warmSwitchCallCount: Int = 0
        private set
    var disconnectCallCount: Int = 0
        private set
    var cancelChannelSwitchCallCount: Int = 0
        private set
    var lastCancelledGeneration: Long? = null
        private set
    var currentSwitchGeneration: Long = 0L
        private set
    var lastConnectedOrigin: String? = null
        private set
    var failNextConnectWith: Throwable? = null
    var forceHandleAudioRouting: Boolean = false
        private set
    var currentE2EEConfig: E2EEConfig? = null
        private set
    var currentE2EEKeyIndex: Int = 0
        private set
    private var mediaQoSSink: ((MediaQoSSnapshot?) -> Unit)? = null
    private var channelSwitchHandler: ((ChannelSwitchCommand) -> ChannelSwitchAck)? = null

    override suspend fun connect(joinToken: JoinTokenResponse) {
        connectCallCount += 1
        currentSwitchGeneration += 1L
        val gen = currentSwitchGeneration
        val nextOrigin = normalizedServerOriginKey(joinToken.url)
        val isWarmSwitch = lastJoinToken != null &&
            lastConnectedOrigin != null &&
            nextOrigin != null &&
            lastConnectedOrigin == nextOrigin

        if (isWarmSwitch) {
            warmSwitchCallCount += 1
            // Never share E2EE key material across rooms on a warm switch.
            currentE2EEConfig?.zeroize()
            currentE2EEConfig = null
            currentE2EEKeyIndex = 0
        }

        _state.update {
            it.copy(
                connectionState = VoiceConnectionState.Connecting(joinToken.roomName),
                switchStatus = ChannelSwitchStatus(
                    generation = gen,
                    targetChannelId = joinToken.channelId,
                    phase = ChannelSwitchPhase.CONNECTING_MEDIA,
                    progress = ChannelSwitchPhase.CONNECTING_MEDIA.defaultProgress,
                ),
            )
        }

        failNextConnectWith?.let { error ->
            failNextConnectWith = null
            val safeMsg = ChannelSwitchStatus.sanitizeErrorMessage(error.message, joinToken.token)
            _state.update {
                it.copy(
                    connectionState = VoiceConnectionState.Failed(safeMsg),
                    switchStatus = ChannelSwitchStatus(
                        generation = gen,
                        targetChannelId = joinToken.channelId,
                        phase = ChannelSwitchPhase.FAILED,
                        progress = ChannelSwitchPhase.CONNECTING_MEDIA.defaultProgress,
                        errorMessage = safeMsg,
                    ),
                )
            }
            throw error
        }

        if (gen != currentSwitchGeneration) {
            return
        }

        lastJoinToken = joinToken
        lastConnectedOrigin = nextOrigin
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
                e2eeEnabled = currentE2EEConfig != null,
                participants = (listOf(localParticipant) + others).sortedBy { it.displayName.lowercase() },
                switchStatus = ChannelSwitchStatus(
                    generation = gen,
                    targetChannelId = joinToken.channelId,
                    phase = ChannelSwitchPhase.READY,
                    progress = 1f,
                ),
            )
        }
    }

    override suspend fun disconnect() {
        disconnectCallCount += 1
        currentSwitchGeneration += 1L
        val nextGen = currentSwitchGeneration
        lastJoinToken = null
        lastConnectedOrigin = null
        currentE2EEConfig?.zeroize()
        currentE2EEConfig = null
        currentE2EEKeyIndex = 0
        mediaQoSSink?.invoke(null)
        _state.update {
            it.copy(
                connectionState = VoiceConnectionState.Disconnected,
                isScreenSharing = false,
                isRecording = false,
                e2eeEnabled = false,
                mediaQoS = null,
                participants = emptyList(),
                switchStatus = ChannelSwitchStatus(generation = nextGen),
            )
        }
    }

    override fun cancelChannelSwitch(generation: Long?) {
        cancelChannelSwitchCallCount += 1
        lastCancelledGeneration = generation
        if (generation != null && generation != currentSwitchGeneration) return
        currentSwitchGeneration += 1L
        val nextGen = currentSwitchGeneration
        _state.update { current ->
            if (current.switchStatus.isActive) {
                current.copy(switchStatus = ChannelSwitchStatus(generation = nextGen))
            } else {
                current
            }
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

    override fun setForceHandleAudioRouting(enabled: Boolean) {
        forceHandleAudioRouting = enabled
    }

    override fun selectAudioDevice(deviceId: String) {
        _state.update { current ->
            current.copy(
                selectedAudioDeviceId = deviceId,
                availableAudioDevices = current.availableAudioDevices.map { device ->
                    device.copy(isSelected = device.id == deviceId)
                },
            )
        }
    }

    override suspend fun stopScreenShare() {
        _state.update { it.copy(isScreenSharing = false) }
    }

    override fun configureE2EE(config: E2EEConfig?) {
        currentE2EEConfig?.zeroize()
        config?.validate()
        currentE2EEConfig = config
        currentE2EEKeyIndex = 0
        _state.update { it.copy(e2eeEnabled = config != null) }
    }

    override fun rotateE2EEKey(): Int? {
        val cfg = currentE2EEConfig ?: return null
        currentE2EEKeyIndex = AudioPcmGuard.nextKeyRingIndex(currentE2EEKeyIndex, cfg.keyRingSize)
        return currentE2EEKeyIndex
    }

    override fun setMediaQoSSink(sink: ((MediaQoSSnapshot?) -> Unit)?) {
        mediaQoSSink = sink
    }

    override fun setChannelSwitchHandler(handler: ((ChannelSwitchCommand) -> ChannelSwitchAck)?) {
        channelSwitchHandler = handler
    }

    fun setParticipants(participants: List<VoiceParticipant>) {
        _state.update { it.copy(participants = participants) }
    }

    fun setRecording(recording: Boolean) {
        _state.update { it.copy(isRecording = recording) }
    }

    fun setAudioDevices(devices: List<VoiceAudioDevice>, selectedId: String? = devices.firstOrNull { it.isSelected }?.id) {
        _state.update {
            it.copy(
                availableAudioDevices = devices,
                selectedAudioDeviceId = selectedId,
            )
        }
    }

    fun emitMediaQoS(snapshot: MediaQoSSnapshot?) {
        _state.update { it.copy(mediaQoS = snapshot) }
        mediaQoSSink?.invoke(snapshot)
    }

    fun simulateChannelSwitch(command: ChannelSwitchCommand): ChannelSwitchAck? =
        channelSwitchHandler?.invoke(command)
}
