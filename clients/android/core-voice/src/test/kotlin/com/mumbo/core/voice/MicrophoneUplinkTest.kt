package com.mumbo.core.voice

import com.mumbo.core.network.AudioProfilePreset
import com.mumbo.core.network.JoinTokenResponse
import io.livekit.android.room.participant.AudioTrackPublishDefaults
import livekit.org.webrtc.RTCStats
import livekit.org.webrtc.RTCStatsReport
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Test

class MicrophoneUplinkTest {
    private val join = JoinTokenResponse(
        "wss://example.test", "synthetic", "room", "room", "id", "name", "expiry",
    )

    private fun feedback(
        n: Long,
        loss: Double = 0.0,
        rtt: Double = 0.04,
        sent: Long = n * 100,
        remoteId: String = "rr",
        ageUs: Long = 100_000,
        stream: String = "mic",
    ): RTCStatsReport {
        val time = n * 2_000_000
        val out = RTCStats(
            time + ageUs, "outbound-rtp", stream,
            mapOf("kind" to "audio", "remoteId" to remoteId, "packetsSent" to sent),
        )
        val remote = RTCStats(
            time, "remote-inbound-rtp", "rr",
            mapOf("localId" to stream, "fractionLost" to loss, "roundTripTime" to rtt),
        )
        val downlink = RTCStats(
            time, "inbound-rtp", "other",
            mapOf("kind" to "audio", "packetsLost" to 100L, "packetsReceived" to 1L),
        )
        return RTCStatsReport(time + ageUs, listOf(out, remote, downlink).associateBy { it.id })
    }

    @Test
    fun `joins honor channel limits and preserve SDK defaults for legacy rooms`() {
        assertEquals(AudioTrackPublishDefaults(), MicrophoneUplink(join).defaults)
        val low = MicrophoneUplink(join.copy(audioProfile = "low_bandwidth"))
        assertEquals(12_000, low.defaults.audioBitrate)
        for ((token, preset) in listOf("voice" to "low_bandwidth", "low_bandwidth" to "voice")) {
            val conflicting = join.copy(audioProfile = token, audioPreset = AudioProfilePreset(preset, 128_000))
            assertEquals(12_000, MicrophoneUplink(conflicting).defaults.audioBitrate)
        }
        for (profile in listOf("voice", "music_hifi")) {
            val custom = MicrophoneUplink(join.copy(audioPreset = AudioProfilePreset(profile, 32_000)))
            assertEquals(AudioTrackPublishDefaults(audioBitrate = 32_000), custom.defaults)
        }
        assertEquals(48_000, MicrophoneUplink(join.copy(audioPreset = AudioProfilePreset("voice", 128_000))).defaults.audioBitrate)
    }

    @Test
    fun `distinct congested reports stage a change for a muted mic and healthy reports restore gradually`() {
        val policy = MicrophoneUplink(join)
        policy.observe("a", 48_000, feedback(1), 2000)
        policy.observe("a", 48_000, feedback(2, 0.1, 0.2), 4000)
        policy.observe("a", 48_000, feedback(2, 0.1, 0.2), 6000)
        assertNull(policy.replacementForMutedMic("a", 48_000, 6000))
        policy.observe("a", 48_000, feedback(4, 0.1, 0.2), 8000)
        policy.pause()
        val replacement = policy.replacementForMutedMic("a", 48_000, 9000)
        assertEquals(AudioTrackPublishDefaults(audioBitrate = 24_000), replacement)
        assertNull(policy.replacementForMutedMic("another", 48_000, 9000))
        assertNull(policy.replacementForMutedMic("a", 48_000, 69_000))

        // The next publication starts at its actual lower rate with its own feedback history.
        policy.reset()
        val published = requireNotNull(replacement?.audioBitrate)
        policy.published("b", published, 9500)
        for (n in 5L..8L) policy.observe("b", published, feedback(n), n * 2000)
        assertNull(policy.replacementForMutedMic("b", published, 16_000))
        policy.observe("b", published, feedback(9), 18_000)
        assertEquals(36_000, policy.replacementForMutedMic("b", published, 18_000)?.audioBitrate)
        for (n in 10L..13L) policy.observe("b", published, feedback(n), n * 2000)
        assertEquals(48_000, policy.replacementForMutedMic("b", published, 26_000)?.audioBitrate)
    }

    @Test
    fun `a reduced publication with no more feedback restores the channel ceiling at a later manual unmute`() {
        val policy = MicrophoneUplink(join.copy(audioPreset = AudioProfilePreset("voice", 32_000)))
        policy.published("b", 16_000, 2000)
        assertNull(policy.replacementForMutedMic("b", 16_000, 5000))
        policy.observe("b", 16_000, null, 60_000)
        assertEquals(32_000, policy.replacementForMutedMic("b", 16_000, 65_000)?.audioBitrate)
    }

    @Test
    fun `unlinked old idle or invalid feedback fixed RTT and new streams cannot complete a cut`() {
        val bad = feedback(2, 0.1, 0.15)
        for (sample in listOf(
            feedback(3, 0.1, 0.04),
            feedback(3, 0.1, 0.15, sent = 201),
            feedback(3, 0.1, 0.15, remoteId = "other"),
            feedback(3, 0.1, 0.15, ageUs = 16_000_000),
            feedback(3, 0.1, 0.15, stream = "different"),
            feedback(3, Double.NaN, 0.15),
            feedback(14, 0.1, 0.15),
            null,
        )) {
            val policy = MicrophoneUplink(join)
            policy.observe("mic", 48_000, feedback(1), 2000)
            policy.observe("mic", 48_000, bad, 4000)
            policy.observe("mic", 48_000, sample, 6000)
            assertNull(policy.replacementForMutedMic("mic", 48_000, 6000))
        }
    }

    @Test
    fun `zero RTT cannot form a low delay baseline`() {
        val policy = MicrophoneUplink(join)
        policy.observe("mic", 48_000, feedback(1, rtt = 0.0), 2000)
        for (n in 2L..4L) policy.observe("mic", 48_000, feedback(n, 0.1, 0.15), n * 2000)
        assertNull(policy.replacementForMutedMic("mic", 48_000, 8000))
    }

    @Test
    fun `speech stops at the floor while music stereo and low bandwidth skip automatic cuts`() {
        for (preset in listOf(
            AudioProfilePreset("low_bandwidth"),
            AudioProfilePreset("music_hifi"),
            AudioProfilePreset("voice", 32_000, stereo = true),
            AudioProfilePreset("voice"),
        )) {
            val policy = MicrophoneUplink(join.copy(audioPreset = preset))
            val bps = requireNotNull(policy.defaults.audioBitrate)
            policy.observe("mic", bps, feedback(1), 2000)
            for (n in 2L..9L) policy.observe("mic", bps, feedback(n, 0.1, 0.2), n * 2000)
            val next = policy.replacementForMutedMic("mic", bps, 18_000)
            assertEquals(if (preset.profile == "voice" && !preset.stereo) 16_000 else null, next?.audioBitrate)
            policy.reset()
            assertNull(policy.replacementForMutedMic("mic", bps, 18_000))
        }
    }
}
