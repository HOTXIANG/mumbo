import Foundation
import ImageIO
import MumboCore
import SwiftUI
import UniformTypeIdentifiers
#if canImport(UIKit)
import UIKit
#elseif canImport(AppKit)
import AppKit
#endif

// MARK: - Off-Main-Thread Image Compression (Zero New Dependencies)

public struct MumboCompressedImage: Equatable, Sendable {
    public let data: Data
    public let mimeType: String
    public let filename: String
    public let width: Int
    public let height: Int

    public init(data: Data, mimeType: String, filename: String, width: Int, height: Int) {
        self.data = data
        self.mimeType = mimeType
        self.filename = filename
        self.width = width
        self.height = height
    }
}

public enum MumboImageCompressionError: Error, Equatable, LocalizedError, Sendable {
    case invalidImageData
    case encodingFailed
    case exceedsSizeLimit(maxBytes: Int, actualBytes: Int)

    public var errorDescription: String? {
        switch self {
        case .invalidImageData:
            return "Selected file is not a valid supported image."
        case .encodingFailed:
            return "Failed to compress image for upload."
        case let .exceedsSizeLimit(maxBytes, actualBytes):
            if maxBytes >= 102_400 {
                let maxMB = String(format: "%.1f", Double(maxBytes) / 1_048_576.0)
                let actualMB = String(format: "%.1f", Double(actualBytes) / 1_048_576.0)
                return "Image is too large (\(actualMB) MB; max \(maxMB) MB)."
            }
            let maxStr = ByteCountFormatter.string(fromByteCount: Int64(maxBytes), countStyle: .file)
            let actualStr = ByteCountFormatter.string(fromByteCount: Int64(actualBytes), countStyle: .file)
            return "Image is too large (\(actualStr); max \(maxStr))."
        }
    }
}

public enum MumboImageCompressor {
    /// Compresses and downscales an image strictly off the main thread using `ImageIO`.
    /// Normalizes EXIF orientation and strips metadata to minimize payload size and privacy leaks.
    public static func compressOffMainThread(
        data: Data,
        filename: String = "image.jpg",
        maxDimension: Int = MumboAttachmentUploadLimits.maxImageDimension,
        maxBytes: Int = MumboAttachmentUploadLimits.maxUploadBytes,
        quality: Double = MumboAttachmentUploadLimits.defaultJPEGQuality
    ) async throws -> MumboCompressedImage {
        try await Task.detached(priority: .userInitiated) {
            try compressSync(
                data: data,
                filename: filename,
                maxDimension: maxDimension,
                maxBytes: maxBytes,
                quality: quality
            )
        }.value
    }

    public static func compressSync(
        data: Data,
        filename: String = "image.jpg",
        maxDimension: Int = MumboAttachmentUploadLimits.maxImageDimension,
        maxBytes: Int = MumboAttachmentUploadLimits.maxUploadBytes,
        quality: Double = MumboAttachmentUploadLimits.defaultJPEGQuality
    ) throws -> MumboCompressedImage {
        guard !data.isEmpty,
              let source = CGImageSourceCreateWithData(data as CFData, nil),
              let sourceType = CGImageSourceGetType(source) as String? else {
            throw MumboImageCompressionError.invalidImageData
        }

        let boundedMaxDim = max(64, maxDimension)
        let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any]
        let origWidth = (properties?[kCGImagePropertyPixelWidth] as? Int) ?? 0
        let origHeight = (properties?[kCGImagePropertyPixelHeight] as? Int) ?? 0
        let frameCount = CGImageSourceGetCount(source)

        // Preserve animated GIFs directly if within the upload size limit; reject oversized
        // animated GIFs instead of silently flattening them to a static JPEG.
        if sourceType == UTType.gif.identifier && frameCount > 1 {
            if data.count <= maxBytes {
                return MumboCompressedImage(
                    data: data,
                    mimeType: "image/gif",
                    filename: normalizedFilename(filename, ext: "gif"),
                    width: max(1, origWidth),
                    height: max(1, origHeight)
                )
            }
            throw MumboImageCompressionError.exceedsSizeLimit(
                maxBytes: maxBytes,
                actualBytes: data.count
            )
        }

