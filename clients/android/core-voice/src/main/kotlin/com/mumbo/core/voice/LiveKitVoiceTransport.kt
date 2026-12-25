package com.mumbo.core.voice

import android.content.Context
import android.content.Intent
import android.media.AudioManager
import com.mumbo.core.mcp.ClientMcpBridge
import com.mumbo.core.mcp.MediaConnectionQuality
import com.mumbo.core.mcp.MediaICEState
import com.mumbo.core.mcp.MediaQoSSnapshot
import com.mumbo.core.mcp.MediaTransportType
import com.mumbo.core.network.JoinTokenResponse
import com.twilio.audioswitch.AudioDevice
import io.livekit.android.AudioOptions
import io.livekit.android.LiveKit
import io.livekit.android.LiveKitOverrides
import io.livekit.android.RoomOptions
import io.livekit.android.audio.AudioHandler
import io.livekit.android.audio.AudioProcessorOptions
import io.livekit.android.audio.AudioSwitchHandler
import io.livekit.android.e2ee.BaseKeyProvider
import io.livekit.android.e2ee.E2EEOptions
import io.livekit.android.events.RoomEvent
import io.livekit.android.events.collect
import io.livekit.android.room.Room
import io.livekit.android.room.participant.ConnectionQuality
import io.livekit.android.room.track.RemoteAudioTrack
import io.livekit.android.room.track.Track
import io.livekit.android.room.track.screencapture.ScreenCaptureParams
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.Job
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.cancel
import kotlinx.coroutines.delay
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.flow.update
import kotlinx.coroutines.isActive
import kotlinx.coroutines.launch
import kotlinx.serialization.json.Json
import java.text.SimpleDateFormat
import java.util.Date
import java.util.Locale
import java.util.TimeZone

/**
 * [VoiceTransport] implementation backed by the LiveKit Android SDK (`io.livekit:livekit-android`).
 *
 * Audio lifecycle rule: the LiveKit [Room] and microphone capture are created only when
 * [connect] is called — never during application startup.
 */
