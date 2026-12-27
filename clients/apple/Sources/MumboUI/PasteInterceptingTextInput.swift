import Foundation
import MumboCore
import SwiftUI
import UniformTypeIdentifiers
#if canImport(AppKit)
import AppKit
#elseif canImport(UIKit)
import UIKit
#endif

// MARK: - Pure Paste Classification & Keyboard/Focus Decisions (Offline-Testable)

/// A validated image payload extracted from the system clipboard or an item provider.
public struct MumboPastedImage: Equatable, Sendable {
    public let data: Data
    public let filename: String
    public let mimeType: String

    public init(data: Data, filename: String, mimeType: String) {
        self.data = data
        self.filename = filename
        self.mimeType = mimeType
    }
}

/// Result of inspecting a clipboard payload prior to pasting into the chat composer.
public enum MumboPastePayload: Equatable, Sendable {
    case images([MumboPastedImage])
    case imageFileURLs([URL])
    case textFallback
}

/// Normalized representation of a clipboard entry used for pure classification tests.
public enum MumboPasteItemKind: Equatable, Sendable {
    case imageData(data: Data, uti: String, suggestedFilename: String? = nil)
    case fileURL(URL)
    case text(String)
    case other
}

/// Action to take for key events inside `PasteInterceptingTextInput`.
public enum MumboComposerKeyAction: Equatable, Sendable {
    case submit
    case insertNewline
    case passThrough
    case dismissFocus
    case moveSelectionUp
    case moveSelectionDown
    case acceptCompletion
    case dismissCompletion
    case editLastMessage
    case cancelEdit
}

/// Stateless classifier for clipboard payloads, image `UTType` filtering, IME-safe key
/// handling, and blank-area focus dismissal decisions.
public enum MumboPasteInspector {
    /// Ordered image `UTType` priority when a pasteboard item offers multiple representations.
    public static let preferredImageTypes: [UTType] = [
        .png,
        .gif,
        .webP,
        .jpeg,
        .heic,
        .tiff,
        .image
    ]

    /// Returns `true` only when `url` is a local `file://` URL whose extension conforms to `UTType.image`.
    public static func isImageFileURL(_ url: URL) -> Bool {
        guard url.isFileURL else { return false }
        let ext = url.pathExtension
        guard !ext.isEmpty, let type = UTType(filenameExtension: ext) else {
            return false
        }
        return type.conforms(to: .image)
    }

    /// Maps a UTI string (e.g., `public.png`, `public.tiff`) to a safe filename and MIME type.
    public static func filenameAndMIME(
        forUTI utiString: String?,
        fallbackName: String? = nil
    ) -> (filename: String, mimeType: String) {
        let resolvedType = utiString.flatMap { UTType($0) }
        let ext: String
        let mimeType: String
        if let resolvedType {
            if resolvedType.conforms(to: .png) {
                ext = "png"
                mimeType = "image/png"
            } else if resolvedType.conforms(to: .gif) {
                ext = "gif"
                mimeType = "image/gif"
            } else if resolvedType.conforms(to: .webP) {
                ext = "webp"
                mimeType = "image/webp"
            } else if resolvedType.conforms(to: .heic) {
                ext = "heic"
                mimeType = "image/heic"
            } else if resolvedType.conforms(to: .tiff) {
                ext = "tiff"
                mimeType = "image/tiff"
            } else if resolvedType.conforms(to: .jpeg) {
                ext = "jpg"
                mimeType = "image/jpeg"
            } else {
                ext = resolvedType.preferredFilenameExtension ?? "jpg"
                mimeType = resolvedType.preferredMIMEType ?? "image/jpeg"
            }
        } else {
            ext = "jpg"
            mimeType = "image/jpeg"
        }

        let candidate = fallbackName?.trimmingCharacters(in: .whitespacesAndNewlines)
        let rawName = (candidate?.isEmpty == false ? candidate! : "pasted-image.\(ext)")
        let filename = MumboImageCompressor.normalizedFilename(rawName, ext: ext, stripExtension: true)
        return (filename, mimeType)
    }

    /// Classifies normalized clipboard entries into `.images`, `.imageFileURLs`, or `.textFallback`,
    /// enforcing image `UTType` conformance and capping results to `remainingCapacity`.
    public static func classify(
        items: [MumboPasteItemKind],
        remainingCapacity: Int
    ) -> MumboPastePayload {
        classifyDetailed(items: items, remainingCapacity: remainingCapacity).payload
    }

    /// Classifies normalized clipboard entries and also reports the uncapped count of detected
    /// image entries so the UI can surface a max-attachment notice when truncated.
    public static func classifyDetailed(
        items: [MumboPasteItemKind],
        remainingCapacity: Int
    ) -> (payload: MumboPastePayload, totalCount: Int) {
        let cap = max(0, remainingCapacity)
        var imageURLs: [URL] = []
        var imagePayloads: [MumboPastedImage] = []
        var sawFileURL = false

        for item in items {
            switch item {
            case let .fileURL(url):
                sawFileURL = true
                if isImageFileURL(url) {
                    imageURLs.append(url)
                }
            case let .imageData(data, uti, suggestedFilename):
                guard !data.isEmpty,
                      let type = UTType(uti),
                      type.conforms(to: .image) else {
                    continue
                }
                let info = filenameAndMIME(forUTI: uti, fallbackName: suggestedFilename)
                imagePayloads.append(
                    MumboPastedImage(
                        data: data,
                        filename: info.filename,
                        mimeType: info.mimeType
                    )
                )
            case .text, .other:
                continue
            }
        }

        // Prefer image file URLs over raw pasteboard representations (Finder attaches a
        // small icon TIFF alongside `public.file-url` when copying image files).
        if !imageURLs.isEmpty {
            return (.imageFileURLs(Array(imageURLs.prefix(cap))), imageURLs.count)
        }

        // Copying a non-image file (e.g. PDF/TXT) in Finder also populates a generic icon TIFF;
        // reject non-image file URLs instead of accidentally attaching their file icon.
        if sawFileURL {
            return (.textFallback, 0)
        }

        if !imagePayloads.isEmpty {
            return (.images(Array(imagePayloads.prefix(cap))), imagePayloads.count)
        }

        return (.textFallback, 0)
    }

    /// Returns the preferred image representation UTI for an `NSItemProvider`, if it conforms to an image type.
    public static func preferredImageTypeIdentifier(for provider: NSItemProvider) -> String? {
        for type in preferredImageTypes {
            if provider.hasItemConformingToTypeIdentifier(type.identifier) {
                return type.identifier
            }
        }
        return nil
    }

