import Foundation
import XCTest
@testable import MumboCore
@testable import MumboUI

final class MobileCameraLivePhotoTests: XCTestCase {
    private func makeAttachment(id: String, isLivePhoto: Bool) -> MumboAttachment {
        MumboAttachment(
            id: id,
            mimeType: "image/jpeg",
            width: 1200,
            height: 900,
            sizeBytes: 123_456,
            url: "/api/v1/attachments/\(id)",
            thumbURL: "/api/v1/attachments/\(id)?variant=thumb",
            createdAt: "2026-12-29T00:00:00Z",
            expiresAt: nil,
            encrypted: false,
            isHDR: false,
            hdrFormat: nil,
            mediaKind: isLivePhoto ? "live_photo" : "image",
            liveVideoMIMEType: isLivePhoto ? "video/quicktime" : nil,
            liveVideoSizeBytes: isLivePhoto ? 456_789 : nil,
            liveVideoETag: nil,
            liveVideoDurationMs: isLivePhoto ? 2_400 : nil,
            liveVideoURL: isLivePhoto ? "/api/v1/attachments/\(id)?variant=live_video" : nil
        )
    }

    func testStateMachineFullLifecycleAndFallbacks() {
        var model = LivePhotoCameraModel(isLivePhotoSupported: true, isChannelE2EE: false, isDirectMessage: false)
        XCTAssertEqual(model.phase, .idle)
        XCTAssertTrue(model.isLivePhotoEnabled)

        model.beginPermissionCheck()
        XCTAssertEqual(model.phase, .requestingPermission)

        model.resolvePermission(authorized: false, cameraAvailable: true)
        XCTAssertEqual(model.phase, .permissionDenied)

        model.resolvePermission(authorized: true, cameraAvailable: false)
        XCTAssertEqual(model.phase, .cameraUnavailable)

        model.resolvePermission(authorized: true, cameraAvailable: true)
        XCTAssertEqual(model.phase, .viewfinder)

        model.beginCapture()
        XCTAssertEqual(model.phase, .capturing)
        XCTAssertTrue(model.isCapturingTailFrames)

        model.finishTailFrames()
        XCTAssertFalse(model.isCapturingTailFrames)

        let still = Data([0xFF, 0xD8, 0xFF, 0xE0])
        let mov = Data([0x00, 0x00, 0x00, 0x18])
        model.completeCapture(
            stillData: still,
            filename: "photo-1.heic",
            companionVideoData: mov,
            companionVideoMIMEType: "video/quicktime",
            companionVideoDurationMs: 2_500
        )
        XCTAssertEqual(model.phase, .review)
        XCTAssertTrue(model.keepLivePhoto)
        XCTAssertTrue(model.canKeepLivePhotoInReview)

        // Retake returns cleanly to viewfinder and clears draft.
        model.retake()
        XCTAssertEqual(model.phase, .viewfinder)
        XCTAssertNil(model.capturedDraft)
        XCTAssertFalse(model.keepLivePhoto)

        // Re-capture and confirm.
        model.beginCapture()
        model.completeCapture(
            stillData: still,
            filename: "photo-2.heic",
            companionVideoData: mov,
            companionVideoMIMEType: "video/quicktime",
            companionVideoDurationMs: 1_800
        )
        let payload = model.confirm()
        XCTAssertEqual(model.phase, .confirmed)
        XCTAssertEqual(payload?.stillData, still)
        XCTAssertEqual(payload?.filename, "photo-2.heic")
        XCTAssertEqual(payload?.liveVideoData, mov)
        XCTAssertEqual(payload?.liveVideoMIMEType, "video/quicktime")
        XCTAssertEqual(payload?.isLivePhoto, true)

        // Dismiss clears confirmed state.
        model.dismiss()
        XCTAssertEqual(model.phase, .idle)
        XCTAssertNil(model.capturedDraft)
        XCTAssertNil(model.confirmedPayload)
    }

