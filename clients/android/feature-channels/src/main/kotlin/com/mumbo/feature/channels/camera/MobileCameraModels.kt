package com.mumbo.feature.channels.camera

import com.mumbo.core.network.AttachmentUploadLimits
import java.io.File

/**
 * Pure Kotlin lifecycle phases for the in-composer camera overlay.
 * Free of `android.*` imports so JVM unit tests run offline and fast.
 */
enum class MobileCameraPhase {
    PermissionRequired,
    PermissionDenied,
    Unavailable,
    Preview,
    CapturingTail,
    Review,
    Error,
}

enum class CameraFlashMode {
    AUTO,
    ON,
    OFF,
    ;

    fun next(): CameraFlashMode = when (this) {
        AUTO -> ON
        ON -> OFF
        OFF -> AUTO
    }
}

enum class CameraLensFacing {
    BACK,
    FRONT,
    ;

    fun toggle(): CameraLensFacing = when (this) {
        BACK -> FRONT
        FRONT -> BACK
    }
}

enum class LivePhotoFallbackReason {
    LEGACY_HARDWARE,
    ENCODER_UNAVAILABLE,
    ENCODER_ERROR,
    MUXER_ERROR,
    NO_COMPANION_VIDEO,
    ;

    fun subtitle(isChinese: Boolean): String = when (this) {
        LEGACY_HARDWARE -> MobileCameraCopy.livePhotoFallbackLegacy(isChinese)
        ENCODER_UNAVAILABLE,
        ENCODER_ERROR,
        -> MobileCameraCopy.livePhotoFallbackEncoder(isChinese)
        MUXER_ERROR,
        NO_COMPANION_VIDEO,
        -> MobileCameraCopy.livePhotoCaptureFailed(isChinese)
    }
}

data class MobileCameraZoomRange(
    val minZoom: Float = 1f,
    val maxZoom: Float = 1f,
)

data class CropRegionRect(
    val left: Int,
    val top: Int,
    val right: Int,
    val bottom: Int,
) {
    val width: Int get() = right - left
    val height: Int get() = bottom - top
}

data class MobileCameraPreviewTransform(
    val scaleX: Float,
    val scaleY: Float,
    val rotationDegrees: Float,
    val mirrorHorizontal: Boolean,
)

/**
 * Captured photo payload handed from Review to `ChannelSessionViewModel.stageCapturedPhoto`.
 * Overrides [equals], [hashCode], and [toString] so raw bytes and file paths are never dumped.
 */
data class CapturedPhotoDraft(
    val stillBytes: ByteArray,
    val displayName: String,
    val mimeType: String = "image/jpeg",
    val liveVideoTempPath: String? = null,
    val isLivePhoto: Boolean = false,
) {
    override fun equals(other: Any?): Boolean {
        if (this === other) return true
        if (other !is CapturedPhotoDraft) return false
        return displayName == other.displayName &&
            mimeType == other.mimeType &&
            liveVideoTempPath == other.liveVideoTempPath &&
            isLivePhoto == other.isLivePhoto &&
            stillBytes.contentEquals(other.stillBytes)
    }

    override fun hashCode(): Int {
        var result = stillBytes.contentHashCode()
        result = 31 * result + displayName.hashCode()
        result = 31 * result + mimeType.hashCode()
        result = 31 * result + (liveVideoTempPath?.hashCode() ?: 0)
        result = 31 * result + isLivePhoto.hashCode()
        return result
    }

    override fun toString(): String =
        "CapturedPhotoDraft(displayName=$displayName, mimeType=$mimeType, " +
            "stillSize=${stillBytes.size}, isLivePhoto=$isLivePhoto, " +
            "hasLiveVideo=${!liveVideoTempPath.isNullOrBlank()})"
}