    /// Returns `true` if the provider advertises a `fileURL`.
    public static func isFileURLProvider(_ provider: NSItemProvider) -> Bool {
        provider.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier)
    }

    /// Determines how the composer handles the Return key, guarding active IME composition
    /// and `@` mention autocomplete selection.
    public static func actionForReturnKey(
        hasMarkedText: Bool,
        shiftPressed: Bool,
        optionPressed: Bool,
        isMentionPopoverOpen: Bool = false
    ) -> MumboComposerKeyAction {
        if hasMarkedText {
            return .passThrough
        }
        if shiftPressed || optionPressed {
            return .insertNewline
        }
        if isMentionPopoverOpen {
            return .acceptCompletion
        }
        return .submit
    }

    /// Determines how the composer handles the Tab key when `@` autocomplete is visible.
    public static func actionForTabKey(
        hasMarkedText: Bool,
        isMentionPopoverOpen: Bool
    ) -> MumboComposerKeyAction {
        if hasMarkedText || !isMentionPopoverOpen {
            return .passThrough
        }
        return .acceptCompletion
    }

    /// Determines how the composer handles Up/Down arrow keys with strict precedence:
    /// IME (`hasMarkedText`) > `@mention` autocomplete > Up-Arrow Quick Edit > caret movement.
    public static func actionForArrowKey(
        isUp: Bool,
        hasMarkedText: Bool,
        isMentionPopoverOpen: Bool,
        isComposerEmpty: Bool = false,
        hasPendingAttachments: Bool = false,
        isEditingMessage: Bool = false,
        isReplyingToMessage: Bool = false,
        hasEditableMessage: Bool = false
    ) -> MumboComposerKeyAction {
        if hasMarkedText {
            return .passThrough
        }
        if isMentionPopoverOpen {
            return isUp ? .moveSelectionUp : .moveSelectionDown
        }
        if isUp,
           isComposerEmpty,
           !hasPendingAttachments,
           !isEditingMessage,
           !isReplyingToMessage,
           hasEditableMessage {
            return .editLastMessage
        }
        return .passThrough
    }

    /// Determines how the composer handles the Escape key without disrupting IME or Quick Look.
    /// Strict precedence: IME > Quick Look > `@mention` popover > Cancel Edit > Dismiss Focus.
    public static func actionForEscapeKey(
        hasMarkedText: Bool,
        isQuickLookOpen: Bool,
        isMentionPopoverOpen: Bool = false,
        isEditingMessage: Bool = false
    ) -> MumboComposerKeyAction {
        if hasMarkedText || isQuickLookOpen {
            return .passThrough
        }
        if isMentionPopoverOpen {
            return .dismissCompletion
        }
        if isEditingMessage {
            return .cancelEdit
        }
        return .dismissFocus
    }

    /// Returns `true` when clicking/tapping empty non-interactive chat space should blur the composer.
    public static func shouldDismissFocusOnBlankClick(
        isComposerFocused: Bool,
        isQuickLookOpen: Bool,
        isInteractiveControlHit: Bool
    ) -> Bool {
        isComposerFocused && !isQuickLookOpen && !isInteractiveControlHit
    }

    #if os(macOS)
    /// Inspects `NSPasteboard` directly and returns the classified payload plus total image count.
    public static func classifyPasteboard(
        _ pasteboard: NSPasteboard,
        remainingCapacity: Int
    ) -> (payload: MumboPastePayload, totalCount: Int) {
        var entries: [MumboPasteItemKind] = []

        if let urls = pasteboard.readObjects(
            forClasses: [NSURL.self],
            options: [.urlReadingFileURLsOnly: true]
        ) as? [URL] {
            for url in urls {
                entries.append(.fileURL(url))
            }
        }

        if let pbItems = pasteboard.pasteboardItems {
            for pbItem in pbItems {
                if let fileURLString = pbItem.string(forType: .fileURL),
                   let url = URL(string: fileURLString),
                   url.isFileURL,
                   !entries.contains(.fileURL(url)) {
                    entries.append(.fileURL(url))
                }

                // Pick one best image representation per pasteboard item so screenshots
                // exposing both PNG and TIFF are never enqueued twice.
                if let picked = extractBestImageData(from: pbItem) {
                    entries.append(.imageData(data: picked.data, uti: picked.uti))
                }
            }
        }

        let hasImageEntry = entries.contains { entry in
            switch entry {
            case .imageData: return true
            case let .fileURL(url): return isImageFileURL(url)
            case .text, .other: return false
            }
        }
        let hasAnyFileURL = entries.contains {
            if case .fileURL = $0 { return true }
            return false
        }

        if !hasImageEntry && !hasAnyFileURL {
            if let png = pasteboard.data(forType: .png), !png.isEmpty {
                entries.append(.imageData(data: png, uti: UTType.png.identifier))
            } else if let tiff = pasteboard.data(forType: .tiff), !tiff.isEmpty {
                entries.append(.imageData(data: tiff, uti: UTType.tiff.identifier))
            }
        }

        return classifyDetailed(items: entries, remainingCapacity: remainingCapacity)
    }

    private static func extractBestImageData(
        from item: NSPasteboardItem
    ) -> (data: Data, uti: String)? {
        for type in preferredImageTypes {
            let pbType = NSPasteboard.PasteboardType(type.identifier)
            if item.availableType(from: [pbType]) != nil,
               let data = item.data(forType: pbType),
               !data.isEmpty {
                return (data, type.identifier)
            }
        }

        for pbType in item.types {
            guard let type = UTType(pbType.rawValue),
                  type.conforms(to: .image),
                  let data = item.data(forType: pbType),
                  !data.isEmpty else {
                continue
            }
            return (data, type.identifier)
        }
        return nil
    }
    #endif
}

