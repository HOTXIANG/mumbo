import CoreImage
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
#if os(iOS)
import QuickLook
#endif

// MARK: - Off-Main-Thread Image Compression (Zero New Dependencies)

public struct MumboCompressedImage: Equatable, Sendable {
    public let data: Data
    public let mimeType: String
    public let filename: String
    public let width: Int
    public let height: Int
    public let isHDR: Bool
    public let hdrFormat: String?

    public init(
        data: Data,
        mimeType: String,
        filename: String,
        width: Int,
        height: Int,
        isHDR: Bool = false,
        hdrFormat: String? = nil
    ) {
        self.data = data
        self.mimeType = mimeType
        self.filename = filename
        self.width = width
        self.height = height
        self.isHDR = isHDR
        self.hdrFormat = hdrFormat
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
    /// Compresses and downscales an image strictly off the main thread using `ImageIO` / `CoreImage`.
    /// Normalizes EXIF orientation, strips EXIF/GPS/IPTC/TIFF metadata to minimize privacy leaks,
    /// and optionally preserves embedded HDR Gain Map + Display P3 color space in exported JPEGs.
    public static func compressOffMainThread(
        data: Data,
        filename: String = "image.jpg",
        maxDimension: Int = MumboAttachmentUploadLimits.maxImageDimension,
        maxBytes: Int = MumboAttachmentUploadLimits.maxUploadBytes,
        quality: Double = MumboAttachmentUploadLimits.defaultJPEGQuality,
        preserveHDRGainMap: Bool = true
    ) async throws -> MumboCompressedImage {
        try await Task.detached(priority: .userInitiated) {
            try compressSync(
                data: data,
                filename: filename,
                maxDimension: maxDimension,
                maxBytes: maxBytes,
                quality: quality,
                preserveHDRGainMap: preserveHDRGainMap
            )
        }.value
    }

    public static func compressSync(
        data: Data,
        filename: String = "image.jpg",
        maxDimension: Int = MumboAttachmentUploadLimits.maxImageDimension,
        maxBytes: Int = MumboAttachmentUploadLimits.maxUploadBytes,
        quality: Double = MumboAttachmentUploadLimits.defaultJPEGQuality,
        preserveHDRGainMap: Bool = true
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

        let clampedQuality = min(0.95, max(0.35, quality))

        // Attempt metadata-scrubbed HDR Gain-Map JPEG export when an embedded gain map exists.
        if preserveHDRGainMap,
           let hdrResult = try compressHDRGainMapJPEG(
               data: data,
               source: source,
               filename: filename,
               maxDimension: boundedMaxDim,
               maxBytes: maxBytes,
               initialQuality: clampedQuality
           ) {
            return hdrResult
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

    private static func compressHDRGainMapJPEG(
        data: Data,
        source: CGImageSource,
        filename: String,
        maxDimension: Int,
        maxBytes: Int,
        initialQuality: Double
    ) throws -> MumboCompressedImage? {
        let hasAppleGainMap = CGImageSourceCopyAuxiliaryDataInfoAtIndex(
            source,
            0,
            kCGImageAuxiliaryDataTypeHDRGainMap
        ) != nil
        var hasISOGainMap = false
        if #available(macOS 15.0, iOS 18.0, *) {
            hasISOGainMap = CGImageSourceCopyAuxiliaryDataInfoAtIndex(
                source,
                0,
                kCGImageAuxiliaryDataTypeISOGainMap
            ) != nil
        }
        guard hasAppleGainMap || hasISOGainMap else {
            return nil
        }

        guard let primaryRaw = CIImage(data: data, options: [.applyOrientationProperty: true]),
              primaryRaw.extent.width > 0,
              primaryRaw.extent.height > 0 else {
            return nil
        }

        let gainMapCI: CIImage?
        if hasAppleGainMap {
            gainMapCI = CIImage(data: data, options: [.auxiliaryHDRGainMap: true, .applyOrientationProperty: true])
        } else if #available(macOS 15.0, iOS 18.0, *) {
            gainMapCI = CIImage(data: data, options: [.auxiliaryHDRGainMap: true, .applyOrientationProperty: true])
        } else {
            gainMapCI = nil
        }

        guard let rawGainMap = gainMapCI,
              rawGainMap.extent.width > 0,
              rawGainMap.extent.height > 0 else {
            return nil
        }

        // Normalize origin to (0, 0) and downscale both primary SDR image and gain map proportionally.
        let primaryNorm = primaryRaw.transformed(
            by: CGAffineTransform(translationX: -primaryRaw.extent.origin.x, y: -primaryRaw.extent.origin.y)
        )
        let gainNorm = rawGainMap.transformed(
            by: CGAffineTransform(translationX: -rawGainMap.extent.origin.x, y: -rawGainMap.extent.origin.y)
        )

        let maxSide = max(primaryNorm.extent.width, primaryNorm.extent.height)
        let scale = maxSide > CGFloat(maxDimension) ? CGFloat(maxDimension) / maxSide : 1.0
        let targetW = max(1, Int((primaryNorm.extent.width * scale).rounded()))
        let targetH = max(1, Int((primaryNorm.extent.height * scale).rounded()))
        let sx = CGFloat(targetW) / primaryNorm.extent.width
        let sy = CGFloat(targetH) / primaryNorm.extent.height

        let scaledPrimary = (scale < 1.0
            ? primaryNorm.transformed(by: CGAffineTransform(scaleX: sx, y: sy))
            : primaryNorm
        ).cropped(to: CGRect(x: 0, y: 0, width: targetW, height: targetH))

        let gainScaleX = CGFloat(targetW) / max(1, gainNorm.extent.width) * (gainNorm.extent.width / primaryNorm.extent.width)
        let gainScaleY = CGFloat(targetH) / max(1, gainNorm.extent.height) * (gainNorm.extent.height / primaryNorm.extent.height)
        let gainTargetW = max(1, Int((gainNorm.extent.width * (scale < 1.0 ? sx : 1.0)).rounded()))
        let gainTargetH = max(1, Int((gainNorm.extent.height * (scale < 1.0 ? sy : 1.0)).rounded()))
        let scaledGainMap = (scale < 1.0
            ? gainNorm.transformed(by: CGAffineTransform(scaleX: gainScaleX, y: gainScaleY))
            : gainNorm
        ).cropped(to: CGRect(x: 0, y: 0, width: gainTargetW, height: gainTargetH))

        // Scrub ALL EXIF/GPS/IPTC/TIFF/MakerNote/XMP dictionaries from the primary CIImage.
        // Preserve the auxiliary gain map's headroom metadata (do NOT call settingProperties([:])
        // on the gain map itself, or CoreImage silently drops the gain map on encode).
        let cleanPrimary = scaledPrimary.settingProperties([:])

        let p3ColorSpace = CGColorSpace(name: CGColorSpace.displayP3) ?? CGColorSpaceCreateDeviceRGB()
        let context = CIContext(options: [.cacheIntermediates: false])
        let qualityOptionKey = CIImageRepresentationOption(
            rawValue: kCGImageDestinationLossyCompressionQuality as String
        )

        var scaledExpandedHDR: CIImage?
        if #available(macOS 15.0, iOS 18.0, *),
           let expanded = CIImage(data: data, options: [.expandToHDR: true, .applyOrientationProperty: true]),
           expanded.extent.width > 0, expanded.extent.height > 0 {
            let norm = expanded.transformed(
                by: CGAffineTransform(translationX: -expanded.extent.origin.x, y: -expanded.extent.origin.y)
            )
            scaledExpandedHDR = (scale < 1.0
                ? norm.transformed(by: CGAffineTransform(scaleX: sx, y: sy))
                : norm
            ).cropped(to: CGRect(x: 0, y: 0, width: targetW, height: targetH))
                .settingProperties([:])
        }

        var candidateQuality = initialQuality
        var encoded: Data?
        while true {
            var options: [CIImageRepresentationOption: Any] = [
                qualityOptionKey: candidateQuality
            ]
            if #available(macOS 15.0, iOS 18.0, *), let scaledExpandedHDR, hasISOGainMap {
                options[.hdrImage] = scaledExpandedHDR
            } else {
                options[.hdrGainMapImage] = scaledGainMap
            }
            guard let outData = context.jpegRepresentation(
                of: cleanPrimary,
                colorSpace: p3ColorSpace,
                options: options
            ) else {
                return nil
            }
            encoded = outData
            if outData.count <= maxBytes || candidateQuality <= 0.35 {
                break
            }
            candidateQuality = max(0.35, candidateQuality - 0.15)
        }

        guard let rawHDRData = encoded else {
            return nil
        }

        // Verify metadata scrub: if any privacy-sensitive dictionary leaked through CoreImage,
        // strip it cleanly via ImageIO copy with kCGImageDestinationPreserveGainMap while
        // explicitly nulling EXIF/GPS/IPTC/TIFF/MakerApple keys.
        let finalData = scrubPrivacyMetadataPreservingGainMap(from: rawHDRData) ?? rawHDRData

        if finalData.count > maxBytes {
            throw MumboImageCompressionError.exceedsSizeLimit(maxBytes: maxBytes, actualBytes: finalData.count)
        }

        return MumboCompressedImage(
            data: finalData,
            mimeType: "image/jpeg",
            filename: normalizedFilename(filename, ext: "jpg"),
            width: targetW,
            height: targetH,
            isHDR: true,
            hdrFormat: "gain_map_jpeg"
        )
    }

