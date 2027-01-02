import Foundation
import MumboCore
import XCTest
@testable import MumboLiveKit

@MainActor
final class LiveKitAudioMixPolicyTests: XCTestCase {
    private func mixedRouting(
        mixTrackName: String = "mumbo-mix:alice",
        splitIdentities: Set<String> = [],
        foldMuted: Set<String> = []
    ) -> MumboDownlinkAudioRouting {
        let status = MumboAudioMixStatus(
            mode: .mixed,
            reason: .default,
            mixerIdentity: "mumbo-mixer",
            mixTrackName: mixTrackName,
            mixedTrackCount: 1,
            splitCount: splitIdentities.count,
            directTrackCount: 0,
            splitIdentities: splitIdentities,
            isMixerHealthy: true,
            serverSupportsAudioMix: true
        )
        return MumboDownlinkAudioRouting(
            mode: .mixed,
            reason: .default,
            mixerIdentity: "mumbo-mixer",
            mixTrackName: mixTrackName,
            subscribedRawIdentities: splitIdentities,
            locallyRoutedIdentities: splitIdentities.union(foldMuted),
            locallyMutedForFoldIdentities: foldMuted,
            subscribeMixTrack: true,
            muteMixTrackPlayout: false,
            status: status
        )
    }

    func testIsMixerServiceParticipantExactCaseSensitiveMatch() {
        XCTAssertTrue(LiveKitVoiceTransport.isMixerServiceParticipant("mumbo-mixer"))
        XCTAssertFalse(LiveKitVoiceTransport.isMixerServiceParticipant("Mumbo-Mixer"))
        XCTAssertFalse(LiveKitVoiceTransport.isMixerServiceParticipant("mumbo-mixer-2"))
        XCTAssertFalse(LiveKitVoiceTransport.isMixerServiceParticipant("alice"))
        XCTAssertFalse(LiveKitVoiceTransport.isMixerServiceParticipant(""))
        XCTAssertFalse(LiveKitVoiceTransport.isMixerServiceParticipant(nil))

        XCTAssertTrue(
            LiveKitVoiceTransport.isMixerServiceParticipant("custom-mixer", mixerIdentity: "custom-mixer")
        )
        XCTAssertFalse(
            LiveKitVoiceTransport.isMixerServiceParticipant("mumbo-mixer", mixerIdentity: "custom-mixer")
        )
    }

    func testMixedSubscriptionPolicyOnlySubscribesSelfMixSplitUsersAndStreamAudio() {
        let routing = mixedRouting(mixTrackName: "mumbo-mix:alice", splitIdentities: ["bob"])

        // Own mix track -> subscribe (even when published with TrackSource::Microphone / checked before stream)
        XCTAssertTrue(
            LiveKitAudioMixPolicy.shouldSubscribeAudioPublication(
                participantIdentity: "mumbo-mixer",
                publicationName: "mumbo-mix:alice",
                isStreamAudio: false,
                routing: routing
            )
        )
        // Another listener's mix track -> NEVER subscribe (even if stream flag were mis-set!)
        XCTAssertFalse(
            LiveKitAudioMixPolicy.shouldSubscribeAudioPublication(
                participantIdentity: "mumbo-mixer",
                publicationName: "mumbo-mix:bob",
                isStreamAudio: false,
                routing: routing
            )
        )
        XCTAssertFalse(
            LiveKitAudioMixPolicy.shouldSubscribeAudioPublication(
                participantIdentity: "mumbo-mixer",
                publicationName: "mumbo-mix:bob",
                isStreamAudio: true,
                routing: routing
            )
        )
        // Split speaker raw mic -> subscribe
        XCTAssertTrue(
            LiveKitAudioMixPolicy.shouldSubscribeAudioPublication(
                participantIdentity: "bob",
                publicationName: "microphone",
                isStreamAudio: false,
                routing: routing
            )
        )
        // Non-split speaker raw mic -> DO NOT subscribe
        XCTAssertFalse(
            LiveKitAudioMixPolicy.shouldSubscribeAudioPublication(
                participantIdentity: "carol",
                publicationName: "microphone",
                isStreamAudio: false,
                routing: routing
            )
        )
        // Stream audio (screenShareAudio / WHIP) -> ALWAYS subscribe
        XCTAssertTrue(
            LiveKitAudioMixPolicy.shouldSubscribeAudioPublication(
                participantIdentity: "carol",
                publicationName: "screen-audio",
                isStreamAudio: true,
                routing: routing
            )
        )
        XCTAssertTrue(
            LiveKitAudioMixPolicy.shouldSubscribeAudioPublication(
                participantIdentity: "whip-obs",
                publicationName: "audio",
                isStreamAudio: true,
                routing: routing
            )
        )
    }

