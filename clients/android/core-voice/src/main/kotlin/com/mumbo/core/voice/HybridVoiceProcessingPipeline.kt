package com.mumbo.core.voice

import android.media.audiofx.AcousticEchoCanceler
import java.nio.ByteBuffer
import kotlin.math.sqrt

/** Safely probes hardware acoustic echo canceler availability. */
fun interface EchoCancelerProbe {
    fun isAvailable(): Boolean
}

/** Default Android probe guarded against missing binder/emulator/JVM stub failures. */
object AndroidAcousticEchoCancelerProbe : EchoCancelerProbe {
    override fun isAvailable(): Boolean =
        runCatching { AcousticEchoCanceler.isAvailable() }.getOrDefault(false)
}

/** Injectable neural denoiser hook (e.g. DeepFilterNet3 / RNNoise worker bridge). */
fun interface NeuralDenoiserHook {
    fun processInPlace(samples: FloatArray, sampleCount: Int, sampleRateHz: Int)
}

/** Injectable L1 zero-enrollment near-field VAD / DRR gate slot. */
fun interface BvcL1Processor {
    fun estimateSpeechProbability(samples: FloatArray, sampleCount: Int, sampleRateHz: Int): Float
}

/** Injectable L2a speaker-locked voiceprint similarity gate slot. */
fun interface BvcL2aProcessor {
    fun estimateTargetSpeakerProbability(
        samples: FloatArray,
        sampleCount: Int,
        sampleRateHz: Int,
        voiceprint: VoiceprintEmbedding?,
    ): Float
}

/** Monotonic clock abstraction for deterministic RTF unit testing. */
fun interface PipelineClock {
    fun nowNanos(): Long
}

/**
 * Android hybrid neural 3A / L1-L2a BVC capture pipeline (ADR 0006 §2, §5, §6).
 *
 * - Probes hardware [AcousticEchoCanceler.isAvailable] safely without binder calls on the audio thread.
 * - Exposes injectable L1 / L2a / Neural NS slots.
 * - Measures per-hop RTF and automatically degrades down toward [VoiceEnhancementTier.STANDARD]
 *   on sustained overload (`RTF > 0.5`) or thermal throttling.
 * - Automatically bypasses DSP stages and Post-VAD AGC in Hi-Res / Music mode.
 * - Reuses a pre-allocated scratch buffer and [AudioPcmGuard.requireLittleEndianPcm16] to avoid
 *   per-frame heap allocations on the PCM16 path.
 */