    /// Ensures output JPEG contains zero `{GPS}`, `{Exif}`, `{IPTC}`, `{TIFF}`, or `{MakerApple}`
    /// dictionaries while keeping the embedded HDR Gain Map intact.
    private static func scrubPrivacyMetadataPreservingGainMap(from jpegData: Data) -> Data? {
        guard let src = CGImageSourceCreateWithData(jpegData as CFData, nil) else {
            return nil
        }
        let props = (CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any]) ?? [:]
        let sensitiveKeys: [CFString] = [
            kCGImagePropertyGPSDictionary,
            kCGImagePropertyExifDictionary,
            kCGImagePropertyIPTCDictionary,
            kCGImagePropertyTIFFDictionary,
            kCGImagePropertyMakerAppleDictionary
        ]
        let hasSensitive = sensitiveKeys.contains { props[$0] != nil }
        guard hasSensitive else {
            return jpegData
        }
        let out = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(
            out as CFMutableData,
            UTType.jpeg.identifier as CFString,
            1,
            nil
        ) else {
            return nil
        }
        let options: [CFString: Any] = [
            kCGImageDestinationPreserveGainMap: true,
            kCGImagePropertyGPSDictionary: kCFNull as Any,
            kCGImagePropertyExifDictionary: kCFNull as Any,
            kCGImagePropertyIPTCDictionary: kCFNull as Any,
            kCGImagePropertyTIFFDictionary: kCFNull as Any,
            kCGImagePropertyMakerAppleDictionary: kCFNull as Any
        ]
        CGImageDestinationAddImageFromSource(dest, src, 0, options as CFDictionary)
        guard CGImageDestinationFinalize(dest) else {
            return nil
        }
        return out as Data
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

    /// Decodes a crisp point-for-point Retina image sized to `ceil(logicalSize × displayScale)`
    /// via `MumboImageIODecoder` (`CGImageSourceCreateThumbnailAtIndex`) with EXIF orientation applied.
    public static func decodeRetinaImage(
        from data: Data,
        logicalSize: CGSize,
        displayScale: CGFloat,
        mimeType: String? = nil
    ) -> PlatformImage? {
        let maxPixel = MumboRetinaDecodeTarget.maxPixelDimension(
            logicalSize: logicalSize,
            displayScale: displayScale
        )
        return MumboImageIODecoder.decodeThumbnail(
            from: data,
            maxPixelSize: maxPixel,
            displayScale: displayScale,
            mimeType: mimeType
        )
    }

