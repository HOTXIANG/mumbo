package com.mumbo.core.voice

import kotlinx.serialization.SerialName
import kotlinx.serialization.Serializable

/** Canonical constants aligned with ADR 0006 and `protocol/voice-models.schema.json`. */
object VoiceAiConstants {
    const val MODEL_MANIFEST_SCHEMA_VERSION: Int = 1
    const val PIPELINE_SAMPLE_RATE_HZ: Int = 48_000
    const val PIPELINE_HOP_SAMPLES: Int = 480
    const val MAX_HOP_SAMPLES: Int = 4_800
    const val MAX_LOOKAHEAD_SAMPLES: Int = 9_600
    const val MAX_MODEL_BYTES: Long = 512L * 1024L * 1024L // 536,870,912 bytes (512 MiB)
    const val MAX_MIRROR_URLS: Int = 16
    const val MAX_MANIFEST_MODELS: Int = 128
    const val REQUIRED_CHECKSUM_ALGORITHM: String = "sha256"

    const val DEFAULT_RTF_DOWNGRADE_THRESHOLD: Double = 0.5
    const val DEFAULT_RTF_RECOVERY_THRESHOLD: Double = 0.35
    const val DEFAULT_RTF_OVERLOAD_CONSECUTIVE_HOPS: Int = 5
    const val DEFAULT_RTF_RECOVERY_CONSECUTIVE_HOPS: Int = 20
    const val DEFAULT_THERMAL_OVERLOAD_CONSECUTIVE_SAMPLES: Int = 2
    const val DEFAULT_THERMAL_RECOVERY_CONSECUTIVE_SAMPLES: Int = 5
}

/** BVC operating level defined by ADR 0006 §2 & §3. */
enum class BvcLevel(val wireValue: String) {
    NONE("none"),
    L1_OPTIONAL("l1_optional"),
    L2A("l2a"),
    L2B("l2b"),
}

/**
 * Five canonical cross-platform voice enhancement tiers (ADR 0006 §3).
 *
 * Every tier runs strictly on-device with OSS self-hosted LiveKit SFU (`isCloudOnly == false`).
 */
enum class VoiceEnhancementTier(
    val wireValue: String,
    val bvcLevel: BvcLevel,
    val isCloudOnly: Boolean = false,
) {
    OFF("off", BvcLevel.NONE, isCloudOnly = false),
    STANDARD("standard", BvcLevel.NONE, isCloudOnly = false),
    STUDIO_AI("studio_ai", BvcLevel.L1_OPTIONAL, isCloudOnly = false),
    VOICE_LOCK_BVC("voice_lock_bvc", BvcLevel.L2A, isCloudOnly = false),
    VOICE_ISOLATION_PRO_TSE("voice_isolation_pro_tse", BvcLevel.L2B, isCloudOnly = false),
    ;

    val usesNeuralNs: Boolean
        get() = when (this) {
            STUDIO_AI, VOICE_LOCK_BVC, VOICE_ISOLATION_PRO_TSE -> true
            OFF, STANDARD -> false
        }

    /** Built-in WebRTC NS is disabled whenever a neural NS stage is active to avoid double suppression. */
    val disablesWebRtcNs: Boolean
        get() = usesNeuralNs

    val requiresVoiceprint: Boolean
        get() = when (this) {
            VOICE_LOCK_BVC, VOICE_ISOLATION_PRO_TSE -> true
            OFF, STANDARD, STUDIO_AI -> false
        }

    /** Wire-compatible mapping to existing `NoiseCancellationMode` values (`none`, `webrtc_ns`, `plugin_optional`). */
    val noiseCancellationModeWireValue: String
        get() = when (this) {
            OFF -> "none"
            STANDARD -> "webrtc_ns"
            STUDIO_AI, VOICE_LOCK_BVC, VOICE_ISOLATION_PRO_TSE -> "plugin_optional"
        }

    /** Next lower tier along the ADR 0006 degradation ladder. */
    val nextLowerTier: VoiceEnhancementTier?
        get() = when (this) {
            VOICE_ISOLATION_PRO_TSE -> VOICE_LOCK_BVC
            VOICE_LOCK_BVC -> STUDIO_AI
            STUDIO_AI -> STANDARD
            STANDARD -> OFF
            OFF -> null
        }

    companion object {
        fun fromWireValue(raw: String): VoiceEnhancementTier? =
            entries.firstOrNull { it.wireValue == raw }
    }
}

