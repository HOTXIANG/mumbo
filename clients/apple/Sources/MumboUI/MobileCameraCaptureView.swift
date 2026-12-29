import AVFoundation
import Foundation
import MumboCore
import SwiftUI
#if os(iOS)
import UIKit
#endif

// MARK: - Design Tokens (Single Source of Truth for UI, Reference Spec & Tests)

public enum LivePhotoCameraTokens {
    public static let canvasHex: String = "#000000"
    public static let activePillGoldHex: String = "#FFD60A"
    public static let activePillInkHex: String = "#000000"

    public static let activePillGoldRGB: (Double, Double, Double) = (255.0 / 255.0, 214.0 / 255.0, 10.0 / 255.0)
    public static let activePillInkRGB: (Double, Double, Double) = (0.0, 0.0, 0.0)
    public static let inactivePillScrimOpacity: Double = 0.56
    public static let buttonScrimOpacity: Double = 0.58

    public static let hudButtonSize: CGFloat = 44
    public static let shutterOuterSize: CGFloat = 72
    public static let shutterOuterStroke: CGFloat = 4
    public static let shutterInnerSize: CGFloat = 58
    public static let focusReticleSize: CGFloat = 72
    public static let stagedBadgeInset: CGFloat = 4
    public static let maxZoomUpperCap: CGFloat = 10.0

    public static var activePillGoldColor: Color {
        Color(
            red: activePillGoldRGB.0,
            green: activePillGoldRGB.1,
            blue: activePillGoldRGB.2
        )
    }

    public static var activePillInkColor: Color {
        Color(
            red: activePillInkRGB.0,
            green: activePillInkRGB.1,
            blue: activePillInkRGB.2
        )
    }
}

// MARK: - Cross-Platform Pure State Machine & Policies

public enum LivePhotoCameraPhase: String, Equatable, Sendable {
    case idle
    case requestingPermission
    case viewfinder
    case capturing
    case review
    case confirmed
    case permissionDenied
    case cameraUnavailable
}

public enum LivePhotoCameraFlashMode: String, CaseIterable, Equatable, Sendable {
    case auto
    case on
    case off

    public func next() -> LivePhotoCameraFlashMode {
        switch self {
        case .auto: return .on
        case .on: return .off
        case .off: return .auto
        }
    }

    public var symbolName: String {
        switch self {
        case .auto: return "bolt.badge.automatic.fill"
        case .on: return "bolt.fill"
        case .off: return "bolt.slash.fill"
        }
    }

    public var localizationKey: String {
        switch self {
        case .auto: return "Flash Auto"
        case .on: return "Flash On"
        case .off: return "Flash Off"
        }
    }
}

public enum LivePhotoCameraLens: String, Equatable, Sendable {
    case back
    case front

    public func toggled() -> LivePhotoCameraLens {
        self == .back ? .front : .back
    }
}

public enum LivePhotoCompanionStripReason: String, Equatable, Sendable {
    case emptyData
    case unsupportedMIMEType
    case exceedsSizeLimit
    case exceedsDurationLimit
    case e2eeChannel
    case exportFailed
}

public enum LivePhotoCompanionValidationResult: Equatable, Sendable {
    case accepted(mimeType: String, byteCount: Int, durationMs: Int)
    case stripToStill(reason: LivePhotoCompanionStripReason)
}

public enum LivePhotoCompanionFileSizeCheckResult: Equatable, Sendable {
    case valid(byteCount: Int)
    case stripToStill(reason: LivePhotoCompanionStripReason)
}

public struct LivePhotoCapturePayload: Equatable, Sendable {
    public let stillData: Data
    public let filename: String
    public let liveVideoData: Data?
    public let liveVideoMIMEType: String

    public var isLivePhoto: Bool {
        liveVideoData?.isEmpty == false
    }

    public init(
        stillData: Data,
        filename: String,
        liveVideoData: Data? = nil,
        liveVideoMIMEType: String = "video/quicktime"
    ) {
        self.stillData = stillData
        self.filename = filename
        self.liveVideoData = liveVideoData
        self.liveVideoMIMEType = liveVideoMIMEType
    }
}

public struct LivePhotoCapturedDraft: Equatable, Sendable {
    public let stillData: Data
    public let filename: String
    public let companionVideoData: Data?
    public let companionVideoMIMEType: String
    public let companionVideoDurationMs: Int?
    public let tempVideoURL: URL?

    public var hasCompanionVideo: Bool {
        companionVideoData?.isEmpty == false
    }

    public init(
        stillData: Data,
        filename: String,
        companionVideoData: Data? = nil,
        companionVideoMIMEType: String = "video/quicktime",
        companionVideoDurationMs: Int? = nil,
        tempVideoURL: URL? = nil
    ) {
        self.stillData = stillData
        self.filename = filename
        self.companionVideoData = companionVideoData
        self.companionVideoMIMEType = companionVideoMIMEType
        self.companionVideoDurationMs = companionVideoDurationMs
        self.tempVideoURL = tempVideoURL
    }
}

public enum LivePhotoCaptureFinalizationDecision: Equatable, Sendable {
    case wait
    case failAndCleanupMovie
    case completeStillOnly
    case completeWithMovieCheck
}

/// Pure gesture state coordinator distinguishing short-tap toggle from press-and-hold
/// Live Photo preview in Review so lifting a finger never triggers a double AVPlayer mount.
public struct LivePhotoReviewPlaybackGestureState: Equatable, Sendable {
    public private(set) var didActivateLongPress: Bool = false

    public init() {}

    public mutating func handleTap(
        canPlay: Bool,
        playback: inout MumboLivePhotoPlaybackState,
        isVoiceCallActive: Bool,
        isAudioOutputMuted: Bool
    ) {
        guard canPlay, !didActivateLongPress else { return }
        if playback.isPlaying {
            playback.endPlayback()
        } else {
            playback.beginPlayback(
                isVoiceCallActive: isVoiceCallActive,
                isAudioOutputMuted: isAudioOutputMuted,
                isHoverTriggered: false
            )
        }
    }

    public mutating func handleLongPressHeld(
        canPlay: Bool,
        playback: inout MumboLivePhotoPlaybackState,
        isVoiceCallActive: Bool,
        isAudioOutputMuted: Bool
    ) {
        guard canPlay, !didActivateLongPress else { return }
        didActivateLongPress = true
        playback.beginPlayback(
            isVoiceCallActive: isVoiceCallActive,
            isAudioOutputMuted: isAudioOutputMuted,
            isHoverTriggered: false
        )
    }

    public mutating func handleLongPressEnded(playback: inout MumboLivePhotoPlaybackState) {
        guard didActivateLongPress else { return }
        didActivateLongPress = false
        playback.endPlayback()
    }

    public mutating func reset(playback: inout MumboLivePhotoPlaybackState) {
        didActivateLongPress = false
        playback.endPlayback()
    }
}

/// Offline-testable policy helpers for composer camera visibility, VoIP audio isolation,
/// companion video pre-flight validation, capture finalization, and staged thumbnail badges.
public enum LivePhotoCameraPolicy {
    public static let maxCompanionVideoBytes: Int = MumboAttachmentUploadLimits.maxLiveVideoBytes

    /// Returns `true` only when a non-nil preview layer and active capture device exist
    /// and either the layer changed or the device changed. Prevents creating an
    /// `AVCaptureDevice.RotationCoordinator` with `previewLayer: nil`.
    public static func shouldRebuildRotationCoordinator(
        hasActiveDevice: Bool,
        currentLayerID: ObjectIdentifier?,
        coordinatedLayerID: ObjectIdentifier?,
        deviceChanged: Bool = false
    ) -> Bool {
        guard hasActiveDevice, let currentLayerID else { return false }
        return deviceChanged || coordinatedLayerID != currentLayerID
    }

    /// Decides when a Live Photo capture can finalize so still-photo errors fail fast
    /// instead of stalling permanently waiting for an uncalled movie delegate callback.
    public static func captureFinalizationDecision(
        captureFinished: Bool,
        hasPhotoError: Bool,
        hasStillData: Bool,
        expectsLiveMovie: Bool,
        movieFinished: Bool,
        hasMovieError: Bool
    ) -> LivePhotoCaptureFinalizationDecision {
        guard captureFinished else { return .wait }
        if hasPhotoError || !hasStillData {
            return .failAndCleanupMovie
        }
        if expectsLiveMovie && !movieFinished {
            return .wait
        }
        if expectsLiveMovie {
            return hasMovieError ? .completeStillOnly : .completeWithMovieCheck
        }
        return .completeStillOnly
    }

    public static func showsTakePhotoMenuItem(isIOS: Bool, hasUploadImage: Bool) -> Bool {
        isIOS && hasUploadImage
    }

    public static func canUseTakePhotoMenuItem(
        isIOS: Bool,
        hasUploadImage: Bool,
        isJoined: Bool,
        isSending: Bool,
        remainingCapacity: Int
    ) -> Bool {
        showsTakePhotoMenuItem(isIOS: isIOS, hasUploadImage: hasUploadImage)
            && isJoined
            && !isSending
            && remainingCapacity > 0
    }

    /// Never attach an `.audio` input during an active LiveKit voice call, when mic
    /// permission is unavailable, or when Live Photo capture is disabled.
    public static func shouldAttachAudioInput(
        isVoiceCallActive: Bool,
        micAuthorized: Bool,
        isLivePhotoEnabled: Bool
    ) -> Bool {
        !isVoiceCallActive && micAuthorized && isLivePhotoEnabled
    }