    public static func fileExtension(forMIMEType mimeType: String?) -> String {
        switch mimeType?.lowercased() {
        case "image/png": return "png"
        case "image/gif": return "gif"
        case "image/webp": return "webp"
        case "image/heic": return "heic"
        case "image/tiff": return "tiff"
        case "video/quicktime": return "mov"
        case "video/mp4": return "mp4"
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

// MARK: - Aspect-Ratio Fitting (Zero Cropping / Zero Distortion)

public enum MumboImageAspectSizer {
    public static let defaultMaxWidth: CGFloat = 280
    public static let defaultMaxHeight: CGFloat = 240
    public static let minTapDimension: CGFloat = 44
    public static let fallbackWidth: CGFloat = 200
    public static let fallbackHeight: CGFloat = 150
    public static let pendingMaxWidth: CGFloat = 84
    public static let pendingMaxHeight: CGFloat = 58
    public static let pendingMinDimension: CGFloat = 44

    /// Computes an aspect-ratio-preserving size bounded by `maxWidth × maxHeight`.
    /// Never upscales smaller images past 1× unless `allowUpscale` is `true`, and
    /// guards strictly against zero, negative, NaN, or infinite inputs.
    public static func fittedSize(
        width: CGFloat,
        height: CGFloat,
        maxWidth: CGFloat = defaultMaxWidth,
        maxHeight: CGFloat = defaultMaxHeight,
        allowUpscale: Bool = false
    ) -> CGSize {
        let safeMaxW = (maxWidth.isFinite && maxWidth > 0) ? maxWidth : defaultMaxWidth
        let safeMaxH = (maxHeight.isFinite && maxHeight > 0) ? maxHeight : defaultMaxHeight

        guard width.isFinite, height.isFinite, width > 0, height > 0 else {
            return CGSize(
                width: min(fallbackWidth, safeMaxW),
                height: min(fallbackHeight, safeMaxH)
            )
        }

        let rawScale = min(safeMaxW / width, safeMaxH / height)
        guard rawScale.isFinite, rawScale > 0 else {
            return CGSize(
                width: min(fallbackWidth, safeMaxW),
                height: min(fallbackHeight, safeMaxH)
            )
        }

        let scale = allowUpscale ? rawScale : min(rawScale, 1.0)
        return CGSize(width: width * scale, height: height * scale)
    }

    /// Computes a tappable container size around an aspect-fitted image.
    /// Extreme panoramics or tall strips keep a minimum hit target dimension while
    /// the rendered image inside uses `.scaledToFit()` so zero cropping or distortion occurs.
    public static func cardSize(
        width: CGFloat,
        height: CGFloat,
        maxWidth: CGFloat = defaultMaxWidth,
        maxHeight: CGFloat = defaultMaxHeight,
        minTapDimension: CGFloat = minTapDimension
    ) -> CGSize {
        let fitted = fittedSize(
            width: width,
            height: height,
            maxWidth: maxWidth,
            maxHeight: maxHeight
        )
        let safeMaxW = (maxWidth.isFinite && maxWidth > 0) ? maxWidth : defaultMaxWidth
        let safeMaxH = (maxHeight.isFinite && maxHeight > 0) ? maxHeight : defaultMaxHeight
        let safeMin = (minTapDimension.isFinite && minTapDimension > 0) ? minTapDimension : 0
        return CGSize(
            width: min(safeMaxW, max(fitted.width, safeMin)),
            height: min(safeMaxH, max(fitted.height, safeMin))
        )
    }

    /// Resolves reliable pixel dimensions from a decoded platform image.
    public static func pixelSize(of image: PlatformImage) -> CGSize? {
        #if canImport(UIKit)
        if let cg = image.cgImage, cg.width > 0, cg.height > 0 {
            return CGSize(width: cg.width, height: cg.height)
        }
        let w = image.size.width * image.scale
        let h = image.size.height * image.scale
        guard w.isFinite, h.isFinite, w > 0, h > 0 else { return nil }
        return CGSize(width: w, height: h)
        #elseif canImport(AppKit)
        if let rep = image.representations.first(where: { $0.pixelsWide > 0 && $0.pixelsHigh > 0 }) {
            return CGSize(width: rep.pixelsWide, height: rep.pixelsHigh)
        }
        let w = image.size.width
        let h = image.size.height
        guard w.isFinite, h.isFinite, w > 0, h > 0 else { return nil }
        return CGSize(width: w, height: h)
        #else
        return nil
        #endif
    }

    /// Returns the best known source dimensions from attachment metadata or decoded image.
    public static func resolvedSourceSize(
        metadata: MumboAttachment?,
        decodedImage: PlatformImage?
    ) -> CGSize? {
        if let meta = metadata, meta.width > 0, meta.height > 0 {
            return CGSize(width: meta.width, height: meta.height)
        }
        if let decodedImage {
            return pixelSize(of: decodedImage)
        }
        return nil
    }
}

// MARK: - Scoped Temporary Preview File Exporter (0600, Traversal-Safe)

public enum MumboPreviewExportError: Error, LocalizedError, Equatable, Sendable {
    case emptyData
    case directoryCreationFailed(String)
    case fileWriteFailed(String)
    case pathTraversalRejected

    public var errorDescription: String? {
        switch self {
        case .emptyData:
            return "Image data is empty."
        case let .directoryCreationFailed(reason):
            return "Could not create preview directory: \(reason)"
        case let .fileWriteFailed(reason):
            return "Could not export preview image: \(reason)"
        case .pathTraversalRejected:
            return "Unsafe preview filename rejected."
        }
    }
}

/// Safely exports downloaded attachment images to an isolated `0700` temporary directory
/// with `0600` file permissions, strict filename sanitization, MIME-matched extensions,
/// and deterministic cleanup for native macOS Preview / iOS QuickLook presentation.
public final class MumboPreviewFileExporter: @unchecked Sendable {
    public static let maxStemLength = 80
    public static let directoryPrefix = "mumbo-preview-"
    /// Process-scoped exporter used for macOS Preview (`NSWorkspace.shared.open`) so files
    /// remain readable after a `MessagesView` disappears or switches channels, and are cleaned
    /// up on app termination (with stale-directory sweep on next launch).
    @available(*, deprecated, message: "Use a panel-scoped MumboPreviewFileExporter(cleanupOnDeinit: true) instead.")
    public static let shared = MumboPreviewFileExporter(
        registerTerminationObserver: true,
        cleanupOnDeinit: false
    )

    private let lock = NSLock()
    private let baseDirectory: URL
    private let subdirectoryName: String
    private let cleanupOnDeinit: Bool
    private var didSweepStaleDirectories = false
    private var directoryURL: URL?
    private var exportedURLs: [URL] = []
    private var filenameCounter: [String: Int] = [:]
    private var terminationObserver: NSObjectProtocol?

    public init(
        baseDirectory: URL? = nil,
        registerTerminationObserver: Bool = true,
        cleanupOnDeinit: Bool = true
    ) {
        self.baseDirectory = (baseDirectory ?? FileManager.default.temporaryDirectory)
            .standardizedFileURL
        self.subdirectoryName = "\(Self.directoryPrefix)\(UUID().uuidString.lowercased())"
        self.cleanupOnDeinit = cleanupOnDeinit

        if registerTerminationObserver {
            #if os(macOS)
            self.terminationObserver = NotificationCenter.default.addObserver(
                forName: NSApplication.willTerminateNotification,
                object: nil,
                queue: nil
            ) { [weak self] _ in
                self?.cleanup()
            }
            #elseif os(iOS)
            self.terminationObserver = NotificationCenter.default.addObserver(
                forName: UIApplication.willTerminateNotification,
                object: nil,
                queue: nil
            ) { [weak self] _ in
                self?.cleanup()
            }
            #endif
        }
    }

    deinit {
        if let observer = terminationObserver {
            NotificationCenter.default.removeObserver(observer)
        }
        if cleanupOnDeinit {
            cleanup()
        }
    }

    /// Returns the currently active scoped export directory URL, if created.
    public var currentDirectoryURL: URL? {
        lock.lock()
        defer { lock.unlock() }
        return directoryURL
    }

    /// Returns a snapshot of exported file URLs tracked for cleanup.
    public var trackedFileURLs: [URL] {
        lock.lock()
        defer { lock.unlock() }
        return exportedURLs
    }

    /// Sanitizes an untrusted filename + MIME type into a safe single-component filename
    /// capped at `maxStemLength` characters with a MIME-matched extension.
    public static func sanitizedFilename(
        preferredName: String,
        mimeType: String?
    ) -> String {
        let base = MumboImageCompressor.sanitizedSaveFilename(
            preferredName: preferredName,
            mimeType: mimeType
        )
        let ext = MumboImageCompressor.fileExtension(forMIMEType: mimeType)
        let stemPart: String
        if let dotIdx = base.lastIndex(of: ".") {
            stemPart = String(base[..<dotIdx])
        } else {
            stemPart = base
        }

        // Restrict stem to safe ASCII filesystem characters ([A-Za-z0-9_-]).
        var safeChars = String()
        safeChars.reserveCapacity(min(stemPart.count, maxStemLength))
        for scalar in stemPart.unicodeScalars {
            let v = scalar.value
            let isASCIIAlphaNum = (v >= 0x30 && v <= 0x39)
                || (v >= 0x41 && v <= 0x5A)
                || (v >= 0x61 && v <= 0x7A)
            if isASCIIAlphaNum || v == 0x2D || v == 0x5F {
                safeChars.append(Character(scalar))
            } else {
                safeChars.append("_")
            }
            if safeChars.count >= maxStemLength {
                break
            }
        }
        while safeChars.contains("__") {
            safeChars = safeChars.replacingOccurrences(of: "__", with: "_")
        }
        let trimmedStem = safeChars.trimmingCharacters(in: CharacterSet(charactersIn: "._- "))
        let finalStem = trimmedStem.isEmpty ? "image" : trimmedStem
        return "\(finalStem).\(ext)"
    }

    /// Verifies that `candidateURL` resolves strictly inside `directoryURL`.
    public static func isURLInsideDirectory(_ candidateURL: URL, directory directoryURL: URL) -> Bool {
        let dirPath = directoryURL.resolvingSymlinksInPath().standardizedFileURL.path
        let candidatePath = candidateURL.resolvingSymlinksInPath().standardizedFileURL.path
        let prefix = dirPath.hasSuffix("/") ? dirPath : dirPath + "/"
        return candidatePath.hasPrefix(prefix)
    }

    /// Writes `data` to a scoped `0600` file inside the `0700` temporary preview directory.
    @discardableResult
    public func exportPreviewData(
        _ data: Data,
        preferredName: String,
        mimeType: String?
    ) throws -> URL {
        guard !data.isEmpty else {
            throw MumboPreviewExportError.emptyData
        }

        lock.lock()
        defer { lock.unlock() }

        let dir = try ensureDirectoryLocked()
        let baseFilename = Self.sanitizedFilename(preferredName: preferredName, mimeType: mimeType)
        let uniqueFilename = deduplicatedFilenameLocked(baseFilename)
        let fileURL = dir.appendingPathComponent(uniqueFilename, isDirectory: false).standardizedFileURL

        guard Self.isURLInsideDirectory(fileURL, directory: dir) else {
            throw MumboPreviewExportError.pathTraversalRejected
        }

        let fm = FileManager.default
        if fm.fileExists(atPath: fileURL.path) {
            try? fm.removeItem(at: fileURL)
        }
        let created = fm.createFile(
            atPath: fileURL.path,
            contents: data,
            attributes: [.posixPermissions: NSNumber(value: 0o600)]
        )
        guard created else {
            throw MumboPreviewExportError.fileWriteFailed(uniqueFilename)
        }
        try fm.setAttributes(
            [.posixPermissions: NSNumber(value: 0o600)],
            ofItemAtPath: fileURL.path
        )

        exportedURLs.append(fileURL)
        return fileURL
    }

    /// Removes all exported preview files and the scoped temporary directory. Safe to call repeatedly.
    public func cleanup() {
        lock.lock()
        let urlsToRemove = exportedURLs
        let dirToRemove = directoryURL
        exportedURLs.removeAll()
        filenameCounter.removeAll()
        directoryURL = nil
        lock.unlock()

        let fm = FileManager.default
        for url in urlsToRemove {
            try? fm.removeItem(at: url)
        }
        if let dirToRemove {
            try? fm.removeItem(at: dirToRemove)
        }
    }

    /// Best-effort cleanup for abandoned `mumbo-preview-*` temp directories left behind
    /// by a prior abnormal termination (never deletes the current active directory).
    public func sweepStaleDirectories(olderThan maxAgeSeconds: TimeInterval = 3600) {
        let fm = FileManager.default
        let cutoff = Date().addingTimeInterval(-max(0, maxAgeSeconds))
        let activeName = subdirectoryName
        guard let entries = try? fm.contentsOfDirectory(
            at: baseDirectory,
            includingPropertiesForKeys: [.isDirectoryKey, .contentModificationDateKey],
            options: [.skipsHiddenFiles]
        ) else {
            return
        }
        for entry in entries {
            let name = entry.lastPathComponent
            guard name.hasPrefix(Self.directoryPrefix), name != activeName else { continue }
            guard let values = try? entry.resourceValues(forKeys: [.isDirectoryKey, .contentModificationDateKey]),
                  values.isDirectory == true,
                  let modified = values.contentModificationDate,
                  modified < cutoff else {
                continue
            }
            try? fm.removeItem(at: entry)
        }
    }

    private func ensureDirectoryLocked() throws -> URL {
        let fm = FileManager.default
        if !didSweepStaleDirectories {
            didSweepStaleDirectories = true
            sweepStaleDirectories()
        }
        if let existing = directoryURL, fm.fileExists(atPath: existing.path) {
            return existing
        }
        let dir = baseDirectory.appendingPathComponent(subdirectoryName, isDirectory: true).standardizedFileURL
        do {
            try fm.createDirectory(
                at: dir,
                withIntermediateDirectories: true,
                attributes: [.posixPermissions: NSNumber(value: 0o700)]
            )
            try fm.setAttributes(
                [.posixPermissions: NSNumber(value: 0o700)],
                ofItemAtPath: dir.path
            )
        } catch {
            throw MumboPreviewExportError.directoryCreationFailed(error.localizedDescription)
        }
        directoryURL = dir
        return dir
    }

    private func deduplicatedFilenameLocked(_ filename: String) -> String {
        let count = (filenameCounter[filename] ?? 0) + 1
        filenameCounter[filename] = count
        if count == 1 {
            return filename
        }
        if let dotIdx = filename.lastIndex(of: ".") {
            let stem = String(filename[..<dotIdx])
            let ext = String(filename[dotIdx...])
            return "\(stem)-\(count)\(ext)"
        }
        return "\(filename)-\(count)"
    }
}

#if os(macOS)
/// Opens an exported preview image in macOS Preview / default system image viewer.
@available(*, deprecated, message: "Use NativeQuickLookPresenter (in-app QLPreviewPanel) instead.")
@discardableResult
public func openImageInSystemPreview(_ fileURL: URL) -> Bool {
    NSWorkspace.shared.open(fileURL)
}
#endif

#if os(iOS)
public struct MumboQuickLookPresentation: Identifiable, Equatable {
    public let id = UUID()
    public let fileURLs: [URL]
    public let initialIndex: Int

    public init(fileURLs: [URL], initialIndex: Int = 0) {
        self.fileURLs = fileURLs
        self.initialIndex = max(0, min(initialIndex, max(0, fileURLs.count - 1)))
    }
}

public struct QuickLookPreviewSheet: UIViewControllerRepresentable {
    public let fileURLs: [URL]
    public let initialIndex: Int
    public let onDismiss: () -> Void

    public init(
        fileURLs: [URL],
        initialIndex: Int = 0,
        onDismiss: @escaping () -> Void = {}
    ) {
        self.fileURLs = fileURLs
        self.initialIndex = max(0, min(initialIndex, max(0, fileURLs.count - 1)))
        self.onDismiss = onDismiss
    }

    public func makeCoordinator() -> Coordinator {
        Coordinator(fileURLs: fileURLs, onDismiss: onDismiss)
    }

    public func makeUIViewController(context: Context) -> UINavigationController {
        let controller = QLPreviewController()
        controller.dataSource = context.coordinator
        controller.delegate = context.coordinator
        if fileURLs.indices.contains(initialIndex) {
            controller.currentPreviewItemIndex = initialIndex
        }
        let nav = UINavigationController(rootViewController: controller)
        return nav
    }

    public func updateUIViewController(_ uiViewController: UINavigationController, context: Context) {
        let urlsChanged = context.coordinator.fileURLs != fileURLs
        context.coordinator.fileURLs = fileURLs
        context.coordinator.onDismiss = onDismiss
        if urlsChanged, let preview = uiViewController.viewControllers.first as? QLPreviewController {
            preview.reloadData()
            if fileURLs.indices.contains(initialIndex) {
                preview.currentPreviewItemIndex = initialIndex
            }
        }
    }

    public final class Coordinator: NSObject, QLPreviewControllerDataSource, QLPreviewControllerDelegate {
        var fileURLs: [URL]
        var onDismiss: () -> Void

        init(fileURLs: [URL], onDismiss: @escaping () -> Void) {
            self.fileURLs = fileURLs
            self.onDismiss = onDismiss
        }

        public func numberOfPreviewItems(in controller: QLPreviewController) -> Int {
            fileURLs.count
        }

        public func previewController(_ controller: QLPreviewController, previewItemAt index: Int) -> QLPreviewItem {
            fileURLs[index] as NSURL
        }

        public func previewControllerDidDismiss(_ controller: QLPreviewController) {
            onDismiss()
        }
    }
}
#endif

// MARK: - Restricted Markdown Message Body (Zero WKWebView / Zero Raw HTML)

/// Bounded LRU cache for parsed restricted-Markdown and mention-styled `AttributedString`
/// blocks so scrolling past unchanged chat bubbles skips regex/mention re-parsing.
@MainActor
public final class MumboRestrictedMessageBodyCache {
    public static let defaultMaxEntries = 256
    public static let shared = MumboRestrictedMessageBodyCache()

    public struct CacheKey: Hashable, Sendable {
        public let text: String
        public let isMarkdown: Bool
        public let isOutgoing: Bool
        public let isDarkScheme: Bool
        public let mentionIdentities: [String]
        public let mentionAll: Bool
        public let localIdentity: String?
        public let mentionDisplayNames: [String: String]
        public let isDirectMessage: Bool
        public let allDisplayLabel: String

        public init(
            text: String,
            isMarkdown: Bool,
            isOutgoing: Bool,
            isDarkScheme: Bool,
            mentionIdentities: [String],
            mentionAll: Bool,
            localIdentity: String?,
            mentionDisplayNames: [String: String],
            isDirectMessage: Bool,
            allDisplayLabel: String
        ) {
            self.text = text
            self.isMarkdown = isMarkdown
            self.isOutgoing = isOutgoing
            self.isDarkScheme = isDarkScheme
            self.mentionIdentities = mentionIdentities
            self.mentionAll = mentionAll
            self.localIdentity = localIdentity
            self.mentionDisplayNames = mentionDisplayNames
            self.isDirectMessage = isDirectMessage
            self.allDisplayLabel = allDisplayLabel
        }
    }

    public enum CachedBlock: Equatable {
        case heading(level: Int, attributed: AttributedString)
        case bullet(attributed: AttributedString)
        case quote(attributed: AttributedString)
        case paragraph(attributed: AttributedString)
    }

    private var cache: MumboBoundedLRUCache<CacheKey, [CachedBlock]>
    private var memoryWarningObserver: NSObjectProtocol?

    public var capacity: Int { cache.capacity }
    public var count: Int { cache.count }
    public var hits: Int { cache.hits }
    public var misses: Int { cache.misses }
    public var evictions: Int { cache.evictions }

    public init(maxEntries: Int = MumboRestrictedMessageBodyCache.defaultMaxEntries) {
        self.cache = MumboBoundedLRUCache(capacity: maxEntries)
        #if os(iOS)
        self.memoryWarningObserver = NotificationCenter.default.addObserver(
            forName: UIApplication.didReceiveMemoryWarningNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                self?.handleMemoryWarning()
            }
        }
        #endif
    }

    deinit {
        if let memoryWarningObserver {
            NotificationCenter.default.removeObserver(memoryWarningObserver)
        }
    }

    public func blocks(
        for key: CacheKey,
        colorScheme: ColorScheme,
        builder: () -> [CachedBlock]
    ) -> [CachedBlock] {
        if let cached = cache.value(for: key) {
            return cached
        }
        let built = builder()
        cache.setValue(built, for: key)
        return built
    }

    public func handleMemoryWarning() {
        cache.removeAll()
    }

    public func clearAll() {
        cache.removeAll()
    }
}

/// Renders chat message text natively using `AttributedString` via `MumboRestrictedMarkdown`.
/// Supports safe auto-links (`http`, `https`, `mailto`, `mumbo`) while leaving raw HTML
/// tags as literal escaped text and rejecting dangerous URL schemes.
public struct RestrictedMessageBodyView: View {
    public static let mentionLinkScheme = "mumbo-mention"

    public let text: String
    public let isMarkdown: Bool
    public let isOutgoing: Bool
    public let horizontalPadding: CGFloat
    public let verticalPadding: CGFloat
    public let maxWidth: CGFloat?
    public let mentionIdentities: [String]
    public let mentionAll: Bool
    public let localIdentity: String?
    public let mentionDisplayNames: [String: String]
    public let isDirectMessage: Bool
    public let onTapMention: ((String) -> Void)?

    @Environment(\.colorScheme) private var colorScheme

    public init(
        text: String,
        isMarkdown: Bool = true,
        isOutgoing: Bool = false,
        horizontalPadding: CGFloat = 0,
        verticalPadding: CGFloat = 0,
        maxWidth: CGFloat? = nil,
        mentionIdentities: [String] = [],
        mentionAll: Bool = false,
        localIdentity: String? = nil,
        mentionDisplayNames: [String: String] = [:],
        isDirectMessage: Bool = false,
        onTapMention: ((String) -> Void)? = nil
    ) {
        self.text = text
        self.isMarkdown = isMarkdown
        self.isOutgoing = isOutgoing
        self.horizontalPadding = horizontalPadding
        self.verticalPadding = verticalPadding
        self.maxWidth = maxWidth
        self.mentionIdentities = mentionIdentities
        self.mentionAll = mentionAll
        self.localIdentity = localIdentity
        self.mentionDisplayNames = mentionDisplayNames
        self.isDirectMessage = isDirectMessage
        self.onTapMention = onTapMention
    }

    /// Builds a styled `AttributedString` with high-contrast legible links and inline code
    /// on outgoing tinted bubbles while preserving clear accent-tinted underlined links on
    /// incoming bubbles.
    public static func attributedString(
        from runs: [MumboRestrictedMarkdown.InlineRun],
        isOutgoing: Bool = false
    ) -> AttributedString {
        var result = RestrictedMarkdownView.attributedString(from: runs)
        for run in result.runs {
            if run.link != nil {
                result[run.range].foregroundColor = isOutgoing ? Color.white : Color.accentColor
                result[run.range].underlineStyle = Text.LineStyle.single
            }
            if isOutgoing && run.backgroundColor != nil {
                result[run.range].backgroundColor = Color.white.opacity(0.22)
                result[run.range].foregroundColor = Color.white
            }
        }
        return result
    }

    /// Builds a styled `AttributedString` overlaying interactive `@user` and `@all` mention pills
    /// onto restricted-Markdown inline runs without disturbing existing auto-links or code styling.
    public static func attributedStringWithMentions(
        from runs: [MumboRestrictedMarkdown.InlineRun],
        isOutgoing: Bool = false,
        colorScheme: ColorScheme = .light,
        mentionIdentities: [String] = [],
        mentionAll: Bool = false,
        localIdentity: String? = nil,
        mentionDisplayNames: [String: String] = [:],
        isDirectMessage: Bool = false,
        allDisplayLabel: String? = nil
    ) -> AttributedString {
        guard !mentionIdentities.isEmpty || (mentionAll && !isDirectMessage) else {
            return attributedString(from: runs, isOutgoing: isOutgoing)
        }
        var combined = AttributedString()
        for run in runs {
            switch run {
            case let .text(content):
                let segments = MumboMentionParser.segments(
                    for: content,
                    mentionIdentities: mentionIdentities,
                    mentionAll: mentionAll,
                    localIdentity: localIdentity,
                    candidateNamesByID: mentionDisplayNames,
                    isDirectMessage: isDirectMessage,
                    allDisplayLabel: allDisplayLabel
                )
                for segment in segments {
                    switch segment {
                    case let .text(plain):
                        combined.append(attributedString(from: [.text(plain)], isOutgoing: isOutgoing))
                    case let .mentionAll(label):
                        var pill = AttributedString(" \(label) ")
                        pill.font = .body.weight(.semibold)
                        pill.foregroundColor = MumboMentionPalette.selfPillForeground(for: colorScheme, isOutgoing: isOutgoing)
                        pill.backgroundColor = MumboMentionPalette.selfPillBackground(for: colorScheme, isOutgoing: isOutgoing)
                        combined.append(pill)
                    case let .mentionUser(identity, label, isSelf):
                        var pill = AttributedString(" \(label) ")
                        pill.font = .body.weight(.semibold)
                        if isSelf {
                            pill.foregroundColor = MumboMentionPalette.selfPillForeground(for: colorScheme, isOutgoing: isOutgoing)
                            pill.backgroundColor = MumboMentionPalette.selfPillBackground(for: colorScheme, isOutgoing: isOutgoing)
                        } else {
                            pill.foregroundColor = MumboMentionPalette.userPillForeground(for: colorScheme, isOutgoing: isOutgoing)
                            pill.backgroundColor = MumboMentionPalette.userPillBackground(for: colorScheme, isOutgoing: isOutgoing)
                        }
                        if let encodedID = identity.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed),
                           let url = URL(string: "\(mentionLinkScheme)://user/\(encodedID)") {
                            pill.link = url
                        }
                        combined.append(pill)
                    }
                }
            default:
                combined.append(attributedString(from: [run], isOutgoing: isOutgoing))
            }
        }
        return combined
    }

    /// Safely extracts the target identity from an internal `mumbo-mention://user/<id>` link.
    public static func mentionIdentity(from url: URL) -> String? {
        guard url.scheme == mentionLinkScheme, url.host == "user" else { return nil }
        let raw = url.path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        let decoded = raw.removingPercentEncoding ?? raw
        return MumboMentionParser.sanitizeIdentity(decoded)
    }

    private func styledText(for runs: [MumboRestrictedMarkdown.InlineRun]) -> AttributedString {
        Self.attributedStringWithMentions(
            from: runs,
            isOutgoing: isOutgoing,
            colorScheme: colorScheme,
            mentionIdentities: mentionIdentities,
            mentionAll: mentionAll,
            localIdentity: localIdentity,
            mentionDisplayNames: mentionDisplayNames,
            isDirectMessage: isDirectMessage,
            allDisplayLabel: MumboMentionUIStyle.localizedAllTokenLabel
        )
    }

    public var body: some View {
        #if os(macOS)
        MacSelectableLinkTextView(
            text: text,
            isMarkdown: isMarkdown,
            isOutgoing: isOutgoing,
            horizontalPadding: horizontalPadding,
            verticalPadding: verticalPadding,
            maxWidth: maxWidth,
            mentionIdentities: mentionIdentities,
            mentionAll: mentionAll,
            localIdentity: localIdentity,
            mentionDisplayNames: mentionDisplayNames,
            isDirectMessage: isDirectMessage,
            onTapMention: onTapMention
        )
        #else
        let cacheKey = MumboRestrictedMessageBodyCache.CacheKey(
            text: text,
            isMarkdown: isMarkdown,
            isOutgoing: isOutgoing,
            isDarkScheme: colorScheme == .dark,
            mentionIdentities: mentionIdentities,
            mentionAll: mentionAll,
            localIdentity: localIdentity,
            mentionDisplayNames: mentionDisplayNames,
            isDirectMessage: isDirectMessage,
            allDisplayLabel: MumboMentionUIStyle.localizedAllTokenLabel
        )
        let cachedBlocks = MumboRestrictedMessageBodyCache.shared.blocks(
            for: cacheKey,
            colorScheme: colorScheme
        ) {
            if isMarkdown {
                return MumboRestrictedMarkdown.parse(text, detectAutoLinks: true).map { block in
                    switch block {
                    case let .heading(level, runs):
                        return .heading(level: level, attributed: styledText(for: runs))
                    case let .bullet(runs):
                        return .bullet(attributed: styledText(for: runs))
                    case let .quote(runs):
                        return .quote(attributed: styledText(for: runs))
                    case let .paragraph(runs):
                        return .paragraph(attributed: styledText(for: runs))
                    }
                }
            } else {
                let runs = MumboRestrictedMarkdown.expandAutoLinks(in: [.text(text)])
                return [.paragraph(attributed: styledText(for: runs))]
            }
        }
        Group {
            if isMarkdown {
                VStack(alignment: .leading, spacing: 4) {
                    ForEach(Array(cachedBlocks.enumerated()), id: \.offset) { _, block in
                        switch block {
                        case let .heading(level, attributed):
                            Text(attributed)
                                .font(level == 1 ? .headline : .subheadline.weight(.semibold))
                                .foregroundStyle(isOutgoing ? Color.white : Color.primary)
                                .tint(isOutgoing ? Color.white : Color.accentColor)
                                .textSelection(.enabled)
                        case let .bullet(attributed):
                            HStack(alignment: .firstTextBaseline, spacing: 6) {
                                Text("•")
                                    .foregroundStyle(isOutgoing ? Color.white.opacity(0.8) : Color.secondary)
                                Text(attributed)
                                    .font(.body)
                                    .foregroundStyle(isOutgoing ? Color.white : Color.primary)
                                    .tint(isOutgoing ? Color.white : Color.accentColor)
                                    .textSelection(.enabled)
                            }
                        case let .quote(attributed):
                            HStack(spacing: 6) {
                                RoundedRectangle(cornerRadius: 1.5)
                                    .fill(isOutgoing ? Color.white.opacity(0.7) : Color.accentColor.opacity(0.6))
                                    .frame(width: 2.5)
                                Text(attributed)
                                    .font(.callout)
                                    .foregroundStyle(isOutgoing ? Color.white.opacity(0.88) : Color.secondary)
                                    .tint(isOutgoing ? Color.white : Color.accentColor)
                                    .textSelection(.enabled)
                            }
                        case let .paragraph(attributed):
                            Text(attributed)
                                .font(.body)
                                .foregroundStyle(isOutgoing ? Color.white : Color.primary)
                                .tint(isOutgoing ? Color.white : Color.accentColor)
                                .textSelection(.enabled)
                        }
                    }
                }
            } else if case let .paragraph(attributed)? = cachedBlocks.first {
                Text(attributed)
                    .font(.body)
                    .foregroundStyle(isOutgoing ? Color.white : Color.primary)
                    .tint(isOutgoing ? Color.white : Color.accentColor)
                    .textSelection(.enabled)
            }
        }
        .padding(.horizontal, horizontalPadding)
        .padding(.vertical, verticalPadding)
        .environment(\.openURL, OpenURLAction { url in
            if let mentionID = Self.mentionIdentity(from: url) {
                onTapMention?(mentionID)
                return .handled
            }
            return .systemAction
        })
        #endif
    }
}

#if os(macOS)
/// Native AppKit `NSTextView` renderer providing true system hyperlinks with
/// pointing-hand hover cursors, click-to-open browser routing, and crisp text selection.
private struct MacSelectableLinkTextView: NSViewRepresentable {
    let text: String
    let isMarkdown: Bool
    let isOutgoing: Bool
    let horizontalPadding: CGFloat
    let verticalPadding: CGFloat
    let maxWidth: CGFloat?
    let mentionIdentities: [String]
    let mentionAll: Bool
    let localIdentity: String?
    let mentionDisplayNames: [String: String]
    let isDirectMessage: Bool
    let onTapMention: ((String) -> Void)?

