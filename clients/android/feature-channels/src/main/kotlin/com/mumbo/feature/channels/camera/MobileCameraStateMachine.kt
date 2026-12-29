package com.mumbo.feature.channels.camera

/**
 * Pure Kotlin state machine governing all camera phases, fallback transitions, zoom/flash/lens
 * controls, review keep/strip selection, and deterministic temp-file cleanup signals.
 */
class MobileCameraStateMachine {

    data class TransitionWithCleanup(
        val state: MobileCameraUiState,
        val tempPathToDelete: String? = null,
    )

    data class ConfirmResult(
        val state: MobileCameraUiState,
        val confirmedDraft: CapturedPhotoDraft?,
        val tempPathToDelete: String? = null,
    )

    fun onPermissionCheck(
        state: MobileCameraUiState,
        granted: Boolean,
    ): MobileCameraUiState = if (granted) {
        state.copy(
            phase = MobileCameraPhase.PermissionRequired,
            errorMessage = null,
        )
    } else {
        state.copy(
            phase = MobileCameraPhase.PermissionDenied,
            isCapturingStill = false,
            errorMessage = null,
        )
    }

    fun onPermissionResult(
        state: MobileCameraUiState,
        granted: Boolean,
    ): MobileCameraUiState = onPermissionCheck(state, granted)

    fun onHardwareProbe(
        state: MobileCameraUiState,
        hasBackCamera: Boolean,
        hasFrontCamera: Boolean,
        hasFlashUnit: Boolean,
        isLegacyHardware: Boolean,
        zoomRange: MobileCameraZoomRange = MobileCameraZoomRange(),
        preferredLens: CameraLensFacing? = null,
    ): MobileCameraUiState {
        if (!hasBackCamera && !hasFrontCamera) {
            return state.copy(
                phase = MobileCameraPhase.Unavailable,
                hasBackCamera = false,
                hasFrontCamera = false,
                hasFlashUnit = false,
                isLiveSupported = false,
                isLiveEnabled = false,
                liveFallbackReason = null,
                isCapturingStill = false,
                errorMessage = null,
            )
        }
        val selectedLens = when {
            preferredLens == CameraLensFacing.BACK && hasBackCamera -> CameraLensFacing.BACK
            preferredLens == CameraLensFacing.FRONT && hasFrontCamera -> CameraLensFacing.FRONT
            hasBackCamera -> CameraLensFacing.BACK
            else -> CameraLensFacing.FRONT
        }
        val clampedRange = MobileCameraZoomRange(
            minZoom = if (zoomRange.minZoom.isFinite() && zoomRange.minZoom >= 1f) zoomRange.minZoom else 1f,
            maxZoom = if (zoomRange.maxZoom.isFinite() && zoomRange.maxZoom >= 1f) zoomRange.maxZoom else 1f,
        )
        val liveSupported = !isLegacyHardware
        val fallbackReason = if (isLegacyHardware) LivePhotoFallbackReason.LEGACY_HARDWARE else null
        return state.copy(
            phase = MobileCameraPhase.Preview,
            lensFacing = selectedLens,
            hasBackCamera = hasBackCamera,
            hasFrontCamera = hasFrontCamera,
            hasFlashUnit = hasFlashUnit,
            zoomRange = clampedRange,
            zoomRatio = MobileCameraGeometry.clampZoomRatio(
                raw = 1f,
                minZoom = clampedRange.minZoom,
                maxZoom = clampedRange.maxZoom,
            ),
            isLiveSupported = liveSupported,
            isLiveEnabled = liveSupported,
            liveFallbackReason = fallbackReason,
            isCapturingStill = false,
            errorMessage = null,
        )
    }

    fun onCameraUnavailable(
        state: MobileCameraUiState,
        message: String? = null,
    ): TransitionWithCleanup {
        val cleanupPath = state.capturedDraft?.liveVideoTempPath
        return TransitionWithCleanup(
            state = state.copy(
                phase = MobileCameraPhase.Unavailable,
                isCapturingStill = false,
                capturedDraft = null,
                errorMessage = message,
            ),
            tempPathToDelete = cleanupPath,
        )
    }

