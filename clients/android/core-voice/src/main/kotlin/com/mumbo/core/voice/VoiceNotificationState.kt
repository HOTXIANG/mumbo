package com.mumbo.core.voice

/**
 * Canonical fallback label when a voice channel room name is missing or blank.
 */
const val DEFAULT_VOICE_ROOM_NAME: String = "Voice Channel"

/**
 * Canonical sRGB semantic accent tokens matching `docs/ui-reference/tray-speaking-indicator/README.md`.
 *
 * `*_RGB` constants are 24-bit `0xRRGGBB` values intended for [VoiceNotificationPresentation.accentColorRgb].
 * [IDLE_NEUTRAL_ARGB] is an adaptive neutral gray used for the notification large icon when connected and silent.
 */
object VoiceNotificationColors {
    const val SPEAKING_RGB: Int = 0x34C759
    const val MUTED_RGB: Int = 0xFF9500
    const val DEAFENED_RGB: Int = 0xFF3B30
    const val IDLE_NEUTRAL_ARGB: Int = 0xFF8E8E93.toInt()
}

/**
 * Connected ongoing voice notification icon states ordered by strict precedence:
 * [DEAFENED] > [MUTED] > [SPEAKING] > [IDLE].
 */
enum class VoiceNotificationIconState {
    DEAFENED,
    MUTED,
    SPEAKING,
    IDLE,
}

/**
 * Snapshot of voice session inputs mapped to the ongoing Android foreground-service notification.
 *
 * [isServerMuted] and [isServerDeafened] default to `false` so callers not yet carrying server
 * moderation flags remain backwards-compatible while the reducer honors them automatically once wired.
 */
data class VoiceNotificationInput(
    val roomName: String,
    val isMuted: Boolean,
    val isDeafened: Boolean,
    val isServerMuted: Boolean = false,
    val isServerDeafened: Boolean = false,
    val isLocalSpeaking: Boolean = false,
    val isScreenSharing: Boolean = false,
)

/**
 * Resolved presentation state for the ongoing Android voice notification.
 *
 * [accentColorRgb] is a 24-bit sRGB color (`0xRRGGBB`) for active semantic states, or `null` for [VoiceNotificationIconState.IDLE].
 */
data class VoiceNotificationPresentation(
    val state: VoiceNotificationIconState,
    val accentColorRgb: Int?,
    val statusText: String,
    val muteActionLabel: String,
    val deafenActionLabel: String,
    val contentDescription: String,
)

/**
 * Resolves the highest-precedence icon state for a connected voice session:
 * `DEAFENED > MUTED > SPEAKING > IDLE` (honoring both local and server-enforced mute/deafen).
 */
fun resolveVoiceNotificationState(input: VoiceNotificationInput): VoiceNotificationIconState = when {
    input.isDeafened || input.isServerDeafened -> VoiceNotificationIconState.DEAFENED
    input.isMuted || input.isServerMuted -> VoiceNotificationIconState.MUTED
    input.isLocalSpeaking -> VoiceNotificationIconState.SPEAKING
    else -> VoiceNotificationIconState.IDLE
}

/**
 * Maps a resolved [VoiceNotificationIconState] to its canonical 24-bit sRGB hex accent,
 * or `null` when neutral adaptive tinting should be used.
 */
fun resolveVoiceNotificationAccentColorRgb(state: VoiceNotificationIconState): Int? = when (state) {
    VoiceNotificationIconState.DEAFENED -> VoiceNotificationColors.DEAFENED_RGB
    VoiceNotificationIconState.MUTED -> VoiceNotificationColors.MUTED_RGB
    VoiceNotificationIconState.SPEAKING -> VoiceNotificationColors.SPEAKING_RGB
    VoiceNotificationIconState.IDLE -> null
}

/**
 * Formats the ongoing notification body line for [input] and its resolved [state].
 */