    @Environment(\.colorScheme) private var colorScheme

    func makeCoordinator() -> Coordinator {
        Coordinator()
    }

    func makeNSView(context: Context) -> LinkCursorNSTextView {
        let textView = LinkCursorNSTextView(frame: .zero)
        textView.delegate = context.coordinator
        context.coordinator.onTapMention = onTapMention
        textView.isEditable = false
        textView.isSelectable = true
        textView.isRichText = false
        textView.drawsBackground = false
        textView.backgroundColor = .clear
        textView.textContainerInset = NSSize(width: horizontalPadding, height: verticalPadding)
        textView.isVerticallyResizable = true
        textView.isHorizontallyResizable = false
        textView.isAutomaticLinkDetectionEnabled = false
        textView.isAutomaticDataDetectionEnabled = false
        textView.isAutomaticQuoteSubstitutionEnabled = false
        textView.isAutomaticDashSubstitutionEnabled = false
        textView.usesFindBar = false
        if let container = textView.textContainer {
            container.lineFragmentPadding = 0
            container.widthTracksTextView = true
            container.heightTracksTextView = false
        }
        applyContent(to: textView, coordinator: context.coordinator)
        return textView
    }

    func updateNSView(_ nsView: LinkCursorNSTextView, context: Context) {
        context.coordinator.onTapMention = onTapMention
        let targetInset = NSSize(width: horizontalPadding, height: verticalPadding)
        if nsView.textContainerInset != targetInset {
            nsView.textContainerInset = targetInset
            nsView.window?.invalidateCursorRects(for: nsView)
        }
        applyContent(to: nsView, coordinator: context.coordinator)
    }