        let thumbOptions: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: boundedMaxDim,
            kCGImageSourceShouldCacheImmediately: true
        ]
        guard let cgImage = CGImageSourceCreateThumbnailAtIndex(source, 0, thumbOptions as CFDictionary) else {
            throw MumboImageCompressionError.invalidImageData
        }

        let clampedQuality = min(0.95, max(0.35, quality))
        var candidateQuality = clampedQuality
        var encoded: Data?

        // Iteratively step down JPEG quality if an image still exceeds maxBytes.
        while true {
            let output = NSMutableData()
            guard let destination = CGImageDestinationCreateWithData(
                output as CFMutableData,
                UTType.jpeg.identifier as CFString,
                1,
                nil
            ) else {
                throw MumboImageCompressionError.encodingFailed
            }
            let options: [CFString: Any] = [
                kCGImageDestinationLossyCompressionQuality: candidateQuality
            ]
            CGImageDestinationAddImage(destination, cgImage, options as CFDictionary)
            guard CGImageDestinationFinalize(destination) else {
                throw MumboImageCompressionError.encodingFailed
            }
            let outData = output as Data
            encoded = outData
            if outData.count <= maxBytes || candidateQuality <= 0.35 {
                break
            }
            candidateQuality = max(0.35, candidateQuality - 0.15)
        }

        guard let finalData = encoded else {
            throw MumboImageCompressionError.encodingFailed
        }
        if finalData.count > maxBytes {
            throw MumboImageCompressionError.exceedsSizeLimit(maxBytes: maxBytes, actualBytes: finalData.count)
        }

        return MumboCompressedImage(
            data: finalData,
            mimeType: "image/jpeg",
            filename: normalizedFilename(filename, ext: "jpg"),
            width: cgImage.width,
            height: cgImage.height
        )
    }

    public static func decodePlatformImage(from data: Data) -> PlatformImage? {
        #if canImport(UIKit)
        UIImage(data: data)
        #elseif canImport(AppKit)
        NSImage(data: data)
        #else
        nil
        #endif
    }

    public static func fileExtension(forMIMEType mimeType: String?) -> String {
        switch mimeType?.lowercased() {
        case "image/png": return "png"
        case "image/gif": return "gif"
        case "image/webp": return "webp"
        case "image/heic": return "heic"
        case "image/tiff": return "tiff"
        default: return "jpg"
        }
    }

    public static func sanitizedSaveFilename(
        preferredName: String,
        mimeType: String?
    ) -> String {
        normalizedFilename(
            preferredName,
            ext: fileExtension(forMIMEType: mimeType),
            stripExtension: false
        )
    }

    public static func normalizedFilename(
        _ original: String,
        ext: String,
        stripExtension: Bool = true
    ) -> String {
        let cleanedExt = ext
            .trimmingCharacters(in: CharacterSet.alphanumerics.inverted)
            .lowercased()
        let finalExt = cleanedExt.isEmpty ? "jpg" : cleanedExt

        let unified = original.replacingOccurrences(of: "\\", with: "/")
        let trimmedInput = unified.trimmingCharacters(in: .whitespacesAndNewlines)
        let lastSegment = trimmedInput
            .split(separator: "/", omittingEmptySubsequences: true)
            .last
            .map(String.init) ?? ""

        let stemCandidate: String
        if stripExtension,
           let dotIdx = lastSegment.lastIndex(of: "."),
           dotIdx > lastSegment.startIndex {
            let extPart = String(lastSegment[lastSegment.index(after: dotIdx)...])
            let isValidExt = !extPart.isEmpty
                && extPart.count <= 8
                && extPart.allSatisfy { $0.isLetter || $0.isNumber }
            if isValidExt && !lastSegment[..<dotIdx].hasSuffix(".") {
                stemCandidate = String(lastSegment[..<dotIdx])
            } else {
                stemCandidate = lastSegment
            }
        } else {
            stemCandidate = lastSegment
        }

        var sanitized = stemCandidate
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "\\", with: "_")
            .replacingOccurrences(of: "\"", with: "_")
            .replacingOccurrences(of: ":", with: "_")
            .replacingOccurrences(of: "\0", with: "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        while sanitized.contains("..") {
            sanitized = sanitized.replacingOccurrences(of: "..", with: "_")
        }
        sanitized = sanitized.trimmingCharacters(
            in: CharacterSet(charactersIn: "._ ").union(.whitespacesAndNewlines)
        )
        let stem = sanitized.isEmpty ? "image" : sanitized
        return "\(stem).\(finalExt)"
    }
}

// MARK: - Pending Attachment Upload Queue (Offline-Testable)

public struct PendingAttachmentQueueItem: Identifiable, Equatable {
    public enum Status: Equatable {
        case compressing
        case uploading
        case uploaded(MumboAttachment)
        case failed(String)

