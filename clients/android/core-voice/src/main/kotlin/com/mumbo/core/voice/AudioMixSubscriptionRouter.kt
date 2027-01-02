package com.mumbo.core.voice

import com.mumbo.core.network.AudioMixDescriptor
import com.mumbo.core.network.AudioMixReason
import com.mumbo.core.network.AudioMixSyncState
import com.mumbo.core.network.DownlinkAudioMode

/**
 * Snapshot of active server-mixed downlink audio state exposed by [VoiceTransport]
 * and surfaced in Audio Settings, Participant Audio Sheet, and Connection Stats.
 */
data class DownlinkAudioStatus(
    val mode: DownlinkAudioMode = DownlinkAudioMode.Direct,
    val reason: AudioMixReason = AudioMixReason.MixerUnavailable,
    val mixerIdentity: String = AudioMixDescriptor.DEFAULT_MIXER_IDENTITY,
    val mixTrackName: String = "",
    val sampleRateHz: Int = AudioMixDescriptor.DEFAULT_SAMPLE_RATE_HZ,
    val channels: Int = AudioMixDescriptor.DEFAULT_CHANNELS,
    val mixedTrackCount: Int = 0,
    val splitCount: Int = 0,
    val directTrackCount: Int = 0,
    val splitIdentities: Set<String> = emptySet(),
    val pendingSplitIdentities: Set<String> = emptySet(),
    val failedSplitIdentities: Map<String, String> = emptyMap(),
    val isModeSwitchInFlight: Boolean = false,
    val syncState: AudioMixSyncState = AudioMixSyncState.Unavailable,
    val revision: Long = 0L,
    val appliedRevision: Long = 0L,
    val isMixerHealthy: Boolean = false,
    val serverSupportsAudioMix: Boolean = false,
    val isE2EEChannel: Boolean = false,
) {
    companion object {
        val DEFAULT_DIRECT = DownlinkAudioStatus()
    }
}

/**
 * Declarative downlink audio routing directive delivered to [VoiceTransport].
 */
data class DownlinkAudioRouting(
    val mode: DownlinkAudioMode = DownlinkAudioMode.Direct,
    val reason: AudioMixReason = AudioMixReason.MixerUnavailable,
    val mixerIdentity: String = AudioMixDescriptor.DEFAULT_MIXER_IDENTITY,
    val mixTrackName: String = "",
    val subscribedRawIdentities: Set<String> = emptySet(),
    val locallyRoutedIdentities: Set<String> = emptySet(),
    val locallyMutedForFoldIdentities: Set<String> = emptySet(),
    val subscribeMixTrack: Boolean = false,
    val muteMixTrackPlayout: Boolean = false,
    val status: DownlinkAudioStatus = DownlinkAudioStatus.DEFAULT_DIRECT,
) {
    companion object {
        val DEFAULT_DIRECT = DownlinkAudioRouting()
    }
}

/**
 * Transport-originated downlink audio-mix lifecycle events forwarded back to the coordinator.
 */
sealed interface DownlinkAudioTransportEvent {
    data class MixTrackSubscribed(val trackName: String) : DownlinkAudioTransportEvent
    data class MixTrackUnsubscribed(val trackName: String) : DownlinkAudioTransportEvent
    data class MixerParticipantLeft(val identity: String) : DownlinkAudioTransportEvent
    data class RemoteParticipantJoined(val identity: String) : DownlinkAudioTransportEvent
    data class RemoteParticipantLeft(val identity: String) : DownlinkAudioTransportEvent
    data class RawTrackSubscribed(val identity: String) : DownlinkAudioTransportEvent
    data class RawTrackUnsubscribed(val identity: String) : DownlinkAudioTransportEvent
    data object RoomDisconnected : DownlinkAudioTransportEvent
}

/**
 * Local playout volume routing classification for a remote audio publication.
 */
sealed interface AudioMixVolumeRoute {
    /** Screen-share audio or WHIP/ingress stream audio (independent of voice mix). */
    data object StreamAudio : AudioMixVolumeRoute

