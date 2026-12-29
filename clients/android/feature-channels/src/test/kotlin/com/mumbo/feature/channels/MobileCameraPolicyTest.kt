package com.mumbo.feature.channels

import com.mumbo.core.network.AttachmentUploadLimits
import com.mumbo.feature.channels.camera.CameraFlashMode
import com.mumbo.feature.channels.camera.CameraLensFacing
import com.mumbo.feature.channels.camera.CameraSessionPolicy
import com.mumbo.feature.channels.camera.CameraTempFilePolicy
import com.mumbo.feature.channels.camera.CapturedPhotoDraft
import com.mumbo.feature.channels.camera.ComposerCameraMenuPolicy
import com.mumbo.feature.channels.camera.EncodedAudioSample
import com.mumbo.feature.channels.camera.EncodedVideoSample
import com.mumbo.feature.channels.camera.LivePhotoFallbackReason
import com.mumbo.feature.channels.camera.LivePhotoRingBuffer
import com.mumbo.feature.channels.camera.MobileCameraCopy
import com.mumbo.feature.channels.camera.MobileCameraGeometry
import com.mumbo.feature.channels.camera.MobileCameraPhase
import com.mumbo.feature.channels.camera.MobileCameraStateMachine
import com.mumbo.feature.channels.camera.MobileCameraTokens
import com.mumbo.feature.channels.camera.MobileCameraUiState
import com.mumbo.feature.channels.camera.MobileCameraZoomRange
import com.mumbo.feature.channels.camera.VoiceCallAudioPolicy
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test
import java.io.File
import java.nio.file.Files

class MobileCameraPolicyTest {

    private val machine = MobileCameraStateMachine()