        public var isInFlight: Bool {
            switch self {
            case .compressing, .uploading:
                return true
            case .uploaded, .failed:
                return false
            }
        }

        public var isUploaded: Bool {
            if case .uploaded = self { return true }
            return false
        }

        public var isFailed: Bool {
            if case .failed = self { return true }
            return false
        }

        public var uploadedAttachment: MumboAttachment? {
            if case let .uploaded(attachment) = self { return attachment }
            return nil
        }

        public var failureMessage: String? {
            if case let .failed(message) = self { return message }
            return nil
        }
    }

    public let localID: UUID
    public let channelID: String
    public var filename: String
    public var status: Status
    public var preview: PlatformImage?
    public var sourceData: Data?

    public var id: UUID { localID }

    public init(
        localID: UUID = UUID(),
        channelID: String,
        filename: String,
        status: Status = .compressing,
        preview: PlatformImage? = nil,
        sourceData: Data? = nil
    ) {
        self.localID = localID
        self.channelID = channelID
        self.filename = filename
        self.status = status
        self.preview = preview
        self.sourceData = sourceData
    }
}

public struct MumboPendingAttachmentQueue: Equatable {
    public let maxItems: Int
    public private(set) var items: [PendingAttachmentQueueItem] = []

    public init(maxItems: Int = MumboAttachmentUploadLimits.maxAttachmentsPerMessage) {
        self.maxItems = max(1, maxItems)
    }

    public var remainingCapacity: Int {
        max(0, maxItems - items.count)
    }

    public var isFull: Bool {
        remainingCapacity == 0
    }

    public var hasInFlightUploads: Bool {
        items.contains { $0.status.isInFlight }
    }

    public var readyAttachments: [MumboAttachment] {
        items.compactMap { $0.status.uploadedAttachment }
    }

    public var readyAttachmentIDs: [String] {
        readyAttachments.map(\.id)
    }

    public var failedItems: [PendingAttachmentQueueItem] {
        items.filter { $0.status.isFailed }
    }

    /// Blocks submission while any item is still compressing or uploading.
    public func canSubmit(
        trimmedDraft: String,
        isJoined: Bool,
        isSending: Bool
    ) -> Bool {
        guard isJoined, !isSending, !hasInFlightUploads else { return false }
        return !trimmedDraft.isEmpty || !readyAttachmentIDs.isEmpty
    }

    @discardableResult
    public mutating func enqueue(
        channelID: String,
        filename: String,
        sourceData: Data,
        preview: PlatformImage? = nil,
        localID: UUID = UUID()
    ) -> PendingAttachmentQueueItem? {
        guard items.count < maxItems else { return nil }
        let item = PendingAttachmentQueueItem(
            localID: localID,
            channelID: channelID,
            filename: filename,
            status: .compressing,
            preview: preview,
            sourceData: sourceData
        )
        items.append(item)
        return item
    }

    @discardableResult
    public mutating func markUploading(
        localID: UUID,
        channelID: String? = nil,
        filename: String? = nil,
        preview: PlatformImage? = nil
    ) -> Bool {
        guard let idx = index(for: localID, channelID: channelID) else { return false }
        items[idx].status = .uploading
        if let filename { items[idx].filename = filename }
        if let preview { items[idx].preview = preview }
        return true
    }

    /// Marks an item as uploaded and clears `sourceData` to bound peak memory usage.
    @discardableResult
    public mutating func markUploaded(
        localID: UUID,
        channelID: String? = nil,
        attachment: MumboAttachment,
        preview: PlatformImage? = nil
    ) -> Bool {
        guard let idx = index(for: localID, channelID: channelID) else { return false }
        items[idx].status = .uploaded(attachment)
        items[idx].sourceData = nil
        if let preview { items[idx].preview = preview }
        return true
    }

    /// Marks an item as failed while retaining `sourceData` for independent retry.
    @discardableResult
    public mutating func markFailed(
        localID: UUID,
        channelID: String? = nil,
        errorMessage: String
    ) -> Bool {
        guard let idx = index(for: localID, channelID: channelID) else { return false }
        items[idx].status = .failed(errorMessage)
        return true
    }

    /// Transitions a failed item with retained `sourceData` back to `.compressing`.
    @discardableResult
    public mutating func beginRetry(
        localID: UUID,
        channelID: String? = nil
    ) -> PendingAttachmentQueueItem? {
        guard let idx = index(for: localID, channelID: channelID),
              case .failed = items[idx].status,
              items[idx].sourceData != nil else {
            return nil
        }
        items[idx].status = .compressing
        return items[idx]
    }