    public static func showsVoiceCallAudioMutedHint(
        isVoiceCallActive: Bool,
        isLivePhotoEnabled: Bool
    ) -> Bool {
        isVoiceCallActive && isLivePhotoEnabled
    }

    /// Pre-checks a companion video file's byte count on disk using `URLResourceValues.fileSize`
    /// (falling back to `FileManager` attributes) before loading it into memory.
    /// Fails closed when missing, unreadable, non-regular, empty, or exceeding `maxBytes`.
    public static func precheckCompanionVideoFileSize(
        at url: URL,
        maxBytes: Int = maxCompanionVideoBytes
    ) -> LivePhotoCompanionFileSizeCheckResult {
        guard url.isFileURL else {
            return .stripToStill(reason: .emptyData)
        }
        let freshURL = URL(fileURLWithPath: url.path)
        var resolvedIsRegular: Bool?
        var resolvedSize: Int64?

        if let resourceValues = try? freshURL.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]) {
            resolvedIsRegular = resourceValues.isRegularFile
            if let size = resourceValues.fileSize {
                resolvedSize = Int64(size)
            }
        }

        if resolvedIsRegular == nil || resolvedSize == nil {
            if let attrs = try? FileManager.default.attributesOfItem(atPath: freshURL.path) {
                if resolvedIsRegular == nil, let fileType = attrs[.type] as? FileAttributeType {
                    resolvedIsRegular = (fileType == .typeRegular)
                }
                if resolvedSize == nil, let sizeNumber = attrs[.size] as? NSNumber {
                    resolvedSize = sizeNumber.int64Value
                }
            }
        }

        guard resolvedIsRegular != false else {
            return .stripToStill(reason: .emptyData)
        }
        guard let byteCount = resolvedSize, byteCount > 0 else {
            return .stripToStill(reason: .emptyData)
        }
        guard maxBytes > 0, byteCount <= Int64(maxBytes) else {
            return .stripToStill(reason: .exceedsSizeLimit)
        }
        return .valid(byteCount: Int(byteCount))
    }

    /// Pre-flights a Live Photo companion video against upload byte/duration caps and
    /// allowed MIME types. On failure, strips to still-only instead of blocking capture.
    public static func validateCompanionVideo(
        byteCount: Int,
        durationMs: Int?,
        mimeType: String,
        isEffectiveE2EEChannel: Bool = false,
        maxBytes: Int = maxCompanionVideoBytes,
        maxDurationMs: Int = MumboAttachmentUploadLimits.maxLiveVideoDurationMs
    ) -> LivePhotoCompanionValidationResult {
        if isEffectiveE2EEChannel {
            return .stripToStill(reason: .e2eeChannel)
        }
        guard byteCount > 0 else {
            return .stripToStill(reason: .emptyData)
        }
        let normalizedMIME = mimeType.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard MumboAttachmentUploadLimits.allowedLiveVideoMIMETypes.contains(normalizedMIME) else {
            return .stripToStill(reason: .unsupportedMIMEType)
        }
        guard byteCount <= maxBytes else {
            return .stripToStill(reason: .exceedsSizeLimit)
        }
        if let durationMs, durationMs > maxDurationMs {
            return .stripToStill(reason: .exceedsDurationLimit)
        }
        return .accepted(
            mimeType: normalizedMIME,
            byteCount: byteCount,
            durationMs: max(0, durationMs ?? 0)
        )
    }

    public static func validateCompanionVideo(
        data: Data,
        durationMs: Int?,
        mimeType: String,
        isEffectiveE2EEChannel: Bool = false,
        maxBytes: Int = maxCompanionVideoBytes,
        maxDurationMs: Int = MumboAttachmentUploadLimits.maxLiveVideoDurationMs
    ) -> LivePhotoCompanionValidationResult {
        validateCompanionVideo(
            byteCount: data.count,
            durationMs: durationMs,
            mimeType: mimeType,
            isEffectiveE2EEChannel: isEffectiveE2EEChannel,
            maxBytes: maxBytes,
            maxDurationMs: maxDurationMs
        )
    }

    /// Authoritative predicate for showing the compact `LIVE` badge on staged composer
    /// thumbnails. Once `.uploaded(attachment)` arrives, `attachment.isLivePhoto` wins.
    public static func shouldShowStagedLiveBadge(
        isQueuedLivePhoto: Bool,
        uploadedAttachment: MumboAttachment?
    ) -> Bool {
        uploadedAttachment?.isLivePhoto ?? isQueuedLivePhoto
    }
}

/// Pure, cross-platform state machine for the iOS/iPadOS composer Live Photo camera.
public struct LivePhotoCameraModel: Equatable, Sendable {
    public private(set) var phase: LivePhotoCameraPhase = .idle
    public private(set) var flashMode: LivePhotoCameraFlashMode
    public private(set) var lens: LivePhotoCameraLens
    public private(set) var isLivePhotoSupported: Bool
    public let isChannelE2EE: Bool
    public let isDirectMessage: Bool
    public private(set) var isVoiceCallActive: Bool
    public private(set) var isLivePhotoEnabled: Bool
    public private(set) var isCapturingTailFrames: Bool = false
    public private(set) var keepLivePhoto: Bool = false
    public private(set) var zoomFactor: CGFloat = 1.0
    public private(set) var capturedDraft: LivePhotoCapturedDraft?
    public private(set) var lastNoticeKey: String?
    public private(set) var confirmedPayload: LivePhotoCapturePayload?

    public var isEffectiveE2EEChannel: Bool {
        isChannelE2EE && !isDirectMessage
    }

    public var canToggleLivePhoto: Bool {
        isLivePhotoSupported && !isEffectiveE2EEChannel
    }

    public var shouldCaptureLivePhoto: Bool {
        canToggleLivePhoto && isLivePhotoEnabled
    }

    public var showsVoiceCallAudioMutedHint: Bool {
        LivePhotoCameraPolicy.showsVoiceCallAudioMutedHint(
            isVoiceCallActive: isVoiceCallActive,
            isLivePhotoEnabled: phase == .review ? (canKeepLivePhotoInReview && keepLivePhoto) : shouldCaptureLivePhoto
        )
    }

    public var canKeepLivePhotoInReview: Bool {
        phase == .review
            && !isEffectiveE2EEChannel
            && (capturedDraft?.hasCompanionVideo == true)
    }

    public init(
        isLivePhotoSupported: Bool = true,
        isChannelE2EE: Bool = false,
        isDirectMessage: Bool = false,
        isVoiceCallActive: Bool = false,
        initialFlashMode: LivePhotoCameraFlashMode = .auto,
        initialLens: LivePhotoCameraLens = .back
    ) {
        self.isLivePhotoSupported = isLivePhotoSupported
        self.isChannelE2EE = isChannelE2EE
        self.isDirectMessage = isDirectMessage
        self.isVoiceCallActive = isVoiceCallActive
        self.flashMode = initialFlashMode
        self.lens = initialLens
        self.isLivePhotoEnabled = isLivePhotoSupported && !(isChannelE2EE && !isDirectMessage)
        self.lastNoticeKey = (isChannelE2EE && !isDirectMessage)
            ? "Live Photo is disabled in end-to-end encrypted channels"
            : nil
    }

    public static func clampZoomFactor(
        _ factor: CGFloat,
        min minZoom: CGFloat = 1.0,
        max maxZoom: CGFloat = LivePhotoCameraTokens.maxZoomUpperCap,
        upperCap: CGFloat = LivePhotoCameraTokens.maxZoomUpperCap
    ) -> CGFloat {
        let safeMin = (minZoom.isFinite && minZoom >= 1.0) ? minZoom : 1.0
        let safeCap = (upperCap.isFinite && upperCap >= safeMin) ? upperCap : max(safeMin, LivePhotoCameraTokens.maxZoomUpperCap)
        let safeMax = (maxZoom.isFinite && maxZoom >= safeMin) ? min(maxZoom, safeCap) : safeMin
        guard factor.isFinite, factor > 0 else { return safeMin }
        return min(max(factor, safeMin), safeMax)
    }

    public mutating func beginPermissionCheck() {
        phase = .requestingPermission
    }

    public mutating func resolvePermission(authorized: Bool, cameraAvailable: Bool) {
        if !authorized {
            phase = .permissionDenied
            isCapturingTailFrames = false
        } else if !cameraAvailable {
            phase = .cameraUnavailable
            isCapturingTailFrames = false
        } else {
            phase = .viewfinder
        }
    }

    public mutating func markCameraUnavailable() {
        phase = .cameraUnavailable
        isCapturingTailFrames = false
    }

    public mutating func updateLivePhotoSupport(_ supported: Bool) {
        isLivePhotoSupported = supported
        if !supported || isEffectiveE2EEChannel {
            isLivePhotoEnabled = false
        }
    }

    public mutating func updateVoiceCallActive(_ active: Bool) {
        isVoiceCallActive = active
    }

    public mutating func cycleFlashMode() {
        flashMode = flashMode.next()
    }

    public mutating func flipLens() {
        lens = lens.toggled()
        zoomFactor = 1.0
    }

    public mutating func setZoomFactor(
        _ factor: CGFloat,
        min minZoom: CGFloat = 1.0,
        max maxZoom: CGFloat = LivePhotoCameraTokens.maxZoomUpperCap
    ) {
        zoomFactor = Self.clampZoomFactor(factor, min: minZoom, max: maxZoom)
    }