class HybridVoiceProcessingPipeline(
    initialConfig: VoiceEnhancementConfig = VoiceEnhancementConfig(),
    private val postVadAgc: TargetSpeechPostVadAgc = TargetSpeechPostVadAgc(),
    private val echoCancelerProbe: EchoCancelerProbe = AndroidAcousticEchoCancelerProbe,
    private val neuralDenoiser: NeuralDenoiserHook? = null,
    private val bvcL1Processor: BvcL1Processor? = null,
    private val bvcL2aProcessor: BvcL2aProcessor? = null,
    private val clock: PipelineClock = PipelineClock { System.nanoTime() },
    private val maxScratchSamples: Int = VoiceAiConstants.MAX_HOP_SAMPLES,
) {
    @Volatile
    private var config: VoiceEnhancementConfig = initialConfig

    private val fallbackStateMachine = VoiceFallbackStateMachine(initialConfig)
    private val scratchSamples = FloatArray(maxScratchSamples.coerceAtLeast(VoiceAiConstants.PIPELINE_HOP_SAMPLES))

    @Volatile
    private var voiceprint: VoiceprintEmbedding? = null

    val hardwareAecAvailable: Boolean = runCatching { echoCancelerProbe.isAvailable() }.getOrDefault(false)

    @Volatile
    var lastTargetSpeechProb: Float = 0.0f
        private set

    @Volatile
    var processedHopCount: Long = 0L
        private set

    @Volatile
    var errorCount: Long = 0L
        private set

    val activeTier: VoiceEnhancementTier
        get() = resolveCurrent().effectiveTier

    val requestedTier: VoiceEnhancementTier
        get() = config.requestedTier

    val fallbackReason: VoiceFallbackReason
        get() = resolveCurrent().reason

    val isVoiceprintEnrolled: Boolean
        get() = voiceprint?.let { !it.isZeroized } == true

    /** Updates configuration (preserving user's requested tier across temporary Hi-Res bypass). */
    @Synchronized
    fun updateConfig(newConfig: VoiceEnhancementConfig) {
        config = newConfig
        fallbackStateMachine.updateConfig(newConfig)
    }

    /** Installs a local-only voiceprint embedding in memory for L2a gating. */
    @Synchronized
    fun setVoiceprint(embedding: VoiceprintEmbedding?) {
        val prev = voiceprint
        voiceprint = if (embedding != null && !embedding.isZeroized) {
            VoiceprintEmbedding(embedding.copyBytes())
        } else {
            null
        }
        prev?.zeroize()
    }

    /** Zeroizes and clears the in-memory voiceprint embedding immediately. */
    @Synchronized
    fun clearVoiceprint() {
        voiceprint?.zeroize()
        voiceprint = null
        if (fallbackStateMachine.activeTier.requiresVoiceprint) {
            fallbackStateMachine.forceDowngrade(
                reason = VoiceFallbackReason.VOICEPRINT_MISSING,
                targetTier = VoiceEnhancementTier.STUDIO_AI,
            )
        }
    }

    /** Feeds `PowerManager.THERMAL_STATUS_*` into the thermal hysteresis state machine. */
    fun updateAndroidThermalStatus(status: Int): VoiceFallbackTransition? =
        fallbackStateMachine.recordAndroidThermalStatus(status)

    /** Attempts to restore the user-requested tier after a fallback. */
    fun retryRequestedTier(): VoiceFallbackTransition? =
        fallbackStateMachine.retryRequestedTier()

    /** Computes the current effective stage flags without mutating state. */
    fun resolveCurrent(): EffectiveTierResolution {
        val cfg = config
        val machineTier = fallbackStateMachine.activeTier
        val machineReason = fallbackStateMachine.fallbackReason
        val base = resolveEffectiveEnhancementTier(
            requestedTier = machineTier,
            channelProfile = cfg.channelProfile,
            hiResAudioEnabled = cfg.hiResAudioEnabled,
            postVadAgcEnabled = cfg.postVadAgcEnabled,
            voiceprintEnrolled = isVoiceprintEnrolled,
        )
        return if (base.reason == VoiceFallbackReason.NONE && machineReason != VoiceFallbackReason.NONE) {
            base.copy(requestedTier = cfg.requestedTier, reason = machineReason)
        } else {
            base.copy(requestedTier = cfg.requestedTier)
        }
    }

    /**
     * Processes a little-endian 16-bit signed PCM capture buffer strictly in-place using the
     * pre-allocated scratch buffer (zero per-frame heap allocation on standard hops).
     */
    fun processCapturePcm16(
        buffer: ByteBuffer,
        sampleRateHz: Int = VoiceAiConstants.PIPELINE_SAMPLE_RATE_HZ,
    ): Float {
        AudioPcmGuard.requireLittleEndianPcm16(buffer)
        val resolution = resolveCurrent()
        if (resolution.isBypassed) {
            return 0.0f
        }

        val startPos = buffer.position()
        val endPos = buffer.limit()
        val totalSamples = (endPos - startPos) / 2
        if (totalSamples <= 0) {
            return 0.0f
        }

        val safeSampleRate = sampleRateHz.coerceIn(8_000, 192_000)
        var lastProb = 0.0f
        var sampleCursor = 0

        while (sampleCursor < totalSamples) {
            val chunkCount = minOf(totalSamples - sampleCursor, scratchSamples.size)
            val byteStart = startPos + sampleCursor * 2

            var i = 0
            while (i < chunkCount) {
                val raw = buffer.getShort(byteStart + i * 2).toFloat() * INV_PCM16_SCALE
                scratchSamples[i] = if (raw.isFinite()) raw.coerceIn(-1.0f, 1.0f) else 0.0f
                i += 1
            }

            lastProb = processChunkInScratch(chunkCount, safeSampleRate, resolution)

            i = 0
            while (i < chunkCount) {
                val s = scratchSamples[i]
                val safe = if (s.isFinite()) s.coerceIn(-1.0f, 1.0f) else 0.0f
                val pcm = (safe * PCM16_POS_SCALE).coerceIn(PCM16_MIN_VALUE, PCM16_MAX_VALUE).toInt().toShort()
                buffer.putShort(byteStart + i * 2, pcm)
                i += 1
            }

            sampleCursor += chunkCount
        }

        lastTargetSpeechProb = lastProb
        return lastProb
    }

    /**
     * Processes normalized mono `[-1.0, 1.0]` samples in-place.
     *
     * @return sanitized target-speech probability `p_target` in `[0.0, 1.0]`.
     */
    fun processCaptureNormalized(
        samples: FloatArray,
        sampleCount: Int = samples.size,
        sampleRateHz: Int = VoiceAiConstants.PIPELINE_SAMPLE_RATE_HZ,
    ): Float {
        require(sampleCount in 0..samples.size) { "sampleCount out of bounds" }
        val resolution = resolveCurrent()
        if (resolution.isBypassed || sampleCount == 0) {
            return 0.0f
        }
        val safeSampleRate = sampleRateHz.coerceIn(8_000, 192_000)
        val startNanos = clock.nowNanos()
        val pTarget = runStages(samples, sampleCount, safeSampleRate, resolution)
        val elapsedNanos = (clock.nowNanos() - startNanos).coerceAtLeast(0L)
        recordHopTelemetry(elapsedNanos, sampleCount, safeSampleRate)
        lastTargetSpeechProb = pTarget
        return pTarget
    }

    /** Returns strictly redacted metadata safe for UI, logs, diagnostics, and ClientMcpBridge. */
    fun redactedTelemetry(): RedactedVoiceTelemetry {
        val resolved = resolveCurrent()
        return RedactedVoiceTelemetry(
            requestedTier = resolved.requestedTier,
            activeTier = resolved.effectiveTier,
            fallbackReason = resolved.reason,
            rtfEma = fallbackStateMachine.rtfEma,
            thermalLevel = fallbackStateMachine.lastThermalLevel,
            voiceprintEnrolled = isVoiceprintEnrolled,
            hardwareAecAvailable = hardwareAecAvailable,
            processedHopCount = processedHopCount,
            downgradeCount = fallbackStateMachine.downgradeCount,
            errorCount = errorCount,
            isCloudOnly = false,
        )
    }

    override fun toString(): String =
        "HybridVoiceProcessingPipeline(activeTier=$activeTier, reason=$fallbackReason, " +
            "hardwareAec=$hardwareAecAvailable, voiceprintEnrolled=$isVoiceprintEnrolled)"

    private fun processChunkInScratch(
        chunkCount: Int,
        sampleRateHz: Int,
        resolution: EffectiveTierResolution,
    ): Float {
        val startNanos = clock.nowNanos()
        val pTarget = runStages(scratchSamples, chunkCount, sampleRateHz, resolution)
        val elapsedNanos = (clock.nowNanos() - startNanos).coerceAtLeast(0L)
        recordHopTelemetry(elapsedNanos, chunkCount, sampleRateHz)
        return pTarget
    }

    private fun runStages(
        samples: FloatArray,
        sampleCount: Int,
        sampleRateHz: Int,
        resolution: EffectiveTierResolution,
    ): Float {
        // Stage [3]: Optional Neural NS when active tier uses neural denoising.
        if (resolution.enableNeuralNs && neuralDenoiser != null) {
            try {
                neuralDenoiser.processInPlace(samples, sampleCount, sampleRateHz)
            } catch (_: Throwable) {
                errorCount += 1L
                fallbackStateMachine.forceDowngrade(
                    reason = VoiceFallbackReason.RUNTIME_ERROR,
                    targetTier = VoiceEnhancementTier.STANDARD,
                )
            }
        }

        // Stage [4]: BVC L1 / L2a target speech probability slot.
        val rawProb = try {
            when (resolution.effectiveTier.bvcLevel) {
                BvcLevel.L2A, BvcLevel.L2B -> {
                    val vp = voiceprint
                    if (bvcL2aProcessor != null && vp != null && !vp.isZeroized) {
                        try {
                            bvcL2aProcessor.estimateTargetSpeakerProbability(samples, sampleCount, sampleRateHz, vp)
                        } catch (_: IllegalStateException) {
                            if (vp.isZeroized) {
                                fallbackStateMachine.forceDowngrade(
                                    reason = VoiceFallbackReason.VOICEPRINT_MISSING,
                                    targetTier = VoiceEnhancementTier.STUDIO_AI,
                                )
                                0.0f
                            } else {
                                throw IllegalStateException("L2a processor failed")
                            }
                        }
                    } else if (bvcL1Processor != null) {
                        bvcL1Processor.estimateSpeechProbability(samples, sampleCount, sampleRateHz)
                    } else {
                        estimateEnergySpeechProb(samples, sampleCount)
                    }
                }

                BvcLevel.L1_OPTIONAL -> {
                    bvcL1Processor?.estimateSpeechProbability(samples, sampleCount, sampleRateHz)
                        ?: estimateEnergySpeechProb(samples, sampleCount)
                }

                BvcLevel.NONE -> estimateEnergySpeechProb(samples, sampleCount)
            }
        } catch (_: Throwable) {
            errorCount += 1L
            fallbackStateMachine.forceDowngrade(
                reason = VoiceFallbackReason.RUNTIME_ERROR,
                targetTier = VoiceEnhancementTier.STANDARD,
            )
            0.0f
        }

        val pTarget = if (rawProb.isFinite()) rawProb.coerceIn(0.0f, 1.0f) else 0.0f

        // Stage [5]-[6]: Deterministic Post-VAD AGC + soft-knee limiter.
        postVadAgc.processNormalizedInPlace(
            samples = samples,
            sampleCount = sampleCount,
            targetSpeechProb = pTarget,
            bypass = !resolution.enablePostVadAgc,
        )

        // Guarantee finite, clamped samples even when Post-VAD AGC is bypassed.
        if (!resolution.enablePostVadAgc) {
            var i = 0
            while (i < sampleCount) {
                val s = samples[i]
                samples[i] = if (s.isFinite()) s.coerceIn(-1.0f, 1.0f) else 0.0f
                i += 1
            }
        }

        return pTarget
    }

    private fun recordHopTelemetry(elapsedNanos: Long, sampleCount: Int, sampleRateHz: Int) {
        processedHopCount += 1L
        val hopDurationNanos = sampleCount.toDouble() * 1_000_000_000.0 / sampleRateHz.toDouble()
        val rtf = if (hopDurationNanos > 0.0) elapsedNanos.toDouble() / hopDurationNanos else 0.0
        fallbackStateMachine.recordHopRtf(rtf)
    }

    private fun estimateEnergySpeechProb(samples: FloatArray, sampleCount: Int): Float {
        var sumSquares = 0.0
        var i = 0
        while (i < sampleCount) {
            val s = samples[i]
            val safe = if (s.isFinite()) s.coerceIn(-1.0f, 1.0f) else 0.0f
            sumSquares += (safe * safe).toDouble()
            i += 1
        }
        val rms = sqrt(sumSquares / sampleCount.toDouble()).toFloat()
        return if (rms >= DEFAULT_ENERGY_VAD_THRESHOLD) 1.0f else 0.0f
    }

    private companion object {
        const val INV_PCM16_SCALE = 1.0f / 32768.0f
        const val PCM16_POS_SCALE = 32767.0f
        const val PCM16_MIN_VALUE = -32768.0f
        const val PCM16_MAX_VALUE = 32767.0f
        const val DEFAULT_ENERGY_VAD_THRESHOLD = 0.005f
    }
}