    @Test
    fun `state machine covers permission denied, unavailable, preview, tail capture, review, retake, and confirm`() {
        val initial = MobileCameraUiState()
        assertEquals(MobileCameraPhase.PermissionRequired, initial.phase)

        val denied = machine.onPermissionResult(initial, granted = false)
        assertEquals(MobileCameraPhase.PermissionDenied, denied.phase)
        assertFalse(denied.canCapture)

        val permitted = machine.onPermissionResult(denied, granted = true)
        assertEquals(MobileCameraPhase.PermissionRequired, permitted.phase)

        val unavailable = machine.onHardwareProbe(
            state = permitted,
            hasBackCamera = false,
            hasFrontCamera = false,
            hasFlashUnit = false,
            isLegacyHardware = false,
        )
        assertEquals(MobileCameraPhase.Unavailable, unavailable.phase)
        assertFalse(unavailable.isLiveSupported)
        assertFalse(unavailable.isLiveEnabled)

        val preview = machine.onHardwareProbe(
            state = permitted,
            hasBackCamera = true,
            hasFrontCamera = true,
            hasFlashUnit = true,
            isLegacyHardware = false,
            zoomRange = MobileCameraZoomRange(minZoom = 1f, maxZoom = 5f),
        )
        assertEquals(MobileCameraPhase.Preview, preview.phase)
        assertEquals(CameraLensFacing.BACK, preview.lensFacing)
        assertTrue(preview.canCapture)
        assertTrue(preview.canFlipCamera)
        assertTrue(preview.isLiveSupported)
        assertTrue(preview.isLiveEnabled)

        // Flash cycles AUTO -> ON -> OFF -> AUTO
        val flashOn = machine.onCycleFlash(preview)
        assertEquals(CameraFlashMode.ON, flashOn.flashMode)
        val flashOff = machine.onCycleFlash(flashOn)
        assertEquals(CameraFlashMode.OFF, flashOff.flashMode)
        val flashAuto = machine.onCycleFlash(flashOff)
        assertEquals(CameraFlashMode.AUTO, flashAuto.flashMode)

        // Zoom clamped, flip resets zoom to 1f
        val zoomed = machine.onZoomChange(flashAuto, 99f)
        assertEquals(5f, zoomed.zoomRatio, 0.001f)
        val flipped = machine.onFlipCamera(zoomed)
        assertEquals(CameraLensFacing.FRONT, flipped.lensFacing)
        assertEquals(1f, flipped.zoomRatio, 0.001f)

        // Shutter -> CapturingTail -> Review
        val tail = machine.onShutterPressed(flipped)
        assertEquals(MobileCameraPhase.CapturingTail, tail.phase)
        assertTrue(tail.isCapturingTailIndicatorVisible)
        assertFalse(tail.canCapture)

        val draft = CapturedPhotoDraft(
            stillBytes = byteArrayOf(1, 2, 3),
            displayName = "IMG_1.jpg",
            liveVideoTempPath = "/tmp/camera-capture/live_1.mp4",
            isLivePhoto = true,
        )
        val review = machine.onCaptureCompleted(tail, draft)
        assertEquals(MobileCameraPhase.Review, review.phase)
        assertTrue(review.canToggleReviewLive)
        assertTrue(review.reviewKeepLiveVideo)

        // Toggle Live off on Review -> Confirm strips companion video and requests temp deletion
        val strippedReview = machine.onToggleReviewLive(review)
        assertFalse(strippedReview.reviewKeepLiveVideo)
        val confirmedStripped = machine.onConfirmUsePhoto(strippedReview)
        assertEquals(MobileCameraPhase.Preview, confirmedStripped.state.phase)
        assertNotNull(confirmedStripped.confirmedDraft)
        assertFalse(confirmedStripped.confirmedDraft!!.isLivePhoto)
        assertNull(confirmedStripped.confirmedDraft!!.liveVideoTempPath)
        assertEquals("/tmp/camera-capture/live_1.mp4", confirmedStripped.tempPathToDelete)

        // Retake returns to Preview and requests temp file deletion
        val reviewAgain = machine.onCaptureCompleted(preview, draft)
        val retake = machine.onRetake(reviewAgain)
        assertEquals(MobileCameraPhase.Preview, retake.state.phase)
        assertNull(retake.state.capturedDraft)
        assertEquals("/tmp/camera-capture/live_1.mp4", retake.tempPathToDelete)

        // Confirm with Live kept preserves draft and does not delete temp file
        val reviewKeep = machine.onCaptureCompleted(preview, draft)
        val confirmedKeep = machine.onConfirmUsePhoto(reviewKeep)
        assertTrue(confirmedKeep.confirmedDraft!!.isLivePhoto)
        assertEquals("/tmp/camera-capture/live_1.mp4", confirmedKeep.confirmedDraft!!.liveVideoTempPath)
        assertNull(confirmedKeep.tempPathToDelete)
    }

    @Test
    fun `LEGACY hardware and encoder failure disable Live while preserving still capture`() {
        val legacy = machine.onHardwareProbe(
            state = MobileCameraUiState(),
            hasBackCamera = true,
            hasFrontCamera = false,
            hasFlashUnit = false,
            isLegacyHardware = true,
        )
        assertEquals(MobileCameraPhase.Preview, legacy.phase)
        assertTrue(legacy.canCapture)
        assertFalse(legacy.canFlipCamera)
        assertFalse(legacy.isLiveSupported)
        assertFalse(legacy.isLiveEnabled)
        assertFalse(legacy.canToggleLive)
        assertEquals(LivePhotoFallbackReason.LEGACY_HARDWARE, legacy.liveFallbackReason)
        assertTrue(legacy.liveFallbackReason!!.subtitle(isChinese = false).isNotBlank())
        assertTrue(legacy.liveFallbackReason!!.subtitle(isChinese = true).isNotBlank())

        // Toggling Live on LEGACY stays disabled
        assertFalse(machine.onToggleLive(legacy).isLiveEnabled)

        // Non-LEGACY device falling back on encoder error keeps still capture working
        val preview = machine.onHardwareProbe(
            state = MobileCameraUiState(),
            hasBackCamera = true,
            hasFrontCamera = true,
            hasFlashUnit = true,
            isLegacyHardware = false,
        )
        val degraded = machine.onEncoderFallback(preview, LivePhotoFallbackReason.ENCODER_UNAVAILABLE)
        assertEquals(MobileCameraPhase.Preview, degraded.phase)
        assertTrue(degraded.canCapture)
        assertFalse(degraded.isLiveSupported)
        assertFalse(degraded.isLiveEnabled)
        assertEquals(LivePhotoFallbackReason.ENCODER_UNAVAILABLE, degraded.liveFallbackReason)

        val stillShutter = machine.onShutterPressed(degraded)
        assertEquals(MobileCameraPhase.Preview, stillShutter.phase)
        assertTrue(stillShutter.isCapturingStill)
        assertFalse(stillShutter.isCapturingTailIndicatorVisible)

        val stillReview = machine.onCaptureCompleted(
            stillShutter,
            CapturedPhotoDraft(stillBytes = byteArrayOf(9, 8, 7), displayName = "still.jpg"),
        )
        assertEquals(MobileCameraPhase.Review, stillReview.phase)
        assertFalse(stillReview.canToggleReviewLive)
    }