/** Channel audio profile values affecting automatic Hi-Res / Music bypass. */
@Serializable
enum class VoiceChannelAudioProfile(val wireValue: String) {
    @SerialName("voice")
    VOICE("voice"),

    @SerialName("low_bandwidth")
    LOW_BANDWIDTH("low_bandwidth"),

    @SerialName("music_hifi")
    MUSIC_HIFI("music_hifi"),
    ;

    val isMusicHiFi: Boolean
        get() = this == MUSIC_HIFI
}

/**
 * Mirrors `android.os.PowerManager.THERMAL_STATUS_*` integer constants so pure-JVM tests
 * can exercise thermal hysteresis without Android framework stubs.
 */
enum class ThermalLevel(val severity: Int) {
    NONE(0),
    LIGHT(1),
    MODERATE(2),
    SEVERE(3),
    CRITICAL(4),
    EMERGENCY(5),
    SHUTDOWN(6),
    ;

    companion object {
        fun fromAndroidThermalStatus(status: Int): ThermalLevel = when {
            status <= NONE.severity -> NONE
            status == LIGHT.severity -> LIGHT
            status == MODERATE.severity -> MODERATE
            status == SEVERE.severity -> SEVERE
            status == CRITICAL.severity -> CRITICAL
            status == EMERGENCY.severity -> EMERGENCY
            else -> SHUTDOWN
        }
    }
}

/** Reason why the active runtime tier differs from the user-requested tier. */
enum class VoiceFallbackReason(val wireValue: String) {
    NONE("none"),
    HIRES_OR_MUSIC_BYPASS("hires_or_music_bypass"),
    RTF_OVERLOAD("rtf_overload"),
    THERMAL_THROTTLE("thermal_throttle"),
    MODEL_UNAVAILABLE("model_unavailable"),
    MODEL_INTEGRITY_FAILED("model_integrity_failed"),
    VOICEPRINT_MISSING("voiceprint_missing"),
    RUNTIME_ERROR("runtime_error"),
}

/** Configuration governing enhancement tier selection and degradation hysteresis. */
data class VoiceEnhancementConfig(
    val requestedTier: VoiceEnhancementTier = VoiceEnhancementTier.STANDARD,
    val channelProfile: VoiceChannelAudioProfile = VoiceChannelAudioProfile.VOICE,
    val hiResAudioEnabled: Boolean = false,
    val postVadAgcEnabled: Boolean = true,
    val rtfDowngradeThreshold: Double = VoiceAiConstants.DEFAULT_RTF_DOWNGRADE_THRESHOLD,
    val rtfRecoveryThreshold: Double = VoiceAiConstants.DEFAULT_RTF_RECOVERY_THRESHOLD,
    val rtfOverloadConsecutiveHops: Int = VoiceAiConstants.DEFAULT_RTF_OVERLOAD_CONSECUTIVE_HOPS,
    val rtfRecoveryConsecutiveHops: Int = VoiceAiConstants.DEFAULT_RTF_RECOVERY_CONSECUTIVE_HOPS,
    val thermalDowngradeThreshold: ThermalLevel = ThermalLevel.SEVERE,
    val thermalRecoveryThreshold: ThermalLevel = ThermalLevel.MODERATE,
    val thermalOverloadConsecutiveSamples: Int = VoiceAiConstants.DEFAULT_THERMAL_OVERLOAD_CONSECUTIVE_SAMPLES,
    val thermalRecoveryConsecutiveSamples: Int = VoiceAiConstants.DEFAULT_THERMAL_RECOVERY_CONSECUTIVE_SAMPLES,
) {
    init {
        require(rtfDowngradeThreshold.isFinite() && rtfDowngradeThreshold > 0.0) {
            "rtfDowngradeThreshold must be finite and > 0"
        }
        require(rtfRecoveryThreshold.isFinite() && rtfRecoveryThreshold in 0.0..<rtfDowngradeThreshold) {
            "rtfRecoveryThreshold must be in [0.0, rtfDowngradeThreshold)"
        }
        require(rtfOverloadConsecutiveHops >= 1) { "rtfOverloadConsecutiveHops must be >= 1" }
        require(rtfRecoveryConsecutiveHops >= 1) { "rtfRecoveryConsecutiveHops must be >= 1" }
        require(thermalRecoveryThreshold.severity < thermalDowngradeThreshold.severity) {
            "thermalRecoveryThreshold must be strictly below thermalDowngradeThreshold"
        }
        require(thermalOverloadConsecutiveSamples >= 1) { "thermalOverloadConsecutiveSamples must be >= 1" }
        require(thermalRecoveryConsecutiveSamples >= 1) { "thermalRecoveryConsecutiveSamples must be >= 1" }
    }

    /** Per ADR 0006 §2 & §3, WebRTC pre-VAD capture AGC is unconditionally disabled. */
    val effectivePreVadAgc: Boolean
        get() = false
}

