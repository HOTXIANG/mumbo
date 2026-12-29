package com.mumbo.feature.channels.ui

import androidx.compose.animation.core.FastOutSlowInEasing
import androidx.compose.animation.core.animateFloatAsState
import androidx.compose.animation.core.tween
import androidx.compose.foundation.BorderStroke
import androidx.compose.foundation.Canvas
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.PaddingValues
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.widthIn
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.verticalScroll
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.filled.CheckCircle
import androidx.compose.material.icons.filled.RecordVoiceOver
import androidx.compose.material.icons.filled.Shield
import androidx.compose.material.icons.filled.Warning
import androidx.compose.material3.Button
import androidx.compose.material3.ButtonDefaults
import androidx.compose.material3.CircularProgressIndicator
import androidx.compose.material3.ExperimentalMaterial3Api
import androidx.compose.material3.Icon
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.ModalBottomSheet
import androidx.compose.material3.OutlinedButton
import androidx.compose.material3.SheetValue
import androidx.compose.material3.Surface
import androidx.compose.material3.Text
import androidx.compose.material3.rememberModalBottomSheetState
import androidx.compose.runtime.Composable
import androidx.compose.runtime.DisposableEffect
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberUpdatedState
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.geometry.CornerRadius
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.geometry.Size
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.StrokeCap
import androidx.compose.ui.graphics.drawscope.Stroke
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.semantics.stateDescription
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.unit.dp
import com.mumbo.core.voice.LocalVoiceprintStore
import com.mumbo.core.voice.VoiceprintEmbedding
import com.mumbo.core.voice.VoiceprintStorageException
import kotlinx.coroutines.delay
import java.util.Locale
import kotlin.math.abs
import kotlin.math.sqrt

/** Android runtime microphone permission state mirrored for pure-JVM testing. */
enum class MicPermissionState {
    GRANTED,
    DENIED,
    RESTRICTED,
    UNDETERMINED,
}

/** Lifecycle phases for guided 5–10 s local voiceprint enrollment. */
sealed interface VoiceprintEnrollmentPhase {
    data object Intro : VoiceprintEnrollmentPhase
    data object Recording : VoiceprintEnrollmentPhase
    data object Processing : VoiceprintEnrollmentPhase
    data class Completed(val enrolledDurationSeconds: Double) : VoiceprintEnrollmentPhase
    data class Failed(val message: String) : VoiceprintEnrollmentPhase
}

/** Redacted snapshot exposed to Compose UI and offline JVM unit tests. */
data class VoiceprintEnrollmentSnapshot(
    val phase: VoiceprintEnrollmentPhase = VoiceprintEnrollmentPhase.Intro,
    val accumulatedSpeechSeconds: Double = 0.0,
    val liveLevel: Float = 0.0f,
    val ambientNoiseFloor: Float = 0.0f,
    val isSpeechActive: Boolean = false,
    val snrWarningMessage: String? = null,
    val permissionErrorMessage: String? = null,
    val permissionState: MicPermissionState = MicPermissionState.UNDETERMINED,
    val hasBufferedSamples: Boolean = false,
) {
    val progress: Float
        get() = (accumulatedSpeechSeconds / VoiceprintEnrollmentController.MAX_VALID_SPEECH_SECONDS)
            .toFloat()
            .coerceIn(0f, 1f)

    val canCompleteEarly: Boolean
        get() = accumulatedSpeechSeconds + VoiceprintEnrollmentController.DURATION_EPSILON >=
            VoiceprintEnrollmentController.MIN_VALID_SPEECH_SECONDS

    val canStart: Boolean
        get() = permissionState == MicPermissionState.GRANTED && permissionErrorMessage == null
}

/**
 * Offline-testable state machine for 5–10 s guided local voiceprint enrollment.
 *
 * Privacy invariants (ADR 0006 §7):
 * - Transient PCM samples stay strictly in a bounded in-memory [FloatArray] (zero disk writes).
 * - Buffers and extracted float vectors are overwritten with zeros immediately on completion,
 *   failure, cancellation, or sheet dismissal.
 * - Never prints, logs, or returns raw voiceprint vectors.
 */
