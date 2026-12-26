import CoreImage
import Foundation
import ImageIO
import UniformTypeIdentifiers
import XCTest
@testable import MumboCore
@testable import MumboUI

final class HDRAndLivePhotoTests: XCTestCase {
    private func makeSyntheticHDRGainMapJPEG(
        width: Int = 320,
        height: Int = 200,
        includeSensitiveMetadata: Bool = true
    ) throws -> Data {
        let p3 = CGColorSpace(name: CGColorSpace.displayP3)!
        let extP3 = CGColorSpace(name: CGColorSpace.extendedLinearDisplayP3)!
        let primaryCI = CIImage(color: CIColor(red: 0.25, green: 0.55, blue: 0.90, colorSpace: p3)!)
            .cropped(to: CGRect(x: 0, y: 0, width: width, height: height))
        let ctx = CIContext()
        let qKey = CIImageRepresentationOption(rawValue: kCGImageDestinationLossyCompressionQuality as String)
        let baseHDRData: Data?
        if #available(macOS 15.0, iOS 18.0, *) {
            let hdrCI = CIImage(color: CIColor(red: 1.8, green: 2.2, blue: 1.4, colorSpace: extP3)!)
                .cropped(to: CGRect(x: 0, y: 0, width: width, height: height))
            baseHDRData = ctx.jpegRepresentation(
                of: primaryCI,
                colorSpace: p3,
                options: [
                    .hdrImage: hdrCI,
                    qKey: 0.9
                ]
            )
        } else {
            let gainMapCI = CIImage(color: CIColor(red: 0.75, green: 0.75, blue: 0.75))
                .cropped(to: CGRect(x: 0, y: 0, width: max(1, width / 2), height: max(1, height / 2)))
            baseHDRData = ctx.jpegRepresentation(
                of: primaryCI,
                colorSpace: p3,
                options: [
                    .hdrGainMapImage: gainMapCI,
                    qKey: 0.9
                ]
            )
        }
        guard let baseHDR = baseHDRData else {
            throw MumboImageCompressionError.encodingFailed
        }
        guard includeSensitiveMetadata,
              let src = CGImageSourceCreateWithData(baseHDR as CFData, nil) else {
            return baseHDR
        }
        let out = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(out as CFMutableData, UTType.jpeg.identifier as CFString, 1, nil) else {
            return baseHDR
        }
        let injectedProps: [CFString: Any] = [
            kCGImageDestinationPreserveGainMap: true,
            kCGImagePropertyGPSDictionary: [
                kCGImagePropertyGPSLatitude: 37.7749,
                kCGImagePropertyGPSLongitude: 122.4194
            ],
            kCGImagePropertyExifDictionary: [
                kCGImagePropertyExifUserComment: "SYNTHETIC-SECRET-LOCATION"
            ],
            kCGImagePropertyIPTCDictionary: [
                kCGImagePropertyIPTCCaptionAbstract: "Synthetic caption"
            ],
            kCGImagePropertyTIFFDictionary: [
                kCGImagePropertyTIFFMake: "SyntheticCam"
            ]
        ]
        CGImageDestinationAddImageFromSource(dest, src, 0, injectedProps as CFDictionary)
        guard CGImageDestinationFinalize(dest) else {
            return baseHDR
        }
        return out as Data
    }

    private func makeSyntheticSDRPNG(width: Int = 120, height: Int = 90) throws -> Data {
        let p3 = CGColorSpace(name: CGColorSpace.sRGB)!
        let ci = CIImage(color: CIColor(red: 0.2, green: 0.6, blue: 0.8))
            .cropped(to: CGRect(x: 0, y: 0, width: width, height: height))
        guard let data = CIContext().pngRepresentation(of: ci, format: .RGBA8, colorSpace: p3, options: [:]) else {
            throw MumboImageCompressionError.encodingFailed
        }
        return data
    }

    func testCompressSyncPreservesHDRGainMapDisplayP3AndStripsAllPrivacyMetadata() throws {
        let hdrInput = try makeSyntheticHDRGainMapJPEG(width: 400, height: 240, includeSensitiveMetadata: true)
        XCTAssertTrue(MumboImageIODecoder.hasHDRGainMap(from: hdrInput, mimeType: "image/jpeg"))

        let compressed = try MumboImageCompressor.compressSync(
            data: hdrInput,
            filename: "sunset.heic",
            maxDimension: 200,
            maxBytes: 2 * 1024 * 1024,
            quality: 0.85,
            preserveHDRGainMap: true
        )

        XCTAssertTrue(compressed.isHDR)
        XCTAssertEqual(compressed.hdrFormat, "gain_map_jpeg")
        XCTAssertEqual(compressed.mimeType, "image/jpeg")
        XCTAssertEqual(compressed.filename, "sunset.jpg")
        XCTAssertLessThanOrEqual(max(compressed.width, compressed.height), 200)

        guard let outSource = CGImageSourceCreateWithData(compressed.data as CFData, nil) else {
            return XCTFail("Output data is not a valid image")
        }
        let hasAppleGM = CGImageSourceCopyAuxiliaryDataInfoAtIndex(outSource, 0, kCGImageAuxiliaryDataTypeHDRGainMap) != nil
        var hasISOGM = false
        if #available(macOS 15.0, iOS 18.0, *) {
            hasISOGM = CGImageSourceCopyAuxiliaryDataInfoAtIndex(outSource, 0, kCGImageAuxiliaryDataTypeISOGainMap) != nil
        }
        XCTAssertTrue(
            hasAppleGM || hasISOGM,
            "Compressed HDR JPEG must preserve embedded HDR Gain Map (Apple or ISO 21496-1)"
        )
        let outProps = (CGImageSourceCopyPropertiesAtIndex(outSource, 0, nil) as? [CFString: Any]) ?? [:]
        XCTAssertNil(outProps[kCGImagePropertyGPSDictionary], "GPS dictionary must be stripped")
        XCTAssertNil(outProps[kCGImagePropertyIPTCDictionary], "IPTC dictionary must be stripped")
        XCTAssertNil(outProps[kCGImagePropertyMakerAppleDictionary], "MakerApple dictionary must be stripped")
        if let exif = outProps[kCGImagePropertyExifDictionary] as? [CFString: Any] {
            XCTAssertNil(exif[kCGImagePropertyExifUserComment], "EXIF UserComment must be stripped")
        }
        if let tiff = outProps[kCGImagePropertyTIFFDictionary] as? [CFString: Any] {
            XCTAssertNil(tiff[kCGImagePropertyTIFFMake], "TIFF Make must be stripped")
            XCTAssertNil(tiff[kCGImagePropertyTIFFImageDescription], "TIFF ImageDescription must be stripped")
        }

        let decodedCG = CGImageSourceCreateImageAtIndex(outSource, 0, nil)
        XCTAssertEqual(decodedCG?.colorSpace?.name, CGColorSpace.displayP3)
    }

    func testCompressSyncStripsHDRWhenDisabledForE2EE() throws {
        let hdrInput = try makeSyntheticHDRGainMapJPEG(width: 160, height: 120, includeSensitiveMetadata: false)
        let compressed = try MumboImageCompressor.compressSync(
            data: hdrInput,
            filename: "secret.jpg",
            preserveHDRGainMap: false
        )
        XCTAssertFalse(compressed.isHDR)
        XCTAssertNil(compressed.hdrFormat)
        XCTAssertFalse(MumboImageIODecoder.hasHDRGainMap(from: compressed.data, mimeType: "image/jpeg"))
    }

    func testImageIODecoderProbesHDRAndDecodesGracefully() throws {
        let hdr = try makeSyntheticHDRGainMapJPEG(width: 160, height: 120, includeSensitiveMetadata: false)
        let sdr = try makeSyntheticSDRPNG(width: 120, height: 80)

        XCTAssertTrue(MumboImageIODecoder.hasHDRGainMap(from: hdr, mimeType: "image/jpeg"))
        XCTAssertFalse(MumboImageIODecoder.hasHDRGainMap(from: sdr, mimeType: "image/png"))
        XCTAssertFalse(MumboImageIODecoder.hasHDRGainMap(from: Data("not-an-image".utf8)))

        let hdrDecoded = MumboImageIODecoder.decodeThumbnail(from: hdr, maxPixelSize: 160, displayScale: 2.0, decodeHDR: true)
        XCTAssertNotNil(hdrDecoded)
        let sdrDecoded = MumboImageIODecoder.decodeThumbnail(from: sdr, maxPixelSize: 120, displayScale: 2.0, decodeHDR: false)
        XCTAssertNotNil(sdrDecoded)
        XCTAssertNil(MumboImageIODecoder.decodeThumbnail(from: Data("corrupt".utf8), maxPixelSize: 64, decodeHDR: true))
    }

    func testLivePhotoPairingAndFileExtensions() throws {
        XCTAssertEqual(MumboImageCompressor.fileExtension(forMIMEType: "video/quicktime"), "mov")
        XCTAssertEqual(MumboImageCompressor.fileExtension(forMIMEType: "video/mp4"), "mp4")

        let still = URL(fileURLWithPath: "/tmp/IMG_1234.HEIC")
        let mov = URL(fileURLWithPath: "/tmp/img_1234.mov")
        let orphanMov = URL(fileURLWithPath: "/tmp/OTHER_9999.MOV")
        let soloPng = URL(fileURLWithPath: "/tmp/chart.png")

        let partitioned = MumboLivePhotoPairing.partitionSelections([still, mov, orphanMov, soloPng])
        XCTAssertEqual(partitioned.livePhotos.count, 1)
        XCTAssertEqual(partitioned.livePhotos.first?.stillURL, still)
        XCTAssertEqual(partitioned.livePhotos.first?.videoURL, mov)
        XCTAssertEqual(partitioned.stillURLs, [soloPng])
        XCTAssertEqual(partitioned.unpairedVideoURLs, [orphanMov])

        let composer = MumboComposerLayout.partitionFileSelection([still, mov, orphanMov, soloPng])
        XCTAssertEqual(composer.supported, [still, mov, soloPng])
        XCTAssertEqual(composer.unsupported, [orphanMov])

        // Synthetic .pvt bundle detection
        let fm = FileManager.default
        let pvtDir = fm.temporaryDirectory.appendingPathComponent("synthetic-\(UUID().uuidString).pvt", isDirectory: true)
        try fm.createDirectory(at: pvtDir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: pvtDir) }
        let bundleStill = pvtDir.appendingPathComponent("frame.jpg")
        let bundleMov = pvtDir.appendingPathComponent("frame.mov")
        try Data([0xFF, 0xD8]).write(to: bundleStill)
        try Data([0x00, 0x00]).write(to: bundleMov)

        let pvt = MumboLivePhotoPairing.parsePVTBundle(at: pvtDir)
        XCTAssertEqual(pvt?.stillURL?.lastPathComponent, "frame.jpg")
        XCTAssertEqual(pvt?.videoURL?.lastPathComponent, "frame.mov")
    }

    func testLivePhotoPlaybackMutePolicyAndReset() {
        XCTAssertTrue(MumboLivePhotoPlaybackPolicy.defaultMuted(isVoiceCallActive: true, isAudioOutputMuted: false, isHoverTriggered: false))
        XCTAssertTrue(MumboLivePhotoPlaybackPolicy.defaultMuted(isVoiceCallActive: false, isAudioOutputMuted: true, isHoverTriggered: false))
        XCTAssertTrue(MumboLivePhotoPlaybackPolicy.defaultMuted(isVoiceCallActive: false, isAudioOutputMuted: false, isHoverTriggered: true))
        XCTAssertFalse(MumboLivePhotoPlaybackPolicy.defaultMuted(isVoiceCallActive: false, isAudioOutputMuted: false, isHoverTriggered: false))

        var state = MumboLivePhotoPlaybackState()
        state.beginPlayback(isVoiceCallActive: true, isAudioOutputMuted: false, isHoverTriggered: false)
        XCTAssertTrue(state.isPlaying)
        XCTAssertTrue(state.isMuted)

        state.toggleAudio()
        XCTAssertFalse(state.isMuted)
        XCTAssertTrue(state.hasExplicitUserUnmute)

        state.endPlayback()
        XCTAssertFalse(state.isPlaying)
        XCTAssertTrue(state.isMuted)
        XCTAssertFalse(state.hasExplicitUserUnmute)

        // Next playback during an active call must default muted again.
        state.beginPlayback(isVoiceCallActive: true, isAudioOutputMuted: false, isHoverTriggered: false)
        XCTAssertTrue(state.isMuted)
    }

    func testExpired410GoneTransitionsCacheEvictsDiskBlocksQuickLookAndNeverRetries() async throws {
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("mumbo-exp-test-\(UUID().uuidString)", isDirectory: true)
        let cache = AttachmentPrefetchCache(
            baseDirectory: tempDir,
            maxMemoryBytes: 1_048_576,
            maxDiskBytes: 2_097_152,
            registerTerminationObserver: false
        )
        defer {
            cache.clearAll()
            try? FileManager.default.removeItem(at: tempDir)
        }

        let attID = "att_expired_01"
        let sdr = try makeSyntheticSDRPNG(width: 64, height: 64)
        let stored = try cache.storeOriginalData(sdr, attachmentID: attID, mimeType: "image/png", pixelSize: CGSize(width: 64, height: 64))
        XCTAssertNotNil(stored)
        XCTAssertTrue(MumboQuickLookOpenGate.evaluate(state: cache.originalDownloadState(for: attID)).isAllowed)

        // Simulate 410 Gone transition via markExpired
        cache.markExpired(attachmentID: attID)
        XCTAssertEqual(cache.originalDownloadState(for: attID), .expired)
        XCTAssertEqual(MumboQuickLookOpenGate.evaluate(state: .expired), .blockedExpired)
        XCTAssertFalse(MumboQuickLookOpenGate.blockedExpired.isAllowed)
        if let stored {
            XCTAssertFalse(FileManager.default.fileExists(atPath: stored.path))
        }

        // Verify neither eager download nor explicit retry ever invokes loadData on expired attachment
        var loadCalls = 0
        cache.enqueueEagerOriginalDownloads(attachmentIDs: [attID]) { _, _ in
            loadCalls += 1
            return sdr
        }
        cache.retryOriginalDownload(attachmentID: attID) { _, _ in
            loadCalls += 1
            return sdr
        }
        try await Task.sleep(nanoseconds: 50_000_000)
        XCTAssertEqual(loadCalls, 0)

        // Also verify eager 410 Gone HTTP error transitions directly to .expired (never .failed)
        let attID2 = "att_expired_02"
        cache.enqueueEagerOriginalDownloads(attachmentIDs: [attID2]) { _, _ in
            throw MumboAPIError.httpError(statusCode: 410, code: "attachment_expired", message: "Attachment expired")
        }
        try await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertEqual(cache.originalDownloadState(for: attID2), .expired)
        XCTAssertFalse(cache.originalDownloadState(for: attID2).isFailed)
    }

    func testLiveVideoTempStoreUses0600PermissionsAndCleansUp() throws {
        let store = MumboLiveVideoTempStore()
        let url = try store.writeVideo(data: Data([0x00, 0x00, 0x00, 0x18]), attachmentID: "att_live_01", mimeType: "video/quicktime")
        XCTAssertTrue(FileManager.default.fileExists(atPath: url.path))
        let attrs = try FileManager.default.attributesOfItem(atPath: url.path)
        let perms = (attrs[.posixPermissions] as? NSNumber)?.intValue
        XCTAssertEqual(perms, 0o600)

        store.removeVideo(for: "att_live_01")
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
        store.cleanupAll()
    }

    func testWCAGAAContrastRatiosForBadgesAndExpiredCard() {
        func linearize(_ c: Double) -> Double {
            c <= 0.03928 ? c / 12.92 : pow((c + 0.055) / 1.055, 2.4)
        }
        func luminance(_ r: Double, _ g: Double, _ b: Double) -> Double {
            0.2126 * linearize(r) + 0.7152 * linearize(g) + 0.0722 * linearize(b)
        }
        func contrast(_ c1: (Double, Double, Double), _ c2: (Double, Double, Double)) -> Double {
            let l1 = luminance(c1.0, c1.1, c1.2)
            let l2 = luminance(c2.0, c2.1, c2.2)
            return (max(l1, l2) + 0.05) / (min(l1, l2) + 0.05)
        }

        // Expired card Light: title (0.22, 0.24, 0.28) on bg (0.94, 0.95, 0.96)
        let expLightTitle = contrast((0.22, 0.24, 0.28), (0.94, 0.95, 0.96))
        let expLightCaption = contrast((0.36, 0.38, 0.43), (0.94, 0.95, 0.96))
        // Expired card Dark: title (0.86, 0.88, 0.92) on bg (0.16, 0.17, 0.19)
        let expDarkTitle = contrast((0.86, 0.88, 0.92), (0.16, 0.17, 0.19))
        let expDarkCaption = contrast((0.68, 0.71, 0.77), (0.16, 0.17, 0.19))
        // LIVE / HDR badge worst case: white text over 0.56 black scrim over pure white photo
        let scrimOverWhite = (0.44, 0.44, 0.44)
        let badgeOnWhite = contrast((1.0, 1.0, 1.0), scrimOverWhite)

        XCTAssertGreaterThanOrEqual(expLightTitle, 4.5)
        XCTAssertGreaterThanOrEqual(expLightCaption, 4.5)
        XCTAssertGreaterThanOrEqual(expDarkTitle, 4.5)
        XCTAssertGreaterThanOrEqual(expDarkCaption, 4.5)
        XCTAssertGreaterThanOrEqual(badgeOnWhite, 4.5)
    }
}
