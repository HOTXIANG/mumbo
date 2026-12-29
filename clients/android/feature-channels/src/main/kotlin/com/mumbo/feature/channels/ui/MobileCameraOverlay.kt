package com.mumbo.feature.channels.ui

import android.graphics.Bitmap
import android.graphics.BitmapFactory
import android.graphics.Matrix
import android.graphics.SurfaceTexture
import android.media.ExifInterface
import android.view.TextureView
import androidx.compose.animation.AnimatedVisibility
import androidx.compose.animation.core.animateFloatAsState
import androidx.compose.animation.fadeIn
import androidx.compose.animation.fadeOut
import androidx.compose.foundation.BorderStroke
import androidx.compose.foundation.Image
import androidx.compose.foundation.background
import androidx.compose.foundation.border
import androidx.compose.foundation.clickable
import androidx.compose.foundation.gestures.detectTapGestures
import androidx.compose.foundation.gestures.detectTransformGestures
import androidx.compose.foundation.interaction.MutableInteractionSource
import androidx.compose.foundation.interaction.collectIsPressedAsState
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.navigationBarsPadding
import androidx.compose.foundation.layout.offset
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.sizeIn
import androidx.compose.foundation.layout.statusBarsPadding
import androidx.compose.foundation.layout.widthIn
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.filled.Adjust
import androidx.compose.material.icons.filled.Close
import androidx.compose.material.icons.filled.FlashAuto
import androidx.compose.material.icons.filled.FlashOff
import androidx.compose.material.icons.filled.FlashOn
import androidx.compose.material.icons.filled.FlipCameraAndroid
import androidx.compose.material.icons.filled.PhotoCamera
import androidx.compose.material3.Button
import androidx.compose.material3.ButtonDefaults
import androidx.compose.material3.Icon
import androidx.compose.material3.Surface
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.DisposableEffect
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.produceState
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberUpdatedState
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.ImageBitmap
import androidx.compose.ui.graphics.asImageBitmap
import androidx.compose.ui.graphics.graphicsLayer
import androidx.compose.ui.hapticfeedback.HapticFeedbackType
import androidx.compose.ui.input.pointer.pointerInput
import androidx.compose.ui.layout.ContentScale
import androidx.compose.ui.layout.onSizeChanged
import androidx.compose.ui.platform.LocalConfiguration
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.platform.LocalHapticFeedback
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.unit.IntOffset
import androidx.compose.ui.unit.IntSize
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import androidx.compose.ui.viewinterop.AndroidView
import androidx.compose.ui.window.Dialog
import androidx.compose.ui.window.DialogProperties
import androidx.lifecycle.Lifecycle
import androidx.lifecycle.LifecycleEventObserver
import androidx.lifecycle.compose.LocalLifecycleOwner
import com.mumbo.feature.channels.ReadReceiptPolicy
import com.mumbo.feature.channels.camera.Camera2LivePhotoController
import com.mumbo.feature.channels.camera.CameraFlashMode
import com.mumbo.feature.channels.camera.CameraLensFacing
import com.mumbo.feature.channels.camera.CameraTempFilePolicy
import com.mumbo.feature.channels.camera.CapturedPhotoDraft
import com.mumbo.feature.channels.camera.LivePhotoFallbackReason
import com.mumbo.feature.channels.camera.MobileCameraCopy
import com.mumbo.feature.channels.camera.MobileCameraPhase
import com.mumbo.feature.channels.camera.MobileCameraStateMachine
import com.mumbo.feature.channels.camera.MobileCameraTokens
import com.mumbo.feature.channels.camera.MobileCameraUiState
import com.mumbo.feature.channels.camera.MobileCameraZoomRange
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.delay
import kotlinx.coroutines.withContext
import java.io.ByteArrayInputStream
import java.io.File
import kotlin.math.roundToInt

private val CameraCanvasBg = Color(MobileCameraTokens.CANVAS_BACKGROUND_ARGB)
private val CameraGold = Color(MobileCameraTokens.ACTIVE_GOLD_ARGB)
private val CameraActiveInk = Color(MobileCameraTokens.ACTIVE_INK_ARGB)
private val CameraInactivePillScrim = Color.Black.copy(alpha = MobileCameraTokens.INACTIVE_PILL_SCRIM_ALPHA)
private val CameraControlScrim = Color.Black.copy(alpha = MobileCameraTokens.CONTROL_BUTTON_SCRIM_ALPHA)

/**
 * Full-screen iMessage-style composer camera overlay matching
 * `docs/ui-reference/mobile-camera-live-photo/README.md`:
 * - Uses native `Camera2` + `MediaCodec` + `MediaMuxer` via [Camera2LivePhotoController].
 * - Uses a full-screen [Dialog] (never adds a `ModalBottomSheet` and stays shader-free).
 * - Suppresses `AudioRecord` completely whenever [isInVoiceCall] is `true`.
 * - Reuses [LivePhotoVideoSurface] and [LivePhotoAudioPolicy] on Review preview.
 */
