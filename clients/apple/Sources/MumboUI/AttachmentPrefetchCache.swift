import CryptoKit
import Foundation
import ImageIO
import MumboCore
import UniformTypeIdentifiers
#if canImport(UIKit)
import UIKit
#elseif canImport(AppKit)
import AppKit
#endif

// MARK: - Retina Point-for-Point Decode Math (Pure & Testable)

/// Pure value helper computing physical pixel budgets and `.thumb` -> `.original` upgrade
/// decisions for Retina (`1x`/`2x`/`3x`/`4x`) displays.
public enum MumboRetinaDecodeTarget {
    public static let minScale: CGFloat = 1.0
    public static let maxScale: CGFloat = 4.0
    public static let bucketStep: Int = 64

    /// Clamps `displayScale` to `[1.0, 4.0]`, falling back to `1.0` for non-finite or non-positive values.
    public static func normalizedScale(_ displayScale: CGFloat) -> CGFloat {
        guard displayScale.isFinite, displayScale > 0 else {
            return minScale
        }
        return min(maxScale, max(minScale, displayScale))
    }

    /// Returns `ceil(logicalSize × normalizedScale)` for each axis (or `0` for invalid axes).
    public static func requiredPixelSize(
        logicalSize: CGSize,
        displayScale: CGFloat
    ) -> CGSize {
        let scale = normalizedScale(displayScale)
        let reqW = (logicalSize.width.isFinite && logicalSize.width > 0)
            ? ceil(logicalSize.width * scale)
            : 0
        let reqH = (logicalSize.height.isFinite && logicalSize.height > 0)
            ? ceil(logicalSize.height * scale)
            : 0
        return CGSize(width: reqW, height: reqH)
    }

    /// Returns the largest required physical pixel dimension (`>= 1`) for `ImageIO` thumbnail decoding.
    public static func maxPixelDimension(
        logicalSize: CGSize,
        displayScale: CGFloat
    ) -> Int {
        let required = requiredPixelSize(logicalSize: logicalSize, displayScale: displayScale)
        let maxDim = max(required.width, required.height)
        guard maxDim.isFinite, maxDim > 0 else {
            return 1
        }
        return max(1, Int(maxDim.rounded(.up)))
    }

    /// Returns `true` when the server thumbnail's physical dimensions fall below the required
    /// physical pixel budget for `logicalSize × displayScale`.
    public static func shouldUpgradeToOriginal(
        thumbPixelSize: CGSize,
        logicalSize: CGSize,
        displayScale: CGFloat
    ) -> Bool {
        let required = requiredPixelSize(logicalSize: logicalSize, displayScale: displayScale)
        guard required.width > 0, required.height > 0 else {
            return false
        }
        guard thumbPixelSize.width.isFinite,
              thumbPixelSize.height.isFinite,
              thumbPixelSize.width > 0,
              thumbPixelSize.height > 0 else {
            return true
        }
        return thumbPixelSize.width < required.width || thumbPixelSize.height < required.height
    }

    /// Quantizes `maxPixelSize` upward to a stable cache-key bucket to avoid fragmenting the
    /// memory LRU across near-identical layout sizes.
    public static func maxPixelBucket(for maxPixelSize: Int) -> Int {
        let bounded = max(1, maxPixelSize)
        return ((bounded + bucketStep - 1) / bucketStep) * bucketStep
    }
}

// MARK: - Zero-Dependency ImageIO Decoder (EXIF-Safe, Retina-Aware)

/// Safe `ImageIO` (`CGImageSource`) decoder providing EXIF-oriented pixel dimension probing
/// without allocating full bitmap buffers and point-for-point Retina thumbnail decoding.
public enum MumboImageIODecoder {
    /// Maps a MIME type string to a `UTType` identifier hint for `CGImageSource`.
    public static func typeIdentifierHint(forMIMEType mimeType: String?) -> String? {
        guard let normalized = mimeType?
            .split(separator: ";", maxSplits: 1)
            .first?
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased(),
              !normalized.isEmpty else {
            return nil
        }
        switch normalized {
        case "image/png":
            return UTType.png.identifier
        case "image/jpeg", "image/jpg":
            return UTType.jpeg.identifier
        case "image/gif":
            return UTType.gif.identifier
        case "image/webp":
            return UTType.webP.identifier
        case "image/heic":
            return UTType.heic.identifier
        case "image/heif":
            return UTType.heif.identifier
        case "image/tiff":
            return UTType.tiff.identifier
        case "image/bmp":
            return UTType.bmp.identifier
        default:
            return nil
        }
    }

    /// Reads EXIF-oriented pixel dimensions from raw image bytes without decoding the full bitmap.
    public static func pixelDimensions(from data: Data, mimeType: String? = nil) -> CGSize? {
        guard !data.isEmpty else { return nil }
        if let source = makeImageSource(from: data, mimeType: mimeType),
           let size = pixelDimensions(fromSource: source) {
            return size
        }
        // Retry without MIME hint if caller metadata mismatched the actual container format.
        if mimeType != nil,
           let source = makeImageSource(from: data, mimeType: nil),
           let size = pixelDimensions(fromSource: source) {
            return size
        }
        return nil
    }

    /// Reads EXIF-oriented pixel dimensions from a local file URL without decoding the full bitmap.
    public static func pixelDimensions(at fileURL: URL, mimeType: String? = nil) -> CGSize? {
        guard fileURL.isFileURL else { return nil }
        if let source = makeImageSource(at: fileURL, mimeType: mimeType),
           let size = pixelDimensions(fromSource: source) {
            return size
        }
        if mimeType != nil,
           let source = makeImageSource(at: fileURL, mimeType: nil),
           let size = pixelDimensions(fromSource: source) {
            return size
        }
        return nil
    }

    /// Returns `true` when the raw image data contains an embedded Apple HDR Gain Map
    /// or (on macOS 15+ / iOS 18+) an ISO 21496-1 Gain Map.
    public static func hasHDRGainMap(from data: Data, mimeType: String? = nil) -> Bool {
        guard !data.isEmpty else { return false }
        if let source = makeImageSource(from: data, mimeType: mimeType),
           hasHDRGainMap(fromSource: source) {
            return true
        }
        if mimeType != nil,
           let source = makeImageSource(from: data, mimeType: nil),
           hasHDRGainMap(fromSource: source) {
            return true
        }
        return false
    }

    /// Returns `true` when the local file URL contains an embedded HDR Gain Map.
    public static func hasHDRGainMap(at fileURL: URL, mimeType: String? = nil) -> Bool {
        guard fileURL.isFileURL else { return false }
        if let source = makeImageSource(at: fileURL, mimeType: mimeType),
           hasHDRGainMap(fromSource: source) {
            return true
        }
        if mimeType != nil,
           let source = makeImageSource(at: fileURL, mimeType: nil),
           hasHDRGainMap(fromSource: source) {
            return true
        }
        return false
    }

