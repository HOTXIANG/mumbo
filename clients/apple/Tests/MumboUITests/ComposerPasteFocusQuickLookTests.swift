import Foundation
import MumboCore
import UniformTypeIdentifiers
import XCTest
@testable import MumboUI
#if canImport(AppKit)
import AppKit
import SwiftUI
#endif

final class ComposerPasteFocusQuickLookTests: XCTestCase {
    private var tempRootURL: URL!

    override func setUpWithError() throws {
        try super.setUpWithError()
        tempRootURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("mumbo-composer-ql-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempRootURL, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        if let tempRootURL {
            try? FileManager.default.removeItem(at: tempRootURL)
        }
        try super.tearDownWithError()
    }

    // MARK: - Paste Classification & Capacity Enforcement

    func testClassifyImageDataPNGAndTIFFAndPlainTextFallback() {
        let pngBytes = Data([0x89, 0x50, 0x4E, 0x47])
        let tiffBytes = Data([0x49, 0x49, 0x2A, 0x00])

        let pngResult = MumboPasteInspector.classify(
            items: [.imageData(data: pngBytes, uti: UTType.png.identifier)],
            remainingCapacity: 4
        )
        guard case let .images(pngImages) = pngResult else {
            XCTFail("Expected .images payload for PNG")
            return
        }
        XCTAssertEqual(pngImages.count, 1)
        XCTAssertEqual(pngImages[0].data, pngBytes)
        XCTAssertEqual(pngImages[0].mimeType, "image/png")
        XCTAssertEqual(pngImages[0].filename, "pasted-image.png")

        let tiffResult = MumboPasteInspector.classify(
            items: [.imageData(data: tiffBytes, uti: UTType.tiff.identifier)],
            remainingCapacity: 4
        )
        guard case let .images(tiffImages) = tiffResult else {
            XCTFail("Expected .images payload for TIFF")
            return
        }
        XCTAssertEqual(tiffImages.count, 1)
        XCTAssertEqual(tiffImages[0].mimeType, "image/tiff")
        XCTAssertEqual(tiffImages[0].filename, "pasted-image.tiff")

        let textResult = MumboPasteInspector.classify(
            items: [.text("hello world")],
            remainingCapacity: 4
        )
        XCTAssertEqual(textResult, .textFallback)

        let emptyDataResult = MumboPasteInspector.classify(
            items: [.imageData(data: Data(), uti: UTType.png.identifier)],
            remainingCapacity: 4
        )
        XCTAssertEqual(emptyDataResult, .textFallback)

        let nonImageUTIResult = MumboPasteInspector.classify(
            items: [.imageData(data: Data("pdf".utf8), uti: UTType.pdf.identifier)],
            remainingCapacity: 4
        )
        XCTAssertEqual(nonImageUTIResult, .textFallback)
    }

    func testClassifyImageFileURLsRejectsNonImagesAndPrefersFileURLOverIconTIFF() {
        let pngURL = URL(fileURLWithPath: "/tmp/screenshot.png")
        let jpegURL = URL(fileURLWithPath: "/tmp/photo.jpeg")
        let pdfURL = URL(fileURLWithPath: "/tmp/report.pdf")
        let remotePNGURL = URL(string: "https://example.com/banner.png")!
        let finderIconTIFF = Data([0x4D, 0x4D, 0x00, 0x2A])

        XCTAssertTrue(MumboPasteInspector.isImageFileURL(pngURL))
        XCTAssertTrue(MumboPasteInspector.isImageFileURL(jpegURL))
        XCTAssertFalse(MumboPasteInspector.isImageFileURL(pdfURL))
        XCTAssertFalse(MumboPasteInspector.isImageFileURL(remotePNGURL))

        // Copying an image file in Finder supplies both file URL and icon TIFF; file URL wins.
        let finderImageCopy = MumboPasteInspector.classify(
            items: [
                .fileURL(pngURL),
                .imageData(data: finderIconTIFF, uti: UTType.tiff.identifier)
            ],
            remainingCapacity: 3
        )
        XCTAssertEqual(finderImageCopy, .imageFileURLs([pngURL]))

        // Copying a non-image file in Finder supplies both PDF file URL and icon TIFF; reject icon!
        let finderPDFCopy = MumboPasteInspector.classify(
            items: [
                .fileURL(pdfURL),
                .imageData(data: finderIconTIFF, uti: UTType.tiff.identifier)
            ],
            remainingCapacity: 3
        )
        XCTAssertEqual(finderPDFCopy, .textFallback)

        // Mixed list of image + non-image URLs keeps only valid image URLs.
        let mixedURLs = MumboPasteInspector.classify(
            items: [.fileURL(pdfURL), .fileURL(pngURL), .fileURL(jpegURL)],
            remainingCapacity: 4
        )
        XCTAssertEqual(mixedURLs, .imageFileURLs([pngURL, jpegURL]))
    }

