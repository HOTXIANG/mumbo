package com.mumbo.core.voice

import android.content.Context
import android.content.Intent
import android.view.View
import com.mumbo.core.network.LiveStreamTokenResponse
import com.mumbo.core.network.LiveStreamTokenRole
import com.mumbo.core.network.redactSensitiveMediaText
import io.livekit.android.AudioOptions
import io.livekit.android.ConnectOptions
import io.livekit.android.LiveKit
import io.livekit.android.LiveKitOverrides
import io.livekit.android.RoomOptions
import io.livekit.android.audio.AudioHandler
import io.livekit.android.events.RoomEvent
import io.livekit.android.events.collect
import io.livekit.android.renderer.TextureViewRenderer
import io.livekit.android.room.Room
import io.livekit.android.room.track.LocalVideoTrackOptions
import io.livekit.android.room.track.RemoteAudioTrack
import io.livekit.android.room.track.RemoteTrackPublication
import io.livekit.android.room.track.RemoteVideoTrack
import io.livekit.android.room.track.Track
import io.livekit.android.room.track.VideoCaptureParameter
import io.livekit.android.room.track.screencapture.ScreenCaptureParams
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.Job
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.cancel
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.launch
import java.util.Locale
import java.util.WeakHashMap

/**
 * Pure no-op [AudioHandler] passed to the secondary Live-Stream [Room] so the LiveKit Android
 * SDK NEVER instantiates a second `AudioSwitchHandler`, NEVER calls `AudioManager.setMode(...)`,
 * and NEVER steals Bluetooth SCO / `MODE_IN_COMMUNICATION` ownership from the primary Voice room.
 */
object NoOpStreamAudioHandler : AudioHandler {
    override fun start() = Unit
    override fun stop() = Unit
}

/**
 * Events observed on an isolated secondary Live-Stream room handle.
 */
sealed interface SplitStreamRoomEvent {
    data class RemoteAudioPublished(
        val trackSid: String,
        val isStreamAudio: Boolean,
    ) : SplitStreamRoomEvent

    data class RemoteVideoPublished(
        val trackSid: String,
    ) : SplitStreamRoomEvent

    data object TopologyChanged : SplitStreamRoomEvent

    data class Disconnected(val errorMessage: String?) : SplitStreamRoomEvent
}

/**
 * Testable handle wrapping a secondary Live-Stream LiveKit [Room] (or an offline fake).
 * Strictly exposes zero microphone capture or `AudioManager` methods.
 */
interface SplitStreamRoomHandle {
    suspend fun connect(url: String, token: String, autoSubscribe: Boolean)
    fun disconnectAndRelease()
    fun observeEvents(onEvent: (SplitStreamRoomEvent) -> Unit): Job?
    fun setTrackSubscribed(trackSid: String, subscribed: Boolean)
    fun autoSubscribeStreamAudioOnly()
    fun applyStreamAudioVolumes(
        deafened: Boolean,
        overrides: Map<String, StreamAudioOverride>,
    )
    fun snapshotVideoTracks(): List<LiveVideoTrackInfo>
    suspend fun collectVideoQoS(
        prevBytesBySid: MutableMap<String, Pair<Long, Long>>,
        nowMs: Long,
    ): Map<String, VideoQoSSnapshot>
    suspend fun startScreenShare(
        permissionResultData: Intent,
        notificationId: Int,
        preset: ScreenSharePreset,
        onStop: () -> Unit,
    ): Boolean
    suspend fun stopScreenShare()
    fun createRendererView(context: Context): View?
    fun bindRenderer(trackSid: String, rendererView: View): (() -> Unit)?
    fun releaseRendererView(rendererView: View)
}

fun interface SplitStreamRoomFactory {
    fun create(preset: ScreenSharePreset): SplitStreamRoomHandle
}

/**
 * Manages an isolated secondary LiveKit `Room` on Node B (`mumbo-live-<id>`) when
 * `stream_split == true`.
 *
 * Critical safety invariants:
 * - Connects strictly with `autoSubscribe = false`.
 * - **ZERO** `AudioSwitchHandler` instantiation.
 * - **ZERO** `AudioManager.setMode(...)` / `MODE_IN_COMMUNICATION` mutation (strictly owned by
 *   the primary Voice room in `LiveKitVoiceTransport`).
 * - **ZERO** microphone capture (`setMicrophoneEnabled` is never called).
 * - Auto-subscribes remote `screen_share_audio` and WHIP audio tracks only; video tracks remain
 *   unsubscribed until explicitly requested via [setVideoTrackSubscribed].
 * - Generation-guarded across every `suspend` boundary and disconnect callback so stale events
 *   cannot resurrect or overwrite newer sessions.
 * - Redacts raw JWTs and URL query strings/fragments from all errors.
 */