    public mutating func toggleLivePhotoEnabled() {
        guard canToggleLivePhoto else {
            isLivePhotoEnabled = false
            if isEffectiveE2EEChannel {
                lastNoticeKey = "Live Photo is disabled in end-to-end encrypted channels"
            }
            return
        }
        isLivePhotoEnabled.toggle()
        lastNoticeKey = nil
    }

    public mutating func beginCapture() {
        guard phase == .viewfinder else { return }
        phase = .capturing
        isCapturingTailFrames = shouldCaptureLivePhoto
        confirmedPayload = nil
        lastNoticeKey = isEffectiveE2EEChannel
            ? "Live Photo is disabled in end-to-end encrypted channels"
            : nil
    }

    public mutating func finishTailFrames() {
        isCapturingTailFrames = false
    }

    public mutating func completeCapture(
        stillData: Data,
        filename: String,
        companionVideoData: Data? = nil,
        companionVideoMIMEType: String = "video/quicktime",
        companionVideoDurationMs: Int? = nil,
        tempVideoURL: URL? = nil,
        stripReasonOverride: LivePhotoCompanionStripReason? = nil
    ) {
        isCapturingTailFrames = false
        var acceptedVideoData: Data?
        var acceptedMIME = "video/quicktime"
        var acceptedDurationMs: Int?
        var acceptedTempURL: URL?
        var noticeKey: String?

        if let stripReasonOverride {
            noticeKey = stripReasonOverride == .e2eeChannel
                ? "Live Photo is disabled in end-to-end encrypted channels"
                : "Live Photo could not be saved; still photo kept."
        } else if let companionVideoData {
            let validation = LivePhotoCameraPolicy.validateCompanionVideo(
                data: companionVideoData,
                durationMs: companionVideoDurationMs,
                mimeType: companionVideoMIMEType,
                isEffectiveE2EEChannel: isEffectiveE2EEChannel
            )
            switch validation {
            case let .accepted(mimeType, _, durationMs):
                acceptedVideoData = companionVideoData
                acceptedMIME = mimeType
                acceptedDurationMs = durationMs
                acceptedTempURL = tempVideoURL
            case let .stripToStill(reason):
                noticeKey = reason == .e2eeChannel
                    ? "Live Photo is disabled in end-to-end encrypted channels"
                    : "Live Photo could not be saved; still photo kept."
            }
        } else if isEffectiveE2EEChannel {
            noticeKey = "Live Photo is disabled in end-to-end encrypted channels"
        }

        capturedDraft = LivePhotoCapturedDraft(
            stillData: stillData,
            filename: filename,
            companionVideoData: acceptedVideoData,
            companionVideoMIMEType: acceptedMIME,
            companionVideoDurationMs: acceptedDurationMs,
            tempVideoURL: acceptedTempURL
        )
        keepLivePhoto = acceptedVideoData != nil
        lastNoticeKey = noticeKey
        phase = .review
    }

    public mutating func clearDraftTempVideoURL() {
        guard let draft = capturedDraft, draft.tempVideoURL != nil else { return }
        capturedDraft = LivePhotoCapturedDraft(
            stillData: draft.stillData,
            filename: draft.filename,
            companionVideoData: draft.companionVideoData,
            companionVideoMIMEType: draft.companionVideoMIMEType,
            companionVideoDurationMs: draft.companionVideoDurationMs,
            tempVideoURL: nil
        )
    }

    public mutating func failCapture(noticeKey: String? = nil) {
        isCapturingTailFrames = false
        capturedDraft = nil
        keepLivePhoto = false
        lastNoticeKey = noticeKey
        phase = .viewfinder
    }

    public mutating func toggleKeepLivePhoto() {
        guard canKeepLivePhotoInReview else { return }
        keepLivePhoto.toggle()
    }

    public mutating func setKeepLivePhoto(_ keep: Bool) {
        guard phase == .review else { return }
        keepLivePhoto = keep && canKeepLivePhotoInReview
    }

    public mutating func retake() {
        isCapturingTailFrames = false
        capturedDraft = nil
        keepLivePhoto = false
        confirmedPayload = nil
        lastNoticeKey = isEffectiveE2EEChannel
            ? "Live Photo is disabled in end-to-end encrypted channels"
            : nil
        phase = .viewfinder
    }

    @discardableResult
    public mutating func confirm() -> LivePhotoCapturePayload? {
        guard phase == .review, let draft = capturedDraft else { return nil }
        let includeLive = keepLivePhoto && !isEffectiveE2EEChannel && draft.hasCompanionVideo
        let payload = LivePhotoCapturePayload(
            stillData: draft.stillData,
            filename: draft.filename,
            liveVideoData: includeLive ? draft.companionVideoData : nil,
            liveVideoMIMEType: includeLive ? draft.companionVideoMIMEType : "video/quicktime"
        )
        confirmedPayload = payload
        phase = .confirmed
        return payload
    }

    public mutating func dismiss() {
        isCapturingTailFrames = false
        capturedDraft = nil
        keepLivePhoto = false
        confirmedPayload = nil
        phase = .idle
    }
}

// MARK: - Scoped 0700/0600 Temp File Store for Captured Live Photo Clips

/// Creates unique temporary `.mov` paths inside a `0700` subdirectory under
/// `FileManager.default.temporaryDirectory`, applies `0600` file permissions once written,
/// and deletes files deterministically on cleanup or `deinit`.
public final class LivePhotoCaptureTempStore: @unchecked Sendable {
    private let lock = NSLock()
    private let baseDirectory: URL
    private var directoryURL: URL?
    private var trackedURLs: Set<URL> = []

    public init(baseDirectory: URL = FileManager.default.temporaryDirectory) {
        self.baseDirectory = baseDirectory
    }

    deinit {
        cleanupAll()
    }

    public var trackedFileCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return trackedURLs.count
    }

    public var currentDirectoryURL: URL? {
        lock.lock()
        defer { lock.unlock() }
        return directoryURL
    }

    /// Generates a unique, non-existent file URL inside a `0700` temp directory for
    /// `AVCapturePhotoSettings.livePhotoMovieFileURL`.
    public func makeCaptureMovieURL(ext: String = "mov") throws -> URL {
        let fm = FileManager.default
        let safeExt = ext.lowercased() == "mp4" ? "mp4" : "mov"

        lock.lock()
        defer { lock.unlock() }

        let dir: URL
        if let existing = directoryURL, fm.fileExists(atPath: existing.path) {
            dir = existing
        } else {
            let newDir = baseDirectory.appendingPathComponent(
                "mumbo-cam-live-\(UUID().uuidString.lowercased())",
                isDirectory: true
            )
            try fm.createDirectory(
                at: newDir,
                withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700]
            )
            try? fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: newDir.path)
            directoryURL = newDir
            dir = newDir
        }

        let fileURL = dir.appendingPathComponent("capture-\(UUID().uuidString.lowercased()).\(safeExt)")
        trackedURLs.insert(fileURL)
        return fileURL
    }

    /// Applies `0600` POSIX permissions to a written temporary capture file.
    public func sealFile(at url: URL) {
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    }

    public func cleanupCaptureURL(_ url: URL?) {
        guard let url else { return }
        lock.lock()
        trackedURLs.remove(url)
        lock.unlock()
        try? FileManager.default.removeItem(at: url)
    }

    public func cleanupAll() {
        lock.lock()
        let dir = directoryURL
        let urls = Array(trackedURLs)
        directoryURL = nil
        trackedURLs.removeAll()
        lock.unlock()

        let fm = FileManager.default
        for url in urls {
            try? fm.removeItem(at: url)
        }
        if let dir {
            try? fm.removeItem(at: dir)
        }
    }

    public static func removeTemporaryFile(at url: URL?) {
        guard let url else { return }
        try? FileManager.default.removeItem(at: url)
    }
}

// MARK: - iOS / iPadOS Native AVFoundation Camera & SwiftUI UI

#if os(iOS)
private struct PendingLivePhotoCapture {
    var stillData: Data?
    var filename: String
    var movieURL: URL?
    var movieDurationMs: Int?
    var movieError: Error?
    var photoError: Error?
    var expectsLiveMovie: Bool
    var movieFinished: Bool = false
    var captureFinished: Bool = false
}

/// Lock-protected registry so capture entries are registered synchronously before
/// `AVCapturePhotoOutput.capturePhoto` and safely updated from delegate callbacks.
private final class PendingLivePhotoCaptureRegistry: @unchecked Sendable {
    private let lock = NSLock()
    private var entries: [Int64: PendingLivePhotoCapture] = [:]

    func insert(_ id: Int64, capture: PendingLivePhotoCapture) {
        lock.lock()
        entries[id] = capture
        lock.unlock()
    }