    func testClassifyMixedTextAndImageRoutesToImageAndRespectsRemainingCapacity() {
        let png1 = Data([0x89, 0x50, 0x4E, 0x47, 0x01])
        let png2 = Data([0x89, 0x50, 0x4E, 0x47, 0x02])
        let png3 = Data([0x89, 0x50, 0x4E, 0x47, 0x03])

        let mixed = MumboPasteInspector.classifyDetailed(
            items: [
                .text("https://example.com"),
                .imageData(data: png1, uti: UTType.png.identifier),
                .imageData(data: png2, uti: UTType.png.identifier),
                .imageData(data: png3, uti: UTType.png.identifier)
            ],
            remainingCapacity: 2
        )
        XCTAssertEqual(mixed.totalCount, 3)
        guard case let .images(capped) = mixed.payload else {
            XCTFail("Expected .images payload for mixed text+image")
            return
        }
        XCTAssertEqual(capped.count, 2)
        XCTAssertEqual(capped.map(\.data), [png1, png2])

        // At capacity 0, still classify as .images([]) so raw image bytes never fall into text buffer.
        let zeroCap = MumboPasteInspector.classifyDetailed(
            items: [.imageData(data: png1, uti: UTType.png.identifier)],
            remainingCapacity: 0
        )
        XCTAssertEqual(zeroCap.totalCount, 1)
        XCTAssertEqual(zeroCap.payload, .images([]))
    }

