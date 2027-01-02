package com.mumbo.core.voice

import android.content.Context
import android.content.Intent
import android.view.View
import com.mumbo.core.mcp.MediaQoSSnapshot
import com.mumbo.core.network.JoinTokenResponse
import com.mumbo.core.network.LiveStreamTokenResponse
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
    /** Manual mute control only. PTT and lifecycle gates always use [setMuted]. */
    suspend fun setUserMuted(muted: Boolean) = setMuted(muted)
    suspend fun setDeafened(deafened: Boolean)
    fun setForceHandleAudioRouting(enabled: Boolean) {}
    fun selectAudioDevice(deviceId: String) {}
    suspend fun stopScreenShare() {}
    fun setPreferredScreenSharePreset(preset: ScreenSharePreset) {}
    suspend fun startScreenShare(
        permissionResultData: Intent,
        preset: ScreenSharePreset = ScreenSharePreset.P1080_60,
    ): Boolean = false
    fun setVideoTrackSubscribed(trackSid: String, subscribed: Boolean) {}
    fun setStreamAudioVolume(trackSid: String, volume: Float) {}
    fun setStreamAudioMuted(trackSid: String, muted: Boolean) {}
    fun createVideoRendererView(context: Context): View? = null
    fun bindVideoRenderer(trackSid: String, rendererView: View): (() -> Unit)? = null
    fun releaseVideoRendererView(rendererView: View) {}
    fun configureE2EE(config: E2EEConfig?) {}
    /**
     * Returns true when local E2EE key material is currently configured on the transport,
     * including pre-join configuration staged before [connect] creates a room.
     */
    val hasPendingE2EEConfig: Boolean
        get() = state.value.e2eeEnabled
    fun rotateE2EEKey(): Int? = null
    fun setMediaQoSSink(sink: ((MediaQoSSnapshot?) -> Unit)?) {}
    fun setChannelSwitchHandler(handler: ((ChannelSwitchCommand) -> ChannelSwitchAck)?) {}
    /**
     * Enables or disables zero-uplink local microphone input monitoring (e.g. while muted
     * inside Preferences). Implementations must never publish captured PCM to LiveKit SFU.
     */
    fun setLocalInputMonitorEnabled(enabled: Boolean) {}
    /**
     * Applies a declarative ADR-0009 downlink audio routing directive to the transport.
     * Pass [reconcileActiveRoom] = `false` when staging an incoming channel's initial routing
     * immediately before [connect] so no subscription reconciliation runs against the outgoing room.
     */
    fun applyDownlinkAudioRouting(
        routing: DownlinkAudioRouting,
        reconcileActiveRoom: Boolean = true,
    ) {}
    /** Registers a callback receiving transport-originated downlink audio-mix lifecycle events. */
    fun setDownlinkAudioEventListener(listener: ((DownlinkAudioTransportEvent) -> Unit)?) {}
    /**
     * Anti-double-audio fold step 1: mutes local playout and unsubscribes [identity]'s raw audio
     * track BEFORE [onComplete] dispatches `PUT { split: false }` to the server.
     */
    fun prepareLocalFoldUnsubscribe(identity: String, onComplete: () -> Unit) {
        onComplete()
    }
    /** Updates a remote speaker's local volume/mute preference for Direct and split-out tracks. */
    fun setParticipantAudioPreference(participantId: String, volume: Float, isLocallyMuted: Boolean) {}
    /** Bulk-hydrates local volume/mute preferences for Direct and split-out tracks. */
    fun setParticipantAudioPreferences(preferences: Map<String, ParticipantLocalAudioPref>) {}
    val activeVoiceServerUrl: String?
        get() = null
    val activeStreamServerUrl: String?
        get() = null
    val isStreamSplitActive: Boolean
        get() = state.value.splitStreamState.isActive
    suspend fun connectSplitStreamRoom(liveToken: LiveStreamTokenResponse) {}
    suspend fun disconnectSplitStreamRoom() {}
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
    val subscribedVideoTrackSids: MutableSet<String> = linkedSetOf()
    val streamAudioVolumes: MutableMap<String, Float> = linkedMapOf()
    val streamAudioMutedSids: MutableSet<String> = linkedSetOf()
    var lastScreenSharePreset: ScreenSharePreset = ScreenSharePreset.P1080_60
        private set
    var startScreenShareCallCount: Int = 0
        private set
    var stopScreenShareCallCount: Int = 0
        private set
    var localInputMonitorEnabled: Boolean = false
        private set
    var failNextStartScreenShareWith: Throwable? = null
    var connectSplitStreamCallCount: Int = 0
        private set
    var disconnectSplitStreamCallCount: Int = 0
        private set
    var lastSplitLiveToken: LiveStreamTokenResponse? = null
        private set
    var failNextSplitConnectWith: Throwable? = null
    private var mediaQoSSink: ((MediaQoSSnapshot?) -> Unit)? = null
    private var channelSwitchHandler: ((ChannelSwitchCommand) -> ChannelSwitchAck)? = null
    private var downlinkAudioEventListener: ((DownlinkAudioTransportEvent) -> Unit)? = null
    var currentDownlinkAudioRouting: DownlinkAudioRouting = DownlinkAudioRouting.DEFAULT_DIRECT
        private set
    val appliedDownlinkRoutings: MutableList<DownlinkAudioRouting> = mutableListOf()
    val appliedDownlinkRoutingReconcileFlags: MutableList<Boolean> = mutableListOf()
    val preparedFoldUnsubscribeIdentities: MutableList<String> = mutableListOf()
    var deferFoldUnsubscribeCompletions: Boolean = false
    var mimicDeferredPreJoinE2EEState: Boolean = false
    private val pendingFoldCompletions: MutableMap<String, MutableList<() -> Unit>> = linkedMapOf()

    override val hasPendingE2EEConfig: Boolean
        get() = currentE2EEConfig != null
    val participantAudioPreferences: MutableMap<String, ParticipantLocalAudioPref> = linkedMapOf()
    var localPlayoutUpdateCount: Int = 0
        private set

    override val activeVoiceServerUrl: String?
        get() = lastJoinToken?.url

    override val activeStreamServerUrl: String?
        get() = lastSplitLiveToken?.url

    override val isStreamSplitActive: Boolean
        get() = _state.value.splitStreamState.isActive

    override suspend fun connectSplitStreamRoom(liveToken: LiveStreamTokenResponse) {
        connectSplitStreamCallCount += 1
        failNextSplitConnectWith?.let { err ->
            failNextSplitConnectWith = null
            val safeMsg = SplitStreamRoomState.sanitizeError(err.message, liveToken.token)
            lastSplitLiveToken = null
            _state.update {
                it.copy(
                    splitStreamState = SplitStreamRoomState(
                        status = SplitStreamStatus.FAILED,
                        streamNodeId = liveToken.streamNodeId,
                        streamNodeRegion = liveToken.streamNodeRegion,
                        liveRoomName = liveToken.roomName,
                        errorMessage = safeMsg,
                    ),
                )
            }
            throw err
        }
        lastSplitLiveToken = liveToken
        _state.update {
            it.copy(
                splitStreamState = SplitStreamRoomState(
                    status = SplitStreamStatus.CONNECTED,
                    streamNodeId = liveToken.streamNodeId,
                    streamNodeRegion = liveToken.streamNodeRegion,
                    liveRoomName = liveToken.roomName,
                ),
            )
        }
    }

    override suspend fun disconnectSplitStreamRoom() {
        disconnectSplitStreamCallCount += 1
        lastSplitLiveToken = null
        _state.update {
            it.copy(splitStreamState = SplitStreamRoomState.DISCONNECTED)
        }
    }

    fun simulateSplitStreamDisconnected(errorMessage: String?) {
        val prev = _state.value.splitStreamState
        lastSplitLiveToken = null
        val safeMsg = SplitStreamRoomState.sanitizeError(errorMessage)
        _state.update {
            it.copy(
                isScreenSharing = false,
                splitStreamState = SplitStreamRoomState(
                    status = if (errorMessage.isNullOrBlank()) SplitStreamStatus.DISCONNECTED else SplitStreamStatus.FAILED,
                    streamNodeId = prev.streamNodeId,
                    streamNodeRegion = prev.streamNodeRegion,
                    liveRoomName = prev.liveRoomName,
                    errorMessage = if (errorMessage.isNullOrBlank()) null else safeMsg,
                ),
            )
        }
    }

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
        }
        if (lastJoinToken != null) {
            // Never share E2EE key material across rooms when replacing an active connection.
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
        lastSplitLiveToken = null
        currentE2EEConfig?.zeroize()
        currentE2EEConfig = null
        currentE2EEKeyIndex = 0
        subscribedVideoTrackSids.clear()
        streamAudioVolumes.clear()
        streamAudioMutedSids.clear()
        pendingFoldCompletions.clear()
        currentDownlinkAudioRouting = DownlinkAudioRouting.DEFAULT_DIRECT
        mediaQoSSink?.invoke(null)
        _state.update {
            it.copy(
                connectionState = VoiceConnectionState.Disconnected,
                isScreenSharing = false,
                isRecording = false,
                e2eeEnabled = false,
                mediaQoS = null,
                liveVideoTracks = emptyList(),
                videoQoSByTrackSid = emptyMap(),
                participants = emptyList(),
                switchStatus = ChannelSwitchStatus(generation = nextGen),
                splitStreamState = SplitStreamRoomState.DISCONNECTED,
                localInputMonitorLevel = 0f,
                localInputMonitorDbfs = -60f,
                downlinkAudioStatus = DownlinkAudioStatus.DEFAULT_DIRECT,
            )
        }
        localInputMonitorEnabled = false
        downlinkAudioEventListener?.invoke(DownlinkAudioTransportEvent.RoomDisconnected)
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
        stopScreenShareCallCount += 1
        VoiceForegroundService.screenShareGuard.reset()
        _state.update { it.copy(isScreenSharing = false) }
    }

    override fun setPreferredScreenSharePreset(preset: ScreenSharePreset) {
        lastScreenSharePreset = preset
        _state.update { it.copy(screenSharePreset = preset) }
    }

    override suspend fun startScreenShare(
        permissionResultData: Intent,
        preset: ScreenSharePreset,
    ): Boolean {
        startScreenShareCallCount += 1
        lastScreenSharePreset = preset
        VoiceForegroundService.screenShareGuard.requireCanStartCapture()
        failNextStartScreenShareWith?.let { err ->
            failNextStartScreenShareWith = null
            VoiceForegroundService.screenShareGuard.reset()
            _state.update { it.copy(isScreenSharing = false) }
            throw err
        }
        VoiceForegroundService.screenShareGuard.onCaptureStarted()
        _state.update { it.copy(isScreenSharing = true, screenSharePreset = preset) }
        return true
    }

    override fun setVideoTrackSubscribed(trackSid: String, subscribed: Boolean) {
        if (trackSid.isBlank()) return
        if (subscribed) {
            subscribedVideoTrackSids.add(trackSid)
        } else {
            subscribedVideoTrackSids.remove(trackSid)
        }
        _state.update { current ->
            current.copy(
                liveVideoTracks = current.liveVideoTracks.map { track ->
                    if (track.trackSid == trackSid) track.copy(isSubscribed = subscribed) else track
                },
            )
        }
    }

    override fun setStreamAudioVolume(trackSid: String, volume: Float) {
        if (trackSid.isBlank()) return
        streamAudioVolumes[trackSid] = volume.coerceIn(
            StreamAudioOverride.MIN_VOLUME,
            StreamAudioOverride.MAX_VOLUME,
        )
    }

    override fun setStreamAudioMuted(trackSid: String, muted: Boolean) {
        if (trackSid.isBlank()) return
        if (muted) {
            streamAudioMutedSids.add(trackSid)
        } else {
            streamAudioMutedSids.remove(trackSid)
        }
    }

    fun emitLiveVideoTracks(tracks: List<LiveVideoTrackInfo>) {
        _state.update { it.copy(liveVideoTracks = tracks) }
    }

    fun emitVideoQoS(qosByTrackSid: Map<String, VideoQoSSnapshot>) {
        _state.update { it.copy(videoQoSByTrackSid = qosByTrackSid) }
    }

    override fun configureE2EE(config: E2EEConfig?) {
        currentE2EEConfig?.zeroize()
        config?.validate()
        currentE2EEConfig = config
        currentE2EEKeyIndex = 0
        val effectiveActive = config != null && (!mimicDeferredPreJoinE2EEState || lastJoinToken != null)
        _state.update { it.copy(e2eeEnabled = effectiveActive) }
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

    /** Simulates a transient `RoomEvent.Reconnecting` state while the active room stays alive. */
    fun simulateReconnecting(roomName: String = lastJoinToken?.roomName.orEmpty()) {
        _state.update { it.copy(connectionState = VoiceConnectionState.Connecting(roomName)) }
    }

    /**
     * Simulates an unexpected `RoomEvent.Disconnected` (e.g. network drop) matching
     * [LiveKitVoiceTransport]'s room-disconnect teardown, including E2EE key zeroization.
     */
    fun simulateUnexpectedRoomDisconnected(errorMessage: String? = null) {
        currentSwitchGeneration += 1L
        val nextGen = currentSwitchGeneration
        lastJoinToken = null
        lastConnectedOrigin = null
        lastSplitLiveToken = null
        currentE2EEConfig?.zeroize()
        currentE2EEConfig = null
        currentE2EEKeyIndex = 0
        subscribedVideoTrackSids.clear()
        streamAudioVolumes.clear()
        streamAudioMutedSids.clear()
        pendingFoldCompletions.clear()
        currentDownlinkAudioRouting = DownlinkAudioRouting.DEFAULT_DIRECT
        mediaQoSSink?.invoke(null)
        val safeMsg = errorMessage?.takeIf { it.isNotBlank() }?.let {
            ChannelSwitchStatus.sanitizeErrorMessage(it)
        }
        val nextConnectionState = if (safeMsg != null) {
            VoiceConnectionState.Failed(safeMsg)
        } else {
            VoiceConnectionState.Disconnected
        }
        _state.update {
            it.copy(
                connectionState = nextConnectionState,
                isScreenSharing = false,
                isRecording = false,
                e2eeEnabled = false,
                mediaQoS = null,
                liveVideoTracks = emptyList(),
                videoQoSByTrackSid = emptyMap(),
                participants = emptyList(),
                switchStatus = ChannelSwitchStatus(generation = nextGen),
                splitStreamState = SplitStreamRoomState.DISCONNECTED,
                localInputMonitorLevel = 0f,
                localInputMonitorDbfs = -60f,
                downlinkAudioStatus = DownlinkAudioStatus.DEFAULT_DIRECT,
            )
        }
        localInputMonitorEnabled = false
        downlinkAudioEventListener?.invoke(DownlinkAudioTransportEvent.RoomDisconnected)
    }

    override fun setLocalInputMonitorEnabled(enabled: Boolean) {
        localInputMonitorEnabled = enabled
        if (!enabled) {
            _state.update { it.copy(localInputMonitorLevel = 0f, localInputMonitorDbfs = -60f) }
        }
    }

    fun emitLocalInputMonitorLevel(level: Float, dbfs: Float) {
        val safeLevel = if (level.isFinite()) level.coerceIn(0f, 1f) else 0f
        val safeDbfs = if (dbfs.isFinite()) dbfs.coerceIn(-60f, 0f) else -60f
        _state.update {
            it.copy(
                localInputMonitorLevel = safeLevel,
                localInputMonitorDbfs = safeDbfs,
            )
        }
    }

    override fun applyDownlinkAudioRouting(
        routing: DownlinkAudioRouting,
        reconcileActiveRoom: Boolean,
    ) {
        currentDownlinkAudioRouting = routing
        appliedDownlinkRoutings += routing
        appliedDownlinkRoutingReconcileFlags += reconcileActiveRoom
        _state.update { it.copy(downlinkAudioStatus = routing.status) }
    }

    override fun setDownlinkAudioEventListener(listener: ((DownlinkAudioTransportEvent) -> Unit)?) {
        downlinkAudioEventListener = listener
    }

    override fun prepareLocalFoldUnsubscribe(identity: String, onComplete: () -> Unit) {
        preparedFoldUnsubscribeIdentities += identity
        if (deferFoldUnsubscribeCompletions) {
            pendingFoldCompletions.getOrPut(identity) { mutableListOf() }.add(onComplete)
        } else {
            onComplete()
        }
    }

    fun completePendingFoldUnsubscribe(identity: String) {
        val callbacks = pendingFoldCompletions.remove(identity) ?: return
        callbacks.forEach { it() }
    }

    override fun setParticipantAudioPreference(
        participantId: String,
        volume: Float,
        isLocallyMuted: Boolean,
    ) {
        val clean = participantId.trim()
        if (clean.isEmpty()) return
        val clamped = if (volume.isFinite()) volume.coerceIn(0f, 3f) else 1.0f
        participantAudioPreferences[clean] = ParticipantLocalAudioPref(
            volume = clamped,
            isLocallyMuted = isLocallyMuted,
        )
        if (AudioMixSubscriptionRouter.shouldApplyLocalPlayoutUpdateOnVolumeMutation(
                participantIdentity = clean,
                routing = currentDownlinkAudioRouting,
            )
        ) {
            localPlayoutUpdateCount += 1
        }
    }

    override fun setParticipantAudioPreferences(preferences: Map<String, ParticipantLocalAudioPref>) {
        participantAudioPreferences.clear()
        for ((id, pref) in preferences) {
            val clean = id.trim()
            if (clean.isNotEmpty()) {
                participantAudioPreferences[clean] = ParticipantLocalAudioPref(
                    volume = if (pref.volume.isFinite()) pref.volume.coerceIn(0f, 3f) else 1.0f,
                    isLocallyMuted = pref.isLocallyMuted,
                )
            }
        }
    }

    fun emitDownlinkAudioEvent(event: DownlinkAudioTransportEvent) {
        downlinkAudioEventListener?.invoke(event)
    }
}
