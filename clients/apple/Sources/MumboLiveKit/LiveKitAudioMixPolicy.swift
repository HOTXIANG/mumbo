import Foundation
import MumboCore

/// Local playout volume routing classification for a remote audio publication in `LiveKitVoiceTransport`.
public enum MumboLiveKitVolumeRoute: Equatable, Sendable {
    /// Screen-share audio or WHIP/ingress stream audio (independent of voice mix & priority ducking).
    case streamAudio
    /// Hidden `mumbo-mixer` per-listener mix track (`mumbo-mix:<self>`): unity gain * global output gain (or 0 if deafened / muted during transition).
    case serverMixTrack(mutedForTransition: Bool)
    /// Raw human microphone track routed locally (Direct mode, split-out speaker, or folding speaker muted prior to unsubscribe).
    case localTrack(mutedForFold: Bool)
    /// Non-split human speaker in Mixed mode: server applies volume/mute inside the mix; NEVER write `RemoteAudioTrack.volume`.
    case serverManagedDoNotTouch
}

/// Pure, LiveKit-SDK-free routing and exclusion policy helpers for ADR-0009 server-mixed downlink audio.
/// Tested directly in `MumboLiveKitTests` without instantiating a live `Room`.
public enum LiveKitAudioMixPolicy {
    /// Returns `true` iff `identity` matches the hidden mixer service participant identity
    /// (case-sensitive exact match on `mixerIdentity`, default `"mumbo-mixer"`).
    public static func isMixerServiceParticipant(
        _ identity: String?,
        mixerIdentity: String = MumboAudioMixInfo.defaultMixerIdentity
    ) -> Bool {
        guard let identity, !identity.isEmpty else { return false }
        let trimmedTarget = mixerIdentity.trimmingCharacters(in: .whitespacesAndNewlines)
        let effectiveMixer = trimmedTarget.isEmpty ? MumboAudioMixInfo.defaultMixerIdentity : trimmedTarget
        return identity == effectiveMixer
    }

    /// Determines whether an audio publication should be subscribed under `routing`.
    ///
    /// **Ordering rule (ADR-0009 + ruling #1861):**
    /// `mumbo-mix:<listener>` is published with `TrackSource::Microphone`, so mixer-identity matching
    /// ALWAYS runs before `isStreamAudio` or human microphone checks to prevent misrouting or
    /// subscribing to another listener's mix track.
    public static func shouldSubscribeAudioPublication(
        participantIdentity: String?,
        publicationName: String,
        isStreamAudio: Bool,
        routing: MumboDownlinkAudioRouting
    ) -> Bool {
        if isMixerServiceParticipant(participantIdentity, mixerIdentity: routing.mixerIdentity) {
            guard routing.subscribeMixTrack, !routing.mixTrackName.isEmpty else {
                return false
            }
            return publicationName == routing.mixTrackName
        }

        if isStreamAudio {
            return true
        }

        switch routing.mode {
        case .direct:
            return true
        case .mixed:
            guard let participantIdentity, !participantIdentity.isEmpty else {
                return false
            }
            return routing.subscribedRawIdentities.contains(participantIdentity)
        }
    }

    /// Determines how playout volume updates apply to a remote audio publication under `routing`.
    public static func volumeRoute(
        for participantIdentity: String?,
        isStreamAudio: Bool,
        routing: MumboDownlinkAudioRouting
    ) -> MumboLiveKitVolumeRoute {
        if isMixerServiceParticipant(participantIdentity, mixerIdentity: routing.mixerIdentity) {
            return .serverMixTrack(mutedForTransition: !routing.subscribeMixTrack || routing.muteMixTrackPlayout)
        }

        if isStreamAudio {
            return .streamAudio
        }

        switch routing.mode {
        case .direct:
            return .localTrack(mutedForFold: false)
        case .mixed:
            guard let participantIdentity, !participantIdentity.isEmpty else {
                return .serverManagedDoNotTouch
            }
            if routing.locallyMutedForFoldIdentities.contains(participantIdentity) {
                return .localTrack(mutedForFold: true)
            }
            if routing.locallyRoutedIdentities.contains(participantIdentity)
                || routing.subscribedRawIdentities.contains(participantIdentity) {
                return .localTrack(mutedForFold: false)
            }
            return .serverManagedDoNotTouch
        }
    }

    /// Returns `true` when local `RemoteAudioTrack.volume` playout updates should be triggered
    /// by a user-initiated volume or local-mute mutation for `participantIdentity`.
    /// For non-split speakers in Mixed mode, returns `false` so `RemoteAudioTrack.volume` is never touched.
    public static func shouldApplyLocalPlayoutUpdateOnVolumeMutation(
        for participantIdentity: String,
        routing: MumboDownlinkAudioRouting
    ) -> Bool {
        switch volumeRoute(for: participantIdentity, isStreamAudio: false, routing: routing) {
        case .localTrack:
            return true
        case .serverManagedDoNotTouch, .serverMixTrack, .streamAudio:
            return false
        }
    }