    func sizeThatFits(
        _ proposal: ProposedViewSize,
        nsView: LinkCursorNSTextView,
        context: Context
    ) -> CGSize? {
        let key = cacheKey
        let padW = horizontalPadding * 2
        let padH = verticalPadding * 2
        let isMinProbe = (proposal.width == 0)
        let capWidth: CGFloat
        if isMinProbe {
            capWidth = (maxWidth.flatMap { ($0.isFinite && $0 > 0) ? $0 : nil }) ?? 240
        } else {
            let proposedWidth = proposal.width.flatMap { ($0.isFinite && $0 > 0) ? $0 : nil }
            let validMaxWidth = maxWidth.flatMap { ($0.isFinite && $0 > 0) ? $0 : nil }
            if let validMaxWidth {
                capWidth = proposedWidth.map { min($0, validMaxWidth) } ?? validMaxWidth
            } else {
                capWidth = proposedWidth ?? 520
            }
        }
        return context.coordinator.measureSize(
            key: key,
            isMinProbe: isMinProbe,
            capWidth: capWidth,
            padW: padW,
            padH: padH,
            builder: { buildNSAttributedString() }
        )
    }

    private var cacheKey: ContentKey {
        ContentKey(
            text: text,
            isMarkdown: isMarkdown,
            isOutgoing: isOutgoing,
            colorScheme: colorScheme,
            mentionIdentities: mentionIdentities,
            mentionAll: mentionAll,
            localIdentity: localIdentity,
            mentionDisplayNames: mentionDisplayNames,
            isDirectMessage: isDirectMessage
        )
    }

    struct ContentKey: Equatable {
        let text: String
        let isMarkdown: Bool
        let isOutgoing: Bool
        let colorScheme: ColorScheme
        let mentionIdentities: [String]
        let mentionAll: Bool
        let localIdentity: String?
        let mentionDisplayNames: [String: String]
        let isDirectMessage: Bool
    }

    private func applyContent(to textView: LinkCursorNSTextView, coordinator: Coordinator) {
        let key = cacheKey
        guard key != coordinator.cachedKey else { return }
        textView.linkTextAttributes = [
            .cursor: NSCursor.pointingHand
        ]
        let built = coordinator.ensureAttributedString(key: key, builder: { buildNSAttributedString() })
        if let storage = textView.textStorage {
            storage.setAttributedString(built)
        }
        textView.window?.invalidateCursorRects(for: textView)
    }