    @discardableResult
    func updatePhoto(id: Int64, data: Data?, error: Error?, isHEIC: Bool) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard var entry = entries[id] else { return false }
        entry.stillData = data
        entry.photoError = error
        if isHEIC && !entry.filename.lowercased().hasSuffix(".heic") {
            let stem = (entry.filename as NSString).deletingPathExtension
            entry.filename = "\(stem).heic"
        }
        entries[id] = entry
        return true
    }

    func updateMovieAndCheckFinalization(
        id: Int64,
        movieURL: URL,
        durationMs: Int?,
        error: Error?
    ) -> (found: Bool, readyToFinalize: PendingLivePhotoCapture?, decision: LivePhotoCaptureFinalizationDecision) {
        lock.lock()
        defer { lock.unlock() }
        guard var entry = entries[id] else {
            return (false, nil, .wait)
        }
        entry.movieURL = movieURL
        entry.movieDurationMs = durationMs
        entry.movieError = error
        entry.movieFinished = true
        let decision = LivePhotoCameraPolicy.captureFinalizationDecision(
            captureFinished: entry.captureFinished,
            hasPhotoError: entry.photoError != nil,
            hasStillData: entry.stillData?.isEmpty == false,
            expectsLiveMovie: entry.expectsLiveMovie,
            movieFinished: entry.movieFinished,
            hasMovieError: entry.movieError != nil
        )
        if decision == .wait {
            entries[id] = entry
            return (true, nil, .wait)
        }
        entries.removeValue(forKey: id)
        return (true, entry, decision)
    }

    func markCaptureFinishedAndCheckFinalization(
        id: Int64,
        error: Error?
    ) -> (readyToFinalize: PendingLivePhotoCapture?, decision: LivePhotoCaptureFinalizationDecision) {
        lock.lock()
        defer { lock.unlock() }
        guard var entry = entries[id] else { return (nil, .wait) }
        entry.captureFinished = true
        if error != nil && entry.photoError == nil {
            entry.photoError = error
        }
        let decision = LivePhotoCameraPolicy.captureFinalizationDecision(
            captureFinished: entry.captureFinished,
            hasPhotoError: entry.photoError != nil,
            hasStillData: entry.stillData?.isEmpty == false,
            expectsLiveMovie: entry.expectsLiveMovie,
            movieFinished: entry.movieFinished,
            hasMovieError: entry.movieError != nil
        )
        if decision == .wait {
            entries[id] = entry
            return (nil, .wait)
        }
        entries.removeValue(forKey: id)
        return (entry, decision)
    }

    func removeAllMovieURLs() -> [URL] {
        lock.lock()
        let urls = entries.values.compactMap(\.movieURL)
        entries.removeAll()
        lock.unlock()
        return urls
    }
}

@MainActor
private final class IOSLivePhotoCameraController: NSObject, ObservableObject {
    @Published var model: LivePhotoCameraModel
    @Published var previewImage: UIImage?
    @Published var isShowingFocusReticle: Bool = false
    @Published var focusPointInView: CGPoint = .zero
    private var previewRotationAngle: CGFloat = 0

    let captureSession = AVCaptureSession()
    let tempStore = LivePhotoCaptureTempStore()

    private(set) var isVoiceCallActive: Bool
    private let sessionQueue = DispatchQueue(label: "mumbo.ios.camera.session")
    private let photoOutput = AVCapturePhotoOutput()
    private let pendingRegistry = PendingLivePhotoCaptureRegistry()

    private var videoDeviceInput: AVCaptureDeviceInput?
    private var audioDeviceInput: AVCaptureDeviceInput?
    private var activeVideoDevice: AVCaptureDevice?
    private var rotationCoordinator: AVCaptureDevice.RotationCoordinator?
    private var previewAngleObservation: NSKeyValueObservation?
    private var captureAngleObservation: NSKeyValueObservation?
    private weak var coordinatedPreviewLayer: AVCaptureVideoPreviewLayer?
    private var coordinatedDeviceID: String?
    private var currentCaptureAngle: CGFloat = 0
    private var isSessionConfigured: Bool = false
    private var isSessionRunning: Bool = false
    private var activeZoomBaseline: CGFloat?
    private var focusHideTask: Task<Void, Never>?
    private weak var activePreviewLayer: AVCaptureVideoPreviewLayer?

    init(
        isVoiceCallActive: Bool,
        isChannelE2EE: Bool,
        isDirectMessage: Bool
    ) {
        self.isVoiceCallActive = isVoiceCallActive
        self.model = LivePhotoCameraModel(
            isLivePhotoSupported: false,
            isChannelE2EE: isChannelE2EE,
            isDirectMessage: isDirectMessage,
            isVoiceCallActive: isVoiceCallActive
        )
        super.init()
        // Never allow AVCaptureSession to reconfigure or duck LiveKit's VoIP audio session.
        captureSession.automaticallyConfiguresApplicationAudioSession = false
        captureSession.usesApplicationAudioSession = true
    }

    deinit {
        focusHideTask?.cancel()
        previewAngleObservation?.invalidate()
        captureAngleObservation?.invalidate()
        let session = captureSession
        let store = tempStore
        sessionQueue.async {
            if session.isRunning {
                session.stopRunning()
            }
            store.cleanupAll()
        }
    }

    func attachPreviewLayer(_ layer: AVCaptureVideoPreviewLayer) {
        activePreviewLayer = layer
        if layer.session !== captureSession {
            layer.session = captureSession
        }
        if layer.videoGravity != .resizeAspectFill {
            layer.videoGravity = .resizeAspectFill
        }
        rebuildRotationCoordinatorIfNeeded()
        if let connection = layer.connection,
           connection.isVideoRotationAngleSupported(previewRotationAngle) {
            connection.videoRotationAngle = previewRotationAngle
        }
    }

    func updateVoiceCallActive(_ active: Bool) {
        guard isVoiceCallActive != active || model.isVoiceCallActive != active else { return }
        isVoiceCallActive = active
        model.updateVoiceCallActive(active)
        reconcileAudioInputIfNeeded()
    }

    func start() {
        model.beginPermissionCheck()
        let videoStatus = AVCaptureDevice.authorizationStatus(for: .video)
        switch videoStatus {
        case .authorized:
            configureAndStartSession(initialLens: model.lens)
        case .notDetermined:
            AVCaptureDevice.requestAccess(for: .video) { [weak self] granted in
                Task { @MainActor in
                    guard let self else { return }
                    if granted {
                        self.configureAndStartSession(initialLens: self.model.lens)
                    } else {
                        self.model.resolvePermission(authorized: false, cameraAvailable: false)
                    }
                }
            }
        case .denied, .restricted:
            model.resolvePermission(authorized: false, cameraAvailable: false)
        @unknown default:
            model.resolvePermission(authorized: false, cameraAvailable: false)
        }
    }

    func stop() {
        focusHideTask?.cancel()
        let session = captureSession
        sessionQueue.async { [weak self] in
            if session.isRunning {
                session.stopRunning()
            }
            Task { @MainActor in
                self?.isSessionRunning = false
            }
        }
    }

    func resumeIfNeeded() {
        guard model.phase == .viewfinder else { return }
        guard AVCaptureDevice.authorizationStatus(for: .video) == .authorized else {
            model.resolvePermission(authorized: false, cameraAvailable: false)
            return
        }
        let session = captureSession
        sessionQueue.async { [weak self] in
            guard let self, self.isSessionConfigured else { return }
            if !session.isRunning {
                session.startRunning()
            }
            let running = session.isRunning
            Task { @MainActor in
                self.isSessionRunning = running
                if !running {
                    self.model.markCameraUnavailable()
                }
            }
        }
    }

    func handleBackgroundTransition() {
        stop()
        tempStore.cleanupAll()
        model.clearDraftTempVideoURL()
        if model.phase == .capturing {
            model.failCapture(noticeKey: nil)
        }
    }

    func toggleLivePhoto() {
        model.toggleLivePhotoEnabled()
        InteractionFeedback.cancel()
        reconcileAudioInputIfNeeded()
    }

    func cycleFlash() {
        model.cycleFlashMode()
        InteractionFeedback.cancel()
    }

    func flipCamera() {
        guard model.phase == .viewfinder else { return }
        model.flipLens()
        InteractionFeedback.action()
        let targetLens = model.lens
        sessionQueue.async { [weak self] in
            guard let self, self.isSessionConfigured else { return }
            self.activeZoomBaseline = nil
            self.reconfigureVideoInput(for: targetLens)
        }
    }

