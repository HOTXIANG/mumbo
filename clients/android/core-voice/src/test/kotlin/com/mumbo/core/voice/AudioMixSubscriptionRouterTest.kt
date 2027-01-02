package com.mumbo.core.voice

import com.mumbo.core.network.AudioMixReason
import com.mumbo.core.network.DownlinkAudioMode
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

class AudioMixSubscriptionRouterTest {

    private fun mixedRouting(
        mixTrackName: String = "mumbo-mix:alice",
        splitIdentities: Set<String> = emptySet(),
        locallyMutedForFold: Set<String> = emptySet(),
        subscribeMixTrack: Boolean = true,
        muteMixTrackPlayout: Boolean = false,
    ): DownlinkAudioRouting = DownlinkAudioRouting(
        mode = DownlinkAudioMode.Mixed,
        reason = AudioMixReason.Default,
        mixerIdentity = "mumbo-mixer",
        mixTrackName = mixTrackName,
        subscribedRawIdentities = splitIdentities,
        locallyRoutedIdentities = splitIdentities + locallyMutedForFold,
        locallyMutedForFoldIdentities = locallyMutedForFold,
        subscribeMixTrack = subscribeMixTrack,
        muteMixTrackPlayout = muteMixTrackPlayout,
        status = DownlinkAudioStatus(
            mode = DownlinkAudioMode.Mixed,
            reason = AudioMixReason.Default,
            mixerIdentity = "mumbo-mixer",
            mixTrackName = mixTrackName,
            mixedTrackCount = 1,
            splitCount = splitIdentities.size,
            splitIdentities = splitIdentities,
            isMixerHealthy = true,
            serverSupportsAudioMix = true,
        ),
    )

    private fun directRouting(
        subscribeMixTrack: Boolean = false,
        muteMixTrackPlayout: Boolean = false,
    ): DownlinkAudioRouting = DownlinkAudioRouting(
        mode = DownlinkAudioMode.Direct,
        reason = AudioMixReason.ClientOverride,
        mixerIdentity = "mumbo-mixer",
        mixTrackName = "mumbo-mix:alice",
        subscribeMixTrack = subscribeMixTrack,
        muteMixTrackPlayout = muteMixTrackPlayout,
        status = DownlinkAudioStatus(
            mode = DownlinkAudioMode.Direct,
            reason = AudioMixReason.ClientOverride,
            mixerIdentity = "mumbo-mixer",
            mixTrackName = "mumbo-mix:alice",
            isMixerHealthy = true,
            serverSupportsAudioMix = true,
        ),
    )

    @Test
    fun `isMixerServiceParticipant matches hidden mixer identity strictly`() {
        assertTrue(AudioMixSubscriptionRouter.isMixerServiceParticipant("mumbo-mixer"))
        assertFalse(AudioMixSubscriptionRouter.isMixerServiceParticipant("MUMBO-MIXER"))
        assertFalse(AudioMixSubscriptionRouter.isMixerServiceParticipant("mumbo-mixer-2"))
        assertFalse(AudioMixSubscriptionRouter.isMixerServiceParticipant("alice"))
        assertFalse(AudioMixSubscriptionRouter.isMixerServiceParticipant(null))
        assertFalse(AudioMixSubscriptionRouter.isMixerServiceParticipant(""))
    }

    @Test
    fun `ruling 1861 checks mixer identity BEFORE track source so mumbo-mix Microphone tracks route strictly by listener identity`() {
        val mixed = mixedRouting(mixTrackName = "mumbo-mix:alice", splitIdentities = setOf("bob"))

        // Own mix track published with MICROPHONE source -> MUST subscribe.
        assertTrue(
            AudioMixSubscriptionRouter.shouldSubscribeAudioPublication(
                participantIdentity = "mumbo-mixer",
                publicationName = "mumbo-mix:alice",
                sourceKind = AudioMixTrackSourceKind.MICROPHONE,
                isStreamAudio = false,
                routing = mixed,
            ),
        )
        // Another listener's mix track -> NEVER subscribe (even if flagged as stream audio or MICROPHONE).
        assertFalse(
            AudioMixSubscriptionRouter.shouldSubscribeAudioPublication(
                participantIdentity = "mumbo-mixer",
                publicationName = "mumbo-mix:bob",
                sourceKind = AudioMixTrackSourceKind.MICROPHONE,
                isStreamAudio = true,
                routing = mixed,
            ),
        )
        // Mixer participant is NEVER classified as stream audio regardless of source.
        assertFalse(
            AudioMixSubscriptionRouter.isStreamAudioPublication(
                participantIdentity = "mumbo-mixer",
                sourceKind = AudioMixTrackSourceKind.SCREEN_SHARE_AUDIO,
                hasStreamAudioOverride = true,
                hasWatchedVideoStreamOverride = true,
                isWhipParticipant = true,
            ),
        )
        // In Direct mode with subscribeMixTrack=false, mixer's MICROPHONE track MUST NOT be subscribed!
        assertFalse(
            AudioMixSubscriptionRouter.shouldSubscribeAudioPublication(
                participantIdentity = "mumbo-mixer",
                publicationName = "mumbo-mix:alice",
                sourceKind = AudioMixTrackSourceKind.MICROPHONE,
                isStreamAudio = false,
                routing = directRouting(subscribeMixTrack = false),
            ),
        )
    }