/// Pure resolver for Telegram-style Up-Arrow quick edit eligibility and unchanged-edit checks.
public enum MumboMessageQuickEditResolver {
    /// Returns the newest editable message authored by `localIdentity`, scanning newest-to-oldest.
    /// Skips empty/nil identities, other senders, missing/blank `serverMessageID`, non-`.sent`
    /// delivery states, deleted tombstones, `.systemEvent` entries, and whitespace/image-only bodies.
    public static func latestEditableMessage(
        in messages: [MumboChatMessage],
        localIdentity: String?
    ) -> MumboChatMessage? {
        guard let identity = localIdentity,
              !identity.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return nil
        }
        return messages.reversed().first { message in
            guard message.senderID == identity,
                  let serverID = message.serverMessageID?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !serverID.isEmpty,
                  message.deliveryState == .sent,
                  message.deletedAt == nil,
                  message.kind != .systemEvent else {
                return false
            }
            return !message.body.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }
    }

    /// Returns `true` only when the trimmed draft differs from the original trimmed message body.
    public static func shouldSubmitEdit(draft: String, originalBody: String) -> Bool {
        draft.trimmingCharacters(in: .whitespacesAndNewlines)
            != originalBody.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

// MARK: - Cross-Platform Paste-Intercepting Text Input

/// Native text input wrapper that intercepts direct `Cmd+V` / paste image payloads inside the
/// focused composer while preserving plain-text paste, IME `hasMarkedText()` safety,
/// `Shift`/`Option`+Return newlines, and `Esc` focus dismissal.
public struct PasteInterceptingTextInput {
    @Binding public var text: String
    public let placeholder: String
    public let isEnabled: Bool
    @Binding public var isFocused: Bool
    public let isQuickLookOpen: Bool
    public let isMentionPopoverOpen: Bool
    public let isEditingMessage: Bool
    public let pendingCaretUTF16Offset: Int?
    public let maxLines: Int
    public let minHeight: CGFloat
    public let accessibilityLabelText: String
    public let remainingCapacity: () -> Int
    public let canQuickEditLastMessage: () -> Bool
    public let onSubmit: () -> Void
    public let onPasteImages: ([MumboPastedImage], Int) -> Void
    public let onPasteImageURLs: ([URL], Int) -> Void
    public let onDismissFocus: () -> Void
    public let onCaretChange: ((Int) -> Void)?
    public let onMentionKeyAction: ((MumboComposerKeyAction) -> Void)?
    public let onQuickEditLastMessage: (() -> Void)?
    public let onCancelEdit: (() -> Void)?
    public let onConsumePendingCaret: (() -> Void)?

    public init(
        text: Binding<String>,
        placeholder: String,
        isEnabled: Bool,
        isFocused: Binding<Bool>,
        isQuickLookOpen: Bool = false,
        isMentionPopoverOpen: Bool = false,
        isEditingMessage: Bool = false,
        pendingCaretUTF16Offset: Int? = nil,
        maxLines: Int = 5,
        minHeight: CGFloat = 20,
        accessibilityLabel: String = "Message composer",
        remainingCapacity: @escaping () -> Int,
        canQuickEditLastMessage: @escaping () -> Bool = { false },
        onSubmit: @escaping () -> Void,
        onPasteImages: @escaping ([MumboPastedImage], Int) -> Void,
        onPasteImageURLs: @escaping ([URL], Int) -> Void,
        onDismissFocus: @escaping () -> Void = {},
        onCaretChange: ((Int) -> Void)? = nil,
        onMentionKeyAction: ((MumboComposerKeyAction) -> Void)? = nil,
        onQuickEditLastMessage: (() -> Void)? = nil,
        onCancelEdit: (() -> Void)? = nil,
        onConsumePendingCaret: (() -> Void)? = nil
    ) {
        self._text = text
        self.placeholder = placeholder
        self.isEnabled = isEnabled
        self._isFocused = isFocused
        self.isQuickLookOpen = isQuickLookOpen
        self.isMentionPopoverOpen = isMentionPopoverOpen
        self.isEditingMessage = isEditingMessage
        self.pendingCaretUTF16Offset = pendingCaretUTF16Offset
        self.maxLines = max(1, maxLines)
        self.minHeight = max(16, minHeight)
        self.accessibilityLabelText = accessibilityLabel
        self.remainingCapacity = remainingCapacity
        self.canQuickEditLastMessage = canQuickEditLastMessage
        self.onSubmit = onSubmit
        self.onPasteImages = onPasteImages
        self.onPasteImageURLs = onPasteImageURLs
        self.onDismissFocus = onDismissFocus
        self.onCaretChange = onCaretChange
        self.onMentionKeyAction = onMentionKeyAction
        self.onQuickEditLastMessage = onQuickEditLastMessage
        self.onCancelEdit = onCancelEdit
        self.onConsumePendingCaret = onConsumePendingCaret
    }
}

#if os(macOS)
/// `NSScrollView` subclass that keeps its document `NSTextView` and `NSTextContainer`
/// writable width synchronized with `contentSize.width` without re-entrant constraint
/// invalidation or SwiftUI state mutations inside `layout()`.
final class ComposerScrollView: NSScrollView {
    private var lastSyncedWidth: CGFloat = 0

    override func layout() {
        super.layout()
        syncDocumentViewWidthIfNeeded()
    }

    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        syncDocumentViewWidthIfNeeded()
    }

    func syncDocumentViewWidthIfNeeded() {
        guard let textView = documentView as? NSTextView else { return }
        let targetWidth = contentSize.width
        guard targetWidth > 0, targetWidth.isFinite else { return }

        let horizontalInset = textView.textContainerInset.width * 2
        let containerWidth = max(1, targetWidth - horizontalInset)
        let frameWidthDiff = abs(textView.frame.size.width - targetWidth)
        let containerWidthDiff = abs((textView.textContainer?.containerSize.width ?? 0) - containerWidth)

        guard frameWidthDiff > 0.5 || containerWidthDiff > 0.5 || abs(lastSyncedWidth - targetWidth) > 0.5 else {
            return
        }

        lastSyncedWidth = targetWidth
        if frameWidthDiff > 0.5 {
            let targetHeight = max(textView.minSize.height, max(contentSize.height, textView.frame.size.height))
            textView.setFrameSize(NSSize(width: targetWidth, height: targetHeight))
        }
        if let textContainer = textView.textContainer,
           abs(textContainer.containerSize.width - containerWidth) > 0.5 {
            textContainer.containerSize = NSSize(width: containerWidth, height: .greatestFiniteMagnitude)
        }
    }
}

struct ComposerMeasuredHeight: Equatable {
    let contentHeight: CGFloat
    let clampedHeight: CGFloat
    let maxHeight: CGFloat
    let needsVerticalScroll: Bool
}

extension PasteInterceptingTextInput: NSViewRepresentable {
    public func makeCoordinator() -> Coordinator {
        Coordinator(parent: self)
    }

    public func makeNSView(context: Context) -> NSScrollView {
        let initialWidth: CGFloat = 240
        let scrollView = ComposerScrollView(frame: NSRect(x: 0, y: 0, width: initialWidth, height: minHeight))
        scrollView.borderType = .noBorder
        scrollView.drawsBackground = false
        scrollView.hasHorizontalScroller = false
        scrollView.hasVerticalScroller = false
        scrollView.autohidesScrollers = true
        scrollView.scrollerStyle = .overlay
        // Keep `translatesAutoresizingMaskIntoConstraints == true` on the root view returned
        // to SwiftUI's `NSHostingView` so AppKit never hits `_postWindowNeedsUpdateConstraints`
        // display-cycle exceptions during typing/resizing.

        let textView = PasteInterceptingNSTextView(frame: NSRect(x: 0, y: 0, width: initialWidth, height: minHeight))
        textView.delegate = context.coordinator
        textView.isRichText = false
        textView.importsGraphics = false
        textView.allowsUndo = true
        textView.usesFindBar = false
        textView.isAutomaticDataDetectionEnabled = false
        textView.drawsBackground = false
        textView.backgroundColor = .clear
        textView.font = NSFont.preferredFont(forTextStyle: .body)
        textView.textColor = isEnabled ? .labelColor : .secondaryLabelColor
        textView.insertionPointColor = .labelColor
        textView.isEditable = isEnabled
        textView.isSelectable = true
        textView.isHorizontallyResizable = false
        textView.isVerticallyResizable = true
        textView.autoresizingMask = [.width]
        textView.textContainerInset = NSSize(width: 0, height: 1)
        textView.textContainer?.lineFragmentPadding = 0
        textView.textContainer?.widthTracksTextView = true
        textView.textContainer?.containerSize = NSSize(width: initialWidth, height: CGFloat.greatestFiniteMagnitude)
        textView.minSize = NSSize(width: 0, height: minHeight)
        textView.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        textView.placeholderString = placeholder
        textView.string = text
        textView.setAccessibilityLabel(accessibilityLabelText)

        context.coordinator.bindCallbacks(on: textView, parent: self)
        context.coordinator.textView = textView
        context.coordinator.scrollView = scrollView

        scrollView.documentView = textView
        scrollView.syncDocumentViewWidthIfNeeded()
        return scrollView
    }