    /// Removes an item from the queue and drops its `sourceData` reference.
    @discardableResult
    public mutating func remove(localID: UUID) -> PendingAttachmentQueueItem? {
        guard let idx = items.firstIndex(where: { $0.localID == localID }) else { return nil }
        var removed = items.remove(at: idx)
        removed.sourceData = nil
        return removed
    }

    /// Drops items belonging to any channel other than `channelID`, returning their IDs for task cancellation.
    @discardableResult
    public mutating func scopeToChannel(_ channelID: String) -> [UUID] {
        var removedIDs: [UUID] = []
        items.removeAll { item in
            if item.channelID != channelID {
                removedIDs.append(item.localID)
                return true
            }
            return false
        }
        return removedIDs
    }

    /// Removes only `.uploaded` items for message submission and returns them for optional rollback.
    @discardableResult
    public mutating func takeReadyItems() -> [PendingAttachmentQueueItem] {
        var taken: [PendingAttachmentQueueItem] = []
        items.removeAll { item in
            if item.status.isUploaded {
                taken.append(item)
                return true
            }
            return false
        }
        return taken
    }

    /// Restores previously taken uploaded items (e.g., after a failed send) up to `maxItems`.
    public mutating func restoreItems(_ restored: [PendingAttachmentQueueItem]) {
        for var item in restored {
            guard items.count < maxItems else { break }
            guard !items.contains(where: { $0.localID == item.localID }) else { continue }
            if item.status.isUploaded {
                item.sourceData = nil
            }
            items.append(item)
        }
    }

    @discardableResult
    public mutating func clearAll() -> [UUID] {
        let ids = items.map(\.localID)
        items.removeAll()
        return ids
    }

    public func item(for localID: UUID) -> PendingAttachmentQueueItem? {
        items.first { $0.localID == localID }
    }

    public func items(for channelID: String) -> [PendingAttachmentQueueItem] {
        items.filter { $0.channelID == channelID }
    }

    private func index(for localID: UUID, channelID: String?) -> Int? {
        guard let idx = items.firstIndex(where: { $0.localID == localID }) else { return nil }
        if let channelID, items[idx].channelID != channelID {
            return nil
        }
        return idx
    }
}

// MARK: - Restricted Markdown Message Body (Zero WKWebView / Zero Raw HTML)

/// Renders chat message text natively using `AttributedString` via `MumboRestrictedMarkdown`.
/// Supports safe auto-links (`http`, `https`, `mailto`, `mumbo`) while leaving raw HTML
/// tags as literal escaped text and rejecting dangerous URL schemes.
public struct RestrictedMessageBodyView: View {
    public let text: String
    public let isMarkdown: Bool

    public init(text: String, isMarkdown: Bool = true) {
        self.text = text
        self.isMarkdown = isMarkdown
    }

    public var body: some View {
        if isMarkdown {
            let blocks = MumboRestrictedMarkdown.parse(text, detectAutoLinks: true)
            VStack(alignment: .leading, spacing: 4) {
                ForEach(Array(blocks.enumerated()), id: \.offset) { _, block in
                    switch block {
                    case let .heading(level, runs):
                        Text(RestrictedMarkdownView.attributedString(from: runs))
                            .font(level == 1 ? .headline : .subheadline.weight(.semibold))
                            .textSelection(.enabled)
                    case let .bullet(runs):
                        HStack(alignment: .firstTextBaseline, spacing: 6) {
                            Text("•")
                                .foregroundStyle(.secondary)
                            Text(RestrictedMarkdownView.attributedString(from: runs))
                                .font(.body)
                                .textSelection(.enabled)
                        }
                    case let .quote(runs):
                        HStack(spacing: 6) {
                            RoundedRectangle(cornerRadius: 1.5)
                                .fill(Color.accentColor.opacity(0.6))
                                .frame(width: 2.5)
                            Text(RestrictedMarkdownView.attributedString(from: runs))
                                .font(.callout)
                                .foregroundStyle(.secondary)
                                .textSelection(.enabled)
                        }
                    case let .paragraph(runs):
                        Text(RestrictedMarkdownView.attributedString(from: runs))
                            .font(.body)
                            .textSelection(.enabled)
                    }
                }
            }
        } else {
            let runs = MumboRestrictedMarkdown.expandAutoLinks(in: [.text(text)])
            Text(RestrictedMarkdownView.attributedString(from: runs))
                .font(.body)
                .textSelection(.enabled)
        }
    }
}