    private static func hasHDRGainMap(fromSource source: CGImageSource) -> Bool {
        if CGImageSourceCopyAuxiliaryDataInfoAtIndex(source, 0, kCGImageAuxiliaryDataTypeHDRGainMap) != nil {
            return true
        }
        if #available(macOS 15.0, iOS 18.0, *) {
            if CGImageSourceCopyAuxiliaryDataInfoAtIndex(source, 0, kCGImageAuxiliaryDataTypeISOGainMap) != nil {
                return true
            }
        }
        return false
    }

    /// Decodes a point-for-point Retina `PlatformImage` bounded by `maxPixelSize` using
    /// `CGImageSourceCreateThumbnailAtIndex` with EXIF orientation transforms applied.
    public static func decodeThumbnail(
        from data: Data,
        maxPixelSize: Int,
        displayScale: CGFloat = 1.0,
        mimeType: String? = nil,
        decodeHDR: Bool = false
    ) -> PlatformImage? {
        guard !data.isEmpty else { return nil }
        if let source = makeImageSource(from: data, mimeType: mimeType),
           let image = decodeThumbnail(fromSource: source, maxPixelSize: maxPixelSize, displayScale: displayScale, decodeHDR: decodeHDR) {
            return image
        }
        if mimeType != nil,
           let source = makeImageSource(from: data, mimeType: nil),
           let image = decodeThumbnail(fromSource: source, maxPixelSize: maxPixelSize, displayScale: displayScale, decodeHDR: decodeHDR) {
            return image
        }
        return nil
    }

    /// Decodes a point-for-point Retina `PlatformImage` from a local file URL bounded by `maxPixelSize`.
    public static func decodeThumbnail(
        at fileURL: URL,
        maxPixelSize: Int,
        displayScale: CGFloat = 1.0,
        mimeType: String? = nil,
        decodeHDR: Bool = false
    ) -> PlatformImage? {
        guard fileURL.isFileURL else { return nil }
        if let source = makeImageSource(at: fileURL, mimeType: mimeType),
           let image = decodeThumbnail(fromSource: source, maxPixelSize: maxPixelSize, displayScale: displayScale, decodeHDR: decodeHDR) {
            return image
        }
        if mimeType != nil,
           let source = makeImageSource(at: fileURL, mimeType: nil),
           let image = decodeThumbnail(fromSource: source, maxPixelSize: maxPixelSize, displayScale: displayScale, decodeHDR: decodeHDR) {
            return image
        }
        return nil
    }

    /// Estimates the decoded RGBA bitmap footprint in bytes for memory LRU budgeting.
    public static func estimatedByteCount(of image: PlatformImage) -> Int {
        guard let pixels = MumboImageAspectSizer.pixelSize(of: image),
              pixels.width.isFinite, pixels.height.isFinite,
              pixels.width > 0, pixels.height > 0 else {
            return 1
        }
        let width = Int(pixels.width.rounded(.up))
        let height = Int(pixels.height.rounded(.up))
        let (pixelCount, mulOverflow1) = width.multipliedReportingOverflow(by: height)
        if mulOverflow1 { return Int.max / 2 }
        let (bytes, mulOverflow2) = pixelCount.multipliedReportingOverflow(by: 4)
        if mulOverflow2 { return Int.max / 2 }
        return max(1, bytes)
    }

    private static func sourceOptions(mimeType: String?) -> CFDictionary? {
        guard let hint = typeIdentifierHint(forMIMEType: mimeType) else {
            return nil
        }
        return [kCGImageSourceTypeIdentifierHint: hint] as CFDictionary
    }

    private static func makeImageSource(from data: Data, mimeType: String?) -> CGImageSource? {
        CGImageSourceCreateWithData(data as CFData, sourceOptions(mimeType: mimeType))
    }

    private static func makeImageSource(at fileURL: URL, mimeType: String?) -> CGImageSource? {
        CGImageSourceCreateWithURL(fileURL as CFURL, sourceOptions(mimeType: mimeType))
    }

    private static func pixelDimensions(fromSource source: CGImageSource) -> CGSize? {
        guard let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let rawW = (properties[kCGImagePropertyPixelWidth] as? NSNumber)?.doubleValue,
              let rawH = (properties[kCGImagePropertyPixelHeight] as? NSNumber)?.doubleValue,
              rawW.isFinite, rawH.isFinite,
              rawW > 0, rawH > 0 else {
            return nil
        }
        let orientation = (properties[kCGImagePropertyOrientation] as? NSNumber)?.intValue ?? 1
        // EXIF orientations 5..8 apply a 90°/270° rotation that swaps rendered width and height.
        switch orientation {
        case 5, 6, 7, 8:
            return CGSize(width: rawH, height: rawW)
        default:
            return CGSize(width: rawW, height: rawH)
        }
    }

    private static func decodeThumbnail(
        fromSource source: CGImageSource,
        maxPixelSize: Int,
        displayScale: CGFloat,
        decodeHDR: Bool
    ) -> PlatformImage? {
        let boundedMax = max(1, maxPixelSize)
        let scale = MumboRetinaDecodeTarget.normalizedScale(displayScale)
        var options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: boundedMax,
            kCGImageSourceShouldCacheImmediately: true
        ]
        if decodeHDR {
            options[kCGImageSourceDecodeRequest] = kCGImageSourceDecodeToHDR
        }
        let cgImage: CGImage
        if let decoded = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary),
           decoded.width > 0,
           decoded.height > 0 {
            cgImage = decoded
        } else if decodeHDR {
            // Safe fallback to standard SDR decode if ImageIO returns nil for an HDR request.
            options.removeValue(forKey: kCGImageSourceDecodeRequest)
            guard let fallback = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary),
                  fallback.width > 0,
                  fallback.height > 0 else {
                return nil
            }
            cgImage = fallback
        } else {
            return nil
        }
        #if canImport(UIKit)
        return UIImage(cgImage: cgImage, scale: scale, orientation: .up)
        #elseif canImport(AppKit)
        let pointSize = NSSize(
            width: CGFloat(cgImage.width) / scale,
            height: CGFloat(cgImage.height) / scale
        )
        // Use an explicit NSBitmapImageRep so AppKit preserves exact decoded pixel dimensions
        // instead of reusing a cached NSCGImageSnapshotRep across Retina decode targets.
        let rep = NSBitmapImageRep(cgImage: cgImage)
        rep.size = pointSize
        let image = NSImage(size: pointSize)
        image.addRepresentation(rep)
        return image
        #else
        return nil
        #endif
    }
}

// MARK: - Eager Original Download State & Open Gate

/// Per-attachment `.original` download lifecycle state exposed by `AttachmentPrefetchCache`.
public enum MumboOriginalDownloadState: Equatable, Sendable {
    case idle
    case downloading
    case ready(URL)
    case failed(String)
    case expired

    public var isDownloading: Bool {
        if case .downloading = self { return true }
        return false
    }

    public var isReady: Bool {
        if case .ready = self { return true }
        return false
    }

    public var isFailed: Bool {
        if case .failed = self { return true }
        return false
    }

    public var isExpired: Bool {
        if case .expired = self { return true }
        return false
    }

    public var readyFileURL: URL? {
        if case let .ready(url) = self { return url }
        return nil
    }

    public var failureMessage: String? {
        if case let .failed(message) = self { return message }
        return nil
    }

    public var canOpenQuickLook: Bool {
        isReady
    }
}

/// Snapshot emitted whenever an attachment's `.original` download state changes.
public struct MumboOriginalDownloadStateChange: Equatable, Sendable {
    public let attachmentID: String
    public let state: MumboOriginalDownloadState

    public init(attachmentID: String, state: MumboOriginalDownloadState) {
        self.attachmentID = attachmentID
        self.state = state
    }
}

/// Pure, offline-testable policy governing click/tap and Spacebar Quick Look opening.
public enum MumboQuickLookOpenGate: Equatable, Sendable {
    case allowed(URL)
    case blockedDownloading
    case blockedNotReady
    case retryRequired(String)
    case blockedExpired

    public var isAllowed: Bool {
        if case .allowed = self { return true }
        return false
    }

    public static func evaluate(state: MumboOriginalDownloadState) -> MumboQuickLookOpenGate {
        switch state {
        case let .ready(url):
            return .allowed(url)
        case .downloading:
            return .blockedDownloading
        case .idle:
            return .blockedNotReady
        case let .failed(reason):
            return .retryRequired(reason)
        case .expired:
            return .blockedExpired
        }
    }
}

// MARK: - Bounded Attachment Prefetch Cache (Memory + 0700/0600 Temp-Disk LRU)

/// Metadata describing a cached attachment variant entry.
public struct MumboAttachmentPrefetchEntry: Equatable, Sendable {
    public let attachmentID: String
    public let variant: MumboAttachmentVariant
    public let fileURL: URL?
    public let pixelSize: CGSize
    public let byteCount: Int
    public let lastAccessedAt: Date