    func testFailCaptureAndCameraUnavailableResetTailFrames() {
        var model = LivePhotoCameraModel(isLivePhotoSupported: true)
        model.resolvePermission(authorized: true, cameraAvailable: true)
        model.beginCapture()
        XCTAssertTrue(model.isCapturingTailFrames)

        model.failCapture(noticeKey: "Camera unavailable")
        XCTAssertEqual(model.phase, .viewfinder)
        XCTAssertFalse(model.isCapturingTailFrames)
        XCTAssertEqual(model.lastNoticeKey, "Camera unavailable")

        model.beginCapture()
        model.markCameraUnavailable()
        XCTAssertEqual(model.phase, .cameraUnavailable)
        XCTAssertFalse(model.isCapturingTailFrames)
    }

    func testVoIPAudioSuppressionAndReviewMutePolicy() {
        // Active voice call always suppresses audio input and shows hint when Live is enabled.
        XCTAssertFalse(
            LivePhotoCameraPolicy.shouldAttachAudioInput(
                isVoiceCallActive: true,
                micAuthorized: true,
                isLivePhotoEnabled: true
            )
        )
        XCTAssertTrue(
            LivePhotoCameraPolicy.showsVoiceCallAudioMutedHint(
                isVoiceCallActive: true,
                isLivePhotoEnabled: true
            )
        )
        XCTAssertFalse(
            LivePhotoCameraPolicy.showsVoiceCallAudioMutedHint(
                isVoiceCallActive: true,
                isLivePhotoEnabled: false
            )
        )

        // No call + mic denied -> graceful video-only fallback (no audio input).
        XCTAssertFalse(
            LivePhotoCameraPolicy.shouldAttachAudioInput(
                isVoiceCallActive: false,
                micAuthorized: false,
                isLivePhotoEnabled: true
            )
        )
        // No call + mic authorized + Live ON -> audio input enabled.
        XCTAssertTrue(
            LivePhotoCameraPolicy.shouldAttachAudioInput(
                isVoiceCallActive: false,
                micAuthorized: true,
                isLivePhotoEnabled: true
            )
        )
        // Live OFF -> no audio input even when mic authorized and idle.
        XCTAssertFalse(
            LivePhotoCameraPolicy.shouldAttachAudioInput(
                isVoiceCallActive: false,
                micAuthorized: true,
                isLivePhotoEnabled: false
            )
        )

        // Review preview respects MumboLivePhotoPlaybackPolicy during voice call.
        var playback = MumboLivePhotoPlaybackState()
        playback.beginPlayback(isVoiceCallActive: true, isAudioOutputMuted: false, isHoverTriggered: false)
        XCTAssertTrue(playback.isPlaying)
        XCTAssertTrue(playback.isMuted)
        playback.endPlayback()
        XCTAssertFalse(playback.isPlaying)
        XCTAssertTrue(playback.isMuted)
    }

    func testLivePhotoToggleE2EEChannelStripsWhileDMAllows() {
        // E2EE channel defaults OFF and strips companion video even if supplied.
        var e2eeModel = LivePhotoCameraModel(
            isLivePhotoSupported: true,
            isChannelE2EE: true,
            isDirectMessage: false
        )
        XCTAssertTrue(e2eeModel.isEffectiveE2EEChannel)
        XCTAssertFalse(e2eeModel.canToggleLivePhoto)
        XCTAssertFalse(e2eeModel.isLivePhotoEnabled)
        XCTAssertFalse(e2eeModel.shouldCaptureLivePhoto)

        e2eeModel.toggleLivePhotoEnabled()
        XCTAssertFalse(e2eeModel.isLivePhotoEnabled)
        XCTAssertEqual(e2eeModel.lastNoticeKey, "Live Photo is disabled in end-to-end encrypted channels")

        e2eeModel.resolvePermission(authorized: true, cameraAvailable: true)
        e2eeModel.beginCapture()
        XCTAssertFalse(e2eeModel.isCapturingTailFrames)
        e2eeModel.completeCapture(
            stillData: Data([0xFF, 0xD8]),
            filename: "secret.jpg",
            companionVideoData: Data([0x01, 0x02, 0x03]),
            companionVideoMIMEType: "video/quicktime",
            companionVideoDurationMs: 1_500
        )
        XCTAssertFalse(e2eeModel.keepLivePhoto)
        XCTAssertFalse(e2eeModel.canKeepLivePhotoInReview)
        XCTAssertEqual(e2eeModel.lastNoticeKey, "Live Photo is disabled in end-to-end encrypted channels")
        let e2eePayload = e2eeModel.confirm()
        XCTAssertNil(e2eePayload?.liveVideoData)
        XCTAssertEqual(e2eePayload?.isLivePhoto, false)

        // Direct Message allows Live Photo even if isChannelE2EE flag happens to be true.
        var dmModel = LivePhotoCameraModel(
            isLivePhotoSupported: true,
            isChannelE2EE: true,
            isDirectMessage: true
        )
        XCTAssertFalse(dmModel.isEffectiveE2EEChannel)
        XCTAssertTrue(dmModel.canToggleLivePhoto)
        XCTAssertTrue(dmModel.isLivePhotoEnabled)
        dmModel.resolvePermission(authorized: true, cameraAvailable: true)
        dmModel.beginCapture()
        dmModel.completeCapture(
            stillData: Data([0xFF, 0xD8]),
            filename: "dm.heic",
            companionVideoData: Data([0x01, 0x02, 0x03]),
            companionVideoMIMEType: "video/quicktime",
            companionVideoDurationMs: 2_000
        )
        XCTAssertTrue(dmModel.keepLivePhoto)

        // User can strip companion video in Review before attaching.
        dmModel.toggleKeepLivePhoto()
        XCTAssertFalse(dmModel.keepLivePhoto)
        let stripped = dmModel.confirm()
        XCTAssertNil(stripped?.liveVideoData)
        XCTAssertEqual(stripped?.isLivePhoto, false)
    }

