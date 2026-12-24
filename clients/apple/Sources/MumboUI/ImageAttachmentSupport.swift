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
            let maxMB = String(format: "%.1f", Double(maxBytes) / 1_048_576.0)
            let actualMB = String(format: "%.1f", Double(actualBytes) / 1_048_576.0)
            return "Image is too large (\(actualMB) MB; max \(maxMB) MB)."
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

        // Preserve animated GIFs directly if within the upload size limit.
        if sourceType == UTType.gif.identifier && frameCount > 1 && data.count <= maxBytes {
            return MumboCompressedImage(
                data: data,
                mimeType: "image/gif",
                filename: normalizedFilename(filename, ext: "gif"),
                width: max(1, origWidth),
                height: max(1, origHeight)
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
        for _ in 0..<4 {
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
            if outData.count <= maxBytes {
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

    private static func normalizedFilename(_ original: String, ext: String) -> String {
        let base = URL(fileURLWithPath: original).deletingPathExtension().lastPathComponent
        let sanitized = base
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "\"", with: "_")
            .replacingOccurrences(of: "/", with: "_")
        let stem = sanitized.isEmpty ? "image" : sanitized
        return "\(stem).\(ext)"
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
    @State private var failedIDs: Set<String> = []
    @State private var scale: CGFloat = 1.0
    @State private var lastScale: CGFloat = 1.0
    @State private var offset: CGSize = .zero
    @State private var lastOffset: CGSize = .zero
    @State private var dismissDragY: CGFloat = 0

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
        HStack {
            Text(attachmentIDs.isEmpty ? "Gallery" : "\(currentIndex + 1) / \(attachmentIDs.count)")
                .font(.subheadline.weight(.semibold).monospacedDigit())
                .foregroundStyle(.white.opacity(0.9))
                .padding(.horizontal, 12)
                .padding(.vertical, 6)
                .background(.white.opacity(0.14), in: Capsule())

            Spacer()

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
            Text("Double-tap to zoom · Esc to close")
                .font(.caption2)
                .foregroundStyle(.white.opacity(0.55))
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
    }

    private func stepImage(_ delta: Int) {
        let next = currentIndex + delta
        guard attachmentIDs.indices.contains(next) else { return }
        withAnimation(.easeInOut(duration: 0.2)) {
            currentIndex = next
            scale = 1.0
            lastScale = 1.0
            offset = .zero
            lastOffset = .zero
            dismissDragY = 0
        }
    }

    private func closeGallery() {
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
            } else {
                failedIDs.insert(id)
            }
        } catch {
            failedIDs.insert(id)
        }
    }
}