/** Resolved effective pipeline configuration for a single audio state. */
data class EffectiveTierResolution(
    val requestedTier: VoiceEnhancementTier,
    val effectiveTier: VoiceEnhancementTier,
    val reason: VoiceFallbackReason,
    val isBypassed: Boolean,
    val enableLinearAec: Boolean,
    val enableWebRtcNs: Boolean,
    val enableNeuralNs: Boolean,
    val enablePostVadAgc: Boolean,
    val enablePreVadAgc: Boolean = false,
    val isCloudOnly: Boolean = false,
)

/**
 * Pure helper computing effective enhancement tier and DSP stage flags.
 *
 * Hi-Res / Music mode unconditionally overrides the active tier to [VoiceEnhancementTier.OFF]
 * without mutating the user's persisted [requestedTier].
 */
fun resolveEffectiveEnhancementTier(
    requestedTier: VoiceEnhancementTier,
    channelProfile: VoiceChannelAudioProfile,
    hiResAudioEnabled: Boolean,
    postVadAgcEnabled: Boolean = true,
    voiceprintEnrolled: Boolean = true,
): EffectiveTierResolution {
    if (channelProfile.isMusicHiFi || hiResAudioEnabled) {
        return EffectiveTierResolution(
            requestedTier = requestedTier,
            effectiveTier = VoiceEnhancementTier.OFF,
            reason = VoiceFallbackReason.HIRES_OR_MUSIC_BYPASS,
            isBypassed = true,
            enableLinearAec = false,
            enableWebRtcNs = false,
            enableNeuralNs = false,
            enablePostVadAgc = false,
            enablePreVadAgc = false,
            isCloudOnly = false,
        )
    }

    val effectiveTier: VoiceEnhancementTier
    val reason: VoiceFallbackReason
    if (requestedTier.requiresVoiceprint && !voiceprintEnrolled) {
        effectiveTier = VoiceEnhancementTier.STUDIO_AI
        reason = VoiceFallbackReason.VOICEPRINT_MISSING
    } else {
        effectiveTier = requestedTier
        reason = VoiceFallbackReason.NONE
    }

    val isOff = effectiveTier == VoiceEnhancementTier.OFF
    return EffectiveTierResolution(
        requestedTier = requestedTier,
        effectiveTier = effectiveTier,
        reason = reason,
        isBypassed = isOff,
        enableLinearAec = !isOff,
        enableWebRtcNs = !isOff && !effectiveTier.disablesWebRtcNs,
        enableNeuralNs = effectiveTier.usesNeuralNs,
        enablePostVadAgc = !isOff && postVadAgcEnabled,
        enablePreVadAgc = false,
        isCloudOnly = effectiveTier.isCloudOnly,
    )
}

/** Emitted when [VoiceFallbackStateMachine] changes the active tier. */
data class VoiceFallbackTransition(
    val previousTier: VoiceEnhancementTier,
    val nextTier: VoiceEnhancementTier,
    val reason: VoiceFallbackReason,
)

/**
 * Redacted telemetry snapshot safe for UI banners, diagnostics, and ClientMcpBridge.
 * Contains zero biometric data, PCM samples, or local file paths (ADR 0006 §7.3).
 */