// MARK: - Attachment Thumbnail Card

public struct ImageAttachmentCardView: View {
    public let attachmentID: String
    public let loadData: (String, MumboAttachmentVariant) async throws -> Data
    public let onTap: () -> Void

    @State private var image: PlatformImage?
    @State private var isLoading: Bool = false
    @State private var didFail: Bool = false

    public init(
        attachmentID: String,
        loadData: @escaping (String, MumboAttachmentVariant) async throws -> Data,
        onTap: @escaping () -> Void
    ) {
        self.attachmentID = attachmentID
        self.loadData = loadData
        self.onTap = onTap
    }

    public var body: some View {
        Button(action: onTap) {
            ZStack {
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .fill(Color.systemGray5)
                    .frame(width: 220, height: 150)

                if let image {
                    Image(platformImage: image)
                        .resizable()
                        .scaledToFill()
                        .frame(width: 220, height: 150)
                        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                } else if didFail {
                    VStack(spacing: 6) {
                        Image(systemName: "photo.badge.exclamationmark")
                            .font(.title3)
                            .foregroundStyle(.secondary)
                        Text("Failed to load")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                } else {
                    ProgressView()
                        .controlSize(.small)
                }
            }
            .overlay(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .strokeBorder(Color.primary.opacity(0.10), lineWidth: 1)
            )
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Image attachment")
        .accessibilityHint("Double-tap to open full-screen gallery")
        .task(id: attachmentID) {
            await loadThumbnail()
        }
    }

    private func loadThumbnail() async {
        guard !isLoading else { return }
        isLoading = true
        didFail = false
        defer { isLoading = false }
        do {
            let data = try await loadData(attachmentID, .thumb)
            if let decoded = MumboImageCompressor.decodePlatformImage(from: data) {
                image = decoded
            } else {
                didFail = true
            }
        } catch {
            didFail = true
        }
    }
}

// MARK: - Full-Screen Zoom / Swipe Gallery

public struct MumboGalleryPresentation: Identifiable, Equatable {
    public let id = UUID()
    public let attachmentIDs: [String]
    public let initialIndex: Int

    public init(attachmentIDs: [String], initialIndex: Int) {
        self.attachmentIDs = attachmentIDs
        self.initialIndex = max(0, min(initialIndex, max(0, attachmentIDs.count - 1)))
    }
}

public struct FullScreenImageGalleryView: View {
    public let attachmentIDs: [String]
    public let metadataByID: [String: MumboAttachment]
    public let loadData: (String, MumboAttachmentVariant) async throws -> Data
    public let onCleanup: () -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var currentIndex: Int
    @State private var loadedImages: [String: PlatformImage] = [:]
    @State private var loadedData: [String: Data] = [:]
    @State private var failedIDs: Set<String> = []
    @State private var scale: CGFloat = 1.0
    @State private var lastScale: CGFloat = 1.0
    @State private var offset: CGSize = .zero
    @State private var lastOffset: CGSize = .zero
    @State private var dismissDragY: CGFloat = 0
    @State private var actionFeedback: String?
    @State private var feedbackTask: Task<Void, Never>?

    public static let minZoomScale: CGFloat = 1.0
    public static let maxZoomScale: CGFloat = 4.0
    public static let zoomStep: CGFloat = 0.5

    public init(
        attachmentIDs: [String],
        initialIndex: Int = 0,
        metadataByID: [String: MumboAttachment] = [:],
        loadData: @escaping (String, MumboAttachmentVariant) async throws -> Data,
        onCleanup: @escaping () -> Void = {}
    ) {
        self.attachmentIDs = attachmentIDs
        self._currentIndex = State(initialValue: max(0, min(initialIndex, max(0, attachmentIDs.count - 1))))
        self.metadataByID = metadataByID
        self.loadData = loadData
        self.onCleanup = onCleanup
    }

    public var body: some View {
        ZStack {
            Color.black
                .opacity(max(0.35, 1.0 - abs(dismissDragY) / 360.0))
                .ignoresSafeArea()

            VStack(spacing: 0) {
                topBar
                Spacer(minLength: 0)
                galleryStage
                    .offset(y: dismissDragY)
                Spacer(minLength: 0)
                bottomBar
            }
        }
        #if os(macOS)
        .frame(minWidth: 680, minHeight: 500)
        #endif
        .onKeyPress(.leftArrow) {
            stepImage(-1)
            return .handled
        }
        .onKeyPress(.rightArrow) {
            stepImage(1)
            return .handled
        }
        .onKeyPress(.escape) {
            closeGallery()
            return .handled
        }
        .task(id: currentAttachmentID) {
            if let id = currentAttachmentID {
                await loadFullImage(id: id)
            }
        }
        .onDisappear {
            onCleanup()
        }
    }

    private var currentAttachmentID: String? {
        guard attachmentIDs.indices.contains(currentIndex) else { return nil }
        return attachmentIDs[currentIndex]
    }

    private var topBar: some View {
        HStack(spacing: 10) {
            Text(attachmentIDs.isEmpty ? "Gallery" : "\(currentIndex + 1) / \(attachmentIDs.count)")
                .font(.subheadline.weight(.semibold).monospacedDigit())
                .foregroundStyle(.white.opacity(0.9))
                .padding(.horizontal, 12)
                .padding(.vertical, 6)
                .background(.white.opacity(0.14), in: Capsule())

            if let actionFeedback {
                Text(actionFeedback)
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 5)
                    .background(.white.opacity(0.20), in: Capsule())
                    .transition(.opacity)
            }

            Spacer()

            if let id = currentAttachmentID, let image = loadedImages[id], let rawData = loadedData[id] {
                let filename = defaultSaveFilename(for: id)
                HStack(spacing: 6) {
                    Button {
                        copyCurrentImage(id: id)
                    } label: {
                        Image(systemName: "doc.on.doc")
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(.white)
                            .frame(width: 32, height: 32)
                            .background(.white.opacity(0.16), in: Circle())
                    }
                    .buttonStyle(.plain)
                    .help("Copy image")
                    .accessibilityLabel("Copy image")

                    #if os(macOS)
                    Button {
                        saveCurrentImage(id: id)
                    } label: {
                        Image(systemName: "square.and.arrow.down")
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(.white)
                            .frame(width: 32, height: 32)
                            .background(.white.opacity(0.16), in: Circle())
                    }
                    .buttonStyle(.plain)
                    .help("Save image")
                    .accessibilityLabel("Save image")
                    #endif

                    ShareLink(
                        item: GalleryShareItem(
                            data: rawData,
                            filename: filename,
                            contentType: contentType(for: id)
                        ),
                        preview: SharePreview(filename, image: Image(platformImage: image))
                    ) {
                        Image(systemName: "square.and.arrow.up")
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(.white)
                            .frame(width: 32, height: 32)
                            .background(.white.opacity(0.16), in: Circle())
                    }
                    .buttonStyle(.plain)
                    .help("Share image")
                    .accessibilityLabel("Share image")
                }
            }

            Button {
                closeGallery()
            } label: {
                Image(systemName: "xmark")
                    .font(.body.weight(.semibold))
                    .foregroundStyle(.white)
                    .frame(width: 32, height: 32)
                    .background(.white.opacity(0.16), in: Circle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Close gallery")
        }
        .padding(16)
    }

    @ViewBuilder
    private var galleryStage: some View {
        if let id = currentAttachmentID {
            ZStack {
                if let image = loadedImages[id] {
                    Image(platformImage: image)
                        .resizable()
                        .scaledToFit()
                        .scaleEffect(scale)
                        .offset(offset)
                        .gesture(zoomAndPanGesture)
                        .onTapGesture(count: 2) {
                            withAnimation(.spring(response: 0.28, dampingFraction: 0.8)) {
                                if scale > 1.05 {
                                    scale = 1.0
                                    lastScale = 1.0
                                    offset = .zero
                                    lastOffset = .zero
                                } else {
                                    scale = 2.0
                                    lastScale = 2.0
                                }
                            }
                        }
                } else if failedIDs.contains(id) {
                    VStack(spacing: 10) {
                        Image(systemName: "exclamationmark.triangle")
                            .font(.largeTitle)
                            .foregroundStyle(.white.opacity(0.7))
                        Text("Unable to load full-resolution image")
                            .font(.callout)
                            .foregroundStyle(.white.opacity(0.8))
                        Button("Retry") {
                            Task { await loadFullImage(id: id) }
                        }
                        .buttonStyle(.borderedProminent)
                    }
                } else {
                    ProgressView()
                        .tint(.white)
                        .controlSize(.large)
                }

                if attachmentIDs.count > 1 {
                    HStack {
                        Button {
                            stepImage(-1)
                        } label: {
                            Image(systemName: "chevron.left")
                                .font(.title3.weight(.semibold))
                                .foregroundStyle(.white)
                                .frame(width: 40, height: 40)
                                .background(.black.opacity(0.45), in: Circle())
                        }
                        .buttonStyle(.plain)
                        .disabled(currentIndex == 0)
                        .opacity(currentIndex == 0 ? 0.25 : 0.9)
                        .accessibilityLabel("Previous image")

                        Spacer()

                        Button {
                            stepImage(1)
                        } label: {
                            Image(systemName: "chevron.right")
                                .font(.title3.weight(.semibold))
                                .foregroundStyle(.white)
                                .frame(width: 40, height: 40)
                                .background(.black.opacity(0.45), in: Circle())
                        }
                        .buttonStyle(.plain)
                        .disabled(currentIndex >= attachmentIDs.count - 1)
                        .opacity(currentIndex >= attachmentIDs.count - 1 ? 0.25 : 0.9)
                        .accessibilityLabel("Next image")
                    }
                    .padding(.horizontal, 16)
                }
            }
            .padding(.horizontal, 12)
        }
    }

    private var zoomAndPanGesture: some Gesture {
        let magnify = MagnificationGesture()
            .onChanged { value in
                scale = min(4.0, max(1.0, lastScale * value))
            }
            .onEnded { _ in
                lastScale = scale
                if scale <= 1.01 {
                    withAnimation(.spring(response: 0.25, dampingFraction: 0.85)) {
                        scale = 1.0
                        lastScale = 1.0
                        offset = .zero
                        lastOffset = .zero
                    }
                }
            }

        let drag = DragGesture()
            .onChanged { value in
                if scale > 1.05 {
                    offset = CGSize(
                        width: lastOffset.width + value.translation.width,
                        height: lastOffset.height + value.translation.height
                    )
                } else if abs(value.translation.height) > abs(value.translation.width) && value.translation.height > 0 {
                    dismissDragY = value.translation.height
                }
            }
            .onEnded { value in
                if scale > 1.05 {
                    lastOffset = offset
                } else if value.translation.height > 120 {
                    closeGallery()
                } else if abs(value.translation.width) > 60 && abs(value.translation.width) > abs(value.translation.height) {
                    stepImage(value.translation.width < 0 ? 1 : -1)
                    withAnimation(.spring(response: 0.25, dampingFraction: 0.85)) {
                        dismissDragY = 0
                    }
                } else {
                    withAnimation(.spring(response: 0.25, dampingFraction: 0.85)) {
                        dismissDragY = 0
                    }
                }
            }

        return magnify.simultaneously(with: drag)
    }

    private var bottomBar: some View {
        HStack(spacing: 12) {
            if let id = currentAttachmentID, let meta = metadataByID[id] {
                Text("\(meta.width) × \(meta.height)")
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.white.opacity(0.8))
                Text("·")
                    .foregroundStyle(.white.opacity(0.4))
                Text(ByteCountFormatter.string(fromByteCount: meta.sizeBytes, countStyle: .file))
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.white.opacity(0.8))
            }
            Spacer()

            if let id = currentAttachmentID, loadedImages[id] != nil {
                zoomControls
            }

            Spacer()

            Text("Double-tap to zoom · Esc to close")
                .font(.caption2)
                .foregroundStyle(.white.opacity(0.55))
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
    }

    private var zoomControls: some View {
        HStack(spacing: 4) {
            Button {
                adjustZoom(by: -Self.zoomStep)
            } label: {
                Image(systemName: "minus")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.white)
                    .frame(width: 26, height: 26)
            }
            .buttonStyle(.plain)
            .disabled(scale <= Self.minZoomScale + 0.001)
            .opacity(scale <= Self.minZoomScale + 0.001 ? 0.35 : 1.0)
            .help("Zoom out")
            .accessibilityLabel("Zoom out")

            Button {
                resetZoom()
            } label: {
                Text("\(Int((scale * 100).rounded()))%")
                    .font(.caption.weight(.semibold).monospacedDigit())
                    .foregroundStyle(.white)
                    .frame(minWidth: 46, minHeight: 26)
            }
            .buttonStyle(.plain)
            .help("Reset zoom to 100%")
            .accessibilityLabel("Reset zoom to 100 percent")

            Button {
                adjustZoom(by: Self.zoomStep)
            } label: {
                Image(systemName: "plus")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.white)
                    .frame(width: 26, height: 26)
            }
            .buttonStyle(.plain)
            .disabled(scale >= Self.maxZoomScale - 0.001)
            .opacity(scale >= Self.maxZoomScale - 0.001 ? 0.35 : 1.0)
            .help("Zoom in")
            .accessibilityLabel("Zoom in")
        }
        .padding(.horizontal, 6)
        .padding(.vertical, 2)
        .background(.white.opacity(0.14), in: Capsule())
    }

