import CoreGraphics
import Foundation
import ImageIO
import MumboCore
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