class VoiceprintEnrollmentController(
    val speechLevelThreshold: Float = DEFAULT_SPEECH_LEVEL_THRESHOLD,
    val maxAmbientNoiseFloor: Float = DEFAULT_MAX_AMBIENT_NOISE_FLOOR,
) {
    private var phase: VoiceprintEnrollmentPhase = VoiceprintEnrollmentPhase.Intro
    private var accumulatedSpeechSeconds: Double = 0.0
    private var liveLevel: Float = 0.0f
    private var ambientNoiseFloor: Float = 0.0f
    private var isSpeechActive: Boolean = false
    private var snrWarningMessage: String? = null
    private var permissionState: MicPermissionState = MicPermissionState.UNDETERMINED
    private var permissionErrorMessage: String? = null

    private val temporarySamples = FloatArray(MAX_BUFFERED_SAMPLES)
    private var sampleWriteCount: Int = 0

    fun snapshot(): VoiceprintEnrollmentSnapshot = VoiceprintEnrollmentSnapshot(
        phase = phase,
        accumulatedSpeechSeconds = accumulatedSpeechSeconds,
        liveLevel = liveLevel,
        ambientNoiseFloor = ambientNoiseFloor,
        isSpeechActive = isSpeechActive,
        snrWarningMessage = snrWarningMessage,
        permissionErrorMessage = permissionErrorMessage,
        permissionState = permissionState,
        hasBufferedSamples = sampleWriteCount > 0,
    )

    fun updatePermissionState(state: MicPermissionState): VoiceprintEnrollmentSnapshot {
        permissionState = state
        permissionErrorMessage = when (state) {
            MicPermissionState.GRANTED,
            MicPermissionState.UNDETERMINED,
            -> null

            MicPermissionState.DENIED -> PERMISSION_DENIED_FALLBACK_MESSAGE
            MicPermissionState.RESTRICTED -> PERMISSION_RESTRICTED_FALLBACK_MESSAGE
        }
        if (permissionErrorMessage != null && phase is VoiceprintEnrollmentPhase.Recording) {
            clearTemporaryBuffer()
            isSpeechActive = false
            liveLevel = 0.0f
            phase = VoiceprintEnrollmentPhase.Failed(permissionErrorMessage!!)
        }
        return snapshot()
    }

    fun startRecording(): Boolean {
        clearTemporaryBuffer()
        accumulatedSpeechSeconds = 0.0
        liveLevel = 0.0f
        ambientNoiseFloor = 0.0f
        isSpeechActive = false
        snrWarningMessage = null

        val err = permissionErrorMessage
        if (err != null) {
            phase = VoiceprintEnrollmentPhase.Failed(err)
            return false
        }
        phase = VoiceprintEnrollmentPhase.Recording
        return true
    }

    /**
     * Ingests one microphone level observation during [VoiceprintEnrollmentPhase.Recording].
     * Returns `true` when [MAX_VALID_SPEECH_SECONDS] (10.0 s) is reached and enrollment should finalize.
     */
    fun ingestSample(
        normalizedLevel: Float,
        deltaSeconds: Double,
        ambientNoiseFloor: Float = 0.0f,
        pcmChunk: FloatArray? = null,
    ): Boolean {
        if (phase !is VoiceprintEnrollmentPhase.Recording) return false

        val safeLevel = if (normalizedLevel.isFinite()) normalizedLevel.coerceIn(0f, 1f) else 0f
        val safeDelta = if (deltaSeconds.isFinite()) deltaSeconds.coerceIn(0.0, 1.0) else 0.0
        val safeNoise = if (ambientNoiseFloor.isFinite()) ambientNoiseFloor.coerceIn(0f, 1f) else 0f

        liveLevel = safeLevel
        this.ambientNoiseFloor = safeNoise

        if (safeNoise > maxAmbientNoiseFloor) {
            snrWarningMessage =
                "Background noise is too high. Move closer to your microphone or quiet the room."
            isSpeechActive = false
            return false
        }

        snrWarningMessage = null
        if (safeLevel >= speechLevelThreshold) {
            isSpeechActive = true
            val nextAccumulated = accumulatedSpeechSeconds + safeDelta
            accumulatedSpeechSeconds = if (nextAccumulated + DURATION_EPSILON >= MAX_VALID_SPEECH_SECONDS) {
                MAX_VALID_SPEECH_SECONDS
            } else {
                nextAccumulated
            }
            appendToTransientBuffer(safeLevel, pcmChunk)
        } else {
            isSpeechActive = false
        }

        return accumulatedSpeechSeconds + DURATION_EPSILON >= MAX_VALID_SPEECH_SECONDS
    }

    /**
     * Computes an L2-normalized local embedding from the transient RAM buffer, persists it via
     * [LocalVoiceprintStore] (when provided), and immediately zeroes all transient buffers.
     *
     * @return enrolled speech duration in seconds on success, or `null` on failure.
     */
    fun completeEnrollment(voiceprintStore: LocalVoiceprintStore?): Double? {
        if (accumulatedSpeechSeconds + DURATION_EPSILON < MIN_VALID_SPEECH_SECONDS) {
            val minSeconds = MIN_VALID_SPEECH_SECONDS.toInt()
            clearTemporaryBuffer()
            isSpeechActive = false
            phase = VoiceprintEnrollmentPhase.Failed(
                "Please speak clearly for at least $minSeconds seconds before finishing.",
            )
            return null
        }

        phase = VoiceprintEnrollmentPhase.Processing
        val embeddingValues = computeLocalEmbedding()
        clearTemporaryBuffer()

        val hasEnergy = embeddingValues.any { abs(it) > 1e-6f }
        if (!hasEnergy) {
            embeddingValues.fill(0f)
            isSpeechActive = false
            phase = VoiceprintEnrollmentPhase.Failed(
                "Could not extract a clear voiceprint. Please check your microphone and try again.",
            )
            return null
        }

        val enrolledDuration = accumulatedSpeechSeconds
        var wrappedEmbedding: VoiceprintEmbedding? = null
        return try {
            wrappedEmbedding = VoiceprintEmbedding.fromFloatArray(embeddingValues)
            voiceprintStore?.save(wrappedEmbedding)
            isSpeechActive = false
            phase = VoiceprintEnrollmentPhase.Completed(enrolledDuration)
            enrolledDuration
        } catch (err: VoiceprintStorageException) {
            isSpeechActive = false
            phase = VoiceprintEnrollmentPhase.Failed(err.message ?: "Failed to save local voiceprint.")
            null
        } catch (_: Throwable) {
            isSpeechActive = false
            phase = VoiceprintEnrollmentPhase.Failed("Failed to save local voiceprint securely.")
            null
        } finally {
            embeddingValues.fill(0f)
            wrappedEmbedding?.zeroize()
        }
    }

    fun fail(message: String) {
        clearTemporaryBuffer()
        isSpeechActive = false
        liveLevel = 0.0f
        phase = VoiceprintEnrollmentPhase.Failed(message)
    }

    /** Cancels enrollment and immediately wipes all transient in-memory PCM samples. */
    fun cancel() {
        clearTemporaryBuffer()
        accumulatedSpeechSeconds = 0.0
        liveLevel = 0.0f
        ambientNoiseFloor = 0.0f
        isSpeechActive = false
        snrWarningMessage = null
        phase = VoiceprintEnrollmentPhase.Intro
    }

    /** Exposes buffer cleanliness check for tests without leaking sample contents. */
    internal fun isTransientBufferAllZero(): Boolean {
        for (i in temporarySamples.indices) {
            if (temporarySamples[i] != 0f) return false
        }
        return sampleWriteCount == 0
    }

    override fun toString(): String =
        "VoiceprintEnrollmentController(phase=$phase, duration=${String.format(Locale.US, "%.1f", accumulatedSpeechSeconds)}s, buffer=<redacted>)"

    private fun appendToTransientBuffer(fallbackLevel: Float, pcmChunk: FloatArray?) {
        val remaining = MAX_BUFFERED_SAMPLES - sampleWriteCount
        if (remaining <= 0) return

        if (pcmChunk != null && pcmChunk.isNotEmpty()) {
            val count = minOf(remaining, pcmChunk.size)
            for (i in 0 until count) {
                val sample = pcmChunk[i]
                temporarySamples[sampleWriteCount + i] =
                    if (sample.isFinite()) sample.coerceIn(-1f, 1f) else 0f
            }
            sampleWriteCount += count
        } else {
            temporarySamples[sampleWriteCount] = fallbackLevel
            sampleWriteCount += 1
        }
    }

    private fun computeLocalEmbedding(): FloatArray {
        val out = FloatArray(EMBEDDING_DIMENSION)
        val count = sampleWriteCount
        if (count <= 0) return out

        val bucketSize = maxOf(1, (count + EMBEDDING_DIMENSION - 1) / EMBEDDING_DIMENSION)
        var energySum = 0.0
        for (i in 0 until count) {
            val sample = temporarySamples[i]
            val safe = if (sample.isFinite()) sample else 0f
            val bin = (i / bucketSize).coerceIn(0, EMBEDDING_DIMENSION - 1)
            out[bin] += abs(safe)
        }
        for (i in out.indices) {
            energySum += (out[i] * out[i]).toDouble()
        }
        val norm = sqrt(energySum).toFloat()
        if (norm > 1e-6f && norm.isFinite()) {
            for (i in out.indices) {
                out[i] /= norm
            }
        } else {
            out.fill(0f)
        }
        return out
    }

    private fun clearTemporaryBuffer() {
        temporarySamples.fill(0f)
        sampleWriteCount = 0
    }

    companion object {
        const val MIN_VALID_SPEECH_SECONDS: Double = 5.0
        const val MAX_VALID_SPEECH_SECONDS: Double = 10.0
        const val DURATION_EPSILON: Double = 1e-6
        const val DEFAULT_SPEECH_LEVEL_THRESHOLD: Float = 0.08f
        const val DEFAULT_MAX_AMBIENT_NOISE_FLOOR: Float = 0.28f
        const val MAX_BUFFERED_SAMPLES: Int = 16_384
        const val EMBEDDING_DIMENSION: Int = 64

        const val PERMISSION_DENIED_FALLBACK_MESSAGE: String =
            "Microphone access is denied. Enable Microphone permission in Android App Settings to enroll your local voiceprint. Voice AI continues with Standard fallback."

        const val PERMISSION_RESTRICTED_FALLBACK_MESSAGE: String =
            "Microphone access is restricted by device policy. Local voiceprint enrollment is unavailable."

        const val GUIDED_PROMPT: String =
            "“Mumbo keeps my voice clear and private on this device, filtering background chatter while preserving natural speech.”"
    }
}