data class MobileCameraUiState(
    val phase: MobileCameraPhase = MobileCameraPhase.PermissionRequired,
    val flashMode: CameraFlashMode = CameraFlashMode.AUTO,
    val lensFacing: CameraLensFacing = CameraLensFacing.BACK,
    val hasBackCamera: Boolean = false,
    val hasFrontCamera: Boolean = false,
    val hasFlashUnit: Boolean = false,
    val zoomRatio: Float = 1f,
    val zoomRange: MobileCameraZoomRange = MobileCameraZoomRange(),
    val isLiveSupported: Boolean = true,
    val isLiveEnabled: Boolean = true,
    val liveFallbackReason: LivePhotoFallbackReason? = null,
    val isInVoiceCall: Boolean = false,
    val hasMicPermission: Boolean = false,
    val isCapturingStill: Boolean = false,
    val reviewKeepLiveVideo: Boolean = true,
    val capturedDraft: CapturedPhotoDraft? = null,
    val errorMessage: String? = null,
) {
    val canFlipCamera: Boolean
        get() = hasBackCamera && hasFrontCamera

    val canToggleLive: Boolean
        get() = isLiveSupported && liveFallbackReason == null

    val canCapture: Boolean
        get() = phase == MobileCameraPhase.Preview && !isCapturingStill

    val canToggleReviewLive: Boolean
        get() = phase == MobileCameraPhase.Review &&
            capturedDraft?.isLivePhoto == true &&
            !capturedDraft.liveVideoTempPath.isNullOrBlank()

    val isCapturingTailIndicatorVisible: Boolean
        get() = phase == MobileCameraPhase.CapturingTail && isLiveEnabled && isLiveSupported

    val shouldShowVoiceMutedHint: Boolean
        get() = VoiceCallAudioPolicy.shouldShowMutedHint(
            isInVoiceCall = isInVoiceCall,
            isLivePhotoEnabled = isLiveEnabled,
            isLivePhotoSupported = isLiveSupported,
        )
}

/**
 * Canonical design tokens aligned with `docs/ui-reference/mobile-camera-live-photo/README.md`.
 */
object MobileCameraTokens {
    const val CANVAS_BACKGROUND_ARGB: Long = 0xFF000000L
    const val ACTIVE_GOLD_ARGB: Long = 0xFFFFD60AL
    const val ACTIVE_INK_ARGB: Long = 0xFF000000L
    const val INACTIVE_PILL_SCRIM_ALPHA: Float = 0.56f
    const val CONTROL_BUTTON_SCRIM_ALPHA: Float = 0.58f

    const val SHUTTER_OUTER_DIAMETER_DP: Float = 72f
    const val SHUTTER_OUTER_STROKE_DP: Float = 4f
    const val SHUTTER_INNER_DIAMETER_DP: Float = 58f
    const val SHUTTER_PRESSED_SCALE: Float = 0.88f

    const val FOCUS_RETICLE_SIZE_DP: Float = 72f
    const val FOCUS_RETICLE_STROKE_DP: Float = 1.5f
    const val FOCUS_RETICLE_CORNER_DP: Float = 4f
    const val FOCUS_RETICLE_DURATION_MS: Long = 1_100L

    const val TOP_HUD_MIN_HIT_TARGET_DP: Float = 44f
    const val COMPACT_HORIZONTAL_PADDING_DP: Float = 16f
    const val REGULAR_HORIZONTAL_PADDING_DP: Float = 36f
    const val BOTTOM_BAR_VIEWFINDER_MAX_WIDTH_DP: Float = 460f
    const val BOTTOM_BAR_REVIEW_MAX_WIDTH_DP: Float = 520f

    const val MAX_SAFE_ZOOM_CAP: Float = 10f
    const val LIVE_PHOTO_PRE_SHUTTER_WINDOW_US: Long = 1_500_000L
    const val LIVE_PHOTO_POST_SHUTTER_WINDOW_MS: Long = 1_500L
    const val CAMERA_CAPTURE_DIR_NAME: String = "camera-capture"
}

/**
 * Bilingual `en` / `zh-Hans` copy aligned with `docs/ui-reference/mobile-camera-live-photo/README.md`
 * and Issue #944.
 */
object MobileCameraCopy {
    const val LIVE_BADGE: String = "LIVE"

    fun takePhoto(isChinese: Boolean): String = if (isChinese) "拍照" else "Take Photo"
    fun retake(isChinese: Boolean): String = if (isChinese) "重拍" else "Retake"
    fun usePhoto(isChinese: Boolean): String = if (isChinese) "使用照片" else "Use Photo"
    fun openSettings(isChinese: Boolean): String = if (isChinese) "打开设置" else "Open Settings"
    fun close(isChinese: Boolean): String = if (isChinese) "关闭" else "Close"
    fun cameraUnavailable(isChinese: Boolean): String =
        if (isChinese) "相机不可用" else "Camera unavailable"