@Composable
fun MobileCameraOverlay(
    hasCameraPermission: Boolean,
    isCameraPermissionDenied: Boolean,
    hasMicPermission: Boolean,
    isInVoiceCall: Boolean,
    isDeafened: Boolean,
    hasCameraHardware: Boolean,
    onOpenSettings: () -> Unit,
    onDismiss: () -> Unit,
    onConfirmPhoto: (
        stillBytes: ByteArray,
        displayName: String,
        liveVideoFile: File?,
        isLivePhoto: Boolean,
    ) -> Unit,
    reducedMotion: Boolean = rememberMochiReducedMotion(),
    isChinese: Boolean = ReadReceiptPolicy.isChineseLocale(),
) {
    val context = LocalContext.current
    val lifecycleOwner = LocalLifecycleOwner.current
    val configuration = LocalConfiguration.current
    val horizontalPadding = if (configuration.screenWidthDp >= 600) {
        MobileCameraTokens.REGULAR_HORIZONTAL_PADDING_DP.dp
    } else {
        MobileCameraTokens.COMPACT_HORIZONTAL_PADDING_DP.dp
    }

    val stateMachine = remember { MobileCameraStateMachine() }
    var cameraState by remember {
        mutableStateOf(
            when {
                !hasCameraHardware -> MobileCameraUiState(
                    phase = MobileCameraPhase.Unavailable,
                    isLiveSupported = false,
                    isLiveEnabled = false,
                    isInVoiceCall = isInVoiceCall,
                    hasMicPermission = hasMicPermission,
                )
                !hasCameraPermission && isCameraPermissionDenied -> MobileCameraUiState(
                    phase = MobileCameraPhase.PermissionDenied,
                    isInVoiceCall = isInVoiceCall,
                    hasMicPermission = hasMicPermission,
                )
                !hasCameraPermission -> MobileCameraUiState(
                    phase = MobileCameraPhase.PermissionRequired,
                    isInVoiceCall = isInVoiceCall,
                    hasMicPermission = hasMicPermission,
                )
                else -> MobileCameraUiState(
                    phase = MobileCameraPhase.Preview,
                    isInVoiceCall = isInVoiceCall,
                    hasMicPermission = hasMicPermission,
                )
            },
        )
    }
    var previewTextureView by remember { mutableStateOf<TextureView?>(null) }
    var focusReticlePosition by remember { mutableStateOf<Offset?>(null) }
    var focusReticleToken by remember { mutableStateOf(0) }
    var viewfinderSize by remember { mutableStateOf(IntSize.Zero) }
    var isReviewPlayingLive by remember { mutableStateOf(false) }

    val currentCameraState by rememberUpdatedState(cameraState)
    val currentOnDismiss by rememberUpdatedState(onDismiss)
    val currentOnConfirmPhoto by rememberUpdatedState(onConfirmPhoto)

    val controller = remember(context) {
        var controllerRef: Camera2LivePhotoController? = null
        val created = Camera2LivePhotoController(
            context = context,
            callbacks = object : Camera2LivePhotoController.Callbacks {
                override fun onHardwareProbed(
                    hasBackCamera: Boolean,
                    hasFrontCamera: Boolean,
                    hasFlashUnit: Boolean,
                    isLegacyHardware: Boolean,
                    zoomRange: MobileCameraZoomRange,
                    selectedLens: CameraLensFacing,
                ) {
                    cameraState = stateMachine.onHardwareProbe(
                        state = currentCameraState,
                        hasBackCamera = hasBackCamera,
                        hasFrontCamera = hasFrontCamera,
                        hasFlashUnit = hasFlashUnit,
                        isLegacyHardware = isLegacyHardware,
                        zoomRange = zoomRange,
                        preferredLens = selectedLens,
                    )
                }

                override fun onLensCapabilitiesUpdated(
                    hasFlashUnit: Boolean,
                    isLegacyHardware: Boolean,
                    zoomRange: MobileCameraZoomRange,
                ) {
                    cameraState = stateMachine.onLensCapabilitiesUpdated(
                        state = currentCameraState,
                        hasFlashUnit = hasFlashUnit,
                        isLegacyHardware = isLegacyHardware,
                        zoomRange = zoomRange,
                    )
                }

                override fun onEncoderFallback(reason: LivePhotoFallbackReason) {
                    cameraState = stateMachine.onEncoderFallback(currentCameraState, reason)
                }

                override fun onUnavailable(message: String?) {
                    val result = stateMachine.onCameraUnavailable(currentCameraState, message)
                    result.tempPathToDelete?.let { deletePath ->
                        deleteCameraTempFileSafe(context.cacheDir, deletePath)
                    }
                    cameraState = result.state
                }

                override fun onCameraError(message: String) {
                    val result = stateMachine.onCameraError(currentCameraState, message)
                    result.tempPathToDelete?.let { deletePath ->
                        deleteCameraTempFileSafe(context.cacheDir, deletePath)
                    }
                    cameraState = result.state
                }

                override fun onCaptureCompleted(draft: CapturedPhotoDraft) {
                    // Release camera, encoder, and AudioRecord immediately on entering Review
                    // and clear the old TextureView reference so Retake cleanly re-opens preview.
                    isReviewPlayingLive = false
                    previewTextureView = null
                    controllerRef?.release()
                    cameraState = stateMachine.onCaptureCompleted(currentCameraState, draft)
                }

                override fun onCaptureFailed(message: String, tempPathToDelete: String?) {
                    tempPathToDelete?.let { deletePath ->
                        deleteCameraTempFileSafe(context.cacheDir, deletePath)
                    }
                    val result = stateMachine.onCaptureFailed(
                        state = currentCameraState,
                        message = message,
                        tempPathToDelete = tempPathToDelete,
                        keepPreview = true,
                    )
                    cameraState = result.state
                }
            },
        )
        controllerRef = created
        created
    }

    // Keep voice-call & mic-permission state synchronized immediately (VoIP zero-interference).
    LaunchedEffect(isInVoiceCall, hasMicPermission, cameraState.flashMode, cameraState.isLiveEnabled) {
        var next = stateMachine.onVoiceCallStateChanged(cameraState, isInVoiceCall)
        next = stateMachine.onMicPermissionChanged(next, hasMicPermission)
        cameraState = next
        controller.updateSettings(
            flashMode = next.flashMode,
            liveEnabled = next.isLiveEnabled && next.isLiveSupported,
            isInVoiceCall = isInVoiceCall,
            hasMicPermission = hasMicPermission,
        )
    }

    // Reflect permission changes (e.g. returning from Android Settings).
    LaunchedEffect(hasCameraHardware, hasCameraPermission, isCameraPermissionDenied) {
        if (!hasCameraHardware) {
            val res = stateMachine.onCameraUnavailable(cameraState)
            res.tempPathToDelete?.let { controller.deleteTempFile(it) }
            cameraState = res.state
        } else if (!hasCameraPermission) {
            cameraState = stateMachine.onPermissionResult(cameraState, granted = false)
            if (!isCameraPermissionDenied) {
                cameraState = cameraState.copy(phase = MobileCameraPhase.PermissionRequired)
            }
        } else if (cameraState.phase == MobileCameraPhase.PermissionDenied ||
            cameraState.phase == MobileCameraPhase.PermissionRequired
        ) {
            cameraState = cameraState.copy(phase = MobileCameraPhase.Preview, errorMessage = null)
        }
    }

    // Start Camera2 when Preview phase and TextureView are ready.
    val shouldRunCamera = hasCameraHardware &&
        hasCameraPermission &&
        (cameraState.phase == MobileCameraPhase.Preview || cameraState.phase == MobileCameraPhase.CapturingTail)
    LaunchedEffect(shouldRunCamera, previewTextureView) {
        val tv = previewTextureView ?: return@LaunchedEffect
        if (shouldRunCamera && tv.isAvailable) {
            controller.start(
                textureView = tv,
                preferredLens = cameraState.lensFacing,
                flashMode = cameraState.flashMode,
                liveEnabled = cameraState.isLiveEnabled,
                isInVoiceCall = isInVoiceCall,
                hasMicPermission = hasMicPermission,
            )
        }
    }

    // Auto-hide tap-to-focus reticle after 1.1s.
    LaunchedEffect(focusReticleToken) {
        if (focusReticleToken > 0) {
            delay(MobileCameraTokens.FOCUS_RETICLE_DURATION_MS)
            focusReticlePosition = null
        }
    }

    // Stop camera and clean up unconfirmed temp files on backgrounding (ON_PAUSE / ON_STOP);
    // restart preview on ON_RESUME if still visible and permitted.
    DisposableEffect(lifecycleOwner, controller) {
        val observer = LifecycleEventObserver { _, event ->
            when (event) {
                Lifecycle.Event.ON_PAUSE,
                Lifecycle.Event.ON_STOP,
                -> {
                    isReviewPlayingLive = false
                    controller.release()
                    currentCameraState.capturedDraft?.liveVideoTempPath?.let { path ->
                        controller.deleteTempFile(path)
                    }
                    if (currentCameraState.phase == MobileCameraPhase.Review) {
                        val retake = stateMachine.onRetake(currentCameraState)
                        cameraState = retake.state
                    }
                }
                Lifecycle.Event.ON_RESUME -> {
                    val tv = previewTextureView
                    val st = currentCameraState
                    if (hasCameraHardware &&
                        hasCameraPermission &&
                        tv != null &&
                        tv.isAvailable &&
                        (st.phase == MobileCameraPhase.Preview || st.phase == MobileCameraPhase.CapturingTail)
                    ) {
                        controller.start(
                            textureView = tv,
                            preferredLens = st.lensFacing,
                            flashMode = st.flashMode,
                            liveEnabled = st.isLiveEnabled,
                            isInVoiceCall = st.isInVoiceCall,
                            hasMicPermission = st.hasMicPermission,
                        )
                    }
                }
                else -> Unit
            }
        }
        lifecycleOwner.lifecycle.addObserver(observer)
        onDispose {
            lifecycleOwner.lifecycle.removeObserver(observer)
            val dismissed = stateMachine.onDismiss(currentCameraState)
            dismissed.tempPathToDelete?.let { controller.deleteTempFile(it) }
            controller.destroy()
        }
    }

    val handleDismiss: () -> Unit = {
        isReviewPlayingLive = false
        val res = stateMachine.onDismiss(cameraState)
        res.tempPathToDelete?.let { controller.deleteTempFile(it) }
        controller.release()
        cameraState = res.state
        currentOnDismiss()
    }

    Dialog(
        onDismissRequest = handleDismiss,
        properties = DialogProperties(
            usePlatformDefaultWidth = false,
            decorFitsSystemWindows = false,
        ),
    ) {
        Box(
            modifier = Modifier
                .fillMaxSize()
                .background(CameraCanvasBg),
        ) {
            when (cameraState.phase) {
                MobileCameraPhase.PermissionRequired,
                MobileCameraPhase.PermissionDenied,
                -> CameraPermissionDeniedContent(
                    isChinese = isChinese,
                    horizontalPadding = horizontalPadding,
                    onOpenSettings = onOpenSettings,
                    onClose = handleDismiss,
                )

                MobileCameraPhase.Unavailable,
                MobileCameraPhase.Error,
                -> CameraUnavailableContent(
                    isChinese = isChinese,
                    message = cameraState.errorMessage,
                    horizontalPadding = horizontalPadding,
                    onClose = handleDismiss,
                )

                MobileCameraPhase.Review -> {
                    val draft = cameraState.capturedDraft
                    if (draft != null) {
                        CameraReviewContent(
                            draft = draft,
                            keepLiveVideo = cameraState.reviewKeepLiveVideo,
                            canToggleLive = cameraState.canToggleReviewLive,
                            isPlayingLive = isReviewPlayingLive,
                            isInVoiceCall = isInVoiceCall,
                            isDeafened = isDeafened,
                            isChinese = isChinese,
                            horizontalPadding = horizontalPadding,
                            onToggleLive = {
                                isReviewPlayingLive = false
                                cameraState = stateMachine.onToggleReviewLive(cameraState)
                            },
                            onStartPreview = {
                                if (cameraState.reviewKeepLiveVideo &&
                                    !draft.liveVideoTempPath.isNullOrBlank()
                                ) {
                                    isReviewPlayingLive = true
                                }
                            },
                            onStopPreview = { isReviewPlayingLive = false },
                            onRetake = {
                                isReviewPlayingLive = false
                                val res = stateMachine.onRetake(cameraState)
                                res.tempPathToDelete?.let { controller.deleteTempFile(it) }
                                cameraState = res.state
                            },
                            onUsePhoto = {
                                isReviewPlayingLive = false
                                val confirmed = stateMachine.onConfirmUsePhoto(cameraState)
                                confirmed.tempPathToDelete?.let { controller.deleteTempFile(it) }
                                val finalDraft = confirmed.confirmedDraft
                                cameraState = confirmed.state
                                controller.release()
                                if (finalDraft != null) {
                                    val liveFile = finalDraft.liveVideoTempPath?.let { File(it) }
                                    currentOnConfirmPhoto(
                                        finalDraft.stillBytes,
                                        finalDraft.displayName,
                                        liveFile,
                                        finalDraft.isLivePhoto && liveFile != null,
                                    )
                                } else {
                                    currentOnDismiss()
                                }
                            },
                            onClose = handleDismiss,
                        )
                    } else {
                        CameraUnavailableContent(
                            isChinese = isChinese,
                            message = null,
                            horizontalPadding = horizontalPadding,
                            onClose = handleDismiss,
                        )
                    }
                }

                MobileCameraPhase.Preview,
                MobileCameraPhase.CapturingTail,
                -> CameraViewfinderContent(
                    state = cameraState,
                    isChinese = isChinese,
                    reducedMotion = reducedMotion,
                    horizontalPadding = horizontalPadding,
                    focusReticlePosition = focusReticlePosition,
                    onViewfinderSizeChanged = { size ->
                        viewfinderSize = size
                        controller.updatePreviewTransform()
                    },
                    onTextureViewReady = { tv ->
                        previewTextureView = tv
                    },
                    onTextureViewReleased = { tv ->
                        if (previewTextureView === tv) {
                            previewTextureView = null
                        }
                    },
                    onTextureViewSizeChanged = { controller.updatePreviewTransform() },
                    onTapToFocus = { offset ->
                        focusReticlePosition = offset
                        focusReticleToken += 1
                        if (viewfinderSize.width > 0 && viewfinderSize.height > 0) {
                            controller.triggerFocusAndMetering(
                                normalizedX = offset.x / viewfinderSize.width.toFloat(),
                                normalizedY = offset.y / viewfinderSize.height.toFloat(),
                            )
                        }
                    },
                    onPinchZoom = { zoomFactor ->
                        if (zoomFactor != 1f) {
                            val next = stateMachine.onZoomChange(cameraState, cameraState.zoomRatio * zoomFactor)
                            cameraState = next
                            controller.setZoomRatio(next.zoomRatio)
                        }
                    },
                    onCycleFlash = {
                        val next = stateMachine.onCycleFlash(cameraState)
                        cameraState = next
                        controller.updateSettings(
                            flashMode = next.flashMode,
                            liveEnabled = next.isLiveEnabled && next.isLiveSupported,
                            isInVoiceCall = isInVoiceCall,
                            hasMicPermission = hasMicPermission,
                        )
                    },
                    onToggleLive = {
                        val next = stateMachine.onToggleLive(cameraState)
                        cameraState = next
                        controller.updateSettings(
                            flashMode = next.flashMode,
                            liveEnabled = next.isLiveEnabled && next.isLiveSupported,
                            isInVoiceCall = isInVoiceCall,
                            hasMicPermission = hasMicPermission,
                        )
                    },
                    onFlipCamera = {
                        val next = stateMachine.onFlipCamera(cameraState)
                        if (next.lensFacing != cameraState.lensFacing) {
                            cameraState = next
                            controller.switchLens(next.lensFacing)
                        }
                    },
                    onShutter = {
                        if (!cameraState.canCapture) return@CameraViewfinderContent
                        val wantsLive = cameraState.isLiveSupported && cameraState.isLiveEnabled
                        cameraState = stateMachine.onShutterPressed(cameraState)
                        controller.capturePhoto(wantsLivePhoto = wantsLive)
                    },
                    onClose = handleDismiss,
                )
            }
        }
    }
}