    private func buildNSAttributedString() -> NSAttributedString {
        let baseFont = NSFont.preferredFont(forTextStyle: .body)
        let baseColor: NSColor = isOutgoing ? .white : .labelColor
        let hasMentions = !mentionIdentities.isEmpty || (mentionAll && !isDirectMessage)
        let result = NSMutableAttributedString()

        func appendRuns(_ runs: [MumboRestrictedMarkdown.InlineRun], font: NSFont, color: NSColor) {
            for run in runs {
                switch run {
                case let .text(value):
                    guard hasMentions else {
                        result.append(NSAttributedString(string: value, attributes: [
                            .font: font,
                            .foregroundColor: color
                        ]))
                        continue
                    }
                    let segments = MumboMentionParser.segments(
                        for: value,
                        mentionIdentities: mentionIdentities,
                        mentionAll: mentionAll,
                        localIdentity: localIdentity,
                        candidateNamesByID: mentionDisplayNames,
                        isDirectMessage: isDirectMessage,
                        allDisplayLabel: MumboMentionUIStyle.localizedAllTokenLabel
                    )
                    let pillFont = NSFont.systemFont(ofSize: font.pointSize, weight: .semibold)
                    for segment in segments {
                        switch segment {
                        case let .text(plain):
                            result.append(NSAttributedString(string: plain, attributes: [
                                .font: font,
                                .foregroundColor: color
                            ]))
                        case let .mentionAll(label):
                            result.append(NSAttributedString(string: " \(label) ", attributes: [
                                .font: pillFont,
                                .foregroundColor: NSColor(MumboMentionPalette.selfPillForeground(for: colorScheme, isOutgoing: isOutgoing)),
                                .backgroundColor: NSColor(MumboMentionPalette.selfPillBackground(for: colorScheme, isOutgoing: isOutgoing))
                            ]))
                        case let .mentionUser(identity, label, isSelf):
                            let fg = isSelf
                                ? MumboMentionPalette.selfPillForeground(for: colorScheme, isOutgoing: isOutgoing)
                                : MumboMentionPalette.userPillForeground(for: colorScheme, isOutgoing: isOutgoing)
                            let bg = isSelf
                                ? MumboMentionPalette.selfPillBackground(for: colorScheme, isOutgoing: isOutgoing)
                                : MumboMentionPalette.userPillBackground(for: colorScheme, isOutgoing: isOutgoing)
                            var attrs: [NSAttributedString.Key: Any] = [
                                .font: pillFont,
                                .foregroundColor: NSColor(fg),
                                .backgroundColor: NSColor(bg)
                            ]
                            if let encodedID = identity.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed),
                               let url = URL(string: "\(RestrictedMessageBodyView.mentionLinkScheme)://user/\(encodedID)") {
                                attrs[.link] = url
                                attrs[.cursor] = NSCursor.pointingHand
                            }
                            result.append(NSAttributedString(string: " \(label) ", attributes: attrs))
                        }
                    }
                case let .bold(value):
                    let boldFont = NSFontManager.shared.convert(font, toHaveTrait: .boldFontMask)
                    result.append(NSAttributedString(string: value, attributes: [
                        .font: boldFont,
                        .foregroundColor: color
                    ]))
                case let .italic(value):
                    let italicFont = NSFontManager.shared.convert(font, toHaveTrait: .italicFontMask)
                    result.append(NSAttributedString(string: value, attributes: [
                        .font: italicFont,
                        .foregroundColor: color
                    ]))
                case let .code(value):
                    let codeFont = NSFont.monospacedSystemFont(ofSize: max(11, font.pointSize - 0.5), weight: .regular)
                    let bg: NSColor = isOutgoing
                        ? NSColor.white.withAlphaComponent(0.22)
                        : NSColor.labelColor.withAlphaComponent(colorScheme == .light ? 0.08 : 0.14)
                    result.append(NSAttributedString(string: value, attributes: [
                        .font: codeFont,
                        .foregroundColor: isOutgoing ? NSColor.white : color,
                        .backgroundColor: bg
                    ]))
                case let .strikethrough(value):
                    result.append(NSAttributedString(string: value, attributes: [
                        .font: font,
                        .foregroundColor: color,
                        .strikethroughStyle: NSUnderlineStyle.single.rawValue
                    ]))
                case let .link(label, url):
                    result.append(NSAttributedString(string: label, attributes: [
                        .font: font,
                        .foregroundColor: isOutgoing ? NSColor.white : NSColor.controlAccentColor,
                        .underlineStyle: NSUnderlineStyle.single.rawValue,
                        .link: url,
                        .cursor: NSCursor.pointingHand
                    ]))
                }
            }
        }

        if isMarkdown {
            let blocks = MumboRestrictedMarkdown.parse(text, detectAutoLinks: true)
            for (idx, block) in blocks.enumerated() {
                if idx > 0 {
                    result.append(NSAttributedString(string: "\n", attributes: [.font: baseFont]))
                }
                switch block {
                case let .heading(level, runs):
                    let headingFont = level == 1
                        ? NSFont.preferredFont(forTextStyle: .headline)
                        : NSFont.systemFont(ofSize: NSFont.preferredFont(forTextStyle: .subheadline).pointSize, weight: .semibold)
                    appendRuns(runs, font: headingFont, color: baseColor)
                case let .bullet(runs):
                    result.append(NSAttributedString(string: "• ", attributes: [
                        .font: baseFont,
                        .foregroundColor: isOutgoing ? NSColor.white.withAlphaComponent(0.8) : NSColor.secondaryLabelColor
                    ]))
                    appendRuns(runs, font: baseFont, color: baseColor)
                case let .quote(runs):
                    let calloutFont = NSFont.preferredFont(forTextStyle: .callout)
                    let quoteColor = isOutgoing ? NSColor.white.withAlphaComponent(0.88) : NSColor.secondaryLabelColor
                    result.append(NSAttributedString(string: "│ ", attributes: [
                        .font: calloutFont,
                        .foregroundColor: isOutgoing ? NSColor.white.withAlphaComponent(0.7) : NSColor.controlAccentColor.withAlphaComponent(0.6)
                    ]))
                    appendRuns(runs, font: calloutFont, color: quoteColor)
                case let .paragraph(runs):
                    appendRuns(runs, font: baseFont, color: baseColor)
                }
            }
        } else {
            let runs = MumboRestrictedMarkdown.expandAutoLinks(in: [.text(text)])
            appendRuns(runs, font: baseFont, color: baseColor)
        }

        return result
    }

    final class LinkCursorNSTextView: NSTextView {
        override func resetCursorRects() {
            super.resetCursorRects()
            guard let textStorage, let layoutManager, let textContainer else { return }
            let origin = textContainerOrigin
            let fullRange = NSRange(location: 0, length: textStorage.length)
            textStorage.enumerateAttribute(.link, in: fullRange) { value, range, _ in
                guard value != nil else { return }
                let glyphRange = layoutManager.glyphRange(forCharacterRange: range, actualCharacterRange: nil)
                layoutManager.enumerateEnclosingRects(
                    forGlyphRange: glyphRange,
                    withinSelectedGlyphRange: NSRange(location: NSNotFound, length: 0),
                    in: textContainer
                ) { rect, _ in
                    self.addCursorRect(rect.offsetBy(dx: origin.x, dy: origin.y), cursor: .pointingHand)
                }
            }
        }
    }

    final class Coordinator: NSObject, NSTextViewDelegate {
        struct MeasureKey: Hashable {
            let isMinProbe: Bool
            let capWidthTenths: Int
            let padWTenths: Int
            let padHTenths: Int
        }

        var onTapMention: ((String) -> Void)?
        var cachedKey: ContentKey?
        private var cachedAttributed: NSAttributedString?
        private var measuredSizes: [MeasureKey: CGSize] = [:]

        func ensureAttributedString(key: ContentKey, builder: () -> NSAttributedString) -> NSAttributedString {
            if key == cachedKey, let cachedAttributed {
                return cachedAttributed
            }
            let built = builder()
            cachedKey = key
            cachedAttributed = built
            measuredSizes.removeAll(keepingCapacity: true)
            return built
        }

        func measureSize(
            key: ContentKey,
            isMinProbe: Bool,
            capWidth: CGFloat,
            padW: CGFloat,
            padH: CGFloat,
            builder: () -> NSAttributedString
        ) -> CGSize {
            let attributed = ensureAttributedString(key: key, builder: builder)
            let mKey = MeasureKey(
                isMinProbe: isMinProbe,
                capWidthTenths: Int((capWidth * 10).rounded()),
                padWTenths: Int((padW * 10).rounded()),
                padHTenths: Int((padH * 10).rounded())
            )
            if let hit = measuredSizes[mKey] {
                return hit
            }
            let innerMaxWidth = max(1, capWidth - padW)
            let rect = attributed.boundingRect(
                with: NSSize(width: innerMaxWidth, height: .greatestFiniteMagnitude),
                options: [.usesLineFragmentOrigin, .usesFontLeading]
            )
            let naturalWidth = ceil(max(1, rect.width + 2) + padW)
            let measured = CGSize(
                width: isMinProbe ? min(naturalWidth, padW + 1) : min(capWidth, naturalWidth),
                height: ceil(max(1, rect.height) + padH)
            )
            if measuredSizes.count > 12 {
                measuredSizes.removeAll(keepingCapacity: true)
            }
            measuredSizes[mKey] = measured
            return measured
        }

        func textView(_ textView: NSTextView, clickedOnLink link: Any, at charIndex: Int) -> Bool {
            let url: URL?
            if let directURL = link as? URL {
                url = directURL
            } else if let str = link as? String {
                url = URL(string: str)
            } else {
                url = nil
            }
            guard let url else { return false }
            if let mentionID = RestrictedMessageBodyView.mentionIdentity(from: url) {
                onTapMention?(mentionID)
                return true
            }
            guard let scheme = url.scheme?.lowercased(),
                  MumboRestrictedMarkdown.allowedLinkSchemes.contains(scheme) else {
                return false
            }
            NSWorkspace.shared.open(url)
            return true
        }
    }
}
#endif

// MARK: - Shared Apple-Native Original Download / Retry Badge