    public init(
        attachmentID: String,
        variant: MumboAttachmentVariant,
        fileURL: URL?,
        pixelSize: CGSize,
        byteCount: Int,
        lastAccessedAt: Date
    ) {
        self.attachmentID = attachmentID
        self.variant = variant
        self.fileURL = fileURL
        self.pixelSize = pixelSize
        self.byteCount = byteCount
        self.lastAccessedAt = lastAccessedAt
    }
}

/// Bounded memory LRU + bounded `0700`/`0600` temp-disk LRU prefetch cache for inline Retina
/// images and macOS/iOS Quick Look `.original` preloading.
///
/// Guarantees:
/// - In-flight request coalescing per `(attachmentID, variant)` so rapid hover + click never
///   downloads `.original` twice.
/// - Epoch-guarded cleanup on channel switch, server switch, `clearAll()`, and app termination
///   so late async responses never recreate deleted temp files.
/// - Strict ASCII sanitized filenames, MIME-matched extensions, path-traversal guards, and
///   zero logging of raw bytes, untrusted filenames, or bearer tokens.
public final class AttachmentPrefetchCache: @unchecked Sendable {
    public static let directoryPrefix = "mumbo-ql-prefetch-"
    public static let defaultMaxMemoryBytes = 64 * 1024 * 1024
    public static let defaultMaxMemoryItems = 128
    public static let defaultMaxDiskBytes = 128 * 1024 * 1024
    public static let defaultMaxDiskItems = 128
    public static let defaultMaxConcurrentEagerDownloads = 4

    /// Process-shared prefetch cache with termination cleanup and stale-directory sweeping.
    public static let shared = AttachmentPrefetchCache(
        registerTerminationObserver: true,
        cleanupOnDeinit: false
    )

    private struct MemoryCacheKey: Hashable {
        let attachmentID: String
        let variant: MumboAttachmentVariant
        let maxPixelBucket: Int
    }

    private struct MemoryEntry {
        let image: PlatformImage
        let byteCount: Int
        var lastAccessedAt: Date
    }

    private struct DiskEntry {
        let attachmentID: String
        let fileURL: URL
        let mimeType: String?
        let pixelSize: CGSize
        let byteCount: Int
        var lastAccessedAt: Date
    }

    private struct RequestKey: Hashable {
        let attachmentID: String
        let variant: MumboAttachmentVariant
    }

    /// Outcome of a coalesced `.original` fetch through `AttachmentPrefetchCache`.
    public enum OriginalLoadResult: Sendable {
        /// Stored inside the bounded `0700`/`0600` temp-disk cache at `fileURL`.
        case cached(URL)
        /// Fetched cleanly once, but exceeded `maxDiskBytes` so returned directly without caching.
        case uncached(Data)
        /// Cancelled or invalidated by cache cleanup (`clearAll` / channel / server switch).
        case cancelled
    }

    private final class InFlightRequest {
        let requestID: UUID
        let epoch: UInt64
        let task: Task<OriginalLoadResult, Error>
        var foregroundWaiters: Int
        var isEager: Bool

        init(
            requestID: UUID,
            epoch: UInt64,
            task: Task<OriginalLoadResult, Error>,
            foregroundWaiters: Int,
            isEager: Bool = false
        ) {
            self.requestID = requestID
            self.epoch = epoch
            self.task = task
            self.foregroundWaiters = foregroundWaiters
            self.isEager = isEager
        }
    }

    private struct EagerQueueItem {
        let attachmentID: String
        let metadata: MumboAttachment?
        let loadData: (String, MumboAttachmentVariant) async throws -> Data
        let epoch: UInt64
    }

    public let maxMemoryBytes: Int
    public let maxMemoryItems: Int
    public let maxDiskBytes: Int
    public let maxDiskItems: Int
    public let maxConcurrentEagerDownloads: Int

    private let lock = NSLock()
    private let baseDirectory: URL
    private let subdirectoryName: String
    private let cleanupOnDeinit: Bool
    private var directoryURL: URL?
    private var epoch: UInt64 = 0

    private var memoryEntries: [MemoryCacheKey: MemoryEntry] = [:]
    private var memoryOrder: [MemoryCacheKey] = []
    private var currentMemoryBytes: Int = 0

    private var diskEntries: [String: DiskEntry] = [:]
    private var diskOrder: [String] = []
    private var currentDiskBytes: Int = 0

    private struct ActiveEagerEntry {
        let token: UUID
        let epoch: UInt64
        let task: Task<Void, Never>
    }

    private var inFlightRequests: [RequestKey: InFlightRequest] = [:]
    private var originalStates: [String: MumboOriginalDownloadState] = [:]
    private var eagerQueue: [EagerQueueItem] = []
    private var queuedEagerIDs: Set<String> = []
    private var activeEagerEntries: [String: ActiveEagerEntry] = [:]
    private var stateObservers: [UUID: (MumboOriginalDownloadStateChange) -> Void] = [:]
    private var terminationObserver: NSObjectProtocol?
    private var memoryWarningObserver: NSObjectProtocol?

    public init(
        baseDirectory: URL? = nil,
        maxMemoryBytes: Int = AttachmentPrefetchCache.defaultMaxMemoryBytes,
        maxMemoryItems: Int = AttachmentPrefetchCache.defaultMaxMemoryItems,
        maxDiskBytes: Int = AttachmentPrefetchCache.defaultMaxDiskBytes,
        maxDiskItems: Int = AttachmentPrefetchCache.defaultMaxDiskItems,
        maxConcurrentEagerDownloads: Int = AttachmentPrefetchCache.defaultMaxConcurrentEagerDownloads,
        registerTerminationObserver: Bool = true,
        cleanupOnDeinit: Bool = true
    ) {
        self.baseDirectory = (baseDirectory ?? FileManager.default.temporaryDirectory)
            .standardizedFileURL
        self.subdirectoryName = "\(Self.directoryPrefix)\(UUID().uuidString.lowercased())"
        self.maxMemoryBytes = max(1, maxMemoryBytes)
        self.maxMemoryItems = max(1, maxMemoryItems)
        self.maxDiskBytes = max(1, maxDiskBytes)
        self.maxDiskItems = max(1, maxDiskItems)
        self.maxConcurrentEagerDownloads = max(1, maxConcurrentEagerDownloads)
        self.cleanupOnDeinit = cleanupOnDeinit

        sweepStaleDirectories()

        if registerTerminationObserver {
            #if os(macOS)
            self.terminationObserver = NotificationCenter.default.addObserver(
                forName: NSApplication.willTerminateNotification,
                object: nil,
                queue: nil
            ) { [weak self] _ in
                self?.clearAll()
            }
            #elseif os(iOS)
            self.terminationObserver = NotificationCenter.default.addObserver(
                forName: UIApplication.willTerminateNotification,
                object: nil,
                queue: nil
            ) { [weak self] _ in
                self?.clearAll()
            }
            #endif
        }
        #if os(iOS)
        self.memoryWarningObserver = NotificationCenter.default.addObserver(
            forName: UIApplication.didReceiveMemoryWarningNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            self?.handleMemoryWarning()
        }
        #endif
    }

    deinit {
        if let terminationObserver {
            NotificationCenter.default.removeObserver(terminationObserver)
        }
        if let memoryWarningObserver {
            NotificationCenter.default.removeObserver(memoryWarningObserver)
        }
        if cleanupOnDeinit {
            clearAll()
        } else {
            cancelAllInFlightTasks()
        }
    }

    /// Trims in-memory decoded images on memory pressure while preserving the
    /// temp-disk cache directory so visible media can reload without refetching.
    public func handleMemoryWarning() {
        lock.lock()
        memoryEntries.removeAll(keepingCapacity: false)
        memoryOrder.removeAll(keepingCapacity: false)
        currentMemoryBytes = 0
        lock.unlock()
    }

    // MARK: - Diagnostics / Snapshots

    /// Returns the active `0700` temp-disk cache directory URL, if currently materialized.
    public var currentDirectoryURL: URL? {
        lock.lock()
        defer { lock.unlock() }
        return directoryURL
    }