@Composable
private fun CameraViewfinderContent(
    state: MobileCameraUiState,
    isChinese: Boolean,
    reducedMotion: Boolean,
    horizontalPadding: androidx.compose.ui.unit.Dp,
    focusReticlePosition: Offset?,
    onViewfinderSizeChanged: (IntSize) -> Unit,
    onTextureViewReady: (TextureView) -> Unit,
    onTextureViewReleased: (TextureView) -> Unit,
    onTextureViewSizeChanged: () -> Unit,
    onTapToFocus: (Offset) -> Unit,
    onPinchZoom: (Float) -> Unit,
    onCycleFlash: () -> Unit,
    onToggleLive: () -> Unit,
    onFlipCamera: () -> Unit,
    onShutter: () -> Unit,
    onClose: () -> Unit,
) {
    val density = LocalDensity.current
    val haptics = LocalHapticFeedback.current
    val currentOnPinchZoom by rememberUpdatedState(onPinchZoom)
    val currentOnTapToFocus by rememberUpdatedState(onTapToFocus)

    Box(
        modifier = Modifier
            .fillMaxSize()
            .onSizeChanged(onViewfinderSizeChanged)
            .pointerInput(Unit) {
                detectTapGestures(onTap = { offset -> currentOnTapToFocus(offset) })
            }
            .pointerInput(Unit) {
                detectTransformGestures { _, _, zoom, _ ->
                    if (zoom != 1f && zoom.isFinite()) {
                        currentOnPinchZoom(zoom)
                    }
                }
            },
    ) {
        AndroidView(
            modifier = Modifier.fillMaxSize(),
            factory = { ctx ->
                TextureView(ctx).apply {
                    isOpaque = true
                    surfaceTextureListener = object : TextureView.SurfaceTextureListener {
                        override fun onSurfaceTextureAvailable(
                            surface: SurfaceTexture,
                            width: Int,
                            height: Int,
                        ) {
                            onTextureViewReady(this@apply)
                        }

                        override fun onSurfaceTextureSizeChanged(
                            surface: SurfaceTexture,
                            width: Int,
                            height: Int,
                        ) {
                            onTextureViewSizeChanged()
                        }

                        override fun onSurfaceTextureDestroyed(surface: SurfaceTexture): Boolean {
                            onTextureViewReleased(this@apply)
                            return true
                        }

                        override fun onSurfaceTextureUpdated(surface: SurfaceTexture) = Unit
                    }
                }
            },
            onRelease = { view ->
                view.surfaceTextureListener = null
                onTextureViewReleased(view)
            },
        )

        // Tap-to-focus reticle (72x72dp, 1.5dp #FFD60A stroke, 4dp corner radius).
        AnimatedVisibility(
            visible = focusReticlePosition != null,
            enter = fadeIn(),
            exit = fadeOut(),
        ) {
            focusReticlePosition?.let { pos ->
                val halfPx = with(density) { (MobileCameraTokens.FOCUS_RETICLE_SIZE_DP.dp / 2f).toPx() }
                Box(
                    modifier = Modifier
                        .offset {
                            IntOffset(
                                x = (pos.x - halfPx).roundToInt(),
                                y = (pos.y - halfPx).roundToInt(),
                            )
                        }
                        .size(MobileCameraTokens.FOCUS_RETICLE_SIZE_DP.dp)
                        .border(
                            width = MobileCameraTokens.FOCUS_RETICLE_STROKE_DP.dp,
                            color = CameraGold,
                            shape = RoundedCornerShape(MobileCameraTokens.FOCUS_RETICLE_CORNER_DP.dp),
                        ),
                )
            }
        }

        // Top HUD: Close, Flash, [◉ LIVE] toggle pill (+ fallback subtitle when disabled).
        Column(
            modifier = Modifier
                .fillMaxWidth()
                .align(Alignment.TopCenter)
                .statusBarsPadding()
                .padding(horizontal = horizontalPadding, vertical = 10.dp),
            horizontalAlignment = Alignment.CenterHorizontally,
            verticalArrangement = Arrangement.spacedBy(8.dp),
        ) {
            Row(
                modifier = Modifier.fillMaxWidth(),
                horizontalArrangement = Arrangement.SpaceBetween,
                verticalAlignment = Alignment.CenterVertically,
            ) {
                CameraHudIconButton(
                    icon = Icons.Default.Close,
                    contentDescription = MobileCameraCopy.close(isChinese),
                    tint = Color.White,
                    onClick = onClose,
                )

                CameraHudIconButton(
                    icon = when (state.flashMode) {
                        CameraFlashMode.AUTO -> Icons.Default.FlashAuto
                        CameraFlashMode.ON -> Icons.Default.FlashOn
                        CameraFlashMode.OFF -> Icons.Default.FlashOff
                    },
                    contentDescription = MobileCameraCopy.flashLabel(state.flashMode, isChinese),
                    tint = if (state.flashMode == CameraFlashMode.ON) CameraGold else Color.White,
                    enabled = state.hasFlashUnit,
                    onClick = onCycleFlash,
                )

                CameraLiveTogglePill(
                    isActive = state.isLiveEnabled && state.isLiveSupported,
                    enabled = state.canToggleLive && state.phase != MobileCameraPhase.CapturingTail,
                    isChinese = isChinese,
                    onClick = onToggleLive,
                )
            }

            // Capturing post-shutter tail-frames indicator.
            AnimatedVisibility(
                visible = state.isCapturingTailIndicatorVisible,
                enter = fadeIn(),
                exit = fadeOut(),
            ) {
                Surface(
                    shape = CircleShape,
                    color = CameraGold,
                ) {
                    Row(
                        verticalAlignment = Alignment.CenterVertically,
                        horizontalArrangement = Arrangement.spacedBy(4.dp),
                        modifier = Modifier.padding(horizontal = 10.dp, vertical = 4.dp),
                    ) {
                        Icon(
                            imageVector = Icons.Default.Adjust,
                            contentDescription = null,
                            tint = CameraActiveInk,
                            modifier = Modifier.size(13.dp),
                        )
                        Text(
                            text = MobileCameraCopy.LIVE_BADGE,
                            color = CameraActiveInk,
                            fontSize = 11.sp,
                            fontWeight = FontWeight.Bold,
                            letterSpacing = 0.4.sp,
                        )
                    }
                }
            }

            // Concise explanatory subtitle on LEGACY hardware / encoder fallback.
            state.liveFallbackReason?.let { reason ->
                CameraStatusHintPill(text = reason.subtitle(isChinese))
            }
        }

        // Bottom bar: status hints + 72dp/58dp haptic shutter + flip camera button.
        Column(
            modifier = Modifier
                .fillMaxWidth()
                .align(Alignment.BottomCenter)
                .navigationBarsPadding()
                .padding(horizontal = horizontalPadding, vertical = 20.dp),
            horizontalAlignment = Alignment.CenterHorizontally,
            verticalArrangement = Arrangement.spacedBy(12.dp),
        ) {
            if (state.shouldShowVoiceMutedHint) {
                CameraStatusHintPill(text = MobileCameraCopy.audioMutedDuringCall(isChinese))
            }
            state.errorMessage?.takeIf { it.isNotBlank() }?.let { err ->
                CameraStatusHintPill(text = err)
            }

            Box(
                modifier = Modifier
                    .widthIn(max = MobileCameraTokens.BOTTOM_BAR_VIEWFINDER_MAX_WIDTH_DP.dp)
                    .fillMaxWidth(),
            ) {
                CameraShutterButton(
                    enabled = state.canCapture,
                    reducedMotion = reducedMotion,
                    contentDescription = MobileCameraCopy.shutter(isChinese),
                    onClick = {
                        haptics.performHapticFeedback(HapticFeedbackType.LongPress)
                        onShutter()
                    },
                    modifier = Modifier.align(Alignment.Center),
                )

                if (state.canFlipCamera) {
                    CameraHudIconButton(
                        icon = Icons.Default.FlipCameraAndroid,
                        contentDescription = MobileCameraCopy.flipCamera(isChinese),
                        tint = Color.White,
                        onClick = onFlipCamera,
                        modifier = Modifier.align(Alignment.CenterEnd),
                    )
                }
            }
        }
    }
}