/// Shared Apple-native frosted glass pill indicating eager `.original` download progress
/// or a tappable Retry affordance when downloading the full-resolution image fails.
struct MumboOriginalDownloadBadge: View {
    let state: MumboOriginalDownloadState
    var isCompact: Bool = false
    let onRetry: (() -> Void)?

    var body: some View {
        switch state {
        case .downloading:
            HStack(spacing: isCompact ? 4 : 5) {
                ProgressView()
                    .controlSize(.mini)
                    .tint(.white)
                Text("Downloading…")
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(.white)
                    .lineLimit(1)
            }
            .padding(.horizontal, isCompact ? 7 : 8)
            .padding(.vertical, isCompact ? 3.5 : 4)
            .background(.ultraThinMaterial, in: Capsule())
            .background(Color.black.opacity(0.46), in: Capsule())
            .overlay(
                Capsule().strokeBorder(Color.white.opacity(0.24), lineWidth: 0.75)
            )
            .shadow(color: .black.opacity(0.24), radius: 4, y: 1)
            .accessibilityHidden(true)

        case let .failed(reason):
            Button {
                onRetry?()
            } label: {
                HStack(spacing: 4) {
                    Image(systemName: "arrow.clockwise")
                        .font(.system(size: 10, weight: .bold))
                        .foregroundStyle(.white)
                    Text("Retry")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(.white)
                        .lineLimit(1)
                }
                .padding(.horizontal, isCompact ? 7 : 9)
                .padding(.vertical, isCompact ? 3.5 : 4)
                .background(.ultraThinMaterial, in: Capsule())
                .background(Color.red.opacity(0.72), in: Capsule())
                .overlay(
                    Capsule().strokeBorder(Color.white.opacity(0.30), lineWidth: 0.75)
                )
                .shadow(color: .black.opacity(0.28), radius: 4, y: 1)
            }
            .buttonStyle(.plain)
            .help(reason)
            .accessibilityLabel("Retry download")

        case .idle, .ready, .expired:
            EmptyView()
        }
    }
}

// MARK: - Attachment Thumbnail Card (Aspect-Ratio Preserving)

public struct ImageAttachmentCardView: View {
    public let attachmentID: String
    public let metadata: MumboAttachment?
    public let maxWidth: CGFloat
    public let maxHeight: CGFloat
    public let cornerRadius: CGFloat
    public let isOpening: Bool
    public let frameStore: MumboQuickLookFrameStore?
    public let prefetchCache: AttachmentPrefetchCache?
    public let onHoverChange: ((Bool) -> Void)?
    public let loadData: (String, MumboAttachmentVariant) async throws -> Data
    public let onTap: () -> Void

    @Environment(\.displayScale) private var displayScale
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var image: PlatformImage?
    @State private var didFail: Bool = false
    @State private var originalState: MumboOriginalDownloadState = .idle

    public init(
        attachmentID: String,
        metadata: MumboAttachment? = nil,
        maxWidth: CGFloat = MumboImageAspectSizer.defaultMaxWidth,
        maxHeight: CGFloat = MumboImageAspectSizer.defaultMaxHeight,
        cornerRadius: CGFloat = 16,
        isOpening: Bool = false,
        frameStore: MumboQuickLookFrameStore? = nil,
        prefetchCache: AttachmentPrefetchCache? = .shared,
        onHoverChange: ((Bool) -> Void)? = nil,
        loadData: @escaping (String, MumboAttachmentVariant) async throws -> Data,
        onTap: @escaping () -> Void
    ) {
        self.attachmentID = attachmentID
        self.metadata = metadata
        self.maxWidth = maxWidth
        self.maxHeight = maxHeight
        self.cornerRadius = cornerRadius
        self.isOpening = isOpening
        self.frameStore = frameStore
        self.prefetchCache = prefetchCache
        self.onHoverChange = onHoverChange
        self.loadData = loadData
        self.onTap = onTap
    }

    private var resolvedCardSize: CGSize {
        if let sourceSize = MumboImageAspectSizer.resolvedSourceSize(
            metadata: metadata,
            decodedImage: image
        ) {
            return MumboImageAspectSizer.cardSize(
                width: sourceSize.width,
                height: sourceSize.height,
                maxWidth: maxWidth,
                maxHeight: maxHeight
            )
        }
        return MumboImageAspectSizer.fittedSize(
            width: 0,
            height: 0,
            maxWidth: maxWidth,
            maxHeight: maxHeight
        )
    }

    private var resolvedImageSize: CGSize? {
        guard let sourceSize = MumboImageAspectSizer.resolvedSourceSize(
            metadata: metadata,
            decodedImage: image
        ) else {
            return nil
        }
        return MumboImageAspectSizer.fittedSize(
            width: sourceSize.width,
            height: sourceSize.height,
            maxWidth: maxWidth,
            maxHeight: maxHeight
        )
    }

    private var effectiveOriginalState: MumboOriginalDownloadState {
        guard let prefetchCache else { return .idle }
        if case .idle = originalState {
            let live = prefetchCache.originalDownloadState(for: attachmentID)
            if live != .idle {
                return live
            }
        }
        return originalState
    }

    private var isOpenBlockedByDownload: Bool {
        guard prefetchCache != nil else { return false }
        return effectiveOriginalState.isDownloading || effectiveOriginalState.isExpired
    }

    private var shouldShowOriginalBadge: Bool {
        guard prefetchCache != nil else { return false }
        switch effectiveOriginalState {
        case .downloading, .failed:
            return true
        case .idle, .ready, .expired:
            return false
        }
    }