/**
 * Guided 5–10 second local voiceprint enrollment sheet replicating Apple's
 * `VoiceprintEnrollmentSheet.swift` (`docs/ui-reference/voice-ai-3a/`).
 *
 * Always wipes transient PCM buffers and releases the audio lease on dismiss/dispose.
 */
@OptIn(ExperimentalMaterial3Api::class)
@Composable
fun VoiceprintEnrollmentSheet(
    voiceprintStore: LocalVoiceprintStore?,
    permissionState: MicPermissionState,
    liveAudioLevelProvider: () -> Float,
    ambientNoiseFloorProvider: () -> Float = { 0f },
    onRequestMicPermission: (() -> Unit)? = null,
    onAcquireAudioLease: () -> Boolean = { true },
    onReleaseAudioLease: () -> Unit = {},
    onEnrolled: (Double) -> Unit,
    onDismiss: () -> Unit,
) {
    val palette = rememberNeoMumblePalette()
    val reducedTransparency = LocalReducedTransparency.current
    val sheetState = rememberModalBottomSheetState(skipPartiallyExpanded = true)
    val isExpanded = sheetState.currentValue == SheetValue.Expanded ||
        sheetState.targetValue == SheetValue.Expanded
    val controller = remember { VoiceprintEnrollmentController() }
    var snapshot by remember { mutableStateOf(controller.snapshot()) }

    val latestLevelProvider by rememberUpdatedState(liveAudioLevelProvider)
    val latestNoiseProvider by rememberUpdatedState(ambientNoiseFloorProvider)
    val latestAcquireLease by rememberUpdatedState(onAcquireAudioLease)
    val latestReleaseLease by rememberUpdatedState(onReleaseAudioLease)
    val latestOnEnrolled by rememberUpdatedState(onEnrolled)
    val latestOnDismiss by rememberUpdatedState(onDismiss)

    LaunchedEffect(permissionState) {
        snapshot = controller.updatePermissionState(permissionState)
    }

    DisposableEffect(Unit) {
        val acquired = latestAcquireLease()
        if (!acquired && permissionState == MicPermissionState.GRANTED) {
            controller.fail("Microphone is currently busy. Close other recording tools and try again.")
            snapshot = controller.snapshot()
        }
        onDispose {
            controller.cancel()
            latestReleaseLease()
        }
    }

    LaunchedEffect(snapshot.phase) {
        if (snapshot.phase !is VoiceprintEnrollmentPhase.Recording) return@LaunchedEffect
        while (true) {
            delay(50L) // 20 Hz polling matching Apple benchmark
            val reachedMax = controller.ingestSample(
                normalizedLevel = latestLevelProvider(),
                deltaSeconds = 0.05,
                ambientNoiseFloor = latestNoiseProvider(),
            )
            snapshot = controller.snapshot()
            if (reachedMax) {
                val enrolledDuration = controller.completeEnrollment(voiceprintStore)
                snapshot = controller.snapshot()
                if (enrolledDuration != null) {
                    latestOnEnrolled(enrolledDuration)
                }
                break
            }
        }
    }

    ModalBottomSheet(
        onDismissRequest = {
            controller.cancel()
            latestOnDismiss()
        },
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
        Box(
            modifier = Modifier
                .fillMaxWidth()
                .verticalScroll(rememberScrollState()),
            contentAlignment = Alignment.TopCenter,
        ) {
            Column(
                modifier = Modifier
                    .widthIn(max = 460.dp)
                    .fillMaxWidth()
                    .padding(horizontal = 24.dp)
                    .padding(bottom = 28.dp),
                verticalArrangement = Arrangement.spacedBy(18.dp),
                horizontalAlignment = Alignment.CenterHorizontally,
            ) {
                EnrollmentHeader()
                PrivacyShieldCard()

                val permErr = snapshot.permissionErrorMessage
                if (permErr != null) {
                    EnrollmentErrorBanner(message = permErr)
                    if (permissionState == MicPermissionState.DENIED && onRequestMicPermission != null) {
                        OutlinedButton(
                            onClick = onRequestMicPermission,
                            shape = CircleShape,
                            border = BorderStroke(1.dp, palette.warningOrange.copy(alpha = 0.45f)),
                        ) {
                            Text(
                                text = "Request Microphone Permission",
                                style = MaterialTheme.typography.labelMedium,
                                color = palette.warningOrange,
                            )
                        }
                    }
                }

                when (val phase = snapshot.phase) {
                    VoiceprintEnrollmentPhase.Intro -> {
                        EnrollmentLevelMeter(
                            level = latestLevelProvider(),
                            speechThreshold = controller.speechLevelThreshold,
                            isSpeechActive = snapshot.isSpeechActive,
                        )
                        Row(horizontalArrangement = Arrangement.spacedBy(12.dp)) {
                            OutlinedButton(
                                onClick = {
                                    controller.cancel()
                                    latestOnDismiss()
                                },
                                shape = CircleShape,
                                border = palette.glassBorderStroke(),
                            ) {
                                Text("Cancel", color = palette.labelPrimary)
                            }
                            Button(
                                onClick = {
                                    controller.startRecording()
                                    snapshot = controller.snapshot()
                                },
                                enabled = snapshot.canStart,
                                shape = CircleShape,
                                colors = ButtonDefaults.buttonColors(
                                    containerColor = palette.accentBlue,
                                    contentColor = Color.White,
                                ),
                                contentPadding = PaddingValues(horizontal = 24.dp, vertical = 12.dp),
                            ) {
                                Text(
                                    text = "Start Enrollment",
                                    style = MaterialTheme.typography.labelLarge,
                                )
                            }
                        }
                    }

                    VoiceprintEnrollmentPhase.Recording -> {
                        EnrollmentProgressRing(
                            progress = snapshot.progress,
                            accumulatedSeconds = snapshot.accumulatedSpeechSeconds,
                            canCompleteEarly = snapshot.canCompleteEarly,
                        )

                        Surface(
                            shape = glassRoundedShape(16.dp),
                            color = palette.labelPrimary.copy(alpha = 0.05f),
                            modifier = Modifier.fillMaxWidth(),
                        ) {
                            Text(
                                text = VoiceprintEnrollmentController.GUIDED_PROMPT,
                                style = MaterialTheme.typography.bodyMedium,
                                fontWeight = FontWeight.Medium,
                                color = palette.labelPrimary,
                                textAlign = TextAlign.Center,
                                modifier = Modifier.padding(14.dp),
                            )
                        }

                        EnrollmentLevelMeter(
                            level = snapshot.liveLevel,
                            speechThreshold = controller.speechLevelThreshold,
                            isSpeechActive = snapshot.isSpeechActive,
                        )

                        snapshot.snrWarningMessage?.let { warning ->
                            EnrollmentErrorBanner(message = warning)
                        }

                        Row(horizontalArrangement = Arrangement.spacedBy(12.dp)) {
                            OutlinedButton(
                                onClick = {
                                    controller.cancel()
                                    snapshot = controller.snapshot()
                                    latestOnDismiss()
                                },
                                shape = CircleShape,
                                border = palette.glassBorderStroke(),
                            ) {
                                Text("Cancel", color = palette.labelPrimary)
                            }
                            Button(
                                onClick = {
                                    val enrolledDuration = controller.completeEnrollment(voiceprintStore)
                                    snapshot = controller.snapshot()
                                    if (enrolledDuration != null) {
                                        latestOnEnrolled(enrolledDuration)
                                    }
                                },
                                enabled = snapshot.canCompleteEarly,
                                shape = CircleShape,
                                colors = ButtonDefaults.buttonColors(
                                    containerColor = if (snapshot.canCompleteEarly) {
                                        palette.activeGreen
                                    } else {
                                        palette.accentBlue
                                    },
                                    contentColor = Color.White,
                                ),
                                contentPadding = PaddingValues(horizontal = 24.dp, vertical = 12.dp),
                            ) {
                                Text(
                                    text = if (snapshot.canCompleteEarly) "Finish Now" else "Keep Speaking…",
                                    style = MaterialTheme.typography.labelLarge,
                                )
                            }
                        }
                    }

                    VoiceprintEnrollmentPhase.Processing -> {
                        Column(
                            modifier = Modifier.padding(vertical = 24.dp),
                            horizontalAlignment = Alignment.CenterHorizontally,
                            verticalArrangement = Arrangement.spacedBy(12.dp),
                        ) {
                            CircularProgressIndicator(color = palette.accentPurple)
                            Text(
                                text = "Computing local voiceprint embedding…",
                                style = MaterialTheme.typography.bodySmall,
                                color = palette.labelSecondary,
                            )
                        }
                    }

                    is VoiceprintEnrollmentPhase.Completed -> {
                        Column(
                            modifier = Modifier.padding(vertical = 12.dp),
                            horizontalAlignment = Alignment.CenterHorizontally,
                            verticalArrangement = Arrangement.spacedBy(12.dp),
                        ) {
                            Icon(
                                imageVector = Icons.Default.CheckCircle,
                                contentDescription = null,
                                tint = palette.activeGreen,
                                modifier = Modifier.size(44.dp),
                            )
                            Text(
                                text = "Voiceprint Saved Locally",
                                style = MaterialTheme.typography.titleMedium,
                                fontWeight = FontWeight.SemiBold,
                                color = palette.labelPrimary,
                            )
                            Text(
                                text = "Captured ${String.format(Locale.US, "%.1f", phase.enrolledDurationSeconds)}s of clean speech. Raw recording discarded from memory.",
                                style = MaterialTheme.typography.bodySmall,
                                color = palette.labelSecondary,
                                textAlign = TextAlign.Center,
                            )
                            Button(
                                onClick = { latestOnDismiss() },
                                shape = CircleShape,
                                colors = ButtonDefaults.buttonColors(
                                    containerColor = palette.accentBlue,
                                    contentColor = Color.White,
                                ),
                                contentPadding = PaddingValues(horizontal = 28.dp, vertical = 12.dp),
                            ) {
                                Text("Done", style = MaterialTheme.typography.labelLarge)
                            }
                        }
                    }

                    is VoiceprintEnrollmentPhase.Failed -> {
                        EnrollmentErrorBanner(message = phase.message)
                        Row(horizontalArrangement = Arrangement.spacedBy(12.dp)) {
                            OutlinedButton(
                                onClick = {
                                    controller.cancel()
                                    snapshot = controller.snapshot()
                                    latestOnDismiss()
                                },
                                shape = CircleShape,
                                border = palette.glassBorderStroke(),
                            ) {
                                Text("Cancel", color = palette.labelPrimary)
                            }
                            Button(
                                onClick = {
                                    controller.startRecording()
                                    snapshot = controller.snapshot()
                                },
                                enabled = snapshot.canStart,
                                shape = CircleShape,
                                colors = ButtonDefaults.buttonColors(
                                    containerColor = palette.accentBlue,
                                    contentColor = Color.White,
                                ),
                            ) {
                                Text("Try Again", style = MaterialTheme.typography.labelLarge)
                            }
                        }
                    }
                }
            }
        }
    }
}