    #if os(macOS)
    func testClassifyPasteboardPrefersPNGOverTIFFAndHandlesTextFallback() {
        let pb = NSPasteboard.withUniqueName()
        defer { pb.releaseGlobally() }

        let pngBytes = Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A])
        let tiffBytes = Data([0x49, 0x49, 0x2A, 0x00, 0x08, 0x00, 0x00, 0x00])

        let item = NSPasteboardItem()
        item.setData(tiffBytes, forType: .tiff)
        item.setData(pngBytes, forType: .png)
        pb.clearContents()
        pb.writeObjects([item])

        let imgResult = MumboPasteInspector.classifyPasteboard(pb, remainingCapacity: 4)
        XCTAssertEqual(imgResult.totalCount, 1)
        guard case let .images(images) = imgResult.payload else {
            XCTFail("Expected .images from pasteboard")
            return
        }
        XCTAssertEqual(images.count, 1)
        XCTAssertEqual(images[0].mimeType, "image/png")
        XCTAssertEqual(images[0].data, pngBytes)

        pb.clearContents()
        pb.setString("plain chat message", forType: .string)
        let textResult = MumboPasteInspector.classifyPasteboard(pb, remainingCapacity: 4)
        XCTAssertEqual(textResult.payload, .textFallback)
        XCTAssertEqual(textResult.totalCount, 0)
    }
    #endif

    // MARK: - IME Return Guard, Escape Key, & Blank-Area Focus Dismissal

    func testReturnKeyGuardBlocksSubmitDuringIMECompositionAndSupportsModifiedNewlines() {
        XCTAssertEqual(
            MumboPasteInspector.actionForReturnKey(hasMarkedText: true, shiftPressed: false, optionPressed: false),
            .passThrough
        )
        XCTAssertEqual(
            MumboPasteInspector.actionForReturnKey(hasMarkedText: true, shiftPressed: true, optionPressed: false),
            .passThrough
        )
        XCTAssertEqual(
            MumboPasteInspector.actionForReturnKey(hasMarkedText: false, shiftPressed: true, optionPressed: false),
            .insertNewline
        )
        XCTAssertEqual(
            MumboPasteInspector.actionForReturnKey(hasMarkedText: false, shiftPressed: false, optionPressed: true),
            .insertNewline
        )
        XCTAssertEqual(
            MumboPasteInspector.actionForReturnKey(hasMarkedText: false, shiftPressed: false, optionPressed: false),
            .submit
        )
    }

    func testEscapeKeyAndBlankAreaFocusDismissalDecisions() {
        XCTAssertEqual(
            MumboPasteInspector.actionForEscapeKey(hasMarkedText: true, isQuickLookOpen: false),
            .passThrough
        )
        XCTAssertEqual(
            MumboPasteInspector.actionForEscapeKey(hasMarkedText: false, isQuickLookOpen: true),
            .passThrough
        )
        XCTAssertEqual(
            MumboPasteInspector.actionForEscapeKey(hasMarkedText: false, isQuickLookOpen: false),
            .dismissFocus
        )

        XCTAssertTrue(
            MumboPasteInspector.shouldDismissFocusOnBlankClick(
                isComposerFocused: true,
                isQuickLookOpen: false,
                isInteractiveControlHit: false
            )
        )
        XCTAssertFalse(
            MumboPasteInspector.shouldDismissFocusOnBlankClick(
                isComposerFocused: false,
                isQuickLookOpen: false,
                isInteractiveControlHit: false
            )
        )
        XCTAssertFalse(
            MumboPasteInspector.shouldDismissFocusOnBlankClick(
                isComposerFocused: true,
                isQuickLookOpen: true,
                isInteractiveControlHit: false
            )
        )
        XCTAssertFalse(
            MumboPasteInspector.shouldDismissFocusOnBlankClick(
                isComposerFocused: true,
                isQuickLookOpen: false,
                isInteractiveControlHit: true
            )
        )
    }

    // MARK: - Quick Look State Machine

    func testQuickLookStateMachineSpacebarGatingEscapeAndStepping() {
        var sm = MumboQuickLookStateMachine()
        XCTAssertFalse(sm.isOpen)
        XCTAssertFalse(sm.shouldCloseOnEscape())
        XCTAssertEqual(sm.spacebarAction(isComposerFocused: false), .ignored)

        sm.setHovered("img-a")
        // Never intercept Spacebar while composer or another text input is focused.
        XCTAssertEqual(sm.spacebarAction(isComposerFocused: true), .ignored)
        XCTAssertEqual(sm.spacebarAction(isComposerFocused: false, isOtherTextInputFocused: true), .ignored)
        XCTAssertEqual(sm.spacebarAction(isComposerFocused: false), .open(attachmentID: "img-a"))

        let gen1 = sm.beginOpen(attachmentIDs: ["img-a", "img-b", "img-c"], initialIndex: 1)
        XCTAssertNotNil(gen1)
        XCTAssertTrue(sm.isOpen)
        XCTAssertEqual(sm.currentAttachmentID, "img-b")
        XCTAssertTrue(sm.shouldCloseOnEscape())
        XCTAssertEqual(sm.spacebarAction(isComposerFocused: false), .close)

        // Stepping left/right clamps cleanly at boundaries.
        XCTAssertEqual(sm.step(by: 1), 2)
        XCTAssertEqual(sm.currentAttachmentID, "img-c")
        XCTAssertNil(sm.step(by: 1))
        XCTAssertEqual(sm.step(by: -1), 1)
        XCTAssertEqual(sm.step(by: -1), 0)
        XCTAssertEqual(sm.currentAttachmentID, "img-a")
        XCTAssertNil(sm.step(by: -1))

        // Hover cleared only if matching.
        sm.clearHoveredIfMatching("img-other")
        XCTAssertEqual(sm.hoveredAttachmentID, "img-a")
        sm.clearHoveredIfMatching("img-a")
        XCTAssertNil(sm.hoveredAttachmentID)

        // Closing advances generation so stale async downloads are ignored.
        sm.close()
        XCTAssertFalse(sm.isOpen)
        XCTAssertFalse(sm.shouldApplyAsyncResult(for: gen1!))

        // Reopening yields a strictly newer generation.
        let gen2 = sm.beginOpen(attachmentIDs: ["img-x"], initialIndex: 0)!
        XCTAssertGreaterThan(gen2, gen1!)
        XCTAssertFalse(sm.shouldApplyAsyncResult(for: gen1!))
        XCTAssertTrue(sm.shouldApplyAsyncResult(for: gen2))

        // Channel switch closes and clears hover/selection state.
        sm.setHovered("img-x")
        sm.resetForChannelSwitch()
        XCTAssertFalse(sm.isOpen)
        XCTAssertNil(sm.hoveredAttachmentID)
        XCTAssertNil(sm.selectedAttachmentID)
        XCTAssertFalse(sm.shouldApplyAsyncResult(for: gen2))
    }

    // MARK: - Quick Look Frame Store

    @MainActor
    func testQuickLookFrameStoreRegistrationLookupUnregisterAndZeroFallback() {
        let store = MumboQuickLookFrameStore()
        XCTAssertEqual(store.frame(for: "missing"), .zero)
        XCTAssertNil(store.image(for: "missing"))

        let rect = CGRect(x: 120, y: 240, width: 280, height: 180)
        store.register(attachmentID: "att-1", frame: rect)
        XCTAssertEqual(store.frame(for: "att-1"), rect)

        // Invalid / zero / non-finite rects fall back to .zero.
        store.updateFrame(attachmentID: "att-1", frame: CGRect(x: 0, y: 0, width: 0, height: 100))
        XCTAssertEqual(store.frame(for: "att-1"), .zero)

        // Live frame resolver takes precedence and handles offscreen zeroing.
        var dynamicRect = CGRect(x: 10, y: 20, width: 100, height: 80)
        store.setFrameResolver(attachmentID: "att-1") { dynamicRect }
        XCTAssertEqual(store.frame(for: "att-1"), dynamicRect)
        dynamicRect = .zero
        XCTAssertEqual(store.frame(for: "att-1"), .zero)

        store.unregister(attachmentID: "att-1")
        XCTAssertEqual(store.frame(for: "att-1"), .zero)
        XCTAssertTrue(store.registeredAttachmentIDs.isEmpty)
    }

    // MARK: - Panel-Scoped Temp File Permissions & Deterministic Cleanup

    func testPanelScopedExporterCreates0700Dir0600FilesAndCleansUpOnDeinit() throws {
        var exportedURL: URL?
        var scopedDir: URL?

        do {
            let panelExporter = MumboPreviewFileExporter(
                baseDirectory: tempRootURL,
                registerTerminationObserver: false,
                cleanupOnDeinit: true
            )
            let url = try panelExporter.exportPreviewData(
                Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]),
                preferredName: "mumbo-panel-item",
                mimeType: "image/png"
            )
            exportedURL = url
            scopedDir = panelExporter.currentDirectoryURL

            let fileAttrs = try FileManager.default.attributesOfItem(atPath: url.path)
            XCTAssertEqual((fileAttrs[.posixPermissions] as? NSNumber)?.intValue, 0o600)

            let dir = try XCTUnwrap(scopedDir)
            let dirAttrs = try FileManager.default.attributesOfItem(atPath: dir.path)
            XCTAssertEqual((dirAttrs[.posixPermissions] as? NSNumber)?.intValue, 0o700)
            XCTAssertTrue(FileManager.default.fileExists(atPath: url.path))
        }

        // Leaving scope simulates panel dismissal / replacement / channel switch / deinit.
        XCTAssertFalse(FileManager.default.fileExists(atPath: try XCTUnwrap(exportedURL).path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: try XCTUnwrap(scopedDir).path))
    }

    #if os(macOS)
    @MainActor
    func testMacQuickLookControllerDismissCleansUpWithoutCrashing() {
        let controller = MacQuickLookPanelController()
        let frameStore = MumboQuickLookFrameStore()
        controller.frameStore = frameStore
        controller.setHovered("att-1")
        XCTAssertEqual(controller.hoveredAttachmentID, "att-1")
        controller.dismiss()
        XCTAssertFalse(controller.isOpen)
        controller.resetForChannelSwitch()
        XCTAssertNil(controller.hoveredAttachmentID)
        XCTAssertNil(controller.selectedAttachmentID)
    }

    @MainActor
    func testFloatingPanelKeyHandlingRespectsTextInputArrowsAndIMEEscape() {
        var sm = MumboQuickLookStateMachine()
        sm.beginOpen(attachmentIDs: ["img-1", "img-2"], initialIndex: 0)

        // When floating panel is open and user is typing in composer/search, Left/Right arrows pass through.
        XCTAssertEqual(
            MacQuickLookPanelController.resolveLocalKeyAction(
                keyCode: 123,
                modifierFlags: [],
                ownsKeyWindow: true,
                panelIsKey: false,
                ownsPanelControl: true,
                isComposerFocused: true,
                isOtherTextInputFocused: true,
                hasMarkedText: false,
                stateMachine: sm
            ),
            .passThrough
        )
        XCTAssertEqual(
            MacQuickLookPanelController.resolveLocalKeyAction(
                keyCode: 124,
                modifierFlags: [],
                ownsKeyWindow: true,
                panelIsKey: false,
                ownsPanelControl: true,
                isComposerFocused: false,
                isOtherTextInputFocused: true,
                hasMarkedText: false,
                stateMachine: sm
            ),
            .passThrough
        )

        // Escape passes through when IME has marked text while the main window (not panel) is key.
        XCTAssertEqual(
            MacQuickLookPanelController.resolveLocalKeyAction(
                keyCode: 53,
                modifierFlags: [],
                ownsKeyWindow: true,
                panelIsKey: false,
                ownsPanelControl: true,
                isComposerFocused: true,
                isOtherTextInputFocused: true,
                hasMarkedText: true,
                stateMachine: sm
            ),
            .passThrough
        )

        // Escape closes panel when no IME composition is active (or when panel itself is key).
        XCTAssertEqual(
            MacQuickLookPanelController.resolveLocalKeyAction(
                keyCode: 53,
                modifierFlags: [],
                ownsKeyWindow: true,
                panelIsKey: false,
                ownsPanelControl: true,
                isComposerFocused: true,
                isOtherTextInputFocused: true,
                hasMarkedText: false,
                stateMachine: sm
            ),
            .closePanel
        )

        // When panel is key (or no text input is focused), Left/Right step the preview panel.
        XCTAssertEqual(
            MacQuickLookPanelController.resolveLocalKeyAction(
                keyCode: 124,
                modifierFlags: [],
                ownsKeyWindow: false,
                panelIsKey: true,
                ownsPanelControl: true,
                isComposerFocused: false,
                isOtherTextInputFocused: false,
                hasMarkedText: false,
                stateMachine: sm
            ),
            .stepPanel(1)
        )
        XCTAssertEqual(
            MacQuickLookPanelController.resolveLocalKeyAction(
                keyCode: 123,
                modifierFlags: [],
                ownsKeyWindow: true,
                panelIsKey: false,
                ownsPanelControl: true,
                isComposerFocused: false,
                isOtherTextInputFocused: false,
                hasMarkedText: false,
                stateMachine: sm
            ),
            .stepPanel(-1)
        )
    }

    @MainActor
    func testMacQuickLookControllerReplacementLoadFailureClearsStateAndErrorMessage() async {
        final class SpyQuickLookPanel: MacQuickLookPanelPointerTarget {
            var qlDataSourceObject: AnyObject?
            var qlDelegateObject: AnyObject?
            var orderOutCount = 0
            var presentCount = 0
            var lastSelectedIndex: Int?

            func orderOutPanel() {
                orderOutCount += 1
            }

            func updatePanelAfterPresent(selectIndex: Int) {
                presentCount += 1
                lastSelectedIndex = selectIndex
            }
        }

        let controller = MacQuickLookPanelController()
        let spy = SpyQuickLookPanel()
        controller.activePanelForTesting = { spy }

        // 1. Direct assign-pointer guard check: even when `ownsPanelControl == false`,
        // `detachPanelPointers` must nil pointers referencing `self` and order out.
        spy.qlDataSourceObject = controller
        spy.qlDelegateObject = controller
        controller.detachPanelPointers(on: spy, orderOut: true)
        XCTAssertNil(spy.qlDataSourceObject)
        XCTAssertNil(spy.qlDelegateObject)
        XCTAssertEqual(spy.orderOutCount, 1)

        // Foreign pointers owned by another responder must not be disturbed.
        let otherOwner = NSObject()
        spy.qlDataSourceObject = otherOwner
        spy.qlDelegateObject = otherOwner
        controller.detachPanelPointers(on: spy, orderOut: true)
        XCTAssertTrue(spy.qlDataSourceObject === otherOwner)
        XCTAssertTrue(spy.qlDelegateObject === otherOwner)
        XCTAssertEqual(spy.orderOutCount, 1)

        // 2. Real 2-step replacement: open first item successfully, then replace with a throwing load.
        spy.qlDataSourceObject = nil
        spy.qlDelegateObject = nil
        spy.orderOutCount = 0
        let samplePNG = Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A])
        let meta = MumboAttachment(
            id: "att-ok",
            mimeType: "image/png",
            width: 1,
            height: 1,
            sizeBytes: Int64(samplePNG.count),
            url: "/api/v1/attachments/att-ok",
            thumbURL: "/api/v1/attachments/att-ok?variant=thumb",
            createdAt: "2026-12-25T00:00:00Z"
        )

        controller.present(
            attachmentIDs: ["att-ok"],
            initialIndex: 0,
            metadataByID: ["att-ok": meta]
        ) { _, _ in
            samplePNG
        }
        for _ in 0..<50 where spy.presentCount == 0 {
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertTrue(controller.isOpen)
        XCTAssertEqual(spy.presentCount, 1)
        XCTAssertTrue(spy.qlDataSourceObject === controller)
        XCTAssertTrue(spy.qlDelegateObject === controller)

        let loadError = NSError(domain: "MumboTest", code: 42, userInfo: [NSLocalizedDescriptionKey: "Network unavailable"])
        controller.present(
            attachmentIDs: ["att-fail"],
            initialIndex: 0,
            metadataByID: [:]
        ) { _, _ in
            throw loadError
        }
        // Prior panel must be ordered out and detached synchronously before the replacement fetch completes.
        XCTAssertNil(spy.qlDataSourceObject)
        XCTAssertNil(spy.qlDelegateObject)
        XCTAssertGreaterThanOrEqual(spy.orderOutCount, 1)

        for _ in 0..<50 where controller.isOpen {
            try? await Task.sleep(nanoseconds: 10_000_000)
        }

        XCTAssertFalse(controller.isOpen)
        XCTAssertNil(controller.openingAttachmentID)
        XCTAssertNotNil(controller.lastErrorMessage)
        XCTAssertNil(spy.qlDataSourceObject)
        XCTAssertNil(spy.qlDelegateObject)
        XCTAssertEqual(spy.presentCount, 1)
    }

    @MainActor
    func testPerformKeyEquivalentIgnoresCmdVWhenTextViewIsNotFirstResponder() {
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 320, height: 200),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        let composer = PasteInterceptingNSTextView(frame: NSRect(x: 0, y: 0, width: 200, height: 40))
        let searchField = NSTextField(frame: NSRect(x: 0, y: 60, width: 200, height: 24))
        let container = NSView(frame: NSRect(x: 0, y: 0, width: 320, height: 200))
        container.addSubview(composer)
        container.addSubview(searchField)
        window.contentView = container

        var pastedImagesCount = 0
        composer.isEditable = true
        composer.capacityProvider = { 4 }
        composer.onPasteImages = { _, _ in pastedImagesCount += 1 }

        // Simulate focus inside search field rather than composer.
        _ = window.makeFirstResponder(searchField)
        XCTAssertFalse(window.firstResponder === composer)

        guard let cmdV = NSEvent.keyEvent(
            with: .keyDown,
            location: .zero,
            modifierFlags: [.command],
            timestamp: 0,
            windowNumber: window.windowNumber,
            context: nil,
            characters: "v",
            charactersIgnoringModifiers: "v",
            isARepeat: false,
            keyCode: 9
        ) else {
            XCTFail("Failed to synthesize Cmd+V NSEvent")
            return
        }

        XCTAssertFalse(composer.performKeyEquivalent(with: cmdV))
        XCTAssertEqual(pastedImagesCount, 0)
    }

    // MARK: - macOS Layout-Cycle Regression, Pure Measurement, & Width Sync (#554)

    @MainActor
    func testMeasureTextHeightHandlesEmptySingleLineWrapTrailingNewlineAndMaxLinesClamp() {
        let font = NSFont.preferredFont(forTextStyle: .body)
        let inset = NSSize(width: 0, height: 1)
        let minHeight: CGFloat = 18

        let empty = PasteInterceptingTextInput.measureTextHeight(
            text: "",
            font: font,
            width: 320,
            lineFragmentPadding: 0,
            textContainerInset: inset,
            maxLines: 5,
            minHeight: minHeight
        )
        let singleLine = PasteInterceptingTextInput.measureTextHeight(
            text: "Hello world",
            font: font,
            width: 320,
            lineFragmentPadding: 0,
            textContainerInset: inset,
            maxLines: 5,
            minHeight: minHeight
        )
        XCTAssertEqual(empty.contentHeight, singleLine.contentHeight, accuracy: 0.5)
        XCTAssertFalse(empty.needsVerticalScroll)
        XCTAssertFalse(singleLine.needsVerticalScroll)
        XCTAssertGreaterThanOrEqual(singleLine.clampedHeight, minHeight)

        let trailingNewline = PasteInterceptingTextInput.measureTextHeight(
            text: "Hello world\n",
            font: font,
            width: 320,
            lineFragmentPadding: 0,
            textContainerInset: inset,
            maxLines: 5,
            minHeight: minHeight
        )
        let twoExplicitLines = PasteInterceptingTextInput.measureTextHeight(
            text: "Hello world\nSecond line",
            font: font,
            width: 320,
            lineFragmentPadding: 0,
            textContainerInset: inset,
            maxLines: 5,
            minHeight: minHeight
        )
        XCTAssertGreaterThan(trailingNewline.contentHeight, singleLine.contentHeight)
        XCTAssertEqual(trailingNewline.contentHeight, twoExplicitLines.contentHeight, accuracy: 0.5)
        XCTAssertEqual(trailingNewline.clampedHeight, twoExplicitLines.clampedHeight, accuracy: 0.5)

        let longParagraph = Array(repeating: "messaging", count: 24).joined(separator: " ")
        let wideWrap = PasteInterceptingTextInput.measureTextHeight(
            text: longParagraph,
            font: font,
            width: 520,
            lineFragmentPadding: 0,
            textContainerInset: inset,
            maxLines: 5,
            minHeight: minHeight
        )
        let narrowWrap = PasteInterceptingTextInput.measureTextHeight(
            text: longParagraph,
            font: font,
            width: 180,
            lineFragmentPadding: 0,
            textContainerInset: inset,
            maxLines: 5,
            minHeight: minHeight
        )
        XCTAssertGreaterThan(narrowWrap.contentHeight, wideWrap.contentHeight)
        XCTAssertGreaterThan(wideWrap.clampedHeight, singleLine.clampedHeight)

        let fiveLines = PasteInterceptingTextInput.measureTextHeight(
            text: "1\n2\n3\n4\n5",
            font: font,
            width: 320,
            lineFragmentPadding: 0,
            textContainerInset: inset,
            maxLines: 5,
            minHeight: minHeight
        )
        XCTAssertEqual(fiveLines.clampedHeight, fiveLines.maxHeight, accuracy: 0.5)
        XCTAssertFalse(fiveLines.needsVerticalScroll)

        let eightLines = PasteInterceptingTextInput.measureTextHeight(
            text: "1\n2\n3\n4\n5\n6\n7\n8",
            font: font,
            width: 320,
            lineFragmentPadding: 0,
            textContainerInset: inset,
            maxLines: 5,
            minHeight: minHeight
        )
        XCTAssertGreaterThan(eightLines.contentHeight, eightLines.maxHeight)
        XCTAssertEqual(eightLines.clampedHeight, eightLines.maxHeight, accuracy: 0.5)
        XCTAssertTrue(eightLines.needsVerticalScroll)
    }

    @MainActor
    func testComputeSizeThatFitsDoesNotMutateLiveTextContainerForProbeWidths() {
        let initialWidth: CGFloat = 420
        let scrollView = ComposerScrollView(frame: NSRect(x: 0, y: 0, width: initialWidth, height: 18))
        scrollView.borderType = .noBorder
        scrollView.hasHorizontalScroller = false
        scrollView.hasVerticalScroller = false
        scrollView.scrollerStyle = .overlay

        let textView = PasteInterceptingNSTextView(frame: NSRect(x: 0, y: 0, width: initialWidth, height: 18))
        textView.font = NSFont.preferredFont(forTextStyle: .body)
        textView.isHorizontallyResizable = false
        textView.isVerticallyResizable = true
        textView.textContainerInset = NSSize(width: 0, height: 1)
        textView.textContainer?.lineFragmentPadding = 0
        textView.textContainer?.widthTracksTextView = true
        textView.textContainer?.containerSize = NSSize(width: initialWidth, height: .greatestFiniteMagnitude)
        textView.string = Array(repeating: "wrapcheck", count: 20).joined(separator: " ")
        scrollView.documentView = textView
        scrollView.layout()

        let liveContainerWidthBefore = textView.textContainer?.containerSize.width ?? 0
        let liveFrameWidthBefore = textView.frame.size.width
        XCTAssertEqual(liveContainerWidthBefore, initialWidth, accuracy: 0.5)

        let zeroSize = PasteInterceptingTextInput.computeSizeThatFits(
            proposal: ProposedViewSize(width: 0, height: nil),
            scrollView: scrollView,
            textView: textView,
            maxLines: 5,
            minHeight: 18
        )
        let nilSize = PasteInterceptingTextInput.computeSizeThatFits(
            proposal: ProposedViewSize(width: nil, height: nil),
            scrollView: scrollView,
            textView: textView,
            maxLines: 5,
            minHeight: 18
        )
        let infSize = PasteInterceptingTextInput.computeSizeThatFits(
            proposal: ProposedViewSize(width: .infinity, height: nil),
            scrollView: scrollView,
            textView: textView,
            maxLines: 5,
            minHeight: 18
        )
        let concreteSize = PasteInterceptingTextInput.computeSizeThatFits(
            proposal: ProposedViewSize(width: 320, height: nil),
            scrollView: scrollView,
            textView: textView,
            maxLines: 5,
            minHeight: 18
        )

        XCTAssertEqual(zeroSize.width, 0, accuracy: 0.5)
        XCTAssertTrue(nilSize.width.isFinite && nilSize.width > 0)
        XCTAssertTrue(infSize.width.isFinite && infSize.width > 0)
        XCTAssertEqual(concreteSize.width, 320, accuracy: 0.5)

        // Live NSTextView / NSTextContainer geometry must never be shrunk or mutated by sizeThatFits.
        XCTAssertEqual(textView.textContainer?.containerSize.width ?? -1, liveContainerWidthBefore, accuracy: 0.5)
        XCTAssertEqual(textView.frame.size.width, liveFrameWidthBefore, accuracy: 0.5)
    }

    @MainActor
    func testComposerHostingViewLayoutSyncsWidthGrowsHeightAndAvoidsConstraintCycles() {
        final class HarnessModel: ObservableObject {
            @Published var text = ""
            @Published var isFocused = false
        }

        struct ComposerHarness: View {
            @ObservedObject var model: HarnessModel
            var reduceMotion: Bool = false

            private var canSubmit: Bool {
                !model.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            }

            var body: some View {
                VStack {
                    Spacer()
                    HStack(alignment: .bottom, spacing: 8) {
                        Circle()
                            .frame(width: MumboChatStyle.composerButtonSize, height: MumboChatStyle.composerButtonSize)

                        HStack(alignment: .bottom, spacing: 6) {
                            PasteInterceptingTextInput(
                                text: $model.text,
                                placeholder: "Message #general",
                                isEnabled: true,
                                isFocused: $model.isFocused,
                                isQuickLookOpen: false,
                                maxLines: 5,
                                minHeight: max(18, MumboChatStyle.composerButtonSize - 16),
                                accessibilityLabel: "Message #general",
                                remainingCapacity: { 4 },
                                onSubmit: {},
                                onPasteImages: { _, _ in },
                                onPasteImageURLs: { _, _ in },
                                onDismissFocus: {}
                            )
                            .padding(.vertical, 8)
                            .frame(maxWidth: .infinity, minHeight: MumboChatStyle.composerButtonSize, alignment: .leading)

                            if MumboComposerLayout.showsEmbeddedSendButton(canSubmit: canSubmit) {
                                Button {} label: {
                                    Image(systemName: "arrow.up")
                                        .frame(
                                            width: MumboChatStyle.composerEmbeddedSendButtonSize,
                                            height: MumboChatStyle.composerEmbeddedSendButtonSize
                                        )
                                }
                                .buttonStyle(.plain)
                                .padding(.bottom, 3)
                            }
                        }
                        .padding(.leading, 14)
                        .padding(.trailing, MumboComposerLayout.showsEmbeddedSendButton(canSubmit: canSubmit) ? 4 : 14)
                        .frame(minHeight: MumboChatStyle.composerButtonSize)
                        .animation(
                            MumboComposerLayout.sendButtonAnimation(reduceMotion: reduceMotion),
                            value: canSubmit
                        )
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 8)
                }
            }
        }

        func findScrollView(in view: NSView) -> ComposerScrollView? {
            if let sv = view as? ComposerScrollView { return sv }
            for sub in view.subviews {
                if let found = findScrollView(in: sub) { return found }
            }
            return nil
        }

        func pumpMainRunLoop(on window: NSWindow, iterations: Int = 8) {
            for _ in 0..<iterations {
                window.contentView?.layoutSubtreeIfNeeded()
                RunLoop.main.run(until: Date().addingTimeInterval(0.01))
            }
            window.contentView?.layoutSubtreeIfNeeded()
        }

        let model = HarnessModel()
        let hosting = NSHostingView(rootView: ComposerHarness(model: model))
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 640, height: 320),
            styleMask: [.titled, .resizable],
            backing: .buffered,
            defer: false
        )
        window.contentView = hosting
        hosting.frame = NSRect(x: 0, y: 0, width: 640, height: 320)
        pumpMainRunLoop(on: window)

        guard let scrollView = findScrollView(in: hosting),
              let textView = scrollView.documentView as? PasteInterceptingNSTextView else {
            XCTFail("Expected ComposerScrollView with PasteInterceptingNSTextView inside NSHostingView")
            return
        }

        // 1. Root representable view must keep translatesAutoresizingMaskIntoConstraints == true.
        XCTAssertTrue(scrollView.translatesAutoresizingMaskIntoConstraints)

        // 2. Live textView and textContainer widths stay synchronized with scrollView.contentSize.width.
        XCTAssertGreaterThan(scrollView.contentSize.width, 300)
        XCTAssertEqual(textView.frame.size.width, scrollView.contentSize.width, accuracy: 1.0)
        XCTAssertEqual(
            textView.textContainer?.containerSize.width ?? 0,
            scrollView.contentSize.width - textView.textContainerInset.width * 2,
            accuracy: 1.0
        )

        let singleLineHeight = scrollView.frame.height
        let initialWidth = scrollView.contentSize.width

        // 3. Typing first character directly via NSTextView triggers Send button insertion & animated width change.
        textView.insertText("a", replacementRange: NSRange(location: 0, length: 0))
        pumpMainRunLoop(on: window)
        XCTAssertEqual(textView.string, "a")
        XCTAssertEqual(model.text, "a")
        XCTAssertEqual(textView.frame.size.width, scrollView.contentSize.width, accuracy: 1.0)
        XCTAssertEqual(
            textView.textContainer?.containerSize.width ?? 0,
            scrollView.contentSize.width - textView.textContainerInset.width * 2,
            accuracy: 1.0
        )

        // 4. Typing a long wrapping paragraph grows height vertically above single-line height.
        model.text = Array(repeating: "synchronization", count: 14).joined(separator: " ")
        pumpMainRunLoop(on: window)
        let wrappedHeight = scrollView.frame.height
        XCTAssertGreaterThan(wrappedHeight, singleLineHeight)

        // 5. Explicit lines beyond maxLines: 5 cap height and turn on vertical scrolling.
        model.text = "line1\nline2\nline3\nline4\nline5\nline6\nline7"
        pumpMainRunLoop(on: window, iterations: 12)
        let cappedHeight = scrollView.frame.height
        let expectedFiveLineMax = PasteInterceptingTextInput.measureTextHeight(
            text: model.text,
            font: textView.font ?? NSFont.preferredFont(forTextStyle: .body),
            width: scrollView.contentSize.width,
            lineFragmentPadding: textView.textContainer?.lineFragmentPadding ?? 0,
            textContainerInset: textView.textContainerInset,
            maxLines: 5,
            minHeight: max(18, MumboChatStyle.composerButtonSize - 16)
        ).maxHeight
        XCTAssertGreaterThan(cappedHeight, singleLineHeight)
        XCTAssertEqual(cappedHeight, expectedFiveLineMax, accuracy: 1.5)
        XCTAssertTrue(scrollView.hasVerticalScroller)

        // 6. Clearing back to empty shrinks height (after spring settles) and hides vertical scroller.
        model.text = ""
        for _ in 0..<80 {
            pumpMainRunLoop(on: window, iterations: 1)
            if abs(scrollView.frame.height - singleLineHeight) <= 1.0 && !scrollView.hasVerticalScroller {
                break
            }
        }
        XCTAssertEqual(scrollView.frame.height, singleLineHeight, accuracy: 1.0)
        XCTAssertFalse(scrollView.hasVerticalScroller)

        // 7. Window resize keeps live textView & container width matched to contentSize.width.
        hosting.frame = NSRect(x: 0, y: 0, width: 920, height: 320)
        window.setContentSize(NSSize(width: 920, height: 320))
        pumpMainRunLoop(on: window)
        XCTAssertGreaterThan(scrollView.contentSize.width, initialWidth + 200)
        XCTAssertEqual(textView.frame.size.width, scrollView.contentSize.width, accuracy: 1.0)
        XCTAssertEqual(
            textView.textContainer?.containerSize.width ?? 0,
            scrollView.contentSize.width - textView.textContainerInset.width * 2,
            accuracy: 1.0
        )

        hosting.frame = NSRect(x: 0, y: 0, width: 420, height: 320)
        window.setContentSize(NSSize(width: 420, height: 320))
        pumpMainRunLoop(on: window)
        XCTAssertEqual(textView.frame.size.width, scrollView.contentSize.width, accuracy: 1.0)
        XCTAssertEqual(
            textView.textContainer?.containerSize.width ?? 0,
            scrollView.contentSize.width - textView.textContainerInset.width * 2,
            accuracy: 1.0
        )
        XCTAssertTrue(scrollView.translatesAutoresizingMaskIntoConstraints)
    }

    @MainActor
    func testDismantleNSViewClearsDelegateAndInvalidatesStaleDismissFocus() {
        var text = ""
        var focused = true
        var dismissCount = 0

        let input = PasteInterceptingTextInput(
            text: Binding(get: { text }, set: { text = $0 }),
            placeholder: "Message",
            isEnabled: true,
            isFocused: Binding(get: { focused }, set: { focused = $0 }),
            remainingCapacity: { 4 },
            onSubmit: {},
            onPasteImages: { _, _ in },
            onPasteImageURLs: { _, _ in },
            onDismissFocus: { dismissCount += 1 }
        )

        let coordinator = input.makeCoordinator()
        let scrollView = ComposerScrollView(frame: NSRect(x: 0, y: 0, width: 320, height: 18))
        let textView = PasteInterceptingNSTextView(frame: NSRect(x: 0, y: 0, width: 320, height: 18))
        textView.delegate = coordinator
        coordinator.textView = textView
        coordinator.scrollView = scrollView
        coordinator.bindCallbacks(on: textView, parent: input)
        scrollView.documentView = textView

        // Rapid dismiss followed by immediate refocus in the same tick must ignore the stale dismiss.
        textView.onDismissFocus?()
        textView.onFocusChange?(true)
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        XCTAssertEqual(dismissCount, 0)
        XCTAssertTrue(focused)

        // Queue a dismiss, then dismantle before the main queue drains.
        let generationBeforeDismantle = coordinator.focusRequestGeneration
        textView.onDismissFocus?()
        PasteInterceptingTextInput.dismantleNSView(scrollView, coordinator: coordinator)

        XCTAssertNil(textView.delegate)
        XCTAssertNil(textView.onDismissFocus)
        XCTAssertNil(textView.onFocusChange)
        XCTAssertNil(textView.onPasteImages)
        XCTAssertNil(textView.onPasteImageURLs)
        XCTAssertNil(textView.onSubmit)
        XCTAssertNil(textView.capacityProvider)
        XCTAssertNil(textView.isQuickLookOpenProvider)
        XCTAssertNil(coordinator.textView)
        XCTAssertNil(coordinator.scrollView)
        XCTAssertFalse(coordinator.isScrollerUpdateScheduled)
        XCTAssertGreaterThan(coordinator.focusRequestGeneration, generationBeforeDismantle + 1)

        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        XCTAssertEqual(dismissCount, 0)
        XCTAssertTrue(focused)
    }
    #endif
}