    public var body: some View {
        let shape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
        let cardSize = resolvedCardSize
        let currentOriginalState = effectiveOriginalState
        let isHDR = metadata?.isHDREnabled == true

        Button {
            if let prefetchCache {
                switch currentOriginalState {
                case .ready:
                    onTap()
                case .idle, .failed:
                    prefetchCache.retryOriginalDownload(
                        attachmentID: attachmentID,
                        metadata: metadata,
                        loadData: loadData
                    )
                case .downloading, .expired:
                    break
                }
            } else {
                onTap()
            }
        } label: {
            ZStack {
                shape
                    .fill(.ultraThinMaterial)
                    .overlay(shape.fill(Color.systemGray5.opacity(image == nil ? 0.85 : 0.45)))

                if currentOriginalState.isExpired {
                    MumboExpiredMediaPlaceholderView(
                        retentionPolicy: nil,
                        isCompact: cardSize.width < 180 || cardSize.height < 140
                    )
                    .frame(width: cardSize.width, height: cardSize.height)
                } else if let image {
                    let displaySize = resolvedImageSize ?? cardSize
                    Image(platformImage: image)
                        .resizable()
                        .allowedDynamicRange(isHDR ? .high : .standard)
                        .scaledToFit()
                        .frame(width: displaySize.width, height: displaySize.height)
                        .clipShape(shape)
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

                if isOpening {
                    shape
                        .fill(.black.opacity(0.30))
                    ProgressView()
                        .tint(.white)
                        .controlSize(.small)
                }
            }
            .frame(width: cardSize.width, height: cardSize.height)
            .clipShape(shape)
            .overlay(
                shape
                    .strokeBorder(Color.primary.opacity(0.10), lineWidth: 1)
            )
            .shadow(color: .black.opacity(0.08), radius: 6, y: 2)
            .background {
                if let frameStore {
                    QuickLookThumbnailFrameProbe(
                        attachmentID: attachmentID,
                        frameStore: frameStore
                    )
                    .allowsHitTesting(false)
                }
            }
        }
        .buttonStyle(.plain)
        .disabled(isOpening || isOpenBlockedByDownload)
        .overlay(alignment: .bottomTrailing) {
            if shouldShowOriginalBadge && !isOpening {
                MumboOriginalDownloadBadge(
                    state: currentOriginalState,
                    isCompact: false,
                    onRetry: {
                        prefetchCache?.retryOriginalDownload(
                            attachmentID: attachmentID,
                            metadata: metadata,
                            loadData: loadData
                        )
                    }
                )
                .padding(8)
                .transition(reduceMotion ? .opacity : .opacity.combined(with: .scale(scale: 0.9)))
            }
        }
        #if os(macOS)
        .onHover { isHovering in
            onHoverChange?(isHovering)
        }
        #endif
        .onAppear {
            if let image {
                frameStore?.updateImage(attachmentID: attachmentID, image: image)
            }
        }
        .onDisappear {
            onHoverChange?(false)
            frameStore?.unregister(attachmentID: attachmentID)
        }
        .accessibilityLabel(accessibilityLabelText)
        .accessibilityHint(accessibilityHintText)
        .task(id: "\(attachmentID)|\(MumboRetinaDecodeTarget.normalizedScale(displayScale))") {
            await loadThumbnailAndStartEagerOriginal()
        }
        .task(id: "state|\(attachmentID)|\(MumboRetinaDecodeTarget.normalizedScale(displayScale))") {
            await observeOriginalDownloadState()
        }
    }

    private var accessibilityLabelText: String {
        let base: String
        if let metadata, metadata.width > 0, metadata.height > 0 {
            base = "Image attachment, \(metadata.width) by \(metadata.height)"
        } else {
            base = "Image attachment"
        }
        guard prefetchCache != nil else { return base }
        switch effectiveOriginalState {
        case .downloading:
            return "\(base), \(String(localized: "Downloading full-resolution image"))"
        case .failed:
            return "\(base), \(String(localized: "Full-resolution download failed"))"
        case .expired:
            return String(localized: "Media expired")
        case .idle, .ready:
            return base
        }
    }

    private var accessibilityHintText: String {
        if prefetchCache != nil {
            switch effectiveOriginalState {
            case .downloading:
                return String(localized: "Downloading full-resolution image")
            case .failed:
                return String(localized: "Activate to retry downloading full-resolution image")
            case .idle:
                return String(localized: "Activate to retry downloading full-resolution image")
            case .expired:
                return ""
            case .ready:
                break
            }
        }
        #if os(macOS)
        return "Click or press Space to open in Quick Look"
        #else
        return "Double-tap to open in Quick Look"
        #endif
    }

    private func observeOriginalDownloadState() async {
        guard let prefetchCache else { return }
        let stream = prefetchCache.stateChanges()
        let initial = prefetchCache.originalDownloadState(for: attachmentID)
        originalState = initial
        if case let .ready(url) = initial {
            await decodeReadyOriginal(at: url)
        }
        for await change in stream {
            guard !Task.isCancelled else { return }
            guard change.attachmentID == attachmentID else { continue }
            withAnimation(reduceMotion ? IMessageMotionTokens.reducedMotionFade : .easeOut(duration: 0.16)) {
                originalState = change.state
            }
            if case let .ready(url) = change.state {
                await decodeReadyOriginal(at: url)
            }
        }
    }

    private func decodeReadyOriginal(at fileURL: URL) async {
        let effectiveScale = MumboRetinaDecodeTarget.normalizedScale(displayScale)
        let mimeType = metadata?.mimeType
        let origPixels = prefetchCache?.cachedOriginalPixelSize(for: attachmentID)
            ?? MumboImageIODecoder.pixelDimensions(at: fileURL, mimeType: mimeType)
        let targetLogical = origPixels.map { resolvedLogicalSize(for: $0) } ?? resolvedCardSize
        let maxPixel = MumboRetinaDecodeTarget.maxPixelDimension(
            logicalSize: targetLogical,
            displayScale: effectiveScale
        )
        if let cached = prefetchCache?.cachedImage(
            attachmentID: attachmentID,
            variant: .original,
            maxPixelSize: maxPixel
        ) {
            image = cached
            didFail = false
            frameStore?.updateImage(attachmentID: attachmentID, image: cached)
            return
        }
        let decoded = await Task.detached(priority: .utility) {
            MumboImageIODecoder.decodeThumbnail(
                at: fileURL,
                maxPixelSize: maxPixel,
                displayScale: effectiveScale,
                mimeType: mimeType
            )
        }.value
        guard !Task.isCancelled, let decoded else { return }
        prefetchCache?.storeImage(
            decoded,
            attachmentID: attachmentID,
            variant: .original,
            maxPixelSize: maxPixel
        )
        image = decoded
        didFail = false
        frameStore?.updateImage(attachmentID: attachmentID, image: decoded)
    }

    private func loadThumbnailAndStartEagerOriginal() async {
        didFail = false

        let effectiveScale = MumboRetinaDecodeTarget.normalizedScale(displayScale)
        let mimeType = metadata?.mimeType
        let initialLogicalSize = resolvedLogicalSize(for: nil)
        let initialMaxPixel = MumboRetinaDecodeTarget.maxPixelDimension(
            logicalSize: initialLogicalSize,
            displayScale: effectiveScale
        )

        // 1. Prefer an already-cached crisp Retina `.original` decode or disk file.
        if let cachedOrigURL = prefetchCache?.cachedOriginalFileURL(for: attachmentID) {
            originalState = .ready(cachedOrigURL)
            await decodeReadyOriginal(at: cachedOrigURL)
            if image != nil {
                return
            }
        }
        if let cachedOriginalImage = prefetchCache?.cachedImage(
            attachmentID: attachmentID,
            variant: .original,
            maxPixelSize: initialMaxPixel
        ) {
            image = cachedOriginalImage
            frameStore?.updateImage(attachmentID: attachmentID, image: cachedOriginalImage)
        }

        // 2. Immediately begin eager background `.original` download (not deferred to hover/click).
        if let prefetchCache {
            var metaMap: [String: MumboAttachment] = [:]
            if let metadata { metaMap[attachmentID] = metadata }
            prefetchCache.enqueueEagerOriginalDownloads(
                attachmentIDs: [attachmentID],
                metadataByID: metaMap,
                loadData: loadData
            )
            originalState = prefetchCache.originalDownloadState(for: attachmentID)
        }

        do {
            // 3. Fetch `.thumb` immediately for instant aspect-ratio layout while `.original` downloads.
            let thumbData = try await loadData(attachmentID, .thumb)
            guard !Task.isCancelled else { return }

            let thumbPixels = MumboImageIODecoder.pixelDimensions(from: thumbData, mimeType: mimeType)
            let logicalSize = resolvedLogicalSize(for: thumbPixels)
            let targetMaxPixel = MumboRetinaDecodeTarget.maxPixelDimension(
                logicalSize: logicalSize,
                displayScale: effectiveScale
            )

            let decodedThumb = MumboImageIODecoder.decodeThumbnail(
                from: thumbData,
                maxPixelSize: targetMaxPixel,
                displayScale: effectiveScale,
                mimeType: mimeType
            ) ?? MumboImageCompressor.decodePlatformImage(from: thumbData)

            if let decodedThumb {
                // Never overwrite an already-decoded `.original` with a softer thumbnail.
                if !effectiveOriginalState.isReady || image == nil {
                    image = decodedThumb
                    frameStore?.updateImage(attachmentID: attachmentID, image: decodedThumb)
                }
                prefetchCache?.storeImage(
                    decodedThumb,
                    attachmentID: attachmentID,
                    variant: .thumb,
                    maxPixelSize: targetMaxPixel
                )
            }

            if prefetchCache == nil {
                // Legacy non-cache fallback: upgrade `.thumb` -> `.original` only when softer than Retina budget.
                let needsUpgrade = thumbPixels.map {
                    MumboRetinaDecodeTarget.shouldUpgradeToOriginal(
                        thumbPixelSize: $0,
                        logicalSize: logicalSize,
                        displayScale: effectiveScale
                    )
                } ?? (decodedThumb == nil)

                if needsUpgrade {
                    let upgraded = await loadUpgradedOriginalImage(
                        effectiveScale: effectiveScale,
                        fallbackLogicalSize: logicalSize,
                        mimeType: mimeType
                    )
                    guard !Task.isCancelled else { return }
                    if let upgraded {
                        image = upgraded
                        frameStore?.updateImage(attachmentID: attachmentID, image: upgraded)
                    }
                }
            }

            if image == nil {
                didFail = true
            }
        } catch {
            guard !Task.isCancelled else { return }
            if image == nil {
                didFail = true
            }
        }
    }

    private func resolvedLogicalSize(for pixelSize: CGSize?) -> CGSize {
        if let metadata, metadata.width > 0, metadata.height > 0 {
            return MumboImageAspectSizer.fittedSize(
                width: CGFloat(metadata.width),
                height: CGFloat(metadata.height),
                maxWidth: maxWidth,
                maxHeight: maxHeight
            )
        }
        if let pixelSize, pixelSize.width > 0, pixelSize.height > 0 {
            return MumboImageAspectSizer.fittedSize(
                width: pixelSize.width,
                height: pixelSize.height,
                maxWidth: maxWidth,
                maxHeight: maxHeight
            )
        }
        return resolvedCardSize
    }

    private func loadUpgradedOriginalImage(
        effectiveScale: CGFloat,
        fallbackLogicalSize: CGSize,
        mimeType: String?
    ) async -> PlatformImage? {
        do {
            if let cache = prefetchCache {
                switch try await cache.loadOriginalResult(
                    attachmentID: attachmentID,
                    metadata: metadata,
                    loadData: loadData
                ) {
                case let .cached(origURL):
                    let origPixels = cache.cachedOriginalPixelSize(for: attachmentID)
                        ?? MumboImageIODecoder.pixelDimensions(at: origURL, mimeType: mimeType)
                    let targetLogical = origPixels.map { resolvedLogicalSize(for: $0) } ?? fallbackLogicalSize
                    let maxPixel = MumboRetinaDecodeTarget.maxPixelDimension(
                        logicalSize: targetLogical,
                        displayScale: effectiveScale
                    )
                    if let decoded = MumboImageIODecoder.decodeThumbnail(
                        at: origURL,
                        maxPixelSize: maxPixel,
                        displayScale: effectiveScale,
                        mimeType: mimeType
                    ) {
                        cache.storeImage(
                            decoded,
                            attachmentID: attachmentID,
                            variant: .original,
                            maxPixelSize: maxPixel
                        )
                        return decoded
                    }
                    return nil
                case let .uncached(origData):
                    guard !Task.isCancelled else { return nil }
                    let origPixels = MumboImageIODecoder.pixelDimensions(from: origData, mimeType: mimeType)
                    let targetLogical = origPixels.map { resolvedLogicalSize(for: $0) } ?? fallbackLogicalSize
                    let maxPixel = MumboRetinaDecodeTarget.maxPixelDimension(
                        logicalSize: targetLogical,
                        displayScale: effectiveScale
                    )
                    return MumboImageIODecoder.decodeThumbnail(
                        from: origData,
                        maxPixelSize: maxPixel,
                        displayScale: effectiveScale,
                        mimeType: mimeType
                    )
                case .cancelled:
                    return nil
                }
            }

            let origData = try await loadData(attachmentID, .original)
            guard !Task.isCancelled else { return nil }
            let origPixels = MumboImageIODecoder.pixelDimensions(from: origData, mimeType: mimeType)
            let targetLogical = origPixels.map { resolvedLogicalSize(for: $0) } ?? fallbackLogicalSize
            let maxPixel = MumboRetinaDecodeTarget.maxPixelDimension(
                logicalSize: targetLogical,
                displayScale: effectiveScale
            )
            return MumboImageIODecoder.decodeThumbnail(
                from: origData,
                maxPixelSize: maxPixel,
                displayScale: effectiveScale,
                mimeType: mimeType
            )
        } catch {
            // Preserve the visible thumbnail if upgrading to `.original` fails transiently.
            return nil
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