@Composable
private fun EnrollmentHeader() {
    val palette = rememberNeoMumblePalette()
    Column(
        horizontalAlignment = Alignment.CenterHorizontally,
        verticalArrangement = Arrangement.spacedBy(8.dp),
    ) {
        Icon(
            imageVector = Icons.Default.RecordVoiceOver,
            contentDescription = null,
            tint = palette.accentPurple,
            modifier = Modifier.size(38.dp),
        )
        Text(
            text = "Local Voiceprint Enrollment",
            style = MaterialTheme.typography.titleLarge,
            fontWeight = FontWeight.Bold,
            color = palette.labelPrimary,
            textAlign = TextAlign.Center,
        )
        Text(
            text = "Read the short phrase below for 5–10 seconds so Mumbo can lock onto your voice and suppress nearby speakers.",
            style = MaterialTheme.typography.bodySmall,
            color = palette.labelSecondary,
            textAlign = TextAlign.Center,
        )
    }
}

@Composable
private fun PrivacyShieldCard() {
    val palette = rememberNeoMumblePalette()
    Surface(
        shape = glassRoundedShape(14.dp),
        color = palette.activeGreen.copy(alpha = 0.10f),
        modifier = Modifier
            .fillMaxWidth()
            .semantics(mergeDescendants = true) {},
    ) {
        Row(
            modifier = Modifier
                .fillMaxWidth()
                .padding(12.dp),
            horizontalArrangement = Arrangement.spacedBy(10.dp),
            verticalAlignment = Alignment.Top,
        ) {
            Icon(
                imageVector = Icons.Default.Shield,
                contentDescription = null,
                tint = palette.activeGreen,
                modifier = Modifier.size(18.dp),
            )
            Column(verticalArrangement = Arrangement.spacedBy(2.dp)) {
                Text(
                    text = "Device-Only Biometric Privacy",
                    style = MaterialTheme.typography.labelMedium,
                    fontWeight = FontWeight.SemiBold,
                    color = palette.labelPrimary,
                )
                Text(
                    text = "Your voiceprint vector is encrypted with Android Keystore (AES-256-GCM) inside app-private noBackupFilesDir and excluded from cloud backup. Raw audio is never saved to disk or uploaded.",
                    style = MaterialTheme.typography.labelSmall,
                    color = palette.labelSecondary,
                )
            }
        }
    }
}

