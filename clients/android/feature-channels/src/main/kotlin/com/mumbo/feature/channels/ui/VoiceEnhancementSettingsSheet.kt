package com.mumbo.feature.channels.ui

import androidx.compose.foundation.BorderStroke
import androidx.compose.foundation.background
import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.PaddingValues
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.text.KeyboardOptions
import androidx.compose.foundation.verticalScroll
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.filled.BatterySaver
import androidx.compose.material.icons.filled.CheckCircle
import androidx.compose.material.icons.filled.Delete
import androidx.compose.material.icons.filled.Download
import androidx.compose.material.icons.filled.Lock
import androidx.compose.material.icons.filled.MusicNote
import androidx.compose.material.icons.filled.RadioButtonChecked
import androidx.compose.material.icons.filled.RadioButtonUnchecked
import androidx.compose.material.icons.filled.RecordVoiceOver
import androidx.compose.material.icons.filled.Verified
import androidx.compose.material.icons.filled.Warning
import androidx.compose.material3.AlertDialog
import androidx.compose.material3.Button
import androidx.compose.material3.ButtonDefaults
import androidx.compose.material3.CircularProgressIndicator
import androidx.compose.material3.ExperimentalMaterial3Api
import androidx.compose.material3.HorizontalDivider
import androidx.compose.material3.Icon
import androidx.compose.material3.IconButton
import androidx.compose.material3.LinearProgressIndicator
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.ModalBottomSheet
import androidx.compose.material3.OutlinedButton
import androidx.compose.material3.OutlinedTextField
import androidx.compose.material3.OutlinedTextFieldDefaults
import androidx.compose.material3.SheetValue
import androidx.compose.material3.Surface
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.material3.rememberModalBottomSheetState
import androidx.compose.runtime.Composable
import androidx.compose.runtime.Immutable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.alpha
import androidx.compose.ui.draw.clip
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.vector.ImageVector
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.selected
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.input.KeyboardType
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import com.mumbo.core.voice.LocalVoiceprintStore
import com.mumbo.core.voice.RedactedVoiceTelemetry
import com.mumbo.core.voice.ThermalLevel
import com.mumbo.core.voice.VoiceChannelAudioProfile
import com.mumbo.core.voice.VoiceEnhancementTier
import com.mumbo.core.voice.VoiceFallbackReason
import com.mumbo.core.voice.VoiceModelDownloadProgress
import com.mumbo.core.voice.VoiceModelDownloadResult
import com.mumbo.core.voice.VoiceModelEntry
import com.mumbo.core.voice.VoiceModelTier
import com.mumbo.core.voice.VoiceModelValidation
import java.text.DateFormat
import java.util.Date
import java.util.Locale
import kotlin.math.roundToInt

/**
 * Semantic readiness badge for each voice enhancement tier, replicated from
 * `docs/ui-reference/voice-ai-3a/README.md` and `design-tokens.md` §4.
 */
enum class VoiceEnhancementTierBadge(
    val label: String,
    val accessibilitySummary: String,
) {
    BUILTIN(
        label = "Built-in",
        accessibilitySummary = "Built-in, no download required",
    ),
    READY(
        label = "Ready",
        accessibilitySummary = "Models downloaded and ready",
    ),
    NOT_DOWNLOADED(
        label = "Not Downloaded",
        accessibilitySummary = "Requires on-demand model download",
    ),
    VOICEPRINT_REQUIRED(
        label = "Voiceprint Required",
        accessibilitySummary = "Requires local voiceprint enrollment",
    ),
    BYPASSED_HIRES(
        label = "Bypassed (Hi-Res)",
        accessibilitySummary = "Automatically bypassed in Hi-Res Audio mode",
    ),
    DEGRADED_FALLBACK(
        label = "Standard Fallback",
        accessibilitySummary = "Temporarily degraded to Standard fallback due to CPU or thermal budget",
    ),
}

/** UI download/verification state for a single catalog entry in the Model Manager card. */
sealed interface VoiceModelUiStatus {
    data object Builtin : VoiceModelUiStatus
    data object NotDownloaded : VoiceModelUiStatus
    data class Downloading(
        val progress: Float,
        val receivedBytes: Long,
        val totalBytes: Long,
    ) : VoiceModelUiStatus

    data object Verifying : VoiceModelUiStatus
    data class Installed(val sha256Verified: Boolean = true) : VoiceModelUiStatus
    data class Failed(val message: String) : VoiceModelUiStatus

    val displayLabel: String
        get() = when (this) {
            Builtin -> "Built-in"
            NotDownloaded -> "Not Downloaded"
            is Downloading -> "Downloading ${(progress.coerceIn(0f, 1f) * 100f).roundToInt()}%"
            Verifying -> "Verifying SHA-256…"
            is Installed -> if (sha256Verified) "Ready (SHA-256 Verified)" else "Ready"
            is Failed -> "Download Failed"
        }
}

/** One row in the On-Demand Voice Models card. */
@Immutable
data class VoiceModelUiItem(
    val entry: VoiceModelEntry,
    val status: VoiceModelUiStatus,
)

/**
 * Redacted enrollment metadata safe for UI display.
 * Never holds embedding vectors, raw PCM bytes, or biometric hashes.
 */
@Immutable
data class LocalVoiceprintMetadata(
    val enrolledDurationSeconds: Double,
    val enrolledAtEpochMs: Long = 0L,
) {
    override fun toString(): String =
        "LocalVoiceprintMetadata(duration=${String.format(Locale.US, "%.1f", enrolledDurationSeconds)}s, data=<redacted>)"
}

/** Result of validating the custom HTTPS mirror URL input field. */
sealed interface MirrorValidationResult {
    data class Valid(val normalizedUrl: String) : MirrorValidationResult
    data class Invalid(val errorMessage: String) : MirrorValidationResult
}

/**
 * Immutable UI state for [VoiceEnhancementSettingsSheet].
 * All derived flags can be verified offline in pure JVM unit tests.
 */