    func focus(at layerPoint: CGPoint) {
        guard model.phase == .viewfinder,
              let previewLayer = activePreviewLayer else { return }
        let devicePoint = previewLayer.captureDevicePointConverted(fromLayerPoint: layerPoint)
        focusPointInView = layerPoint
        isShowingFocusReticle = true
        focusHideTask?.cancel()
        focusHideTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 1_100_000_000)
            guard !Task.isCancelled else { return }
            self?.isShowingFocusReticle = false
        }

        sessionQueue.async { [weak self] in
            guard let device = self?.videoDeviceInput?.device else { return }
            do {
                try device.lockForConfiguration()
                if device.isFocusPointOfInterestSupported {
                    device.focusPointOfInterest = devicePoint
                    if device.isFocusModeSupported(.autoFocus) {
                        device.focusMode = .autoFocus
                    }
                }
                if device.isExposurePointOfInterestSupported {
                    device.exposurePointOfInterest = devicePoint
                    if device.isExposureModeSupported(.autoExpose) {
                        device.exposureMode = .autoExpose
                    }
                }
                device.unlockForConfiguration()
            } catch {
                // Ignore transient hardware lock failures.
            }
        }
    }

    func updateZoom(magnification: CGFloat) {
        guard model.phase == .viewfinder else { return }
        sessionQueue.async { [weak self] in
            guard let self, let device = self.videoDeviceInput?.device else { return }
            if self.activeZoomBaseline == nil {
                self.activeZoomBaseline = device.videoZoomFactor
            }
            let proposed = (self.activeZoomBaseline ?? device.videoZoomFactor) * magnification
            let minZoom = device.minAvailableVideoZoomFactor
            let maxZoom = device.maxAvailableVideoZoomFactor
            let clamped = LivePhotoCameraModel.clampZoomFactor(proposed, min: minZoom, max: maxZoom)
            do {
                try device.lockForConfiguration()
                device.videoZoomFactor = clamped
                device.unlockForConfiguration()
                Task { @MainActor in
                    self.model.setZoomFactor(clamped, min: minZoom, max: maxZoom)
                }
            } catch {
                // Ignore transient lock failures.
            }
        }
    }

    func endZoomGesture() {
        sessionQueue.async { [weak self] in
            self?.activeZoomBaseline = nil
        }
    }

    func capturePhoto() {
        guard model.phase == .viewfinder else { return }
        model.beginCapture()
        InteractionFeedback.action()

        let requestedFlash = model.flashMode
        let shouldCaptureLive = model.shouldCaptureLivePhoto

        sessionQueue.async { [weak self] in
            guard let self, self.isSessionConfigured, self.isSessionRunning else {
                Task { @MainActor in
                    self?.model.failCapture(noticeKey: "Camera unavailable")
                }
                return
            }

            if let connection = self.photoOutput.connection(with: .video),
               connection.isVideoRotationAngleSupported(self.currentCaptureAngle) {
                connection.videoRotationAngle = self.currentCaptureAngle
            }

            let settings: AVCapturePhotoSettings
            if self.photoOutput.availablePhotoCodecTypes.contains(.hevc) {
                settings = AVCapturePhotoSettings(format: [AVVideoCodecKey: AVVideoCodecType.hevc])
            } else {
                settings = AVCapturePhotoSettings()
            }

            let desiredAVFlash: AVCaptureDevice.FlashMode
            switch requestedFlash {
            case .auto: desiredAVFlash = .auto
            case .on: desiredAVFlash = .on
            case .off: desiredAVFlash = .off
            }
            if self.photoOutput.supportedFlashModes.contains(desiredAVFlash) {
                settings.flashMode = desiredAVFlash
            } else if self.photoOutput.supportedFlashModes.contains(.off) {
                settings.flashMode = .off
            }

            settings.photoQualityPrioritization = self.photoOutput.maxPhotoQualityPrioritization == .speed
                ? .speed
                : .balanced

            var movieURL: URL?
            var expectsLive = false
            if shouldCaptureLive && self.photoOutput.isLivePhotoCaptureEnabled {
                do {
                    let url = try self.tempStore.makeCaptureMovieURL(ext: "mov")
                    settings.livePhotoMovieFileURL = url
                    movieURL = url
                    expectsLive = true
                } catch {
                    expectsLive = false
                }
            }

            let ext = self.photoOutput.availablePhotoCodecTypes.contains(.hevc) ? "heic" : "jpg"
            let filename = "photo-\(UUID().uuidString.prefix(8).lowercased()).\(ext)"
            let uniqueID = settings.uniqueID
            // Register synchronously before capturePhoto so fast delegate callbacks never drop state.
            self.pendingRegistry.insert(
                uniqueID,
                capture: PendingLivePhotoCapture(
                    stillData: nil,
                    filename: filename,
                    movieURL: movieURL,
                    expectsLiveMovie: expectsLive
                )
            )

            self.photoOutput.capturePhoto(with: settings, delegate: self)
        }
    }

    func retake() {
        let oldURL = model.capturedDraft?.tempVideoURL
        defer { tempStore.cleanupCaptureURL(oldURL) }
        previewImage = nil
        model.retake()
        InteractionFeedback.cancel()
    }

    func confirmPayload() -> LivePhotoCapturePayload? {
        let oldURL = model.capturedDraft?.tempVideoURL
        defer {
            tempStore.cleanupCaptureURL(oldURL)
            model.clearDraftTempVideoURL()
        }
        return model.confirm()
    }

    func cancelAndCleanup() {
        let pendingURLs = pendingRegistry.removeAllMovieURLs()
        defer {
            for url in pendingURLs {
                tempStore.cleanupCaptureURL(url)
            }
            tempStore.cleanupAll()
        }
        stop()
        previewImage = nil
        model.dismiss()
    }

    private func configureAndStartSession(initialLens: LivePhotoCameraLens) {
        let wantLiveAudio = LivePhotoCameraPolicy.shouldAttachAudioInput(
            isVoiceCallActive: isVoiceCallActive,
            micAuthorized: AVCaptureDevice.authorizationStatus(for: .audio) == .authorized,
            isLivePhotoEnabled: !model.isEffectiveE2EEChannel
        )
        sessionQueue.async { [weak self] in
            guard let self else { return }
            if !self.isSessionConfigured {
                self.captureSession.automaticallyConfiguresApplicationAudioSession = false
                self.captureSession.usesApplicationAudioSession = true
                self.captureSession.beginConfiguration()
                if self.captureSession.canSetSessionPreset(.photo) {
                    self.captureSession.sessionPreset = .photo
                }

                guard let device = self.bestCameraDevice(for: initialLens),
                      let input = try? AVCaptureDeviceInput(device: device),
                      self.captureSession.canAddInput(input) else {
                    self.captureSession.commitConfiguration()
                    Task { @MainActor in
                        self.model.resolvePermission(authorized: true, cameraAvailable: false)
                    }
                    return
                }

                self.captureSession.addInput(input)
                self.videoDeviceInput = input

                guard self.captureSession.canAddOutput(self.photoOutput) else {
                    self.captureSession.commitConfiguration()
                    Task { @MainActor in
                        self.model.resolvePermission(authorized: true, cameraAvailable: false)
                    }
                    return
                }
                self.captureSession.addOutput(self.photoOutput)
                self.photoOutput.maxPhotoQualityPrioritization = .quality
                let liveSupported = self.photoOutput.isLivePhotoCaptureSupported
                if liveSupported {
                    self.photoOutput.isLivePhotoCaptureEnabled = true
                    if wantLiveAudio {
                        self.attachAudioInputIfAvailableLocked()
                    }
                }
                self.captureSession.commitConfiguration()
                self.isSessionConfigured = true

                Task { @MainActor in
                    self.activeVideoDevice = device
                    self.rebuildRotationCoordinatorIfNeeded()
                    self.model.updateLivePhotoSupport(liveSupported)
                    self.reconcileAudioInputIfNeeded()
                }
            }

            if !self.captureSession.isRunning {
                self.captureSession.startRunning()
            }
            let running = self.captureSession.isRunning
            let liveSupported = self.photoOutput.isLivePhotoCaptureSupported && self.photoOutput.isLivePhotoCaptureEnabled
            Task { @MainActor in
                self.isSessionRunning = running
                self.model.updateLivePhotoSupport(liveSupported)
                self.model.resolvePermission(authorized: true, cameraAvailable: running)
            }
        }
    }

    private func reconcileAudioInputIfNeeded() {
        let shouldAttach = LivePhotoCameraPolicy.shouldAttachAudioInput(
            isVoiceCallActive: isVoiceCallActive,
            micAuthorized: AVCaptureDevice.authorizationStatus(for: .audio) == .authorized,
            isLivePhotoEnabled: model.shouldCaptureLivePhoto
        )
        sessionQueue.async { [weak self] in
            guard let self, self.isSessionConfigured else { return }
            let needsAttach = shouldAttach && self.audioDeviceInput == nil
            let needsRemove = !shouldAttach && self.audioDeviceInput != nil
            guard needsAttach || needsRemove else { return }
            self.captureSession.beginConfiguration()
            if needsAttach {
                self.attachAudioInputIfAvailableLocked()
            } else if let existing = self.audioDeviceInput {
                self.captureSession.removeInput(existing)
                self.audioDeviceInput = nil
            }
            self.captureSession.commitConfiguration()
        }
    }

    private func attachAudioInputIfAvailableLocked() {
        guard audioDeviceInput == nil,
              let micDevice = AVCaptureDevice.default(for: .audio),
              let micInput = try? AVCaptureDeviceInput(device: micDevice),
              captureSession.canAddInput(micInput) else {
            return
        }
        captureSession.addInput(micInput)
        audioDeviceInput = micInput
    }

    private func reconfigureVideoInput(for lens: LivePhotoCameraLens) {
        guard let nextDevice = bestCameraDevice(for: lens),
              let nextInput = try? AVCaptureDeviceInput(device: nextDevice) else {
            return
        }
        captureSession.beginConfiguration()
        if let current = videoDeviceInput {
            captureSession.removeInput(current)
        }
        if captureSession.canAddInput(nextInput) {
            captureSession.addInput(nextInput)
            videoDeviceInput = nextInput
        } else if let current = videoDeviceInput, captureSession.canAddInput(current) {
            captureSession.addInput(current)
        }
        let liveSupported = photoOutput.isLivePhotoCaptureSupported
        if liveSupported && !photoOutput.isLivePhotoCaptureEnabled {
            photoOutput.isLivePhotoCaptureEnabled = true
        }
        captureSession.commitConfiguration()
        if let active = videoDeviceInput?.device {
            do {
                try active.lockForConfiguration()
                active.videoZoomFactor = LivePhotoCameraModel.clampZoomFactor(
                    1.0,
                    min: active.minAvailableVideoZoomFactor,
                    max: active.maxAvailableVideoZoomFactor
                )
                active.unlockForConfiguration()
            } catch {
                // Ignore transient hardware lock failures on lens switch.
            }
            let finalLiveSupported = photoOutput.isLivePhotoCaptureSupported && photoOutput.isLivePhotoCaptureEnabled
            Task { @MainActor in
                self.activeVideoDevice = active
                self.rebuildRotationCoordinatorIfNeeded()
                self.model.updateLivePhotoSupport(finalLiveSupported)
            }
        } else {
            let finalLiveSupported = photoOutput.isLivePhotoCaptureSupported && photoOutput.isLivePhotoCaptureEnabled
            Task { @MainActor in
                self.model.updateLivePhotoSupport(finalLiveSupported)
            }
        }
    }

    private func bestCameraDevice(for lens: LivePhotoCameraLens) -> AVCaptureDevice? {
        let position: AVCaptureDevice.Position = lens == .front ? .front : .back
        return AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: position)
            ?? AVCaptureDevice.default(for: .video)
    }

    private func rebuildRotationCoordinatorIfNeeded() {
        let device = activeVideoDevice
        let layer = activePreviewLayer
        let currentLayerID = layer.map(ObjectIdentifier.init)
        let coordinatedLayerID = coordinatedPreviewLayer.map(ObjectIdentifier.init)
        let deviceChanged = (device?.uniqueID != coordinatedDeviceID)
        guard LivePhotoCameraPolicy.shouldRebuildRotationCoordinator(
            hasActiveDevice: device != nil,
            currentLayerID: currentLayerID,
            coordinatedLayerID: coordinatedLayerID,
            deviceChanged: deviceChanged
        ), let device, let layer else {
            return
        }
        previewAngleObservation?.invalidate()
        captureAngleObservation?.invalidate()
        let coordinator = AVCaptureDevice.RotationCoordinator(device: device, previewLayer: layer)
        rotationCoordinator = coordinator
        coordinatedPreviewLayer = layer
        coordinatedDeviceID = device.uniqueID
        applyPreviewRotationAngle(coordinator.videoRotationAngleForHorizonLevelPreview)
        currentCaptureAngle = coordinator.videoRotationAngleForHorizonLevelCapture
        previewAngleObservation = coordinator.observe(
            \.videoRotationAngleForHorizonLevelPreview,
            options: [.new]
        ) { [weak self] coord, _ in
            Task { @MainActor in
                self?.applyPreviewRotationAngle(coord.videoRotationAngleForHorizonLevelPreview)
            }
        }
        captureAngleObservation = coordinator.observe(
            \.videoRotationAngleForHorizonLevelCapture,
            options: [.new]
        ) { [weak self] coord, _ in
            Task { @MainActor in
                self?.currentCaptureAngle = coord.videoRotationAngleForHorizonLevelCapture
            }
        }
    }

    private func applyPreviewRotationAngle(_ angle: CGFloat) {
        previewRotationAngle = angle
        if let connection = activePreviewLayer?.connection,
           connection.isVideoRotationAngleSupported(angle) {
            connection.videoRotationAngle = angle
        }
    }

    private func finalizeCapture(
        _ pending: PendingLivePhotoCapture,
        decision: LivePhotoCaptureFinalizationDecision
    ) {
        switch decision {
        case .wait:
            return
        case .failAndCleanupMovie:
            tempStore.cleanupCaptureURL(pending.movieURL)
            model.failCapture(noticeKey: "Camera unavailable")
            return
        case .completeStillOnly:
            guard let stillData = pending.stillData, !stillData.isEmpty else {
                tempStore.cleanupCaptureURL(pending.movieURL)
                model.failCapture(noticeKey: "Camera unavailable")
                return
            }
            defer { tempStore.cleanupCaptureURL(pending.movieURL) }
            previewImage = UIImage(data: stillData)
            if pending.expectsLiveMovie && pending.movieError != nil {
                model.completeCapture(
                    stillData: stillData,
                    filename: pending.filename,
                    companionVideoData: nil,
                    stripReasonOverride: .exportFailed
                )
            } else {
                model.completeCapture(
                    stillData: stillData,
                    filename: pending.filename,
                    companionVideoData: nil
                )
            }
            return
        case .completeWithMovieCheck:
            guard let stillData = pending.stillData, !stillData.isEmpty else {
                tempStore.cleanupCaptureURL(pending.movieURL)
                model.failCapture(noticeKey: "Camera unavailable")
                return
            }
            previewImage = UIImage(data: stillData)
            guard let movieURL = pending.movieURL else {
                model.completeCapture(
                    stillData: stillData,
                    filename: pending.filename,
                    companionVideoData: nil,
                    stripReasonOverride: .emptyData
                )
                return
            }
            tempStore.sealFile(at: movieURL)
            let durationMs = pending.movieDurationMs
            let filename = pending.filename
            let isEffectiveE2EE = model.isEffectiveE2EEChannel
            Task { @MainActor [weak self] in
                enum MovieLoadOutcome: Sendable {
                    case loaded(Data)
                    case stripped(LivePhotoCompanionStripReason)
                }
                let outcome: MovieLoadOutcome = await Task.detached(priority: .userInitiated) {
                    if isEffectiveE2EE {
                        return .stripped(.e2eeChannel)
                    }
                    switch LivePhotoCameraPolicy.precheckCompanionVideoFileSize(at: movieURL) {
                    case let .stripToStill(reason):
                        return .stripped(reason)
                    case .valid:
                        guard let data = try? Data(contentsOf: movieURL) else {
                            return .stripped(.emptyData)
                        }
                        return .loaded(data)
                    }
                }.value
                guard let self else {
                    LivePhotoCaptureTempStore.removeTemporaryFile(at: movieURL)
                    return
                }
                guard self.model.phase == .capturing else {
                    self.tempStore.cleanupCaptureURL(movieURL)
                    return
                }
                switch outcome {
                case let .stripped(reason):
                    defer { self.tempStore.cleanupCaptureURL(movieURL) }
                    self.model.completeCapture(
                        stillData: stillData,
                        filename: filename,
                        companionVideoData: nil,
                        stripReasonOverride: reason
                    )
                case let .loaded(movieData):
                    let validation = LivePhotoCameraPolicy.validateCompanionVideo(
                        data: movieData,
                        durationMs: durationMs,
                        mimeType: "video/quicktime",
                        isEffectiveE2EEChannel: isEffectiveE2EE
                    )
                    if case .accepted = validation {
                        self.model.completeCapture(
                            stillData: stillData,
                            filename: filename,
                            companionVideoData: movieData,
                            companionVideoMIMEType: "video/quicktime",
                            companionVideoDurationMs: durationMs,
                            tempVideoURL: movieURL
                        )
                    } else {
                        defer { self.tempStore.cleanupCaptureURL(movieURL) }
                        let reason: LivePhotoCompanionStripReason
                        if case let .stripToStill(r) = validation {
                            reason = r
                        } else {
                            reason = .emptyData
                        }
                        self.model.completeCapture(
                            stillData: stillData,
                            filename: filename,
                            companionVideoData: nil,
                            stripReasonOverride: reason
                        )
                    }
                }
            }
        }
    }
}