    public func updateNSView(_ scrollView: NSScrollView, context: Context) {
        context.coordinator.parent = self
        guard let textView = context.coordinator.textView else { return }

        context.coordinator.bindCallbacks(on: textView, parent: self)

        if textView.string != text && !textView.hasMarkedText() {
            context.coordinator.isUpdatingFromSwiftUI = true
            let selectedRange = textView.selectedRange()
            textView.string = text
            let targetLocation = pendingCaretUTF16Offset ?? selectedRange.location
            let safeLocation = max(0, min(targetLocation, (text as NSString).length))
            textView.setSelectedRange(NSRange(location: safeLocation, length: 0))
            context.coordinator.isUpdatingFromSwiftUI = false
            textView.needsDisplay = true
            if pendingCaretUTF16Offset != nil {
                DispatchQueue.main.async { [weak coordinator = context.coordinator] in
                    coordinator?.parent.onConsumePendingCaret?()
                }
            }
        } else if let pending = pendingCaretUTF16Offset {
            let safeLocation = max(0, min(pending, (textView.string as NSString).length))
            if textView.selectedRange().location != safeLocation || textView.selectedRange().length != 0 {
                textView.setSelectedRange(NSRange(location: safeLocation, length: 0))
            }
            DispatchQueue.main.async { [weak coordinator = context.coordinator] in
                coordinator?.parent.onConsumePendingCaret?()
            }
        }

        if textView.placeholderString != placeholder {
            textView.placeholderString = placeholder
            textView.needsDisplay = true
        }

        if textView.isEditable != isEnabled {
            textView.isEditable = isEnabled
        }
        let targetTextColor: NSColor = isEnabled ? .labelColor : .secondaryLabelColor
        if textView.textColor != targetTextColor {
            textView.textColor = targetTextColor
        }
        if textView.accessibilityLabel() != accessibilityLabelText {
            textView.setAccessibilityLabel(accessibilityLabelText)
        }

        if !isEnabled {
            let needsResign = context.coordinator.lastRequestedFocus
                || textView.window?.firstResponder === textView
            context.coordinator.lastRequestedFocus = false
            if needsResign {
                context.coordinator.scheduleFocusUpdate(shouldFocus: false, forceResignOnly: true)
            }
            if isFocused {
                let generation = context.coordinator.focusRequestGeneration
                DispatchQueue.main.async { [weak coordinator = context.coordinator] in
                    guard let coordinator,
                          !coordinator.parent.isEnabled,
                          coordinator.focusRequestGeneration == generation else {
                        return
                    }
                    if coordinator.parent.isFocused {
                        coordinator.parent.isFocused = false
                    }
                }
            }
        } else if context.coordinator.lastRequestedFocus != isFocused {
            context.coordinator.lastRequestedFocus = isFocused
            context.coordinator.scheduleFocusUpdate(shouldFocus: isFocused, forceResignOnly: false)
        }

        if let composerScrollView = scrollView as? ComposerScrollView {
            composerScrollView.syncDocumentViewWidthIfNeeded()
        }
        context.coordinator.scheduleVerticalScrollerUpdateIfNeeded()
    }

    public static func dismantleNSView(_ nsView: NSScrollView, coordinator: Coordinator) {
        coordinator.teardown(scrollView: nsView)
    }

    public func sizeThatFits(
        _ proposal: ProposedViewSize,
        nsView scrollView: NSScrollView,
        context: Context
    ) -> CGSize? {
        guard let textView = context.coordinator.textView else { return nil }
        let effectiveText = textView.hasMarkedText() ? textView.string : text
        return Self.computeSizeThatFits(
            proposal: proposal,
            scrollView: scrollView,
            textView: textView,
            text: effectiveText,
            maxLines: maxLines,
            minHeight: minHeight
        )
    }

    static func computeSizeThatFits(
        proposal: ProposedViewSize,
        scrollView: NSScrollView,
        textView: NSTextView,
        text: String? = nil,
        maxLines: Int,
        minHeight: CGFloat
    ) -> CGSize {
        let font = textView.font ?? NSFont.preferredFont(forTextStyle: .body)
        let padding = textView.textContainer?.lineFragmentPadding ?? 0
        let inset = textView.textContainerInset

        // Keep `sizeThatFits` 100% pure with respect to the live `NSTextView` / `NSTextContainer`.
        // Handle `0`, `nil`, and `.infinity` probes without wrapping at or mutating to `40pt`.
        if let proposedWidth = proposal.width, proposedWidth.isFinite, proposedWidth <= 0 {
            let singleLine = Self.measureTextHeight(
                text: "",
                font: font,
                width: 1,
                lineFragmentPadding: padding,
                textContainerInset: inset,
                maxLines: maxLines,
                minHeight: minHeight
            )
            return CGSize(width: 0, height: singleLine.clampedHeight)
        }

        let fallbackWidth: CGFloat = scrollView.contentSize.width > 1 ? scrollView.contentSize.width : 240
        let resolvedWidth: CGFloat
        if let proposedWidth = proposal.width, proposedWidth.isFinite, proposedWidth > 0 {
            resolvedWidth = proposedWidth
        } else {
            resolvedWidth = fallbackWidth
        }

        let measured = Self.measureTextHeight(
            text: text ?? textView.string,
            font: font,
            width: resolvedWidth,
            lineFragmentPadding: padding,
            textContainerInset: inset,
            maxLines: maxLines,
            minHeight: minHeight
        )
        return CGSize(width: resolvedWidth, height: measured.clampedHeight)
    }

    /// Pure, detached text height measurement that never touches any live `NSTextView`
    /// or `NSTextContainer`. Matches `NSTextView`'s font, `lineFragmentPadding`,
    /// `textContainerInset`, and trailing-newline line-fragment behavior.
    static func measureTextHeight(
        text: String,
        font: NSFont,
        width: CGFloat,
        lineFragmentPadding: CGFloat = 0,
        textContainerInset: NSSize = NSSize(width: 0, height: 1),
        maxLines: Int,
        minHeight: CGFloat
    ) -> ComposerMeasuredHeight {
        let layoutManager = NSLayoutManager()
        let lineHeight = ceil(layoutManager.defaultLineHeight(for: font))
        let verticalInset = textContainerInset.height * 2
        let singleLineHeight = lineHeight + verticalInset
        let resolvedMaxLines = max(1, maxLines)
        let maxHeight = max(minHeight, lineHeight * CGFloat(resolvedMaxLines) + verticalInset)

        if text.isEmpty {
            let clamped = min(maxHeight, max(minHeight, singleLineHeight))
            return ComposerMeasuredHeight(
                contentHeight: singleLineHeight,
                clampedHeight: clamped,
                maxHeight: maxHeight,
                needsVerticalScroll: false
            )
        }

        let containerWidth = max(1, width - textContainerInset.width * 2)
        let textStorage = NSTextStorage(string: text, attributes: [.font: font])
        let textContainer = NSTextContainer(size: NSSize(width: containerWidth, height: .greatestFiniteMagnitude))
        textContainer.lineFragmentPadding = lineFragmentPadding
        textStorage.addLayoutManager(layoutManager)
        layoutManager.addTextContainer(textContainer)
        layoutManager.ensureLayout(for: textContainer)

        let used = layoutManager.usedRect(for: textContainer)
        var rawTextHeight = used.height
        if layoutManager.extraLineFragmentTextContainer === textContainer {
            rawTextHeight = max(rawTextHeight, layoutManager.extraLineFragmentRect.maxY)
        }
        let measured = max(singleLineHeight, ceil(rawTextHeight + verticalInset))
        let clamped = min(maxHeight, max(minHeight, measured))
        return ComposerMeasuredHeight(
            contentHeight: measured,
            clampedHeight: clamped,
            maxHeight: maxHeight,
            needsVerticalScroll: measured > maxHeight + 1
        )
    }

    public final class Coordinator: NSObject, NSTextViewDelegate {
        var parent: PasteInterceptingTextInput
        weak var textView: PasteInterceptingNSTextView?
        weak var scrollView: NSScrollView?
        var isUpdatingFromSwiftUI = false
        var lastRequestedFocus = false
        private(set) var focusRequestGeneration = 0
        private(set) var isScrollerUpdateScheduled = false