fun formatVoiceNotificationStatusText(
    input: VoiceNotificationInput,
    state: VoiceNotificationIconState,
): String = buildString {
    val room = input.roomName.trim().ifEmpty { DEFAULT_VOICE_ROOM_NAME }
    append("Connected to ")
    append(room)
    when (state) {
        VoiceNotificationIconState.DEAFENED -> append(" · Deafened")
        VoiceNotificationIconState.MUTED -> append(" · Muted")
        VoiceNotificationIconState.SPEAKING -> append(" · Speaking")
        VoiceNotificationIconState.IDLE -> Unit
    }
    if (input.isScreenSharing) {
        append(" · Sharing screen")
    }
}

/**
 * Builds the full [VoiceNotificationPresentation] for a connected voice session snapshot.
 */
fun buildVoiceNotificationPresentation(input: VoiceNotificationInput): VoiceNotificationPresentation {
    val state = resolveVoiceNotificationState(input)
    val contentDescription = when (state) {
        VoiceNotificationIconState.DEAFENED -> "Mumbo — Deafened"
        VoiceNotificationIconState.MUTED -> "Mumbo — Muted"
        VoiceNotificationIconState.SPEAKING -> "Mumbo — Speaking"
        VoiceNotificationIconState.IDLE -> "Mumbo — Connected"
    }
    return VoiceNotificationPresentation(
        state = state,
        accentColorRgb = resolveVoiceNotificationAccentColorRgb(state),
        statusText = formatVoiceNotificationStatusText(input, state),
        muteActionLabel = if (input.isMuted) "Unmute" else "Mute",
        deafenActionLabel = if (input.isDeafened) "Undeafen" else "Deafen",
        contentDescription = contentDescription,
    )
}

/**
 * Decision emitted by [VoiceNotificationUpdateCoalescer.submit].
 */
sealed interface VoiceNotificationUpdateDecision {
    /** No notification update should be issued right now. */
    data object Drop : VoiceNotificationUpdateDecision

    /** Emit [presentation] immediately. */
    data class EmitNow(
        val input: VoiceNotificationInput,
        val presentation: VoiceNotificationPresentation,
    ) : VoiceNotificationUpdateDecision

    /**
     * Defer a speaking-only transition; flush the latest pending state after [delayMs]
     * so rapid VAD bursts stay rate-limited while always converging on the resting state.
     */
    data class Defer(val delayMs: Long) : VoiceNotificationUpdateDecision
}

/**
 * Pure JVM deduplicator and trailing-edge coalescer for ongoing voice notification updates.
 *
 * - Structural changes (`roomName`, mute, deafen, server mute/deafen, `isScreenSharing`) always emit immediately
 *   and supersede any deferred speaking update.
 * - Identical normalized inputs or speaking flips masked by mute/deafen are dropped.
 * - `isLocalSpeaking`-only transitions within [minSpeakingIntervalMs] of the last emission are deferred with
 *   a fixed deadline so the latest resting state is delivered without stalling or spamming `NotificationManager`.
 */