@Composable
private fun CameraReviewContent(
    draft: CapturedPhotoDraft,
    keepLiveVideo: Boolean,
    canToggleLive: Boolean,
    isPlayingLive: Boolean,
    isInVoiceCall: Boolean,
    isDeafened: Boolean,
    isChinese: Boolean,
    horizontalPadding: androidx.compose.ui.unit.Dp,
    onToggleLive: () -> Unit,
    onStartPreview: () -> Unit,
    onStopPreview: () -> Unit,
    onRetake: () -> Unit,
    onUsePhoto: () -> Unit,
    onClose: () -> Unit,
) {
    val stillBitmap by produceState<ImageBitmap?>(initialValue = null, draft.stillBytes) {
        value = withContext(Dispatchers.Default) {
            decodeOrientedStillBitmap(draft.stillBytes)?.asImageBitmap()
        }
    }
    val liveVideoFile = remember(draft.liveVideoTempPath) {
        draft.liveVideoTempPath?.takeIf { it.isNotBlank() }?.let { File(it) }
    }
    val muted = LivePhotoAudioPolicy.shouldStartMuted(
        isInVoiceCall = isInVoiceCall,
        isDeafened = isDeafened,
        isPreview = true,
    )

    Box(
        modifier = Modifier
            .fillMaxSize()
            .background(CameraCanvasBg),
    ) {
        Box(
            modifier = Modifier
                .fillMaxSize()
                .pointerInput(keepLiveVideo, liveVideoFile) {
                    detectTapGestures(
                        onTap = {
                            if (isPlayingLive) onStopPreview() else onStartPreview()
                        },
                        onLongPress = { onStartPreview() },
                    )
                },
            contentAlignment = Alignment.Center,
        ) {
            stillBitmap?.let { bmp ->
                Image(
                    bitmap = bmp,
                    contentDescription = draft.displayName,
                    contentScale = ContentScale.Fit,
                    modifier = Modifier.fillMaxSize(),
                )
            }

            if (isPlayingLive && keepLiveVideo && liveVideoFile != null && liveVideoFile.isFile) {
                LivePhotoVideoSurface(
                    videoFile = liveVideoFile,
                    muted = muted,
                    centerCrop = false,
                    loop = false,
                    onCompleted = onStopPreview,
                    onError = onStopPreview,
                    modifier = Modifier.fillMaxSize(),
                )
            }
        }

        // Top HUD: Close + tappable [◉ LIVE] keep/strip pill.
        Row(
            modifier = Modifier
                .fillMaxWidth()
                .align(Alignment.TopCenter)
                .statusBarsPadding()
                .padding(horizontal = horizontalPadding, vertical = 10.dp),
            horizontalArrangement = Arrangement.SpaceBetween,
            verticalAlignment = Alignment.CenterVertically,
        ) {
            CameraHudIconButton(
                icon = Icons.Default.Close,
                contentDescription = MobileCameraCopy.close(isChinese),
                tint = Color.White,
                onClick = onClose,
            )

            if (canToggleLive) {
                CameraLiveTogglePill(
                    isActive = keepLiveVideo,
                    enabled = true,
                    isChinese = isChinese,
                    onClick = onToggleLive,
                )
            } else {
                Spacer(modifier = Modifier.size(MobileCameraTokens.TOP_HUD_MIN_HIT_TARGET_DP.dp))
            }
        }

        // Bottom Review bar: preview hint + Retake / Use Photo CTAs.
        Column(
            modifier = Modifier
                .fillMaxWidth()
                .align(Alignment.BottomCenter)
                .navigationBarsPadding()
                .padding(horizontal = horizontalPadding, vertical = 20.dp),
            horizontalAlignment = Alignment.CenterHorizontally,
            verticalArrangement = Arrangement.spacedBy(12.dp),
        ) {
            if (canToggleLive && keepLiveVideo && !isPlayingLive) {
                CameraStatusHintPill(text = MobileCameraCopy.holdToPreviewLivePhoto(isChinese))
            }
            if (isInVoiceCall && canToggleLive && keepLiveVideo) {
                CameraStatusHintPill(text = MobileCameraCopy.audioMutedDuringCall(isChinese))
            }

            Row(
                modifier = Modifier
                    .widthIn(max = MobileCameraTokens.BOTTOM_BAR_REVIEW_MAX_WIDTH_DP.dp)
                    .fillMaxWidth(),
                horizontalArrangement = Arrangement.SpaceBetween,
                verticalAlignment = Alignment.CenterVertically,
            ) {
                Surface(
                    shape = CircleShape,
                    color = CameraControlScrim,
                    modifier = Modifier
                        .sizeIn(minWidth = 96.dp, minHeight = MobileCameraTokens.TOP_HUD_MIN_HIT_TARGET_DP.dp)
                        .clip(CircleShape)
                        .clickable(onClick = onRetake),
                ) {
                    Box(
                        contentAlignment = Alignment.Center,
                        modifier = Modifier.padding(horizontal = 20.dp, vertical = 12.dp),
                    ) {
                        Text(
                            text = MobileCameraCopy.retake(isChinese),
                            color = Color.White,
                            fontSize = 15.sp,
                            fontWeight = FontWeight.SemiBold,
                        )
                    }
                }

                Surface(
                    shape = CircleShape,
                    color = CameraGold,
                    modifier = Modifier
                        .sizeIn(minWidth = 112.dp, minHeight = MobileCameraTokens.TOP_HUD_MIN_HIT_TARGET_DP.dp)
                        .clip(CircleShape)
                        .clickable(onClick = onUsePhoto),
                ) {
                    Box(
                        contentAlignment = Alignment.Center,
                        modifier = Modifier.padding(horizontal = 22.dp, vertical = 12.dp),
                    ) {
                        Text(
                            text = MobileCameraCopy.usePhoto(isChinese),
                            color = CameraActiveInk,
                            fontSize = 15.sp,
                            fontWeight = FontWeight.Bold,
                        )
                    }
                }
            }
        }
    }
}