        init(parent: PasteInterceptingTextInput) {
            self.parent = parent
            self.lastRequestedFocus = parent.isFocused
        }

        func bindCallbacks(on textView: PasteInterceptingNSTextView, parent: PasteInterceptingTextInput) {
            textView.capacityProvider = parent.remainingCapacity
            textView.isQuickLookOpenProvider = { [weak self] in
                self?.parent.isQuickLookOpen ?? false
            }
            textView.isMentionPopoverOpenProvider = { [weak self] in
                self?.parent.isMentionPopoverOpen ?? false
            }
            textView.isEditingMessageProvider = { [weak self] in
                self?.parent.isEditingMessage ?? false
            }
            textView.canQuickEditLastMessageProvider = { [weak self] in
                self?.parent.canQuickEditLastMessage() ?? false
            }
            textView.onPasteImages = { [weak self] images, total in
                self?.parent.onPasteImages(images, total)
            }
            textView.onPasteImageURLs = { [weak self] urls, total in
                self?.parent.onPasteImageURLs(urls, total)
            }
            textView.onSubmit = { [weak self] in
                self?.parent.onSubmit()
            }
            textView.onMentionKeyAction = { [weak self] action in
                DispatchQueue.main.async { [weak self] in
                    self?.parent.onMentionKeyAction?(action)
                }
            }
            textView.onQuickEditLastMessage = { [weak self] in
                DispatchQueue.main.async { [weak self] in
                    self?.parent.onQuickEditLastMessage?()
                }
            }
            textView.onCancelEdit = { [weak self] in
                DispatchQueue.main.async { [weak self] in
                    self?.parent.onCancelEdit?()
                }
            }
            textView.onDismissFocus = { [weak self] in
                guard let self else { return }
                self.lastRequestedFocus = false
                self.focusRequestGeneration &+= 1
                let generation = self.focusRequestGeneration
                DispatchQueue.main.async { [weak self] in
                    guard let self, self.focusRequestGeneration == generation else { return }
                    self.parent.isFocused = false
                    self.parent.onDismissFocus()
                }
            }
            textView.onFocusChange = { [weak self] focused in
                guard let self else { return }
                self.lastRequestedFocus = focused
                self.focusRequestGeneration &+= 1
                let generation = self.focusRequestGeneration
                DispatchQueue.main.async { [weak self] in
                    guard let self, self.focusRequestGeneration == generation else { return }
                    if self.parent.isFocused != focused {
                        self.parent.isFocused = focused
                    }
                }
            }
        }

        func scheduleFocusUpdate(shouldFocus: Bool, forceResignOnly: Bool) {
            focusRequestGeneration &+= 1
            let generation = focusRequestGeneration
            DispatchQueue.main.async { [weak self] in
                guard let self,
                      self.focusRequestGeneration == generation,
                      let textView = self.textView,
                      let window = textView.window else {
                    return
                }
                if forceResignOnly || !shouldFocus {
                    if window.firstResponder === textView {
                        window.makeFirstResponder(nil)
                    }
                } else if self.parent.isEnabled, self.parent.isFocused, window.firstResponder !== textView {
                    window.makeFirstResponder(textView)
                }
            }
        }

        func teardown(scrollView: NSScrollView?) {
            focusRequestGeneration &+= 1
            isScrollerUpdateScheduled = false
            let targetTextView = textView ?? (scrollView?.documentView as? PasteInterceptingNSTextView)
            if let targetTextView {
                targetTextView.delegate = nil
                targetTextView.capacityProvider = nil
                targetTextView.isQuickLookOpenProvider = nil
                targetTextView.isMentionPopoverOpenProvider = nil
                targetTextView.isEditingMessageProvider = nil
                targetTextView.canQuickEditLastMessageProvider = nil
                targetTextView.onPasteImages = nil
                targetTextView.onPasteImageURLs = nil
                targetTextView.onSubmit = nil
                targetTextView.onMentionKeyAction = nil
                targetTextView.onQuickEditLastMessage = nil
                targetTextView.onCancelEdit = nil
                targetTextView.onDismissFocus = nil
                targetTextView.onFocusChange = nil
            }
            textView = nil
            self.scrollView = nil
        }

        func scheduleVerticalScrollerUpdateIfNeeded() {
            guard !isScrollerUpdateScheduled,
                  let scrollView,
                  let textView else {
                return
            }
            let width = scrollView.contentSize.width
            guard width > 1 else { return }

            let measured = PasteInterceptingTextInput.measureTextHeight(
                text: textView.string,
                font: textView.font ?? NSFont.preferredFont(forTextStyle: .body),
                width: width,
                lineFragmentPadding: textView.textContainer?.lineFragmentPadding ?? 0,
                textContainerInset: textView.textContainerInset,
                maxLines: parent.maxLines,
                minHeight: parent.minHeight
            )
            guard scrollView.hasVerticalScroller != measured.needsVerticalScroll else { return }

            isScrollerUpdateScheduled = true
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.isScrollerUpdateScheduled = false
                guard let scrollView = self.scrollView,
                      let textView = self.textView,
                      scrollView.contentSize.width > 1 else {
                    return
                }
                let latest = PasteInterceptingTextInput.measureTextHeight(
                    text: textView.string,
                    font: textView.font ?? NSFont.preferredFont(forTextStyle: .body),
                    width: scrollView.contentSize.width,
                    lineFragmentPadding: textView.textContainer?.lineFragmentPadding ?? 0,
                    textContainerInset: textView.textContainerInset,
                    maxLines: self.parent.maxLines,
                    minHeight: self.parent.minHeight
                )
                if scrollView.hasVerticalScroller != latest.needsVerticalScroll {
                    scrollView.hasVerticalScroller = latest.needsVerticalScroll
                }
            }
        }

        public func textDidChange(_ notification: Notification) {
            guard !isUpdatingFromSwiftUI, let textView else { return }
            let updated = textView.string
            let caret = textView.selectedRange().location
            if parent.text != updated {
                parent.text = updated
            }
            if let onCaretChange = parent.onCaretChange {
                DispatchQueue.main.async {
                    onCaretChange(caret)
                }
            }
            textView.needsDisplay = true
            scheduleVerticalScrollerUpdateIfNeeded()
        }

        public func textViewDidChangeSelection(_ notification: Notification) {
            guard !isUpdatingFromSwiftUI, let textView else { return }
            let caret = textView.selectedRange().location
            if let onCaretChange = parent.onCaretChange {
                DispatchQueue.main.async {
                    onCaretChange(caret)
                }
            }
        }
    }
}

final class PasteInterceptingNSTextView: NSTextView {
    var placeholderString: String = ""
    var capacityProvider: (() -> Int)?
    var isQuickLookOpenProvider: (() -> Bool)?
    var isMentionPopoverOpenProvider: (() -> Bool)?
    var isEditingMessageProvider: (() -> Bool)?
    var canQuickEditLastMessageProvider: (() -> Bool)?
    var onPasteImages: (([MumboPastedImage], Int) -> Void)?
    var onPasteImageURLs: (([URL], Int) -> Void)?
    var onSubmit: (() -> Void)?
    var onMentionKeyAction: ((MumboComposerKeyAction) -> Void)?
    var onQuickEditLastMessage: (() -> Void)?
    var onCancelEdit: (() -> Void)?
    var onDismissFocus: (() -> Void)?
    var onFocusChange: ((Bool) -> Void)?

    override var acceptsFirstResponder: Bool {
        isEditable && super.acceptsFirstResponder
    }