    /// Resolves playout gain for `mumbo-mix:<self>`: unity gain scaled only by deafen and global output volume
    /// (or `0.0` while muted during a `direct -> mixed` live transition).
    public static func resolvedMixTrackVolume(
        isDeafened: Bool,
        mutedForTransition: Bool,
        globalOutputVolume: Double
    ) -> Double {
        if isDeafened || mutedForTransition {
            return 0.0
        }
        return ParticipantAudioPreference.clampVolume(
            MumboPreferencesStore.clampGlobalOutputVolume(globalOutputVolume)
        )
    }

    /// Returns `true` when remote speaking/metering may use local track `audioLevel` & mix-output fusion.
    /// In Mixed mode, unsubscribed speakers rely strictly on SFU `remote.isSpeaking` / `didUpdateSpeakingParticipants`.
    public static func shouldUseLocalAudioLevelFusion(
        for participantIdentity: String,
        hasSubscribedAudioTrack: Bool,
        routing: MumboDownlinkAudioRouting
    ) -> Bool {
        switch routing.mode {
        case .direct:
            return true
        case .mixed:
            return hasSubscribedAudioTrack && routing.subscribedRawIdentities.contains(participantIdentity)
        }
    }

    /// Returns `true` when updating downlink routing from `previous` to `next` changes the desired audio subscription set
    /// and therefore requires asynchronous subscription reconciliation before unmuting newly active tracks.
    public static func needsSubscriptionReconciliation(
        from previous: MumboDownlinkAudioRouting,
        to next: MumboDownlinkAudioRouting
    ) -> Bool {
        previous.mode != next.mode
            || previous.subscribeMixTrack != next.subscribeMixTrack
            || previous.mixTrackName != next.mixTrackName
            || previous.subscribedRawIdentities != next.subscribedRawIdentities
    }

    /// Returns `true` when a currently subscribed audio publication is no longer desired under `routing`
    /// and must be muted to `0.0` synchronously before asynchronous unsubscribe completes (preventing double audio).
    public static func shouldPreMuteBeforeUnsubscribe(
        participantIdentity: String?,
        publicationName: String,
        isStreamAudio: Bool,
        isCurrentlySubscribed: Bool,
        routing: MumboDownlinkAudioRouting
    ) -> Bool {
        guard isCurrentlySubscribed else { return false }
        return !shouldSubscribeAudioPublication(
            participantIdentity: participantIdentity,
            publicationName: publicationName,
            isStreamAudio: isStreamAudio,
            routing: routing
        )
    }

    /// Returns `true` when `mumbo-mix:<self>` must stay muted until asynchronous subscription reconciliation completes
    /// (for example during `Direct -> Mixed` completion while non-split raw tracks are still being unsubscribed).
    public static func shouldHoldMixTrackMutedDuringReconciliation(
        from previous: MumboDownlinkAudioRouting,
        to next: MumboDownlinkAudioRouting
    ) -> Bool {
        (previous.mode == .direct && next.mode == .mixed)
            || !next.subscribeMixTrack
            || next.muteMixTrackPlayout
    }

    /// Distinguishes `didUnpublishTrack` (`isUnpublish == true`, emits unless a same-name replacement track with a
    /// different SID is already subscribed) from `didUnsubscribeTrack` (`isUnpublish == false`, emits ONLY when
    /// `!isCurrentlySubscribed` so a stale delayed unsubscribe callback during rapid `Mixed -> Direct -> Mixed`
    /// hot-switching never corrupts an already re-subscribed mix track).
    public static func shouldEmitTrackUnsubscribedEvent(
        isUnpublish: Bool,
        isCurrentlySubscribed: Bool,
        hasSubscribedReplacementTrack: Bool = false
    ) -> Bool {
        if hasSubscribedReplacementTrack {
            return false
        }
        return isUnpublish || !isCurrentlySubscribed
    }
}

/// Generation-guarded state tracking whether `mumbo-mix:<self>` playout must remain muted
/// while an asynchronous audio subscription reconciliation is unsubscribing non-split raw tracks.
/// Explicitly reset across `connect()`, connect error rollbacks, `disconnect()`, and room disconnects
/// so a superseded reconciliation task on a previous room can never leak a permanent mute into a new channel.
public struct MumboAudioSubscriptionReconcileState: Equatable, Sendable {
    public private(set) var generation: UInt64 = 0
    public private(set) var holdMixTrackMuted: Bool = false

    public init() {}

    /// Advances the reconciliation generation and optionally engages `holdMixTrackMuted`.
    @discardableResult
    public mutating func beginReconciliation(holdMixTrackMuted shouldHold: Bool) -> UInt64 {
        generation &+= 1
        if shouldHold {
            holdMixTrackMuted = true
        }
        return generation
    }

    /// Clears `holdMixTrackMuted` iff `token` matches the active generation (safe in `defer` on every exit path).
    public mutating func finishReconciliation(generation token: UInt64) {
        guard generation == token else { return }
        holdMixTrackMuted = false
    }

    /// Invalidates any in-flight reconciliation generation and clears `holdMixTrackMuted` immediately.
    public mutating func reset() {
        generation &+= 1
        holdMixTrackMuted = false
    }
}
