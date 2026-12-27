import CoreGraphics
import Foundation
import ImageIO
import MumboCore
import SwiftUI
import UniformTypeIdentifiers
import XCTest
@testable import MumboUI
#if canImport(AppKit)
import AppKit
import Quartz
#elseif canImport(UIKit)
import UIKit
#endif

final class QuickLookPreloadAndRetinaTests: XCTestCase {
    private var tempRootURL: URL!

    override func setUpWithError() throws {
        try super.setUpWithError()
        tempRootURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("mumbo-ql-retina-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempRootURL, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        if let tempRootURL {
            try? FileManager.default.removeItem(at: tempRootURL)
        }
        try super.tearDownWithError()
    }

    // MARK: - Synthetic Image Fixture Helpers

    private func makePNGData(width: Int, height: Int) throws -> Data {
        try makeImageData(width: width, height: height, utType: .png, exifOrientation: nil)
    }

    private func makeJPEGData(width: Int, height: Int, exifOrientation: Int? = nil) throws -> Data {
        try makeImageData(width: width, height: height, utType: .jpeg, exifOrientation: exifOrientation)
    }

    private func makeImageData(
        width: Int,
        height: Int,
        utType: UTType,
        exifOrientation: Int?
    ) throws -> Data {
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        guard let context = CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: width * 4,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else {
            throw NSError(domain: "QuickLookPreloadAndRetinaTests", code: 1)
        }
        context.setFillColor(red: 0.15, green: 0.55, blue: 0.90, alpha: 1.0)
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        context.setFillColor(red: 0.95, green: 0.35, blue: 0.25, alpha: 1.0)
        context.fill(CGRect(x: 0, y: 0, width: width / 2, height: height / 2))

        guard let cgImage = context.makeImage() else {
            throw NSError(domain: "QuickLookPreloadAndRetinaTests", code: 2)
        }

        let output = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(
            output as CFMutableData,
            utType.identifier as CFString,
            1,
            nil
        ) else {
            throw NSError(domain: "QuickLookPreloadAndRetinaTests", code: 3)
        }
        var properties: [CFString: Any] = [:]
        if let exifOrientation {
            properties[kCGImagePropertyOrientation] = exifOrientation
        }
        CGImageDestinationAddImage(destination, cgImage, properties.isEmpty ? nil : properties as CFDictionary)
        guard CGImageDestinationFinalize(destination) else {
            throw NSError(domain: "QuickLookPreloadAndRetinaTests", code: 4)
        }
        return output as Data
    }

    private func makeMetadata(
        id: String,
        mimeType: String = "image/png",
        width: Int = 1600,
        height: Int = 900,
        byteCount: Int = 1024
    ) -> MumboAttachment {
        MumboAttachment(
            id: id,
            mimeType: mimeType,
            width: width,
            height: height,
            sizeBytes: Int64(byteCount),
            url: "/api/v1/attachments/\(id)",
            thumbURL: "/api/v1/attachments/\(id)?variant=thumb",
            createdAt: "2026-12-25T00:00:00Z"
        )
    }

    // MARK: - MumboRetinaDecodeTarget Math

    func testRetinaDecodeTargetMathAndScaleClamping() {
        XCTAssertEqual(MumboRetinaDecodeTarget.normalizedScale(0), 1.0)
        XCTAssertEqual(MumboRetinaDecodeTarget.normalizedScale(-2), 1.0)
        XCTAssertEqual(MumboRetinaDecodeTarget.normalizedScale(.nan), 1.0)
        XCTAssertEqual(MumboRetinaDecodeTarget.normalizedScale(.infinity), 1.0)
        XCTAssertEqual(MumboRetinaDecodeTarget.normalizedScale(2.0), 2.0)
        XCTAssertEqual(MumboRetinaDecodeTarget.normalizedScale(3.0), 3.0)
        XCTAssertEqual(MumboRetinaDecodeTarget.normalizedScale(8.0), 4.0)

        let req1x = MumboRetinaDecodeTarget.requiredPixelSize(
            logicalSize: CGSize(width: 280.2, height: 157.5),
            displayScale: 1.0
        )
        XCTAssertEqual(req1x, CGSize(width: 281, height: 158))

        let req2x = MumboRetinaDecodeTarget.requiredPixelSize(
            logicalSize: CGSize(width: 280, height: 240),
            displayScale: 2.0
        )
        XCTAssertEqual(req2x, CGSize(width: 560, height: 480))
        XCTAssertEqual(
            MumboRetinaDecodeTarget.maxPixelDimension(
                logicalSize: CGSize(width: 280, height: 240),
                displayScale: 2.0
            ),
            560
        )

        let req3x = MumboRetinaDecodeTarget.requiredPixelSize(
            logicalSize: CGSize(width: 280, height: 240),
            displayScale: 3.0
        )
        XCTAssertEqual(req3x, CGSize(width: 840, height: 720))
        XCTAssertEqual(
            MumboRetinaDecodeTarget.maxPixelDimension(
                logicalSize: CGSize(width: 280, height: 240),
                displayScale: 3.0
            ),
            840
        )

        // Upgrade decisions
        XCTAssertTrue(
            MumboRetinaDecodeTarget.shouldUpgradeToOriginal(
                thumbPixelSize: CGSize(width: 320, height: 180),
                logicalSize: CGSize(width: 280, height: 157.5),
                displayScale: 2.0
            )
        )
        XCTAssertFalse(
            MumboRetinaDecodeTarget.shouldUpgradeToOriginal(
                thumbPixelSize: CGSize(width: 1200, height: 675),
                logicalSize: CGSize(width: 280, height: 157.5),
                displayScale: 2.0
            )
        )
        XCTAssertTrue(
            MumboRetinaDecodeTarget.shouldUpgradeToOriginal(
                thumbPixelSize: .zero,
                logicalSize: CGSize(width: 280, height: 240),
                displayScale: 2.0
            )
        )
        XCTAssertFalse(
            MumboRetinaDecodeTarget.shouldUpgradeToOriginal(
                thumbPixelSize: CGSize(width: 320, height: 180),
                logicalSize: .zero,
                displayScale: 2.0
            )
        )

        // Bucket quantization
        XCTAssertEqual(MumboRetinaDecodeTarget.maxPixelBucket(for: 0), 64)
        XCTAssertEqual(MumboRetinaDecodeTarget.maxPixelBucket(for: 560), 576)
        XCTAssertEqual(MumboRetinaDecodeTarget.maxPixelBucket(for: 512), 512)
    }

    // MARK: - MumboImageIODecoder