    @Test
    fun `Mixed mode subscribes only mumbo-mix self plus splitIdentities plus watched stream audio`() {
        val routing = mixedRouting(mixTrackName = "mumbo-mix:alice", splitIdentities = setOf("bob"))

        assertTrue(
            AudioMixSubscriptionRouter.shouldSubscribeAudioPublication(
                participantIdentity = "mumbo-mixer",
                publicationName = "mumbo-mix:alice",
                sourceKind = AudioMixTrackSourceKind.MICROPHONE,
                isStreamAudio = false,
                routing = routing,
            ),
        )
        assertTrue(
            AudioMixSubscriptionRouter.shouldSubscribeAudioPublication(
                participantIdentity = "bob",
                publicationName = "microphone",
                sourceKind = AudioMixTrackSourceKind.MICROPHONE,
                isStreamAudio = false,
                routing = routing,
            ),
        )
        assertFalse(
            AudioMixSubscriptionRouter.shouldSubscribeAudioPublication(
                participantIdentity = "maya",
                publicationName = "microphone",
                sourceKind = AudioMixTrackSourceKind.MICROPHONE,
                isStreamAudio = false,
                routing = routing,
            ),
        )
        assertTrue(
            AudioMixSubscriptionRouter.shouldSubscribeAudioPublication(
                participantIdentity = "maya",
                publicationName = "screen-audio",
                sourceKind = AudioMixTrackSourceKind.SCREEN_SHARE_AUDIO,
                isStreamAudio = true,
                routing = routing,
            ),
        )
        assertTrue(
            AudioMixSubscriptionRouter.shouldSubscribeAudioPublication(
                participantIdentity = "whip-obs-1",
                publicationName = "audio",
                sourceKind = AudioMixTrackSourceKind.UNKNOWN,
                isStreamAudio = true,
                routing = routing,
            ),
        )
    }

    @Test
    fun `volumeRoute keeps non-split speakers server-managed and routes mix split fold and stream locally`() {
        val routing = mixedRouting(
            splitIdentities = setOf("bob"),
            locallyMutedForFold = setOf("carol"),
            muteMixTrackPlayout = false,
        )

        assertEquals(
            AudioMixVolumeRoute.ServerMixTrack(mutedForTransition = false),
            AudioMixSubscriptionRouter.volumeRoute("mumbo-mixer", isStreamAudio = false, routing = routing),
        )
        assertEquals(
            AudioMixVolumeRoute.LocalTrack(mutedForFold = false),
            AudioMixSubscriptionRouter.volumeRoute("bob", isStreamAudio = false, routing = routing),
        )
        assertEquals(
            AudioMixVolumeRoute.LocalTrack(mutedForFold = true),
            AudioMixSubscriptionRouter.volumeRoute("carol", isStreamAudio = false, routing = routing),
        )
        assertEquals(
            AudioMixVolumeRoute.ServerManagedDoNotTouch,
            AudioMixSubscriptionRouter.volumeRoute("maya", isStreamAudio = false, routing = routing),
        )
        assertEquals(
            AudioMixVolumeRoute.StreamAudio,
            AudioMixSubscriptionRouter.volumeRoute("maya", isStreamAudio = true, routing = routing),
        )

        assertFalse(AudioMixSubscriptionRouter.shouldApplyLocalPlayoutUpdateOnVolumeMutation("maya", routing))
        assertTrue(AudioMixSubscriptionRouter.shouldApplyLocalPlayoutUpdateOnVolumeMutation("bob", routing))
        assertTrue(AudioMixSubscriptionRouter.shouldApplyLocalPlayoutUpdateOnVolumeMutation("carol", routing))

        assertEquals(0.0, AudioMixSubscriptionRouter.resolvedMixTrackVolume(isDeafened = true, mutedForTransition = false), 0.0)
        assertEquals(0.0, AudioMixSubscriptionRouter.resolvedMixTrackVolume(isDeafened = false, mutedForTransition = true), 0.0)
        assertEquals(1.0, AudioMixSubscriptionRouter.resolvedMixTrackVolume(isDeafened = false, mutedForTransition = false), 0.0)
        assertEquals(
            2.25,
            AudioMixSubscriptionRouter.resolvedLocalTrackVolume(
                isDeafened = false,
                mutedForFold = false,
                isLocallyMuted = false,
                volume = 2.25f,
            ),
            0.001,
        )
        assertEquals(
            0.0,
            AudioMixSubscriptionRouter.resolvedLocalTrackVolume(
                isDeafened = false,
                mutedForFold = true,
                isLocallyMuted = false,
                volume = 2.25f,
            ),
            0.0,
        )
    }