    fun permissionDeniedBody(isChinese: Boolean): String = if (isChinese) {
        "相机权限已关闭，请在系统设置中允许访问相机以拍照。"
    } else {
        "Camera access is disabled. Enable Camera in Settings to take photos."
    }

    fun audioMutedDuringCall(isChinese: Boolean): String =
        if (isChinese) "通话中已静音" else "Audio muted during voice call"

    fun livePhotoFallbackLegacy(isChinese: Boolean): String = if (isChinese) {
        "此设备相机不支持实况照片，仅拍摄静态照片。"
    } else {
        "Live Photo is unavailable on this camera; still capture remains enabled."
    }

    fun livePhotoFallbackEncoder(isChinese: Boolean): String = if (isChinese) {
        "视频编码器不可用，仅拍摄静态照片。"
    } else {
        "Video encoder unavailable; still capture remains enabled."
    }

    fun livePhotoCaptureFailed(isChinese: Boolean): String = if (isChinese) {
        "实况照片视频处理失败，已保留静态照片。"
    } else {
        "Live Photo could not be saved; still photo kept."
    }

    fun livePhotoStripWarning(isChinese: Boolean): String = if (isChinese) {
        "实况照片视频上传失败，已保留静态照片。"
    } else {
        "Live Photo video could not be uploaded; still photo kept."
    }

    fun holdToPreviewLivePhoto(isChinese: Boolean): String =
        if (isChinese) "长按预览实况照片" else "Hold to preview Live Photo"

    fun livePhotoOn(isChinese: Boolean): String =
        if (isChinese) "实况照片已开启" else "Live Photo On"

    fun livePhotoOff(isChinese: Boolean): String =
        if (isChinese) "实况照片已关闭" else "Live Photo Off"

    fun flashLabel(mode: CameraFlashMode, isChinese: Boolean): String = when (mode) {
        CameraFlashMode.AUTO -> if (isChinese) "闪光灯自动" else "Flash Auto"
        CameraFlashMode.ON -> if (isChinese) "闪光灯打开" else "Flash On"
        CameraFlashMode.OFF -> if (isChinese) "闪光灯关闭" else "Flash Off"
    }

    fun flipCamera(isChinese: Boolean): String = if (isChinese) "切换镜头" else "Flip camera"
    fun shutter(isChinese: Boolean): String = if (isChinese) "快门" else "Shutter"
}

/**
 * Pure policy protecting active LiveKit VoIP calls from `AudioRecord` interference.
 */
object VoiceCallAudioPolicy {
    fun shouldOpenAudioRecord(
        isInVoiceCall: Boolean,
        hasRecordAudioPermission: Boolean,
        isLivePhotoEnabled: Boolean,
    ): Boolean = !isInVoiceCall && hasRecordAudioPermission && isLivePhotoEnabled

    fun shouldShowMutedHint(
        isInVoiceCall: Boolean,
        isLivePhotoEnabled: Boolean,
        isLivePhotoSupported: Boolean,
    ): Boolean = isInVoiceCall && isLivePhotoEnabled && isLivePhotoSupported

    fun shouldStartReviewMuted(
        isInVoiceCall: Boolean,
        isDeafened: Boolean,
    ): Boolean = isInVoiceCall || isDeafened || true
}

/**
 * Pure session-coordination policies for coalescing rapid Live-toggle session rebuilds
 * and enforcing the post-`startRecording()` VoIP audio commit gate.
 */
object CameraSessionPolicy {
    fun shouldRebuildCaptureSession(
        activeSessionLiveEnabled: Boolean?,
        desiredLiveEnabled: Boolean,
        liveSupported: Boolean,
        hasCameraDevice: Boolean,
        captureInFlight: Boolean,
    ): Boolean {
        if (!liveSupported || !hasCameraDevice || captureInFlight) return false
        return activeSessionLiveEnabled != desiredLiveEnabled
    }