@Composable
private fun EnrollmentProgressRing(
    progress: Float,
    accumulatedSeconds: Double,
    canCompleteEarly: Boolean,
) {
    val palette = rememberNeoMumblePalette()
    val animatedProgress by animateFloatAsState(
        targetValue = progress.coerceIn(0f, 1f),
        animationSpec = tween(durationMillis = 120, easing = FastOutSlowInEasing),
        label = "voiceprint_progress_ring",
    )
    val ringColor = if (canCompleteEarly) palette.activeGreen else palette.accentPurple
    val trackColor = palette.labelPrimary.copy(alpha = 0.10f)
    val secondsText = String.format(Locale.US, "%.1f", accumulatedSeconds)

    Box(
        modifier = Modifier
            .size(116.dp)
            .semantics(mergeDescendants = false) {
                contentDescription = "Voiceprint capture progress"
                stateDescription = "$secondsText of 10 seconds"
            },
        contentAlignment = Alignment.Center,
    ) {
        Canvas(modifier = Modifier.size(116.dp)) {
            val strokePx = 10.dp.toPx()
            val inset = strokePx / 2f
            val arcSize = Size(size.width - strokePx, size.height - strokePx)
            drawArc(
                color = trackColor,
                startAngle = 0f,
                sweepAngle = 360f,
                useCenter = false,
                topLeft = Offset(inset, inset),
                size = arcSize,
                style = Stroke(width = strokePx, cap = StrokeCap.Round),
            )
            drawArc(
                color = ringColor,
                startAngle = -90f,
                sweepAngle = animatedProgress * 360f,
                useCenter = false,
                topLeft = Offset(inset, inset),
                size = arcSize,
                style = Stroke(width = strokePx, cap = StrokeCap.Round),
            )
        }
        Column(horizontalAlignment = Alignment.CenterHorizontally) {
            Text(
                text = "${secondsText}s",
                style = MaterialTheme.typography.titleLarge,
                fontWeight = FontWeight.Bold,
                color = palette.labelPrimary,
            )
            Text(
                text = if (canCompleteEarly) "Ready (max 10s)" else "Min 5.0s",
                style = MaterialTheme.typography.labelSmall,
                color = palette.labelSecondary,
            )
        }
    }
}

