package com.mumbo.feature.channels

import com.mumbo.core.network.AudioMixDescriptor
import com.mumbo.core.network.AudioMixPreferences
import com.mumbo.core.network.AudioMixPreferencesUpdate
import com.mumbo.core.network.AudioMixReason
import com.mumbo.core.network.AudioMixSyncState
import com.mumbo.core.network.DownlinkAudioMode
import com.mumbo.core.network.MumboApiException
import com.mumbo.core.network.SpeakerMixPreference
import com.mumbo.core.voice.DownlinkAudioRouting
import com.mumbo.core.voice.DownlinkAudioStatus
import com.mumbo.core.voice.DownlinkAudioTransportEvent
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Job
import kotlinx.coroutines.delay
import kotlinx.coroutines.launch

/**
 * Routing destination for an individual remote speaker's volume/mute controls.
 */
enum class AudioMixParticipantRoute {
    SERVER,
    LOCAL_TRACK,
}

/**
 * Per-speaker anti-double-audio split/re-fold state machine phase (ADR-0009 §5).
 */
enum class AudioMixSpeakerPhase {
    MIXED,
    SPLIT_REQUESTED,
    RAW_SUBSCRIBING,
    SPLIT,
    FOLD_REQUESTED,
    FOLD_SYNCING,
}

/**
 * Live in-room mode transition state (`Mixed <-> Direct`, zero reconnect).
 */
enum class AudioMixRoomTransition {
    IDLE,
    SWITCHING_TO_MIXED,
    SWITCHING_TO_DIRECT,
}

/**
 * Abstract server preference sync transport used by [AudioMixCoordinator].
 * Returning `null` signals missing endpoint (`404`/`501`) or disabled mixer (silent Direct fallback).
 */
interface AudioMixServerSync {
    suspend fun getPreferences(channelId: String): AudioMixPreferences?
    suspend fun putPreferences(channelId: String, update: AudioMixPreferencesUpdate): AudioMixPreferences?
    suspend fun deletePreferences(channelId: String): AudioMixPreferences?
}

/**
 * Transport hook driven by [AudioMixCoordinator] for declarative routing and fold-before-PUT unsubscribes.
 */
interface AudioMixTransportDriver {
    fun applyDownlinkAudioRouting(routing: DownlinkAudioRouting)
    fun prepareLocalFoldUnsubscribe(identity: String, onComplete: () -> Unit)
}

/**
 * Pure Kotlin + Coroutines coordinator implementing ADR-0009 server-mixed downlink audio:
 * - `~50 ms` trailing debounce for server-side per-speaker volume/mute updates (PUT / DELETE).
 * - Anti-double-audio split-out (`PUT { split: true }` -> `applied_revision >= revision` -> subscribe raw)
 *   and re-fold (mute & unsubscribe raw FIRST -> `PUT { split: false }`).
 * - Strictly scoped single-speaker ACK timeout & failure isolation (never drops the whole room to Direct).
 * - Live in-room `Mixed <-> Direct` hot-switching with zero reconnect & 3 s grace timeout.
 * - Per-`(server, remote_user)` manual split & local FX auto-split hydration on join and late join.
 * - Fail-closed E2EE, mixer-disconnect, mix-track-missing grace, and legacy-server fallbacks.
 */