    public var memoryByteCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return currentMemoryBytes
    }

    public var memoryItemCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return memoryEntries.count
    }

    public var diskByteCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return currentDiskBytes
    }

    public var diskItemCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return diskEntries.count
    }

    public var eagerActiveCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return activeEagerEntries.count
    }

    public var eagerQueuedCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return queuedEagerIDs.count
    }

    /// Returns the current `.original` download state for `attachmentID`, validating disk hits
    /// against the active `0700` cache directory.
    public func originalDownloadState(for attachmentID: String) -> MumboOriginalDownloadState {
        var evictedChange: MumboOriginalDownloadStateChange?
        let state: MumboOriginalDownloadState = {
            lock.lock()
            defer { lock.unlock() }
            if originalStates[attachmentID] == .expired {
                return .expired
            }
            if let dir = directoryURL, let entry = diskEntries[attachmentID] {
                if MumboPreviewFileExporter.isURLInsideDirectory(entry.fileURL, directory: dir),
                   FileManager.default.fileExists(atPath: entry.fileURL.path) {
                    if originalStates[attachmentID] != .ready(entry.fileURL) {
                        originalStates[attachmentID] = .ready(entry.fileURL)
                    }
                    return .ready(entry.fileURL)
                } else {
                    removeDiskEntryLocked(for: attachmentID, deleteFile: false)
                    if originalStates.removeValue(forKey: attachmentID) != nil {
                        evictedChange = MumboOriginalDownloadStateChange(attachmentID: attachmentID, state: .idle)
                    }
                    return .idle
                }
            }
            if let existing = originalStates[attachmentID] {
                if case .ready = existing {
                    originalStates.removeValue(forKey: attachmentID)
                    evictedChange = MumboOriginalDownloadStateChange(attachmentID: attachmentID, state: .idle)
                    return .idle
                }
                return existing
            }
            return .idle
        }()
        if let evictedChange {
            notifyObservers([evictedChange])
        }
        return state
    }

    /// Subscribes to per-attachment `.original` download state transitions.
    /// The observer is registered synchronously before this method returns so callers never miss
    /// transitions triggered immediately after subscribing.
    public func stateChanges() -> AsyncStream<MumboOriginalDownloadStateChange> {
        let observerID = UUID()
        return AsyncStream { continuation in
            lock.lock()
            stateObservers[observerID] = { change in
                continuation.yield(change)
            }
            lock.unlock()

            continuation.onTermination = { [weak self] _ in
                guard let self else { return }
                self.lock.lock()
                self.stateObservers.removeValue(forKey: observerID)
                self.lock.unlock()
            }
        }
    }

    public func diskEntryMetadata(for attachmentID: String) -> MumboAttachmentPrefetchEntry? {
        lock.lock()
        defer { lock.unlock() }
        guard let entry = diskEntries[attachmentID],
              FileManager.default.fileExists(atPath: entry.fileURL.path) else {
            return nil
        }
        return MumboAttachmentPrefetchEntry(
            attachmentID: entry.attachmentID,
            variant: .original,
            fileURL: entry.fileURL,
            pixelSize: entry.pixelSize,
            byteCount: entry.byteCount,
            lastAccessedAt: entry.lastAccessedAt
        )
    }

    // MARK: - Filename & Traversal Safety

    /// Builds a strictly ASCII, collision-resistant, traversal-safe filename with a MIME-matched extension.
    public static func sanitizedCacheFilename(
        attachmentID: String,
        mimeType: String?
    ) -> String {
        let base = MumboPreviewFileExporter.sanitizedFilename(
            preferredName: "orig-\(attachmentID)",
            mimeType: mimeType
        )
        let ext = MumboImageCompressor.fileExtension(forMIMEType: mimeType)
        let rawStem: String
        if let dotIdx = base.lastIndex(of: ".") {
            rawStem = String(base[..<dotIdx])
        } else {
            rawStem = base
        }
        let digest = SHA256.hash(data: Data(attachmentID.utf8))
        let hexSuffix = digest.prefix(8).map { String(format: "%02x", $0) }.joined()
        let maxPrefix = max(1, MumboPreviewFileExporter.maxStemLength - hexSuffix.count - 1)
        let prefix = String(rawStem.prefix(maxPrefix))
            .trimmingCharacters(in: CharacterSet(charactersIn: "._- "))
        let finalPrefix = prefix.isEmpty ? "orig" : prefix
        return "\(finalPrefix)-\(hexSuffix).\(ext)"
    }

    // MARK: - Memory LRU API

    /// Retrieves a cached decoded image for `(attachmentID, variant, maxPixelBucket)`.
    public func cachedImage(
        attachmentID: String,
        variant: MumboAttachmentVariant,
        maxPixelSize: Int
    ) -> PlatformImage? {
        let key = MemoryCacheKey(
            attachmentID: attachmentID,
            variant: variant,
            maxPixelBucket: MumboRetinaDecodeTarget.maxPixelBucket(for: maxPixelSize)
        )
        lock.lock()
        defer { lock.unlock() }
        guard var entry = memoryEntries[key] else {
            return nil
        }
        entry.lastAccessedAt = Date()
        memoryEntries[key] = entry
        promoteMemoryKeyLocked(key)
        return entry.image
    }

    /// Stores a decoded `PlatformImage` into the bounded memory LRU, evicting LRU entries as needed.
    public func storeImage(
        _ image: PlatformImage,
        attachmentID: String,
        variant: MumboAttachmentVariant,
        maxPixelSize: Int
    ) {
        storeImage(
            image,
            attachmentID: attachmentID,
            variant: variant,
            maxPixelSize: maxPixelSize,
            expectedEpoch: nil
        )
    }

    private func storeImage(
        _ image: PlatformImage,
        attachmentID: String,
        variant: MumboAttachmentVariant,
        maxPixelSize: Int,
        expectedEpoch: UInt64?
    ) {
        let byteCost = MumboImageIODecoder.estimatedByteCount(of: image)
        guard byteCost <= maxMemoryBytes else {
            return
        }
        let key = MemoryCacheKey(
            attachmentID: attachmentID,
            variant: variant,
            maxPixelBucket: MumboRetinaDecodeTarget.maxPixelBucket(for: maxPixelSize)
        )
        lock.lock()
        defer { lock.unlock() }
        if let expectedEpoch, epoch != expectedEpoch {
            return
        }
        if let existing = memoryEntries[key] {
            currentMemoryBytes -= existing.byteCount
        }
        memoryEntries[key] = MemoryEntry(
            image: image,
            byteCount: byteCost,
            lastAccessedAt: Date()
        )
        currentMemoryBytes += byteCost
        promoteMemoryKeyLocked(key)
        evictMemoryIfNeededLocked()
    }

    // MARK: - Disk LRU API (0700 Dir / 0600 Files)

    /// Returns the cached `0600` `.original` file URL if present and inside the active `0700` directory.
    public func cachedOriginalFileURL(for attachmentID: String) -> URL? {
        lock.lock()
        defer { lock.unlock() }
        guard let dir = directoryURL, var entry = diskEntries[attachmentID] else {
            return nil
        }
        guard MumboPreviewFileExporter.isURLInsideDirectory(entry.fileURL, directory: dir),
              FileManager.default.fileExists(atPath: entry.fileURL.path) else {
            removeDiskEntryLocked(for: attachmentID, deleteFile: false)
            return nil
        }
        entry.lastAccessedAt = Date()
        diskEntries[attachmentID] = entry
        promoteDiskKeyLocked(attachmentID)
        return entry.fileURL
    }

    /// Returns the cached EXIF-oriented pixel size for an already-cached `.original` attachment.
    public func cachedOriginalPixelSize(for attachmentID: String) -> CGSize? {
        lock.lock()
        let entry = diskEntries[attachmentID]
        let dir = directoryURL
        lock.unlock()
        guard let entry, let dir else {
            return nil
        }
        guard MumboPreviewFileExporter.isURLInsideDirectory(entry.fileURL, directory: dir),
              FileManager.default.fileExists(atPath: entry.fileURL.path) else {
            lock.lock()
            removeDiskEntryLocked(for: attachmentID, deleteFile: false)
            lock.unlock()
            return nil
        }
        if entry.pixelSize.width > 0 && entry.pixelSize.height > 0 {
            return entry.pixelSize
        }
        return MumboImageIODecoder.pixelDimensions(at: entry.fileURL, mimeType: entry.mimeType)
    }

    /// Returns a crisp transition image for `attachmentID` bounded to `maxPixelSize`, checking
    /// the memory LRU first and decoding from the cached `.original` disk file on miss.
    public func cachedTransitionImage(
        for attachmentID: String,
        maxPixelSize: Int,
        displayScale: CGFloat = 2.0
    ) -> PlatformImage? {
        let boundedMax = max(1, maxPixelSize)
        if let memoryHit = cachedImage(
            attachmentID: attachmentID,
            variant: .original,
            maxPixelSize: boundedMax
        ) {
            return memoryHit
        }
        lock.lock()
        let entry = diskEntries[attachmentID]
        let dir = directoryURL
        let expectedEpoch = epoch
        lock.unlock()
        guard let entry,
              let dir,
              MumboPreviewFileExporter.isURLInsideDirectory(entry.fileURL, directory: dir),
              FileManager.default.fileExists(atPath: entry.fileURL.path),
              let decoded = MumboImageIODecoder.decodeThumbnail(
                at: entry.fileURL,
                maxPixelSize: boundedMax,
                displayScale: displayScale,
                mimeType: entry.mimeType
              ) else {
            return nil
        }
        storeImage(
            decoded,
            attachmentID: attachmentID,
            variant: .original,
            maxPixelSize: boundedMax,
            expectedEpoch: expectedEpoch
        )
        return decoded
    }

    /// Writes `.original` image bytes to the `0700`/`0600` disk cache with LRU eviction.
    /// Returns `nil` when `data` exceeds `maxDiskBytes` or the epoch was invalidated.
    @discardableResult
    public func storeOriginalData(
        _ data: Data,
        attachmentID: String,
        mimeType: String? = nil,
        pixelSize: CGSize? = nil
    ) throws -> URL? {
        lock.lock()
        let expectedEpoch = epoch
        lock.unlock()
        return try storeOriginalData(
            data,
            attachmentID: attachmentID,
            mimeType: mimeType,
            pixelSize: pixelSize,
            expectedEpoch: expectedEpoch
        )
    }

    private func storeOriginalData(
        _ data: Data,
        attachmentID: String,
        mimeType: String?,
        pixelSize: CGSize?,
        expectedEpoch: UInt64
    ) throws -> URL? {
        guard !data.isEmpty else {
            throw MumboPreviewExportError.emptyData
        }
        guard data.count <= maxDiskBytes else {
            return nil
        }

        let resolvedPixels = pixelSize ?? MumboImageIODecoder.pixelDimensions(from: data, mimeType: mimeType) ?? .zero
        var changesToEmit: [MumboOriginalDownloadStateChange] = []

        lock.lock()
        guard epoch == expectedEpoch else {
            lock.unlock()
            return nil
        }
        let dir: URL
        let fileURL: URL
        do {
            dir = try ensureDirectoryLocked()
            let filename = Self.sanitizedCacheFilename(attachmentID: attachmentID, mimeType: mimeType)
            fileURL = dir.appendingPathComponent(filename, isDirectory: false).standardizedFileURL
            guard MumboPreviewFileExporter.isURLInsideDirectory(fileURL, directory: dir) else {
                throw MumboPreviewExportError.pathTraversalRejected
            }
        } catch {
            lock.unlock()
            throw error
        }

        let fm = FileManager.default
        if diskEntries[attachmentID] != nil {
            removeDiskEntryLocked(for: attachmentID, deleteFile: true)
        }
        if fm.fileExists(atPath: fileURL.path) {
            try? fm.removeItem(at: fileURL)
        }
        let created = fm.createFile(
            atPath: fileURL.path,
            contents: data,
            attributes: [.posixPermissions: NSNumber(value: 0o600)]
        )
        guard created else {
            lock.unlock()
            throw MumboPreviewExportError.fileWriteFailed(fileURL.lastPathComponent)
        }
        do {
            try fm.setAttributes(
                [.posixPermissions: NSNumber(value: 0o600)],
                ofItemAtPath: fileURL.path
            )
        } catch {
            try? fm.removeItem(at: fileURL)
            lock.unlock()
            throw error
        }

        diskEntries[attachmentID] = DiskEntry(
            attachmentID: attachmentID,
            fileURL: fileURL,
            mimeType: mimeType,
            pixelSize: resolvedPixels,
            byteCount: data.count,
            lastAccessedAt: Date()
        )
        currentDiskBytes += data.count
        promoteDiskKeyLocked(attachmentID)
        let evictedIDs = evictDiskIfNeededLocked()
        for evictedID in evictedIDs where evictedID != attachmentID {
            if originalStates.removeValue(forKey: evictedID) != nil {
                changesToEmit.append(MumboOriginalDownloadStateChange(attachmentID: evictedID, state: .idle))
            }
        }
        let storedURL = diskEntries[attachmentID]?.fileURL
        if let storedURL {
            if originalStates[attachmentID] != .ready(storedURL) {
                originalStates[attachmentID] = .ready(storedURL)
                changesToEmit.append(MumboOriginalDownloadStateChange(attachmentID: attachmentID, state: .ready(storedURL)))
            }
        } else if originalStates.removeValue(forKey: attachmentID) != nil {
            changesToEmit.append(MumboOriginalDownloadStateChange(attachmentID: attachmentID, state: .idle))
        }
        lock.unlock()

        if !changesToEmit.isEmpty {
            notifyObservers(changesToEmit)
        }
        return storedURL
    }

    // MARK: - Eager On-Receipt Pre-Download Queue & Coalesced Loading

    /// Enqueues bounded, deduplicated background `.original` downloads for received/visible
    /// attachments. Already-cached, in-flight, queued, and already-failed attachments are skipped
    /// so SwiftUI re-renders never trigger duplicate downloads or infinite retry loops.
    ///
    /// Eager downloads are never canceled by `cancelPrefetch(attachmentID:)` (mouse unhover);
    /// they are deterministically canceled only on `clearForChannelSwitch()`,
    /// `clearForServerSwitch()`, `clearAll()`, or app termination.
    public func enqueueEagerOriginalDownloads(
        attachmentIDs: [String],
        metadataByID: [String: MumboAttachment] = [:],
        loadData: @escaping (String, MumboAttachmentVariant) async throws -> Data
    ) {
        guard !attachmentIDs.isEmpty else { return }
        var seen = Set<String>()
        var changesToEmit: [MumboOriginalDownloadStateChange] = []

        lock.lock()
        let currentEpoch = epoch
        for rawID in attachmentIDs {
            let attID = rawID.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !attID.isEmpty, seen.insert(attID).inserted else { continue }

            // Already materialized on disk inside the active 0700 directory.
            if let dir = directoryURL,
               let entry = diskEntries[attID],
               MumboPreviewFileExporter.isURLInsideDirectory(entry.fileURL, directory: dir),
               FileManager.default.fileExists(atPath: entry.fileURL.path) {
                if originalStates[attID] != .ready(entry.fileURL) {
                    originalStates[attID] = .ready(entry.fileURL)
                    changesToEmit.append(MumboOriginalDownloadStateChange(attachmentID: attID, state: .ready(entry.fileURL)))
                }
                continue
            }

            // Already active or queued as eager download.
            if activeEagerEntries[attID] != nil || queuedEagerIDs.contains(attID) {
                continue
            }

            // Do not auto-retry failed or expired entries on passive timeline re-renders.
            if case .failed = originalStates[attID] {
                continue
            }
            if case .expired = originalStates[attID] {
                continue
            }

            // Join an already-running non-eager request and promote it to eager so unhover won't cancel it.
            let key = RequestKey(attachmentID: attID, variant: .original)
            if let existing = inFlightRequests[key], existing.epoch == currentEpoch {
                existing.isEager = true
                if originalStates[attID] != .downloading {
                    originalStates[attID] = .downloading
                    changesToEmit.append(MumboOriginalDownloadStateChange(attachmentID: attID, state: .downloading))
                }
                startEagerTrackerLocked(
                    attachmentID: attID,
                    epoch: currentEpoch,
                    request: existing
                )
                continue
            }

            eagerQueue.append(
                EagerQueueItem(
                    attachmentID: attID,
                    metadata: metadataByID[attID],
                    loadData: loadData,
                    epoch: currentEpoch
                )
            )
            queuedEagerIDs.insert(attID)
            if originalStates[attID] != .downloading {
                originalStates[attID] = .downloading
                changesToEmit.append(MumboOriginalDownloadStateChange(attachmentID: attID, state: .downloading))
            }
        }
        changesToEmit.append(contentsOf: pumpEagerQueueLocked())
        lock.unlock()

        if !changesToEmit.isEmpty {
            notifyObservers(changesToEmit)
        }
    }

    /// Explicitly retries a failed (or idle) `.original` download at the front of the bounded queue.
    public func retryOriginalDownload(
        attachmentID: String,
        metadata: MumboAttachment? = nil,
        loadData: @escaping (String, MumboAttachmentVariant) async throws -> Data
    ) {
        let attID = attachmentID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !attID.isEmpty else { return }
        var changesToEmit: [MumboOriginalDownloadStateChange] = []

        lock.lock()
        let currentEpoch = epoch
        // Never retry an expired attachment (HTTP 410 Gone).
        if case .expired = originalStates[attID] {
            lock.unlock()
            return
        }
        if let dir = directoryURL,
           let entry = diskEntries[attID],
           MumboPreviewFileExporter.isURLInsideDirectory(entry.fileURL, directory: dir),
           FileManager.default.fileExists(atPath: entry.fileURL.path) {
            if originalStates[attID] != .ready(entry.fileURL) {
                originalStates[attID] = .ready(entry.fileURL)
                changesToEmit.append(MumboOriginalDownloadStateChange(attachmentID: attID, state: .ready(entry.fileURL)))
            }
            lock.unlock()
            if !changesToEmit.isEmpty { notifyObservers(changesToEmit) }
            return
        }

        if activeEagerEntries[attID] != nil || queuedEagerIDs.contains(attID) {
            lock.unlock()
            return
        }

        let key = RequestKey(attachmentID: attID, variant: .original)
        if let existing = inFlightRequests[key], existing.epoch == currentEpoch {
            existing.isEager = true
            if originalStates[attID] != .downloading {
                originalStates[attID] = .downloading
                changesToEmit.append(MumboOriginalDownloadStateChange(attachmentID: attID, state: .downloading))
            }
            startEagerTrackerLocked(
                attachmentID: attID,
                epoch: currentEpoch,
                request: existing
            )
            lock.unlock()
            if !changesToEmit.isEmpty { notifyObservers(changesToEmit) }
            return
        }

        // Insert user-initiated retry at the front of the queue so it runs promptly.
        eagerQueue.insert(
            EagerQueueItem(
                attachmentID: attID,
                metadata: metadata,
                loadData: loadData,
                epoch: currentEpoch
            ),
            at: 0
        )
        queuedEagerIDs.insert(attID)
        if originalStates[attID] != .downloading {
            originalStates[attID] = .downloading
            changesToEmit.append(MumboOriginalDownloadStateChange(attachmentID: attID, state: .downloading))
        }
        changesToEmit.append(contentsOf: pumpEagerQueueLocked())
        lock.unlock()

        if !changesToEmit.isEmpty {
            notifyObservers(changesToEmit)
        }
    }

    /// Starts (or joins) a coalesced background `.original` prefetch for `attachmentID`.
    /// Calling `cancelPrefetch(attachmentID:)` cancels the task only if no foreground caller
    /// (such as an active Quick Look open) or eager download is relying on it.
    @discardableResult
    public func prefetchOriginal(
        attachmentID: String,
        metadata: MumboAttachment? = nil,
        loadData: @escaping (String, MumboAttachmentVariant) async throws -> Data
    ) -> Task<URL?, Never> {
        if let cached = cachedOriginalFileURL(for: attachmentID) {
            return Task { cached }
        }
        let request = startOrJoinOriginalRequest(
            attachmentID: attachmentID,
            metadata: metadata,
            isForeground: false,
            loadData: loadData
        )
        return Task {
            guard let outcome = try? await request.task.value,
                  case let .cached(url) = outcome else {
                return nil
            }
            return url
        }
    }

    /// Loads (or joins a coalesced hover prefetch for) `.original` bytes and distinguishes
    /// cached disk hits from oversized uncacheable payloads and invalidated/cancelled loads so
    /// callers never issue duplicate `.original` downloads.
    public func loadOriginalResult(
        attachmentID: String,
        metadata: MumboAttachment? = nil,
        loadData: @escaping (String, MumboAttachmentVariant) async throws -> Data
    ) async throws -> OriginalLoadResult {
        if let cached = cachedOriginalFileURL(for: attachmentID) {
            return .cached(cached)
        }
        let key = RequestKey(attachmentID: attachmentID, variant: .original)
        let request = startOrJoinOriginalRequest(
            attachmentID: attachmentID,
            metadata: metadata,
            isForeground: true,
            loadData: loadData
        )
        defer {
            decrementForegroundWaiters(for: key, matching: request)
        }
        return try await request.task.value
    }

    /// Loads (or joins a coalesced hover prefetch for) `.original` bytes and returns the cached
    /// `0600` file URL when stored within disk caps, or `nil` when larger than `maxDiskBytes`
    /// or invalidated by cache cleanup.
    public func loadOriginal(
        attachmentID: String,
        metadata: MumboAttachment? = nil,
        loadData: @escaping (String, MumboAttachmentVariant) async throws -> Data
    ) async throws -> URL? {
        switch try await loadOriginalResult(
            attachmentID: attachmentID,
            metadata: metadata,
            loadData: loadData
        ) {
        case let .cached(url):
            return url
        case .uncached, .cancelled:
            return nil
        }
    }

    private func decrementForegroundWaiters(for key: RequestKey, matching request: InFlightRequest) {
        lock.lock()
        if let active = inFlightRequests[key], active === request {
            active.foregroundWaiters = max(0, active.foregroundWaiters - 1)
        }
        lock.unlock()
    }

    private func removeInFlightIfMatching(key: RequestKey, epoch currentEpoch: UInt64, requestID: UUID) {
        lock.lock()
        if let active = inFlightRequests[key],
           active.epoch == currentEpoch,
           active.requestID == requestID {
            inFlightRequests.removeValue(forKey: key)
        }
        lock.unlock()
    }

    /// Cancels a hover/visibility-only prefetch task for `attachmentID` when no foreground waiter
    /// or eager on-receipt download is relying on it.
    public func cancelPrefetch(attachmentID: String) {
        let key = RequestKey(attachmentID: attachmentID, variant: .original)
        var taskToCancel: Task<OriginalLoadResult, Error>?
        lock.lock()
        if let request = inFlightRequests[key],
           request.foregroundWaiters == 0,
           !request.isEager {
            inFlightRequests.removeValue(forKey: key)
            taskToCancel = request.task
        }
        lock.unlock()
        taskToCancel?.cancel()
    }

    private func startOrJoinOriginalRequest(
        attachmentID: String,
        metadata: MumboAttachment?,
        isForeground: Bool,
        isEager: Bool = false,
        loadData: @escaping (String, MumboAttachmentVariant) async throws -> Data
    ) -> InFlightRequest {
        lock.lock()
        defer { lock.unlock() }
        return startOrJoinOriginalRequestLocked(
            attachmentID: attachmentID,
            metadata: metadata,
            isForeground: isForeground,
            isEager: isEager,
            loadData: loadData
        )
    }

    private func startOrJoinOriginalRequestLocked(
        attachmentID: String,
        metadata: MumboAttachment?,
        isForeground: Bool,
        isEager: Bool,
        loadData: @escaping (String, MumboAttachmentVariant) async throws -> Data
    ) -> InFlightRequest {
        let key = RequestKey(attachmentID: attachmentID, variant: .original)
        if let existing = inFlightRequests[key], existing.epoch == epoch {
            if isForeground {
                existing.foregroundWaiters += 1
            }
            if isEager {
                existing.isEager = true
            }
            return existing
        }

        let currentEpoch = epoch
        let requestID = UUID()
        let mimeType = metadata?.mimeType
        let maxBytes = maxDiskBytes
        let task = Task<OriginalLoadResult, Error> { @MainActor [weak self] in
            guard let self else { return .cancelled }
            defer {
                self.removeInFlightIfMatching(
                    key: key,
                    epoch: currentEpoch,
                    requestID: requestID
                )
            }

            guard !Task.isCancelled, self.isEpochCurrent(currentEpoch) else {
                throw CancellationError()
            }

            let data = try await loadData(attachmentID, .original)

            guard !Task.isCancelled, self.isEpochCurrent(currentEpoch) else {
                throw CancellationError()
            }

            if data.count > maxBytes {
                return .uncached(data)
            }

            return try await Task.detached(priority: .utility) { [weak self] () -> OriginalLoadResult in
                guard let self, !Task.isCancelled, self.isEpochCurrent(currentEpoch) else {
                    return .cancelled
                }
                guard let storedURL = try self.storeOriginalData(
                    data,
                    attachmentID: attachmentID,
                    mimeType: mimeType,
                    pixelSize: nil,
                    expectedEpoch: currentEpoch
                ) else {
                    return .cancelled
                }
                return .cached(storedURL)
            }.value
        }

        let request = InFlightRequest(
            requestID: requestID,
            epoch: currentEpoch,
            task: task,
            foregroundWaiters: isForeground ? 1 : 0,
            isEager: isEager
        )
        inFlightRequests[key] = request
        return request
    }

    private func pumpEagerQueueLocked() -> [MumboOriginalDownloadStateChange] {
        var changesToEmit: [MumboOriginalDownloadStateChange] = []
        while activeEagerEntries.count < maxConcurrentEagerDownloads, !eagerQueue.isEmpty {
            let item = eagerQueue.removeFirst()
            queuedEagerIDs.remove(item.attachmentID)
            guard item.epoch == epoch else { continue }
            guard activeEagerEntries[item.attachmentID] == nil else { continue }

            // Re-verify disk cache in case another caller populated it while queued.
            if let dir = directoryURL,
               let entry = diskEntries[item.attachmentID],
               MumboPreviewFileExporter.isURLInsideDirectory(entry.fileURL, directory: dir),
               FileManager.default.fileExists(atPath: entry.fileURL.path) {
                let readyState = MumboOriginalDownloadState.ready(entry.fileURL)
                if originalStates[item.attachmentID] != readyState {
                    originalStates[item.attachmentID] = readyState
                    changesToEmit.append(
                        MumboOriginalDownloadStateChange(attachmentID: item.attachmentID, state: readyState)
                    )
                }
                continue
            }

            if originalStates[item.attachmentID] != .downloading {
                originalStates[item.attachmentID] = .downloading
                changesToEmit.append(
                    MumboOriginalDownloadStateChange(attachmentID: item.attachmentID, state: .downloading)
                )
            }
            let request = startOrJoinOriginalRequestLocked(
                attachmentID: item.attachmentID,
                metadata: item.metadata,
                isForeground: false,
                isEager: true,
                loadData: item.loadData
            )
            startEagerTrackerLocked(
                attachmentID: item.attachmentID,
                epoch: item.epoch,
                request: request
            )
        }
        return changesToEmit
    }

    private func startEagerTrackerLocked(
        attachmentID: String,
        epoch expectedEpoch: UInt64,
        request: InFlightRequest
    ) {
        let trackerToken = UUID()
        let tracker = Task { [weak self] in
            var resultState: MumboOriginalDownloadState?
            do {
                let outcome = try await request.task.value
                switch outcome {
                case let .cached(url):
                    resultState = .ready(url)
                case .uncached:
                    resultState = .failed("Image exceeds local cache limit.")
                case .cancelled:
                    resultState = .idle
                }
            } catch is CancellationError {
                resultState = .idle
            } catch let apiError as MumboAPIError where apiError.isAttachmentExpired {
                self?.markExpired(attachmentID: attachmentID, expectedEpoch: expectedEpoch)
                resultState = .expired
            } catch {
                resultState = .failed(Self.sanitizedFailureMessage(for: error))
            }

            self?.completeEagerRequest(
                attachmentID: attachmentID,
                expectedEpoch: expectedEpoch,
                trackerToken: trackerToken,
                resultState: resultState
            )
        }
        activeEagerEntries[attachmentID] = ActiveEagerEntry(
            token: trackerToken,
            epoch: expectedEpoch,
            task: tracker
        )
    }

    private func completeEagerRequest(
        attachmentID: String,
        expectedEpoch: UInt64,
        trackerToken: UUID,
        resultState: MumboOriginalDownloadState?
    ) {
        var changesToEmit: [MumboOriginalDownloadStateChange] = []
        lock.lock()
        guard epoch == expectedEpoch,
              activeEagerEntries[attachmentID]?.token == trackerToken else {
            lock.unlock()
            return
        }
        activeEagerEntries.removeValue(forKey: attachmentID)
        if let resultState {
            let shouldOverwrite: Bool
            if case .ready = originalStates[attachmentID], case .idle = resultState {
                shouldOverwrite = false
            } else {
                shouldOverwrite = true
            }
            if shouldOverwrite && originalStates[attachmentID] != resultState {
                if resultState == .idle {
                    originalStates.removeValue(forKey: attachmentID)
                } else {
                    originalStates[attachmentID] = resultState
                }
                changesToEmit.append(
                    MumboOriginalDownloadStateChange(attachmentID: attachmentID, state: resultState)
                )
            }
        }
        changesToEmit.append(contentsOf: pumpEagerQueueLocked())
        lock.unlock()

        if !changesToEmit.isEmpty {
            notifyObservers(changesToEmit)
        }
    }

    /// Transitions `attachmentID` permanently (until cache clear) to `.expired`, deletes any
    /// stale cached disk/memory entries across all variants, cancels pending eager trackers,
    /// and notifies observers without triggering retries.
    public func markExpired(attachmentID: String, expectedEpoch: UInt64? = nil) {
        let attID = attachmentID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !attID.isEmpty else { return }
        var taskToCancel: Task<OriginalLoadResult, Error>?
        var shouldNotify = false
        lock.lock()
        if let expectedEpoch, epoch != expectedEpoch {
            lock.unlock()
            return
        }
        removeDiskEntryLocked(for: attID, deleteFile: true)
        let memoryKeysToRemove = memoryEntries.keys.filter { $0.attachmentID == attID }
        for key in memoryKeysToRemove {
            if let removed = memoryEntries.removeValue(forKey: key) {
                currentMemoryBytes = max(0, currentMemoryBytes - removed.byteCount)
            }
        }
        let reqKey = RequestKey(attachmentID: attID, variant: .original)
        if let req = inFlightRequests.removeValue(forKey: reqKey) {
            taskToCancel = req.task
        }
        queuedEagerIDs.remove(attID)
        eagerQueue.removeAll { $0.attachmentID == attID }
        if originalStates[attID] != .expired {
            originalStates[attID] = .expired
            shouldNotify = true
        }
        lock.unlock()
        taskToCancel?.cancel()
        if shouldNotify {
            notifyObservers([MumboOriginalDownloadStateChange(attachmentID: attID, state: .expired)])
        }
    }

    /// Maps download errors to concise, secret-free user-facing messages (never logs raw URLs or tokens).
    static func sanitizedFailureMessage(for error: Error) -> String {
        if let urlError = error as? URLError {
            switch urlError.code {
            case .timedOut:
                return "Request timed out"
            case .notConnectedToInternet, .networkConnectionLost:
                return "Network connection lost"
            case .cannotFindHost, .cannotConnectToHost, .dnsLookupFailed:
                return "Unable to reach server"
            default:
                return "Download failed"
            }
        }
        if error is MumboPreviewExportError {
            return "Could not save image locally"
        }
        return "Download failed"
    }

    private func notifyObservers(_ changes: [MumboOriginalDownloadStateChange]) {
        guard !changes.isEmpty else { return }
        lock.lock()
        let observers = Array(stateObservers.values)
        lock.unlock()
        guard !observers.isEmpty else { return }
        for change in changes {
            for observer in observers {
                observer(change)
            }
        }
    }

    // MARK: - Deterministic Cleanup

    /// Cancels all active prefetch tasks and clears memory and disk caches on channel switch.
    public func clearForChannelSwitch() {
        clearAll()
    }

    /// Cancels all active prefetch tasks and clears memory and disk caches on server switch.
    public func clearForServerSwitch() {
        clearAll()
    }

    /// Deterministically cancels all in-flight tasks, clears the eager download queue, advances the
    /// epoch so late responses never recreate files, empties memory LRU, and deletes the `0700`
    /// temp-disk directory and files.
    public func clearAll() {
        lock.lock()
        epoch &+= 1
        let tasksToCancel = inFlightRequests.values.map(\.task)
        inFlightRequests.removeAll()
        let trackerTasksToCancel = activeEagerEntries.values.map(\.task)
        activeEagerEntries.removeAll()
        eagerQueue.removeAll()
        queuedEagerIDs.removeAll()

        let clearedIDs = Set(originalStates.keys).union(diskEntries.keys)
        originalStates.removeAll()

        memoryEntries.removeAll()
        memoryOrder.removeAll()
        currentMemoryBytes = 0

        let fileURLs = diskEntries.values.map(\.fileURL)
        diskEntries.removeAll()
        diskOrder.removeAll()
        currentDiskBytes = 0

        let dirToRemove = directoryURL
        directoryURL = nil
        lock.unlock()

        for task in tasksToCancel {
            task.cancel()
        }
        for tracker in trackerTasksToCancel {
            tracker.cancel()
        }

        let fm = FileManager.default
        for url in fileURLs {
            try? fm.removeItem(at: url)
        }
        if let dirToRemove {
            try? fm.removeItem(at: dirToRemove)
        }

        if !clearedIDs.isEmpty {
            let changes = clearedIDs.map { MumboOriginalDownloadStateChange(attachmentID: $0, state: .idle) }
            notifyObservers(changes)
        }
    }

    /// Best-effort cleanup for abandoned `mumbo-ql-prefetch-*` directories left behind by a prior
    /// abnormal termination (never removes this instance's active directory).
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

    // MARK: - Internal Locked Helpers

    private func isEpochCurrent(_ expectedEpoch: UInt64) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return epoch == expectedEpoch
    }

    private func cancelAllInFlightTasks() {
        lock.lock()
        let tasks = inFlightRequests.values.map(\.task)
        inFlightRequests.removeAll()
        lock.unlock()
        for task in tasks {
            task.cancel()
        }
    }

    private func ensureDirectoryLocked() throws -> URL {
        let fm = FileManager.default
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

    private func promoteMemoryKeyLocked(_ key: MemoryCacheKey) {
        if let idx = memoryOrder.firstIndex(of: key) {
            memoryOrder.remove(at: idx)
        }
        memoryOrder.append(key)
    }

    private func evictMemoryIfNeededLocked() {
        while (currentMemoryBytes > maxMemoryBytes || memoryEntries.count > maxMemoryItems),
              !memoryOrder.isEmpty {
            let oldestKey = memoryOrder.removeFirst()
            if let removed = memoryEntries.removeValue(forKey: oldestKey) {
                currentMemoryBytes = max(0, currentMemoryBytes - removed.byteCount)
            }
        }
    }

    private func promoteDiskKeyLocked(_ attachmentID: String) {
        if let idx = diskOrder.firstIndex(of: attachmentID) {
            diskOrder.remove(at: idx)
        }
        diskOrder.append(attachmentID)
    }

    private func removeDiskEntryLocked(for attachmentID: String, deleteFile: Bool) {
        if let idx = diskOrder.firstIndex(of: attachmentID) {
            diskOrder.remove(at: idx)
        }
        if let removed = diskEntries.removeValue(forKey: attachmentID) {
            currentDiskBytes = max(0, currentDiskBytes - removed.byteCount)
            if deleteFile {
                try? FileManager.default.removeItem(at: removed.fileURL)
            }
        }
    }

    @discardableResult
    private func evictDiskIfNeededLocked() -> [String] {
        var evictedIDs: [String] = []
        while (currentDiskBytes > maxDiskBytes || diskEntries.count > maxDiskItems),
              !diskOrder.isEmpty {
            let oldestID = diskOrder.removeFirst()
            if let removed = diskEntries.removeValue(forKey: oldestID) {
                currentDiskBytes = max(0, currentDiskBytes - removed.byteCount)
                try? FileManager.default.removeItem(at: removed.fileURL)
                evictedIDs.append(oldestID)
            }
        }
        return evictedIDs
    }
}