    /** Hidden `mumbo-mixer` per-listener mix track (`mumbo-mix:<self>`). */
    data class ServerMixTrack(val mutedForTransition: Boolean) : AudioMixVolumeRoute

    /** Raw human microphone track routed locally (Direct mode, split speaker, or folding speaker). */
    data class LocalTrack(val mutedForFold: Boolean) : AudioMixVolumeRoute

    /** Non-split speaker in Mixed mode: server applies volume/mute; NEVER write `RemoteAudioTrack.setVolume`. */
    data object ServerManagedDoNotTouch : AudioMixVolumeRoute
}

/**
 * LiveKit-SDK-free track source classification for pure unit testing of [AudioMixSubscriptionRouter].
 */
enum class AudioMixTrackSourceKind {
    MICROPHONE,
    SCREEN_SHARE_AUDIO,
    UNKNOWN,
    OTHER,
}

/**
 * Local per-participant gain/mute preference mirrored into [VoiceTransport] for Direct and split speakers.
 */
data class ParticipantLocalAudioPref(
    val volume: Float = 1.0f,
    val isLocallyMuted: Boolean = false,
)

/**
 * Pure, LiveKit-SDK-free routing and exclusion policy for ADR-0009 server-mixed downlink audio.
 *
 * Critical ordering invariant (ADR-0009 + ruling #1861):
 * `mumbo-mixer` publishes `mumbo-mix:<listener_identity>` with `Track.Source.MICROPHONE`.
 * Every routing and stream-classification check MUST inspect [isMixerServiceParticipant] FIRST
 * before inspecting track source or human microphone / WHIP rules.
 */
object AudioMixSubscriptionRouter {

    /**
     * Exact case-sensitive match identifying the hidden `mumbo-mixer` service participant.
     */
    fun isMixerServiceParticipant(
        identity: String?,
        mixerIdentity: String = AudioMixDescriptor.DEFAULT_MIXER_IDENTITY,
    ): Boolean {
        if (identity.isNullOrEmpty()) return false
        val effectiveMixer = mixerIdentity.trim().ifEmpty { AudioMixDescriptor.DEFAULT_MIXER_IDENTITY }
        return identity == effectiveMixer
    }

    /**
     * Classifies whether a remote audio publication is stream audio (screen-share audio or WHIP/ingress).
     * Always evaluates [isMixerServiceParticipant] FIRST so mixer tracks are never misclassified.
     */
    fun isStreamAudioPublication(
        participantIdentity: String?,
        sourceKind: AudioMixTrackSourceKind,
        hasStreamAudioOverride: Boolean,
        hasWatchedVideoStreamOverride: Boolean,
        isWhipParticipant: Boolean,
        mixerIdentity: String = AudioMixDescriptor.DEFAULT_MIXER_IDENTITY,
    ): Boolean {
        if (isMixerServiceParticipant(participantIdentity, mixerIdentity)) {
            return false
        }
        return sourceKind == AudioMixTrackSourceKind.SCREEN_SHARE_AUDIO ||
            hasStreamAudioOverride ||
            (sourceKind == AudioMixTrackSourceKind.UNKNOWN && (hasWatchedVideoStreamOverride || isWhipParticipant))
    }