class VoiceNotificationUpdateCoalescer(
    val minSpeakingIntervalMs: Long = DEFAULT_MIN_SPEAKING_INTERVAL_MS,
    private val nowMs: () -> Long = { System.nanoTime() / 1_000_000L },
) {
    init {
        require(minSpeakingIntervalMs >= 0L) {
            "minSpeakingIntervalMs must be non-negative, got $minSpeakingIntervalMs"
        }
    }

    private var lastEmittedInput: VoiceNotificationInput? = null
    private var lastEmittedPresentation: VoiceNotificationPresentation? = null
    private var lastEmittedAtMs: Long = 0L

    private var pendingInput: VoiceNotificationInput? = null
    private var pendingPresentation: VoiceNotificationPresentation? = null
    private var pendingDueAtMs: Long = 0L

    /** Evaluates [input] at monotonic timestamp [atMs]. */
    fun submit(
        input: VoiceNotificationInput,
        atMs: Long = nowMs(),
    ): VoiceNotificationUpdateDecision {
        val normalized = normalizeInput(input)
        val presentation = buildVoiceNotificationPresentation(normalized)
        val previous = lastEmittedInput

        if (previous == null || hasStructuralDifference(previous, normalized)) {
            return recordEmission(normalized, presentation, atMs)
        }

        if (normalized == previous) {
            clearPending()
            return VoiceNotificationUpdateDecision.Drop
        }

        // Only `isLocalSpeaking` changed. If mute/deafen masks the presentation, drop without resetting cooldown.
        if (presentation == lastEmittedPresentation) {
            lastEmittedInput = normalized
            clearPending()
            return VoiceNotificationUpdateDecision.Drop
        }

        val elapsedMs = atMs - lastEmittedAtMs
        if (minSpeakingIntervalMs == 0L || elapsedMs >= minSpeakingIntervalMs) {
            return recordEmission(normalized, presentation, atMs)
        }

        val existingPending = pendingInput
        val dueAtMs = if (existingPending != null) {
            pendingDueAtMs
        } else {
            atMs + (minSpeakingIntervalMs - elapsedMs).coerceIn(1L, minSpeakingIntervalMs)
        }
        pendingInput = normalized
        pendingPresentation = presentation
        pendingDueAtMs = dueAtMs

        val remainingMs = (dueAtMs - atMs).coerceIn(1L, minSpeakingIntervalMs)
        return VoiceNotificationUpdateDecision.Defer(remainingMs)
    }

    /** Returns `true` when a deferred trailing update is waiting to be flushed. */
    fun hasPendingUpdate(): Boolean = pendingInput != null

    /**
     * Returns remaining milliseconds until the pending trailing update is due,
     * `0L` when due now, or `null` if nothing is pending.
     */
    fun pendingDelayMs(atMs: Long = nowMs()): Long? {
        if (pendingInput == null) return null
        return (pendingDueAtMs - atMs).coerceAtLeast(0L)
    }

    /**
     * Emits the pending trailing update if its deadline has elapsed at [atMs]; otherwise returns `null`.
     */
    fun flushPending(atMs: Long = nowMs()): VoiceNotificationUpdateDecision.EmitNow? {
        val input = pendingInput ?: return null
        val presentation = pendingPresentation ?: return null
        if (atMs < pendingDueAtMs) return null
        return recordEmission(input, presentation, atMs)
    }

    /**
     * Records an emission performed outside [submit] (for example an immediate `startForeground`
     * transition for MediaProjection) and cancels any stale pending speaking update.
     */
    fun recordEmitted(
        input: VoiceNotificationInput,
        atMs: Long = nowMs(),
    ): VoiceNotificationPresentation {
        val normalized = normalizeInput(input)
        val presentation = buildVoiceNotificationPresentation(normalized)
        recordEmission(normalized, presentation, atMs)
        return presentation
    }

    /** Clears all tracked emission and pending-flush state. */
    fun reset() {
        lastEmittedInput = null
        lastEmittedPresentation = null
        lastEmittedAtMs = 0L
        clearPending()
    }

    private fun recordEmission(
        normalized: VoiceNotificationInput,
        presentation: VoiceNotificationPresentation,
        atMs: Long,
    ): VoiceNotificationUpdateDecision.EmitNow {
        lastEmittedInput = normalized
        lastEmittedPresentation = presentation
        lastEmittedAtMs = atMs
        clearPending()
        return VoiceNotificationUpdateDecision.EmitNow(normalized, presentation)
    }

    private fun clearPending() {
        pendingInput = null
        pendingPresentation = null
        pendingDueAtMs = 0L
    }

    private fun normalizeInput(input: VoiceNotificationInput): VoiceNotificationInput {
        val room = input.roomName.trim().ifEmpty { DEFAULT_VOICE_ROOM_NAME }
        return if (room == input.roomName) input else input.copy(roomName = room)
    }

    private fun hasStructuralDifference(
        previous: VoiceNotificationInput,
        next: VoiceNotificationInput,
    ): Boolean = previous.roomName != next.roomName ||
        previous.isMuted != next.isMuted ||
        previous.isDeafened != next.isDeafened ||
        previous.isServerMuted != next.isServerMuted ||
        previous.isServerDeafened != next.isServerDeafened ||
        previous.isScreenSharing != next.isScreenSharing

    companion object {
        const val DEFAULT_MIN_SPEAKING_INTERVAL_MS: Long = 250L
    }
}