    @Test
    fun `ring buffer enforces IDR alignment, 6000ms duration cap, and 15MiB byte cap`() {
        val ring = LivePhotoRingBuffer()

        // Leading non-keyframe samples are dropped.
        assertFalse(ring.appendVideo(EncodedVideoSample(ByteArray(100), 100_000L, isKeyFrame = false)))
        assertEquals(0, ring.videoSampleCount)

        // Malformed empty / negative PTS samples ignored.
        assertFalse(ring.appendVideo(EncodedVideoSample(ByteArray(0), 100_000L, isKeyFrame = true)))
        assertFalse(ring.appendVideo(EncodedVideoSample(ByteArray(10), -5L, isKeyFrame = true)))

        // Single frame is not muxable (duration must be > 0 ms).
        assertTrue(ring.appendVideo(EncodedVideoSample(ByteArray(128), 0L, isKeyFrame = true)))
        val singleSnapshot = ring.endTailAndSnapshot()
        assertFalse(singleSnapshot.isMuxable)
        assertEquals(0L, singleSnapshot.durationMs)

        // Sub-millisecond pair (< 1000 us) is not muxable so ISO BMFF mvhd never truncates to 0 ms.
        ring.clear()
        ring.appendVideo(EncodedVideoSample(ByteArray(100), 0L, isKeyFrame = true))
        ring.appendVideo(EncodedVideoSample(ByteArray(50), 500L, isKeyFrame = false))
        val subMsSnapshot = ring.endTailAndSnapshot()
        assertFalse(subMsSnapshot.isMuxable)
        assertEquals(0L, subMsSnapshot.durationMs)

        // Exactly 1000 us (1 ms) is muxable.
        ring.clear()
        ring.appendVideo(EncodedVideoSample(ByteArray(100), 0L, isKeyFrame = true))
        ring.appendVideo(EncodedVideoSample(ByteArray(50), 1_000L, isKeyFrame = false))
        val oneMsSnapshot = ring.endTailAndSnapshot()
        assertTrue(oneMsSnapshot.isMuxable)
        assertEquals(1L, oneMsSnapshot.durationMs)

        // Rolling pre-shutter drops oldest GOP when exceeding ~1.5s window.
        ring.clear()
        ring.appendVideo(EncodedVideoSample(ByteArray(100), 0L, isKeyFrame = true))
        ring.appendVideo(EncodedVideoSample(ByteArray(50), 500_000L, isKeyFrame = false))
        ring.appendVideo(EncodedVideoSample(ByteArray(100), 1_000_000L, isKeyFrame = true))
        ring.appendVideo(EncodedVideoSample(ByteArray(50), 1_500_000L, isKeyFrame = false))
        ring.appendVideo(EncodedVideoSample(ByteArray(100), 2_000_000L, isKeyFrame = true))
        // Pre-shutter audio before the dropped GOP must also be evicted.
        ring.appendAudio(EncodedAudioSample(ByteArray(20), 100_000L))
        ring.appendAudio(EncodedAudioSample(ByteArray(20), 1_100_000L))

        val preSnapshot = ring.endTailAndSnapshot()
        assertTrue(preSnapshot.isMuxable)
        assertTrue(preSnapshot.videoSamples.first().isKeyFrame)
        assertEquals(1_000_000L, preSnapshot.videoSamples.first().presentationTimeUs)
        assertEquals(1_000L, preSnapshot.durationMs)
        assertEquals(1, preSnapshot.audioSamples.size)
        assertEquals(1_100_000L, preSnapshot.audioSamples.first().presentationTimeUs)

        // Tail capture strictly caps total duration at <= 6000 ms.
        ring.clear()
        ring.beginTailCapture(0L)
        for (sec in 0..8) {
            ring.appendVideo(
                EncodedVideoSample(
                    data = ByteArray(100),
                    presentationTimeUs = sec * 1_000_000L,
                    isKeyFrame = true,
                ),
            )
        }
        val cappedDuration = ring.endTailAndSnapshot()
        assertTrue(cappedDuration.isMuxable)
        assertTrue(cappedDuration.durationMs <= AttachmentUploadLimits.MAX_LIVE_VIDEO_DURATION_MS)
        assertEquals(6_000L, cappedDuration.durationMs)
        assertTrue(cappedDuration.videoSamples.first().isKeyFrame)

        // Byte cap strictly enforced by dropping oldest GOPs.
        val byteRing = LivePhotoRingBuffer(
            preShutterWindowUs = 5_000_000L,
            maxDurationMs = 6_000L,
            maxBytes = 350L,
        )
        byteRing.beginTailCapture(0L)
        byteRing.appendVideo(EncodedVideoSample(ByteArray(150), 0L, isKeyFrame = true))
        byteRing.appendVideo(EncodedVideoSample(ByteArray(50), 200_000L, isKeyFrame = false))
        byteRing.appendVideo(EncodedVideoSample(ByteArray(150), 1_000_000L, isKeyFrame = true))
        byteRing.appendVideo(EncodedVideoSample(ByteArray(150), 2_000_000L, isKeyFrame = true))
        val byteSnapshot = byteRing.endTailAndSnapshot()
        assertTrue(byteSnapshot.isMuxable)
        assertTrue(byteSnapshot.totalBytes <= 350L)
        assertTrue(byteSnapshot.videoSamples.first().isKeyFrame)
        assertEquals(1_000_000L, byteSnapshot.videoSamples.first().presentationTimeUs)

        // Oversized single sample resets cleanly and never exceeds cap.
        assertFalse(byteRing.appendVideo(EncodedVideoSample(ByteArray(500), 3_000_000L, isKeyFrame = true)))
        assertEquals(0L, byteRing.totalBytes)
        assertEquals(0, byteRing.videoSampleCount)
    }