@Immutable
data class VoiceEnhancementSettingsUiState(
    val requestedTier: VoiceEnhancementTier = VoiceEnhancementTier.STANDARD,
    val channelProfile: VoiceChannelAudioProfile = VoiceChannelAudioProfile.VOICE,
    val hiResAudioEnabled: Boolean = false,
    val hasLocalVoiceprint: Boolean = false,
    val voiceprintMetadata: LocalVoiceprintMetadata? = null,
    val models: List<VoiceModelUiItem> = emptyList(),
    val mirrorUrl: String = "",
    val mirrorDraft: String = "",
    val mirrorValidationError: String? = null,
    val telemetry: RedactedVoiceTelemetry? = null,
    val thermalLevel: ThermalLevel = ThermalLevel.NONE,
    val isMobileConstrained: Boolean = false,
    val dismissedDegradedBanner: Boolean = false,
    val requiredModelsReadyByTier: Map<VoiceEnhancementTier, Boolean>? = null,
) {
    val isBypassedForHiRes: Boolean
        get() = channelProfile.isMusicHiFi || hiResAudioEnabled

    val effectiveThermalLevel: ThermalLevel
        get() {
            val tLevel = telemetry?.thermalLevel ?: ThermalLevel.NONE
            return if (tLevel.severity >= thermalLevel.severity) tLevel else thermalLevel
        }

    val isThermalThrottled: Boolean
        get() = effectiveThermalLevel.severity >= ThermalLevel.SEVERE.severity

    val effectiveFallbackReason: VoiceFallbackReason
        get() {
            if (isBypassedForHiRes) return VoiceFallbackReason.HIRES_OR_MUSIC_BYPASS
            val tReason = telemetry?.fallbackReason ?: VoiceFallbackReason.NONE
            if (tReason != VoiceFallbackReason.NONE) return tReason
            if (isThermalThrottled && requestedTier.usesNeuralNs) return VoiceFallbackReason.THERMAL_THROTTLE
            return VoiceFallbackReason.NONE
        }

    val isDegraded: Boolean
        get() {
            if (isBypassedForHiRes) return false
            val t = telemetry
            val rtfOrRuntimeDegraded = t != null &&
                t.activeTier != t.requestedTier &&
                (
                    t.fallbackReason == VoiceFallbackReason.RTF_OVERLOAD ||
                        t.fallbackReason == VoiceFallbackReason.THERMAL_THROTTLE ||
                        t.fallbackReason == VoiceFallbackReason.RUNTIME_ERROR
                    )
            return rtfOrRuntimeDegraded || (isThermalThrottled && requestedTier.usesNeuralNs)
        }

    val showDegradedBanner: Boolean
        get() = isDegraded && !dismissedDegradedBanner

    val totalCacheUsageBytes: Long
        get() = models.sumOf { item ->
            if (!item.entry.capabilities.bundledBuiltin && item.status is VoiceModelUiStatus.Installed) {
                item.entry.sizeBytes.coerceAtLeast(0L)
            } else {
                0L
            }
        }

    fun hasRequiredModelsFor(tier: VoiceEnhancementTier): Boolean {
        requiredModelsReadyByTier?.get(tier)?.let { return it }
        return VoiceEnhancementUiFormatting.requiredModelsInstalled(tier, models)
    }

    fun badgeFor(tier: VoiceEnhancementTier): VoiceEnhancementTierBadge =
        VoiceEnhancementUiFormatting.tierBadge(
            tier = tier,
            isBypassedForHiRes = isBypassedForHiRes,
            hasRequiredModels = hasRequiredModelsFor(tier),
            hasLocalVoiceprint = hasLocalVoiceprint,
            isDegradedForTier = isDegraded && requestedTier == tier,
        )

    fun mobileHintFor(tier: VoiceEnhancementTier): String? =
        VoiceEnhancementUiFormatting.tierMobileConstraintHint(tier, isMobileConstrained)
}

/**
 * Pure Kotlin formatting, validation, and status-derivation helpers for
 * [VoiceEnhancementSettingsSheet] (100% JVM unit-testable, zero Android dependencies).
 */
object VoiceEnhancementUiFormatting {
    private const val KILOBYTE = 1_000.0
    private const val MEGABYTE = 1_000_000.0
    private const val GIGABYTE = 1_000_000_000.0

    fun tierDisplayName(tier: VoiceEnhancementTier): String = when (tier) {
        VoiceEnhancementTier.OFF -> "Off"
        VoiceEnhancementTier.STANDARD -> "Standard"
        VoiceEnhancementTier.STUDIO_AI -> "Studio AI"
        VoiceEnhancementTier.VOICE_LOCK_BVC -> "Voice Lock BVC"
        VoiceEnhancementTier.VOICE_ISOLATION_PRO_TSE -> "Voice Isolation Pro TSE"
    }

    fun tierShortDescription(tier: VoiceEnhancementTier): String = when (tier) {
        VoiceEnhancementTier.OFF ->
            "Passes raw microphone audio without neural suppression or Post-VAD AGC."
        VoiceEnhancementTier.STANDARD ->
            "Built-in linear AEC and baseline WebRTC noise suppression (zero download)."
        VoiceEnhancementTier.STUDIO_AI ->
            "L1 on-device neural denoising and near-field speech gating."
        VoiceEnhancementTier.VOICE_LOCK_BVC ->
            "L2a speaker-locked background voice cancellation using your local voiceprint."
        VoiceEnhancementTier.VOICE_ISOLATION_PRO_TSE ->
            "L2b streaming target-speaker extraction for overlapping nearby voices."
    }

    fun tierBadge(
        tier: VoiceEnhancementTier,
        isBypassedForHiRes: Boolean,
        hasRequiredModels: Boolean,
        hasLocalVoiceprint: Boolean,
        isDegradedForTier: Boolean = false,
    ): VoiceEnhancementTierBadge {
        if (isBypassedForHiRes && tier != VoiceEnhancementTier.OFF) {
            return VoiceEnhancementTierBadge.BYPASSED_HIRES
        }
        if (isDegradedForTier) {
            return VoiceEnhancementTierBadge.DEGRADED_FALLBACK
        }
        return when (tier) {
            VoiceEnhancementTier.OFF,
            VoiceEnhancementTier.STANDARD,
            -> VoiceEnhancementTierBadge.BUILTIN

            VoiceEnhancementTier.STUDIO_AI ->
                if (hasRequiredModels) {
                    VoiceEnhancementTierBadge.READY
                } else {
                    VoiceEnhancementTierBadge.NOT_DOWNLOADED
                }

            VoiceEnhancementTier.VOICE_LOCK_BVC,
            VoiceEnhancementTier.VOICE_ISOLATION_PRO_TSE,
            -> when {
                !hasRequiredModels -> VoiceEnhancementTierBadge.NOT_DOWNLOADED
                hasLocalVoiceprint -> VoiceEnhancementTierBadge.READY
                else -> VoiceEnhancementTierBadge.VOICEPRINT_REQUIRED
            }
        }
    }

    fun tierMobileConstraintHint(
        tier: VoiceEnhancementTier,
        isMobileConstrained: Boolean,
    ): String? {
        if (!isMobileConstrained) return null
        return when (tier) {
            VoiceEnhancementTier.VOICE_ISOLATION_PRO_TSE ->
                "Mobile-constrained: high CPU/battery load; may auto-degrade to Standard."
            VoiceEnhancementTier.VOICE_LOCK_BVC ->
                "Mobile-constrained: moderate CPU/battery usage during active voice."
            VoiceEnhancementTier.STUDIO_AI ->
                "Mobile-constrained: monitors thermal & RTF > 0.5 budget automatically."
            VoiceEnhancementTier.OFF,
            VoiceEnhancementTier.STANDARD,
            -> null
        }
    }