    override func becomeFirstResponder() -> Bool {
        let accepted = super.becomeFirstResponder()
        if accepted {
            onFocusChange?(true)
        }
        return accepted
    }

    override func resignFirstResponder() -> Bool {
        let resigned = super.resignFirstResponder()
        if resigned {
            onFocusChange?(false)
        }
        return resigned
    }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        guard string.isEmpty, !placeholderString.isEmpty else { return }
        let attrs: [NSAttributedString.Key: Any] = [
            .font: font ?? NSFont.preferredFont(forTextStyle: .body),
            .foregroundColor: NSColor.placeholderTextColor
        ]
        let origin = NSPoint(
            x: textContainerInset.width + (textContainer?.lineFragmentPadding ?? 0),
            y: textContainerInset.height
        )
        let availableWidth = max(0, bounds.width - origin.x * 2)
        let availableHeight = max(0, bounds.height - origin.y)
        let rect = NSRect(origin: origin, size: NSSize(width: availableWidth, height: availableHeight))
        (placeholderString as NSString).draw(
            with: rect,
            options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine],
            attributes: attrs
        )
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        if isEditable,
           window?.firstResponder === self,
           flags == .command,
           event.charactersIgnoringModifiers?.lowercased() == "v" {
            paste(nil)
            return true
        }
        return super.performKeyEquivalent(with: event)
    }

    override func paste(_ sender: Any?) {
        guard isEditable else { return }
        let capacity = max(0, capacityProvider?() ?? 0)
        let classification = MumboPasteInspector.classifyPasteboard(
            NSPasteboard.general,
            remainingCapacity: capacity
        )
        switch classification.payload {
        case let .images(images):
            onPasteImages?(images, classification.totalCount)
            return
        case let .imageFileURLs(urls):
            onPasteImageURLs?(urls, classification.totalCount)
            return
        case .textFallback:
            super.paste(sender)
        }
    }

    override func doCommand(by selector: Selector) {
        let mentionOpen = isMentionPopoverOpenProvider?() ?? false
        if selector == #selector(NSResponder.moveUp(_:)) {
            let action = MumboPasteInspector.actionForArrowKey(
                isUp: true,
                hasMarkedText: hasMarkedText(),
                isMentionPopoverOpen: mentionOpen,
                isComposerEmpty: string.isEmpty,
                hasPendingAttachments: false,
                isEditingMessage: isEditingMessageProvider?() ?? false,
                isReplyingToMessage: false,
                hasEditableMessage: canQuickEditLastMessageProvider?() ?? false
            )
            switch action {
            case .moveSelectionUp:
                onMentionKeyAction?(action)
                return
            case .editLastMessage:
                onQuickEditLastMessage?()
                return
            default:
                break
            }
            super.doCommand(by: selector)
            return
        }

        if selector == #selector(NSResponder.moveDown(_:)) {
            let action = MumboPasteInspector.actionForArrowKey(
                isUp: false,
                hasMarkedText: hasMarkedText(),
                isMentionPopoverOpen: mentionOpen
            )
            if action == .moveSelectionDown {
                onMentionKeyAction?(action)
                return
            }
            super.doCommand(by: selector)
            return
        }

        if selector == #selector(NSResponder.insertTab(_:)) {
            let action = MumboPasteInspector.actionForTabKey(
                hasMarkedText: hasMarkedText(),
                isMentionPopoverOpen: mentionOpen
            )
            if action == .acceptCompletion {
                onMentionKeyAction?(action)
                return
            }
            super.doCommand(by: selector)
            return
        }

        if selector == #selector(NSResponder.insertNewline(_:)) {
            let flags = NSApp.currentEvent?.modifierFlags ?? []
            let action = MumboPasteInspector.actionForReturnKey(
                hasMarkedText: hasMarkedText(),
                shiftPressed: flags.contains(.shift),
                optionPressed: flags.contains(.option),
                isMentionPopoverOpen: mentionOpen
            )
            switch action {
            case .passThrough:
                super.doCommand(by: selector)
            case .insertNewline:
                super.doCommand(by: #selector(NSResponder.insertNewlineIgnoringFieldEditor(_:)))
            case .acceptCompletion:
                onMentionKeyAction?(action)
            case .submit:
                onSubmit?()
            case .dismissFocus, .moveSelectionUp, .moveSelectionDown, .dismissCompletion, .editLastMessage, .cancelEdit:
                break
            }
            return
        }

        if selector == #selector(NSResponder.insertNewlineIgnoringFieldEditor(_:)) {
            super.doCommand(by: selector)
            return
        }

        if selector == #selector(NSResponder.cancelOperation(_:)) {
            let action = MumboPasteInspector.actionForEscapeKey(
                hasMarkedText: hasMarkedText(),
                isQuickLookOpen: isQuickLookOpenProvider?() ?? false,
                isMentionPopoverOpen: mentionOpen,
                isEditingMessage: isEditingMessageProvider?() ?? false
            )
            switch action {
            case .passThrough:
                super.doCommand(by: selector)
            case .dismissCompletion:
                onMentionKeyAction?(action)
            case .cancelEdit:
                onCancelEdit?()
            case .dismissFocus:
                window?.makeFirstResponder(nil)
                onDismissFocus?()
            case .submit, .insertNewline, .moveSelectionUp, .moveSelectionDown, .acceptCompletion, .editLastMessage:
                break
            }
            return
        }

        super.doCommand(by: selector)
    }

    override func accessibilityRole() -> NSAccessibility.Role? {
        .textArea
    }
}
#elseif os(iOS)
extension PasteInterceptingTextInput: UIViewRepresentable {
    public func makeCoordinator() -> Coordinator {
        Coordinator(parent: self)
    }

    public func makeUIView(context: Context) -> PasteInterceptingUITextView {
        let textView = PasteInterceptingUITextView()
        textView.delegate = context.coordinator
        textView.backgroundColor = .clear
        textView.font = UIFont.preferredFont(forTextStyle: .body)
        textView.adjustsFontForContentSizeCategory = true
        textView.textColor = isEnabled ? .label : .secondaryLabel
        textView.isEditable = isEnabled
        textView.isSelectable = true
        textView.isScrollEnabled = false
        textView.textContainerInset = UIEdgeInsets(top: 1, left: 0, bottom: 1, right: 0)
        textView.textContainer.lineFragmentPadding = 0
        textView.text = text
        textView.placeholderText = placeholder
        textView.accessibilityLabel = accessibilityLabelText
        textView.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        context.coordinator.bindCallbacks(on: textView, parent: self)
        context.coordinator.textView = textView
        return textView
    }