    fun onCameraError(
        state: MobileCameraUiState,
        message: String,
    ): TransitionWithCleanup {
        val cleanupPath = state.capturedDraft?.liveVideoTempPath
        return TransitionWithCleanup(
            state = state.copy(
                phase = MobileCameraPhase.Error,
                isCapturingStill = false,
                capturedDraft = null,
                errorMessage = message,
            ),
            tempPathToDelete = cleanupPath,
        )
    }

    fun onEncoderFallback(
        state: MobileCameraUiState,
        reason: LivePhotoFallbackReason,
    ): MobileCameraUiState {
        return state.copy(
            isLiveSupported = false,
            isLiveEnabled = false,
            liveFallbackReason = reason,
        )
    }

    fun onVoiceCallStateChanged(
        state: MobileCameraUiState,
        isInVoiceCall: Boolean,
    ): MobileCameraUiState = state.copy(isInVoiceCall = isInVoiceCall)

    fun onMicPermissionChanged(
        state: MobileCameraUiState,
        granted: Boolean,
    ): MobileCameraUiState = state.copy(hasMicPermission = granted)

    fun onCycleFlash(state: MobileCameraUiState): MobileCameraUiState {
        if (!state.hasFlashUnit) return state
        return state.copy(flashMode = state.flashMode.next())
    }

    fun onToggleLive(state: MobileCameraUiState): MobileCameraUiState {
        if (!state.canToggleLive) return state
        return state.copy(isLiveEnabled = !state.isLiveEnabled)
    }

    fun onFlipCamera(state: MobileCameraUiState): MobileCameraUiState {
        if (!state.canFlipCamera || state.phase != MobileCameraPhase.Preview) return state
        return state.copy(
            lensFacing = state.lensFacing.toggle(),
            zoomRatio = 1f,
        )
    }

    fun onLensCapabilitiesUpdated(
        state: MobileCameraUiState,
        hasFlashUnit: Boolean,
        isLegacyHardware: Boolean,
        zoomRange: MobileCameraZoomRange,
    ): MobileCameraUiState {
        val clampedRange = MobileCameraZoomRange(
            minZoom = if (zoomRange.minZoom.isFinite() && zoomRange.minZoom >= 1f) zoomRange.minZoom else 1f,
            maxZoom = if (zoomRange.maxZoom.isFinite() && zoomRange.maxZoom >= 1f) zoomRange.maxZoom else 1f,
        )
        val liveSupported = !isLegacyHardware
        return state.copy(
            hasFlashUnit = hasFlashUnit,
            zoomRange = clampedRange,
            zoomRatio = MobileCameraGeometry.clampZoomRatio(
                raw = state.zoomRatio,
                minZoom = clampedRange.minZoom,
                maxZoom = clampedRange.maxZoom,
            ),
            isLiveSupported = liveSupported,
            isLiveEnabled = if (liveSupported) state.isLiveEnabled else false,
            liveFallbackReason = if (isLegacyHardware) {
                LivePhotoFallbackReason.LEGACY_HARDWARE
            } else {
                state.liveFallbackReason?.takeIf { it != LivePhotoFallbackReason.LEGACY_HARDWARE }
            },
        )
    }

    fun onZoomChange(
        state: MobileCameraUiState,
        zoomRatio: Float,
    ): MobileCameraUiState {
        if (state.phase != MobileCameraPhase.Preview && state.phase != MobileCameraPhase.CapturingTail) {
            return state
        }
        val clamped = MobileCameraGeometry.clampZoomRatio(
            raw = zoomRatio,
            minZoom = state.zoomRange.minZoom,
            maxZoom = state.zoomRange.maxZoom,
        )
        return state.copy(zoomRatio = clamped)
    }