class LiveKitVoiceTransport(
    context: Context,
    private var forceHandleAudioRouting: Boolean = false,
    private val audioProcessorOptions: AudioProcessorOptions? = null,
    private var mediaQoSSink: ((MediaQoSSnapshot?) -> Unit)? = null,
    private var channelSwitchHandler: ((ChannelSwitchCommand) -> ChannelSwitchAck)? = null,
    private val channelSwitchValidator: ChannelSwitchValidator = ChannelSwitchValidator(),
    private val voiceProcessingPipeline: HybridVoiceProcessingPipeline? = null,
) : VoiceTransport {

    @Volatile
    private var overrideAudioProcessorOptions: AudioProcessorOptions? = null

    private val appContext: Context = context.applicationContext
    private var scope: CoroutineScope = newScope()
    private val cleanupScope: CoroutineScope = CoroutineScope(SupervisorJob() + Dispatchers.IO)
    private val json = Json { encodeDefaults = true; ignoreUnknownKeys = true }

    private val _state = MutableStateFlow(VoiceSessionSnapshot())
    override val state: StateFlow<VoiceSessionSnapshot> = _state.asStateFlow()

    @Volatile
    private var switchGeneration: Long = 0L
    private var activeServerOrigin: String? = null
    private var room: Room? = null
    private var audioHandler: AudioSwitchHandler? = null
    private var sharedAudioHandler: SharedAudioHandler? = null
    private val audioDeviceListener: (List<AudioDevice>, AudioDevice?) -> Unit = { devices, selected ->
        updateAudioDevices(devices, selected)
    }
    private var keyProvider: BaseKeyProvider? = null
    private var activeE2EEConfig: E2EEConfig? = null
    private var activeE2EEKeyIndex: Int = 0
    private var eventJob: Job? = null
    private var qosJob: Job? = null
    private var activeChannelId: String = ""
    private var activeRoomName: String = ""
    private var lastConnectionQuality: MediaConnectionQuality = MediaConnectionQuality.UNKNOWN
    private var lastBytesSent: Long? = null
    private var lastBytesReceived: Long? = null
    private var lastStatsTimestampMs: Long? = null

    override suspend fun connect(joinToken: JoinTokenResponse) {
        switchGeneration += 1L
        val gen = switchGeneration

        val existingRoom = room
        val existingHandler = audioHandler
        val existingSharedHandler = sharedAudioHandler
        val nextOrigin = normalizedServerOriginKey(joinToken.url)
        val isWarmSameServerSwitch = existingRoom != null &&
            existingHandler != null &&
            existingSharedHandler != null &&
            activeServerOrigin != null &&
            nextOrigin != null &&
            activeServerOrigin == nextOrigin

        if (isWarmSameServerSwitch && existingRoom != null && existingSharedHandler != null) {
            // Pin the shared AudioSwitchHandler so async oldRoom.disconnect() cannot stop
            // audio mode / Bluetooth SCO routing while the new Room connects.
            existingSharedHandler.pin()
            val oldEventJob = eventJob
            val oldQosJob = qosJob
            eventJob = null
            qosJob = null
            room = null
            VoiceForegroundService.screenShareGuard.reset()
            // Never share E2EE keys across rooms on warm switch.
            keyProvider = null
            activeE2EEConfig?.zeroize()
            activeE2EEConfig = null
            activeE2EEKeyIndex = 0
            detachAndDisconnectOldRoomAsync(
                oldRoom = existingRoom,
                oldEventJob = oldEventJob,
                oldQosJob = oldQosJob,
            )
        } else if (existingRoom != null || existingHandler != null) {
            teardownRoom(keepAudioHandler = false)
        }

        activeServerOrigin = nextOrigin
        activeChannelId = joinToken.channelId
        activeRoomName = joinToken.roomName
        lastConnectionQuality = MediaConnectionQuality.UNKNOWN
        lastBytesSent = null
        lastBytesReceived = null
        lastStatsTimestampMs = null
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

        val switchHandler = if (isWarmSameServerSwitch && existingHandler != null) {
            existingHandler.apply {
                this.forceHandleAudioRouting = this@LiveKitVoiceTransport.forceHandleAudioRouting
            }
        } else {
            AudioSwitchHandler(appContext).apply {
                audioMode = AudioManager.MODE_IN_COMMUNICATION
                this.forceHandleAudioRouting = this@LiveKitVoiceTransport.forceHandleAudioRouting
                registerAudioDeviceChangeListener(audioDeviceListener)
            }
        }
        val wrappedHandler = if (isWarmSameServerSwitch && existingSharedHandler != null) {
            existingSharedHandler
        } else {
            SharedAudioHandler(switchHandler)
        }
        audioHandler = switchHandler
        sharedAudioHandler = wrappedHandler

        val e2eeOptions = buildE2EEOptions()
        val roomOptions = RoomOptions(
            e2eeOptions = e2eeOptions,
        )
        val effectiveAudioProcessorOptions = overrideAudioProcessorOptions ?: audioProcessorOptions
        val overrides = LiveKitOverrides(
            audioOptions = AudioOptions(
                audioHandler = wrappedHandler,
                audioProcessorOptions = effectiveAudioProcessorOptions,
            ),
        )

        var newRoom: Room? = null
        var newEventJob: Job? = null
        try {
            val createdRoom = LiveKit.create(
                appContext = appContext,
                options = roomOptions,
                overrides = overrides,
            )
            newRoom = createdRoom
            if (gen != switchGeneration) {
                detachAndDisconnectOldRoomAsync(createdRoom, oldEventJob = null, oldQosJob = null)
                return
            }
            room = createdRoom
            registerChannelSwitchRpc(createdRoom)
            val launchedEventJob = ensureScope().launch {
                createdRoom.events.collect { event ->
                    handleRoomEvent(event, createdRoom)
                }
            }
            newEventJob = launchedEventJob
            eventJob = launchedEventJob

            createdRoom.connect(url = joinToken.url, token = joinToken.token)
            if (gen != switchGeneration || room !== createdRoom) {
                detachAndDisconnectOldRoomAsync(createdRoom, launchedEventJob, oldQosJob = null)
                return
            }
            val shouldEnableMic = !_state.value.isMuted && !_state.value.isDeafened
            createdRoom.localParticipant.setMicrophoneEnabled(shouldEnableMic)
            applyRemoteAudioVolume(createdRoom, deafened = _state.value.isDeafened)
            updateAudioDevices(switchHandler.availableAudioDevices, switchHandler.selectedAudioDevice)
            _state.update {
                it.copy(
                    connectionState = VoiceConnectionState.Connected(joinToken.roomName),
                    e2eeEnabled = e2eeOptions != null,
                    switchStatus = ChannelSwitchStatus(
                        generation = gen,
                        targetChannelId = joinToken.channelId,
                        phase = ChannelSwitchPhase.READY,
                        progress = 1f,
                    ),
                )
            }
            rebuildParticipants(createdRoom)
            startQoSPolling(createdRoom)
        } catch (cancel: CancellationException) {
            val created = newRoom
            if (created != null && (gen != switchGeneration || room !== created)) {
                detachAndDisconnectOldRoomAsync(created, newEventJob, oldQosJob = null)
            } else if (gen == switchGeneration) {
                teardownRoom(keepAudioHandler = false)
                _state.update {
                    it.copy(
                        switchStatus = ChannelSwitchStatus(generation = gen),
                    )
                }
            }
            throw cancel
        } catch (err: Throwable) {
            val created = newRoom
            if (created != null && (gen != switchGeneration || room !== created)) {
                detachAndDisconnectOldRoomAsync(created, newEventJob, oldQosJob = null)
                throw err
            }
            if (gen != switchGeneration) {
                throw err
            }
            teardownRoom(keepAudioHandler = false)
            val safeMsg = ChannelSwitchStatus.sanitizeErrorMessage(
                err.message ?: "Failed to connect to voice room",
                joinToken.token,
            )
            _state.update {
                it.copy(
                    connectionState = VoiceConnectionState.Failed(safeMsg),
                    isScreenSharing = false,
                    isRecording = false,
                    e2eeEnabled = false,
                    mediaQoS = null,
                    participants = emptyList(),
                    switchStatus = ChannelSwitchStatus(
                        generation = gen,
                        targetChannelId = joinToken.channelId,
                        phase = ChannelSwitchPhase.FAILED,
                        progress = ChannelSwitchPhase.CONNECTING_MEDIA.defaultProgress,
                        errorMessage = safeMsg,
                    ),
                )
            }
            throw err
        } finally {
            if (isWarmSameServerSwitch) {
                wrappedHandler.unpin()
            }
        }
    }

    override suspend fun disconnect() {
        switchGeneration += 1L
        val nextGen = switchGeneration
        teardownRoom(keepAudioHandler = false)
        activeChannelId = ""
        activeRoomName = ""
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
        if (generation != null && generation != switchGeneration) return
        switchGeneration += 1L
        val nextGen = switchGeneration
        _state.update { current ->
            if (current.switchStatus.isActive) {
                current.copy(switchStatus = ChannelSwitchStatus(generation = nextGen))
            } else {
                current
            }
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

    override fun setForceHandleAudioRouting(enabled: Boolean) {
        forceHandleAudioRouting = enabled
        audioHandler?.forceHandleAudioRouting = enabled
    }

    override fun selectAudioDevice(deviceId: String) {
        val handler = audioHandler ?: return
        val match = handler.availableAudioDevices.firstOrNull { deviceKey(it) == deviceId } ?: return
        handler.selectDevice(match)
        updateAudioDevices(handler.availableAudioDevices, match)
    }

    /**
     * Step 3 of Android 14+ (API 34+) MediaProjection screen share flow.
     * Refuses to call `setScreenShareEnabled(true, ...)` unless [VoiceForegroundService.screenShareGuard]
     * has recorded both authorization and foreground service startup with
     * `FOREGROUND_SERVICE_TYPE_MEDIA_PROJECTION`.
     */
    suspend fun startScreenShare(permissionResultData: Intent): Boolean {
        val activeRoom = room ?: return false
        VoiceForegroundService.screenShareGuard.requireCanStartCapture()
        return try {
            val params = ScreenCaptureParams(
                mediaProjectionPermissionResultData = permissionResultData,
                notificationId = VoiceForegroundService.NOTIFICATION_ID,
            )
            activeRoom.localParticipant.setScreenShareEnabled(true, params)
            VoiceForegroundService.screenShareGuard.onCaptureStarted()
            _state.update { it.copy(isScreenSharing = true) }
            true
        } catch (err: Throwable) {
            VoiceForegroundService.screenShareGuard.reset()
            _state.update { it.copy(isScreenSharing = false) }
            throw err
        }
    }

    override suspend fun stopScreenShare() {
        val activeRoom = room
        if (activeRoom != null) {
            runCatching { activeRoom.localParticipant.setScreenShareEnabled(false) }
        }
        VoiceForegroundService.screenShareGuard.reset()
        _state.update { it.copy(isScreenSharing = false) }
    }

    override fun configureE2EE(config: E2EEConfig?) {
        activeE2EEConfig?.zeroize()
        config?.validate()
        activeE2EEConfig = config
        activeE2EEKeyIndex = 0
        keyProvider?.let { provider ->
            if (config != null) {
                applyKeyToProvider(provider, config, keyIndex = 0)
            }
        }
        _state.update { it.copy(e2eeEnabled = config != null && room != null) }
    }

    override fun rotateE2EEKey(): Int? {
        val cfg = activeE2EEConfig ?: return null
        val provider = keyProvider ?: return null
        val nextIndex = AudioPcmGuard.nextKeyRingIndex(activeE2EEKeyIndex, cfg.keyRingSize)
        applyKeyToProvider(provider, cfg, keyIndex = nextIndex)
        activeE2EEKeyIndex = nextIndex
        return nextIndex
    }

    override fun setMediaQoSSink(sink: ((MediaQoSSnapshot?) -> Unit)?) {
        mediaQoSSink = sink
    }

    override fun setChannelSwitchHandler(handler: ((ChannelSwitchCommand) -> ChannelSwitchAck)?) {
        channelSwitchHandler = handler
    }

    /**
     * Updates the optional LiveKit [AudioProcessorOptions] applied on subsequent [connect] calls
     * without breaking existing constructor callers.
     */
    fun setAudioProcessorOptions(options: AudioProcessorOptions?) {
        overrideAudioProcessorOptions = options
    }

    /** Returns the optional injected [HybridVoiceProcessingPipeline] for redacted diagnostics. */
    fun voicePipelineTelemetry(): RedactedVoiceTelemetry? =
        voiceProcessingPipeline?.redactedTelemetry()

    override fun release() {
        switchGeneration += 1L
        teardownRoom(keepAudioHandler = false)
        scope.cancel()
    }

    private fun buildE2EEOptions(): E2EEOptions? {
        val cfg = activeE2EEConfig ?: return null
        cfg.validate()
        val provider = BaseKeyProvider(
            ratchetSalt = cfg.ratchetSalt,
            ratchetWindowSize = cfg.ratchetWindowSize,
            enableSharedKey = cfg.enableSharedKey,
            failureTolerance = cfg.failureTolerance,
        )
        applyKeyToProvider(provider, cfg, keyIndex = activeE2EEKeyIndex)
        keyProvider = provider
        return E2EEOptions(keyProvider = provider)
    }

    private fun applyKeyToProvider(
        provider: BaseKeyProvider,
        config: E2EEConfig,
        keyIndex: Int,
    ) {
        when (config.keyInputKind) {
            E2EEKeyInputKind.PASSPHRASE_PBKDF2 -> {
                val passphrase = config.passphrase ?: return
                provider.setSharedKey(passphrase, keyIndex = keyIndex)
            }

            E2EEKeyInputKind.RAW_BYTES_HKDF -> {
                val raw = config.rawKeyBytes ?: return
                // Align with cross-SDK contract: raw key bytes follow HKDF derivation when supported.
                // BaseKeyProvider.setSharedKey(String) uses PBKDF2, so we encode strictly via base64 only
                // if raw byte setter is unavailable in the pinned SDK artifact.
                val encoded = android.util.Base64.encodeToString(raw, android.util.Base64.NO_WRAP)
                provider.setSharedKey(encoded, keyIndex = keyIndex)
            }
        }
    }

    private fun registerChannelSwitchRpc(targetRoom: Room) {
        runCatching {
            targetRoom.localParticipant.registerRpcMethod(ChannelSwitchValidator.RPC_METHOD) { data ->
                val ack = when (val result = channelSwitchValidator.validate(data.callerIdentity.value, data.payload)) {
                    is ChannelSwitchValidator.ValidationResult.Rejected -> result.ack
                    is ChannelSwitchValidator.ValidationResult.Accepted -> {
                        val handler = channelSwitchHandler
                        if (handler != null) {
                            handler(result.command)
                        } else {
                            ChannelSwitchAck(
                                accepted = false,
                                requestId = result.command.requestId,
                                targetChannelId = result.command.targetChannelId,
                                targetRoomName = result.command.targetRoomName,
                                errorCode = "unhandled",
                                message = "No channel switch handler registered",
                            )
                        }
                    }
                }
                json.encodeToString(ChannelSwitchAck.serializer(), ack)
            }
        }
    }

    private fun startQoSPolling(targetRoom: Room) {
        qosJob?.cancel()
        qosJob = ensureScope().launch {
            while (isActive && room === targetRoom) {
                val snapshot = collectQoSSnapshot(targetRoom)
                if (snapshot != null && room === targetRoom) {
                    val sanitized = ClientMcpBridge.sanitizeMediaQoS(snapshot)
                    _state.update { it.copy(mediaQoS = sanitized) }
                    mediaQoSSink?.invoke(sanitized)
                }
                delay(QOS_POLL_INTERVAL_MS)
            }
        }
    }

    private suspend fun collectQoSSnapshot(targetRoom: Room): MediaQoSSnapshot? {
        val localAudioTrack: Track? = targetRoom.localParticipant.audioTrackPublications
            .firstOrNull { (_, track) -> track != null }?.second
        val remoteAudioTrack: Track? = targetRoom.remoteParticipants.values
            .asSequence()
            .flatMap { it.audioTrackPublications.asSequence() }
            .firstOrNull { (_, track) -> track != null }?.second

        val track = localAudioTrack ?: remoteAudioTrack ?: return null
        val report = runCatching { track.getRTCStats() }.getOrNull() ?: return null

        var rttMs: Double? = null
        var jitterMs: Double? = null
        var packetsLost = 0.0
        var packetsTotal = 0.0
        var bitrateKbps: Double? = null
        var audioCodec: String? = null
        var transportType = MediaTransportType.UNKNOWN
        var iceState = MediaICEState.UNKNOWN
        val nowMs = System.currentTimeMillis()
        val prevTs = lastStatsTimestampMs

        var totalBytesSent = 0L
        var totalBytesRecv = 0L
        var sawBytesSent = false
        var sawBytesRecv = false

        for (stats in report.statsMap.values) {
            val members = stats.members
            when (stats.type) {
                "candidate-pair" -> {
                    val selected = (members["selected"] as? Boolean) == true ||
                        members["state"] == "succeeded"
                    if (selected) {
                        val rttSec = (members["currentRoundTripTime"] as? Number)?.toDouble()
                        if (rttSec != null && rttSec >= 0.0) {
                            rttMs = rttSec * 1000.0
                        }
                        iceState = mapIceState(members["state"] as? String)
                        // Note: we deliberately DO NOT inspect or store candidate IP/port/URL fields.
                    }
                }

                "inbound-rtp" -> {
                    val jitterSec = (members["jitter"] as? Number)?.toDouble()
                    if (jitterSec != null && jitterSec >= 0.0) {
                        jitterMs = jitterSec * 1000.0
                    }
                    val lost = (members["packetsLost"] as? Number)?.toDouble() ?: 0.0
                    val received = (members["packetsReceived"] as? Number)?.toDouble() ?: 0.0
                    packetsLost += lost.coerceAtLeast(0.0)
                    packetsTotal += (received + lost).coerceAtLeast(0.0)
                    val bytes = (members["bytesReceived"] as? Number)?.toLong()
                    if (bytes != null) {
                        totalBytesRecv += bytes
                        sawBytesRecv = true
                    }
                }

                "outbound-rtp" -> {
                    val bytes = (members["bytesSent"] as? Number)?.toLong()
                    if (bytes != null) {
                        totalBytesSent += bytes
                        sawBytesSent = true
                    }
                }

                "codec" -> {
                    val mime = members["mimeType"] as? String
                    if (!mime.isNullOrBlank() && mime.startsWith("audio/", ignoreCase = true)) {
                        audioCodec = mime.substringAfter('/')
                    }
                }

                "transport" -> {
                    val dtls = members["dtlsState"] as? String
                    if (iceState == MediaICEState.UNKNOWN && dtls != null) {
                        iceState = mapIceState(dtls)
                    }
                }
            }
        }

        if (prevTs != null && nowMs > prevTs) {
            val deltaSec = (nowMs - prevTs) / 1000.0
            val sentDelta = if (sawBytesSent && lastBytesSent != null) {
                (totalBytesSent - lastBytesSent!!).coerceAtLeast(0L)
            } else {
                0L
            }
            val recvDelta = if (sawBytesRecv && lastBytesReceived != null) {
                (totalBytesRecv - lastBytesReceived!!).coerceAtLeast(0L)
            } else {
                0L
            }
            val totalDeltaBytes = sentDelta + recvDelta
            if (totalDeltaBytes > 0L) {
                bitrateKbps = (totalDeltaBytes * 8.0) / 1000.0 / deltaSec
            }
        }

        if (sawBytesSent) lastBytesSent = totalBytesSent
        if (sawBytesRecv) lastBytesReceived = totalBytesRecv
        lastStatsTimestampMs = nowMs

        val lossRatio = if (packetsTotal > 0.0) {
            (packetsLost / packetsTotal).coerceIn(0.0, 1.0)
        } else {
            null
        }

        return MediaQoSSnapshot(
            connectionQuality = lastConnectionQuality,
            rttMs = rttMs,
            jitterMs = jitterMs,
            packetLossRatio = lossRatio,
            bitrateKbps = bitrateKbps,
            audioCodec = audioCodec,
            transportType = transportType,
            iceState = iceState,
            updatedAt = formatIsoUtc(nowMs),
        )
    }

    private fun mapConnectionQuality(quality: ConnectionQuality): MediaConnectionQuality = when (quality) {
        ConnectionQuality.EXCELLENT -> MediaConnectionQuality.EXCELLENT
        ConnectionQuality.GOOD -> MediaConnectionQuality.GOOD
        ConnectionQuality.POOR -> MediaConnectionQuality.POOR
        ConnectionQuality.LOST -> MediaConnectionQuality.LOST
        ConnectionQuality.UNKNOWN -> MediaConnectionQuality.UNKNOWN
    }

    private fun mapIceState(raw: String?): MediaICEState = when (raw?.lowercase(Locale.US)) {
        "new" -> MediaICEState.NEW
        "checking", "in-progress", "connecting" -> MediaICEState.CHECKING
        "connected", "succeeded" -> MediaICEState.CONNECTED
        "completed" -> MediaICEState.COMPLETED
        "disconnected" -> MediaICEState.DISCONNECTED
        "failed" -> MediaICEState.FAILED
        "closed" -> MediaICEState.CLOSED
        else -> MediaICEState.UNKNOWN
    }

    private fun updateAudioDevices(devices: List<AudioDevice>, selected: AudioDevice?) {
        val selectedKey = selected?.let(::deviceKey)
        val mapped = devices.map { device ->
            val key = deviceKey(device)
            VoiceAudioDevice(
                id = key,
                name = device.name,
                kind = when (device) {
                    is AudioDevice.BluetoothHeadset -> AudioDeviceKind.BLUETOOTH
                    is AudioDevice.WiredHeadset -> AudioDeviceKind.WIRED_HEADSET
                    is AudioDevice.Earpiece -> AudioDeviceKind.EARPIECE
                    is AudioDevice.Speakerphone -> AudioDeviceKind.SPEAKERPHONE
                    else -> AudioDeviceKind.OTHER
                },
                isSelected = key == selectedKey,
            )
        }
        _state.update {
            it.copy(
                availableAudioDevices = mapped,
                selectedAudioDeviceId = selectedKey,
            )
        }
    }

    private fun deviceKey(device: AudioDevice): String =
        "${device::class.java.simpleName}:${device.name}"

    private fun formatIsoUtc(epochMillis: Long): String =
        SimpleDateFormat("yyyy-MM-dd'T'HH:mm:ss'Z'", Locale.US).apply {
            timeZone = TimeZone.getTimeZone("UTC")
        }.format(Date(epochMillis))

    private fun ensureScope(): CoroutineScope {
        if (!scope.isActive) {
            scope = newScope()
        }
        return scope
    }

    private fun newScope(): CoroutineScope =
        CoroutineScope(SupervisorJob() + Dispatchers.Main.immediate)

    private fun teardownRoom(keepAudioHandler: Boolean = false) {
        qosJob?.cancel()
        qosJob = null
        eventJob?.cancel()
        eventJob = null
        VoiceForegroundService.screenShareGuard.reset()
        room?.let { existing ->
            runCatching { existing.localParticipant.unregisterRpcMethod(ChannelSwitchValidator.RPC_METHOD) }
            runCatching { existing.disconnect() }
            runCatching { existing.release() }
        }
        room = null
        if (!keepAudioHandler) {
            sharedAudioHandler?.forceStop()
            sharedAudioHandler = null
            audioHandler?.unregisterAudioDeviceChangeListener(audioDeviceListener)
            audioHandler = null
            activeServerOrigin = null
        }
        keyProvider = null
        activeE2EEConfig?.zeroize()
        activeE2EEConfig = null
        activeE2EEKeyIndex = 0
        lastConnectionQuality = MediaConnectionQuality.UNKNOWN
        lastBytesSent = null
        lastBytesReceived = null
        lastStatsTimestampMs = null
    }

    private fun detachAndDisconnectOldRoomAsync(
        oldRoom: Room,
        oldEventJob: Job?,
        oldQosJob: Job?,
    ) {
        oldQosJob?.cancel()
        oldEventJob?.cancel()
        cleanupScope.launch {
            runCatching { oldRoom.localParticipant.unregisterRpcMethod(ChannelSwitchValidator.RPC_METHOD) }
            runCatching { oldRoom.disconnect() }
            runCatching { oldRoom.release() }
        }
    }

    private class SharedAudioHandler(
        private val delegate: AudioHandler,
    ) : AudioHandler {
        private val lock = Any()
        private var activeCount: Int = 0

        override fun start() {
            val shouldStart = synchronized(lock) {
                activeCount += 1
                activeCount == 1
            }
            if (shouldStart) {
                delegate.start()
            }
        }

        override fun stop() {
            val shouldStop = synchronized(lock) {
                if (activeCount <= 0) return@synchronized false
                activeCount -= 1
                activeCount == 0
            }
            if (shouldStop) {
                delegate.stop()
            }
        }

        fun pin() {
            synchronized(lock) {
                activeCount += 1
            }
        }

        fun unpin() {
            stop()
        }

        fun forceStop() {
            val shouldStop = synchronized(lock) {
                val wasActive = activeCount > 0
                activeCount = 0
                wasActive
            }
            if (shouldStop) {
                delegate.stop()
            }
        }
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
                val safeMsg = ChannelSwitchStatus.sanitizeErrorMessage(
                    event.error.message ?: "Failed to connect",
                )
                _state.update {
                    it.copy(
                        connectionState = VoiceConnectionState.Failed(safeMsg),
                        isScreenSharing = false,
                        isRecording = false,
                        participants = emptyList(),
                        switchStatus = if (it.switchStatus.isActive) {
                            ChannelSwitchStatus(
                                generation = switchGeneration,
                                targetChannelId = it.switchStatus.targetChannelId,
                                phase = ChannelSwitchPhase.FAILED,
                                progress = it.switchStatus.clampedProgress,
                                errorMessage = safeMsg,
                            )
                        } else {
                            it.switchStatus
                        },
                    )
                }
            }

            is RoomEvent.Disconnected -> {
                val message = event.error?.message?.let { ChannelSwitchStatus.sanitizeErrorMessage(it) }
                val nextState = if (!message.isNullOrBlank()) {
                    VoiceConnectionState.Failed(message)
                } else {
                    VoiceConnectionState.Disconnected
                }
                activeChannelId = ""
                activeRoomName = ""
                VoiceForegroundService.screenShareGuard.reset()
                mediaQoSSink?.invoke(null)
                _state.update {
                    it.copy(
                        connectionState = nextState,
                        isScreenSharing = false,
                        isRecording = false,
                        e2eeEnabled = false,
                        mediaQoS = null,
                        participants = emptyList(),
                        switchStatus = ChannelSwitchStatus(generation = switchGeneration),
                    )
                }
            }

            is RoomEvent.RecordingStatusChanged -> {
                _state.update { it.copy(isRecording = event.room.isRecording) }
            }

            is RoomEvent.ConnectionQualityChanged -> {
                if (event.participant === sourceRoom.localParticipant) {
                    lastConnectionQuality = mapConnectionQuality(event.quality)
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
        if (room !== targetRoom) return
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

    companion object {
        private const val QOS_POLL_INTERVAL_MS = 2_000L
    }
}
