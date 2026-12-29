package com.mumbo.feature.channels.camera

import android.Manifest
import android.annotation.SuppressLint
import android.content.Context
import android.content.pm.PackageManager
import android.graphics.ImageFormat
import android.graphics.Matrix
import android.graphics.Rect
import android.graphics.RectF
import android.graphics.SurfaceTexture
import android.hardware.camera2.CameraAccessException
import android.hardware.camera2.CameraCaptureSession
import android.hardware.camera2.CameraCharacteristics
import android.hardware.camera2.CameraDevice
import android.hardware.camera2.CameraManager
import android.hardware.camera2.CaptureRequest
import android.hardware.camera2.TotalCaptureResult
import android.hardware.camera2.params.MeteringRectangle
import android.media.AudioFormat
import android.media.AudioRecord
import android.media.ImageReader
import android.media.MediaCodec
import android.media.MediaCodecInfo
import android.media.MediaFormat
import android.media.MediaMuxer
import android.media.MediaRecorder
import android.os.Build
import android.os.Handler
import android.os.HandlerThread
import android.os.Looper
import android.os.SystemClock
import android.util.Range
import android.util.Size
import android.view.Surface
import android.view.TextureView
import android.view.WindowManager
import androidx.annotation.RequiresApi
import androidx.core.content.ContextCompat
import com.mumbo.core.network.AttachmentUploadLimits
import java.io.File
import java.nio.ByteBuffer
import java.nio.file.Files
import java.nio.file.attribute.PosixFilePermission
import java.util.EnumSet
import java.util.UUID
import java.util.concurrent.atomic.AtomicBoolean
import java.util.concurrent.atomic.AtomicLong
import kotlin.math.abs

/**
 * Native Android `Camera2` + `MediaCodec` + `MediaMuxer` controller for still photos and
 * IDR-aligned Live Photo MP4 capture (`minSdk = 24`, zero third-party dependencies).
 *
 * Guarantees:
 * - Uses a single persistent serial [HandlerThread] until [destroy] so [release] and subsequent
 *   [start] calls execute strictly in FIFO order with zero cross-thread field races.
 * - Tags every open/close/callback/main-thread delivery with a monotonic [sessionEpoch] and
 *   cancels queued main callbacks in [release]/[destroy], deleting any un-delivered MP4 temp file.
 * - Serializes [AudioRecord] creation, start, and stop under [audioLock] (never blocking the main
 *   thread), re-verifying [VoiceCallAudioPolicy.shouldOpenAudioRecord] inside [audioLock] both
 *   before and after `startRecording()` (before committing `audioLoopActive`), and only starting
 *   audio when [videoEncoder] is active.
 * - Falls back gracefully to still-only capture on `LEGACY` cameras or encoder/muxer errors.
 * - Writes companion MP4 files strictly inside `cacheDir/camera-capture/` (`0700` dir / `0600` file).
 */