@Composable
private fun CameraPermissionDeniedContent(
    isChinese: Boolean,
    horizontalPadding: androidx.compose.ui.unit.Dp,
    onOpenSettings: () -> Unit,
    onClose: () -> Unit,
) {
    Box(
        modifier = Modifier
            .fillMaxSize()
            .background(CameraCanvasBg)
            .statusBarsPadding()
            .navigationBarsPadding()
            .padding(horizontal = horizontalPadding),
    ) {
        CameraHudIconButton(
            icon = Icons.Default.Close,
            contentDescription = MobileCameraCopy.close(isChinese),
            tint = Color.White,
            onClick = onClose,
            modifier = Modifier
                .align(Alignment.TopStart)
                .padding(top = 10.dp),
        )

        Column(
            modifier = Modifier
                .align(Alignment.Center)
                .widthIn(max = 360.dp),
            horizontalAlignment = Alignment.CenterHorizontally,
            verticalArrangement = Arrangement.spacedBy(16.dp),
        ) {
            Icon(
                imageVector = Icons.Default.PhotoCamera,
                contentDescription = null,
                tint = Color.White.copy(alpha = 0.72f),
                modifier = Modifier.size(48.dp),
            )
            Text(
                text = MobileCameraCopy.permissionDeniedBody(isChinese),
                color = Color.White,
                fontSize = 15.sp,
                textAlign = TextAlign.Center,
            )
            Button(
                onClick = onOpenSettings,
                shape = CircleShape,
                colors = ButtonDefaults.buttonColors(
                    containerColor = CameraGold,
                    contentColor = CameraActiveInk,
                ),
            ) {
                Text(
                    text = MobileCameraCopy.openSettings(isChinese),
                    fontWeight = FontWeight.Bold,
                )
            }
        }
    }
}