    fun requiredModelsInstalled(
        tier: VoiceEnhancementTier,
        models: List<VoiceModelUiItem>,
    ): Boolean {
        val requiredModelTiers: Set<VoiceModelTier> = when (tier) {
            VoiceEnhancementTier.OFF,
            VoiceEnhancementTier.STANDARD,
            -> return true

            VoiceEnhancementTier.STUDIO_AI ->
                setOf(VoiceModelTier.STANDARD, VoiceModelTier.BVC_L1)

            VoiceEnhancementTier.VOICE_LOCK_BVC ->
                setOf(VoiceModelTier.STANDARD, VoiceModelTier.BVC_L1, VoiceModelTier.BVC_L2A)

            VoiceEnhancementTier.VOICE_ISOLATION_PRO_TSE ->
                setOf(
                    VoiceModelTier.STANDARD,
                    VoiceModelTier.BVC_L1,
                    VoiceModelTier.BVC_L2A,
                    VoiceModelTier.BVC_L2B_TSE,
                )
        }

        val matching = models.filter { item ->
            !item.entry.deprecated &&
                !item.entry.capabilities.bundledBuiltin &&
                item.entry.tier in requiredModelTiers
        }
        if (matching.isEmpty()) return false
        return matching.all { it.status is VoiceModelUiStatus.Installed || it.status is VoiceModelUiStatus.Builtin }
    }

    fun formattedByteCount(bytes: Long): String {
        val clamped = bytes.coerceAtLeast(0L)
        return when {
            clamped >= GIGABYTE.toLong() ->
                String.format(Locale.US, "%.2f GB", clamped / GIGABYTE)
            clamped >= MEGABYTE.toLong() ->
                String.format(Locale.US, "%.1f MB", clamped / MEGABYTE)
            clamped >= KILOBYTE.toLong() ->
                String.format(Locale.US, "%.0f KB", clamped / KILOBYTE)
            else -> "$clamped B"
        }
    }

    fun voiceprintStatusSummary(
        metadata: LocalVoiceprintMetadata?,
        hasLocalVoiceprint: Boolean,
    ): String {
        if (!hasLocalVoiceprint) {
            return "Not enrolled • Stored on this device only (noBackupFilesDir), never uploaded"
        }
        if (metadata == null) {
            return "Enrolled • Stored on this device only (noBackupFilesDir), never uploaded"
        }
        val duration = String.format(Locale.US, "%.1fs", metadata.enrolledDurationSeconds.coerceAtLeast(0.0))
        return if (metadata.enrolledAtEpochMs > 0L) {
            val formattedDate = DateFormat.getDateTimeInstance(
                DateFormat.MEDIUM,
                DateFormat.SHORT,
                Locale.getDefault(),
            ).format(Date(metadata.enrolledAtEpochMs))
            "Enrolled ($duration) • Updated $formattedDate"
        } else {
            "Enrolled ($duration) • Stored on this device only (noBackupFilesDir)"
        }
    }

    fun degradedBannerHeadline(
        reason: VoiceFallbackReason,
        thermalLevel: ThermalLevel,
    ): String = when {
        reason == VoiceFallbackReason.THERMAL_THROTTLE ||
            thermalLevel.severity >= ThermalLevel.SEVERE.severity ->
            "Switched to Standard Fallback (Thermal Throttle)"

        reason == VoiceFallbackReason.RUNTIME_ERROR ->
            "Switched to Standard Fallback (Runtime Error)"

        else ->
            "Switched to Standard Fallback (RTF > 0.5)"
    }

    fun degradedBannerBody(
        reason: VoiceFallbackReason,
        rtfEma: Double?,
        thermalLevel: ThermalLevel,
    ): String = when {
        reason == VoiceFallbackReason.THERMAL_THROTTLE ||
            thermalLevel.severity >= ThermalLevel.SEVERE.severity ->
            "Device thermal state reached ${thermalLevel.name}. Audio continues smoothly with Standard fallback to prevent overheating."

        reason == VoiceFallbackReason.RUNTIME_ERROR ->
            "Neural voice processing encountered a runtime error. Audio continues smoothly with Standard fallback."

        else -> {
            val rtfSuffix = if (rtfEma != null && rtfEma.isFinite() && rtfEma > 0.0) {
                " (EMA ${String.format(Locale.US, "%.2f", rtfEma)})"
            } else {
                ""
            }
            "On-device neural processing exceeded real-time budget$rtfSuffix. Audio continues smoothly with Standard fallback."
        }
    }

    fun validateMirrorUrlDraft(rawDraft: String): MirrorValidationResult {
        val trimmed = rawDraft.trim()
        if (trimmed.isEmpty()) {
            return MirrorValidationResult.Valid("")
        }
        return try {
            val validated = VoiceModelValidation.validateMirrorUrl(trimmed)
            MirrorValidationResult.Valid(validated.toString())
        } catch (_: IllegalArgumentException) {
            MirrorValidationResult.Invalid(
                "Mirror URL must start with https:// and contain no embedded credentials or whitespace.",
            )
        }
    }

    fun statusFromDownloadProgress(progress: VoiceModelDownloadProgress): VoiceModelUiStatus.Downloading {
        val safeTotal = progress.totalBytes.coerceAtLeast(1L)
        val safeBytes = progress.bytesDownloaded.coerceIn(0L, safeTotal)
        val ratio = (safeBytes.toDouble() / safeTotal.toDouble()).toFloat().coerceIn(0f, 1f)
        return VoiceModelUiStatus.Downloading(
            progress = ratio,
            receivedBytes = safeBytes,
            totalBytes = safeTotal,
        )
    }

    fun statusFromDownloadResult(result: VoiceModelDownloadResult): VoiceModelUiStatus = when (result) {
        is VoiceModelDownloadResult.Installed -> VoiceModelUiStatus.Installed(sha256Verified = true)
        is VoiceModelDownloadResult.AlreadyInstalled -> VoiceModelUiStatus.Installed(sha256Verified = true)
        is VoiceModelDownloadResult.Failed -> VoiceModelUiStatus.Failed(result.message)
    }

    /** Pure state reducer helpers for deterministic unit testing and controller integration. */
    fun applySelectTier(
        state: VoiceEnhancementSettingsUiState,
        tier: VoiceEnhancementTier,
    ): VoiceEnhancementSettingsUiState {
        if (state.isBypassedForHiRes) return state
        return state.copy(
            requestedTier = tier,
            dismissedDegradedBanner = false,
        )
    }

    fun applyKeepStandard(state: VoiceEnhancementSettingsUiState): VoiceEnhancementSettingsUiState =
        state.copy(
            requestedTier = VoiceEnhancementTier.STANDARD,
            dismissedDegradedBanner = true,
        )

    fun applyMirrorDraft(
        state: VoiceEnhancementSettingsUiState,
        rawDraft: String,
    ): VoiceEnhancementSettingsUiState = when (val result = validateMirrorUrlDraft(rawDraft)) {
        is MirrorValidationResult.Valid -> state.copy(
            mirrorUrl = result.normalizedUrl,
            mirrorDraft = result.normalizedUrl,
            mirrorValidationError = null,
        )

        is MirrorValidationResult.Invalid -> state.copy(
            mirrorDraft = rawDraft,
            mirrorValidationError = result.errorMessage,
        )
    }