    func testDirectSubscriptionPolicyUnchangedAndHotSwitchTransitionKeepsRawTracks() {
        let directRouting = MumboDownlinkAudioRouting.defaultDirect
        XCTAssertTrue(
            LiveKitAudioMixPolicy.shouldSubscribeAudioPublication(
                participantIdentity: "carol",
                publicationName: "microphone",
                isStreamAudio: false,
                routing: directRouting
            )
        )
        XCTAssertFalse(
            LiveKitAudioMixPolicy.shouldSubscribeAudioPublication(
                participantIdentity: "mumbo-mixer",
                publicationName: "mumbo-mix:alice",
                isStreamAudio: false,
                routing: directRouting
            )
        )

        // During direct -> mixed transition: mode is still .direct, subscribeMixTrack is true, muteMixTrackPlayout is true.
        let switchingRouting = MumboDownlinkAudioRouting(
            mode: .direct,
            reason: .clientOverride,
            mixerIdentity: "mumbo-mixer",
            mixTrackName: "mumbo-mix:alice",
            subscribedRawIdentities: [],
            locallyRoutedIdentities: ["carol"],
            locallyMutedForFoldIdentities: [],
            subscribeMixTrack: true,
            muteMixTrackPlayout: true,
            status: .defaultDirect
        )
        XCTAssertTrue(
            LiveKitAudioMixPolicy.shouldSubscribeAudioPublication(
                participantIdentity: "mumbo-mixer",
                publicationName: "mumbo-mix:alice",
                isStreamAudio: false,
                routing: switchingRouting
            )
        )
        XCTAssertTrue(
            LiveKitAudioMixPolicy.shouldSubscribeAudioPublication(
                participantIdentity: "carol",
                publicationName: "microphone",
                isStreamAudio: false,
                routing: switchingRouting
            )
        )
    }

    func testVolumeRoutingNeverTouchesNonSplitRemoteAudioTrack() {
        let routing = mixedRouting(splitIdentities: ["bob"], foldMuted: ["dave"])

        // Non-split speaker -> server managed, NEVER write RemoteAudioTrack.volume!
        XCTAssertEqual(
            LiveKitAudioMixPolicy.volumeRoute(for: "carol", isStreamAudio: false, routing: routing),
            .serverManagedDoNotTouch
        )
        XCTAssertFalse(
            LiveKitAudioMixPolicy.shouldApplyLocalPlayoutUpdateOnVolumeMutation(for: "carol", routing: routing)
        )

        // Split speaker -> local track path
        XCTAssertEqual(
            LiveKitAudioMixPolicy.volumeRoute(for: "bob", isStreamAudio: false, routing: routing),
            .localTrack(mutedForFold: false)
        )
        XCTAssertTrue(
            LiveKitAudioMixPolicy.shouldApplyLocalPlayoutUpdateOnVolumeMutation(for: "bob", routing: routing)
        )

        // Folding speaker -> local track muted prior to unsubscribe
        XCTAssertEqual(
            LiveKitAudioMixPolicy.volumeRoute(for: "dave", isStreamAudio: false, routing: routing),
            .localTrack(mutedForFold: true)
        )

        // Mixer track -> unity gain scaled only by deafen & global output volume (0 if transition-muted)
        XCTAssertEqual(
            LiveKitAudioMixPolicy.volumeRoute(for: "mumbo-mixer", isStreamAudio: false, routing: routing),
            .serverMixTrack(mutedForTransition: false)
        )
        XCTAssertEqual(
            LiveKitAudioMixPolicy.resolvedMixTrackVolume(isDeafened: false, mutedForTransition: false, globalOutputVolume: 1.4),
            1.4,
            accuracy: 1e-6
        )
        XCTAssertEqual(
            LiveKitAudioMixPolicy.resolvedMixTrackVolume(isDeafened: true, mutedForTransition: false, globalOutputVolume: 1.4),
            0.0
        )
        XCTAssertEqual(
            LiveKitAudioMixPolicy.resolvedMixTrackVolume(isDeafened: false, mutedForTransition: true, globalOutputVolume: 1.4),
            0.0
        )

        // Direct mode -> all human speakers use local track path
        XCTAssertTrue(
            LiveKitAudioMixPolicy.shouldApplyLocalPlayoutUpdateOnVolumeMutation(for: "carol", routing: .defaultDirect)
        )
    }

    func testSpeakingLevelFusionDisabledForUnsubscribedMixedSpeakers() {
        let routing = mixedRouting(splitIdentities: ["bob"])
        XCTAssertFalse(
            LiveKitAudioMixPolicy.shouldUseLocalAudioLevelFusion(
                for: "carol",
                hasSubscribedAudioTrack: false,
                routing: routing
            )
        )
        XCTAssertTrue(
            LiveKitAudioMixPolicy.shouldUseLocalAudioLevelFusion(
                for: "bob",
                hasSubscribedAudioTrack: true,
                routing: routing
            )
        )
        XCTAssertTrue(
            LiveKitAudioMixPolicy.shouldUseLocalAudioLevelFusion(
                for: "carol",
                hasSubscribedAudioTrack: true,
                routing: .defaultDirect
            )
        )
    }
}