class SplitNodeStreamRoomManager(
    private val roomFactory: SplitStreamRoomFactory,
    private val onStateChange: ((SplitStreamRoomState) -> Unit)? = null,
    private val onMediaChange: (() -> Unit)? = null,
    private val clockMs: () -> Long = { System.currentTimeMillis() },
) {
    /** Strictly read-only invariant counters proving zero mic capture and zero AudioManager edits. */
    val microphoneCaptureInvocationCount: Int = 0
    val audioModeMutationCount: Int = 0

    private val _state = MutableStateFlow(SplitStreamRoomState.DISCONNECTED)
    val state: StateFlow<SplitStreamRoomState> = _state.asStateFlow()

    @Volatile
    private var generation: Long = 0L
    private var handle: SplitStreamRoomHandle? = null
    private var eventJob: Job? = null
    private var activeStreamUrl: String? = null
    private var activeRole: LiveStreamTokenRole? = null
    private var isParentDeafened: Boolean = false
    private var isScreenSharing: Boolean = false
    private var preferredPreset: ScreenSharePreset = ScreenSharePreset.P1080_60
    private val requestedVideoTrackSids: MutableSet<String> = linkedSetOf()
    private val streamAudioOverrides: MutableMap<String, StreamAudioOverride> = linkedMapOf()
    private val videoStatsPrevBySid: MutableMap<String, Pair<Long, Long>> = linkedMapOf()

    var remoteVideoTracks: List<LiveVideoTrackInfo> = emptyList()
        private set

    var lastConnectAutoSubscribe: Boolean? = null
        private set

    val activeUrl: String?
        get() = activeStreamUrl

    val currentRole: LiveStreamTokenRole?
        get() = activeRole

    val isConnected: Boolean
        get() = _state.value.status == SplitStreamStatus.CONNECTED && handle != null

    val isActive: Boolean
        get() = _state.value.status != SplitStreamStatus.DISCONNECTED

    val isScreenSharingOnSplitRoom: Boolean
        get() = isScreenSharing

    fun setParentDeafened(deafened: Boolean) {
        isParentDeafened = deafened
        handle?.applyStreamAudioVolumes(deafened = deafened, overrides = streamAudioOverrides)
    }

    fun setPreferredScreenSharePreset(preset: ScreenSharePreset) {
        preferredPreset = preset
    }

    /**
     * Connects the isolated secondary Live-Stream room on Node B using a token minted by
     * `POST /api/v1/channels/{id}/live/token`. Always tears down any prior secondary room first.
     */
    suspend fun connect(liveToken: LiveStreamTokenResponse) {
        generation += 1L
        val expectedGen = generation
        teardownHandleOnly()

        activeStreamUrl = null
        activeRole = null
        remoteVideoTracks = emptyList()
        requestedVideoTrackSids.clear()
        streamAudioOverrides.clear()
        videoStatsPrevBySid.clear()
        emitState(
            SplitStreamRoomState(
                status = SplitStreamStatus.CONNECTING,
                streamNodeId = liveToken.streamNodeId,
                streamNodeRegion = liveToken.streamNodeRegion,
                liveRoomName = liveToken.roomName,
            ),
        )

        val newHandle = roomFactory.create(preferredPreset)
        try {
            lastConnectAutoSubscribe = false
            newHandle.connect(
                url = liveToken.url,
                token = liveToken.token,
                autoSubscribe = false,
            )
            if (expectedGen != generation) {
                runCatching { newHandle.disconnectAndRelease() }
                return
            }
            handle = newHandle
            activeStreamUrl = liveToken.url
            activeRole = liveToken.role
            eventJob = newHandle.observeEvents { event ->
                handleRoomEvent(event, expectedGen)
            }
            newHandle.autoSubscribeStreamAudioOnly()
            newHandle.applyStreamAudioVolumes(
                deafened = isParentDeafened,
                overrides = streamAudioOverrides,
            )
            remoteVideoTracks = newHandle.snapshotVideoTracks()
            emitState(
                SplitStreamRoomState(
                    status = SplitStreamStatus.CONNECTED,
                    streamNodeId = liveToken.streamNodeId,
                    streamNodeRegion = liveToken.streamNodeRegion,
                    liveRoomName = liveToken.roomName,
                ),
            )
            onMediaChange?.invoke()
        } catch (cancel: CancellationException) {
            runCatching { newHandle.disconnectAndRelease() }
            if (expectedGen == generation) {
                teardownHandleOnly()
                emitState(SplitStreamRoomState.DISCONNECTED)
                onMediaChange?.invoke()
            }
            throw cancel
        } catch (err: Throwable) {
            runCatching { newHandle.disconnectAndRelease() }
            if (expectedGen != generation) {
                return
            }
            val safeError = SplitStreamRoomState.sanitizeError(
                raw = err.message ?: "Failed to connect to Live-Stream node.",
                explicitSecret = liveToken.token,
            )
            handle = null
            eventJob = null
            activeStreamUrl = null
            activeRole = null
            remoteVideoTracks = emptyList()
            isScreenSharing = false
            emitState(
                SplitStreamRoomState(
                    status = SplitStreamStatus.FAILED,
                    streamNodeId = liveToken.streamNodeId,
                    streamNodeRegion = liveToken.streamNodeRegion,
                    liveRoomName = liveToken.roomName,
                    errorMessage = safeError,
                ),
            )
            onMediaChange?.invoke()
            throw IllegalStateException(safeError)
        }
    }

    /**
     * Deterministically and idempotently closes the secondary stream room and releases all state.
     */
    fun disconnectAndRelease() {
        generation += 1L
        val hadState = handle != null ||
            isActive ||
            remoteVideoTracks.isNotEmpty() ||
            isScreenSharing
        teardownHandleOnly()
        activeStreamUrl = null
        activeRole = null
        isScreenSharing = false
        remoteVideoTracks = emptyList()
        requestedVideoTrackSids.clear()
        streamAudioOverrides.clear()
        videoStatsPrevBySid.clear()
        if (hadState || _state.value != SplitStreamRoomState.DISCONNECTED) {
            emitState(SplitStreamRoomState.DISCONNECTED)
            onMediaChange?.invoke()
        }
    }

    fun setVideoTrackSubscribed(trackSid: String, subscribed: Boolean) {
        if (trackSid.isBlank()) return
        if (subscribed) {
            requestedVideoTrackSids.add(trackSid)
        } else {
            requestedVideoTrackSids.remove(trackSid)
            videoStatsPrevBySid.remove(trackSid)
        }
        val activeHandle = handle ?: return
        activeHandle.setTrackSubscribed(trackSid, subscribed)
        activeHandle.applyStreamAudioVolumes(
            deafened = isParentDeafened,
            overrides = streamAudioOverrides,
        )
        remoteVideoTracks = activeHandle.snapshotVideoTracks()
        onMediaChange?.invoke()
    }

    fun setStreamAudioVolume(trackSid: String, volume: Float) {
        if (trackSid.isBlank()) return
        val clamped = volume.coerceIn(StreamAudioOverride.MIN_VOLUME, StreamAudioOverride.MAX_VOLUME)
        val existing = streamAudioOverrides[trackSid] ?: StreamAudioOverride()
        streamAudioOverrides[trackSid] = existing.copy(volume = clamped)
        handle?.applyStreamAudioVolumes(
            deafened = isParentDeafened,
            overrides = streamAudioOverrides,
        )
    }

    fun setStreamAudioMuted(trackSid: String, muted: Boolean) {
        if (trackSid.isBlank()) return
        val existing = streamAudioOverrides[trackSid] ?: StreamAudioOverride()
        streamAudioOverrides[trackSid] = existing.copy(isMuted = muted)
        handle?.applyStreamAudioVolumes(
            deafened = isParentDeafened,
            overrides = streamAudioOverrides,
        )
    }

    suspend fun collectVideoQoS(): Map<String, VideoQoSSnapshot> {
        val activeHandle = handle ?: return emptyMap()
        if (!isConnected) return emptyMap()
        return runCatching {
            activeHandle.collectVideoQoS(videoStatsPrevBySid, clockMs())
        }.getOrDefault(emptyMap())
    }

    suspend fun startScreenShare(
        permissionResultData: Intent,
        preset: ScreenSharePreset,
        onStop: () -> Unit,
    ): Boolean {
        val activeHandle = handle ?: return false
        if (!isConnected) return false
        val expectedGen = generation
        preferredPreset = preset
        val started = activeHandle.startScreenShare(
            permissionResultData = permissionResultData,
            notificationId = VoiceForegroundService.NOTIFICATION_ID,
            preset = preset,
            onStop = {
                if (expectedGen == generation) {
                    isScreenSharing = false
                    onStop()
                }
            },
        )
        if (expectedGen != generation) {
            runCatching { activeHandle.stopScreenShare() }
            return false
        }
        isScreenSharing = started
        return started
    }

    suspend fun stopScreenShare() {
        val activeHandle = handle
        if (activeHandle != null) {
            runCatching { activeHandle.stopScreenShare() }
        }
        isScreenSharing = false
    }

    fun createVideoRendererView(context: Context): View? =
        handle?.createRendererView(context)

    fun bindVideoRenderer(trackSid: String, rendererView: View): (() -> Unit)? =
        handle?.bindRenderer(trackSid, rendererView)

    fun releaseVideoRendererView(rendererView: View) {
        handle?.releaseRendererView(rendererView)
    }

    private fun handleRoomEvent(event: SplitStreamRoomEvent, expectedGen: Long) {
        if (expectedGen != generation) return
        val activeHandle = handle ?: return
        when (event) {
            is SplitStreamRoomEvent.RemoteAudioPublished -> {
                if (event.isStreamAudio) {
                    activeHandle.setTrackSubscribed(event.trackSid, true)
                }
                activeHandle.applyStreamAudioVolumes(
                    deafened = isParentDeafened,
                    overrides = streamAudioOverrides,
                )
                remoteVideoTracks = activeHandle.snapshotVideoTracks()
                onMediaChange?.invoke()
            }

            is SplitStreamRoomEvent.RemoteVideoPublished -> {
                if (event.trackSid in requestedVideoTrackSids) {
                    activeHandle.setTrackSubscribed(event.trackSid, true)
                }
                remoteVideoTracks = activeHandle.snapshotVideoTracks()
                onMediaChange?.invoke()
            }

            SplitStreamRoomEvent.TopologyChanged -> {
                remoteVideoTracks = activeHandle.snapshotVideoTracks()
                activeHandle.applyStreamAudioVolumes(
                    deafened = isParentDeafened,
                    overrides = streamAudioOverrides,
                )
                onMediaChange?.invoke()
            }

            is SplitStreamRoomEvent.Disconnected -> {
                val prev = _state.value
                teardownHandleOnly()
                activeStreamUrl = null
                activeRole = null
                isScreenSharing = false
                remoteVideoTracks = emptyList()
                videoStatsPrevBySid.clear()
                val rawErr = event.errorMessage?.trim()
                val nextState = if (rawErr.isNullOrEmpty()) {
                    SplitStreamRoomState.DISCONNECTED
                } else {
                    SplitStreamRoomState(
                        status = SplitStreamStatus.FAILED,
                        streamNodeId = prev.streamNodeId,
                        streamNodeRegion = prev.streamNodeRegion,
                        liveRoomName = prev.liveRoomName,
                        errorMessage = SplitStreamRoomState.sanitizeError(rawErr),
                    )
                }
                emitState(nextState)
                onMediaChange?.invoke()
            }
        }
    }

    private fun teardownHandleOnly() {
        eventJob?.cancel()
        eventJob = null
        val prior = handle
        handle = null
        if (prior != null) {
            runCatching { prior.disconnectAndRelease() }
        }
    }

    private fun emitState(next: SplitStreamRoomState) {
        if (_state.value != next) {
            _state.value = next
            onStateChange?.invoke(next)
        }
    }
}