    fun applyResetMirror(state: VoiceEnhancementSettingsUiState): VoiceEnhancementSettingsUiState =
        state.copy(
            mirrorUrl = "",
            mirrorDraft = "",
            mirrorValidationError = null,
        )
}

/**
 * Modal bottom sheet replicating Apple's `VoiceEnhancementSettingsSection.swift`
 * (`docs/ui-reference/voice-ai-3a/`) using `NeoMumbleTokens.kt` for Light/Dark parity.
 */
@OptIn(ExperimentalMaterial3Api::class)
@Composable
fun VoiceEnhancementSettingsSheet(
    state: VoiceEnhancementSettingsUiState,
    onSelectTier: (VoiceEnhancementTier) -> Unit,
    onRetryDegraded: () -> Unit,
    onKeepStandard: () -> Unit,
    onDownloadModel: (VoiceModelEntry) -> Unit,
    onCancelDownload: (String) -> Unit,
    onDeleteModel: (VoiceModelEntry) -> Unit,
    onClearAllModels: () -> Unit,
    onApplyMirrorUrl: (String) -> Unit,
    onResetMirrorUrl: () -> Unit,
    onClearVoiceprint: () -> Unit,
    onDismiss: () -> Unit,
    voiceprintStore: LocalVoiceprintStore? = null,
    liveAudioLevelProvider: () -> Float = { 0f },
    ambientNoiseFloorProvider: () -> Float = { 0f },
    micPermissionState: MicPermissionState = MicPermissionState.UNDETERMINED,
    onRequestMicPermission: (() -> Unit)? = null,
    onAcquireAudioLease: () -> Boolean = { true },
    onReleaseAudioLease: () -> Unit = {},
    onVoiceprintEnrolled: (Double) -> Unit = {},
    onOpenEnrollment: (() -> Unit)? = null,
) {
    val palette = rememberNeoMumblePalette()
    val reducedTransparency = LocalReducedTransparency.current
    val sheetState = rememberModalBottomSheetState(skipPartiallyExpanded = true)
    val isExpanded = sheetState.currentValue == SheetValue.Expanded ||
        sheetState.targetValue == SheetValue.Expanded
    var showingEnrollmentSheet by remember { mutableStateOf(false) }

    ModalBottomSheet(
        onDismissRequest = onDismiss,
        sheetState = sheetState,
        shape = mochiSheetShape(),
        containerColor = mochiSheetContainerColor(
            palette = palette,
            isExpanded = isExpanded,
            reducedTransparency = reducedTransparency,
        ),
        contentColor = palette.labelPrimary,
        scrimColor = palette.sheetScrim,
    ) {
        VoiceEnhancementSettingsContent(
            state = state,
            onSelectTier = onSelectTier,
            onRetryDegraded = onRetryDegraded,
            onKeepStandard = onKeepStandard,
            onDownloadModel = onDownloadModel,
            onCancelDownload = onCancelDownload,
            onDeleteModel = onDeleteModel,
            onClearAllModels = onClearAllModels,
            onApplyMirrorUrl = onApplyMirrorUrl,
            onResetMirrorUrl = onResetMirrorUrl,
            onClearVoiceprint = onClearVoiceprint,
            onLaunchEnrollment = {
                if (onOpenEnrollment != null) {
                    onOpenEnrollment()
                } else {
                    showingEnrollmentSheet = true
                }
            },
            modifier = Modifier
                .fillMaxWidth()
                .verticalScroll(rememberScrollState())
                .padding(horizontal = 16.dp)
                .padding(bottom = 28.dp),
        )
    }

    if (showingEnrollmentSheet) {
        VoiceprintEnrollmentSheet(
            voiceprintStore = voiceprintStore,
            permissionState = micPermissionState,
            liveAudioLevelProvider = liveAudioLevelProvider,
            ambientNoiseFloorProvider = ambientNoiseFloorProvider,
            onRequestMicPermission = onRequestMicPermission,
            onAcquireAudioLease = onAcquireAudioLease,
            onReleaseAudioLease = onReleaseAudioLease,
            onEnrolled = { durationSeconds ->
                onVoiceprintEnrolled(durationSeconds)
            },
            onDismiss = { showingEnrollmentSheet = false },
        )
    }
}

/**
 * Reusable settings body for `VoiceEnhancementSettingsSheet` and embedded settings screens.
 */