    public func updateUIView(_ textView: PasteInterceptingUITextView, context: Context) {
        context.coordinator.parent = self
        context.coordinator.bindCallbacks(on: textView, parent: self)

        if textView.text != text && textView.markedTextRange == nil {
            context.coordinator.isUpdatingFromSwiftUI = true
            let selected = textView.selectedRange
            textView.text = text
            let target = pendingCaretUTF16Offset ?? selected.location
            let safe = max(0, min(target, (text as NSString).length))
            textView.selectedRange = NSRange(location: safe, length: 0)
            context.coordinator.isUpdatingFromSwiftUI = false
            textView.updatePlaceholderVisibility()
            if pendingCaretUTF16Offset != nil {
                DispatchQueue.main.async {
                    self.onConsumePendingCaret?()
                }
            }
        } else if let pending = pendingCaretUTF16Offset {
            let safe = max(0, min(pending, (textView.text as NSString).length))
            textView.selectedRange = NSRange(location: safe, length: 0)
            DispatchQueue.main.async {
                self.onConsumePendingCaret?()
            }
        }

        if textView.placeholderText != placeholder {
            textView.placeholderText = placeholder
        }

        textView.isEditable = isEnabled
        textView.textColor = isEnabled ? .label : .secondaryLabel
        textView.accessibilityLabel = accessibilityLabelText

        if !isEnabled, textView.isFirstResponder {
            textView.resignFirstResponder()
            context.coordinator.lastRequestedFocus = false
            if isFocused {
                DispatchQueue.main.async {
                    self.isFocused = false
                }
            }
        } else if context.coordinator.lastRequestedFocus != isFocused {
            context.coordinator.lastRequestedFocus = isFocused
            if isFocused, !textView.isFirstResponder, isEnabled {
                textView.becomeFirstResponder()
            } else if !isFocused, textView.isFirstResponder {
                textView.resignFirstResponder()
            }
        }
    }

    public func sizeThatFits(
        _ proposal: ProposedViewSize,
        uiView textView: PasteInterceptingUITextView,
        context: Context
    ) -> CGSize? {
        let proposedWidth = proposal.width ?? textView.bounds.width
        let safeWidth = max(40, proposedWidth.isFinite ? proposedWidth : 240)
        let font = textView.font ?? UIFont.preferredFont(forTextStyle: .body)
        let verticalInset = textView.textContainerInset.top + textView.textContainerInset.bottom
        let singleLine = ceil(font.lineHeight + verticalInset)
        let maxHeight = max(minHeight, ceil(font.lineHeight * CGFloat(maxLines) + verticalInset))
        let fitted = textView.sizeThatFits(CGSize(width: safeWidth, height: .greatestFiniteMagnitude))
        let desired = max(minHeight, max(singleLine, ceil(fitted.height)))
        textView.isScrollEnabled = desired > maxHeight + 1
        return CGSize(width: safeWidth, height: min(maxHeight, desired))
    }

    public final class Coordinator: NSObject, UITextViewDelegate {
        var parent: PasteInterceptingTextInput
        weak var textView: PasteInterceptingUITextView?
        var isUpdatingFromSwiftUI = false
        var lastRequestedFocus = false

        init(parent: PasteInterceptingTextInput) {
            self.parent = parent
            self.lastRequestedFocus = parent.isFocused
        }

        func bindCallbacks(on textView: PasteInterceptingUITextView, parent: PasteInterceptingTextInput) {
            textView.capacityProvider = parent.remainingCapacity
            textView.isQuickLookOpenProvider = { [weak self] in
                self?.parent.isQuickLookOpen ?? false
            }
            textView.isMentionPopoverOpenProvider = { [weak self] in
                self?.parent.isMentionPopoverOpen ?? false
            }
            textView.isEditingMessageProvider = { [weak self] in
                self?.parent.isEditingMessage ?? false
            }
            textView.canQuickEditLastMessageProvider = { [weak self] in
                self?.parent.canQuickEditLastMessage() ?? false
            }
            textView.onPasteImages = { [weak self] images, total in
                self?.parent.onPasteImages(images, total)
            }
            textView.onPasteImageURLs = { [weak self] urls, total in
                self?.parent.onPasteImageURLs(urls, total)
            }
            textView.onMentionKeyAction = { [weak self] action in
                DispatchQueue.main.async { [weak self] in
                    self?.parent.onMentionKeyAction?(action)
                }
            }
            textView.onQuickEditLastMessage = { [weak self] in
                DispatchQueue.main.async { [weak self] in
                    self?.parent.onQuickEditLastMessage?()
                }
            }
            textView.onCancelEdit = { [weak self] in
                DispatchQueue.main.async { [weak self] in
                    self?.parent.onCancelEdit?()
                }
            }
        }

        public func textViewDidBeginEditing(_ textView: UITextView) {
            lastRequestedFocus = true
            if !parent.isFocused {
                DispatchQueue.main.async {
                    self.parent.isFocused = true
                }
            }
        }

        public func textViewDidEndEditing(_ textView: UITextView) {
            lastRequestedFocus = false
            if parent.isFocused {
                DispatchQueue.main.async {
                    self.parent.isFocused = false
                }
            }
        }

        public func textViewDidChange(_ textView: UITextView) {
            guard !isUpdatingFromSwiftUI else { return }
            let updated = textView.text ?? ""
            let caret = textView.selectedRange.location
            if parent.text != updated {
                parent.text = updated
            }
            if let onCaretChange = parent.onCaretChange {
                DispatchQueue.main.async {
                    onCaretChange(caret)
                }
            }
            (textView as? PasteInterceptingUITextView)?.updatePlaceholderVisibility()
            textView.invalidateIntrinsicContentSize()
        }

        public func textViewDidChangeSelection(_ textView: UITextView) {
            guard !isUpdatingFromSwiftUI else { return }
            let caret = textView.selectedRange.location
            if let onCaretChange = parent.onCaretChange {
                DispatchQueue.main.async {
                    onCaretChange(caret)
                }
            }
        }
    }
}

public final class PasteInterceptingUITextView: UITextView {
    private let placeholderLabel = UILabel()
    var capacityProvider: (() -> Int)?
    var isQuickLookOpenProvider: (() -> Bool)?
    var isMentionPopoverOpenProvider: (() -> Bool)?
    var isEditingMessageProvider: (() -> Bool)?
    var canQuickEditLastMessageProvider: (() -> Bool)?
    var onPasteImages: (([MumboPastedImage], Int) -> Void)?
    var onPasteImageURLs: (([URL], Int) -> Void)?
    var onMentionKeyAction: ((MumboComposerKeyAction) -> Void)?
    var onQuickEditLastMessage: (() -> Void)?
    var onCancelEdit: (() -> Void)?

    public var placeholderText: String = "" {
        didSet {
            placeholderLabel.text = placeholderText
            updatePlaceholderVisibility()
        }
    }

    public override init(frame: CGRect, textContainer: NSTextContainer?) {
        super.init(frame: frame, textContainer: textContainer)
        configurePlaceholder()
    }

    required init?(coder: NSCoder) {
        super.init(coder: coder)
        configurePlaceholder()
    }

