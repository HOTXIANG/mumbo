package com.mumbo.core.voice

import android.Manifest
import android.annotation.SuppressLint
import android.content.Context
import android.content.Intent
import android.content.pm.PackageManager
import android.media.AudioFormat
import android.media.AudioManager
import android.media.AudioRecord
import android.media.MediaRecorder
import android.os.SystemClock
import android.view.View
import androidx.core.content.ContextCompat
import com.mumbo.core.mcp.ClientMcpBridge
import com.mumbo.core.mcp.MediaConnectionQuality
import com.mumbo.core.mcp.MediaICEState
import com.mumbo.core.mcp.MediaQoSSnapshot
import com.mumbo.core.mcp.MediaTransportType
import com.mumbo.core.network.JoinTokenResponse
import com.mumbo.core.network.LiveStreamTokenResponse
import com.twilio.audioswitch.AudioDevice
import io.livekit.android.AudioOptions
import io.livekit.android.ConnectOptions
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
import io.livekit.android.renderer.TextureViewRenderer
import io.livekit.android.room.Room
import io.livekit.android.room.participant.AudioTrackPublishOptions
import io.livekit.android.room.participant.ConnectionQuality
import io.livekit.android.room.participant.Participant
import io.livekit.android.room.participant.RemoteParticipant
import io.livekit.android.room.track.LocalVideoTrackOptions
import io.livekit.android.room.track.RemoteAudioTrack
import io.livekit.android.room.track.RemoteTrackPublication
import io.livekit.android.room.track.RemoteVideoTrack
import io.livekit.android.room.track.Track
import io.livekit.android.room.track.TrackPublication
import io.livekit.android.room.track.VideoCaptureParameter
import io.livekit.android.room.track.screencapture.ScreenCaptureParams
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.Job
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.cancel
import kotlinx.coroutines.coroutineScope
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

import kotlin.math.log10
import kotlin.math.sqrt

/**
 * Decoupled zero-uplink local microphone input level monitor interface.
 * Strictly isolated from LiveKit SFU publishing so Preferences can animate live
 * microphone levels while muted.
 */
interface LocalMicMonitor {
    fun start(onLevel: (level: Float, dbfs: Float) -> Unit)
    fun stop()
}

/**
 * Computes normalized meter level (`0f..1f`) and dBFS (`-60f..0f`) from 16-bit PCM samples.
 * Pure Kotlin helper safe for offline JVM unit tests.
 */
fun computeMicRmsLevelAndDbfs(pcm: ShortArray, count: Int): Pair<Float, Float> {
    if (pcm.isEmpty() || count <= 0) return 0f to -60f
    val safeCount = count.coerceAtMost(pcm.size)
    var sumSquares = 0.0
    for (i in 0 until safeCount) {
        val sample = pcm[i].toDouble() / 32768.0
        sumSquares += sample * sample
    }
    val rms = sqrt(sumSquares / safeCount.toDouble())
    val dbfs = if (rms <= 1e-6) {
        -60f
    } else {
        (20.0 * log10(rms)).toFloat().coerceIn(-60f, 0f)
    }
    val normalized = ((dbfs + 60f) / 60f).coerceIn(0f, 1f)
    return normalized to dbfs
}

private class AudioRecordLocalMicMonitor(
    private val context: Context,
) : LocalMicMonitor {
    private val monitorScope = CoroutineScope(SupervisorJob() + Dispatchers.IO)
    private var monitorJob: Job? = null

    @SuppressLint("MissingPermission")
    override fun start(onLevel: (level: Float, dbfs: Float) -> Unit) {
        if (monitorJob?.isActive == true) return
        val granted = ContextCompat.checkSelfPermission(
            context,
            Manifest.permission.RECORD_AUDIO,
        ) == PackageManager.PERMISSION_GRANTED
        if (!granted) {
            onLevel(0f, -60f)
            return
        }
        monitorJob = monitorScope.launch {
            val sampleRate = 16_000
            val channelConfig = AudioFormat.CHANNEL_IN_MONO
            val encoding = AudioFormat.ENCODING_PCM_16BIT
            val minBuf = AudioRecord.getMinBufferSize(sampleRate, channelConfig, encoding)
            if (minBuf <= 0) {
                onLevel(0f, -60f)
                return@launch
            }
            val bufferSize = maxOf(minBuf, 2048)
            var recorder: AudioRecord? = null
            try {
                val created = AudioRecord(
                    MediaRecorder.AudioSource.MIC,
                    sampleRate,
                    channelConfig,
                    encoding,
                    bufferSize,
                )
                if (created.state != AudioRecord.STATE_INITIALIZED) {
                    runCatching { created.release() }
                    onLevel(0f, -60f)
                    return@launch
                }
                recorder = created
                created.startRecording()
                val pcm = ShortArray(1024)
                while (isActive) {
                    val read = created.read(pcm, 0, pcm.size)
                    if (read > 0) {
                        val (level, dbfs) = computeMicRmsLevelAndDbfs(pcm, read)
                        onLevel(level, dbfs)
                    } else if (read < 0) {
                        break
                    }
                }
            } catch (cancel: CancellationException) {
                throw cancel
            } catch (_: SecurityException) {
                onLevel(0f, -60f)
            } catch (_: Throwable) {
                onLevel(0f, -60f)
            } finally {
                recorder?.let {
                    runCatching { it.stop() }
                    runCatching { it.release() }
                }
                onLevel(0f, -60f)
            }
        }
    }

    override fun stop() {
        monitorJob?.cancel()
        monitorJob = null
    }
}

/**
 * Track descriptor used for parallel initial remote subscription while keeping
 * video strictly gated behind explicit user opt-in.
 */
internal data class TrackSubscriptionTarget(
    val sid: String,
    val isAudio: Boolean,
)

/**
 * Subscribes all [targets] whose [TrackSubscriptionTarget.isAudio] is true or whose
 * [TrackSubscriptionTarget.sid] is explicitly listed in [requestedVideoTrackSids]
 * concurrently via [coroutineScope]. Video tracks not in [requestedVideoTrackSids]
 * remain unsubscribed. Individual track failures are isolated from siblings while
 * coroutine cancellation propagates.
 */
internal suspend fun subscribeRemoteTracksInParallel(
    targets: List<TrackSubscriptionTarget>,
    requestedVideoTrackSids: Set<String>,
    subscribe: suspend (TrackSubscriptionTarget) -> Unit,
) {
    val toSubscribe = targets.filter { target ->
        target.isAudio || target.sid in requestedVideoTrackSids
    }
    if (toSubscribe.isEmpty()) return
    coroutineScope {
        for (target in toSubscribe) {
            launch {
                try {
                    subscribe(target)
                } catch (cancel: CancellationException) {
                    throw cancel
                } catch (_: Throwable) {
                    // Isolate single-track subscription failures from sibling tracks.
                }
            }
        }
    }
}

/**
 * Executes asynchronous microphone publication under a generation guard so stale
 * channel switches never mutate state or surface spurious errors over a newer switch.
 * Returns sanitized failure message on non-cancellation error, or `null` on success/stale.
 */
