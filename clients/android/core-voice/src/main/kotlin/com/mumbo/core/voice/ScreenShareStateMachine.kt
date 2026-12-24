package com.mumbo.core.voice

/**
 * Pure Kotlin state machine enforcing Android 14+ (API 34+) MediaProjection's strict 3-step order:
 * 1. User grants one-shot `MediaProjectionManager.createScreenCaptureIntent()` authorization.
 * 2. Foreground service starts with `FOREGROUND_SERVICE_TYPE_MEDIA_PROJECTION`.
 * 3. Only then may `setScreenShareEnabled(true, ...)` be invoked.
 *
 * Out-of-order calls throw [SecurityException] to prevent unhandled platform crashes or stale
 * intent reuse.
 */
class ScreenShareStateMachine {
    private val lock = Any()
    private var currentStep: ScreenShareStep = ScreenShareStep.IDLE

    val step: ScreenShareStep
        get() = synchronized(lock) { currentStep }

    /** Step 1: records a fresh one-shot MediaProjection authorization grant. */
    fun onProjectionAuthorized() {
        synchronized(lock) {
            currentStep = ScreenShareStep.AUTHORIZED
        }
    }

    /**
     * Step 2: marks the foreground service started with `FOREGROUND_SERVICE_TYPE_MEDIA_PROJECTION`.
     * Throws [SecurityException] if called before authorization or without the required FGS type.
     */
    fun onForegroundServiceStarted(hasMediaProjectionType: Boolean) {
        synchronized(lock) {
            if (currentStep != ScreenShareStep.AUTHORIZED) {
                currentStep = ScreenShareStep.IDLE
                throw SecurityException(
                    "Cannot start mediaProjection foreground service in state $currentStep; " +
                        "MediaProjection authorization is required first.",
                )
            }
            if (!hasMediaProjectionType) {
                currentStep = ScreenShareStep.IDLE
                throw SecurityException(
                    "Foreground service must include FOREGROUND_SERVICE_TYPE_MEDIA_PROJECTION on Android 14+.",
                )
            }
            currentStep = ScreenShareStep.FOREGROUND_SERVICE_STARTED
        }
    }

    /**
     * Step 3 guard: verifies the caller is allowed to invoke `setScreenShareEnabled(true, ...)`.
     * Throws [SecurityException] if any prerequisite step was skipped.
     */
    fun requireCanStartCapture() {
        synchronized(lock) {
            if (currentStep != ScreenShareStep.FOREGROUND_SERVICE_STARTED) {
                throw SecurityException(
                    "Cannot start MediaProjection capture in state $currentStep; " +
                        "expected FOREGROUND_SERVICE_STARTED after authorization.",
                )
            }
        }
    }

    /** Marks capture as actively sharing after `setScreenShareEnabled(true, ...)` succeeds. */
    fun onCaptureStarted() {
        synchronized(lock) {
            requireCanStartCapture()
            currentStep = ScreenShareStep.SHARING
        }
    }

    /** Resets the state machine back to [ScreenShareStep.IDLE] on stop, failure, or disconnect. */
    fun reset() {
        synchronized(lock) {
            currentStep = ScreenShareStep.IDLE
        }
    }
}