    @Test
    fun `voice call audio policy suppresses AudioRecord and shows muted hint during VoIP calls`() {
        assertFalse(
            VoiceCallAudioPolicy.shouldOpenAudioRecord(
                isInVoiceCall = true,
                hasRecordAudioPermission = true,
                isLivePhotoEnabled = true,
            ),
        )
        assertTrue(
            VoiceCallAudioPolicy.shouldOpenAudioRecord(
                isInVoiceCall = false,
                hasRecordAudioPermission = true,
                isLivePhotoEnabled = true,
            ),
        )
        assertFalse(
            VoiceCallAudioPolicy.shouldOpenAudioRecord(
                isInVoiceCall = false,
                hasRecordAudioPermission = false,
                isLivePhotoEnabled = true,
            ),
        )
        assertFalse(
            VoiceCallAudioPolicy.shouldOpenAudioRecord(
                isInVoiceCall = false,
                hasRecordAudioPermission = true,
                isLivePhotoEnabled = false,
            ),
        )
        assertTrue(
            VoiceCallAudioPolicy.shouldShowMutedHint(
                isInVoiceCall = true,
                isLivePhotoEnabled = true,
                isLivePhotoSupported = true,
            ),
        )
        assertFalse(
            VoiceCallAudioPolicy.shouldShowMutedHint(
                isInVoiceCall = true,
                isLivePhotoEnabled = false,
                isLivePhotoSupported = true,
            ),
        )
        assertTrue(VoiceCallAudioPolicy.shouldStartReviewMuted(isInVoiceCall = false, isDeafened = false))
        assertTrue(VoiceCallAudioPolicy.shouldStartReviewMuted(isInVoiceCall = true, isDeafened = true))
        assertEquals("Audio muted during voice call", MobileCameraCopy.audioMutedDuringCall(isChinese = false))
        assertEquals("通话中已静音", MobileCameraCopy.audioMutedDuringCall(isChinese = true))
    }