    fun shouldCommitAudioCapture(
        isEpochActive: Boolean,
        hasVideoEncoder: Boolean,
        hasExistingAudioRecord: Boolean,
        isAudioLoopActive: Boolean,
        didStartRecording: Boolean,
        isInVoiceCall: Boolean,
        hasRecordAudioPermission: Boolean,
        isLivePhotoEnabled: Boolean,
        isLivePhotoSupported: Boolean,
    ): Boolean =
        isEpochActive &&
            hasVideoEncoder &&
            !hasExistingAudioRecord &&
            !isAudioLoopActive &&
            didStartRecording &&
            VoiceCallAudioPolicy.shouldOpenAudioRecord(
                isInVoiceCall = isInVoiceCall,
                hasRecordAudioPermission = hasRecordAudioPermission,
                isLivePhotoEnabled = isLivePhotoEnabled && isLivePhotoSupported,
            )
}

/**
 * Pure policy for the Composer `+` menu `"Take Photo"` entry.
 */
object ComposerCameraMenuPolicy {
    fun isTakePhotoVisible(isDirectChat: Boolean = false): Boolean = true

    fun isTakePhotoEnabled(
        pendingAttachmentCount: Int,
        isDirectChat: Boolean = false,
        maxAttachments: Int = AttachmentUploadLimits.MAX_ATTACHMENTS_PER_MESSAGE,
    ): Boolean = pendingAttachmentCount >= 0 && pendingAttachmentCount < maxAttachments
}

/**
 * Pure geometry helpers for zoom clamping, API 24–29 crop regions, orientation mapping,
 * and phone/tablet `TextureView` preview transforms.
 */
object MobileCameraGeometry {
    fun shouldUseControlZoomRatio(sdkInt: Int): Boolean = sdkInt >= 30

    fun clampZoomRatio(
        raw: Float,
        minZoom: Float = 1f,
        maxZoom: Float = 1f,
        upperCap: Float = MobileCameraTokens.MAX_SAFE_ZOOM_CAP,
    ): Float {
        val safeUpperCap = if (upperCap.isFinite() && upperCap >= 1f) {
            upperCap
        } else {
            MobileCameraTokens.MAX_SAFE_ZOOM_CAP
        }
        val safeMin = if (minZoom.isFinite() && minZoom >= 1f) minZoom else 1f
        val hardwareMax = if (maxZoom.isFinite() && maxZoom >= safeMin) maxZoom else safeMin
        val safeMax = minOf(hardwareMax, safeUpperCap).coerceAtLeast(safeMin)
        if (!raw.isFinite() || raw <= 0f) return safeMin
        return raw.coerceIn(safeMin, safeMax)
    }

    /**
     * Computes a centered `SCALER_CROP_REGION` inside `[0, sensorWidth] x [0, sensorHeight]`
     * for API 24–29 zoom control.
     */
    fun computeCropRegion(
        sensorWidth: Int,
        sensorHeight: Int,
        zoomRatio: Float,
        maxDigitalZoom: Float,
    ): CropRegionRect {
        if (sensorWidth <= 0 || sensorHeight <= 0) {
            return CropRegionRect(0, 0, 0, 0)
        }
        val clampedZoom = clampZoomRatio(
            raw = zoomRatio,
            minZoom = 1f,
            maxZoom = maxDigitalZoom,
        )
        val cropW = (sensorWidth.toFloat() / clampedZoom).toInt().coerceIn(1, sensorWidth)
        val cropH = (sensorHeight.toFloat() / clampedZoom).toInt().coerceIn(1, sensorHeight)
        val left = ((sensorWidth - cropW) / 2).coerceIn(0, sensorWidth - cropW)
        val top = ((sensorHeight - cropH) / 2).coerceIn(0, sensorHeight - cropH)
        return CropRegionRect(
            left = left,
            top = top,
            right = left + cropW,
            bottom = top + cropH,
        )
    }

    fun surfaceRotationToDegrees(surfaceRotation: Int): Int = when (surfaceRotation) {
        1 -> 90
        2 -> 180
        3 -> 270
        else -> 0
    }

    fun computeCaptureJpegOrientationDegrees(
        displayRotationDegrees: Int,
        sensorOrientationDegrees: Int,
        lensFacing: CameraLensFacing,
    ): Int {
        val display = ((displayRotationDegrees % 360) + 360) % 360
        val sensor = ((sensorOrientationDegrees % 360) + 360) % 360
        return when (lensFacing) {
            CameraLensFacing.BACK -> (sensor - display + 360) % 360
            CameraLensFacing.FRONT -> (sensor + display) % 360
        }
    }