    /**
     * Determines whether a remote audio publication should be subscribed under [routing].
     *
     * Ordering (ruling #1861):
     * 1. Mixer identity match FIRST (before [sourceKind] or [isStreamAudio]) -> subscribe strictly
     *    when `routing.subscribeMixTrack && publicationName == routing.mixTrackName`.
     * 2. Stream audio (`SCREEN_SHARE_AUDIO` / WHIP) -> subscribe (preserves watched stream audio).
     * 3. Human remote audio:
     *    - `Direct` -> subscribe all.
     *    - `Mixed` -> subscribe ONLY when `participantIdentity in routing.subscribedRawIdentities`.
     */
    fun shouldSubscribeAudioPublication(
        participantIdentity: String?,
        publicationName: String,
        sourceKind: AudioMixTrackSourceKind = AudioMixTrackSourceKind.MICROPHONE,
        isStreamAudio: Boolean = false,
        routing: DownlinkAudioRouting,
    ): Boolean {
        // 1. Mixer participant check ALWAYS runs first (ruling #1861: mumbo-mix:<L> uses MICROPHONE source).
        if (isMixerServiceParticipant(participantIdentity, routing.mixerIdentity)) {
            if (!routing.subscribeMixTrack || routing.mixTrackName.isEmpty()) {
                return false
            }
            return publicationName == routing.mixTrackName
        }

        // 2. Preserve stream audio (screen-share audio / WHIP).
        if (isStreamAudio || sourceKind == AudioMixTrackSourceKind.SCREEN_SHARE_AUDIO) {
            return true
        }

        // 3. Human remote microphone routing.
        return when (routing.mode) {
            DownlinkAudioMode.Direct -> true
            DownlinkAudioMode.Mixed -> {
                !participantIdentity.isNullOrEmpty() &&
                    participantIdentity in routing.subscribedRawIdentities
            }
        }
    }

    /**
     * Determines how local playout volume updates apply to a remote audio publication under [routing].
     */
    fun volumeRoute(
        participantIdentity: String?,
        isStreamAudio: Boolean,
        routing: DownlinkAudioRouting,
    ): AudioMixVolumeRoute {
        if (isMixerServiceParticipant(participantIdentity, routing.mixerIdentity)) {
            return AudioMixVolumeRoute.ServerMixTrack(
                mutedForTransition = !routing.subscribeMixTrack || routing.muteMixTrackPlayout,
            )
        }
        if (isStreamAudio) {
            return AudioMixVolumeRoute.StreamAudio
        }
        return when (routing.mode) {
            DownlinkAudioMode.Direct -> AudioMixVolumeRoute.LocalTrack(mutedForFold = false)
            DownlinkAudioMode.Mixed -> {
                if (participantIdentity.isNullOrEmpty()) {
                    AudioMixVolumeRoute.ServerManagedDoNotTouch
                } else if (participantIdentity in routing.locallyMutedForFoldIdentities) {
                    AudioMixVolumeRoute.LocalTrack(mutedForFold = true)
                } else if (
                    participantIdentity in routing.locallyRoutedIdentities ||
                    participantIdentity in routing.subscribedRawIdentities
                ) {
                    AudioMixVolumeRoute.LocalTrack(mutedForFold = false)
                } else {
                    AudioMixVolumeRoute.ServerManagedDoNotTouch
                }
            }
        }
    }

    /**
     * Returns `true` when a user-initiated volume or local-mute change for [participantIdentity]
     * should trigger a local `RemoteAudioTrack.setVolume(...)` update.
     * Non-split speakers in Mixed mode return `false` so unsubscribed/server-mixed raw tracks are never touched.
     */
    fun shouldApplyLocalPlayoutUpdateOnVolumeMutation(
        participantIdentity: String,
        routing: DownlinkAudioRouting,
    ): Boolean = when (volumeRoute(participantIdentity, isStreamAudio = false, routing = routing)) {
        is AudioMixVolumeRoute.LocalTrack -> true
        AudioMixVolumeRoute.ServerManagedDoNotTouch,
        is AudioMixVolumeRoute.ServerMixTrack,
        AudioMixVolumeRoute.StreamAudio,
        -> false
    }

    fun resolvedMixTrackVolume(
        isDeafened: Boolean,
        mutedForTransition: Boolean,
    ): Double = if (isDeafened || mutedForTransition) 0.0 else 1.0

    fun resolvedLocalTrackVolume(
        isDeafened: Boolean,
        mutedForFold: Boolean,
        isLocallyMuted: Boolean,
        volume: Float,
    ): Double {
        if (isDeafened || mutedForFold || isLocallyMuted || !volume.isFinite()) {
            return 0.0
        }
        return volume.coerceIn(0f, 3f).toDouble()
    }