    @Test
    fun `plus menu Take Photo visibility and enabled state apply identically to Channel and DM`() {
        assertTrue(ComposerCameraMenuPolicy.isTakePhotoVisible(isDirectChat = false))
        assertTrue(ComposerCameraMenuPolicy.isTakePhotoVisible(isDirectChat = true))

        assertTrue(ComposerCameraMenuPolicy.isTakePhotoEnabled(0, isDirectChat = false))
        assertTrue(ComposerCameraMenuPolicy.isTakePhotoEnabled(9, isDirectChat = true))
        assertFalse(
            ComposerCameraMenuPolicy.isTakePhotoEnabled(
                AttachmentUploadLimits.MAX_ATTACHMENTS_PER_MESSAGE,
                isDirectChat = false,
            ),
        )
        assertFalse(
            ComposerCameraMenuPolicy.isTakePhotoEnabled(
                AttachmentUploadLimits.MAX_ATTACHMENTS_PER_MESSAGE,
                isDirectChat = true,
            ),
        )
        assertEquals("Take Photo", MobileCameraCopy.takePhoto(isChinese = false))
        assertEquals("拍照", MobileCameraCopy.takePhoto(isChinese = true))
    }

    @Test
    fun `zoom clamping, API 24-29 crop region, API 30+ ratio gate, and orientation mapping`() {
        assertFalse(MobileCameraGeometry.shouldUseControlZoomRatio(24))
        assertFalse(MobileCameraGeometry.shouldUseControlZoomRatio(29))
        assertTrue(MobileCameraGeometry.shouldUseControlZoomRatio(30))
        assertTrue(MobileCameraGeometry.shouldUseControlZoomRatio(36))

        assertEquals(1f, MobileCameraGeometry.clampZoomRatio(Float.NaN, 1f, 4f), 0.001f)
        assertEquals(1f, MobileCameraGeometry.clampZoomRatio(-2f, 1f, 4f), 0.001f)
        assertEquals(1f, MobileCameraGeometry.clampZoomRatio(0f, 1f, 4f), 0.001f)
        assertEquals(1f, MobileCameraGeometry.clampZoomRatio(Float.POSITIVE_INFINITY, 1f, 4f), 0.001f)
        assertEquals(4f, MobileCameraGeometry.clampZoomRatio(8f, 1f, 4f), 0.001f)
        assertEquals(
            MobileCameraTokens.MAX_SAFE_ZOOM_CAP,
            MobileCameraGeometry.clampZoomRatio(50f, 1f, 20f),
            0.001f,
        )

        val fullCrop = MobileCameraGeometry.computeCropRegion(4000, 3000, zoomRatio = 1f, maxDigitalZoom = 4f)
        assertEquals(0, fullCrop.left)
        assertEquals(0, fullCrop.top)
        assertEquals(4000, fullCrop.width)
        assertEquals(3000, fullCrop.height)

        val zoom2x = MobileCameraGeometry.computeCropRegion(4000, 3000, zoomRatio = 2f, maxDigitalZoom = 4f)
        assertEquals(1000, zoom2x.left)
        assertEquals(750, zoom2x.top)
        assertEquals(2000, zoom2x.width)
        assertEquals(1500, zoom2x.height)

        // Orientation mapping for phone/tablet rear & front sensors
        assertEquals(
            90,
            MobileCameraGeometry.computeCaptureJpegOrientationDegrees(0, 90, CameraLensFacing.BACK),
        )
        assertEquals(
            0,
            MobileCameraGeometry.computeCaptureJpegOrientationDegrees(90, 90, CameraLensFacing.BACK),
        )
        assertEquals(
            270,
            MobileCameraGeometry.computeCaptureJpegOrientationDegrees(0, 270, CameraLensFacing.FRONT),
        )
        assertEquals(
            0,
            MobileCameraGeometry.computeCaptureJpegOrientationDegrees(90, 270, CameraLensFacing.FRONT),
        )

        val portraitTransform = MobileCameraGeometry.computeTextureViewTransform(
            viewWidth = 1080,
            viewHeight = 2400,
            bufferWidth = 1280,
            bufferHeight = 720,
            displayRotationDegrees = 0,
            sensorOrientationDegrees = 90,
            lensFacing = CameraLensFacing.FRONT,
        )
        assertTrue(portraitTransform.mirrorHorizontal)
        assertEquals(0f, portraitTransform.rotationDegrees, 0.001f)
        assertTrue(portraitTransform.scaleX > 1f)
        assertEquals(1f, portraitTransform.scaleY, 0.001f)
    }