    fun computePreviewRotationDegrees(
        displayRotationDegrees: Int,
        sensorOrientationDegrees: Int,
        lensFacing: CameraLensFacing,
    ): Int = computeCaptureJpegOrientationDegrees(
        displayRotationDegrees = displayRotationDegrees,
        sensorOrientationDegrees = sensorOrientationDegrees,
        lensFacing = lensFacing,
    )

    /**
     * Computes aspect-preserving center-crop scale and display rotation for a Camera2
     * `TextureView`. Android's camera framework already mirrors front-facing preview
     * textures; [MobileCameraPreviewTransform.mirrorHorizontal] reports lens mirror intent
     * so callers avoid double-mirroring.
     */
    fun computeTextureViewTransform(
        viewWidth: Int,
        viewHeight: Int,
        bufferWidth: Int,
        bufferHeight: Int,
        displayRotationDegrees: Int,
        sensorOrientationDegrees: Int,
        lensFacing: CameraLensFacing,
    ): MobileCameraPreviewTransform {
        val mirror = lensFacing == CameraLensFacing.FRONT
        if (viewWidth <= 0 || viewHeight <= 0 || bufferWidth <= 0 || bufferHeight <= 0) {
            return MobileCameraPreviewTransform(
                scaleX = 1f,
                scaleY = 1f,
                rotationDegrees = 0f,
                mirrorHorizontal = mirror,
            )
        }
        val normalizedDisplay = ((displayRotationDegrees % 360) + 360) % 360
        val normalizedSensor = ((sensorOrientationDegrees % 360) + 360) % 360
        val rotationDegrees = when (normalizedDisplay) {
            90 -> -90f
            180 -> 180f
            270 -> 90f
            else -> 0f
        }
        val swapped = ((normalizedSensor + normalizedDisplay) % 180) == 90
        val effectiveBufferW = if (swapped) bufferHeight.toFloat() else bufferWidth.toFloat()
        val effectiveBufferH = if (swapped) bufferWidth.toFloat() else bufferHeight.toFloat()
        val bufferAspect = effectiveBufferW / effectiveBufferH
        val viewAspect = viewWidth.toFloat() / viewHeight.toFloat()

        val scaleX: Float
        val scaleY: Float
        if (bufferAspect > viewAspect) {
            scaleX = bufferAspect / viewAspect
            scaleY = 1f
        } else {
            scaleX = 1f
            scaleY = viewAspect / bufferAspect
        }
        return MobileCameraPreviewTransform(
            scaleX = scaleX,
            scaleY = scaleY,
            rotationDegrees = rotationDegrees,
            mirrorHorizontal = mirror,
        )
    }
}

/**
 * Containment and validation rules for temporary Live Photo MP4 files under
 * `cacheDir/camera-capture/`.
 */
object CameraTempFilePolicy {
    fun resolveCaptureDirectory(cacheDir: File): File =
        File(cacheDir, MobileCameraTokens.CAMERA_CAPTURE_DIR_NAME)

    fun isInsideCaptureDirectory(candidate: File, captureDir: File): Boolean = runCatching {
        val dirCanonical = captureDir.canonicalPath.let { path ->
            if (path.endsWith(File.separator)) path else path + File.separator
        }
        candidate.canonicalPath.startsWith(dirCanonical)
    }.getOrDefault(false)

    fun deleteIfInsideCaptureDirectory(candidate: File?, captureDir: File?): Boolean {
        if (candidate == null || captureDir == null) return false
        if (!isInsideCaptureDirectory(candidate, captureDir)) return false
        return runCatching { !candidate.exists() || candidate.delete() }.getOrDefault(false)
    }

    fun isValidCompanionVideo(
        file: File?,
        maxBytes: Long = AttachmentUploadLimits.MAX_LIVE_VIDEO_BYTES.toLong(),
    ): Boolean {
        if (file == null) return false
        val len = runCatching { if (file.isFile) file.length() else 0L }.getOrDefault(0L)
        return len in 1L..maxBytes
    }
}