extension IOSLivePhotoCameraController: AVCapturePhotoCaptureDelegate {
    nonisolated func photoOutput(
        _ output: AVCapturePhotoOutput,
        didFinishProcessingPhoto photo: AVCapturePhoto,
        error: Error?
    ) {
        let uniqueID = photo.resolvedSettings.uniqueID
        let data = photo.fileDataRepresentation()
        let isHEIC = photo.resolvedSettings.photoDimensions.width > 0
            && (photo.metadata["UTI"] as? String)?.lowercased().contains("heic") == true
        pendingRegistry.updatePhoto(id: uniqueID, data: data, error: error, isHEIC: isHEIC)
    }

    nonisolated func photoOutput(
        _ output: AVCapturePhotoOutput,
        didFinishRecordingLivePhotoMovieForEventualFileAt outputFileURL: URL,
        resolvedSettings: AVCaptureResolvedPhotoSettings
    ) {
        Task { @MainActor [weak self] in
            self?.model.finishTailFrames()
        }
    }

    nonisolated func photoOutput(
        _ output: AVCapturePhotoOutput,
        didFinishProcessingLivePhotoToMovieFileAt outputFileURL: URL,
        duration: CMTime,
        photoDisplayTime: CMTime,
        resolvedSettings: AVCaptureResolvedPhotoSettings,
        error: Error?
    ) {
        let uniqueID = resolvedSettings.uniqueID
        let seconds = CMTimeGetSeconds(duration)
        let durationMs = (seconds.isFinite && seconds > 0)
            ? Int((seconds * 1000.0).rounded())
            : nil
        tempStore.sealFile(at: outputFileURL)
        let result = pendingRegistry.updateMovieAndCheckFinalization(
            id: uniqueID,
            movieURL: outputFileURL,
            durationMs: durationMs,
            error: error
        )
        guard result.found else {
            tempStore.cleanupCaptureURL(outputFileURL)
            return
        }
        if let pending = result.readyToFinalize {
            let decision = result.decision
            Task { @MainActor [weak self] in
                guard let self else {
                    LivePhotoCaptureTempStore.removeTemporaryFile(at: outputFileURL)
                    return
                }
                self.finalizeCapture(pending, decision: decision)
            }
        }
    }