    @Test
    fun `temp file policy only deletes files strictly inside camera-capture directory`() {
        val tempRoot = Files.createTempDirectory("mumbo-cam-test-").toFile()
        try {
            val captureDir = CameraTempFilePolicy.resolveCaptureDirectory(tempRoot)
            captureDir.mkdirs()
            val validMp4 = File(captureDir, "live_ok.mp4").apply { writeBytes(byteArrayOf(1, 2, 3, 4)) }
            val siblingPrefixDir = File(tempRoot, "${MobileCameraTokens.CAMERA_CAPTURE_DIR_NAME}-evil").apply {
                mkdirs()
            }
            val outsideMp4 = File(siblingPrefixDir, "evil.mp4").apply { writeBytes(byteArrayOf(1, 2, 3)) }

            assertTrue(CameraTempFilePolicy.isInsideCaptureDirectory(validMp4, captureDir))
            assertFalse(CameraTempFilePolicy.isInsideCaptureDirectory(outsideMp4, captureDir))
            assertTrue(CameraTempFilePolicy.isValidCompanionVideo(validMp4))

            assertFalse(CameraTempFilePolicy.deleteIfInsideCaptureDirectory(outsideMp4, captureDir))
            assertTrue(outsideMp4.exists())

            assertTrue(CameraTempFilePolicy.deleteIfInsideCaptureDirectory(validMp4, captureDir))
            assertFalse(validMp4.exists())
        } finally {
            tempRoot.deleteRecursively()
        }
    }

    @Test
    fun `captured draft and pending attachment toString never leak raw bytes or file paths`() {
        val secretBytes = ByteArray(16) { 0x5A }
        val draft = CapturedPhotoDraft(
            stillBytes = secretBytes,
            displayName = "IMG_secret.jpg",
            liveVideoTempPath = "/secret/cache/camera-capture/live_token.mp4",
            isLivePhoto = true,
        )
        val draftText = draft.toString()
        assertFalse(draftText.contains("/secret/cache"))
        assertTrue(draftText.contains("stillSize=16"))
        assertTrue(draftText.contains("hasLiveVideo=true"))

        val pending = PendingAttachment(
            localId = "loc-1",
            displayName = "IMG_secret.jpg",
            status = PendingAttachmentStatus.Ready,
            attachmentId = "att_0123456789abcdef0123456789abcdef",
            previewBytes = secretBytes,
            isLivePhoto = true,
            liveVideoTempPath = "/secret/cache/camera-capture/live_token.mp4",
            livePhotoWarning = "Live Photo video could not be uploaded; still photo kept.",
        )
        val pendingText = pending.toString()
        assertFalse(pendingText.contains("/secret/cache"))
        assertFalse(pendingText.contains("90, 90"))
        assertTrue(pendingText.contains("previewBytes=16"))
        assertTrue(pendingText.contains("isLivePhoto=true"))
        assertTrue(pendingText.contains("hasLiveVideo=true"))
    }