    @Test
    fun `transition reconciliation guards hold mix muted during Direct to Mixed and reset across channel switches`() {
        val direct = directRouting(subscribeMixTrack = true, muteMixTrackPlayout = true)
        val mixed = mixedRouting(subscribeMixTrack = true, muteMixTrackPlayout = false)

        assertTrue(AudioMixSubscriptionRouter.needsSubscriptionReconciliation(direct, mixed))
        assertTrue(AudioMixSubscriptionRouter.shouldHoldMixTrackMutedDuringReconciliation(direct, mixed))
        assertTrue(
            AudioMixSubscriptionRouter.shouldPreMuteBeforeUnsubscribe(
                participantIdentity = "maya",
                publicationName = "mic",
                isStreamAudio = false,
                isCurrentlySubscribed = true,
                routing = mixed,
            ),
        )

        val reconcileState = AudioSubscriptionReconcileState()
        val gen1 = reconcileState.beginReconciliation(holdMixTrackMuted = true)
        assertTrue(reconcileState.holdMixTrackMuted)

        // Reset across channel switch invalidates gen1 and clears hold immediately.
        reconcileState.reset()
        assertFalse(reconcileState.holdMixTrackMuted)

        // Late finish from gen1 cannot mutate newer state.
        val gen2 = reconcileState.beginReconciliation(holdMixTrackMuted = true)
        reconcileState.finishReconciliation(gen1)
        assertTrue(reconcileState.holdMixTrackMuted)
        reconcileState.finishReconciliation(gen2)
        assertFalse(reconcileState.holdMixTrackMuted)
    }

    @Test
    fun `shouldEmitTrackUnsubscribedEvent distinguishes TrackUnpublished from delayed TrackUnsubscribed`() {
        // Delayed TrackUnsubscribed when track is already re-subscribed -> suppress!
        assertFalse(
            AudioMixSubscriptionRouter.shouldEmitTrackUnsubscribedEvent(
                isUnpublish = false,
                isCurrentlySubscribed = true,
                hasSubscribedReplacementTrack = false,
            ),
        )
        // TrackUnsubscribed when truly unsubscribed and no replacement -> emit.
        assertTrue(
            AudioMixSubscriptionRouter.shouldEmitTrackUnsubscribedEvent(
                isUnpublish = false,
                isCurrentlySubscribed = false,
                hasSubscribedReplacementTrack = false,
            ),
        )
        // TrackUnpublished with same-name subscribed replacement (different SID) -> suppress!
        assertFalse(
            AudioMixSubscriptionRouter.shouldEmitTrackUnsubscribedEvent(
                isUnpublish = true,
                isCurrentlySubscribed = false,
                hasSubscribedReplacementTrack = true,
            ),
        )
        // TrackUnpublished without replacement -> emit.
        assertTrue(
            AudioMixSubscriptionRouter.shouldEmitTrackUnsubscribedEvent(
                isUnpublish = true,
                isCurrentlySubscribed = true,
                hasSubscribedReplacementTrack = false,
            ),
        )
    }
}