@Composable
private fun EnrollmentLevelMeter(
    level: Float,
    speechThreshold: Float,
    isSpeechActive: Boolean,
) {
    val palette = rememberNeoMumblePalette()
    val safeLevel = if (level.isFinite()) level.coerceIn(0f, 1f) else 0f
    val safeThreshold = speechThreshold.coerceIn(0f, 1f)
    val trackColor = palette.labelPrimary.copy(alpha = 0.10f)
    val fillColor = if (safeLevel >= safeThreshold) palette.activeGreen else palette.accentPurple
    val markerColor = palette.labelPrimary.copy(alpha = 0.55f)

    Surface(
        shape = glassRoundedShape(16.dp),
        color = palette.labelPrimary.copy(alpha = 0.05f),
        modifier = Modifier.fillMaxWidth(),
    ) {
        Column(
            modifier = Modifier
                .fillMaxWidth()
                .padding(14.dp),
            verticalArrangement = Arrangement.spacedBy(6.dp),
        ) {
            Row(
                modifier = Modifier.fillMaxWidth(),
                horizontalArrangement = Arrangement.SpaceBetween,
                verticalAlignment = Alignment.CenterVertically,
            ) {
                Text(
                    text = "Microphone Level",
                    style = MaterialTheme.typography.labelMedium,
                    fontWeight = FontWeight.SemiBold,
                    color = palette.labelPrimary,
                )
                Text(
                    text = if (isSpeechActive) "Speech Detected" else "Listening…",
                    style = MaterialTheme.typography.labelSmall,
                    color = if (isSpeechActive) palette.activeGreen else palette.labelSecondary,
                )
            }
            Canvas(
                modifier = Modifier
                    .fillMaxWidth()
                    .height(20.dp)
                    .clip(glassRoundedShape(4.dp)),
            ) {
                val r = 4.dp.toPx()
                drawRoundRect(
                    color = trackColor,
                    cornerRadius = CornerRadius(r, r),
                )
                if (safeLevel > 0f) {
                    drawRoundRect(
                        color = fillColor,
                        size = Size(size.width * safeLevel, size.height),
                        cornerRadius = CornerRadius(r, r),
                    )
                }
                val markerX = size.width * safeThreshold
                drawLine(
                    color = markerColor,
                    start = Offset(markerX, 0f),
                    end = Offset(markerX, size.height),
                    strokeWidth = 2.dp.toPx(),
                )
            }
        }
    }
}

@Composable
private fun EnrollmentErrorBanner(message: String) {
    val palette = rememberNeoMumblePalette()
    Surface(
        shape = glassRoundedShape(12.dp),
        color = palette.warningOrange.copy(alpha = 0.14f),
        modifier = Modifier.fillMaxWidth(),
    ) {
        Row(
            modifier = Modifier
                .fillMaxWidth()
                .padding(12.dp),
            horizontalArrangement = Arrangement.spacedBy(10.dp),
            verticalAlignment = Alignment.Top,
        ) {
            Icon(
                imageVector = Icons.Default.Warning,
                contentDescription = null,
                tint = palette.warningOrange,
                modifier = Modifier.size(18.dp),
            )
            Text(
                text = message,
                style = MaterialTheme.typography.labelSmall,
                color = palette.labelPrimary,
            )
        }
    }
}