    private func adjustZoom(by delta: CGFloat) {
        let clamped = min(Self.maxZoomScale, max(Self.minZoomScale, scale + delta))
        withAnimation(.spring(response: 0.25, dampingFraction: 0.85)) {
            scale = clamped
            lastScale = clamped
            if clamped <= Self.minZoomScale + 0.01 {
                offset = .zero
                lastOffset = .zero
            }
        }
    }

    private func resetZoom() {
        withAnimation(.spring(response: 0.25, dampingFraction: 0.85)) {
            scale = Self.minZoomScale
            lastScale = Self.minZoomScale
            offset = .zero
            lastOffset = .zero
        }
    }

    private func defaultSaveFilename(for id: String) -> String {
        let mime = metadataByID[id]?.mimeType
        return MumboImageCompressor.sanitizedSaveFilename(
            preferredName: "mumbo-\(id)",
            mimeType: mime
        )
    }

    private func contentType(for id: String) -> UTType {
        switch metadataByID[id]?.mimeType.lowercased() {
        case "image/png": return .png
        case "image/gif": return .gif
        case "image/webp": return .webP
        case "image/heic": return .heic
        case "image/tiff": return .tiff
        default: return .jpeg
        }
    }

    private func copyCurrentImage(id: String) {
        guard let image = loadedImages[id] else { return }
        #if canImport(AppKit)
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.writeObjects([image])
        if let raw = loadedData[id] {
            switch metadataByID[id]?.mimeType.lowercased() {
            case "image/png":
                pb.setData(raw, forType: .png)
            case "image/tiff":
                pb.setData(raw, forType: .tiff)
            default:
                break
            }
        }
        showFeedback("Copied image")
        #elseif canImport(UIKit)
        UIPasteboard.general.image = image
        showFeedback("Copied image")
        #endif
    }