    nonisolated func photoOutput(
        _ output: AVCapturePhotoOutput,
        didFinishCaptureFor resolvedSettings: AVCaptureResolvedPhotoSettings,
        error: Error?
    ) {
        let uniqueID = resolvedSettings.uniqueID
        let result = pendingRegistry.markCaptureFinishedAndCheckFinalization(
            id: uniqueID,
            error: error
        )
        if let pending = result.readyToFinalize {
            let decision = result.decision
            Task { @MainActor [weak self] in
                guard let self else {
                    LivePhotoCaptureTempStore.removeTemporaryFile(at: pending.movieURL)
                    return
                }
                self.finalizeCapture(pending, decision: decision)
            }
        }
    }
}

private struct CameraPreviewUIViewRepresentable: UIViewRepresentable {
    let controller: IOSLivePhotoCameraController

    func makeUIView(context: Context) -> CameraPreviewContainerView {
        let view = CameraPreviewContainerView()
        controller.attachPreviewLayer(view.previewLayer)
        return view
    }

    func updateUIView(_ uiView: CameraPreviewContainerView, context: Context) {
        controller.attachPreviewLayer(uiView.previewLayer)
    }

    final class CameraPreviewContainerView: UIView {
        override class var layerClass: AnyClass { AVCaptureVideoPreviewLayer.self }
        var previewLayer: AVCaptureVideoPreviewLayer { layer as! AVCaptureVideoPreviewLayer }
    }
}

/// Native iMessage-style iOS/iPadOS composer camera with Live Photo capture,
/// VoIP audio-session non-interference, and a post-capture Review screen.
public struct MobileCameraCaptureView: View {
    public let isVoiceCallActive: Bool
    public let isAudioOutputMuted: Bool
    public let isChannelE2EE: Bool
    public let isDirectMessage: Bool
    public let onUsePhoto: (LivePhotoCapturePayload) -> Void
    public let onCancel: () -> Void

    @StateObject private var controller: IOSLivePhotoCameraController
    @State private var playbackState = MumboLivePhotoPlaybackState()
    @State private var reviewGestureState = LivePhotoReviewPlaybackGestureState()
    @State private var isShutterPressed: Bool = false
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass

    public init(
        isVoiceCallActive: Bool,
        isAudioOutputMuted: Bool,
        isChannelE2EE: Bool,
        isDirectMessage: Bool = false,
        onUsePhoto: @escaping (LivePhotoCapturePayload) -> Void,
        onCancel: @escaping () -> Void
    ) {
        self.isVoiceCallActive = isVoiceCallActive
        self.isAudioOutputMuted = isAudioOutputMuted
        self.isChannelE2EE = isChannelE2EE
        self.isDirectMessage = isDirectMessage
        self.onUsePhoto = onUsePhoto
        self.onCancel = onCancel
        _controller = StateObject(
            wrappedValue: IOSLivePhotoCameraController(
                isVoiceCallActive: isVoiceCallActive,
                isChannelE2EE: isChannelE2EE,
                isDirectMessage: isDirectMessage
            )
        )
    }

    public var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()