data class RedactedVoiceTelemetry(
    val requestedTier: VoiceEnhancementTier,
    val activeTier: VoiceEnhancementTier,
    val fallbackReason: VoiceFallbackReason,
    val rtfEma: Double,
    val thermalLevel: ThermalLevel,
    val voiceprintEnrolled: Boolean,
    val hardwareAecAvailable: Boolean,
    val processedHopCount: Long,
    val downgradeCount: Long,
    val errorCount: Long,
    val isCloudOnly: Boolean = false,
)

/**
 * Hysteresis fallback state machine driven by per-hop Real-Time Factor (`RTF > 0.5`)
 * and device thermal status (`PowerManager.THERMAL_STATUS_*`).
 *
 * Automatic overload downgrades walk the ADR 0006 ladder down to [VoiceEnhancementTier.STANDARD]
 * so voice calls preserve linear AEC and baseline NS instead of dropping all protection.
 */
class VoiceFallbackStateMachine(
    private var config: VoiceEnhancementConfig = VoiceEnhancementConfig(),
    private val allowAutoRecovery: Boolean = true,
) {
    @Volatile
    var requestedTier: VoiceEnhancementTier = config.requestedTier
        private set

    @Volatile
    var activeTier: VoiceEnhancementTier = config.requestedTier
        private set

    @Volatile
    var fallbackReason: VoiceFallbackReason = VoiceFallbackReason.NONE
        private set

    var consecutiveOverloadHops: Int = 0
        private set

    var consecutiveRecoveryHops: Int = 0
        private set

    var consecutiveThermalOverloadSamples: Int = 0
        private set

    var consecutiveThermalRecoverySamples: Int = 0
        private set

    @Volatile
    var lastRtf: Double = 0.0
        private set

    @Volatile
    var rtfEma: Double = 0.0
        private set

    @Volatile
    var lastThermalLevel: ThermalLevel = ThermalLevel.NONE
        private set

    @Volatile
    var downgradeCount: Long = 0L
        private set

    @Synchronized
    fun updateConfig(newConfig: VoiceEnhancementConfig) {
        val tierChanged = newConfig.requestedTier != requestedTier
        config = newConfig
        if (tierChanged) {
            requestedTier = newConfig.requestedTier
            activeTier = newConfig.requestedTier
            fallbackReason = VoiceFallbackReason.NONE
            resetCounters()
        }
    }

    @Synchronized
    fun setRequestedTier(tier: VoiceEnhancementTier) {
        requestedTier = tier
        activeTier = tier
        fallbackReason = VoiceFallbackReason.NONE
        config = config.copy(requestedTier = tier)
        resetCounters()
    }

    @Synchronized
    fun recordHopRtf(rawRtf: Double): VoiceFallbackTransition? {
        val sanitized = when {
            !rawRtf.isFinite() -> config.rtfDowngradeThreshold + 0.5
            rawRtf < 0.0 -> 0.0
            else -> rawRtf
        }
        lastRtf = sanitized
        rtfEma = if (rtfEma == 0.0) sanitized else (EMA_ALPHA * sanitized + (1.0 - EMA_ALPHA) * rtfEma)

        if (sanitized > config.rtfDowngradeThreshold) {
            consecutiveOverloadHops += 1
            consecutiveRecoveryHops = 0
            if (consecutiveOverloadHops >= config.rtfOverloadConsecutiveHops) {
                consecutiveOverloadHops = 0
                return stepDownForOverload(VoiceFallbackReason.RTF_OVERLOAD)
            }
            return null
        }

        consecutiveOverloadHops = 0
        if (
            allowAutoRecovery &&
            activeTier.ordinal < requestedTier.ordinal &&
            sanitized < config.rtfRecoveryThreshold &&
            lastThermalLevel.severity <= config.thermalRecoveryThreshold.severity &&
            (fallbackReason == VoiceFallbackReason.RTF_OVERLOAD || fallbackReason == VoiceFallbackReason.THERMAL_THROTTLE)
        ) {
            consecutiveRecoveryHops += 1
            if (consecutiveRecoveryHops >= config.rtfRecoveryConsecutiveHops) {
                consecutiveRecoveryHops = 0
                return stepUpOneTier()
            }
        } else {
            consecutiveRecoveryHops = 0
        }
        return null
    }

    @Synchronized
    fun recordAndroidThermalStatus(status: Int): VoiceFallbackTransition? =
        recordThermalStatus(ThermalLevel.fromAndroidThermalStatus(status))

    @Synchronized
    fun recordThermalStatus(level: ThermalLevel): VoiceFallbackTransition? {
        lastThermalLevel = level
        if (level.severity >= config.thermalDowngradeThreshold.severity) {
            consecutiveThermalOverloadSamples += 1
            consecutiveThermalRecoverySamples = 0
            consecutiveRecoveryHops = 0

            // CRITICAL or worse drops immediately to STANDARD to protect thermals/audio stability.
            if (level.severity >= ThermalLevel.CRITICAL.severity) {
                consecutiveThermalOverloadSamples = 0
                return forceDowngradeInternal(
                    reason = VoiceFallbackReason.THERMAL_THROTTLE,
                    targetTier = VoiceEnhancementTier.STANDARD,
                )
            }
            if (consecutiveThermalOverloadSamples >= config.thermalOverloadConsecutiveSamples) {
                consecutiveThermalOverloadSamples = 0
                return stepDownForOverload(VoiceFallbackReason.THERMAL_THROTTLE)
            }
            return null
        }

        consecutiveThermalOverloadSamples = 0
        if (level.severity <= config.thermalRecoveryThreshold.severity) {
            consecutiveThermalRecoverySamples += 1
            if (
                allowAutoRecovery &&
                fallbackReason == VoiceFallbackReason.THERMAL_THROTTLE &&
                activeTier.ordinal < requestedTier.ordinal &&
                consecutiveThermalRecoverySamples >= config.thermalRecoveryConsecutiveSamples &&
                lastRtf < config.rtfRecoveryThreshold
            ) {
                consecutiveThermalRecoverySamples = 0
                return stepUpOneTier()
            }
        } else {
            consecutiveThermalRecoverySamples = 0
        }
        return null
    }

    @Synchronized
    fun forceDowngrade(
        reason: VoiceFallbackReason,
        targetTier: VoiceEnhancementTier = VoiceEnhancementTier.STANDARD,
    ): VoiceFallbackTransition? = forceDowngradeInternal(reason, targetTier)

    @Synchronized
    fun retryRequestedTier(): VoiceFallbackTransition? {
        if (activeTier == requestedTier && fallbackReason == VoiceFallbackReason.NONE) {
            return null
        }
        val prev = activeTier
        activeTier = requestedTier
        fallbackReason = VoiceFallbackReason.NONE
        resetCounters()
        return VoiceFallbackTransition(prev, activeTier, VoiceFallbackReason.NONE)
    }

    private fun stepDownForOverload(reason: VoiceFallbackReason): VoiceFallbackTransition? {
        if (activeTier.ordinal <= VoiceEnhancementTier.STANDARD.ordinal) {
            return null
        }
        val next = activeTier.nextLowerTier ?: return null
        val boundedNext = if (next.ordinal < VoiceEnhancementTier.STANDARD.ordinal) {
            VoiceEnhancementTier.STANDARD
        } else {
            next
        }
        return applyDowngrade(boundedNext, reason)
    }

    private fun forceDowngradeInternal(
        reason: VoiceFallbackReason,
        targetTier: VoiceEnhancementTier,
    ): VoiceFallbackTransition? {
        if (activeTier.ordinal <= targetTier.ordinal) {
            return null
        }
        return applyDowngrade(targetTier, reason)
    }

    private fun applyDowngrade(
        nextTier: VoiceEnhancementTier,
        reason: VoiceFallbackReason,
    ): VoiceFallbackTransition {
        val prev = activeTier
        activeTier = nextTier
        fallbackReason = reason
        downgradeCount += 1L
        consecutiveRecoveryHops = 0
        consecutiveThermalRecoverySamples = 0
        return VoiceFallbackTransition(prev, nextTier, reason)
    }

    private fun stepUpOneTier(): VoiceFallbackTransition? {
        val nextOrdinal = (activeTier.ordinal + 1).coerceAtMost(requestedTier.ordinal)
        if (nextOrdinal == activeTier.ordinal) {
            return null
        }
        val prev = activeTier
        activeTier = VoiceEnhancementTier.entries[nextOrdinal]
        if (activeTier == requestedTier) {
            fallbackReason = VoiceFallbackReason.NONE
        }
        return VoiceFallbackTransition(prev, activeTier, fallbackReason)
    }

    private fun resetCounters() {
        consecutiveOverloadHops = 0
        consecutiveRecoveryHops = 0
        consecutiveThermalOverloadSamples = 0
        consecutiveThermalRecoverySamples = 0
    }

    companion object {
        private const val EMA_ALPHA = 0.2
    }
}