    #if os(macOS)
    private func saveCurrentImage(id: String) {
        guard let data = loadedData[id] else { return }
        let panel = NSSavePanel()
        panel.canCreateDirectories = true
        panel.nameFieldStringValue = defaultSaveFilename(for: id)
        panel.allowedContentTypes = [contentType(for: id)]
        panel.begin { response in
            guard response == .OK, let url = panel.url else { return }
            do {
                try data.write(to: url, options: [.atomic])
                Task { @MainActor in
                    showFeedback("Saved image")
                }
            } catch {
                Task { @MainActor in
                    showFeedback("Save failed")
                }
            }
        }
    }
    #endif

    private func showFeedback(_ message: String) {
        feedbackTask?.cancel()
        withAnimation(.easeInOut(duration: 0.15)) {
            actionFeedback = message
        }
        feedbackTask = Task { @MainActor in
            try? await Task.sleep(for: .seconds(1.8))
            guard !Task.isCancelled else { return }
            withAnimation(.easeInOut(duration: 0.2)) {
                actionFeedback = nil
            }
        }
    }

    private func stepImage(_ delta: Int) {
        let next = currentIndex + delta
        guard attachmentIDs.indices.contains(next) else { return }
        withAnimation(.easeInOut(duration: 0.2)) {
            currentIndex = next
            scale = Self.minZoomScale
            lastScale = Self.minZoomScale
            offset = .zero
            lastOffset = .zero
            dismissDragY = 0
        }
    }

    private func closeGallery() {
        feedbackTask?.cancel()
        onCleanup()
        dismiss()
    }

    private func loadFullImage(id: String) async {
        guard loadedImages[id] == nil else { return }
        failedIDs.remove(id)
        do {
            let data = try await loadData(id, .original)
            if let img = MumboImageCompressor.decodePlatformImage(from: data) {
                loadedImages[id] = img
                loadedData[id] = data
            } else {
                failedIDs.insert(id)
            }
        } catch {
            failedIDs.insert(id)
        }
    }
}

private struct GalleryShareItem: Transferable {
    let data: Data
    let filename: String
    let contentType: UTType

    static var transferRepresentation: some TransferRepresentation {
        DataRepresentation(exportedContentType: .image) { item in
            item.data
        }
        .suggestedFileName { item in
            MumboImageCompressor.normalizedFilename(
                item.filename,
                ext: item.contentType.preferredFilenameExtension ?? "jpg"
            )
        }
    }
}