@Composable
fun VoiceEnhancementSettingsContent(
    state: VoiceEnhancementSettingsUiState,
    onSelectTier: (VoiceEnhancementTier) -> Unit,
    onRetryDegraded: () -> Unit,
    onKeepStandard: () -> Unit,
    onDownloadModel: (VoiceModelEntry) -> Unit,
    onCancelDownload: (String) -> Unit,
    onDeleteModel: (VoiceModelEntry) -> Unit,
    onClearAllModels: () -> Unit,
    onApplyMirrorUrl: (String) -> Unit,
    onResetMirrorUrl: () -> Unit,
    onClearVoiceprint: () -> Unit,
    onLaunchEnrollment: () -> Unit,
    modifier: Modifier = Modifier,
) {
    val palette = rememberNeoMumblePalette()
    var showClearVoiceprintDialog by remember { mutableStateOf(false) }
    var showClearModelsDialog by remember { mutableStateOf(false) }
    var mirrorDraft by remember(state.mirrorDraft, state.mirrorUrl) {
        mutableStateOf(state.mirrorDraft.ifEmpty { state.mirrorUrl })
    }
    var localMirrorError by remember(state.mirrorValidationError) {
        mutableStateOf(state.mirrorValidationError)
    }

    Column(
        modifier = modifier,
        verticalArrangement = Arrangement.spacedBy(14.dp),
    ) {
        Column(
            modifier = Modifier.fillMaxWidth(),
            horizontalAlignment = Alignment.CenterHorizontally,
            verticalArrangement = Arrangement.spacedBy(4.dp),
        ) {
            Text(
                text = "Voice AI & Background Voice Cancellation",
                style = MaterialTheme.typography.titleMedium,
                fontWeight = FontWeight.Bold,
                color = palette.labelPrimary,
                textAlign = TextAlign.Center,
            )
            Text(
                text = "On-device neural 3A, BVC, and SHA-256 verified models",
                style = MaterialTheme.typography.bodySmall,
                color = palette.labelSecondary,
                textAlign = TextAlign.Center,
            )
        }

        if (state.isBypassedForHiRes) {
            HiResBypassBanner(
                preservedTier = state.requestedTier,
            )
        }

        if (state.showDegradedBanner) {
            RtfDegradedBanner(
                requestedTier = state.requestedTier,
                reason = state.effectiveFallbackReason,
                rtfEma = state.telemetry?.rtfEma,
                thermalLevel = state.effectiveThermalLevel,
                onRetry = onRetryDegraded,
                onKeepStandard = onKeepStandard,
            )
        }

        // 5-tier selector cards (`6dp` vertical gap, `12dp` corner radius)
        Column(verticalArrangement = Arrangement.spacedBy(6.dp)) {
            VoiceEnhancementTier.entries.forEach { tier ->
                val isSelected = state.requestedTier == tier
                val badge = state.badgeFor(tier)
                TierOptionCard(
                    tier = tier,
                    badge = badge,
                    isSelected = isSelected,
                    enabled = !state.isBypassedForHiRes,
                    mobileHint = state.mobileHintFor(tier),
                    onClick = { onSelectTier(tier) },
                )
            }
        }

        // Local voiceprint management card
        VoiceprintManagementCard(
            hasLocalVoiceprint = state.hasLocalVoiceprint,
            metadata = state.voiceprintMetadata,
            onLaunchEnrollment = onLaunchEnrollment,
            onRequestClearVoiceprint = { showClearVoiceprintDialog = true },
        )

        // On-demand model manager card (`14dp` radius)
        ModelManagerCard(
            models = state.models,
            totalCacheBytes = state.totalCacheUsageBytes,
            mirrorDraft = mirrorDraft,
            hasConfiguredMirror = state.mirrorUrl.isNotEmpty() || mirrorDraft.isNotEmpty(),
            mirrorValidationError = localMirrorError,
            onMirrorDraftChange = {
                mirrorDraft = it
                localMirrorError = null
            },
            onApplyMirror = {
                when (val result = VoiceEnhancementUiFormatting.validateMirrorUrlDraft(mirrorDraft)) {
                    is MirrorValidationResult.Valid -> {
                        localMirrorError = null
                        mirrorDraft = result.normalizedUrl
                        onApplyMirrorUrl(result.normalizedUrl)
                    }

                    is MirrorValidationResult.Invalid -> {
                        localMirrorError = result.errorMessage
                    }
                }
            },
            onResetMirror = {
                mirrorDraft = ""
                localMirrorError = null
                onResetMirrorUrl()
            },
            onDownloadModel = onDownloadModel,
            onCancelDownload = onCancelDownload,
            onDeleteModel = onDeleteModel,
            onRequestClearAll = { showClearModelsDialog = true },
        )

        Text(
            text = "All neural 3A and BVC models run strictly on-device with SHA-256 verification. Voiceprints remain strictly inside local noBackupFilesDir and are never uploaded or logged.",
            style = MaterialTheme.typography.labelSmall,
            color = palette.labelSecondary,
            modifier = Modifier.padding(horizontal = 4.dp),
        )
    }

    if (showClearVoiceprintDialog) {
        AlertDialog(
            onDismissRequest = { showClearVoiceprintDialog = false },
            containerColor = palette.secondaryBackground,
            titleContentColor = palette.labelPrimary,
            textContentColor = palette.labelSecondary,
            title = { Text("Clear Local Voiceprint?") },
            text = {
                Text(
                    "Removes your on-device voiceprint embedding from app-private noBackupFilesDir storage and deletes its Keystore encryption key. Voiceprints are stored on this device only and are never uploaded.",
                )
            },
            confirmButton = {
                TextButton(
                    onClick = {
                        showClearVoiceprintDialog = false
                        onClearVoiceprint()
                    },
                    colors = ButtonDefaults.textButtonColors(contentColor = palette.dangerRed),
                ) {
                    Text("Clear Local Voiceprint")
                }
            },
            dismissButton = {
                TextButton(onClick = { showClearVoiceprintDialog = false }) {
                    Text("Cancel", color = palette.labelSecondary)
                }
            },
        )
    }

    if (showClearModelsDialog) {
        AlertDialog(
            onDismissRequest = { showClearModelsDialog = false },
            containerColor = palette.secondaryBackground,
            titleContentColor = palette.labelPrimary,
            textContentColor = palette.labelSecondary,
            title = { Text("Delete All Downloaded Voice Models?") },
            text = {
                Text(
                    "Frees local cache space inside noBackupFilesDir and reverts neural tiers to the built-in Standard fallback until re-downloaded.",
                )
            },
            confirmButton = {
                TextButton(
                    onClick = {
                        showClearModelsDialog = false
                        onClearAllModels()
                    },
                    colors = ButtonDefaults.textButtonColors(contentColor = palette.dangerRed),
                ) {
                    Text("Delete Model Cache")
                }
            },
            dismissButton = {
                TextButton(onClick = { showClearModelsDialog = false }) {
                    Text("Cancel", color = palette.labelSecondary)
                }
            },
        )
    }
}

@Composable
private fun HiResBypassBanner(preservedTier: VoiceEnhancementTier) {
    val palette = rememberNeoMumblePalette()
    val shape = glassRoundedShape(12.dp)
    val preservedName = VoiceEnhancementUiFormatting.tierDisplayName(preservedTier)

    Surface(
        shape = shape,
        color = palette.accentPurple.copy(alpha = 0.12f),
        modifier = Modifier
            .fillMaxWidth()
            .semantics(mergeDescendants = true) {
                contentDescription =
                    "Hi-Res Auto-Bypass Active. Neural voice processing is bypassed while Hi-Res Audio or Music Hi-Fi mode is enabled."
            },
    ) {
        Row(
            modifier = Modifier
                .fillMaxWidth()
                .padding(10.dp),
            horizontalArrangement = Arrangement.spacedBy(10.dp),
            verticalAlignment = Alignment.Top,
        ) {
            Icon(
                imageVector = Icons.Default.MusicNote,
                contentDescription = null,
                tint = palette.accentPurple,
                modifier = Modifier.size(18.dp),
            )
            Column(verticalArrangement = Arrangement.spacedBy(2.dp)) {
                Text(
                    text = "Hi-Res / Music Hi-Fi Auto-Bypass Active",
                    style = MaterialTheme.typography.bodySmall,
                    fontWeight = FontWeight.SemiBold,
                    color = palette.labelPrimary,
                )
                Text(
                    text = "Neural 3A, BVC, and Post-VAD AGC are automatically bypassed to preserve stereo dynamic range. Your selected voice tier ($preservedName) is preserved.",
                    style = MaterialTheme.typography.labelSmall,
                    color = palette.labelSecondary,
                )
            }
        }
    }
}