internal suspend fun runGenerationGuardedMicPublish(
    isCurrentGeneration: () -> Boolean,
    publishMic: suspend () -> Unit,
    onSuccess: (micPublishMs: Double) -> Unit,
    onFailure: (micPublishMs: Double, sanitizedError: String) -> Unit,
    explicitSecretForRedaction: String? = null,
) {
    if (!isCurrentGeneration()) return
    val startNs = System.nanoTime()
    try {
        publishMic()
        val elapsedMs = ((System.nanoTime() - startNs).coerceAtLeast(0L)) / 1_000_000.0
        if (!isCurrentGeneration()) return
        onSuccess(elapsedMs)
    } catch (cancel: CancellationException) {
        throw cancel
    } catch (err: Throwable) {
        val elapsedMs = ((System.nanoTime() - startNs).coerceAtLeast(0L)) / 1_000_000.0
        if (!isCurrentGeneration()) return
        val safeMsg = ChannelSwitchStatus.sanitizeErrorMessage(
            err.message ?: "Microphone unavailable",
            explicitSecretForRedaction,
        )
        onFailure(elapsedMs, safeMsg)
    }
}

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
    private val localMicMonitor: LocalMicMonitor? = null,
) : VoiceTransport {

    @Volatile
    private var activeLocalMicMonitor: LocalMicMonitor? = null
    @Volatile
    private var isLocalMicMonitorRequested: Boolean = false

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
    private var activeVoiceNodeUrl: String? = null
    private var room: Room? = null
    private var audioHandler: AudioSwitchHandler? = null
    private var sharedAudioHandler: SharedAudioHandler? = null
    private val audioDeviceListener: (List<AudioDevice>, AudioDevice?) -> Unit = { devices, selected ->
        updateAudioDevices(devices, selected)
    }
    private val splitStreamManager = SplitNodeStreamRoomManager(
        roomFactory = LiveKitSplitStreamRoomFactory(appContext),
        onStateChange = { syncSplitStreamState() },
        onMediaChange = { syncSplitStreamState() },
    )
    private var primaryLiveVideoTracks: List<LiveVideoTrackInfo> = emptyList()
    private val splitRenderers: java.util.WeakHashMap<View, Boolean> = java.util.WeakHashMap()

    override val activeVoiceServerUrl: String?
        get() = activeVoiceNodeUrl

    override val activeStreamServerUrl: String?
        get() = splitStreamManager.activeUrl

    override val isStreamSplitActive: Boolean
        get() = splitStreamManager.isActive

    override suspend fun connectSplitStreamRoom(liveToken: LiveStreamTokenResponse) {
        splitStreamManager.setParentDeafened(_state.value.isDeafened)
        splitStreamManager.setPreferredScreenSharePreset(preferredScreenSharePreset)
        splitStreamManager.connect(liveToken)
    }

    override suspend fun disconnectSplitStreamRoom() {
        splitStreamManager.disconnectAndRelease()
        syncSplitStreamState()
    }
    private var keyProvider: BaseKeyProvider? = null
    private var activeE2EEConfig: E2EEConfig? = null
    private var activeE2EEKeyIndex: Int = 0
    private var eventJob: Job? = null
    private var qosJob: Job? = null
    private var microphoneUplink: MicrophoneUplink? = null
    private var micRevision = 0L
    private var micPublishJob: Job? = null
    private var activeChannelId: String = ""
    private var activeRoomName: String = ""
    private var lastConnectionQuality: MediaConnectionQuality = MediaConnectionQuality.UNKNOWN
    private var lastBytesSent: Long? = null
    private var lastBytesReceived: Long? = null
    private var lastStatsTimestampMs: Long? = null
    private var preferredScreenSharePreset: ScreenSharePreset = ScreenSharePreset.P1080_60
    private val requestedVideoTrackSids: MutableSet<String> = linkedSetOf()
    private val streamAudioOverrides: MutableMap<String, StreamAudioOverride> = linkedMapOf()
    private val initializedRenderers: java.util.WeakHashMap<TextureViewRenderer, Room> = java.util.WeakHashMap()
    private val videoStatsPrevBySid: MutableMap<String, Pair<Long, Long>> = linkedMapOf()
    @Volatile
    private var downlinkAudioRouting: DownlinkAudioRouting = DownlinkAudioRouting.DEFAULT_DIRECT
    @Volatile
    private var downlinkAudioEventListener: ((DownlinkAudioTransportEvent) -> Unit)? = null
    private var audioSubscriptionReconcileJob: Job? = null
    private val audioSubscriptionReconcileState = AudioSubscriptionReconcileState()
    private val participantAudioPreferences: MutableMap<String, ParticipantLocalAudioPref> =
        java.util.concurrent.ConcurrentHashMap()

    override fun applyDownlinkAudioRouting(
        routing: DownlinkAudioRouting,
        reconcileActiveRoom: Boolean,
    ) {
        val previous = downlinkAudioRouting
        downlinkAudioRouting = routing
        _state.update { it.copy(downlinkAudioStatus = routing.status) }
        if (!reconcileActiveRoom) return
        val activeRoom = room ?: return

        val needsReconcile = AudioMixSubscriptionRouter.needsSubscriptionReconciliation(previous, routing)
        if (!needsReconcile) {
            applyRemoteAudioVolume(activeRoom, deafened = _state.value.isDeafened)
            return
        }

        val shouldHoldMixMuted = AudioMixSubscriptionRouter.shouldHoldMixTrackMutedDuringReconciliation(
            previous = previous,
            next = routing,
        )
        reconcileAudioSubscriptions(
            targetRoom = activeRoom,
            routing = routing,
            holdMixTrackMuted = shouldHoldMixMuted,
        )
    }

    override fun setDownlinkAudioEventListener(listener: ((DownlinkAudioTransportEvent) -> Unit)?) {
        downlinkAudioEventListener = listener
    }

    override fun prepareLocalFoldUnsubscribe(identity: String, onComplete: () -> Unit) {
        val clean = identity.trim()
        val activeRoom = room
        if (clean.isEmpty() || activeRoom == null) {
            onComplete()
            return
        }
        activeRoom.remoteParticipants.values
            .filter { it.identity?.value == clean }
            .forEach { participant ->
                participant.audioTrackPublications.forEach { (pub, track) ->
                    if (!isStreamAudioPublication(participant, pub)) {
                        if (track is RemoteAudioTrack) {
                            runCatching { track.setVolume(0.0) }
                        }
                        val remotePub = pub as? RemoteTrackPublication
                        if (remotePub != null && remotePub.subscribed) {
                            runCatching { remotePub.setSubscribed(false) }
                        }
                    }
                }
            }
        onComplete()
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
        val activeRoom = room ?: return
        if (AudioMixSubscriptionRouter.shouldApplyLocalPlayoutUpdateOnVolumeMutation(
                participantIdentity = clean,
                routing = downlinkAudioRouting,
            )
        ) {
            applyRemoteAudioVolume(activeRoom, deafened = _state.value.isDeafened)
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
        room?.let { applyRemoteAudioVolume(it, deafened = _state.value.isDeafened) }
    }

    override suspend fun connect(joinToken: JoinTokenResponse) {
        val connectStartNs = System.nanoTime()
        switchGeneration += 1L
        val gen = switchGeneration
        micPublishJob?.cancel()
        micPublishJob = null
        audioSubscriptionReconcileJob?.cancel()
        audioSubscriptionReconcileJob = null
        audioSubscriptionReconcileState.reset()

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
            // Clear prior room's LiveStage tracking maps on warm switch.
            requestedVideoTrackSids.clear()
            streamAudioOverrides.clear()
            synchronized(initializedRenderers) {
                initializedRenderers.clear()
            }
            videoStatsPrevBySid.clear()
            detachAndDisconnectOldRoomAsync(
                oldRoom = existingRoom,
                oldEventJob = oldEventJob,
                oldQosJob = oldQosJob,
            )
        } else if (existingRoom != null || existingHandler != null) {
            teardownRoom(keepAudioHandler = false)
        }

        activeServerOrigin = nextOrigin
        activeVoiceNodeUrl = joinToken.url
        activeChannelId = joinToken.channelId
        activeRoomName = joinToken.roomName
        lastConnectionQuality = MediaConnectionQuality.UNKNOWN
        lastBytesSent = null
        lastBytesReceived = null
        lastStatsTimestampMs = null
        _state.update {
            it.copy(
                connectionState = VoiceConnectionState.Connecting(joinToken.roomName),
                liveVideoTracks = emptyList(),
                videoQoSByTrackSid = emptyMap(),
                micPublishError = null,
                switchStatus = ChannelSwitchStatus(
                    generation = gen,
                    targetChannelId = joinToken.channelId,
                    phase = ChannelSwitchPhase.CONNECTING_MEDIA,
                    progress = ChannelSwitchPhase.CONNECTING_MEDIA.defaultProgress,
                ),
            )
        }

        val audioPrepStartNs = System.nanoTime()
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
        val uplink = MicrophoneUplink(joinToken)
        val roomOptions = RoomOptions(
            e2eeOptions = e2eeOptions,
            audioTrackPublishDefaults = uplink.defaults,
            screenShareTrackCaptureDefaults = LocalVideoTrackOptions(
                isScreencast = true,
                captureParams = VideoCaptureParameter(
                    width = preferredScreenSharePreset.targetWidth,
                    height = preferredScreenSharePreset.targetHeight,
                    maxFps = preferredScreenSharePreset.targetFps,
                ),
            ),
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
            val audioPrepMs = elapsedMsSince(audioPrepStartNs)
            newRoom = createdRoom
            if (gen != switchGeneration) {
                detachAndDisconnectOldRoomAsync(createdRoom, oldEventJob = null, oldQosJob = null)
                return
            }
            room = createdRoom
            microphoneUplink = uplink
            registerChannelSwitchRpc(createdRoom)
            val launchedEventJob = ensureScope().launch {
                createdRoom.events.collect { event ->
                    handleRoomEvent(event, createdRoom)
                }
            }
            newEventJob = launchedEventJob
            eventJob = launchedEventJob

            // On-demand video: disable autoSubscribe so remote video tracks are NOT subscribed until
            // the user explicitly taps Watch (or enables opt-in autoWatchLiveStreams). Remote audio
            // tracks are auto-subscribed in parallel right below and in RoomEvent.TrackPublished.
            val roomConnectStartNs = System.nanoTime()
            createdRoom.connect(
                url = joinToken.url,
                token = joinToken.token,
                options = ConnectOptions(autoSubscribe = false),
            )
            val roomConnectMs = elapsedMsSince(roomConnectStartNs)
            if (gen != switchGeneration || room !== createdRoom) {
                detachAndDisconnectOldRoomAsync(createdRoom, launchedEventJob, oldQosJob = null)
                return
            }
            val audioSubStartNs = System.nanoTime()
            subscribeExistingRemoteAudioOnly(createdRoom)
            val audioSubscribeMs = elapsedMsSince(audioSubStartNs)
            if (gen != switchGeneration || room !== createdRoom) {
                detachAndDisconnectOldRoomAsync(createdRoom, launchedEventJob, oldQosJob = null)
                return
            }
            applyRemoteAudioVolume(createdRoom, deafened = _state.value.isDeafened)
            updateAudioDevices(switchHandler.availableAudioDevices, switchHandler.selectedAudioDevice)
            val timeToEnterMs = elapsedMsSince(connectStartNs)
            val entryTiming = JoinTimingDiagnostics(
                audioPrepMs = audioPrepMs,
                roomConnectMs = roomConnectMs,
                audioSubscribeMs = audioSubscribeMs,
                timeToEnterMs = timeToEnterMs,
            )
            _state.update {
                it.copy(
                    connectionState = VoiceConnectionState.Connected(joinToken.roomName),
                    e2eeEnabled = e2eeOptions != null,
                    screenSharePreset = preferredScreenSharePreset,
                    micPublishError = null,
                    switchStatus = ChannelSwitchStatus(
                        generation = gen,
                        targetChannelId = joinToken.channelId,
                        phase = ChannelSwitchPhase.READY,
                        progress = 1f,
                        timing = entryTiming,
                    ),
                )
            }
            rebuildParticipants(createdRoom)
            rebuildLiveVideoTracks(createdRoom)
            startQoSPolling(createdRoom)

            val shouldEnableMic = !_state.value.isMuted && !_state.value.isDeafened
            micPublishJob?.cancel()
            micPublishJob = ensureScope().launch {
                runGenerationGuardedMicPublish(
                    isCurrentGeneration = { gen == switchGeneration && room === createdRoom },
                    publishMic = {
                        val effectiveEnable = shouldEnableMic && !_state.value.isMuted && !_state.value.isDeafened
                        createdRoom.localParticipant.setMicrophoneEnabled(effectiveEnable)
                    },
                    onSuccess = { micPublishMs ->
                        val totalReadyMs = elapsedMsSince(connectStartNs)
                        _state.update { current ->
                            if (gen != switchGeneration || room !== createdRoom) return@update current
                            val updatedTiming = (current.switchStatus.timing ?: entryTiming).copy(
                                micPublishMs = micPublishMs,
                                totalReadyMs = totalReadyMs,
                            )
                            current.copy(
                                micPublishError = null,
                                switchStatus = current.switchStatus.copy(timing = updatedTiming),
                            )
                        }
                        rebuildParticipants(createdRoom)
                    },
                    onFailure = { micPublishMs, safeMsg ->
                        val totalReadyMs = elapsedMsSince(connectStartNs)
                        _state.update { current ->
                            if (gen != switchGeneration || room !== createdRoom) return@update current
                            val updatedTiming = (current.switchStatus.timing ?: entryTiming).copy(
                                micPublishMs = micPublishMs,
                                totalReadyMs = totalReadyMs,
                            )
                            current.copy(
                                isMuted = if (shouldEnableMic) true else current.isMuted,
                                micPublishError = safeMsg,
                                switchStatus = current.switchStatus.copy(timing = updatedTiming),
                            )
                        }
                        rebuildParticipants(createdRoom)
                    },
                    explicitSecretForRedaction = joinToken.token,
                )
            }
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
            downlinkAudioRouting = DownlinkAudioRouting.DEFAULT_DIRECT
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
                    liveVideoTracks = emptyList(),
                    videoQoSByTrackSid = emptyMap(),
                    participants = emptyList(),
                    downlinkAudioStatus = DownlinkAudioStatus.DEFAULT_DIRECT,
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
        stopLocalInputMonitorInternal()
        teardownRoom(keepAudioHandler = false)
        downlinkAudioRouting = DownlinkAudioRouting.DEFAULT_DIRECT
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
                liveVideoTracks = emptyList(),
                videoQoSByTrackSid = emptyMap(),
                participants = emptyList(),
                micPublishError = null,
                switchStatus = ChannelSwitchStatus(generation = nextGen),
                localInputMonitorLevel = 0f,
                localInputMonitorDbfs = -60f,
                downlinkAudioStatus = DownlinkAudioStatus.DEFAULT_DIRECT,
            )
        }
        downlinkAudioEventListener?.invoke(DownlinkAudioTransportEvent.RoomDisconnected)
    }

    override fun cancelChannelSwitch(generation: Long?) {
        if (generation != null && generation != switchGeneration) return
        switchGeneration += 1L
        val nextGen = switchGeneration
        micPublishJob?.cancel()
        micPublishJob = null
        audioSubscriptionReconcileJob?.cancel()
        audioSubscriptionReconcileJob = null
        audioSubscriptionReconcileState.reset()
        _state.update { current ->
            if (current.switchStatus.isActive) {
                current.copy(switchStatus = ChannelSwitchStatus(generation = nextGen))
            } else {
                current
            }
        }
    }

    override suspend fun setUserMuted(muted: Boolean) {
        val active = room
        val policy = microphoneUplink
        val state = _state.value
        if (muted || active == null || policy == null || !state.isMuted || state.isDeafened ||
            state.connectionState !is VoiceConnectionState.Connected ||
            voiceProcessingPipeline?.fallbackReason == VoiceFallbackReason.HIRES_OR_MUSIC_BYPASS
        ) return setMuted(muted)

        val local = active.localParticipant
        val pub = local.getTrackPublication(Track.Source.MICROPHONE)
        val track = pub?.track
        val bitrate = (pub?.options as? AudioTrackPublishOptions)?.audioBitrate
        if (pub?.source != Track.Source.MICROPHONE || !pub.muted || track == null || bitrate == null) {
            return setMuted(false)
        }
        val replacement = policy.replacementForMutedMic(pub.sid, bitrate, SystemClock.elapsedRealtime())
            ?: return setMuted(false)

        // LiveKit 2.32 only unmutes an existing publication. Apply a changed
        // limit on a manual unmute while the old microphone is still silent.
        // PTT, deafen, reconnect and the QoS loop never unpublish a track.
        local.unpublishTrack(track)
        policy.reset()
        val previous = local.audioTrackPublishDefaults
        local.audioTrackPublishDefaults = replacement
        try {
            setMuted(false)
            if (room === active && _state.value.connectionState is VoiceConnectionState.Connected) {
                val current = local.getTrackPublication(Track.Source.MICROPHONE)
                val bps = (current?.options as? AudioTrackPublishOptions)?.audioBitrate
                if (current?.source == Track.Source.MICROPHONE && bps != null) {
                    policy.published(current.sid, bps, SystemClock.elapsedRealtime())
                }
            }
        } finally {
            if (room === active) local.audioTrackPublishDefaults = previous
        }
    }

    override suspend fun setMuted(muted: Boolean) {
        val revision = ++micRevision
        microphoneUplink?.pause()
        val effectiveMuted = if (_state.value.isDeafened) true else muted
        _state.update {
            it.copy(
                isMuted = effectiveMuted,
                micPublishError = if (!effectiveMuted) null else it.micPublishError,
            )
        }
        val activeRoom = room
        if (activeRoom != null) {
            micPublishJob?.cancel()
            micPublishJob = null
            var success = false
            try {
                success = activeRoom.localParticipant.setMicrophoneEnabled(!effectiveMuted)
            } finally {
                // An unsuccessful fresh publish must stay visibly muted and retryable.
                if (!success && !effectiveMuted && revision == micRevision && room === activeRoom) {
                    _state.update { it.copy(isMuted = true, micPublishError = "Microphone publication failed") }
                }
            }
            if (revision == micRevision && room === activeRoom) rebuildParticipants(activeRoom)
        }
    }

    override suspend fun setDeafened(deafened: Boolean) {
        ++micRevision
        microphoneUplink?.pause()
        val nextMuted = if (deafened) true else _state.value.isMuted
        _state.update { it.copy(isDeafened = deafened, isMuted = nextMuted) }
        splitStreamManager.setParentDeafened(deafened)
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
    override suspend fun startScreenShare(
        permissionResultData: Intent,
        preset: ScreenSharePreset,
    ): Boolean {
        val activeRoom = room ?: return false
        VoiceForegroundService.screenShareGuard.requireCanStartCapture()
        preferredScreenSharePreset = preset
        return try {
            if (splitStreamManager.isConnected) {
                val started = splitStreamManager.startScreenShare(
                    permissionResultData = permissionResultData,
                    preset = preset,
                    onStop = {
                        VoiceForegroundService.screenShareGuard.reset()
                        _state.update { it.copy(isScreenSharing = false) }
                    },
                )
                if (!started) {
                    VoiceForegroundService.screenShareGuard.reset()
                    _state.update { it.copy(isScreenSharing = false) }
                    return false
                }
                VoiceForegroundService.screenShareGuard.onCaptureStarted()
                _state.update { it.copy(isScreenSharing = true, screenSharePreset = preset) }
                return true
            }
            val params = ScreenCaptureParams(
                mediaProjectionPermissionResultData = permissionResultData,
                notificationId = VoiceForegroundService.NOTIFICATION_ID,
                onStop = {
                    VoiceForegroundService.screenShareGuard.reset()
                    _state.update { it.copy(isScreenSharing = false) }
                },
            )
            activeRoom.localParticipant.setScreenShareEnabled(true, params)
            VoiceForegroundService.screenShareGuard.onCaptureStarted()
            _state.update { it.copy(isScreenSharing = true, screenSharePreset = preset) }
            true
        } catch (err: Throwable) {
            VoiceForegroundService.screenShareGuard.reset()
            _state.update { it.copy(isScreenSharing = false) }
            throw err
        }
    }

    override fun setPreferredScreenSharePreset(preset: ScreenSharePreset) {
        preferredScreenSharePreset = preset
        splitStreamManager.setPreferredScreenSharePreset(preset)
        _state.update { it.copy(screenSharePreset = preset) }
    }

    override fun setVideoTrackSubscribed(trackSid: String, subscribed: Boolean) {
        if (trackSid.isBlank()) return
        if (splitStreamManager.isActive) {
            splitStreamManager.setVideoTrackSubscribed(trackSid, subscribed)
            syncSplitStreamState()
            return
        }
        if (subscribed) {
            requestedVideoTrackSids.add(trackSid)
        } else {
            requestedVideoTrackSids.remove(trackSid)
            videoStatsPrevBySid.remove(trackSid)
        }
        val activeRoom = room ?: return
        activeRoom.remoteParticipants.values.forEach { participant ->
            participant.videoTrackPublications.forEach { (pub, _) ->
                if (pub is RemoteTrackPublication && pub.sid == trackSid) {
                    runCatching { pub.setSubscribed(subscribed) }
                }
            }
        }
        applyRemoteAudioVolume(activeRoom, deafened = _state.value.isDeafened)
        rebuildLiveVideoTracks(activeRoom)
    }

    override fun setStreamAudioVolume(trackSid: String, volume: Float) {
        if (trackSid.isBlank()) return
        if (splitStreamManager.isActive) {
            splitStreamManager.setStreamAudioVolume(trackSid, volume)
            return
        }
        val clamped = volume.coerceIn(StreamAudioOverride.MIN_VOLUME, StreamAudioOverride.MAX_VOLUME)
        val existing = streamAudioOverrides[trackSid] ?: StreamAudioOverride()
        streamAudioOverrides[trackSid] = existing.copy(volume = clamped)
        room?.let { applyRemoteAudioVolume(it, deafened = _state.value.isDeafened) }
    }

    override fun setStreamAudioMuted(trackSid: String, muted: Boolean) {
        if (trackSid.isBlank()) return
        if (splitStreamManager.isActive) {
            splitStreamManager.setStreamAudioMuted(trackSid, muted)
            return
        }
        val existing = streamAudioOverrides[trackSid] ?: StreamAudioOverride()
        streamAudioOverrides[trackSid] = existing.copy(isMuted = muted)
        room?.let { applyRemoteAudioVolume(it, deafened = _state.value.isDeafened) }
    }

    override fun createVideoRendererView(context: Context): View? {
        if (splitStreamManager.isConnected) {
            val view = splitStreamManager.createVideoRendererView(context)
            if (view != null) {
                synchronized(splitRenderers) {
                    splitRenderers[view] = true
                }
                return view
            }
        }
        val activeRoom = room ?: return null
        val renderer = TextureViewRenderer(context)
        return runCatching {
            activeRoom.initVideoRenderer(renderer)
            synchronized(initializedRenderers) {
                initializedRenderers[renderer] = activeRoom
            }
            renderer
        }.getOrElse {
            runCatching { renderer.release() }
            null
        }
    }

    override fun bindVideoRenderer(trackSid: String, rendererView: View): (() -> Unit)? {
        val isSplitOwned = synchronized(splitRenderers) { splitRenderers[rendererView] == true }
        if (isSplitOwned || splitStreamManager.isConnected) {
            val unbind = splitStreamManager.bindVideoRenderer(trackSid, rendererView)
            if (unbind != null) return unbind
        }
        val activeRoom = room ?: return null
        val renderer = rendererView as? TextureViewRenderer ?: return null
        val isInitializedForRoom = synchronized(initializedRenderers) {
            initializedRenderers[renderer] === activeRoom
        }
        if (!isInitializedForRoom) {
            runCatching {
                activeRoom.initVideoRenderer(renderer)
                synchronized(initializedRenderers) {
                    initializedRenderers[renderer] = activeRoom
                }
            }.onFailure { return null }
        }
        val videoTrack = findRemoteVideoTrack(activeRoom, trackSid) ?: return null
        runCatching { videoTrack.addRenderer(renderer) }.onFailure { return null }
        return {
            runCatching { videoTrack.removeRenderer(renderer) }
        }
    }

    override fun releaseVideoRendererView(rendererView: View) {
        val isSplitOwned = synchronized(splitRenderers) { splitRenderers.remove(rendererView) == true }
        if (isSplitOwned) {
            splitStreamManager.releaseVideoRendererView(rendererView)
            return
        }
        val renderer = rendererView as? TextureViewRenderer ?: return
        synchronized(initializedRenderers) {
            initializedRenderers.remove(renderer)
        }
        runCatching { renderer.release() }
    }

    override suspend fun stopScreenShare() {
        if (splitStreamManager.isScreenSharingOnSplitRoom) {
            splitStreamManager.stopScreenShare()
        }
        val activeRoom = room
        if (activeRoom != null) {
            runCatching { activeRoom.localParticipant.setScreenShareEnabled(false) }
        }
        VoiceForegroundService.screenShareGuard.reset()
        _state.update { it.copy(isScreenSharing = false) }
    }

    override val hasPendingE2EEConfig: Boolean
        get() = activeE2EEConfig != null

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

    override fun setLocalInputMonitorEnabled(enabled: Boolean) {
        isLocalMicMonitorRequested = enabled
        if (enabled) {
            val monitor = activeLocalMicMonitor
                ?: (localMicMonitor ?: AudioRecordLocalMicMonitor(appContext)).also {
                    activeLocalMicMonitor = it
                }
            monitor.start { level, dbfs ->
                val safeLevel = if (level.isFinite()) level.coerceIn(0f, 1f) else 0f
                val safeDbfs = if (dbfs.isFinite()) dbfs.coerceIn(-60f, 0f) else -60f
                _state.update {
                    it.copy(
                        localInputMonitorLevel = safeLevel,
                        localInputMonitorDbfs = safeDbfs,
                    )
                }
            }
        } else {
            stopLocalInputMonitorInternal()
        }
    }

    private fun stopLocalInputMonitorInternal() {
        isLocalMicMonitorRequested = false
        activeLocalMicMonitor?.stop()
        _state.update { it.copy(localInputMonitorLevel = 0f, localInputMonitorDbfs = -60f) }
    }

    override fun release() {
        switchGeneration += 1L
        stopLocalInputMonitorInternal()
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
                val primaryVideoQoS = collectVideoQoSSnapshots(targetRoom)
                val splitVideoQoS = if (splitStreamManager.isConnected) {
                    splitStreamManager.collectVideoQoS()
                } else {
                    emptyMap()
                }
                val mergedVideoQoS = if (splitVideoQoS.isEmpty()) {
                    primaryVideoQoS
                } else {
                    primaryVideoQoS + splitVideoQoS
                }
                if (room === targetRoom) {
                    val sanitized = snapshot?.let { ClientMcpBridge.sanitizeMediaQoS(it) }
                    _state.update { current ->
                        current.copy(
                            mediaQoS = sanitized ?: current.mediaQoS,
                            videoQoSByTrackSid = mergedVideoQoS,
                        )
                    }
                    if (sanitized != null) {
                        mediaQoSSink?.invoke(sanitized)
                    }
                }
                delay(QOS_POLL_INTERVAL_MS)
            }
        }
    }

    private suspend fun collectQoSSnapshot(targetRoom: Room): MediaQoSSnapshot? {
        val revision = micRevision
        val local = targetRoom.localParticipant
        val mic = local.getTrackPublication(Track.Source.MICROPHONE)
            ?.takeIf { it.source == Track.Source.MICROPHONE }
        val localAudioTrack: Track? = mic?.track ?: local.audioTrackPublications
            .firstOrNull { (_, track) -> track != null }?.second
        val remoteAudioTrack: Track? = targetRoom.remoteParticipants.values
            .asSequence()
            .flatMap { it.audioTrackPublications.asSequence() }
            .firstOrNull { (_, track) -> track != null }?.second

        val track = localAudioTrack ?: remoteAudioTrack ?: return null
        val report = runCatching { track.getRTCStats() }.getOrNull()
        if (targetRoom !== room) return null
        val bitrate = (mic?.options as? AudioTrackPublishOptions)?.audioBitrate
        val state = _state.value
        if (revision == micRevision && mic != null && bitrate != null && !mic.muted &&
            mic.track === track && local.getTrackPublication(Track.Source.MICROPHONE) === mic &&
            state.connectionState is VoiceConnectionState.Connected && !state.isMuted && !state.isDeafened
        ) {
            if (voiceProcessingPipeline?.fallbackReason == VoiceFallbackReason.HIRES_OR_MUSIC_BYPASS) {
                microphoneUplink?.reset()
            } else {
                microphoneUplink?.observe(mic.sid, bitrate, report, SystemClock.elapsedRealtime())
            }
        }
        if (report == null) return null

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
        audioSubscriptionReconcileJob?.cancel()
        audioSubscriptionReconcileJob = null
        audioSubscriptionReconcileState.reset()
        microphoneUplink = null
        micPublishJob?.cancel()
        micPublishJob = null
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
            splitStreamManager.disconnectAndRelease()
            sharedAudioHandler?.forceStop()
            sharedAudioHandler = null
            audioHandler?.unregisterAudioDeviceChangeListener(audioDeviceListener)
            audioHandler = null
            activeServerOrigin = null
            activeVoiceNodeUrl = null
        }
        primaryLiveVideoTracks = emptyList()
        synchronized(splitRenderers) {
            splitRenderers.clear()
        }
        keyProvider = null
        activeE2EEConfig?.zeroize()
        activeE2EEConfig = null
        activeE2EEKeyIndex = 0
        lastConnectionQuality = MediaConnectionQuality.UNKNOWN
        lastBytesSent = null
        lastBytesReceived = null
        lastStatsTimestampMs = null
        requestedVideoTrackSids.clear()
        streamAudioOverrides.clear()
        synchronized(initializedRenderers) {
            initializedRenderers.clear()
        }
        videoStatsPrevBySid.clear()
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
                ++micRevision
                microphoneUplink?.reset()
                _state.update {
                    it.copy(connectionState = VoiceConnectionState.Connecting(activeRoomName))
                }
            }

            is RoomEvent.Reconnected -> {
                _state.update {
                    it.copy(connectionState = VoiceConnectionState.Connected(activeRoomName))
                }
                val currentRouting = downlinkAudioRouting
                reconcileAudioSubscriptions(
                    targetRoom = sourceRoom,
                    routing = currentRouting,
                    holdMixTrackMuted = currentRouting.muteMixTrackPlayout,
                )
                rebuildParticipants(sourceRoom)
            }

            is RoomEvent.FailedToConnect -> {
                audioSubscriptionReconcileJob?.cancel()
                audioSubscriptionReconcileJob = null
                audioSubscriptionReconcileState.reset()
                keyProvider = null
                activeE2EEConfig?.zeroize()
                activeE2EEConfig = null
                activeE2EEKeyIndex = 0
                val safeMsg = ChannelSwitchStatus.sanitizeErrorMessage(
                    event.error.message ?: "Failed to connect",
                )
                _state.update {
                    it.copy(
                        connectionState = VoiceConnectionState.Failed(safeMsg),
                        isScreenSharing = false,
                        isRecording = false,
                        e2eeEnabled = false,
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
                audioSubscriptionReconcileJob?.cancel()
                audioSubscriptionReconcileJob = null
                audioSubscriptionReconcileState.reset()
                splitStreamManager.disconnectAndRelease()
                microphoneUplink?.reset()
                micPublishJob?.cancel()
                micPublishJob = null
                val message = event.error?.message?.let { ChannelSwitchStatus.sanitizeErrorMessage(it) }
                val nextState = if (!message.isNullOrBlank()) {
                    VoiceConnectionState.Failed(message)
                } else {
                    VoiceConnectionState.Disconnected
                }
                activeChannelId = ""
                activeRoomName = ""
                activeVoiceNodeUrl = null
                primaryLiveVideoTracks = emptyList()
                VoiceForegroundService.screenShareGuard.reset()
                stopLocalInputMonitorInternal()
                keyProvider = null
                activeE2EEConfig?.zeroize()
                activeE2EEConfig = null
                activeE2EEKeyIndex = 0
                requestedVideoTrackSids.clear()
                streamAudioOverrides.clear()
                videoStatsPrevBySid.clear()
                downlinkAudioRouting = DownlinkAudioRouting.DEFAULT_DIRECT
                mediaQoSSink?.invoke(null)
                _state.update {
                    it.copy(
                        connectionState = nextState,
                        isScreenSharing = false,
                        isRecording = false,
                        e2eeEnabled = false,
                        mediaQoS = null,
                        liveVideoTracks = emptyList(),
                        videoQoSByTrackSid = emptyMap(),
                        participants = emptyList(),
                        micPublishError = null,
                        switchStatus = ChannelSwitchStatus(generation = switchGeneration),
                        splitStreamState = SplitStreamRoomState.DISCONNECTED,
                        localInputMonitorLevel = 0f,
                        localInputMonitorDbfs = -60f,
                        downlinkAudioStatus = DownlinkAudioStatus.DEFAULT_DIRECT,
                    )
                }
                downlinkAudioEventListener?.invoke(DownlinkAudioTransportEvent.RoomDisconnected)
            }

            is RoomEvent.RecordingStatusChanged -> {
                _state.update { it.copy(isRecording = event.room.isRecording) }
            }

            is RoomEvent.ConnectionQualityChanged -> {
                if (event.participant === sourceRoom.localParticipant) {
                    lastConnectionQuality = mapConnectionQuality(event.quality)
                }
            }

            is RoomEvent.TrackPublished -> {
                val publication = event.publication as? RemoteTrackPublication
                val remoteParticipant = event.participant as? RemoteParticipant
                val remoteId = event.participant.identity?.value
                if (publication != null && remoteParticipant != null) {
                    if (publication.kind == Track.Kind.AUDIO) {
                        val isStreamAudio = isStreamAudioPublication(remoteParticipant, publication)
                        val shouldSubscribe = AudioMixSubscriptionRouter.shouldSubscribeAudioPublication(
                            participantIdentity = remoteId,
                            publicationName = publication.name,
                            sourceKind = mapTrackSource(publication.source),
                            isStreamAudio = isStreamAudio,
                            routing = downlinkAudioRouting,
                        )
                        if (shouldSubscribe) {
                            runCatching { publication.setSubscribed(true) }
                        }
                    } else if (publication.kind == Track.Kind.VIDEO) {
                        // Keep remote video unsubscribed unless explicitly requested by user Watch action.
                        if (!isActiveMixerParticipant(remoteId) && publication.sid in requestedVideoTrackSids) {
                            runCatching { publication.setSubscribed(true) }
                        }
                    }
                }
                if (!isActiveMixerParticipant(remoteId)) {
                    rebuildParticipants(sourceRoom)
                    rebuildLiveVideoTracks(sourceRoom)
                }
            }

            is RoomEvent.TrackSubscribed -> {
                val track = event.track
                val participant = event.participant
                val remoteId = participant.identity?.value
                val pub = event.publication
                val remotePub = pub as? RemoteTrackPublication
                if (track is RemoteAudioTrack) {
                    val routing = downlinkAudioRouting
                    val isStreamAudio = isStreamAudioPublication(participant, pub)
                    val shouldSubscribe = AudioMixSubscriptionRouter.shouldSubscribeAudioPublication(
                        participantIdentity = remoteId,
                        publicationName = pub.name,
                        sourceKind = mapTrackSource(pub.source),
                        isStreamAudio = isStreamAudio,
                        routing = routing,
                    )
                    if (!shouldSubscribe) {
                        // Gate raced subscriptions immediately to prevent double audio.
                        runCatching { track.setVolume(0.0) }
                        remotePub?.let { runCatching { it.setSubscribed(false) } }
                        return
                    }
                    applyRemoteAudioVolume(sourceRoom, deafened = _state.value.isDeafened)
                    if (isActiveMixerParticipant(remoteId)) {
                        if (pub.name.isNotEmpty() && pub.name == routing.mixTrackName) {
                            downlinkAudioEventListener?.invoke(
                                DownlinkAudioTransportEvent.MixTrackSubscribed(pub.name),
                            )
                        }
                        return
                    }
                    if (!isStreamAudio && !remoteId.isNullOrEmpty()) {
                        downlinkAudioEventListener?.invoke(
                            DownlinkAudioTransportEvent.RawTrackSubscribed(remoteId),
                        )
                    }
                }
                if (!isActiveMixerParticipant(remoteId)) {
                    rebuildParticipants(sourceRoom)
                    rebuildLiveVideoTracks(sourceRoom)
                }
            }

            is RoomEvent.TrackUnpublished -> {
                val pub = event.publication
                val remoteParticipant = event.participant as? RemoteParticipant
                val remoteId = event.participant.identity?.value
                requestedVideoTrackSids.remove(pub.sid)
                streamAudioOverrides.remove(pub.sid)
                videoStatsPrevBySid.remove(pub.sid)
                if (pub.kind == Track.Kind.AUDIO && remoteParticipant != null) {
                    val hasReplacement = hasSubscribedSameNameReplacement(remoteParticipant, pub)
                    val shouldEmit = AudioMixSubscriptionRouter.shouldEmitTrackUnsubscribedEvent(
                        isUnpublish = true,
                        isCurrentlySubscribed = false,
                        hasSubscribedReplacementTrack = hasReplacement,
                    )
                    if (shouldEmit) {
                        val routing = downlinkAudioRouting
                        if (isActiveMixerParticipant(remoteId)) {
                            if (pub.name.isNotEmpty() && pub.name == routing.mixTrackName) {
                                downlinkAudioEventListener?.invoke(
                                    DownlinkAudioTransportEvent.MixTrackUnsubscribed(pub.name),
                                )
                            }
                        } else if (!isStreamAudioPublication(remoteParticipant, pub) && !remoteId.isNullOrEmpty()) {
                            downlinkAudioEventListener?.invoke(
                                DownlinkAudioTransportEvent.RawTrackUnsubscribed(remoteId),
                            )
                        }
                    }
                }
                if (!isActiveMixerParticipant(remoteId)) {
                    rebuildParticipants(sourceRoom)
                    rebuildLiveVideoTracks(sourceRoom)
                }
            }

            is RoomEvent.TrackUnsubscribed -> {
                val pub = event.publications
                val participant = event.participant
                val remoteId = participant.identity?.value
                videoStatsPrevBySid.remove(pub.sid)
                if (pub.kind == Track.Kind.AUDIO) {
                    val isCurrentlySubscribed = (pub as? RemoteTrackPublication)?.subscribed == true
                    val hasReplacement = hasSubscribedSameNameReplacement(participant, pub)
                    val shouldEmit = AudioMixSubscriptionRouter.shouldEmitTrackUnsubscribedEvent(
                        isUnpublish = false,
                        isCurrentlySubscribed = isCurrentlySubscribed,
                        hasSubscribedReplacementTrack = hasReplacement,
                    )
                    if (shouldEmit) {
                        val routing = downlinkAudioRouting
                        if (isActiveMixerParticipant(remoteId)) {
                            if (pub.name.isNotEmpty() && pub.name == routing.mixTrackName) {
                                downlinkAudioEventListener?.invoke(
                                    DownlinkAudioTransportEvent.MixTrackUnsubscribed(pub.name),
                                )
                            }
                        } else if (!isStreamAudioPublication(participant, pub) && !remoteId.isNullOrEmpty()) {
                            downlinkAudioEventListener?.invoke(
                                DownlinkAudioTransportEvent.RawTrackUnsubscribed(remoteId),
                            )
                        }
                    }
                }
                if (!isActiveMixerParticipant(remoteId)) {
                    rebuildParticipants(sourceRoom)
                    rebuildLiveVideoTracks(sourceRoom)
                }
            }

            is RoomEvent.ParticipantConnected -> {
                val remoteId = event.participant.identity?.value
                if (!isActiveMixerParticipant(remoteId)) {
                    if (!remoteId.isNullOrEmpty()) {
                        downlinkAudioEventListener?.invoke(
                            DownlinkAudioTransportEvent.RemoteParticipantJoined(remoteId),
                        )
                    }
                    rebuildParticipants(sourceRoom)
                    rebuildLiveVideoTracks(sourceRoom)
                }
            }

            is RoomEvent.ParticipantDisconnected -> {
                val remoteId = event.participant.identity?.value
                if (isActiveMixerParticipant(remoteId)) {
                    if (!remoteId.isNullOrEmpty()) {
                        downlinkAudioEventListener?.invoke(
                            DownlinkAudioTransportEvent.MixerParticipantLeft(remoteId),
                        )
                    }
                } else {
                    if (!remoteId.isNullOrEmpty()) {
                        downlinkAudioEventListener?.invoke(
                            DownlinkAudioTransportEvent.RemoteParticipantLeft(remoteId),
                        )
                    }
                    rebuildParticipants(sourceRoom)
                    rebuildLiveVideoTracks(sourceRoom)
                }
            }

            is RoomEvent.ActiveSpeakersChanged,
            is RoomEvent.ParticipantNameChanged,
            is RoomEvent.TrackMuted,
            is RoomEvent.TrackUnmuted,
            -> {
                rebuildParticipants(sourceRoom)
                rebuildLiveVideoTracks(sourceRoom)
            }

            else -> Unit
        }
    }

    private fun isActiveMixerParticipant(identity: String?): Boolean =
        AudioMixSubscriptionRouter.isMixerServiceParticipant(
            identity = identity,
            mixerIdentity = downlinkAudioRouting.mixerIdentity,
        )

    private fun mapTrackSource(source: Track.Source): AudioMixTrackSourceKind = when (source) {
        Track.Source.MICROPHONE -> AudioMixTrackSourceKind.MICROPHONE
        Track.Source.SCREEN_SHARE_AUDIO -> AudioMixTrackSourceKind.SCREEN_SHARE_AUDIO
        Track.Source.UNKNOWN -> AudioMixTrackSourceKind.UNKNOWN
        else -> AudioMixTrackSourceKind.OTHER
    }

    private fun isWhipParticipant(identity: String?): Boolean {
        if (identity.isNullOrBlank()) return false
        val lower = identity.lowercase(Locale.US)
        return lower.startsWith("whip-") || lower.contains("ingress")
    }

    private fun isStreamAudioPublication(
        participant: Participant,
        pub: TrackPublication,
    ): Boolean {
        val remoteId = participant.identity?.value
        val videoSids = participant.videoTrackPublications.map { it.first.sid }.toSet()
        return AudioMixSubscriptionRouter.isStreamAudioPublication(
            participantIdentity = remoteId,
            sourceKind = mapTrackSource(pub.source),
            hasStreamAudioOverride = pub.sid in streamAudioOverrides,
            hasWatchedVideoStreamOverride = videoSids.any { it in streamAudioOverrides || it in requestedVideoTrackSids },
            isWhipParticipant = isWhipParticipant(remoteId),
            mixerIdentity = downlinkAudioRouting.mixerIdentity,
        )
    }

    private fun hasSubscribedSameNameReplacement(
        participant: Participant,
        targetPub: TrackPublication,
    ): Boolean {
        if (targetPub.name.isEmpty()) return false
        return participant.audioTrackPublications.any { (otherPub, _) ->
            otherPub.sid != targetPub.sid &&
                otherPub.name == targetPub.name &&
                (otherPub as? RemoteTrackPublication)?.subscribed == true
        }
    }

    private fun reconcileAudioSubscriptions(
        targetRoom: Room,
        routing: DownlinkAudioRouting,
        holdMixTrackMuted: Boolean,
    ) {
        audioSubscriptionReconcileJob?.cancel()
        audioSubscriptionReconcileJob = null

        // Synchronously pre-mute any currently-subscribed audio track that is no longer desired
        // so old raw tracks go silent before async unsubscribe completes (prevents double audio).
        for (participant in targetRoom.remoteParticipants.values) {
            val remoteId = participant.identity?.value
            for ((pub, track) in participant.audioTrackPublications) {
                val remotePub = pub as? RemoteTrackPublication ?: continue
                val isStream = isStreamAudioPublication(participant, pub)
                if (AudioMixSubscriptionRouter.shouldPreMuteBeforeUnsubscribe(
                        participantIdentity = remoteId,
                        publicationName = pub.name,
                        sourceKind = mapTrackSource(pub.source),
                        isStreamAudio = isStream,
                        isCurrentlySubscribed = remotePub.subscribed,
                        routing = routing,
                    )
                ) {
                    if (track is RemoteAudioTrack) {
                        runCatching { track.setVolume(0.0) }
                    }
                }
            }
        }

        val token = audioSubscriptionReconcileState.beginReconciliation(holdMixTrackMuted)
        // Apply immediately so mumbo-mix:<self> remains muted while non-split raw tracks unsubscribe.
        applyRemoteAudioVolume(targetRoom, deafened = _state.value.isDeafened)

        audioSubscriptionReconcileJob = ensureScope().launch {
            try {
                if (room !== targetRoom) return@launch
                // Pass 1: unsubscribe undesired tracks FIRST.
                for (participant in targetRoom.remoteParticipants.values) {
                    val remoteId = participant.identity?.value
                    for ((pub, track) in participant.audioTrackPublications) {
                        val remotePub = pub as? RemoteTrackPublication ?: continue
                        val isStream = isStreamAudioPublication(participant, pub)
                        val shouldSub = AudioMixSubscriptionRouter.shouldSubscribeAudioPublication(
                            participantIdentity = remoteId,
                            publicationName = pub.name,
                            sourceKind = mapTrackSource(pub.source),
                            isStreamAudio = isStream,
                            routing = routing,
                        )
                        if (!shouldSub && remotePub.subscribed) {
                            if (track is RemoteAudioTrack) {
                                runCatching { track.setVolume(0.0) }
                            }
                            runCatching { remotePub.setSubscribed(false) }
                        }
                    }
                }
                if (room !== targetRoom) return@launch
                // Pass 2: subscribe newly desired tracks NEXT.
                for (participant in targetRoom.remoteParticipants.values) {
                    val remoteId = participant.identity?.value
                    for ((pub, _) in participant.audioTrackPublications) {
                        val remotePub = pub as? RemoteTrackPublication ?: continue
                        val isStream = isStreamAudioPublication(participant, pub)
                        val shouldSub = AudioMixSubscriptionRouter.shouldSubscribeAudioPublication(
                            participantIdentity = remoteId,
                            publicationName = pub.name,
                            sourceKind = mapTrackSource(pub.source),
                            isStreamAudio = isStream,
                            routing = routing,
                        )
                        if (shouldSub) {
                            if (!remotePub.subscribed) {
                                runCatching { remotePub.setSubscribed(true) }
                            } else if (
                                remotePub.track != null &&
                                (routing.muteMixTrackPlayout || !routing.status.isMixerHealthy) &&
                                AudioMixSubscriptionRouter.isMixerServiceParticipant(
                                    identity = remoteId,
                                    mixerIdentity = routing.mixerIdentity,
                                ) &&
                                pub.name.isNotEmpty() &&
                                pub.name == routing.mixTrackName
                            ) {
                                // Fast Mixed -> Direct -> Mixed switch where the mix track is still
                                // subscribed: re-emit so the coordinator completes switch-over without
                                // waiting for the 3 s grace timeout.
                                downlinkAudioEventListener?.invoke(
                                    DownlinkAudioTransportEvent.MixTrackSubscribed(pub.name),
                                )
                            }
                        }
                    }
                }
            } finally {
                audioSubscriptionReconcileState.finishReconciliation(token)
                if (room === targetRoom) {
                    applyRemoteAudioVolume(targetRoom, deafened = _state.value.isDeafened)
                }
            }
        }
    }

    private suspend fun subscribeExistingRemoteAudioOnly(targetRoom: Room) {
        val videoAllowlist = requestedVideoTrackSids.toSet()
        val routing = downlinkAudioRouting
        val publicationsBySid = linkedMapOf<String, RemoteTrackPublication>()
        val targets = mutableListOf<TrackSubscriptionTarget>()
        for (participant in targetRoom.remoteParticipants.values) {
            val remoteId = participant.identity?.value
            for ((pub, track) in participant.audioTrackPublications) {
                if (pub is RemoteTrackPublication) {
                    val isStream = isStreamAudioPublication(participant, pub)
                    val shouldSub = AudioMixSubscriptionRouter.shouldSubscribeAudioPublication(
                        participantIdentity = remoteId,
                        publicationName = pub.name,
                        sourceKind = mapTrackSource(pub.source),
                        isStreamAudio = isStream,
                        routing = routing,
                    )
                    if (shouldSub) {
                        publicationsBySid[pub.sid] = pub
                        targets.add(TrackSubscriptionTarget(sid = pub.sid, isAudio = true))
                    } else if (pub.subscribed) {
                        if (track is RemoteAudioTrack) {
                            runCatching { track.setVolume(0.0) }
                        }
                        runCatching { pub.setSubscribed(false) }
                    }
                }
            }
            if (!isActiveMixerParticipant(remoteId)) {
                for ((pub, _) in participant.videoTrackPublications) {
                    if (pub is RemoteTrackPublication) {
                        publicationsBySid[pub.sid] = pub
                        targets.add(TrackSubscriptionTarget(sid = pub.sid, isAudio = false))
                    }
                }
            }
        }
        subscribeRemoteTracksInParallel(
            targets = targets,
            requestedVideoTrackSids = videoAllowlist,
        ) { target ->
            publicationsBySid[target.sid]?.setSubscribed(true)
        }
    }

    private fun applyRemoteAudioVolume(targetRoom: Room, deafened: Boolean) {
        val routing = downlinkAudioRouting
        val holdMixMuted = audioSubscriptionReconcileState.holdMixTrackMuted
        targetRoom.remoteParticipants.values.forEach { participant ->
            val remoteId = participant.identity?.value
            val videoSids = participant.videoTrackPublications.map { it.first.sid }.toSet()
            participant.audioTrackPublications.forEach { (pub, track) ->
                if (track is RemoteAudioTrack) {
                    val isStreamAudio = isStreamAudioPublication(participant, pub)
                    when (val route = AudioMixSubscriptionRouter.volumeRoute(remoteId, isStreamAudio, routing)) {
                        AudioMixVolumeRoute.StreamAudio -> {
                            val volume = if (deafened) {
                                0.0
                            } else {
                                val override = streamAudioOverrides[pub.sid]
                                    ?: videoSids.firstNotNullOfOrNull { streamAudioOverrides[it] }
                                    ?: StreamAudioOverride()
                                override.effectiveVolume.toDouble()
                            }
                            track.setVolume(volume)
                        }

                        is AudioMixVolumeRoute.ServerMixTrack -> {
                            val volume = AudioMixSubscriptionRouter.resolvedMixTrackVolume(
                                isDeafened = deafened,
                                mutedForTransition = route.mutedForTransition || holdMixMuted,
                            )
                            track.setVolume(volume)
                        }

                        is AudioMixVolumeRoute.LocalTrack -> {
                            val pref = remoteId?.let { participantAudioPreferences[it] }
                                ?: ParticipantLocalAudioPref()
                            val volume = AudioMixSubscriptionRouter.resolvedLocalTrackVolume(
                                isDeafened = deafened,
                                mutedForFold = route.mutedForFold,
                                isLocallyMuted = pref.isLocallyMuted,
                                volume = pref.volume,
                            )
                            track.setVolume(volume)
                        }

                        AudioMixVolumeRoute.ServerManagedDoNotTouch -> {
                            // Server applies per-speaker volume/mute inside mumbo-mix:<self>; do NOT touch track volume.
                        }
                    }
                }
            }
        }
    }

    private fun findRemoteVideoTrack(targetRoom: Room, trackSid: String): RemoteVideoTrack? {
        targetRoom.remoteParticipants.values.forEach { participant ->
            participant.videoTrackPublications.forEach { (pub, track) ->
                if (pub.sid == trackSid && track is RemoteVideoTrack) {
                    return track
                }
            }
        }
        return null
    }

    private fun rebuildLiveVideoTracks(targetRoom: Room) {
        if (room !== targetRoom) return
        val tracks = mutableListOf<LiveVideoTrackInfo>()
        targetRoom.remoteParticipants.values.forEach { participant ->
            val identity = participant.identity?.value ?: return@forEach
            if (isActiveMixerParticipant(identity)) return@forEach
            val screenAudioPub = participant.audioTrackPublications.firstOrNull { (pub, _) ->
                pub.source == Track.Source.SCREEN_SHARE_AUDIO
            }?.first
            participant.videoTrackPublications.forEach { (pub, track) ->
                val remotePub = pub as? RemoteTrackPublication
                val sourceName = when (pub.source) {
                    Track.Source.SCREEN_SHARE -> "screen_share"
                    Track.Source.CAMERA -> "camera"
                    else -> if (identity.startsWith("whip-") || identity.contains("ingress")) "whip" else "screen_share"
                }
                val isSubscribed = remotePub?.subscribed == true && track is RemoteVideoTrack
                val dims = pub.dimensions
                tracks.add(
                    LiveVideoTrackInfo(
                        trackSid = pub.sid,
                        participantIdentity = identity,
                        source = sourceName,
                        isSubscribed = isSubscribed,
                        isMuted = pub.muted,
                        width = dims?.width?.takeIf { it > 0 },
                        height = dims?.height?.takeIf { it > 0 },
                        hasAudio = screenAudioPub != null,
                        audioTrackSid = screenAudioPub?.sid,
                    ),
                )
            }
        }
        primaryLiveVideoTracks = tracks
        val mergedTracks = if (splitStreamManager.isActive) {
            (tracks + splitStreamManager.remoteVideoTracks).distinctBy { it.trackSid }
        } else {
            tracks
        }
        _state.update {
            it.copy(
                liveVideoTracks = mergedTracks,
                splitStreamState = splitStreamManager.state.value,
            )
        }
    }

    private fun syncSplitStreamState() {
        val splitState = splitStreamManager.state.value
        val mergedTracks = if (splitStreamManager.isActive) {
            (primaryLiveVideoTracks + splitStreamManager.remoteVideoTracks).distinctBy { it.trackSid }
        } else {
            primaryLiveVideoTracks
        }
        val primaryScreenShareActive = room?.localParticipant
            ?.getTrackPublication(Track.Source.SCREEN_SHARE)
            ?.let { !it.muted } == true
        val splitLostScreenShare = !splitStreamManager.isScreenSharingOnSplitRoom &&
            splitState.status != SplitStreamStatus.CONNECTED &&
            !primaryScreenShareActive
        val shouldResetScreenShare = splitLostScreenShare &&
            (splitState.status == SplitStreamStatus.FAILED || splitState.status == SplitStreamStatus.DISCONNECTED)
        if (shouldResetScreenShare) {
            VoiceForegroundService.screenShareGuard.reset()
        }
        _state.update { current ->
            current.copy(
                liveVideoTracks = mergedTracks,
                splitStreamState = splitState,
                isScreenSharing = if (shouldResetScreenShare) {
                    false
                } else {
                    current.isScreenSharing
                },
            )
        }
    }

    private suspend fun collectVideoQoSSnapshots(targetRoom: Room): Map<String, VideoQoSSnapshot> {
        val result = linkedMapOf<String, VideoQoSSnapshot>()
        val nowMs = System.currentTimeMillis()
        for (participant in targetRoom.remoteParticipants.values) {
            for ((pub, track) in participant.videoTrackPublications) {
                val remoteVideo = track as? RemoteVideoTrack ?: continue
                val report = runCatching { remoteVideo.getRTCStats() }.getOrNull() ?: continue
                var width = pub.dimensions?.width?.takeIf { it > 0 }
                var height = pub.dimensions?.height?.takeIf { it > 0 }
                var fps: Int? = null
                var jitterMs: Double? = null
                var rttMs: Double? = null
                var lostSum = 0.0
                var totalSum = 0.0
                var bytesRecv: Long? = null
                var codec: String? = null
                var layer: String? = null

                for (stats in report.statsMap.values) {
                    val members = stats.members
                    when (stats.type) {
                        "inbound-rtp" -> {
                            (members["frameWidth"] as? Number)?.toInt()?.takeIf { it > 0 }?.let { width = it }
                            (members["frameHeight"] as? Number)?.toInt()?.takeIf { it > 0 }?.let { height = it }
                            (members["framesPerSecond"] as? Number)?.toDouble()?.let { fps = it.toInt() }
                            (members["jitter"] as? Number)?.toDouble()?.takeIf { it >= 0.0 }?.let { jitterMs = it * 1000.0 }
                            val lost = (members["packetsLost"] as? Number)?.toDouble() ?: 0.0
                            val recv = (members["packetsReceived"] as? Number)?.toDouble() ?: 0.0
                            lostSum += lost.coerceAtLeast(0.0)
                            totalSum += (recv + lost).coerceAtLeast(0.0)
                            (members["bytesReceived"] as? Number)?.toLong()?.let { bytesRecv = it }
                            (members["rid"] as? String)?.takeIf { it.isNotBlank() }?.let { layer = it }
                        }

                        "candidate-pair" -> {
                            val selected = (members["selected"] as? Boolean) == true ||
                                members["state"] == "succeeded"
                            if (selected) {
                                // Strictly omit candidate IPs, ports, and TURN URLs.
                                (members["currentRoundTripTime"] as? Number)?.toDouble()
                                    ?.takeIf { it >= 0.0 }
                                    ?.let { rttMs = it * 1000.0 }
                            }
                        }

                        "codec" -> {
                            val mime = members["mimeType"] as? String
                            if (!mime.isNullOrBlank() && mime.startsWith("video/", ignoreCase = true)) {
                                codec = mime.substringAfter('/').uppercase(Locale.US)
                            }
                        }
                    }
                }

                var bitrateKbps: Double? = null
                val currentBytesRecv = bytesRecv
                if (currentBytesRecv != null) {
                    val prev = videoStatsPrevBySid[pub.sid]
                    if (prev != null && nowMs > prev.first && currentBytesRecv >= prev.second) {
                        val deltaSec = (nowMs - prev.first) / 1000.0
                        bitrateKbps = ((currentBytesRecv - prev.second) * 8.0) / 1000.0 / deltaSec
                    }
                    videoStatsPrevBySid[pub.sid] = nowMs to currentBytesRecv
                }

                val lossRatio = if (totalSum > 0.0) (lostSum / totalSum).coerceIn(0.0, 1.0) else null
                result[pub.sid] = VideoQoSSnapshot(
                    width = width,
                    height = height,
                    fps = fps,
                    bitrateKbps = bitrateKbps,
                    packetLossRatio = lossRatio,
                    jitterMs = jitterMs,
                    rttMs = rttMs,
                    codec = codec,
                    layer = layer,
                )
            }
        }
        return result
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
            if (remoteId.isBlank() || isActiveMixerParticipant(remoteId)) return@forEach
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

        private fun elapsedMsSince(startNs: Long): Double =
            ((System.nanoTime() - startNs).coerceAtLeast(0L)) / 1_000_000.0
    }
}
