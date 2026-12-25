package com.mumbo.core.voice

import java.nio.ByteBuffer
import kotlin.math.abs
import kotlin.math.exp
import kotlin.math.log10
import kotlin.math.pow
import kotlin.math.sqrt
import kotlin.math.tanh

/** Parameters for [TargetSpeechPostVadAgc] aligned with ADR 0006 §5. */
data class PostVadAgcConfig(
    val sampleRateHz: Int = VoiceAiConstants.PIPELINE_SAMPLE_RATE_HZ,
    val targetRmsDbfs: Float = -18.0f,
    val maxGainDb: Float = 18.0f,
    val minGainDb: Float = -12.0f,
    val speechProbThreshold: Float = 0.5f,
    val silenceFloorRms: Float = 1e-4f,
    val attackMs: Float = 25.0f,
    val releaseMs: Float = 180.0f,
    val limiterCeilingDbtp: Float = -1.0f,
    val softKneeStartRatio: Float = 0.85f,
) {
    init {
        require(sampleRateHz in 8_000..192_000) { "sampleRateHz must be in 8000..192000" }
        require(targetRmsDbfs.isFinite() && targetRmsDbfs in -60.0f..0.0f) {
            "targetRmsDbfs must be in -60..0 dBFS"
        }
        require(maxGainDb.isFinite() && maxGainDb in 0.0f..36.0f) { "maxGainDb must be in 0..36 dB" }
        require(minGainDb.isFinite() && minGainDb in -36.0f..0.0f) { "minGainDb must be in -36..0 dB" }
        require(speechProbThreshold.isFinite() && speechProbThreshold in 0.0f..1.0f) {
            "speechProbThreshold must be in 0..1"
        }
        require(silenceFloorRms.isFinite() && silenceFloorRms > 0.0f && silenceFloorRms < 1.0f) {
            "silenceFloorRms must be in (0, 1)"
        }
        require(attackMs.isFinite() && attackMs > 0.0f) { "attackMs must be > 0" }
        require(releaseMs.isFinite() && releaseMs > 0.0f) { "releaseMs must be > 0" }
        require(limiterCeilingDbtp.isFinite() && limiterCeilingDbtp in -24.0f..0.0f) {
            "limiterCeilingDbtp must be in -24..0 dBTP"
        }
        require(softKneeStartRatio.isFinite() && softKneeStartRatio in 0.5f..0.99f) {
            "softKneeStartRatio must be in [0.5, 0.99]"
        }
    }
}

/**
 * Deterministic, zero-allocation target-speech-probability ($p_{\text{target}}$) driven
 * Post-VAD AGC with soft-knee limiter (ADR 0006 §5 & §6).
 *
 * - Freezes gain during silence or when `targetSpeechProb < speechProbThreshold` to prevent noise pumping.
 * - Soft-limits peaks smoothly below `limiterCeilingDbtp`.
 * - Bypasses cleanly in Hi-Res / Music mode.
 * - Reuses [AudioPcmGuard.requireLittleEndianPcm16] for 16-bit PCM [ByteBuffer] entry points.
 */