@Composable
private fun RtfDegradedBanner(
    requestedTier: VoiceEnhancementTier,
    reason: VoiceFallbackReason,
    rtfEma: Double?,
    thermalLevel: ThermalLevel,
    onRetry: () -> Unit,
    onKeepStandard: () -> Unit,
) {
    val palette = rememberNeoMumblePalette()
    val shape = glassRoundedShape(12.dp)
    val headline = VoiceEnhancementUiFormatting.degradedBannerHeadline(reason, thermalLevel)
    val body = VoiceEnhancementUiFormatting.degradedBannerBody(reason, rtfEma, thermalLevel)
    val tierName = VoiceEnhancementUiFormatting.tierDisplayName(requestedTier)

    Surface(
        shape = shape,
        color = palette.warningOrange.copy(alpha = 0.14f),
        modifier = Modifier.fillMaxWidth(),
    ) {
        Column(
            modifier = Modifier
                .fillMaxWidth()
                .padding(12.dp),
            verticalArrangement = Arrangement.spacedBy(8.dp),
        ) {
            Row(
                horizontalArrangement = Arrangement.spacedBy(10.dp),
                verticalAlignment = Alignment.Top,
            ) {
                Icon(
                    imageVector = Icons.Default.Warning,
                    contentDescription = null,
                    tint = palette.warningOrange,
                    modifier = Modifier.size(18.dp),
                )
                Column(verticalArrangement = Arrangement.spacedBy(2.dp)) {
                    Text(
                        text = headline,
                        style = MaterialTheme.typography.bodySmall,
                        fontWeight = FontWeight.SemiBold,
                        color = palette.labelPrimary,
                    )
                    Text(
                        text = body,
                        style = MaterialTheme.typography.labelSmall,
                        color = palette.labelSecondary,
                    )
                }
            }

            Row(horizontalArrangement = Arrangement.spacedBy(10.dp)) {
                Button(
                    onClick = onRetry,
                    shape = CircleShape,
                    colors = ButtonDefaults.buttonColors(
                        containerColor = palette.accentBlue,
                        contentColor = Color.White,
                    ),
                    contentPadding = PaddingValues(horizontal = 14.dp, vertical = 6.dp),
                ) {
                    Text(
                        text = "Retry $tierName",
                        style = MaterialTheme.typography.labelMedium,
                    )
                }
                OutlinedButton(
                    onClick = onKeepStandard,
                    shape = CircleShape,
                    border = BorderStroke(1.dp, palette.labelPrimary.copy(alpha = 0.18f)),
                    contentPadding = PaddingValues(horizontal = 14.dp, vertical = 6.dp),
                ) {
                    Text(
                        text = "Keep Standard",
                        style = MaterialTheme.typography.labelMedium,
                        color = palette.labelPrimary,
                    )
                }
            }
        }
    }
}

@Composable
private fun TierOptionCard(
    tier: VoiceEnhancementTier,
    badge: VoiceEnhancementTierBadge,
    isSelected: Boolean,
    enabled: Boolean,
    mobileHint: String?,
    onClick: () -> Unit,
) {
    val palette = rememberNeoMumblePalette()
    val shape = glassRoundedShape(12.dp)
    val fill = if (isSelected) {
        palette.accentBlue.copy(alpha = 0.08f)
    } else {
        palette.labelPrimary.copy(alpha = 0.03f)
    }
    val stroke = if (isSelected) {
        palette.accentBlue.copy(alpha = 0.35f)
    } else {
        palette.labelPrimary.copy(alpha = 0.06f)
    }
    val title = VoiceEnhancementUiFormatting.tierDisplayName(tier)
    val description = VoiceEnhancementUiFormatting.tierShortDescription(tier)

    Surface(
        shape = shape,
        color = fill,
        border = BorderStroke(1.dp, stroke),
        modifier = Modifier
            .fillMaxWidth()
            .alpha(if (enabled) 1f else 0.58f)
            .clip(shape)
            .clickable(
                enabled = enabled,
                role = Role.RadioButton,
                onClick = onClick,
            )
            .semantics {
                selected = isSelected
                contentDescription = "$title, ${badge.accessibilitySummary}"
            },
    ) {
        Row(
            modifier = Modifier
                .fillMaxWidth()
                .padding(10.dp),
            horizontalArrangement = Arrangement.spacedBy(10.dp),
            verticalAlignment = Alignment.Top,
        ) {
            Icon(
                imageVector = if (isSelected) {
                    Icons.Default.RadioButtonChecked
                } else {
                    Icons.Default.RadioButtonUnchecked
                },
                contentDescription = null,
                tint = if (isSelected) palette.accentBlue else palette.labelSecondary,
                modifier = Modifier
                    .padding(top = 2.dp)
                    .size(18.dp),
            )
            Column(
                modifier = Modifier.weight(1f),
                verticalArrangement = Arrangement.spacedBy(3.dp),
            ) {
                Row(
                    modifier = Modifier.fillMaxWidth(),
                    verticalAlignment = Alignment.CenterVertically,
                    horizontalArrangement = Arrangement.spacedBy(6.dp),
                ) {
                    Text(
                        text = title,
                        style = MaterialTheme.typography.bodySmall,
                        fontWeight = if (isSelected) FontWeight.SemiBold else FontWeight.Normal,
                        color = palette.labelPrimary,
                        maxLines = 1,
                        overflow = TextOverflow.Ellipsis,
                        modifier = Modifier.weight(1f),
                    )
                    TierStatusPill(badge = badge)
                }
                Text(
                    text = description,
                    style = MaterialTheme.typography.labelSmall,
                    color = palette.labelSecondary,
                )
                if (mobileHint != null) {
                    Row(
                        horizontalArrangement = Arrangement.spacedBy(4.dp),
                        verticalAlignment = Alignment.CenterVertically,
                    ) {
                        Icon(
                            imageVector = Icons.Default.BatterySaver,
                            contentDescription = null,
                            tint = palette.warningOrange,
                            modifier = Modifier.size(12.dp),
                        )
                        Text(
                            text = mobileHint,
                            style = MaterialTheme.typography.labelSmall,
                            color = palette.warningOrange,
                        )
                    }
                }
            }
        }
    }
}

@Composable
private fun TierStatusPill(badge: VoiceEnhancementTierBadge) {
    val palette = rememberNeoMumblePalette()
    val (fg, bg, icon) = badgeVisuals(badge, palette)

    Row(
        modifier = Modifier
            .clip(CircleShape)
            .background(bg)
            .padding(horizontal = 8.dp, vertical = 3.dp),
        horizontalArrangement = Arrangement.spacedBy(4.dp),
        verticalAlignment = Alignment.CenterVertically,
    ) {
        Icon(
            imageVector = icon,
            contentDescription = null,
            tint = fg,
            modifier = Modifier.size(11.dp),
        )
        Text(
            text = badge.label,
            style = MaterialTheme.typography.labelSmall,
            fontWeight = FontWeight.Medium,
            color = fg,
            maxLines = 1,
        )
    }
}

private data class BadgeVisual(
    val foreground: Color,
    val background: Color,
    val icon: ImageVector,
)

