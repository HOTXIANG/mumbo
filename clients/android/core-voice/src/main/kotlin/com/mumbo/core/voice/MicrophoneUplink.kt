package com.mumbo.core.voice

import com.mumbo.core.network.JoinTokenResponse
import io.livekit.android.room.participant.AudioTrackPublishDefaults
import livekit.org.webrtc.RTCStatsReport

private const val REPORT_GAP_US = 15_000_000.0
private const val BASELINE_WINDOW_US = 60_000_000.0
private const val LIMIT_TTL_MS = 60_000L

private data class Feedback(
    val stream: String,
    val timeUs: Double,
    val packets: Long,
    val loss: Double,
    val rtt: Double,
)

/** Only the receiver report for this microphone's outbound stream measures uplink loss. */
private fun RTCStatsReport.microphoneFeedback(): Feedback? {
    val out = statsMap.values.firstOrNull {
        it.type == "outbound-rtp" && (it.members["kind"] ?: it.members["mediaType"]) == "audio"
    } ?: return null
    val remote = statsMap[out.members["remoteId"] as? String ?: return null] ?: return null
    if (remote.type != "remote-inbound-rtp" ||
        remote.members["localId"]?.let { it != out.id } == true ||
        remote.members["kind"]?.let { it != "audio" } == true
    ) return null
    val sent = (out.members["packetsSent"] as? Number)?.toDouble() ?: return null
    val loss = (remote.members["fractionLost"] as? Number)?.toDouble() ?: return null
    val rtt = (remote.members["roundTripTime"] as? Number)?.toDouble() ?: return null
    if (!sent.isFinite() || sent < 0 || loss !in 0.0..1.0 || !rtt.isFinite() || rtt <= 0.0 ||
        out.timestampUs - remote.timestampUs !in 0.0..REPORT_GAP_US
    ) return null
    return Feedback(out.id, remote.timestampUs, sent.toLong(), loss, rtt)
}

/**
 * One room, one microphone. LiveKit 2.32 exposes the audio bitrate at publish time.
 * Polls only stage a ceiling. They never unpublish a live mic or enable capture.
 */
internal class MicrophoneUplink(join: JoinTokenResponse) {
    private val speech = join.audioPreset?.stereo != true &&
        join.audioPreset?.profile != "music_hifi" && join.audioProfile != "music_hifi"
    private val sdk = AudioTrackPublishDefaults()
    private val ceiling = minOf(
        requireNotNull(sdk.audioBitrate),
        if (join.audioProfile == "low_bandwidth" || join.audioPreset?.profile == "low_bandwidth") {
            12_000
        } else Int.MAX_VALUE,
        join.audioPreset?.maxBitrateBps?.coerceAtLeast(12_000) ?: Int.MAX_VALUE,
    )
    val defaults = sdk.copy(audioBitrate = ceiling)

    private var publication: String? = null
    private var target = ceiling
    private var lastReportMs: Long? = null
    private val recent = ArrayDeque<Feedback>()
    private var bad = 0
    private var good = 0

    fun pause() {
        recent.clear()
        bad = 0
        good = 0
    }

    fun reset() {
        pause()
        publication = null
        target = ceiling
        lastReportMs = null
    }

    /** A reduced publication can outlive receiver feedback. Start its expiry clock immediately. */
    fun published(sid: String, publishedBps: Int, nowMs: Long) {
        pause()
        publication = sid
        target = publishedBps.coerceIn(12_000, ceiling)
        lastReportMs = nowMs
    }

    fun observe(sid: String, publishedBps: Int, report: RTCStatsReport?, nowMs: Long) {
        if (!speech || ceiling <= 16_000) return
        val sample = report?.microphoneFeedback() ?: return pause()
        val prev = recent.lastOrNull()
        val expired = lastReportMs?.let { nowMs - it > LIMIT_TTL_MS } == true
        if (expired || publication != sid || (prev != null && sample.stream != prev.stream)) {
            published(sid, publishedBps, nowMs)
        } else if (prev != null && sample.timeUs <= prev.timeUs) {
            return // The same RTCP report may appear in several 2 s polls.
        }
        lastReportMs = nowMs
        if (prev == null || sample.timeUs - prev.timeUs > REPORT_GAP_US || sample.packets - prev.packets < 20) {
            pause()
        }
        while (recent.isNotEmpty() && sample.timeUs - recent.first().timeUs > BASELINE_WINDOW_US) {
            recent.removeFirst()
        }
        recent.addLast(sample)
        if (recent.size == 1) return
        val excess = sample.rtt - recent.minOf { it.rtt }
        bad = if (sample.loss >= 0.05 && excess >= 0.060) bad + 1 else 0
        good = if (sample.loss <= 0.02 && excess <= 0.030) good + 1 else 0
        if (bad >= 2) {
            target = minOf(target, (target / 2).coerceAtLeast(16_000))
            bad = 0
        } else if (good >= 4) {
            target = minOf(ceiling, target + (target + 1) / 2)
            good = 0
        }
    }

    /** A stale recommendation expires at the next intentional publication boundary. */
    fun replacementForMutedMic(sid: String, publishedBps: Int, nowMs: Long): AudioTrackPublishDefaults? {
        if (publication != sid) return null
        val age = nowMs - (lastReportMs ?: return null)
        val next = if (age in 0..LIMIT_TTL_MS) target else ceiling
        return if (next != publishedBps) defaults.copy(audioBitrate = next) else null
    }
}