// MARK: - Lightweight In-Memory Dimension Cache (Scroll-Jump Prevention)

/// Preserves resolved pixel dimensions across SwiftUI `LazyVStack` cell despawns so
/// re-entering image cards reserve their exact aspect-ratio height on frame 0 without
/// vertical scroll jumping or scrollbar length oscillation.
///
/// Entries are kept on memory warnings: 512 sizes take only a few tens of kilobytes, while
/// dropping them would collapse off-screen image rows and make the timeline jump.
@MainActor
public final class MumboAttachmentDimensionCache {
    public static let defaultMaxEntries = 512
    public static let shared = MumboAttachmentDimensionCache()

    private var cache: MumboBoundedLRUCache<String, CGSize>

    public var capacity: Int { cache.capacity }
    public var count: Int { cache.count }
    public var hits: Int { cache.hits }
    public var misses: Int { cache.misses }
    public var evictions: Int { cache.evictions }

    public init(maxEntries: Int = MumboAttachmentDimensionCache.defaultMaxEntries) {
        self.cache = MumboBoundedLRUCache(capacity: maxEntries)
    }

    public func record(_ size: CGSize, for attachmentID: String) {
        guard !attachmentID.isEmpty,
              size.width.isFinite, size.height.isFinite,
              size.width > 0, size.height > 0 else {
            return
        }
        cache.setValue(size, for: attachmentID)
    }

    public func size(for attachmentID: String) -> CGSize? {
        cache.value(for: attachmentID)
    }

    public func clearAll() {
        cache.removeAll()
    }
}

/// Remembers how each photo stack was last shown (Stack / Grid and the active photo), so a
/// `LazyVStack` row that is recycled off-screen comes back at the same height.
@MainActor
final class MumboPhotoStackPresentationCache {
    static let shared = MumboPhotoStackPresentationCache()

    private var cache: MumboBoundedLRUCache<[String], IMessagePhotoStackState>

    init(maxEntries: Int = 128) {
        self.cache = MumboBoundedLRUCache(capacity: maxEntries)
    }

    func record(_ state: IMessagePhotoStackState, for attachmentIDs: [String]) {
        guard state.isStackable else { return }
        cache.setValue(state, for: attachmentIDs)
    }

    func state(for attachmentIDs: [String]) -> IMessagePhotoStackState? {
        cache.value(for: attachmentIDs)
    }

    func clearAll() {
        cache.removeAll()
    }
}