    func testFlashLensAndZoomClamping() {
        var model = LivePhotoCameraModel(isLivePhotoSupported: true)
        XCTAssertEqual(model.flashMode, .auto)
        model.cycleFlashMode()
        XCTAssertEqual(model.flashMode, .on)
        model.cycleFlashMode()
        XCTAssertEqual(model.flashMode, .off)
        model.cycleFlashMode()
        XCTAssertEqual(model.flashMode, .auto)

        XCTAssertEqual(model.lens, .back)
        model.setZoomFactor(4.0, min: 1.0, max: 6.0)
        XCTAssertEqual(model.zoomFactor, 4.0)
        model.flipLens()
        XCTAssertEqual(model.lens, .front)
        XCTAssertEqual(model.zoomFactor, 1.0)
        model.flipLens()
        XCTAssertEqual(model.lens, .back)

        // Clamping edge cases: min, max, over-cap, NaN, infinity, negative.
        XCTAssertEqual(LivePhotoCameraModel.clampZoomFactor(0.2, min: 1.0, max: 8.0), 1.0)
        XCTAssertEqual(LivePhotoCameraModel.clampZoomFactor(-5.0, min: 1.0, max: 8.0), 1.0)
        XCTAssertEqual(LivePhotoCameraModel.clampZoomFactor(.nan, min: 1.0, max: 8.0), 1.0)
        XCTAssertEqual(LivePhotoCameraModel.clampZoomFactor(.infinity, min: 1.0, max: 8.0), 1.0)
        XCTAssertEqual(LivePhotoCameraModel.clampZoomFactor(7.5, min: 1.0, max: 8.0), 7.5)
        XCTAssertEqual(LivePhotoCameraModel.clampZoomFactor(9.5, min: 1.0, max: 8.0), 8.0)
        XCTAssertEqual(LivePhotoCameraModel.clampZoomFactor(50.0, min: 1.0, max: 120.0), 10.0)
    }