private fun badgeVisuals(
    badge: VoiceEnhancementTierBadge,
    palette: NeoMumblePalette,
): BadgeVisual = when (badge) {
    VoiceEnhancementTierBadge.BUILTIN -> BadgeVisual(
        foreground = palette.labelSecondary,
        background = palette.labelSecondary.copy(alpha = 0.14f),
        icon = Icons.Default.Verified,
    )

    VoiceEnhancementTierBadge.READY -> BadgeVisual(
        foreground = palette.activeGreen,
        background = palette.activeGreen.copy(alpha = 0.16f),
        icon = Icons.Default.CheckCircle,
    )

    VoiceEnhancementTierBadge.NOT_DOWNLOADED -> BadgeVisual(
        foreground = palette.accentBlue,
        background = palette.accentBlue.copy(alpha = 0.14f),
        icon = Icons.Default.Download,
    )

    VoiceEnhancementTierBadge.VOICEPRINT_REQUIRED -> BadgeVisual(
        foreground = palette.warningOrange,
        background = palette.warningOrange.copy(alpha = 0.16f),
        icon = Icons.Default.RecordVoiceOver,
    )

    VoiceEnhancementTierBadge.BYPASSED_HIRES -> BadgeVisual(
        foreground = palette.accentPurple,
        background = palette.accentPurple.copy(alpha = 0.16f),
        icon = Icons.Default.MusicNote,
    )

    VoiceEnhancementTierBadge.DEGRADED_FALLBACK -> BadgeVisual(
        foreground = palette.warningOrange,
        background = palette.warningOrange.copy(alpha = 0.20f),
        icon = Icons.Default.Warning,
    )
}

@Composable
private fun VoiceprintManagementCard(
    hasLocalVoiceprint: Boolean,
    metadata: LocalVoiceprintMetadata?,
    onLaunchEnrollment: () -> Unit,
    onRequestClearVoiceprint: () -> Unit,
) {
    val palette = rememberNeoMumblePalette()
    val shape = glassRoundedShape(14.dp)

    Surface(
        shape = shape,
        color = palette.labelPrimary.copy(alpha = 0.035f),
        border = BorderStroke(1.dp, palette.labelPrimary.copy(alpha = 0.08f)),
        modifier = Modifier.fillMaxWidth(),
    ) {
        Column(
            modifier = Modifier
                .fillMaxWidth()
                .padding(12.dp),
            verticalArrangement = Arrangement.spacedBy(8.dp),
        ) {
            Row(
                horizontalArrangement = Arrangement.spacedBy(8.dp),
                verticalAlignment = Alignment.CenterVertically,
            ) {
                Icon(
                    imageVector = Icons.Default.RecordVoiceOver,
                    contentDescription = null,
                    tint = if (hasLocalVoiceprint) palette.activeGreen else palette.labelSecondary,
                    modifier = Modifier.size(20.dp),
                )
                Column(modifier = Modifier.weight(1f)) {
                    Text(
                        text = "Local Voiceprint (BVC L2a / L2b)",
                        style = MaterialTheme.typography.bodySmall,
                        fontWeight = FontWeight.Medium,
                        color = palette.labelPrimary,
                    )
                    Text(
                        text = VoiceEnhancementUiFormatting.voiceprintStatusSummary(
                            metadata = metadata,
                            hasLocalVoiceprint = hasLocalVoiceprint,
                        ),
                        style = MaterialTheme.typography.labelSmall,
                        color = palette.labelSecondary,
                    )
                }
            }

            Row(
                horizontalArrangement = Arrangement.spacedBy(8.dp),
                verticalAlignment = Alignment.CenterVertically,
            ) {
                Button(
                    onClick = onLaunchEnrollment,
                    shape = CircleShape,
                    colors = ButtonDefaults.buttonColors(
                        containerColor = palette.accentBlue,
                        contentColor = Color.White,
                    ),
                    contentPadding = PaddingValues(horizontal = 14.dp, vertical = 6.dp),
                ) {
                    Icon(
                        imageVector = Icons.Default.Lock,
                        contentDescription = null,
                        modifier = Modifier.size(14.dp),
                    )
                    Spacer(modifier = Modifier.width(6.dp))
                    Text(
                        text = if (hasLocalVoiceprint) "Re-Enroll Voiceprint" else "Enroll Voiceprint (5–10s)",
                        style = MaterialTheme.typography.labelMedium,
                    )
                }

                if (hasLocalVoiceprint) {
                    OutlinedButton(
                        onClick = onRequestClearVoiceprint,
                        shape = CircleShape,
                        border = BorderStroke(1.dp, palette.dangerRed.copy(alpha = 0.45f)),
                        contentPadding = PaddingValues(horizontal = 12.dp, vertical = 6.dp),
                    ) {
                        Icon(
                            imageVector = Icons.Default.Delete,
                            contentDescription = null,
                            tint = palette.dangerRed,
                            modifier = Modifier.size(14.dp),
                        )
                        Spacer(modifier = Modifier.width(4.dp))
                        Text(
                            text = "Clear",
                            style = MaterialTheme.typography.labelMedium,
                            color = palette.dangerRed,
                        )
                    }
                }
            }
        }
    }
}