@Composable
private fun CameraUnavailableContent(
    isChinese: Boolean,
    message: String?,
    horizontalPadding: androidx.compose.ui.unit.Dp,
    onClose: () -> Unit,
) {
    Box(
        modifier = Modifier
            .fillMaxSize()
            .background(CameraCanvasBg)
            .statusBarsPadding()
            .navigationBarsPadding()
            .padding(horizontal = horizontalPadding),
    ) {
        CameraHudIconButton(
            icon = Icons.Default.Close,
            contentDescription = MobileCameraCopy.close(isChinese),
            tint = Color.White,
            onClick = onClose,
            modifier = Modifier
                .align(Alignment.TopStart)
                .padding(top = 10.dp),
        )

        Column(
            modifier = Modifier
                .align(Alignment.Center)
                .widthIn(max = 360.dp),
            horizontalAlignment = Alignment.CenterHorizontally,
            verticalArrangement = Arrangement.spacedBy(12.dp),
        ) {
            Icon(
                imageVector = Icons.Default.PhotoCamera,
                contentDescription = null,
                tint = Color.White.copy(alpha = 0.65f),
                modifier = Modifier.size(48.dp),
            )
            Text(
                text = MobileCameraCopy.cameraUnavailable(isChinese),
                color = Color.White,
                fontSize = 17.sp,
                fontWeight = FontWeight.SemiBold,
                textAlign = TextAlign.Center,
            )
            if (!message.isNullOrBlank()) {
                Text(
                    text = message,
                    color = Color.White.copy(alpha = 0.72f),
                    fontSize = 13.sp,
                    textAlign = TextAlign.Center,
                )
            }
        }
    }
}