    func testCompanionVideoValidationLimitsAndMIMEAllowlist() {
        XCTAssertEqual(
            LivePhotoCameraPolicy.validateCompanionVideo(
                byteCount: 15 * 1024 * 1024,
                durationMs: 6_000,
                mimeType: "video/quicktime"
            ),
            .accepted(mimeType: "video/quicktime", byteCount: 15 * 1024 * 1024, durationMs: 6_000)
        )
        XCTAssertEqual(
            LivePhotoCameraPolicy.validateCompanionVideo(
                byteCount: 256,
                durationMs: 2_500,
                mimeType: " VIDEO/MP4 "
            ),
            .accepted(mimeType: "video/mp4", byteCount: 256, durationMs: 2_500)
        )
        XCTAssertEqual(
            LivePhotoCameraPolicy.validateCompanionVideo(
                byteCount: 0,
                durationMs: 1_000,
                mimeType: "video/quicktime"
            ),
            .stripToStill(reason: .emptyData)
        )
        XCTAssertEqual(
            LivePhotoCameraPolicy.validateCompanionVideo(
                byteCount: 15 * 1024 * 1024 + 1,
                durationMs: 3_000,
                mimeType: "video/quicktime"
            ),
            .stripToStill(reason: .exceedsSizeLimit)
        )
        XCTAssertEqual(
            LivePhotoCameraPolicy.validateCompanionVideo(
                byteCount: 1024,
                durationMs: 6_001,
                mimeType: "video/quicktime"
            ),
            .stripToStill(reason: .exceedsDurationLimit)
        )
        XCTAssertEqual(
            LivePhotoCameraPolicy.validateCompanionVideo(
                byteCount: 1024,
                durationMs: 2_000,
                mimeType: "video/webm"
            ),
            .stripToStill(reason: .unsupportedMIMEType)
        )
        XCTAssertEqual(
            LivePhotoCameraPolicy.validateCompanionVideo(
                byteCount: 1024,
                durationMs: 2_000,
                mimeType: "video/quicktime",
                isEffectiveE2EEChannel: true
            ),
            .stripToStill(reason: .e2eeChannel)
        )
        XCTAssertEqual(
            LivePhotoCameraPolicy.validateCompanionVideo(
                data: Data([0x00, 0x00, 0x00, 0x18]),
                durationMs: 1_500,
                mimeType: "video/quicktime",
                isEffectiveE2EEChannel: true
            ),
            .stripToStill(reason: .e2eeChannel)
        )

        // Invalid companion video falls back gracefully to still-only in model.
        var model = LivePhotoCameraModel(isLivePhotoSupported: true)
        model.resolvePermission(authorized: true, cameraAvailable: true)
        model.beginCapture()
        model.completeCapture(
            stillData: Data([0xFF, 0xD8]),
            filename: "long.heic",
            companionVideoData: Data([0x01, 0x02]),
            companionVideoMIMEType: "video/quicktime",
            companionVideoDurationMs: 6_500
        )
        XCTAssertEqual(model.phase, .review)
        XCTAssertFalse(model.keepLivePhoto)
        XCTAssertNil(model.capturedDraft?.companionVideoData)
        XCTAssertEqual(model.lastNoticeKey, "Live Photo could not be saved; still photo kept.")
    }