    func testImageIODecoderSizingEXIFOrientationAndCorruptInputs() throws {
        let pngData = try makePNGData(width: 1600, height: 900)
        XCTAssertEqual(
            MumboImageIODecoder.pixelDimensions(from: pngData, mimeType: "image/png"),
            CGSize(width: 1600, height: 900)
        )

        let pngURL = tempRootURL.appendingPathComponent("sample.png")
        try pngData.write(to: pngURL)
        XCTAssertEqual(
            MumboImageIODecoder.pixelDimensions(at: pngURL, mimeType: "image/png"),
            CGSize(width: 1600, height: 900)
        )

        // Downscale strictly to target pixel budget at 2x Retina scale.
        let decoded2x = try XCTUnwrap(
            MumboImageIODecoder.decodeThumbnail(
                from: pngData,
                maxPixelSize: 560,
                displayScale: 2.0,
                mimeType: "image/png"
            )
        )
        let pixels2x = try XCTUnwrap(MumboImageAspectSizer.pixelSize(of: decoded2x))
        XCTAssertEqual(pixels2x.width, 560, accuracy: 1)
        XCTAssertEqual(pixels2x.height, 315, accuracy: 1)
        #if os(macOS)
        XCTAssertEqual(decoded2x.size.width, 280, accuracy: 1)
        XCTAssertEqual(decoded2x.size.height, 157.5, accuracy: 1)
        #elseif os(iOS)
        XCTAssertEqual(decoded2x.scale, 2.0, accuracy: 0.01)
        #endif

        // MumboImageCompressor.decodeRetinaImage matches Retina sizing helper.
        let viaCompressor = try XCTUnwrap(
            MumboImageCompressor.decodeRetinaImage(
                from: pngData,
                logicalSize: CGSize(width: 280, height: 157.5),
                displayScale: 3.0,
                mimeType: "image/png"
            )
        )
        let pixels3x = try XCTUnwrap(MumboImageAspectSizer.pixelSize(of: viaCompressor))
        XCTAssertEqual(pixels3x.width, 840, accuracy: 1)
        XCTAssertEqual(pixels3x.height, 472, accuracy: 1)

        // EXIF orientation 6 (90° CW) swaps reported dimensions and transforms decoded bitmap.
        let rotatedJPEG = try makeJPEGData(width: 800, height: 400, exifOrientation: 6)
        XCTAssertEqual(
            MumboImageIODecoder.pixelDimensions(from: rotatedJPEG, mimeType: "image/jpeg"),
            CGSize(width: 400, height: 800)
        )
        let decodedRotated = try XCTUnwrap(
            MumboImageIODecoder.decodeThumbnail(
                from: rotatedJPEG,
                maxPixelSize: 400,
                displayScale: 2.0,
                mimeType: "image/jpeg"
            )
        )
        let rotatedPixels = try XCTUnwrap(MumboImageAspectSizer.pixelSize(of: decodedRotated))
        XCTAssertEqual(rotatedPixels.width, 200, accuracy: 2)
        XCTAssertEqual(rotatedPixels.height, 400, accuracy: 2)

        // Mismatched MIME hint falls back safely to container sniffing.
        XCTAssertEqual(
            MumboImageIODecoder.pixelDimensions(from: pngData, mimeType: "image/jpeg"),
            CGSize(width: 1600, height: 900)
        )

        // Corrupt / truncated / empty / missing inputs return nil safely.
        XCTAssertNil(MumboImageIODecoder.pixelDimensions(from: Data()))
        XCTAssertNil(MumboImageIODecoder.decodeThumbnail(from: Data(), maxPixelSize: 200))
        XCTAssertNil(MumboImageIODecoder.pixelDimensions(from: Data("not-an-image".utf8)))
        XCTAssertNil(MumboImageIODecoder.decodeThumbnail(from: Data([0x89, 0x50, 0x4E, 0x47]), maxPixelSize: 200))
        XCTAssertNil(MumboImageIODecoder.pixelDimensions(at: tempRootURL.appendingPathComponent("missing.png")))
        XCTAssertNil(MumboImageIODecoder.decodeThumbnail(at: tempRootURL.appendingPathComponent("missing.png"), maxPixelSize: 200))
    }

    // MARK: - AttachmentPrefetchCache Security, LRU, Coalescing & Cleanup

    func testPrefetchCacheEnforces0700Dir0600FilesAndSanitizesTraversalIDs() throws {
        let cache = AttachmentPrefetchCache(
            baseDirectory: tempRootURL,
            registerTerminationObserver: false,
            cleanupOnDeinit: true
        )
        let pngData = try makePNGData(width: 120, height: 80)

        let weirdID = "../../etc/passwd\0照片:quote\"name"
        let storedURL = try XCTUnwrap(
            try cache.storeOriginalData(pngData, attachmentID: weirdID, mimeType: "image/png")
        )
        let dirURL = try XCTUnwrap(cache.currentDirectoryURL)

        let dirAttrs = try FileManager.default.attributesOfItem(atPath: dirURL.path)
        XCTAssertEqual((dirAttrs[.posixPermissions] as? NSNumber)?.intValue, 0o700)

        let fileAttrs = try FileManager.default.attributesOfItem(atPath: storedURL.path)
        XCTAssertEqual((fileAttrs[.posixPermissions] as? NSNumber)?.intValue, 0o600)
        XCTAssertEqual(storedURL.pathExtension, "png")
        XCTAssertTrue(MumboPreviewFileExporter.isURLInsideDirectory(storedURL, directory: dirURL))
        XCTAssertFalse(storedURL.lastPathComponent.contains(".."))
        XCTAssertFalse(storedURL.lastPathComponent.contains("/"))

        // Distinct IDs that sanitize similarly must still map to distinct filenames.
        let nameA = AttachmentPrefetchCache.sanitizedCacheFilename(attachmentID: "../a", mimeType: "image/png")
        let nameB = AttachmentPrefetchCache.sanitizedCacheFilename(attachmentID: "./a", mimeType: "image/png")
        XCTAssertNotEqual(nameA, nameB)

        // Cached pixel size & transition image lookup succeed.
        XCTAssertEqual(cache.cachedOriginalPixelSize(for: weirdID), CGSize(width: 120, height: 80))
        XCTAssertNotNil(cache.cachedTransitionImage(for: weirdID, maxPixelSize: 120, displayScale: 2.0))

        cache.clearAll()
        XCTAssertFalse(FileManager.default.fileExists(atPath: storedURL.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: dirURL.path))
        XCTAssertEqual(cache.diskItemCount, 0)
        XCTAssertEqual(cache.memoryItemCount, 0)
    }

    func testPrefetchCacheMemoryAndDiskLRUEviction() throws {
        // Memory LRU byte cap holds at most 2 images of 10x10 RGBA (400 bytes each).
        let imgData = try makePNGData(width: 10, height: 10)
        let img1 = try XCTUnwrap(MumboImageIODecoder.decodeThumbnail(from: imgData, maxPixelSize: 10))
        let img2 = try XCTUnwrap(MumboImageIODecoder.decodeThumbnail(from: imgData, maxPixelSize: 10))
        let img3 = try XCTUnwrap(MumboImageIODecoder.decodeThumbnail(from: imgData, maxPixelSize: 10))

        let singleCost = MumboImageIODecoder.estimatedByteCount(of: img1)
        let cache = AttachmentPrefetchCache(
            baseDirectory: tempRootURL,
            maxMemoryBytes: singleCost * 2,
            maxMemoryItems: 10,
            maxDiskBytes: imgData.count * 2 + 16,
            maxDiskItems: 10,
            registerTerminationObserver: false,
            cleanupOnDeinit: true
        )

        cache.storeImage(img1, attachmentID: "a", variant: .original, maxPixelSize: 64)
        cache.storeImage(img2, attachmentID: "b", variant: .original, maxPixelSize: 64)
        // Promote "a" so "b" is LRU.
        XCTAssertNotNil(cache.cachedImage(attachmentID: "a", variant: .original, maxPixelSize: 64))
        cache.storeImage(img3, attachmentID: "c", variant: .original, maxPixelSize: 64)

        XCTAssertEqual(cache.memoryItemCount, 2)
        XCTAssertLessThanOrEqual(cache.memoryByteCount, singleCost * 2)
        XCTAssertNotNil(cache.cachedImage(attachmentID: "a", variant: .original, maxPixelSize: 64))
        XCTAssertNil(cache.cachedImage(attachmentID: "b", variant: .original, maxPixelSize: 64))
        XCTAssertNotNil(cache.cachedImage(attachmentID: "c", variant: .original, maxPixelSize: 64))

        // Disk LRU eviction deletes evicted file from disk.
        let url1 = try XCTUnwrap(try cache.storeOriginalData(imgData, attachmentID: "d1", mimeType: "image/png"))
        let url2 = try XCTUnwrap(try cache.storeOriginalData(imgData, attachmentID: "d2", mimeType: "image/png"))
        // Touch d1 so d2 becomes LRU.
        XCTAssertEqual(cache.cachedOriginalFileURL(for: "d1"), url1)
        let url3 = try XCTUnwrap(try cache.storeOriginalData(imgData, attachmentID: "d3", mimeType: "image/png"))

        XCTAssertEqual(cache.diskItemCount, 2)
        XCTAssertTrue(FileManager.default.fileExists(atPath: url1.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: url2.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: url3.path))

        // Single payload larger than maxDiskBytes is skipped without exceeding cap.
        let oversized = try makePNGData(width: 400, height: 400)
        XCTAssertGreaterThan(oversized.count, cache.maxDiskBytes)
        XCTAssertNil(try cache.storeOriginalData(oversized, attachmentID: "huge", mimeType: "image/png"))
        XCTAssertLessThanOrEqual(cache.diskByteCount, cache.maxDiskBytes)
    }