@Composable
private fun CameraHudIconButton(
    icon: androidx.compose.ui.graphics.vector.ImageVector,
    contentDescription: String,
    tint: Color,
    enabled: Boolean = true,
    onClick: () -> Unit,
    modifier: Modifier = Modifier,
) {
    Surface(
        shape = CircleShape,
        color = CameraControlScrim,
        modifier = modifier
            .size(MobileCameraTokens.TOP_HUD_MIN_HIT_TARGET_DP.dp)
            .clip(CircleShape)
            .clickable(enabled = enabled, onClick = onClick)
            .semantics { this.contentDescription = contentDescription },
    ) {
        Box(contentAlignment = Alignment.Center) {
            Icon(
                imageVector = icon,
                contentDescription = null,
                tint = if (enabled) tint else tint.copy(alpha = 0.4f),
                modifier = Modifier.size(20.dp),
            )
        }
    }
}

@Composable
private fun CameraLiveTogglePill(
    isActive: Boolean,
    enabled: Boolean,
    isChinese: Boolean,
    onClick: () -> Unit,
    modifier: Modifier = Modifier,
) {
    val containerColor = when {
        !enabled -> CameraInactivePillScrim.copy(alpha = 0.38f)
        isActive -> CameraGold
        else -> CameraInactivePillScrim
    }
    val contentColor = when {
        !enabled -> Color.White.copy(alpha = 0.45f)
        isActive -> CameraActiveInk
        else -> Color.White
    }
    val label = if (isActive && enabled) {
        MobileCameraCopy.livePhotoOn(isChinese)
    } else {
        MobileCameraCopy.livePhotoOff(isChinese)
    }
    Box(
        contentAlignment = Alignment.Center,
        modifier = modifier
            .sizeIn(
                minWidth = MobileCameraTokens.TOP_HUD_MIN_HIT_TARGET_DP.dp,
                minHeight = MobileCameraTokens.TOP_HUD_MIN_HIT_TARGET_DP.dp,
            )
            .clip(CircleShape)
            .clickable(enabled = enabled, onClick = onClick)
            .semantics { contentDescription = label },
    ) {
        Surface(
            shape = CircleShape,
            color = containerColor,
            border = if (!isActive && enabled) {
                BorderStroke(0.75.dp, Color.White.copy(alpha = 0.28f))
            } else {
                null
            },
        ) {
            Row(
                verticalAlignment = Alignment.CenterVertically,
                horizontalArrangement = Arrangement.spacedBy(4.dp),
                modifier = Modifier.padding(horizontal = 12.dp, vertical = 8.dp),
            ) {
                Icon(
                    imageVector = Icons.Default.Adjust,
                    contentDescription = null,
                    tint = contentColor,
                    modifier = Modifier.size(14.dp),
                )
                Text(
                    text = MobileCameraCopy.LIVE_BADGE,
                    color = contentColor,
                    fontSize = 12.sp,
                    fontWeight = FontWeight.Bold,
                    letterSpacing = 0.3.sp,
                    maxLines = 1,
                )
            }
        }
    }
}