    func testCaptureTempStorePermissionsAndDeterministicCleanup() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("mumbo-cam-test-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }

        do {
            let store = LivePhotoCaptureTempStore(baseDirectory: root)
            let url1 = try store.makeCaptureMovieURL(ext: "mov")
            let url2 = try store.makeCaptureMovieURL(ext: "mov")
            XCTAssertNotEqual(url1, url2)
            XCTAssertEqual(store.trackedFileCount, 2)
            // File must not exist yet for AVCapturePhotoSettings.livePhotoMovieFileURL.
            XCTAssertFalse(fm.fileExists(atPath: url1.path))

            guard let dir = store.currentDirectoryURL else {
                return XCTFail("Expected capture subdirectory to exist")
            }
            let dirAttrs = try fm.attributesOfItem(atPath: dir.path)
            XCTAssertEqual((dirAttrs[.posixPermissions] as? NSNumber)?.intValue, 0o700)

            try Data([0x00, 0x00, 0x00, 0x18]).write(to: url1)
            store.sealFile(at: url1)
            let fileAttrs = try fm.attributesOfItem(atPath: url1.path)
            XCTAssertEqual((fileAttrs[.posixPermissions] as? NSNumber)?.intValue, 0o600)

            // Defer-style single URL cleanup.
            func simulateDeferCleanup() {
                defer { store.cleanupCaptureURL(url1) }
                XCTAssertTrue(fm.fileExists(atPath: url1.path))
            }
            simulateDeferCleanup()
            XCTAssertFalse(fm.fileExists(atPath: url1.path))
            XCTAssertEqual(store.trackedFileCount, 1)

            try Data([0x00, 0x00]).write(to: url2)
            store.sealFile(at: url2)
            // Leaving scope exercises deinit cleanup of url2 and the 0700 directory.
            XCTAssertTrue(fm.fileExists(atPath: url2.path))
        }

        let remaining = try fm.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)
        XCTAssertTrue(remaining.isEmpty, "deinit must delete capture temp files and 0700 directory")
    }

    func testComposerMenuVisibilityAndCapacityRules() {
        XCTAssertTrue(LivePhotoCameraPolicy.showsTakePhotoMenuItem(isIOS: true, hasUploadImage: true))
        XCTAssertFalse(LivePhotoCameraPolicy.showsTakePhotoMenuItem(isIOS: false, hasUploadImage: true))
        XCTAssertFalse(LivePhotoCameraPolicy.showsTakePhotoMenuItem(isIOS: true, hasUploadImage: false))

        XCTAssertTrue(
            LivePhotoCameraPolicy.canUseTakePhotoMenuItem(
                isIOS: true, hasUploadImage: true, isJoined: true, isSending: false, remainingCapacity: 1
            )
        )
        XCTAssertFalse(
            LivePhotoCameraPolicy.canUseTakePhotoMenuItem(
                isIOS: true, hasUploadImage: true, isJoined: false, isSending: false, remainingCapacity: 3
            )
        )
        XCTAssertFalse(
            LivePhotoCameraPolicy.canUseTakePhotoMenuItem(
                isIOS: true, hasUploadImage: true, isJoined: true, isSending: true, remainingCapacity: 3
            )
        )
        XCTAssertFalse(
            LivePhotoCameraPolicy.canUseTakePhotoMenuItem(
                isIOS: true, hasUploadImage: true, isJoined: true, isSending: false, remainingCapacity: 0
            )
        )
    }

    func testPendingAttachmentQueueIsLivePhotoPersistenceAndAuthoritativeOverride() {
        var queue = MumboPendingAttachmentQueue(maxItems: 3)
        let localID = UUID()
        let item = queue.enqueue(
            channelID: "ch-1",
            filename: "live.heic",
            sourceData: Data([0xFF, 0xD8]),
            localID: localID,
            isLivePhoto: true
        )
        XCTAssertEqual(item?.isLivePhoto, true)
        XCTAssertTrue(
            LivePhotoCameraPolicy.shouldShowStagedLiveBadge(
                isQueuedLivePhoto: queue.item(for: localID)?.isLivePhoto ?? false,
                uploadedAttachment: queue.item(for: localID)?.status.uploadedAttachment
            )
        )

        XCTAssertTrue(queue.markUploading(localID: localID, channelID: "ch-1"))
        XCTAssertEqual(queue.item(for: localID)?.isLivePhoto, true)

        XCTAssertTrue(queue.markFailed(localID: localID, channelID: "ch-1", errorMessage: "Network lost"))
        XCTAssertEqual(queue.item(for: localID)?.isLivePhoto, true)

        let retried = queue.beginRetry(localID: localID, channelID: "ch-1")
        XCTAssertEqual(retried?.isLivePhoto, true)

        // When upload degrades to still (e.g. E2EE or failed video upload), badge disappears authoritatively.
        let stillAttachment = makeAttachment(id: "att_still", isLivePhoto: false)
        XCTAssertTrue(queue.markUploaded(localID: localID, channelID: "ch-1", attachment: stillAttachment))
        XCTAssertEqual(queue.item(for: localID)?.isLivePhoto, false)
        XCTAssertFalse(
            LivePhotoCameraPolicy.shouldShowStagedLiveBadge(
                isQueuedLivePhoto: true,
                uploadedAttachment: stillAttachment
            )
        )

        // When server confirms Live Photo, badge remains visible.
        let liveID = UUID()
        _ = queue.enqueue(channelID: "ch-1", filename: "live2.heic", sourceData: Data([0xFF, 0xD8]), localID: liveID, isLivePhoto: true)
        let liveAttachment = makeAttachment(id: "att_live", isLivePhoto: true)
        XCTAssertTrue(queue.markUploaded(localID: liveID, channelID: "ch-1", attachment: liveAttachment))
        XCTAssertEqual(queue.item(for: liveID)?.isLivePhoto, true)
        XCTAssertTrue(
            LivePhotoCameraPolicy.shouldShowStagedLiveBadge(
                isQueuedLivePhoto: false,
                uploadedAttachment: liveAttachment
            )
        )
    }

    func testActiveLivePillWCAGAAContrast() {
        func linearize(_ c: Double) -> Double {
            c <= 0.03928 ? c / 12.92 : pow((c + 0.055) / 1.055, 2.4)
        }
        func luminance(_ rgb: (Double, Double, Double)) -> Double {
            0.2126 * linearize(rgb.0) + 0.7152 * linearize(rgb.1) + 0.0722 * linearize(rgb.2)
        }
        func contrast(_ c1: (Double, Double, Double), _ c2: (Double, Double, Double)) -> Double {
            let l1 = luminance(c1)
            let l2 = luminance(c2)
            return (max(l1, l2) + 0.05) / (min(l1, l2) + 0.05)
        }

        let activeContrast = contrast(
            LivePhotoCameraTokens.activePillInkRGB,
            LivePhotoCameraTokens.activePillGoldRGB
        )
        XCTAssertGreaterThanOrEqual(activeContrast, 4.5)
        XCTAssertGreaterThan(activeContrast, 14.0)

        let inactiveWhiteOverScrim = contrast(
            (1.0, 1.0, 1.0),
            (
                1.0 - LivePhotoCameraTokens.inactivePillScrimOpacity,
                1.0 - LivePhotoCameraTokens.inactivePillScrimOpacity,
                1.0 - LivePhotoCameraTokens.inactivePillScrimOpacity
            )
        )
        XCTAssertGreaterThanOrEqual(inactiveWhiteOverScrim, 4.5)
    }

    func testRotationCoordinatorRebuildPolicy() {
        final class DummyLayer {}
        let layerA = DummyLayer()
        let layerB = DummyLayer()
        let idA = ObjectIdentifier(layerA)
        let idB = ObjectIdentifier(layerB)

        // Never build coordinator when preview layer is nil or device is absent.
        XCTAssertFalse(
            LivePhotoCameraPolicy.shouldRebuildRotationCoordinator(
                hasActiveDevice: true,
                currentLayerID: nil,
                coordinatedLayerID: nil
            )
        )
        XCTAssertFalse(
            LivePhotoCameraPolicy.shouldRebuildRotationCoordinator(
                hasActiveDevice: false,
                currentLayerID: idA,
                coordinatedLayerID: nil
            )
        )
        // First non-nil layer attachment with active device triggers build.
        XCTAssertTrue(
            LivePhotoCameraPolicy.shouldRebuildRotationCoordinator(
                hasActiveDevice: true,
                currentLayerID: idA,
                coordinatedLayerID: nil
            )
        )
        // Re-attaching the same layer and same device is a no-op.
        XCTAssertFalse(
            LivePhotoCameraPolicy.shouldRebuildRotationCoordinator(
                hasActiveDevice: true,
                currentLayerID: idA,
                coordinatedLayerID: idA,
                deviceChanged: false
            )
        )
        // Switching lens or attaching a new preview layer rebuilds coordinator.
        XCTAssertTrue(
            LivePhotoCameraPolicy.shouldRebuildRotationCoordinator(
                hasActiveDevice: true,
                currentLayerID: idA,
                coordinatedLayerID: idA,
                deviceChanged: true
            )
        )
        XCTAssertTrue(
            LivePhotoCameraPolicy.shouldRebuildRotationCoordinator(
                hasActiveDevice: true,
                currentLayerID: idB,
                coordinatedLayerID: idA,
                deviceChanged: false
            )
        )
    }

    func testCaptureFinalizationDoesNotStallOnPhotoError() {
        // Still waiting while didFinishCaptureFor has not fired.
        XCTAssertEqual(
            LivePhotoCameraPolicy.captureFinalizationDecision(
                captureFinished: false,
                hasPhotoError: true,
                hasStillData: false,
                expectsLiveMovie: true,
                movieFinished: false,
                hasMovieError: false
            ),
            .wait
        )
        // Photo error or missing still fails immediately even when live movie callback never arrived.
        XCTAssertEqual(
            LivePhotoCameraPolicy.captureFinalizationDecision(
                captureFinished: true,
                hasPhotoError: true,
                hasStillData: false,
                expectsLiveMovie: true,
                movieFinished: false,
                hasMovieError: false
            ),
            .failAndCleanupMovie
        )
        XCTAssertEqual(
            LivePhotoCameraPolicy.captureFinalizationDecision(
                captureFinished: true,
                hasPhotoError: false,
                hasStillData: false,
                expectsLiveMovie: true,
                movieFinished: false,
                hasMovieError: false
            ),
            .failAndCleanupMovie
        )
        // Valid still waiting for expected movie still waits cleanly.
        XCTAssertEqual(
            LivePhotoCameraPolicy.captureFinalizationDecision(
                captureFinished: true,
                hasPhotoError: false,
                hasStillData: true,
                expectsLiveMovie: true,
                movieFinished: false,
                hasMovieError: false
            ),
            .wait
        )
        // Movie error falls back to still-only instead of failing capture.
        XCTAssertEqual(
            LivePhotoCameraPolicy.captureFinalizationDecision(
                captureFinished: true,
                hasPhotoError: false,
                hasStillData: true,
                expectsLiveMovie: true,
                movieFinished: true,
                hasMovieError: true
            ),
            .completeStillOnly
        )
        // Healthy still + movie completes with movie validation.
        XCTAssertEqual(
            LivePhotoCameraPolicy.captureFinalizationDecision(
                captureFinished: true,
                hasPhotoError: false,
                hasStillData: true,
                expectsLiveMovie: true,
                movieFinished: true,
                hasMovieError: false
            ),
            .completeWithMovieCheck
        )
    }

    func testReviewPlaybackGestureTapAndLongPressDoNotConflict() {
        var gesture = LivePhotoReviewPlaybackGestureState()
        var playback = MumboLivePhotoPlaybackState()

        // Short tap toggles playback ON, then second tap toggles OFF cleanly.
        gesture.handleTap(canPlay: true, playback: &playback, isVoiceCallActive: false, isAudioOutputMuted: false)
        XCTAssertTrue(playback.isPlaying)
        XCTAssertFalse(gesture.didActivateLongPress)

        gesture.handleTap(canPlay: true, playback: &playback, isVoiceCallActive: false, isAudioOutputMuted: false)
        XCTAssertFalse(playback.isPlaying)

        // Long press holds playback active (muted during voice call); tap during hold is ignored; release stops it.
        gesture.handleLongPressHeld(canPlay: true, playback: &playback, isVoiceCallActive: true, isAudioOutputMuted: false)
        XCTAssertTrue(playback.isPlaying)
        XCTAssertTrue(playback.isMuted)
        XCTAssertTrue(gesture.didActivateLongPress)

        gesture.handleTap(canPlay: true, playback: &playback, isVoiceCallActive: true, isAudioOutputMuted: false)
        XCTAssertTrue(playback.isPlaying, "Tap callback must not interrupt active long-press hold")

        gesture.handleLongPressEnded(playback: &playback)
        XCTAssertFalse(playback.isPlaying)
        XCTAssertFalse(gesture.didActivateLongPress)

        // Disabled playback ignores both tap and long press.
        gesture.handleTap(canPlay: false, playback: &playback, isVoiceCallActive: false, isAudioOutputMuted: false)
        gesture.handleLongPressHeld(canPlay: false, playback: &playback, isVoiceCallActive: false, isAudioOutputMuted: false)
        XCTAssertFalse(playback.isPlaying)
        XCTAssertFalse(gesture.didActivateLongPress)
    }

    func testCompanionVideoFileSizePrecheckHelper() throws {
        XCTAssertEqual(LivePhotoCameraPolicy.maxCompanionVideoBytes, 15 * 1024 * 1024)
        XCTAssertEqual(LivePhotoCameraPolicy.maxCompanionVideoBytes, MumboAttachmentUploadLimits.maxLiveVideoBytes)

        let fm = FileManager.default
        let dir = fm.temporaryDirectory.appendingPathComponent("mumbo-cam-size-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: dir) }

        // Non-file URL, missing file, and directory all fail closed to .emptyData.
        let remoteURL = try XCTUnwrap(URL(string: "https://example.com/clip.mov"))
        XCTAssertEqual(LivePhotoCameraPolicy.precheckCompanionVideoFileSize(at: remoteURL), .stripToStill(reason: .emptyData))
        let missingURL = dir.appendingPathComponent("missing.mov")
        XCTAssertEqual(LivePhotoCameraPolicy.precheckCompanionVideoFileSize(at: missingURL), .stripToStill(reason: .emptyData))
        XCTAssertEqual(LivePhotoCameraPolicy.precheckCompanionVideoFileSize(at: dir), .stripToStill(reason: .emptyData))

        // Empty (0 byte) file fails closed.
        let emptyURL = dir.appendingPathComponent("empty.mov")
        try Data().write(to: emptyURL)
        XCTAssertEqual(LivePhotoCameraPolicy.precheckCompanionVideoFileSize(at: emptyURL), .stripToStill(reason: .emptyData))

        // Exact 15 MiB ceiling succeeds (sparse file via truncate avoids 15 MiB RAM allocation).
        let exactLimit = LivePhotoCameraPolicy.maxCompanionVideoBytes
        let exactURL = dir.appendingPathComponent("exact.mov")
        fm.createFile(atPath: exactURL.path, contents: nil)
        let exactHandle = try FileHandle(forWritingTo: exactURL)
        try exactHandle.truncate(atOffset: UInt64(exactLimit))
        try exactHandle.close()
        XCTAssertEqual(LivePhotoCameraPolicy.precheckCompanionVideoFileSize(at: exactURL), .valid(byteCount: exactLimit))

        // 15 MiB + 1 byte fails closed to .exceedsSizeLimit.
        let overURL = dir.appendingPathComponent("over.mov")
        fm.createFile(atPath: overURL.path, contents: nil)
        let overHandle = try FileHandle(forWritingTo: overURL)
        try overHandle.truncate(atOffset: UInt64(exactLimit + 1))
        try overHandle.close()
        XCTAssertEqual(LivePhotoCameraPolicy.precheckCompanionVideoFileSize(at: overURL), .stripToStill(reason: .exceedsSizeLimit))
    }

    func testDynamicVoiceCallActiveTransitions() {
        var model = LivePhotoCameraModel(isLivePhotoSupported: true, isVoiceCallActive: false)
        model.resolvePermission(authorized: true, cameraAvailable: true)

        // Initially idle: audio input allowed, muted hint hidden.
        XCTAssertFalse(model.isVoiceCallActive)
        XCTAssertTrue(
            LivePhotoCameraPolicy.shouldAttachAudioInput(
                isVoiceCallActive: model.isVoiceCallActive,
                micAuthorized: true,
                isLivePhotoEnabled: model.shouldCaptureLivePhoto
            )
        )
        XCTAssertFalse(model.showsVoiceCallAudioMutedHint)

        // Transition false -> true: audio input detached, muted hint shown in viewfinder.
        model.updateVoiceCallActive(true)
        XCTAssertTrue(model.isVoiceCallActive)
        XCTAssertFalse(
            LivePhotoCameraPolicy.shouldAttachAudioInput(
                isVoiceCallActive: model.isVoiceCallActive,
                micAuthorized: true,
                isLivePhotoEnabled: model.shouldCaptureLivePhoto
            )
        )
        XCTAssertTrue(model.showsVoiceCallAudioMutedHint)

        // Review follows keepLivePhoto while voice call is active.
        model.beginCapture()
        model.completeCapture(
            stillData: Data([0xFF, 0xD8]),
            filename: "voip.heic",
            companionVideoData: Data([0x00, 0x00, 0x00, 0x18]),
            companionVideoMIMEType: "video/quicktime",
            companionVideoDurationMs: 1_500
        )
        XCTAssertTrue(model.showsVoiceCallAudioMutedHint)
        model.toggleKeepLivePhoto()
        XCTAssertFalse(model.showsVoiceCallAudioMutedHint)
        model.toggleKeepLivePhoto()
        XCTAssertTrue(model.showsVoiceCallAudioMutedHint)

        // Transition true -> false: audio input eligible again, muted hint cleared.
        model.retake()
        model.updateVoiceCallActive(false)
        XCTAssertFalse(model.isVoiceCallActive)
        XCTAssertTrue(
            LivePhotoCameraPolicy.shouldAttachAudioInput(
                isVoiceCallActive: model.isVoiceCallActive,
                micAuthorized: true,
                isLivePhotoEnabled: model.shouldCaptureLivePhoto
            )
        )
        XCTAssertFalse(model.showsVoiceCallAudioMutedHint)
    }
}
