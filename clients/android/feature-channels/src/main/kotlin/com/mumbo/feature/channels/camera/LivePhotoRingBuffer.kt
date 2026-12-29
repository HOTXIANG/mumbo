package com.mumbo.feature.channels.camera

import com.mumbo.core.network.AttachmentUploadLimits

/**
 * Compressed H.264 sample buffered inside [LivePhotoRingBuffer].
 * Overrides [equals], [hashCode], and [toString] so raw video bytes are never dumped.
 */
data class EncodedVideoSample(
    val data: ByteArray,
    val presentationTimeUs: Long,
    val isKeyFrame: Boolean,
) {
    override fun equals(other: Any?): Boolean {
        if (this === other) return true
        if (other !is EncodedVideoSample) return false
        return presentationTimeUs == other.presentationTimeUs &&
            isKeyFrame == other.isKeyFrame &&
            data.contentEquals(other.data)
    }

    override fun hashCode(): Int {
        var result = data.contentHashCode()
        result = 31 * result + presentationTimeUs.hashCode()
        result = 31 * result + isKeyFrame.hashCode()
        return result
    }

    override fun toString(): String =
        "EncodedVideoSample(size=${data.size}, ptsUs=$presentationTimeUs, key=$isKeyFrame)"
}

/**
 * Compressed AAC audio sample buffered alongside video when ambient audio capture is active.
 */
data class EncodedAudioSample(
    val data: ByteArray,
    val presentationTimeUs: Long,
    val flags: Int = 0,
) {
    override fun equals(other: Any?): Boolean {
        if (this === other) return true
        if (other !is EncodedAudioSample) return false
        return presentationTimeUs == other.presentationTimeUs &&
            flags == other.flags &&
            data.contentEquals(other.data)
    }

    override fun hashCode(): Int {
        var result = data.contentHashCode()
        result = 31 * result + presentationTimeUs.hashCode()
        result = 31 * result + flags
        return result
    }

    override fun toString(): String =
        "EncodedAudioSample(size=${data.size}, ptsUs=$presentationTimeUs, flags=$flags)"
}

data class LivePhotoMuxSnapshot(
    val videoSamples: List<EncodedVideoSample>,
    val audioSamples: List<EncodedAudioSample>,
    val durationMs: Long,
    val totalBytes: Long,
) {
    val isMuxable: Boolean
        get() = videoSamples.size >= 2 &&
            videoSamples.first().isKeyFrame &&
            durationMs > 0L
}

/**
 * Thread-safe, pure-Kotlin IDR-aligned circular buffer for Live Photo H.264 (+ optional AAC)
 * capture. Targets `~1.5 s` pre-shutter + `~1.5 s` post-shutter while strictly enforcing
 * `durationMs <= AttachmentUploadLimits.MAX_LIVE_VIDEO_DURATION_MS` (`6000 ms`) and
 * `totalBytes <= AttachmentUploadLimits.MAX_LIVE_VIDEO_BYTES` (`15 MiB`) by dropping oldest GOPs.
 */