class TargetSpeechPostVadAgc(
    private val config: PostVadAgcConfig = PostVadAgcConfig(),
) {
    private val targetRmsLinear: Float = dbToLinear(config.targetRmsDbfs)
    private val maxGainLinear: Float = dbToLinear(config.maxGainDb)
    private val minGainLinear: Float = dbToLinear(config.minGainDb)
    private val limiterCeilingLinear: Float = dbToLinear(config.limiterCeilingDbtp).coerceIn(MIN_FLOOR, 1.0f)
    private val kneeStartLinear: Float = limiterCeilingLinear * config.softKneeStartRatio
    private val kneeSpanLinear: Float = (limiterCeilingLinear - kneeStartLinear).coerceAtLeast(MIN_FLOOR)

    @Volatile
    var currentGainLinear: Float = 1.0f
        private set

    @Volatile
    var lastFrameRms: Float = 0.0f
        private set

    @Volatile
    var lastGainFrozen: Boolean = true
        private set

    val currentGainDb: Float
        get() = linearToDb(currentGainLinear)

    /** Resets AGC gain state to unity. */
    fun reset() {
        currentGainLinear = 1.0f
        lastFrameRms = 0.0f
        lastGainFrozen = true
    }

    /**
     * Processes little-endian 16-bit signed linear PCM samples strictly in-place with zero heap allocation.
     *
     * @return applied linear gain factor.
     */
    fun processPcm16InPlace(
        buffer: ByteBuffer,
        targetSpeechProb: Float,
        bypass: Boolean = false,
    ): Float {
        AudioPcmGuard.requireLittleEndianPcm16(buffer)
        if (bypass) {
            lastGainFrozen = true
            return 1.0f
        }

        val startPos = buffer.position()
        val endPos = buffer.limit()
        val sampleCount = (endPos - startPos) / 2
        if (sampleCount <= 0) {
            lastGainFrozen = true
            return currentGainLinear
        }

        var sumSquares = 0.0
        var offset = startPos
        while (offset < endPos) {
            val s = buffer.getShort(offset).toFloat() * INV_PCM16_SCALE
            sumSquares += (s * s).toDouble()
            offset += 2
        }

        val rms = sqrt(sumSquares / sampleCount.toDouble()).toFloat()
        val gain = updateGain(rms, sampleCount, targetSpeechProb)

        offset = startPos
        while (offset < endPos) {
            val normalized = sanitizeSample(buffer.getShort(offset).toFloat() * INV_PCM16_SCALE)
            val limited = softLimit(normalized * gain)
            val scaled = (limited * PCM16_POS_SCALE).coerceIn(PCM16_MIN_VALUE, PCM16_MAX_VALUE).toInt().toShort()
            buffer.putShort(offset, scaled)
            offset += 2
        }
        return gain
    }

    /**
     * Processes normalized `[-1.0, 1.0]` float samples strictly in-place with zero heap allocation.
     *
     * @return applied linear gain factor.
     */
    fun processNormalizedInPlace(
        samples: FloatArray,
        sampleCount: Int = samples.size,
        targetSpeechProb: Float,
        bypass: Boolean = false,
    ): Float {
        require(sampleCount in 0..samples.size) { "sampleCount out of bounds" }
        if (bypass) {
            lastGainFrozen = true
            return 1.0f
        }
        if (sampleCount == 0) {
            lastGainFrozen = true
            return currentGainLinear
        }

        var sumSquares = 0.0
        var i = 0
        while (i < sampleCount) {
            val s = sanitizeSample(samples[i])
            sumSquares += (s * s).toDouble()
            i += 1
        }

        val rms = sqrt(sumSquares / sampleCount.toDouble()).toFloat()
        val gain = updateGain(rms, sampleCount, targetSpeechProb)

        i = 0
        while (i < sampleCount) {
            val limited = softLimit(sanitizeSample(samples[i]) * gain)
            samples[i] = limited
            i += 1
        }
        return gain
    }

    private fun updateGain(rms: Float, sampleCount: Int, rawProb: Float): Float {
        val safeRms = if (rms.isFinite() && rms >= 0.0f) rms else 0.0f
        val pTarget = if (rawProb.isFinite()) rawProb.coerceIn(0.0f, 1.0f) else 0.0f
        lastFrameRms = safeRms

        if (pTarget < config.speechProbThreshold || safeRms < config.silenceFloorRms) {
            lastGainFrozen = true
            return currentGainLinear
        }

        lastGainFrozen = false
        val desiredGain = (targetRmsLinear / safeRms).coerceIn(minGainLinear, maxGainLinear)
        val prevGain = currentGainLinear
        val timeMs = if (desiredGain < prevGain) config.attackMs else config.releaseMs
        val coeff = frameCoeff(timeMs, sampleCount, config.sampleRateHz)
        // Blend smoothly weighted by target speech probability.
        val alpha = ((1.0f - coeff) * pTarget).coerceIn(0.0f, 1.0f)
        val nextGain = (prevGain + (desiredGain - prevGain) * alpha).coerceIn(minGainLinear, maxGainLinear)
        currentGainLinear = if (nextGain.isFinite()) nextGain else 1.0f
        return currentGainLinear
    }

    private fun softLimit(sample: Float): Float {
        if (!sample.isFinite()) return 0.0f
        val magnitude = abs(sample)
        if (magnitude <= kneeStartLinear) {
            return flushDenormal(sample)
        }
        val sign = if (sample < 0.0f) -1.0f else 1.0f
        val excess = (magnitude - kneeStartLinear) / kneeSpanLinear
        val compressed = kneeStartLinear + kneeSpanLinear * tanh(excess.toDouble()).toFloat()
        return sign * compressed.coerceAtMost(limiterCeilingLinear)
    }

    private fun frameCoeff(timeMs: Float, sampleCount: Int, sampleRateHz: Int): Float {
        val frameSec = sampleCount.toDouble() / sampleRateHz.toDouble()
        val timeSec = (timeMs.toDouble() * 0.001).coerceAtLeast(0.0005)
        return exp(-frameSec / timeSec).toFloat().coerceIn(0.0f, 1.0f)
    }

    private fun sanitizeSample(sample: Float): Float {
        if (!sample.isFinite()) return 0.0f
        return flushDenormal(sample.coerceIn(-1.0f, 1.0f))
    }

    private fun flushDenormal(value: Float): Float =
        if (!value.isFinite() || abs(value) < DENORMAL_THRESHOLD) 0.0f else value

    companion object {
        private const val DENORMAL_THRESHOLD = 1.0e-20f
        private const val MIN_FLOOR = 1.0e-6f
        private const val INV_PCM16_SCALE = 1.0f / 32768.0f
        private const val PCM16_POS_SCALE = 32767.0f
        private const val PCM16_MIN_VALUE = -32768.0f
        private const val PCM16_MAX_VALUE = 32767.0f

        fun dbToLinear(db: Float): Float {
            if (!db.isFinite()) return 1.0f
            return 10.0f.pow(db.coerceIn(-120.0f, 48.0f) / 20.0f)
        }

        fun linearToDb(linear: Float): Float {
            if (!linear.isFinite() || linear <= MIN_FLOOR) return -120.0f
            return 20.0f * log10(linear)
        }
    }
}