    private func configurePlaceholder() {
        placeholderLabel.font = font ?? UIFont.preferredFont(forTextStyle: .body)
        placeholderLabel.adjustsFontForContentSizeCategory = true
        placeholderLabel.textColor = .placeholderText
        placeholderLabel.numberOfLines = 1
        placeholderLabel.isAccessibilityElement = false
        placeholderLabel.translatesAutoresizingMaskIntoConstraints = false
        addSubview(placeholderLabel)
        NSLayoutConstraint.activate([
            placeholderLabel.topAnchor.constraint(equalTo: topAnchor, constant: textContainerInset.top),
            placeholderLabel.leadingAnchor.constraint(equalTo: leadingAnchor, constant: textContainerInset.left + textContainer.lineFragmentPadding),
            placeholderLabel.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor, constant: -textContainerInset.right)
        ])
    }

    func updatePlaceholderVisibility() {
        placeholderLabel.font = font ?? UIFont.preferredFont(forTextStyle: .body)
        placeholderLabel.isHidden = !text.isEmpty || placeholderText.isEmpty
    }

    public override var keyCommands: [UIKeyCommand]? {
        var commands = super.keyCommands ?? []
        guard markedTextRange == nil else {
            return commands.isEmpty ? nil : commands
        }
        let mentionOpen = isMentionPopoverOpenProvider?() ?? false
        let quickLookOpen = isQuickLookOpenProvider?() ?? false
        let isEditing = isEditingMessageProvider?() ?? false
        let canQuickEdit = canQuickEditLastMessageProvider?() ?? false
        let isComposerEmpty = (text ?? "").isEmpty

        let upAction = MumboPasteInspector.actionForArrowKey(
            isUp: true,
            hasMarkedText: false,
            isMentionPopoverOpen: mentionOpen,
            isComposerEmpty: isComposerEmpty,
            isEditingMessage: isEditing,
            hasEditableMessage: canQuickEdit
        )
        if upAction == .moveSelectionUp || upAction == .editLastMessage {
            let upCommand = UIKeyCommand(
                input: UIKeyCommand.inputUpArrow,
                modifierFlags: [],
                action: #selector(handleComposerUpArrowCommand)
            )
            upCommand.wantsPriorityOverSystemBehavior = true
            commands.append(upCommand)
        }

        let escapeAction = MumboPasteInspector.actionForEscapeKey(
            hasMarkedText: false,
            isQuickLookOpen: quickLookOpen,
            isMentionPopoverOpen: mentionOpen,
            isEditingMessage: isEditing
        )
        if escapeAction == .dismissCompletion || escapeAction == .cancelEdit {
            let escapeCommand = UIKeyCommand(
                input: UIKeyCommand.inputEscape,
                modifierFlags: [],
                action: #selector(handleComposerEscapeCommand)
            )
            escapeCommand.wantsPriorityOverSystemBehavior = true
            commands.append(escapeCommand)
        }

        return commands.isEmpty ? nil : commands
    }

    @objc private func handleComposerUpArrowCommand() {
        let action = MumboPasteInspector.actionForArrowKey(
            isUp: true,
            hasMarkedText: markedTextRange != nil,
            isMentionPopoverOpen: isMentionPopoverOpenProvider?() ?? false,
            isComposerEmpty: (text ?? "").isEmpty,
            isEditingMessage: isEditingMessageProvider?() ?? false,
            hasEditableMessage: canQuickEditLastMessageProvider?() ?? false
        )
        switch action {
        case .moveSelectionUp:
            onMentionKeyAction?(action)
        case .editLastMessage:
            onQuickEditLastMessage?()
        default:
            break
        }
    }

    @objc private func handleComposerEscapeCommand() {
        let action = MumboPasteInspector.actionForEscapeKey(
            hasMarkedText: markedTextRange != nil,
            isQuickLookOpen: isQuickLookOpenProvider?() ?? false,
            isMentionPopoverOpen: isMentionPopoverOpenProvider?() ?? false,
            isEditingMessage: isEditingMessageProvider?() ?? false
        )
        switch action {
        case .dismissCompletion:
            onMentionKeyAction?(action)
        case .cancelEdit:
            onCancelEdit?()
        default:
            break
        }
    }

    public override func canPaste(_ itemProviders: [NSItemProvider]) -> Bool {
        let hasImage = itemProviders.contains {
            MumboPasteInspector.preferredImageTypeIdentifier(for: $0) != nil
        }
        if hasImage {
            return true
        }
        return super.canPaste(itemProviders)
    }

    public override func paste(itemProviders: [NSItemProvider]) {
        guard isEditable else { return }
        let fileURLProviders = itemProviders.filter {
            MumboPasteInspector.isFileURLProvider($0)
        }
        let imageProviders = itemProviders.compactMap { provider -> (NSItemProvider, String)? in
            guard let id = MumboPasteInspector.preferredImageTypeIdentifier(for: provider) else {
                return nil
            }
            return (provider, id)
        }

        // Prefer image file URLs over thumbnail/icon representations and reject non-image
        // file URLs so pasting a PDF/TXT from Files.app never attaches its thumbnail icon.
        if !fileURLProviders.isEmpty {
            let group = DispatchGroup()
            var imageURLs: [URL] = []
            let lock = NSLock()
            for provider in fileURLProviders {
                group.enter()
                provider.loadItem(forTypeIdentifier: UTType.fileURL.identifier, options: nil) { item, _ in
                    defer { group.leave() }
                    let url: URL?
                    if let data = item as? Data {
                        url = URL(dataRepresentation: data, relativeTo: nil)
                    } else {
                        url = item as? URL
                    }
                    guard let url, MumboPasteInspector.isImageFileURL(url) else { return }
                    lock.lock()
                    imageURLs.append(url)
                    lock.unlock()
                }
            }
            group.notify(queue: .main) { [weak self] in
                guard let self else { return }
                if !imageURLs.isEmpty {
                    let capacity = max(0, self.capacityProvider?() ?? 0)
                    self.onPasteImageURLs?(Array(imageURLs.prefix(capacity)), imageURLs.count)
                } else {
                    self.fallbackPaste(itemProviders: itemProviders)
                }
            }
            return
        }

        if !imageProviders.isEmpty {
            let capacity = max(0, capacityProvider?() ?? 0)
            let total = imageProviders.count
            guard capacity > 0 else {
                onPasteImages?([], total)
                return
            }
            let accepted = Array(imageProviders.prefix(capacity))
            let group = DispatchGroup()
            var loaded: [MumboPastedImage] = []
            let lock = NSLock()

            for (provider, typeID) in accepted {
                group.enter()
                provider.loadDataRepresentation(forTypeIdentifier: typeID) { data, _ in
                    defer { group.leave() }
                    guard let data, !data.isEmpty else { return }
                    let info = MumboPasteInspector.filenameAndMIME(forUTI: typeID)
                    lock.lock()
                    loaded.append(MumboPastedImage(data: data, filename: info.filename, mimeType: info.mimeType))
                    lock.unlock()
                }
            }
            group.notify(queue: .main) { [weak self] in
                self?.onPasteImages?(loaded, total)
            }
            return
        }

        super.paste(itemProviders: itemProviders)
    }

    private func fallbackPaste(itemProviders: [NSItemProvider]) {
        super.paste(itemProviders: itemProviders)
    }

    public override func paste(_ sender: Any?) {
        guard isEditable else { return }
        let pb = UIPasteboard.general
        let providers = pb.itemProviders
        let hasFileURLProvider = providers.contains { MumboPasteInspector.isFileURLProvider($0) }
        let hasImageProvider = providers.contains {
            MumboPasteInspector.preferredImageTypeIdentifier(for: $0) != nil
        }
        if hasFileURLProvider || hasImageProvider {
            paste(itemProviders: providers)
            return
        }

        if let images = pb.images, !images.isEmpty {
            let capacity = max(0, capacityProvider?() ?? 0)
            let converted = images.prefix(capacity).compactMap { img -> MumboPastedImage? in
                guard let data = img.jpegData(compressionQuality: 0.92) else { return nil }
                return MumboPastedImage(data: data, filename: "pasted-image.jpg", mimeType: "image/jpeg")
            }
            onPasteImages?(converted, images.count)
            return
        }

        if let image = pb.image, let data = image.jpegData(compressionQuality: 0.92) {
            let capacity = max(0, capacityProvider?() ?? 0)
            let payload = capacity > 0
                ? [MumboPastedImage(data: data, filename: "pasted-image.jpg", mimeType: "image/jpeg")]
                : []
            onPasteImages?(payload, 1)
            return
        }

        super.paste(sender)
    }
}
#endif