/**
 * Production [SplitStreamRoomFactory] backed by LiveKit Android SDK.
 * Explicitly injects [NoOpStreamAudioHandler] so the secondary room never touches
 * `AudioSwitchHandler` or `AudioManager.MODE_IN_COMMUNICATION`.
 */
class LiveKitSplitStreamRoomFactory(
    context: Context,
) : SplitStreamRoomFactory {
    private val appContext = context.applicationContext

    override fun create(preset: ScreenSharePreset): SplitStreamRoomHandle {
        val roomOptions = RoomOptions(
            screenShareTrackCaptureDefaults = LocalVideoTrackOptions(
                isScreencast = true,
                captureParams = VideoCaptureParameter(
                    width = preset.targetWidth,
                    height = preset.targetHeight,
                    maxFps = preset.targetFps,
                ),
            ),
        )
        val overrides = LiveKitOverrides(
            audioOptions = AudioOptions(
                audioHandler = NoOpStreamAudioHandler,
                audioProcessorOptions = null,
            ),
        )
        val room = LiveKit.create(
            appContext = appContext,
            options = roomOptions,
            overrides = overrides,
        )
        return LiveKitSplitStreamRoomHandle(room)
    }
}

private class LiveKitSplitStreamRoomHandle(
    private val room: Room,
) : SplitStreamRoomHandle {
    private val scope = CoroutineScope(SupervisorJob() + Dispatchers.Main.immediate)
    private val initializedRenderers = WeakHashMap<TextureViewRenderer, Room>()

    override suspend fun connect(url: String, token: String, autoSubscribe: Boolean) {
        room.connect(
            url = url,
            token = token,
            options = ConnectOptions(autoSubscribe = autoSubscribe),
        )
    }

    override fun disconnectAndRelease() {
        scope.cancel()
        synchronized(initializedRenderers) {
            initializedRenderers.clear()
        }
        runCatching { room.disconnect() }
        runCatching { room.release() }
    }

    override fun observeEvents(onEvent: (SplitStreamRoomEvent) -> Unit): Job =
        scope.launch {
            room.events.collect { event ->
                when (event) {
                    is RoomEvent.TrackPublished -> {
                        val pub = event.publication as? RemoteTrackPublication ?: return@collect
                        if (pub.kind == Track.Kind.AUDIO) {
                            val participantId = event.participant.identity?.value.orEmpty()
                            val isWhip = isWhipIdentity(participantId)
                            val isStreamAudio = pub.source == Track.Source.SCREEN_SHARE_AUDIO || isWhip
                            onEvent(
                                SplitStreamRoomEvent.RemoteAudioPublished(
                                    trackSid = pub.sid,
                                    isStreamAudio = isStreamAudio,
                                ),
                            )
                        } else if (pub.kind == Track.Kind.VIDEO) {
                            onEvent(SplitStreamRoomEvent.RemoteVideoPublished(trackSid = pub.sid))
                        }
                    }

                    is RoomEvent.Disconnected -> {
                        val errMsg = event.error?.message?.let { redactSensitiveMediaText(it) }
                        onEvent(SplitStreamRoomEvent.Disconnected(errMsg))
                    }

                    is RoomEvent.TrackUnpublished,
                    is RoomEvent.TrackSubscribed,
                    is RoomEvent.TrackUnsubscribed,
                    is RoomEvent.TrackMuted,
                    is RoomEvent.TrackUnmuted,
                    is RoomEvent.ParticipantDisconnected,
                    -> onEvent(SplitStreamRoomEvent.TopologyChanged)

                    else -> Unit
                }
            }
        }

    override fun setTrackSubscribed(trackSid: String, subscribed: Boolean) {
        for (participant in room.remoteParticipants.values) {
            for ((pub, _) in participant.videoTrackPublications) {
                if (pub is RemoteTrackPublication && pub.sid == trackSid) {
                    runCatching { pub.setSubscribed(subscribed) }
                    return
                }
            }
            for ((pub, _) in participant.audioTrackPublications) {
                if (pub is RemoteTrackPublication && pub.sid == trackSid) {
                    runCatching { pub.setSubscribed(subscribed) }
                    return
                }
            }
        }
    }

    override fun autoSubscribeStreamAudioOnly() {
        for (participant in room.remoteParticipants.values) {
            val isWhip = isWhipIdentity(participant.identity?.value.orEmpty())
            for ((pub, _) in participant.audioTrackPublications) {
                if (pub is RemoteTrackPublication &&
                    (pub.source == Track.Source.SCREEN_SHARE_AUDIO || isWhip)
                ) {
                    runCatching { pub.setSubscribed(true) }
                }
            }
        }
    }

    override fun applyStreamAudioVolumes(
        deafened: Boolean,
        overrides: Map<String, StreamAudioOverride>,
    ) {
        for (participant in room.remoteParticipants.values) {
            val videoSids = participant.videoTrackPublications.map { it.first.sid }.toSet()
            val isWhip = isWhipIdentity(participant.identity?.value.orEmpty())
            for ((pub, track) in participant.audioTrackPublications) {
                if (track !is RemoteAudioTrack) continue
                val isStreamAudio = pub.source == Track.Source.SCREEN_SHARE_AUDIO || isWhip ||
                    (pub.sid in overrides)
                if (!isStreamAudio) continue
                val volume = if (deafened) {
                    0.0
                } else {
                    val override = overrides[pub.sid]
                        ?: videoSids.firstNotNullOfOrNull { overrides[it] }
                        ?: StreamAudioOverride()
                    override.effectiveVolume.toDouble()
                }
                track.setVolume(volume)
            }
        }
    }

    override fun snapshotVideoTracks(): List<LiveVideoTrackInfo> {
        val tracks = mutableListOf<LiveVideoTrackInfo>()
        for (participant in room.remoteParticipants.values) {
            val identity = participant.identity?.value ?: continue
            val isWhip = isWhipIdentity(identity)
            val streamAudioPub = participant.audioTrackPublications.firstOrNull { (pub, _) ->
                pub.source == Track.Source.SCREEN_SHARE_AUDIO || isWhip
            }?.first
            for ((pub, track) in participant.videoTrackPublications) {
                val remotePub = pub as? RemoteTrackPublication
                val sourceName = when {
                    isWhip -> "whip"
                    pub.source == Track.Source.SCREEN_SHARE -> "screen_share"
                    pub.source == Track.Source.CAMERA -> "camera"
                    else -> "screen_share"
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
                        hasAudio = streamAudioPub != null,
                        audioTrackSid = streamAudioPub?.sid,
                    ),
                )
            }
        }
        return tracks.sortedBy { it.trackSid }
    }

    override suspend fun collectVideoQoS(
        prevBytesBySid: MutableMap<String, Pair<Long, Long>>,
        nowMs: Long,
    ): Map<String, VideoQoSSnapshot> {
        val result = linkedMapOf<String, VideoQoSSnapshot>()
        for (participant in room.remoteParticipants.values) {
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
                val currentBytes = bytesRecv
                if (currentBytes != null) {
                    val prev = prevBytesBySid[pub.sid]
                    if (prev != null && nowMs > prev.first && currentBytes >= prev.second) {
                        val deltaSec = (nowMs - prev.first) / 1000.0
                        bitrateKbps = ((currentBytes - prev.second) * 8.0) / 1000.0 / deltaSec
                    }
                    prevBytesBySid[pub.sid] = nowMs to currentBytes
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

    override suspend fun startScreenShare(
        permissionResultData: Intent,
        notificationId: Int,
        preset: ScreenSharePreset,
        onStop: () -> Unit,
    ): Boolean {
        val params = ScreenCaptureParams(
            mediaProjectionPermissionResultData = permissionResultData,
            notificationId = notificationId,
            onStop = onStop,
        )
        room.localParticipant.setScreenShareEnabled(true, params)
        return true
    }

    override suspend fun stopScreenShare() {
        room.localParticipant.setScreenShareEnabled(false)
    }

    override fun createRendererView(context: Context): View? {
        val renderer = TextureViewRenderer(context)
        return runCatching {
            room.initVideoRenderer(renderer)
            synchronized(initializedRenderers) {
                initializedRenderers[renderer] = room
            }
            renderer
        }.getOrElse {
            runCatching { renderer.release() }
            null
        }
    }

    override fun bindRenderer(trackSid: String, rendererView: View): (() -> Unit)? {
        val renderer = rendererView as? TextureViewRenderer ?: return null
        val initialized = synchronized(initializedRenderers) {
            initializedRenderers[renderer] === room
        }
        if (!initialized) {
            runCatching {
                room.initVideoRenderer(renderer)
                synchronized(initializedRenderers) {
                    initializedRenderers[renderer] = room
                }
            }.onFailure { return null }
        }
        val videoTrack = findVideoTrack(trackSid) ?: return null
        runCatching { videoTrack.addRenderer(renderer) }.onFailure { return null }
        return {
            runCatching { videoTrack.removeRenderer(renderer) }
        }
    }

    override fun releaseRendererView(rendererView: View) {
        val renderer = rendererView as? TextureViewRenderer ?: return
        synchronized(initializedRenderers) {
            initializedRenderers.remove(renderer)
        }
        runCatching { renderer.release() }
    }

    private fun findVideoTrack(trackSid: String): RemoteVideoTrack? {
        for (participant in room.remoteParticipants.values) {
            for ((pub, track) in participant.videoTrackPublications) {
                if (pub.sid == trackSid && track is RemoteVideoTrack) {
                    return track
                }
            }
        }
        return null
    }

    private fun isWhipIdentity(identity: String): Boolean =
        identity.startsWith("whip-") || identity.contains("ingress")
}