    func testPrefetchCacheCoalescesConcurrentRequestsAndProtectsForegroundWaiter() async throws {
        let cache = AttachmentPrefetchCache(
            baseDirectory: tempRootURL,
            registerTerminationObserver: false,
            cleanupOnDeinit: true
        )
        let pngData = try makePNGData(width: 240, height: 160)
        let counter = FetchCounter()

        let loader: (String, MumboAttachmentVariant) async throws -> Data = { _, _ in
            counter.increment()
            try await Task.sleep(nanoseconds: 80_000_000)
            return pngData
        }

        // Hover prefetch starts first, then foreground click joins the same in-flight request.
        let prefetchTask = cache.prefetchOriginal(
            attachmentID: "shared-1",
            metadata: makeMetadata(id: "shared-1", width: 240, height: 160),
            loadData: loader
        )
        async let foregroundURL = cache.loadOriginal(
            attachmentID: "shared-1",
            metadata: makeMetadata(id: "shared-1", width: 240, height: 160),
            loadData: loader
        )
        try? await Task.sleep(nanoseconds: 15_000_000)
        // Hover exit must NOT cancel the request while a foreground waiter is awaiting it.
        cache.cancelPrefetch(attachmentID: "shared-1")

        let fg = try await foregroundURL
        let pf = await prefetchTask.value
        XCTAssertNotNil(fg)
        XCTAssertEqual(fg, pf)
        XCTAssertEqual(counter.count, 1)
    }