// --- Voice model manifest DTOs aligned 1:1 with protocol/voice-models.schema.json ---

@Serializable
enum class VoiceModelTier(val wireValue: String) {
    @SerialName("fallback_builtin")
    FALLBACK_BUILTIN("fallback_builtin"),

    @SerialName("standard")
    STANDARD("standard"),

    @SerialName("low_latency")
    LOW_LATENCY("low_latency"),

    @SerialName("bvc_l1")
    BVC_L1("bvc_l1"),

    @SerialName("bvc_l2a")
    BVC_L2A("bvc_l2a"),

    @SerialName("bvc_l2b_tse")
    BVC_L2B_TSE("bvc_l2b_tse"),

    @SerialName("neural_aes")
    NEURAL_AES("neural_aes"),
}

@Serializable
enum class VoiceModelRuntime(val wireValue: String) {
    @SerialName("builtin")
    BUILTIN("builtin"),

    @SerialName("tract")
    TRACT("tract"),

    @SerialName("onnx_runtime")
    ONNX_RUNTIME("onnx_runtime"),

    @SerialName("rnnoise")
    RNNOISE("rnnoise"),
}

@Serializable
enum class VoiceModelFormat(val wireValue: String) {
    @SerialName("builtin")
    BUILTIN("builtin"),