@Composable
private fun CameraStatusHintPill(
    text: String,
    modifier: Modifier = Modifier,
) {
    Surface(
        shape = CircleShape,
        color = CameraInactivePillScrim,
        modifier = modifier,
    ) {
        Text(
            text = text,
            color = Color.White,
            fontSize = 12.sp,
            fontWeight = FontWeight.Medium,
            textAlign = TextAlign.Center,
            modifier = Modifier.padding(horizontal = 12.dp, vertical = 6.dp),
        )
    }
}

@Composable
private fun CameraShutterButton(
    enabled: Boolean,
    reducedMotion: Boolean,
    contentDescription: String,
    onClick: () -> Unit,
    modifier: Modifier = Modifier,
) {
    val interactionSource = remember { MutableInteractionSource() }
    val isPressed by interactionSource.collectIsPressedAsState()
    val targetScale = if (isPressed && enabled && !reducedMotion) {
        MobileCameraTokens.SHUTTER_PRESSED_SCALE
    } else {
        1f
    }
    val innerScale by animateFloatAsState(
        targetValue = targetScale,
        label = "cameraShutterScale",
    )

    Box(
        contentAlignment = Alignment.Center,
        modifier = modifier
            .size(MobileCameraTokens.SHUTTER_OUTER_DIAMETER_DP.dp)
            .border(
                width = MobileCameraTokens.SHUTTER_OUTER_STROKE_DP.dp,
                color = Color.White,
                shape = CircleShape,
            )
            .clip(CircleShape)
            .clickable(
                enabled = enabled,
                interactionSource = interactionSource,
                indication = null,
                onClick = onClick,
            )
            .semantics { this.contentDescription = contentDescription },
    ) {
        Box(
            modifier = Modifier
                .size(MobileCameraTokens.SHUTTER_INNER_DIAMETER_DP.dp)
                .graphicsLayer {
                    scaleX = innerScale
                    scaleY = innerScale
                }
                .background(
                    color = if (enabled) Color.White else Color.White.copy(alpha = 0.55f),
                    shape = CircleShape,
                ),
        )
    }
}

private fun deleteCameraTempFileSafe(cacheDir: File, path: String) {
    val captureDir = CameraTempFilePolicy.resolveCaptureDirectory(cacheDir)
    CameraTempFilePolicy.deleteIfInsideCaptureDirectory(
        candidate = File(path),
        captureDir = captureDir,
    )
}

private fun decodeOrientedStillBitmap(bytes: ByteArray): Bitmap? = runCatching {
    val base = BitmapFactory.decodeByteArray(bytes, 0, bytes.size) ?: return null
    val orientation = runCatching {
        ByteArrayInputStream(bytes).use { stream ->
            ExifInterface(stream).getAttributeInt(
                ExifInterface.TAG_ORIENTATION,
                ExifInterface.ORIENTATION_NORMAL,
            )
        }
    }.getOrDefault(ExifInterface.ORIENTATION_NORMAL)
    val matrix = Matrix()
    when (orientation) {
        ExifInterface.ORIENTATION_ROTATE_90 -> matrix.postRotate(90f)
        ExifInterface.ORIENTATION_ROTATE_180 -> matrix.postRotate(180f)
        ExifInterface.ORIENTATION_ROTATE_270 -> matrix.postRotate(-90f)
        ExifInterface.ORIENTATION_FLIP_HORIZONTAL -> matrix.postScale(-1f, 1f)
        ExifInterface.ORIENTATION_FLIP_VERTICAL -> matrix.postScale(1f, -1f)
        else -> return base
    }
    val rotated = Bitmap.createBitmap(base, 0, 0, base.width, base.height, matrix, true)
    if (rotated !== base) {
        base.recycle()
    }
    rotated
}.getOrNull()