    @Test
    fun `capture session rebuild policy coalesces rapid Live toggles, handles null initial state, and defers while capturing`() {
        // Initial session state (null) triggers a rebuild when camera is open and idle.
        assertTrue(
            CameraSessionPolicy.shouldRebuildCaptureSession(
                activeSessionLiveEnabled = null,
                desiredLiveEnabled = true,
                liveSupported = true,
                hasCameraDevice = true,
                captureInFlight = false,
            ),
        )
        assertTrue(
            CameraSessionPolicy.shouldRebuildCaptureSession(
                activeSessionLiveEnabled = null,
                desiredLiveEnabled = false,
                liveSupported = true,
                hasCameraDevice = true,
                captureInFlight = false,
            ),
        )
        assertFalse(
            CameraSessionPolicy.shouldRebuildCaptureSession(
                activeSessionLiveEnabled = null,
                desiredLiveEnabled = true,
                liveSupported = false,
                hasCameraDevice = true,
                captureInFlight = false,
            ),
        )
        assertFalse(
            CameraSessionPolicy.shouldRebuildCaptureSession(
                activeSessionLiveEnabled = null,
                desiredLiveEnabled = true,
                liveSupported = true,
                hasCameraDevice = false,
                captureInFlight = false,
            ),
        )

        // Rapid true -> false -> true toggles converge to latest desired = true before handler drains.
        var activeSessionLive: Boolean? = true
        val queuedUpdates = listOf(false, true)
        val latestDesiredAfterBurst = queuedUpdates.last()
        var rebuildCount = 0
        queuedUpdates.forEach {
            if (CameraSessionPolicy.shouldRebuildCaptureSession(
                    activeSessionLiveEnabled = activeSessionLive,
                    desiredLiveEnabled = latestDesiredAfterBurst,
                    liveSupported = true,
                    hasCameraDevice = true,
                    captureInFlight = false,
                )
            ) {
                rebuildCount += 1
                activeSessionLive = latestDesiredAfterBurst
            }
        }
        assertEquals(0, rebuildCount)
        assertEquals(true, activeSessionLive)

        // Rapid false -> true -> false toggles also coalesce to zero rebuilds.
        assertFalse(
            CameraSessionPolicy.shouldRebuildCaptureSession(
                activeSessionLiveEnabled = false,
                desiredLiveEnabled = false,
                liveSupported = true,
                hasCameraDevice = true,
                captureInFlight = false,
            ),
        )

        // Genuine mismatch while idle rebuilds; captureInFlight defers rebuild until idle.
        assertFalse(
            CameraSessionPolicy.shouldRebuildCaptureSession(
                activeSessionLiveEnabled = true,
                desiredLiveEnabled = false,
                liveSupported = true,
                hasCameraDevice = true,
                captureInFlight = true,
            ),
        )
        assertFalse(
            CameraSessionPolicy.shouldRebuildCaptureSession(
                activeSessionLiveEnabled = null,
                desiredLiveEnabled = true,
                liveSupported = true,
                hasCameraDevice = true,
                captureInFlight = true,
            ),
        )
        assertTrue(
            CameraSessionPolicy.shouldRebuildCaptureSession(
                activeSessionLiveEnabled = true,
                desiredLiveEnabled = false,
                liveSupported = true,
                hasCameraDevice = true,
                captureInFlight = false,
            ),
        )
        assertTrue(
            CameraSessionPolicy.shouldRebuildCaptureSession(
                activeSessionLiveEnabled = false,
                desiredLiveEnabled = true,
                liveSupported = true,
                hasCameraDevice = true,
                captureInFlight = false,
            ),
        )
    }