class LivePhotoRingBuffer(
    preShutterWindowUs: Long = MobileCameraTokens.LIVE_PHOTO_PRE_SHUTTER_WINDOW_US,
    maxDurationMs: Long = AttachmentUploadLimits.MAX_LIVE_VIDEO_DURATION_MS,
    maxBytes: Long = AttachmentUploadLimits.MAX_LIVE_VIDEO_BYTES.toLong(),
) {
    val maxDurationMs: Long = maxDurationMs.coerceIn(
        1L,
        AttachmentUploadLimits.MAX_LIVE_VIDEO_DURATION_MS,
    )
    val maxBytes: Long = maxBytes.coerceIn(
        1L,
        AttachmentUploadLimits.MAX_LIVE_VIDEO_BYTES.toLong(),
    )
    private val maxDurationUs: Long = this.maxDurationMs * 1_000L
    val preShutterWindowUs: Long = preShutterWindowUs.coerceIn(1_000L, maxDurationUs)

    private val lock = Any()
    private val videoSamples = ArrayDeque<EncodedVideoSample>()
    private val audioSamples = ArrayDeque<EncodedAudioSample>()
    private var videoBytes: Long = 0L
    private var audioBytes: Long = 0L
    private var isCapturingTail: Boolean = false
    private var shutterPtsUs: Long? = null

    val totalBytes: Long
        get() = synchronized(lock) { videoBytes + audioBytes }

    val videoSampleCount: Int
        get() = synchronized(lock) { videoSamples.size }

    val audioSampleCount: Int
        get() = synchronized(lock) { audioSamples.size }

    val currentDurationMs: Long
        get() = synchronized(lock) { currentDurationUsLocked() / 1_000L }

    fun appendVideo(sample: EncodedVideoSample): Boolean {
        if (sample.data.isEmpty() || sample.presentationTimeUs < 0L) return false
        val sampleSize = sample.data.size.toLong()
        if (sampleSize > maxBytes) {
            synchronized(lock) { clearLocked() }
            return false
        }
        val copy = sample.copy(data = sample.data.copyOf())
        synchronized(lock) {
            // Reset on backward PTS discontinuities (e.g. lens switch or encoder restart).
            if (videoSamples.isNotEmpty() && copy.presentationTimeUs < videoSamples.last().presentationTimeUs) {
                clearLocked()
            }
            // Buffer must always begin on an IDR keyframe so muxed MP4s decode cleanly.
            if (videoSamples.isEmpty() && !copy.isKeyFrame) {
                return false
            }
            videoSamples.addLast(copy)
            videoBytes += sampleSize
            val targetWindowUs = if (isCapturingTail) maxDurationUs else preShutterWindowUs
            trimLocked(targetWindowUs = targetWindowUs)
            return videoSamples.isNotEmpty()
        }
    }

    fun appendAudio(sample: EncodedAudioSample): Boolean {
        if (sample.data.isEmpty() || sample.presentationTimeUs < 0L) return false
        val sampleSize = sample.data.size.toLong()
        if (sampleSize > maxBytes) return false
        val copy = sample.copy(data = sample.data.copyOf())
        synchronized(lock) {
            val firstVideo = videoSamples.firstOrNull() ?: return false
            if (copy.presentationTimeUs < firstVideo.presentationTimeUs) {
                return false
            }
            if (audioSamples.isNotEmpty() && copy.presentationTimeUs < audioSamples.last().presentationTimeUs) {
                return false
            }
            audioSamples.addLast(copy)
            audioBytes += sampleSize
            trimAudioToBudgetLocked()
            return true
        }
    }

    fun beginTailCapture(shutterPtsUs: Long? = null) {
        synchronized(lock) {
            isCapturingTail = true
            this.shutterPtsUs = shutterPtsUs ?: videoSamples.lastOrNull()?.presentationTimeUs
            trimLocked(targetWindowUs = maxDurationUs)
        }
    }

    fun endTailAndSnapshot(): LivePhotoMuxSnapshot {
        synchronized(lock) {
            isCapturingTail = false
            shutterPtsUs = null
            trimLeadingNonKeyframesLocked()
            trimLocked(targetWindowUs = maxDurationUs)
            if (videoSamples.size < 2) {
                return emptySnapshot()
            }
            val firstPts = videoSamples.first().presentationTimeUs
            val lastPts = videoSamples.last().presentationTimeUs
            val durationUs = lastPts - firstPts
            // Require at least 1 full millisecond so ISO BMFF mvhd never truncates to 0 ms.
            if (durationUs < 1_000L) {
                return emptySnapshot()
            }
            pruneAudioOutsideLocked(minPtsUs = firstPts, maxPtsUs = lastPts)
            val frozenVideo = videoSamples.map { it.copy(data = it.data.copyOf()) }
            val frozenAudio = audioSamples.map { it.copy(data = it.data.copyOf()) }
            val computedBytes = frozenVideo.sumOf { it.data.size.toLong() } +
                frozenAudio.sumOf { it.data.size.toLong() }
            val durationMs = (durationUs / 1_000L).coerceAtMost(maxDurationMs)
            return LivePhotoMuxSnapshot(
                videoSamples = frozenVideo,
                audioSamples = frozenAudio,
                durationMs = durationMs,
                totalBytes = computedBytes,
            )
        }
    }

    fun latestVideoPtsUs(): Long? = synchronized(lock) { videoSamples.lastOrNull()?.presentationTimeUs }

    fun clear() {
        synchronized(lock) { clearLocked() }
    }

    private fun clearLocked() {
        videoSamples.clear()
        audioSamples.clear()
        videoBytes = 0L
        audioBytes = 0L
        isCapturingTail = false
        shutterPtsUs = null
    }

    private fun currentDurationUsLocked(): Long {
        if (videoSamples.size < 2) return 0L
        return (videoSamples.last().presentationTimeUs - videoSamples.first().presentationTimeUs)
            .coerceAtLeast(0L)
    }

    private fun trimLocked(targetWindowUs: Long) {
        trimLeadingNonKeyframesLocked()

        // Drop oldest whole GOPs while duration or byte budget is exceeded.
        while (videoSamples.isNotEmpty() &&
            (currentDurationUsLocked() > targetWindowUs || (videoBytes + audioBytes) > maxBytes)
        ) {
            val nextKeyframeIdx = findNextKeyframeIndexLocked()
            if (nextKeyframeIdx > 0) {
                repeat(nextKeyframeIdx) { removeFirstVideoLocked() }
                alignAudioHeadToVideoLocked()
            } else {
                // Only one GOP remains.
                if ((videoBytes + audioBytes) > maxBytes && audioSamples.isNotEmpty()) {
                    // Prefer shedding audio before sacrificing the only GOP.
                    removeFirstAudioLocked()
                } else if (currentDurationUsLocked() > targetWindowUs && videoSamples.size > 1) {
                    // Trim tail samples from an oversized single GOP to preserve IDR alignment
                    // while strictly upholding maxDurationMs.
                    removeLastVideoLocked()
                    trimAudioToVideoTailLocked()
                } else if ((videoBytes + audioBytes) > maxBytes) {
                    // Single GOP itself exceeds maxBytes; reset cleanly to wait for next keyframe.
                    clearLocked()
                    return
                } else {
                    break
                }
            }
        }

        alignAudioHeadToVideoLocked()
        trimAudioToBudgetLocked()
    }

    private fun findNextKeyframeIndexLocked(): Int {
        for (i in 1 until videoSamples.size) {
            if (videoSamples[i].isKeyFrame) return i
        }
        return -1
    }

    private fun trimLeadingNonKeyframesLocked() {
        while (videoSamples.isNotEmpty() && !videoSamples.first().isKeyFrame) {
            removeFirstVideoLocked()
        }
        if (videoSamples.isEmpty()) {
            audioSamples.clear()
            audioBytes = 0L
        }
    }

    private fun alignAudioHeadToVideoLocked() {
        val firstPts = videoSamples.firstOrNull()?.presentationTimeUs ?: run {
            audioSamples.clear()
            audioBytes = 0L
            return
        }
        while (audioSamples.isNotEmpty() && audioSamples.first().presentationTimeUs < firstPts) {
            removeFirstAudioLocked()
        }
    }

    private fun trimAudioToVideoTailLocked() {
        val lastPts = videoSamples.lastOrNull()?.presentationTimeUs ?: return
        while (audioSamples.isNotEmpty() && audioSamples.last().presentationTimeUs > lastPts) {
            val removed = audioSamples.removeLast()
            audioBytes = (audioBytes - removed.data.size.toLong()).coerceAtLeast(0L)
        }
    }

    private fun pruneAudioOutsideLocked(minPtsUs: Long, maxPtsUs: Long) {
        alignAudioHeadToVideoLocked()
        while (audioSamples.isNotEmpty() && audioSamples.first().presentationTimeUs < minPtsUs) {
            removeFirstAudioLocked()
        }
        while (audioSamples.isNotEmpty() && audioSamples.last().presentationTimeUs > maxPtsUs) {
            val removed = audioSamples.removeLast()
            audioBytes = (audioBytes - removed.data.size.toLong()).coerceAtLeast(0L)
        }
    }

    private fun trimAudioToBudgetLocked() {
        while ((videoBytes + audioBytes) > maxBytes && audioSamples.isNotEmpty()) {
            removeFirstAudioLocked()
        }
    }

    private fun removeFirstVideoLocked() {
        if (videoSamples.isEmpty()) return
        val removed = videoSamples.removeFirst()
        videoBytes = (videoBytes - removed.data.size.toLong()).coerceAtLeast(0L)
    }

    private fun removeLastVideoLocked() {
        if (videoSamples.isEmpty()) return
        val removed = videoSamples.removeLast()
        videoBytes = (videoBytes - removed.data.size.toLong()).coerceAtLeast(0L)
    }

    private fun removeFirstAudioLocked() {
        if (audioSamples.isEmpty()) return
        val removed = audioSamples.removeFirst()
        audioBytes = (audioBytes - removed.data.size.toLong()).coerceAtLeast(0L)
    }

    private fun emptySnapshot(): LivePhotoMuxSnapshot = LivePhotoMuxSnapshot(
        videoSamples = emptyList(),
        audioSamples = emptyList(),
        durationMs = 0L,
        totalBytes = 0L,
    )
}
