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
import kotlin.math.abs

/**
 * Native Android `Camera2` + `MediaCodec` + `MediaMuxer` controller for still photos and
 * IDR-aligned Live Photo MP4 capture (`minSdk = 24`, zero third-party dependencies).
 *
 * Guarantees:
 * - Never opens or constructs [AudioRecord] when `isInVoiceCall == true`.
 * - Falls back gracefully to still-only capture on `LEGACY` cameras or encoder/muxer errors.
 * - Writes companion MP4 files strictly inside `cacheDir/camera-capture/` (`0700` dir / `0600` file).
 * - Releases all camera, codec, muxer, audio, and thread resources deterministically on [release].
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

    private val released = AtomicBoolean(false)
    private val audioLoopActive = AtomicBoolean(false)
    private val captureInFlight = AtomicBoolean(false)

    private var cameraThread: HandlerThread? = null
    private var cameraHandler: Handler? = null
    private var audioThread: Thread? = null

    private var textureView: TextureView? = null
    private var cameraDevice: CameraDevice? = null
    private var captureSession: CameraCaptureSession? = null
    private var previewRequestBuilder: CaptureRequest.Builder? = null
    private var previewSurface: Surface? = null
    private var imageReader: ImageReader? = null

    private var videoEncoder: MediaCodec? = null
    private var videoInputSurface: Surface? = null
    @Volatile
    private var videoOutputFormat: MediaFormat? = null
    @Volatile
    private var audioOutputFormat: MediaFormat? = null
    @Volatile
    private var latestVideoPtsUs: Long = 0L
    @Volatile
    private var latestVideoElapsedUs: Long = 0L
    @Volatile
    private var hasSeenVideoTimestamp: Boolean = false

    private var audioRecord: AudioRecord? = null
    private var audioEncoder: MediaCodec? = null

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
    private var captureSessionGeneration: Long = 0L

    private var pendingStillBytes: ByteArray? = null
    private var pendingTailComplete: Boolean = false
    private var pendingCaptureWantsLive: Boolean = false
    private var pendingCaptureOrientation: Int = 0
    private var pendingCaptureGeneration: Long = 0L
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
        val wasReleased = released.getAndSet(false)
        this.textureView = textureView
        this.currentFlashMode = flashMode
        this.liveEnabled = liveEnabled
        this.isInVoiceCall = isInVoiceCall
        this.hasMicPermission = hasMicPermission

        if (!wasReleased && cameraDevice != null) {
            return
        }
        ensureCameraThread()
        val handler = cameraHandler ?: run {
            postCameraError("Unable to start camera thread.")
            return
        }

        val inv = probeHardware()
        if (!inv.hasAny) {
            mainHandler.post { callbacks.onUnavailable(null) }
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
            mainHandler.post { callbacks.onUnavailable(null) }
            return
        }

        val characteristics = runCatching {
            cameraManager?.getCameraCharacteristics(cameraId)
        }.getOrNull()
        if (characteristics == null) {
            mainHandler.post { callbacks.onUnavailable(null) }
            return
        }

        val hasFlash = characteristics.get(CameraCharacteristics.FLASH_INFO_AVAILABLE) == true
        val isLegacy = isLegacyHardware(characteristics)
        val zoomRange = readZoomRange(characteristics)
        liveSupported = !isLegacy

        mainHandler.post {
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
            openCameraInternal(cameraId, characteristics)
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

        if (voiceCallBecameActive || micPermissionRevoked || !liveEnabled) {
            // Immediately release AudioRecord whenever a VoIP call starts or audio is disallowed.
            stopAudioCapture()
        }

        val handler = cameraHandler ?: return
        handler.post {
            if (released.get()) return@post
            if (liveToggled && liveSupported && cameraDevice != null) {
                if (!liveEnabled) {
                    stopAudioCapture()
                    stopVideoEncoder()
                    ringBuffer.clear()
                }
                createCaptureSessionInternal()
            } else {
                if (!isInVoiceCall && hasMicPermission && liveEnabled && liveSupported && audioRecord == null) {
                    startAudioCaptureIfAllowed()
                }
                applyRepeatingRequestSettings()
            }
        }
    }

    fun setZoomRatio(zoomRatio: Float) {
        val characteristics = activeCharacteristics
        val range = if (characteristics != null) readZoomRange(characteristics) else MobileCameraZoomRange()
        val clamped = MobileCameraGeometry.clampZoomRatio(
            raw = zoomRatio,
            minZoom = range.minZoom,
            maxZoom = range.maxZoom,
        )
        currentZoomRatio = clamped
        cameraHandler?.post {
            if (released.get()) return@post
            applyRepeatingRequestSettings()
        }
    }

    fun switchLens(targetLens: CameraLensFacing) {
        val inv = inventory
        val targetId = when (targetLens) {
            CameraLensFacing.BACK -> inv.backCameraId
            CameraLensFacing.FRONT -> inv.frontCameraId
        } ?: return
        currentLens = targetLens
        currentZoomRatio = 1f
        val handler = cameraHandler ?: return
        handler.post {
            if (released.get()) return@post
            closeCameraOnly()
            val chars = runCatching { cameraManager?.getCameraCharacteristics(targetId) }.getOrNull()
            if (chars == null) {
                mainHandler.post { callbacks.onUnavailable(null) }
                return@post
            }
            val hasFlash = chars.get(CameraCharacteristics.FLASH_INFO_AVAILABLE) == true
            val isLegacy = isLegacyHardware(chars)
            val zoomRange = readZoomRange(chars)
            liveSupported = !isLegacy
            mainHandler.post {
                callbacks.onLensCapabilitiesUpdated(
                    hasFlashUnit = hasFlash,
                    isLegacyHardware = isLegacy,
                    zoomRange = zoomRange,
                )
            }
            openCameraInternal(targetId, chars)
        }
    }

    fun updatePreviewTransform() {
        val tv = textureView ?: return
        if (!tv.isAvailable) return
        val surfaceRotation = getDisplayRotation(appContext)
        val viewW = tv.width
        val viewH = tv.height
        val bufW = previewSize.width
        val bufH = previewSize.height
        if (viewW <= 0 || viewH <= 0 || bufW <= 0 || bufH <= 0) return

        mainHandler.post {
            if (released.get()) return@post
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
        val handler = cameraHandler ?: return
        val rect = activeArraySize ?: return
        if (maxRegionsAf <= 0 && maxRegionsAe <= 0) return
        handler.post {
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
                if (released.get()) return@Runnable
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
        val handler = cameraHandler ?: run {
            mainHandler.post { callbacks.onCaptureFailed("Camera is not ready.", null) }
            return
        }
        if (!captureInFlight.compareAndSet(false, true)) return
        handler.post {
            val device = cameraDevice
            val session = captureSession
            val reader = imageReader
            if (device == null || session == null || reader == null) {
                captureInFlight.set(false)
                mainHandler.post { callbacks.onCaptureFailed("Camera is not ready.", null) }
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

            captureSessionGeneration += 1L
            val gen = captureSessionGeneration
            pendingCaptureGeneration = gen
            pendingStillBytes = null
            pendingTailComplete = !effectiveWantsLive
            pendingCaptureWantsLive = effectiveWantsLive
            pendingCaptureOrientation = jpegOrientation

            if (effectiveWantsLive) {
                ringBuffer.beginTailCapture(ringBuffer.latestVideoPtsUs())
                tailTimeoutRunnable?.let { handler.removeCallbacks(it) }
                val tailRunnable = Runnable {
                    if (pendingCaptureGeneration != gen || released.get()) return@Runnable
                    pendingTailComplete = true
                    tryFinalizeCaptureLocked(gen)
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
                mainHandler.post { callbacks.onCaptureFailed("Unable to capture photo.", null) }
            }
        }
    }

    fun deleteTempFile(path: String?) {
        if (path.isNullOrBlank()) return
        CameraTempFilePolicy.deleteIfInsideCaptureDirectory(File(path), captureDir)
    }

    fun release() {
        if (released.getAndSet(true)) return
        captureInFlight.set(false)
        val oldHandler = cameraHandler
        val oldThread = cameraThread
        cameraHandler = null
        cameraThread = null
        textureView = null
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
            closeCameraOnly()
            runCatching { oldThread?.quitSafely() }
        }
    }

    @SuppressLint("MissingPermission")
    private fun openCameraInternal(cameraId: String, characteristics: CameraCharacteristics) {
        if (released.get()) return
        val manager = cameraManager ?: run {
            mainHandler.post { callbacks.onUnavailable(null) }
            return
        }
        if (ContextCompat.checkSelfPermission(appContext, Manifest.permission.CAMERA) !=
            PackageManager.PERMISSION_GRANTED
        ) {
            postCameraError("Camera permission required.")
            return
        }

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
                        if (released.get()) {
                            runCatching { camera.close() }
                            return
                        }
                        cameraDevice = camera
                        createCaptureSessionInternal()
                    }

                    override fun onDisconnected(camera: CameraDevice) {
                        runCatching { camera.close() }
                        if (cameraDevice === camera) {
                            cameraDevice = null
                        }
                    }

                    override fun onError(camera: CameraDevice, error: Int) {
                        runCatching { camera.close() }
                        if (cameraDevice === camera) {
                            cameraDevice = null
                        }
                        postCameraError("Camera device error ($error).")
                    }
                },
                cameraHandler,
            )
        }.onFailure { err ->
            if (err is CameraAccessException || err is SecurityException || err is IllegalArgumentException) {
                mainHandler.post { callbacks.onUnavailable(err.message) }
            } else {
                postCameraError(err.message ?: "Unable to open camera.")
            }
        }
    }

    @Suppress("DEPRECATION")
    private fun createCaptureSessionInternal() {
        if (released.get()) return
        val device = cameraDevice ?: return
        val tv = textureView ?: return
        val surfaceTexture = tv.surfaceTexture ?: return
        val handler = cameraHandler ?: return

        closeSessionOnly()

        surfaceTexture.setDefaultBufferSize(previewSize.width, previewSize.height)
        val preview = Surface(surfaceTexture)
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
            if (pendingCaptureGeneration != 0L) {
                pendingStillBytes = bytes
                tryFinalizeCaptureLocked(pendingCaptureGeneration)
            }
        }, handler)
        imageReader = reader

        val surfaces = mutableListOf(preview, reader.surface)

        if (liveSupported && liveEnabled) {
            val encoderSurface = startVideoEncoder(videoSize, handler)
            if (encoderSurface != null) {
                surfaces.add(encoderSurface)
                startAudioCaptureIfAllowed()
            } else {
                liveSupported = false
                mainHandler.post {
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
                        if (released.get() || cameraDevice !== device) {
                            runCatching { session.close() }
                            return
                        }
                        captureSession = session
                        runCatching {
                            val builder = device.createCaptureRequest(CameraDevice.TEMPLATE_PREVIEW)
                            builder.addTarget(preview)
                            videoInputSurface?.let { encSurface ->
                                if (liveSupported && liveEnabled) {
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
                            postCameraError(err.message ?: "Failed to start camera preview.")
                        }
                    }

                    override fun onConfigureFailed(session: CameraCaptureSession) {
                        if (videoInputSurface != null && liveSupported) {
                            // Graceful fallback: disable Live encoder surface and retry still-only session.
                            stopAudioCapture()
                            stopVideoEncoder()
                            ringBuffer.clear()
                            liveSupported = false
                            mainHandler.post {
                                callbacks.onEncoderFallback(LivePhotoFallbackReason.ENCODER_ERROR)
                            }
                            createCaptureSessionInternal()
                        } else {
                            postCameraError("Unable to configure camera preview.")
                        }
                    }
                },
                handler,
            )
        }.onFailure { err ->
            postCameraError(err.message ?: "Unable to configure camera session.")
        }
    }

    private fun startVideoEncoder(size: Size, handler: Handler): Surface? {
        stopVideoEncoder()
        ringBuffer.clear()
        videoOutputFormat = null
        hasSeenVideoTimestamp = false

        return runCatching {
            val codec = MediaCodec.createEncoderByType(MediaFormat.MIMETYPE_VIDEO_AVC)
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
            codec.setCallback(
                object : MediaCodec.Callback() {
                    override fun onInputBufferAvailable(codec: MediaCodec, index: Int) = Unit

                    override fun onOutputBufferAvailable(
                        codec: MediaCodec,
                        index: Int,
                        info: MediaCodec.BufferInfo,
                    ) {
                        try {
                            if (released.get() || codec !== videoEncoder) {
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
                            handleRuntimeEncoderFailure()
                        } finally {
                            runCatching { codec.releaseOutputBuffer(index, false) }
                        }
                    }

                    override fun onError(codec: MediaCodec, e: MediaCodec.CodecException) {
                        handleRuntimeEncoderFailure()
                    }

                    override fun onOutputFormatChanged(codec: MediaCodec, format: MediaFormat) {
                        if (codec === videoEncoder) {
                            videoOutputFormat = format
                        }
                    }
                },
                handler,
            )
            codec.configure(format, null, null, MediaCodec.CONFIGURE_FLAG_ENCODE)
            val surface = codec.createInputSurface()
            codec.start()
            videoEncoder = codec
            videoInputSurface = surface
            surface
        }.onFailure {
            stopVideoEncoder()
        }.getOrNull()
    }

    private fun handleRuntimeEncoderFailure() {
        if (!liveSupported || released.get()) return
        liveSupported = false
        stopAudioCapture()
        stopVideoEncoder()
        ringBuffer.clear()
        mainHandler.post {
            callbacks.onEncoderFallback(LivePhotoFallbackReason.ENCODER_ERROR)
        }
    }

    @SuppressLint("MissingPermission")
    private fun startAudioCaptureIfAllowed() {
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
        if (audioLoopActive.get()) return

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

        val codec = runCatching {
            MediaCodec.createEncoderByType(MediaFormat.MIMETYPE_AUDIO_AAC).apply {
                val fmt = MediaFormat.createAudioFormat(MediaFormat.MIMETYPE_AUDIO_AAC, sampleRate, 1).apply {
                    setInteger(
                        MediaFormat.KEY_AAC_PROFILE,
                        MediaCodecInfo.CodecProfileLevel.AACObjectLC,
                    )
                    setInteger(MediaFormat.KEY_BIT_RATE, 64_000)
                    setInteger(MediaFormat.KEY_MAX_INPUT_SIZE, bufferSize)
                }
                configure(fmt, null, null, MediaCodec.CONFIGURE_FLAG_ENCODE)
                start()
            }
        }.getOrNull()

        if (codec == null) {
            runCatching { record.release() }
            return
        }

        audioRecord = record
        audioEncoder = codec
        audioOutputFormat = null
        audioLoopActive.set(true)

        val started = runCatching {
            record.startRecording()
            true
        }.getOrDefault(false)
        if (!started) {
            stopAudioCapture()
            return
        }

        val thread = Thread({
            val pcm = ByteArray(bufferSize)
            val info = MediaCodec.BufferInfo()
            while (audioLoopActive.get() && !released.get() && !isInVoiceCall) {
                val read = runCatching { record.read(pcm, 0, pcm.size) }.getOrDefault(-1)
                if (read <= 0) continue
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
                drainAudioEncoder(codec, info)
            }
        }, "mumbo-camera-audio")
        audioThread = thread
        thread.start()
    }

    private fun drainAudioEncoder(codec: MediaCodec, info: MediaCodec.BufferInfo) {
        while (audioLoopActive.get() && !released.get()) {
            val outIdx = runCatching { codec.dequeueOutputBuffer(info, 0L) }.getOrDefault(-1)
            when {
                outIdx == MediaCodec.INFO_OUTPUT_FORMAT_CHANGED -> {
                    audioOutputFormat = runCatching { codec.outputFormat }.getOrNull()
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

    private fun tryFinalizeCaptureLocked(gen: Long) {
        if (pendingCaptureGeneration != gen) return
        val stillBytes = pendingStillBytes ?: return
        if (!pendingTailComplete) return

        pendingCaptureGeneration = 0L
        pendingStillBytes = null
        tailTimeoutRunnable?.let { cameraHandler?.removeCallbacks(it) }
        tailTimeoutRunnable = null

        val wantsLive = pendingCaptureWantsLive
        val orientation = pendingCaptureOrientation
        captureInFlight.set(false)

        val filename = "IMG_${System.currentTimeMillis()}.jpg"
        val liveFile = if (wantsLive) {
            val snapshot = ringBuffer.endTailAndSnapshot()
            val vFmt = videoOutputFormat
            if (snapshot.isMuxable && vFmt != null) {
                muxSnapshotToMp4(
                    snapshot = snapshot,
                    videoFormat = vFmt,
                    audioFormat = audioOutputFormat,
                    orientationDegrees = orientation,
                )
            } else {
                null
            }
        } else {
            null
        }

        val draft = CapturedPhotoDraft(
            stillBytes = stillBytes,
            displayName = filename,
            mimeType = "image/jpeg",
            liveVideoTempPath = liveFile?.absolutePath,
            isLivePhoto = liveFile != null,
        )
        mainHandler.post {
            callbacks.onCaptureCompleted(draft)
        }
    }

    private fun cancelPendingCapture(gen: Long) {
        if (pendingCaptureGeneration == gen) {
            pendingCaptureGeneration = 0L
            pendingStillBytes = null
            pendingTailComplete = false
            tailTimeoutRunnable?.let { cameraHandler?.removeCallbacks(it) }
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
        val handler = cameraHandler ?: return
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
        runCatching { captureSession?.close() }
        captureSession = null
        previewRequestBuilder = null
        runCatching { previewSurface?.release() }
        previewSurface = null
        runCatching { imageReader?.close() }
        imageReader = null
    }

    private fun closeCameraOnly() {
        captureInFlight.set(false)
        pendingCaptureGeneration = 0L
        pendingStillBytes = null
        pendingTailComplete = false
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
        audioLoopActive.set(false)
        val thread = audioThread
        audioThread = null
        if (thread != null && thread !== Thread.currentThread()) {
            runCatching { thread.join(300L) }
        }
        val record = audioRecord
        audioRecord = null
        if (record != null) {
            runCatching { record.stop() }
            runCatching { record.release() }
        }
        val codec = audioEncoder
        audioEncoder = null
        audioOutputFormat = null
        if (codec != null) {
            runCatching { codec.stop() }
            runCatching { codec.release() }
        }
    }

    private fun ensureCameraThread() {
        if (cameraThread != null) return
        val thread = HandlerThread("mumbo-camera2").apply { start() }
        cameraThread = thread
        cameraHandler = Handler(thread.looper)
    }

    private fun ensureCaptureDirectory(): Boolean {
        if (!captureDir.exists() && !captureDir.mkdirs()) return false
        restrictOwnerOnlyDirectoryPermissions(captureDir)
        return captureDir.isDirectory
    }

    private fun postCameraError(message: String) {
        mainHandler.post { callbacks.onCameraError(message) }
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