    func testPrefetchCacheClearCancelsStaleTasksWithoutRecreatingFilesAndSweepsStaleDirs() async throws {
        let staleDir = tempRootURL
            .appendingPathComponent("\(AttachmentPrefetchCache.directoryPrefix)abandoned", isDirectory: true)
        try FileManager.default.createDirectory(at: staleDir, withIntermediateDirectories: true)
        let staleFile = staleDir.appendingPathComponent("old.png")
        try Data("stale".utf8).write(to: staleFile)
        try FileManager.default.setAttributes(
            [.modificationDate: Date().addingTimeInterval(-7200)],
            ofItemAtPath: staleDir.path
        )

        let cache = AttachmentPrefetchCache(
            baseDirectory: tempRootURL,
            registerTerminationObserver: false,
            cleanupOnDeinit: true
        )
        XCTAssertFalse(FileManager.default.fileExists(atPath: staleDir.path))

        let pngData = try makePNGData(width: 100, height: 100)
        let gate = AsyncGate()
        let prefetchTask = cache.prefetchOriginal(
            attachmentID: "stale-flight",
            metadata: makeMetadata(id: "stale-flight", width: 100, height: 100)
        ) { _, _ in
            await gate.wait()
            return pngData
        }

        try? await Task.sleep(nanoseconds: 15_000_000)
        cache.clearForChannelSwitch()
        await gate.open()
        let result = await prefetchTask.value

        XCTAssertNil(result)
        XCTAssertEqual(cache.diskItemCount, 0)
        XCTAssertNil(cache.currentDirectoryURL)

        // Verify server switch also wipes populated disk cache deterministically.
        let url = try XCTUnwrap(
            try cache.storeOriginalData(pngData, attachmentID: "srv-1", mimeType: "image/png")
        )
        let dir = try XCTUnwrap(cache.currentDirectoryURL)
        XCTAssertTrue(FileManager.default.fileExists(atPath: url.path))
        cache.clearForServerSwitch()
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: dir.path))
    }

    // MARK: - MacQuickLookPanelController Pre-Present Gate & Zero Flicker

    #if os(macOS)
    @MainActor
    func testMacQuickLookPrePresentGateAspectRatioAndPreloadedSiblings() async throws {
        final class SpyPanel: MacQuickLookPanelPointerTarget {
            var qlDataSourceObject: AnyObject?
            var qlDelegateObject: AnyObject?
            var presentCount = 0
            var reloadOnlyCount = 0
            var orderOutCount = 0
            var currentIndex = 0
            var lastPresentSnapshot: (itemCount: Int, selectedIndex: Int)?

            func orderOutPanel() {
                orderOutCount += 1
            }

            func updatePanelAfterPresent(selectIndex: Int) {
                presentCount += 1
                currentIndex = selectIndex
                let count = (qlDataSourceObject as? QLPreviewPanelDataSource)?.numberOfPreviewItems(in: nil) ?? 0
                lastPresentSnapshot = (itemCount: count, selectedIndex: selectIndex)
            }

            func currentPreviewIndex() -> Int? {
                currentIndex
            }

            func reloadPreviewItemsOnly(preservingIndex index: Int?) {
                reloadOnlyCount += 1
                if let index {
                    currentIndex = index
                }
            }
        }

        let cache = AttachmentPrefetchCache(
            baseDirectory: tempRootURL,
            registerTerminationObserver: false,
            cleanupOnDeinit: true
        )
        let controller = MacQuickLookPanelController(prefetchCache: cache)
        let spy = SpyPanel()
        controller.activePanelForTesting = { spy }

        // EXIF-rotated JPEG (raw 1600x900 rotated to 900x1600 portrait) + landscape sibling cached beforehand.
        let portraitJPEG = try makeJPEGData(width: 1600, height: 900, exifOrientation: 6)
        let landscapePNG = try makePNGData(width: 1200, height: 600)
        let siblingUncachedPNG = try makePNGData(width: 800, height: 800)

        // Pre-populate hover cache for img-a (portrait) and img-b (cached sibling).
        let cachedA = try XCTUnwrap(
            try cache.storeOriginalData(portraitJPEG, attachmentID: "img-a", mimeType: "image/jpeg")
        )
        _ = try cache.storeOriginalData(landscapePNG, attachmentID: "img-b", mimeType: "image/png")

        let metaByID: [String: MumboAttachment] = [
            "img-a": makeMetadata(id: "img-a", mimeType: "image/jpeg", width: 1600, height: 900),
            "img-b": makeMetadata(id: "img-b", mimeType: "image/png", width: 1200, height: 600),
            "img-c": makeMetadata(id: "img-c", mimeType: "image/png", width: 800, height: 800)
        ]

        let fetchCounts = FetchCounterByID()
        let siblingGate = AsyncGate()

        controller.present(
            attachmentIDs: ["img-a", "img-b", "img-c"],
            initialIndex: 0,
            metadataByID: metaByID
        ) { id, _ in
            fetchCounts.increment(id)
            if id == "img-c" {
                await siblingGate.wait()
                return siblingUncachedPNG
            }
            return landscapePNG
        }

        for _ in 0..<50 where spy.presentCount == 0 {
            try? await Task.sleep(nanoseconds: 10_000_000)
        }

        // Gate passed once with BOTH cached items ("img-a", "img-b") already present.
        XCTAssertEqual(spy.presentCount, 1)
        XCTAssertEqual(spy.lastPresentSnapshot?.itemCount, 2)
        XCTAssertEqual(spy.lastPresentSnapshot?.selectedIndex, 0)
        // Zero redundant downloads for cached img-a and img-b!
        XCTAssertEqual(fetchCounts.count(for: "img-a"), 0)
        XCTAssertEqual(fetchCounts.count(for: "img-b"), 0)
        XCTAssertTrue(FileManager.default.fileExists(atPath: cachedA.path))

        // Verify transitionImage & contentRect match true EXIF-oriented portrait aspect ratio (9:16).
        let item0 = try XCTUnwrap(controller.previewPanel(nil, previewItemAt: 0))
        var contentRect = NSRect(x: 0, y: 0, width: 100, height: 100)
        let returnedImage = controller.previewPanel(nil, transitionImageFor: item0, contentRect: &contentRect) as? NSImage
        XCTAssertNotNil(returnedImage)
        XCTAssertGreaterThan(contentRect.height, contentRect.width)
        XCTAssertEqual(contentRect.width / contentRect.height, 900.0 / 1600.0, accuracy: 0.01)

        // Release uncached sibling img-c and confirm single batched reload without re-presenting or index jump.
        await siblingGate.open()
        for _ in 0..<50 where controller.numberOfPreviewItems(in: nil) < 3 {
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertEqual(controller.numberOfPreviewItems(in: nil), 3)
        XCTAssertEqual(spy.presentCount, 1)
        XCTAssertEqual(spy.reloadOnlyCount, 1)
        XCTAssertEqual(spy.currentIndex, 0)

        // Channel switch clears panel, pointers, and prefetch cache deterministically.
        controller.resetForChannelSwitch()
        XCTAssertFalse(controller.isOpen)
        XCTAssertNil(spy.qlDataSourceObject)
        XCTAssertNil(spy.qlDelegateObject)
        XCTAssertEqual(cache.diskItemCount, 0)
        XCTAssertFalse(FileManager.default.fileExists(atPath: cachedA.path))
    }

    @MainActor
    func testMacQuickLookWaitsUntilUncachedOriginalReadyBeforePresenting() async throws {
        final class SpyPanel: MacQuickLookPanelPointerTarget {
            var qlDataSourceObject: AnyObject?
            var qlDelegateObject: AnyObject?
            var presentCount = 0
            var orderOutCount = 0
            func orderOutPanel() { orderOutCount += 1 }
            func updatePanelAfterPresent(selectIndex: Int) { presentCount += 1 }
        }

        let cache = AttachmentPrefetchCache(
            baseDirectory: tempRootURL,
            registerTerminationObserver: false,
            cleanupOnDeinit: true
        )
        let controller = MacQuickLookPanelController(prefetchCache: cache)
        let spy = SpyPanel()
        controller.activePanelForTesting = { spy }

        let pngData = try makePNGData(width: 1000, height: 500)
        let gate = AsyncGate()

        controller.present(
            attachmentIDs: ["slow-1"],
            initialIndex: 0,
            metadataByID: ["slow-1": makeMetadata(id: "slow-1", width: 1000, height: 500)]
        ) { _, _ in
            await gate.wait()
            return pngData
        }

        // While uncached download is in flight, card shows inline spinner and panel is NOT shown yet.
        try? await Task.sleep(nanoseconds: 25_000_000)
        XCTAssertEqual(controller.openingAttachmentID, "slow-1")
        XCTAssertEqual(spy.presentCount, 0)

        await gate.open()
        for _ in 0..<50 where spy.presentCount == 0 {
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertEqual(spy.presentCount, 1)
        XCTAssertNil(controller.openingAttachmentID)
        XCTAssertNotNil(cache.cachedOriginalFileURL(for: "slow-1"))

        controller.clearPrefetchCacheForServerSwitch()
        XCTAssertEqual(cache.diskItemCount, 0)
        XCTAssertNil(spy.qlDataSourceObject)
        XCTAssertNil(spy.qlDelegateObject)
    }

    @MainActor
    func testMacQuickLookOversizedPayloadDownloadsOnceWithoutDoubleFetch() async throws {
        final class SpyPanel: MacQuickLookPanelPointerTarget {
            var qlDataSourceObject: AnyObject?
            var qlDelegateObject: AnyObject?
            var presentCount = 0
            var orderOutCount = 0
            func orderOutPanel() { orderOutCount += 1 }
            func updatePanelAfterPresent(selectIndex: Int) { presentCount += 1 }
        }

        let oversizedPNG = try makePNGData(width: 600, height: 400)
        let cache = AttachmentPrefetchCache(
            baseDirectory: tempRootURL,
            maxDiskBytes: max(1, oversizedPNG.count / 4),
            registerTerminationObserver: false,
            cleanupOnDeinit: true
        )
        let controller = MacQuickLookPanelController(prefetchCache: cache)
        let spy = SpyPanel()
        controller.activePanelForTesting = { spy }

        let counter = FetchCounter()
        controller.present(
            attachmentIDs: ["huge-1"],
            initialIndex: 0,
            metadataByID: ["huge-1": makeMetadata(id: "huge-1", width: 600, height: 400, byteCount: oversizedPNG.count)]
        ) { _, _ in
            counter.increment()
            return oversizedPNG
        }

        for _ in 0..<50 where spy.presentCount == 0 {
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertEqual(spy.presentCount, 1)
        XCTAssertEqual(counter.count, 1)
        XCTAssertEqual(cache.diskItemCount, 0)

        let item0 = try XCTUnwrap(controller.previewPanel(nil, previewItemAt: 0))
        let exportedURL = try XCTUnwrap(item0.previewItemURL)
        XCTAssertTrue(FileManager.default.fileExists(atPath: exportedURL.path))

        controller.dismiss()
        XCTAssertFalse(FileManager.default.fileExists(atPath: exportedURL.path))
    }
    #endif

    func testStoreOriginalDataUnlocksOnErrorAndRequestIDCleanupNeverLeaks() async throws {
        // Passing a regular file as baseDirectory forces createDirectory to throw inside storeOriginalData.
        let blockingFile = tempRootURL.appendingPathComponent("not-a-dir")
        try Data("block".utf8).write(to: blockingFile)

        let failingCache = AttachmentPrefetchCache(
            baseDirectory: blockingFile,
            registerTerminationObserver: false,
            cleanupOnDeinit: true
        )
        let pngData = try makePNGData(width: 64, height: 64)
        XCTAssertThrowsError(
            try failingCache.storeOriginalData(pngData, attachmentID: "err-1", mimeType: "image/png")
        )
        // Must not deadlock on subsequent lock acquisitions.
        XCTAssertEqual(failingCache.diskItemCount, 0)
        XCTAssertNil(failingCache.cachedOriginalFileURL(for: "err-1"))
        failingCache.clearAll()

        // Oversized uncacheable result returns `.uncached(data)` and releases in-flight entry cleanly.
        let smallCache = AttachmentPrefetchCache(
            baseDirectory: tempRootURL,
            maxDiskBytes: max(1, pngData.count / 2),
            registerTerminationObserver: false,
            cleanupOnDeinit: true
        )
        let counter = FetchCounter()
        let firstOutcome = try await smallCache.loadOriginalResult(
            attachmentID: "big-req",
            metadata: makeMetadata(id: "big-req", width: 64, height: 64, byteCount: pngData.count)
        ) { _, _ in
            counter.increment()
            return pngData
        }
        guard case let .uncached(returnedData) = firstOutcome else {
            XCTFail("Expected .uncached outcome for oversized payload")
            return
        }
        XCTAssertEqual(returnedData, pngData)
        XCTAssertEqual(counter.count, 1)

        // Calling again must start a fresh request rather than hanging/leaking on a stale in-flight entry.
        let secondOutcome = try await smallCache.loadOriginalResult(
            attachmentID: "big-req",
            metadata: makeMetadata(id: "big-req", width: 64, height: 64, byteCount: pngData.count)
        ) { _, _ in
            counter.increment()
            return pngData
        }
        guard case .uncached = secondOutcome else {
            XCTFail("Expected .uncached outcome on second oversized request")
            return
        }
        XCTAssertEqual(counter.count, 2)
    }

    // MARK: - Issue #555 Eager Original Downloads, Gating, Retry & Cancellation

    func testEagerOriginalDownloadStartsDeduplicatesAndRespectsBoundedConcurrency() async throws {
        let cache = AttachmentPrefetchCache(
            baseDirectory: tempRootURL,
            maxConcurrentEagerDownloads: 2,
            registerTerminationObserver: false,
            cleanupOnDeinit: true
        )
        let pngData = try makePNGData(width: 240, height: 180)
        let gate = AsyncGate()
        let tracker = ConcurrencyTracker()
        let counter = FetchCounterByID()

        let stream = cache.stateChanges()
        let collector = StateChangeCollector()
        let observerTask = Task {
            for await change in stream {
                collector.append(change)
            }
        }

        // Enqueue 4 attachments with duplicates; max concurrency must stay <= 2.
        let ids = ["e-1", "e-2", "e-3", "e-4", "e-1", "e-2"]
        let meta = Dictionary(uniqueKeysWithValues: ["e-1", "e-2", "e-3", "e-4"].map { ($0, makeMetadata(id: $0)) })
        cache.enqueueEagerOriginalDownloads(attachmentIDs: ids, metadataByID: meta) { id, variant in
            XCTAssertEqual(variant, .original)
            counter.increment(id)
            tracker.enter()
            await gate.wait()
            tracker.leave()
            return pngData
        }

        // Immediately after enqueueing, all 4 attachments report `.downloading` (blocking Quick Look open).
        for id in ["e-1", "e-2", "e-3", "e-4"] {
            XCTAssertEqual(cache.originalDownloadState(for: id), .downloading)
            XCTAssertEqual(MumboQuickLookOpenGate.evaluate(state: cache.originalDownloadState(for: id)), .blockedDownloading)
        }

        // Wait briefly for the first wave to enter loader.
        for _ in 0..<50 where tracker.current < 2 {
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertLessThanOrEqual(tracker.peak, 2)
        XCTAssertEqual(cache.eagerActiveCount, 2)
        XCTAssertEqual(cache.eagerQueuedCount, 2)

        // Calling enqueue again while running must NOT duplicate downloads.
        cache.enqueueEagerOriginalDownloads(attachmentIDs: ["e-1", "e-3"], metadataByID: meta) { id, _ in
            counter.increment(id)
            return pngData
        }

        // Unhover (`cancelPrefetch`) MUST NOT cancel an eager download!
        cache.cancelPrefetch(attachmentID: "e-1")
        cache.cancelPrefetch(attachmentID: "e-2")

        await gate.open()

        for _ in 0..<100 where ["e-1", "e-2", "e-3", "e-4"].contains(where: { !cache.originalDownloadState(for: $0).isReady }) {
            try? await Task.sleep(nanoseconds: 10_000_000)
        }

        XCTAssertLessThanOrEqual(tracker.peak, 2)
        XCTAssertEqual(cache.eagerActiveCount, 0)
        XCTAssertEqual(cache.eagerQueuedCount, 0)

        for id in ["e-1", "e-2", "e-3", "e-4"] {
            XCTAssertEqual(counter.count(for: id), 1, "Expected exactly one eager download for \(id)")
            let state = cache.originalDownloadState(for: id)
            guard case let .ready(url) = state else {
                XCTFail("Expected .ready for \(id), got \(state)")
                return
            }
            XCTAssertEqual(MumboQuickLookOpenGate.evaluate(state: state), .allowed(url))
            let attrs = try FileManager.default.attributesOfItem(atPath: url.path)
            XCTAssertEqual((attrs[.posixPermissions] as? NSNumber)?.intValue, 0o600)
        }

        observerTask.cancel()
        let recorded = collector.snapshot()
        XCTAssertTrue(recorded.contains(where: { $0.attachmentID == "e-1" && $0.state == .downloading }))
        XCTAssertTrue(recorded.contains(where: { $0.attachmentID == "e-4" && $0.state.isReady }))
    }

    func testEagerOriginalDownloadFailureSuppressesAutoRetryAndSupportsExplicitRetry() async throws {
        let cache = AttachmentPrefetchCache(
            baseDirectory: tempRootURL,
            registerTerminationObserver: false,
            cleanupOnDeinit: true
        )
        let pngData = try makePNGData(width: 200, height: 120)
        let attempts = FetchCounter()

        // First attempt fails with a secret-like URL error; surfaced message must be sanitized.
        cache.enqueueEagerOriginalDownloads(
            attachmentIDs: ["flaky-1"],
            metadataByID: ["flaky-1": makeMetadata(id: "flaky-1")]
        ) { _, _ in
            attempts.increment()
            throw URLError(.timedOut, userInfo: [NSURLErrorFailingURLStringErrorKey: "https://example.invalid/api?token=TOP_SECRET"])
        }

        for _ in 0..<50 where !cache.originalDownloadState(for: "flaky-1").isFailed {
            try? await Task.sleep(nanoseconds: 10_000_000)
        }

        let failedState = cache.originalDownloadState(for: "flaky-1")
        guard case let .failed(reason) = failedState else {
            XCTFail("Expected .failed state, got \(failedState)")
            return
        }
        XCTAssertEqual(reason, "Request timed out")
        XCTAssertFalse(reason.contains("TOP_SECRET"))
        XCTAssertEqual(MumboQuickLookOpenGate.evaluate(state: failedState), .retryRequired(reason))
        XCTAssertEqual(attempts.count, 1)

        // Passive re-enqueue must NOT trigger an infinite retry loop.
        cache.enqueueEagerOriginalDownloads(
            attachmentIDs: ["flaky-1"],
            metadataByID: ["flaky-1": makeMetadata(id: "flaky-1")]
        ) { _, _ in
            attempts.increment()
            return pngData
        }
        try? await Task.sleep(nanoseconds: 25_000_000)
        XCTAssertEqual(attempts.count, 1)
        XCTAssertTrue(cache.originalDownloadState(for: "flaky-1").isFailed)

        // Explicit Retry succeeds and unlocks Quick Look immediately.
        cache.retryOriginalDownload(
            attachmentID: "flaky-1",
            metadata: makeMetadata(id: "flaky-1")
        ) { _, _ in
            attempts.increment()
            return pngData
        }

        for _ in 0..<50 where !cache.originalDownloadState(for: "flaky-1").isReady {
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertEqual(attempts.count, 2)
        XCTAssertTrue(cache.originalDownloadState(for: "flaky-1").isReady)
        XCTAssertTrue(MumboQuickLookOpenGate.evaluate(state: cache.originalDownloadState(for: "flaky-1")).isAllowed)
    }

    func testEagerOriginalDownloadCancelledCleanlyOnChannelSwitch() async throws {
        let cache = AttachmentPrefetchCache(
            baseDirectory: tempRootURL,
            maxConcurrentEagerDownloads: 1,
            registerTerminationObserver: false,
            cleanupOnDeinit: true
        )
        let pngData = try makePNGData(width: 120, height: 120)
        let gate = AsyncGate()

        cache.enqueueEagerOriginalDownloads(
            attachmentIDs: ["ch-1-a", "ch-1-b"],
            metadataByID: [:]
        ) { _, _ in
            await gate.wait()
            return pngData
        }

        try? await Task.sleep(nanoseconds: 20_000_000)
        XCTAssertEqual(cache.originalDownloadState(for: "ch-1-a"), .downloading)
        XCTAssertEqual(cache.originalDownloadState(for: "ch-1-b"), .downloading)

        // Channel switch cancels both active and queued eager downloads and clears state to `.idle`.
        cache.clearForChannelSwitch()
        XCTAssertEqual(cache.eagerActiveCount, 0)
        XCTAssertEqual(cache.eagerQueuedCount, 0)
        XCTAssertEqual(cache.originalDownloadState(for: "ch-1-a"), .idle)
        XCTAssertEqual(cache.originalDownloadState(for: "ch-1-b"), .idle)

        await gate.open()
        try? await Task.sleep(nanoseconds: 40_000_000)

        XCTAssertEqual(cache.diskItemCount, 0)
        XCTAssertNil(cache.currentDirectoryURL)
        XCTAssertEqual(cache.originalDownloadState(for: "ch-1-a"), .idle)
        XCTAssertEqual(cache.originalDownloadState(for: "ch-1-b"), .idle)
    }

    func testStaleEpochTrackerCannotClobberNewEpochActiveEagerEntry() async throws {
        let cache = AttachmentPrefetchCache(
            baseDirectory: tempRootURL,
            maxConcurrentEagerDownloads: 1,
            registerTerminationObserver: false,
            cleanupOnDeinit: true
        )
        let pngData = try makePNGData(width: 120, height: 120)
        let oldGate = AsyncGate()
        let newGate = AsyncGate()
        let newAttempts = FetchCounter()

        // Epoch 0: start eager download for "dup-id".
        cache.enqueueEagerOriginalDownloads(
            attachmentIDs: ["dup-id"],
            metadataByID: [:]
        ) { _, _ in
            await oldGate.wait()
            return pngData
        }
        try? await Task.sleep(nanoseconds: 20_000_000)
        XCTAssertEqual(cache.eagerActiveCount, 1)

        // Channel switch bumps epoch to 1 and immediately re-enqueues the same ID in epoch 1.
        cache.clearForChannelSwitch()
        XCTAssertEqual(cache.eagerActiveCount, 0)

        cache.enqueueEagerOriginalDownloads(
            attachmentIDs: ["dup-id"],
            metadataByID: [:]
        ) { _, _ in
            newAttempts.increment()
            await newGate.wait()
            return pngData
        }
        try? await Task.sleep(nanoseconds: 20_000_000)
        XCTAssertEqual(cache.eagerActiveCount, 1)
        XCTAssertEqual(newAttempts.count, 1)

        // Now let the cancelled epoch 0 tracker finish; it MUST NOT remove epoch 1's active entry!
        await oldGate.open()
        try? await Task.sleep(nanoseconds: 40_000_000)
        XCTAssertEqual(cache.eagerActiveCount, 1)
        XCTAssertEqual(cache.originalDownloadState(for: "dup-id"), .downloading)

        // Re-enqueueing in epoch 1 must still deduplicate (zero second download!).
        cache.enqueueEagerOriginalDownloads(
            attachmentIDs: ["dup-id"],
            metadataByID: [:]
        ) { _, _ in
            newAttempts.increment()
            return pngData
        }
        XCTAssertEqual(newAttempts.count, 1)

        // Finish epoch 1 cleanly.
        await newGate.open()
        for _ in 0..<50 where !cache.originalDownloadState(for: "dup-id").isReady {
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertEqual(cache.eagerActiveCount, 0)
        XCTAssertTrue(cache.originalDownloadState(for: "dup-id").isReady)
    }

    func testDiskLRUEvictionEmitsIdleDistinctFromDownloadingAndAllowsReDownload() async throws {
        let pngData = try makePNGData(width: 100, height: 100)
        let cache = AttachmentPrefetchCache(
            baseDirectory: tempRootURL,
            maxDiskBytes: pngData.count * 2 + 64,
            maxDiskItems: 1,
            registerTerminationObserver: false,
            cleanupOnDeinit: true
        )

        let stream = cache.stateChanges()
        let collector = StateChangeCollector()
        let observerTask = Task {
            for await change in stream {
                collector.append(change)
            }
        }

        // Store first item -> ready.
        _ = try cache.storeOriginalData(pngData, attachmentID: "evict-1", mimeType: "image/png")
        XCTAssertTrue(cache.originalDownloadState(for: "evict-1").isReady)

        // Storing second item evicts "evict-1" -> emits `.idle` (NOT `.downloading`).
        _ = try cache.storeOriginalData(pngData, attachmentID: "evict-2", mimeType: "image/png")
        XCTAssertEqual(cache.originalDownloadState(for: "evict-1"), .idle)
        XCTAssertFalse(cache.originalDownloadState(for: "evict-1").isDownloading)
        XCTAssertEqual(
            MumboQuickLookOpenGate.evaluate(state: cache.originalDownloadState(for: "evict-1")),
            .blockedNotReady
        )

        // Explicit retry / re-enqueue transitions evicted item `.idle -> .downloading -> .ready`.
        cache.retryOriginalDownload(attachmentID: "evict-1") { _, _ in pngData }
        for _ in 0..<50 where !cache.originalDownloadState(for: "evict-1").isReady {
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertTrue(cache.originalDownloadState(for: "evict-1").isReady)

        observerTask.cancel()
        let recorded = collector.snapshot()
        XCTAssertTrue(recorded.contains(where: { $0.attachmentID == "evict-1" && $0.state == .idle }))
        XCTAssertTrue(recorded.contains(where: { $0.attachmentID == "evict-1" && $0.state.isReady }))
    }

    #if os(macOS)
    @MainActor
    func testMacQuickLookBlocksUnreadyAndSpacebarWhileOpeningReadySynchronously() async throws {
        final class SpyPanel: MacQuickLookPanelPointerTarget {
            var qlDataSourceObject: AnyObject?
            var qlDelegateObject: AnyObject?
            var presentCount = 0
            var reloadOnlyCount = 0
            var currentIndex = 0
            var orderOutCount = 0
            func orderOutPanel() { orderOutCount += 1 }
            func updatePanelAfterPresent(selectIndex: Int) {
                presentCount += 1
                currentIndex = selectIndex
            }
            func currentPreviewIndex() -> Int? { currentIndex }
            func reloadPreviewItemsOnly(preservingIndex index: Int?) {
                reloadOnlyCount += 1
                if let index { currentIndex = index }
            }
        }

        let cache = AttachmentPrefetchCache(
            baseDirectory: tempRootURL,
            registerTerminationObserver: false,
            cleanupOnDeinit: true
        )
        let frameStore = MumboQuickLookFrameStore()
        let controller = MacQuickLookPanelController(prefetchCache: cache)
        controller.frameStore = frameStore
        let spy = SpyPanel()
        controller.activePanelForTesting = { spy }

        let pngData = try makePNGData(width: 800, height: 600)
        let counter = FetchCounter()

        // 1. Strict gate blocks `.idle` when `requireCachedOriginal: true`.
        controller.present(
            attachmentIDs: ["gated-1"],
            initialIndex: 0,
            metadataByID: ["gated-1": makeMetadata(id: "gated-1", width: 800, height: 600)],
            requireCachedOriginal: true
        ) { _, _ in
            counter.increment()
            return pngData
        }
        XCTAssertEqual(spy.presentCount, 0)
        XCTAssertEqual(counter.count, 0)

        // 2. Spacebar action blocks unready hovered image (returns `.blockedSpacebarTarget`, never `.openSpacebarTarget`).
        var stateMachine = MumboQuickLookStateMachine()
        stateMachine.setHovered("gated-1")
        let blockedKey = MacQuickLookPanelController.resolveLocalKeyAction(
            keyCode: 49,
            modifierFlags: [],
            ownsKeyWindow: true,
            panelIsKey: false,
            ownsPanelControl: false,
            isComposerFocused: false,
            isOtherTextInputFocused: false,
            hasMarkedText: false,
            stateMachine: stateMachine,
            isTargetAllowed: { id in
                MumboQuickLookOpenGate.evaluate(state: cache.originalDownloadState(for: id)).isAllowed
            }
        )
        XCTAssertEqual(blockedKey, .blockedSpacebarTarget("gated-1"))

        // 3. Populate cache for "gated-1" (ready) while sibling "gated-2" remains unready.
        _ = try cache.storeOriginalData(pngData, attachmentID: "gated-1", mimeType: "image/png")
        let allowedKey = MacQuickLookPanelController.resolveLocalKeyAction(
            keyCode: 49,
            modifierFlags: [],
            ownsKeyWindow: true,
            panelIsKey: false,
            ownsPanelControl: false,
            isComposerFocused: false,
            isOtherTextInputFocused: false,
            hasMarkedText: false,
            stateMachine: stateMachine,
            isTargetAllowed: { id in
                MumboQuickLookOpenGate.evaluate(state: cache.originalDownloadState(for: id)).isAllowed
            }
        )
        XCTAssertEqual(allowedKey, .openSpacebarTarget("gated-1"))

        // 4. Synchronous zero-wait open from local disk (no sleep needed!) + updates frameStore image.
        let siblingGate = AsyncGate()
        controller.present(
            attachmentIDs: ["gated-1", "gated-2"],
            initialIndex: 0,
            metadataByID: [
                "gated-1": makeMetadata(id: "gated-1", width: 800, height: 600),
                "gated-2": makeMetadata(id: "gated-2", width: 800, height: 600)
            ],
            requireCachedOriginal: true
        ) { _, _ in
            counter.increment()
            await siblingGate.wait()
            return pngData
        }
        XCTAssertEqual(spy.presentCount, 1)
        XCTAssertNil(controller.openingAttachmentID)
        XCTAssertEqual(controller.numberOfPreviewItems(in: nil), 1)
        XCTAssertNotNil(frameStore.image(for: "gated-1"))

        // Unblock background sibling load; verify zero re-present flicker.
        await siblingGate.open()
        for _ in 0..<50 where controller.numberOfPreviewItems(in: nil) < 2 {
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertEqual(controller.numberOfPreviewItems(in: nil), 2)
        XCTAssertEqual(spy.presentCount, 1)
        XCTAssertEqual(spy.reloadOnlyCount, 1)
        XCTAssertEqual(counter.count, 1) // Only sibling "gated-2" fetched!

        controller.dismiss()
    }

    @MainActor
    func testPreferredPanelContentSizeUses100PercentScaleAndClampsWithinScreenBounds() {
        let screen = CGSize(width: 1440, height: 900)

        let medium = MacQuickLookPanelController.preferredPanelContentSize(
            pixelSize: CGSize(width: 1200, height: 900),
            backingScale: 2.0,
            visibleScreenSize: screen
        )
        XCTAssertEqual(medium, CGSize(width: 600, height: 450))

        let oversized = MacQuickLookPanelController.preferredPanelContentSize(
            pixelSize: CGSize(width: 4000, height: 3000),
            backingScale: 2.0,
            visibleScreenSize: screen
        )
        XCTAssertEqual(oversized, CGSize(width: 936, height: 702))

        let tiny = MacQuickLookPanelController.preferredPanelContentSize(
            pixelSize: CGSize(width: 160, height: 120),
            backingScale: 2.0,
            visibleScreenSize: screen
        )
        XCTAssertEqual(tiny, CGSize(width: 360, height: 280))
    }

    @MainActor
    func testFrameStoreOwnerScopedUnregisterPreservesNewerLiveResolver() {
        final class OwnerBox {}
        let store = MumboQuickLookFrameStore()
        let oldOwner = OwnerBox()
        let newOwner = OwnerBox()

        let oldRect = CGRect(x: 100, y: 200, width: 180, height: 120)
        let newRect = CGRect(x: 100, y: 420, width: 220, height: 160)

        store.setFrameResolver(
            attachmentID: "shared-att",
            owner: ObjectIdentifier(oldOwner),
            fillsBounds: false,
            resolver: { oldRect }
        )
        store.setFrameResolver(
            attachmentID: "shared-att",
            owner: ObjectIdentifier(newOwner),
            fillsBounds: true,
            resolver: { newRect }
        )
        XCTAssertEqual(store.frameEntry(for: "shared-att").rect, newRect)
        XCTAssertTrue(store.frameEntry(for: "shared-att").fillsBounds)

        // Dismantling the old probe MUST NOT remove the newly mounted probe's entry.
        store.unregister(owner: ObjectIdentifier(oldOwner))
        XCTAssertEqual(store.frameEntry(for: "shared-att").rect, newRect)
        XCTAssertTrue(store.frameEntry(for: "shared-att").fillsBounds)

        // Dismantling the new probe removes its entry cleanly.
        store.unregister(owner: ObjectIdentifier(newOwner))
        XCTAssertEqual(store.frame(for: "shared-att"), .zero)
    }

    @MainActor
    func testFrameStoreDetachedOwnerFallsBackToNextAliveOrStaticAndOffscreenZeroBlocksFallback() {
        final class OwnerBox {}
        let store = MumboQuickLookFrameStore()
        let liveOwner = OwnerBox()
        let detachedOwner = OwnerBox()

        let staticRect = CGRect(x: 50, y: 60, width: 120, height: 90)
        let liveRect = CGRect(x: 200, y: 300, width: 200, height: 150)

        store.updateFrame(attachmentID: "att-1", frame: staticRect)
        store.setFrameResolver(
            attachmentID: "att-1",
            owner: ObjectIdentifier(liveOwner),
            fillsBounds: false,
            resolver: { liveRect }
        )
        // Detached probe returns `nil` -> skipped cleanly so live probe wins.
        store.setFrameResolver(
            attachmentID: "att-1",
            owner: ObjectIdentifier(detachedOwner),
            fillsBounds: true,
            resolver: { nil }
        )
        XCTAssertEqual(store.frame(for: "att-1"), liveRect)

        // Alive off-screen probe returns `.zero` (non-nil) -> MUST NOT fall back to stale static rect.
        let offscreenOwner = OwnerBox()
        store.updateFrame(attachmentID: "att-2", frame: staticRect)
        store.setFrameResolver(
            attachmentID: "att-2",
            owner: ObjectIdentifier(offscreenOwner),
            fillsBounds: false,
            resolver: { .zero }
        )
        XCTAssertEqual(store.frame(for: "att-2"), .zero)
    }

    @MainActor
    func testMacQuickLookSourceFrameAndTransitionImageRespectFillsBounds() {
        final class OwnerBox {}
        let store = MumboQuickLookFrameStore()
        let controller = MacQuickLookPanelController(prefetchCache: nil)
        controller.frameStore = store

        let srcImage = NSImage(size: CGSize(width: 800, height: 400))
        srcImage.lockFocus()
        NSColor.systemBlue.setFill()
        NSRect(origin: .zero, size: srcImage.size).fill()
        srcImage.unlockFocus()

        let cardRect = NSRect(x: 400, y: 300, width: 200, height: 200)
        let ownerStack = OwnerBox()
        store.setFrameResolver(
            attachmentID: "stack-card",
            owner: ObjectIdentifier(ownerStack),
            fillsBounds: true,
            resolver: { cardRect }
        )
        let stackItem = MacQuickLookPreviewItem(
            attachmentID: "stack-card",
            orderIndex: 0,
            fileURL: tempRootURL.appendingPathComponent("stack.png"),
            pixelSize: CGSize(width: 800, height: 400),
            transitionImage: srcImage
        )
        XCTAssertEqual(controller.previewPanel(nil, sourceFrameOnScreenFor: stackItem), cardRect)
        var stackContentRect = NSRect.zero
        let stackTransition = controller.previewPanel(nil, transitionImageFor: stackItem, contentRect: &stackContentRect) as? NSImage
        XCTAssertEqual(stackContentRect.size, cardRect.size)
        XCTAssertEqual(stackTransition?.size, cardRect.size)

        // Single `.scaledToFit()` card (`fillsBounds: false`) returns fitted rect centered inside bounds.
        let ownerSingle = OwnerBox()
        store.setFrameResolver(
            attachmentID: "single-card",
            owner: ObjectIdentifier(ownerSingle),
            fillsBounds: false,
            resolver: { cardRect }
        )
        let singleItem = MacQuickLookPreviewItem(
            attachmentID: "single-card",
            orderIndex: 0,
            fileURL: tempRootURL.appendingPathComponent("single.png"),
            pixelSize: CGSize(width: 800, height: 400),
            transitionImage: srcImage
        )
        let expectedFitted = NSRect(x: 400, y: 350, width: 200, height: 100)
        XCTAssertEqual(controller.previewPanel(nil, sourceFrameOnScreenFor: singleItem), expectedFitted)
        var singleContentRect = NSRect.zero
        _ = controller.previewPanel(nil, transitionImageFor: singleItem, contentRect: &singleContentRect)
        XCTAssertEqual(singleContentRect.size, expectedFitted.size)
    }

    @MainActor
    func testMacFrameProbeLiveScrollViewClipsOffscreenAndTracksAllImages() {
        let store = MumboQuickLookFrameStore()
        final class ChannelState: ObservableObject {
            @Published var channelID = "ch-1"
            @Published var ids = ["a0", "a1", "a2", "a3"]
        }
        struct ScrollHostView: View {
            @ObservedObject var state: ChannelState
            let store: MumboQuickLookFrameStore
            var body: some View {
                ScrollView {
                    VStack(spacing: 24) {
                        ForEach(state.ids, id: \.self) { id in
                            Color.blue
                                .frame(width: 180, height: 150)
                                .background {
                                    QuickLookThumbnailFrameProbe(
                                        attachmentID: id,
                                        frameStore: store,
                                        fillsBounds: true
                                    )
                                    .id("probe-\(id)")
                                }
                        }
                    }
                    .padding(16)
                }
                .id(state.channelID)
                .frame(width: 400, height: 320)
            }
        }

        let state = ChannelState()
        let window = NSWindow(
            contentRect: NSRect(x: 200, y: 200, width: 400, height: 320),
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: false
        )
        window.contentView = NSHostingView(rootView: ScrollHostView(state: state, store: store))
        window.orderFrontRegardless()
        defer { window.orderOut(nil) }

        RunLoop.main.run(until: Date().addingTimeInterval(0.25))

        let a0 = store.frame(for: "a0")
        let a1 = store.frame(for: "a1")
        let a3 = store.frame(for: "a3")
        XCTAssertGreaterThan(a0.width, 100)
        XCTAssertGreaterThan(a1.width, 100)
        XCTAssertGreaterThan(a0.minY, a1.minY, "Image 0 should sit above Image 1 in screen coordinates")
        // Image 3 (y ~ 538pt below top in a 320pt window) is completely scrolled off-screen -> .zero
        XCTAssertEqual(a3, .zero)

        // Simulate channel switch (without clearAll wiping newly mounted resolvers).
        state.channelID = "ch-2"
        state.ids = ["b0", "b1", "b2", "b3"]
        RunLoop.main.run(until: Date().addingTimeInterval(0.25))

        XCTAssertEqual(store.frame(for: "a0"), .zero)
        let b0 = store.frame(for: "b0")
        let b1 = store.frame(for: "b1")
        XCTAssertGreaterThan(b0.width, 100)
        XCTAssertGreaterThan(b1.width, 100)

        // Scroll down to reveal b2 and b3 -> b0 moves off-screen (.zero), b2/b3 report valid live rects.
        func findScrollView(in view: NSView) -> NSScrollView? {
            if let sv = view as? NSScrollView { return sv }
            for sub in view.subviews {
                if let found = findScrollView(in: sub) { return found }
            }
            return nil
        }
        if let cv = window.contentView, let sv = findScrollView(in: cv), let doc = sv.documentView {
            let bottomY = max(0, doc.frame.height - sv.contentView.bounds.height)
            sv.contentView.scroll(to: NSPoint(x: 0, y: bottomY))
            sv.reflectScrolledClipView(sv.contentView)
            RunLoop.main.run(until: Date().addingTimeInterval(0.15))
            XCTAssertEqual(store.frame(for: "b0"), .zero, "Scrolled-off top image should report .zero")
            let b2 = store.frame(for: "b2")
            let b3 = store.frame(for: "b3")
            XCTAssertGreaterThan(b2.width, 100)
            XCTAssertGreaterThan(b3.width, 100)
            XCTAssertGreaterThan(b2.minY, b3.minY, "b2 should sit above b3 in screen coordinates")
        } else {
            XCTFail("Expected NSScrollView inside SwiftUI ScrollView")
        }
    }
    #endif
}

private final class ConcurrencyTracker: @unchecked Sendable {
    private let lock = NSLock()
    private var active = 0
    private var maxActive = 0

    var current: Int {
        lock.lock()
        defer { lock.unlock() }
        return active
    }

    var peak: Int {
        lock.lock()
        defer { lock.unlock() }
        return maxActive
    }

    func enter() {
        lock.lock()
        active += 1
        maxActive = max(maxActive, active)
        lock.unlock()
    }

    func leave() {
        lock.lock()
        active = max(0, active - 1)
        lock.unlock()
    }
}

private final class StateChangeCollector: @unchecked Sendable {
    private let lock = NSLock()
    private var changes: [MumboOriginalDownloadStateChange] = []

    func append(_ change: MumboOriginalDownloadStateChange) {
        lock.lock()
        changes.append(change)
        lock.unlock()
    }

    func snapshot() -> [MumboOriginalDownloadStateChange] {
        lock.lock()
        defer { lock.unlock() }
        return changes
    }
}

private final class FetchCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var value = 0

    var count: Int {
        lock.lock()
        defer { lock.unlock() }
        return value
    }

    func increment() {
        lock.lock()
        value += 1
        lock.unlock()
    }
}

private final class FetchCounterByID: @unchecked Sendable {
    private let lock = NSLock()
    private var counts: [String: Int] = [:]

    func increment(_ id: String) {
        lock.lock()
        counts[id, default: 0] += 1
        lock.unlock()
    }

    func count(for id: String) -> Int {
        lock.lock()
        defer { lock.unlock() }
        return counts[id, default: 0]
    }
}

private actor AsyncGate {
    private var isOpen = false
    private var continuations: [CheckedContinuation<Void, Never>] = []

    func wait() async {
        if isOpen { return }
        await withCheckedContinuation { continuation in
            continuations.append(continuation)
        }
    }

    func open() {
        isOpen = true
        let pending = continuations
        continuations.removeAll()
        for continuation in pending {
            continuation.resume()
        }
    }
}
