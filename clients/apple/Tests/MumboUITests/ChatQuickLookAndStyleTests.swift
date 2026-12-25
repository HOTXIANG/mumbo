import Foundation
import MumboCore
import SwiftUI
import XCTest
@testable import MumboUI

final class ChatQuickLookAndStyleTests: XCTestCase {
    private var tempRootURL: URL!

    override func setUpWithError() throws {
        try super.setUpWithError()
        tempRootURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("mumbo-chat-ql-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempRootURL, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        if let tempRootURL {
            try? FileManager.default.removeItem(at: tempRootURL)
        }
        try super.tearDownWithError()
    }

    // MARK: - Aspect-Ratio Fitting

    func testFittedSizePreservesLandscapePortraitAndSquareRatios() {
        let landscape = MumboImageAspectSizer.fittedSize(width: 1920, height: 1080)
        XCTAssertEqual(landscape.width, 280, accuracy: 0.01)
        XCTAssertEqual(landscape.height, 157.5, accuracy: 0.01)
        XCTAssertEqual(landscape.width / landscape.height, 1920.0 / 1080.0, accuracy: 0.001)

        let portrait = MumboImageAspectSizer.fittedSize(width: 1080, height: 1920)
        XCTAssertEqual(portrait.width, 135, accuracy: 0.01)
        XCTAssertEqual(portrait.height, 240, accuracy: 0.01)
        XCTAssertEqual(portrait.width / portrait.height, 1080.0 / 1920.0, accuracy: 0.001)

        let square = MumboImageAspectSizer.fittedSize(width: 1000, height: 1000)
        XCTAssertEqual(square.width, 240, accuracy: 0.01)
        XCTAssertEqual(square.height, 240, accuracy: 0.01)
    }

    func testFittedSizeHandlesPanoramicAndTallExtremesAndMinTapTarget() {
        let panoramic = MumboImageAspectSizer.fittedSize(width: 4000, height: 200)
        XCTAssertEqual(panoramic.width, 280, accuracy: 0.01)
        XCTAssertEqual(panoramic.height, 14, accuracy: 0.01)
        XCTAssertEqual(panoramic.width / panoramic.height, 20.0, accuracy: 0.001)

        let panoramicCard = MumboImageAspectSizer.cardSize(width: 4000, height: 200)
        XCTAssertEqual(panoramicCard.width, 280, accuracy: 0.01)
        XCTAssertGreaterThanOrEqual(panoramicCard.height, MumboImageAspectSizer.minTapDimension)

        let tall = MumboImageAspectSizer.fittedSize(width: 200, height: 4000)
        XCTAssertEqual(tall.width, 12, accuracy: 0.01)
        XCTAssertEqual(tall.height, 240, accuracy: 0.01)
        XCTAssertEqual(tall.width / tall.height, 0.05, accuracy: 0.001)

        let tallCard = MumboImageAspectSizer.cardSize(width: 200, height: 4000)
        XCTAssertGreaterThanOrEqual(tallCard.width, MumboImageAspectSizer.minTapDimension)
        XCTAssertEqual(tallCard.height, 240, accuracy: 0.01)
    }

    func testFittedSizeDoesNotUpscaleSmallImagesByDefault() {
        let small = MumboImageAspectSizer.fittedSize(width: 120, height: 80)
        XCTAssertEqual(small.width, 120, accuracy: 0.01)
        XCTAssertEqual(small.height, 80, accuracy: 0.01)

        let upscaled = MumboImageAspectSizer.fittedSize(width: 120, height: 80, allowUpscale: true)
        XCTAssertEqual(upscaled.width, 280, accuracy: 0.01)
        XCTAssertEqual(upscaled.height, 280.0 * (80.0 / 120.0), accuracy: 0.01)
    }

    func testFittedSizeGuardsAgainstInvalidDimensionsAndBounds() {
        let invalidPairs: [(CGFloat, CGFloat)] = [
            (0, 100),
            (100, 0),
            (-50, 200),
            (200, -50),
            (.nan, 100),
            (100, .nan),
            (.infinity, 100),
            (100, -.infinity)
        ]

        for (w, h) in invalidPairs {
            let result = MumboImageAspectSizer.fittedSize(width: w, height: h)
            XCTAssertTrue(result.width.isFinite && result.width > 0, "Expected finite positive width for (\(w), \(h))")
            XCTAssertTrue(result.height.isFinite && result.height > 0, "Expected finite positive height for (\(w), \(h))")
            XCTAssertLessThanOrEqual(result.width, MumboImageAspectSizer.defaultMaxWidth)
            XCTAssertLessThanOrEqual(result.height, MumboImageAspectSizer.defaultMaxHeight)
        }

        let badBounds = MumboImageAspectSizer.fittedSize(
            width: 800,
            height: 600,
            maxWidth: .nan,
            maxHeight: -10
        )
        XCTAssertTrue(badBounds.width.isFinite && badBounds.width > 0)
        XCTAssertTrue(badBounds.height.isFinite && badBounds.height > 0)
        XCTAssertEqual(badBounds.width / badBounds.height, 800.0 / 600.0, accuracy: 0.001)
    }