class AudioMixCoordinator(
    private val scope: CoroutineScope,
    private var serverSync: AudioMixServerSync? = null,
    private var transportDriver: AudioMixTransportDriver? = null,
    val volumeDebounceMs: Long = DEFAULT_VOLUME_DEBOUNCE_MS,
    val speakerAckTimeoutMs: Long = DEFAULT_SPEAKER_ACK_TIMEOUT_MS,
    val modeSwitchTimeoutMs: Long = DEFAULT_MODE_SWITCH_TIMEOUT_MS,
    val mixTrackMissingGraceMs: Long = DEFAULT_MIX_TRACK_MISSING_GRACE_MS,
    val ackPollIntervalMs: Long = DEFAULT_ACK_POLL_INTERVAL_MS,
) {
    private data class SpeakerState(
        var phase: AudioMixSpeakerPhase = AudioMixSpeakerPhase.MIXED,
        var pendingSplitTargetRevision: Long? = null,
        var pendingFoldTargetRevision: Long? = null,
        var ackTimeoutJob: Job? = null,
        var scopedError: String? = null,
    )

    private var sessionGeneration: Long = 0L
    private var activeChannelId: String? = null
    private var serverSupportsAudioMix: Boolean = false
    private var isE2EEChannel: Boolean = false
    private var isMixerHealthy: Boolean = false
    private var userPreferredMode: DownlinkAudioMode = DownlinkAudioMode.Mixed
    private var effectiveMode: DownlinkAudioMode = DownlinkAudioMode.Direct
    private var effectiveReason: AudioMixReason = AudioMixReason.MixerUnavailable
    private var mixerIdentity: String = AudioMixDescriptor.DEFAULT_MIXER_IDENTITY
    private var mixTrackName: String = ""
    private var sampleRateHz: Int = AudioMixDescriptor.DEFAULT_SAMPLE_RATE_HZ
    private var channels: Int = AudioMixDescriptor.DEFAULT_CHANNELS

    private val knownRemoteIdentities: MutableSet<String> = linkedSetOf()
    private val manualSplitIdentities: MutableSet<String> = linkedSetOf()
    private val enabledFxIdentities: MutableSet<String> = linkedSetOf()
    private val speakerPreferences: MutableMap<String, UserAudioOverride> = linkedMapOf()
    private val speakerStates: MutableMap<String, SpeakerState> = linkedMapOf()
    private val syncedServerSpeakerKeys: MutableSet<String> = linkedSetOf()

    private var latestKnownRevision: Long = 0L
    private var latestAppliedRevision: Long = 0L
    private var latestSyncState: AudioMixSyncState = AudioMixSyncState.Unavailable
    private var pendingSyncRevisionValue: Long? = null
    private var pendingDeleteWhenEmpty: Boolean = false

    private var roomTransition: AudioMixRoomTransition = AudioMixRoomTransition.IDLE
    private var pendingModeSwitchTargetRevision: Long? = null
    private var isMixTrackSubscribed: Boolean = false
    private var isAckPollInFlight: Boolean = false

    private var volumeDebounceJob: Job? = null
    private var ackPollJob: Job? = null
    private var modeSwitchTimeoutJob: Job? = null
    private var mixTrackMissingGraceJob: Job? = null

    var onStatusChange: ((DownlinkAudioStatus) -> Unit)? = null
    var onRoutingChange: ((DownlinkAudioRouting) -> Unit)? = null
    var onAutoSplitForFx: ((String) -> Unit)? = null
    var onScopedSpeakerFailure: ((String, String) -> Unit)? = null

    var currentStatus: DownlinkAudioStatus = DownlinkAudioStatus.DEFAULT_DIRECT
        private set
    var currentRouting: DownlinkAudioRouting = DownlinkAudioRouting.DEFAULT_DIRECT
        private set

    init {
        recomputeAndEmit()
    }

    fun setServerSync(sync: AudioMixServerSync?) {
        serverSync = sync
    }

    fun setTransportDriver(driver: AudioMixTransportDriver?) {
        transportDriver = driver
    }

    val pendingSyncRevision: Long?
        get() = pendingSyncRevisionValue

    val splitIdentities: Set<String>
        get() = currentStatus.splitIdentities

    val currentRoomTransition: AudioMixRoomTransition
        get() = roomTransition

    fun speakerPhase(identity: String): AudioMixSpeakerPhase =
        speakerStates[identity]?.phase ?: AudioMixSpeakerPhase.MIXED

    fun isManuallySplit(identity: String): Boolean = identity in manualSplitIdentities

    fun hasEnabledFx(identity: String): Boolean = identity in enabledFxIdentities

    fun desiredSplit(identity: String): Boolean {
        if (!isValidHumanSpeaker(identity)) return false
        return identity in manualSplitIdentities || identity in enabledFxIdentities
    }

    fun routingFor(identity: String): AudioMixParticipantRoute {
        if (effectiveMode == DownlinkAudioMode.Direct) {
            return AudioMixParticipantRoute.LOCAL_TRACK
        }
        val state = speakerStates[identity] ?: return AudioMixParticipantRoute.SERVER
        return when (state.phase) {
            AudioMixSpeakerPhase.RAW_SUBSCRIBING,
            AudioMixSpeakerPhase.SPLIT,
            AudioMixSpeakerPhase.FOLD_REQUESTED,
            -> AudioMixParticipantRoute.LOCAL_TRACK

            AudioMixSpeakerPhase.MIXED,
            AudioMixSpeakerPhase.SPLIT_REQUESTED,
            AudioMixSpeakerPhase.FOLD_SYNCING,
            -> AudioMixParticipantRoute.SERVER
        }
    }

    val canHotSwitchToMixed: Boolean
        get() = activeChannelId != null && !isE2EEChannel && serverSupportsAudioMix && isMixerHealthy

    // ---- Server Info & Session Lifecycle ----

    fun updateServerCapabilities(supportsServerAudioMix: Boolean) {
        serverSupportsAudioMix = supportsServerAudioMix
        if (!supportsServerAudioMix && activeChannelId == null) {
            isMixerHealthy = false
            effectiveMode = DownlinkAudioMode.Direct
            effectiveReason = AudioMixReason.MixerUnavailable
            latestSyncState = AudioMixSyncState.Unavailable
        } else if (supportsServerAudioMix && activeChannelId == null) {
            isMixerHealthy = true
            effectiveMode = userPreferredMode
            effectiveReason = if (userPreferredMode == DownlinkAudioMode.Mixed) {
                AudioMixReason.Default
            } else {
                AudioMixReason.ClientOverride
            }
            latestSyncState = AudioMixSyncState.Applied
        }
        recomputeAndEmit()
    }

    fun setDisconnectedPreferenceState(
        userPreferredMode: DownlinkAudioMode,
        manualSplitIdentities: Set<String>,
        enabledFxIdentities: Set<String> = this.enabledFxIdentities,
    ) {
        this.userPreferredMode = userPreferredMode
        this.manualSplitIdentities.clear()
        this.manualSplitIdentities.addAll(sanitizeIdentities(manualSplitIdentities))
        this.enabledFxIdentities.clear()
        this.enabledFxIdentities.addAll(sanitizeIdentities(enabledFxIdentities))
        if (activeChannelId == null) {
            if (serverSupportsAudioMix) {
                effectiveMode = userPreferredMode
                effectiveReason = if (userPreferredMode == DownlinkAudioMode.Mixed) {
                    AudioMixReason.Default
                } else {
                    AudioMixReason.ClientOverride
                }
            }
            recomputeAndEmit()
        }
    }

    /**
     * Configures the coordinator for a channel join using the minted `JoinTokenResponse`
     * descriptor and returns the initial [DownlinkAudioRouting] to apply BEFORE connecting LiveKit.
     */
    fun configureForChannelJoin(
        channelId: String,
        listenerIdentity: String,
        audioMix: AudioMixDescriptor?,
        isE2EE: Boolean,
        serverSupportsAudioMix: Boolean,
        userPreferredMode: DownlinkAudioMode,
        persistedManualSplits: Set<String>,
        persistedAudioPreferences: Map<String, UserAudioOverride>,
        enabledFxIdentities: Set<String> = emptySet(),
        initialRemoteIdentities: Set<String> = emptySet(),
        emitStatus: Boolean = true,
    ): DownlinkAudioRouting {
        cancelAllTimers()
        sessionGeneration += 1L
        activeChannelId = channelId
        this.serverSupportsAudioMix = serverSupportsAudioMix
        this.isE2EEChannel = isE2EE || (audioMix?.reason == AudioMixReason.E2EE)
        this.userPreferredMode = userPreferredMode
        this.mixerIdentity = audioMix?.effectiveMixerIdentity ?: AudioMixDescriptor.DEFAULT_MIXER_IDENTITY
        this.mixTrackName = audioMix?.resolvedMixTrackName(listenerIdentity)
            ?: AudioMixDescriptor.defaultMixTrackName(listenerIdentity)
        this.sampleRateHz = audioMix?.sampleRateHz ?: AudioMixDescriptor.DEFAULT_SAMPLE_RATE_HZ
        this.channels = audioMix?.channels ?: AudioMixDescriptor.DEFAULT_CHANNELS

        this.manualSplitIdentities.clear()
        this.manualSplitIdentities.addAll(sanitizeIdentities(persistedManualSplits))
        this.enabledFxIdentities.clear()
        this.enabledFxIdentities.addAll(sanitizeIdentities(enabledFxIdentities))
        this.speakerPreferences.clear()
        this.speakerPreferences.putAll(sanitizeAudioPreferences(persistedAudioPreferences))
        this.knownRemoteIdentities.clear()
        this.knownRemoteIdentities.addAll(sanitizeIdentities(initialRemoteIdentities))
        this.speakerStates.clear()
        this.syncedServerSpeakerKeys.clear()
        this.latestKnownRevision = 0L
        this.latestAppliedRevision = 0L
        this.pendingSyncRevisionValue = null
        this.pendingDeleteWhenEmpty = false
        this.roomTransition = AudioMixRoomTransition.IDLE
        this.pendingModeSwitchTargetRevision = null
        this.isMixTrackSubscribed = false
        this.isAckPollInFlight = false

        // Deterministic ADR-0009 §3 precedence: E2EE > MixerUnavailable > ClientOverride > Default(Mixed).
        when {
            this.isE2EEChannel -> {
                this.isMixerHealthy = false
                this.effectiveMode = DownlinkAudioMode.Direct
                this.effectiveReason = AudioMixReason.E2EE
                this.latestSyncState = AudioMixSyncState.Unavailable
            }

            audioMix != null -> {
                when {
                    audioMix.reason == AudioMixReason.MixerUnavailable || audioMix.reason.isUnknown -> {
                        this.isMixerHealthy = false
                        this.effectiveMode = DownlinkAudioMode.Direct
                        this.effectiveReason = audioMix.reason
                        this.latestSyncState = AudioMixSyncState.Unavailable
                    }

                    audioMix.reason == AudioMixReason.ClientOverride || audioMix.mode == DownlinkAudioMode.Direct -> {
                        this.isMixerHealthy = serverSupportsAudioMix
                        this.effectiveMode = DownlinkAudioMode.Direct
                        this.effectiveReason = AudioMixReason.ClientOverride
                        this.latestSyncState = AudioMixSyncState.Applied
                    }

                    else -> {
                        this.isMixerHealthy = true
                        this.serverSupportsAudioMix = true
                        this.effectiveMode = DownlinkAudioMode.Mixed
                        this.effectiveReason = AudioMixReason.Default
                        this.latestSyncState = AudioMixSyncState.Applied
                    }
                }
            }

            else -> {
                this.isMixerHealthy = false
                this.effectiveMode = DownlinkAudioMode.Direct
                this.effectiveReason = AudioMixReason.MixerUnavailable
                this.latestSyncState = AudioMixSyncState.Unavailable
            }
        }

        // Anti-double-audio on join: speakers that need split stay unsubscribed (SPLIT_REQUESTED)
        // until the post-join hydration PUT receives server ACK (`applied_revision >= revision`).
        if (effectiveMode == DownlinkAudioMode.Mixed) {
            for (id in hydrationSplitCandidates()) {
                speakerStates[id] = SpeakerState(phase = AudioMixSpeakerPhase.SPLIT_REQUESTED)
            }
        }

        recomputeAndEmit(emitStatus = emitStatus, emitRouting = emitStatus)
        return currentRouting
    }

    /**
     * Hydrates persisted per-`(server, remote_user)` volume, mute, manual split, and local FX
     * preferences to the server immediately after joining a Mixed-mode channel.
     */
    fun hydrateAfterChannelJoin(remoteIdentities: Set<String> = emptySet()) {
        knownRemoteIdentities.addAll(sanitizeIdentities(remoteIdentities))

        if (activeChannelId == null || effectiveMode != DownlinkAudioMode.Mixed) {
            recomputeAndEmit()
            return
        }

        val desiredSplits = hydrationSplitCandidates()
        val newlyRequestedSplits = linkedSetOf<String>()
        for (id in desiredSplits) {
            val state = speakerStates.getOrPut(id) { SpeakerState() }
            if (state.phase == AudioMixSpeakerPhase.MIXED || state.phase == AudioMixSpeakerPhase.SPLIT_REQUESTED) {
                state.phase = AudioMixSpeakerPhase.SPLIT_REQUESTED
                state.scopedError = null
                newlyRequestedSplits += id
            }
        }

        val map = buildSpeakerPayloadMap(desiredSplitIdentities = desiredSplits)
        recomputeAndEmit()

        if (map.isEmpty()) return
        for (id in newlyRequestedSplits) {
            armSpeakerAckTimeout(id)
        }
        sendPreferencesPut(
            mode = null,
            speakers = map,
            scopedSplitIdentities = newlyRequestedSplits,
            scopedFoldIdentities = emptySet(),
            isModeSwitch = null,
        )
    }

    fun handleRemoteParticipantJoined(identity: String) {
        if (!isValidHumanSpeaker(identity)) return
        val inserted = knownRemoteIdentities.add(identity)
        if (activeChannelId == null) {
            recomputeAndEmit()
            return
        }

        if (effectiveMode == DownlinkAudioMode.Mixed) {
            if (desiredSplit(identity)) {
                val phase = speakerPhase(identity)
                if (phase == AudioMixSpeakerPhase.MIXED || phase == AudioMixSpeakerPhase.FOLD_SYNCING) {
                    reconcileSpeakerSplits(setOf(identity))
                    return
                }
            } else {
                val pref = speakerPreferences[identity]
                if (pref != null && !pref.isAudioGainDefault() && identity !in syncedServerSpeakerKeys) {
                    scheduleVolumeSyncDebounce(resetAllIfEmpty = false)
                }
            }
        }

        if (inserted) {
            recomputeAndEmit()
        }
    }

    fun handleRemoteParticipantLeft(identity: String) {
        if (!isValidHumanSpeaker(identity)) return
        knownRemoteIdentities.remove(identity)
        speakerStates.remove(identity)?.let { state ->
            state.ackTimeoutJob?.cancel()
            state.ackTimeoutJob = null
        }
        recomputeAndEmit()
    }

    fun handleRoomDisconnected() {
        cancelAllTimers()
        sessionGeneration += 1L
        activeChannelId = null
        isE2EEChannel = false
        roomTransition = AudioMixRoomTransition.IDLE
        pendingModeSwitchTargetRevision = null
        isMixTrackSubscribed = false
        isAckPollInFlight = false
        pendingDeleteWhenEmpty = false
        knownRemoteIdentities.clear()
        speakerStates.clear()
        syncedServerSpeakerKeys.clear()
        latestKnownRevision = 0L
        latestAppliedRevision = 0L
        pendingSyncRevisionValue = null
        if (!serverSupportsAudioMix) {
            effectiveMode = DownlinkAudioMode.Direct
            effectiveReason = AudioMixReason.MixerUnavailable
            isMixerHealthy = false
            latestSyncState = AudioMixSyncState.Unavailable
        } else {
            effectiveMode = userPreferredMode
            effectiveReason = if (userPreferredMode == DownlinkAudioMode.Mixed) {
                AudioMixReason.Default
            } else {
                AudioMixReason.ClientOverride
            }
            isMixerHealthy = true
            latestSyncState = AudioMixSyncState.Applied
        }
        recomputeAndEmit()
    }

    // ---- Live In-Room Mode Hot-Switching (Zero Reconnect) ----

    fun requestModeSwitch(targetMode: DownlinkAudioMode) {
        userPreferredMode = targetMode

        if (activeChannelId == null) {
            if (serverSupportsAudioMix) {
                effectiveMode = targetMode
                effectiveReason = if (targetMode == DownlinkAudioMode.Mixed) {
                    AudioMixReason.Default
                } else {
                    AudioMixReason.ClientOverride
                }
            }
            recomputeAndEmit()
            return
        }

        if (targetMode == DownlinkAudioMode.Mixed) {
            if (isE2EEChannel || !serverSupportsAudioMix || !isMixerHealthy) {
                recomputeAndEmit()
                return
            }
            if (effectiveMode == DownlinkAudioMode.Mixed && roomTransition == AudioMixRoomTransition.IDLE) {
                recomputeAndEmit()
                return
            }
            if (roomTransition == AudioMixRoomTransition.SWITCHING_TO_MIXED) {
                return
            }
            beginLiveSwitchToMixed()
        } else {
            if (effectiveMode == DownlinkAudioMode.Direct && roomTransition == AudioMixRoomTransition.IDLE) {
                recomputeAndEmit()
                return
            }
            beginLiveSwitchToDirect()
        }
    }

    private fun beginLiveSwitchToDirect() {
        cancelVolumeDebounce()
        cancelAckPoll()
        cancelModeSwitchTimeout()
        cancelMixTrackMissingGrace()
        cancelAllSpeakerAckTimeouts()

        roomTransition = AudioMixRoomTransition.SWITCHING_TO_DIRECT
        pendingModeSwitchTargetRevision = null
        effectiveMode = DownlinkAudioMode.Direct
        effectiveReason = when {
            isE2EEChannel -> AudioMixReason.E2EE
            isMixerHealthy -> AudioMixReason.ClientOverride
            else -> AudioMixReason.MixerUnavailable
        }
        isMixTrackSubscribed = false
        speakerStates.clear()

        // Anti-double-audio: immediately unsubscribe mumbo-mix:<self>, subscribe raw tracks with local gains.
        val speakers = buildSpeakerPayloadMap(desiredSplitIdentities = allDesiredSplitIdentities())
        roomTransition = AudioMixRoomTransition.IDLE
        recomputeAndEmit()

        sendPreferencesPut(
            mode = DownlinkAudioMode.Direct,
            speakers = speakers,
            scopedSplitIdentities = emptySet(),
            scopedFoldIdentities = emptySet(),
            isModeSwitch = DownlinkAudioMode.Direct,
        )
    }

    private fun beginLiveSwitchToMixed() {
        cancelVolumeDebounce()
        cancelAckPoll()
        cancelModeSwitchTimeout()
        cancelMixTrackMissingGrace()

        roomTransition = AudioMixRoomTransition.SWITCHING_TO_MIXED
        pendingModeSwitchTargetRevision = null

        // Keep effectiveMode == Direct while waiting so raw tracks stay audible (zero drop),
        // while subscribing mumbo-mix:<self> with playout muted until switch-over completes.
        recomputeAndEmit()

        val expectedGen = sessionGeneration
        modeSwitchTimeoutJob = scope.launch {
            delay(modeSwitchTimeoutMs)
            if (sessionGeneration != expectedGen) return@launch
            handleModeSwitchToMixedTimeout()
        }

        val desiredSplits = allDesiredSplitIdentities()
        val speakers = buildSpeakerPayloadMap(desiredSplitIdentities = desiredSplits)
        sendPreferencesPut(
            mode = DownlinkAudioMode.Mixed,
            speakers = speakers,
            scopedSplitIdentities = emptySet(),
            scopedFoldIdentities = emptySet(),
            isModeSwitch = DownlinkAudioMode.Mixed,
        )
    }

    private fun tryCompleteModeSwitchToMixed() {
        val targetRev = pendingModeSwitchTargetRevision ?: return
        if (roomTransition != AudioMixRoomTransition.SWITCHING_TO_MIXED) return
        if (latestAppliedRevision < targetRev || !isMixTrackSubscribed) return

        cancelModeSwitchTimeout()
        cancelAckPoll()
        roomTransition = AudioMixRoomTransition.IDLE
        pendingModeSwitchTargetRevision = null
        effectiveMode = DownlinkAudioMode.Mixed
        effectiveReason = AudioMixReason.Default
        latestSyncState = AudioMixSyncState.Applied

        speakerStates.clear()
        for (id in activeDesiredSplitIdentities()) {
            speakerStates[id] = SpeakerState(phase = AudioMixSpeakerPhase.SPLIT)
        }
        // Transport holds mix track muted while non-split raw tracks unsubscribe, then unmutes cleanly.
        recomputeAndEmit()
    }

    private fun handleModeSwitchToMixedTimeout() {
        if (roomTransition != AudioMixRoomTransition.SWITCHING_TO_MIXED) return
        cancelModeSwitchTimeout()
        cancelAckPoll()
        roomTransition = AudioMixRoomTransition.IDLE
        pendingModeSwitchTargetRevision = null
        isMixTrackSubscribed = false
        effectiveMode = DownlinkAudioMode.Direct
        effectiveReason = when {
            isE2EEChannel -> AudioMixReason.E2EE
            isMixerHealthy -> AudioMixReason.ClientOverride
            else -> AudioMixReason.MixerUnavailable
        }
        recomputeAndEmit()

        // Best-effort reconcile server back to direct so server and client stay aligned.
        if (!isE2EEChannel && serverSupportsAudioMix && isMixerHealthy) {
            val speakers = buildSpeakerPayloadMap(desiredSplitIdentities = allDesiredSplitIdentities())
            sendPreferencesPut(
                mode = DownlinkAudioMode.Direct,
                speakers = speakers,
                scopedSplitIdentities = emptySet(),
                scopedFoldIdentities = emptySet(),
                isModeSwitch = null,
            )
        }
    }

    // ---- Per-Speaker Volume, Mute, Manual Split, and Local FX Auto-Split ----

    fun setSpeakerVolume(identity: String, volume: Float) {
        if (!isValidHumanSpeaker(identity)) return
        val snapped = UserAudioOverride.snapVolume(volume)
        val existing = speakerPreferences[identity] ?: UserAudioOverride()
        storeLocalSpeakerPreference(identity, existing.copy(volume = snapped))
        if (activeChannelId != null &&
            (
                roomTransition == AudioMixRoomTransition.SWITCHING_TO_MIXED ||
                    (effectiveMode == DownlinkAudioMode.Mixed && routingFor(identity) == AudioMixParticipantRoute.SERVER)
            )
        ) {
            scheduleVolumeSyncDebounce(resetAllIfEmpty = false)
        }
    }

    fun setSpeakerMuted(identity: String, muted: Boolean) {
        if (!isValidHumanSpeaker(identity)) return
        val existing = speakerPreferences[identity] ?: UserAudioOverride()
        storeLocalSpeakerPreference(identity, existing.copy(isLocallyMuted = muted))
        if (activeChannelId != null &&
            (
                roomTransition == AudioMixRoomTransition.SWITCHING_TO_MIXED ||
                    (effectiveMode == DownlinkAudioMode.Mixed && routingFor(identity) == AudioMixParticipantRoute.SERVER)
            )
        ) {
            scheduleVolumeSyncDebounce(resetAllIfEmpty = false)
        }
    }

    fun resetSpeakerAudio(identity: String) {
        if (!isValidHumanSpeaker(identity)) return
        val existing = speakerPreferences[identity]
        if (existing != null) {
            storeLocalSpeakerPreference(
                identity,
                existing.copy(volume = UserAudioOverride.DEFAULT_VOLUME, isLocallyMuted = false),
            )
        }
        if (activeChannelId != null &&
            (effectiveMode == DownlinkAudioMode.Mixed || roomTransition == AudioMixRoomTransition.SWITCHING_TO_MIXED)
        ) {
            scheduleVolumeSyncDebounce(resetAllIfEmpty = true)
        }
    }

    fun setManualSplit(identity: String, split: Boolean) {
        if (!isValidHumanSpeaker(identity)) return
        if (split) {
            manualSplitIdentities.add(identity)
        } else {
            manualSplitIdentities.remove(identity)
        }

        if (activeChannelId == null) {
            recomputeAndEmit()
            return
        }

        when {
            effectiveMode == DownlinkAudioMode.Mixed -> reconcileSpeakerSplits(setOf(identity))
            roomTransition == AudioMixRoomTransition.SWITCHING_TO_MIXED -> {
                val speakers = buildSpeakerPayloadMap(desiredSplitIdentities = allDesiredSplitIdentities())
                sendPreferencesPut(
                    mode = DownlinkAudioMode.Mixed,
                    speakers = speakers,
                    scopedSplitIdentities = emptySet(),
                    scopedFoldIdentities = emptySet(),
                    isModeSwitch = DownlinkAudioMode.Mixed,
                )
            }
            else -> recomputeAndEmit()
        }
    }

    /**
     * Extensible per-user local FX auto-split hook: enabling FX on [identity] automatically splits
     * that speaker out via the anti-double-audio handshake; clearing FX automatically re-folds them
     * back into Server Mix when manual split is off.
     */
    fun setEnabledFxIdentities(nextRaw: Set<String>) {
        val next = sanitizeIdentities(nextRaw)
        if (next == enabledFxIdentities) return
        val added = next - enabledFxIdentities
        val removed = enabledFxIdentities - next
        enabledFxIdentities.clear()
        enabledFxIdentities.addAll(next)

        if (activeChannelId == null) {
            recomputeAndEmit()
            return
        }

        when {
            effectiveMode == DownlinkAudioMode.Mixed -> {
                for (id in added) {
                    if (id !in manualSplitIdentities) {
                        onAutoSplitForFx?.invoke(id)
                    }
                }
                reconcileSpeakerSplits(added + removed)
            }

            roomTransition == AudioMixRoomTransition.SWITCHING_TO_MIXED -> {
                val speakers = buildSpeakerPayloadMap(desiredSplitIdentities = allDesiredSplitIdentities())
                sendPreferencesPut(
                    mode = DownlinkAudioMode.Mixed,
                    speakers = speakers,
                    scopedSplitIdentities = emptySet(),
                    scopedFoldIdentities = emptySet(),
                    isModeSwitch = DownlinkAudioMode.Mixed,
                )
            }

            else -> recomputeAndEmit()
        }
    }

    fun setUserLocalFxEnabled(identity: String, enabled: Boolean) {
        val clean = identity.trim()
        if (!isValidHumanSpeaker(clean)) return
        val next = if (enabled) enabledFxIdentities + clean else enabledFxIdentities - clean
        setEnabledFxIdentities(next)
    }

    // ---- Transport Lifecycle Events & Fallbacks ----

    fun handleTransportEvent(event: DownlinkAudioTransportEvent) {
        when (event) {
            is DownlinkAudioTransportEvent.MixTrackSubscribed -> {
                if (mixTrackName.isEmpty() || event.trackName != mixTrackName) return
                isMixTrackSubscribed = true
                cancelMixTrackMissingGrace()
                if (roomTransition == AudioMixRoomTransition.SWITCHING_TO_MIXED) {
                    tryCompleteModeSwitchToMixed()
                } else {
                    recomputeAndEmit()
                }
            }

            is DownlinkAudioTransportEvent.MixTrackUnsubscribed -> {
                if (mixTrackName.isEmpty() || event.trackName != mixTrackName) return
                isMixTrackSubscribed = false
                if (effectiveMode == DownlinkAudioMode.Mixed && roomTransition == AudioMixRoomTransition.IDLE) {
                    armMixTrackMissingGrace()
                }
            }

            is DownlinkAudioTransportEvent.MixerParticipantLeft -> {
                if (event.identity != mixerIdentity) return
                isMixTrackSubscribed = false
                if (effectiveMode == DownlinkAudioMode.Mixed ||
                    roomTransition == AudioMixRoomTransition.SWITCHING_TO_MIXED
                ) {
                    fallbackRoomToDirect(reason = AudioMixReason.MixerUnavailable, markMixerUnhealthy = true)
                } else {
                    isMixerHealthy = false
                    if (!isE2EEChannel) {
                        effectiveReason = AudioMixReason.MixerUnavailable
                        latestSyncState = AudioMixSyncState.Unavailable
                    }
                    recomputeAndEmit()
                }
            }

            is DownlinkAudioTransportEvent.RemoteParticipantJoined -> {
                handleRemoteParticipantJoined(event.identity)
            }

            is DownlinkAudioTransportEvent.RemoteParticipantLeft -> {
                handleRemoteParticipantLeft(event.identity)
            }

            is DownlinkAudioTransportEvent.RawTrackSubscribed -> {
                if (!isValidHumanSpeaker(event.identity)) return
                val state = speakerStates[event.identity]
                if (state != null && state.phase == AudioMixSpeakerPhase.RAW_SUBSCRIBING) {
                    state.phase = AudioMixSpeakerPhase.SPLIT
                    recomputeAndEmit()
                }
            }

            is DownlinkAudioTransportEvent.RawTrackUnsubscribed -> Unit

            DownlinkAudioTransportEvent.RoomDisconnected -> {
                handleRoomDisconnected()
            }
        }
    }

    /** Immediate fail-closed fallback to Direct (`reason = E2EE`) when E2EE activates. */
    fun handleE2EEActivated() {
        isE2EEChannel = true
        fallbackRoomToDirect(reason = AudioMixReason.E2EE, markMixerUnhealthy = true)
    }

    fun confirmRawTrackUnsubscribedForFold(identity: String) {
        if (!isValidHumanSpeaker(identity) ||
            activeChannelId == null ||
            effectiveMode != DownlinkAudioMode.Mixed
        ) {
            return
        }
        val state = speakerStates[identity] ?: return
        if (state.phase != AudioMixSpeakerPhase.FOLD_REQUESTED) return

        // If the user re-requested split while unsubscribe was in flight, pivot cleanly to SPLIT_REQUESTED.
        if (desiredSplit(identity)) {
            state.phase = AudioMixSpeakerPhase.SPLIT_REQUESTED
            state.scopedError = null
            armSpeakerAckTimeout(identity)
            recomputeAndEmit()
            val speakers = buildSpeakerPayloadMap(desiredSplitIdentities = currentSplitRequestSet())
            sendPreferencesPut(
                mode = null,
                speakers = speakers,
                scopedSplitIdentities = setOf(identity),
                scopedFoldIdentities = emptySet(),
                isModeSwitch = null,
            )
            return
        }

        // Raw track is now unsubscribed -> advance to FOLD_SYNCING and send PUT { split: false }.
        state.phase = AudioMixSpeakerPhase.FOLD_SYNCING
        state.scopedError = null
        recomputeAndEmit()

        cancelVolumeDebounce()
        val speakers = buildSpeakerPayloadMap(desiredSplitIdentities = currentSplitRequestSet())
        sendPreferencesPut(
            mode = null,
            speakers = speakers,
            scopedSplitIdentities = emptySet(),
            scopedFoldIdentities = setOf(identity),
            isModeSwitch = null,
        )
    }

    fun resetServerPreferences() {
        val channelId = activeChannelId ?: return
        val sync = serverSync ?: return
        val expectedGen = sessionGeneration
        cancelVolumeDebounce()
        scope.launch {
            try {
                val response = sync.deletePreferences(channelId)
                if (sessionGeneration != expectedGen) return@launch
                if (response != null) {
                    syncedServerSpeakerKeys.clear()
                    applyServerRevisionMetadata(response)
                    recomputeAndEmit()
                } else {
                    fallbackRoomToDirect(reason = AudioMixReason.MixerUnavailable, markMixerUnhealthy = true)
                }
            } catch (cancel: CancellationException) {
                throw cancel
            } catch (err: MumboApiException.HttpError) {
                if (sessionGeneration != expectedGen) return@launch
                if (err.isAudioMixEndpointUnavailable) {
                    fallbackRoomToDirect(reason = AudioMixReason.MixerUnavailable, markMixerUnhealthy = true)
                }
            } catch (_: Throwable) {
                // Non-fatal; keep local state consistent.
            }
        }
    }

    // ---- Anti-Double-Audio Split / Re-Fold Reconciliation ----

    private fun reconcileSpeakerSplits(identities: Set<String>) {
        val newSplitRequests = linkedSetOf<String>()
        val foldStarts = mutableListOf<String>()
        val cancelledPendingSplits = linkedSetOf<String>()

        for (identity in identities) {
            if (!isValidHumanSpeaker(identity)) continue
            val wantsSplit = desiredSplit(identity)
            val state = speakerStates.getOrPut(identity) { SpeakerState() }

            if (wantsSplit) {
                when (state.phase) {
                    AudioMixSpeakerPhase.MIXED,
                    AudioMixSpeakerPhase.FOLD_SYNCING,
                    -> {
                        state.phase = AudioMixSpeakerPhase.SPLIT_REQUESTED
                        state.pendingFoldTargetRevision = null
                        state.scopedError = null
                        newSplitRequests += identity
                    }

                    AudioMixSpeakerPhase.FOLD_REQUESTED,
                    AudioMixSpeakerPhase.SPLIT_REQUESTED,
                    AudioMixSpeakerPhase.RAW_SUBSCRIBING,
                    AudioMixSpeakerPhase.SPLIT,
                    -> Unit
                }
            } else {
                when (state.phase) {
                    AudioMixSpeakerPhase.SPLIT_REQUESTED -> {
                        // Raw track was NEVER subscribed -> cancel split without touching transport.
                        state.ackTimeoutJob?.cancel()
                        state.ackTimeoutJob = null
                        state.pendingSplitTargetRevision = null
                        state.phase = AudioMixSpeakerPhase.MIXED
                        state.scopedError = null
                        cancelledPendingSplits += identity
                    }

                    AudioMixSpeakerPhase.RAW_SUBSCRIBING,
                    AudioMixSpeakerPhase.SPLIT,
                    -> {
                        // Anti-double-audio: mute & unsubscribe raw track FIRST, before PUT { split: false }.
                        state.ackTimeoutJob?.cancel()
                        state.ackTimeoutJob = null
                        state.pendingSplitTargetRevision = null
                        state.phase = AudioMixSpeakerPhase.FOLD_REQUESTED
                        state.scopedError = null
                        foldStarts += identity
                    }

                    AudioMixSpeakerPhase.MIXED,
                    AudioMixSpeakerPhase.FOLD_REQUESTED,
                    AudioMixSpeakerPhase.FOLD_SYNCING,
                    -> Unit
                }
            }
        }

        recomputeAndEmit()

        for (identity in foldStarts.sorted()) {
            val expectedGen = sessionGeneration
            val driver = transportDriver
            if (driver != null) {
                driver.prepareLocalFoldUnsubscribe(identity) {
                    if (sessionGeneration == expectedGen) {
                        confirmRawTrackUnsubscribedForFold(identity)
                    }
                }
            } else {
                confirmRawTrackUnsubscribedForFold(identity)
            }
        }

        if (newSplitRequests.isNotEmpty() || cancelledPendingSplits.isNotEmpty()) {
            cancelVolumeDebounce()
            for (id in newSplitRequests) {
                armSpeakerAckTimeout(id)
            }
            val speakers = buildSpeakerPayloadMap(desiredSplitIdentities = currentSplitRequestSet())
            sendPreferencesPut(
                mode = null,
                speakers = speakers,
                scopedSplitIdentities = newSplitRequests,
                scopedFoldIdentities = emptySet(),
                isModeSwitch = null,
            )
        }
    }

    // ---- Server Sync, Debounce (~50 ms) & ACK Polling ----

    private fun scheduleVolumeSyncDebounce(resetAllIfEmpty: Boolean) {
        if (resetAllIfEmpty) {
            pendingDeleteWhenEmpty = true
        } else {
            pendingDeleteWhenEmpty = false
        }
        cancelVolumeDebounce()
        val expectedGen = sessionGeneration
        volumeDebounceJob = scope.launch {
            delay(volumeDebounceMs)
            if (sessionGeneration != expectedGen) return@launch
            volumeDebounceJob = null
            flushDebouncedVolumeSync()
        }
    }

    private fun flushDebouncedVolumeSync() {
        val shouldDeleteIfEmpty = pendingDeleteWhenEmpty
        pendingDeleteWhenEmpty = false
        if (activeChannelId == null ||
            (effectiveMode != DownlinkAudioMode.Mixed && roomTransition != AudioMixRoomTransition.SWITCHING_TO_MIXED)
        ) {
            return
        }
        val splitSet = if (roomTransition == AudioMixRoomTransition.SWITCHING_TO_MIXED) {
            allDesiredSplitIdentities()
        } else {
            currentSplitRequestSet()
        }
        val speakers = buildSpeakerPayloadMap(desiredSplitIdentities = splitSet)
        if (shouldDeleteIfEmpty &&
            speakers.isEmpty() &&
            effectiveMode == DownlinkAudioMode.Mixed &&
            roomTransition == AudioMixRoomTransition.IDLE
        ) {
            resetServerPreferences()
            return
        }
        sendPreferencesPut(
            mode = if (roomTransition == AudioMixRoomTransition.SWITCHING_TO_MIXED) {
                DownlinkAudioMode.Mixed
            } else {
                null
            },
            speakers = speakers,
            scopedSplitIdentities = emptySet(),
            scopedFoldIdentities = emptySet(),
            isModeSwitch = if (roomTransition == AudioMixRoomTransition.SWITCHING_TO_MIXED) {
                DownlinkAudioMode.Mixed
            } else {
                null
            },
        )
    }

    private fun sendPreferencesPut(
        mode: DownlinkAudioMode?,
        speakers: Map<String, SpeakerMixPreference>,
        scopedSplitIdentities: Set<String>,
        scopedFoldIdentities: Set<String>,
        isModeSwitch: DownlinkAudioMode?,
    ) {
        val channelId = activeChannelId ?: return
        val sync = serverSync ?: return
        val expectedGen = sessionGeneration
        val update = AudioMixPreferencesUpdate(mode = mode, speakers = speakers)
        syncedServerSpeakerKeys.clear()
        syncedServerSpeakerKeys.addAll(speakers.keys)

        scope.launch {
            try {
                val response = sync.putPreferences(channelId, update)
                if (sessionGeneration != expectedGen) return@launch
                if (response == null) {
                    fallbackRoomToDirect(reason = AudioMixReason.MixerUnavailable, markMixerUnhealthy = true)
                    return@launch
                }
                handleServerPutSuccess(
                    response = response,
                    scopedSplitIdentities = scopedSplitIdentities,
                    scopedFoldIdentities = scopedFoldIdentities,
                    isModeSwitch = isModeSwitch,
                )
            } catch (cancel: CancellationException) {
                throw cancel
            } catch (err: Throwable) {
                if (sessionGeneration != expectedGen) return@launch
                handleServerPutFailure(
                    error = err,
                    scopedSplitIdentities = scopedSplitIdentities,
                    scopedFoldIdentities = scopedFoldIdentities,
                    isModeSwitch = isModeSwitch,
                )
            }
        }
    }

    private fun handleServerPutSuccess(
        response: AudioMixPreferences,
        scopedSplitIdentities: Set<String>,
        scopedFoldIdentities: Set<String>,
        isModeSwitch: DownlinkAudioMode?,
    ) {
        applyServerRevisionMetadata(response)

        if (response.reason == AudioMixReason.E2EE) {
            isE2EEChannel = true
            fallbackRoomToDirect(reason = AudioMixReason.E2EE, markMixerUnhealthy = true)
            return
        }
        if (response.reason == AudioMixReason.MixerUnavailable ||
            response.syncState == AudioMixSyncState.Unavailable
        ) {
            if (isModeSwitch == DownlinkAudioMode.Mixed || effectiveMode == DownlinkAudioMode.Mixed) {
                fallbackRoomToDirect(reason = AudioMixReason.MixerUnavailable, markMixerUnhealthy = true)
                return
            }
        }

        if (isModeSwitch == DownlinkAudioMode.Mixed &&
            roomTransition == AudioMixRoomTransition.SWITCHING_TO_MIXED
        ) {
            val targetRev = maxOf(pendingModeSwitchTargetRevision ?: 0L, response.revision)
            pendingModeSwitchTargetRevision = targetRev
            if (latestAppliedRevision >= targetRev) {
                tryCompleteModeSwitchToMixed()
            } else {
                scheduleAckPollIfNeeded()
            }
            recomputeAndEmit()
            return
        }

        if (isModeSwitch == DownlinkAudioMode.Direct) {
            recomputeAndEmit()
            return
        }

        for (id in scopedSplitIdentities) {
            val state = speakerStates[id]
            if (state != null && state.phase == AudioMixSpeakerPhase.SPLIT_REQUESTED) {
                state.pendingSplitTargetRevision = maxOf(state.pendingSplitTargetRevision ?: 0L, response.revision)
            }
        }
        for (id in scopedFoldIdentities) {
            val state = speakerStates[id]
            if (state != null && state.phase == AudioMixSpeakerPhase.FOLD_SYNCING) {
                state.pendingFoldTargetRevision = maxOf(state.pendingFoldTargetRevision ?: 0L, response.revision)
            }
        }

        processAckProgress()
        scheduleAckPollIfNeeded()
        recomputeAndEmit()
    }

    private fun handleServerPutFailure(
        error: Throwable,
        scopedSplitIdentities: Set<String>,
        scopedFoldIdentities: Set<String>,
        isModeSwitch: DownlinkAudioMode?,
    ) {
        if (error is MumboApiException.HttpError) {
            if (error.isAudioMixEndpointUnavailable) {
                fallbackRoomToDirect(reason = AudioMixReason.MixerUnavailable, markMixerUnhealthy = true)
                return
            }
            if (error.isAudioMixE2EEForbidden) {
                isE2EEChannel = true
                fallbackRoomToDirect(reason = AudioMixReason.E2EE, markMixerUnhealthy = true)
                return
            }
        }

        if (isModeSwitch == DownlinkAudioMode.Mixed &&
            roomTransition == AudioMixRoomTransition.SWITCHING_TO_MIXED
        ) {
            cancelModeSwitchTimeout()
            cancelAckPoll()
            roomTransition = AudioMixRoomTransition.IDLE
            pendingModeSwitchTargetRevision = null
            isMixTrackSubscribed = false
            effectiveMode = DownlinkAudioMode.Direct
            effectiveReason = when {
                isE2EEChannel -> AudioMixReason.E2EE
                isMixerHealthy -> AudioMixReason.ClientOverride
                else -> AudioMixReason.MixerUnavailable
            }
            recomputeAndEmit()
            return
        }

        // Scoped single-speaker failure isolation: NEVER subscribe raw track & NEVER drop the room to Direct!
        if (scopedSplitIdentities.isNotEmpty()) {
            val reasonText = "Could not split track from server mix."
            for (id in scopedSplitIdentities) {
                val state = speakerStates[id]
                if (state != null && state.phase == AudioMixSpeakerPhase.SPLIT_REQUESTED) {
                    state.ackTimeoutJob?.cancel()
                    state.ackTimeoutJob = null
                    state.pendingSplitTargetRevision = null
                    state.phase = AudioMixSpeakerPhase.MIXED
                    state.scopedError = reasonText
                    onScopedSpeakerFailure?.invoke(id, reasonText)
                }
            }
            recomputeAndEmit()
            return
        }

        if (scopedFoldIdentities.isNotEmpty()) {
            for (id in scopedFoldIdentities) {
                val state = speakerStates[id]
                if (state != null && state.phase == AudioMixSpeakerPhase.FOLD_SYNCING) {
                    state.pendingFoldTargetRevision = null
                    state.phase = AudioMixSpeakerPhase.MIXED
                }
            }
            recomputeAndEmit()
        }
    }

    private fun applyServerRevisionMetadata(response: AudioMixPreferences) {
        // Monotonic non-contiguous revisions (ADR-0009 §5): ignore regressive stale snapshots.
        if (response.revision >= latestKnownRevision) {
            latestKnownRevision = response.revision
            latestSyncState = response.syncState
        }
        if (response.appliedRevision > latestAppliedRevision) {
            latestAppliedRevision = response.appliedRevision
        }
        pendingSyncRevisionValue = if (latestAppliedRevision >= latestKnownRevision) {
            null
        } else {
            latestKnownRevision
        }
    }

    private fun processAckProgress() {
        var changed = false
        for ((_, state) in speakerStates) {
            val splitTarget = state.pendingSplitTargetRevision
            val foldTarget = state.pendingFoldTargetRevision
            if (state.phase == AudioMixSpeakerPhase.SPLIT_REQUESTED &&
                splitTarget != null &&
                latestAppliedRevision >= splitTarget
            ) {
                state.ackTimeoutJob?.cancel()
                state.ackTimeoutJob = null
                state.pendingSplitTargetRevision = null
                state.scopedError = null
                // Server confirmed speaker excluded from mumbo-mix:<self> -> safe to subscribe raw track!
                state.phase = AudioMixSpeakerPhase.RAW_SUBSCRIBING
                changed = true
            } else if (state.phase == AudioMixSpeakerPhase.FOLD_SYNCING &&
                foldTarget != null &&
                latestAppliedRevision >= foldTarget
            ) {
                state.pendingFoldTargetRevision = null
                state.scopedError = null
                state.phase = AudioMixSpeakerPhase.MIXED
                changed = true
            }
        }

        if (roomTransition == AudioMixRoomTransition.SWITCHING_TO_MIXED) {
            tryCompleteModeSwitchToMixed()
        } else if (changed) {
            recomputeAndEmit()
        }
    }

    private fun hasPendingAckTargets(): Boolean {
        if (roomTransition == AudioMixRoomTransition.SWITCHING_TO_MIXED) {
            val target = pendingModeSwitchTargetRevision
            if (target != null && latestAppliedRevision < target) return true
        }
        for (state in speakerStates.values) {
            val splitTarget = state.pendingSplitTargetRevision
            if (state.phase == AudioMixSpeakerPhase.SPLIT_REQUESTED &&
                splitTarget != null &&
                latestAppliedRevision < splitTarget
            ) {
                return true
            }
            val foldTarget = state.pendingFoldTargetRevision
            if (state.phase == AudioMixSpeakerPhase.FOLD_SYNCING &&
                foldTarget != null &&
                latestAppliedRevision < foldTarget
            ) {
                return true
            }
        }
        return false
    }

    private fun scheduleAckPollIfNeeded() {
        if (!hasPendingAckTargets()) {
            cancelAckPoll()
            return
        }
        if (ackPollJob != null || isAckPollInFlight) return
        val expectedGen = sessionGeneration
        ackPollJob = scope.launch {
            delay(ackPollIntervalMs)
            if (sessionGeneration != expectedGen) return@launch
            ackPollJob = null
            performAckPoll()
        }
    }

    private fun performAckPoll() {
        val channelId = activeChannelId ?: return
        val sync = serverSync ?: return
        if (!hasPendingAckTargets()) return
        val expectedGen = sessionGeneration
        isAckPollInFlight = true
        scope.launch {
            try {
                val response = sync.getPreferences(channelId)
                if (sessionGeneration != expectedGen) return@launch
                if (response == null) {
                    fallbackRoomToDirect(reason = AudioMixReason.MixerUnavailable, markMixerUnhealthy = true)
                    return@launch
                }
                applyServerRevisionMetadata(response)
                if (response.reason == AudioMixReason.E2EE) {
                    isE2EEChannel = true
                    fallbackRoomToDirect(reason = AudioMixReason.E2EE, markMixerUnhealthy = true)
                    return@launch
                }
                if (response.reason == AudioMixReason.MixerUnavailable) {
                    fallbackRoomToDirect(reason = AudioMixReason.MixerUnavailable, markMixerUnhealthy = true)
                    return@launch
                }
                processAckProgress()
                recomputeAndEmit()
            } catch (cancel: CancellationException) {
                throw cancel
            } catch (err: MumboApiException.HttpError) {
                if (sessionGeneration != expectedGen) return@launch
                if (err.isAudioMixEndpointUnavailable) {
                    fallbackRoomToDirect(reason = AudioMixReason.MixerUnavailable, markMixerUnhealthy = true)
                }
            } catch (_: Throwable) {
                // Transient poll failure; keep polling until bounded timeout handles it.
            } finally {
                if (sessionGeneration == expectedGen) {
                    isAckPollInFlight = false
                    scheduleAckPollIfNeeded()
                }
            }
        }
    }

    // ---- Scoped Per-Speaker ACK Timeout & Mix-Track Missing Grace ----

    private fun armSpeakerAckTimeout(identity: String) {
        val state = speakerStates[identity] ?: return
        state.ackTimeoutJob?.cancel()
        val expectedGen = sessionGeneration
        state.ackTimeoutJob = scope.launch {
            delay(speakerAckTimeoutMs)
            if (sessionGeneration != expectedGen) return@launch
            handleSpeakerSplitAckTimeout(identity)
        }
    }

    private fun handleSpeakerSplitAckTimeout(identity: String) {
        val state = speakerStates[identity] ?: return
        if (activeChannelId == null ||
            effectiveMode != DownlinkAudioMode.Mixed ||
            state.phase != AudioMixSpeakerPhase.SPLIT_REQUESTED
        ) {
            return
        }
        state.ackTimeoutJob = null
        state.pendingSplitTargetRevision = null
        state.phase = AudioMixSpeakerPhase.MIXED
        val message = "Timed out waiting for server mix acknowledgement."
        state.scopedError = message
        onScopedSpeakerFailure?.invoke(identity, message)
        recomputeAndEmit()

        // Reconcile server map so the mixer does not later exclude `identity` after timeout.
        val speakers = buildSpeakerPayloadMap(desiredSplitIdentities = currentSplitRequestSet())
        sendPreferencesPut(
            mode = null,
            speakers = speakers,
            scopedSplitIdentities = emptySet(),
            scopedFoldIdentities = emptySet(),
            isModeSwitch = null,
        )
    }

    private fun armMixTrackMissingGrace() {
        cancelMixTrackMissingGrace()
        val expectedGen = sessionGeneration
        mixTrackMissingGraceJob = scope.launch {
            delay(mixTrackMissingGraceMs)
            if (sessionGeneration != expectedGen) return@launch
            mixTrackMissingGraceJob = null
            if (effectiveMode == DownlinkAudioMode.Mixed && !isMixTrackSubscribed) {
                fallbackRoomToDirect(reason = AudioMixReason.MixerUnavailable, markMixerUnhealthy = true)
            }
        }
    }

    private fun fallbackRoomToDirect(reason: AudioMixReason, markMixerUnhealthy: Boolean) {
        cancelAllTimers()
        roomTransition = AudioMixRoomTransition.IDLE
        pendingModeSwitchTargetRevision = null
        isMixTrackSubscribed = false
        if (markMixerUnhealthy) {
            isMixerHealthy = false
        }
        effectiveMode = DownlinkAudioMode.Direct
        effectiveReason = if (isE2EEChannel) AudioMixReason.E2EE else reason
        latestSyncState = if (effectiveReason == AudioMixReason.E2EE ||
            effectiveReason == AudioMixReason.MixerUnavailable
        ) {
            AudioMixSyncState.Unavailable
        } else {
            AudioMixSyncState.Applied
        }
        speakerStates.clear()
        recomputeAndEmit()
    }

    // ---- Payload & Status Construction ----

    private fun storeLocalSpeakerPreference(identity: String, pref: UserAudioOverride) {
        if (pref.isAudioGainDefault()) {
            speakerPreferences.remove(identity)
        } else {
            speakerPreferences[identity] = pref
        }
    }

    private fun UserAudioOverride.isAudioGainDefault(): Boolean =
        !isLocallyMuted && kotlin.math.abs(volume - UserAudioOverride.DEFAULT_VOLUME) <= 0.001f

    private fun hydrationSplitCandidates(): Set<String> {
        val result = linkedSetOf<String>()
        result.addAll(enabledFxIdentities)
        for (id in knownRemoteIdentities) {
            if (id in manualSplitIdentities) {
                result += id
            }
        }
        return result
    }

    private fun activeDesiredSplitIdentities(): Set<String> {
        val result = linkedSetOf<String>()
        result.addAll(enabledFxIdentities)
        for (id in manualSplitIdentities) {
            if (knownRemoteIdentities.isEmpty() || id in knownRemoteIdentities) {
                result += id
            }
        }
        return result
    }

    private fun allDesiredSplitIdentities(): Set<String> =
        manualSplitIdentities + enabledFxIdentities

    private fun currentSplitRequestSet(): Set<String> {
        val result = linkedSetOf<String>()
        for ((id, state) in speakerStates) {
            when (state.phase) {
                AudioMixSpeakerPhase.SPLIT_REQUESTED,
                AudioMixSpeakerPhase.RAW_SUBSCRIBING,
                AudioMixSpeakerPhase.SPLIT,
                AudioMixSpeakerPhase.FOLD_REQUESTED,
                -> result += id

                AudioMixSpeakerPhase.MIXED,
                AudioMixSpeakerPhase.FOLD_SYNCING,
                -> Unit
            }
        }
        return result
    }

    private fun buildSpeakerPayloadMap(
        desiredSplitIdentities: Set<String>,
    ): Map<String, SpeakerMixPreference> {
        // Priority order when capping at SpeakerMixPreference.MAX_SPEAKERS (128):
        // 1. Currently in-room split speakers, 2. Other persisted split speakers,
        // 3. Active in-room speakers with custom gain/mute, 4. Remaining persisted overrides.
        val keys = linkedSetOf<String>()
        for (id in desiredSplitIdentities) {
            if (id in knownRemoteIdentities) keys += id
        }
        keys.addAll(desiredSplitIdentities)
        for (id in knownRemoteIdentities) {
            if (id in speakerPreferences) keys += id
        }
        keys.addAll(speakerPreferences.keys)
        val map = linkedMapOf<String, SpeakerMixPreference>()
        for (key in keys) {
            if (map.size >= SpeakerMixPreference.MAX_SPEAKERS) break
            if (!isValidHumanSpeaker(key)) continue
            val pref = speakerPreferences[key] ?: UserAudioOverride()
            val isSplit = key in desiredSplitIdentities
            val entry = SpeakerMixPreference(
                volume = pref.volume.toDouble(),
                muted = pref.isLocallyMuted,
                split = isSplit,
            )
            if (!entry.isDefault) {
                map[key] = entry
            }
        }
        return SpeakerMixPreference.sanitizedSpeakerMap(map, mixerIdentity = mixerIdentity)
    }

    private fun recomputeAndEmit(
        emitStatus: Boolean = true,
        emitRouting: Boolean = true,
    ) {
        val subscribedRaw = linkedSetOf<String>()
        val locallyRouted = linkedSetOf<String>()
        val locallyMutedForFold = linkedSetOf<String>()
        val pendingSplits = linkedSetOf<String>()
        val failedSplits = linkedMapOf<String, String>()

        if (effectiveMode == DownlinkAudioMode.Mixed) {
            for ((id, state) in speakerStates) {
                when (state.phase) {
                    AudioMixSpeakerPhase.RAW_SUBSCRIBING,
                    AudioMixSpeakerPhase.SPLIT,
                    -> {
                        subscribedRaw += id
                        locallyRouted += id
                    }

                    AudioMixSpeakerPhase.FOLD_REQUESTED -> {
                        locallyRouted += id
                        locallyMutedForFold += id
                        pendingSplits += id
                    }

                    AudioMixSpeakerPhase.SPLIT_REQUESTED,
                    AudioMixSpeakerPhase.FOLD_SYNCING,
                    -> pendingSplits += id

                    AudioMixSpeakerPhase.MIXED -> Unit
                }
                state.scopedError?.let { failedSplits[id] = it }
            }
        } else {
            locallyRouted.addAll(knownRemoteIdentities)
        }

        val isMixedEffective = effectiveMode == DownlinkAudioMode.Mixed
        val status = DownlinkAudioStatus(
            mode = effectiveMode,
            reason = effectiveReason,
            mixerIdentity = mixerIdentity,
            mixTrackName = mixTrackName,
            sampleRateHz = sampleRateHz,
            channels = channels,
            mixedTrackCount = if (isMixedEffective) 1 else 0,
            splitCount = if (isMixedEffective) subscribedRaw.size else 0,
            directTrackCount = if (isMixedEffective) 0 else knownRemoteIdentities.size,
            splitIdentities = subscribedRaw.toSet(),
            pendingSplitIdentities = pendingSplits.toSet(),
            failedSplitIdentities = failedSplits.toMap(),
            isModeSwitchInFlight = roomTransition != AudioMixRoomTransition.IDLE,
            syncState = latestSyncState,
            revision = latestKnownRevision,
            appliedRevision = latestAppliedRevision,
            isMixerHealthy = isMixerHealthy,
            serverSupportsAudioMix = serverSupportsAudioMix,
            isE2EEChannel = isE2EEChannel,
        )

        val routing = DownlinkAudioRouting(
            mode = effectiveMode,
            reason = effectiveReason,
            mixerIdentity = mixerIdentity,
            mixTrackName = mixTrackName,
            subscribedRawIdentities = subscribedRaw.toSet(),
            locallyRoutedIdentities = locallyRouted.toSet(),
            locallyMutedForFoldIdentities = locallyMutedForFold.toSet(),
            subscribeMixTrack = isMixedEffective || roomTransition == AudioMixRoomTransition.SWITCHING_TO_MIXED,
            muteMixTrackPlayout = roomTransition == AudioMixRoomTransition.SWITCHING_TO_MIXED,
            status = status,
        )

        val statusChanged = status != currentStatus
        val routingChanged = routing != currentRouting
        currentStatus = status
        currentRouting = routing

        if (emitRouting && routingChanged) {
            transportDriver?.applyDownlinkAudioRouting(routing)
            onRoutingChange?.invoke(routing)
        }
        if (emitStatus && statusChanged) {
            onStatusChange?.invoke(status)
        }
    }

    // ---- Sanitization & Timer Cancellation ----

    private fun isValidHumanSpeaker(identity: String): Boolean =
        SpeakerMixPreference.isValidSpeakerKey(identity, mixerIdentity = mixerIdentity)

    private fun sanitizeIdentities(raw: Set<String>): Set<String> =
        raw.map { it.trim() }.filterTo(linkedSetOf()) { isValidHumanSpeaker(it) }

    private fun sanitizeAudioPreferences(
        raw: Map<String, UserAudioOverride>,
    ): Map<String, UserAudioOverride> {
        val out = linkedMapOf<String, UserAudioOverride>()
        for ((key, pref) in raw) {
            val trimmed = key.trim()
            if (isValidHumanSpeaker(trimmed) && !pref.isAudioGainDefault()) {
                out[trimmed] = pref
            }
        }
        return out
    }

    private fun cancelVolumeDebounce() {
        volumeDebounceJob?.cancel()
        volumeDebounceJob = null
    }

    private fun cancelAckPoll() {
        ackPollJob?.cancel()
        ackPollJob = null
    }

    private fun cancelModeSwitchTimeout() {
        modeSwitchTimeoutJob?.cancel()
        modeSwitchTimeoutJob = null
    }

    private fun cancelMixTrackMissingGrace() {
        mixTrackMissingGraceJob?.cancel()
        mixTrackMissingGraceJob = null
    }

    private fun cancelAllSpeakerAckTimeouts() {
        for (state in speakerStates.values) {
            state.ackTimeoutJob?.cancel()
            state.ackTimeoutJob = null
        }
    }

    private fun cancelAllTimers() {
        cancelVolumeDebounce()
        cancelAckPoll()
        cancelModeSwitchTimeout()
        cancelMixTrackMissingGrace()
        cancelAllSpeakerAckTimeouts()
    }

    companion object {
        const val DEFAULT_VOLUME_DEBOUNCE_MS: Long = 50L
        const val DEFAULT_SPEAKER_ACK_TIMEOUT_MS: Long = 3_000L
        const val DEFAULT_MODE_SWITCH_TIMEOUT_MS: Long = 3_000L
        const val DEFAULT_MIX_TRACK_MISSING_GRACE_MS: Long = 3_000L
        const val DEFAULT_ACK_POLL_INTERVAL_MS: Long = 50L
    }
}
