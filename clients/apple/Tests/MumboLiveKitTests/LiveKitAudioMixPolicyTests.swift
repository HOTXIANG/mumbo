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

    func testHotSwitchAntiDoubleAudioPreMuteAndMixerVolumeMuting() {
        let directSwitchingToMixed = MumboDownlinkAudioRouting(
            mode: .direct,
            reason: .clientOverride,
            mixerIdentity: "mumbo-mixer",
            mixTrackName: "mumbo-mix:alice",
            subscribedRawIdentities: [],
            locallyRoutedIdentities: ["bob", "carol"],
            locallyMutedForFoldIdentities: [],
            subscribeMixTrack: true,
            muteMixTrackPlayout: true,
            status: .defaultDirect
        )
        let mixedWithBobSplit = mixedRouting(mixTrackName: "mumbo-mix:alice", splitIdentities: ["bob"])
        let directNoMix = MumboDownlinkAudioRouting(
            mode: .direct,
            reason: .clientOverride,
            mixerIdentity: "mumbo-mixer",
            mixTrackName: "mumbo-mix:alice",
            subscribedRawIdentities: [],
            locallyRoutedIdentities: ["bob", "carol"],
            locallyMutedForFoldIdentities: [],
            subscribeMixTrack: false,
            muteMixTrackPlayout: false,
            status: .defaultDirect
        )

        // 1) Mixed -> Direct: subscribeMixTrack is false -> volumeRoute MUST mute mumbo-mix:<self> immediately!
        XCTAssertEqual(
            LiveKitAudioMixPolicy.volumeRoute(for: "mumbo-mixer", isStreamAudio: false, routing: directNoMix),
            .serverMixTrack(mutedForTransition: true)
        )
        XCTAssertTrue(
            LiveKitAudioMixPolicy.needsSubscriptionReconciliation(from: mixedWithBobSplit, to: directNoMix)
        )
        XCTAssertTrue(
            LiveKitAudioMixPolicy.shouldPreMuteBeforeUnsubscribe(
                participantIdentity: "mumbo-mixer",
                publicationName: "mumbo-mix:alice",
                isStreamAudio: false,
                isCurrentlySubscribed: true,
                routing: directNoMix
            )
        )
        XCTAssertFalse(
            LiveKitAudioMixPolicy.shouldPreMuteBeforeUnsubscribe(
                participantIdentity: "carol",
                publicationName: "microphone",
                isStreamAudio: false,
                isCurrentlySubscribed: true,
                routing: directNoMix
            )
        )

        // 2) Direct -> Mixed completion: must require async subscription sync, synchronously pre-mute non-split
        //    carol raw track (NOT split bob, NOT mix track), and hold mix track muted until unsubscribes finish!
        XCTAssertTrue(
            LiveKitAudioMixPolicy.needsSubscriptionReconciliation(from: directSwitchingToMixed, to: mixedWithBobSplit)
        )
        XCTAssertTrue(
            LiveKitAudioMixPolicy.shouldHoldMixTrackMutedDuringReconciliation(
                from: directSwitchingToMixed,
                to: mixedWithBobSplit
            )
        )
        XCTAssertTrue(
            LiveKitAudioMixPolicy.shouldPreMuteBeforeUnsubscribe(
                participantIdentity: "carol",
                publicationName: "microphone",
                isStreamAudio: false,
                isCurrentlySubscribed: true,
                routing: mixedWithBobSplit
            )
        )
        XCTAssertFalse(
            LiveKitAudioMixPolicy.shouldPreMuteBeforeUnsubscribe(
                participantIdentity: "bob",
                publicationName: "microphone",
                isStreamAudio: false,
                isCurrentlySubscribed: true,
                routing: mixedWithBobSplit
            )
        )
        XCTAssertFalse(
            LiveKitAudioMixPolicy.shouldPreMuteBeforeUnsubscribe(
                participantIdentity: "mumbo-mixer",
                publicationName: "mumbo-mix:alice",
                isStreamAudio: false,
                isCurrentlySubscribed: true,
                routing: mixedWithBobSplit
            )
        )
    }

    func testDidUnpublishAlwaysEmitsWhileStaleDidUnsubscribeOnResubscribedTrackIsIgnored() {
        // Remote unpublish always reports track loss regardless of local subscription flag.
        XCTAssertTrue(
            LiveKitAudioMixPolicy.shouldEmitTrackUnsubscribedEvent(
                isUnpublish: true,
                isCurrentlySubscribed: true
            )
        )
        XCTAssertTrue(
            LiveKitAudioMixPolicy.shouldEmitTrackUnsubscribedEvent(
                isUnpublish: true,
                isCurrentlySubscribed: false
            )
        )
        // Genuine local/SFU unsubscribe where publication is now unsubscribed -> emits.
        XCTAssertTrue(
            LiveKitAudioMixPolicy.shouldEmitTrackUnsubscribedEvent(
                isUnpublish: false,
                isCurrentlySubscribed: false
            )
        )
        // Delayed stale didUnsubscribeTrack callback arriving AFTER rapid Mixed -> Direct -> Mixed re-subscribe -> ignored!
        XCTAssertFalse(
            LiveKitAudioMixPolicy.shouldEmitTrackUnsubscribedEvent(
                isUnpublish: false,
                isCurrentlySubscribed: true
            )
        )
        // Out-of-order didUnpublishTrack for an old SID while a same-name replacement track is already subscribed -> ignored!
        XCTAssertFalse(
            LiveKitAudioMixPolicy.shouldEmitTrackUnsubscribedEvent(
                isUnpublish: true,
                isCurrentlySubscribed: false,
                hasSubscribedReplacementTrack: true
            )
        )
    }

    func testReconcileStateResetAndGenerationGuardedDeferNeverLeakMutedMixTrackAcrossChannelSwitches() {
        var state = MumboAudioSubscriptionReconcileState()
        XCTAssertFalse(state.holdMixTrackMuted)

        // 1. Direct -> Mixed on old room engages holdMixTrackMuted under gen1.
        let gen1 = state.beginReconciliation(holdMixTrackMuted: true)
        XCTAssertTrue(state.holdMixTrackMuted)

        // 2. Channel switch connect()/disconnect()/rollback calls reset() -> immediately clears holdMixTrackMuted!
        state.reset()
        XCTAssertFalse(state.holdMixTrackMuted)
        XCTAssertNotEqual(state.generation, gen1)

        // 3. New room starts a fresh Direct -> Mixed reconciliation under gen2.
        let gen2 = state.beginReconciliation(holdMixTrackMuted: true)
        XCTAssertTrue(state.holdMixTrackMuted)

        // 4. Stale gen1 task exiting early via defer MUST NOT clear gen2's active holdMixTrackMuted!
        state.finishReconciliation(generation: gen1)
        XCTAssertTrue(state.holdMixTrackMuted)

        // 5. gen2 exiting (either normally or via early-return defer) clears holdMixTrackMuted cleanly.
        state.finishReconciliation(generation: gen2)
        XCTAssertFalse(state.holdMixTrackMuted)

        // 6. Single-speaker fold in steady Mixed mode MUST NOT hold mumbo-mix:<self> muted (zero dip for other speakers).
        let mixedWithBobSplit = mixedRouting(mixTrackName: "mumbo-mix:alice", splitIdentities: ["bob"])
        let mixedNoSplits = mixedRouting(mixTrackName: "mumbo-mix:alice", splitIdentities: [])
        XCTAssertFalse(
            LiveKitAudioMixPolicy.shouldHoldMixTrackMutedDuringReconciliation(
                from: mixedWithBobSplit,
                to: mixedNoSplits
            )
        )
    }
}