    fun onShutterPressed(state: MobileCameraUiState): MobileCameraUiState {
        if (!state.canCapture) return state
        return if (state.isLiveSupported && state.isLiveEnabled) {
            state.copy(
                phase = MobileCameraPhase.CapturingTail,
                isCapturingStill = true,
                errorMessage = null,
            )
        } else {
            state.copy(
                isCapturingStill = true,
                errorMessage = null,
            )
        }
    }

    fun onCaptureCompleted(
        state: MobileCameraUiState,
        draft: CapturedPhotoDraft,
    ): MobileCameraUiState {
        val hasCompanionVideo = draft.isLivePhoto && !draft.liveVideoTempPath.isNullOrBlank()
        val normalizedDraft = draft.copy(
            isLivePhoto = hasCompanionVideo,
            liveVideoTempPath = if (hasCompanionVideo) draft.liveVideoTempPath else null,
        )
        return state.copy(
            phase = MobileCameraPhase.Review,
            isCapturingStill = false,
            capturedDraft = normalizedDraft,
            reviewKeepLiveVideo = hasCompanionVideo,
            errorMessage = null,
        )
    }

    fun onCaptureFailed(
        state: MobileCameraUiState,
        message: String,
        tempPathToDelete: String? = null,
        keepPreview: Boolean = true,
    ): TransitionWithCleanup {
        val nextPhase = if (keepPreview) MobileCameraPhase.Preview else MobileCameraPhase.Error
        return TransitionWithCleanup(
            state = state.copy(
                phase = nextPhase,
                isCapturingStill = false,
                capturedDraft = null,
                errorMessage = message,
            ),
            tempPathToDelete = tempPathToDelete ?: state.capturedDraft?.liveVideoTempPath,
        )
    }

    fun onToggleReviewLive(state: MobileCameraUiState): MobileCameraUiState {
        if (!state.canToggleReviewLive) return state
        return state.copy(reviewKeepLiveVideo = !state.reviewKeepLiveVideo)
    }

    fun onRetake(state: MobileCameraUiState): TransitionWithCleanup {
        val cleanupPath = state.capturedDraft?.liveVideoTempPath
        return TransitionWithCleanup(
            state = state.copy(
                phase = MobileCameraPhase.Preview,
                isCapturingStill = false,
                capturedDraft = null,
                reviewKeepLiveVideo = true,
                errorMessage = null,
            ),
            tempPathToDelete = cleanupPath,
        )
    }

    fun onConfirmUsePhoto(state: MobileCameraUiState): ConfirmResult {
        val draft = state.capturedDraft
        if (state.phase != MobileCameraPhase.Review || draft == null) {
            return ConfirmResult(state = state, confirmedDraft = null, tempPathToDelete = null)
        }
        val keepLive = state.reviewKeepLiveVideo &&
            draft.isLivePhoto &&
            !draft.liveVideoTempPath.isNullOrBlank()
        val finalDraft = if (keepLive) {
            draft
        } else {
            draft.copy(liveVideoTempPath = null, isLivePhoto = false)
        }
        val strippedTempPath = if (!keepLive) draft.liveVideoTempPath else null
        return ConfirmResult(
            state = state.copy(
                phase = MobileCameraPhase.Preview,
                isCapturingStill = false,
                capturedDraft = null,
                reviewKeepLiveVideo = true,
                errorMessage = null,
            ),
            confirmedDraft = finalDraft,
            tempPathToDelete = strippedTempPath,
        )
    }

    fun onDismiss(state: MobileCameraUiState): TransitionWithCleanup {
        val cleanupPath = state.capturedDraft?.liveVideoTempPath
        return TransitionWithCleanup(
            state = MobileCameraUiState(
                isInVoiceCall = state.isInVoiceCall,
                hasMicPermission = state.hasMicPermission,
            ),
            tempPathToDelete = cleanupPath,
        )
    }
}