    @Test
    fun `post-startRecording audio commit gate blocks audioLoopActive if VoIP call or state changes`() {
        assertTrue(
            CameraSessionPolicy.shouldCommitAudioCapture(
                isEpochActive = true,
                hasVideoEncoder = true,
                hasExistingAudioRecord = false,
                isAudioLoopActive = false,
                didStartRecording = true,
                isInVoiceCall = false,
                hasRecordAudioPermission = true,
                isLivePhotoEnabled = true,
                isLivePhotoSupported = true,
            ),
        )

        // VoIP call flips true during record.startRecording() -> must NOT commit audioLoopActive.
        assertFalse(
            CameraSessionPolicy.shouldCommitAudioCapture(
                isEpochActive = true,
                hasVideoEncoder = true,
                hasExistingAudioRecord = false,
                isAudioLoopActive = false,
                didStartRecording = true,
                isInVoiceCall = true,
                hasRecordAudioPermission = true,
                isLivePhotoEnabled = true,
                isLivePhotoSupported = true,
            ),
        )

        // Stale epoch, missing encoder, existing record, active loop, failed start, revoked mic, or Live disabled/unsupported.
        assertFalse(
            CameraSessionPolicy.shouldCommitAudioCapture(
                isEpochActive = false,
                hasVideoEncoder = true,
                hasExistingAudioRecord = false,
                isAudioLoopActive = false,
                didStartRecording = true,
                isInVoiceCall = false,
                hasRecordAudioPermission = true,
                isLivePhotoEnabled = true,
                isLivePhotoSupported = true,
            ),
        )
        assertFalse(
            CameraSessionPolicy.shouldCommitAudioCapture(
                isEpochActive = true,
                hasVideoEncoder = false,
                hasExistingAudioRecord = false,
                isAudioLoopActive = false,
                didStartRecording = true,
                isInVoiceCall = false,
                hasRecordAudioPermission = true,
                isLivePhotoEnabled = true,
                isLivePhotoSupported = true,
            ),
        )
        assertFalse(
            CameraSessionPolicy.shouldCommitAudioCapture(
                isEpochActive = true,
                hasVideoEncoder = true,
                hasExistingAudioRecord = true,
                isAudioLoopActive = false,
                didStartRecording = true,
                isInVoiceCall = false,
                hasRecordAudioPermission = true,
                isLivePhotoEnabled = true,
                isLivePhotoSupported = true,
            ),
        )
        assertFalse(
            CameraSessionPolicy.shouldCommitAudioCapture(
                isEpochActive = true,
                hasVideoEncoder = true,
                hasExistingAudioRecord = false,
                isAudioLoopActive = true,
                didStartRecording = true,
                isInVoiceCall = false,
                hasRecordAudioPermission = true,
                isLivePhotoEnabled = true,
                isLivePhotoSupported = true,
            ),
        )
        assertFalse(
            CameraSessionPolicy.shouldCommitAudioCapture(
                isEpochActive = true,
                hasVideoEncoder = true,
                hasExistingAudioRecord = false,
                isAudioLoopActive = false,
                didStartRecording = false,
                isInVoiceCall = false,
                hasRecordAudioPermission = true,
                isLivePhotoEnabled = true,
                isLivePhotoSupported = true,
            ),
        )
        assertFalse(
            CameraSessionPolicy.shouldCommitAudioCapture(
                isEpochActive = true,
                hasVideoEncoder = true,
                hasExistingAudioRecord = false,
                isAudioLoopActive = false,
                didStartRecording = true,
                isInVoiceCall = false,
                hasRecordAudioPermission = false,
                isLivePhotoEnabled = true,
                isLivePhotoSupported = true,
            ),
        )
        assertFalse(
            CameraSessionPolicy.shouldCommitAudioCapture(
                isEpochActive = true,
                hasVideoEncoder = true,
                hasExistingAudioRecord = false,
                isAudioLoopActive = false,
                didStartRecording = true,
                isInVoiceCall = false,
                hasRecordAudioPermission = true,
                isLivePhotoEnabled = false,
                isLivePhotoSupported = true,
            ),
        )
        assertFalse(
            CameraSessionPolicy.shouldCommitAudioCapture(
                isEpochActive = true,
                hasVideoEncoder = true,
                hasExistingAudioRecord = false,
                isAudioLoopActive = false,
                didStartRecording = true,
                isInVoiceCall = false,
                hasRecordAudioPermission = true,
                isLivePhotoEnabled = true,
                isLivePhotoSupported = false,
            ),
        )
    }
}