    fun needsSubscriptionReconciliation(
        previous: DownlinkAudioRouting,
        next: DownlinkAudioRouting,
    ): Boolean = previous.mode != next.mode ||
        previous.subscribeMixTrack != next.subscribeMixTrack ||
        previous.mixTrackName != next.mixTrackName ||
        previous.subscribedRawIdentities != next.subscribedRawIdentities

    /**
     * Returns `true` when a currently subscribed remote audio publication is no longer desired
     * under [routing] and must be muted to `0.0` synchronously before unsubscribe completes.
     */
    fun shouldPreMuteBeforeUnsubscribe(
        participantIdentity: String?,
        publicationName: String,
        sourceKind: AudioMixTrackSourceKind = AudioMixTrackSourceKind.MICROPHONE,
        isStreamAudio: Boolean,
        isCurrentlySubscribed: Boolean,
        routing: DownlinkAudioRouting,
    ): Boolean {
        if (!isCurrentlySubscribed) return false
        return !shouldSubscribeAudioPublication(
            participantIdentity = participantIdentity,
            publicationName = publicationName,
            sourceKind = sourceKind,
            isStreamAudio = isStreamAudio,
            routing = routing,
        )
    }

    /**
     * Returns `true` when `mumbo-mix:<self>` must stay muted until asynchronous subscription
     * reconciliation finishes unsubscribing non-split raw tracks (prevents double audio during
     * `Direct -> Mixed` completion).
     */
    fun shouldHoldMixTrackMutedDuringReconciliation(
        previous: DownlinkAudioRouting,
        next: DownlinkAudioRouting,
    ): Boolean = (previous.mode == DownlinkAudioMode.Direct && next.mode == DownlinkAudioMode.Mixed) ||
        !next.subscribeMixTrack ||
        next.muteMixTrackPlayout

    /**
     * Distinguishes `TrackUnpublished` ([isUnpublish] = true, emits unless a same-name replacement
     * track with a different SID is already subscribed) from `TrackUnsubscribed` ([isUnpublish] = false,
     * emits ONLY when `!isCurrentlySubscribed` and no replacement is subscribed, preventing delayed
     * unsubscribe callbacks during rapid `Mixed -> Direct -> Mixed` switches from clearing a healthy mix track).
     */
    fun shouldEmitTrackUnsubscribedEvent(
        isUnpublish: Boolean,
        isCurrentlySubscribed: Boolean,
        hasSubscribedReplacementTrack: Boolean = false,
    ): Boolean {
        if (hasSubscribedReplacementTrack) return false
        return isUnpublish || !isCurrentlySubscribed
    }
}

/**
 * Generation-guarded state tracking whether `mumbo-mix:<self>` playout must remain muted
 * while subscription reconciliation unsubscribes non-split raw tracks.
 * Must be [reset] across channel switches, connect failures, disconnects, and room disconnects
 * so a superseded reconciliation can never leak a stuck mute into a new room.
 */
class AudioSubscriptionReconcileState {
    private val lock = Any()
    private var generationValue: Long = 0L
    private var holdMixTrackMutedValue: Boolean = false

    val generation: Long
        get() = synchronized(lock) { generationValue }

    val holdMixTrackMuted: Boolean
        get() = synchronized(lock) { holdMixTrackMutedValue }

    fun beginReconciliation(holdMixTrackMuted: Boolean): Long = synchronized(lock) {
        generationValue += 1L
        if (holdMixTrackMuted) {
            holdMixTrackMutedValue = true
        }
        generationValue
    }

    fun finishReconciliation(token: Long) {
        synchronized(lock) {
            if (generationValue == token) {
                holdMixTrackMutedValue = false
            }
        }
    }

    fun reset() {
        synchronized(lock) {
            generationValue += 1L
            holdMixTrackMutedValue = false
        }
    }
}