@Composable
private fun ModelManagerCard(
    models: List<VoiceModelUiItem>,
    totalCacheBytes: Long,
    mirrorDraft: String,
    hasConfiguredMirror: Boolean,
    mirrorValidationError: String?,
    onMirrorDraftChange: (String) -> Unit,
    onApplyMirror: () -> Unit,
    onResetMirror: () -> Unit,
    onDownloadModel: (VoiceModelEntry) -> Unit,
    onCancelDownload: (String) -> Unit,
    onDeleteModel: (VoiceModelEntry) -> Unit,
    onRequestClearAll: () -> Unit,
) {
    val palette = rememberNeoMumblePalette()
    val shape = glassRoundedShape(14.dp)

    Surface(
        shape = shape,
        color = palette.labelPrimary.copy(alpha = 0.035f),
        border = BorderStroke(1.dp, palette.labelPrimary.copy(alpha = 0.08f)),
        modifier = Modifier.fillMaxWidth(),
    ) {
        Column(
            modifier = Modifier
                .fillMaxWidth()
                .padding(12.dp),
            verticalArrangement = Arrangement.spacedBy(10.dp),
        ) {
            Row(
                modifier = Modifier.fillMaxWidth(),
                verticalAlignment = Alignment.CenterVertically,
                horizontalArrangement = Arrangement.spacedBy(8.dp),
            ) {
                Text(
                    text = "On-Demand Voice Models",
                    style = MaterialTheme.typography.bodySmall,
                    fontWeight = FontWeight.SemiBold,
                    color = palette.labelPrimary,
                    modifier = Modifier.weight(1f),
                )
                Text(
                    text = "Cache: ${VoiceEnhancementUiFormatting.formattedByteCount(totalCacheBytes)}",
                    style = MaterialTheme.typography.labelSmall,
                    color = palette.labelSecondary,
                )
                if (totalCacheBytes > 0L) {
                    TextButton(
                        onClick = onRequestClearAll,
                        contentPadding = PaddingValues(horizontal = 6.dp, vertical = 0.dp),
                    ) {
                        Text(
                            text = "Clear Cache",
                            style = MaterialTheme.typography.labelSmall,
                            color = palette.dangerRed,
                        )
                    }
                }
            }

            if (models.isEmpty()) {
                Text(
                    text = "No voice model manifest loaded yet. Built-in Standard processing remains active.",
                    style = MaterialTheme.typography.labelSmall,
                    color = palette.labelSecondary,
                )
            } else {
                models.forEach { item ->
                    ModelRow(
                        item = item,
                        onDownload = { onDownloadModel(item.entry) },
                        onCancel = { onCancelDownload(item.entry.id) },
                        onDelete = { onDeleteModel(item.entry) },
                    )
                }
            }

            HorizontalDivider(color = palette.glassBorder)

            Column(verticalArrangement = Arrangement.spacedBy(6.dp)) {
                Text(
                    text = "Custom Model Mirror URL (Optional HTTPS)",
                    style = MaterialTheme.typography.labelSmall,
                    fontWeight = FontWeight.Medium,
                    color = palette.labelSecondary,
                )
                Row(
                    modifier = Modifier.fillMaxWidth(),
                    verticalAlignment = Alignment.CenterVertically,
                    horizontalArrangement = Arrangement.spacedBy(8.dp),
                ) {
                    OutlinedTextField(
                        value = mirrorDraft,
                        onValueChange = onMirrorDraftChange,
                        singleLine = true,
                        placeholder = {
                            Text(
                                text = "https://models.example.invalid/mumbo/voice/v1/",
                                style = MaterialTheme.typography.labelSmall,
                                maxLines = 1,
                                overflow = TextOverflow.Ellipsis,
                            )
                        },
                        textStyle = MaterialTheme.typography.labelSmall.copy(color = palette.labelPrimary),
                        keyboardOptions = KeyboardOptions(keyboardType = KeyboardType.Uri),
                        isError = mirrorValidationError != null,
                        colors = OutlinedTextFieldDefaults.colors(
                            focusedContainerColor = palette.glassSurface,
                            unfocusedContainerColor = palette.glassSurface,
                            focusedBorderColor = palette.accentBlue.copy(alpha = 0.6f),
                            unfocusedBorderColor = palette.glassBorder,
                            focusedTextColor = palette.labelPrimary,
                            unfocusedTextColor = palette.labelPrimary,
                        ),
                        modifier = Modifier.weight(1f),
                    )
                    OutlinedButton(
                        onClick = onApplyMirror,
                        shape = CircleShape,
                        border = palette.glassBorderStroke(),
                        contentPadding = PaddingValues(horizontal = 12.dp, vertical = 6.dp),
                    ) {
                        Text(
                            text = "Apply",
                            style = MaterialTheme.typography.labelSmall,
                            color = palette.labelPrimary,
                        )
                    }
                    if (hasConfiguredMirror) {
                        TextButton(
                            onClick = onResetMirror,
                            contentPadding = PaddingValues(horizontal = 6.dp, vertical = 0.dp),
                        ) {
                            Text(
                                text = "Reset",
                                style = MaterialTheme.typography.labelSmall,
                                color = palette.accentBlue,
                            )
                        }
                    }
                }
                if (mirrorValidationError != null) {
                    Text(
                        text = mirrorValidationError,
                        style = MaterialTheme.typography.labelSmall,
                        color = palette.dangerRed,
                    )
                }
            }
        }
    }
}

@Composable
private fun ModelRow(
    item: VoiceModelUiItem,
    onDownload: () -> Unit,
    onCancel: () -> Unit,
    onDelete: () -> Unit,
) {
    val palette = rememberNeoMumblePalette()
    val status = item.status
    val sizeText = VoiceEnhancementUiFormatting.formattedByteCount(item.entry.sizeBytes)

    Column(
        modifier = Modifier
            .fillMaxWidth()
            .padding(vertical = 2.dp),
        verticalArrangement = Arrangement.spacedBy(4.dp),
    ) {
        Row(
            modifier = Modifier.fillMaxWidth(),
            verticalAlignment = Alignment.CenterVertically,
            horizontalArrangement = Arrangement.spacedBy(8.dp),
        ) {
            Column(modifier = Modifier.weight(1f)) {
                Text(
                    text = item.entry.displayName,
                    style = MaterialTheme.typography.labelMedium,
                    fontWeight = FontWeight.SemiBold,
                    color = palette.labelPrimary,
                    maxLines = 1,
                    overflow = TextOverflow.Ellipsis,
                )
                Text(
                    text = "$sizeText • ${status.displayLabel}",
                    style = MaterialTheme.typography.labelSmall,
                    color = palette.labelSecondary,
                )
            }

            when (status) {
                VoiceModelUiStatus.Builtin -> {
                    Text(
                        text = "Built-in",
                        style = MaterialTheme.typography.labelSmall,
                        color = palette.labelSecondary,
                    )
                }

                VoiceModelUiStatus.NotDownloaded,
                is VoiceModelUiStatus.Failed,
                -> {
                    OutlinedButton(
                        onClick = onDownload,
                        shape = CircleShape,
                        border = palette.glassBorderStroke(),
                        contentPadding = PaddingValues(horizontal = 10.dp, vertical = 4.dp),
                    ) {
                        Text(
                            text = "Download",
                            style = MaterialTheme.typography.labelSmall,
                            color = palette.accentBlue,
                        )
                    }
                }

                is VoiceModelUiStatus.Downloading -> {
                    OutlinedButton(
                        onClick = onCancel,
                        shape = CircleShape,
                        border = palette.glassBorderStroke(),
                        contentPadding = PaddingValues(horizontal = 10.dp, vertical = 4.dp),
                    ) {
                        Text(
                            text = "Cancel",
                            style = MaterialTheme.typography.labelSmall,
                            color = palette.labelPrimary,
                        )
                    }
                }

                VoiceModelUiStatus.Verifying -> {
                    CircularProgressIndicator(
                        strokeWidth = 2.dp,
                        color = palette.accentBlue,
                        modifier = Modifier.size(18.dp),
                    )
                }

                is VoiceModelUiStatus.Installed -> {
                    IconButton(
                        onClick = onDelete,
                        modifier = Modifier.size(32.dp),
                    ) {
                        Icon(
                            imageVector = Icons.Default.Delete,
                            contentDescription = "Delete ${item.entry.displayName}",
                            tint = palette.dangerRed,
                            modifier = Modifier.size(18.dp),
                        )
                    }
                }
            }
        }

        when (status) {
            is VoiceModelUiStatus.Downloading -> {
                LinearProgressIndicator(
                    progress = { status.progress.coerceIn(0f, 1f) },
                    color = palette.accentBlue,
                    trackColor = palette.labelPrimary.copy(alpha = 0.10f),
                    modifier = Modifier
                        .fillMaxWidth()
                        .height(4.dp)
                        .clip(CircleShape),
                )
                val received = VoiceEnhancementUiFormatting.formattedByteCount(status.receivedBytes)
                val total = VoiceEnhancementUiFormatting.formattedByteCount(
                    maxOf(status.totalBytes, item.entry.sizeBytes),
                )
                Text(
                    text = "$received / $total",
                    style = MaterialTheme.typography.labelSmall,
                    color = palette.labelSecondary,
                )
            }

            is VoiceModelUiStatus.Failed -> {
                Text(
                    text = status.message,
                    style = MaterialTheme.typography.labelSmall,
                    color = palette.dangerRed,
                )
            }

            else -> Unit
        }
    }
}