    func testResolvedSourceSizePrefersValidMetadata() {
        let validMeta = MumboAttachment(
            id: "att-valid",
            mimeType: "image/png",
            width: 640,
            height: 960,
            sizeBytes: 1000,
            url: "/api/v1/attachments/att-valid",
            thumbURL: "/api/v1/attachments/att-valid?variant=thumb",
            createdAt: "2026-12-25T00:00:00Z"
        )
        XCTAssertEqual(
            MumboImageAspectSizer.resolvedSourceSize(metadata: validMeta, decodedImage: nil),
            CGSize(width: 640, height: 960)
        )

        let zeroMeta = MumboAttachment(
            id: "att-zero",
            mimeType: "image/png",
            width: 0,
            height: 0,
            sizeBytes: 1000,
            url: "/api/v1/attachments/att-zero",
            thumbURL: "/api/v1/attachments/att-zero?variant=thumb",
            createdAt: "2026-12-25T00:00:00Z"
        )
        XCTAssertNil(MumboImageAspectSizer.resolvedSourceSize(metadata: zeroMeta, decodedImage: nil))
    }

    // MARK: - Safe Temporary Preview File Exporter

    func testExporterCreatesScoped0700DirectoryAnd0600FilesWithMIMEMatchedExtensions() throws {
        let exporter = MumboPreviewFileExporter(
            baseDirectory: tempRootURL,
            registerTerminationObserver: false
        )
        let payload = Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A])

        let cases: [(String, String?)] = [
            ("png", "image/png"),
            ("jpg", "image/jpeg"),
            ("gif", "image/gif"),
            ("webp", "image/webp"),
            ("heic", "image/heic"),
            ("tiff", "image/tiff"),
            ("jpg", nil),
            ("jpg", "application/octet-stream")
        ]

        var exported: [URL] = []
        for (expectedExt, mime) in cases {
            let url = try exporter.exportPreviewData(payload, preferredName: "sample", mimeType: mime)
            exported.append(url)
            XCTAssertEqual(url.pathExtension, expectedExt)
            XCTAssertEqual(try Data(contentsOf: url), payload)

            let fileAttrs = try FileManager.default.attributesOfItem(atPath: url.path)
            let filePerms = (fileAttrs[.posixPermissions] as? NSNumber)?.intValue
            XCTAssertEqual(filePerms, 0o600, "Expected 0600 perms for \(url.lastPathComponent)")

            guard let dir = exporter.currentDirectoryURL else {
                XCTFail("Expected active export directory")
                return
            }
            XCTAssertTrue(MumboPreviewFileExporter.isURLInsideDirectory(url, directory: dir))
        }

        let dir = try XCTUnwrap(exporter.currentDirectoryURL)
        let dirAttrs = try FileManager.default.attributesOfItem(atPath: dir.path)
        let dirPerms = (dirAttrs[.posixPermissions] as? NSNumber)?.intValue
        XCTAssertEqual(dirPerms, 0o700, "Expected 0700 perms on scoped preview directory")

        // Ensure deduplication kept all exported URLs distinct.
        XCTAssertEqual(Set(exported).count, exported.count)

        exporter.cleanup()
        for url in exported {
            XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: dir.path))
        XCTAssertTrue(exporter.trackedFileURLs.isEmpty)
        XCTAssertNil(exporter.currentDirectoryURL)

        // Idempotent cleanup + re-export works cleanly.
        exporter.cleanup()
        let secondURL = try exporter.exportPreviewData(payload, preferredName: "after-cleanup", mimeType: "image/png")
        XCTAssertTrue(FileManager.default.fileExists(atPath: secondURL.path))
        exporter.cleanup()
        XCTAssertFalse(FileManager.default.fileExists(atPath: secondURL.path))
    }

    func testExporterSanitizesTraversalAndSpecialFilenames() throws {
        let exporter = MumboPreviewFileExporter(
            baseDirectory: tempRootURL,
            registerTerminationObserver: false
        )
        let payload = Data("hello-image".utf8)
        let maliciousNames = [
            "../../etc/passwd",
            "..\\..\\windows\\system32\\cmd.exe",
            "null\0byte:name\"quote.png",
            "   ...   ",
            "",
            String(repeating: "a", count: 240)
        ]

        for name in maliciousNames {
            let url = try exporter.exportPreviewData(payload, preferredName: name, mimeType: "image/png")
            let dir = try XCTUnwrap(exporter.currentDirectoryURL)
            XCTAssertTrue(MumboPreviewFileExporter.isURLInsideDirectory(url, directory: dir))
            XCTAssertEqual(url.pathExtension, "png")
            XCTAssertFalse(url.lastPathComponent.contains(".."))
            XCTAssertFalse(url.lastPathComponent.contains("/"))
            XCTAssertFalse(url.lastPathComponent.contains("\\"))
            XCTAssertLessThanOrEqual(
                url.deletingPathExtension().lastPathComponent.count,
                MumboPreviewFileExporter.maxStemLength + 4
            )
        }

        XCTAssertFalse(
            MumboPreviewFileExporter.isURLInsideDirectory(
                tempRootURL.appendingPathComponent("outside.png"),
                directory: tempRootURL.appendingPathComponent("scoped", isDirectory: true)
            )
        )

        XCTAssertThrowsError(
            try exporter.exportPreviewData(Data(), preferredName: "empty.png", mimeType: "image/png")
        ) { error in
            XCTAssertEqual(error as? MumboPreviewExportError, .emptyData)
        }

        // Non-ASCII characters are sanitized to keep the stem strictly ASCII [A-Za-z0-9_-].
        let unicodeSanitized = MumboPreviewFileExporter.sanitizedFilename(
            preferredName: "照片-αβγ_test.png",
            mimeType: "image/png"
        )
        XCTAssertEqual(unicodeSanitized.split(separator: ".").last, "png")
        XCTAssertTrue(
            unicodeSanitized.dropLast(4).unicodeScalars.allSatisfy { s in
                let v = s.value
                return (v >= 0x30 && v <= 0x39)
                    || (v >= 0x41 && v <= 0x5A)
                    || (v >= 0x61 && v <= 0x7A)
                    || v == 0x2D
                    || v == 0x5F
            }
        )

        exporter.cleanup()
    }

    func testExporterRetainsFilesWhenCleanupOnDeinitIsDisabledAndSweepsStaleDirs() throws {
        var exportedURL: URL?
        var scopedDir: URL?
        do {
            let exporter = MumboPreviewFileExporter(
                baseDirectory: tempRootURL,
                registerTerminationObserver: false,
                cleanupOnDeinit: false
            )
            exportedURL = try exporter.exportPreviewData(
                Data("keep-alive".utf8),
                preferredName: "preview",
                mimeType: "image/png"
            )
            scopedDir = exporter.currentDirectoryURL
        }

        // Simulates macOS Preview.app reading the file asynchronously after a view disappears.
        let retainedURL = try XCTUnwrap(exportedURL)
        let retainedDir = try XCTUnwrap(scopedDir)
        XCTAssertTrue(FileManager.default.fileExists(atPath: retainedURL.path))

        // Age the abandoned directory and ensure a fresh exporter sweeps it safely.
        let oldDate = Date().addingTimeInterval(-7200)
        try FileManager.default.setAttributes(
            [.modificationDate: oldDate],
            ofItemAtPath: retainedDir.path
        )

        let freshExporter = MumboPreviewFileExporter(
            baseDirectory: tempRootURL,
            registerTerminationObserver: false,
            cleanupOnDeinit: true
        )
        let freshURL = try freshExporter.exportPreviewData(
            Data("fresh".utf8),
            preferredName: "fresh",
            mimeType: "image/png"
        )
        XCTAssertFalse(FileManager.default.fileExists(atPath: retainedDir.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: freshURL.path))
        freshExporter.cleanup()
    }

    // MARK: - Chat Style & Outgoing Link Contrast

    func testChatStyleTokensAndOutgoingLinkContrast() {
        XCTAssertGreaterThanOrEqual(MumboChatStyle.bubbleCornerRadius, 16)
        XCTAssertGreaterThanOrEqual(MumboChatStyle.composerButtonSize, 32)
        XCTAssertEqual(MumboChatStyle.bottomLockThreshold, 24.0)
        XCTAssertEqual(MumboChatStyle.imageMaxWidth, MumboImageAspectSizer.defaultMaxWidth)
        XCTAssertEqual(MumboChatStyle.imageMaxHeight, MumboImageAspectSizer.defaultMaxHeight)

        let url = URL(string: "https://example.org/studio-checklist")!
        let runs: [MumboRestrictedMarkdown.InlineRun] = [
            .text("Notes: "),
            .link(label: url.absoluteString, url: url),
            .text(" "),
            .code("48kHz")
        ]

        let outgoing = RestrictedMessageBodyView.attributedString(from: runs, isOutgoing: true)
        let outgoingLinkRun = outgoing.runs.first { $0.link == url }
        XCTAssertNotNil(outgoingLinkRun)
        XCTAssertEqual(outgoingLinkRun?.foregroundColor, Color.white)
        XCTAssertEqual(outgoingLinkRun?.underlineStyle, .single)

        let incoming = RestrictedMessageBodyView.attributedString(from: runs, isOutgoing: false)
        let incomingLinkRun = incoming.runs.first { $0.link == url }
        XCTAssertNotNil(incomingLinkRun)
        XCTAssertNotEqual(incomingLinkRun?.foregroundColor, Color.white)
    }
}