class Camera2LivePhotoController(
    context: Context,
    private val callbacks: Callbacks,
) {
    interface Callbacks {
        fun onHardwareProbed(
            hasBackCamera: Boolean,
            hasFrontCamera: Boolean,
            hasFlashUnit: Boolean,
            isLegacyHardware: Boolean,
            zoomRange: MobileCameraZoomRange,
            selectedLens: CameraLensFacing,
        )

        fun onLensCapabilitiesUpdated(
            hasFlashUnit: Boolean,
            isLegacyHardware: Boolean,
            zoomRange: MobileCameraZoomRange,
        )

        fun onEncoderFallback(reason: LivePhotoFallbackReason)
        fun onUnavailable(message: String?)
        fun onCameraError(message: String)
        fun onCaptureCompleted(draft: CapturedPhotoDraft)
        fun onCaptureFailed(message: String, tempPathToDelete: String?)
    }

    data class HardwareInventory(
        val backCameraId: String?,
        val frontCameraId: String?,
    ) {
        val hasBack: Boolean get() = backCameraId != null
        val hasFront: Boolean get() = frontCameraId != null
        val hasAny: Boolean get() = hasBack || hasFront
    }

    private val appContext = context.applicationContext
    private val mainHandler = Handler(Looper.getMainLooper())
    private val cameraManager: CameraManager? =
        runCatching { appContext.getSystemService(Context.CAMERA_SERVICE) as? CameraManager }.getOrNull()
    private val captureDir: File = CameraTempFilePolicy.resolveCaptureDirectory(appContext.cacheDir)
    private val ringBuffer = LivePhotoRingBuffer()

    private val threadLock = Any()
    private val audioLock = Any()
    private val mainCallbackLock = Any()

    private val sessionEpoch = AtomicLong(0L)
    private val released = AtomicBoolean(true)
    private val destroyed = AtomicBoolean(false)
    private val audioLoopActive = AtomicBoolean(false)
    private val captureInFlight = AtomicBoolean(false)

    // Guarded by mainCallbackLock; maps queued runnable to optional temp-file discard hook.
    private val pendingMainRunnables = LinkedHashMap<Runnable, (() -> Unit)?>()

    // Guarded by threadLock; kept alive across release()/start() until destroy().
    private var cameraThread: HandlerThread? = null
    private var cameraHandler: Handler? = null

    // Guarded by audioLock (blocking read/dequeue/join/release always run outside audioLock).
    private var audioThread: Thread? = null
    private var audioRecord: AudioRecord? = null
    private var audioEncoder: MediaCodec? = null
    private var audioOutputFormat: MediaFormat? = null

    // Accessed strictly on the serial cameraHandler thread (except volatile binding metadata).
    @Volatile
    private var boundTextureView: TextureView? = null
    @Volatile
    private var boundSurfaceTexture: SurfaceTexture? = null
    private var cameraDevice: CameraDevice? = null
    private var captureSession: CameraCaptureSession? = null
    private var activeSessionLiveEnabled: Boolean? = null
    private var captureSessionSeq: Long = 0L
    private var previewRequestBuilder: CaptureRequest.Builder? = null
    private var previewSurface: Surface? = null
    private var imageReader: ImageReader? = null

    private var videoEncoder: MediaCodec? = null
    private var videoInputSurface: Surface? = null
    @Volatile
    private var videoOutputFormat: MediaFormat? = null
    @Volatile
    private var latestVideoPtsUs: Long = 0L
    @Volatile
    private var latestVideoElapsedUs: Long = 0L
    @Volatile
    private var hasSeenVideoTimestamp: Boolean = false

    private var activeCameraId: String? = null
    private var activeCharacteristics: CameraCharacteristics? = null
    private var activeArraySize: Rect? = null
    private var sensorOrientationDegrees: Int = 90
    private var maxRegionsAf: Int = 0
    private var maxRegionsAe: Int = 0
    private var maxDigitalZoom: Float = 1f
    private var previewSize: Size = Size(1280, 720)
    private var videoSize: Size = Size(1280, 720)
    private var stillSize: Size = Size(1280, 720)
    private var inventory: HardwareInventory = HardwareInventory(null, null)

    @Volatile
    private var currentLens: CameraLensFacing = CameraLensFacing.BACK
    @Volatile
    private var currentFlashMode: CameraFlashMode = CameraFlashMode.AUTO
    @Volatile
    private var currentZoomRatio: Float = 1f
    @Volatile
    private var liveEnabled: Boolean = true
    @Volatile
    private var liveSupported: Boolean = true
    @Volatile
    private var isInVoiceCall: Boolean = false
    @Volatile
    private var hasMicPermission: Boolean = false
    @Volatile
    private var captureGeneration: Long = 0L

    private var pendingStillBytes: ByteArray? = null
    private var pendingTailComplete: Boolean = false
    private var pendingCaptureWantsLive: Boolean = false
    private var pendingCaptureOrientation: Int = 0
    private var pendingCaptureGeneration: Long = 0L
    private var pendingCaptureEpoch: Long = 0L
    private var tailTimeoutRunnable: Runnable? = null
    private var resetFocusRunnable: Runnable? = null

    fun probeHardware(): HardwareInventory {
        val inv = queryHardwareInventory(cameraManager)
        inventory = inv
        return inv
    }

    fun start(
        textureView: TextureView,
        preferredLens: CameraLensFacing,
        flashMode: CameraFlashMode,
        liveEnabled: Boolean,
        isInVoiceCall: Boolean,
        hasMicPermission: Boolean,
    ) {
        if (destroyed.get()) return
        val surfaceTexture = textureView.surfaceTexture ?: return
        val sameBinding = !released.get() &&
            boundTextureView === textureView &&
            boundSurfaceTexture === surfaceTexture
        if (sameBinding) {
            return
        }

        val epoch = sessionEpoch.incrementAndGet()
        released.set(false)
        cancelPendingMainCallbacks()
        boundTextureView = textureView
        boundSurfaceTexture = surfaceTexture
        currentFlashMode = flashMode
        this.liveEnabled = liveEnabled
        this.isInVoiceCall = isInVoiceCall
        this.hasMicPermission = hasMicPermission

        if (isInVoiceCall || !hasMicPermission || !liveEnabled) {
            audioLoopActive.set(false)
        }

        val handler = getOrCreateCameraHandler() ?: run {
            postToMainIfEpochCurrent(epoch) { callbacks.onCameraError("Unable to start camera thread.") }
            return
        }

        val inv = probeHardware()
        if (!inv.hasAny) {
            postToMainIfEpochCurrent(epoch) { callbacks.onUnavailable(null) }
            return
        }

        val chosenLens = when {
            preferredLens == CameraLensFacing.BACK && inv.hasBack -> CameraLensFacing.BACK
            preferredLens == CameraLensFacing.FRONT && inv.hasFront -> CameraLensFacing.FRONT
            inv.hasBack -> CameraLensFacing.BACK
            else -> CameraLensFacing.FRONT
        }
        currentLens = chosenLens

        val cameraId = if (chosenLens == CameraLensFacing.BACK) inv.backCameraId else inv.frontCameraId
        if (cameraId == null) {
            postToMainIfEpochCurrent(epoch) { callbacks.onUnavailable(null) }
            return
        }

        val characteristics = runCatching {
            cameraManager?.getCameraCharacteristics(cameraId)
        }.getOrNull()
        if (characteristics == null) {
            postToMainIfEpochCurrent(epoch) { callbacks.onUnavailable(null) }
            return
        }

        val hasFlash = characteristics.get(CameraCharacteristics.FLASH_INFO_AVAILABLE) == true
        val isLegacy = isLegacyHardware(characteristics)
        val zoomRange = readZoomRange(characteristics)
        liveSupported = !isLegacy

        postToMainIfEpochCurrent(epoch) {
            callbacks.onHardwareProbed(
                hasBackCamera = inv.hasBack,
                hasFrontCamera = inv.hasFront,
                hasFlashUnit = hasFlash,
                isLegacyHardware = isLegacy,
                zoomRange = zoomRange,
                selectedLens = chosenLens,
            )
        }

        handler.post {
            // Always clean up any previous session on this same serial handler first.
            closeCameraOnly()
            if (!isEpochActive(epoch)) return@post
            openCameraInternal(cameraId, characteristics, epoch)
        }
    }

    fun updateSettings(
        flashMode: CameraFlashMode,
        liveEnabled: Boolean,
        isInVoiceCall: Boolean,
        hasMicPermission: Boolean,
    ) {
        val voiceCallBecameActive = !this.isInVoiceCall && isInVoiceCall
        val micPermissionRevoked = this.hasMicPermission && !hasMicPermission
        val liveToggled = this.liveEnabled != liveEnabled
        this.currentFlashMode = flashMode
        this.liveEnabled = liveEnabled
        this.isInVoiceCall = isInVoiceCall
        this.hasMicPermission = hasMicPermission

        // Immediately signal any running audio loop to exit without blocking the main thread.
        if (voiceCallBecameActive || micPermissionRevoked || !liveEnabled || isInVoiceCall) {
            audioLoopActive.set(false)
        }

        val epoch = sessionEpoch.get()
        if (released.get() || destroyed.get()) return
        val handler = getExistingCameraHandler() ?: return
        handler.post {
            if (voiceCallBecameActive || micPermissionRevoked || !liveEnabled || isInVoiceCall) {
                stopAudioCapture()
            }
            if (!isEpochActive(epoch)) return@post
            val desiredLive = this.liveEnabled
            val latestInVoiceCall = this.isInVoiceCall
            val latestHasMicPermission = this.hasMicPermission
            val shouldRebuild = (liveToggled || activeSessionLiveEnabled != null) &&
                CameraSessionPolicy.shouldRebuildCaptureSession(
                    activeSessionLiveEnabled = activeSessionLiveEnabled,
                    desiredLiveEnabled = desiredLive,
                    liveSupported = liveSupported,
                    hasCameraDevice = cameraDevice != null,
                    captureInFlight = captureInFlight.get(),
                )
            if (shouldRebuild) {
                if (!desiredLive) {
                    stopAudioCapture()
                    stopVideoEncoder()
                    ringBuffer.clear()
                }
                createCaptureSessionInternal(epoch)
            } else {
                if (videoEncoder != null &&
                    desiredLive &&
                    liveSupported &&
                    !latestInVoiceCall &&
                    latestHasMicPermission &&
                    !hasActiveAudioCapture()
                ) {
                    startAudioCaptureIfAllowed(epoch)
                }
                applyRepeatingRequestSettings()
            }
        }
    }

    fun setZoomRatio(zoomRatio: Float) {
        val epoch = sessionEpoch.get()
        val characteristics = activeCharacteristics
        val range = if (characteristics != null) readZoomRange(characteristics) else MobileCameraZoomRange()
        val clamped = MobileCameraGeometry.clampZoomRatio(
            raw = zoomRatio,
            minZoom = range.minZoom,
            maxZoom = range.maxZoom,
        )
        currentZoomRatio = clamped
        getExistingCameraHandler()?.post {
            if (!isEpochActive(epoch)) return@post
            applyRepeatingRequestSettings()
        }
    }

    fun switchLens(targetLens: CameraLensFacing) {
        if (released.get() || destroyed.get()) return
        val inv = inventory
        val targetId = when (targetLens) {
            CameraLensFacing.BACK -> inv.backCameraId
            CameraLensFacing.FRONT -> inv.frontCameraId
        } ?: return
        val epoch = sessionEpoch.incrementAndGet()
        cancelPendingMainCallbacks()
        currentLens = targetLens
        currentZoomRatio = 1f
        val handler = getExistingCameraHandler() ?: return
        handler.post {
            closeCameraOnly()
            if (!isEpochActive(epoch)) return@post
            val chars = runCatching { cameraManager?.getCameraCharacteristics(targetId) }.getOrNull()
            if (chars == null) {
                postToMainIfEpochCurrent(epoch) { callbacks.onUnavailable(null) }
                return@post
            }
            val hasFlash = chars.get(CameraCharacteristics.FLASH_INFO_AVAILABLE) == true
            val isLegacy = isLegacyHardware(chars)
            val zoomRange = readZoomRange(chars)
            liveSupported = !isLegacy
            postToMainIfEpochCurrent(epoch) {
                callbacks.onLensCapabilitiesUpdated(
                    hasFlashUnit = hasFlash,
                    isLegacyHardware = isLegacy,
                    zoomRange = zoomRange,
                )
            }
            openCameraInternal(targetId, chars, epoch)
        }
    }

    fun updatePreviewTransform() {
        val epoch = sessionEpoch.get()
        val tv = boundTextureView ?: return
        if (!tv.isAvailable) return
        val surfaceRotation = getDisplayRotation(appContext)
        val viewW = tv.width
        val viewH = tv.height
        val bufW = previewSize.width
        val bufH = previewSize.height
        if (viewW <= 0 || viewH <= 0 || bufW <= 0 || bufH <= 0) return

        postToMainIfEpochCurrent(epoch) {
            if (boundTextureView !== tv || !tv.isAvailable) return@postToMainIfEpochCurrent
            val matrix = Matrix()
            val viewRect = RectF(0f, 0f, viewW.toFloat(), viewH.toFloat())
            val centerX = viewRect.centerX()
            val centerY = viewRect.centerY()
            if (surfaceRotation == Surface.ROTATION_90 || surfaceRotation == Surface.ROTATION_270) {
                val bufferRect = RectF(0f, 0f, bufH.toFloat(), bufW.toFloat())
                bufferRect.offset(centerX - bufferRect.centerX(), centerY - bufferRect.centerY())
                matrix.setRectToRect(viewRect, bufferRect, Matrix.ScaleToFit.FILL)
                val scale = maxOf(
                    viewH.toFloat() / bufH.toFloat(),
                    viewW.toFloat() / bufW.toFloat(),
                )
                matrix.postScale(scale, scale, centerX, centerY)
                matrix.postRotate((90 * (surfaceRotation - 2)).toFloat(), centerX, centerY)
            } else {
                val transform = MobileCameraGeometry.computeTextureViewTransform(
                    viewWidth = viewW,
                    viewHeight = viewH,
                    bufferWidth = bufW,
                    bufferHeight = bufH,
                    displayRotationDegrees = MobileCameraGeometry.surfaceRotationToDegrees(surfaceRotation),
                    sensorOrientationDegrees = sensorOrientationDegrees,
                    lensFacing = currentLens,
                )
                matrix.postScale(transform.scaleX, transform.scaleY, centerX, centerY)
                if (surfaceRotation == Surface.ROTATION_180) {
                    matrix.postRotate(180f, centerX, centerY)
                }
            }
            tv.setTransform(matrix)
        }
    }

    fun triggerFocusAndMetering(normalizedX: Float, normalizedY: Float) {
        val epoch = sessionEpoch.get()
        val handler = getExistingCameraHandler() ?: return
        val rect = activeArraySize ?: return
        if (maxRegionsAf <= 0 && maxRegionsAe <= 0) return
        handler.post {
            if (!isEpochActive(epoch)) return@post
            val session = captureSession ?: return@post
            val builder = previewRequestBuilder ?: return@post
            val clampedX = normalizedX.coerceIn(0f, 1f)
            val clampedY = normalizedY.coerceIn(0f, 1f)
            val regionSize = (minOf(rect.width(), rect.height()) * 0.14f).toInt().coerceAtLeast(32)
            val centerX = rect.left + (clampedX * rect.width()).toInt()
            val centerY = rect.top + (clampedY * rect.height()).toInt()
            val left = (centerX - regionSize / 2).coerceIn(rect.left, (rect.right - regionSize).coerceAtLeast(rect.left))
            val top = (centerY - regionSize / 2).coerceIn(rect.top, (rect.bottom - regionSize).coerceAtLeast(rect.top))
            val meteringRect = MeteringRectangle(
                left,
                top,
                regionSize.coerceAtMost(rect.right - left),
                regionSize.coerceAtMost(rect.bottom - top),
                MeteringRectangle.METERING_WEIGHT_MAX,
            )
            runCatching {
                if (maxRegionsAf > 0) {
                    builder.set(CaptureRequest.CONTROL_AF_REGIONS, arrayOf(meteringRect))
                }
                if (maxRegionsAe > 0) {
                    builder.set(CaptureRequest.CONTROL_AE_REGIONS, arrayOf(meteringRect))
                }
                builder.set(CaptureRequest.CONTROL_AF_MODE, CaptureRequest.CONTROL_AF_MODE_AUTO)
                builder.set(CaptureRequest.CONTROL_AF_TRIGGER, CaptureRequest.CONTROL_AF_TRIGGER_START)
                session.capture(builder.build(), null, handler)
                builder.set(CaptureRequest.CONTROL_AF_TRIGGER, CaptureRequest.CONTROL_AF_TRIGGER_IDLE)
                session.setRepeatingRequest(builder.build(), null, handler)
            }

            resetFocusRunnable?.let { handler.removeCallbacks(it) }
            val reset = Runnable {
                if (!isEpochActive(epoch)) return@Runnable
                runCatching {
                    val activeSession = captureSession ?: return@Runnable
                    val activeBuilder = previewRequestBuilder ?: return@Runnable
                    activeBuilder.set(
                        CaptureRequest.CONTROL_AF_MODE,
                        CaptureRequest.CONTROL_AF_MODE_CONTINUOUS_PICTURE,
                    )
                    activeBuilder.set(CaptureRequest.CONTROL_AF_TRIGGER, CaptureRequest.CONTROL_AF_TRIGGER_IDLE)
                    activeSession.setRepeatingRequest(activeBuilder.build(), null, handler)
                }
            }
            resetFocusRunnable = reset
            handler.postDelayed(reset, 1_500L)
        }
    }

    fun capturePhoto(wantsLivePhoto: Boolean) {
        val epoch = sessionEpoch.get()
        if (!isEpochActive(epoch)) {
            callbacks.onCaptureFailed("Camera is not ready.", null)
            return
        }
        val handler = getExistingCameraHandler() ?: run {
            postToMainIfEpochCurrent(epoch) { callbacks.onCaptureFailed("Camera is not ready.", null) }
            return
        }
        if (!captureInFlight.compareAndSet(false, true)) return
        handler.post {
            if (!isEpochActive(epoch)) {
                captureInFlight.set(false)
                return@post
            }
            val device = cameraDevice
            val session = captureSession
            val reader = imageReader
            if (device == null || session == null || reader == null) {
                captureInFlight.set(false)
                postToMainIfEpochCurrent(epoch) { callbacks.onCaptureFailed("Camera is not ready.", null) }
                return@post
            }

            val effectiveWantsLive = wantsLivePhoto &&
                liveSupported &&
                videoEncoder != null &&
                videoOutputFormat != null
            val displayDegrees = MobileCameraGeometry.surfaceRotationToDegrees(getDisplayRotation(appContext))
            val jpegOrientation = MobileCameraGeometry.computeCaptureJpegOrientationDegrees(
                displayRotationDegrees = displayDegrees,
                sensorOrientationDegrees = sensorOrientationDegrees,
                lensFacing = currentLens,
            )

            captureGeneration += 1L
            val gen = captureGeneration
            pendingCaptureGeneration = gen
            pendingCaptureEpoch = epoch
            pendingStillBytes = null
            pendingTailComplete = !effectiveWantsLive
            pendingCaptureWantsLive = effectiveWantsLive
            pendingCaptureOrientation = jpegOrientation

            if (effectiveWantsLive) {
                ringBuffer.beginTailCapture(ringBuffer.latestVideoPtsUs())
                tailTimeoutRunnable?.let { handler.removeCallbacks(it) }
                val tailRunnable = Runnable {
                    if (!isEpochActive(epoch) || pendingCaptureGeneration != gen) return@Runnable
                    pendingTailComplete = true
                    tryFinalizeCaptureLocked(gen, epoch)
                }
                tailTimeoutRunnable = tailRunnable
                handler.postDelayed(tailRunnable, MobileCameraTokens.LIVE_PHOTO_POST_SHUTTER_WINDOW_MS)
            }

            val captureOk = runCatching {
                val requestBuilder = device.createCaptureRequest(CameraDevice.TEMPLATE_STILL_CAPTURE)
                requestBuilder.addTarget(reader.surface)
                requestBuilder.set(CaptureRequest.CONTROL_AF_MODE, CaptureRequest.CONTROL_AF_MODE_CONTINUOUS_PICTURE)
                requestBuilder.set(CaptureRequest.JPEG_ORIENTATION, jpegOrientation)
                applyFlashSettings(requestBuilder)
                applyZoomSettings(requestBuilder)
                session.capture(
                    requestBuilder.build(),
                    object : CameraCaptureSession.CaptureCallback() {
                        override fun onCaptureCompleted(
                            session: CameraCaptureSession,
                            request: CaptureRequest,
                            result: TotalCaptureResult,
                        ) = Unit
                    },
                    handler,
                )
                true
            }.getOrDefault(false)

            if (!captureOk) {
                cancelPendingCapture(gen)
                postToMainIfEpochCurrent(epoch) { callbacks.onCaptureFailed("Unable to capture photo.", null) }
            }
        }
    }

    fun deleteTempFile(path: String?) {
        if (path.isNullOrBlank()) return
        CameraTempFilePolicy.deleteIfInsideCaptureDirectory(File(path), captureDir)
    }

    /**
     * Releases the active camera/encoder/audio session while keeping the serial [HandlerThread]
     * alive so an immediate [start] (`ON_PAUSE -> ON_RESUME` or `Review -> Retake`) executes
     * strictly after teardown completes.
     */
    fun release() {
        sessionEpoch.incrementAndGet()
        released.set(true)
        audioLoopActive.set(false)
        captureInFlight.set(false)
        boundTextureView = null
        boundSurfaceTexture = null
        cancelPendingMainCallbacks()

        val handler = getExistingCameraHandler()
        if (handler != null) {
            handler.post {
                tailTimeoutRunnable?.let { handler.removeCallbacks(it) }
                resetFocusRunnable?.let { handler.removeCallbacks(it) }
                tailTimeoutRunnable = null
                resetFocusRunnable = null
                closeCameraOnly()
            }
        } else {
            stopAudioCapture()
        }
    }

    /**
     * Terminal shutdown when the camera overlay leaves composition. Releases all resources and
     * quits the serial [HandlerThread].
     */
    fun destroy() {
        if (destroyed.getAndSet(true)) return
        sessionEpoch.incrementAndGet()
        released.set(true)
        audioLoopActive.set(false)
        captureInFlight.set(false)
        boundTextureView = null
        boundSurfaceTexture = null
        cancelPendingMainCallbacks()

        val oldHandler: Handler?
        val oldThread: HandlerThread?
        synchronized(threadLock) {
            oldHandler = cameraHandler
            oldThread = cameraThread
            cameraHandler = null
            cameraThread = null
        }
        if (oldHandler != null) {
            oldHandler.post {
                tailTimeoutRunnable?.let { oldHandler.removeCallbacks(it) }
                resetFocusRunnable?.let { oldHandler.removeCallbacks(it) }
                tailTimeoutRunnable = null
                resetFocusRunnable = null
                closeCameraOnly()
                runCatching { oldThread?.quitSafely() }
            }
        } else {
            stopAudioCapture()
            runCatching { oldThread?.quitSafely() }
        }
    }

    private fun isEpochActive(epoch: Long): Boolean =
        !destroyed.get() && !released.get() && sessionEpoch.get() == epoch

    private fun postToMainIfEpochCurrent(
        epoch: Long,
        onDiscarded: (() -> Unit)? = null,
        action: () -> Unit,
    ) {
        val runnable = object : Runnable {
            override fun run() {
                synchronized(mainCallbackLock) {
                    pendingMainRunnables.remove(this)
                }
                if (!isEpochActive(epoch)) {
                    onDiscarded?.invoke()
                    return
                }
                action()
            }
        }
        val accepted = synchronized(mainCallbackLock) {
            if (!isEpochActive(epoch)) {
                false
            } else {
                pendingMainRunnables[runnable] = onDiscarded
                true
            }
        }
        if (!accepted) {
            onDiscarded?.invoke()
            return
        }
        mainHandler.post(runnable)
    }

    private fun cancelPendingMainCallbacks() {
        val drained: List<Pair<Runnable, (() -> Unit)?>> = synchronized(mainCallbackLock) {
            val copy = pendingMainRunnables.entries.map { it.key to it.value }
            pendingMainRunnables.clear()
            copy
        }
        for ((runnable, onDiscarded) in drained) {
            mainHandler.removeCallbacks(runnable)
            onDiscarded?.invoke()
        }
    }

    @SuppressLint("MissingPermission")
    private fun openCameraInternal(
        cameraId: String,
        characteristics: CameraCharacteristics,
        epoch: Long,
    ) {
        if (!isEpochActive(epoch)) return
        val manager = cameraManager ?: run {
            postToMainIfEpochCurrent(epoch) { callbacks.onUnavailable(null) }
            return
        }
        if (ContextCompat.checkSelfPermission(appContext, Manifest.permission.CAMERA) !=
            PackageManager.PERMISSION_GRANTED
        ) {
            postToMainIfEpochCurrent(epoch) { callbacks.onCameraError("Camera permission required.") }
            return
        }

        val handler = getExistingCameraHandler() ?: return
        activeCameraId = cameraId
        activeCharacteristics = characteristics
        activeArraySize = characteristics.get(CameraCharacteristics.SENSOR_INFO_ACTIVE_ARRAY_SIZE)
        sensorOrientationDegrees = characteristics.get(CameraCharacteristics.SENSOR_ORIENTATION) ?: 90
        maxRegionsAf = characteristics.get(CameraCharacteristics.CONTROL_MAX_REGIONS_AF) ?: 0
        maxRegionsAe = characteristics.get(CameraCharacteristics.CONTROL_MAX_REGIONS_AE) ?: 0
        maxDigitalZoom = (characteristics.get(CameraCharacteristics.SCALER_AVAILABLE_MAX_DIGITAL_ZOOM) ?: 1f)
            .coerceAtLeast(1f)

        val streamMap = characteristics.get(CameraCharacteristics.SCALER_STREAM_CONFIGURATION_MAP)
        previewSize = choosePreferredSize(streamMap?.getOutputSizes(SurfaceTexture::class.java), 1280, 720)
        videoSize = chooseVideoSize(streamMap?.getOutputSizes(MediaCodec::class.java))
        stillSize = choosePreferredSize(streamMap?.getOutputSizes(ImageFormat.JPEG), 2048, 1536)

        runCatching {
            manager.openCamera(
                cameraId,
                object : CameraDevice.StateCallback() {
                    override fun onOpened(camera: CameraDevice) {
                        if (!isEpochActive(epoch)) {
                            runCatching { camera.close() }
                            return
                        }
                        cameraDevice = camera
                        createCaptureSessionInternal(epoch)
                    }

                    override fun onDisconnected(camera: CameraDevice) {
                        runCatching { camera.close() }
                        if (isEpochActive(epoch) && cameraDevice === camera) {
                            cameraDevice = null
                            activeSessionLiveEnabled = null
                        }
                    }

                    override fun onError(camera: CameraDevice, error: Int) {
                        runCatching { camera.close() }
                        if (isEpochActive(epoch) && cameraDevice === camera) {
                            cameraDevice = null
                            activeSessionLiveEnabled = null
                            postToMainIfEpochCurrent(epoch) {
                                callbacks.onCameraError("Camera device error ($error).")
                            }
                        }
                    }
                },
                handler,
            )
        }.onFailure { err ->
            if (err is CameraAccessException || err is SecurityException || err is IllegalArgumentException) {
                postToMainIfEpochCurrent(epoch) { callbacks.onUnavailable(err.message) }
            } else {
                postToMainIfEpochCurrent(epoch) { callbacks.onCameraError(err.message ?: "Unable to open camera.") }
            }
        }
    }

    @Suppress("DEPRECATION")
    private fun createCaptureSessionInternal(epoch: Long) {
        if (!isEpochActive(epoch)) return
        val device = cameraDevice ?: return
        val tv = boundTextureView ?: return
        val surfaceTexture = boundSurfaceTexture ?: tv.surfaceTexture ?: return
        val handler = getExistingCameraHandler() ?: return

        closeSessionOnly()
        val sessionSeq = captureSessionSeq

        surfaceTexture.setDefaultBufferSize(previewSize.width, previewSize.height)
        val preview = runCatching { Surface(surfaceTexture) }.getOrNull() ?: return
        previewSurface = preview

        val reader = ImageReader.newInstance(stillSize.width, stillSize.height, ImageFormat.JPEG, 2)
        reader.setOnImageAvailableListener({ r ->
            val image = runCatching { r.acquireLatestImage() }.getOrNull() ?: return@setOnImageAvailableListener
            val bytes = try {
                val buffer = image.planes.firstOrNull()?.buffer ?: return@setOnImageAvailableListener
                ByteArray(buffer.remaining()).also { buffer.get(it) }
            } finally {
                runCatching { image.close() }
            }
            if (isEpochActive(epoch) && pendingCaptureGeneration != 0L && pendingCaptureEpoch == epoch) {
                pendingStillBytes = bytes
                tryFinalizeCaptureLocked(pendingCaptureGeneration, epoch)
            }
        }, handler)
        imageReader = reader

        val surfaces = mutableListOf(preview, reader.surface)
        var configuredLiveEnabled = false

        if (liveSupported && liveEnabled) {
            val encoderSurface = startVideoEncoder(videoSize, handler, epoch)
            if (encoderSurface != null) {
                surfaces.add(encoderSurface)
                configuredLiveEnabled = true
                startAudioCaptureIfAllowed(epoch)
            } else {
                liveSupported = false
                postToMainIfEpochCurrent(epoch) {
                    callbacks.onEncoderFallback(LivePhotoFallbackReason.ENCODER_UNAVAILABLE)
                }
            }
        }

        updatePreviewTransform()

        runCatching {
            device.createCaptureSession(
                surfaces,
                object : CameraCaptureSession.StateCallback() {
                    override fun onConfigured(session: CameraCaptureSession) {
                        if (!isEpochActive(epoch) ||
                            cameraDevice !== device ||
                            sessionSeq != captureSessionSeq
                        ) {
                            runCatching { session.close() }
                            return
                        }
                        captureSession = session
                        activeSessionLiveEnabled = configuredLiveEnabled
                        runCatching {
                            val builder = device.createCaptureRequest(CameraDevice.TEMPLATE_PREVIEW)
                            builder.addTarget(preview)
                            videoInputSurface?.let { encSurface ->
                                if (configuredLiveEnabled && liveSupported) {
                                    builder.addTarget(encSurface)
                                }
                            }
                            builder.set(
                                CaptureRequest.CONTROL_AF_MODE,
                                CaptureRequest.CONTROL_AF_MODE_CONTINUOUS_PICTURE,
                            )
                            applyFlashSettings(builder)
                            applyZoomSettings(builder)
                            previewRequestBuilder = builder
                            session.setRepeatingRequest(builder.build(), null, handler)
                        }.onFailure { err ->
                            activeSessionLiveEnabled = null
                            postToMainIfEpochCurrent(epoch) {
                                callbacks.onCameraError(err.message ?: "Failed to start camera preview.")
                            }
                        }
                    }

                    override fun onConfigureFailed(session: CameraCaptureSession) {
                        if (!isEpochActive(epoch) || sessionSeq != captureSessionSeq) return
                        activeSessionLiveEnabled = null
                        if (videoInputSurface != null && liveSupported) {
                            // Graceful fallback: disable Live encoder surface and retry still-only session.
                            stopAudioCapture()
                            stopVideoEncoder()
                            ringBuffer.clear()
                            liveSupported = false
                            postToMainIfEpochCurrent(epoch) {
                                callbacks.onEncoderFallback(LivePhotoFallbackReason.ENCODER_ERROR)
                            }
                            createCaptureSessionInternal(epoch)
                        } else {
                            postToMainIfEpochCurrent(epoch) {
                                callbacks.onCameraError("Unable to configure camera preview.")
                            }
                        }
                    }
                },
                handler,
            )
            activeSessionLiveEnabled = configuredLiveEnabled
        }.onFailure { err ->
            activeSessionLiveEnabled = null
            postToMainIfEpochCurrent(epoch) {
                callbacks.onCameraError(err.message ?: "Unable to configure camera session.")
            }
        }
    }

    private fun startVideoEncoder(size: Size, handler: Handler, epoch: Long): Surface? {
        stopVideoEncoder()
        ringBuffer.clear()
        videoOutputFormat = null
        hasSeenVideoTimestamp = false

        var codec: MediaCodec? = null
        var surface: Surface? = null
        return runCatching {
            val encoder = MediaCodec.createEncoderByType(MediaFormat.MIMETYPE_VIDEO_AVC)
            codec = encoder
            val format = MediaFormat.createVideoFormat(
                MediaFormat.MIMETYPE_VIDEO_AVC,
                size.width,
                size.height,
            ).apply {
                setInteger(
                    MediaFormat.KEY_COLOR_FORMAT,
                    MediaCodecInfo.CodecCapabilities.COLOR_FormatSurface,
                )
                setInteger(MediaFormat.KEY_BIT_RATE, 4_000_000)
                setInteger(MediaFormat.KEY_FRAME_RATE, 30)
                // Always use setInteger for API 24 compatibility (setFloat requires API 25+).
                setInteger(MediaFormat.KEY_I_FRAME_INTERVAL, 1)
            }
            encoder.setCallback(
                object : MediaCodec.Callback() {
                    override fun onInputBufferAvailable(codec: MediaCodec, index: Int) = Unit

                    override fun onOutputBufferAvailable(
                        codec: MediaCodec,
                        index: Int,
                        info: MediaCodec.BufferInfo,
                    ) {
                        try {
                            if (!isEpochActive(epoch) || codec !== videoEncoder) {
                                return
                            }
                            val buffer = codec.getOutputBuffer(index) ?: return
                            val isConfig = (info.flags and MediaCodec.BUFFER_FLAG_CODEC_CONFIG) != 0
                            if (!isConfig && info.size > 0) {
                                buffer.position(info.offset)
                                buffer.limit(info.offset + info.size)
                                val sampleBytes = ByteArray(info.size)
                                buffer.get(sampleBytes)
                                val isKey = (info.flags and MediaCodec.BUFFER_FLAG_KEY_FRAME) != 0
                                val ptsUs = info.presentationTimeUs.coerceAtLeast(0L)
                                latestVideoPtsUs = ptsUs
                                latestVideoElapsedUs = SystemClock.elapsedRealtimeNanos() / 1_000L
                                hasSeenVideoTimestamp = true
                                ringBuffer.appendVideo(
                                    EncodedVideoSample(
                                        data = sampleBytes,
                                        presentationTimeUs = ptsUs,
                                        isKeyFrame = isKey,
                                    ),
                                )
                            }
                        } catch (_: Throwable) {
                            handleRuntimeEncoderFailure(epoch)
                        } finally {
                            runCatching { codec.releaseOutputBuffer(index, false) }
                        }
                    }

                    override fun onError(codec: MediaCodec, e: MediaCodec.CodecException) {
                        if (isEpochActive(epoch) && codec === videoEncoder) {
                            handleRuntimeEncoderFailure(epoch)
                        }
                    }

                    override fun onOutputFormatChanged(codec: MediaCodec, format: MediaFormat) {
                        if (isEpochActive(epoch) && codec === videoEncoder) {
                            videoOutputFormat = format
                        }
                    }
                },
                handler,
            )
            encoder.configure(format, null, null, MediaCodec.CONFIGURE_FLAG_ENCODE)
            val inputSurface = encoder.createInputSurface()
            surface = inputSurface
            encoder.start()
            videoEncoder = encoder
            videoInputSurface = inputSurface
            inputSurface
        }.onFailure {
            runCatching { surface?.release() }
            runCatching { codec?.release() }
            stopVideoEncoder()
        }.getOrNull()
    }

    private fun handleRuntimeEncoderFailure(epoch: Long) {
        if (!liveSupported || !isEpochActive(epoch)) return
        liveSupported = false
        stopAudioCapture()
        stopVideoEncoder()
        ringBuffer.clear()
        postToMainIfEpochCurrent(epoch) {
            callbacks.onEncoderFallback(LivePhotoFallbackReason.ENCODER_ERROR)
        }
    }

    private fun hasActiveAudioCapture(): Boolean = synchronized(audioLock) {
        audioRecord != null || audioLoopActive.get()
    }

    @SuppressLint("MissingPermission")
    private fun startAudioCaptureIfAllowed(epoch: Long) {
        if (!isEpochActive(epoch) || videoEncoder == null) return
        if (!VoiceCallAudioPolicy.shouldOpenAudioRecord(
                isInVoiceCall = isInVoiceCall,
                hasRecordAudioPermission = hasMicPermission,
                isLivePhotoEnabled = liveEnabled && liveSupported,
            )
        ) {
            return
        }
        if (ContextCompat.checkSelfPermission(appContext, Manifest.permission.RECORD_AUDIO) !=
            PackageManager.PERMISSION_GRANTED
        ) {
            return
        }
        if (hasActiveAudioCapture()) return

        val sampleRate = 44_100
        val minBuf = AudioRecord.getMinBufferSize(
            sampleRate,
            AudioFormat.CHANNEL_IN_MONO,
            AudioFormat.ENCODING_PCM_16BIT,
        )
        if (minBuf <= 0) return
        val bufferSize = (minBuf * 2).coerceAtLeast(4096)

        val record = runCatching {
            AudioRecord(
                MediaRecorder.AudioSource.MIC,
                sampleRate,
                AudioFormat.CHANNEL_IN_MONO,
                AudioFormat.ENCODING_PCM_16BIT,
                bufferSize,
            )
        }.getOrNull() ?: return

        if (record.state != AudioRecord.STATE_INITIALIZED) {
            runCatching { record.release() }
            return
        }

        var createdCodec: MediaCodec? = null
        val codec = runCatching {
            val encoder = MediaCodec.createEncoderByType(MediaFormat.MIMETYPE_AUDIO_AAC)
            createdCodec = encoder
            val fmt = MediaFormat.createAudioFormat(MediaFormat.MIMETYPE_AUDIO_AAC, sampleRate, 1).apply {
                setInteger(
                    MediaFormat.KEY_AAC_PROFILE,
                    MediaCodecInfo.CodecProfileLevel.AACObjectLC,
                )
                setInteger(MediaFormat.KEY_BIT_RATE, 64_000)
                setInteger(MediaFormat.KEY_MAX_INPUT_SIZE, bufferSize)
            }
            encoder.configure(fmt, null, null, MediaCodec.CONFIGURE_FLAG_ENCODE)
            encoder.start()
            encoder
        }.onFailure {
            runCatching { createdCodec?.release() }
        }.getOrNull()

        if (codec == null) {
            runCatching { record.release() }
            return
        }

        val startedThread: Thread? = synchronized(audioLock) {
            // Re-verify VoIP and epoch strictly inside audioLock before and after startRecording().
            val allowedNow = CameraSessionPolicy.shouldCommitAudioCapture(
                isEpochActive = isEpochActive(epoch),
                hasVideoEncoder = videoEncoder != null,
                hasExistingAudioRecord = audioRecord != null,
                isAudioLoopActive = audioLoopActive.get(),
                didStartRecording = true,
                isInVoiceCall = isInVoiceCall,
                hasRecordAudioPermission = hasMicPermission,
                isLivePhotoEnabled = liveEnabled,
                isLivePhotoSupported = liveSupported,
            )
            if (!allowedNow) {
                null
            } else {
                val started = runCatching {
                    record.startRecording()
                    true
                }.getOrDefault(false)
                val commitAllowed = CameraSessionPolicy.shouldCommitAudioCapture(
                    isEpochActive = isEpochActive(epoch),
                    hasVideoEncoder = videoEncoder != null,
                    hasExistingAudioRecord = audioRecord != null,
                    isAudioLoopActive = audioLoopActive.get(),
                    didStartRecording = started,
                    isInVoiceCall = isInVoiceCall,
                    hasRecordAudioPermission = hasMicPermission,
                    isLivePhotoEnabled = liveEnabled,
                    isLivePhotoSupported = liveSupported,
                )
                if (!commitAllowed) {
                    null
                } else {
                    audioRecord = record
                    audioEncoder = codec
                    audioOutputFormat = null
                    audioLoopActive.set(true)
                    Thread({
                        val pcm = ByteArray(bufferSize)
                        val info = MediaCodec.BufferInfo()
                        while (audioLoopActive.get() && isEpochActive(epoch) && !isInVoiceCall) {
                            val read = runCatching { record.read(pcm, 0, pcm.size) }.getOrDefault(-1)
                            if (read <= 0) continue
                            if (!audioLoopActive.get() || !isEpochActive(epoch) || isInVoiceCall) break
                            val nowElapsedUs = SystemClock.elapsedRealtimeNanos() / 1_000L
                            val ptsUs = if (hasSeenVideoTimestamp) {
                                (latestVideoPtsUs + (nowElapsedUs - latestVideoElapsedUs)).coerceAtLeast(0L)
                            } else {
                                continue
                            }
                            val inIdx = runCatching { codec.dequeueInputBuffer(10_000L) }.getOrDefault(-1)
                            if (inIdx >= 0) {
                                val inBuf = runCatching { codec.getInputBuffer(inIdx) }.getOrNull()
                                if (inBuf != null) {
                                    inBuf.clear()
                                    val toCopy = read.coerceAtMost(inBuf.remaining())
                                    inBuf.put(pcm, 0, toCopy)
                                    runCatching { codec.queueInputBuffer(inIdx, 0, toCopy, ptsUs, 0) }
                                }
                            }
                            drainAudioEncoder(codec, info, epoch)
                        }
                    }, "mumbo-camera-audio").also { t ->
                        audioThread = t
                    }
                }
            }
        }

        if (startedThread == null) {
            runCatching { record.stop() }
            runCatching { record.release() }
            runCatching { codec.stop() }
            runCatching { codec.release() }
            return
        }
        startedThread.start()
    }

    private fun drainAudioEncoder(codec: MediaCodec, info: MediaCodec.BufferInfo, epoch: Long) {
        while (audioLoopActive.get() && isEpochActive(epoch) && !isInVoiceCall) {
            val outIdx = runCatching { codec.dequeueOutputBuffer(info, 0L) }.getOrDefault(-1)
            when {
                outIdx == MediaCodec.INFO_OUTPUT_FORMAT_CHANGED -> {
                    val fmt = runCatching { codec.outputFormat }.getOrNull()
                    synchronized(audioLock) {
                        if (audioEncoder === codec && audioLoopActive.get() && isEpochActive(epoch)) {
                            audioOutputFormat = fmt
                        }
                    }
                }
                outIdx >= 0 -> {
                    try {
                        val outBuf = codec.getOutputBuffer(outIdx)
                        val isConfig = (info.flags and MediaCodec.BUFFER_FLAG_CODEC_CONFIG) != 0
                        if (outBuf != null && !isConfig && info.size > 0) {
                            outBuf.position(info.offset)
                            outBuf.limit(info.offset + info.size)
                            val sampleBytes = ByteArray(info.size)
                            outBuf.get(sampleBytes)
                            ringBuffer.appendAudio(
                                EncodedAudioSample(
                                    data = sampleBytes,
                                    presentationTimeUs = info.presentationTimeUs.coerceAtLeast(0L),
                                    flags = info.flags,
                                ),
                            )
                        }
                    } finally {
                        runCatching { codec.releaseOutputBuffer(outIdx, false) }
                    }
                }
                else -> break
            }
        }
    }

    private fun tryFinalizeCaptureLocked(gen: Long, epoch: Long) {
        if (pendingCaptureGeneration != gen || pendingCaptureEpoch != epoch) return
        val stillBytes = pendingStillBytes ?: return
        if (!pendingTailComplete) return

        pendingCaptureGeneration = 0L
        pendingCaptureEpoch = 0L
        pendingStillBytes = null
        tailTimeoutRunnable?.let { getExistingCameraHandler()?.removeCallbacks(it) }
        tailTimeoutRunnable = null

        val wantsLive = pendingCaptureWantsLive
        val orientation = pendingCaptureOrientation
        captureInFlight.set(false)

        if (!isEpochActive(epoch)) {
            return
        }

        val filename = "IMG_${System.currentTimeMillis()}.jpg"
        val liveFile = if (wantsLive) {
            val snapshot = ringBuffer.endTailAndSnapshot()
            val vFmt = videoOutputFormat
            val aFmt = synchronized(audioLock) { audioOutputFormat }
            if (snapshot.isMuxable && vFmt != null) {
                muxSnapshotToMp4(
                    snapshot = snapshot,
                    videoFormat = vFmt,
                    audioFormat = aFmt,
                    orientationDegrees = orientation,
                )
            } else {
                null
            }
        } else {
            null
        }

        if (!isEpochActive(epoch)) {
            CameraTempFilePolicy.deleteIfInsideCaptureDirectory(liveFile, captureDir)
            return
        }

        val draft = CapturedPhotoDraft(
            stillBytes = stillBytes,
            displayName = filename,
            mimeType = "image/jpeg",
            liveVideoTempPath = liveFile?.absolutePath,
            isLivePhoto = liveFile != null,
        )
        postToMainIfEpochCurrent(
            epoch = epoch,
            onDiscarded = {
                CameraTempFilePolicy.deleteIfInsideCaptureDirectory(liveFile, captureDir)
            },
        ) {
            callbacks.onCaptureCompleted(draft)
        }
    }

    private fun cancelPendingCapture(gen: Long) {
        if (gen != 0L && pendingCaptureGeneration == gen) {
            pendingCaptureGeneration = 0L
            pendingCaptureEpoch = 0L
            pendingStillBytes = null
            pendingTailComplete = false
            tailTimeoutRunnable?.let { getExistingCameraHandler()?.removeCallbacks(it) }
            tailTimeoutRunnable = null
        }
        captureInFlight.set(false)
    }

    private fun muxSnapshotToMp4(
        snapshot: LivePhotoMuxSnapshot,
        videoFormat: MediaFormat,
        audioFormat: MediaFormat?,
        orientationDegrees: Int,
    ): File? {
        if (!ensureCaptureDirectory()) return null
        val outputFile = File(captureDir, "live_${UUID.randomUUID()}.mp4")
        if (!CameraTempFilePolicy.isInsideCaptureDirectory(outputFile, captureDir)) return null

        var muxer: MediaMuxer? = null
        var muxerStarted = false
        return try {
            muxer = MediaMuxer(outputFile.absolutePath, MediaMuxer.OutputFormat.MUXER_OUTPUT_MPEG_4)
            muxer.setOrientationHint(orientationDegrees)
            val videoTrack = muxer.addTrack(videoFormat)
            val audioTrack = if (audioFormat != null && snapshot.audioSamples.isNotEmpty()) {
                muxer.addTrack(audioFormat)
            } else {
                -1
            }
            muxer.start()
            muxerStarted = true

            val basePtsUs = snapshot.videoSamples.first().presentationTimeUs
            var lastVideoPts = -1L
            val info = MediaCodec.BufferInfo()
            for (sample in snapshot.videoSamples) {
                val relPts = (sample.presentationTimeUs - basePtsUs).coerceAtLeast(0L)
                val monotonicPts = if (relPts <= lastVideoPts) lastVideoPts + 1L else relPts
                lastVideoPts = monotonicPts
                info.set(
                    0,
                    sample.data.size,
                    monotonicPts,
                    if (sample.isKeyFrame) MediaCodec.BUFFER_FLAG_KEY_FRAME else 0,
                )
                muxer.writeSampleData(videoTrack, ByteBuffer.wrap(sample.data), info)
            }

            if (audioTrack >= 0) {
                var lastAudioPts = -1L
                for (audio in snapshot.audioSamples) {
                    val relPts = audio.presentationTimeUs - basePtsUs
                    if (relPts < 0L) continue
                    val monotonicPts = if (relPts <= lastAudioPts) lastAudioPts + 1L else relPts
                    lastAudioPts = monotonicPts
                    info.set(0, audio.data.size, monotonicPts, 0)
                    muxer.writeSampleData(audioTrack, ByteBuffer.wrap(audio.data), info)
                }
            }

            muxer.stop()
            muxerStarted = false
            muxer.release()
            muxer = null

            restrictOwnerOnlyFilePermissions(outputFile)
            if (CameraTempFilePolicy.isValidCompanionVideo(
                    file = outputFile,
                    maxBytes = AttachmentUploadLimits.MAX_LIVE_VIDEO_BYTES.toLong(),
                )
            ) {
                outputFile
            } else {
                CameraTempFilePolicy.deleteIfInsideCaptureDirectory(outputFile, captureDir)
                null
            }
        } catch (_: Throwable) {
            if (muxer != null) {
                if (muxerStarted) {
                    runCatching { muxer.stop() }
                }
                runCatching { muxer.release() }
            }
            CameraTempFilePolicy.deleteIfInsideCaptureDirectory(outputFile, captureDir)
            null
        }
    }

    private fun applyRepeatingRequestSettings() {
        val session = captureSession ?: return
        val builder = previewRequestBuilder ?: return
        val handler = getExistingCameraHandler() ?: return
        runCatching {
            applyFlashSettings(builder)
            applyZoomSettings(builder)
            session.setRepeatingRequest(builder.build(), null, handler)
        }
    }

    private fun applyFlashSettings(builder: CaptureRequest.Builder) {
        val hasFlash = activeCharacteristics?.get(CameraCharacteristics.FLASH_INFO_AVAILABLE) == true
        if (!hasFlash) {
            builder.set(CaptureRequest.CONTROL_AE_MODE, CaptureRequest.CONTROL_AE_MODE_ON)
            builder.set(CaptureRequest.FLASH_MODE, CaptureRequest.FLASH_MODE_OFF)
            return
        }
        when (currentFlashMode) {
            CameraFlashMode.AUTO -> {
                builder.set(CaptureRequest.CONTROL_AE_MODE, CaptureRequest.CONTROL_AE_MODE_ON_AUTO_FLASH)
                builder.set(CaptureRequest.FLASH_MODE, CaptureRequest.FLASH_MODE_OFF)
            }
            CameraFlashMode.ON -> {
                builder.set(CaptureRequest.CONTROL_AE_MODE, CaptureRequest.CONTROL_AE_MODE_ON_ALWAYS_FLASH)
                builder.set(CaptureRequest.FLASH_MODE, CaptureRequest.FLASH_MODE_SINGLE)
            }
            CameraFlashMode.OFF -> {
                builder.set(CaptureRequest.CONTROL_AE_MODE, CaptureRequest.CONTROL_AE_MODE_ON)
                builder.set(CaptureRequest.FLASH_MODE, CaptureRequest.FLASH_MODE_OFF)
            }
        }
    }

    private fun applyZoomSettings(builder: CaptureRequest.Builder) {
        val chars = activeCharacteristics ?: return
        if (MobileCameraGeometry.shouldUseControlZoomRatio(Build.VERSION.SDK_INT)) {
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) {
                CameraZoomApi30.applyZoomRatio(builder, chars, currentZoomRatio)
            }
        } else {
            val rect = activeArraySize ?: return
            val crop = MobileCameraGeometry.computeCropRegion(
                sensorWidth = rect.width(),
                sensorHeight = rect.height(),
                zoomRatio = currentZoomRatio,
                maxDigitalZoom = maxDigitalZoom,
            )
            builder.set(
                CaptureRequest.SCALER_CROP_REGION,
                Rect(
                    rect.left + crop.left,
                    rect.top + crop.top,
                    rect.left + crop.right,
                    rect.top + crop.bottom,
                ),
            )
        }
    }

    private fun closeSessionOnly() {
        captureSessionSeq += 1L
        cancelPendingCapture(pendingCaptureGeneration)
        runCatching { captureSession?.close() }
        captureSession = null
        activeSessionLiveEnabled = null
        previewRequestBuilder = null
        runCatching { previewSurface?.release() }
        previewSurface = null
        runCatching { imageReader?.close() }
        imageReader = null
    }

    private fun closeCameraOnly() {
        stopAudioCapture()
        stopVideoEncoder()
        ringBuffer.clear()
        closeSessionOnly()
        runCatching { cameraDevice?.close() }
        cameraDevice = null
        activeCameraId = null
        activeCharacteristics = null
    }

    private fun stopVideoEncoder() {
        val codec = videoEncoder
        videoEncoder = null
        val surface = videoInputSurface
        videoInputSurface = null
        videoOutputFormat = null
        hasSeenVideoTimestamp = false
        if (codec != null) {
            runCatching { codec.stop() }
            runCatching { codec.release() }
        }
        if (surface != null) {
            runCatching { surface.release() }
        }
    }

    private fun stopAudioCapture() {
        val oldThread: Thread?
        val oldRecord: AudioRecord?
        val oldCodec: MediaCodec?
        synchronized(audioLock) {
            audioLoopActive.set(false)
            oldThread = audioThread
            oldRecord = audioRecord
            oldCodec = audioEncoder
            audioThread = null
            audioRecord = null
            audioEncoder = null
            audioOutputFormat = null
        }
        // Stop AudioRecord first outside audioLock so any blocking read() unblocks immediately.
        if (oldRecord != null) {
            runCatching { oldRecord.stop() }
        }
        if (oldThread != null && oldThread !== Thread.currentThread()) {
            runCatching { oldThread.join(300L) }
        }
        if (oldRecord != null) {
            runCatching { oldRecord.release() }
        }
        if (oldCodec != null) {
            runCatching { oldCodec.stop() }
            runCatching { oldCodec.release() }
        }
    }

    private fun getOrCreateCameraHandler(): Handler? = synchronized(threadLock) {
        if (destroyed.get()) return null
        cameraHandler?.let { return it }
        val thread = HandlerThread("mumbo-camera2").apply { start() }
        val handler = Handler(thread.looper)
        cameraThread = thread
        cameraHandler = handler
        handler
    }

    private fun getExistingCameraHandler(): Handler? = synchronized(threadLock) {
        cameraHandler
    }

    private fun ensureCaptureDirectory(): Boolean {
        if (!captureDir.exists() && !captureDir.mkdirs()) return false
        restrictOwnerOnlyDirectoryPermissions(captureDir)
        return captureDir.isDirectory
    }

    private fun isLegacyHardware(characteristics: CameraCharacteristics): Boolean {
        val level = characteristics.get(CameraCharacteristics.INFO_SUPPORTED_HARDWARE_LEVEL)
        return level == CameraCharacteristics.INFO_SUPPORTED_HARDWARE_LEVEL_LEGACY
    }

    private fun readZoomRange(characteristics: CameraCharacteristics): MobileCameraZoomRange {
        if (MobileCameraGeometry.shouldUseControlZoomRatio(Build.VERSION.SDK_INT) &&
            Build.VERSION.SDK_INT >= Build.VERSION_CODES.R
        ) {
            CameraZoomApi30.readZoomRange(characteristics)?.let { return it }
        }
        val maxZoom = (characteristics.get(CameraCharacteristics.SCALER_AVAILABLE_MAX_DIGITAL_ZOOM) ?: 1f)
            .coerceAtLeast(1f)
            .coerceAtMost(MobileCameraTokens.MAX_SAFE_ZOOM_CAP)
        return MobileCameraZoomRange(minZoom = 1f, maxZoom = maxZoom)
    }

    private fun choosePreferredSize(sizes: Array<Size>?, maxWidth: Int, maxHeight: Int): Size {
        if (sizes.isNullOrEmpty()) return Size(1280, 720)
        val within = sizes.filter { it.width <= maxWidth && it.height <= maxHeight }
        val pool = if (within.isNotEmpty()) within else sizes.toList()
        return pool.maxByOrNull { it.width.toLong() * it.height.toLong() } ?: Size(1280, 720)
    }

    private fun chooseVideoSize(sizes: Array<Size>?): Size {
        if (sizes.isNullOrEmpty()) return Size(1280, 720)
        val candidates = sizes.filter { it.width in 640..1280 && it.height in 360..1280 }
        val pool = if (candidates.isNotEmpty()) candidates else sizes.toList()
        val targetAspect = 16f / 9f
        return pool.minByOrNull {
            val aspectDiff = abs((it.width.toFloat() / it.height.toFloat()) - targetAspect)
            val areaPenalty = abs(it.width * it.height - 1280 * 720) / 1_000_000f
            aspectDiff * 10f + areaPenalty
        } ?: Size(1280, 720)
    }

    private fun restrictOwnerOnlyDirectoryPermissions(dir: File) {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
            if (PosixPermissionsApi26.setOwnerOnlyDirectory(dir)) return
        }
        runCatching {
            dir.setReadable(false, false)
            dir.setWritable(false, false)
            dir.setExecutable(false, false)
            dir.setReadable(true, true)
            dir.setWritable(true, true)
            dir.setExecutable(true, true)
        }
    }

    private fun restrictOwnerOnlyFilePermissions(file: File) {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
            if (PosixPermissionsApi26.setOwnerOnlyFile(file)) return
        }
        runCatching {
            file.setReadable(false, false)
            file.setWritable(false, false)
            file.setExecutable(false, false)
            file.setReadable(true, true)
            file.setWritable(true, true)
        }
    }

    @RequiresApi(Build.VERSION_CODES.O)
    private object PosixPermissionsApi26 {
        fun setOwnerOnlyDirectory(dir: File): Boolean = runCatching {
            Files.setPosixFilePermissions(
                dir.toPath(),
                EnumSet.of(
                    PosixFilePermission.OWNER_READ,
                    PosixFilePermission.OWNER_WRITE,
                    PosixFilePermission.OWNER_EXECUTE,
                ),
            )
            true
        }.getOrDefault(false)

        fun setOwnerOnlyFile(file: File): Boolean = runCatching {
            Files.setPosixFilePermissions(
                file.toPath(),
                EnumSet.of(
                    PosixFilePermission.OWNER_READ,
                    PosixFilePermission.OWNER_WRITE,
                ),
            )
            true
        }.getOrDefault(false)
    }

    @RequiresApi(Build.VERSION_CODES.R)
    private object CameraZoomApi30 {
        fun readZoomRange(characteristics: CameraCharacteristics): MobileCameraZoomRange? {
            val range: Range<Float> = characteristics.get(CameraCharacteristics.CONTROL_ZOOM_RATIO_RANGE)
                ?: return null
            val min = range.lower.coerceAtLeast(1f)
            val max = range.upper.coerceAtLeast(min).coerceAtMost(MobileCameraTokens.MAX_SAFE_ZOOM_CAP)
            return MobileCameraZoomRange(minZoom = min, maxZoom = max)
        }

        fun applyZoomRatio(
            builder: CaptureRequest.Builder,
            characteristics: CameraCharacteristics,
            requestedZoom: Float,
        ) {
            val range = readZoomRange(characteristics) ?: return
            val clamped = MobileCameraGeometry.clampZoomRatio(
                raw = requestedZoom,
                minZoom = range.minZoom,
                maxZoom = range.maxZoom,
            )
            builder.set(CaptureRequest.CONTROL_ZOOM_RATIO, clamped)
        }
    }

    @RequiresApi(Build.VERSION_CODES.R)
    private object DisplayRotationApi30 {
        fun rotation(context: Context): Int? = runCatching { context.display?.rotation }.getOrNull()
    }

    @Suppress("DEPRECATION")
    private fun getDisplayRotation(context: Context): Int {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) {
            DisplayRotationApi30.rotation(context)?.let { return it }
        }
        val wm = context.getSystemService(Context.WINDOW_SERVICE) as? WindowManager
        return wm?.defaultDisplay?.rotation ?: Surface.ROTATION_0
    }

    companion object {
        fun queryHardwareInventory(cameraManager: CameraManager?): HardwareInventory {
            if (cameraManager == null) return HardwareInventory(null, null)
            return runCatching {
                var backId: String? = null
                var frontId: String? = null
                for (id in cameraManager.cameraIdList) {
                    val chars = cameraManager.getCameraCharacteristics(id)
                    when (chars.get(CameraCharacteristics.LENS_FACING)) {
                        CameraCharacteristics.LENS_FACING_BACK -> if (backId == null) backId = id
                        CameraCharacteristics.LENS_FACING_FRONT -> if (frontId == null) frontId = id
                    }
                }
                HardwareInventory(backCameraId = backId, frontCameraId = frontId)
            }.getOrDefault(HardwareInventory(null, null))
        }

        fun hasAnyCamera(context: Context): Boolean {
            val manager = runCatching {
                context.getSystemService(Context.CAMERA_SERVICE) as? CameraManager
            }.getOrNull()
            return queryHardwareInventory(manager).hasAny
        }
    }
}