    @SerialName("tar_gz")
    TAR_GZ("tar_gz"),

    @SerialName("onnx")
    ONNX("onnx"),

    @SerialName("raw_weights")
    RAW_WEIGHTS("raw_weights"),
}

@Serializable
data class VoiceModelCapabilities(
    @SerialName("requires_far_end_ref")
    val requiresFarEndRef: Boolean,
    @SerialName("requires_voiceprint")
    val requiresVoiceprint: Boolean,
    @SerialName("emits_target_prob")
    val emitsTargetProb: Boolean,
    @SerialName("supports_streaming")
    val supportsStreaming: Boolean = true,
    @SerialName("requires_resampling_adapter")
    val requiresResamplingAdapter: Boolean = false,
    @SerialName("local_only")
    val localOnly: Boolean = true,
    @SerialName("bundled_builtin")
    val bundledBuiltin: Boolean = false,
)

@Serializable
data class VoiceModelEntry(
    val id: String,
    @SerialName("display_name")
    val displayName: String,
    val family: String,
    val tier: VoiceModelTier,
    val runtime: VoiceModelRuntime,
    val format: VoiceModelFormat,
    val license: String,
    @SerialName("size_bytes")
    val sizeBytes: Long,
    @SerialName("checksum_algorithm")
    val checksumAlgorithm: String,
    val sha256: String,
    @SerialName("mirror_urls")
    val mirrorUrls: List<String>,
    @SerialName("sample_rate_hz")
    val sampleRateHz: Int,
    @SerialName("hop_samples")
    val hopSamples: Int,
    @SerialName("lookahead_samples")
    val lookaheadSamples: Int,
    @SerialName("min_client_version")
    val minClientVersion: String,
    val capabilities: VoiceModelCapabilities,
    val deprecated: Boolean = false,
    val notes: String? = null,
)

@Serializable
data class VoiceModelManifest(
    @SerialName("schema_version")
    val schemaVersion: Int,
    @SerialName("generated_at")
    val generatedAt: String,
    @SerialName("default_mirror_urls")
    val defaultMirrorUrls: List<String>,
    val models: List<VoiceModelEntry>,
)