            switch controller.model.phase {
            case .idle, .requestingPermission:
                ProgressView()
                    .tint(.white)
            case .permissionDenied:
                permissionDeniedView
            case .cameraUnavailable:
                cameraUnavailableView
            case .viewfinder, .capturing:
                viewfinderContent
            case .review, .confirmed:
                reviewContent
            }
        }
        .statusBarHidden(true)
        .onAppear {
            controller.updateVoiceCallActive(isVoiceCallActive)
            controller.start()
        }
        .onDisappear {
            reviewGestureState.reset(playback: &playbackState)
            controller.cancelAndCleanup()
        }
        .onChange(of: isVoiceCallActive) { _, newValue in
            controller.updateVoiceCallActive(newValue)
        }
        .onChange(of: scenePhase) { _, newPhase in
            if newPhase == .background {
                reviewGestureState.reset(playback: &playbackState)
                controller.handleBackgroundTransition()
            } else if newPhase == .active {
                controller.resumeIfNeeded()
            }
        }
    }

    // MARK: Viewfinder

    private var viewfinderContent: some View {
        ZStack {
            // Keep preview, tap-to-focus gesture, and focus reticle in the same full-screen
            // coordinate space so safe-area insets never skew reticle placement.
            ZStack {
                CameraPreviewUIViewRepresentable(controller: controller)
                    .contentShape(Rectangle())
                    .onTapGesture { location in
                        controller.focus(at: location)
                    }
                    .gesture(
                        MagnifyGesture()
                            .onChanged { value in
                                controller.updateZoom(magnification: value.magnification)
                            }
                            .onEnded { _ in
                                controller.endZoomGesture()
                            }
                    )

                if controller.isShowingFocusReticle {
                    RoundedRectangle(cornerRadius: 4, style: .continuous)
                        .stroke(LivePhotoCameraTokens.activePillGoldColor, lineWidth: 1.5)
                        .frame(
                            width: LivePhotoCameraTokens.focusReticleSize,
                            height: LivePhotoCameraTokens.focusReticleSize
                        )
                        .position(controller.focusPointInView)
                        .allowsHitTesting(false)
                        .transition(reduceMotion ? .opacity : .scale(scale: 1.15).combined(with: .opacity))
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .ignoresSafeArea()

            VStack(spacing: 0) {
                viewfinderTopHUD
                Spacer()
                if let noticeKey = controller.model.lastNoticeKey {
                    subtleBanner(text: String(localized: String.LocalizationValue(noticeKey)))
                        .padding(.bottom, 8)
                }
                if controller.model.showsVoiceCallAudioMutedHint {
                    subtleBanner(text: String(localized: "Audio muted during voice call"))
                        .padding(.bottom, 10)
                }
                viewfinderBottomBar
                    .padding(.bottom, 20)
            }
            .padding(.horizontal, horizontalSizeClass == .regular ? 36 : 16)
            .padding(.top, 8)
        }
        .animation(reduceMotion ? nil : .easeOut(duration: 0.18), value: controller.isShowingFocusReticle)
        .animation(reduceMotion ? nil : .easeOut(duration: 0.18), value: controller.model.isCapturingTailFrames)
    }

    private var viewfinderTopHUD: some View {
        HStack(spacing: 12) {
            closeButton

            Spacer()

            if controller.model.isCapturingTailFrames {
                HStack(spacing: 4) {
                    Image(systemName: "livephoto.play")
                        .font(.system(size: 11, weight: .bold))
                    Text("LIVE")
                        .font(.system(size: 11, weight: .bold, design: .rounded))
                        .tracking(0.3)
                }
                .foregroundStyle(LivePhotoCameraTokens.activePillInkColor)
                .padding(.horizontal, 10)
                .padding(.vertical, 5)
                .background(LivePhotoCameraTokens.activePillGoldColor, in: Capsule())
                .accessibilityLabel(String(localized: "Live Photo On"))
            }

            Spacer()

            Button {
                controller.cycleFlash()
            } label: {
                Image(systemName: controller.model.flashMode.symbolName)
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(
                        controller.model.flashMode == .on
                            ? LivePhotoCameraTokens.activePillGoldColor
                            : Color.white
                    )
                    .frame(width: LivePhotoCameraTokens.hudButtonSize, height: LivePhotoCameraTokens.hudButtonSize)
                    .background(Color.black.opacity(LivePhotoCameraTokens.buttonScrimOpacity), in: Circle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(String(localized: String.LocalizationValue(controller.model.flashMode.localizationKey)))

            cameraLiveTogglePill(
                isActive: controller.model.shouldCaptureLivePhoto,
                isEnabled: controller.model.canToggleLivePhoto,
                action: { controller.toggleLivePhoto() }
            )
        }
    }

    private var viewfinderBottomBar: some View {
        HStack {
            // Balance spacer matching flip button width so shutter stays centered.
            Color.clear
                .frame(width: LivePhotoCameraTokens.hudButtonSize, height: LivePhotoCameraTokens.hudButtonSize)

            Spacer()

            Button {
                controller.capturePhoto()
            } label: {
                ZStack {
                    Circle()
                        .strokeBorder(Color.white, lineWidth: LivePhotoCameraTokens.shutterOuterStroke)
                        .frame(
                            width: LivePhotoCameraTokens.shutterOuterSize,
                            height: LivePhotoCameraTokens.shutterOuterSize
                        )
                    Circle()
                        .fill(Color.white)
                        .frame(
                            width: LivePhotoCameraTokens.shutterInnerSize,
                            height: LivePhotoCameraTokens.shutterInnerSize
                        )
                        .scaleEffect(isShutterPressed ? 0.88 : 1.0)
                }
                .contentShape(Circle())
            }
            .buttonStyle(.plain)
            .disabled(controller.model.phase != .viewfinder)
            .simultaneousGesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { _ in
                        guard !reduceMotion else { return }
                        withAnimation(.easeInOut(duration: 0.1)) {
                            isShutterPressed = true
                        }
                    }
                    .onEnded { _ in
                        if !reduceMotion {
                            withAnimation(.easeOut(duration: 0.14)) {
                                isShutterPressed = false
                            }
                        } else {
                            isShutterPressed = false
                        }
                    }
            )
            .accessibilityLabel(String(localized: "Shutter"))

            Spacer()

            Button {
                controller.flipCamera()
            } label: {
                Image(systemName: "camera.rotate")
                    .font(.system(size: 18, weight: .semibold))
                    .foregroundStyle(.white)
                    .frame(width: LivePhotoCameraTokens.hudButtonSize, height: LivePhotoCameraTokens.hudButtonSize)
                    .background(Color.black.opacity(LivePhotoCameraTokens.buttonScrimOpacity), in: Circle())
            }
            .buttonStyle(.plain)
            .disabled(controller.model.phase != .viewfinder)
            .accessibilityLabel(String(localized: "Flip camera"))
        }
        .frame(maxWidth: horizontalSizeClass == .regular ? 460 : .infinity)
    }

    // MARK: Review

    private var reviewContent: some View {
        let draft = controller.model.capturedDraft
        let liveAvailable = controller.model.canKeepLivePhotoInReview
        let keepLive = controller.model.keepLivePhoto && liveAvailable

        return GeometryReader { proxy in
            ZStack {
                if let tempURL = draft?.tempVideoURL, keepLive, playbackState.isPlaying {
                    MumboInlineLiveVideoPlayerView(
                        fileURL: tempURL,
                        isMuted: playbackState.isMuted || controller.model.isVoiceCallActive,
                        videoGravity: .resizeAspect,
                        isActive: true
                    )
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else if let previewImage = controller.previewImage {
                    Image(uiImage: previewImage)
                        .resizable()
                        .allowedDynamicRange(.high)
                        .scaledToFit()
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                }

                Color.clear
                    .contentShape(Rectangle())
                    .onTapGesture {
                        reviewGestureState.handleTap(
                            canPlay: keepLive && draft?.tempVideoURL != nil,
                            playback: &playbackState,
                            isVoiceCallActive: isVoiceCallActive,
                            isAudioOutputMuted: isAudioOutputMuted
                        )
                    }
                    .gesture(
                        LongPressGesture(minimumDuration: 0.25)
                            .sequenced(before: DragGesture(minimumDistance: 0))
                            .onChanged { value in
                                if case .second(true, _) = value {
                                    reviewGestureState.handleLongPressHeld(
                                        canPlay: keepLive && draft?.tempVideoURL != nil,
                                        playback: &playbackState,
                                        isVoiceCallActive: isVoiceCallActive,
                                        isAudioOutputMuted: isAudioOutputMuted
                                    )
                                }
                            }
                            .onEnded { _ in
                                reviewGestureState.handleLongPressEnded(playback: &playbackState)
                            }
                    )
                    .accessibilityLabel(
                        keepLive
                            ? String(localized: "Live Photo On")
                            : String(localized: "Live Photo Off")
                    )
                    .accessibilityHint(
                        (keepLive && draft?.tempVideoURL != nil)
                            ? String(localized: "Hold to preview Live Photo")
                            : ""
                    )

                VStack(spacing: 0) {
                    HStack {
                        closeButton
                        Spacer()
                        if draft?.hasCompanionVideo == true && !controller.model.isEffectiveE2EEChannel {
                            cameraLiveTogglePill(
                                isActive: keepLive,
                                isEnabled: true,
                                action: {
                                    reviewGestureState.reset(playback: &playbackState)
                                    controller.model.toggleKeepLivePhoto()
                                    InteractionFeedback.cancel()
                                }
                            )
                        }
                    }

                    Spacer()

                    if let noticeKey = controller.model.lastNoticeKey {
                        subtleBanner(text: String(localized: String.LocalizationValue(noticeKey)))
                            .padding(.bottom, 8)
                    }

                    if controller.model.showsVoiceCallAudioMutedHint {
                        subtleBanner(text: String(localized: "Audio muted during voice call"))
                            .padding(.bottom, 8)
                    } else if keepLive && draft?.tempVideoURL != nil && !playbackState.isPlaying {
                        subtleBanner(text: String(localized: "Hold to preview Live Photo"))
                            .padding(.bottom, 8)
                    }

                    HStack {
                        Button {
                            reviewGestureState.reset(playback: &playbackState)
                            controller.retake()
                        } label: {
                            Text("Retake")
                                .font(.body.weight(.semibold))
                                .foregroundStyle(.white)
                                .padding(.horizontal, 18)
                                .frame(minHeight: LivePhotoCameraTokens.hudButtonSize)
                                .background(Color.black.opacity(LivePhotoCameraTokens.buttonScrimOpacity), in: Capsule())
                        }
                        .buttonStyle(.plain)

                        Spacer()

                        Button {
                            reviewGestureState.reset(playback: &playbackState)
                            guard let payload = controller.confirmPayload() else { return }
                            InteractionFeedback.action()
                            onUsePhoto(payload)
                        } label: {
                            Text("Use Photo")
                                .font(.body.weight(.bold))
                                .foregroundStyle(LivePhotoCameraTokens.activePillInkColor)
                                .padding(.horizontal, 22)
                                .frame(minHeight: LivePhotoCameraTokens.hudButtonSize)
                                .background(LivePhotoCameraTokens.activePillGoldColor, in: Capsule())
                        }
                        .buttonStyle(.plain)
                    }
                    .frame(maxWidth: horizontalSizeClass == .regular ? 520 : .infinity)
                    .padding(.bottom, max(20, proxy.safeAreaInsets.bottom + 12))
                }
                .padding(.horizontal, horizontalSizeClass == .regular ? 36 : 16)
                .padding(.top, max(8, proxy.safeAreaInsets.top))
            }
        }
    }

    // MARK: Permission-Denied & Fallback Views

    private var permissionDeniedView: some View {
        VStack(spacing: 16) {
            HStack {
                closeButton
                Spacer()
            }
            .padding(.horizontal, 16)
            .padding(.top, 8)
            Spacer()
            Image(systemName: "camera.badge.ellipsis")
                .font(.system(size: 44, weight: .regular))
                .foregroundStyle(.white.opacity(0.85))
            Text("Camera unavailable")
                .font(.title3.weight(.semibold))
                .foregroundStyle(.white)
            Text("Camera access is disabled. Enable Camera in Settings to take photos.")
                .font(.subheadline)
                .foregroundStyle(.white.opacity(0.75))
                .multilineTextAlignment(.center)
                .padding(.horizontal, 32)
            Button {
                if let url = URL(string: UIApplication.openSettingsURLString) {
                    UIApplication.shared.open(url)
                }
            } label: {
                Text("Open Settings")
                    .font(.body.weight(.semibold))
                    .foregroundStyle(LivePhotoCameraTokens.activePillInkColor)
                    .padding(.horizontal, 22)
                    .frame(minHeight: LivePhotoCameraTokens.hudButtonSize)
                    .background(LivePhotoCameraTokens.activePillGoldColor, in: Capsule())
            }
            .buttonStyle(.plain)
            Spacer()
        }
    }

    private var cameraUnavailableView: some View {
        VStack(spacing: 16) {
            HStack {
                closeButton
                Spacer()
            }
            .padding(.horizontal, 16)
            .padding(.top, 8)
            Spacer()
            Image(systemName: "video.slash")
                .font(.system(size: 44, weight: .regular))
                .foregroundStyle(.white.opacity(0.85))
            Text("Camera unavailable")
                .font(.title3.weight(.semibold))
                .foregroundStyle(.white)
            Spacer()
        }
    }

    // MARK: Shared Controls

    private var closeButton: some View {
        Button {
            reviewGestureState.reset(playback: &playbackState)
            controller.cancelAndCleanup()
            onCancel()
        } label: {
            Image(systemName: "xmark")
                .font(.system(size: 16, weight: .bold))
                .foregroundStyle(.white)
                .frame(width: LivePhotoCameraTokens.hudButtonSize, height: LivePhotoCameraTokens.hudButtonSize)
                .background(Color.black.opacity(LivePhotoCameraTokens.buttonScrimOpacity), in: Circle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(String(localized: "Close"))
    }

    private func cameraLiveTogglePill(
        isActive: Bool,
        isEnabled: Bool,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            HStack(spacing: 4) {
                Image(systemName: isActive ? "livephoto" : "livephoto.slash")
                    .font(.system(size: 12, weight: .semibold))
                Text("LIVE")
                    .font(.system(size: 11, weight: .bold, design: .rounded))
                    .tracking(0.3)
            }
            .foregroundStyle(isActive ? LivePhotoCameraTokens.activePillInkColor : Color.white)
            .padding(.horizontal, 11)
            .frame(minHeight: 34)
            .background(
                isActive
                    ? AnyShapeStyle(LivePhotoCameraTokens.activePillGoldColor)
                    : AnyShapeStyle(Color.black.opacity(LivePhotoCameraTokens.inactivePillScrimOpacity)),
                in: Capsule()
            )
            .overlay(
                Capsule()
                    .strokeBorder(
                        isActive ? Color.clear : Color.white.opacity(0.28),
                        lineWidth: 0.75
                    )
            )
            .opacity(isEnabled ? 1.0 : 0.65)
            .frame(minWidth: LivePhotoCameraTokens.hudButtonSize, minHeight: LivePhotoCameraTokens.hudButtonSize)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(isActive ? String(localized: "Live Photo On") : String(localized: "Live Photo Off"))
    }

    private func subtleBanner(text: String) -> some View {
        Text(text)
            .font(.caption.weight(.medium))
            .foregroundStyle(.white)
            .multilineTextAlignment(.center)
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
            .background(Color.black.opacity(LivePhotoCameraTokens.inactivePillScrimOpacity), in: Capsule())
    }
}
#endif
